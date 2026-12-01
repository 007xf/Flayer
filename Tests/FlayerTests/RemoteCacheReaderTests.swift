import Foundation
import Network
import Testing
@testable import Flayer

/// The two cache tests the byte-cache review found missing: the player's reads are scheduled before
/// background reads, and several connections to one loopback address can drop at once without
/// disturbing the others, leaking a reader or leaving the cache inconsistent.
@Suite("Remote byte cache readers", .serialized)
struct RemoteCacheReaderTests {
    // MARK: Priority

    @Test(.timeLimit(.minutes(1)))
    func thePlayersRunStartsImmediatelyWithoutWaitingBehindABackgroundRun() async throws {
        let payload = Data((0..<64).map { UInt8(truncatingIfNeeded: $0 &* 37 &+ 11) })
        let url = try #require(URL(string: "https://media.invalid/priority.mkv"))
        let wire = GatedWire(payload: payload)
        let identity = RemoteCacheIdentity.directURL(url, totalLength: 64, validator: .etag("\"priority-v1\""))
        let store = RemoteByteStore(root: FileManager.default.temporaryDirectory.appendingPathComponent("FlayerPriority-\(UUID())"),
                                    blockSize: 8, minimumFreeSpace: 0, now: { Date(timeIntervalSinceReferenceDate: 0) },
                                    freeSpace: { _ in 1_000_000 })
        let fetcher = RemoteRangeFetcher(identity: identity, store: store, clock: { 0 },
                                         transport: RemoteCacheHTTPTransport { try await wire.send($0) })
        let upstream = RemoteCacheUpstream(url: url)
        let first = await fetcher.beginReader(upstream: upstream, priority: .background, persistent: false)
        _ = try await fetcher.open(first, method: "GET", rangeHeader: "bytes=0-7", range: 0..<8)
        #expect(await wire.starts() == [0])

        // Under streaming runs without internal single-lane serialization, a player seek opens
        // immediately without waiting for the earlier background transfer to release its body.
        let player = await fetcher.beginReader(upstream: upstream, priority: .player, persistent: false)
        _ = try await fetcher.open(player, method: "GET", rangeHeader: "bytes=40-47", range: 40..<48)
        #expect(await wire.starts() == [0, 40])
        await wire.release(40)
        #expect(try await Self.collect(fetcher, player) == payload.subdata(in: 40..<48))

        await wire.release(0)
        #expect(try await Self.collect(fetcher, first) == payload.subdata(in: 0..<8))
    }

    private static func collect(_ fetcher: RemoteRangeFetcher, _ reader: UUID,
                                beforeEnd: (() async -> Void)? = nil) async throws -> Data {
        var result = Data()
        do {
            while let bytes = try await fetcher.read(reader) { result.append(bytes) }
        } catch {
            await fetcher.endReader(reader)
            throw error
        }
        if let beforeEnd { await beforeEnd() }
        await fetcher.endReader(reader)
        return result
    }

