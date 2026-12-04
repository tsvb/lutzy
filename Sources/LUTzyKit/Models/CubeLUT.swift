import Foundation
import CoreImage
import CryptoKit
import simd

/// Parses a .cube 3D LUT file and creates a CIFilter for GPU-accelerated color grading.
struct CubeLUT: Identifiable, Hashable, Sendable {
    let id: String          // full file path (or a synthetic id for in-memory LUTs)
    let name: String        // display name (cleaned)
    let category: String    // folder name or "General"
    let url: URL
    let size: Int
    /// Where the RGBA float32 table Core Image needs comes from. See `Storage`.
    private let storage: Storage
    /// `referencePatches` pushed through this cube, in order — the sidebar's fingerprint of the
    /// look. Computed once at init from the same floats the table is built from.
    let swatches: [SIMD3<Float>]

    /// **A LUT read from a file does not keep its table.** Every LUT in the library used to hold its
    /// full table for as long as the library existed — ~575 KB for a 33³ cube, ~4.4 MB for a 65³ — so
    /// a few hundred cubes cost hundreds of MB to over a GB, almost all of it for looks nobody had
    /// selected. A file-backed LUT now keeps only what the sidebar needs (name, size, swatches) and
    /// re-reads the file when a filter is built. `LUTFilterCache` holds the filters, and with them
    /// the tables, of the eight most recently used LUTs per engine, so cycling between a few looks
    /// reads each file once.
    ///
    /// The cost is a parse on first use, a few milliseconds for a typical cube, inside the engine
    /// actor rather than on the main thread. And a table now reflects the file **as it is when it
    /// is read**: a `.cube` edited in place shows its new contents (the swatches update on the next
    /// rescan), and one deleted or reshaped since the scan has no table, so it renders ungraded —
    /// the same outcome as any LUT that cannot be resolved.
    ///
    /// LUTs built in memory (a fresh derive, test fixtures) have no file to go back to and keep
    /// their table resident.
    private enum Storage: Sendable {
        case resident(Data)
        case file
    }

    /// Whether this LUT holds its table in memory. For tests: a file-backed LUT that quietly kept
    /// its table would be invisible from every other angle.
    var isTableResident: Bool {
        if case .resident = storage { return true }
        return false
    }

    // MARK: - Hashable

    static func == (lhs: CubeLUT, rhs: CubeLUT) -> Bool { lhs.id == rhs.id }
    func hash(into hasher: inout Hasher) { hasher.combine(id) }

    // MARK: - In-memory init (used by RecipeExtractor before the user saves)

    /// Build a CubeLUT directly from cube values, without touching disk.
    /// `cube` must be `size * size * size` SIMD3<Float> entries with R varying
    /// fastest, then G, then B (same ordering as the .cube file format).
    init(
        cube: [SIMD3<Float>],
        size: Int,
        name: String,
        category: String = "Derived",
        sourceURL: URL? = nil
    ) {
        precondition(cube.count == size * size * size, "cube count must equal size^3")
        self.size = size
        self.name = name
        self.category = category
        self.url = sourceURL ?? URL(fileURLWithPath: "/dev/null")

        var floats = [Float]()
        floats.reserveCapacity(cube.count * 4)
        for v in cube {
            floats.append(v.x)
            floats.append(v.y)
            floats.append(v.z)
            floats.append(1.0)
        }
        let table = floats.withUnsafeBufferPointer { Data(buffer: $0) }
        self.storage = .resident(table)
        self.swatches = Self.referencePatches.map { Self.sample(table: floats, size: size, at: $0) }
        // The table has to be built before the ID, because the ID is made from it.
        self.id = sourceURL?.path ?? Self.derivedID(name: name, table: table)
    }

