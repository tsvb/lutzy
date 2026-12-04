import XCTest
@testable import LUTzyKit

/// Phase 2 Step 11 through the view model: per-image develop and per-image undo, with the look
/// shared. `EditDocumentStoreTests` pins the store itself; these pin that `AppViewModel` hands it
/// the right image at the right moment.
///
/// Decided at Step 11: the look — LUT, intensity and the Adjust panel — is shared across images as
/// it always was; RAW develop belongs to each image; undo is per image; nothing persists across
/// launches. PNG fixtures stand in for RAWs: `document.rawDevelop` is stored and swapped the same
/// way for any image, and no test here needs a decoder to honor it.
@MainActor
final class EditHistoryTests: TempDirectoryTestCase {

    private func waitUntil(
        _ description: String,
        timeout: TimeInterval = 5,
        _ condition: @MainActor () async -> Bool
    ) async throws {
        let deadline = Date().addingTimeInterval(timeout)
        while await !condition() {
            if Date() > deadline { return XCTFail("timed out waiting for \(description)") }
            try await Task.sleep(for: .milliseconds(10))
        }
    }

    private func image(_ name: String) throws -> URL {
        try Fixtures.writeGradientPNG(width: 32, height: 24, named: name, in: tempDirectory)
    }

    private func open(_ url: URL, in viewModel: AppViewModel) async throws {
        viewModel.openImage(url: url)
        try await waitUntil("\(url.lastPathComponent) to open") { viewModel.sourceName == url.lastPathComponent }
    }

    private func setWhiteBalance(_ kelvin: Double, in viewModel: AppViewModel) {
        viewModel.updateDocument { $0.rawDevelop.neutralTemperature = kelvin }
    }

    // MARK: - Close Image

    /// **Close Image empties the window and keeps the image's edits for the session.** Everything
    /// that describes the image goes; the look stays; the engine is told to let go; and reopening
    /// the file brings back its develop and its undo history.
    func testClosingTheImageEmptiesTheWindowAndKeepsItsEdits() async throws {
        let fake = FakeRenderEngine()
        let viewModel = AppViewModel(engine: fake)
        let a = try image("a.png")
        try await open(a, in: viewModel)
        setWhiteBalance(4200, in: viewModel)
        viewModel.isInspectorPresented = true

        viewModel.closeImage()
        XCTAssertNil(viewModel.sourceImage)
        XCTAssertNil(viewModel.previewNSImage)
        XCTAssertEqual(viewModel.sourceName, "")
        XCTAssertFalse(viewModel.canCloseImage)
        XCTAssertFalse(viewModel.canUndo, "nothing is open, so there is nothing to undo")
        XCTAssertFalse(viewModel.isInspectorPresented)
        XCTAssertEqual(viewModel.statusMessage, AppViewModel.emptyStatus)
        try await waitUntil("the engine to release the image") { await fake.releaseImageCount == 1 }

        try await open(a, in: viewModel)
        XCTAssertEqual(viewModel.document.rawDevelop.neutralTemperature, 4200,
                       "reopening the image brings its develop back")
        XCTAssertTrue(viewModel.canUndo, "and its undo history")
    }

    /// A preview render in flight when the image is closed must not paint the closed window.
    func testARenderLandingAfterCloseDrawsNothing() async throws {
        let fake = FakeRenderEngine()
        let viewModel = AppViewModel(engine: fake)
        try await open(try image("a.png"), in: viewModel)
        await fake.gatePreviews()
        viewModel.updateDocument { $0.adjustments = [.vibrance(amount: 0.4)] }
        try await waitUntil("a render to park") { await fake.parkedPreviewCount > 0 }

        viewModel.closeImage()
        await fake.releasePreviews()
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertNil(viewModel.previewNSImage, "a render for a closed image must be discarded")
        XCTAssertNil(viewModel.originalPreviewNSImage)
    }

    /// A decode still running when the image is closed must not open it afterwards.
    func testClosingDuringADecodeOpensNothing() async throws {
        let viewModel = AppViewModel(engine: FakeRenderEngine())
        viewModel.openImage(url: try image("late.png"))
        viewModel.closeImage()
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertNil(viewModel.sourceImage)
        XCTAssertFalse(viewModel.isLoading)
    }

