import AppKit

enum TitleDetailUnavailableReason: Equatable, Sendable {
    case matchingOff
    case noticeUnanswered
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
        case .none(.noticeUnanswered): return TitleDetailText.noticeUnanswered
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
    private typealias Match = StoredTitleMatch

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
    private let awaitingPosterAnswer: @MainActor () -> Bool
    private let allowsMatching: @MainActor () -> Bool
    private let recordsHistory: @MainActor () -> Bool
    private let now: @Sendable () -> Date
    private let isPassive: Bool
    private let drives: any RemoteDriveResolving
    private let probeDurationClosure: (@Sendable (URL) async -> Double?)?
    private let growthCheck: MediaLibrary.LocalFileGrowthCheck
    private static let imageExtensions: Set<String> = ["jpg", "jpeg", "png", "webp", "heic", "heif", "tiff", "tif", "bmp", "gif"]
    /// The automatic folder-season pass (070-decision §2), injected by `FlayerHomeService`: given an anchor key and every
    /// episode file of its page (database rows and discovered files) it reports whether it actually ran and any splits it wrote.
    /// Nil: no pass.
    var evaluateAutoSplits: (@MainActor (String, [ArtworkItem]) async -> AutoSplitPassResult)?
    var requestChapterCounts: (@MainActor ([TitleDetailFile]) -> Void)?
    /// What the pass last saw and actually evaluated for a key (per session), so reopening an unchanged page does not ask again.
    private var autoSplitSignatures: [String: Int] = [:]
    /// Per-key backoff timestamp after an incomplete auto-split pass (cleared after 10 minutes or on online config change, C1).
    private var incompleteAutoSplitRetryAfter: [String: (signature: Int, until: Date)] = [:]
    /// Bumped on every `invalidate(keys:)` so an in-flight pass invalidated mid-run does not record a stale signature.
    private var autoSplitInvalidationGeneration: [String: Int] = [:]
    /// Active automatic split passes keyed by anchor key; entries remove themselves on completion so memory stays bounded.
    private var autoSplitTasks: [String: (id: UUID, signature: Int, generation: Int, task: Task<Void, Never>)] = [:]
    /// Latest newer file set that arrived while a pass for the same key was already in flight (N15).
    private var pendingAutoSplit: [String: (title: HomeTitle, signature: Int, files: [ArtworkItem], allowsAutoSplit: @MainActor () -> Bool)] = [:]
    /// Active auto-split pass count exposed for tests verifying bounded task cleanup (R5).
    var activeAutoSplitTaskCountForTesting: Int { autoSplitTasks.count }
    /// Notified when detail-page movie write-through stores collection membership so Home can refresh (070-decision §5).
    var onFilmCollectionDiscovered: (@MainActor () -> Void)?
    /// Bounded off-cooperative-pool I/O used when selecting a collection part for stills (G4).
    var stillIOPool: StillLocalIOPool = .shared
    private var filmCollectionWriteThroughTasks: [String: (id: UUID, task: Task<Void, Never>)] = [:]

    /// Awaits every in-flight detail-page film collection write-through task (for tests).
    func waitForFilmCollectionWriteThroughs() async {
        while !filmCollectionWriteThroughTasks.isEmpty {
            let tasks = filmCollectionWriteThroughTasks.values.map(\.task)
            for task in tasks { await task.value }
        }
    }

    /// Writes film collection facts through one shared registered task for both detail pages and stills,
    /// so neither blocks on `/collection/<id>` and both never request the same collection twice.
    /// `isAllowed` checks the originating subject's live switches, history and generation before each
    /// request and before writing, independent of whether a still's own flight has already ended.
    private func writeThroughMovieCollection(
        movieID: String, details: TMDBTitleDetails, client: TMDBClient, language: String, generation: Int,
        isAllowed: @escaping @Sendable () async -> Bool
    ) {
        guard !isPassive, recordsHistory(), let store, store.currentGeneration == generation,
              TMDBClient.validDetailProviderID(movieID) else { return }
        if details.collectionID == nil {
            _ = try? store.saveFilmNoCollection(memberID: movieID, checkedAt: now(), persistHistory: true, ifGeneration: generation)
            return
        }
        guard filmCollectionWriteThroughTasks[movieID] == nil else { return }
        let permitted: @Sendable () async -> Bool = { [weak self] in
            guard !Task.isCancelled, await isAllowed() else { return false }
            return await MainActor.run { [weak self] in
                guard let self else { return false }
                return !self.isPassive && self.recordsHistory() && store.currentGeneration == generation
            }
        }
        let taskID = UUID()
        let task = Task { @MainActor [weak self] in
            defer {
                if let self, self.filmCollectionWriteThroughTasks[movieID]?.id == taskID {
                    self.filmCollectionWriteThroughTasks.removeValue(forKey: movieID)
                }
            }
            guard let self, await permitted() else { return }
            if await self.persistMovieCollection(movieID: movieID, details: details, client: client, store: store,
                                                 language: language, generation: generation, permitted: permitted) {
                self.onFilmCollectionDiscovered?()
            }
        }
        filmCollectionWriteThroughTasks[movieID] = (taskID, task)
    }

