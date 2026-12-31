import AppKit
import UniformTypeIdentifiers

/// Glue between the backend coordinator and the frontend: user intents, panels,
/// command-runtime callbacks and OSD event consumption. Views call into this
/// object instead of reaching into backend internals.
@MainActor
final class FlayerSession {
    let controller: PlaybackCoordinator
    let ui: FlayerUIState
    let liveDetector = LiveSiteRegistry.standard
    weak var window: NSWindow?
    var onToggleFullscreen: (() -> Void)?
    var onShowSettings: ((FlayerSettingsPane?) -> Void)?
    var onShowPlayInfo: (() -> Void)?
    var onWindowCommand: ((FlayerWindowCommand) -> Void)?
    /// Moves the main window into the film and back (set by the window; none without one).
    weak var roomCamera: RoomCamera?
    /// Counts the orders to play that the camera was told of (`cameraBegins`).
    var cameraOrder = 0
    /// The pages keep what they show until the camera has taken them away (`settlePages`), and the film that is to be the current one then.
    var pagesAreHeld = false
    var playedWhileHeld: (url: URL, before: HomeSelection?)?
    /// Names the film of the ground while the pages are out of the tree (`followWatchedFilm`).
    var watchedFilm: Task<Void, Never>?
    /// What was chosen on the home page when the film was left (`pagesFollow`).
    var selectionWhenLeft: HomeSelection?
    /// The player's numbers before and after the film that was left was closed on arrival (`isStill`).
    var closedOnArrival: (before: UInt64, after: UInt64)?
    /// How often a film was left: what was ordered before that is withdrawn (`isStill`).
    var timesLeft = 0
    /// What a page could not play while the camera was on the way back, and the player's number then (`closeOnArrival`).
    var failedOnTheWay: (error: FlayerError, generation: UInt64)?
    /// The shape of the films played in this run, by address (`noteAspect`). In memory only.
    var knownAspects: [URL: Double] = [:]
    /// User-defined shortcut lookup (settings › 键盘与鼠标); consulted before defaults.
    var customBinding: ((NSEvent) -> FlayerCommandID?)?
    private var eventTask: Task<Void, Never>?
    private var openTask: Task<Void, Never>?
    private let clearClassicRecentURLs: @MainActor () -> Void

    var model: FlayerPlayerModel { controller.model }
    /// Non-contract buffer metrics (forward bytes, read speed, bitrate estimate) and buffer-ahead progress.
    var bufferStatus: PlaybackBufferState { controller.bufferStatus }

    /// Pause until `targetSeconds` of media are buffered ahead (or the cache horizon fills), then resume.
    @discardableResult
    func bufferAheadThenPlay(targetSeconds: Double) -> Task<Bool, Never> {
        controller.bufferAheadThenPlay(targetSeconds: targetSeconds)
    }

    func playNowFromBufferAhead() { controller.playNowFromBufferAhead() }
    func cancelBufferAhead() { controller.cancelBufferAhead() }
    /// Album chosen in the quick-search navigator (feeds album rename/delete commands).
    var selectedAlbumID: Int64?
    /// Jellyfin/Emby stream being played or opened (FlayerMediaServerPlayback.swift).
    var mediaServer = FlayerMediaServerState()
    /// The composed feature service injects individual opt-ins; old/public configurations enable none.
    var vodPlayerFeatureEnabled: (@MainActor (VodPlayerFeature) -> Bool)? {
        didSet { controller.vodPlayer?.skipPermissionsDidChange() }
    }
    lazy var vodPlayback: VodPlaybackBackend = {
        let p = VodPlaybackBackend(databaseURL: controller.library.databaseURL, enabled: { [weak self] f in
            guard let self else { return false }
            let prefs = self.attachedPreferences ?? FlayerPreferencesStore.shared
            if let override = self.vodPlayerFeatureEnabled { return prefs.value.vodEnabled && override(f) }
            return prefs.value.allowsVod(f.appFeature)
        }, historyAllowed: { [weak self] in self?.controller.configuration.persistHistory == true })
        p.onEvent = { [weak self] in self?.handleVodPlayerEvent($0) }
        p.skipPreferences = { [weak self] in
            guard let self else { return nil }
            return self.attachedPreferences ?? .shared
        }
        p.resolveNext = { [weak self] url in await self?.resolveVodNextEpisode(url) }
        p.hlsRulesChanged = { [weak self] in self?.refreshVodPlaybackFeatureSettings(rulesChanged: true) }
        p.activeMarkContext = { [weak self] in
            guard let self, self.controller.item.stage == .ready,
                  let url = self.controller.originalSource?.url else { return nil }
            return (url, self.controller.generation, self.model.position)
        }
        p.validateAnime = { [weak self] chain, url in
            guard let c = self?.controller, c.originalSource?.url == url, c.item.stage == .ready else {
                return .notVodPlayback
            }
            guard c.model.engine == .mpv, let effects = c.commandRuntime?.videoService?.pictureEffects else {
                return .effectsUnavailable
            }
            return effects.vodSelectionError(chain, for: url)
        }
        p.applyAnime = { [weak self, weak p] chain, url in
            guard let effects = self?.controller.commandRuntime?.videoService?.pictureEffects else { return false }
            effects.onVodChainCleared = { [weak p] url in p?.didClearAnime(for: url) }
            if chain == nil { effects.clearVodChain(for: url); return true }
            return effects.selectVodChain(chain, for: url)
        }
        return p
    }()
    /// Call after a change of the unified feature mask. Deactivating a live private derivative drops its local routes.
    /// If VOD itself is still enabled, reopen the original at the corresponding *source* time.
    func refreshVodPlaybackFeatureSettings(rulesChanged: Bool = false) {
        vodPlayback.refreshFeatures()
        guard let lease = controller.vodHLSLease, let media = controller.originalSource?.url,
              VodURLCodec.isVodURL(media), rulesChanged || !vodPlayback.isHLSRuleActive(lease.rule) else { return }
        let position = vodSourceSeconds(atPlayerTime: controller.model.position)
        let playing = controller.isPlaybackRunning
        if (attachedPreferences ?? FlayerPreferencesStore.shared).value.vodEnabled {
            _ = open(.init(source: .url(media), autoplay: playing, startTime: position))
        } else { controller.close() }
    }
    /// Reopening another line uses the original source clock; series marks do not.
    func vodSourceSeconds(atPlayerTime seconds: Double) -> Double {
        controller.vodSourceSeconds(atPlayerTime: seconds)
    }
    private var vodStorage: VodStore?
    /// Optional transport injection before the session creates its VOD store.
    var vodCMSClient: VodCMSClient?
    var vodLineProbe: VodProbe?
    /// Watches a playing 影视 item for a stall (automatic line fail-over); built together with `vod`.
    private var vodStallWatcher: VodStallWatcher?
    /// True once `vod` has been instantiated (lets launch-time preference sync skip allocation when VOD is off).
    var hasVodLoaded: Bool { vodStorage != nil }
    /// VOD catalog façade (search, detail, probing, line switching, source management); created on first use.
    var vod: VodStore {
        if let existing = vodStorage { return existing }
        let created = VodStore(
            preferences: { [weak self] in self?.attachedPreferences ?? .shared },
            library: controller.library,
            client: vodCMSClient ?? VodCMSClient(),
            probe: vodLineProbe ?? VodProbe(),
            currentPlaybackURL: { [weak self] in
                guard let self else { return nil }
                if let url = self.model.media?.sourceURL { return url }
                guard self.model.phase != .idle else { return nil }
                if case .url(let url)? = self.controller.lastOpenRequest?.source { return url }
                return nil
            },
            currentPlaybackPosition: { [weak self] in
                guard let self, self.model.media != nil else { return nil }
                let position = self.model.position
                guard position.isFinite, position >= 0 else { return nil }
                return self.vodSourceSeconds(atPlayerTime: position)
            },
            reopenOutcome: { [weak self] url in
                guard let self, case .url(let requested)? = self.controller.lastOpenRequest?.source, requested == url else { return nil }
                if case .failed = self.model.phase { return false }
                guard self.controller.item.stage == .ready, self.model.media?.sourceURL == url else { return nil }
                return true
            },
            reopen: { [weak self] url, position in
                guard let self else { return Task {} }
                let request = FlayerOpenRequest(source: .url(url), startTime: position,
                                                enginePreference: self.controller.lastOpenRequest?.enginePreference)
                return self.open(request, attachingSubtitles: [], continuingVodLine: true)
            }
        )
        vodStorage = created
        vodPlayback.promotionStore = created
        controller.onVodSubscriptionPlayback = { [weak created] url, finished,height in
            created?.recordSubscriptionPlayback(for: url, finished: finished,observedHeight:height)
        }
        let watcher = VodStallWatcher()
        vodStallWatcher = watcher
        watcher.start(session: self)
        return created
    }

    /// Created when the application preferences register the drive groups.
    private(set) var cloudAccounts: CloudAccountsStore?

    func attachCloudAccounts(to preferences: FlayerPreferencesStore) {
        cloudAccounts = CloudAccountsStore(preferences: preferences, library: controller.library, notice: { [weak controller] text in
            Task { @MainActor in controller?.announceMessage(text, symbol: "exclamationmark.triangle") }
        })
    }
    /// The home screen's data and actions (prepared model, posters, per-title actions); created on first use.
    lazy var home = FlayerHomeService(library: controller.library, online: FlayerHomeService.defaultOnlineService(),
                                      opener: { [weak self] request in self?.open(request) },
                                      queueWidener: { [weak self] title, detail, playingURL, queue in
                                          self?.widenTileQueue(title: title, detail: detail, playingURL: playingURL, queue: queue)
                                      },
                                      lastGroundRemover: { [weak self] in self?.historyClearedAt = Date(); self?.forgetPictures(); self?.forgetShareFolders() },
                                      thumbnailCacheClearer: { [weak self] in
                                          FlayerThumbnailCache.shared.clear()
                                          self?.cinemaStorage?.artwork.clearRemoteCache()
                                      },
                                      transcriptCache: .shared,
                                      translationCacheDirectory: { [weak controller] in controller?.translationService.configuration.cacheDirectory },
                                      classicRecentURLsClearer: clearClassicRecentURLs,
                                      playlistAutosaveClearer: controller.playlist.clearAutosave,
                                      artworkPlaybackCaptureInvalidator: { [weak controller] in controller?.invalidateArtworkPlaybackCapture() },
                                      remoteCacheClearer: { [weak controller] in controller?.clearRemoteCache() })

