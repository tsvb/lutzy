import XCTest
import ImageIO
import CoreGraphics
@testable import LUTzyKit

/// `ExportMetadata`: an export carries the source photo's EXIF/TIFF/GPS onto the encoded file.
///
/// Every encoded file here comes from the real `RenderEngine`, not a hand-made `CGImageDestination`
/// fixture. What the merge has to cope with is whatever Core Image's encoders actually write, and a
/// fixture that differs from production in the field under test is how this repo has shipped green
/// tests over real bugs before (`CODE_REVIEW.md` §2).
@MainActor
final class ExportMetadataTests: TempDirectoryTestCase {

    private static let captureDate = "2026:05:25 10:25:28"
    private static let make = "LUTzy Test Camera"

    /// A 64×48 JPEG tagged `Orientation = 6`, so it decodes upright at 48×64, carrying a capture
    /// date, a camera make and a GPS position.
    private func makeTaggedSource() throws -> ImageSource {
        let url = try Fixtures.writeJPEG(
            named: "tagged.jpg", in: tempDirectory,
            exif: [kCGImagePropertyExifDateTimeOriginal: Self.captureDate],
            tiff: [kCGImagePropertyTIFFMake: Self.make],
            gps: [kCGImagePropertyGPSLatitude: 47.5, kCGImagePropertyGPSLatitudeRef: "N",
                  kCGImagePropertyGPSLongitude: 8.25, kCGImagePropertyGPSLongitudeRef: "E"],
            orientation: 6
        )
        return ImageSource(url: url, nativeExtent: CGSize(width: 48, height: 64))
    }

    private func encode(_ source: ImageSource, as format: ExportFormat) async throws -> Data {
        try await RenderEngine().encode(
            source: source, document: EditDocument(), lut: nil,
            scale: .full, format: format, quality: 0.9, space: .current
        )
    }

