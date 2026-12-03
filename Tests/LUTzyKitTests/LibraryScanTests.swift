import XCTest
@testable import LUTzyKit

/// Covers the folder scans that were moved off the main actor (B3), the error
/// surfacing that used to be dead (`scanError` was set but never displayed),
/// and the collection state that drives navigation.
@MainActor
final class LibraryScanTests: TempDirectoryTestCase {

    /// Scans are asynchronous now, so tests wait on the published state rather
    /// than reading it straight after the call.
    private func waitForScan(_ library: LUTLibrary, timeout: TimeInterval = 5) async throws {
        let deadline = Date().addingTimeInterval(timeout)
        while library.isScanning {
            if Date() > deadline { XCTFail("scan did not finish within \(timeout)s"); return }
            try await Task.sleep(for: .milliseconds(10))
        }
    }

    // MARK: - LUTLibrary

    func testScanReturnsBeforeWorkCompletes() throws {
        let library = LUTLibrary()
        for i in 0..<3 {
            try Fixtures.writeCube(
                Fixtures.identityCubeText(size: 8), named: "lut\(i).cube", in: tempDirectory
            )
        }

        library.scan(tempDirectory)
        // The whole point of B3: the caller is not blocked on parsing.
        XCTAssertTrue(library.isScanning)
        XCTAssertTrue(library.allLUTs.isEmpty, "results should not be ready synchronously")
    }

    func testScanGroupsTopLevelAndSubfolders() async throws {
        let library = LUTLibrary()
        try Fixtures.writeCube(Fixtures.identityCubeText(size: 2), named: "root1.cube", in: tempDirectory)
        try Fixtures.writeCube(Fixtures.identityCubeText(size: 2), named: "root2.cube", in: tempDirectory)

        let leica = tempDirectory.appendingPathComponent("Leica")
        try FileManager.default.createDirectory(at: leica, withIntermediateDirectories: true)
        try Fixtures.writeCube(Fixtures.identityCubeText(size: 2), named: "LEICA VIV.cube", in: leica)

        library.scan(tempDirectory)
        try await waitForScan(library)

        XCTAssertNil(library.scanError)
        XCTAssertEqual(library.allLUTs.count, 3)
        XCTAssertEqual(library.categories.map(\.name), ["General", "Leica"])
        XCTAssertEqual(library.categories.first { $0.name == "General" }?.luts.count, 2)
        XCTAssertEqual(library.categories.first { $0.name == "Leica" }?.luts.count, 1)
    }

    /// The scan parses files concurrently now. Every file must still arrive exactly once, in the
    /// sorted order, whatever order they finished in.
    func testAConcurrentScanParsesEveryFileOnceInOrder() async throws {
        let library = LUTLibrary()
        let names = (0..<40).map { String(format: "look%02d", $0) }
        for name in names.shuffled() {
            try Fixtures.writeCube(Fixtures.identityCubeText(size: 4), named: "\(name).cube", in: tempDirectory)
        }

        library.scan(tempDirectory)
        try await waitForScan(library)

        XCTAssertNil(library.scanError)
        XCTAssertEqual(library.allLUTs.map(\.name), names)
        XCTAssertEqual(Set(library.allLUTs.map(\.id)).count, 40, "no file parsed twice")
    }

    /// Two files can clean to the same display name — `Look.cube` and `Look_Rec709.cube` both read
    /// "Look". Sorted by name alone their order depended on which finished parsing first, so the
    /// sidebar, and ↑/↓, could reorder between scans. The path breaks the tie.
    func testLUTsWithTheSameDisplayNameKeepAStableOrder() async throws {
        try Fixtures.writeCube(Fixtures.identityCubeText(size: 2), named: "Look_Rec709.cube", in: tempDirectory)
        try Fixtures.writeCube(Fixtures.identityCubeText(size: 2), named: "Look.cube", in: tempDirectory)

        for _ in 0..<5 {
            let library = LUTLibrary()
            library.scan(tempDirectory)
            try await waitForScan(library)
            XCTAssertEqual(library.allLUTs.map(\.name), ["Look", "Look"])
            XCTAssertEqual(library.allLUTs.map(\.url.lastPathComponent), ["Look.cube", "Look_Rec709.cube"])
        }
    }

