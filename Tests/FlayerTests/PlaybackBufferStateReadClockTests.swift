import Foundation
import Network
import Observation
import os
import Testing
@testable import Flayer

/// A real range connection. The origin only sends a body when the test explicitly releases bytes.
/// No file, decoder, wall-clock pacing, external address or provider is involved.
@MainActor
@Suite(.serialized, .timeLimit(.minutes(1)))
struct PlaybackBufferStateReadClockTests {
    private final class Time: @unchecked Sendable {
        private let lock = NSLock()
        private var value = 100.0
        func now() -> Double { lock.withLock { value } }
        func step(_ delta: Double) { lock.withLock { value += delta } }
    }

    @MainActor private final class Beat {
        private(set) var calls = 0
        private(set) var next: AsyncStream<Void>.Continuation?
        func sleep() async throws {
            let (stream, signal) = AsyncStream<Void>.makeStream()
            calls += 1
            let index = calls
            next = signal
            defer { if calls == index { next = nil } }
            for await _ in stream {}
            try Task.checkCancellation()
        }
    }

    private func fire(_ beat: Beat, _ state: PlaybackBufferState) async throws {
        let sleeping = await observe { beat.next != nil }
        try #require(sleeping, "the production heartbeat actually asked to sleep")
        let before = beat.calls
        beat.next?.finish()
        let applied = await observe { beat.calls > before || !state.readBeatIsRunning }
        try #require(applied, "the production heartbeat consumed this step")
    }

    private func snapshot(_ s: PlaybackBufferState, _ id: UInt64, raw: Double = 9_000_000) {
        s.updateMPV(generation: id, forwardBytes: 0, cacheSeconds: 0, rawInputBytesPerSecond: raw,
                    cacheSpeedBytesPerSecond: raw, fileSizeBytes: nil, durationSeconds: nil,
                    videoBitrate: nil, audioBitrate: nil, isBuffering: true, cacheEOF: false)
    }

    /// Wait for this observable condition, not a guessed delay. The deadline only bounds a broken fixture.
    private func observe(_ condition: () -> Bool) async -> Bool {
        let deadline = ContinuousClock.now + .seconds(4)
        while !condition(), ContinuousClock.now < deadline { await Task.yield() }
        return condition()
    }

