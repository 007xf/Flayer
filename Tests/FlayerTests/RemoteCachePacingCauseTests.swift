import Foundation
import os
import Testing
@testable import Flayer

@Suite("Disk read-ahead pacing causes", .serialized, .timeLimit(.minutes(1)))
struct RemoteCachePacingCauseTests {
    private static let mib: Int64 = 1 << 20

    @Test func memoryDrainReachesDiskHorizonWithoutTimerExpiry() async throws {
        try await withReader { fetcher, _, store, drive in
            try await Self.parkAtFive(fetcher, drive)
            drive.releaseWrite(3)
            await drive.writeEntered[4].wait()
            #expect(await fetcher.pendingWriteBytesCount() == Self.mib)
            #expect(drive.paused, "memory equal to low water must not restart the body")
            drive.releaseWrite(4)
            await fetcher.flushEnqueuedWrites()
            #expect(await store.coveredRanges(for: drive.identity) == [0..<(5 * Self.mib)])
            #expect(await fetcher.pendingWriteBytesCount() == 0)
            // finishWrite updates the real exchange synchronously before flush returns.
            // Body block 5 is gated: observing the decision cannot race a later re-park.
            let resumed = !drive.paused
            try #require(resumed, "5 MiB persisted, 0 pending: memory-only stop must resume before the 6 MiB horizon")
            await drive.demand[5].wait()
            drive.body[5].open()
            await drive.horizon.wait()
            await fetcher.flushEnqueuedWrites()
            let status = try #require(await fetcher.readAheadStatus())
            #expect(status.leadBytes == 6 * Self.mib)
            #expect(status.horizonReached)
            #expect(!status.reachedEOF)
            #expect(drive.horizonLeads == [6 * Self.mib])
            #expect(drive.requests == 1)
        }
    }

    @Test func aRunDeliberatelyParkedAtItsHorizonHasNoNetworkWait() async throws {
        try await withReader { fetcher, _, _, drive in
            drive.releaseWrite(3)
            drive.releaseWrite(4)
            await Self.deliverPacedBlocks(1...5, fetcher, drive)
            await drive.horizon.wait()
            await fetcher.flushEnqueuedWrites()
            #expect(drive.paused && drive.horizonLeads == [6 * Self.mib])
            #expect(await fetcher.readMeasurement().waitingSince == nil)
            #expect(drive.requests == 1)
        }
    }

    @Test func horizonKeepsItsHysteresisAfterDiskWritesDrain() async throws {
        try await withReader { fetcher, reader, _, drive in
            drive.releaseWrite(3)
            drive.releaseWrite(4)
            await Self.deliverPacedBlocks(1...5, fetcher, drive)
            await drive.horizon.wait()
            await fetcher.flushEnqueuedWrites()
            #expect(drive.horizonLeads == [6 * Self.mib])
            try await Self.expectHysteresis(fetcher, reader: reader, drive: drive, high: 6 * Self.mib)
        }
    }

    @Test func shrinkingHorizonConvertsAnAlreadyParkedMemoryStop() async throws {
        try await withReader { fetcher, reader, _, drive in
            try await Self.parkAtFive(fetcher, drive)
            await fetcher.setReadAhead(Self.readAhead(5 * Self.mib))
            drive.releaseWrite(3)
            drive.releaseWrite(4)
            await fetcher.flushEnqueuedWrites()
            #expect(drive.horizonLeads.isEmpty, "an already parked stop must not publish a second horizon after the shrink")
            #expect(drive.resumeTransitions == 0, "the shrunken horizon must not briefly resume while the lead is at high water")
            let status = try #require(await fetcher.readAheadStatus())
            #expect(status.horizonBytes == 5 * Self.mib)
            #expect(status.horizonReached)
            try await Self.expectHysteresis(fetcher, reader: reader, drive: drive, high: 5 * Self.mib)
        }
    }

