import XCTest
import simd
import CoreGraphics
@testable import LUTzyKit

/// Covers the parts of the derive pipeline that can be tested without a RAW
/// fixture: the sampling and cube assembly (which decide what every color, sampled
/// or not, maps to) and the working-resolution cap.
final class RecipeExtractorTests: XCTestCase {

    // MARK: - buildCube

    /// A cell that received samples must come out as its own color plus their mean change,
    /// untouched by the neighbor fill.
    func testFilledCellsAveraging() {
        let size = 3
        let count = size * size * size
        var changeSums = [SIMD3<Float>](repeating: .zero, count: count)
        var counts = [Int32](repeating: 0, count: count)

        let index = 1 + 1 * size + 1 * size * size   // the middle cell: (0.5, 0.5, 0.5)
        changeSums[index] = SIMD3(0.3, -0.6, 0.9)    // three samples summing here
        counts[index] = 3

        let cube = RecipeExtractor.buildCube(changeSums: changeSums, counts: counts, size: size, iterations: 0)

        XCTAssertEqual(cube[index].x, 0.6, accuracy: 0.0001)
        XCTAssertEqual(cube[index].y, 0.3, accuracy: 0.0001)
        XCTAssertEqual(cube[index].z, 0.8, accuracy: 0.0001)
    }

    /// With the fill off, every unsampled cell falls back to identity — the
    /// color it started as — so an unseen color passes through unchanged rather
    /// than snapping to black.
    func testUnfilledCellsAnchorToIdentity() {
        let size = 4
        let count = size * size * size
        let cube = RecipeExtractor.buildCube(
            changeSums: [SIMD3<Float>](repeating: .zero, count: count),
            counts: [Int32](repeating: 0, count: count),
            size: size,
            iterations: 0
        )
        assertCube(cube, size: size, equals: { $0 })
    }

    /// One filled cell should bleed into its 26 immediate neighbors in a single
    /// pass — and no further.
    func testSmoothingPullsFromNeighborsOnePassAtATime() {
        let size = 5
        let count = size * size * size
        var changeSums = [SIMD3<Float>](repeating: .zero, count: count)
        var counts = [Int32](repeating: 0, count: count)

        let center = 2 + 2 * size + 2 * size * size
        changeSums[center] = SIMD3(repeating: -0.25)
        counts[center] = 1

        let onePass = RecipeExtractor.buildCube(changeSums: changeSums, counts: counts, size: size, iterations: 1)

        // A face neighbor of the center is inside the Moore neighborhood.
        let adjacent = 3 + 2 * size + 2 * size * size
        XCTAssertEqual(onePass[adjacent].x, 0.75 - 0.25, accuracy: 0.0001,
                       "a direct neighbor should take the filled cell's change")

        // Two cells away is not, so after one pass it should still be identity.
        let distant = 4 + 2 * size + 2 * size * size
        XCTAssertEqual(onePass[distant].x, 1, accuracy: 0.0001,
                       "the fill should not reach two cells in a single pass")

        // A second pass reaches it.
        let twoPasses = RecipeExtractor.buildCube(changeSums: changeSums, counts: counts, size: size, iterations: 2)
        XCTAssertEqual(twoPasses[distant].x, 1 - 0.25, accuracy: 0.0001,
                       "the second pass should carry the change one cell further")
    }

    /// The fill must read from the previous pass, not from cells filled
    /// earlier in the same pass — otherwise the result depends on iteration
    /// order and values race across the cube in one sweep.
    func testSmoothingIsNotOrderDependent() {
        let size = 5
        let count = size * size * size
        var changeSums = [SIMD3<Float>](repeating: .zero, count: count)
        var counts = [Int32](repeating: 0, count: count)

        // Seed the lowest corner; if a pass read its own writes, the change would
        // sweep the whole cube in one iteration because r/g/b ascend in order.
        changeSums[0] = SIMD3(repeating: 0.25)
        counts[0] = 1

        let onePass = RecipeExtractor.buildCube(changeSums: changeSums, counts: counts, size: size, iterations: 1)

        let twoAway = 2   // (r=2, g=0, b=0)
        XCTAssertEqual(onePass[twoAway].x, 0.5, accuracy: 0.0001,
                       "one pass must not propagate through cells filled during the same pass")
    }

    /// **The fill carries the look, not a color.** Every cell a lone sample's change reaches keeps
    /// its own color and moves by that change. The fill used to hand over the sample's *output*
    /// color, so all of these cells came out identical and a gradient through them went flat.
    func testFilledCellsKeepTheirOwnColorAndTakeTheChange() {
        let size = 5
        let count = size * size * size
        var changeSums = [SIMD3<Float>](repeating: .zero, count: count)
        var counts = [Int32](repeating: 0, count: count)

        let change = SIMD3<Float>(0.1, 0, -0.1)
        let center = 2 + 2 * size + 2 * size * size
        changeSums[center] = change * 4
        counts[center] = 4

        let cube = RecipeExtractor.buildCube(changeSums: changeSums, counts: counts, size: size, iterations: 2)
        assertCube(cube, size: size, equals: {
            ($0 + change).clamped(lowerBound: .zero, upperBound: .one)
        })
    }

