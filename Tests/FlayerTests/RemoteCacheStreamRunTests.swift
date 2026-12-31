import Foundation
import Network
import os
import Testing
@testable import Flayer

/// Tests for T27a Part A: streaming runs, pacing, store queries, alignment, short 206 chaining,
/// and multi-reader / cached-stretch coordination. Every server is a loopback fake with deterministic
/// request logs; no real network services and no sleeps to make tests pass.
@Suite("Remote byte cache streaming runs", .serialized, .timeLimit(.minutes(2)))
struct RemoteCacheStreamRunTests {
    private static let mib = 1_048_576

    static func byte(at index: Int64) -> UInt8 {
        UInt8(truncatingIfNeeded: (index &* 31) &+ (index >> 10) &+ 7)
    }

    static func pattern(from offset: Int64, count: Int) -> Data {
        var data = Data(count: count)
        data.withUnsafeMutableBytes { raw in
            for i in 0..<count { raw[i] = byte(at: offset + Int64(i)) }
        }
        return data
    }

    static func matchesPattern(_ data: Data, from offset: Int64) -> Bool {
        data.withUnsafeBytes { raw in
            for i in 0..<data.count {
                if raw[i] != byte(at: offset + Int64(i)) { return false }
            }
            return true
        }
    }

    // MARK: 1. Item 1 — Sequential 16 MiB play uses <= 2 upstream requests and commits every block

