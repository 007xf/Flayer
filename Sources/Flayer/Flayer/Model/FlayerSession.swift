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
    /// User-defined shortcut lookup (settings › 键盘与鼠标); consulted before defaults.
    var customBinding: ((NSEvent) -> FlayerCommandID?)?
    private var eventTask: Task<Void, Never>?
    private var openTask: Task<Void, Never>?
    private let clearClassicRecentURLs: @MainActor () -> Void

    var model: FlayerPlayerModel { controller.model }
    /// Album chosen in the quick-search navigator (feeds album rename/delete commands).
    var selectedAlbumID: Int64?
    /// Jellyfin/Emby stream being played or opened (FlayerMediaServerPlayback.swift).
    var mediaServer = FlayerMediaServerState()
    /// The home screen's data and actions (prepared model, posters, per-title actions); created on first use.
    lazy var home = FlayerHomeService(library: controller.library, online: FlayerHomeService.defaultOnlineService(),
                                      opener: { [weak self] request in self?.open(request) },
                                      queueWidener: { [weak self] title, detail, playingURL, queue in
                                          self?.widenTileQueue(title: title, detail: detail, playingURL: playingURL, queue: queue)
                                      },
                                      thumbnailCacheClearer: { FlayerThumbnailCache.shared.clear() },
                                      transcriptCache: .shared,
                                      translationCacheDirectory: { [weak controller] in controller?.translationService.configuration.cacheDirectory },
                                      classicRecentURLsClearer: clearClassicRecentURLs,
                                      playlistAutosaveClearer: controller.playlist.clearAutosave,
                                      artworkPlaybackCaptureInvalidator: { [weak controller] in controller?.invalidateArtworkPlaybackCapture() },
                                      remoteCacheClearer: { [weak controller] in controller?.clearRemoteCache() })

    private var driveBrowserStorage: NASBrowserState?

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
        ui.navigation.widenOrigin(key: title.key, urls: TitleDetailQueueBuilder.originURLs(for: detail))
        return true
    }

    func disarmDriveDoubleClick() { driveBrowserStorage?.disarmDoubleClick() }

    /// The drive browser's state. It lives here, not in its view, so that it survives playback (the page host is torn down while media
    /// plays and the panel host is rebuilt each time it opens). Render fixtures replace it.
    var driveBrowser: NASBrowserState {
        get {
            if let existing = driveBrowserStorage { return existing }
            let state = NASBrowserState(environment: .live(session: self),
                                        services: .live(library: controller.library, online: home.online,
                                                        remoteCache: controller.remoteCache ?? (ArtworkOnlineEnvironment.isIsolated ? nil : .shared)))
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
        switch DriveBrowserHost.forEntryPoint(hasMedia: hasMedia) {
        case .overlay: ui.overlay = .nasBrowser
        case .page:
            ui.overlay = .none
            ui.navigation.select(.drives)
        }
    }

    init(controller: PlaybackCoordinator, ui: FlayerUIState? = nil,
         clearClassicRecentURLs: @escaping @MainActor () -> Void = {}) {
        self.controller = controller
        let ui = ui ?? FlayerUIState()
        self.ui = ui
        self.clearClassicRecentURLs = clearClassicRecentURLs
        ui.video = controller.currentVideoAdjustments
        ui.audio = controller.currentAudioSettings
        // Auto-hide follows playback that is really running (playing, or a short buffering stall), not the pause control:
        // while a source opens or loads the controls stay visible.
        ui.isPlaying = { [weak controller] in controller?.isPlaybackRunning ?? false }
        ui.onDisarmDoubleClick = { [weak self] in self?.disarmDriveDoubleClick() }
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
        }
        installCommandRuntime()
        consumeEvents()
        observeMedia()
        observeHold()
    }

    deinit {
        eventTask?.cancel(); openTask?.cancel(); mediaTask?.cancel(); holdTask?.cancel(); mediaServer.pending?.cancel()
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
    weak var attachedPreferences: FlayerPreferencesStore?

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
                self.ui.navigation.mediaChanged(url: model.media?.sourceURL, hasMedia: self.hasMedia)
                if self.hasMedia { self.disarmDriveDoubleClick() }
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

    /// Subtitle files among the opened files are attached to the video instead of being
    /// opened as media; on their own they attach to the video that is playing or opening.
    /// `extra` (/sub=) always attaches.
    /// With `selectingSubtitles` false the attached subtitles load unselected (tagged with
    /// `subtitleLanguages`) and the subtitle language preference chooses among them.
    @discardableResult
    func open(_ request: FlayerOpenRequest, attachingSubtitles extra: [URL], selectingSubtitles: Bool = true,
              subtitleLanguages: [URL: String] = [:]) -> Task<Void, Never> {
        var routed = request, subtitles = extra
        if case .files(let urls) = request.source, !request.appendToPlaylist {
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
        let request = applyingPreferences(to: routed)
        let resumed = original.startTime == nil ? request.startTime : nil
        let task = Task { [weak self] in
            guard let self else { return }
            defer { self.syncDrivePicturePolicy() }
            let generation = self.controller.generation &+ (request.appendToPlaylist ? 0 : 1)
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
                if error.category != .cancelled, !Task.isCancelled, self.controller.generation == generation { self.report(error) }
            } catch {
                if !Task.isCancelled, self.controller.generation == generation {
                    self.report(FlayerError(category: .internalError, message: error.localizedDescription))
                }
            }
        }
        openTask = task
        return task
    }

    /// One request of an outside batch (Finder, Dock, a second instance). Throws CancellationError
    /// when the user cancelled, closed or opened something else meanwhile, so the batch stops.
    func openForBatch(_ request: FlayerOpenRequest) async throws {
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
    func openLaunchFiles(_ options: LaunchOptions) -> Bool {
        registerLaunchOverrides(options)
        let playlists = options.playlistFiles.filter(PlaylistCodec.isPlaylistFile)
        let files = options.files.map(\.url) + options.playlistFiles.filter { !PlaylistCodec.isPlaylistFile($0) }
        if options.add || options.insert {
            appendFromLaunch(files, named: playlists)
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
                           attachingSubtitles: options.subtitleURLs)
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
    func applyLaunchActions(_ options: LaunchOptions, openedMedia: Bool, reopeningLast: Bool = false) {
        var opened = openedMedia
        if options.fromClipboard {
            let append = opened || options.add || options.insert
            if openClipboardAtLaunch(append: append), !append { opened = true }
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
        if options.dvd || options.cdDrive != nil || options.analogTVChannel != nil || options.digitalTVChannel != nil {
            ui.showOSD(FL("macOS 上没有 DVD、CD 或电视设备可用，已忽略对应的启动参数"), symbol: "exclamationmark.triangle")
        } else if options.configName != nil {
            ui.showOSD(FL("Flayer 没有配置预设，已按当前设置启动"), symbol: "slider.horizontal.3")
        }
    }

    /// /clipboard: links or absolute paths on the pasteboard, one per line. Returns whether any were found.
    private func openClipboardAtLaunch(append: Bool) -> Bool {
        let urls = Self.clipboardURLs(from: NSPasteboard.general.string(forType: .string) ?? "")
        guard !urls.isEmpty else {
            ui.showOSD(FL("剪贴板中没有可播放的地址"), symbol: "doc.on.clipboard")
            return false
        }
        if append { appendFromLaunch(urls, named: []) }
        else if urls.count == 1 { open(.init(source: .url(urls[0]))) }
        else { open(.init(source: .files(urls))) }
        return true
    }

    /// The links and paths in clipboard text, one entry per line; a line that carries a web address (a shared sentence
    /// with its title and codes) gives the cleaned address (`LinkExtractor`).
    static func clipboardURLs(from text: String) -> [URL] {
        text.split(whereSeparator: \.isNewline).prefix(256).compactMap { line -> URL? in
            let text = line.trimmingCharacters(in: .whitespaces)
            switch LinkExtractor.target(of: text) {
            case .address(let url): return url
            case .refused: return nil
            case .other:
                if text.hasPrefix("/") || text.hasPrefix("~") { return URL(fileURLWithPath: (text as NSString).expandingTildeInPath) }
                return URL(string: text).flatMap { $0.scheme == nil ? nil : $0 }
            }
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
    private func appendFromLaunch(_ files: [URL], named playlists: [URL]) {
        guard !files.isEmpty else {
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
    private func applyingPreferences(to request: FlayerOpenRequest) -> FlayerOpenRequest {
        let prefs = FlayerPreferencesStore.shared.value
        var request = request
        if request.livePolicy == .best { request.livePolicy = prefs.liveQualityPolicy }
        if !prefs.autoplay { request.autoplay = false }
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
            guard let media = self.model.media, !media.isStillImage else {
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
        case open(FlayerOpenRequest)
        case refuse(String)
        case ignore
    }

    static func textOpening(for text: String) -> TextOpening {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return .ignore }
        switch LinkExtractor.target(of: trimmed) {
        case .address(let url): return .open(.init(source: .url(url)))
        case .refused(let error): return .refuse(error.localizedDescription)
        case .other:
            return LinkExtractor.looksLikeLocation(trimmed) ? .open(.init(source: .text(trimmed))) : .refuse(LiveResolverError.noAddress.localizedDescription)
        }
    }

    func openText(_ text: String) {
        switch Self.textOpening(for: text) {
        case .open(let request): open(request)
        case .refuse(let message): ui.showOSD(message, symbol: "exclamationmark.triangle")
        case .ignore: return
        }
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
        guard let media = model.media?.sourceURL, model.live == nil else {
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
        return LinkExtractor.url(in: text)?.absoluteString ?? ""
    }

    func presentLive(prefill: String? = nil) {
        ui.pendingURLText = prefill ?? clipboardLiveURL() ?? ""
        ui.overlay = .live
    }

    func presentURL() {
        ui.pendingURLText = Self.prefillAddress(from: NSPasteboard.general.string(forType: .string))
        ui.overlay = .openURL
    }

    // MARK: - Transport intents

    /// Whether the inspector is drawn at all: only while media is shown and not in mini mode.
    var inspectorCanShow: Bool { FlayerMenuBuilder.inspectorItemEnabled(hasMedia: hasMedia, isMiniMode: ui.isMiniMode) }

    var hasMedia: Bool {
        switch model.phase {
        case .idle: return false
        default: return model.media != nil || isOpening
        }
    }

    /// A failed open clears model.media, so the home page shows instead of the
    /// player; this is the error the home page must still present.
    var openFailure: FlayerError? {
        guard !hasMedia else { return nil }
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
    func selectWebQuality(_ entryID: String?) { runWebQualitySwitch { try await $0.selectWebQuality(entryID) } }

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
            controller.setABLoop(.init(start: model.position, end: nil))
            ui.showOSD(FL("A 点 \(FlayerFormat.time(model.position))"), symbol: "repeat")
        } else if loop.end == nil {
            controller.setABLoop(.init(start: loop.start, end: max(model.position, (loop.start ?? 0) + 0.5)))
            ui.showOSD(FL("A-B 循环已开启"), symbol: "repeat")
        } else {
            controller.setABLoop(.init())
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
        Task { [weak self] in
            guard let self else { return }
            if self.controller.isPictureInPictureActive {
                self.controller.stopPictureInPicture()
            } else {
                do { try await self.controller.startPictureInPicture() }
                catch { self.ui.showOSD(FL("画中画不可用：\(error.localizedDescription)"), symbol: "pip") }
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
        controller.perform(id)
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
            ui.danmakuEpoch &+= 1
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
