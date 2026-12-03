import AppKit

enum TitleDetailUnavailableReason: Equatable, Sendable {
    case matchingOff
    case historyOff
    case isolated
    case noMatch
}

enum TitleDetailFreshness: Equatable, Sendable {
    case fresh
    case refreshing
    case stale
}

enum TitleDetailEnrichment<Value: Equatable & Sendable>: Equatable, Sendable {
    case none(TitleDetailUnavailableReason)
    case loading
    case ready(Value, freshness: TitleDetailFreshness)
    case unavailable

    var message: String? {
        switch self {
        case .none(.matchingOff): return TitleDetailText.matchingOff
        case .none(.historyOff): return FL("记录播放历史已关闭")
        case .none(.isolated), .unavailable: return TitleDetailText.unavailable
        case .none(.noMatch): return TitleDetailText.noMatch
        case .loading: return TitleDetailText.loading
        case .ready(_, .fresh): return nil
        case .ready(_, .refreshing): return TitleDetailText.refreshing
        case .ready(_, .stale): return TitleDetailText.stale
        }
    }
}

/// Local files and playback are available independently of the finite streams of TMDB updates.
@MainActor
final class FlayerTitleDetailService {
    private struct Match: Equatable, Sendable {
        let id: String
        let media: TMDBMediaType
    }

    private struct Context: Sendable {
        let key: String
        let memberKeys: [String]
        let fallbackMedia: TMDBMediaType
        let match: Match
        let language: String
        let generation: Int

        var titleKey: String { "\(match.media.rawValue)/\(match.id)/\(language)" }
    }

    private struct WorkKey: Hashable {
        let key: String
        let generation: Int
    }

    /// Active loads are shared by simultaneous page requests for the same provider data.
    private final class Loads<Value: Sendable> {
        var tasks: [WorkKey: Task<Value?, Never>] = [:]
    }

    private let reader: TitleDetailLocalReader
    private let discoverer: TitleDetailFolderDiscoverer?
    private let store: ArtworkStore?
    private let posters: FlayerPosterStore
    private let online: OnlineArtworkService?
    private let allowsMatching: @MainActor () -> Bool
    private let recordsHistory: @MainActor () -> Bool
    private let now: @Sendable () -> Date
    private let isPassive: Bool
    private let drives: any RemoteDriveResolving
    private let probeDurationClosure: (@Sendable (URL) async -> Double?)?

    private let titles = Loads<TMDBTitleDetails>()
    private let seasons = Loads<TMDBSeasonDetails>()
    private let seriesMovies = Loads<[TMDBMovieCandidate]>()
    private let images = Loads<URL>()

    init(reader: TitleDetailLocalReader, discoverer: TitleDetailFolderDiscoverer? = nil, store: ArtworkStore?,
         posters: FlayerPosterStore, online: OnlineArtworkService?,
         allowsMatching: @escaping @MainActor () -> Bool, recordsHistory: @escaping @MainActor () -> Bool,
         isPassive: Bool, now: @escaping @Sendable () -> Date = { Date() },
         drives: any RemoteDriveResolving = RemoteDriveRegistry.live,
         probeDuration: (@Sendable (URL) async -> Double?)? = nil) {
        self.reader = reader
        self.discoverer = discoverer
        self.store = store
        self.posters = posters
        self.online = online
        self.allowsMatching = allowsMatching
        self.recordsHistory = recordsHistory
        self.isPassive = isPassive
        self.now = now
        self.drives = drives
        self.probeDurationClosure = probeDuration
    }

    func clearDiscoveryCache() {
        discoverer?.clearCache()
    }

    func localDetails(for title: HomeTitle) async -> TitleDetailLocal {
        let posterFile = posters.publishedFile(for: title)
        let filmPosters = publishedFilmPosters(for: title)
        let reader = self.reader
        let store = self.store
        let work = Task.detached(priority: .userInitiated) {
            var file = posterFile
            if file == nil, let store, case .ready(_, let url) = store.lookup(key: title.key) {
                file = url
            }
            var resolvedFilmPosters = filmPosters
            if let store {
                for member in title.memberFilms where resolvedFilmPosters[member.title.key] == nil {
                    if case .ready(_, let url) = store.lookup(key: member.title.key) {
                        resolvedFilmPosters[member.title.key] = url
                    }
                }
            }
            return reader.readWithRawFiles(title: title, posterFile: file, filmPosterFiles: resolvedFilmPosters).local
        }
        return await withTaskCancellationHandler { await work.value } onCancel: { work.cancel() }
    }

