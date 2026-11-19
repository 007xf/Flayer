import AVFoundation
import Foundation
import Testing
@testable import Flayer

/// Real AirPlay receivers cannot be exercised here: these tests cover the routing
/// rules, the route state and the AVPlayer configuration only.
@Suite("AirPlay routing policy")
struct AirPlayRoutingPolicyTests {
    private static let noHardware = FlayerDecoderCapabilities(hardware: [.avc, .hevc])
    private static let allHardware = FlayerDecoderCapabilities(hardware: Set(FlayerDecoderCapabilities.Family.allCases))

    private struct Row {
        var engine: FlayerEngineKind
        var url: String
        var referer: String? = nil
        var headers: [String: String] = [:]
        var liveRoom = false
        var virtual = false
        var codec: String? = nil
        var expected: Expected
        enum Expected: Equatable { case ready, switchEngine, unavailable }
    }

    @Test func offerTable() {
        let rows: [Row] = [
            .init(engine: .avfoundation, url: "file:///tmp/a.mp4", expected: .ready),
            .init(engine: .avfoundation, url: "https://cdn.example.invalid/v/index.m3u8", expected: .ready),
            .init(engine: .mpv, url: "file:///tmp/a.mp4", expected: .switchEngine),
            .init(engine: .mpv, url: "file:///tmp/a.MOV", expected: .switchEngine),
            .init(engine: .mpv, url: "file:///tmp/a.m4a", expected: .switchEngine),
            .init(engine: .mpv, url: "file:///tmp/a.mkv", expected: .unavailable),
            .init(engine: .mpv, url: "file:///tmp/a.flv", expected: .unavailable),
            .init(engine: .mpv, url: "file:///tmp/a.webm", expected: .unavailable),
            .init(engine: .mpv, url: "https://cdn.example.invalid/v/index.m3u8?token=fake-test-token", expected: .switchEngine),
            .init(engine: .mpv, url: "https://cdn.example.invalid/v/index.m3u8", referer: "https://example.invalid/", expected: .unavailable),
            .init(engine: .mpv, url: "https://cdn.example.invalid/v/index.m3u8", headers: ["Cookie": "FAKE_TEST_COOKIE=1"], expected: .unavailable),
            .init(engine: .avfoundation, url: "https://cdn.example.invalid/v/a.mp4", headers: ["Referer": "https://example.invalid/"], expected: .unavailable),
            .init(engine: .mpv, url: "https://cdn.example.invalid/v/a.mp4", headers: ["User-Agent": "FlayerTest/1"], expected: .switchEngine),
            .init(engine: .mpv, url: "https://cdn.example.invalid/live/index.m3u8", liveRoom: true, expected: .unavailable),
            .init(engine: .avfoundation, url: "https://cdn.example.invalid/live/index.m3u8", liveRoom: true, expected: .unavailable),
            .init(engine: .mpv, url: "https://cdn.example.invalid/v/stream", expected: .unavailable),
            .init(engine: .mpv, url: "rtmp://cdn.example.invalid/live/a.mp4", expected: .unavailable),
            .init(engine: .mpv, url: "file:///tmp/joined.mp4", virtual: true, expected: .unavailable),
            .init(engine: .mpv, url: "file:///tmp/a.mp4", codec: "h264", expected: .switchEngine),
            .init(engine: .mpv, url: "file:///tmp/a.mp4", codec: "av1", expected: .unavailable),
            .init(engine: .mpv, url: "file:///tmp/a.mp4", codec: "vp9", expected: .unavailable),
            .init(engine: .mpv, url: "file:///tmp/a.mp4", codec: "vvc", expected: .unavailable),
        ]
        for row in rows {
            let url = URL(string: row.url)!
            var source = MediaSource(url: url, kind: row.virtual ? .virtual : (url.isFileURL ? .file : .url))
            source.referer = row.referer; source.headers = row.headers
            let offer = AirPlayRoutingPolicy.offer(engine: row.engine, facts: AirPlaySourceFacts(source: source, isLiveRoom: row.liveRoom),
                                                   videoCodec: row.codec, decoders: Self.noHardware)
            let actual: Row.Expected
            switch offer {
            case .ready: actual = .ready
            case .switchToSystemEngine: actual = .switchEngine
            case .unavailable(let reason):
                actual = .unavailable
                #expect(!reason.isEmpty)
            }
            #expect(actual == row.expected, "\(row.engine) \(row.url) codec=\(row.codec ?? "-")")
        }
    }

