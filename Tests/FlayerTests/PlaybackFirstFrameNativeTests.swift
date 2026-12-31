import CoreGraphics
import Foundation
import Observation
import os
import Testing
@testable import Flayer

@MainActor
extension PlaybackFirstFrameReadinessTests {
    private func nextNativeMark(_ c: PlaybackCoordinator) -> (stream: AsyncStream<Void>, continuation: AsyncStream<Void>.Continuation) {
        let signal = AsyncStream<Void>.makeStream()
        withObservationTracking { _ = c.firstFrame.generation } onChange: {
            signal.continuation.yield(())
            signal.continuation.finish()
        }
        return signal
    }

    private func center(_ frame: MPVSoftwareFrame) -> (red: Int, blue: Int) {
        let offset = (frame.height / 2 * frame.width + frame.width / 2) * 4
        return (Int(frame.rgba[offset]), Int(frame.rgba[offset + 2]))
    }

    private func center(_ image: CGImage) throws -> (red: Int, blue: Int) {
        let data = try #require(image.dataProvider?.data as Data?)
        let offset = image.height / 2 * image.bytesPerRow + image.width / 2 * 4
        return (Int(data[offset]), Int(data[offset + 2]))
    }

    // C02: the actual visible OpenGL route, with only CA's window drawable
    // replaced by D's real FBO. Inspect the picture at the paused mark.
    @Test func resumeWaitsForTheFrameAtTheRequestedPosition() async throws {
        try await withCoordinator { c, folder in
            let display = PictureDisplay()
            display.bind(c)
            let film = try await FirstPictureSamples.twoColour(in: folder)
            let marked = nextNativeMark(c)
            let opening = Task { try await c.open(.init(source: .url(film), autoplay: false, startTime: 20, enginePreference: .mpv)) }
            defer { opening.cancel() }
            // The actual watcher has registered and requested its first display.
            // Supply a real nonzero FBO now; the manual deadline is never fired.
            _ = try await display.deadline()
            #expect(!c.firstFramePresented)
            try await display.force(c, painting: true)
            try await firstPictureNext(marked)
            let core = try #require(c.mpv)
            let image = try #require(await c.pictureOnScreenAsync(longestSide: 96), "C02: no OpenGL picture when firstFramePresented changed")
            let atMark = await core.playbackSnapshot(), px = try center(image)
            #expect(c.firstFramePresented && atMark.state == .paused)
            #expect(atMark.position >= 19, "C02: native position at presentation: \(atMark.position)")
            #expect(px.blue > 140 && px.blue > px.red + 80, "C02: expected the blue 20-second frame, not the red beginning: \(px)")
            try await opening.value
        }
    }

    // C02 software: the native renderer has no onscreen layer. Its real update
    // notifications, subscribed before the open, drive reads of the first copied
    // buffer after the mark. Never discard a red copy to wait for a blue one.
    @Test func resumeSoftwareCopiesTheRequestedPicture() async throws {
        try await withCoordinator(software: true) { c, folder in
            let core = try await FirstPictureSamples.core(software: true)
            c.enginePreparation.makeBackend = { _ in core }
            let updates = AsyncStream<Void>.makeStream()
            core.renderer.setUpdateHandler { _ = updates.continuation.yield(()) }
            defer { core.renderer.setUpdateHandler(nil); updates.continuation.finish() }
            let film = try await FirstPictureSamples.twoColour(in: folder)
            let marked = nextNativeMark(c)
            let opening = Task { try await c.open(.init(source: .url(film), autoplay: false, startTime: 20, enginePreference: .mpv)) }
            defer { opening.cancel() }
            try await firstPictureNext(marked)
            let atMark = await core.playbackSnapshot()
            #expect(c.firstFramePresented && atMark.state == .paused)
            #expect(atMark.position >= 19)
            let guardTimer = DispatchWorkItem { updates.continuation.finish() }
            DispatchQueue.global().asyncAfter(deadline: .now() + 20, execute: guardTimer)
            defer { guardTimer.cancel() }
            var copied: MPVSoftwareFrame?
            for await _ in updates.stream {
                if let frame = try await core.softwareFrame() { copied = frame; break }
            }
            let image = try #require(copied, "C02 software: no copied frame on a real renderer update")
            let px = center(image)
            #expect(px.blue > 140 && px.blue > px.red + 80, "C02 software: first copied frame must be blue, never red: \(px)")
            try await opening.value
        }
    }

