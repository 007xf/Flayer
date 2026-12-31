import AppKit

private typealias SampleText = FlayerRenderSampleText

/// Display data only. Keep the work tree, process directory and account home out of pictures.
enum FlayerRenderPath {
    static let home = URL(fileURLWithPath: "/Fixture", isDirectory: true)
    static let media = URL(fileURLWithPath: "/Volumes/Media", isDirectory: true)
    static let video = media.appendingPathComponent("Alpine Trail 4K.mkv", isDirectory: false)

    // Overlays that look up metadata get an invented, non-mounted folder, not a volume on the host.
    static func overlayFile(_ file: URL) -> URL {
        home.appendingPathComponent("Movies", isDirectory: true).appendingPathComponent(file.lastPathComponent, isDirectory: false)
    }
}

/// The state the snapshot command photographs: a session on an isolated library, with a model that is filled in
/// by hand instead of by a player. Nothing here touches the network, the user's library or real preferences.
@MainActor
final class FlayerRenderFixture {
    enum State {
        case home, homeRecents, playing, paused, buffering, opening, ended, live, liveReconnecting, failed, audioOnly
    }

    let work: URL
    let library: MediaLibrary
    let playlist: PlaylistStore
    let coordinator: PlaybackCoordinator
    let session: FlayerSession
    private(set) var recentFiles: [URL] = []
    private var playedAt: [Int64: Double] = [:]
    private(set) var playingFile: URL
    /// The library of the home surfaces (see `FlayerRenderHomeFixture`); made on first use.
    var homeFixtureStorage: FlayerRenderHomeFixture?
    let liveRoomURLs: [URL] = [
        URL(string: "https://live.bilibili.com/21452505")!, URL(string: "https://www.twitch.tv/fixtureroom")!, URL(string: "https://www.huya.com/660000")!,
    ]

    /// Titles that exist as empty files so that the library, the thumbnail cache and the playlist treat them as local media.
    /// (`--sample-text latin` gives the two Chinese file names English ones.)
    static var recentTitles: [(file: String, duration: Double, resume: Double)] { [
        ("Alpine Trail 4K.mkv", 2650, 1122),
        (SampleText.pick("山间徒步 航拍记录.mp4", latin: "Mountain Hike Aerial Footage.mp4"), 1820, 640),  // l10n-ignore
        ("Deep Sea S01E03.mp4", 2710, 2200),
        ("Lecture 12 - Thermodynamics.mp4", 4980, 300),
        (SampleText.pick("深夜食堂 第三集.mkv", latin: "Corner Kitchen Episode 3.mkv"), 1560, 0),  // l10n-ignore
        ("Concert 2024-06-08.mkv", 6420, 5100),
    ] }

    /// The titles of the three live rooms in the library (the first is also the room of the live surfaces).
    static var liveRoomTitles: [String] { [
        "Fixture room · speedrun night", "Fixture room · coding stream",
        SampleText.pick("Fixture room · 深夜电台", latin: "Fixture room · night radio"),  // l10n-ignore
    ] }

    init(work: URL) throws {
        self.work = work
        let folder = work.appendingPathComponent("fixture", isDirectory: true)
        let media = folder.appendingPathComponent("media", isDirectory: true)
        try FileManager.default.createDirectory(at: media, withIntermediateDirectories: true)
        let defaults = FlayerUITestEnvironment.defaults ?? .standard
        library = MediaLibrary(databaseURL: folder.appendingPathComponent("library.sqlite"))
        playlist = PlaylistStore(fileURL: folder.appendingPathComponent("playlist.json"), defaults: defaults)
        coordinator = PlaybackCoordinator(configuration: .init(softwareRendering: true, audioEnabled: false, persistHistory: false),
                                          playlist: playlist, library: library, commandDefaults: defaults)
        session = FlayerSession(controller: coordinator)
        session.handoff = FlayerRenderSurfaces.standInHandoffCoordinator()
        playingFile = media.appendingPathComponent(Self.recentTitles[0].file)
        for entry in Self.recentTitles {
            let url = media.appendingPathComponent(entry.file)
            if !FileManager.default.fileExists(atPath: url.path) { FileManager.default.createFile(atPath: url.path, contents: Data()) }
            recentFiles.append(url)
        }
        playingFile = recentFiles[0]
    }

    // MARK: Library