    /// The identity of a LUT that exists only in memory: `derived://<name>/<hash of the table>`.
    ///
    /// **Content-derived, not random.** `docs/PHASE2_SPEC.md` §4.3 rules out a `UUID` because it
    /// mints fresh identity on construction, and that argument does not stop at the library scan it
    /// is written about — a `UUID()` here did the same thing one level down. Hashing the table means
    /// the same cube is always the same LUT, which is also the honest answer: two cubes with the same
    /// contents render identically and are interchangeable in `LUTFilterCache`.
    ///
    /// **`CryptoKit`, not `Hasher`.** Swift's `Hasher` is seeded per process, so an ID built from it
    /// would be stable within a launch and silently different across launches — the failure mode
    /// §4.3 exists to prevent, and one no single-process test can see.
    /// `LUTIDTests.testTheDerivedIDIsStableAcrossProcesses` pins a literal for that reason.
    ///
    /// The name is included because it identifies the source pair a derive came from, and two
    /// unrelated derives should not share a registry slot on the strength of a coincidence.
    ///
    /// 64 bits of the digest. This distinguishes the handful of derives in one session, not the
    /// world's LUTs.
    private static func derivedID(name: String, table: Data) -> String {
        let digest = SHA256.hash(data: table)
        let hex = digest.prefix(8).map { String(format: "%02x", $0) }.joined()
        return "derived://\(name)/\(hex)"
    }

    // MARK: - Parsing

    init(url: URL, category: String = "General") throws {
        self.url = url
        self.id = url.path
        self.category = category

        let rawName = url.deletingPathExtension().lastPathComponent
        // Clean common suffixes
        var cleaned = rawName
        for suffix in ["_33_Rec709", "_65_Rec709", "_Rec709"] {
            cleaned = cleaned.replacingOccurrences(of: suffix, with: "")
        }
        self.name = cleaned

        let (lutSize, floats) = try Self.readTable(from: url)
        self.size = lutSize
        // The table is read in full here — it has to be, to validate the file and compute the
        // swatches — and then dropped. See `Storage`.
        self.storage = .file
        self.swatches = Self.referencePatches.map { Self.sample(table: floats, size: lutSize, at: $0) }
    }

    /// Read and normalize a `.cube` file: its size, and its table as RGBA float32, red fastest.
    /// The one definition of what a file-backed LUT's table is, used at scan time and at every
    /// later re-read.
    private static func readTable(from url: URL) throws -> (size: Int, floats: [Float]) {
        // Bytes, not a `String`: see `CubeParser` for why, and for the grammar it keeps.
        let parsed = try CubeParser.parse(try Data(contentsOf: url))
        let lutSize = parsed.size
        let expected = lutSize * lutSize * lutSize
        var domainMin = parsed.domainMin
        let domainMax = parsed.domainMax

        // Build Core Image color cube data: RGBA float32, R varies fastest.
        // .cube format: R fastest, G middle, B slowest — same as Core Image expects.
        // Normalize from domain to [0,1] if needed. A degenerate domain (min ==
        // max on any axis) would divide by zero and fill the table with NaN, so
        // treat that axis as the default 0…1 range instead.
        var scale = domainMax - domainMin
        for axis in 0..<3 where !(scale[axis] > 0) {
            domainMin[axis] = 0
            scale[axis] = 1
        }
        var floats = [Float]()
        floats.reserveCapacity(expected * 4)

        let rgb = parsed.rgb
        for row in 0..<expected {
            let r = (rgb[row * 3] - domainMin.x) / scale.x
            let g = (rgb[row * 3 + 1] - domainMin.y) / scale.y
            let b = (rgb[row * 3 + 2] - domainMin.z) / scale.z
            floats.append(r)
            floats.append(g)
            floats.append(b)
            floats.append(1.0) // alpha
        }

        return (lutSize, floats)
    }

    /// The table, from memory or re-read from the file. `nil` when the file can no longer be read,
    /// or no longer has the size it was scanned at — a cube of a different size under the same
    /// identity is not this LUT any more.
    private var tableData: Data? {
        switch storage {
        case .resident(let data):
            return data
        case .file:
            guard let table = try? Self.readTable(from: url), table.size == size else { return nil }
            return table.floats.withUnsafeBufferPointer { Data(buffer: $0) }
        }
    }

    // MARK: - Sampling

    /// The colors the sidebar shows through every LUT: a three-step gray ramp for the tone curve,
    /// then the four hues a photograph is mostly made of. Working-space values in 0…1.
    static let referencePatches: [SIMD3<Float>] = [
        SIMD3(0.18, 0.18, 0.18),   // shadow
        SIMD3(0.45, 0.45, 0.45),   // mid-gray
        SIMD3(0.85, 0.85, 0.85),   // highlight
        SIMD3(0.85, 0.60, 0.48),   // skin
        SIMD3(0.42, 0.62, 0.86),   // sky
        SIMD3(0.36, 0.52, 0.24),   // foliage
        SIMD3(0.72, 0.18, 0.20),   // red
    ]

