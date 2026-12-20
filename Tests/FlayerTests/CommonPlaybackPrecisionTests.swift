import AVFoundation
import Foundation
import Testing
@testable import Flayer

@MainActor @Suite("Common backend AV precision", .serialized)
struct CommonPlaybackPrecisionTests {
    private func wave(_ folder: URL, _ name: String = "synthetic.wav") throws -> URL {
        let samples = 8_000 * 12
        var data = Data()
        func number<T: FixedWidthInteger>(_ n: T) { var v = n.littleEndian; withUnsafeBytes(of: &v) { data.append(contentsOf: $0) } }
        data.append(contentsOf: "RIFF".utf8); number(UInt32(36 + samples*2)); data.append(contentsOf: "WAVEfmt ".utf8)
        number(UInt32(16)); number(UInt16(1)); number(UInt16(1)); number(UInt32(8000)); number(UInt32(16000))
        number(UInt16(2)); number(UInt16(16)); data.append(contentsOf: "data".utf8); number(UInt32(samples*2))
        data.append(Data(repeating: 0, count: samples * 2))
        let url = folder.appendingPathComponent(name); try data.write(to: url); return url
    }
    private func eventually(_ f: () -> Bool) async throws {
        for _ in 0..<500 { if f() { return }; try await Task.sleep(nanoseconds: 10_000_000) }
        throw MPVBackendError.timedOut
    }

    @Test func localResumeWaitsForItemAndLatestSeekAndRespectsPauseAndReplacement() async throws {
        let dir = try AudioTestSupport.makeFolder(); defer { try? FileManager.default.removeItem(at: dir) }
        let url = try wave(dir), other = try wave(dir, "other.wav")
        let engine = PlaybackEngine(); defer { engine.unload() }; engine.muted = true
        var calls: [Double] = [], ready: [URL] = []
        var completions: [@Sendable (Bool) -> Void] = []
        engine.initialSeekPerformer = { t, _, completion in calls.append(t.seconds); completions.append(completion) }
        engine.onItemReady = { ready.append($0.url) }
        var source = MediaSource(url: url, kind: .file); source.startPosition = 7
        await engine.load(source, autoplay: true)
        try await eventually { calls == [7] }
        #expect(engine.player.rate == 0 && ready.isEmpty && engine.hasPendingInitialSeek)
        // Explicit transport intent replaces the opening seek. The older completion must not clear its hold.
        engine.seek(to: 3); try await eventually { calls == [7, 3] }
        completions[0](true); await Task.yield()
        #expect(engine.hasPendingInitialSeek && ready.isEmpty && engine.player.rate == 0)
        engine.pause(); completions[1](true)
        try await eventually { ready == [url] }
        #expect(!engine.hasPendingInitialSeek && engine.player.rate == 0)
        await engine.load(source, autoplay: true)
        try await eventually { calls.count == 3 }
        var replacement = MediaSource(url: other, kind: .file); replacement.startPosition = 2
        await engine.load(replacement, autoplay: false)
        try await eventually { calls.count == 4 }
        completions[2](true); await Task.yield()
        #expect(engine.hasPendingInitialSeek && ready == [url] && engine.player.rate == 0)
        completions[3](true)
        try await eventually { ready == [url,other] }
    }

    @Test func realLocalSeekCompletesAtSevenSecondsBeforeReady() async throws {
        let dir = try AudioTestSupport.makeFolder(); defer { try? FileManager.default.removeItem(at: dir) }
        let url = try wave(dir), engine = PlaybackEngine(); defer { engine.unload() }; engine.muted = true
        var readyAt: Double?
        engine.onItemReady = { _ in readyAt = engine.player.currentTime().seconds }
        var source = MediaSource(url: url, kind: .file); source.startPosition = 7
        await engine.load(source, autoplay: false)
        try await eventually { readyAt != nil }
        let actual = try #require(readyAt); #expect(abs(actual - 7) <= 0.1 && engine.player.rate == 0)
    }