    /// Six recent items with progress (posters are seeded into the thumbnail cache) and three live rooms. They exist in the
    /// library from the start; `showRecents(_:)` decides whether the home screen and the searches see them.
    func fillLibrary() {
        let start = Date().timeIntervalSince1970 - 86_400 * 9
        for (index, url) in recentFiles.enumerated() {
            library.noteOpened(source: MediaSource(url: url, kind: .file))
            guard let id = library.item(for: url)?.id else { continue }
            let entry = Self.recentTitles[index]
            _ = try? library.database?.run("UPDATE media SET duration = ?, resume_position = ?, last_played = ?, width = 1920, height = 1080 WHERE id = ?",
                                           [.real(entry.duration), .real(entry.resume), .real(start + Double(index) * 3_600), .integer(id)])
            let at: Double? = entry.resume > 0 ? max(entry.resume - 2, 0) : (entry.duration > 0 ? min(entry.duration * 0.1, 60) : nil)
            FlayerThumbnailCache.shared.seed(FlayerRenderImages.poster(seed: index + 1), for: url, at: at, width: 324)
        }
        let titles = Self.liveRoomTitles
        for (index, url) in liveRoomURLs.enumerated() {
            library.noteOpened(source: MediaSource(url: url, kind: .url, title: titles[index]))
            if let id = library.item(for: url)?.id {
                _ = try? library.database?.run("UPDATE media SET last_played = ? WHERE id = ?", [.real(start + 86_400 * 4 + Double(index) * 600), .integer(id)])
            }
        }
        // Let the background metadata probes of the placeholder files finish, then seed the values again.
        RunLoop.main.run(until: Date().addingTimeInterval(1.5))
        reapplyProgress()
        for item in library.recent(limit: 100) { if let played = item.lastPlayed { playedAt[item.id] = played.timeIntervalSince1970 } }
        showRecents(false)
        let sources = recentFiles.map { MediaSource(url: $0, kind: .file) }
        playlist.load(sources: sources)
    }

    /// Without recents the library looks new: no continue-watching row, no recent rooms, nothing in the searches.
    func showRecents(_ visible: Bool) {
        reapplyProgress()
        for (id, played) in playedAt {
            _ = try? library.database?.run("UPDATE media SET last_played = ? WHERE id = ?", [visible ? .real(played) : .null, .integer(id)])
        }
        library.refreshAll()
    }

    /// `noteOpened` starts a metadata probe of each fixture file in the background. The files are empty placeholders, so
    /// when a probe finishes it writes duration 0 over the seeded duration; the first picture of a run was usually taken
    /// before that and later ones after it, which showed poster cards without a progress bar or remaining time.
    /// The seeded values are written again before every picture that shows the library.
    private func reapplyProgress() {
        for (index, url) in recentFiles.enumerated() {
            guard let id = library.item(for: url)?.id else { continue }
            let entry = Self.recentTitles[index]
            _ = try? library.database?.run("UPDATE media SET duration = ?, resume_position = ? WHERE id = ?",
                                           [.real(entry.duration), .real(entry.resume), .integer(id)])
        }
    }

    // MARK: Session state

    private var temporaryPlaylist = false
    private var originalPaths: [(database: SQLiteDatabase, id: Int64, path: String)] = []

    /// Only the scratch libraries are eligible. Quick Search reads the folder directly from SQLite
    /// on appearance; change its display data after preparing the posters, never the files on disk.
    func useOverlayPaths(home: Bool = false) throws {
        let target: MediaLibrary? = home ? homeFixtureStorage?.library : library
        guard let target, let database = target.database else {
            throw FlayerRenderUI.RenderError(description: "Missing overlay fixture database")
        }
        let prefix = work.standardizedFileURL.path + "/"
        for item in target.recent(limit: 200) where item.url.isFileURL {
            guard item.url.standardizedFileURL.path.hasPrefix(prefix) else {
                throw FlayerRenderUI.RenderError(description: "Unexpected file outside the overlay fixture")
            }
            let alias = FlayerRenderPath.overlayFile(item.url)
            try database.run("UPDATE media SET path = ? WHERE id = ?", [.text(alias.path), .integer(item.id)])
            originalPaths.append((database, item.id, item.url.path))
        }
    }

    /// The next reset reinstates the six original items, including their backing URLs.
    func useOverlayPlaylist() {
        temporaryPlaylist = true
        playlist.load(sources: recentFiles.map { MediaSource(url: FlayerRenderPath.overlayFile($0), kind: .file) })
    }

