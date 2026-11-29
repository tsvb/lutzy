import XCTest
import CoreGraphics
@testable import LUTzyKit

/// The preview box follows the canvas in device pixels (`PreviewViewport`). The rule is pure, so it
/// is pinned here without a window; `AppViewModel`'s half — that a new box reaches the engine — is
/// at the bottom, through `FakeRenderEngine`.
@MainActor
final class PreviewViewportTests: TempDirectoryTestCase {

    private let initial = PreviewViewport.initialBox

    // MARK: - Measuring

    /// Points to device pixels, per panel. The comparison view gives each image half the width.
    func testTheViewportIsTheCanvasInDevicePixelsPerPanel() {
        let canvas = CGSize(width: 1000, height: 600)
        XCTAssertEqual(PreviewViewport(canvas: canvas, displayScale: 2, panels: 1).pixelSize,
                       CGSize(width: 2000, height: 1200))
        XCTAssertEqual(PreviewViewport(canvas: canvas, displayScale: 2, panels: 2).pixelSize,
                       CGSize(width: 1000, height: 1200))
        XCTAssertEqual(PreviewViewport(canvas: canvas, displayScale: 1, panels: 1).pixelSize, canvas)
    }

    /// Garbage in — no scale yet, a negative size mid-animation — must not produce a garbage box.
    func testANonsenseMeasurementIsSanitized() {
        let odd = PreviewViewport(canvas: CGSize(width: -5, height: CGFloat.infinity), displayScale: 0, panels: 0)
        XCTAssertEqual(odd.pixelSize, CGSize.zero)
        XCTAssertEqual(PreviewViewport.box(for: odd.pixelSize, replacing: initial), initial,
                       "a canvas with no area keeps the box in use")
    }

    // MARK: - Choosing the box

    /// The point of the change: a Retina canvas larger than the old fixed box gets a box that
    /// covers it, rounded up to the bucket.
    func testALargerCanvasGrowsTheBoxToCoverIt() {
        let box = PreviewViewport.box(for: CGSize(width: 2900, height: 1700), replacing: initial)
        XCTAssertEqual(box, CGSize(width: 3072, height: 1792), "rounded up to multiples of 256")
    }

    /// Growing is eager: one dimension crossing a bucket is enough, or the image is soft on that axis.
    func testGrowingInOneDimensionIsEnough() {
        let box = PreviewViewport.box(for: CGSize(width: 1800, height: 900), replacing: initial)
        XCTAssertEqual(box, CGSize(width: 2048, height: 1024))
    }

    /// Shrinking is reluctant: a slightly smaller canvas keeps the box, because downscaling an
    /// oversized render is free and a re-render is not.
    func testASlightlySmallerCanvasKeepsTheBox() {
        let current = CGSize(width: 3072, height: 1792)
        XCTAssertEqual(PreviewViewport.box(for: CGSize(width: 2500, height: 1500), replacing: current), current)
        XCTAssertEqual(PreviewViewport.box(for: CGSize(width: 1000, height: 1700), replacing: current), current,
                       "under half on one side only is not enough to shrink")
    }

    /// ...but a canvas under half the box on both sides does shrink it, so a window made small does
    /// not keep paying for the large one it used to be.
    func testAMuchSmallerCanvasShrinksTheBox() {
        let current = CGSize(width: 3072, height: 1792)
        XCTAssertEqual(PreviewViewport.box(for: CGSize(width: 1200, height: 700), replacing: current),
                       CGSize(width: 1280, height: 768))
    }

    /// The bounds: never below the floor, never above the cap — a 6K full-screen window does not get
    /// a 20 MP preview.
    func testTheBoxIsClampedAtBothEnds() {
        let tiny = PreviewViewport.box(for: CGSize(width: 40, height: 30),
                                       replacing: CGSize(width: 4096, height: 4096))
        XCTAssertEqual(tiny, CGSize(width: PreviewViewport.minimumSide, height: PreviewViewport.minimumSide))

        let huge = PreviewViewport.box(for: CGSize(width: 12_000, height: 6_700), replacing: initial)
        XCTAssertEqual(huge, CGSize(width: PreviewViewport.maximumSide, height: PreviewViewport.maximumSide))
    }