    @Test func abortedOpeningSeekDoesNotPretendReadyAndCanRetry() async throws {
        let dir = try AudioTestSupport.makeFolder(); defer { try? FileManager.default.removeItem(at: dir) }
        let url = try wave(dir), engine = PlaybackEngine()
        defer { engine.unload() }; engine.muted = true
        var completions: [@Sendable (Bool) -> Void] = [], ready = 0
        engine.initialSeekPerformer = { _, _, completion in completions.append(completion) }
        engine.onItemReady = { _ in ready += 1 }
        var source = MediaSource(url: url, kind: .file); source.startPosition = 7
        await engine.load(source, autoplay: true)
        try await eventually { completions.count == 1 }; completions[0](false)
        try await eventually { engine.state == .paused }
        #expect(ready == 0 && engine.player.rate == 0 && engine.hasPendingInitialSeek)
        engine.play(); try await eventually { completions.count == 2 }
        engine.pause(); completions[1](true); try await eventually { ready == 1 }
    }

    @Test func oldLoopTicksCannotSeekANewRangeOrNewItem() async throws {
        let dir = try AudioTestSupport.makeFolder(); defer { try? FileManager.default.removeItem(at: dir) }
        let engine = PlaybackEngine(), first = try wave(dir), second = try wave(dir,"second.wav")
        defer { engine.unload() }; engine.muted = true
        await engine.load(.init(url: first, kind: .file), autoplay: false)
        try await eventually { engine.isReadyForPlayback }
        engine.setABRepeat(start: 1, end: 2)
        let old = try #require(engine.makeLoopBoundaryTick())
        engine.setABRepeat(start: 3, end: 4)
        let current = try #require(engine.makeLoopBoundaryTick())
        #expect(!old(10)); #expect(!current(3)); #expect(current(5)); #expect(!current(5))
        engine.clearABRepeat(); #expect(!current(5))
        await engine.load(.init(url: second, kind: .file), autoplay: false)
        try await eventually { engine.isReadyForPlayback }; #expect(!old(11))
    }

    @Test func subtitleIntervalSearchMatchesExhaustiveStableHalfOpenReference() {
        let controller = SubtitleController()
        var fixtures = [SubtitleCue(start: 0, end: 60, text: "long")]
        for i in 1...32 { fixtures.append(SubtitleCue(start: Double(i)/4, end: Double(i)/4+0.25, text: "short-\(i)")) }
        fixtures.append(.init(start: 4, end: 4.25, text: "later tie"))
        fixtures.append(.init(start: 64, end: 66, text: "next"))
        controller.replaceCues(fixtures)
        for n in (0...544).reversed() {
            let time = Double(n)/8
            let reference = controller.cues.last { $0.contains(time) }
            #expect(controller.rawCue(at: time)?.text == reference?.text)
        }
        #expect(controller.rawCue(at: 4)?.text == "later tie")
        #expect(controller.rawCue(at: 20)?.text == "long")
        #expect(controller.rawCue(at: 60) == nil)
        controller.setDelay(-1); #expect(controller.cue(at: 63)?.text == "next")
        controller.unload(); #expect(controller.rawCue(at: 0) == nil)
    }

    @Test func renderAttributionRejectsSkipFailureZeroSizeAndContendingOffscreen() {
        let signal = MPVDisplayAttribution()
        var n: Int64 = 3
        func draw(_ w: Int = 12, _ h: Int = 12, _ call: () -> Int32) -> Bool {
            signal.display(width: w, height: h, revision: {n}, render: call)
        }
        #expect(!draw { 0 }); #expect(!draw { -1 }); #expect(!draw(0,0) { 0 })
        #expect(draw { n += 1; return 0 })
        #expect(!draw { signal.isolatedOffscreen { n += 1 }; return 0 })
        let outstanding = signal.begin()
        #expect(!draw { n += 1; return 0 }); _ = signal.end(outstanding)
        #expect(draw { n += 1; return 0 })
    }