    /// The queue holds only the playing item, so nothing follows it.
    func useSingleItemPlaylist() {
        temporaryPlaylist = true
        playlist.load(sources: [MediaSource(url: playingFile, kind: .file)])
    }

    /// Resets every mutable field of a snapshot session's model and UI state to its clean default.
    static func resetSession(_ session: FlayerSession) {
        session.controller.autoAdvance.cancel()
        session.controller.remoteCacheStatus.reset()
        session.controller.item.clear(generation: 0)
        let model = session.model
        model.phase = .idle
        model.engine = .mpv
        model.media = nil; model.position = 0; model.duration = nil; model.bufferedRanges = []; model.seekableRange = nil
        model.rate = 1; model.volume = 0.8; model.isMuted = false; model.tracks = []; model.selectedTracks = [:]
        model.secondarySubtitle = nil; model.subtitleDelay = 0; model.audioDelay = 0; model.subtitleStyle = FlayerSubtitleStyle(); model.subtitleCue = nil
        model.chapters = []; model.currentChapterIndex = nil; model.abLoop = .init(); model.bookmarks = []
        model.live = nil; model.stats = nil; model.capabilities = .init(); model.translationJobs = []
        let ui = session.ui
        ui.chromeVisible = true; ui.inspectorVisible = false; ui.inspectorTab = .playlist; ui.overlay = .none
        ui.appleTranslation = nil; ui.appleTranslationMessage = nil
        ui.osd = nil; ui.holdIndicator = nil; ui.updateNotice = nil
        ui.isFullscreen = false; ui.pointerInsideChrome = false; ui.showRemainingTime = false
        ui.danmakuEnabled = false; ui.danmakuOpacity = 0.85; ui.danmakuSpeed = 1; ui.danmakuArea = 0.5
        ui.danmakuFontScale = 1; ui.danmakuDensity = 1; ui.danmakuFilter = FlayerDanmakuFilter(""); ui.danmakuEpoch = 0
        ui.lastError = nil; ui.retryingError = nil
        session.snapshotFailedOpenDriveName = nil
        // The 影视 fixture and switch are set by its own surfaces only.
        session.snapshotVodDetail = nil; session.snapshotVodLineMenu = nil; session.snapshotVodPage = nil
        ui.navigation = HomeNavigation()
        ui.navigation.setSidebarHidden(false)   // `select(.home)` leaves it alone
        session.cinemaPageKeys = nil
        session.slots.removeAll()
        ui.vodPlayback = FlayerVodPlaybackUIState(); ui.dismissActionNotice()
        ui.vodPageMode = .search; ui.vodBrowseSelection = VodBrowseSelection(); ui.inspectorScrollTarget = nil
        ui.homeScrollOffsets = [:]
        ui.homeSelection = nil
        ui.pendingURLText = ""
        ui.options = FlayerUIOptions(); ui.playlistSelection = []
        ui.manualSubtitle = nil; ui.vodDanmaku = nil
        ui.snapshotAIResults = nil; ui.snapshotSubtitleNotice = nil; ui.snapshotBufferWord = nil; ui.snapshotSlowDrive = false
        ui.isMiniMode = false; ui.isDesktopMode = false
        ui.routePickerOpen = false; ui.routePickerRevealed = false
        ui.video = FlayerVideoAdjustments(); ui.audio = FlayerAudioSettings()
        ui.keyboardFocus.resetForSnapshot()
        session.home.posters.clearSeeded()
        session.handoffArrivals.seedForSnapshot([])
        // Each group of surfaces clears the snapshot fields it added.
        FlayerRenderSurfaces.resetShell(session); FlayerRenderSurfaces.resetShellHome(session)
        FlayerRenderSurfaces.resetVodSettings(session); FlayerRenderSurfaces.resetVodSources(session)
        FlayerRenderSurfaces.resetVod(session); FlayerRenderSurfaces.resetVodFollow(session)
        FlayerRenderSurfaces.resetVodDetail070(session); FlayerRenderSurfaces.resetVodPlayer(session)
        FlayerRenderSurfaces.resetVodInspector(session); FlayerRenderSurfaces.resetCinema(session)
        FlayerRenderSurfaces.resetLibraryTools(session); FlayerRenderSurfaces.resetLocalTools(session)
        FlayerRenderSurfaces.resetKeySettings(session)
    }

