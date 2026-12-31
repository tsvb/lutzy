import Foundation
import AppKit
import Observation
import UniformTypeIdentifiers

/// Owns the "Derive LUT from JPG" flow: the sheet's presentation, the
/// long-running extraction, and the scratch-until-saved lifecycle of the
/// result.
///
/// The derived LUT is deliberately *not* written into the user's library on
/// completion. It lives as a scratch file until they explicitly Save, so an
/// experiment doesn't litter the LUT folder.
///
/// Like `ExportCoordinator`, the save is split into a panel-free
/// `performSave(to:)` core and a `saveDialog` wrapper, and status/error text
/// leaves through closures so presentation stays with `AppViewModel`.
@Observable
@MainActor
final class DeriveCoordinator {

    var isSheetPresented: Bool = false
    private(set) var isDeriving: Bool = false
    private(set) var progress: Double = 0
    private(set) var stage: String = ""
    private(set) var derivedLUT: CubeLUT?
    private(set) var report: RecipeReport?
    /// Edge length of the cube the next derive builds. Bound to the sheet's picker; read when a
    /// derive starts, so changing it mid-derive affects only the next one.
    var cubeSize: Int = RecipeExtractor.Options().cubeSize

    @ObservationIgnored var onStatus: ((String) -> Void)?
    @ObservationIgnored var onError: ((String) -> Void)?
    /// Fired when a derive succeeds, so the app can preview the new look.
    @ObservationIgnored var onDerived: ((CubeLUT) -> Void)?
    /// Where the Save panel should open, and what to re-scan afterwards.
    @ObservationIgnored var libraryFolder: (() -> URL?)?
    /// Called after a successful save so the sidebar picks the new file up.
    @ObservationIgnored var onSaved: ((URL) -> Void)?

    /// The in-memory cube serialized to a temp .cube, so saving later is a
    /// single `FileManager.copy`. Removed when a new derive starts and when
    /// this coordinator is released.
    ///
    /// `@ObservationIgnored` for the reason `ImageCollection.scopedURL` gives: `deinit` reads it,
    /// and `deinit` is `nonisolated`.
    @ObservationIgnored private var scratchURL: URL?
    @ObservationIgnored private var task: Task<Void, Never>?

    /// Bumped by every `derive` and by every cancel. A derive publishes only while the generation it
    /// started with is still current.
    ///
    /// **Why `Task.isCancelled` was not enough.** The extractor polls cancellation between stages,
    /// but its last poll is before it returns; a `dismiss()` landing after that — while the scratch
    /// cube is written, or while the result waits for the main actor — was ignored, and the canceled
    /// derive went on to publish its LUT and *select it* in the window. Worse, `dismiss()` has
    /// already cleared `isDeriving`, so a new derive could be running by then, and the stale one
    /// would overwrite its state and mark it finished. Checked on the main actor, where `dismiss()`
    /// runs, so the check and a cancel cannot interleave.
    @ObservationIgnored private var generation = 0

    /// Runs the extraction. `RecipeExtractor.derive` in the app; a test substitutes one it can hold
    /// open, which is the only way to land a cancel *after* the extractor's last cancellation check.
    typealias Extraction = @Sendable (
        _ pairs: [RecipeExtractor.Pair], _ options: RecipeExtractor.Options,
        _ progress: @escaping @Sendable (Double, String) -> Void,
        _ isCancelled: @escaping @Sendable () -> Bool
    ) throws -> RecipeExtractor.Result

    @ObservationIgnored var extract: Extraction = { pairs, options, progress, isCancelled in
        try RecipeExtractor.derive(
            pairs: pairs, options: options, progress: progress, isCancelled: isCancelled
        )
    }

    /// The most recent derive's task, for a test to await. `nil` before the first derive and after
    /// a cancel; a finished derive's handle stays until the next one replaces it.
    var runningTask: Task<Void, Never>? { task }

    init() {
        _ = Self.launchSweep
    }

    deinit {
        if let scratchURL {
            Self.removeScratch(at: scratchURL)
        }
    }

    // MARK: - Sheet

    func present() {
        isSheetPresented = true
    }

    /// Close the sheet. A derive still in flight is canceled — it can run for
    /// tens of seconds and hold several hundred MB, so leaving it running after
    /// the user has walked away is never what they want.
    ///
    /// A *finished* result is kept: the user may re-open the sheet to inspect
    /// the report or save the LUT. The scratch file is cleaned up when a new
    /// derive starts, when this coordinator is released (its window closes),
    /// and — for a process that quit without releasing it — by the next
    /// launch's `sweepStaleScratch`.
    func dismiss() {
        isSheetPresented = false
        guard isDeriving else { return }
        generation += 1
        task?.cancel()
        task = nil
        isDeriving = false
        progress = 0
        stage = ""
        onStatus?("Derive canceled")
    }

    // MARK: - Deriving

