import Foundation
import Testing
@testable import Flayer

@Suite("Playback buffer telemetry and buffer-ahead", .serialized, .timeLimit(.minutes(2)))
struct PlaybackBufferStateTests {
    private static let mib: Double = 1_048_576
    private static let hasLibMPV = MPVBackend.defaultLibraryCandidates.contains { FileManager.default.fileExists(atPath: $0) }
    private static let hasFFmpeg = ArtworkTestSupport.ffmpeg != nil

    @Test @MainActor func telemetryComputesBitrateRollingReadRateAndEstimatedWait() {
        var now: TimeInterval = 100
        let state = PlaybackBufferState(clock: { now })
        state.begin(generation: 1, fileSizeBytes: 37_000_000, durationSeconds: 8,
                    usesRemoteCache: true, isPersistentCache: true)
        // 37 MB over 8 s = 37 Mbit/s = 4.625 MB/s.
        #expect(state.estimatedBitrateBitsPerSecond == 37_000_000)
        #expect(state.estimatedBytesPerSecond == 4_625_000)
        #expect(!state.isBitrateFromRealtimeStreams)

        // Feed mpv telemetry + upstream speed over 12 seconds so the 10-second rolling window prunes old samples.
        state.updateMPV(generation: 1, forwardBytes: 10_000_000, cacheSeconds: 2.0,
                        rawInputBytesPerSecond: 100_000_000, cacheSpeedBytesPerSecond: 100_000_000,
                        fileSizeBytes: 37_000_000, durationSeconds: 8,
                        videoBitrate: 35_000_000, audioBitrate: 1_500_000,
                        isBuffering: false, cacheEOF: false)
        state.updateRemoteCache(generation: 1, upstreamBytesPerSecond: 8_000_000, leadBytes: 4_625_000)
        #expect(state.readBytesPerSecond == 8_000_000)
        #expect(state.totalForwardBufferedBytes == 14_625_000)
        #expect(abs((state.totalBufferedSeconds ?? 0) - 3.0) < 0.01)
        #expect(!state.isReadBelowBitrate)

        // Advance past the 10 s window with a slower read speed (2 MB/s < 4.625 MB/s) while buffering.
        now += 11
        state.updateRemoteCache(generation: 1, upstreamBytesPerSecond: 2_000_000, leadBytes: 4_625_000)
        state.updateMPV(generation: 1, forwardBytes: 10_000_000, cacheSeconds: 2.0,
                        rawInputBytesPerSecond: 50_000_000, cacheSpeedBytesPerSecond: 50_000_000,
                        fileSizeBytes: 37_000_000, durationSeconds: 8,
                        videoBitrate: 35_000_000, audioBitrate: 1_500_000,
                        isBuffering: true, cacheEOF: false)
        #expect(state.recentAverageReadBytesPerSecond == 2_000_000)
        #expect(state.isReadBelowBitrate)
        #expect(!state.shouldOfferBufferAhead, "a stall that has just begun is not offered yet")
        now += 3
        // The fetcher publishes its speed again (it does so whenever something changes; one that is not renewed goes stale after two seconds).
        state.updateRemoteCache(generation: 1, upstreamBytesPerSecond: 2_000_000, leadBytes: 4_625_000)
        state.updateMPV(generation: 1, forwardBytes: 10_000_000, cacheSeconds: 2.0,
                        rawInputBytesPerSecond: 50_000_000, cacheSpeedBytesPerSecond: 50_000_000,
                        fileSizeBytes: 37_000_000, durationSeconds: 8,
                        videoBitrate: 35_000_000, audioBitrate: 1_500_000,
                        isBuffering: true, cacheEOF: false)
        #expect(state.shouldOfferBufferAhead)
        // Wait for 10 s ahead = (46_250_000 - 14_625_000) / 2_000_000 = 15.8125 s.
        let wait = state.estimatedWaitSeconds(forTargetSeconds: 10)
        #expect(wait != nil && abs((wait ?? 0) - 15.8125) < 0.001)

        // Stale generation updates are ignored.
        state.updateMPV(generation: 99, forwardBytes: 0, cacheSeconds: 0,
                        rawInputBytesPerSecond: 0, cacheSpeedBytesPerSecond: 0,
                        fileSizeBytes: nil, durationSeconds: nil,
                        videoBitrate: nil, audioBitrate: nil, isBuffering: false, cacheEOF: false)
        #expect(state.forwardBufferedBytes == 10_000_000)

        // Realtime fallback when fileSize or duration is missing.
        state.begin(generation: 2, fileSizeBytes: nil, durationSeconds: nil,
                    usesRemoteCache: false, isPersistentCache: false)
        state.updateMPV(generation: 2, forwardBytes: 5_000_000, cacheSeconds: 4.0,
                        rawInputBytesPerSecond: 1_500_000, cacheSpeedBytesPerSecond: 1_200_000,
                        fileSizeBytes: nil, durationSeconds: nil,
                        videoBitrate: 20_000_000, audioBitrate: 500_000,
                        isBuffering: false, cacheEOF: false)
        #expect(state.estimatedBitrateBitsPerSecond == 20_500_000)
        #expect(state.isBitrateFromRealtimeStreams)
        #expect(state.readBytesPerSecond == 1_500_000)

        state.reset()
        #expect(state.generation == nil)
        #expect(state.estimatedBitrateBitsPerSecond == nil)
        #expect(state.forwardBufferedBytes == nil)
    }

    // MARK: The read average behind the offer

    @MainActor private func stalledSample(_ state: PlaybackBufferState, raw: Double, buffering: Bool) {
        state.updateMPV(generation: 1, forwardBytes: 20_000_000, cacheSeconds: 5, rawInputBytesPerSecond: raw, cacheSpeedBytesPerSecond: raw,
                        fileSizeBytes: nil, durationSeconds: nil, videoBitrate: nil, audioBitrate: nil, isBuffering: buffering, cacheEOF: false)
    }

    @Test @MainActor func aFullCacheSaysNothingAboutTheLinkAndASeekStartsTheAverageOver() {
        var now: TimeInterval = 100
        let state = PlaybackBufferState(clock: { now })
        // 37 Mbit/s file on a 20 MB/s link: mpv's buffer is full, so it reads about the playback rate or nothing at all.
        state.begin(generation: 1, fileSizeBytes: 37_000_000, durationSeconds: 8, usesRemoteCache: false, isPersistentCache: false)
        for index in 0..<40 {
            stalledSample(state, raw: index.isMultiple(of: 3) ? 0 : 400_000, buffering: false)
            now += 0.5
        }
        #expect(state.recentAverageReadBytesPerSecond == nil, "playing from a full cache takes no sample")
        #expect(!state.shouldOfferBufferAhead)

        // The user seeks outside the cache: paused-for-cache for a second and a half, the link delivers 20 MB/s at once.
        state.noteSeek()
        for _ in 0..<3 {
            stalledSample(state, raw: 20_000_000, buffering: true)
            #expect(!state.shouldOfferBufferAhead, "a stall of normal length never shows the slow-read card")
            now += 0.5
        }
        stalledSample(state, raw: 20_000_000, buffering: false)
        #expect(state.recentAverageReadBytesPerSecond == nil || state.recentAverageReadBytesPerSecond! > 4_625_000)
        #expect(!state.isBuffering && !state.shouldOfferBufferAhead)

        // The same seek on a link that really is slow: the card is offered after the stall has been seen for two seconds.
        state.noteSeek()
        for step in 0..<6 {
            stalledSample(state, raw: 1_000_000, buffering: true)
            #expect(state.shouldOfferBufferAhead == (Double(step) * 0.5 >= PlaybackBufferState.offerObservationSeconds), "step \(step)")
            now += 0.5
        }
        #expect(state.shouldOfferBufferAhead)
        // A seek during the stall starts the average and the observation over.
        state.noteSeek()
        #expect(state.recentAverageReadBytesPerSecond == nil && !state.shouldOfferBufferAhead)
    }