    /// When the history was cleared last, for this session. The home page reads the library again a moment later, and shows older plays until then.
    private(set) var historyClearedAt: Date?

    /// Hand-off of magnet links, `.torrent` files and cloud share links to another application (Flayer/Handoff).
    lazy var handoff: HandoffCoordinator = makeHandoffCoordinator()
    /// Videos that finished downloading in the folders the user chose to watch.
    lazy var handoffArrivals = HandoffArrivalWatcher(opener: { [weak self] request in self?.open(request) })
    /// Shows the hand-off sheet and the messages around it (set by `startHandoffWatching`).
    var handoffPresenter: HandoffSheetPresenter?

    private var driveBrowserStorage: NASBrowserState?
    var cinemaStorage: CinemaService?
    /// State that belongs to one feature (the cinema page, the offline list, snapshot fields), kept here without a stored property each.
    /// Render fixtures empty it between surfaces.
    let slots = FlayerSessionSlots()
    /// The cinema page's key handler, registered while the page is on screen. The window calls it and knows nothing of the page itself.
    var cinemaPageKeys: ((CinemaPageKey) -> Bool)?
    /// Closes the chart that stands open as a wall on the 影视 page; nil while none does.
    var closeVodWall: (() -> Void)?
    /// Builds the 影视 store for the follow feature at launch (see `startFollowLaunch`).
    private(set) var followLaunchTask: Task<Void, Never>?
    /// The PanSou connection the 影视 settings and the 网盘资源 tab of the 影视 detail share.
    lazy var vodPanSou = VodPanSouConnection(preferences: { [weak self] in self?.attachedPreferences ?? FlayerPreferencesStore.shared },
                                             writer: QuarkFSSaveChannel(discovery: .system))

    /// True once `driveBrowser` has been created or replaced (lets window/menu hooks skip lazy creation at launch).
    var hasDriveBrowserLoaded: Bool { driveBrowserStorage != nil }

    /// Widens the playlist and return origin when tile-play discovery finishes while `playingURL`'s open request
    /// is still active (including the gap between `lastOpenRequest` being recorded and `phase` becoming `.opening`,
    /// or while tearing down an earlier media item). Rejects when the request changed, failed, or playback was closed.
    @discardableResult
    func widenTileQueue(title: HomeTitle, detail: TitleDetailLocal, playingURL: URL, queue: [MediaSource]) -> Bool {
        guard case .url(let requestedURL)? = controller.lastOpenRequest?.source,
              TitleDetailQueueBuilder.urlsMatch(requestedURL, playingURL) else {
            return false
        }
        switch controller.item.stage {
        case .none, .failed:
            return false
        case .resolving, .loading:
            break
        case .ready:
            if let current = model.media?.sourceURL,
               !TitleDetailQueueBuilder.urlsMatch(current, playingURL) {
                return false
            }
        }
        guard FlayerHomeService.applyWidenedQueue(queue, playingURL: playingURL,
                                                  to: controller.playlist, activeURL: playingURL) else {
            return false
        }
        ui.updateNavigation { $0.widenOrigin(key: title.key, urls: TitleDetailQueueBuilder.originURLs(for: detail)) }
        return true
    }

    /// Where the saved shares were opened last goes with the history, when it is cleared and when it is switched off; and what was opened
    /// without one when it is switched on.
    func forgetShareFolders() {
        driveBrowserStorage?.forgetShareFolders()
    }
    func disarmDriveDoubleClick() { driveBrowserStorage?.disarmDoubleClick() }

    /// The drive browser's state. It lives here, not in its view, so that it survives playback (the page host is torn down while media
    /// plays and the panel host is rebuilt each time it opens). Render fixtures replace it.
    var driveBrowser: NASBrowserState {
        get {
            if let existing = driveBrowserStorage { return existing }
            var services = DriveBrowserServices.live(library: controller.library, online: home.online,
                                                     remoteCache: controller.remoteCache ?? (ArtworkOnlineEnvironment.isIsolated ? nil : .shared))
            services.art = driveArt
            let state = NASBrowserState(environment: .live(session: self), services: services)
            state.openDetail = { [weak state] entry in state?.showDetail(entry) }
            state.onMarkRefused = { [weak self] in self?.ui.showOSD(FL("无法更新观看状态"), symbol: "exclamationmark.triangle") }
            driveBrowserStorage = state
            return state
        }
        set { driveBrowserStorage = newValue }
    }

    /// 文件 › NAS 与媒体库…, ⌘⇧N, the sidebar row and the search entry: the page of the home column while nothing plays, the panel over the video
    /// while media is open (drive-browser spec 1.2).
    func presentDriveBrowser() {
        switch DriveBrowserHost.forEntryPoint(hasMedia: filmIsHere) {
        case .overlay: ui.overlay = .nasBrowser
        case .page:
            ui.overlay = .none
            ui.navigation.select(.drives)
        }
    }

    /// The sidebar row 影视: the page of the home column. With the section switched off there is no such page, so nothing happens
    /// (`VodAvailability` is the rule; the sidebar does not list the row then either).
    func presentVod() {
        let enabled = (attachedPreferences ?? FlayerPreferencesStore.shared).value.vodEnabled
        guard VodAvailability.page(.vod, vodEnabled: enabled) == .vod else { return }
        ui.overlay = .none
        ui.navigation.select(.vod)
    }

    /// 影院: the page of the home column. With the cinema switched off (or the 影视 master switch it hangs under) there is no such page,
    /// so nothing happens (`CinemaPageAccess` is the rule; the sidebar does not list the row then either). Nothing plays over it.
    func presentCinema() {
        let enabled = (attachedPreferences ?? FlayerPreferencesStore.shared).value.allowsLocal(.cinema)
        guard CinemaPageAccess.page(.cinema, cinemaEnabled: enabled) == .cinema, !filmIsHere else { return }
        ui.overlay = .none
        ui.navigation.select(.cinema)
    }

    /// The notification service of the follow feature (C1). Tests put a fake here before `startFollowLaunch`; the application uses the
    /// system adapter, built on first use (building it neither asks for permission nor touches the system's notification center).
    lazy var followNotifier: any VodFollowNotifying = VodSystemFollowNotifier()

    /// Called when the preferences attach and when the follow switch changes: with the follow feature on, the 影视 store is built now
    /// (the follow check runs from it, even if the user never opens the 影视 page), the notifier is installed before any check, and the
    /// notification route is bound. This happens only while `allowsVod(.seriesSubscriptions)` is true; with it false nothing is built,
    /// installed or bound here (the discovery centre ignores a callback while the switch is off, so a callback bound earlier is inert).
    func startFollowLaunch() {
        followLaunchTask?.cancel()
        followLaunchTask = Task { @MainActor [weak self] in
            guard let self, !Task.isCancelled else { return }
            if (self.attachedPreferences ?? FlayerPreferencesStore.shared).value.allowsVod(.seriesSubscriptions) {
                self.vod.discovery.installFollowNotifier(self.followNotifier)
                self.bindFollowNotificationOpened()
            }
        }
    }

    /// Told of every call of `localFeaturesChanged`, before it acts. For tests; nothing in the app sets it.
    var localFeaturesObserver: (@MainActor (FlayerPreferences, FlayerPreferences) -> Void)?

    /// The effective value of a local feature changed (`FlayerPreferences.changed(from:)`): what the feature left open or running goes
    /// away at once. A feature turned off while its page is the route sends the column back to the home page.
    func localFeaturesChanged(from old: FlayerPreferences, to new: FlayerPreferences) {
        localFeaturesObserver?(old, new)
        for change in FlayerLocalFeature.changes(from: old, to: new) where !change.enabled {
            switch change.feature {
            case .cinema:
                cinemaFeatureChanged(enabled: false)
                if ui.navigation.route.page == .cinema { ui.navigation.select(.home) }
            case .subtitleSync, .smartPlaylists, .episodePatterns:
                LocalToolsHooks.closeLocalTools(disabledIn: new)
            case .fileOrganizer:
                FileOrganizerDialog.dismissIfOpen(session: self)
            case .offlinePrefetch:
                OfflineEpisodesSheet.dismissIfOpen(session: self)
            case .seriesTracks:
                break
            }
        }
    }

    init(controller: PlaybackCoordinator, ui: FlayerUIState? = nil,
         clearClassicRecentURLs: @escaping @MainActor () -> Void = {}) {
        self.controller = controller
        let ui = ui ?? FlayerUIState()
        self.ui = ui
        self.clearClassicRecentURLs = clearClassicRecentURLs
        controller.allowsSystemPlaybackCommand = { [weak self] in self?.ui.roomMove != .leaving }
        ui.video = controller.currentVideoAdjustments
        ui.audio = controller.currentAudioSettings
        // Auto-hide follows playback that is really running (playing, or a short buffering stall), not the pause control:
        // while a source opens or loads the controls stay visible.
        ui.isPlaying = { [weak controller] in controller?.isPlaybackRunning ?? false }
        ui.isPressed = { NSEvent.pressedMouseButtons & 1 != 0 }
        ui.onDisarmDoubleClick = { [weak self] in
            self?.disarmDriveDoubleClick()
            self?.cinemaDisarm()
        }
        controller.onArtworkPlaybackSourceChanged = { [weak controller] url in
            controller?.library.artworkStore?.setArtworkPlaybackSource(url)
        }
        controller.onArtworkPlaybackOpened = { [weak self] url in self?.home.artworkPlaybackOpened(url) }
        controller.onArtworkPlaybackFrame = { [weak self] url, frame, generation in
            self?.home.artworkPlaybackFrame(frame, for: url, generation: generation)
        }
        controller.onItemGenerationChanged = { [weak self] reopeningSameFile in
            // Comments and a typed subtitle belong to the file: repeat-one and engine switches keep them.
            guard let self, !reopeningSameFile else { return }
            self.danmakuLoad &+= 1
            self.ui.vodDanmaku = nil
            self.ui.manualSubtitle = nil
            self.offlineIfLoaded?.itemChanged(url: nil) // Invalidate pending automatic work, not a manual prefetch.
        }
        controller.onNewItemOpened = { [weak self] url in
            self?.offlineIfLoaded?.itemChanged(url: url)
        }
        controller.bufferStatus.onBufferAheadCompleted = { [weak self] in
            self?.ui.showOSD(FL("缓存好了，开始播放"), symbol: "checkmark.circle")
        }
        installCommandRuntime()
        ui.roomChanged = { [weak self] in self?.settlePages() }
        ui.stage.provider = RoomPictureProvider(session: self)
        ui.stage.keepsLastGround = { [weak self] in
            guard let self, !FlayerSnapshotMode.isActive else { return false }
            return (self.attachedPreferences ?? FlayerPreferencesStore.shared).value.persistHistory && self.controller.configuration.persistHistory
        }
        controller.vodPlayer = vodPlayback
        consumeEvents()
        observeMedia()
        observeHold()
    }

