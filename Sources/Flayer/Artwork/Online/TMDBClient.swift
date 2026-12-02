import Foundation

/// TMDB v3 (api.themoviedb.org; pictures from image.tmdb.org). Present only when a key exists (see `MetadataKeyLookup`).
///
/// A lookup is a movie and/or TV search with `language=zh-CN` and `include_adult=false`, without a year (the year rule is applied to the answer),
/// and the poster address is built from the service's own image configuration (`w500`, or the nearest size it lists; if
/// the configuration cannot be read, `https://image.tmdb.org/t/p/` and `w500`). The key travels only in the query of
/// the request to the API host. A 401 turns the client off for the rest of its life without any message: later lookups
/// throw `unavailable` at once and send nothing.
public final class TMDBClient: OnlineArtworkClient, OnlineArtworkMatchGating, @unchecked Sendable {
    public let service = ArtworkService.tmdb
    public let queue: ArtworkRequestQueue
    public let clock: any ArtworkClock
    public let userAgent: String
    public let origin: MetadataKeyOrigin
    private let secret: MetadataSecret
    private let lock = NSLock()
    private var disabled = false
    private var imageBase: (base: String, size: String)?

    public static let defaultImageBase = "https://image.tmdb.org/t/p/"
    public static let preferredPosterWidth = 500

    public init(key: ResolvedMetadataKey, queue: ArtworkRequestQueue, clock: any ArtworkClock = SystemArtworkClock(), userAgent: String) {
        self.secret = key.secret
        self.origin = key.origin
        self.queue = queue
        self.clock = clock
        self.userAgent = userAgent
    }

    public var isAvailable: Bool { lock.lock(); defer { lock.unlock() }; return !disabled }

    private func turnOff() { lock.lock(); disabled = true; lock.unlock() }
    private func cachedImageBase() -> (String, String)? { lock.lock(); defer { lock.unlock() }; return imageBase }
    private func setImageBase(_ value: (String, String)) { lock.lock(); imageBase = value; lock.unlock() }

    enum Media { case movie, tv }

    static func media(for kind: MediaKindGuess) -> [Media] {
        switch kind {
        case .film: return [.movie]
        case .series: return [.tv]
        case .anime, .unknown: return [.tv, .movie]
        }
    }

    /// The search address of a kind of media. The key is part of it; nothing outside this file prints an address.
    func searchURL(_ media: Media, title: String) -> URL? {
        var items: [(String, String)] = [("query", Self.cleanedTitle(title)), ("language", "zh-CN"), ("include_adult", "false")]
        items.append(("api_key", secret.reveal()))
        return ArtworkURL.make(host: service.apiHost, path: media == .movie ? "/3/search/movie" : "/3/search/tv", query: items)
    }

    private func send(_ url: URL, maySend: (@Sendable () async -> Bool)? = nil) async throws -> Any {
        do { return try await fetchJSON(url, maySend: maySend) } catch ArtworkOnlineError.unauthorized {
            turnOff()
            throw ArtworkOnlineError.unavailable
        }
    }

    func detailCacheDataIsSafe(_ data: Data) -> Bool { data.range(of: Data(secret.reveal().utf8)) == nil }

    /// Searches TMDB v3 with `query`, `language`, optional `page`, `include_adult=false`, and the v3 key confined to the API request.
    func detailSearchJSON(path: String, query: String, language: String, page: Int = 1,
                          maySend: @escaping @Sendable () async -> Bool) async throws -> [String: Any]? {
        guard isAvailable else { throw ArtworkOnlineError.unavailable }
        var items: [(String, String)] = [("query", query), ("language", language), ("include_adult", "false")]
        if page > 1 { items.append(("page", String(page))) }
        items.append(("api_key", secret.reveal()))
        guard let url = ArtworkURL.make(
            host: service.apiHost,
            path: path,
            query: items
        ) else {
            throw ArtworkOnlineError.badResponse
        }
        do {
            let request = ArtworkHTTPRequest(service: service, url: url, headers: ["User-Agent": userAgent, "Accept": "application/json"],
                                             followsRedirects: false)
            let response = try await queue.send(request, maySend: maySend)
            guard detailCacheDataIsSafe(response.body), let result = ArtworkJSON.root(response.body) as? [String: Any] else {
                throw ArtworkOnlineError.badResponse
            }
            return result
        } catch ArtworkOnlineError.http(404) {
            return nil
        } catch ArtworkOnlineError.unauthorized {
            turnOff()
            throw ArtworkOnlineError.unavailable
        } catch let error as ArtworkOnlineError {
            throw error
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            throw ArtworkOnlineError.network
        }
    }

