import Foundation
import AppKit
import Combine
import AVFoundation

/// Central coordinator wiring settings, playback, playlist, subtitles, effects,
/// capture, library and extensions. Also exposes the UI-facing published state.
@MainActor
public final class AppState: ObservableObject {
    public static let shared = AppState()

    public let settings = SettingsStore.shared
    public let playback = PlaybackEngine()
    public let playlist = PlaylistStore(persistHistory: FlayerPreferencesStore.shared.value.persistHistory)
    public let subtitles = SubtitleController()
    public let library = MediaLibrary()
    public let effects = VideoEffectPipeline()
    public let audio = AudioProcessor()
    public let visualizer = AudioVisualizerAnalyzer()
    public let capture = CaptureService()
    public let extensions = ScriptExtensionHost()
    public let themes = ThemeManager()

    public lazy var hotkeyManager = HotkeyManager(app: self)

    /// False once a PlaybackCoordinator drives `playback`: the coordinator records history and
    /// resume positions itself, under the Flayer history setting.
    public var recordsPlaybackHistory = true

    // MARK: UI state
    @Published public var isFullscreen: Bool = false
    @Published public var isPlaylistVisible: Bool = true
    @Published public var isMiniPlayer: Bool = false
    @Published public var showSettings: Bool = false
    @Published public var osdMessage: String?
    @Published public var currentSubtitleText: String = ""
    @Published public var currentSourceTitle: String = ""
    @Published public var availableVideoTracks: [MediaTrack] = []
    @Published public var availableAudioTracks: [MediaTrack] = []
    /// nil means AVFoundation's automatic audio selection, not silence.
    @Published public private(set) var classicManualAudioTrack: Int?
    @Published public var availableSubtitleTracks: [MediaTrack] = []
    @Published public private(set) var recentURLs: [URL] = []
    @Published public var stillImage: NSImage?

    private var cancellables = Set<AnyCancellable>()
    private var osdTask: Task<Void, Never>?
    private var mediaLoadTask: Task<Void, Never>?
    private let classicExternalAudioJob = ClassicExternalAudioJob()
    private lazy var classicSubtitleJobs = ClassicSubtitleJobs(
        subtitles: subtitles, mediaGeneration: { [playback] in playback.loadGeneration },
        cacheGeneration: { FlayerSubtitleCaches.application.downloadGeneration })
    private var lastPositionSavedAt = Date.distantPast

    private init() {
        playback.configure(network: settings.settings.network)
        playback.configureFFmpeg(enabled: settings.settings.playback.ffmpegFallback,
                                 path: settings.settings.playback.ffmpegPath)
        SubtitleOnlineService.proxy = settings.settings.network.proxy
        recentURLs = Self.loadRecentURLs()
        if settings.settings.general.language != Localization.shared.locale {
            Localization.shared.setLocale(settings.settings.general.language)
        }
        playback.onEnded = { [weak self] in
            Task { @MainActor in self?.advanceAfterEnd() }
        }
        playback.onItemPrepared = { [weak self] item, asset in
            self?.prepareItem(item: item, asset: asset)
        }
        playback.onMetadataLoaded = { [weak self] metadata in
            self?.apply(metadata: metadata)
        }
        playback.onItemReady = { [weak self] source in
            guard let self else { return }
            if self.recordsPlaybackHistory { self.library.noteOpened(source: source) }
            self.autoloadSubtitles(for: source)
        }

        // loadGeneration advances on both load and unload (including direct menu actions).
        playback.$currentSource.dropFirst().sink { [weak self] _ in
            self?.classicSubtitleJobs.cancelIfStale()
            self?.classicManualAudioTrack = nil
            self?.availableAudioTracks = []
            self?.availableSubtitleTracks = []
        }.store(in: &cancellables)

        playback.$transcodeStatus
            .receive(on: RunLoop.main)
            .compactMap { $0 }
            .sink { [weak self] status in self?.osd(status, duration: 2.5) }
            .store(in: &cancellables)

        playback.$currentTime
            .throttle(for: .milliseconds(100), scheduler: RunLoop.main, latest: true)
            .sink { [weak self] time in
                guard let self else { return }
                self.subtitles.update(time: time)
                self.visualizer.update(time: time)
                self.currentSubtitleText = self.subtitles.currentText
                self.schedulePositionSave(time: time)
            }
            .store(in: &cancellables)

        settings.$settings
            .SinkConfig(playback: playback, effects: effects, audio: audio, subtitles: subtitles, themes: themes)
            .store(in: &cancellables)

        playlist.onRequestPlay = { [weak self] source in
            Task { @MainActor in self?.play(source) }
        }
        subtitles.apply(settings: settings.settings.subtitles)
        themes.apply(themeNamed: settings.settings.ui.themeName)

        playlist.onRepeatModeChanged = { [weak self] mode in
            Task { @MainActor in self?.playback.repeatMode = mode }
        }
        playback.repeatMode = playlist.repeatMode
        audio.attach(to: playback.player)
        extensions.bootstrap(app: self)
        InstanceCoordinator.shared.installReceiver(app: self)
        // The legacy key monitor is installed by the classic launch path only (AppDelegate): in the new UI it swallowed whatever the
        // window's router passed through and ran it on an idle player.
        if settings.settings.library.enabled, settings.settings.library.autoScanOnLaunch {
            Task { await library.scanAllFolders() }
        }
        osd("Flayer \(AppInfo.version)")
    }

