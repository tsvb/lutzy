import Foundation
import CoreImage
import AppKit
import Observation

/// Owns everything about writing images to disk: the single export, the batch
/// run, and the naming rules both share.
///
/// Each operation is split in two — a `perform…` core that takes an explicit
/// destination, and a thin `…Dialog` wrapper that runs the panel and calls it.
/// The panels can't run headless, so that seam is what makes export testable
/// at all.
///
/// Status and error text goes out through `onStatus`/`onError` rather than
/// being written here: the status bar and the alert belong to `AppViewModel`,
/// and this type has no business deciding how a failure is presented.
///
/// **Step 6 cut both paths over to `RenderEngine`.** Neither one takes a `CIImage` any more: they
/// take the `ImageSource` and the `EditDocument` and ask the engine to encode at `.full`. That is
/// what makes an export honor develop and adjustments — before, the single path graded a
/// full-resolution neutral decode with only the LUT, and the batch path independently reproduced the
/// same omission with its own `loadImage` + `apply`. Two places to forget the same thing is exactly
/// why the fix is "hand the document to the one funnel" rather than "remember to grade twice".
///
/// It also removes the `[processor]` capture into `Task.detached` that §2 of the spec flags: the
/// non-`Sendable` singleton is gone from both loops, and the work now happens inside the actor that
/// owns the context.
@Observable
@MainActor
final class ExportCoordinator {

    var format: ExportFormat = .jpeg
    private(set) var isExporting: Bool = false
    /// Progress (0...1) during a multi-image "Export All" run.
    private(set) var batchProgress: Double = 0

    @ObservationIgnored var onStatus: ((String) -> Void)?
    @ObservationIgnored var onError: ((String) -> Void)?

    /// The renderer. `any RenderEngining` rather than the concrete actor for the same reason
    /// `AppViewModel` holds one: a test can then assert *what was asked to be encoded* — which
    /// document, at which scale, in which format — without a GPU or a file on disk.
    private let engine: any RenderEngining

    /// Where `options` are read from. Injectable so tests use a private suite.
    private let defaults: UserDefaults

    /// Quality and size, read fresh for every export so a change in Settings applies at once.
    var options: ExportOptions { ExportOptions(defaults: defaults) }

    /// Whether Export All is running, as opposed to a single export: the status bar shows progress
    /// and a Cancel button only for a batch.
    private(set) var isBatchExporting = false

    /// Set by `cancelBatchExport()`; the batch loop stops before its next image.
    private var isCancelingBatch = false

    /// The most recent finished export: what the status bar said about it, and what to reveal.
    ///
    /// The message is kept so the status bar can offer "Show in Finder" only while it is still
    /// showing *this* export's result — the next status message replaces it, and the button with it,
    /// without anything having to clear this.
    private(set) var lastExport: (message: String, location: URL)?

    init(engine: any RenderEngining = RenderEngine.forExport(), defaults: UserDefaults = .standard) {
        self.engine = engine
        self.defaults = defaults
        // Launch default from Settings (⌘,). Read once: see `AppPreference`.
        if let raw = UserDefaults.standard.string(forKey: AppPreference.defaultExportFormat),
           let format = ExportFormat(rawValue: raw) {
            self.format = format
        }
    }


    // MARK: - Types

    /// One image to export, reduced to the `Sendable` bits. Deliberately not
    /// `ImageCollection.Item`: that carries an `NSImage` thumbnail we don't
    /// want crossing an actor boundary.
    struct BatchItem: Sendable {
        let url: URL?
        let data: Data?
        let name: String
        /// This image's own RAW develop, replacing the batch document's when set (Step 11: the look
        /// is shared across images, develop is not). `AppViewModel` always sets it; `nil` keeps the
        /// document's. Ignored for a non-RAW image.
        let develop: RAWDevelopSettings?

        init(url: URL?, data: Data?, name: String, develop: RAWDevelopSettings? = nil) {
            self.url = url
            self.data = data
            self.name = name
            self.develop = develop
        }
    }

