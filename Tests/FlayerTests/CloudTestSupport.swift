import Foundation
import Network
import os
@testable import Flayer

/// A loopback HTTP server for the cloud tests: 127.0.0.1 only, invented data only. Every request is recorded.
final class CloudStubServer: @unchecked Sendable {
    struct Request: Sendable {
        let method: String
        let target: String
        let path: String
        let query: [String: String]
        let headers: [String: String]   // lowercased names
        let body: Data
        var form: [String: String] { CloudForm.decode(body) }
        var bodyText: String { String(decoding: body, as: UTF8.self) }
    }

    struct Reply: Sendable {
        var status = 200
        var headers: [String: String] = [:]
        var body = Data()
        var delay: TimeInterval = 0
        var beforeSend: (@Sendable () async -> Void)?

        static func json(_ text: String, status: Int = 200, delay: TimeInterval = 0) -> Reply {
            Reply(status: status, headers: ["Content-Type": "application/json"], body: Data(text.utf8), delay: delay)
        }
        static func status(_ status: Int, headers: [String: String] = [:]) -> Reply { Reply(status: status, headers: headers) }
    }

    typealias Handler = @Sendable (Request, Int) -> Reply

    let port: UInt16
    private let listener: NWListener
    private let queue = DispatchQueue(label: "Flayer.CloudStubServer")
    private let state = OSAllocatedUnfairLock(initialState: [Request]())
    private let handler: Handler

    var requests: [Request] { state.withLock { $0 } }
    var address: String { "http://127.0.0.1:\(port)" }

    private init(listener: NWListener, port: UInt16, handler: @escaping Handler) {
        self.listener = listener; self.port = port; self.handler = handler
    }

    static func start(_ handler: @escaping Handler) async throws -> CloudStubServer {
        let parameters = NWParameters.tcp
        #if DEBUG
        let candidate = CloudLoopbackListener.nextFixturePort()
        #else
        let candidate = NWEndpoint.Port.any
        #endif
        parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: candidate)
        let listener = try NWListener(using: parameters)
        let queue = DispatchQueue(label: "Flayer.CloudStubServer.start")
        let box = OSAllocatedUnfairLock(initialState: false)
        let port: UInt16 = try await withCheckedThrowingContinuation { continuation in
            listener.newConnectionHandler = { $0.cancel() }
            listener.stateUpdateHandler = { newState in
                switch newState {
                case .ready:
                    if box.withLock({ let was = $0; $0 = true; return !was }) { continuation.resume(returning: listener.port?.rawValue ?? 0) }
                case .failed, .waiting:
                    if box.withLock({ let was = $0; $0 = true; return !was }) { continuation.resume(throwing: URLError(.cannotConnectToHost)) }
                default: break
                }
            }
            listener.start(queue: queue)
        }
        let server = CloudStubServer(listener: listener, port: port, handler: handler)
        listener.newConnectionHandler = { [weak server] connection in server?.accept(connection) }
        return server
    }

    func stop() { listener.cancel() }

    private func accept(_ connection: NWConnection) {
        connection.start(queue: queue)
        receive(connection, pending: Data())
    }

    private func receive(_ connection: NWConnection, pending: Data) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 64 * 1024) { [weak self] chunk, _, complete, error in
            guard let self else { return }
            guard error == nil, let chunk else { connection.cancel(); return }
            let data = pending + chunk
            if let request = Self.parse(data) {
                self.answer(request, on: connection)
            } else if !complete {
                self.receive(connection, pending: data)
            } else {
                connection.cancel()
            }
        }
    }

    private static func parse(_ data: Data) -> Request? {
        guard let end = data.range(of: Data("\r\n\r\n".utf8)) else { return nil }
        let head = String(decoding: data[..<end.lowerBound], as: UTF8.self).components(separatedBy: "\r\n")
        let line = head[0].split(separator: " ")
        guard line.count >= 2 else { return nil }
        var headers: [String: String] = [:]
        for entry in head.dropFirst() {
            guard let colon = entry.firstIndex(of: ":") else { continue }
            headers[entry[..<colon].lowercased()] = entry[entry.index(after: colon)...].trimmingCharacters(in: .whitespaces)
        }
        let length = Int(headers["content-length"] ?? "0") ?? 0
        let body = data[end.upperBound...]
        guard body.count >= length else { return nil }
        let target = String(line[1])
        let components = URLComponents(string: "http://stub" + target)
        var query: [String: String] = [:]
        for item in components?.queryItems ?? [] { query[item.name] = item.value ?? "" }
        return Request(method: String(line[0]), target: target, path: components?.path ?? target, query: query, headers: headers,
                       body: Data(body.prefix(length)))
    }

    private func answer(_ request: Request, on connection: NWConnection) {
        let count = state.withLock { requests -> Int in requests.append(request); return requests.count }
        let reply = handler(request, count)
        let send: @Sendable () -> Void = {
            var head = "HTTP/1.1 \(reply.status) Stub\r\nContent-Length: \(reply.body.count)\r\nConnection: close\r\n"
            for (name, value) in reply.headers { head += "\(name): \(value)\r\n" }
            head += "\r\n"
            connection.send(content: Data(head.utf8) + reply.body, contentContext: .finalMessage, isComplete: true,
                            completion: .contentProcessed { _ in connection.cancel() })
        }
        if let beforeSend = reply.beforeSend {
            Task { await beforeSend(); queue.async(execute: send) }
        } else if reply.delay > 0 {
            queue.asyncAfter(deadline: .now() + reply.delay, execute: send)
        } else {
            send()
        }
    }
}

