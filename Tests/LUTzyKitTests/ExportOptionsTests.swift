import XCTest
import CoreGraphics
@testable import LUTzyKit

/// Export quality and size (`ExportOptions`), Export All's cancel, and the "Show in Finder" record.
/// Each coordinator here reads a private `UserDefaults` suite, so nothing leaks between tests or
/// into the test process's own defaults.
@MainActor
final class ExportOptionsTests: TempDirectoryTestCase {

    /// A fresh, private suite per test, removed when the test ends. A helper rather than a
    /// `setUp` override, which a `@MainActor` test class would have to fight XCTest's isolation for.
    private lazy var defaults: UserDefaults = {
        let name = "lutzy.tests.\(UUID().uuidString)"
        addTeardownBlock { UserDefaults().removePersistentDomain(forName: name) }
        return UserDefaults(suiteName: name)!
    }()

    private func waitUntil(_ description: String, timeout: TimeInterval = 5, _ condition: () -> Bool) async throws {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition() {
            if Date() > deadline { return XCTFail("timed out waiting for \(description)") }
            try await Task.sleep(for: .milliseconds(10))
        }
    }

    private func makeSource(named name: String = "src.png") throws -> ImageSource {
        let url = try Fixtures.writeGradientPNG(width: 96, height: 64, named: name, in: tempDirectory)
        return ImageSource(url: url, nativeExtent: CGSize(width: 96, height: 64))
    }

    private func makeBatch(_ count: Int) throws -> [ExportCoordinator.BatchItem] {
        try (0..<count).map { i in
            let url = try Fixtures.writeGradientPNG(width: 16, height: 16, named: "b\(i).png", in: tempDirectory)
            return ExportCoordinator.BatchItem(url: url, data: nil, name: "b\(i)")
        }
    }

    private func outputFolder() throws -> URL {
        let folder = tempDirectory.appendingPathComponent("out")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        return folder
    }

    // MARK: - The options themselves

    /// Untouched preferences export exactly as before: 0.95 and full resolution.
    func testTheDefaultsAreTheOldFixedBehaviour() {
        let options = ExportOptions(defaults: defaults)
        XCTAssertEqual(options.jpegQuality, 0.95)
        XCTAssertNil(options.maxLongEdge)
        XCTAssertEqual(options.scale, .full)
    }

    func testStoredPreferencesAreRead() {
        defaults.set(0.8, forKey: AppPreference.exportJPEGQuality)
        defaults.set(2048, forKey: AppPreference.exportMaxLongEdge)
        let options = ExportOptions(defaults: defaults)
        XCTAssertEqual(options.jpegQuality, 0.8)
        XCTAssertEqual(options.maxLongEdge, 2048)
        XCTAssertEqual(options.scale, .fitting(longEdge: 2048))
    }

    /// A damaged preference cannot produce a 0% JPEG or a negative size.
    func testOutOfRangePreferencesAreClamped() {
        defaults.set(0.0, forKey: AppPreference.exportJPEGQuality)
        defaults.set(-10, forKey: AppPreference.exportMaxLongEdge)
        let options = ExportOptions(defaults: defaults)
        XCTAssertEqual(options.jpegQuality, ExportOptions.jpegQualityRange.lowerBound)
        XCTAssertNil(options.maxLongEdge)
        XCTAssertEqual(ExportOptions(jpegQuality: 7).jpegQuality, 1)
    }

    /// Fitting caps the long edge and never enlarges.
    func testFittingScalesTheLongEdgeDownButNeverUp() {
        let scale = RenderScale.fitting(longEdge: 2000)
        XCTAssertEqual(scale.factor(for: CGSize(width: 6000, height: 4000)), 2000.0 / 6000.0, accuracy: 1e-12)
        XCTAssertEqual(scale.factor(for: CGSize(width: 3000, height: 4000)), 0.5, accuracy: 1e-12, "portrait: height is long")
        XCTAssertEqual(scale.factor(for: CGSize(width: 800, height: 600)), 1, "a smaller source is not enlarged")
        XCTAssertFalse(scale.isOnScreen, "an export is never memoized")
        XCTAssertNil(scale.cropRect)
    }

