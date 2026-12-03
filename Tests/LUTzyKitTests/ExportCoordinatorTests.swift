import XCTest
import CoreImage
@testable import LUTzyKit

/// Export used to be untestable: the work was welded to `NSSavePanel` inside
/// `AppViewModel`, so there was no way to run it headless. Splitting each
/// operation into a `perform…` core plus a panel wrapper is what these tests
/// are standing on.
@MainActor
final class ExportCoordinatorTests: TempDirectoryTestCase {

    private func makeSources(_ names: [String]) throws -> [ExportCoordinator.BatchItem] {
        try names.map { name in
            let url = try Fixtures.writeJPEG(
                width: 32, height: 24, orientation: 1, named: "\(name).jpg", in: tempDirectory
            )
            return ExportCoordinator.BatchItem(url: url, data: nil, name: name)
        }
    }

    private func destinationFolder() throws -> URL {
        let folder = tempDirectory.appendingPathComponent("out")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        return folder
    }

    // MARK: - Naming

    func testExportBaseNameAppendsLUTWithUnderscores() throws {
        let url = try Fixtures.writeCube(
            Fixtures.identityCubeText(size: 2), named: "LEICA BW NAT.cube", in: tempDirectory
        )
        let lut = try CubeLUT(url: url)

        XCTAssertEqual(
            ExportCoordinator.exportBaseName(source: "R0010966", lut: lut),
            "R0010966_LEICA_BW_NAT",
            "spaces in a LUT name should become underscores"
        )
        XCTAssertEqual(
            ExportCoordinator.exportBaseName(source: "R0010966", lut: nil),
            "R0010966",
            "no LUT means no suffix"
        )
    }

    func testDefaultFileNameUsesTheFormatExtension() {
        XCTAssertEqual(
            ExportCoordinator.defaultFileName(source: "photo", lut: nil, format: .jpeg),
            "photo.jpg"
        )
        XCTAssertEqual(
            ExportCoordinator.defaultFileName(source: "photo", lut: nil, format: .tiff),
            "photo.tif"
        )
    }

    // MARK: - Single export

    /// An `ImageSource` for a real file on disk, so the engine has something to decode.
    private func makeSource(width: Int = 16, height: Int = 16, named name: String = "src.png") throws -> ImageSource {
        let url = try Fixtures.writeGradientPNG(width: width, height: height, named: name, in: tempDirectory)
        return ImageSource(url: url, nativeExtent: CGSize(width: width, height: height))
    }

    func testPerformExportWritesTheFile() async throws {
        let coordinator = ExportCoordinator()
        var statuses: [String] = []
        coordinator.onStatus = { statuses.append($0) }
        coordinator.onError = { XCTFail("unexpected error: \($0)") }

        let destination = tempDirectory.appendingPathComponent("out.jpg")
        coordinator.performExport(
            source: try makeSource(), document: EditDocument(), lut: nil, to: destination
        )

        try await waitUntil { !coordinator.isExporting }
        XCTAssertTrue(FileManager.default.fileExists(atPath: destination.path))
        XCTAssertEqual(Fixtures.storedSize(of: destination), CGSize(width: 16, height: 16))
        XCTAssertEqual(statuses.last, "Exported: out.jpg")
    }

    func testPerformExportReportsAFailedWriteThroughOnError() async throws {
        let coordinator = ExportCoordinator()
        var errors: [String] = []
        coordinator.onError = { errors.append($0) }

        // A directory that doesn't exist — the encode succeeds, the write fails.
        let destination = tempDirectory
            .appendingPathComponent("no-such-folder")
            .appendingPathComponent("out.jpg")
        coordinator.performExport(
            source: try makeSource(), document: EditDocument(), lut: nil, to: destination
        )

        try await waitUntil { !coordinator.isExporting }
        XCTAssertEqual(errors.count, 1, "a failed write must surface, not vanish")
        XCTAssertTrue(errors[0].hasPrefix("Export failed:"), errors[0])
        // Not merely "an error appeared": a *write* failure has to be distinguishable from the
        // encode failure below, or one message would satisfy both tests.
        XCTAssertNotEqual(errors[0], "Export failed: Export failed",
                          "this path should report the filesystem's error, not the encoder's")
    }