    /// Resets every process-wide snapshot hook, in-memory defaults store, and shared preference back to its clean default.
    static func resetSharedSnapshotState() {
        AudioEffectInspectorSources.stand = nil
        OpenAICompatiblePreferences.snapshotSummary = nil
        TranslateSheet.snapshotEngine.set(nil)
        FlayerPreferencesStore.shared.value = FlayerPreferences()
        FlayerPreferencesStore.shared.value.interfaceTextSize = .standard
        FlayerUITestEnvironment.activeInMemoryDefaults?.reset()
    }

    /// Back to a clean session before each picture: no media, default interface state and options, default preferences.
    func reset() {
        for entry in originalPaths {
            _ = try? entry.database.run("UPDATE media SET path = ? WHERE id = ?", [.text(entry.path), .integer(entry.id)])
        }
        originalPaths.removeAll()
        if temporaryPlaylist { temporaryPlaylist = false; playlist.load(sources: recentFiles.map { MediaSource(url: $0, kind: .file) }) }
        Self.resetSession(session)
        homeFixtureStorage?.reset()
        Self.resetSharedSnapshotState()
    }

    func apply(_ state: State) {
        reset()
        let model = session.model
        switch state {
        case .home: break
        case .homeRecents: break
        case .failed:
            model.phase = .failed(Self.serverUnreachableFailure)
        case .playing, .paused, .buffering, .opening, .ended, .audioOnly:
            installVideo(model, audioOnly: state == .audioOnly)
            switch state {
            case .paused: model.phase = .paused
            case .buffering: model.phase = .buffering(progress: 0.42)
            case .opening: model.phase = .opening(.fetchingStreams)
            case .ended: model.phase = .ended; model.position = model.duration ?? 0
            default: model.phase = .playing
            }
        case .live, .liveReconnecting:
            installLive(model, reconnecting: state == .liveReconnecting)
        }
        session.ui.noteActivityForSnapshot()
    }

    private func installVideo(_ model: FlayerPlayerModel, audioOnly: Bool) {
        model.media = FlayerMediaInfo(title: audioOnly ? "Night Drive (Album Mix)" : "Alpine Trail 4K", subtitle: audioOnly ? "Fixture Artist" : nil,
                                      sourceURL: playingFile, isAudioOnly: audioOnly, container: audioOnly ? "flac" : "matroska",
                                      videoCodec: audioOnly ? nil : "hevc", videoProfile: audioOnly ? nil : "Main 10", bitDepth: audioOnly ? nil : 10,
                                      width: audioOnly ? nil : 3840, height: audioOnly ? nil : 2160, framesPerSecond: audioOnly ? nil : 23.976,
                                      audioCodec: audioOnly ? "flac" : "eac3", audioChannels: audioOnly ? 2 : 6, audioSampleRate: 48_000,
                                      bitrate: audioOnly ? 900_000 : 14_500_000, hardwareDecoding: !audioOnly, engine: .mpv, renderer: "mpv gpu-next · Metal")
        model.engine = .mpv
        model.position = 18 * 60 + 42
        model.duration = 44 * 60 + 10
        model.bufferedRanges = [0...(18 * 60 + 42 + 330)]
        model.seekableRange = 0...(44 * 60 + 10)
        model.rate = 1; model.volume = 0.8
        let audio = Self.sampleAudioTracks
        let subtitles = Self.sampleSubtitleTracks
        model.tracks = audio + subtitles
        model.selectedTracks = [.audio: audio[0].id, .subtitle: subtitles[0].id]
        model.chapters = Self.sampleChapters
        model.currentChapterIndex = 2
        model.bookmarks = [FlayerBookmark(title: "Best view", time: 933), FlayerBookmark(title: "Come back here", time: 2010)]
        model.stats = FlayerPlaybackStats(droppedFrames: 2, decoderDroppedFrames: 0, displayFPS: 60, avSyncSeconds: 0.002,
                                          videoBitrate: 13_800_000, audioBitrate: 640_000, cacheSeconds: 330, downloadBytesPerSecond: nil)
        var capabilities = FlayerCapabilities()
        capabilities.canSeek = true; capabilities.canStepFrame = true; capabilities.canChangeRate = true; capabilities.canSnapshot = true
        capabilities.canRecord = true; capabilities.supportsSecondarySubtitle = true; capabilities.supportsSubtitleStyleOverride = true
        capabilities.supportsVideoFilters = true; capabilities.supportsShaders = true; capabilities.supportsAudioFilters = true
        capabilities.supportsThumbnails = true; capabilities.rendersSubtitlesInEngine = true; capabilities.canPictureInPicture = true
        model.capabilities = capabilities
    }