    struct BatchOutcome: Equatable {
        let exported: Int
        let failed: Int
        let total: Int
        /// Stopped by `cancelBatchExport()` before reaching the end.
        var canceled = false
        /// Never started: another export was already running. See `refuseIfBusy()`.
        var refused = false
        /// The LUT could not be applied — refused before the first image, or stopped when its file
        /// went missing mid-run. Carries the LUT's name. See `lutRefusal(document:lut:)`.
        var lutUnavailable: String? = nil
    }

    /// The status shown when an export is asked for while one is running.
    static let busyMessage = "Already exporting — wait for it to finish"

    /// Refuse a second export while one is running, and say so.
    ///
    /// Only the toolbar's Export All button was disabled during an export; ⌘S and ⌘⇧E were not.
    /// Two overlapping runs shared `isCancelingBatch`, cleared each other's `isExporting` (hiding a
    /// running batch's Cancel button), and could both pick the same export name, which was then
    /// chosen before the encode's `await` and written after it. One export at a time closed all
    /// three; the name is now also taken only as the file lands (`writeUniqueExport`), which is what
    /// covers two *windows*, each with its own coordinator. The menu items are disabled during an export too (`ExportMenuItems`), but this guard
    /// is what holds: it covers every caller, not only the menu.
    private func refuseIfBusy() -> Bool {
        guard isExporting else { return false }
        onStatus?(Self.busyMessage)
        return true
    }

    // MARK: - Naming

    // Pure and `nonisolated`: the batch loop needs them off the main actor.

    /// `‹photo›_‹LUT name›` — the shared stem for both export paths. Spaces in
    /// the LUT name become underscores so the result is shell-friendly.
    nonisolated static func exportBaseName(source: String, lut: CubeLUT?) -> String {
        let suffix = lut.map { "_" + $0.name.replacingOccurrences(of: " ", with: "_") } ?? ""
        return source + suffix
    }

    nonisolated static func defaultFileName(
        source: String,
        lut: CubeLUT?,
        format: ExportFormat
    ) -> String {
        exportBaseName(source: source, lut: lut) + "." + format.fileExtension
    }

    // MARK: - A LUT that cannot be applied

    /// Why exporting `document` with `lut` would be refused, or `nil` if it would not be.
    ///
    /// A LUT that is set, at more than zero strength, and that this coordinator's engine cannot
    /// apply — its file moved, deleted, or changed since the scan, or a reference the library no
    /// longer resolves. Export used to write such an image ungraded, named after the LUT, and report
    /// success (B30). Asked of the **export** engine, whose filter cache is the one a file would be
    /// rendered with. The dialogs ask before showing a panel, so nobody picks a destination for an
    /// export that cannot happen; `RenderEngine.encode` refuses again regardless, which is what
    /// covers a file that goes missing after the question.
    func lutRefusal(document: EditDocument, lut: CubeLUT?) async -> ImageError? {
        guard !document.lut.isIdentity, let id = document.lut.lutID else { return nil }
        if let lut, await engine.canApplyLUT(lut, space: .current) { return nil }
        return .lutUnavailable(lut?.name ?? id.displayName)
    }

    // MARK: - Single export

    /// Ask for a destination, then export. `suggestedBaseName` is the stem; the
    /// extension comes from the current format.
    func exportDialog(
        source: ImageSource,
        document: EditDocument,
        lut: CubeLUT?,
        suggestedBaseName: String
    ) {
        guard !refuseIfBusy() else { return }
        Task {
            if let refusal = await lutRefusal(document: document, lut: lut) {
                onError?(refusal.localizedDescription)
                return
            }
            let panel = NSSavePanel()
            panel.title = "Export"
            panel.nameFieldStringValue = suggestedBaseName + "." + format.fileExtension
            panel.allowedContentTypes = [format.utType]

            guard panel.runModal() == .OK, let url = panel.url else { return }
            performExport(source: source, document: document, lut: lut, to: url)
        }
    }

