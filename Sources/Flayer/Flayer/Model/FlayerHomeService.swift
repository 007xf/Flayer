import AppKit

/// Why an action on a title did not work, with the text to show.
enum HomeActionError: Error, Equatable {
    case posterStoreUnavailable
    case unusableImage
    case matchingOff
    case noticeUnanswered
    case historyOff
    case noPicture
    case saveFailed

    var message: String {
        switch self {
        case .posterStoreUnavailable, .saveFailed: return FL("无法保存这张海报")
        case .unusableImage: return FL("这个文件不是可用的图片（支持 JPEG、PNG 和 WebP，不超过 8 MB）")
        case .matchingOff: return TitleDetailText.matchingOff
        case .noticeUnanswered: return TitleDetailText.noticeUnanswered
        case .historyOff: return FL("记录播放历史已关闭")
        case .noPicture: return FL("无法取得这张海报")
        }
    }
}

/// Navigation hint returned when a unit-scoped match or restore splits a unit out or merges it back into its anchor.
enum UnitMatchOutcome: Equatable, Sendable {
    case split(unitKey: String)
    case mergedIntoAnchor(anchorKey: String, season: Int)
}

/// Everything the home screen needs besides drawing: the prepared model, the poster store, the preferences that decide what is
/// identified and fetched, the per-title actions and the match search. One per session; the resolver it uses is the library's own
/// (one per process).
///
/// Privacy: with 记录播放历史 off the resolver is told to identify and fetch nothing; with online matching off no provider is asked;
/// an isolated run (UI test or snapshot) installs no provider at all. A request to a service carries the title, the year and the
/// kind only (see `ArtworkQuery`).
@MainActor
final class FlayerHomeService {
    let library: MediaLibrary
    let preferences: FlayerPreferencesStore
    let model: FlayerHomeModelStore
    let posters: FlayerPosterStore
    let titleDetail: FlayerTitleDetailService
    let drives: any RemoteDriveResolving
    let resolver: ArtworkResolver?
    /// nil in an isolated run, or when the owner passed none.
    let online: OnlineArtworkService?

    /// Opens a request in the player (the session's `open`).
    var opener: (FlayerOpenRequest) -> Void
    /// Widens the playlist and return origin once a tile-play's database read and folder discovery complete.
    var queueWidener: @MainActor (_ title: HomeTitle, _ detail: TitleDetailLocal, _ playingURL: URL, _ queue: [MediaSource]) -> Void
    /// Shows files in Finder.
    var revealer: ([URL]) -> Void
    /// Clears the playlist thumbnail cache (the other cache the 清除缩略图缓存 command empties).
    var thumbnailCacheClearer: @MainActor () -> Void
    /// Deletes the stored ground of the last film (`RoomStage`): it shows what was watched.
    private let lastGroundRemover: @MainActor () -> Void
    private let transcriptCache: FlayerTranscriptCache?
    private let translationCacheDirectory: @MainActor () -> URL?
    private let classicRecentURLsClearer: @MainActor () -> Void
    private let playlistAutosaveClearer: @MainActor () -> Void
    private let artworkPlaybackCaptureInvalidator: @MainActor () -> Void
    /// Clears the byte cache of network videos (cached bytes reveal what was watched).
    private let remoteCacheClearer: @MainActor () -> Void

    private var started = false
    private var migrationTask: Task<Void, Never>?
    /// The 0.7.0 scope migration run for a history switch from off to on (the launch run is part of `migrationTask`).
    private var scopesMigrationTask: Task<Void, Never>?
    private var applying: Task<Void, Never>?
    private var preferenceGeneration: UInt64 = 0
    private var preferenceTask: Task<Void, Never>?
    private var lastRecordsHistory = true
    /// Running tile-play queue widening task (kept so a new tile play cancels it and tests can await it).
    private(set) var queueWideningTask: Task<Void, Never>?
    nonisolated(unsafe) private var configurationObserver: NSObjectProtocol?

    /// The online service of the application: none in an isolated run (UI test or snapshot), where nothing may be asked.
    static func defaultOnlineService(isolated: Bool = ArtworkOnlineEnvironment.isIsolated) -> OnlineArtworkService? {
        isolated ? nil : OnlineArtworkService()
    }

