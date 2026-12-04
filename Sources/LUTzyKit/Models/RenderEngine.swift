import Foundation
import CoreImage
import CoreGraphics

/// What the app needs from a renderer, so a test can hand it something that is not the GPU.
///
/// The point of the protocol is not abstraction for its own sake — it is that once the view model
/// renders through this (Step 5), a test can drive the whole preview/export flow against a fake and
/// assert on *what was asked for* rather than on pixels. Pixel assertions belong to the engine's own
/// tests; everything above it should be testable without a Metal device.
///
/// `Sendable` because every conformer is crossed from the main actor. `actor RenderEngine` gets that
/// for free; a fake has to earn it.
protocol RenderEngining: Sendable {

    /// Rasterize `document` over `source` for display.
    ///
    /// Returns `sending` rather than a plain `CGImage?` because **`CGImage` is not `Sendable`**
    /// (verified against the SDK — there is no `@unchecked` conformance to lean on). Region-based
    /// isolation lets the freshly-created image leave the actor safely: the engine provably holds no
    /// other reference to it. The alternative — returning raw bytes and rebuilding a `CGImage` on the
    /// far side — would cost a copy of every preview frame to say the same thing.
    func makeCGImage(
        source: ImageSource,
        document: EditDocument,
        lut: CubeLUT?,
        scale: RenderScale,
        space: WorkingSpace
    ) async -> sending CGImage?

    /// Encode `document` over `source` to a file format's bytes.
    ///
    /// Returns `Data` for the caller to write, rather than taking a URL. File I/O is not the GPU's
    /// business, and keeping it out means the actor never touches the sandbox, the security-scoped
    /// bookmark, or a partially-written file.
    ///
    /// `metadata` decides which of the source's EXIF/TIFF/GPS/IPTC the file carries — see
    /// `ExportMetadata`. A requirement, not a default: an export path that forgot it would silently
    /// carry location the user asked to remove.
    func encode(
        source: ImageSource,
        document: EditDocument,
        lut: CubeLUT?,
        scale: RenderScale,
        format: ExportFormat,
        quality: CGFloat,
        space: WorkingSpace,
        metadata: ExportMetadata.Policy
    ) async throws -> Data

    /// Tally `document` over `source` into a 256-bin per-channel histogram.
    ///
    /// On the protocol rather than left to the caller because tallying needs a rasterizer, and the
    /// rasterizer is this actor. The alternative — handing the caller a `CIImage` to tally itself —
    /// is the old `ImageProcessor` shape, and it is what let the histogram describe a *different*
    /// image from the one on screen: it graded a full-resolution neutral decode with only the LUT,
    /// while the preview showed develop and adjustments too.
    ///
    /// `scale` should be the **display** scale, not a histogram-sized one, so the call reuses the
    /// engine's developed-source memo instead of evicting it; the tally buffer is capped separately
    /// by `maxDimension`.
    func histogram(
        source: ImageSource,
        document: EditDocument,
        lut: CubeLUT?,
        scale: RenderScale,
        space: WorkingSpace,
        maxDimension: Int
    ) async -> HistogramData?

    /// Drop every cached cube filter, because the bytes behind a `LUTID` may have changed.
    ///
    /// **On the protocol as of Step 9, so that the app calling it is assertable.** The engine has had
    /// this method since Step 4 and it was correct the whole time; the only caller was a test, and
    /// nothing above the actor could see whether it fired. Its absence became reachable in Step 9:
    /// saving a second derive over the same `.cube` path yields the same `LUTID`, so without this the
    /// cache keeps serving the first cube and the second save silently does nothing on screen.
    func invalidateLUTCache() async

    /// Whether this engine can apply `lut` — whether a cube filter for it builds, or is cached.
    ///
    /// Asked of the engine rather than of the file, because each engine has its own filter cache: a
    /// `.cube` deleted while selected still renders from a cached filter. So the screen engine's
    /// answer matches the picture on screen, and the export engine's matches what a file would get.
    func canApplyLUT(_ lut: CubeLUT, space: WorkingSpace) async -> Bool

    /// What this source's RAW decoder can do, and where its own defaults sit. `nil` for a non-RAW.
    ///
    /// On the protocol because the develop inspector needs it and cannot reach a `CIRAWFilter`:
    /// the flags live on a non-`Sendable` type confined to the actor (§4.5). Returning a value is
    /// the only way the panel can be gated on what the decoder actually supports.
    func rawCapabilities(for source: ImageSource) async -> RAWCapabilities?