    // MARK: - The options reach the engine

    func testASingleExportUsesTheStoredQualityAndSize() async throws {
        defaults.set(0.7, forKey: AppPreference.exportJPEGQuality)
        defaults.set(1600, forKey: AppPreference.exportMaxLongEdge)
        let fake = FakeRenderEngine()
        let coordinator = ExportCoordinator(engine: fake, defaults: defaults)

        coordinator.performExport(source: try makeSource(), document: EditDocument(), lut: nil,
                                  to: tempDirectory.appendingPathComponent("out.jpg"))
        try await waitUntil("the export") { !coordinator.isExporting }

        let request = await fake.encodeRequests.last
        XCTAssertEqual(request?.scale, .fitting(longEdge: 1600))
        XCTAssertEqual(Double(request?.quality ?? 0), 0.7, accuracy: 1e-9)
    }

    /// Read per export, so a change in Settings applies to the next one without a relaunch.
    func testAChangeInSettingsAppliesToTheNextExport() async throws {
        let fake = FakeRenderEngine()
        let coordinator = ExportCoordinator(engine: fake, defaults: defaults)
        let source = try makeSource()

        coordinator.performExport(source: source, document: EditDocument(), lut: nil,
                                  to: tempDirectory.appendingPathComponent("a.jpg"))
        try await waitUntil("the first export") { !coordinator.isExporting }
        defaults.set(3072, forKey: AppPreference.exportMaxLongEdge)
        coordinator.performExport(source: source, document: EditDocument(), lut: nil,
                                  to: tempDirectory.appendingPathComponent("b.jpg"))
        try await waitUntil("the second export") { !coordinator.isExporting }

        let scales = await fake.encodeRequests.map(\.scale)
        XCTAssertEqual(scales, [.full, .fitting(longEdge: 3072)])
    }

    func testABatchUsesTheStoredOptionsForEveryImage() async throws {
        defaults.set(2048, forKey: AppPreference.exportMaxLongEdge)
        let fake = FakeRenderEngine()
        let coordinator = ExportCoordinator(engine: fake, defaults: defaults)
        _ = await coordinator.performBatchExport(try makeBatch(3), document: EditDocument(), lut: nil,
                                                 to: try outputFolder())
        let scales = await fake.encodeRequests.map(\.scale)
        XCTAssertEqual(scales, Array(repeating: .fitting(longEdge: 2048), count: 3))
    }

    /// Through the real engine: a fitted export really is that size.
    func testAFittedExportHasThatLongEdge() async throws {
        let engine = RenderEngine()
        let data = try await engine.encode(
            source: try makeSource(), document: EditDocument(), lut: nil,
            scale: .fitting(longEdge: 48), format: .png, quality: 1, space: .current
        )
        let image = try Pixels.decode(data)
        XCTAssertEqual(image.width, 48)
        XCTAssertEqual(image.height, 32)
    }

    // MARK: - Cancelling Export All

    /// Cancel stops before the next image; the one in flight finishes and is kept, and the summary
    /// says how far it got.
    func testCancellingStopsBeforeTheNextImage() async throws {
        let coordinator = ExportCoordinator(engine: FakeRenderEngine(), defaults: defaults)
        let folder = try outputFolder()
        var messages: [String] = []
        // The coordinator reports after each image; cancel on the first report after image 1.
        coordinator.onStatus = { message in
            messages.append(message)
            if message == "Exporting 1 of 5…" { coordinator.cancelBatchExport() }
        }

        let outcome = await coordinator.performBatchExport(try makeBatch(5), document: EditDocument(),
                                                           lut: nil, to: folder)

        XCTAssertTrue(outcome.cancelled)
        XCTAssertEqual(outcome.exported, 1)
        XCTAssertEqual(outcome.total, 5)
        let written = try FileManager.default.contentsOfDirectory(atPath: folder.path)
        XCTAssertEqual(written.count, 1, "nothing after the cancel was written")
        XCTAssertEqual(messages.last, "Cancelled — exported 1 of 5 to out")
        XCTAssertFalse(coordinator.isBatchExporting)
        XCTAssertFalse(coordinator.isExporting)
    }

