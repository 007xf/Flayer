import Darwin
import Dispatch
import Foundation
import os
import Testing
@testable import Flayer

/// A raw BSD-socket HTTP server for the transport's lock-order tests: it answers one GET per connection
/// with the head and the first `prefix` bytes of a `total`-byte body, then parks the connection until the
/// test ends it (clean end, early close, or a TCP reset) at a moment the test chooses.
private final class ParkingServer: @unchecked Sendable {
    enum Ending: Sendable, CaseIterable { case clean, truncated, reset }

    let total: Int
    private let prefix: Int
    private let sendHead: Bool
    private let listenFD: Int32
    let port: UInt16
    private let lock = NSLock()
    private var parked: [Int32] = []
    private var stopped = false

    /// Body byte `i` is `i % 251`, so a reader can check content and order.
    static func pattern(_ range: Range<Int>) -> Data { Data(range.map { UInt8($0 % 251) }) }

    init(total: Int, prefix: Int, sendHead: Bool = true) throws {
        self.total = total
        self.prefix = prefix
        self.sendHead = sendHead
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { throw POSIXError(.EIO) }
        // The cache refuses connections to macOS's ephemeral port range, so bind inside 20000..<49000 (the range the
        // other loopback fixtures use), starting at a per-process offset and moving on when a port is taken.
        let start = 20_000 + Int(UInt32(truncatingIfNeeded: getpid()) &* 37 % 20_000) + Int.random(in: 0..<2_000)
        var chosen: UInt16 = 0
        let fixed = SyntheticFixturePorts.fixedTransportPorts
        for attempt in 0..<(fixed ? 64 : 400) {
            let candidate = fixed ? UInt16(24_360 + attempt) : UInt16(20_000 + (start - 20_000 + attempt * 7) % 28_000)
            var address = sockaddr_in()
            address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
            address.sin_family = sa_family_t(AF_INET)
            address.sin_port = candidate.bigEndian
            address.sin_addr = in_addr(s_addr: inet_addr("127.0.0.1"))
            let bound = withUnsafePointer(to: &address) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
            }
            if bound == 0 { chosen = candidate; break }
        }
        guard chosen != 0, listen(fd, 64) == 0 else { close(fd); throw POSIXError(.EADDRINUSE) }
        port = chosen
        listenFD = fd
        let flags = fcntl(fd, F_GETFL)
        _ = fcntl(fd, F_SETFL, flags | O_NONBLOCK)
        let thread = Thread { [self] in acceptLoop() }
        thread.start()
    }

    var url: URL { URL(string: "http://127.0.0.1:\(port)/body")! }

    func stop() {
        let open: [Int32] = lock.withLock {
            stopped = true
            let all = parked
            parked = []
            return all
        }
        for fd in open { close(fd) }
    }

    private var isStopped: Bool { lock.withLock { stopped } }

    private func acceptLoop() {
        while !isStopped {
            var poller = pollfd(fd: listenFD, events: Int16(POLLIN), revents: 0)
            guard poll(&poller, 1, 50) > 0 else { continue }
            let connection = accept(listenFD, nil, nil)
            if connection < 0 { continue }
            // Darwin hands the listener's O_NONBLOCK on to the accepted socket; the handler thread wants blocking reads.
            _ = fcntl(connection, F_SETFL, fcntl(connection, F_GETFL) & ~O_NONBLOCK)
            var yes: Int32 = 1
            setsockopt(connection, SOL_SOCKET, SO_NOSIGPIPE, &yes, socklen_t(MemoryLayout<Int32>.size))
            let handler = Thread { [self] in serve(connection) }
            handler.start()
        }
        close(listenFD)
    }

    private func serve(_ fd: Int32) {
        var timeout = timeval(tv_sec: 5, tv_usec: 0)
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
        var request = Data()
        var byte = [UInt8](repeating: 0, count: 2048)
        while !request.suffix(4).elementsEqual([13, 10, 13, 10]) {
            let count = recv(fd, &byte, byte.count, 0)
            if count <= 0 { close(fd); return }
            request.append(contentsOf: byte[0..<count])
        }
        if sendHead {
            let head = "HTTP/1.1 200 OK\r\nContent-Type: application/octet-stream\r\nContent-Length: \(total)\r\nConnection: close\r\n\r\n"
            var payload = Data(head.utf8)
            payload.append(Self.pattern(0..<prefix))
            guard Self.sendAll(fd, payload) else { close(fd); return }
        }
        let keep: Bool = lock.withLock {
            if stopped { return false }
            parked.append(fd)
            return true
        }
        if !keep { close(fd) }
    }

    private static func sendAll(_ fd: Int32, _ data: Data) -> Bool {
        var offset = 0
        return data.withUnsafeBytes { (raw: UnsafeRawBufferPointer) -> Bool in
            while offset < data.count {
                let sent = send(fd, raw.baseAddress!.advanced(by: offset), data.count - offset, 0)
                if sent <= 0 { return false }
                offset += sent
            }
            return true
        }
    }

    /// Waits (polling, bounded) for the next parked connection.
    func nextConnection(within seconds: Double = 5) async -> Int32? {
        let deadline = ContinuousClock.now + .seconds(seconds)
        while ContinuousClock.now < deadline {
            let fd: Int32? = lock.withLock { parked.isEmpty ? nil : parked.removeFirst() }
            if let fd { return fd }
            try? await Task.sleep(for: .milliseconds(1))
        }
        return nil
    }

    /// Ends one parked connection. Safe to call from any thread.
    func end(_ fd: Int32, _ ending: Ending) {
        switch ending {
        case .clean:
            _ = Self.sendAll(fd, Self.pattern(prefix..<total))
        case .truncated:
            break
        case .reset:
            var linger = linger(l_onoff: 1, l_linger: 0)
            setsockopt(fd, SOL_SOCKET, SO_LINGER, &linger, socklen_t(MemoryLayout<linger>.size))
        }
        close(fd)
    }
}

