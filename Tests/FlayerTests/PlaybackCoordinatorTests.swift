import Foundation
import AppKit
import Testing
@testable import Flayer

@Suite("Flayer unified playback coordinator", .serialized)
struct PlaybackCoordinatorTests {
    @MainActor @Test func engineSwitchKeepsVideoHostAndStopsOtherEngine() async throws {
        let (dir, controller, media) = try await context()
        defer { try? FileManager.default.removeItem(at: dir) }
        do {
            let host = controller.videoView
            try await controller.open(.init(source: .files([media]), autoplay: false, enginePreference: .mpv))
            #expect(controller.model.engine == .mpv)
            #expect(controller.model.phase == .paused)
            #expect(controller.model.media?.width == 160)
            #expect(controller.model.tracks.contains { $0.id.kind == .video })
            #expect(controller.avEngine.player.currentItem == nil)
            controller.setVolume(0.37)
            controller.setRate(1.25)
            try await wait { abs(controller.model.volume - 0.37) < 0.001 && abs(controller.model.rate - 1.25) < 0.001 }
            try await controller.switchEngine(.avfoundation)
            #expect(controller.videoView === host)
            #expect(controller.model.engine == .avfoundation)
            #expect(controller.model.phase == .paused)
            #expect((await controller.mpv?.playbackSnapshot())?.nativeIdle == true)
            controller.play()
            try await wait { controller.avEngine.player.rate > 0 }
            try await controller.switchEngine(.mpv)
            #expect(controller.videoView === host)
            #expect(controller.avEngine.player.currentItem == nil)
            #expect(controller.avEngine.player.rate == 0)
            #expect(controller.model.engine == .mpv)
            await controller.shutdown()
        } catch { await controller.shutdown(); throw error }
    }

    @MainActor @Test func canceledAndSupersededOpensCannotResurrectClosedMedia() async throws {
        let (dir, controller, media) = try await context()
        defer { try? FileManager.default.removeItem(at: dir) }
        let first = Task { try await controller.open(.init(source: .url(media))) }
        await Task.yield()
        let second = Task { try await controller.open(.init(source: .url(media), autoplay: false)) }
        await Task.yield()
        controller.close()
        _ = try? await first.value; _ = try? await second.value
        #expect(controller.model.phase == .idle)
        #expect(controller.model.media == nil)
        #expect(controller.avEngine.player.rate == 0)
        if let core = controller.mpv {
            for _ in 0..<100 {
                if (await core.playbackSnapshot()).nativeIdle { break }
                try await Task.sleep(nanoseconds: 20_000_000)
            }
            #expect((await core.playbackSnapshot()).nativeIdle)
        }
        await controller.shutdown()
    }