    /// Encode `document` over `source` at full resolution and write it to `url`.
    /// Panel-free, so tests can drive it directly.
    ///
    /// The encode happens inside the engine; the *write* deliberately does not. File I/O is not the
    /// GPU's business, and keeping it out here means the actor never touches the sandbox or a
    /// half-written file (`RenderEngining.encode` returns `Data` for exactly this reason).
    func performExport(
        source: ImageSource,
        document: EditDocument,
        lut: CubeLUT?,
        to url: URL
    ) {
        guard !refuseIfBusy() else { return }
        isExporting = true
        onStatus?("Exporting...")
        let options = self.options

        Task { [engine, format] in
            do {
                let data = try await engine.encode(
                    source: source, document: document, lut: lut, scale: options.scale,
                    format: format, quality: CGFloat(options.jpegQuality), space: .current,
                    metadata: options.metadataPolicy
                )
                try await Self.write(data, to: url)
                self.isExporting = false
                self.finish("Exported: \(url.lastPathComponent)", revealing: url)
            } catch {
                self.isExporting = false
                self.onError?("Export failed: \(error.localizedDescription)")
            }
        }
    }

    // MARK: - Batch export

    /// Ask for a folder, then render `document` over every item and write the
    /// results into it.
    func batchExportDialog(items: [BatchItem], document: EditDocument, lut: CubeLUT?) {
        guard !items.isEmpty else {
            onStatus?("Import a set of images first (Export All works on the filmstrip)")
            return
        }
        guard !refuseIfBusy() else { return }

        Task {
            if let refusal = await lutRefusal(document: document, lut: lut) {
                onError?(refusal.localizedDescription)
                return
            }
            let panel = NSOpenPanel()
            panel.title = "Choose Export Folder"
            panel.prompt = "Export Here"
            panel.canChooseFiles = false
            panel.canChooseDirectories = true
            panel.canCreateDirectories = true
            panel.allowsMultipleSelection = false
            guard panel.runModal() == .OK, let folder = panel.url else { return }

            await performBatchExport(items, document: document, lut: lut, to: folder)
        }
    }

    /// The batch core. Renders each item through the engine with progress; an
    /// image that fails to decode or encode is counted and skipped, never
    /// aborting the run. Returns the tally so callers (and tests) can assert on it.
    ///
    /// The same look for every image — one look auditioned across a folder (§8.4) — with each
    /// item's own RAW develop in place of the document's when the item carries one (Step 11).
    ///
    /// **Not memoized, deliberately.** The engine's developed-source memo only covers preview
    /// scales; a batch renders N *different* images at `.full`, so a memo would hold one
    /// full-resolution intermediate per item and never see a hit. See §6.
    @discardableResult
    func performBatchExport(
        _ items: [BatchItem],
        document: EditDocument,
        lut: CubeLUT?,
        to folder: URL
    ) async -> BatchOutcome {
        if refuseIfBusy() {
            return BatchOutcome(exported: 0, failed: 0, total: items.count, refused: true)
        }
        isExporting = true
        isBatchExporting = true
        isCancelingBatch = false
        batchProgress = 0
        let total = items.count

        // Once, before the first image: every image gets the same LUT, so if it cannot be applied
        // to one it cannot be applied to any, and "0 of N (N failed)" would hide why. Asked after
        // the busy flags are set, so a second export cannot start during the question.
        if let refusal = await lutRefusal(document: document, lut: lut),
           case .lutUnavailable(let name) = refusal {
            isExporting = false
            isBatchExporting = false
            onError?(refusal.localizedDescription)
            return BatchOutcome(exported: 0, failed: 0, total: total, lutUnavailable: name)
        }
        onStatus?("Exporting 0 of \(total)…")

        let fmt = format
        let options = self.options
        var exported = 0
        var failed = 0
        var canceled = false
        var lutLost: String?

        for (index, item) in items.enumerated() {
            // Checked between images, never during one: an encode cannot be interrupted, and a
            // file half-written to disk is worse than one more finished export.
            if isCancelingBatch {
                canceled = true
                break
            }
            if let source = Self.source(for: item) {
                let base = Self.exportBaseName(source: item.name, lut: lut)
                var itemDocument = document
                if let develop = item.develop { itemDocument.rawDevelop = develop }
                do {
                    let data = try await engine.encode(
                        source: source, document: itemDocument, lut: lut, scale: options.scale,
                        format: fmt, quality: CGFloat(options.jpegQuality), space: .current,
                        metadata: options.metadataPolicy
                    )
                    // Named as it is written, not before the encode: see `writeUniqueExport`.
                    try await Self.write(data, into: folder, base: base, ext: fmt.fileExtension)
                    exported += 1
                } catch ImageError.lutUnavailable(let name) {
                    // The file went missing mid-run. Every image after this one would fail the same
                    // way, so stop here and say why, keeping what was already written.
                    lutLost = name
                    break
                } catch {
                    failed += 1
                }
            } else {
                failed += 1
            }

            let done = index + 1
            batchProgress = Double(done) / Double(total)
            // Once a cancel is pending the status bar says so, and a progress line must not take
            // its place: "Exporting 2 of 5…" reads as though the batch is carrying on.
            if !isCancelingBatch {
                onStatus?("Exporting \(done) of \(total)…")
            }
        }

        let outcome = BatchOutcome(exported: exported, failed: failed, total: total, canceled: canceled,
                                   lutUnavailable: lutLost)
        if let lutLost { onError?(ImageError.lutUnavailable(lutLost).localizedDescription) }
        isExporting = false
        isBatchExporting = false
        isCancelingBatch = false
        batchProgress = 0
        finish(Self.summary(for: outcome, folder: folder), revealing: folder)
        return outcome
    }