    /// Holds each block's body until the test releases it. One block can also have its EOF gated separately.
    private actor GatedWire {
        private let payload: Data
        private let etag: String
        private let holdEOFAt: Int?
        private let failAtEOF: Bool
        private var offsets: [Int] = []
        private var released: Set<Int> = []
        private var waiters: [Int: [UUID: CheckedContinuation<Void, Never>]] = [:]
        private let eofRequests = AsyncStream<Void>.makeStream()
        private let eofRelease = AsyncStream<Void>.makeStream()

        init(payload: Data, etag: String = "\"priority-v1\"", holdEOFAt: Int? = nil, failAtEOF: Bool = false) {
            self.payload = payload
            self.etag = etag
            self.holdEOFAt = holdEOFAt
            self.failAtEOF = failAtEOF
        }

        func starts() -> [Int] { offsets }

        func release(_ offset: Int) {
            released.insert(offset)
            for waiter in (waiters.removeValue(forKey: offset) ?? [:]).values { waiter.resume() }
        }

        func waitForEOFRequest() async -> Bool {
            var requests = eofRequests.stream.makeAsyncIterator()
            return await requests.next() != nil
        }

        func releaseEOF() {
            eofRelease.continuation.yield(())
            eofRelease.continuation.finish()
        }

        func send(_ request: URLRequest) throws -> RemoteCacheHTTPExchange {
            let field = try #require(request.value(forHTTPHeaderField: "Range"))
            let bounds = field.dropFirst("bytes=".count).split(separator: "-", omittingEmptySubsequences: false)
            let lo = try #require(bounds.first.flatMap { Int($0) })
            let hi = (bounds.count > 1 && !bounds[1].isEmpty) ? try #require(Int(bounds[1])) : (payload.count - 1)
            offsets.append(lo)
            let target = try #require(request.url)
            let response = try #require(HTTPURLResponse(url: target, statusCode: 206, httpVersion: nil,
                headerFields: ["Content-Length": String(hi - lo + 1), "Content-Range": "bytes \(lo)-\(hi)/\(payload.count)",
                               "ETag": etag]))
            let body = payload.subdata(in: lo..<(hi + 1))
            let sent = Flag()
            return RemoteCacheHTTPExchange(response: response, next: {
                guard sent.set() else { return try await self.endBody(at: lo) }
                await self.waitForRelease(lo)
                try Task.checkCancellation()
                return body
            }, cancel: {})
        }

        private func endBody(at offset: Int) async throws -> Data? {
            guard offset == holdEOFAt else { return nil }
            eofRequests.continuation.yield(())
            eofRequests.continuation.finish()
            var releases = eofRelease.stream.makeAsyncIterator()
            _ = await releases.next()
            try Task.checkCancellation()
            if failAtEOF { throw URLError(.networkConnectionLost) }
            return nil
        }

        private func waitForRelease(_ offset: Int) async {
            if released.contains(offset) { return }
            let id = UUID()
            await withTaskCancellationHandler {
                await withCheckedContinuation { continuation in
                    if Task.isCancelled || released.contains(offset) {
                        continuation.resume()
                    } else {
                        waiters[offset, default: [:]][id] = continuation
                    }
                }
            } onCancel: {
                Task { await self.cancelWait(offset: offset, id: id) }
            }
        }

        private func cancelWait(offset: Int, id: UUID) {
            waiters[offset]?[id]?.resume()
            waiters[offset]?[id] = nil
        }
    }

    private final class Flag: @unchecked Sendable {
        private let lock = NSLock()
        private var done = false
        /// True the first time only.
        func set() -> Bool { lock.withLock { defer { done = true }; return !done } }
    }

    // MARK: Concurrent disconnects at the proxy

    @Test(.timeLimit(.minutes(1)))
    func severalConnectionsToOneAddressDropAtOnceWithoutDisturbingTheOthers() async throws {
        let bytes = RemoteCacheWiringTests.payload(0x51ce_77a0_93b2_1d04, count: 8 * 1024 + 7)
        let origin = try CacheOrigin()
        defer { origin.stop() }
        let base = try await origin.start()
        origin.put("/files/shared.mkv", bytes, etag: "\"shared-v1\"")
        // Blocks from 2 KiB on are held back until the drop is over, so every drop happens mid-body.
        origin.holdRanges(from: 2048)
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("FlayerDisconnect-\(UUID())", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        func makeCache() -> RemoteMediaCache {
            RemoteMediaCache(root: root, capacity: 1 << 20, blockSize: 1024, minimumFreeSpace: 1024,
                             now: { Date(timeIntervalSince1970: 1_900_000_000) }, freeSpace: { _ in 1 << 30 }, clock: { 0 })
        }
        let cache = makeCache()
        let identity = RemoteCacheIdentity.directURL(base.appendingPathComponent("files/shared.mkv"),
                                                     totalLength: Int64(bytes.count), validator: .etag("\"shared-v1\""))
        let descriptor = RemoteCacheDescriptor(identity: identity, upstream: .init(url: base.appendingPathComponent("files/shared.mkv")))
        let local = try #require(await cache.localURL(for: descriptor))

        let survivor = try await PartialClient.connect(local, range: nil)
        var dropping: [PartialClient] = []
        for index in 0..<4 { dropping.append(try await PartialClient.connect(local, range: index.isMultiple(of: 2) ? nil : "bytes=100-")) }
        for client in dropping { await client.receive(atLeast: 1024) }
        await survivor.receive(atLeast: 1024)
        // All four drop together, mid-body.
        for client in dropping { client.cancel() }
        origin.releaseHeldRanges()

        let body = await survivor.finish()
        #expect(body.status == 200)
        #expect(body.body == bytes, "The survivor must get every byte, in order")
        // The address keeps serving after the drops.
        let again = try await RemoteCacheWiringTests.read(local, range: "bytes=5000-5099")
        #expect(again.status == 206)
        #expect(again.body == bytes.subdata(in: 5000..<5100))
        // Release returns only after every connection task of the address has ended (no leaked reader).
        await cache.release(local)
        #expect(await cache.coveredRanges(for: identity) == [0..<Int64(bytes.count)])
        #expect(await cache.usage() == Int64(bytes.count))

        // The bytes on disk are consistent: a new cache over the same folder serves them without the origin.
        let requests = origin.requests.count
        let reopened = makeCache()
        let second = try #require(await reopened.localURL(for: descriptor))
        let warm = try await RemoteCacheWiringTests.read(second, range: nil)
        #expect(warm.body == bytes)
        #expect(origin.requests.count == requests)
        await reopened.release(second)
    }

    @Test(.timeLimit(.minutes(1)))
    func endingAReaderBeforeOpenReturnsDoesNotResurrectItOrStartAnUpstreamFetch() async throws {
        let payload = Data((0..<64).map { UInt8(truncatingIfNeeded: $0 &* 19 &+ 3) })
        let url = try #require(URL(string: "https://media.invalid/ended-open.mkv"))
        let wire = GatedWire(payload: payload, etag: "\"ended-v1\"")
        let identity = RemoteCacheIdentity.directURL(url, totalLength: 64, validator: .etag("\"ended-v1\""))
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("FlayerEndedOpen-\(UUID())", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = RemoteByteStore(root: root, blockSize: 8, minimumFreeSpace: 0,
                                    now: { Date(timeIntervalSinceReferenceDate: 0) }, freeSpace: { _ in 1_000_000 })
        let fetcher = RemoteRangeFetcher(identity: identity, store: store, clock: { 0 },
                                         transport: RemoteCacheHTTPTransport { try await wire.send($0) })
        let reader = await fetcher.beginReader(upstream: RemoteCacheUpstream(url: url), priority: .player, persistent: true)
        await fetcher.endReader(reader)
        await #expect(throws: CancellationError.self) {
            _ = try await fetcher.open(reader, method: "GET", rangeHeader: "bytes=0-7", range: 0..<8)
        }
        #expect(await wire.starts().isEmpty, "An ended reader must not start an upstream request")
        #expect(await fetcher.waitingBlockCount() == 0)
    }

    private enum TailReadState: Equatable, Sendable {
        case waitingForEOF, ended
    }

    /// Completing a full-file streaming run and ending the reader at once must still persist all
    /// blocks including the final short block to disk before endReader returns (M3).
    @Test(.timeLimit(.minutes(1)))
    func finishingTheLastShortBlockPersistsItBeforeTheReaderEnds() async throws {
        let payload = Data((0..<19).map { UInt8(truncatingIfNeeded: $0 &* 29 &+ 5) })
        let url = try #require(URL(string: "https://media.invalid/short-tail.mkv"))
        let wire = GatedWire(payload: payload, etag: "\"tail-v1\"")
        await wire.release(0)
        let identity = RemoteCacheIdentity.directURL(url, totalLength: 19, validator: .etag("\"tail-v1\""))
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("FlayerTailPersist-\(UUID())", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = RemoteByteStore(root: root, blockSize: 8, minimumFreeSpace: 0,
                                    now: { Date(timeIntervalSinceReferenceDate: 0) }, freeSpace: { _ in 1_000_000 })
        let fetcher = RemoteRangeFetcher(identity: identity, store: store, clock: { 0 },
                                         transport: RemoteCacheHTTPTransport { try await wire.send($0) })
        let reader = await fetcher.beginReader(upstream: RemoteCacheUpstream(url: url), priority: .player, persistent: true)
        _ = try await fetcher.open(reader, method: "GET", rangeHeader: nil, range: 0..<19)
        let body = try await Self.collect(fetcher, reader)
        #expect(body == payload)
        #expect(await wire.starts() == [0])
        #expect(await store.coveredRanges(for: identity) == [0..<19],
                "Every block including the final 3-byte tail must be on disk before endReader returns")
        #expect(await store.usage() == 19)
    }

    /// A short range ending inside a block whose bytes arrive in a single chunk delivers promptly
    /// without blocking on EOF or store.write, and persists the completed block before endReader returns (M3).
    @Test(.timeLimit(.minutes(1)))
    func aShortReadWhoseBytesArriveInTheFinalChunkDeliversAndPersistsTheBlock() async throws {
        let payload = Data((0..<16).map { UInt8(truncatingIfNeeded: $0 &* 31 &+ 7) })
        let url = try #require(URL(string: "https://media.invalid/short-final-chunk.mkv"))
        let wire = GatedWire(payload: payload, etag: "\"short-final-v1\"", holdEOFAt: 0)
        let identity = RemoteCacheIdentity.directURL(url, totalLength: 16, validator: .etag("\"short-final-v1\""))
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("FlayerShortFinal-\(UUID())", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = RemoteByteStore(root: root, blockSize: 8, minimumFreeSpace: 0,
                                    now: { Date(timeIntervalSinceReferenceDate: 0) }, freeSpace: { _ in 1_000_000 })
        let states = AsyncStream<TailReadState>.makeStream()
        defer { states.continuation.finish() }
        let fetcher = RemoteRangeFetcher(identity: identity, store: store, clock: { 0 },
                                         transport: RemoteCacheHTTPTransport { try await wire.send($0) },
                                         onBlockWait: { [events = states.continuation] wait in
                                             if case .bytes(at: 0) = wait { events.yield(.waitingForEOF) }
                                         })
        // Request bytes 4..<6 inside block 0..<8: start + needed == 6 < 8 (ends inside the block).
        let reader = await fetcher.beginReader(upstream: RemoteCacheUpstream(url: url), priority: .player, persistent: true)
        _ = try await fetcher.open(reader, method: "GET", rangeHeader: "bytes=4-5", range: 4..<6)

        var outcomes = states.stream.makeAsyncIterator()
        let finish = Task {
            defer { states.continuation.yield(.ended) }
            return try await Self.collect(fetcher, reader)
        }
        #expect(await outcomes.next() == .waitingForEOF,
                "Reader must park waiting for bytes of block 0 before the chunk arrives")
        await wire.release(0)
        let body = try await finish.value
        await wire.releaseEOF()
        #expect(body == payload.subdata(in: 4..<6))
        #expect(await store.coveredRanges(for: identity) == [0..<8])
        #expect(await store.usage() == 8)
    }

    /// An unrelated reader ending while a short read's block is completing does not interrupt
    /// persistence; a later reader of block 0 serves it from disk without a second upstream request.
    @Test(.timeLimit(.minutes(1)))
    func shortReaderPersistsAcrossUnrelatedReaderEndingAndServesLaterReadsFromDisk() async throws {
        let payload = Data((0..<16).map { UInt8(truncatingIfNeeded: $0 &* 13 &+ 1) })
        let url = try #require(URL(string: "https://media.invalid/short-predicate-hold.mkv"))
        let wire = GatedWire(payload: payload, etag: "\"short-pred-v1\"", holdEOFAt: 0)
        let identity = RemoteCacheIdentity.directURL(url, totalLength: 16, validator: .etag("\"short-pred-v1\""))
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("FlayerShortPred-\(UUID())", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = RemoteByteStore(root: root, blockSize: 8, minimumFreeSpace: 0,
                                    now: { Date(timeIntervalSinceReferenceDate: 0) }, freeSpace: { _ in 1_000_000 })
        let states = AsyncStream<TailReadState>.makeStream()
        defer { states.continuation.finish() }
        let fetcher = RemoteRangeFetcher(identity: identity, store: store, clock: { 0 },
                                         transport: RemoteCacheHTTPTransport { try await wire.send($0) },
                                         onBlockWait: { [events = states.continuation] wait in
                                             if case .bytes(at: 0) = wait { events.yield(.waitingForEOF) }
                                         })
        let reader = await fetcher.beginReader(upstream: RemoteCacheUpstream(url: url), priority: .player, persistent: true)
        _ = try await fetcher.open(reader, method: "GET", rangeHeader: "bytes=4-5", range: 4..<6)
        var outcomes = states.stream.makeAsyncIterator()
        let readTask = Task {
            defer { states.continuation.yield(.ended) }
            return try await Self.collect(fetcher, reader)
        }
        #expect(await outcomes.next() == .waitingForEOF)

        // An unrelated reader begins and ends while block 0 is still awaiting its bytes.
        let other = await fetcher.beginReader(upstream: RemoteCacheUpstream(url: url), priority: .player, persistent: true)
        await fetcher.endReader(other)
        await wire.release(0)
        let bytes = try await readTask.value
        await wire.releaseEOF()
        #expect(bytes == payload.subdata(in: 4..<6))
        #expect(await store.coveredRanges(for: identity) == [0..<8])

        let again = await fetcher.beginReader(upstream: RemoteCacheUpstream(url: url), priority: .player, persistent: true)
        _ = try await fetcher.open(again, method: "GET", rangeHeader: "bytes=0-7", range: 0..<8)
        let cached = try #require(try await fetcher.read(again))
        #expect(cached == payload.subdata(in: 0..<8))
        #expect(await wire.starts() == [0], "Persisted block 0 must not be requested upstream a second time")
        await fetcher.endReader(again)
    }

    /// When a run fails after delivering a short reader's requested bytes (incomplete block),
    /// the short reader returns its bytes cleanly and the incomplete block is not persisted.
    @Test(.timeLimit(.minutes(1)))
    func shortReaderSucceedsWhenRunFailsAfterRequestedBytesWithoutPersistingIncompleteBlock() async throws {
        let payload = Data((0..<16).map { UInt8(truncatingIfNeeded: $0 &* 7 &+ 3) })
        let url = try #require(URL(string: "https://media.invalid/short-fail-eof.mkv"))
        let identity = RemoteCacheIdentity.directURL(url, totalLength: 16, validator: .etag("\"short-fail-v1\""))
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("FlayerShortFail-\(UUID())", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = RemoteByteStore(root: root, blockSize: 8, minimumFreeSpace: 0,
                                    now: { Date(timeIntervalSinceReferenceDate: 0) }, freeSpace: { _ in 1_000_000 })
        let fetcher = RemoteRangeFetcher(
            identity: identity, store: store, clock: { 0 },
            transport: RemoteCacheHTTPTransport { request in
                let target = try #require(request.url)
                let response = try #require(HTTPURLResponse(url: target, statusCode: 206, httpVersion: nil,
                    headerFields: ["Content-Length": "8", "Content-Range": "bytes 0-7/16", "ETag": "\"short-fail-v1\""]))
                let step = MonotonicCounter()
                return RemoteCacheHTTPExchange(response: response, next: {
                    if step.next() == 1 { return payload.subdata(in: 0..<6) }
                    throw URLError(.networkConnectionLost)
                }, cancel: {})
            }
        )
        let reader = await fetcher.beginReader(upstream: RemoteCacheUpstream(url: url), priority: .player, persistent: true)
        _ = try await fetcher.open(reader, method: "GET", rangeHeader: "bytes=4-5", range: 4..<6)
        let bytes = try await Self.collect(fetcher, reader)
        #expect(bytes == payload.subdata(in: 4..<6))
        #expect(await store.coveredRanges(for: identity).isEmpty)
    }

    /// A cancelled stale run from an ended reader that finishes with an error after a new reader
    /// has started its own run at the same offset must leave the new run intact and byte-exact.
    @Test(.timeLimit(.minutes(1)))
    func cancelledStaleRunCompletingWithErrorLeavesNewRunIntact() async throws {
        let payload = Data((0..<56).map { UInt8(truncatingIfNeeded: $0 &* 41 &+ 9) })
        let url = try #require(URL(string: "https://media.invalid/supersede-run.mkv"))
        let wire = SupersedingTicketWire(payload: payload, etag: "\"ticket-v1\"")
        let identity = RemoteCacheIdentity.directURL(url, totalLength: 56, validator: .etag("\"ticket-v1\""))
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("FlayerRunGuard-\(UUID())", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = RemoteByteStore(root: root, blockSize: 8, minimumFreeSpace: 0,
                                    now: { Date(timeIntervalSinceReferenceDate: 0) }, freeSpace: { _ in 1_000_000 })
        let fetcher = RemoteRangeFetcher(identity: identity, store: store, clock: { 0 },
                                         transport: RemoteCacheHTTPTransport { try await wire.send($0) })
        let upstream = RemoteCacheUpstream(url: url)

        // 1. Warm up 0..<24 in a single run.
        await wire.allowImmediate(offset: 0)
        let warm = await fetcher.beginReader(upstream: upstream, priority: .player, persistent: true)
        _ = try await fetcher.open(warm, method: "GET", rangeHeader: "bytes=0-23", range: 0..<24)
        #expect(try await Self.collect(fetcher, warm) == payload.subdata(in: 0..<24))
        #expect(await store.coveredRanges(for: identity) == [0..<24])

        // 2. Start a stale reader on 24..<32, wait until attempt 1 enters body read, end it and unregister to cancel immediately.
        let staleReader = await fetcher.beginReader(upstream: upstream, priority: .player, persistent: true)
        _ = try await fetcher.open(staleReader, method: "GET", rangeHeader: "bytes=24-31", range: 24..<32)
        try #require(await wire.waitUntilAttemptEntered(offset: 24, attempt: 1))
        await fetcher.endReader(staleReader)
        await fetcher.unregister()

        // 3. Active reader opens 16..<56: reads cached 16..<24 and pre-starts a new run at 24..<56.
        let activeReader = await fetcher.beginReader(upstream: upstream, priority: .player, persistent: true)
        _ = try await fetcher.open(activeReader, method: "GET", rangeHeader: "bytes=16-55", range: 16..<56)
        let cached16 = try #require(try await fetcher.read(activeReader))
        #expect(cached16 == payload.subdata(in: 16..<24))
        try #require(await wire.waitUntilAttemptEntered(offset: 24, attempt: 2))

        // 4. Fail the cancelled stale attempt 1 on offset 24; active attempt 2 must stay intact.
        await wire.failStaleAttempt24AndAwaitExchangeCancel()
        await wire.releaseAttempt(offset: 24, attempt: 2)

        var received = cached16
        while let chunk = try await fetcher.read(activeReader) {
            received.append(chunk)
        }
        await fetcher.endReader(activeReader)
        #expect(received == payload.subdata(in: 16..<56))
        #expect(await wire.attemptCount(offset: 24) == 2)
        #expect(await store.coveredRanges(for: identity) == [0..<56])
    }

    /// A first block that drops mid-transfer after delivering 8 KiB (not `endedEarly`) must clear
    /// its `initialBlock` pin and refetch through `demand()` so the reader returns all bytes.
    @Test(.timeLimit(.minutes(1)))
    func firstBlockMidTransferDropRefetchesAndReturnsAllBytes() async throws {
        let blockSize = 16 * 1024
        let partialCount = 8 * 1024
        let payload = Data((0..<blockSize).map { UInt8(truncatingIfNeeded: $0 &* 29 &+ 11) })
        let url = try #require(URL(string: "https://media.invalid/first-block-mid-drop.mkv"))
        let identity = RemoteCacheIdentity.directURL(url, totalLength: Int64(blockSize), validator: .etag("\"mid-drop-v1\""))
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("FlayerFirstBlockDrop-\(UUID())", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = RemoteByteStore(root: root, blockSize: Int64(blockSize), minimumFreeSpace: 0,
                                    now: { Date(timeIntervalSinceReferenceDate: 0) }, freeSpace: { _ in 1_000_000 })

        actor MidDropGate {
            private var attempts = 0
            private var recordedRanges: [String] = []
            private var recordedDelays: [Duration] = []
            private var released = false
            private var waiters: [CheckedContinuation<Void, Never>] = []
            private var failEntered = false
            private var failWaiters: [CheckedContinuation<Void, Never>] = []

            func nextAttempt(range: String) -> Int {
                attempts += 1
                recordedRanges.append(range)
                return attempts
            }
            func recordDelay(_ delay: Duration) { recordedDelays.append(delay) }
            func attemptCount() -> Int { attempts }
            func ranges() -> [String] { recordedRanges }
            func delays() -> [Duration] { recordedDelays }

            func waitForDropRelease() async {
                failEntered = true
                let waiting = failWaiters
                failWaiters.removeAll()
                for w in waiting { w.resume() }
                if released { return }
                await withCheckedContinuation { continuation in
                    if released { continuation.resume() }
                    else { waiters.append(continuation) }
                }
            }

            func waitUntilDropReady() async {
                if failEntered { return }
                await withCheckedContinuation { continuation in
                    if failEntered { continuation.resume() }
                    else { failWaiters.append(continuation) }
                }
            }

            func releaseDrop() {
                released = true
                let waiting = waiters
                waiters.removeAll()
                for w in waiting { w.resume() }
            }
        }

        let gate = MidDropGate()
        let attempt1Cancelled = AsyncStream<Void>.makeStream()
        defer { attempt1Cancelled.continuation.finish() }
        let fetcher = RemoteRangeFetcher(
            identity: identity, store: store, clock: { 0 },
            transport: RemoteCacheHTTPTransport { request in
                let rangeHeader = request.value(forHTTPHeaderField: "Range") ?? ""
                let attempt = await gate.nextAttempt(range: rangeHeader)
                let start = attempt == 1 ? 0 : partialCount
                let response = HTTPURLResponse(
                    url: request.url!, statusCode: 206, httpVersion: nil,
                    headerFields: [
                        "Content-Range": "bytes \(start)-\(blockSize - 1)/\(blockSize)",
                        "Content-Length": "\(blockSize - start)",
                        "Content-Type": "video/x-matroska",
                        "ETag": "\"mid-drop-v1\"",
                        "Accept-Ranges": "bytes"
                    ]
                )!
                let step = MonotonicCounter()
                return RemoteCacheHTTPExchange(
                    response: response,
                    next: {
                        let call = step.next()
                        if attempt == 1 {
                            if call == 1 { return payload.subdata(in: 0..<partialCount) }
                            await gate.waitForDropRelease()
                            throw RemoteCacheFetchError.upstream
                        }
                        return call == 1 ? payload.subdata(in: start..<blockSize) : nil
                    },
                    cancel: {
                        if attempt == 1 {
                            attempt1Cancelled.continuation.yield(())
                            attempt1Cancelled.continuation.finish()
                        }
                    }
                )
            },
            sleep: { delay in await gate.recordDelay(delay) }
        )

        let reader = await fetcher.beginReader(upstream: RemoteCacheUpstream(url: url), priority: .player, persistent: true)
        _ = try await fetcher.open(reader, method: "GET", rangeHeader: "bytes=0-\(blockSize - 1)", range: 0..<Int64(blockSize))

        // First read delivers the initial 8 KiB from attempt 1 while attempt 1 is still open.
        let firstChunk = try #require(try await fetcher.read(reader))
        #expect(firstChunk == payload.subdata(in: 0..<partialCount))

        // Drop attempt 1 with `.upstream` mid-block and wait until the run cancels attempt 1.
        await gate.waitUntilDropReady()
        await gate.releaseDrop()
        var cancelledIter = attempt1Cancelled.stream.makeAsyncIterator()
        _ = await cancelledIter.next()

        // M7: the run retries from byte 8192 after 0.5 s back-off, delivers the remaining 8 KiB,
        // and commits the complete 16 KiB block to disk.
        var received = firstChunk
        while let chunk = try await fetcher.read(reader) { received.append(chunk) }
        await fetcher.endReader(reader)
        #expect(received == payload)
        #expect(await gate.attemptCount() == 2)
        #expect(await gate.ranges() == ["bytes=0-", "bytes=\(partialCount)-"])
        #expect(await gate.delays() == [.milliseconds(500)])
        #expect(await fetcher.didEndBodyEarly() == false)
        #expect(await store.coveredRanges(for: identity) == [0..<Int64(blockSize)])
    }
}

private final class MonotonicCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var value = 0
    func next() -> Int { lock.withLock { value += 1; return value } }
    var current: Int { lock.withLock { value } }
}

private final class ScriptedClock: @unchecked Sendable {
    private let lock = NSLock()
    private let samples: [Double]
    private var index = 0
    init(_ samples: [Double]) { self.samples = samples }
    func next() -> Double {
        lock.withLock {
            if index < samples.count {
                defer { index += 1 }
                return samples[index]
            }
            index += 1
            return (samples.last ?? 0) + Double(index - samples.count)
        }
    }
}

/// Deterministic wire for testing superseded block tickets, multi-lane scheduling, and read-ahead survival.
private actor SupersedingTicketWire {
    private struct Key: Hashable {
        let offset: Int
        let attempt: Int
    }

    private let payload: Data
    private let etag: String
    private var startsLog: [Int] = []
    private var counts: [Int: Int] = [:]
    private var immediateOffsets: Set<Int> = []
    private var entered: Set<Key> = []
    private var enterWaiters: [Key: [UUID: CheckedContinuation<Bool, Never>]] = [:]
    private var released: Set<Key> = []
    private var releaseWaiters: [Key: [CheckedContinuation<Void, Never>]] = [:]
    private var stale24Failed = false
    private var stale24Waiter: CheckedContinuation<Void, Never>?
    private let stale24ExchangeCancelled = AsyncStream<Void>.makeStream()
    nonisolated private let readAhead32CancelCounter = MonotonicCounter()
    nonisolated var cancelledReadAhead32: Bool { readAhead32CancelCounter.current > 0 }

    init(payload: Data, etag: String) {
        self.payload = payload
        self.etag = etag
    }

    func starts() -> [Int] { startsLog }
    func attemptCount(offset: Int) -> Int { counts[offset, default: 0] }

    func allowImmediate(offset: Int) {
        immediateOffsets.insert(offset)
    }

    func waitUntilAttemptEntered(offset: Int, attempt: Int) async -> Bool {
        let key = Key(offset: offset, attempt: attempt)
        if entered.contains(key) { return true }
        let id = UUID()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                if Task.isCancelled {
                    continuation.resume(returning: false)
                } else if entered.contains(key) {
                    continuation.resume(returning: true)
                } else {
                    enterWaiters[key, default: [:]][id] = continuation
                }
            }
        } onCancel: {
            Task { await self.cancelEnterWait(key: key, id: id) }
        }
    }

    private func cancelEnterWait(key: Key, id: UUID) {
        enterWaiters[key]?[id]?.resume(returning: false)
        enterWaiters[key]?[id] = nil
    }

    func releaseAttempt(offset: Int, attempt: Int) {
        let key = Key(offset: offset, attempt: attempt)
        released.insert(key)
        for waiter in releaseWaiters.removeValue(forKey: key) ?? [] { waiter.resume() }
    }

    func failStaleAttempt24AndAwaitExchangeCancel() async {
        stale24Failed = true
        stale24Waiter?.resume()
        stale24Waiter = nil
        let finishStream = stale24ExchangeCancelled.continuation
        await withTaskCancellationHandler {
            var iterator = stale24ExchangeCancelled.stream.makeAsyncIterator()
            _ = await iterator.next()
        } onCancel: {
            finishStream.finish()
        }
    }

    private func markEntered(_ key: Key) {
        entered.insert(key)
        for waiter in (enterWaiters.removeValue(forKey: key) ?? [:]).values { waiter.resume(returning: true) }
    }

    private func waitForStale24Failure() async throws -> Data? {
        markEntered(Key(offset: 24, attempt: 1))
        if !stale24Failed {
            await withCheckedContinuation { stale24Waiter = $0 }
        }
        throw RemoteCacheFetchError.upstream
    }

    private func waitForAttemptRelease(_ key: Key, body: Data) async throws -> Data? {
        markEntered(key)
        if !immediateOffsets.contains(key.offset) && !released.contains(key) {
            await withTaskCancellationHandler {
                await withCheckedContinuation { releaseWaiters[key, default: []].append($0) }
            } onCancel: {
                if key == Key(offset: 32, attempt: 1) {
                    _ = self.readAhead32CancelCounter.next()
                }
                Task { await self.recordCancellation(for: key) }
            }
        }
        try Task.checkCancellation()
        return body
    }

    private func recordCancellation(for key: Key) {
        for waiter in releaseWaiters.removeValue(forKey: key) ?? [] { waiter.resume() }
    }

    func send(_ request: URLRequest) throws -> RemoteCacheHTTPExchange {
        let field = try #require(request.value(forHTTPHeaderField: "Range"))
        let bounds = field.dropFirst("bytes=".count).split(separator: "-", omittingEmptySubsequences: false)
        let lo = try #require(bounds.first.flatMap { Int($0) })
        let hi = (bounds.count > 1 && !bounds[1].isEmpty) ? try #require(Int(bounds[1])) : (payload.count - 1)
        startsLog.append(lo)
        let attempt = counts[lo, default: 0] + 1
        counts[lo] = attempt
        let key = Key(offset: lo, attempt: attempt)
        let target = try #require(request.url)
        let response = try #require(HTTPURLResponse(url: target, statusCode: 206, httpVersion: nil,
            headerFields: ["Content-Length": String(hi - lo + 1), "Content-Range": "bytes \(lo)-\(hi)/\(payload.count)",
                           "ETag": etag]))
        let body = payload.subdata(in: lo..<(hi + 1))
        let sent = MonotonicCounter()
        let staleCancel = stale24ExchangeCancelled.continuation
        return RemoteCacheHTTPExchange(
            response: response,
            next: {
                guard sent.next() == 1 else { return nil }
                if key == Key(offset: 24, attempt: 1) {
                    return try await self.waitForStale24Failure()
                }
                return try await self.waitForAttemptRelease(key, body: body)
            },
            cancel: {
                if key == Key(offset: 24, attempt: 1) {
                    staleCancel.yield(())
                    staleCancel.finish()
                }
            }
        )
    }
}

