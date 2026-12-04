import Foundation
import CoreImage
import AppKit
import Observation
import SwiftUI
import UniformTypeIdentifiers

/// Central state for the LUTzy app.
@Observable
@MainActor
final class AppViewModel {

    // MARK: - Observed state

    var sourceImage: CIImage?
    var sourceName: String = ""
    var sourceSize: CGSize = .zero
    var sourceURL: URL?

    /// **The look, as a value.** Phase 2's spine: everything the user has chosen lives here, and the
    /// preview is rebuilt from it rather than from a baked image (`docs/PHASE2_SPEC.md` §3).
    ///
    /// Kept across image opens rather than reset, per §8.4 — auditioning one look across a folder is
    /// the common case, and that is what the app already did.
    ///
    /// That reasoning covers the LUT, its intensity and the adjustments; it does not cover
    /// `rawDevelop`, whose fields are per-file decoder defaults, not a portable look. **Settled at
    /// Step 11:** `rawDevelop` here is always the image on screen's own, swapped on every successful
    /// open from `editStore` (`switchEdits(to:)`), so a value set on one RAW no longer overrides the
    /// next RAW's as-shot seed.
    private(set) var document = EditDocument()

    /// Per-image state: each image's RAW develop settings and its own undo history (Step 11).
    private(set) var editStore = EditDocumentStore()

    /// The image `document.rawDevelop` and the undo history currently belong to: set when an open
    /// **succeeds**, never when a row is merely selected, so a failed open cannot file edits under
    /// the wrong image. `nil` with nothing open, and then nothing is recorded.
    private(set) var currentImageKey: ImageKey?

    /// Whether a slider drag is in progress, and if so whether it has recorded its step yet. A drag
    /// is many document changes and one undo step. An undo, a redo or an image switch mid-drag
    /// resets only `recorded`, so the rest of the drag is one new step rather than one per tick.
    @ObservationIgnored private var continuousEdit: (active: Bool, recorded: Bool) = (false, false)

    /// The view model of the LUTzy window most recently in front, for the one place with no window
    /// of its own to ask: the Settings window's Choose… and Check Now buttons. The menu bar uses
    /// `@FocusedValue` instead. Weak, so a closed window's view model is not kept alive by it.
    static weak var lastActive: AppViewModel?

    /// Whether this window has a sheet up — Derive, the update sheet, or the Photos picker. The menu
    /// bar stops acting on the window while it does (`ContentView`'s `focusedSceneValue`): a sheet
    /// blocks its window. Checked in a running app (12/2026): with the Derive sheet open, every
    /// window command in the menu bar was still enabled and acted on the window behind it (B26).
    var isPresentingSheet: Bool {
        derive.isSheetPresented || updates.isSheetPresented || isPhotosPickerPresented
    }

    /// How to reproduce the open image. Held instead of a decoded `CIImage` because a RAW has to be
    /// re-developed to honor `document.rawDevelop` (§4.2).
    private var imageSource: ImageSource?

    /// What the open image's RAW decoder can do, and where its own defaults sit. `nil` for a
    /// standard image, which has no develop stage at all — **and also `nil` while the probe is still
    /// running on a RAW**, which is why the panel switches on `developPanelState` rather than on
    /// this. See that property.
    ///
    /// Probed once per open rather than per render: the probe builds a `CIRAWFilter`, which measures
    /// ~25 ms on a 30 MB DNG. Not memoized across images — one entry would save that on returning to
    /// an image, at the cost of another cache whose invalidation nobody will remember.
    private(set) var rawCapabilities: RAWCapabilities?

    /// What the develop panel should be showing right now. **Three states, not two.**
    ///
    /// `rawCapabilities` is `nil` in two situations that mean opposite things, and the panel used to
    /// treat them as one. `refreshCapabilities()` clears it **in the same main-actor turn that
    /// publishes the newly decoded image** — there is no suspension point between them, so no frame
    /// can show the new file beside the old file's capabilities — and refills it 25–170 ms later, so a
    /// RAW opened with the Develop tab already showing spent the whole probe reading "No develop stage
    /// — Develop controls come from the RAW decoder. This image is already rendered." That is a false
    /// statement about the file, and because `inspectorTab` is not reset on open it was shown again on
    /// every ←/→ step through a folder of RAWs.
    ///
    /// Not on *every* open, though: a load that fails or is canceled never reaches the clear. That is
    /// harmless, because such a load never publishes a new source either — everything on screen still
    /// coherently describes the previous image, capabilities included.
    ///
    /// It was not always harmless. `load()` used to cancel the in-flight probe before knowing whether
    /// the new file decoded, while only the `.success` branch re-probes, so a failed open inside the
    /// 25–170 ms probe window stranded this on `.probing` indefinitely. Fixed as **B15**: `load()` no
    /// longer cancels the probe; `refreshCapabilities()` does, which is the only place that can know a
    /// replacement is coming. Pinned by `testAFailedOpenDuringTheProbeDoesNotStrandTheDevelopPanel`.
    ///
    /// Deriving the state here rather than in the view is what makes it testable: this repo has no
    /// SwiftUI view tests, so a distinction that lives only in a `ViewBuilder` cannot be asserted.
    /// `DevelopInspectorView` is a `switch` over this value and nothing else.
    ///
    /// This — rather than a widened `imageSource` — is the whole of what the panel needs from the
    /// source: not the backing bytes, not the native extent, only whether a develop stage exists at
    /// all. See `sourceIsRAW` for the widening that does happen, and why it is a `Bool`.
    var developPanelState: DevelopPanelState {
        DevelopPanelState(sourceIsRAW: sourceIsRAW, capabilities: rawCapabilities)
    }

    /// Whether the open image goes through the RAW decoder at all.
    ///
    /// **Widened from `private` deliberately, and narrowly.** `imageSource` itself stays `private`:
    /// the develop panel has no business with the backing bytes or the native extent, and the one
    /// fact it needs — is there a decode stage that could offer develop controls — is a `Bool`.
    /// Publishing the `Bool` instead of the struct keeps the reason for the widening legible and
    /// stops anything else reaching through it. It is also the input the state mapping is tested
    /// against directly.
    ///
    /// Observation tracks this through `imageSource`, which is a stored property the macro watches
    /// even though it is private — so a view reading this is invalidated when the source moves.
    var sourceIsRAW: Bool { imageSource?.kind == .raw }

    /// The three states of the develop panel. See `AppViewModel.developPanelState`.
    enum DevelopPanelState: Equatable, Sendable {
        /// Not a RAW (or nothing open): there is no develop stage to offer, and saying so is honest.
        case noDevelopStage
        /// A RAW whose capability probe has not landed yet. The controls are coming, so the panel
        /// must not claim there are none.
        case probing
        /// A RAW, probed. The panel draws `capabilities.availableControls`.
        case ready(RAWCapabilities)

        /// **The mapping, in one place, as a pure function of two inputs.** Written as an
        /// initializer rather than inlined into the computed property so the whole table — two
        /// inputs, three outcomes — can be asserted on any machine, including CI, which has no RAW
        /// to open (`DevelopInspectorTests.testThePanelStateMappingCoversAllThreeStates`).
        init(sourceIsRAW: Bool, capabilities: RAWCapabilities?) {
            if let capabilities {
                self = .ready(capabilities)
            } else {
                self = sourceIsRAW ? .probing : .noDevelopStage
            }
        }
    }

    @ObservationIgnored private var capabilitiesTask: Task<Void, Never>?

    /// Held so a superseded EXIF read can be canceled before it publishes. See `refreshMetadata`.
    @ObservationIgnored private var metadataTask: Task<Void, Never>?

    /// LUTs a document can reference that no folder scan produces — a freshly derived LUT, and the
    /// file it becomes once saved. See `DerivedLUTRegistry`; this is the Step 9 replacement for the
    /// single `scratchLUT` slot that stood here.
    private var derivedRegistry = DerivedLUTRegistry()

    /// **Shim.** The document stores a `LUTID`; views still want the LUT. Resolution is deliberately
    /// a fresh lookup rather than a cached object — `LUTID` is a file path precisely so a rescan
    /// cannot break it (§4.3).
    var selectedLUT: CubeLUT? { resolvedLUT(document.lut.lutID) }

    /// **Shim.** Reads through to the document so the toolbar slider keeps working unchanged.
    var lutIntensity: Double { document.lut.intensity }

