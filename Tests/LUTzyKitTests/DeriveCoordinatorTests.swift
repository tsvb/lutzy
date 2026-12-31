import XCTest
import simd
@testable import LUTzyKit

/// The derive *pipeline* needs files to run on (see `DeriveEndToEndTests`), but its
/// lifecycle — naming, the scratch-until-saved rule, cancellation, and the save
/// itself — does not. Splitting the save into a `performSave(to:)` core plus a
/// panel wrapper is what makes that reachable.
@MainActor
final class DeriveCoordinatorTests: TempDirectoryTestCase {

    /// Stand in for a completed derive without running the extractor.
    ///
    /// The LUT is built through `DeriveCoordinator.makeDerivedLUT` — the same call `derive` makes —
    /// rather than with a hand-rolled `CubeLUT`. A fixture that constructs its own is free to differ
    /// from production in the field under test, which is precisely how the derived-LUT resolution
    /// bug survived two green tests until Step 9.
    private func installScratchResult(
        on coordinator: DeriveCoordinator,
        named name: String = "shot_recipe_33_Rec709"
    ) throws -> URL {
        let scratch = tempDirectory.appendingPathComponent("\(name).cube")
        let cube = [SIMD3<Float>](repeating: SIMD3(0.25, 0.5, 0.75), count: 8)
        try CubeLUT.write(cube: cube, size: 2, title: name, to: scratch)
        let lut = DeriveCoordinator.makeDerivedLUT(cube: cube, size: 2, name: name)
        coordinator.setScratchResult(lut: lut, report: nil, scratchURL: scratch)
        return scratch
    }

    /// The scratch file is still written and still kept — Step 9 changed what *names* the LUT, not
    /// the bookkeeping around it. A derived LUT's identity must not be a temp path, and the temp file
    /// must still be there for `performSave` to copy.
    func testTheDerivedLUTIsNotNamedAfterItsScratchFile() throws {
        let coordinator = DeriveCoordinator()
        let scratch = try installScratchResult(on: coordinator)

        XCTAssertTrue(FileManager.default.fileExists(atPath: scratch.path),
                      "the scratch .cube is still written and kept")
        let lut = try XCTUnwrap(coordinator.derivedLUT)
        XCTAssertTrue(lut.lutID.isDerived, "a derived LUT carries a derived:// identity")
        XCTAssertNotEqual(lut.id, scratch.path,
                          "a temp path must never be a LUT's identity — it can be reused after a sweep")
    }

    // MARK: - Naming

    func testDerivedNameEncodesSourceAndSize() {
        let jpg = URL(fileURLWithPath: "/photos/20260525_102528_L1031183.JPG")
        XCTAssertEqual(
            DeriveCoordinator.derivedName(forJPG: jpg, size: 33),
            "20260525_102528_L1031183_recipe_33_Rec709"
        )
    }

    /// Two derives that start from the same frame and differ in how many follow it must not share a
    /// name.
    func testDerivedNameSaysHowManyPairsFollowedTheFirst() {
        let jpg = URL(fileURLWithPath: "/photos/shot.JPG")
        XCTAssertEqual(DeriveCoordinator.derivedName(forJPG: jpg, pairCount: 5, size: 33),
                       "shot_and_4_more_recipe_33_Rec709")
        XCTAssertEqual(DeriveCoordinator.derivedName(forJPG: jpg, pairCount: 1, size: 33),
                       DeriveCoordinator.derivedName(forJPG: jpg, size: 33))
    }

    /// The name has to survive a round trip through the parser's suffix
    /// stripping without losing what makes it identifiable.
    func testDerivedNameSurvivesTheParsersSuffixStripping() throws {
        let name = DeriveCoordinator.derivedName(
            forJPG: URL(fileURLWithPath: "/photos/shot.JPG"), size: 33
        )
        let url = tempDirectory.appendingPathComponent("\(name).cube")
        try CubeLUT.write(cube: [SIMD3<Float>](repeating: .zero, count: 8), size: 2, title: name, to: url)

        let parsed = try CubeLUT(url: url)
        XCTAssertEqual(parsed.name, "shot_recipe", "the _33_Rec709 suffix is stripped for display")
    }

    // MARK: - Sheet lifecycle