    func testScanSkipsUnparseableFilesButKeepsTheRest() async throws {
        let library = LUTLibrary()
        try Fixtures.writeCube(Fixtures.identityCubeText(size: 2), named: "good.cube", in: tempDirectory)
        try Fixtures.writeCube("this is not a cube", named: "bad.cube", in: tempDirectory)

        library.scan(tempDirectory)
        try await waitForScan(library)

        XCTAssertEqual(library.allLUTs.count, 1, "a malformed file should not sink the whole folder")
        XCTAssertEqual(library.allLUTs.first?.name, "good")
        XCTAssertNil(library.scanError)
    }

    func testScanIgnoresNonCubeFiles() async throws {
        let library = LUTLibrary()
        try Fixtures.writeCube(Fixtures.identityCubeText(size: 2), named: "real.cube", in: tempDirectory)
        try "hello".write(to: tempDirectory.appendingPathComponent("notes.txt"),
                          atomically: true, encoding: .utf8)
        try Fixtures.writeJPEG(width: 8, height: 8, orientation: 1, named: "photo.jpg", in: tempDirectory)

        library.scan(tempDirectory)
        try await waitForScan(library)

        XCTAssertEqual(library.allLUTs.count, 1)
    }

    /// A missing folder is the likeliest failure, since the folder is restored
    /// from a bookmark every launch. `FileManager.enumerator(at:)` hands back a
    /// live-but-empty enumerator for one, so a nil check alone reported "no
    /// LUTs" for what was really a missing directory.
    func testMissingFolderIsReportedAsMissingNotEmpty() async throws {
        let library = LUTLibrary()
        library.scan(tempDirectory.appendingPathComponent("does-not-exist"))
        try await waitForScan(library)

        let error = try XCTUnwrap(library.scanError, "a missing folder must be reported, not silent")
        XCTAssertTrue(error.contains("does-not-exist"), "the message should name the folder: \(error)")
        // The distinction matters to the user: "add some LUTs" and "your folder
        // moved" call for different actions, and a bare non-nil check can't tell
        // them apart because the empty-folder message also names the folder.
        XCTAssertTrue(error.contains("Can't find"),
                      "a missing folder should not be reported as merely empty: \(error)")
        XCTAssertFalse(error.contains("No .cube files"), error)
        XCTAssertTrue(library.allLUTs.isEmpty)
    }

    func testEmptyFolderIsReportedAsEmpty() async throws {
        let library = LUTLibrary()
        library.scan(tempDirectory)
        try await waitForScan(library)

        let error = try XCTUnwrap(library.scanError, "an empty folder should say so")
        XCTAssertTrue(error.contains("No .cube files"), error)
        XCTAssertFalse(error.contains("Can't find"), error)
    }

    func testRescanReplacesPreviousResults() async throws {
        let library = LUTLibrary()
        try Fixtures.writeCube(Fixtures.identityCubeText(size: 2), named: "first.cube", in: tempDirectory)
        library.scan(tempDirectory)
        try await waitForScan(library)
        XCTAssertEqual(library.allLUTs.count, 1)

        try Fixtures.writeCube(Fixtures.identityCubeText(size: 2), named: "second.cube", in: tempDirectory)
        library.scan(tempDirectory)
        try await waitForScan(library)
        XCTAssertEqual(library.allLUTs.count, 2, "a rescan should pick up new files")

        // And a failed rescan clears stale results rather than leaving them up.
        library.scan(tempDirectory.appendingPathComponent("gone"))
        try await waitForScan(library)
        XCTAssertTrue(library.allLUTs.isEmpty)
        XCTAssertNotNil(library.scanError)
    }