/// A raw client that can stop reading and drop its connection mid-body.
private final class PartialClient: @unchecked Sendable {
    private let connection: NWConnection
    private let lock = NSLock()
    private var wire = Data()
    private var finished = false

    private init(connection: NWConnection) { self.connection = connection }

    private static let clientQueue = DispatchQueue(label: "Flayer.Tests.PartialClient")

    static func connect(_ url: URL, range: String?) async throws -> PartialClient {
        let port = try #require(url.port.flatMap { UInt16(exactly: $0) }.flatMap { NWEndpoint.Port(rawValue: $0) })
        let connection = try await RemoteCacheWiringTests.connectLoopbackClient(port: port, on: clientQueue)
        do {
            var head = "GET \(url.path) HTTP/1.1\r\nHost: 127.0.0.1:\(port.rawValue)\r\nConnection: close\r\n"
            if let range { head += "Range: \(range)\r\n" }
            try await RemoteCacheWiringTests.sendBytes(Data((head + "\r\n").utf8), on: connection)
            return PartialClient(connection: connection)
        } catch {
            connection.cancel()
            throw error
        }
    }

    private var bodyCount: Int {
        guard let boundary = wire.range(of: Data("\r\n\r\n".utf8)) else { return 0 }
        return wire.count - boundary.upperBound
    }

    /// Reads until at least count body bytes arrived (or the response ended).
    func receive(atLeast count: Int) async {
        while lock.withLock({ bodyCount < count && !finished }) && !Task.isCancelled { await receiveOnce() }
    }

    func finish() async -> RemoteCacheWiringTests.Response {
        while lock.withLock({ !finished }) && !Task.isCancelled { await receiveOnce() }
        connection.cancel()
        return lock.withLock {
            guard let boundary = wire.range(of: Data("\r\n\r\n".utf8)) else { return .init(status: 0, body: Data()) }
            let line = String(decoding: wire.prefix(upTo: boundary.lowerBound), as: UTF8.self).components(separatedBy: "\r\n").first ?? ""
            let status = line.split(separator: " ").dropFirst().first.flatMap { Int($0) } ?? 0
            return .init(status: status, body: wire.subdata(in: boundary.upperBound..<wire.endIndex))
        }
    }

    func cancel() { connection.cancel() }

    private func receiveOnce() async {
        let (data, done) = (try? await RemoteCacheWiringTests.receiveChunk(on: connection)) ?? (nil, true)
        lock.withLock {
            if let data { wire.append(data) }
            if done { finished = true }
        }
    }
}
