import Foundation
import Testing
@testable import Flayer

@Suite("Remote cache range scheduler", .timeLimit(.minutes(1)))
struct RemoteRangeFetcherTests {
    @Test func httpsDowngradeAndPublicToPrivateRedirectAreRefused() async throws {
        let original = try #require(URL(string: "https://media.invalid/fixture.mp4"))
        let requests = RequestRecorder()
        for target in ["http://media.invalid/fixture.mp4", "https://127.0.0.1/fixture.mp4"] {
            let transport = RemoteCacheHTTPTransport { request in
                await requests.add(request)
                let response = try #require(HTTPURLResponse(url: original, statusCode: 302, httpVersion: nil,
                                                            headerFields: ["Location": target]))
                return RemoteCacheHTTPExchange(response: response, next: { nil }, cancel: {})
            }
            do {
                _ = try await transport.open(RemoteCacheUpstream(url: original), method: "GET", range: "bytes=0-7")
                Issue.record("A forbidden redirect was followed.")
            } catch RemoteCacheFetchError.redirectRefused {
                // The redirected request never reaches the transport.
            }
        }
        let count = await requests.count()
        #expect(count == 2)
    }

    @Test func overlappingReadersJoinTheSameInFlightBlock() async throws {
        let fixture = try Fixture()
        let first = await fixture.reader()
        let second = await fixture.reader()
        let firstHead = try await fixture.fetcher.open(first, method: "GET", rangeHeader: "bytes=1-5", range: 1..<6)
        let secondHead = try await fixture.fetcher.open(second, method: "GET", rangeHeader: "bytes=3-6", range: 3..<7)
        #expect(firstHead.contentRange == "bytes 1-5/64")
        #expect(secondHead.contentRange == "bytes 3-6/64")
        let requestsBeforeRelease = await fixture.wire.starts()
        #expect(requestsBeforeRelease == [0])
        async let left = fixture.collect(first)
        async let right = fixture.collect(second)
        // Release every request that could exist, so a scheduler that stops coalescing fails the
        // start-count assertion below instead of hanging.
        await fixture.wire.release([0, 1], time: 1)
        let leftResult = try await left
        let rightResult = try await right
        #expect(leftResult == fixture.payload.subdata(in: 1..<6))
        #expect(rightResult == fixture.payload.subdata(in: 3..<7))
        let requestsAfterRelease = await fixture.wire.starts()
        #expect(requestsAfterRelease == [0])
    }

    @Test func closingOneReaderPreservesSharedBlockAndClosingLastCancels() async throws {
        let timerClock = VirtualTimerClock()
        let fixture = try Fixture(graceDuration: .seconds(2), timerSleep: { try await timerClock.sleep(for: $0) })
        let owner = await fixture.reader()
        let survivor = await fixture.reader()
        _ = try await fixture.fetcher.open(owner, method: "GET", rangeHeader: "bytes=0-7", range: 0..<8)
        _ = try await fixture.fetcher.open(survivor, method: "GET", rangeHeader: "bytes=1-6", range: 1..<7)
        await fixture.wire.waitForFirstChunk(of: 0)
        await fixture.fetcher.endReader(owner)
        await fixture.wire.release([0], time: 1)
        let body = try await fixture.collect(survivor)
        #expect(body == fixture.payload.subdata(in: 1..<7))
        let sharedStarts = await fixture.wire.starts()
        #expect(sharedStarts == [0])

        let last = await fixture.reader()
        _ = try await fixture.fetcher.open(last, method: "GET", rangeHeader: "bytes=8-15", range: 8..<16)
        await fixture.wire.waitForFirstChunk(of: 1)
        let pendingBeforeLastEnd = timerClock.pendingCount
        await fixture.fetcher.endReader(last)
        // tests:S1: ending the last reader without unregister() holds the run through the 2 s grace
        // period and cancels the upstream exchange once grace expires.
        // Wait for both new 2 s grace tasks (orphan run grace + player scheduler grace) to register.
        await timerClock.waitUntilPending(atLeast: pendingBeforeLastEnd + 2)
        await timerClock.advance(by: 1.9)
        #expect(await fixture.wire.isCancelled(1) == false, "Upstream exchange must stay alive inside the 2 s grace period")
        await timerClock.advance(by: 0.2)
        try await fixture.wire.waitForCancellation(of: 1)
        do {
            _ = try await fixture.fetcher.read(last)
            Issue.record("A released reader remained active.")
        } catch is CancellationError {
            // The in-flight transfer is gone along with the reader.
        }
        let finalStarts = await fixture.wire.starts()
        #expect(finalStarts == [0, 8])
    }

    @Test func sequentialPlayerReadUsesOneUpstreamRequestInsteadOfPerBlockLanes() async throws {
        let fixture = try Fixture()
        let reader = await fixture.reader()
        _ = try await fixture.fetcher.open(reader, method: "GET", rangeHeader: nil, range: 0..<64)
        async let result = fixture.collect(reader)
        await fixture.wire.waitForFirstChunk(of: 0)
        await fixture.wire.release([0], time: 1)
        let body = try await result
        #expect(body == fixture.payload)
        #expect(await fixture.wire.peak() == 1)
        #expect(await fixture.wire.starts() == [0])
        #expect(await fixture.wire.ranges() == ["bytes=0-"])
    }

    @Test func non206ErrorResponseFailsWithoutAdaptiveLaneTrials() async throws {
        let fixture = try Fixture(rejectingOffset: 16)
        let reader = await fixture.reader()
        _ = try await fixture.fetcher.open(reader, method: "GET", rangeHeader: "bytes=0-15", range: 0..<16)
        async let first = fixture.collect(reader)
        await fixture.wire.waitForFirstChunk(of: 0)
        await fixture.wire.release([0], time: 1)
        #expect(try await first == fixture.payload.subdata(in: 0..<16))

        let rejected = await fixture.reader()
        let openTask = Task { try await fixture.fetcher.open(rejected, method: "GET", rangeHeader: "bytes=16-31", range: 16..<32) }
        await fixture.wire.waitForStarts(2)
        await fixture.wire.release([1], time: 2)
        let response = try await openTask.value
        #expect(response.status == 429)
        await fixture.fetcher.endReader(rejected)

        let recovery = await fixture.reader()
        _ = try await fixture.fetcher.open(recovery, method: "GET", rangeHeader: "bytes=16-31", range: 16..<32)
        async let recovered = fixture.collect(recovery)
        await fixture.wire.waitForFirstChunk(of: 2)
        await fixture.wire.release([2], time: 3)
        #expect(try await recovered == fixture.payload.subdata(in: 16..<32))
        #expect(await fixture.wire.starts() == [0, 16, 16])
        #expect(await fixture.wire.peak() == 1)
    }

    @Test func aFailedBlockIsRefetchedForALaterReaderWhileAnotherReaderOverlapsIt() async throws {
        // Disable automatic retries on this run so the single mid-body drop exhausts the run
        // immediately and exercises reconnecting while an overlapping bystander is still open.
        let fixture = try Fixture(failingOffset: 0, retryDelays: [])
        let first = await fixture.reader()
        let bystander = await fixture.reader()
        _ = try await fixture.fetcher.open(first, method: "GET", rangeHeader: "bytes=0-7", range: 0..<8)
        _ = try await fixture.fetcher.open(bystander, method: "GET", rangeHeader: "bytes=2-5", range: 2..<6)
        await fixture.wire.waitForFirstChunk(of: 0)
        await fixture.wire.release([0], time: 1)
        do {
            _ = try await fixture.collect(first)
            Issue.record("The broken transfer delivered a complete body.")
        } catch RemoteCacheFetchError.upstream {
            // The first reader sees the transport failure.
        }
        // The bystander still overlaps the failed block when the player reconnects at the same offset.
        let reconnect = await fixture.reader()
        _ = try await fixture.fetcher.open(reconnect, method: "GET", rangeHeader: "bytes=0-7", range: 0..<8)
        await fixture.wire.release([1], time: 2)
        let body = try await fixture.collect(reconnect)
        #expect(body == fixture.payload.subdata(in: 0..<8))
        let starts = await fixture.wire.starts()
        #expect(starts == [0, 0])
        await fixture.fetcher.endReader(bystander)
    }

    @Test func aRangeInsideALargerBlockIsDeliveredWithoutWaitingForTheBlockEnd() async throws {
        let fixture = try Fixture()
        let reader = await fixture.reader()
        _ = try await fixture.fetcher.open(reader, method: "GET", rangeHeader: "bytes=0-1", range: 0..<2)
        // No release is ever issued: the second half of the block stays on the wire.
        let bytes = try await fixture.fetcher.read(reader)
        #expect(bytes == fixture.payload.subdata(in: 0..<2))
        let end = try await fixture.fetcher.read(reader)
        #expect(end == nil)
        await fixture.fetcher.endReader(reader)
    }

    @Test func aBlockFailingAfterTheRequestedBytesArrivedDoesNotFailTheRange() async throws {
        let fixture = try Fixture(failingOffset: 0)
        let reader = await fixture.reader()
        _ = try await fixture.fetcher.open(reader, method: "GET", rangeHeader: "bytes=0-1", range: 0..<2)
        await fixture.wire.waitForFirstChunk(of: 0)
        await fixture.wire.release([0], time: 1)
        let body = try await fixture.collect(reader)
        #expect(body == fixture.payload.subdata(in: 0..<2))
    }

    @Test func aPartialResponseWithoutContentRangePassesThroughUnchanged() async throws {
        let url = try #require(URL(string: "https://media.invalid/plain.mp4"))
        let body = Data((0..<10).map { UInt8($0) })
        let transport = RemoteCacheHTTPTransport { request in
            let response = try #require(HTTPURLResponse(url: url, statusCode: 206, httpVersion: nil,
                headerFields: ["Content-Length": "10", "Content-Type": "video/mp4"]))
            let queue = DataQueue(body)
            return RemoteCacheHTTPExchange(response: response, next: { await queue.take() }, cancel: {})
        }
        let identity = RemoteCacheIdentity.directURL(url, totalLength: nil, validator: nil)
        let store = RemoteByteStore(root: FileManager.default.temporaryDirectory.appendingPathComponent("FlayerFetchTests-\(UUID())"),
                                    blockSize: 8, minimumFreeSpace: 0, now: { Date(timeIntervalSinceReferenceDate: 0) },
                                    freeSpace: { _ in 1_000_000 })
        let fetcher = RemoteRangeFetcher(identity: identity, store: store, clock: { 0 }, transport: transport)
        let reader = await fetcher.beginReader(upstream: RemoteCacheUpstream(url: url), persistent: false)
        let head = try await fetcher.open(reader, method: "GET", rangeHeader: "bytes=0-9", range: nil)
        #expect(head.status == 206)
        #expect(head.contentRange == nil)
        #expect(head.contentLength == 10)
        var received = Data()
        while let bytes = try await fetcher.read(reader) { received.append(bytes) }
        await fetcher.endReader(reader)
        #expect(received == body)
    }

    private actor DataQueue {
        private var pending: Data?
        init(_ data: Data) { pending = data }
        func take() -> Data? {
            defer { pending = nil }
            return pending
        }
    }

    private actor RequestRecorder {
        private var requests: [URLRequest] = []
        func add(_ request: URLRequest) { requests.append(request) }
        func count() -> Int { requests.count }
    }

    private struct Fixture: Sendable {
        let payload: Data
        let upstream: RemoteCacheUpstream
        let fetcher: RemoteRangeFetcher
        let wire: ScriptedWire

        init(rejectingOffset: Int? = nil, failingOffset: Int? = nil, identity override: RemoteCacheIdentity? = nil,
             retryDelays: [Duration] = RemoteRangeFetcher.defaultRetryDelays,
             graceDuration: Duration = RemoteRangeFetcher.defaultGraceDuration,
             timerSleep: @escaping RemoteRangeFetcher.Sleeper = { try await Task.sleep(for: $0) }) throws {
            var seed: UInt64 = 0xb27a26f1
            let bytes = Data((0..<64).map { _ -> UInt8 in
                seed = (seed &* 6_364_136_223_846_793_005) &+ 1
                return UInt8(truncatingIfNeeded: seed >> 32)
            })
            payload = bytes
            let url = try #require(URL(string: "https://media.invalid/sample.mp4"))
            upstream = RemoteCacheUpstream(url: url)
            let clock = TestClock()
            let wire = ScriptedWire(payload: bytes, clock: clock, rejectingOffset: rejectingOffset, failingOffset: failingOffset)
            self.wire = wire
            let identity = override ?? RemoteCacheIdentity.directURL(url, totalLength: 64, validator: .etag("\"fixture-v1\""))
            let unused = FileManager.default.temporaryDirectory.appendingPathComponent("FlayerFetchTests-\(UUID())")
            let store = RemoteByteStore(root: unused, blockSize: 8, minimumFreeSpace: 0,
                                        now: { Date(timeIntervalSinceReferenceDate: 0) }, freeSpace: { _ in 1_000_000 })
            fetcher = RemoteRangeFetcher(identity: identity, store: store, clock: { clock.read() },
                                         transport: RemoteCacheHTTPTransport { try await wire.send($0) },
                                         graceDuration: graceDuration, retryDelays: retryDelays,
                                         timerSleep: timerSleep)
        }

        func reader() async -> UUID {
            await fetcher.beginReader(upstream: upstream, persistent: false)
        }

        func collect(_ reader: UUID) async throws -> Data {
            do {
                var result = Data()
                while let bytes = try await fetcher.read(reader) { result.append(bytes) }
                await fetcher.endReader(reader)
                return result
            } catch {
                await fetcher.endReader(reader)
                throw error
            }
        }
    }

    private final class TestClock: @unchecked Sendable {
        private let lock = NSLock()
        private var time: TimeInterval = 0

        func read() -> TimeInterval { lock.withLock { time } }
        func set(_ value: TimeInterval) { lock.withLock { time = value } }
    }

    private final class VirtualTimerClock: @unchecked Sendable {
        private struct Entry {
            let id: UUID
            let deadline: TimeInterval
            let continuation: CheckedContinuation<Void, Error>
        }

        private let lock = NSLock()
        private var current: TimeInterval = 0
        private var entries: [Entry] = []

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

        func waitUntilPending(atLeast count: Int) async {
            let deadline = ContinuousClock.now + .seconds(5)
            while lock.withLock({ entries.count }) < count && ContinuousClock.now < deadline {
                await Task.yield()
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

    /// The transport yields its first half-block immediately. The test releases the second
    /// half with an injected clock tick, independent of executor and socket timing.
    private actor ScriptedWire {
        private let payload: Data
        private let clock: TestClock
        private var rejectingOffset: Int?
        private var failingOffset: Int?
        private var failing: Set<Int> = []
        private var offsets: [Int] = []
        private var rangeHeaders: [String] = []
        private var active: Set<Int> = []
        private var maximum = 0
        private var firstChunks: Set<Int> = []
        private var releases: Set<Int> = []
        private var cancellations: Set<Int> = []
        private var progressWaiters: [CheckedContinuation<Void, Never>] = []
        private var bodyWaiters: [Int: CheckedContinuation<Void, Never>] = [:]

        init(payload: Data, clock: TestClock, rejectingOffset: Int?, failingOffset: Int?) {
            self.payload = payload
            self.clock = clock
            self.rejectingOffset = rejectingOffset
            self.failingOffset = failingOffset
        }

        func send(_ request: URLRequest) async throws -> RemoteCacheHTTPExchange {
            let field = try #require(request.value(forHTTPHeaderField: "Range"))
            let bounds = field.dropFirst("bytes=".count).split(separator: "-", omittingEmptySubsequences: false)
            let lo = try #require(bounds.first.flatMap { Int($0) })
            let hi = (bounds.count > 1 && !bounds[1].isEmpty) ? try #require(Int(bounds[1])) : (payload.count - 1)
            let url = try #require(request.url)
            let index = offsets.count
            offsets.append(lo)
            rangeHeaders.append(field)
            active.insert(index)
            maximum = max(maximum, active.count)
            signal()
            if lo == failingOffset {
                // Only the first transfer of this block breaks mid-body.
                failingOffset = nil
                failing.insert(index)
            }
            let status = lo == rejectingOffset ? 429 : 206
            if status == 429 {
                rejectingOffset = nil
                await awaitRelease(index)
                active.remove(index)
            }
            let response = try #require(HTTPURLResponse(url: url, statusCode: status, httpVersion: nil,
                                                        headerFields: ["Content-Length": String(hi - lo + 1),
                                                                       "Content-Range": "bytes \(lo)-\(hi)/64",
                                                                       "ETag": "\"fixture-v1\""]))
            return RemoteCacheHTTPExchange(
                response: response,
                next: { try await self.next(index, range: lo..<(hi + 1)) },
                cancel: { Task { await self.cancel(index) } }
            )
        }

        func starts() -> [Int] { offsets }
        func ranges() -> [String] { rangeHeaders }
        func peak() -> Int { maximum }

        func waitForStarts(_ count: Int) async {
            while offsets.count < count { await changed() }
        }

        func waitForFirstChunk(of index: Int) async {
            while !firstChunks.contains(index) { await changed() }
        }

        func waitForCancellation(of index: Int) async throws {
            while !cancellations.contains(index) {
                try Task.checkCancellation()
                try await changedCancellable()
            }
        }

        func isCancelled(_ index: Int) -> Bool {
            cancellations.contains(index)
        }

        func release(_ indices: [Int], time: TimeInterval) {
            clock.set(time)
            for index in indices {
                releases.insert(index)
                bodyWaiters.removeValue(forKey: index)?.resume()
            }
        }

        private var sentLast: Set<Int> = []

        private func next(_ index: Int, range: Range<Int>) async throws -> Data? {
            if sentLast.contains(index) {
                active.remove(index)
                return nil
            }
            let middle = range.lowerBound + range.count / 2
            if firstChunks.insert(index).inserted {
                signal()
                return payload.subdata(in: range.lowerBound..<middle)
            }
            await awaitRelease(index)
            try Task.checkCancellation()
            if failing.contains(index) {
                active.remove(index)
                throw URLError(.networkConnectionLost)
            }
            sentLast.insert(index)
            return payload.subdata(in: middle..<range.upperBound)
        }

        private func awaitRelease(_ index: Int) async {
            if releases.contains(index) { return }
            await withTaskCancellationHandler {
                await withCheckedContinuation { continuation in
                    if releases.contains(index) || cancellations.contains(index) || Task.isCancelled { continuation.resume() }
                    else { bodyWaiters[index] = continuation }
                }
            } onCancel: {
                Task { await self.cancel(index) }
            }
        }

        private func cancel(_ index: Int) {
            active.remove(index)
            cancellations.insert(index)
            bodyWaiters.removeValue(forKey: index)?.resume()
            signal()
        }

        private var cancellableWaiters: [UUID: CheckedContinuation<Void, Error>] = [:]

        private func changed() async {
            await withCheckedContinuation { progressWaiters.append($0) }
        }

        private func changedCancellable() async throws {
            let id = UUID()
            try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                    if Task.isCancelled { continuation.resume(throwing: CancellationError()) }
                    else { cancellableWaiters[id] = continuation }
                }
            } onCancel: {
                Task { await self.cancelWaiter(id) }
            }
        }

        private func cancelWaiter(_ id: UUID) {
            cancellableWaiters.removeValue(forKey: id)?.resume(throwing: CancellationError())
        }

        private func signal() {
            let waiters = progressWaiters
            progressWaiters.removeAll()
            for waiter in waiters { waiter.resume() }
            let cWaiters = Array(cancellableWaiters.values)
            cancellableWaiters.removeAll()
            for waiter in cWaiters { waiter.resume() }
        }
    }
}