    @Test func reasonsNameTheBlockingRule() {
        let headers = AirPlayRoutingPolicy.offer(engine: .mpv, isLocalFile: false, containerExtension: "m3u8", scheme: "https",
                                                 requiresHeaders: true, isLive: false, isVirtual: false, avPlayable: true)
        let live = AirPlayRoutingPolicy.offer(engine: .mpv, isLocalFile: false, containerExtension: "m3u8", scheme: "https",
                                              requiresHeaders: false, isLive: true, isVirtual: false, avPlayable: true)
        let virtual = AirPlayRoutingPolicy.offer(engine: .mpv, isLocalFile: true, containerExtension: "mp4", scheme: "file",
                                                 requiresHeaders: false, isLive: false, isVirtual: true, avPlayable: true)
        let format = AirPlayRoutingPolicy.offer(engine: .mpv, isLocalFile: true, containerExtension: "mkv", scheme: "file",
                                                requiresHeaders: false, isLive: false, isVirtual: false, avPlayable: false)
        guard case .unavailable(let a) = headers, case .unavailable(let b) = live,
              case .unavailable(let c) = virtual, case .unavailable(let d) = format else {
            Issue.record("Expected four unavailable offers"); return
        }
        #expect(a.contains("请求头") && b.contains("直播") && c.contains("合并时间线") && d.contains("格式"))
        // The other virtual sources are media-server streams; they must not be called merged timelines.
        var stream = MediaSource(url: URL(string: "http://nas.invalid:8096/Videos/item01/stream.mkv")!, kind: .virtual, title: "Movie")
        stream.headers = ["Authorization": "MediaBrowser Token=\"FAKE-TEST-TOKEN\""]
        #expect(!stream.isMergedTimeline && MediaSource(url: URL(fileURLWithPath: "/tmp/joined.edl"), kind: .virtual).isMergedTimeline)
        #expect(!MediaSource(url: URL(fileURLWithPath: "/tmp/a.mp4")).isMergedTimeline)
        guard case .unavailable(let e) = AirPlayRoutingPolicy.offer(engine: .mpv, facts: AirPlaySourceFacts(source: stream, isLiveRoom: false)) else {
            Issue.record("A media-server stream stays in mpv"); return
        }
        #expect(e.contains("媒体服务器") && !e.contains("合并时间线"))
        // A local file never needs request headers, whatever the flag says.
        #expect(AirPlayRoutingPolicy.offer(engine: .mpv, isLocalFile: true, containerExtension: "mp4", scheme: "file",
                                           requiresHeaders: true, isLive: false, isVirtual: false, avPlayable: true) == .switchToSystemEngine)
    }

    @Test func hardwareDecodeDecidesAV1AndVP9() {
        #expect(!AirPlayRoutingPolicy.isSystemPlayable(containerExtension: "mp4", scheme: "file", videoCodec: "av01", decoders: Self.noHardware))
        #expect(AirPlayRoutingPolicy.isSystemPlayable(containerExtension: "mp4", scheme: "file", videoCodec: "av01", decoders: Self.allHardware))
        #expect(AirPlayRoutingPolicy.isSystemPlayable(containerExtension: "mp4", scheme: "file", videoCodec: "vp09", decoders: Self.allHardware))
        #expect(!AirPlayRoutingPolicy.isSystemPlayable(containerExtension: "mp4", scheme: "file", videoCodec: "vvc1", decoders: Self.allHardware))
        #expect(AirPlayRoutingPolicy.isSystemPlayable(containerExtension: "mov", scheme: "file", videoCodec: "prores", decoders: Self.noHardware))
        #expect(AirPlayRoutingPolicy.isSystemPlayable(containerExtension: "mp3", scheme: "file", videoCodec: nil, decoders: Self.noHardware))
        #expect(!AirPlayRoutingPolicy.isSystemPlayable(containerExtension: "mkv", scheme: "file", videoCodec: "h264", decoders: Self.allHardware))
    }

    @Test func separateAudioStreamsCannotBeHandedToAVPlayer() {
        var source = MediaSource(url: URL(string: "https://cdn.example.invalid/v/video.mp4")!, kind: .url)
        source.audioURL = URL(string: "https://cdn.example.invalid/v/audio.m4a")
        let offer = AirPlayRoutingPolicy.offer(engine: .mpv, facts: AirPlaySourceFacts(source: source, isLiveRoom: false),
                                               decoders: Self.noHardware)
        if case .unavailable = offer {} else { Issue.record("Split audio/video stream offered as \(offer)") }
    }

    @Test func handoffNoticeOnlyWhenAirPlayEndsOnMPV() {
        #expect(AirPlayRoutingPolicy.handoffNotice(wasExternal: true, engine: .mpv) != nil)
        #expect(AirPlayRoutingPolicy.handoffNotice(wasExternal: true, engine: .avfoundation) == nil)
        #expect(AirPlayRoutingPolicy.handoffNotice(wasExternal: false, engine: .mpv) == nil)
    }

    @MainActor @Test func routeStateFollowsOpenEngineAndClose() {
        let route = PlaybackRouteState(decoders: Self.noHardware)
        let mp4 = AirPlaySourceFacts(source: MediaSource(url: URL(fileURLWithPath: "/tmp/a.mp4")), isLiveRoom: false)
        #expect(route.offer == nil && !route.externalPlaybackActive)
        // Without an open, engine updates do not invent an offer.
        route.update(engine: .avfoundation, videoCodec: nil, externalPlaybackActive: false)
        #expect(route.offer == nil)

        route.willOpen()
        #expect(route.didSelect(engine: .avfoundation, facts: mp4) == nil)
        #expect(route.offer == .ready)
        route.update(engine: .avfoundation, videoCodec: "avc1", externalPlaybackActive: true)
        #expect(route.externalPlaybackActive && route.offer == .ready)

        // AirPlay video was active: reopening on mpv reports that AirPlay ended.
        route.willOpen()
        #expect(route.offer == nil && !route.externalPlaybackActive)
        #expect(route.didSelect(engine: .mpv, facts: mp4) != nil)
        #expect(route.offer == .switchToSystemEngine)
        route.update(engine: .mpv, videoCodec: "av1", externalPlaybackActive: false)
        if case .unavailable = route.offer {} else { Issue.record("AV1 without hardware decode stays on mpv") }

        // The notice is one-shot.
        route.willOpen()
        #expect(route.didSelect(engine: .mpv, facts: mp4) == nil)

        route.reset()
        #expect(route.offer == nil && !route.externalPlaybackActive)
    }

    private static func facts(_ url: URL, referer: String? = nil, headers: [String: String] = [:]) -> AirPlaySourceFacts {
        var source = MediaSource(url: url, kind: url.isFileURL ? .file : .url)
        source.referer = referer; source.headers = headers
        return AirPlaySourceFacts(source: source, isLiveRoom: false)
    }

    @MainActor @Test func activeAirPlayKeepsUnpinnedOpensOnTheSystemEngine() {
        let route = PlaybackRouteState(decoders: Self.noHardware)
        let next = URL(fileURLWithPath: "/tmp/02 next.mp4")
        func keeps(_ source: FlayerOpenRequest.Source, _ facts: AirPlaySourceFacts, codec: String? = nil, avPlayable: Bool? = nil) -> Bool {
            route.keepsAirPlay(source, facts: facts, videoCodec: codec, avPlayable: avPlayable)
        }
        #expect(!keeps(.url(next), Self.facts(next)), "No AirPlay, no override")

        route.willOpen()
        _ = route.didSelect(engine: .avfoundation, facts: Self.facts(URL(fileURLWithPath: "/tmp/01.mp4")))
        route.update(engine: .avfoundation, videoCodec: nil, externalPlaybackActive: true)
        #expect(keeps(.url(next), Self.facts(next)))
        let m4v = URL(fileURLWithPath: "/tmp/02.m4v"), mkv = URL(fileURLWithPath: "/tmp/02.mkv")
        #expect(keeps(.files([m4v]), Self.facts(m4v)))
        #expect(!keeps(.url(mkv), Self.facts(mkv)))
        let page = URL(string: "https://live.example.invalid/123")!
        #expect(!keeps(.url(page), Self.facts(page)))
        #expect(!keeps(.folder(URL(fileURLWithPath: "/tmp")), Self.facts(next)), "Only a single item is kept")
        #expect(!keeps(.files([next, m4v]), Self.facts(next)))
        // The probe decides where it ran: a codec this Mac cannot decode, or media AVFoundation refuses, ends AirPlay.
        #expect(keeps(.url(next), Self.facts(next), codec: "avc1", avPlayable: true))
        #expect(!keeps(.url(next), Self.facts(next), codec: "av01"), "AV1 without hardware decode is not pinned to the system engine")
        #expect(!keeps(.url(next), Self.facts(next), codec: "vp09"))
        #expect(!keeps(.url(next), Self.facts(next), avPlayable: false))
        // Launch headers are part of the source as it loads: a receiver cannot send them.
        let stream = URL(string: "https://cdn.example.invalid/v/index.m3u8")!
        #expect(keeps(.url(stream), Self.facts(stream)))
        #expect(!keeps(.url(stream), Self.facts(stream, referer: "https://example.invalid/")))
        #expect(!keeps(.url(stream), Self.facts(stream, headers: ["Cookie": "FAKE_TEST_COOKIE=1"])))
        #expect(keeps(.url(stream), Self.facts(stream, headers: ["User-Agent": "FlayerTest/1"])), "A User-Agent alone does not count")
    }

    @MainActor @Test func airPlayIntentSurvivesOpensStillLoading() {
        let route = PlaybackRouteState(decoders: Self.noHardware)
        let a = URL(fileURLWithPath: "/tmp/01.mp4"), b = URL(fileURLWithPath: "/tmp/02.mp4"), c = URL(fileURLWithPath: "/tmp/03.mp4")
        route.willOpen()
        _ = route.didSelect(engine: .avfoundation, facts: Self.facts(a))
        route.update(engine: .avfoundation, videoCodec: "avc1", externalPlaybackActive: true)
        #expect(route.airPlayIntended)

        // Open B is kept on the system engine; AVPlayer reports local playback until B reaches the receiver.
        route.willOpen()
        #expect(!route.externalPlaybackActive && route.keepsAirPlay(.url(b), facts: Self.facts(b), videoCodec: nil, avPlayable: nil))
        #expect(route.didSelect(engine: .avfoundation, facts: Self.facts(b)) == nil)
        route.update(engine: .avfoundation, videoCodec: "avc1", externalPlaybackActive: false)
        // A quick second Next (open C) still keeps AirPlay.
        route.willOpen()
        #expect(route.keepsAirPlay(.url(c), facts: Self.facts(c), videoCodec: nil, avPlayable: nil))
        // C is superseded before choosing an engine; the open that lands on mpv reports the end once.
        route.willOpen()
        #expect(route.didSelect(engine: .mpv, facts: Self.facts(URL(fileURLWithPath: "/tmp/04.mkv"))) != nil)
        #expect(!route.airPlayIntended && !route.keepsAirPlay(.url(c), facts: Self.facts(c), videoCodec: nil, avPlayable: nil))

        // Choosing this Mac in the route picker while an item plays externally ends the intent.
        route.willOpen()
        _ = route.didSelect(engine: .avfoundation, facts: Self.facts(a))
        route.update(engine: .avfoundation, videoCodec: "avc1", externalPlaybackActive: true)
        route.update(engine: .avfoundation, videoCodec: "avc1", externalPlaybackActive: false)
        #expect(!route.airPlayIntended)

        // A stale external report from before the engine was chosen is not a deselection.
        route.update(engine: .avfoundation, videoCodec: "avc1", externalPlaybackActive: true)
        route.willOpen()
        route.update(engine: .avfoundation, videoCodec: nil, externalPlaybackActive: true)
        route.update(engine: .avfoundation, videoCodec: nil, externalPlaybackActive: false)
        #expect(route.airPlayIntended)
        route.reset()
        #expect(!route.airPlayIntended)
    }

    /// The route can end between opens (deselected, or the receiver went away) without AVPlayer
    /// reporting a change: an item kept for AirPlay that keeps playing here ends the intent.
    @MainActor @Test func airPlayIntentEndsWhenTheKeptItemKeepsPlayingHere() {
        var now: TimeInterval = 100
        let route = PlaybackRouteState(decoders: Self.noHardware, clock: { now })
        let a = URL(fileURLWithPath: "/tmp/01.mp4"), b = URL(fileURLWithPath: "/tmp/02.mp4"), c = URL(fileURLWithPath: "/tmp/03.mp4")
        route.willOpen()
        _ = route.didSelect(engine: .avfoundation, facts: Self.facts(a))
        route.update(engine: .avfoundation, videoCodec: "avc1", externalPlaybackActive: true, isPlaying: true)
        #expect(route.airPlayIntended)

        // B is kept on the system engine; loading or paused it does not count, playing it does after the grace period.
        route.willOpen()
        #expect(route.keepsAirPlay(.url(b), facts: Self.facts(b), videoCodec: nil, avPlayable: nil))
        _ = route.didSelect(engine: .avfoundation, facts: Self.facts(b))
        route.update(engine: .avfoundation, videoCodec: "avc1", externalPlaybackActive: false, isPlaying: false)
        now += 60
        route.update(engine: .avfoundation, videoCodec: "avc1", externalPlaybackActive: false, isPlaying: false)
        #expect(route.airPlayIntended, "Not playing yet")
        route.update(engine: .avfoundation, videoCodec: "avc1", externalPlaybackActive: false, isPlaying: true)
        now += PlaybackRouteState.localPlaybackGrace - 1
        route.update(engine: .avfoundation, videoCodec: "avc1", externalPlaybackActive: false, isPlaying: true)
        #expect(route.airPlayIntended, "The receiver may still be taking over")
        // It reached the receiver: the clock starts over for the next item.
        route.update(engine: .avfoundation, videoCodec: "avc1", externalPlaybackActive: true, isPlaying: true)
        route.willOpen()
        _ = route.didSelect(engine: .avfoundation, facts: Self.facts(c))
        route.update(engine: .avfoundation, videoCodec: "avc1", externalPlaybackActive: false, isPlaying: true)
        now += PlaybackRouteState.localPlaybackGrace
        route.update(engine: .avfoundation, videoCodec: "avc1", externalPlaybackActive: false, isPlaying: true)
        #expect(!route.airPlayIntended, "Played here for the whole grace period: the route had ended")
        #expect(!route.keepsAirPlay(.url(a), facts: Self.facts(a), videoCodec: nil, avPlayable: nil), "The next automatic open is not pinned")
    }

    @MainActor @Test func aSystemEngineFailureIsNotOfferedAgain() {
        let route = PlaybackRouteState(decoders: Self.noHardware)
        let movie = URL(fileURLWithPath: "/tmp/01.mp4")
        // Without AirPlay: HDR routing fell back to mpv. No notice from the route, and no offer to switch back.
        route.willOpen()
        _ = route.didSelect(engine: .avfoundation, facts: Self.facts(movie))
        #expect(route.systemEngineDidFail() == nil)
        route.update(engine: .mpv, videoCodec: "hvc1", externalPlaybackActive: false)
        guard case .unavailable(let reason) = route.offer else { Issue.record("Offered \(String(describing: route.offer))"); return }
        #expect(reason.contains("系统内核"))
        // The next open starts clean.
        route.willOpen()
        _ = route.didSelect(engine: .mpv, facts: Self.facts(movie))
        #expect(route.offer == .switchToSystemEngine)

        // With AirPlay kept: the fallback ends AirPlay and says so.
        route.update(engine: .avfoundation, videoCodec: nil, externalPlaybackActive: true)
        route.willOpen()
        _ = route.didSelect(engine: .avfoundation, facts: Self.facts(movie))
        #expect(route.systemEngineDidFail()?.contains("AirPlay") == true)
        #expect(!route.airPlayIntended)
        if case .unavailable = route.offer {} else { Issue.record("Offered \(String(describing: route.offer)) after the fallback") }
    }

    @MainActor @Test func avPlayerAllowsExternalPlayback() {
        let engine = PlaybackEngine()
        #expect(engine.player.allowsExternalPlayback)
        #expect(!engine.isExternalPlaybackActive)
        #expect(!engine.player.isExternalPlaybackActive)
    }

    @MainActor @Test func chromeStaysVisibleWhileRoutePopoverIsOpen() async throws {
        let ui = FlayerUIState()
        try #require(ui.options.chromeAutoHide, "Default options auto-hide the chrome")
        ui.isPlaying = { true }
        ui.routePickerOpen = true
        ui.noteActivity()
        try await Task.sleep(nanoseconds: UInt64((FlayerMotion.chromeIdleDelay + 0.4) * 1_000_000_000))
        #expect(ui.chromeVisible)
    }
}