    @Test func failedAudioEditDoesNotClobberNewerEditAndResetInvalidatesOldResult() async throws {
        let dir = try AudioTestSupport.makeFolder(); defer { try? FileManager.default.removeItem(at: dir) }
        let harness = try AudioCoordinatorHarness(folder: dir), c = harness.coordinator
        defer { harness.close() }
        var release: CheckedContinuation<Void, Never>?, writes: [String] = []
        c.scriptedAudioFilterWrite = { text in
            writes.append(text)
            if writes.count == 1 { await withCheckedContinuation { release = $0 }; throw MPVBackendError.operation("fixture") }
        }
        let first = Task { try await c.setAudioInstance(.eq, graph: "volume=1dB") }
        try await eventually { release != nil }
        let next = Task { try await c.setAudioInstance(.eq, graph: "volume=2dB") }
        await Task.yield()
        #expect(c.audioChain[.eq] == nil)
        release?.resume(); release = nil
        await #expect(throws: MPVBackendError.self) { try await first.value }
        try await next.value
        #expect(c.audioChain[.eq]?.graph == "volume=2dB")
        #expect(writes.count == 2 && writes[1].contains("2dB"))
        c.scriptedAudioFilterWrite = { _ in await withCheckedContinuation { release = $0 } }
        let late = Task { try await c.setAudioInstance(.dev, graph: "anull") }
        try await eventually { release != nil }
        c.clearAudioInstancesInMemory(); release?.resume()
        await #expect(throws: CancellationError.self) { try await late.value }
        #expect(c.audioChain.ordered.isEmpty)
        c.scriptedAudioFilterWrite = nil; await c.shutdown()
    }

    @Test func immediateNativeACKsLeaveNoLiveDeadlineWaiters() async throws {
        actor Clock {
            var starts = 0, ends = 0
            func sleep() async throws {
                starts += 1; defer { ends += 1 }
                try await Task.sleep(nanoseconds: 60_000_000_000)
            }
            func isDrained() -> Bool { starts > 0 && starts == ends }
        }
        let clock = Clock(), core = try MPVBackend(configuration: .init(audioEnabled: false, frameWidth:32, frameHeight:32))
        await core.setCommandDeadlineSleep { try await clock.sleep() }
        do {
            for _ in 0..<100 { try await core.performCommand(["ignore"]) }
            let count = await core.outstandingCommandDeadlines
            #expect(count == 0)
            for _ in 0..<100 { if await clock.isDrained() { break }; try await Task.sleep(nanoseconds: 3_000_000) }
            #expect(await clock.isDrained())
            await core.close()
        } catch { await core.close(); throw error }
    }

    @Test func twentySegmentsOnOneSourceProbeOncePerOpenNotPerSegment() async throws {
        let dir = try AudioTestSupport.makeFolder(); defer { try? FileManager.default.removeItem(at: dir) }
        let url = try wave(dir), other = try wave(dir, "other.wav"), harness = try AudioCoordinatorHarness(folder: dir)
        let c = harness.coordinator; defer { harness.close() }
        let real = c.timeline.durationProbe
        var counts: [URL:Int] = [:]
        c.timeline.durationProbe = { probe, source in counts[source, default: 0] += 1; return try await real(probe,source) }
        let segments = (0..<20).map { PlaybackTimelineSegment(source: url,start: Double($0)/10,duration: 0.2) }
        do {
            let timeline = try await c.timeline.open(segments, autoplay: false)
            #expect(abs(timeline.duration-4) < 0.000001 && timeline.segments.count == 20)
            #expect(counts == [url:1])
            _ = try await c.timeline.open([segments[0], .init(source: other, duration:0.2)], autoplay:false)
            #expect(counts == [url:2,other:1])
            await #expect(throws: FlayerError.self) { try await c.timeline.open([segments[0], .init(source:url,start:30)], autoplay:false) }
            #expect(counts == [url:3,other:1])
            await c.shutdown()
        } catch { await c.shutdown(); throw error }
    }
}