    /// A live resize crosses a bucket edge many times. Within one bucket the box must not move.
    func testAResizeWithinOneBucketDoesNotMoveTheBox() {
        let current = PreviewViewport.box(for: CGSize(width: 2049, height: 1100), replacing: initial)
        for width in stride(from: 2049, through: 2304, by: 17) {
            XCTAssertEqual(
                PreviewViewport.box(for: CGSize(width: CGFloat(width), height: 1100), replacing: current),
                current, "width \(width) is inside the bucket the box already covers"
            )
        }
    }

    // MARK: - The view model renders at the new box

    private func waitUntil(
        _ description: String, timeout: TimeInterval = 5, _ condition: @MainActor () async -> Bool
    ) async throws {
        let deadline = Date().addingTimeInterval(timeout)
        while await !condition() {
            if Date() > deadline { return XCTFail("timed out waiting for \(description)") }
            try await Task.sleep(for: .milliseconds(10))
        }
    }

    /// Reporting a larger canvas re-renders **both** panels at the new box, and the histogram follows
    /// — all three must share one scale, or the developed-source memo is evicted every tally.
    func testALargerViewportReRendersBothPanelsAndTheHistogramAtTheNewBox() async throws {
        let fake = FakeRenderEngine()
        let viewModel = AppViewModel(engine: fake)
        let url = try Fixtures.writeGradientPNG(width: 32, height: 24, named: "shot.png", in: tempDirectory)
        viewModel.openImage(url: url)
        try await waitUntil("the opening renders") { await fake.previewRequests.count >= 2 }
        viewModel.isInspectorPresented = true
        try await waitUntil("the opening tally") { await !fake.histogramRequests.isEmpty }
        try await Task.sleep(for: .milliseconds(100))

        let atRest = await fake.previewRequests.count
        let opening = await fake.previewRequests.map(\.scale)
        XCTAssertTrue(opening.allSatisfy { $0 == .preview(maxSize: PreviewViewport.initialBox) },
                      "before the canvas reports in, renders use the initial box")

        viewModel.setPreviewViewport(
            PreviewViewport(canvas: CGSize(width: 1450, height: 850), displayScale: 2, panels: 1)
        )
        let expected = RenderScale.preview(maxSize: CGSize(width: 3072, height: 1792))
        XCTAssertEqual(RenderScale.preview(maxSize: viewModel.maxPreview), expected)

        try await waitUntil("both panels at the new box") {
            await fake.previewRequests.dropFirst(atRest).filter { $0.scale == expected }.count == 2
        }
        try await waitUntil("the histogram at the new box") {
            await fake.histogramRequests.contains { $0.scale == expected }
        }
    }

    /// A report that does not change the box must not re-render anything — layout reports in far
    /// more often than the box changes.
    func testAViewportThatKeepsTheBoxRendersNothing() async throws {
        let fake = FakeRenderEngine()
        let viewModel = AppViewModel(engine: fake)
        let url = try Fixtures.writeGradientPNG(width: 32, height: 24, named: "shot.png", in: tempDirectory)
        viewModel.openImage(url: url)
        try await waitUntil("the opening renders") { await fake.previewRequests.count >= 2 }
        try await Task.sleep(for: .milliseconds(100))
        let atRest = await fake.previewRequests.count

        // Smaller than the initial box, but not under half of it: the box stays.
        viewModel.setPreviewViewport(
            PreviewViewport(canvas: CGSize(width: 700, height: 500), displayScale: 2, panels: 1)
        )
        XCTAssertEqual(viewModel.maxPreview, PreviewViewport.initialBox)
        try await Task.sleep(for: .milliseconds(150))

        let after = await fake.previewRequests.count
        XCTAssertEqual(after, atRest, "an unchanged box re-rendered the preview")
    }
}
