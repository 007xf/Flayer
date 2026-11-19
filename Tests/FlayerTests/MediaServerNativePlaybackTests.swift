import AppKit
import Darwin
import Foundation
import Testing
@testable import Flayer

/// Real libmpv against a loopback mock Jellyfin that answers 401 unless the
/// Authorization header carries the fake token. Software rendering, no audio.
/// This proves the protocol shape Flayer emits; it cannot show how a real
/// Jellyfin or Emby server, or the macOS Local Network prompt, behaves.
@Suite("Media server playback through mpv", .serialized)
@MainActor struct MediaServerNativePlaybackTests {
    private nonisolated static let enabled = ProcessInfo.processInfo.environment["FLAYER_NATIVE_COMMAND_ACCEPTANCE"] == "1"
    private static let ffmpeg = URL(fileURLWithPath: "/opt/homebrew/bin/ffmpeg")

    @Test(.enabled(if: enabled))
    func jellyfinItemPlaysWithTheTokenOnlyInRequestHeaders() async throws {
        _ = NSApplication.shared
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("flayer-mediaserver-native-" + UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: dir) }
        let movie = dir.appendingPathComponent("movie.mp4"), local = dir.appendingPathComponent("local.mp4")
        let hls = dir.appendingPathComponent("hls", isDirectory: true)
        try FileManager.default.createDirectory(at: hls, withIntermediateDirectories: false)
        try await Self.encode(["-f", "lavfi", "-i", "testsrc2=duration=6:size=320x240:rate=15", "-c:v", "libx264", "-pix_fmt", "yuv420p",
                               "-g", "15", "-movflags", "+faststart", movie.path])
        try await Self.encode(["-f", "lavfi", "-i", "testsrc2=duration=2:size=160x120:rate=15", "-c:v", "libx264", "-pix_fmt", "yuv420p", local.path])
        try await Self.encode(["-f", "lavfi", "-i", "testsrc2=duration=4:size=320x240:rate=15", "-c:v", "libx264", "-pix_fmt", "yuv420p", "-g", "15",
                               "-f", "hls", "-hls_time", "1", "-hls_list_size", "0", "-hls_segment_filename", hls.appendingPathComponent("seg%d.ts").path,
                               hls.appendingPathComponent("main.m3u8").path])

        let mock = try MockMediaServer(kind: .jellyfin)
        let subtitle = { (text: String) in Data("1\n00:00:00,000 --> 00:00:05,000\n\(text)\n".utf8) }
        let movieData = try Data(contentsOf: movie)
        // The preferred language (chi in the default list) is neither the first nor the last subtitle.
        mock.configure {
            $0.mediaSources = MockMediaServer.directSources(subtitles: [
                ["Type": "Subtitle", "Index": 2, "Codec": "subrip", "Language": "eng", "IsExternal": true, "DeliveryMethod": "External"],
                ["Type": "Subtitle", "Index": 3, "Codec": "subrip", "Language": "chi", "IsExternal": true, "DeliveryMethod": "External"],
                ["Type": "Subtitle", "Index": 4, "Codec": "subrip", "Language": "jpn", "IsExternal": true, "DeliveryMethod": "External"],
            ])
            $0.files["/Videos/item01/stream.mp4"] = movieData
            $0.files["/Videos/item01/ms01/Subtitles/2/Stream.srt"] = subtitle("Hello")
            $0.files["/Videos/item01/ms01/Subtitles/3/Stream.srt"] = subtitle("你好")
            $0.files["/Videos/item01/ms01/Subtitles/4/Stream.srt"] = subtitle("こんにちは")
        }
        let base = try await mock.start()
        defer { mock.server.stop() }
        let (client, _) = mock.client(base: base)