    /// The existing v3 key is confined to the exact TMDB API request. Errors from an injected transport may carry URLs,
    /// so callers of the detail service get only the artwork error vocabulary.
    func detailJSON(path: String, language: String, maySend: @escaping @Sendable () async -> Bool) async throws -> [String: Any]? {
        guard isAvailable else { throw ArtworkOnlineError.unavailable }
        guard let url = ArtworkURL.make(host: service.apiHost, path: path, query: [("language", language), ("api_key", secret.reveal())]) else {
            throw ArtworkOnlineError.badResponse
        }
        do {
            let request = ArtworkHTTPRequest(service: service, url: url, headers: ["User-Agent": userAgent, "Accept": "application/json"],
                                             followsRedirects: false)
            let response = try await queue.send(request, maySend: maySend)
            guard detailCacheDataIsSafe(response.body), let result = ArtworkJSON.root(response.body) as? [String: Any] else {
                throw ArtworkOnlineError.badResponse
            }
            return result
        } catch ArtworkOnlineError.http(404) {
            return nil
        } catch ArtworkOnlineError.unauthorized {
            turnOff()
            throw ArtworkOnlineError.unavailable
        } catch let error as ArtworkOnlineError {
            throw error
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            throw ArtworkOnlineError.network
        }
    }

    public func match(for query: ArtworkQuery) async throws -> ArtworkMatch? {
        try await match(for: query, maySend: nil)
    }

    func match(for query: ArtworkQuery, maySend: (@Sendable () async -> Bool)?) async throws -> ArtworkMatch? {
        guard isAvailable else { throw ArtworkOnlineError.unavailable }
        guard !Self.cleanedTitle(query).isEmpty else { return nil }
        // Title first, then the alternate title; for each, the media of the kind. The year is not sent: a server-side year filter
        // finds nothing when the file's year is off by one, so the rule of `ArtworkTitleMatcher` is applied here to the answer.
        for title in query.titles where !Self.cleanedTitle(title).isEmpty {
            for media in Self.media(for: query.kind) {
                guard let url = searchURL(media, title: title) else { continue }
                guard let object = try await send(url, maySend: maySend) as? [String: Any], let rows = object["results"] as? [Any] else { throw ArtworkOnlineError.badResponse }
                guard let chosen = Self.choose(from: rows, for: query, media: media) else { continue }
                let (base, size) = try await posterBase(maySend: maySend)
                guard let url = ArtworkNetworkPolicy.imageURL(from: base + size + chosen.path, service: service) else { continue }
                return ArtworkMatch(provider: service.rawValue, providerID: chosen.id, title: chosen.title, year: chosen.year, imageURL: url, similarity: chosen.similarity,
                                    contentFacts: chosen.contentFacts)
            }
        }
        return nil
    }

    /// What the service's search answers, for the match dialog: the same requests as `match`, without the confidence rule (adult
    /// entries and entries without a poster are still left out).
    public func candidates(for query: ArtworkQuery) async throws -> [ArtworkSearchCandidate] {
        guard isAvailable else { throw ArtworkOnlineError.unavailable }
        guard !Self.cleanedTitle(query).isEmpty else { return [] }
        var list: [ArtworkSearchCandidate] = []
        for title in query.titles where !Self.cleanedTitle(title).isEmpty {
            for media in Self.media(for: query.kind) {
                guard let url = searchURL(media, title: title) else { continue }
                guard let object = try await send(url) as? [String: Any], let rows = object["results"] as? [Any] else { throw ArtworkOnlineError.badResponse }
                let found = Self.candidateRows(from: rows, media: media)
                if found.isEmpty { continue }
                let (base, size) = try await posterBase()
                for row in found {
                    guard let poster = ArtworkNetworkPolicy.imageURL(from: base + size + row.path, service: service) else { continue }
                    list.append(ArtworkSearchCandidate(service: service, providerID: row.id, title: row.title, year: row.year, kind: media == .movie ? .film : .series, posterURL: poster,
                                                   contentFacts: row.contentFacts))
                    if list.count == ArtworkCandidateLimit.perService { return list }
                }
            }
            if !list.isEmpty { return list }
        }
        return list
    }

    static func candidateRows(from rows: [Any], media: Media) -> [Chosen] {
        var list: [Chosen] = []
        for case let row as [String: Any] in rows {
            guard let id = ArtworkJSON.int(row["id"]), ArtworkJSON.bool(row["adult"]) != true, let path = ArtworkJSON.string(row["poster_path"]), validPosterPath(path) else { continue }
            let titleKey = media == .movie ? "title" : "name", originalKey = media == .movie ? "original_title" : "original_name"
            guard let name = [ArtworkJSON.string(row[titleKey]), ArtworkJSON.string(row[originalKey])].compactMap({ $0 }).first else { continue }
            list.append(Chosen(id: String(id), title: name, year: ArtworkJSON.year(row[media == .movie ? "release_date" : "first_air_date"]), path: path, similarity: 0,
                               contentFacts: PosterContentFacts(media: media == .movie ? .movie : .tv, genreIDs: PosterContentFacts.genreIDs(from: row["genre_ids"]))))
        }
        return list
    }

