import AppKit
import AVFoundation
import Foundation
import Observation
import os
import Testing
@testable import Flayer

/// Wakes on an observed change. The guard only ends a failed test: what is true only when it rings was not observed, so it fails too.
@MainActor func pictureReaches(line: Int = #line, _ predicate: @escaping @MainActor () -> Bool) async -> Bool {
    let (stream, signal) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
    let guardTime = DispatchWorkItem { signal.finish() }
    DispatchQueue.main.asyncAfter(deadline: .now() + 20, execute: guardTime)
    defer { guardTime.cancel(); signal.finish() }
    var it = stream.makeAsyncIterator()
    while true {
        if withObservationTracking(predicate, onChange: { signal.yield() }) { return true }
        if await it.next() == nil {
            print("pictureReaches, called in line \(line): the guard rang; the condition is \(predicate()) now")
            return false
        }
    }
}

@MainActor private func drainPictureDeliveries(_ core: MPVBackend) async {
    _ = await core.playbackSnapshot()
    await WindowlessLayer.drain(core.renderer)
    await withCheckedContinuation { continuation in DispatchQueue.main.async { continuation.resume() } }
    await Task { @MainActor in }.value
}

@MainActor @Observable final class PictureMarkLog {
    private(set) var marks = 0
    private weak var coordinator: PlaybackCoordinator?
    init(_ c: PlaybackCoordinator) { coordinator = c; watch() }
    private func watch() {
        guard let c = coordinator else { return }
        withObservationTracking { _ = c.firstFrame.generation } onChange: { [weak self] in
            Task { @MainActor in
                guard let self else { return }
                if self.coordinator?.firstFramePresented == true { self.marks += 1 }
                self.watch()
            }
        }
    }
}

@MainActor @Observable final class PictureDisplay {
    let clock = LayerTimeline()
    private let paints = OSAllocatedUnfairLock(initialState: false)
    private(set) var deadlines: [ManualLayerAlarm] = []
    private(set) var swaps: [PlaybackCoordinator.PictureDelivery] = []

    func bind(_ c: PlaybackCoordinator, holdingSwaps: Bool = false) {
        let gate = paints
        var e = clock.environment { layer, w, h in
            if gate.withLock({ $0 }) { _ = WindowlessLayer.submit(layer, w, h) }
        }
        let register = e.alarm
        e.alarm = { [weak self] queue, delay, fire in
            let token = register(queue, delay, fire)
            if delay == 3_000_000_000, let manual = token as? ManualLayerAlarm {
                Task { @MainActor in self?.deadlines.append(manual) }
            }
            return token
        }
        c.firstFrameDisplayEnvironment = e
        c.deliverFirstFrameSwap = { [weak self] delivery in
            Task { @MainActor in
                if holdingSwaps { self?.swaps.append(delivery) } else { await delivery() }
            }
        }
    }
    func allow(_ drawing: Bool) { paints.withLock { $0 = drawing } }
    func force(_ c: PlaybackCoordinator, painting: Bool) async throws {
        allow(painting)
        let layers = c.videoView.subviews.compactMap { ($0 as? MPVVideoView)?.videoLayer }
        let layer = try #require(layers.first)
        layer.bounds = CGRect(x: 0, y: 0, width: 96, height: 64)
        layer.requestDisplay(force: true)
        await WindowlessLayer.drain(layer.renderer)
    }
    func takeSwap(sourceLocation: SourceLocation = #_sourceLocation) async throws -> PlaybackCoordinator.PictureDelivery {
        try #require(await pictureReaches { !self.swaps.isEmpty }, "No layer presentation was delivered", sourceLocation: sourceLocation)
        return swaps.removeFirst()
    }
    func deadline(after count: Int = 0, sourceLocation: SourceLocation = #_sourceLocation) async throws -> ManualLayerAlarm {
        try #require(await pictureReaches { self.deadlines.count > count }, "No new three-second post-picture deadline", sourceLocation: sourceLocation)
        return deadlines[count]
    }
}

@MainActor @Observable private final class PictureClockTrace {
    struct Sample {
        let origin: Double, position: Double
        let marked: Bool
        var advanced: Double { position - origin }
    }
    private(set) var samples: [Sample] = []
    func bind(_ c: PlaybackCoordinator) {
        c.firstFrameClockObserver = { [weak self, weak c] origin, position in
            guard let self, let c else { return }
            self.samples.append(Sample(origin: origin, position: position, marked: c.firstFramePresented))
        }
    }
    func reset() { samples.removeAll() }
}