    /// `preferences` nil means the application's own store. `isPassive` nil means "passive in a snapshot run".
    init(library: MediaLibrary, preferences: FlayerPreferencesStore? = nil, online: OnlineArtworkService?,
         builder: HomeModelBuilder = HomeModelBuilder(), discoverer: TitleDetailFolderDiscoverer? = nil,
         drives: any RemoteDriveResolving = RemoteDriveRegistry.live,
         posterByteLimit: Int? = nil, isPassive: Bool? = nil,
         opener: @escaping (FlayerOpenRequest) -> Void = { _ in },
         queueWidener: @escaping @MainActor (_ title: HomeTitle, _ detail: TitleDetailLocal, _ playingURL: URL, _ queue: [MediaSource]) -> Void = { _, _, _, _ in },
         revealer: @escaping ([URL]) -> Void = { NSWorkspace.shared.activateFileViewerSelecting($0) },
         lastGroundRemover: @escaping @MainActor () -> Void = {},
         thumbnailCacheClearer: @escaping @MainActor () -> Void = {}, transcriptCache: FlayerTranscriptCache? = nil,
         translationCacheDirectory: @escaping @MainActor () -> URL? = { nil },
         classicRecentURLsClearer: @escaping @MainActor () -> Void = {},
         playlistAutosaveClearer: @escaping @MainActor () -> Void = {},
         artworkPlaybackCaptureInvalidator: @escaping @MainActor () -> Void = {},
         remoteCacheClearer: @escaping @MainActor () -> Void = {},
         probeDuration: (@Sendable (URL) async -> Double?)? = nil,
         growthCheck: MediaLibrary.LocalFileGrowthCheck? = nil) {
        self.library = library
        let preferences = preferences ?? .shared
        let isPassive = isPassive ?? FlayerSnapshotMode.isActive
        self.preferences = preferences
        self.drives = drives
        self.online = online
        self.resolver = library.artworkResolver
        self.model = FlayerHomeModelStore(library: library, builder: builder)
        let artworkStore = library.artworkStore
        if let artworkStore {
            online?.attachConfigStore(artworkStore, canWrite: {
                artworkStore.frameWorkToken != nil
            })
        }
        let posters = FlayerPosterStore(artworkStore: artworkStore, resolver: library.artworkResolver,
                                        byteLimit: posterByteLimit ?? FlayerPosterStore.defaultByteLimit, isPassive: isPassive)
        self.posters = posters
        let detailReader = TitleDetailLocalReader(databaseURL: library.databaseURL, fileExists: builder.fileExists,
                                                  acceptsRemote: builder.acceptsRemote, drives: drives)
        let detailDiscoverer = discoverer ?? TitleDetailFolderDiscoverer(
            drives: drives,
            acceptsRemote: builder.acceptsRemote,
            readWatchStates: { [weak library] paths in
                guard let library else { return [:] }
                return await library.watchStates(for: paths)
            }
        )
        self.titleDetail = FlayerTitleDetailService(reader: detailReader, discoverer: detailDiscoverer, store: artworkStore, posters: posters, online: online,
                                                   allowsMatching: { preferences.value.allowsOnlinePosterMatching },
                                                   recordsHistory: { preferences.value.persistHistory },
                                                   awaitingPosterAnswer: { preferences.showsOnlinePosterNotice }, isPassive: isPassive,
                                                   drives: drives, probeDuration: probeDuration, growthCheck: growthCheck)
        self.opener = opener
        self.queueWidener = queueWidener
        self.revealer = revealer
        self.lastGroundRemover = lastGroundRemover
        self.thumbnailCacheClearer = thumbnailCacheClearer
        self.transcriptCache = transcriptCache
        self.translationCacheDirectory = translationCacheDirectory
        self.classicRecentURLsClearer = classicRecentURLsClearer
        self.playlistAutosaveClearer = playlistAutosaveClearer
        self.remoteCacheClearer = remoteCacheClearer
        self.artworkPlaybackCaptureInvalidator = artworkPlaybackCaptureInvalidator
        self.lastRecordsHistory = preferences.value.persistHistory
        // The detail page hands every episode file it knows (database rows and discovered files) to the same pass.
        titleDetail.evaluateAutoSplits = { [weak self] key, items in
            await self?.evaluateAutoSplits(anchorKey: key, items: items) ?? .skipped
        }
        // Older local series may never be scanned again. Don't hold up the page or queue.
        titleDetail.requestChapterCounts = { [weak library, weak preferences] files in
            guard let library, preferences?.value.allowsLocal(.episodePatterns) == true else { return }
            for file in files where file.id > 0 && file.url.isFileURL && file.technical.chapterCount == nil {
                library.chapterBackfill.enqueue(mediaID: file.id, in: library)
            }
        }
        posters.onFilmCollectionDiscovered = { [weak self] in
            self?.model.refresh()
        }
        titleDetail.onFilmCollectionDiscovered = { [weak self] in
            self?.model.refresh()
        }
        posters.onUnitDecisionsChanged = { [weak self] result in
            self?.announceUnitDecisionChanges(result)
        }
        applyPreferences()
    }

    deinit {
        migrationTask?.cancel()
        scopesMigrationTask?.cancel()
        pendingConfigRefreshTask?.cancel()
        preferenceTask?.cancel()
        queueWideningTask?.cancel()
        if let configurationObserver { NotificationCenter.default.removeObserver(configurationObserver) }
    }

    /// Optional test hook invoked immediately before `migrate061Identities` runs during `start()` (N1).
    var onBeforeMigration: (@Sendable () async -> Void)?
    private var migrationCompleted = false
    private var pendingConfigRefreshTask: Task<Void, Never>?

