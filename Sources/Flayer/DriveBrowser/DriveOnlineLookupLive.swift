import Foundation

/// B8: live folder-level online lookup over the existing `OnlineArtworkService` / `ArtworkRequestQueue` /
/// `TMDBClient` / `TitleDetailCache` stack, without requiring a library `media_id`.
///
/// Privacy invariants:
/// - Re-checks live `policy.allowsOnlineLookup` (`persistHistory && onlineMatching && onlineNoticeAcknowledged`) via `policyProvider` before
///   every network send and re-checks `persistHistory` immediately before every disk write.
/// - Passes only `query.title`, `query.kind` and `query.year` into the artwork clients: search requests send
///   only the cleaned title (using `kind` for endpoint/type selection and keeping `year` local for candidate
///   scoring; never a path, raw file name, host, year query parameter, or drive address).
/// - Never throws; network and decoding errors map to `.noMatch`, `[]` or `nil`, and are remembered in memory
///   for `failureCacheLifetime` (60 s) so a failing season/title does not multiply requests per episode tile.
/// - Writes nothing to disk when `policy.persistHistory == false`.
actor LiveDriveOnlineLookup: DriveOnlineLookup {
    /// How long failed season lookups, lookup transport errors, details failures, and image download failures
    /// stay in memory (never written to disk) so every tile in a folder does not hammer the provider.
    static let failureCacheLifetime: TimeInterval = 60
    /// Upper bound on in-memory failure entries per map so long sessions stay bounded (N-misc).
    static let maxFailureMemoryEntries = 512

    /// A still may be found by an already stored TMDB identity, even without an explicit backdrop.
    struct StillFact: Equatable, Sendable {
        let media: TMDBMediaType
        let id: String
        let path: String?
    }

    struct StillWatch: Sendable {
        let query: DriveLookupQuery
        let publish: @MainActor @Sendable (StillFact, Int) -> Void
    }

    /// Installed by the browser. No listener is required for ordinary lookups and no app/session is retained.
    @MainActor var stillWatches: (@MainActor (LiveDriveOnlineLookup, Set<String>) -> [StillWatch])?

    private struct BeforeStillWrite {
        let watch: StillWatch
        let before: StillFact?
    }

    private func stillFact(_ query: DriveLookupQuery, policy: DrivePicturePolicy) -> StillFact? {
        storedStillMatch(for: query, policy: policy).map { StillFact(media: $0.0, id: $0.1, path: $0.2?.path) }
    }

    private func beforeStillWrite(_ keys: Set<String>, policy: DrivePicturePolicy, generation: Int) async -> [BeforeStillWrite] {
        guard !keys.isEmpty, artworkStore != nil, currentGeneration == generation,
              effectivePersistHistory(passed: policy), effectiveAllowsLookup(passed: policy) else { return [] }
        let watches = await MainActor.run { self.stillWatches?(self, keys) ?? [] }
        return watches.map { BeforeStillWrite(watch: $0, before: stillFact($0.query, policy: policy)) }
    }

    private func publishStillGains(_ reads: [BeforeStillWrite], policy: DrivePicturePolicy, generation: Int) async {
        guard !reads.isEmpty, currentGeneration == generation, effectivePersistHistory(passed: policy),
              effectiveAllowsLookup(passed: policy) else { return }
        let gains: [(StillWatch, StillFact)] = reads.compactMap { read in
            guard let current = stillFact(read.watch.query, policy: policy), current != read.before else { return nil }
            // Losing only the direct path is not a new opportunity to draw this title.
            if current.media == read.before?.media, current.id == read.before?.id, current.path == nil { return nil }
            return (read.watch, current)
        }
        if !gains.isEmpty {
            await MainActor.run { for (watch, fact) in gains { watch.publish(fact, generation) } }
        }
    }

    private func watchingStillWrites(_ fetchers: UnitResolverFetchers, policy: DrivePicturePolicy, generation: Int) -> UnitResolverFetchers {
        var wrapped = fetchers
        let write = fetchers.writeCache
        wrapped.writeCache = { [weak self] record in
            guard let self, !record.isMiss, record.provider == ArtworkService.tmdb.rawValue else {
                await write(record); return
            }
            let before = await self.beforeStillWrite([record.titleKey], policy: policy, generation: generation)
            await write(record)
            await self.publishStillGains(before, policy: policy, generation: generation)
        }
        return wrapped
    }

    private struct LookupKey: Hashable {
        let query: DriveLookupQuery
        let language: String
        let includeDetails: Bool
    }

    private struct SeasonKey: Hashable {
        let providerID: String
        let season: Int
        let language: String
    }

    private struct DetailKey: Hashable {
        let media: TMDBMediaType
        let providerID: String
        let language: String
    }

    private enum DetailFetchResult: Sendable {
        case details(TMDBTitleDetails)
        case failed
        case disabled
        case cancelled
    }

    private struct CachedLookupEntry {
        let outcome: DriveLookupOutcome
        /// `nil` for a valid match or genuine no-match; non-nil for short-lived failure memory (60 s, memory only).
        let expiresAt: Date?
    }

    private struct CachedSeasonEntry {
        let episodes: [DriveEpisodeStill]
        /// `nil` for a succeeded season lookup; non-nil for short-lived failure memory (60 s, memory only).
        let expiresAt: Date?
    }

    private struct CachedMatch: Codable, Sendable {
        var titleKey: String
        var provider: String
        var providerID: String
        var title: String
        var year: Int?
        var overview: String?
        var posterProvider: String?
        var posterID: String?
        var backdropProvider: String?
        var backdropID: String?
        var hasEpisodeStills: Bool
        var originalLanguage: String?
        var details: TMDBTitleDetails?

        init(_ match: DriveLookupMatch, originalLanguage: String?) {
            self.titleKey = match.titleKey
            self.provider = match.provider
            self.providerID = match.providerID
            self.title = match.title
            self.year = match.year
            self.overview = match.overview
            self.posterProvider = match.poster?.provider
            self.posterID = match.poster?.id
            self.backdropProvider = match.backdrop?.provider
            self.backdropID = match.backdrop?.id
            self.hasEpisodeStills = match.hasEpisodeStills
            self.originalLanguage = originalLanguage
            self.details = match.details
        }

        var match: DriveLookupMatch {
            DriveLookupMatch(
                titleKey: titleKey,
                provider: provider,
                providerID: providerID,
                title: title,
                year: year,
                overview: overview,
                poster: posterProvider.flatMap { p in posterID.map { DriveArtworkRef(provider: p, id: $0) } },
                backdrop: backdropProvider.flatMap { p in backdropID.map { DriveArtworkRef(provider: p, id: $0) } },
                hasEpisodeStills: hasEpisodeStills,
                details: details
            )
        }
    }

    private let online: OnlineArtworkService?
    private let artworkStore: ArtworkStore?
    private let language: @Sendable () -> String
    private let clock: @Sendable () -> Date
    private let policyProvider: (@Sendable () -> DrivePicturePolicy)?

    private var seenGeneration: Int
    private var lookupCache: [LookupKey: CachedLookupEntry] = [:]
    private var lookupTasks: [LookupKey: Task<DriveLookupOutcome, Never>] = [:]
    private var detailTasks: [DetailKey: Task<DetailFetchResult, Never>] = [:]
    private var failedDetails: [DetailKey: Date] = [:]
    private var seasonCache: [SeasonKey: CachedSeasonEntry] = [:]
    private var seasonTasks: [SeasonKey: Task<[DriveEpisodeStill], Never>] = [:]
    private var imageTasks: [DriveArtworkRef: Task<Data?, Never>] = [:]
    private var failedImages: [DriveArtworkRef: Date] = [:]
    private var originalLanguages: [String: String] = [:]

    init(online: OnlineArtworkService?, artworkStore: ArtworkStore? = nil,
         language: @escaping @Sendable () -> String = { FlayerL10n.current.rawValue },
         clock: @escaping @Sendable () -> Date = { Date() },
         policyProvider: (@Sendable () -> DrivePicturePolicy)? = nil) {
        self.online = online
        self.artworkStore = artworkStore
        self.language = language
        self.clock = clock
        self.policyProvider = policyProvider
        self.seenGeneration = artworkStore?.currentGeneration ?? 0
        if let artworkStore {
            let provider = policyProvider
            online?.attachConfigStore(artworkStore, canWrite: {
                provider?().persistHistory ?? true
            })
        }
    }

    func lookup(_ query: DriveLookupQuery, policy: DrivePicturePolicy) async -> DriveLookupOutcome {
        await lookup(query, policy: policy, includeDetails: true)
    }

    func lookup(_ query: DriveLookupQuery, policy: DrivePicturePolicy, includeDetails: Bool) async -> DriveLookupOutcome {
        guard effectiveAllowsLookup(passed: policy) else { return .notAllowed }
        guard let online, !online.isolated else { return .unavailable }
        let providers = online.providers()
        guard !providers.isEmpty else { return .unavailable }
        syncGeneration()

        let lang = TMDBDetailLanguage.interfaceCode(language())
        let key = LookupKey(query: query, language: lang, includeDetails: includeDetails)
        if let cached = lookupCache[key] {
            if cached.expiresAt == nil || cached.expiresAt! > clock() {
                return cached.outcome
            }
            lookupCache[key] = nil
        }
        if let running = lookupTasks[key] {
            let outcome = await running.value
            guard effectiveAllowsLookup(passed: policy) else { return .notAllowed }
            return outcome
        }

        let generation = currentGeneration
        let task = Task { [weak self] () -> DriveLookupOutcome in
            guard let self else { return .noMatch }
            return await self.performLookup(query: query, lang: lang, includeDetails: includeDetails, policy: policy,
                                            online: online, providers: providers, generation: generation)
        }
        lookupTasks[key] = task
        let outcome = await task.value
        if lookupTasks[key] == task { lookupTasks[key] = nil }
        guard effectiveAllowsLookup(passed: policy) else { return .notAllowed }
        return outcome
    }

    func seasonEpisodes(of match: DriveLookupMatch, season: Int, policy: DrivePicturePolicy) async -> [DriveEpisodeStill] {
        guard effectiveAllowsLookup(passed: policy) else { return [] }
        guard match.provider == ArtworkService.tmdb.rawValue, match.hasEpisodeStills,
              season >= 0, TMDBClient.validDetailProviderID(match.providerID) else { return [] }
        guard let online, !online.isolated, let tmdb = online.tmdbClient(), tmdb.isAvailable else { return [] }
        syncGeneration()

        let lang = TMDBDetailLanguage.interfaceCode(language())
        let key = SeasonKey(providerID: match.providerID, season: season, language: lang)
        if let cached = seasonCache[key] {
            if cached.expiresAt == nil || cached.expiresAt! > clock() {
                return cached.episodes
            }
            seasonCache[key] = nil
        }
        if let running = seasonTasks[key] {
            let episodes = await running.value
            guard effectiveAllowsLookup(passed: policy) else { return [] }
            return episodes
        }

        let generation = currentGeneration
        let originalLang = originalLanguages[match.providerID]
        let task = Task { [weak self] () -> [DriveEpisodeStill] in
            guard let self else { return [] }
            return await self.performSeasonLookup(match: match, season: season, lang: lang,
                                                  originalLanguage: originalLang, policy: policy,
                                                  tmdb: tmdb, generation: generation)
        }
        seasonTasks[key] = task
        let episodes = await task.value
        if seasonTasks[key] == task { seasonTasks[key] = nil }
        guard effectiveAllowsLookup(passed: policy) else { return [] }
        return episodes
    }

    func imageData(_ ref: DriveArtworkRef, policy: DrivePicturePolicy) async -> Data? {
        guard effectiveAllowsLookup(passed: policy) else { return nil }
        guard let online, !online.isolated, let service = ArtworkService(rawValue: ref.provider) else { return nil }
        guard let url = Self.resolveImageURL(ref, service: service) else { return nil }
        syncGeneration()

        if let failedUntil = failedImages[ref] {
            if failedUntil > clock() { return nil }
            failedImages[ref] = nil
        }

        let generation = currentGeneration
        let cacheKey = Self.sharedImageCacheKey(service: service, url: url)
        if let data = storedImage(of: service, url: url, policy: policy, generation: generation) { return data }

        if let running = imageTasks[ref] {
            let data = await running.value
            guard effectiveAllowsLookup(passed: policy) else { return nil }
            return data
        }
        let task = Task { [weak self] () -> Data? in
            guard let self else { return nil }
            return await self.performImageDownload(ref: ref, url: url, service: service, cacheKey: cacheKey,
                                                   policy: policy, online: online, generation: generation)
        }
        imageTasks[ref] = task
        let data = await task.value
        if imageTasks[ref] == task { imageTasks[ref] = nil }
        guard effectiveAllowsLookup(passed: policy) else { return nil }
        return data
    }

    func storedImageData(_ ref: DriveArtworkRef, policy: DrivePicturePolicy) async -> Data? {
        guard effectiveAllowsLookup(passed: policy), let service = ArtworkService(rawValue: ref.provider),
              let url = Self.resolveImageURL(ref, service: service) else { return nil }
        syncGeneration()
        return storedImage(of: service, url: url, policy: policy, generation: currentGeneration)
    }

    private func storedImage(of service: ArtworkService, url: URL, policy: DrivePicturePolicy, generation: Int) -> Data? {
        guard effectivePersistHistory(passed: policy), let cache = artworkStore?.detailCache,
              let file = cache.imageFile(key: Self.sharedImageCacheKey(service: service, url: url), generation: generation)
                ?? cache.imageFile(key: "drive/image/\(service.rawValue)/\(url.absoluteString)", generation: generation),
              let data = try? Data(contentsOf: file), !data.isEmpty else { return nil }
        return data
    }

    // MARK: - S3: Drive series detail unit resolution

    func loadUnitOfflineState(for units: [TitleDetailDiscoveredUnit], anchorKey: String) async -> DriveUnitOfflineState {
        guard let store = artworkStore, (!units.isEmpty || !anchorKey.isEmpty) else { return DriveUnitOfflineState() }
        let drives = RemoteDriveRegistry.live
        return await Task.detached(priority: .utility) {
            var state = DriveUnitOfflineState()
            if !anchorKey.isEmpty {
                if let art = store.record(forKey: anchorKey), !art.isPendingRescope, art.userLocked || art.source == .online, !art.providerID.isEmpty {
                    state.anchorProvider = art.provider
                    state.anchorProviderID = art.providerID
                    state.anchorGenreIDs = art.contentFacts?.genreIDs ?? []
                } else if let cached = store.onlineMatch(forKey: anchorKey, kind: "series") ?? store.onlineMatch(forKey: anchorKey, kind: "film"),
                          !cached.isMiss, !cached.providerID.isEmpty {
                    state.anchorProvider = cached.provider
                    state.anchorProviderID = cached.providerID
                    state.anchorGenreIDs = cached.contentFacts?.genreIDs ?? []
                }
            }
            guard !units.isEmpty else { return state }
            let paths = units.flatMap { unit in
                unit.files.flatMap { $0.allURLs.compactMap { MediaLibrary.placementPath(for: $0, drives: drives) } }
            }
            state.placements = store.placements(forPaths: paths)
            let keys = Array(Set(units.map(\.compositeKey).filter { !$0.isEmpty }))
            state.artwork = store.records(forKeys: keys)
            for unit in units where !unit.compositeKey.isEmpty {
                let cacheKind = unit.classification == .episodeLike ? "series" : "film"
                if let hit = store.onlineMatch(forKey: unit.compositeKey, kind: cacheKind) {
                    state.cache[unit.compositeKey] = hit
                } else if unit.classification == .filmLike, let fallbackHit = store.onlineMatch(forKey: unit.compositeKey, kind: "series") {
                    state.cache[unit.compositeKey] = fallbackHit
                } else if unit.classification == .episodeLike, let fallbackHit = store.onlineMatch(forKey: unit.compositeKey, kind: "film") {
                    state.cache[unit.compositeKey] = fallbackHit
                }
                if case .ready(_, let url) = store.lookup(key: unit.compositeKey) {
                    state.posterFiles[unit.compositeKey] = url
                }
            }
            return state
        }.value
    }

    func persistKnownUnitRoles(_ records: [OnlineMatchCacheRecord], policy: DrivePicturePolicy) async -> Bool {
        guard effectivePersistHistory(passed: policy),
              effectiveAllowsLookup(passed: policy),
              let store = artworkStore, !records.isEmpty else { return false }
        let generation = currentGeneration
        let keys = Set(records.lazy.filter { !$0.isMiss && $0.provider == ArtworkService.tmdb.rawValue }.map(\.titleKey))
        let before = await beforeStillWrite(keys, policy: policy, generation: generation)
        guard generation == currentGeneration, effectivePersistHistory(passed: policy), effectiveAllowsLookup(passed: policy) else { return false }
        let wrote = await Task.detached(priority: .utility) {
            var wrote = false
            for record in records {
                guard store.currentGeneration == generation else { return false }
                do {
                    try store.saveOnlineMatch(record, ifGeneration: generation)
                    wrote = true
                } catch {
                    return wrote
                }
            }
            return wrote
        }.value
        await publishStillGains(before, policy: policy, generation: generation)
        return wrote
    }

    func seriesMovieCandidates(
        forAnchorTMDBID tmdbID: String,
        seriesTitles: [String],
        seriesYear: Int?,
        seriesFacts: PosterContentFacts?,
        policy: DrivePicturePolicy
    ) async -> [TMDBMovieCandidate] {
        guard effectiveAllowsLookup(passed: policy),
              TMDBClient.validDetailProviderID(tmdbID),
              !seriesTitles.isEmpty,
              let online, !online.isolated else { return [] }
        syncGeneration()
        let generation = currentGeneration
        let lang = TMDBDetailLanguage.interfaceCode(language())
        let cacheKey = "series-movies/\(tmdbID)/\(lang)"
        if effectivePersistHistory(passed: policy), let cache = artworkStore?.detailCache,
           let entry = cache.read([TMDBMovieCandidate].self, key: cacheKey, generation: generation),
           entry.expiresAt > clock() {
            return entry.value
        }
        guard let tmdb = online.tmdbClient(), tmdb.isAvailable else { return [] }
        let maySend = makeMaySend(passed: policy)
        do {
            let candidates = try await ArtworkRequestLane.$current.withValue(.interactive) {
                try await tmdb.searchSeriesMovies(
                    titles: seriesTitles,
                    language: lang,
                    seriesYear: seriesYear,
                    seriesFacts: seriesFacts,
                    isAllowed: maySend
                )
            }
            guard !Task.isCancelled, effectiveAllowsLookup(passed: policy), generation == currentGeneration else {
                return candidates
            }
            if effectivePersistHistory(passed: policy), let cache = artworkStore?.detailCache {
                let entry = TitleDetailCache.Entry(value: candidates, expiresAt: clock().addingTimeInterval(TitleDetailCache.lifetime))
                if let data = try? JSONEncoder().encode(entry), tmdb.detailCacheDataIsSafe(data) {
                    cache.write(data, key: cacheKey, extension: "json", generation: generation)
                }
            }
            return candidates
        } catch {
            return []
        }
    }

    func resolveUnitsOnline(
        offline: SeriesUnitResolver.OfflineResolutionOutput,
        anchor: SeriesUnitResolver.AnchorContext,
        movieCandidates: [TMDBMovieCandidate],
        movieDetails: [String: TMDBTitleDetails],
        preloadedBangumiRelations: [BangumiRelatedSubject]?,
        budget: UnitResolutionBudget,
        policy: DrivePicturePolicy
    ) async -> SeriesUnitResolver.OnlineResolutionOutput {
        guard effectiveAllowsLookup(passed: policy),
              !offline.needsCompositeSearch.isEmpty,
              let online, !online.isolated else {
            return SeriesUnitResolver.OnlineResolutionOutput()
        }
        syncGeneration()
        let generation = currentGeneration
        let tmdb = online.tmdbClient()
        let bangumi = online.bangumiClient()
        guard (tmdb?.isAvailable == true) || (bangumi?.isAvailable == true) else {
            return SeriesUnitResolver.OnlineResolutionOutput()
        }
        let lang = TMDBDetailLanguage.interfaceCode(language())
        let persist = effectivePersistHistory(passed: policy)
        let maySend = makeMaySend(passed: policy)
        let store = artworkStore
        let fetchers = UnitResolverFetchers.live(
            tmdb: tmdb,
            bangumi: bangumi,
            store: store,
            language: lang,
            generation: generation,
            persistHistory: persist,
            isAllowed: {
                guard await maySend() else { return false }
                if let store { return store.currentGeneration == generation }
                return true
            },
            now: clock
        )
        let watchedFetchers = watchingStillWrites(fetchers, policy: policy, generation: generation)
        return await ArtworkRequestLane.$current.withValue(.interactive) {
            await SeriesUnitResolver.resolveOnline(
                offline: offline,
                anchor: anchor,
                movieCandidates: movieCandidates,
                movieDetails: movieDetails,
                preloadedBangumiRelations: preloadedBangumiRelations,
                fetchers: watchedFetchers,
                budget: budget,
                classificationKnown: true
            )
        }
    }

    func relatedTVDetails(tvID: String, policy: DrivePicturePolicy) async -> TMDBTitleDetails? {
        guard effectiveAllowsLookup(passed: policy),
              TMDBClient.validDetailProviderID(tvID),
              let online, !online.isolated,
              let tmdb = online.tmdbClient(), tmdb.isAvailable else { return nil }
        syncGeneration()
        let lang = TMDBDetailLanguage.interfaceCode(language())
        let res = await fetchTMDBDetails(tmdb: tmdb, media: .tv, providerID: tvID, lang: lang, policy: policy, generation: currentGeneration)
        if case .details(let details) = res { return details }
        return nil
    }

    func relatedTVSeason(tvID: String, seasonNumber: Int, originalLanguage: String?, policy: DrivePicturePolicy) async -> TMDBSeasonDetails? {
        guard effectiveAllowsLookup(passed: policy),
              TMDBClient.validDetailProviderID(tvID), seasonNumber >= 0,
              let online, !online.isolated,
              let tmdb = online.tmdbClient(), tmdb.isAvailable else { return nil }
        syncGeneration()
        let generation = currentGeneration
        let lang = TMDBDetailLanguage.interfaceCode(language())
        let cacheKey = "tv/\(tvID)/\(lang)/season/\(seasonNumber)"
        if effectivePersistHistory(passed: policy), let cache = artworkStore?.detailCache,
           let entry = cache.read(TMDBSeasonDetails.self, key: cacheKey, generation: generation),
           entry.expiresAt > clock() {
            return entry.value
        }
        let maySend = makeMaySend(passed: policy)
        do {
            let details = try await ArtworkRequestLane.$current.withValue(.interactive) {
                try await tmdb.seasonDetails(
                    providerID: tvID,
                    seasonNumber: seasonNumber,
                    language: lang,
                    originalLanguage: originalLanguage,
                    isAllowed: maySend
                )
            }
            if effectivePersistHistory(passed: policy), effectiveAllowsLookup(passed: policy),
               generation == currentGeneration, let cache = artworkStore?.detailCache {
                let entry = TitleDetailCache.Entry(value: details, expiresAt: clock().addingTimeInterval(TitleDetailCache.lifetime))
                if let data = try? JSONEncoder().encode(entry), tmdb.detailCacheDataIsSafe(data) {
                    cache.write(data, key: cacheKey, extension: "json", generation: generation)
                }
            }
            return details
        } catch {
            return nil
        }
    }

    /// The unit decisions stored for an anchor key (a plain read of the shared store; no request, no write).
    nonisolated func unitDecisions(forAnchorKey anchorKey: String) -> [Int: SeriesUnitDecision] {
        guard let artworkStore else { return [:] }
        var result: [Int: SeriesUnitDecision] = [:]
        for decision in artworkStore.unitDecisions(forAnchorKey: anchorKey) { result[decision.season] = decision }
        return result
    }

    func movieDetails(movieID: String, policy: DrivePicturePolicy) async -> TMDBTitleDetails? {
        guard effectiveAllowsLookup(passed: policy),
              TMDBClient.validDetailProviderID(movieID),
              let online, !online.isolated,
              let tmdb = online.tmdbClient(), tmdb.isAvailable else { return nil }
        syncGeneration()
        let lang = TMDBDetailLanguage.interfaceCode(language())
        let res = await fetchTMDBDetails(tmdb: tmdb, media: .movie, providerID: movieID, lang: lang, policy: policy, generation: currentGeneration)
        if case .details(let details) = res { return details }
        return nil
    }

    // MARK: Internals

    private var currentGeneration: Int { artworkStore?.currentGeneration ?? 0 }

    private nonisolated func effectiveAllowsLookup(passed: DrivePicturePolicy) -> Bool {
        passed.allowsOnlineLookup && (policyProvider?().allowsOnlineLookup ?? true)
    }

    private func effectivePersistHistory(passed: DrivePicturePolicy) -> Bool {
        passed.persistHistory && (policyProvider?().persistHistory ?? true)
    }

    private func makeMaySend(passed: DrivePicturePolicy) -> @Sendable () async -> Bool {
        let passedAllow = passed.allowsOnlineLookup
        let provider = policyProvider
        return { passedAllow && (provider?().allowsOnlineLookup ?? true) }
    }

    private func syncGeneration() {
        let current = currentGeneration
        guard current != seenGeneration else { return }
        seenGeneration = current
        lookupCache.removeAll()
        failedDetails.removeAll()
        seasonCache.removeAll()
        failedImages.removeAll()
        originalLanguages.removeAll()
    }

    private func sweepFailureMemory(now: Date) {
        lookupCache = lookupCache.filter { _, entry in
            guard let expires = entry.expiresAt else { return true }
            return expires > now
        }
        let lookupFailures = lookupCache.filter { $0.value.expiresAt != nil }
        if lookupFailures.count > Self.maxFailureMemoryEntries {
            let overflow = lookupFailures.count - Self.maxFailureMemoryEntries
            for (key, _) in lookupFailures.sorted(by: { ($0.value.expiresAt ?? .distantPast) < ($1.value.expiresAt ?? .distantPast) }).prefix(overflow) {
                lookupCache.removeValue(forKey: key)
            }
        }

        seasonCache = seasonCache.filter { _, entry in
            guard let expires = entry.expiresAt else { return true }
            return expires > now
        }
        let seasonFailures = seasonCache.filter { $0.value.expiresAt != nil }
        if seasonFailures.count > Self.maxFailureMemoryEntries {
            let overflow = seasonFailures.count - Self.maxFailureMemoryEntries
            for (key, _) in seasonFailures.sorted(by: { ($0.value.expiresAt ?? .distantPast) < ($1.value.expiresAt ?? .distantPast) }).prefix(overflow) {
                seasonCache.removeValue(forKey: key)
            }
        }

        failedDetails = failedDetails.filter { $0.value > now }
        if failedDetails.count > Self.maxFailureMemoryEntries {
            let overflow = failedDetails.count - Self.maxFailureMemoryEntries
            for (key, _) in failedDetails.sorted(by: { $0.value < $1.value }).prefix(overflow) {
                failedDetails.removeValue(forKey: key)
            }
        }

        failedImages = failedImages.filter { $0.value > now }
        if failedImages.count > Self.maxFailureMemoryEntries {
            let overflow = failedImages.count - Self.maxFailureMemoryEntries
            for (key, _) in failedImages.sorted(by: { $0.value < $1.value }).prefix(overflow) {
                failedImages.removeValue(forKey: key)
            }
        }
    }

    private func performLookup(query: DriveLookupQuery, lang: String, includeDetails: Bool, policy: DrivePicturePolicy,
                               online: OnlineArtworkService, providers: [any ArtworkProvider],
                               generation: Int) async -> DriveLookupOutcome {
        let key = LookupKey(query: query, language: lang, includeDetails: includeDetails)
        let cacheKey = Self.lookupCacheKey(query: query, lang: lang)

        // D5.2 read order: 1. user-locked artwork row -> 2. unexpired online artwork row -> 3. shared online_match_cache.
        if effectiveAllowsLookup(passed: policy), let store = artworkStore {
            let storedMatch = resolveFromSharedStore(query: query, store: store)
            switch storedMatch {
            case .miss:
                if generation == currentGeneration {
                    lookupCache[key] = CachedLookupEntry(outcome: .noMatch, expiresAt: nil)
                }
                return .noMatch
            case .hit(var baseMatch, let cachedOrigLang):
                var originalLang = cachedOrigLang
                var detailsFailed = false
                var detailsCancelled = false
                if includeDetails, baseMatch.provider == ArtworkService.tmdb.rawValue,
                   TMDBClient.validDetailProviderID(baseMatch.providerID),
                   let tmdb = online.tmdbClient(), tmdb.isAvailable {
                    let media: TMDBMediaType = baseMatch.hasEpisodeStills ? .tv : .movie
                    let detailResult = await fetchTMDBDetails(tmdb: tmdb, media: media, providerID: baseMatch.providerID,
                                                              lang: lang, policy: policy, generation: generation)
                    guard effectiveAllowsLookup(passed: policy) else { return .notAllowed }
                    switch detailResult {
                    case .details(let details):
                        baseMatch.details = details
                        if let title = details.title, !title.isEmpty { baseMatch.title = title }
                        if let overview = details.overview { baseMatch.overview = overview }
                        if let orig = details.originalLanguage { originalLang = orig }
                        if let poster = details.poster {
                            baseMatch.poster = DriveArtworkRef(provider: ArtworkService.tmdb.rawValue, id: "poster:" + poster.path)
                        }
                        if let backdrop = details.backdrop {
                            baseMatch.backdrop = DriveArtworkRef(provider: ArtworkService.tmdb.rawValue, id: "backdrop:" + backdrop.path)
                        }
                    case .failed:
                        detailsFailed = true
                    case .disabled:
                        return .notAllowed
                    case .cancelled:
                        detailsCancelled = true
                    }
                }
                if let originalLang { originalLanguages[baseMatch.providerID] = originalLang }
                if generation == currentGeneration {
                    if detailsFailed {
                        let now = clock()
                        lookupCache[key] = CachedLookupEntry(outcome: .matched(baseMatch),
                                                             expiresAt: now.addingTimeInterval(Self.failureCacheLifetime))
                        sweepFailureMemory(now: now)
                    } else if !detailsCancelled {
                        lookupCache[key] = CachedLookupEntry(outcome: .matched(baseMatch), expiresAt: nil)
                    }
                }
                return .matched(baseMatch)
            case .none:
                break
            }
        }

        // 070 decision 1: a split season folder (`K#sN`) is resolved from its own rows and decision only. It never falls through
        // to the name-based lookups below, which would find the anchor's own entry.
        if query.unitKey != nil {
            return effectiveAllowsLookup(passed: policy) ? .noMatch : .notAllowed
        }

        if effectivePersistHistory(passed: policy), effectiveAllowsLookup(passed: policy),
           let cache = artworkStore?.detailCache,
           let entry = cache.read(CachedMatch.self, key: cacheKey, generation: generation),
           entry.expiresAt > clock() {
            var match = entry.value.match
            if includeDetails, match.details == nil, match.provider == ArtworkService.tmdb.rawValue,
               TMDBClient.validDetailProviderID(match.providerID) {
                let media: TMDBMediaType = match.hasEpisodeStills ? .tv : .movie
                let sharedKey = Self.sharedTitleCacheKey(media: media, providerID: match.providerID, lang: lang)
                if let cachedDetails = cache.read(TMDBTitleDetails.self, key: sharedKey, generation: generation),
                   cachedDetails.expiresAt > clock() {
                    match.details = cachedDetails.value
                } else if let tmdb = online.tmdbClient(), tmdb.isAvailable {
                    if case .details(let fetched) = await fetchTMDBDetails(tmdb: tmdb, media: media, providerID: match.providerID,
                                                                           lang: lang, policy: policy, generation: generation) {
                        match.details = fetched
                    }
                }
            }
            if let orig = entry.value.originalLanguage { originalLanguages[match.providerID] = orig }
            lookupCache[key] = CachedLookupEntry(outcome: .matched(match), expiresAt: nil)
            return .matched(match)
        }

        // A1 + S4: route composite unit queries through the unified `SeriesUnitResolver` with enriched enclosing anchors
        // so Series Page, Drive Detail Page, and Home share identical rules, cache writes, and zero-request reuse.
        if let composite = query.composite {
            return await performCompositeUnitLookup(
                query: query,
                composite: composite,
                lang: lang,
                includeDetails: includeDetails,
                policy: policy,
                online: online,
                generation: generation
            )
        }

        // Pass strictly cleaned title, optional alternate title, kind, composite context and local matching year.
        let guess: MediaKindGuess = query.kind == .series ? .series : .film
        let artworkQuery = ArtworkQuery(
            title: query.title,
            alternateTitle: query.alternateTitle,
            year: query.year,
            kind: guess,
            composite: query.composite
        )
        let byIdentifier = Dictionary(uniqueKeysWithValues: providers.map { ($0.identifier, $0) })
        let ordered = ArtworkProviderChain.order(for: guess).compactMap { byIdentifier[$0] }
        let maySend = makeMaySend(passed: policy)

        var sawTransportError = false
        for provider in ordered {
            guard effectiveAllowsLookup(passed: policy) else { return .notAllowed }
            guard let client = provider as? any OnlineArtworkClient, client.isAvailable else { continue }
            let rawMatch: ArtworkMatch?
            do {
                if let gated = client as? any OnlineArtworkMatchGating {
                    rawMatch = try await gated.match(for: artworkQuery, maySend: maySend)
                } else {
                    rawMatch = try await client.match(for: artworkQuery)
                }
            } catch ArtworkOnlineError.disabled {
                return .notAllowed
            } catch ArtworkOnlineError.unavailable {
                continue
            } catch is CancellationError {
                return .noMatch
            } catch {
                sawTransportError = true
                continue
            }
            guard let rawMatch else { continue }
            guard effectiveAllowsLookup(passed: policy) else { return .notAllowed }

            var overview: String? = rawMatch.overview
            var posterPath = rawMatch.posterPath
            var backdropPath = rawMatch.backdropPath
            var posterRef: DriveArtworkRef? = if client.service == .tmdb, let p = posterPath, TMDBClient.validPosterPath(p) {
                DriveArtworkRef(provider: ArtworkService.tmdb.rawValue, id: "poster:" + p)
            } else {
                DriveArtworkRef(provider: client.service.rawValue, id: "url:" + rawMatch.imageURL.absoluteString)
            }
            var backdropRef: DriveArtworkRef? = if client.service == .tmdb, let b = backdropPath, TMDBClient.validPosterPath(b) {
                DriveArtworkRef(provider: ArtworkService.tmdb.rawValue, id: "backdrop:" + b)
            } else {
                nil
            }
            var resolvedTitle = rawMatch.title
            var hasEpisodeStills = false
            var originalLang: String? = rawMatch.originalLanguage
            var fetchedDetails: TMDBTitleDetails?
            var detailsFailed = false
            var detailsCancelled = false

            if client.service == .tmdb, let tmdb = client as? TMDBClient {
                let media: TMDBMediaType = rawMatch.contentFacts?.media ?? (query.kind == .series ? .tv : .movie)
                hasEpisodeStills = (media == .tv)
                if includeDetails, TMDBClient.validDetailProviderID(rawMatch.providerID) {
                    let detailResult = await fetchTMDBDetails(tmdb: tmdb, media: media, providerID: rawMatch.providerID,
                                                              lang: lang, policy: policy, generation: generation)
                    guard effectiveAllowsLookup(passed: policy) else { return .notAllowed }
                    switch detailResult {
                    case .details(let details):
                        fetchedDetails = details
                        if let title = details.title, !title.isEmpty { resolvedTitle = title }
                        if let detailOverview = details.overview { overview = detailOverview }
                        if let detailOrig = details.originalLanguage { originalLang = detailOrig }
                        if let poster = details.poster {
                            posterPath = poster.path
                            posterRef = DriveArtworkRef(provider: ArtworkService.tmdb.rawValue, id: "poster:" + poster.path)
                        }
                        if let backdrop = details.backdrop {
                            backdropPath = backdrop.path
                            backdropRef = DriveArtworkRef(provider: ArtworkService.tmdb.rawValue, id: "backdrop:" + backdrop.path)
                        }
                    case .failed:
                        detailsFailed = true
                    case .disabled:
                        return .notAllowed
                    case .cancelled:
                        detailsCancelled = true
                    }
                }
            }

            guard effectiveAllowsLookup(passed: policy) else { return .notAllowed }
            let resolvedYear = rawMatch.year ?? query.year
            let result = DriveLookupMatch(
                titleKey: MediaTitleParser.titleKey(title: resolvedTitle, year: resolvedYear),
                provider: rawMatch.provider,
                providerID: rawMatch.providerID,
                title: resolvedTitle,
                year: resolvedYear,
                overview: overview,
                poster: posterRef,
                backdrop: backdropRef,
                hasEpisodeStills: hasEpisodeStills,
                details: fetchedDetails
            )
            if let originalLang { originalLanguages[result.providerID] = originalLang }
            let before = !detailsCancelled && result.provider == ArtworkService.tmdb.rawValue
                ? await beforeStillWrite([query.titleKey], policy: policy, generation: generation) : []
            if generation == currentGeneration {
                // D5.2: write automatic match to shared `online_match_cache` (only when history + online matching are on).
                if !detailsCancelled, effectivePersistHistory(passed: policy), effectiveAllowsLookup(passed: policy),
                   let store = artworkStore {
                    let now = clock()
                    let sharedRecord = OnlineMatchCacheRecord(
                        titleKey: query.titleKey,
                        kind: query.cacheKind,
                        provider: rawMatch.provider,
                        providerID: rawMatch.providerID,
                        matchedTitle: resolvedTitle,
                        matchedYear: resolvedYear,
                        contentFacts: rawMatch.contentFacts,
                        posterPath: posterPath ?? rawMatch.imageURL.absoluteString,
                        backdropPath: backdropPath,
                        overview: overview,
                        originalLanguage: originalLang,
                        isMiss: false,
                        fetchedAt: now,
                        expiresAt: now.addingTimeInterval(TitleDetailCache.lifetime)
                    )
                    try? store.saveOnlineMatch(sharedRecord, ifGeneration: generation)
                }
                if detailsFailed {
                    // pct:S-1: a transient details failure must NOT freeze a details-less TMDB match
                    // for 30 days on disk — keep it in memory for 60 s only so later lookups retry details.
                    let now = clock()
                    lookupCache[key] = CachedLookupEntry(outcome: .matched(result),
                                                         expiresAt: now.addingTimeInterval(Self.failureCacheLifetime))
                    sweepFailureMemory(now: now)
                } else if !detailsCancelled {
                    lookupCache[key] = CachedLookupEntry(outcome: .matched(result), expiresAt: nil)
                    if includeDetails, effectivePersistHistory(passed: policy), effectiveAllowsLookup(passed: policy),
                       let cache = artworkStore?.detailCache {
                        let entry = TitleDetailCache.Entry(value: CachedMatch(result, originalLanguage: originalLang),
                                                           expiresAt: clock().addingTimeInterval(TitleDetailCache.lifetime))
                        if let encoded = try? JSONEncoder().encode(entry),
                           online.tmdbClient()?.detailCacheDataIsSafe(encoded) ?? true {
                            if effectivePersistHistory(passed: policy) {
                                cache.write(encoded, key: cacheKey, extension: "json", generation: generation)
                            }
                        }
                    }
                }
            }
            await publishStillGains(before, policy: policy, generation: generation)
            return .matched(result)
        }

        guard effectiveAllowsLookup(passed: policy) else { return .notAllowed }
        if generation == currentGeneration {
            let now = clock()
            let expiry: Date? = sawTransportError ? now.addingTimeInterval(Self.failureCacheLifetime) : nil
            lookupCache[key] = CachedLookupEntry(outcome: .noMatch, expiresAt: expiry)
            if sawTransportError {
                sweepFailureMemory(now: now)
            } else if effectivePersistHistory(passed: policy), let store = artworkStore {
                // D5.5: persist genuine negative drive lookups with the same 30-day back-off as Home.
                try? store.saveOnlineMatch(.miss(titleKey: query.titleKey, kind: query.cacheKind, now: now), ifGeneration: generation)
            }
        }
        return .noMatch
    }

    /// Unified A1 + S4 unit lookup for composite Drive titles (`<anchor> <unit>`).
    private func performCompositeUnitLookup(
        query: DriveLookupQuery,
        composite: CompositeTitleContext,
        lang: String,
        includeDetails: Bool,
        policy: DrivePicturePolicy,
        online: OnlineArtworkService,
        generation: Int
    ) async -> DriveLookupOutcome {
        let key = LookupKey(query: query, language: lang, includeDetails: includeDetails)
        let cacheKey = Self.lookupCacheKey(query: query, lang: lang)
        let maySend = makeMaySend(passed: policy)
        let persist = effectivePersistHistory(passed: policy)

        let folderAnchor = composite.anchorTitles.first ?? ""
        let storedAnchor = artworkStore?.storedAnchorMatch(enclosingTitle: folderAnchor, enclosingYear: composite.anchorYear)
        let storedTitles = artworkStore?.storedAnchorTitles(enclosingTitle: folderAnchor, enclosingYear: composite.anchorYear) ?? []
        var cachedAnchorDetails: TMDBTitleDetails?
        if persist, let cache = artworkStore?.detailCache,
           storedAnchor?.provider == ArtworkService.tmdb.rawValue,
           let anchorID = storedAnchor?.providerID, TMDBClient.validDetailProviderID(anchorID) {
            let media: TMDBMediaType = storedAnchor?.contentFacts?.media ?? .tv
            let sharedKey = Self.sharedTitleCacheKey(media: media, providerID: anchorID, lang: lang)
            if let entry = cache.read(TMDBTitleDetails.self, key: sharedKey, generation: generation),
               entry.expiresAt > clock() {
                cachedAnchorDetails = entry.value
            }
        }

        let anchorTitle = cachedAnchorDetails?.title ?? storedAnchor?.title ?? storedTitles.first
        let anchorOrigTitle = cachedAnchorDetails?.originalTitle ?? storedAnchor?.originalTitle
        let anchorMedia: TMDBMediaType = storedAnchor?.contentFacts?.media ?? .tv
        let anchorGenres = cachedAnchorDetails?.genres.map(\.id).isEmpty == false
            ? (cachedAnchorDetails?.genres.map(\.id) ?? [])
            : (storedAnchor?.contentFacts?.genreIDs ?? [])
        let anchorSeriesKey = MediaTitleParser.titleKey(title: folderAnchor, year: composite.anchorYear)
        let anchor = SeriesUnitResolver.AnchorContext(
            seriesKey: anchorSeriesKey,
            folderTitle: folderAnchor,
            folderYear: composite.anchorYear,
            tmdbTitle: anchorTitle,
            tmdbOriginalTitle: anchorOrigTitle,
            tmdbYear: TitleDetailFormat.year(of: cachedAnchorDetails?.releaseDate) ?? storedAnchor?.year,
            tmdbSeasons: cachedAnchorDetails?.seasons ?? [],
            anchorMedia: anchorMedia,
            provider: storedAnchor?.provider,
            tmdbID: storedAnchor?.provider == ArtworkService.tmdb.rawValue ? storedAnchor?.providerID : nil,
            bangumiSubjectID: storedAnchor?.provider == ArtworkService.bangumi.rawValue ? storedAnchor?.providerID : nil,
            genreIDs: anchorGenres,
            collectionID: cachedAnchorDetails?.collectionID
        )

        let identity = MediaTitleParser.unitCompositeIdentity(
            enclosingTitle: folderAnchor,
            enclosingYear: composite.anchorYear,
            subfolderName: composite.unitTitle
        )
        let unit = TitleDetailDiscoveredUnit(
            key: identity?.unitTitle ?? composite.unitTitle,
            folderName: identity?.unitTitle ?? composite.unitTitle,
            folderURL: URL(fileURLWithPath: "/"),
            isWeakUnit: identity?.isWeakUnit ?? (MediaTitleParser.weakUnitFolderLabel(composite.unitTitle) != nil),
            compositeTitle: identity?.compositeTitle ?? query.title,
            compositeKey: query.titleKey,
            anchorTitle: folderAnchor,
            anchorYear: composite.anchorYear,
            roleWord: identity?.roleWord ?? UnitRoleWord.classify(composite.unitTitle),
            files: [],
            classification: query.kind == .series ? .episodeLike : .filmLike
        )

        let fetchers = UnitResolverFetchers.live(
            tmdb: online.tmdbClient(),
            bangumi: online.bangumiClient(),
            store: artworkStore,
            language: lang,
            generation: generation,
            persistHistory: persist,
            preserveUnitRoleIfUnchangedProvider: true,
            isAllowed: maySend,
            now: clock
        )
        let outcome = await SeriesUnitResolver.resolveSingleUnit(
            unit: unit,
            anchor: anchor,
            fetchers: watchingStillWrites(fetchers, policy: policy, generation: generation),
            classificationKnown: false
        )
        guard effectiveAllowsLookup(passed: policy) else { return .notAllowed }

        let resolvedFields: (provider: String, providerID: String, title: String, year: Int?, media: TMDBMediaType, posterPath: String?, backdropPath: String?, overview: String?)?
        switch outcome.resolution {
        case .relatedTV(let prov, let id, let title, let year, let poster, let backdrop, let overview, _):
            resolvedFields = (prov, id, title, year, .tv, poster, backdrop, overview)
        case .filmMovie(let prov, let id, let title, let year, let poster, let backdrop, let overview, _):
            resolvedFields = (prov, id, title, year, .movie, poster, backdrop, overview)
        case .filmTV(let prov, let id, let title, let year, let poster, let backdrop, let overview, _):
            resolvedFields = (prov, id, title, year, .tv, poster, backdrop, overview)
        case .anchorSeason:
            if let anchorID = anchor.tmdbID, !anchorID.isEmpty {
                resolvedFields = (
                    ArtworkService.tmdb.rawValue,
                    anchorID,
                    anchor.tmdbTitle ?? anchor.folderTitle,
                    anchor.effectiveYear,
                    .tv,
                    cachedAnchorDetails?.poster?.path,
                    cachedAnchorDetails?.backdrop?.path,
                    cachedAnchorDetails?.overview
                )
            } else {
                resolvedFields = nil
            }
        case .anchorSpecial, .excludedStandalone, .unmatched:
            resolvedFields = nil
        }

        guard let resolved = resolvedFields else {
            if generation == currentGeneration {
                lookupCache[key] = CachedLookupEntry(outcome: .noMatch, expiresAt: nil)
            }
            return .noMatch
        }

        let isTMDB = resolved.provider == ArtworkService.tmdb.rawValue
        var resolvedTitle = resolved.title
        var overview = resolved.overview
        var originalLang: String?
        var posterRef: DriveArtworkRef? = resolved.posterPath.flatMap { path in
            if isTMDB && TMDBClient.validPosterPath(path) {
                return DriveArtworkRef(provider: resolved.provider, id: "poster:" + path)
            }
            return DriveArtworkRef(provider: resolved.provider, id: "url:" + path)
        }
        var backdropRef: DriveArtworkRef? = resolved.backdropPath.flatMap { path in
            guard isTMDB && TMDBClient.validPosterPath(path) else { return nil }
            return DriveArtworkRef(provider: resolved.provider, id: "backdrop:" + path)
        }
        var fetchedDetails: TMDBTitleDetails?
        var detailsFailed = false
        var detailsCancelled = false

        if includeDetails, isTMDB, TMDBClient.validDetailProviderID(resolved.providerID),
           let tmdb = online.tmdbClient(), tmdb.isAvailable {
            let detailResult = await fetchTMDBDetails(
                tmdb: tmdb,
                media: resolved.media,
                providerID: resolved.providerID,
                lang: lang,
                policy: policy,
                generation: generation
            )
            guard effectiveAllowsLookup(passed: policy) else { return .notAllowed }
            switch detailResult {
            case .details(let details):
                fetchedDetails = details
                if let t = details.title, !t.isEmpty { resolvedTitle = t }
                if let ov = details.overview { overview = ov }
                if let orig = details.originalLanguage { originalLang = orig }
                if let p = details.poster {
                    posterRef = DriveArtworkRef(provider: ArtworkService.tmdb.rawValue, id: "poster:" + p.path)
                }
                if let b = details.backdrop {
                    backdropRef = DriveArtworkRef(provider: ArtworkService.tmdb.rawValue, id: "backdrop:" + b.path)
                }
            case .failed:
                detailsFailed = true
            case .disabled:
                return .notAllowed
            case .cancelled:
                detailsCancelled = true
            }
        }

        let match = DriveLookupMatch(
            titleKey: MediaTitleParser.titleKey(title: resolvedTitle, year: resolved.year),
            provider: resolved.provider,
            providerID: resolved.providerID,
            title: resolvedTitle,
            year: resolved.year,
            overview: overview,
            poster: posterRef,
            backdrop: backdropRef,
            hasEpisodeStills: isTMDB && resolved.media == .tv,
            details: fetchedDetails
        )
        if let originalLang { originalLanguages[match.providerID] = originalLang }
        let before = includeDetails && persist && !detailsFailed && !detailsCancelled && match.provider == ArtworkService.tmdb.rawValue
            ? await beforeStillWrite([query.titleKey], policy: policy, generation: generation) : []
        if generation == currentGeneration {
            if detailsFailed {
                let now = clock()
                lookupCache[key] = CachedLookupEntry(outcome: .matched(match), expiresAt: now.addingTimeInterval(Self.failureCacheLifetime))
                sweepFailureMemory(now: now)
            } else if !detailsCancelled {
                lookupCache[key] = CachedLookupEntry(outcome: .matched(match), expiresAt: nil)
                if includeDetails, persist, effectiveAllowsLookup(passed: policy),
                   let cache = artworkStore?.detailCache {
                    let entry = TitleDetailCache.Entry(value: CachedMatch(match, originalLanguage: originalLang),
                                                       expiresAt: clock().addingTimeInterval(TitleDetailCache.lifetime))
                    if let encoded = try? JSONEncoder().encode(entry),
                       online.tmdbClient()?.detailCacheDataIsSafe(encoded) ?? true {
                        cache.write(encoded, key: cacheKey, extension: "json", generation: generation)
                    }
                }
            }
        }
        await publishStillGains(before, policy: policy, generation: generation)
        return .matched(match)
    }

    private enum SharedStoreLookup {
        case hit(DriveLookupMatch, originalLanguage: String?)
        case miss
        case none
    }

    /// D5.2 read order across all surfaces: user-locked artwork row -> unexpired online artwork row -> online_match_cache.
    nonisolated func allowsStillLookup(_ policy: DrivePicturePolicy) -> Bool {
        effectiveAllowsLookup(passed: policy)
    }

    /// Shared/legacy positive records only. Never look up by name, hydrate, or create a negative record.
    func storedStillMatch(for query: DriveLookupQuery, policy: DrivePicturePolicy) -> (TMDBMediaType, String, TMDBDetailImage?)? {
        guard allowsStillLookup(policy), let store = artworkStore else { return nil }
        let result: DriveLookupMatch
        switch resolveFromSharedStore(query: query, store: store) {
        case .hit(let value, _): result = value
        case .miss: return nil
        case .none:
            guard query.unitKey == nil else { return nil }
            let lang = TMDBDetailLanguage.interfaceCode(language())
            guard let e = store.detailCache.read(CachedMatch.self, key: Self.lookupCacheKey(query: query, lang: lang),
                                                  generation: store.currentGeneration), e.expiresAt > clock() else { return nil }
            result = e.value.match
        }
        guard result.provider == ArtworkService.tmdb.rawValue, TMDBClient.validDetailProviderID(result.providerID) else { return nil }
        let backdrop = result.backdrop.flatMap { ref -> TMDBDetailImage? in
            guard ref.provider == ArtworkService.tmdb.rawValue, ref.id.hasPrefix("backdrop:") else { return nil }
            return TMDBDetailImage(kind: .backdrop, path: String(ref.id.dropFirst("backdrop:".count)))
        }
        return (result.hasEpisodeStills ? .tv : .movie, result.providerID, backdrop)
    }

    private func resolveFromSharedStore(query: DriveLookupQuery, store: ArtworkStore) -> SharedStoreLookup {
        if let unitKey = query.unitKey { return resolveUnitFromSharedStore(query: query, unitKey: unitKey, store: store) }
        let titleKey = query.titleKey
        let alternateKind = query.cacheKind == "series" ? "film" : "series"
        let cachedMeta = store.onlineMatch(forKey: titleKey, kind: query.cacheKind)
            ?? (query.composite != nil ? store.onlineMatch(forKey: titleKey, kind: alternateKind) : nil)

        // 1. User-locked online artwork row always wins.
        if let record = store.record(forKey: titleKey), !record.isPendingRescope, record.userLocked,
           record.source == .online, !record.provider.isEmpty, !record.providerID.isEmpty {
            let matchingCache = (cachedMeta?.isMiss == false && cachedMeta?.provider == record.provider && cachedMeta?.providerID == record.providerID) ? cachedMeta : nil
            return .hit(Self.driveMatch(fromArtwork: record, query: query, extra: matchingCache), originalLanguage: matchingCache?.originalLanguage)
        }

        // 2. Unexpired online artwork row.
        if case .ready(let record, _) = store.lookup(key: titleKey),
           record.source == .online, !record.provider.isEmpty, !record.providerID.isEmpty {
            let matchingCache = (cachedMeta?.isMiss == false && cachedMeta?.provider == record.provider && cachedMeta?.providerID == record.providerID) ? cachedMeta : nil
            return .hit(Self.driveMatch(fromArtwork: record, query: query, extra: matchingCache), originalLanguage: matchingCache?.originalLanguage)
        }

        // 3. Shared online_match_cache (positive hit or persisted negative miss).
        if let cached = cachedMeta {
            if cached.isMiss { return .miss }
            guard !cached.provider.isEmpty, !cached.providerID.isEmpty else { return .none }
            let isTMDB = cached.provider == ArtworkService.tmdb.rawValue
            let media: TMDBMediaType = cached.contentFacts?.media ?? (query.kind == .series ? .tv : .movie)
            let posterRef: DriveArtworkRef? = cached.posterPath.flatMap { path in
                if isTMDB && TMDBClient.validPosterPath(path) {
                    return DriveArtworkRef(provider: cached.provider, id: "poster:" + path)
                }
                return DriveArtworkRef(provider: cached.provider, id: "url:" + path)
            }
            let backdropRef: DriveArtworkRef? = cached.backdropPath.flatMap { path in
                guard isTMDB && TMDBClient.validPosterPath(path) else { return nil }
                return DriveArtworkRef(provider: cached.provider, id: "backdrop:" + path)
            }
            let resolvedTitle = cached.matchedTitle.isEmpty ? query.title : cached.matchedTitle
            let resolvedYear = cached.matchedYear ?? query.year
            let match = DriveLookupMatch(
                titleKey: MediaTitleParser.titleKey(title: resolvedTitle, year: resolvedYear),
                provider: cached.provider,
                providerID: cached.providerID,
                title: resolvedTitle,
                year: resolvedYear,
                overview: cached.overview,
                poster: posterRef,
                backdrop: backdropRef,
                hasEpisodeStills: isTMDB && media == .tv,
                details: nil
            )
            return .hit(match, originalLanguage: cached.originalLanguage)
        }
        return .none
    }

    /// A unit's answer in the order: its own locked online row, its own unexpired online row, the decision's entry. Anything
    /// else is a miss: the anchor's title is never searched for a unit.
    private func resolveUnitFromSharedStore(query: DriveLookupQuery, unitKey: String, store: ArtworkStore) -> SharedStoreLookup {
        if let record = store.record(forKey: unitKey), !record.isPendingRescope, record.userLocked,
           record.source == .online, !record.provider.isEmpty, !record.providerID.isEmpty {
            return .hit(Self.driveMatch(fromArtwork: record, query: query, extra: nil), originalLanguage: nil)
        }
        if case .ready(let record, _) = store.lookup(key: unitKey),
           record.source == .online, !record.provider.isEmpty, !record.providerID.isEmpty {
            return .hit(Self.driveMatch(fromArtwork: record, query: query, extra: nil), originalLanguage: nil)
        }
        guard let scope = SeriesUnitScope.parse(unitKey),
              let decision = store.unitDecision(anchorKey: scope.anchorKey, season: scope.season), decision.isSplit,
              let provider = decision.provider, !provider.isEmpty,
              let providerID = decision.providerID, !providerID.isEmpty else { return .miss }
        let isTMDB = provider == ArtworkService.tmdb.rawValue
        let media: TMDBMediaType = decision.media ?? .tv
        let title = decision.matchedTitle ?? query.title
        let year = decision.matchedYear ?? query.year
        return .hit(DriveLookupMatch(
            titleKey: unitKey,
            provider: provider,
            providerID: providerID,
            title: title,
            year: year,
            overview: nil,
            poster: nil,
            backdrop: nil,
            hasEpisodeStills: isTMDB && media == .tv,
            details: nil
        ), originalLanguage: nil)
    }

    private static func driveMatch(fromArtwork record: ArtworkRecord, query: DriveLookupQuery, extra: OnlineMatchCacheRecord?) -> DriveLookupMatch {
        let isTMDB = record.provider == ArtworkService.tmdb.rawValue
        let media: TMDBMediaType = record.contentFacts?.media ?? (query.kind == .series ? .tv : .movie)
        let resolvedTitle = record.matchedTitle ?? query.title
        let resolvedYear = record.matchedYear ?? query.year
        let posterRef: DriveArtworkRef? = extra?.posterPath.flatMap { path in
            if isTMDB && TMDBClient.validPosterPath(path) {
                return DriveArtworkRef(provider: record.provider, id: "poster:" + path)
            }
            return DriveArtworkRef(provider: record.provider, id: "url:" + path)
        }
        let backdropRef: DriveArtworkRef? = extra?.backdropPath.flatMap { path in
            guard isTMDB && TMDBClient.validPosterPath(path) else { return nil }
            return DriveArtworkRef(provider: record.provider, id: "backdrop:" + path)
        }
        return DriveLookupMatch(
            titleKey: MediaTitleParser.titleKey(title: resolvedTitle, year: resolvedYear),
            provider: record.provider,
            providerID: record.providerID,
            title: resolvedTitle,
            year: resolvedYear,
            overview: extra?.overview,
            poster: posterRef,
            backdrop: backdropRef,
            hasEpisodeStills: isTMDB && media == .tv,
            details: nil
        )
    }

    private func fetchTMDBDetails(tmdb: TMDBClient, media: TMDBMediaType, providerID: String,
                                  lang: String, policy: DrivePicturePolicy, generation: Int) async -> DetailFetchResult {
        // Share the exact TitleDetailCache key with `FlayerTitleDetailService` so details already fetched
        // by the library require zero extra requests (and vice versa).
        let sharedKey = Self.sharedTitleCacheKey(media: media, providerID: providerID, lang: lang)
        let legacyKey = "drive/title/\(media.rawValue)/\(providerID)/\(lang)"
        if effectivePersistHistory(passed: policy), effectiveAllowsLookup(passed: policy),
           let cache = artworkStore?.detailCache {
            let now = clock()
            if let entry = cache.read(TMDBTitleDetails.self, key: sharedKey, generation: generation),
               entry.expiresAt > now {
                return .details(entry.value)
            }
            if let entry = cache.read(TMDBTitleDetails.self, key: legacyKey, generation: generation),
               entry.expiresAt > now {
                return .details(entry.value)
            }
        }
        guard effectiveAllowsLookup(passed: policy) else { return .disabled }

        let detailKey = DetailKey(media: media, providerID: providerID, language: lang)
        if let failedUntil = failedDetails[detailKey] {
            if failedUntil > clock() { return .failed }
            failedDetails[detailKey] = nil
        }
        if let running = detailTasks[detailKey] {
            let result = await running.value
            guard effectiveAllowsLookup(passed: policy) else { return .disabled }
            return result
        }

        let maySend = makeMaySend(passed: policy)
        let task = Task { [weak self] () -> DetailFetchResult in
            guard let self else { return .cancelled }
            return await self.performTMDBDetailsFetch(
                tmdb: tmdb, media: media, providerID: providerID, lang: lang,
                detailKey: detailKey, cacheKey: sharedKey, policy: policy,
                maySend: maySend, generation: generation
            )
        }
        detailTasks[detailKey] = task
        let result = await task.value
        if detailTasks[detailKey] == task { detailTasks[detailKey] = nil }
        guard effectiveAllowsLookup(passed: policy) else { return .disabled }
        return result
    }

    private func performTMDBDetailsFetch(tmdb: TMDBClient, media: TMDBMediaType, providerID: String,
                                         lang: String, detailKey: DetailKey, cacheKey: String,
                                         policy: DrivePicturePolicy,
                                         maySend: @escaping @Sendable () async -> Bool,
                                         generation: Int) async -> DetailFetchResult {
        let details: TMDBTitleDetails
        do {
            details = try await tmdb.titleDetails(media: media, providerID: providerID, language: lang,
                                                  isAllowed: maySend)
        } catch ArtworkOnlineError.disabled {
            return .disabled
        } catch is CancellationError {
            return .cancelled
        } catch {
            if generation == currentGeneration, effectiveAllowsLookup(passed: policy) {
                let now = clock()
                failedDetails[detailKey] = now.addingTimeInterval(Self.failureCacheLifetime)
                sweepFailureMemory(now: now)
            }
            return .failed
        }
        guard effectiveAllowsLookup(passed: policy) else { return .disabled }
        if effectivePersistHistory(passed: policy), generation == currentGeneration,
           let cache = artworkStore?.detailCache {
            let entry = TitleDetailCache.Entry(value: details, expiresAt: clock().addingTimeInterval(TitleDetailCache.lifetime))
            if let data = try? JSONEncoder().encode(entry), tmdb.detailCacheDataIsSafe(data),
               effectivePersistHistory(passed: policy) {
                cache.write(data, key: cacheKey, extension: "json", generation: generation)
            }
        }
        if media == .movie, effectivePersistHistory(passed: policy), generation == currentGeneration,
           let store = artworkStore {
            if details.collectionID == nil {
                _ = try? store.saveFilmNoCollection(memberID: providerID, checkedAt: clock(), persistHistory: true, ifGeneration: generation)
            } else {
                let nowFn = clock
                Task { [weak self] in
                    guard let self else { return }
                    _ = await ArtworkResolver.writeThroughFilmCollection(
                        movieID: providerID,
                        details: details,
                        tmdb: tmdb,
                        store: store,
                        language: lang,
                        generation: generation,
                        persistHistory: { [weak self] in await self?.effectivePersistHistory(passed: policy) ?? false },
                        isAllowed: { [weak self] in await self?.effectiveAllowsLookup(passed: policy) ?? false },
                        now: nowFn
                    )
                }
            }
        }
        return .details(details)
    }

    private func performSeasonLookup(match: DriveLookupMatch, season: Int, lang: String,
                                     originalLanguage: String?, policy: DrivePicturePolicy,
                                     tmdb: TMDBClient, generation: Int) async -> [DriveEpisodeStill] {
        let key = SeasonKey(providerID: match.providerID, season: season, language: lang)
        let sharedCacheKey = Self.sharedTitleCacheKey(media: .tv, providerID: match.providerID, lang: lang) + "/season/\(season)"
        let legacyCacheKey = "drive/season/\(match.providerID)/\(season)/\(lang)"
        if effectivePersistHistory(passed: policy), effectiveAllowsLookup(passed: policy),
           let cache = artworkStore?.detailCache {
            let now = clock()
            if let entry = cache.read(TMDBSeasonDetails.self, key: sharedCacheKey, generation: generation),
               entry.expiresAt > now {
                let mapped = Self.mapEpisodes(entry.value)
                seasonCache[key] = CachedSeasonEntry(episodes: mapped, expiresAt: nil)
                return mapped
            }
            if let entry = cache.read(TMDBSeasonDetails.self, key: legacyCacheKey, generation: generation),
               entry.expiresAt > now {
                let mapped = Self.mapEpisodes(entry.value)
                seasonCache[key] = CachedSeasonEntry(episodes: mapped, expiresAt: nil)
                return mapped
            }
        }
        guard effectiveAllowsLookup(passed: policy) else { return [] }
        let maySend = makeMaySend(passed: policy)
        let details: TMDBSeasonDetails
        do {
            details = try await tmdb.seasonDetails(providerID: match.providerID, seasonNumber: season,
                                                   language: lang, originalLanguage: originalLanguage,
                                                   isAllowed: maySend)
        } catch ArtworkOnlineError.disabled {
            return []
        } catch is CancellationError {
            return []
        } catch {
            // pct:B3 / core:S-7: remember failed season lookups (e.g. 404 or transport failure) in memory
            // for 60 s under the same key as success; never written to disk.
            if generation == currentGeneration, effectiveAllowsLookup(passed: policy) {
                let now = clock()
                seasonCache[key] = CachedSeasonEntry(episodes: [], expiresAt: now.addingTimeInterval(Self.failureCacheLifetime))
                sweepFailureMemory(now: now)
            }
            return []
        }
        guard effectiveAllowsLookup(passed: policy) else { return [] }
        let mapped = Self.mapEpisodes(details)
        if generation == currentGeneration {
            seasonCache[key] = CachedSeasonEntry(episodes: mapped, expiresAt: nil)
            if effectivePersistHistory(passed: policy), let cache = artworkStore?.detailCache {
                let entry = TitleDetailCache.Entry(value: details, expiresAt: clock().addingTimeInterval(TitleDetailCache.lifetime))
                if let data = try? JSONEncoder().encode(entry), tmdb.detailCacheDataIsSafe(data),
                   effectivePersistHistory(passed: policy) {
                    cache.write(data, key: sharedCacheKey, extension: "json", generation: generation)
                }
            }
        }
        return mapped
    }

    private func performImageDownload(ref: DriveArtworkRef, url: URL, service: ArtworkService, cacheKey: String,
                                      policy: DrivePicturePolicy, online: OnlineArtworkService,
                                      generation: Int) async -> Data? {
        guard effectiveAllowsLookup(passed: policy) else { return nil }
        let client: (any OnlineArtworkClient)?
        if service == .tmdb {
            client = online.tmdbClient()
        } else {
            client = online.providers().compactMap { $0 as? any OnlineArtworkClient }.first { $0.service == service }
        }
        guard let client, client.isAvailable else { return nil }
        let maySend = makeMaySend(passed: policy)
        let normalized: NormalizedArtwork
        do {
            let raw = try await client.fetchImage(at: url, maySend: maySend)
            normalized = try ArtworkImageNormalizer.normalize(raw)
        } catch ArtworkOnlineError.disabled {
            return nil
        } catch is CancellationError {
            return nil
        } catch {
            if generation == currentGeneration, effectiveAllowsLookup(passed: policy) {
                let now = clock()
                failedImages[ref] = now.addingTimeInterval(Self.failureCacheLifetime)
                sweepFailureMemory(now: now)
            }
            return nil
        }
        guard effectiveAllowsLookup(passed: policy) else { return nil }
        if effectivePersistHistory(passed: policy), generation == currentGeneration,
           let cache = artworkStore?.detailCache,
           online.tmdbClient()?.detailCacheDataIsSafe(normalized.data) ?? true {
            if effectivePersistHistory(passed: policy) {
                cache.write(normalized.data, key: cacheKey, extension: normalized.fileExtension, generation: generation)
            }
        }
        return normalized.data
    }

    private static func sharedTitleCacheKey(media: TMDBMediaType, providerID: String, lang: String) -> String {
        "\(media.rawValue)/\(providerID)/\(lang)"
    }

    private static func mapEpisodes(_ details: TMDBSeasonDetails) -> [DriveEpisodeStill] {
        details.episodes.map { episode in
            DriveEpisodeStill(
                episode: episode.number,
                title: episode.name,
                still: episode.still.map { DriveArtworkRef(provider: ArtworkService.tmdb.rawValue, id: "still:" + $0.path) }
            )
        }
    }

    /// Unified image cache key shared with `FlayerTitleDetailService` so each still/backdrop/poster downloads once (D5.5).
    static func sharedImageCacheKey(service: ArtworkService, url: URL) -> String {
        "online/image/\(service.rawValue)/\(url.absoluteString)"
    }

    private static func lookupCacheKey(query: DriveLookupQuery, lang: String) -> String {
        let year = query.year.map(String.init) ?? "-"
        return "drive/lookup/v2/\(query.kind.rawValue)/\(lang)/\(query.title)/\(year)"
    }

    static func resolveImageURL(_ ref: DriveArtworkRef, service: ArtworkService) -> URL? {
        if ref.id.hasPrefix("url:") {
            return ArtworkNetworkPolicy.imageURL(from: String(ref.id.dropFirst(4)), service: service)
        }
        guard service == .tmdb else { return nil }
        let parts = ref.id.split(separator: ":", maxSplits: 1)
        guard parts.count == 2, let kind = TMDBDetailImage.Kind(rawValue: String(parts[0])),
              let image = TMDBDetailImage(kind: kind, path: String(parts[1])) else { return nil }
        return image.url
    }

    // MARK: - Testing Hooks

    var failureMemoryCountsForTesting: (lookup: Int, season: Int, details: Int, images: Int) {
        (
            lookup: lookupCache.values.filter { $0.expiresAt != nil }.count,
            season: seasonCache.values.filter { $0.expiresAt != nil }.count,
            details: failedDetails.count,
            images: failedImages.count
        )
    }
}
