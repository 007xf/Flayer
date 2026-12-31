import AppKit
import Foundation
import OpenGL
import os
import Testing
@testable import Flayer

/// Wraps the shipped initializer: counts the engines, records where they were made and can hold a finished one back.
private final class EngineMaker: Sendable {
    struct Made: Sendable {
        var onMain: Bool
        /// The engine before this one had released its native handle when this one was begun.
        var previousWasClosed: Bool
        var backend: MPVBackend?
    }
    private struct State: Sendable {
        var made: [Made] = []
        var missingLibraryFor: Set<Int> = []
        var refusesFloat = false
        var keepsContext: [Bool] = []
    }
    private let state = OSAllocatedUnfairLock(initialState: State())
    private let gate = NSCondition()
    private let closedGate = OSAllocatedUnfairLock(initialState: false)
    let arrivals = AsyncStream<Int>.makeStream()

    var made: [Made] { state.withLock { $0.made } }
    var backends: [MPVBackend] { made.compactMap(\.backend) }
    var keepsContext: [Bool] { state.withLock { $0.keepsContext } }
    func failWithMissingLibrary(attempts: Set<Int>) { state.withLock { $0.missingLibraryFor = attempts } }
    func refuseFloat() { state.withLock { $0.refusesFloat = true } }
    func hold() { closedGate.withLock { $0 = true } }
    func release() {
        gate.lock(); closedGate.withLock { $0 = false }; gate.broadcast(); gate.unlock()
    }

    @Sendable func make(_ wanted: MPVBackendConfiguration) throws -> MPVBackend {
        let onMain = Thread.isMainThread
        let (index, previous, missing, refuses) = state.withLock {
            ($0.made.count, $0.made.last?.backend, $0.missingLibraryFor.contains($0.made.count), $0.refusesFloat)
        }
        // The renderer's clock answers -1 once its core is gone.
        let closed = previous.map { $0.renderer.clockNowNanoseconds() == -1 } ?? true
        var configuration = wanted
        configuration.refusesFloatContext = refuses
        if missing { configuration.libraryPath = "/no/such/flayer/libmpv.dylib" }
        let result = Result { try MPVBackend(configuration: configuration) }
        state.withLock { $0.made.append(.init(onMain: onMain, previousWasClosed: closed, backend: try? result.get())) }
        arrivals.continuation.yield(index)
        // An engine made on the main thread fails the assertions; holding it here would only hang the test.
        if !onMain {
            gate.lock(); while closedGate.withLock({ $0 }) { gate.wait() }; gate.unlock()
        }
        return try result.get()
    }

    /// As `make`, with a foreign context current on the thread, then with none.
    @Sendable func makeCheckingContext(_ wanted: MPVBackendConfiguration) throws -> MPVBackend {
        let before = CGLGetCurrentContext()
        defer { CGLSetCurrentContext(before) }
        var format: CGLPixelFormatObj?, count: GLint = 0, foreign: CGLContextObj?
        let attributes = [kCGLPFAAccelerated, kCGLPFAAllowOfflineRenderers, CGLPixelFormatAttribute(0)]
        CGLChoosePixelFormat(attributes, &format, &count)
        if let format { CGLCreateContext(format, nil, &foreign); CGLReleasePixelFormat(format) }
        defer { if let foreign { CGLReleaseContext(foreign) } }
        let expected = state.withLock { $0.made.count } == 0 ? foreign : nil
        CGLSetCurrentContext(expected)
        let backend = try make(wanted)
        let kept = CGLGetCurrentContext() == expected && foreign != nil
        state.withLock { $0.keepsContext.append(kept) }
        return backend
    }
}

@Suite("Engine made ahead of the first film", .serialized, .timeLimit(.minutes(2)))
@MainActor struct PlaybackCoordinatorPreparationTests {
    enum FixedSetting: CaseIterable { case audioOn, audioOff, floatFramebuffer, quality, logFile, softwareRendering }

    private func withCoordinator(_ configure: (inout PlaybackCoordinatorConfiguration) -> Void = { _ in },
                                 _ run: (PlaybackCoordinator, EngineMaker, URL) async throws -> Void) async throws {
        let folder = try ArtworkTestSupport.scratchFolder("engine-preparation")
        defer { try? FileManager.default.removeItem(at: folder) }
        var configuration = PlaybackCoordinatorConfiguration(defaultEngine: .mpv, softwareRendering: false, audioEnabled: false,
                                                             hardwareDecoding: false, persistHistory: false)
        configure(&configuration)
        let c = PlaybackCoordinator(configuration: configuration,
                                    playlist: PlaylistStore(fileURL: folder.appendingPathComponent("playlist.json"), persistHistory: false),
                                    library: MediaLibrary(databaseURL: folder.appendingPathComponent("library.sqlite")))
        let maker = EngineMaker()
        c.enginePreparation.makeBackend = maker.make
        do { try await run(c, maker, folder) } catch {
            maker.release(); await c.shutdown(); c.library.close(); throw error
        }
        maker.release(); await c.shutdown(); c.library.close()
    }

    /// Video without sound, so that no audio device opens when a test leaves audio enabled.
    private func film(_ name: String, in folder: URL) async throws -> URL {
        try await ArtworkTestSupport.makeVideo(at: folder.appendingPathComponent(name + ".mp4"), seconds: 2, size: "160x120", codec: "libx264")
    }