    /// Drop what the engine is holding for the image on screen — its developed source and its
    /// preview RAW filter — because the window has closed it. Nothing else needs this: the next
    /// image replaces both anyway. On the protocol so Close Image's call is assertable.
    func releaseImage() async
}

/// The one `CIContext`.
///
/// **The GPU is the isolation boundary** (`docs/PHASE2_SPEC.md` §4.5). `CIImage`, `CIFilter` and
/// `CIContext` are born and die inside this actor; only `Sendable` values cross in — `EditDocument`,
/// `ImageSource`, `CubeLUT`, `WorkingSpace`, `RenderScale` — and a `sending CGImage?` or a `Data`
/// crosses out. That is what lets Step 8 turn strict concurrency on without a single `@unchecked`.
///
/// It deliberately does **not** decide *what* to render. `RenderPipeline.buildImage` is a pure
/// function that builds the graph; this evaluates it. Preview and export call the same builder and
/// differ only in `scale`, which is what makes their agreement structural rather than maintained
/// (§1).
///
/// Added in Step 4 **alongside** the old `ImageProcessor` path, which Steps 5–7 then cut over leaf by
/// leaf — preview, export, histogram — until nothing was left of it to delete. As of Step 7 this is
/// the **only type** that owns a `CIContext` in the render stack. `RecipeExtractor` keeps its own by
/// design (§3): it sits outside this stack, never imports `EditDocument`, and samples in a space
/// pinned to sRGB regardless of `WorkingSpace.current`. Two context-owning types in the module, one
/// in the render path, and `RenderStackTests` fails if a third appears.
///
/// **Two instances per window:** one for what is on screen and one for files (`forScreen()`,
/// `forExport()`). An actor runs one call at a time, so while both shared one instance a
/// full-resolution encode held it for its whole duration, and every preview frame queued behind it —
/// Export All froze the sliders for the length of the batch. Same type, same pipeline, same
/// rasterizer, so preview/export parity is unaffected; only the queue and the context's caching
/// policy differ.
///
/// **Per window, not per process.** These used to be two `static let`s shared by every window, and
/// the developed-source memo below holds one entry: two windows on different images evicted each
/// other's on every frame, so both re-decoded their file per render. A window now owns its engines,
/// and they — with the memo and the preview's `CIRAWFilter` — go when the window closes.
actor RenderEngine: RenderEngining {

    /// An engine for everything on screen in one window: previews, the comparison baseline, the
    /// histogram, and the RAW capability probe.
    static func forScreen() -> RenderEngine { RenderEngine() }

    /// An engine for one window's exports, single and batch, so encodes never queue in front of a
    /// preview frame. Does not cache intermediates: an export renders a full-resolution graph once,
    /// and keeping its intermediates would pin that memory for nothing.
    static func forExport() -> RenderEngine { RenderEngine(cachesIntermediates: false) }

    private let context: CIContext

    /// Cube filters, reused across renders. Lives here rather than on `CubeLUT` because it is mutable
    /// reference state: a `CIFilter` gets its `inputImage` written on every use, so it is only safe
    /// behind this actor's serialization (§4.5).
    private let lutCache = LUTFilterCache()

    /// - Parameter cachesIntermediates: Core Image's `.cacheIntermediates`. Worth having for a
    ///   context that re-renders the same graph as the user drags; not for one that renders each
    ///   graph once.
    init(cachesIntermediates: Bool = true) {
        // Matches `ImageProcessor`: Metal when there is a device, the CPU fallback when there isn't
        // (CI runners included).
        let options: [CIContextOption: Any] = [.cacheIntermediates: cachesIntermediates]
        if let device = MTLCreateSystemDefaultDevice() {
            self.context = CIContext(mtlDevice: device, options: options)
        } else {
            self.context = CIContext(options: options)
        }
    }

    /// Inject a context — for tests that need to pin the backend rather than take whatever the
    /// machine offers.
    init(context: CIContext) {
        self.context = context
    }

    // MARK: - Rendering

    func makeCGImage(
        source: ImageSource,
        document: EditDocument,
        lut: CubeLUT?,
        scale: RenderScale,
        space: WorkingSpace = .current
    ) -> sending CGImage? {
        // A superseded request skips the GPU entirely. An actor hop is not a cancellation point, so
        // a caller canceled while queued behind another render still arrives here; without this
        // check every LUT on a held ↓ — and every image on a held → — would be rasterized and
        // thrown away, and the backlog grows faster than the actor drains it. Checked once, on
        // entry: `createCGImage` itself cannot be interrupted, so there is no later point to poll.
        //
        // `encode` deliberately has no equivalent. Nothing cancels an export, and an export that
        // silently produced nothing would be worse than one that finished late.
        guard !Task.isCancelled else { return nil }
        guard let image = buildImage(source, document, lut, scale, space) else { return nil }
        let rect = Self.rasterRect(of: image.extent, crop: scale.cropRect)
        guard rect.isRasterizable else { return nil }

        // The color space is passed explicitly — this is the output-encoding half of the seam, and
        // omitting it is exactly the latent preview/export mismatch Step 1 closed.
        return context.createCGImage(image, from: rect, format: .RGBA8, colorSpace: space.cgColorSpace)
    }

    /// The pixel rectangle to rasterize: the whole extent, or — for a zoomed region — the part a
    /// normalized, **top-left-origin** crop covers, converted to Core Image's bottom-left space.
    ///
    /// Core Image evaluates lazily, so rasterizing a crop costs the crop's pixels, not the
    /// developed image's: a 100% view of a 60 MP file renders roughly what is on screen.
    static func rasterRect(of extent: CGRect, crop: CGRect?) -> CGRect {
        guard let crop else { return extent.integral }
        let rect = CGRect(
            x: extent.minX + crop.minX * extent.width,
            y: extent.minY + (1 - crop.maxY) * extent.height,
            width: crop.width * extent.width,
            height: crop.height * extent.height
        )
        return rect.intersection(extent).integral
    }

    func encode(
        source: ImageSource,
        document: EditDocument,
        lut: CubeLUT?,
        scale: RenderScale = .full,
        format: ExportFormat,
        quality: CGFloat = 0.95,
        space: WorkingSpace = .current,
        metadata: ExportMetadata.Policy = .fromSource(removingLocation: false)
    ) throws -> Data {
        // Before anything is developed, so a refused RAW export decodes nothing.
        try requireLUT(document.lut, lut, space)
        guard let graded = buildImage(source, document, lut, scale, space) else {
            throw ImageError.processingFailed
        }
        guard graded.extent.isRasterizable else {
            throw ImageError.processingFailed
        }
        // The encoders write whatever is in `properties`. Replace it outright, so the file carries
        // what the policy says and not whatever happened to survive the filter graph.
        let image = graded.settingProperties(ExportMetadata.properties(
            for: source.backing, policy: metadata, pixelSize: graded.extent.integral.size
        ))
        let colorSpace = space.cgColorSpace

        switch format {
        case .tiff:
            guard let data = context.tiffRepresentation(
                of: image, format: .RGBA16, colorSpace: colorSpace
            ) else { throw ImageError.exportFailed }
            return data

        case .jpeg:
            guard let data = context.jpegRepresentation(
                of: image, colorSpace: colorSpace,
                options: [kCGImageDestinationLossyCompressionQuality as CIImageRepresentationOption: quality]
            ) else { throw ImageError.exportFailed }
            return data

        case .png:
            guard let data = context.pngRepresentation(
                of: image, format: .RGBA8, colorSpace: colorSpace
            ) else { throw ImageError.exportFailed }
            return data
        }
    }

    // MARK: - Histogram

    /// Tally the rendered document into 256 bins per channel.
    ///
    /// The image is rendered to a downscaled RGBA8 buffer first — `maxDimension` caps the longest
    /// side so this stays a few milliseconds even for a 60 MP source, while staying representative.
    ///
    /// `scale` is the caller's *display* scale on purpose. The developed-source memo is keyed on it
    /// (§6, "the cutover's one real trap"), so asking for a histogram at some private 512 px scale
    /// would evict the preview's entry on every tally and re-develop the RAW on the next frame —
    /// turning a cheap panel into a per-frame decode. Rendering the same graph the preview renders
    /// and shrinking only the tally buffer keeps both on one memo entry.
    ///
    /// The buffer is rendered in `space` for the same reason `makeCGImage` is: the histogram should
    /// describe the pixels the user is looking at, not a differently-encoded copy of them.
    func histogram(
        source: ImageSource,
        document: EditDocument,
        lut: CubeLUT?,
        scale: RenderScale,
        space: WorkingSpace = .current,
        maxDimension: Int = 512
    ) -> HistogramData? {
        // Same reason as `makeCGImage`: a tally for a frame that has already been replaced is
        // superseded work, and `histogramTask` is canceled on every new request.
        guard !Task.isCancelled else { return nil }
        guard maxDimension > 0, let image = buildImage(source, document, lut, scale, space) else {
            return nil
        }
        let extent = image.extent
        guard extent.isRasterizable else { return nil }

        let factor = min(
            CGFloat(maxDimension) / extent.width,
            CGFloat(maxDimension) / extent.height,
            1.0
        )
        let scaled = image.transformed(by: CGAffineTransform(scaleX: factor, y: factor))
        let rect = scaled.extent.integral
        guard rect.isRasterizable else { return nil }

        let width = Int(rect.width)
        let height = Int(rect.height)
        let bytesPerRow = width * 4
        var bytes = [UInt8](repeating: 0, count: height * bytesPerRow)
        bytes.withUnsafeMutableBytes { ptr in
            guard let base = ptr.baseAddress else { return }
            context.render(
                scaled, toBitmap: base, rowBytes: bytesPerRow, bounds: rect,
                format: .RGBA8, colorSpace: space.cgColorSpace
            )
        }
        return HistogramData(rgba8: bytes, width: width, height: height, bytesPerRow: bytesPerRow)
    }

    // MARK: - RAW capabilities

    /// Build a throwaway `CIRAWFilter` and read its flags and its own defaults.
    ///
    /// **`outputImage` is deliberately never touched.** That is the difference between ~25 ms and
    /// ~183 ms on a 30 MB DNG (measured; see the Step 10a design doc), and it is why this can run on
    /// every image open without being felt. It also leaves the developed-source memo alone — a
    /// capability question must not evict the image the user is looking at.
    ///
    /// **A gated seed is read only when its gate is open.** Every property below the `is*Supported`
    /// line is a knob this particular decoder may not offer, and what an unoffered property returns is
    /// not a default the panel should show — it is nothing at all. Where the gate is shut the seed
    /// stays at `RAWCapabilities`' own default, which no control can reach anyway: `supports(_:)`
    /// withdraws the control on the same flag.
    func rawCapabilities(for source: ImageSource) -> RAWCapabilities? {
        guard case .raw = source.kind else { return nil }
        guard let filter = RenderPipeline.rawFilter(for: source.backing) else { return nil }

        return RAWCapabilities(
            isSharpnessSupported: filter.isSharpnessSupported,
            isContrastSupported: filter.isContrastSupported,
            isDetailSupported: filter.isDetailSupported,
            isMoireReductionSupported: filter.isMoireReductionSupported,
            isLocalToneMapSupported: filter.isLocalToneMapSupported,
            isLuminanceNoiseReductionSupported: filter.isLuminanceNoiseReductionSupported,
            isColorNoiseReductionSupported: filter.isColorNoiseReductionSupported,
            isLensCorrectionSupported: filter.isLensCorrectionSupported,
            isHighlightRecoverySupported: filter.isHighlightRecoverySupported,
            asShotTemperature: Double(filter.neutralTemperature),
            asShotTint: Double(filter.neutralTint),
            baselineExposure: Double(filter.baselineExposure),
            shadowBias: Double(filter.shadowBias),
            sharpnessAmount: filter.isSharpnessSupported ? Double(filter.sharpnessAmount) : 0,
            contrastAmount: filter.isContrastSupported ? Double(filter.contrastAmount) : 0,
            detailAmount: filter.isDetailSupported ? Double(filter.detailAmount) : 0,
            moireReductionAmount:
                filter.isMoireReductionSupported ? Double(filter.moireReductionAmount) : 0,
            localToneMapAmount:
                filter.isLocalToneMapSupported ? Double(filter.localToneMapAmount) : 0,
            luminanceNoiseReductionAmount: filter.isLuminanceNoiseReductionSupported
                ? Double(filter.luminanceNoiseReductionAmount) : 0,
            colorNoiseReductionAmount: filter.isColorNoiseReductionSupported
                ? Double(filter.colorNoiseReductionAmount) : 0,
            lensCorrectionEnabled:
                filter.isLensCorrectionSupported ? filter.isLensCorrectionEnabled : false
        )
    }

    // MARK: - Cache

    /// Drop every cached cube filter. For a library rescan: a `LUTID` is a file path, so a `.cube`
    /// edited in place keeps its ID and would otherwise keep serving the old cube.
    func invalidateLUTCache() {
        lutCache.removeAll()
    }

    /// How many cube filters are held. Internal for the tests that prove the cache is actually being
    /// used across renders rather than rebuilt each time — there is no other way to observe it from
    /// outside, and a silently-bypassed cache is invisible in the output.
    var cachedFilterCount: Int { lutCache.count }

    func canApplyLUT(_ lut: CubeLUT, space: WorkingSpace) -> Bool {
        lutCache.filter(for: lut, space: space) != nil
    }

    /// **An export refuses a LUT it cannot apply**, rather than writing the image without it.
    ///
    /// The pipeline renders an unresolvable LUT as no LUT (`RenderPipeline.buildImage`), which is
    /// right for a preview drawn sixty times a second and wrong for a file: Export used to write an
    /// ungraded image, named after the LUT, and report success (`docs/CODE_REVIEW.md` B30). Asked
    /// here, of the same cache the render would use, so the refusal and the render cannot disagree.
    /// A LUT at zero strength, or none, contributes nothing and is never refused.
    private func requireLUT(_ settings: LUTSettings, _ lut: CubeLUT?, _ space: WorkingSpace) throws {
        guard !settings.isIdentity, let id = settings.lutID else { return }
        guard let lut, canApplyLUT(lut, space: space) else {
            throw ImageError.lutUnavailable(lut?.name ?? id.displayName)
        }
    }

    // MARK: - Private

    /// One funnel, so preview and export cannot diverge in how they build the graph — only in the
    /// scale they ask for.
    private func buildImage(
        _ source: ImageSource,
        _ document: EditDocument,
        _ lut: CubeLUT?,
        _ scale: RenderScale,
        _ space: WorkingSpace
    ) -> CIImage? {
        guard let developed = developedSource(source, document.rawDevelop, scale) else { return nil }
        return RenderPipeline.buildImage(
            developed: developed, document: document, lut: lut, space: space, lutCache: lutCache
        )
    }

    // MARK: - The developed-source memo

    private struct DevelopedKey: Equatable {
        let source: ImageSource
        let rawDevelop: RAWDevelopSettings
        let scale: RenderScale
    }

    private var developedKey: DevelopedKey?
    private var developedImage: CIImage?

    /// How many times the on-screen developed source was rebuilt rather than reused. Internal for
    /// the tests that pin that a pan — a new visible rectangle at the same zoom — reuses it.
    private(set) var developedSourcesBuilt = 0

    /// The source stage, memoized for **preview** renders.
    ///
    /// This exists for one measured reason. Core Image caches decoded intermediates against the
    /// `CIImage` instance, so handing it a freshly-built source every render means re-decoding the
    /// file every render. Measured per preview render, rebuilding versus reusing:
    ///
    /// | source | rebuild | reuse |
    /// |---|---|---|
    /// | 30 MB DNG | 63 ms | 0.7 ms |
    /// | 6000×4000 | 156 ms | 0.6 ms |
    ///
    /// An intensity drag is many renders, so without this the cutover would be a plainly visible
    /// regression — the one thing Step 5 must not ship.
    ///
    /// **Only preview scales are memoized.** Export runs once per user action, so it has nothing to
    /// gain, and holding a full-resolution developed image between exports would pin Core Image's
    /// full-resolution intermediates for as long as the engine lives.
    ///
    /// A single entry, because the user is looking at one image at a time: changing image, develop
    /// settings, or preview size replaces it. Nothing is retained once the next image is opened.
    private func developedSource(
        _ source: ImageSource,
        _ rawDevelop: RAWDevelopSettings,
        _ scale: RenderScale
    ) -> CIImage? {
        guard scale.isOnScreen else {
            return RenderPipeline.developedSource(source, rawDevelop: rawDevelop, scale: scale)
        }
        // Keyed on the development scale: a zoomed region's visible rectangle is applied after this
        // stage, so every pan at one zoom shares the entry.
        let scale = scale.developmentKey
        let key = DevelopedKey(source: source, rawDevelop: rawDevelop, scale: scale)
        if key == developedKey, let developedImage { return developedImage }

        // A miss replaces the entry, so let go of it first rather than hold two developed images at
        // the peak. And a preview RAW filter kept for a *different* file is dead weight: moving from
        // a RAW to a JPEG used to leave the RAW's decoder, and everything it had decoded, held
        // until the next RAW came along.
        developedKey = nil
        developedImage = nil
        if rawFilterEntry?.source != source { rawFilterEntry = nil }

        let developed: CIImage?
        switch source.kind {
        case .raw:
            developed = developedRAWPreview(source, rawDevelop, scale)
        case .standard:
            developed = RenderPipeline.developedSource(source, rawDevelop: rawDevelop, scale: scale)
        }
        guard let image = developed else { return nil }

        developedSourcesBuilt += 1
        developedKey = key
        developedImage = image
        return image
    }

    // MARK: - The preview's RAW filter

    /// The `CIRAWFilter` behind the current RAW preview, and the develop settings it was last
    /// configured with.
    private struct RAWFilterEntry {
        let source: ImageSource
        let filter: CIRAWFilter
        var applied: RAWDevelopSettings
    }

    private var rawFilterEntry: RAWFilterEntry?

    /// How many preview RAW filters have been built from the file, and how many renders reconfigured
    /// the one already held. Internal for the tests: like `cachedFilterCount`, a reuse that silently
    /// stopped happening is invisible in the pixels.
    private(set) var rawFiltersBuilt = 0
    private(set) var rawFilterReuses = 0

    /// Develop a RAW for the preview, **reconfiguring the filter already held** when it can.
    ///
    /// The developed-source memo above covers renders whose develop settings did not move — a LUT or
    /// adjustment drag. A develop drag misses it on every tick, and before this each miss built a
    /// new `CIRAWFilter` from the file: re-opening and re-parsing a RAW tens of times a second. Now
    /// the filter for the open image is kept, and a develop change re-runs `apply(to:)` on it.
    ///
    /// Reuse requires the same source, and that the new settings clear no field the old ones set —
    /// `RAWDevelopSettings.canBeApplied(over:)` explains why a Reset has to rebuild. Every other case
    /// builds a fresh filter, exactly as before, so the worst case is the old cost.
    ///
    /// **The scale is not part of the condition.** It used to be, and a pinch or a window resize
    /// changes the scale on every tick — so each tick re-opened the file. `scaleFactor` is just
    /// another property of the filter, set per render by `RenderPipeline.applyScale` on both paths.
    ///
    /// **Preview only.** Export builds its own filter per call through `RenderPipeline`, so nothing a
    /// preview drag did to this filter can reach a file.
    private func developedRAWPreview(
        _ source: ImageSource,
        _ rawDevelop: RAWDevelopSettings,
        _ scale: RenderScale
    ) -> CIImage? {
        if let entry = rawFilterEntry, entry.source == source,
           rawDevelop.canBeApplied(over: entry.applied) {
            rawDevelop.apply(to: entry.filter)
            RenderPipeline.applyScale(scale, to: entry.filter)
            rawFilterEntry?.applied = rawDevelop
            rawFilterReuses += 1
            return entry.filter.outputImage
        }

        guard let filter = RenderPipeline.rawFilter(for: source.backing) else {
            rawFilterEntry = nil
            return nil
        }
        rawFiltersBuilt += 1
        let image = RenderPipeline.configure(filter, rawDevelop: rawDevelop, scale: scale)
        rawFilterEntry = RAWFilterEntry(source: source, filter: filter, applied: rawDevelop)
        return image
    }

    func releaseImage() {
        developedKey = nil
        developedImage = nil
        rawFilterEntry = nil
    }

    /// Whether a developed source is memoized. Internal for the test that pins Close Image releases
    /// it.
    var holdsDevelopedSource: Bool { developedImage != nil }

    /// Whether a preview `CIRAWFilter` is being kept. Internal for the test that pins it is let go
    /// once the image on screen is no longer that RAW.
    var holdsPreviewRAWFilter: Bool { rawFilterEntry != nil }
}
