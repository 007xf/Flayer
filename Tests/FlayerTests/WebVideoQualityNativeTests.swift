import AppKit
import Foundation
import Testing
@testable import Flayer

/// Real libmpv acceptance for the web video quality menu. Opt-in with
/// FLAYER_NATIVE_COMMAND_ACCEPTANCE=1: renditions of one clip are encoded locally with
/// ffmpeg (required: a missing ffmpeg fails the suite) and served by a fixture site adapter
/// as a non-live web video, so nothing touches the network; audio output is off (the system
/// engine plays muted). FLAYER_WEB_QUALITY_URL additionally plays a public video page
/// (silently) and switches it to a lower quality.
@Suite("Web video quality switching (real mpv)", .serialized)
@MainActor struct WebVideoQualityNativeTests {
    private nonisolated static let environment = ProcessInfo.processInfo.environment
    private nonisolated static let libmpv = MPVBackend.defaultLibraryCandidates.contains { FileManager.default.fileExists(atPath: $0) }
    private nonisolated static let enabled = environment["FLAYER_NATIVE_COMMAND_ACCEPTANCE"] == "1" && libmpv
    private nonisolated static let publicPage = environment["FLAYER_WEB_QUALITY_URL"].flatMap { URL(string: $0) }

    private typealias Fixture = WebQualityRenditionFiles