    private func request(_ url: URL, _ engine: FlayerEngineKind = .mpv) -> FlayerOpenRequest {
        .init(source: .url(url), autoplay: false, enginePreference: engine)
    }

    private func reach(_ step: MPVEnginePreparation.Step, _ c: PlaybackCoordinator) async {
        if c.enginePreparation.step == step { return }
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            c.enginePreparation.didChangeStep = { now in
                guard now == step else { return }
                c.enginePreparation.didChangeStep = nil
                continuation.resume()
            }
        }
    }

    private func prepare(_ c: PlaybackCoordinator) async throws {
        c.prepareEngine()
        try #require(c.enginePreparation.step == .building, "prepareEngine() starts an engine")
        await reach(.ready, c)
    }

    /// Starts an open and returns once it waits for the engine.
    private func openWaiting(_ c: PlaybackCoordinator, _ url: URL) async -> Task<Void, Error> {
        var opening: Task<Void, Error>?
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            c.enginePreparation.didChangeWaiters = { _ in
                c.enginePreparation.didChangeWaiters = nil
                continuation.resume()
            }
            opening = Task { try await c.open(request(url)) }
        }
        return opening!
    }

    private func views(_ c: PlaybackCoordinator) -> [MPVVideoView] { c.videoView.subviews.compactMap { $0 as? MPVVideoView } }

    // A01
    @Test func preparedEngineIsSilentUntilItsFirstLoad() async throws {
        try await withCoordinator({ $0.audioEnabled = true }) { c, maker, folder in
            try await prepare(c)
            let core = try #require(maker.backends.first), renderer = core.renderer
            let updates = OSAllocatedUnfairLock(initialState: 0)
            renderer.setUpdateHandler { updates.withLock { $0 += 1 } }
            // Each read is answered by mpv's own thread, so its loop has run this often without wanting a picture.
            for _ in 0..<50 { _ = try await core.propertyString("idle-active") }
            await withCheckedContinuation { done in renderer.displayQueue.async { done.resume() } }
            #expect(updates.withLock { $0 } == 0, "an idle engine asks for no picture")
            let timing = renderer.displayTiming()
            #expect(!timing.needsDisplay && timing.wait == 0)
            #expect(renderer.metrics().renderedFrames == 0 && renderer.metrics().intentionallySkippedFrames == 0)
            #expect(await !core.pumpStarted, "nobody listens to an engine without a film")
            #expect(try await core.propertyString("idle-active") == "yes")
            #expect(try await core.propertyString("current-ao") == nil, "no audio output is open")
            #expect(try await core.propertyString("audio-out-params") == nil)
            #expect(c.mpv == nil && views(c).isEmpty)
            #expect(c.model.phase == .idle && c.model.media == nil && c.originalSource == nil)
            renderer.setUpdateHandler(nil)
            try await c.open(request(try await film("时轨之门", in: folder)))
            #expect(c.mpv === core && maker.made.count == 1)
            #expect(await core.pumpStarted)
        }
        try await withCoordinator({ $0.softwareRendering = true }) { c, maker, _ in
            c.prepareEngine()
            #expect(c.enginePreparation.step == .empty && maker.made.isEmpty, "software rendering is not prepared")
        }
    }

    // A02
    @Test func openDuringPreparationAdoptsTheSameCore() async throws {
        try await withCoordinator { c, maker, folder in
            let movie = try await film("时轨之门", in: folder)
            maker.hold(); c.prepareEngine()
            try #require(c.enginePreparation.step == .building)
            let opening = await openWaiting(c, movie)
            #expect(c.mpv == nil && c.hasOpenInFlight)
            maker.release()
            try await opening.value
            let core = try #require(maker.backends.first)
            #expect(maker.made.count == 1 && c.mpv === core)
            #expect(views(c).count == 1 && views(c).first?.videoLayer.renderer === core.renderer)
            #expect(c.model.engine == .mpv && c.model.phase == .paused && c.model.media?.width == 160)
            c.prepareEngine()
            #expect(c.enginePreparation.step == .empty && maker.made.count == 1, "the playing engine is the only one")
        }
    }

    // A03
    @Test func twoOpensShareConstructionAndOnlyTheNewestLoads() async throws {
        try await withCoordinator { c, maker, folder in
            let first = try await film("时轨之门", in: folder), second = try await film("星环战记", in: folder)
            maker.hold(); c.prepareEngine()
            try #require(c.enginePreparation.step == .building)
            var arrivals = maker.arrivals.stream.makeAsyncIterator()
            _ = await arrivals.next()
            let core = try #require(maker.backends.first)
            let loads = OSAllocatedUnfairLock(initialState: [[String]]())
            await core.setCommandObserver { command in if command.first == "loadfile" { loads.withLock { $0.append(command) } } }
            let opening = await openWaiting(c, first)
            let newer = await openWaiting(c, second)
            // The engine is still held back here.
            await #expect(throws: CancellationError.self) { try await opening.value }
            #expect(c.enginePreparation.step == .building)
            maker.release()
            try await newer.value
            #expect(c.originalSource?.url == second && c.mpv === core && maker.made.count == 1 && views(c).count == 1)
            let sent = loads.withLock { $0 }
            #expect(sent.count == 1 && sent.first?.contains(second.path) == true)
        }
    }

    // A04
    @Test(arguments: [false, true]) func cancellingAnOpenDoesNotWaitForDlopen(_ byCoordinator: Bool) async throws {
        try await withCoordinator { c, maker, folder in
            let first = try await film("时轨之门", in: folder), second = try await film("星环战记", in: folder)
            maker.hold(); c.prepareEngine()
            try #require(c.enginePreparation.step == .building)
            let opening = await openWaiting(c, first)
            if byCoordinator { c.cancelOpen() } else { opening.cancel() }
            await #expect(throws: (any Error).self) { try await opening.value }
            #expect(c.enginePreparation.step == .building, "the open ended while the engine was still being made")
            #expect(c.model.phase == .idle && c.mpv == nil)
            maker.release()
            await reach(.ready, c)
            try await c.open(request(second))
            #expect(maker.made.count == 1 && c.mpv === maker.backends.first && c.originalSource?.url == second)
        }
    }

    // A05
    @Test(arguments: [false, true]) func failedPreparationIsRetriedByDemand(_ joined: Bool) async throws {
        try await withCoordinator { c, maker, folder in
            let movie = try await film("时轨之门", in: folder)
            maker.failWithMissingLibrary(attempts: [0])
            if joined { maker.hold() }
            c.prepareEngine()
            try #require(c.enginePreparation.step == .building)
            if joined {
                let opening = await openWaiting(c, movie)
                maker.release()
                try await opening.value
            } else {
                await reach(.empty, c)
                #expect(c.model.phase == .idle && c.mpv == nil, "a failed preparation is silent")
                try await c.open(request(movie))
            }
            #expect(maker.made.count == 2 && c.mpv === maker.backends.first && c.model.phase == .paused)
        }
    }

    @Test func aLibraryThatStaysMissingIsReportedByTheOpenAsToday() async throws {
        try await withCoordinator { c, maker, folder in
            let movie = try await film("时轨之门", in: folder)
            maker.failWithMissingLibrary(attempts: [0, 1])
            c.prepareEngine()
            try #require(c.enginePreparation.step == .building)
            await reach(.empty, c)
            do { try await c.open(request(movie)); Issue.record("the library is missing") }
            catch { #expect((error as? FlayerError)?.category == .engineUnavailable) }
            #expect(maker.made.count == 2, "one attempt per open")
            #expect(c.enginePreparation.step == .empty)
        }
    }

    // A06
    @Test(arguments: FixedSetting.allCases) func creationChangesRetireBeforeReplacement(_ setting: FixedSetting) async throws {
        try await withCoordinator({ $0.audioEnabled = setting == .audioOff }) { c, maker, folder in
            let movie = try await film("时轨之门", in: folder)
            let log = folder.appendingPathComponent("engine.log").path
            try await prepare(c)
            switch setting {
            case .audioOn: c.configuration.audioEnabled = true
            case .audioOff: c.configuration.audioEnabled = false
            case .floatFramebuffer: c.configuration.mpvEDROutput = true
            case .quality: c.configuration.videoQuality = .fast
            case .logFile: c.configuration.mpvLogFile = log
            case .softwareRendering: c.configuration.softwareRendering = true
            }
            try await c.open(request(movie))
            let core = try #require(c.mpv)
            #expect(maker.made.count == 2 && core === maker.backends.last)
            #expect(maker.made.last?.previousWasClosed == true, "the unused engine is gone before the next one is begun")
            switch setting {
            case .audioOn: #expect(try await core.propertyString("options/ao") != "null")
            case .audioOff: #expect(try await core.propertyString("options/ao") == "null")
            case .floatFramebuffer: #expect(await core.configuration.floatFramebuffer)
            case .quality: #expect(try await core.propertyString("scale") == "bilinear")
            case .logFile: #expect(try await core.propertyString("options/log-file") == log)
            case .softwareRendering: #expect(core.renderer.mode == .software)
            }
            #expect(views(c).count == (setting == .softwareRendering ? 0 : 1))
        }
    }

    @Test func aRefusedFloatFramebufferDoesNotMakeTheEngineAgain() async throws {
        try await withCoordinator({ $0.mpvEDROutput = true }) { c, maker, folder in
            maker.refuseFloat()
            try await prepare(c)
            try await c.open(request(try await film("时轨之门", in: folder)))
            let core = try #require(c.mpv)
            #expect(maker.made.count == 1 && !core.renderer.isFloatFramebuffer)
        }
    }

    // A07
    @Test func firstOpenUsesLatestMutableSettings() async throws {
        try await withCoordinator { c, maker, folder in
            let movie = try await film("时轨之门", in: folder)
            try await prepare(c)
            c.setVolume(0.5); c.setMuted(true)
            c.configuration.hardwareDecoding = true
            c.configuration.extraMPVVideoFilter = "hflip"
            var changes = 0
            c.enginePreparation.didChangeStep = { step in
                // Moved once more while the first values are on their way.
                guard step == .reconciling, changes == 0 else { return }
                changes += 1; c.setVolume(0.25); c.setMuted(false)
            }
            try await c.open(request(movie))
            c.enginePreparation.didChangeStep = nil
            let core = try #require(c.mpv)
            #expect(changes == 1 && maker.made.count == 1)
            #expect(try await core.propertyDouble("volume") == 25)
            #expect(try await core.propertyFlag("mute") == false)
            #expect(try await core.propertyString("hwdec") == "videotoolbox-copy", "a filter needs frames in memory")
            #expect(c.model.volume == 0.25 && !c.model.isMuted)
        }
    }

    /// Preferences apply advanced modes on the first loaded item. Retiring that engine preserves the
    /// mode for the first open of a new engine; opening once more also exercises an already active core.
    @Test(arguments: [AdvancedDeinterlaceMode.automatic, .on])
    func deinterlaceKeepsDirectHardwareFramesUnlessAFilterNeedsThem(_ mode: AdvancedDeinterlaceMode) async throws {
        try await withCoordinator({ $0.hardwareDecoding = true }) { c, maker, folder in
            let first = try await film("时轨之门", in: folder)
            let second = try await film("星环战记", in: folder)
            try await prepare(c)
            try await c.open(request(first))
            let original = try #require(c.mpv)
            try await c.advancedMedia.applyDeinterlace(mode)
            #expect(try await original.propertyString("deinterlace") == mode.rawValue)
            #expect(try await original.propertyString("hwdec") == "videotoolbox", "first film, no CPU filter")

            // An intentionally different valid native option distinguishes no write from rewriting the policy value.
            try await original.setProperty("hwdec", string: "no")
            try await c.advancedMedia.applyDeinterlace(mode == .on ? .automatic : .on)
            let afterModeEdit = try await original.propertyString("hwdec")
            #expect(afterModeEdit == "no", "a mode edit must not touch the decoder")
            // The per-file command service may replay an empty slot after open; even that must leave the decoder alone.
            try await CommandMPVServices(coordinator: c).setVideoFilter("memory-empty-replay", nil)
            let afterEmptyReplay = try await original.propertyString("hwdec")
            #expect(afterEmptyReplay == "no")
            try await c.advancedMedia.applyDeinterlace(mode)
            await c.shutdown()
            let still = folder.appendingPathComponent("晴空物语.png")
            try ArtworkTestSupport.png(width: 32, height: 32).write(to: still)
            try await c.open(request(still))
            try await prepare(c)
            try await c.open(request(first))
            let core = try #require(c.mpv)
            #expect(core !== original && maker.backends.last === core)
            #expect(try await core.propertyString("deinterlace") == mode.rawValue)
            #expect(try await core.propertyString("hwdec") == "videotoolbox", "first open on the newly prepared core")
            try await c.open(request(second))
            #expect(c.mpv === core)
            #expect(try await core.propertyString("deinterlace") == mode.rawValue)
            #expect(try await core.propertyString("hwdec") == "videotoolbox", "second open on the same core")

            let command = CommandMPVServices(coordinator: c)
            try await command.setVideoFilter("memory-test", "hflip")
            #expect(try await core.propertyString("hwdec") == "videotoolbox-copy")
            try await command.setVideoFilter("memory-test", nil)
            #expect(try await core.propertyString("hwdec") == "videotoolbox", "last auxiliary filter removed")

            var settings = c.currentVideoAdjustments
            settings.flipHorizontal = true
            c.setVideoAdjustments(settings)
            while c.hasPendingLegacyAdjustments { await Task.yield() }
            #expect(try await core.propertyString("hwdec") == "videotoolbox-copy")
            settings.flipHorizontal = false
            c.setVideoAdjustments(settings)
            while c.hasPendingLegacyAdjustments { await Task.yield() }
            #expect(try await core.propertyString("hwdec") == "videotoolbox", "last legacy filter removed")
            #expect(try await core.propertyString("deinterlace") == mode.rawValue)

            try await core.setProperty("hwdec", string: "no")
            settings.deinterlace = true
            c.setVideoAdjustments(settings)
            while c.hasPendingLegacyAdjustments { await Task.yield() }
            #expect(try await core.propertyString("deinterlace") == "yes")
            #expect(try await core.propertyString("hwdec") == "no", "legacy deinterlace-only edit leaves the native option alone")
        }
    }

    @Test func auxiliaryFailuresAndOverlappingEditsKeepFilterAndDecoderTogether() async throws {
        try await withCoordinator({ $0.hardwareDecoding = true }) { c, _, folder in
            try await c.open(request(try await film("雾港的回声", in: folder)))
            let core = try #require(c.mpv)
            let service = CommandMPVServices(coordinator: c), slot = "memory-overlap"
            // MPVBackend.validate rejects NUL before the vf write: a deterministic real native failure after planning copy-back.
            do {
                try await service.setVideoFilter(slot, "hflip\0")
                Issue.record("invalid vf was accepted")
            } catch { }
            let rejected = try await core.propertySnapshot(["vf", "hwdec"])
            #expect(rejected.values["vf"]?.items.isEmpty == true && service.videoFilter(slot) == nil)
            #expect(rejected.strings["hwdec"] == "videotoolbox", "a rejected filter must not strand the decoder in copy-back")
            try await service.setVideoFilter(slot, nil)
            let recovered = try await core.propertyString("hwdec")
            #expect(recovered == "videotoolbox")

            // Observe actual native pairs while two shipped writers compete. Whichever slot wins, readers see a matching pair.
            let reader = Task {
                var pairsMatch = true
                for _ in 0..<96 {
                    let snapshot = try await core.propertySnapshot(["vf", "hwdec"])
                    let expected = snapshot.values["vf"]?.items.isEmpty == false ? "videotoolbox-copy" : "videotoolbox"
                    if snapshot.strings["hwdec"] != expected { pairsMatch = false }
                    await Task.yield()
                }
                return pairsMatch
            }
            for _ in 0..<12 {
                async let add: Void = service.setVideoFilter(slot, "hflip")
                async let clear: Void = service.setVideoFilter(slot, nil)
                _ = try await (add, clear)
                let snapshot = try await core.propertySnapshot(["vf", "hwdec"])
                let selected = service.videoFilter(slot) != nil
                #expect((snapshot.values["vf"]?.items.isEmpty == false) == selected)
                #expect(snapshot.strings["hwdec"] == (selected ? "videotoolbox-copy" : "videotoolbox"))
                try await service.setVideoFilter(slot, nil)
            }
            #expect(try await reader.value)
        }
    }

    @Test(arguments: [false, true])
    func softwareSurfaceOrDisabledHardwareStaysOffWithDeinterlacingAndFilters(_ software: Bool) async throws {
        try await withCoordinator({
            $0.softwareRendering = software
            $0.hardwareDecoding = software    // software surface with hw enabled, OpenGL with hw disabled
        }) { c, _, folder in
            try await c.open(request(try await film("晴空物语", in: folder)))
            let core = try #require(c.mpv)
            try await c.advancedMedia.applyDeinterlace(.on)
            #expect(try await core.propertyString("hwdec") == "no")
            let command = CommandMPVServices(coordinator: c)
            try await command.setVideoFilter("memory-test", "hflip")
            #expect(try await core.propertyString("hwdec") == "no")
            try await command.setVideoFilter("memory-test", nil)
            #expect(try await core.propertyString("hwdec") == "no")
        }
    }

    @Test func settingsThatKeepMovingMakeTheEngineAgain() async throws {
        try await withCoordinator { c, maker, folder in
            let movie = try await film("时轨之门", in: folder)
            try await prepare(c)
            c.setVolume(0.9)
            var moves = 0
            c.enginePreparation.didChangeStep = { step in
                guard step == .reconciling, maker.made.count == 1 else { return }
                moves += 1; c.setVolume(0.9 - Double(moves) / 10)
            }
            try await c.open(request(movie))
            c.enginePreparation.didChangeStep = nil
            let core = try #require(c.mpv)
            #expect(moves == 2 && maker.made.count == 2 && maker.made.last?.previousWasClosed == true)
            #expect(try await core.propertyDouble("volume") == c.model.volume * 100)
            #expect(abs(c.model.volume - 0.7) < 0.001)
        }
    }

    // A08
    @Test func closeDisposesLatePreparationBeforeTheNextOne() async throws {
        try await withCoordinator { c, maker, folder in
            let movie = try await film("时轨之门", in: folder)
            maker.hold(); c.prepareEngine()
            try #require(c.enginePreparation.step == .building)
            c.close()
            #expect(c.enginePreparation.step == .retiring)
            c.prepareEngine(); c.prepareEngine()
            maker.release()
            await reach(.ready, c)
            #expect(maker.made.count == 2 && maker.made.last?.previousWasClosed == true)
            #expect(c.mpv == nil && views(c).isEmpty)
            c.close()
            try await c.open(request(movie))
            #expect(maker.made.count == 3 && maker.made.last?.previousWasClosed == true && c.mpv === maker.backends.last)
        }
    }

    @Test func shutdownDisposesLatePreparationAndRefusesAnOpenUntilItIsDone() async throws {
        try await withCoordinator { c, maker, folder in
            let movie = try await film("时轨之门", in: folder)
            maker.hold(); c.prepareEngine()
            try #require(c.enginePreparation.step == .building)
            var arrivals = maker.arrivals.stream.makeAsyncIterator()
            _ = await arrivals.next()
            let closing = Task { await c.shutdown() }
            await reach(.retiring, c)
            let generation = c.generation, previous = c.onItemGenerationChanged
            // If a broken guard accepts the open, its state change is already a failure. Unpark its factory
            // then so the negative case cannot wait on a release hidden behind the assertion.
            c.onItemGenerationChanged = { same in previous?(same); maker.release() }
            await #expect(throws: CancellationError.self) { try await c.open(request(movie)) }
            c.onItemGenerationChanged = previous
            #expect(c.generation == generation && c.model.phase == .idle && c.lastOpenRequest == nil, "an open is refused while the engines are closing")
            maker.release()
            await closing.value
            #expect(maker.backends.first?.renderer.clockNowNanoseconds() == -1, "shutdown waits for the late engine to close")
            c.prepareEngine()
            #expect(c.enginePreparation.step == .empty && c.mpv == nil && maker.made.count == 1)
            try await c.open(request(movie))
            #expect(maker.made.count == 2 && maker.made.last?.previousWasClosed == true && c.mpv === maker.backends.last)
        }
    }

    @Test func openIsRefusedUntilTheLastOverlappingShutdownReturns() async throws {
        try await withCoordinator { c, maker, folder in
            let movie = try await film("时轨之门", in: folder)
            maker.hold(); c.prepareEngine()
            var arrivals = maker.arrivals.stream.makeAsyncIterator()
            _ = await arrivals.next()

            // Only the full thumbnail clear cancels this request: close's older-generation cutoff cannot.
            // When it finishes, the first shutdown has passed its cache-control wait but cannot retire the held engine.
            let started = AsyncStream<Void>.makeStream(), holdThumbnail = AsyncStream<Void>.makeStream()
            defer { holdThumbnail.continuation.finish() }
            c.thumbnails = PlaybackThumbnailService { _, _, _ in
                started.continuation.finish()
                for await _ in holdThumbnail.stream {}
                return nil
            }
            let thumbnail = Task { await c.thumbnails.thumbnail(url: movie, seconds: 0, maxPixelWidth: 32, generation: .max) }
            for await _ in started.stream {}
            let first = Task { await c.shutdown() }
            _ = await thumbnail.value
            try #require(c.enginePreparation.step == .retiring)

            let secondEntered = AsyncStream<Void>.makeStream(), releaseSecond = AsyncStream<Void>.makeStream()
            defer { releaseSecond.continuation.finish() }
            c.remoteCacheControlTask = Task { for await _ in releaseSecond.stream {} }
            let previous = c.onItemGenerationChanged
            c.onItemGenerationChanged = { same in previous?(same); secondEntered.continuation.finish() }
            let second = Task { await c.shutdown() }
            for await _ in secondEntered.stream {}
            c.onItemGenerationChanged = previous
            maker.release()
            await first.value

            let generation = c.generation
            c.onItemGenerationChanged = { same in previous?(same); releaseSecond.continuation.finish() }
            await #expect(throws: CancellationError.self) { try await c.open(request(movie)) }
            c.onItemGenerationChanged = previous
            await #expect(throws: CancellationError.self) { try await c.open(.init(source: .url(movie), appendToPlaylist: true)) }
            #expect(c.generation == generation && c.lastOpenRequest == nil && c.playlist.items.isEmpty && c.mpv == nil)
            releaseSecond.continuation.finish()
            await second.value
            c.prepareEngine()
            #expect(c.enginePreparation.step == .empty && maker.made.count == 1)
            try await c.open(request(movie))
            #expect(maker.made.count == 2 && maker.made.last?.previousWasClosed == true && c.mpv === maker.backends.last)
        }
    }

    @Test(arguments: [false, true]) func anEngineWithoutItsOwnerClosesItself(_ finished: Bool) async throws {
        let maker = EngineMaker()
        var owner: MPVEnginePreparation? = MPVEnginePreparation()
        owner?.makeBackend = maker.make
        if !finished { maker.hold() }
        let ready = AsyncStream<Void>.makeStream()
        owner?.didChangeStep = { if $0 == .ready { ready.continuation.finish() } }
        owner?.prepare(.init(audioEnabled: false, renderMode: .openGL, hardwareDecoding: false))
        try #require(owner?.step == .building)
        var arrivals = maker.arrivals.stream.makeAsyncIterator()
        _ = await arrivals.next()
        let core = try #require(maker.backends.first)
        let events = await core.events()
        if finished { for await _ in ready.stream {} }
        owner = nil
        maker.release()
        // The stream ends when the engine closes.
        for await _ in events {}
        #expect(core.renderer.clockNowNanoseconds() == -1)
    }

    // A09
    @Test(arguments: [false, true]) func otherOpensNeitherMakeNorTakeAnEngine(_ prepared: Bool) async throws {
        try await withCoordinator { c, maker, folder in
            let movie = try await film("时轨之门", in: folder)
            let still = folder.appendingPathComponent("晴空物语.png")
            try ArtworkTestSupport.png(width: 64, height: 48).write(to: still)
            if prepared { try await prepare(c) }
            let before = prepared ? 1 : 0
            c.configuration.hardwareDecoding = true; c.configuration.hardwareDecoding = false
            c.setVolume(0.5)
            #expect(maker.made.count == before && c.mpv == nil)
            try await c.open(request(still))
            #expect(maker.made.count == before && c.mpv == nil)
            try await c.open(request(movie, .avfoundation))
            #expect(maker.made.count == before && c.mpv == nil && c.model.engine == .avfoundation)
            #expect(c.enginePreparation.step == (prepared ? .ready : .empty))
            try await c.open(request(movie))
            #expect(maker.made.count == 1 && c.mpv === maker.backends.first)
        }
    }

    // A10
    @Test(arguments: [false, true]) func constructionLeavesMainFreeAndPreservesCurrentContext(_ prepared: Bool) async throws {
        try await withCoordinator { c, maker, folder in
            let movie = try await film("时轨之门", in: folder)
            c.enginePreparation.makeBackend = maker.makeCheckingContext
            if prepared {
                maker.hold(); c.prepareEngine()
                try #require(c.enginePreparation.step == .building)
                await withCheckedContinuation { done in DispatchQueue.main.async { done.resume() } }
                #expect(c.enginePreparation.step == .building, "the main queue ran while the engine was being made")
                maker.release()
            }
            try await c.open(request(movie))
            #expect(maker.made.map(\.onMain) == [false], "libmpv and OpenGL are set up off the main thread")
            #expect(maker.keepsContext == [true])
            try await withCoordinator { other, second, _ in
                other.enginePreparation.makeBackend = maker.makeCheckingContext
                try await other.open(request(movie))
                #expect(second.made.isEmpty && maker.made.map(\.onMain) == [false, false])
                #expect(maker.keepsContext == [true, true])
                #expect(other.mpv != nil && other.mpv !== c.mpv)
            }
        }
    }
}

