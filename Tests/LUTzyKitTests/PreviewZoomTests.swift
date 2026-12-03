import XCTest
import AppKit
import CoreGraphics
@testable import LUTzyKit

/// Zoom and pan. The arithmetic is a pure value (`PreviewZoom`) and is pinned first, without a
/// window; then the engine's region render, against a full render of the same pixels; then the
/// view model's wiring, through `FakeRenderEngine`.
@MainActor
final class PreviewZoomTests: TempDirectoryTestCase {

    /// A 6000×4000 image on a 1500×1000 px panel: fit is exactly 25%, which keeps the expected
    /// numbers below exact.
    private let image = CGSize(width: 6000, height: 4000)
    private let canvas = CGSize(width: 1500, height: 1000)

    private func zoomed(_ magnification: CGFloat, center: CGPoint = CGPoint(x: 0.5, y: 0.5)) -> PreviewZoom {
        PreviewZoom(magnification: magnification, center: center)
    }

    private func assertRect(
        _ actual: CGRect?, _ expected: CGRect, _ message: String = "",
        file: StaticString = #filePath, line: UInt = #line
    ) {
        guard let actual else { return XCTFail("nil rect — \(message)", file: file, line: line) }
        for (a, e, name) in [(actual.minX, expected.minX, "x"), (actual.minY, expected.minY, "y"),
                             (actual.width, expected.width, "width"), (actual.height, expected.height, "height")] {
            XCTAssertEqual(a, e, accuracy: 1e-9, "\(name) — \(message)", file: file, line: line)
        }
    }

    // MARK: - Measuring

    func testFitIsTheMagnificationThatJustFits() {
        XCTAssertEqual(PreviewZoom.fitMagnification(image: image, canvas: canvas), 0.25)
        XCTAssertFalse(PreviewZoom.fit.isZoomed(image: image, canvas: canvas))
        assertRect(PreviewZoom.fit.viewport(image: image, canvas: canvas), PreviewZoom.unitRect,
                   "fit shows the whole image")
        XCTAssertNil(PreviewZoom.fit.region(image: image, canvas: canvas), "fit renders the ordinary preview")
    }

    /// 100% on a 1500 px panel shows 1500 of 6000 image pixels: a quarter of each axis.
    func testActualSizeShowsOneImagePixelPerDevicePixel() {
        let zoom = zoomed(1)
        XCTAssertTrue(zoom.isZoomed(image: image, canvas: canvas))
        assertRect(zoom.viewport(image: image, canvas: canvas),
                   CGRect(x: 0.375, y: 0.375, width: 0.25, height: 0.25))
        let region = zoom.region(image: image, canvas: canvas)
        XCTAssertEqual(region?.factor, 1, "100% develops at full resolution")
        assertRect(region?.rect, CGRect(x: 0.375, y: 0.375, width: 0.25, height: 0.25))
    }

    /// Below 100% the engine develops at the zoom, not at full size: no point decoding pixels the
    /// screen would throw away. Above it, it stops at full resolution and the view magnifies.
    func testTheDevelopFactorIsTheZoomCappedAtFullResolution() {
        XCTAssertEqual(zoomed(0.5).region(image: image, canvas: canvas)?.factor, 0.5)
        XCTAssertEqual(zoomed(4).region(image: image, canvas: canvas)?.factor, 1)
    }

    /// A magnification at or below fit is fit, whatever was stored.
    func testAtOrBelowFitIsNotZoomed() {
        XCTAssertFalse(zoomed(0.25).isZoomed(image: image, canvas: canvas))
        XCTAssertFalse(zoomed(0.1).isZoomed(image: image, canvas: canvas))
        XCTAssertEqual(zoomed(0.1).effectiveMagnification(image: image, canvas: canvas), 0.25)
    }

    /// The viewport never leaves the image: a center stored near a corner is clamped on use.
    func testTheViewportIsClampedInsideTheImage() {
        assertRect(zoomed(1, center: .zero).viewport(image: image, canvas: canvas),
                   CGRect(x: 0, y: 0, width: 0.25, height: 0.25))
        assertRect(zoomed(1, center: CGPoint(x: 1, y: 1)).viewport(image: image, canvas: canvas),
                   CGRect(x: 0.75, y: 0.75, width: 0.25, height: 0.25))
    }

