import Foundation

/// The `.cube` text format, parsed from bytes.
///
/// **Why bytes.** The parser this replaces decoded the whole file to a `String`, split it into an
/// array of line `String`s, trimmed each into another, and split every data row into an array of
/// substrings before parsing three floats. A 65³ cube is ~275,000 rows, so that was well over a
/// million small allocations per file, repeated for every file on every library scan. This walks the
/// bytes once and allocates nothing per row.
///
/// **The grammar is unchanged** — same line classification, same keyword handling, same errors —
/// so it is a drop-in for `CubeLUT.init(url:)`:
///
/// - Lines break on LF, CR, VT or FF, so CRLF files work and their empty halves are skipped.
/// - Leading and trailing spaces and tabs are trimmed; empty lines and `#` lines are skipped.
/// - `LUT_3D_SIZE n` sets the size. `DOMAIN_MIN`/`DOMAIN_MAX` take the first three numbers after
///   the keyword. `TITLE` lines are ignored.
/// - Any other line is a data row if, and only if, it is exactly three tokens that all parse as
///   numbers. Everything else (`LUT_1D_SIZE`, `LUT_3D_INPUT_RANGE`, a row with an inline comment) is
///   ignored, and so shows up as a wrong entry count rather than being half-read.
///
/// Two deliberate widenings, both of which only accept files that used to be rejected: tokens may be
/// separated by tabs as well as spaces, and the file need not be valid UTF-8 (a Latin-1 `TITLE` used
/// to make the whole file unreadable, though no byte outside a comment or title is ever looked at).
enum CubeParser {

    /// A parsed cube: its size, its domain, and `size³` RGB triples flattened, red fastest, exactly
    /// as they appear in the file.
    struct Parsed {
        var size = 0
        var domainMin = SIMD3<Float>(0, 0, 0)
        var domainMax = SIMD3<Float>(1, 1, 1)
        var rgb: [Float] = []
        var rowCount: Int { rgb.count / 3 }
    }

    static func parse(_ data: Data) throws -> Parsed {
        try data.withUnsafeBytes { raw in
            try parse(raw.bindMemory(to: UInt8.self))
        }
    }

    static func parse(_ bytes: UnsafeBufferPointer<UInt8>) throws -> Parsed {
        var result = Parsed()
        var lineStart = 0
        let count = bytes.count

        while lineStart < count {
            var lineEnd = lineStart
            while lineEnd < count, !isLineBreak(bytes[lineEnd]) { lineEnd += 1 }
            parseLine(bytes, lineStart, lineEnd, into: &result)
            lineStart = lineEnd + 1
        }

        guard result.size > 0 else {
            throw LUTError.invalidFormat("LUT_3D_SIZE not found")
        }
        let expected = result.size * result.size * result.size
        guard result.rowCount == expected else {
            throw LUTError.invalidFormat("Expected \(expected) entries, got \(result.rowCount)")
        }
        return result
    }

    // MARK: - Lines

    private static func parseLine(
        _ bytes: UnsafeBufferPointer<UInt8>, _ start: Int, _ end: Int, into result: inout Parsed
    ) {
        var lo = start
        var hi = end
        while lo < hi, isBlank(bytes[lo]) { lo += 1 }
        while hi > lo, isBlank(bytes[hi - 1]) { hi -= 1 }
        guard lo < hi, bytes[lo] != UInt8(ascii: "#") else { return }

        if hasPrefix(bytes, lo, hi, "LUT_3D_SIZE") {
            // The second token, as the old `split(separator: " ")[1]` read it.
            var tokens = Tokens(bytes: bytes, position: lo, end: hi)
            _ = tokens.next()
            guard let second = tokens.next(),
                  let size = Int(String(decoding: UnsafeBufferPointer(rebasing: bytes[second]), as: UTF8.self))
            else { return }
            result.size = size
        } else if hasPrefix(bytes, lo, hi, "DOMAIN_MIN") {
            if let values = firstThreeNumbers(bytes, lo, hi) { result.domainMin = values }
        } else if hasPrefix(bytes, lo, hi, "DOMAIN_MAX") {
            if let values = firstThreeNumbers(bytes, lo, hi) { result.domainMax = values }
        } else if !hasPrefix(bytes, lo, hi, "TITLE") {
            var tokens = Tokens(bytes: bytes, position: lo, end: hi)
            guard let r = tokens.next(), let g = tokens.next(), let b = tokens.next(),
                  tokens.next() == nil,
                  let red = parseFloat(bytes, r), let green = parseFloat(bytes, g),
                  let blue = parseFloat(bytes, b)
            else { return }
            result.rgb.append(red)
            result.rgb.append(green)
            result.rgb.append(blue)
        }
    }

