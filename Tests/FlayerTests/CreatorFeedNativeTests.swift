import Foundation
import Testing
@testable import Flayer

@Suite("CreatorFeedNative", .serialized, .timeLimit(.minutes(2)))
@MainActor struct CreatorFeedNativeTests {
    private nonisolated static var mpvInstalled: Bool { MPVBackend.defaultLibraryCandidates.contains { FileManager.default.fileExists(atPath:$0) } }
    @Test(.enabled(if: mpvInstalled))
    func localFeedThroughSessionToRealPlayerAndOriginalPage() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("CreatorFeedNative-" + UUID().uuidString, isDirectory:true)
        try FileManager.default.createDirectory(at:dir,withIntermediateDirectories:false,attributes:[.posixPermissions:0o700])
        defer { try? FileManager.default.removeItem(at:dir) }
        let wav = Data(SurroundFixtures.wav(channels:1,rate:16000,data:[UInt8](repeating:0,count:16000*2*3)))
        let xml = """
        <rss version="2.0"><channel><item><guid isPermaLink="false">id1</guid><title>Synthetic WAV</title>
        <link>/articles/first</link><enclosure url="/tone.wav?signature=synthetic-only" type="audio/wav"/></item>
        <item><guid isPermaLink="false">id2</guid><title>Notes</title><link>/articles/second</link></item></channel></rss>
        """
        let server = try LoopbackHTTPServer { r in
            switch r.path { case "/feed": return .text(xml,type:"application/rss+xml")
            case "/tone.wav": return .init(headers:["Content-Type":"audio/wav"],body:wav)
            default: return .notFound }
        }
        let origin = try await server.start(); defer { server.stop() }
        let p = FlayerPreferencesStore(fileURL:dir.appendingPathComponent("prefs.json"))
        p.value.vodEnabled = true; try p.setVodFeature(.creatorSubscriptions,enabled:true)
        let netStore = CreatorSubscriptionStore(backing:CreatorTestBacking(),enabled:{ p.creatorGrant })
        let defaults = TemporaryDefaults.make()
        let coord = PlaybackCoordinator(configuration:.init(softwareRendering:true,audioEnabled:false,persistHistory:true),
            playlist:PlaylistStore(fileURL:dir.appendingPathComponent("playlist.json"),defaults:defaults),
            library:MediaLibrary(databaseURL:dir.appendingPathComponent("library.sqlite")),commandDefaults:defaults,installsCommandRuntime:false)
        let session = FlayerSession(controller:coord); session.attachedPreferences = p
        var browser: [URL] = []
        do {
            let feed = try await netStore.subscribe(origin.appendingPathComponent("feed").absoluteString + "?private=feed-only")
            #expect(server.requests.isEmpty)
            _ = try await netStore.refresh(feed)
            let items = try await netStore.items(for:feed); #expect(items.count == 2)
            #expect(server.requests.map(\.path) == ["/feed"]); #expect(browser.isEmpty && coord.model.media == nil)
            let opened = try await session.openSubscriptionItem(feed:feed,item:items[0].id,using:netStore,browse:{ browser.append($0); return true })
            #expect(opened == .playing); #expect(browser.isEmpty)
            #expect(coord.originalSource?.kind == .virtual); #expect(coord.model.media?.title == "Synthetic WAV" && coord.model.engine == .mpv)
            #expect(server.requests.contains { $0.path == "/tone.wav" })
            #expect(!server.requests.contains { $0.path == "/tone.wav" && $0.target.contains("feed-only") })
            let generation = coord.generation
            let page = try await session.openSubscriptionItem(feed:feed,item:items[1].id,using:netStore,browse:{ browser.append($0); return true })
            #expect(page == .openedOriginal); #expect(browser.map(\.path) == ["/articles/second"]); #expect(coord.generation == generation)
            #expect(!server.requests.contains { $0.path.hasPrefix("/articles/") })
        } catch { await coord.shutdown(); coord.library.close(); throw error }
        await coord.shutdown(); coord.playlist.flush(); coord.library.close()
        for url in try FileManager.default.contentsOfDirectory(at:dir,includingPropertiesForKeys:nil)
            where url.pathExtension == "json" || url.lastPathComponent.hasPrefix("library") {
            let b = try Data(contentsOf:url)
            #expect(b.range(of:Data("synthetic-only".utf8)) == nil && b.range(of:Data("feed-only".utf8)) == nil)
        }
    }
}
