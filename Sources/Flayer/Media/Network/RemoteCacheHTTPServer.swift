import Foundation
import Network
import os

/// The process-wide listener owns only local routes. All socket state is confined to queue.
final class RemoteCacheHTTPServer: @unchecked Sendable {
    struct Request: Sendable {
        let method: String
        let range: String?
        let hasMultipleRanges: Bool
        let allowsReuse: Bool
    }

    enum ByteRange {
        case from(Int64, through: Int64?)
        case suffix(Int64)

        init?(_ header: String) {
            guard header.lowercased().hasPrefix("bytes=") else { return nil }
            let parts = header.dropFirst(6).split(separator: "-", omittingEmptySubsequences: false)
            guard parts.count == 2 else { return nil }
            func number(_ text: Substring) -> Int64? {
                guard !text.isEmpty, text.utf8.allSatisfy({ (48...57).contains($0) }) else { return nil }
                let digits = text.drop(while: { $0 == "0" })
                return digits.isEmpty ? 0 : (Int64(digits) ?? .max)
            }
            if parts[0].isEmpty {
                guard let length = number(parts[1]), length > 0 else { return nil }
                self = .suffix(length)
            } else {
                guard let start = number(parts[0]) else { return nil }
                if parts[1].isEmpty {
                    self = .from(start, through: nil)
                } else {
                    guard let end = number(parts[1]), end >= start else { return nil }
                    self = .from(start, through: end)
                }
            }
        }

        func resolve(length: Int64) -> Range<Int64>? {
            guard length > 0 else { return nil }
            switch self {
            case .from(let start, let end):
                guard start < length else { return nil }
                return start..<(min(end ?? (length - 1), length - 1) + 1)
            case .suffix(let count):
                return (length - min(count, length))..<length
            }
        }
    }

    typealias Handler = @Sendable (Request, NWConnection) async -> Void
    /// Returning true certifies that an explicitly framed response was sent in full.
    typealias FramedHandler = @Sendable (Request, NWConnection) async -> Bool
    typealias HeadDeadlineScheduler = @Sendable (DispatchQueue, DispatchTimeInterval, DispatchWorkItem) -> Void

    static let shared: RemoteCacheHTTPServer = {
        #if DEBUG
        // Only opt in on the test runner; release builds always bind an OS-selected loopback port.
        if let raw = ProcessInfo.processInfo.environment["FLAYER_TEST_CACHE_PROXY_PORT"],
           let port = UInt16(raw), (19_000..<20_000).contains(port) {
            return RemoteCacheHTTPServer(listenPort: NWEndpoint.Port(rawValue: port)!)
        }
        #endif
        return RemoteCacheHTTPServer()
    }()
    private static let requestHeadTimeout: DispatchTimeInterval = .seconds(3)
    static let headPhaseClientLimit = 32
    static let activeClientLimit = 64
    private static let maxRequestsPerConnection = 32
    private static let fieldNameBytes = Set("!#$%&'*+-.^_`|~0123456789ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz".utf8)
    private let queue = DispatchQueue(label: "Flayer.RemoteCache.HTTP", qos: .utility)
    private let scheduleHeadDeadline: HeadDeadlineScheduler
    private let secretPrefix: String
    private var listener: NWListener?
    private var port: UInt16?
    private let listenPort: NWEndpoint.Port
    private let readinessTimeout: DispatchTimeInterval
    private var isWaiting = false
    private var readinessDeadline: DispatchWorkItem?
    private var pending: [UUID: @Sendable (UInt16?) -> Void] = [:]
    private var routes: [String: FramedHandler] = [:]

    private final class Client {
        let connection: NWConnection
        init(_ connection: NWConnection) { self.connection = connection }
        var buffer = Data()
        var reading = false
        var inputFinished = false
        var served = 0
        var headGeneration: UUID?
        var headDeadline: DispatchWorkItem?
        var path: String?
        var task: Task<Void, Never>?
    }

    private var clients: [UUID: Client] = [:]
    private var headPhaseOrder: [UUID] = []
    private var activeClientCount = 0
    private let requestLimit = 16 * 1024
    private let headerEnd = Data("\r\n\r\n".utf8)

