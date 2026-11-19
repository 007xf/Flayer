import Foundation
import os
import Testing
@testable import Flayer

/// How a Jellyfin/Emby stream follows the player: the model is driven directly and the
/// server is a loopback mock, so these need no real playback.
@Suite("Media server stream lifecycle", .serialized)
@MainActor struct MediaServerSessionTests {
    @Test func endOfFileReportsStoppedAndAFailedPlaybackFinishesTheStream() async throws {
        let mock = try MockMediaServer(kind: .jellyfin)
        let base = try await mock.start()
        defer { mock.server.stop() }
        let (client, _) = mock.client(base: base)
        let fixture = try Self.fixture()
        defer { fixture.cleanUp() }
        let (session, c) = (fixture.session, fixture.controller)
        let (stream, subtitles) = try await Self.playing(client, in: session)
        stream.startReporting(model: c.model, interval: 1)
        try await Self.wait { mock.requests.contains { $0.path == "/Sessions/Playing" } }

        // The end of the file: stopped at the final position, but the stream stays for a replay.
        c.model.position = 50; c.model.phase = .ended
        try await Self.wait { Self.reports(mock, "/Sessions/Playing/Stopped").count == 1 }
        #expect(Self.reports(mock, "/Sessions/Playing/Stopped").first?["PositionTicks"] as? Int == 500_000_000)
        #expect(session.mediaServer.active === stream && stream.reporter == nil)
        #expect(FileManager.default.fileExists(atPath: subtitles.path))
        try await Task.sleep(nanoseconds: 1_300_000_000)
        #expect(Self.reports(mock, "/Sessions/Playing/Progress").allSatisfy { $0["PositionTicks"] as? Int != 500_000_000 },
                "No progress report claims the ended file is still playing")

        // Playing again after a seek back starts reporting over.
        c.model.position = 3; c.model.phase = .playing
        try await Self.wait { Self.reports(mock, "/Sessions/Playing").count == 2 }