    @Test @MainActor func theAverageWeighsEachSampleByTheTimeItLasted() throws {
        var now: TimeInterval = 100
        let state = PlaybackBufferState(clock: { now })
        state.begin(generation: 1, fileSizeBytes: 37_000_000, durationSeconds: 8, usesRemoteCache: false, isPersistentCache: false)
        // 10 MB/s for the first second, then nothing for eight seconds; a burst of samples at the end must not outweigh the quiet time.
        stalledSample(state, raw: 10_000_000, buffering: true); now += 1
        stalledSample(state, raw: 0, buffering: true); now += 8
        for _ in 0..<20 { stalledSample(state, raw: 0, buffering: true) }
        let average: Double = try #require(state.recentAverageReadBytesPerSecond)
        #expect(abs(average - 10_000_000.0 / 9) < 1, "(10 MB/s x 1 s) / 9 s, not the mean of the samples")
        // Ten seconds on, a sample is stale and the average goes with it when the stall ends.
        stalledSample(state, raw: 3_000_000, buffering: false)
        now += 11
        stalledSample(state, raw: 3_000_000, buffering: false)
        #expect(state.recentAverageReadBytesPerSecond == nil)
    }

    @Test @MainActor func aStreamWithoutADurationOrALiveStreamIsNeverOffered() {
        var now: TimeInterval = 100
        let state = PlaybackBufferState(clock: { now })
        state.begin(generation: 1, fileSizeBytes: nil, durationSeconds: nil, usesRemoteCache: false, isPersistentCache: false)
        for _ in 0..<6 {
            state.updateMPV(generation: 1, forwardBytes: 1_000_000, cacheSeconds: 2, rawInputBytesPerSecond: 100_000, cacheSpeedBytesPerSecond: 100_000,
                            fileSizeBytes: nil, durationSeconds: nil, videoBitrate: 20_000_000, audioBitrate: 500_000, isBuffering: true, cacheEOF: false)
            now += 1
        }
        #expect(state.isBitrateFromRealtimeStreams && state.isReadBelowBitrate)
        #expect(!state.shouldOfferBufferAhead, "a live HLS address opened directly has no duration: it is paused behind the live edge by the wait")
        // A source with a duration that is nevertheless flagged live.
        state.begin(generation: 2, fileSizeBytes: 37_000_000, durationSeconds: 8, usesRemoteCache: false, isPersistentCache: false)
        state.setLiveStream(true)
        for _ in 0..<6 {
            state.updateMPV(generation: 2, forwardBytes: 1_000_000, cacheSeconds: 2, rawInputBytesPerSecond: 100_000, cacheSpeedBytesPerSecond: 100_000,
                            fileSizeBytes: nil, durationSeconds: nil, videoBitrate: nil, audioBitrate: nil, isBuffering: true, cacheEOF: false)
            now += 1
        }
        #expect(!state.shouldOfferBufferAhead)
        state.setLiveStream(false)
        #expect(state.shouldOfferBufferAhead)
    }

    // MARK: Stalls, upstream speed, manifests and the direct route

    /// A remote file read at 0.8x of its bitrate stalls for about 1.3 s, many times over; no single stall lasts two seconds.
    @Test @MainActor func shortStallsThatRepeatAddUpToTheOffer() throws {
        var now: TimeInterval = 100
        let state = PlaybackBufferState(clock: { now })
        state.begin(generation: 1, fileSizeBytes: 37_000_000, durationSeconds: 8, usesRemoteCache: false, isPersistentCache: false)
        var firstOffer: (cycle: Int, stalledSoFar: Double)?
        var stalledSoFar = 0.0
        for cycle in 0..<6 {
            for _ in 0..<5 {   // a stall of 1.25 s, read at 3.7 MB/s (0.8 x 4.625 MB/s)
                stalledSample(state, raw: 3_700_000, buffering: true)
                if state.shouldOfferBufferAhead, firstOffer == nil { firstOffer = (cycle, stalledSoFar) }
                now += 0.25; stalledSoFar += 0.25
            }
            for _ in 0..<3 {   // then 1.5 s of playing
                stalledSample(state, raw: 400_000, buffering: false)
                #expect(!state.shouldOfferBufferAhead, "never offered while the player is playing")
                now += 0.5
            }
        }
        let offer: (cycle: Int, stalledSoFar: Double) = try #require(firstOffer, "stalls of 1.25 s every 2.75 s are offered the card")
        #expect(offer.cycle == 1, "the second stall is the one that brings the stalled time to two seconds")
        #expect(offer.stalledSoFar == 2.0, "not before the stalled time of the last 20 s adds up to two seconds (1.25 s and 0.75 s of the next)")
        // What was read between the stalls (playing) is not in the average.
        #expect(abs((state.recentAverageReadBytesPerSecond ?? 0) - 3_700_000) < 1)
        // A single short stall after a long time of playing is not offered.
        now += 60
        stalledSample(state, raw: 3_700_000, buffering: true); now += 1
        stalledSample(state, raw: 3_700_000, buffering: true)
        #expect(!state.shouldOfferBufferAhead)
    }

    /// The upstream speed is published only when something changes, so when the link stops the last speed would stay for ever.
    @Test @MainActor func anUpstreamSpeedThatIsNotRenewedIsNotAReading() {
        var now: TimeInterval = 100
        let state = PlaybackBufferState(clock: { now })
        state.begin(generation: 1, fileSizeBytes: 37_000_000, durationSeconds: 8, usesRemoteCache: true, isPersistentCache: false)
        state.updateRemoteCache(generation: 1, upstreamBytesPerSecond: 8_000_000)
        for _ in 0..<3 {
            stalledSample(state, raw: 0, buffering: true)
            #expect(state.readBytesPerSecond == 8_000_000, "fresh: the link delivered 8 MB/s a moment ago")
            now += 1
        }
        // The link drops to nothing: no further update arrives, and mpv's own input rate is 0.
        for _ in 0..<4 {
            stalledSample(state, raw: 0, buffering: true)
            now += 1
        }
        #expect(state.readBytesPerSecond == 0, "after two seconds the speed of the progress stream is not a reading")
        #expect((state.recentAverageReadBytesPerSecond ?? .infinity) < 4_625_000)
        #expect(state.shouldOfferBufferAhead, "8 MB/s of the last stall is not what keeps the card from a link that has stopped")
    }

    /// For a manifest mpv's file-size is the size of the playlist; a size that gives no media bitrate is not taken for one.
    @Test @MainActor func aPlaylistsSizeIsNotTakenForTheSizeOfTheMedia() {
        let state = PlaybackBufferState(clock: { 100 })
        state.begin(generation: 1, fileSizeBytes: nil, durationSeconds: 2_700, usesRemoteCache: false, isPersistentCache: false, isManifest: true)
        state.updateMPV(generation: 1, forwardBytes: nil, cacheSeconds: nil, rawInputBytesPerSecond: nil, cacheSpeedBytesPerSecond: nil,
                        fileSizeBytes: 4_096, durationSeconds: 2_700, videoBitrate: 4_000_000, audioBitrate: 192_000, isBuffering: false, cacheEOF: false)
        #expect(state.fileSizeBytes == nil, "a manifest's own size is ignored")
        #expect(state.estimatedBitrateBitsPerSecond == 4_192_000)
        #expect(state.isBitrateFromRealtimeStreams)
        // Not announced as a manifest, but the size gives about 12 bit/s over 45 minutes: not a bitrate.
        let other = PlaybackBufferState(clock: { 100 })
        other.begin(generation: 1, fileSizeBytes: nil, durationSeconds: nil, usesRemoteCache: false, isPersistentCache: false)
        other.updateMPV(generation: 1, forwardBytes: nil, cacheSeconds: nil, rawInputBytesPerSecond: nil, cacheSpeedBytesPerSecond: nil,
                        fileSizeBytes: 4_096, durationSeconds: 2_700, videoBitrate: nil, audioBitrate: nil, isBuffering: false, cacheEOF: false)
        #expect(other.estimatedBitrateBitsPerSecond == nil, "no bitrate at all is better than 0.0 Mbps")
    }

