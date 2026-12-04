import XCTest
import CoreImage
@testable import LUTzyKit

/// **An export refuses a LUT it cannot apply** (B30). Export used to write the image ungraded, still
/// named after the LUT, and report success, whenever the LUT's `.cube` had been moved, deleted or
/// changed since the scan — the pipeline's preview fallback (render as no LUT) reached the file too.
@MainActor
final class MissingLUTExportTests: TempDirectoryTestCase {

    private func imageURL() throws -> URL {
        try Fixtures.writeGradientPNG(width: 16, height: 12, named: "shot.png", in: tempDirectory)
    }

    private func image() throws -> ImageSource {
        ImageSource(url: try imageURL(), nativeExtent: CGSize(width: 16, height: 12))
    }

    /// A LUT read from a file that is then deleted.
    private func deletedLUT(named name: String = "Gone") throws -> CubeLUT {
        let url = try Fixtures.writeCube(Fixtures.identityCubeText(size: 2), named: "\(name).cube", in: tempDirectory)
        let lut = try CubeLUT(url: url)
        try FileManager.default.removeItem(at: url)
        return lut
    }

    private func document(_ lut: CubeLUT?, id: LUTID? = nil, intensity: Double = 1) -> EditDocument {
        EditDocument(lut: LUTSettings(lutID: id ?? lut.map(LUTID.init), intensity: intensity))
    }

    private func assertRefused(_ work: () async throws -> Data, naming name: String,
                               file: StaticString = #filePath, line: UInt = #line) async {
        do {
            _ = try await work()
            XCTFail("the export should have been refused", file: file, line: line)
        } catch ImageError.lutUnavailable(let refused) {
            XCTAssertEqual(refused, name, file: file, line: line)
        } catch {
            XCTFail("refused for the wrong reason: \(error)", file: file, line: line)
        }
    }

    // MARK: - The engine

    func testTheEngineRefusesALUTWhoseFileWasDeleted() async throws {
        let engine = RenderEngine(), lut = try deletedLUT(), source = try image()
        await assertRefused({
            try await engine.encode(source: source, document: self.document(lut), lut: lut, format: .png)
        }, naming: "Gone")
    }

    func testTheEngineRefusesALUTWhoseFileWasReshaped() async throws {
        let url = try Fixtures.writeCube(Fixtures.identityCubeText(size: 2), named: "Look.cube", in: tempDirectory)
        let lut = try CubeLUT(url: url)
        try Fixtures.writeCube(Fixtures.identityCubeText(size: 3), named: "Look.cube", in: tempDirectory)
        let engine = RenderEngine(), source = try image()
        await assertRefused({
            try await engine.encode(source: source, document: self.document(lut), lut: lut, format: .png)
        }, naming: "Look")
    }

    /// A reference the library no longer resolves has no `CubeLUT` to name it, so the name comes
    /// from the ID — the file's name.
    func testTheEngineRefusesAReferenceThatNoLongerResolves() async throws {
        let engine = RenderEngine(), source = try image()
        let id = LUTID(raw: tempDirectory.appendingPathComponent("Vanished.cube").path)
        await assertRefused({
            try await engine.encode(source: source, document: self.document(nil, id: id), lut: nil, format: .png)
        }, naming: "Vanished")
    }

    /// Contributing nothing is not a failure: no LUT, or one at zero strength whose file is gone.
    func testNoLUTOrALUTAtZeroStrengthIsNeverRefused() async throws {
        let engine = RenderEngine(), lut = try deletedLUT(), source = try image()
        let none = try await engine.encode(source: source, document: EditDocument(), lut: nil, format: .png)
        XCTAssertFalse(none.isEmpty)
        let zero = try await engine.encode(source: source, document: document(lut, intensity: 0), lut: lut, format: .png)
        XCTAssertFalse(zero.isEmpty)
    }

    /// The refusal asks the cache the render uses. A filter built before the file went still
    /// applies, and the export is graded with it rather than refused — what the file gets matches
    /// what this engine would draw.
    func testAFilterCachedBeforeTheFileWentStillExports() async throws {
        let url = try Fixtures.writeCube(Fixtures.identityCubeText(size: 2), named: "Kept.cube", in: tempDirectory)
        let lut = try CubeLUT(url: url)
        let engine = RenderEngine(), source = try image()
        _ = try await engine.encode(source: source, document: document(lut), lut: lut, format: .png)
        try FileManager.default.removeItem(at: url)

        let data = try await engine.encode(source: source, document: document(lut), lut: lut, format: .png)
        XCTAssertFalse(data.isEmpty)
    }

    // MARK: - The coordinator

    func testASingleExportWithAMissingLUTWritesNothingAndSaysWhy() async throws {
        let coordinator = ExportCoordinator(engine: RenderEngine())
        coordinator.format = .png
        var errors: [String] = []
        coordinator.onError = { errors.append($0) }
        let destination = tempDirectory.appendingPathComponent("out.png")

        coordinator.performExport(source: try image(), document: document(try deletedLUT()),
                                  lut: try deletedLUT(named: "Gone2"), to: destination)
        let deadline = Date().addingTimeInterval(5)
        while coordinator.isExporting, Date() < deadline { try await Task.sleep(for: .milliseconds(10)) }

        XCTAssertFalse(FileManager.default.fileExists(atPath: destination.path), "nothing may be written")
        XCTAssertEqual(errors.count, 1)
        XCTAssertTrue(errors.first?.contains("can’t be read") == true, errors.first ?? "")
    }

