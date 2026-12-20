import Foundation
import Testing

@testable import Flayer

@MainActor @Suite("Subscription watches the native EOF and then opens the next episode")
struct VodDiscoveryJoinedNativeTests {
    @Test func naturalEOFUpdatesCompletedEpisodeBeforeAdvancingButNotEpisodeTwoOnOpen() async throws {
        let dir = try ArtworkTestSupport.scratchFolder("joined-eof")
        defer { try? FileManager.default.removeItem(at: dir) }
        let tool = try #require(BackendToolLocator.executable("ffmpeg"))
        let clip = dir.appendingPathComponent("fixture.mp4")
        let made = try await BackendProcess.run(
            executable: tool,
            arguments: [
                "-nostdin", "-v", "error", "-f", "lavfi", "-i", "testsrc2=s=128x80:r=15:d=2", "-an", "-c:v", "libx264", "-g", "15",
                "-preset", "ultrafast", "-movflags", "+faststart", clip.path,
            ])
        #expect(made.status == 0)
        let video = try Data(contentsOf: clip)
        let server = try LoopbackHTTPServer { req in
            if req.path.hasSuffix(".mp4") { return .init(headers: ["Content-Type": "video/mp4"], body: video) }
            guard req.path.hasSuffix("/api.php/provide/vod/"), let host = req.header("host") else { return .notFound }
            return .json([
                "code": 1, "page": 1, "pagecount": 1, "limit": 1, "total": 1,
                "list": [
                    [
                        "vod_id": "fixture", "vod_name": "Paper Moons", "vod_year": "2026", "vod_play_from": "native",
                        "vod_play_url": "E1$http://\(host)/one.mp4#E2$http://\(host)/two.mp4",
                    ]
                ],
            ])
        }
        let base = try await server.start()
        defer { server.stop() }
        let source = VodSource(name: "Fixture", baseURL: base)
        let prefs = FlayerPreferencesStore(fileURL: dir.appendingPathComponent("prefs.json"))
        prefs.value.vodEnabled = true
        prefs.value.persistHistory = true
        prefs.value.vodSources = [source]
        let registry = RemoteDriveRegistry()
        let library = MediaLibrary(databaseURL: dir.appendingPathComponent("lib.sqlite"), drives: registry)
        let config = PlaybackCoordinatorConfiguration(
            softwareRendering: true, audioEnabled: false, persistHistory: true, playbackRangeStorageURL: nil)
        let ctrl = PlaybackCoordinator(
            configuration: config, playlist: PlaylistStore(fileURL: dir.appendingPathComponent("queue.json")), library: library)
        ctrl.drives = registry
        let session = FlayerSession(controller: ctrl)
        session.attachedPreferences = prefs
        session.vodPlayerFeatureEnabled = { $0 == .autoNextEpisode }
        session.vod.register(in: registry)
        try session.vod.discovery.setEnabled(.subscriptions, true)
        let row = try session.vod.discovery.subscribe(title: "Paper Moons", year: 2026)
        let key = VodIdentity.titleKey(title: "Paper Moons", year: 2026)
        let series = VodTitle(
            id: key, titleKey: key, title: "Paper Moons", year: 2026,
            offers: [
                .init(
                    source: source, vodID: "fixture", title: "Paper Moons",
                    lines: [
                        .init(
                            index: 0, name: "native",
                            episodes: [
                                .init(number: 1, label: "E1", streamURL: base.appendingPathComponent("one.mp4")),
                                .init(number: 2, label: "E2", streamURL: base.appendingPathComponent("two.mp4")),
                            ])
                    ], detailLoaded: true)
            ])
        let stable = try #require(session.vod.playbackSource(for: series, episode: 1))
        do {
            #expect(try session.vod.discovery.list().first?.previousEpisode == nil)
            try await ctrl.open(.init(source: .url(stable.url), autoplay: true, startTime: 0, enginePreference: .mpv))
            let deadline = Date().addingTimeInterval(15)
            while Date() < deadline {
                if try session.vod.discovery.list().first?.previousEpisode == 2 { break }
                try await Task.sleep(nanoseconds: 30_000_000)
            }
            let report = try #require(session.vod.discovery.list().first)
            #expect(report.id == row.id && report.watchedThrough == 1 && report.previousEpisode == 2)
            #expect(ctrl.originalSource.flatMap { VodURLCodec.decode($0.url) }?.episodeNumber == 2)
            #expect(server.requests.contains { $0.path == "/two.mp4" })
            await ctrl.shutdown()
            library.close()
        } catch {
            await ctrl.shutdown()
            library.close()
            throw error
        }
    }
}
