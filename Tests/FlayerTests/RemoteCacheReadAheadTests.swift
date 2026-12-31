import Foundation
import Testing
@testable import Flayer

@Suite("Remote file read-ahead", .serialized, .timeLimit(.minutes(1)))
struct RemoteCacheReadAheadTests {
    private static let mib: Int64 = 1024 * 1024
    private static let legacyHighWater = 2 * mib
    private static let targetBytes = 6 * mib

    @Test func pausedReaderPersistsThroughTheHorizonOnOneUpstreamAndCloseReleasesIt() async throws {
        let fixture = try await Fixture.start(size: 12 * Self.mib)
        defer { fixture.close() }
        let horizon = AsyncStream<(position: Int64, anchor: Int64)>.makeStream(bufferingPolicy: .bufferingNewest(1))
        defer { horizon.continuation.finish() }
        var reached = horizon.stream.makeAsyncIterator()
        var completions = fixture.drive.finishedRequests.makeAsyncIterator()

        let store = try await withReader(fixture, onPacing: { position, anchor in
            if position - anchor >= Self.targetBytes { horizon.continuation.yield((position, anchor)) }
        }) { fetcher, _, store in
            // Leave the cursor at byte zero after response headers, as with a paused consumer.
            let pause = try await Self.requirePacing(await reached.next(), fetcher, store, fixture.identity)
            #expect(pause.anchor == 0)
            #expect(pause.position == Self.targetBytes)
            await fetcher.flushEnqueuedWrites()
            #expect(await store.coveredRanges(for: fixture.identity) == [0..<Self.targetBytes])
            #expect(await store.usage() == Self.targetBytes)
            let status = try #require(await fetcher.readAheadStatus())
            #expect(status.leadBytes == Self.targetBytes)
            #expect(status.horizonReached)
            let upstream = fixture.drive.snapshot()
            #expect(upstream.requests.map(\.range) == ["bytes=0-"])
            #expect(upstream.activeGETCount == 1)
            #expect(upstream.bytesSent >= Self.targetBytes)
        }

        let closed = try #require(await completions.next())
        #expect(closed.range == "bytes=0-")
        #expect(closed.bytesSent < fixture.drive.size, "Closing must stop the transfer before EOF")
        #expect(fixture.drive.snapshot().activeGETCount == 0)
        #expect(fixture.drive.snapshot().requests.count == 1)
        // Shrinking after close can evict the formerly pinned entry only if both leases were released.
        await store.configure(enabled: true, capacity: Self.mib)
        #expect(await store.usage() == 0)
    }

    /// The horizon grows on disk while the run's memory stays at the legacy window (plus the block being filled).
    @Test func theHorizonGrowsOnDiskWhileTheRunsMemoryStaysAtTheLegacyWindow() async throws {
        let fixture = try await Fixture.start(size: 12 * Self.mib)
        defer { fixture.close() }
        let horizon = AsyncStream<(position: Int64, anchor: Int64)>.makeStream(bufferingPolicy: .bufferingNewest(1))
        defer { horizon.continuation.finish() }
        var reached = horizon.stream.makeAsyncIterator()
        _ = try await withReader(fixture, onPacing: { position, anchor in
            if position - anchor >= Self.targetBytes { horizon.continuation.yield((position, anchor)) }
        }) { fetcher, _, store in
            _ = try await Self.requirePacing(await reached.next(), fetcher, store, fixture.identity)
            await fetcher.flushEnqueuedWrites()
            let status = try #require(await fetcher.readAheadStatus())
            #expect(status.leadBytes >= Self.targetBytes, "the lead is the whole horizon")
            let held = try #require(await fetcher.heldBufferBytes())
            #expect(held <= Self.legacyHighWater + Self.mib, "held in memory: \(held) bytes of a \(status.leadBytes)-byte lead")
        }
    }

    @Test func cancellingBlockedReadReleasesTheUpstreamAndWriteQueue() async throws {
        // Deliver the first 64 KiB chunk promptly so URLSession delivers response headers, then
        // delay the second 64 KiB chunk past this test's deadline so the follow-up read blocks
        // deterministically on `.bytes(at: 0)`.
        let profile = BufferBenchmarkDrive.Profile.alternating(
            fastBytesPerSecond: 64 * 1024 / 0.05, fastSeconds: 0.05,
            slowBytesPerSecond: 1024, slowSeconds: 120
        )
        let fixture = try await Fixture.start(size: 8 * Self.mib, profile: profile)
        defer { fixture.close() }
        let waiting = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
        defer { waiting.continuation.finish() }
        var readerWaits = waiting.stream.makeAsyncIterator()
        var completions = fixture.drive.finishedRequests.makeAsyncIterator()

        let store = try await withReader(fixture, onBlockWait: { wait in
            if case .bytes(at: 0) = wait { waiting.continuation.yield(()) }
        }) { fetcher, reader, _ in
            // Consume the initial 64 KiB chunk (less than one 1 MiB store block).
            let first = try #require(try await fetcher.read(reader))
            #expect(first.count == 64 * 1024)
            await fetcher.didHandOff(reader, count: first.count)

            let read = Task { try await fetcher.read(reader) }
            defer { read.cancel() }
            try #require(await readerWaits.next() != nil)
            read.cancel()
            switch await read.result {
            case .success:
                Issue.record("A cancelled reader returned instead of leaving its pending byte wait")
            case .failure(let error):
                #expect(error is CancellationError)
            }
        }

        let closed = try #require(await completions.next())
        #expect(closed.bytesSent == 64 * 1024)
        #expect(fixture.drive.snapshot().activeGETCount == 0)
        #expect(fixture.drive.snapshot().requests.count == 1)
        #expect(await store.usage() == 0)
        #expect(!FileManager.default.fileExists(atPath: fixture.cacheRoot.path))
    }