    enum NativeEnd: String, Sendable, CaseIterable {
        case cancel, stop, stopIfGeneration, replace, close, shutdown, failure, eof
    }

    // C07: observe the actual backend waiter's return. The old void wait's return is NOT a success.
    @Test(arguments: NativeEnd.allCases)
    func pictureWaitEndsWithoutSuccessAtEveryTerminalBoundary(_ end: NativeEnd) async throws {
        try await withCoordinator { c, folder in
            let core = try await FirstPictureSamples.core(software: false)
            c.enginePreparation.makeBackend = { _ in core }
            c.firstFrameDisplayEnvironment.drawable = { _, _, _ in }
            let trace = await FirstPictureEvents.observing(core)

            if end == .failure {
                let input = try FirstPictureBrokenInput(in: folder)
                defer { input.close() }
                // Do not let format probing conclude before the real waiter is
                // registered. The forced demuxer must parse the supplied bad EBML.
                try await core.setProperty("demuxer", string: "lavf")
                try await core.setProperty("demuxer-lavf-format", string: "matroska")
                let issued = AsyncStream<Void>.makeStream()
                await core.setCommandObserver { args in
                    if args.first == "loadfile", args.dropFirst().first == input.url.path {
                        issued.continuation.yield(()); issued.continuation.finish()
                    }
                }
                let opening = Task { try await c.open(.init(source: .url(input.url), autoplay: false, enginePreference: .mpv)) }
                defer { opening.cancel() }
                print("C07 failure fixture: awaiting native loadfile submission")
                try await firstPictureNext(issued)
                let native = await core.playbackSnapshot().generation, id = UUID()
                let answer = AsyncStream<MPVPictureResult>.makeStream()
                let waiting = Task {
                    answer.continuation.yield(await core.waitForPicture(generation: native, observationID: id))
                    answer.continuation.finish()
                }
                defer { waiting.cancel() }
                print("C07 failure fixture: awaiting waiter during loading")
                _ = try await trace.next { $0.waiterID == id && $0.state == .loading }
                input.release()
                print("C07 failure fixture: released malformed EBML; awaiting real failed state")
                let failed = try await trace.next { $0.generation == native && $0.state == .failed }
                #expect(failed.state == .failed)
                switch await opening.result {
                case .success: Issue.record("C07: the broken private container did not fail the real open")
                case .failure(let e): print("C07 real broken container: \(e.localizedDescription)")
                }
                let result = try await firstPictureNext(answer)
                #expect(result == .terminated, "C07: actual native source failure returned \(result)")
                #expect(trace.latest?.waiterID == nil && !c.firstFramePresented && !c.firstFrameDrawDeadlineArmed)
                await trace.stop(core)
                return
            }

            let gate = AsyncStream<Void>.makeStream()
            defer { gate.continuation.finish(); c.beforeFirstFrameWait = nil }
            if end == .cancel || end == .eof {
                c.beforeFirstFrameWait = { _, _ in
                    var held = gate.stream.makeAsyncIterator()
                    _ = await held.next()
                }
            }
            if end == .eof {
                // Keep the coordinator watcher before registration while the real clip plays to EOF.
                let display = PictureDisplay()
                display.bind(c)
                let marked = nextNativeMark(c)
                let clip = try await ArtworkTestSupport.makeVideo(at: folder.appendingPathComponent("晴空物语.mp4"), seconds: 0.6)
                try await c.open(.init(source: .url(clip), autoplay: true, enginePreference: .mpv))
                let ended = try await trace.next { $0.state == .ended }
                let id = UUID(), answer = AsyncStream<MPVPictureResult>.makeStream()
                let late = Task {
                    answer.continuation.yield(await core.waitForPicture(generation: ended.generation, observationID: id))
                    answer.continuation.finish()
                }
                defer { late.cancel() }
                let result = try await firstPictureNext(answer)
                #expect(result == .picture, "C07: the film held at natural EOF returned \(result) to a late watcher")
                gate.continuation.finish()
                let alarm = try await display.deadline()
                #expect(!c.firstFramePresented && !alarm.cancelled)
                display.clock.advance(3_000_000_000); alarm.deliver()
                try await firstPictureNext(marked)
                #expect(trace.latest?.waiterID == nil && c.firstFramePresented && !c.firstFrameDrawDeadlineArmed)
                await trace.stop(core)
                return
            }

            let fifo = try await FirstPictureFIFO.make(in: folder)
            defer { fifo.close() }
            try await fifo.configure(core)
            let opening = Task { try await c.open(.init(source: .url(fifo.url), autoplay: false, enginePreference: .mpv)) }
            defer { opening.cancel() }
            let loaded = try await trace.next { $0.acceptedFileLoaded && $0.hasSelectedVideo && !$0.restartSeen }
            try await opening.value

            let id: UUID
            var direct: Task<MPVPictureResult, Never>?
            if end == .cancel {
                // Cancel exactly this task (not the whole open) to exercise the continuation's onCancel.
                id = UUID()
                direct = Task { await core.waitForPicture(generation: loaded.generation, observationID: id) }
            } else {
                // The production registration might have arrived in the same drain as FILE_LOADED.
                if let existing = loaded.waiterID { id = existing }
                else {
                    let registration = try await trace.next { $0.generation == loaded.generation && $0.waiterID != nil }
                    id = try #require(registration.waiterID)
                }
            }
            if direct != nil { _ = try await trace.next { $0.waiterID == id } }
            defer { direct?.cancel() }

            var replacement: FirstPictureFIFO?
            if end == .replace { replacement = try await FirstPictureFIFO.make(in: folder) }
            defer { replacement?.close() }
            let terminal = Task {
                switch end {
                case .cancel: direct?.cancel()
                case .stop: try await core.stop()
                case .stopIfGeneration: #expect(await core.stopIfGeneration(loaded.generation))
                case .replace:
                    let next = try #require(replacement)
                    _ = try await core.load(url: next.url, autoplay: false)
                case .close: await core.close()
                case .shutdown: await c.shutdown()
                case .eof, .failure: break
                }
            }
            defer { terminal.cancel() }
            let completion = try await trace.next { $0.completedID == id }
            #expect(completion.result == .terminated, "C07: \(end) returned \(String(describing: completion.result))")
            #expect(completion.waiterID == nil)
            // close() can be draining the native file; end the producer only AFTER seeing the wait resolve.
            fifo.close()
            try await terminal.value
            if let direct { #expect(await direct.value == .terminated) }
            #expect(trace.latest?.waiterID == nil && !c.firstFramePresented && !c.firstFrameDrawDeadlineArmed)
            await trace.stop(core)
        }
    }

    // C08: the sole real paused frame precedes watcher registration. Do not start or seek the decoder again.
    @Test func anEarlyPausedFrameIsRememberedUntilTheWatcherRegisters() async throws {
        try await withCoordinator(software: true) { c, folder in
            let core = try await FirstPictureSamples.core(software: true)
            c.enginePreparation.makeBackend = { _ in core }
            let trace = await FirstPictureEvents.observing(core)
            let entered = AsyncStream<Void>.makeStream(), proceed = AsyncStream<Void>.makeStream()
            c.beforeFirstFrameWait = { _, _ in
                entered.continuation.yield(()); entered.continuation.finish()
                var held = proceed.stream.makeAsyncIterator()
                _ = await held.next()
            }
            defer { proceed.continuation.finish(); c.beforeFirstFrameWait = nil }
            let movie = try await FirstPictureSamples.twoColour(in: folder)
            let mark = nextNativeMark(c)
            try await c.open(.init(source: .url(movie), autoplay: false, enginePreference: .mpv))
            try await firstPictureNext(entered)
            _ = try await trace.next { $0.acceptedFileLoaded && $0.hasSelectedVideo && $0.restartSeen && $0.waiterID == nil }
            let pixels = try #require(try await core.softwareFrame(), "C08: the actual paused picture must precede registration")
            let px = center(pixels), paused = await core.playbackSnapshot(), restarts = trace.restarts
            try #require(paused.state == .paused && px.red > 140 && px.red > px.blue + 80)
            #expect(!c.firstFramePresented)
            proceed.continuation.finish()
            try await firstPictureNext(mark)
            let last = try #require(try await core.softwareFrame())
            let afterward = await core.playbackSnapshot()
            #expect(c.firstFramePresented && afterward.state == .paused)
            #expect(afterward.position == paused.position && last.rgba == pixels.rgba)
            #expect(restarts > 0 && trace.restarts == restarts, "registration must not require a second native playback restart")
            await trace.stop(core)
        }
    }

    private func seekOrder(_ events: [MPVPictureNativeTrace]) -> (submitted: Set<UInt64>, order: [String], replies: Int, seeks: Int, restarts: Int) {
        let submitted = Set(events.compactMap { event -> UInt64? in
            if case .seekSubmitted(let id) = event { return id }
            return nil
        })
        var order: [String] = [], replies = 0, seeks = 0, restarts = 0
        for event in events {
            switch event {
            case .nativeEvent(5, let id, let error) where submitted.contains(id):
                order.append("5(id=\(id),error=\(error))"); replies += 1
            case .nativeEvent(20, _, _): order.append("20"); seeks += 1
            case .nativeEvent(21, _, _): order.append("21"); restarts += 1
            default: break
            }
        }
        return (submitted, order, replies, seeks, restarts)
    }

    // C12: hold the not-yet-marked presentation and real drawable during
    // three absolute seek submissions. A submission notification schedules
    // the next command immediately, without awaiting a previous reply.
    @Test func mergedSeeksPresentOnlyTheNewestPicture() async throws {
        try await withCoordinator { c, folder in
            let core = try await FirstPictureSamples.core(software: false)
            c.enginePreparation.makeBackend = { _ in core }
            let trace = await FirstPictureEvents.observing(core)
            let display = PictureDisplay(), drawGate = FirstPictureDrawGate()
            display.bind(c)
            let drawable = c.firstFrameDisplayEnvironment.drawable
            c.firstFrameDisplayEnvironment.drawable = { layer, w, h in
                drawGate.holdIfArmed()
                drawable?(layer, w, h)
            }
            defer { drawGate.release() }
            let entered = AsyncStream<Void>.makeStream(), proceed = AsyncStream<Void>.makeStream()
            c.beforeFirstFrameWait = { _, _ in
                entered.continuation.yield(()); entered.continuation.finish()
                var it = proceed.stream.makeAsyncIterator(); _ = await it.next()
            }
            defer { proceed.continuation.finish(); c.beforeFirstFrameWait = nil }
            let film = try await FirstPictureSamples.expensiveSeekFilm(in: folder)
            let marked = nextNativeMark(c), marks = PictureMarkLog(c)
            try await c.open(.init(source: .url(film), autoplay: false, enginePreference: .mpv))
            try await firstPictureNext(entered)
            _ = try await trace.next { $0.acceptedFileLoaded && $0.hasSelectedVideo && $0.restartSeen }
            let fixture = await core.playbackSnapshot()
            let configured = await core.configuration
            try #require(fixture.width == 1280 && fixture.height == 720 && !configured.hardwareDecoding,
                         "C12 must exercise the actual CPU-decoded 1280x720 long-GOP film")
            #expect(!c.firstFramePresented)
            let layers = c.videoView.subviews.compactMap { ($0 as? MPVVideoView)?.videoLayer }
            let layer = try #require(layers.first)
            drawGate.arm()
            layer.requestDisplay(force: true)
            try await firstPictureNext(drawGate.entered)
            let offset = trace.nativeEvents.count
            defer {
                let raw = seekOrder(Array(trace.nativeEvents.dropFirst(offset)))
                print("C12 actual event order: \(raw.order.joined(separator: ", ")) ; replies=\(raw.replies) seeks=\(raw.seeks) restarts=\(raw.restarts)")
                let timed = Array(trace.timedNativeEvents.dropFirst(offset))
                if let first = timed.firstIndex(where: { if case .nativeEvent(20, _, _) = $0.event { return true }; return false }),
                   let restart = timed.dropFirst(first + 1).first(where: {
                       if case .nativeEvent(21, _, _) = $0.event { return true }; return false
                   }),
                   let submitted = timed.first(where: { if case .seekSubmitted = $0.event { return true }; return false }) {
                    let decodeMS = Double(restart.uptimeNanoseconds - timed[first].uptimeNanoseconds) / 1_000_000
                    let totalMS = Double(restart.uptimeNanoseconds - submitted.uptimeNanoseconds) / 1_000_000
                    let queued = timed.prefix(first).filter { if case .seekSubmitted = $0.event { return true }; return false }.count
                    print("C12 first observed native SEEK→RESTART \(decodeMS) ms; first command submission→restart \(totalMS) ms; submissions before first native seek \(queued). Actor observation times, not pure decode profiling.")
                } else { print("C12 first seek/restart elapsed unavailable: no complete native event pair") }
            }
            let issued = AsyncStream<Void>.makeStream()
            let tasks = OSAllocatedUnfairLock(initialState: [Task<Void, any Error>]())
            let launch: @Sendable (Double) -> Void = { [weak core] target in
                guard let core else { return }
                let task = Task { try await core.seek(to: target) }
                tasks.withLock { $0.append(task) }
            }
            defer { tasks.withLock { $0 }.forEach { $0.cancel() } }
            await core.setCommandObserver { arguments in
                guard arguments.first == "seek", arguments.count >= 2,
                      let target = Double(arguments[1]) else { return }
                if target == 5 { launch(12) }
                else if target == 12 { launch(20) }
                else if target == 20 { issued.continuation.yield(()); issued.continuation.finish() }
            }
            launch(5)
            try await firstPictureNext(issued)
            let burst = tasks.withLock { $0 }
            try #require(burst.count == 3, "C12 expected three in-flight command tasks")
            for command in burst { try await command.value }
            await core.setCommandObserver(nil)
            proceed.continuation.finish()
            display.allow(true); drawGate.release()
            #expect(!drawGate.timedOut, "C12 drawable gate expired instead of releasing by command submission")
            try await display.force(c, painting: true)
            try await firstPictureNext(marked)
            try #require(await pictureReaches { marks.marks == 1 })
            let final = await core.playbackSnapshot()
            let image = try #require(await c.pictureOnScreenAsync(longestSide: 96))
            let px = try center(image)
            #expect(final.state == .paused && final.position >= 19)
            #expect(px.blue > 140 && px.blue > px.red + 80)
            #expect(marks.marks == 1)
            let raw = seekOrder(Array(trace.nativeEvents.dropFirst(offset)))
            #expect(raw.submitted.count == 3 && raw.replies == 3)
            #expect(raw.seeks > 0 && raw.seeks < 3, "C12 must actually exercise coalesced native seeks, not merely three sequential seeks")
            #expect(raw.restarts > 0)
            await trace.stop(core)
        }
    }