    /// The other half of the failure surface: the *encode* fails rather than the write. A bare
    /// "some error appeared" assertion would be satisfied by either, and by neither reaching the
    /// user — this pins that an engine failure gets reported too, and that the busy flag clears.
    func testPerformExportReportsAFailedEncodeThroughOnError() async throws {
        let fake = FakeRenderEngine()
        await fake.setShouldFailEncode(true)
        let coordinator = ExportCoordinator(engine: fake)
        var errors: [String] = []
        coordinator.onError = { errors.append($0) }
        coordinator.onStatus = { _ in }

        let destination = tempDirectory.appendingPathComponent("out.jpg")
        coordinator.performExport(
            source: try makeSource(), document: EditDocument(), lut: nil, to: destination
        )

        try await waitUntil { !coordinator.isExporting }
        XCTAssertEqual(errors, ["Export failed: Export failed"],
                       "a failed encode must surface with the engine's own error")
        XCTAssertFalse(FileManager.default.fileExists(atPath: destination.path),
                       "a failed encode must not leave a file behind")
    }

    // MARK: - Batch export

    func testBatchExportWritesEveryImage() async throws {
        let coordinator = ExportCoordinator()
        coordinator.format = .png
        coordinator.onError = { XCTFail("unexpected error: \($0)") }

        let items = try makeSources(["a", "b", "c"])
        let folder = try destinationFolder()

        let outcome = await coordinator.performBatchExport(items, document: EditDocument(), lut: nil, to: folder)

        XCTAssertEqual(outcome, .init(exported: 3, failed: 0, total: 3))
        for name in ["a", "b", "c"] {
            XCTAssertTrue(
                FileManager.default.fileExists(atPath: folder.appendingPathComponent("\(name).png").path),
                "\(name).png should have been written"
            )
        }
        XCTAssertFalse(coordinator.isExporting, "the run should clear its own busy flag")
        XCTAssertEqual(coordinator.batchProgress, 0, "progress should reset when the run ends")
    }

    /// One export at a time. A second Export All, or a ⌘S, asked for while a batch is mid-run is
    /// refused and says so: it encodes nothing, and the running batch keeps its busy flag (and so
    /// its Cancel button) and finishes every image.
    func testASecondExportWhileABatchIsRunningIsRefused() async throws {
        let fake = FakeRenderEngine()
        await fake.gateEncodes()
        let coordinator = ExportCoordinator(engine: fake)
        coordinator.format = .png
        var statuses: [String] = []
        coordinator.onStatus = { statuses.append($0) }
        coordinator.onError = { XCTFail("unexpected error: \($0)") }

        let items = try makeSources(["a", "b"])
        let folder = try destinationFolder()
        let first = Task {
            await coordinator.performBatchExport(items, document: EditDocument(), lut: nil, to: folder)
        }
        try await waitUntil { await fake.parkedEncodeCount == 1 }  // the first batch is mid-encode

        // Both attempts run as tasks and the test waits for either the refusal or a second encode,
        // so an unguarded coordinator fails here rather than parking its own encode behind the gate
        // and hanging the suite.
        let refusals = { statuses.filter { $0 == ExportCoordinator.busyMessage }.count }
        let second = Task {
            await coordinator.performBatchExport(items, document: EditDocument(), lut: nil, to: folder)
        }
        coordinator.performExport(source: try makeSource(), document: EditDocument(), lut: nil,
                                  to: tempDirectory.appendingPathComponent("single.png"))
        try await waitUntil {
            if refusals() == 2 { return true }
            return await fake.encodeRequests.count > 1
        }

        let encodes = await fake.encodeRequests.count
        XCTAssertEqual(encodes, 1, "neither refused export may reach the engine")
        XCTAssertEqual(refusals(), 2, "each refusal says so")
        XCTAssertTrue(coordinator.isExporting, "the running batch must keep its busy flag")
        XCTAssertTrue(coordinator.isBatchExporting, "and with it, its Cancel button")

        await fake.releaseEncodes()
        let secondOutcome = await second.value
        XCTAssertEqual(secondOutcome, .init(exported: 0, failed: 0, total: 2, refused: true))
        let outcome = await first.value
        XCTAssertEqual(outcome, .init(exported: 2, failed: 0, total: 2))
        XCTAssertFalse(coordinator.isExporting)
    }

