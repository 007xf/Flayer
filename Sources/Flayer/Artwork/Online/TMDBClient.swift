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
    private var configStore: ArtworkStore?
    private var configCanWrite: @Sendable () -> Bool = { true }
    private let matchCoalescer = MatchCoalescer()

    private struct MatchFlightKey: Hashable, Sendable {
        let titles: [String]
        let year: Int?
        let kind: MediaKindGuess
        let providerIDs: [String: String]
        let composite: CompositeTitleContext?
        let catalog: Bool
    }

    private actor MatchCoalescer {
        private final class Flight: @unchecked Sendable {
            let id = UUID()
            let token = UUID()
            var task: Task<Void, Never>?
            var waiters: [UUID: CheckedContinuation<ArtworkMatch?, any Error>] = [:]
            var cancelledWaiters: Set<UUID> = []
            var finished = false
            var result: Result<ArtworkMatch?, any Error>?
        }

        private var flights: [MatchFlightKey: Flight] = [:]
        private var promoteAction: @Sendable (UUID, ArtworkRequestQueue) async -> Void = { token, queue in
            await queue.promote(token: token)
        }

        func setPromoteAction(_ action: @escaping @Sendable (UUID, ArtworkRequestQueue) async -> Void) {
            promoteAction = action
        }

        func run(
            key: MatchFlightKey,
            priority: ArtworkRequestPriority,
            queue: ArtworkRequestQueue,
            operation: @escaping @Sendable () async throws -> ArtworkMatch?
        ) async throws -> ArtworkMatch? {
            try Task.checkCancellation()
            let waiterID = UUID()
            let flight: Flight
            let isNewFlight: Bool
            if let existing = flights[key], !existing.finished {
                flight = existing
                isNewFlight = false
            } else {
                flight = Flight()
                flights[key] = flight
                isNewFlight = true
            }
            let token = flight.token
            let promote = promoteAction
            if isNewFlight {
                flight.task = Task {
                    let outcome: Result<ArtworkMatch?, any Error>
                    do {
                        let value = try await ArtworkRequestLane.$priorityToken.withValue(token) {
                            try await ArtworkRequestLane.$current.withValue(priority) {
                                try await operation()
                            }
                        }
                        outcome = .success(value)
                    } catch {
                        outcome = .failure(error)
                    }
                    await self.finish(key: key, flight: flight, outcome: outcome, queue: queue)
                }
            }
            // B3: Register the waiter's continuation BEFORE any `await` (promotion runs asynchronously
            // after registration), and resume/cancel against the captured `flight` object rather than
            // gating on `flights[key]`, so an interactive waiter can never be stranded on an orphaned flight.
            return try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<ArtworkMatch?, any Error>) in
                    if Task.isCancelled || flight.cancelledWaiters.remove(waiterID) != nil {
                        continuation.resume(throwing: CancellationError())
                        if flight.waiters.isEmpty, !flight.finished {
                            flight.task?.cancel()
                            if flights[key]?.id == flight.id {
                                flights[key] = nil
                            }
                            Task { await queue.releasePromotion(token: token) }
                        }
                        return
                    }
                    if flight.finished, let result = flight.result {
                        continuation.resume(with: result)
                        return
                    }
                    flight.waiters[waiterID] = continuation
                    if !isNewFlight, priority == .interactive {
                        Task { await promote(token, queue) }
                    }
                }
            } onCancel: {
                Task { await self.cancelWaiter(waiterID: waiterID, key: key, flight: flight, queue: queue) }
            }
        }

        private func finish(key: MatchFlightKey, flight: Flight, outcome: Result<ArtworkMatch?, any Error>, queue: ArtworkRequestQueue) async {
            if !flight.finished {
                flight.finished = true
                flight.result = outcome
                if flights[key]?.id == flight.id {
                    flights[key] = nil
                }
                let waiters = Array(flight.waiters.values)
                flight.waiters.removeAll()
                for continuation in waiters {
                    continuation.resume(with: outcome)
                }
            }
            await queue.releasePromotion(token: flight.token)
        }

        private func cancelWaiter(waiterID: UUID, key: MatchFlightKey, flight: Flight, queue: ArtworkRequestQueue) async {
            guard !flight.finished else { return }
            if let continuation = flight.waiters.removeValue(forKey: waiterID) {
                continuation.resume(throwing: CancellationError())
            } else {
                flight.cancelledWaiters.insert(waiterID)
            }
            if flight.waiters.isEmpty {
                flight.task?.cancel()
                if flights[key]?.id == flight.id {
                    flights[key] = nil
                }
                await queue.releasePromotion(token: flight.token)
            }
        }
    }

    /// Test seam to gate `queue.promote(token:)` deterministically without sleeps (B3).
    func setMatchPromotionHook(_ hook: @escaping @Sendable (UUID, ArtworkRequestQueue) async -> Void) async {
        await matchCoalescer.setPromoteAction(hook)
    }

    public static let defaultImageBase = "https://image.tmdb.org/t/p/"
    public static let preferredPosterWidth = 500

    public init(key: ResolvedMetadataKey, queue: ArtworkRequestQueue, clock: any ArtworkClock = SystemArtworkClock(), userAgent: String) {
        self.secret = key.secret
        self.origin = key.origin
        self.queue = queue
        self.clock = clock
        self.userAgent = userAgent
    }

    /// Attaches the shared `ArtworkStore` so `/3/configuration` is persisted for 30 days (D5.5).
    func attachConfigStore(_ store: ArtworkStore?, canWrite: @escaping @Sendable () -> Bool = { true }) {
        lock.lock()
        configStore = store
        configCanWrite = canWrite
        lock.unlock()
    }

    public var isAvailable: Bool { lock.lock(); defer { lock.unlock() }; return !disabled }

    private func turnOff() { lock.lock(); disabled = true; lock.unlock() }
    private func cachedImageBase() -> (String, String)? { lock.lock(); defer { lock.unlock() }; return imageBase }
    private func setImageBase(_ value: (String, String)) { lock.lock(); imageBase = value; lock.unlock() }
    private func currentConfigStore() -> (ArtworkStore?, @Sendable () -> Bool) {
        lock.lock(); defer { lock.unlock() }
        return (configStore, configCanWrite)
    }

    enum Media { case movie, tv }

    static func media(for kind: MediaKindGuess) -> [Media] {
        switch kind {
        case .film: return [.movie]
        case .series: return [.tv]
        case .anime, .unknown: return [.tv, .movie]
        }
    }

    /// The search address of a kind of media. The key is part of it; nothing outside this file prints an address.
    func searchURL(_ media: Media, title: String, page: Int = 1) -> URL? {
        var items: [(String, String)] = [("query", Self.cleanedTitle(title)), ("language", "zh-CN"), ("include_adult", "false")]
        if page > 1 { items.append(("page", String(page))) }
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
    func detailJSON(path: String, language: String, extraQuery: [(String, String)] = [],
                    maySend: @escaping @Sendable () async -> Bool) async throws -> [String: Any]? {
        guard isAvailable else { throw ArtworkOnlineError.unavailable }
        var queryItems: [(String, String)] = [("language", language)]
        queryItems.append(contentsOf: extraQuery)
        queryItems.append(("api_key", secret.reveal()))
        guard let url = ArtworkURL.make(host: service.apiHost, path: path, query: queryItems) else {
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
        try await match(for: query, maySend: maySend, catalog: false)
    }

    func match(for query: ArtworkQuery, maySend: (@Sendable () async -> Bool)?, catalog: Bool) async throws -> ArtworkMatch? {
        guard isAvailable else { throw ArtworkOnlineError.unavailable }
        guard !Self.cleanedTitle(query).isEmpty else { return nil }
        if let maySend, !(await maySend()) { throw ArtworkOnlineError.disabled }
        let flightKey = MatchFlightKey(
            titles: query.titles.map { Self.cleanedTitle($0) }.filter { !$0.isEmpty },
            year: query.year,
            kind: query.kind,
            providerIDs: query.providerIDs,
            composite: query.composite, catalog: catalog
        )
        let result = try await matchCoalescer.run(key: flightKey, priority: ArtworkRequestLane.current, queue: queue) {
            if catalog { return try await self.performCatalogMatch(for: query, maySend: maySend) }
            return try await self.performMatch(for: query, maySend: maySend)
        }
        if let maySend, !(await maySend()) { throw ArtworkOnlineError.disabled }
        return result
    }

    /// Uses exactly the normal gated/coalesced search transport; no image/configuration request
    /// occurs before a unique winner has been established across all queried media kinds and aliases.
    private func performCatalogMatch(for query: ArtworkQuery, maySend: (@Sendable () async -> Bool)?) async throws -> ArtworkMatch? {
        var pool = CatalogCandidates(query: query)
        var remaining = 6 // per visible card, across aliases/media kinds; never crawl the provider
        for title in query.titles where !Self.cleanedTitle(title).isEmpty {
            for media in Self.media(for: query.kind) {
                var page = 1, last = 1
                repeat {
                    guard remaining > 0, let url = searchURL(media, title: title, page: page) else { return nil }
                    remaining -= 1
                    guard let object = try await send(url, maySend: maySend) as? [String: Any],
                          let rows = object["results"] as? [Any] else { throw ArtworkOnlineError.badResponse }
                    let reportedPage = ArtworkJSON.int(object["page"]) ?? 1
                    let reportedLast = max(1, ArtworkJSON.int(object["total_pages"]) ?? 1)
                    guard reportedPage == page, reportedLast >= page, reportedLast <= 3,
                          page == 1 || reportedLast == last else { return nil }
                    last = reportedLast
                    pool.add(rows, media: media)
                    page += 1
                } while page <= last
            }
        }
        guard let chosen = pool.winner else { return nil }
        let (base, size) = try await posterBase(maySend: maySend)
        guard let url = ArtworkNetworkPolicy.imageURL(from: base + size + chosen.path, service: service) else { return nil }
        return ArtworkMatch(provider: service.rawValue, providerID: chosen.id, title: chosen.title, year: chosen.year,
                            imageURL: url, similarity: chosen.similarity, contentFacts: chosen.contentFacts,
                            posterPath: chosen.path, backdropPath: chosen.backdropPath, overview: chosen.overview,
                            originalLanguage: chosen.originalLanguage)
    }

    private func performMatch(for query: ArtworkQuery, maySend: (@Sendable () async -> Bool)?) async throws -> ArtworkMatch? {
        guard isAvailable else { throw ArtworkOnlineError.unavailable }
        // Title first, then the alternate title; for each, the media of the kind. The year is not sent: a server-side year filter
        // finds nothing when the file's year is off by one, so the rule of `ArtworkTitleMatcher` is applied here to the answer.
        for title in query.titles where !Self.cleanedTitle(title).isEmpty {
            for media in Self.media(for: query.kind) {
                guard let url = searchURL(media, title: title) else { continue }
                guard let object = try await send(url, maySend: maySend) as? [String: Any], let rows = object["results"] as? [Any] else { throw ArtworkOnlineError.badResponse }
                guard let chosen = Self.choose(from: rows, for: query, media: media) else { continue }
                let (base, size) = try await posterBase(maySend: maySend)
                guard let imageURL = ArtworkNetworkPolicy.imageURL(from: base + size + chosen.path, service: service) else { continue }
                return ArtworkMatch(
                    provider: service.rawValue,
                    providerID: chosen.id,
                    title: chosen.title,
                    year: chosen.year,
                    imageURL: imageURL,
                    similarity: chosen.similarity,
                    contentFacts: chosen.contentFacts,
                    posterPath: chosen.path,
                    backdropPath: chosen.backdropPath,
                    overview: chosen.overview,
                    originalLanguage: chosen.originalLanguage
                )
            }
        }
        return nil
    }

    /// Downloads ONLY the poster image for an already-identified TMDB match from `online_match_cache` (0 search calls, D5.2).
    func poster(forCachedMatch cached: OnlineMatchCacheRecord, maySend: (@Sendable () async -> Bool)? = nil) async throws -> ProviderPoster? {
        guard isAvailable, cached.provider == service.rawValue, !cached.providerID.isEmpty,
              let path = cached.posterPath, !path.isEmpty else { return nil }
        let url: URL?
        if Self.validPosterPath(path) {
            url = TMDBDetailImage(kind: .poster, path: path)?.url
        } else {
            url = ArtworkNetworkPolicy.imageURL(from: path, service: service)
        }
        guard let imageURL = url else { return nil }
        let data: Data
        do { data = try await fetchImage(at: imageURL, maySend: maySend) } catch ArtworkOnlineError.http(404) { return nil }
        return ProviderPoster(
            data: data,
            provider: identifier,
            providerID: cached.providerID,
            expiresAt: clock.now().addingTimeInterval(ArtworkExpiry.tmdb),
            contentFacts: cached.contentFacts,
            title: cached.matchedTitle.isEmpty ? nil : cached.matchedTitle,
            year: cached.matchedYear,
            posterPath: cached.posterPath,
            backdropPath: cached.backdropPath,
            overview: cached.overview,
            originalLanguage: cached.originalLanguage
        )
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
    struct Chosen {
        var id: String
        var title: String
        var year: Int?
        var path: String
        var similarity: Double
        var contentFacts: PosterContentFacts? = nil
        var backdropPath: String? = nil
        var overview: String? = nil
        var originalLanguage: String? = nil
    }

    /// Reads the rows defensively and applies the confidence rule; adult entries are never used.
    static func choose(from rows: [Any], for query: ArtworkQuery, media: Media) -> Chosen? {
        var candidates: [ArtworkCandidate] = []
        var details: [String: (title: String, path: String, facts: PosterContentFacts, backdrop: String?, overview: String?, originalLanguage: String?)] = [:]
        for case let row as [String: Any] in rows {
            guard let id = ArtworkJSON.int(row["id"]), ArtworkJSON.bool(row["adult"]) != true, let path = ArtworkJSON.string(row["poster_path"]), validPosterPath(path) else { continue }
            let titleKey = media == .movie ? "title" : "name", originalKey = media == .movie ? "original_title" : "original_name"
            let names = [ArtworkJSON.string(row[titleKey]), ArtworkJSON.string(row[originalKey])].compactMap { $0 }
            guard !names.isEmpty else { continue }
            let year = ArtworkJSON.year(row[media == .movie ? "release_date" : "first_air_date"])
            let backdrop: String? = ArtworkJSON.string(row["backdrop_path"]).flatMap { validPosterPath($0) ? $0 : nil }
            let overview: String? = ArtworkJSON.string(row["overview"]).flatMap {
                let trimmed = $0.trimmingCharacters(in: .whitespacesAndNewlines)
                return trimmed.isEmpty ? nil : String(trimmed.prefix(16_384))
            }
            let origLang: String? = ArtworkJSON.string(row["original_language"]).flatMap { TMDBDetailLanguage.code($0) == nil ? nil : $0 }
            candidates.append(ArtworkCandidate(providerID: String(id), names: names, year: year, imageText: path, kindMatches: true, isSeries: media == .tv))
            details[String(id)] = (names[0], path, PosterContentFacts(media: media == .movie ? .movie : .tv, genreIDs: PosterContentFacts.genreIDs(from: row["genre_ids"])), backdrop, overview, origLang)
        }
        guard let best = ArtworkTitleMatcher.best(for: query, among: candidates), let detail = details[best.candidate.providerID] else { return nil }
        return Chosen(id: best.candidate.providerID, title: detail.title, year: best.candidate.year, path: detail.path, similarity: best.similarity,
                      contentFacts: detail.facts, backdropPath: detail.backdrop, overview: detail.overview, originalLanguage: detail.originalLanguage)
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

    /// The service's own picture address and size, persisted for 30 days in `ArtworkStore` when attached (D5.5);
    /// the defaults when it cannot be read.
    private func posterBase(maySend: (@Sendable () async -> Bool)? = nil) async throws -> (String, String) {
        if let cached = cachedImageBase() { return cached }
        let (store, canWrite) = currentConfigStore()
        if let stored = store?.tmdbImageConfig(),
           stored.base.hasSuffix("/"),
           ArtworkNetworkPolicy.imageURL(from: stored.base, service: service) != nil {
            setImageBase(stored)
            return stored
        }
        let generation = store?.currentGeneration
        var result = (Self.defaultImageBase, "w500")
        var fetched = false
        if let url = ArtworkURL.make(host: service.apiHost, path: "/3/configuration", query: [("api_key", secret.reveal())]) {
            do {
                if let object = try await send(url, maySend: maySend) as? [String: Any], let images = object["images"] as? [String: Any],
                   let base = ArtworkJSON.string(images["secure_base_url"]), base.hasSuffix("/"),
                   ArtworkNetworkPolicy.imageURL(from: base, service: service) != nil {
                    let sizes = (images["poster_sizes"] as? [Any])?.compactMap { ArtworkJSON.string($0) } ?? []
                    result = (base, sizes.isEmpty ? "w500" : Self.nearestPosterSize(sizes))
                    fetched = true
                }
            } catch ArtworkOnlineError.disabled { throw ArtworkOnlineError.disabled }
            catch ArtworkOnlineError.unavailable { throw ArtworkOnlineError.unavailable }
            catch is CancellationError { throw CancellationError() }
            catch { /* the defaults */ }
        }
        setImageBase(result)
        if fetched, let store, canWrite() {
            if let maySend, !(await maySend()) { return result }
            store.saveTMDBImageConfig(base: result.0, size: result.1, ifGeneration: generation)
        }
        return result
    }
}