    // MARK: - ImageCollection

    func testCollectionScansFolderAndRecordsSubfolders() async throws {
        let collection = ImageCollection()
        try Fixtures.writeJPEG(width: 8, height: 8, orientation: 1, named: "b.jpg", in: tempDirectory)
        try Fixtures.writeJPEG(width: 8, height: 8, orientation: 1, named: "a.jpg", in: tempDirectory)

        let nested = tempDirectory.appendingPathComponent("Trip")
        try FileManager.default.createDirectory(at: nested, withIntermediateDirectories: true)
        try Fixtures.writeJPEG(width: 8, height: 8, orientation: 1, named: "c.jpg", in: nested)

        collection.loadFromFolder(tempDirectory)
        XCTAssertTrue(collection.items.isEmpty, "scan should not block the caller")
        await collection.scanCompletion()

        XCTAssertEqual(collection.items.count, 3)
        XCTAssertTrue(collection.isActive)
        // Top level first (empty subfolder sorts before "Trip"), then by name.
        XCTAssertEqual(collection.items.map(\.displayName), ["a", "b", "c"])
        XCTAssertEqual(collection.items.map(\.subfolder), ["", "", "Trip"])
    }

    /// Regression for B13: a folder holding exactly one image used to leave
    /// `isActive` false, which killed ←/→ and `selectedItem` while the browser
    /// still listed the row.
    func testSingleImageFolderIsActive() async throws {
        let collection = ImageCollection()
        try Fixtures.writeJPEG(width: 8, height: 8, orientation: 1, named: "only.jpg", in: tempDirectory)

        collection.loadFromFolder(tempDirectory)
        await collection.scanCompletion()

        XCTAssertEqual(collection.items.count, 1)
        XCTAssertTrue(collection.isActive, "one image is still a browsable set")
        XCTAssertNotNil(collection.selectedItem)
    }

    func testEmptyFolderIsNotActive() async throws {
        let collection = ImageCollection()
        collection.loadFromFolder(tempDirectory)
        await collection.scanCompletion()

        XCTAssertTrue(collection.items.isEmpty)
        XCTAssertFalse(collection.isActive)
        XCTAssertNil(collection.selectedItem)
    }

    func testCollectionIgnoresUnsupportedFiles() async throws {
        let collection = ImageCollection()
        try Fixtures.writeJPEG(width: 8, height: 8, orientation: 1, named: "keep.jpg", in: tempDirectory)
        try Fixtures.writeCube(Fixtures.identityCubeText(size: 2), named: "skip.cube", in: tempDirectory)
        try "x".write(to: tempDirectory.appendingPathComponent("skip.txt"), atomically: true, encoding: .utf8)

        collection.loadFromFolder(tempDirectory)
        await collection.scanCompletion()

        XCTAssertEqual(collection.items.map(\.displayName), ["keep"])
    }

    func testNavigationStaysInBounds() async throws {
        let collection = ImageCollection()
        for name in ["a", "b", "c"] {
            try Fixtures.writeJPEG(width: 8, height: 8, orientation: 1, named: "\(name).jpg", in: tempDirectory)
        }
        collection.loadFromFolder(tempDirectory)
        await collection.scanCompletion()

        XCTAssertEqual(collection.selectedIndex, 0)
        collection.selectPrevious()
        XCTAssertEqual(collection.selectedIndex, 0, "should not step before the first image")

        collection.selectNext()
        collection.selectNext()
        XCTAssertEqual(collection.selectedIndex, 2)
        collection.selectNext()
        XCTAssertEqual(collection.selectedIndex, 2, "should not step past the last image")
    }

