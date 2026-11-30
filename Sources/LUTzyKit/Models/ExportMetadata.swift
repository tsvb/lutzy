import Foundation
import ImageIO

/// Decides which of the source photo's metadata an export writes: EXIF, TIFF, GPS, IPTC.
///
/// **Core Image's encoders already write metadata** — whatever is in the encoded `CIImage`'s
/// `properties`, which a decode fills from the file. So exports were never stripped bare, as
/// `CODE_REVIEW.md` §2 once said. What they wrote was uncontrolled: whatever survived the filter
/// graph, including tags that describe the *source file* and are wrong on the export, with no way to
/// leave out the location. Measured on a 64×48 JPEG tagged `Orientation = 6`: the export, upright at
/// 48×64, still claimed an EXIF pixel width of 64.
///
/// `RenderEngine.encode` therefore replaces the image's properties with `properties(for:policy:pixelSize:)`
/// just before encoding. One encode, no second pass over the bytes, and the encoder writes exactly
/// this — nothing when the policy says none. Everything here is ImageIO dictionaries; no Core Image
/// type leaves the engine.
enum ExportMetadata {

    /// What an export carries. `Sendable` and `Equatable` so it can cross into the engine and a test
    /// can assert which one an export asked for.
    enum Policy: Sendable, Equatable {
        /// No metadata at all.
        case none
        /// The source's metadata, filtered by `filtered(_:removingLocation:pixelSize:)`.
        case fromSource(removingLocation: Bool)
    }

    /// The property dictionaries carried, and nothing else. Top-level keys — orientation, pixel size,
    /// depth, colour model, profile name — all describe the source *file*; the encoder writes the
    /// export's own.
    ///
    /// Computed, not a `static let`: `CFString` is not `Sendable`, so a stored global array of them
    /// is shared mutable state as far as Swift 6 is concerned. Rebuilding five constants per export
    /// costs nothing and needs no escape hatch.
    static var carriedDictionaries: [CFString] {
        [
            kCGImagePropertyExifDictionary,
            kCGImagePropertyExifAuxDictionary,
            kCGImagePropertyTIFFDictionary,
            kCGImagePropertyGPSDictionary,
            kCGImagePropertyIPTCDictionary,
        ]
    }

    /// The properties to encode with, as `CIImage.settingProperties` takes them.
    static func properties(
        for source: ImageSource.Backing, policy: Policy, pixelSize: CGSize
    ) -> [String: Any] {
        guard case .fromSource(let removingLocation) = policy,
              let image = imageSource(for: source),
              let all = CGImageSourceCopyPropertiesAtIndex(image, 0, nil) as? [CFString: Any]
        else { return [:] }
        return filtered(all, removingLocation: removingLocation, pixelSize: pixelSize)
    }

    /// The carried subset of a source's ImageIO properties.
    ///
    /// - Orientation is dropped: every decode path applies it, so exported pixels are already
    ///   upright, and carrying a portrait camera's `6` would rotate them a second time in every viewer.
    /// - EXIF's pixel dimensions are rewritten to the export's own size rather than copied.
    /// - `ColorSpace` is dropped: it would contradict the embedded profile, which is the working
    ///   space's, not the camera's.
    /// - With `removingLocation`, the GPS dictionary goes entirely. Place names typed into IPTC
    ///   fields stay — they are captions, not coordinates — which is why Settings says "GPS".
    static func filtered(
        _ properties: [CFString: Any], removingLocation: Bool, pixelSize: CGSize
    ) -> [String: Any] {
        var result: [String: Any] = [:]
        for key in carriedDictionaries {
            if removingLocation && key == kCGImagePropertyGPSDictionary { continue }
            guard var dictionary = properties[key] as? [CFString: Any], !dictionary.isEmpty else { continue }

            if key == kCGImagePropertyTIFFDictionary {
                dictionary[kCGImagePropertyTIFFOrientation] = nil
            }
            if key == kCGImagePropertyExifDictionary {
                dictionary[kCGImagePropertyExifColorSpace] = nil
                dictionary[kCGImagePropertyExifPixelXDimension] = Int(pixelSize.width.rounded())
                dictionary[kCGImagePropertyExifPixelYDimension] = Int(pixelSize.height.rounded())
            }
            result[key as String] = dictionary
        }
        return result
    }

    private static func imageSource(for backing: ImageSource.Backing) -> CGImageSource? {
        switch backing {
        case .url(let url): return CGImageSourceCreateWithURL(url as CFURL, nil)
        case .data(let data): return CGImageSourceCreateWithData(data as CFData, nil)
        }
    }
}
