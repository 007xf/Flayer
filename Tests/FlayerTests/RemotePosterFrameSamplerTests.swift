import Foundation
import Network
import Testing
@testable import Flayer

struct RemotePosterFrameSamplerTests {
    @Test func toolsReceiveOnlyTheLoopbackAddressAndNoCredentials() throws {
        let source = fixtureSource()
        let request = RemotePosterByteSource.request(for: source, start: 128, count: 256)
        let header = try #require(request.value(forHTTPHeaderField: "Authorization"))
        let cookie = try #require(request.value(forHTTPHeaderField: "Cookie"))
        #expect(request.url == source.url)
        #expect(request.value(forHTTPHeaderField: "Range") == "bytes=128-383")
        #expect(request.value(forHTTPHeaderField: "Accept-Encoding") == "identity")
        let bytes = try #require(RemotePosterByteSource(source: source))
        let relay = try #require(RemotePosterRelay(bytes: bytes))
        let otherRelay = try #require(RemotePosterRelay(bytes: bytes))
        let address = relay.address(port: 54321)
        let url = try #require(URL(string: address))
        let path = url.path.split(separator: "/")
        let token = try #require(path.first)
        #expect(path.count == 2 && path.last == "media")
        #expect(token.utf8.count == 32 && token.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) })
        #expect(address == "http://127.0.0.1:54321/\(token)/media")
        #expect(otherRelay.address(port: 54321) != address)
        let probe = PosterFrameSampler.remoteProbeArguments(address: address)
        let frame = PosterFrameSampler.remoteFrameArguments(address: address, seconds: 4, info: PosterVideoInfo())
        let singleThreadFrame = PosterFrameSampler.remoteFrameArguments(address: address, seconds: 4, info: PosterVideoInfo(),
                                                                        singleDecoderThread: true)
        for arguments in [probe, frame, singleThreadFrame] {
            let input = try #require(arguments.firstIndex(of: "-i"))
            #expect(arguments[input + 1] == address)
            #expect(arguments.filter { $0.contains("://") } == [address])
            #expect(!arguments.contains { $0.contains(header) || $0.contains(cookie) || $0.contains("fake-signature") })
            #expect(!arguments.contains("-headers"))
            #expect(!arguments.contains("-cookies"))
        }
        #expect(!frame.contains("-threads"))
        let threadsIdx = try #require(singleThreadFrame.firstIndex(of: "-threads"))
        let inputIdx = try #require(singleThreadFrame.firstIndex(of: "-i"))
        #expect(threadsIdx < inputIdx && singleThreadFrame[threadsIdx + 1] == "1")
    }

    @Test func remoteReadBudgetScalesAtOneGiBBoundary() {
        #expect(RemotePosterReadBudget.forFileSize(nil) == RemotePosterReadBudget(byteLimit: 12 * 1024 * 1024, requestLimit: 24))
        #expect(RemotePosterReadBudget.forFileSize(900_000_000) == .standard)
        #expect(RemotePosterReadBudget.forFileSize((1 << 30) - 1) == .standard)
        #expect(RemotePosterReadBudget.forFileSize(1 << 30) == RemotePosterReadBudget(byteLimit: 24 * 1024 * 1024, requestLimit: 48))
        #expect(RemotePosterReadBudget.forFileSize(1_610_612_736) == .large)
    }

