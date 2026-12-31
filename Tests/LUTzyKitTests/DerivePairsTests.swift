import XCTest
@testable import LUTzyKit

/// How the Derive sheet turns a pile of files into pairs.
final class DerivePairsTests: XCTestCase {

    private func file(_ path: String) -> URL { URL(fileURLWithPath: "/shoot/\(path)") }

    /// Each row as "raw+jpg", with "-" for a missing file.
    private func summary(_ pairs: DerivePairs) -> [String] {
        pairs.rows.map { "\($0.raw?.lastPathComponent ?? "-")+\($0.jpg?.lastPathComponent ?? "-")" }
    }

    func testItStartsWithOneBlankRow() {
        let pairs = DerivePairs()
        XCTAssertEqual(summary(pairs), ["-+-"])
        XCTAssertEqual(pairs.complete, [])
        XCTAssertEqual(pairs.unmatchedCount, 0, "a blank row is not a file without a partner")
    }

    /// In whatever order they arrive, and whatever case the camera wrote the names in.
    func testFilesWithTheSameNameArePaired() {
        var pairs = DerivePairs()
        XCTAssertTrue(pairs.add([file("L1.DNG"), file("L2.jpg"), file("l1.JPG"), file("L2.dng"), file("L3.arw"), file("L3.jpeg")]))
        XCTAssertEqual(summary(pairs), ["L1.DNG+l1.JPG", "L2.dng+L2.jpg", "L3.arw+L3.jpeg"])
        XCTAssertEqual(pairs.complete.count, 3)
        XCTAssertEqual(pairs.complete.first, .init(rawURL: file("L1.DNG"), jpgURL: file("l1.JPG")))
    }

    func testAPartnerAddedLaterCompletesItsRow() {
        var pairs = DerivePairs()
        pairs.add([file("L1.DNG"), file("L2.DNG")])
        XCTAssertEqual(pairs.unmatchedCount, 2)
        pairs.add([file("L2.JPG")])
        XCTAssertEqual(summary(pairs), ["L1.DNG+-", "L2.DNG+L2.JPG"])
        XCTAssertEqual(pairs.unmatchedCount, 1)
        XCTAssertEqual(pairs.complete.count, 1, "a derive leaves the unmatched file out")
    }

    /// **Never by elimination.** Two unrelated frames from one camera have the same shape, so nothing
    /// downstream would notice.
    func testFilesWithDifferentNamesAreNotPairedByGuesswork() {
        var pairs = DerivePairs()
        pairs.add([file("L1.DNG"), file("L2.JPG")])
        XCTAssertEqual(summary(pairs), ["L1.DNG+-", "-+L2.JPG"])
        XCTAssertEqual(pairs.complete, [])
    }

    /// The user can still pair them, by putting one in the other's row.
    func testSettingAFileInARowPairsItWhateverItsName() throws {
        var pairs = DerivePairs()
        pairs.add([file("L1.DNG"), file("L1-edited.JPG"), file("L2.DNG")])
        let row = try XCTUnwrap(pairs.rows.first).id
        XCTAssertTrue(pairs.set(file("L1-edited.JPG"), as: .jpg, in: row))
        XCTAssertEqual(summary(pairs), ["L1.DNG+L1-edited.JPG", "L2.DNG+-"],
                       "it moves from the row it had, which is then gone")
    }

    func testSettingAFileOfTheWrongKindIsRefused() throws {
        var pairs = DerivePairs()
        let row = try XCTUnwrap(pairs.rows.first).id
        XCTAssertFalse(pairs.set(file("L1.JPG"), as: .raw, in: row))
        XCTAssertEqual(summary(pairs), ["-+-"])
    }

    func testAFileAlreadyListedOrOfNoUseIsSkipped() {
        var pairs = DerivePairs()
        pairs.add([file("L1.DNG"), file("L1.JPG")])
        XCTAssertFalse(pairs.add([file("L1.DNG"), file("L1.JPG"), file("notes.txt"), file("L1.png")]))
        XCTAssertEqual(summary(pairs), ["L1.DNG+L1.JPG"], "a pair added twice would count twice in the fit")
    }

    /// Cameras reuse numbers: two folders on one card can both hold an L1.
    func testAPartnerInTheSameFolderWins() {
        var pairs = DerivePairs()
        pairs.add([file("100/L1.DNG"), file("101/L1.DNG"), file("101/L1.JPG"), file("100/L1.JPG")])
        XCTAssertEqual(pairs.complete, [
            .init(rawURL: file("100/L1.DNG"), jpgURL: file("100/L1.JPG")),
            .init(rawURL: file("101/L1.DNG"), jpgURL: file("101/L1.JPG")),
        ])
    }

    /// Some people sort RAWs and JPGs into folders of their own.
    func testAPartnerInAnotherFolderIsStillFound() {
        var pairs = DerivePairs()
        pairs.add([file("RAW/L1.DNG"), file("JPG/L1.JPG")])
        XCTAssertEqual(pairs.complete.count, 1)
    }

    func testRemovingTheLastRowLeavesABlankOne() throws {
        var pairs = DerivePairs()
        pairs.add([file("L1.DNG"), file("L1.JPG")])
        XCTAssertEqual(pairs.urls, [file("L1.DNG"), file("L1.JPG")])
        pairs.remove(try XCTUnwrap(pairs.rows.first).id)
        XCTAssertEqual(summary(pairs), ["-+-"])
        XCTAssertEqual(pairs.urls, [])
    }
}