        let c = PlaybackCoordinator(configuration: .init(softwareRendering: true, audioEnabled: false, persistHistory: true),
            playlist: PlaylistStore(fileURL: dir.appendingPathComponent("playlist.json")),
            library: MediaLibrary(databaseURL: dir.appendingPathComponent("library.sqlite")))
        let session = FlayerSession(controller: c)
        do {
            await session.openMediaServerItem(.init(id: "item01", title: "Mock Movie", startSeconds: 1), client: client,
                                              reportProgress: true, reportInterval: 1).value
            let streamURL = try #require(session.mediaServer.active?.plan.streamURL)
            #expect(c.model.media?.sourceURL == streamURL && c.model.media?.title == "Mock Movie" && c.model.engine == .mpv)
            let core = try #require(c.mpv)
            try await Self.wait(seconds: 8) { (await core.playbackSnapshot()).duration > 5 }

            // Decoded frames change after a seek.
            c.pause()
            var first: MPVSoftwareFrame?
            try await Self.wait(seconds: 5) {
                guard let frame = try await core.softwareFrame(), Self.hasDecodedPixels(frame) else { return false }
                first = frame; return true
            }
            let before = try #require(first)
            c.seek(.absolute(4.5))
            try await Self.wait(seconds: 6) { abs((await core.playbackSnapshot()).position - 4.5) < 0.3 }
            try await Self.wait(seconds: 5) {
                guard let frame = try await core.softwareFrame() else { return false }
                return frame.revision > before.revision && frame.rgba != before.rgba && Self.hasDecodedPixels(frame)
            }

            // Every external subtitle is a selectable track and the language preference picked one;
            // the files are private.
            try await Self.wait(seconds: 5) { (await core.playbackSnapshot()).tracks.filter { $0.kind == "sub" && $0.external }.count == 3 }
            #expect(c.model.tracks.filter { $0.id.kind == .subtitle }.count >= 3)
            let selected = (await core.playbackSnapshot()).tracks.filter { $0.kind == "sub" && $0.selected }
            #expect(selected.map(\.language) == ["chi"], "\(selected.map(\.language))")
            let loaded = (await core.playbackSnapshot()).tracks.first { $0.kind == "sub" && $0.external }?.externalFilename
            let subtitleFile = URL(fileURLWithPath: try #require(loaded))
            #expect((try FileManager.default.attributesOfItem(atPath: subtitleFile.path)[.posixPermissions] as? Int) == 0o600)

            // The server hears about playback.
            c.play()
            try await Self.wait(seconds: 6) {
                let paths = mock.requests.map(\.path)
                return paths.contains("/Sessions/Playing") && paths.contains("/Sessions/Playing/Progress")
            }

            let media = mock.requests.filter { $0.path.hasPrefix("/Videos/item01/") }
            #expect(media.contains { $0.path == "/Videos/item01/stream.mp4" })
            #expect(media.allSatisfy(mock.isAuthorized))

            // Opening a local file next: no header survives, the stream reports stopped and its files go.
            await session.open(.init(source: .files([local]), autoplay: false, enginePreference: .mpv)).value
            #expect(c.model.media?.sourceURL?.isFileURL == true)
            let fields = String(describing: try await core.propertyJSON("http-header-fields"))
            #expect(!fields.contains(MockMediaServer.token) && !fields.contains("Authorization"))
            try await Self.wait(seconds: 5) { mock.requests.contains { $0.path == "/Sessions/Playing/Stopped" } }
            try await Self.wait(seconds: 3) { !FileManager.default.fileExists(atPath: subtitleFile.deletingLastPathComponent().path) }
            #expect(session.mediaServer.active == nil)

            // An HLS transcode: the header reaches the variant playlist and every segment.
            let playlist = try String(contentsOf: hls.appendingPathComponent("main.m3u8"), encoding: .utf8)
            var files: [String: Data] = ["/videos/item02/master.m3u8": Data("#EXTM3U\n#EXT-X-STREAM-INF:BANDWIDTH=400000,RESOLUTION=320x240\nmain.m3u8\n".utf8),
                                         "/videos/item02/main.m3u8": Data(playlist.utf8)]
            for name in try FileManager.default.contentsOfDirectory(atPath: hls.path) where name.hasSuffix(".ts") {
                files["/videos/item02/" + name] = try Data(contentsOf: hls.appendingPathComponent(name))
            }
            mock.configure {
                $0.mediaSources = [["Id": "ms02", "Container": "ts", "Protocol": "File", "SupportsDirectPlay": false, "SupportsDirectStream": false,
                                    "TranscodingUrl": "/videos/item02/master.m3u8?MediaSourceId=ms02&api_key=SECRET-NOT-REAL"]]
                for (path, data) in files { $0.files[path] = data }
            }
            await session.openMediaServerItem(.init(id: "item02", title: "Mock Transcode"), client: client, reportProgress: false).value
            #expect(session.mediaServer.active?.plan.method == .transcode)
            c.play()
            try await Self.wait(seconds: 10) { c.model.duration ?? 0 > 3 && c.model.position > 0.5 }
            let segments = mock.requests.filter { $0.path.hasPrefix("/videos/item02/") && $0.path.hasSuffix(".ts") }
            #expect(!segments.isEmpty)
            #expect(mock.requests.filter { $0.path.hasPrefix("/videos/item02/") }.allSatisfy(mock.isAuthorized))
            mock.expectNoSecretInURLs()

            await c.shutdown()
            session.finishMediaServerStream()
            c.playlist.flush(); c.library.close()
            for file in try FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil) where !file.hasDirectoryPath {
                guard file.pathExtension == "json" || file.lastPathComponent.hasPrefix("library") else { continue }
                let bytes = try Data(contentsOf: file)
                #expect(bytes.range(of: Data(MockMediaServer.token.utf8)) == nil, "\(file.lastPathComponent)")
                #expect(bytes.range(of: Data("stream.mp4".utf8)) == nil && bytes.range(of: Data("master.m3u8".utf8)) == nil, "\(file.lastPathComponent)")
            }
        } catch {
            await c.shutdown(); c.library.close()
            throw error
        }