extension PlaybackCoordinatorPreparationTests {
    @Test func pictureEditPreservesALavfiSlotBesideARealNativeFilter() async throws {
        try await withCoordinator { c, _, dir in
            let log = dir.appendingPathComponent("native.log")
            c.configuration.mpvLogFile = log.path
            try await c.open(request(try MPVBackendIdleReleaseTests.film(in: dir)))
            let core = try #require(c.mpv)
            let quoted = "format=fmt=%7%yuv420p", chain = "lavfi=[hflip]," + quoted
            let native = try await core.installAndReadNWFilter(chain)
            print("nw native mpv=\(native.strings["mpv-version"] ?? "unknown"), format readback=\(native.strings["vf"] ?? "missing")")
            if let text = try? String(contentsOf: log, encoding: .utf8),
               let features = text.components(separatedBy: "\n").first(where: { $0.contains("List of enabled features:") }) {
                print("nw native feature vapoursynth=\(features.split(separator: " ").contains("vapoursynth"))")
            }
            if let raw = try? String(contentsOf: log, encoding: .utf8) {
                for row in raw.components(separatedBy: "\n").filter({ $0.contains("[vf]") || $0.contains("Setting option 'vf'") }).suffix(8) { print("nw native filter log: \(row)") }
            }
            let items = try #require(native.values["vf"]?.items)
            try #require(items.count == 2 && items[0]["params"]["graph"].text == "hflip"
                         && items[1]["name"].text == "format" && items[1]["params"]["fmt"].text == "yuv420p")
            try #require(native.strings["vf"] != chain, "normalisation must require the typed read-back")
            try await core.setProperty("vf", string: "")
            c.configuration.extraMPVVideoFilter = quoted
            let commands = CommandMPVServices(coordinator: c), slot = "nw-picture"
            do { try await commands.setVideoFilter(slot, "hflip") }
            catch { Issue.record("native format/slot rejected after mpv accepted it: \(error)") }
            #expect(commands.videoFilter(slot) == "hflip")
            var edit = c.currentVideoAdjustments; edit.brightness = 17
            c.setVideoAdjustments(edit)
            while c.hasPendingLegacyAdjustments { await Task.yield() }
            #expect(try await core.propertyDouble("brightness") == 17 && c.currentVideoAdjustments.brightness == 17)
            let after = try await core.propertyJSON("vf").items
            #expect(after == items, "the native format and the labelled slot survive the picture edit")
            let vs = dir.appendingPathComponent("雾港的回声.vpy")
            try "video_in.set_output()\n".write(to: vs, atomically: true, encoding: .utf8)
            let mode: String
            do {
                let probe = try await core.installAndReadNWFilter("vapoursynth=file=%\(vs.path.utf8.count)%\(vs.path)")
                let node = probe.values["vf"]?.items.first
                mode = node?["name"].text == "vapoursynth" ? "accepted and present in vf" : "not present in vf"
            } catch { mode = "not accepted: \(error)" }
            print("nw VapourSynth runtime=\(mode)")
        }
    }
}