    // MARK: Opening

    public func open(_ source: MediaSource) {
        playlist.setCurrent(source)
        play(source)
    }

    public func play(_ source: MediaSource) {
        // Invalidate before the asynchronous engine load starts as well.
        classicSubtitleJobs.cancel()
        classicExternalAudioJob.cancel()
        savePlaybackPosition()
        mediaLoadTask?.cancel()
        if source.isImage {
            playStillImage(source)
            return
        }
        stillImage = nil
        subtitles.unload()
        currentSourceTitle = source.displayTitle
        mediaLoadTask = Task {
            await playback.load(source, autoplay: settings.settings.playback.autoPlay && !settings.settings.playback.startPaused)
            guard !Task.isCancelled, playback.currentSource?.id == source.id else { return }
        }
        osd("Opening \(source.displayTitle)")
        extensions.dispatch(event: "OnOpenMedia", args: [source.url.path])
    }

    /// Displays a still image source (jpg/png/bmp/gif/tiff/heic/webp) like classic players do.
    private func playStillImage(_ source: MediaSource) {
        guard let image = NSImage(contentsOf: source.url) else {
            osd("Cannot read image: " + source.url.lastPathComponent)
            return
        }
        playback.unload()
        stillImage = image
        currentSourceTitle = source.displayTitle
        playlist.setCurrent(source)
        library.noteOpened(source: source)
        osd("Image: " + source.url.lastPathComponent)
    }

    // MARK: Favorites, audio recording and playlist storage

    public func toggleCurrentFavorite() {
        guard let url = playback.currentSource?.url ?? playlist.currentItem?.url else {
            osd("Nothing to favorite")
            return
        }
        do {
            let favorite = try library.toggleFavoritePersisted(url: url)
            osd(favorite ? "Added to favorites" : "Removed from favorites")
        } catch { osd("Could not update favorites") }
    }

    public func toggleAudioRecording() {
        if capture.isRecording {
            Task {
                let url = try? await capture.stopRecording()
                osd(url.map { "Audio saved: " + $0.lastPathComponent } ?? "Recording stopped")
            }
            return
        }
        do {
            try capture.startAudioRecording(player: playback.player, settings: settings.settings.capture)
            osd("Audio recording started")
        } catch {
            osd("Audio recording failed: " + error.localizedDescription)
        }
    }

    public func openPlaylistStorageFolder() {
        let url = playlist.storageURL.deletingLastPathComponent()
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        NSWorkspace.shared.open(url)
        osd("Opened playlist folder")
    }

    public func openFiles(_ urls: [URL], addToPlaylist: Bool = false) {
        // The classic window has no hand-off: a magnet link or .torrent file is never played or queued here.
        let allowed = PlaylistHandoffGuard.allowed(urls)
        if allowed.count < urls.count { osd("Magnet links and .torrent files cannot be opened in the classic window") }
        let sources = allowed.map { MediaSource(url: $0) }
        guard !sources.isEmpty else { return }
        playlist.add(contentsOf: sources)
        if !addToPlaylist {
            playlist.playNext(source: sources[0])
            play(sources[0])
        }
    }

    public func openURL(_ text: String) {
        var trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        // The classic window has no hand-off: a magnet link is refused, and its tracker addresses are not links to open.
        guard !HandoffRecogniser.mentionsMagnet(in: trimmed) else {
            osd("Magnet links cannot be opened in the classic window")
            return
        }
        // A shared sentence gives its web address (title, codes and tracking parameters removed).
        switch LinkExtractor.target(of: trimmed) {
        case .address(let url): trimmed = url.absoluteString
        case .refused(let error): osd(error.localizedDescription); return
        case .other: break
        }
        if let url = URL(string: trimmed), url.scheme == "file" {
            openFiles([url])
        } else if let url = URL(string: trimmed), url.scheme != nil {
            var source = MediaSource(string: trimmed) ?? MediaSource(url: url)
            source.userAgent = settings.settings.network.userAgent
            source.referer = settings.settings.network.referer
            recordRecentURL(source.url)
            open(source)
        } else {
            // Treat as local path
            let url = URL(fileURLWithPath: (trimmed as NSString).expandingTildeInPath)
            openFiles([url])
        }
    }

    public func handleLaunchOptions(_ options: LaunchOptions) {
        if let volume = options.volume { playback.volume = max(0, min(1, volume)) }
        if let title = options.title { currentSourceTitle = title }
        if let ua = options.userAgent { playback.userAgentOverride = ua }
        if options.randomize { playlist.randomize() }
        if options.sort { playlist.sortByName() }
        if let seek = options.seekTo { pendingSeek = seek }
        let files = options.files.isEmpty ? options.playlistFiles.map { MediaSource(url: $0) } : options.files
        if !files.isEmpty {
            if options.add {
                playlist.add(contentsOf: files)
            } else if options.insert {
                playlist.insertNext(contentsOf: files)
            } else {
                playlist.load(sources: files)
                if let first = files.first {
                    playlist.setCurrent(first)
                    play(first)
                }
            }
        }
        if !options.subtitleURLs.isEmpty { pendingSubtitles = options.subtitleURLs }
    }

    // MARK: Transport