    init(listenPort: NWEndpoint.Port = .any, readinessTimeout: DispatchTimeInterval = .seconds(3),
         scheduleHeadDeadline: @escaping HeadDeadlineScheduler = { queue, timeout, deadline in
        queue.asyncAfter(deadline: .now() + timeout, execute: deadline)
    }) {
        self.listenPort = listenPort
        self.readinessTimeout = readinessTimeout
        self.scheduleHeadDeadline = scheduleHeadDeadline
        var random = SystemRandomNumberGenerator()
        let secret = (0..<16).map { _ in String(format: "%02x", UInt8.random(in: .min ... .max, using: &random)) }
        secretPrefix = "/" + secret.joined() + "/"
    }

    deinit { listenerStopped() }

    /// True for an address of this server (loopback host and the per-launch secret path prefix).
    nonisolated func isLocalRoute(_ url: URL) -> Bool {
        url.scheme?.lowercased() == "http" && url.host == "127.0.0.1" && url.path.hasPrefix(secretPrefix)
    }

    var headPhaseClientCount: Int { queue.sync { headPhaseOrder.count } }
    var routeCount: Int { queue.sync { routes.count } }

    func register(fileExtension: String, handler: @escaping Handler) async -> URL? {
        await registerFramed(fileExtension: fileExtension) { request, connection in
            await handler(request, connection)
            return false   // Legacy handlers may finalize or truncate the socket themselves.
        }
    }

