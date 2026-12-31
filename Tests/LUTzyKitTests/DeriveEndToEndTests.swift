import XCTest
import CoreImage
import simd
@testable import LUTzyKit

/// The whole of `RecipeExtractor.derive`, file to cube, on generated pairs.
///
/// `DeriveInvarianceTests` asks whether derive works on a real camera's files, and skips where there
/// are none. These run everywhere: `Fixtures.writeDNG` makes a RAW that `CIRAWFilter` develops, and
/// the JPG is that develop put through a known look — so the right answer is known exactly.
final class DeriveEndToEndTests: TempDirectoryTestCase {

    /// The look every pair here carries: a warm lift that depends on the color it is applied to.
    private static func look(_ c: SIMD3<Float>) -> SIMD3<Float> {
        let warm = SIMD3(c.x + 0.28 * c.x * (1 - c.x), c.y + 0.04 * c.x, c.z - 0.20 * c.z * (1 - c.z) + 0.03)
        return warm.clamped(lowerBound: .zero, upperBound: .one)
    }

    /// A range of linear colors.
    private struct Box {
        let low: SIMD3<Double>
        let high: SIMD3<Double>
    }

    /// SplitMix64: seeded, so every run draws the same patches.
    private struct SplitMix {
        var state: UInt64
        mutating func unit() -> Double {
            state &+= 0x9E37_79B9_7F4A_7C15
            var z = state
            z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
            z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
            return Double((z ^ (z >> 31)) >> 11) / Double(1 << 53)
        }
    }

    private static let width = 240, height = 160, patch = 16

    /// Write one pair: a chart of flat patches, taking turns through `colors`. Patches rather than a
    /// ramp because alignment needs edges to lock on to and sampling needs flats between them.
    private func writePair(
        _ name: String, seed: UInt64, in colors: [Box],
        jpgWidth: Int = DeriveEndToEndTests.width
    ) throws -> RecipeExtractor.Pair {
        var random = SplitMix(state: seed)
        let count = (Self.width / Self.patch) * (Self.height / Self.patch)
        let patches = (0..<count).map { index in
            let box = colors[index % colors.count]
            return box.low + SIMD3(random.unit(), random.unit(), random.unit()) * (box.high - box.low)
        }
        let raw = try Fixtures.writeDNG(
            width: Self.width, height: Self.height, named: "\(name).dng", in: tempDirectory
        ) { x, y in patches[(y / Self.patch) * (Self.width / Self.patch) + x / Self.patch] }

        let neutral = try XCTUnwrap(ImageDecoder.developRAWNeutral(at: raw))
        let graded = Self.graded(try Pixels.bytes(of: neutral, space: .sRGB))
        let image = CIImage(
            bitmapData: Data(graded), bytesPerRow: Self.width * 4,
            size: CGSize(width: Self.width, height: Self.height), format: .RGBA8,
            colorSpace: WorkingSpace.sRGB.cgColorSpace
        ).cropped(to: CGRect(x: 0, y: 0, width: jpgWidth, height: Self.height))
        let jpg = tempDirectory.appendingPathComponent("\(name).jpg")
        try Pixels.context.writeJPEGRepresentation(
            of: image, to: jpg, colorSpace: WorkingSpace.sRGB.cgColorSpace,
            options: [CIImageRepresentationOption(rawValue: kCGImageDestinationLossyCompressionQuality as String): 1.0]
        )
        return .init(rawURL: raw, jpgURL: jpg)
    }

    private static func graded(_ bytes: [UInt8]) -> [UInt8] {
        var out = bytes
        for i in stride(from: 0, to: bytes.count, by: 4) {
            let c = look(SIMD3(Float(bytes[i]), Float(bytes[i + 1]), Float(bytes[i + 2])) / 255) * 255
            for channel in 0..<3 { out[i + channel] = UInt8(c[channel].rounded()) }
        }
        return out
    }

    private static var options: RecipeExtractor.Options {
        var options = RecipeExtractor.Options()
        options.randomDrawCount = 30_000   // the default 2M is for a 6 MP frame
        options.cubeSize = 17              // the fill takes a second at 33 in a debug build
        return options
    }

    /// Mean absolute error, in 8-bit steps, between `pair`'s RAW graded with the cube and the look.
    private func error(of result: RecipeExtractor.Result, on pair: RecipeExtractor.Pair) throws -> Double {
        let lut = DeriveCoordinator.makeDerivedLUT(cube: result.cube, size: result.size, name: "test")
        let neutral = try XCTUnwrap(ImageDecoder.developRAWNeutral(at: pair.rawURL))
        let actual = try Pixels.bytes(of: try XCTUnwrap(lut.apply(to: neutral, space: .sRGB)), space: .sRGB)
        let expected = Self.graded(try Pixels.bytes(of: neutral, space: .sRGB))
        return zip(actual, expected).reduce(0.0) { $0 + abs(Double($1.0) - Double($1.1)) } * 4 / 3 / Double(actual.count)
    }

    private static let reds = Box(low: SIMD3(0.10, 0.01, 0.01), high: SIMD3(0.45, 0.06, 0.06))
    private static let greens = Box(low: SIMD3(0.01, 0.10, 0.01), high: SIMD3(0.06, 0.45, 0.06))
    private static let blues = Box(low: SIMD3(0.01, 0.01, 0.10), high: SIMD3(0.06, 0.06, 0.45))
    private static let everything = Box(low: SIMD3(repeating: 0.01), high: SIMD3(repeating: 0.45))