    @Test func cancellingBlockedOpenReleasesTheUpstreamAndHostPermit() async throws {
        // Hold the first body chunk for 64 s so URLSession keeps the open waiting after headers arrive.
        let fixture = try await Fixture.start(size: 8 * Self.mib, bytesPerSecond: 1024)
        defer { fixture.close() }
        var started = fixture.drive.startedRequests.makeAsyncIterator()
        var completions = fixture.drive.finishedRequests.makeAsyncIterator()

        let store = RemoteByteStore(root: fixture.cacheRoot, capacity: 16 * Self.mib, blockSize: Self.mib,
                                    minimumFreeSpace: 0, freeSpace: { _ in 1 << 30 })
        let transport = RemoteCacheHTTPTransport.live()
        let fetcher = RemoteRangeFetcher(identity: fixture.identity, store: store, transport: transport,
                                         graceDuration: .zero,
                                         pacingHighWater: Self.legacyHighWater, pacingLowWater: Self.mib,
                                         readAhead: RemotePlaybackReadAhead(bitrateBitsPerSecond: Double(Self.targetBytes * 8),
                                                                           targetSeconds: 1))
        let url = fixture.drive.fileURL
        let reader = await fetcher.beginReader(upstream: .init(url: url), persistent: true, acknowledgeDelivery: true)
        let openTask = Task {
            try await fetcher.open(reader, method: "GET", rangeHeader: "bytes=0-", range: 0..<fixture.drive.size)
        }
        // Wait until the server actually accepted the GET before cancelling open.
        let accepted = try #require(await started.next())
        #expect(accepted.method == "GET")
        openTask.cancel()
        switch await openTask.result {
        case .success:
            Issue.record("A cancelled open returned instead of throwing CancellationError")
        case .failure(let error):
            #expect(error is CancellationError)
        }
        await fetcher.endReader(reader)
        await fetcher.unregister()
        let closed = try #require(await completions.next())
        #expect(closed.bytesSent == 0)
        #expect(fixture.drive.snapshot().activeGETCount == 0)
        let origin = try #require(RemoteCacheHostScheduler.originKey(for: url))
        let scheduler = try #require(transport.hostScheduler)
        for _ in 0..<3_000 {
            if scheduler.inFlightCount(for: origin) == 0 { break }
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
        #expect(scheduler.inFlightCount(for: origin) == 0)
        #expect(!scheduler.hasActivePlayer(for: origin))
        #expect(!scheduler.isWaitingForPlayerFirstByte(for: origin))
        #expect(await store.usage() == 0)
        #expect(!FileManager.default.fileExists(atPath: fixture.cacheRoot.path))
    }

    @Test func fileLargerThanCapacityStreamsEveryByteThroughEOF() async throws {
        let fixture = try await Fixture.start(size: 8 * Self.mib + 37)
        defer { fixture.close() }
        let capacity = 2 * Self.mib

        let store = try await withReader(fixture, capacity: capacity) { fetcher, reader, _ in
            var received = Data()
            while let chunk = try await fetcher.read(reader) {
                received.append(chunk)
                await fetcher.didHandOff(reader, count: chunk.count)
            }
            #expect(received == fixture.payload)
            #expect(await fetcher.didEndBodyEarly() == false)
        }

        let upstream = fixture.drive.snapshot()
        #expect(upstream.requests.map(\.range) == ["bytes=0-"])
        #expect(upstream.bytesSent == fixture.drive.size)
        let usage = await store.usage()
        #expect(usage > 0)
        #expect(usage <= capacity)
    }

    @Test func historyOffUsesTheMemoryWindowAndLeavesNoCacheDirectory() async throws {
        let fixture = try await Fixture.start(size: 9 * Self.mib)
        defer { fixture.close() }
        let paced = AsyncStream<(position: Int64, anchor: Int64)>.makeStream(bufferingPolicy: .bufferingNewest(1))
        defer { paced.continuation.finish() }
        var pauses = paced.stream.makeAsyncIterator()

        let store = try await withReader(fixture, history: false, onPacing: { position, anchor in
            paced.continuation.yield((position, anchor))
        }) { fetcher, reader, store in
            let pause = try await Self.requirePacing(await pauses.next(), fetcher, store, fixture.identity)
            #expect(pause.anchor == 0)
            #expect(pause.position == Self.legacyHighWater)
            #expect(await store.usage() == 0)
            #expect(!FileManager.default.fileExists(atPath: fixture.cacheRoot.path))
            var received = Data()
            while let chunk = try await fetcher.read(reader) {
                received.append(chunk)
                await fetcher.didHandOff(reader, count: chunk.count)
            }
            #expect(received == fixture.payload)
        }

        #expect(fixture.drive.snapshot().requests.map(\.range) == ["bytes=0-"])
        #expect(await store.usage() == 0)
        #expect(!FileManager.default.fileExists(atPath: fixture.cacheRoot.path))
    }

    @Test func nonWritableStoreWithPersistentReaderStopsAtMemoryWindowAndWritesNothing() async throws {
        let fixture = try await Fixture.start(size: 9 * Self.mib)
        defer { fixture.close() }
        let paced = AsyncStream<(position: Int64, anchor: Int64)>.makeStream(bufferingPolicy: .bufferingNewest(1))
        defer { paced.continuation.finish() }
        var pauses = paced.stream.makeAsyncIterator()

        let store = try await withReader(fixture, history: true, storeWritable: false, onPacing: { position, anchor in
            paced.continuation.yield((position, anchor))
        }) { fetcher, reader, store in
            let pause = try await Self.requirePacing(await pauses.next(), fetcher, store, fixture.identity)
            #expect(pause.anchor == 0)
            #expect(pause.position <= Self.legacyHighWater + Self.mib)
            await fetcher.flushEnqueuedWrites()
            #expect(await store.usage() == 0)
            #expect(!FileManager.default.fileExists(atPath: fixture.cacheRoot.path))
            var received = Data()
            while let chunk = try await fetcher.read(reader) {
                received.append(chunk)
                await fetcher.didHandOff(reader, count: chunk.count)
            }
            #expect(received == fixture.payload)
        }

        #expect(fixture.drive.snapshot().requests.map(\.range) == ["bytes=0-"])
        #expect(await store.usage() == 0)
        #expect(!FileManager.default.fileExists(atPath: fixture.cacheRoot.path))
    }

    @Test func freeSpaceFloorCapsDiskReadAheadAndStreamsThroughEOF() async throws {
        let fixture = try await Fixture.start(size: 8 * Self.mib)
        defer { fixture.close() }
        let store = try await withReader(fixture, capacity: 16 * Self.mib, minimumFreeSpace: 4 * Self.mib,
                                         freeSpaceBytes: 4 * Self.mib) { fetcher, reader, store in
            var received = Data()
            while let chunk = try await fetcher.read(reader) {
                received.append(chunk)
                await fetcher.didHandOff(reader, count: chunk.count)
            }
            #expect(received == fixture.payload)
            #expect(await store.usage() == 0)
        }
        #expect(await store.usage() == 0)
        #expect(fixture.drive.snapshot().requests.map(\.range) == ["bytes=0-"])
    }

    /// A run that stopped at its horizon and was closed by the suspension timer leaves the reader attached to it; no look-ahead run
    /// started behind the cached stretch, so the connection stayed idle for the whole disk lead.
    @Test func aRunClosedByTheSuspensionTimerIsReplacedByALookAheadRunWhileTheReaderConsumesTheDiskLead() async throws {
        let fixture = try await Fixture.start(size: 16 * Self.mib)
        defer { fixture.close() }
        let clock = VirtualTimerClock()
        // Not a whole number of blocks: the run holds a partial block in memory when it stops, as it does at any real horizon.
        let horizonBytes = 6 * Self.mib + 300 * 1024
        let horizon = AsyncStream<(position: Int64, anchor: Int64)>.makeStream(bufferingPolicy: .bufferingNewest(1))
        defer { horizon.continuation.finish() }
        var reached = horizon.stream.makeAsyncIterator()

        _ = try await withReader(fixture, capacity: 32 * Self.mib, readAheadBytes: horizonBytes, suspensionLimit: .seconds(20),
                                 timerSleep: { try await clock.sleep(for: $0) }, onPacing: { position, anchor in
            if position - anchor >= horizonBytes { horizon.continuation.yield((position, anchor)) }
        }) { fetcher, reader, store in
            _ = try await Self.requirePacing(await reached.next(), fetcher, store, fixture.identity)
            await fetcher.flushEnqueuedWrites()
            await clock.waitUntilPending(atLeast: 1)
            // The reader pauses for longer than the suspension limit (or the bitrate is so low that 8 MiB take longer): the run is closed.
            await clock.advance(by: 21)
            #expect(fixture.drive.snapshot().requests.count == 1)

            var consumed: Int64 = 0
            while consumed < 2 * Self.mib {
                let chunk = try #require(try await fetcher.read(reader))
                #expect(chunk == fixture.payload.subdata(in: Int(consumed)..<Int(consumed) + chunk.count))
                consumed += Int64(chunk.count)
                await fetcher.didHandOff(reader, count: chunk.count)
            }
            // A look-ahead run now starts at the end of the cached stretch, long before the reader gets there, on the same single connection.
            for _ in 0..<3_000 {
                if fixture.drive.snapshot().requests.count >= 2 { break }
                try? await Task.sleep(nanoseconds: 10_000_000)
            }
            let requests = fixture.drive.snapshot().requests
            #expect(requests.map(\.range) == ["bytes=0-", "bytes=\(6 * Self.mib)-"],
                    "the look-ahead run starts behind the persisted stretch while the reader is still 4 MiB before it")
            for _ in 0..<3_000 {
                if fixture.drive.snapshot().activeGETCount <= 1 { break }
                try? await Task.sleep(nanoseconds: 10_000_000)
            }
            #expect(fixture.drive.snapshot().activeGETCount <= 1, "one connection at a time: the first run is closed")
            _ = store
        }
    }