    deinit {
        eventTask?.cancel(); openTask?.cancel(); mediaTask?.cancel(); holdTask?.cancel(); watchedFilm?.cancel(); mediaServer.pending?.cancel()
        // A media-server stream still reports stopped and deletes its subtitle files.
        if let stream = mediaServer.active { Task { @MainActor in stream.finish() } }
    }

    private var mediaTask: Task<Void, Never>?
    private var holdTask: Task<Void, Never>?

    /// The coordinator ends a hold by itself (the start of the media, the live edge, a failure): the pill goes with it.
    private func observeHold() {
        let hold = controller.holdPlayback
        holdTask = Task { [weak self] in
            while !Task.isCancelled {
                await FlayerObservation.nextChange { _ = hold.direction }
                guard let self else { return }
                if hold.direction == nil, self.ui.holdIndicator != nil { self.ui.holdIndicator = nil }
            }
        }
    }

    /// True while a non-file source is open or opening (used to pause drive frame reads).
    var isNetworkMediaOpenOrOpening: Bool {
        guard hasMedia else { return false }
        if let url = model.media?.sourceURL { return !url.isFileURL }
        if isOpening, case .url(let url)? = controller.lastOpenRequest?.source { return !url.isFileURL }
        return false
    }

    /// Preferences store attached to this session (isolated stores in tests; `.shared` in the live app).
    weak var attachedPreferences: FlayerPreferencesStore? {
        didSet {
            guard oldValue !== attachedPreferences else { return }
            controller.vodPlayer?.skipPermissionsDidChange()
        }
    }

    /// Keeps the drive browser's picture policy in sync with playback and preference state even when no browser view is mounted.
    func syncDrivePicturePolicy(preferences: FlayerPreferences? = nil) {
        guard let browser = driveBrowserStorage else { return }
        let prefs = preferences ?? attachedPreferences?.value ?? FlayerPreferencesStore.shared.value
        browser.applyPicturePolicy(DrivePicturePolicy(preferences: prefs,
                                                      networkMediaOpen: isNetworkMediaOpenOrOpening))
    }

    /// Media server reporting and navigation follow the current media and phase.
    private func observeMedia() {
        let model = controller.model
        mediaTask = Task { [weak self] in
            while !Task.isCancelled {
                self?.clearStaleError()
                await FlayerObservation.nextChange { _ = model.media?.sourceURL; _ = model.phase }
                guard let self else { return }
                self.mediaServerMediaChanged()
                self.vodStallWatcher?.sync(session: self)
                self.ui.updateNavigation { $0.mediaChanged(url: model.media?.sourceURL, hasMedia: self.filmIsHere) }
                if self.hasMedia, let url = model.media?.sourceURL { self.pagesFollow(url) }
                self.settlePages()
                if self.filmIsHere { self.disarmDriveDoubleClick() }
                if model.phase == .playing, let url = model.media?.sourceURL {
                    self.driveBrowserStorage?.playbackSucceeded(url: url)
                }
                self.syncDrivePicturePolicy()
            }
        }
    }

    // MARK: - Speech subtitles

    func transcriptionInput() throws -> TranscriptionInput { try controller.transcriptionInput() }

    func cachedTranscript(for input: TranscriptionInput, variant: TranscriptVariant) async -> CachedTranscript? {
        await controller.cachedTranscript(for: input, variant: variant)
    }

    func useCachedTranscript(_ entry: CachedTranscript, for input: TranscriptionInput) async throws -> Bool {
        try await controller.useCachedTranscript(entry, for: input)
    }

    func makeTranscriptionJob(for input: TranscriptionInput, speech: AITranscriber, engine: TranscriptVariant.Engine,
                              model: URL? = nil, options: TranscriptionPipelineOptions) -> PlaybackTranscriptionJob {
        PlaybackTranscriptionJob(coordinator: controller, input: input, speech: speech, engine: engine, model: model, options: options)
    }

    // MARK: - Opening

    /// Returns the open's task; outside opens await it so a batch opens in order.
    @discardableResult
    func open(_ request: FlayerOpenRequest) -> Task<Void, Never> { open(request, attachingSubtitles: []) }

    /// Reserve the same open slot before the asynchronous inventory lookup, not just when it returns.
    /// A second title tap, normal open or cancellation supersedes the entire choice.
    func openTitleCopy(_ url: URL, mediaID: Int64, startTime: Double?,
                       fallback: @escaping @MainActor () -> Void) -> Task<Void, Never> {
        openTask?.cancel()
        let before = controller.generation
        let task = Task { @MainActor [weak self] in
            guard let self, !Task.isCancelled, self.controller.generation == before else { return }
            let copy = await self.offline.playableCopy(forURL: url, mediaID: mediaID)
            guard !Task.isCancelled, self.controller.generation == before else { return }
            guard let copy else { fallback(); return }
            let opening = before &+ 1
            do {
                // The session slot is already ours; openOfflineEpisode on the session would cancel this task.
                try await self.controller.openOfflineEpisode(copy.identity, using: copy.service, autoplay: true, startTime: startTime)
                guard !Task.isCancelled, self.controller.generation == opening else { return }
                self.ui.showOSD(FL("正在播放存在本机的副本"), symbol: "arrow.down.circle")
            } catch is CancellationError { return }
              catch let error as FlayerError where error.category == .cancelled { return }
              catch {
                // The selection may fail validation before the coordinator increments its generation.
                guard !Task.isCancelled, self.controller.generation == before || self.controller.generation == opening else { return }
                self.controller.discardFailedTitleCopy(for: url)
                fallback()
            }
        }
        openTask = task
        cameraFollows(.init(source: .url(url), startTime: startTime), task)
        return task
    }

    /// Explicit Offline Library action. No UI-owned leases, temporary paths or network retries.
    func openOfflineEpisode(_ identity: OfflineEpisodeIdentity, using store: OfflineEpisodeService,
                            autoplay: Bool = true, startTime: Double? = nil,
                            enginePreference: FlayerEngineKind? = nil) async throws {
        openTask?.cancel()
        // The address of the episode is the store's business; without it the camera goes in without a still.
        let order = cameraBegins(.init(source: .text(""), autoplay: autoplay, startTime: startTime))
        defer { if let order { cameraEnds(order) } }
        try await controller.openOfflineEpisode(identity, using: store, autoplay: autoplay, startTime: startTime,
                                                 enginePreference: enginePreference)
    }

    /// Subtitle files among the opened files are attached to the video instead of being
    /// opened as media; on their own they attach to the video that is playing or opening.
    /// `extra` (/sub=) always attaches.
    /// With `selectingSubtitles` false the attached subtitles load unselected (tagged with
    /// `subtitleLanguages`) and the subtitle language preference chooses among them.
    @discardableResult
    func open(_ request: FlayerOpenRequest, attachingSubtitles extra: [URL], selectingSubtitles: Bool = true,
              subtitleLanguages: [URL: String] = [:], handoffOrigin: HandoffOrigin = .inApp,
              continuingVodLine: Bool = false) -> Task<Void, Never> {
        // Magnet links, .torrent files and share links are handed to another application, never played.
        guard let remaining = handingOffRecognisedItems(in: request, origin: handoffOrigin) else { return Task {} }
        var routed = remaining, subtitles = extra
        if case .files(let urls) = remaining.source, !remaining.appendToPlaylist {
            let routing = Self.routeFiles(urls)
            subtitles = routing.subtitles + extra
            if let media = routing.media {
                routed.source = media
                // Later items of the batch (a playlist advance, a pick from the list) attach their own.
                // A reopen without subtitles (retry, the routed request) keeps the batch's.
                if !routing.byItem.isEmpty || !routing.skipped.isEmpty || !routing.subtitles.isEmpty {
                    controller.setBatchSubtitles(routing.byItem)
                }
                if let notice = Self.unattachedSubtitlesNotice(byItem: routing.byItem, first: routing.subtitles, skipped: routing.skipped) {
                    ui.showOSD(notice, symbol: "captions.bubble")
                }
            } else if !subtitles.isEmpty { return attachSubtitles(subtitles) }
        }
        openTask?.cancel()
        ui.lastError = nil
        let original = routed
        let prepared = applyingPreferences(to: routed, continuingVodLine: continuingVodLine)
        let resumed = original.startTime == nil ? prepared.startTime : nil
        let requestedGeneration = controller.generation
        let task = Task { [weak self] in
            guard let self, !Task.isCancelled else { return }
            var request = prepared
            if continuingVodLine {
                // A pause or play between selecting a line and starting its reopen wins.
                guard self.controller.generation == requestedGeneration else { return }
                request.autoplay = self.controller.userWantsPlayback
            }
            defer { self.syncDrivePicturePolicy() }
            let generation = self.controller.generation &+ (request.appendToPlaylist ? 0 : 1)
            if continuingVodLine { self.vodStallWatcher?.ignoreReopenFailure(generation: generation) }
            do {
                try await self.controller.open(request, attachingSubtitles: subtitles, selecting: selectingSubtitles, languages: subtitleLanguages)
                // The library may not know the duration yet: never resume into the last seconds.
                if let resumed, let duration = self.model.duration, duration > 0, resumed > duration - 8 {
                    self.controller.seek(.absolute(0))
                }
                self.ui.video = self.controller.currentVideoAdjustments
                self.ui.audio = self.controller.currentAudioSettings
                FlayerPreferencesStore.shared.applyMediaSettings()
            } catch is CancellationError {
            } catch let error as FlayerError {
                // A newer session.open cancelled this one: its failure is no longer about what is on screen.
                if error.category != .cancelled, !Task.isCancelled, self.controller.generation == generation {
                    self.vodStallWatcher?.reportOpenFailure(session: self, error: error)
                    self.report(error)
                }
            } catch {
                if !Task.isCancelled, self.controller.generation == generation {
                    self.report(FlayerError(category: .internalError, message: error.localizedDescription))
                }
            }
        }
        openTask = task
        cameraFollows(request, task)
        return task
    }

