import Foundation
import Testing
@testable import Flayer

@Suite("Original menu leaves use real queue services", .serialized)
@MainActor
struct CommandPlaylistIntegrationTests {
    @Test func repeatShuffleSortRemovalAndFavoritePersistThroughOriginalIDs() async throws {
        let folder = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let a = folder.appendingPathComponent("a.mp4"), b = folder.appendingPathComponent("b.mkv"), missing = folder.appendingPathComponent("missing.mkv")
        try Data([1]).write(to: a); try Data([1,2,3]).write(to: b)
        let first = MediaSource(url: a, title: "Z title"), second = MediaSource(url: b, title: "A title")
        let store = PlaylistStore(fileURL: folder.appendingPathComponent("playlist.json")); store.load(sources: [first,second,MediaSource(url:missing)])
        store.setCurrent(first)
        let library = MediaLibrary(databaseURL: folder.appendingPathComponent("library.sqlite"))
        let c = CatalogFixtureController(), runtime = CommandCatalogRuntime(controller:c,catalog:try CommandCatalog())
        let service = CommandPlaylistServices(playlist:store,library:library,currentSource:{first}); runtime.playlistServices = service
        func perform(_ key: String) { #expect(runtime.perform(.init(rawValue:"flayer.menu."+key))); #expect(runtime.lastError == nil) }
        perform("101_0_9_11_3"); #expect(store.repeatMode == .one)
        #expect(runtime.state(of:.init(rawValue:"flayer.menu.101_0_9_11_3"))?.isChecked == true)
        perform("101_0_9_11_2"); #expect(store.repeatMode == .all)
        perform("101_0_9_11_1"); #expect(store.repeatMode == .none)
        perform("101_0_9_11_0"); #expect(store.repeatMode == .all)
        perform("101_0_9_14"); #expect(store.shuffleEnabled)
        perform("101_0_9_14"); #expect(!store.shuffleEnabled)
        perform("101_0_9_9_4_3"); #expect(store.items.count == 2 && !store.items.contains { $0.url == missing })
        perform("101_0_9_9_5_3"); #expect(store.items.map(\.title) == ["A title","Z title"])
        #expect(store.currentItem?.id == first.id)
        perform("111_0_8_4"); #expect(store.items.map { $0.url.lastPathComponent } == ["a.mp4","b.mkv"])
        perform("111_0_8_6"); #expect(store.items.map(\.id) == [first.id,second.id])
        perform("111_0_8_1"); #expect(store.items.map(\.id) == [second.id,first.id])
        perform("101_0_3_0"); #expect(library.isFavorite(url:a))
        perform("101_0_3_0"); #expect(!library.isFavorite(url:a))
        #expect(runtime.state(of:.init(rawValue:"flayer.menu.111_0_7_0"))?.isEnabled == false)
        runtime.selectionProvider = { [second.id] }
        perform("111_0_7_0"); #expect(store.items.map(\.id) == [first.id])
        #expect(try Data(contentsOf:a) == Data([1]) && Data(contentsOf:b) == Data([1,2,3]))
        store.flush()
        let restored = PlaylistStore(fileURL:store.storageURL)
        #expect(restored.repeatMode == .all && !restored.shuffleEnabled)
        #expect(restored.items.map(\.url) == [a])
        runtime.shutdown(); library.close()
    }

    @Test func typedExportIsPrivateSafeAndImportableAndCannotClobberMedia() async throws {
        let folder = try temporaryFolder(); defer { try? FileManager.default.removeItem(at:folder) }
        let media = folder.appendingPathComponent("original.mp4"); try Data([7,8,9]).write(to:media)
        let store = PlaylistStore(fileURL:folder.appendingPathComponent("playlist.json"))
        var source = MediaSource(url:media); source.headers = ["Cookie":"PRIVATE_COOKIE"]
        store.load(sources:[source,MediaSource(url:URL(string:"https://cdn.example.com/private.flv?token=SIGNED_SECRET")!,kind:.url)])
        let library = MediaLibrary(databaseURL:folder.appendingPathComponent("library.sqlite"))
        let c = CatalogFixtureController(), runtime = CommandCatalogRuntime(controller:c,catalog:try CommandCatalog())
        runtime.playlistServices = .init(playlist:store,library:library,currentSource:{source})
        let output = folder.appendingPathComponent("saved.m3u8")
        runtime.inputHandler = { request in #expect(request.purpose == .savePlaylist); return .destination(output,allowOverwrite:false) }
        runtime.perform(.init(rawValue:"flayer.menu.111_0_4_1"))
        try await wait { FileManager.default.fileExists(atPath:output.path) }
        let text = try String(contentsOf:output,encoding:.utf8)
        #expect(!text.contains("PRIVATE_COOKIE") && !text.contains("SIGNED_SECRET") && !text.contains("cdn.example"))
        #expect(try PlaylistCodec.parse(url:output).map(\.source.url) == [media])
        runtime.inputHandler = { _ in .destination(media,allowOverwrite:true) }
        runtime.perform(.init(rawValue:"flayer.menu.111_0_4_1"))
        try await wait { runtime.lastError != nil }
        #expect(runtime.lastError?.category == .permissionDenied)
        #expect(try Data(contentsOf:media) == Data([7,8,9]))
        runtime.shutdown(); library.close()
    }

    @Test func typedInputCancellationStaleIdentityAndChapterSectionDoNotUseMockSuccess() async throws {
        let c = CatalogFixtureController(), runtime = CommandCatalogRuntime(controller:c,catalog:try CommandCatalog())
        var identity = "A"; runtime.mediaIdentity = { identity }
        runtime.inputHandler = { _ in identity = "B"; return .number(1.75) }
        runtime.perform(.init(rawValue:"flayer.menu.101_0_18_17"))
        for _ in 0..<20 { await Task.yield() }
        #expect(c.trace.isEmpty && runtime.lastError == nil)
        runtime.inputHandler = { _ in nil }
        runtime.perform(.init(rawValue:"flayer.menu.101_0_18_17"))
        for _ in 0..<20 { await Task.yield() }
        #expect(c.trace.isEmpty)
        c.model.position = 12; c.model.duration = 30; c.model.chapters = [.init(id:0,title:"First",start:0),.init(id:1,title:"Second",start:10),.init(id:2,title:"Third",start:20)]
        runtime.perform(.init(rawValue:"flayer.menu.101_0_9_10_13"))
        #expect(c.model.abLoop == .init(start:10,end:20))
        #expect(c.recursivePerformCalls == 0)
        runtime.shutdown()
    }

    @Test func originalPreviousNextImportAppendAndNumericLeavesReachNativeBackend() async throws {
        let folder = try temporaryFolder(); defer { try? FileManager.default.removeItem(at:folder) }
        let ffmpeg = try #require(BackendToolLocator.executable("ffmpeg"))
        let a = folder.appendingPathComponent("01 native.mp4"), b = folder.appendingPathComponent("02 native.mp4")
        let generation = try await BackendProcess.run(executable:ffmpeg,arguments:["-hide_banner","-loglevel","error","-f","lavfi","-i","testsrc2=duration=4:size=160x120:rate=10","-c:v","libx264",a.path])
        #expect(generation.status == 0); try FileManager.default.copyItem(at:a,to:b)
        let store = PlaylistStore(fileURL:folder.appendingPathComponent("playlist.json"))
        let library = MediaLibrary(databaseURL:folder.appendingPathComponent("library.sqlite"))
        let c = PlaybackCoordinator(configuration:.init(softwareRendering:true,audioEnabled:false,persistHistory:false),playlist:store,library:library)
        do {
            try await c.open(.init(source:.files([a,b]),autoplay:false))
            let runtime = try #require(c.commandRuntime)
            runtime.playlistServices = .init(playlist:store,library:library,currentSource:{[weak c] in c?.originalSource})
            runtime.mediaIdentity = { [weak c] in String(c?.generation ?? 0) }
            c.perform(.init(rawValue:"flayer.menu.101_0_9_3"))
            try await wait { c.model.media?.sourceURL == b && c.model.phase == .playing }
            c.perform(.init(rawValue:"flayer.menu.101_0_9_2"))
            try await wait { c.model.media?.sourceURL == a && c.model.phase == .playing }
            let before = c.generation
            runtime.inputHandler = { request in
                switch request.purpose {
                case .appendFiles: return .urls([b])
                case .subtitleDelay: return .number(1.25)
                case .audioDelay: return .number(-0.35)
                default: return nil
                }
            }
            c.perform(.init(rawValue:"flayer.menu.111_0_6_0"))
            try await wait { store.items.count == 3 }
            #expect(c.generation == before && c.model.media?.sourceURL == a)
            c.perform(.init(rawValue:"flayer.menu.101_0_10_10_0"))
            c.perform(.init(rawValue:"flayer.menu.101_0_12_17_0"))
            try await wait { c.model.subtitleDelay == 1.25 && abs(c.model.audioDelay + 0.35) < 0.001 }
            let core = try #require(c.mpv)
            #expect(try await core.propertyDouble("sub-delay") == 1.25)
            #expect(abs((try await core.propertyDouble("audio-delay") ?? 0) + 0.35) < 0.001)
            let playlistFile = folder.appendingPathComponent("new.pls")
            try PlaylistCodec.write(items:[MediaSource(url:b),MediaSource(url:a)],to:playlistFile)
            runtime.inputHandler = { _ in .urls([playlistFile]) }
            c.perform(.init(rawValue:"flayer.menu.111_0_4_0"))
            try await wait { c.model.media?.sourceURL == b && c.model.phase == .playing }
            #expect(store.items.map(\.url) == [b,a])
            await c.shutdown(); library.close()
        } catch { await c.shutdown(); library.close(); throw error }
    }

    private func temporaryFolder() throws -> URL {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("Flayer-queue-tests-"+UUID().uuidString)
        try FileManager.default.createDirectory(at:folder,withIntermediateDirectories:true)
        return folder
    }
    private func wait(_ predicate: () -> Bool) async throws {
        for _ in 0..<300 { if predicate() { return }; try await Task.sleep(nanoseconds:10_000_000) }
        throw MPVBackendError.timedOut
    }
}