    public func playPause() {
        playback.togglePlay()
        extensions.dispatch(event: playback.state.isPlaying ? "OnPlay" : "OnPause", args: [])
    }

    public func stop() {
        classicSubtitleJobs.cancel()
        classicExternalAudioJob.cancel()
        savePlaybackPosition()
        if playback.state == .loading { mediaLoadTask?.cancel() }
        playback.stop()
        extensions.dispatch(event: "OnStop", args: [])
    }

    public func playNext() {
        if let source = playlist.next() { play(source) }
    }

    public func playPrevious() {
        if let source = playlist.previous() { play(source) }
    }

    public func seek(to time: Double) {
        playback.seek(to: time)
        osd(PlayerTime.string(from: time))
        extensions.dispatch(event: "OnSeek", args: [String(time)])
    }

    public func seek(by delta: Double) { seek(to: playback.currentTime + delta) }

    // MARK: A-B repeat

    private var abRepeatStart: Double?
    public var abRepeatSummary: String {
        guard let start = abRepeatStart else { return "A-B Repeat: not set" }
        return String(format: "A-B Repeat: %.1fs → %.1fs", start, playback.abRepeat?.end ?? playback.currentTime)
    }

    public func setABRepeatStart() {
        abRepeatStart = playback.currentTime
        osd(String(format: "A marker set at %@", PlayerTime.string(from: playback.currentTime)))
    }

    public func setABRepeatEnd() {
        guard let start = abRepeatStart else { osd("Set the A marker first"); return }
        let end = playback.currentTime
        guard end > start + 0.5 else { osd("B marker must be after the A marker"); return }
        playback.setABRepeat(start: start, end: end)
        osd("A-B repeat active")
    }

    /// Sets the video renderer mode: "metal" (Core Image/Metal effects) or
    /// "avfoundation" (untouched native playback).
    public func setRenderer(_ id: String) {
        settings.settings.video.renderer = id
        applyVideoEffects(to: playback.player.currentItem,
                          hdr: playback.metadata.hdr,
                          stereoHint: playback.metadata.stereoHint)
        osd("Renderer: \(id == "avfoundation" ? "AVFoundation (untouched)" : "Metal effects pipeline")")
    }

    /// Recovered commands: move both A-B points by ±0.1 s.
    public func nudgeABRepeat(by delta: Double) {
        if let start = abRepeatStart {
            abRepeatStart = max(0, start + delta)
        }
        if let ab = playback.abRepeat {
            let start = abRepeatStart ?? ab.start
            let end = max(start + 0.5, ab.end + delta)
            playback.setABRepeat(start: start, end: end)
        }
        osd(String(format: "A-B points %+.1fs", delta))
    }

    public func clearABRepeat() {
        abRepeatStart = nil
        playback.clearABRepeat()
        osd("A-B repeat cleared")
    }

    public func snapshot() {
        Task {
            do {
                let url = try await capture.snapshot(from: playback.player, settings: settings.settings.capture)
                osd("Snapshot saved: \(url.lastPathComponent)")
            } catch {
                osd("Snapshot failed: \(error.localizedDescription)")
            }
        }
    }

    /// Interactive pan/zoom for 360/180 projection (VR mode).
    public func panProjection(deltaYaw: Double = 0, deltaPitch: Double = 0, deltaFOV: Double = 0, silent: Bool = false) {
        var video = settings.settings.video
        video.projectionYaw = max(-180, min(180, video.projectionYaw + deltaYaw))
        video.projectionPitch = max(-89, min(89, video.projectionPitch + deltaPitch))
        video.projectionFOV = max(20, min(160, video.projectionFOV + deltaFOV))
        settings.settings.video = video
        guard !silent else { return }
        if video.sphericalProjection == .off {
            osd("Spherical projection is off")
        } else {
            osd(String(format: "Yaw %.0f° · Pitch %.0f° · FOV %.0f°", video.projectionYaw, video.projectionPitch, video.projectionFOV))
        }
    }

    // MARK: Online subtitles (OpenSubtitles + translators)

    public func searchSubtitlesOnline() {
        guard settings.settings.subtitles.onlineSearchEnabled else {
            osd("Online subtitle search is disabled")
            return
        }
        guard let source = playback.currentSource, source.isLocalFile else {
            osd("Open a local video to search subtitles")
            return
        }
        let userAgent = settings.settings.subtitles.openSubtitlesUserAgent
        let languages = SubtitleOnlineService.classicSearchLanguages(interfaceLanguage: settings.settings.general.language)
        Self.searchSubtitlesOnline(mediaURL: source.url, userAgent: userAgent, languages: languages, jobs: classicSubtitleJobs,
            while: { self.settings.settings.subtitles.onlineSearchEnabled },
            choose: { self.presentSubtitleChooser($0, for: source, informativeText: $1) },
            install: { hit, bytes in
                let destination = self.classicDownloadedSubtitleURL(hit: hit, for: source)
                let result = try self.subtitles.installClassicDownload(bytes, to: destination)
                self.osd(result.status(loaded: "Subtitle loaded: \(hit.fileName)"), duration: 3)
                if result == .loaded { self.autoTranslateSubtitlesIfEnabled() }
            },
            osd: { self.osd($0, duration: $1) })
    }