    /// Whether the A/B comparison — the split view and the Space-hold — has anything to show.
    ///
    /// **Not `selectedLUT != nil`**, which is what this was until Step 10b. That was defensible while
    /// a LUT was the only thing that could change the picture; the Adjust panel made it wrong, and an
    /// image with exposure pushed two stops and no LUT selected had a dead V key and a dead Space bar.
    /// `docs/PHASE2_SPEC.md` §8.5 recorded this as open.
    ///
    /// **Not `document != document.originalForComparison` either**, which is what Step 10b first
    /// reached for: compare the document against its own baseline rather than enumerate the
    /// look-bearing fields, and the rule "stays correct the next time the document grows a field."
    /// That reasoning is wrong for a LUT at 0% intensity — `LUTSettings.isIdentity` treats it as
    /// contributing nothing, but the plain `!=` sees `lutID` still set and calls the document
    /// non-neutral, so the gate opened a split view of two pixel-identical halves. Exactness beat the
    /// "survives a new field" property. The cost is real: the next look-bearing field added to
    /// `EditDocument` must be added to this expression by hand, or this comment starts lying the same
    /// way the old one did.
    ///
    /// A **develop-only** edit correctly reads `false` — `originalForComparison` keeps `rawDevelop`
    /// and strips only `adjustments` and the LUT, so both halves would render the same picture.
    ///
    /// `adjustments.isEmpty` would have been a sound stand-in for "no adjustment is active" only
    /// because the array is sparse — `AdjustmentControl.setting(_:in:)` never stores an identity node, a
    /// claim `AdjustmentControlTests` pins. `adjustments.allSatisfy(\.isIdentity)` needs no such
    /// precondition: a stray identity node reads exactly the same as no node at all, so it is written
    /// this exact way, rather than the cheaper `isEmpty`, for the same exactness reason as the
    /// paragraph above — it stays correct even if the sparse invariant is ever violated, which matters
    /// once Step 11's undo path can restore a document that arrived by decoding rather than by a
    /// slider write.
    ///
    /// **The LUT half is `lutIsApplied`, not `!document.lut.isIdentity`** (B30's follow-up). A LUT
    /// the library no longer resolves, or one whose file can no longer be read, is set in the document
    /// but rendered as no LUT, so the gate used to open a split view of two identical halves.
    var isComparisonAvailable: Bool {
        !document.adjustments.allSatisfy(\.isIdentity) || lutIsApplied
    }

    /// Whether the document's LUT is actually in the picture: set, above zero strength, resolved,
    /// and one the screen engine can apply (`isLUTUnreadable`). What the comparison gate, the
    /// histogram caption, the split view's caption and the window subtitle describe — each used to
    /// read the document alone, and so described a grade that was not there when the LUT's file had
    /// gone.
    var lutIsApplied: Bool {
        !document.lut.isIdentity && selectedLUT != nil && !isLUTUnreadable
    }

    /// The split view's right-hand caption: the LUT's name when it is applied, "Adjusted" otherwise.
    var gradedPanelCaption: String {
        lutIsApplied ? (selectedLUT?.name ?? "Adjusted") : "Adjusted"
    }

    /// The window subtitle: the LUT's name, nothing with no LUT set, or "Missing LUT" for one that
    /// is set but not resolved or not readable — matching the action bar. A LUT at zero strength
    /// keeps its name: it is resolved and selected, just not contributing.
    var windowSubtitle: String {
        guard document.lut.lutID != nil else { return "" }
        if let lut = selectedLUT, !isLUTUnreadable { return lut.name }
        return "Missing LUT"
    }

    /// What the histogram is a histogram **of** — the label above it in the Info panel.
    ///
    /// **B14** (`docs/CODE_REVIEW.md`). The label used to read `selectedLUT != nil ? "Graded" :
    /// "Original"`, which was true when only a LUT could change the picture and became wrong the day
    /// Step 10b shipped the Adjust panel: an adjustment-only edit tallied a genuinely graded histogram
    /// and captioned it "Original". `PreviewView`'s split-view caption had the identical defect and was
    /// fixed in Step 10b's follow-up; this was the one remaining site.
    ///
    /// Derived here rather than in the `ViewBuilder` for the reason `developPanelState` gives: this
    /// repo has no SwiftUI view tests, so a distinction that lives only in a view cannot be asserted,
    /// and this one has already been wrong once.
    ///
    /// Exact at the edges, because it is written in terms of the same predicates as the A/B gate
    /// rather than in terms of `selectedLUT`:
    /// - a LUT at **zero intensity** is `lut.isIdentity`, so it reads `.adjusted` beside real
    ///   adjustments and `.original` on its own — a selected LUT contributing nothing is not "Graded";
    /// - `rawDevelop` is deliberately not consulted, matching `isComparisonAvailable` and
    ///   `originalForComparison`: holding Space keeps develop, so a develop-only edit shows the same
    ///   histogram on both sides and "Original" is the honest caption for it.
    enum HistogramSource: String, Equatable, Sendable {
        case original = "Original"
        case graded = "Graded"
        case adjusted = "Adjusted"
    }

    var histogramSource: HistogramSource {
        if isShowingOriginal || !isComparisonAvailable { return .original }
        return lutIsApplied ? .graded : .adjusted
    }

    var previewNSImage: NSImage?
    var originalPreviewNSImage: NSImage?

    /// The part of the image each published preview covers, in normalized top-left coordinates: the
    /// unit square for a fitted render, the visible region for a zoomed one. Published with the image
    /// so the view can place a frame rendered for an earlier pan or zoom where it belongs while the
    /// next one renders — the image follows the pointer instead of jumping when the render lands.
    var previewImageRect = PreviewZoom.unitRect
    var originalPreviewImageRect = PreviewZoom.unitRect

    /// Fit-to-window, or a magnification and a center. See `PreviewZoom`.
    ///
    /// Kept across image opens, like the look: comparing one detail across a burst means stepping
    /// through the folder at the same zoom and spot. Normalized coordinates make that well-defined
    /// for files of different sizes.
    private(set) var zoom = PreviewZoom.fit
    var isShowingOriginal: Bool = false
    var isSideBySide: Bool = true

    /// Inspector visibility. Computing the histogram is gated on this — plus on the Info tab being
    /// the one on screen — so we don't tally pixels for a panel nobody's looking at.
    var isInspectorPresented: Bool = false {
        didSet { if isInspectorPresented { updateHistogram() } }
    }

    /// Which half of the inspector is showing.
    ///
    /// The histogram lives on `.info` only, so this gates it exactly as `isInspectorPresented` does:
    /// an open inspector showing Develop is as much "a panel nobody's looking at" as a closed one,
    /// and without this every settled render of a develop drag would tally an off-screen histogram.
    /// Switching **back** recomputes, or the panel would return blank (or stale) after a detour
    /// through Develop.
    var inspectorTab: InspectorTab = .info {
        didSet { if inspectorTab == .info { updateHistogram() } }
    }

    enum InspectorTab: String, CaseIterable, Sendable {
        case info, develop, adjust
        var title: String {
            switch self {
            case .info: return "Info"
            case .develop: return "Develop"
            case .adjust: return "Adjust"
            }
        }
    }
    /// Source-folder file browser panel visibility.
    var isSourceBrowserPresented: Bool = false
    /// EXIF/TIFF/GPS metadata of the loaded image, read at load time.
    var metadata: ImageMetadata = ImageMetadata()
    /// Histogram of the currently displayed image (graded result, or original
    /// while comparing). `nil` until computed / when no image is loaded.
    var histogram: HistogramData?
    @ObservationIgnored private var histogramTask: Task<Void, Never>?

    var isLoading: Bool = false
    var statusMessage: String = AppViewModel.emptyStatus

    /// Non-nil when a hard failure should be surfaced as a dismissible alert.
    /// Bound to an `.alert` in ContentView; cleared when the user dismisses it.
    var errorMessage: String?

    var isPhotosPickerPresented: Bool = false

    // MARK: - Owned state

    let library = LUTLibrary()
    let collection = ImageCollection()
    /// Writing images to disk — the single export, the batch run, and naming.
    /// Shares this view model's engine, so an export renders through the same funnel the preview does.
    let export: ExportCoordinator
    /// The "Derive LUT from JPG" flow and its scratch-until-saved result.
    let derive = DeriveCoordinator()
    /// Release checks and the in-place update. Its automatic check is kicked off from `init`.
    let updates: UpdateCoordinator

    // Convenience passthroughs so views and the menu don't have to know which
    // collaborator owns a given piece of state.
    var isExporting: Bool { export.isExporting }
    var exportFormat: ExportFormat {
        get { export.format }
        set { export.format = newValue }
    }

    /// The renderer. An `any RenderEngining` rather than the concrete actor so a test can drive the
    /// preview flow without a GPU — the reason Step 4 introduced the protocol.
    ///
    /// Internal rather than private only so `AppViewModelTests` can check that two windows do not
    /// share one (`forWindow()`); nothing outside this file renders through it.
    let engine: any RenderEngining