        // A failed playback (here a failed next open, which clears the media): stopped, files and registration go.
        c.model.media = nil; c.model.phase = .opening(.probingMedia)
        try await Task.sleep(nanoseconds: 100_000_000)
        #expect(session.mediaServer.active === stream, "An open in progress decides nothing yet")
        c.model.phase = .failed(FlayerError(category: .network, message: "测试失败"))
        try await Self.wait { session.mediaServer.active == nil }
        #expect(!FileManager.default.fileExists(atPath: subtitles.path))
        try await Self.wait { Self.reports(mock, "/Sessions/Playing/Stopped").count == 2 }
    }

    @Test func quittingReportsStoppedWithinABoundedWait() async throws {
        let mock = try MockMediaServer(kind: .jellyfin)
        let base = try await mock.start()
        defer { mock.server.stop() }
        let (client, _) = mock.client(base: base)
        let fixture = try Self.fixture()
        defer { fixture.cleanUp() }
        let (session, c) = (fixture.session, fixture.controller)
        let (stream, subtitles) = try await Self.playing(client, in: session)
        stream.startReporting(model: c.model, interval: 10)
        await session.finishMediaServerStreamBeforeQuit()
        #expect(session.mediaServer.active == nil && !FileManager.default.fileExists(atPath: subtitles.path))
        #expect(Self.reports(mock, "/Sessions/Playing/Stopped").count == 1, "The stopped report was sent before quitting")

        // A server that does not answer cannot hold the quit up. Every request of the slow server is held back on a gate the
        // test controls (a long safety cap only keeps a failing test from parking the server thread forever), so the
        // call can only return because of the product's own timeout, never because the server answered.
        let gate = ServerGate(cap: 30)
        defer { gate.open() }
        let slow = try LoopbackHTTPServer { request in
            gate.holdAnswer()
            return .init(status: 204)
        }
        let slowBase = try await slow.start()
        defer { slow.stop() }
        let account = MediaServerAccount(kind: .jellyfin, name: "Slow", baseURL: slowBase, userName: MockMediaServer.userName,
                                         userID: "user01", serverID: "server01")
        let slowClient = MediaServerClient(account: account, tokens: MemoryMediaServerTokenStore([account.keychainAccount: MockMediaServer.token]),
                                           deviceID: MockMediaServer.deviceID, timeout: 10)
        let (slowStream, _) = try await Self.playing(slowClient, in: session, plan: stream.plan)
        slowStream.startReporting(model: c.model, interval: 10)
        let call = await Self.measuringStalls { await session.finishMediaServerStreamBeforeQuit(timeout: 0.3) }
        // The bound is the product's: elapsed time minus the time this process could not run the test.
        #expect(call.elapsed - call.stalled < 2, "quit took \(call.elapsed) s with \(call.stalled) s of process-wide stalls")
        // The call returned without the server having answered. When a request had arrived at the server, that shows
        // the product's own timeout ended the wait. (Arrival is not asserted, only reported: the 0.3 s timeout can
        // cancel the report before it is sent on a loaded machine, so asserting "arrived" would be a race.)
        #expect(!gate.answered, "The server answered before the call returned (a request had arrived at the server: \(gate.arrived))")
        gate.open()
    }

    @Test func aFailureBeforeThePlayerOpenedDoesNotTakeOverTheCurrentPlayback() async throws {
        let mock = try MockMediaServer(kind: .jellyfin)
        let base = try await mock.start()
        defer { mock.server.stop() }
        let (signedOut, _) = mock.client(base: base, token: nil)
        let fixture = try Self.fixture()
        defer { fixture.cleanUp() }
        let (session, c) = (fixture.session, fixture.controller)
        let item = MediaServerItemRef(id: "item01", title: "Movie 1")

        // Something else is playing: the failure is an OSD, not an error card over that video.
        c.model.media = FlayerMediaInfo(title: "Local", sourceURL: fixture.folder.appendingPathComponent("local.mp4"), engine: .mpv, renderer: "Test")
        c.model.phase = .playing
        await session.openMediaServerItem(item, client: signedOut, reportProgress: false).value
        #expect(session.currentError == nil && session.ui.osd?.text == "媒体服务器登录已失效，请重新登录")
        #expect(session.mediaServer.last == nil && !session.retryMediaServerItem())

        // Nothing is playing, but an earlier open failed: the home page shows the newer failure and 重试 retries it.
        c.model.media = nil
        c.model.phase = .failed(FlayerError(category: .fileNotFound, message: "更早的失败", recoveries: [.retry]))
        await session.openMediaServerItem(item, client: signedOut, reportProgress: false).value
        let failure = try #require(session.openFailure)
        #expect(failure.message == "媒体服务器登录已失效，请重新登录" && session.mediaServer.last?.failure == failure)
        #expect(session.retryMediaServerItem())
        await session.mediaServer.pending?.value
        #expect(session.openFailure?.message == "媒体服务器登录已失效，请重新登录")

        // Closing the card dismisses it; 重试 no longer belongs to the media-server item.
        c.close()
        #expect(session.openFailure == nil && !session.retryMediaServerItem())
    }

    @Test func anOpenThatFailedOrEndedMeanwhileSettlesTheStreamWhenItReturns() async throws {
        let mock = try MockMediaServer(kind: .jellyfin)
        let base = try await mock.start()
        defer { mock.server.stop() }
        let (client, _) = mock.client(base: base)
        let fixture = try Self.fixture()
        defer { fixture.cleanUp() }
        let (session, c) = (fixture.session, fixture.controller)

        // mpv had already published the stream when its open failed: nothing is reported, files and registration go.
        let (failed, failedSubtitles) = try await Self.playing(client, in: session)
        failed.isOpening = true
        c.model.phase = .failed(FlayerError(category: .network, message: "测试失败"))
        session.mediaServerStreamOpened(failed, completed: true, reportInterval: 1)
        #expect(session.mediaServer.active == nil && !FileManager.default.fileExists(atPath: failedSubtitles.path))
        try await Task.sleep(nanoseconds: 400_000_000)
        #expect(!mock.requests.contains { $0.path.hasPrefix("/Sessions/Playing") }, "A failed stream is never reported as playing")

        // A stream that plays starts reporting.
        let (playing, _) = try await Self.playing(client, in: session)
        playing.isOpening = true
        session.mediaServerStreamOpened(playing, completed: true, reportInterval: 1)
        #expect(session.mediaServer.active === playing && playing.reporter != nil)
        try await Self.wait { Self.reports(mock, "/Sessions/Playing").count == 1 }
        session.finishMediaServerStream()
        try await Self.wait { Self.reports(mock, "/Sessions/Playing/Stopped").count == 1 }

        // The open already reached the end of a short file: stopped at the end, and the stream stays for a replay.
        let (ended, endedSubtitles) = try await Self.playing(client, in: session)
        ended.isOpening = true
        c.model.position = 50; c.model.phase = .ended
        session.mediaServerStreamOpened(ended, completed: true, reportInterval: 1)
        #expect(session.mediaServer.active === ended && ended.reporter == nil)
        try await Self.wait { Self.reports(mock, "/Sessions/Playing/Stopped").count == 2 }
        #expect(Self.reports(mock, "/Sessions/Playing/Stopped").last?["PositionTicks"] as? Int == 500_000_000)
        #expect(FileManager.default.fileExists(atPath: endedSubtitles.path))

        // An open that was replaced finishes the stream.
        ended.isOpening = true
        session.mediaServerStreamOpened(ended, completed: false, reportInterval: 1)
        #expect(session.mediaServer.active == nil && !FileManager.default.fileExists(atPath: endedSubtitles.path))
    }

    @Test func retryFetchesAFreshPlanForTheStreamAfterALaterRequestFailedOrIsStillPreparing() async throws {
        let mock = try MockMediaServer(kind: .jellyfin)
        let base = try await mock.start()
        defer { mock.server.stop() }
        let (client, _) = mock.client(base: base)
        let (signedOut, _) = mock.client(base: base, token: nil)
        let fixture = try Self.fixture()
        defer { fixture.cleanUp() }
        let (session, c) = (fixture.session, fixture.controller)
        let other = MediaServerItemRef(id: "item02", title: "Movie 2")

        // While the stream plays, a request for another item fails before its plan exists (an OSD).
        let (stream, _) = try await Self.playing(client, in: session)
        let url = stream.plan.streamURL
        await session.openMediaServerItem(other, client: signedOut, reportProgress: false).value
        #expect(session.mediaServer.last == nil && session.mediaServer.active === stream)
        // Then the stream itself fails: its registration (and with it the headers) goes.
        await Self.failOpen(url, in: c)
        try await Self.wait { session.mediaServer.active == nil }
        // 重试 asks the server for a new plan instead of replaying the bare URL.
        var generation = c.generation
        session.retryLastOpen()
        #expect(c.generation == generation, "The stream URL is not reopened without its headers")
        #expect(session.mediaServer.last?.item.id == "item01")
        session.mediaServer.pending?.cancel()
        await session.mediaServer.pending?.value

        // A request for another item is still being prepared when the stream fails.
        let slow = try LoopbackHTTPServer { _ in Thread.sleep(forTimeInterval: 3); return .init(status: 204) }
        let slowBase = try await slow.start()
        defer { slow.stop() }
        let slowAccount = MediaServerAccount(kind: .jellyfin, name: "Slow", baseURL: slowBase, userName: MockMediaServer.userName,
                                             userID: "user01", serverID: "server01")
        let slowClient = MediaServerClient(account: slowAccount, tokens: MemoryMediaServerTokenStore([slowAccount.keychainAccount: MockMediaServer.token]),
                                           deviceID: MockMediaServer.deviceID, timeout: 10)
        _ = try await Self.playing(client, in: session)
        let preparing = session.openMediaServerItem(other, client: slowClient, reportProgress: false)
        await Self.failOpen(url, in: c)
        try await Self.wait { session.mediaServer.active == nil }
        generation = c.generation
        session.retryLastOpen()
        #expect(c.generation == generation && session.mediaServer.last?.item.id == "item01")
        #expect(preparing.isCancelled, "重试 of the stream replaces the request still being prepared")
        session.mediaServer.pending?.cancel()
        await session.mediaServer.pending?.value
    }

    @Test func quittingWhileSubtitlesDownloadRemovesTheirFolderAtOnce() async throws {
        let mock = try MockMediaServer(kind: .jellyfin)
        // The subtitle answer is held until the test has quit, not for a fixed time: a test process that
        // stalls for longer than a fixed delay would otherwise see the request finished before it looked.
        let gate = FileGate()
        defer { gate.open() }
        mock.configure {
            $0.mediaSources = MockMediaServer.directSources(subtitles: [
                ["Type": "Subtitle", "Index": 2, "Codec": "subrip", "Language": "chi", "IsExternal": true, "DeliveryMethod": "External"],
            ])
            $0.files["/Videos/item01/ms01/Subtitles/2/Stream.srt"] = Data("1\n00:00:00,000 --> 00:00:01,000\n你好\n".utf8)
            $0.fileGate = gate
        }
        let base = try await mock.start()
        defer { mock.server.stop() }
        let (client, _) = mock.client(base: base)
        let fixture = try Self.fixture()
        defer { fixture.cleanUp() }
        let (session, c) = (fixture.session, fixture.controller)

        let preparing = session.openMediaServerItem(.init(id: "item01", title: "Movie 1"), client: client, reportProgress: false)
        try await Self.wait { !session.mediaServer.preparingFolders.isEmpty }
        let folder = try #require(session.mediaServer.preparingFolders.first)
        #expect(FileManager.default.fileExists(atPath: folder.path))
        // applicationWillTerminate: the request's task may not run again, so its folder goes now.
        session.discardMediaServerPreparation()
        #expect(!FileManager.default.fileExists(atPath: folder.path) && session.mediaServer.preparingFolders.isEmpty)
        await preparing.value
        #expect(session.mediaServer.active == nil && c.lastOpenRequest == nil, "A cancelled request opens nothing")
    }

    @Test func aDiagnosticLogEnabledForOneCoordinatorDoesNotReachOthers() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("flayer-diaglog-" + UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        func coordinator(_ name: String, log: String?) -> PlaybackCoordinator {
            var configuration = PlaybackCoordinatorConfiguration(softwareRendering: true, audioEnabled: false, persistHistory: false)
            configuration.mpvLogFile = log
            return PlaybackCoordinator(configuration: configuration, playlist: PlaylistStore(fileURL: folder.appendingPathComponent(name + ".json")),
                                       library: MediaLibrary(databaseURL: folder.appendingPathComponent(name + ".sqlite")))
        }
        let logged = coordinator("a", log: folder.appendingPathComponent("mpv.log").path), plain = coordinator("b", log: nil)
        defer { logged.close(); logged.library.close(); plain.close(); plain.library.close() }
        #expect(logged.mpvDiagnosticLogIsOn())
        #expect(plain.mpvDiagnosticLogIsOn() == FlayerSession.mpvDiagnosticLogEnabled, "Only the process environment reaches every coordinator")
    }

    @Test func serverSubtitlesAttachedUnselectedOutrankOnlyALessPreferredSelection() {
        func subtitle(_ id: Int, _ language: String, selected: Bool = false, external: Bool = false) -> MPVTrack {
            MPVTrack(id: id, kind: "sub", title: "", language: language, codec: "subrip", selected: selected, external: external,
                     isDefault: selected && !external, forced: false, ffIndex: nil, externalFilename: nil, width: nil, height: nil, channels: nil)
        }
        let languages = ["zh", "chi", "en", "eng"]
        let english = subtitle(1, "eng", selected: true), chinese = subtitle(2, "chi", external: true), japanese = subtitle(3, "jpn", external: true)
        // mpv selected the file's default English track; the Chinese server subtitle wins.
        #expect(PlaybackCoordinator.preferredSubtitle(among: [english, chinese, japanese], languages: languages, outrankingSelection: true)?.id == 2)
        // Without subtitles attached unselected, the file's selection stays.
        #expect(PlaybackCoordinator.preferredSubtitle(among: [english, chinese, japanese], languages: languages, outrankingSelection: false) == nil)
        // An equally or less preferred server subtitle does not replace it.
        #expect(PlaybackCoordinator.preferredSubtitle(among: [subtitle(1, "chi", selected: true), chinese], languages: languages,
                                                      outrankingSelection: true) == nil)
        #expect(PlaybackCoordinator.preferredSubtitle(among: [english, japanese], languages: languages, outrankingSelection: true) == nil)
        // Nothing selected: the most preferred one, as before.
        #expect(PlaybackCoordinator.preferredSubtitle(among: [subtitle(1, "eng"), chinese, japanese], languages: languages,
                                                      outrankingSelection: false)?.id == 2)
    }

    // MARK: Helpers

    @MainActor struct Fixture {
        let folder: URL
        let controller: PlaybackCoordinator
        let session: FlayerSession
        func cleanUp() { controller.close(); controller.library.close(); try? FileManager.default.removeItem(at: folder) }
    }

    static func fixture() throws -> Fixture {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("flayer-mediaserver-session-" + UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let c = PlaybackCoordinator(configuration: .init(softwareRendering: true, audioEnabled: false, persistHistory: false),
            playlist: PlaylistStore(fileURL: folder.appendingPathComponent("playlist.json")),
            library: MediaLibrary(databaseURL: folder.appendingPathComponent("library.sqlite")))
        return Fixture(folder: folder, controller: c, session: FlayerSession(controller: c))
    }

    /// Registers a stream the way openMediaServerItem does and puts the model where a playing stream is.
    static func playing(_ client: MediaServerClient, in session: FlayerSession,
                        plan: MediaServerPlaybackPlan? = nil) async throws -> (FlayerMediaServerStream, URL) {
        let item = MediaServerItemRef(id: "item01", title: "Movie 1")
        let resolved: MediaServerPlaybackPlan
        if let plan { resolved = plan } else { resolved = try await client.playbackPlan(for: item) }
        let plan = resolved
        let subtitles = try MediaServerClient.makeSubtitleDirectory()
        var source = MediaSource(url: plan.streamURL, kind: .virtual, title: plan.title)
        source.headers = plan.headers
        session.controller.registerVirtualSource(source)
        let stream = FlayerMediaServerStream(item: item, client: client, plan: plan, subtitleDirectory: subtitles)
        session.mediaServer.active = stream
        session.mediaServer.lastStream = .init(item: item, client: client, streamURL: plan.streamURL, failure: nil)
        stream.isOpening = false
        let model = session.controller.model
        model.media = FlayerMediaInfo(title: plan.title, sourceURL: plan.streamURL, engine: .mpv, renderer: "Test")
        model.duration = 50; model.position = 12; model.phase = .playing
        return (stream, subtitles)
    }

    /// Makes `url` the coordinator's last open and fails that open, on the system engine so no mpv starts.
    static func failOpen(_ url: URL, in c: PlaybackCoordinator) async {
        c.willStartAVFoundation = { throw FlayerError(category: .network, message: "测试失败", recoveries: [.retry]) }
        defer { c.willStartAVFoundation = nil }
        try? await c.open(.init(source: .url(url), autoplay: false, enginePreference: .avfoundation))
    }

    static func reports(_ mock: MockMediaServer, _ path: String) -> [[String: Any]] {
        mock.requests.filter { $0.path == path }.compactMap { try? JSONSerialization.jsonObject(with: $0.body) as? [String: Any] }
    }

    /// Runs `body` and returns how long it took and how much of that the whole process was starved of CPU.
    /// A heartbeat on its own dedicated thread (not a task, not the main actor, not the cooperative pool) sleeps
    /// 20 ms in a loop and adds up how much later than that each wake-up came, above a 0.1 s tolerance. Such a
    /// thread is late only when the process as a whole could not get CPU, so that is what is compensated.
    /// NOT compensated: time the product itself spends holding the main actor (a synchronous block during quit
    /// counts in full against the bound), and a main actor held by another suite. In a parallel test run the
    /// latter can still make this bound fail; the gate for this test is the serial run.
    /// The thread has finished, and its sum is read under a lock, when this returns.
    static func measuringStalls(_ body: () async -> Void) async -> (elapsed: Double, stalled: Double) {
        let heartbeat = StallHeartbeat()
        let started = ProcessInfo.processInfo.systemUptime
        heartbeat.start()
        await body()
        let elapsed = ProcessInfo.processInfo.systemUptime - started
        return (elapsed, heartbeat.stopAndJoin())
    }

    static func wait(seconds: Double = 6, _ predicate: () -> Bool) async throws {
        var deadline = ProcessInfo.processInfo.systemUptime + seconds
        // The condition is checked once more after the deadline, and time the process spent unable to run
        // this test (other tests hold the main actor, the machine is saturated) is not counted against it:
        // the bound is for the condition to become true, not for the scheduler to be generous.
        while true {
            if predicate() { return }
            let before = ProcessInfo.processInfo.systemUptime
            if before >= deadline { break }
            try await Task.sleep(nanoseconds: 20_000_000)
            let stalled = ProcessInfo.processInfo.systemUptime - before - 0.02
            if stalled > 0.5 { deadline += stalled }
        }
        throw MPVBackendError.timedOut
    }
}