    /// `DOMAIN_MIN 0 0 0`: the old parser kept every token that parsed as a number — the keyword
    /// itself does not — and used the first three if there were at least three.
    private static func firstThreeNumbers(
        _ bytes: UnsafeBufferPointer<UInt8>, _ lo: Int, _ hi: Int
    ) -> SIMD3<Float>? {
        var tokens = Tokens(bytes: bytes, position: lo, end: hi)
        var found: [Float] = []
        while found.count < 3, let token = tokens.next() {
            if let value = parseFloat(bytes, token) { found.append(value) }
        }
        return found.count == 3 ? SIMD3(found[0], found[1], found[2]) : nil
    }

    // MARK: - Tokens

    /// Runs of non-blank bytes within a line.
    private struct Tokens {
        let bytes: UnsafeBufferPointer<UInt8>
        var position: Int
        let end: Int

        mutating func next() -> Range<Int>? {
            while position < end, CubeParser.isBlank(bytes[position]) { position += 1 }
            guard position < end else { return nil }
            let start = position
            while position < end, !CubeParser.isBlank(bytes[position]) { position += 1 }
            return start..<position
        }
    }

    // MARK: - Numbers

    /// Parse one token exactly as `Float(String)` would.
    ///
    /// **The fast path is exact, not approximate.** A token of the form `[-]digits[.digits]` with
    /// at most seven digits in all is `m / 10ᵏ` with `m < 10⁷ < 2²⁴` and `k ≤ 7`. Both are exactly
    /// representable as `Float`, and IEEE division is correctly rounded, so the quotient is the
    /// correctly rounded value of the decimal — the same `Float` the standard library's conversion
    /// produces, bit for bit. `CubeParserTests` checks that against `Float(String)` directly.
    ///
    /// Seven digits covers the common `0.123456` layout. Anything else — more digits, an exponent,
    /// `nan`, a leading `.` — falls back to `Float(String)` itself.
    static func parseFloat(_ bytes: UnsafeBufferPointer<UInt8>, _ token: Range<Int>) -> Float? {
        var index = token.lowerBound
        let end = token.upperBound
        // Only `-` is handled here. A leading `+` goes to the standard library with everything else
        // unusual, so whether it is accepted is decided there and nowhere else.
        var negative = false
        if index < end, bytes[index] == UInt8(ascii: "-") {
            negative = true
            index += 1
        }

        var mantissa: Int32 = 0
        var digits = 0
        var fractionDigits = 0
        var sawDot = false
        var integerDigits = 0
        var fastPath = index < end

        while fastPath, index < end {
            let byte = bytes[index]
            if byte >= UInt8(ascii: "0"), byte <= UInt8(ascii: "9") {
                digits += 1
                if digits > 7 { fastPath = false; break }
                mantissa = mantissa * 10 + Int32(byte - UInt8(ascii: "0"))
                if sawDot { fractionDigits += 1 } else { integerDigits += 1 }
            } else if byte == UInt8(ascii: "."), !sawDot {
                sawDot = true
            } else {
                fastPath = false
            }
            index += 1
        }
        // `5.` and `.5` are left to the standard library rather than reasoned about here.
        if fastPath, integerDigits > 0, !sawDot || fractionDigits > 0 {
            let value = Float(mantissa) / powersOfTen[fractionDigits]
            return negative ? -value : value
        }
        return Float(String(decoding: UnsafeBufferPointer(rebasing: bytes[token]), as: UTF8.self))
    }

    private static let powersOfTen: [Float] = [1, 10, 100, 1_000, 10_000, 100_000, 1_000_000, 10_000_000]

    // MARK: - Bytes

    private static func isLineBreak(_ byte: UInt8) -> Bool {
        // LF, VT, FF, CR — the ASCII members of `CharacterSet.newlines`, which the old parser split on.
        byte >= 0x0A && byte <= 0x0D
    }

    fileprivate static func isBlank(_ byte: UInt8) -> Bool {
        byte == UInt8(ascii: " ") || byte == UInt8(ascii: "\t")
    }

    private static func hasPrefix(
        _ bytes: UnsafeBufferPointer<UInt8>, _ lo: Int, _ hi: Int, _ prefix: StaticString
    ) -> Bool {
        let length = prefix.utf8CodeUnitCount
        guard hi - lo >= length else { return false }
        return prefix.withUTF8Buffer { expected in
            for offset in 0..<length where bytes[lo + offset] != expected[offset] { return false }
            return true
        }
    }
}