    @Test func shrinkingHorizonStaysParkedWhenHandoffPrecedesWriteDrain() async throws {
        try await withReader { fetcher, reader, _, drive in
            try await Self.parkAtFive(fetcher, drive)
            await fetcher.setReadAhead(Self.readAhead(5 * Self.mib))
            let first = try #require(try await fetcher.read(reader))
            try #require(Int64(first.count) == Self.mib)
            let half = first.count / 2
            await fetcher.didHandOff(reader, count: half)
            #expect(await fetcher.sequentialLeadBytes() == 5 * Self.mib - Int64(half))
            #expect(await fetcher.pendingWriteBytesCount() == 2 * Self.mib)
            #expect(drive.paused)

            drive.releaseWrite(3)
            drive.releaseWrite(4)
            await fetcher.flushEnqueuedWrites()
            #expect(await fetcher.pendingWriteBytesCount() == 0)
            #expect(await fetcher.sequentialLeadBytes() == 5 * Self.mib - Int64(half))
            #expect(drive.horizonLeads.isEmpty)
            #expect(drive.resumeTransitions == 0, "the earlier horizon conversion must survive a handoff just below high water")
            #expect(drive.paused, "write drain at 4.5 MiB must not clear a 5 MiB horizon stop")

            await fetcher.didHandOff(reader, count: first.count - half)
            #expect(drive.paused, "at exactly the low watermark")
            let second = try #require(try await fetcher.read(reader))
            try #require(!second.isEmpty)
            await fetcher.didHandOff(reader, count: 1)
            #expect(!drive.paused, "one byte below the low watermark")
            #expect(drive.resumeTransitions == 1)
            #expect(drive.requests == 1)
        }
    }

    private static func expectHysteresis(_ fetcher: RemoteRangeFetcher, reader: UUID, drive: Drive, high: Int64) async throws {
        let first = try #require(try await fetcher.read(reader))
        try #require(Int64(first.count) == mib)
        let half = first.count / 2
        await fetcher.didHandOff(reader, count: half)
        #expect(await fetcher.sequentialLeadBytes() == high - Int64(half))
        #expect(drive.paused, "inside the hysteresis band")
        await fetcher.didHandOff(reader, count: first.count - half)
        #expect(drive.paused, "at exactly the low watermark")
        let second = try #require(try await fetcher.read(reader))
        try #require(!second.isEmpty)
        await fetcher.didHandOff(reader, count: 1)
        #expect(!drive.paused, "one byte below the low watermark")
        #expect(drive.requests == 1)
    }

    private static func parkAtFive(_ fetcher: RemoteRangeFetcher, _ drive: Drive) async throws {
        await deliverPacedBlocks(1...3, fetcher, drive)
        await drive.demand[4].wait()
        await drive.writeEntered[3].wait()
        drive.body[4].open()
        await drive.firstPause.wait()
        let status = try #require(await fetcher.readAheadStatus())
        try #require(status.leadBytes == 5 * mib)
        #expect(!status.horizonReached)
        #expect(await fetcher.heldBufferBytes() == 2 * mib)
        #expect(await fetcher.pendingWriteBytesCount() == 2 * mib)
        #expect(await fetcher.hasPendingSuspensionTimer())
        #expect(drive.horizonLeads.isEmpty)
    }

    private static func deliverPacedBlocks(_ indices: ClosedRange<Int>, _ fetcher: RemoteRangeFetcher, _ drive: Drive) async {
        for index in indices {
            await drive.demand[index].wait()
            await fetcher.flushEnqueuedWrites()
            drive.body[index].open()
        }
    }

    private static func readAhead(_ bytes: Int64) -> RemotePlaybackReadAhead? {
        RemotePlaybackReadAhead(bitrateBitsPerSecond: Double(bytes * 8), targetSeconds: 1)
    }

    /// One-shot async latch. Finishing it before the waiter arrives is safe.
    private struct Gate: Sendable {
        private let pair = AsyncStream<Void>.makeStream()
        func open() { pair.continuation.finish() }
        func wait() async { for await _ in pair.stream {} }
    }

