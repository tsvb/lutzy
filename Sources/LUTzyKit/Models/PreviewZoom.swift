import Foundation
import CoreGraphics

/// Where the preview is looking and how closely: fit-to-window, or a magnification and a center.
///
/// **Units.** Magnification is device pixels per image pixel, so 1 is 100% — one pixel of the file
/// on one pixel of the screen, which is what judging sharpening, noise reduction and moiré needs.
/// Positions are **normalized image coordinates with a top-left origin**: (0, 0) is the image's
/// top-left corner and (1, 1) its bottom-right, whatever its size. That keeps the zoom independent
/// of the file, so it survives stepping to the next image in a folder, and independent of Core
/// Image's bottom-left convention, which only `RenderEngine` has to know about.
///
/// Pure values so all the arithmetic is testable without a window; `AppViewModel` owns one,
/// `PreviewView` drives it.
struct PreviewZoom: Equatable, Sendable {

    /// `nil` is fit-to-window. A value at or below the fit magnification also displays as fit.
    var magnification: CGFloat?

    /// The image point at the center of the canvas. Clamped on use, not on write, so a zoom that
    /// starts near an edge can still be panned back.
    var center = CGPoint(x: 0.5, y: 0.5)

    static let fit = PreviewZoom()

    /// The whole image, in normalized coordinates.
    static let unitRect = CGRect(x: 0, y: 0, width: 1, height: 1)

    /// Where a rendered frame covering `rect` belongs on a panel of `size` showing `viewport` — both
    /// rectangles normalized. The view draws every zoomed frame through this, so a frame rendered
    /// for the previous pan or zoom sits where its pixels belong until the next one lands.
    static func placement(of rect: CGRect, in viewport: CGRect, size: CGSize) -> CGRect {
        guard viewport.width > 0, viewport.height > 0 else { return CGRect(origin: .zero, size: size) }
        return CGRect(
            x: (rect.minX - viewport.minX) / viewport.width * size.width,
            y: (rect.minY - viewport.minY) / viewport.height * size.height,
            width: rect.width / viewport.width * size.width,
            height: rect.height / viewport.height * size.height
        )
    }

    /// The magnifications ⌘= and ⌘- step through, above fit. 100% is the one that matters; the rest
    /// make it reachable from a small window without a gesture.
    static let steps: [CGFloat] = [0.25, 0.5, 1, 2, 4, 8]

    /// The closest the preview zooms. Past 100% the engine stops adding detail — it renders at full
    /// resolution and the view magnifies that — so this only bounds how big a pixel can get.
    static let maximum: CGFloat = 8

    // MARK: - Measuring against an image and a canvas

    /// The magnification at which the whole image just fits the canvas.
    static func fitMagnification(image: CGSize, canvas: CGSize) -> CGFloat {
        guard image.width > 0, image.height > 0, canvas.width > 0, canvas.height > 0 else { return 1 }
        return min(canvas.width / image.width, canvas.height / image.height)
    }

    /// The magnification actually shown: never below fit, never above `maximum`.
    func effectiveMagnification(image: CGSize, canvas: CGSize) -> CGFloat {
        let fit = Self.fitMagnification(image: image, canvas: canvas)
        guard let magnification else { return fit }
        return min(Self.maximum, max(fit, magnification))
    }

    /// Whether the canvas shows less than the whole image. Fit, and any magnification that does not
    /// exceed it, are not zoomed: they render through the ordinary fitted preview.
    func isZoomed(image: CGSize, canvas: CGSize) -> Bool {
        guard let magnification else { return false }
        return magnification > Self.fitMagnification(image: image, canvas: canvas) * 1.0001
    }