    /// Two windows, each with its own coordinator, exporting the same image into one folder at the
    /// same time (B26). Both used to choose `a.png` before encoding, and the later write replaced
    /// the earlier. Now each takes its name as it writes, so both files survive.
    func testTwoWindowsExportingIntoOneFolderKeepBothFiles() async throws {
        let first = FakeRenderEngine(), second = FakeRenderEngine()
        await first.gateEncodes()
        await second.gateEncodes()
        let windowA = ExportCoordinator(engine: first), windowB = ExportCoordinator(engine: second)
        windowA.format = .png
        windowB.format = .png
        let items = try makeSources(["a"])
        let folder = try destinationFolder()

        let a = Task { await windowA.performBatchExport(items, document: EditDocument(), lut: nil, to: folder) }
        let b = Task { await windowB.performBatchExport(items, document: EditDocument(), lut: nil, to: folder) }
        // Both are mid-encode: under the old code, both had already chosen `a.png` by now.
        try await waitUntil {
            let parked = await first.parkedEncodeCount + second.parkedEncodeCount
            return parked == 2
        }
        await first.releaseEncodes()
        let outcomeA = await a.value
        await second.releaseEncodes()
        let outcomeB = await b.value

        XCTAssertEqual(outcomeA, .init(exported: 1, failed: 0, total: 1))
        XCTAssertEqual(outcomeB, .init(exported: 1, failed: 0, total: 1))
        let written = try FileManager.default.contentsOfDirectory(atPath: folder.path).sorted()
        XCTAssertEqual(written, ["a 2.png", "a.png"], "neither window may replace the other's file")
    }

    /// A file that appears under the export's name while the image is encoding — a ⌘S from another
    /// window, another app — is left alone, and the export takes the next name.
    func testAFileThatAppearsDuringTheEncodeIsNotOverwritten() async throws {
        let fake = FakeRenderEngine()
        await fake.gateEncodes()
        let coordinator = ExportCoordinator(engine: fake)
        coordinator.format = .png
        let folder = try destinationFolder()
        let run = Task {
            await coordinator.performBatchExport(try self.makeSources(["a"]), document: EditDocument(),
                                                 lut: nil, to: folder)
        }
        try await waitUntil { await fake.parkedEncodeCount == 1 }

        let theirs = folder.appendingPathComponent("a.png")
        try Data("theirs".utf8).write(to: theirs)
        await fake.releaseEncodes()
        let outcome = try await run.value

        XCTAssertEqual(outcome, .init(exported: 1, failed: 0, total: 1))
        XCTAssertEqual(try Data(contentsOf: theirs), Data("theirs".utf8))
        XCTAssertEqual(try Data(contentsOf: folder.appendingPathComponent("a 2.png")), Data("fake-PNG".utf8))
    }

    /// Each item's own develop replaces the batch document's (Step 11); an item without one keeps
    /// the document's. The look — here an adjustment — goes to every image either way.
    func testBatchExportRendersEachItemWithItsOwnDevelop() async throws {
        let fake = FakeRenderEngine()
        let coordinator = ExportCoordinator(engine: fake)
        coordinator.format = .png
        coordinator.onStatus = { _ in }
        var warm = RAWDevelopSettings.neutral
        warm.neutralTemperature = 3200
        var documentDevelop = RAWDevelopSettings.neutral
        documentDevelop.exposure = 0.5
        let document = EditDocument(rawDevelop: documentDevelop, adjustments: [.vibrance(amount: 0.3)])

        let sources = try makeSources(["a", "b"])
        let items = [
            ExportCoordinator.BatchItem(url: sources[0].url, data: nil, name: "a", develop: warm),
            ExportCoordinator.BatchItem(url: sources[1].url, data: nil, name: "b"),
        ]
        _ = await coordinator.performBatchExport(items, document: document, lut: nil, to: try destinationFolder())

        let rendered = await fake.encodeRequests.map(\.document)
        XCTAssertEqual(rendered.map(\.rawDevelop), [warm, documentDevelop])
        XCTAssertEqual(rendered.map(\.adjustments), [[.vibrance(amount: 0.3)], [.vibrance(amount: 0.3)]])
    }