/// An in-memory stand-in for the Keychain item store: the seam `CloudTokenVault` is built on.
final class InMemoryCloudCredentials: TranslationCredentialStoring, @unchecked Sendable {
    private let state = OSAllocatedUnfairLock(initialState: (items: [String: String](), writes: 0, failWrites: false))

    var items: [String: String] { state.withLock { $0.items } }
    var writes: Int { state.withLock { $0.writes } }
    var failWrites: Bool {
        get { state.withLock { $0.failWrites } }
        set { state.withLock { $0.failWrites = newValue } }
    }

    func token(for account: String) throws -> String? { state.withLock { $0.items[account] } }
    func setToken(_ token: String?, for account: String) throws {
        try state.withLock { value in
            if value.failWrites { throw SubtitleTranslationError.keychain(errSecIO) }
            value.writes += 1
            value.items[account] = token
        }
    }
}

/// A clock that never waits: `sleep` records the request and moves `now` forward.
final class CloudTestClock: @unchecked Sendable {
    private let state = OSAllocatedUnfairLock(initialState: (now: Date(timeIntervalSince1970: 1_800_000_000), sleeps: [TimeInterval]()))
    var now: Date { state.withLock { $0.now } }
    var sleeps: [TimeInterval] { state.withLock { $0.sleeps } }
    func advance(_ seconds: TimeInterval) { state.withLock { $0.now = $0.now.addingTimeInterval(seconds) } }

    var clock: CloudClock {
        CloudClock(now: { [self] in now },
                   sleep: { [self] seconds in
                       state.withLock { $0.sleeps.append(seconds); $0.now = $0.now.addingTimeInterval(seconds) }
                   })
    }
}

/// A browser that does not exist: it records the address and lets the test answer the redirect.
final class FakeCloudBrowser: CloudBrowserOpening, @unchecked Sendable {
    private let state = OSAllocatedUnfairLock(initialState: [URL]())
    private let onOpen: @Sendable (URL) -> Void
    private let result: Bool
    var opened: [URL] { state.withLock { $0 } }

    init(result: Bool = true, onOpen: @escaping @Sendable (URL) -> Void = { _ in }) { self.result = result; self.onOpen = onOpen }

    func open(_ url: URL) async -> Bool {
        state.withLock { $0.append(url) }
        onOpen(url)
        return result
    }

    static func query(of url: URL) -> [String: String] {
        var result: [String: String] = [:]
        for item in URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? [] { result[item.name] = item.value ?? "" }
        return result
    }
}

enum CloudTestHTTP {
    /// A plain GET with no proxy, cookies or cache. Returns the status, or nil when the connection failed.
    static func get(_ address: String) async -> Int? {
        guard let url = URL(string: address), url.scheme == "http", CloudHTTPClient.isHTTPAddress(url) else { return nil }
        let config = URLSessionConfiguration.ephemeral
        config.connectionProxyDictionary = [:]
        config.timeoutIntervalForRequest = 5
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel() }
        guard let (_, response) = try? await session.data(from: url) else { return nil }
        return (response as? HTTPURLResponse)?.statusCode
    }
}