    @Test func aSilentRangeOriginDoesNotKeepShowingItsLastSpeed() async throws {
        typealias Wire = RemoteCacheWiringTests
        let time = Time()
        let queue = DispatchQueue(label: "Flayer.Tests.silent-range-origin")
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
        let listener = try NWListener(using: parameters)
        let (availability, ready) = AsyncStream.makeStream(of: Bool.self)
        let (connections, accepts) = AsyncStream.makeStream(of: NWConnection.self)
        listener.stateUpdateHandler = { state in
            switch state {
            case .ready: ready.yield(true); ready.finish()
            case .cancelled, .failed: ready.finish(); accepts.finish()
            default: break
            }
        }
        listener.newConnectionHandler = { connection in
            connection.start(queue: queue)
            accepts.yield(connection)
        }
        listener.start(queue: queue)
        defer { listener.cancel(); accepts.finish() }
        var readyIt = availability.makeAsyncIterator()
        let listening = await readyIt.next()
        try #require(listening == true)
        let port = try #require(listener.port)
        let upstream = URL(string: "http://127.0.0.1:\(port.rawValue)/fixture.mkv")!
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("read-clock-\(UUID())", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let h = Wire.Harness(folder: dir, persistHistory: false, origin: try CacheOrigin(), base: upstream)
        let c = h.c, state = c.bufferStatus
        let total = (3 << 20) + 1
        let cache = RemoteMediaCache(root: h.root, capacity: 16 << 20, blockSize: 64 << 10,
                                     minimumFreeSpace: 0, freeSpace: { _ in 1 << 30 }, clock: { time.now() })
        c.remoteCache = cache
        h.engine.reads = false
        // Routing and observation are the production ones; only the native playback engine is replaced.
        let stable = URL(string: "https://media.invalid/fixture.mkv")!
        c.drives = CacheDrive(stable: stable, target: upstream,
                              version: .init(size: Int64(total), etag: "\"clock-v1\""), includesAuthorization: false)
        do {
            // Route creation and observation really belong to the coordinator. Avoid the unrelated open-time
            // drive probes: this server intentionally sends its body only as directed below.
            let prepared = await c.makeRemoteCacheRoute(stable: MediaSource(url: stable, kind: .url),
                resolved: MediaSource(url: upstream, kind: .url), driveID: "fixture-drive", requiresRequestAuth: false,
                engine: .mpv, web: nil, token: c.generation,
                prefetchedVersion: .init(size: Int64(total), etag: "\"clock-v1\""))
            let route = try #require(prepared)
            let local = route.source.url
            print("read-clock fixture: real coordinator route prepared")
            #expect(RemoteCacheRouting.isCacheAddress(local))
            let localPort = try #require(local.port.flatMap(UInt16.init(exactly:)).flatMap(NWEndpoint.Port.init(rawValue:)))
            let beat = Beat()
            state.readBeatSleep = { try await beat.sleep() }
            state.useClock { time.now() }
            state.begin(generation: c.generation, fileSizeBytes: Int64(total), durationSeconds: 20,
                        usesRemoteCache: true, isPersistentCache: false)
            // There is no native buffering event before the origin's response: the opening route owns its beat.
            c.adoptRemoteCacheRoute(route)
            let downstream = try await Wire.connectLoopbackClient(port: localPort, on: queue)
            defer { downstream.cancel() }
            try await Wire.sendBytes(Data("GET \(local.path) HTTP/1.1\r\nHost: 127.0.0.1:\(localPort.rawValue)\r\nRange: bytes=0-\r\nConnection: close\r\n\r\n".utf8), on: downstream)
            print("read-clock fixture: proxy GET submitted")
            var it = connections.makeAsyncIterator()
            let incoming = await it.next()
            let origin = try #require(incoming)
            defer { origin.cancel() }
            print("read-clock fixture: origin connection accepted")
            var request = Data()
            let separator = Data("\r\n\r\n".utf8)
            while request.range(of: separator) == nil {
                let (chunk, ended) = try await Wire.receiveChunk(on: origin)
                if let chunk { request.append(chunk) }
                if ended { throw URLError(.badServerResponse) }
            }
            #expect(String(decoding: request, as: UTF8.self).lowercased().contains("range: bytes=0-"))
            try await fire(beat, state)
            #expect(state.readBytesPerSecond == 0 && state.waitingForDataSince == nil && state.secondsWithoutData() == nil, "GET is on the wire; its first byte has not arrived")
            // The native loading phase, unlike buffering, must preserve opening observation without arming the offer.
            state.updateMPV(generation: c.generation, forwardBytes: nil, cacheSeconds: nil, rawInputBytesPerSecond: nil,
                            cacheSpeedBytesPerSecond: nil, fileSizeBytes: nil, durationSeconds: nil, videoBitrate: nil,
                            audioBitrate: nil, isBuffering: false, cacheEOF: false, playbackLoading: true)
            time.step(1.25); try await fire(beat, state)
            #expect(!state.isBuffering && state.waitingForDataSince == 100 && state.secondsWithoutData() == 1.25)
            // The native buffering phase begins later; the offer must not start counting during the initial open.
            snapshot(state, c.generation)
            let response = "HTTP/1.1 206 Partial Content\r\nContent-Range: bytes 0-\(total - 1)/\(total)\r\nContent-Length: \(total)\r\nContent-Type: video/x-matroska\r\nETag: \"clock-v1\"\r\nConnection: close\r\n\r\n"
            // Let URLSession sniff/accept the response before expecting proxy headers. Consume the seed body,
            // including any bytes coalesced with headers, before releasing the measured second chunk.
            let seed = 128 << 10
            try await Wire.sendBytes(Data(response.utf8) + Data(repeating: 27, count: seed), on: origin)
            var header = Data()
            func receivedSeed() -> Int {
                guard let marker = header.range(of: separator) else { return -1 }
                return header.count - marker.upperBound
            }
            while receivedSeed() < seed {
                let (chunk, ended) = try await Wire.receiveChunk(on: downstream)
                if let chunk { header.append(chunk) }
                if ended { throw URLError(.badServerResponse) }
            }
            #expect(receivedSeed() == seed)
            #expect(String(decoding: header.prefix(128), as: UTF8.self).contains("206"))
            print("read-clock fixture: 206 and bootstrap bytes received through the real proxy")
            func pulse() async throws { try await fire(beat, state) }
            func sendBody(_ count: Int) async throws {
                try await Wire.sendBytes(Data(repeating: 27, count: count), on: origin)
                var received = 0
                while received < count {
                    let (chunk, ended) = try await Wire.receiveChunk(on: downstream)
                    received += chunk?.count ?? 0
                    if ended && received < count { throw URLError(.networkConnectionLost) }
                }
                #expect(received == count)
            }

            time.step(1)
            try await sendBody((384 << 10) - seed)
            let stampChanges = OSAllocatedUnfairLock(initialState: 0)
            let lastByteInstant = time.now()
            let positive = await observe { (state.upstreamReadBytesPerSecond ?? 0) > 0 }
            try #require(positive, "the shipped coordinator observation saw real origin bytes")
            // Sample without mpv events or another origin byte. Prefix is real; silence follows the owner's 15 s trace.
            for second in 1...20 {
                time.step(1)
                try await pulse()
                if [2, 5, 10, 15].contains(second) {
                    print("speed-trace silence=\(second) B/s=\(String(describing: state.readBytesPerSecond)) waiting=\(String(describing: state.secondsWithoutData()))")
                    #expect(state.waitingForDataSince == lastByteInstant && state.secondsWithoutData() == Double(second))
                    if second == 2 {
                        // Same origin/identity, two independent registrations. The unscoped reading shows the
                        // old owner's real traffic while the new registration has not issued its own GET.
                        let nextURL = try #require(await cache.localURL(for: route.main))
                        let shared = try #require(await cache.fetcher(for: nextURL))
                        #expect(shared === c.remoteCacheFetcher && nextURL != route.source.url)
                        let aggregate = await shared.readMeasurement()
                        let nextItem = await shared.readMeasurement(for: nextURL)
                        #expect(aggregate.bytesPerSecond > 0 && aggregate.waitingSince == lastByteInstant)
                        #expect(nextItem.bytesPerSecond == 0 && nextItem.waitingSince == nil)
                        await cache.release(nextURL)
                        withObservationTracking { _ = state.waitingForDataSince } onChange: {
                            stampChanges.withLock { $0 += 1 }
                        }
                    }
                    #expect(stampChanges.withLock { $0 } == 0, "quiet ticks must not publish the same time again")
                    #expect(state.shouldOfferBufferAhead && state.isReadBelowBitrate, "silent waiting time counts despite the trailing speed window")
                    if second >= 5 { #expect(state.readBytesPerSecond == 0, "at silence \(second)s") }
                }
            }
            try await sendBody(1 << 20)
            time.step(0.125)
            try await pulse()
            #expect((state.readBytesPerSecond ?? 0) > 0)
            #expect(stampChanges.withLock { $0 } == 1, "the next bytes really clear the published time")
            #expect(state.waitingForDataSince == nil && state.secondsWithoutData() == nil)
            for _ in 1...20 { time.step(1); try await pulse() }
            #expect(state.readBytesPerSecond == 0)
            try await sendBody(1 << 20)
            time.step(0.125)
            try await pulse()
            #expect((state.readBytesPerSecond ?? 0) > 0)
            #expect(state.waitingForDataSince == nil && state.secondsWithoutData() == nil)
            try await sendBody(total - (384 << 10) - (2 << 20))
            try await pulse()
            #expect(state.secondsWithoutData() == nil, "the last promised byte completed the file")
            state.updateMPV(generation: c.generation, forwardBytes: 0, cacheSeconds: 0, rawInputBytesPerSecond: 9_000_000,
                            cacheSpeedBytesPerSecond: 9_000_000, fileSizeBytes: nil, durationSeconds: nil,
                            videoBitrate: nil, audioBitrate: nil, isBuffering: false, cacheEOF: true)
            if state.readBeatIsRunning { time.step(5); try await pulse() }
            #expect(!state.readBeatIsRunning && state.secondsWithoutData() == nil, "EOF with an empty trailing window owns no beat")
            await c.shutdown()
            #expect(!state.readBeatIsRunning && state.secondsWithoutData() == nil)
        } catch {
            await c.shutdown()
            h.c.library.close()
            throw error
        }
        h.c.library.close()
    }

    @Test func directSnapshotNeedsMovementAndStopsSamplingWhenThereIsNothingToMeasure() async throws {
        let time = Time(), beat = Beat()
        let state = PlaybackBufferState(clock: { time.now() })
        state.readBeatSleep = { try await beat.sleep() }
        state.begin(generation: 1, fileSizeBytes: 100_000_000, durationSeconds: 100,
                    usesRemoteCache: false, isPersistentCache: false)
        state.configureReadMeter(enabled: true, fetcher: nil)
        func feed(_ bytes: Int64, _ seconds: Double, _ raw: Double, _ cache: Double, stalled: Bool = true, paused: Bool = false) {
            state.updateMPV(generation: 1, forwardBytes: bytes, cacheSeconds: seconds, rawInputBytesPerSecond: raw,
                            cacheSpeedBytesPerSecond: cache, fileSizeBytes: nil, durationSeconds: nil, videoBitrate: nil,
                            audioBitrate: nil, isBuffering: stalled, cacheEOF: false, playbackPaused: paused)
        }
        feed(0, 0, 9_000_000, 8_000_000)
        #expect(state.readBytesPerSecond == 9_000_000)
        time.step(1); try await fire(beat, state)
        #expect(state.readBytesPerSecond == 9_000_000)
        // Repeating the same four numbers must not renew them.
        feed(0, 0, 9_000_000, 8_000_000)
        time.step(1); try await fire(beat, state)
        #expect(state.readBytesPerSecond == nil && state.secondsWithoutData() == 2)
        #expect(state.recentAverageReadBytesPerSecond == 0 && state.isReadBelowBitrate)
        #expect(state.shouldOfferBufferAhead && state.estimatedWaitSeconds(forTargetSeconds: 60) == nil)
        let frozenStamp = state.waitingForDataSince
        time.step(0.375)  // No model beat or telemetry update.
        #expect(state.waitingForDataSince == frozenStamp && state.secondsWithoutData() == 2.375)
        state.setLiveStream(true); #expect(!state.shouldOfferBufferAhead)
        state.setLiveStream(false)
        let changes: [(Int64, Double, Double, Double)] = [
            (1, 0, 9_000_000, 8_000_000), (1, 2, 9_000_000, 8_000_000),
            (1, 2, 7_000_000, 8_000_000), (1, 2, 7_000_000, 7_500_000)]
        for (bytes, seconds, raw, cache) in changes {
            feed(bytes, seconds, raw, cache)
            #expect(state.waitingForDataSince == nil && state.secondsWithoutData() == nil && state.readBytesPerSecond == raw)
            time.step(1); try await fire(beat, state)
            #expect(state.secondsWithoutData() == 1 && state.readBytesPerSecond == raw)
        }
        feed(1, 2, 7_000_000, 7_500_000, stalled: false, paused: true)
        #expect(!state.readBeatIsRunning && state.secondsWithoutData() == nil)
        let stopped = await observe { beat.next == nil }
        #expect(stopped, "pause cancels an outstanding sleep")
        feed(2, 2, 7_000_000, 7_500_000, stalled: false)
        #expect(state.readBeatIsRunning)
        time.step(3); try await fire(beat, state)
        #expect(!state.readBeatIsRunning && state.readBytesPerSecond == nil && state.secondsWithoutData() == nil)
        feed(3, 2, 7_000_000, 7_500_000)
        let waiting = await observe { beat.next != nil }
        try #require(waiting)
        let oldSignal = beat.next
        state.begin(generation: 2, fileSizeBytes: 1000, durationSeconds: 2, usesRemoteCache: false, isPersistentCache: false)
        state.configureReadMeter(enabled: false, fetcher: nil)  // same mode installed by startMPV for a local file
        oldSignal?.finish()
        snapshot(state, 1)
        #expect(!state.readBeatIsRunning && state.generation == 2)
        #expect(state.readBytesPerSecond == nil && state.secondsWithoutData() == nil)
        snapshot(state, 2)
        #expect(!state.readBeatIsRunning, "a local item never creates the network read beat")
        state.reset()
        #expect(!state.readBeatIsRunning && state.secondsWithoutData() == nil)
    }

    private struct Gate: Sendable {
        let channel = AsyncStream<Void>.makeStream()
        func open() { channel.continuation.finish() }
        func wait() async { for await _ in channel.stream {} }
    }

    @Test func anOvertakenSpeedSampleStillDeliversTheProgressWritersLead() {
        let state = PlaybackBufferState(clock: { 100 })
        state.begin(generation: 1, fileSizeBytes: 2048, durationSeconds: 4, usesRemoteCache: true, isPersistentCache: false)
        state.updateRemoteCache(generation: 1, measurement: .init(sequence: 9, bytesPerSecond: 512, waitingSince: nil))
        state.updateRemoteCache(generation: 1, measurement: .init(sequence: 8, bytesPerSecond: 99, waitingSince: 92), leadBytes: 256)
        #expect(state.byteCacheAheadBytes == 256 && state.readBytesPerSecond == 512 && state.waitingForDataSince == nil)
        state.updateRemoteCache(generation: 0, measurement: .init(sequence: 11, bytesPerSecond: 42, waitingSince: 85), leadBytes: 999)
        #expect(state.byteCacheAheadBytes == 256 && state.readBytesPerSecond == 512)
    }

    @Test func unchangedCountersOnResumeDoNotChargePausedTimeOnEitherRoute() {
        for cached in [false, true] {
            let time = Time()
            let state = PlaybackBufferState(clock: { time.now() })
            state.begin(generation: 7, fileSizeBytes: 4096, durationSeconds: 3, usesRemoteCache: cached, isPersistentCache: false)
            state.configureReadMeter(enabled: true, fetcher: nil)
            func feed(paused: Bool) {
                state.updateMPV(generation: 7, forwardBytes: 0, cacheSeconds: 0, rawInputBytesPerSecond: 512,
                                cacheSpeedBytesPerSecond: 512, fileSizeBytes: nil, durationSeconds: nil,
                                videoBitrate: nil, audioBitrate: nil, isBuffering: !paused, cacheEOF: false, playbackPaused: paused)
            }
            feed(paused: false)
            if cached { state.updateRemoteCache(generation: 7, measurement: .init(sequence: 1, bytesPerSecond: 0, waitingSince: 100)) }
            time.step(3); feed(paused: false)
            #expect(state.waitingForDataSince == 100)
            feed(paused: true); time.step(100)
            #expect(state.secondsWithoutData() == nil)
            let resumed = time.now(); feed(paused: false)
            if !cached { #expect(state.readBytesPerSecond == nil, "resuming unchanged counters must not resurrect the stale input rate") }
            #expect(state.waitingForDataSince == nil && state.secondsWithoutData() == nil, "resuming identical counters is not 103 seconds of transfer silence")
            time.step(1); feed(paused: false)
            #expect(state.waitingForDataSince == resumed && state.secondsWithoutData() == 1)
            let sought = time.now(); state.noteSeek(); feed(paused: false)
            #expect(state.waitingForDataSince == nil)
            if !cached { #expect(state.readBytesPerSecond == nil, "a seek is not movement of any of mpv's read counters") }
            time.step(1); feed(paused: false)
            #expect(state.waitingForDataSince == sought && state.secondsWithoutData() == 1)
            state.reset()
        }
    }

    @Test func anOldPositiveCachedRateCannotReappearAfterPause() {
        let time = Time()
        let state = PlaybackBufferState(clock: { time.now() })
        state.begin(generation: 1, fileSizeBytes: 4096, durationSeconds: 30,
                    usesRemoteCache: true, isPersistentCache: false)
        func feed(_ paused: Bool) {
            state.updateMPV(generation: 1, forwardBytes: 0, cacheSeconds: 0,
                            rawInputBytesPerSecond: 12345, cacheSpeedBytesPerSecond: 12345,
                            fileSizeBytes: nil, durationSeconds: nil, videoBitrate: nil, audioBitrate: nil,
                            isBuffering: !paused, cacheEOF: false, playbackPaused: paused)
        }
        feed(false)
        state.updateRemoteCache(generation: 1, measurement: .init(sequence: 1, bytesPerSecond: 10000, waitingSince: nil))
        #expect(state.readBytesPerSecond == 10000)
        feed(true); time.step(100)
        #expect(state.readBytesPerSecond == nil)
        feed(false)
        #expect(state.readBytesPerSecond == nil, "a positive cached reading from before pause must not be republished")
        state.updateRemoteCache(generation: 1, measurement: .init(sequence: 2, bytesPerSecond: 10000,
                                                                  waitingSince: nil, sampledAt: 100))
        #expect(state.readBytesPerSecond == nil, "a delayed actor result sampled before resume is still stale")
        state.updateRemoteCache(generation: 1, measurement: .init(sequence: 3, bytesPerSecond: 0,
                                                                  waitingSince: nil, sampledAt: time.now()))
        #expect(state.readBytesPerSecond == 0)
        state.reset()
    }

    @Test func waitingStartsWithTheRealGetAndContinuesThroughRetryBackoff() async throws {
        let time = Time(), beat = Beat()
        let url = URL(string: "https://media.invalid/clock-retry.mkv")!
        let total = 64 * 1024
        let identity = RemoteCacheIdentity.directURL(url, totalLength: Int64(total), validator: .etag("\"clock-v1\""))
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("read-retry-\(UUID())", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = RemoteByteStore(root: dir, capacity: 1 << 20, blockSize: Int64(total),
                                    minimumFreeSpace: 0, freeSpace: { _ in 1 << 30 })
        let started = Gate(), failFirst = Gate(), backingOff = Gate(), retry = Gate()
        let secondRequest = Gate(), resume = Gate()
        defer { failFirst.open(); retry.open(); resume.open() }
        let calls = OSAllocatedUnfairLock(initialState: 0)
        let fetcher = RemoteRangeFetcher(identity: identity, store: store, clock: { time.now() },
            transport: .init(send: { request in
                let attempt = calls.withLock { $0 += 1; return $0 }
                if attempt == 1 {
                    started.open(); await failFirst.wait()
                    throw RemoteCacheFetchError.timedOut
                }
                secondRequest.open(); await resume.wait()
                let headers = HTTPURLResponse(url: url, statusCode: 206, httpVersion: nil, headerFields: [
                    "Content-Range": "bytes 0-\(total - 1)/\(total)", "Content-Length": "\(total)", "ETag": "\"clock-v1\""])!
                let sent = OSAllocatedUnfairLock(initialState: false)
                return RemoteCacheHTTPExchange(response: headers, next: {
                    sent.withLock { seen in
                        if seen { return nil }
                        seen = true
                        return Data(repeating: 11, count: total)
                    }
                }, cancel: {})
            }), sleep: { delay in
                #expect(delay == .milliseconds(500))
                backingOff.open(); await retry.wait()
            })
        let state = PlaybackBufferState(clock: { time.now() })
        state.readBeatSleep = { try await beat.sleep() }
        state.begin(generation: 1, fileSizeBytes: Int64(total), durationSeconds: 2, usesRemoteCache: true, isPersistentCache: false)
        state.configureReadMeter(enabled: true, fetcher: fetcher)
        defer { state.reset() }
        snapshot(state, 1)
        #expect(state.readBytesPerSecond == 0 && state.secondsWithoutData() == nil)
        let reader = await fetcher.beginReader(upstream: .init(url: url), persistent: false)
        let open = Task { try await fetcher.open(reader, method: "GET", rangeHeader: "bytes=0-", range: 0..<Int64(total)) }
        await started.wait()
        let firstRequest = time.now()
        time.step(0.75); try await fire(beat, state)
        #expect(state.waitingForDataSince == nil && state.secondsWithoutData() == nil)
        time.step(1.25); try await fire(beat, state)
        #expect(state.readBytesPerSecond == 0 && state.secondsWithoutData() == 2)
        #expect(state.shouldOfferBufferAhead && state.estimatedWaitSeconds(forTargetSeconds: 60) == nil)
        failFirst.open(); await backingOff.wait()
        time.step(2); try await fire(beat, state)
        #expect(state.waitingForDataSince == firstRequest && state.secondsWithoutData() == 4 && state.readBytesPerSecond == 0)
        retry.open(); await secondRequest.wait()
        time.step(1); try await fire(beat, state)
        #expect(state.waitingForDataSince == firstRequest && state.secondsWithoutData() == 5, "the same waiting block spans both GETs")
        resume.open()
        _ = try await open.value
        var bytes = Data()
        while let chunk = try await fetcher.read(reader) { bytes.append(chunk) }
        #expect(bytes == Data(repeating: 11, count: total) && calls.withLock { $0 } == 2)
        #expect(await fetcher.readMeasurement().waitingSince == nil)
        await fetcher.endReader(reader)
        await fetcher.unregister()
    }
}