    /// A panorama on a 3:2 panel: zoomed in, it still does not fill the panel's height, so the
    /// viewport extends past the image on that axis — the letterbox — and the render asks only for
    /// the part that exists.
    func testAnAxisNarrowerThanThePanelIsLetterboxed() {
        let panorama = CGSize(width: 6000, height: 1000)
        let zoom = zoomed(0.5)
        let viewport = zoom.viewport(image: panorama, canvas: canvas)
        assertRect(viewport, CGRect(x: 0.25, y: -0.5, width: 0.5, height: 2), "centered letterbox")
        assertRect(zoom.region(image: panorama, canvas: canvas)?.rect,
                   CGRect(x: 0.25, y: 0, width: 0.5, height: 1), "the render covers only real pixels")
    }

    // MARK: - Placing a frame

    /// The view draws every zoomed frame through `placement`. A frame rendered for the current
    /// viewport fills the panel; one rendered for a neighboring region sits beside it.
    func testAFrameIsPlacedWhereItsPixelsBelong() {
        let viewport = CGRect(x: 0.375, y: 0.375, width: 0.25, height: 0.25)
        assertRect(PreviewZoom.placement(of: viewport, in: viewport, size: canvas),
                   CGRect(origin: .zero, size: canvas))
        assertRect(PreviewZoom.placement(of: CGRect(x: 0.375, y: 0.375, width: 0.125, height: 0.125),
                                         in: viewport, size: canvas),
                   CGRect(x: 0, y: 0, width: 750, height: 500), "the top-left quarter of the panel")
        // The fitted frame, shown while the first zoomed render is on its way: magnified 4×, offset.
        assertRect(PreviewZoom.placement(of: PreviewZoom.unitRect, in: viewport, size: canvas),
                   CGRect(x: -2250, y: -1500, width: 6000, height: 4000))
    }

    func testACanvasPointMapsToTheImagePointUnderIt() {
        let center = PreviewZoom.fit.imagePoint(atCanvas: CGPoint(x: 750, y: 500), image: image, canvas: canvas)
        XCTAssertEqual(center.x, 0.5, accuracy: 1e-9)
        XCTAssertEqual(center.y, 0.5, accuracy: 1e-9)

        let corner = zoomed(1).imagePoint(atCanvas: .zero, image: image, canvas: canvas)
        XCTAssertEqual(corner.x, 0.375, accuracy: 1e-9)
        XCTAssertEqual(corner.y, 0.375, accuracy: 1e-9)
    }

    // MARK: - Changing it

    /// The image follows the pointer, so dragging right moves the center left — and a drag past the
    /// edge stops there rather than banking travel a drag back would have to unwind first.
    func testPanningFollowsThePointerAndStopsAtTheEdge() {
        var zoom = zoomed(1)
        zoom.pan(by: CGSize(width: 150, height: 0), image: image, canvas: canvas)
        XCTAssertEqual(zoom.center.x, 0.475, accuracy: 1e-9, "150 px of a 1500 px panel is a tenth of the viewport")
        XCTAssertEqual(zoom.center.y, 0.5, accuracy: 1e-9)

        zoom.pan(by: CGSize(width: 100_000, height: 0), image: image, canvas: canvas)
        XCTAssertEqual(zoom.center.x, 0.125, accuracy: 1e-9, "clamped at the left edge")
        zoom.pan(by: CGSize(width: -150, height: 0), image: image, canvas: canvas)
        XCTAssertEqual(zoom.center.x, 0.15, accuracy: 1e-9, "dragging back moves at once")
    }

    func testPanningAFittedImageDoesNothing() {
        var zoom = PreviewZoom.fit
        zoom.pan(by: CGSize(width: 300, height: 300), image: image, canvas: canvas)
        XCTAssertEqual(zoom, .fit)
    }

    /// ⌘= and ⌘- walk the steps above fit, and stepping below the smallest one that still zooms
    /// lands on fit.
    func testZoomInAndOutWalkTheSteps() {
        var zoom = PreviewZoom.fit
        zoom.zoomIn(image: image, canvas: canvas)
        XCTAssertEqual(zoom.magnification, 0.5)
        zoom.zoomIn(image: image, canvas: canvas)
        XCTAssertEqual(zoom.magnification, 1)
        zoom.zoomOut(image: image, canvas: canvas)
        XCTAssertEqual(zoom.magnification, 0.5)
        zoom.zoomOut(image: image, canvas: canvas)
        XCTAssertEqual(zoom, .fit, "0.25 is fit for this canvas, so stepping down to it is fit")
    }

    func testMagnificationIsCappedAtTheMaximum() {
        var zoom = PreviewZoom.fit
        zoom.setMagnification(100, image: image, canvas: canvas)
        XCTAssertEqual(zoom.magnification, PreviewZoom.maximum)
    }

