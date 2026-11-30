import Foundation
import CoreGraphics

/// How an export is encoded: JPEG quality, and an optional cap on the long edge.
///
/// Both used to be fixed — quality at 0.95, size at full resolution — with no way to change either.
/// They live in Settings (⌘,) rather than in a sheet before every export: they are standing
/// preferences, like the format, and asking each time would put a dialog in front of ⌘S.
///
/// Read from `UserDefaults` **at the start of each export**, not cached, so a change in Settings
/// applies to the next export without a relaunch. The defaults are injectable so tests can use a
/// private suite.
struct ExportOptions: Equatable, Sendable {

    /// JPEG compression quality, 0.5…1. Ignored by TIFF and PNG, which are lossless.
    var jpegQuality: Double = ExportOptions.defaultJPEGQuality

    /// The longest side of the exported image in pixels, or `nil` for the file's full resolution.
    /// Never upscales: a smaller source exports at its own size.
    var maxLongEdge: Int?

    /// Carry the source photo's metadata (capture date, camera, lens, exposure, location) onto the
    /// export. See `ExportMetadata`. On by default: losing it was a defect, not a choice.
    var includesMetadata: Bool = true

    /// Drop GPS coordinates from the carried metadata — for sharing a photo without where it was taken.
    /// Has no effect when `includesMetadata` is off, since nothing is carried then.
    var removesLocation: Bool = false

    static let defaultJPEGQuality = 0.95
    static let jpegQualityRange: ClosedRange<Double> = 0.5...1

    /// The long-edge sizes Settings offers. Full resolution is the default and is `nil`, not a size.
    static let longEdgeChoices = [4096, 3072, 2048, 1600, 1080]

    init(
        jpegQuality: Double = ExportOptions.defaultJPEGQuality,
        maxLongEdge: Int? = nil,
        includesMetadata: Bool = true,
        removesLocation: Bool = false
    ) {
        self.jpegQuality = min(Self.jpegQualityRange.upperBound, max(Self.jpegQualityRange.lowerBound, jpegQuality))
        self.maxLongEdge = maxLongEdge.flatMap { $0 > 0 ? $0 : nil }
        self.includesMetadata = includesMetadata
        self.removesLocation = removesLocation
    }

    /// The stored options. A missing or out-of-range value falls back to the default, so a damaged
    /// preference cannot produce a 0% JPEG.
    init(defaults: UserDefaults) {
        let quality = defaults.object(forKey: AppPreference.exportJPEGQuality) as? Double
        let edge = defaults.integer(forKey: AppPreference.exportMaxLongEdge)
        self.init(
            jpegQuality: quality ?? Self.defaultJPEGQuality,
            maxLongEdge: edge,
            includesMetadata: defaults.bool(forKey: AppPreference.exportIncludesMetadata, default: true),
            removesLocation: defaults.bool(forKey: AppPreference.exportRemovesLocation, default: false)
        )
    }

    /// What to carry onto the export, or `nil` for nothing — the argument `ExportCoordinator.write` takes.
    func metadataSource(for source: ImageSource) -> ImageSource.Backing? {
        includesMetadata ? source.backing : nil
    }

    /// The render scale these options ask for.
    var scale: RenderScale {
        maxLongEdge.map { .fitting(longEdge: CGFloat($0)) } ?? .full
    }
}