/// Gated: real mpv and AVFoundation with local fixtures (FLAYER_NATIVE_COMMAND_ACCEPTANCE=1).
@Suite("AirPlay route across engine switches", .serialized)
@MainActor struct AirPlayRouteNativeTests {
    private nonisolated static let enabled = ProcessInfo.processInfo.environment["FLAYER_NATIVE_COMMAND_ACCEPTANCE"] == "1"

    @Test(.enabled(if: enabled))
    func offersFollowEngineSwitchAndContainer() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("flayer-airplay-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let mp4 = dir.appendingPathComponent("clip.mp4"), mkv = dir.appendingPathComponent("clip.mkv")
        let ffmpeg = URL(fileURLWithPath: "/opt/homebrew/bin/ffmpeg")
        let encoded = try await BackendProcess.run(executable: ffmpeg, arguments: ["-hide_banner", "-loglevel", "error",
            "-f", "lavfi", "-i", "testsrc2=duration=4:size=160x120:rate=15", "-c:v", "libx264", "-pix_fmt", "yuv420p", mp4.path])
        try #require(encoded.status == 0)
        let remuxed = try await BackendProcess.run(executable: ffmpeg, arguments: ["-hide_banner", "-loglevel", "error",
            "-i", mp4.path, "-c", "copy", mkv.path])
        try #require(remuxed.status == 0)

        let c = PlaybackCoordinator(configuration: .init(softwareRendering: true, audioEnabled: false, persistHistory: false),
            playlist: PlaylistStore(fileURL: dir.appendingPathComponent("playlist.json")),
            library: MediaLibrary(databaseURL: dir.appendingPathComponent("library.sqlite")))
        do {
            let host = c.videoView
            try await c.open(.init(source: .url(mp4), autoplay: false, enginePreference: .mpv))
            #expect(c.model.engine == .mpv)
            #expect(c.route.offer == .switchToSystemEngine)
            #expect(!c.route.externalPlaybackActive)
            c.seek(.absolute(2))
            try await wait { abs(c.model.position - 2) < 0.3 }

            try await c.switchEngine(.avfoundation)
            #expect(c.videoView === host)
            #expect(c.model.engine == .avfoundation)
            #expect(c.route.offer == .ready)
            #expect(c.avEngine.player.allowsExternalPlayback)
            #expect(!c.route.externalPlaybackActive)
            try await wait { abs(c.model.position - 2) < 0.5 }

            try await c.switchEngine(.mpv)
            #expect(c.model.engine == .mpv)
            #expect(c.route.offer == .switchToSystemEngine)
            #expect(c.avEngine.player.currentItem == nil)

            try await c.open(.init(source: .url(mkv), autoplay: false, enginePreference: .mpv))
            if case .unavailable = c.route.offer {} else { Issue.record("mkv on mpv offered \(String(describing: c.route.offer))") }

            c.close()
            #expect(c.route.offer == nil && !c.route.externalPlaybackActive)
            await c.shutdown()
        } catch { await c.shutdown(); throw error }
    }