/// One cross-thread start line: threads spin on `go`, then each waits its own offset and runs its action.
private final class StartLine: @unchecked Sendable {
    private let flag = OSAllocatedUnfairLock(initialState: false)
    func release() { flag.withLock { $0 = true } }
    func wait() {
        let limit = DispatchTime.now().uptimeNanoseconds + 3_000_000_000
        while !flag.withLock({ $0 }) && DispatchTime.now().uptimeNanoseconds < limit {}
    }
    static func spin(nanoseconds: UInt64) {
        let until = DispatchTime.now().uptimeNanoseconds + nanoseconds
        while DispatchTime.now().uptimeNanoseconds < until {}
    }
}

private struct Lcg {
    var state: UInt64
    mutating func next() -> UInt64 {
        state = state &* 6364136223846793005 &+ 1442695040888963407
        return state >> 33
    }
}

@Suite("Remote cache transport lock order", .serialized, .timeLimit(.minutes(5)))
private struct RemoteCacheTransportLockOrderTests {
    /// A reader that opens the URL, reads, and reports when it holds the first chunk (so it is about to park
    /// in `next()`); every outcome is collected, the task itself never throws.
    private final class Reader: @unchecked Sendable {
        let armed = OSAllocatedUnfairLock(initialState: false)
        let outcome = OSAllocatedUnfairLock<String?>(initialState: nil)
        let received = OSAllocatedUnfairLock(initialState: Data())
        var task: Task<Void, Never>!

        init(transport: RemoteCacheHTTPTransport, url: URL) {
            task = Task.detached { [self] in
                do {
                    let exchange = try await transport.open(.init(url: url), method: "GET", range: nil)
                    while let chunk = try await exchange.next() {
                        received.withLock { $0.append(chunk) }
                        armed.withLock { $0 = true }
                    }
                    outcome.withLock { $0 = "end" }
                } catch is CancellationError {
                    outcome.withLock { $0 = "cancelled" }
                } catch {
                    outcome.withLock { $0 = "error" }
                }
            }
        }

        var isArmed: Bool { armed.withLock { $0 } }
        var result: String? { outcome.withLock { $0 } }
    }