    // MARK: - Develop belongs to the image

    /// **§8.4, settled.** White balance set on one image used to carry to the next, overriding its
    /// own as-shot value. Now it stays with its image, and comes back when that image does; the look
    /// carries across as it always has.
    func testDevelopStaysWithItsImageWhileTheLookCarriesAcross() async throws {
        let viewModel = AppViewModel(engine: FakeRenderEngine())
        let a = try image("a.png"), b = try image("b.png")

        try await open(a, in: viewModel)
        setWhiteBalance(3200, in: viewModel)
        viewModel.adjustmentBinding(for: .vibrance).wrappedValue = 0.4

        try await open(b, in: viewModel)
        XCTAssertEqual(viewModel.document.rawDevelop, .neutral,
                       "image B must open on its own as-shot develop, not A's 3200 K")
        XCTAssertEqual(AdjustmentControl.vibrance.value(in: viewModel.document.adjustments), 0.4,
                       "the look is shared, so B shows A's vibrance")

        try await open(a, in: viewModel)
        XCTAssertEqual(viewModel.document.rawDevelop.neutralTemperature, 3200,
                       "A's develop must come back with A")
    }

    // MARK: - Undo is per image

    func testUndoIsPerImage() async throws {
        let viewModel = AppViewModel(engine: FakeRenderEngine())
        let a = try image("a.png"), b = try image("b.png")

        try await open(a, in: viewModel)
        XCTAssertFalse(viewModel.canUndo, "nothing to undo on a freshly opened image")
        viewModel.adjustmentBinding(for: .exposure).wrappedValue = 1
        XCTAssertTrue(viewModel.canUndo)

        try await open(b, in: viewModel)
        XCTAssertFalse(viewModel.canUndo, "A's step must not be undoable from B")
        viewModel.undo()
        XCTAssertEqual(AdjustmentControl.exposure.value(in: viewModel.document.adjustments), 1,
                       "⌘Z on B must not take back A's change")

        try await open(a, in: viewModel)
        XCTAssertTrue(viewModel.canUndo)
        viewModel.undo()
        XCTAssertEqual(AdjustmentControl.exposure.value(in: viewModel.document.adjustments), 0)
        XCTAssertTrue(viewModel.canRedo)
        viewModel.redo()
        XCTAssertEqual(AdjustmentControl.exposure.value(in: viewModel.document.adjustments), 1)
    }

    /// Undoing a develop change re-renders the comparison baseline too, which keeps `rawDevelop`.
    func testUndoingADevelopChangeRestoresIt() async throws {
        let viewModel = AppViewModel(engine: FakeRenderEngine())
        try await open(try image("a.png"), in: viewModel)
        setWhiteBalance(3200, in: viewModel)
        setWhiteBalance(9000, in: viewModel)

        viewModel.undo()
        XCTAssertEqual(viewModel.document.rawDevelop.neutralTemperature, 3200)
        viewModel.undo()
        XCTAssertEqual(viewModel.document.rawDevelop, .neutral)
        XCTAssertFalse(viewModel.canUndo)
    }

    /// A slider drag is one step, however many ticks it delivered.
    func testASliderDragIsOneUndoStep() async throws {
        let viewModel = AppViewModel(engine: FakeRenderEngine())
        try await open(try image("a.png"), in: viewModel)

        viewModel.continuousEditChanged(true)
        for ev in [0.1, 0.4, 0.8, 1.2] {
            viewModel.adjustmentBinding(for: .exposure).wrappedValue = ev
        }
        viewModel.continuousEditChanged(false)
        viewModel.adjustmentBinding(for: .vibrance).wrappedValue = 0.3

        viewModel.undo()
        XCTAssertEqual(AdjustmentControl.exposure.value(in: viewModel.document.adjustments), 1.2,
                       "the vibrance change after the drag is its own step")
        viewModel.undo()
        XCTAssertEqual(AdjustmentControl.exposure.value(in: viewModel.document.adjustments), 0,
                       "the whole drag must come back in one ⌘Z")
        XCTAssertFalse(viewModel.canUndo)
    }

