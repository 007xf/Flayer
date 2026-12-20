import AppKit
import ImageIO

/// The posters of the 影视 page. They are fetched from the address a source gave, kept in memory only (never on disk: the session has no
/// URL cache, no cookies and no credential storage) and dropped when the page goes away. Each picture is decoded down to the size the
/// grid needs, off the main actor.
@MainActor
final class VodPosterCache {
    static let shared = VodPosterCache()

    /// A poster larger than this is refused.
    static let maximumBytes = 3 * 1024 * 1024
    static let timeout: TimeInterval = 10
    /// The longest side of a decoded poster: a card at 2x.
    static let maximumPixel = 486

    private let images = NSCache<NSURL, NSImage>()
    private var inFlight: [URL: Task<NSImage?, Never>] = [:]

    init(countLimit: Int = 240) { images.countLimit = countLimit }

    /// Only plain http(s) addresses with a host are fetched; the client's own parser has already refused credentials.
    nonisolated static func isLoadable(_ url: URL) -> Bool {
        guard let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https" else { return false }
        return !(url.host ?? "").isEmpty && url.user == nil && url.password == nil
    }

    /// The decoded poster, or nil when the address is refused, the transfer fails or the bytes are not a picture.
    func image(for url: URL) async -> NSImage? {
        if let cached = images.object(forKey: url as NSURL) { return cached }
        guard Self.isLoadable(url) else { return nil }
        if let running = inFlight[url] { return await running.value }
        let task = Task<NSImage?, Never> { await Self.fetch(url) }
        inFlight[url] = task
        let image = await task.value
        inFlight[url] = nil
        if let image { images.setObject(image, forKey: url as NSURL) }
        return image
    }

    /// Forgets every picture and cancels what is on its way.
    func removeAll() {
        images.removeAllObjects()
        for task in inFlight.values { task.cancel() }
        inFlight.removeAll()
    }

    nonisolated private static func fetch(_ url: URL) async -> NSImage? {
        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        request.httpShouldHandleCookies = false
        request.cachePolicy = .reloadIgnoringLocalCacheData
        request.setValue(VodCMSClient.defaultUserAgent, forHTTPHeaderField: "User-Agent")
        let transfer = BoundedHTTPTransfer(configuration: BoundedHTTPTransfer.hardenedConfiguration(timeout: timeout),
                                           maximumBytes: maximumBytes, redirects: .sameOrigin(maximum: 3))
        guard let response = try? await transfer.run(request), (200...299).contains(response.http.statusCode) else { return nil }
        return decode(response.data, maximumPixel: maximumPixel)
    }

    /// The picture in `data`, scaled so that its longest side is at most `maximumPixel`; nil when the bytes are not an image.
    nonisolated static func decode(_ data: Data, maximumPixel: Int) -> NSImage? {
        let options: [CFString: Any] = [kCGImageSourceShouldCache: false]
        guard !data.isEmpty, let source = CGImageSourceCreateWithData(data as CFData, options as CFDictionary) else { return nil }
        let thumbnail: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceThumbnailMaxPixelSize: max(1, maximumPixel),
        ]
        guard let cgImage = CGImageSourceCreateThumbnailAtIndex(source, 0, thumbnail as CFDictionary) else { return nil }
        return NSImage(cgImage: cgImage, size: NSSize(width: cgImage.width, height: cgImage.height))
    }
}