    func testBatchExportAppliesTheLUTToTheFilenames() async throws {
        let coordinator = ExportCoordinator()
        coordinator.format = .jpeg
        let lutURL = try Fixtures.writeCube(
            Fixtures.identityCubeText(size: 2), named: "My Look.cube", in: tempDirectory
        )
        let lut = try CubeLUT(url: lutURL)

        let items = try makeSources(["shot"])
        let folder = try destinationFolder()
        _ = await coordinator.performBatchExport(items, document: EditDocument(), lut: lut, to: folder)

        XCTAssertTrue(
            FileManager.default.fileExists(atPath: folder.appendingPathComponent("shot_My_Look.jpg").path),
            "the LUT name should be in the exported filename"
        )
    }

    /// A failure partway through must not abort the run — the user should get
    /// every image that could be exported, and a count of the ones that couldn't.
    func testBatchExportSkipsAndCountsFailuresWithoutAborting() async throws {
        let coordinator = ExportCoordinator()
        coordinator.onError = { XCTFail("a per-item failure should not raise: \($0)") }

        var items = try makeSources(["good1", "good2"])
        // A source that cannot be decoded, sandwiched between two good ones.
        let broken = tempDirectory.appendingPathComponent("broken.jpg")
        try Data("not an image".utf8).write(to: broken)
        items.insert(ExportCoordinator.BatchItem(url: broken, data: nil, name: "broken"), at: 1)

        let folder = try destinationFolder()
        let outcome = await coordinator.performBatchExport(items, document: EditDocument(), lut: nil, to: folder)

        XCTAssertEqual(outcome, .init(exported: 2, failed: 1, total: 3))
        XCTAssertTrue(FileManager.default.fileExists(atPath: folder.appendingPathComponent("good1.jpg").path))
        XCTAssertTrue(
            FileManager.default.fileExists(atPath: folder.appendingPathComponent("good2.jpg").path),
            "the item after the failure must still be exported"
        )
    }

    func testBatchExportDoesNotOverwriteSameNamedSources() async throws {
        let coordinator = ExportCoordinator()

        // Two files with the same basename in different subfolders — exactly
        // what a recursive source-folder scan produces.
        let subA = tempDirectory.appendingPathComponent("a")
        let subB = tempDirectory.appendingPathComponent("b")
        for sub in [subA, subB] {
            try FileManager.default.createDirectory(at: sub, withIntermediateDirectories: true)
            try Fixtures.writeJPEG(width: 16, height: 16, orientation: 1, named: "DSC001.jpg", in: sub)
        }
        let items = [
            ExportCoordinator.BatchItem(url: subA.appendingPathComponent("DSC001.jpg"), data: nil, name: "DSC001"),
            ExportCoordinator.BatchItem(url: subB.appendingPathComponent("DSC001.jpg"), data: nil, name: "DSC001"),
        ]

        let folder = try destinationFolder()
        let outcome = await coordinator.performBatchExport(items, document: EditDocument(), lut: nil, to: folder)

        XCTAssertEqual(outcome.exported, 2)
        XCTAssertTrue(FileManager.default.fileExists(atPath: folder.appendingPathComponent("DSC001.jpg").path))
        XCTAssertTrue(
            FileManager.default.fileExists(atPath: folder.appendingPathComponent("DSC001 2.jpg").path),
            "the second file must not overwrite the first"
        )
    }

    func testBatchExportReportsProgressAsItGoes() async throws {
        let coordinator = ExportCoordinator()
        var statuses: [String] = []
        coordinator.onStatus = { statuses.append($0) }

        let items = try makeSources(["a", "b"])
        let folder = try destinationFolder()
        _ = await coordinator.performBatchExport(items, document: EditDocument(), lut: nil, to: folder)

        XCTAssertTrue(statuses.contains("Exporting 0 of 2…"), "\(statuses)")
        XCTAssertTrue(statuses.contains("Exporting 2 of 2…"), "\(statuses)")
        XCTAssertEqual(statuses.last, "Exported 2 images to out")
    }