    /// No receiver exists here, so the route is told that AirPlay video was playing.
    @Test(.enabled(if: enabled))
    func keptAirPlayYieldsToSubtitlesExplicitEnginesAndFailures() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("flayer-airplay-keep-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let mp4 = dir.appendingPathComponent("clip.mp4"), srt = dir.appendingPathComponent("other.srt")
        let ffmpeg = try #require(BackendToolLocator.executable("ffmpeg"))
        let encoded = try await BackendProcess.run(executable: ffmpeg, arguments: ["-hide_banner", "-loglevel", "error",
            "-f", "lavfi", "-i", "testsrc2=duration=4:size=160x120:rate=15", "-c:v", "libx264", "-pix_fmt", "yuv420p", mp4.path])
        try #require(encoded.status == 0)
        try "1\n00:00:00,000 --> 00:00:03,000\nFlayer AirPlay test\n".write(to: srt, atomically: true, encoding: .utf8)

        var configuration = PlaybackCoordinatorConfiguration(softwareRendering: true, audioEnabled: false, persistHistory: false)
        configuration.similarFiles = .selected
        let c = PlaybackCoordinator(configuration: configuration,
            playlist: PlaylistStore(fileURL: dir.appendingPathComponent("playlist.json")),
            library: MediaLibrary(databaseURL: dir.appendingPathComponent("library.sqlite")))
        let log = RouteMessageLog(c)
        defer { log.stop() }
        func casting() { c.route.update(engine: .avfoundation, videoCodec: nil, externalPlaybackActive: true) }
        do {
            casting()
            try await c.open(.init(source: .url(mp4), autoplay: false))
            #expect(c.model.engine == .avfoundation, "An automatic open keeps AirPlay on the system engine")
            #expect(c.route.offer == .ready && c.route.airPlayIntended)

            // Subtitles that travel with the open need mpv; AirPlay ends with a notice.
            try await c.open(.init(source: .url(mp4), autoplay: false), attachingSubtitles: [srt])
            #expect(c.model.engine == .mpv)
            try await wait { c.model.tracks.contains { $0.id.kind == .subtitle && $0.isExternal } }
            #expect(!c.route.airPlayIntended)
            try await wait { log.values.contains("已切换到 mpv 内核，AirPlay 投放已结束") }

            // An explicit or configured engine wins.
            casting()
            try await c.open(.init(source: .url(mp4), autoplay: false, enginePreference: .mpv))
            #expect(c.model.engine == .mpv)
            casting()
            c.configuration.defaultEngine = .mpv
            try await c.open(.init(source: .url(mp4), autoplay: false))
            #expect(c.model.engine == .mpv)
            c.configuration.defaultEngine = nil

            // The kept choice stays automatic: a system engine failure falls back to mpv and is not offered again.
            casting()
            c.willStartAVFoundation = { throw FlayerError(category: .decoderFailure, message: "test failure") }
            try await c.open(.init(source: .url(mp4), autoplay: false))
            c.willStartAVFoundation = nil
            #expect(c.model.engine == .mpv)
            if case .unavailable = c.route.offer {} else { Issue.record("Offered \(String(describing: c.route.offer)) after the fallback") }
            try await wait { log.values.contains("系统内核无法播放此视频，已改用 mpv，AirPlay 投放已结束") }

            // AirPlay is over: the same open is routed automatically again.
            try await c.open(.init(source: .url(mp4), autoplay: false))
            #expect(c.model.engine == .mpv && c.route.offer == .switchToSystemEngine)
            await c.shutdown(); c.library.close()
        } catch { c.willStartAVFoundation = nil; await c.shutdown(); c.library.close(); throw error }
    }

    private func wait(_ predicate: () -> Bool) async throws {
        for _ in 0..<200 { if predicate() { return }; try await Task.sleep(nanoseconds: 20_000_000) }
        throw MPVBackendError.timedOut
    }
}

@MainActor private final class RouteMessageLog {
    private(set) var values: [String] = []
    private var task: Task<Void, Never>?
    init(_ c: PlaybackCoordinator) {
        let events = c.events
        task = Task { @MainActor [weak self] in
            for await event in events { if case .message(let text, _) = event { self?.values.append(text) } }
        }
    }
    func stop() { task?.cancel() }
}
