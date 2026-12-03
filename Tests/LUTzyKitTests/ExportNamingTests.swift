import XCTest
@testable import LUTzyKit

/// Batch export writes every image into one folder, so two source files with
/// the same basename in different subfolders collide. `writeUniqueExport` is what
/// keeps the second one from silently overwriting the first — and, since B26, what keeps a file
/// that appears in the folder *while* an image is encoding from being overwritten too.
final class ExportNamingTests: TempDirectoryTestCase {

    private func write(_ base: String, _ ext: String, _ text: String = "new",
                       renamer: ((String, String) -> Int32)? = nil) throws -> URL {
        if let renamer {
            return try writeUniqueExport(Data(text.utf8), in: tempDirectory, base: base, ext: ext,
                                         renameExclusively: renamer)
        }
        return try writeUniqueExport(Data(text.utf8), in: tempDirectory, base: base, ext: ext)
    }

    private func contents(_ name: String) throws -> String {
        String(decoding: try Data(contentsOf: tempDirectory.appendingPathComponent(name)), as: UTF8.self)
    }

    /// Everything in the folder, hidden files included: a staging file left behind would show here.
    private func folderListing() throws -> [String] {
        try FileManager.default.contentsOfDirectory(atPath: tempDirectory.path).sorted()
    }

    func testReturnsPlainNameWhenNothingCollides() throws {
        let url = try write("photo", "jpg")
        XCTAssertEqual(url.lastPathComponent, "photo.jpg")
        XCTAssertEqual(try contents("photo.jpg"), "new")
        XCTAssertEqual(try folderListing(), ["photo.jpg"], "the staging file must be gone")
    }

    func testAppendsCounterOnCollision() throws {
        try Data("old".utf8).write(to: tempDirectory.appendingPathComponent("photo.jpg"))
        XCTAssertEqual(try write("photo", "jpg").lastPathComponent, "photo 2.jpg")
        XCTAssertEqual(try write("photo", "jpg").lastPathComponent, "photo 3.jpg")
        XCTAssertEqual(try contents("photo.jpg"), "old", "the existing file must be untouched")
    }

    func testCollisionsAreScopedToTheExtension() throws {
        try Data().write(to: tempDirectory.appendingPathComponent("photo.jpg"))
        XCTAssertEqual(
            try write("photo", "png").lastPathComponent,
            "photo.png",
            "a .jpg on disk should not push the .png export to a counter"
        )
    }

    func testHandlesNamesWithSpacesAndDots() throws {
        XCTAssertEqual(try write("my photo v1.2", "tif").lastPathComponent, "my photo v1.2.tif")
    }

    /// The names batch export actually generates: source name + LUT suffix.
    func testMatchesTheBatchExportNamingScheme() throws {
        let base = "R0010966" + "_" + "Ricoh_GR2_Posi"
        let first = try write(base, "jpg")
        XCTAssertEqual(first.lastPathComponent, "R0010966_Ricoh_GR2_Posi.jpg")
        let second = try write(base, "jpg")
        XCTAssertEqual(second.lastPathComponent, "R0010966_Ricoh_GR2_Posi 2.jpg")
        XCTAssertNotEqual(first, second, "two same-named sources must not overwrite each other")
    }

    /// The race itself, at the instant of the rename: the name was free when checked and is taken
    /// by the time the file lands. The claim must refuse it and move on, never replace it.
    func testANameTakenBetweenTheCheckAndTheRenameIsNotReplaced() throws {
        let taken = tempDirectory.appendingPathComponent("photo.jpg")
        let url = try write("photo", "jpg", renamer: { from, to in
            if to == taken.path, !FileManager.default.fileExists(atPath: to) {
                try? Data("theirs".utf8).write(to: taken)  // someone else lands first
            }
            return renameWithoutReplacing(from, to)
        })
        XCTAssertEqual(url.lastPathComponent, "photo 2.jpg")
        XCTAssertEqual(try contents("photo.jpg"), "theirs")
        XCTAssertEqual(try contents("photo 2.jpg"), "new")
    }

    /// A volume without exclusive rename takes the fallback: claim the name with `O_EXCL`, then
    /// rename over the claim. Same names, same refusal to overwrite, nothing left behind.
    ///
    /// Here the name is taken at the last instant, after the existence check, so only the `O_EXCL`
    /// claim stands between the export and the other file.
    func testAVolumeWithoutExclusiveRenameStillNeverOverwrites() throws {
        let taken = tempDirectory.appendingPathComponent("photo.jpg")
        let unsupported: (String, String) -> Int32 = { _, to in
            if to == taken.path, !FileManager.default.fileExists(atPath: to) {
                try? Data("theirs".utf8).write(to: taken)
            }
            return ENOTSUP
        }
        XCTAssertEqual(try write("photo", "jpg", renamer: unsupported).lastPathComponent, "photo 2.jpg")
        XCTAssertEqual(try contents("photo.jpg"), "theirs")
        XCTAssertEqual(try contents("photo 2.jpg"), "new")
        XCTAssertEqual(try folderListing(), ["photo 2.jpg", "photo.jpg"], "nothing staged is left behind")
    }

    /// A rename that fails for any other reason fails the export and leaves the folder as it was.
    func testAFailedWriteLeavesNoStagingFile() throws {
        XCTAssertThrowsError(try write("photo", "jpg", renamer: { _, _ in EACCES }))
        XCTAssertEqual(try folderListing(), [])
    }

    // MARK: - Export format mapping

    func testExportFormatExtensionsAndTypesAgree() {
        XCTAssertEqual(ExportFormat.jpeg.fileExtension, "jpg")
        XCTAssertEqual(ExportFormat.tiff.fileExtension, "tif")
        XCTAssertEqual(ExportFormat.png.fileExtension, "png")

        for format in ExportFormat.allCases {
            XCTAssertTrue(
                format.utType.preferredFilenameExtension == format.fileExtension
                    || format.utType.tags[.filenameExtension]?.contains(format.fileExtension) == true,
                "\(format.rawValue): extension \(format.fileExtension) should belong to \(format.utType.identifier)"
            )
        }
    }

    /// The promotion contract, pinned in Step 7 when `ExportFormat` moved out of `ImageProcessor`.
    ///
    /// `docs/PHASE2_SPEC.md` §7 flagged this move as a risk because everything it depends on fails
    /// *quietly*: a `Picker` whose rows share an `id` still compiles and still draws, it just stops
    /// tracking the selection, and a changed raw value only shows up as a wrong label. Nothing else
    /// in the suite would notice either.
    func testTheToolbarPickerContractSurvivedThePromotion() {
        // The order and labels the toolbar segmented control shows.
        XCTAssertEqual(ExportFormat.allCases.map(\.rawValue), ["TIFF", "JPEG", "PNG"])

        // What the Picker keys its rows by. Duplicates break selection silently.
        let ids = ExportFormat.allCases.map(\.id)
        XCTAssertEqual(Set(ids).count, ExportFormat.allCases.count, "Picker row ids must be unique")
        XCTAssertEqual(ids, ExportFormat.allCases.map(\.rawValue),
                       "the id is the raw value — changing that changes what a saved selection means")

        // What NSSavePanel filters on.
        XCTAssertEqual(ExportFormat.jpeg.utType, .jpeg)
        XCTAssertEqual(ExportFormat.tiff.utType, .tiff)
        XCTAssertEqual(ExportFormat.png.utType, .png)
    }
}