    private func persistMovieCollection(
        movieID: String, details: TMDBTitleDetails, client: TMDBClient, store: ArtworkStore, language: String,
        generation: Int, permitted: @escaping @Sendable () async -> Bool
    ) async -> Bool {
        // The resolver also reads persistHistory at each cache write, including cached collections.
        // Fold the current owner permission into that check to prevent an old still storing facts.
        await ArtworkResolver.writeThroughFilmCollection(
            movieID: movieID, details: details, tmdb: client, store: store, language: language, generation: generation,
            persistHistory: permitted, isAllowed: permitted, now: now
        )
    }

    private let titles = Loads<TMDBTitleDetails>()
    private let seasons = Loads<TMDBSeasonDetails>()
    private let seriesMovies = Loads<[TMDBMovieCandidate]>()
    private let images = Loads<URL>()

    init(reader: TitleDetailLocalReader, discoverer: TitleDetailFolderDiscoverer? = nil, store: ArtworkStore?,
         posters: FlayerPosterStore, online: OnlineArtworkService?,
         allowsMatching: @escaping @MainActor () -> Bool, recordsHistory: @escaping @MainActor () -> Bool,
         awaitingPosterAnswer: @escaping @MainActor () -> Bool = { false }, isPassive: Bool, now: @escaping @Sendable () -> Date = { Date() },
         drives: any RemoteDriveResolving = RemoteDriveRegistry.live,
         probeDuration: (@Sendable (URL) async -> Double?)? = nil,
         growthCheck: MediaLibrary.LocalFileGrowthCheck? = nil) {
        self.reader = reader
        self.discoverer = discoverer
        self.store = store
        self.posters = posters
        self.online = online
        self.awaitingPosterAnswer = awaitingPosterAnswer
        self.allowsMatching = allowsMatching
        self.recordsHistory = recordsHistory
        self.isPassive = isPassive
        self.now = now
        self.drives = drives
        self.probeDurationClosure = probeDuration
        self.growthCheck = growthCheck ?? MediaLibrary.LocalFileGrowthCheck(now: now)
    }

    func clearDiscoveryCache() {
        discoverer?.clearCache()
    }

    /// Drops what this service remembers for the given title keys (tile keys, anchor keys or `K#sN` unit keys) after a
    /// hand match, merge or restore. The service keeps no per-key cache; the only memory is the folder discoverer's
    /// short-lived listing cache, which is not keyed by title, so it is cleared as a whole. Pages reload through
    /// `FlayerPosterStore.invalidate(key:)`, which bumps `decisions`; callers do both.
    func invalidate(keys: Set<String>) {
        guard !keys.isEmpty else { return }
        for key in keys {
            autoSplitSignatures[key] = nil
            incompleteAutoSplitRetryAfter[key] = nil
            pendingAutoSplit[key] = nil
            autoSplitInvalidationGeneration[key, default: 0] &+= 1
        }
        clearDiscoveryCache()
    }

    /// Clears incomplete auto-split backoff when online configuration changes so failed fetches may retry right away (C1).
    func onlineConfigurationChanged() {
        incompleteAutoSplitRetryAfter.removeAll()
    }

    /// Clears the discovery cache and invalidates split unit keys after an automatic split or revert without wiping
    /// the anchor's own `autoSplitSignatures` (so reloading the open anchor page after its own split does not rerun the pass).
    func noteUnitMembershipChanged(unitKeys: Set<String>) {
        for key in unitKeys {
            autoSplitSignatures[key] = nil
            pendingAutoSplit[key] = nil
            autoSplitInvalidationGeneration[key, default: 0] &+= 1
        }
        clearDiscoveryCache()
    }

