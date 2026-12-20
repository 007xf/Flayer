import AppKit
import Foundation
import Testing
@testable import Flayer

@MainActor @Suite(.serialized)
struct LiveEdgeTransportTests {
    private enum Failure: Error { case timeout }
    private final class Publication: @unchecked Sendable {
        private let lock = NSLock()
        private var audio: Data
        init(_ seconds: Int) { audio = Self.make(seconds) }
        func publish(_ seconds: Int) { let next = Self.make(seconds); lock.withLock { audio = next } }
        var response: LoopbackHTTPServer.Response {
            lock.withLock { .init(headers: ["Content-Type": "audio/wav"], body: audio) }
        }
        private static func make(_ seconds: Int) -> Data {
            Data(SurroundFixtures.wav(channels: 1, rate: 8_000, data: [UInt8](repeating: 0, count: seconds * 16_000)))
        }
    }

    private func until(_ state: () async throws -> Bool) async throws {
        let deadline = ContinuousClock.now.advanced(by: .seconds(7))
        while try await !state() {
            if ContinuousClock.now >= deadline { throw Failure.timeout }
            try await Task.sleep(nanoseconds: 30_000_000)
        }
    }
    /// The origin changes its currently broadcast content at the same URL during pause.
    /// Independent durations identify the edition that native mpv has actually demuxed.
    private func withBroadcast(status: LiveRoomInfo.Status = .live,
                               _ body: (PlaybackCoordinator, Publication, MPVBackend) async throws -> Void) async throws {
        let dir = try AudioTestSupport.makeFolder("live-edge")
        defer { try? FileManager.default.removeItem(at: dir) }
        let publication = Publication(45)
        let http = try LoopbackHTTPServer { req in req.path == "/broadcast.wav" ? publication.response : .notFound }
        let url = try await http.start().appendingPathComponent("broadcast.wav")
        defer { http.stop() }
        try await withRoom(at: url, status: status, transport: .http, folder: dir) { c, core in
            try await until { c.model.phase == .playing && (c.model.duration ?? 0) > 40 }
            try await body(c, publication, core)
        }
    }
    private func withRoom(at url: URL, status: LiveRoomInfo.Status, transport: LiveTransport, folder dir: URL,
                          _ body: (PlaybackCoordinator, MPVBackend) async throws -> Void) async throws {
        let host = "broadcast.example.com"
        let adapter = QualityFixtureAdapter(host: host, status: status) {
            [LiveStreamCandidate(id: "test-origin", variantID: "v", label: "fixture", url: url,
                                 transport: transport, container: url.pathExtension, lineID: "loopback", height: 720)]
        }
        _ = NSApplication.shared
        var cfg = PlaybackCoordinatorConfiguration(softwareRendering: true, audioEnabled: false, hardwareDecoding: false, persistHistory: false)
        cfg.similarFiles = .selected
        let defaults = TemporaryDefaults.make()
        let c = PlaybackCoordinator(configuration: cfg,
                  playlist: PlaylistStore(fileURL: dir.appendingPathComponent("playlist.json"), defaults: defaults),
                  library: MediaLibrary(databaseURL: dir.appendingPathComponent("library.sqlite")), commandDefaults: defaults)
        c.liveResolver = NativeLiveResolver(registry: LiveSiteRegistry(adapters: [adapter]),
            session: .init(store: LiveSessionStore()), capabilities: .init())
        defer { c.library.close() }
        do {
            try await c.open(.init(source: .url(URL(string:"https://\(host)/watch/1")!), enginePreference: .mpv))
            let core = try #require(c.mpv)
            try await body(c, core)
        } catch { await c.shutdown(); throw error }
        await c.shutdown()
    }
    @Test(.timeLimit(.minutes(1)), arguments: [false, true])
    func pausedBroadcastJumpsToNewPublication(explicitButton: Bool) async throws {
        try await withBroadcast { c, origin, core in
            try #require(c.model.live != nil)
            let generation = (await core.playbackSnapshot()).generation, logical = c.generation
            c.pause(); try await until { c.model.phase == .paused }
            origin.publish(79)
            if explicitButton { c.seek(.liveEdge); c.seek(.liveEdge) } else { c.togglePlayPause() }
            try await until { c.model.phase == .playing && (c.model.duration ?? 0) > 75 }
            let after = await core.playbackSnapshot()
            #expect(after.generation == generation + 1)
            #expect(c.generation == logical)
            #expect(after.position < 10)
        }
    }
    @Test(.timeLimit(.minutes(1)))
    func aReplayResumesTheSameNativeGeneration() async throws {
        try await withBroadcast(status: .replay) { c, origin, core in
            #expect(c.model.live == nil)
            let generation = (await core.playbackSnapshot()).generation
            c.pause(); try await until { c.model.phase == .paused }
            c.seek(.liveEdge)  // A stale UI/CLI live command must not alter a VOD.
            c.seek(.absolute(15)); try await until { abs(c.model.position-15) < 1 }
            origin.publish(79)
            c.play(); try await until { c.model.phase == .playing }
            #expect((await core.playbackSnapshot()).generation == generation)
            #expect(c.model.position >= 14 && c.model.position < 20)
        }
    }
    @Test(.timeLimit(.minutes(1)))
    func intentionalDVRSeekWhilePausedRetainsSelection() async throws {
        try await withBroadcast { c, origin, core in
            let generation = (await core.playbackSnapshot()).generation
            c.pause(); try await until { c.model.phase == .paused }
            c.seek(.absolute(12)); try await until { abs(c.model.position-12) < 1 }
            origin.publish(79)
            c.play(); try await until { c.model.phase == .playing }
            #expect((await core.playbackSnapshot()).generation == generation)
            #expect(c.model.position >= 11 && c.model.position < 16)
        }
    }