    private final class Drive: Sendable {
        struct State {
            var requests = 0
            var nextBlock = 0
            var paused = false
            var resumeTransitions = 0
            var horizonLeads: [Int64] = []
        }
        let total = 12 * mib
        let identity = RemoteCacheIdentity.drive(id: "pacing-causes", path: "/fixture.mkv",
                                                 totalLength: 12 * mib, validator: .etag("\"pacing\""))
        let body = (0..<12).map { _ in Gate() }
        let demand = (0..<12).map { _ in Gate() }
        let writeEntered = (0..<5).map { _ in Gate() }
        let firstPause = Gate()
        let horizon = Gate()
        private let writes = (0..<5).map { _ in Gate() }
        private let state = OSAllocatedUnfairLock(initialState: State())
        var paused: Bool { state.withLock { $0.paused } }
        var resumeTransitions: Int { state.withLock { $0.resumeTransitions } }
        var requests: Int { state.withLock { $0.requests } }
        var horizonLeads: [Int64] { state.withLock { $0.horizonLeads } }

        func onPacing(_ position: Int64, _ anchor: Int64) {
            state.withLock { $0.horizonLeads.append(position - anchor) }
            horizon.open()
        }
        func beforeWrite(_ offset: Int64) async {
            let index = Int(offset / RemoteCachePacingCauseTests.mib)
            guard index == 3 || index == 4 else { return }
            writeEntered[index].open()
            await writes[index].wait()
        }
        func releaseWrite(_ index: Int) { writes[index].open() }
        func unblock() { for gate in body + writes { gate.open() } }

        func exchange(_ request: URLRequest) throws -> RemoteCacheHTTPExchange {
            state.withLock { $0.requests += 1 }
            let url = try #require(request.url)
            let response = try #require(HTTPURLResponse(url: url, statusCode: 206, httpVersion: nil, headerFields: [
                "Content-Range": "bytes 0-\(total - 1)/\(total)", "Content-Length": "\(total)",
                "Content-Type": "video/x-matroska", "ETag": "\"pacing\"",
            ]))
            return RemoteCacheHTTPExchange(response: response, next: { [self] in
                let index = state.withLock { s in let n = s.nextBlock; s.nextBlock += 1; return n }
                guard body.indices.contains(index) else { return nil }
                demand[index].open()
                await body[index].wait()
                try Task.checkCancellation()
                return Data(repeating: UInt8(index), count: Int(RemoteCachePacingCauseTests.mib))
            }, cancel: { [self] in unblock() }, setSuspended: { [self] value in
                state.withLock {
                    if $0.paused && !value { $0.resumeTransitions += 1 }
                    $0.paused = value
                }
                if value { firstPause.open() }
            })
        }
    }

    private func withReader(_ run: (RemoteRangeFetcher, UUID, RemoteByteStore, Drive) async throws -> Void) async throws {
        let drive = Drive()
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("PacingCause-\(UUID())", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = RemoteByteStore(root: root, capacity: 32 * Self.mib, blockSize: Self.mib,
                                    minimumFreeSpace: 0, freeSpace: { _ in 1 << 30 })
        let clock = RemoteCacheReadAheadTests.VirtualTimerClock() // Never advanced: no timer can expire.
        let fetcher = RemoteRangeFetcher(identity: drive.identity, store: store, transport: .init(send: { try drive.exchange($0) }),
                                         onPacing: { drive.onPacing($0, $1) }, onBeforeStoreWrite: { await drive.beforeWrite($0) },
                                         graceDuration: .zero, timerSleep: { try await clock.sleep(for: $0) },
                                         pacingHighWater: 2 * Self.mib, pacingLowWater: Self.mib,
                                         readAhead: Self.readAhead(6 * Self.mib))
        let url = try #require(URL(string: "https://media.invalid/fixture.mkv"))
        let reader = await fetcher.beginReader(upstream: .init(url: url), persistent: true, acknowledgeDelivery: true)
        drive.body[0].open()
        do {
            let head = try await fetcher.open(reader, method: "GET", rangeHeader: "bytes=0-", range: 0..<drive.total)
            try #require(head.status == 206)
            try await run(fetcher, reader, store, drive)
        } catch {
            drive.unblock()
            await fetcher.endReader(reader)
            await fetcher.unregister()
            throw error
        }
        drive.unblock()
        await fetcher.endReader(reader)
        await fetcher.unregister()
    }
}