    /// One request of an outside batch (Finder, Dock, a second instance). Throws CancellationError
    /// when the user cancelled, closed or opened something else meanwhile, so the batch stops.
    func openForBatch(_ request: FlayerOpenRequest) async throws {
        // Everything that arrives here came from outside the app: its hand-off always asks first.
        guard let request = handingOffRecognisedItems(in: request, origin: .external) else { return }
        // Subtitles alone attach to the current video; an engine switch they cause is not a superseded batch.
        if case .files(let urls) = request.source, !request.appendToPlaylist, SubtitleImportRouting.isSubtitleOnly(urls) {
            await open(request).value
            return
        }
        let start = controller.generation
        let task = open(request)
        await task.value
        if task.isCancelled || (!request.appendToPlaylist && controller.generation != start &+ 1) { throw CancellationError() }
    }

    /// Files from the command line. CLIParser has already expanded playlist files into their
    /// entries (`options.files`); the playlist files themselves are not queued again. A playlist
    /// that gave no entries opens on its own so its error shows. /seek= starts the first item
    /// there; /volume=, /sub= and /aud= apply once it has opened. Returns whether anything opened.
    /// `/add` and `/insert` add to the queue without interrupting playback (insert positions are
    /// not modelled by the open request, so both append).
    @discardableResult
    func openLaunchFiles(_ launch: LaunchOptions, handoffOrigin: HandoffOrigin = .inApp) -> Bool {
        let options = handingOffLaunchItems(in: launch, origin: handoffOrigin)
        registerLaunchOverrides(options)
        let playlists = options.playlistFiles.filter(PlaylistCodec.isPlaylistFile)
        let files = options.files.map(\.url) + options.playlistFiles.filter { !PlaylistCodec.isPlaylistFile($0) }
        if options.add || options.insert {
            appendFromLaunch(files, named: playlists, origin: handoffOrigin)
            return !files.isEmpty || !playlists.isEmpty
        }
        let source: FlayerOpenRequest.Source
        // A single playlist opens as itself: as one queued item its lone entry (or a local HLS
        // .m3u8, which parses to itself) would be expanded into similar files. /sort and
        // /randomize were applied to the parsed entries, so then those entries are queued instead.
        if options.directItems.count == 1, let only = options.directItems.first, only.isFileURL, PlaylistCodec.isPlaylistFile(only),
           !(options.sort || options.randomize) || options.files.count < 2 {
            source = .playlist(only)
        } else if !files.isEmpty {
            source = files.count == 1 && files[0].hasDirectoryPath ? .folder(files[0]) : .files(files)
        } else if let first = playlists.first {
            source = .playlist(first)
        } else {
            return false
        }
        // /sub= files travel with the open, so they also choose the engine that renders them;
        // /aud= (and /same) audio needs mpv too, the engine that adds external audio tracks.
        let audio = options.audioURLs, volume = options.volume
        let opening = open(.init(source: source, startTime: options.seekTo, enginePreference: audio.isEmpty ? nil : .mpv),
                           attachingSubtitles: options.subtitleURLs, handoffOrigin: handoffOrigin)
        if !audio.isEmpty || volume != nil {
            Task { [weak self] in
                await opening.value
                guard let self, !opening.isCancelled, self.model.media != nil else { return }
                if let volume { self.controller.setVolume(Double(volume), announce: false) }
                for url in audio {
                    do { try await self.controller.addExternalTrack(url, kind: .audio) }
                    catch is CancellationError { return }
                    catch {
                        let message = (error as? FlayerError)?.message ?? error.localizedDescription
                        self.ui.showOSD(FL("音轨加载失败：\(message)"), symbol: "exclamationmark.triangle")
                    }
                }
            }
        }
        return true
    }

    /// /title=, /user_agent=, /referer= and /headers= go to the coordinator's in-memory table before
    /// anything opens. Only the number of ignored headers is shown, never their names or values.
    private func registerLaunchOverrides(_ options: LaunchOptions) {
        let overrides = options.sourceOverrides
        controller.setSourceOverrides(overrides)
        let dropped = overrides.values.reduce(0) { $0 + $1.droppedHeaderCount }
        if dropped > 0 { ui.showOSD(FL("已忽略 \(dropped) 个无效的请求头"), symbol: "exclamationmark.triangle") }
    }

    /// Switches that act instead of naming media, for local, forwarded and test launches alike.
    /// `openedMedia` is whether the launch already opened something: then /clipboard appends, and
    /// the open dialogs, /cap, /cam and /autoplay stay out of the way. `reopeningLast`
    /// (启动时打开上次的文件) plays the last item only when no switch asked for another source.
    /// `handoffOrigin` is `.external` for a launch forwarded from another process: what it hands off always asks first.
    func applyLaunchActions(_ options: LaunchOptions, openedMedia: Bool, reopeningLast: Bool = false, handoffOrigin: HandoffOrigin = .inApp) {
        var opened = openedMedia
        if options.fromClipboard {
            let append = opened || options.add || options.insert
            if openClipboardAtLaunch(append: append, origin: handoffOrigin), !append { opened = true }
        }
        if !opened, !hasMedia, options.autoplayRequested || (reopeningLast && !options.requestsOtherSource) { opened = reopenLastPlayed() }
        if !opened, options.screenshot || options.camera {
            perform(.init(rawValue: options.screenshot ? "flayer.menu.101_0_1_7" : "flayer.menu.101_0_1_8"))
            opened = true
        }
        if !opened {
            // Deferred: an open panel runs modally and would block the rest of the launch.
            if options.showFileDialog || options.simpleOpen { Task { @MainActor [weak self] in self?.presentOpenPanel() } }
            else if options.showFolderDialog { Task { @MainActor [weak self] in self?.presentOpenPanel(folders: true) } }
            else if options.showURLDialog { presentURL() }
        }
        if options.invalidMagnetCount > 0 { ui.showOSD(FL("这不是有效的磁力链接"), symbol: "exclamationmark.triangle") }
        if options.dvd || options.cdDrive != nil || options.analogTVChannel != nil || options.digitalTVChannel != nil {
            ui.showOSD(FL("macOS 上没有 DVD、CD 或电视设备可用，已忽略对应的启动参数"), symbol: "exclamationmark.triangle")
        } else if options.configName != nil {
            ui.showOSD(FL("Flayer 没有配置预设，已按当前设置启动"), symbol: "slider.horizontal.3")
        }
    }

    /// /clipboard: links or absolute paths on the pasteboard, one per line. Returns whether any were found. Magnet links, share links
    /// (cloud mode) and `.torrent` paths are taken out of the text first and handed off with `origin`; the other lines open or queue.
    @discardableResult
    func openClipboardAtLaunch(append: Bool, text: String? = nil, origin: HandoffOrigin = .inApp) -> Bool {
        let raw = text ?? NSPasteboard.general.string(forType: .string) ?? ""
        let split = HandoffRecogniser.split(text: raw, cloudAvailable: cloudModeMatters(for: raw) && handoff.cloudAvailable)
        handOff(split.items, invalidMagnets: split.invalidMagnetLines, origin: origin)
        let urls = Self.clipboardURLs(from: split.rest)
        guard !urls.isEmpty else {
            if !split.tookSomething { ui.showOSD(FL("剪贴板中没有可播放的地址"), symbol: "doc.on.clipboard") }
            return !split.items.isEmpty
        }
        if append { appendFromLaunch(urls, named: [], origin: origin) }
        else if urls.count == 1 { open(.init(source: .url(urls[0])), attachingSubtitles: [], handoffOrigin: origin) }
        else { open(.init(source: .files(urls)), attachingSubtitles: [], handoffOrigin: origin) }
        return true
    }

    /// The links and paths in clipboard text, one entry per line; a line that carries a web address (a shared sentence
    /// with its title and codes) gives the cleaned address (`LinkExtractor`).
    static func clipboardURLs(from text: String) -> [URL] {
        text.split(whereSeparator: \.isNewline).prefix(256).flatMap { line -> [URL] in
            let text = line.trimmingCharacters(in: .whitespaces)
            // A magnet link stays a magnet URL, which the open path hands off; its tracker addresses are not links to play.
            let magnets = HandoffRecogniser.recognise(in: text, cloudAvailable: false).compactMap { item -> URL? in
                if case .magnet(let magnet) = item { return URL(string: magnet.link) }
                return nil
            }
            if !magnets.isEmpty { return magnets }
            if HandoffRecogniser.mentionsMagnet(in: text) { return [] }
            return clipboardURL(inLine: text).map { [$0] } ?? []
        }
    }

    private static func clipboardURL(inLine text: String) -> URL? {
        switch LinkExtractor.target(of: text) {
        case .address(let url): return url
        case .refused: return nil
        case .other:
            if text.hasPrefix("/") || text.hasPrefix("~") { return URL(fileURLWithPath: (text as NSString).expandingTildeInPath) }
            return URL(string: text).flatMap { $0.scheme == nil ? nil : $0 }
        }
    }

    /// The most recently played item (/autoplay, 启动时打开上次的文件). Returns whether it opened.
    @discardableResult
    func reopenLastPlayed() -> Bool {
        guard let last = controller.library.recent(limit: 1).first?.url,
              !last.isFileURL || FileManager.default.fileExists(atPath: last.path) else { return false }
        open(.init(source: .url(last)))
        return true
    }