    /// Z and double-click: fit → 100% on the spot, any zoom → fit.
    func testTogglingGoesToActualSizeOnTheSpotAndBack() {
        var zoom = PreviewZoom.fit
        zoom.toggleActualSize(at: CGPoint(x: 0.1, y: 0.9), image: image, canvas: canvas)
        XCTAssertEqual(zoom.magnification, 1)
        assertRect(zoom.viewport(image: image, canvas: canvas),
                   CGRect(x: 0, y: 0.75, width: 0.25, height: 0.25), "centered on the spot, clamped")
        zoom.toggleActualSize(image: image, canvas: canvas)
        XCTAssertEqual(zoom, .fit)
    }

    // MARK: - The engine renders the region

    /// Normalized top-left crops become Core Image's bottom-left pixel rectangles.
    func testACropIsConvertedToCoreImageSpace() {
        let extent = CGRect(x: 0, y: 0, width: 100, height: 50)
        XCTAssertEqual(RenderEngine.rasterRect(of: extent, crop: nil), extent)
        XCTAssertEqual(RenderEngine.rasterRect(of: extent, crop: CGRect(x: 0, y: 0, width: 0.5, height: 0.5)),
                       CGRect(x: 0, y: 25, width: 50, height: 25), "the top of the image is high y")
        XCTAssertEqual(RenderEngine.rasterRect(of: extent, crop: CGRect(x: 0.5, y: 0.5, width: 1, height: 1)),
                       CGRect(x: 50, y: 0, width: 50, height: 25), "clamped to the extent")
    }

    /// **A region render is exactly that region of the full render.** The fixture is a diagonal
    /// gradient and the crops are off-center, so a crop flipped on either axis cannot pass.
    func testARegionRenderIsThatRegionOfTheFullImage() async throws {
        let url = try Fixtures.writeGradientPNG(width: 96, height: 64, named: "zoom.png", in: tempDirectory)
        let source = ImageSource(url: url, nativeExtent: CGSize(width: 96, height: 64))
        let engine = RenderEngine()

        let fullImage = await engine.makeCGImage(source: source, document: EditDocument(), lut: nil,
                                                 scale: .full, space: .current)
        let full = try XCTUnwrap(fullImage)

        for crop in [CGRect(x: 0, y: 0, width: 0.25, height: 0.5),
                     CGRect(x: 0.5, y: 0.25, width: 0.5, height: 0.5)] {
            let regionImage = await engine.makeCGImage(
                source: source, document: EditDocument(), lut: nil,
                scale: .region(factor: 1, rect: crop), space: .current
            )
            let region = try XCTUnwrap(regionImage, "\(crop)")
            let pixels = CGRect(x: crop.minX * 96, y: crop.minY * 64, width: crop.width * 96, height: crop.height * 64)
            XCTAssertEqual(region.width, Int(pixels.width))
            XCTAssertEqual(region.height, Int(pixels.height))
            let expected = try XCTUnwrap(full.cropping(to: pixels))   // CGImage space is top-left
            assertPixelsEqual(try Pixels.bytes(of: region), try Pixels.bytes(of: expected),
                              "region \(crop) must be those pixels of the full render")
        }
    }

    /// **A pan does not re-develop.** The visible rectangle is applied after the develop stage, so
    /// every pan at one zoom shares one developed source; only a new zoom factor rebuilds it.
    func testPanningReusesTheDevelopedSource() async throws {
        let url = try Fixtures.writeGradientPNG(width: 96, height: 64, named: "pan.png", in: tempDirectory)
        let source = ImageSource(url: url, nativeExtent: CGSize(width: 96, height: 64))
        let engine = RenderEngine()

        for x in [0.0, 0.25, 0.5] {
            _ = await engine.makeCGImage(
                source: source, document: EditDocument(), lut: nil,
                scale: .region(factor: 1, rect: CGRect(x: x, y: 0, width: 0.5, height: 0.5)), space: .current
            )
        }
        let afterPans = await engine.developedSourcesBuilt
        XCTAssertEqual(afterPans, 1, "three pans at one zoom must share one developed source")

        _ = await engine.makeCGImage(
            source: source, document: EditDocument(), lut: nil,
            scale: .region(factor: 0.5, rect: CGRect(x: 0, y: 0, width: 0.5, height: 0.5)), space: .current
        )
        let afterZoom = await engine.developedSourcesBuilt
        XCTAssertEqual(afterZoom, 2, "a new zoom factor develops again")
    }

    // MARK: - The view model drives it

