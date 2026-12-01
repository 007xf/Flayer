import Foundation
import Network
import Testing
@testable import Flayer

@Suite("Remote cache shared-host priority", .serialized, .timeLimit(.minutes(1)))
struct RemoteCacheHostPriorityTests {
    private static let blockSize = 1024

    @Test func backgroundFetcherStaysAtOneInFlightWithPlayerPresentServesPlayerFirstAndRegainsFullLanes() async throws {
        let bgPayload = RemoteCacheWiringTests.payload(0x1101, count: 10 * Self.blockSize)
        let playerPayload = RemoteCacheWiringTests.payload(0x2202, count: 4 * Self.blockSize)
        let host = GatedLoopbackHost(files: ["/bg.mkv": bgPayload, "/player.mkv": playerPayload],
                                     etags: ["/bg.mkv": "\"bg-v1\"", "/player.mkv": "\"pl-v1\""])
        defer { host.stop() }
        let base = try await host.start()
        let bgURL = base.appendingPathComponent("bg.mkv")
        let playerURL = base.appendingPathComponent("player.mkv")

        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("FlayerHostPriority-\(UUID())", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = RemoteByteStore(root: root, capacity: 1 << 20, blockSize: Int64(Self.blockSize),
                                    minimumFreeSpace: 0, now: { Date(timeIntervalSinceReferenceDate: 0) },
                                    freeSpace: { _ in 1 << 30 })

        // Both fetchers share one live transport (one session pool and one host scheduler).
        let transport = RemoteCacheHTTPTransport.live()
        let bgIdentity = RemoteCacheIdentity.drive(id: "host-priority", path: "/bg.mkv",
                                                   totalLength: Int64(bgPayload.count), validator: .etag("\"bg-v1\""))
        let playerIdentity = RemoteCacheIdentity.drive(id: "host-priority", path: "/player.mkv",
                                                       totalLength: Int64(playerPayload.count), validator: .etag("\"pl-v1\""))
        let bgFetcher = RemoteRangeFetcher(identity: bgIdentity, store: store,
                                           clock: { 0 }, transport: transport)
        let playerFetcher = RemoteRangeFetcher(identity: playerIdentity, store: store,
                                               clock: { 0 }, transport: transport)

        host.setGated(true)
        host.resetMetrics()
        var arrivals = host.arrivals.makeAsyncIterator()

        // Register a player reader on the host BEFORE starting background reads.
        let playerReg = UUID()
        let playerReader = await playerFetcher.beginReader(upstream: RemoteCacheUpstream(url: playerURL),
                                                           priority: .player, persistent: false,
                                                           registrationID: playerReg)

        // Start 3 independent background readers at non-overlapping ranges: with a player registered,
        // only 1 background request may enter the host and the other 2 must park in the host scheduler.
        let bg1Reader = await bgFetcher.beginReader(upstream: RemoteCacheUpstream(url: bgURL),
                                                    priority: .background, persistent: true)
        let bg1Task = Task {
            _ = try await bgFetcher.open(bg1Reader, method: "GET", rangeHeader: "bytes=0-1023", range: 0..<1024)
            return try await Self.collect(bgFetcher, bg1Reader)
        }
        let bgFirst = try #require(await arrivals.next())
        #expect(bgFirst.path == "/bg.mkv")
        #expect(bgFirst.range == "bytes=0-1023")

        let bg2Reader = await bgFetcher.beginReader(upstream: RemoteCacheUpstream(url: bgURL),
                                                    priority: .background, persistent: true)
        let bg2Task = Task {
            _ = try await bgFetcher.open(bg2Reader, method: "GET", rangeHeader: "bytes=2048-3071", range: 2048..<3072)
            return try await Self.collect(bgFetcher, bg2Reader)
        }
        let bg3Reader = await bgFetcher.beginReader(upstream: RemoteCacheUpstream(url: bgURL),
                                                    priority: .background, persistent: true)
        let bg3Task = Task {
            _ = try await bgFetcher.open(bg3Reader, method: "GET", rangeHeader: "bytes=4096-5119", range: 4096..<5120)
            return try await Self.collect(bgFetcher, bg3Reader)
        }
        try await Self.waitUntil { transport.hostWaiterCount(for: bgURL) == 2 }
        #expect(host.inFlight(path: "/bg.mkv") == 1)

        // While bgFirst is held on the host and two more background readers wait in the scheduler,
        // the player demands its first block. It must arrive at the host BEFORE background's next request.
        let playerOpen = Task {
            _ = try await playerFetcher.open(playerReader, method: "GET", rangeHeader: "bytes=0-1023", range: 0..<1024)
            return try await Self.collectWithoutEnding(playerFetcher, playerReader)
        }
        let playerFirst = try #require(await arrivals.next())
        #expect(playerFirst.path == "/player.mkv")
        #expect(playerFirst.range == "bytes=0-1023")
        #expect(host.arrivedPaths == ["/bg.mkv", "/player.mkv"],
                "The player's first request must arrive before the background fetcher's queued requests")
        #expect(host.maxInFlight(path: "/bg.mkv") == 1,
                "Background fetcher must never exceed 1 in-flight request while a player reader is registered")