@MainActor @Observable private final class PictureLayerProbe {
    var ready = false
    private(set) var messages: [@Sendable () -> Void] = []
    var pendingSeek: (@Sendable (Bool) -> Void)?
    func bind(_ c: PlaybackCoordinator) {
        c.firstFrameLayerReady = { [weak self] _ in self?.ready == true }
        c.observeFirstFrameLayer = { [weak self] layer, receive in
            self?.messages.append(receive)
            // The AppKit layer and AVPlayerItem are real. Only display-ready delivery is under test control.
            let token = layer.observe(\.isReadyForDisplay, options: [.new]) { _, _ in }
            receive()
            return token
        }
    }
}

@Suite("First picture on the current load and layer", .serialized, .timeLimit(.minutes(3)))
@MainActor struct PlaybackFirstFrameReadinessTests {
    func withCoordinator(software: Bool = false, _ body: (PlaybackCoordinator, URL) async throws -> Void) async throws {
        _ = NSApplication.shared
        let folder = try ArtworkTestSupport.scratchFolder("first-picture")
        defer { try? FileManager.default.removeItem(at: folder) }
        var settings = PlaybackCoordinatorConfiguration(defaultEngine: .mpv, softwareRendering: software, audioEnabled: false, hardwareDecoding: false, persistHistory: false)
        settings.similarFiles = .selected; settings.mpvEDROutput = false; settings.videoQuality = .balanced
        let c = PlaybackCoordinator(configuration: settings,
                                    playlist: PlaylistStore(fileURL: folder.appendingPathComponent("playlist.json"), persistHistory: false),
                                    library: MediaLibrary(databaseURL: folder.appendingPathComponent("library.sqlite")))
        c.videoView.setFrameSize(NSSize(width: 96, height: 64))
        do { try await body(c, folder) } catch { await c.shutdown(); c.library.close(); throw error }
        await c.shutdown(); c.library.close()
    }

    private func open(_ c: PlaybackCoordinator, _ url: URL, engine: FlayerEngineKind = .mpv, at: Double? = nil, autoplay: Bool = false) async throws {
        try await c.open(.init(source: .url(url), autoplay: autoplay, startTime: at, enginePreference: engine))
    }

    /// If the demuxer doesn't reach FILE_LOADED with known selected video, this fixture has failed, not proved a player defect.
    private func withStalledPicture(software: Bool, autoplay: Bool = false, _ body: (PlaybackCoordinator, FirstPictureFIFO, MPVBackend, FirstPictureEvents, PictureDisplay) async throws -> Void) async throws {
        try await withCoordinator(software: software) { c, folder in
            let display = PictureDisplay()
            display.bind(c)
            let clock = display.clock
            let core = try await FirstPictureSamples.core(software: software, now: { Double(clock.now) / 1e9 })
            c.enginePreparation.makeBackend = { _ in core }
            let fifo = try await FirstPictureFIFO.make(in: folder)
            defer { fifo.close() }
            try await fifo.configure(core)
            let events = await FirstPictureEvents.observing(core)
            let opening = Task { try await open(c, fifo.url, autoplay: autoplay) }
            do {
                _ = try await events.next { $0.acceptedFileLoaded && $0.hasSelectedVideo && !$0.restartSeen && $0.waiterID != nil }
                try #require(c.mpv === core, "The coordinator must adopt the configured native backend")
                try await body(c, fifo, core, events, display)
                try await opening.value
            } catch {
                fifo.close(); opening.cancel(); _ = await opening.result
                await events.stop(core)
                throw error
            }
            await events.stop(core)
        }
    }

    private func readOffscreen(_ renderer: MPVRenderer) async throws -> Int {
        try await withCheckedThrowingContinuation { continuation in
            DispatchQueue(label: "app.flayer.tests.first-picture-read").async {
                continuation.resume(with: Result { try renderer.readFrame(width: 80, height: 48).rgba.count })
            }
        }
    }