    /// When the store refuses writes (capacity, free-space floor, history off) a look-ahead run cannot persist what it fetches, so
    /// it must not start at the wide horizon trigger: it would fetch the same bytes behind the cached stretch again after every suspension timeout.
    @Test func aStoreThatRefusesWritesDoesNotMakeTheLookAheadFetchTheSameBytesEveryTimeoutCycle() async throws {
        let fixture = try await Fixture.start(size: 16 * Self.mib)
        defer { fixture.close() }
        let clock = VirtualTimerClock()
        _ = try await withReader(fixture, capacity: 4 * Self.mib, readAheadBytes: 6 * Self.mib, suspensionLimit: .seconds(20),
                                 timerSleep: { try await clock.sleep(for: $0) }) { fetcher, reader, store in
            // The first run fills the store (4 MiB) and has its next write refused.
            for _ in 0..<3_000 {
                if let status = await fetcher.readAheadStatus(), status.diskPersistenceBlocked { break }
                try? await Task.sleep(nanoseconds: 10_000_000)
            }
            await fetcher.flushEnqueuedWrites()
            await clock.waitUntilPending(atLeast: 1)
            await clock.advance(by: 21)
            var consumed: Int64 = 0
            for _ in 0..<3 {
                let target = consumed + Self.mib
                while consumed < target {
                    let chunk = try #require(try await fetcher.read(reader))
                    consumed += Int64(chunk.count)
                    await fetcher.didHandOff(reader, count: chunk.count)
                }
                await clock.advance(by: 21)
            }
            let ranges = fixture.drive.snapshot().requests.map(\.range)
            #expect(ranges.count <= 2, "the same bytes are not requested again and again: \(ranges)")
            _ = store
        }
    }

    /// A run that keeps going while the reader consumes: the persisted blocks leave memory, the reader reads them back from the store,
    /// pacing resumes at the disk low water, and the bytes are those of the file, on one connection.
    @Test func aSustainedRunStreamsTheWholeFileOnOneConnectionWhileTheReaderReadsBlocksBackFromTheStore() async throws {
        let fixture = try await Fixture.start(size: 16 * Self.mib)
        defer { fixture.close() }
        let store = try await withReader(fixture, capacity: 32 * Self.mib) { fetcher, reader, store in
            var received = Data()
            var sawRefill = false
            while let chunk = try await fetcher.read(reader) {
                received.append(chunk)
                await fetcher.didHandOff(reader, count: chunk.count)
                if !sawRefill, received.count >= 8 * Int(Self.mib) {
                    // The reader is 8 MiB in: the producer has refilled its lead up to the horizon again (pacing resumed at the low water).
                    for _ in 0..<3_000 {
                        if let status = await fetcher.readAheadStatus(), status.leadBytes >= Self.targetBytes - Self.mib { sawRefill = true; break }
                        try? await Task.sleep(nanoseconds: 10_000_000)
                    }
                    #expect(sawRefill, "the producer refills its lead after the reader consumed it")
                }
            }
            #expect(received == fixture.payload)
        }
        #expect(fixture.drive.snapshot().requests.map(\.range) == ["bytes=0-"])
        #expect(fixture.drive.snapshot().bytesSent == fixture.drive.size)
        await store.configure(enabled: true, capacity: 32 * Self.mib)
        #expect(await store.coveredRanges(for: fixture.identity).first?.lowerBound == 0)
    }