    /// Stop Export All before its next image. The image being encoded finishes and is kept; the
    /// summary says how far it got. A no-op when no batch is running.
    func cancelBatchExport() {
        guard isBatchExporting else { return }
        isCancelingBatch = true
        onStatus?("Canceling after this image…")
    }

    /// Report a finished export and remember what to reveal for it.
    private func finish(_ message: String, revealing location: URL) {
        lastExport = (message, location)
        onStatus?(message)
    }

    /// Write off the main actor.
    ///
    /// Both loops are `@MainActor` now that the encode happens inside `RenderEngine` rather than in a
    /// detached task — but a full-resolution 16-bit TIFF is hundreds of megabytes, and handing that
    /// to the main thread would stutter the window for exactly as long as the disk takes. `Data` and
    /// `URL` are `Sendable`, so getting it off costs nothing.
    private static func write(_ data: Data, to url: URL) async throws {
        // Atomic: written beside the destination and renamed into place, so a quit or a failure
        // mid-write never leaves a truncated image under the export's name.
        try await Task.detached(priority: .userInitiated) { try data.write(to: url, options: .atomic) }.value
    }

    /// Export All's write: off the main actor like `write(_:to:)`, and under the first free name
    /// in `folder` at the moment the file lands. Returns where that was.
    @discardableResult
    private static func write(_ data: Data, into folder: URL, base: String, ext: String) async throws -> URL {
        try await Task.detached(priority: .userInitiated) {
            try writeUniqueExport(data, in: folder, base: base, ext: ext)
        }.value
    }

    /// How to reproduce a batch item, as an `ImageSource`.
    ///
    /// `nativeExtent` is `.zero` because a batch export never measures one: the extent exists so a
    /// *preview* can compute a downscale factor without decoding twice, and `RenderScale.full`
    /// returns 1.0 regardless. The pipeline reads the decoder's own size anyway, never this field
    /// (`RenderPipeline.developedSource`), so decoding every file up front just to fill it in would
    /// be pure cost.
    private static func source(for item: BatchItem) -> ImageSource? {
        if let url = item.url { return ImageSource(url: url, nativeExtent: .zero) }
        if let data = item.data { return ImageSource(data: data, nativeExtent: .zero) }
        return nil
    }