    /// The audio tracks of the playing video. The latin mode gives the first (Mandarin 5.1) an English name and the language code en.
    static var sampleAudioTracks: [FlayerTrack] { [
        FlayerTrack(id: .init(kind: .audio, raw: "1"), title: SampleText.pick("国语 5.1", latin: "Original 5.1"), language: SampleText.pick("zh", latin: "en"), codec: "eac3", isDefault: true, channels: 6),  // l10n-ignore
        FlayerTrack(id: .init(kind: .audio, raw: "2"), title: "English 2.0", language: "en", codec: "aac", channels: 2),
        FlayerTrack(id: .init(kind: .audio, raw: "3"), title: "Commentary", language: "en", codec: "aac", channels: 2),
    ] }

    /// The subtitle tracks of the playing video: a Chinese one (the default), English, and an external Japanese one.
    static var sampleSubtitleTracks: [FlayerTrack] { [
        FlayerTrack(id: .init(kind: .subtitle, raw: "1"), title: SampleText.pick("简体中文", latin: "Full Dialogue"), language: SampleText.pick("zh", latin: "en"), codec: "ass", isDefault: true),  // l10n-ignore
        FlayerTrack(id: .init(kind: .subtitle, raw: "2"), title: "English", language: "en", codec: "subrip"),
        FlayerTrack(id: .init(kind: .subtitle, raw: "3"), title: SampleText.pick("日本語", latin: "Japanese"), language: "ja", codec: "subrip", isExternal: true),  // l10n-ignore
    ] }

    /// The chapters of the playing video.
    static var sampleChapters: [FlayerChapter] { [
        FlayerChapter(id: 0, title: SampleText.pick("开场", latin: "Opening"), start: 0), FlayerChapter(id: 1, title: SampleText.pick("山脊", latin: "Ridge"), start: 410),  // l10n-ignore
        FlayerChapter(id: 2, title: SampleText.pick("雪线", latin: "Snow Line"), start: 1080), FlayerChapter(id: 3, title: SampleText.pick("冰湖", latin: "Ice Lake"), start: 1730),  // l10n-ignore
        FlayerChapter(id: 4, title: SampleText.pick("日落", latin: "Sunset"), start: 2300),  // l10n-ignore
    ] }

    /// The quality variants and lines of the live room.
    static var sampleLiveVariants: [FlayerLiveVariant] { [
        FlayerLiveVariant(id: "origin", label: SampleText.pick("原画", latin: "Original"), height: 1080, framesPerSecond: 60, bitrate: 6_000_000, codec: "hevc"),  // l10n-ignore
        FlayerLiveVariant(id: "bluray", label: SampleText.pick("蓝光 1080p", latin: "Blu-ray 1080p"), height: 1080, framesPerSecond: 30, bitrate: 4_000_000, codec: "h264"),  // l10n-ignore
        FlayerLiveVariant(id: "hd", label: SampleText.pick("超清 720p", latin: "Ultra HD 720p"), height: 720, framesPerSecond: 30, bitrate: 2_500_000, codec: "h264"),  // l10n-ignore
        FlayerLiveVariant(id: "login", label: "4K", height: 2160, requiresLogin: true),
    ] }

    static var sampleLiveLines: [FlayerLiveLine] { [
        FlayerLiveLine(id: "1", label: SampleText.pick("线路 1 · 主站", latin: "Line 1 · Main site")),  // l10n-ignore
        FlayerLiveLine(id: "2", label: SampleText.pick("线路 2 · 腾讯云", latin: "Line 2 · Cloud B")),  // l10n-ignore
    ] }