    /// The window supplies the chooser and OSD sinks; the job still owns generation checks.
    @discardableResult
    static func searchSubtitlesOnline(mediaURL: URL, userAgent: String, languages: [String], jobs: ClassicSubtitleJobs,
                                      while allowed: @escaping @MainActor () -> Bool,
                                      choose: @escaping @MainActor ([OnlineSubtitleHit], String) -> OnlineSubtitleHit?,
                                      install: @escaping @MainActor (OnlineSubtitleHit, Data) throws -> Void,
                                      osd: @escaping @MainActor (String, Double?) -> Void) -> Task<Void, Never> {
        osd("Searching OpenSubtitles…", 2.5)
        var expired = false
        func status(_ message: String, separator: String = " ") -> String {
            guard expired else { return message }
            expired = false
            return OpenSubtitlesRESTError.signInExpired.localizedDescription + separator + message
        }
        return jobs.selectAndDownload(
            while: allowed,
            search: {
                try await SubtitleOnlineService.searchOpenSubtitles(mediaURL: mediaURL, userAgent: userAgent,
                                                                    languages: languages, onExpiry: { expired = true })
            },
            choose: { choose($0, status("Choose a subtitle to download from OpenSubtitles.", separator: "\n\n")) },
            noResults: { osd(status("No subtitles found for this file"), nil) },
            downloading: { hit in osd("Downloading \(hit.language.uppercased()) subtitle…", 2) },
            fetch: { try await SubtitleOnlineService.download($0, userAgent: userAgent) },
            install: install,
            failed: { osd(status("Subtitle search failed: \($0.localizedDescription)"), 4) })
    }

    public func translateCurrentSubtitles() {
        guard !subtitles.cues.isEmpty else {
            osd("No subtitles loaded to translate")
            return
        }
        beginClassicTranslation(automatically: false)
    }

    /// Called by both local-file and downloaded subtitle actions. Schedule the
    /// original document now: a delayed callback must never translate its replacement.
    func autoTranslateSubtitlesIfEnabled() {
        guard settings.settings.subtitles.translateEnabled, !subtitles.cues.isEmpty else { return }
        beginClassicTranslation(automatically: true)
    }

    private func beginClassicTranslation(automatically: Bool) {
        let spec = settings.settings.subtitles
        classicSubtitleJobs.translate(
            after: { if automatically { try await Task.sleep(nanoseconds: 250_000_000) } },
            while: { !automatically || self.settings.settings.subtitles.translateEnabled },
            using: { texts in
                try await SubtitleOnlineService.translate(texts: texts, provider: spec.translationProvider,
                    endpoint: spec.translationEndpoint, model: spec.translationModel, source: spec.aiLanguage,
                    target: spec.translateTargetLanguage)
            },
            started: { self.osd("Translating subtitles to \(spec.translateTargetLanguage)…", duration: 2.5) },
            applied: { self.osd("Subtitle translation applied (demo: review machine translation)", duration: 3) },
            failed: { self.osd("Translation failed: \($0.localizedDescription)", duration: 4) })
    }

    private func classicDownloadedSubtitleURL(hit: OnlineSubtitleHit, for source: MediaSource) -> URL {
        let format = hit.format.isEmpty ? "srt" : hit.format.lowercased()
        let name = "\(source.url.deletingPathExtension().lastPathComponent).\(hit.language).\(format)"
        return FlayerSubtitleCaches.application.classicOnline.appendingPathComponent(name)
    }

    private func presentSubtitleChooser(_ hits: [OnlineSubtitleHit], for source: MediaSource,
                                        informativeText: String) -> OnlineSubtitleHit? {
        let (alert, popup) = Self.subtitleChooser(hits, title: source.displayTitle, informativeText: informativeText)
        guard alert.runModal() == .alertFirstButtonReturn else { return nil }
        let index = popup.indexOfSelectedItem
        guard hits.indices.contains(index), index < popup.numberOfItems else { return nil }
        return hits[index]
    }

    /// Keep the existing prompt, expiry notice, selection and buttons, adding the provider link to the accessory.
    static func subtitleChooser(_ hits: [OnlineSubtitleHit], title: String,
                                informativeText: String) -> (NSAlert, NSPopUpButton) {
        let alert = NSAlert()
        alert.messageText = "Subtitles for \(title)"
        alert.informativeText = informativeText
        let popup = NSPopUpButton(frame: NSRect(x: 0, y: 0, width: 460, height: 25))
        // The convenience addItem(withTitle:) replaces equal titles. Different provider IDs
        // can legitimately look the same; keep menu indices aligned with the returned hits.
        let menu = NSMenu()
        menu.autoenablesItems = false
        for hit in hits.prefix(8) {
            let title = "\(hit.language.uppercased()) · \(hit.fileName) · ★\(String(format: "%.1f", hit.rating)) · \(hit.downloads) dl"
            menu.addItem(NSMenuItem(title: String(title.prefix(110)), action: nil, keyEquivalent: ""))
        }
        popup.menu = menu
        if popup.numberOfItems > 0 { popup.selectItem(at: 0) }
        let text = NSMutableAttributedString(string: OpenSubtitlesAttribution.prefix + " ", attributes: [
            .foregroundColor: NSColor.secondaryLabelColor
        ])
        text.append(NSAttributedString(string: OpenSubtitlesAttribution.site, attributes: [
            .link: OpenSubtitlesAttribution.url, .foregroundColor: NSColor.linkColor,
            .underlineStyle: NSUnderlineStyle.single.rawValue
        ]))
        let credit = NSTextField(labelWithAttributedString: text)
        credit.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
        credit.isSelectable = true
        credit.allowsEditingTextAttributes = true
        let stack = NSStackView(views: [popup, credit])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 6
        popup.widthAnchor.constraint(equalToConstant: 460).isActive = true
        stack.setFrameSize(stack.fittingSize)
        alert.accessoryView = stack
        alert.addButton(withTitle: "Download")
        alert.addButton(withTitle: "Cancel")
        return (alert, popup)
    }