    private func waitUntil(
        _ description: String, timeout: TimeInterval = 5, _ condition: @MainActor () async -> Bool
    ) async throws {
        let deadline = Date().addingTimeInterval(timeout)
        while await !condition() {
            if Date() > deadline { return XCTFail("timed out waiting for \(description)") }
            try await Task.sleep(for: .milliseconds(10))
        }
    }

    /// Open a 1200×800 image on a 300×200 px panel — the same 25% fit as above, so the same
    /// normalized numbers — and let the opening renders settle. Only the recorded size matters to a
    /// fake engine, so the fixture stays small.
    private func openAndMeasure(_ viewModel: AppViewModel, _ fake: FakeRenderEngine) async throws {
        let url = try Fixtures.writeGradientPNG(width: 1200, height: 800, named: "big.png", in: tempDirectory)
        viewModel.openImage(url: url)
        try await waitUntil("the image to load") { viewModel.sourceImage != nil }
        viewModel.setPreviewViewport(PreviewViewport(canvas: CGSize(width: 300, height: 200),
                                                     displayScale: 1, panels: 1))
        try await waitUntil("the opening renders") { await fake.previewRequests.count >= 2 }
        try await Task.sleep(for: .milliseconds(150))
    }

    /// The action bar's readout: "Fit" when fitted, the magnification otherwise.
    func testTheZoomReadoutSaysFitOrThePercentage() async throws {
        let fake = FakeRenderEngine()
        let viewModel = AppViewModel(engine: fake)
        try await openAndMeasure(viewModel, fake)
        XCTAssertEqual(viewModel.zoomBarTitle, "Fit")
        viewModel.zoomToActualSize()
        XCTAssertEqual(viewModel.zoomBarTitle, "100%")
        viewModel.zoomToFit()
        XCTAssertEqual(viewModel.zoomBarTitle, "Fit")
    }

    /// 100% renders both panels as a region at full resolution, and publishes the rectangle each
    /// frame covers with it.
    func testActualSizeRendersBothPanelsAsTheVisibleRegion() async throws {
        let fake = FakeRenderEngine()
        let viewModel = AppViewModel(engine: fake)
        try await openAndMeasure(viewModel, fake)
        let atRest = await fake.previewRequests.count

        viewModel.zoomToActualSize()
        XCTAssertTrue(viewModel.isZoomed)
        XCTAssertEqual(viewModel.displayedMagnification, 1)

        let expected = RenderScale.region(factor: 1, rect: CGRect(x: 0.375, y: 0.375, width: 0.25, height: 0.25))
        try await waitUntil("both panels as the region") {
            await fake.previewRequests.dropFirst(atRest).filter { $0.scale == expected }.count == 2
        }
        try await waitUntil("the published rects") {
            viewModel.previewImageRect == expected.cropRect && viewModel.originalPreviewImageRect == expected.cropRect
        }
    }

    /// A pan re-renders with the region moved, through the same coalescing loops as an edit.
    func testPanningReRendersTheMovedRegion() async throws {
        let fake = FakeRenderEngine()
        let viewModel = AppViewModel(engine: fake)
        try await openAndMeasure(viewModel, fake)
        viewModel.zoomToActualSize()

        // A tenth of the panel to the right: the image follows, so the region moves left a tenth
        // of its width.
        viewModel.panPreview(byCanvasFraction: CGSize(width: 0.1, height: 0))
        let moved = RenderScale.region(factor: 1, rect: CGRect(x: 0.35, y: 0.375, width: 0.25, height: 0.25))
        try await waitUntil("the panned region") {
            await fake.previewRequests.contains { request in
                guard let rect = request.scale.cropRect else { return false }
                return abs(rect.minX - 0.35) < 1e-9 && abs(rect.minY - 0.375) < 1e-9
            }
        }
        XCTAssertEqual(viewModel.zoomViewport.minX, moved.cropRect!.minX, accuracy: 1e-9)
    }

    /// The histogram describes the whole image, so it is not re-tallied between zoomed frames —
    /// that would swap the engine's developed-source entry back and forth on every pan — and it is
    /// recomputed on the way back to fit.
    func testTheHistogramWaitsForFit() async throws {
        let fake = FakeRenderEngine()
        let viewModel = AppViewModel(engine: fake)
        try await openAndMeasure(viewModel, fake)
        viewModel.isInspectorPresented = true
        try await waitUntil("the opening tally") { await !fake.histogramRequests.isEmpty }
        try await Task.sleep(for: .milliseconds(100))
        let fitted = await fake.histogramRequests.count

        viewModel.zoomToActualSize()
        viewModel.panPreview(byCanvasFraction: CGSize(width: 0.1, height: 0))
        try await waitUntil("a zoomed render") {
            await fake.previewRequests.contains { $0.scale.cropRect != nil }
        }
        try await Task.sleep(for: .milliseconds(150))
        let whileZoomed = await fake.histogramRequests.count
        XCTAssertEqual(whileZoomed, fitted, "no tally between zoomed frames")

        viewModel.zoomToFit()
        try await waitUntil("the tally back at fit") { await fake.histogramRequests.count > fitted }
        let last = await fake.histogramRequests.last
        XCTAssertNil(last?.scale.cropRect, "the histogram is always of the whole image")
    }