    private func waitUntil(seconds: Double = 5, _ condition: @escaping @Sendable () -> Bool) async -> Bool {
        let deadline = ContinuousClock.now + .seconds(seconds)
        while ContinuousClock.now < deadline {
            if condition() { return true }
            try? await Task.sleep(for: .milliseconds(1))
        }
        return condition()
    }

    // MARK: Stress: the end of the response races the cancellation of the reading task

    @Test("An upstream end racing a cancelled reader never deadlocks the delegate queue", arguments: ParkingServer.Ending.allCases)
    func endRacingCancelDoesNotDeadlock(ending: ParkingServer.Ending) async throws {
        let streams = 3 // the per-host connection limit
        let iterations = 300
        let server = try ParkingServer(total: 4096, prefix: 1024)
        defer { server.stop() }
        let transport = RemoteCacheHTTPTransport.live()
        var random = Lcg(state: 0x5EED_0000 &+ UInt64(ending == .clean ? 1 : ending == .truncated ? 2 : 3))
        for iteration in 0..<iterations {
            let readers = (0..<streams).map { _ in Reader(transport: transport, url: server.url) }
            var connections: [Int32] = []
            for _ in 0..<streams {
                guard let fd = await server.nextConnection() else {
                    Issue.record("iteration \(iteration): the server saw no request")
                    return
                }
                connections.append(fd)
            }
            let allArmed = await waitUntil { readers.allSatisfy { $0.isArmed } }
            #expect(allArmed, "iteration \(iteration): a reader never received the first chunk")
            if !allArmed { return }

            // Offsets in -300...+300 microseconds: negative lets the cancel go first, positive the end.
            let line = StartLine()
            for index in 0..<streams {
                let offset = Int(random.next() % 601) - 300
                let reader = readers[index]
                let fd = connections[index]
                let endThread = Thread {
                    line.wait()
                    StartLine.spin(nanoseconds: UInt64(max(0, offset)) * 1_000)
                    server.end(fd, ending)
                }
                let cancelThread = Thread {
                    line.wait()
                    StartLine.spin(nanoseconds: UInt64(max(0, -offset)) * 1_000)
                    reader.task.cancel()
                }
                endThread.start()
                cancelThread.start()
            }
            line.release()

            // The bound is measured without awaiting the stuck work: BoundedWait never awaits it after the deadline.
            let finished = try await BoundedWait.run(seconds: 10) { () -> Bool in
                for reader in readers { await reader.task.value }
                return true
            }
            #expect(finished == true, "iteration \(iteration) (\(ending)): a reader is stuck; the delegate queue or the cancelling thread is deadlocked")
            if finished != true { return }
            #expect(readers.allSatisfy { $0.result != nil })
        }
    }

    // MARK: Exactly-once paths, driven through the loopback server

    private func exchange(_ server: ParkingServer, _ transport: RemoteCacheHTTPTransport) async throws -> RemoteCacheHTTPExchange {
        try await transport.open(.init(url: server.url), method: "GET", range: nil)
    }

    @Test("Normal end: every byte arrives once, in order, then the end repeats as nil")
    func normalEndIsOrderedAndSticky() async throws {
        let total = 600 * 1024 // above the 256 KiB buffer threshold, so the suspend and resume paths run too
        let server = try ParkingServer(total: total, prefix: 1024)
        defer { server.stop() }
        let transport = RemoteCacheHTTPTransport.live()
        let result = try await BoundedWait.run(seconds: 20) { () -> (Data, Data?, Data?) in
            let exchange = try await transport.open(.init(url: server.url), method: "GET", range: nil)
            guard let fd = await server.nextConnection() else { return (Data(), Data([1]), nil) }
            Task.detached { server.end(fd, .clean) }
            var body = Data()
            while let chunk = try await exchange.next() { body.append(chunk) }
            return (body, try await exchange.next(), try await exchange.next())
        }
        let value = try #require(result, "the read did not finish in time")
        #expect(value.0 == ParkingServer.pattern(0..<total))
        #expect(value.1 == nil && value.2 == nil)
    }