    /// Name given to the derived cube, and to its scratch file: the first pair's JPG, and how many
    /// more there were. Pure and `nonisolated` — the extraction task needs it off the main actor.
    nonisolated static func derivedName(forJPG jpgURL: URL, pairCount: Int = 1, size: Int) -> String {
        let more = pairCount > 1 ? "_and_\(pairCount - 1)_more" : ""
        return jpgURL.deletingPathExtension().lastPathComponent + more + "_recipe_\(size)_Rec709"
    }

    /// Build the `CubeLUT` for a completed derive.
    ///
    /// **Extracted so a test cannot build one differently.** This construction used to live inline in
    /// `derive`, and two tests stood up their own version of it with `CubeLUT(cube:size:name:)` — no
    /// `sourceURL`, and therefore a `derived://` ID where production produced a temp-file path. Both
    /// passed, and both passed *because* the fixture differed from production in exactly the field
    /// under test. One function used by both sides makes that drift impossible rather than merely
    /// discouraged.
    ///
    /// **No `sourceURL`, and that is the fix.** The scratch `.cube` is still written and still kept —
    /// that is what this coordinator's `scratchURL` is for — but the temp path must not *name* the
    /// LUT. When it did, `LUTID.isDerived` read false, the document held a path no library contains,
    /// and a finished derive resolved to nothing: the user got an ungraded preview. Worse for
    /// anything that persists a document, after the OS temp sweep that path can be reused by an
    /// unrelated file, so a stale reference resolves to the *wrong* LUT rather than to none.
    nonisolated static func makeDerivedLUT(
        cube: [SIMD3<Float>], size: Int, name: String
    ) -> CubeLUT {
        CubeLUT(cube: cube, size: size, name: name, category: "Derived")
    }

    /// Derive one LUT from all of `pairs`. The result lives in `derivedLUT`
    /// and `report` until the user explicitly saves it.
    func derive(pairs: [RecipeExtractor.Pair]) {
        guard !isDeriving, let first = pairs.first else { return }
        isDeriving = true
        progress = 0
        stage = "Starting…"
        derivedLUT = nil
        report = nil
        onStatus?("Deriving recipe…")

        let options = extractorOptions
        let extract = self.extract
        generation += 1
        let startedAs = generation

        // Clean up any previous scratch file.
        if let previous = scratchURL {
            Self.removeScratch(at: previous)
            scratchURL = nil
        }

        task = Task.detached {
            do {
                let result = try extract(
                    pairs,
                    options,
                    { progress, stage in
                        Task { @MainActor in
                            guard self.generation == startedAs else { return }
                            self.progress = progress
                            self.stage = stage
                        }
                    },
                    { Task.isCancelled }
                )

                let name = Self.derivedName(
                    forJPG: first.jpgURL, pairCount: pairs.count, size: result.size
                )
                let scratch = try Self.makeScratchURL(name: name)
                try CubeLUT.write(cube: result.cube, size: result.size, title: name, to: scratch)

                let lut = Self.makeDerivedLUT(cube: result.cube, size: result.size, name: name)

                await MainActor.run {
                    // Canceled, or superseded, after the extractor's last check: discard.
                    guard self.generation == startedAs else {
                        Self.removeScratch(at: scratch)
                        return
                    }
                    self.derivedLUT = lut
                    self.report = result.report
                    self.scratchURL = scratch
                    self.isDeriving = false
                    self.progress = 1.0
                    self.stage = "Done"
                    self.onStatus?("Recipe derived (\(result.report.sampleCount) samples)")
                    self.onDerived?(lut)
                }
            } catch is CancellationError {
                // Nothing to undo: the scratch .cube is only written after
                // `derive` returns, and `dismiss()` — the only thing that
                // cancels — has already reset the UI state.
                return
            } catch {
                await MainActor.run {
                    // A canceled derive's failure is not news, and must not reset a newer one.
                    guard self.generation == startedAs else { return }
                    self.isDeriving = false
                    self.progress = 0
                    self.stage = ""
                    self.onError?("Derive failed: \(error.localizedDescription)")
                }
            }
        }
    }

    /// What `derive` hands the extractor: the defaults, with the user's cube size. Split out so
    /// the wiring is testable without a RAW. Off-list sizes (the property is settable from code)
    /// fall back to the default rather than reaching the extractor.
    var extractorOptions: RecipeExtractor.Options {
        var options = RecipeExtractor.Options()
        if RecipeExtractor.Options.cubeSizeChoices.contains(cubeSize) {
            options.cubeSize = cubeSize
        }
        return options
    }

    // MARK: - Scratch files

    /// Every scratch `.cube` lives under here, one fresh subfolder per derive.
    ///
    /// A dedicated root rather than the bare temp directory, so a sweep can never touch a file
    /// LUTzy did not write. One subfolder per derive, so two windows deriving the same pair at the
    /// same size cannot overwrite each other's scratch. The cube keeps its readable name inside it.
    nonisolated static var scratchRoot: URL {
        FileManager.default.temporaryDirectory.appendingPathComponent("LUTzy Derived", isDirectory: true)
    }