    /// /add, /insert: straight to the coordinator's append, which leaves the current item, its
    /// position, comments and any open in progress alone (session.open would not).
    private func appendFromLaunch(_ all: [URL], named playlists: [URL], origin: HandoffOrigin = .inApp) {
        // Straight to the coordinator, so the hand-off filter that `open` applies is applied here.
        let split = HandoffRecogniser.split(files: all, cloudAvailable: all.contains { HandoffRecogniser.mentionsShareHost($0.absoluteString) } && handoff.cloudAvailable)
        handOff(split.items, invalidMagnets: split.invalidMagnets, origin: origin)
        let files = split.rest
        guard !files.isEmpty else {
            if split.tookSomething { return }
            if !playlists.isEmpty { ui.showOSD(FL("播放列表为空或无法读取，没有添加任何项目"), symbol: "exclamationmark.triangle") }
            return
        }
        Task { [weak self] in
            guard let self else { return }
            do {
                // Network links other than live rooms are never saved in the playlist, so count what it gained.
                let before = self.controller.playlist.items.count
                try await self.controller.open(.init(source: .files(files), appendToPlaylist: true))
                let added = self.controller.playlist.items.count - before
                if added <= 0 {
                    self.ui.showOSD(FL("这些网络地址不能加入播放列表，没有添加任何项目"), symbol: "exclamationmark.triangle")
                } else if added < files.count {
                    self.ui.showOSD(FL("已添加 \(added) 项到播放列表，\(files.count - added) 个网络地址未加入"), symbol: "text.badge.plus")
                } else {
                    self.ui.showOSD(FL("已添加 \(added) 项到播放列表"), symbol: "text.badge.plus")
                }
            } catch {
                self.ui.showOSD(FL("添加到播放列表失败：\(error.localizedDescription)"), symbol: "exclamationmark.triangle")
            }
        }
    }

    /// Live quality, autoplay and resume position from settings; explicit request values win.
    private func applyingPreferences(to request: FlayerOpenRequest, continuingVodLine: Bool = false) -> FlayerOpenRequest {
        let prefs = FlayerPreferencesStore.shared.value
        var request = request
        if request.livePolicy == .best { request.livePolicy = prefs.liveQualityPolicy }
        if !continuingVodLine && !prefs.autoplay { request.autoplay = false }
        if request.startTime == nil, !prefs.resumePlayback {
            // The coordinator resumes local files by default; the setting turns that off.
            switch request.source {
            case .url(let url) where url.isFileURL: request.startTime = 0
            case .files(let urls) where urls.count == 1: request.startTime = 0
            default: break
            }
        }
        if request.startTime == nil, prefs.resumePlayback, prefs.persistHistory {
            let single: URL?
            switch request.source {
            case .url(let url): single = url
            case .files(let urls): single = urls.count == 1 ? urls[0] : nil
            default: single = nil
            }
            if let url = single, url.isFileURL, let position = controller.library.resumePosition(for: url), position > 5 {
                let duration = controller.library.duration(for: url)
                if duration <= 0 || position < duration - 8 {
                    request.startTime = position
                    if duration > 0 { ui.showOSD(FL("从 \(FlayerFormat.time(position)) 继续播放"), symbol: "clock.arrow.circlepath") }
                }
            }
        }
        return request
    }

    func cancelOpen() {
        openTask?.cancel()
        controller.cancelOpen()
    }

    /// Waits for an open in progress (a video dropped together with its subtitle), then loads
    /// the subtitles into what is playing. Under AVFoundation the coordinator reopens in mpv.
    private func attachSubtitles(_ subtitles: [URL]) -> Task<Void, Never> {
        let opening = openTask
        return Task { [weak self] in
            await opening?.value
            guard let self, opening?.isCancelled != true else { return }
            guard self.filmIsHere, let media = self.model.media, !media.isStillImage else {
                self.ui.showOSD(FL("请先打开视频，再加载字幕"), symbol: "captions.bubble")
                return
            }
            let engine = self.model.engine
            var loaded: [String] = []
            for url in subtitles {
                do {
                    try await self.controller.addExternalTrack(url, kind: .subtitle)
                    loaded.append(url.lastPathComponent)
                } catch is CancellationError {
                    return
                } catch {
                    let message = (error as? FlayerError)?.message ?? error.localizedDescription
                    self.ui.showOSD(FL("字幕加载失败：\(message)"), symbol: "exclamationmark.triangle")
                    return
                }
            }
            guard self.model.engine == engine else {
                // The coordinator reopened the file in mpv and already said so; reapply the media settings.
                self.ui.video = self.controller.currentVideoAdjustments
                self.ui.audio = self.controller.currentAudioSettings
                FlayerPreferencesStore.shared.applyMediaSettings()
                return
            }
            self.ui.showOSD(FL("已加载字幕：\(loaded.joined(separator: FL("、")))"), symbol: "captions.bubble")
        }
    }

    /// What a batch of opened items plays (nil when it holds only subtitles) and where its
    /// subtitles go. Folders among several items contribute their media files in place
    /// (recursively, as a folder open lists them); a lone folder opens as a folder. `subtitles`
    /// go with what plays first, `byItem` lists every item's own (see `SubtitleImportRouting.assign`)
    /// and `skipped` name episodes that are not in the batch.
    nonisolated static func routeFiles(_ urls: [URL])
        -> (media: FlayerOpenRequest.Source?, subtitles: [URL], byItem: [URL: [URL]], skipped: [URL]) {
        let parts = SubtitleImportRouting.partition(urls)
        guard let first = parts.media.first else { return (nil, parts.subtitles, [:], []) }
        let media = parts.media.count > 1
            ? parts.media.flatMap { url in isFolder(url) ? PlaylistStore.mediaFiles(in: url, recursive: true) : [url] }
            : parts.media
        let source: FlayerOpenRequest.Source, items: [URL]
        if media.count == 1, isFolder(media[0]) {
            // The coordinator plays the folder's files in its own order: route the subtitles to those.
            source = .folder(media[0]); items = PlaybackCoordinator.folderMediaFiles(in: media[0])
        } else if media.isEmpty {
            // Only empty folders: the folder open reports that nothing playable was found.
            source = .folder(first); items = []
        } else {
            source = .files(media); items = media
        }
        // Nothing playable to attach to: the open reports that, the subtitles stay with it.
        guard !items.isEmpty else { return (source, parts.subtitles, [:], []) }
        let assignment = SubtitleImportRouting.assign(parts.subtitles, to: items)
        return (source, assignment.first, assignment.byItem, assignment.skipped)
    }

    /// OSD text naming the subtitles of a batch that did not go with what plays first.
    nonisolated static func unattachedSubtitlesNotice(byItem: [URL: [URL]], first: [URL], skipped: [URL]) -> String? {
        func names(_ urls: [URL]) -> String { urls.map(\.lastPathComponent).sorted().joined(separator: FL("、")) }
        if !skipped.isEmpty { return FL("未加载与所开视频都不对应的字幕：\(names(skipped))") }
        let waiting = Set(first.map(\.standardizedFileURL))
        let later = byItem.values.joined().filter { !waiting.contains($0.standardizedFileURL) }
        return later.isEmpty ? nil : FL("其余字幕将在对应的视频播放时加载：\(names(later))")
    }

    nonisolated static func isFolder(_ url: URL) -> Bool {
        guard url.isFileURL else { return false }
        if url.hasDirectoryPath { return true }
        return (try? url.resourceValues(forKeys: [.isDirectoryKey]))?.isDirectory == true
    }

    func openFiles(_ urls: [URL]) {
        guard !urls.isEmpty else { return }
        if urls.count == 1, urls[0].hasDirectoryPath {
            open(.init(source: .folder(urls[0])))
        } else {
            open(.init(source: .files(urls)))
        }
    }

    /// What typed, pasted or dropped text opens: the address inside it (a shared sentence carries a title, codes and
    /// tags around the address), a path as before, or nothing with a message.
    enum TextOpening {
        /// Magnet links (and, with the cloud mode available, share links) in the text: handed to another application.
        case handoff(HandoffTextSplit)
        case open(FlayerOpenRequest)
        case refuse(String)
        case ignore
    }

