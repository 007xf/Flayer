import Foundation
import Network
import os

/// The single-use HTTP listener that receives the redirect of a sign-in.
///
/// It listens on a random port of the loopback interface only (`127.0.0.1`, and with `.ipv4AndIPv6` the same port on `::1`, because
/// a browser may resolve `localhost` either way), accepts loopback peers only, and takes exactly one `GET` whose `state` equals the
/// expected one. That request is answered with a small static page and ends the listener. Everything else (a wrong or missing
/// `state`, another method, a request for an icon, a peer that is not loopback) is answered with an error or dropped and never
/// consumes the single use. After five minutes (or `timeout`) or `cancel()` the callback ends with `timedOut` or `cancelled`.
final class CloudLoopbackListener: @unchecked Sendable {
    enum Hosts: Sendable { case ipv4, ipv4AndIPv6 }

    struct Callback: Sendable, Equatable {
        /// The decoded query of the redirect.
        let parameters: [String: String]
    }

    static let defaultTimeout: TimeInterval = 300
    private static let maxConnections = 8
    private static let headTimeout: TimeInterval = 5
    private static let headLimit = 8 * 1024

    private let expectedState: String
    private let hosts: Hosts
    private let timeout: TimeInterval
    private let pageBody: @Sendable () -> String
    private let queue = DispatchQueue(label: "Flayer.CloudLoopbackListener")

    // Confined to `queue`.
    private var listener: NWListener?
    private var startWaiter: CheckedContinuation<UInt16, Error>?
    private var connections: [ObjectIdentifier: NWConnection] = [:]
    private var outcome: Result<Callback, Error>?
    private var waiter: CheckedContinuation<Callback, Error>?
    private var timer: DispatchSourceTimer?
    private var started = false

    /// `pageBody` is the sentence shown in the browser after the redirect arrived.
    init(expectedState: String, hosts: Hosts, timeout: TimeInterval = CloudLoopbackListener.defaultTimeout,
         pageBody: @escaping @Sendable () -> String = { FL("登录已完成，现在可以回到 Flayer。") }) {
        self.expectedState = expectedState
        self.hosts = hosts
        self.timeout = timeout
        self.pageBody = pageBody
    }

    deinit {
        timer?.cancel()
        listener?.cancel()
        for connection in connections.values { connection.cancel() }
    }

    #if DEBUG
    /// Narrow offline gate: only a recognised test runner with an explicit seed can select ports.
    /// Real apps and normal tests always use a fresh OS-assigned ephemeral port.
    private static let testPortOffset = OSAllocatedUnfairLock(initialState: UInt16(0))
    static func nextFixturePort() -> NWEndpoint.Port {
        guard FlayerStorageLocations.isTestProcess,
              let seed = UInt16(ProcessInfo.processInfo.environment["FLAYER_CLOUD_TEST_PORT_SEED"] ?? ""),
              (12_000...18_800).contains(seed) else { return .any }
        return testPortOffset.withLock { offset in
            let port = NWEndpoint.Port(rawValue: seed + offset) ?? .any
            offset = (offset + 1) % 180
            return port
        }
    }
    #endif

    // MARK: Start

    /// Binds the listener and returns the port. The timeout also bounds listener setup.
    func start() async throws -> UInt16 {
        try await withTaskCancellationHandler {
            try Task.checkCancellation()
            return try await withCheckedThrowingContinuation { continuation in
                queue.async { self.bind(continuation) }
            }
        } onCancel: { self.cancel() }
    }

