import XCTest
import CoreImage
@testable import LUTzyKit

/// File-backed LUTs no longer keep their tables (`CubeLUT.Storage`). Pinned here: that they really
/// don't, that the table read later is the right one, and what happens when the file has changed
/// under a LUT since the scan — the behaviour that trade bought.
@MainActor
final class LUTTableStorageTests: TempDirectoryTestCase {

    private func identityTable(size: Int) -> [Float] {
        let n = Float(size - 1)
        var table: [Float] = []
        for b in 0..<size { for g in 0..<size { for r in 0..<size {
            table += [Float(r) / n, Float(g) / n, Float(b) / n, 1]
        } } }
        return table
    }

    // MARK: - What is kept

    func testAFileBackedLUTDoesNotKeepItsTable() throws {
        let url = try Fixtures.writeCube(Fixtures.identityCubeText(size: 4), named: "id.cube", in: tempDirectory)
        let lut = try CubeLUT(url: url)
        XCTAssertFalse(lut.isTableResident, "a LUT read from a file must not hold its table")
        XCTAssertEqual(lut.swatches.count, CubeLUT.referencePatches.count, "the sidebar's swatches are kept")
    }

    /// A LUT built in memory has no file to go back to, so it has to keep its table.
    func testAnInMemoryLUTKeepsItsTable() {
        XCTAssertTrue(TestImages.warmLUT().isTableResident)
    }

    /// The point of the change: after a scan, the library holds no tables at all.
    func testALibraryScanKeepsNoTables() async throws {
        for i in 0..<5 {
            try Fixtures.writeCube(Fixtures.identityCubeText(size: 8), named: "look\(i).cube", in: tempDirectory)
        }
        let library = LUTLibrary()
        library.scan(tempDirectory)
        let deadline = Date().addingTimeInterval(5)
        while library.isScanning {
            if Date() > deadline { return XCTFail("scan did not finish") }
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertEqual(library.allLUTs.count, 5)
        XCTAssertTrue(library.allLUTs.allSatisfy { !$0.isTableResident })
    }

    // MARK: - What is read later

    /// The table read on demand is the file's, normalized exactly as at scan time.
    func testTheTableReadOnDemandIsTheFilesTable() throws {
        let url = try Fixtures.writeCube(Fixtures.identityCubeText(size: 4), named: "id.cube", in: tempDirectory)
        let lut = try CubeLUT(url: url)
        let table = lut.tableFloats
        XCTAssertEqual(table.count, 4 * 4 * 4 * 4)
        let expected = identityTable(size: 4)
        for (index, (actual, wanted)) in zip(table, expected).enumerated() {
            XCTAssertEqual(actual, wanted, accuracy: 1e-6, "entry \(index)")
        }
        XCTAssertNotNil(lut.makeFilter(), "a readable file builds a filter")
    }

    /// Edited in place, same size: the new contents are what render — the file is the truth. The
    /// swatches are a scan-time fingerprint and update on the next rescan.
    func testAFileEditedInPlaceIsReadWithItsNewContents() throws {
        let url = try Fixtures.writeCube(Fixtures.identityCubeText(size: 4), named: "look.cube", in: tempDirectory)
        let lut = try CubeLUT(url: url)
        let scannedSwatches = lut.swatches

        try CubeLUT.write(cube: TestImages.toBlackCube(size: 4), size: 4, title: "look", to: url)

        let table = lut.tableFloats
        XCTAssertEqual(table.count, 4 * 4 * 4 * 4)
        XCTAssertTrue(stride(from: 0, to: table.count, by: 4).allSatisfy {
            table[$0] == 0 && table[$0 + 1] == 0 && table[$0 + 2] == 0
        }, "the edited file's contents are read")
        XCTAssertEqual(lut.swatches, scannedSwatches, "swatches are fixed at scan time")
    }

    /// Deleted since the scan: no table, no filter — and the render comes out ungraded rather than
    /// failing, exactly as for any LUT that cannot be resolved.
    func testADeletedFileRendersUngraded() async throws {
        let cubeURL = tempDirectory.appendingPathComponent("gone.cube")
        try CubeLUT.write(cube: TestImages.toBlackCube(size: 4), size: 4, title: "gone", to: cubeURL)
        let lut = try CubeLUT(url: cubeURL)
        try FileManager.default.removeItem(at: cubeURL)

        XCTAssertNil(lut.makeFilter())
        XCTAssertEqual(lut.tableFloats, [])

        let imageURL = try Fixtures.writeGradientPNG(width: 32, height: 24, named: "shot.png", in: tempDirectory)
        let source = ImageSource(url: imageURL, nativeExtent: CGSize(width: 32, height: 24))
        let engine = RenderEngine()
        let gradedImage = await engine.makeCGImage(
            source: source, document: EditDocument(lut: LUTSettings(lutID: lut.lutID, intensity: 1)),
            lut: lut, scale: .full, space: .current
        )
        let plainImage = await engine.makeCGImage(
            source: source, document: EditDocument(), lut: nil, scale: .full, space: .current
        )
        assertPixelsEqual(try Pixels.bytes(of: try XCTUnwrap(gradedImage)),
                          try Pixels.bytes(of: try XCTUnwrap(plainImage)),
                          "a LUT whose file is gone renders as no LUT")
    }

    /// Reshaped since the scan: a cube of a different size under the same identity is not this LUT
    /// any more, so it is refused rather than handed to Core Image with the wrong dimension.
    func testAFileReshapedSinceTheScanIsRefused() throws {
        let url = try Fixtures.writeCube(Fixtures.identityCubeText(size: 2), named: "look.cube", in: tempDirectory)
        let lut = try CubeLUT(url: url)
        try Fixtures.writeCube(Fixtures.identityCubeText(size: 3), named: "look.cube", in: tempDirectory)

        XCTAssertNil(lut.makeFilter())
        XCTAssertEqual(lut.tableFloats, [])
    }
}
