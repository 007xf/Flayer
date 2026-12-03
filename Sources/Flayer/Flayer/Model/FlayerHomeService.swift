import AppKit

/// Why an action on a title did not work, with the text to show.
enum HomeActionError: Error, Equatable {
    case posterStoreUnavailable
    case unusableImage
    case matchingOff
    case historyOff
    case noPicture
    case saveFailed

    var message: String {
        switch self {
        case .posterStoreUnavailable, .saveFailed: return FL("无法保存这张海报")
        case .unusableImage: return FL("这个文件不是可用的图片（支持 JPEG、PNG 和 WebP，不超过 8 MB）")
        case .matchingOff: return FL("在线匹配已关闭")
        case .historyOff: return FL("记录播放历史已关闭")
        case .noPicture: return FL("无法取得这张海报")
        }
    }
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
    private let transcriptCache: FlayerTranscriptCache?
    private let translationCacheDirectory: @MainActor () -> URL?
    private let classicRecentURLsClearer: @MainActor () -> Void
    private let playlistAutosaveClearer: @MainActor () -> Void
    private let artworkPlaybackCaptureInvalidator: @MainActor () -> Void
    /// Clears the byte cache of network videos (cached bytes reveal what was watched).
    private let remoteCacheClearer: @MainActor () -> Void

