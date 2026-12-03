import Foundation
import CoreGraphics

/// The one thing that differs between a preview and an export.
///
/// Preview/export parity is structural in Phase 2 rather than a pair of code paths that merely agree:
/// both call the same `buildImage`, and this value is the only argument that changes. See
/// `docs/PHASE2_SPEC.md` §1.
///
/// The scale is applied **early** — `CIRAWFilter.scaleFactor` before `outputImage` for RAW, a Lanczos
/// step right after load for standard images — so adjustment and LUT nodes operate on a preview-sized
/// image rather than the full extent. That is what makes every `AdjustmentNode`'s
/// resolution-independence a hard requirement rather than a nicety (§5).
enum RenderScale: Sendable, Equatable {
    /// Fit within `maxSize`, never upscaling.
    case preview(maxSize: CGSize)
    /// Native resolution.
    case full
    /// A zoomed preview: develop at `factor` of native resolution, then rasterize only `rect`.
    ///
    /// `rect` is in **normalized image coordinates, top-left origin** — the convention
    /// `PreviewZoom` uses — and `RenderEngine` converts it to Core Image's bottom-left extent space.
    /// Normalized so the caller needs neither the developed size nor Core Image's origin.
    ///
    /// The develop stage depends on `factor` alone, never on `rect`; see `developmentKey`. That is
    /// what makes panning cheap: every pan at one zoom shares one developed image.
    case region(factor: CGFloat, rect: CGRect)
    /// An export resized so its longest side is at most `longEdge` pixels — never upscaled. Like
    /// `full`, rendered once and not memoized: it is a file, not something on screen.
    case fitting(longEdge: CGFloat)

    /// This scale with the part the develop stage cannot see removed — the visible rectangle of a
    /// region. What the engine keys its developed-source memo on, so a pan never re-develops. (The
    /// preview's kept RAW filter is not keyed on the scale at all: it is rescaled in place.)
    var developmentKey: RenderScale {
        switch self {
        case .preview, .full, .fitting:
            return self
        case .region(let factor, _):
            return .region(factor: factor, rect: .zero)
        }
    }

    /// The part of the developed image to rasterize, normalized with a top-left origin. `nil` means
    /// all of it.
    var cropRect: CGRect? {
        if case .region(_, let rect) = self { return rect }
        return nil
    }

    /// Whether the engine memoizes the developed source for this scale: everything on screen does,
    /// an export does not.
    var isOnScreen: Bool {
        switch self {
        case .preview, .region: return true
        case .full, .fitting: return false
        }
    }

    /// The factor to render `nativeExtent` at, in 0…1.
    ///
    /// Always ≤ 1: a preview box larger than the image renders at 1.0 rather than magnifying it.
    /// Degenerate inputs (a zero or non-finite extent, an empty preview box) fall back to 1.0, which
    /// leaves the source alone and lets the caller's own extent check reject it — rather than
    /// producing a zero or NaN scale that would trap later on when it reaches `Int(width)`.
    func factor(for nativeExtent: CGSize) -> CGFloat {
        switch self {
        case .full:
            return 1.0
        case .preview(let maxSize):
            guard nativeExtent.width > 0, nativeExtent.height > 0,
                  nativeExtent.width.isFinite, nativeExtent.height.isFinite,
                  maxSize.width > 0, maxSize.height > 0
            else { return 1.0 }
            return min(maxSize.width / nativeExtent.width, maxSize.height / nativeExtent.height, 1.0)
        case .region(let factor, _):
            guard factor.isFinite, factor > 0 else { return 1.0 }
            return min(factor, 1.0)
        case .fitting(let longEdge):
            let longest = max(nativeExtent.width, nativeExtent.height)
            guard longest > 0, longest.isFinite, longEdge > 0, longEdge.isFinite else { return 1.0 }
            return min(longEdge / longest, 1.0)
        }
    }
}