    @Test func boundedAppSideRangesReuseBytesAndExhaustTheSharedBudget() async throws {
        let transport = RangeTransport()
        let source = try #require(RemotePosterByteSource(source: fixtureSource(), chunkSize: 4, byteLimit: 8,
                                                       transfer: { try await transport.fetch($0, limit: $1) }))
        #expect(await source.read(at: 0)?.data == Data([0, 1, 2, 3]))
        #expect(await source.read(at: 3)?.start == 0)
        #expect(await source.read(at: 6)?.data == Data([4, 5, 6, 7]))
        #expect(await source.read(at: 8) == nil)
        #expect(await source.lastFailure == "drive byte budget exhausted")
        #expect(await transport.ranges == ["bytes=0-3", "bytes=4-7"])
    }

    @Test func invalidRangeDoesNotBecomeVideoBytesOrRefundTheBudget() async throws {
        let transport = RangeTransport(wrongOffset: true)
        let source = try #require(RemotePosterByteSource(source: fixtureSource(), chunkSize: 4, byteLimit: 4,
                                                       transfer: { try await transport.fetch($0, limit: $1) }))
        #expect(await source.read(at: 0) == nil)
        #expect(await source.lastFailure == "drive byte range unavailable")
        #expect(await source.read(at: 4) == nil)
        #expect(await source.lastFailure == "drive byte budget exhausted")
        #expect(await transport.ranges == ["bytes=0-3"])
    }

    @Test func relayAcceptsOnlyTheSingleMediaRouteAndByteRange() throws {
        let bytes = try #require(RemotePosterByteSource(source: fixtureSource()))
        let relay = try #require(RemotePosterRelay(bytes: bytes))
        let port: UInt16 = 54321
        let url = try #require(URL(string: relay.address(port: port)))
        let get = "GET \(url.path) HTTP/1.1\r\nHost: 127.0.0.1:\(port)"
        #expect(relay.parse("\(get)\r\nRange: bytes=128-", port: port)
                == .init(start: 128, end: nil))
        #expect(relay.parse("\(get)\r\nrAnGe: bytes=128-512", port: port)
                == .init(start: 128, end: 512))
        #expect(relay.parse("GET \(url.path) HTTP/1.0\r\nhOsT: 127.0.0.1:\(port)", port: port) == .init(start: 0, end: nil))
        #expect(relay.parse("\(get)\r\nRange: bytes=0-7,8-9", port: port) == nil)
        #expect(relay.parse("\(get)\r\nRange: bytes=0-7\r\nRange: bytes=8-9", port: port) == nil)
        #expect(relay.parse("POST \(url.path) HTTP/1.1\r\nHost: 127.0.0.1:\(port)", port: port) == nil)
        #expect(relay.parse("GET /elsewhere HTTP/1.1\r\nHost: 127.0.0.1:\(port)", port: port) == nil)
        #expect(relay.parse("GET /media HTTP/1.1\r\nHost: 127.0.0.1:\(port)", port: port) == nil)
        let wrongPath = "/" + (url.path.hasPrefix("/0") ? "1" : "0") + String(url.path.dropFirst(2))
        #expect(relay.parse("GET \(wrongPath) HTTP/1.1\r\nHost: 127.0.0.1:\(port)", port: port) == nil)
        #expect(relay.parse("GET \(url.path)?extra=1 HTTP/1.1\r\nHost: 127.0.0.1:\(port)", port: port) == nil)
        #expect(relay.parse("GET http://127.0.0.1:\(port)\(url.path) HTTP/1.1\r\nHost: 127.0.0.1:\(port)", port: port) == nil)
        #expect(relay.parse("GET \(url.path) HTTP/1.1", port: port) == nil)
        #expect(relay.parse("GET \(url.path) HTTP/1.0", port: port) == nil)
        #expect(relay.parse("GET \(url.path) HTTP/1.1\r\nHost: localhost:\(port)", port: port) == nil)
        #expect(relay.parse("GET \(url.path) HTTP/1.1\r\nHost: 127.0.0.1:\(port + 1)", port: port) == nil)
        #expect(relay.parse("\(get)\r\nHost: 127.0.0.1:\(port)", port: port) == nil)
    }

    @Test(.timeLimit(.minutes(1)))
    func rejectedRequestsGetNoBytesAndLeaveAllRelayRequestsAvailable() async throws {
        let transport = RangeTransport()
        let source = try #require(RemotePosterByteSource(source: fixtureSource(), chunkSize: 4, byteLimit: 8,
                                                       transfer: { try await transport.fetch($0, limit: $1) }))
        let relay = try #require(RemotePosterRelay(bytes: source))
        let port = try #require(await relay.start())
        let endpoint = try #require(NWEndpoint.Port(rawValue: port))
        let url = try #require(URL(string: relay.address(port: port)))
        let queue = DispatchQueue(label: "Flayer.Tests.RemotePosterRejectedClients")
        let replacement = url.path.hasPrefix("/0") ? "1" : "0"
        let wrongPath = "/" + replacement + String(url.path.dropFirst(2))
        let host = "127.0.0.1:\(port)"
        let rejected = ["GET \(wrongPath) HTTP/1.1\r\nHost: \(host)",
                        "GET /media HTTP/1.1\r\nHost: \(host)",
                        "GET \(url.path) HTTP/1.1\r\nHost: localhost:\(port)",
                        "GET \(url.path) HTTP/1.1",
                        "POST \(url.path) HTTP/1.1\r\nHost: \(host)",
                        "unparseable"]
        for index in 0..<36 {
            let connection = try await RemoteCacheWiringTests.connectLoopbackClient(port: endpoint, on: queue)
            defer { connection.cancel() }
            let request = rejected[index % rejected.count] + "\r\n\r\n"
            try await RemoteCacheWiringTests.sendBytes(Data(request.utf8), on: connection)
            let wire = try await Self.receiveWire(on: connection)
            #expect(wire.isEmpty, "Rejected request \(index) received a response")
        }
        #expect(await transport.ranges.isEmpty)
        for _ in 0..<32 {
            let response = try await RemoteCacheWiringTests.read(url, range: "bytes=0-3")
            #expect(response.status == 206)
            #expect(response.body == Data([0, 1, 2, 3]))
        }
        let overBudget = try await RemoteCacheWiringTests.connectLoopbackClient(port: endpoint, on: queue)
        defer { overBudget.cancel() }
        let wire = try await Self.receiveWire(on: overBudget)
        #expect(wire.isEmpty)
        #expect(await transport.ranges == ["bytes=0-3"])
        await relay.stop()
    }

    @Test(.timeLimit(.minutes(1)))
    func incompleteHeadersReleaseAllFourClientSlots() async throws {
        let transport = RangeTransport()
        let source = try #require(RemotePosterByteSource(source: fixtureSource(), chunkSize: 4, byteLimit: 8,
                                                       transfer: { try await transport.fetch($0, limit: $1) }))
        let relay = try #require(RemotePosterRelay(bytes: source))
        let port = try #require(await relay.start())
        let endpoint = try #require(NWEndpoint.Port(rawValue: port))
        let url = try #require(URL(string: relay.address(port: port)))
        let queue = DispatchQueue(label: "Flayer.Tests.RemotePosterIdleClients")
        var idle: [NWConnection] = []
        defer { idle.forEach { $0.cancel() } }

        // Open the oldest idle socket first and wait until accepted so eviction targets it deterministically.
        let oldest = try await RemoteCacheWiringTests.connectLoopbackClient(port: endpoint, on: queue)
        idle.append(oldest)
        try await Self.waitUntil { await relay.clientCounts() == (1, 0) }
        try await RemoteCacheWiringTests.sendBytes(Data("GET ".utf8), on: oldest)
        for index in 2...4 {
            idle.append(try await RemoteCacheWiringTests.connectLoopbackClient(port: endpoint, on: queue))
            try await Self.waitUntil { await relay.clientCounts() == (index, 0) }
        }
        #expect(await transport.ranges.isEmpty)

        // While all 4 slots hold unparsed idle sockets, a 5th valid client must immediately evict
        // the oldest unparsed socket instead of being starved.
        let oldestClosed = Task { try await Self.receiveWire(on: oldest) }
        let immediateResponse = try await RemoteCacheWiringTests.read(url, range: "bytes=0-3")
        #expect(immediateResponse.status == 206)
        #expect(immediateResponse.body == Data([0, 1, 2, 3]))
        let evictedWire = try await oldestClosed.value
        #expect(evictedWire.isEmpty, "Evicted oldest idle socket must receive zero bytes")

        // The remaining 3 idle sockets must expire by the 2 s header deadline (bounded by a 15 s CI guard).
        let remaining = Array(idle.dropFirst())
        try await withThrowingTaskGroup(of: Data.self) { group in
            for connection in remaining { group.addTask { try await Self.receiveWire(on: connection) } }
            group.addTask {
                try await Task.sleep(for: .seconds(15))
                throw URLError(.timedOut)
            }
            defer { group.cancelAll() }
            for _ in remaining {
                let wire = try await group.next()
                #expect(wire?.isEmpty == true)
            }
        }
        try await Self.waitUntil { await relay.clientCounts() == (0, 0) }
        let afterDeadline = try await RemoteCacheWiringTests.read(url, range: "bytes=0-3")
        #expect(afterDeadline.status == 206)
        #expect(afterDeadline.body == Data([0, 1, 2, 3]))
        await relay.stop()
    }

    @Test(.timeLimit(.minutes(1)))
    func fourActiveClientsCapFifthConnectionUntilOneFinishes() async throws {
        let transport = RangeTransport(gated: true)
        let source = try #require(RemotePosterByteSource(source: fixtureSource(), chunkSize: 4, byteLimit: 8,
                                                       transfer: { try await transport.fetch($0, limit: $1) }))
        let relay = try #require(RemotePosterRelay(bytes: source))
        let port = try #require(await relay.start())
        let endpoint = try #require(NWEndpoint.Port(rawValue: port))
        let url = try #require(URL(string: relay.address(port: port)))
        let queue = DispatchQueue(label: "Flayer.Tests.RemotePosterActiveCap")

        // Fill all 4 client slots with parsed, active serving requests suspended on the gated upstream fetch.
        var activeReads: [Task<RemoteCacheWiringTests.Response, Error>] = []
        for _ in 0..<4 {
            activeReads.append(Task { try await RemoteCacheWiringTests.read(url, range: "bytes=0-3") })
        }
        try await Self.waitUntil { await relay.clientCounts() == (4, 4) }

        // With all 4 slots actively serving, a 5th connection must be refused immediately with 0 bytes.
        let fifth = try await RemoteCacheWiringTests.connectLoopbackClient(port: endpoint, on: queue)
        defer { fifth.cancel() }
        let fifthWire = try await Self.receiveWire(on: fifth)
        #expect(fifthWire.isEmpty, "5th connection must be refused when all 4 slots hold active serving requests")
        #expect(await relay.clientCounts() == (4, 4))

        // Release the gated upstream fetch: all 4 active clients complete cleanly and free their slots.
        await transport.releaseGate()
        for task in activeReads {
            let response = try await task.value
            #expect(response.status == 206)
            #expect(response.body == Data([0, 1, 2, 3]))
        }
        try await Self.waitUntil { await relay.clientCounts() == (0, 0) }
        let followUp = try await RemoteCacheWiringTests.read(url, range: "bytes=0-3")
        #expect(followUp.status == 206)
        #expect(followUp.body == Data([0, 1, 2, 3]))
        await relay.stop()
    }

    private static func waitUntil(_ condition: @Sendable () async -> Bool) async throws {
        for _ in 0..<3_000 {
            if await condition() { return }
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
        if await condition() { return }
        throw URLError(.timedOut)
    }

    private static func receiveWire(on connection: NWConnection) async throws -> Data {
        var wire = Data()
        while true {
            let (data, finished) = try await RemoteCacheWiringTests.receiveChunk(on: connection)
            if let data { wire.append(data) }
            if finished { return wire }
        }
    }

    /// A start whose task is cancelled before the relay's queue has run the start block answers nil at once: the cancellation
    /// handler runs first and finds no continuation, so the start block itself has to see that the relay was stopped.
    @Test(.timeLimit(.minutes(1)))
    func relayStartedInACancelledTaskAnswersNilAndStops() async throws {
        let transport = RangeTransport()
        let source = try #require(RemotePosterByteSource(source: fixtureSource(), chunkSize: 4, byteLimit: 8,
                                                       transfer: { try await transport.fetch($0, limit: $1) }))
        let relay = try #require(RemotePosterRelay(bytes: source))
        // A start that never answers cannot be cancelled from outside, so the answer races a watchdog: without the stopped mark
        // in the cancellation handler this test fails after the watchdog instead of hanging the run.
        let (answers, answer) = AsyncStream<StartAnswer>.makeStream()
        Task {
            withUnsafeCurrentTask { $0?.cancel() }
            answer.yield(.answered(await relay.start()))
        }
        let watchdog = Task {
            try? await Task.sleep(for: .seconds(5))
            answer.yield(.noAnswer)
        }
        let first = await answers.first { _ in true }
        watchdog.cancel()
        #expect(first == .answered(nil))
        await relay.stop()
    }

    private enum StartAnswer: Equatable { case answered(UInt16?), noAnswer }

    @Test(.timeLimit(.minutes(1)))
    func relayStartsOnALoopbackPortAndRefusesAStartAfterStop() async throws {
        let transport = RangeTransport()
        let source = try #require(RemotePosterByteSource(source: fixtureSource(), chunkSize: 4, byteLimit: 8,
                                                       transfer: { try await transport.fetch($0, limit: $1) }))
        let relay = try #require(RemotePosterRelay(bytes: source))
        let port = try #require(await relay.start())
        #expect(port > 0)
        await relay.stop()
        #expect(await relay.start() == nil)
    }

    private func fixtureSource() -> MediaSource {
        var source = MediaSource(url: URL(string: "https://drive.example.invalid/media?sig=fake-signature")!, kind: .url)
        source.headers = ["Authorization": "Bearer fixture", "Cookie": "fixture=1", "Range": "bytes=0-"]
        return source
    }

    private actor RangeTransport {
        private(set) var ranges: [String] = []
        let wrongOffset: Bool
        private var gated: Bool
        private var waiters: [CheckedContinuation<Void, Never>] = []

        init(wrongOffset: Bool = false, gated: Bool = false) {
            self.wrongOffset = wrongOffset
            self.gated = gated
        }

        func releaseGate() {
            gated = false
            let pending = waiters
            waiters.removeAll()
            for waiter in pending { waiter.resume() }
        }

        func fetch(_ request: URLRequest, limit: Int) async throws -> BoundedHTTPTransfer.Response {
            let range = try #require(request.value(forHTTPHeaderField: "Range"))
            ranges.append(range)
            if gated {
                await withCheckedContinuation { continuation in
                    if gated { waiters.append(continuation) }
                    else { continuation.resume() }
                }
            }
            let start = try #require(range == "bytes=0-3" ? 0 : (range == "bytes=4-7" ? 4 : nil))
            let returnedStart = wrongOffset ? start + 1 : start
            let response = try #require(HTTPURLResponse(url: request.url!, statusCode: 206, httpVersion: nil,
                                                       headerFields: ["Content-Range": "bytes \(returnedStart)-\(returnedStart + 3)/16"]))
            #expect(limit == 4)
            let bytes = Data((start..<(start + limit)).map(UInt8.init))
            return BoundedHTTPTransfer.Response(http: response, data: bytes, sha256: "", byteCount: bytes.count)
        }
    }
}
