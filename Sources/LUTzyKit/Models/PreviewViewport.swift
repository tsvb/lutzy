import Foundation
import CoreGraphics

/// How large the preview should be rendered, worked out from the canvas the user is looking at.
///
/// The preview used to render into a fixed 1600×1200 box whatever the window. On a Retina display a
/// large window shows that upscaled about 2× and visibly soft — the wrong impression in an app whose
/// job is judging an image — while a small window rendered pixels nobody saw. The box now follows
/// the canvas in **device pixels**, per panel.
///
/// Pure values so the rule is testable without a window; `PreviewView` measures, `AppViewModel`
/// decides through `box(for:replacing:)`.
struct PreviewViewport: Equatable, Sendable {

    /// The box a preview renders into before the canvas has been measured — and in tests, which
    /// never measure. The old fixed size, so nothing changes until a real window reports in.
    static let initialBox = CGSize(width: 1600, height: 1200)

    /// Box sides are rounded **up** to a multiple of this. Every distinct box misses the engine's
    /// developed-source memo — for a RAW, a re-develop — so a live window resize must not mint a new
    /// box per point of travel.
    static let bucket: CGFloat = 256

    /// The smallest box worth rendering. Below this a tiny window would make the side-by-side panels
    /// unusably soft for the moment it takes to widen it again.
    static let minimumSide: CGFloat = 512

    /// The largest box. A full-screen 6K display would otherwise ask for ~20 MP per frame, roughly
    /// ten times the old box, and every develop tick would pay for it. Beyond this the preview is
    /// upscaled slightly; true 1:1 viewing belongs to a zoom, not to the fitted view.
    static let maximumSide: CGFloat = 4096

    /// The canvas in device pixels, per panel.
    let pixelSize: CGSize

    /// - Parameters:
    ///   - canvas: The preview area, in points.
    ///   - displayScale: Device pixels per point — 2 on Retina.
    ///   - panels: How many images share the canvas side by side: 2 for the comparison view.
    init(canvas: CGSize, displayScale: CGFloat, panels: Int) {
        let across = CGFloat(max(1, panels))
        let scale = displayScale > 0 && displayScale.isFinite ? displayScale : 1
        let width = canvas.width.isFinite ? max(0, canvas.width) : 0
        let height = canvas.height.isFinite ? max(0, canvas.height) : 0
        pixelSize = CGSize(width: width / across * scale, height: height * scale)
    }

    /// The box to render into for a canvas of `pixels`, given the box in use now.
    ///
    /// **Grows eagerly, shrinks reluctantly.** A larger canvas re-renders as soon as it crosses a
    /// bucket, because the alternative is a soft image. A smaller one keeps the current box until
    /// the canvas is under half of it on both sides: downscaling a slightly-too-large render costs
    /// nothing visible, while re-rendering does, and without the slack a window dragged back and
    /// forth across a bucket edge would re-develop on every crossing.
    ///
    /// A canvas with no area — not laid out yet, or collapsed — keeps the current box.
    static func box(for pixels: CGSize, replacing current: CGSize) -> CGSize {
        guard pixels.width > 0, pixels.height > 0 else { return current }

        func side(_ length: CGFloat) -> CGFloat {
            let rounded = (length / bucket).rounded(.up) * bucket
            return min(maximumSide, max(minimumSide, rounded))
        }
        let wanted = CGSize(width: side(pixels.width), height: side(pixels.height))

        let grows = wanted.width > current.width || wanted.height > current.height
        let halves = wanted.width * 2 <= current.width && wanted.height * 2 <= current.height
        return grows || halves ? wanted : current
    }
}