    /// A cube that maps everything to black, so both ends of the slider are unmistakable in the
    /// written file: at full strength the export must be black, at zero it must not. Asserting only
    /// the zero end would pass against a batch that ignored the LUT entirely.
    func testBatchExportHonorsTheDocumentsIntensity() async throws {
        let lut = CubeLUT(cube: [SIMD3<Float>](repeating: .zero, count: 8), size: 2, name: "toBlack")
        let folder = try destinationFolder()

        func exportSum(intensity: Double, named name: String) async throws -> CGFloat {
            let coordinator = ExportCoordinator()
            coordinator.format = .png
            let document = EditDocument(lut: LUTSettings(lutID: lut.lutID, intensity: intensity))
            _ = await coordinator.performBatchExport(
                try makeSources([name]), document: document, lut: lut, to: folder
            )
            let exported = folder.appendingPathComponent("\(name)_toBlack.png")
            let image = try XCTUnwrap(CIImage(contentsOf: exported))
            let pixel = try XCTUnwrap(firstPixel(of: image))
            return pixel.0 + pixel.1 + pixel.2
        }

        let atZero = try await exportSum(intensity: 0, named: "slider-off")
        let atFull = try await exportSum(intensity: 1, named: "slider-on")

        XCTAssertGreaterThan(atZero, 30, "intensity 0 should not have blacked the image out")
        XCTAssertLessThan(atFull, 6, "intensity 1 of a to-black cube should have blacked it out")
    }

    // MARK: - Summary text

    func testSummaryWordingCoversSingularPluralAndFailures() {
        let folder = URL(fileURLWithPath: "/tmp/Exports")
        XCTAssertEqual(
            ExportCoordinator.summary(for: .init(exported: 1, failed: 0, total: 1), folder: folder),
            "Exported 1 image to Exports"
        )
        XCTAssertEqual(
            ExportCoordinator.summary(for: .init(exported: 3, failed: 0, total: 3), folder: folder),
            "Exported 3 images to Exports"
        )
        XCTAssertEqual(
            ExportCoordinator.summary(for: .init(exported: 2, failed: 1, total: 3), folder: folder),
            "Exported 2 of 3 (1 failed) to Exports"
        )
    }

    /// **A pending cancel is not overwritten by the next progress line.** Cancel lands while an
    /// image is encoding; that image finishes, and the loop used to report "Exporting 1 of 3…" over
    /// "Canceling after this image…" before stopping. In the app the summary follows in the same
    /// main-actor turn, so the overwrite was never drawn — but the status stream should say what is
    /// happening, and the next caller of `onStatus` may not be so lucky with timing.
    func testAPendingCancelIsNotOverwrittenByProgress() async throws {
        let fake = FakeRenderEngine()
        await fake.gateEncodes()
        let coordinator = ExportCoordinator(engine: fake)
        coordinator.format = .png
        var statuses: [String] = []
        coordinator.onStatus = { statuses.append($0) }

        let folder = try destinationFolder()
        let items = try makeSources(["a", "b", "c"])
        let batch = Task {
            await coordinator.performBatchExport(items, document: EditDocument(), lut: nil, to: folder)
        }
        try await waitUntil { await fake.parkedEncodeCount == 1 }   // image 1 is mid-encode
        coordinator.cancelBatchExport()
        await fake.releaseEncodes()
        let outcome = await batch.value

        XCTAssertTrue(outcome.canceled)
        XCTAssertEqual(outcome.exported, 1, "the image in flight finishes and is kept")
        let afterCancel = statuses.drop { $0 != "Canceling after this image…" }
        XCTAssertEqual(Array(afterCancel), [
            "Canceling after this image…",
            "Canceled — exported 1 of 3 to out",
        ])
    }

    // MARK: - Helpers

    private func waitUntil(
        timeout: TimeInterval = 5,
        _ condition: @MainActor () async -> Bool
    ) async throws {
        let deadline = Date().addingTimeInterval(timeout)
        while await !condition() {
            if Date() > deadline { return XCTFail("condition not met within \(timeout)s") }
            try await Task.sleep(for: .milliseconds(10))
        }
    }

    private func firstPixel(of image: CIImage) -> (CGFloat, CGFloat, CGFloat)? {
        let context = CIContext(options: [.useSoftwareRenderer: true])
        var bytes = [UInt8](repeating: 0, count: 4)
        bytes.withUnsafeMutableBytes { ptr in
            context.render(
                image, toBitmap: ptr.baseAddress!, rowBytes: 4,
                bounds: CGRect(x: 0, y: 0, width: 1, height: 1),
                format: .RGBA8, colorSpace: CGColorSpace(name: CGColorSpace.sRGB)!
            )
        }
        return (CGFloat(bytes[0]), CGFloat(bytes[1]), CGFloat(bytes[2]))
    }
}
