import XCTest
@testable import LUTzyKit

/// `CubeParser` replaced a `String`-based parser for speed. The claim worth pinning is that it is a
/// **drop-in**: so the old parser is kept here, verbatim in behaviour, as a reference, and the two
/// must agree bit for bit on files written to be awkward. Then the fast float path is checked
/// against `Float(String)` directly, and the two deliberate widenings are pinned as intended.
final class CubeParserTests: TempDirectoryTestCase {

    // MARK: - The reference: the parser this replaced

    private struct Reference: Equatable {
        var size = 0
        var domainMin = SIMD3<Float>(0, 0, 0)
        var domainMax = SIMD3<Float>(1, 1, 1)
        var rgb: [Float] = []
    }

    /// The pre-`CubeParser` grammar, lifted from `CubeLUT.init(url:)` as it stood. `nil` where it
    /// threw.
    private func referenceParse(_ content: String) -> Reference? {
        var result = Reference()
        for line in content.components(separatedBy: .newlines) {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.isEmpty || trimmed.hasPrefix("#") { continue }
            if trimmed.hasPrefix("LUT_3D_SIZE") {
                let parts = trimmed.split(separator: " ")
                guard parts.count >= 2, let s = Int(parts[1]) else { continue }
                result.size = s
            } else if trimmed.hasPrefix("DOMAIN_MIN") {
                let parts = trimmed.split(separator: " ").compactMap { Float($0) }
                if parts.count >= 3 { result.domainMin = SIMD3(parts[0], parts[1], parts[2]) }
            } else if trimmed.hasPrefix("DOMAIN_MAX") {
                let parts = trimmed.split(separator: " ").compactMap { Float($0) }
                if parts.count >= 3 { result.domainMax = SIMD3(parts[0], parts[1], parts[2]) }
            } else if !trimmed.hasPrefix("TITLE") {
                let parts = trimmed.split(separator: " ")
                if parts.count == 3, let r = Float(parts[0]), let g = Float(parts[1]), let b = Float(parts[2]) {
                    result.rgb += [r, g, b]
                }
            }
        }
        guard result.size > 0, result.rgb.count == result.size * result.size * result.size * 3 else {
            return nil
        }
        return result
    }

    private func parse(_ content: String) -> CubeParser.Parsed? {
        try? CubeParser.parse(Data(content.utf8))
    }

    /// Bitwise, so `-0` vs `0` or a NaN payload cannot hide.
    private func assertAgrees(_ content: String, _ label: String, file: StaticString = #filePath, line: UInt = #line) {
        let reference = referenceParse(content)
        let parsed = parse(content)
        XCTAssertEqual(parsed == nil, reference == nil, "\(label): one parser accepted what the other rejected",
                       file: file, line: line)
        guard let reference, let parsed else { return }
        XCTAssertEqual(parsed.size, reference.size, label, file: file, line: line)
        XCTAssertEqual(parsed.domainMin, reference.domainMin, label, file: file, line: line)
        XCTAssertEqual(parsed.domainMax, reference.domainMax, label, file: file, line: line)
        XCTAssertEqual(parsed.rgb.map(\.bitPattern), reference.rgb.map(\.bitPattern), "\(label): table", file: file, line: line)
    }

    /// A deterministic 2³ body in a chosen number style, so every file below is the same shape.
    private func body(_ format: (Int) -> String) -> String {
        (0..<8).map { i in "\(format(i * 3)) \(format(i * 3 + 1)) \(format(i * 3 + 2))" }.joined(separator: "\n")
    }

    // MARK: - Agreement with the old parser

    func testAgreesOnAPlainCube() {
        assertAgrees(Fixtures.identityCubeText(size: 4), "identity 4³")
    }

