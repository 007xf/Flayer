import AVFoundation
import Foundation
import Testing
@testable import Flayer

@MainActor private final class AudioCompletionFixture {
    var generation = 1
    var item: NSObject? = NSObject()
    var events: [String] = []
    let job = ClassicExternalAudioJob()
    var held: CheckedContinuation<Void, Never>?
    var observer: CheckedContinuation<Void, Never>?

    func start(_ name: String, hold: Bool = false, fail: Bool = false) -> Task<Void, Never>? {
        job.load(generation: { self.generation }, item: { self.item }, prepare: {
            if hold { await withCheckedContinuation { self.held = $0; self.observer?.resume(); self.observer = nil } }
            if fail { throw CocoaError(.fileReadUnknown) }
            return name
        }, install: { self.events.append($0) }, failed: { _ in self.events.append("failure") })
    }

    func started() async {
        if held == nil { await withCheckedContinuation { observer = $0 } }
    }
    func finish() { held?.resume(); held = nil }
}

@MainActor @Suite struct ClassicExternalAudioJobTests {
    @Test func changedItemInSameGenerationRejectsOldSuccessAndFailure() async throws {
        for fail in [false, true] {
            let f = AudioCompletionFixture()
            let t = try #require(f.start("stale", hold: true, fail: fail))
            await f.started()
            f.item = NSObject()
            f.finish(); await t.value
            #expect(f.events.isEmpty)
        }
    }

    @Test func ABAWithSameItemCannotReinstallOldComposition() async throws {
        let f = AudioCompletionFixture(), originalItem = f.item
        let t = try #require(f.start("old", hold: true))
        await f.started(); f.item = NSObject(); f.generation += 1
        f.item = originalItem; f.generation += 1; f.finish()
        await t.value
        #expect(f.events.isEmpty)
    }

    @Test func overlappingPicksUseNewestEvenForSameItemAndGeneration() async throws {
        let f = AudioCompletionFixture()
        let old = try #require(f.start("first", hold: true))
        await f.started()
        let newest = try #require(f.start("second"))
        await newest.value
        f.finish(); await old.value
        #expect(f.events == ["second"])
    }

    @Test func cancellationDoesNotShowErrorButCurrentFailureDoes() async throws {
        let f = AudioCompletionFixture()
        let t = try #require(f.start("unused", hold: true, fail: true))
        await f.started(); f.job.cancel(); f.finish(); await t.value
        #expect(f.events.isEmpty)
        let failed = try #require(f.start("bad", fail: true))
        await failed.value
        #expect(f.events == ["failure"])
        f.item = nil
        #expect(f.start("no media") == nil)
    }

    private func syntheticWave(seconds: Int = 1) throws -> URL {
        let wav = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString).appendingPathExtension("wav")
        var bytes = Data()
        func put<T: FixedWidthInteger>(_ value: T) {
            var le = value.littleEndian
            withUnsafeBytes(of: &le) { bytes.append(contentsOf: $0) }
        }
        let samples = 8000 * seconds
        bytes.append(contentsOf: "RIFF".utf8); put(UInt32(36 + samples * 2))
        bytes.append(contentsOf: "WAVEfmt ".utf8); put(UInt32(16)); put(UInt16(1)); put(UInt16(1))
        put(UInt32(8000)); put(UInt32(16000)); put(UInt16(2)); put(UInt16(16))
        bytes.append(contentsOf: "data".utf8); put(UInt32(samples * 2)); bytes.append(Data(count: samples * 2))
        try bytes.write(to: wav)
        return wav
    }

    private func eventually(_ condition: () -> Bool) async throws {
        for _ in 0..<500 { if condition() { return }; try await Task.sleep(nanoseconds: 10_000_000) }
        throw MPVBackendError.timedOut
    }

    @Test func syntheticLocalAudioBuildsAUsableComposition() async throws {
        let wav = try syntheticWave(); defer { try? FileManager.default.removeItem(at: wav) }
        let asset = try await ClassicExternalAudioJob.composition(video: AVURLAsset(url: wav), audioURL: wav)
        let output = try #require(asset)
        let tracks = try await output.loadTracks(withMediaType: .audio)
        let duration = try await output.load(.duration)
        #expect(tracks.count == 1)
        #expect(abs(duration.seconds - 1) < 0.02)
    }

    @Test func realReplacementPreservesPausedPositionAndMovesEOFWithoutOpeningHistoryAgain() async throws {
        let wav = try syntheticWave(seconds: 6); defer { try? FileManager.default.removeItem(at: wav) }
        let engine = PlaybackEngine(); defer { engine.unload() }; engine.muted = true
        var opened = 0, ended = 0
        engine.onItemReady = { _ in opened += 1 }; engine.onEnded = { ended += 1 }
        var source = MediaSource(url: wav, kind: .file); source.startPosition = 2
        await engine.load(source, autoplay: false)
        try await eventually { opened == 1 && engine.isReadyForPlayback }
        let original = try #require(engine.player.currentItem), gen = engine.loadGeneration
        engine.setABRepeat(start: 1, end: 4)
        let oldBoundary = try #require(engine.makeLoopBoundaryTick())
        let asset = try #require(try await ClassicExternalAudioJob.composition(video: original.asset, audioURL: wav))
        let replacement = AVPlayerItem(asset: asset)
        #expect(engine.replaceExternalAudioItem(replacement, replacing: original))
        #expect(!engine.replaceExternalAudioItem(AVPlayerItem(asset: asset), replacing: original))
        try await eventually { engine.isReadyForPlayback && abs(replacement.currentTime().seconds - 2) < 0.12 }
        #expect(engine.loadGeneration == gen && opened == 1 && engine.player.rate == 0 && engine.state == .paused)
        #expect(!oldBoundary(4.5)); #expect(engine.makeLoopBoundaryTick() != nil)
        NotificationCenter.default.post(name: .AVPlayerItemDidPlayToEndTime, object: original)
        NotificationCenter.default.post(name: .AVPlayerItemDidPlayToEndTime, object: replacement)
        try await eventually { ended == 1 }
        #expect(engine.state == .ended && opened == 1)
    }
}