    /// Returns the database result immediately, followed by the merged result once folder discovery finishes.
    /// Discovery is skipped completely when history is off or in passive mode, and cancelled on stream termination.
    func localDetailsUpdates(for title: HomeTitle) -> AsyncStream<TitleDetailLocal> {
        let posterFile = posters.publishedFile(for: title)
        let filmPosters = publishedFilmPosters(for: title)
        let allowDiscovery = recordsHistory() && !isPassive && discoverer != nil
        let reader = self.reader
        let store = self.store
        let discoverer = self.discoverer
        let recordsHistory = self.recordsHistory
        let drives = self.drives
        return AsyncStream { continuation in
            let task = Task {
                defer { continuation.finish() }
                let readWork = Task.detached(priority: .userInitiated) {
                    var file = posterFile
                    if file == nil, let store, case .ready(_, let url) = store.lookup(key: title.key) {
                        file = url
                    }
                    var resolvedFilmPosters = filmPosters
                    if let store {
                        for member in title.memberFilms where resolvedFilmPosters[member.title.key] == nil {
                            if case .ready(_, let url) = store.lookup(key: member.title.key) {
                                resolvedFilmPosters[member.title.key] = url
                            }
                        }
                    }
                    return reader.readWithRawFiles(title: title, posterFile: file, filmPosterFiles: resolvedFilmPosters)
                }
                let rawRead = await withTaskCancellationHandler { await readWork.value } onCancel: { readWork.cancel() }
                guard !Task.isCancelled else { return }
                let initial = rawRead.local
                continuation.yield(initial)
                guard allowDiscovery, let discoverer, recordsHistory(), !Task.isCancelled else { return }
                let keys = Set(title.memberKeys + [title.key])
                let isSeries = initial.kind == .series
                let existingFilmURLs = rawRead.rawFilms.flatMap(\.allURLs)
                let discoveryWork = Task.detached(priority: .userInitiated) {
                    let discovered = await discoverer.discoverAll(
                        existingFiles: rawRead.rawFiles,
                        existingFilmURLs: existingFilmURLs,
                        keys: keys,
                        isSeries: isSeries
                    )
                    guard !Task.isCancelled, !discovered.isEmpty else { return nil as TitleDetailLocal? }
                    var placements = rawRead.placementsByPath
                    if isSeries {
                        let unitFiles = discovered.units.flatMap(\.files)
                        let discoveredPaths = (discovered.episodeFiles + discovered.filmFiles + unitFiles)
                            .compactMap { MediaLibrary.placementPath(for: $0.url, drives: drives) }
                        if !discoveredPaths.isEmpty {
                            let extra = reader.readPlacements(paths: discoveredPaths)
                            placements.merge(extra) { _, new in new }
                        }
                    }
                    return Self.merging(
                        initial: initial,
                        rawFiles: rawRead.rawFiles,
                        rawFilms: rawRead.rawFilms,
                        discoveredEpisodes: discovered.episodeFiles,
                        discoveredFilms: discovered.filmFiles,
                        discoveredUnits: discovered.units,
                        placementsByPath: placements,
                        seriesKeys: rawRead.seriesKeys,
                        seriesTitles: rawRead.seriesTitles,
                        preferredFileID: rawRead.preferredFileID ?? title.resumeItem.id,
                        fileExists: reader.fileExists,
                        drives: drives
                    )
                }
                let merged = await withTaskCancellationHandler { await discoveryWork.value } onCancel: { discoveryWork.cancel() }
                guard !Task.isCancelled, recordsHistory(), let merged else { return }
                continuation.yield(merged)
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    private func publishedFilmPosters(for title: HomeTitle) -> [String: URL] {
        var result: [String: URL] = [:]
        for member in title.memberFilms {
            if let file = posters.publishedFile(for: member.title) {
                result[member.title.key] = file
            }
        }
        return result
    }

    /// Reads the database and completes folder discovery (when allowed), returning the final `TitleDetailLocal`.
    func localDetailsWithDiscovery(for title: HomeTitle) async -> TitleDetailLocal {
        var latest: TitleDetailLocal?
        for await detail in localDetailsUpdates(for: title) {
            latest = detail
        }
        if let latest { return latest }
        return await localDetails(for: title)
    }

    /// Reads the database, completes folder discovery, and builds the ordered playback queue off the main actor.
    func localDetailsAndQueue(for title: HomeTitle, playingURL: URL,
                              drives: any RemoteDriveResolving) async -> (detail: TitleDetailLocal, queue: [MediaSource]) {
        let detail = await localDetailsWithDiscovery(for: title)
        guard !Task.isCancelled else { return (detail, []) }
        let fileExists = reader.fileExists
        let work = Task.detached(priority: .userInitiated) {
            TitleDetailQueueBuilder.sources(for: detail, targetURL: playingURL, fileExists: fileExists, drives: drives)
        }
        let queue = await withTaskCancellationHandler { await work.value } onCancel: { work.cancel() }
        return (detail, queue)
    }

    nonisolated static func merging(initial: TitleDetailLocal, rawFiles: [TitleDetailFile]? = nil,
                                    discovered: [TitleDetailFile], preferredFileID: Int64?,
                                    fileExists: (URL) -> Bool = { FileManager.default.fileExists(atPath: $0.path) }) -> TitleDetailLocal {
        let combined = (rawFiles ?? initial.files) + discovered
        let preferred = preferredFileID.flatMap { id in combined.contains { $0.contains(fileID: id) } ? id : nil }
        return TitleDetailLocal(
            titleKey: initial.titleKey,
            displayTitle: initial.displayTitle,
            year: initial.year,
            kind: initial.kind,
            posterFile: initial.posterFile,
            files: combined,
            preferredFileID: preferred,
            matchedTitle: initial.matchedTitle,
            films: initial.films,
            initialFilmKey: initial.initialFilmKey,
            fileExists: fileExists
        )
    }

    nonisolated static func merging(
        initial: TitleDetailLocal,
        rawFiles: [TitleDetailFile],
        rawFilms: [TitleDetailMemberFilm],
        discoveredEpisodes: [TitleDetailFile],
        discoveredFilms: [TitleDetailFile],
        discoveredUnits: [TitleDetailDiscoveredUnit] = [],
        placementsByPath: [String: MediaPlacementRecord],
        seriesKeys: Set<String>,
        seriesTitles: [String],
        preferredFileID: Int64?,
        fileExists: (URL) -> Bool = { FileManager.default.fileExists(atPath: $0.path) },
        drives: any RemoteDriveResolving = RemoteDriveRegistry.live
    ) -> TitleDetailLocal {
        let combinedEpisodes = rawFiles + discoveredEpisodes
        let applied: (episodes: [TitleDetailFile], films: [TitleDetailMemberFilm])
        if initial.kind == .series && !initial.isDrive {
            applied = TitleDetailLocalReader.applyPlacements(
                episodeFiles: combinedEpisodes,
                memberFilms: rawFilms,
                discoveredFilmFiles: discoveredFilms,
                placementsByPath: placementsByPath,
                seriesKeys: seriesKeys,
                seriesTitles: seriesTitles,
                drives: drives
            )
        } else {
            applied = (combinedEpisodes, [])
        }
        let preferred = preferredFileID.flatMap { id in applied.episodes.contains { $0.contains(fileID: id) } ? id : nil }
        return TitleDetailLocal(
            titleKey: initial.titleKey,
            displayTitle: initial.displayTitle,
            year: initial.year,
            kind: initial.kind,
            posterFile: initial.posterFile,
            files: applied.episodes,
            preferredFileID: preferred,
            matchedTitle: initial.matchedTitle,
            films: applied.films,
            initialFilmKey: initial.initialFilmKey,
            discoveredUnits: initial.kind == .series && !initial.isDrive ? discoveredUnits : [],
            fileExists: fileExists
        )
    }

    func localBackdrop(for detail: TitleDetailLocal, pixelWidth: Int = 780) async -> NSImage? {
        if let file = detail.backdropFile, let image = await posters.image(at: file, pixelWidth: pixelWidth) {
            return image
        }
        guard !isPassive, let source = detail.backdropSource, !Task.isCancelled else { return nil }
        return await FlayerThumbnailCache.shared.image(for: source, width: pixelWidth)
    }

    /// In-memory duration probe cache kept across page reopens within the session (cleared on cache/history generation bump).
    private var probedDurationCache: (generation: Int, values: [String: Double?]) = (-1, [:])

    /// Reads any cached duration probe result for `url` without starting a new probe.
    func cachedProbedDuration(for url: URL) -> Double? {
        guard !isPassive, recordsHistory() else { return nil }
        let generation = store?.currentGeneration ?? 0
        guard probedDurationCache.generation == generation else { return nil }
        let key = TitleDetailFolderDiscoverer.normalizedPath(for: url)
        return probedDurationCache.values[key] ?? nil
    }

    /// True when `url` has already been probed (succeeded or failed) in the current generation.
    func hasCachedDurationProbe(for url: URL) -> Bool {
        guard !isPassive, recordsHistory() else { return false }
        let generation = store?.currentGeneration ?? 0
        guard probedDurationCache.generation == generation else { return false }
        let key = TitleDetailFolderDiscoverer.normalizedPath(for: url)
        return probedDurationCache.values.keys.contains(key)
    }

    /// Probes the duration (in seconds) of a local file or already-connected drive file for length fallback (Decision 3).
    /// Results are cached in memory across page opens (capped to 512 entries); skipped when passive or when history is off;
    /// never launches QuarkFS.
    func probeDuration(for url: URL) async -> Double? {
        guard !isPassive, recordsHistory(), !Task.isCancelled else { return nil }
        let generation = store?.currentGeneration ?? 0
        let key = TitleDetailFolderDiscoverer.normalizedPath(for: url)
        if probedDurationCache.generation == generation, let cached = probedDurationCache.values[key] {
            return cached
        }
        let result: Double?
        if let custom = probeDurationClosure {
            result = await custom(url)
        } else {
            let drives = self.drives
            result = await PosterFrameSampler.probeDuration(for: url, drives: drives)
        }
        guard !Task.isCancelled, (store?.currentGeneration ?? 0) == generation else { return result }
        if probedDurationCache.generation != generation {
            probedDurationCache = (generation, [:])
        }
        if probedDurationCache.values.count >= 512 {
            probedDurationCache.values.removeAll(keepingCapacity: true)
        }
        probedDurationCache.values[key] = (result ?? 0) > 0 ? result : nil
        return (result ?? 0) > 0 ? result : nil
    }

    func titleDetails(for title: HomeTitle, language: String = FlayerL10n.current.rawValue)
        -> AsyncStream<TitleDetailEnrichment<TMDBTitleDetails>> {
        updates(for: title, language: language, loads: titles, cacheKey: { $0.titleKey }) { context, client in
            try await ArtworkRequestLane.$current.withValue(.interactive) {
                try await self.fetchTitle(in: context, client: client)
            }
        }
    }

    /// Call on selection of a numbered TV season. Season 0 is the specials season.
    func seasonDetails(for title: HomeTitle, seasonNumber: Int, originalLanguage: String? = nil,
                       language: String = FlayerL10n.current.rawValue) -> AsyncStream<TitleDetailEnrichment<TMDBSeasonDetails>> {
        updates(for: title, language: language, loads: seasons, cacheKey: { context in
            guard context.match.media == .tv, seasonNumber >= 0 else { return nil }
            return context.titleKey + "/season/\(seasonNumber)"
        }) { context, client in
            let lang: String?
            if let originalLanguage {
                lang = originalLanguage
            } else if let entry = await self.cached(TMDBTitleDetails.self, key: context.titleKey, context: context) {
                lang = entry.value.originalLanguage
            } else {
                let details = await self.refresh(key: context.titleKey, context: context, loads: self.titles, fetch: self.fetchTitle)
                lang = details?.originalLanguage
            }
            guard self.isCurrent(context) else { throw ArtworkOnlineError.disabled }
            return try await ArtworkRequestLane.$current.withValue(.interactive) {
                try await client.seasonDetails(providerID: context.match.id, seasonNumber: seasonNumber,
                                               language: context.language, originalLanguage: lang,
                                               isAllowed: { await self.isCurrent(context) })
            }
        }
    }

    /// Searches TMDB movies for a matched TV series using ONLY the series' TMDB `title` (and `originalTitle`),
    /// never a file or folder name. Cached per series in `TitleDetailCache` for 7 days (Decision 5).
    func seriesMovieCandidates(
        for title: HomeTitle,
        seriesTitles: [String],
        seriesYear: Int? = nil,
        seriesFacts: PosterContentFacts? = nil,
        language: String = FlayerL10n.current.rawValue
    ) -> AsyncStream<TitleDetailEnrichment<[TMDBMovieCandidate]>> {
        updates(for: title, language: language, loads: seriesMovies, cacheKey: { context in
            guard context.match.media == .tv else { return nil }
            return "series-movies/\(context.match.id)/\(context.language)"
        }) { context, client in
            try await ArtworkRequestLane.$current.withValue(.interactive) {
                try await client.searchSeriesMovies(
                    titles: seriesTitles,
                    language: context.language,
                    seriesYear: seriesYear,
                    seriesFacts: seriesFacts,
                    isAllowed: { await self.isCurrent(context) }
                )
            }
        }
    }

    /// Fetches TMDB movie details by movie ID (for a matched/selected member film or when candidate runtime is
    /// needed for a length decision). Shares the `movie/<id>/<language>` cache entries in `TitleDetailCache`.
    func movieDetails(
        movieID: String,
        language: String = FlayerL10n.current.rawValue
    ) -> AsyncStream<TitleDetailEnrichment<TMDBTitleDetails>> {
        if let reason = unavailableReason {
            return AsyncStream { continuation in
                continuation.yield(.none(reason))
                continuation.finish()
            }
        }
        guard TMDBClient.validDetailProviderID(movieID), let generation = store?.currentGeneration else {
            return AsyncStream { continuation in
                continuation.yield(.none(.noMatch))
                continuation.finish()
            }
        }
        let code = TMDBDetailLanguage.interfaceCode(language)
        let key = "movie/\(movieID)/\(code)"
        return AsyncStream { continuation in
            let task = Task {
                defer { continuation.finish() }
                let entry = await self.cachedByGeneration(TMDBTitleDetails.self, key: key, generation: generation)
                guard !Task.isCancelled else { return }
                guard self.isMovieCurrent(generation: generation) else {
                    continuation.yield(self.changedState())
                    return
                }
                if let entry, entry.expiresAt > self.now() {
                    continuation.yield(.ready(entry.value, freshness: .fresh))
                    return
                }
                continuation.yield(entry.map { .ready($0.value, freshness: .refreshing) } ?? .loading)
                let result = await self.loadByGeneration(key: key, generation: generation, loads: self.titles) { client in
                    let value = try await ArtworkRequestLane.$current.withValue(.interactive) {
                        try await client.titleDetails(
                            media: .movie,
                            providerID: movieID,
                            language: code,
                            isAllowed: { await self.isMovieCurrent(generation: generation) }
                        )
                    }
                    guard self.isMovieCurrent(generation: generation) else { return nil }
                    let cached = TitleDetailCache.Entry(value: value, expiresAt: self.now().addingTimeInterval(TitleDetailCache.lifetime))
                    guard let data = try? JSONEncoder().encode(cached), client.detailCacheDataIsSafe(data) else { return nil }
                    self.store?.detailCache.write(data, key: key, extension: "json", generation: generation)
                    return value
                }
                guard !Task.isCancelled else { return }
                if !self.isMovieCurrent(generation: generation) {
                    continuation.yield(self.changedState())
                } else if let result {
                    continuation.yield(.ready(result, freshness: .fresh))
                } else {
                    continuation.yield(entry.map { .ready($0.value, freshness: .stale) } ?? .unavailable)
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    /// Fetches TMDB TV series details by TV ID (used for `.related` groups and short web-series film units).
    /// Shares the `tv/<id>/<language>` cache entries in `TitleDetailCache` with standalone Home pages and Drive Browser.
    func tvDetails(
        tvID: String,
        language: String = FlayerL10n.current.rawValue
    ) -> AsyncStream<TitleDetailEnrichment<TMDBTitleDetails>> {
        if let reason = unavailableReason {
            return AsyncStream { continuation in
                continuation.yield(.none(reason))
                continuation.finish()
            }
        }
        guard TMDBClient.validDetailProviderID(tvID), let generation = store?.currentGeneration else {
            return AsyncStream { continuation in
                continuation.yield(.none(.noMatch))
                continuation.finish()
            }
        }
        let code = TMDBDetailLanguage.interfaceCode(language)
        let key = "tv/\(tvID)/\(code)"
        return AsyncStream { continuation in
            let task = Task {
                defer { continuation.finish() }
                let entry = await self.cachedByGeneration(TMDBTitleDetails.self, key: key, generation: generation)
                guard !Task.isCancelled else { return }
                guard self.isMovieCurrent(generation: generation) else {
                    continuation.yield(self.changedState())
                    return
                }
                if let entry, entry.expiresAt > self.now() {
                    continuation.yield(.ready(entry.value, freshness: .fresh))
                    return
                }
                continuation.yield(entry.map { .ready($0.value, freshness: .refreshing) } ?? .loading)
                let result = await self.loadByGeneration(key: key, generation: generation, loads: self.titles) { client in
                    let value = try await ArtworkRequestLane.$current.withValue(.interactive) {
                        try await client.titleDetails(
                            media: .tv,
                            providerID: tvID,
                            language: code,
                            isAllowed: { await self.isMovieCurrent(generation: generation) }
                        )
                    }
                    guard self.isMovieCurrent(generation: generation) else { return nil }
                    let cached = TitleDetailCache.Entry(value: value, expiresAt: self.now().addingTimeInterval(TitleDetailCache.lifetime))
                    guard let data = try? JSONEncoder().encode(cached), client.detailCacheDataIsSafe(data) else { return nil }
                    self.store?.detailCache.write(data, key: key, extension: "json", generation: generation)
                    return value
                }
                guard !Task.isCancelled else { return }
                if !self.isMovieCurrent(generation: generation) {
                    continuation.yield(self.changedState())
                } else if let result {
                    continuation.yield(.ready(result, freshness: .fresh))
                } else {
                    continuation.yield(entry.map { .ready($0.value, freshness: .stale) } ?? .unavailable)
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    /// Fetches TMDB TV season episodes by TV ID (called lazily when a `.related` group is selected).
    /// Shares the `tv/<id>/<language>/season/<n>` cache entries in `TitleDetailCache`.
    func tvSeasonDetails(
        tvID: String,
        seasonNumber: Int,
        originalLanguage: String? = nil,
        language: String = FlayerL10n.current.rawValue
    ) -> AsyncStream<TitleDetailEnrichment<TMDBSeasonDetails>> {
        if let reason = unavailableReason {
            return AsyncStream { continuation in
                continuation.yield(.none(reason))
                continuation.finish()
            }
        }
        guard TMDBClient.validDetailProviderID(tvID), seasonNumber >= 0, let generation = store?.currentGeneration else {
            return AsyncStream { continuation in
                continuation.yield(.none(.noMatch))
                continuation.finish()
            }
        }
        let code = TMDBDetailLanguage.interfaceCode(language)
        let key = "tv/\(tvID)/\(code)/season/\(seasonNumber)"
        return AsyncStream { continuation in
            let task = Task {
                defer { continuation.finish() }
                let entry = await self.cachedByGeneration(TMDBSeasonDetails.self, key: key, generation: generation)
                guard !Task.isCancelled else { return }
                guard self.isMovieCurrent(generation: generation) else {
                    continuation.yield(self.changedState())
                    return
                }
                if let entry, entry.expiresAt > self.now() {
                    continuation.yield(.ready(entry.value, freshness: .fresh))
                    return
                }
                continuation.yield(entry.map { .ready($0.value, freshness: .refreshing) } ?? .loading)
                let result = await self.loadByGeneration(key: key, generation: generation, loads: self.seasons) { client in
                    let value = try await ArtworkRequestLane.$current.withValue(.interactive) {
                        try await client.seasonDetails(
                            providerID: tvID,
                            seasonNumber: seasonNumber,
                            language: code,
                            originalLanguage: originalLanguage,
                            isAllowed: { await self.isMovieCurrent(generation: generation) }
                        )
                    }
                    guard self.isMovieCurrent(generation: generation) else { return nil }
                    let cached = TitleDetailCache.Entry(value: value, expiresAt: self.now().addingTimeInterval(TitleDetailCache.lifetime))
                    guard let data = try? JSONEncoder().encode(cached), client.detailCacheDataIsSafe(data) else { return nil }
                    self.store?.detailCache.write(data, key: key, extension: "json", generation: generation)
                    return value
                }
                guard !Task.isCancelled else { return }
                if !self.isMovieCurrent(generation: generation) {
                    continuation.yield(self.changedState())
                } else if let result {
                    continuation.yield(.ready(result, freshness: .fresh))
                } else {
                    continuation.yield(entry.map { .ready($0.value, freshness: .stale) } ?? .unavailable)
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    /// Snapshot of local placements, artwork rows, shared match-cache rows, poster files, and parent anchor facts
    /// read once per load off the main actor (S6).
    struct UnitOfflineState: Sendable {
        var placements: [String: MediaPlacementRecord] = [:]
        var artwork: [String: ArtworkRecord] = [:]
        var cache: [String: OnlineMatchCacheRecord] = [:]
        var posterFiles: [String: URL] = [:]
        var anchorProvider: String? = nil
        var anchorProviderID: String? = nil
        var anchorGenreIDs: [Int] = []
    }

    /// Reads local placements, artwork records, and shared `online_match_cache` rows for discovered subfolder units
    /// OFF the main actor (S6: never blocks the main actor during recomputes; 0 network requests).
    func loadUnitOfflineState(
        for units: [TitleDetailDiscoveredUnit],
        anchorKey: String = ""
    ) async -> UnitOfflineState {
        let store = self.store
        let drives = self.drives
        guard let store, (!units.isEmpty || !anchorKey.isEmpty) else { return UnitOfflineState() }
        return await Task.detached(priority: .utility) {
            Self.readUnitOfflineStateSync(store: store, drives: drives, units: units, anchorKey: anchorKey)
        }.value
    }

    private nonisolated static func readUnitOfflineStateSync(
        store: ArtworkStore,
        drives: any RemoteDriveResolving,
        units: [TitleDetailDiscoveredUnit],
        anchorKey: String
    ) -> UnitOfflineState {
        var state = UnitOfflineState()
        if !anchorKey.isEmpty {
            if let art = store.record(forKey: anchorKey), art.userLocked || art.source == .online, !art.providerID.isEmpty {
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
    }

    /// Persists known folder classifications (`unit_role = "film"` / `"series"`) onto existing shared match-cache rows
    /// when the series page lists a folder that Home/Drive previously cached with `unit_role = nil` (B1, N5).
    func persistKnownUnitRoles(_ records: [OnlineMatchCacheRecord]) async -> Bool {
        guard !isPassive, recordsHistory(), allowsMatching(), let store, !records.isEmpty else { return false }
        let generation = store.currentGeneration
        return await Task.detached(priority: .utility) {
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
    }

    /// Runs unified online unit resolution (D2.3.4, S2, S3, N4, A1–A4) with injected fetchers and a single per-page budget.
    func resolveUnitsOnline(
        offline: SeriesUnitResolver.OfflineResolutionOutput,
        anchor: SeriesUnitResolver.AnchorContext,
        movieCandidates: [TMDBMovieCandidate] = [],
        movieDetails: [String: TMDBTitleDetails] = [:],
        preloadedBangumiRelations: [BangumiRelatedSubject]? = nil,
        budget: UnitResolutionBudget = UnitResolutionBudget(),
        language: String = FlayerL10n.current.rawValue
    ) async -> SeriesUnitResolver.OnlineResolutionOutput {
        guard unavailableReason == nil,
              !offline.needsCompositeSearch.isEmpty,
              let generation = store?.currentGeneration else {
            return SeriesUnitResolver.OnlineResolutionOutput()
        }
        let tmdb = online?.tmdbClient()
        let bangumi = online?.bangumiClient()
        guard (tmdb?.isAvailable == true) || (bangumi?.isAvailable == true) else {
            return SeriesUnitResolver.OnlineResolutionOutput()
        }
        let persist = recordsHistory()
        let fetchers = UnitResolverFetchers.live(
            tmdb: tmdb,
            bangumi: bangumi,
            store: store,
            language: language,
            generation: generation,
            persistHistory: persist,
            isAllowed: { await self.isMovieCurrent(generation: generation) },
            now: now
        )
        return await ArtworkRequestLane.$current.withValue(.interactive) {
            await SeriesUnitResolver.resolveOnline(
                offline: offline,
                anchor: anchor,
                movieCandidates: movieCandidates,
                movieDetails: movieDetails,
                preloadedBangumiRelations: preloadedBangumiRelations,
                fetchers: fetchers,
                budget: budget
            )
        }
    }

    /// Downloads and caches a non-TMDB remote poster (e.g. Bangumi fallback cover in A3) through the shared queue & image cache.
    func remotePosterImage(url: URL, provider: String, pixelWidth: Int) async -> NSImage? {
        guard unavailableReason == nil,
              let service = ArtworkService(rawValue: provider),
              let cache = store?.detailCache,
              let generation = store?.currentGeneration,
              let online, !online.isolated,
              ArtworkNetworkPolicy.permits(url, service: service, isImage: true) else { return nil }
        let cacheKey = LiveDriveOnlineLookup.sharedImageCacheKey(service: service, url: url)
        let existing = await Task.detached(priority: .utility) {
            cache.imageFile(key: cacheKey, generation: generation)
        }.value
        guard isMovieCurrent(generation: generation), !Task.isCancelled else { return nil }
        let file: URL?
        if let existing {
            file = existing
        } else {
            let client: (any OnlineArtworkClient)? = online.providers().compactMap { $0 as? any OnlineArtworkClient }.first { $0.service == service }
            guard let client, client.isAvailable else { return nil }
            let fetched: Data? = try? await ArtworkRequestLane.$current.withValue(.interactive) {
                try await client.fetchImage(at: url, maySend: { await self.isMovieCurrent(generation: generation) })
            }
            guard let fetched, isMovieCurrent(generation: generation), !Task.isCancelled,
                  let normalized = try? ArtworkImageNormalizer.normalize(fetched) else { return nil }
            if recordsHistory() {
                file = cache.write(normalized.data, key: cacheKey, extension: normalized.fileExtension, generation: generation)
            } else {
                return NSImage(data: normalized.data)
            }
        }
        guard let file, isMovieCurrent(generation: generation), !Task.isCancelled else { return nil }
        let decoded = await posters.image(at: file, pixelWidth: pixelWidth, cacheGeneration: generation)
        return isMovieCurrent(generation: generation) && !Task.isCancelled ? decoded : nil
    }

    /// Pass an image returned in the TMDB payload. Uses the bounded artwork downloader, unified image cache key
    /// shared with Drive Browser (D5.5), and the shared poster decoder.
    func onlineImage(_ image: TMDBDetailImage, for title: HomeTitle, pixelWidth: Int,
                     language: String = FlayerL10n.current.rawValue,
                     priority: ArtworkRequestPriority = .background) async -> NSImage? {
        guard unavailableReason == nil, let cache = store?.detailCache, let address = image.url else { return nil }
        let unifiedKey = LiveDriveOnlineLookup.sharedImageCacheKey(service: .tmdb, url: address)
        if let context = context(for: title, language: language) {
            let legacyKey = context.titleKey + "/image/" + address.absoluteString
            let existing = await Task.detached(priority: .utility) {
                cache.imageFile(key: unifiedKey, generation: context.generation)
                    ?? cache.imageFile(key: legacyKey, generation: context.generation)
            }.value
            guard isCurrent(context), !Task.isCancelled else { return nil }
            let file: URL?
            if let existing {
                file = existing
            } else {
                file = await load(key: unifiedKey, context: context, loads: images) { client in
                    let normalized = try await ArtworkRequestLane.$current.withValue(priority) {
                        try await client.detailImage(image, isAllowed: { await self.isCurrent(context) })
                    }
                    guard self.isCurrent(context), client.detailCacheDataIsSafe(normalized.data) else { return nil }
                    return cache.write(normalized.data, key: unifiedKey, extension: normalized.fileExtension, generation: context.generation)
                }
            }
            guard let file, isCurrent(context), !Task.isCancelled else { return nil }
            let decoded = await posters.image(at: file, pixelWidth: pixelWidth, cacheGeneration: context.generation)
            return isCurrent(context) && !Task.isCancelled ? decoded : nil
        }
        // Fallback for a member film or related series whose own TMDB ID is matched even if the parent series has no TMDB match.
        return await onlineImageByGeneration(image, pixelWidth: pixelWidth, language: language, priority: priority)
    }

    private func onlineImageByGeneration(_ image: TMDBDetailImage, pixelWidth: Int, language: String,
                                         priority: ArtworkRequestPriority = .background) async -> NSImage? {
        guard unavailableReason == nil, let generation = store?.currentGeneration,
              let cache = store?.detailCache, let address = image.url else { return nil }
        let code = TMDBDetailLanguage.interfaceCode(language)
        let unifiedKey = LiveDriveOnlineLookup.sharedImageCacheKey(service: .tmdb, url: address)
        let legacyKey = "detail-image/\(code)/" + address.absoluteString
        let existing = await Task.detached(priority: .utility) {
            cache.imageFile(key: unifiedKey, generation: generation)
                ?? cache.imageFile(key: legacyKey, generation: generation)
        }.value
        guard isMovieCurrent(generation: generation), !Task.isCancelled else { return nil }
        let file: URL?
        if let existing {
            file = existing
        } else {
            file = await loadByGeneration(key: unifiedKey, generation: generation, loads: images) { client in
                let normalized = try await ArtworkRequestLane.$current.withValue(priority) {
                    try await client.detailImage(image, isAllowed: { await self.isMovieCurrent(generation: generation) })
                }
                guard self.isMovieCurrent(generation: generation), client.detailCacheDataIsSafe(normalized.data) else { return nil }
                return cache.write(normalized.data, key: unifiedKey, extension: normalized.fileExtension, generation: generation)
            }
        }
        guard let file, isMovieCurrent(generation: generation), !Task.isCancelled else { return nil }
        let decoded = await posters.image(at: file, pixelWidth: pixelWidth, cacheGeneration: generation)
        return isMovieCurrent(generation: generation) && !Task.isCancelled ? decoded : nil
    }

    private var unavailableReason: TitleDetailUnavailableReason? {
        guard allowsMatching() else { return .matchingOff }
        guard recordsHistory() else { return .historyOff }
        guard !isPassive, let online, !online.isolated else { return .isolated }
        return online.isEnabled ? nil : .matchingOff
    }

    private func match(key: String, memberKeys: [String], fallback: TMDBMediaType) -> Match? {
        guard let store else { return nil }
        let records = store.records(forKeys: [key] + memberKeys)
        func matched(_ record: ArtworkRecord) -> Match? {
            guard record.source == .online, record.provider == ArtworkService.tmdb.rawValue,
                  TMDBClient.validDetailProviderID(record.providerID) else { return nil }
            return Match(id: record.providerID, media: record.contentFacts?.media ?? fallback)
        }
        if let canonical = records[key], canonical.source == .online || canonical.userLocked {
            return matched(canonical)
        }
        let aliasMatches = memberKeys.compactMap { records[$0].flatMap(matched) }
        if let first = aliasMatches.first, aliasMatches.allSatisfy({ $0 == first }) {
            return first
        }
        // D5.2: also consult shared `online_match_cache` (e.g. matched earlier in Drive Browser).
        let cacheKind = fallback == .tv ? "series" : "film"
        for candidateKey in [key] + memberKeys {
            if let cached = store.onlineMatch(forKey: candidateKey, kind: cacheKind),
               !cached.isMiss, cached.provider == ArtworkService.tmdb.rawValue,
               TMDBClient.validDetailProviderID(cached.providerID) {
                return Match(id: cached.providerID, media: cached.contentFacts?.media ?? fallback)
            }
        }
        return nil
    }

    private func context(for title: HomeTitle, language: String) -> Context? {
        guard let generation = store?.currentGeneration else { return nil }
        let fallback: TMDBMediaType = title.kind == .series ? .tv : .movie
        guard let match = match(key: title.key, memberKeys: title.memberKeys, fallback: fallback) else { return nil }
        return Context(key: title.key, memberKeys: title.memberKeys, fallbackMedia: fallback, match: match,
                       language: TMDBDetailLanguage.interfaceCode(language), generation: generation)
    }

    private func isCurrent(_ context: Context) -> Bool {
        unavailableReason == nil && store?.currentGeneration == context.generation && hasMatch(context)
    }

    private func isMovieCurrent(generation: Int) -> Bool {
        unavailableReason == nil && store?.currentGeneration == generation
    }

    private func hasMatch(_ context: Context) -> Bool {
        match(key: context.key, memberKeys: context.memberKeys, fallback: context.fallbackMedia) == context.match
    }

    private func changedState<Value>() -> TitleDetailEnrichment<Value> where Value: Equatable & Sendable {
        if let reason = unavailableReason { return .none(reason) }
        return .unavailable
    }

    private func fetchTitle(in context: Context, client: TMDBClient) async throws -> TMDBTitleDetails {
        try await client.titleDetails(media: context.match.media, providerID: context.match.id, language: context.language,
                                      isAllowed: { await self.isCurrent(context) })
    }

    private func cached<Value: Codable & Sendable>(_ type: Value.Type, key: String, context: Context) async
        -> TitleDetailCache.Entry<Value>? {
        await cachedByGeneration(type, key: key, generation: context.generation)
    }

    private func cachedByGeneration<Value: Codable & Sendable>(_ type: Value.Type, key: String, generation: Int) async
        -> TitleDetailCache.Entry<Value>? {
        guard let cache = store?.detailCache else { return nil }
        return await Task.detached(priority: .utility) { cache.read(type, key: key, generation: generation) }.value
    }

    private func updates<Value: Codable & Equatable & Sendable>(
        for title: HomeTitle, language: String, loads: Loads<Value>, cacheKey: (Context) -> String?,
        fetch: @escaping @MainActor (Context, TMDBClient) async throws -> Value
    ) -> AsyncStream<TitleDetailEnrichment<Value>> {
        if let reason = unavailableReason {
            return AsyncStream { continuation in
                continuation.yield(.none(reason))
                continuation.finish()
            }
        }
        guard let context = context(for: title, language: language), let key = cacheKey(context) else {
            return AsyncStream { continuation in
                continuation.yield(.none(.noMatch))
                continuation.finish()
            }
        }
        return AsyncStream { continuation in
            let task = Task {
                defer { continuation.finish() }
                let entry = await cached(Value.self, key: key, context: context)
                guard !Task.isCancelled else { return }
                guard isCurrent(context) else {
                    continuation.yield(changedState())
                    return
                }
                if let entry, entry.expiresAt > now() {
                    continuation.yield(.ready(entry.value, freshness: .fresh))
                    return
                }
                continuation.yield(entry.map { .ready($0.value, freshness: .refreshing) } ?? .loading)
                let result = await refresh(key: key, context: context, loads: loads, fetch: fetch)
                guard !Task.isCancelled else { return }
                if !isCurrent(context) {
                    continuation.yield(changedState())
                } else if let result {
                    continuation.yield(.ready(result, freshness: .fresh))
                } else {
                    continuation.yield(entry.map { .ready($0.value, freshness: .stale) } ?? .unavailable)
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    private func refresh<Value: Codable & Sendable>(
        key: String, context: Context, loads: Loads<Value>,
        fetch: @escaping @MainActor (Context, TMDBClient) async throws -> Value
    ) async -> Value? {
        await load(key: key, context: context, loads: loads) { client in
            let value = try await fetch(context, client)
            guard self.isCurrent(context) else { return nil }
            let entry = TitleDetailCache.Entry(value: value, expiresAt: self.now().addingTimeInterval(TitleDetailCache.lifetime))
            guard let data = try? JSONEncoder().encode(entry), client.detailCacheDataIsSafe(data) else { return nil }
            self.store?.detailCache.write(data, key: key, extension: "json", generation: context.generation)
            return value
        }
    }

    private func load<Value: Sendable>(key: String, context: Context, loads: Loads<Value>,
                                       operation: @escaping @MainActor (TMDBClient) async throws -> Value?) async -> Value? {
        let work = WorkKey(key: key, generation: context.generation)
        if let running = loads.tasks[work] { return await running.value }
        guard isCurrent(context), !Task.isCancelled, let client = online?.tmdbClient() else { return nil }
        let task = Task {
            defer { loads.tasks[work] = nil }
            guard isCurrent(context) else { return nil as Value? }
            return try? await operation(client)
        }
        loads.tasks[work] = task
        return await task.value
    }

    private func loadByGeneration<Value: Sendable>(
        key: String,
        generation: Int,
        loads: Loads<Value>,
        operation: @escaping @MainActor (TMDBClient) async throws -> Value?
    ) async -> Value? {
        let work = WorkKey(key: key, generation: generation)
        if let running = loads.tasks[work] { return await running.value }
        guard isMovieCurrent(generation: generation), !Task.isCancelled, let client = online?.tmdbClient() else { return nil }
        let task = Task {
            defer { loads.tasks[work] = nil }
            guard isMovieCurrent(generation: generation) else { return nil as Value? }
            return try? await operation(client)
        }
        loads.tasks[work] = task
        return await task.value
    }
}