    @MainActor @Test func failedSourceDoesNotEnterHistoryAndThumbnailDoesNotSeekPlayer() async throws {
        let (dir, controller, media) = try await context(history: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        do {
            try await controller.open(.init(source: .url(media), autoplay: false))
            let before = controller.model.position
            let thumbnail = await controller.thumbnail(at: 1, maxPixelWidth: 120)
            #expect(thumbnail != nil)
            #expect((thumbnail?.width ?? 999) <= 120)
            #expect(abs(controller.model.position - before) < 0.1)
            let bad = dir.appendingPathComponent("broken.mkv")
            try Data([1,2,3,4,5,6]).write(to: bad)
            let count = controller.library.history.count
            do { try await controller.open(.init(source: .url(bad))); Issue.record("Invalid media opened") }
            catch { #expect(error is FlayerError) }
            #expect(controller.library.history.count == count)
            await controller.shutdown()
        } catch { await controller.shutdown(); throw error }
    }

    /// Gated: real mpv and the system engine. The quit flush writes the resume position on either
    /// engine while history is recorded, and nothing while it is off (AppState no longer writes it).
    @MainActor @Test(.enabled(if: ProcessInfo.processInfo.environment["FLAYER_NATIVE_COMMAND_ACCEPTANCE"] == "1"))
    func theQuitFlushFollowsTheHistorySetting() async throws {
        for history in [true, false] {
            let (dir, c, media) = try await context(history: history, seconds: 12)
            defer { try? FileManager.default.removeItem(at: dir) }
            // Known to the library already, so only the history setting stops the write.
            c.library.noteOpened(source: MediaSource(url: media))
            do {
                for (engine, position) in [(FlayerEngineKind.mpv, 2.0), (.avfoundation, 3.0)] {
                    try await c.open(.init(source: .url(media), autoplay: false, enginePreference: engine))
                    c.seek(.absolute(position)); try await wait { abs(c.model.position - position) < 0.2 }
                    c.flushResumePosition()
                    let saved = c.library.resumePosition(for: media)
                    if history { #expect(saved.map { abs($0 - position) < 0.2 } == true, "\(engine): \(String(describing: saved))") }
                    else { #expect(saved == nil, "\(engine): \(String(describing: saved))") }
                }
                await c.shutdown(); c.library.close()
            } catch { await c.shutdown(); c.library.close(); throw error }
        }
    }

    /// A media-server stream has no media extension, so without its virtual registration the
    /// open would go to the webpage resolver. It must play directly with its header attached.
    @MainActor @Test func virtualMediaServerSourceSkipsTheWebpageResolverAndKeepsItsHeader() async throws {
        let (dir, controller, media) = try await context(history: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let body = try Data(contentsOf: media)
        let server = try LoopbackHTTPServer { request in
            request.header("x-emby-token") == "FAKE-TOKEN-coordinator" ? .init(headers: ["Content-Type": "video/mp4"], body: body) : .unauthorized
        }
        let base = try await server.start()
        let url = base.appendingPathComponent("Videos/item01/stream")
        #expect(NativeLiveResolver.shouldResolveWebpage(url))
        var source = MediaSource(url: url, kind: .url, title: "Server Movie")
        source.headers = ["X-Emby-Token": "FAKE-TOKEN-coordinator"]
        controller.registerVirtualSource(source)
        var phases: [FlayerPhase] = []
        let watcher = Task { @MainActor in
            while !Task.isCancelled {
                phases.append(controller.model.phase)
                await FlayerObservation.nextChange { _ = controller.model.phase }
            }
        }
        do {
            try await controller.open(.init(source: .url(url), autoplay: false, enginePreference: .mpv))
            watcher.cancel()
            #expect(controller.model.media?.title == "Server Movie" && controller.model.media?.sourceURL == url)
            #expect(controller.model.duration ?? 0 > 2)
            #expect(!phases.contains(.opening(.detectingPlatform)) && !phases.contains(.opening(.resolvingRoom)))
            #expect(!server.requests.isEmpty && server.requests.allSatisfy { $0.header("x-emby-token") == "FAKE-TOKEN-coordinator" })
            #expect(controller.library.history.isEmpty && !controller.playlist.items.contains { $0.url == url })
            controller.unregisterVirtualSource(url)
            await controller.shutdown(); server.stop()
        } catch { watcher.cancel(); await controller.shutdown(); server.stop(); throw error }
    }

    @Test func URLSchemeOnlyRoutesOneSupportedTarget() throws {
        let url = URL(string: "flayer://open?url=https%3A%2F%2Flive.bilibili.com%2F6")!
        let request = try FlayerURLRouter.request(for: url)
        if case .url(let value) = request.source { #expect(value.host == "live.bilibili.com") }
        else { Issue.record("URL route lost target") }
        for text in ["flayer://open?url=javascript%3Aalert(1)", "flayer://open?url=https://a.example&url=https://b.example", "flayer://execute?url=https://a.example"] {
            #expect(throws: FlayerError.self) { try FlayerURLRouter.request(for: URL(string: text)!) }
        }
    }
    @MainActor @Test func playlistAdvancesAtEOFAndRepeatOneDoesNotDuplicateItems() async throws {
        let (dir, controller, media) = try await context()
        defer { try? FileManager.default.removeItem(at: dir) }
        let second = dir.appendingPathComponent("02 second.mp4")
        try FileManager.default.copyItem(at: media, to: second)
        do {
            try await controller.open(.init(source: .files([media, second]), startTime: 2.8, enginePreference: .mpv))
            let firstGeneration = controller.generation
            try await wait { controller.generation > firstGeneration && controller.originalSource?.url == second && controller.model.phase == .playing }
            #expect(controller.playlist.items.count == 2)
            #expect(controller.playlist.currentIndex == 1)
            controller.playlist.repeatMode = .one
            let secondGeneration = controller.generation
            controller.seek(.absolute(2.8))
            try await wait { controller.generation > secondGeneration && controller.model.phase == .playing }
            #expect(controller.originalSource?.url == second)
            #expect(controller.playlist.items.count == 2)
            await controller.shutdown()
        } catch { await controller.shutdown(); throw error }
    }
    /// While an open probes the next file to choose its engine, the system engine that played the
    /// previous file has been unloaded and describes nothing: the model stays in the opening phase
    /// with no media rather than showing the next file as an idle system-engine file.
    @MainActor @Test func theUnloadedSystemEngineDoesNotDescribeTheFileBeingOpened() async throws {
        let (dir, controller, media) = try await context()
        defer { try? FileManager.default.removeItem(at: dir) }
        let second = dir.appendingPathComponent("02 second.mp4")
        try FileManager.default.copyItem(at: media, to: second)
        do {
            try await controller.open(.init(source: .files([media]), autoplay: false, enginePreference: .avfoundation))
            #expect(controller.model.engine == .avfoundation)
            var whileProbing: (phase: FlayerPhase, media: FlayerMediaInfo?)?
            controller.didProbeRouting = { [weak controller] in
                guard let controller else { return }
                controller.didProbeRouting = nil
                // The engine's change notifications reach the coordinator through the main run loop:
                // a block queued now runs after every one queued while the open unloaded it.
                await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in RunLoop.main.perform { done.resume() } }
                whileProbing = (controller.model.phase, controller.model.media)
            }
            try await controller.open(.init(source: .files([second]), autoplay: false))
            let probing = try #require(whileProbing, "An automatic engine choice probes a local MP4")
            #expect(probing.phase == .opening(.probingMedia))
            #expect(probing.media == nil)
            #expect(controller.model.media?.sourceURL == second)
            await controller.shutdown()
        } catch { controller.didProbeRouting = nil; await controller.shutdown(); throw error }
    }
    @Test func filterValidationRejectsInvalidNumbersAndBuildsTwentyBands() throws {
        var video = FlayerVideoAdjustments(); video.zoom = .nan
        #expect(throws: FlayerError.self) { try PlaybackFilterBuilder.validate(video) }
        var audio = FlayerAudioSettings(); audio.equalizerEnabled = true; audio.equalizerGains = Array(repeating: 1, count: 20)
        let filter = try PlaybackFilterBuilder.audioFilters(audio)
        #expect(filter.components(separatedBy: "equalizer=").count == 21)
        audio.equalizerGains[0] = .infinity
        #expect(throws: FlayerError.self) { try PlaybackFilterBuilder.audioFilters(audio) }
        #expect(PlaybackFilterBuilder.mpvColor(0xFF000080).hasPrefix("1.0/0.0/0.0/"))
    }
    @MainActor @Test func externalSchemeAndServicesShareValidatedOpenRequests() async throws {
        var opened: [URL] = [], queues: [[URL]] = [], errors: [FlayerError] = []
        let service = FlayerExternalOpenService { request in
            switch request.source {
            case .url(let url): opened.append(url)
            case .files(let urls): queues.append(urls)
            default: Issue.record("Unexpected source \(request.source)")
            }
        }
        service.onError = { errors.append($0) }
        service.confirmer = { _ in .openOnce }
        await service.open([URL(string: "flayer://open?url=https%3A%2F%2Flive.bilibili.com%2F6")!, URL(fileURLWithPath: "/tmp/example.mkv")])
        #expect(opened.map(\.absoluteString) == ["https://live.bilibili.com/6"])
        #expect(queues == [[URL(fileURLWithPath: "/tmp/example.mkv")]])
        await service.open([URL(string: "javascript:alert(1)")!, URL(string: "https://secret@example.com/")!])
        #expect(opened.count == 1 && queues.count == 1)
        #expect(errors.count == 2)
        // Several files at once (Dock drop, Finder, a second instance) become one queue in order, not three replacing opens.
        let files = ["/tmp/a.mkv", "/tmp/b.mkv", "/tmp/c.mkv"].map { URL(fileURLWithPath: $0) }
        await service.open(files)
        #expect(queues.last == files)
        #expect(queues.count == 2)
        // A lone playlist goes through the playlist parser; a lone cue sheet stays media (mpv reads it);
        // playlists among other files add their entries to the one queue.
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("Flayer-external-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let a = folder.appendingPathComponent("a.mkv"), b = folder.appendingPathComponent("b.mkv"), c = folder.appendingPathComponent("c.mkv")
        let playlist = folder.appendingPathComponent("Show.m3u"), cue = folder.appendingPathComponent("Album.cue")
        try "\(b.path)\n\(c.path)\n".write(to: playlist, atomically: true, encoding: .utf8)
        if case .playlist(let url) = FlayerExternalOpenService.request(forLocal: [playlist]).source { #expect(url == playlist) }
        else { Issue.record("A lone playlist opens through the playlist parser") }
        if case .url(let url) = FlayerExternalOpenService.request(forLocal: [cue]).source { #expect(url == cue) }
        else { Issue.record("A lone cue sheet stays media") }
        if case .files(let urls) = FlayerExternalOpenService.request(forLocal: [a, playlist]).source {
            #expect(urls == [a, b, c], "A later playlist request would replace the queue the files built")
        } else { Issue.record("Files and a playlist together make one queue") }
        // A cancelled or superseded open ends the batch.
        var handled = 0
        let stopping = FlayerExternalOpenService { _ in handled += 1; throw CancellationError() }
        await stopping.open([URL(string: "https://example.com/a.m3u8")!, URL(string: "https://example.com/b.m3u8")!])
        #expect(handled == 1)
        // Each request finishes before the next starts, so a link does not cancel the files before them.
        var order: [String] = []
        let sequential = FlayerExternalOpenService { request in
            order.append("start \(request.source)")
            await Task { @MainActor in }.value
            order.append("end")
        }
        await sequential.open([URL(fileURLWithPath: "/tmp/a.mkv"), URL(string: "https://live.bilibili.com/6")!])
        #expect(order.count == 4 && order[1] == "end" && order[3] == "end")
    }

    @MainActor private func context(history: Bool = false, seconds: Int = 3) async throws -> (URL, PlaybackCoordinator, URL) {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("flayer-coordinator-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let media = dir.appendingPathComponent("01 clip.mp4")
        let generated = try await BackendProcess.run(executable: URL(fileURLWithPath: "/opt/homebrew/bin/ffmpeg"),
            arguments: ["-hide_banner","-loglevel","error","-f","lavfi","-i","testsrc2=duration=\(seconds):size=160x120:rate=15","-c:v","libx264",media.path])
        #expect(generated.status == 0)
        let c = PlaybackCoordinator(configuration: .init(softwareRendering: true, audioEnabled: false, persistHistory: history),
            playlist: PlaylistStore(fileURL: dir.appendingPathComponent("playlist.json")),
            library: MediaLibrary(databaseURL: dir.appendingPathComponent("library.sqlite")))
        return (dir,c,media)
    }
    @MainActor private func wait(_ predicate: () -> Bool) async throws {
        for _ in 0..<150 { if predicate() { return }; try await Task.sleep(nanoseconds: 20_000_000) }
        throw MPVBackendError.timedOut
    }
}
