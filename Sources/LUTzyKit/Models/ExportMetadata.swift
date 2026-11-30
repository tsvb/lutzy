import Foundation
import ImageIO
import UniformTypeIdentifiers

/// Carries the source photo's metadata — EXIF, TIFF, GPS, IPTC, XMP — onto an exported file.
///
/// Core Image's encoders write pixels and the working space's ICC profile and nothing else, so before
/// this every export lost its capture date, camera, lens, exposure and location. `CIImageRepresentationOption`
/// has no way in; metadata needs `CGImageDestination`, which is why this lives here rather than in
/// `RenderEngine.encode`.
///
/// **Applied to the encoded bytes, not inside the engine.** It is file-format work over `Data` and a
/// source URL, with no Core Image type in sight, so the actor stays the GPU's. It runs in the same
/// detached task as the file write.
///
/// **The pixels are never re-encoded where it can be avoided.** `CGImageDestinationCopyImageSource`
/// rewrites only the metadata, so a JPEG keeps exactly the bytes the engine compressed at the user's
/// quality. Only if ImageIO refuses that for a lossless format does it fall back to decoding and
/// re-adding the image, which costs time but no quality. A JPEG it refuses is returned untouched:
/// a second lossy pass is a worse outcome than a missing date.
///
/// **Never fails an export.** Anything that goes wrong returns the encoded bytes as they were. An
/// export without metadata is what the app wrote before this existed; an export that fails because
/// a source's EXIF was malformed would be a regression.
enum ExportMetadata {

    /// Tags that describe the *source file's* encoding rather than the photograph, and would be wrong
    /// on the export. The encoder's own values for these (where it writes any) are kept instead.
    ///
    /// Orientation above all: every decode path applies it (`ImageDecoder.orientedLoadOptions`, and
    /// `CIRAWFilter` itself), so exported pixels are already upright. Carrying a portrait camera's
    /// `Orientation = 6` over would make every viewer rotate them a second time — B1 again, from the
    /// other end. `exif:ColorSpace` goes because it would contradict the embedded ICC profile: the
    /// export is in LUTzy's working space, not whatever the camera recorded.
    static let sourceEncodingTags: Set<String> = [
        "tiff:Orientation",
        "tiff:ImageWidth", "tiff:ImageLength",
        "tiff:BitsPerSample", "tiff:SamplesPerPixel",
        "tiff:Compression", "tiff:PhotometricInterpretation", "tiff:PlanarConfiguration",
        "exif:PixelXDimension", "exif:PixelYDimension",
        "exif:ColorSpace",
    ]

    /// `encoded` with `source`'s metadata merged in.
    ///
    /// - Parameter removingLocation: drop every GPS tag — every tag named `GPS…`, which is how
    ///   EXIF stores location. Place names a user typed into IPTC fields are kept — they are
    ///   captions, not coordinates — and the Settings copy says "GPS" for that reason.
    static func merging(
        from source: ImageSource.Backing,
        into encoded: Data,
        removingLocation: Bool = false
    ) -> Data {
        guard let sourceImage = imageSource(for: source),
              let metadata = CGImageSourceCopyMetadataAtIndex(sourceImage, 0, nil),
              let carried = carriedMetadata(from: metadata, removingLocation: removingLocation),
              let encodedImage = CGImageSourceCreateWithData(encoded as CFData, nil),
              let type = CGImageSourceGetType(encodedImage)
        else { return encoded }

        if let copied = copyingMetadata(carried, onto: encodedImage, type: type) {
            return copied
        }
        if isLossless(type), let reencoded = reencoding(encodedImage, type: type, metadata: carried) {
            return reencoded
        }
        return encoded
    }

    /// The source's metadata, less the encoding tags and, if asked, the location.
    ///
    /// Internal rather than private so a test can check the filter without going through an encoder.
    static func carriedMetadata(from metadata: CGImageMetadata, removingLocation: Bool) -> CGImageMetadata? {
        guard let mutable = CGImageMetadataCreateMutableCopy(metadata) else { return nil }
        let tags = CGImageMetadataCopyTags(metadata) as? [CGImageMetadataTag] ?? []
        for tag in tags {
            guard let prefix = CGImageMetadataTagCopyPrefix(tag) as String?,
                  let name = CGImageMetadataTagCopyName(tag) as String? else { continue }
            let path = "\(prefix):\(name)"
            // By name alone: XMP puts GPS under the `exif` namespace, but matching the prefix too
            // would let a location slip through any namespace ImageIO maps differently.
            let isLocation = name.hasPrefix("GPS")
            if sourceEncodingTags.contains(path) || (removingLocation && isLocation) {
                CGImageMetadataRemoveTagWithPath(mutable, nil, path as CFString)
            }
        }
        return mutable
    }

    // MARK: - Writing

    /// Rewrite the metadata without touching the compressed image data.
    private static func copyingMetadata(_ metadata: CGImageMetadata, onto image: CGImageSource, type: CFString) -> Data? {
        let output = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(output as CFMutableData, type, 1, nil) else {
            return nil
        }
        let options: [CFString: Any] = [
            kCGImageDestinationMetadata: metadata,
            // Merge, so the encoder's own values for the tags removed above (pixel dimensions,
            // where it writes them) survive rather than being cleared.
            kCGImageDestinationMergeMetadata: true,
            kCGImageDestinationOrientation: 1,
        ]
        // `CopyImageSource` finalizes on its own; calling `CGImageDestinationFinalize` after it is an error.
        guard CGImageDestinationCopyImageSource(destination, image, options as CFDictionary, nil) else {
            return nil
        }
        return output as Data
    }

    /// Decode and re-add the image with the metadata. Only ever used for lossless formats.
    private static func reencoding(_ image: CGImageSource, type: CFString, metadata: CGImageMetadata) -> Data? {
        guard let cgImage = CGImageSourceCreateImageAtIndex(image, 0, nil) else { return nil }
        let output = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(output as CFMutableData, type, 1, nil) else {
            return nil
        }
        let options: [CFString: Any] = [kCGImagePropertyOrientation: 1]
        CGImageDestinationAddImageAndMetadata(destination, cgImage, metadata, options as CFDictionary)
        guard CGImageDestinationFinalize(destination) else { return nil }
        return output as Data
    }

    private static func isLossless(_ type: CFString) -> Bool {
        let identifier = type as String
        return identifier == ExportFormat.png.utType.identifier || identifier == ExportFormat.tiff.utType.identifier
    }

    private static func imageSource(for backing: ImageSource.Backing) -> CGImageSource? {
        switch backing {
        case .url(let url): return CGImageSourceCreateWithURL(url as CFURL, nil)
        case .data(let data): return CGImageSourceCreateWithData(data as CFData, nil)
        }
    }
}
