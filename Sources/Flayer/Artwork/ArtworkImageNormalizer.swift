import Foundation
import ImageIO
import UniformTypeIdentifiers

/// A picture that passed validation and was scaled and re-encoded without metadata.
public struct NormalizedArtwork: Equatable, Sendable {
    public let data: Data
    /// `jpg` or `png`.
    public let fileExtension: String
    public let width: Int
    public let height: Int
}

public enum ArtworkImageError: Error, Equatable, Sendable {
    case unreadable          // missing, not a regular file, or not readable
    case empty
    case tooLarge            // more than 8 MiB
    case notAnImage          // no known image signature (text, SVG, HTML, random bytes)
    case unsupportedType     // a real image of a type that is not accepted (GIF, HEIC, TIFF, ...)
    case truncated           // the data ends before the image does
    case dimensionsTooLarge
    case tooSmall
    case decodeFailed
    case encodeFailed
}

/// Every picture that may become artwork goes through here, whatever its source: type sniffed from the
/// bytes (never from a file name), size capped, dimensions read before any decoding, decoded by ImageIO,
/// scaled to fit 600 x 900 (never enlarged) and re-encoded from pixels only, so no EXIF, GPS, XMP, IPTC or
/// embedded text survives.
public enum ArtworkImageNormalizer {
    public static let maximumInputBytes = 8 * 1024 * 1024
    public static let maximumSide = 16_384
    public static let maximumPixels = 40_000_000
    public static let minimumSide = 32
    public static let boxWidth = 600
    public static let boxHeight = 900

    private enum Format { case jpeg, png, webp }