    /// A direct route ends the wait when mpv's own buffer is full, so the target and its estimate are that of mpv's budget.
    @Test @MainActor func theTargetIsWhatTheRouteCanHold() {
        let state = PlaybackBufferState(clock: { 100 })
        state.begin(generation: 1, fileSizeBytes: 37_000_000, durationSeconds: 8, usesRemoteCache: false, isPersistentCache: false)
        #expect(state.achievableBufferAheadSeconds(requested: 180) == 180, "budget not read yet: nothing is capped")
        state.setForwardBudget(bytes: 192 << 20, seconds: 120)
        let capped = state.achievableBufferAheadSeconds(requested: 180)
        #expect(abs(capped - Double(192 << 20) / 4_625_000) < 0.001, "192 MiB hold 43.5 s of 37 Mbit/s")
        state.setForwardBudget(bytes: 768 << 20, seconds: 60)
        #expect(state.achievableBufferAheadSeconds(requested: 180) == 60, "cache-secs is the smaller limit")
        // Through the persistent byte cache the fetcher's horizon extends mpv's buffer.
        state.begin(generation: 2, fileSizeBytes: 37_000_000, durationSeconds: 8, usesRemoteCache: true, isPersistentCache: true)
        state.setForwardBudget(bytes: 192 << 20, seconds: 120)
        #expect(state.achievableBufferAheadSeconds(requested: 180) == 180)
        // The byte cache's own limit (2 GiB) still counts: 100 Mbit/s is 12.5 MB/s.
        state.begin(generation: 3, fileSizeBytes: 100_000_000, durationSeconds: 8, usesRemoteCache: true, isPersistentCache: true)
        #expect(abs(state.achievableBufferAheadSeconds(requested: 600) - Double(RemotePlaybackReadAhead.bufferAheadMaximumBytes) / 12_500_000) < 0.001)
    }

    // MARK: What the wait measures

    @Test func theWaitMeasuresTheGrowthOfWhatIsBufferedAndNoticesWhenItStops() throws {
        var meter = BufferAheadMeter()
        var bytes: Int64 = 0
        var now: TimeInterval = 0
        // 2 MB/s for 20 s, sampled every 0.1 s.
        while now < 20 {
            meter.record(now: now, totalBytes: bytes)
            bytes += 200_000
            now += 0.1
        }
        let steady: Double = try #require(meter.bytesPerSecond)
        #expect(abs(steady - 2_000_000) < 50_000)
        #expect(!meter.isStalled(now: now))
        // The connection drops: no byte arrives any more (the proxy's own figure would stay at 2 MB/s, as nothing is served to the paused player).
        let dropped = now
        while now < dropped + 14 {
            meter.record(now: now, totalBytes: bytes)
            now += 0.1
        }
        #expect(!meter.isStalled(now: now), "not yet 15 s")
        #expect(meter.bytesPerSecond == 0, "the rate follows the stop, it does not keep its last value")
        while now < dropped + 15.5 {
            meter.record(now: now, totalBytes: bytes)
            now += 0.1
        }
        #expect(meter.isStalled(now: now))
        // Bytes arriving again end the stall.
        bytes += 1_000_000
        meter.record(now: now, totalBytes: bytes)
        #expect(!meter.isStalled(now: now))
        #expect(meter.hasBeenFlat(for: 1.5, now: now + 1.6))
    }

    @Test func theWaitHasNoRateBeforeASecondOfHistory() {
        var meter = BufferAheadMeter()
        meter.record(now: 0, totalBytes: 0)
        meter.record(now: 0.5, totalBytes: 1_000_000)
        #expect(meter.bytesPerSecond == nil)
        meter.record(now: 1.0, totalBytes: 2_000_000)
        #expect(meter.bytesPerSecond == 2_000_000)
    }

    // MARK: The coordinator around the wait