    /// Checked once, before the first image: an Export All with a missing LUT encodes nothing and
    /// says why, rather than "exported 0 of 2 (2 failed)".
    func testExportAllWithAMissingLUTRefusesBeforeTheFirstImage() async throws {
        let fake = FakeRenderEngine()
        let coordinator = ExportCoordinator(engine: fake)
        var errors: [String] = []
        coordinator.onError = { errors.append($0) }
        let lut = try deletedLUT()
        let item = ExportCoordinator.BatchItem(url: try imageURL(), data: nil, name: "shot")
        let folder = tempDirectory.appendingPathComponent("out")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)

        let outcome = await coordinator.performBatchExport([item, item], document: document(lut), lut: lut, to: folder)

        XCTAssertEqual(outcome, .init(exported: 0, failed: 0, total: 2, lutUnavailable: "Gone"))
        let encodes = await fake.encodeRequests.count
        XCTAssertEqual(encodes, 0, "no image may be encoded")
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: folder.path), [])
        XCTAssertEqual(errors.count, 1)
        XCTAssertFalse(coordinator.isExporting, "the refusal must clear the busy flags")
        XCTAssertFalse(coordinator.isBatchExporting)
    }

    /// A file deleted partway through: the run stops at the first refusal, keeps what it wrote,
    /// and says why.
    func testExportAllStopsWhenTheLUTGoesMissingMidRun() async throws {
        let fake = FakeRenderEngine()
        await fake.makeLUTGoMissing(afterEncodes: 1)
        let coordinator = ExportCoordinator(engine: fake)
        coordinator.format = .png
        var errors: [String] = []
        coordinator.onError = { errors.append($0) }
        let url = try Fixtures.writeCube(Fixtures.identityCubeText(size: 2), named: "Look.cube", in: tempDirectory)
        let lut = try CubeLUT(url: url)
        let items = try ["a", "b", "c"].map {
            ExportCoordinator.BatchItem(url: try Fixtures.writeGradientPNG(width: 8, height: 8, named: "\($0).png",
                                                                             in: tempDirectory),
                                        data: nil, name: $0)
        }
        let folder = tempDirectory.appendingPathComponent("out")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)

        let outcome = await coordinator.performBatchExport(items, document: document(lut), lut: lut, to: folder)

        XCTAssertEqual(outcome, .init(exported: 1, failed: 0, total: 3, lutUnavailable: "Look"))
        let encodes = await fake.encodeRequests.count
        XCTAssertEqual(encodes, 2, "the third image is never attempted")
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: folder.path), ["a_Look.png"])
        XCTAssertEqual(errors.count, 1)
        XCTAssertEqual(ExportCoordinator.summary(for: outcome, folder: folder),
                       "Stopped: the LUT “Look” can’t be read — exported 1 of 3 to out")
    }

    func testTheRefusalQuestionMatchesTheEngine() async throws {
        let coordinator = ExportCoordinator(engine: RenderEngine())
        let gone = try deletedLUT()
        let refusal = await coordinator.lutRefusal(document: document(gone), lut: gone)
        if case .lutUnavailable(let name) = refusal { XCTAssertEqual(name, "Gone") } else { XCTFail("not refused") }
        let none = await coordinator.lutRefusal(document: EditDocument(), lut: nil)
        XCTAssertNil(none)
        let zero = await coordinator.lutRefusal(document: document(gone, intensity: 0), lut: gone)
        XCTAssertNil(zero)
    }

    // MARK: - The action bar

    /// A LUT whose file is gone by the time it is selected: the preview is ungraded, so the bar
    /// stops naming it. Selecting another LUT shows that one's name at once, not the last one's
    /// verdict.
    ///
    /// Gone *before* it is selected, as it would have to be against the real engine: once a LUT has
    /// rendered, its filter is cached and goes on applying after the file goes — the preview stays
    /// graded, and the bar rightly keeps the name. (The fake keeps no cache, so it would answer
    /// either way; the order here is the one that describes the app.)
    func testTheBarSaysMissingOnceTheSelectedLUTCannotBeRead() async throws {
        let viewModel = AppViewModel(engine: FakeRenderEngine())
        let gone = try Fixtures.writeCube(Fixtures.identityCubeText(size: 2), named: "A_Look.cube", in: tempDirectory)
        try Fixtures.writeCube(Fixtures.identityCubeText(size: 2), named: "B_Look.cube", in: tempDirectory)
        viewModel.library.setFolder(tempDirectory)
        while viewModel.library.isScanning { try await Task.sleep(for: .milliseconds(10)) }
        let (a, b) = (viewModel.library.allLUTs[0], viewModel.library.allLUTs[1])

        viewModel.openImage(url: try imageURL())
        let deadline = Date().addingTimeInterval(5)
        while viewModel.sourceImage == nil, Date() < deadline { try await Task.sleep(for: .milliseconds(10)) }
        try FileManager.default.removeItem(at: gone)
        viewModel.selectLUT(a)   // renders, settles, and asks
        while !viewModel.isLUTUnreadable, Date() < deadline { try await Task.sleep(for: .milliseconds(10)) }

        XCTAssertEqual(viewModel.lutBarTitle, "Missing LUT")
        XCTAssertTrue(viewModel.canRemoveLUT)
        viewModel.selectLUT(b)
        XCTAssertEqual(viewModel.lutBarTitle, "B Look", "the new LUT is not judged by the last one's answer")
    }
}