    /// A Photos import made while a folder is still scanning — the launch restore, say — keeps the
    /// collection. The scan used to land afterwards and replace the import with the folder, and
    /// `openFirstImageWhenScanned` then opened the folder's first image over the user's choice.
    /// Both calls run in one main-actor turn, so the import always lands first: no timing involved.
    func testAPhotosImportDuringAFolderScanIsNotOverwritten() async throws {
        let collection = ImageCollection()
        let first = try Fixtures.writeJPEG(width: 8, height: 8, orientation: 1, named: "a.jpg", in: tempDirectory)
        try Fixtures.writeJPEG(width: 8, height: 8, orientation: 1, named: "b.jpg", in: tempDirectory)
        let photo = try Data(contentsOf: first)   // a Photos import arrives as bytes, no URL

        collection.loadFromFolder(tempDirectory)
        collection.addFromData([(name: "Photo 1", data: photo)])
        let published = await collection.scanCompletion()

        XCTAssertFalse(published, "a superseded scan must say so, so nothing opens its first image")
        XCTAssertEqual(collection.items.map(\.displayName), ["Photo 1"])
        XCTAssertNil(collection.items.first?.url)
    }

    /// A Photos import has no source folder, so ⌘R has nothing to rescan over it.
    func testAPhotosImportLeavesNoSourceFolderToRefresh() throws {
        let collection = ImageCollection()
        collection.sourceFolderURL = tempDirectory   // as a restored folder leaves it
        let first = try Fixtures.writeJPEG(width: 8, height: 8, orientation: 1, named: "a.jpg", in: tempDirectory)
        collection.addFromData([(name: "Photo 1", data: try Data(contentsOf: first))])

        XCTAssertNil(collection.sourceFolderURL)
        collection.refresh()
        XCTAssertEqual(collection.items.map(\.displayName), ["Photo 1"], "⌘R must leave the import alone")
    }

    /// The same for a one-off open, which clears the collection: the scan must not refill it.
    func testAOneOffOpenDuringAFolderScanIsNotRefilled() async throws {
        let collection = ImageCollection()
        try Fixtures.writeJPEG(width: 8, height: 8, orientation: 1, named: "a.jpg", in: tempDirectory)

        collection.loadFromFolder(tempDirectory)
        collection.clear()
        let published = await collection.scanCompletion()

        XCTAssertFalse(published)
        XCTAssertTrue(collection.items.isEmpty)
        XCTAssertFalse(collection.isActive)
    }

    /// The converse, so "superseded" is not satisfiable by never publishing: an undisturbed scan
    /// reports that it did.
    func testAnUndisturbedScanReportsThatItPublished() async throws {
        let collection = ImageCollection()
        try Fixtures.writeJPEG(width: 8, height: 8, orientation: 1, named: "a.jpg", in: tempDirectory)
        collection.loadFromFolder(tempDirectory)
        let published = await collection.scanCompletion()
        XCTAssertTrue(published)
        XCTAssertEqual(collection.items.count, 1)
    }

    /// ⌘R keeps the image on screen selected, wherever the rescan puts it. It used to reset the
    /// selection to the first row and reopen nothing, so the browser highlighted one image while
    /// the canvas showed another.
    func testARescanKeepsTheGivenImageSelected() async throws {
        let collection = ImageCollection()
        try Fixtures.writeJPEG(width: 8, height: 8, orientation: 1, named: "b.jpg", in: tempDirectory)
        try Fixtures.writeJPEG(width: 8, height: 8, orientation: 1, named: "c.jpg", in: tempDirectory)
        collection.loadFromFolder(tempDirectory)
        await collection.scanCompletion()
        collection.selectedIndex = 1
        let onScreen = try XCTUnwrap(collection.selectedItem?.url)
        XCTAssertEqual(onScreen.lastPathComponent, "c.jpg")

        // A new file sorts in front, so the image on screen moves down a row.
        try Fixtures.writeJPEG(width: 8, height: 8, orientation: 1, named: "a.jpg", in: tempDirectory)
        collection.loadFromFolder(tempDirectory, keeping: onScreen)
        await collection.scanCompletion()

        XCTAssertEqual(collection.selectedIndex, 2)
        XCTAssertEqual(collection.selectedItem?.url?.lastPathComponent, "c.jpg")
    }

