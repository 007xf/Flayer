import AppKit
import ImageIO

/// The posters of the 影视 page. They are fetched from the address a source gave, kept in memory only (never on disk: the session has no
/// URL cache, no cookies and no credential storage) and dropped when the page goes away. Each picture is decoded down to the size the
/// grid needs, off the main actor.
@MainActor
final class VodPosterCache {
    typealias DataFetcher = @Sendable (URLRequest) async -> Data?

    static let shared = VodPosterCache()

    /// A poster larger than this is refused.
    static let maximumBytes = 3 * 1024 * 1024
    static let timeout: TimeInterval = 10
    /// The longest side of a decoded poster: a card at 2x.
    static let maximumPixel = 486

    private struct InFlight {
        let token: UUID
        let task: Task<NSImage?, Never>
    }

    private let images: NSCache<NSURL, NSImage>
    private(set) var cachedURLs: Set<URL> = []
    private var insertionsSincePruning = 0
    private var inFlight: [URL: InFlight] = [:]
    private var generation: UInt64 = 0
    private let fetcher: DataFetcher

    /// 240 posters are four pages of the wall: with room for fewer, a way back through it fetches them again. The bytes hold as many up to 5:7
    /// (2:3 needs 144 MiB) and stop wider pictures.
    init(countLimit: Int = 240, totalCostLimit: Int = 160 * 1024 * 1024, images: NSCache<NSURL, NSImage> = .init(),
         fetcher: @escaping DataFetcher = VodPosterCache.defaultFetchData) {
        self.images = images
        images.countLimit = countLimit
        images.totalCostLimit = totalCostLimit
        self.fetcher = fetcher
    }

    /// Only plain http(s) addresses with a host are fetched; the client's own parser has already refused credentials.
    nonisolated static func isLoadable(_ url: URL) -> Bool {
        guard let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https" else { return false }
        return !(url.host ?? "").isEmpty && url.user == nil && url.password == nil
    }

    /// Whether a poster is on its way (read-only state for deterministic tests).
    var isLoading: Bool { !inFlight.isEmpty }

    /// The poster if it is here already. Nothing is fetched for it.
    func held(_ url: URL) -> NSImage? { images.object(forKey: url as NSURL) }

    /// The decoded poster, or nil when not permitted, the address is refused, removed, the transfer fails or the bytes are not a picture.
    func image(for url: URL, permitted: @escaping @MainActor () -> Bool = { true }) async -> NSImage? {
        guard !Task.isCancelled, permitted(), Self.isLoadable(url) else { return nil }
        if let cached = images.object(forKey: url as NSURL) { return cached }
        let entry: InFlight
        if let running = inFlight[url] {
            entry = running
        } else {
            let token = UUID()
            let startGeneration = generation
            let fetcher = self.fetcher
            let task = Task<NSImage?, Never> { [weak self] in
                guard !Task.isCancelled, permitted() else {
                    if let self, self.inFlight[url]?.token == token { self.inFlight.removeValue(forKey: url) }
                    return nil
                }
                let decoded = await Self.fetch(url, fetcher: fetcher)
                guard let self, self.generation == startGeneration,
                      self.inFlight[url]?.token == token else { return nil }
                self.inFlight.removeValue(forKey: url)
                guard !Task.isCancelled, permitted() else { return nil }
                if let decoded {
                    self.images.setObject(decoded.image, forKey: url as NSURL, cost: decoded.cost)
                    self.cachedURLs.insert(url)
                    // NSCache doesn't enumerate evictions. Sweep even when a small byte budget
                    // evicts the same URL repeatedly or the count limit is disabled.
                    self.insertionsSincePruning += 1
                    let interval = self.images.countLimit > 0 ? min(self.images.countLimit, 240) : 240
                    if self.insertionsSincePruning >= interval {
                        self.cachedURLs = self.cachedURLs.filter { self.images.object(forKey: $0 as NSURL) != nil }
                        self.insertionsSincePruning = 0
                    }
                }
                return decoded?.image
            }
            let created = InFlight(token: token, task: task)
            inFlight[url] = created
            entry = created
        }
        let image = await entry.task.value
        guard !Task.isCancelled, permitted() else { return nil }
        return image
    }

    /// Forgets matching cached pictures and cancels matching in-flight fetches without disturbing other addresses.
    func remove(where predicate: (URL) -> Bool) {
        cachedURLs = cachedURLs.filter { url in
            if predicate(url) { images.removeObject(forKey: url as NSURL); return false }
            return images.object(forKey: url as NSURL) != nil
        }
        for (url, entry) in inFlight where predicate(url) {
            inFlight.removeValue(forKey: url)
            entry.task.cancel()
        }
    }

    /// Forgets every picture and cancels what is on its way.
    func removeAll() {
        generation &+= 1
        images.removeAllObjects()
        cachedURLs.removeAll()
        insertionsSincePruning = 0
        for entry in inFlight.values { entry.task.cancel() }
        inFlight.removeAll()
    }

    nonisolated static func defaultFetchData(_ request: URLRequest) async -> Data? {
        let transfer = BoundedHTTPTransfer(configuration: BoundedHTTPTransfer.hardenedConfiguration(timeout: timeout),
                                           maximumBytes: maximumBytes, redirects: .sameOrigin(maximum: 3))
        guard let response = try? await transfer.run(request), (200...299).contains(response.http.statusCode) else { return nil }
        return response.data
    }

    private typealias DecodedImage = (image: NSImage, cost: Int)

    nonisolated private static func fetch(_ url: URL, fetcher: DataFetcher) async -> DecodedImage? {
        guard !Task.isCancelled else { return nil }
        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        request.httpShouldHandleCookies = false
        request.cachePolicy = .reloadIgnoringLocalCacheData
        request.setValue(VodCMSClient.defaultUserAgent, forHTTPHeaderField: "User-Agent")
        guard let data = await fetcher(request), !Task.isCancelled else { return nil }
        return decodeWithCost(data, maximumPixel: maximumPixel)
    }

    /// The picture in `data`, scaled so that its longest side is at most `maximumPixel`; nil when the bytes are not an image.
    nonisolated static func decode(_ data: Data, maximumPixel: Int) -> NSImage? {
        decodeWithCost(data, maximumPixel: maximumPixel)?.image
    }

    nonisolated private static func decodeWithCost(_ data: Data, maximumPixel: Int) -> DecodedImage? {
        let options: [CFString: Any] = [kCGImageSourceShouldCache: false]
        guard !data.isEmpty, let source = CGImageSourceCreateWithData(data as CFData, options as CFDictionary) else { return nil }
        let thumbnail: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceThumbnailMaxPixelSize: max(1, maximumPixel),
        ]
        guard let cgImage = CGImageSourceCreateThumbnailAtIndex(source, 0, thumbnail as CFDictionary) else { return nil }
        return (NSImage(cgImage: cgImage, size: NSSize(width: cgImage.width, height: cgImage.height)),
                cgImage.bytesPerRow * cgImage.height)
    }
}