    /// A change measured in the midtones can carry a cell at the edge of the cube past it. The JPG
    /// has no color outside 0…1, so neither may the cube.
    func testFilledCellsStayInRange() {
        let size = 5
        let count = size * size * size
        for change in [Float(0.4), -0.4] {
            var changeSums = [SIMD3<Float>](repeating: .zero, count: count)
            var counts = [Int32](repeating: 0, count: count)
            let center = 2 + 2 * size + 2 * size * size
            changeSums[center] = SIMD3(repeating: change)
            counts[center] = 1

            let cube = RecipeExtractor.buildCube(changeSums: changeSums, counts: counts, size: size, iterations: 2)
            let outside = cube.first { $0.min() < 0 || $0.max() > 1 }
            XCTAssertNil(outside, "a change of \(change) carried a cell outside 0…1")
        }
    }

    func testBuiltCubeIsAlwaysFullyPopulatedAndFinite() {
        let size = 6
        let count = size * size * size
        var changeSums = [SIMD3<Float>](repeating: .zero, count: count)
        var counts = [Int32](repeating: 0, count: count)

        // Sparse, realistic-ish coverage: a handful of scattered cells.
        for i in stride(from: 0, to: count, by: 37) {
            changeSums[i] = SIMD3(0.1, -0.1, 0.05)
            counts[i] = 1
        }

        let cube = RecipeExtractor.buildCube(changeSums: changeSums, counts: counts, size: size, iterations: 8)
        XCTAssertEqual(cube.count, count)
        for (i, v) in cube.enumerated() {
            XCTAssertTrue(v.x.isFinite && v.y.isFinite && v.z.isFinite, "cell \(i) is not finite: \(v)")
        }
    }

    // MARK: - Sampling into the cube

    /// **A pair with no look in it must derive the LUT that does nothing.** Samples land anywhere in
    /// a cell, so storing their mean *output* put a color from beside the lattice point on it, and
    /// even two identical images fit a cube that shifted colors.
    func testAPairWithNoLookFitsTheIdentityCube() {
        for size in RecipeExtractor.Options.cubeSizeChoices {
            assertCube(fitCube(size: size, iterations: 2, look: { $0 }), size: size, equals: { $0 })
        }
    }

    /// A look that lifts every color by the same amount is recovered in the cells the ramp sampled
    /// and in the ones it did not.
    func testAUniformLiftIsRecoveredInSampledAndFilledCells() {
        let lift: UInt8 = 25
        let expected = SIMD3<Float>(repeating: Float(lift) / 255)
        // Enough passes to reach every cell.
        assertCube(fitCube(size: 17, iterations: 17, look: { $0 + lift }), size: 17, equals: {
            simd_min($0 + expected, .one)
        })
    }

    /// Pooling adds up every total, in the report's as well as the cube's: one left out would skew
    /// only derives from several pairs, and only slightly.
    func testAddingStatsSumsEveryTotal() {
        func stats(_ n: Int) -> RecipeExtractor.SampleStats {
            var s = RecipeExtractor.SampleStats(cubeSize: 2)
            let f = Float(n), d = Double(n)
            s.changeSums[3] = SIMD3(f, 2 * f, 3 * f)
            s.counts[3] = Int32(4 * n)
            s.sampleCount = 5 * n
            (s.jpgChromaSum, s.rawChromaSum, s.jpgHFEnergy, s.rawHFEnergy) = (6 * d, 7 * d, 8 * d, 9 * d)
            (s.toneSumIn[1], s.toneSumR[1], s.toneSumG[1], s.toneSumB[1]) = (10 * f, 11 * f, 12 * f, 13 * f)
            s.toneCounts[1] = 14 * n
            return s
        }
        var sum = stats(1)
        sum.add(stats(2))
        // Every field, by name, so one added later has to be summed too.
        for (actual, expected) in zip(Mirror(reflecting: sum).children, Mirror(reflecting: stats(3)).children) {
            XCTAssertEqual("\(actual.value)", "\(expected.value)", actual.label ?? "")
        }
    }

    // MARK: - The report

    /// The report speaks for every pair, so it shows only the camera settings they all share.
    func testCameraInfoKeepsOnlyWhatThePairsAgreeOn() {
        func info(model: String, contrast: String?) -> RecipeReport.CameraInfo {
            .init(make: "LEICA", model: model, software: "1.0", exifContrast: contrast,
                  exifSaturation: "Normal", exifSharpness: nil, exifWhiteBalance: "Auto",
                  exifCustomRendered: nil)
        }
        let a = info(model: "Q3", contrast: "Hard")
        XCTAssertEqual(a.shared(with: a), a)
        XCTAssertEqual(a.shared(with: info(model: "Q3", contrast: "Soft")), info(model: "Q3", contrast: nil))
        XCTAssertEqual(a.shared(with: info(model: "Q3", contrast: nil)), info(model: "Q3", contrast: nil))
        XCTAssertEqual(a.shared(with: info(model: "SL3", contrast: "Hard")), info(model: "", contrast: "Hard"))
    }