    /// **A slider drag that ends where it started leaves Redo available** (B26). The drag's first
    /// tick used to clear Redo for good, though the drag itself was then dropped as no step at all.
    func testADragThatEndsWhereItStartedKeepsRedo() async throws {
        let viewModel = AppViewModel(engine: FakeRenderEngine())
        try await open(try image("a.png"), in: viewModel)
        viewModel.adjustmentBinding(for: .vibrance).wrappedValue = 0.3
        viewModel.undo()
        XCTAssertTrue(viewModel.canRedo)

        viewModel.continuousEditChanged(true)
        for ev in [0.2, 0.6, 0.2, 0] {
            viewModel.adjustmentBinding(for: .exposure).wrappedValue = ev
        }
        XCTAssertFalse(viewModel.canRedo, "mid-drag the drag is a change, so Redo is unavailable")
        viewModel.continuousEditChanged(false)

        XCTAssertTrue(viewModel.canRedo, "the drag came to nothing, so Redo must come back")
        viewModel.redo()
        XCTAssertEqual(AdjustmentControl.vibrance.value(in: viewModel.document.adjustments), 0.3)
    }

    /// A drag that passes back through its start and carries on is still one step, and the step
    /// before it survives; a drag that ends where it started leaves no step at all.
    func testADragThroughItsStartKeepsThePreviousStep() async throws {
        let viewModel = AppViewModel(engine: FakeRenderEngine())
        try await open(try image("a.png"), in: viewModel)
        viewModel.adjustmentBinding(for: .vibrance).wrappedValue = 0.3

        viewModel.continuousEditChanged(true)
        for ev in [0.8, 0, 0.5] { viewModel.adjustmentBinding(for: .exposure).wrappedValue = ev }
        viewModel.continuousEditChanged(false)

        viewModel.undo()
        XCTAssertEqual(AdjustmentControl.exposure.value(in: viewModel.document.adjustments), 0)
        XCTAssertEqual(AdjustmentControl.vibrance.value(in: viewModel.document.adjustments), 0.3,
                       "one ⌘Z must take back the drag and nothing before it")

        viewModel.undo()
        XCTAssertFalse(viewModel.canUndo)

        // A drag that ends where it started leaves nothing — Undo stays disabled rather than
        // offering a step that changes nothing.
        viewModel.continuousEditChanged(true)
        for ev in [0.6, 0] { viewModel.adjustmentBinding(for: .exposure).wrappedValue = ev }
        viewModel.continuousEditChanged(false)
        XCTAssertFalse(viewModel.canUndo, "a drag back to its start is no step")
    }

    /// A drag still under the pointer when the image changes stays one step — on the new image —
    /// rather than one step per tick for the rest of the drag.
    func testADragAcrossAnImageSwitchStaysOneStep() async throws {
        let viewModel = AppViewModel(engine: FakeRenderEngine())
        let a = try image("a.png"), b = try image("b.png")
        try await open(a, in: viewModel)

        viewModel.continuousEditChanged(true)
        viewModel.adjustmentBinding(for: .exposure).wrappedValue = 0.2
        try await open(b, in: viewModel)
        for ev in [0.4, 0.6, 0.8] { viewModel.adjustmentBinding(for: .exposure).wrappedValue = ev }
        viewModel.continuousEditChanged(false)

        viewModel.undo()
        XCTAssertEqual(AdjustmentControl.exposure.value(in: viewModel.document.adjustments), 0.2)
        XCTAssertFalse(viewModel.canUndo, "the rest of the drag on B must be one step, not three")
    }

    /// Choosing a LUT and setting its intensity are steps too; they used to bypass the one
    /// mutation path that now records history.
    func testChoosingALUTAndItsIntensityAreUndoable() async throws {
        let viewModel = AppViewModel(engine: FakeRenderEngine())
        try await open(try image("a.png"), in: viewModel)
        let lut = TestImages.warmLUT()

        viewModel.selectLUT(lut)
        viewModel.setLUTIntensity(0.5)

        viewModel.undo()
        XCTAssertEqual(viewModel.document.lut.intensity, 1)
        XCTAssertEqual(viewModel.document.lut.lutID, lut.lutID)
        viewModel.undo()
        XCTAssertNil(viewModel.document.lut.lutID)
    }

