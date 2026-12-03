import Foundation

/// UI-test and snapshot runs are isolated: no online request is made and no secret store is touched. The same two
/// signals the other services use: the `FLAYER_UI_TEST_ROOT` data root of a packaged GUI test, and the snapshot renderer
/// (`--render-ui`, which scopes its data root and sets `FlayerSnapshotMode`).
public enum ArtworkOnlineEnvironment {
    public static var isIsolated: Bool { FlayerUITestEnvironment.requested || FlayerSnapshotMode.isActive }
}

/// The privacy switch as the queue and the clients can read it from any thread. The preferences store keeps it in step
/// with "online poster matching".
public final class OnlineArtworkSwitch: @unchecked Sendable {
    /// Starts from the stored preference, so a stored "off" holds from the first request of the process.
    public static let shared = OnlineArtworkSwitch(isOn: FlayerPreferencesStore.storedOnlinePosterMatching())
    private let lock = NSLock()
    private var on: Bool

    public init(isOn: Bool = true) { on = isOn }

    public var isOn: Bool {
        get { lock.lock(); defer { lock.unlock() }; return on }
        set { lock.lock(); on = newValue; lock.unlock() }
    }
}

/// Assembles the online side of the poster pipeline: one request queue, the clients (Bangumi and TVmaze always, TMDB
/// when a key exists) and the key lookup. The producer and the resolver take its `providers()`; the privacy switch is
/// read before every request, so switching it off stops everything at once.
public final class OnlineArtworkService: @unchecked Sendable {
    public static var userAgent: String { "Flayer/\(AppInfo.version) (+https://github.com/007xf/Flayer)" }

    public let queue: ArtworkRequestQueue
    public let keys: MetadataKeyLookup
    public let isolated: Bool
    private let clock: any ArtworkClock
    private let agent: String
    private let isSwitchOn: @Sendable () -> Bool
    private let lock = NSLock()
    private var tmdb: TMDBClient?
    private var tmdbSecret: MetadataSecret?
    private var configStore: ArtworkStore?
    private var configCanWrite: @Sendable () -> Bool = { true }

    public init(transport: any ArtworkTransport = BoundedArtworkTransport(), clock: any ArtworkClock = SystemArtworkClock(),
                keys: MetadataKeyLookup = MetadataKeyLookup(), isSwitchOn: @escaping @Sendable () -> Bool = { OnlineArtworkSwitch.shared.isOn },
                isolated: Bool = ArtworkOnlineEnvironment.isIsolated, userAgent: String = OnlineArtworkService.userAgent,
                minimumInterval: TimeInterval = ArtworkRequestQueue.minimumInterval) {
        self.keys = keys
        self.clock = clock
        self.agent = userAgent
        self.isolated = isolated
        self.isSwitchOn = isSwitchOn
        queue = ArtworkRequestQueue(transport: transport, clock: clock, minimumInterval: minimumInterval, isEnabled: { !isolated && isSwitchOn() })
    }

    /// Whether anything may be asked at all.
    public var isEnabled: Bool { !isolated && isSwitchOn() }

    /// The installed providers: none in an isolated run, otherwise Bangumi, TVmaze and (with a key) TMDB. Look the key up
    /// again each time, so a key saved or removed in Settings takes effect on the next call of `ArtworkResolver.setProviders`.
    public func providers() -> [any ArtworkProvider] {
        guard !isolated else { return [] }
        var list: [any ArtworkProvider] = [BangumiClient(queue: queue, clock: clock, userAgent: agent), TVmazeClient(queue: queue, clock: clock, userAgent: agent)]
        if let client = tmdbClient() { list.append(client) }
        return list
    }

    /// Attaches the shared `ArtworkStore` so TMDB persists `/3/configuration` for 30 days (D5.5).
    func attachConfigStore(_ store: ArtworkStore?, canWrite: @escaping @Sendable () -> Bool = { true }) {
        lock.lock()
        configStore = store
        configCanWrite = canWrite
        let client = tmdb
        lock.unlock()
        client?.attachConfigStore(store, canWrite: canWrite)
    }

    /// The Bangumi client backed by the shared request queue (always available when not isolated).
    func bangumiClient() -> BangumiClient? {
        guard !isolated else { return nil }
        return BangumiClient(queue: queue, clock: clock, userAgent: agent)
    }

    /// The TMDB client for the current key; the same object while the key is unchanged (a 401 stays in force), a new one
    /// when the key changes (a new key gets its chance).
    func tmdbClient() -> TMDBClient? {
        guard let key = keys.tmdbKey() else {
            lock.lock(); tmdb = nil; tmdbSecret = nil; lock.unlock()
            return nil
        }
        lock.lock(); defer { lock.unlock() }
        if let tmdb, tmdbSecret == key.secret { return tmdb }
        let client = TMDBClient(key: key, queue: queue, clock: clock, userAgent: agent)
        if let configStore {
            client.attachConfigStore(configStore, canWrite: configCanWrite)
        }
        tmdb = client; tmdbSecret = key.secret
        return client
    }