    private func installLive(_ model: FlayerPlayerModel, reconnecting: Bool) {
        let match = session.liveDetector.detect(liveRoomURLs[0])
        let platform = match?.platform ?? FlayerLivePlatformInfo(id: "bilibili", displayName: "Bilibili Live", brandColorHex: 0x00A1D6)
        model.media = FlayerMediaInfo(title: "Fixture room · speedrun night", subtitle: "Fixture Streamer", sourceURL: liveRoomURLs[0], isLive: true,
                                      container: "flv", videoCodec: "hevc", bitDepth: 8, width: 1920, height: 1080, framesPerSecond: 60,
                                      audioCodec: "aac", audioChannels: 2, audioSampleRate: 48_000, bitrate: 6_000_000, hardwareDecoding: true,
                                      engine: .mpv, renderer: "mpv gpu-next · Metal")
        model.engine = .mpv
        model.phase = .playing
        model.position = 0; model.duration = nil
        model.live = FlayerLiveState(platform: platform, roomID: "21452505", roomTitle: "Fixture room · speedrun night", streamer: "Fixture Streamer",
                                     viewerCount: 18_400, startedAt: Date().addingTimeInterval(-3 * 3600 - 420),
                                     variants: Self.sampleLiveVariants,
                                     selectedVariantID: "origin",
                                     lines: Self.sampleLiveLines,
                                     selectedLineID: "1", latencySeconds: 2.4, reconnectAttempt: reconnecting ? 2 : 0, isReconnecting: reconnecting,
                                     danmakuAvailable: true)
        model.stats = FlayerPlaybackStats(droppedFrames: 0, decoderDroppedFrames: 0, displayFPS: 60, avSyncSeconds: 0.001, videoBitrate: 5_900_000,
                                          audioBitrate: 128_000, cacheSeconds: 3.1, downloadBytesPerSecond: 760_000)
        var capabilities = FlayerCapabilities()
        capabilities.canSnapshot = true; capabilities.canRecord = true; capabilities.supportsShaders = true; capabilities.supportsVideoFilters = true
        capabilities.supportsAudioFilters = true; capabilities.rendersSubtitlesInEngine = true
        model.capabilities = capabilities
        session.ui.danmakuEnabled = false
    }
}

extension FlayerUIState {
    /// A snapshot is taken at a fixed moment: the chrome is up and no idle timer is left running.
    func noteActivityForSnapshot() { chromeVisible = true }
}

// MARK: - Texts the real code produces

/// Fixture texts that the application builds at run time. Each one goes through the same code path as the real application
/// (the `FL` key or the error mapping that owns the message), so a picture in any language shows the translated text and not a
/// Chinese literal typed into the fixture.
extension FlayerRenderFixture {
    /// The volume OSD of `FlayerSession` (the message `FL("音量 \(percent)%")`).
    nonisolated static func volumeOSDText(_ level: Double) -> String {
        FL("音量 \(Int((level * 100).rounded()))%")
    }

    /// The error card of a media server that cannot be reached: the message the WebDAV client maps a transport failure to.
    /// A drive file the server did not find for a moment: the WebDAV back end's own error for HTTP 404 on a file (with 重试).
    nonisolated static var driveFileMissingFailure: FlayerError { WebDAVClient.error(forStatus: 404, context: .file) }

    /// The drive the failed request belonged to, as the drive list names it (invented server, preset-style name).
    static let failedDriveName = "PikPak WebDAV"

    /// A film that broke off while it played: the server no longer answered, and the reading was given up.
    nonisolated static var brokenOffFailure: FlayerError { FlayerError(category: .timeout, message: FL("连接服务器超时"), recoveries: [.retry]) }

    nonisolated static var serverUnreachableFailure: FlayerError {
        let mapped = WebDAVClient.map(BoundedHTTPTransfer.TransferError.network) as? FlayerError
        return FlayerError(category: .network, message: mapped?.message ?? "", detail: "NSURLErrorDomain -1004 · host unreachable (fixture)",
                           recoveries: [.retry, .switchEngine(.avfoundation)])
    }

    /// A translation job that failed because the host did not answer: what the translation controller reports for a URL error.
    static var translationConnectionFailure: FlayerError {
        FlayerTranslationController.flayerError(NSError(domain: NSURLErrorDomain, code: NSURLErrorCannotConnectToHost))
    }

    /// The status line of the dandanplay panel after the Keychain refused the credentials, as `save()` builds it.
    nonisolated static var dandanplayKeychainFailure: String {
        FL("保存失败：\(DandanplayError.credentialsUnavailable.localizedDescription)")
    }

    /// The count of the drive browser's footer, with the table's existing count string.
    /// The second line of the subtitle surface's two-line cue (the first is English; the second is Chinese in the default mode).
    nonisolated static var secondarySubtitleText: String { FlayerRenderSampleText.pick("等光线到达山脊再按快门。", latin: "Espera a que la luz llegue a la cresta.") }  // l10n-ignore

    nonisolated static func itemCountFootnote(_ count: Int) -> String { FL("\(count) 项") }
}