    @Test("An early close is delivered as an error and repeats as the same error")
    func errorEndIsSticky() async throws {
        // Both endings come after the first 1024 body bytes, so the four-byte prefix check is satisfied and the
        // transport classifies the lost connection: -1005 (network connection lost) maps to `.upstream`.
        for ending in [ParkingServer.Ending.truncated, .reset] {
            let server = try ParkingServer(total: 4096, prefix: 1024)
            defer { server.stop() }
            let transport = RemoteCacheHTTPTransport.live()
            let result = try await BoundedWait.run(seconds: 20) { () -> [String] in
                let exchange = try await transport.open(.init(url: server.url), method: "GET", range: nil)
                guard let fd = await server.nextConnection() else { return ["no connection"] }
                var seen: [String] = []
                if let first = try await exchange.next() { seen.append("data \(first.count)") }
                Task.detached { server.end(fd, ending) }
                for _ in 0..<3 {
                    do {
                        if let more = try await exchange.next() { seen.append("data \(more.count)") } else { seen.append("end") }
                    } catch is CancellationError { seen.append("cancelled") }
                    catch let error as RemoteCacheFetchError { seen.append("fetch error \(error)") }
                    catch { seen.append("other error \(error)") }
                }
                return seen
            }
            let seen = try #require(result, "\(ending): the read did not finish in time")
            #expect(seen == ["data 1024", "fetch error upstream", "fetch error upstream", "fetch error upstream"],
                    "\(ending): \(seen)")
        }
    }

    @Test("A request cancelled before the exchange starts is cancelled at once and frees its host slot")
    func cancelBeforeStart() async throws {
        let server = try ParkingServer(total: 4096, prefix: 1024)
        defer { server.stop() }
        let transport = RemoteCacheHTTPTransport.live()
        // More cancelled requests than the host limit (3): a leaked slot would block the later ones.
        for round in 0..<5 {
            // The authorizer runs after the host slot was taken and before the request is sent; cancelling the
            // request handle there makes `send()` cancel the body before `start()` resumes the task.
            let handle = RemoteCacheRequestHandle(kind: .background)
            let upstream = RemoteCacheUpstream(url: server.url) { _ in handle.cancel(); return nil }
            let outcome = try await BoundedWait.run(seconds: 10) { () -> String in
                do {
                    _ = try await transport.open(upstream, method: "GET", range: nil, requestHandle: handle)
                    return "opened"
                } catch is CancellationError {
                    return "cancelled"
                } catch {
                    return "error \(error)"
                }
            }
            #expect(outcome == "cancelled", "round \(round): \(outcome ?? "no result")")
        }
        let reader = Reader(transport: transport, url: server.url)
        let fd = try #require(await server.nextConnection(), "the request after the cancelled ones never arrived")
        server.end(fd, .clean)
        let finished = try await BoundedWait.run(seconds: 10) { await reader.task.value; return true }
        #expect(finished == true && reader.result == "end", "a leaked host slot would stall this read")
    }

    @Test("A suspend that slips in while a cancel is running cannot leave the cancelled task suspended")
    func cancelRacingLateSuspendFreesTheSlot() async throws {
        let server = try ParkingServer(total: 4096, prefix: 1024)
        defer { server.stop() }
        let armed = OSAllocatedUnfairLock(initialState: false)
        let seamCalls = OSAllocatedUnfairLock(initialState: 0)
        // Runs inside the first cancel, right after it decided; the old two-block cancel() had released the lock
        // for the suspension flags there but not yet stored the result, so this suspend went through.
        let transport = RemoteCacheHTTPTransport.live(afterCancelDecisionForTesting: { setSuspended in
            guard armed.withLock({ let was = $0; $0 = false; return was }) else { return }
            seamCalls.withLock { $0 += 1 }
            setSuspended(true)
        })
        let limit = RemoteCacheHostScheduler.connectionLimit
        var held: [RemoteCacheHTTPExchange] = []
        for _ in 0..<limit { held.append(try await exchange(server, transport)) }
        #expect(held.count == limit)
        armed.withLock { $0 = true }
        held[0].cancel()
        #expect(seamCalls.withLock { $0 } == 1)
        // All slots of the host were taken; a further request gets through only when the cancelled one released its.
        let further = try await BoundedWait.run(seconds: 5) { () -> Bool in
            let extra = try await transport.open(.init(url: server.url), method: "GET", range: nil)
            extra.cancel()
            return true
        }
        #expect(further == true, "the cancelled request never released its host slot (its task stayed suspended)")
        for other in held.dropFirst() { other.cancel() }
    }

    @Test("Cancelling a task that waits for body bytes ends it with CancellationError")
    func cancelDuringBodyWait() async throws {
        let server = try ParkingServer(total: 4096, prefix: 1024)
        defer { server.stop() }
        let reader = Reader(transport: .live(), url: server.url)
        let fd = try #require(await server.nextConnection())
        let armed = await waitUntil { reader.isArmed }
        #expect(armed)
        reader.task.cancel()
        let finished = try await BoundedWait.run(seconds: 10) { await reader.task.value; return true }
        #expect(finished == true)
        #expect(reader.result == "cancelled")
        server.end(fd, .truncated)
    }

    @Test("Cancelling while the response head is awaited ends it with CancellationError and frees the host slot")
    func cancelDuringHeaderWait() async throws {
        let silent = try ParkingServer(total: 4096, prefix: 1024, sendHead: false)
        defer { silent.stop() }
        let transport = RemoteCacheHTTPTransport.live()
        // More cancelled requests than the host's connection limit (3): a leaked slot would block the later ones.
        for round in 0..<5 {
            let reader = Reader(transport: transport, url: silent.url)
            let fd = try #require(await silent.nextConnection(), "round \(round): the request never arrived")
            reader.task.cancel()
            let finished = try await BoundedWait.run(seconds: 10) { await reader.task.value; return true }
            #expect(finished == true, "round \(round): the cancelled open did not return")
            #expect(reader.result == "cancelled", "round \(round): \(reader.result ?? "nil")")
            silent.end(fd, .truncated)
        }
        let live = try ParkingServer(total: 2048, prefix: 512)
        defer { live.stop() }
        let reader = Reader(transport: transport, url: live.url)
        let fd = try #require(await live.nextConnection())
        live.end(fd, .clean)
        let finished = try await BoundedWait.run(seconds: 10) { await reader.task.value; return true }
        #expect(finished == true && reader.result == "end", "a leaked host slot would stall this read")
    }

    @Test("Cancel before the first read, a double cancel and a cancel after the end each resolve once")
    func exchangeCancelPaths() async throws {
        let server = try ParkingServer(total: 4096, prefix: 1024)
        defer { server.stop() }
        let transport = RemoteCacheHTTPTransport.live()
        let outcome = try await BoundedWait.run(seconds: 20) { () -> [String] in
            var seen: [String] = []
            func describe(_ exchange: RemoteCacheHTTPExchange) async -> String {
                do { return try await exchange.next().map { "data \($0.count)" } ?? "end" }
                catch is CancellationError { return "cancelled" } catch { return "error" }
            }
            // Cancel before any read, twice: next() replays the cancellation.
            let first = try await transport.open(.init(url: server.url), method: "GET", range: nil)
            let fd1 = try #require(await server.nextConnection())
            first.cancel()
            first.cancel()
            // Bytes that arrived before the cancel are still handed out once; then the cancellation, twice.
            var step = await describe(first)
            while step.hasPrefix("data") { step = await describe(first) }
            seen.append(step)
            seen.append(await describe(first))
            server.end(fd1, .truncated)
            // Cancel after the end: the end wins and stays nil.
            let second = try await transport.open(.init(url: server.url), method: "GET", range: nil)
            let fd2 = try #require(await server.nextConnection())
            Task.detached { server.end(fd2, .clean) }
            while try await second.next() != nil {}
            second.cancel()
            seen.append(await describe(second))
            return seen
        }
        #expect(try #require(outcome) == ["cancelled", "cancelled", "end"])
    }
}