extension PlaybackCoordinatorPreparationTests {
    @Test func pictureChangesDuringWebQualityHandoffBelongToTheSameOpen() async throws {
        try await withCoordinator({ $0.hardwareDecoding = true }) { c, _, dir in
            let first = try await ArtworkTestSupport.makeVideo(at: dir.appendingPathComponent("时轨之门.mp4"),
                                                              seconds: 2, size: "640x360", codec: "libx264")
            let second = try await ArtworkTestSupport.makeVideo(at: dir.appendingPathComponent("星环战记.mp4"),
                                                               seconds: 2, size: "1280x720", codec: "libx264")
            let page = URL(string: "https://webquality.invalid/watch/1")!
            let renditions: [(URL, Int)] = [(first, 360), (second, 720)]
            let adapter = QualityFixtureAdapter(host: "webquality.invalid") {
                renditions.map { file, height in
                    LiveStreamCandidate(id: "fixture.\(height).local", variantID: "fixture.\(height)", label: "\(height)p",
                                        url: file, codec: "avc", transport: .http, container: "mp4", lineID: "local",
                                        height: height, framesPerSecond: 24)
                }
            }
            c.liveResolver = NativeLiveResolver(registry: LiveSiteRegistry(adapters: [adapter]), session: c.liveHTTPSession)
            c.setWebVideoQualityDefault(.resolution(height: 360, framesPerSecond: nil))
            try await c.open(request(page))
            let core = try #require(c.mpv), sameOpen = c.generation, before = try await core.propertySnapshot([])
            let (events, entered) = AsyncStream<Void>.makeStream(), (held, release) = AsyncStream<Void>.makeStream()
            c.webQualityWillRestore = {
                entered.yield(())
                var iterator = held.makeAsyncIterator(); _ = await iterator.next()
            }
            defer { release.finish(); c.webQualityWillRestore = nil }
            let switching = Task { defer { entered.finish() }; try await c.selectWebQuality("720p") }
            var iterator = events.makeAsyncIterator()
            try #require(await iterator.next() != nil, "the replacement reached the pre-restoration gate")
            let replacement = try await core.propertySnapshot(["path"])
            try #require(replacement.generation != before.generation && c.generation == sameOpen &&
                         replacement.strings["path"] == second.path)
            let commands = CommandMPVServices(coordinator: c), slot = "nw-switch"
            var edit = c.currentVideoAdjustments; edit.brightness = 17; edit.deinterlace = true
            c.setVideoAdjustments(edit)
            while c.hasPendingLegacyAdjustments { await Task.yield() }
            do { try await commands.setVideoFilter(slot, "hflip") }
            catch { Issue.record("slot rejected on the same open during quality handoff: \(error)") }
            @MainActor func verify() async throws {
                let snapshot = try await core.propertySnapshot(["brightness", "deinterlace", "vf", "hwdec"])
                let selection = c.currentVideoAdjustments, chosen = commands.videoFilter(slot)
                #expect(snapshot.generation == replacement.generation)
                #expect(snapshot.values["brightness"]?.double == 17 && selection.brightness == 17)
                #expect(snapshot.strings["deinterlace"] == "yes" && selection.deinterlace)
                #expect(chosen == "hflip" && snapshot.values["vf"]?.items.first?["params"]["graph"].text == "hflip")
                #expect(snapshot.strings["hwdec"] == "videotoolbox-copy")
            }
            try await verify()
            release.finish(); try await switching.value; c.webQualityWillRestore = nil
            #expect(c.generation == sameOpen && c.webQuality.playingEntryID == "720p")
            try await verify()
            // Capture the old revision but give the next open the main actor before its deferred write can run.
            var stale = edit; stale.brightness = 91
            c.setVideoAdjustments(stale)
            try await c.open(request(first))
            #expect(c.generation != sameOpen && c.currentVideoAdjustments.brightness != 91)
            #expect(try await core.propertyDouble("brightness") != 91)
        }
    }
}