    /// The renderer behind exports, handed to `export`. Separate from `engine` in the app so a
    /// full-resolution encode never holds the actor a preview frame is waiting on — see
    /// `RenderEngine.forExport()`. Held here as well only so a library rescan can drop its cube
    /// filters. Internal for the same test as `engine`.
    let exportEngine: any RenderEngining
    @ObservationIgnored private var loadTask: Task<Void, Never>?
    /// Redeeming the file promises of a Photos drop. Superseded by the next drop.
    @ObservationIgnored private var dropTask: Task<Void, Never>?

    /// The graded preview's render loop, while one is running. See `schedulePreview`.
    @ObservationIgnored private var previewTask: Task<Void, Never>?
    /// The question behind `isLUTUnreadable`, asked when the preview settles.
    @ObservationIgnored private var lutCheckTask: Task<Void, Never>?

    /// Whether the LUT on screen resolves but cannot be applied — its file moved, deleted, or changed
    /// since the scan — so the preview is quietly ungraded (B30). The action bar then says
    /// "Missing LUT" rather than the LUT's name. The **screen** engine's answer, so it matches the
    /// picture: a filter cached before the file went keeps rendering, and this stays `false`.
    /// Export asks its own engine at the time (`ExportCoordinator.lutRefusal`), never this flag.
    ///
    /// Tied to the LUT it was found for, so picking another LUT never shows the last one's verdict
    /// while its own is still being asked.
    var isLUTUnreadable: Bool { unreadableLUTID != nil && unreadableLUTID == document.lut.lutID }
    private var unreadableLUTID: LUTID?
    /// Bumped by every `schedulePreview()`. The loop renders until the generation it drew is the
    /// current one, which is how an edit made mid-render gets drawn without queueing a render per edit.
    @ObservationIgnored private var previewGeneration = 0
    /// The comparison baseline's loop, and its generation — the same mechanism, for the other panel.
    @ObservationIgnored private var originalPreviewTask: Task<Void, Never>?
    @ObservationIgnored private var originalPreviewGeneration = 0

    // MARK: - Init

    /// - Parameters:
    ///   - engine: Renders everything on screen.
    ///   - exportEngine: Renders exports. `nil` means "the same as `engine`", which is what a test
    ///     driving one `FakeRenderEngine` wants. **The app passes its own export engine** — see
    ///     `forWindow()` — so Export All cannot stall the preview.
    init(
        engine: any RenderEngining = RenderEngine.forScreen(),
        exportEngine: (any RenderEngining)? = nil,
        updates: UpdateCoordinator = UpdateCoordinator()
    ) {
        self.engine = engine
        self.exportEngine = exportEngine ?? engine
        self.export = ExportCoordinator(engine: exportEngine ?? engine)
        self.updates = updates
        // Launch defaults from Settings (⌘,). Read once: see `AppPreference`.
        self.isSideBySide = UserDefaults.standard.bool(forKey: AppPreference.defaultSideBySide, default: true)

        // No change forwarding from `library`, `collection`, `export` or `derive`: they are
        // `@Observable` too, and a view that reads through them (or through the passthroughs above)
        // is tracked on the property it actually touched. `AppViewModelTests` pins that.

        wireCoordinators()
        library.restoreFolder()

        // Restore a previously-chosen source folder and open its first image.
        // Both the LUT scan above and this one run asynchronously, so the
        // window paints immediately and fills in as the scans land.
        if collection.restoreSourceFolder() {
            isSourceBrowserPresented = UserDefaults.standard.bool(
                forKey: AppPreference.showSourceBrowserOnRestore, default: true)
            openFirstImageWhenScanned()
        }

        // Quiet unless there is something newer; a no-op in a `swift run` build or a test, which
        // have no version to compare. See `UpdateCoordinator`.
        updates.checkAutomaticallyIfDue()
    }

    /// The view model for one new window, with **its own** pair of engines.
    ///
    /// Each window used to render through process-wide engines, and the screen engine's
    /// developed-source memo holds one image: two windows on different images evicted each other's
    /// entry every frame and re-decoded their files per render. Nothing rendered wrong; both got
    /// slower. A window's engines now live and die with it.
    static func forWindow() -> AppViewModel {
        AppViewModel(engine: RenderEngine.forScreen(), exportEngine: RenderEngine.forExport())
    }

    /// Point the coordinators' status/error output at this view model, which
    /// owns the status bar and the alert. They report *what* happened; deciding
    /// how to show it stays here.
    private func wireCoordinators() {
        // A rescan can mean the bytes behind an unchanged `LUTID` have changed — a path is the
        // identity, so a `.cube` replaced in place keeps it. Drop the engine's cube filters rather
        // than go on serving the old cube. Wired here, before `restoreFolder()` runs below, so the
        // launch scan is covered too.
        //
        // **Both engines.** Each keeps its own cube-filter cache, and a stale one on the export side
        // is the worse failure: the preview would show the new cube while the file got the old one.
        // When the two are the same instance it is flushed twice, which is harmless.
        library.onScanned = { [weak self] in
            guard let self else { return }
            let engines = [self.engine, self.exportEngine]
            Task {
                for engine in engines { await engine.invalidateLUTCache() }
            }
        }

        export.onStatus = { [weak self] in self?.statusMessage = $0 }
        export.onError = { [weak self] in self?.presentError($0) }

        derive.onStatus = { [weak self] in self?.statusMessage = $0 }
        derive.onError = { [weak self] in self?.presentError($0) }
        derive.onDerived = { [weak self] lut in
            // Preview the new look immediately, if there's something to see.
            guard let self, self.sourceImage != nil else { return }
            self.selectLUT(lut)
        }
        derive.libraryFolder = { [weak self] in self?.library.folderURL }
        derive.onSaved = { [weak self] destination in
            guard let self else { return }
            self.adoptSavedLUT(at: destination)
            // Re-scan so the new entry appears in the sidebar.
            guard let folder = self.library.folderURL else { return }
            self.library.scan(folder)
        }
    }

    /// Follow a derived LUT from memory onto disk.
    ///
    /// Saving is the moment a derived LUT becomes durable, so it is the moment its reference should
    /// become durable too. A `derived://` ID resolves only through the registry and cannot survive a
    /// relaunch; the path the user just chose is what a fresh launch would resolve and what the next
    /// library scan will hold. So the document is re-pointed at it.
    ///
    /// **The saved LUT is re-parsed from the file rather than aliased from memory.** `cubeFileContents`
    /// writes `%.6f`, so what landed on disk is a rounded copy of the in-memory table. Aliasing the
    /// full-precision cube to the saved path would leave the app rendering something a fresh launch
    /// could not reproduce from that same file — a divergence of exactly the kind this migration
    /// exists to close. The file is authoritative because the file is what persists.
    ///
    /// It is registered as well as re-pointed, because `onSaved` only triggers a rescan when the
    /// destination is inside the configured LUT folder. Saving anywhere else would otherwise re-point
    /// the document at something nothing can resolve.
    ///
    /// Only the LUT that was *just saved* moves. The user can derive, pick something else from the
    /// sidebar, and then save the derive from the still-open sheet; that must not steal the selection.
    private func adoptSavedLUT(at destination: URL) {
        guard let saved = try? CubeLUT(url: destination, category: "Derived") else { return }
        derivedRegistry.register(saved)

        guard let current = document.lut.lutID, current == derive.derivedLUT?.lutID else { return }
        document.lut.lutID = saved.lutID
        schedulePreview()
    }

    /// Open the first image of the source folder once its scan completes.
    private func openFirstImageWhenScanned() {
        Task {
            // Only if this scan's items are still the collection's. Superseded — the user opened
            // a file or imported from Photos while the folder was scanning — the collection is
            // theirs now, and opening the folder's first image would replace their choice.
            guard await collection.scanCompletion(),
                  let first = collection.items.first, let fileURL = first.url else { return }
            openImage(url: fileURL)
        }
    }

    // MARK: - Error presentation

    /// Surface a user-facing error both as a dismissible alert and in the
    /// status bar. Used for hard failures (load / export / derive / save);
    /// transient preview hiccups stay status-bar-only to avoid alert spam.
    private func presentError(_ message: String) {
        statusMessage = message
        errorMessage = message
    }

    // MARK: - Image loading

    func openImage(url: URL) {
        load(name: url.lastPathComponent, url: url, data: nil, key: ImageKey(fileURL: url))
    }