    public func toggleMute() {
        playback.toggleMute()
        osd(playback.muted ? Localization.shared.t("osd.muted") : Localization.shared.t("osd.unmuted"))
    }

    public func changeVolume(by delta: Float) {
        playback.setVolumeDelta(delta)
        osd("\(Int(playback.volume * 100))%")
    }

    public func setSpeed(_ speed: Float) {
        playback.setRate(speed)
        osd(String(format: "%.2fx", speed))
    }

    // MARK: UI actions

    public func toggleFullscreen() {
        guard let window = NSApp.keyWindow ?? NSApp.mainWindow else { return }
        if window.styleMask.contains(.fullScreen) {
            window.toggleFullScreen(nil)
            isFullscreen = false
        } else {
            window.toggleFullScreen(nil)
            isFullscreen = true
        }
    }

    public func togglePlaylist() { isPlaylistVisible.toggle() }
    public func toggleMiniPlayer() { isMiniPlayer.toggle() }
    /// Recovered commands: copy the current video frame to the pasteboard.
    public func copyCurrentFrameToClipboard() {
        Task {
            do {
                let url = try await capture.snapshot(from: playback.player, settings: settings.settings.capture)
                if let image = NSImage(contentsOf: url) {
                    let pasteboard = NSPasteboard.general
                    pasteboard.clearContents()
                    pasteboard.writeObjects([image])
                    osd("Current frame copied to clipboard")
                }
            } catch {
                osd("Copy frame failed: \(error.localizedDescription)")
            }
        }
    }

    /// Recovered command: copy the current subtitle line to the pasteboard.
    public func copyCurrentSubtitleToClipboard() {
        let text = currentSubtitleText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { osd("No subtitle to copy"); return }
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        pasteboard.setString(text, forType: .string)
        osd("Subtitle copied to clipboard")
    }

    /// Recovered commands: copy the current item name / path name / path.
    public func copyCurrentItemNameToClipboard() {
        guard let url = playback.currentSource?.url else { osd("Nothing playing"); return }
        copyToClipboard(url.lastPathComponent, message: "Item name copied")
    }

    public func copyCurrentItemPathNameToClipboard() {
        guard let url = playback.currentSource?.url else { osd("Nothing playing"); return }
        copyToClipboard(url.path, message: "Path name copied")
    }

    public func copyCurrentItemPathToClipboard() {
        guard let url = playback.currentSource?.url else { osd("Nothing playing"); return }
        copyToClipboard(url.absoluteString, message: "Full path copied")
    }

    private func copyToClipboard(_ text: String, message: String) {
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        pasteboard.setString(text, forType: .string)
        osd(message)
    }

    // MARK: Audio sync / track selection

    public func adjustAudioSync(by delta: Double) {
        let current = settings.settings.audio.audioDelayMs
        let target = max(-3000, min(3000, current + Int((delta * 1000).rounded())))
        settings.settings.audio.audioDelayMs = target
        if let item = playback.player.currentItem {
            audio.apply(to: item, settings: settings.settings.audio)
        }
        osd(String(format: "Audio sync %+.1fs", Double(target) / 1000.0))
    }

    public func resetAudioSync() {
        settings.settings.audio.audioDelayMs = 0
        if let item = playback.player.currentItem {
            audio.apply(to: item, settings: settings.settings.audio)
        }
        osd("Audio sync reset")
    }

    /// Selects an embedded audio stream through AVFoundation's audible media group.
    public func selectAudioTrack(_ track: MediaTrack?) {
        guard let item = playback.player.currentItem, Self.applyClassicAudioSelection(track?.id, to: item) else { return }
        classicManualAudioTrack = track?.id
        osd(track.map { "Audio track " + String($0.id + 1) } ?? "Audio track: default")
    }

    static func applyClassicAudioSelection(_ index: Int?, to item: AVPlayerItem) -> Bool {
        guard let group = item.asset.mediaSelectionGroup(forMediaCharacteristic: .audible) else { return false }
        if let index {
            guard group.options.indices.contains(index) else { return false }
            item.select(group.options[index], in: group)
        } else {
            item.selectMediaOptionAutomatically(in: group)
        }
        return true
    }