    /// Fit a cube to a synthetic pair: a gray-to-color ramp that stops at 200, so a look can lift it
    /// without clipping, and the same ramp put through `look`.
    private func fitCube(size: Int, iterations: Int, look: (UInt8) -> UInt8) -> [SIMD3<Float>] {
        let width = 201, height = 64
        var neutral = [UInt8]()
        for y in 0..<height {
            for x in 0..<width {
                neutral += [UInt8(x), UInt8(x * (height - 1 - y) / (height - 1)), UInt8(x / 2), 255]
            }
        }
        let graded = neutral.enumerated().map { $0.offset % 4 == 3 ? $0.element : look($0.element) }
        func buffer(_ bytes: [UInt8]) -> ByteBuffer {
            ByteBuffer(bytes: bytes, width: width, height: height, bytesPerRow: width * 4)
        }

        var options = RecipeExtractor.Options()
        options.cubeSize = size
        options.randomDrawCount = 40_000
        let stats = RecipeExtractor.runSampleLoop(
            rawBuf: buffer(neutral), jpgBuf: buffer(graded),
            blurBuf: buffer(graded),   // equal to the JPG: no edges, so every draw is kept
            alignment: (dx: 0, dy: 0), options: options, isCancelled: nil
        )
        XCTAssertEqual(stats.sampleCount, options.randomDrawCount)
        return RecipeExtractor.buildCube(
            changeSums: stats.changeSums, counts: stats.counts, size: size, iterations: iterations
        )
    }

    /// Every lattice point's color, put through `transform`, must be what the cube holds there.
    /// Reports the worst cell once rather than failing up to 65³ times.
    private func assertCube(
        _ cube: [SIMD3<Float>], size: Int, equals transform: (SIMD3<Float>) -> SIMD3<Float>,
        file: StaticString = #filePath, line: UInt = #line
    ) {
        guard cube.count == size * size * size else {
            return XCTFail("expected \(size)³ cells, got \(cube.count)", file: file, line: line)
        }
        var worst: (error: Float, message: String) = (0, "")
        for b in 0..<size {
            for g in 0..<size {
                for r in 0..<size {
                    let expected = transform(SIMD3(Float(r), Float(g), Float(b)) / Float(size - 1))
                    let actual = cube[r + g * size + b * size * size]
                    let error = simd_abs(actual - expected).max()
                    if !(error <= worst.error) {
                        worst = (error, "cell (\(r), \(g), \(b)) is \(actual), expected \(expected)")
                    }
                }
            }
        }
        XCTAssertLessThan(worst.error, 0.0001, "\(size)³: \(worst.message)", file: file, line: line)
    }

    // MARK: - Working resolution

    func testWorkingSizeCapsLongEdgeAndKeepsAspect() {
        let capped = RecipeExtractor.workingSize(
            for: CGSize(width: 9000, height: 6000), longEdge: 3000
        )
        XCTAssertEqual(capped.width, 3000)
        XCTAssertEqual(capped.height, 2000)
    }

    func testWorkingSizeCapsPortraitOnItsLongEdge() {
        let capped = RecipeExtractor.workingSize(
            for: CGSize(width: 6000, height: 9000), longEdge: 3000
        )
        XCTAssertEqual(capped.height, 3000)
        XCTAssertEqual(capped.width, 2000)
    }

    func testWorkingSizeLeavesSmallImagesAlone() {
        let size = CGSize(width: 1200, height: 800)
        XCTAssertEqual(RecipeExtractor.workingSize(for: size, longEdge: 3000), size,
                       "an image already under the cap should not be upscaled")
    }

    func testWorkingSizeZeroMeansNative() {
        let size = CGSize(width: 9000, height: 6000)
        XCTAssertEqual(RecipeExtractor.workingSize(for: size, longEdge: 0), size)
        XCTAssertEqual(RecipeExtractor.workingSize(for: size, longEdge: -1), size)
    }

    // MARK: - Errors

    func testGeometryMismatchErrorNamesTheFilesAndBothSizes() throws {
        let error = RecipeExtractor.ExtractorError.geometryMismatch(
            .init(rawURL: URL(fileURLWithPath: "/a/L1.DNG"), jpgURL: URL(fileURLWithPath: "/a/L1.JPG")),
            raw: CGSize(width: 4928, height: 3288),
            jpg: CGSize(width: 533, height: 800)
        )
        let message = try XCTUnwrap(error.errorDescription)
        XCTAssertTrue(message.contains("L1.DNG and L1.JPG"), "should say which pair: \(message)")
        XCTAssertTrue(message.contains("4928×3288"), "should name the RAW size: \(message)")
        XCTAssertTrue(message.contains("533×800"), "should name the JPG size: \(message)")
    }
}
