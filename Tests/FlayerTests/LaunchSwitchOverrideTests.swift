import AppKit
import Foundation
import Testing
@testable import Flayer

/// Classic launch switches in the Flayer frontend: /title=, /user_agent=, /referer= and /headers=
/// reach the coordinator through its in-memory override table, and the action switches are applied.
/// Every header value here is a non-secret test marker.
@Suite("Launch switches reach the new frontend", .serialized)
@MainActor struct LaunchSwitchOverrideTests {
    private nonisolated static let nativeEnabled = ProcessInfo.processInfo.environment["FLAYER_NATIVE_COMMAND_ACCEPTANCE"] == "1"
    private static let agent = "FlayerLaunchTest/1", referer = "http://127.0.0.1/flayer-launch-referer"

    // MARK: Parsing

    @Test func parserRecordsExplicitTitlesAndKeepsHeaderValuesWhole() throws {
        let link = "https://example.invalid/live/a.m3u8"
        let options = CLIParser.parse(arguments: ["/title=启动标题", "/user_agent=" + Self.agent, "/referer=" + Self.referer,
                                                  "/headers=X-Flayer-Launch: marker; Cookie: flayer-fake=1; other-fake=2", link])
        let url = try #require(URL(string: link))
        #expect(options.explicitTitles[url] == "启动标题")
        let source = try #require(options.files.first)
        #expect(source.userAgent == Self.agent && source.referer == Self.referer)
        #expect(source.headers == ["X-Flayer-Launch": "marker", "Cookie": "flayer-fake=1; other-fake=2"], "A ';' inside a value does not split it")

        let titled = CLIParser.parse(arguments: ["https://example.invalid/b.m3u8\\频道"])
        #expect(titled.explicitTitles[URL(string: "https://example.invalid/b.m3u8")!] == "频道")
        #expect(CLIParser.parse(arguments: ["https://example.invalid/c.mp4"]).explicitTitles.isEmpty, "A derived name is not explicit")

        let local = CLIParser.parse(arguments: ["/user_agent=" + Self.agent, "/tmp/flayer-launch-test.mkv"])
        #expect(local.files.first?.userAgent == nil && local.files.first?.headers.isEmpty == true, "Local files get no network fields")
        let two = CLIParser.parse(arguments: ["/title=T", "/tmp/flayer-a.mkv", "/tmp/flayer-b.mkv"])
        #expect(two.explicitTitles.isEmpty, "/title= names a single item only")

        let merged = CLIParser.parse(arguments: ["/headers=X-Flayer-One: 1", "/headers=x-flayer-one: 2\\nX-Flayer-Two: 3", link])
        #expect(merged.headers == ["x-flayer-one": "2", "X-Flayer-Two": "3"], "Repeated /headers= merge; a later name wins ignoring case")
        #expect(CLIParser.parseHeaders("A: 1\r\nB: 2") == ["A": "1", "B": "2"])

        let autoplay = CLIParser.parse(arguments: ["/autoplay"])
        #expect(autoplay.autoplayRequested && autoplay.hasLaunchActions)
        #expect(!CLIParser.parse(arguments: []).autoplayRequested && !CLIParser.parse(arguments: []).hasLaunchActions)
    }

    @Test func sameAttachesAudioAndSubtitleFilesToTheMainItem() {
        let options = CLIParser.parse(arguments: ["/same", "/tmp/flayer-dub.m4a", "/tmp/flayer-main.mkv", "/tmp/flayer-cue.srt", "/tmp/flayer-next.mkv"])
        #expect(options.files.map(\.url.lastPathComponent) == ["flayer-main.mkv", "flayer-next.mkv"])
        #expect(options.audioURLs.map(\.lastPathComponent) == ["flayer-dub.m4a"])
        #expect(options.subtitleURLs.map(\.lastPathComponent) == ["flayer-cue.srt"])
        #expect(!options.directItems.contains { $0.lastPathComponent == "flayer-dub.m4a" })
    }

    // MARK: Sanitizing