    static func textOpening(for text: String, cloudAvailable: Bool = false) -> TextOpening {
        let split = HandoffRecogniser.split(text: text, cloudAvailable: cloudAvailable)
        if split.tookSomething {
            if split.items.isEmpty, split.rest.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                return .refuse(FL("这不是有效的磁力链接"))
            }
            return .handoff(split)
        }
        return ordinaryTextOpening(for: text)
    }

    /// The original single-address route. Never pass it the text of a hand-off or its embedded tracker addresses.
    private static func ordinaryTextOpening(for text: String) -> TextOpening {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return .ignore }
        switch LinkExtractor.target(of: trimmed) {
        case .address(let url): return .open(.init(source: .url(url)))
        case .refused(let error): return .refuse(error.localizedDescription)
        case .other:
            return LinkExtractor.looksLikeLocation(trimmed) ? .open(.init(source: .text(trimmed))) : .refuse(LiveResolverError.noAddress.localizedDescription)
        }
    }

    /// `handoffOrigin` is `.external` for text that did not come from the user's own typing or paste (a link on a web page): what it
    /// holds is always confirmed first.
    func openText(_ text: String, handoffOrigin: HandoffOrigin = .inApp) {
        let opening = Self.textOpening(for: text, cloudAvailable: cloudModeMatters(for: text) && handoff.cloudAvailable)
        applyTextOpening(opening, origin: handoffOrigin)
    }

    /// Split once and submit once; all ordinary entries form a single open so later ones don't cancel the first.
    func applyTextOpening(_ opening: TextOpening, origin: HandoffOrigin) {
        switch opening {
        case .handoff(let split):
            handOff(split.items, invalidMagnets: split.invalidMagnetLines, origin: origin)
            applyTextOpening(Self.openingForRemainingLines(split.rest), origin: origin)
        case .open(let request): open(request, attachingSubtitles: [], handoffOrigin: origin)
        case .refuse(let message): ui.showOSD(message, symbol: "exclamationmark.triangle")
        case .ignore: return
        }
    }

    /// Only used after hand-offs have been removed. Keep single-line behaviour, including path and URL validation.
    /// For multiple remaining entries, use the same per-line URL/path checks as a pasted playlist.
    static func openingForRemainingLines(_ text: String) -> TextOpening {
        let lines = text.split(whereSeparator: \.isNewline)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
        guard let first = lines.first else { return .ignore }
        guard lines.count > 1 else { return ordinaryTextOpening(for: first) }
        let urls = lines.compactMap { line -> URL? in
            guard let url = clipboardURL(inLine: line),
                  url.scheme == "http" || url.scheme == "https" || LinkExtractor.looksLikeLocation(line) else { return nil }
            return url
        }
        return urls.isEmpty ? ordinaryTextOpening(for: first) : .open(.init(source: .files(urls)))
    }

    func presentOpenPanel(folders: Bool = false) {
        let panel = NSOpenPanel()
        panel.canChooseFiles = !folders
        panel.canChooseDirectories = folders
        panel.allowsMultipleSelection = !folders
        panel.message = folders ? FL("选择要播放的文件夹") : FL("选择要播放的媒体文件")
        guard panel.runModal() == .OK else { return }
        openFiles(panel.urls)
    }

    /// The sidebar's 打开…: one panel for files and folders (see `FlayerOpenPlan` for what each choice opens).
    func presentOpenMediaPanel() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = true
        panel.message = FL("选择文件，或选中文件夹后点“打开”播放整个文件夹")
        guard panel.runModal() == .OK else { return }
        openSelection(panel.urls)
    }

    func openSelection(_ urls: [URL]) {
        switch FlayerOpenPlan.make(from: urls) {
        case .nothing: return
        case .files(let files): openFiles(files)
        case .folder(let folder): open(.init(source: .folder(folder)))
        case .queue(let entries):
            // Several folders are listed off the main actor (a folder can sit behind a system privacy prompt).
            Task { @MainActor [weak self] in
                let files = await Task.detached(priority: .userInitiated) {
                    FlayerOpenPlan.flatten(entries) { PlaybackCoordinator.folderMediaFiles(in: $0) }
                }.value
                guard let self else { return }
                if files.isEmpty { ui.showOSD(FL("所选内容里没有可播放的媒体"), symbol: "exclamationmark.triangle"); return }
                open(.init(source: .files(files)))
            }
        }
    }

    /// 文件 › 加载弹幕文件… : Bilibili XML or ASS comments timed to the current media.
    func presentDanmakuFilePanel() {
        guard filmIsHere, let media = model.media?.sourceURL, model.live == nil else {
            ui.showOSD(FL("先打开要配弹幕的视频"), symbol: "text.bubble")
            return
        }
        let panel = NSOpenPanel()
        panel.allowedContentTypes = ["xml", "ass"].compactMap { UTType(filenameExtension: $0) }
        panel.message = FL("选择与当前视频对应的弹幕文件（B 站 XML 或 ASS）")
        guard panel.runModal() == .OK, let url = panel.url else { return }
        Task { await loadDanmakuFile(url, for: media) }
    }

    private var danmakuLoad = 0

    /// Starts a comment request (local file or 弹弹play). `applyDanmaku` accepts the result only
    /// if it is still the newest request and the file it was requested for is still playing.
    func beginDanmakuLoad() -> Int {
        danmakuLoad &+= 1
        return danmakuLoad
    }

    @discardableResult
    func applyDanmaku(_ items: [FlayerDanmakuItem], title: String, for media: URL, load: Int) -> Bool {
        guard load == danmakuLoad, model.media?.sourceURL == media else { return false }
        ui.vodDanmaku = FlayerVODDanmaku(title: title, items: items, mediaURL: media)
        ui.danmakuEnabled = true
        ui.showOSD(FL("已加载 \(items.count) 条弹幕"), symbol: "text.bubble")
        return true
    }

    /// Reads and parses off the main thread (files can be tens of MB) for `media` (default: what is
    /// playing now); returns the comment count, or nil when it failed or no longer applies.
    @discardableResult
    func loadDanmakuFile(_ url: URL, for requested: URL? = nil) async -> Int? {
        let load = beginDanmakuLoad()
        guard let media = requested ?? model.media?.sourceURL else {
            ui.showOSD(FL("先打开要配弹幕的视频"), symbol: "text.bubble")
            return nil
        }
        let parsed = await Task.detached(priority: .userInitiated) { () -> Result<[FlayerDanmakuItem], Error> in
            Result {
                let data = try Data(contentsOf: url)
                return url.pathExtension.lowercased() == "ass"
                    ? try FileDanmakuSource.parseASS(String(decoding: data, as: UTF8.self))
                    : try FileDanmakuSource.parseBilibiliXML(data)
            }
        }.value
        // Another file opened while parsing (these comments belong to the old one),
        // or a later pick finished first: only the newest request applies.
        guard load == danmakuLoad else { return nil }
        guard model.media?.sourceURL == media else {
            ui.showOSD(FL("播放的文件已经变了，没有加载这批弹幕"), symbol: "text.bubble")
            return nil
        }
        switch parsed {
        case .success(let items) where items.isEmpty:
            ui.showOSD(FL("这个文件里没有可显示的弹幕"), symbol: "exclamationmark.triangle")
            return 0
        case .success(let items):
            return applyDanmaku(items, title: url.deletingPathExtension().lastPathComponent, for: media, load: load) ? items.count : nil
        case .failure(let error):
            ui.showOSD(FL("无法读取弹幕文件：\(error.localizedDescription)"), symbol: "exclamationmark.triangle")
            return nil
        }
    }

    /// Supported live-room URL currently on the pasteboard, if any.
    func clipboardLiveURL() -> String? {
        Self.liveAddress(in: NSPasteboard.general.string(forType: .string), detect: liveDetector.detect)
    }

    /// The address in pasteboard text when it is a supported live-room address (a shared sentence included).
    static func liveAddress(in text: String?, detect: (URL) -> FlayerLivePlatformMatch?) -> String? {
        guard let text, text.count < 4096, let url = LinkExtractor.url(in: text), detect(url) != nil else { return nil }
        return url.absoluteString
    }

    /// What the open-URL field is prefilled with: the web address on the pasteboard, if any.
    static func prefillAddress(from text: String?) -> String {
        guard let text, text.count < 4096 else { return "" }
        // A magnet link is offered as itself, which opening hands off; its tracker addresses are never offered as links.
        let split = HandoffRecogniser.split(text: text, cloudAvailable: false, torrentPaths: false)
        if split.tookSomething {
            let hasOrdinary: Bool
            if case .open = openingForRemainingLines(split.rest) { hasOrdinary = true } else { hasOrdinary = false }
            if split.items.count > 1 || hasOrdinary { return text }
            if case .magnet(let magnet)? = split.items.first { return magnet.link }
            return ""
        }
        return LinkExtractor.url(in: text)?.absoluteString ?? ""
    }

    /// ⌘L, the sidebar's 直播, the palette and the search: the page of the home column while nothing plays, the dialog over the film while
    /// media is open. An address in the clipboard that is a live room stands in the field either way.
    func presentLive(prefill: String? = nil) {
        let address = prefill ?? clipboardLiveURL()
        if filmIsHere {
            ui.pendingURLText = address ?? ""
            ui.overlay = .live
        } else {
            // What was typed on the page stays when there is nothing to put in its place.
            if let address, !address.isEmpty { ui.liveAddress = address }
            ui.overlay = .none
            ui.navigation.select(.live)
            ui.liveFieldWantsFocus = true
        }
    }

    func presentURL() {
        ui.pendingURLText = Self.prefillAddress(from: NSPasteboard.general.string(forType: .string))
        ui.overlay = .openURL
    }

    // MARK: - Transport intents

    /// Whether the inspector is drawn at all: only while media is shown and not in mini mode.
    var inspectorCanShow: Bool { FlayerMenuBuilder.inspectorItemEnabled(hasMedia: filmIsHere, isMiniMode: ui.isMiniMode) }

    var hasMedia: Bool {
        switch model.phase {
        case .idle: return false
        default: return model.media != nil || isOpening
        }
    }

    /// A failed open clears model.media, so the home page shows instead of the
    /// player; this is the error the home page must still present.
    var openFailure: FlayerError? {
        // Nor is a film told of that was left while it was opening and has failed on the way: the player is closed on arrival.
        guard !hasMedia, roomCamera?.closesOnArrival != true else { return nil }
        // A media-server item that failed before it reached the player is newer than a failed open.
        if let failure = mediaServer.last?.failure, currentError == failure { return failure }
        if case .failed(let error) = model.phase { return error }
        return currentError
    }

    /// Coordinator generation when `ui.lastError` was reported. Any later open or close,
    /// whichever path started it (queue, Finder, a command), makes that error stale.
    private var errorGeneration: UInt64 = 0

    func report(_ error: FlayerError) {
        ui.lastError = error
        errorGeneration = controller.generation
    }

    /// `ui.lastError` while it still describes the current playback.
    var currentError: FlayerError? { errorGeneration == controller.generation ? ui.lastError : nil }

    private func clearStaleError() {
        if ui.lastError != nil, errorGeneration != controller.generation { ui.lastError = nil }
    }

    /// Retries the request that failed, even though its media was never loaded.
    /// `livePolicy` retries a live room at another quality (降低画质 on the home page).
    @discardableResult
    func retryLastOpen(livePolicy: FlayerLiveQualityPolicy? = nil) -> Task<Void, Never>? {
        if retryMediaServerItem() { return nil }
        // A quality switch that failed together with the way back runs again where the video was.
        if livePolicy == nil, controller.hasLostWebQualitySwitch {
            runWebQualitySwitch { try await $0.retryLostWebQualitySwitch() }
            return nil
        }
        var request: FlayerOpenRequest
        if let last = controller.lastOpenRequest { request = last }
        else if let url = model.media?.sourceURL { request = .init(source: .url(url)) }
        else { return nil }
        if let livePolicy { request.livePolicy = livePolicy }
        return open(request)
    }

    /// 重试 on an error card. The card stays while the reopen runs (its 重试 reads 正在重试… and is disabled); a success clears it and
    /// a new failure replaces it. A second press while that retry runs does nothing. Returns the task that ends with the retry (tests).
    @discardableResult
    func retryFromErrorCard(_ error: FlayerError) -> Task<Void, Never>? {
        guard ui.retryingError == nil, let task = retryLastOpen() else { return nil }
        ui.retryingError = error
        return Task { @MainActor [weak self] in
            await task.value
            if let self, self.ui.retryingError == error { self.ui.retryingError = nil }
        }
    }

    /// Snapshots name the drive of the failed request here (their registry has no drives); nil in the app.
    var snapshotFailedOpenDriveName: String?
    /// Snapshots only: the 影视 page as the render fixture fixes it, in place of `vod`.
    var snapshotVodPage: VodPageFixture?
    /// Snapshots only: the 影视 detail layer as the render fixture fixes it, in place of the store.
    var snapshotVodDetail: VodDetailFixture?
    /// Snapshots only: the transport bar's line menu as the render fixture fixes it, in place of the store.
    var snapshotVodLineMenu: VodLineMenuModel?

    /// The display name of the drive that served the request that failed to open (for example "PikPak WebDAV"); nil when that
    /// request was not a drive file.
    var failedOpenDriveName: String? {
        if let snapshotFailedOpenDriveName { return snapshotFailedOpenDriveName }
        let url: URL
        switch controller.lastOpenRequest?.source {
        case .url(let value)?: url = value
        case .files(let urls)? where urls.count == 1: url = urls[0]
        default: return nil
        }
        return RemoteDriveRegistry.live.owner(of: url)?.displayName
    }

    /// Picks a quality of the open web video (nil: automatic). The coordinator reports the new
    /// quality in the OSD; a failure (it has fallen back to the previous stream) is shown here.
    func selectWebQuality(_ entryID: String?) {
        runWebQualitySwitch { [weak self] controller in try await self?.choosing { try await controller.selectWebQuality(entryID) } }
    }

    func selectLiveVariant(_ id: String) { switchLive { try await $0.selectLiveVariant(id) } }
    func selectLiveLine(_ id: String) { switchLive { try await $0.selectLiveLine(id) } }

    private func switchLive(_ body: @escaping @MainActor (PlaybackCoordinator) async throws -> Void) {
        Task { do { try await choosing { try await body(controller) } } catch { ui.showOSD(error.localizedDescription, symbol: "exclamationmark.triangle") } }
    }

    /// Tells of a choice once the player has taken it, which is when it first waits for something. One that it turns down, or that plays already, comes back
    /// at once and has changed nothing.
    private func choosing(_ body: @MainActor () async throws -> Void) async throws {
        let taken = Task { if !Task.isCancelled { noteStreamChoice() } }
        defer { taken.cancel() }
        try await body()
    }

    /// A stream that still loads makes way for the one chosen now, and the player looks the same as before.
    func noteStreamChoice() {
        ui.bufferMemory.noteChoice(waiting: .of(self), of: bufferStatus, item: controller.generation, now: ui.bufferMemory.clock())
    }

    private func runWebQualitySwitch(_ body: @escaping @MainActor (PlaybackCoordinator) async throws -> Void) {
        Task { @MainActor [weak self] in
            guard let self else { return }
            do { try await body(self.controller) }
            catch is CancellationError {}
            catch let error as FlayerError where error.category == .cancelled {}
            catch { self.ui.showOSD((error as? FlayerError)?.message ?? error.localizedDescription, symbol: "exclamationmark.triangle") }
        }
    }

    var isOpening: Bool {
        if case .opening = model.phase { return true }
        if case .loading = model.phase { return true }
        return false
    }

    /// What the play / pause control shows and Space does: playing, buffering, or an open that will start on its own.
    var isPlaying: Bool { controller.wantsPauseControl }

    /// Playback that is really running: playing or a short buffering stall. Not an open, a load or a quality switch that
    /// has not started yet. Chrome auto-hide, the subtitle lift, the danmaku clock, the window level and the quit
    /// confirmation follow this, so a source that never started keeps its controls and does not ask "quit while playing?".
    var isPlaybackRunning: Bool { controller.isPlaybackRunning }

    func togglePlay() {
        // While the player waits for 先缓存一段再播, Space is 现在就播 (the wait only exists for an open item).
        if bufferStatus.isBufferingAhead { playNowFromBufferAhead(); return }
        guard model.media != nil || controller.hasOpenInFlight else { return }
        controller.togglePlayPause()
    }

    /// An arrow key or a button seeks. A refusal is shown as an OSD with its reason (once a second per reason, so a key
    /// held with repeat does not flood), never dropped silently.
    func seekRelative(_ seconds: Double) {
        if let reason = controller.seekRelative(seconds) {
            showSeekRefusal(reason)
            return
        }
        ui.showOSD(seconds > 0 ? FL("快进 \(Int(seconds)) 秒") : FL("快退 \(Int(-seconds)) 秒"),
                   symbol: seconds > 0 ? "goforward" : "gobackward")
    }

    private var lastSeekRefusalFeedback: (reason: FlayerSeekRefusal, time: TimeInterval)?

    func showSeekRefusal(_ reason: FlayerSeekRefusal) {
        let now = controller.playbackClock()
        if let last = lastSeekRefusalFeedback, last.reason == reason, now - last.time < 1 { return }
        lastSeekRefusalFeedback = (reason, now)
        ui.showOSD(reason.message, symbol: "exclamationmark.triangle")
    }

    /// The coordinator generation (one per opened or closed file) the 内置单键快捷键已停用 notice was last shown for.
    private var builtInKeysNoticeGeneration: UInt64?

    /// A built-in playback key (Space, an arrow, F, M) was pressed with 停用 Flayer 内置单键快捷键 on and nothing bound to it. While media
    /// is loaded the press explains itself once per opened file, whatever 显示操作提示（OSD） says: a switch that makes the player's
    /// keys do nothing must never be silent. True when the notice was shown.
    @discardableResult
    func noteBuiltInKeyIgnored(keyCode: UInt16, generation: UInt64? = nil) -> Bool {
        let generation = generation ?? controller.generation
        guard FlayerBuiltInKeyNotice.keyCodes.contains(keyCode), model.media != nil,
              builtInKeysNoticeGeneration != generation else { return false }
        builtInKeysNoticeGeneration = generation
        ui.showOSD(FL("内置单键快捷键已停用（设置 › 键盘与鼠标）"), symbol: "keyboard", ignoringSetting: true)
        return true
    }

    /// Whether a catalog command is the play/pause toggle (the classic layout binds Space to it).
    func isPlayPauseToggle(_ command: FlayerCommandID) -> Bool {
        controller.commandRuntime?.catalog.record(for: command)?.action?.name == "togglePlay"
    }

    /// The relative step in seconds a catalog command seeks by; nil for any other command.
    func relativeSeekStep(of command: FlayerCommandID) -> Double? {
        guard let action = controller.commandRuntime?.catalog.record(for: command)?.action, action.name == "seekRelative" else { return nil }
        return action.number
    }

    /// Starts a held arrow's temporary 2x play or rewind. A refusal says why in an OSD; success shows the persistent pill.
    /// `explainNotPlaying: false` keeps the "not playing" refusal silent, for a caller that steps instead.
    @discardableResult
    func beginHoldPlayback(_ direction: FlayerHoldDirection, explainNotPlaying: Bool = true) -> FlayerHoldOutcome {
        let outcome = controller.beginHoldPlayback(direction)
        switch outcome {
        case .started(let rate):
            let indicator = FlayerHoldIndicator(direction: direction, rate: rate)
            ui.holdIndicator = indicator
            NSAccessibility.post(element: NSApp as Any, notification: .announcementRequested,
                                 userInfo: [.announcement: indicator.accessibilityLabel, .priority: NSAccessibilityPriorityLevel.high.rawValue])
        case .refused(let reason):
            if reason == .notPlaying, !explainNotPlaying { break }
            ui.showOSD(reason.message, symbol: "exclamationmark.triangle")
        }
        return outcome
    }

    func endHoldPlayback() {
        controller.endHoldPlayback()
        ui.holdIndicator = nil
    }

    func changeVolume(by delta: Double) {
        if controller.commandRuntime?.mediaService?.preferences.controlsSystemVolume == true, let volume = FlayerSystemVolume.volume {
            let next = min(max(volume + Float(delta), 0), 1)
            FlayerSystemVolume.setVolume(next)
            ui.showOSD(FL("系统音量 \(Int((next * 100).rounded()))%"), symbol: FlayerVolumeGlyph.symbol(volume: Double(next), isMuted: false), level: Double(next),
                       symbolValue: FlayerVolumeGlyph.variableValue(volume: Double(next), isMuted: false))
            return
        }
        let next = min(max(model.volume + delta, 0), 2)
        controller.setVolume(next)
        if model.isMuted { controller.setMuted(false) }
    }

    func toggleMute() { controller.setMuted(!model.isMuted) }

    func setRate(_ rate: Double) {
        controller.setRate(rate)
        ui.showOSD(FL("播放速度 \(FlayerFormat.rate(rate))"), symbol: "speedometer")
    }

    func stepRate(_ delta: Double) {
        setRate(min(max((model.rate + delta) * 100, 25).rounded() / 100, 4))
    }

    func toggleABLoop() {
        let loop = model.abLoop
        if loop.start == nil {
            perform(ABLoopCommands.markA)
            ui.showOSD(FL("A 点 \(FlayerFormat.time(model.position))"), symbol: "repeat")
        } else if loop.end == nil {
            perform(ABLoopCommands.markB)
            ui.showOSD(FL("A-B 循环已开启"), symbol: "repeat")
        } else {
            perform(ABLoopCommands.clear)
            ui.showOSD(FL("A-B 循环已关闭"), symbol: "repeat")
        }
    }

    func snapshot() {
        Task { [weak self] in
            guard let self else { return }
            do {
                let system = self.controller.commandRuntime?.systemService
                let options = FlayerSnapshotOptions(includeSubtitles: system?.preferences.imageIncludeSubtitles ?? true,
                                                    copyToPasteboard: FlayerPreferencesStore.shared.value.snapshotCopyToPasteboard)
                let url = try await self.controller.snapshot(options)
                self.ui.showOSD(FL("截图已保存：\(url.lastPathComponent)"), symbol: "camera")
            } catch {
                self.ui.showOSD(FL("截图失败：\(error.localizedDescription)"), symbol: "exclamationmark.triangle")
            }
        }
    }

    func togglePictureInPicture() {
        let generation = controller.generation
        Task { [weak self] in
            guard let self, self.controller.generation == generation, !Task.isCancelled else { return }
            if self.controller.isPictureInPictureActive {
                self.controller.stopPictureInPicture()
            } else {
                do { try await self.controller.startPictureInPicture() }
                catch {
                    guard self.controller.generation == generation, !Task.isCancelled else { return }
                    // A rejected start on the current item is not a stale request.
                    let cancelled = error is CancellationError || (error as? FlayerError)?.category == .cancelled
                    let reason = cancelled ? FL("当前设备或媒体不支持画中画") : error.localizedDescription
                    self.ui.showOSD(FL("画中画不可用：\(reason)"), symbol: "pip")
                }
            }
        }
    }

    func loadExternal(kind: FlayerTrackKind) {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.allowsMultipleSelection = false
        panel.message = kind == .audio ? FL("选择外部音轨") : FL("选择字幕文件")
        guard panel.runModal() == .OK, let url = panel.url else { return }
        loadExternal(url, kind: kind)
    }
    /// Adds `url` as an external track of the playing media; a failure is shown on screen. Another
    /// open or a close that comes first (the add can wait for a quality switch) is no failure.
    @discardableResult
    func loadExternal(_ url: URL, kind: FlayerTrackKind) -> Task<Void, Never> {
        Task { [weak self] in
            do { try await self?.controller.addExternalTrack(url, kind: kind) }
            catch is CancellationError {}
            catch let error as FlayerError where error.category == .cancelled {}
            catch { self?.ui.showOSD(FL("加载失败：\(error.localizedDescription)"), symbol: "exclamationmark.triangle") }
        }
    }

    func commitVideo() { controller.setVideoAdjustments(ui.video) }
    func commitAudio() { controller.setAudioSettings(ui.audio) }

    // MARK: - Commands

    var commandEntries: [FlayerCommandEntry] { controller.commandRuntime?.catalog.entries ?? [] }
    var commandActionKey: (FlayerCommandEntry) -> String? {
        let catalog = controller.commandRuntime?.catalog
        return { catalog?.actionKey(for: $0.id) }
    }

    func perform(_ id: FlayerCommandID) {
        // A key binding, the menu, the palette and the status item reach the toggle here: while the wait runs it is 现在就播 too. The
        // coordinator's own toggle would see the phase "buffering" as playing and pause, which leaves the wait running.
        if ui.roomMove == .leaving {
            if isForTheFilm(id) { return }
            // 打开链接… of the session itself: an answer to the runtime's own prompt counts only while the player has the same film.
            if let action = controller.commandRuntime?.catalog.record(for: id)?.action, action.name == "requestUI", let name = action.parameter,
               handleFrontendAction(name) { return }
        }
        if bufferStatus.isBufferingAhead, isPlayPauseToggle(id) { playNowFromBufferAhead(); return }
        controller.perform(id)
    }

    /// Whether a command has to wait while a film is being left: it does something to the film itself, asks for something that counts only
    /// while the player has the same film (`input`), or has the player open a file without the camera, which would close that on arrival.
    /// The others are for the pages, the window, the list or the settings; a recording can still be ended. A command that the catalog does
    /// not know is one of the coordinator's own, and those are all for the film.
    func isForTheFilm(_ id: FlayerCommandID) -> Bool {
        guard let action = controller.commandRuntime?.catalog.record(for: id)?.action else { return true }
        switch action.name {
        case "input", "system.favoriteFolder", "system.abSubtitle", "playlistNext", "playlistPrevious", "playlistReopen", "playlistPlaySelected",
             "system.openDevice": return true
        case "system.playlist": return action.parameter == "playAlbum"
        case "requestUI": return action.parameter?.hasPrefix("load") ?? false
        case "captureFormat", "skipToggle", "engineAutomatic", "advancedDeinterlace": return false
        default: return !action.name.contains(".") && !["request", "playlist", "record"].contains { action.name.hasPrefix($0) }
        }
    }

    private func installCommandRuntime() {
        guard let runtime = controller.commandRuntime else { return }
        if ProcessInfo.processInfo.environment["FLAYER_UI_STATE_FILE"] != nil {
            runtime.didAcceptCommand = { FlayerUITestSupport.recordCommand($0) }
        }
        runtime.interactionHandler = { [weak self] interaction in
            guard let self else { return false }
            switch interaction {
            case .settings(let pane):
                self.onShowSettings?(pane)
                return true
            case .frontend(let name):
                return self.handleFrontendAction(name)
            case .command(let id):
                return self.handleCatalogPresentation(id)
            }
        }
        runtime.inputHandler = { [weak self] request in
            guard let self else { return nil }
            // A sheet on the desktop-level window would sit below every other window.
            return try await FlayerInputPrompts.value(for: request, window: self.ui.isDesktopMode ? nil : self.window, session: self)
        }
        runtime.handoffHandler = { [weak self] items in self?.handoff.submit(items, origin: .inApp) }
        runtime.handoffCloudAvailable = { [weak self] text in
            guard let self else { return false }
            return self.cloudModeMatters(for: text) && self.handoff.cloudAvailable
        }
        runtime.selectionProvider = { [weak self] in self?.ui.playlistSelection ?? [] }
        runtime.selectedAlbumProvider = { [weak self] in self?.selectedAlbumID }
    }

    private func handleFrontendAction(_ name: String) -> Bool {
        guard let action = FlayerFrontendRequestAction(rawValue: name) else { return false }
        switch action {
        case .openFile: presentOpenPanel()
        case .openFolder: presentOpenPanel(folders: true)
        case .openURL: presentURL()
        case .openLive: presentLive()
        case .fullscreen, .fullscreenStretch: onToggleFullscreen?()
        // The inspector is drawn only while media is shown outside mini mode: elsewhere these would flip a state nobody can see.
        case .playInfo: guard inspectorCanShow else { break }; ui.inspectorTab = .info; ui.inspectorVisible = true
        case .inspector: guard inspectorCanShow else { break }; ui.toggleInspector()
        case .playlist: guard inspectorCanShow else { break }; ui.toggleInspector(.playlist)
        case .translate: ui.overlay = .translate
        case .onlineSubtitles: guard inspectorCanShow else { break }; ui.toggleInspector(.subtitles)
        case .loadSubtitle: loadExternal(kind: .subtitle)
        case .loadAudio: loadExternal(kind: .audio)
        case .about: FlayerAboutPanel.show()
        case .quit: NSApp.terminate(nil)
        }
        return true
    }

    // MARK: - Events → OSD

    private func consumeEvents() {
        let events = controller.events
        eventTask = Task { [weak self] in
            for await event in events {
                guard let self else { return }
                self.present(event)
            }
        }
    }

    private func present(_ event: FlayerEvent) {
        switch event {
        case .message(let text, let symbol):
            ui.showOSD(text, symbol: symbol)
        case .volumeChanged(let volume, let muted):
            ui.showOSD(muted ? FL("静音") : FL("音量 \(Int((volume * 100).rounded()))%"),
                       symbol: FlayerVolumeGlyph.symbol(volume: volume, isMuted: muted),
                       level: muted ? 0 : min(volume / 2, 1),
                       symbolValue: FlayerVolumeGlyph.variableValue(volume: volume, isMuted: muted))
        case .rateChanged(let rate):
            ui.showOSD(FL("播放速度 \(FlayerFormat.rate(rate))"), symbol: "speedometer")
        case .seeked:
            vodStallWatcher?.afterSeek(session: self)
            ui.danmakuEpoch &+= 1
            bufferStatus.noteSeek()
        case .trackChanged(let kind, let title):
            let label = kind == .audio ? FL("音轨") : kind == .subtitle ? FL("字幕") : FL("视频")
            ui.showOSD(FL("\(label)：\(title)"), symbol: kind == .subtitle ? "captions.bubble" : "waveform")
        case .delayChanged(let kind, let seconds):
            let delay = FlayerL10n.decimal("%+.2f", seconds)
            ui.showOSD(kind == .audio ? FL("音频延迟 \(delay) 秒") : FL("字幕延迟 \(delay) 秒"), symbol: "timer")
        case .snapshotSaved(let url):
            ui.showOSD(FL("截图已保存：\(url.lastPathComponent)"), symbol: "camera")
        case .liveReconnecting(let attempt):
            ui.showOSD(FL("正在重新连接直播（第 \(attempt) 次）"), symbol: "arrow.clockwise")
        case .liveVariantChanged(let label):
            ui.showOSD(FL("已切换到 \(label)"), symbol: "dot.radiowaves.left.and.right")
        case .translationFinished:
            ui.showOSD(FL("字幕翻译完成，已加载"), symbol: "character.bubble")
        case .error(let error):
            ui.showOSD(error.message, symbol: "exclamationmark.triangle")
        }
    }
}