    /// Decode an image **off the main actor**, then publish it and render the
    /// previews. RAW demosaicing is expensive enough (hundreds of ms) that
    /// doing it inline would freeze the window on every ←/→ step.
    private func load(name: String, url: URL?, data: Data?, key: ImageKey) {
        loadTask?.cancel()
        cancelPreviewRenders()
        // **`capabilitiesTask` is deliberately NOT canceled here** — see B15 in `docs/CODE_REVIEW.md`.
        //
        // It used to be, and that was a stuck state: this line runs before the decode, so it fired
        // even for a load that then failed or was canceled, and only the `.success` branch calls
        // `refreshCapabilities()`. Stepping onto an unreadable file inside the 25–170 ms probe window
        // killed the probe for the image that is *still on screen* and never restarted it, leaving
        // `rawCapabilities == nil` with `sourceIsRAW == true` — `developPanelState`'s `.probing` case,
        // spinning forever.
        //
        // Canceling belongs at the refresh site, not the load site, and `refreshCapabilities()`
        // already does it. On a successful open that runs in the same main-actor turn as the decode,
        // so the behavior is unchanged. A *failed* open now takes the previous image off the canvas
        // (B24) and cancels its probe with everything else that describes it, so nothing is left
        // to strand; a load *superseded* before its decode lands still leaves the image on screen,
        // and that image's probe must still finish — which is why this line stays out.
        //
        // At most one probe's *answer* is ever published — the superseded task's `Task.isCancelled`
        // guard discards it — but **two probe tasks can be alive at once**, and this comment claimed
        // otherwise until the second opposition pass. Canceling the handle cannot resume a task
        // already suspended inside `rawCapabilities(for:)`, and the guard sits after that `await`.
        // One handle bounds how many tasks you can still cancel, not how many are unfinished;
        // `LoadCancellationTests` reaches a `capabilityProbeCount` of 2 on purpose.
        //
        // `refreshMetadata` takes the same shape for the same reason.

        isLoading = true
        statusMessage = "Loading \(name)..."

        loadTask = Task {
            let decoded: Result<CIImage, Error> = await Task.detached {
                do {
                    if let url {
                        return .success(try ImageDecoder.load(from: url))
                    }
                    if let data {
                        return .success(try ImageDecoder.load(from: data, name: name))
                    }
                    return .failure(ImageError.cannotLoad(name))
                } catch {
                    return .failure(error)
                }
            }.value

            guard !Task.isCancelled else { return }

            switch decoded {
            case .failure(let error):
                // **The canvas says so, in place of the previous image** (B24, decided 12/2026). It
                // used to keep that image on screen, beside a browser highlighting the file that
                // failed, so ⌘S exported an image other than the one selected. The previous image is
                // unloaded as a close would — its edits filed, everything describing it stopped —
                // and the folder and the highlight stay, so ←/→ step on past a broken file.
                //
                // No alert: the canvas is the message, and a modal alert per broken file would stop
                // ←/→ at every one of them.
                self.unloadImage()
                self.failedOpen = FailedOpen(name: name, reason: FailedOpen.reason(for: error, url: url))
                self.statusMessage = "Couldn’t open \(name)"

            case .success(let ci):
                self.failedOpen = nil
                // An edit, resize or pan made while this file was decoding started a loop on the
                // *previous* image. Left running, the new image would wait for that frame, which
                // would then be published as though it were current. Cancel it before the source
                // changes, so the loops scheduled below start on the new image at once.
                self.cancelPreviewRenders()
                self.switchEdits(to: key)
                self.sourceImage = ci
                self.sourceURL = url
                self.sourceName = name
                self.sourceSize = ci.extent.size
                // The renderer works from the file, not the decoded image, so a RAW can be
                // re-developed per render. `nativeExtent` comes from the decode we just did.
                if let url {
                    self.imageSource = ImageSource(url: url, nativeExtent: ci.extent.size)
                } else if let data {
                    self.imageSource = ImageSource(data: data, nativeExtent: ci.extent.size)
                } else {
                    self.imageSource = nil
                }
                self.statusMessage = "\(Int(ci.extent.width)) \u{00D7} \(Int(ci.extent.height))"
                self.isLoading = false

                self.scheduleOriginalPreview()
                self.schedulePreview()
                self.refreshMetadata(url: url, data: data)
                self.refreshCapabilities()
            }
        }
    }

    func openImageDialog() {
        let panel = NSOpenPanel()
        panel.title = "Open Image"
        panel.allowedContentTypes = ImageDecoder.supportedTypes
        panel.allowsMultipleSelection = false

        if panel.runModal() == .OK, let url = panel.url {
            collection.clear()
            openImage(url: url)
        }
    }

    // MARK: - Photo import

    /// Open bytes with no file behind them. `key` is the collection item's id for a Photos import,
    /// so its edits survive stepping away and back; a one-off drop gets a fresh one.
    func openImage(data: Data, name: String, key: ImageKey = .imported(UUID())) {
        load(name: name, url: nil, data: data, key: key)
    }

    func importFromPhotos() {
        isPhotosPickerPresented = true
    }

    func importPhotosData(_ items: [(name: String, data: Data)]) {
        collection.addFromData(items)
        if let first = collection.items.first, let data = first.imageData {
            openImage(data: data, name: first.displayName, key: .imported(first.id))
        }
    }

    // MARK: - Drops

    /// Open whatever landed on the preview canvas. See `ImageDrop` for the three payload shapes.
    ///
    /// Promised files are fetched first — Photos writes them out on demand, which for a RAW or a
    /// large edit takes long enough to say so in the status bar — and then treated exactly like
    /// dropped URLs, because that is what they are once received.
    func handleDrop(_ payload: ImageDrop.Payload) {
        switch payload {
        case .urls(let urls):
            openDropped(urls: urls)

        case .image(let data, let name):
            collection.clear()
            openImage(data: data, name: name)

        case .promises(let receivers):
            dropTask?.cancel()
            statusMessage = "Receiving dropped files..."
            dropTask = Task {
                let directory: URL
                do {
                    directory = try ImageDrop.makeDropDirectory()
                } catch {
                    presentError("Error: could not make room for the dropped files.")
                    return
                }
                let urls = await ImageDrop.receive(receivers, into: directory)
                guard !Task.isCancelled else { return }
                if urls.isEmpty {
                    presentError("Error: the dropped files could not be received.")
                    return
                }
                openDropped(urls: urls)
                // Only now: the collection has adopted the new files, so the previous drop's
                // directory is no longer referenced by anything.
                ImageDrop.purgeDropDirectories(except: directory)
            }
        }
    }

    /// Dropped URLs: a single folder becomes the source folder; one file opens on its own; several
    /// files become an in-session set, browsable in the filmstrip, with the first one open.
    ///
    /// Unsupported files are skipped from a set, but a lone unsupported file is still tried so the
    /// user sees the decoder's message rather than silence.
    func openDropped(urls: [URL]) {
        guard let first = urls.first else { return }

        var isDir: ObjCBool = false
        if urls.count == 1, FileManager.default.fileExists(atPath: first.path, isDirectory: &isDir), isDir.boolValue {
            openSourceFolder(url: first)
            return
        }

        let supported = urls.filter {
            ImageDecoder.supportedExtensions.contains($0.pathExtension.lowercased())
        }
        switch supported.count {
        case 0:
            collection.clear()
            openImage(url: first)
        case 1:
            collection.clear()
            openImage(url: supported[0])
        default:
            collection.adopt(urls: supported)
            openImage(url: supported[0])
        }
    }

    /// Choose a folder to use as the persistent image source, scan it (incl.
    /// subfolders), reveal the file browser, and open the first image.
    func chooseSourceFolder() {
        let panel = NSOpenPanel()
        panel.title = "Choose Source Folder"
        panel.prompt = "Use Folder"
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = false

        if panel.runModal() == .OK, let url = panel.url {
            openSourceFolder(url: url)
        }
    }

    /// Adopt `url` as the source folder (persisted), reveal the browser, and
    /// open its first image. Shared by the menu/toolbar action and folder drops.
    func openSourceFolder(url: URL) {
        collection.setSourceFolder(url)
        isSourceBrowserPresented = true
        openFirstImageWhenScanned()
    }

    func toggleSourceBrowser() {
        isSourceBrowserPresented.toggle()
    }

    /// Re-scan the current source folder for added/removed files.
    /// ⌘R: rescan the source folder, keeping the image on screen selected.
    ///
    /// The rescan used to reset the selection to the first row and reopen nothing, so the browser
    /// highlighted one image while the canvas showed another. Now the image on screen stays
    /// selected wherever the rescan put it; if it is gone from the folder, the first image opens,
    /// as it would for a freshly chosen folder.
    func refreshSource() {
        guard collection.sourceFolderURL != nil else { return }
        let onScreen = sourceURL
        collection.refresh(keeping: onScreen)
        Task {
            guard await collection.scanCompletion(),
                  let selected = collection.selectedItem?.url,
                  !ImageCollection.isSameFile(selected, onScreen)
            else { return }
            selectCollectionImage(at: collection.selectedIndex)
        }
    }