    @Test func sequentialPlayOf16MiBUsesOneUpstreamRequestAndCommitsEveryBlock() async throws {
        let total = 20 * Int64(Self.mib)
        let drive = StreamTestDrive(total: total, firstByteDelaySeconds: 0.05, capBytesPerSecond: 64_000_000)
        let base = try await drive.start()
        defer { drive.stop() }

        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("FlayerStream16MiB-\(UUID())", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let cache = RemoteMediaCache(root: root, enabled: true, capacity: 64 * Int64(Self.mib),
                                     minimumFreeSpace: 0, freeSpace: { _ in 500_000_000_000 })
        let mediaURL = base.appendingPathComponent("Movies/Sequential.mkv")
        let identity = RemoteCacheIdentity.drive(id: "stream-test", path: "/Movies/Sequential.mkv",
                                                 totalLength: total, validator: .declared("etag:seq-v1"))
        let local = try #require(await cache.localURL(for: RemoteCacheDescriptor(
            identity: identity, upstream: .init(url: mediaURL), contentType: "video/x-matroska", fileExtension: "mkv"
        )))

        let client = try await StreamClient.open(local, range: "bytes=0-\(16 * Self.mib - 1)")
        let received = try await client.readAll()
        client.close()
        await cache.release(local)

        #expect(received.count == 16 * Self.mib)
        #expect(Self.matchesPattern(received, from: 0))

        let requests = drive.snapshot()
        #expect(requests.count <= 2)
        #expect(requests.count == 1)
        #expect(requests[0].start == 0)
        #expect(await cache.coveredRanges(for: identity) == [0..<Int64(16 * Self.mib)])
    }

    // MARK: 2. Item 2 + M2 + S15 — Pacing bounds lead to <= 16 MiB + 1 chunk and resumes same request

    @Test func pacingStopsUpstreamWithinWindowAndResumesSameRequest() async throws {
        let total = 32 * Int64(Self.mib)
        let drive = StreamTestDrive(total: total, firstByteDelaySeconds: 0, capBytesPerSecond: 128_000_000)
        let base = try await drive.start()
        defer { drive.stop() }

        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("FlayerPacing-\(UUID())", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = RemoteByteStore(root: root, capacity: 64 * Int64(Self.mib),
                                    minimumFreeSpace: 0, freeSpace: { _ in 500_000_000_000 })
        let pacedEvents = AsyncStream<(Int64, Int64)>.makeStream()
        defer { pacedEvents.continuation.finish() }
        let mediaURL = base.appendingPathComponent("Movies/Pacing.mkv")
        let identity = RemoteCacheIdentity.drive(id: "stream-test", path: "/Movies/Pacing.mkv",
                                                 totalLength: total, validator: .declared("etag:pace-v1"))
        let fetcher = RemoteRangeFetcher(
            identity: identity, store: store,
            onPacing: { [cont = pacedEvents.continuation] position, handed in
                cont.yield((position, handed))
            }
        )
        let reader = await fetcher.beginReader(upstream: .init(url: mediaURL), priority: .player,
                                               persistent: true, acknowledgeDelivery: true)
        _ = try await fetcher.open(reader, method: "GET", rangeHeader: "bytes=0-", range: 0..<total)

        // Read and hand off 1 MiB, then stop reading so pacing engages at 16 MiB lead.
        var collected = Data()
        while collected.count < Self.mib {
            let chunk = try #require(try await fetcher.read(reader))
            collected.append(chunk)
            await fetcher.didHandOff(reader, count: chunk.count)
        }
        let handedBeforePause = Int64(collected.count)

        var pacingIter = pacedEvents.stream.makeAsyncIterator()
        let (pausedPos, pausedHanded) = try #require(await pacingIter.next())
        #expect(pausedHanded == handedBeforePause)
        let maxTransportChunk: Int64 = 1024 * 1024
        #expect(pausedPos - pausedHanded >= RemoteRangeFetcher.pacingHighWater)
        #expect(pausedPos - pausedHanded <= RemoteRangeFetcher.pacingHighWater + maxTransportChunk)

        // core:F2 / tests:S3: wait until the server-side `sent` counter stays completely flat across
        // a 150 ms settle window (with a 2 s deadline). At 128 MB/s on a 32 MiB file, an unsuspended
        // URLSession task finishes all 32 MiB in ~120 ms, so disabling `task.suspend()` fails here.
        let settleDeadline = ContinuousClock.now + .seconds(2)
        var lastSent: Int64 = -1
        var stableSince = ContinuousClock.now
        while ContinuousClock.now < settleDeadline {
            let currentSent = drive.snapshot().first?.sent ?? -1
            if currentSent != lastSent {
                lastSent = currentSent
                stableSince = ContinuousClock.now
            } else if ContinuousClock.now - stableSince >= .milliseconds(150) {
                break
            }
            try await Task.sleep(for: .milliseconds(15))
        }
        let snapWhilePaused = drive.snapshot()
        try #require(snapWhilePaused.count == 1)
        let sentWhilePaused = snapWhilePaused[0].sent
        #expect(sentWhilePaused < total, "Pacing must stop upstream well before EOF (sent \(sentWhilePaused) of \(total))")
        // Bound: 16 MiB pacingHighWater + 1 MiB transport/block boundary overshoot + 256 KiB Body
        // bufferSuspendThreshold + ~1.75 MiB macOS loopback TCP send/receive window = 19 MiB (vs 31 MiB at EOF).
        let serverWindowCeiling = RemoteRangeFetcher.pacingHighWater + 3 * Int64(Self.mib)
        #expect(sentWhilePaused - handedBeforePause <= serverWindowCeiling,
                "Server sent \(sentWhilePaused - handedBeforePause) B past handed while paused (limit \(serverWindowCeiling))")

        // Resume reading until EOF: must resume the SAME upstream request and deliver exact bytes.
        while let chunk = try await fetcher.read(reader) {
            collected.append(chunk)
            await fetcher.didHandOff(reader, count: chunk.count)
        }
        await fetcher.endReader(reader)

        #expect(Int64(collected.count) == total)
        #expect(Self.matchesPattern(collected, from: 0))
        let finalSnap = drive.snapshot()
        #expect(finalSnap.count == 1, "Resuming after pacing must continue the same upstream request")
        #expect(await store.coveredRanges(for: identity) == [0..<total])
    }

    // MARK: 2b. Combined T27 item E — pacing window, suspension limit and the player's pause

    /// A player that pauses stops the upstream after the 16 MiB pacing window (plus one transport chunk and the loopback
    /// socket buffers). Scaled: the 20 s suspension limit is 3 s here, the pause 0.4 s. The same upstream request
    /// continues, byte-exact, and the connection was never closed in between.
    @Test(.timeLimit(.minutes(1)))
    func pauseShorterThanSuspensionLimitStopsUpstreamAtWindowAndResumesSameRequest() async throws {
        let total = 40 * Int64(Self.mib)
        let drive = StreamTestDrive(total: total, firstByteDelaySeconds: 0, capBytesPerSecond: 128_000_000)
        let base = try await drive.start()
        defer { drive.stop() }
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("FlayerE1-\(UUID())", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = RemoteByteStore(root: root, capacity: 64 * Int64(Self.mib),
                                    minimumFreeSpace: 0, freeSpace: { _ in 500_000_000_000 })
        let pacedEvents = AsyncStream<(Int64, Int64)>.makeStream()
        defer { pacedEvents.continuation.finish() }
        let identity = RemoteCacheIdentity.drive(id: "stream-test", path: "/Movies/PauseShort.mkv",
                                                 totalLength: total, validator: .declared("etag:e1-v1"))
        let fetcher = RemoteRangeFetcher(identity: identity, store: store,
                                         onPacing: { [cont = pacedEvents.continuation] pos, handed in cont.yield((pos, handed)) },
                                         suspensionLimit: .seconds(3))
        let reader = await fetcher.beginReader(upstream: .init(url: base.appendingPathComponent("Movies/PauseShort.mkv")),
                                               priority: .player, persistent: true, acknowledgeDelivery: true)
        _ = try await fetcher.open(reader, method: "GET", rangeHeader: "bytes=0-", range: 0..<total)
        var collected = Data()
        while collected.count < 2 * Self.mib {
            let chunk = try #require(try await fetcher.read(reader))
            collected.append(chunk)
            await fetcher.didHandOff(reader, count: chunk.count)
        }
        let handed = Int64(collected.count)
        var pacingIter = pacedEvents.stream.makeAsyncIterator()
        let (pausedPos, pausedHanded) = try #require(await pacingIter.next())
        #expect(pausedHanded == handed)
        #expect(pausedPos - pausedHanded >= 16 * Int64(Self.mib), "The window is the full 16 MiB, not a shrunk one")
        #expect(pausedPos - pausedHanded <= RemoteRangeFetcher.pacingHighWater + Int64(Self.mib), "Stops within 16 MiB plus one transport chunk")

        // The pause itself (scaled): wait until the server-side `sent` counter stays flat for 150 ms (2 s deadline, as
        // the older pacing test does), then keep the pause for the scaled 0.4 s. The upstream sees nothing more.
        let settleDeadline = ContinuousClock.now + .seconds(2)
        var lastSent: Int64 = -1
        var stableSince = ContinuousClock.now
        while ContinuousClock.now < settleDeadline {
            let currentSent = drive.snapshot().first?.sent ?? -1
            if currentSent != lastSent {
                lastSent = currentSent
                stableSince = ContinuousClock.now
            } else if ContinuousClock.now - stableSince >= .milliseconds(150) {
                break
            }
            try await Task.sleep(for: .milliseconds(15))
        }
        try await Task.sleep(for: .milliseconds(400))
        let whilePaused = drive.snapshot()
        try #require(whilePaused.count == 1)
        #expect(whilePaused[0].closedAt == nil, "A pause shorter than the suspension limit keeps the connection")
        #expect(whilePaused[0].sent == lastSent, "The counter stayed flat through the pause: \(lastSent) then \(whilePaused[0].sent)")
        // Lower bound: the server really sent a whole window past what was handed over (a window shrunk to 1 MiB fails).
        #expect(whilePaused[0].sent - handed >= 16 * Int64(Self.mib))
        // Same ceiling as the pacing test: window + overshoot + the ~1.75 MiB loopback socket buffers.
        #expect(whilePaused[0].sent - handed <= RemoteRangeFetcher.pacingHighWater + 3 * Int64(Self.mib))
        #expect(whilePaused[0].sent < total)

        while let chunk = try await fetcher.read(reader) {
            collected.append(chunk)
            await fetcher.didHandOff(reader, count: chunk.count)
        }
        await fetcher.endReader(reader)
        #expect(Int64(collected.count) == total)
        #expect(Self.matchesPattern(collected, from: 0))
        #expect(drive.snapshot().count == 1, "Resuming continues the same upstream request")
    }

    /// A pause past the (scaled to 0.2 s) suspension limit releases the upstream connection; reading on replaces the run
    /// with a second request, quietly and byte-exact. This is the documented behaviour, not a failure.
    @Test(.timeLimit(.minutes(1)))
    func pauseLongerThanSuspensionLimitReplacesTheRunWithASecondByteExactRequest() async throws {
        let total = 40 * Int64(Self.mib)
        let drive = StreamTestDrive(total: total, firstByteDelaySeconds: 0, capBytesPerSecond: 128_000_000)
        let base = try await drive.start()
        defer { drive.stop() }
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("FlayerE2-\(UUID())", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = RemoteByteStore(root: root, capacity: 64 * Int64(Self.mib),
                                    minimumFreeSpace: 0, freeSpace: { _ in 500_000_000_000 })
        let pacedEvents = AsyncStream<(Int64, Int64)>.makeStream()
        defer { pacedEvents.continuation.finish() }
        let identity = RemoteCacheIdentity.drive(id: "stream-test", path: "/Movies/PauseLong.mkv",
                                                 totalLength: total, validator: .declared("etag:e2-v1"))
        let fetcher = RemoteRangeFetcher(identity: identity, store: store,
                                         onPacing: { [cont = pacedEvents.continuation] pos, handed in cont.yield((pos, handed)) },
                                         suspensionLimit: .milliseconds(200))
        let reader = await fetcher.beginReader(upstream: .init(url: base.appendingPathComponent("Movies/PauseLong.mkv")),
                                               priority: .player, persistent: true, acknowledgeDelivery: true)
        _ = try await fetcher.open(reader, method: "GET", rangeHeader: "bytes=0-", range: 0..<total)
        var collected = Data()
        while collected.count < 2 * Self.mib {
            let chunk = try #require(try await fetcher.read(reader))
            collected.append(chunk)
            await fetcher.didHandOff(reader, count: chunk.count)
        }
        let handed = Int64(collected.count)
        var pacingIter = pacedEvents.stream.makeAsyncIterator()
        _ = try #require(await pacingIter.next())
        try await drive.waitUntilClosed(requestID: 1)

        while let chunk = try await fetcher.read(reader) {
            collected.append(chunk)
            await fetcher.didHandOff(reader, count: chunk.count)
        }
        await fetcher.endReader(reader)
        #expect(Int64(collected.count) == total)
        #expect(Self.matchesPattern(collected, from: 0))
        let requests = drive.snapshot()
        #expect(requests.count == 2, "The documented second request after a pause past the limit")
        #expect(requests[0].closedAt != nil)
        #expect(requests[1].start > handed)
        #expect(await fetcher.didEndBodyEarly() == false)
    }

    // MARK: 3. M2 — Suspended run exceeding suspensionLimit is replaced quietly with byte-exact output

    @Test func suspendedRunPastSuspensionLimitIsReplacedQuietlyWithByteExactOutput() async throws {
        let total = 8 * Int64(Self.mib)
        let drive = StreamTestDrive(total: total, firstByteDelaySeconds: 0, capBytesPerSecond: 128_000_000)
        let base = try await drive.start()
        defer { drive.stop() }

        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("FlayerSuspendTimeout-\(UUID())", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = RemoteByteStore(root: root, capacity: 0, minimumFreeSpace: 0, freeSpace: { _ in 0 })
        let mediaURL = base.appendingPathComponent("Movies/Suspended.mkv")
        let identity = RemoteCacheIdentity.drive(id: "stream-test", path: "/Movies/Suspended.mkv",
                                                 totalLength: total, validator: .declared("etag:susp-v1"))
        let pacedEvents = AsyncStream<(Int64, Int64)>.makeStream()
        defer { pacedEvents.continuation.finish() }
        // Inject a short suspension limit (150 ms) and smaller window (2 MiB / 1 MiB) so the test
        // exercises the quiet replacement path deterministically on non-persistent memory buffers.
        let fetcher = RemoteRangeFetcher(
            identity: identity, store: store,
            onPacing: { [cont = pacedEvents.continuation] pos, handed in cont.yield((pos, handed)) },
            suspensionLimit: .milliseconds(150),
            pacingHighWater: 2 * Int64(Self.mib),
            pacingLowWater: Int64(Self.mib)
        )
        let reader = await fetcher.beginReader(upstream: .init(url: mediaURL), priority: .player,
                                               persistent: false, acknowledgeDelivery: true)
        _ = try await fetcher.open(reader, method: "GET", rangeHeader: "bytes=0-", range: 0..<total)

        // Wait for pacing suspension and then wait for request #1 to be closed by suspensionLimit.
        var pacingIter = pacedEvents.stream.makeAsyncIterator()
        _ = try #require(await pacingIter.next())
        try await drive.waitUntilClosed(requestID: 1)

        // Now consume the whole file: first bytes come from the retained in-memory buffers (store
        // is non-persistent), then a fresh run quietly fetches the remainder without error.
        var received = Data()
        while let chunk = try await fetcher.read(reader) {
            received.append(chunk)
            await fetcher.didHandOff(reader, count: chunk.count)
        }
        await fetcher.endReader(reader)

        #expect(Int64(received.count) == total)
        #expect(Self.matchesPattern(received, from: 0))
        let requests = drive.snapshot()
        #expect(requests.count >= 2, "Suspended run past limit must release its connection and start a fresh run")
        #expect(requests[0].closedAt != nil)
        #expect(requests[1].start >= 2 * Int64(Self.mib))
        #expect(await fetcher.didEndBodyEarly() == false)
    }

    // MARK: 4. M3 — Non-persistent, disk-full, history-off, and no-store all stream in 1 request

    @Test func nonPersistentAndWriteRefusingStoreStreamByteExactInOneRequest() async throws {
        let total = 6 * Int64(Self.mib)
        let drive = StreamTestDrive(total: total, firstByteDelaySeconds: 0, capBytesPerSecond: 128_000_000)
        let base = try await drive.start()
        defer { drive.stop() }

        let mediaURL = base.appendingPathComponent("Movies/NoPersist.mkv")
        let identity = RemoteCacheIdentity.drive(id: "stream-test", path: "/Movies/NoPersist.mkv",
                                                 totalLength: total, validator: .declared("etag:np-v1"))

        // (a) Non-persistent registration
        do {
            let root = FileManager.default.temporaryDirectory.appendingPathComponent("FlayerM3NP-\(UUID())", isDirectory: true)
            defer { try? FileManager.default.removeItem(at: root) }
            let cache = RemoteMediaCache(root: root, enabled: true, capacity: 32 * Int64(Self.mib),
                                         minimumFreeSpace: 0, freeSpace: { _ in 500_000_000_000 })
            let local = try #require(await cache.localURL(for: RemoteCacheDescriptor(
                identity: identity, upstream: .init(url: mediaURL),
                options: .init(persistent: false), contentType: "video/x-matroska"
            )))
            let client = try await StreamClient.open(local, range: "bytes=0-")
            let data = try await client.readAll()
            client.close()
            await cache.release(local)
            #expect(Int64(data.count) == total)
            #expect(Self.matchesPattern(data, from: 0))
            #expect(await cache.usage() == 0)
            #expect(drive.snapshot().count == 1)
        }

        // (b) Store refusing every write (freeSpace == 0)
        do {
            let root = FileManager.default.temporaryDirectory.appendingPathComponent("FlayerM3Full-\(UUID())", isDirectory: true)
            defer { try? FileManager.default.removeItem(at: root) }
            let cache = RemoteMediaCache(root: root, enabled: true, capacity: 32 * Int64(Self.mib),
                                         minimumFreeSpace: 1024, freeSpace: { _ in 0 })
            let local = try #require(await cache.localURL(for: RemoteCacheDescriptor(
                identity: identity, upstream: .init(url: mediaURL),
                options: .init(persistent: true), contentType: "video/x-matroska"
            )))
            let client = try await StreamClient.open(local, range: "bytes=0-")
            let data = try await client.readAll()
            client.close()
            await cache.release(local)
            #expect(Int64(data.count) == total)
            #expect(Self.matchesPattern(data, from: 0))
            #expect(await cache.usage() == 0)
            #expect(drive.snapshot().count == 2)
        }

        // (c) History off (store.setWritable(false))
        do {
            let root = FileManager.default.temporaryDirectory.appendingPathComponent("FlayerM3HistOff-\(UUID())", isDirectory: true)
            defer { try? FileManager.default.removeItem(at: root) }
            let cache = RemoteMediaCache(root: root, enabled: true, capacity: 32 * Int64(Self.mib),
                                         minimumFreeSpace: 0, freeSpace: { _ in 500_000_000_000 })
            await cache.setPersistence(allowed: false)
            let local = try #require(await cache.localURL(for: RemoteCacheDescriptor(
                identity: identity, upstream: .init(url: mediaURL),
                options: .init(persistent: true), contentType: "video/x-matroska"
            )))
            let client = try await StreamClient.open(local, range: "bytes=0-")
            let data = try await client.readAll()
            client.close()
            await cache.release(local)
            #expect(Int64(data.count) == total)
            #expect(Self.matchesPattern(data, from: 0))
            #expect(await cache.usage() == 0)
            #expect(drive.snapshot().count == 3)
        }
    }

    // MARK: 5. M3 — Short 206 responses (including mid-block caps) are chained and blocks committed

    @Test func short206ResponsesAreChainedMidBlockAndPersistEveryBlock() async throws {
        let total = 5 * Int64(Self.mib)
        // Server caps every 206 reply at 1.5 MiB (deliberately mid-block for 1 MiB blocks).
        let capPerResponse = Int64(Self.mib + Self.mib / 2)
        let drive = StreamTestDrive(total: total, firstByteDelaySeconds: 0, capBytesPerSecond: 128_000_000,
                                    maxResponseSpan: capPerResponse)
        let base = try await drive.start()
        defer { drive.stop() }

        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("FlayerShort206-\(UUID())", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let cache = RemoteMediaCache(root: root, enabled: true, capacity: 32 * Int64(Self.mib),
                                     minimumFreeSpace: 0, freeSpace: { _ in 500_000_000_000 })
        let mediaURL = base.appendingPathComponent("Movies/Short206.mkv")
        let identity = RemoteCacheIdentity.drive(id: "stream-test", path: "/Movies/Short206.mkv",
                                                 totalLength: total, validator: .declared("etag:s206-v1"))
        let local = try #require(await cache.localURL(for: RemoteCacheDescriptor(
            identity: identity, upstream: .init(url: mediaURL), contentType: "video/x-matroska"
        )))

        let client = try await StreamClient.open(local, range: "bytes=0-")
        let data = try await client.readAll()
        client.close()
        await cache.release(local)

        #expect(Int64(data.count) == total)
        #expect(Self.matchesPattern(data, from: 0))
        let starts = drive.snapshot().map(\.start)
        #expect(starts == [0, capPerResponse, 2 * capPerResponse, 3 * capPerResponse])
        #expect(await cache.coveredRanges(for: identity) == [0..<total])
    }

    // MARK: 6. M4 — Alignment rules (exact mid-block, <= 256 KiB lead, last 4 MiB tail + cacheOnly)

    @Test func alignmentRulesStoreNearStartAndTailIndexForCacheOnlyReadersAndSkipFarMidBlockPrefix() async throws {
        let total = 10 * Int64(Self.mib)
        let drive = StreamTestDrive(total: total, firstByteDelaySeconds: 0, capBytesPerSecond: 128_000_000)
        let base = try await drive.start()
        defer { drive.stop() }

        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("FlayerM4Align-\(UUID())", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let cache = RemoteMediaCache(root: root, enabled: true, capacity: 32 * Int64(Self.mib),
                                     minimumFreeSpace: 0, freeSpace: { _ in 500_000_000_000 })
        let mediaURL = base.appendingPathComponent("Movies/Align.mkv")
        let identity = RemoteCacheIdentity.drive(id: "stream-test", path: "/Movies/Align.mkv",
                                                 totalLength: total, validator: .declared("etag:m4-v1"))
        let descriptor = RemoteCacheDescriptor(identity: identity, upstream: .init(url: mediaURL),
                                               contentType: "video/x-matroska")
        let local = try #require(await cache.localURL(for: descriptor))

        // 1. Read head (first full 1 MiB block) -> aligned at 0, block 0 stored.
        let headClient = try await StreamClient.open(local, range: "bytes=0-\(Self.mib - 1)")
        let headBytes = try await headClient.readAll()
        headClient.close()
        #expect(headBytes.count == Self.mib && Self.matchesPattern(headBytes, from: 0))

        // 2. Mid-file offset 512 KiB past block 3 start (> 256 KiB, not in last 4 MiB):
        //    starts at exact offset 3 MiB + 512 KiB; block 3 is NOT stored, block 4 IS stored.
        let midStart = Int64(3 * Self.mib + 512 * 1024)
        let midEnd = Int64(5 * Self.mib)
        let midClient = try await StreamClient.open(local, range: "bytes=\(midStart)-\(midEnd - 1)")
        let midBytes = try await midClient.readAll()
        midClient.close()
        #expect(midBytes.count == Int(midEnd - midStart) && Self.matchesPattern(midBytes, from: midStart))

        // 3. Mid-file offset 128 KiB past block 2 start (<= 256 KiB):
        //    starts at block 2 start (2 MiB), delivers from 2 MiB + 128 KiB, stores block 2.
        let nearStart = Int64(2 * Self.mib + 128 * 1024)
        let nearEnd = Int64(3 * Self.mib)
        let nearClient = try await StreamClient.open(local, range: "bytes=\(nearStart)-\(nearEnd - 1)")
        let nearBytes = try await nearClient.readAll()
        nearClient.close()
        #expect(nearBytes.count == Int(nearEnd - nearStart) && Self.matchesPattern(nearBytes, from: nearStart))

        // 4. Tail index at unaligned offset inside last 4 MiB (9 MiB + 768 KiB = total - 256 KiB):
        //    starts at block 9 start (9 MiB), delivers tail 256 KiB, stores block 9.
        let tailStart = total - 256 * 1024
        let tailClient = try await StreamClient.open(local, range: "bytes=\(tailStart)-")
        let tailBytes = try await tailClient.readAll()
        tailClient.close()
        #expect(tailBytes.count == 256 * 1024 && Self.matchesPattern(tailBytes, from: tailStart))

        let requestsBeforeCacheOnly = drive.snapshot()
        #expect(requestsBeforeCacheOnly.map(\.start) == [
            0,
            midStart,
            Int64(2 * Self.mib),
            Int64(9 * Self.mib)
        ])
        #expect(await cache.coveredRanges(for: identity) == [
            0..<Int64(Self.mib),
            Int64(2 * Self.mib)..<Int64(3 * Self.mib),
            Int64(4 * Self.mib)..<Int64(5 * Self.mib),
            Int64(9 * Self.mib)..<total
        ])

        // 5. Cache-only thumbnail reader reads BOTH head and unaligned tail index with ZERO upstream traffic.
        var cacheOnlyDesc = descriptor
        cacheOnlyDesc.options = .init(cacheOnly: true, priority: .background, persistent: true)
        let thumbURL = try #require(await cache.localURL(for: cacheOnlyDesc))
        let thumbHead = try await StreamClient.open(thumbURL, range: "bytes=0-65535")
        let thumbHeadData = try await thumbHead.readAll()
        thumbHead.close()
        let thumbTail = try await StreamClient.open(thumbURL, range: "bytes=\(tailStart)-")
        let thumbTailData = try await thumbTail.readAll()
        thumbTail.close()
        #expect(thumbHeadData == headBytes.prefix(65_536))
        #expect(thumbTailData == tailBytes)
        #expect(drive.snapshot().count == requestsBeforeCacheOnly.count,
                "Cache-only reader must read both head and unaligned tail index without contacting upstream")

        await cache.release(thumbURL)
        await cache.release(local)
    }

    // MARK: 7. M5 — Two readers on one file avoid duplicate fetches and pre-start after cached stretch

    @Test func twoReadersAvoidDuplicateBlocksAndPrestartRunBeforeCachedStretchEnds() async throws {
        let total = 18 * Int64(Self.mib)
        let drive = StreamTestDrive(total: total, firstByteDelaySeconds: 0, capBytesPerSecond: 128_000_000)
        let base = try await drive.start()
        defer { drive.stop() }

        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("FlayerM5TwoReaders-\(UUID())", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = RemoteByteStore(root: root, capacity: 64 * Int64(Self.mib),
                                    minimumFreeSpace: 0, freeSpace: { _ in 500_000_000_000 })
        let mediaURL = base.appendingPathComponent("Movies/TwoReaders.mkv")
        let identity = RemoteCacheIdentity.drive(id: "stream-test", path: "/Movies/TwoReaders.mkv",
                                                 totalLength: total, validator: .declared("etag:m5-v1"))
        let fetcher = RemoteRangeFetcher(identity: identity, store: store)

        // Reader 2 populates blocks 3 MiB ..< 14 MiB (11 MiB stretch).
        let r2 = await fetcher.beginReader(upstream: .init(url: mediaURL), priority: .player, persistent: true)
        _ = try await fetcher.open(r2, method: "GET", rangeHeader: "bytes=\(3 * Self.mib)-\(14 * Self.mib - 1)",
                                   range: Int64(3 * Self.mib)..<Int64(14 * Self.mib))
        var r2Data = Data()
        while let chunk = try await fetcher.read(r2) { r2Data.append(chunk) }
        await fetcher.endReader(r2)
        #expect(r2Data.count == 11 * Self.mib && Self.matchesPattern(r2Data, from: Int64(3 * Self.mib)))
        #expect(await store.coveredRanges(for: identity) == [Int64(3 * Self.mib)..<Int64(14 * Self.mib)])

        // Reader 1 streams 0 ..< 18 MiB:
        // - Run 1 must be bounded at 0 ..< 3 MiB (never re-fetching Reader 2's committed 3..<14 MiB).
        // - As Reader 1 reads 3..<14 MiB from disk, once cursor reaches >= 6 MiB (within 8 MiB of 14 MiB),
        //   the upstream request for 14 MiB.. must start BEFORE Reader 1 finishes reading the cached stretch.
        let r1 = await fetcher.beginReader(upstream: .init(url: mediaURL), priority: .player, persistent: true)
        _ = try await fetcher.open(r1, method: "GET", rangeHeader: "bytes=0-", range: 0..<total)

        var r1Data = Data()
        var prestartedBeforeEndOfStretch = false
        while let chunk = try await fetcher.read(r1) {
            r1Data.append(chunk)
            let cursor = Int64(r1Data.count)
            if !prestartedBeforeEndOfStretch && cursor >= Int64(7 * Self.mib) && cursor < Int64(14 * Self.mib) {
                // Pause reading 7 MiB before the cached stretch ends: the 14 MiB request must
                // already have been initiated by startAfterStretch and arrive without further reads.
                try await drive.waitForRequest(start: Int64(14 * Self.mib))
                prestartedBeforeEndOfStretch = true
            }
        }
        await fetcher.endReader(r1)

        #expect(Int64(r1Data.count) == total)
        #expect(Self.matchesPattern(r1Data, from: 0))

        let requests = drive.snapshot()
        // Request 0: Reader 2 (3 MiB ..< 14 MiB)
        // Request 1: Reader 1 before stretch (0 ..< 3 MiB, bounded!)
        // Request 2: Reader 1 after stretch (14 MiB ..< 18 MiB, open-ended!)
        try #require(requests.count == 3)
        #expect(requests[1].start == 0 && requests[1].end == Int64(3 * Self.mib),
                "Reader 1's first run must stop at Reader 2's cached stretch without re-fetching it")
        #expect(requests[2].start == Int64(14 * Self.mib),
                "Reader 1 must resume upstream only after the cached stretch")
        #expect(prestartedBeforeEndOfStretch,
                "The run after the cached stretch must be requested before Reader 1 reaches the stretch end")
        #expect(await store.coveredRanges(for: identity) == [0..<total])
    }

    @Test func midRunBlockCheckStopsOpenEndedRunWhenAnotherReaderCommitsBlocksAhead() async throws {
        // 6 blocks of 16 KiB: Reader 1 starts open-ended at 0; while Reader 1 is gated after block 0,
        // Reader 2 writes blocks 2 and 3 to the store; Reader 1 must stop its upstream connection after
        // block 1 without re-fetching blocks 2 and 3, then resume upstream at block 4.
        let blockSize = 16 * 1024
        let total = Int64(6 * blockSize)
        let payload = Self.pattern(from: 0, count: Int(total))
        let url = try #require(URL(string: "https://media.invalid/mid-run-m5.mkv"))
        let identity = RemoteCacheIdentity.directURL(url, totalLength: total, validator: .etag("\"mid-m5\""))
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("FlayerM5Dynamic-\(UUID())", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = RemoteByteStore(root: root, capacity: 1 << 20, blockSize: Int64(blockSize),
                                    minimumFreeSpace: 0, freeSpace: { _ in 1 << 30 })

        actor Gate {
            var starts: [Int64] = []
            var cancelledFirst = false
            var block1Done = false
            var block1Waiters: [CheckedContinuation<Void, Never>] = []
            var allowBlock2 = false
            var block2Waiters: [CheckedContinuation<Void, Never>] = []

            func recordStart(_ start: Int64) -> Int {
                starts.append(start)
                return starts.count
            }
            func markBlock1Delivered() {
                block1Done = true
                let w = block1Waiters; block1Waiters.removeAll()
                w.forEach { $0.resume() }
            }
            func waitBlock1Delivered() async {
                if block1Done { return }
                await withCheckedContinuation { block1Waiters.append($0) }
            }
            func releaseBlock2() {
                allowBlock2 = true
                let w = block2Waiters; block2Waiters.removeAll()
                w.forEach { $0.resume() }
            }
            func waitBlock2Release() async throws {
                if allowBlock2 { return }
                await withTaskCancellationHandler {
                    await withCheckedContinuation { block2Waiters.append($0) }
                } onCancel: {
                    Task { await self.cancelAll() }
                }
                try Task.checkCancellation()
            }
            func markCancelledFirst() { cancelledFirst = true }
            func cancelAll() {
                let w = block2Waiters; block2Waiters.removeAll()
                w.forEach { $0.resume() }
            }
        }

        let gate = Gate()
        let fetcher = RemoteRangeFetcher(
            identity: identity, store: store,
            transport: RemoteCacheHTTPTransport { request in
                let field = try #require(request.value(forHTTPHeaderField: "Range"))
                let parts = field.dropFirst(6).split(separator: "-", omittingEmptySubsequences: false)
                let lo = try #require(Int64(parts[0]))
                let hi = (parts.count > 1 && !parts[1].isEmpty) ? try #require(Int64(parts[1])) : (total - 1)
                let reqIndex = await gate.recordStart(lo)
                let target = try #require(request.url)
                let response = try #require(HTTPURLResponse(
                    url: target, statusCode: 206, httpVersion: nil,
                    headerFields: [
                        "Content-Range": "bytes \(lo)-\(hi)/\(total)",
                        "Content-Length": "\(hi - lo + 1)",
                        "ETag": "\"mid-m5\""
                    ]
                ))
                let cursor = OSAllocatedUnfairLock(initialState: lo)
                return RemoteCacheHTTPExchange(
                    response: response,
                    next: {
                        let current = cursor.withLock { $0 }
                        guard current <= hi else { return nil }
                        if reqIndex == 1 && current == Int64(2 * blockSize) {
                            await gate.markBlock1Delivered()
                            try await gate.waitBlock2Release()
                        }
                        let end = min(hi + 1, current + Int64(blockSize))
                        cursor.withLock { $0 = end }
                        return payload.subdata(in: Int(current)..<Int(end))
                    },
                    cancel: {
                        if reqIndex == 1 {
                            Task { await gate.markCancelledFirst() }
                        }
                    }
                )
            }
        )

        let r1 = await fetcher.beginReader(upstream: .init(url: url), priority: .player, persistent: true)
        _ = try await fetcher.open(r1, method: "GET", rangeHeader: "bytes=0-", range: 0..<total)

        // Wait until request #1 has delivered blocks 0 and 1, then pause before block 2.
        await gate.waitBlock1Delivered()

        // Reader 2 commits blocks 2 and 3 directly into the store while Reader 1's run is still alive.
        let r2Lease = await store.pin(identity)
        #expect(await store.write(payload.subdata(in: (2 * blockSize)..<(3 * blockSize)),
                                  at: Int64(2 * blockSize), for: identity, lease: r2Lease))
        #expect(await store.write(payload.subdata(in: (3 * blockSize)..<(4 * blockSize)),
                                  at: Int64(3 * blockSize), for: identity, lease: r2Lease))
        await store.unpin(r2Lease)

        // Now release block 2 on request #1: the per-block check must stop request #1 before buffering
        // block 2, serve blocks 2 and 3 from disk, and open request #2 at block 4.
        await gate.releaseBlock2()
        var received = Data()
        while let chunk = try await fetcher.read(r1) { received.append(chunk) }
        await fetcher.endReader(r1)

        #expect(received == payload)
        #expect(await gate.starts == [0, Int64(4 * blockSize)])
        #expect(await gate.cancelledFirst == true)
        #expect(await store.coveredRanges(for: identity) == [0..<total])
    }

    // MARK: 8. N17 — UI bytesPerSecond uses sliding window over run bytes (not completed blocks)

    @Test func slidingWindowSpeedUpdatesMidBlockRollsOffOldBurstsAndDecaysToZero() async throws {
        let blockSize = Self.mib
        let total = Int64(4 * blockSize)
        let url = try #require(URL(string: "https://media.invalid/speed-window.mkv"))
        let identity = RemoteCacheIdentity.directURL(url, totalLength: total, validator: .etag("\"speed-v1\""))
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("FlayerSpeedWindow-\(UUID())", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = RemoteByteStore(root: root, capacity: 16 * Int64(Self.mib), blockSize: Int64(blockSize),
                                    minimumFreeSpace: 0, now: { Date(timeIntervalSinceReferenceDate: 0) },
                                    freeSpace: { _ in 1 << 30 })

        final class ManualClock: @unchecked Sendable {
            private let lock = NSLock()
            private var value: TimeInterval
            init(_ start: TimeInterval) { value = start }
            var now: TimeInterval { lock.withLock { value } }
            func set(_ next: TimeInterval) { lock.withLock { value = next } }
        }

        actor ChunkFeeder {
            private var queue: [Data?] = []
            private var waiter: CheckedContinuation<Data?, Error>?
            private var cancelled = false

            func push(_ data: Data?) {
                if let waiter {
                    self.waiter = nil
                    waiter.resume(returning: data)
                } else {
                    queue.append(data)
                }
            }

            func next() async throws -> Data? {
                if cancelled { throw CancellationError() }
                if !queue.isEmpty { return queue.removeFirst() }
                return try await withTaskCancellationHandler {
                    try await withCheckedThrowingContinuation { continuation in
                        if cancelled { continuation.resume(throwing: CancellationError()) }
                        else { waiter = continuation }
                    }
                } onCancel: {
                    Task { await self.cancel() }
                }
            }

            func cancel() {
                cancelled = true
                if let waiter {
                    self.waiter = nil
                    waiter.resume(throwing: CancellationError())
                }
            }
        }

        let clock = ManualClock(10.0)
        let feeder = ChunkFeeder()
        let fetcher = RemoteRangeFetcher(
            identity: identity, store: store, clock: { clock.now },
            transport: RemoteCacheHTTPTransport { request in
                let target = try #require(request.url)
                let response = try #require(HTTPURLResponse(url: target, statusCode: 206, httpVersion: nil, headerFields: [
                    "Content-Range": "bytes 0-\(total - 1)/\(total)",
                    "Content-Length": "\(total)",
                    "Accept-Ranges": "bytes",
                    "ETag": "\"speed-v1\"",
                ]))
                return RemoteCacheHTTPExchange(
                    response: response,
                    next: { try await feeder.next() },
                    cancel: { Task { await feeder.cancel() } }
                )
            }
        )

        let reader = await fetcher.beginReader(upstream: .init(url: url), priority: .player, persistent: true)
        _ = try await fetcher.open(reader, method: "GET", rangeHeader: "bytes=0-", range: 0..<total)
        #expect(await fetcher.speed() == 0)

        // 1. Mid-block chunk: 256 KiB over 0.5 s -> 512 KiB/s BEFORE block 0 completes or enters store.
        var cursor: Int64 = 0
        func deliver(_ count: Int, at time: TimeInterval) async throws {
            clock.set(time)
            let chunk = Self.pattern(from: cursor, count: count)
            cursor += Int64(count)
            await feeder.push(chunk)
            var got = 0
            while got < count {
                let piece = try #require(try await fetcher.read(reader))
                got += piece.count
            }
        }

        try await deliver(256 * 1024, at: 10.5)
        #expect(await store.bytesPresent(for: identity) == 0, "Block 0 is still incomplete on disk")
        #expect(abs(await fetcher.speed() - 524_288) < 1, "Speed must update mid-block from run bytes")

        // 2. Finish 1 MiB total by t=11.0 -> 1 MiB/s over the first 1.0 s.
        try await deliver(768 * 1024, at: 11.0)
        #expect(abs(await fetcher.speed() - 1_048_576) < 1)

        // 3. Steady 100 KiB/s for the next 4 seconds (t=12, 13, 14, 15):
        //    the old 1 MiB burst (at 10.5 & 11.0) rolls off the 4 s sliding window at t=15.0.
        for second in [12.0, 13.0, 14.0, 15.0] {
            try await deliver(100 * 1024, at: second)
        }
        #expect(abs(await fetcher.speed() - 102_400) < 1,
                "Old burst must leave the 4 s sliding window so speed reflects recent 100 KiB/s")

        // 4. Stall decay: 2 s with no bytes -> half window remains (50 KiB/s); 4 s -> 0 B/s.
        clock.set(17.0)
        #expect(abs(await fetcher.speed() - 51_200) < 1)
        clock.set(19.0)
        #expect(await fetcher.speed() == 0)

        // 5. New traffic after stall ramps back up and resets to 0 immediately when idle.
        try await deliver(100 * 1024, at: 20.0)
        try await deliver(100 * 1024, at: 20.5)
        #expect(await fetcher.speed() > 0)

        await fetcher.endReader(reader)
        await fetcher.unregister()
        #expect(await fetcher.speed() == 0, "Speed must reset to 0 once all readers and runs end")
    }

    @Test func proxyProgressPublishesLiveSlidingWindowSpeedBeforeFirstBlockCompletes() async throws {
        let blockSize = Self.mib
        let total = Int64(2 * blockSize)
        let url = try #require(URL(string: "https://media.invalid/proxy-speed.mkv"))
        let identity = RemoteCacheIdentity.directURL(url, totalLength: total, validator: .etag("\"pspeed-v1\""))
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("FlayerProxySpeed-\(UUID())", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = RemoteByteStore(root: root, capacity: 16 * Int64(Self.mib), blockSize: Int64(blockSize),
                                    minimumFreeSpace: 0, now: { Date(timeIntervalSinceReferenceDate: 0) },
                                    freeSpace: { _ in 1 << 30 })

        final class StepClock: @unchecked Sendable {
            private let lock = NSLock()
            private var value: TimeInterval = 0
            var now: TimeInterval { lock.withLock { value } }
            func set(_ next: TimeInterval) { lock.withLock { value = next } }
        }

        let clock = StepClock()
        let firstChunkSize = 64 * 1024
        let step = OSAllocatedUnfairLock(initialState: 0)
        let gate = OSAllocatedUnfairLock(initialState: (released: false, continuation: nil as CheckedContinuation<Void, Never>?))
        let transport = RemoteCacheHTTPTransport { request in
            let target = try #require(request.url)
            let response = try #require(HTTPURLResponse(url: target, statusCode: 206, httpVersion: nil, headerFields: [
                "Content-Range": "bytes 0-\(total - 1)/\(total)",
                "Content-Length": "\(total)",
                "Accept-Ranges": "bytes",
                "ETag": "\"pspeed-v1\"",
            ]))
            return RemoteCacheHTTPExchange(
                response: response,
                next: {
                    let call = step.withLock { $0 += 1; return $0 }
                    if call == 1 {
                        clock.set(1.0)
                        return Self.pattern(from: 0, count: firstChunkSize)
                    }
                    if call == 2 {
                        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                            let already = gate.withLock { state -> Bool in
                                if state.released { return true }
                                state.continuation = continuation
                                return false
                            }
                            if already { continuation.resume() }
                        }
                        clock.set(2.0)
                        return Self.pattern(from: Int64(firstChunkSize), count: Int(total) - firstChunkSize)
                    }
                    return nil
                },
                cancel: {
                    let cont = gate.withLock { state -> CheckedContinuation<Void, Never>? in
                        state.released = true
                        defer { state.continuation = nil }
                        return state.continuation
                    }
                    cont?.resume()
                }
            )
        }

        let proxy = RemoteCacheProxy(store: store, clock: { clock.now }, transport: transport)
        let local = try #require(await proxy.register(descriptor: RemoteCacheDescriptor(
            identity: identity, upstream: .init(url: url), contentType: "video/x-matroska"
        )))
        let stream = await proxy.progress(for: identity)
        var iter = stream.makeAsyncIterator()
        let initial = try #require(await iter.next())
        #expect(initial.bytesPresent == 0 && initial.bytesPerSecond == 0)

        let clientTask = Task<Data, Error> {
            let client = try await StreamClient.open(local, range: "bytes=0-")
            defer { client.close() }
            return try await client.readAll()
        }

        // First progress update after 64 KiB arrives at t=1.0: 0 blocks committed yet, live speed = 64 KiB/s.
        let midBlock = try #require(await iter.next())
        #expect(midBlock.bytesPresent == 0, "No 1 MiB block has completed yet")
        #expect(abs(midBlock.bytesPerSecond - Double(firstChunkSize)) < 1,
                "Proxy progress must publish live run bytesPerSecond before block 0 completes")

        // Release remaining bytes and finish the read; final progress reflects full coverage and idle speed 0.
        let cont = gate.withLock { state -> CheckedContinuation<Void, Never>? in
            state.released = true
            defer { state.continuation = nil }
            return state.continuation
        }
        cont?.resume()

        let full = try await clientTask.value
        #expect(Int64(full.count) == total && Self.matchesPattern(full, from: 0))
        await proxy.unregister(local)
        await proxy.publishChanges(for: identity)
        var latest = midBlock
        while latest.bytesPresent < total || latest.bytesPerSecond != 0 {
            guard let next = await iter.next() else { break }
            latest = next
        }
        #expect(latest.bytesPresent == total)
        #expect(latest.bytesPerSecond == 0)
    }

    // MARK: 9. Fix Round 1 — core:F1, core:F3/F4, core:F5, failures:F7/core:F7, core:F8

    @Test(arguments: [503, 403])
    func midStreamNon2xxErrorBodyNeverReachesLoopbackClientAfter206Headers(errorStatus: Int) async throws {
        let blockSize = 64 * 1024
        let total = Int64(4 * blockSize)
        let errorPayload = Data("<html><body>ERROR-\(errorStatus)-MUST-NEVER-STREAM</body></html>".utf8)
        let url = try #require(URL(string: "https://media.invalid/mid-stream-\(errorStatus).mkv"))
        let identity = RemoteCacheIdentity.drive(id: "core-f1", path: "/mid-stream-\(errorStatus).mkv",
                                                 totalLength: total, validator: .declared("etag:f1-\(errorStatus)"))

        // Case A: Reader receives initial data on run 1, run 1 expires after short suspensionLimit,
        // and replacement run 2 receives non-2xx with an HTML error body.
        do {
            let root = FileManager.default.temporaryDirectory
                .appendingPathComponent("FlayerCoreF1Susp-\(errorStatus)-\(UUID())", isDirectory: true)
            defer { try? FileManager.default.removeItem(at: root) }
            let store = RemoteByteStore(root: root, capacity: 0, blockSize: Int64(blockSize),
                                        minimumFreeSpace: 0, freeSpace: { _ in 0 })
            let attempts = OSAllocatedUnfairLock(initialState: 0)
            let run1Cancelled = AsyncStream<Void>.makeStream()
            defer { run1Cancelled.continuation.finish() }
            let pacingFired = AsyncStream<Void>.makeStream()
            defer { pacingFired.continuation.finish() }
            let timerClock = LocalVirtualClock()
            let transport = RemoteCacheHTTPTransport { request in
                let attempt = attempts.withLock { $0 += 1; return $0 }
                let target = try #require(request.url)
                if attempt == 1 {
                    let response = try #require(HTTPURLResponse(url: target, statusCode: 206, httpVersion: nil, headerFields: [
                        "Content-Range": "bytes 0-\(total - 1)/\(total)",
                        "Content-Length": "\(total)",
                        "Accept-Ranges": "bytes",
                        "ETag": "\"f1-v1\"",
                    ]))
                    let step = OSAllocatedUnfairLock(initialState: 0)
                    return RemoteCacheHTTPExchange(
                        response: response,
                        next: {
                            let idx = step.withLock { $0 += 1; return $0 }
                            if idx == 1 { return Self.pattern(from: 0, count: blockSize) }
                            // Hold open until virtual suspension timer cancels run 1.
                            try await Task.sleep(for: .seconds(10))
                            return nil
                        },
                        cancel: { run1Cancelled.continuation.yield(()) }
                    )
                }
                let response = try #require(HTTPURLResponse(url: target, statusCode: errorStatus, httpVersion: nil, headerFields: [
                    "Content-Length": "\(errorPayload.count)",
                    "Content-Type": "text/html",
                ]))
                let sent = OSAllocatedUnfairLock(initialState: false)
                return RemoteCacheHTTPExchange(
                    response: response,
                    next: { sent.withLock { if $0 { return nil }; $0 = true; return errorPayload } },
                    cancel: {}
                )
            }

            // tests:T2: drive run 1 expiry deterministically via onPacing + virtual clock + cancel event
            // (no fixed wall-clock sleep), and collect every chunk to verify no error byte ever leaks.
            let fetcher = RemoteRangeFetcher(
                identity: identity, store: store, clock: { timerClock.now }, transport: transport,
                onPacing: { _, _ in pacingFired.continuation.yield(()) },
                suspensionLimit: .milliseconds(80), retryDelays: [],
                timerSleep: { try await timerClock.sleep(for: $0) },
                pacingHighWater: Int64(blockSize), pacingLowWater: Int64(blockSize / 2)
            )
            let directReader = await fetcher.beginReader(upstream: .init(url: url), priority: .player,
                                                         persistent: false, acknowledgeDelivery: true)
            _ = try await fetcher.open(directReader, method: "GET", rangeHeader: "bytes=0-", range: 0..<total)
            // Do not acknowledge hand-off so pacing engages after block 0.
            let firstChunk = try #require(try await fetcher.read(directReader))
            #expect(firstChunk == Self.pattern(from: 0, count: blockSize))
            var pacingIter = pacingFired.stream.makeAsyncIterator()
            _ = await pacingIter.next()
            try await Self.waitUntil { timerClock.pendingCount >= 1 }
            // Expire run 1 on the virtual clock and wait for the transport cancel event before acknowledging.
            await timerClock.advance(by: 0.1)
            var cancelIter = run1Cancelled.stream.makeAsyncIterator()
            _ = await cancelIter.next()
            await fetcher.didHandOff(directReader, count: firstChunk.count)

            let expectedError: RemoteCacheFetchError = errorStatus == 403 ? .unauthorized : .invalidResponse
            var collected = firstChunk
            await #expect(throws: expectedError) {
                while let chunk = try await fetcher.read(directReader) {
                    collected.append(chunk)
                }
            }
            await fetcher.endReader(directReader)
            #expect(collected == Self.pattern(from: 0, count: blockSize),
                    "Replacement run getting \(errorStatus) must deliver zero extra/error bytes")
            #expect(collected.range(of: errorPayload) == nil)
            #expect(attempts.withLock { $0 } == 2)
        }

        // Case B: End-to-end loopback proxy: block 0 is cached, open() commits 206 headers immediately,
        // and the follow-on run at block 1 receives 503/403 with an HTML error body.
        do {
            let root = FileManager.default.temporaryDirectory
                .appendingPathComponent("FlayerCoreF1Proxy-\(errorStatus)-\(UUID())", isDirectory: true)
            defer { try? FileManager.default.removeItem(at: root) }
            let store = RemoteByteStore(root: root, capacity: 4 * Int64(blockSize), blockSize: Int64(blockSize),
                                        minimumFreeSpace: 0, freeSpace: { _ in 1 << 30 })
            let wrote = await store.write(Self.pattern(from: 0, count: blockSize), at: 0, for: identity,
                                          contentType: "video/x-matroska")
            #expect(wrote)

            let transport = RemoteCacheHTTPTransport { request in
                let target = try #require(request.url)
                let response = try #require(HTTPURLResponse(url: target, statusCode: errorStatus, httpVersion: nil, headerFields: [
                    "Content-Length": "\(errorPayload.count)",
                    "Content-Type": "text/html",
                ]))
                let sent = OSAllocatedUnfairLock(initialState: false)
                return RemoteCacheHTTPExchange(
                    response: response,
                    next: { sent.withLock { if $0 { return nil }; $0 = true; return errorPayload } },
                    cancel: {}
                )
            }
            let cache = RemoteMediaCache(root: root, capacity: 4 * Int64(blockSize), blockSize: Int64(blockSize),
                                         minimumFreeSpace: 0, freeSpace: { _ in 1 << 30 },
                                         transport: transport, retryDelays: [])
            let local = try #require(await cache.localURL(for: RemoteCacheDescriptor(
                identity: identity, upstream: .init(url: url), contentType: "video/x-matroska"
            )))

            let client = try await StreamClient.open(local, range: "bytes=0-")
            let received = try await client.readAll()
            client.close()
            await cache.release(local)

            #expect(received.count == blockSize,
                    "Loopback response must end right after valid media bytes; got \(received.count) bytes")
            #expect(Self.matchesPattern(received, from: 0),
                    "Every delivered byte must be genuine media; no byte of the \(errorStatus) error body may leak")
            #expect(received.range(of: errorPayload) == nil)
        }
    }

    @Test func deliveryNeverWaitsForStalledStoreWriteAndWriteQueueCapsAt8MiB() async throws {
        let blockSize = Self.mib
        let total = Int64(12 * blockSize)
        let url = try #require(URL(string: "https://media.invalid/stalled-write.mkv"))
        let identity = RemoteCacheIdentity.drive(id: "core-f3f4", path: "/stalled-write.mkv",
                                                 totalLength: total, validator: .declared("etag:write-cap"))
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("FlayerWriteQueueCap-\(UUID())", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = RemoteByteStore(root: root, capacity: 32 * Int64(blockSize), blockSize: Int64(blockSize),
                                    minimumFreeSpace: 0, freeSpace: { _ in 1 << 30 })

        // Gate that holds the store write queue starting at block 0 until released.
        let writeEntered = AsyncStream<Int64>.makeStream()
        defer { writeEntered.continuation.finish() }
        let writeGate = OSAllocatedUnfairLock(initialState: (open: false, waiters: [CheckedContinuation<Void, Never>]()))
        func releaseWrites() {
            let waiters = writeGate.withLock { state -> [CheckedContinuation<Void, Never>] in
                state.open = true
                defer { state.waiters.removeAll() }
                return state.waiters
            }
            waiters.forEach { $0.resume() }
        }

        let suspendEvents = AsyncStream<Bool>.makeStream()
        defer { suspendEvents.continuation.finish() }
        let transportState = OSAllocatedUnfairLock(initialState: (requests: 0, blocksServed: 0))
        let transport = RemoteCacheHTTPTransport { request in
            transportState.withLock { $0.requests += 1 }
            let target = try #require(request.url)
            let response = try #require(HTTPURLResponse(url: target, statusCode: 206, httpVersion: nil, headerFields: [
                "Content-Range": "bytes 0-\(total - 1)/\(total)",
                "Content-Length": "\(total)",
                "Accept-Ranges": "bytes",
                "ETag": "\"write-cap\"",
                "Content-Type": "video/x-matroska",
            ]))
            return RemoteCacheHTTPExchange(
                response: response,
                next: {
                    let index = transportState.withLock { state -> Int in
                        let idx = state.blocksServed
                        state.blocksServed += 1
                        return idx
                    }
                    guard index < 12 else { return nil }
                    return Self.pattern(from: Int64(index * blockSize), count: blockSize)
                },
                cancel: {},
                setSuspended: { value in suspendEvents.continuation.yield(value) }
            )
        }

        let fetcher = RemoteRangeFetcher(
            identity: identity, store: store, transport: transport,
            onBeforeStoreWrite: { offset in
                writeEntered.continuation.yield(offset)
                await withCheckedContinuation { cont in
                    let immediate = writeGate.withLock { state -> Bool in
                        if state.open { return true }
                        state.waiters.append(cont)
                        return false
                    }
                    if immediate { cont.resume() }
                }
            }
        )

        let reader1 = await fetcher.beginReader(upstream: .init(url: url), priority: .player,
                                                persistent: true, acknowledgeDelivery: true)
        _ = try await fetcher.open(reader1, method: "GET", rangeHeader: "bytes=0-", range: 0..<total)

        // Read 9 blocks (9 MiB > 8 MiB write queue limit) while store.write is completely stalled on block 0.
        var received1 = Data()
        while received1.count < 9 * blockSize {
            let chunk = try #require(try await fetcher.read(reader1))
            received1.append(chunk)
            await fetcher.didHandOff(reader1, count: chunk.count)
        }
        #expect(Self.matchesPattern(received1, from: 0), "Delivery must never wait for stalled store.write")

        // Verify block 0's write is indeed stalled in the queue.
        var writeIter = writeEntered.stream.makeAsyncIterator()
        #expect(await writeIter.next() == 0)
        let queued = await fetcher.pendingWriteBytesCount()
        #expect(queued > RemoteRangeFetcher.defaultMaxQueuedWriteBytes,
                "Expected > 8 MiB queued while store write is stalled, got \(queued)")

        // Short seek back into block 0 while block 0 is STILL waiting in the write queue:
        // must open and read from memory immediately with ZERO store wait and ZERO second upstream request!
        let reader2 = await fetcher.beginReader(upstream: .init(url: url), priority: .player, persistent: true)
        let head2 = try await fetcher.open(reader2, method: "GET", rangeHeader: "bytes=4096-131071", range: 4096..<131_072)
        #expect(head2.status == 206)
        var seekBack = Data()
        while let chunk = try await fetcher.read(reader2) { seekBack.append(chunk) }
        #expect(seekBack == Self.pattern(from: 4096, count: 131_072 - 4096))
        #expect(transportState.withLock { $0.requests } == 1,
                "Short seek back into a queued-for-write block must serve from memory with zero new requests")

        // Verify the run paused upstream reading once queued writes exceeded 8 MiB.
        var suspendIter = suspendEvents.stream.makeAsyncIterator()
        var sawPause = false
        while let value = await suspendIter.next() {
            if value { sawPause = true; break }
        }
        #expect(sawPause, "Run must pause reading upstream once more than 8 MiB are queued for writing")
        let blocksWhilePaused = transportState.withLock { $0.blocksServed }
        #expect(blocksWhilePaused < 12, "Run must stop reading before EOF while write queue exceeds 8 MiB")

        // Release the write queue: the run must resume, finish all 12 MiB, and persist every block.
        releaseWrites()
        while let chunk = try await fetcher.read(reader1) {
            received1.append(chunk)
            await fetcher.didHandOff(reader1, count: chunk.count)
        }
        await fetcher.endReader(reader2)
        await fetcher.endReader(reader1)

        #expect(Int64(received1.count) == total)
        #expect(Self.matchesPattern(received1, from: 0))
        #expect(transportState.withLock { $0.requests } == 1)
        #expect(await fetcher.pendingWriteBytesCount() == 0)
        #expect(await store.coveredRanges(for: identity) == [0..<total])
    }

    @Test func midBlockRetryValidatesServerValidatorsAndSkipsStoringUnvalidatedMixedBlocks() async throws {
        let blockSize = 32 * 1024
        let total = Int64(3 * blockSize)
        let dropPoint = blockSize + 8 * 1024
        let url = try #require(URL(string: "https://media.invalid/validator-seq.mkv"))

        // (a) Declared identity, mid-block retry gets a DIFFERENT ETag (same length) -> .changed + invalidate.
        do {
            let root = FileManager.default.temporaryDirectory.appendingPathComponent("FlayerValETag-\(UUID())", isDirectory: true)
            defer { try? FileManager.default.removeItem(at: root) }
            let store = RemoteByteStore(root: root, capacity: 2 << 20, blockSize: Int64(blockSize),
                                        minimumFreeSpace: 0, freeSpace: { _ in 1 << 30 })
            let identity = RemoteCacheIdentity.drive(id: "val-etag", path: "/v.mkv",
                                                     totalLength: total, validator: .declared("etag:declared-only"))
            let attempts = OSAllocatedUnfairLock(initialState: 0)
            let fetcher = RemoteRangeFetcher(
                identity: identity, store: store, clock: { 0 },
                transport: RemoteCacheHTTPTransport { request in
                    let n = attempts.withLock { $0 += 1; return $0 }
                    let start = n == 1 ? 0 : dropPoint
                    let etag = n == 1 ? "\"srv-v1\"" : "\"srv-v2\""
                    let target = try #require(request.url)
                    let response = try #require(HTTPURLResponse(url: target, statusCode: 206, httpVersion: nil, headerFields: [
                        "Content-Range": "bytes \(start)-\(total - 1)/\(total)",
                        "Content-Length": "\(total - Int64(start))",
                        "ETag": etag,
                    ]))
                    let step = OSAllocatedUnfairLock(initialState: 0)
                    return RemoteCacheHTTPExchange(response: response, next: {
                        let c = step.withLock { $0 += 1; return $0 }
                        if n == 1 {
                            if c == 1 { return Self.pattern(from: 0, count: dropPoint) }
                            throw RemoteCacheFetchError.upstream
                        }
                        return c == 1 ? Self.pattern(from: Int64(start), count: Int(total) - start) : nil
                    }, cancel: {})
                },
                sleep: { _ in }
            )
            let reader = await fetcher.beginReader(upstream: .init(url: url), priority: .player, persistent: true)
            _ = try await fetcher.open(reader, method: "GET", rangeHeader: "bytes=0-", range: 0..<total)
            await #expect(throws: RemoteCacheFetchError.changed) {
                while try await fetcher.read(reader) != nil {}
            }
            await fetcher.endReader(reader)
            #expect(await store.coveredRanges(for: identity).isEmpty,
                    "Changed server ETag on retry must invalidate representation")
        }

        // (b) Declared identity, mid-block retry gets a DIFFERENT Last-Modified (no ETag, same length) -> .changed.
        do {
            let root = FileManager.default.temporaryDirectory.appendingPathComponent("FlayerValLM-\(UUID())", isDirectory: true)
            defer { try? FileManager.default.removeItem(at: root) }
            let store = RemoteByteStore(root: root, capacity: 2 << 20, blockSize: Int64(blockSize),
                                        minimumFreeSpace: 0, freeSpace: { _ in 1 << 30 })
            let identity = RemoteCacheIdentity.drive(id: "val-lm", path: "/v.mkv",
                                                     totalLength: total, validator: .declared("modified:declared-only"))
            let attempts = OSAllocatedUnfairLock(initialState: 0)
            let fetcher = RemoteRangeFetcher(
                identity: identity, store: store, clock: { 0 },
                transport: RemoteCacheHTTPTransport { request in
                    let n = attempts.withLock { $0 += 1; return $0 }
                    let start = n == 1 ? 0 : dropPoint
                    let lm = n == 1 ? "Mon, 01 Jan 2024 00:00:00 GMT" : "Tue, 02 Jan 2024 00:00:00 GMT"
                    let target = try #require(request.url)
                    let response = try #require(HTTPURLResponse(url: target, statusCode: 206, httpVersion: nil, headerFields: [
                        "Content-Range": "bytes \(start)-\(total - 1)/\(total)",
                        "Content-Length": "\(total - Int64(start))",
                        "Last-Modified": lm,
                    ]))
                    let step = OSAllocatedUnfairLock(initialState: 0)
                    return RemoteCacheHTTPExchange(response: response, next: {
                        let c = step.withLock { $0 += 1; return $0 }
                        if n == 1 {
                            if c == 1 { return Self.pattern(from: 0, count: dropPoint) }
                            throw RemoteCacheFetchError.upstream
                        }
                        return c == 1 ? Self.pattern(from: Int64(start), count: Int(total) - start) : nil
                    }, cancel: {})
                },
                sleep: { _ in }
            )
            let reader = await fetcher.beginReader(upstream: .init(url: url), priority: .player, persistent: true)
            _ = try await fetcher.open(reader, method: "GET", rangeHeader: "bytes=0-", range: 0..<total)
            await #expect(throws: RemoteCacheFetchError.changed) {
                while try await fetcher.read(reader) != nil {}
            }
            await fetcher.endReader(reader)
            #expect(await store.coveredRanges(for: identity).isEmpty,
                    "Changed server Last-Modified on retry must invalidate representation")
        }

        // (c) Neither response carries ETag or Last-Modified (mid-block retry AND mid-block short 206):
        // bytes are delivered byte-exact, mixed block 1 is NOT stored, single-response blocks 0 & 2 ARE stored.
        for isShort206 in [false, true] {
            let root = FileManager.default.temporaryDirectory
                .appendingPathComponent("FlayerValNone-\(isShort206)-\(UUID())", isDirectory: true)
            defer { try? FileManager.default.removeItem(at: root) }
            let store = RemoteByteStore(root: root, capacity: 2 << 20, blockSize: Int64(blockSize),
                                        minimumFreeSpace: 0, freeSpace: { _ in 1 << 30 })
            let identity = RemoteCacheIdentity.drive(id: "val-none-\(isShort206)", path: "/v.mkv",
                                                     totalLength: total, validator: .declared("etag:declared-only"))
            let attempts = OSAllocatedUnfairLock(initialState: 0)
            let fetcher = RemoteRangeFetcher(
                identity: identity, store: store, clock: { 0 },
                transport: RemoteCacheHTTPTransport { request in
                    let n = attempts.withLock { $0 += 1; return $0 }
                    let start = n == 1 ? 0 : dropPoint
                    let endExclusive = (n == 1 && isShort206) ? dropPoint : Int(total)
                    let target = try #require(request.url)
                    let response = try #require(HTTPURLResponse(url: target, statusCode: 206, httpVersion: nil, headerFields: [
                        "Content-Range": "bytes \(start)-\(endExclusive - 1)/\(total)",
                        "Content-Length": "\(endExclusive - start)",
                    ]))
                    let step = OSAllocatedUnfairLock(initialState: 0)
                    return RemoteCacheHTTPExchange(response: response, next: {
                        let c = step.withLock { $0 += 1; return $0 }
                        if n == 1 {
                            if c == 1 { return Self.pattern(from: 0, count: dropPoint) }
                            if isShort206 { return nil }
                            throw RemoteCacheFetchError.upstream
                        }
                        return c == 1 ? Self.pattern(from: Int64(start), count: Int(total) - start) : nil
                    }, cancel: {})
                },
                sleep: { _ in }
            )
            let reader = await fetcher.beginReader(upstream: .init(url: url), priority: .player, persistent: true)
            _ = try await fetcher.open(reader, method: "GET", rangeHeader: "bytes=0-", range: 0..<total)
            var out = Data()
            while let chunk = try await fetcher.read(reader) { out.append(chunk) }
            await fetcher.endReader(reader)

            #expect(Int64(out.count) == total && Self.matchesPattern(out, from: 0))
            #expect(await store.coveredRanges(for: identity) == [
                0..<Int64(blockSize),
                Int64(2 * blockSize)..<total,
            ], "Mixed unvalidated block 1 must NOT be written to the store (isShort206=\(isShort206))")
        }
    }

    @Test func pumpInvalidationDuringAwaitAndPreHeaderSuspensionExpiryAlwaysWakeWaiters() async throws {
        // Use 256 KiB blocks so 2 * blockSize (512 KiB) exceeds minTakeoverDistance (256 KiB)
        // and reader 2 starts an independent run that invalidates while run 1 is awaiting.
        let blockSize = 256 * 1024
        let total = Int64(4 * blockSize)
        let url = try #require(URL(string: "https://media.invalid/pump-exits.mkv"))

        // (a) failures:F7 — invalidation during an await in pump marks run finished/failed and wakes waiters.
        do {
            let root = FileManager.default.temporaryDirectory.appendingPathComponent("FlayerPumpInv-\(UUID())", isDirectory: true)
            defer { try? FileManager.default.removeItem(at: root) }
            let store = RemoteByteStore(root: root, capacity: 2 << 20, blockSize: Int64(blockSize),
                                        minimumFreeSpace: 0, freeSpace: { _ in 1 << 30 })
            let identity = RemoteCacheIdentity.directURL(url, totalLength: total, validator: .etag("\"inv-v1\""))

            let req1Entered = AsyncStream<Void>.makeStream()
            defer { req1Entered.continuation.finish() }
            let req1Gate = OSAllocatedUnfairLock(initialState: (open: false, cont: nil as CheckedContinuation<Void, Never>?))
            let fetcher = RemoteRangeFetcher(
                identity: identity, store: store, clock: { 0 },
                transport: RemoteCacheHTTPTransport { request in
                    let range = request.value(forHTTPHeaderField: "Range") ?? ""
                    let target = try #require(request.url)
                    if range.hasPrefix("bytes=0-") {
                        req1Entered.continuation.yield(())
                        await withCheckedContinuation { cont in
                            let go = req1Gate.withLock { state -> Bool in
                                if state.open { return true }
                                state.cont = cont
                                return false
                            }
                            if go { cont.resume() }
                        }
                        let response = try #require(HTTPURLResponse(url: target, statusCode: 206, httpVersion: nil, headerFields: [
                            "Content-Range": "bytes 0-\(total - 1)/\(total)",
                            "Content-Length": "\(total)",
                            "ETag": "\"inv-v1\"",
                        ]))
                        return RemoteCacheHTTPExchange(response: response, next: { nil }, cancel: {})
                    }
                    // Second run sees changed length -> triggers invalidateRepresentation() while run 1 is awaiting.
                    let response = try #require(HTTPURLResponse(url: target, statusCode: 206, httpVersion: nil, headerFields: [
                        "Content-Range": "bytes 0-\(total)/\(total + 1)",
                        "Content-Length": "\(total + 1)",
                        "ETag": "\"inv-v2\"",
                    ]))
                    return RemoteCacheHTTPExchange(response: response, next: { nil }, cancel: {})
                },
                retryDelays: []
            )

            let r1 = await fetcher.beginReader(upstream: .init(url: url), priority: .player, persistent: true)
            let open1 = Task { try await fetcher.open(r1, method: "GET", rangeHeader: "bytes=0-", range: 0..<total) }
            var iter = req1Entered.stream.makeAsyncIterator()
            _ = await iter.next()

            let r2 = await fetcher.beginReader(upstream: .init(url: url), priority: .player, persistent: true)
            await #expect(throws: RemoteCacheFetchError.changed) {
                _ = try await fetcher.open(r2, method: "GET", rangeHeader: "bytes=\(2 * blockSize)-",
                                           range: Int64(2 * blockSize)..<total)
            }
            await fetcher.endReader(r2)

            // Release run 1's upstream open: run 1 must finish with .changed and wake open1 (no hang).
            let cont = req1Gate.withLock { state -> CheckedContinuation<Void, Never>? in
                state.open = true
                defer { state.cont = nil }
                return state.cont
            }
            cont?.resume()

            await #expect(throws: RemoteCacheFetchError.changed) {
                _ = try await open1.value
            }
            await fetcher.endReader(r1)
        }
    }

    @Test func preHeaderPreemptedRunExpiryWakesReaderAndStartsFreshRunWithout502() async throws {
        let blockSize = 256 * 1024
        let total = Int64(4 * blockSize) // 1 MiB
        let farOffset = Int64(2 * blockSize) // 512 KiB > minTakeoverDistance (256 KiB)
        let url = try #require(URL(string: "https://media.invalid/prehead-expiry.mkv"))
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("FlayerPreHeadExp2-\(UUID())", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = RemoteByteStore(root: root, capacity: 0, blockSize: Int64(blockSize),
                                    minimumFreeSpace: 0, freeSpace: { _ in 0 })
        let identity = RemoteCacheIdentity.directURL(url, totalLength: total, validator: .etag("\"prehead-v2\""))

        let req1Entered = AsyncStream<Void>.makeStream()
        defer { req1Entered.continuation.finish() }
        let state = OSAllocatedUnfairLock(initialState: (headCalls: 0, cancelledFirst: false))
        let fetcher = RemoteRangeFetcher(
            identity: identity, store: store, clock: { 0 },
            transport: RemoteCacheHTTPTransport { request in
                let range = request.value(forHTTPHeaderField: "Range") ?? ""
                let target = try #require(request.url)
                if range.hasPrefix("bytes=0-") {
                    let call = state.withLock { $0.headCalls += 1; return $0.headCalls }
                    if call == 1 {
                        req1Entered.continuation.yield(())
                        try await withTaskCancellationHandler {
                            try await Task.sleep(for: .seconds(10))
                        } onCancel: {
                            state.withLock { $0.cancelledFirst = true }
                        }
                        throw CancellationError()
                    }
                    let response = try #require(HTTPURLResponse(url: target, statusCode: 206, httpVersion: nil, headerFields: [
                        "Content-Range": "bytes 0-\(total - 1)/\(total)",
                        "Content-Length": "\(total)",
                        "ETag": "\"prehead-v2\"",
                    ]))
                    let sent = OSAllocatedUnfairLock(initialState: false)
                    return RemoteCacheHTTPExchange(response: response, next: {
                        sent.withLock { if $0 { return nil }; $0 = true; return Self.pattern(from: 0, count: Int(total)) }
                    }, cancel: {})
                }
                let response = try #require(HTTPURLResponse(url: target, statusCode: 206, httpVersion: nil, headerFields: [
                    "Content-Range": "bytes \(farOffset)-\(total - 1)/\(total)",
                    "Content-Length": "\(total - farOffset)",
                    "ETag": "\"prehead-v2\"",
                ]))
                let sent = OSAllocatedUnfairLock(initialState: false)
                return RemoteCacheHTTPExchange(response: response, next: {
                    sent.withLock { if $0 { return nil }; $0 = true; return Self.pattern(from: farOffset, count: Int(total - farOffset)) }
                }, cancel: {})
            },
            suspensionLimit: .milliseconds(80),
            retryDelays: []
        )

        let r1 = await fetcher.beginReader(upstream: .init(url: url), priority: .player, persistent: false)
        let open1 = Task { try await fetcher.open(r1, method: "GET", rangeHeader: "bytes=0-", range: 0..<total) }
        var iter = req1Entered.stream.makeAsyncIterator()
        _ = await iter.next()

        // Reader 2 opens at 512 KiB (> 256 KiB takeover limit): preempts run 1 before its headers arrive!
        // Keep Reader 2 open until run 1's 80 ms suspension timer expires.
        let r2 = await fetcher.beginReader(upstream: .init(url: url), priority: .player, persistent: false)
        _ = try await fetcher.open(r2, method: "GET", rangeHeader: "bytes=\(farOffset)-", range: farOffset..<total)
        _ = try await fetcher.read(r2)

        // Run 1 expires while suspended before headers; open1 must start replacement request #2 and succeed!
        let head1 = try await open1.value
        #expect(head1.status == 206)
        var out1 = Data()
        while let chunk = try await fetcher.read(r1) { out1.append(chunk) }
        await fetcher.endReader(r1)
        await fetcher.endReader(r2)

        #expect(Int64(out1.count) == total && Self.matchesPattern(out1, from: 0))
        let snap = state.withLock { $0 }
        #expect(snap.cancelledFirst == true)
        #expect(snap.headCalls == 2, "Expired pre-header run must silently start a fresh replacement run")
    }

    @Test func multiOwnerRunPacesByFurthestAheadOwnerWithoutStallingFasterReader() async throws {
        let blockSize = 64 * 1024
        let total = Int64(8 * blockSize)
        let url = try #require(URL(string: "https://media.invalid/multi-owner-pace.mkv"))
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("FlayerMultiOwner-\(UUID())", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = RemoteByteStore(root: root, capacity: 0, blockSize: Int64(blockSize),
                                    minimumFreeSpace: 0, freeSpace: { _ in 0 })
        let identity = RemoteCacheIdentity.directURL(url, totalLength: total, validator: .etag("\"multi-owner\""))

        let starts = OSAllocatedUnfairLock(initialState: [String]())
        let fetcher = RemoteRangeFetcher(
            identity: identity, store: store, clock: { 0 },
            transport: RemoteCacheHTTPTransport { request in
                let range = request.value(forHTTPHeaderField: "Range") ?? ""
                starts.withLock { $0.append(range) }
                let startOffset: Int64
                if range.hasPrefix("bytes="), let dash = range.dropFirst(6).split(separator: "-").first,
                   let parsed = Int64(dash) {
                    startOffset = parsed
                } else {
                    startOffset = 0
                }
                let target = try #require(request.url)
                let response = try #require(HTTPURLResponse(url: target, statusCode: 206, httpVersion: nil, headerFields: [
                    "Content-Range": "bytes \(startOffset)-\(total - 1)/\(total)",
                    "Content-Length": "\(total - startOffset)",
                    "ETag": "\"multi-owner\"",
                ]))
                let cursor = OSAllocatedUnfairLock(initialState: startOffset)
                return RemoteCacheHTTPExchange(response: response, next: {
                    let nextSlice: (Int64, Int)? = cursor.withLock { pos in
                        guard pos < total else { return nil }
                        let count = Int(min(Int64(blockSize), total - pos))
                        let s = pos
                        pos += Int64(count)
                        return (s, count)
                    }
                    guard let (s, count) = nextSlice else { return nil }
                    return Self.pattern(from: s, count: count)
                }, cancel: {})
            },
            suspensionLimit: .seconds(20),
            pacingHighWater: Int64(2 * blockSize),
            pacingLowWater: Int64(blockSize)
        )

        // Slow owner A opens at 0, reads 64 KiB, and stops reading.
        let slowOwner = await fetcher.beginReader(upstream: .init(url: url), priority: .player,
                                                  persistent: false, acknowledgeDelivery: true)
        _ = try await fetcher.open(slowOwner, method: "GET", rangeHeader: "bytes=0-", range: 0..<total)
        let firstA = try #require(try await fetcher.read(slowOwner))
        await fetcher.didHandOff(slowOwner, count: firstA.count)

        // Fast owner B joins the same run at 64 KiB and reads all the way to EOF (8 blocks > 2-block high water)
        // while slow owner A stays stalled at 64 KiB: fast owner B must NOT stall!
        let fastOwner = await fetcher.beginReader(upstream: .init(url: url), priority: .player,
                                                  persistent: false, acknowledgeDelivery: true)
        _ = try await fetcher.open(fastOwner, method: "GET", rangeHeader: "bytes=\(blockSize)-",
                                   range: Int64(blockSize)..<total)
        var outB = Data()
        while let chunk = try await fetcher.read(fastOwner) {
            outB.append(chunk)
            await fetcher.didHandOff(fastOwner, count: chunk.count)
        }
        await fetcher.endReader(fastOwner)

        #expect(Int64(outB.count) == total - Int64(blockSize))
        #expect(Self.matchesPattern(outB, from: Int64(blockSize)))
        #expect(starts.withLock { $0 } == ["bytes=0-"],
                "Fast owner must finish on the shared run without stalling behind the slow owner")

        // Slow owner A now resumes: its offset fell behind firstHeld, so it cleanly starts its own run
        // and delivers every remaining byte byte-exact.
        var outA = firstA
        while let chunk = try await fetcher.read(slowOwner) {
            outA.append(chunk)
            await fetcher.didHandOff(slowOwner, count: chunk.count)
        }
        await fetcher.endReader(slowOwner)
        #expect(Int64(outA.count) == total && Self.matchesPattern(outA, from: 0))
    }

    // MARK: 10. tests:S4 / tests:T1 — StreamTestDrive self-check (delay, rate, shared cap, zero corruption)

    @Test func streamTestDriveSelfCheckVerifiesDelayRateParallelShareAndZeroCorruption() async throws {
        // 1. First-byte delay (>= 0.27 s, <= 1.0 s under load) + server-side single-stream rate
        //    (within +-15 % of 4 MiB/s cap, matching probe tolerance) + zero corruption.
        let singleBytes = 2 * Self.mib
        let cap = 4.0 * Double(Self.mib)
        let singleClock = ManualDriveClock()
        let drive = StreamTestDrive(total: Int64(singleBytes), firstByteDelaySeconds: 0.30,
                                    capBytesPerSecond: cap, manualClock: singleClock)
        let base = try await drive.start()
        defer { drive.stop() }
        let url = base.appendingPathComponent("check.bin")

        let t0 = singleClock.now()
        let client = try await StreamClient.open(url, range: "bytes=0-\(singleBytes - 1)")
        defer { client.close() }
        try await drive.waitForRequest(start: 0)

        let (firstByteTime, received): (Double, Data) = try await {
            let readProgress = ClientReadProgress()
            async let clientRead = client.readAllMeasuringFirstByte(
                clock: { singleClock.now() }, since: t0,
                onFirstByte: { readProgress.markFirstByte() },
                onEnded: { readProgress.markEnded() }
            )
            var finishedCleanly = false
            defer {
                if !finishedCleanly {
                    client.close()
                    drive.stop()
                }
            }
            var awaitedFirstByte = false
            var singleSteps = 0
            while !drive.allClosed() && !readProgress.snapshot().ended && singleSteps < 10_000 {
                singleSteps += 1
                try await drive.step(by: 0.005)
                if !awaitedFirstByte, let snap = drive.snapshot().first, snap.sent > 0 {
                    awaitedFirstByte = true
                    try await waitForFirstByteOrReadEnd(progress: readProgress, drive: drive)
                }
            }
            guard drive.allClosed() else {
                let snap = drive.snapshot().first
                throw SelfCheckWaitError(
                    message: "Single-stream loop stopped before drive closed (steps=\(singleSteps), clientEnded=\(readProgress.snapshot().ended), sent=\(snap?.sent ?? 0)/\(singleBytes))"
                )
            }
            let result = try await clientRead
            finishedCleanly = true
            return result
        }()

        let singleSnap = try #require(drive.snapshot().first)
        #expect(received.count == singleBytes)
        let singleStart = try #require(singleSnap.headSentAt, "Single-stream drive never sent response headers")
        let singleEnd = try #require(singleSnap.lastChunkSentAt,
                                     "Single-stream drive closed without sending body bytes (sent=\(singleSnap.sent)/\(singleBytes), received=\(received.count))")
        let measuredRate = Double(singleSnap.sent) / max(0.001, singleEnd - singleStart)

        #expect(Self.matchesPattern(received, from: 0), "StreamTestDrive must deliver zero corrupted bytes")
        #expect(firstByteTime >= 0.27 && firstByteTime <= 1.0,
                "First-byte delay \(firstByteTime)s must match 0.30s within load-safe tolerance")
        #expect(measuredRate >= cap * 0.85 && measuredRate <= cap * 1.15,
                "Single-stream server rate \(measuredRate) B/s must be within 15% of cap \(cap) B/s")

        // 2. Two parallel streams share the same 4 MiB/s cap (server-side combined rate within +-15 % of cap).
        let sharedClock = ManualDriveClock()
        let sharedDrive = StreamTestDrive(total: Int64(2 * Self.mib), firstByteDelaySeconds: 0,
                                          capBytesPerSecond: cap, manualClock: sharedClock)
        let sharedBase = try await sharedDrive.start()
        defer { sharedDrive.stop() }
        let sharedURL = sharedBase.appendingPathComponent("shared.bin")

        let clientA = try await StreamClient.open(sharedURL, range: "bytes=0-\(Self.mib - 1)")
        defer { clientA.close() }
        let clientB = try await StreamClient.open(sharedURL, range: "bytes=\(Self.mib)-\(2 * Self.mib - 1)")
        defer { clientB.close() }
        try await sharedDrive.waitForRequest(start: 0)
        try await sharedDrive.waitForRequest(start: Int64(Self.mib))

        let (a, b): (Data, Data) = try await {
            let progressA = ClientReadProgress()
            let progressB = ClientReadProgress()
            async let aData: Data = clientA.readAll(onEnded: { progressA.markEnded() })
            async let bData: Data = clientB.readAll(onEnded: { progressB.markEnded() })
            var finishedCleanly = false
            defer {
                if !finishedCleanly {
                    clientA.close()
                    clientB.close()
                    sharedDrive.stop()
                }
            }
            var sharedSteps = 0
            while !sharedDrive.allClosed()
                && !(progressA.snapshot().ended && progressB.snapshot().ended)
                && sharedSteps < 10_000 {
                sharedSteps += 1
                try await sharedDrive.step(by: 0.005)
            }
            guard sharedDrive.allClosed() else {
                let snaps = sharedDrive.snapshot()
                let sent = snaps.reduce(Int64(0)) { $0 + $1.sent }
                throw SelfCheckWaitError(
                    message: "Shared-stream loop stopped before drive closed (steps=\(sharedSteps), endedA=\(progressA.snapshot().ended), endedB=\(progressB.snapshot().ended), sent=\(sent)/\(2 * Self.mib))"
                )
            }
            let pair = try await (aData, bData)
            finishedCleanly = true
            return pair
        }()
        let snaps = sharedDrive.snapshot()
        #expect(snaps.count == 2)
        #expect(a.count == Self.mib && Self.matchesPattern(a, from: 0))
        #expect(b.count == Self.mib && Self.matchesPattern(b, from: Int64(Self.mib)))
        let firstSent = try #require(snaps.compactMap(\.headSentAt).min(), "Shared-stream drive never sent response headers")
        let lastSent = try #require(snaps.compactMap(\.lastChunkSentAt).max(), "Shared-stream drive closed without sending body bytes")
        let totalServerSent = snaps.reduce(Int64(0)) { $0 + $1.sent }
        let combinedRate = Double(totalServerSent) / max(0.001, lastSent - firstSent)

        #expect(combinedRate >= cap * 0.85 && combinedRate <= cap * 1.15,
                "Two parallel streams server combined rate \(combinedRate) B/s must share the \(cap) B/s cap")
    }

    // MARK: 11. core:S1 — Player run never gives way to a background claim (open and mid-run)

    @Test func playerNeverYieldsToBackgroundBlockClaimOnOpenOrMidRun() async throws {
        let blockSize = Self.mib
        let total = Int64(4 * blockSize)
        let url = try #require(URL(string: "https://media.invalid/core-s1-priority.mkv"))

        // Case A: Persistent background reader is streaming block 1; player opens at block 1's start
        // through the loopback proxy -> must receive 206 and exact bytes (NOT 502) while BG is still in flight.
        do {
            let identity = RemoteCacheIdentity.drive(id: "core-s1-open", path: "/s1-open.mkv",
                                                     totalLength: total, validator: .etag("\"s1-open\""))
            let root = FileManager.default.temporaryDirectory
                .appendingPathComponent("FlayerCoreS1Open-\(UUID())", isDirectory: true)
            defer { try? FileManager.default.removeItem(at: root) }
            let store = RemoteByteStore(root: root, capacity: 8 * Int64(blockSize), blockSize: Int64(blockSize),
                                        minimumFreeSpace: 0, freeSpace: { _ in 1 << 30 })

            let bgStartedBlock1 = AsyncStream<Void>.makeStream()
            defer { bgStartedBlock1.continuation.finish() }
            let bgReleaseGate = OSAllocatedUnfairLock(initialState: (open: false, waiters: [CheckedContinuation<Void, Never>]()))
            func releaseBG() {
                let waiters = bgReleaseGate.withLock { s -> [CheckedContinuation<Void, Never>] in
                    s.open = true
                    defer { s.waiters.removeAll() }
                    return s.waiters
                }
                waiters.forEach { $0.resume() }
            }
            defer { releaseBG() }

            let reqCount = OSAllocatedUnfairLock(initialState: 0)
            let transport = RemoteCacheHTTPTransport { request in
                let idx = reqCount.withLock { $0 += 1; return $0 }
                let target = try #require(request.url)
                let rangeField = request.value(forHTTPHeaderField: "Range") ?? "bytes=0-"
                let parts = rangeField.dropFirst(6).split(separator: "-", omittingEmptySubsequences: false)
                let start = Int64(parts.first ?? "0") ?? 0
                let endInclusive = (parts.count > 1 && !parts[1].isEmpty) ? (Int64(parts[1]) ?? (total - 1)) : (total - 1)
                let span = Int(endInclusive - start + 1)
                let resp = try #require(HTTPURLResponse(url: target, statusCode: 206, httpVersion: nil, headerFields: [
                    "Content-Range": "bytes \(start)-\(endInclusive)/\(total)",
                    "Content-Length": "\(span)",
                    "Accept-Ranges": "bytes",
                    "ETag": "\"s1-open\"",
                    "Content-Type": "video/x-matroska",
                ]))
                let step = OSAllocatedUnfairLock(initialState: 0)
                return RemoteCacheHTTPExchange(
                    response: resp,
                    next: {
                        let c = step.withLock { $0 += 1; return $0 }
                        if idx == 1 {
                            // Background request: deliver first 64 KiB of block 1, then stall mid-block.
                            if c == 1 {
                                bgStartedBlock1.continuation.yield(())
                                return Self.pattern(from: start, count: 64 * 1024)
                            }
                            if c == 2 {
                                await withCheckedContinuation { cont in
                                    let ready = bgReleaseGate.withLock { s -> Bool in
                                        if s.open { return true }
                                        s.waiters.append(cont)
                                        return false
                                    }
                                    if ready { cont.resume() }
                                }
                                return Self.pattern(from: start + 64 * 1024, count: span - 64 * 1024)
                            }
                            return nil
                        }
                        return c == 1 ? Self.pattern(from: start, count: span) : nil
                    },
                    cancel: {}
                )
            }

            let proxy = RemoteCacheProxy(store: store, transport: transport, retryDelays: [])
            let bgLocal = try #require(await proxy.register(descriptor: RemoteCacheDescriptor(
                identity: identity, upstream: .init(url: url),
                options: .init(cacheOnly: false, priority: .background, persistent: true),
                contentType: "video/x-matroska"
            )))
            let playerLocal = try #require(await proxy.register(descriptor: RemoteCacheDescriptor(
                identity: identity, upstream: .init(url: url),
                options: .init(cacheOnly: false, priority: .player, persistent: true),
                contentType: "video/x-matroska"
            )))

            // Start persistent background stream of block 1 and wait until it holds block 1's claim.
            let bgTask = Task { () -> Data in
                let c = try await StreamClient.open(bgLocal, range: "bytes=\(blockSize)-\(2 * blockSize - 1)")
                defer { c.close() }
                return try await c.readAll()
            }
            var bgIter = bgStartedBlock1.stream.makeAsyncIterator()
            _ = await bgIter.next()

            // Player opens at block 1's exact start while BG is mid-block: must get 206 + exact bytes, NOT 502!
            let playerClient = try await StreamClient.open(playerLocal, range: "bytes=\(blockSize)-\(2 * blockSize - 1)")
            let playerBytes = try await playerClient.readAll()
            playerClient.close()
            #expect(playerBytes.count == blockSize)
            #expect(Self.matchesPattern(playerBytes, from: Int64(blockSize)),
                    "Player opening at BG-claimed block start must get 206 and exact bytes, not 502")

            // Release BG and verify both complete cleanly and stored block is intact.
            releaseBG()
            let bgBytes = try await bgTask.value
            #expect(bgBytes.count == blockSize && Self.matchesPattern(bgBytes, from: Int64(blockSize)))
            await proxy.unregister(playerLocal)
            await proxy.unregister(bgLocal)
            let stored = await store.read(Int64(blockSize)..<Int64(2 * blockSize), for: identity)
            #expect(stored.count == blockSize && Self.matchesPattern(stored, from: Int64(blockSize)))
        }

        // Case B: Persistent background reader has claimed block 2; player streaming from block 0 reaches
        // block 2 mid-run -> player continues on the SAME run (1 player upstream request, no run-creation loop).
        do {
            let identity = RemoteCacheIdentity.drive(id: "core-s1-mid", path: "/s1-mid.mkv",
                                                     totalLength: total, validator: .etag("\"s1-mid\""))
            let root = FileManager.default.temporaryDirectory
                .appendingPathComponent("FlayerCoreS1Mid-\(UUID())", isDirectory: true)
            defer { try? FileManager.default.removeItem(at: root) }
            let store = RemoteByteStore(root: root, capacity: 8 * Int64(blockSize), blockSize: Int64(blockSize),
                                        minimumFreeSpace: 0, freeSpace: { _ in 1 << 30 })

            let bgHoldingBlock2 = AsyncStream<Void>.makeStream()
            defer { bgHoldingBlock2.continuation.finish() }
            let bgReleaseGate = OSAllocatedUnfairLock(initialState: (open: false, waiters: [CheckedContinuation<Void, Never>]()))
            func releaseBG() {
                let waiters = bgReleaseGate.withLock { s -> [CheckedContinuation<Void, Never>] in
                    s.open = true
                    defer { s.waiters.removeAll() }
                    return s.waiters
                }
                waiters.forEach { $0.resume() }
            }
            defer { releaseBG() }

            let requestLog = OSAllocatedUnfairLock(initialState: [String]())
            let transport = RemoteCacheHTTPTransport { request in
                let rangeField = request.value(forHTTPHeaderField: "Range") ?? "bytes=0-"
                let reqIdx = requestLog.withLock { $0.append(rangeField); return $0.count }
                let target = try #require(request.url)
                let parts = rangeField.dropFirst(6).split(separator: "-", omittingEmptySubsequences: false)
                let start = Int64(parts.first ?? "0") ?? 0
                let endInclusive = (parts.count > 1 && !parts[1].isEmpty) ? (Int64(parts[1]) ?? (total - 1)) : (total - 1)
                let span = Int(endInclusive - start + 1)
                let resp = try #require(HTTPURLResponse(url: target, statusCode: 206, httpVersion: nil, headerFields: [
                    "Content-Range": "bytes \(start)-\(endInclusive)/\(total)",
                    "Content-Length": "\(span)",
                    "Accept-Ranges": "bytes",
                    "ETag": "\"s1-mid\"",
                    "Content-Type": "video/x-matroska",
                ]))
                let step = OSAllocatedUnfairLock(initialState: 0)
                return RemoteCacheHTTPExchange(
                    response: resp,
                    next: {
                        let c = step.withLock { $0 += 1; return $0 }
                        if reqIdx == 1 {
                            // BG request at block 2: deliver 64 KiB, then hold block 2 claimed.
                            if c == 1 {
                                bgHoldingBlock2.continuation.yield(())
                                return Self.pattern(from: start, count: 64 * 1024)
                            }
                            if c == 2 {
                                await withCheckedContinuation { cont in
                                    let ready = bgReleaseGate.withLock { s -> Bool in
                                        if s.open { return true }
                                        s.waiters.append(cont)
                                        return false
                                    }
                                    if ready { cont.resume() }
                                }
                                return Self.pattern(from: start + 64 * 1024, count: span - 64 * 1024)
                            }
                            return nil
                        }
                        // Player request: stream 1 MiB per call across all 4 blocks.
                        let blockOffset = Int64((c - 1) * blockSize)
                        let pos = start + blockOffset
                        guard pos <= endInclusive else { return nil }
                        let count = min(blockSize, Int(endInclusive - pos + 1))
                        return Self.pattern(from: pos, count: count)
                    },
                    cancel: {}
                )
            }

            let fetcher = RemoteRangeFetcher(identity: identity, store: store, transport: transport, retryDelays: [])
            let bgReader = await fetcher.beginReader(upstream: .init(url: url), priority: .background, persistent: true)
            _ = try await fetcher.open(bgReader, method: "GET",
                                       rangeHeader: "bytes=\(2 * blockSize)-\(3 * blockSize - 1)",
                                       range: Int64(2 * blockSize)..<Int64(3 * blockSize))
            let bgReadTask = Task { () -> Data in
                var out = Data()
                while let chunk = try await fetcher.read(bgReader) { out.append(chunk) }
                return out
            }
            var iter = bgHoldingBlock2.stream.makeAsyncIterator()
            _ = await iter.next()

            // Player streams blocks 0..3 straight across BG's claimed block 2 while BG is still stalled!
            let playerReader = await fetcher.beginReader(upstream: .init(url: url), priority: .player, persistent: true)
            _ = try await fetcher.open(playerReader, method: "GET", rangeHeader: "bytes=0-", range: 0..<total)
            var playerOut = Data()
            while let chunk = try await fetcher.read(playerReader) { playerOut.append(chunk) }
            await fetcher.endReader(playerReader)

            #expect(Int64(playerOut.count) == total && Self.matchesPattern(playerOut, from: 0))
            let logged = requestLog.withLock { $0 }
            #expect(logged.count == 2,
                    "Expected exactly 1 BG request + 1 player request with zero run-churn across block 2, got \(logged)")
            #expect(logged[1] == "bytes=0-")

            releaseBG()
            let bgOut = try await bgReadTask.value
            await fetcher.endReader(bgReader)
            #expect(bgOut.count == blockSize && Self.matchesPattern(bgOut, from: Int64(2 * blockSize)))
            let stored = await store.read(0..<total, for: identity)
            #expect(Int64(stored.count) == total && Self.matchesPattern(stored, from: 0))
        }
    }

    // MARK: 12. core:S2 — Slow write INSIDE RemoteByteStore never stalls delivery or far-offset open

    @Test func stalledWriteInsideStoreDoesNotBlockNextBlockDeliveryOrFarOffsetOpen() async throws {
        let blockSize = Self.mib
        let total = Int64(10 * blockSize)
        let url = try #require(URL(string: "https://media.invalid/core-s2-inside-store.mkv"))
        let identity = RemoteCacheIdentity.drive(id: "core-s2", path: "/core-s2.mkv",
                                                 totalLength: total, validator: .etag("\"core-s2\""))
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("FlayerCoreS2Store-\(UUID())", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let syncEntered = AsyncStream<Int64>.makeStream()
        defer { syncEntered.continuation.finish() }
        let syncGate = OSAllocatedUnfairLock(initialState: (open: false, waiters: [CheckedContinuation<Void, Never>]()))
        func releaseSync() {
            let waiters = syncGate.withLock { s -> [CheckedContinuation<Void, Never>] in
                s.open = true
                defer { s.waiters.removeAll() }
                return s.waiters
            }
            waiters.forEach { $0.resume() }
        }
        defer { releaseSync() }

        // Stall INSIDE RemoteByteStore.write (NOT RemoteRangeFetcher's onBeforeStoreWrite hook).
        let store = RemoteByteStore(
            root: root, capacity: 32 * Int64(blockSize), blockSize: Int64(blockSize),
            minimumFreeSpace: 0, freeSpace: { _ in 1 << 30 },
            onWriteSync: { offset in
                guard offset == 0 else { return }
                syncEntered.continuation.yield(offset)
                await withCheckedContinuation { cont in
                    let ready = syncGate.withLock { s -> Bool in
                        if s.open { return true }
                        s.waiters.append(cont)
                        return false
                    }
                    if ready { cont.resume() }
                }
            }
        )

        let transportRequests = OSAllocatedUnfairLock(initialState: [String]())
        let transport = RemoteCacheHTTPTransport { request in
            let rangeField = request.value(forHTTPHeaderField: "Range") ?? "bytes=0-"
            transportRequests.withLock { $0.append(rangeField) }
            let target = try #require(request.url)
            let parts = rangeField.dropFirst(6).split(separator: "-", omittingEmptySubsequences: false)
            let start = Int64(parts.first ?? "0") ?? 0
            let endInclusive = (parts.count > 1 && !parts[1].isEmpty) ? (Int64(parts[1]) ?? (total - 1)) : (total - 1)
            let resp = try #require(HTTPURLResponse(url: target, statusCode: 206, httpVersion: nil, headerFields: [
                "Content-Range": "bytes \(start)-\(endInclusive)/\(total)",
                "Content-Length": "\(endInclusive - start + 1)",
                "Accept-Ranges": "bytes",
                "ETag": "\"core-s2\"",
                "Content-Type": "video/x-matroska",
            ]))
            let cursor = OSAllocatedUnfairLock(initialState: start)
            return RemoteCacheHTTPExchange(
                response: resp,
                next: {
                    let pos = cursor.withLock { c -> Int64 in
                        let current = c
                        c += Int64(blockSize)
                        return current
                    }
                    guard pos <= endInclusive else { return nil }
                    let n = min(blockSize, Int(endInclusive - pos + 1))
                    return Self.pattern(from: pos, count: n)
                },
                cancel: {}
            )
        }

        let fetcher = RemoteRangeFetcher(identity: identity, store: store, transport: transport, retryDelays: [])
        let reader1 = await fetcher.beginReader(upstream: .init(url: url), priority: .player,
                                                persistent: true, acknowledgeDelivery: true)
        _ = try await fetcher.open(reader1, method: "GET", rangeHeader: "bytes=0-", range: 0..<total)

        // Read block 0 and confirm its write is actively stalled INSIDE RemoteByteStore.write.
        var delivered1 = Data()
        while delivered1.count < blockSize {
            let chunk = try #require(try await fetcher.read(reader1))
            delivered1.append(chunk)
            await fetcher.didHandOff(reader1, count: chunk.count)
        }
        var enteredIter = syncEntered.stream.makeAsyncIterator()
        #expect(await enteredIter.next() == 0)

        // Snapshot MUST NOT claim block 0 is present while its store write has not committed yet.
        #expect(store.hasBlockIfLoaded(at: 0, for: identity) == false)

        // While block 0 is STILL stalled inside RemoteByteStore.write:
        // 1. Delivery of the next 3 blocks (1..3, crossing 3x 1 MiB boundaries) must proceed without waiting.
        while delivered1.count < 4 * blockSize {
            let chunk = try #require(try await fetcher.read(reader1))
            delivered1.append(chunk)
            await fetcher.didHandOff(reader1, count: chunk.count)
        }
        #expect(Self.matchesPattern(delivered1, from: 0))

        // 2. A brand-new player open + read at a far offset (block 6 -> 8) must proceed while write is stalled.
        let farStart = Int64(6 * blockSize)
        let farEnd = Int64(8 * blockSize)
        let reader2 = await fetcher.beginReader(upstream: .init(url: url), priority: .player,
                                                persistent: true, acknowledgeDelivery: true)
        let farHead = try await fetcher.open(reader2, method: "GET",
                                             rangeHeader: "bytes=\(farStart)-\(farEnd - 1)",
                                             range: farStart..<farEnd)
        #expect(farHead.status == 206)
        var delivered2 = Data()
        while let chunk = try await fetcher.read(reader2) {
            delivered2.append(chunk)
            await fetcher.didHandOff(reader2, count: chunk.count)
        }
        #expect(delivered2.count == 2 * blockSize && Self.matchesPattern(delivered2, from: farStart))
        #expect(store.hasBlockIfLoaded(at: 0, for: identity) == false,
                "Block 0 must still be uncommitted while onWriteSync is held")

        // Release the stalled write, finish cleanup, and confirm all blocks commit cleanly.
        releaseSync()
        await fetcher.endReader(reader2)
        await fetcher.endReader(reader1)
        await fetcher.flushEnqueuedWrites()

        #expect(store.hasBlockIfLoaded(at: 0, for: identity) == true)
        let storedHead = await store.read(0..<Int64(4 * blockSize), for: identity)
        let storedFar = await store.read(farStart..<farEnd, for: identity)
        #expect(storedHead.count == 4 * blockSize && Self.matchesPattern(storedHead, from: 0))
        #expect(storedFar.count == 2 * blockSize && Self.matchesPattern(storedFar, from: farStart))
    }

    /// timers:S-3 (fetcher half of core:S2): once the store snapshot is loaded, delivery of several blocks and a far
    /// open ask the store's actor-isolated queries (`hasBlock`, `presentStretch`, `contentType`) zero times; the
    /// fetcher uses the `*IfLoaded` snapshot lookups. A plain `await store.*` in place of a `fast*` call is counted.
    @Test(.timeLimit(.minutes(1)))
    func deliveryAndFarOpenAfterLoadMakeNoActorIsolatedStoreQueries() async throws {
        let blockSize = Self.mib
        let total = Int64(10 * blockSize)
        let url = try #require(URL(string: "https://media.invalid/core-s2-no-actor-query.mkv"))
        let identity = RemoteCacheIdentity.drive(id: "core-s2q", path: "/core-s2q.mkv",
                                                 totalLength: total, validator: .etag("\"core-s2q\""))
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("FlayerCoreS2Query-\(UUID())", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let queries = OSAllocatedUnfairLock(initialState: [String]())
        let store = RemoteByteStore(root: root, capacity: 32 * Int64(blockSize), blockSize: Int64(blockSize),
                                    minimumFreeSpace: 0, freeSpace: { _ in 1 << 30 },
                                    onActorQuery: { name in queries.withLock { $0.append(name) } })
        let transport = RemoteCacheHTTPTransport { request in
            let rangeField = request.value(forHTTPHeaderField: "Range") ?? "bytes=0-"
            let target = try #require(request.url)
            let parts = rangeField.dropFirst(6).split(separator: "-", omittingEmptySubsequences: false)
            let start = Int64(parts.first ?? "0") ?? 0
            let endInclusive = (parts.count > 1 && !parts[1].isEmpty) ? (Int64(parts[1]) ?? (total - 1)) : (total - 1)
            let resp = try #require(HTTPURLResponse(url: target, statusCode: 206, httpVersion: nil, headerFields: [
                "Content-Range": "bytes \(start)-\(endInclusive)/\(total)",
                "Content-Length": "\(endInclusive - start + 1)",
                "Accept-Ranges": "bytes", "ETag": "\"core-s2q\"", "Content-Type": "video/x-matroska",
            ]))
            let cursor = OSAllocatedUnfairLock(initialState: start)
            return RemoteCacheHTTPExchange(response: resp, next: {
                let pos = cursor.withLock { c -> Int64 in let current = c; c += Int64(blockSize); return current }
                guard pos <= endInclusive else { return nil }
                return Self.pattern(from: pos, count: min(blockSize, Int(endInclusive - pos + 1)))
            }, cancel: {})
        }
        let fetcher = RemoteRangeFetcher(identity: identity, store: store, transport: transport, retryDelays: [])
        let reader1 = await fetcher.beginReader(upstream: .init(url: url), priority: .player,
                                                persistent: true, acknowledgeDelivery: true)
        // beginReader pinned the identity, which loaded the store snapshot: count from here.
        try #require(store.hasBlockIfLoaded(at: 0, for: identity) != nil, "the snapshot is loaded after the pin")
        let baseline = queries.withLock { $0.count }

        _ = try await fetcher.open(reader1, method: "GET", rangeHeader: "bytes=0-", range: 0..<total)
        var delivered = Data()
        while delivered.count < 4 * blockSize {
            let chunk = try #require(try await fetcher.read(reader1))
            delivered.append(chunk)
            await fetcher.didHandOff(reader1, count: chunk.count)
        }
        #expect(Self.matchesPattern(delivered, from: 0))
        let reader2 = await fetcher.beginReader(upstream: .init(url: url), priority: .player,
                                                persistent: true, acknowledgeDelivery: true)
        let farStart = Int64(6 * blockSize)
        let farEnd = Int64(8 * blockSize)
        _ = try await fetcher.open(reader2, method: "GET", rangeHeader: "bytes=\(farStart)-\(farEnd - 1)", range: farStart..<farEnd)
        var far = Data()
        while let chunk = try await fetcher.read(reader2) {
            far.append(chunk)
            await fetcher.didHandOff(reader2, count: chunk.count)
        }
        #expect(far.count == 2 * blockSize && Self.matchesPattern(far, from: farStart))
        await fetcher.endReader(reader2)
        await fetcher.endReader(reader1)
        await fetcher.flushEnqueuedWrites()

        let after = queries.withLock { Array($0.dropFirst(baseline)) }
        #expect(after.isEmpty, "Actor-isolated store queries after the snapshot loaded: \(after)")
        #expect(store.hasBlockIfLoaded(at: 0, for: identity) == true)
    }

    // MARK: 13. core:N3 — flushEnqueuedWrites & unregister snapshot tail across two registrations

    @Test func flushEnqueuedWritesAndUnregisterSnapshotTailAcrossTwoRegistrations() async throws {
        let blockSize = Self.mib
        let total = Int64(4 * blockSize)
        let url = try #require(URL(string: "https://media.invalid/core-n3-flush.mkv"))
        let identity = RemoteCacheIdentity.drive(id: "core-n3", path: "/core-n3.mkv",
                                                 totalLength: total, validator: .etag("\"core-n3\""))
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("FlayerCoreN3-\(UUID())", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = RemoteByteStore(root: root, capacity: 8 * Int64(blockSize), blockSize: Int64(blockSize),
                                    minimumFreeSpace: 0, freeSpace: { _ in 1 << 30 })

        let enteredBlock = AsyncStream<Int64>.makeStream()
        defer { enteredBlock.continuation.finish() }
        let gates = OSAllocatedUnfairLock(initialState: (
            open: Set<Int64>(),
            waiters: [Int64: [CheckedContinuation<Void, Never>]]()
        ))
        func releaseBlock(_ offset: Int64) {
            let waiters = gates.withLock { s -> [CheckedContinuation<Void, Never>] in
                s.open.insert(offset)
                return s.waiters.removeValue(forKey: offset) ?? []
            }
            waiters.forEach { $0.resume() }
        }
        defer {
            for b in 0..<4 { releaseBlock(Int64(b * blockSize)) }
        }

        let transport = RemoteCacheHTTPTransport { request in
            let rangeField = request.value(forHTTPHeaderField: "Range") ?? "bytes=0-"
            let target = try #require(request.url)
            let parts = rangeField.dropFirst(6).split(separator: "-", omittingEmptySubsequences: false)
            let start = Int64(parts.first ?? "0") ?? 0
            let endInclusive = (parts.count > 1 && !parts[1].isEmpty) ? (Int64(parts[1]) ?? (total - 1)) : (total - 1)
            let resp = try #require(HTTPURLResponse(url: target, statusCode: 206, httpVersion: nil, headerFields: [
                "Content-Range": "bytes \(start)-\(endInclusive)/\(total)",
                "Content-Length": "\(endInclusive - start + 1)",
                "Accept-Ranges": "bytes",
                "ETag": "\"core-n3\"",
                "Content-Type": "video/x-matroska",
            ]))
            let sent = OSAllocatedUnfairLock(initialState: false)
            return RemoteCacheHTTPExchange(
                response: resp,
                next: {
                    sent.withLock { if $0 { return nil }; $0 = true; return Self.pattern(from: start, count: Int(endInclusive - start + 1)) }
                },
                cancel: {}
            )
        }

        let fetcher = RemoteRangeFetcher(
            identity: identity, store: store, transport: transport,
            onBeforeStoreWrite: { offset in
                enteredBlock.continuation.yield(offset)
                await withCheckedContinuation { cont in
                    let ready = gates.withLock { s -> Bool in
                        if s.open.contains(offset) { return true }
                        s.waiters[offset, default: []].append(cont)
                        return false
                    }
                    if ready { cont.resume() }
                }
            },
            retryDelays: []
        )

        let reg1 = UUID()
        let reg2 = UUID()

        // Registration 1 reads block 0 -> block 0 enters write queue and stalls at gate 0.
        let r1 = await fetcher.beginReader(upstream: .init(url: url), priority: .player,
                                           persistent: true, registrationID: reg1)
        _ = try await fetcher.open(r1, method: "GET", rangeHeader: "bytes=0-\(blockSize - 1)", range: 0..<Int64(blockSize))
        var out1 = Data()
        while let chunk = try await fetcher.read(r1) { out1.append(chunk) }
        #expect(out1.count == blockSize)
        var enteredIter = enteredBlock.stream.makeAsyncIterator()
        #expect(await enteredIter.next() == 0)

        // Start unregistering reg1 (endReader + unregister) while ONLY block 0 is queued -> snapshots tail = block 0.
        let reg1FinishTask = Task {
            await fetcher.endReader(r1)
            await fetcher.unregister(reg1)
        }
        // Let reg1FinishTask enter endReader/flushEnqueuedWrites before reg2 enqueues block 1.
        for _ in 0..<8 { await Task.yield() }

        // Registration 2 reads block 2 (far from block 0) -> enqueues block 2 AFTER reg1's snapshot!
        let r2 = await fetcher.beginReader(upstream: .init(url: url), priority: .player,
                                           persistent: true, registrationID: reg2)
        let b2Start = Int64(2 * blockSize)
        _ = try await fetcher.open(r2, method: "GET", rangeHeader: "bytes=\(b2Start)-\(b2Start + Int64(blockSize) - 1)",
                                   range: b2Start..<(b2Start + Int64(blockSize)))
        var out2 = Data()
        while let chunk = try await fetcher.read(r2) { out2.append(chunk) }
        #expect(out2.count == blockSize)
        try await Self.waitUntil { await fetcher.pendingWriteBytesCount() >= Int64(2 * blockSize) }

        // Release ONLY block 0; keep block 2 stalled!
        // Because flushEnqueuedWrites snapshots writeTail at entry, reg1FinishTask MUST complete promptly
        // without waiting for reg2's stalled block 2 write.
        releaseBlock(0)
        // timers:S-1: the deadline does not await the finishing task afterwards; on expiry every held write is
        // released so the task and the store's I/O are not left blocked.
        let reg1Completed = try await BoundedWait.run(seconds: 5) {
            await reg1FinishTask.value
            return true
        } ?? false
        if !reg1Completed {
            for b in 0..<4 { releaseBlock(Int64(b * blockSize)) }
            reg1FinishTask.cancel()
        }
        #expect(reg1Completed, "unregister(reg1) must snapshot writeTail and not wait on reg2's later writes")

        // Release block 2 and clean up reg2.
        releaseBlock(b2Start)
        await fetcher.endReader(r2)
        await fetcher.unregister(reg2)
        #expect(await store.coveredRanges(for: identity) == [0..<Int64(blockSize), b2Start..<(b2Start + Int64(blockSize))])
    }

    private static func seconds(_ duration: Duration) -> Double {
        Double(duration.components.seconds) + Double(duration.components.attoseconds) / 1e18
    }

    private static func waitUntil(_ condition: @Sendable () async -> Bool) async throws {
        for _ in 0..<3_000 {
            if await condition() { return }
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
        if await condition() { return }
        throw URLError(.timedOut)
    }

    /// Deterministic virtual clock for tests:T2 (no wall-clock sleep races).
    private final class LocalVirtualClock: @unchecked Sendable {
        private struct Entry {
            let id: UUID
            let deadline: TimeInterval
            let continuation: CheckedContinuation<Void, Error>
        }
        private let lock = NSLock()
        private var current: TimeInterval = 0
        private var entries: [Entry] = []

        var now: TimeInterval { lock.withLock { current } }
        var pendingCount: Int { lock.withLock { entries.count } }

        func sleep(for duration: Duration) async throws {
            let seconds = Double(duration.components.seconds) + Double(duration.components.attoseconds) / 1e18
            guard seconds > 0 else {
                try Task.checkCancellation()
                return
            }
            let id = UUID()
            try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                    let alreadyCancelled: Bool = lock.withLock {
                        if Task.isCancelled { return true }
                        entries.append(Entry(id: id, deadline: current + seconds, continuation: continuation))
                        return false
                    }
                    if alreadyCancelled { continuation.resume(throwing: CancellationError()) }
                }
            } onCancel: {
                let removed: CheckedContinuation<Void, Error>? = self.lock.withLock {
                    guard let idx = self.entries.firstIndex(where: { $0.id == id }) else { return nil }
                    return self.entries.remove(at: idx).continuation
                }
                removed?.resume(throwing: CancellationError())
            }
        }

        func advance(by delta: TimeInterval) async {
            let ready: [CheckedContinuation<Void, Error>] = lock.withLock {
                current += delta
                let fired = entries.filter { $0.deadline <= current }.sorted { $0.deadline < $1.deadline }
                entries.removeAll { $0.deadline <= current }
                return fired.map(\.continuation)
            }
            for cont in ready { cont.resume() }
            for _ in 0..<8 { await Task.yield() }
        }
    }

    // MARK: - Loopback test server & client helpers

    private struct SelfCheckWaitError: Error, CustomStringConvertible {
        let message: String
        var description: String { message }
    }

    private final class ManualDriveClock: Sendable {
        private let value = OSAllocatedUnfairLock<Double>(initialState: 0)
        func now() -> Double { value.withLock { $0 } }
        func advance(by delta: Double) { value.withLock { $0 += delta } }
    }

    private final class ClientReadProgress: Sendable {
        struct State {
            var sawFirstByte = false
            var ended = false
        }
        private let state = OSAllocatedUnfairLock<State>(initialState: State())
        func markFirstByte() { state.withLock { $0.sawFirstByte = true } }
        func markEnded() { state.withLock { $0.ended = true } }
        func snapshot() -> State { state.withLock { $0 } }
    }

    private func waitForFirstByteOrReadEnd(
        progress: ClientReadProgress,
        drive: StreamTestDrive,
        timeout: Duration = .seconds(30)
    ) async throws {
        let clock = ContinuousClock()
        let deadline = clock.now + timeout
        while true {
            try Task.checkCancellation()
            let readState = progress.snapshot()
            let driveState = drive.pendingSendSummary()
            if readState.sawFirstByte || readState.ended || driveState.stopped { return }
            let now = clock.now
            if now >= deadline {
                throw SelfCheckWaitError(
                    message: "Timed out after \(timeout) waiting for client first byte or read end (sawFirstByte=\(readState.sawFirstByte), ended=\(readState.ended), pendingSends=\(driveState.pendingSends), openEntries=\(driveState.openEntries))"
                )
            }
            try await Task.sleep(for: min(.milliseconds(1), deadline - now))
        }
    }

    private final class StreamTestDrive: @unchecked Sendable {
        struct EntrySnapshot: Sendable {
            let id: Int
            let path: String
            let rangeHeader: String?
            let start: Int64
            let end: Int64
            let sent: Int64
            let headSentAt: Double?
            let lastChunkSentAt: Double?
            let closedAt: Double?
        }

        private final class Entry {
            let id: Int
            let path: String
            let rangeHeader: String?
            let start: Int64
            let end: Int64
            let readyAt: Double
            let connection: NWConnection
            var headSent = false
            var headSentAt: Double?
            var lastChunkSentAt: Double?
            var nextOffset: Int64
            var credit = 0.0
            var outstanding = 0
            var pendingSends = 0
            var sent: Int64 = 0
            var closedAt: Double?

            init(id: Int, path: String, rangeHeader: String?, start: Int64, end: Int64,
                 readyAt: Double, connection: NWConnection) {
                self.id = id
                self.path = path
                self.rangeHeader = rangeHeader
                self.start = start
                self.end = end
                self.readyAt = readyAt
                self.connection = connection
                self.nextOffset = start
            }

            func snapshot() -> EntrySnapshot {
                EntrySnapshot(id: id, path: path, rangeHeader: rangeHeader, start: start, end: end,
                              sent: sent, headSentAt: headSentAt, lastChunkSentAt: lastChunkSentAt, closedAt: closedAt)
            }
        }

        private let total: Int64
        private let firstByteDelaySeconds: Double
        private let capBytesPerSecond: Double
        private let maxResponseSpan: Int64?
        private let manualClock: ManualDriveClock?
        private let queue = DispatchQueue(label: "Flayer.Tests.StreamTestDrive")
        private var listener: NWListener?
        private var timer: DispatchSourceTimer?
        private var entries: [Entry] = []
        private var closeWaiters: [Int: [CheckedContinuation<Void, Never>]] = [:]
        private var lastTick = ProcessInfo.processInfo.systemUptime
        private var stopped = false

        init(total: Int64, firstByteDelaySeconds: Double, capBytesPerSecond: Double,
             maxResponseSpan: Int64? = nil, manualClock: ManualDriveClock? = nil) {
            self.total = total
            self.firstByteDelaySeconds = firstByteDelaySeconds
            self.capBytesPerSecond = capBytesPerSecond
            self.maxResponseSpan = maxResponseSpan
            self.manualClock = manualClock
        }

        private func currentTime() -> Double {
            manualClock?.now() ?? ProcessInfo.processInfo.systemUptime
        }

        deinit { stop() }

        func start() async throws -> URL {
            let (created, port) = try await RemoteCacheWiringTests.startNonEphemeralListener(on: queue) { [weak self] connection in
                guard let self else { connection.cancel(); return }
                connection.start(queue: self.queue)
                self.queue.async { self.receiveHead(connection, pending: Data()) }
            }
            queue.sync {
                listener = created
                lastTick = currentTime()
                if manualClock == nil {
                    let timer = DispatchSource.makeTimerSource(queue: queue)
                    timer.schedule(deadline: .now(), repeating: .milliseconds(5), leeway: .milliseconds(1))
                    timer.setEventHandler { [weak self] in self?.tick() }
                    self.timer = timer
                    timer.resume()
                }
            }
            return try #require(URL(string: "http://127.0.0.1:\(port)"))
        }

        func stop() {
            queue.sync {
                stopped = true
                timer?.cancel()
                timer = nil
                listener?.cancel()
                listener = nil
                let now = currentTime()
                for entry in entries where entry.closedAt == nil {
                    entry.closedAt = now
                    entry.connection.cancel()
                }
                for waiters in closeWaiters.values {
                    for waiter in waiters { waiter.resume() }
                }
                closeWaiters.removeAll()
            }
        }

        func snapshot() -> [EntrySnapshot] {
            queue.sync { entries.map { $0.snapshot() } }
        }

        func allClosed() -> Bool {
            queue.sync { !entries.isEmpty && entries.allSatisfy { $0.closedAt != nil } }
        }

        func pendingSendSummary() -> (stopped: Bool, pendingSends: Int, openEntries: Int) {
            queue.sync {
                let pending = entries.reduce(0) { $0 + $1.pendingSends }
                let open = entries.filter { $0.closedAt == nil }.count
                return (stopped, pending, open)
            }
        }

        func step(by delta: Double, timeout: Duration = .seconds(30)) async throws {
            try Task.checkCancellation()
            guard let manualClock else { return }
            queue.sync {
                manualClock.advance(by: delta)
                self.tick()
            }
            let clock = ContinuousClock()
            let deadline = clock.now + timeout
            while true {
                try Task.checkCancellation()
                let state = pendingSendSummary()
                if state.stopped || state.pendingSends == 0 { return }
                let now = clock.now
                if now >= deadline {
                    throw SelfCheckWaitError(
                        message: "StreamTestDrive.step(by: \(delta)) timed out after \(timeout) waiting for sends to complete (pendingSends=\(state.pendingSends), openEntries=\(state.openEntries), stopped=\(state.stopped))"
                    )
                }
                try await Task.sleep(for: min(.milliseconds(1), deadline - now))
            }
        }

        func waitForRequest(start: Int64, timeout: Duration = .seconds(30)) async throws {
            let clock = ContinuousClock()
            let deadline = clock.now + timeout
            while true {
                try Task.checkCancellation()
                let ready = queue.sync { stopped || entries.contains(where: { $0.start == start }) }
                if ready { return }
                let now = clock.now
                if now >= deadline {
                    throw SelfCheckWaitError(
                        message: "StreamTestDrive.waitForRequest(start: \(start)) timed out after \(timeout)"
                    )
                }
                try await Task.sleep(for: min(.milliseconds(1), deadline - now))
            }
        }

        func waitUntilClosed(requestID: Int) async throws {
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                queue.async {
                    if self.stopped || self.entries.first(where: { $0.id == requestID })?.closedAt != nil {
                        continuation.resume()
                    } else {
                        self.closeWaiters[requestID, default: []].append(continuation)
                    }
                }
            }
            try Task.checkCancellation()
        }

        private func receiveHead(_ connection: NWConnection, pending: Data) {
            connection.receive(minimumIncompleteLength: 1, maximumLength: 8192) { [weak self] chunk, _, complete, error in
                guard let self, !self.stopped else { connection.cancel(); return }
                guard error == nil, let chunk else { connection.cancel(); return }
                let bytes = pending + chunk
                guard let boundary = bytes.range(of: Data("\r\n\r\n".utf8)) else {
                    if complete || bytes.count > 16 * 1024 { connection.cancel() }
                    else { self.receiveHead(connection, pending: bytes) }
                    return
                }
                let head = String(decoding: bytes[..<boundary.lowerBound], as: UTF8.self).components(separatedBy: "\r\n")
                let words = head[0].split(separator: " ")
                guard words.count >= 2 else { connection.cancel(); return }
                let path = String(words[1])
                var range: String?
                for line in head.dropFirst() {
                    guard let colon = line.firstIndex(of: ":") else { continue }
                    if line[..<colon].lowercased() == "range" {
                        range = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
                    }
                }
                var start: Int64 = 0
                var end = self.total
                if let range, range.lowercased().hasPrefix("bytes=") {
                    let parts = range.dropFirst(6).split(separator: "-", omittingEmptySubsequences: false)
                    if parts.count == 2, let first = Int64(parts[0]) {
                        start = min(max(0, first), self.total)
                        if let last = Int64(parts[1]) {
                            end = min(last + 1, self.total)
                        }
                    }
                }
                if let maxSpan = self.maxResponseSpan {
                    end = min(end, start + maxSpan)
                }
                let now = self.currentTime()
                let entry = Entry(id: self.entries.count + 1, path: path, rangeHeader: range,
                                  start: start, end: end, readyAt: now + self.firstByteDelaySeconds,
                                  connection: connection)
                self.entries.append(entry)
                connection.stateUpdateHandler = { [weak self] state in
                    if case .failed = state { self?.queue.async { self?.markClosed(entry) } }
                    else if case .cancelled = state { self?.queue.async { self?.markClosed(entry) } }
                }
                connection.receive(minimumIncompleteLength: 1, maximumLength: 1) { [weak self] _, _, done, err in
                    if done || err != nil { self?.queue.async { self?.markClosed(entry) } }
                }
            }
        }

        private func markClosed(_ entry: Entry) {
            guard entry.closedAt == nil else { return }
            entry.closedAt = currentTime()
            entry.connection.cancel()
            let waiters = closeWaiters.removeValue(forKey: entry.id) ?? []
            for waiter in waiters { waiter.resume() }
        }

        private func tick() {
            guard !stopped else { return }
            let now = currentTime()
            let dt = now - lastTick
            lastTick = now
            let live = entries.filter { $0.closedAt == nil && $0.readyAt <= now }
            for entry in live where !entry.headSent {
                entry.headSent = true
                entry.headSentAt = now
                let length = max(0, entry.end - entry.start)
                var head = "HTTP/1.1 \(entry.rangeHeader == nil ? "200 OK" : "206 Partial Content")\r\nConnection: close\r\n"
                head += "Content-Type: video/x-matroska\r\nAccept-Ranges: bytes\r\nETag: \"stream-v1\"\r\n"
                head += "Content-Length: \(length)\r\n"
                if entry.rangeHeader != nil {
                    head += "Content-Range: bytes \(entry.start)-\(entry.end - 1)/\(total)\r\n"
                }
                entry.pendingSends += 1
                entry.connection.send(content: Data((head + "\r\n").utf8), completion: .contentProcessed { [weak self] _ in
                    self?.queue.async {
                        entry.pendingSends -= 1
                    }
                })
                if length == 0 {
                    entry.pendingSends += 1
                    entry.connection.send(content: nil, contentContext: .finalMessage, isComplete: true,
                                          completion: .contentProcessed { [weak self] _ in
                        self?.queue.async {
                            entry.pendingSends -= 1
                            self?.markClosed(entry)
                        }
                    })
                }
            }
            let flowing = live.filter { $0.headSent && $0.nextOffset < $0.end && $0.outstanding < 256 * 1024 }
            guard !flowing.isEmpty, dt > 0 else { return }
            let share = capBytesPerSecond * dt / Double(flowing.count)
            for entry in flowing {
                entry.credit = min(entry.credit + share, 256 * 1024)
                let remaining = Int(entry.end - entry.nextOffset)
                let n = min(Int(entry.credit), remaining)
                guard n >= 4096 || n == remaining else { continue }
                entry.credit -= Double(n)
                let data = RemoteCacheStreamRunTests.pattern(from: entry.nextOffset, count: n)
                entry.nextOffset += Int64(n)
                entry.outstanding += n
                entry.pendingSends += 1
                entry.connection.send(content: data, completion: .contentProcessed { [weak self] error in
                    self?.queue.async {
                        guard let self else { return }
                        entry.outstanding -= n
                        entry.pendingSends -= 1
                        if error == nil {
                            entry.sent += Int64(n)
                            entry.lastChunkSentAt = self.currentTime()
                        } else {
                            self.markClosed(entry)
                        }
                    }
                })
                if entry.nextOffset == entry.end {
                    entry.pendingSends += 1
                    entry.connection.send(content: nil, contentContext: .finalMessage, isComplete: true,
                                          completion: .contentProcessed { [weak self] _ in
                        self?.queue.async {
                            entry.pendingSends -= 1
                            self?.markClosed(entry)
                        }
                    })
                }
            }
        }
    }

    private final class StreamClient: @unchecked Sendable {
        private static let queue = DispatchQueue(label: "Flayer.Tests.StreamClient")
        private let connection: NWConnection
        private var headerParsed = false
        private var pending = Data()

        private init(connection: NWConnection) {
            self.connection = connection
        }

        static func open(_ url: URL, range: String?) async throws -> StreamClient {
            let port = try #require(url.port.flatMap { UInt16(exactly: $0) }.flatMap { NWEndpoint.Port(rawValue: $0) })
            let connection = try await RemoteCacheWiringTests.connectLoopbackClient(port: port, on: queue)
            var head = "GET \(url.path) HTTP/1.1\r\nHost: 127.0.0.1:\(port.rawValue)\r\nConnection: close\r\n"
            if let range { head += "Range: \(range)\r\n" }
            try await RemoteCacheWiringTests.sendBytes(Data((head + "\r\n").utf8), on: connection)
            return StreamClient(connection: connection)
        }

        func readAll(onEnded: (@Sendable () -> Void)? = nil) async throws -> Data {
            try await readAllMeasuringFirstByte(clock: { 0 }, since: 0, onEnded: onEnded).data
        }

        func readAllMeasuringFirstByte(since start: ContinuousClock.Instant) async throws -> (firstByte: Double, data: Data) {
            try await readAllMeasuringFirstByte(
                clock: { RemoteCacheStreamRunTests.seconds(ContinuousClock.now - start) },
                since: 0
            )
        }

        func readAllMeasuringFirstByte(
            clock: @escaping @Sendable () -> Double,
            since start: Double,
            onFirstByte: (@Sendable () -> Void)? = nil,
            onEnded: (@Sendable () -> Void)? = nil
        ) async throws -> (firstByte: Double, data: Data) {
            defer { onEnded?() }
            var body = Data()
            var firstByte: Double?
            while true {
                let (chunk, done) = try await RemoteCacheWiringTests.receiveChunk(on: connection)
                if let chunk {
                    if !headerParsed {
                        pending.append(chunk)
                        if let boundary = pending.range(of: Data("\r\n\r\n".utf8)) {
                            headerParsed = true
                            let initial = pending.subdata(in: boundary.upperBound..<pending.endIndex)
                            if !initial.isEmpty && firstByte == nil {
                                firstByte = clock() - start
                                onFirstByte?()
                            }
                            body.append(initial)
                            pending = Data()
                        }
                    } else {
                        if !chunk.isEmpty && firstByte == nil {
                            firstByte = clock() - start
                            onFirstByte?()
                        }
                        body.append(chunk)
                    }
                }
                if done { break }
            }
            return (firstByte ?? (clock() - start), body)
        }

        func close() { connection.cancel() }
    }
}