    public func loadExternalAudio(url: URL) {
        guard playback.currentSource != nil, let original = playback.player.currentItem else {
            osd("Nothing playing"); return
        }
        guard playback.isReadyForPlayback else { osd("Wait for playback to be ready"); return }
        classicExternalAudioJob.load(generation: { self.playback.loadGeneration },
            item: { self.playback.player.currentItem },
            prepare: { try await ClassicExternalAudioJob.composition(video: original.asset, audioURL: url) },
            install: { composition in
                guard let composition else { self.osd("No audio track in file"); return }
                let item = AVPlayerItem(asset: composition)
                guard self.playback.replaceExternalAudioItem(item, replacing: original) else { return }
                self.effects.apply(to: item, settings: self.settings.settings.video,
                                   hdr: self.playback.metadata.hdr, stereoHint: self.playback.metadata.stereoHint)
                self.audio.apply(to: item, settings: self.settings.settings.audio)
                self.osd("External audio loaded: " + url.lastPathComponent)
            }, failed: { self.osd("External audio failed: " + $0.localizedDescription) })
    }

    // MARK: Storage folders and file operations

    public enum StorageKind { case snapshot, recording, audio }

    public func storageFolder(for kind: StorageKind) -> URL {
        let path: String
        switch kind {
        case .snapshot: path = settings.settings.capture.snapshotFolder
        case .recording: path = settings.settings.capture.videoFolder
        case .audio: path = settings.settings.capture.videoFolder
        }
        return URL(fileURLWithPath: (path as NSString).expandingTildeInPath, isDirectory: true)
    }

    public func openStorageFolder(_ kind: StorageKind) {
        let url = storageFolder(for: kind)
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        NSWorkspace.shared.open(url)
        osd("Opened " + url.path)
    }

    public func setStorageFolder(_ kind: StorageKind, url: URL) {
        switch kind {
        case .snapshot: settings.settings.capture.snapshotFolder = url.path
        case .recording, .audio: settings.settings.capture.videoFolder = url.path
        }
        osd("Storage folder: " + url.path)
    }

    /// Recovered: "Send played and related files to Recycle Bin".
    public func trashCurrentFile() {
        guard let url = playback.currentSource?.url, url.isFileURL else {
            osd("No local file to trash")
            return
        }
        var resulting: NSURL?
        do {
            try FileManager.default.trashItem(at: url, resultingItemURL: &resulting)
            playback.unload()
            visualizer.reset()
            osd("Moved to Trash: " + url.lastPathComponent)
        } catch {
            osd("Trash failed: " + error.localizedDescription)
        }
    }

    // MARK: Subtitle file operations