    enum SeekNotRun: String, CaseIterable, Sendable { case cancelled, refused, unseekable }

    // C13: real native command cancellation / refusal and a real FIFO whose
    // seekable property is false; none may terminate the current picture wait.
    @Test(arguments: SeekNotRun.allCases)
    func unfinishedSeekDoesNotTerminateThePicture(_ scenario: SeekNotRun) async throws {
        try await withCoordinator { c, folder in
            let core = try await FirstPictureSamples.core(software: false)
            c.enginePreparation.makeBackend = { _ in core }
            let display = PictureDisplay()
            display.bind(c); display.allow(true)
            let cancelSlot = OSAllocatedUnfairLock(initialState: Optional<Task<Void, any Error>>.none)
            let trace = await FirstPictureEvents.observing(core) { event in
                if case .seekSubmitted = event { cancelSlot.withLock { $0 }?.cancel() }
            }
            let marked = nextNativeMark(c)
            let entered = AsyncStream<Void>.makeStream(), proceed = AsyncStream<Void>.makeStream()
            defer { proceed.continuation.finish(); c.beforeFirstFrameWait = nil }
            if scenario != .unseekable {
                c.beforeFirstFrameWait = { _, _ in
                    entered.continuation.yield(()); entered.continuation.finish()
                    var it = proceed.stream.makeAsyncIterator(); _ = await it.next()
                }
            }
            var fifo: FirstPictureFIFO?
            defer { fifo?.close() }
            let url: URL
            if scenario == .unseekable {
                let source = try await FirstPictureFIFO.make(in: folder)
                fifo = source; try await source.configure(core); url = source.url
            } else { url = try await FirstPictureSamples.twoColour(in: folder) }
            try await c.open(.init(source: .url(url), autoplay: false, enginePreference: .mpv))
            if scenario == .unseekable {
                _ = try await trace.next { $0.acceptedFileLoaded && $0.hasSelectedVideo && !$0.restartSeen && $0.waiterID != nil }
                let seekable = try await core.propertyFlag("seekable")
                try #require(seekable == false, "C13 FIFO was unexpectedly seekable")
            } else {
                try await firstPictureNext(entered)
                _ = try await trace.next { $0.acceptedFileLoaded && $0.hasSelectedVideo && $0.restartSeen }
            }
            let generation = await core.playbackSnapshot().generation
            #expect(!c.firstFramePresented)
            let offset = trace.nativeEvents.count
            defer { print("C13 \(scenario): \(Array(trace.nativeEvents.dropFirst(offset)))") }
            switch scenario {
            case .cancelled:
                let start = AsyncStream<Void>.makeStream()
                let seeking = Task {
                    var it = start.stream.makeAsyncIterator(); _ = await it.next()
                    try await core.seek(to: 20)
                }
                defer { seeking.cancel() }
                cancelSlot.withLock { $0 = seeking }
                start.continuation.yield(()); start.continuation.finish()
                switch await seeking.result {
                case .success: Issue.record("C13 cancel: the native seek continuation was not cancelled")
                case .failure(let error):
                    #expect(error is CancellationError)
                    print("C13 real cancelled seek: \(error)")
                }
                cancelSlot.withLock { $0 = nil }
                let actual = Array(trace.nativeEvents.dropFirst(offset))
                let submitted = actual.compactMap { event -> UInt64? in
                    if case .seekSubmitted(let id) = event { return id }; return nil
                }
                let id = try #require(submitted.first)
                #expect(actual.contains(.seekCancelled(id)), "C13 cancellation must reach the actual outstanding command")
            case .refused:
                do {
                    try await core.performCommand(["seek", "not-a-number", "absolute+exact"])
                    Issue.record("C13 refusal fixture: mpv accepted an invalid seek argument")
                } catch { print("C13 real refused seek: \(error.localizedDescription)") }
                let actual = Array(trace.nativeEvents.dropFirst(offset))
                let ids = Set(actual.compactMap { event -> UInt64? in
                    if case .seekSubmitted(let id) = event { return id }; return nil
                })
                #expect(actual.contains { event in
                    switch event {
                    case .seekNotSubmitted(_, let error): return error < 0
                    case .nativeEvent(5, let id, let error): return ids.contains(id) && error < 0
                    default: return false
                    }
                })
            case .unseekable:
                do { try await core.performCommand(["seek", "10", "absolute+exact"]) }
                catch { print("C13 actual unseekable FIFO seek refusal: \(error.localizedDescription)") }
                let actual = Array(trace.nativeEvents.dropFirst(offset))
                #expect(actual.contains { event in
                    switch event {
                    case .seekSubmitted, .seekNotSubmitted: return true
                    default: return false
                    }
                }, "C13 must issue a real native seek even though the FIFO is unseekable")
                fifo?.releaseFrames()
            }
            proceed.continuation.finish()
            try await display.force(c, painting: true)
            try await firstPictureNext(marked)
            #expect(c.firstFramePresented)
            #expect(await core.playbackSnapshot().generation == generation)
            #expect(!trace.terminated(generation: generation), "C13 a non-terminal seek must not terminate a picture waiter")
            await trace.stop(core)
        }
    }

    enum ShortMPVPicture: String, CaseIterable, Sendable {
        case oneFrameDraw, shortDraw, oneFrameDeadline, shortDeadline, oneFrameReplay, shortReplay
        var frames: Int {
            switch self {
            case .oneFrameDraw, .oneFrameDeadline, .oneFrameReplay: return 1
            default: return 5
            }
        }
        var usesDeadline: Bool { self == .oneFrameDeadline || self == .shortDeadline }
        var replays: Bool { self == .oneFrameReplay || self == .shortReplay }
    }

    // C15: actual one-frame and 0.2 s videos. The late-draw and replay cases
    // also force the native wait to be registered after an observed natural end.
    // The deadline cases retain the already-armed watcher through that boundary.
    @Test(arguments: ShortMPVPicture.allCases)
    func mpvShortFilmKeepsItsLastPicture(_ scenario: ShortMPVPicture) async throws {
        try await withCoordinator { c, folder in
            let core = try await FirstPictureSamples.core(software: false)
            c.enginePreparation.makeBackend = { _ in core }
            let display = PictureDisplay()
            display.bind(c)
            let trace = await FirstPictureEvents.observing(core)
            let marked = nextNativeMark(c), marks = PictureMarkLog(c)
            let entered = AsyncStream<Void>.makeStream(), proceed = AsyncStream<Void>.makeStream()
            defer { proceed.continuation.finish(); c.beforeFirstFrameWait = nil }
            if !scenario.usesDeadline {
                c.beforeFirstFrameWait = { _, _ in
                    entered.continuation.yield(()); entered.continuation.finish()
                    var guardGate = proceed.stream.makeAsyncIterator(); _ = await guardGate.next()
                }
            }
            let film = try await FirstPictureSamples.shortFilm(in: folder, frames: scenario.frames)
            try await c.open(.init(source: .url(film), autoplay: true, enginePreference: .mpv))
            if !scenario.usesDeadline { try await firstPictureNext(entered) }
            let armed: ManualLayerAlarm?
            if scenario.usesDeadline { armed = try await display.deadline() } else { armed = nil }
            let ended = try await trace.next { $0.state == .ended && $0.acceptedFileLoaded && $0.hasSelectedVideo && $0.restartSeen }
            try #require(await pictureReaches { c.model.phase == .ended })
            let heldEOF = try await core.propertyFlag("eof-reached")
            #expect(heldEOF == true, "C15 native keep-open EOF, not a synthetic ended state")
            #expect(!c.firstFramePresented)
            if scenario.replays {
                c.play()
                _ = try await trace.next {
                    if case .nativeEvent(20, _, _)? = $0.nativeTrace { return true }
                    return false
                }
                _ = try await trace.next { $0.generation == ended.generation && $0.restartEvent }
                #expect(await core.playbackSnapshot().generation == ended.generation)
                #expect(!c.firstFramePresented)
            }
            proceed.continuation.finish()
            let alarm: ManualLayerAlarm
            if let armed { alarm = armed }
            else { alarm = try await display.deadline() }
            #expect(!alarm.cancelled && c.firstFrameDrawDeadlineArmed)
            if scenario.usesDeadline {
                display.clock.advance(3_000_000_000); alarm.deliver()
            } else {
                try await display.force(c, painting: true)
            }
            try await firstPictureNext(marked)
            try #require(await pictureReaches { marks.marks == 1 })
            #expect(c.firstFramePresented && !c.firstFrameCoverIsVisible)
            #expect(marks.marks == 1 && alarm.cancelled && !c.firstFrameDrawDeadlineArmed)
            #expect(!trace.terminated(generation: ended.generation))
            await trace.stop(core)
        }
    }

    // C15 clock replay: start within .2 s of EOF (too short to establish the
    // one-second witness), hold the native watcher indefinitely, then replay
    // the same longer clip. An actual progressing clock must mark it.
    @Test func mpvReplayAfterShortFirstPassRetainsClockWitness() async throws {
        try await withCoordinator { c, folder in
            let core = try await FirstPictureSamples.core(software: false)
            c.enginePreparation.makeBackend = { _ in core }
            let display = PictureDisplay()
            display.bind(c)
            let trace = await FirstPictureEvents.observing(core)
            let entered = AsyncStream<Void>.makeStream(), proceed = AsyncStream<Void>.makeStream()
            c.beforeFirstFrameWait = { _, _ in
                entered.continuation.yield(()); entered.continuation.finish()
                var wait = proceed.stream.makeAsyncIterator(); _ = await wait.next()
            }
            defer { proceed.continuation.finish(); c.beforeFirstFrameWait = nil }
            let film = try await FirstPictureSamples.shortFilm(in: folder, frames: 60)
            let marked = nextNativeMark(c)
            try await c.open(.init(source: .url(film), autoplay: true, startTime: 2.2, enginePreference: .mpv))
            try await firstPictureNext(entered)
            let ended = try await trace.next { $0.state == .ended }
            try #require(await pictureReaches { c.model.phase == .ended })
            try #require(!c.firstFramePresented, "C15 clock must remain unmarked after the short first pass")
            c.play()
            try await firstPictureNext(marked)
            let replayed = await core.playbackSnapshot()
            #expect(replayed.generation == ended.generation && replayed.position >= 1)
            #expect(c.firstFramePresented && !c.firstFrameCoverIsVisible)
            #expect(display.deadlines.isEmpty, "C15 clock replay cannot use a native draw deadline")
            await trace.stop(core)
        }
    }
}