enum FlayerFormat {
    /// "2 小时 13 分" / "45 分钟" for how long a live room has been on air. In every language but Simplified Chinese the spaces inside the
    /// duration are no-break spaces, so a line never ends between a number and its unit or between the parts ("3 h" / "9 min", E5).
    /// The text is only displayed; nothing compares or parses it.
    static func liveElapsed(_ seconds: Double) -> String {
        guard seconds.isFinite, seconds > 0 else { return unbroken(FL("不到 1 分钟")) }
        let minutes = Int(seconds / 60)
        if minutes < 1 { return unbroken(FL("不到 1 分钟")) }
        return unbroken(minutes >= 60 ? FL("\(minutes / 60) 小时 \(minutes % 60) 分") : FL("\(minutes) 分钟"))
    }

    /// A formatted duration that never breaks inside itself: ordinary spaces become no-break spaces. Simplified Chinese keeps its text.
    static func unbroken(_ duration: String) -> String {
        FlayerL10n.current == .zhHans ? duration : duration.replacingOccurrences(of: " ", with: "\u{00A0}")
    }

    static func time(_ seconds: Double) -> String {
        guard seconds.isFinite, seconds >= 0 else { return "--:--" }
        let total = Int(seconds.rounded(.down))
        let h = total / 3600, m = (total % 3600) / 60, s = total % 60
        return h > 0 ? String(format: "%d:%02d:%02d", h, m, s) : String(format: "%02d:%02d", m, s)
    }

    static func rate(_ rate: Double) -> String {
        let text = FlayerL10n.decimal("%.2f", rate)
            .replacingOccurrences(of: #"[.,٫]?0+$"#, with: "", options: .regularExpression)
        return text + "×"
    }

    static func bitrate(_ bps: Double?) -> String? {
        guard let bps, bps > 0 else { return nil }
        return bps >= 1_000_000 ? FlayerL10n.decimal("%.1f Mbps", bps / 1_000_000) : FlayerL10n.decimal("%.0f kbps", bps / 1000)
    }
}