    /// 720p and 360p with muxed audio, 480p as video plus a separate audio file (a DASH pair),
    /// a "240p" file that is not a video at all, a subtitle and an audio file a user could add.
    /// `severalAudioTracks` makes 720p and 360p Matroska files with three titled tracks: English,
    /// Japanese and a Japanese commentary, in another order on 360p. mpv keeps the number of a
    /// track chosen before and may prefer its language, so on 360p neither the number, the first
    /// track nor the first Japanese track is the commentary: only language and title find it.
    private static func fixture(severalAudioTracks: Bool = false) async throws -> Fixture {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("Flayer-web-quality-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        func picture(_ size: String) -> [String] { ["-f", "lavfi", "-i", "testsrc2=s=\(size):r=24:d=30"] }
        func tone(_ frequency: Int) -> [String] { ["-f", "lavfi", "-i", "sine=frequency=\(frequency):duration=30"] }
        // A keyframe every 10 s: a resume that lands on a keyframe instead of the exact time moves by seconds.
        let video = ["-c:v", "libx264", "-preset", "ultrafast", "-pix_fmt", "yuv420p", "-g", "240"]
        let audio = ["-c:a", "aac", "-b:a", "64k", "-shortest"]
        func muxed(_ tracks: [(language: String, title: String)]) -> [String] {
            guard severalAudioTracks else { return tone(440) }
            return tone(440) + tone(880) + tone(660) + ["-map", "0:v", "-map", "1:a", "-map", "2:a", "-map", "3:a"]
                + tracks.enumerated().flatMap { index, track in
                    ["-metadata:s:a:\(index)", "language=" + track.language, "-metadata:s:a:\(index)", "title=" + track.title]
                }
        }
        let muxedExtension = severalAudioTracks ? "mkv" : "mp4"
        let fixture = Fixture(folder: folder, r720: folder.appendingPathComponent("01 720p." + muxedExtension), r480: folder.appendingPathComponent("02 480p video.mp4"),
                              r480Audio: folder.appendingPathComponent("03 480p audio.m4a"), r360: folder.appendingPathComponent("04 360p." + muxedExtension),
                              broken: folder.appendingPathComponent("05 240p.mp4"), subtitle: folder.appendingPathComponent("06 subtitle.srt"),
                              commentary: folder.appendingPathComponent("07 commentary.m4a"))
        try await encode(picture("1280x720") + muxed([("eng", "Stereo"), ("jpn", "Stereo"), ("jpn", "Commentary")]) + video + audio, to: fixture.r720)
        try await encode(picture("854x480") + video + ["-an"], to: fixture.r480)
        try await encode(tone(440) + audio, to: fixture.r480Audio)
        try await encode(picture("640x360") + muxed([("jpn", "Stereo"), ("jpn", "Commentary"), ("eng", "Stereo")]) + video + audio, to: fixture.r360)
        try await encode(tone(660) + audio, to: fixture.commentary)
        try Data("not a video".utf8).write(to: fixture.broken)
        try Data("1\n00:00:00,000 --> 00:00:30,000\nQuality fixture\n".utf8).write(to: fixture.subtitle)
        return fixture
    }

    /// `leases`: every resolution of the page lists the files of a new lease (see `RenditionLeases`).
    private static func renditions(_ fixture: Fixture, expires: Bool, leases: RenditionLeases? = nil) -> @Sendable () -> [LiveStreamCandidate] {
        let files = fixture
        return { items(leases?.next() ?? files, expiresAt: expires ? Date().addingTimeInterval(20) : nil) }
    }

    /// The renditions a fixture page lists for `f`: 720p, 480p (video plus separate audio), 360p and the broken "240p".
    /// `topPair` adds a 1080p picture paired with the 480p audio file, which the resolver ranks first, as
    /// YouTube's top rendition is a picture whose audio is a separate stream.
    private nonisolated static func items(_ f: Fixture, expiresAt expiry: Date?, topPair: URL? = nil) -> [LiveStreamCandidate] {
        func item(_ id: String, _ url: URL, height: Int, audio: URL? = nil) -> LiveStreamCandidate {
            LiveStreamCandidate(id: "fixture.\(id).local", variantID: "fixture.\(id)", label: "\(height)p", url: url, audioURL: audio,
                                codec: "avc", transport: .http, container: "mp4", lineID: "local", expiresAt: expiry,
                                height: height, framesPerSecond: 24)
        }
        return (topPair.map { [item("1080", $0, height: 1080, audio: f.r480Audio)] } ?? [])
            + [item("720", f.r720, height: 720), item("480", f.r480, height: 480, audio: f.r480Audio),
               item("360", f.r360, height: 360), item("240", f.broken, height: 240)]
    }

    /// A 1080p picture without audio in the fixture's folder (see `items(_:expiresAt:topPair:)`).
    private static func topPairVideo(_ fixture: Fixture) async throws -> URL {
        let file = fixture.folder.appendingPathComponent("09 1080p video.mp4")
        try await encode(["-f", "lavfi", "-i", "testsrc2=s=1920x1080:r=24:d=30", "-c:v", "libx264", "-preset", "ultrafast",
                          "-pix_fmt", "yuv420p", "-g", "240", "-an"], to: file)
        return file
    }

    @Test(.enabled(if: enabled), .timeLimit(.minutes(4)))
    func switchingKeepsPositionStateAndChoicesAndFallsBack() async throws {
        let fixture = try await Self.fixture()
        defer { try? FileManager.default.removeItem(at: fixture.folder) }
        let pageA = QualityFixtureAdapter(host: "videos-a.example.com", renditions: Self.renditions(fixture, expires: false))
        let leasesB = RenditionLeases(fixture, name: "videos-b lease")
        let pageB = QualityFixtureAdapter(host: "videos-b.example.com", renditions: Self.renditions(fixture, expires: true, leases: leasesB))
        let c = Self.coordinator(fixture.folder)
        c.liveResolver = NativeLiveResolver(registry: LiveSiteRegistry(adapters: [pageA, pageB]), session: c.liveHTTPSession)
        let service = Self.service(c)
        let messages = MessageLog(c)
        let gate = Gate()
        defer { gate.release(); c.webQualityWillRestore = nil; service.cancel(); c.close() }
        let first = URL(string: "https://videos-a.example.com/watch/1")!

        // 网页视频默认清晰度 500p is not offered: the nearest lower (480p, a separate-audio pair) starts.
        c.setWebVideoQualityDefault(.resolution(height: 500, framesPerSecond: nil))
        try await c.open(.init(source: .url(first), autoplay: false, enginePreference: .mpv))
        try await Self.until { c.model.media?.height == 480 && c.model.phase == .paused }
        #expect(c.model.live == nil && c.model.media?.isLive == false, "A web video is not a live room")
        #expect(c.webQuality.entries.map(\.label) == ["720p", "480p", "360p", "240p"] && c.webQuality.isAvailable)
        #expect(c.webQuality.playingEntryID == "480p" && c.webQuality.selectedEntryID == "480p")
        #expect(Self.selected(c, .audio)?.isExternal == true, "The separate audio track is attached")

        // Paused switch: same position, still paused, speed, volume and the external subtitle kept.
        try await c.addExternalTrack(fixture.subtitle, kind: .subtitle)
        c.setRate(1.5); c.setVolume(0.6)
        c.seek(.absolute(6))
        try await Self.until { c.model.rate == 1.5 && abs(c.model.volume - 0.6) < 0.001 && abs(c.model.position - 6) < 0.2
            && Self.selected(c, .subtitle)?.isExternal == true }
        let pausedAt = c.model.position
        try await c.selectWebQuality("720p")
        try await Self.until { c.model.media?.height == 720 }
        #expect(abs(c.model.position - pausedAt) < 0.5, "Position \(c.model.position) after switching at \(pausedAt)")
        #expect(c.model.phase == .paused)
        #expect(c.model.rate == 1.5 && abs(c.model.volume - 0.6) < 0.001)
        #expect(try await Self.nativeSelected(c, "sub")?.externalFilename == fixture.subtitle.path, "The external subtitle is loaded and selected again")
        try await Self.until { Self.selected(c, .subtitle)?.isExternal == true }
        #expect(c.webQuality.playingEntryID == "720p" && c.webQuality.selectedEntryID == "720p" && !c.webQuality.isSwitching)
        try await Self.until { messages.values.contains("清晰度：720p") }

        // Playing switch to the separate-audio pair: keeps playing near the same position.
        c.play()
        try await Self.until { c.model.phase == .playing && c.model.position > pausedAt + 0.5 }
        let playingAt = c.model.position
        try await c.selectWebQuality("480p")
        try await Self.until { c.model.media?.height == 480 && c.model.phase == .playing }
        #expect(c.model.position >= playingAt - 0.5 && c.model.position < playingAt + 4, "Position \(c.model.position) after switching at \(playingAt)")
        #expect(try await Self.nativeSelected(c, "audio")?.external == true, "The rendition's separate audio is attached")
        #expect(try await Self.nativeSelected(c, "sub")?.externalFilename == fixture.subtitle.path)
        try await Self.until { Self.selected(c, .audio)?.isExternal == true && Self.selected(c, .subtitle)?.isExternal == true }
        #expect(c.model.rate == 1.5)

        // A rendition that does not play: the previous one comes back where it was, and the error says so.
        let failingAt = c.model.position
        do {
            try await c.selectWebQuality("240p")
            Issue.record("Switching to a file that is not a video must fail")
        } catch let error as FlayerError {
            #expect(error.message == "无法切换到 240p，已恢复 480p", "\(error.message)")
        }
        try await Self.until { c.model.media?.height == 480 && c.model.phase == .playing }
        #expect(c.model.position >= failingAt - 0.5 && c.model.position < failingAt + 6)
        #expect(c.webQuality.playingEntryID == "480p" && c.webQuality.selectedEntryID == "480p" && !c.webQuality.isSwitching)
        #expect(try await Self.nativeSelected(c, "sub")?.externalFilename == fixture.subtitle.path)
        #expect(try await Self.nativeSelected(c, "audio")?.external == true)

        // Two picks in quick succession: the later one wins; the earlier one stops without a fallback.
        // Yielding (rather than sleeping) starts the first switch and stops at its first suspension.
        let superseded = Task { @MainActor in try await c.selectWebQuality("720p") }
        for _ in 0..<1000 where !c.webQuality.isSwitching { await Task.yield() }
        #expect(c.webQuality.isSwitching)
        try await c.selectWebQuality("360p")
        await #expect(throws: CancellationError.self, "The earlier switch is superseded, not failed") { try await superseded.value }
        try await Self.until { c.model.media?.height == 360 && c.model.phase == .playing }
        #expect(c.webQuality.playingEntryID == "360p" && c.webQuality.selectedEntryID == "360p")
        #expect(try await Self.nativeSelected(c, "sub")?.externalFilename == fixture.subtitle.path)

        // Picking what played before while a switch is replacing it reloads it, with the same subtitle.
        // The gate holds the 720p switch once it has handed its stream to mpv.
        c.webQualityWillRestore = { await gate.hold() }
        let interrupted = Task { @MainActor in try await c.selectWebQuality("720p") }
        try await Self.until { gate.isHeld }
        #expect((try? await c.mpv?.propertyString("path")) == fixture.r720.path, "mpv has the 720p stream")
        #expect(c.webQuality.isSwitching, "720p is replacing 360p")
        try await c.selectWebQuality("360p")
        gate.release(); c.webQualityWillRestore = nil
        await #expect(throws: CancellationError.self) { try await interrupted.value }
        try await Self.until { c.model.media?.height == 360 && c.model.phase == .playing }
        #expect(try await Self.nativeSelected(c, "sub")?.externalFilename == fixture.subtitle.path)
        #expect(c.webQuality.playingEntryID == "360p" && !c.webQuality.isSwitching)

        // The next web video prefers the quality picked in this run over the default; its signed
        // addresses expire within a minute, so a switch resolves the page again first.
        try await c.open(.init(source: .url(URL(string: "https://videos-b.example.com/watch/2")!), autoplay: true, enginePreference: .mpv))
        try await Self.until { c.model.media?.height == 360 && c.model.phase == .playing }
        #expect(c.webQuality.selectedEntryID == "360p" && pageB.fetchCount == 1)
        try await c.selectWebQuality("720p")
        try await Self.until { c.model.media?.height == 720 && c.model.phase == .playing }
        #expect(pageB.fetchCount == 2, "The expiring address was resolved again before the switch")
        #expect((try? await c.mpv?.propertyString("path")) == leasesB.file(fixture.r720, lease: 2).path, "The 720p address of the fresh resolution")

        // The lease 720p plays from runs out (its files go away). A switch resolves the page again; when
        // the new rendition fails, the fallback is 720p at its address in the fresh resolution.
        try FileManager.default.removeItem(at: leasesB.folder(2))
        do {
            try await c.selectWebQuality("240p")
            Issue.record("Switching to a file that is not a video must fail")
        } catch let error as FlayerError {
            #expect(error.message == "无法切换到 240p，已恢复 720p", "\(error.message)")
        }
        #expect(pageB.fetchCount == 3)
        try await Self.until { c.model.media?.height == 720 && c.model.phase == .playing }
        #expect((try? await c.mpv?.propertyString("path")) == leasesB.file(fixture.r720, lease: 3).path, "Restored from the fresh lease")
        #expect(c.webQuality.playingEntryID == "720p" && c.webQuality.selectedEntryID == "720p" && !c.webQuality.isSwitching)

        // Changing the default forgets the picked quality: automatic plays the resolver's choice (720p).
        c.setWebVideoQualityDefault(.automatic)
        try await c.open(.init(source: .url(first), autoplay: false, enginePreference: .mpv))
        try await Self.until { c.model.media?.height == 720 }
        #expect(c.webQuality.choice == .automatic && c.webQuality.playingEntryID == "720p")

        // A local file has no quality menu.
        try await c.open(.init(source: .files([fixture.r360]), autoplay: false, enginePreference: .mpv))
        try await Self.until { c.model.media?.height == 360 }
        #expect(!c.webQuality.isAvailable && c.webQuality.entries.isEmpty)
        await #expect(throws: FlayerError.self) { try await c.selectWebQuality(nil) }
    }

    /// An open or a close while a switch has handed its stream to mpv wins: the switch exits with a
    /// cancellation, does not fall back, and leaves no stream of its own playing. A close after the
    /// stream is ready but before the switch records it leaves no quality behind either.
    @Test(.enabled(if: enabled), .timeLimit(.minutes(3)))
    func anOpenOrACloseSupersedesASwitch() async throws {
        let fixture = try await Self.fixture()
        defer { try? FileManager.default.removeItem(at: fixture.folder) }
        let page = QualityFixtureAdapter(host: "videos-a.example.com", renditions: Self.renditions(fixture, expires: false))
        let c = Self.coordinator(fixture.folder)
        c.liveResolver = NativeLiveResolver(registry: LiveSiteRegistry(adapters: [page]), session: c.liveHTTPSession)
        let service = Self.service(c)
        let messages = MessageLog(c)
        let openGate = Gate(), closeGate = Gate()
        defer {
            openGate.release(); closeGate.release(); c.webQualityWillRestore = nil; c.webQualityWillCommit = nil
            service.cancel(); c.close()
        }
        let url = URL(string: "https://videos-a.example.com/watch/1")!
        c.setWebVideoQualityDefault(.resolution(height: 360, framesPerSecond: nil))

        // Opening a local file while the 720p switch has loaded its stream.
        try await c.open(.init(source: .url(url), autoplay: true, enginePreference: .mpv))
        try await Self.until { c.model.media?.height == 360 && c.model.phase == .playing }
        c.webQualityWillRestore = { await openGate.hold() }
        let openedOver = Task { @MainActor in try await c.selectWebQuality("720p") }
        try await Self.until { openGate.isHeld }
        #expect((try? await c.mpv?.propertyString("path")) == fixture.r720.path)
        let switchGeneration = c.generation
        let opening = Task { @MainActor in try await c.open(.init(source: .files([fixture.r480]), autoplay: false, enginePreference: .mpv)) }
        for _ in 0..<1000 where c.generation == switchGeneration { await Task.yield() }
        #expect(c.generation != switchGeneration, "The open has started")
        openGate.release(); c.webQualityWillRestore = nil
        try await opening.value
        await #expect(throws: CancellationError.self, "The open supersedes the switch") { try await openedOver.value }
        try await Self.until { c.model.media?.height == 480 }
        try await Task.sleep(nanoseconds: 1_000_000_000)
        #expect((try? await c.mpv?.propertyString("path")) == fixture.r480.path, "The superseded switch does not take the player back")
        #expect(c.model.media?.height == 480 && c.model.media?.sourceURL == fixture.r480)
        #expect(!c.webQuality.isSwitching && c.webQuality.entries.isEmpty && !c.webQuality.isAvailable)

        // Closing while the 720p switch has loaded its stream: the switch stops that stream itself.
        try await c.open(.init(source: .url(url), autoplay: true, enginePreference: .mpv))
        try await Self.until { c.model.media?.height == 360 && c.model.phase == .playing }
        c.webQualityWillRestore = { await closeGate.hold() }
        let closedOver = Task { @MainActor in try await c.selectWebQuality("720p") }
        try await Self.until { closeGate.isHeld }
        c.close()
        closeGate.release(); c.webQualityWillRestore = nil
        await #expect(throws: CancellationError.self, "The close supersedes the switch") { try await closedOver.value }
        try await Self.until { await Self.mpvState(c) == .idle }
        try await Task.sleep(nanoseconds: 1_000_000_000)
        #expect(await Self.mpvState(c) == .idle, "Nothing plays after the close")
        #expect(c.model.media == nil && c.model.phase == .idle)
        #expect(!c.webQuality.isSwitching && c.webQuality.entries.isEmpty)

        // Closing once the 720p stream plays, at the switch's last suspension before it records the
        // new quality: the closed player gets no quality menu back and no quality message.
        try await c.open(.init(source: .url(url), autoplay: true, enginePreference: .mpv))
        try await Self.until { c.model.media?.height == 360 && c.model.phase == .playing }
        let reported = messages.values.count
        c.webQualityWillCommit = { c.close() }
        await #expect(throws: CancellationError.self) { try await c.selectWebQuality("720p") }
        c.webQualityWillCommit = nil
        #expect(c.webQuality.entries.isEmpty && !c.webQuality.isAvailable && !c.webQuality.isSwitching)
        #expect(c.model.media == nil && c.model.phase == .idle)
        try await Self.until { await Self.mpvState(c) == .idle }
        try await Task.sleep(nanoseconds: 300_000_000)
        #expect(!messages.values.dropFirst(reported).contains { $0.hasPrefix("清晰度") }, "\(messages.values.dropFirst(reported))")
    }

    /// A switch that supersedes one which has already loaded its stream, and then fails before it
    /// loads anything (here: resolving the page again fails), restores the stream that played before
    /// instead of leaving the half-loaded one in mpv with the interface no longer following it.
    @Test(.enabled(if: enabled), .timeLimit(.minutes(3)))
    func aSupersedingSwitchThatFailsEarlyRestoresThePreviousStream() async throws {
        let fixture = try await Self.fixture()
        defer { try? FileManager.default.removeItem(at: fixture.folder) }
        let resolutions = FetchCounter()
        let listed = Self.renditions(fixture, expires: false)
        // Only 480p's address is about to expire; resolving the page again lists nothing.
        let page = QualityFixtureAdapter(host: "videos-d.example.com") {
            guard resolutions.next() == 1 else { return [] }
            return listed().map { item in
                var item = item
                if item.height == 480 { item.expiresAt = Date().addingTimeInterval(20) }
                return item
            }
        }
        let c = Self.coordinator(fixture.folder)
        c.liveResolver = NativeLiveResolver(registry: LiveSiteRegistry(adapters: [page]), session: c.liveHTTPSession)
        let service = Self.service(c)
        let gate = Gate()
        defer { gate.release(); c.webQualityWillRestore = nil; service.cancel(); c.close() }
        c.setWebVideoQualityDefault(.resolution(height: 360, framesPerSecond: nil))
        try await c.open(.init(source: .url(URL(string: "https://videos-d.example.com/watch/4")!), autoplay: true, enginePreference: .mpv))
        try await Self.until { c.model.media?.height == 360 && c.model.phase == .playing }

        c.webQualityWillRestore = { await gate.hold() }
        let superseded = Task { @MainActor in try await c.selectWebQuality("720p") }
        try await Self.until { gate.isHeld }
        #expect((try? await c.mpv?.propertyString("path")) == fixture.r720.path, "mpv has the 720p stream")
        do {
            try await c.selectWebQuality("480p")
            Issue.record("Resolving the page again fails, so the switch to 480p must fail")
        } catch let error as FlayerError {
            #expect(error.message == "无法切换到 480p，已恢复 360p", "\(error.message)")
        }
        #expect(page.fetchCount == 2)
        gate.release(); c.webQualityWillRestore = nil
        await #expect(throws: CancellationError.self) { try await superseded.value }
        try await Self.until { (try? await c.mpv?.propertyString("path")) == fixture.r360.path && c.model.phase == .playing }
        let position = c.model.position
        try await Task.sleep(nanoseconds: 1_000_000_000)
        #expect(c.model.position > position + 0.5, "The interface follows the restored stream: \(position) → \(c.model.position)")
        #expect(c.model.media?.height == 360 && c.webQuality.playingEntryID == "360p" && !c.webQuality.isSwitching)
    }

    /// After a switch and its fallback have both failed, the menu still marks the quality that played;
    /// picking it loads it again instead of doing nothing.
    @Test(.enabled(if: enabled), .timeLimit(.minutes(3)))
    func pickingTheMarkedQualityAfterAFailureLoadsItAgain() async throws {
        let fixture = try await Self.fixture()
        defer { try? FileManager.default.removeItem(at: fixture.folder) }
        // The page's own copies, so one can go missing.
        let files = RenditionLeases(fixture, name: "videos-c").next()
        let page = QualityFixtureAdapter(host: "videos-c.example.com", renditions: Self.renditions(files, expires: false))
        let c = Self.coordinator(fixture.folder)
        c.liveResolver = NativeLiveResolver(registry: LiveSiteRegistry(adapters: [page]), session: c.liveHTTPSession)
        let service = Self.service(c)
        let messages = MessageLog(c)
        defer { service.cancel(); c.close() }
        c.setWebVideoQualityDefault(.resolution(height: 720, framesPerSecond: nil))
        try await c.open(.init(source: .url(URL(string: "https://videos-c.example.com/watch/3")!), autoplay: true, enginePreference: .mpv))
        try await Self.until { c.model.media?.height == 720 && c.model.phase == .playing && c.model.position > 1 }
        try await c.addExternalTrack(fixture.subtitle, kind: .subtitle)
        try await Self.until { Self.selected(c, .subtitle)?.isExternal == true && c.model.position > 2 }
        let failingAt = c.model.position

        try FileManager.default.removeItem(at: files.r720)
        do {
            try await c.selectWebQuality("240p")
            Issue.record("Neither the broken rendition nor the missing 720p file can play")
        } catch let error as FlayerError {
            #expect(error.message == "无法切换到 240p，也无法恢复原清晰度", "\(error.message)")
            #expect(error.recoveries.contains(.retry))
        }
        let failed: Bool = { if case .failed = c.model.phase { return true }; return false }()
        #expect(failed, "Nothing plays: \(c.model.phase)")
        #expect(c.webQuality.selectedEntryID == "720p" && c.webQuality.playingEntryID == "720p" && !c.webQuality.isSwitching)

        try FileManager.default.copyItem(at: fixture.r720, to: files.r720)
        let reported = messages.values.count
        try await c.selectWebQuality("720p")
        try await Self.until { c.model.media?.height == 720 && c.model.phase == .playing }
        #expect((try? await c.mpv?.propertyString("path")) == files.r720.path)
        #expect(messages.values.dropFirst(reported).contains("清晰度：720p"))
        // What the failed switch carried comes back: the subtitle file the user added, and the position.
        #expect(try await Self.nativeSelected(c, "sub")?.externalFilename == fixture.subtitle.path, "The external subtitle is loaded and selected again")
        #expect(c.model.position >= failingAt - 0.5 && c.model.position < failingAt + 6, "Position \(c.model.position) after failing at \(failingAt)")
    }

    /// Pause, seek and stop while mpv loads the new stream count once it is ready and report no
    /// error; the stream does not resume where the switch started.
    @Test(.enabled(if: enabled), .timeLimit(.minutes(3)))
    func transportDuringASwitchIsKeptWithoutErrors() async throws {
        let fixture = try await Self.fixture()
        defer { try? FileManager.default.removeItem(at: fixture.folder) }
        let page = QualityFixtureAdapter(host: "videos-a.example.com", renditions: Self.renditions(fixture, expires: false))
        let c = Self.coordinator(fixture.folder)
        c.liveResolver = NativeLiveResolver(registry: LiveSiteRegistry(adapters: [page]), session: c.liveHTTPSession)
        let service = Self.service(c)
        let messages = MessageLog(c)
        let seekGate = Gate(), stopGate = Gate()
        defer { seekGate.release(); stopGate.release(); c.webQualityWillRestore = nil; service.cancel(); c.close() }
        c.setWebVideoQualityDefault(.resolution(height: 360, framesPerSecond: nil))
        try await c.open(.init(source: .url(URL(string: "https://videos-a.example.com/watch/1")!), autoplay: true, enginePreference: .mpv))
        try await Self.until { c.model.media?.height == 360 && c.model.phase == .playing && c.model.position > 1 }
        let errors = messages.errors.count

        // Pressed right after mpv was handed the 720p stream, while it is still loading it.
        c.webQualityWillRestore = { c.pause(); c.seek(.absolute(12)); await seekGate.hold() }
        let seeking = Task { @MainActor in try await c.selectWebQuality("720p") }
        try await Self.until { seekGate.isHeld }
        try await Task.sleep(nanoseconds: 300_000_000)
        seekGate.release(); c.webQualityWillRestore = nil
        try await seeking.value
        try await Self.until { c.model.media?.height == 720 && c.model.phase == .paused && abs(c.model.position - 12) < 0.5 }
        try await Task.sleep(nanoseconds: 1_000_000_000)
        #expect(c.model.phase == .paused && abs(c.model.position - 12) < 0.5, "Still paused where the seek put it: \(c.model.position)")
        #expect(messages.errors.count == errors, "\(messages.errors.dropFirst(errors).map(\.message))")

        // Stop during a switch: paused at the start of the new stream.
        c.play()
        try await Self.until { c.model.phase == .playing && c.model.position > 12.5 }
        c.webQualityWillRestore = { c.stop(); await stopGate.hold() }
        let stopping = Task { @MainActor in try await c.selectWebQuality("360p") }
        try await Self.until { stopGate.isHeld }
        try await Task.sleep(nanoseconds: 300_000_000)
        stopGate.release(); c.webQualityWillRestore = nil
        try await stopping.value
        try await Self.until { c.model.media?.height == 360 && c.model.phase == .paused && c.model.position < 0.5 }
        #expect(messages.errors.count == errors, "\(messages.errors.dropFirst(errors).map(\.message))")
    }

    /// The embedded audio track (by language and title) and an audio file the user chose survive
    /// switches; the separate audio of a DASH rendition does not follow onto a rendition with its own audio.
    @Test(.enabled(if: enabled), .timeLimit(.minutes(3)))
    func audioChoicesSurviveASwitch() async throws {
        let fixture = try await Self.fixture(severalAudioTracks: true)
        defer { try? FileManager.default.removeItem(at: fixture.folder) }
        let page = QualityFixtureAdapter(host: "videos-a.example.com", renditions: Self.renditions(fixture, expires: false))
        let c = Self.coordinator(fixture.folder)
        c.liveResolver = NativeLiveResolver(registry: LiveSiteRegistry(adapters: [page]), session: c.liveHTTPSession)
        let service = Self.service(c)
        defer { service.cancel(); c.close() }
        c.setWebVideoQualityDefault(.resolution(height: 720, framesPerSecond: nil))
        try await c.open(.init(source: .url(URL(string: "https://videos-a.example.com/watch/1")!), autoplay: false, enginePreference: .mpv))
        try await Self.until { c.model.media?.height == 720 && c.model.tracks.filter { $0.id.kind == .audio }.count == 3 }

        // The Japanese commentary (the second Japanese track) stays chosen on another muxed rendition.
        let commentary = try #require(c.model.tracks.first { $0.id.kind == .audio && $0.language == "jpn" && $0.title == "Commentary" })
        c.select(track: commentary.id, kind: .audio)
        try await Self.until { (try? await Self.nativeSelected(c, "audio"))??.title == "Commentary" }
        try await c.selectWebQuality("360p")
        try await Self.until { c.model.media?.height == 360 }
        let embedded = try #require(try await Self.nativeSelected(c, "audio"))
        #expect(embedded.language == "jpn" && embedded.title == "Commentary" && !embedded.external, "\(embedded.language) \(embedded.title)")

        // A file the user added is loaded again and stays chosen, also next to a DASH rendition's own audio.
        try await c.addExternalTrack(fixture.commentary, kind: .audio)
        try await Self.until { (try? await Self.nativeSelected(c, "audio"))??.externalFilename == fixture.commentary.path }
        try await c.selectWebQuality("480p")
        try await Self.until { c.model.media?.height == 480 }
        #expect(try await Self.nativeSelected(c, "audio")?.externalFilename == fixture.commentary.path)
        let dash = try await Self.externalAudio(c)
        #expect(dash.count == 2 && dash.contains(fixture.commentary.path), "The rendition's own audio and the user's file: \(dash)")

        // Back on a rendition with its own audio: the DASH rendition's audio is gone, the user's file stays.
        try await c.selectWebQuality("360p")
        try await Self.until { c.model.media?.height == 360 }
        #expect(try await Self.externalAudio(c) == [fixture.commentary.path])
        #expect(try await Self.nativeSelected(c, "audio")?.externalFilename == fixture.commentary.path)
        #expect(try await c.mpv?.currentTrackList().filter { $0.kind == "audio" && !$0.external }.count == 3, "The embedded tracks")
    }

    /// The system engine switches between renditions that carry their own audio, keeps the position
    /// and a pause pressed during the switch, and refuses a quality whose audio is a separate stream.
    /// The menu is published once the open has finished; a pick made before is refused as such.
    @Test(.enabled(if: enabled), .timeLimit(.minutes(3)))
    func theSystemEngineSwitchesRenditionsThatCarryTheirAudio() async throws {
        let fixture = try await Self.fixture()
        defer { try? FileManager.default.removeItem(at: fixture.folder) }
        let page = QualityFixtureAdapter(host: "videos-a.example.com", renditions: Self.renditions(fixture, expires: false))
        let c = Self.coordinator(fixture.folder)
        c.liveResolver = NativeLiveResolver(registry: LiveSiteRegistry(adapters: [page]), session: c.liveHTTPSession)
        c.avEngine.muted = true
        defer { c.willStartAVFoundation = nil; c.close() }
        c.setWebVideoQualityDefault(.resolution(height: 720, framesPerSecond: nil))

        let early = EarlyPick()
        c.willStartAVFoundation = {
            early.menuShown = c.webQuality.isAvailable || !c.webQuality.entries.isEmpty
            Task { @MainActor in
                do { try await c.selectWebQuality("360p"); early.message = "" }
                catch let error as FlayerError { early.message = error.message } catch { early.message = "\(error)" }
            }
        }
        try await c.open(.init(source: .url(URL(string: "https://videos-a.example.com/watch/1")!), autoplay: false, enginePreference: .avfoundation))
        c.willStartAVFoundation = nil
        try await Self.until { early.message != nil }
        #expect(early.menuShown == false, "No quality menu while the video opens")
        #expect(early.message == "视频正在打开，请稍后再切换清晰度")
        #expect(c.webQuality.isAvailable && c.webQuality.playingEntryID == "720p")
        try await Self.until { c.model.engine == .avfoundation && c.model.media?.height == 720 && c.model.phase == .paused }

        // Paused: the same position, still paused.
        c.seek(.absolute(5))
        try await Self.until { abs(c.model.position - 5) < 0.3 }
        try await c.selectWebQuality("360p")
        try await Self.until { c.model.media?.height == 360 && c.model.phase == .paused }
        #expect(abs(c.model.position - 5) < 0.5, "Position \(c.model.position)")
        #expect(c.webQuality.playingEntryID == "360p" && c.model.engine == .avfoundation)

        // Playing, paused while the switch loads: the pause holds.
        c.play()
        try await Self.until { c.model.phase == .playing && c.model.position > 5.5 }
        let switching = Task { @MainActor in try await c.selectWebQuality("720p") }
        for _ in 0..<1000 where !c.webQuality.isSwitching { await Task.yield() }
        #expect(c.webQuality.isSwitching)
        c.pause()
        try await switching.value
        try await Self.until { c.model.media?.height == 720 && c.model.phase == .paused }
        let pausedAt = c.model.position
        try await Task.sleep(nanoseconds: 1_000_000_000)
        #expect(c.model.phase == .paused && abs(c.model.position - pausedAt) < 0.1, "The pause pressed during the switch holds")
        #expect(pausedAt > 5, "Position \(pausedAt)")

        // 480p is video plus a separate audio file: the system engine would play it silently.
        do {
            try await c.selectWebQuality("480p")
            Issue.record("The system engine must refuse a rendition with separate audio")
        } catch let error as FlayerError {
            #expect(error.message == "系统内核无法播放这一清晰度（音视频分开传输），请改用 mpv 内核", "\(error.message)")
            #expect(error.recoveries.contains(.switchEngine(.mpv)))
        }
        #expect(c.model.media?.height == 720 && !c.webQuality.isSwitching && c.webQuality.playingEntryID == "720p")
    }

    /// The system engine plays one URL, so an open on it starts at a rendition that carries its own
    /// audio: the remembered or default quality when it has one, otherwise the nearest lower quality
    /// that has one, and the message says so. This holds for an open with the default, and for the
    /// engine switch (播放内核) that reopens a video picked on mpv.
    @Test(.enabled(if: enabled), .timeLimit(.minutes(3)))
    func theSystemEngineOpensAtAQualityThatCarriesItsAudio() async throws {
        let fixture = try await Self.fixture()
        defer { try? FileManager.default.removeItem(at: fixture.folder) }
        let page = QualityFixtureAdapter(host: "videos-a.example.com", renditions: Self.renditions(fixture, expires: false))
        let c = Self.coordinator(fixture.folder)
        c.liveResolver = NativeLiveResolver(registry: LiveSiteRegistry(adapters: [page]), session: c.liveHTTPSession)
        c.avEngine.muted = true
        let service = Self.service(c)
        let messages = MessageLog(c)
        defer { service.cancel(); c.close() }
        let url = URL(string: "https://videos-a.example.com/watch/1")!

        // 500p names 480p, which is video plus a separate audio file: 360p carries its audio.
        c.setWebVideoQualityDefault(.resolution(height: 500, framesPerSecond: nil))
        try await c.open(.init(source: .url(url), autoplay: false, enginePreference: .avfoundation))
        try await Self.until { c.model.engine == .avfoundation && c.model.media?.height == 360 && c.model.phase == .paused }
        #expect(c.avEngine.currentSource?.url == fixture.r360 && c.avEngine.currentSource?.audioURL == nil)
        #expect(c.webQuality.playingEntryID == "360p" && c.webQuality.selectedEntryID == "480p")
        try await Self.until { messages.values.contains("系统内核无法播放 480p，已改用 360p") }

        // 480p picked on mpv, then the engine switched to the system engine.
        c.setWebVideoQualityDefault(.automatic)
        try await c.open(.init(source: .url(url), autoplay: false, enginePreference: .mpv))
        try await Self.until { c.model.media?.height == 720 && c.model.phase == .paused }
        try await c.selectWebQuality("480p")
        try await Self.until { c.model.media?.height == 480 && Self.selected(c, .audio)?.isExternal == true }
        try await c.switchEngine(.avfoundation)
        try await Self.until { c.model.engine == .avfoundation && c.model.media?.height == 360 }
        #expect(c.avEngine.currentSource?.url == fixture.r360 && c.avEngine.currentSource?.audioURL == nil)
        #expect(c.webQuality.playingEntryID == "360p")
    }

    /// An open at the remembered or default quality whose rendition does not play starts the
    /// resolver's own choice instead, says so, and keeps the quality menu, on either engine; the
    /// video does not fail with a Retry that repeats the same rendition.
    @Test(.enabled(if: enabled), .timeLimit(.minutes(3)))
    func anOpenAtAQualityThatDoesNotPlayFallsBackToTheAutomaticChoice() async throws {
        let fixture = try await Self.fixture()
        defer { try? FileManager.default.removeItem(at: fixture.folder) }
        let page = QualityFixtureAdapter(host: "videos-a.example.com", renditions: Self.renditions(fixture, expires: false))
        let c = Self.coordinator(fixture.folder)
        c.liveResolver = NativeLiveResolver(registry: LiveSiteRegistry(adapters: [page]), session: c.liveHTTPSession)
        c.avEngine.muted = true
        let service = Self.service(c)
        let messages = MessageLog(c)
        defer { service.cancel(); c.close() }
        let url = URL(string: "https://videos-a.example.com/watch/1")!

        // "240p" is a file that is not a video.
        c.setWebVideoQualityDefault(.resolution(height: 240, framesPerSecond: nil))
        try await c.open(.init(source: .url(url), autoplay: true, enginePreference: .mpv))
        try await Self.until { c.model.media?.height == 720 && c.model.phase == .playing }
        #expect(c.webQuality.isAvailable && c.webQuality.playingEntryID == "720p" && c.webQuality.selectedEntryID == "240p")
        try await Self.until { messages.values.contains("无法以 240p 起播，已改用 720p") }
        try await c.selectWebQuality("360p")
        try await Self.until { c.model.media?.height == 360 && c.model.phase == .playing }

        c.setWebVideoQualityDefault(.resolution(height: 240, framesPerSecond: nil))
        try await c.open(.init(source: .url(url), autoplay: false, enginePreference: .avfoundation))
        try await Self.until { c.model.engine == .avfoundation && c.model.media?.height == 720 && c.model.phase == .paused }
        #expect(c.webQuality.isAvailable && c.webQuality.playingEntryID == "720p" && c.webQuality.selectedEntryID == "240p")

        // On the system engine the fallback carries its own audio: this page's resolver choice is a 1080p
        // picture whose audio is a separate file, which the system engine would play silently.
        let top = try await Self.topPairVideo(fixture)
        let paired = QualityFixtureAdapter(host: "videos-p.example.com") { Self.items(fixture, expiresAt: nil, topPair: top) }
        c.liveResolver = NativeLiveResolver(registry: LiveSiteRegistry(adapters: [page, paired]), session: c.liveHTTPSession)
        let reported = messages.values.count
        try await c.open(.init(source: .url(URL(string: "https://videos-p.example.com/watch/8")!), autoplay: false, enginePreference: .avfoundation))
        try await Self.until { c.model.engine == .avfoundation && c.model.media?.height == 720 && c.model.phase == .paused }
        #expect(c.avEngine.currentSource?.url == fixture.r720 && c.avEngine.currentSource?.audioURL == nil,
                "The muxed 720p, not the 1080p picture without its audio: \(String(describing: c.avEngine.currentSource?.url.lastPathComponent))")
        #expect(c.webQuality.playingEntryID == "720p" && c.webQuality.selectedEntryID == "240p")
        try await Self.until { messages.values.dropFirst(reported).contains("无法以 240p 起播，已改用 720p") }
    }