    func testPresentAndDismissTogglesTheSheet() {
        let coordinator = DeriveCoordinator()
        XCTAssertFalse(coordinator.isSheetPresented)

        coordinator.present()
        XCTAssertTrue(coordinator.isSheetPresented)

        coordinator.dismiss()
        XCTAssertFalse(coordinator.isSheetPresented)
    }

    /// A finished result outlives the sheet on purpose: the user may reopen it
    /// to read the report or save the LUT.
    func testDismissKeepsAFinishedResult() throws {
        let coordinator = DeriveCoordinator()
        _ = try installScratchResult(on: coordinator)

        coordinator.present()
        coordinator.dismiss()

        XCTAssertNotNil(coordinator.derivedLUT, "closing the sheet must not discard a finished derive")
    }

    func testDismissWithoutAnActiveDeriveDoesNotEmitCanceledStatus() {
        let coordinator = DeriveCoordinator()
        var statuses: [String] = []
        coordinator.onStatus = { statuses.append($0) }

        coordinator.present()
        coordinator.dismiss()

        XCTAssertFalse(statuses.contains("Derive canceled"),
                       "closing an idle sheet is not a cancellation")
    }

    // MARK: - Saving

    func testPerformSaveCopiesTheScratchCube() throws {
        let coordinator = DeriveCoordinator()
        _ = try installScratchResult(on: coordinator)

        let destination = tempDirectory.appendingPathComponent("Saved.cube")
        try coordinator.performSave(to: destination)

        XCTAssertTrue(FileManager.default.fileExists(atPath: destination.path))
        // And what landed is a real, parseable LUT — not a truncated copy.
        let parsed = try CubeLUT(url: destination)
        XCTAssertEqual(parsed.size, 2)
        XCTAssertTrue(parsed.tableFloats.allSatisfy { $0.isFinite })
    }

    func testPerformSaveReplacesAnExistingFile() throws {
        let coordinator = DeriveCoordinator()
        _ = try installScratchResult(on: coordinator)

        let destination = tempDirectory.appendingPathComponent("Saved.cube")
        try Data("stale contents".utf8).write(to: destination)

        try coordinator.performSave(to: destination)

        let contents = try String(contentsOf: destination, encoding: .utf8)
        XCTAssertFalse(contents.contains("stale"), "an existing file should be replaced, not appended to")
        XCTAssertNoThrow(try CubeLUT(url: destination))
    }

    /// A save that fails must leave the file it was going to replace untouched. It used to delete
    /// the destination before copying, so losing the scratch file (swept, or a full disk) also lost
    /// the user's existing `.cube`.
    func testAFailedSaveLeavesTheExistingFileIntact() throws {
        let coordinator = DeriveCoordinator()
        let scratch = try installScratchResult(on: coordinator)
        let destination = tempDirectory.appendingPathComponent("Saved.cube")
        try Data("the user's own cube".utf8).write(to: destination)
        try FileManager.default.removeItem(at: scratch)

        XCTAssertThrowsError(try coordinator.performSave(to: destination))
        XCTAssertEqual(try String(contentsOf: destination, encoding: .utf8), "the user's own cube")
    }

    func testPerformSaveThrowsWhenThereIsNothingToSave() {
        let coordinator = DeriveCoordinator()
        XCTAssertThrowsError(
            try coordinator.performSave(to: tempDirectory.appendingPathComponent("x.cube"))
        ) { error in
            XCTAssertEqual(error as? DeriveCoordinator.SaveError, .nothingToSave)
        }
    }

    func testSavedCubeIsIndependentOfTheScratchFile() throws {
        let coordinator = DeriveCoordinator()
        let scratch = try installScratchResult(on: coordinator)

        let destination = tempDirectory.appendingPathComponent("Keeper.cube")
        try coordinator.performSave(to: destination)

        // Losing the temp file must not affect what the user saved.
        try FileManager.default.removeItem(at: scratch)
        XCTAssertNoThrow(try CubeLUT(url: destination))
    }

    // MARK: - Pairs

    func testEveryPairReachesTheExtractor() async throws {
        let coordinator = DeriveCoordinator()
        coordinator.extract = { pairs, _, _, _ in Self.finishedResult(pairCount: pairs.count) }
        coordinator.derive(pairs: ["a", "b", "c"].map {
            .init(rawURL: URL(fileURLWithPath: "/\($0).dng"), jpgURL: URL(fileURLWithPath: "/\($0).jpg"))
        })
        await coordinator.runningTask?.value

        XCTAssertEqual(coordinator.report?.pairCount, 3)
        XCTAssertEqual(coordinator.derivedLUT?.name, "a_and_2_more_recipe_2_Rec709")
    }