    private func properties(of data: Data) throws -> [CFString: Any] {
        let source = try XCTUnwrap(CGImageSourceCreateWithData(data as CFData, nil))
        return try XCTUnwrap(CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any])
    }

    private func exif(_ properties: [CFString: Any]) -> [CFString: Any] {
        properties[kCGImagePropertyExifDictionary] as? [CFString: Any] ?? [:]
    }

    private func tiff(_ properties: [CFString: Any]) -> [CFString: Any] {
        properties[kCGImagePropertyTIFFDictionary] as? [CFString: Any] ?? [:]
    }

    // MARK: - What is carried

    /// The defect this closes: before, every export lost the capture date, camera and location.
    /// Checked on the encoder output first, so the test cannot pass because Core Image started
    /// carrying metadata on its own.
    func testEveryFormatCarriesTheCaptureDateCameraAndLocation() async throws {
        let source = try makeTaggedSource()
        for format in ExportFormat.allCases {
            let encoded = try await encode(source, as: format)
            XCTAssertNil(exif(try properties(of: encoded))[kCGImagePropertyExifDateTimeOriginal],
                         "\(format): the encoder alone writes no capture date — otherwise this test proves nothing")

            let merged = ExportMetadata.merging(from: source.backing, into: encoded)
            let props = try properties(of: merged)

            XCTAssertEqual(exif(props)[kCGImagePropertyExifDateTimeOriginal] as? String, Self.captureDate, "\(format)")
            XCTAssertEqual(tiff(props)[kCGImagePropertyTIFFMake] as? String, Self.make, "\(format)")
            let gps = props[kCGImagePropertyGPSDictionary] as? [CFString: Any]
            XCTAssertEqual(gps?[kCGImagePropertyGPSLatitudeRef] as? String, "N", "\(format): location is kept by default")
        }
    }

    /// The pixels are already upright — every decode applies orientation — so the source's
    /// `Orientation = 6` must not come across, or viewers rotate the export a second time.
    func testTheSourcesOrientationAndPixelSizeAreNotCarried() async throws {
        let source = try makeTaggedSource()
        for format in ExportFormat.allCases {
            let merged = ExportMetadata.merging(from: source.backing, into: try await encode(source, as: format))
            let props = try properties(of: merged)

            let orientation = props[kCGImagePropertyOrientation] as? Int ?? tiff(props)[kCGImagePropertyTIFFOrientation] as? Int ?? 1
            XCTAssertEqual(orientation, 1, "\(format): an upright export must not carry the source's rotation")
            XCTAssertEqual(props[kCGImagePropertyPixelWidth] as? Int, 48, "\(format)")
            XCTAssertEqual(props[kCGImagePropertyPixelHeight] as? Int, 64, "\(format)")
            if let width = exif(props)[kCGImagePropertyExifPixelXDimension] as? Int {
                XCTAssertEqual(width, 48, "\(format): an EXIF pixel width, if any, describes the export, not the source")
            }

            let decoded = try Pixels.decode(merged)
            XCTAssertEqual([decoded.width, decoded.height], [48, 64], "\(format): decodes upright")
        }
    }

    func testRemovingLocationDropsTheGPSAndKeepsTheRest() async throws {
        let source = try makeTaggedSource()
        let merged = ExportMetadata.merging(from: source.backing, into: try await encode(source, as: .jpeg),
                                            removingLocation: true)
        let props = try properties(of: merged)

        let gps = props[kCGImagePropertyGPSDictionary] as? [CFString: Any] ?? [:]
        XCTAssertNil(gps[kCGImagePropertyGPSLatitude])
        XCTAssertNil(gps[kCGImagePropertyGPSLongitude])
        XCTAssertEqual(exif(props)[kCGImagePropertyExifDateTimeOriginal] as? String, Self.captureDate,
                       "removing the location must not remove everything else")
    }

    // MARK: - What is not changed

    /// The merge rewrites metadata only. A JPEG re-encoded on the way would be compressed twice —
    /// the user chose one quality, not two — and its pixels would no longer match the engine's.
    func testAJPEGsPixelsAreNotReencoded() async throws {
        let source = try makeTaggedSource()
        let encoded = try await encode(source, as: .jpeg)
        let merged = ExportMetadata.merging(from: source.backing, into: encoded)

        XCTAssertNotEqual(merged, encoded, "the metadata did change")
        XCTAssertEqual(try Pixels.bytes(of: try Pixels.decode(merged)),
                       try Pixels.bytes(of: try Pixels.decode(encoded)),
                       "identical pixels: the compressed image data was copied, not re-encoded")
    }

    /// The ICC profile belongs to the export (its working space), not to the source.
    func testTheExportsColorProfileIsKept() async throws {
        let source = try makeTaggedSource()
        for format in ExportFormat.allCases {
            let encoded = try await encode(source, as: format)
            let merged = ExportMetadata.merging(from: source.backing, into: encoded)
            XCTAssertEqual(try properties(of: merged)[kCGImagePropertyProfileName] as? String,
                           try properties(of: encoded)[kCGImagePropertyProfileName] as? String, "\(format)")
        }
    }

    /// Never fails an export: a source that cannot be read, or bytes that are not an image, come
    /// back exactly as they went in.
    func testAnythingUnreadableReturnsTheEncodedBytesUnchanged() async throws {
        let encoded = try await encode(try makeTaggedSource(), as: .png)
        let missing = ImageSource.Backing.url(tempDirectory.appendingPathComponent("gone.jpg"))
        XCTAssertEqual(ExportMetadata.merging(from: missing, into: encoded), encoded)

        let notAnImage = Data("not an image".utf8)
        XCTAssertEqual(ExportMetadata.merging(from: try makeTaggedSource().backing, into: notAnImage), notAnImage)
    }

    // MARK: - Through the coordinator

    private lazy var defaults: UserDefaults = {
        let name = "lutzy.tests.\(UUID().uuidString)"
        addTeardownBlock { UserDefaults().removePersistentDomain(forName: name) }
        return UserDefaults(suiteName: name)!
    }()

    private func export(_ source: ImageSource, named name: String) async throws -> URL {
        let coordinator = ExportCoordinator(engine: RenderEngine(), defaults: defaults)
        coordinator.format = .jpeg
        let url = tempDirectory.appendingPathComponent(name)
        coordinator.performExport(source: source, document: EditDocument(), lut: nil, to: url)
        let deadline = Date().addingTimeInterval(10)
        while coordinator.isExporting {
            if Date() > deadline { XCTFail("export did not finish"); break }
            try await Task.sleep(for: .milliseconds(10))
        }
        return url
    }

    func testAnExportCarriesMetadataByDefault() async throws {
        let url = try await export(try makeTaggedSource(), named: "out.jpg")
        let props = try properties(of: try Data(contentsOf: url))
        XCTAssertEqual(exif(props)[kCGImagePropertyExifDateTimeOriginal] as? String, Self.captureDate)
    }

    func testTheSettingsTurnMetadataAndLocationOff() async throws {
        let source = try makeTaggedSource()

        defaults.set(true, forKey: AppPreference.exportRemovesLocation)
        let noLocation = try properties(of: try Data(contentsOf: try await export(source, named: "a.jpg")))
        XCTAssertEqual(exif(noLocation)[kCGImagePropertyExifDateTimeOriginal] as? String, Self.captureDate)
        XCTAssertNil((noLocation[kCGImagePropertyGPSDictionary] as? [CFString: Any])?[kCGImagePropertyGPSLatitude])

        defaults.set(false, forKey: AppPreference.exportIncludesMetadata)
        let none = try properties(of: try Data(contentsOf: try await export(source, named: "b.jpg")))
        XCTAssertNil(exif(none)[kCGImagePropertyExifDateTimeOriginal], "metadata off writes the encoder's bytes as they were")
    }

    func testTheMetadataDefaultsAreOnWithLocationKept() {
        let options = ExportOptions(defaults: defaults)
        XCTAssertTrue(options.includesMetadata)
        XCTAssertFalse(options.removesLocation)
    }
}