    /// `contentFacts`: the movie / tv flag and the `genre_ids` of the answer row, read from the response that was already received.
    struct Chosen { var id: String; var title: String; var year: Int?; var path: String; var similarity: Double; var contentFacts: PosterContentFacts? = nil }

    /// Reads the rows defensively and applies the confidence rule; adult entries are never used.
    static func choose(from rows: [Any], for query: ArtworkQuery, media: Media) -> Chosen? {
        var candidates: [ArtworkCandidate] = []
        var details: [String: (title: String, path: String, facts: PosterContentFacts)] = [:]
        for case let row as [String: Any] in rows {
            guard let id = ArtworkJSON.int(row["id"]), ArtworkJSON.bool(row["adult"]) != true, let path = ArtworkJSON.string(row["poster_path"]), validPosterPath(path) else { continue }
            let titleKey = media == .movie ? "title" : "name", originalKey = media == .movie ? "original_title" : "original_name"
            let names = [ArtworkJSON.string(row[titleKey]), ArtworkJSON.string(row[originalKey])].compactMap { $0 }
            guard !names.isEmpty else { continue }
            let year = ArtworkJSON.year(row[media == .movie ? "release_date" : "first_air_date"])
            candidates.append(ArtworkCandidate(providerID: String(id), names: names, year: year, imageText: path, kindMatches: true, isSeries: media == .tv))
            details[String(id)] = (names[0], path, PosterContentFacts(media: media == .movie ? .movie : .tv, genreIDs: PosterContentFacts.genreIDs(from: row["genre_ids"])))
        }
        guard let best = ArtworkTitleMatcher.best(for: query, among: candidates), let detail = details[best.candidate.providerID] else { return nil }
        return Chosen(id: best.candidate.providerID, title: detail.title, year: best.candidate.year, path: detail.path, similarity: best.similarity, contentFacts: detail.facts)
    }

    /// `/abc123.jpg`: a slash and plain file-name characters, nothing that could change the address.
    static func validPosterPath(_ path: String) -> Bool {
        guard path.hasPrefix("/"), path.count <= 200, !path.contains("..") else { return false }
        return path.utf8.dropFirst().allSatisfy { ($0 >= 0x30 && $0 <= 0x39) || ($0 >= 0x41 && $0 <= 0x5A) || ($0 >= 0x61 && $0 <= 0x7A) || $0 == 0x2E || $0 == 0x5F || $0 == 0x2D || $0 == 0x2F }
    }

    /// The poster size nearest to `preferredPosterWidth` among `wNNN` entries (`original` is not a candidate).
    static func nearestPosterSize(_ sizes: [String]) -> String {
        let widths = sizes.compactMap { size -> (String, Int)? in
            guard size.hasPrefix("w"), let width = Int(size.dropFirst()) else { return nil }
            return (size, width)
        }
        return widths.min { abs($0.1 - preferredPosterWidth) < abs($1.1 - preferredPosterWidth) }?.0 ?? "w500"
    }

    /// The service's own picture address and size, asked once per client; the defaults when it cannot be read.
    private func posterBase(maySend: (@Sendable () async -> Bool)? = nil) async throws -> (String, String) {
        if let cached = cachedImageBase() { return cached }
        var result = (Self.defaultImageBase, "w500")
        if let url = ArtworkURL.make(host: service.apiHost, path: "/3/configuration", query: [("api_key", secret.reveal())]) {
            do {
                if let object = try await send(url, maySend: maySend) as? [String: Any], let images = object["images"] as? [String: Any],
                   let base = ArtworkJSON.string(images["secure_base_url"]), base.hasSuffix("/"),
                   ArtworkNetworkPolicy.imageURL(from: base, service: service) != nil {
                    let sizes = (images["poster_sizes"] as? [Any])?.compactMap { ArtworkJSON.string($0) } ?? []
                    result = (base, sizes.isEmpty ? "w500" : Self.nearestPosterSize(sizes))
                }
            } catch ArtworkOnlineError.disabled { throw ArtworkOnlineError.disabled }
            catch ArtworkOnlineError.unavailable { throw ArtworkOnlineError.unavailable }
            catch is CancellationError { throw CancellationError() }
            catch { /* the defaults */ }
        }
        setImageBase(result)
        return result
    }
}