    /// The line shown when a batch finishes.
    nonisolated static func summary(for outcome: BatchOutcome, folder: URL) -> String {
        let destination = folder.lastPathComponent
        if let name = outcome.lutUnavailable {
            return "Stopped: the LUT “\(name)” can’t be read — exported \(outcome.exported) of \(outcome.total) to \(destination)"
        }
        if outcome.canceled {
            let failures = outcome.failed == 0 ? "" : " (\(outcome.failed) failed)"
            return "Canceled — exported \(outcome.exported) of \(outcome.total)\(failures) to \(destination)"
        }
        if outcome.failed == 0 {
            let plural = outcome.exported == 1 ? "" : "s"
            return "Exported \(outcome.exported) image\(plural) to \(destination)"
        }
        return "Exported \(outcome.exported) of \(outcome.total) (\(outcome.failed) failed) to \(destination)"
    }
}

// MARK: - Naming helpers

/// Write `data` into `folder` as `base.ext` — or `base 2.ext`, `base 3.ext`, … — under the first name
/// that is free **when the file lands**, and return where it went.
///
/// Export All used to choose the name before the encode's `await` and write after it, with
/// `.atomic`, which replaces whatever is there. Two windows exporting into one folder each have their
/// own `ExportCoordinator`, so both chose `photo.jpg` and the later write quietly replaced the earlier
/// (B26). Anything else saving into the folder mid-encode — a ⌘S from another window, another app —
/// was replaced the same way. Now the name is taken at the instant of the write, by a rename that
/// fails rather than replaces: nothing that is already in the folder is ever overwritten.
///
/// Still all-or-nothing: the bytes go to a hidden staging file in the same folder first and are
/// renamed into place, so a quit or a failure never leaves a truncated image under the export's
/// name. `nonisolated` and synchronous: it is file-system work, run from a detached task.
///
/// `renameExclusively` is the step that claims a name; tests inject one to reach the fallback.
nonisolated func writeUniqueExport(
    _ data: Data,
    in folder: URL,
    base: String,
    ext: String,
    renameExclusively: (_ from: String, _ to: String) -> Int32 = renameWithoutReplacing
) throws -> URL {
    let fm = FileManager.default
    let staging = folder.appendingPathComponent(".lutzy-\(UUID().uuidString).partial")
    try data.write(to: staging, options: .withoutOverwriting)
    var placed = false
    defer { if !placed { try? fm.removeItem(at: staging) } }

    var n = 1
    while true {
        let candidate = folder.appendingPathComponent(n == 1 ? "\(base).\(ext)" : "\(base) \(n).\(ext)")
        // A name already on disk is skipped without trying it, so a folder of earlier exports
        // costs a `stat` per name rather than a failed rename.
        if !fm.fileExists(atPath: candidate.path) {
            switch renameExclusively(staging.path, candidate.path) {
            case 0:
                placed = true
                return candidate
            case EEXIST:
                break  // taken since the check: try the next name
            case ENOTSUP, EINVAL:
                // A volume without exclusive rename (some network and FAT volumes).
                if try claimThenReplace(staging, at: candidate) {
                    placed = true
                    return candidate
                }
            case let code:
                throw POSIXError(POSIXErrorCode(rawValue: code) ?? .EIO)
            }
        }
        n += 1
    }
}

/// `rename(2)` that fails with `EEXIST` instead of replacing an existing file. Returns 0 or `errno`.
nonisolated func renameWithoutReplacing(_ from: String, _ to: String) -> Int32 {
    renamex_np(from, to, UInt32(RENAME_EXCL)) == 0 ? 0 : errno
}

/// The fallback for a volume without `RENAME_EXCL`: claim the name by creating it exclusively
/// (`O_EXCL`, which every volume honors), then rename the staged file over that empty claim — our own
/// file, so the replace is safe and the result is still atomic. `false` if the name was taken.
private nonisolated func claimThenReplace(_ staging: URL, at candidate: URL) throws -> Bool {
    let fd = open(candidate.path, O_WRONLY | O_CREAT | O_EXCL, 0o644)
    if fd < 0 {
        if errno == EEXIST { return false }
        throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
    }
    close(fd)
    if rename(staging.path, candidate.path) != 0 {
        let code = errno
        unlink(candidate.path)
        throw POSIXError(POSIXErrorCode(rawValue: code) ?? .EIO)
    }
    return true
}
