import Foundation
import Testing
@testable import Flayer

@Suite("Command answers across a film change", .serialized)
@MainActor struct CommandInputMediaScopeTests {
    private func folder() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("Flayer-input-scope-" + UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    private func film(_ url: URL, _ title: String) -> FlayerMediaInfo {
        .init(title: title, sourceURL: url, engine: .mpv, renderer: "fixture")
    }

    @Test(arguments: [CommandInputPurpose.openFiles, .openFolder, .openURL, .openPlaylist,
                      .appendFiles, .appendFolder, .appendURL])
    func explicitOpenUsesTheReplyAfterAdvance(_ purpose: CommandInputPurpose) async throws {
        let c = CatalogFixtureController(), runtime = CommandCatalogRuntime(controller: c, catalog: try CommandCatalog())
        let dir = try folder(); defer { try? FileManager.default.removeItem(at: dir) }
        let first = film(dir.appendingPathComponent("a.mp4"), "时轨之门")
        let second = film(dir.appendingPathComponent("b.mp4"), "星环战记")
        let remote = try #require(URL(string: "https://example.org/selected.mp4"))
        let third = dir.appendingPathComponent("c.mp4"), list = dir.appendingPathComponent("queue.m3u8")
        c.model.media = first
        runtime.inputHandler = { req in
            #expect(req.purpose == purpose && c.model.media == first)
            c.model.media = second
            switch purpose {
            case .openURL, .appendURL: return .text(remote.absoluteString)
            case .openFolder, .appendFolder: return .urls([dir])
            case .openPlaylist: return .urls([list])
            default: return .urls([third])
            }
        }
        try await runtime.performInput(purpose, controller: c)
        #expect(c.trace == ["open"] && c.requests.count == 1)
        let request = try #require(c.requests.first)
        #expect(request.appendToPlaylist == [.appendFiles, .appendFolder, .appendURL].contains(purpose))
        switch (purpose, request.source) {
        case (.openFiles, .files(let urls)), (.appendFiles, .files(let urls)): #expect(urls == [third])
        case (.openFolder, .folder(let url)), (.appendFolder, .folder(let url)): #expect(url == dir)
        case (.openURL, .url(let url)), (.appendURL, .url(let url)): #expect(url == remote)
        case (.openPlaylist, .playlist(let url)): #expect(url == list)
        default: Issue.record("Wrong destination for \(purpose)")
        }
    }

    @Test(arguments: [CommandInputPurpose.savePlaylist, .appendText, .createAlbum, .renameAlbum, .deleteAlbum, .renamePlaylistItems])
    func queueAndAlbumUseTheSelectedObjectsNotTheNextFilm(_ purpose: CommandInputPurpose) async throws {
        let dir = try folder(); defer { try? FileManager.default.removeItem(at: dir) }
        let a = dir.appendingPathComponent("a.mp4"), b = dir.appendingPathComponent("b.mp4")
        try Data([1]).write(to: a); try Data([2]).write(to: b)
        let first = MediaSource(url: a, title: "时轨之门"), second = MediaSource(url: b, title: "星环战记")
        let store = PlaylistStore(fileURL: dir.appendingPathComponent("queue.json")); store.load(sources: [first, second])
        let library = MediaLibrary(databaseURL: dir.appendingPathComponent("db.sqlite")); defer { library.close() }
        let albumA = try library.savePlaylist(name: "时轨之门", sources: [first])
        let albumB = try library.savePlaylist(name: "星环战记", sources: [second])
        let c = CatalogFixtureController(), runtime = CommandCatalogRuntime(controller: c, catalog: try CommandCatalog())
        runtime.playlistServices = .init(playlist: store, library: library, currentSource: { store.currentItem })
        var selectedAlbum = albumA.id, selectedIDs: Set<UUID> = [first.id]
        store.setCurrent(first)
        runtime.selectedAlbumProvider = { selectedAlbum }; runtime.selectionProvider = { selectedIDs }
        c.model.media = film(a, "时轨之门")
        let newFilm = film(b, "星环战记"), output = dir.appendingPathComponent("saved.m3u8")
        let remote = try #require(URL(string: "https://example.org/selected.mp4"))
        runtime.inputHandler = { req in
            #expect(req.purpose == purpose && c.model.media?.sourceURL == a)
            c.model.media = newFilm; store.setCurrent(second)
            selectedAlbum = albumB.id; selectedIDs = [second.id]
            switch purpose {
            case .savePlaylist: return .destination(output, allowOverwrite: false)
            case .appendText: return .text(remote.absoluteString)
            case .deleteAlbum: return .confirmation(true)
            default: return .text("晴空物语")
            }
        }
        try await runtime.performInput(purpose, controller: c)
        #expect(c.model.media == newFilm && store.currentItem?.id == second.id)
        switch purpose {
        case .savePlaylist:
            #expect(try PlaylistCodec.parse(url: output).map(\.source.url) == [a, b])
        case .appendText:
            #expect(store.items.map(\.url) == [a, b, remote])
        case .createAlbum:
            let created = try #require(library.playlists.first { $0.name == "晴空物语" })
            #expect(created.id != albumA.id && created.id != albumB.id && library.playlists.count == 3)
        case .renameAlbum:
            #expect(library.playlists.first { $0.id == albumA.id }?.name == "晴空物语")
        case .deleteAlbum:
            #expect(!library.playlists.contains { $0.id == albumA.id })
        case .renamePlaylistItems:
            #expect(store.items.map(\.title) == ["晴空物语", "星环战记"])
        default: Issue.record("Unexpected purpose")
        }
        #expect(library.playlists.first { $0.id == albumB.id }?.name == "星环战记")
    }

    @Test func shaderPickerStillDispatchesTheChosenStackAfterAdvance() async throws {
        let dir = try folder(); defer { try? FileManager.default.removeItem(at: dir) }
        let defaults = TemporaryDefaults.make(), library = MediaLibrary(databaseURL: dir.appendingPathComponent("db.sqlite"))
        defer { library.close() }
        let host = PlaybackCoordinator(configuration: .init(softwareRendering: true, audioEnabled: false, persistHistory: false),
            playlist: PlaylistStore(fileURL: dir.appendingPathComponent("queue.json")), library: library, commandDefaults: defaults)
        let video = FlayerVideoCommandService(coordinator: host, defaults: defaults, shaderCacheRoot: dir)
        let c = CatalogFixtureController(), runtime = CommandCatalogRuntime(controller: c, catalog: try CommandCatalog())
        runtime.videoService = video
        let a = film(dir.appendingPathComponent("a.mp4"), "时轨之门"), b = film(dir.appendingPathComponent("b.mp4"), "星环战记")
        c.model.media = a
        var replies = 0
        runtime.inputHandler = { req in
            #expect(req.purpose == .shaderStack && c.model.media == a)
            c.model.media = b; replies += 1
            // Clear the current stack and retain the new sharpening setting for future choices.
            return .shaderChain(nil, levels: ["sharpenComplex": .strong])
        }
        do {
            try await runtime.performInput(.shaderStack, controller: c)
            #expect(replies == 1 && c.trace == ["shader"])
            let reopened = FlayerVideoCommandService(coordinator: host, defaults: defaults, shaderCacheRoot: dir)
            #expect(reopened.sharpenLevel(of: "sharpenComplex") == .strong)
            await host.shutdown()
        } catch { await host.shutdown(); throw error }
    }

    private func typedReply(_ purpose: CommandInputPurpose, _ dir: URL) -> CommandInputValue {
        let output = dir.appendingPathComponent("out")
        switch purpose {
        case .aspectRatio, .subtitleDelay, .audioDelay, .seekTime, .introSeconds, .outroSeconds: return .number(1.5)
        case .skipSettings: return .ranges(.init(enabled: true, introSeconds: 1))
        case .editABPresets: return .abPresets([.init(title: "晴空物语", start: 0.1, end: 1.1)])
        case .saveABPreset: return .text("晴空物语")
        case .applyABPreset: return .abPresetID(UUID())
        case .loadSubtitle, .loadSecondarySubtitle, .loadAudio: return .urls([output])
        case .recordVideo: return .recording(.init(destination: output, format: .mp4))
        case .recordAudio: return .recording(.init(destination: output, format: .audioM4A))
        case .recordPackets: return .recording(.init(destination: output, format: .nativePackets))
        case .saveSnapshot, .saveDisplaySnapshot: return .snapshot(.init(destination: output, renderedDisplay: purpose == .saveDisplaySnapshot))
        case .exportFrames: return .frames(.init(destinationFolder: dir, times: [1]))
        case .subtitleTiming: return .subtitleTiming(.init(offset: 1), destination: output, loadResult: false)
        default: return .text("晴空物语") // Refused by the generic dispatcher, regardless of value.
        }
    }

    @Test(arguments: [CommandInputPurpose.aspectRatio, .subtitleDelay, .audioDelay, .seekTime,
                      .skipSettings, .introSeconds, .outroSeconds, .editABPresets, .saveABPreset, .applyABPreset,
                      .loadSubtitle, .loadSecondarySubtitle, .loadAudio, .recordVideo, .recordAudio, .recordPackets,
                      .saveSnapshot, .saveDisplaySnapshot, .exportFrames, .subtitleTiming,
                      .framePresets, .saveSubtitle, .equalizerPresetName, .chooseFolder, .captureDevice,
                      .shutdownTask, .renameFile, .confirmAction])
    func staleFilmReplyThrowsCancellationBeforeDispatch(_ purpose: CommandInputPurpose) async throws {
        let dir = try folder(); defer { try? FileManager.default.removeItem(at: dir) }
        let c = CatalogFixtureController(), runtime = CommandCatalogRuntime(controller: c, catalog: try CommandCatalog())
        let a = film(dir.appendingPathComponent("a.mp4"), "时轨之门"), b = film(dir.appendingPathComponent("b.mp4"), "星环战记")
        c.model.media = a; runtime.secondarySubtitleLoader = { _ in c.trace.append("secondaryExternal") }
        let position = c.model.position, audio = c.model.audioDelay, subtitle = c.model.subtitleDelay
        let loop = c.model.abLoop, tracks = c.model.selectedTracks
        let reply = typedReply(purpose, dir)
        var replies = 0
        runtime.inputHandler = { req in
            #expect(req.purpose == purpose && c.model.media == a)
            c.model.media = b; replies += 1; return reply
        }
        await #expect(throws: CancellationError.self) { try await runtime.performInput(purpose, controller: c) }
        #expect(replies == 1 && c.model.media == b && c.trace.isEmpty && c.requests.isEmpty)
        #expect(c.model.position == position && c.model.audioDelay == audio && c.model.subtitleDelay == subtitle)
        #expect(c.model.abLoop == loop && c.model.selectedTracks == tracks)
        #expect(try FileManager.default.contentsOfDirectory(atPath: dir.path).isEmpty)
    }

    @Test(arguments: [CommandInputPurpose.framePresets, .saveSubtitle, .equalizerPresetName, .chooseFolder,
                      .captureDevice, .shutdownTask, .renameFile, .confirmAction])
    func areaOnlyPurposeIsStillRefusedOnTheSameFilm(_ purpose: CommandInputPurpose) async throws {
        let c = CatalogFixtureController(), runtime = CommandCatalogRuntime(controller: c, catalog: try CommandCatalog())
        runtime.inputHandler = { _ in .text("晴空物语") }
        do {
            try await runtime.performInput(purpose, controller: c)
            Issue.record("Area-only purpose incorrectly accepted")
        } catch let e as FlayerError { #expect(e.category == .unsupportedFormat) }
        #expect(c.trace.isEmpty && c.requests.isEmpty)
    }

    @Test(arguments: [false, true])
    func subtitleTimingAlsoBindsBothTrackIdentitiesOnSameFilm(_ changeTrack: Bool) async throws {
        let c = CatalogFixtureController(), runtime = CommandCatalogRuntime(controller: c, catalog: try CommandCatalog())
        var selection = "first"
        runtime.subtitleSelectionIdentity = { selection }
        runtime.inputHandler = { _ in
            if changeTrack { c.model.selectedTracks[.subtitle] = .init(kind: .subtitle, raw: "2") }
            else { selection = "second" }
            return .subtitleTiming(.init(offset: 1), destination: URL(fileURLWithPath: "/unused.srt"), loadResult: false)
        }
        await #expect(throws: CancellationError.self) { try await runtime.performInput(.subtitleTiming, controller: c) }
        #expect(c.trace.isEmpty)
    }

    @Test func replayingSameURLStillInvalidatesASeekAndExplicitCancellationStillStopsAGlobalOpen() async throws {
        let c = CatalogFixtureController(), runtime = CommandCatalogRuntime(controller: c, catalog: try CommandCatalog())
        c.model.media = film(URL(fileURLWithPath: "/a.mp4"), "时轨之门")
        var generation = "1"; runtime.mediaIdentity = { generation }
        runtime.inputHandler = { _ in generation = "2"; return .number(7) }
        await #expect(throws: CancellationError.self) { try await runtime.performInput(.seekTime, controller: c) }
        // Cancel only this child, just before its chooser returns.
        let child = Task { @MainActor in
            runtime.inputHandler = { _ in withUnsafeCurrentTask { $0?.cancel() }; return .text("https://example.org/a.mp4") }
            try await runtime.performInput(.openURL, controller: c)
        }
        await #expect(throws: CancellationError.self) { try await child.value }
        #expect(c.trace.isEmpty && c.requests.isEmpty && c.model.position == 1)
    }

    @Test func liveMediaChangePreservesBothRangeStoresAndStillOpensTheRequestedTimeline() async throws {
        let dir = try folder(); defer { try? FileManager.default.removeItem(at: dir) }
        let a = dir.appendingPathComponent("时轨之门.wav"), b = dir.appendingPathComponent("星环战记.wav")
        let wav = Data(SurroundFixtures.wav(channels: 1, rate: 8_000, data: [UInt8](repeating: 0, count: 64_000)))
        try wav.write(to: a); try wav.write(to: b)
        let library = MediaLibrary(databaseURL: dir.appendingPathComponent("db.sqlite")); defer { library.close() }
        let c = PlaybackCoordinator(configuration: .init(softwareRendering: true, audioEnabled: false, persistHistory: false,
            playbackRangeStorageURL: dir.appendingPathComponent("ranges.json")),
            playlist: PlaylistStore(fileURL: dir.appendingPathComponent("queue.json")), library: library, commandDefaults: TemporaryDefaults.make())
        do {
            let runtime = try #require(c.commandRuntime), ranges = try #require(runtime.rangeServices)
            defer { runtime.inputHandler = nil }
            func open(_ url: URL) async throws { try await c.open(.init(source: .url(url), autoplay: false, enginePreference: .mpv)) }
            let aSettings = PlaybackRangeSettings(introSeconds: 0.2), bSettings = PlaybackRangeSettings(outroSeconds: 0.3)
            let aPresets = [PlaybackABPreset(title: "时轨之门", start: 0.1, end: 0.4)]
            let bPresets = [PlaybackABPreset(title: "星环战记", start: 0.2, end: 0.6)]
            try await open(a); try ranges.updateSettings(aSettings); try ranges.replaceABPresets(aPresets)
            try await open(b); try ranges.updateSettings(bSettings); try ranges.replaceABPresets(bPresets)
            for p in [CommandInputPurpose.skipSettings, .introSeconds, .outroSeconds, .editABPresets] {
                try await open(a)
                #expect(ranges.settings() == aSettings && ranges.presets() == aPresets)
                let before = c.generation, reply = typedReply(p, dir)
                runtime.inputHandler = { req in
                    #expect(req.purpose == p && req.rangeSettings == aSettings && req.abPresets == aPresets)
                    try await open(b)
                    return reply
                }
                await #expect(throws: CancellationError.self) { try await runtime.performInput(p, controller: c) }
                #expect(c.generation != before && c.originalSource?.url == b)
                #expect(ranges.settings() == bSettings && ranges.presets() == bPresets)
            }
            try await open(a)
            #expect(ranges.settings() == aSettings && ranges.presets() == aPresets)
            let before = c.generation
            runtime.inputHandler = { req in
                #expect(req.purpose == .mergeTimeline)
                try await open(b)
                #expect(c.generation != before && c.originalSource?.url == b)
                return .timeline([.init(source: a, start: 0.25, duration: 1)], title: "晴空物语")
            }
            try await runtime.performInput(.mergeTimeline, controller: c)
            let timeline = try #require(c.timeline.current)
            #expect(timeline.title == "晴空物语" && c.originalSource?.kind == .virtual)
            #expect(timeline.segments == [.init(source: a.resolvingSymlinksInPath().standardizedFileURL, start: 0.25, duration: 1)])
            #expect(try Data(contentsOf: a) == wav && Data(contentsOf: b) == wav)
            await c.shutdown()
        } catch { await c.shutdown(); throw error }
    }
}