    @MainActor private func withCoordinator(_ body: (PlaybackCoordinator) async throws -> Void) async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("Flayer-buffer-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let configuration = PlaybackCoordinatorConfiguration(defaultEngine: .mpv, softwareRendering: true, audioEnabled: false,
                                                             hardwareDecoding: false, persistHistory: true, playbackRangeStorageURL: nil)
        let coordinator = PlaybackCoordinator(configuration: configuration,
            playlist: PlaylistStore(fileURL: folder.appendingPathComponent("playlist.json"), defaults: TemporaryDefaults.make()),
            library: MediaLibrary(databaseURL: folder.appendingPathComponent("library.sqlite")),
            commandDefaults: TemporaryDefaults.make(), installsCommandRuntime: false)
        do { try await body(coordinator) } catch { await coordinator.shutdown(); coordinator.library.close(); throw error }
        await coordinator.shutdown(); coordinator.library.close()
    }

    /// A wait that is running, without an engine: the marked state and a task that only sleeps.
    @MainActor private func startFakeWait(_ coordinator: PlaybackCoordinator, wasPlaying: Bool) -> Task<Bool, Never> {
        coordinator.bufferAheadResumesPlayback = wasPlaying
        coordinator.bufferStatus.setBufferAheadState(.buffering(FlayerBufferAheadProgress(targetSeconds: 180, bufferedSeconds: 20)))
        let task = Task<Bool, Never> { (try? await Task.sleep(for: .seconds(60))) == nil ? false : true }
        coordinator.bufferAheadTask = task
        return task
    }

    @Test(.enabled(if: hasLibMPV && hasFFmpeg)) @MainActor
    func cancellingReturnedWaitTaskDoesNotLeaveThePlayerMarkedAsWaiting() async throws {
        let workspace = try ArtworkTestSupport.scratchFolder("buffer-handle-cancel")
        defer { try? FileManager.default.removeItem(at: workspace) }
        try await withCoordinator { coordinator in
            try await openClip(coordinator, in: workspace)
            let wait = coordinator.bufferAheadThenPlay(targetSeconds: 180)
            wait.cancel()
            #expect(await wait.value == false)
            #expect(coordinator.bufferStatus.bufferAheadState == .cancelled)
            #expect(coordinator.bufferAheadTask == nil)
            #expect(!coordinator.userWantsPlayback)
        }
    }

    @Test func extremeButFiniteBufferTargetsDoNotOverflowWhenConvertedToBytes() {
        #expect(PlaybackBufferState.targetByteCount(rate: .greatestFiniteMagnitude, seconds: 180) == Int64.max)
        #expect(PlaybackBufferState.targetByteCount(rate: 4, seconds: 0.6) == 3)
        #expect(PlaybackBufferState.targetByteCount(rate: .nan, seconds: 180) == nil)
        #expect(PlaybackBufferState.targetByteCount(rate: 4, seconds: .infinity) == nil)
    }

    @Test func smallRealtimeBitrateChangesDoNotReconfigureAnEquivalentReaderBudget() throws {
        var applied: RemotePlaybackReadAhead?
        var updates = 0
        for sample in 0..<1_000 {
            let rate = 20_000_000.0 + Double(sample % 100) * 1_000
            let observation = try #require(RemotePlaybackReadAhead(bitrateBitsPerSecond: rate))
            if observation.needsAutomaticUpdate(after: applied, approximate: true) {
                updates += 1; applied = observation
            }
        }
        #expect(updates == 1)
        let step = try #require(RemotePlaybackReadAhead(bitrateBitsPerSecond: 30_000_000))
        #expect(step.needsAutomaticUpdate(after: applied, approximate: true))
        let precise = try #require(RemotePlaybackReadAhead(bitrateBitsPerSecond: 20_010_000))
        #expect(precise.needsAutomaticUpdate(after: applied, approximate: false))
        let maxA = try #require(RemotePlaybackReadAhead(bitrateBitsPerSecond: 300_000_000))
        let maxB = try #require(RemotePlaybackReadAhead(bitrateBitsPerSecond: 600_000_000))
        #expect(!maxB.needsAutomaticUpdate(after: maxA, approximate: false))
    }

    @Test func veryLargeFiniteBitrateSaturatesTheDiskHorizonRatherThanDisablingIt() throws {
        let ahead = try #require(RemotePlaybackReadAhead(bitrateBitsPerSecond: .greatestFiniteMagnitude))
        #expect(ahead.targetBytes == RemotePlaybackReadAhead.defaultMaximumBytes)
    }

    @Test @MainActor func anExplicitPauseEndsTheWaitSoNothingStartsWhenTheTargetIsReached() async throws {
        try await withCoordinator { coordinator in
            let task = startFakeWait(coordinator, wasPlaying: true)
            coordinator.pause()
            #expect(coordinator.bufferStatus.bufferAheadState == .cancelled)
            #expect(coordinator.bufferAheadTask == nil && task.isCancelled)
            #expect(!coordinator.userWantsPlayback, "the player stays paused: the user asked for it")
            // The pause the wait makes itself does not end it.
            let own = startFakeWait(coordinator, wasPlaying: true)
            coordinator.pauseTransport()
            #expect(coordinator.bufferStatus.isBufferingAhead && !own.isCancelled)
            coordinator.cancelBufferAhead(resetToIdle: true)
        }
    }

    @Test @MainActor func cancelAndASeekGiveBackThePlaybackThatTheWaitPaused() async throws {
        try await withCoordinator { coordinator in
            // Playing before the wait: 取消 plays on.
            let first = startFakeWait(coordinator, wasPlaying: true)
            coordinator.cancelBufferAhead()
            #expect(coordinator.bufferStatus.bufferAheadState == .cancelled && first.isCancelled)
            #expect(coordinator.userWantsPlayback)
            coordinator.pause()
            // A seek during the wait does the same.
            let second = startFakeWait(coordinator, wasPlaying: true)
            coordinator.seek(.absolute(0))
            #expect(coordinator.bufferStatus.bufferAheadState == .cancelled && second.isCancelled)
            #expect(coordinator.userWantsPlayback)
            coordinator.pause()
            // Paused before the wait: 取消 leaves it paused.
            let third = startFakeWait(coordinator, wasPlaying: false)
            coordinator.cancelBufferAhead()
            #expect(coordinator.bufferStatus.bufferAheadState == .cancelled && third.isCancelled)
            #expect(!coordinator.userWantsPlayback)
        }
    }

    /// A short local clip that the real engine opens.
    @MainActor private func openClip(_ coordinator: PlaybackCoordinator, in workspace: URL) async throws {
        let file = workspace.appendingPathComponent("clip.mkv")
        let ffmpeg = try #require(ArtworkTestSupport.ffmpeg)
        let generated = try await BackendProcess.run(executable: ffmpeg, arguments: [
            "-y", "-hide_banner", "-loglevel", "error", "-f", "lavfi", "-i", "testsrc2=size=320x180:rate=24:duration=6",
            "-c:v", "libx264", "-preset", "ultrafast", file.path
        ], timeout: 30)
        try #require(generated.status == 0)
        try await coordinator.open(.init(source: .url(file), autoplay: true, enginePreference: .mpv))
    }

    @Test(.enabled(if: hasLibMPV && hasFFmpeg)) @MainActor func aRequestMarksTheWaitAndPausesBeforeAnythingIsAwaited() async throws {
        let workspace = try ArtworkTestSupport.scratchFolder("buffer-ahead-mark")
        defer { try? FileManager.default.removeItem(at: workspace) }
        try await withCoordinator { coordinator in
            try await openClip(coordinator, in: workspace)
            let task = coordinator.bufferAheadThenPlay(targetSeconds: 180)
            // No await has happened since the call: Space is already 现在就播, and the player is already paused.
            #expect(coordinator.bufferStatus.isBufferingAhead, "the state is set before the task has run once")
            #expect(!coordinator.userWantsPlayback)
            #expect(coordinator.bufferAheadResumesPlayback, "it was playing")
            // A second request keeps what the first one noted about playback.
            let again = coordinator.bufferAheadThenPlay(targetSeconds: 120)
            #expect(coordinator.bufferAheadResumesPlayback)
            coordinator.cancelBufferAhead()
            #expect(coordinator.userWantsPlayback)
            _ = await task.value; _ = await again.value
        }
    }

    @Test(.enabled(if: hasLibMPV && hasFFmpeg)) @MainActor func aLiveStreamRefusesTheWaitThroughTheCoordinatorsOwnLiveTest() async throws {
        let workspace = try ArtworkTestSupport.scratchFolder("buffer-ahead-live")
        defer { try? FileManager.default.removeItem(at: workspace) }
        try await withCoordinator { coordinator in
            try await openClip(coordinator, in: workspace)
            // Not a resolved live room (`model.live` stays nil): a live address opened directly is only known to the transport's own test.
            coordinator.model.media?.isLive = true
            #expect(coordinator.model.live == nil)
            #expect(coordinator.isLiveTransport)
            let task = coordinator.bufferAheadThenPlay(targetSeconds: 180)
            #expect(!coordinator.bufferStatus.isBufferingAhead)
            #expect(await task.value == false)
        }
    }

    @Test @MainActor func turningHistoryOffKeepsTheReadAheadHorizonOffAndTheWaitKeepsItWidened() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("Flayer-horizon-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        try await withCoordinator { coordinator in
            let identity = RemoteCacheIdentity.drive(id: "horizon-test", path: "/fixture.mkv", totalLength: 1 << 30, validator: .etag("e"))
            let store = RemoteByteStore(root: folder.appendingPathComponent("Cache", isDirectory: true), capacity: 16 << 20, blockSize: 1 << 20,
                                        minimumFreeSpace: 0, freeSpace: { _ in 1 << 30 })
            let fetcher = RemoteRangeFetcher(identity: identity, store: store, transport: .live())
            coordinator.bufferStatus.begin(generation: coordinator.generation, fileSizeBytes: 37_000_000, durationSeconds: 8,
                                           usesRemoteCache: true, isPersistentCache: true)
            coordinator.remoteCacheFetcher = fetcher
            coordinator.remoteCacheFetcherGeneration = coordinator.generation
            coordinator.remoteCacheRoute = RemoteCacheRoute(cache: RemoteMediaCache(root: folder.appendingPathComponent("c", isDirectory: true), enabled: true),
                                                            generation: coordinator.generation,
                                                            source: MediaSource(url: URL(string: "http://127.0.0.1:1/a.mkv")!),
                                                            direct: MediaSource(url: URL(string: "http://127.0.0.1:1/a.mkv")!),
                                                            main: RemoteCacheDescriptor(identity: identity, upstream: .init(url: URL(string: "http://127.0.0.1:1/a.mkv")!)),
                                                            audio: nil, localURLs: [])
            // With history off the next engine snapshot does not widen the horizon again.
            coordinator.syncRemoteCacheReadAheadForCurrentItem()
            #expect(coordinator.lastAppliedReadAhead != nil, "history on: the default horizon is applied")
            await coordinator.remoteCacheHistoryDidChange(false)?.value
            #expect(coordinator.lastAppliedReadAhead == nil)
            coordinator.syncRemoteCacheReadAheadForCurrentItem()
            #expect(coordinator.lastAppliedReadAhead == nil, "history off: the horizon stays off")
            await coordinator.remoteCacheHistoryDidChange(true)?.value
            #expect(coordinator.lastAppliedReadAhead != nil, "turning history back on restores the horizon without another playback snapshot")
            coordinator.syncRemoteCacheReadAheadForCurrentItem()
            #expect(coordinator.lastAppliedReadAhead != nil, "history back on: the horizon comes back")

            // While the wait runs, a snapshot does not set the widened horizon back to the default.
            let widened = try #require(RemotePlaybackReadAhead(bitrateBitsPerSecond: 37_000_000, targetSeconds: 600,
                                                               maximumBytes: RemotePlaybackReadAhead.bufferAheadMaximumBytes))
            coordinator.lastAppliedReadAhead = widened
            coordinator.bufferStatus.setBufferAheadState(.buffering(FlayerBufferAheadProgress(targetSeconds: 180, bufferedSeconds: 0)))
            coordinator.syncRemoteCacheReadAheadForCurrentItem()
            #expect(coordinator.lastAppliedReadAhead == widened)
            coordinator.bufferStatus.setBufferAheadState(.idle)

            // History goes off while a wait runs with the horizon widened; when the wait ends, the horizon that was saved is not put back.
            coordinator.bufferAheadRestore = (UUID(), fetcher, coordinator.lastAppliedReadAhead)
            coordinator.lastAppliedReadAhead = widened
            coordinator.bufferStatus.setBufferAheadState(.buffering(FlayerBufferAheadProgress(targetSeconds: 180, bufferedSeconds: 0)))
            coordinator.bufferAheadTask = Task { false }
            await coordinator.remoteCacheHistoryDidChange(false)?.value
            #expect(coordinator.lastAppliedReadAhead == nil)
            coordinator.cancelBufferAhead(resetToIdle: true)
            #expect(coordinator.bufferAheadRestore == nil)
            #expect(coordinator.lastAppliedReadAhead == nil, "history off: the end of the wait leaves the horizon off")
            await coordinator.remoteCacheHistoryDidChange(true)?.value
        }
    }

    @Test @MainActor func turningHistoryOffOrMissingFetcherCapsReachableTargetAtMpvBudget() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("Flayer-target-cap-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        try await withCoordinator { coordinator in
            let identity = RemoteCacheIdentity.drive(id: "cap-test", path: "/fixture.mkv", totalLength: 1 << 30, validator: .etag("e"))
            let store = RemoteByteStore(root: folder.appendingPathComponent("Cache", isDirectory: true), capacity: 16 << 20, blockSize: 1 << 20,
                                        minimumFreeSpace: 0, freeSpace: { _ in 1 << 30 })
            let fetcher = RemoteRangeFetcher(identity: identity, store: store, transport: .live())
            let route = RemoteCacheRoute(cache: RemoteMediaCache(root: folder.appendingPathComponent("c", isDirectory: true), enabled: true),
                                         generation: coordinator.generation,
                                         source: MediaSource(url: URL(string: "http://127.0.0.1:1/a.mkv")!),
                                         direct: MediaSource(url: URL(string: "http://127.0.0.1:1/a.mkv")!),
                                         main: RemoteCacheDescriptor(identity: identity, upstream: .init(url: URL(string: "http://127.0.0.1:1/a.mkv")!)),
                                         audio: nil, localURLs: [])
            // 37 Mbit/s file (4.625 MB/s) with a 192 MiB / 120 s mpv forward budget (~43.5 s in mpv alone).
            coordinator.bufferStatus.begin(generation: coordinator.generation, fileSizeBytes: 37_000_000, durationSeconds: 8,
                                           usesRemoteCache: true, isPersistentCache: true)
            coordinator.bufferStatus.setForwardBudget(bytes: 192 << 20, seconds: 120)
            coordinator.remoteCacheFetcher = fetcher
            coordinator.remoteCacheFetcherGeneration = coordinator.generation
            coordinator.remoteCacheRoute = route

            let mpvCapped = Double(192 << 20) / 4_625_000
            #expect(coordinator.canExtendBufferAheadOnDisk)
            #expect(coordinator.bufferStatus.achievableBufferAheadSeconds(requested: 180) == 180)

            // Turning history off clears the disk horizon, so the offered target and estimate drop to mpv's budget.
            await coordinator.remoteCacheHistoryDidChange(false)?.value
            #expect(!coordinator.canExtendBufferAheadOnDisk)
            #expect(!coordinator.bufferStatus.isPersistentCache)
            let targetWithHistoryOff = coordinator.bufferStatus.achievableBufferAheadSeconds(requested: 180)
            #expect(abs(targetWithHistoryOff - mpvCapped) < 0.001)

            // Turning history back on restores disk-extended targets.
            await coordinator.remoteCacheHistoryDidChange(true)?.value
            #expect(coordinator.canExtendBufferAheadOnDisk)
            #expect(coordinator.bufferStatus.isPersistentCache)
            #expect(coordinator.bufferStatus.achievableBufferAheadSeconds(requested: 180) == 180)

            // When no active fetcher is bound for the current generation, the route cannot extend onto disk either.
            coordinator.remoteCacheFetcher = nil
            coordinator.adoptRemoteCacheRoute(route)
            #expect(!coordinator.canExtendBufferAheadOnDisk)
            #expect(!coordinator.bufferStatus.isPersistentCache)
            let targetWithoutFetcher = coordinator.bufferStatus.achievableBufferAheadSeconds(requested: 180)
            #expect(abs(targetWithoutFetcher - mpvCapped) < 0.001)
        }
    }

    @Test(.enabled(if: hasLibMPV && hasFFmpeg))
    @MainActor
    func highBitrateCachedFileRefinesDemuxerBudgetAtOpenAndRestoresLocalDefaultNext() async throws {
        let workspace = try ArtworkTestSupport.scratchFolder("buffer-refine")
        defer { try? FileManager.default.removeItem(at: workspace) }
        // Generate an 8-second ~16 Mbit/s synthetic clip (~16 MB) so 120 s × bitrate (~230 MiB) exceeds 64 MiB.
        let highBitrateFile = workspace.appendingPathComponent("high-bitrate.mkv")
        let localSmallFile = workspace.appendingPathComponent("local-small.mkv")
        let ffmpeg = try #require(ArtworkTestSupport.ffmpeg)
        let genHigh = try await BackendProcess.run(executable: ffmpeg, arguments: [
            "-y", "-hide_banner", "-loglevel", "error",
            "-f", "lavfi", "-i", "testsrc2=size=1280x720:rate=30:duration=8",
            "-c:v", "libx264", "-preset", "ultrafast", "-tune", "zerolatency",
            "-b:v", "16M", "-minrate", "16M", "-maxrate", "16M", "-bufsize", "4M",
            "-x264-params", "nal-hrd=cbr:filler=1",
            highBitrateFile.path
        ], timeout: 45)
        try #require(genHigh.status == 0, "Failed to generate high-bitrate synthetic clip")
        let genLocal = try await BackendProcess.run(executable: ffmpeg, arguments: [
            "-y", "-hide_banner", "-loglevel", "error",
            "-f", "lavfi", "-i", "color=c=black:s=320x180:r=24:d=2",
            "-c:v", "libx264", "-preset", "ultrafast",
            localSmallFile.path
        ], timeout: 20)
        try #require(genLocal.status == 0)

        let drive = try BufferBenchmarkDrive(file: highBitrateFile, profile: .steady(bytesPerSecond: 32 * Self.mib))
        let origin = try await drive.start()
        defer { drive.stop() }

        let provider = WebDAVDriveProvider(id: "webdav:refine-test", displayName: "Refine Test",
                                           baseURL: origin, credentials: { nil }, downloadDirectory: { workspace })
        let registry = RemoteDriveRegistry()
        registry.setProviders([provider], for: .webDAV)
        let entry = try #require(try await provider.list(provider.rootFolder).first { $0.kind == .media })
        let cache = RemoteMediaCache(root: workspace.appendingPathComponent("byte-cache", isDirectory: true), enabled: true)
        let library = MediaLibrary(databaseURL: workspace.appendingPathComponent("library.sqlite"),
                                   artworkDirectories: nil, drives: registry)
        defer { library.close() }
        let defaults = TemporaryDefaults.make()
        let configuration = PlaybackCoordinatorConfiguration(defaultEngine: .mpv, softwareRendering: true,
            audioEnabled: false, hardwareDecoding: false, persistHistory: true, playbackRangeStorageURL: nil)
        let coordinator = PlaybackCoordinator(configuration: configuration,
            playlist: PlaylistStore(fileURL: workspace.appendingPathComponent("playlist.json"), defaults: defaults),
            library: library, commandDefaults: defaults, installsCommandRuntime: false)
        coordinator.drives = registry
        coordinator.remoteCache = cache

        do {
            // Library has no duration yet -> load starts at 64 MiB, then file-loaded refines above 64 MiB.
            try await coordinator.open(.init(source: .url(entry.url), autoplay: false, enginePreference: .mpv))
            let core = try #require(coordinator.mpv)
            let refinedForward = try #require(try await core.propertyDouble("options/demuxer-max-bytes"))
            let refinedCacheSecs = try #require(try await core.propertyDouble("options/cache-secs"))
            #expect(refinedForward > 64 * Self.mib, "Expected bitrate-refined forward budget above 64 MiB, got \(refinedForward)")
            #expect(refinedCacheSecs == 120)
            #expect(coordinator.bufferStatus.estimatedBitrateBitsPerSecond != nil)
            #expect((coordinator.bufferStatus.estimatedBitrateBitsPerSecond ?? 0) > 10_000_000)
            #expect(coordinator.bufferStatus.forwardBufferedBytes != nil)

            // Opening a local disk file afterwards must automatically restore mpv's native 150 MiB default.
            try await coordinator.open(.init(source: .url(localSmallFile), autoplay: false, enginePreference: .mpv))
            #expect(try await core.propertyDouble("options/demuxer-max-bytes") == 150 * Self.mib)
            #expect(try await core.propertyDouble("options/demuxer-max-back-bytes") == 50 * Self.mib)
            #expect(try await core.propertyDouble("options/cache-secs") == 3_600_000)

            await coordinator.shutdown()
        } catch {
            await coordinator.shutdown()
            throw error
        }
    }

    @Test(.enabled(if: hasLibMPV && hasFFmpeg))
    @MainActor
    func bufferAheadThenPlayPausesReportsProgressResumesAndSupportsCancel() async throws {
        let workspace = try ArtworkTestSupport.scratchFolder("buffer-ahead-op")
        defer { try? FileManager.default.removeItem(at: workspace) }
        let mediaFile = workspace.appendingPathComponent("clip.mkv")
        let ffmpeg = try #require(ArtworkTestSupport.ffmpeg)
        let gen = try await BackendProcess.run(executable: ffmpeg, arguments: [
            "-y", "-hide_banner", "-loglevel", "error",
            "-f", "lavfi", "-i", "testsrc2=size=640x360:rate=24:duration=12",
            "-c:v", "libx264", "-preset", "ultrafast",
            "-b:v", "4M", "-minrate", "4M", "-maxrate", "4M", "-bufsize", "1M",
            "-x264-params", "nal-hrd=cbr:filler=1",
            mediaFile.path
        ], timeout: 30)
        try #require(gen.status == 0)

        // Throttle to ~1 MB/s (about 2x the 4 Mbit/s stream) so progress steps are observable and completion is quick.
        let drive = try BufferBenchmarkDrive(file: mediaFile, profile: .steady(bytesPerSecond: 1_000_000))
        let origin = try await drive.start()
        defer { drive.stop() }

        let provider = WebDAVDriveProvider(id: "webdav:buffer-ahead-test", displayName: "Buffer Ahead Test",
                                           baseURL: origin, credentials: { nil }, downloadDirectory: { workspace })
        let registry = RemoteDriveRegistry()
        registry.setProviders([provider], for: .webDAV)
        let entry = try #require(try await provider.list(provider.rootFolder).first { $0.kind == .media })
        let cache = RemoteMediaCache(root: workspace.appendingPathComponent("byte-cache", isDirectory: true), enabled: true)
        let library = MediaLibrary(databaseURL: workspace.appendingPathComponent("library.sqlite"),
                                   artworkDirectories: nil, drives: registry)
        defer { library.close() }
        let defaults = TemporaryDefaults.make()
        let configuration = PlaybackCoordinatorConfiguration(defaultEngine: .mpv, softwareRendering: true,
            audioEnabled: false, hardwareDecoding: false, persistHistory: true, playbackRangeStorageURL: nil)
        let coordinator = PlaybackCoordinator(configuration: configuration,
            playlist: PlaylistStore(fileURL: workspace.appendingPathComponent("playlist.json"), defaults: defaults),
            library: library, commandDefaults: defaults, installsCommandRuntime: false)
        coordinator.drives = registry
        coordinator.remoteCache = cache

        do {
            try await coordinator.open(.init(source: .url(entry.url), autoplay: true, enginePreference: .mpv))
            let core = try #require(coordinator.mpv)
            func waitForPlaying(_ playing: Bool, seconds: Int = 5) async throws -> Bool {
                let deadline = ContinuousClock.now + .seconds(seconds)
                while ContinuousClock.now < deadline {
                    if try await core.propertyFlag("pause") == !playing { return true }
                    try await Task.sleep(for: .milliseconds(50))
                }
                return false
            }
            // 1. Buffer ahead for 4 s: pauses, reports growing progress, waits until >= 4 s are buffered, then resumes playback.
            final class Seen { var progress: [FlayerBufferAheadProgress] = []; var pausedWhileWaiting = false }
            let seen = Seen()
            let sampler = Task { @MainActor in
                while !Task.isCancelled {
                    if let progress = coordinator.bufferStatus.bufferAheadProgress {
                        seen.progress.append(progress)
                        if (try? await core.propertyFlag("pause")) == true { seen.pausedWhileWaiting = true }
                    }
                    try? await Task.sleep(for: .milliseconds(20))
                }
            }
            var bufferedAtCompletion: Double?
            coordinator.bufferStatus.onBufferAheadCompleted = { bufferedAtCompletion = coordinator.bufferStatus.totalBufferedSeconds }
            let completed = await coordinator.bufferAheadThenPlay(targetSeconds: 4).value
            sampler.cancel()
            #expect(completed)
            #expect(coordinator.bufferStatus.bufferAheadState == .completed)
            #expect(seen.pausedWhileWaiting, "the player is paused while the wait runs")
            #expect(seen.progress.contains { $0.bufferedSeconds > 0 }, "progress is reported while the wait runs")
            // Reached at the target, not at the end of the 12 s file (the horizon of the cached route is 180 s, far beyond it).
            #expect((bufferedAtCompletion ?? 0) >= 4 && (bufferedAtCompletion ?? 99) < 11, "buffered at completion: \(String(describing: bufferedAtCompletion))")
            #expect(try await waitForPlaying(true), "Playback must resume after buffer-ahead completes")

            // 2. 取消 during a wait: the wait ends as cancelled and the playback that the wait paused goes on.
            _ = try #require(coordinator.remoteCacheFetcher, "the item plays through the byte cache")
            let horizonBefore = try #require(coordinator.lastAppliedReadAhead)
            let cancelledTask = coordinator.bufferAheadThenPlay(targetSeconds: 600)
            // The widened horizon is in place once the wait has run, and an engine snapshot does not set it back.
            let widenedDeadline = ContinuousClock.now + .seconds(5)
            while coordinator.bufferAheadRestore == nil && ContinuousClock.now < widenedDeadline { try await Task.sleep(for: .milliseconds(20)) }
            #expect(coordinator.bufferAheadRestore != nil, "the wait widened the fetcher's horizon")
            try await Task.sleep(for: .milliseconds(400))
            #expect(coordinator.lastAppliedReadAhead?.targetSeconds == 600, "the engine snapshots of the wait leave the widened horizon alone")
            coordinator.cancelBufferAhead()
            let result = await cancelledTask.value
            #expect(!result)
            #expect(coordinator.bufferStatus.bufferAheadState == .cancelled)
            #expect(coordinator.bufferAheadRestore == nil && coordinator.lastAppliedReadAhead == horizonBefore, "the horizon is back to what it was")
            #expect(try await waitForPlaying(true), "cancelling gives back the playback that was running before the wait")

            // 3. An explicit pause during a wait ends it and nothing plays afterwards.
            let pausedTask = coordinator.bufferAheadThenPlay(targetSeconds: 600)
            try await Task.sleep(for: .milliseconds(300))
            coordinator.pause()
            #expect(await pausedTask.value == false)
            #expect(coordinator.bufferStatus.bufferAheadState == .cancelled)
            try await Task.sleep(for: .milliseconds(500))
            #expect(try await core.propertyFlag("pause") == true, "the user asked for a pause: it stays")

            // 4. A seek during a wait ends it and the playback goes on from the new position.
            coordinator.play()
            #expect(try await waitForPlaying(true))
            let seekedTask = coordinator.bufferAheadThenPlay(targetSeconds: 600)
            try await Task.sleep(for: .milliseconds(300))
            coordinator.seek(.absolute(1))
            #expect(await seekedTask.value == false)
            #expect(coordinator.bufferStatus.bufferAheadState == .cancelled)
            #expect(try await waitForPlaying(true), "a seek gives back the playback that the wait paused")

            await coordinator.shutdown()
        } catch {
            await coordinator.shutdown()
            throw error
        }
    }

    @Test(.enabled(if: hasLibMPV && hasFFmpeg))
    @MainActor
    func aCancelledEarlierWaitCannotUndoALaterWaitsWidenedHorizon() async throws {
        let workspace = try ArtworkTestSupport.scratchFolder("buffer-ahead-overlap")
        defer { try? FileManager.default.removeItem(at: workspace) }
        let mediaFile = workspace.appendingPathComponent("clip.mkv")
        let ffmpeg = try #require(ArtworkTestSupport.ffmpeg)
        let gen = try await BackendProcess.run(executable: ffmpeg, arguments: [
            "-y", "-hide_banner", "-loglevel", "error",
            "-f", "lavfi", "-i", "testsrc2=size=640x360:rate=24:duration=18",
            "-c:v", "libx264", "-preset", "ultrafast",
            "-b:v", "4M", "-minrate", "4M", "-maxrate", "4M", "-bufsize", "1M",
            "-x264-params", "nal-hrd=cbr:filler=1",
            mediaFile.path
        ], timeout: 30)
        try #require(gen.status == 0)

        let drive = try BufferBenchmarkDrive(file: mediaFile, profile: .steady(bytesPerSecond: 300_000))
        let origin = try await drive.start()
        defer { drive.stop() }

        let provider = WebDAVDriveProvider(id: "webdav:buffer-overlap-test", displayName: "Buffer Overlap Test",
                                           baseURL: origin, credentials: { nil }, downloadDirectory: { workspace })
        let registry = RemoteDriveRegistry()
        registry.setProviders([provider], for: .webDAV)
        let entry = try #require(try await provider.list(provider.rootFolder).first { $0.kind == .media })
        let cache = RemoteMediaCache(root: workspace.appendingPathComponent("byte-cache", isDirectory: true), enabled: true)
        let library = MediaLibrary(databaseURL: workspace.appendingPathComponent("library.sqlite"),
                                   artworkDirectories: nil, drives: registry)
        defer { library.close() }
        let defaults = TemporaryDefaults.make()
        let configuration = PlaybackCoordinatorConfiguration(defaultEngine: .mpv, softwareRendering: true,
            audioEnabled: false, hardwareDecoding: false, persistHistory: true, playbackRangeStorageURL: nil)
        let coordinator = PlaybackCoordinator(configuration: configuration,
            playlist: PlaylistStore(fileURL: workspace.appendingPathComponent("playlist.json"), defaults: defaults),
            library: library, commandDefaults: defaults, installsCommandRuntime: false)
        coordinator.drives = registry
        coordinator.remoteCache = cache

        func waitUntil(seconds: Int = 5, _ condition: () async -> Bool) async throws -> Bool {
            let deadline = ContinuousClock.now + .seconds(seconds)
            while ContinuousClock.now < deadline {
                if await condition() { return true }
                try await Task.sleep(for: .milliseconds(20))
            }
            return await condition()
        }

        do {
            try await coordinator.open(.init(source: .url(entry.url), autoplay: false, enginePreference: .mpv))
            let fetcher = try #require(coordinator.remoteCacheFetcher)
            let baselineReady = try await waitUntil {
                guard let applied = coordinator.lastAppliedReadAhead else { return false }
                return await fetcher.currentReadAhead() == applied
            }
            try #require(baselineReady, "baseline read-ahead horizon must apply after open")
            let baselineHorizon = try #require(coordinator.lastAppliedReadAhead)

            // 1. Two requests back-to-back before the first wait has completed its initial horizon update.
            let first = coordinator.bufferAheadThenPlay(targetSeconds: 600)
            let second = coordinator.bufferAheadThenPlay(targetSeconds: 300)
            #expect(await first.value == false)
            #expect(try await waitUntil {
                let current = await fetcher.currentReadAhead()
                return coordinator.bufferAheadRestore != nil
                    && coordinator.lastAppliedReadAhead?.targetSeconds == 300
                    && current?.targetSeconds == 300
            })
            // Let any late cleanup from the cancelled wait settle; the active wait's horizon must remain widened.
            try await Task.sleep(for: .milliseconds(250))
            #expect(coordinator.bufferAheadRestore != nil)
            #expect(coordinator.lastAppliedReadAhead?.targetSeconds == 300)
            #expect(await fetcher.currentReadAhead()?.targetSeconds == 300)

            // 2. Replacing a wait whose horizon is already widened must keep the replacement's horizon intact.
            let third = coordinator.bufferAheadThenPlay(targetSeconds: 420)
            #expect(await second.value == false)
            #expect(try await waitUntil {
                let current = await fetcher.currentReadAhead()
                return coordinator.bufferAheadRestore != nil
                    && coordinator.lastAppliedReadAhead?.targetSeconds == 420
                    && current?.targetSeconds == 420
            })
            try await Task.sleep(for: .milliseconds(250))
            #expect(coordinator.bufferAheadRestore != nil)
            #expect(coordinator.lastAppliedReadAhead?.targetSeconds == 420)
            #expect(await fetcher.currentReadAhead()?.targetSeconds == 420)

            // Cancelling the final wait restores the baseline horizon cleanly.
            coordinator.cancelBufferAhead(resetToIdle: true)
            #expect(await third.value == false)
            #expect(coordinator.bufferAheadRestore == nil)
            #expect(coordinator.lastAppliedReadAhead == baselineHorizon)
            #expect(try await waitUntil { await fetcher.currentReadAhead() == baselineHorizon })

            await coordinator.shutdown()
        } catch {
            await coordinator.shutdown()
            throw error
        }
    }

    @Test(.enabled(if: hasLibMPV && hasFFmpeg))
    @MainActor
    func bufferAheadWaitEndsCleanlyAndRestoresHorizonOnFailureEOFCloseAndReopen() async throws {
        let workspace = try ArtworkTestSupport.scratchFolder("buffer-ahead-exits")
        defer { try? FileManager.default.removeItem(at: workspace) }
        let mediaFile = workspace.appendingPathComponent("clip.mkv")
        let localOtherFile = workspace.appendingPathComponent("other.mkv")
        let ffmpeg = try #require(ArtworkTestSupport.ffmpeg)
        let genMain = try await BackendProcess.run(executable: ffmpeg, arguments: [
            "-y", "-hide_banner", "-loglevel", "error",
            "-f", "lavfi", "-i", "testsrc2=size=640x360:rate=24:duration=18",
            "-c:v", "libx264", "-preset", "ultrafast",
            "-b:v", "4M", "-minrate", "4M", "-maxrate", "4M", "-bufsize", "1M",
            "-x264-params", "nal-hrd=cbr:filler=1",
            mediaFile.path
        ], timeout: 30)
        try #require(genMain.status == 0)
        let genOther = try await BackendProcess.run(executable: ffmpeg, arguments: [
            "-y", "-hide_banner", "-loglevel", "error",
            "-f", "lavfi", "-i", "color=c=black:s=320x180:r=24:d=2",
            "-c:v", "libx264", "-preset", "ultrafast",
            localOtherFile.path
        ], timeout: 20)
        try #require(genOther.status == 0)

        let drive = try BufferBenchmarkDrive(file: mediaFile, profile: .steady(bytesPerSecond: 300_000))
        let origin = try await drive.start()
        defer { drive.stop() }

        let provider = WebDAVDriveProvider(id: "webdav:buffer-exits-test", displayName: "Buffer Exits Test",
                                           baseURL: origin, credentials: { nil }, downloadDirectory: { workspace })
        let registry = RemoteDriveRegistry()
        registry.setProviders([provider], for: .webDAV)
        let entry = try #require(try await provider.list(provider.rootFolder).first { $0.kind == .media })
        let library = MediaLibrary(databaseURL: workspace.appendingPathComponent("library.sqlite"),
                                   artworkDirectories: nil, drives: registry)
        defer { library.close() }
        let defaults = TemporaryDefaults.make()
        let configuration = PlaybackCoordinatorConfiguration(defaultEngine: .mpv, softwareRendering: true,
            audioEnabled: false, hardwareDecoding: false, persistHistory: true, playbackRangeStorageURL: nil)
        let coordinator = PlaybackCoordinator(configuration: configuration,
            playlist: PlaylistStore(fileURL: workspace.appendingPathComponent("playlist.json"), defaults: defaults),
            library: library, commandDefaults: defaults, installsCommandRuntime: false)
        coordinator.drives = registry

        func waitUntil(seconds: Int = 5, _ condition: () async -> Bool) async throws -> Bool {
            let deadline = ContinuousClock.now + .seconds(seconds)
            while ContinuousClock.now < deadline {
                if await condition() { return true }
                try await Task.sleep(for: .milliseconds(20))
            }
            return await condition()
        }

        func openFreshCachedWait(tag: String) async throws -> (fetcher: RemoteRangeFetcher, baseline: RemotePlaybackReadAhead, task: Task<Bool, Never>) {
            let cache = RemoteMediaCache(root: workspace.appendingPathComponent("cache-\(tag)", isDirectory: true), enabled: true)
            coordinator.remoteCache = cache
            try await coordinator.open(.init(source: .url(entry.url), autoplay: false, enginePreference: .mpv))
            let fetcher = try #require(coordinator.remoteCacheFetcher)
            let baselineReady = try await waitUntil {
                guard let applied = coordinator.lastAppliedReadAhead else { return false }
                return await fetcher.currentReadAhead() == applied
            }
            try #require(baselineReady, "baseline read-ahead horizon must apply before triggering \(tag)")
            let baseline = try #require(coordinator.lastAppliedReadAhead)
            let task = coordinator.bufferAheadThenPlay(targetSeconds: 600)
            let widened = try await waitUntil {
                let current = await fetcher.currentReadAhead()
                return coordinator.bufferAheadRestore != nil
                    && current?.targetSeconds == 600
            }
            try #require(widened, "wait must widen the fetcher horizon before triggering \(tag)")
            return (fetcher, baseline, task)
        }

        do {
            // 1. close() during the wait cancels it and restores the fetcher's earlier horizon.
            do {
                let (fetcher, baseline, task) = try await openFreshCachedWait(tag: "close")
                coordinator.close()
                #expect(await task.value == false)
                #expect(coordinator.bufferAheadRestore == nil)
                #expect(try await waitUntil { await fetcher.currentReadAhead() == baseline })
            }

            // 2. Opening another item during the wait cancels it and restores the previous fetcher's horizon.
            do {
                let (firstFetcher, baseline, task) = try await openFreshCachedWait(tag: "reopen")
                try await coordinator.open(.init(source: .url(localOtherFile), autoplay: false, enginePreference: .mpv))
                #expect(await task.value == false)
                #expect(coordinator.bufferAheadRestore == nil)
                #expect(try await waitUntil { await firstFetcher.currentReadAhead() == baseline })
            }

            // 3. Backend failure during the wait exits with false, marks cancelled, and restores the horizon.
            do {
                let (fetcher, baseline, task) = try await openFreshCachedWait(tag: "failure")
                let core = try #require(coordinator.mpv)
                _ = try? await core.load(url: URL(string: "http://127.0.0.1:1/unreachable.mkv")!, autoplay: false)
                #expect(await task.value == false)
                #expect(coordinator.bufferStatus.bufferAheadState == .cancelled)
                #expect(coordinator.bufferAheadRestore == nil)
                #expect(coordinator.lastAppliedReadAhead == baseline)
                #expect(await fetcher.currentReadAhead() == baseline)
            }

            // 4. End of file reported by the backend during the wait exits with false and restores the horizon.
            do {
                let (fetcher, baseline, task) = try await openFreshCachedWait(tag: "eof")
                let core = try #require(coordinator.mpv)
                _ = try? await core.load(url: mediaFile, autoplay: true, startPosition: 999)
                #expect(await task.value == false)
                #expect(coordinator.bufferStatus.bufferAheadState == .cancelled)
                #expect(coordinator.bufferAheadRestore == nil)
                #expect(coordinator.lastAppliedReadAhead == baseline)
                #expect(await fetcher.currentReadAhead() == baseline)
            }

            await coordinator.shutdown()
        } catch {
            await coordinator.shutdown()
            throw error
        }
    }
}