    /// For the headless command and the settings view: which key is in use, if any (never its value).
    public var tmdbKeyOrigin: MetadataKeyOrigin? { keys.tmdbKey()?.origin }

    public func requestCounts() async -> [ArtworkService: Int] { await queue.requestCounts }
}

// MARK: - Live Unit Resolver Fetchers (A1, A3)

public extension UnitResolverFetchers {
    /// Cached negative/positive wrapper for Bangumi anchor lookup in `TitleDetailCache` (7-day TTL, A3).
    private struct CachedBangumiAnchor: Codable, Sendable {
        var subject: BangumiAnchorSubject?
    }

    /// Cached Bangumi relations list in `TitleDetailCache` (7-day TTL, A3).
    private struct CachedBangumiRelations: Codable, Sendable {
        var items: [BangumiRelatedSubject]
    }

    /// Measures whether `body` actually dispatched one or more HTTP requests through `ArtworkRequestQueue`
    /// while forwarding every count to any enclosing `ArtworkRequestTally` (N3, N2).
    /// When `body` throws after dispatching an HTTP request (e.g. HTTP 5xx or decode error), wraps the error in
    /// `UnitFetchError(didSendRequest: true)` so the resolver still charges the page budget.
    private static func measureSent<T>(_ body: () async throws -> T) async throws -> (value: T, didSend: Bool) {
        let outer = ArtworkRequestTally.current
        let local = ArtworkRequestTally()
        defer {
            if let outer {
                for (service, count) in local.byService {
                    for _ in 0..<count { outer.add(service) }
                }
            }
        }
        do {
            let value = try await ArtworkRequestTally.$current.withValue(local) {
                try await body()
            }
            return (value, local.total > 0)
        } catch {
            if local.total > 0 {
                throw UnitFetchError(error, didSendRequest: true)
            }
            throw error
        }
    }