    private func bind(_ continuation: CheckedContinuation<UInt16, Error>) {
        guard !started, outcome == nil else {
            continuation.resume(throwing: CloudSignInFailure.cancelled)
            return
        }
        started = true
        startWaiter = continuation
        let parameters = NWParameters.tcp
        parameters.requiredInterfaceType = .loopback
        #if DEBUG
        let port = Self.nextFixturePort()
        #else
        let port = NWEndpoint.Port.any
        #endif
        if hosts == .ipv4 {
            parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: port)
        }
        // Network.framework rejects an explicit port specified both here and in
        // requiredLocalEndpoint. IPv4 is pinned by that endpoint; dual-stack by "on".
        let listenerPort: NWEndpoint.Port = hosts == .ipv4 ? .any : port
        guard let listener = try? NWListener(using: parameters, on: listenerPort) else {
            finish(.failure(CloudSignInFailure.network))
            return
        }
        self.listener = listener
        listener.stateUpdateHandler = { [weak self] state in
            self?.listenerChanged(state)
        }
        listener.newConnectionHandler = { [weak self] connection in
            guard let self else { connection.cancel(); return }
            self.accept(connection)
        }

        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + timeout)
        timer.setEventHandler { [weak self] in self?.finish(.failure(CloudSignInFailure.timedOut)) }
        timer.resume()
        self.timer = timer
        listener.start(queue: queue)
    }

    private func listenerChanged(_ state: NWListener.State) {
        switch state {
        case .ready:
            guard let port = listener?.port?.rawValue else {
                finish(.failure(CloudSignInFailure.network))
                return
            }
            let continuation = startWaiter
            startWaiter = nil
            continuation?.resume(returning: port)
        case .waiting, .failed, .cancelled:
            finish(.failure(CloudSignInFailure.network))
        default:
            break
        }
    }

    // MARK: Result

    /// Waits for the one matching request. Throws `CloudSignInFailure.timedOut` or `.cancelled`.
    func callback() async throws -> Callback {
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Callback, Error>) in
                queue.async {
                    if let outcome = self.outcome {
                        continuation.resume(with: outcome)
                    } else if self.waiter == nil {
                        self.waiter = continuation
                    } else {
                        continuation.resume(throwing: CloudSignInFailure.cancelled)
                    }
                }
            }
        } onCancel: { self.cancel() }
    }

    func cancel() { queue.async { self.finish(.failure(CloudSignInFailure.cancelled)) } }

    /// Queue-confined. `keeping` is the connection still sending the final page.
    private func finish(_ result: Result<Callback, Error>, keeping: ObjectIdentifier? = nil) {
        guard outcome == nil else { return }
        outcome = result
        started = true
        timer?.cancel(); timer = nil
        listener?.cancel()
        listener = nil
        if let startWaiter {
            self.startWaiter = nil
            let error: Error
            switch result {
            case .failure(let failure): error = failure
            case .success: error = CloudSignInFailure.network
            }
            startWaiter.resume(throwing: error)
        }
        for (id, connection) in connections where id != keeping { connection.cancel() }
        connections = connections.filter { $0.key == keeping }
        if let waiter { self.waiter = nil; waiter.resume(with: result) }
    }

    // MARK: Connections

    private static func isLoopback(_ endpoint: NWEndpoint) -> Bool {
        guard case let .hostPort(host, _) = endpoint else { return false }
        switch host {
        case .ipv4(let address): return address.isLoopback
        case .ipv6(let address): return address.isLoopback || (address.asIPv4?.isLoopback ?? false)
        default: return false
        }
    }

    private func accept(_ connection: NWConnection) {
        guard outcome == nil, startWaiter == nil, Self.isLoopback(connection.endpoint), connections.count < Self.maxConnections else {
            connection.cancel()
            return
        }
        let id = ObjectIdentifier(connection)
        connections[id] = connection
        connection.stateUpdateHandler = { [weak self] state in
            if case .failed = state { self?.drop(id) }
        }
        connection.start(queue: queue)
        queue.asyncAfter(deadline: .now() + Self.headTimeout) { [weak self] in self?.drop(id) }
        receive(on: connection, id: id, pending: Data())
    }

    private func drop(_ id: ObjectIdentifier) {
        guard let connection = connections.removeValue(forKey: id) else { return }
        connection.cancel()
    }

    private static let headEnd = Data("\r\n\r\n".utf8)

    private func receive(on connection: NWConnection, id: ObjectIdentifier, pending: Data) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: Self.headLimit - pending.count) { [weak self] fragment, _, complete, error in
            guard let self else { return }
            self.queue.async {
                guard self.connections[id] != nil else { return }
                guard error == nil, let fragment, !fragment.isEmpty else { self.drop(id); return }
                let data = pending + fragment
                if let end = data.range(of: Self.headEnd) {
                    self.handle(head: data[..<end.lowerBound], on: connection, id: id)
                } else if !complete, data.count < Self.headLimit {
                    self.receive(on: connection, id: id, pending: data)
                } else {
                    self.respond(status: 431, "Request Header Fields Too Large", on: connection, id: id)
                }
            }
        }
    }

    private func handle(head: Data, on connection: NWConnection, id: ObjectIdentifier) {
        guard let text = String(data: head, encoding: .utf8), let line = text.components(separatedBy: "\r\n").first else {
            respond(status: 400, "Bad Request", on: connection, id: id); return
        }
        let parts = line.split(separator: " ", omittingEmptySubsequences: true)
        guard parts.count == 3, parts[2].hasPrefix("HTTP/1.") else { respond(status: 400, "Bad Request", on: connection, id: id); return }
        guard parts[0] == "GET" else { respond(status: 405, "Method Not Allowed", on: connection, id: id); return }
        guard parts[1].hasPrefix("/"), let target = URLComponents(string: "http://loopback" + String(parts[1])),
              target.percentEncodedPath == "/", target.fragment == nil else {
            respond(status: 404, "Not Found", on: connection, id: id)
            return
        }
        let items = target.queryItems ?? []
        let states = items.filter { $0.name == "state" }
        guard states.count == 1, let state = states[0].value else { respond(status: 404, "Not Found", on: connection, id: id); return }
        guard Self.constantTimeEqual(state, expectedState) else { respond(status: 400, "Bad Request", on: connection, id: id); return }
        var parameters: [String: String] = [:]
        for item in items {
            guard parameters.updateValue(item.value ?? "", forKey: item.name) == nil else {
                respond(status: 400, "Bad Request", on: connection, id: id)
                return
            }
        }
        // The only success: answer, then end the listener. The connection finishes sending the page on its own.
        send(page(), on: connection, id: id)
        finish(.success(Callback(parameters: parameters)), keeping: id)
    }

    private static func constantTimeEqual(_ a: String, _ b: String) -> Bool {
        let x = Array(a.utf8), y = Array(b.utf8)
        var difference = x.count ^ y.count
        for index in 0..<min(x.count, y.count) { difference |= Int(x[index] ^ y[index]) }
        return difference == 0
    }

    // MARK: Answers

    private func respond(status: Int, _ reason: String, on connection: NWConnection, id: ObjectIdentifier) {
        let head = "HTTP/1.1 \(status) \(reason)\r\nContent-Length: 0\r\nCache-Control: no-store\r\nConnection: close\r\n\r\n"
        send(Data(head.utf8), on: connection, id: id)
    }

    private func page() -> Data {
        let message = Self.escape(pageBody())
        let html = "<!doctype html><html><head><meta charset=\"utf-8\"><meta name=\"viewport\" content=\"width=device-width\">" +
            "<title>Flayer</title><style>body{font:17px -apple-system,system-ui,sans-serif;text-align:center;margin-top:20vh;color:#222}" +
            "h1{font-weight:600}</style></head><body><h1>Flayer</h1><p>\(message)</p></body></html>"
        let body = Data(html.utf8)
        let head = "HTTP/1.1 200 OK\r\nContent-Type: text/html; charset=utf-8\r\nContent-Length: \(body.count)\r\nCache-Control: no-store\r\n" +
            "Referrer-Policy: no-referrer\r\nContent-Security-Policy: default-src 'none'; style-src 'unsafe-inline'\r\nConnection: close\r\n\r\n"
        return Data(head.utf8) + body
    }

    private static func escape(_ text: String) -> String {
        text.replacingOccurrences(of: "&", with: "&amp;").replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;").replacingOccurrences(of: "\"", with: "&quot;")
    }

    private func send(_ data: Data, on connection: NWConnection, id: ObjectIdentifier) {
        connection.send(content: data, contentContext: .finalMessage, isComplete: true, completion: .contentProcessed { [weak self] _ in
            self?.drop(id)
        })
    }
}