private extension MPVBackend {
    /// This diagnostic control must not yield to an opening replay between its raw native write and read.
    func installAndReadNWFilter(_ text: String) throws -> MPVNativePropertySnapshot {
        try setProperty("vf", string: text)
        return try propertySnapshot(["vf", "mpv-version"])
    }
}

extension PlaybackCoordinatorPreparationTests {
    @Test func cancelOpenDoesNotLendAnOldDeinterlaceIntentToTheNextPictureEdit() async throws {
        try await withCoordinator { c, _, folder in
            let file = try MPVBackendIdleReleaseTests.film(in: folder)
            c.willCommitOpen = {
                c.willCommitOpen = nil
                var old = c.currentVideoAdjustments; old.deinterlace = true
                c.setVideoAdjustments(old)
                c.cancelOpen()  // All three actions occur in one main-actor turn before the old writer can run.
                var next = c.currentVideoAdjustments
                #expect(!next.deinterlace)
                next.brightness = 29
                c.setVideoAdjustments(next)
            }
            await #expect(throws: CancellationError.self) { try await c.open(request(file)) }
            while c.hasPendingLegacyAdjustments { await Task.yield() }
            #expect(c.currentVideoAdjustments.brightness == 29 && !c.currentVideoAdjustments.deinterlace)
            #expect(c.advancedMedia.deinterlace != .on, "cancelled intent must not turn deinterlace on for a new brightness-only edit")
        }
    }
}

