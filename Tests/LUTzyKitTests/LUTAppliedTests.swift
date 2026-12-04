import XCTest
@testable import LUTzyKit

/// What the window says about the LUT has to match what is drawn (B30's follow-up). A LUT the
/// library no longer resolves, or whose file can no longer be read, is set in the document but
/// rendered as no LUT — and the comparison gate, the histogram caption, the split view's caption and
/// the window subtitle all used to read the document alone, so they described a grade that was not
/// there.
@MainActor
final class LUTAppliedTests: TempDirectoryTestCase {

    private func waitUntil(_ description: String, _ condition: @MainActor () -> Bool) async throws {
        let deadline = Date().addingTimeInterval(5)
        while !condition() {
            if Date() > deadline { return XCTFail("timed out waiting for \(description)") }
            try await Task.sleep(for: .milliseconds(10))
        }
    }

    /// A view model with an image open and a library of A_Look and B_Look.
    private func setUp() async throws -> (AppViewModel, a: CubeLUT, aFile: URL) {
        let viewModel = AppViewModel(engine: FakeRenderEngine())
        let aFile = try Fixtures.writeCube(Fixtures.identityCubeText(size: 2), named: "A_Look.cube", in: tempDirectory)
        try Fixtures.writeCube(Fixtures.identityCubeText(size: 2), named: "B_Look.cube", in: tempDirectory)
        viewModel.library.setFolder(tempDirectory)
        while viewModel.library.isScanning { try await Task.sleep(for: .milliseconds(10)) }
        viewModel.openImage(url: try Fixtures.writeGradientPNG(width: 16, height: 12, named: "shot.png", in: tempDirectory))
        try await waitUntil("the image") { viewModel.sourceImage != nil }
        return (viewModel, viewModel.library.allLUTs[0], aFile)
    }

    private func assertDescribesNoGrade(_ viewModel: AppViewModel, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertFalse(viewModel.lutIsApplied, file: file, line: line)
        XCTAssertFalse(viewModel.isComparisonAvailable, "a split view of two identical halves", file: file, line: line)
        XCTAssertEqual(viewModel.histogramSource, .original, file: file, line: line)
        XCTAssertEqual(viewModel.windowSubtitle, "Missing LUT", file: file, line: line)
        XCTAssertEqual(viewModel.gradedPanelCaption, "Adjusted", file: file, line: line)
    }

    func testAnAppliedLUTIsDescribedAsAGrade() async throws {
        let (viewModel, a, _) = try await setUp()
        viewModel.selectLUT(a)
        XCTAssertTrue(viewModel.lutIsApplied)
        XCTAssertTrue(viewModel.isComparisonAvailable)
        XCTAssertEqual(viewModel.histogramSource, .graded)
        XCTAssertEqual(viewModel.windowSubtitle, "A_Look")
        XCTAssertEqual(viewModel.gradedPanelCaption, "A_Look")
    }

    /// At zero strength the LUT is resolved and selected, so the subtitle keeps its name; it just
    /// contributes nothing, so there is nothing to compare.
    func testALUTAtZeroStrengthKeepsItsNameButOffersNoComparison() async throws {
        let (viewModel, a, _) = try await setUp()
        viewModel.selectLUT(a)
        viewModel.setLUTIntensity(0)
        XCTAssertFalse(viewModel.lutIsApplied)
        XCTAssertFalse(viewModel.isComparisonAvailable)
        XCTAssertEqual(viewModel.windowSubtitle, "A_Look")
    }

    func testAReferenceThatDoesNotResolveDescribesNoGrade() async throws {
        let (viewModel, _, _) = try await setUp()
        let elsewhere = try Fixtures.writeCube(Fixtures.identityCubeText(size: 2), named: "Stray.cube",
                                               in: try makeSubfolder("stray"))
        viewModel.selectLUT(try CubeLUT(url: elsewhere))   // in no library and no registry
        XCTAssertNil(viewModel.selectedLUT, "precondition")
        assertDescribesNoGrade(viewModel)
    }

    func testALUTWhoseFileCannotBeReadDescribesNoGrade() async throws {
        let (viewModel, a, aFile) = try await setUp()
        try FileManager.default.removeItem(at: aFile)
        viewModel.selectLUT(a)
        try await waitUntil("the check") { viewModel.isLUTUnreadable }
        assertDescribesNoGrade(viewModel)
    }

    /// With an adjustment as well, there *is* something to compare — but it is an adjustment, not a
    /// grade, and the captions say so.
    func testAnAdjustmentBesideAnUnreadableLUTIsCaptionedAsAnAdjustment() async throws {
        let (viewModel, a, aFile) = try await setUp()
        try FileManager.default.removeItem(at: aFile)
        viewModel.selectLUT(a)
        try await waitUntil("the check") { viewModel.isLUTUnreadable }
        viewModel.adjustmentBinding(for: .exposure).wrappedValue = 0.5

        XCTAssertTrue(viewModel.isComparisonAvailable)
        XCTAssertEqual(viewModel.histogramSource, .adjusted)
        XCTAssertEqual(viewModel.gradedPanelCaption, "Adjusted")
    }

    private func makeSubfolder(_ name: String) throws -> URL {
        let url = tempDirectory.appendingPathComponent(name)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }
}