    /// The sheet's button is disabled with no complete pair; the coordinator does not rely on it.
    func testDerivingFromNoPairsDoesNothing() {
        let coordinator = DeriveCoordinator()
        coordinator.derive(pairs: [])
        XCTAssertFalse(coordinator.isDeriving)
        XCTAssertNil(coordinator.runningTask)
    }

    // MARK: - Cube size

    /// The sheet's picker reaches the extractor. Until this existed the size was the `Options`
    /// default with no way to change it, and nothing checked the default is one the sheet offers.
    func testTheChosenCubeSizeReachesTheExtractorOptions() {
        let coordinator = DeriveCoordinator()
        XCTAssertEqual(coordinator.cubeSize, 33, "the default must not move: saved looks were all 33³")
        XCTAssertTrue(RecipeExtractor.Options.cubeSizeChoices.contains(coordinator.cubeSize),
                      "the default has to be one of the picker's choices, or the picker shows nothing selected")

        for size in RecipeExtractor.Options.cubeSizeChoices {
            coordinator.cubeSize = size
            XCTAssertEqual(coordinator.extractorOptions.cubeSize, size)
        }
        XCTAssertEqual(coordinator.extractorOptions.workingLongEdge, RecipeExtractor.Options().workingLongEdge,
                       "only the cube size is the user's; everything else stays at the defaults")
    }

    func testAnOffListCubeSizeFallsBackToTheDefault() {
        let coordinator = DeriveCoordinator()
        coordinator.cubeSize = 0
        XCTAssertEqual(coordinator.extractorOptions.cubeSize, RecipeExtractor.Options().cubeSize)
    }

    // MARK: - Scratch lifecycle

    /// Each derive gets its own folder under the root, so two windows deriving the same pair at the
    /// same size — the same `derivedName` — cannot overwrite each other's scratch.
    func testEachScratchURLIsUniqueAndLivesUnderTheRoot() throws {
        let root = tempDirectory.appendingPathComponent("root", isDirectory: true)
        let a = try DeriveCoordinator.makeScratchURL(name: "shot_recipe_33_Rec709", root: root)
        let b = try DeriveCoordinator.makeScratchURL(name: "shot_recipe_33_Rec709", root: root)

        XCTAssertNotEqual(a, b)
        XCTAssertEqual(a.lastPathComponent, "shot_recipe_33_Rec709.cube", "the cube keeps its readable name")
        for url in [a, b] {
            XCTAssertEqual(url.deletingLastPathComponent().deletingLastPathComponent().standardizedFileURL,
                           root.standardizedFileURL)
            XCTAssertTrue(FileManager.default.fileExists(atPath: url.deletingLastPathComponent().path),
                          "the per-derive folder is created up front")
        }
    }

    /// One of ours takes its per-derive folder with it. Anything else loses only the file: the test
    /// seam accepts any URL, and deleting *its* parent would delete whatever directory held it.
    func testRemovingScratchDeletesOnlyWhatLUTzyCreated() throws {
        let root = tempDirectory.appendingPathComponent("root", isDirectory: true)
        let ours = try DeriveCoordinator.makeScratchURL(name: "ours", root: root)
        try CubeLUT.write(cube: [SIMD3<Float>](repeating: .zero, count: 8), size: 2, title: "ours", to: ours)

        DeriveCoordinator.removeScratch(at: ours, root: root)
        XCTAssertFalse(FileManager.default.fileExists(atPath: ours.deletingLastPathComponent().path),
                       "the per-derive folder goes with the cube")
        XCTAssertTrue(FileManager.default.fileExists(atPath: root.path), "the root itself stays")

        let foreign = tempDirectory.appendingPathComponent("foreign.cube")
        let neighbor = tempDirectory.appendingPathComponent("neighbor.txt")
        try Data().write(to: foreign)
        try Data().write(to: neighbor)

        DeriveCoordinator.removeScratch(at: foreign, root: root)
        XCTAssertFalse(FileManager.default.fileExists(atPath: foreign.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: neighbor.path),
                      "a scratch URL outside the root must never take its parent directory with it")
    }