    /// Downloads a subtitle file from a URL into the local subtitle cache and loads it.
    public func loadSubtitleFromURL(_ text: String) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let url = URL(string: trimmed), url.scheme != nil else {
            osd("Invalid subtitle URL")
            return
        }
        osd("Downloading subtitle…", duration: 2)
        let cache = FlayerSubtitleCaches.application
        classicSubtitleJobs.download(fetch: {
            let (data, response) = try await URLSession.shared.data(from: url)
            if let http = response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
                throw SubtitleOnlineError.http(http.statusCode, "")
            }
            return data
        }, install: { data in
            let base = cache.classicOnline
            let ext = url.pathExtension.isEmpty ? "srt" : url.pathExtension.lowercased()
            let file = base.appendingPathComponent("downloaded-" + String(UUID().uuidString.prefix(8)) + "." + ext)
            let result = try self.subtitles.installClassicDownload(data, to: file)
            self.osd(result.status(loaded: "Subtitle loaded from URL"), duration: 2.5)
        }, failed: { self.osd("Subtitle download failed: " + $0.localizedDescription, duration: 4) })
    }

    /// Reloads the current external subtitle file.
    public func reloadSubtitle() {
        guard let url = subtitles.externalURL else { osd("No external subtitle to reload"); return }
        let media = playback.currentSource?.url ?? url
        subtitles.load(url: url, for: AVURLAsset(url: media))
        osd("Subtitle reloaded")
    }

    /// Saves the current subtitle document using the chosen file extension.
    public func saveSubtitles(to url: URL) {
        do {
            try subtitles.save(to: url)
            osd("Subtitles saved: " + url.lastPathComponent)
        } catch {
            osd("Save failed: " + error.localizedDescription, duration: 4)
        }
    }

    // MARK: Recent URLs

    private static let recentURLsKey = "app.flayer.recentURLs"

    private static func loadRecentURLs() -> [URL] {
        let strings = UserDefaults.standard.stringArray(forKey: recentURLsKey) ?? []
        return strings.compactMap(URL.init(string:))
    }

    private func recordRecentURL(_ url: URL) {
        guard FlayerPreferencesStore.shared.value.persistHistory,
              let urls = Self.updatedRecentURLs(adding: url, to: recentURLs) else { return }
        recentURLs = urls
        UserDefaults.standard.set(recentURLs.map(\.absoluteString), forKey: Self.recentURLsKey)
    }

    static func updatedRecentURLs(adding url: URL, to existing: [URL],
                                  drives: any RemoteDriveResolving = RemoteDriveRegistry.live) -> [URL]? {
        guard !url.isFileURL, let saved = MediaPersistence.source(forURL: url, drives: drives) else { return nil }
        var urls = existing.compactMap { MediaPersistence.source(forURL: $0, drives: drives)?.url }
            .filter { $0.absoluteString != saved.url.absoluteString }
        urls.insert(saved.url, at: 0)
        return Array(urls.prefix(10))
    }

    public func openRecentURL(_ url: URL) {
        openURL(url.absoluteString)
    }

    public func clearRecentURLs(announce: Bool = true) {
        recentURLs = []
        UserDefaults.standard.removeObject(forKey: Self.recentURLsKey)
        if announce { osd("Recent URLs cleared") }
    }

    // MARK: Bookmarks

    public func addBookmarkAtCurrentTime() {
        guard let url = playback.currentSource?.url else { osd("Nothing playing"); return }
        let title = "Bookmark " + PlayerTime.string(from: playback.currentTime)
        if library.addBookmark(url: url, time: playback.currentTime, title: title) != nil {
            osd("Bookmark added at " + PlayerTime.string(from: playback.currentTime))
        } else {
            osd("Could not add bookmark")
        }
    }

    public func bookmarksForCurrentMedia() -> [LibraryBookmark] {
        guard let url = playback.currentSource?.url else { return [] }
        return library.bookmarks(for: url)
    }

    public func jumpToBookmark(_ bookmark: LibraryBookmark) {
        seek(to: bookmark.time)
        osd("Jumped to " + bookmark.title)
    }

    public func removeBookmarksForCurrentMedia() {
        guard let url = playback.currentSource?.url else { return }
        for bookmark in library.bookmarks(for: url) {
            library.removeBookmark(id: bookmark.id)
        }
        osd("Bookmarks removed")
    }

    public func showPlayInfo() {
        NotificationCenter.default.post(name: .flayerShowPlayInfo, object: nil)
    }

    public func openSettings() {
        showSettings = true
        CommandWindowRequest.settings.post()
    }
    public func setTheme(_ name: String) {
        settings.settings.ui.themeName = name
        themes.apply(themeNamed: name)
    }

    public func handle(_ command: CommandID) {
        extensions.dispatch(event: "OnCommand", args: [command.rawValue])
        switch command {
        case .playPause: playPause()
        case .stop: stop()
        case .open, .options:
            // One decision point for both window requests (CommandWindowRequest.forCommand), so a command cannot be wired to the
            // other window here without the mapping and its tests changing.
            switch CommandWindowRequest.forCommand(command) {
            case .settings: openSettings()
            case .openMedia: CommandWindowRequest.openMedia.post()
            case nil: break
            }
        case .closeMedia: playback.unload()
        case .seekForward: seek(by: settings.settings.playback.seekStepSeconds)
        case .seekBackward: seek(by: -settings.settings.playback.seekStepSeconds)
        case .volumeUp: changeVolume(by: 0.05)
        case .volumeDown: changeVolume(by: -0.05)
        case .mute: toggleMute()
        case .fullscreen: toggleFullscreen()
        case .playlistWindow: togglePlaylist()
        case .snapshot, .capture: snapshot()
        case .nextFile: playNext()
        case .prevFile: playPrevious()
        case .subtitleDelayPlus:
            subtitles.adjustDelay(by: 0.5)
            settings.settings.subtitles.timeOffsetSeconds = subtitles.delay
            osd("Subtitle +0.5s")
        case .subtitleDelayMinus:
            subtitles.adjustDelay(by: -0.5)
            settings.settings.subtitles.timeOffsetSeconds = subtitles.delay
            osd("Subtitle -0.5s")
        case .shuffle: playlist.shuffleEnabled.toggle()
        case .repeatMode: playlist.cycleRepeatMode()
        default:
            Log.app.info("Unhandled command \(command.rawValue, privacy: .public)")
        }
    }

    // MARK: OSD

    public func osd(_ message: String, duration: Double? = nil) {
        let effective = duration ?? settings.settings.ui.osdDurationSeconds
        osdMessage = message
        osdTask?.cancel()
        osdTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(max(0.3, effective) * 1_000_000_000))
            guard !Task.isCancelled else { return }
            self?.osdMessage = nil
        }
    }

    // MARK: Track selection

    public func selectSubtitleTrack(_ track: MediaTrack?) {
        if let track {
            applyEmbeddedSubtitleSelection(track.id)
            subtitles.selectEmbeddedTrack(index: track.id)
        } else {
            applyEmbeddedSubtitleSelection(nil)
            subtitles.disableEmbeddedTrack()
        }
    }

    /// Shares embedded-subtitle selection with AVFoundation so the system renderer and
    /// the recovery overlay stay in sync.
    private func applyEmbeddedSubtitleSelection(_ index: Int?) {
        guard let item = playback.player.currentItem,
              let group = item.asset.mediaSelectionGroup(forMediaCharacteristic: .legible) else { return }
        if let index, index >= 0, index < group.options.count {
            item.select(group.options[index], in: group)
        } else {
            item.select(nil, in: group)
        }
    }

    // MARK: Private

    private var pendingSeek: Double?
    private var pendingSubtitles: [URL] = []

    /// Recovered renderer selection: "metal" runs the Core Image/Metal effect
    /// pipeline; "avfoundation" plays the source untouched (no composition).
    private func applyVideoEffects(to item: AVPlayerItem?, hdr: HDRMetadata, stereoHint: String) {
        guard let item else { return }
        if settings.settings.video.renderer == "avfoundation" {
            item.videoComposition = nil
            return
        }
        effects.apply(to: item, settings: settings.settings.video, hdr: hdr, stereoHint: stereoHint)
    }

    private func prepareItem(item: AVPlayerItem, asset: AVAsset) {
        subtitles.onEmbeddedTrackSelected = { [weak self] index in
            self?.applyEmbeddedSubtitleSelection(index)
        }
        if let url = (asset as? AVURLAsset)?.url ?? playback.currentSource?.url {
            Task { await visualizer.analyze(url: url) }
        }
        applyVideoEffects(to: item, hdr: playback.metadata.hdr, stereoHint: playback.metadata.stereoHint)
        audio.apply(to: item, settings: settings.settings.audio)
        if let seek = pendingSeek {
            playback.seek(to: seek)
            pendingSeek = nil
        }
        if let subtitleURL = playback.currentSource?.subtitleURL {
            subtitles.load(url: subtitleURL, for: asset)
        }
        if !pendingSubtitles.isEmpty {
            for url in pendingSubtitles { subtitles.load(url: url, for: asset) }
            pendingSubtitles = []
        }
    }

    private func apply(metadata: MediaMetadata) {
        if let source = playback.currentSource {
            playlist.setKnownDuration(metadata.duration, for: source)
            if settings.settings.playback.resumePlayback,
               let position = library.resumePosition(for: source.url), position > 5, position < metadata.duration - 5 {
                playback.seek(to: position)
                osd("Resumed at \(PlayerTime.string(from: position))")
            }
        }
        if metadata.hdr.isHDR {
            Log.media.info("HDR source: transfer=\(metadata.hdr.transferFunction, privacy: .public) primaries=\(metadata.hdr.colorPrimaries, privacy: .public) maxCLL=\(metadata.hdr.maxContentLightLevel)")
        }
        applyVideoEffects(to: playback.player.currentItem, hdr: metadata.hdr, stereoHint: metadata.stereoHint)
        availableVideoTracks = metadata.videoTracks
        availableAudioTracks = metadata.audioTracks
        availableSubtitleTracks = metadata.subtitleTracks
        currentSourceTitle = metadata.title.isEmpty ? playback.mediaTitle : metadata.title
        if settings.settings.subtitles.autoLoad, let source = playback.currentSource {
            autoloadSubtitles(for: source)
        }
    }

    private func autoloadSubtitles(for source: MediaSource) {
        guard settings.settings.subtitles.autoLoad, source.isLocalFile else { return }
        let found = SubtitleLocator.candidates(for: source.url, settings: settings.settings.subtitles)
        if let first = found.first {
            subtitles.load(url: first, for: AVURLAsset(url: source.url))
            autoTranslateSubtitlesIfEnabled()
        }
    }

    private func advanceAfterEnd() {
        if playback.repeatMode == .one {
            playback.seek(to: 0); playback.play(); return
        }
        if let next = playlist.next() {
            play(next)
        } else if settings.settings.playback.loopMode == .all, let first = playlist.items.first {
            playlist.setCurrent(first)
            play(first)
        }
    }

    private func schedulePositionSave(time: Double) {
        guard Date().timeIntervalSince(lastPositionSavedAt) >= 5 else { return }
        savePlaybackPosition()
    }

    public func savePlaybackPosition() {
        guard recordsPlaybackHistory, settings.settings.playback.resumePlayback, let source = playback.currentSource,
              source.isLocalFile, playback.duration > 0, playback.currentTime.isFinite,
              playback.currentTime > 1 else { return }
        library.saveResumePosition(url: source.url, seconds: playback.currentTime)
        lastPositionSavedAt = Date()
    }
}