    /// The rescan matches the image on screen by its resolved path — now worked out off the main
    /// actor, alongside the scan (B26) — so a differently spelled URL for the same file still
    /// finds its row. The scan's enumerator spells the temp folder `/private/var/…`; the file as
    /// written, and as a one-off open would have it, is `/var/…`.
    func testARescanFindsTheKeptImageHoweverItsPathIsSpelled() async throws {
        let collection = ImageCollection()
        try Fixtures.writeJPEG(width: 8, height: 8, orientation: 1, named: "a.jpg", in: tempDirectory)
        let c = try Fixtures.writeJPEG(width: 8, height: 8, orientation: 1, named: "c.jpg", in: tempDirectory)

        collection.loadFromFolder(tempDirectory, keeping: c)
        await collection.scanCompletion()

        let scanned = try XCTUnwrap(collection.items.last?.url)
        try XCTSkipIf(scanned == c, "this only tests something while the two spellings differ")
        XCTAssertEqual(collection.selectedIndex, 1)
        XCTAssertEqual(collection.items.map(\.key), collection.items.map { ImageKey(fileURL: $0.url!) },
                       "each item carries the key openImage(url:) would make for it")
        XCTAssertEqual(collection.items[1].key, ImageKey(fileURL: c))
    }

    /// If the image on screen is gone, the rescan falls back to the first row — and the view model
    /// then opens it, since the canvas is showing a file the folder no longer has.
    func testARescanFallsBackToTheFirstImageWhenTheKeptOneIsGone() async throws {
        let collection = ImageCollection()
        try Fixtures.writeJPEG(width: 8, height: 8, orientation: 1, named: "a.jpg", in: tempDirectory)
        let doomed = try Fixtures.writeJPEG(width: 8, height: 8, orientation: 1, named: "b.jpg", in: tempDirectory)
        collection.loadFromFolder(tempDirectory)
        await collection.scanCompletion()
        collection.selectedIndex = 1

        try FileManager.default.removeItem(at: doomed)
        collection.loadFromFolder(tempDirectory, keeping: doomed)
        await collection.scanCompletion()

        XCTAssertEqual(collection.selectedIndex, 0)
        XCTAssertFalse(ImageCollection.isSameFile(collection.selectedItem?.url, doomed))
    }

    func testClearDropsBrowsingStateButKeepsNothingStale() async throws {
        let collection = ImageCollection()
        try Fixtures.writeJPEG(width: 8, height: 8, orientation: 1, named: "a.jpg", in: tempDirectory)
        collection.loadFromFolder(tempDirectory)
        await collection.scanCompletion()
        XCTAssertFalse(collection.items.isEmpty)

        collection.clear()
        XCTAssertTrue(collection.items.isEmpty)
        XCTAssertFalse(collection.isActive)
        XCTAssertNil(collection.sourceFolderURL)
        XCTAssertNil(collection.selectedItem)
    }

    // MARK: - Close Image

    /// Closing the folder forgets it: the next launch, or a new window, must not reopen a folder the
    /// user closed. The bookmark is a real app-wide default, so the test puts back what it found.
    @MainActor
    func testClosingTheCollectionForgetsTheSourceFolder() async throws {
        let key = "imageSourceFolderBookmark"
        let saved = UserDefaults.standard.data(forKey: key)
        defer { UserDefaults.standard.set(saved, forKey: key) }

        let collection = ImageCollection()
        collection.setSourceFolder(tempDirectory)
        XCTAssertNotNil(UserDefaults.standard.data(forKey: key), "precondition: the folder is remembered")

        collection.close()
        XCTAssertNil(UserDefaults.standard.data(forKey: key))
        XCTAssertFalse(collection.isActive)
        XCTAssertNil(collection.sourceFolderURL)
        XCTAssertFalse(ImageCollection().restoreSourceFolder(), "nothing is left to restore")
    }
}