    /// A failed open takes the previous image off the canvas (B24) — and files its develop and
    /// history on the way, as a close does, so reopening it brings both back. Nothing is left
    /// editable while the canvas shows the failure.
    func testAFailedOpenFilesThePreviousImagesEdits() async throws {
        let viewModel = AppViewModel(engine: FakeRenderEngine())
        let a = try image("a.png")
        try await open(a, in: viewModel)
        setWhiteBalance(3200, in: viewModel)

        let broken = tempDirectory.appendingPathComponent("broken.png")
        try Data("not an image".utf8).write(to: broken)
        viewModel.openImage(url: broken)
        try await waitUntil("the failed open to show") { viewModel.failedOpen != nil }

        XCTAssertNil(viewModel.sourceImage)
        XCTAssertFalse(viewModel.canUndo, "no image, so nothing to undo")
        XCTAssertEqual(viewModel.document.rawDevelop, .neutral)

        try await open(a, in: viewModel)
        XCTAssertEqual(viewModel.document.rawDevelop.neutralTemperature, 3200, "A's develop comes back")
        XCTAssertTrue(viewModel.canUndo, "and so does its history")
        viewModel.undo()
        XCTAssertEqual(viewModel.document.rawDevelop, .neutral)
    }

    // MARK: - Export All

    /// Export All gives every image the shared look and **its own** develop: the image on screen
    /// its live settings, the others what was left on them, and an untouched one neutral.
    func testExportAllGivesEachImageItsOwnDevelop() async throws {
        let viewModel = AppViewModel(engine: FakeRenderEngine())
        _ = try image("a.png"); _ = try image("b.png"); _ = try image("c.png")
        viewModel.collection.loadFromFolder(tempDirectory)
        await viewModel.collection.scanCompletion()

        viewModel.selectCollectionImage(at: 0)
        try await waitUntil("a.png") { viewModel.sourceName == "a.png" }
        setWhiteBalance(3200, in: viewModel)
        viewModel.selectCollectionImage(at: 1)
        try await waitUntil("b.png") { viewModel.sourceName == "b.png" }
        setWhiteBalance(9000, in: viewModel)

        // Compared whole, not by temperature: a missing develop (`nil`) would make the batch fall
        // back to the on-screen 9000 K for c, and `nil?.neutralTemperature` cannot tell it from
        // c's own neutral.
        var warm = RAWDevelopSettings.neutral, cool = RAWDevelopSettings.neutral
        warm.neutralTemperature = 3200
        cool.neutralTemperature = 9000
        XCTAssertEqual(viewModel.batchExportRequest.items.map(\.develop), [warm, cool, .neutral])
    }

    /// An image in the source folder that is itself a symlink keeps its develop through Export All.
    /// Each item's key is now resolved during the scan (B26), and it has to be the key
    /// `openImage(url:)` makes, or the batch would look the develop up under a different name and
    /// fall back to neutral. A key derived from the resolved folder plus the file's name, say, would
    /// pass for every plain file and fail here.
    func testASymlinkedImageKeepsItsDevelopThroughExportAll() async throws {
        let elsewhere = tempDirectory.appendingPathComponent("elsewhere")
        let source = tempDirectory.appendingPathComponent("source")
        for folder in [elsewhere, source] {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        }
        let real = try Fixtures.writeGradientPNG(width: 32, height: 24, named: "real.png", in: elsewhere)
        try FileManager.default.createSymbolicLink(at: source.appendingPathComponent("linked.png"),
                                                   withDestinationURL: real)
        _ = try Fixtures.writeGradientPNG(width: 32, height: 24, named: "plain.png", in: source)

        let viewModel = AppViewModel(engine: FakeRenderEngine())
        viewModel.collection.loadFromFolder(source)
        await viewModel.collection.scanCompletion()
        XCTAssertEqual(viewModel.collection.items.map(\.displayName), ["linked", "plain"])

        viewModel.selectCollectionImage(at: 0)
        try await waitUntil("linked.png") { viewModel.sourceName == "linked.png" }
        setWhiteBalance(3200, in: viewModel)
        viewModel.selectCollectionImage(at: 1)  // so the linked image's develop comes from the store
        try await waitUntil("plain.png") { viewModel.sourceName == "plain.png" }

        var warm = RAWDevelopSettings.neutral
        warm.neutralTemperature = 3200
        XCTAssertEqual(viewModel.batchExportRequest.items.map(\.develop), [warm, .neutral])
    }
}