    func selectCollectionImage(at index: Int) {
        guard collection.items.indices.contains(index) else { return }
        collection.selectedIndex = index
        let item = collection.items[index]

        if let url = item.url {
            openImage(url: url)
        } else if let data = item.imageData {
            openImage(data: data, name: item.displayName, key: item.key)
        }
    }

    func selectPreviousImage() {
        guard collection.isActive else { return }
        let prev = collection.selectedIndex
        collection.selectPrevious()
        if collection.selectedIndex != prev {
            selectCollectionImage(at: collection.selectedIndex)
        }
    }

    func selectNextImage() {
        guard collection.isActive else { return }
        let prev = collection.selectedIndex
        collection.selectNext()
        if collection.selectedIndex != prev {
            selectCollectionImage(at: collection.selectedIndex)
        }
    }

    // MARK: - Closing the image

    /// Whether there is an image to close: one on screen, one loading, a folder open, or a file that
    /// failed to open on the canvas (B24) — with no image the action bar is hidden, so File ▸ Close
    /// Image is the way back to the plain empty state.
    var canCloseImage: Bool { sourceImage != nil || isLoading || collection.isActive || failedOpen != nil }

    /// Return the window to its empty "open an image" state. With a source folder open, the folder
    /// closes too, and is forgotten — see `ImageCollection.close()`.
    ///
    /// **Everything in flight for the image is stopped first**, because each of these publishes
    /// into the window when it lands and would otherwise repaint a closed one: the decode, the
    /// Photos drop being redeemed, both render loops, the RAW probe, the EXIF read, the histogram,
    /// and the folder scan whose first image `openFirstImageWhenScanned()` is waiting to open (the
    /// collection's close cancels that one, and the waiter sees its scan superseded).
    ///
    /// **The image's edits are kept for the session**, as they are when another image replaces it:
    /// its develop settings are filed and its open drag step closed before the key is let go, so
    /// reopening it brings back both its develop and its undo history. The look — LUT, intensity,
    /// adjustments — is the window's, not the image's, and stays.
    func closeImage() {
        loadTask?.cancel()
        loadTask = nil
        dropTask?.cancel()
        dropTask = nil
        unloadImage()
        failedOpen = nil

        collection.close()
        isSourceBrowserPresented = false
        statusMessage = Self.emptyStatus
    }

    /// Take the image off the canvas: everything that renders, describes or edits it, stopped and
    /// cleared, with its edits filed for the session. Shared by `closeImage()` and a failed open
    /// (B24), which differ in what happens around it — a close also lets go of the source folder;
    /// a failed open keeps the folder and shows what could not be opened.
    private func unloadImage() {
        cancelPreviewRenders()
        capabilitiesTask?.cancel()
        capabilitiesTask = nil
        metadataTask?.cancel()
        metadataTask = nil
        histogramTask?.cancel()
        histogramTask = nil

        continuousEdit.recorded = false
        if let outgoing = currentImageKey {
            editStore.finishStep(for: outgoing)
            editStore.setDevelop(document.rawDevelop, for: outgoing)
        }
        currentImageKey = nil
        document.rawDevelop = .neutral

        sourceImage = nil
        sourceURL = nil
        sourceName = ""
        sourceSize = .zero
        imageSource = nil
        rawCapabilities = nil
        metadata = ImageMetadata()
        histogram = nil
        previewNSImage = nil
        originalPreviewNSImage = nil
        previewImageRect = PreviewZoom.unitRect
        originalPreviewImageRect = PreviewZoom.unitRect
        isShowingOriginal = false
        isLoading = false
        zoom = .fit
        // Its toggle is disabled with nothing open, so an inspector left up would be stranded
        // showing the develop and adjust controls of an image that is gone.
        isInspectorPresented = false

        // Let the engine drop what it decoded for the image, rather than hold it until the next one.
        Task { [engine] in await engine.releaseImage() }
    }

    /// A file that could not be opened, shown on the canvas in place of an image (B24).
    struct FailedOpen: Equatable {
        let name: String
        let reason: String

        /// Why, in a sentence that does not repeat the name the canvas already shows. The decoder
        /// only ever says "Cannot load ‹name›", so the one distinction worth drawing is made here:
        /// a file that has gone, against one that is there and does not decode.
        static func reason(for error: Error, url: URL?) -> String {
            if let url, !FileManager.default.fileExists(atPath: url.path) {
                return "The file is no longer there — it may have been moved or deleted."
            }
            if case ImageError.cannotLoad = error {
                return "It isn’t an image LUTzy can read, or the file is damaged."
            }
            return error.localizedDescription
        }
    }

    /// The last open that failed, while nothing has opened since. The canvas shows it instead of
    /// the image before it — which used to stay on screen beside a browser highlighting the broken
    /// file, so ⌘S exported a different image from the one selected.
    private(set) var failedOpen: FailedOpen?

    /// The status line of a window with nothing open.
    static let emptyStatus = "Open an image to get started"

    // MARK: - The action bar

    /// What the action bar calls the look's LUT: its name, "No LUT", or "Missing LUT" — for a
    /// reference the library no longer resolves, or one whose file can no longer be read
    /// (`isLUTUnreadable`) — so the ✕ beside it still has something to remove, and an ungraded
    /// preview never sits under a LUT's name.
    var lutBarTitle: String {
        if document.lut.lutID == nil { return "No LUT" }
        // Underscores read as spaces, as in the sidebar's rows; the name itself is untouched.
        if let lut = selectedLUT, !isLUTUnreadable { return lut.name.replacingOccurrences(of: "_", with: " ") }
        return "Missing LUT"
    }

    /// The bar's ✕. Keyed on the reference, not on `selectedLUT`: a LUT whose file was deleted
    /// resolves to nothing but is still in the document, and must still be removable.
    var canRemoveLUT: Bool { document.lut.lutID != nil }

    /// The bar's ‹ — the same reach as ↑, so it is live on any library LUT, the first included.
    var canSelectPreviousLUT: Bool {
        guard let current = selectedLUT else { return false }
        return library.allLUTs.contains(current)
    }

    /// The bar's › — the same reach as ↓: from None to the first LUT, then on to the last.
    var canSelectNextLUT: Bool {
        guard let current = selectedLUT else { return !library.allLUTs.isEmpty }
        guard let idx = library.allLUTs.firstIndex(of: current) else { return false }
        return idx < library.allLUTs.count - 1
    }

    /// The bar's zoom readout: "Fit" when fitted, otherwise the magnification as a percentage of
    /// actual size, as the View menu's Actual Size means it.
    var zoomBarTitle: String {
        guard isZoomed else { return "Fit" }
        return "\(Int((displayedMagnification * 100).rounded()))%"
    }

    // MARK: - LUT selection

    func selectLUT(_ lut: CubeLUT?) {
        // A derived LUT is in no library, so nothing but the registry can resolve it later. Remember
        // it rather than replacing the last one: a document made now must still resolve after the
        // user derives again.
        if let lut, lut.lutID.isDerived { derivedRegistry.register(lut) }
        updateDocument { $0.lut.lutID = lut?.lutID }
    }

    /// Mutate the document and re-render.
    ///
    /// The only way to reach `rawDevelop` and `adjustments`. Keeping `document` `private(set)` behind
    /// it means every mutation goes through one place that knows to re-render.
    ///
    /// **Every caller gets the same path: sliders, toggles and resets alike.** This used to take a
    /// `debounced:` flag that parked slider renders behind a 60 ms trailing timer, and that timer was
    /// restarted by every tick — so a drag that never paused for 60 ms never rendered at all, and the
    /// preview only caught up once the pointer stopped. The render loops behind `schedulePreview()`
    /// and `scheduleOriginalPreview()` do the coalescing instead: an edit renders at once when the
    /// engine is idle, and edits made while a render is in flight collapse into one follow-up render
    /// of the latest document. That paces a drag to what the engine can actually draw, so a cheap
    /// render tracks the pointer and an expensive one still never builds a queue.
    ///
    /// The document is updated **immediately**; only the pixels can lag, and only by one render.
    ///
    /// A develop change costs *two* renders — the comparison baseline keeps `rawDevelop` (§8.5), so
    /// it moves too — while an adjustment or LUT change moves only the graded side.
    ///
    /// **Every call is also an undo step** for the image on screen (Step 11), or part of one while a
    /// slider drag is in progress — see `continuousEditChanged(_:)`.
    func updateDocument(_ transform: (inout EditDocument) -> Void) {
        var updated = document
        transform(&updated)
        guard updated != document else { return }

        if let key = currentImageKey {
            editStore.record(EditChange(before: document, after: updated), for: key,
                             extendingLast: continuousEdit.active && continuousEdit.recorded)
            if continuousEdit.active { continuousEdit.recorded = true }
        }
        show(updated)
    }