    /// Look one color up, trilinearly — the same interpolation `CIColorCube` does on the GPU,
    /// on the CPU, for a handful of samples. A file-backed LUT re-reads its file for this, so it is
    /// for tests and one-off lookups, not loops; with no readable table the color passes through.
    func sample(_ color: SIMD3<Float>) -> SIMD3<Float> {
        guard let table = tableData else { return color }
        return table.withUnsafeBytes { raw in
            Self.sample(table: raw.bindMemory(to: Float.self), size: size, at: color)
        }
    }

    private static func sample<T: RandomAccessCollection>(
        table: T, size: Int, at color: SIMD3<Float>
    ) -> SIMD3<Float> where T.Element == Float, T.Index == Int {
        let n = size - 1
        guard n > 0 else { return color }
        let c = simd_clamp(color, .zero, .one) * Float(n)
        let lo = SIMD3<Int>(Int(c.x), Int(c.y), Int(c.z))
        let hi = simd_min(lo &+ SIMD3(repeating: 1), SIMD3(repeating: n))
        let f = c - SIMD3<Float>(Float(lo.x), Float(lo.y), Float(lo.z))

        // R varies fastest, then G, then B: see the parser above.
        func entry(_ r: Int, _ g: Int, _ b: Int) -> SIMD3<Float> {
            let i = ((b * size + g) * size + r) * 4
            return SIMD3(table[i], table[i + 1], table[i + 2])
        }
        func lerp(_ a: SIMD3<Float>, _ b: SIMD3<Float>, _ t: Float) -> SIMD3<Float> { a + (b - a) * t }

        let c00 = lerp(entry(lo.x, lo.y, lo.z), entry(hi.x, lo.y, lo.z), f.x)
        let c10 = lerp(entry(lo.x, hi.y, lo.z), entry(hi.x, hi.y, lo.z), f.x)
        let c01 = lerp(entry(lo.x, lo.y, hi.z), entry(hi.x, lo.y, hi.z), f.x)
        let c11 = lerp(entry(lo.x, hi.y, hi.z), entry(hi.x, hi.y, hi.z), f.x)
        let c0 = lerp(c00, c10, f.y)
        let c1 = lerp(c01, c11, f.y)
        return lerp(c0, c1, f.z)
    }

    // MARK: - Inspection

    /// The flattened RGBA float table handed to Core Image, as floats.
    ///
    /// Exists for tests: rendering through Core Image clamps NaN to 0, so a
    /// corrupt table is invisible from the output side and has to be inspected
    /// directly.
    /// Empty when a file-backed LUT's file can no longer be read.
    var tableFloats: [Float] {
        tableData.map { data in data.withUnsafeBytes { Array($0.bindMemory(to: Float.self)) } } ?? []
    }

    // MARK: - Core Image Filter

    /// Creates a CIColorCube filter configured with this LUT.
    ///
    /// `space` is the **LUT interpolation space** — one half of the color seam. It must stay in
    /// lockstep with the output encoding space; both default to `WorkingSpace.current` so they cannot
    /// drift apart. See `WorkingSpace`.
    ///
    /// For a file-backed LUT this is where the table is read (see `Storage`), so it returns `nil` if
    /// the file has gone or changed size since the scan, and the caller renders ungraded.
    func makeFilter(space: WorkingSpace = .current) -> CIFilter? {
        guard let table = tableData,
              let filter = CIFilter(name: "CIColorCubeWithColorSpace") else { return nil }
        filter.setValue(size, forKey: "inputCubeDimension")
        filter.setValue(table as NSData, forKey: "inputCubeData")
        filter.setValue(space.cgColorSpace, forKey: "inputColorSpace")
        return filter
    }

    /// Apply this LUT to a CIImage and return the result.
    func apply(to image: CIImage, space: WorkingSpace = .current) -> CIImage? {
        guard let filter = makeFilter(space: space) else { return nil }
        filter.setValue(image, forKey: kCIInputImageKey)
        return filter.outputImage
    }

