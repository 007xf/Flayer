import Foundation
@testable import Flayer

/// Virtual time for the poster queue and clients: `sleep` moves the clock, nothing really waits.
final class FakeArtworkClock: ArtworkClock, @unchecked Sendable {
    private let lock = NSLock()
    private var current: Date
    private var slept: [Date] = []

    init(_ start: Date = Date(timeIntervalSince1970: 1_800_000_000)) { current = start }

    func now() -> Date { lock.lock(); defer { lock.unlock() }; return current }
    var sleeps: [Date] { lock.lock(); defer { lock.unlock() }; return slept }

    func sleep(until date: Date) async throws {
        lock.lock(); slept.append(date); current = max(current, date); lock.unlock()
    }

    func advance(seconds: TimeInterval) { lock.lock(); current = current.addingTimeInterval(seconds); lock.unlock() }
    func advance(days: Double) { advance(seconds: days * 86_400) }
}

/// Answers the three services from synthetic catalogs with invented titles and records every request it sees.
final class FakeArtworkTransport: ArtworkTransport, @unchecked Sendable {
    struct Router {
        var bangumi: [[String: Any]] = []
        var tvmaze: [[String: Any]] = []
        var tmdbMovies: [[String: Any]] = []
        var tmdbShows: [[String: Any]] = []
        /// The poster sizes of the TMDB configuration (nil: the configuration request fails).
        var tmdbPosterSizes: [String]? = ["w92", "w154", "w185", "w342", "w500", "w780", "original"]
        /// A status for every API request of a service (images are answered normally).
        var statuses: [ArtworkService: Int] = [:]
        var retryAfter: [ArtworkService: String] = [:]
        var imageStatus = 200
        var imageData = ArtworkTestSupport.jpeg(width: 500, height: 750, seed: 5)
    }

    private let lock = NSLock()
    private var router: Router
    private var log: [ArtworkHTTPRequest] = []
    var onSend: (@Sendable (ArtworkHTTPRequest) async throws -> Void)?

    init(_ router: Router = Router()) { self.router = router }

    var requests: [ArtworkHTTPRequest] { lock.lock(); defer { lock.unlock() }; return log }
    func requests(for service: ArtworkService) -> [ArtworkHTTPRequest] { requests.filter { $0.service == service } }
    func update(_ change: (inout Router) -> Void) { lock.lock(); change(&router); lock.unlock() }
    var count: Int { requests.count }

    static func json(_ object: Any) -> Data { (try? JSONSerialization.data(withJSONObject: object)) ?? Data() }

    func send(_ request: ArtworkHTTPRequest) async throws -> ArtworkHTTPResponse {
        lock.lock(); log.append(request); let router = self.router; lock.unlock()
        try await onSend?(request)
        if request.isImage { return ArtworkHTTPResponse(status: router.imageStatus, body: router.imageStatus == 200 ? router.imageData : Data()) }
        if let status = router.statuses[request.service] {
            return ArtworkHTTPResponse(status: status, body: Data(), retryAfter: router.retryAfter[request.service])
        }
        switch (request.service, request.url.path) {
        case (.bangumi, "/v0/search/subjects"):
            return ArtworkHTTPResponse(status: 200, body: Self.json(["total": router.bangumi.count, "data": router.bangumi]))
        case (.tvmaze, "/search/shows"):
            return ArtworkHTTPResponse(status: 200, body: Self.json(router.tvmaze))
        case (.tmdb, "/3/search/movie"):
            return ArtworkHTTPResponse(status: 200, body: Self.json(["page": 1, "results": router.tmdbMovies]))
        case (.tmdb, "/3/search/tv"):
            return ArtworkHTTPResponse(status: 200, body: Self.json(["page": 1, "results": router.tmdbShows]))
        case (.tmdb, "/3/configuration"):
            guard let sizes = router.tmdbPosterSizes else { return ArtworkHTTPResponse(status: 500) }
            return ArtworkHTTPResponse(status: 200, body: Self.json(["images": ["secure_base_url": "https://image.tmdb.org/t/p/", "poster_sizes": sizes]]))
        default:
            return ArtworkHTTPResponse(status: 404)
        }
    }
}