    /// Starts following the library, the preferences and the online configuration, and builds the first model. Safe to call again.
    func start() {
        guard !started else { return }
        started = true
        // B1: finish the one-pass 0.6.1 migration off the main actor BEFORE Home starts building/producing posters,
        // so Home can never race ahead and write an unlocked row at a migrated composite key first.
        if preferences.value.persistHistory, let artworkStore = library.artworkStore, let token = artworkStore.frameWorkToken {
            let beforeMigration = onBeforeMigration
            migrationTask = Task { @MainActor [weak self] in
                if let beforeMigration {
                    await beforeMigration()
                }
                guard !Task.isCancelled, let self else { return }
                let rescoped = await self.migrateIfAllowed(artworkStore, token: token)
                guard !Task.isCancelled else { return }
                self.migrationCompleted = true
                self.invalidate(afterRescoping: rescoped)
                self.model.start()
                self.model.refresh()
            }
        } else {
            migrationCompleted = true
            model.start()
            model.refresh()
        }
        // Apply, then wait for the next change: a change made before this task first runs is not missed.
        preferenceTask = Task { [weak self] in
            while !Task.isCancelled {
                guard let store = self?.applyPreferencesReturningStore() else { return }
                await FlayerObservation.nextChange { _ = store.value.persistHistory; _ = store.value.allowsOnlinePosterMatching; _ = store.value.driveFrameReading }
            }
        }
        configurationObserver = NotificationCenter.default.addObserver(forName: OnlinePosterSettingsModel.changedNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.onlineConfigurationChanged() }
        }
    }

    // MARK: Preferences

    /// 记录播放历史 and 在线匹配海报 reach the resolver and the poster store. Called when the preferences change and when a key was saved.
    func applyPreferences() {
        let recordsHistory = preferences.value.persistHistory
        let turnedHistoryOn = recordsHistory && !lastRecordsHistory
        if !recordsHistory && lastRecordsHistory { titleDetail.discardDurationProbes() }
        lastRecordsHistory = recordsHistory
        let matching = preferences.value.allowsOnlinePosterMatching
        let frameReading = preferences.value.driveFrameReading
        library.artworkStore?.setFrameWorkEnabled(recordsHistory)
        if !recordsHistory { library.cancelPlaybackMetadataProbes() }
        posters.recordsHistory = recordsHistory
        let active = online?.isolated == false && matching && recordsHistory
        preferenceGeneration &+= 1
        let generation = preferenceGeneration
        // Revocations take effect at once. Publish a grant only once the resolver can
        // actually serve it: neither Home nor a Cinema tile may remember an unsent request as a miss.
        if !active { posters.onlineActive = false }
        // 0.7.0 scope migration (decision §3): once at launch (inside `start()`, before Home builds) and once on every switch of
        // the history from off to on. Never while the history is off. A switch before `start()` is covered by the launch run.
        if turnedHistoryOn, started, let artworkStore = library.artworkStore, let token = artworkStore.frameWorkToken {
            let previousMigration = scopesMigrationTask
            let launchMigration = migrationTask
            scopesMigrationTask = Task { @MainActor [weak self] in
                await launchMigration?.value
                await previousMigration?.value
                guard !Task.isCancelled, let self, self.preferences.value.persistHistory else { return }
                let rescoped = await self.migrateIfAllowed(artworkStore, token: token)
                guard !Task.isCancelled else { return }
                if !rescoped.isEmpty {
                    self.invalidate(afterRescoping: rescoped)
                    self.model.refresh()
                }
            }
        }
        guard let resolver else { return }
        let previous = applying
        applying = Task { @MainActor [weak self, online] in
            await previous?.value
            await resolver.setRecordsHistory(recordsHistory)
            await resolver.setDriveFrameReading(frameReading)
            if let online { await resolver.applyOnline(online, switchOn: matching) } else { await resolver.setProviders([]); await resolver.setOnlineEnabled(false) }
            guard let self, generation == self.preferenceGeneration, active, !self.posters.onlineActive,
                  self.preferences.value.persistHistory, self.preferences.value.allowsOnlinePosterMatching else { return }
            self.posters.onlineActive = true
            self.posters.onlineConfigurationChanged()
            self.titleDetail.onlineConfigurationChanged()
        }
    }

    private func migrateIfAllowed(_ store: ArtworkStore, token: Int) async -> [SeriesUnitScope] {
        let permitted = preferences.value.persistHistory
        guard permitted, store.frameWorkToken == token else { return [] }
        return await Task.detached(priority: .utility) {
            _ = store.migrate061Identities(persistHistory: permitted, ifFrameToken: token)
            return store.migrate070Scopes(persistHistory: permitted, ifFrameToken: token)
        }.value
    }

    /// Posters and title pages for both the anchor `K` and the new unit `K#sN` are stale after a lock was re-scoped.
    private func invalidate(afterRescoping rescoped: [SeriesUnitScope]) {
        guard !rescoped.isEmpty else { return }
        let keys = rescoped.flatMap { [$0.anchorKey, $0.unitKey] }
        posters.invalidate(keys: keys)
        titleDetail.invalidate(keys: Set(keys))
    }

    private func applyPreferencesReturningStore() -> FlayerPreferencesStore {
        applyPreferences()
        return preferences
    }

    /// Returns when the last `applyPreferences()` and startup migration have settled (for tests and callers right after).
    func settled() async {
        await migrationTask?.value
        await scopesMigrationTask?.value
        await pendingConfigRefreshTask?.value
        await applying?.value
    }

    private func onlineConfigurationChanged() {
        applyPreferences()
        posters.invalidateAll()
        titleDetail.onlineConfigurationChanged()
        // N1: never trigger a Home refresh before the startup 0.6.1 identity migration completes.
        if let migrationTask, !migrationCompleted {
            pendingConfigRefreshTask?.cancel()
            pendingConfigRefreshTask = Task { @MainActor [weak self] in
                await migrationTask.value
                guard !Task.isCancelled, let self else { return }
                self.pendingConfigRefreshTask = nil
                self.posters.invalidateAll()
                self.titleDetail.onlineConfigurationChanged()
                self.model.refresh()
            }
            return
        }
        model.refresh()
    }

    /// Whether online poster matching is on (the match dialog says it is off and offers the switch when it is not).
    var onlineMatchingIsOn: Bool { preferences.value.allowsOnlinePosterMatching }

    /// The first-time notice is shown until one of its two actions is taken.
    var showsOnlineNotice: Bool { preferences.showsOnlinePosterNotice }

    /// 知道了: matching stays on and the notice does not come back.
    func keepOnlineMatching() { preferences.keepOnlinePosterMatching(); applyPreferences() }

    /// 关闭联网匹配: matching goes off at once (no request from now on) and the notice does not come back.
    func turnOffOnlineMatching() {
        preferences.turnOffOnlinePosterMatching()
        applyPreferences()
    }

    /// The switch the match dialog offers while matching is off. The user decided explicitly, so the first-time notice is not needed.
    /// Returns once the resolver has the switch, so a search made right after finds matching on.
    func turnOnOnlineMatching() async {
        preferences.keepOnlinePosterMatching()
        applyPreferences()
        await settled()
    }

    // MARK: Clearing

    /// 清除播放历史: the history, the recent list and everything the wall derived from it (identification rows, automatic posters);
    /// the home screen is empty afterwards. Favorites and bookmarks stay.
    @discardableResult
    func clearPlayHistory() -> MediaLibrary.HistoryClearResult {
        let result = library.clearHistory(translationCacheDirectory: translationCacheDirectory())
        guard result.didCommit else { return result }
        queueWideningTask?.cancel()
        queueWideningTask = nil
        artworkPlaybackCaptureInvalidator()
        classicRecentURLsClearer()
        playlistAutosaveClearer()
        lastGroundRemover()
        thumbnailCacheClearer()
        transcriptCache?.clear()
        remoteCacheClearer()
        titleDetail.clearDiscoveryCache()
        titleDetail.discardDurationProbes()
        posters.discardHistory()
        model.refresh()
        return result
    }

    /// 清除缩略图缓存: the playlist thumbnails and the poster cache (fetched and generated posters; images the user chose stay).
    @discardableResult
    func clearThumbnailCaches() -> Result<Void, Error> {
        guard let store = library.artworkStore else { return .failure(ArtworkStoreError.notMigrated) }
        do { try store.clearCacheChecked() } catch { return .failure(error) }
        thumbnailCacheClearer()
        posters.invalidateAll()
        model.refresh()
        return .success(())
    }

    /// 清除手动归类: deletes every `media_placement` row so automatic series/film/special classification applies again.
    /// Returns `.success(removedCount)` or `.failure(error)` so callers can distinguish a DB error from an empty table.
    @discardableResult
    func clearManualPlacements() -> Result<Int, Error> {
        guard let store = library.artworkStore else { return .failure(ArtworkStoreError.notMigrated) }
        do {
            let removed = try store.clearAllPlacements()
            model.refresh()
            return .success(removed)
        } catch {
            return .failure(error)
        }
    }

    // MARK: Playback artwork

    func artworkPlaybackOpened(_ url: URL) {
        guard preferences.value.persistHistory else { return }
        posters.playbackOpened(url)
    }

    @discardableResult
    func artworkPlaybackFrame(_ frame: RGBFrame, for url: URL, generation: Int) -> Task<Void, Never>? {
        guard preferences.value.persistHistory, !posters.isPassive,
              let resolver, let store = library.artworkStore, store.currentGeneration == generation,
              let token = store.frameWorkToken else { return nil }
        return Task { [weak self] in
            guard await resolver.offerPlaybackFrame(frame, for: url, generation: generation, frameToken: token),
                  let self, self.preferences.value.persistHistory,
                  store.currentGeneration == generation, store.frameWorkToken == token else { return }
            self.posters.playbackFrameAvailable(for: url)
        }
    }

    // MARK: Per-title actions

    /// 播放 / 继续播放: the file the title resumes, from its saved position when it has one.
    /// Opens at once, then puts the title's episodes around the playing item once discovery finishes.
    func play(_ title: HomeTitle) {
        openFromTile(title, startTime: title.resumeStartTime)
    }

    /// 从头播放: the same file from the start.
    func playFromStart(_ title: HomeTitle) {
        openFromTile(title, startTime: 0)
    }

    private func openFromTile(_ title: HomeTitle, startTime: Double?) {
        let playingURL = title.resumeItem.url
        opener(FlayerOpenRequest(source: .url(playingURL), startTime: startTime))
        queueWideningTask?.cancel()
        // A resumable member film or a collection tile plays the chosen film alone and never widens into an episode queue (decisions 9, 12, §5).
        guard title.resumesMemberFilmKey == nil && !title.isCollection else {
            queueWideningTask = nil
            return
        }
        let drives = self.drives
        queueWideningTask = Task { [weak self] in
            guard let self else { return }
            let (detail, queue) = await self.titleDetail.localDetailsAndQueue(for: title, playingURL: playingURL, drives: drives)
            guard !Task.isCancelled else { return }
            self.queueWidener(title, detail, playingURL, queue)
        }
    }

    /// Replaces `playlist` around `playingURL` without triggering `onRequestPlay` (playback continues uninterrupted),
    /// provided `activeURL` still matches `playingURL`. Leftover items of any older queue are removed.
    @discardableResult
    static func applyWidenedQueue(_ queue: [MediaSource], playingURL: URL,
                                  to playlist: PlaylistStore, activeURL: URL?) -> Bool {
        guard !queue.isEmpty,
              let activeURL,
              TitleDetailQueueBuilder.urlsMatch(activeURL, playingURL),
              let current = TitleDetailQueueBuilder.currentSource(for: playingURL, in: queue) else {
            return false
        }
        playlist.load(sources: queue)
        playlist.setCurrent(current)
        return true
    }

    /// 从最近播放中移除: every file of the title (including attached member films) leaves the recent list
    /// (see `MediaLibrary.removeFromRecent`); favorites and bookmarks are kept.
    func removeFromRecent(_ title: HomeTitle) {
        library.removeFromRecent(mediaIDs: title.allMediaIDsWithFilms, titleKeys: title.allMemberKeysWithFilms)
        model.refresh()   // the tile goes away; the other titles keep their posters
    }

    /// 在访达中显示: local files only. False when the title is not a local file (nothing is shown).
    @discardableResult
    func reveal(_ title: HomeTitle) -> Bool {
        guard title.canReveal else { return false }
        if title.resumeItem.url.isFileURL {
            revealer([title.resumeItem.url])
            return true
        }
        if title.isCollection,
           let localURL = title.memberFilms.flatMap(\.title.items).first(where: { $0.url.isFileURL })?.url {
            revealer([localURL])
            return true
        }
        return false
    }

    // MARK: Film collection membership actions (070-decision §5, UI spec §6–7)

    /// `不并入合集` on a Home collection tile (or single film tile): writes a `.standalone` placement for every part
    /// so the collection splits back into separate film tiles (or keeps one film out). Preserves any existing `tmdb_ref`.
    @discardableResult
    func keepOutOfCollection(_ title: HomeTitle) async -> Result<Void, HomeActionError> {
        guard let store = library.artworkStore else { return .failure(.posterStoreUnavailable) }
        guard preferences.value.persistHistory else { return .failure(.historyOff) }
        let urls: [URL] = title.isCollection
            ? (title.memberFilms.flatMap { $0.title.items.map(\.url) } + title.items.map(\.url))
            : title.items.map(\.url)
        let paths = Array(Set(urls.compactMap { MediaLibrary.placementPath(for: $0, drives: drives) }))
        guard !paths.isEmpty else { return .failure(.saveFailed) }
        do {
            try store.setPlacements(
                paths: paths,
                role: .standalone,
                seriesKey: nil,
                tmdbRef: nil,
                preserveExistingTMDBRef: true,
                persistHistory: true
            )
        } catch {
            return .failure(mapChoiceError(error))
        }
        await model.refreshAndWait()
        return .success(())
    }

    /// `不并入合集` for a single part of a film collection: writes a `.standalone` placement for that part's copies only,
    /// leaving the rest of the collection untouched.
    @discardableResult
    func keepPartOutOfCollection(partKey: String, in title: HomeTitle) async -> Result<Void, HomeActionError> {
        guard let store = library.artworkStore else { return .failure(.posterStoreUnavailable) }
        guard preferences.value.persistHistory else { return .failure(.historyOff) }
        guard let member = title.memberFilms.first(where: { $0.title.key == partKey || $0.title.memberKeys.contains(partKey) }) else {
            return .failure(.saveFailed)
        }
        let paths = Array(Set(member.title.items.compactMap { MediaLibrary.placementPath(for: $0.url, drives: drives) }))
        guard !paths.isEmpty else { return .failure(.saveFailed) }
        do {
            try store.setPlacements(
                paths: paths,
                role: .standalone,
                seriesKey: nil,
                tmdbRef: nil,
                preserveExistingTMDBRef: true,
                persistHistory: true
            )
        } catch {
            return .failure(mapChoiceError(error))
        }
        await model.refreshAndWait()
        return .success(())
    }

    /// `恢复自动判断` on a standalone film tile that opted out of a collection: deletes its `media_placement` row(s)
    /// so the film folds back into its collection automatically.
    @discardableResult
    func restoreAutomaticCollectionMembership(for title: HomeTitle) async -> Result<Void, HomeActionError> {
        guard let store = library.artworkStore else { return .failure(.posterStoreUnavailable) }
        guard preferences.value.persistHistory else { return .failure(.historyOff) }
        let paths = Array(Set(title.items.compactMap { MediaLibrary.placementPath(for: $0.url, drives: drives) }))
        guard !paths.isEmpty else { return .failure(.saveFailed) }
        do {
            try store.removePlacements(forPaths: paths, persistHistory: true)
        } catch {
            return .failure(mapChoiceError(error))
        }
        await model.refreshAndWait()
        return .success(())
    }

    private func targetKeys(for title: HomeTitle) -> [String] {
        var result: [String] = []
        var seen = Set<String>()
        // Write/restore only `title.key` plus keys folded by Pass 3 (online-entry fold); Pass 1 year-less and A2 alias keys keep single-key behavior.
        for key in [title.key] + title.onlineFoldedMemberKeys where !key.isEmpty && !HomeModelBuilder.isNetworkKey(key) {
            if seen.insert(key).inserted { result.append(key) }
        }
        return result
    }

    private func mapChoiceError(_ error: Error) -> HomeActionError {
        if let choiceError = error as? ArtworkChoiceError {
            switch choiceError {
            case .matchingOff: return showsOnlineNotice ? .noticeUnanswered : .matchingOff
            case .historyOff: return .historyOff
            case .noPicture, .unusablePicture: return .noPicture
            case .storeFailed: return .saveFailed
            }
        }
        if let storeError = error as? ArtworkStoreError {
            switch storeError {
            case .historyOff: return .historyOff
            default: return .saveFailed
            }
        }
        return .noPicture
    }

    /// 选择图片…: the image is validated and stored, and the title is locked to it.
    /// On a split unit tile (`K#sN`), locks both the `K#sN` image and the `(K, N)` decision so auto-revert cannot undo it (S4).
    func chooseImage(for title: HomeTitle, at fileURL: URL) async -> Result<Void, HomeActionError> {
        guard !HomeModelBuilder.isNetworkKey(title.key) else { return .failure(.saveFailed) }
        guard let resolver else { return .failure(.posterStoreUnavailable) }
        if let scope = title.unitScope {
            do {
                try await resolver.chooseImage(at: fileURL, forUnit: scope)
            } catch is ArtworkImageError {
                return .failure(.unusableImage)
            } catch {
                return .failure(.saveFailed)
            }
            let affected = [scope.anchorKey, scope.unitKey]
            posters.invalidate(keys: affected)
            titleDetail.invalidate(keys: Set(affected))
            model.refresh()
            return .success(())
        }
        let keys = targetKeys(for: title)
        do {
            if keys.count > 1 {
                try await resolver.chooseImage(at: fileURL, forKeys: keys)
            } else {
                try await resolver.chooseImage(at: fileURL, forKey: title.key)
            }
        } catch is ArtworkImageError {
            return .failure(.unusableImage)
        } catch {
            return .failure(.saveFailed)
        }
        let invalidateList = keys.isEmpty ? [title.key] : keys
        posters.invalidate(keys: invalidateList)
        titleDetail.invalidate(keys: Set(invalidateList))
        model.refresh()
        return .success(())
    }

    /// 恢复自动海报: the image or match the user chose is removed and the title follows the source order again.
    func restoreAutomaticPoster(for title: HomeTitle) async -> Result<Void, HomeActionError> {
        guard !HomeModelBuilder.isNetworkKey(title.key) else { return .success(()) }
        if let scope = title.unitScope {
            return await restoreAutomaticUnit(scope).map { _ in () }
        }
        guard let resolver else { return .failure(.posterStoreUnavailable) }
        let keys = targetKeys(for: title)
        do {
            if keys.count > 1 {
                try await resolver.restoreAutomatic(forKeys: keys)
            } else {
                try await resolver.restoreAutomatic(forKey: title.key)
            }
        } catch { return .failure(.saveFailed) }
        let invalidateList = keys.isEmpty ? [title.key] : keys
        posters.invalidate(keys: invalidateList)
        titleDetail.invalidate(keys: Set(invalidateList))
        model.refresh()
        return .success(())
    }

    // MARK: Match dialog

    /// The candidates of the installed services for the title the user edited. `kind` is the picker's choice. With matching off the
    /// result says so and nothing is asked.
    func searchCandidates(title: String, year: Int?, kind: MediaKindGuess) async -> ArtworkCandidateSearch {
        guard let resolver else { return ArtworkCandidateSearch(state: .noServices, candidates: [], failedServices: []) }
        let text = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return ArtworkCandidateSearch(state: .searched, candidates: [], failedServices: []) }
        return await resolver.searchCandidates(ArtworkQuery(title: text, year: year, kind: kind))
    }

    /// The picture of a candidate row, decoded at `pixelWidth` (nil when it cannot be fetched).
    func candidatePoster(_ candidate: ArtworkSearchCandidate, pixelWidth: Int) async -> NSImage? {
        if candidate.posterURL.isFileURL {
            return await posters.image(at: candidate.posterURL, pixelWidth: pixelWidth)
        }
        guard let resolver, let data = await resolver.previewData(for: candidate) else { return nil }
        return await posters.decode(data, pixelWidth: pixelWidth)
    }

    /// The user chose a candidate: it is stored for the title and the title is locked to it.
    /// On a split unit tile (`K#sN`), delegates to unit scope (never writing `K#sN` to `media_identity`).
    /// On a folded multi-key tile (decision 4), locks every member key with a single poster fetch.
    func choose(_ candidate: ArtworkSearchCandidate, for title: HomeTitle) async -> Result<Void, HomeActionError> {
        guard !HomeModelBuilder.isNetworkKey(title.key) else { return .failure(.saveFailed) }
        if let scope = title.unitScope {
            return await choose(candidate, forUnit: scope).map { _ in () }
        }
        guard let resolver else { return .failure(.posterStoreUnavailable) }
        let keys = targetKeys(for: title)
        do {
            if keys.count > 1 {
                try await resolver.choose(candidate, forKeys: keys)
            } else {
                try await resolver.choose(candidate, forKey: title.key)
            }
        } catch {
            return .failure(mapChoiceError(error))
        }
        if keys.count > 1 {
            // Ensure identities per member key so files keep their own keys instead of partial 16-file re-keying (d3.md H3).
            let bySource = Dictionary(grouping: title.items) { $0.sourceKey.isEmpty ? title.key : $0.sourceKey }
            for key in keys {
                let keyItems = (bySource[key] ?? []).map { ArtworkItem(mediaID: $0.id, url: $0.url, libraryTitle: $0.title) }
                if !keyItems.isEmpty {
                    await resolver.ensureIdentities(for: keyItems, key: key)
                }
            }
        } else {
            await resolver.ensureIdentities(for: title.artworkItems, key: title.key)
        }
        let invalidateList = keys.isEmpty ? [title.key] : keys
        posters.invalidate(keys: invalidateList)
        titleDetail.invalidate(keys: Set(invalidateList))
        model.refresh()
        return .success(())
    }

    // MARK: Unit-scoped matching & automatic split (0.7.0)

    /// The anchor's own entry `(provider, providerID)` from local data only, or nil when none is known: K's effective artwork row
    /// (a row pending the 0.7.0 scope migration does not count: it still carries the unit's entry), then K's `online_match_cache`
    /// series row. `fallback` is what the caller knows (a drive page's anchor).
    private func resolvedAnchorIdentity(for scope: SeriesUnitScope, fallback: (provider: String, providerID: String)? = nil)
        -> (provider: String, providerID: String, title: String?, year: Int?, posterFile: URL?)? {
        if let store = library.artworkStore {
            if let rec = store.record(forKey: scope.anchorKey), !rec.isPendingRescope,
               rec.source == .online || rec.userLocked, !rec.provider.isEmpty, !rec.providerID.isEmpty {
                return (rec.provider, rec.providerID, rec.matchedTitle, rec.matchedYear, store.fileURL(for: rec))
            }
            if let cached = store.onlineMatch(forKey: scope.anchorKey, kind: "series"),
               !cached.isMiss, !cached.provider.isEmpty, !cached.providerID.isEmpty {
                return (cached.provider, cached.providerID, cached.matchedTitle.isEmpty ? nil : cached.matchedTitle, cached.matchedYear, nil)
            }
        }
        if let fallback, !fallback.provider.isEmpty, !fallback.providerID.isEmpty {
            return (fallback.provider, fallback.providerID, nil, nil, nil)
        }
        return nil
    }

    /// The anchor's own entry as a row of the season-scoped match dialog ("always in the list", UI spec 4): service, id, matched
    /// title and year of K, kind `.series`, and K's local poster file as `posterURL` (`candidatePoster` loads file URLs).
    ///
    /// Always returns a candidate. When no answer for the anchor is known (right after the 0.7.0 scope migration its row is
    /// pending and its match cache rows are gone until it re-resolves) the id is empty and the title comes from `anchorTitle`
    /// or the key; the screen then passes `isAnchorCandidate: true` when that row is picked.
    func anchorCandidate(for scope: SeriesUnitScope, anchorTitle: String? = nil, posterFile: URL? = nil,
                         fallback: (provider: String, providerID: String)? = nil) -> ArtworkSearchCandidate {
        let known = resolvedAnchorIdentity(for: scope, fallback: fallback)
        let keyBase = scope.anchorKey.split(separator: "|", maxSplits: 1).first.map(String.init) ?? scope.anchorKey
        let trimmedTitle = anchorTitle?.trimmingCharacters(in: .whitespacesAndNewlines)
        let title = known?.title.flatMap { $0.isEmpty ? nil : $0 } ?? ((trimmedTitle?.isEmpty == false) ? trimmedTitle! : keyBase)
        let service = known.flatMap { ArtworkService(rawValue: $0.provider) } ?? .tmdb
        return ArtworkSearchCandidate(
            service: service, providerID: known?.providerID ?? "", title: title,
            year: known?.year ?? SeriesUnitScope.year(ofKey: scope.anchorKey), kind: .series,
            posterURL: known?.posterFile ?? posterFile ?? Self.noPosterURL)
    }

    /// Stands in for the poster of an anchor row that has no local picture (the file does not exist: the image loads as nil).
    static let noPosterURL = URL(fileURLWithPath: "/.flayer-no-poster.jpg")

    /// Matches an ordinary search result against the anchor key's normalized title and year when the anchor's own stored match
    /// is currently unavailable (e.g. pending rescope with its cache cleared) so choosing the anchor still writes a locked `merge`.
    private static func candidateMatchesAnchorKey(_ candidate: ArtworkSearchCandidate, anchorKey: String) -> Bool {
        guard !anchorKey.isEmpty,
              candidate.kind != .film,
              candidate.contentFacts?.media != .movie else { return false }
        let stripped = ArtworkTitleMatcher.stripTrailingYear(candidate.title)
        let candidateKey = MediaTitleParser.titleKey(title: stripped, year: candidate.year)
        return !candidateKey.isEmpty && candidateKey == anchorKey
    }

    /// Season-scoped match ("匹配本季…" on the predecessor's page, or the match dialog of a split unit's own page).
    /// Picking the anchor's own entry writes a locked `merge` and returns `.mergedIntoAnchor(anchorKey:season:)` (the view navigates
    /// to the anchor's page with season N selected: `TitleDetailModel.seasonID(forFolderSeason:)`); any other entry writes a locked
    /// `split` decision + `K#sN` artwork lock and returns `.split`.
    ///
    /// `isAnchorCandidate` is true when the picked row is the dialog's anchor row (`UnitMatchContext.anchorCandidate`). That is
    /// what the screen must pass: the store alone can not always name the anchor's entry (right after the 0.7.0 scope migration
    /// the anchor's row is pending and hidden, and its match cache rows were dropped until it re-resolves). The pick is also a
    /// merge when its provider id equals the anchor's resolvable id, or when the anchor is pending and the candidate's normalised
    /// title and year match the anchor key; with none of those, it is a split.
    func choose(
        _ candidate: ArtworkSearchCandidate,
        forUnit scope: SeriesUnitScope,
        isAnchorCandidate: Bool = false
    ) async -> Result<UnitMatchOutcome, HomeActionError> {
        guard let resolver else { return .failure(.posterStoreUnavailable) }
        if isAnchorCandidate { return await mergeUnitIntoAnchor(scope) }
        if let anchor = resolvedAnchorIdentity(for: scope) {
            if candidate.service.rawValue == anchor.provider,
               candidate.providerID == anchor.providerID {
                return await mergeUnitIntoAnchor(scope)
            }
        } else if Self.candidateMatchesAnchorKey(candidate, anchorKey: scope.anchorKey) {
            return await mergeUnitIntoAnchor(scope)
        }
        do {
            try await resolver.choose(candidate, forUnit: scope)
        } catch {
            return .failure(mapChoiceError(error))
        }
        let affected = [scope.anchorKey, scope.unitKey]
        posters.invalidate(keys: affected)
        titleDetail.invalidate(keys: Set(affected))
        model.refresh()
        return .success(.split(unitKey: scope.unitKey))
    }

    /// Writes a locked `merge` decision for `scope` and removes any `K#sN` lock, returning `(anchorKey, season)` for navigation.
    func mergeUnitIntoAnchor(_ scope: SeriesUnitScope) async -> Result<UnitMatchOutcome, HomeActionError> {
        guard let resolver else { return .failure(.posterStoreUnavailable) }
        guard preferences.value.persistHistory else { return .failure(.historyOff) }
        do {
            try await resolver.mergeUnit(scope)
        } catch {
            return .failure(mapChoiceError(error))
        }
        let affected = [scope.anchorKey, scope.unitKey]
        posters.invalidate(keys: affected)
        titleDetail.invalidate(keys: Set(affected))
        model.refresh()
        return .success(.mergedIntoAnchor(anchorKey: scope.anchorKey, season: scope.season))
    }

    /// Restores automatic recognition for a single unit ("恢复本季自动识别", or "恢复自动海报" on a split unit's own page).
    /// Deletes both the `K#sN` artwork lock and the `(K, N)` decision row (a locked `merge` or `split`, an automatic row too);
    /// nothing else of K changes. The automatic pass may decide again afterwards.
    ///
    /// The returned `.mergedIntoAnchor(anchorKey:season:)` is a navigation hint only ("the unit's own page is gone, show season N
    /// of the anchor"): it is returned even when nothing was merged, for example when the unit had no decision, and even when
    /// the pass splits the season again later. The case is not renamed because the hint is the same one a locked merge returns.
    func restoreAutomaticUnit(_ scope: SeriesUnitScope) async -> Result<UnitMatchOutcome, HomeActionError> {
        guard let resolver else { return .failure(.posterStoreUnavailable) }
        do {
            try await resolver.restoreAutomatic(forUnit: scope)
        } catch {
            return .failure(.saveFailed)
        }
        let affected = [scope.anchorKey, scope.unitKey]
        posters.invalidate(keys: affected)
        titleDetail.invalidate(keys: Set(affected))
        model.refresh()
        return .success(.mergedIntoAnchor(anchorKey: scope.anchorKey, season: scope.season))
    }

    /// Invalidates the detail cache, bumps `decisions[K]` on anchor keys without wiping `checkedAutoSplit[K]` (N23),
    /// invalidates unit keys `K#sN`, and refreshes Home whenever an automatic pass wrote splits or reverted splits (N10, N12).
    private func announceUnitDecisionChanges(_ result: AutoSplitPassResult) {
        guard result.hasChanges else { return }
        let anchorKeys = result.affectedAnchorKeys
        let unitKeys = result.affectedUnitKeys
        titleDetail.noteUnitMembershipChanged(unitKeys: Set(unitKeys))
        for anchorKey in anchorKeys {
            posters.noteUnitMembershipChanged(anchorKey: anchorKey)
        }
        posters.invalidate(keys: unitKeys)
        model.refresh()
    }

    /// Runs the automatic folder-season split pass for `anchorKey` over the supplied full item set (callable from both Home and Detail).
    @discardableResult
    func evaluateAutoSplits(anchorKey: String, items: [ArtworkItem]) async -> AutoSplitPassResult {
        guard preferences.value.persistHistory, onlineMatchingIsOn, !posters.isPassive,
              let resolver, !anchorKey.isEmpty,
              !SeriesUnitScope.isUnitKey(anchorKey),
              !HomeModelBuilder.isNetworkKey(anchorKey) else { return .skipped }
        let result = await resolver.evaluateFolderSeasonSplits(anchorKey: anchorKey, items: items)
        if result.hasChanges {
            announceUnitDecisionChanges(result)
        }
        return result
    }
}