    /// Put `updated` on screen: the one place `document` changes for an edit, an undo or a redo.
    /// A develop change costs a baseline render too; anything else moves only the graded side.
    private func show(_ updated: EditDocument) {
        let developChanged = updated.rawDevelop != document.rawDevelop
        document = updated

        if developChanged { scheduleOriginalPreview() }
        schedulePreview()
    }

    // MARK: - Undo (Step 11)

    /// Whether ⌘Z has anything to take back on the image on screen.
    var canUndo: Bool { currentImageKey.map(editStore.canUndo) ?? false }

    /// Whether ⇧⌘Z has anything to make again on the image on screen.
    var canRedo: Bool { currentImageKey.map(editStore.canRedo) ?? false }

    /// Take back the image on screen's most recent step. Per image: another image's history is
    /// untouched, and only the fields this step moved are moved back (`EditChange.reverting`).
    func undo() {
        guard let key = currentImageKey else { return }
        continuousEdit.recorded = false
        editStore.finishStep(for: key)
        if let reverted = editStore.undo(document, for: key) { show(reverted) }
    }

    /// Make the image on screen's most recently undone step again.
    func redo() {
        guard let key = currentImageKey else { return }
        continuousEdit.recorded = false
        editStore.finishStep(for: key)
        if let reapplied = editStore.redo(document, for: key) { show(reapplied) }
    }

    /// A slider drag began (`true`) or ended (`false`). Every change in between folds into one undo
    /// step, so a drag across the whole range is undone in one ⌘Z, not one per tick.
    func continuousEditChanged(_ isEditing: Bool) {
        continuousEdit = (isEditing, false)
        // A drag that came back to where it started leaves no step (`finishStep`).
        if !isEditing, let key = currentImageKey { editStore.finishStep(for: key) }
    }

    /// Hand the develop settings over to `key` on a successful open.
    ///
    /// **This is §8.4's deferred decision, as made at Step 11:** the look — LUT, intensity and the
    /// Adjust panel — is shared, so it carries from image to image as it always has, while RAW develop
    /// belongs to the image. Before, setting 3200 K on one RAW and pressing → rendered the next RAW
    /// at 3200 K too, ignoring its own as-shot white balance. Now the outgoing image keeps its
    /// develop and the incoming one gets back what was left on it, or `.neutral` — its decoder's own
    /// as-shot rendering — if it was never developed.
    private func switchEdits(to key: ImageKey) {
        // Only `recorded`, not `active`: a drag still under the pointer carries on, and must stay
        // one step — now on the new image — rather than becoming one step per tick until it ends.
        continuousEdit.recorded = false
        if let outgoing = currentImageKey {
            editStore.finishStep(for: outgoing)
            editStore.setDevelop(document.rawDevelop, for: outgoing)
        }
        currentImageKey = key
        document.rawDevelop = editStore.develop(for: key)
    }

    /// Resolve a document's LUT reference: the registry first, then the library. A miss returns
    /// `nil`, and the render simply comes out ungraded — see `RenderPipeline.buildImage`.
    ///
    /// Registry first because it is the narrower answer. Its only entries are derived LUTs and the
    /// files they were saved to, so a hit there is always the more specific one; for a saved LUT the
    /// library holds an identical value under the same ID, and `CubeLUT` compares by ID, so which
    /// copy wins is not observable.
    private func resolvedLUT(_ id: LUTID?) -> CubeLUT? {
        guard let id else { return nil }
        if let registered = derivedRegistry.lut(for: id) { return registered }
        return library.allLUTs.first(matching: id)
    }

    /// ↑ and the bar's ‹. From the first LUT it goes on to **None**, the row above it in the
    /// sidebar: before, ↑ stopped at the first LUT, so the keyboard could choose a LUT but never
    /// take it off again.
    func selectPreviousLUT() {
        guard let current = selectedLUT,
              let idx = library.allLUTs.firstIndex(of: current) else { return }
        selectLUT(idx > 0 ? library.allLUTs[idx - 1] : nil)
    }

    /// Take the LUT off — the bar's ✕, Image ▸ Remove LUT, and ⌫ on the canvas. An undoable edit
    /// like any other: it goes through `selectLUT`, so through `updateDocument`.
    func removeLUT() {
        selectLUT(nil)
    }

    func selectNextLUT() {
        guard let current = selectedLUT else {
            if let first = library.allLUTs.first { selectLUT(first) }
            return
        }
        guard let idx = library.allLUTs.firstIndex(of: current),
              idx < library.allLUTs.count - 1 else { return }
        selectLUT(library.allLUTs[idx + 1])
    }

    // MARK: - LUT application

    /// Set the LUT strength (0...1) and re-render the preview. Safe to call on every slider tick:
    /// `schedulePreview()` coalesces ticks that land while a render is in flight, so a full-travel
    /// drag costs as many renders as the engine can finish in that time, not one per tick.
    func setLUTIntensity(_ value: Double) {
        let clamped = max(0, min(1, value))
        updateDocument { $0.lut.intensity = clamped }
    }

    // MARK: - Preview

    /// The box previews render into: the canvas in device pixels, bucketed — see `PreviewViewport`.
    ///
    /// Every on-screen render reads it — both panels and the histogram — so they stay on one
    /// developed-source memo entry. Ignored by observation: the view writes it from layout, and a
    /// view that re-rendered because of its own measurement would be a loop waiting to happen.
    @ObservationIgnored private(set) var maxPreview = PreviewViewport.initialBox

    /// Report the canvas the previews are drawn into. Called by `PreviewView` on layout, on window
    /// resize, on a display change and when the side-by-side panel count changes.
    ///
    /// Re-renders both panels when the box changes, through the same coalescing loops as an edit,
    /// so a live window resize costs as many renders as the engine can finish, not one per frame.
    /// One panel's canvas in device pixels, exactly as last measured. Zoom math needs the real
    /// size — the bucketed `maxPreview` would put the viewport in the wrong place.
    private(set) var canvasPixels: CGSize = .zero

    func setPreviewViewport(_ viewport: PreviewViewport) {
        // The exact canvas, for zoom; the bucketed box below is only for the fitted render.
        if viewport.pixelSize != canvasPixels {
            canvasPixels = viewport.pixelSize
            if isZoomed {
                scheduleOriginalPreview()
                schedulePreview()
            }
        }
        let box = PreviewViewport.box(for: viewport.pixelSize, replacing: maxPreview)
        guard box != maxPreview else { return }
        maxPreview = box
        guard imageSource != nil else { return }
        scheduleOriginalPreview()
        schedulePreview()
    }

    // MARK: - Zoom and pan

    /// The open image's size in pixels; zero with nothing open.
    private var imagePixels: CGSize { imageSource?.nativeExtent ?? .zero }

    /// Whether the canvas shows less than the whole image.
    var isZoomed: Bool { zoom.isZoomed(image: imagePixels, canvas: canvasPixels) }

    /// The magnification on screen, fitted or not — device pixels per image pixel, so 1 is 100%.
    var displayedMagnification: CGFloat {
        zoom.effectiveMagnification(image: imagePixels, canvas: canvasPixels)
    }

    /// The canvas mapped into normalized image coordinates, for the view to place rendered frames.
    var zoomViewport: CGRect { zoom.viewport(image: imagePixels, canvas: canvasPixels) }

    /// What the next on-screen render should ask for, and the part of the image it will cover.
    ///
    /// Fitted: the whole image into the bucketed box. Zoomed: develop at the zoom's magnification
    /// (capped at full resolution) and rasterize only the visible region — Core Image evaluates
    /// lazily, so a 100% view costs roughly the pixels on screen. Both panels and both loops read
    /// this one property, so the side-by-side halves always show the same region.
    private var onScreenScale: (scale: RenderScale, rect: CGRect) {
        if let region = zoom.region(image: imagePixels, canvas: canvasPixels) {
            return (.region(factor: region.factor, rect: region.rect), region.rect)
        }
        return (.preview(maxSize: maxPreview), PreviewZoom.unitRect)
    }

    func zoomToFit() { changeZoom { $0 = .fit } }

    func zoomToActualSize() {
        changeZoom { $0.setMagnification(1, image: imagePixels, canvas: canvasPixels) }
    }

