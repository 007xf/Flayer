import AppKit
import Foundation
import Observation
import os
import Testing
@testable import Flayer

@MainActor
@Suite(.serialized, .timeLimit(.minutes(2)))
struct PlaybackCoordinatorPreparationFirstPictureMeterTests {
    enum Route: String, CaseIterable, Sendable { case mounted, byteCache }

    private final class Time: Sendable {
        private let value = OSAllocatedUnfairLock(initialState: 100.0)
        func now() -> TimeInterval { value.withLock { $0 } }
        func set(_ next: TimeInterval) { value.withLock { $0 = next } }
    }
    @MainActor private final class Beat {
        private(set) var calls = 0
        private(set) var signal: AsyncStream<Void>.Continuation?
        func sleep() async throws {
            let gate = AsyncStream<Void>.makeStream()
            calls += 1
            let call = calls
            signal = gate.continuation
            defer { if calls == call { signal = nil } }
            for await _ in gate.stream {}
            try Task.checkCancellation()
        }

        func observe(_ condition: () -> Bool) async -> Bool {
            let deadline = ContinuousClock.now + .seconds(4)
            while !condition(), ContinuousClock.now < deadline { await Task.yield() }
            return condition()
        }
        func tick(_ state: PlaybackBufferState) async throws {
            try #require(await observe { signal != nil }, "the actual coordinator read beat asked to sleep")
            let before = calls
            signal?.finish()
            try #require(await observe { calls > before || !state.readBeatIsRunning },
                         "the heartbeat processed the test clock tick")
        }
    }

    /// Exact raw-video prefix of the same size as the native FIFO fixture,
    /// returned through the actual byte-cache proxy. The injected origin's
    /// range readers receive no more than a sub-frame until release().
    private final class PrefixSource: Sendable {
        private struct GateState: Sendable {
            var released = false
            var waiters: [AsyncStream<Void>.Continuation] = []
        }
        private let gate = OSAllocatedUnfairLock(initialState: GateState())
        private let requested = OSAllocatedUnfairLock(initialState: 0)
        private let prefix = 128 << 10
        private let payload = Data(repeating: 128, count: 640 * 480 * 3 / 2 * 4)
        var size: Int64 { Int64(payload.count) }
        var blockedReads: Int { requested.withLock { $0 } }
        func release() {
            let waiting = gate.withLock { state in
                state.released = true
                let values = state.waiters
                state.waiters.removeAll()
                return values
            }
            waiting.forEach { $0.finish() }
        }

        func exchange(_ request: URLRequest) throws -> RemoteCacheHTTPExchange {
            let target = try #require(request.url)
            let range = try #require(request.value(forHTTPHeaderField: "Range"))
            let parts = range.dropFirst(6).split(separator: "-", omittingEmptySubsequences: false)
            let start = try #require(Int(parts[0]))
            let end = (parts.count > 1 && !parts[1].isEmpty) ? min(payload.count, (Int(parts[1]) ?? payload.count - 1) + 1) : payload.count
            let response = try #require(HTTPURLResponse(url: target, statusCode: 206, httpVersion: nil, headerFields: [
                "Content-Range": "bytes \(start)-\(end - 1)/\(payload.count)",
                "Content-Length": "\(end - start)", "ETag": "\"idle2-raw\"",
                "Accept-Ranges": "bytes"
            ]))
            let cursor = OSAllocatedUnfairLock(initialState: start)
            let closed = OSAllocatedUnfairLock(initialState: false)
            let delivery = AsyncStream<Void>.makeStream()
            let ready = gate.withLock { state in
                if state.released { return true }
                state.waiters.append(delivery.continuation); return false
            }
            if ready { delivery.continuation.finish() }
            return RemoteCacheHTTPExchange(response: response, next: { [self] in
                let position = cursor.withLock { $0 }
                guard position < end else { return nil }
                if position >= prefix {
                    requested.withLock { $0 += 1 }
                    for await _ in delivery.stream {}
                    try Task.checkCancellation()
                    if closed.withLock({ $0 }) { throw CancellationError() }
                }
                let limit = position < prefix ? min(end, prefix) : end
                let high = min(limit, position + (128 << 10))
                cursor.withLock { $0 = high }
                return payload.subdata(in: position..<high)
            }, cancel: {
                closed.withLock { $0 = true }; delivery.continuation.finish()
            })
        }
    }

    /// Preserve the real native load's identity, track list, and other facts.
    /// Only the reported loading/playing distinction, media-clock position and
    /// cache telemetry are controlled: these are the state transitions in the
    /// defect reproduction, not fabricated first-picture notifications.
    private func sample(_ s: MPVPlaybackSnapshot, state: MPVPlaybackSnapshot.State,
                        raw: Double? = 4096, forward: Int64? = 0, position: Double = 0,
                        canMeasure: Bool = false, revision: UInt64? = nil) -> MPVPlaybackSnapshot {
        var result = MPVPlaybackSnapshot(state: state, generation: s.generation, title: s.title,
            position: position, duration: s.duration, seekable: s.seekable, buffering: false,
            volume: s.volume, rate: s.rate, width: s.width, height: s.height,
            tracks: s.tracks, chapters: s.chapters, error: nil, renderer: s.renderer,
            nativeIdle: false, muted: s.muted, cacheBufferingPercent: nil, cacheSeconds: forward.map { _ in 0 },
            downloadBytesPerSecond: raw, bufferedRanges: s.bufferedRanges, hardwareDecoder: s.hardwareDecoder,
            videoCodec: s.videoCodec, videoProfile: s.videoProfile, bitDepth: s.bitDepth,
            colorPrimaries: s.colorPrimaries, transferFunction: s.transferFunction,
            audioCodec: s.audioCodec, audioChannels: s.audioChannels, audioSampleRate: s.audioSampleRate,
            subtitleDelay: s.subtitleDelay, audioDelay: s.audioDelay, abLoopStart: s.abLoopStart, abLoopEnd: s.abLoopEnd,
            chapterIndex: s.chapterIndex, secondarySubtitleID: s.secondarySubtitleID, displayFPS: s.displayFPS,
            containerFPS: s.containerFPS, droppedFrames: s.droppedFrames, decoderDroppedFrames: s.decoderDroppedFrames,
            avSyncSeconds: s.avSyncSeconds, videoBitrate: s.videoBitrate, audioBitrate: s.audioBitrate,
            forwardCacheBytes: forward, rawInputBytesPerSecond: raw, fileSizeBytes: s.fileSizeBytes, cacheEOF: false)
        result.pictureClockCanMeasure = canMeasure
        result.pictureClockRevision = revision ?? s.pictureClockRevision
        result.displaySize = s.displaySize
        return result
    }

    @Test(arguments: Route.allCases)
    func openingAndPlayingBeforeAnyPictureUseTheSameReadBeat(_ route: Route) async throws {
        let folder = try ArtworkTestSupport.scratchFolder("idle2-first-meter").resolvingSymlinksInPath()
        defer { try? FileManager.default.removeItem(at: folder) }
        let display = PictureDisplay(), time = Time(), beat = Beat()
        _ = NSApplication.shared
        var settings = PlaybackCoordinatorConfiguration(defaultEngine: .mpv, softwareRendering: false,
                                                        audioEnabled: false, hardwareDecoding: false, persistHistory: false)
        settings.similarFiles = .selected; settings.mpvEDROutput = false; settings.videoQuality = .balanced
        let c = PlaybackCoordinator(configuration: settings,
                                    playlist: PlaylistStore(fileURL: folder.appendingPathComponent("list.json"), persistHistory: false),
                                    library: MediaLibrary(databaseURL: folder.appendingPathComponent("lib.sqlite")),
                                    installsCommandRuntime: false)
        c.videoView.setFrameSize(.init(width: 96, height: 64))
        display.bind(c)
        let s = c.bufferStatus
        s.useClock { time.now() }
        s.readBeatSleep = { try await beat.sleep() }
        let core = try await FirstPictureSamples.core(software: false)
        c.enginePreparation.makeBackend = { _ in core }
        let trace = await FirstPictureEvents.observing(core)
        let fifo: FirstPictureFIFO?
        let source = PrefixSource()
        // No actual upstream address. The fake server is a local fail-closed
        // control; if the native player falls back to it, the test cannot pass.
        let origin = try LoopbackHTTPServer { _ in .notFound }
        defer { origin.stop(); source.release() }
        let url: URL
        if route == .mounted {
            let input = try await FirstPictureFIFO.make(in: folder)
            fifo = input
            try await input.configure(core)
            url = input.url
            c.readMeterMounts = { [.init(mountPoint: folder, fileSystemType: "smbfs")] }
        } else {
            fifo = nil
            let upstream = try await origin.start().appendingPathComponent("时轨之门.mkv")
            let stable = URL(string: "https://media.invalid/时轨之门.mkv")!
            c.drives = CacheDrive(stable: stable, target: upstream, version: .init(size: source.size, etag: "\"idle2-raw\""),
                                  includesAuthorization: false)
            c.remoteCache = RemoteMediaCache(root: folder.appendingPathComponent("cache"), capacity: 8 << 20,
                                             blockSize: 64 << 10, minimumFreeSpace: 0, freeSpace: { _ in 1 << 30 },
                                             clock: { time.now() }, transport: .init(send: { try source.exchange($0) }))
            for (name, value) in [("demuxer", "rawvideo"), ("demuxer-rawvideo-w", "640"), ("demuxer-rawvideo-h", "480"),
                                  ("demuxer-rawvideo-mp-format", "yuv420p"), ("demuxer-rawvideo-fps", "5")] {
                try await core.setProperty(name, string: value)
            }
            url = stable
        }
        let opening = Task { try await c.open(.init(source: .url(url), autoplay: true, enginePreference: .mpv)) }
        defer { opening.cancel(); fifo?.close() }
        do {
            print("idle2 C \(route) awaiting selected video + pending native picture waiter")
            _ = try await trace.next { $0.acceptedFileLoaded && $0.hasSelectedVideo && !$0.restartSeen && $0.waiterID != nil }
            print("idle2 C \(route) native picture waiter reached; awaiting open completion")
            try await opening.value
            try #require(!c.firstFramePresented && c.mpv === core && s.usesRemoteCache == (route == .byteCache))
            if route == .byteCache {
                try #require(c.remoteCacheRoute != nil && c.remoteCacheFetcher != nil && source.blockedReads > 0)
                #expect(origin.requests.isEmpty, "only the injected cache origin was used")
            }
            let original = await core.playbackSnapshot()
            let loading = sample(original, state: .loading), playing = sample(original, state: .playing)
            c.applyMPV(loading)
            try #require(s.readBeatIsRunning)
            time.set(101.25)
            try await beat.tick(s)
            #expect(s.secondsWithoutData() == 1.25, "the opening meter has the real demand/witness timestamp")
            let before = s.waitingForDataSince
            c.applyMPV(playing)
            print("idle2 C \(route) entering playing before picture: beat=\(s.readBeatIsRunning) wait=\(String(describing: s.secondsWithoutData()))")
            #expect(s.readBeatIsRunning && s.waitingForDataSince == before)
            time.set(129)
            if s.readBeatIsRunning { try await beat.tick(s) }
            print("idle2 C \(route) 29-second gap: beat=\(s.readBeatIsRunning) rate=\(String(describing: s.readBytesPerSecond)) wait=\(String(describing: s.secondsWithoutData()))")
            #expect(!c.firstFramePresented && !s.isBuffering && s.readBeatIsRunning)
            #expect(s.readBytesPerSecond == (route == .byteCache ? 0 : nil))
            #expect(s.waitingForDataSince == 100 && s.secondsWithoutData() == 29)

            // No native message can run between these statements. A user's
            // deliberate pause must immediately hide the outstanding opening
            // wait, even if the blocked demuxer cannot publish another state.
            c.pause()
            #expect(!s.readBeatIsRunning && s.readBytesPerSecond == nil &&
                    s.waitingForDataSince == nil && s.secondsWithoutData() == nil)
            c.play()
            #expect(s.readBeatIsRunning && s.secondsWithoutData() == nil,
                    "resume owns a fresh waiting interval, not the previous pause")

            fifo?.releaseFrames(); source.release()
            _ = try await trace.next { $0.hasSelectedVideo && $0.restartSeen }
            let alarm = try await display.deadline()
            try #require(!c.firstFramePresented && !alarm.cancelled)
            // Native picture is now held, but the display mark has not happened.
            // Let the received bytes age out; install a last no-telemetry
            // snapshot from this same generation so only the opening owns a beat.
            time.set(135)
            c.applyMPV(sample(original, state: .playing, raw: nil, forward: nil))
            if s.readBeatIsRunning { try await beat.tick(s) }
            c.applyMPV(sample(original, state: .playing, raw: nil, forward: nil))
            #expect(s.readBeatIsRunning, "with nothing shown yet the opening itself owns the beat")
            let markBeat = OSAllocatedUnfairLock(initialState: Bool?.none)
            withObservationTracking { _ = c.firstFrame.generation } onChange: {
                // The mark is published on main. Observe synchronously, before
                // any later native snapshot could hide a missing retirement.
                let running = MainActor.assumeIsolated { s.readBeatIsRunning }
                markBeat.withLock { $0 = running }
            }
            display.clock.advance(3_000_000_000); alarm.deliver()
            try #require(await pictureReaches { c.firstFramePresented })
            print("idle2 C \(route) display mark: beat at mark=\(String(describing: markBeat.withLock { $0 })) beat after=\(s.readBeatIsRunning)")
            #expect(markBeat.withLock { $0 } == false, "the presentation callback must retire the opening beat itself")
            #expect(!s.readBeatIsRunning && s.waitingForDataSince == nil && s.secondsWithoutData() == nil)

            // The next open is deliberately paused. A loading/playing callback
            // from the old native identity must not re-arm the new meter.
            fifo?.close()
            try await core.setProperty("demuxer", string: "")
            let next = try MPVBackendIdleReleaseTests.film(in: folder, name: "星环战记")
            c.readMeterMounts = { [.init(mountPoint: folder, fileSystemType: "nfs")] }
            let beforePausedOpen = beat.calls
            try await c.open(.init(source: .url(next), autoplay: false, enginePreference: .mpv))
            #expect(beat.calls == beforePausedOpen, "an opening requested paused must not start a heartbeat before its native snapshot")
            let paused = await core.playbackSnapshot()
            try #require(paused.generation != original.generation && paused.state == .paused)
            c.applyMPV(sample(paused, state: .paused))
            try #require(!c.firstFramePresented, "next open's native picture delivery is still withheld")
            // The native engine may still emit loading after a start-paused
            // request. Do not turn that intentional pause into a network wait.
            c.applyMPV(sample(paused, state: .loading))
            #expect(s.generation == c.generation && !s.readBeatIsRunning)
            #expect(s.readBytesPerSecond == nil && s.waitingForDataSince == nil && s.secondsWithoutData() == nil)
            c.applyMPV(sample(paused, state: .paused))
            #expect(s.generation == c.generation && !s.readBeatIsRunning)
            #expect(s.readBytesPerSecond == nil && s.waitingForDataSince == nil && s.secondsWithoutData() == nil)
            c.applyMPV(loading)
            c.applyMPV(playing)
            #expect(s.generation == c.generation && !s.readBeatIsRunning)
            #expect(s.readBytesPerSecond == nil && s.waitingForDataSince == nil && s.secondsWithoutData() == nil)
        } catch {
            source.release(); fifo?.close()
            opening.cancel()
            let result = await opening.result
            print("idle2 C \(route) cleanup, native=\(String(describing: trace.latest)), open=\(result)")
            await trace.stop(core); await c.shutdown(); c.library.close(); throw error
        }
        await trace.stop(core); await c.shutdown(); c.library.close()
    }

    @Test func soundOnlyEndsTheOpeningMeterOnMediaClockEvidence() async throws {
        let folder = try ArtworkTestSupport.scratchFolder("idle2-audio-meter").resolvingSymlinksInPath()
        defer { try? FileManager.default.removeItem(at: folder) }
        _ = NSApplication.shared
        var settings = PlaybackCoordinatorConfiguration(defaultEngine: .mpv, softwareRendering: true,
                                                        audioEnabled: false, hardwareDecoding: false, persistHistory: false)
        settings.similarFiles = .selected; settings.mpvEDROutput = false; settings.videoQuality = .balanced
        let c = PlaybackCoordinator(configuration: settings,
                                    playlist: PlaylistStore(fileURL: folder.appendingPathComponent("list.json"), persistHistory: false),
                                    library: MediaLibrary(databaseURL: folder.appendingPathComponent("lib.sqlite")),
                                    installsCommandRuntime: false)
        let audio = folder.appendingPathComponent("晴空物语.wav")
        try Data(SurroundFixtures.wav(channels: 1, rate: 16_000,
                                      data: Array(repeating: UInt8(0), count: 30 * 16_000 * 2))).write(to: audio)
        c.readMeterMounts = { [.init(mountPoint: folder, fileSystemType: "webdav")] }
        let time = Time(), beat = Beat(), s = c.bufferStatus
        s.useClock { time.now() }; s.readBeatSleep = { try await beat.sleep() }
        let entered = AsyncStream<Void>.makeStream(), blocked = AsyncStream<Void>.makeStream()
        c.beforeFirstFrameWait = { _, _ in
            entered.continuation.yield(()); entered.continuation.finish()
            for await _ in blocked.stream {}
        }
        defer { blocked.continuation.finish(); c.beforeFirstFrameWait = nil }
        do {
            try await c.open(.init(source: .url(audio), autoplay: true, enginePreference: .mpv))
            // The genuine native noVideo result may normally finish immediately.
            // Hold only its delivery, so the coordinator also exercises the
            // independently valid, continuous media-clock route.
            _ = try await firstPictureNext(entered)
            let core = try #require(c.mpv)
            let snap = await core.playbackSnapshot()
            try #require(snap.tracks.contains { $0.kind == "audio" && $0.selected } && !snap.tracks.contains { $0.kind == "video" && $0.selected })
            try #require(!c.firstFramePresented)
            let revision = snap.pictureClockRevision &+ 100
            c.applyMPV(sample(snap, state: .loading, raw: 0))
            time.set(129)
            c.applyMPV(sample(snap, state: .playing, raw: 0, position: 0, canMeasure: true, revision: revision))
            #expect(!c.firstFramePresented && s.readBeatIsRunning && s.secondsWithoutData() != nil)
            var beatAtClockMark: Bool?
            c.firstFrameClockObserver = { _, _ in
                if c.firstFramePresented { beatAtClockMark = s.readBeatIsRunning }
            }
            c.applyMPV(sample(snap, state: .playing, raw: 0, position: 1.25, canMeasure: true, revision: revision))
            c.firstFrameClockObserver = nil
            print("idle2 C sound clock: presented=\(c.firstFramePresented) beat during mark=\(String(describing: beatAtClockMark))")
            #expect(c.firstFramePresented && beatAtClockMark == false)
            #expect(!s.readBeatIsRunning && s.waitingForDataSince == nil && s.secondsWithoutData() == nil)
        } catch { blocked.continuation.finish(); await c.shutdown(); c.library.close(); throw error }
        blocked.continuation.finish(); await c.shutdown(); c.library.close()
    }
}