    /// Closing the window releases the coordinator, and an unsaved derive goes with it. Before,
    /// every completed derive stayed in the temp directory until the OS swept it.
    func testReleasingTheCoordinatorRemovesItsScratchFile() throws {
        var scratch: URL?
        do {
            let coordinator = DeriveCoordinator()
            scratch = try installScratchResult(on: coordinator)
            XCTAssertTrue(FileManager.default.fileExists(atPath: try XCTUnwrap(scratch).path))
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: try XCTUnwrap(scratch).path),
                       "deinit should remove the scratch .cube")
    }

    /// ⌘Q never deallocates, so the next launch sweeps what the last one left — but only what is
    /// stale. A second running LUTzy may hold a fresh, unsaved derive under the same root.
    func testTheLaunchSweepRemovesOnlyStaleScratch() throws {
        let root = tempDirectory.appendingPathComponent("root", isDirectory: true)
        let stale = try DeriveCoordinator.makeScratchURL(name: "stale", root: root).deletingLastPathComponent()
        let fresh = try DeriveCoordinator.makeScratchURL(name: "fresh", root: root).deletingLastPathComponent()
        let now = Date()
        try FileManager.default.setAttributes([.modificationDate: now.addingTimeInterval(-2 * 86_400)],
                                              ofItemAtPath: stale.path)
        try FileManager.default.setAttributes([.modificationDate: now.addingTimeInterval(-60)],
                                              ofItemAtPath: fresh.path)

        DeriveCoordinator.sweepStaleScratch(root: root, olderThan: 86_400, now: now)

        XCTAssertFalse(FileManager.default.fileExists(atPath: stale.path), "two days old: swept")
        XCTAssertTrue(FileManager.default.fileExists(atPath: fresh.path), "a minute old: kept")
    }

    /// No root yet — the first launch ever, or a cleared temp directory — is not an error.
    func testTheLaunchSweepToleratesAMissingRoot() {
        let root = tempDirectory.appendingPathComponent("never-created", isDirectory: true)
        DeriveCoordinator.sweepStaleScratch(root: root)
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.path), "the sweep must not create the root")
    }

    // MARK: - Error reporting

    func testDeriveReportsAFailureThroughOnError() async throws {
        let coordinator = DeriveCoordinator()
        var errors: [String] = []
        coordinator.onError = { errors.append($0) }
        coordinator.onDerived = { _ in XCTFail("should not have produced a LUT") }

        // Neither file is a decodable RAW/JPG pair.
        let missing = tempDirectory.appendingPathComponent("nope.dng")
        let jpg = try Fixtures.writeJPEG(width: 16, height: 16, orientation: 1, named: "a.jpg", in: tempDirectory)
        coordinator.derive(pairs: [.init(rawURL: missing, jpgURL: jpg)])

        let deadline = Date().addingTimeInterval(5)
        while coordinator.isDeriving {
            if Date() > deadline { return XCTFail("derive did not finish") }
            try await Task.sleep(for: .milliseconds(10))
        }

        XCTAssertEqual(errors.count, 1, "a failed derive must surface")
        XCTAssertTrue(errors[0].hasPrefix("Derive failed:"), errors[0])
        XCTAssertEqual(coordinator.progress, 0, "a failed derive should reset progress")
        XCTAssertNil(coordinator.derivedLUT)
    }

    func testDeriveIgnoresASecondRequestWhileRunning() async throws {
        let coordinator = DeriveCoordinator()
        let jpg = try Fixtures.writeJPEG(width: 16, height: 16, orientation: 1, named: "a.jpg", in: tempDirectory)
        let missing = tempDirectory.appendingPathComponent("nope.dng")

        var errorCount = 0
        coordinator.onError = { _ in errorCount += 1 }

        coordinator.derive(pairs: [.init(rawURL: missing, jpgURL: jpg)])
        coordinator.derive(pairs: [.init(rawURL: missing, jpgURL: jpg)])   // must be a no-op

        let deadline = Date().addingTimeInterval(5)
        while coordinator.isDeriving {
            if Date() > deadline { return XCTFail("derive did not finish") }
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertEqual(errorCount, 1, "the second request should have been ignored, not queued")
    }

    // MARK: - A cancel after the extractor's last check

    private nonisolated static func finishedResult(pairCount: Int = 1) -> RecipeExtractor.Result {
        RecipeExtractor.Result(
            cube: [SIMD3<Float>](repeating: SIMD3(0.25, 0.5, 0.75), count: 8),
            size: 2,
            report: RecipeReport(
                toneCurve: [], saturationRatio: 1, sharpeningRatio: 1, pairCount: pairCount, sampleCount: 1,
                cubeCoveragePercent: 100, alignmentShift: (dx: 0, dy: 0), cameraInfo: nil
            )
        )
    }

    /// An extractor that has already passed its last cancellation check — it never polls again —
    /// and returns only when the test opens `gate`. That is the window the generation guard closes.
    private func heldExtraction(_ gate: DispatchSemaphore) -> DeriveCoordinator.Extraction {
        let result = Self.finishedResult()
        return { _, _, _, _ in
            gate.wait()
            return result
        }
    }

    /// **A derive canceled after the extractor's last check publishes nothing.** It used to: the
    /// cancel only reached `Task.isCancelled`, which nothing polled any more, so the closed sheet's
    /// derive went on to install its LUT, select it in the window, and report "Recipe derived" over
    /// "Derive canceled". Its scratch cube must not be left behind either.
    func testADeriveCanceledAfterTheExtractorFinishesPublishesNothing() async throws {
        let coordinator = DeriveCoordinator()
        let gate = DispatchSemaphore(value: 0)
        coordinator.extract = heldExtraction(gate)
        var derived: [CubeLUT] = []
        var statuses: [String] = []
        coordinator.onDerived = { derived.append($0) }
        coordinator.onStatus = { statuses.append($0) }

        let jpg = tempDirectory.appendingPathComponent("late-\(UUID().uuidString).jpg")
        coordinator.present()
        coordinator.derive(pairs: [.init(rawURL: tempDirectory.appendingPathComponent("x.dng"), jpgURL: jpg)])
        let running = try XCTUnwrap(coordinator.runningTask)
        coordinator.dismiss()
        gate.signal()
        await running.value

        XCTAssertEqual(derived.count, 0, "a canceled derive must not select its LUT")
        XCTAssertNil(coordinator.derivedLUT)
        XCTAssertNil(coordinator.report)
        XCTAssertFalse(coordinator.isDeriving)
        XCTAssertEqual(statuses.last, "Derive canceled")

        let name = DeriveCoordinator.derivedName(forJPG: jpg, size: 2)
        let folders = (try? FileManager.default.contentsOfDirectory(
            at: DeriveCoordinator.scratchRoot, includingPropertiesForKeys: nil
        )) ?? []
        let leftover = folders.filter {
            FileManager.default.fileExists(atPath: $0.appendingPathComponent("\(name).cube").path)
        }
        XCTAssertEqual(leftover, [], "a discarded derive must remove the scratch cube it wrote")
    }

    /// **And it cannot touch the derive that replaced it.** `dismiss()` clears `isDeriving`, so a new
    /// derive can start while the canceled one is still finishing. The stale one used to mark the new
    /// one finished and install its own result in the new one's place.
    func testALateFinishFromACanceledDeriveLeavesTheNextOneAlone() async throws {
        let coordinator = DeriveCoordinator()
        var derived: [CubeLUT] = []
        coordinator.onDerived = { derived.append($0) }
        let raw = tempDirectory.appendingPathComponent("x.dng")
        let jpg = tempDirectory.appendingPathComponent("y.jpg")

        let firstGate = DispatchSemaphore(value: 0)
        coordinator.extract = heldExtraction(firstGate)
        coordinator.derive(pairs: [.init(rawURL: raw, jpgURL: jpg)])
        let first = try XCTUnwrap(coordinator.runningTask)
        coordinator.dismiss()

        let secondGate = DispatchSemaphore(value: 0)
        coordinator.extract = heldExtraction(secondGate)
        coordinator.derive(pairs: [.init(rawURL: raw, jpgURL: jpg)])
        let second = try XCTUnwrap(coordinator.runningTask)

        firstGate.signal()
        await first.value
        XCTAssertTrue(coordinator.isDeriving, "the stale derive must not mark the running one finished")
        XCTAssertNil(coordinator.derivedLUT, "the stale derive's result must not be installed")
        XCTAssertEqual(derived.count, 0)

        secondGate.signal()
        await second.value
        XCTAssertFalse(coordinator.isDeriving)
        XCTAssertNotNil(coordinator.derivedLUT, "the live derive still publishes")
        XCTAssertEqual(derived.count, 1)
    }
}