extension PlaybackCoordinatorPreparationTests {
    @Test func nativeVideoReadbackDoesNotNormalizeDistinctFilenameBytes() async throws {
        try await withCoordinator { c, _, folder in
            try await c.open(request(try MPVBackendIdleReleaseTests.film(in: folder)))
            let core = try #require(c.mpv)
            let wantedPath = "/tmp/雾,a\u{0315}\u{0300}.vpy", otherPath = "/tmp/雾,a\u{0300}\u{0315}.vpy"
            #expect(wantedPath == otherPath && !wantedPath.utf8.elementsEqual(otherPath.utf8))
            func value(_ path: String) -> String { "vapoursynth=file=%\(path.utf8.count)%\(path)" }
            func snapshot(_ path: String, name: String = "vf") -> MPVNativePropertySnapshot {
                .init(generation: 1, values: [name: .array([.object(["name": .string("vapoursynth"), "enabled": .flag(true),
                             "params": .object(["file": .string(path)])])])], strings: [name: value(path)])
            }
            let wanted = value(wantedPath)
            #expect(await core.verifies(.string("vf", wanted), snapshot: snapshot(wantedPath)))
            #expect(!(await core.verifies(.string("vf", wanted), snapshot: snapshot(otherPath))))
            // Pin the historical af text shortcut independently of the new video-only behaviour.
            #expect(await core.verifies(.string("af", wanted), snapshot: snapshot(otherPath, name: "af")))
        }
    }
}