    /// A finished run that stopped with a partial tail block stays attached across idle-expiry cycles while
    /// downstream handoff has not yet crossed the look-ahead trigger, so the partial tail block is not thrown
    /// away and re-requested on every cycle; once handoff advances far enough, a single look-ahead run commits
    /// the next block and refreshes the cached stretch end. A finished run that reached EOF is likewise kept
    /// without re-fetching its unpersisted tail.
    @Test func finishedRunDoesNotRepeatedlyRefetchPartialTailBlockAcrossExpiryCycles() async throws {
        // 1. Mid-file expiry with a partial tail block: slow downstream handoff across three expiry cycles must not
        // repeatedly detach the finished run and re-request the same partial block.
        let fixture = try await Fixture.start(size: 16 * Self.mib)
        defer { fixture.close() }
        let clock = VirtualTimerClock()
        let horizonBytes = 6 * Self.mib + 300 * 1024
        let horizon = AsyncStream<(position: Int64, anchor: Int64)>.makeStream(bufferingPolicy: .bufferingNewest(1))
        defer { horizon.continuation.finish() }
        var reached = horizon.stream.makeAsyncIterator()

        _ = try await withReader(fixture, capacity: 32 * Self.mib, readAheadBytes: horizonBytes, suspensionLimit: .seconds(20),
                                 timerSleep: { try await clock.sleep(for: $0) }, onPacing: { position, anchor in
            if position - anchor >= horizonBytes { horizon.continuation.yield((position, anchor)) }
        }) { fetcher, reader, store in
            _ = try await Self.requirePacing(await reached.next(), fetcher, store, fixture.identity)
            await fetcher.flushEnqueuedWrites()
            await clock.waitUntilPending(atLeast: 1)
            await clock.advance(by: 21)
            #expect(fixture.drive.snapshot().requests.map(\.range) == ["bytes=0-"])

            // Consume three cached blocks while downstream handoff stays short of the look-ahead trigger across three expiry cycles.
            var consumed: Int64 = 0
            for _ in 0..<3 {
                let chunk = try #require(try await fetcher.read(reader))
                #expect(chunk == fixture.payload.subdata(in: Int(consumed)..<Int(consumed) + chunk.count))
                consumed += Int64(chunk.count)
                await fetcher.didHandOff(reader, count: 128 * 1024)
                await clock.advance(by: 21)
            }
            #expect(fixture.drive.snapshot().requests.map(\.range) == ["bytes=0-"],
                    "slow handoff across three expiry cycles must not re-request the partial tail block")

            // Once handoff crosses the look-ahead trigger, one look-ahead run starts at 6 MiB and advances the cached stretch.
            await fetcher.didHandOff(reader, count: Int(consumed) - 3 * 128 * 1024)
            let nextChunk = try #require(try await fetcher.read(reader))
            #expect(nextChunk == fixture.payload.subdata(in: Int(consumed)..<Int(consumed) + nextChunk.count))
            consumed += Int64(nextChunk.count)
            await fetcher.didHandOff(reader, count: nextChunk.count)

            for _ in 0..<3_000 {
                if fixture.drive.snapshot().requests.count >= 2 { break }
                try? await Task.sleep(nanoseconds: 10_000_000)
            }
            for _ in 0..<3_000 {
                let ranges = await store.coveredRanges(for: fixture.identity)
                if let first = ranges.first, first.upperBound >= 9 * Self.mib { break }
                try? await Task.sleep(nanoseconds: 10_000_000)
            }
            await fetcher.flushEnqueuedWrites()
            await clock.waitUntilPending(atLeast: 1)
            await clock.advance(by: 21)

            // Reading the next block after Run 2 expires must refresh stretchEnd past 6 MiB rather than re-requesting 6 MiB.
            let afterSecondExpiry = try #require(try await fetcher.read(reader))
            #expect(afterSecondExpiry == fixture.payload.subdata(in: Int(consumed)..<Int(consumed) + afterSecondExpiry.count))
            await fetcher.didHandOff(reader, count: afterSecondExpiry.count)
            await clock.advance(by: 21)

            let ranges = fixture.drive.snapshot().requests.map(\.range)
            #expect(ranges.filter { $0 == "bytes=\(6 * Self.mib)-" }.count == 1,
                    "block 6 must be requested only once, not repeated across expiry cycles: \(ranges)")
        }

        // 2. A finished run that already reached EOF with an unpersisted partial final block keeps serving from
        // its memory tail without any second upstream request across expiry cycles.
        let eofFixture = try await Fixture.start(size: 6 * Self.mib + 300 * 1024)
        defer { eofFixture.close() }
        let eofClock = VirtualTimerClock()
        _ = try await withReader(eofFixture, capacity: 6 * Self.mib, readAheadBytes: 8 * Self.mib, suspensionLimit: .seconds(20),
                                 timerSleep: { try await eofClock.sleep(for: $0) }) { fetcher, reader, _ in
            for _ in 0..<3_000 {
                if let status = await fetcher.readAheadStatus(), status.reachedEOF { break }
                try? await Task.sleep(nanoseconds: 10_000_000)
            }
            await fetcher.flushEnqueuedWrites()
            await eofClock.advance(by: 21)
            var received = Data()
            while let chunk = try await fetcher.read(reader) {
                received.append(chunk)
                await fetcher.didHandOff(reader, count: chunk.count)
                await eofClock.advance(by: 21)
            }
            #expect(received == eofFixture.payload)
            #expect(eofFixture.drive.snapshot().requests.map(\.range) == ["bytes=0-"])
        }
    }

    /// Seeking forward into bytes already persisted on disk reads them from the store without re-requesting
    /// the cached range, both when an existing run is still live (seamless takeover at the horizon) and when
    /// the prior reader closed first (look-ahead starts at the end of the cached stretch).
    @Test func seekingForwardInsideCachedDiskHorizonReadsFromDiskWithoutRefetchingCachedBytes() async throws {
        // 1. Open-before-close forward seek: reader2 reads 3..<6 MiB from disk and takes over the live run at 6 MiB.
        let liveFixture = try await Fixture.start(size: 16 * Self.mib)
        defer { liveFixture.close() }
        let liveStore = RemoteByteStore(root: liveFixture.cacheRoot, capacity: 32 * Self.mib, blockSize: Self.mib,
                                        minimumFreeSpace: 0, freeSpace: { _ in 1 << 30 })
        let liveTransport = RemoteCacheHTTPTransport.live()
        let liveReached = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
        defer { liveReached.continuation.finish() }
        var liveWait = liveReached.stream.makeAsyncIterator()
        let liveFetcher = RemoteRangeFetcher(
            identity: liveFixture.identity, store: liveStore, transport: liveTransport,
            onPacing: { position, anchor in if position - anchor >= Self.targetBytes { liveReached.continuation.yield(()) } },
            graceDuration: .zero, pacingHighWater: Self.legacyHighWater, pacingLowWater: Self.mib,
            readAhead: RemotePlaybackReadAhead(bitrateBitsPerSecond: Double(Self.targetBytes * 8), targetSeconds: 1)
        )
        let url1 = liveFixture.drive.fileURL
        let reader1 = await liveFetcher.beginReader(upstream: .init(url: url1), persistent: true, acknowledgeDelivery: true)
        _ = try await liveFetcher.open(reader1, method: "GET", rangeHeader: "bytes=0-", range: 0..<liveFixture.drive.size)
        _ = try await Self.requirePacing(await liveWait.next(), liveFetcher, liveStore, liveFixture.identity)
        await liveFetcher.flushEnqueuedWrites()
        #expect(await liveStore.coveredRanges(for: liveFixture.identity) == [0..<Self.targetBytes])

        let seekOffset = 3 * Self.mib
        let reader2 = await liveFetcher.beginReader(upstream: .init(url: url1), persistent: true, acknowledgeDelivery: true)
        let seekResponse = try await liveFetcher.open(reader2, method: "GET", rangeHeader: "bytes=\(seekOffset)-",
                                                      range: seekOffset..<liveFixture.drive.size)
        try #require(seekResponse.status == 206)
        await liveFetcher.endReader(reader1)

        var liveReceived = Data()
        while let chunk = try await liveFetcher.read(reader2) {
            liveReceived.append(chunk)
            await liveFetcher.didHandOff(reader2, count: chunk.count)
            #expect(liveFixture.drive.snapshot().activeGETCount <= 1)
        }
        await liveFetcher.endReader(reader2)
        await liveFetcher.unregister()
        #expect(liveReceived == liveFixture.payload.subdata(in: Int(seekOffset)..<Int(liveFixture.drive.size)))
        #expect(liveFixture.drive.snapshot().requests.map(\.range) == ["bytes=0-"],
                "open-before-close forward seek into the disk horizon reuses the existing run with zero extra GETs")

        // 2. Close-then-open forward seek: prior run is gone, so reader2 reads 3..<6 MiB from disk and starts upstream at 6 MiB.
        let coldFixture = try await Fixture.start(size: 16 * Self.mib)
        defer { coldFixture.close() }
        let coldStore = RemoteByteStore(root: coldFixture.cacheRoot, capacity: 32 * Self.mib, blockSize: Self.mib,
                                        minimumFreeSpace: 0, freeSpace: { _ in 1 << 30 })
        let coldTransport = RemoteCacheHTTPTransport.live()
        let coldReached = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
        defer { coldReached.continuation.finish() }
        var coldWait = coldReached.stream.makeAsyncIterator()
        let coldFetcher = RemoteRangeFetcher(
            identity: coldFixture.identity, store: coldStore, transport: coldTransport,
            onPacing: { position, anchor in if position - anchor >= Self.targetBytes { coldReached.continuation.yield(()) } },
            graceDuration: .zero, pacingHighWater: Self.legacyHighWater, pacingLowWater: Self.mib,
            readAhead: RemotePlaybackReadAhead(bitrateBitsPerSecond: Double(Self.targetBytes * 8), targetSeconds: 1)
        )
        let url2 = coldFixture.drive.fileURL
        let firstReader = await coldFetcher.beginReader(upstream: .init(url: url2), persistent: true, acknowledgeDelivery: true)
        _ = try await coldFetcher.open(firstReader, method: "GET", rangeHeader: "bytes=0-", range: 0..<coldFixture.drive.size)
        _ = try await Self.requirePacing(await coldWait.next(), coldFetcher, coldStore, coldFixture.identity)
        await coldFetcher.flushEnqueuedWrites()
        await coldFetcher.endReader(firstReader)
        for _ in 0..<3_000 {
            if coldFixture.drive.snapshot().activeGETCount == 0 { break }
            try? await Task.sleep(nanoseconds: 10_000_000)
        }

        let secondReader = await coldFetcher.beginReader(upstream: .init(url: url2), persistent: true, acknowledgeDelivery: true)
        let coldResponse = try await coldFetcher.open(secondReader, method: "GET", rangeHeader: "bytes=\(seekOffset)-",
                                                      range: seekOffset..<coldFixture.drive.size)
        try #require(coldResponse.status == 206)
        var coldReceived = Data()
        while let chunk = try await coldFetcher.read(secondReader) {
            coldReceived.append(chunk)
            await coldFetcher.didHandOff(secondReader, count: chunk.count)
            #expect(coldFixture.drive.snapshot().activeGETCount <= 1)
        }
        await coldFetcher.endReader(secondReader)
        await coldFetcher.unregister()
        #expect(coldReceived == coldFixture.payload.subdata(in: Int(seekOffset)..<Int(coldFixture.drive.size)))
        #expect(coldFixture.drive.snapshot().requests.map(\.range) == ["bytes=0-", "bytes=\(Self.targetBytes)-"],
                "close-then-open forward seek never requests cached bytes inside 3..<6 MiB")
    }

    /// Seeking backward before an already-cached stretch fetches only the uncached prefix up to the stretch,
    /// serves the cached stretch from disk, resumes after it, and keeps at most one upstream run active.
    @Test func seekingBackwardBeforeCachedStretchDeliversCorrectBytesOnOneConnection() async throws {
        let fixture = try await Fixture.start(size: 16 * Self.mib)
        defer { fixture.close() }
        let store = RemoteByteStore(root: fixture.cacheRoot, capacity: 32 * Self.mib, blockSize: Self.mib,
                                    minimumFreeSpace: 0, freeSpace: { _ in 1 << 30 })
        let transport = RemoteCacheHTTPTransport.live()
        let reached = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
        defer { reached.continuation.finish() }
        var wait = reached.stream.makeAsyncIterator()
        let fetcher = RemoteRangeFetcher(
            identity: fixture.identity, store: store, transport: transport,
            onPacing: { position, anchor in if position - anchor >= Self.targetBytes { reached.continuation.yield(()) } },
            graceDuration: .zero, pacingHighWater: Self.legacyHighWater, pacingLowWater: Self.mib,
            readAhead: RemotePlaybackReadAhead(bitrateBitsPerSecond: Double(Self.targetBytes * 8), targetSeconds: 1)
        )
        let url = fixture.drive.fileURL
        let initialOffset = 4 * Self.mib
        let reader1 = await fetcher.beginReader(upstream: .init(url: url), persistent: true, acknowledgeDelivery: true)
        _ = try await fetcher.open(reader1, method: "GET", rangeHeader: "bytes=\(initialOffset)-",
                                   range: initialOffset..<fixture.drive.size)
        _ = try await Self.requirePacing(await wait.next(), fetcher, store, fixture.identity)
        await fetcher.flushEnqueuedWrites()
        #expect(await store.coveredRanges(for: fixture.identity) == [initialOffset..<(initialOffset + Self.targetBytes)])
        await fetcher.endReader(reader1)
        for _ in 0..<3_000 {
            if fixture.drive.snapshot().activeGETCount == 0 { break }
            try? await Task.sleep(nanoseconds: 10_000_000)
        }

        // Seek backward to 1 MiB (3 MiB before the cached 4..<10 MiB stretch) and read through 12 MiB.
        let backwardOffset = 1 * Self.mib
        let readEnd = 12 * Self.mib
        let reader2 = await fetcher.beginReader(upstream: .init(url: url), persistent: true, acknowledgeDelivery: true)
        let response = try await fetcher.open(reader2, method: "GET", rangeHeader: "bytes=\(backwardOffset)-",
                                              range: backwardOffset..<fixture.drive.size)
        try #require(response.status == 206)
        var received = Data()
        var maxConcurrent = 0
        while Int64(received.count) < readEnd - backwardOffset, let chunk = try await fetcher.read(reader2) {
            received.append(chunk)
            await fetcher.didHandOff(reader2, count: chunk.count)
            maxConcurrent = max(maxConcurrent, fixture.drive.snapshot().activeGETCount)
        }
        await fetcher.endReader(reader2)
        await fetcher.unregister()

        let expectedBytes = fixture.payload.subdata(in: Int(backwardOffset)..<(Int(backwardOffset) + received.count))
        #expect(received == expectedBytes)
        #expect(maxConcurrent <= 1, "backward seek must keep at most one upstream connection active")
        let ranges = fixture.drive.snapshot().requests.map(\.range)
        #expect(ranges == [
            "bytes=\(initialOffset)-",
            "bytes=\(backwardOffset)-\(initialOffset - 1)",
            "bytes=\(initialOffset + Self.targetBytes)-"
        ], "backward seek fetches 1..<4 MiB, reads 4..<10 MiB from disk, then resumes at 10 MiB: \(ranges)")
    }

    /// Lowering or clearing the read-ahead horizon mid-run while the lead is already above the new ceiling
    /// pauses the producer immediately, keeps resident memory within the legacy window, lets reading continue
    /// from disk, and resumes the same upstream run once the lead drains below the new low water.
    @Test func shrinkingOrClearingReadAheadMidRunPausesProducerKeepsLegacyMemoryAndLaterResumes() async throws {
        // 1. Shrink horizon from 10 MiB to 3 MiB mid-run while lead is already >= 5 MiB.
        do {
            let fixture = try await Fixture.start(size: 16 * Self.mib, bytesPerSecond: 3 * Double(Self.mib))
            defer { fixture.close() }
            let smallerHorizon = 3 * Self.mib
            _ = try await withReader(fixture, capacity: 32 * Self.mib, readAheadBytes: 10 * Self.mib) { fetcher, reader, _ in
                let growDeadline = ContinuousClock.now + .seconds(10)
                while ContinuousClock.now < growDeadline {
                    if let status = await fetcher.readAheadStatus(), status.leadBytes >= 5 * Self.mib { break }
                    try await Task.sleep(for: .milliseconds(25))
                }
                let before = try #require(await fetcher.readAheadStatus())
                #expect(before.leadBytes >= 5 * Self.mib && !before.horizonReached)

                await fetcher.setReadAhead(RemotePlaybackReadAhead(bitrateBitsPerSecond: Double(smallerHorizon * 8), targetSeconds: 1))
                let paused = try #require(await fetcher.readAheadStatus())
                #expect(paused.horizonBytes == smallerHorizon)
                #expect(paused.horizonReached, "producer must pause immediately once lead exceeds the smaller horizon")
                let held = try #require(await fetcher.heldBufferBytes())
                #expect(held <= Self.legacyHighWater + Self.mib)

                // Give transport a moment to settle and confirm the upstream stopped well before the old 10 MiB horizon.
                try await Task.sleep(for: .milliseconds(250))
                let settled = try #require(await fetcher.readAheadStatus())
                #expect(settled.leadBytes < 8 * Self.mib, "producer stopped short of the old 10 MiB horizon: \(settled.leadBytes)")

                // Read all bytes through EOF: reading continues from disk and the producer resumes once lead drops below 2 MiB.
                var received = Data()
                while let chunk = try await fetcher.read(reader) {
                    received.append(chunk)
                    await fetcher.didHandOff(reader, count: chunk.count)
                }
                #expect(received == fixture.payload)
            }
            #expect(fixture.drive.snapshot().requests.map(\.range) == ["bytes=0-"])
            #expect(fixture.drive.snapshot().bytesSent == fixture.drive.size)
        }

        // 2. Clear horizon (setReadAhead(nil)) mid-run while lead is already >= 4 MiB.
        do {
            let fixture = try await Fixture.start(size: 16 * Self.mib, bytesPerSecond: 3 * Double(Self.mib))
            defer { fixture.close() }
            _ = try await withReader(fixture, capacity: 32 * Self.mib, readAheadBytes: 10 * Self.mib) { fetcher, reader, _ in
                let growDeadline = ContinuousClock.now + .seconds(10)
                while ContinuousClock.now < growDeadline {
                    if let status = await fetcher.readAheadStatus(), status.leadBytes >= 4 * Self.mib { break }
                    try await Task.sleep(for: .milliseconds(25))
                }
                let before = try #require(await fetcher.readAheadStatus())
                #expect(before.leadBytes >= 4 * Self.mib && !before.horizonReached)

                await fetcher.setReadAhead(nil)
                let paused = try #require(await fetcher.readAheadStatus())
                #expect(paused.horizonBytes == Self.legacyHighWater)
                #expect(paused.horizonReached, "producer must pause immediately when read-ahead is cleared above legacy high water")
                let held = try #require(await fetcher.heldBufferBytes())
                #expect(held <= Self.legacyHighWater + Self.mib)

                try await Task.sleep(for: .milliseconds(250))
                let settled = try #require(await fetcher.readAheadStatus())
                #expect(settled.leadBytes < 7 * Self.mib, "producer stopped short of the old 10 MiB horizon: \(settled.leadBytes)")

                var received = Data()
                while let chunk = try await fetcher.read(reader) {
                    received.append(chunk)
                    await fetcher.didHandOff(reader, count: chunk.count)
                }
                #expect(received == fixture.payload)
            }
            #expect(fixture.drive.snapshot().requests.map(\.range) == ["bytes=0-"])
            #expect(fixture.drive.snapshot().bytesSent == fixture.drive.size)
        }
    }

    // MARK: Look-ahead error handling and proxy fetcher lookup

    private enum ScriptedUpstreamOutcome: Sendable {
        case httpStatus(Int)
        case full200IgnoringRange
        case chunked200IgnoringRange
        case connectionDrop
    }

    private final class ScriptedUpstreamTracker: @unchecked Sendable {
        private let lock = NSLock()
        private var ranges: [String] = []
        private var refreshes = 0
        func record(range: String) { lock.withLock { ranges.append(range) } }
        func recordRefresh() { lock.withLock { refreshes += 1 } }
        var requestedRanges: [String] { lock.withLock { ranges } }
        var refreshCount: Int { lock.withLock { refreshes } }
    }

    private func runLookAheadFailureScenario(
        outcome: ScriptedUpstreamOutcome,
        withReadAhead: Bool,
        provideRefresh: Bool = false
    ) async throws -> (requests: [String], refreshes: Int, caught: RemoteCacheFetchError?, receivedTail: Data) {
        let total = 8 * Self.mib
        let cachedEnd = 6 * Self.mib
        let payload = RemoteCacheWiringTests.payload(0xE1202, count: Int(total))
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("FlayerLookAheadErr-\(UUID())", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }

        let store = RemoteByteStore(root: folder.appendingPathComponent("Cache", isDirectory: true),
                                    capacity: 16 * Self.mib, blockSize: Self.mib,
                                    minimumFreeSpace: 0, freeSpace: { _ in 1 << 30 })
        let identity = RemoteCacheIdentity.drive(id: "error-tests", path: "/clip.mkv",
                                                 totalLength: total, validator: .etag("\"v1\""))
        for block in 0..<6 {
            let start = Int64(block) * Self.mib
            let slice = payload.subdata(in: Int(start)..<Int(start + Self.mib))
            let ok = await store.write(slice, at: start, for: identity, contentType: "video/x-matroska")
            try #require(ok)
        }

        let tracker = ScriptedUpstreamTracker()
        let baseURL = try #require(URL(string: "https://media.invalid/clip.mkv"))
        let transport = RemoteCacheHTTPTransport { request in
            let rangeHeader = request.value(forHTTPHeaderField: "Range") ?? ""
            tracker.record(range: rangeHeader)
            switch outcome {
            case .httpStatus(let code):
                let response = try #require(HTTPURLResponse(url: request.url ?? baseURL, statusCode: code,
                                                            httpVersion: "HTTP/1.1",
                                                            headerFields: ["ETag": "\"v1\""]))
                return RemoteCacheHTTPExchange(response: response, next: { nil }, cancel: {})
            case .full200IgnoringRange:
                let response = try #require(HTTPURLResponse(url: request.url ?? baseURL, statusCode: 200,
                                                            httpVersion: "HTTP/1.1",
                                                            headerFields: [
                                                                "Content-Length": "\(total)",
                                                                "Content-Type": "video/x-matroska",
                                                                "ETag": "\"v1\""
                                                            ]))
                final class OffsetBox: @unchecked Sendable { var offset = 0 }
                let cursor = OffsetBox()
                return RemoteCacheHTTPExchange(response: response, next: {
                    guard cursor.offset < payload.count else { return nil }
                    let end = min(payload.count, cursor.offset + 256 * 1024)
                    let chunk = payload.subdata(in: cursor.offset..<end)
                    cursor.offset = end
                    return chunk
                }, cancel: {})
            case .chunked200IgnoringRange:
                let response = try #require(HTTPURLResponse(url: request.url ?? baseURL, statusCode: 200,
                                                            httpVersion: "HTTP/1.1",
                                                            headerFields: [
                                                                "Content-Type": "video/x-matroska",
                                                                "ETag": "\"v1\""
                                                            ]))
                return RemoteCacheHTTPExchange(response: response, next: { nil }, cancel: {})
            case .connectionDrop:
                throw URLError(.networkConnectionLost)
            }
        }

        let clock = VirtualTimerClock()
        let readAhead = withReadAhead
            ? RemotePlaybackReadAhead(bitrateBitsPerSecond: Double(cachedEnd * 8), targetSeconds: 1)
            : nil
        let fetcher = RemoteRangeFetcher(identity: identity, store: store, transport: transport,
                                         suspensionLimit: .seconds(20), graceDuration: .zero,
                                         retryDelays: [.zero, .zero],
                                         sleep: { _ in },
                                         timerSleep: { try await clock.sleep(for: $0) },
                                         pacingHighWater: Self.legacyHighWater, pacingLowWater: Self.mib,
                                         readAhead: readAhead)
        let refresh: RemoteRangeFetcher.Refresh? = provideRefresh ? { @Sendable in
            tracker.recordRefresh()
            return RemoteCacheUpstream(url: URL(string: "https://media.invalid/clip-refreshed.mkv")!)
        } : nil
        let reader = await fetcher.beginReader(upstream: .init(url: baseURL), refresh: refresh,
                                               persistent: true, acknowledgeDelivery: true)
        defer {
            Task {
                await fetcher.endReader(reader)
                await fetcher.unregister()
            }
        }

        let head = try await fetcher.open(reader, method: "GET", rangeHeader: "bytes=0-", range: 0..<total)
        try #require(head.status == 206)

        // Read every cached block 0..<6 MiB across several read and virtual expiry cycles.
        var consumed: Int64 = 0
        while consumed < cachedEnd {
            let chunk = try #require(try await fetcher.read(reader))
            #expect(chunk == payload.subdata(in: Int(consumed)..<Int(consumed) + chunk.count))
            consumed += Int64(chunk.count)
            await fetcher.didHandOff(reader, count: chunk.count)
            // Let any newly started look-ahead run finish failing, then advance past a suspension cycle.
            for _ in 0..<12 { await Task.yield() }
            await clock.advance(by: 21)
        }

        // A failure behind a cached prefix is not a full horizon: the wait must not report success
        // just because the producer stopped. Wait on the actor state rather than sleeping for the network.
        if withReadAhead, case .httpStatus(429) = outcome {
            var status = await fetcher.readAheadStatus()
            for _ in 0..<3_000 where status?.failed != true {
                try? await Task.sleep(nanoseconds: 10_000_000)
                status = await fetcher.readAheadStatus()
            }
            #expect(status?.failed == true)
            #expect(status?.horizonReached == false)
        }

        // Now cross into the uncached 6..<8 MiB stretch: any failure or fallback surfaces here once.
        var caught: RemoteCacheFetchError?
        var tail = Data()
        do {
            while let chunk = try await fetcher.read(reader) {
                tail.append(chunk)
                await fetcher.didHandOff(reader, count: chunk.count)
            }
        } catch let error as RemoteCacheFetchError {
            caught = error
        }
        await fetcher.endReader(reader)
        await fetcher.unregister()
        return (tracker.requestedRanges, tracker.refreshCount, caught, tail)
    }

    @Test func failedLookAheadOn403DoesNotLoopRequestsOrRenewalsWhileReadingCachedBytes() async throws {
        let baseline = try await runLookAheadFailureScenario(outcome: .httpStatus(403), withReadAhead: false, provideRefresh: true)
        let withHorizon = try await runLookAheadFailureScenario(outcome: .httpStatus(403), withReadAhead: true, provideRefresh: true)
        #expect(baseline.caught == .unauthorized)
        #expect(withHorizon.caught == .unauthorized)
        #expect(withHorizon.requests.count <= baseline.requests.count,
                "403 must not loop requests while draining disk cache: readAhead=\(withHorizon.requests) baseline=\(baseline.requests)")
        #expect(withHorizon.refreshes <= baseline.refreshes,
                "403 must not loop URL renewals: readAhead=\(withHorizon.refreshes) baseline=\(baseline.refreshes)")
    }

    @Test func failedLookAheadOn429DoesNotRetryLoopWhileReadingCachedBytes() async throws {
        let baseline = try await runLookAheadFailureScenario(outcome: .httpStatus(429), withReadAhead: false)
        let withHorizon = try await runLookAheadFailureScenario(outcome: .httpStatus(429), withReadAhead: true)
        #expect(baseline.caught == .invalidResponse)
        #expect(withHorizon.caught == .invalidResponse)
        #expect(withHorizon.requests == ["bytes=\(6 * Self.mib)-"])
        #expect(withHorizon.requests.count <= baseline.requests.count)
    }

    @Test func failedLookAheadOn5xxDoesNotRetryLoopWhileReadingCachedBytes() async throws {
        let baseline = try await runLookAheadFailureScenario(outcome: .httpStatus(503), withReadAhead: false)
        let withHorizon = try await runLookAheadFailureScenario(outcome: .httpStatus(503), withReadAhead: true)
        #expect(baseline.caught == .invalidResponse)
        #expect(withHorizon.caught == .invalidResponse)
        #expect(withHorizon.requests == ["bytes=\(6 * Self.mib)-"])
        #expect(withHorizon.requests.count <= baseline.requests.count)
    }

    @Test func lookAheadReceiving200IgnoringRangeDoesNotLoopRequestsWhileReadingCachedBytes() async throws {
        // 1. Full-length 200 (fallback exchange): kept attached until the reader reaches 6 MiB, adopted once.
        let baselineFull = try await runLookAheadFailureScenario(outcome: .full200IgnoringRange, withReadAhead: false)
        let withHorizonFull = try await runLookAheadFailureScenario(outcome: .full200IgnoringRange, withReadAhead: true)
        #expect(withHorizonFull.requests == ["bytes=\(6 * Self.mib)-"])
        #expect(withHorizonFull.requests.count <= baselineFull.requests.count)
        #expect(withHorizonFull.caught == nil && withHorizonFull.receivedTail.count == Int(2 * Self.mib))

        // 2. Non-adoptable 200 without Content-Length (failure): kept attached and thrown once at 6 MiB with a single request.
        let baselineBad = try await runLookAheadFailureScenario(outcome: .chunked200IgnoringRange, withReadAhead: false)
        let withHorizonBad = try await runLookAheadFailureScenario(outcome: .chunked200IgnoringRange, withReadAhead: true)
        #expect(baselineBad.caught == .invalidResponse)
        #expect(withHorizonBad.caught == .invalidResponse)
        #expect(withHorizonBad.requests == ["bytes=\(6 * Self.mib)-"])
        #expect(withHorizonBad.requests.count <= baselineBad.requests.count)
    }

    @Test func failedLookAheadAfterInRunConnectionDropRetriesDoesNotLoopWhileReadingCachedBytes() async throws {
        let baseline = try await runLookAheadFailureScenario(outcome: .connectionDrop, withReadAhead: false)
        let withHorizon = try await runLookAheadFailureScenario(outcome: .connectionDrop, withReadAhead: true)
        #expect(baseline.caught == .upstream)
        #expect(withHorizon.caught == .upstream)
        #expect(withHorizon.requests.count <= baseline.requests.count,
                "connection drop must stop after the in-run retries: readAhead=\(withHorizon.requests.count) baseline=\(baseline.requests.count)")
    }

    /// `RemoteMediaCache.fetcher(for:)` returns the exact active fetcher serving the registered URL,
    /// even when a previously dropped fetcher for the same key is still alive in memory and when a
    /// second registration reuses the active fetcher.
    @Test func mediaCacheFetcherLookupReturnsExactActiveFetcherForURLNotDroppedInstance() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("FlayerFetcherLookup-\(UUID())", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }

        let cache = RemoteMediaCache(root: folder.appendingPathComponent("Cache", isDirectory: true), enabled: true)
        let url = try #require(URL(string: "http://127.0.0.1:1/movie.mkv"))
        let identity = RemoteCacheIdentity.drive(id: "lookup-test", path: "/movie.mkv",
                                                 totalLength: 4 * Self.mib, validator: .etag("\"lookup\""))
        let descriptor = RemoteCacheDescriptor(identity: identity, upstream: .init(url: url),
                                               options: .init(cacheOnly: false, priority: .player, persistent: true))

        let local1 = try #require(await cache.localURL(for: descriptor))
        let droppedFetcher = try #require(await cache.fetcher(for: local1))
        await cache.release(local1)
        #expect(await cache.fetcher(for: local1) == nil)

        // Keep `droppedFetcher` strongly retained while registering two new URLs for the same key.
        let local2 = try #require(await cache.localURL(for: descriptor))
        let local3 = try #require(await cache.localURL(for: descriptor))
        let active2 = try #require(await cache.fetcher(for: local2))
        let active3 = try #require(await cache.fetcher(for: local3))
        #expect(active2 !== droppedFetcher, "proxy must not return a fetcher it already dropped")
        #expect(active2 === active3, "reused registrations share the exact active fetcher")
        await cache.release(local2)
        await cache.release(local3)
        _ = droppedFetcher
    }

    /// The suite's existing limit cancels a parked stream. Capture its state once, at the failing wait site.
    private static func requirePacing<T: Sendable>(
        _ value: T?, _ fetcher: RemoteRangeFetcher, _ store: RemoteByteStore, _ identity: RemoteCacheIdentity,
        sourceLocation: SourceLocation = #_sourceLocation
    ) async throws -> T {
        if let value { return value }
        let status = await fetcher.readAheadStatus()
        let held = await fetcher.heldBufferBytes()
        let pending = await fetcher.pendingWriteBytesCount()
        let ranges = await store.coveredRanges(for: identity)
        return try #require(value,
            "onPacing ended without an element; readAheadStatus=\(String(describing: status)), heldBufferBytes=\(String(describing: held)), pendingWriteBytesCount=\(pending), coveredRanges=\(ranges)",
            sourceLocation: sourceLocation)
    }

    final class VirtualTimerClock: @unchecked Sendable {
        private struct Entry { let id: UUID; let deadline: TimeInterval; let continuation: CheckedContinuation<Void, Error> }
        private let lock = NSLock()
        private var current: TimeInterval = 0
        private var entries: [Entry] = []

        func sleep(for duration: Duration) async throws {
            let seconds = Double(duration.components.seconds) + Double(duration.components.attoseconds) / 1e18
            guard seconds > 0 else { try Task.checkCancellation(); return }
            let id = UUID()
            try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                    let cancelled: Bool = lock.withLock {
                        if Task.isCancelled { return true }
                        entries.append(Entry(id: id, deadline: current + seconds, continuation: continuation))
                        return false
                    }
                    if cancelled { continuation.resume(throwing: CancellationError()) }
                }
            } onCancel: {
                let removed: CheckedContinuation<Void, Error>? = self.lock.withLock {
                    guard let index = self.entries.firstIndex(where: { $0.id == id }) else { return nil }
                    return self.entries.remove(at: index).continuation
                }
                removed?.resume(throwing: CancellationError())
            }
        }

        func waitUntilPending(atLeast count: Int) async {
            for _ in 0..<3_000 {
                if lock.withLock({ entries.count }) >= count { return }
                try? await Task.sleep(nanoseconds: 10_000_000)
            }
        }

        func advance(by delta: TimeInterval) async {
            let ready: [CheckedContinuation<Void, Error>] = lock.withLock {
                current += delta
                let fired = entries.filter { $0.deadline <= current }.sorted { $0.deadline < $1.deadline }
                entries.removeAll { $0.deadline <= current }
                return fired.map(\.continuation)
            }
            for continuation in ready { continuation.resume() }
            for _ in 0..<8 { await Task.yield() }
        }
    }

    private struct Fixture {
        let folder: URL
        let cacheRoot: URL
        let drive: BufferBenchmarkDrive
        let identity: RemoteCacheIdentity
        let payload: Data

        static func start(size: Int64, bytesPerSecond: Double = 16 * Double(mib)) async throws -> Self {
            try await start(size: size, profile: .steady(bytesPerSecond: bytesPerSecond))
        }

        static func start(size: Int64, profile: BufferBenchmarkDrive.Profile) async throws -> Self {
            let folder = FileManager.default.temporaryDirectory.appendingPathComponent("FlayerReadAhead-\(UUID())", isDirectory: true)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            do {
                let file = folder.appendingPathComponent("fixture.bin")
                let payload = RemoteCacheWiringTests.payload(0xB0FFE2, count: Int(size))
                try payload.write(to: file)
                let drive = try BufferBenchmarkDrive(file: file, profile: profile)
                _ = try await drive.start()
                let identity = RemoteCacheIdentity.drive(id: "read-ahead-tests", path: "/fixture.mkv",
                                                         totalLength: size, validator: .etag(drive.etag))
                return Self(folder: folder, cacheRoot: folder.appendingPathComponent("Cache", isDirectory: true),
                            drive: drive, identity: identity, payload: payload)
            } catch {
                try? FileManager.default.removeItem(at: folder)
                throw error
            }
        }

        func close() {
            drive.stop()
            try? FileManager.default.removeItem(at: folder)
        }
    }

    private func withReader(
        _ fixture: Fixture, capacity: Int64 = 16 * mib, history: Bool = true,
        storeWritable: Bool? = nil, minimumFreeSpace: Int64 = 0, freeSpaceBytes: Int64 = 1 << 30,
        readAheadBytes: Int64 = RemoteCacheReadAheadTests.targetBytes, suspensionLimit: Duration = RemoteRangeFetcher.defaultSuspensionLimit,
        timerSleep: @escaping RemoteRangeFetcher.Sleeper = { try await Task.sleep(for: $0) },
        onBlockWait: (@Sendable (RemoteRangeFetcher.BlockWait) -> Void)? = nil,
        onPacing: (@Sendable (Int64, Int64) -> Void)? = nil,
        run: (RemoteRangeFetcher, UUID, RemoteByteStore) async throws -> Void
    ) async throws -> RemoteByteStore {
        let store = RemoteByteStore(root: fixture.cacheRoot, capacity: capacity, blockSize: Self.mib,
                                    minimumFreeSpace: minimumFreeSpace, freeSpace: { _ in freeSpaceBytes })
        if !(storeWritable ?? history) { await store.setWritable(false) }
        let transport = RemoteCacheHTTPTransport.live()
        let fetcher = RemoteRangeFetcher(identity: fixture.identity, store: store, transport: transport,
                                         onBlockWait: onBlockWait, onPacing: onPacing, suspensionLimit: suspensionLimit, graceDuration: .zero,
                                         timerSleep: timerSleep,
                                         pacingHighWater: Self.legacyHighWater, pacingLowWater: Self.mib,
                                         readAhead: RemotePlaybackReadAhead(bitrateBitsPerSecond: Double(readAheadBytes * 8),
                                                                           targetSeconds: 1))
        let url = fixture.drive.fileURL
        let reader = await fetcher.beginReader(upstream: .init(url: url), persistent: history, acknowledgeDelivery: true)
        do {
            let response = try await fetcher.open(reader, method: "GET", rangeHeader: "bytes=0-", range: 0..<fixture.drive.size)
            try #require(response.status == 206)
            try await run(fetcher, reader, store)
        } catch {
            await fetcher.endReader(reader)
            await fetcher.unregister()
            throw error
        }
        await fetcher.endReader(reader)
        await fetcher.unregister()
        let origin = try #require(RemoteCacheHostScheduler.originKey(for: url))
        let scheduler = try #require(transport.hostScheduler)
        for _ in 0..<3_000 {
            if scheduler.inFlightCount(for: origin) == 0 { break }
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
        #expect(scheduler.inFlightCount(for: origin) == 0)
        #expect(!scheduler.hasActivePlayer(for: origin))
        #expect(!scheduler.isWaitingForPlayerFirstByte(for: origin))
        #expect(await fetcher.pendingWriteBytesCount() == 0)
        #expect(await fetcher.hasPendingGraceTimer() == false)
        #expect(await fetcher.hasPendingSuspensionTimer() == false)
        return store
    }
}
