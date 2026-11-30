import XCTest
import ImageIO
import CoreGraphics
@testable import LUTzyKit

/// `ExportMetadata`: which of the source photo's EXIF/TIFF/GPS an export writes.
///
/// Every encoded file here comes from the real `RenderEngine`, not a hand-made `CGImageDestination`
/// fixture. What matters is what Core Image's encoders actually write — and a fixture that differed
/// from production in exactly that is how the first version of this change went wrong: it assumed
/// the encoders wrote no metadata, and they write plenty.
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

    private func encode(
        _ source: ImageSource, as format: ExportFormat,
        metadata: ExportMetadata.Policy = .fromSource(removingLocation: false)
    ) async throws -> Data {
        try await RenderEngine().encode(
            source: source, document: EditDocument(), lut: nil,
            scale: .full, format: format, quality: 0.9, space: .current, metadata: metadata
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

    private func gps(_ properties: [CFString: Any]) -> [CFString: Any] {
        properties[kCGImagePropertyGPSDictionary] as? [CFString: Any] ?? [:]
    }

    // MARK: - What is carried

    func testEveryFormatCarriesTheCaptureDateCameraAndLocation() async throws {
        let source = try makeTaggedSource()
        for format in ExportFormat.allCases {
            let props = try properties(of: try await encode(source, as: format))
            XCTAssertEqual(exif(props)[kCGImagePropertyExifDateTimeOriginal] as? String, Self.captureDate, "\(format)")
            XCTAssertEqual(tiff(props)[kCGImagePropertyTIFFMake] as? String, Self.make, "\(format)")
            XCTAssertEqual(gps(props)[kCGImagePropertyGPSLatitudeRef] as? String, "N", "\(format): location is kept by default")
        }
    }

    /// **The policy is what the encoder writes, not an addition to it.** Core Image's encoders write
    /// whatever is in the image's `properties`, which the decode filled from the file — so this is
    /// the check that matters: with metadata off, nothing comes through. The first version of this
    /// change merged metadata onto the encoded bytes afterwards, and CI showed the encoder had
    /// already written the date, the camera and the GPS position on its own.
    func testMetadataOffWritesNoneOfIt() async throws {
        let source = try makeTaggedSource()
        for format in ExportFormat.allCases {
            let props = try properties(of: try await encode(source, as: format, metadata: .none))
            XCTAssertNil(exif(props)[kCGImagePropertyExifDateTimeOriginal], "\(format)")
            XCTAssertNil(tiff(props)[kCGImagePropertyTIFFMake], "\(format)")
            XCTAssertNil(gps(props)[kCGImagePropertyGPSLatitude], "\(format)")
        }
    }

    func testRemovingLocationDropsTheGPSAndKeepsTheRest() async throws {
        let source = try makeTaggedSource()
        for format in ExportFormat.allCases {
            let props = try properties(of: try await encode(source, as: format,
                                                            metadata: .fromSource(removingLocation: true)))
            XCTAssertNil(gps(props)[kCGImagePropertyGPSLatitude], "\(format)")
            XCTAssertNil(gps(props)[kCGImagePropertyGPSLongitude], "\(format)")
            XCTAssertEqual(exif(props)[kCGImagePropertyExifDateTimeOriginal] as? String, Self.captureDate,
                           "\(format): removing the location must not remove everything else")
        }
    }

    /// The defect that was really there: tags describing the *source file* came across unchanged.
    /// Before, this export — upright at 48×64 — claimed an EXIF pixel width of 64.
    func testTheSourcesOrientationAndPixelSizeAreNotCarried() async throws {
        let source = try makeTaggedSource()
        for format in ExportFormat.allCases {
            let data = try await encode(source, as: format)
            let props = try properties(of: data)

            let orientation = props[kCGImagePropertyOrientation] as? Int
                ?? tiff(props)[kCGImagePropertyTIFFOrientation] as? Int ?? 1
            XCTAssertEqual(orientation, 1, "\(format): an upright export must not carry the source's rotation")
            XCTAssertEqual(props[kCGImagePropertyPixelWidth] as? Int, 48, "\(format)")
            XCTAssertEqual(props[kCGImagePropertyPixelHeight] as? Int, 64, "\(format)")
            if let width = exif(props)[kCGImagePropertyExifPixelXDimension] as? Int {
                XCTAssertEqual(width, 48, "\(format): the EXIF pixel width describes the export, not the source")
            }
            if let height = exif(props)[kCGImagePropertyExifPixelYDimension] as? Int {
                XCTAssertEqual(height, 64, "\(format)")
            }

            let decoded = try Pixels.decode(data)
            XCTAssertEqual([decoded.width, decoded.height], [48, 64], "\(format): decodes upright")
        }
    }

    // MARK: - The filter itself

    /// Pure, so the rules are pinned without an encoder in the way.
    func testTheFilterKeepsThePhotographAndDropsTheFile() {
        let input: [CFString: Any] = [
            kCGImagePropertyOrientation: 6,
            kCGImagePropertyPixelWidth: 64,
            kCGImagePropertyProfileName: "Camera RGB",
            kCGImagePropertyExifDictionary: [
                kCGImagePropertyExifDateTimeOriginal: Self.captureDate,
                kCGImagePropertyExifColorSpace: 1,
                kCGImagePropertyExifPixelXDimension: 64,
            ] as [CFString: Any],
            kCGImagePropertyTIFFDictionary: [
                kCGImagePropertyTIFFMake: Self.make,
                kCGImagePropertyTIFFOrientation: 6,
            ] as [CFString: Any],
            kCGImagePropertyGPSDictionary: [kCGImagePropertyGPSLatitude: 47.5] as [CFString: Any],
        ]
        let size = CGSize(width: 48, height: 64)

        let kept = ExportMetadata.filtered(input, removingLocation: false, pixelSize: size)
        XCTAssertEqual(Set(kept.keys), [kCGImagePropertyExifDictionary as String,
                                        kCGImagePropertyTIFFDictionary as String,
                                        kCGImagePropertyGPSDictionary as String],
                       "only the metadata dictionaries; top-level keys describe the source file")
        let exif = kept[kCGImagePropertyExifDictionary as String] as? [CFString: Any] ?? [:]
        XCTAssertEqual(exif[kCGImagePropertyExifDateTimeOriginal] as? String, Self.captureDate)
        XCTAssertNil(exif[kCGImagePropertyExifColorSpace])
        XCTAssertEqual(exif[kCGImagePropertyExifPixelXDimension] as? Int, 48)
        XCTAssertEqual(exif[kCGImagePropertyExifPixelYDimension] as? Int, 64)
        let tiff = kept[kCGImagePropertyTIFFDictionary as String] as? [CFString: Any] ?? [:]
        XCTAssertEqual(tiff[kCGImagePropertyTIFFMake] as? String, Self.make)
        XCTAssertNil(tiff[kCGImagePropertyTIFFOrientation])

        let withoutLocation = ExportMetadata.filtered(input, removingLocation: true, pixelSize: size)
        XCTAssertNil(withoutLocation[kCGImagePropertyGPSDictionary as String])
        XCTAssertNotNil(withoutLocation[kCGImagePropertyExifDictionary as String])
    }

    // MARK: - What is not changed

    /// Metadata is not pixels: the same render with and without it decodes identically, and the
    /// working space's colour profile is embedded either way.
    func testMetadataChangesNeitherThePixelsNorTheColorProfile() async throws {
        let source = try makeTaggedSource()
        for format in [ExportFormat.png, .tiff] {
            let with = try await encode(source, as: format)
            let without = try await encode(source, as: format, metadata: .none)
            XCTAssertEqual(try Pixels.bytes(of: try Pixels.decode(with)),
                           try Pixels.bytes(of: try Pixels.decode(without)), "\(format)")
            XCTAssertEqual(try properties(of: with)[kCGImagePropertyProfileName] as? String,
                           try properties(of: without)[kCGImagePropertyProfileName] as? String, "\(format)")
        }
    }

    /// Never fails an export: a source whose metadata cannot be read exports without it.
    func testAnUnreadableSourceContributesNoMetadata() {
        let missing = ImageSource.Backing.url(tempDirectory.appendingPathComponent("gone.jpg"))
        XCTAssertTrue(ExportMetadata.properties(for: missing, policy: .fromSource(removingLocation: false),
                                                pixelSize: CGSize(width: 1, height: 1)).isEmpty)
        XCTAssertTrue(ExportMetadata.properties(for: .data(Data("not an image".utf8)),
                                                policy: .fromSource(removingLocation: false),
                                                pixelSize: CGSize(width: 1, height: 1)).isEmpty)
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
        XCTAssertNil(exif(none)[kCGImagePropertyExifDateTimeOriginal], "metadata off writes none of it")
    }

    func testTheMetadataDefaultsAreOnWithLocationKept() {
        let options = ExportOptions(defaults: defaults)
        XCTAssertTrue(options.includesMetadata)
        XCTAssertFalse(options.removesLocation)
    }
}