    /// Live fetcher adapter shared by Series Page, Drive Detail Page, and Home's online pass (A1).
    /// Keeps all concrete HTTP clients and cache serialization outside `SeriesUnitResolver`'s pure rules.
    static func live(
        tmdb: TMDBClient?,
        bangumi: BangumiClient?,
        store: ArtworkStore?,
        language: String,
        generation: Int,
        persistHistory: Bool,
        preserveUnitRoleIfUnchangedProvider: Bool = false,
        isAllowed: @escaping @Sendable () async -> Bool,
        now: @escaping @Sendable () -> Date = { Date() }
    ) -> UnitResolverFetchers {
        let lang = TMDBDetailLanguage.interfaceCode(language)
        return UnitResolverFetchers(
            searchTMDB: { media, query in
                guard let tmdb, tmdb.isAvailable else {
                    return .init([], didSendRequest: false, providerUnavailable: true)
                }
                let measured = try await Self.measureSent {
                    try await tmdb.searchUnitCandidates(
                        media: media,
                        query: query,
                        language: lang,
                        isAllowed: isAllowed
                    )
                }
                return .init(measured.value, didSendRequest: measured.didSend)
            },
            fetchCollectionParts: { collectionID in
                guard TMDBClient.validDetailProviderID(collectionID) else { return .init([], didSendRequest: false) }
                let cacheKey = "tmdb/collection/\(collectionID)/\(lang)"
                if persistHistory, let cache = store?.detailCache,
                   let entry = cache.read([TMDBMovieCandidate].self, key: cacheKey, generation: generation),
                   entry.expiresAt > now() {
                    return .init(entry.value, didSendRequest: false)
                }
                guard let tmdb, tmdb.isAvailable else {
                    return .init([], didSendRequest: false, providerUnavailable: true)
                }
                let measured = try await Self.measureSent {
                    try await tmdb.collectionParts(
                        collectionID: collectionID,
                        language: lang,
                        isAllowed: isAllowed
                    )
                }
                if persistHistory, await isAllowed(), let cache = store?.detailCache {
                    let entry = TitleDetailCache.Entry(value: measured.value, expiresAt: now().addingTimeInterval(SeriesUnitResolver.positiveCacheTTL))
                    if let data = try? JSONEncoder().encode(entry), tmdb.detailCacheDataIsSafe(data) {
                        cache.write(data, key: cacheKey, extension: "json", generation: generation)
                    }
                }
                return .init(measured.value, didSendRequest: measured.didSend)
            },
            findBangumiAnchor: { title, year in
                let cleaned = title.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !cleaned.isEmpty, PreparedTitle.looksLikeATitle(cleaned) else {
                    return .init(nil, didSendRequest: false)
                }
                let anchorKey = MediaTitleParser.titleKey(title: cleaned, year: year)
                let cacheKey = "bgm/anchor/v1/\(anchorKey)"
                if persistHistory, let cache = store?.detailCache, !anchorKey.isEmpty,
                   let entry = cache.read(CachedBangumiAnchor.self, key: cacheKey, generation: generation),
                   entry.expiresAt > now() {
                    return .init(entry.value.subject, didSendRequest: false)
                }
                guard let bangumi, bangumi.isAvailable else {
                    return .init(nil, didSendRequest: false, providerUnavailable: true)
                }
                let query = ArtworkQuery(title: cleaned, year: year, kind: .anime)
                let measured = try await Self.measureSent {
                    try await bangumi.match(for: query, maySend: isAllowed)
                }
                let subject = measured.value.map { BangumiAnchorSubject(id: $0.providerID, title: $0.title, year: $0.year) }
                if persistHistory, await isAllowed(), let cache = store?.detailCache, !anchorKey.isEmpty {
                    let ttl = subject != nil ? SeriesUnitResolver.positiveCacheTTL : ArtworkExpiry.miss
                    let entry = TitleDetailCache.Entry(value: CachedBangumiAnchor(subject: subject), expiresAt: now().addingTimeInterval(ttl))
                    if let data = try? JSONEncoder().encode(entry) {
                        cache.write(data, key: cacheKey, extension: "json", generation: generation)
                    }
                }
                return .init(subject, didSendRequest: measured.didSend)
            },
            fetchBangumiRelations: { subjectID in
                guard TMDBClient.validDetailProviderID(subjectID) else { return .init([], didSendRequest: false) }
                let cacheKey = "bgm/relations/v1/\(subjectID)"
                if persistHistory, let cache = store?.detailCache,
                   let entry = cache.read(CachedBangumiRelations.self, key: cacheKey, generation: generation),
                   entry.expiresAt > now() {
                    return .init(entry.value.items, didSendRequest: false)
                }
                guard let bangumi, bangumi.isAvailable else {
                    return .init([], didSendRequest: false, providerUnavailable: true)
                }
                let measured = try await Self.measureSent {
                    try await bangumi.relatedSubjects(subjectID: subjectID, maySend: isAllowed)
                }
                if persistHistory, await isAllowed(), let cache = store?.detailCache {
                    let entry = TitleDetailCache.Entry(value: CachedBangumiRelations(items: measured.value), expiresAt: now().addingTimeInterval(SeriesUnitResolver.positiveCacheTTL))
                    if let data = try? JSONEncoder().encode(entry) {
                        cache.write(data, key: cacheKey, extension: "json", generation: generation)
                    }
                }
                return .init(measured.value, didSendRequest: measured.didSend)
            },
            fetchAnchorSeasons: { tmdbSeriesID in
                guard TMDBClient.validDetailProviderID(tmdbSeriesID) else { return .init([], didSendRequest: false) }
                let cacheKey = "tv/\(tmdbSeriesID)/\(lang)"
                if persistHistory, let cache = store?.detailCache,
                   let entry = cache.read(TMDBTitleDetails.self, key: cacheKey, generation: generation),
                   entry.expiresAt > now() {
                    return .init(entry.value.seasons, didSendRequest: false)
                }
                guard let tmdb, tmdb.isAvailable else {
                    return .init([], didSendRequest: false, providerUnavailable: true)
                }
                let measured = try await Self.measureSent {
                    try await tmdb.titleDetails(media: .tv, providerID: tmdbSeriesID, language: lang, isAllowed: isAllowed)
                }
                if persistHistory, await isAllowed(), let cache = store?.detailCache {
                    let entry = TitleDetailCache.Entry(value: measured.value, expiresAt: now().addingTimeInterval(TitleDetailCache.lifetime))
                    if let data = try? JSONEncoder().encode(entry), tmdb.detailCacheDataIsSafe(data) {
                        cache.write(data, key: cacheKey, extension: "json", generation: generation)
                    }
                }
                return .init(measured.value.seasons, didSendRequest: measured.didSend)
            },
            writeCache: { record in
                guard persistHistory, await isAllowed(), let store else { return }
                try? store.saveOnlineMatch(
                    record,
                    ifGeneration: generation,
                    preserveUnitRoleIfUnchangedProvider: preserveUnitRoleIfUnchangedProvider
                )
            },
            isAllowed: isAllowed,
            now: now
        )
    }
}

public extension ArtworkResolver {
    /// Installs the online providers and the switch: the whole wiring the resolver needs. `switchOn` is the user's
    /// "online poster matching" preference; call again when it changes or when a TMDB key is saved or removed.
    func applyOnline(_ service: OnlineArtworkService, switchOn: Bool) {
        setProviders(service.providers())
        setOnlineEnabled(switchOn && service.isEnabled)
    }
}
