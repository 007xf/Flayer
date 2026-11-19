import AppKit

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
    private static let recentTitles: [(file: String, duration: Double, resume: Double)] = [
        ("Alpine Trail 4K.mkv", 2650, 1122),
        ("山间徒步 航拍记录.mp4", 1820, 640),  // l10n-ignore
        ("Deep Sea S01E03.mp4", 2710, 2200),
        ("Lecture 12 - Thermodynamics.mp4", 4980, 300),
        ("深夜食堂 第三集.mkv", 1560, 0),  // l10n-ignore
        ("Concert 2024-06-08.mkv", 6420, 5100),
    ]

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
        let titles = ["Fixture room · speedrun night", "Fixture room · coding stream", "Fixture room · 深夜电台"]  // l10n-ignore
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

    private var singleItemPlaylist = false

    /// The queue holds only the playing item, so nothing follows it. The next `reset()` puts the six recent items back.
    func useSingleItemPlaylist() {
        singleItemPlaylist = true
        playlist.load(sources: [MediaSource(url: playingFile, kind: .file)])
    }

    /// Back to a clean session before each picture: no media, default interface state and options, default preferences.
    func reset() {
        if singleItemPlaylist { singleItemPlaylist = false; playlist.load(sources: recentFiles.map { MediaSource(url: $0, kind: .file) }) }
        session.controller.autoAdvance.cancel()
        let model = session.model
        model.phase = .idle
        model.media = nil; model.position = 0; model.duration = nil; model.bufferedRanges = []; model.seekableRange = nil
        model.rate = 1; model.volume = 0.8; model.isMuted = false; model.tracks = []; model.selectedTracks = [:]
        model.secondarySubtitle = nil; model.subtitleDelay = 0; model.audioDelay = 0; model.subtitleCue = nil
        model.chapters = []; model.currentChapterIndex = nil; model.abLoop = .init(); model.bookmarks = []
        model.live = nil; model.stats = nil; model.capabilities = .init(); model.translationJobs = []
        let ui = session.ui
        ui.chromeVisible = true; ui.inspectorVisible = false; ui.inspectorTab = .playlist; ui.overlay = .none; ui.osd = nil
        ui.isFullscreen = false; ui.pointerInsideChrome = false; ui.showRemainingTime = false; ui.lastError = nil
        ui.pendingURLText = ""; ui.manualSubtitle = nil; ui.vodDanmaku = nil; ui.isMiniMode = false; ui.isDesktopMode = false
        ui.options = FlayerUIOptions(); ui.playlistSelection = []
        ui.danmakuEnabled = false; ui.video = FlayerVideoAdjustments(); ui.audio = FlayerAudioSettings()
        AudioEffectInspectorSources.stand = nil
        FlayerPreferencesStore.shared.value = FlayerPreferences()
        FlayerPreferencesStore.shared.value.interfaceTextSize = .standard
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
        let audio = [
            FlayerTrack(id: .init(kind: .audio, raw: "1"), title: "国语 5.1", language: "zh", codec: "eac3", isDefault: true, channels: 6),  // l10n-ignore
            FlayerTrack(id: .init(kind: .audio, raw: "2"), title: "English 2.0", language: "en", codec: "aac", channels: 2),
            FlayerTrack(id: .init(kind: .audio, raw: "3"), title: "Commentary", language: "en", codec: "aac", channels: 2),
        ]
        let subtitles = [
            FlayerTrack(id: .init(kind: .subtitle, raw: "1"), title: "简体中文", language: "zh", codec: "ass", isDefault: true),  // l10n-ignore
            FlayerTrack(id: .init(kind: .subtitle, raw: "2"), title: "English", language: "en", codec: "subrip"),
            FlayerTrack(id: .init(kind: .subtitle, raw: "3"), title: "日本語", language: "ja", codec: "subrip", isExternal: true),  // l10n-ignore
        ]
        model.tracks = audio + subtitles
        model.selectedTracks = [.audio: audio[0].id, .subtitle: subtitles[0].id]
        model.chapters = [
            FlayerChapter(id: 0, title: "开场", start: 0), FlayerChapter(id: 1, title: "山脊", start: 410), FlayerChapter(id: 2, title: "雪线", start: 1080),  // l10n-ignore
            FlayerChapter(id: 3, title: "冰湖", start: 1730), FlayerChapter(id: 4, title: "日落", start: 2300),  // l10n-ignore
        ]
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
                                     variants: [FlayerLiveVariant(id: "origin", label: "原画", height: 1080, framesPerSecond: 60, bitrate: 6_000_000, codec: "hevc"),  // l10n-ignore
                                                FlayerLiveVariant(id: "bluray", label: "蓝光 1080p", height: 1080, framesPerSecond: 30, bitrate: 4_000_000, codec: "h264"),  // l10n-ignore
                                                FlayerLiveVariant(id: "hd", label: "超清 720p", height: 720, framesPerSecond: 30, bitrate: 2_500_000, codec: "h264"),  // l10n-ignore
                                                FlayerLiveVariant(id: "login", label: "4K", height: 2160, requiresLogin: true)],
                                     selectedVariantID: "origin",
                                     lines: [FlayerLiveLine(id: "1", label: "线路 1 · 主站"), FlayerLiveLine(id: "2", label: "线路 2 · 腾讯云")],  // l10n-ignore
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
    nonisolated static func itemCountFootnote(_ count: Int) -> String { FL("\(count) 项") }
}