    @Test func overridesDropInvalidHeadersAndCountThem() {
        let override = PlaybackSourceOverride(title: "  标题 ", userAgent: "  ", referer: Self.referer,
                                              headers: ["Bad Header": "x", "X-Flayer-Launch": "mark\u{1}er", "X-Flayer-Ok": "1",
                                                        "user-agent": "FlayerOther/1", "User-Agent": "FlayerOther/2", "Referer": "http://127.0.0.1/other"])
        #expect(override.title == "标题")
        #expect(override.userAgent == nil, "An empty /user_agent= is dropped")
        #expect(override.referer == Self.referer)
        #expect(override.headers.count == 2 && override.headers["X-Flayer-Ok"] == "1")
        #expect(override.headers.keys.filter { $0.lowercased() == "user-agent" }.count == 1, "Case duplicates collapse")
        #expect(override.headers["Referer"] == nil, "An explicit /referer= beats a Referer header")
        // Empty user agent, bad name, control character, one case duplicate.
        #expect(override.droppedHeaderCount == 4)

        let explicit = PlaybackSourceOverride(userAgent: Self.agent, headers: ["User-Agent": "FlayerOther/1", "X-Flayer-Launch": "marker"])
        #expect(explicit.headers == ["X-Flayer-Launch": "marker"] && explicit.droppedHeaderCount == 0)
        #expect(PlaybackSourceOverride().isEmpty && PlaybackSourceOverride(title: " ").isEmpty)

        let file = URL(fileURLWithPath: "/tmp/flayer-launch.mkv")
        let local = explicit.applied(to: MediaSource(url: file))
        #expect(local.userAgent == nil && local.headers.isEmpty, "Network fields never apply to files")
        var playlistEntry = MediaSource(url: URL(string: "https://example.invalid/a.m3u8")!, kind: .url)
        playlistEntry.headers = ["user-agent": "FlayerOther/1", "X-Flayer-Entry": "1"]
        let remote = explicit.applied(to: playlistEntry)
        #expect(remote.userAgent == Self.agent && remote.headers == ["X-Flayer-Entry": "1", "X-Flayer-Launch": "marker"])
    }

    @Test func plainLaunchesClearEarlierOverrides() throws {
        let link = "https://example.invalid/d.mp4"
        let url = try #require(URL(string: link))
        #expect(CLIParser.parse(arguments: ["/referer=" + Self.referer, link]).sourceOverrides[url]?.referer == Self.referer)
        #expect(CLIParser.parse(arguments: [link]).sourceOverrides[url]?.isEmpty == true, "An empty entry removes the old one")
    }

    @Test func ffmpegNeverReceivesCustomRequestHeaders() throws {
        var source = MediaSource(url: URL(string: "https://example.invalid/e.mkv")!, kind: .url)
        source.userAgent = Self.agent
        #expect(try FFmpegTranscoder.requestHeaders(source).contains("User-Agent: " + Self.agent))
        source.headers = ["X-Flayer-Launch": "marker"]
        #expect(throws: FFmpegTranscoder.TranscodeError.self) { try FFmpegTranscoder.requestHeaders(source) }
    }

    // MARK: Forwarding