    /// A new, unique scratch location for a cube named `name`. Creates its folder.
    nonisolated static func makeScratchURL(name: String, root: URL = scratchRoot) throws -> URL {
        let folder = root.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        return folder.appendingPathComponent("\(name).cube")
    }

    /// Remove a scratch cube. One made by `makeScratchURL` takes its per-derive folder with it;
    /// anything else (the test seam accepts any URL) loses only the file itself, never its parent.
    nonisolated static func removeScratch(at url: URL, root: URL = scratchRoot) {
        let folder = url.deletingLastPathComponent()
        let isOurs = folder.deletingLastPathComponent().resolvingSymlinksInPath().path
            == root.resolvingSymlinksInPath().path
        try? FileManager.default.removeItem(at: isOurs ? folder : url)
    }

    /// Remove scratch folders left behind by a process that quit before releasing its coordinator —
    /// ⌘Q does not deallocate, so `deinit` alone leaves the last derive of every session on disk.
    ///
    /// Age-gated rather than wiping the root: a second LUTzy process (two `swift run`s) may hold a
    /// live, unsaved derive there. A day comfortably outlasts any sheet anyone leaves open.
    nonisolated static func sweepStaleScratch(
        root: URL = scratchRoot, olderThan age: TimeInterval = 86_400, now: Date = Date()
    ) {
        let fm = FileManager.default
        guard let entries = try? fm.contentsOfDirectory(
            at: root, includingPropertiesForKeys: [.contentModificationDateKey]
        ) else { return }
        for entry in entries {
            let modified = (try? entry.resourceValues(forKeys: [.contentModificationDateKey]))?
                .contentModificationDate ?? .distantPast
            if now.timeIntervalSince(modified) > age {
                try? fm.removeItem(at: entry)
            }
        }
    }

    /// Runs `sweepStaleScratch` once per process, off the main actor, the first time a
    /// coordinator is made. A `static let` is lazily initialized exactly once, which is the guard.
    private nonisolated static let launchSweep: Task<Void, Never> = Task.detached(priority: .utility) {
        DeriveCoordinator.sweepStaleScratch()
    }

    // MARK: - Saving

    /// Ask where to put the derived LUT, defaulting to the configured LUT
    /// folder so the library picks it up on the next scan.
    func saveDialog(suggestedName: String? = nil) {
        guard let lut = derivedLUT, scratchURL != nil else {
            onStatus?("No derived LUT to save")
            return
        }

        let panel = NSSavePanel()
        panel.title = "Save Derived LUT"
        if let cubeType = UTType(filenameExtension: "cube") {
            panel.allowedContentTypes = [cubeType]
        }
        panel.nameFieldStringValue = (suggestedName ?? lut.name) + ".cube"
        if let folder = libraryFolder?() {
            panel.directoryURL = folder
        }

        guard panel.runModal() == .OK, let destination = panel.url else { return }

        do {
            try performSave(to: destination)
            onStatus?("Saved: \(destination.lastPathComponent)")
            onSaved?(destination)
        } catch {
            onError?("Save failed: \(error.localizedDescription)")
        }
    }

    /// Copy the scratch cube to `destination`, replacing anything already
    /// there. Panel-free, so tests can drive it directly.
    ///
    /// **Copy first, then swap.** This used to delete `destination` and then copy, so a copy that
    /// failed — the scratch file swept away, a full disk — had already destroyed the user's existing
    /// `.cube`. The cube is now staged in the system's item-replacement directory for that volume
    /// and swapped in only once it is complete, so a failure leaves the old file exactly as it was.
    /// The replacement directory rather than a sibling file because a sandboxed save panel grants
    /// access to the chosen file, not to the folder around it.
    func performSave(to destination: URL) throws {
        guard let scratch = scratchURL else { throw SaveError.nothingToSave }
        let fm = FileManager.default
        let stagingDirectory = try fm.url(
            for: .itemReplacementDirectory, in: .userDomainMask,
            appropriateFor: destination, create: true
        )
        defer { try? fm.removeItem(at: stagingDirectory) }
        let staged = stagingDirectory.appendingPathComponent(destination.lastPathComponent)
        try fm.copyItem(at: scratch, to: staged)

        if fm.fileExists(atPath: destination.path) {
            _ = try fm.replaceItemAt(destination, withItemAt: staged)
        } else {
            try fm.moveItem(at: staged, to: destination)
        }
    }

    enum SaveError: LocalizedError {
        case nothingToSave

        var errorDescription: String? {
            switch self {
            case .nothingToSave: return "No derived LUT to save"
            }
        }
    }

    // MARK: - Testing seam

    /// Install a derived result without running the extractor, so the save path
    /// can be tested without a RAW fixture.
    func setScratchResult(lut: CubeLUT, report: RecipeReport?, scratchURL: URL) {
        self.derivedLUT = lut
        self.report = report
        self.scratchURL = scratchURL
    }
}