    func registerFramed(fileExtension: String, handler: @escaping FramedHandler) async -> URL? {
        let token = UUID().uuidString.lowercased()
        let path = secretPrefix + token + "/media" + (fileExtension.isEmpty ? "" : "." + fileExtension)
        let id = UUID()
        let cancelled = OSAllocatedUnfairLock(initialState: false)
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                queue.async {
                    guard !cancelled.withLock({ $0 }) else { continuation.resume(returning: nil); return }
                    self.whenReady(id: id) { port in
                        guard !cancelled.withLock({ $0 }), let port,
                              let url = URL(string: "http://127.0.0.1:\(port)\(path)") else {
                            continuation.resume(returning: nil)
                            return
                        }
                        self.routes[path] = handler
                        continuation.resume(returning: url)
                    }
                }
            }
        } onCancel: {
            cancelled.withLock { $0 = true }
            self.queue.async {
                self.pending.removeValue(forKey: id)?(nil)
                self.removeRoute(path)
                if self.pending.isEmpty { self.clearReadinessDeadline() }
            }
        }
    }

    func unregister(_ url: URL) async {
        let tasks: [Task<Void, Never>] = await withCheckedContinuation { continuation in
            queue.async {
                continuation.resume(returning: self.removeRoute(url.path))
            }
        }
        for task in tasks { await task.value }
    }

    func unregisterOnDeinit(_ urls: [URL]) {
        guard !urls.isEmpty else { return }
        queue.async { for url in urls { self.removeRoute(url.path) } }
    }

    @discardableResult
    private func removeRoute(_ path: String) -> [Task<Void, Never>] {
        routes[path] = nil
        return clients.keys.filter { clients[$0]?.path == path }.compactMap { id in
            let task = clients[id]?.task
            close(id)
            return task
        }
    }

    private func whenReady(id: UUID, _ action: @escaping @Sendable (UInt16?) -> Void) {
        if let port, !isWaiting {
            action(port)
            return
        }
        pending[id] = action
        if readinessDeadline == nil {
            let work = DispatchWorkItem { [weak self] in
                guard let self else { return }
                self.completePending(nil)
                if self.routes.isEmpty { self.listenerStopped() }
            }
            readinessDeadline = work
            queue.asyncAfter(deadline: .now() + readinessTimeout, execute: work)
        }
        guard listener == nil else { return }

        // Same IPv4-only ephemeral bind used by LoopbackAudioRelay and RemotePosterRelay.
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: listenPort)
        guard let listener = try? NWListener(using: parameters) else {
            listenerStopped()
            return
        }
        self.listener = listener
        listener.stateUpdateHandler = { [weak self, weak listener] state in
            guard let self, let listener, self.listener === listener else { return }
            switch state {
            case .ready:
                guard let port = listener.port?.rawValue else { self.listenerStopped(); return }
                self.becameReady(port)
            case .waiting:
                // A transient path/interface state is not a stopped listener. Retain active routes;
                // newly registering callers have a bounded deadline or can cancel independently.
                self.isWaiting = true
            case .failed, .cancelled:
                self.listenerStopped()
            default: break
            }
        }
        listener.newConnectionHandler = { [weak self] connection in
            guard let self else { connection.cancel(); return }
            self.accept(connection)
        }
        listener.start(queue: queue)
    }

    private func becameReady(_ port: UInt16) {
        self.port = port
        isWaiting = false
        completePending(port)
    }

    #if DEBUG
    func simulateReadinessForTesting(waiting: Bool) {
        queue.sync {
            if waiting { isWaiting = true }
            else if let port { becameReady(port) }
        }
    }
    var pendingRegistrationCountForTesting: Int { queue.sync { pending.count } }
    #endif

    private func clearReadinessDeadline() {
        readinessDeadline?.cancel()
        readinessDeadline = nil
    }

    private func listenerStopped() {
        listener?.cancel()
        listener = nil
        port = nil
        isWaiting = false
        routes.removeAll()
        for id in Array(clients.keys) { close(id) }
        completePending(nil)
    }

    private func completePending(_ port: UInt16?) {
        clearReadinessDeadline()
        let actions = pending
        pending.removeAll()
        for action in actions.values { action(port) }
    }

    private func accept(_ connection: NWConnection) {
        let id = UUID(), client = Client(connection)
        clients[id] = client
        connection.stateUpdateHandler = { [weak self] state in
            switch state {
            case .failed, .cancelled: self?.close(id)
            default: break
            }
        }
        connection.start(queue: queue)
        beginHead(client, id: id)
    }

    private func beginHead(_ client: Client, id: UUID) {
        while headPhaseOrder.count >= Self.headPhaseClientLimit { close(headPhaseOrder[0]) }
        let generation = UUID()
        client.headGeneration = generation
        let deadline = DispatchWorkItem { [weak self] in
            guard let self, self.clients[id]?.headGeneration == generation else { return }
            self.close(id)
        }
        client.headDeadline = deadline
        headPhaseOrder.append(id)
        scheduleHeadDeadline(queue, Self.requestHeadTimeout, deadline)
        processInput(client, id: id)
    }

    /// Exactly one outstanding receive per socket. Keep at most one bounded look-ahead buffer,
    /// and never dispatch a subsequent request until the previous response has finished.
    private func processInput(_ client: Client, id: UUID) {
        if client.task == nil, let end = client.buffer.range(of: headerEnd) {
            let head = String(decoding: client.buffer[..<end.lowerBound], as: UTF8.self)
            client.buffer = Data(client.buffer[end.upperBound...])
            dispatch(head, client: client, id: id)
            return
        }
        if client.task != nil, !client.buffer.isEmpty { return }
        if client.inputFinished || client.buffer.count == requestLimit {
            if client.task == nil { close(id) }
            return
        }
        guard !client.reading else { return }
        client.reading = true
        client.connection.receive(minimumIncompleteLength: 1, maximumLength: requestLimit - client.buffer.count) {
            [weak self, weak client] fragment, _, complete, error in
            guard let self, let client, self.clients[id] === client else { return }
            client.reading = false
            guard error == nil else { self.close(id); return }
            guard let fragment, !fragment.isEmpty else {
                // EOF on an outstanding disconnect watcher cancels abandoned playback promptly.
                self.close(id); return
            }
            client.buffer.append(fragment)
            client.inputFinished = complete
            self.processInput(client, id: id)
        }
    }

    private func dispatch(_ head: String, client: Client, id: UUID) {
        headPhaseOrder.removeAll { $0 == id }
        client.headDeadline?.cancel()
        client.headDeadline = nil
        client.headGeneration = nil
        guard activeClientCount < Self.activeClientLimit else { close(id); return }

        let lines = head.components(separatedBy: "\r\n")
        let words = lines[0].split(separator: " ", omittingEmptySubsequences: false)
        var hosts: [String] = [], ranges: [String] = [], lengths: [String] = []
        var closeRequested = false, malformed = false
        for line in lines.dropFirst() {
            guard let colon = line.firstIndex(of: ":"), colon != line.startIndex else { malformed = true; break }
            let field = line[..<colon]
            guard field.utf8.allSatisfy({ Self.fieldNameBytes.contains($0) }) else { malformed = true; break }
            let raw = line[line.index(after: colon)...]
            guard raw.utf8.allSatisfy({ $0 == 9 || ($0 >= 32 && $0 != 127) }) else { malformed = true; break }
            let value = raw.trimmingCharacters(in: .whitespaces)
            switch field.lowercased() {
            case "host": hosts.append(value)
            case "range": ranges.append(value)
            case "connection": closeRequested = closeRequested || value.split(separator: ",").contains {
                $0.trimmingCharacters(in: .whitespaces).lowercased() == "close"
            }
            case "content-length": lengths.append(value)
            case "transfer-encoding", "expect", "upgrade": malformed = true
            default: break
            }
        }

        let connection = client.connection
        client.served += 1
        if !malformed, lengths.isEmpty || lengths == ["0"], let port, words.count == 3,
           words[0] == "GET" || words[0] == "HEAD", words[2] == "HTTP/1.1" || words[2] == "HTTP/1.0",
           hosts == ["127.0.0.1:\(port)"], admitsSecret(words[1]), let handler = routes[String(words[1])] {
            client.path = String(words[1])
            let mayReuse = words[2] == "HTTP/1.1" && !closeRequested && !client.inputFinished &&
                client.served < Self.maxRequestsPerConnection
            let request = Request(method: String(words[0]), range: ranges.first,
                                  hasMultipleRanges: ranges.count > 1, allowsReuse: mayReuse)
            client.task = Task { [weak self] in
                let framed = await handler(request, connection)
                self?.queue.async { [weak self] in self?.completed(id, reusable: mayReuse && framed) }
            }
        } else {
            client.task = Task { [weak self] in
                _ = await Self.send(Self.head(status: 404, length: 0), on: connection, final: true)
                self?.queue.async { [weak self] in self?.close(id) }
            }
        }
        activeClientCount += 1
        processInput(client, id: id)
    }

    private func completed(_ id: UUID, reusable: Bool) {
        guard let client = clients[id] else { return }
        // An idle persistent socket counts against the small request-head pool, not a playback slot.
        guard reusable, let path = client.path, routes[path] != nil,
              !client.inputFinished || !client.buffer.isEmpty else { close(id); return }
        client.task = nil
        activeClientCount -= 1
        beginHead(client, id: id)
    }
    private func admitsSecret(_ target: Substring) -> Bool {
        let prefix = target.utf8.prefix(secretPrefix.utf8.count)
        guard prefix.count == secretPrefix.utf8.count else { return false }
        return zip(prefix, secretPrefix.utf8).reduce(UInt8(0)) { $0 | ($1.0 ^ $1.1) } == 0
    }

    private func close(_ id: UUID) {
        guard let client = clients.removeValue(forKey: id) else { return }
        headPhaseOrder.removeAll { $0 == id }
        client.headDeadline?.cancel()
        if client.task != nil { activeClientCount -= 1 }
        client.task?.cancel()
        client.connection.cancel()
    }

    static func send(_ data: Data?, on connection: NWConnection, final: Bool = false) async -> Bool {
        await withCheckedContinuation { continuation in
            connection.send(content: data, contentContext: final ? .finalMessage : .defaultMessage,
                            isComplete: true, completion: .contentProcessed { error in
                continuation.resume(returning: error == nil)
            })
        }
    }

    static func head(status: Int, length: Int64? = nil, contentRange: String? = nil,
                     contentType: String? = nil, acceptsRanges: Bool = false, keepAlive: Bool = false) -> Data {
        let reason: String
        switch status {
        case 200: reason = "OK"
        case 206: reason = "Partial Content"
        case 401: reason = "Unauthorized"
        case 403: reason = "Forbidden"
        case 404: reason = "Not Found"
        case 410: reason = "Gone"
        case 416: reason = "Range Not Satisfiable"
        case 429: reason = "Too Many Requests"
        case 502: reason = "Bad Gateway"
        case 503: reason = "Service Unavailable"
        default: reason = "Response"
        }
        var header = "HTTP/1.1 \(status) \(reason)\r\nConnection: \(keepAlive ? "keep-alive" : "close")\r\nCache-Control: no-store\r\n"
        if let length, length >= 0 { header += "Content-Length: \(length)\r\n" }
        if acceptsRanges { header += "Accept-Ranges: bytes\r\n" }
        func isHeaderValue(_ value: String) -> Bool {
            !value.isEmpty && value.utf8.count < 1024 && value.utf8.allSatisfy { (32...126).contains($0) }
        }
        if let contentRange, isHeaderValue(contentRange) { header += "Content-Range: \(contentRange)\r\n" }
        if let contentType, isHeaderValue(contentType) { header += "Content-Type: \(contentType)\r\n" }
        return Data((header + "\r\n").utf8)
    }
}
