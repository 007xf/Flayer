import AVFoundation
import Foundation
import Testing
@testable import Flayer

@MainActor
@Suite("Network cache review fixes", .serialized)
struct NetworkCacheReviewFixTests {
    // MARK: AVFoundation initial seek

    @Test func initialSeekIsQueuedAtLoadAndIssuedOnlyWhenTheItemIsReady() async throws {
        let engine = PlaybackEngine()
        var requested: [CMTime] = []
        var finish: (@Sendable (Bool) -> Void)?
        engine.initialSeekPerformer = { time, _, completion in
            requested.append(time)
            finish = completion
        }
        let item = AVPlayerItem(asset: AVURLAsset(url: URL(fileURLWithPath: "/nonexistent/flayer-fixture.mp4")))
        engine.player.replaceCurrentItem(with: item)

        // Load time: the position is recorded and playback is held, but no seek reaches the player,
        // because AVFoundation rejects a completion-handler seek on an item that is not ready.
        engine.prepareInitialSeek(to: 42, duration: 100)
        #expect(requested.isEmpty)
        #expect(engine.hasPendingInitialSeek)

        // The readiness observation issues it exactly once, at the (clamped) position.
        engine.performInitialSeekIfNeeded(item: item, generation: 0)
        engine.performInitialSeekIfNeeded(item: item, generation: 0)
        #expect(requested.map { $0.seconds } == [42])
        #expect(engine.hasPendingInitialSeek)

        // Completion releases the hold.
        finish?(true)
        await Task.yield()
        #expect(!engine.hasPendingInitialSeek)
        engine.unload()
    }

    @Test func initialSeekPositionIsClampedAndInvalidPositionsAreIgnored() {
        let engine = PlaybackEngine()
        var requested: [CMTime] = []
        engine.initialSeekPerformer = { time, _, _ in requested.append(time) }
        let item = AVPlayerItem(asset: AVURLAsset(url: URL(fileURLWithPath: "/nonexistent/flayer-fixture.mp4")))
        engine.player.replaceCurrentItem(with: item)
        engine.prepareInitialSeek(to: 500, duration: 100)
        engine.performInitialSeekIfNeeded(item: item, generation: 0)
        #expect(requested.map { $0.seconds } == [100])
        for position in [0, -3, .infinity, .nan] as [Double] {
            engine.prepareInitialSeek(to: position, duration: 100)
            engine.performInitialSeekIfNeeded(item: item, generation: 0)
        }
        #expect(requested.count == 1)
        engine.unload()
    }

    /// The item status observer itself issues the queued seek once the item is ready, and readiness
    /// is reported only after the seek completes. Real AVPlayer over a loopback server; the seek
    /// goes through the seam, so no audio is rendered and nothing depends on timing.
    @Test(.timeLimit(.minutes(1)))
    func readyObserverIssuesTheInitialSeekBeforeReportingReady() async throws {
        let media = Self.silentWave(seconds: 20)
        let server = try LoopbackHTTPServer { _ in .init(headers: ["Content-Type": "audio/wav"], body: media) }
        let base = try await server.start()
        defer { server.stop() }

        enum Event: Equatable { case seek(Double), ready }
        let (events, sink) = AsyncStream<Event>.makeStream()
        let engine = PlaybackEngine()
        engine.player.isMuted = true
        engine.initialSeekPerformer = { time, _, completion in
            sink.yield(.seek(time.seconds))
            completion(true)
        }
        engine.onItemReady = { _ in sink.yield(.ready) }

        var source = MediaSource(url: base.appendingPathComponent("fixture/film.wav"), kind: .url)
        source.startPosition = 7
        await engine.load(source, autoplay: false)
        var seen: [Event] = []
        for await event in events {
            seen.append(event)
            if event == .ready { break }
        }
        #expect(seen == [.seek(7), .ready])
        #expect(!engine.hasPendingInitialSeek)
        #expect(engine.isReadyForPlayback)
        engine.unload()
    }

    private static func silentWave(seconds: Int) -> Data {
        let samples = 8_000 * seconds
        var result = Data()
        func put<T: FixedWidthInteger>(_ number: T) {
            var value = number.littleEndian
            withUnsafeBytes(of: &value) { result.append(contentsOf: $0) }
        }
        result.append(contentsOf: "RIFF".utf8); put(UInt32(36 + samples * 2))
        result.append(contentsOf: "WAVEfmt ".utf8); put(UInt32(16)); put(UInt16(1)); put(UInt16(1))
        put(UInt32(8_000)); put(UInt32(16_000)); put(UInt16(2)); put(UInt16(16))
        result.append(contentsOf: "data".utf8); put(UInt32(samples * 2))
        result.append(Data(count: samples * 2))
        return result
    }