    /// On the system engine the automatic choice (自动（最高）) plays what an open with it plays: when the
    /// resolver's choice is a picture whose audio is a separate stream, the nearest lower quality that
    /// carries its own audio. It can be picked again after another quality, and to recover a failed stream.
    @Test(.enabled(if: enabled), .timeLimit(.minutes(3)))
    func theSystemEngineReturnsToTheAutomaticChoice() async throws {
        let fixture = try await Self.fixture()
        defer { try? FileManager.default.removeItem(at: fixture.folder) }
        let top = try await Self.topPairVideo(fixture)
        // The page's own copies, so one can go missing.
        let files = RenditionLeases(fixture, name: "videos-p").next()
        let page = QualityFixtureAdapter(host: "videos-p.example.com") { Self.items(files, expiresAt: nil, topPair: top) }
        let c = Self.coordinator(fixture.folder)
        c.liveResolver = NativeLiveResolver(registry: LiveSiteRegistry(adapters: [page]), session: c.liveHTTPSession)
        c.avEngine.muted = true
        let messages = MessageLog(c)
        defer { c.close() }

        try await c.open(.init(source: .url(URL(string: "https://videos-p.example.com/watch/8")!), autoplay: false, enginePreference: .avfoundation))
        try await Self.until { c.model.engine == .avfoundation && c.model.media?.height == 720 && c.model.phase == .paused }
        #expect(c.webQuality.choice == .automatic && c.webQuality.playingEntryID == "720p" && c.avEngine.currentSource?.url == files.r720)
        // The automatic choice plays already: picking it changes nothing and is no error.
        try await c.selectWebQuality(nil)
        #expect(c.avEngine.currentSource?.url == files.r720 && !c.webQuality.isSwitching)

        // Back to automatic after another quality.
        try await c.selectWebQuality("360p")
        try await Self.until { c.model.media?.height == 360 && c.model.phase == .paused }
        let reported = messages.values.count
        try await c.selectWebQuality(nil)
        try await Self.until { c.model.media?.height == 720 && c.model.phase == .paused }
        #expect(c.avEngine.currentSource?.url == files.r720 && c.avEngine.currentSource?.audioURL == nil)
        #expect(c.webQuality.choice == .automatic && c.webQuality.playingEntryID == "720p" && c.webQualityChoice == .automatic)
        try await Self.until { messages.values.dropFirst(reported).contains("系统内核无法播放 1080p，已改用 720p") }

        // The stream fails (a switch and the way back both fail); picking automatic again recovers it.
        try FileManager.default.removeItem(at: files.r720)
        do {
            try await c.selectWebQuality("240p")
            Issue.record("Neither the broken rendition nor the missing 720p file can play")
        } catch let error as FlayerError {
            #expect(error.message == "无法切换到 240p，也无法恢复原清晰度", "\(error.message)")
        }
        let failed: Bool = { if case .failed = c.model.phase { return true }; return false }()
        #expect(failed, "Nothing plays: \(c.model.phase)")
        try FileManager.default.copyItem(at: fixture.r720, to: files.r720)
        try await c.selectWebQuality(nil)
        try await Self.until { c.model.media?.height == 720 && c.model.phase == .paused }
        #expect(c.avEngine.currentSource?.url == files.r720 && c.webQuality.playingEntryID == "720p")
    }