    func zoomIn() { changeZoom { $0.zoomIn(image: imagePixels, canvas: canvasPixels) } }

    func zoomOut() { changeZoom { $0.zoomOut(image: imagePixels, canvas: canvasPixels) } }

    /// Z and double-click: fit ↔ 100%. `canvasFraction` is where on the panel the click landed, 0…1
    /// on each axis from the top-left; zooming in centers that spot.
    func toggleZoom(atCanvasFraction canvasFraction: CGPoint? = nil) {
        let image = imagePixels
        let canvas = canvasPixels
        changeZoom { zoom in
            let point = canvasFraction.map {
                zoom.imagePoint(
                    atCanvas: CGPoint(x: $0.x * canvas.width, y: $0.y * canvas.height),
                    image: image, canvas: canvas
                )
            }
            zoom.toggleActualSize(at: point, image: image, canvas: canvas)
        }
    }

    /// A pinch: set the magnification outright. Below fit, falls back to fit.
    func setZoomMagnification(_ magnification: CGFloat) {
        changeZoom { $0.setMagnification(magnification, image: imagePixels, canvas: canvasPixels) }
    }

    /// A drag of the image by `canvasFraction` of the panel (0…1 per axis). The image follows the
    /// pointer; a no-op when not zoomed.
    func panPreview(byCanvasFraction canvasFraction: CGSize) {
        let canvas = canvasPixels
        let delta = CGSize(width: canvasFraction.width * canvas.width,
                           height: canvasFraction.height * canvas.height)
        changeZoom { $0.pan(by: delta, image: imagePixels, canvas: canvas) }
    }

    /// A two-finger trackpad scroll, or a mouse-wheel scroll, of `delta` points over a panel
    /// `panelPoints` in size: a pan, signed like a drag's translation.
    ///
    /// Returns whether the scroll was used. At fit there is nowhere to pan, so it is declined and
    /// `ScrollPanReader` passes it on to whatever else wants it. Lives here rather than in
    /// `PreviewView` so the decline can be asserted; this repo has no SwiftUI view tests.
    func scrollPan(by delta: CGSize, panelPoints panel: CGSize) -> Bool {
        guard isZoomed, panel.width > 0, panel.height > 0 else { return false }
        panPreview(byCanvasFraction: CGSize(width: delta.width / panel.width,
                                            height: delta.height / panel.height))
        return true
    }

    /// Apply a zoom change and re-render both panels if it moved anything. Every pan and pinch tick
    /// comes through here, and the render loops coalesce them like a slider drag.
    private func changeZoom(_ change: (inout PreviewZoom) -> Void) {
        var next = zoom
        change(&next)
        guard next != zoom else { return }
        zoom = next
        guard imageSource != nil else { return }
        scheduleOriginalPreview()
        schedulePreview()
    }

    /// What the main preview panel should currently show, as a render request.
    ///
    /// While Space is held that is the **comparison baseline** — the same document with the look
    /// removed and develop kept (§8.5). Both sides therefore share a `rawDevelop`, so the swap reuses
    /// the engine's developed source instead of re-developing the RAW.
    ///
    /// One accessor rather than the same ternary at each call site: the histogram is supposed to
    /// describe the pixels on screen, and it stopped doing so precisely because it derived its image
    /// separately. Reading the request from one place is what makes that structural.
    private var displayRequest: (document: EditDocument, lut: CubeLUT?) {
        isShowingOriginal ? (document.originalForComparison, nil) : (document, selectedLUT)
    }

    /// Render the document for display.
    ///
    /// **This is the Step 5 cutover.** The preview no longer grades a baked `CIImage` on the main
    /// actor and rasterizes it through the old `ImageProcessor`; it hands the whole document to
    /// `RenderEngine`, which builds the graph and evaluates it inside the actor that owns the one
    /// `CIContext`. Develop, adjustments, LUT and intensity all reach the screen through one call.
    ///
    /// Nothing here touches `CIImage` any more — only `Sendable` values cross to the engine and a
    /// `CGImage` comes back, which is wrapped for AppKit on this actor.
    ///
    /// **Leading edge, latest wins, at most one render in flight.** If no loop is running this
    /// starts one, and its first render goes straight to the engine — no timer. If a loop *is*
    /// running, this only bumps `previewGeneration`; when the in-flight render lands it is
    /// published, and the loop goes round again for the newest request. Ten ticks during one render
    /// therefore cost one follow-up render, not ten queued ones, and the user sees every frame the
    /// engine can draw rather than nothing until they let go.
    ///
    /// The request is read when the loop **starts each render**, not when this is called. A burst of
    /// edits in one main-actor turn — a reset following two slider writes, a toggle following a
    /// slider — therefore renders once, with all of them applied, and never a partial state.
    ///
    /// The previous version canceled the in-flight task on every call. That dropped the result but
    /// not the work — an actor hop is not a cancellation point — and so a held ↓ queued one full
    /// render per LUT. Only `cancelPreviewRenders()` cancels now, when a different image opens, and
    /// `RenderEngine.makeCGImage` checks the flag on entry so a canceled request skips the GPU.
    private func schedulePreview() {
        previewGeneration &+= 1

        guard imageSource != nil else {
            previewTask?.cancel()
            previewTask = nil
            previewNSImage = nil
            return
        }
        // A running loop re-reads the request before its next render; it does not need a new task.
        guard previewTask == nil else { return }
        previewTask = Task { await self.runPreviewRenders() }
    }

    /// The loop behind `schedulePreview()`. Publishes every frame it draws, and goes round again
    /// while a newer request arrived during the render.
    ///
    /// **The histogram is tallied once, when the loop settles**, not per frame. It is a second render
    /// on the same actor, so tallying mid-drag would put one between every pair of preview frames and
    /// halve the frame rate of the thing the user is actually watching.
    private func runPreviewRenders() async {
        while let imageSource = self.imageSource {
            // A loop canceled before it ever ran — an edit then an open in one turn — must not issue
            // even one request: by now `imageSource` may already be the *next* image's.
            if Task.isCancelled { return }
            let generation = previewGeneration
            let (requested, lut) = displayRequest
            let (renderScale, renderRect) = onScreenScale
            let cgImage = await engine.makeCGImage(
                source: imageSource, document: requested, lut: lut,
                scale: renderScale, space: .current
            )
            // Canceled means a different image opened. `cancelPreviewRenders()` has already cleared
            // `previewTask`, and a replacement loop may own it now, so touch nothing on the way out.
            guard !Task.isCancelled else { return }

            if let cgImage {
                previewNSImage = NSImage(
                    cgImage: cgImage,
                    size: NSSize(width: cgImage.width, height: cgImage.height)
                )
                previewImageRect = renderRect
            } else {
                // Not per-LUT validation — a bad cube is caught and reported at parse time (§7).
                // This is the render itself failing, which means the source stopped being readable.
                statusMessage = "Could not render \(sourceName)"
            }

            if generation == previewGeneration { break }
        }
        previewTask = nil
        updateHistogram()
        checkLUTIsReadable()
    }

    /// Ask the screen engine whether the LUT on screen can be applied. Once per settled preview
    /// rather than per frame: a cached filter answers at once, but the question is still a hop
    /// onto the actor every frame of a drag would have to wait behind.
    private func checkLUTIsReadable() {
        lutCheckTask?.cancel()
        let settings = document.lut
        guard !settings.isIdentity, let lut = selectedLUT else {
            // No LUT, one at zero strength (contributing nothing), or a reference that does not
            // resolve at all — which `lutBarTitle` already calls missing.
            unreadableLUTID = nil
            return
        }
        lutCheckTask = Task { [engine] in
            let applies = await engine.canApplyLUT(lut, space: .current)
            // A different LUT selected while this ran gets its own answer.
            guard !Task.isCancelled, self.document.lut.lutID == settings.lutID else { return }
            self.unreadableLUTID = applies ? nil : settings.lutID
        }
    }

    /// Rasterize the comparison baseline for the side-by-side left panel. Only needs to re-run when
    /// the image or the develop settings change — not when the look does.
    ///
    /// The same leading-edge, latest-wins loop as `schedulePreview()`, on its own generation counter:
    /// a develop drag moves both panels, and each must coalesce on its own.
    private func scheduleOriginalPreview() {
        originalPreviewGeneration &+= 1

        guard imageSource != nil else {
            originalPreviewTask?.cancel()
            originalPreviewTask = nil
            originalPreviewNSImage = nil
            return
        }
        guard originalPreviewTask == nil else { return }
        originalPreviewTask = Task { await self.runOriginalPreviewRenders() }
    }