    // MARK: mpv diagnostic-log refusal

    @Test func diagnosticLogRefusesCredentialEvidenceOnly() throws {
        try withPlayer { player in
            player.diagnosticLogEnabled = { true }
            let refused = [
                "https://media.example.invalid/film.mp4?signature=fixture-lease",
                "https://media.example.invalid/film.mp4?X-Amz-Signature=fixture-lease",
                "https://media.example.invalid/film.mp4?token=fixture-lease",
                "https://fixture-user:fixture-pass@media.example.invalid/film.mp4",
                "https://media.example.invalid/auth/fixture/film.mp4"
            ]
            for address in refused {
                let source = MediaSource(url: URL(string: address)!, kind: .url)
                #expect(throws: FlayerError.self) { try player.protectNetworkCredentialsInMPVLog(source) }
            }
            var withHeader = MediaSource(url: URL(string: "https://media.example.invalid/film.mp4")!, kind: .url)
            withHeader.headers = ["Authorization": "fixture-auth"]
            #expect(throws: FlayerError.self) { try player.protectNetworkCredentialsInMPVLog(withHeader) }
            var viaReferer = MediaSource(url: URL(string: "https://media.example.invalid/film.mp4")!, kind: .url)
            viaReferer.referer = "https://page.example.invalid/watch?token=fixture-lease"
            #expect(throws: FlayerError.self) { try player.protectNetworkCredentialsInMPVLog(viaReferer) }
        }
    }

    @Test func diagnosticLogAllowsLiveRoomsAndOrdinaryQueries() throws {
        try withPlayer { player in
            player.diagnosticLogEnabled = { true }
            // Ordinary query strings, a fragment and plain request headers are not credential evidence.
            var web = MediaSource(url: URL(string: "https://media.example.invalid/video.mp4?itag=22&range=0-1000#part")!, kind: .url)
            web.headers = ["User-Agent": "fixture-agent", "Referer": "https://page.example.invalid/watch?v=1", "Accept": "*/*"]
            try player.protectNetworkCredentialsInMPVLog(web)
            // A live stream is exempt even when its address carries a signed query.
            var live = MediaSource(url: URL(string: "https://live.example.invalid/room.flv?token=fixture-live&expires=1900000000")!, kind: .url)
            live.isLiveStream = true
            live.headers = ["Cookie": "fixture-cookie"]
            try player.protectNetworkCredentialsInMPVLog(live)
            // With diagnostics off nothing is refused.
            player.diagnosticLogEnabled = { false }
            try player.protectNetworkCredentialsInMPVLog(MediaSource(url: URL(string: "https://media.example.invalid/a.mp4?signature=fixture")!, kind: .url))
        }
    }

    // MARK: Persisted titles

    @Test func liveRoomAndWebPageTitlesSurvivePersistence() throws {
        let room = MediaSource(url: URL(string: "https://live.bilibili.com/42")!, kind: .url, title: "Fixture room title")
        #expect(MediaPersistence.source(room)?.title == "Fixture room title")
        let page = MediaSource(url: URL(string: "https://www.youtube.com/watch?v=abcdefghijk&token=fixture-secret")!, kind: .url,
                               title: "Fixture video title")
        let saved = try #require(MediaPersistence.source(page))
        #expect(saved.title == "Fixture video title")
        #expect(!saved.url.absoluteString.contains("fixture-secret"))
    }

    @Test func titlesThatCouldCarryASecretAreDropped() throws {
        for title in ["https://cdn.example.invalid/x?token=fixture-secret", "Bearer fixture-secret", "token=fixture-secret",
                      "line\nbreak"] {
            let room = MediaSource(url: URL(string: "https://live.bilibili.com/42")!, kind: .url, title: title)
            #expect(MediaPersistence.source(room)?.title == "")
        }
    }

    private func withPlayer(_ body: (PlaybackCoordinator) throws -> Void) throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("flayer-review-fix-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let configuration = PlaybackCoordinatorConfiguration(softwareRendering: true, audioEnabled: false, playbackRangeStorageURL: nil)
        let player = PlaybackCoordinator(configuration: configuration, playlist: .init(fileURL: directory.appendingPathComponent("playlist.json")),
                                         library: .init(databaseURL: directory.appendingPathComponent("library.sqlite")))
        defer { player.library.close() }
        try body(player)
    }
}