    /// Apply this LUT at a given strength and return the result.
    ///
    /// `intensity` is clamped to 0...1: `1` is the full LUT, `0` is the
    /// untouched original, and values in between crossfade the graded result
    /// back toward the original via `CIDissolveTransition`. The graded image
    /// and the source share the same extent (a color cube is a per-pixel
    /// remap), so the dissolve is a clean opacity blend.
    ///
    /// **The crossfade is perceptual** — mixed in sRGB-encoded values, as layer opacity is in an
    /// image editor — so half strength looks like half the grade. A to-black LUT over white reads
    /// 255 / 191 / 128 / 64 / 0 at intensity 0 / .25 / .5 / .75 / 1. It used to mix in the
    /// `CIContext`'s linear working space, which read 255 / 225 / 188 / 137 / 0: half strength looked
    /// much closer to the original than to the grade. Decided in `docs/PHASE2_SPEC.md` §8.1 (12/2026).
    func apply(to image: CIImage, intensity: Double, space: WorkingSpace = .current) -> CIImage? {
        let t = max(0, min(1, intensity))
        // Build nothing when the LUT contributes nothing — a 65³ cube is ~4.4 MB to hand over.
        if t <= 0 { return image }
        return apply(to: image, intensity: t, using: makeFilter(space: space))
    }

    /// The shared body of the two `apply` overloads, taking a cube filter rather than making one.
    ///
    /// Exists so `RenderPipeline` can pass a filter from `LUTFilterCache` without a second copy of the
    /// dissolve logic. Two implementations of a crossfade would be two things to keep in step, and
    /// the blend is shipping behavior (§8.1) — a divergence here would be a visible look change on
    /// one path only.
    func apply(to image: CIImage, intensity: Double, using cubeFilter: CIFilter?) -> CIImage? {
        let t = max(0, min(1, intensity))
        if t <= 0 { return image }
        guard let cubeFilter else { return nil }

        cubeFilter.setValue(image, forKey: kCIInputImageKey)
        guard let graded = cubeFilter.outputImage else { return nil }
        if t >= 1 { return graded }

        return Self.perceptualMix(from: image, to: graded, by: t)
    }

    /// `from` crossfaded toward `to` by `t`, in sRGB-encoded values rather than linear light (§8.1).
    ///
    /// Both images are encoded with the sRGB tone curve, dissolved, and decoded back into the
    /// context's linear working space, so the rest of the graph is unchanged. The curve is sRGB's
    /// because output is sRGB (`WorkingSpace.current`); Display P3, deferred in §8.3, shares that
    /// transfer curve, so it would not need this to change. Internal so a test can write the same
    /// mix out independently.
    static func perceptualMix(from: CIImage, to: CIImage, by t: Double) -> CIImage {
        from.applyingFilter("CILinearToSRGBToneCurve")
            .applyingFilter("CIDissolveTransition", parameters: [
                kCIInputTargetImageKey: to.applyingFilter("CILinearToSRGBToneCurve"),
                kCIInputTimeKey: t,
            ])
            .applyingFilter("CISRGBToneCurveToLinear")
    }

    // MARK: - Writing

    /// Serialize a cube to .cube text format. Inverse of the parser above.
    /// Index ordering: R fastest, G middle, B slowest.
    static func cubeFileContents(
        cube: [SIMD3<Float>],
        size: Int,
        title: String
    ) -> String {
        precondition(cube.count == size * size * size, "cube count must equal size^3")
        var lines: [String] = []
        lines.reserveCapacity(cube.count + 6)
        lines.append("# Generated by LUTzy")
        lines.append("TITLE \"\(title)\"")
        lines.append("LUT_3D_SIZE \(size)")
        lines.append("DOMAIN_MIN 0.0 0.0 0.0")
        lines.append("DOMAIN_MAX 1.0 1.0 1.0")
        for v in cube {
            let r = max(0, min(1, v.x))
            let g = max(0, min(1, v.y))
            let b = max(0, min(1, v.z))
            lines.append(String(format: "%.6f %.6f %.6f", r, g, b))
        }
        return lines.joined(separator: "\n") + "\n"
    }

    /// Write a cube to disk in .cube format.
    static func write(
        cube: [SIMD3<Float>],
        size: Int,
        title: String,
        to url: URL
    ) throws {
        let text = cubeFileContents(cube: cube, size: size, title: title)
        try text.write(to: url, atomically: true, encoding: .utf8)
    }
}

// MARK: - Errors

enum LUTError: LocalizedError, Sendable {
    case invalidFormat(String)

    var errorDescription: String? {
        switch self {
        case .invalidFormat(let msg): return "Invalid .cube file: \(msg)"
        }
    }
}