// MARK: - Settings propagation

private extension Publisher where Output == AppSettings, Failure == Never {
    func SinkConfig(playback: PlaybackEngine, effects: VideoEffectPipeline, audio: AudioProcessor,
                    subtitles: SubtitleController, themes: ThemeManager) -> AnyCancellable {
        self.dropFirst().sink { settings in
            Task { @MainActor in
                playback.configure(network: settings.network)
                playback.configureFFmpeg(enabled: settings.playback.ffmpegFallback,
                                         path: settings.playback.ffmpegPath)
                SubtitleOnlineService.proxy = settings.network.proxy
                playback.volume = settings.audio.muted ? 0 : settings.audio.volume
                playback.muted = settings.audio.muted
                if settings.video.renderer == "avfoundation" {
                    playback.player.currentItem?.videoComposition = nil
                } else {
                    effects.apply(to: playback.player.currentItem, settings: settings.video,
                                  hdr: playback.metadata.hdr, stereoHint: playback.metadata.stereoHint)
                }
                audio.apply(to: playback.player.currentItem, settings: settings.audio)
                subtitles.apply(settings: settings.subtitles)
                themes.apply(themeNamed: settings.ui.themeName)
            }
        }
    }
}

public enum AppInfo {
    public static let version = "0.8.0"
    public static let name = "Flayer"
    public static let build = "13"
    /// The copyright and licence line shown in the About panel and written to the bundle's NSHumanReadableCopyright.
    public static let copyright = "Copyright © 2026 Flayer contributors. Licensed under the GNU General Public License, version 3 or later."
}

public enum PlayerTime {
    public static func string(from seconds: Double) -> String {
        guard seconds.isFinite, seconds >= 0 else { return "00:00" }
        let total = Int(seconds.rounded())
        let h = total / 3600, m = (total % 3600) / 60, s = total % 60
        return h > 0 ? String(format: "%d:%02d:%02d", h, m, s) : String(format: "%02d:%02d", m, s)
    }
}