    /// Waits for the automatic split passes started by page loads (tests, and a clean shutdown).
    func waitForAutoSplits() async {
        while !autoSplitTasks.isEmpty || !pendingAutoSplit.isEmpty {
            let tasks = autoSplitTasks.values.map(\.task)
            if tasks.isEmpty { break }
            for task in tasks { await task.value }
        }
    }

    /// After a page's folder discovery: hands every episode file of the page to the automatic split pass, once per key and
    /// file set (per session) once a pass actually ran (R1/N9). Runs beside the page, never delaying its stream; a found split
    /// or revert reloads the page through the invalidation the injected closure performs. If a newer file set arrives while a pass
    /// for the same key is in flight, remembers the latest pending one and evaluates it as soon as the running pass ends (N15).
    private func startAutoSplitPass(for title: HomeTitle, files: [ArtworkItem], allowsAutoSplit: @escaping @MainActor () -> Bool) {
        guard allowsAutoSplit(), let evaluate = evaluateAutoSplits, recordsHistory(), !isPassive, allowsMatching(), !files.isEmpty,
              !SeriesUnitScope.isUnitKey(title.key), !HomeModelBuilder.isNetworkKey(title.key) else { return }
        var hasher = Hasher()
        hasher.combine(files.count)
        for file in files.sorted(by: { $0.url.absoluteString < $1.url.absoluteString }) { hasher.combine(file.url.absoluteString) }
        let signature = hasher.finalize()
        let key = title.key
        guard autoSplitSignatures[key] != signature else { return }
        if let backoff = incompleteAutoSplitRetryAfter[key], backoff.signature == signature, now() < backoff.until {
            return
        }
        let startGeneration = autoSplitInvalidationGeneration[key] ?? 0
        if let running = autoSplitTasks[key] {
            if running.signature == signature && running.generation == startGeneration && pendingAutoSplit[key] == nil { return }
            pendingAutoSplit[key] = (title, signature, files, allowsAutoSplit)
            return
        }
        let taskID = UUID()
        let task = Task { @MainActor [weak self] in
            defer {
                if let self, self.autoSplitTasks[key]?.id == taskID {
                    self.autoSplitTasks[key] = nil
                    if let next = self.pendingAutoSplit.removeValue(forKey: key),
                       self.autoSplitSignatures[key] != next.signature {
                        self.startAutoSplitPass(for: next.title, files: next.files, allowsAutoSplit: next.allowsAutoSplit)
                    }
                }
            }
            // N7: wait ONLY for any concurrent poster-store auto-split pass of the SAME key (never unrelated wall keys).
            if let self {
                await self.posters.waitForAutoSplit(key: key)
                guard !Task.isCancelled, self.recordsHistory(), !self.isPassive, self.allowsMatching(),
                      (self.autoSplitInvalidationGeneration[key] ?? 0) == startGeneration else { return }
            }
            guard allowsAutoSplit() else { return }
            let result = await evaluate(key, files)
            guard let self, (self.autoSplitInvalidationGeneration[key] ?? 0) == startGeneration else { return }
            if result.didRun {
                self.autoSplitSignatures[key] = signature
                self.incompleteAutoSplitRetryAfter[key] = nil
            } else if case .incomplete = result {
                self.incompleteAutoSplitRetryAfter[key] = (signature, self.now().addingTimeInterval(FlayerPosterStore.incompleteAutoSplitRetryCooldown))
            }
        }
        autoSplitTasks[key] = (taskID, signature, startGeneration, task)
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
            return reader.readWithRawFiles(title: title, posterFile: file, filmPosterFiles: resolvedFilmPosters,
                                           splitUnitPosterLookup: Self.unitPosterLookup(store)).local
        }
        return await withTaskCancellationHandler { await work.value } onCancel: { work.cancel() }
    }

    /// Returns the database result immediately, followed by the merged result once folder discovery finishes.
    /// Discovery is skipped completely when history is off or in passive mode, and cancelled on stream termination.
    func localDetailsUpdates(for title: HomeTitle, allowsAutoSplit: @escaping @MainActor () -> Bool = { true }) -> AsyncStream<TitleDetailLocal> {
        let posterFile = posters.publishedFile(for: title)
        let filmPosters = publishedFilmPosters(for: title)
        let allowDiscovery = recordsHistory() && !isPassive && discoverer != nil
            && !HomeModelBuilder.isNetworkKey(title.key) && !title.isCollection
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
                    return reader.readWithRawFiles(title: title, posterFile: file, filmPosterFiles: resolvedFilmPosters,
                                                   splitUnitPosterLookup: Self.unitPosterLookup(store))
                }
                let rawRead = await withTaskCancellationHandler { await readWork.value } onCancel: { readWork.cancel() }
                guard !Task.isCancelled else { return }
                let initial = rawRead.local
                continuation.yield(initial)
                guard allowDiscovery, let discoverer, recordsHistory(), !Task.isCancelled else { return }
                let keys = Set(title.memberKeys + [title.key])
                let isSeries = initial.kind == .series
                if isSeries { self.requestChapterCounts?(rawRead.rawFiles) }
                let existingFilmURLs = rawRead.rawFilms.flatMap(\.allURLs)
                // The seasons whose folder is a work of its own: the predecessor's page does not list them as seasons.
                let splitSeasons = Set(rawRead.unitDecisionsBySeason.filter { $0.value.isSplit }.keys)
                let discoveryWork = Task.detached(priority: .userInitiated) {
                    let discovered = await discoverer.discoverAll(
                        existingFiles: rawRead.rawFiles,
                        existingFilmURLs: existingFilmURLs,
                        keys: keys,
                        isSeries: isSeries,
                        unitScope: rawRead.splitUnitScope,
                        splitSeasons: splitSeasons
                    )
                    guard !Task.isCancelled else { return (nil as TitleDetailLocal?, [ArtworkItem]()) }
                    // Every episode file of the page, for the automatic folder-season pass.
                    // Files of seasons already split off are part of the page's file set too, so the set (and its signature) does
                    // not shrink when a split is found and reopening the page does not ask the pass again.
                    var episodeItems: [ArtworkItem] = []
                    if isSeries {
                        var seenURLs = Set<String>()
                        let splitFiles = rawRead.splitUnitFiles.values.flatMap { $0 } + discovered.splitSeasonUnits.flatMap(\.files)
                        for file in rawRead.rawFiles + discovered.episodeFiles + splitFiles
                        where seenURLs.insert(TitleDetailFolderDiscoverer.normalizedPath(for: file.url)).inserted {
                            episodeItems.append(ArtworkItem(mediaID: file.id > 0 ? file.id : nil, url: file.url, libraryTitle: file.title))
                        }
                    }
                    guard !discovered.isEmpty else { return (nil as TitleDetailLocal?, episodeItems) }
                    var placements = rawRead.placementsByPath
                    if isSeries {
                        let unitFiles = discovered.units.flatMap(\.files)
                        let splitFiles = discovered.splitSeasonUnits.flatMap(\.files)
                        let discoveredPaths = (discovered.episodeFiles + discovered.filmFiles + unitFiles + splitFiles)
                            .compactMap { MediaLibrary.placementPath(for: $0.url, drives: drives) }
                        if !discoveredPaths.isEmpty {
                            let extra = reader.readPlacements(paths: discoveredPaths)
                            placements.merge(extra) { _, new in new }
                        }
                    }
                    let local = Self.merging(
                        initial: initial,
                        rawFiles: rawRead.rawFiles,
                        rawFilms: rawRead.rawFilms,
                        discoveredEpisodes: discovered.episodeFiles,
                        discoveredFilms: discovered.filmFiles,
                        discoveredUnits: discovered.units,
                        discoveredSplitUnits: discovered.splitSeasonUnits,
                        splitInput: rawRead.splitUnitScope == nil ? SplitMergeInput(rawRead: rawRead) : nil,
                        placementsByPath: placements,
                        seriesKeys: rawRead.seriesKeys,
                        seriesTitles: rawRead.seriesTitles,
                        preferredFileID: rawRead.preferredFileID ?? title.resumeItem.id,
                        fileExists: reader.fileExists,
                        drives: drives
                    )
                    return (local as TitleDetailLocal?, episodeItems)
                }
                let (merged, episodeItems) = await withTaskCancellationHandler { await discoveryWork.value } onCancel: { discoveryWork.cancel() }
                guard !Task.isCancelled, recordsHistory() else { return }
                if let merged { continuation.yield(merged) }
                self.startAutoSplitPass(for: title, files: episodeItems, allowsAutoSplit: allowsAutoSplit)
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    private func publishedFilmPosters(for title: HomeTitle) -> [String: URL] {
        var result: [String: URL] = [:]
        for member in title.memberFilms {
            if let file = posters.publishedFile(for: member.title) {
                result[member.title.key] = file
            } else if let store, case .ready(_, let url) = store.lookup(key: member.title.key) {
                result[member.title.key] = url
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
        return initial.replacing(files: combined, preferredFileID: preferred, fileExists: fileExists)
    }

    /// What `merging` needs of the database read to rebuild a predecessor's split-season groups: the decisions, the files the
    /// database already found for each split season, and the unit rows' artwork and posters.
    struct SplitMergeInput: Sendable {
        let decisions: [Int: SeriesUnitDecision]
        let files: [Int: [TitleDetailFile]]
        let artwork: [String: TitleDetailLocalReader.SplitUnitArtwork]
        let posterFiles: [String: URL]

        init(decisions: [Int: SeriesUnitDecision], files: [Int: [TitleDetailFile]],
             artwork: [String: TitleDetailLocalReader.SplitUnitArtwork] = [:], posterFiles: [String: URL] = [:]) {
            self.decisions = decisions
            self.files = files
            self.artwork = artwork
            self.posterFiles = posterFiles
        }

        init(rawRead: TitleDetailLocalReader.RawRead) {
            self.init(decisions: rawRead.unitDecisionsBySeason.filter { $0.value.isSplit }, files: rawRead.splitUnitFiles,
                      artwork: rawRead.splitUnitArtwork, posterFiles: rawRead.splitUnitPosterFiles)
        }
    }

    /// The store's ready poster file of a unit key, for the detached read (never touches the network).
    private nonisolated static func unitPosterLookup(_ store: ArtworkStore?) -> (@Sendable (String) -> URL?)? {
        guard let store else { return nil }
        return { key in
            if case .ready(_, let url) = store.lookup(key: key) { return url }
            return nil
        }
    }

    nonisolated static func merging(
        initial: TitleDetailLocal,
        rawFiles: [TitleDetailFile],
        rawFilms: [TitleDetailMemberFilm],
        discoveredEpisodes: [TitleDetailFile],
        discoveredFilms: [TitleDetailFile],
        discoveredUnits: [TitleDetailDiscoveredUnit] = [],
        discoveredSplitUnits: [TitleDetailFolderDiscoverer.DiscoveredSplitSeasonUnit] = [],
        splitInput: SplitMergeInput? = nil,
        placementsByPath: [String: MediaPlacementRecord],
        seriesKeys: Set<String>,
        seriesTitles: [String],
        preferredFileID: Int64?,
        fileExists: (URL) -> Bool = { FileManager.default.fileExists(atPath: $0.path) },
        drives: any RemoteDriveResolving = RemoteDriveRegistry.live
    ) -> TitleDetailLocal {
        // The predecessor's split seasons: files found in the database plus files found in the folders, one group per season.
        var splitFilesBySeason: [Int: [TitleDetailFile]] = splitInput?.files ?? [:]
        var folderInfo: [Int: (folderName: String, folderURL: URL)] = [:]
        var movedBackToAnchor: [TitleDetailFile] = []
        if initial.kind == .series, !initial.isDrive, let splitInput, !splitInput.decisions.isEmpty {
            for unit in discoveredSplitUnits where splitInput.decisions[unit.seasonNumber] != nil {
                folderInfo[unit.seasonNumber] = (unit.folderName, unit.folderURL)
                var seen = Set((splitFilesBySeason[unit.seasonNumber] ?? []).flatMap { $0.allURLs.map(TitleDetailFolderDiscoverer.normalizedPath(for:)) })
                for file in unit.files {
                    // A hand placement still wins over the unit: out of the unit when it is stand-alone or sits on this series.
                    let record = file.allURLs.lazy
                        .compactMap { MediaLibrary.placementPath(for: $0, drives: drives).flatMap { placementsByPath[$0] } }.first
                    if let record {
                        if record.role == .standalone { continue }
                        if let target = record.seriesKey, !target.isEmpty, seriesKeys.contains(target) {
                            movedBackToAnchor.append(file)
                            continue
                        }
                    }
                    guard seen.insert(TitleDetailFolderDiscoverer.normalizedPath(for: file.url)).inserted else { continue }
                    splitFilesBySeason[unit.seasonNumber, default: []].append(file)
                }
            }
        }
        let combinedEpisodes = rawFiles + discoveredEpisodes + movedBackToAnchor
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
        let related: [TitleDetailRelatedSeries]
        if initial.kind == .series, !initial.isDrive, let splitInput, !splitInput.decisions.isEmpty {
            related = TitleDetailLocalReader.buildSplitRelatedSeries(
                decisions: splitInput.decisions,
                filesBySeason: splitFilesBySeason,
                folderInfoBySeason: folderInfo,
                artworkByKey: splitInput.artwork,
                posterFiles: splitInput.posterFiles,
                anchorTitle: initial.displayTitle
            )
        } else {
            related = initial.relatedSeries
        }
        return initial.replacing(
            files: applied.episodes,
            preferredFileID: preferred,
            films: applied.films,
            relatedSeries: related,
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

    /// Loads a local frame for a detail row: decodes a stored thumbnail image via `posters.image`, or extracts/reads
    /// a frame for a local video file from `FlayerThumbnailCache.shared` off the main actor (070-decision §6).
    func localFrame(for url: URL, pixelWidth: Int = FlayerMetrics.detailStillPixelWidth) async -> NSImage? {
        if Self.imageExtensions.contains(url.pathExtension.lowercased()) {
            return await posters.image(at: url, pixelWidth: pixelWidth)
        }
        guard !isPassive, url.isFileURL, !Task.isCancelled else { return nil }
        return await FlayerThumbnailCache.shared.image(for: url, width: pixelWidth)
    }

    /// Probes a local file's duration off the main actor for lazy duration-0 repair only when the file is settled
    /// (not growing or downloading). Returns nil when passive, history is off, the file is growing, or probing fails.
    func probeLocalDurationForRepair(for url: URL) async -> Double? {
        guard !isPassive, recordsHistory(), url.isFileURL, !Task.isCancelled else { return nil }
        let check = self.growthCheck
        let customProbe = self.probeDurationClosure
        let drives = self.drives
        let work = Task.detached(priority: .utility) { () -> Double? in
            guard !Task.isCancelled, let before = check.preProbeSnapshot(for: url) else { return nil }
            let probed: Double?
            if let customProbe {
                probed = await customProbe(url)
            } else {
                probed = await PosterFrameSampler.probeDuration(for: url, drives: drives)
            }
            guard !Task.isCancelled,
                  let duration = probed, duration.isFinite, duration > 0,
                  check.isSettledAfterProbe(url: url, before: before) else {
                return nil
            }
            return duration
        }
        return await withTaskCancellationHandler { await work.value } onCancel: { work.cancel() }
    }

    private enum DurationProbeOutcome {
        case available(Double), unavailable
        var seconds: Double? { if case let .available(value) = self { return value }; return nil }
    }

    private struct DurationEpoch: Equatable {
        let cacheGeneration: Int
        let historyEpoch: Int?
        let sessionEpoch: UInt64
    }

    private var durationEpoch: DurationEpoch? {
        guard !isPassive, recordsHistory() else { return nil }
        guard let store else { return DurationEpoch(cacheGeneration: 0, historyEpoch: nil, sessionEpoch: durationSessionEpoch) }
        guard let token = store.frameWorkToken else { return nil }
        return DurationEpoch(cacheGeneration: store.currentGeneration, historyEpoch: token, sessionEpoch: durationSessionEpoch)
    }

    /// An explicit negative entry distinguishes "already tried" from "not requested". A fixed FIFO
    /// evicts just its oldest entry; the 513th key must not flush the other 511 outcomes.
    private static let durationCapacity = 512
    private var durationSessionEpoch: UInt64 = 0
    private var probeEpoch: DurationEpoch?

    func discardDurationProbes() {
        durationSessionEpoch &+= 1
        probeEpoch = nil
        durationOutcomes.removeAll()
        durationKeys.removeAll()
        nextEviction = 0
    }

    private var durationOutcomes: [String: DurationProbeOutcome] = [:]
    private var durationKeys: [String] = []
    private var nextEviction = 0

    func cachedProbedDuration(for url: URL) -> Double? {
        guard let epoch = durationEpoch, probeEpoch == epoch else { return nil }
        return durationOutcomes[TitleDetailFolderDiscoverer.normalizedPath(for: url)]?.seconds
    }

    func hasCachedDurationProbe(for url: URL) -> Bool {
        guard let epoch = durationEpoch, probeEpoch == epoch else { return false }
        return durationOutcomes[TitleDetailFolderDiscoverer.normalizedPath(for: url)] != nil
    }

    /// Passive users never start a drive; results are for this privacy/cache generation only.
    func probeDuration(for url: URL) async -> Double? {
        guard let epoch = durationEpoch, !Task.isCancelled else { return nil }
        let key = TitleDetailFolderDiscoverer.normalizedPath(for: url)
        if probeEpoch == epoch, let known = durationOutcomes[key] { return known.seconds }
        let result: Double?
        if let custom = probeDurationClosure {
            result = await custom(url)
        } else {
            let drives = self.drives
            result = await PosterFrameSampler.probeDuration(for: url, drives: drives)
        }
        guard !Task.isCancelled, durationEpoch == epoch else { return nil }
        let outcome: DurationProbeOutcome
        if let result, result.isFinite, result > 0 { outcome = .available(result) }
        else { outcome = .unavailable }
        if probeEpoch != epoch {
            probeEpoch = epoch
            durationOutcomes.removeAll(keepingCapacity: true)
            durationKeys.removeAll(keepingCapacity: true)
            nextEviction = 0
        }
        if durationOutcomes[key] == nil {
            if durationKeys.count == Self.durationCapacity {
                durationOutcomes.removeValue(forKey: durationKeys[nextEviction])
                durationKeys[nextEviction] = key
                nextEviction = (nextEviction + 1) % Self.durationCapacity
            } else {
                durationKeys.append(key)
            }
        }
        durationOutcomes[key] = outcome
        return outcome.seconds
    }

    func titleDetails(for title: HomeTitle, language: String = FlayerL10n.current.rawValue)
        -> AsyncStream<TitleDetailEnrichment<TMDBTitleDetails>> {
        updates(for: title, language: language, loads: titles, cacheKey: { $0.titleKey }, persistResult: false) { context, client in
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
                let details = await self.refresh(key: context.titleKey, context: context, loads: self.titles, persistResult: false, fetch: self.fetchTitle)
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
                    try await self.fetchDetailsByID(media: .movie, providerID: movieID, language: code, generation: generation,
                                                    client: client, isAllowed: { await self.isMovieCurrent(generation: generation) })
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
                    try await self.fetchDetailsByID(media: .tv, providerID: tvID, language: code, generation: generation,
                                                    client: client, isAllowed: { await self.isMovieCurrent(generation: generation) })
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

    // Read only. In particular this must never enter the poster resolver or start discovery.
    var allowsStillLookup: Bool { unavailableReason == nil }

    struct StillPart: Sendable, Equatable {
        let video: URL
        let key: String
        let members: [String]
        let media: TMDBMediaType
        let id: String?
        let uncertain: Bool
        let videoUnreachable: Bool
    }

    func stillPartResult(for title: HomeTitle) async -> StillPart? {
        if title.isCollection {
            guard let read = await reader.readCollectionForStill(title: title, pool: stillIOPool),
                  !Task.isCancelled else { return nil }
            let parts = TitleDetailCollection.parts(from: read.local)
            guard let key = TitleDetailCollection.defaultPartKey(in: parts, initialKey: read.local.initialFilmKey),
                  let part = parts.first(where: { $0.id == key }) else { return nil }
            let video = part.playbackFile.url
            return StillPart(
                video: video,
                key: part.film.homeKey ?? key,
                members: part.film.memberKeys,
                media: .movie,
                id: part.tmdbMovieID,
                uncertain: read.uncertain,
                videoUnreachable: read.unreachableURLs.contains(video)
            )
        }
        return StillPart(
            video: title.resumeItem.url,
            key: title.key,
            members: title.memberKeys,
            media: title.kind == .series ? .tv : .movie,
            id: nil,
            uncertain: false,
            videoUnreachable: false
        )
    }

    func stillPart(for title: HomeTitle) async -> (video: URL, key: String, members: [String], media: TMDBMediaType, id: String?)? {
        guard let part = await stillPartResult(for: title) else { return nil }
        return (part.video, part.key, part.members, part.media, part.id)
    }

    func storedStillMatch(key: String, members: [String], media: TMDBMediaType, partID: String?) -> (TMDBMediaType, String, TMDBDetailImage?)? {
        guard let store, !HomeModelBuilder.isNetworkKey(key) else { return nil }
        guard let still = StoredMatchFacts(store: store, keys: partID == nil ? [key] + members : [])
            .still(key: key, members: members, media: media, partID: partID) else { return nil }
        return (still.match.media, still.match.id, still.backdrop)
    }

    private var unavailableReason: TitleDetailUnavailableReason? {
        guard allowsMatching() else {
            guard awaitingPosterAnswer() else { return .matchingOff }
            return recordsHistory() ? .noticeUnanswered : .historyOff
        }
        guard recordsHistory() else { return .historyOff }
        guard !isPassive, let online, !online.isolated else { return .isolated }
        return online.isEnabled ? nil : .matchingOff
    }

    private func match(key: String, memberKeys: [String], fallback: TMDBMediaType) -> Match? {
        guard let store else { return nil }
        return StoredMatchFacts(store: store, keys: [key] + memberKeys).match(key: key, memberKeys: memberKeys, fallback: fallback)
    }

    private func context(for title: HomeTitle, language: String) -> Context? {
        guard !HomeModelBuilder.isNetworkKey(title.key), let generation = store?.currentGeneration else { return nil }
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

    /// The single by-ID title-cache writer for the title page and the still service.
    /// Details are cached and returned immediately; collection discovery runs through the shared
    /// `filmCollectionWriteThroughTasks` registry using `collectionAllowed` (subject's live permission).
    func fetchDetailsByID(
        media: TMDBMediaType, providerID: String, language: String, generation: Int, client: TMDBClient,
        isAllowed: @escaping @Sendable () async -> Bool,
        collectionAllowed: (@Sendable () async -> Bool)? = nil
    ) async throws -> TMDBTitleDetails {
        guard TMDBClient.validDetailProviderID(providerID) else { throw ArtworkOnlineError.badResponse }
        guard !isPassive, let store, store.currentGeneration == generation,
              !Task.isCancelled, await isAllowed(), !Task.isCancelled, store.currentGeneration == generation else {
            throw ArtworkOnlineError.disabled
        }
        let code = TMDBDetailLanguage.interfaceCode(language)
        let value = try await ArtworkRequestLane.$current.withValue(.interactive) {
            try await client.titleDetails(media: media, providerID: providerID, language: code, isAllowed: isAllowed)
        }
        guard !Task.isCancelled, await isAllowed(), !Task.isCancelled, store.currentGeneration == generation else {
            throw ArtworkOnlineError.disabled
        }
        if recordsHistory() {
            let entry = TitleDetailCache.Entry(value: value, expiresAt: now().addingTimeInterval(TitleDetailCache.lifetime))
            guard let data = try? JSONEncoder().encode(entry), client.detailCacheDataIsSafe(data) else {
                throw ArtworkOnlineError.badResponse
            }
            guard !Task.isCancelled, await isAllowed(), !Task.isCancelled, store.currentGeneration == generation,
                  recordsHistory() else { throw ArtworkOnlineError.disabled }
            store.detailCache.write(data, key: "\(media.rawValue)/\(providerID)/\(code)", extension: "json", generation: generation)
            if media == .movie {
                writeThroughMovieCollection(movieID: providerID, details: value, client: client, language: code,
                                            generation: generation, isAllowed: collectionAllowed ?? isAllowed)
            }
        }
        return value
    }

    private func fetchTitle(in context: Context, client: TMDBClient) async throws -> TMDBTitleDetails {
        try await fetchDetailsByID(media: context.match.media, providerID: context.match.id, language: context.language,
                                   generation: context.generation, client: client, isAllowed: { await self.isCurrent(context) })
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
        persistResult: Bool = true,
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
                let result = await refresh(key: key, context: context, loads: loads, persistResult: persistResult, fetch: fetch)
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
        key: String, context: Context, loads: Loads<Value>, persistResult: Bool = true,
        fetch: @escaping @MainActor (Context, TMDBClient) async throws -> Value
    ) async -> Value? {
        await load(key: key, context: context, loads: loads) { client in
            let value = try await fetch(context, client)
            guard self.isCurrent(context) else { return nil }
            guard persistResult else { return value }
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