        // mpv writes every property value, request headers included, into FLAYER_MPV_LOG_FILE.
        // With that diagnostic log on, a token-bearing stream is refused before mpv sees it.
        let log = dir.appendingPathComponent("mpv.log")
        // The log is enabled for this coordinator alone. The process environment is shared by every test
        // running at the same time (a media server request made meanwhile would be refused), so it is not touched.
        var loggedConfiguration = PlaybackCoordinatorConfiguration(softwareRendering: true, audioEnabled: false, persistHistory: false)
        loggedConfiguration.mpvLogFile = log.path
        let logged = PlaybackCoordinator(configuration: loggedConfiguration,
            playlist: PlaylistStore(fileURL: dir.appendingPathComponent("playlist-2.json")),
            library: MediaLibrary(databaseURL: dir.appendingPathComponent("library-2.sqlite")))
        let loggedSession = FlayerSession(controller: logged)
        do {
            await loggedSession.open(.init(source: .files([local]), autoplay: false, enginePreference: .mpv)).value
            #expect(logged.model.media?.sourceURL?.isFileURL == true)
            mock.configure { $0.mediaSources = MockMediaServer.directSources() }
            mock.server.clearRequests()
            await loggedSession.openMediaServerItem(.init(id: "item01", title: "Mock Movie"), client: client, reportProgress: false).value
            // The local file keeps playing, so the refusal is an OSD rather than an error card over it.
            #expect(loggedSession.currentError == nil
                    && loggedSession.ui.osd?.text == "已开启 mpv 诊断日志，为避免访问令牌写入日志，不播放需要登录的媒体服务器项目")
            #expect(loggedSession.mediaServer.active == nil && logged.model.media?.sourceURL?.isFileURL == true)
            // With nothing playing the error card carries the reason.
            logged.close()
            await loggedSession.openMediaServerItem(.init(id: "item01", title: "Mock Movie"), client: client, reportProgress: false).value
            #expect(loggedSession.currentError?.detail == "FLAYER_MPV_LOG_FILE")
            #expect(loggedSession.mediaServer.active == nil)
            #expect(!mock.requests.contains { $0.path.hasPrefix("/Videos/") })
            await logged.shutdown(); logged.library.close()
            let logText = try String(contentsOf: log, encoding: .utf8)
            #expect(!logText.isEmpty && !logText.contains(MockMediaServer.token))
        } catch {
            await logged.shutdown(); logged.library.close()
            throw error
        }
    }

    @Test(.enabled(if: enabled))
    func serverSubtitlesOutrankAnEmbeddedDefaultAndComeBackOnEveryReopen() async throws {
        _ = NSApplication.shared
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("flayer-mediaserver-native-" + UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: dir) }
        let subtitle = { (text: String) in Data("1\n00:00:00,000 --> 00:00:05,000\n\(text)\n".utf8) }
        // The file carries an English subtitle flagged default, which mpv selects on its own.
        let movie = dir.appendingPathComponent("movie.mkv"), embedded = dir.appendingPathComponent("embedded.srt")
        try subtitle("Embedded").write(to: embedded)
        try await Self.encode(["-f", "lavfi", "-i", "testsrc2=duration=6:size=160x120:rate=15", "-i", embedded.path, "-map", "0:v", "-map", "1:s",
                               "-c:v", "libx264", "-pix_fmt", "yuv420p", "-c:s", "srt", "-metadata:s:s:0", "language=eng",
                               "-disposition:s:0", "default", movie.path])
        let movieData = try Data(contentsOf: movie)
        let mock = try MockMediaServer(kind: .jellyfin)
        mock.configure {
            $0.mediaSources = MockMediaServer.directSources(container: "mkv", subtitles: [
                ["Type": "Subtitle", "Index": 2, "Codec": "subrip", "Language": "eng", "IsExternal": false, "DeliveryMethod": "Embed"],
                ["Type": "Subtitle", "Index": 3, "Codec": "subrip", "Language": "jpn", "IsExternal": true, "DeliveryMethod": "External"],
                ["Type": "Subtitle", "Index": 4, "Codec": "subrip", "Language": "chi", "IsExternal": true, "DeliveryMethod": "External"],
            ])
            $0.files["/Videos/item01/stream.mkv"] = movieData
            $0.files["/Videos/item01/ms01/Subtitles/3/Stream.srt"] = subtitle("こんにちは")
            $0.files["/Videos/item01/ms01/Subtitles/4/Stream.srt"] = subtitle("你好")
        }
        let base = try await mock.start()
        defer { mock.server.stop() }
        let (client, _) = mock.client(base: base)
        let c = PlaybackCoordinator(configuration: .init(softwareRendering: true, audioEnabled: false, persistHistory: false),
            playlist: PlaylistStore(fileURL: dir.appendingPathComponent("playlist.json")),
            library: MediaLibrary(databaseURL: dir.appendingPathComponent("library.sqlite")))
        let session = FlayerSession(controller: c)
        do {
            await session.openMediaServerItem(.init(id: "item01", title: "Mock Movie"), client: client, reportProgress: false).value
            let streamURL = try #require(session.mediaServer.active?.plan.streamURL)
            let core = try #require(c.mpv)
            func subtitles() async -> [MPVTrack] { (await core.playbackSnapshot()).tracks.filter { $0.kind == "sub" } }
            try await Self.wait(seconds: 5) { await subtitles().filter(\.external).count == 2 }
            var tracks = await subtitles()
            #expect(tracks.contains { !$0.external && $0.language == "eng" }, "\(tracks.map(\.language))")
            #expect(tracks.filter(\.selected).map(\.language) == ["chi"], "\(tracks.filter(\.selected).map(\.language))")

            // A reopen of the registered stream (the call 单曲循环 makes at the end of the file)
            // loads every server subtitle again, unselected, and the preference picks again.
            try await c.open(.init(source: .url(streamURL), startTime: 0, enginePreference: .mpv))
            try await Self.wait(seconds: 5) { await subtitles().filter(\.external).count == 2 }
            tracks = await subtitles()
            #expect(tracks.filter(\.selected).map(\.language) == ["chi"], "\(tracks.filter(\.selected).map(\.language))")
            #expect(session.mediaServer.active?.plan.streamURL == streamURL)
            #expect(mock.requests.filter { $0.path.hasPrefix("/Videos/item01/") }.allSatisfy(mock.isAuthorized))

            // A stream that fails in mpv (the server has no such file) is never reported as playing and goes;
            // 重试 asks the server for a new plan.
            mock.server.clearRequests()
            await session.openMediaServerItem(.init(id: "item09", title: "Missing"), client: client, reportProgress: true, reportInterval: 1).value
            if case .failed = c.model.phase {} else { Issue.record("Expected a failed open, got \(c.model.phase)") }
            #expect(session.mediaServer.active == nil)
            try await Task.sleep(nanoseconds: 1_500_000_000)
            #expect(!mock.requests.contains { $0.path.hasPrefix("/Sessions/Playing") })
            let plans = mock.requests.filter { $0.path.hasSuffix("/PlaybackInfo") }.count
            #expect(session.retryMediaServerItem())
            await session.mediaServer.pending?.value
            #expect(mock.requests.filter { $0.path.hasSuffix("/PlaybackInfo") }.count == plans + 1)
            #expect(mock.requests.filter { $0.path.hasPrefix("/Videos/item09/") }.allSatisfy(mock.isAuthorized))
            mock.expectNoSecretInURLs()
            await c.shutdown()
            session.finishMediaServerStream()
            c.library.close()
        } catch {
            await c.shutdown(); c.library.close()
            throw error
        }
    }

    private static func encode(_ arguments: [String]) async throws {
        let result = try await BackendProcess.run(executable: ffmpeg, arguments: ["-hide_banner", "-loglevel", "error", "-y"] + arguments)
        guard result.status == 0 else { throw MPVBackendError.invalidInput("ffmpeg fixture failed") }
    }

    private static func wait(seconds: Double, _ predicate: () async throws -> Bool) async throws {
        let deadline = ProcessInfo.processInfo.systemUptime + seconds
        while ProcessInfo.processInfo.systemUptime < deadline {
            if try await predicate() { return }
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        throw MPVBackendError.timedOut
    }

    private nonisolated static func hasDecodedPixels(_ frame: MPVSoftwareFrame) -> Bool {
        var colored = 0, sampled = 0
        for index in stride(from: 0, to: frame.rgba.count, by: 64) {
            guard index + 2 < frame.rgba.count else { break }
            sampled += 1
            if frame.rgba[index] > 12 || frame.rgba[index + 1] > 12 || frame.rgba[index + 2] > 12 { colored += 1 }
        }
        return sampled > 0 && colored > sampled / 100
    }
}