/// Synthetic rows in the shape of each service's answer. Titles are invented.
enum OnlineFixtures {
    static func bangumiRow(id: Int, name: String, nameCN: String = "", date: String = "", type: Int = 2, platform: String = "TV",
                           image: String? = "https://lain.bgm.tv/pic/cover/l/aa/bb/1.jpg", nsfw: Bool = false) -> [String: Any] {
        var row: [String: Any] = ["id": id, "name": name, "name_cn": nameCN, "date": date, "type": type, "platform": platform, "nsfw": nsfw]
        row["images"] = image.map { ["large": $0, "common": $0, "medium": $0] } ?? [String: String]()
        return row
    }

    static func tvmazeRow(id: Int, name: String, premiered: String? = nil, image: String? = "https://static.tvmaze.com/uploads/images/original_untouched/1/1.jpg") -> [String: Any] {
        var show: [String: Any] = ["id": id, "name": name]
        if let premiered { show["premiered"] = premiered }
        if let image { show["image"] = ["medium": image, "original": image] }
        return ["score": 1.0, "show": show]
    }

    static func tmdbMovie(id: Int, title: String, original: String? = nil, date: String? = nil, poster: String? = "/p\(1).jpg", adult: Bool = false) -> [String: Any] {
        var row: [String: Any] = ["id": id, "title": title, "original_title": original ?? title, "adult": adult]
        if let date { row["release_date"] = date }
        if let poster { row["poster_path"] = poster }
        return row
    }

    static func tmdbShow(id: Int, name: String, original: String? = nil, date: String? = nil, poster: String? = "/s1.jpg") -> [String: Any] {
        var row: [String: Any] = ["id": id, "name": name, "original_name": original ?? name]
        if let date { row["first_air_date"] = date }
        if let poster { row["poster_path"] = poster }
        return row
    }

    /// A key-shaped value built at run time: no such literal in the tree.
    static let key = String(repeating: "0123456789abcdef", count: 2)
    static let otherKey = String(repeating: "fedcba9876543210", count: 2)
}

/// A secret store that counts its calls. The real Keychain store is never used by a test.
final class RecordingCredentials: TranslationCredentialStoring, @unchecked Sendable {
    private let lock = NSLock()
    private var tokens: [String: String]
    private(set) var reads = 0
    private(set) var writes = 0

    init(_ tokens: [String: String] = [:]) { self.tokens = tokens }

    func token(for account: String) throws -> String? {
        lock.lock(); defer { lock.unlock() }
        reads += 1
        return tokens[account]
    }

    func setToken(_ token: String?, for account: String) throws {
        lock.lock(); defer { lock.unlock() }
        writes += 1
        tokens[account] = token
    }
}

extension MetadataKeyLookup {
    /// A lookup over fake stores: `saved` in the Keychain stand-in, `builtIn` as the content of the bundle resource.
    static func fake(saved: String? = nil, builtIn: String? = nil, store: RecordingCredentials? = nil, isolated: Bool = false) -> MetadataKeyLookup {
        let credentials = store ?? RecordingCredentials(saved.map { [MetadataKeyLookup.tmdbAccount: $0] } ?? [:])
        let data = builtIn.flatMap { try? JSONSerialization.data(withJSONObject: ["format": 1, "tmdb": $0]) }
        return MetadataKeyLookup(store: MetadataCredentialStore(credentials), bundleResource: { data }, isolated: isolated)
    }
}

extension OnlineArtworkService {
    static func fake(transport: any ArtworkTransport, clock: FakeArtworkClock, keys: MetadataKeyLookup = .fake(), isSwitchOn: @escaping @Sendable () -> Bool = { true },
                     isolated: Bool = false) -> OnlineArtworkService {
        OnlineArtworkService(transport: transport, clock: clock, keys: keys, isSwitchOn: isSwitchOn, isolated: isolated)
    }
}