    // MARK: - Scroll to pan

    /// A trackpad reports precise deltas, already in points, so they pass through untouched.
    func testATrackpadScrollPansByItsOwnPoints() throws {
        let event = try scrollEvent(units: .pixel, dx: 3, dy: -7)
        XCTAssertTrue(event.hasPreciseScrollingDeltas, "fixture: a pixel-unit scroll is precise")
        XCTAssertEqual(ScrollPanReader.panDelta(for: event), CGSize(width: 3, height: -7))
    }

    /// A notched mouse wheel reports lines, scaled to 16 points each so one notch visibly moves.
    func testAMouseWheelScrollPansSixteenPointsALine() throws {
        let event = try scrollEvent(units: .line, dx: 3, dy: -7)
        XCTAssertFalse(event.hasPreciseScrollingDeltas, "fixture: a line-unit scroll is not precise")
        XCTAssertEqual(ScrollPanReader.panDelta(for: event), CGSize(width: 48, height: -112))
    }

    /// At fit there is nowhere to pan: the scroll is declined, so `ScrollPanReader` passes it on
    /// (to the source browser's list, say), and nothing moves.
    func testAScrollAtFitIsDeclined() async throws {
        let fake = FakeRenderEngine()
        let viewModel = AppViewModel(engine: fake)
        try await openAndMeasure(viewModel, fake)
        XCTAssertFalse(viewModel.isZoomed)
        let before = viewModel.zoomViewport

        XCTAssertFalse(viewModel.scrollPan(by: CGSize(width: 30, height: 0),
                                           panelPoints: CGSize(width: 300, height: 200)))
        XCTAssertEqual(viewModel.zoomViewport, before)
    }

    /// Zoomed, a scroll is used, and pans exactly as a drag of the same distance does. A panel
    /// that has not been measured yet declines rather than dividing by zero.
    func testAScrollWhileZoomedPansLikeADrag() async throws {
        let fake = FakeRenderEngine()
        let viewModel = AppViewModel(engine: fake)
        try await openAndMeasure(viewModel, fake)
        viewModel.zoomToActualSize()

        XCTAssertFalse(viewModel.scrollPan(by: CGSize(width: 30, height: 0), panelPoints: .zero))
        // 30 pt of a 300 pt panel is the tenth `testPanningReRendersTheMovedRegion` drags by, so
        // the region moves left the same tenth of its width.
        XCTAssertTrue(viewModel.scrollPan(by: CGSize(width: 30, height: 0),
                                          panelPoints: CGSize(width: 300, height: 200)))
        XCTAssertEqual(viewModel.zoomViewport.minX, 0.35, accuracy: 1e-9)
        XCTAssertEqual(viewModel.zoomViewport.minY, 0.375, accuracy: 1e-9)
    }

    /// A real scroll-wheel event, so `panDelta` reads AppKit's own fields rather than a stand-in.
    private func scrollEvent(units: CGScrollEventUnit, dx: Int32, dy: Int32) throws -> NSEvent {
        let cgEvent = try XCTUnwrap(CGEvent(scrollWheelEvent2Source: nil, units: units,
                                            wheelCount: 2, wheel1: dy, wheel2: dx, wheel3: 0))
        let event = try XCTUnwrap(NSEvent(cgEvent: cgEvent))
        XCTAssertEqual(event.type, .scrollWheel)
        return event
    }

    /// Z is the keyboard toggle; it does not repeat while held.
    func testZTogglesZoom() {
        XCTAssertEqual(KeyCommandMap.action(for: "z", modifiers: [], phase: .down, collectionActive: false), .toggleZoom)
        XCTAssertEqual(KeyCommandMap.action(for: "Z", modifiers: [], phase: .down, collectionActive: false), .toggleZoom)
        XCTAssertNil(KeyCommandMap.action(for: "z", modifiers: [], phase: .repeat, collectionActive: false),
                     "a held Z must not flap the zoom")
        XCTAssertNil(KeyCommandMap.action(for: "z", modifiers: .command, phase: .down, collectionActive: false))
    }
}