    /// Serve a true six-segment rolling window, including while the player is paused.
    /// Two nonoverlapping numbered publications have different native video dimensions.
    /// A command acknowledgement or manifest GET alone does not demonstrate catch-up.
    @Test(.timeLimit(.minutes(1)), .enabled(if: FixtureFFmpeg.shouldRun()))
    func pauseResumeRejoinsAMovingHLSOrigin() async throws {
        let dir = try AudioTestSupport.makeFolder("live-edge-hls")
        defer { try? FileManager.default.removeItem(at: dir) }
        func encode(_ prefix: String, start: Int, size: String, color: String) throws {
            let enc = try FixtureFFmpeg.makeProcess()
            enc.arguments = ["-nostdin","-hide_banner","-loglevel","error","-f","lavfi","-i",
                "color=c=\(color):duration=24:size=\(size):rate=8","-f","lavfi","-i","sine=frequency=400:duration=24",
                "-flags","+cgop","-g","8","-sc_threshold","0","-c:v","libx264","-preset","ultrafast","-pix_fmt","yuv420p",
                "-c:a","aac","-f","hls","-start_number",String(start),"-hls_time","1","-hls_list_size","0",
                "-hls_segment_filename",dir.appendingPathComponent("\(prefix)%d.ts").path,dir.appendingPathComponent("\(prefix).m3u8").path]
            enc.standardOutput = FileHandle.nullDevice
            try enc.run(); enc.waitUntilExit(); try #require(enc.terminationStatus == 0)
        }
        try encode("a", start: 0, size: "96x64", color:"red")
        try encode("b", start: 100, size: "128x72", color:"lime")
        let segments = try Dictionary(uniqueKeysWithValues: FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys:nil)
            .filter { $0.pathExtension == "ts" }.map { ("/"+$0.lastPathComponent, try Data(contentsOf:$0)) })
        final class Manifest: @unchecked Sendable {
            private let lock = NSLock()
            private var epoch = ProcessInfo.processInfo.systemUptime
            private var prefix = "a", sequence = 0
            func advancePublication() { lock.withLock { epoch=ProcessInfo.processInfo.systemUptime; prefix="b"; sequence=100 } }
            var text: String {
                lock.withLock {
                    let first = sequence + min(18,max(0,Int(ProcessInfo.processInfo.systemUptime-epoch)))
                    let entries = (first..<(first+6)).map { "#EXTINF:1.000000,\n\(prefix)\($0).ts" }.joined(separator:"\n")
                    return "#EXTM3U\n#EXT-X-VERSION:3\n#EXT-X-TARGETDURATION:1\n#EXT-X-MEDIA-SEQUENCE:\(first)\n\(entries)\n"
                }
            }
        }
        let manifest = Manifest()
        let http = try LoopbackHTTPServer { req in
            if req.path == "/live.m3u8" { return .text(manifest.text,type:"application/vnd.apple.mpegurl") }
            if let part = segments[req.path] { return .init(headers:["Content-Type":"video/mp2t"],body:part) }
            return .notFound
        }
        let url = try await http.start().appendingPathComponent("live.m3u8")
        defer { http.stop() }
        try await withRoom(at:url,status:.live,transport:.hls,folder:dir) { c, core in
            @MainActor func advances(width: Int, prefix: String) async throws {
                var firstPTS: Double?
                var last = ""
                do {
                    try await until {
                        let native = await core.playbackSnapshot()
                        last = "phase=\(c.model.phase) width=\(native.width ?? -1) pts=\(native.position) codec=\(native.videoCodec ?? "-")"
                        guard c.model.phase == .playing, native.state == .playing, native.width == width,
                              native.videoCodec != nil, http.requests.contains(where: { $0.path.hasPrefix("/"+prefix) && $0.path.hasSuffix(".ts") }) else { return false }
                        guard let base = firstPTS else { firstPTS = native.position; return false }
                        return native.position > base + 0.15
                    }
                } catch {
                    Issue.record("Expected \(prefix) HLS window playing at native width \(width): \(last)")
                    throw error
                }
            }
            try await advances(width:96,prefix:"a")
            let initial = (await core.playbackSnapshot()).generation
            c.pause(); try await until { c.model.phase == .paused }
            manifest.advancePublication()
            c.togglePlayPause()
            try await advances(width:128,prefix:"b")
            #expect((await core.playbackSnapshot()).generation == initial+1)
        }
    }
}
