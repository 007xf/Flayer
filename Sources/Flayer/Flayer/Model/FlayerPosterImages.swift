import AppKit
import ImageIO

/// A decoded poster, handed from a background task to the main actor. `CGImage` is immutable.
struct DecodedPoster: @unchecked Sendable {
    let image: CGImage
    /// Bytes the decoded bitmap occupies.
    var cost: Int { image.bytesPerRow * image.height }
}

/// Decoding of poster files at the pixel size a view asks for. Stored posters are at most 600 x 900; a tile of 162 pt on a 2x
/// screen needs 324 x 486, so decoding at that size keeps the memory of a whole wall small.
enum PosterDecoder {
    /// The longest side to ask ImageIO for so that a picture drawn aspect-fill into a 2:3 box `pixelWidth` wide keeps every pixel
    /// it can show and no more: a portrait picture is cut to `pixelWidth` x 1.5 `pixelWidth`, a landscape one to the same height
    /// (the sides are cropped by the view). A picture is never enlarged.
    static func maximumPixelSize(imageWidth: Int, imageHeight: Int, pixelWidth: Int) -> Int {
        let target = Double(max(pixelWidth, 1))
        guard imageWidth > 0, imageHeight > 0 else { return Int((target * 1.5).rounded(.up)) }
        let width = Double(imageWidth), height = Double(imageHeight)
        let scale = max(target / width, target * 1.5 / height)
        let longest = max(width, height)
        // The small tolerance keeps 486.00000000000006 from becoming 487.
        return scale >= 1 ? Int(longest) : max(1, Int((longest * scale - 1e-6).rounded(.up)))
    }

    nonisolated static func decode(fileAt url: URL, pixelWidth: Int) -> DecodedPoster? {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, [kCGImageSourceShouldCache: false] as CFDictionary) else { return nil }
        return decode(source, pixelWidth: pixelWidth)
    }

    nonisolated static func decode(data: Data, pixelWidth: Int) -> DecodedPoster? {
        guard let source = CGImageSourceCreateWithData(data as CFData, [kCGImageSourceShouldCache: false] as CFDictionary) else { return nil }
        return decode(source, pixelWidth: pixelWidth)
    }

    private nonisolated static func decode(_ source: CGImageSource, pixelWidth: Int) -> DecodedPoster? {
        guard let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = (properties[kCGImagePropertyPixelWidth] as? NSNumber)?.intValue,
              let height = (properties[kCGImagePropertyPixelHeight] as? NSNumber)?.intValue, width > 0, height > 0 else { return nil }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceThumbnailMaxPixelSize: maximumPixelSize(imageWidth: width, imageHeight: height, pixelWidth: pixelWidth),
        ]
        guard let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else { return nil }
        return DecodedPoster(image: image)
    }
}

/// What a decoded poster is cached under: the poster file (a new file name every time a poster is written, so a replaced
/// poster is a new entry) and the pixel width it was decoded at.
struct PosterImageKey: Hashable, Sendable {
    let path: String
    let pixelWidth: Int
    var cacheGeneration: Int? = nil
}

/// Decoded posters in memory, least recently used out first once the bytes of the bitmaps pass the limit. A picture larger
/// than the whole limit is handed out but not kept.
@MainActor
final class PosterImageCache {
    private struct Entry {
        let image: NSImage
        let cost: Int
        var tick: Int
    }

    let byteLimit: Int
    private(set) var totalBytes = 0
    private var entries: [PosterImageKey: Entry] = [:]
    private var tick = 0

    init(byteLimit: Int) { self.byteLimit = max(1, byteLimit) }

    var count: Int { entries.count }

    func image(for key: PosterImageKey) -> NSImage? {
        guard var entry = entries[key] else { return nil }
        tick += 1
        entry.tick = tick
        entries[key] = entry
        return entry.image
    }

    func insert(_ image: NSImage, cost: Int, for key: PosterImageKey) {
        guard cost <= byteLimit else { return }
        if let old = entries[key] { totalBytes -= old.cost }
        tick += 1
        entries[key] = Entry(image: image, cost: cost, tick: tick)
        totalBytes += cost
        while totalBytes > byteLimit, let oldest = entries.min(by: { $0.value.tick < $1.value.tick }) {
            totalBytes -= oldest.value.cost
            entries[oldest.key] = nil
        }
    }

    func removeAll() {
        entries.removeAll()
        totalBytes = 0
    }
}
