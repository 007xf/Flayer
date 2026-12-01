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

    private struct LookupKey: Hashable {
        let query: DriveLookupQuery
        let language: String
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
    }

    func lookup(_ query: DriveLookupQuery, policy: DrivePicturePolicy) async -> DriveLookupOutcome {
        guard effectiveAllowsLookup(passed: policy) else { return .notAllowed }
        guard let online, !online.isolated else { return .unavailable }
        let providers = online.providers()
        guard !providers.isEmpty else { return .unavailable }
        syncGeneration()

        let lang = TMDBDetailLanguage.interfaceCode(language())
        let key = LookupKey(query: query, language: lang)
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
            return await self.performLookup(query: query, lang: lang, policy: policy,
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
        let cacheKey = "drive/image/\(ref.provider)/\(url.absoluteString)"
        if effectivePersistHistory(passed: policy), let cache = artworkStore?.detailCache,
           let file = cache.imageFile(key: cacheKey, generation: generation),
           let data = try? Data(contentsOf: file), !data.isEmpty {
            return data
        }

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

    // MARK: Internals

    private var currentGeneration: Int { artworkStore?.currentGeneration ?? 0 }

    private func effectiveAllowsLookup(passed: DrivePicturePolicy) -> Bool {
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

    private func performLookup(query: DriveLookupQuery, lang: String, policy: DrivePicturePolicy,
                               online: OnlineArtworkService, providers: [any ArtworkProvider],
                               generation: Int) async -> DriveLookupOutcome {
        let key = LookupKey(query: query, language: lang)
        let cacheKey = Self.lookupCacheKey(query: query, lang: lang)
        if effectivePersistHistory(passed: policy), effectiveAllowsLookup(passed: policy),
           let cache = artworkStore?.detailCache,
           let entry = cache.read(CachedMatch.self, key: cacheKey, generation: generation),
           entry.expiresAt > clock() {
            var match = entry.value.match
            if match.details == nil, match.provider == ArtworkService.tmdb.rawValue,
               TMDBClient.validDetailProviderID(match.providerID) {
                let media: TMDBMediaType = match.hasEpisodeStills ? .tv : .movie
                let sharedKey = Self.sharedTitleCacheKey(media: media, providerID: match.providerID, lang: lang)
                if let cachedDetails = cache.read(TMDBTitleDetails.self, key: sharedKey, generation: generation),
                   cachedDetails.expiresAt > clock() {
                    match.details = cachedDetails.value
                }
            }
            if let orig = entry.value.originalLanguage { originalLanguages[match.providerID] = orig }
            lookupCache[key] = CachedLookupEntry(outcome: .matched(match), expiresAt: nil)
            return .matched(match)
        }

        // Pass strictly cleaned title, kind and local matching year (year stays local for candidate scoring and is never sent to providers).
        let guess: MediaKindGuess = query.kind == .series ? .series : .film
        let artworkQuery = ArtworkQuery(title: query.title, year: query.year, kind: guess)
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

            var overview: String?
            var posterRef: DriveArtworkRef? = DriveArtworkRef(provider: client.service.rawValue,
                                                              id: "url:" + rawMatch.imageURL.absoluteString)
            var backdropRef: DriveArtworkRef?
            var resolvedTitle = rawMatch.title
            var hasEpisodeStills = false
            var originalLang: String?
            var fetchedDetails: TMDBTitleDetails?
            var detailsFailed = false
            var detailsCancelled = false

            if client.service == .tmdb, let tmdb = client as? TMDBClient {
                let media: TMDBMediaType = rawMatch.contentFacts?.media ?? (query.kind == .series ? .tv : .movie)
                hasEpisodeStills = (media == .tv)
                if TMDBClient.validDetailProviderID(rawMatch.providerID) {
                    let detailResult = await fetchTMDBDetails(tmdb: tmdb, media: media, providerID: rawMatch.providerID,
                                                              lang: lang, policy: policy, generation: generation)
                    guard effectiveAllowsLookup(passed: policy) else { return .notAllowed }
                    switch detailResult {
                    case .details(let details):
                        fetchedDetails = details
                        if let title = details.title, !title.isEmpty { resolvedTitle = title }
                        overview = details.overview
                        originalLang = details.originalLanguage
                        if let poster = details.poster {
                            posterRef = DriveArtworkRef(provider: ArtworkService.tmdb.rawValue, id: "poster:" + poster.path)
                        }
                        if let backdrop = details.backdrop {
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
            if generation == currentGeneration {
                if detailsFailed {
                    // pct:S-1: a transient details failure must NOT freeze a details-less TMDB match
                    // for 30 days on disk — keep it in memory for 60 s only so later lookups retry details.
                    let now = clock()
                    lookupCache[key] = CachedLookupEntry(outcome: .matched(result),
                                                         expiresAt: now.addingTimeInterval(Self.failureCacheLifetime))
                    sweepFailureMemory(now: now)
                } else if !detailsCancelled {
                    lookupCache[key] = CachedLookupEntry(outcome: .matched(result), expiresAt: nil)
                    if effectivePersistHistory(passed: policy), effectiveAllowsLookup(passed: policy),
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
            return .matched(result)
        }

        guard effectiveAllowsLookup(passed: policy) else { return .notAllowed }
        if generation == currentGeneration {
            let now = clock()
            let expiry: Date? = sawTransportError ? now.addingTimeInterval(Self.failureCacheLifetime) : nil
            lookupCache[key] = CachedLookupEntry(outcome: .noMatch, expiresAt: expiry)
            if sawTransportError { sweepFailureMemory(now: now) }
        }
        return .noMatch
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

    private static func lookupCacheKey(query: DriveLookupQuery, lang: String) -> String {
        let year = query.year.map(String.init) ?? "-"
        return "drive/lookup/\(query.kind.rawValue)/\(lang)/\(query.title)/\(year)"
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