    private var started = false
    private var migrationTask: Task<Void, Never>?
    private var applying: Task<Void, Never>?
    private var preferenceTask: Task<Void, Never>?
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
         thumbnailCacheClearer: @escaping @MainActor () -> Void = {}, transcriptCache: FlayerTranscriptCache? = nil,
         translationCacheDirectory: @escaping @MainActor () -> URL? = { nil },
         classicRecentURLsClearer: @escaping @MainActor () -> Void = {},
         playlistAutosaveClearer: @escaping @MainActor () -> Void = {},
         artworkPlaybackCaptureInvalidator: @escaping @MainActor () -> Void = {},
         remoteCacheClearer: @escaping @MainActor () -> Void = {},
         probeDuration: (@Sendable (URL) async -> Double?)? = nil) {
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
                                                   allowsMatching: { preferences.value.onlinePosterMatching },
                                                   recordsHistory: { preferences.value.persistHistory }, isPassive: isPassive,
                                                   drives: drives, probeDuration: probeDuration)
        self.opener = opener
        self.queueWidener = queueWidener
        self.revealer = revealer
        self.thumbnailCacheClearer = thumbnailCacheClearer
        self.transcriptCache = transcriptCache
        self.translationCacheDirectory = translationCacheDirectory
        self.classicRecentURLsClearer = classicRecentURLsClearer
        self.playlistAutosaveClearer = playlistAutosaveClearer
        self.remoteCacheClearer = remoteCacheClearer
        self.artworkPlaybackCaptureInvalidator = artworkPlaybackCaptureInvalidator
        applyPreferences()
    }

    deinit {
        migrationTask?.cancel()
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
        if preferences.value.persistHistory, let artworkStore = library.artworkStore {
            let beforeMigration = onBeforeMigration
            migrationTask = Task { @MainActor [weak self] in
                if let beforeMigration {
                    await beforeMigration()
                }
                _ = await Task.detached(priority: .utility) {
                    artworkStore.migrate061Identities(persistHistory: true)
                }.value
                guard !Task.isCancelled, let self else { return }
                self.migrationCompleted = true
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
                await FlayerObservation.nextChange { _ = store.value.persistHistory; _ = store.value.onlinePosterMatching; _ = store.value.driveFrameReading }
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
        let matching = preferences.value.onlinePosterMatching
        let frameReading = preferences.value.driveFrameReading
        library.artworkStore?.setFrameWorkEnabled(recordsHistory)
        if !recordsHistory { library.cancelPlaybackMetadataProbes() }
        posters.recordsHistory = recordsHistory
        let active = online?.isolated == false && matching && recordsHistory
        if posters.onlineActive != active {
            posters.onlineActive = active
            if active { posters.onlineConfigurationChanged() }
        }
        guard let resolver else { return }
        let previous = applying
        applying = Task { [online] in
            await previous?.value
            await resolver.setRecordsHistory(recordsHistory)
            await resolver.setDriveFrameReading(frameReading)
            if let online { await resolver.applyOnline(online, switchOn: matching) } else { await resolver.setProviders([]); await resolver.setOnlineEnabled(false) }
        }
    }

    private func applyPreferencesReturningStore() -> FlayerPreferencesStore {
        applyPreferences()
        return preferences
    }

    /// Returns when the last `applyPreferences()` and startup migration have settled (for tests and callers right after).
    func settled() async {
        await migrationTask?.value
        await pendingConfigRefreshTask?.value
        await applying?.value
    }

    private func onlineConfigurationChanged() {
        applyPreferences()
        posters.invalidateAll()
        // N1: never trigger a Home refresh before the startup 0.6.1 identity migration completes.
        if let migrationTask, !migrationCompleted {
            pendingConfigRefreshTask?.cancel()
            pendingConfigRefreshTask = Task { @MainActor [weak self] in
                await migrationTask.value
                guard !Task.isCancelled, let self else { return }
                self.pendingConfigRefreshTask = nil
                self.posters.invalidateAll()
                self.model.refresh()
            }
            return
        }
        model.refresh()
    }

    /// Whether online poster matching is on (the match dialog says it is off and offers the switch when it is not).
    var onlineMatchingIsOn: Bool { preferences.value.onlinePosterMatching }

    /// The first-time notice is shown until one of its two actions is taken.
    var showsOnlineNotice: Bool { preferences.showsOnlinePosterNotice }

    /// 知道了: matching stays on and the notice does not come back.
    func keepOnlineMatching() { preferences.keepOnlinePosterMatching() }

    /// 关闭联网匹配: matching goes off at once (no request from now on) and the notice does not come back.
    func turnOffOnlineMatching() {
        preferences.turnOffOnlinePosterMatching()
        applyPreferences()
    }

    /// The switch the match dialog offers while matching is off. The user decided explicitly, so the first-time notice is not needed.
    /// Returns once the resolver has the switch, so a search made right after finds matching on.
    func turnOnOnlineMatching() async {
        preferences.value.onlinePosterMatching = true
        preferences.value.onlinePosterNoticeVersion = FlayerPreferences.currentOnlinePosterNoticeVersion
        preferences.value.onlinePosterNoticeDismissed = true
        applyPreferences()
        await settled()
    }

    // MARK: Clearing

    /// 清除播放历史: the history, the recent list and everything the wall derived from it (identification rows, automatic posters);
    /// the home screen is empty afterwards. Favorites and bookmarks stay.
    func clearPlayHistory() {
        queueWideningTask?.cancel()
        queueWideningTask = nil
        artworkPlaybackCaptureInvalidator()
        library.clearHistory(translationCacheDirectory: translationCacheDirectory())
        classicRecentURLsClearer()
        playlistAutosaveClearer()
        thumbnailCacheClearer()
        transcriptCache?.clear()
        remoteCacheClearer()
        titleDetail.clearDiscoveryCache()
        posters.discardHistory()
        model.refresh()
    }

    /// 清除缩略图缓存: the playlist thumbnails and the poster cache (fetched and generated posters; images the user chose stay).
    func clearThumbnailCaches() {
        thumbnailCacheClearer()
        library.artworkStore?.clearCache()
        posters.invalidateAll()
        model.refresh()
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
        // A resumable member film plays alone and never widens into an episode queue (decisions 9 & 12).
        guard title.resumesMemberFilmKey == nil else {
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
        guard title.canReveal, title.resumeItem.url.isFileURL else { return false }
        revealer([title.resumeItem.url])
        return true
    }

    /// 选择图片…: the image is validated and stored, and the title is locked to it.
    func chooseImage(for title: HomeTitle, at fileURL: URL) async -> Result<Void, HomeActionError> {
        guard let resolver else { return .failure(.posterStoreUnavailable) }
        do {
            try await resolver.chooseImage(at: fileURL, forKey: title.key)
        } catch is ArtworkImageError {
            return .failure(.unusableImage)
        } catch {
            return .failure(.saveFailed)
        }
        posters.invalidate(key: title.key)
        return .success(())
    }

    /// 恢复自动海报: the image or match the user chose is removed and the title follows the source order again.
    func restoreAutomaticPoster(for title: HomeTitle) async -> Result<Void, HomeActionError> {
        guard let resolver else { return .failure(.posterStoreUnavailable) }
        do { try await resolver.restoreAutomatic(forKey: title.key) } catch { return .failure(.saveFailed) }
        posters.invalidate(key: title.key)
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
        guard let resolver, let data = await resolver.previewData(for: candidate) else { return nil }
        return await posters.decode(data, pixelWidth: pixelWidth)
    }

    /// The user chose a candidate: it is stored for the title and the title is locked to it.
    func choose(_ candidate: ArtworkSearchCandidate, for title: HomeTitle) async -> Result<Void, HomeActionError> {
        guard let resolver else { return .failure(.posterStoreUnavailable) }
        do {
            try await resolver.choose(candidate, forKey: title.key)
        } catch let error as ArtworkChoiceError {
            switch error {
            case .matchingOff: return .failure(.matchingOff)
            case .historyOff: return .failure(.historyOff)
            case .noPicture, .unusablePicture: return .failure(.noPicture)
            case .storeFailed: return .failure(.saveFailed)
            }
        } catch {
            return .failure(.noPicture)
        }
        await resolver.ensureIdentities(for: title.artworkItems, key: title.key)
        posters.invalidate(key: title.key)
        model.refresh()
        return .success(())
    }
}