    public static func normalize(fileAt url: URL) throws -> NormalizedArtwork {
        let resolved = url.resolvingSymlinksInPath()
        guard resolved.isFileURL,
              let values = try? resolved.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey]),
              values.isRegularFile == true, let size = values.fileSize else { throw ArtworkImageError.unreadable }
        guard size > 0 else { throw ArtworkImageError.empty }
        guard size <= maximumInputBytes else { throw ArtworkImageError.tooLarge }
        guard let handle = try? FileHandle(forReadingFrom: resolved) else { throw ArtworkImageError.unreadable }
        defer { try? handle.close() }
        guard let data = try? handle.read(upToCount: maximumInputBytes + 1) else { throw ArtworkImageError.unreadable }
        return try normalize(data)
    }

    public static func normalize(_ data: Data) throws -> NormalizedArtwork {
        try normalize(data, boxWidth: boxWidth, boxHeight: boxHeight)
    }

    /// Use a different output tier without changing the input or metadata policy.
    public static func normalize(_ data: Data, boxWidth: Int, boxHeight: Int) throws -> NormalizedArtwork {
        guard boxWidth > 0, boxHeight > 0 else { throw ArtworkImageError.tooSmall }
        guard !data.isEmpty else { throw ArtworkImageError.empty }
        guard data.count <= maximumInputBytes else { throw ArtworkImageError.tooLarge }
        let format = try sniff(data)
        guard isComplete(data, format: format) else { throw ArtworkImageError.truncated }
        return try autoreleasepool { try decodeAndEncode(data, format: format, boxWidth: boxWidth, boxHeight: boxHeight) }
    }

    // MARK: Type and completeness from the bytes

    private static func sniff(_ data: Data) throws -> Format {
        let head = [UInt8](data.prefix(16))
        if head.starts(with: [0xFF, 0xD8, 0xFF]) { return .jpeg }
        if head.starts(with: [0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A]) { return .png }
        if head.count >= 12, head.starts(with: Array("RIFF".utf8)), Array(head[8..<12]) == Array("WEBP".utf8) { return .webp }
        // Real images that are not accepted, so the reason is honest.
        if head.starts(with: Array("GIF8".utf8)) || head.starts(with: [0x42, 0x4D]) || head.starts(with: [0x49, 0x49, 0x2A, 0x00])
            || head.starts(with: [0x4D, 0x4D, 0x00, 0x2A]) || (head.count >= 12 && Array(head[4..<8]) == Array("ftyp".utf8)) {
            throw ArtworkImageError.unsupportedType
        }
        throw ArtworkImageError.notAnImage
    }

    private static func isComplete(_ data: Data, format: Format) -> Bool {
        let bytes = [UInt8](data)
        switch format {
        case .jpeg:
            // End-of-image marker, allowing a little padding after it.
            let tail = bytes.suffix(64)
            guard tail.count >= 2 else { return false }
            for index in 0..<(tail.count - 1) where tail[tail.startIndex + index] == 0xFF && tail[tail.startIndex + index + 1] == 0xD9 { return true }
            return false
        case .png:
            let tail = bytes.suffix(24)
            return Array(tail).containsSequence(Array("IEND".utf8))
        case .webp:
            guard bytes.count >= 12 else { return false }
            let declared = Int(bytes[4]) | Int(bytes[5]) << 8 | Int(bytes[6]) << 16 | Int(bytes[7]) << 24
            return declared + 8 <= bytes.count
        }
    }

    // MARK: Decode, scale, encode

    private static func decodeAndEncode(_ data: Data, format: Format, boxWidth: Int, boxHeight: Int) throws -> NormalizedArtwork {
        let options: [CFString: Any] = [kCGImageSourceShouldCache: false, kCGImageSourceShouldAllowFloat: false]
        guard let source = CGImageSourceCreateWithData(data as CFData, options as CFDictionary), CGImageSourceGetCount(source) >= 1 else {
            throw ArtworkImageError.decodeFailed
        }
        // The container type that ImageIO sees must match what the bytes claimed.
        let expected: UTType
        switch format {
        case .jpeg: expected = .jpeg
        case .png: expected = .png
        case .webp: expected = .webP
        }
        guard let identifier = CGImageSourceGetType(source), UTType(identifier as String) == expected else { throw ArtworkImageError.notAnImage }
        guard let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              var width = (properties[kCGImagePropertyPixelWidth] as? NSNumber)?.intValue,
              var height = (properties[kCGImagePropertyPixelHeight] as? NSNumber)?.intValue, width > 0, height > 0 else {
            throw ArtworkImageError.decodeFailed
        }
        // Dimensions are checked before a single pixel is decoded.
        guard width <= maximumSide, height <= maximumSide, width * height <= maximumPixels else { throw ArtworkImageError.dimensionsTooLarge }
        guard min(width, height) >= minimumSide else { throw ArtworkImageError.tooSmall }
        let orientation = (properties[kCGImagePropertyOrientation] as? NSNumber)?.intValue ?? 1
        if orientation >= 5 && orientation <= 8 { swap(&width, &height) }
        let scale = min(1, Double(boxWidth) / Double(width), Double(boxHeight) / Double(height))
        let longest = max(1, Int((Double(max(width, height)) * scale).rounded()))
        let thumbnailOptions: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceThumbnailMaxPixelSize: longest
        ]
        guard let image = CGImageSourceCreateThumbnailAtIndex(source, 0, thumbnailOptions as CFDictionary) else { throw ArtworkImageError.decodeFailed }
        // A decode that stopped early leaves the source incomplete.
        guard CGImageSourceGetStatusAtIndex(source, 0) == .statusComplete else { throw ArtworkImageError.truncated }

        let hasAlpha: Bool
        switch image.alphaInfo {
        case .none, .noneSkipFirst, .noneSkipLast: hasAlpha = false
        default: hasAlpha = true
        }
        let type: UTType = hasAlpha ? .png : .jpeg
        let output = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(output, type.identifier as CFString, 1, nil) else { throw ArtworkImageError.encodeFailed }
        // No properties dictionary: only pixels are written.
        let encodeOptions: [CFString: Any] = hasAlpha ? [:] : [kCGImageDestinationLossyCompressionQuality: 0.85]
        CGImageDestinationAddImage(destination, image, encodeOptions as CFDictionary)
        guard CGImageDestinationFinalize(destination), output.length > 0, output.length <= maximumInputBytes else { throw ArtworkImageError.encodeFailed }
        return NormalizedArtwork(data: output as Data, fileExtension: hasAlpha ? "png" : "jpg", width: image.width, height: image.height)
    }
}

private extension Array where Element == UInt8 {
    func containsSequence(_ needle: [UInt8]) -> Bool {
        guard !needle.isEmpty, count >= needle.count else { return false }
        for start in 0...(count - needle.count) where Array(self[start..<(start + needle.count)]) == needle { return true }
        return false
    }
}