    private func runOriginalPreviewRenders() async {
        while let imageSource = self.imageSource {
            if Task.isCancelled { return }
            let generation = originalPreviewGeneration
            let baseline = document.originalForComparison
            let (renderScale, renderRect) = onScreenScale
            let cgImage = await engine.makeCGImage(
                source: imageSource, document: baseline, lut: nil,
                scale: renderScale, space: .current
            )
            guard !Task.isCancelled else { return }

            if let cgImage {
                originalPreviewNSImage = NSImage(
                    cgImage: cgImage,
                    size: NSSize(width: cgImage.width, height: cgImage.height)
                )
                originalPreviewImageRect = renderRect
            }

            if generation == originalPreviewGeneration { break }
        }
        originalPreviewTask = nil
    }

    /// Stop both render loops. Called when a different image opens: anything they would still draw
    /// belongs to the image being left.
    ///
    /// Nil-ing the handles here, not in the loops, is what lets the replacement loops start at once —
    /// the canceled ones may still be parked on the engine, and on waking they return without
    /// touching any state.
    private func cancelPreviewRenders() {
        previewTask?.cancel()
        previewTask = nil
        originalPreviewTask?.cancel()
        originalPreviewTask = nil
    }

    /// Toggle between original and LUT preview (for Space-hold comparison).
    func showOriginal(_ show: Bool) {
        guard show != isShowingOriginal else { return }
        isShowingOriginal = show
        schedulePreview()
    }

    func toggleSideBySide() {
        isSideBySide.toggle()
    }

    // MARK: - Info inspector (EXIF + histogram)

    func toggleInspector() {
        isInspectorPresented.toggle()
    }

    /// Recompute the histogram for the currently displayed image. No-op unless the Info tab of an
    /// open inspector is on screen. Cancelable, so dragging the intensity slider stays smooth.
    ///
    /// **Step 6 cut this over with export.** It used to tally `processedImage` — a full-resolution
    /// neutral decode with only the LUT on it — while the screen showed develop and adjustments as
    /// well. Deleting `processedImage` forced the choice, and describing the wrong image is not a
    /// state worth carrying to Step 7: the histogram now renders the *same document at the same
    /// scale* the preview does, which is what `document(forDisplay:)` exists to guarantee.
    ///
    /// Passing the preview box rather than a histogram-sized scale is deliberate — see
    /// `RenderEngine.histogram`, which shares the developed-source memo with the on-screen render
    /// instead of evicting it every tally.
    private func updateHistogram() {
        // Both halves of the gate: an inspector parked on Develop shows no histogram, so tallying
        // one on every settled render of a slider drag is pure waste.
        guard isInspectorPresented, inspectorTab == .info else { return }
        // Not while zoomed. The histogram describes the whole image, so it renders the fitted
        // preview; doing that between zoomed frames would swap the engine's single developed-source
        // entry back and forth and re-develop on every pan. It is recomputed when the zoom returns
        // to fit, since leaving the zoom re-renders the preview and the loop settles.
        guard !isZoomed else { return }
        guard let imageSource else {
            histogram = nil
            return
        }
        let (requested, lut) = displayRequest
        let box = maxPreview

        histogramTask?.cancel()
        histogramTask = Task { [engine] in
            let result = await engine.histogram(
                source: imageSource, document: requested, lut: lut,
                scale: .preview(maxSize: box), space: .current, maxDimension: 512
            )
            guard !Task.isCancelled else { return }
            self.histogram = result
        }
    }

    /// Read EXIF/TIFF/GPS metadata off the main actor and publish it.
    /// Read EXIF off the main actor and publish it.
    ///
    /// **The task is stored and the previous one canceled**, which it was not until B15. An unstored
    /// `Task.detached` has no handle, so nothing could stop image A's read from landing after image
    /// B's had already been published — the Info panel then described the wrong file, with no way back
    /// short of reopening. `ImageMetadata.read` on a 30 MB DNG is slow enough to lose that race on a
    /// ←/→ held down, and B11 was the same shape one layer over.
    ///
    /// Canceled here rather than in `load()` for the reason given there: a load that fails must not
    /// cancel the read for the image still on screen.
    private func refreshMetadata(url: URL?, data: Data?) {
        metadataTask?.cancel()
        metadataTask = Task.detached {
            let meta: ImageMetadata
            if let url {
                meta = ImageMetadata.read(from: url)
            } else if let data {
                meta = ImageMetadata.read(from: data)
            } else {
                meta = ImageMetadata()
            }
            guard !Task.isCancelled else { return }
            await MainActor.run { self.metadata = meta }
        }
    }

    /// Ask the engine what this image's decoder supports.
    ///
    /// Runs alongside the preview render rather than in front of it: the panel can appear a frame
    /// late, but first pixels should not wait on a capability question.
    private func refreshCapabilities() {
        capabilitiesTask?.cancel()
        rawCapabilities = nil

        guard let imageSource else { return }
        capabilitiesTask = Task { [engine] in
            let capabilities = await engine.rawCapabilities(for: imageSource)
            guard !Task.isCancelled else { return }
            self.rawCapabilities = capabilities
        }
    }

    // MARK: - Export

    /// Export the open image at full resolution.
    ///
    /// **The Step 6 cutover.** What goes to disk is now the same `EditDocument` the screen is
    /// rendering, at `.full` instead of `.preview` — one argument apart, through one funnel. Before,
    /// this handed over a baked `CIImage` that carried the LUT and nothing else, so develop and
    /// adjustments reached the preview and silently did not reach the file.
    ///
    /// Note it exports `document`, not `displayRequest` — holding Space to compare should not change
    /// what ⌘S writes.
    func exportDialog() {
        guard let request = exportRequest else {
            statusMessage = "Open an image first"
            return
        }
        export.exportDialog(
            source: request.source,
            document: request.document,
            lut: request.lut,
            suggestedBaseName: request.baseName
        )
    }

    /// What ⌘S would export, without running a panel.
    ///
    /// Internal rather than private because `NSSavePanel` cannot run headless, so this is the only
    /// way to assert the part of `exportDialog` that has content — *which* document goes to disk. The
    /// wrapper around it is the two lines the panel makes untestable, which is the same trade
    /// `docs/CODE_REVIEW.md` §5 already records for every other panel in the app.
    var exportRequest: (source: ImageSource, document: EditDocument, lut: CubeLUT?, baseName: String)? {
        guard let imageSource else { return nil }
        let base = sourceURL?.deletingPathExtension().lastPathComponent ?? "image"
        return (
            source: imageSource,
            document: document,
            lut: selectedLUT,
            baseName: ExportCoordinator.exportBaseName(source: base, lut: selectedLUT)
        )
    }

    /// Apply the current look to every imported image and export them all to a
    /// chosen folder.
    ///
    /// Cut over with the single export, and for the same reason: `performBatchExport` used to load
    /// and grade each file itself, so fixing only the single path would have left Export All writing
    /// the old, develop-less render.
    func batchExportDialog() {
        let request = batchExportRequest
        export.batchExportDialog(items: request.items, document: request.document, lut: request.lut)
    }

    /// What Export All would write, without running a panel. Internal for the same reason
    /// `exportRequest` is.
    var batchExportRequest: (items: [ExportCoordinator.BatchItem], document: EditDocument, lut: CubeLUT?) {
        // Snapshot only the Sendable bits — avoid carrying NSImage thumbnails
        // across the actor boundary.
        // Each image with its own develop (Step 11): the look is shared, develop is not. The image on
        // screen reads its live settings; the store holds what was left on the others.
        // Each item's key was resolved when it was built (off the main actor, for a folder scan),
        // so this snapshot makes no file-system calls.
        let items = collection.items.map { item in
            let key = item.key
            let develop = key == currentImageKey ? document.rawDevelop : editStore.develop(for: key)
            return ExportCoordinator.BatchItem(url: item.url, data: item.imageData, name: item.displayName,
                                               develop: develop)
        }
        return (items: items, document: document, lut: selectedLUT)
    }

    // MARK: - Recipe extractor

    func presentRecipeExtractor() {
        derive.present()
    }

    func dismissRecipeExtractor() {
        derive.dismiss()
    }

    func deriveRecipe(rawURL: URL, jpgURL: URL) {
        derive.derive(rawURL: rawURL, jpgURL: jpgURL)
    }

    func saveDerivedLUT() {
        derive.saveDialog()
    }

    // MARK: - LUT folder

    func chooseLUTFolder() {
        let panel = NSOpenPanel()
        panel.title = "Select LUT Folder"
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = false

        if panel.runModal() == .OK, let url = panel.url {
            library.setFolder(url)
        }
    }
}