    @Test func forwardedLaunchesKeepSwitchesAndActionOnlyLaunchesArrive() throws {
        let coordinator = InstanceCoordinator.shared
        let previous = coordinator.openHandler, previousDirectory = coordinator.forwardDirectory
        defer { coordinator.openHandler = previous; coordinator.forwardDirectory = previousDirectory }
        let folder = try temporaryFolder("Flayer-launch-forward-")
        defer { try? FileManager.default.removeItem(at: folder) }
        coordinator.forwardDirectory = folder.appendingPathComponent("forward", isDirectory: true)
        var received: [LaunchOptions] = []
        coordinator.openHandler = { received.append($0) }
        let link = URL(string: "https://example.invalid/a.mp4")!
        coordinator.receive(["arguments": ["/title=T", "/referer=http://127.0.0.1/r", link.absoluteString], "directory": folder.path]) { _ in }
        #expect(received.last?.explicitTitles[link] == "T" && received.last?.files.first?.referer == "http://127.0.0.1/r")
        coordinator.receive(["arguments": ["/urldlg"], "directory": folder.path]) { _ in }
        #expect(received.count == 2 && received.last?.showURLDialog == true, "An action-only launch is forwarded")

        // Plain command lines are broadcast as before; ones with request headers only by id.
        let plain = try #require(coordinator.forwardUserInfo(arguments: [link.absoluteString], directory: folder.path, urls: [link]))
        #expect(plain["arguments"] as? [String] == [link.absoluteString])
        let arguments = ["/headers=X-Flayer-Launch: marker", link.absoluteString]
        let userInfo = try #require(coordinator.forwardUserInfo(arguments: arguments, directory: folder.path, urls: [link]))
        #expect(Array(userInfo.keys) == ["forward"] && !String(describing: userInfo).contains("marker"))
        let id = try #require(userInfo["forward"] as? String)
        let payload = coordinator.forwardDirectory.appendingPathComponent(id + ".json")
        #expect(try FileManager.default.attributesOfItem(atPath: payload.path)[.posixPermissions] as? Int == 0o600)
        #expect(try FileManager.default.attributesOfItem(atPath: coordinator.forwardDirectory.path)[.posixPermissions] as? Int == 0o700)
        coordinator.receive(userInfo) { _ in }
        #expect(received.count == 3 && received.last?.files.first?.headers == ["X-Flayer-Launch": "marker"])
        #expect(!FileManager.default.fileExists(atPath: payload.path), "The hand-over file is consumed")
        coordinator.receive(userInfo) { _ in }
        #expect(received.count == 3, "An id is good for one launch only")

        // Old or readable-by-others files and odd ids are refused (and removed).
        let stale = try #require(coordinator.forwardUserInfo(arguments: arguments, directory: folder.path, urls: [link]))
        let stalePath = coordinator.forwardDirectory.appendingPathComponent((stale["forward"] as? String ?? "") + ".json").path
        try FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(-60)], ofItemAtPath: stalePath)
        coordinator.receive(stale) { _ in }
        let open = try #require(coordinator.forwardUserInfo(arguments: arguments, directory: folder.path, urls: [link]))
        let openPath = coordinator.forwardDirectory.appendingPathComponent((open["forward"] as? String ?? "") + ".json").path
        try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: openPath)
        coordinator.receive(open) { _ in }
        coordinator.receive(["forward": "../instance"]) { _ in }
        #expect(received.count == 3)
        #expect(!FileManager.default.fileExists(atPath: stalePath) && !FileManager.default.fileExists(atPath: openPath))
    }

    @Test func forwardedLaunchesOpenOnlyInTheAddressedInstance() throws {
        let coordinator = InstanceCoordinator.shared
        let previous = coordinator.openHandler, previousDirectory = coordinator.forwardDirectory
        defer { coordinator.openHandler = previous; coordinator.forwardDirectory = previousDirectory }
        let folder = try temporaryFolder("Flayer-launch-target-")
        defer { try? FileManager.default.removeItem(at: folder) }
        coordinator.forwardDirectory = folder.appendingPathComponent("forward", isDirectory: true)
        var received: [LaunchOptions] = []
        coordinator.openHandler = { received.append($0) }
        let link = URL(string: "https://example.invalid/a.mp4")!
        let elsewhere = getpid() &+ 1

        let other = try #require(coordinator.forwardUserInfo(arguments: [link.absoluteString], directory: folder.path, urls: [link], target: elsewhere))
        #expect(other["target"] as? Int == Int(elsewhere))
        coordinator.receive(other) { _ in Issue.record("The classic player must not open it either") }
        #expect(received.isEmpty, "Another instance (/new, or single-instance off) ignores a launch addressed to the lock owner")
        coordinator.receive(try #require(coordinator.forwardUserInfo(arguments: [link.absoluteString], directory: folder.path, urls: [link], target: getpid()))) { _ in }
        #expect(received.count == 1)

        // A hand-over file addressed elsewhere is left for its instance to read.
        let arguments = ["/headers=X-Flayer-Launch: marker", link.absoluteString]
        let hidden = try #require(coordinator.forwardUserInfo(arguments: arguments, directory: folder.path, urls: [link], target: elsewhere))
        #expect(Set(hidden.keys) == ["forward", "target"] && !String(describing: hidden).contains("marker"))
        let payload = coordinator.forwardDirectory.appendingPathComponent((hidden["forward"] as? String ?? "") + ".json")
        coordinator.receive(hidden) { _ in }
        #expect(received.count == 1 && FileManager.default.fileExists(atPath: payload.path))

        // Payloads can carry cookies: the folder stays out of backups, and the lock owner starting
        // or quitting removes what nobody can read any more.
        #expect(try coordinator.forwardDirectory.resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup == true)
        coordinator.removeForwardPayloads()
        #expect(!FileManager.default.fileExists(atPath: payload.path))
    }

    /// The lock owner removes hand-over files when it starts (before naming itself in the lock, so
    /// a launch forwarded to it afterwards survives) and synchronously when it releases the lock at quit.
    @Test func theLockOwnerRemovesHandOverFilesWhenStartingAndQuitting() throws {
        let coordinator = InstanceCoordinator.shared
        let previousLock = coordinator.lockURL, previousDirectory = coordinator.forwardDirectory
        defer { coordinator.lockURL = previousLock; coordinator.forwardDirectory = previousDirectory }
        let folder = try temporaryFolder("Flayer-launch-lock-")
        defer { try? FileManager.default.removeItem(at: folder) }
        coordinator.lockURL = folder.appendingPathComponent("instance.lock")
        coordinator.forwardDirectory = folder.appendingPathComponent("forward", isDirectory: true)
        let link = URL(string: "https://example.invalid/a.mp4")!, arguments = ["/headers=X-Flayer-Launch: marker", link.absoluteString]
        func payload() throws -> String {
            let userInfo = try #require(coordinator.forwardUserInfo(arguments: arguments, directory: folder.path, urls: [link]))
            return coordinator.forwardDirectory.appendingPathComponent((userInfo["forward"] as? String ?? "") + ".json").path
        }
        let left = try payload()
        #expect(coordinator.acquire(singleInstance: true))
        #expect(!FileManager.default.fileExists(atPath: left), "Only the previous owner could have read it")
        #expect(try String(contentsOf: coordinator.lockURL, encoding: .utf8) == "\(getpid())")
        let pending = try payload()
        coordinator.release()
        #expect(!FileManager.default.fileExists(atPath: pending), "Removed before release returns, as AppKit exits right after")
        #expect(!FileManager.default.fileExists(atPath: coordinator.lockURL.path))
    }

    // MARK: Titles and launch actions without mpv

    @Test func launchTitleNamesAStillImageAndItsPlaylistItem() async throws {
        _ = NSApplication.shared
        let (c, session, folder) = try makeCoordinator()
        defer { try? FileManager.default.removeItem(at: folder) }
        let image = try writeImage(in: folder)
        #expect(session.openLaunchFiles(CLIParser.parse(arguments: ["/title=图片标题", image.path])))
        try await wait { c.model.media != nil }
        #expect(c.model.media?.title == "图片标题")
        #expect(c.playlist.items.first { $0.url.standardizedFileURL == image.standardizedFileURL }?.displayTitle == "图片标题")
        await c.shutdown(); c.library.close()
    }

    @Test func actionSwitchesRunTheMatchingCommands() async throws {
        _ = NSApplication.shared
        let (c, session, folder) = try makeCoordinator()
        defer { try? FileManager.default.removeItem(at: folder) }
        var commands: [String] = []
        let original = c.commandHandler
        c.commandHandler = { commands.append($0.rawValue); return true }
        session.applyLaunchActions(CLIParser.parse(arguments: ["/cap"]), openedMedia: false)
        session.applyLaunchActions(CLIParser.parse(arguments: ["/cam"]), openedMedia: false)
        session.applyLaunchActions(CLIParser.parse(arguments: ["/cam"]), openedMedia: true)
        #expect(commands == ["flayer.menu.101_0_1_7", "flayer.menu.101_0_1_8"], "Capture devices open only when the launch named nothing")
        c.commandHandler = original
        session.applyLaunchActions(CLIParser.parse(arguments: ["/urldlg", "/dvd"]), openedMedia: true)
        #expect(session.ui.overlay == .none, "No dialog over media the launch opened")
        #expect(session.ui.osd?.text.contains("DVD") == true)
        session.applyLaunchActions(CLIParser.parse(arguments: ["config=Flayer Test Preset"]), openedMedia: true)
        #expect(session.ui.osd?.text.contains("配置预设") == true)

        // /autoplay reopens the last played item.
        let image = try writeImage(in: folder)
        c.library.noteOpened(source: MediaSource(url: image))
        session.applyLaunchActions(CLIParser.parse(arguments: ["/autoplay"]), openedMedia: false)
        try await wait { c.model.media != nil }
        #expect(c.model.media?.sourceURL?.resolvingSymlinksInPath() == image.resolvingSymlinksInPath())
        await c.shutdown(); c.library.close()
    }

    @Test func reopeningTheLastItemYieldsToActionSwitches() async throws {
        _ = NSApplication.shared
        let (c, session, folder) = try makeCoordinator()
        defer { try? FileManager.default.removeItem(at: folder) }
        let image = try writeImage(in: folder)
        c.library.noteOpened(source: MediaSource(url: image))
        var commands: [String] = []
        let original = c.commandHandler
        c.commandHandler = { commands.append($0.rawValue); return true }
        session.applyLaunchActions(CLIParser.parse(arguments: ["/cap"]), openedMedia: false, reopeningLast: true)
        #expect(commands == ["flayer.menu.101_0_1_7"], "/cap still opens the capture device")
        session.applyLaunchActions(CLIParser.parse(arguments: ["/urldlg"]), openedMedia: false, reopeningLast: true)
        #expect(session.ui.overlay == .openURL, "/urldlg still asks for a link")
        c.commandHandler = original
        #expect(c.lastOpenRequest == nil && c.generation == 0, "The last item did not open over the switches")
        session.ui.overlay = .none
        session.applyLaunchActions(CLIParser.parse(arguments: ["/urldlg"]), openedMedia: true, reopeningLast: true)
        #expect(session.ui.overlay == .none && c.lastOpenRequest == nil, "Nothing reopens over media the launch opened")

        // A launch without such switches (a notice-only one included) reopens the last item.
        session.applyLaunchActions(CLIParser.parse(arguments: ["config=Flayer Test Preset"]), openedMedia: false, reopeningLast: true)
        try await wait { c.model.media != nil }
        #expect(c.model.media?.sourceURL?.resolvingSymlinksInPath() == image.resolvingSymlinksInPath())
        await c.shutdown(); c.library.close()
    }

    @Test func addingLinksThePlaylistCannotKeepSaysSo() async throws {
        _ = NSApplication.shared
        let (c, session, folder) = try makeCoordinator()
        defer { try? FileManager.default.removeItem(at: folder) }
        let image = try writeImage(in: folder)
        let link = "https://example.invalid/flayer-add.mp4"
        #expect(session.openLaunchFiles(CLIParser.parse(arguments: ["/add", link])))
        try await wait { session.ui.osd != nil }
        #expect(session.ui.osd?.text == "这些网络地址不能加入播放列表，没有添加任何项目")
        #expect(c.playlist.items.isEmpty)
        #expect(session.openLaunchFiles(CLIParser.parse(arguments: ["/add", image.path, link])))
        try await wait { session.ui.osd?.text.hasPrefix("已添加") == true }
        #expect(session.ui.osd?.text == "已添加 1 项到播放列表，1 个网络地址未加入")
        #expect(c.playlist.items.count == 1)
        await c.shutdown(); c.library.close()
    }

    @Test func launchAudioOpensOnMPVAndReportsFailures() async throws {
        _ = NSApplication.shared
        let (c, session, folder) = try makeCoordinator()
        defer { try? FileManager.default.removeItem(at: folder) }
        let image = try writeImage(in: folder)
        let missing = folder.appendingPathComponent("missing dub.m4a")
        #expect(session.openLaunchFiles(CLIParser.parse(arguments: ["/aud=" + missing.path, image.path])))
        try await wait { c.model.media != nil }
        #expect(c.lastOpenRequest?.enginePreference == .mpv, "External audio needs the engine that adds audio tracks")
        try await wait { session.ui.osd?.text.hasPrefix("音轨加载失败") == true }
        #expect(session.openLaunchFiles(CLIParser.parse(arguments: [image.path])))
        try await wait { c.lastOpenRequest?.enginePreference == nil }
        await c.shutdown(); c.library.close()
    }

    // MARK: Real mpv against a loopback server that enforces the headers

    @Test(.enabled(if: nativeEnabled)) func networkSwitchesReachMPVOnEveryOpenPath() async throws {
        let (c, session, folder) = try makeCoordinator()
        defer { try? FileManager.default.removeItem(at: folder) }
        let movie = folder.appendingPathComponent("01 launch fixture.mp4")
        let ffmpeg = try #require(BackendToolLocator.executable("ffmpeg"))
        let made = try await BackendProcess.run(executable: ffmpeg, arguments: ["-v", "error", "-f", "lavfi", "-i", "testsrc2=duration=4:size=160x120:rate=20",
                                                                                 "-c:v", "libx264", "-preset", "ultrafast", "-movflags", "+faststart", movie.path])
        try #require(made.status == 0)
        let server = try await protectedHTTPServer(in: folder, movie: movie)
        defer { if server.process.isRunning { server.process.terminate() }; server.process.waitUntilExit() }
        let link = "http://127.0.0.1:\(server.port)/protected.mp4"
        let url = try #require(URL(string: link))
        let switches = ["/title=启动标题", "/user_agent=" + Self.agent, "/referer=" + Self.referer, "/headers=X-Flayer-Launch: marker"]
        func failed() -> Bool { if case .failed = c.model.phase { return true }; return false }
        // A failed open keeps its phase and engine snapshot until the next open starts, so each wait
        // also requires a newer generation than the one before the open was requested.
        func playing(_ target: URL, after start: UInt64) -> Bool {
            guard c.generation != start, c.model.media?.sourceURL == target else { return false }
            switch c.model.phase { case .playing, .paused, .buffering, .ended: return true; default: return false }
        }
        func expectProtectedHeaders() async throws {
            let core = try #require(c.mpv)
            #expect(try await core.propertyString("user-agent") == Self.agent)
            #expect(try await core.propertyString("referrer") == Self.referer)
            #expect(try await core.propertyString("http-header-fields")?.contains("X-Flayer-Launch") == true)
        }
        do {
            // Negative control: the fixture really refuses a request without the headers.
            await #expect(throws: (any Error).self) { try await c.open(.init(source: .url(url), autoplay: false, enginePreference: .mpv)) }
            #expect(failed())

            var start = c.generation
            #expect(session.openLaunchFiles(CLIParser.parse(arguments: switches + [link])))
            try await wait { playing(url, after: start) }
            #expect(c.model.media?.title == "启动标题")
            try await expectProtectedHeaders()

            // Reopening by URL keeps them: retry after a close, and an engine switch.
            c.close()
            start = c.generation
            session.retryLastOpen()
            try await wait { playing(url, after: start) }
            #expect(c.model.media?.title == "启动标题")
            try await c.switchEngine(.mpv)
            #expect(c.model.media?.title == "启动标题")
            try await expectProtectedHeaders()

            // A later plain launch of the same URL does not reuse them.
            start = c.generation
            #expect(session.openLaunchFiles(CLIParser.parse(arguments: [link])))
            try await wait { c.generation != start && failed() }
            let plain = try #require(c.mpv)
            #expect(try await plain.propertyString("user-agent") != Self.agent)
            #expect(try await plain.propertyString("http-header-fields")?.contains("X-Flayer-Launch") != true)

            // A launch forwarded from a second instance, through the private hand-over file.
            let instances = InstanceCoordinator.shared
            let previous = instances.openHandler, previousDirectory = instances.forwardDirectory
            defer { instances.openHandler = previous; instances.forwardDirectory = previousDirectory }
            instances.forwardDirectory = folder.appendingPathComponent("forward", isDirectory: true)
            instances.openHandler = { session.applyLaunchActions($0, openedMedia: session.openLaunchFiles($0)) }
            let userInfo = try #require(instances.forwardUserInfo(arguments: switches + [link], directory: folder.path, urls: [url]))
            start = c.generation
            instances.receive(userInfo) { _ in Issue.record("The Flayer handler takes forwarded launches") }
            try await wait { playing(url, after: start) }
            #expect(c.model.media?.title == "启动标题")
            try await expectProtectedHeaders()

            // A local file: its title shows on the mpv path and no request header follows it.
            start = c.generation
            #expect(session.openLaunchFiles(CLIParser.parse(arguments: ["/title=本地标题", movie.path])))
            try await wait { c.generation != start && c.model.media?.sourceURL?.isFileURL == true }
            #expect(c.model.media?.title == "本地标题")
            let core = try #require(c.mpv)
            #expect(try await core.propertyString("referrer") == "")
            #expect(try await core.propertyString("http-header-fields")?.contains("X-Flayer-Launch") != true)
            await c.shutdown(); c.library.close()
        } catch { await c.shutdown(); c.library.close(); throw error }
    }

    // MARK: Fixtures

    private func temporaryFolder(_ prefix: String) throws -> URL {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(prefix + UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        return folder
    }

    private func makeCoordinator() throws -> (PlaybackCoordinator, FlayerSession, URL) {
        let folder = try temporaryFolder("Flayer-launch-")
        let c = PlaybackCoordinator(configuration: .init(softwareRendering: true, audioEnabled: false, persistHistory: false),
            playlist: PlaylistStore(fileURL: folder.appendingPathComponent("playlist.json")),
            library: MediaLibrary(databaseURL: folder.appendingPathComponent("library.sqlite")))
        return (c, FlayerSession(controller: c), folder)
    }

    private func writeImage(in folder: URL) throws -> URL {
        let url = folder.appendingPathComponent("still.png")
        let bitmap = try #require(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 4, pixelsHigh: 4, bitsPerSample: 8, samplesPerPixel: 4,
                                                   hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0))
        try #require(bitmap.representation(using: .png, properties: [:])).write(to: url)
        return url
    }

    private func wait(_ condition: () -> Bool) async throws {
        for _ in 0..<2000 { if condition() { return }; try await Task.sleep(nanoseconds: 10_000_000) }
        throw FlayerError(category: .timeout, message: "Launch switch test timed out")
    }

    /// A loopback-only fixture that answers 403 unless the launch markers arrive. It logs nothing.
    private func protectedHTTPServer(in folder: URL, movie: URL) async throws -> (process: Process, port: Int) {
        let script = folder.appendingPathComponent("02 protected HTTP fixture.py")
        let portFile = folder.appendingPathComponent("03 ephemeral port.txt")
        let source = #"""
        import http.server, pathlib, re, sys
        media = pathlib.Path(sys.argv[1]).read_bytes()
        expected = {'User-Agent': sys.argv[3], 'Referer': sys.argv[4], 'X-Flayer-Launch': 'marker'}
        class Handler(http.server.BaseHTTPRequestHandler):
            def log_message(self, *_): pass
            def do_GET(self):
                if any(self.headers.get(name) != value for name, value in expected.items()):
                    self.send_response(403); self.send_header('Content-Length', '0'); self.end_headers(); return
                start, end = 0, len(media) - 1
                match = re.fullmatch(r'bytes=(\d+)-(\d*)', self.headers.get('Range', ''))
                if match:
                    start = int(match.group(1))
                    if match.group(2): end = min(end, int(match.group(2)))
                if start >= len(media) or end < start:
                    self.send_response(416); self.end_headers(); return
                self.send_response(206 if match else 200)
                self.send_header('Content-Type', 'video/mp4')
                self.send_header('Accept-Ranges', 'bytes')
                self.send_header('Content-Length', str(end-start+1))
                if match: self.send_header('Content-Range', f'bytes {start}-{end}/{len(media)}')
                self.end_headers()
                try: self.wfile.write(media[start:end+1])
                except (BrokenPipeError, ConnectionResetError): pass
        server = http.server.ThreadingHTTPServer(('127.0.0.1', 0), Handler)
        # The port file appears only once it is complete: the test waits for the file, then reads it.
        ready = pathlib.Path(sys.argv[2]); pending = ready.with_name(ready.name + '.part')
        pending.write_text(str(server.server_port)); pending.replace(ready)
        server.serve_forever()
        """#
        try source.write(to: script, atomically: true, encoding: .utf8)
        let process = Process(); process.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
        process.arguments = ["-B", script.path, movie.path, portFile.path, Self.agent, Self.referer]
        process.standardOutput = FileHandle.nullDevice; process.standardError = FileHandle.nullDevice
        try process.run()
        do {
            try await wait { !process.isRunning || FileManager.default.fileExists(atPath: portFile.path) }
            try #require(process.isRunning)
            let port = try #require(Int(try String(contentsOf: portFile, encoding: .utf8)))
            return (process, port)
        } catch { if process.isRunning { process.terminate() }; process.waitUntilExit(); throw error }
    }
}