    /// The cancel flag does not outlive its batch: the next Export All runs to the end.
    func testACancelDoesNotCarryIntoTheNextBatch() async throws {
        let coordinator = ExportCoordinator(engine: FakeRenderEngine(), defaults: defaults)
        coordinator.onStatus = { message in
            if message == "Exporting 1 of 3…" { coordinator.cancelBatchExport() }
        }
        _ = await coordinator.performBatchExport(try makeBatch(3), document: EditDocument(), lut: nil,
                                                 to: try outputFolder())
        coordinator.onStatus = nil

        let second = tempDirectory.appendingPathComponent("second")
        try FileManager.default.createDirectory(at: second, withIntermediateDirectories: true)
        let outcome = await coordinator.performBatchExport(try makeBatch(3), document: EditDocument(),
                                                           lut: nil, to: second)
        XCTAssertFalse(outcome.cancelled)
        XCTAssertEqual(outcome.exported, 3)
    }

    /// Cancel outside a batch does nothing — in particular, it cannot arm a cancel for a later one.
    func testCancelWithNoBatchRunningIsANoOp() async throws {
        let coordinator = ExportCoordinator(engine: FakeRenderEngine(), defaults: defaults)
        coordinator.cancelBatchExport()
        let outcome = await coordinator.performBatchExport(try makeBatch(2), document: EditDocument(),
                                                           lut: nil, to: try outputFolder())
        XCTAssertFalse(outcome.cancelled)
        XCTAssertEqual(outcome.exported, 2)
    }

    /// Only a batch shows progress and Cancel.
    func testOnlyABatchCountsAsBatchExporting() async throws {
        let coordinator = ExportCoordinator(engine: FakeRenderEngine(), defaults: defaults)
        var sawBatchFlag = false
        coordinator.onStatus = { _ in sawBatchFlag = sawBatchFlag || coordinator.isBatchExporting }
        coordinator.performExport(source: try makeSource(), document: EditDocument(), lut: nil,
                                  to: tempDirectory.appendingPathComponent("one.jpg"))
        try await waitUntil("the export") { !coordinator.isExporting }
        XCTAssertFalse(sawBatchFlag, "a single export is not a batch")

        _ = await coordinator.performBatchExport(try makeBatch(2), document: EditDocument(), lut: nil,
                                                 to: try outputFolder())
        XCTAssertTrue(sawBatchFlag)
    }

    // MARK: - Show in Finder

    /// A finished export remembers what to reveal — the file, or the folder for a batch — and the
    /// message it was reported with, so the button can disappear with that message.
    func testAFinishedExportRecordsWhatToReveal() async throws {
        let coordinator = ExportCoordinator(engine: FakeRenderEngine(), defaults: defaults)
        var lastMessage: String?
        coordinator.onStatus = { lastMessage = $0 }

        let file = tempDirectory.appendingPathComponent("one.jpg")
        coordinator.performExport(source: try makeSource(), document: EditDocument(), lut: nil, to: file)
        try await waitUntil("the export") { !coordinator.isExporting }
        XCTAssertEqual(coordinator.lastExport?.location, file)
        XCTAssertEqual(coordinator.lastExport?.message, lastMessage)

        let folder = try outputFolder()
        _ = await coordinator.performBatchExport(try makeBatch(2), document: EditDocument(), lut: nil, to: folder)
        XCTAssertEqual(coordinator.lastExport?.location, folder)
        XCTAssertEqual(coordinator.lastExport?.message, lastMessage)
    }

    /// A failed export offers nothing to reveal.
    func testAFailedExportRecordsNothing() async throws {
        let fake = FakeRenderEngine()
        await fake.setShouldFailEncode(true)
        let coordinator = ExportCoordinator(engine: fake, defaults: defaults)
        coordinator.performExport(source: try makeSource(), document: EditDocument(), lut: nil,
                                  to: tempDirectory.appendingPathComponent("fail.jpg"))
        try await waitUntil("the export") { !coordinator.isExporting }
        XCTAssertNil(coordinator.lastExport)
    }
}