        // Complete the player's first read while keeping playerReader registered.
        host.release(playerFirst.id)
        #expect(try await playerOpen.value == playerPayload.subdata(in: 0..<1024))

        // Release bgFirst; bg2 takes the single background lane while bg3 stays parked behind the player.
        let bg4Reader = await bgFetcher.beginReader(upstream: RemoteCacheUpstream(url: bgURL),
                                                    priority: .background, persistent: true)
        let bg4Task = Task {
            _ = try await bgFetcher.open(bg4Reader, method: "GET", rangeHeader: "bytes=6144-7167", range: 6144..<7168)
            return try await Self.collect(bgFetcher, bg4Reader)
        }
        try await Self.waitUntil { transport.hostWaiterCount(for: bgURL) == 3 }
        host.release(bgFirst.id)
        #expect(try await bg1Task.value == bgPayload.subdata(in: 0..<1024))

        let bgSecond = try #require(await arrivals.next())
        #expect(bgSecond.path == "/bg.mkv")
        try await Self.waitUntil { transport.hostWaiterCount(for: bgURL) == 2 }
        #expect(host.inFlight(path: "/bg.mkv") == 1)
        #expect(host.maxInFlight(path: "/bg.mkv") == 1,
                "Background fetcher must remain capped at 1 in flight while the player is registered")

        // Ending the player reader enters its 2 s priority grace (Item 5): background stays capped at 1.
        await playerFetcher.endReader(playerReader)
        #expect(transport.hostScheduler?.hasActivePlayer(for: RemoteCacheHostScheduler.originKey(for: playerURL)!) == true)
        #expect(host.inFlight(path: "/bg.mkv") == 1)

        // Unregistering the player route ends the grace immediately: the two parked background requests
        // immediately enter the host, restoring full 3-lane concurrency while bgSecond is still held open.
        await playerFetcher.unregister(playerReg)
        let bgThird = try #require(await arrivals.next())
        let bgFourth = try #require(await arrivals.next())
        #expect(bgThird.path == "/bg.mkv" && bgFourth.path == "/bg.mkv")
        #expect(host.inFlight(path: "/bg.mkv") == 3,
                "Background fetcher must return to 3 concurrent lanes once the player route is unregistered")
        #expect(host.maxInFlight(path: "/bg.mkv") == 3)

        // Let the rest of the background reads finish and verify exact bytes.
        host.setGated(false)
        host.releaseAll()
        #expect(try await bg2Task.value == bgPayload.subdata(in: 2048..<3072))
        #expect(try await bg3Task.value == bgPayload.subdata(in: 4096..<5120))
        #expect(try await bg4Task.value == bgPayload.subdata(in: 6144..<7168))
    }

    @Test func playerTakesFreedSlotAheadOfQueuedBackgroundAndAuthorizesAfterPermit() async throws {
        let bgPayload = RemoteCacheWiringTests.payload(0x3303, count: 6 * Self.blockSize)
        let playerPayload = RemoteCacheWiringTests.payload(0x4404, count: 2 * Self.blockSize)
        let host = GatedLoopbackHost(files: ["/bg.mkv": bgPayload, "/player.mkv": playerPayload],
                                     etags: ["/bg.mkv": "\"bg2-v1\"", "/player.mkv": "\"pl2-v1\""])
        defer { host.stop() }
        let base = try await host.start()
        let bgURL = base.appendingPathComponent("bg.mkv")
        let playerURL = base.appendingPathComponent("player.mkv")
        let origin = try #require(RemoteCacheHostScheduler.originKey(for: playerURL))

        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("FlayerHostPreempt-\(UUID())", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = RemoteByteStore(root: root, capacity: 1 << 20, blockSize: Int64(Self.blockSize),
                                    minimumFreeSpace: 0, now: { Date(timeIntervalSinceReferenceDate: 0) },
                                    freeSpace: { _ in 1 << 30 })
        let transport = RemoteCacheHTTPTransport.live()
        let scheduler = try #require(transport.hostScheduler)
        let bgIdentity = RemoteCacheIdentity.drive(id: "host-preempt", path: "/bg.mkv",
                                                   totalLength: Int64(bgPayload.count), validator: .etag("\"bg2-v1\""))
        let playerIdentity = RemoteCacheIdentity.drive(id: "host-preempt", path: "/player.mkv",
                                                       totalLength: Int64(playerPayload.count), validator: .etag("\"pl2-v1\""))
        let bgFetcher = RemoteRangeFetcher(identity: bgIdentity, store: store, clock: { 0 }, transport: transport)
        let playerFetcher = RemoteRangeFetcher(identity: playerIdentity, store: store, clock: { 0 }, transport: transport)

        host.setGated(true)
        host.resetMetrics()
        var arrivals = host.arrivals.makeAsyncIterator()

        // Hold all 3 host permits with active player permits (non-preemptable under M6) so both the
        // background request and the incoming player request must wait for a freed slot.
        let held1 = try await scheduler.acquire(host: origin, priority: .player)
        let held2 = try await scheduler.acquire(host: origin, priority: .player)
        let held3 = try await scheduler.acquire(host: origin, priority: .player)
        defer { held1.release(); held2.release(); held3.release() }

        // Queue a background request first on the same origin.
        let bgReader = await bgFetcher.beginReader(upstream: RemoteCacheUpstream(url: bgURL),
                                                   priority: .background, persistent: false)
        let bgQueuedTask = Task {
            _ = try await bgFetcher.open(bgReader, method: "GET", rangeHeader: "bytes=0-1023", range: 0..<1024)
            return try await Self.collect(bgFetcher, bgReader)
        }
        try await Self.waitUntil { transport.hostWaiterCount(for: bgURL) == 1 }

        // Now a player arrives while all 3 connections are busy and a background request is already queued.
        // Its authorizer must NOT run until a host permit is actually granted (the line-95 invariant).
        let authState = AuthRevision()
        let playerUpstream = RemoteCacheUpstream(url: playerURL, headers: ["Authorization": "Basic stale"],
                                                 authorize: { _ in authState.authorize() })
        let playerReg = UUID()
        let playerReader = await playerFetcher.beginReader(upstream: playerUpstream,
                                                           priority: .player, persistent: false,
                                                           registrationID: playerReg)
        let playerTask = Task {
            _ = try await playerFetcher.open(playerReader, method: "GET", rangeHeader: "bytes=0-1023", range: 0..<1024)
            return try await Self.collect(playerFetcher, playerReader)
        }
        try await Self.waitUntil { transport.hostWaiterCount(for: playerURL) == 2 }
        #expect(authState.calls == 0, "Authorizer must not run while waiting for a host connection permit")

        // Advance the credential revision while the player is waiting, then free ONE slot.
        authState.setRevision(2)
        held1.release()

        let nextArrival = try #require(await arrivals.next())
        #expect(nextArrival.path == "/player.mkv",
                "The player must take the freed host connection ahead of the earlier-queued background request")
        #expect(nextArrival.authorization == "Basic rev-2",
                "Authorization must run after permit acquisition with the current credential")
        #expect(authState.calls == 1)

        host.setGated(false)
        host.release(nextArrival.id)
        held2.release()
        held3.release()
        host.releaseAll()
        #expect(try await playerTask.value == playerPayload.subdata(in: 0..<1024))
        await playerFetcher.unregister(playerReg)
        #expect(try await bgQueuedTask.value == bgPayload.subdata(in: 0..<1024))
    }

    @Test func hostSchedulerCancellationAndIdempotentReleaseNeverLeakPermits() async throws {
        let scheduler = RemoteCacheHostScheduler()
        let host = "host.example.invalid"
        let p1 = try await scheduler.acquire(host: host, priority: .background)
        let p2 = try await scheduler.acquire(host: host, priority: .background)
        let p3 = try await scheduler.acquire(host: host, priority: .background)

        // Pre-cancelled acquire throws CancellationError immediately without leaking.
        let preCancelled = Task<RemoteCacheHostScheduler.Permit, Error> {
            withUnsafeCurrentTask { $0?.cancel() }
            return try await scheduler.acquire(host: host, priority: .player)
        }
        await #expect(throws: CancellationError.self) { _ = try await preCancelled.value }

        // Parked waiter cancelled while waiting throws CancellationError and is removed.
        let parked = Task<RemoteCacheHostScheduler.Permit, Error> {
            try await scheduler.acquire(host: host, priority: .player)
        }
        try await Self.waitUntil { scheduler.waiterCount(for: host) == 1 }
        parked.cancel()
        await #expect(throws: CancellationError.self) { _ = try await parked.value }
        #expect(scheduler.waiterCount(for: host) == 0)

        // Calling release() multiple times is idempotent and does not corrupt counts.
        p1.release(); p1.release()
        p2.release(); p2.release()
        p3.release(); p3.release()

        // All 3 slots must be cleanly available again.
        let r1 = try await scheduler.acquire(host: host, priority: .background)
        let r2 = try await scheduler.acquire(host: host, priority: .background)
        let r3 = try await scheduler.acquire(host: host, priority: .background)
        r1.release(); r2.release(); r3.release()
    }

    @Test func twoLoopbackServersOnDifferentPortsHaveIndependentHostBudgets() async throws {
        // Verify scheme://host:port origin key normalization (default ports, case, and IPv6 brackets).
        #expect(RemoteCacheHostScheduler.originKey(for: URL(string: "http://127.0.0.1:8686/a")!) == "http://127.0.0.1:8686")
        #expect(RemoteCacheHostScheduler.originKey(for: URL(string: "http://127.0.0.1:5244/a")!) == "http://127.0.0.1:5244")
        #expect(RemoteCacheHostScheduler.originKey(for: URL(string: "http://Example.Invalid/a")!) == "http://example.invalid:80")
        #expect(RemoteCacheHostScheduler.originKey(for: URL(string: "http://example.invalid:80/b")!) == "http://example.invalid:80")
        #expect(RemoteCacheHostScheduler.originKey(for: URL(string: "https://Example.Invalid/a")!) == "https://example.invalid:443")
        #expect(RemoteCacheHostScheduler.originKey(for: URL(string: "https://example.invalid:443/b")!) == "https://example.invalid:443")
        #expect(RemoteCacheHostScheduler.originKey(for: URL(string: "http://[::1]:8686/a")!) == "http://[::1]:8686")
        #expect(RemoteCacheHostScheduler.originKey(for: URL(string: "http://[::1]/a")!) == "http://[::1]:80")
        #expect(RemoteCacheHostScheduler.originKey(for: URL(string: "file:///tmp/a.mkv")!) == nil)

        // Two distinct loopback servers on different ports sharing one live transport (and URLSession pool).
        let playerPayload = RemoteCacheWiringTests.payload(0x5505, count: 2 * Self.blockSize)
        let bgPayload = RemoteCacheWiringTests.payload(0x6606, count: 6 * Self.blockSize)
        let hostA = GatedLoopbackHost(files: ["/player.mkv": playerPayload], etags: ["/player.mkv": "\"plA-v1\""])
        let hostB = GatedLoopbackHost(files: ["/bg.mkv": bgPayload], etags: ["/bg.mkv": "\"bgB-v1\""])
        defer { hostA.stop(); hostB.stop() }
        let baseA = try await hostA.start()
        let baseB = try await hostB.start()
        #expect(baseA.host == baseB.host && baseA.port != baseB.port)
        let playerURL = baseA.appendingPathComponent("player.mkv")
        let bgURL = baseB.appendingPathComponent("bg.mkv")

        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("FlayerOriginBudget-\(UUID())", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = RemoteByteStore(root: root, capacity: 1 << 20, blockSize: Int64(Self.blockSize),
                                    minimumFreeSpace: 0, now: { Date(timeIntervalSinceReferenceDate: 0) },
                                    freeSpace: { _ in 1 << 30 })
        let transport = RemoteCacheHTTPTransport.live()
        let playerIdentity = RemoteCacheIdentity.drive(id: "origin-a", path: "/player.mkv",
                                                       totalLength: Int64(playerPayload.count), validator: .etag("\"plA-v1\""))
        let bgIdentity = RemoteCacheIdentity.drive(id: "origin-b", path: "/bg.mkv",
                                                   totalLength: Int64(bgPayload.count), validator: .etag("\"bgB-v1\""))
        let playerFetcher = RemoteRangeFetcher(identity: playerIdentity, store: store, clock: { 0 }, transport: transport)
        let bgFetcher = RemoteRangeFetcher(identity: bgIdentity, store: store, clock: { 0 }, transport: transport)

        hostA.setGated(true)
        hostB.setGated(true)
        hostA.resetMetrics()
        hostB.resetMetrics()
        var arrivalsA = hostA.arrivals.makeAsyncIterator()
        var arrivalsB = hostB.arrivals.makeAsyncIterator()

        // Register and hold an active .player reader on loopback port A.
        let playerReg = UUID()
        let playerReader = await playerFetcher.beginReader(upstream: RemoteCacheUpstream(url: playerURL),
                                                           priority: .player, persistent: false,
                                                           registrationID: playerReg)
        let playerTask = Task {
            _ = try await playerFetcher.open(playerReader, method: "GET", rangeHeader: "bytes=0-1023", range: 0..<1024)
            return try await Self.collect(playerFetcher, playerReader)
        }
        let playerArrival = try #require(await arrivalsA.next())
        #expect(hostA.inFlight(path: "/player.mkv") == 1)

        // While the player is active on loopback port A, 3 concurrent background readers on loopback port B
        // must still run all 3 concurrent lanes without throttling or parking behind port A.
        let bgReader1 = await bgFetcher.beginReader(upstream: RemoteCacheUpstream(url: bgURL),
                                                    priority: .background, persistent: true)
        let bgReader2 = await bgFetcher.beginReader(upstream: RemoteCacheUpstream(url: bgURL),
                                                    priority: .background, persistent: true)
        let bgReader3 = await bgFetcher.beginReader(upstream: RemoteCacheUpstream(url: bgURL),
                                                    priority: .background, persistent: true)
        let bgTask1 = Task {
            _ = try await bgFetcher.open(bgReader1, method: "GET", rangeHeader: "bytes=0-1023", range: 0..<1024)
            return try await Self.collect(bgFetcher, bgReader1)
        }
        let bgTask2 = Task {
            _ = try await bgFetcher.open(bgReader2, method: "GET", rangeHeader: "bytes=2048-3071", range: 2048..<3072)
            return try await Self.collect(bgFetcher, bgReader2)
        }
        let bgTask3 = Task {
            _ = try await bgFetcher.open(bgReader3, method: "GET", rangeHeader: "bytes=4096-5119", range: 4096..<5120)
            return try await Self.collect(bgFetcher, bgReader3)
        }
        let bg1 = try #require(await arrivalsB.next())
        let bg2 = try #require(await arrivalsB.next())
        let bg3 = try #require(await arrivalsB.next())
        #expect(bg1.path == "/bg.mkv" && bg2.path == "/bg.mkv" && bg3.path == "/bg.mkv")
        #expect(hostB.inFlight(path: "/bg.mkv") == 3,
                "Background fetches on a different loopback port must keep all 3 lanes even with a player active on another port")
        #expect(hostB.maxInFlight(path: "/bg.mkv") == 3)
        #expect(transport.hostWaiterCount(for: bgURL) == 0)
        #expect(hostA.inFlight(path: "/player.mkv") == 1)

        hostA.setGated(false)
        hostB.setGated(false)
        hostA.release(playerArrival.id)
        hostB.releaseAll()
        #expect(try await playerTask.value == playerPayload.subdata(in: 0..<1024))
        await playerFetcher.unregister(playerReg)
        #expect(try await bgTask1.value == bgPayload.subdata(in: 0..<1024))
        #expect(try await bgTask2.value == bgPayload.subdata(in: 2048..<3072))
        #expect(try await bgTask3.value == bgPayload.subdata(in: 4096..<5120))
    }

    private static func collect(_ fetcher: RemoteRangeFetcher, _ reader: UUID) async throws -> Data {
        var result = Data()
        do {
            while let chunk = try await fetcher.read(reader) { result.append(chunk) }
        } catch {
            await fetcher.endReader(reader)
            throw error
        }
        await fetcher.endReader(reader)
        return result
    }

    private static func collectWithoutEnding(_ fetcher: RemoteRangeFetcher, _ reader: UUID) async throws -> Data {
        var result = Data()
        while let chunk = try await fetcher.read(reader) { result.append(chunk) }
        return result
    }

    private static func waitUntil(_ condition: @Sendable () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(10)
        while !condition() {
            if ContinuousClock.now >= deadline { throw URLError(.timedOut) }
            await Task.yield()
        }
    }

    private final class StepClock: @unchecked Sendable {
        private let lock = NSLock()
        private let values: [Double]
        private var index = 0
        init(_ values: [Double]) { self.values = values }
        func next() -> Double {
            lock.withLock {
                defer { index += 1 }
                if index < values.count { return values[index] }
                return (values.last ?? 0) + Double(index - values.count + 1)
            }
        }
    }

    private final class AuthRevision: @unchecked Sendable {
        private let lock = NSLock()
        private var revision = 1
        private var count = 0
        var calls: Int { lock.withLock { count } }
        func setRevision(_ value: Int) { lock.withLock { revision = value } }
        func authorize() -> String {
            lock.withLock {
                count += 1
                return "Basic rev-\(revision)"
            }
        }
    }

    /// Loopback HTTP server that tracks live held requests per path and can gate responses
    /// until released individually by the test.
    private final class GatedLoopbackHost: @unchecked Sendable {
        struct Arrival: Sendable {
            let id: UUID
            let path: String
            let range: String?
            let authorization: String?
        }

        private let files: [String: Data]
        private let etags: [String: String]
        private let queue = DispatchQueue(label: "Flayer.Tests.GatedLoopbackHost")
        private let lock = NSLock()
        private var listener: NWListener?
        private var stopped = false
        private var gated = false
        private var connections: [ObjectIdentifier: NWConnection] = [:]
        private var held: [UUID: (connection: NWConnection, path: String, wire: Data)] = [:]
        private var activeByPath: [String: Int] = [:]
        private var peakByPath: [String: Int] = [:]
        private var log: [String] = []
        private let arrivalStream: (stream: AsyncStream<Arrival>, continuation: AsyncStream<Arrival>.Continuation)

        var arrivals: AsyncStream<Arrival> { arrivalStream.stream }
        var arrivedPaths: [String] { lock.withLock { log } }

        init(files: [String: Data], etags: [String: String]) {
            self.files = files
            self.etags = etags
            self.arrivalStream = AsyncStream.makeStream(of: Arrival.self)
        }

        deinit { stop() }

        func setGated(_ value: Bool) { lock.withLock { gated = value } }

        func resetMetrics() {
            lock.withLock {
                activeByPath.removeAll()
                peakByPath.removeAll()
                log.removeAll()
            }
        }

        func inFlight(path: String) -> Int { lock.withLock { activeByPath[path, default: 0] } }
        func maxInFlight(path: String) -> Int { lock.withLock { peakByPath[path, default: 0] } }

        func start() async throws -> URL {
            let (created, port) = try await RemoteCacheWiringTests.startNonEphemeralListener(on: queue) { [weak self] connection in
                self?.accept(connection)
            }
            let shouldCancel = lock.withLock { () -> Bool in
                if stopped { return true }
                listener = created
                return false
            }
            if shouldCancel { created.cancel(); throw CancellationError() }
            return URL(string: "http://127.0.0.1:\(port)")!
        }

        func stop() {
            let (active, open) = lock.withLock { () -> (NWListener?, [NWConnection]) in
                stopped = true
                let active = listener; listener = nil
                let open = Array(connections.values)
                connections.removeAll()
                held.removeAll()
                return (active, open)
            }
            arrivalStream.continuation.finish()
            active?.cancel()
            open.forEach { $0.cancel() }
        }

        func release(_ id: UUID) {
            let item: (connection: NWConnection, path: String, wire: Data)? = lock.withLock {
                guard let entry = held.removeValue(forKey: id) else { return nil }
                if let current = activeByPath[entry.path], current > 0 {
                    activeByPath[entry.path] = current - 1
                }
                return entry
            }
            guard let item else { return }
            sendAndClose(item.wire, on: item.connection)
        }

        func releaseAll() {
            let items: [(connection: NWConnection, path: String, wire: Data)] = lock.withLock {
                let values = Array(held.values)
                for entry in values {
                    if let current = activeByPath[entry.path], current > 0 {
                        activeByPath[entry.path] = current - 1
                    }
                }
                held.removeAll()
                return values
            }
            for item in items { sendAndClose(item.wire, on: item.connection) }
        }

        private func accept(_ connection: NWConnection) {
            let key = ObjectIdentifier(connection)
            let isStopped = lock.withLock { () -> Bool in
                if stopped { return true }
                connections[key] = connection
                return false
            }
            if isStopped { connection.cancel(); return }
            connection.stateUpdateHandler = { [weak self] state in
                if case .cancelled = state { _ = self?.lock.withLock { self?.connections.removeValue(forKey: key) } }
                else if case .failed = state { _ = self?.lock.withLock { self?.connections.removeValue(forKey: key) } }
            }
            connection.start(queue: queue)
            receive(connection, pending: Data())
        }

        private func receive(_ connection: NWConnection, pending: Data) {
            connection.receive(minimumIncompleteLength: 1, maximumLength: 16 * 1024) { [weak self] chunk, _, end, error in
                guard let self, error == nil else { connection.cancel(); return }
                let data = pending + (chunk ?? Data())
                if let request = LoopbackHTTPServer.parse(data) {
                    self.handle(request, on: connection)
                } else if !end, data.count < 16 * 1024 {
                    self.receive(connection, pending: data)
                } else {
                    connection.cancel()
                }
            }
        }

        private func handle(_ request: LoopbackHTTPServer.Request, on connection: NWConnection) {
            let wire = buildReply(for: request)
            let id = UUID()
            let shouldHold: Bool = lock.withLock {
                log.append(request.path)
                if gated {
                    let current = activeByPath[request.path, default: 0] + 1
                    activeByPath[request.path] = current
                    peakByPath[request.path] = max(peakByPath[request.path, default: 0], current)
                    held[id] = (connection, request.path, wire)
                    return true
                }
                return false
            }
            if shouldHold {
                arrivalStream.continuation.yield(Arrival(id: id, path: request.path,
                                                         range: request.header("range"),
                                                         authorization: request.header("authorization")))
            } else {
                sendAndClose(wire, on: connection)
            }
        }

        private func sendAndClose(_ wire: Data, on connection: NWConnection) {
            connection.send(content: wire, contentContext: .finalMessage, isComplete: true,
                            completion: .contentProcessed { _ in
                connection.cancel()
            })
        }

        private func buildReply(for request: LoopbackHTTPServer.Request) -> Data {
            guard let bytes = files[request.path] else {
                return Data("HTTP/1.1 404 Not Found\r\nContent-Length: 0\r\nConnection: close\r\n\r\n".utf8)
            }
            let etag = etags[request.path] ?? "\"v1\""
            let range = request.header("range").flatMap { LoopbackHTTPServer.byteRange($0, length: bytes.count) }
            let span = range ?? 0..<bytes.count
            let head: String
            if let range, !range.isEmpty {
                head = "HTTP/1.1 206 Partial Content\r\nContent-Range: bytes \(span.lowerBound)-\(span.upperBound - 1)/\(bytes.count)\r\n" +
                    "Content-Length: \(span.count)\r\nAccept-Ranges: bytes\r\nETag: \(etag)\r\nContent-Type: video/x-matroska\r\nConnection: close\r\n\r\n"
            } else {
                head = "HTTP/1.1 200 OK\r\nContent-Length: \(span.count)\r\nAccept-Ranges: bytes\r\nETag: \(etag)\r\nContent-Type: video/x-matroska\r\nConnection: close\r\n\r\n"
            }
            var wire = Data(head.utf8)
            if request.method != "HEAD" { wire.append(bytes.subdata(in: span)) }
            return wire
        }
    }
}