    // C01
    @Test func loadedSourceWithoutAFrameStaysCoveredPastThreeSeconds() async throws {
        try await withStalledPicture(software: true) { c, fifo, core, events, display in
            let changes = PictureMarkLog(c)
            let waiter = try #require(events.latest?.waiterID, "A real picture wait must be registered before time advances")
            display.clock.advance(4_000_000_000)
            await drainPictureDeliveries(core)
            #expect(events.latest?.waiterID == waiter && events.latest?.restartSeen == false,
                    "Elapsed time without a restart cannot remove the registered waiter")
            #expect(!c.firstFramePresented && c.firstFrameCoverIsVisible, "A loaded track without one frame must stay covered")
            #expect(display.deadlines.isEmpty && !c.firstFrameDrawDeadlineArmed)
            fifo.releaseFrames()
            _ = try await events.next { $0.acceptedFileLoaded && $0.hasSelectedVideo && $0.restartSeen }
            #expect(await pictureReaches { c.firstFramePresented && changes.marks == 1 })
            #expect(!c.firstFrameCoverIsVisible && display.deadlines.isEmpty)
        }
    }

    // C03
    @Test func forcedDrawAndReadbackDoNotProvePresentation() async throws {
        try await withStalledPicture(software: false) { c, fifo, core, events, display in
            try await display.force(c, painting: true)
            _ = try? await readOffscreen(core.renderer) // A black/absent frame is allowed here.
            await drainPictureDeliveries(core)
            #expect(!c.firstFramePresented && c.firstFrameCoverIsVisible, "Drawing an empty source is not showing its first frame")
            display.allow(false)
            fifo.releaseFrames()
            _ = try await events.next { $0.hasSelectedVideo && $0.restartSeen }
            let alarm = try await display.deadline()
            #expect(try await readOffscreen(core.renderer) == 80 * 48 * 4)
            await drainPictureDeliveries(core)
            #expect(!c.firstFramePresented && !alarm.cancelled, "A real GPU readback cannot satisfy the layer's swap")
            try await display.force(c, painting: true)
            #expect(await pictureReaches { c.firstFramePresented })
            #expect(alarm.cancelled && !c.firstFrameCoverIsVisible)
        }
    }

    // C04
    @Test func hiddenLayerGetsItsDeadlineOnlyAfterNativePicture() async throws {
        try await withStalledPicture(software: false) { c, fifo, core, events, display in
            let changes = PictureMarkLog(c)
            display.clock.advance(4_000_000_000)
            await drainPictureDeliveries(core)
            #expect(!c.firstFramePresented && display.deadlines.isEmpty && !c.firstFrameDrawDeadlineArmed)
            fifo.releaseFrames()
            _ = try await events.next { $0.hasSelectedVideo && $0.restartSeen }
            let alarm = try await display.deadline()
            #expect(!c.firstFramePresented && !alarm.cancelled && c.firstFrameDrawDeadlineArmed)
            display.clock.advance(3_000_000_000); alarm.deliver()
            #expect(await pictureReaches { c.firstFramePresented && changes.marks == 1 })
            alarm.deliver()
            await drainPictureDeliveries(core)
            #expect(changes.marks == 1 && !c.firstFrameDrawDeadlineArmed && alarm.cancelled)
        }
    }

    // C05
    @Test func aSecondOpenCannotInheritAnOldPictureOrSwap() async throws {
        try await withCoordinator { c, folder in
            let display = PictureDisplay()
            display.bind(c, holdingSwaps: true); display.allow(true)
            let core = try await FirstPictureSamples.core(software: false)
            c.enginePreparation.makeBackend = { _ in core }
            let film = try await FirstPictureSamples.twoColour(in: folder)
            try await open(c, film)
            let oldAlarm = try await display.deadline()
            // This windowless layer needs real, nonzero drawable geometry after the observation is armed.
            try await display.force(c, painting: true)
            let old = try await display.takeSwap()
            #expect(!oldAlarm.cancelled, "Held swap must still have its own deadline")
            let a = c.generation, nativeA = await core.playbackSnapshot().generation
            let fifo = try await FirstPictureFIFO.make(in: folder)
            defer { fifo.close() }
            try await fifo.configure(core)
            let events = await FirstPictureEvents.observing(core)
            display.allow(false)
            let opening = Task { try await open(c, fifo.url) }
            do {
                _ = try await events.next { $0.generation != nativeA && $0.acceptedFileLoaded && $0.hasSelectedVideo && !$0.restartSeen && $0.waiterID != nil }
                #expect(c.generation != a && c.mpv === core)
                await old(); oldAlarm.deliver()
                await drainPictureDeliveries(core)
                #expect(!c.firstFramePresented && c.firstFrameCoverIsVisible && !c.firstFrameDrawDeadlineArmed, "Neither callback from A belongs to B")
                fifo.releaseFrames()
                _ = try await events.next { $0.generation != nativeA && $0.restartSeen }
                _ = try await display.deadline(after: 1)
                try await display.force(c, painting: true)
                let current = try await display.takeSwap()
                await current()
                #expect(c.firstFramePresented && !c.firstFrameCoverIsVisible)
                try await opening.value
            } catch {
                fifo.close(); opening.cancel(); _ = await opening.result
                await events.stop(core); throw error
            }
            await events.stop(core)
        }
    }

    @Test func aFilmOpenedAfterAShutdownReportsItsPicture() async throws {
        try await withCoordinator(software: true) { c, folder in
            let film = try await FirstPictureSamples.twoColour(in: folder)
            try await open(c, film)
            #expect(await pictureReaches { c.firstFramePresented })
            await c.shutdown()
            #expect(!c.firstFramePresented && c.mpv == nil)
            try await open(c, film)
            #expect(await pictureReaches { c.firstFramePresented && !c.firstFrameCoverIsVisible })
        }
    }

    // C06
    @Test func aSeekAfterPictureBeforeSwapInvalidatesTheEarlierFrame() async throws {
        try await withCoordinator { c, folder in
            let display = PictureDisplay()
            display.bind(c, holdingSwaps: true); display.allow(true)
            try await open(c, try await FirstPictureSamples.twoColour(in: folder))
            _ = try await display.deadline()
            try await display.force(c, painting: true)
            let core = try #require(c.mpv), old = try await display.takeSwap()
            let token = c.generation, native = await core.playbackSnapshot().generation
            let previousDeadlines = display.deadlines.count
            display.allow(false)
            try await core.seek(to: 20)
            await old()
            await drainPictureDeliveries(core)
            #expect(c.generation == token && !c.firstFramePresented, "Same open and same file are not the same seek")
            _ = try await display.deadline(after: previousDeadlines)
            let after = await core.playbackSnapshot()
            #expect(after.generation == native && after.position >= 19 && !c.firstFramePresented)
            try await display.force(c, painting: true)
            let current = try await display.takeSwap(); await current()
            #expect(c.firstFramePresented)
        }
    }

    // C09
    @Test func systemReadinessRequiresTheCurrentItemsLayer() async throws {
        try await withCoordinator { c, folder in
            let probe = PictureLayerProbe(), display = PictureDisplay()
            probe.bind(c); display.bind(c)
            let clip = try await FirstPictureSamples.twoColour(in: folder)
            c.avEngine.initialSeekPerformer = { position, tolerance, reply in
                c.avEngine.player.seek(to: position, toleranceBefore: tolerance, toleranceAfter: tolerance) { ok in
                    Task { @MainActor in probe.pendingSeek = { _ in reply(ok) } }
                }
            }
            let opening = Task { try await open(c, clip, engine: .avfoundation, at: 20) }
            do {
                try #require(await pictureReaches { probe.pendingSeek != nil }, "The system player's actual seek must reach its held completion")
                let first = try #require(c.avEngine.player.currentItem)
                probe.ready = true
                probe.messages.last?()
                await Task { @MainActor in }.value
                #expect(first.status == .readyToPlay && c.avEngine.hasPendingInitialSeek && !c.firstFramePresented)
                probe.ready = false
                probe.pendingSeek?(true)
                try await opening.value
                #expect(c.avEngine.isReadyForPlayback && !c.firstFramePresented, "A ready item and completed seek are not a displayed picture")
                let old = probe.messages.last
                #expect(old != nil, "There is no readiness observation of the current layer")
                probe.ready = true; old?()
                #expect(await pictureReaches { c.firstFramePresented })
                probe.ready = false; c.avEngine.initialSeekPerformer = nil
                try await open(c, clip, engine: .avfoundation)
                try #require(c.avEngine.player.currentItem !== first && c.avEngine.isReadyForPlayback)
                await Task { @MainActor in }.value
                let current = try #require(probe.messages.count > 1 ? probe.messages.last : nil, "The replacement item needs a new observation")
                probe.ready = true; old?()
                await withCheckedContinuation { continuation in DispatchQueue.main.async { continuation.resume() } }
                #expect(!c.firstFramePresented, "A late readiness callback from the old item cannot uncover the new one")
                current()
                #expect(await pictureReaches { c.firstFramePresented })
                #expect(display.deadlines.isEmpty)
            } catch {
                opening.cancel(); probe.pendingSeek?(true); _ = await opening.result; throw error
            }
        }
    }

    // C10
    @Test func confirmedAudioAndExternalPlaybackNeedNoDraw() async throws {
        try await withCoordinator { c, folder in
            let wav = folder.appendingPathComponent("晴空物语.wav")
            let result = try await BackendProcess.run(executable: try #require(ArtworkTestSupport.ffmpeg),
                                                     arguments: ["-v", "error", "-nostdin", "-f", "lavfi", "-i", "anullsrc=r=48000:cl=mono", "-t", "1", wav.path])
            try #require(result.status == 0, "\(String(decoding: result.stderr, as: UTF8.self))")
            let display = PictureDisplay(), probe = PictureLayerProbe()
            display.bind(c); probe.bind(c)
            try await open(c, wav)
            #expect(await pictureReaches { c.model.media?.isAudioOnly == true && c.firstFramePresented })
            #expect(display.deadlines.isEmpty)
            var unknownWasMusic: Bool?
            let previous = c.avEngine.onItemPrepared
            c.avEngine.onItemPrepared = { item, asset in
                previous?(item, asset)
                if c.avEngine.metadata.audioTracks.isEmpty, c.avEngine.metadata.videoTracks.isEmpty {
                    c.applyAVFoundation()
                    unknownWasMusic = c.model.media?.isAudioOnly
                }
            }
            try await open(c, wav, engine: .avfoundation)
            #expect(unknownWasMusic == false, "Before the probed tracks are published, unknown media must not be called music")
            #expect(await pictureReaches { c.avEngine.isReadyForPlayback && c.model.media?.isAudioOnly == true && c.firstFramePresented })
            c.avEngine.onItemPrepared = previous
            try await open(c, try await FirstPictureSamples.twoColour(in: folder), engine: .avfoundation)
            try #require(c.avEngine.isReadyForPlayback && c.model.media?.isAudioOnly == false)
            #expect(!c.firstFramePresented, "The local layer has not shown this film")
            _ = c.applyAVFoundationRoute(videoCodec: c.model.media?.videoCodec, externalPlaybackActive: true, isPlaying: false)
            #expect(c.firstFramePresented, "A confirmed external route doesn't wait for the hidden local layer")
            _ = c.applyAVFoundationRoute(videoCodec: c.model.media?.videoCodec, externalPlaybackActive: false, isPlaying: false)
            #expect(c.firstFramePresented, "The mark belongs to the open: the end of AirPlay does not take it back")
            #expect(!c.firstFrameDrawDeadlineArmed && display.deadlines.isEmpty)
        }
    }

    // C14: actual advancing engine samples, not wall time, a paused clock or a seek target.
    @Test func mediaClockCanPresentWithoutLocalReadinessButCannotInventProgress() async throws {
        try await withCoordinator { c, folder in
            let film = try await FirstPictureSamples.twoColour(in: folder)
            let probe = PictureLayerProbe(), trace = PictureClockTrace()
            probe.bind(c); trace.bind(c)
            try await open(c, film, engine: .avfoundation, autoplay: true)
            try #require(c.avEngine.isReadyForPlayback && c.model.media?.isAudioOnly == false)
            try #require(await pictureReaches { trace.samples.contains { $0.advanced >= 1 } },
                         "C14: the real system clock must advance a second")
            let crossing = try #require(trace.samples.firstIndex { $0.advanced >= 1 })
            #expect(trace.samples.first?.advanced == 0)
            #expect(trace.samples.prefix(crossing).allSatisfy { !$0.marked },
                    "C14: no system presentation before one second of media progress")
            #expect(trace.samples[crossing].marked && c.firstFramePresented,
                    "C14: one second of real AV progress must finish without layer readiness")
            #expect(!probe.ready && !c.firstFrameCoverIsVisible)

            trace.reset()
            let priorObservations = probe.messages.count
            try await open(c, film, engine: .avfoundation)
            try #require(c.avEngine.isReadyForPlayback && c.avEngine.state == .paused)
            try #require(probe.messages.count > priorObservations)
            await withCheckedContinuation { continuation in DispatchQueue.main.async { continuation.resume() } }
            #expect(!c.firstFramePresented && trace.samples.isEmpty && !c.firstFrameCoverIsVisible,
                    "C14: a paused system film without layer readiness has no clock evidence")

            // The same real player now seeks while playing. Hold only delivery of
            // the real native completion, so its jump cannot look like a second
            // of continuous clock progress.
            c.avEngine.transportSeekPerformer = { position, tolerance, reply in
                let tolerance = tolerance ?? .zero
                c.avEngine.player.seek(to: position, toleranceBefore: tolerance, toleranceAfter: tolerance) { ok in
                    Task { @MainActor in probe.pendingSeek = { _ in reply(ok) } }
                }
            }
            defer {
                c.avEngine.transportSeekPerformer = nil
                probe.pendingSeek?(false); probe.pendingSeek = nil
            }
            c.play()
            c.seek(.absolute(20))
            try #require(await pictureReaches { probe.pendingSeek != nil }, "C14: actual system seek completion held")
            #expect(!c.firstFramePresented, "C14: a target jump while seeking is not advancing playback")
            trace.reset()
            probe.pendingSeek?(true); probe.pendingSeek = nil
            try #require(await pictureReaches { trace.samples.contains { $0.advanced >= 1 } })
            let afterSeek = try #require(trace.samples.firstIndex { $0.advanced >= 1 })
            #expect(trace.samples[afterSeek].origin >= 19 && trace.samples[afterSeek].marked)
            #expect(trace.samples.prefix(afterSeek).allSatisfy { !$0.marked })
        }
        try await withCoordinator(software: true) { c, folder in
            let trace = PictureClockTrace(); trace.bind(c)
            let entered = AsyncStream<Void>.makeStream(), held = AsyncStream<Void>.makeStream()
            c.beforeFirstFrameWait = { _, _ in
                entered.continuation.yield(()); entered.continuation.finish()
                var wait = held.stream.makeAsyncIterator()
                _ = await wait.next()
            }
            defer { held.continuation.finish(); c.beforeFirstFrameWait = nil }
            let film = try await FirstPictureSamples.twoColour(in: folder)
            try await open(c, film, autoplay: true)
            try await firstPictureNext(entered)
            try #require(await pictureReaches { trace.samples.contains { $0.advanced >= 1 } },
                         "C14: the real mpv media clock must advance without the held watcher")
            let crossing = try #require(trace.samples.firstIndex { $0.advanced >= 1 })
            #expect(trace.samples.prefix(crossing).allSatisfy { !$0.marked })
            #expect(trace.samples[crossing].marked && c.firstFramePresented,
                    "C14: native clock alone must retire the still-held waiter")
        }
        try await withStalledPicture(software: true, autoplay: true) { c, fifo, core, events, display in
            let trace = PictureClockTrace(); trace.bind(c)
            let before = await core.playbackSnapshot()
            try #require(before.state == .playing && events.latest?.waiterID != nil)
            c.applyMPV(before)
            display.clock.advance(60_000_000_000)
            await drainPictureDeliveries(core)
            let after = await core.playbackSnapshot()
            try #require(after.generation == before.generation && after.position == before.position,
                         "C14: the withheld source has a stationary native media position")
            c.applyMPV(after)
            #expect(trace.samples.allSatisfy { $0.advanced < 1 && !$0.marked })
            #expect(!c.firstFramePresented && c.firstFrameCoverIsVisible && display.deadlines.isEmpty,
                    "C14: logical time cannot invent a picture without media-clock progress")
            fifo.releaseFrames()
            _ = try await events.next { $0.hasSelectedVideo && $0.restartSeen }
        }
    }

    // C15: a short real AV item can finish before its first local layer-ready callback.
    @Test(arguments: [1, 5])
    func systemShortFilmKeepsReadinessAcrossEndAndReplay(frames: Int) async throws {
        try await withCoordinator { c, folder in
            let film = try await FirstPictureSamples.shortFilm(in: folder, frames: frames)
            let probe = PictureLayerProbe(); probe.bind(c)
            let changes = PictureMarkLog(c)

            // Both encodings actually open and finish with autoplay. Withhold only
            // the delivery of the layer readiness notification, not the media.
            try await open(c, film, engine: .avfoundation, autoplay: true)
            try #require(await pictureReaches { c.model.phase == .ended },
                         "C15: short system item must really reach its natural end")
            let first = try #require(c.avEngine.player.currentItem)
            try #require(c.avEngine.isReadyForPlayback && c.avEngine.duration > 0 && c.avEngine.duration <= 0.21)
            try #require(!c.firstFramePresented && !c.firstFrameCoverIsVisible)
            let late = try #require(probe.messages.last, "C15: ended item must keep its local layer observation")
            probe.ready = true; late()
            #expect(await pictureReaches { c.firstFramePresented && changes.marks == 1 },
                    "C15: a ready layer notification after natural end must mark the item")

            // Replay a newly opened short film while still unmarked. Keep the
            // original readiness delivery across both natural ends.
            probe.ready = false
            let priorObservations = probe.messages.count
            try await open(c, film, engine: .avfoundation, autoplay: true)
            try #require(await pictureReaches { c.model.phase == .ended })
            let replayed = try #require(c.avEngine.player.currentItem)
            try #require(replayed !== first && !c.firstFramePresented)
            let delayed = try #require(probe.messages.count > priorObservations ? probe.messages.last : nil,
                                       "C15: new item gets its own readiness observation")
            let observations = probe.messages.count
            let generation = c.generation
            let replayEnd = AsyncStream<Void>.makeStream()
            let notice = NotificationCenter.default.addObserver(
                forName: .AVPlayerItemDidPlayToEndTime, object: replayed, queue: .main
            ) { _ in replayEnd.continuation.yield(()) }
            defer {
                NotificationCenter.default.removeObserver(notice)
                replayEnd.continuation.finish()
            }
            c.play()
            try await firstPictureNext(replayEnd)
            try #require(await pictureReaches { c.model.phase == .ended && c.avEngine.state == .ended })
            #expect(c.avEngine.player.currentItem === replayed && c.generation == generation,
                    "C15: real replay must keep the same system item")
            #expect(!c.firstFramePresented && probe.messages.count == observations,
                    "C15: the same held observation must survive the second end")
            probe.ready = true; delayed()
            #expect(await pictureReaches { c.firstFramePresented && changes.marks == 2 },
                    "C15: the original layer observation can still mark after a real replay")
        }
    }

    /// A page with a film in two qualities; mpv refuses the smaller one because of its header when `refused`.
    private func openPage(_ c: PlaybackCoordinator, in folder: URL, _ status: LiveRoomInfo.Status, refused: Bool) async throws {
        let first = try await FirstPictureSamples.twoColour(in: folder)
        let second = folder.appendingPathComponent("雾港的回声").appendingPathExtension(first.pathExtension)
        try FileManager.default.copyItem(at: first, to: second)
        let host = "picture.fixture.invalid"
        let adapter = QualityFixtureAdapter(host: host, status: status) {
            [LiveStreamCandidate(id: "large", variantID: "large", label: "720p", url: first, transport: .http, container: "mp4", lineID: "local", height: 720),
             LiveStreamCandidate(id: "small", variantID: "small", label: "360p", url: second, headers: refused ? ["Not a name": "x"] : [:],
                                 transport: .http, container: "mp4", lineID: "local", height: 360)]
        }
        c.liveResolver = NativeLiveResolver(registry: .init(adapters: [adapter]), session: c.liveHTTPSession, capabilities: .init())
        c.setWebVideoQualityDefault(.resolution(height: 720, framesPerSecond: nil))
        try await open(c, try #require(URL(string: "https://\(host)/watch/1")))
    }

    enum BrokenSwitch: String, CaseIterable, Sendable { case refusedLive, refusedLiveTwice, refusedReplay, cancelledReplay }

    // C16: the first picture is still awaited while another stream is to take the place of this one, and that does not work out.
    @Test(arguments: BrokenSwitch.allCases)
    func aFilmIsReportedAlthoughItsSwitchDidNotWorkOut(_ how: BrokenSwitch) async throws {
        try await withCoordinator { c, folder in
            let display = PictureDisplay()
            display.bind(c, holdingSwaps: true); display.allow(true)
            try await openPage(c, in: folder, how == .refusedReplay || how == .cancelledReplay ? .replay : .live, refused: how != .cancelledReplay)
            let core = try #require(c.mpv), prior = try await display.takeSwap(), opened = c.generation
            #expect(!c.firstFramePresented)
            display.allow(false)
            switch how {
            case .refusedLive:
                await #expect(throws: (any Error).self) { try await c.selectLiveVariant("small") }
            case .refusedLiveTwice:
                let both = [Task { try await c.selectLiveVariant("small") }, Task { try await c.selectLiveVariant("small") }]
                for one in both { await #expect(throws: (any Error).self) { try await one.value } }
            case .refusedReplay:
                await #expect(throws: (any Error).self) { try await c.selectWebQuality("360p") }
            case .cancelledReplay:
                let before = await core.playbackSnapshot().generation
                let switching = Task { try await c.selectWebQuality("360p") }
                // Its size goes when the stream before is left and comes back when the new one is adopted: cancelled at that moment.
                try #require(await pictureReaches { c.displaySize == nil })
                withObservationTracking { _ = c.displaySize } onChange: { switching.cancel() }
                await #expect(throws: (any Error).self) { try await switching.value }
                #expect(await core.playbackSnapshot().generation != before, "the new stream was adopted before the cancellation")
            }
            await prior()
            await drainPictureDeliveries(core)
            #expect(c.generation == opened && !c.firstFramePresented, "a swap from before the switch proves nothing")
            try await display.force(c, painting: true)
            let current = try await display.takeSwap()
            await current()
            #expect(c.firstFramePresented && !c.firstFrameCoverIsVisible)
        }
    }

    // C17
    @Test(arguments: [LiveRoomInfo.Status.replay, .live])
    func aReportedFilmStaysReportedWhileItsStreamChanges(_ status: LiveRoomInfo.Status) async throws {
        try await withCoordinator { c, folder in
            let display = PictureDisplay()
            display.bind(c)
            try await openPage(c, in: folder, status, refused: false)
            _ = try await display.deadline()
            try await display.force(c, painting: true)
            try #require(await pictureReaches { c.firstFramePresented })
            let core = try #require(c.mpv), before = await core.playbackSnapshot().generation
            let changed = OSAllocatedUnfairLock(initialState: false)
            withObservationTracking { _ = c.firstFrame.generation } onChange: { changed.withLock { $0 = true } }
            let path = try #require(try await core.propertyString("path")), other = path.hasSuffix(".mp4") && path.contains("星环") ? "small" : "large"
            if status == .live { try await c.selectLiveVariant(other) } else { try await c.selectWebQuality(other == "small" ? "360p" : "720p") }
            await drainPictureDeliveries(core)
            #expect(await core.playbackSnapshot().generation != before, "another stream plays")
            #expect(c.firstFramePresented && !changed.withLock { $0 } && !c.firstFrameCoverIsVisible, "the window must not go back to waiting")
        }
    }

    // C11
    @Test(arguments: [LiveRoomInfo.Status.replay, .live])
    func sameGenerationReplacementRearmsPresentation(_ status: LiveRoomInfo.Status) async throws {
        try await withCoordinator { c, folder in
            let first = try await FirstPictureSamples.twoColour(in: folder)
            let second = folder.appendingPathComponent("雾港的回声").appendingPathExtension(first.pathExtension)
            try FileManager.default.copyItem(at: first, to: second)
            let host = "picture.fixture.invalid"
            let adapter = QualityFixtureAdapter(host: host, status: status) {
                [LiveStreamCandidate(id: "large", variantID: "large", label: "720p", url: first, transport: .http, container: "mp4", lineID: "local", height: 720),
                 LiveStreamCandidate(id: "small", variantID: "small", label: "360p", url: second, transport: .http, container: "mp4", lineID: "local", height: 360)]
            }
            c.liveResolver = NativeLiveResolver(registry: .init(adapters: [adapter]), session: c.liveHTTPSession, capabilities: .init())
            c.setWebVideoQualityDefault(.resolution(height: 720, framesPerSecond: nil))
            let display = PictureDisplay()
            display.bind(c, holdingSwaps: true); display.allow(true)
            try await open(c, try #require(URL(string: "https://\(host)/watch/1")))
            _ = try await display.deadline()
            try await display.force(c, painting: true)
            let core = try #require(c.mpv), prior = try await display.takeSwap()
            let priorDeadlines = display.deadlines.count
            let token = c.generation, before = await core.playbackSnapshot().generation
            let path = try #require(try await core.propertyString("path"))
            let currentName = path.removingPercentEncoding ?? path
            try #require(currentName.hasSuffix(first.lastPathComponent) || currentName.hasSuffix(second.lastPathComponent))
            let other = currentName.hasSuffix(first.lastPathComponent) ? "small" : "large"
            display.allow(false)
            if status == .live { try await c.selectLiveVariant(other) }
            else { try await c.selectWebQuality(other == "small" ? "360p" : "720p") }
            let now = await core.playbackSnapshot()
            try #require(c.generation == token && now.generation != before, "Replace a stream without opening a different coordinator item")
            await prior()
            await drainPictureDeliveries(core)
            #expect(!c.firstFramePresented, "The prior rendition's delivered callback is stale")
            _ = try await display.deadline(after: priorDeadlines)
            try await display.force(c, painting: true)
            let current = try await display.takeSwap()
            await current()
            #expect(c.firstFramePresented)
        }
    }
}