    func testAgreesAcrossLineEndingsCommentsAndPadding() {
        let core = "LUT_3D_SIZE 2\n" + body { String(format: "%.6f", Double($0) / 23) }
        assertAgrees("# header\n\n" + core + "\n\n# trailer\n", "comments and blank lines")
        assertAgrees(core.replacingOccurrences(of: "\n", with: "\r\n"), "CRLF")
        assertAgrees(core.replacingOccurrences(of: "\n", with: "\r"), "bare CR")
        assertAgrees(core.replacingOccurrences(of: "\n", with: "  \n   "), "trailing and leading spaces")
        assertAgrees(core.replacingOccurrences(of: " ", with: "    "), "runs of spaces between values")
        assertAgrees("TITLE \"Has 3 words in it\"\n" + core, "a TITLE with three tokens is not a row")
    }

    func testAgreesOnDomainsAndOtherKeywords() {
        let rows = body { String(format: "%.4f", Double($0) / 2) }
        assertAgrees("LUT_3D_SIZE 2\nDOMAIN_MIN 0 0 0\nDOMAIN_MAX 12 12 12\n" + rows, "domain")
        assertAgrees("LUT_3D_SIZE 2\nDOMAIN_MIN -0.5 0 0.25 9\n" + rows, "extra domain values")
        assertAgrees("LUT_3D_SIZE 2\nDOMAIN_MAX 1 1\n" + rows, "a short domain is ignored")
        assertAgrees("LUT_3D_SIZE 2\nLUT_3D_INPUT_RANGE 0 1\nLUT_1D_SIZE 2\n" + rows, "other keywords ignored")
    }

    /// Number styles outside the fast path have to fall back and still agree.
    func testAgreesOnEveryNumberStyle() {
        let styles: [(String, (Int) -> String)] = [
            ("integers", { "\($0 % 2)" }),
            ("eight decimals", { String(format: "%.8f", Double($0) / 23) }),
            ("exponents", { String(format: "%e", Double($0) / 23) }),
            ("signed", { $0 % 2 == 0 ? "+0.\($0)" : "-0.\($0)" }),
            ("leading zeros", { String(format: "%08.4f", Double($0) / 23) }),
        ]
        for (name, style) in styles {
            assertAgrees("LUT_3D_SIZE 2\n" + body(style), name)
        }
    }

    func testAgreesOnTheFailures() {
        let rows = body { "\($0)" }
        assertAgrees(rows, "no size")
        assertAgrees("LUT_3D_SIZE 3\n" + rows, "too few rows")
        assertAgrees("LUT_3D_SIZE 2\n" + rows + "\n0 0 0", "too many rows")
        assertAgrees("LUT_3D_SIZE 2\n" + rows.replacingOccurrences(of: "\n", with: " # c\n"),
                     "inline comments make rows unreadable, not half-read")
        assertAgrees("LUT_3D_SIZE two\n" + rows, "a non-numeric size")
        assertAgrees("", "empty")
    }

    /// The thrown messages are part of the contract: the sidebar shows them.
    func testTheErrorsKeepTheirMessages() {
        XCTAssertThrowsError(try CubeParser.parse(Data("0 0 0".utf8))) { error in
            XCTAssertEqual(error.localizedDescription, "Invalid .cube file: LUT_3D_SIZE not found")
        }
        XCTAssertThrowsError(try CubeParser.parse(Data("LUT_3D_SIZE 2\n0 0 0".utf8))) { error in
            XCTAssertEqual(error.localizedDescription, "Invalid .cube file: Expected 8 entries, got 1")
        }
    }

    // MARK: - The fast float path is exact

    private func parseToken(_ token: String) -> Float? {
        let bytes = Array(token.utf8)
        return bytes.withUnsafeBufferPointer { CubeParser.parseFloat($0, 0..<$0.count) }
    }

    private func assertMatchesStandardLibrary(_ token: String, file: StaticString = #filePath, line: UInt = #line) {
        let expected = Float(token)
        let actual = parseToken(token)
        switch (expected, actual) {
        case (nil, nil):
            break
        case let (e?, a?) where e.isNaN:
            XCTAssertTrue(a.isNaN, "\(token)", file: file, line: line)
        case let (e?, a?):
            XCTAssertEqual(a.bitPattern, e.bitPattern, "\(token): got \(a), Float(String) says \(e)", file: file, line: line)
        default:
            XCTFail("\(token): Float(String) gave \(String(describing: expected)), fast path \(String(describing: actual))",
                    file: file, line: line)
        }
    }