    // MARK: - Tests

    func testOnePairRecoversItsOwnLook() throws {
        let pair = try writePair("own", seed: 1, in: [Self.everything])
        let result = try RecipeExtractor.derive(pairs: [pair], options: Self.options)
        XCTAssertLessThan(try error(of: result, on: pair), 1.5)
        XCTAssertEqual(result.report.pairCount, 1)
        XCTAssertEqual(result.report.alignmentShift.dx, 0)
        XCTAssertEqual(result.report.alignmentShift.dy, 0)
    }

    /// **What several pairs are for.** Three frames that between them hold the colors a fourth needs
    /// must grade it better than any one of them does.
    func testSeveralPairsGradeAnUnseenPhotoBetterThanAnyOneOfThem() throws {
        let pairs = [
            try writePair("reds", seed: 2, in: [Self.reds]),
            try writePair("greens", seed: 3, in: [Self.greens]),
            try writePair("blues", seed: 4, in: [Self.blues]),
        ]
        let unseen = try writePair("unseen", seed: 5, in: [Self.reds, Self.greens, Self.blues])

        let singles = try pairs.map { try RecipeExtractor.derive(pairs: [$0], options: Self.options) }
        let together = try RecipeExtractor.derive(pairs: pairs, options: Self.options)

        let bestSingle = try XCTUnwrap(try singles.map { try error(of: $0, on: unseen) }.min())
        let combined = try error(of: together, on: unseen)
        // Measured at 33³: 0.51 together, against 3.4, 3.8 and 4.5 alone.
        XCTAssertLessThan(combined, bestSingle / 3, "together \(combined), best alone \(bestSingle)")

        for pair in pairs {
            XCTAssertLessThan(try error(of: together, on: pair), 1.5, "each pair's own colors stay right")
        }
        XCTAssertEqual(together.report.pairCount, 3)
        // The draws are random, so the same frame yields a slightly different count each time.
        let alone = Double(singles.map(\.report.sampleCount).reduce(0, +))
        XCTAssertEqual(Double(together.report.sampleCount), alone, accuracy: alone * 0.03,
                       "every pair's samples count")
        XCTAssertGreaterThan(together.report.cubeCoveragePercent,
                             try XCTUnwrap(singles.map(\.report.cubeCoveragePercent).max()))
    }

    /// A mismatch is reported before the time any pair takes to measure, and says which files.
    func testAMismatchedPairIsNamedBeforeAnyIsMeasured() throws {
        let good = try writePair("good", seed: 6, in: [Self.everything])
        let bad = try writePair("cropped", seed: 7, in: [Self.everything], jpgWidth: 160)
        var stages: [String] = []
        XCTAssertThrowsError(
            try RecipeExtractor.derive(pairs: [good, bad], options: Self.options, progress: { stages.append($1) })
        ) { error in
            XCTAssertTrue(error.localizedDescription.contains("cropped.dng and cropped.jpg"),
                          error.localizedDescription)
        }
        XCTAssertEqual(stages, [], "no pair should have been measured")
    }

    func testProgressNamesThePairAndNeverGoesBack() throws {
        let pairs = [
            try writePair("p1", seed: 8, in: [Self.everything]),
            try writePair("p2", seed: 9, in: [Self.everything]),
        ]
        var seen: [(fraction: Double, stage: String)] = []
        _ = try RecipeExtractor.derive(pairs: pairs, options: Self.options, progress: { seen.append(($0, $1)) })
        XCTAssertEqual(seen.map(\.fraction), seen.map(\.fraction).sorted())
        XCTAssertEqual(seen.last?.fraction, 1)
        XCTAssertTrue(seen.contains { $0.stage == "Pair 1 of 2: Sampling…" })
        XCTAssertTrue(seen.contains { $0.stage == "Pair 2 of 2: Sampling…" })

        seen = []
        _ = try RecipeExtractor.derive(pairs: [pairs[0]], options: Self.options, progress: { seen.append(($0, $1)) })
        XCTAssertFalse(seen.contains { $0.stage.contains("Pair") }, "one pair needs no counting")
    }

    /// The sample loop stops early on a cancel, so what it returns then is part of a pair. Nothing
    /// after the last pair polls again: without the check that follows the loop, a derive canceled
    /// there would hand back a LUT fit to however much it had got through.
    func testACancelWhileTheLastPairIsSampledStopsTheDerive() throws {
        let pairs = [
            try writePair("c1", seed: 10, in: [Self.everything]),
            try writePair("c2", seed: 11, in: [Self.everything]),
        ]
        var stage = "", pollsWhileSampling = 0
        XCTAssertThrowsError(try RecipeExtractor.derive(
            pairs: pairs, options: Self.options, progress: { stage = $1 },
            isCancelled: {
                guard stage == "Pair 2 of 2: Sampling…" else { return false }
                pollsWhileSampling += 1
                return pollsWhileSampling > 1   // the first poll comes just before the loop
            }
        )) { XCTAssertTrue($0 is CancellationError, "\($0)") }
        XCTAssertGreaterThan(pollsWhileSampling, 1, "the cancel should have landed inside the loop")
    }
}