/// A heartbeat on a dedicated Thread: sleeps `interval`, and adds up every wake-up overshoot above `tolerance`.
/// The sum is read only after the thread has finished.
private final class StallHeartbeat: Sendable {
    private struct State { var stop = false; var sum = 0.0 }
    private let state = OSAllocatedUnfairLock(initialState: State())
    private let finished = DispatchSemaphore(value: 0)
    private let interval = 0.02
    /// Timer slack of a few milliseconds per wake-up is not a stall and must not add up to an allowance.
    private let tolerance = 0.1

    func start() {
        let thread = Thread { [self] in
            var last = ProcessInfo.processInfo.systemUptime
            while !state.withLock({ $0.stop }) {
                Thread.sleep(forTimeInterval: interval)
                let now = ProcessInfo.processInfo.systemUptime
                let overshoot = now - last - interval
                last = now
                if overshoot > tolerance { state.withLock { $0.sum += overshoot } }
            }
            finished.signal()
        }
        thread.qualityOfService = .userInitiated
        thread.start()
    }

    /// Stops the thread, waits until it has ended and returns the total.
    func stopAndJoin() -> Double {
        state.withLock { $0.stop = true }
        finished.wait()
        return state.withLock { $0.sum }
    }
}

/// Holds a server answer back until the test opens the gate, or until `cap` seconds have passed.
private final class ServerGate: @unchecked Sendable {
    private let condition = NSCondition()
    private let cap: TimeInterval
    private var isOpen = false
    private var didAnswer = false
    private var didArrive = false
    init(cap: TimeInterval) { self.cap = cap }
    func open() { condition.lock(); isOpen = true; condition.broadcast(); condition.unlock() }
    /// Called on the server's thread: blocks, then records that the server answered.
    func holdAnswer() {
        condition.lock(); defer { condition.unlock() }
        didArrive = true
        let deadline = Date().addingTimeInterval(cap)
        while !isOpen, condition.wait(until: deadline) {}
        didAnswer = true
    }
    /// True once a request has reached the gate.
    var arrived: Bool { condition.lock(); defer { condition.unlock() }; return didArrive }
    /// True once the route got past the gate (opened by the test, or the cap ran out).
    var answered: Bool { condition.lock(); defer { condition.unlock() }; return didAnswer }
}