    /// The canvas, mapped into normalized image coordinates.
    ///
    /// **May extend past the unit square.** When the magnified image is narrower than the canvas on
    /// an axis, the viewport is wider than the image on that axis and centered on it — the letterbox
    /// is part of the viewport. That is what lets the view place any rendered rectangle with one
    /// formula, fitted or zoomed.
    func viewport(image: CGSize, canvas: CGSize) -> CGRect {
        guard image.width > 0, image.height > 0, canvas.width > 0, canvas.height > 0 else {
            return Self.unitRect
        }
        let m = effectiveMagnification(image: image, canvas: canvas)
        let width = canvas.width / (m * image.width)
        let height = canvas.height / (m * image.height)

        func clamp(_ value: CGFloat, span: CGFloat) -> CGFloat {
            guard span < 1 else { return 0.5 }
            return min(1 - span / 2, max(span / 2, value))
        }
        let centerX = clamp(center.x.isFinite ? center.x : 0.5, span: width)
        let centerY = clamp(center.y.isFinite ? center.y : 0.5, span: height)
        return CGRect(x: centerX - width / 2, y: centerY - height / 2, width: width, height: height)
    }

    /// What to ask the engine for when zoomed: develop at `factor` (capped at full resolution), then
    /// rasterize only `rect` — the part of the image the viewport covers. `nil` when not zoomed.
    func region(image: CGSize, canvas: CGSize) -> (factor: CGFloat, rect: CGRect)? {
        guard isZoomed(image: image, canvas: canvas) else { return nil }
        let visible = viewport(image: image, canvas: canvas)
            .intersection(Self.unitRect)
        guard !visible.isNull, visible.width > 0, visible.height > 0 else { return nil }
        return (min(1, effectiveMagnification(image: image, canvas: canvas)), visible)
    }

    /// The image point under a canvas point, normalized. For zooming in on the spot that was
    /// double-clicked. `canvasPoint` is in the same units as `canvas`, top-left origin.
    func imagePoint(atCanvas canvasPoint: CGPoint, image: CGSize, canvas: CGSize) -> CGPoint {
        guard canvas.width > 0, canvas.height > 0 else { return center }
        let shown = viewport(image: image, canvas: canvas)
        return CGPoint(
            x: shown.minX + canvasPoint.x / canvas.width * shown.width,
            y: shown.minY + canvasPoint.y / canvas.height * shown.height
        )
    }

    // MARK: - Changing it

    /// Pan by a drag of `delta` canvas units: the image follows the pointer, so the center moves the
    /// other way. Re-clamped immediately, so a drag past an edge does not bank travel that a drag
    /// back would first have to unwind.
    mutating func pan(by delta: CGSize, image: CGSize, canvas: CGSize) {
        guard isZoomed(image: image, canvas: canvas) else { return }
        let shown = viewport(image: image, canvas: canvas)
        center = CGPoint(
            x: shown.midX - delta.width / canvas.width * shown.width,
            y: shown.midY - delta.height / canvas.height * shown.height
        )
        let clamped = viewport(image: image, canvas: canvas)
        center = CGPoint(x: clamped.midX, y: clamped.midY)
    }

    /// Set a magnification, falling back to fit at or below it. Keeps the center.
    mutating func setMagnification(_ value: CGFloat, image: CGSize, canvas: CGSize) {
        let fit = Self.fitMagnification(image: image, canvas: canvas)
        guard value.isFinite, value > fit * 1.0001 else {
            self = .fit
            return
        }
        magnification = min(Self.maximum, value)
    }

    /// The next step up from what is shown now.
    mutating func zoomIn(image: CGSize, canvas: CGSize) {
        let current = effectiveMagnification(image: image, canvas: canvas)
        let next = Self.steps.first { $0 > current * 1.0001 } ?? Self.maximum
        setMagnification(next, image: image, canvas: canvas)
    }

    /// The next step down, or fit once below the smallest step that still zooms.
    mutating func zoomOut(image: CGSize, canvas: CGSize) {
        let current = effectiveMagnification(image: image, canvas: canvas)
        guard let previous = Self.steps.last(where: { $0 < current * 0.9999 }) else {
            self = .fit
            return
        }
        setMagnification(previous, image: image, canvas: canvas)
    }

    /// Z and double-click: fit ↔ 100%. From fit, zoom to 100% centered on `point` (normalized image
    /// coordinates) when given; from any zoom, back to fit.
    mutating func toggleActualSize(at point: CGPoint? = nil, image: CGSize, canvas: CGSize) {
        if isZoomed(image: image, canvas: canvas) {
            self = .fit
            return
        }
        if let point { center = point }
        setMagnification(1, image: image, canvas: canvas)
    }
}