    /// On the system engine a switch keeps the A-B loop (in the engine, not only in the model),
    /// counts a play/pause toggle and a relative seek pressed while the new item loads as the user
    /// meant them, and returns from a rendition it cannot open well within the load timeout.
    @Test(.enabled(if: enabled), .timeLimit(.minutes(3)))
    func theSystemEngineKeepsTheLoopAndTheUsersIntentAcrossASwitch() async throws {
        let fixture = try await Self.fixture()
        defer { try? FileManager.default.removeItem(at: fixture.folder) }
        let page = QualityFixtureAdapter(host: "videos-a.example.com", renditions: Self.renditions(fixture, expires: false))
        let c = Self.coordinator(fixture.folder)
        c.liveResolver = NativeLiveResolver(registry: LiveSiteRegistry(adapters: [page]), session: c.liveHTTPSession)
        c.avEngine.muted = true
        // The play/pause button and the HUD show `session.isPlaying`.
        let session = FlayerSession(controller: c)
        defer { c.webQualityWillRestore = nil; c.close() }
        c.setWebVideoQualityDefault(.resolution(height: 720, framesPerSecond: nil))
        try await c.open(.init(source: .url(URL(string: "https://videos-a.example.com/watch/1")!), autoplay: false, enginePreference: .avfoundation))
        try await Self.until { c.model.engine == .avfoundation && c.model.media?.height == 720 && c.model.phase == .paused }

        // A-B loop 4–6 s set before a switch loops on the new stream.
        c.seek(.absolute(4))
        try await Self.until { abs(c.model.position - 4) < 0.3 }
        c.setABLoop(.init(start: 4, end: 6))
        try await Self.until { c.avEngine.abRepeat != nil && c.model.abLoop.end == 6 }
        try await c.selectWebQuality("360p")
        try await Self.until { c.model.media?.height == 360 && c.model.phase == .paused }
        #expect(c.avEngine.abRepeat?.start == 4 && c.avEngine.abRepeat?.end == 6, "The engine loops on the new stream")
        #expect(c.model.abLoop == .init(start: 4, end: 6))
        c.play()
        try await Self.until { c.model.phase == .playing }
        try await Task.sleep(nanoseconds: 3_000_000_000)
        // AVPlayer's loop jump back to A lands on the keyframe at or before A (0 s in this fixture).
        #expect(c.model.position <= 6.5, "Playback does not run past B: \(c.model.position)")
        c.setABLoop(.init())
        try await Self.until { c.avEngine.abRepeat == nil && c.model.abLoop == .init() }

        // Playing; one play/pause toggle (the button, Space) while the new item loads pauses the video.
        // The item loads paused, so the model reads paused then although the video was playing.
        let toggled = Observed<FlayerPhase>(), toggledIntent = Observed<Bool>(), shown = Observed<[Bool]>()
        c.webQualityWillRestore = {
            for _ in 0..<100 where c.model.phase == .playing { try? await Task.sleep(nanoseconds: 20_000_000) }
            toggled.value = c.model.phase
            let before = session.isPlaying
            c.togglePlayPause()
            toggledIntent.value = c.webQuality.playsAfterSwitch
            shown.value = [before, session.isPlaying]
        }
        try await c.selectWebQuality("720p")
        c.webQualityWillRestore = nil
        #expect(toggled.value != .playing, "The toggle was pressed while the model read \(String(describing: toggled.value))")
        #expect(toggledIntent.value == false, "The switch's play intent is paused after the toggle")
        #expect(shown.value == [true, false], "The play/pause control shows the playing video as playing, then as paused: \(String(describing: shown.value))")
        try await Self.until { c.model.media?.height == 720 && c.model.phase == .paused }
        let pausedAt = c.model.position
        try await Task.sleep(nanoseconds: 1_000_000_000)
        #expect(c.model.phase == .paused && abs(c.model.position - pausedAt) < 0.1, "The toggle paused the video")

        // A relative seek while the new item loads (and reports its own start) counts from where the video was.
        c.seek(.absolute(10))
        try await Self.until { abs(c.model.position - 10) < 0.3 }
        c.webQualityWillRestore = {
            for _ in 0..<100 where c.model.position > 1 { try? await Task.sleep(nanoseconds: 20_000_000) }
            c.seek(.relative(5))
        }
        try await c.selectWebQuality("360p")
        c.webQualityWillRestore = nil
        try await Self.until { c.model.media?.height == 360 && c.model.phase == .paused && abs(c.model.position - 15) < 0.5 }

        // A rendition the system engine cannot open: back to 360p at once, not after the 20 s load timeout.
        let started = Date()
        do {
            try await c.selectWebQuality("240p")
            Issue.record("Switching to a file that is not a video must fail")
        } catch let error as FlayerError {
            #expect(error.message == "无法切换到 240p，已恢复 360p", "\(error.message)")
        }
        #expect(Date().timeIntervalSince(started) < 10, "Fell back after \(Date().timeIntervalSince(started)) s")
        try await Self.until { c.model.media?.height == 360 && c.model.phase == .paused }
        #expect(abs(c.model.position - 15) < 0.5, "Position \(c.model.position)")
        #expect(c.webQuality.playingEntryID == "360p" && !c.webQuality.isSwitching)

        // A loop changed while the new item loads is the one the engine loops afterwards, not the one from before.
        c.setABLoop(.init(start: 4, end: 6))
        try await Self.until { c.avEngine.abRepeat?.end == 6 && c.model.abLoop == .init(start: 4, end: 6) }
        c.webQualityWillRestore = {
            c.setABLoop(.init(start: 8, end: 10))
            for _ in 0..<100 where c.model.abLoop.end != 10 { try? await Task.sleep(nanoseconds: 20_000_000) }
        }
        try await c.selectWebQuality("720p")
        c.webQualityWillRestore = nil
        try await Self.until { c.model.media?.height == 720 && c.model.phase == .paused }
        #expect(c.avEngine.abRepeat?.start == 8 && c.avEngine.abRepeat?.end == 10,
                "The engine loops the loop set during the switch: \(String(describing: c.avEngine.abRepeat))")
        #expect(c.model.abLoop == .init(start: 8, end: 10))
    }

    /// What the user presses while mpv loads the new stream counts as they meant it: two play/pause
    /// toggles pause and resume, relative seeks add up from the position the switch carries, and Play
    /// on a video that has ended restarts it instead of reloading it at its end.
    @Test(.enabled(if: enabled), .timeLimit(.minutes(3)))
    func transportDuringASwitchFollowsWhatTheUserPressed() async throws {
        let fixture = try await Self.fixture()
        defer { try? FileManager.default.removeItem(at: fixture.folder) }
        let page = QualityFixtureAdapter(host: "videos-a.example.com", renditions: Self.renditions(fixture, expires: false))
        let c = Self.coordinator(fixture.folder)
        c.liveResolver = NativeLiveResolver(registry: LiveSiteRegistry(adapters: [page]), session: c.liveHTTPSession)
        let service = Self.service(c)
        // The play/pause button and the HUD show `session.isPlaying`.
        let session = FlayerSession(controller: c)
        defer { c.webQualityWillRestore = nil; service.cancel(); c.close() }
        c.setWebVideoQualityDefault(.resolution(height: 360, framesPerSecond: nil))
        try await c.open(.init(source: .url(URL(string: "https://videos-a.example.com/watch/1")!), autoplay: true, enginePreference: .mpv))
        try await Self.until { c.model.media?.height == 360 && c.model.phase == .playing && c.model.position > 1 }

        // Pause, then resume, while mpv loads 720p: it plays afterwards. The model still reads the old
        // stream as playing; the control shows each press.
        let toggleShown = Observed<[Bool]>()
        c.webQualityWillRestore = {
            var shown = [session.isPlaying]
            c.togglePlayPause(); shown.append(session.isPlaying)
            c.togglePlayPause(); shown.append(session.isPlaying)
            toggleShown.value = shown
        }
        try await c.selectWebQuality("720p")
        c.webQualityWillRestore = nil
        #expect(toggleShown.value == [true, false, true], "Shown as playing, paused, playing: \(String(describing: toggleShown.value))")
        try await Self.until { c.model.media?.height == 720 && c.model.phase == .playing }
        let playingAt = c.model.position
        try await Task.sleep(nanoseconds: 500_000_000)
        #expect(c.model.phase == .playing && c.model.position > playingAt + 0.2, "The second toggle resumed playback")

        // Two +5 s seeks while mpv loads 360p: 10 s on from where the switch started.
        c.pause()
        try await Self.until { c.model.phase == .paused }
        let before = c.model.position
        c.webQualityWillRestore = { c.seek(.relative(5)); c.seek(.relative(5)) }
        try await c.selectWebQuality("360p")
        c.webQualityWillRestore = nil
        try await Self.until { c.model.media?.height == 360 && c.model.phase == .paused && abs(c.model.position - (before + 10)) < 0.5 }

        // The video ends; Play pressed while mpv loads 720p starts it again from the beginning.
        c.seek(.absolute(28))
        c.play()
        try await Self.until(seconds: 20) { c.model.phase == .ended }
        c.webQualityWillRestore = { c.play() }
        try await c.selectWebQuality("720p")
        c.webQualityWillRestore = nil
        try await Self.until { c.model.media?.height == 720 && c.model.phase == .playing && c.model.position < 5 }
        try await Task.sleep(nanoseconds: 500_000_000)
        #expect(c.model.phase == .playing && c.model.position < 5, "Restarted: \(c.model.phase) at \(c.model.position)")

        // The same with the play/pause toggle (the button, Space): on an ended video it restarts.
        c.seek(.absolute(28))
        try await Self.until(seconds: 20) { c.model.phase == .ended }
        c.webQualityWillRestore = { c.togglePlayPause() }
        try await c.selectWebQuality("360p")
        c.webQualityWillRestore = nil
        try await Self.until { c.model.media?.height == 360 && c.model.phase == .playing && c.model.position < 5 }

        // Toggled twice on an ended video while mpv loads 720p: the first press restarts it, the second
        // pauses it at the beginning, and the control shows ended, restarted, paused.
        c.seek(.absolute(28))
        try await Self.until(seconds: 20) { c.model.phase == .ended }
        let endedShown = Observed<[Bool]>()
        c.webQualityWillRestore = {
            var shown = [session.isPlaying]
            c.togglePlayPause(); shown.append(session.isPlaying)
            c.togglePlayPause(); shown.append(session.isPlaying)
            endedShown.value = shown
        }
        try await c.selectWebQuality("720p")
        c.webQualityWillRestore = nil
        #expect(endedShown.value == [false, true, false], "Shown as ended, restarted, paused: \(String(describing: endedShown.value))")
        try await Self.until { c.model.media?.height == 720 && c.model.phase == .paused && c.model.position < 1 }
        try await Task.sleep(nanoseconds: 500_000_000)
        #expect(c.model.phase == .paused && c.model.position < 1, "Paused at the beginning: \(c.model.phase) at \(c.model.position)")
    }

    /// A video that has ended stays ended while the system engine loads another quality (the new item
    /// reads loading or paused meanwhile): the control shows Play, and Play or the play/pause toggle
    /// restarts it from the beginning instead of playing the new item at its end.
    @Test(.enabled(if: enabled), .timeLimit(.minutes(3)))
    func anEndedVideoRestartsFromASystemEngineSwitch() async throws {
        let fixture = try await Self.fixture()
        defer { try? FileManager.default.removeItem(at: fixture.folder) }
        let page = QualityFixtureAdapter(host: "videos-a.example.com", renditions: Self.renditions(fixture, expires: false))
        let c = Self.coordinator(fixture.folder)
        c.liveResolver = NativeLiveResolver(registry: LiveSiteRegistry(adapters: [page]), session: c.liveHTTPSession)
        c.avEngine.muted = true
        let session = FlayerSession(controller: c)
        defer { c.webQualityWillRestore = nil; c.close() }
        c.setWebVideoQualityDefault(.resolution(height: 720, framesPerSecond: nil))
        try await c.open(.init(source: .url(URL(string: "https://videos-a.example.com/watch/1")!), autoplay: true, enginePreference: .avfoundation))
        try await Self.until { c.model.engine == .avfoundation && c.model.media?.height == 720 && c.model.phase == .playing }
        c.seek(.absolute(28))
        try await Self.until(seconds: 20) { c.model.phase == .ended }

        // Play while the 360p item loads.
        let pressed = Observed<FlayerPhase>(), shown = Observed<[Bool]>()
        c.webQualityWillRestore = {
            for _ in 0..<100 where c.model.phase == .ended { try? await Task.sleep(nanoseconds: 20_000_000) }
            pressed.value = c.model.phase
            let before = session.isPlaying
            c.play()
            shown.value = [before, session.isPlaying]
        }
        try await c.selectWebQuality("360p")
        c.webQualityWillRestore = nil
        #expect(pressed.value != .ended, "Play was pressed while the model read \(String(describing: pressed.value))")
        #expect(shown.value == [false, true], "Shown as ended, then as playing: \(String(describing: shown.value))")
        try await Self.until { c.model.media?.height == 360 && c.model.phase == .playing && c.model.position < 5 }
        try await Task.sleep(nanoseconds: 500_000_000)
        #expect(c.model.phase == .playing && c.model.position < 5, "Restarted: \(c.model.phase) at \(c.model.position)")

        // The same with the toggle (the button, Space).
        c.seek(.absolute(28))
        try await Self.until(seconds: 20) { c.model.phase == .ended }
        c.webQualityWillRestore = {
            for _ in 0..<100 where c.model.phase == .ended { try? await Task.sleep(nanoseconds: 20_000_000) }
            c.togglePlayPause()
        }
        try await c.selectWebQuality("720p")
        c.webQualityWillRestore = nil
        try await Self.until { c.model.media?.height == 720 && c.model.phase == .playing && c.model.position < 5 }
    }

    /// When a switch fails and so does the way back, nothing stays loaded behind the failure: here the
    /// previous 480p picture loads but its separate audio is gone. mpv holds no stream afterwards, so
    /// Play cannot start one the interface does not show.
    @Test(.enabled(if: enabled), .timeLimit(.minutes(3)))
    func aFallbackThatAlsoFailsLeavesNothingLoaded() async throws {
        let fixture = try await Self.fixture()
        defer { try? FileManager.default.removeItem(at: fixture.folder) }
        let files = RenditionLeases(fixture, name: "videos-f").next()
        let page = QualityFixtureAdapter(host: "videos-f.example.com", renditions: Self.renditions(files, expires: false))
        let c = Self.coordinator(fixture.folder)
        c.liveResolver = NativeLiveResolver(registry: LiveSiteRegistry(adapters: [page]), session: c.liveHTTPSession)
        let service = Self.service(c)
        defer { service.cancel(); c.close() }
        c.setWebVideoQualityDefault(.resolution(height: 480, framesPerSecond: nil))
        try await c.open(.init(source: .url(URL(string: "https://videos-f.example.com/watch/6")!), autoplay: true, enginePreference: .mpv))
        try await Self.until { c.model.media?.height == 480 && c.model.phase == .playing && c.model.position > 1 }

        try FileManager.default.removeItem(at: files.r480Audio)
        do {
            try await c.selectWebQuality("240p")
            Issue.record("Neither the broken rendition nor 480p without its audio can play")
        } catch let error as FlayerError {
            #expect(error.message == "无法切换到 240p，也无法恢复原清晰度", "\(error.message)")
        }
        let failed: Bool = { if case .failed = c.model.phase { return true }; return false }()
        #expect(failed, "Nothing plays: \(c.model.phase)")
        try await Self.until { await Self.mpvState(c) == .idle }
        c.play()
        try await Task.sleep(nanoseconds: 1_000_000_000)
        #expect(await Self.mpvState(c) == .idle, "Play does not start a stream the interface does not show")
    }

    /// A switch that supersedes one which resolved the page again falls back to the previous
    /// quality at its address in that fresh resolution, not at the old one that has run out.
    @Test(.enabled(if: enabled), .timeLimit(.minutes(3)))
    func aSupersedingSwitchFallsBackToTheFreshAddress() async throws {
        let fixture = try await Self.fixture()
        defer { try? FileManager.default.removeItem(at: fixture.folder) }
        let leases = RenditionLeases(fixture, name: "videos-e lease")
        let resolutions = FetchCounter()
        // The first resolution's addresses expire within a minute; later ones do not.
        let page = QualityFixtureAdapter(host: "videos-e.example.com") {
            let first = resolutions.next() == 1
            return Self.items(leases.next(), expiresAt: first ? Date().addingTimeInterval(20) : nil)
        }
        let c = Self.coordinator(fixture.folder)
        c.liveResolver = NativeLiveResolver(registry: LiveSiteRegistry(adapters: [page]), session: c.liveHTTPSession)
        let service = Self.service(c)
        let gate = Gate()
        defer { gate.release(); c.webQualityWillRestore = nil; service.cancel(); c.close() }
        c.setWebVideoQualityDefault(.resolution(height: 360, framesPerSecond: nil))
        try await c.open(.init(source: .url(URL(string: "https://videos-e.example.com/watch/5")!), autoplay: true, enginePreference: .mpv))
        try await Self.until { c.model.media?.height == 360 && c.model.phase == .playing }
        #expect((try? await c.mpv?.propertyString("path")) == leases.file(fixture.r360, lease: 1).path)

        // 720p resolves the page again (lease 2) and is held once its stream is in mpv.
        c.webQualityWillRestore = { await gate.hold() }
        let superseded = Task { @MainActor in try await c.selectWebQuality("720p") }
        try await Self.until { gate.isHeld }
        #expect(page.fetchCount == 2)
        // Lease 1 runs out: 360p's first address no longer plays.
        try FileManager.default.removeItem(at: leases.folder(1))
        do {
            try await c.selectWebQuality("240p")
            Issue.record("Switching to a file that is not a video must fail")
        } catch let error as FlayerError {
            #expect(error.message == "无法切换到 240p，已恢复 360p", "\(error.message)")
        }
        gate.release(); c.webQualityWillRestore = nil
        await #expect(throws: CancellationError.self) { try await superseded.value }
        try await Self.until { c.model.media?.height == 360 && c.model.phase == .playing }
        #expect((try? await c.mpv?.propertyString("path")) == leases.file(fixture.r360, lease: 2).path, "360p at its lease 2 address")
        #expect(page.fetchCount == 2, "Lease 2 does not expire: the second pick resolves nothing")
    }

    /// While a switch resolves the page again the old stream still plays and a seek moves it; the new
    /// stream continues from where the old one got to, not from the earlier seek target.
    @Test(.enabled(if: enabled), .timeLimit(.minutes(3)))
    func aSeekWhileTheSwitchResolvesMovesTheStreamThatPlays() async throws {
        let fixture = try await Self.fixture()
        defer { try? FileManager.default.removeItem(at: fixture.folder) }
        let page = QualityFixtureAdapter(host: "videos-a.example.com", renditions: Self.renditions(fixture, expires: true))
        let c = Self.coordinator(fixture.folder)
        c.liveResolver = NativeLiveResolver(registry: LiveSiteRegistry(adapters: [page]), session: c.liveHTTPSession)
        let service = Self.service(c)
        let gate = Gate()
        defer { gate.release(); page.willFetch = nil; service.cancel(); c.close() }
        c.setWebVideoQualityDefault(.resolution(height: 360, framesPerSecond: nil))
        try await c.open(.init(source: .url(URL(string: "https://videos-a.example.com/watch/1")!), autoplay: true, enginePreference: .mpv))
        try await Self.until { c.model.media?.height == 360 && c.model.phase == .playing && c.model.position > 1 }

        page.willFetch = { await gate.hold() }
        let switching = Task { @MainActor in try await c.selectWebQuality("720p") }
        try await Self.until { gate.isHeld }
        c.seek(.absolute(10))
        try await Self.until { c.model.media?.height == 360 && c.model.position > 11.5 }
        let reached = c.model.position
        gate.release(); page.willFetch = nil
        try await switching.value
        try await Self.until { c.model.media?.height == 720 && c.model.phase == .playing }
        #expect(c.model.position >= reached - 0.3, "Continues from \(reached), not from the seek target 10: \(c.model.position)")
    }

    /// A seek pressed while another web video opens over a switch in progress belongs to neither: the
    /// first switch on the newly opened video starts where that video is.
    @Test(.enabled(if: enabled), .timeLimit(.minutes(3)))
    func aSeekDuringAnOpenOverASwitchDoesNotReachALaterSwitch() async throws {
        let fixture = try await Self.fixture()
        defer { try? FileManager.default.removeItem(at: fixture.folder) }
        let pageA = QualityFixtureAdapter(host: "videos-a.example.com", renditions: Self.renditions(fixture, expires: false))
        let pageG = QualityFixtureAdapter(host: "videos-g.example.com", renditions: Self.renditions(fixture, expires: false))
        let c = Self.coordinator(fixture.folder)
        c.liveResolver = NativeLiveResolver(registry: LiveSiteRegistry(adapters: [pageA, pageG]), session: c.liveHTTPSession)
        let service = Self.service(c)
        let gate = Gate()
        defer { gate.release(); c.webQualityWillRestore = nil; service.cancel(); c.close() }
        c.setWebVideoQualityDefault(.resolution(height: 360, framesPerSecond: nil))
        try await c.open(.init(source: .url(URL(string: "https://videos-a.example.com/watch/1")!), autoplay: true, enginePreference: .mpv))
        try await Self.until { c.model.media?.height == 360 && c.model.phase == .playing }

        c.webQualityWillRestore = { await gate.hold() }
        let switching = Task { @MainActor in try await c.selectWebQuality("720p") }
        try await Self.until { gate.isHeld }
        let switchGeneration = c.generation
        let opening = Task { @MainActor in
            try await c.open(.init(source: .url(URL(string: "https://videos-g.example.com/watch/7")!), autoplay: false, enginePreference: .mpv))
        }
        for _ in 0..<1000 where c.generation == switchGeneration { await Task.yield() }
        #expect(c.generation != switchGeneration, "The open has started")
        c.seek(.absolute(5))
        gate.release(); c.webQualityWillRestore = nil
        try await opening.value
        await #expect(throws: CancellationError.self) { try await switching.value }
        try await Self.until { c.model.media?.height == 360 && c.model.phase == .paused }

        c.seek(.absolute(15))
        try await Self.until { abs(c.model.position - 15) < 0.2 }
        try await c.selectWebQuality("720p")
        try await Self.until { c.model.media?.height == 720 && c.model.phase == .paused }
        #expect(abs(c.model.position - 15) < 0.5, "The switch starts where the video is: \(c.model.position)")
    }

    /// The secondary subtitle and the A-B loop survive an mpv switch, in mpv itself and in the model.
    @Test(.enabled(if: enabled), .timeLimit(.minutes(3)))
    func theSecondarySubtitleAndTheLoopSurviveASwitch() async throws {
        let fixture = try await Self.fixture()
        defer { try? FileManager.default.removeItem(at: fixture.folder) }
        let page = QualityFixtureAdapter(host: "videos-a.example.com", renditions: Self.renditions(fixture, expires: false))
        let c = Self.coordinator(fixture.folder)
        c.liveResolver = NativeLiveResolver(registry: LiveSiteRegistry(adapters: [page]), session: c.liveHTTPSession)
        let service = Self.service(c)
        defer { service.cancel(); c.close() }
        let second = fixture.folder.appendingPathComponent("08 second subtitle.srt")
        try Data("1\n00:00:00,000 --> 00:00:30,000\nSecond line\n".utf8).write(to: second)
        c.setWebVideoQualityDefault(.resolution(height: 720, framesPerSecond: nil))
        try await c.open(.init(source: .url(URL(string: "https://videos-a.example.com/watch/1")!), autoplay: false, enginePreference: .mpv))
        try await Self.until { c.model.media?.height == 720 && c.model.phase == .paused }

        try await c.addExternalTrack(fixture.subtitle, kind: .subtitle)
        try await c.addExternalTrack(second, kind: .subtitle)
        let tracks = try #require(try await c.mpv?.currentTrackList())
        let primary = try #require(tracks.first { $0.kind == "sub" && $0.externalFilename == fixture.subtitle.path })
        let secondary = try #require(tracks.first { $0.kind == "sub" && $0.externalFilename == second.path })
        c.select(track: FlayerTrackID(kind: .subtitle, raw: String(primary.id)), kind: .subtitle)
        c.selectSecondarySubtitle(FlayerTrackID(kind: .subtitle, raw: String(secondary.id)))
        c.seek(.absolute(4))
        c.setABLoop(.init(start: 4, end: 6))
        try await Self.until {
            let secondaryFile = await Self.secondarySubtitle(c), loopEnd = try? await c.mpv?.propertyDouble("ab-loop-b")
            return secondaryFile == second.path && loopEnd == 6 && c.model.abLoop == .init(start: 4, end: 6)
        }

        try await c.selectWebQuality("360p")
        try await Self.until { c.model.media?.height == 360 && c.model.phase == .paused }
        #expect(try await Self.nativeSelected(c, "sub")?.externalFilename == fixture.subtitle.path, "The primary subtitle")
        #expect(await Self.secondarySubtitle(c) == second.path, "The secondary subtitle")
        let loopA = try? await c.mpv?.propertyDouble("ab-loop-a"), loopB = try? await c.mpv?.propertyDouble("ab-loop-b")
        #expect(loopA == 4 && loopB == 6, "mpv loops 4–6 s: \(String(describing: loopA))–\(String(describing: loopB))")
        try await Self.until { c.model.abLoop == .init(start: 4, end: 6) }
    }

    /// An A-B loop cleared or changed while mpv loads the new stream stays as the user left it, in mpv
    /// and in the model: the loop from before the switch does not come back.
    @Test(.enabled(if: enabled), .timeLimit(.minutes(3)))
    func aLoopChangedDuringAnMPVSwitchIsKept() async throws {
        let fixture = try await Self.fixture()
        defer { try? FileManager.default.removeItem(at: fixture.folder) }
        let page = QualityFixtureAdapter(host: "videos-a.example.com", renditions: Self.renditions(fixture, expires: false))
        let c = Self.coordinator(fixture.folder)
        c.liveResolver = NativeLiveResolver(registry: LiveSiteRegistry(adapters: [page]), session: c.liveHTTPSession)
        let service = Self.service(c)
        defer { c.webQualityWillRestore = nil; service.cancel(); c.close() }
        c.setWebVideoQualityDefault(.resolution(height: 720, framesPerSecond: nil))
        try await c.open(.init(source: .url(URL(string: "https://videos-a.example.com/watch/1")!), autoplay: false, enginePreference: .mpv))
        try await Self.until { c.model.media?.height == 720 && c.model.phase == .paused }
        c.seek(.absolute(4))
        c.setABLoop(.init(start: 4, end: 6))
        try await Self.until { (try? await c.mpv?.propertyDouble("ab-loop-b")) == 6 && c.model.abLoop == .init(start: 4, end: 6) }

        // Cleared while mpv loads 360p.
        c.webQualityWillRestore = {
            c.setABLoop(.init())
            for _ in 0..<100 where c.model.abLoop != .init() { try? await Task.sleep(nanoseconds: 20_000_000) }
        }
        try await c.selectWebQuality("360p")
        c.webQualityWillRestore = nil
        try await Self.until { c.model.media?.height == 360 && c.model.phase == .paused }
        try await Task.sleep(nanoseconds: 500_000_000)
        let clearedA = try? await c.mpv?.propertyString("ab-loop-a"), clearedB = try? await c.mpv?.propertyString("ab-loop-b")
        #expect(clearedA == "no" && clearedB == "no", "mpv has no loop: \(String(describing: clearedA))–\(String(describing: clearedB))")
        #expect(c.model.abLoop == .init(), "\(c.model.abLoop)")

        // A new loop set while mpv loads 720p.
        c.webQualityWillRestore = {
            c.setABLoop(.init(start: 8, end: 10))
            for _ in 0..<100 where c.model.abLoop.end != 10 { try? await Task.sleep(nanoseconds: 20_000_000) }
        }
        try await c.selectWebQuality("720p")
        c.webQualityWillRestore = nil
        try await Self.until { c.model.media?.height == 720 && c.model.phase == .paused }
        let loopA = try? await c.mpv?.propertyDouble("ab-loop-a"), loopB = try? await c.mpv?.propertyDouble("ab-loop-b")
        #expect(loopA == 8 && loopB == 10, "mpv loops 8–10 s: \(String(describing: loopA))–\(String(describing: loopB))")
        try await Self.until { c.model.abLoop == .init(start: 8, end: 10) }
    }

    /// Changing the engine (播放内核) while a quality switch loads the new stream reopens the video where
    /// it is: at a seek made during the switch while mpv still shows the stream being replaced, and at the
    /// carried position while the system engine's new item reports its own start. (A subtitle added on the
    /// system engine waits for the switch: `aSubtitleDroppedDuringASystemEngineSwitchReopensWhereTheVideoIs`.)
    @Test(.enabled(if: enabled), .timeLimit(.minutes(3)))
    func anEngineSwitchDuringAQualitySwitchKeepsThePosition() async throws {
        let fixture = try await Self.fixture()
        defer { try? FileManager.default.removeItem(at: fixture.folder) }
        let page = QualityFixtureAdapter(host: "videos-a.example.com", renditions: Self.renditions(fixture, expires: false))
        let c = Self.coordinator(fixture.folder)
        c.liveResolver = NativeLiveResolver(registry: LiveSiteRegistry(adapters: [page]), session: c.liveHTTPSession)
        c.avEngine.muted = true
        let service = Self.service(c)
        let gate = Gate()
        defer { gate.release(); c.webQualityWillRestore = nil; service.cancel(); c.close() }
        c.setWebVideoQualityDefault(.resolution(height: 360, framesPerSecond: nil))
        try await c.open(.init(source: .url(URL(string: "https://videos-a.example.com/watch/1")!), autoplay: false, enginePreference: .mpv))
        try await Self.until { c.model.media?.height == 360 && c.model.phase == .paused }

        // mpv: a seek to 12 s while it loads 720p, then the system engine.
        c.webQualityWillRestore = { c.seek(.absolute(12)); await gate.hold() }
        let switching = Task { @MainActor in try await c.selectWebQuality("720p") }
        try await Self.until { gate.isHeld }
        try await Task.sleep(nanoseconds: 300_000_000)
        try await c.switchEngine(.avfoundation)
        gate.release(); c.webQualityWillRestore = nil
        await #expect(throws: CancellationError.self, "The engine switch supersedes the quality switch") { try await switching.value }
        try await Self.until { c.model.engine == .avfoundation && c.model.media?.height == 360 && c.model.phase == .paused }
        #expect(abs(c.model.position - 12) < 0.5, "Reopened at the seek made during the switch: \(c.model.position)")

        // System engine: the 720p item loads from its start; switching to mpv then reopens at 12 s.
        let engineSwitch = Observed<Task<Void, Error>>()
        c.webQualityWillRestore = {
            for _ in 0..<100 where c.model.position > 1 { try? await Task.sleep(nanoseconds: 20_000_000) }
            let generation = c.generation
            engineSwitch.value = Task { @MainActor in try await c.switchEngine(.mpv) }
            for _ in 0..<1000 where c.generation == generation { await Task.yield() }
        }
        await #expect(throws: CancellationError.self, "The engine switch supersedes the quality switch") { try await c.selectWebQuality("720p") }
        c.webQualityWillRestore = nil
        let reopening = try #require(engineSwitch.value)
        try await reopening.value
        try await Self.until { c.model.engine == .mpv && c.model.media?.height == 360 && c.model.phase == .paused }
        #expect(abs(c.model.position - 12) < 0.5, "Reopened where the video was: \(c.model.position)")
    }

    /// Picking a quality while the "next up" countdown runs at the end of a web video is a choice made
    /// on this video, as a seek is: the countdown stops, the switch completes, and the queue stays.
    @Test(.enabled(if: enabled), .timeLimit(.minutes(3)))
    func aQualityPickDuringTheNextUpCountdownStaysOnTheVideo() async throws {
        let fixture = try await Self.fixture()
        defer { try? FileManager.default.removeItem(at: fixture.folder) }
        let page = QualityFixtureAdapter(host: "videos-a.example.com", renditions: Self.renditions(fixture, expires: false))
        let c = Self.coordinator(fixture.folder)
        c.liveResolver = NativeLiveResolver(registry: LiveSiteRegistry(adapters: [page]), session: c.liveHTTPSession)
        let service = Self.service(c)
        let gate = Gate()
        defer { gate.release(); c.webQualityWillRestore = nil; service.cancel(); c.close() }
        c.configuration.autoAdvanceDelay = 2
        c.setWebVideoQualityDefault(.resolution(height: 360, framesPerSecond: nil))
        let url = URL(string: "https://videos-a.example.com/watch/1")!
        try await c.open(.init(source: .url(url), autoplay: true, enginePreference: .mpv))
        try await Self.until { c.model.media?.height == 360 && c.model.phase == .playing }
        // The queue: this video, then a local file.
        c.playlist.load(sources: [MediaSource(url: url, kind: .url, title: "Quality fixture"), MediaSource(url: fixture.r480)])
        c.seek(.absolute(28))
        try await Self.until(seconds: 20) { c.model.phase == .ended && c.autoAdvance.isCounting }

        c.webQualityWillRestore = { await gate.hold() }
        let switching = Task { @MainActor in try await c.selectWebQuality("720p") }
        try await Self.until { gate.isHeld }
        #expect(!c.autoAdvance.isCounting, "The pick stops the countdown")
        // Past the countdown's deadline while mpv loads 720p.
        try await Task.sleep(nanoseconds: 3_000_000_000)
        gate.release(); c.webQualityWillRestore = nil
        try await switching.value
        try await Self.until { c.model.media?.height == 720 }
        #expect(c.model.media?.sourceURL == url && c.playlist.currentItem?.url == url, "Still on the web video: \(String(describing: c.model.media?.sourceURL))")
        #expect(c.webQualityChoice == .resolution(height: 720, framesPerSecond: 0) && c.webQuality.selectedEntryID == "720p")
    }

    /// A subtitle or audio file added while mpv loads the new stream (dropped on the window) goes into
    /// the stream the switch leaves playing and is selected there; it neither fails nor disappears.
    @Test(.enabled(if: enabled), .timeLimit(.minutes(3)))
    func aTrackAddedDuringAnMPVSwitchGoesToTheNewStream() async throws {
        let fixture = try await Self.fixture()
        defer { try? FileManager.default.removeItem(at: fixture.folder) }
        let page = QualityFixtureAdapter(host: "videos-a.example.com", renditions: Self.renditions(fixture, expires: false))
        let c = Self.coordinator(fixture.folder)
        c.liveResolver = NativeLiveResolver(registry: LiveSiteRegistry(adapters: [page]), session: c.liveHTTPSession)
        let service = Self.service(c)
        let gate = Gate()
        defer { gate.release(); c.webQualityWillRestore = nil; service.cancel(); c.close() }
        c.setWebVideoQualityDefault(.resolution(height: 360, framesPerSecond: nil))
        try await c.open(.init(source: .url(URL(string: "https://videos-a.example.com/watch/1")!), autoplay: false, enginePreference: .mpv))
        try await Self.until { c.model.media?.height == 360 && c.model.phase == .paused }

        c.webQualityWillRestore = { await gate.hold() }
        let switching = Task { @MainActor in try await c.selectWebQuality("720p") }
        try await Self.until { gate.isHeld }
        let subtitle = Task { @MainActor in try await c.addExternalTrack(fixture.subtitle, kind: .subtitle) }
        let audio = Task { @MainActor in try await c.addExternalTrack(fixture.commentary, kind: .audio) }
        try await Task.sleep(nanoseconds: 300_000_000)
        gate.release(); c.webQualityWillRestore = nil
        try await switching.value
        try await subtitle.value
        try await audio.value
        try await Self.until { c.model.media?.height == 720 }
        #expect(try await Self.nativeSelected(c, "sub")?.externalFilename == fixture.subtitle.path, "The subtitle is in the new stream and selected")
        #expect(try await Self.nativeSelected(c, "audio")?.externalFilename == fixture.commentary.path, "The audio file is in the new stream and selected")
        try await Self.until { Self.selected(c, .subtitle)?.isExternal == true }

        // A secondary subtitle (加载次字幕, through the command runtime's loader) loaded right after mpv
        // was handed the 360p stream goes to the new stream as well.
        let second = fixture.folder.appendingPathComponent("08 second subtitle.srt")
        try Data("1\n00:00:00,000 --> 00:00:30,000\nSecond line\n".utf8).write(to: second)
        let loader = try #require(c.commandRuntime?.secondarySubtitleLoader)
        let secondaryGate = Gate()
        defer { secondaryGate.release() }
        let secondary = Observed<Task<Void, Error>>()
        c.webQualityWillRestore = {
            secondary.value = Task { @MainActor in try await loader(second) }
            await secondaryGate.hold()
        }
        let back = Task { @MainActor in try await c.selectWebQuality("360p") }
        try await Self.until { secondaryGate.isHeld }
        try await Task.sleep(nanoseconds: 300_000_000)
        secondaryGate.release(); c.webQualityWillRestore = nil
        try await back.value
        try await #require(secondary.value).value
        try await Self.until { c.model.media?.height == 360 }
        // The playback snapshot reads mpv's observed properties, which follow a change by an event
        // (a track list read goes to mpv itself): the selection is waited for, not sampled once.
        try await Self.until { await Self.secondarySubtitle(c) == second.path }
        let loadedSecondary = await Self.secondarySubtitle(c)
        #expect(loadedSecondary == second.path, "The secondary subtitle is in the new stream: \(String(describing: loadedSecondary))")
    }

    /// With 无缝播放 › 预读 on, the next local item of the queue stays preloaded in mpv after a quality
    /// switch, and after a switch that fell back, as after an open.
    @Test(.enabled(if: enabled), .timeLimit(.minutes(3)))
    func aSwitchKeepsTheNextLocalItemPreloaded() async throws {
        let fixture = try await Self.fixture()
        defer { try? FileManager.default.removeItem(at: fixture.folder) }
        let page = QualityFixtureAdapter(host: "videos-a.example.com", renditions: Self.renditions(fixture, expires: false))
        let c = Self.coordinator(fixture.folder)
        c.liveResolver = NativeLiveResolver(registry: LiveSiteRegistry(adapters: [page]), session: c.liveHTTPSession)
        let service = Self.service(c)
        defer { c.preloadsNextItem = false; service.cancel(); c.close() }
        c.setWebVideoQualityDefault(.resolution(height: 360, framesPerSecond: nil))
        let url = URL(string: "https://videos-a.example.com/watch/1")!
        try await c.open(.init(source: .url(url), autoplay: false, enginePreference: .mpv))
        try await Self.until { c.model.media?.height == 360 && c.model.phase == .paused }
        // The queue: this video, then a local file, which mpv preloads.
        c.playlist.load(sources: [MediaSource(url: url, kind: .url, title: "Quality fixture"), MediaSource(url: fixture.r480)])
        c.preloadsNextItem = true
        try await Self.until { await c.mpv?.isPreloaded(fixture.r480) == true }

        try await c.selectWebQuality("720p")
        try await Self.until { c.model.media?.height == 720 && c.model.phase == .paused }
        try await Self.until { await c.mpv?.isPreloaded(fixture.r480) == true }

        do {
            try await c.selectWebQuality("240p")
            Issue.record("Switching to a file that is not a video must fail")
        } catch let error as FlayerError {
            #expect(error.message == "无法切换到 240p，已恢复 720p", "\(error.message)")
        }
        try await Self.until { c.model.media?.height == 720 && c.model.phase == .paused }
        try await Self.until { await c.mpv?.isPreloaded(fixture.r480) == true }
    }

    /// Subtitle, secondary-subtitle and audio-track choices made while mpv loads the new stream (the
    /// menus still list the stream being replaced) are the ones the new stream plays with: the
    /// selection from before the switch does not come back.
    @Test(.enabled(if: enabled), .timeLimit(.minutes(3)))
    func trackChoicesMadeDuringAnMPVSwitchAreKept() async throws {
        let fixture = try await Self.fixture(severalAudioTracks: true)
        defer { try? FileManager.default.removeItem(at: fixture.folder) }
        let page = QualityFixtureAdapter(host: "videos-a.example.com", renditions: Self.renditions(fixture, expires: false))
        let c = Self.coordinator(fixture.folder)
        c.liveResolver = NativeLiveResolver(registry: LiveSiteRegistry(adapters: [page]), session: c.liveHTTPSession)
        let service = Self.service(c)
        defer { c.webQualityWillRestore = nil; service.cancel(); c.close() }
        let second = fixture.folder.appendingPathComponent("08 second subtitle.srt")
        try Data("1\n00:00:00,000 --> 00:00:30,000\nSecond line\n".utf8).write(to: second)
        c.setWebVideoQualityDefault(.resolution(height: 720, framesPerSecond: nil))
        try await c.open(.init(source: .url(URL(string: "https://videos-a.example.com/watch/1")!), autoplay: false, enginePreference: .mpv))
        try await Self.until { c.model.media?.height == 720 && c.model.phase == .paused && c.model.tracks.filter { $0.id.kind == .audio }.count == 3 }

        // Before the switch: the subtitle file, the second file as secondary subtitle, the Japanese commentary.
        try await c.addExternalTrack(fixture.subtitle, kind: .subtitle)
        try await c.addExternalTrack(second, kind: .subtitle)
        let tracks = try #require(try await c.mpv?.currentTrackList())
        let first = try #require(tracks.first { $0.kind == "sub" && $0.externalFilename == fixture.subtitle.path })
        let secondary = try #require(tracks.first { $0.kind == "sub" && $0.externalFilename == second.path })
        c.select(track: FlayerTrackID(kind: .subtitle, raw: String(first.id)), kind: .subtitle)
        c.selectSecondarySubtitle(FlayerTrackID(kind: .subtitle, raw: String(secondary.id)))
        let commentary = try #require(c.model.tracks.first { $0.id.kind == .audio && $0.language == "jpn" && $0.title == "Commentary" })
        c.select(track: commentary.id, kind: .audio)
        try await Self.until {
            let audio = try? await Self.nativeSelected(c, "audio"), primaryFile = await Self.primarySubtitle(c), secondaryFile = await Self.secondarySubtitle(c)
            return audio?.title == "Commentary" && primaryFile == fixture.subtitle.path && secondaryFile == second.path
        }

        // While mpv loads 360p: subtitles off, no secondary subtitle, the English track, each picked from
        // the menus, which still list the 720p stream.
        let english = try #require(c.model.tracks.first { $0.id.kind == .audio && $0.language == "eng" })
        c.webQualityWillRestore = {
            c.select(track: nil, kind: .subtitle)
            c.selectSecondarySubtitle(nil)
            c.select(track: english.id, kind: .audio)
            try? await Task.sleep(nanoseconds: 300_000_000)
        }
        try await c.selectWebQuality("360p")
        c.webQualityWillRestore = nil
        try await Self.until { c.model.media?.height == 360 && c.model.phase == .paused }
        let sid = try? await c.mpv?.propertyString("sid"), offSecondary = await Self.secondarySubtitle(c)
        #expect(sid == "no", "Subtitles stay off: sid \(String(describing: sid))")
        #expect(offSecondary == nil, "No secondary subtitle: \(String(describing: offSecondary))")
        let audio = try #require(try await Self.nativeSelected(c, "audio"))
        #expect(audio.language == "eng" && audio.title == "Stereo" && !audio.external, "\(audio.language) \(audio.title)")
        try await Self.until { c.model.selectedTracks[.subtitle] == nil && c.model.secondarySubtitle == nil && Self.selected(c, .audio)?.language == "eng" }
        #expect(try await c.mpv?.currentTrackList().filter { $0.kind == "sub" && $0.external }.count == 2, "Both subtitle files are still there to pick")

        // While mpv loads 720p: the second file as the subtitle, the first as secondary, the commentary,
        // by the 360p stream's track numbers.
        let listed = try #require(try await c.mpv?.currentTrackList())
        let secondFile = try #require(listed.first { $0.kind == "sub" && $0.externalFilename == second.path })
        let firstFile = try #require(listed.first { $0.kind == "sub" && $0.externalFilename == fixture.subtitle.path })
        let commentaryHere = try #require(c.model.tracks.first { $0.id.kind == .audio && $0.language == "jpn" && $0.title == "Commentary" })
        c.webQualityWillRestore = {
            c.select(track: FlayerTrackID(kind: .subtitle, raw: String(secondFile.id)), kind: .subtitle)
            c.selectSecondarySubtitle(FlayerTrackID(kind: .subtitle, raw: String(firstFile.id)))
            c.select(track: commentaryHere.id, kind: .audio)
            try? await Task.sleep(nanoseconds: 300_000_000)
        }
        try await c.selectWebQuality("720p")
        c.webQualityWillRestore = nil
        try await Self.until { c.model.media?.height == 720 && c.model.phase == .paused }
        let pickedPrimary = await Self.primarySubtitle(c), pickedSecondary = await Self.secondarySubtitle(c)
        #expect(pickedPrimary == second.path, "The subtitle picked during the switch: \(String(describing: pickedPrimary))")
        #expect(pickedSecondary == fixture.subtitle.path, "The secondary subtitle picked during the switch: \(String(describing: pickedSecondary))")
        let picked = try #require(try await Self.nativeSelected(c, "audio"))
        #expect(picked.language == "jpn" && picked.title == "Commentary" && !picked.external, "\(picked.language) \(picked.title)")

        // mpv carries the audio selection over to the next load (by its number or its language), so the pick
        // below is one neither gives. With English selected on 720p (1), while mpv loads 360p: the Japanese
        // commentary (3 on 720p, 2 on 360p, where 1 is Japanese stereo and English is 3).
        try await Self.until { Self.selected(c, .audio)?.title == "Commentary" }
        let english720 = try #require(c.model.tracks.first { $0.id.kind == .audio && $0.language == "eng" })
        c.select(track: english720.id, kind: .audio)
        try await Self.until { (try? await Self.nativeSelected(c, "audio"))?.language == "eng" && Self.selected(c, .audio)?.language == "eng" }
        let commentary720 = try #require(c.model.tracks.first { $0.id.kind == .audio && $0.language == "jpn" && $0.title == "Commentary" })
        c.webQualityWillRestore = {
            c.select(track: commentary720.id, kind: .audio)
            try? await Task.sleep(nanoseconds: 300_000_000)
        }
        try await c.selectWebQuality("360p")
        c.webQualityWillRestore = nil
        try await Self.until { c.model.media?.height == 360 && c.model.phase == .paused }
        let commentary360 = try #require(try await Self.nativeSelected(c, "audio"))
        #expect(commentary360.language == "jpn" && commentary360.title == "Commentary" && !commentary360.external,
                "\(commentary360.language) \(commentary360.title)")

        // Audio turned off while mpv loads 720p stays off on the new stream.
        c.webQualityWillRestore = {
            c.select(track: nil, kind: .audio)
            try? await Task.sleep(nanoseconds: 300_000_000)
        }
        try await c.selectWebQuality("720p")
        c.webQualityWillRestore = nil
        try await Self.until { c.model.media?.height == 720 && c.model.phase == .paused }
        let aid = try? await c.mpv?.propertyString("aid")
        #expect(aid == "no", "Audio stays off: aid \(String(describing: aid))")
        try await Self.until { c.model.selectedTracks[.audio] == nil }
    }

    /// While mpv loads the new stream the model shows each track choice at once (the menus' check marks),
    /// so the subtitle toggle and the cycle commands pressed twice act on what the first press chose.
    @Test(.enabled(if: enabled), .timeLimit(.minutes(3)))
    func theModelShowsTrackChoicesMadeDuringAnMPVSwitch() async throws {
        let fixture = try await Self.fixture(severalAudioTracks: true)
        defer { try? FileManager.default.removeItem(at: fixture.folder) }
        let (c, service, files) = try await Self.threeSubtitleSwitch(fixture)
        defer { c.webQualityWillRestore = nil; service.cancel(); c.close() }
        func perform(_ id: String) { c.perform(FlayerCommandID(rawValue: "flayer.menu." + id)) }
        let toggleSubtitles = "101_0_10_1", cycleSubtitle = "101_0_10_0_4"

        // While mpv loads 360p, 显示字幕 twice: the first press turns subtitles off and the check mark
        // follows at once; the second turns them back on.
        let shownOff = Observed<Bool>()
        c.webQualityWillRestore = {
            perform(toggleSubtitles)
            shownOff.value = c.model.selectedTracks[.subtitle] == nil
            perform(toggleSubtitles)
            try? await Task.sleep(nanoseconds: 300_000_000)
        }
        try await c.selectWebQuality("360p")
        c.webQualityWillRestore = nil
        try await Self.until { c.model.media?.height == 360 && c.model.phase == .paused }
        #expect(shownOff.value == true, "The model shows subtitles off after the first press")
        let toggled = await Self.primarySubtitle(c)
        #expect(toggled == files[0].path, "Two presses leave the subtitle on: \(String(describing: toggled))")

        // While mpv loads 720p, 依次选择字幕 twice moves two subtitle tracks on: from the first file to the third.
        c.select(track: FlayerTrackID(kind: .subtitle, raw: String(try await Self.subtitleID(c, files[0]))), kind: .subtitle)
        try await Self.until { await Self.primarySubtitle(c) == files[0].path && Self.selected(c, .subtitle)?.isExternal == true }
        c.webQualityWillRestore = {
            perform(cycleSubtitle)
            perform(cycleSubtitle)
            try? await Task.sleep(nanoseconds: 300_000_000)
        }
        try await c.selectWebQuality("720p")
        c.webQualityWillRestore = nil
        try await Self.until { c.model.media?.height == 720 && c.model.phase == .paused }
        let cycled = await Self.primarySubtitle(c)
        #expect(cycled == files[2].path, "Two presses move two tracks on: \(String(describing: cycled))")
    }

    /// Track choices made while an mpv switch selects the tracks it carries, and once it has adopted the
    /// new stream (until the switch is over), are the ones the new stream plays with.
    @Test(.enabled(if: enabled), .timeLimit(.minutes(3)))
    func trackChoicesMadeAsAnMPVSwitchFinishesAreApplied() async throws {
        let fixture = try await Self.fixture(severalAudioTracks: true)
        defer { try? FileManager.default.removeItem(at: fixture.folder) }
        let (c, service, files) = try await Self.threeSubtitleSwitch(fixture)
        defer { c.webQualityWillAdopt = nil; c.webQualityWillCommit = nil; service.cancel(); c.close() }

        // While the switch to 360p selects the tracks it carries (the first file, English): the second file
        // and the Japanese commentary, picked from the menus (which still list the 720p stream).
        try await Self.until { Self.selected(c, .audio)?.language == "eng" }
        let secondHere = try await Self.subtitleID(c, files[1])
        let commentary = try #require(c.model.tracks.first { $0.id.kind == .audio && $0.language == "jpn" && $0.title == "Commentary" })
        let adoptPicks = FetchCounter()
        c.webQualityWillAdopt = {
            guard adoptPicks.next() == 1 else { return }
            c.select(track: FlayerTrackID(kind: .subtitle, raw: String(secondHere)), kind: .subtitle)
            c.select(track: commentary.id, kind: .audio)
        }
        try await c.selectWebQuality("360p")
        c.webQualityWillAdopt = nil
        try await Self.until { c.model.media?.height == 360 && c.model.phase == .paused }
        let adoptedSubtitle = await Self.primarySubtitle(c)
        #expect(adoptedSubtitle == files[1].path, "The subtitle picked as the switch selected its tracks: \(String(describing: adoptedSubtitle))")
        let adoptedAudio = try #require(try await Self.nativeSelected(c, "audio"))
        #expect(adoptedAudio.language == "jpn" && adoptedAudio.title == "Commentary", "\(adoptedAudio.language) \(adoptedAudio.title)")

        // Once the switch to 720p has its stream playing (with the second file and the commentary), just
        // before it records the new quality: the first file and the Japanese stereo track, picked from the
        // menus (which list the new stream now).
        c.webQualityWillCommit = {
            guard let file = try? await Self.subtitleID(c, files[0]),
                  let stereo = c.model.tracks.first(where: { $0.id.kind == .audio && $0.language == "jpn" && $0.title == "Stereo" }) else {
                Issue.record("The new stream lists the first file and the Japanese stereo track"); return
            }
            c.select(track: FlayerTrackID(kind: .subtitle, raw: String(file)), kind: .subtitle)
            c.select(track: stereo.id, kind: .audio)
        }
        try await c.selectWebQuality("720p")
        c.webQualityWillCommit = nil
        try await Self.until { c.model.media?.height == 720 && !c.webQuality.isSwitching }
        try await Self.until { await Self.primarySubtitle(c) == files[0].path }
        try await Self.until {
            let audio = try? await Self.nativeSelected(c, "audio")
            return audio?.language == "jpn" && audio?.title == "Stereo"
        }
    }

    /// A subtitle dropped on the system engine while a switch loads the new item waits for the switch,
    /// then reopens the video in mpv with the subtitle where the video is: here at a seek made once the
    /// new item could play. When the switch is over, the position reads that seek target.
    @Test(.enabled(if: enabled), .timeLimit(.minutes(3)))
    func aSubtitleDroppedDuringASystemEngineSwitchReopensWhereTheVideoIs() async throws {
        let fixture = try await Self.fixture()
        defer { try? FileManager.default.removeItem(at: fixture.folder) }
        let page = QualityFixtureAdapter(host: "videos-a.example.com", renditions: Self.renditions(fixture, expires: false))
        let c = Self.coordinator(fixture.folder)
        c.liveResolver = NativeLiveResolver(registry: LiveSiteRegistry(adapters: [page]), session: c.liveHTTPSession)
        c.avEngine.muted = true
        let service = Self.service(c)
        defer { c.webQualityWillRestore = nil; service.cancel(); c.close() }
        c.setWebVideoQualityDefault(.resolution(height: 720, framesPerSecond: nil))
        try await c.open(.init(source: .url(URL(string: "https://videos-a.example.com/watch/1")!), autoplay: false, enginePreference: .avfoundation))
        try await Self.until { c.model.engine == .avfoundation && c.model.media?.height == 720 && c.model.phase == .paused }
        c.seek(.absolute(19))
        try await Self.until { abs(c.model.position - 19) < 0.3 }

        // Once the 360p item can play (at 19 s), a seek to 17 s (it decodes from the keyframe at 10 s to
        // get there) and a subtitle dropped on the window.
        let adding = Observed<Task<Void, Error>>()
        c.webQualityWillRestore = {
            for _ in 0..<250 where c.avEngine.player.currentItem?.status != .readyToPlay { try? await Task.sleep(nanoseconds: 20_000_000) }
            c.seek(.absolute(17))
            adding.value = Task { @MainActor in try await c.addExternalTrack(fixture.subtitle, kind: .subtitle) }
            // The seek and the add start while the switch is in progress.
            for _ in 0..<20 { await Task.yield() }
        }
        try await c.selectWebQuality("360p")
        c.webQualityWillRestore = nil
        #expect(abs(c.model.position - 17) < 0.5, "When the switch is over the video is at the seek target: \(c.model.position)")
        try await #require(adding.value).value
        try await Self.until { c.model.engine == .mpv && c.model.media?.height == 360 && c.model.phase == .paused }
        #expect(abs(c.model.position - 17) < 0.5, "The subtitle reopened the video in mpv where it was: \(c.model.position)")
        #expect(try await Self.nativeSelected(c, "sub")?.externalFilename == fixture.subtitle.path)
    }

    /// After a system-engine switch and its way back have both failed, the video is where the switch
    /// carried it: changing the engine (播放内核), and a subtitle dropped during the switch (which reopens
    /// the video in mpv once the switch is over), reopen it there rather than at 0:00.
    @Test(.enabled(if: enabled), .timeLimit(.minutes(3)))
    func aFailedSystemEngineSwitchKeepsThePositionForAnEngineChange() async throws {
        let fixture = try await Self.fixture()
        defer { try? FileManager.default.removeItem(at: fixture.folder) }
        // The page's own copies, so one can go missing.
        let files = RenditionLeases(fixture, name: "videos-h").next()
        let page = QualityFixtureAdapter(host: "videos-h.example.com", renditions: Self.renditions(files, expires: false))
        let c = Self.coordinator(fixture.folder)
        c.liveResolver = NativeLiveResolver(registry: LiveSiteRegistry(adapters: [page]), session: c.liveHTTPSession)
        c.avEngine.muted = true
        let service = Self.service(c)
        defer { c.webQualityWillRestore = nil; service.cancel(); c.close() }
        c.setWebVideoQualityDefault(.resolution(height: 720, framesPerSecond: nil))
        try await c.open(.init(source: .url(URL(string: "https://videos-h.example.com/watch/9")!), autoplay: false, enginePreference: .avfoundation))
        try await Self.until { c.model.engine == .avfoundation && c.model.media?.height == 720 && c.model.phase == .paused }
        c.seek(.absolute(8))
        try await Self.until { abs(c.model.position - 8) < 0.3 }

        // The switch and the way back fail; then the engine is changed.
        try FileManager.default.removeItem(at: files.r720)
        do {
            try await c.selectWebQuality("240p")
            Issue.record("Neither the broken rendition nor the missing 720p file can play")
        } catch let error as FlayerError {
            #expect(error.message == "无法切换到 240p，也无法恢复原清晰度", "\(error.message)")
        }
        try FileManager.default.copyItem(at: fixture.r720, to: files.r720)
        try await c.switchEngine(.mpv)
        try await Self.until { c.model.engine == .mpv && c.model.media?.height == 720 && c.model.phase == .paused }
        #expect(abs(c.model.position - 8) < 0.5, "Reopened where the video was: \(c.model.position)")

        // Back on the system engine. A subtitle dropped while the failing switch loads waits for it and
        // then reopens the video in mpv with the subtitle.
        try await c.switchEngine(.avfoundation)
        try await Self.until { c.model.engine == .avfoundation && c.model.media?.height == 720 && c.model.phase == .paused && abs(c.model.position - 8) < 0.5 }
        try FileManager.default.removeItem(at: files.r720)
        let loads = FetchCounter()
        let adding = Observed<Task<Void, Error>>()
        c.webQualityWillRestore = {
            if loads.next() == 1 {
                adding.value = Task { @MainActor in try await c.addExternalTrack(fixture.subtitle, kind: .subtitle) }
                return
            }
            // The way back has failed on the missing file; the reopen afterwards finds it again.
            for _ in 0..<250 where !Self.hasFailed(c.avEngine.state) { try? await Task.sleep(nanoseconds: 20_000_000) }
            try? FileManager.default.copyItem(at: fixture.r720, to: files.r720)
        }
        do {
            try await c.selectWebQuality("240p")
            Issue.record("Neither the broken rendition nor the missing 720p file can play")
        } catch let error as FlayerError {
            #expect(error.message == "无法切换到 240p，也无法恢复原清晰度", "\(error.message)")
        }
        c.webQualityWillRestore = nil
        try await #require(adding.value).value
        try await Self.until { c.model.engine == .mpv && c.model.media?.height == 720 && c.model.phase == .paused }
        #expect(abs(c.model.position - 8) < 0.5, "The subtitle reopened the video in mpv where it was: \(c.model.position)")
        #expect(try await Self.nativeSelected(c, "sub")?.externalFilename == fixture.subtitle.path)
    }

    /// On the system engine the quality checked in the menu is the choice in effect also when it came
    /// from 网页视频默认清晰度 (which names no frame rate): picking it is no error, and after a failed
    /// stream it reloads the rendition the system engine plays for it.
    @Test(.enabled(if: enabled), .timeLimit(.minutes(3)))
    func theSystemEngineTakesTheCheckedDefaultQualityAsTheChoiceInEffect() async throws {
        let fixture = try await Self.fixture()
        defer { try? FileManager.default.removeItem(at: fixture.folder) }
        let top = try await Self.topPairVideo(fixture)
        // The page's own copies, so one can go missing.
        let files = RenditionLeases(fixture, name: "videos-p").next()
        let page = QualityFixtureAdapter(host: "videos-p.example.com") { Self.items(files, expiresAt: nil, topPair: top) }
        let c = Self.coordinator(fixture.folder)
        c.liveResolver = NativeLiveResolver(registry: LiveSiteRegistry(adapters: [page]), session: c.liveHTTPSession)
        c.avEngine.muted = true
        let messages = MessageLog(c)
        defer { c.close() }
        c.setWebVideoQualityDefault(.resolution(height: 1080, framesPerSecond: nil))
        try await c.open(.init(source: .url(URL(string: "https://videos-p.example.com/watch/8")!), autoplay: false, enginePreference: .avfoundation))
        try await Self.until { c.model.engine == .avfoundation && c.model.media?.height == 720 && c.model.phase == .paused }
        #expect(c.webQuality.selectedEntryID == "1080p" && c.webQuality.playingEntryID == "720p" && c.avEngine.currentSource?.url == files.r720)
        try await Self.until { messages.values.contains("系统内核无法播放 1080p，已改用 720p") }

        // The checked 1080p plays as 720p already: picking it changes nothing and is no error.
        try await c.selectWebQuality("1080p")
        #expect(c.avEngine.currentSource?.url == files.r720 && !c.webQuality.isSwitching && c.webQuality.selectedEntryID == "1080p")

        // The stream fails (a switch and the way back both fail); picking the checked 1080p recovers it.
        try FileManager.default.removeItem(at: files.r720)
        do {
            try await c.selectWebQuality("240p")
            Issue.record("Neither the broken rendition nor the missing 720p file can play")
        } catch let error as FlayerError {
            #expect(error.message == "无法切换到 240p，也无法恢复原清晰度", "\(error.message)")
        }
        try FileManager.default.copyItem(at: fixture.r720, to: files.r720)
        let reported = messages.values.count
        try await c.selectWebQuality("1080p")
        try await Self.until { c.model.media?.height == 720 && c.model.phase == .paused }
        #expect(c.avEngine.currentSource?.url == files.r720 && c.webQuality.playingEntryID == "720p" && c.webQuality.selectedEntryID == "1080p")
        try await Self.until { messages.values.dropFirst(reported).contains("系统内核无法播放 1080p，已改用 720p") }
    }

    /// The same with 网页视频默认清晰度 above every entry (1440p checks the nearest lower, 1080p) and with
    /// a remembered choice of another frame rate (1080p60 on a video that offers 1080p only): once the
    /// stream has failed, picking the checked entry is no error and reloads the rendition the system
    /// engine plays for it.
    @Test(.enabled(if: enabled), .timeLimit(.minutes(3)))
    func theSystemEngineTakesTheNearestOrOtherFrameRateCheckedQualityAsTheChoiceInEffect() async throws {
        let fixture = try await Self.fixture()
        defer { try? FileManager.default.removeItem(at: fixture.folder) }
        let top = try await Self.topPairVideo(fixture)
        // The page's own copies, so one can go missing.
        let files = RenditionLeases(fixture, name: "videos-t").next()
        let page = QualityFixtureAdapter(host: "videos-t.example.com") { Self.items(files, expiresAt: nil, topPair: top) }
        let c = Self.coordinator(fixture.folder)
        c.liveResolver = NativeLiveResolver(registry: LiveSiteRegistry(adapters: [page]), session: c.liveHTTPSession)
        c.avEngine.muted = true
        defer { c.close() }
        let choices: [(label: String, setUp: () -> Void)] = [
            ("default 1440p", { c.setWebVideoQualityDefault(.resolution(height: 1440, framesPerSecond: nil)) }),
            ("remembered 1080p60", {
                c.setWebVideoQualityDefault(.resolution(height: 720, framesPerSecond: nil))
                c.webQualityChoice = .resolution(height: 1080, framesPerSecond: 60)
            }),
        ]
        for choice in choices {
            choice.setUp()
            try await c.open(.init(source: .url(URL(string: "https://videos-t.example.com/watch/7")!), autoplay: false, enginePreference: .avfoundation))
            try await Self.until { c.model.engine == .avfoundation && c.model.media?.height == 720 && c.model.phase == .paused }
            #expect(c.webQuality.selectedEntryID == "1080p" && c.webQuality.playingEntryID == "720p", "\(choice.label): \(String(describing: c.webQuality.selectedEntryID))")

            // The stream fails first (a switch and the way back both fail), so the pick below is made
            // against the choice the video opened with.
            try FileManager.default.removeItem(at: files.r720)
            do {
                try await c.selectWebQuality("240p")
                Issue.record("Neither the broken rendition nor the missing 720p file can play")
            } catch let error as FlayerError {
                #expect(error.message == "无法切换到 240p，也无法恢复原清晰度", "\(error.message)")
            }
            try FileManager.default.copyItem(at: fixture.r720, to: files.r720)
            do { try await c.selectWebQuality("1080p") }
            catch { Issue.record("\(choice.label): picking the checked 1080p failed: \((error as? FlayerError)?.message ?? "\(error)")") }
            try await Self.until { c.model.media?.height == 720 && c.model.phase == .paused }
            #expect(c.avEngine.currentSource?.url == files.r720 && c.webQuality.playingEntryID == "720p" && c.webQuality.selectedEntryID == "1080p", "\(choice.label)")
        }
    }

    /// After a system-engine switch and its way back have both failed, Play (Space, a click on the
    /// picture) leaves the error on screen rather than an endless 正在载入… whose Cancel does nothing;
    /// picking the quality that played then loads it where the video was, playing as Play asked.
    @Test(.enabled(if: enabled), .timeLimit(.minutes(3)))
    func playAfterALostSystemEngineSwitchKeepsTheErrorAndThePosition() async throws {
        let fixture = try await Self.fixture()
        defer { try? FileManager.default.removeItem(at: fixture.folder) }
        // The page's own copies, so one can go missing.
        let files = RenditionLeases(fixture, name: "videos-q").next()
        let page = QualityFixtureAdapter(host: "videos-q.example.com", renditions: Self.renditions(files, expires: false))
        let c = Self.coordinator(fixture.folder)
        c.liveResolver = NativeLiveResolver(registry: LiveSiteRegistry(adapters: [page]), session: c.liveHTTPSession)
        c.avEngine.muted = true
        defer { c.close() }
        c.setWebVideoQualityDefault(.resolution(height: 720, framesPerSecond: nil))
        try await c.open(.init(source: .url(URL(string: "https://videos-q.example.com/watch/5")!), autoplay: false, enginePreference: .avfoundation))
        try await Self.until { c.model.engine == .avfoundation && c.model.media?.height == 720 && c.model.phase == .paused }
        c.seek(.absolute(8))
        try await Self.until { abs(c.model.position - 8) < 0.3 }

        try FileManager.default.removeItem(at: files.r720)
        do {
            try await c.selectWebQuality("240p")
            Issue.record("Neither the broken rendition nor the missing 720p file can play")
        } catch let error as FlayerError {
            #expect(error.message == "无法切换到 240p，也无法恢复原清晰度", "\(error.message)")
        }
        c.togglePlayPause()
        try await Task.sleep(nanoseconds: 1_000_000_000)
        #expect(Self.phaseFailed(c), "The error stays on screen after Play: \(c.model.phase)")

        try FileManager.default.copyItem(at: fixture.r720, to: files.r720)
        try await c.selectWebQuality("720p")
        try await Self.until { c.model.media?.height == 720 && c.model.phase == .playing }
        #expect(c.model.position >= 7.5 && c.model.position < 12, "Picked again where the video was: \(c.model.position)")
    }

    /// 重试 on the error left by a quality switch whose way back also failed runs the switch again: the
    /// video continues where it was, still paused, with the subtitle file the user added, instead of the
    /// page opening again from 0:00.
    @Test(.enabled(if: enabled), .timeLimit(.minutes(3)))
    func retryAfterALostSwitchContinuesWhereTheVideoWas() async throws {
        let fixture = try await Self.fixture()
        defer { try? FileManager.default.removeItem(at: fixture.folder) }
        // The page's own copies, so one can go missing.
        let files = RenditionLeases(fixture, name: "videos-r").next()
        let page = QualityFixtureAdapter(host: "videos-r.example.com", renditions: Self.renditions(files, expires: false))
        let c = Self.coordinator(fixture.folder)
        c.liveResolver = NativeLiveResolver(registry: LiveSiteRegistry(adapters: [page]), session: c.liveHTTPSession)
        let service = Self.service(c)
        let session = FlayerSession(controller: c)
        defer { service.cancel(); c.close() }
        c.setWebVideoQualityDefault(.resolution(height: 720, framesPerSecond: nil))
        try await c.open(.init(source: .url(URL(string: "https://videos-r.example.com/watch/2")!), autoplay: false, enginePreference: .mpv))
        try await Self.until { c.model.media?.height == 720 && c.model.phase == .paused }
        try await c.addExternalTrack(fixture.subtitle, kind: .subtitle)
        c.seek(.absolute(8))
        try await Self.until { abs(c.model.position - 8) < 0.3 && Self.selected(c, .subtitle)?.isExternal == true }

        try FileManager.default.removeItem(at: files.r720)
        do {
            try await c.selectWebQuality("240p")
            Issue.record("Neither the broken rendition nor the missing 720p file can play")
        } catch let error as FlayerError {
            #expect(error.message == "无法切换到 240p，也无法恢复原清晰度", "\(error.message)")
            #expect(error.recoveries.contains(.retry))
        }
        #expect(Self.phaseFailed(c), "\(c.model.phase)")
        try FileManager.default.copyItem(at: fixture.r720, to: files.r720)
        session.retryLastOpen()
        try await Self.until { c.model.media?.height == 720 && c.model.phase == .paused && !c.webQuality.isSwitching }
        #expect(abs(c.model.position - 8) < 0.5, "Retried where the video was: \(c.model.position)")
        #expect(try await Self.nativeSelected(c, "sub")?.externalFilename == fixture.subtitle.path, "The subtitle file is loaded and selected again")
        #expect(page.fetchCount == 1, "The page is not opened again: \(page.fetchCount) resolutions")
        try await Task.sleep(nanoseconds: 300_000_000)
        #expect(c.model.phase == .paused, "Still paused: \(c.model.phase)")
    }

    /// A seek made, and track choices made, during a switch whose way back fails too are kept for what
    /// comes after: changing the engine reopens the video at the seek target (system engine), and picking
    /// the quality again keeps subtitles off when they were turned off during the failed switch (mpv).
    @Test(.enabled(if: enabled), .timeLimit(.minutes(3)))
    func aSeekAndTrackChoicesDuringAFailedSwitchAreKept() async throws {
        let fixture = try await Self.fixture()
        defer { try? FileManager.default.removeItem(at: fixture.folder) }
        // The page's own copies, so one can go missing.
        let files = RenditionLeases(fixture, name: "videos-s").next()
        let page = QualityFixtureAdapter(host: "videos-s.example.com", renditions: Self.renditions(files, expires: false))
        let c = Self.coordinator(fixture.folder)
        c.liveResolver = NativeLiveResolver(registry: LiveSiteRegistry(adapters: [page]), session: c.liveHTTPSession)
        c.avEngine.muted = true
        let service = Self.service(c)
        defer { c.webQualityWillRestore = nil; service.cancel(); c.close() }
        c.setWebVideoQualityDefault(.resolution(height: 720, framesPerSecond: nil))
        try await c.open(.init(source: .url(URL(string: "https://videos-s.example.com/watch/4")!), autoplay: false, enginePreference: .avfoundation))
        try await Self.until { c.model.engine == .avfoundation && c.model.media?.height == 720 && c.model.phase == .paused }
        c.seek(.absolute(8))
        try await Self.until { abs(c.model.position - 8) < 0.3 }

        // System engine: a seek to 20 s while the failing switch loads 240p.
        try FileManager.default.removeItem(at: files.r720)
        let loads = FetchCounter()
        c.webQualityWillRestore = {
            guard loads.next() == 1 else { return }
            c.seek(.absolute(20))
            for _ in 0..<20 { await Task.yield() }
        }
        do {
            try await c.selectWebQuality("240p")
            Issue.record("Neither the broken rendition nor the missing 720p file can play")
        } catch let error as FlayerError {
            #expect(error.message == "无法切换到 240p，也无法恢复原清晰度", "\(error.message)")
        }
        c.webQualityWillRestore = nil
        try FileManager.default.copyItem(at: fixture.r720, to: files.r720)
        try await c.switchEngine(.mpv)
        try await Self.until { c.model.engine == .mpv && c.model.media?.height == 720 && c.model.phase == .paused }
        #expect(abs(c.model.position - 20) < 0.5, "Reopened at the seek made during the failed switch: \(c.model.position)")

        // mpv: subtitles turned off while the failing switch loads 240p stay off when 720p is picked again.
        try await c.addExternalTrack(fixture.subtitle, kind: .subtitle)
        try await Self.until { Self.selected(c, .subtitle)?.isExternal == true }
        let position = c.model.position
        try FileManager.default.removeItem(at: files.r720)
        let picks = FetchCounter()
        c.webQualityWillRestore = {
            guard picks.next() == 1 else { return }
            c.select(track: nil, kind: .subtitle)
        }
        do {
            try await c.selectWebQuality("240p")
            Issue.record("Neither the broken rendition nor the missing 720p file can play")
        } catch let error as FlayerError {
            #expect(error.message == "无法切换到 240p，也无法恢复原清晰度", "\(error.message)")
        }
        c.webQualityWillRestore = nil
        try FileManager.default.copyItem(at: fixture.r720, to: files.r720)
        try await c.selectWebQuality("720p")
        try await Self.until { c.model.media?.height == 720 && c.model.phase == .paused }
        let sid = try? await c.mpv?.propertyString("sid")
        #expect(sid == "no", "Subtitles stay off: sid \(String(describing: sid))")
        #expect(try await c.mpv?.currentTrackList().contains { $0.kind == "sub" && $0.externalFilename == fixture.subtitle.path } == true, "The subtitle file is still there to pick")
        #expect(abs(c.model.position - position) < 0.5, "Picked again where the video was: \(c.model.position), was \(position)")
    }

    /// A seek made as soon as the new item of a system-engine switch can play, with the switch following
    /// at once, has landed when the switch returns: the position reads the target right away.
    @Test(.enabled(if: enabled), .timeLimit(.minutes(3)))
    func aSeekDuringASystemEngineSwitchHasLandedWhenTheSwitchReturns() async throws {
        let fixture = try await Self.fixture()
        defer { try? FileManager.default.removeItem(at: fixture.folder) }
        let page = QualityFixtureAdapter(host: "videos-a.example.com", renditions: Self.renditions(fixture, expires: false))
        let c = Self.coordinator(fixture.folder)
        c.liveResolver = NativeLiveResolver(registry: LiveSiteRegistry(adapters: [page]), session: c.liveHTTPSession)
        c.avEngine.muted = true
        defer { c.webQualityWillRestore = nil; c.close() }
        c.setWebVideoQualityDefault(.resolution(height: 720, framesPerSecond: nil))
        try await c.open(.init(source: .url(URL(string: "https://videos-a.example.com/watch/1")!), autoplay: false, enginePreference: .avfoundation))
        try await Self.until { c.model.engine == .avfoundation && c.model.media?.height == 720 && c.model.phase == .paused }
        c.seek(.absolute(19))
        try await Self.until { abs(c.model.position - 19) < 0.3 }
        for (quality, target) in [("360p", 12.0), ("720p", 23.0)] {
            c.webQualityWillRestore = {
                for _ in 0..<250 where c.avEngine.player.currentItem?.status != .readyToPlay { try? await Task.sleep(nanoseconds: 20_000_000) }
                c.seek(.absolute(target))
                for _ in 0..<3 { await Task.yield() }
            }
            try await c.selectWebQuality(quality)
            c.webQualityWillRestore = nil
            #expect(abs(c.model.position - target) < 0.5, "\(quality): when the switch returns the video is at the seek target: \(c.model.position)")
            try await Self.until { c.model.phase == .paused && abs(c.model.position - target) < 0.5 }
        }
    }

    /// A video that ended and was then paused (the media key, the 暂停 command) still counts as ended
    /// after a quality switch, as it does without one: a single Play restarts it, on either engine.
    @Test(.enabled(if: enabled), .timeLimit(.minutes(3)))
    func aPausedEndedVideoRestartsWithOnePlayAfterASwitch() async throws {
        let fixture = try await Self.fixture()
        defer { try? FileManager.default.removeItem(at: fixture.folder) }
        let page = QualityFixtureAdapter(host: "videos-a.example.com", renditions: Self.renditions(fixture, expires: false))
        let c = Self.coordinator(fixture.folder)
        c.liveResolver = NativeLiveResolver(registry: LiveSiteRegistry(adapters: [page]), session: c.liveHTTPSession)
        c.avEngine.muted = true
        let service = Self.service(c)
        defer { c.webQualityWillRestore = nil; service.cancel(); c.close() }
        let url = URL(string: "https://videos-a.example.com/watch/1")!
        /// Ends the video and pauses it (the media key), as at the start of each half.
        func endAndPause() async throws {
            c.play(); c.seek(.absolute(28))
            try await Self.until(seconds: 20) { c.model.phase == .ended }
            c.pause()
        }

        // System engine.
        c.setWebVideoQualityDefault(.resolution(height: 720, framesPerSecond: nil))
        try await c.open(.init(source: .url(url), autoplay: true, enginePreference: .avfoundation))
        try await Self.until { c.model.engine == .avfoundation && c.model.media?.height == 720 && c.model.phase == .playing }
        c.seek(.absolute(28))
        try await Self.until(seconds: 20) { c.model.phase == .ended }
        c.pause()
        try await c.selectWebQuality("360p")
        try await Self.until { c.model.media?.height == 360 && !c.webQuality.isSwitching }
        c.play()
        try await Self.until { c.model.phase == .playing && c.model.position < 5 }
        try await Task.sleep(nanoseconds: 500_000_000)
        #expect(c.model.phase == .playing && c.model.position < 5, "System engine restarted: \(c.model.phase) at \(c.model.position)")
        // Restarted, the video is no longer ended: the play/pause toggle pauses it where it plays.
        c.togglePlayPause()
        try await Self.until { c.model.phase == .paused }
        try await Task.sleep(nanoseconds: 300_000_000)
        #expect(c.model.phase == .paused && c.model.position < 5, "System engine paused by the toggle: \(c.model.phase) at \(c.model.position)")
        // Two switches: the item the first loads at the end reports itself paused, not ended; the video still
        // counts as ended through the second, so the play/pause toggle pressed while it loads restarts it.
        try await endAndPause()
        try await c.selectWebQuality("720p")
        try await Self.until { c.model.media?.height == 720 && !c.webQuality.isSwitching }
        c.webQualityWillRestore = { c.togglePlayPause() }
        try await c.selectWebQuality("360p")
        c.webQualityWillRestore = nil
        try await Self.until { c.model.media?.height == 360 && c.model.phase == .playing && c.model.position < 5 }
        try await Task.sleep(nanoseconds: 500_000_000)
        #expect(c.model.phase == .playing && c.model.position < 5, "System engine restarted by the toggle during the second switch: \(c.model.phase) at \(c.model.position)")

        // mpv.
        c.setWebVideoQualityDefault(.resolution(height: 720, framesPerSecond: nil))
        try await c.open(.init(source: .url(url), autoplay: true, enginePreference: .mpv))
        try await Self.until { c.model.engine == .mpv && c.model.media?.height == 720 && c.model.phase == .playing }
        c.seek(.absolute(28))
        try await Self.until(seconds: 20) { c.model.phase == .ended }
        c.pause()
        try await c.selectWebQuality("360p")
        try await Self.until { c.model.media?.height == 360 && !c.webQuality.isSwitching }
        c.play()
        try await Self.until { c.model.phase == .playing && c.model.position < 5 }
        try await Task.sleep(nanoseconds: 500_000_000)
        #expect(c.model.phase == .playing && c.model.position < 5, "mpv restarted: \(c.model.phase) at \(c.model.position)")
        c.togglePlayPause()
        try await Self.until { c.model.phase == .paused }
        try await Task.sleep(nanoseconds: 300_000_000)
        #expect(c.model.phase == .paused && c.model.position < 5, "mpv paused by the toggle: \(c.model.phase) at \(c.model.position)")

        // A seek after the switch moves the video from the end: Play continues from there.
        try await endAndPause()
        try await c.selectWebQuality("720p")
        try await Self.until { c.model.media?.height == 720 && !c.webQuality.isSwitching }
        c.seek(.absolute(10))
        try await Self.until { abs(c.model.position - 10) < 0.5 }
        c.play()
        try await Self.until { c.model.phase == .playing }
        try await Task.sleep(nanoseconds: 500_000_000)
        #expect(c.model.phase == .playing && c.model.position >= 9.5 && c.model.position < 13, "Played on from the seek: \(c.model.phase) at \(c.model.position)")

        // Two switches before Play: the video still counts as ended, one Play restarts it.
        try await endAndPause()
        try await c.selectWebQuality("360p")
        try await Self.until { c.model.media?.height == 360 && !c.webQuality.isSwitching }
        try await c.selectWebQuality("720p")
        try await Self.until { c.model.media?.height == 720 && !c.webQuality.isSwitching }
        c.play()
        try await Self.until { c.model.phase == .playing && c.model.position < 5 }
        try await Task.sleep(nanoseconds: 500_000_000)
        #expect(c.model.phase == .playing && c.model.position < 5, "Restarted after two switches: \(c.model.phase) at \(c.model.position)")

        // A switch that falls back: the restored stream still counts as ended, one Play restarts it.
        try await endAndPause()
        do {
            try await c.selectWebQuality("240p")
            Issue.record("Switching to a file that is not a video must fail")
        } catch let error as FlayerError {
            #expect(error.message == "无法切换到 240p，已恢复 720p", "\(error.message)")
        }
        try await Self.until { c.model.media?.height == 720 && !c.webQuality.isSwitching }
        c.play()
        try await Self.until { c.model.phase == .playing && c.model.position < 5 }
        try await Task.sleep(nanoseconds: 500_000_000)
        #expect(c.model.phase == .playing && c.model.position < 5, "Restarted after the fallback: \(c.model.phase) at \(c.model.position)")
    }

    /// A video that ended before its real end (here a 10-second rendition of a 30-second video, as when
    /// a stream breaks off) and plays on after a quality switch no longer counts as ended: the play/pause
    /// toggle pauses it where it plays instead of restarting it from 0:00, on either engine.
    @Test(.enabled(if: enabled), .timeLimit(.minutes(3)))
    func aVideoThatEndedEarlyPlaysOnAfterASwitch() async throws {
        let fixture = try await Self.fixture()
        defer { try? FileManager.default.removeItem(at: fixture.folder) }
        let short = fixture.folder.appendingPathComponent("10 720p short.mp4")
        try await Self.encode(["-f", "lavfi", "-i", "testsrc2=s=1280x720:r=24:d=10", "-f", "lavfi", "-i", "sine=frequency=440:duration=10",
                               "-c:v", "libx264", "-preset", "ultrafast", "-pix_fmt", "yuv420p", "-g", "240", "-c:a", "aac", "-b:a", "64k", "-shortest"], to: short)
        let files = Fixture(folder: fixture.folder, r720: short, r480: fixture.r480, r480Audio: fixture.r480Audio, r360: fixture.r360,
                            broken: fixture.broken, subtitle: fixture.subtitle, commentary: fixture.commentary)
        let page = QualityFixtureAdapter(host: "videos-e.example.com", renditions: Self.renditions(files, expires: false))
        let c = Self.coordinator(fixture.folder)
        c.liveResolver = NativeLiveResolver(registry: LiveSiteRegistry(adapters: [page]), session: c.liveHTTPSession)
        c.avEngine.muted = true
        let service = Self.service(c)
        defer { service.cancel(); c.close() }
        for engine in [FlayerEngineKind.avfoundation, .mpv] {
            c.setWebVideoQualityDefault(.resolution(height: 720, framesPerSecond: nil))
            try await c.open(.init(source: .url(URL(string: "https://videos-e.example.com/watch/6")!), autoplay: true, enginePreference: engine))
            try await Self.until { c.model.engine == engine && c.model.media?.height == 720 && c.model.phase == .playing }
            c.seek(.absolute(8))
            try await Self.until(seconds: 20) { c.model.phase == .ended }
            let endedAt = c.model.position
            #expect(endedAt > 8 && endedAt < 11, "\(engine) ended at \(endedAt)")
            try await c.selectWebQuality("360p")
            try await Self.until { c.model.media?.height == 360 && c.model.phase == .playing && c.model.position > endedAt + 0.5 && !c.webQuality.isSwitching }
            c.togglePlayPause()
            try await Task.sleep(nanoseconds: 500_000_000)
            #expect(c.model.phase == .paused && c.model.position > endedAt, "\(engine) paused where it played on: \(c.model.phase) at \(c.model.position)")
        }
    }

    /// A subtitle file waiting for an mpv switch to end is dropped when another video opens, or the player
    /// closes, first: the add ends with a cancellation, the video that opens does not get it, and loading
    /// it from the menu shows no error.
    @Test(.enabled(if: enabled), .timeLimit(.minutes(3)))
    func aTrackWaitingForASwitchIsDroppedByAnOpenOrAClose() async throws {
        let fixture = try await Self.fixture()
        defer { try? FileManager.default.removeItem(at: fixture.folder) }
        let page = QualityFixtureAdapter(host: "videos-a.example.com", renditions: Self.renditions(fixture, expires: false))
        let c = Self.coordinator(fixture.folder)
        c.liveResolver = NativeLiveResolver(registry: LiveSiteRegistry(adapters: [page]), session: c.liveHTTPSession)
        let service = Self.service(c)
        // 加载字幕… in the menus goes through the session, which shows a failure on screen.
        let session = FlayerSession(controller: c)
        let shown = OSDLog(session)
        #expect(session.ui.options.osdMessages, "On-screen messages are on, so a failure would be shown")
        let openGate = Gate(), closeGate = Gate()
        defer { openGate.release(); closeGate.release(); c.webQualityWillRestore = nil; service.cancel(); c.close() }
        func failure(_ text: String) -> Bool { text.contains("CancellationError") || text.contains("加载失败") || text.contains("Couldn't load") }
        let url = URL(string: "https://videos-a.example.com/watch/1")!
        c.setWebVideoQualityDefault(.resolution(height: 360, framesPerSecond: nil))
        try await c.open(.init(source: .url(url), autoplay: false, enginePreference: .mpv))
        try await Self.until { c.model.media?.height == 360 && c.model.phase == .paused }

        // A local file opens while the subtitle waits for the 720p switch.
        c.webQualityWillRestore = { await openGate.hold() }
        let switching = Task { @MainActor in try await c.selectWebQuality("720p") }
        try await Self.until { openGate.isHeld }
        let waiting = Task { @MainActor in try await c.addExternalTrack(fixture.subtitle, kind: .subtitle) }
        let fromMenu = session.loadExternal(fixture.subtitle, kind: .subtitle)
        try await Task.sleep(nanoseconds: 200_000_000)
        let switchGeneration = c.generation
        let opening = Task { @MainActor in try await c.open(.init(source: .files([fixture.r480]), autoplay: false, enginePreference: .mpv)) }
        for _ in 0..<1000 where c.generation == switchGeneration { await Task.yield() }
        #expect(c.generation != switchGeneration, "The open has started")
        openGate.release(); c.webQualityWillRestore = nil
        try await opening.value
        await #expect(throws: CancellationError.self, "The open drops the waiting subtitle") { try await waiting.value }
        await #expect(throws: CancellationError.self) { try await switching.value }
        await fromMenu.value
        try await Self.until { c.model.media?.height == 480 && c.model.phase == .paused }
        try await Task.sleep(nanoseconds: 500_000_000)
        #expect(try await c.mpv?.currentTrackList().contains { $0.kind == "sub" } == false, "The file that opened has no subtitle of the video before")
        #expect(!shown.texts.contains(where: failure), "\(shown.texts)")

        // The player closes while the subtitle waits for the 720p switch.
        try await c.open(.init(source: .url(url), autoplay: false, enginePreference: .mpv))
        try await Self.until { c.model.media?.height == 360 && c.model.phase == .paused }
        c.webQualityWillRestore = { await closeGate.hold() }
        let closing = Task { @MainActor in try await c.selectWebQuality("720p") }
        try await Self.until { closeGate.isHeld }
        let dropped = Task { @MainActor in try await c.addExternalTrack(fixture.subtitle, kind: .subtitle) }
        let menuDropped = session.loadExternal(fixture.subtitle, kind: .subtitle)
        try await Task.sleep(nanoseconds: 200_000_000)
        c.close()
        closeGate.release(); c.webQualityWillRestore = nil
        await #expect(throws: CancellationError.self, "The close drops the waiting subtitle") { try await dropped.value }
        await #expect(throws: CancellationError.self) { try await closing.value }
        await menuDropped.value
        try await Task.sleep(nanoseconds: 300_000_000)
        #expect(c.model.media == nil && c.model.phase == .idle)
        #expect(!shown.texts.contains(where: failure), "\(shown.texts)")
    }

    /// Plays FLAYER_WEB_QUALITY_URL (a public video page) silently and switches it to a lower
    /// quality; the class of the decoded picture must follow (its height for 16:9, its width for a
    /// Short, the 16:9 frame's height for a film). Needs the network and the bundled resolvers.
    @Test(.enabled(if: publicPage != nil && libmpv), .timeLimit(.minutes(4)))
    func publicVideoSwitchesToALowerQuality() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("Flayer-web-quality-net-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let c = Self.coordinator(folder)
        let service = Self.service(c)
        defer { service.cancel(); c.close() }
        try await c.open(.init(source: .url(try #require(Self.publicPage)), autoplay: true, enginePreference: .mpv))
        try await Self.until(seconds: 60) { (c.model.media?.height ?? 0) > 0 && c.model.position > 1 }
        let entries = c.webQuality.entries
        #expect(entries.count > 1, "A public video offers several qualities")
        let playing = try #require(entries.first { $0.id == c.webQuality.playingEntryID })
        let lower = try #require(entries.first { $0.height < playing.height && $0.height <= 720 } ?? entries.last)
        try #require(lower.height < playing.height)
        let before = c.model.position
        try await c.selectWebQuality(lower.id)
        try await Self.until(seconds: 60) { Self.decodedClass(c) == lower.height && c.model.phase == .playing }
        #expect(c.webQuality.playingEntryID == lower.id && c.webQuality.selectedEntryID == lower.id)
        #expect(c.model.position >= before - 1, "Playback continues from where it was")
        let record = ["page": "[set]", "from": playing.label, "to": lower.label, "decodedHeight": String(c.model.media?.height ?? 0),
                      "decodedWidth": String(c.model.media?.width ?? 0), "decodedClass": String(Self.decodedClass(c) ?? 0),
                      "positionBefore": String(format: "%.2f", before), "positionAfter": String(format: "%.2f", c.model.position),
                      "entries": entries.map(\.label).joined(separator: ",")]
        if let path = Self.environment["FLAYER_WEB_QUALITY_EVIDENCE"], path.hasPrefix("/") {
            try JSONSerialization.data(withJSONObject: record, options: [.prettyPrinted, .sortedKeys]).write(to: URL(fileURLWithPath: path))
        }
    }

    // MARK: Helpers

    /// The quality class of the picture the engine decodes, comparable with `WebVideoQualityEntry.height`.
    private static func decodedClass(_ c: PlaybackCoordinator) -> Int? {
        WebVideoQualityCatalog.qualityClass(width: c.model.media?.width, height: c.model.media?.height)
    }

    private static func selected(_ c: PlaybackCoordinator, _ kind: FlayerTrackKind) -> FlayerTrack? {
        c.model.tracks.first { $0.id == c.model.selectedTracks[kind] }
    }

    /// The selected track of `kind` in mpv itself; the model follows mpv's change notifications.
    private static func nativeSelected(_ c: PlaybackCoordinator, _ kind: String) async throws -> MPVTrack? {
        try await c.mpv?.currentTrackList().first { $0.kind == kind && $0.selected }
    }

    /// The files of mpv's external audio tracks, in track order.
    private static func externalAudio(_ c: PlaybackCoordinator) async throws -> [String] {
        try await c.mpv?.currentTrackList().filter { $0.kind == "audio" && $0.external }.map { $0.externalFilename ?? "" } ?? []
    }

    private static func mpvState(_ c: PlaybackCoordinator) async -> MPVPlaybackSnapshot.State? { await c.mpv?.playbackSnapshot().state }

    /// The file of mpv's primary subtitle track (`sid`); nil when subtitles are off.
    private static func primarySubtitle(_ c: PlaybackCoordinator) async -> String? {
        guard let sid = try? await c.mpv?.propertyString("sid"), let id = Int(sid),
              let tracks = try? await c.mpv?.currentTrackList() else { return nil }
        return tracks.first { $0.kind == "sub" && $0.id == id }?.externalFilename
    }

    private static func hasFailed(_ state: PlaybackState) -> Bool { if case .failed = state { return true }; return false }

    /// A fixture page opened paused at 720p in mpv with three subtitle files added and the first selected.
    private static func threeSubtitleSwitch(_ fixture: Fixture) async throws -> (PlaybackCoordinator, Task<Void, Never>, [URL]) {
        let page = QualityFixtureAdapter(host: "videos-a.example.com", renditions: renditions(fixture, expires: false))
        let c = coordinator(fixture.folder)
        c.liveResolver = NativeLiveResolver(registry: LiveSiteRegistry(adapters: [page]), session: c.liveHTTPSession)
        let service = service(c)
        var files = [fixture.subtitle]
        for name in ["08 second subtitle.srt", "09 third subtitle.srt"] {
            let file = fixture.folder.appendingPathComponent(name)
            try Data("1\n00:00:00,000 --> 00:00:30,000\n\(name)\n".utf8).write(to: file)
            files.append(file)
        }
        c.setWebVideoQualityDefault(.resolution(height: 720, framesPerSecond: nil))
        try await c.open(.init(source: .url(URL(string: "https://videos-a.example.com/watch/1")!), autoplay: false, enginePreference: .mpv))
        try await until { c.model.media?.height == 720 && c.model.phase == .paused && c.model.tracks.filter { $0.id.kind == .audio }.count == 3 }
        for file in files { try await c.addExternalTrack(file, kind: .subtitle) }
        c.select(track: FlayerTrackID(kind: .subtitle, raw: String(try await subtitleID(c, files[0]))), kind: .subtitle)
        try await until { await primarySubtitle(c) == files[0].path && selected(c, .subtitle)?.isExternal == true }
        return (c, service, files)
    }

    /// mpv's track number of the subtitle file `file`.
    private static func subtitleID(_ c: PlaybackCoordinator, _ file: URL) async throws -> Int {
        let tracks = try #require(try await c.mpv?.currentTrackList())
        return try #require(tracks.first { $0.kind == "sub" && $0.externalFilename == file.path }).id
    }

    /// Whether the player shows a failure (the error card).
    private static func phaseFailed(_ c: PlaybackCoordinator) -> Bool { if case .failed = c.model.phase { return true }; return false }

    /// The file of mpv's secondary subtitle track.
    private static func secondarySubtitle(_ c: PlaybackCoordinator) async -> String? {
        guard let id = await c.mpv?.playbackSnapshot().secondarySubtitleID,
              let tracks = try? await c.mpv?.currentTrackList() else { return nil }
        return tracks.first { $0.kind == "sub" && $0.id == id }?.externalFilename
    }

    private static func coordinator(_ folder: URL) -> PlaybackCoordinator {
        _ = NSApplication.shared
        var configuration = PlaybackCoordinatorConfiguration(softwareRendering: false, audioEnabled: false, persistHistory: false)
        configuration.similarFiles = .selected
        return PlaybackCoordinator(configuration: configuration, playlist: PlaylistStore(fileURL: folder.appendingPathComponent("01 playlist.json")),
                                   library: MediaLibrary(databaseURL: folder.appendingPathComponent("02 library.sqlite")))
    }

    /// Renders the coordinator's mpv frames as a window would, so playback advances headlessly.
    private static func service(_ c: PlaybackCoordinator) -> Task<Void, Never> {
        Task.detached {
            while !Task.isCancelled {
                if let renderer = await MainActor.run(body: { c.mpv?.renderer }), renderer.needsFrame() {
                    _ = try? renderer.readFrame(width: 320, height: 180)
                }
                try? await Task.sleep(nanoseconds: 4_000_000)
            }
        }
    }

    private static func encode(_ arguments: [String], to output: URL) async throws {
        let ffmpeg = try #require(BackendToolLocator.executable("ffmpeg"))
        let result = try await BackendProcess.run(executable: ffmpeg, arguments: ["-hide_banner", "-loglevel", "error", "-nostdin", "-y"] + arguments + [output.path],
                                                  timeout: 120, discardStdout: true)
        try #require(result.status == 0, "ffmpeg could not write \(output.lastPathComponent)")
    }

    /// Waits for `predicate`; when it does not hold in time the failure names the waiting line.
    private static func until(seconds: Double = 15, sourceLocation: SourceLocation = #_sourceLocation,
                              _ predicate: () async -> Bool) async throws {
        let deadline = Date().addingTimeInterval(seconds)
        while Date() < deadline { if await predicate() { return }; try await Task.sleep(nanoseconds: 20_000_000) }
        Issue.record("Not reached within \(seconds) s", sourceLocation: sourceLocation)
        throw MPVBackendError.timedOut
    }
}

/// Collects coordinator messages and errors for assertions.
@MainActor private final class MessageLog {
    private(set) var values: [String] = []
    private(set) var errors: [FlayerError] = []
    private var task: Task<Void, Never>?
    init(_ c: PlaybackCoordinator) {
        let events = c.events
        task = Task { @MainActor [weak self] in
            for await event in events {
                if case .message(let text, _) = event { self?.values.append(text) }
                if case .error(let error) = event { self?.errors.append(error) }
            }
        }
    }
    deinit { task?.cancel() }
}

/// Every text the on-screen display (OSD) showed, read every 10 ms.
@MainActor private final class OSDLog {
    private(set) var texts: [String] = []
    private var task: Task<Void, Never>?
    init(_ session: FlayerSession) {
        task = Task { @MainActor [weak self, weak session] in
            while !Task.isCancelled {
                if let text = session?.ui.osd?.text, self?.texts.last != text { self?.texts.append(text) }
                try? await Task.sleep(nanoseconds: 10_000_000)
            }
        }
    }
    deinit { task?.cancel() }
}

/// The local renditions of one clip, as a fixture page lists them.
private struct WebQualityRenditionFiles: Sendable {
    let folder: URL
    let r720: URL, r480: URL, r480Audio: URL, r360: URL, broken: URL, subtitle: URL, commentary: URL
}

/// Renditions whose addresses change with every resolution of the page, as signed URLs do: each
/// resolution copies the files into a folder of its own, and removing a folder ends that lease.
private final class RenditionLeases: @unchecked Sendable {
    private let files: WebQualityRenditionFiles
    private let name: String
    private let lock = NSLock()
    private var issued = 0
    init(_ files: WebQualityRenditionFiles, name: String) { self.files = files; self.name = name }

    func folder(_ lease: Int) -> URL { files.folder.appendingPathComponent("\(name) \(lease)") }
    /// Where lease `lease` keeps its copy of `file`.
    func file(_ file: URL, lease: Int) -> URL { folder(lease).appendingPathComponent(file.lastPathComponent) }
    /// The files of the next lease. The subtitle and the user's audio file are not part of the page.
    func next() -> WebQualityRenditionFiles {
        let lease = lock.withLock { issued += 1; return issued }
        try? FileManager.default.createDirectory(at: folder(lease), withIntermediateDirectories: true)
        func copy(_ url: URL) -> URL {
            let target = file(url, lease: lease)
            try? FileManager.default.copyItem(at: url, to: target)
            return target
        }
        return .init(folder: folder(lease), r720: copy(files.r720), r480: copy(files.r480), r480Audio: copy(files.r480Audio),
                     r360: copy(files.r360), broken: copy(files.broken), subtitle: files.subtitle, commentary: files.commentary)
    }
}

/// Holds the first quality switch that awaits `hold()` until `release()`; later callers pass.
@MainActor private final class Gate {
    private(set) var isHeld = false
    private var used = false
    private var waiting: CheckedContinuation<Void, Never>?
    func hold() async {
        guard !used else { return }
        used = true; isHeld = true
        await withCheckedContinuation { waiting = $0 }
    }
    func release() { isHeld = false; waiting?.resume(); waiting = nil }
}

/// Counts the resolutions of a fixture page.
private final class FetchCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0
    /// The number of this resolution, from 1.
    func next() -> Int { lock.withLock { count += 1; return count } }
}

/// A value a test hook records on the main actor.
@MainActor private final class Observed<Value> {
    var value: Value?
}

/// What a quality pick made while the video was still opening saw.
@MainActor private final class EarlyPick {
    var menuShown: Bool?
    var message: String?
}