    /// Fifty thousand six-decimal values — the layout almost every `.cube` uses, and the one the
    /// fast path takes — each compared bit for bit with the standard library's conversion.
    func testSixDecimalValuesMatchTheStandardLibraryBitForBit() {
        var state: UInt64 = 0x9E37_79B9_7F4A_7C15
        for _ in 0..<50_000 {
            state = state &* 6364136223846793005 &+ 1442695040888963407
            let micro = Int(state >> 33) % 2_000_001
            let token = String(format: "%.6f", Double(micro) / 1_000_000)   // 0.000000 … 2.000000
            assertMatchesStandardLibrary(token)
            assertMatchesStandardLibrary("-" + token)
        }
    }

    func testEdgeTokensMatchTheStandardLibrary() {
        for token in ["0", "1", "-0", "+0.5", "007", "0.000001", "9999999", "1234567", "12345678",
                      "0.1234567", "0.12345678", "1.", ".5", "-.5", "1e-3", "-1E2", "nan", "inf", "-inf",
                      "-", "+", "1.2.3", "abc", "1,5", "0x1p-2", "٣"] {
            assertMatchesStandardLibrary(token)
        }
    }

    // MARK: - The two deliberate widenings

    /// Tab-separated rows used to be unreadable: the old parser split on spaces only.
    func testTabsSeparateTokens() throws {
        let parsed = try XCTUnwrap(parse("LUT_3D_SIZE\t2\n" + body { "\($0 % 2)" }.replacingOccurrences(of: " ", with: "\t")))
        XCTAssertEqual(parsed.size, 2)
        XCTAssertEqual(parsed.rgb.count, 24)
    }

    /// A Latin-1 byte in a title or comment used to fail the whole file at UTF-8 decoding. Only
    /// structure and numbers are read, so it no longer matters.
    func testNonUTF8BytesInATitleDoNotSinkTheFile() throws {
        var data = Data("TITLE \"Caf".utf8)
        data.append(0xE9)   // é in Latin-1, invalid as UTF-8
        data.append(Data("\"\n# na\u{00EF}ve\nLUT_3D_SIZE 2\n".utf8))
        data.append(Data(body { "\($0 % 2)" }.utf8))
        XCTAssertNil(String(data: data, encoding: .utf8), "precondition: not valid UTF-8")
        XCTAssertEqual(try CubeParser.parse(data).size, 2)
    }

    // MARK: - Through CubeLUT

    /// The parser is wired into `CubeLUT.init(url:)`, and the table it produces still normalizes the
    /// domain as before.
    func testCubeLUTStillNormalizesTheDomain() throws {
        let url = try Fixtures.writeCube(
            "LUT_3D_SIZE 2\nDOMAIN_MIN 0 0 0\nDOMAIN_MAX 2 2 2\n" + body { _ in "2" },
            named: "domain.cube", in: tempDirectory
        )
        let table = try CubeLUT(url: url).tableFloats
        XCTAssertEqual(table.count, 32)
        XCTAssertTrue(stride(from: 0, to: 32, by: 4).allSatisfy { table[$0] == 1 && table[$0 + 3] == 1 },
                      "2 in a 0…2 domain is 1, and alpha is 1")
    }

    // MARK: - Cost

    /// Not an assertion: how long a 65³ cube takes, old parser against new.
    /// `LUTZY_BENCH=1 swift test --filter CubeParserTests`.
    func testMeasureParseCost() throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["LUTZY_BENCH"] != nil,
                          "set LUTZY_BENCH=1 to run the parse-cost measurement")
        let text = Fixtures.identityCubeText(size: 65)
        let data = Data(text.utf8)

        func time(_ body: () -> Void) -> Double {
            body()
            let start = Date()
            for _ in 0..<5 { body() }
            return Date().timeIntervalSince(start) / 5 * 1000
        }
        let old = time { _ = referenceParse(text) }
        let new = time { _ = try? CubeParser.parse(data) }
        print(String(format: "\n=== 65³ cube parse ===\n  old: %7.1f ms\n  new: %7.1f ms   (%.1fx)\n",
                     old, new, old / new))
    }
}
