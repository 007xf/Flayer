import Foundation
import Network

/// The process-wide listener owns only local routes. All socket state is confined to queue.
final class RemoteCacheHTTPServer: @unchecked Sendable {
    struct Request: Sendable {
        let method: String
        let range: String?
        let hasMultipleRanges: Bool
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
    typealias HeadDeadlineScheduler = @Sendable (DispatchQueue, DispatchTimeInterval, DispatchWorkItem) -> Void

    static let shared = RemoteCacheHTTPServer()
    private static let requestHeadTimeout: DispatchTimeInterval = .seconds(3)
    static let headPhaseClientLimit = 32
    static let activeClientLimit = 64
    private let queue = DispatchQueue(label: "Flayer.RemoteCache.HTTP", qos: .utility)
    private let scheduleHeadDeadline: HeadDeadlineScheduler
    private let secretPrefix: String
    private var listener: NWListener?
    private var port: UInt16?
    private var pending: [@Sendable (UInt16?) -> Void] = []
    private var routes: [String: Handler] = [:]

    private struct Client {
        let connection: NWConnection
        var headDeadline: DispatchWorkItem?
        var path: String?
        var task: Task<Void, Never>?
    }

    private var clients: [UUID: Client] = [:]
    private var headPhaseOrder: [UUID] = []
    private var activeClientCount = 0
    private let requestLimit = 16 * 1024
    private let headerEnd = Data("\r\n\r\n".utf8)

    init(scheduleHeadDeadline: @escaping HeadDeadlineScheduler = { queue, timeout, deadline in
        queue.asyncAfter(deadline: .now() + timeout, execute: deadline)
    }) {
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
        let token = UUID().uuidString.lowercased()
        let path = secretPrefix + token + "/media" + (fileExtension.isEmpty ? "" : "." + fileExtension)
        return await withCheckedContinuation { continuation in
            queue.async {
                self.whenReady { port in
                    guard let port, let url = URL(string: "http://127.0.0.1:\(port)\(path)") else {
                        continuation.resume(returning: nil)
                        return
                    }
                    self.routes[path] = handler
                    continuation.resume(returning: url)
                }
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

    private func whenReady(_ action: @escaping @Sendable (UInt16?) -> Void) {
        if let port {
            action(port)
            return
        }
        pending.append(action)
        guard listener == nil else { return }

        // Same IPv4-only ephemeral bind used by LoopbackAudioRelay and RemotePosterRelay.
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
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
                self.port = port
                self.completePending(port)
            case .waiting, .failed, .cancelled:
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

    private func listenerStopped() {
        listener?.cancel()
        listener = nil
        port = nil
        routes.removeAll()
        for id in Array(clients.keys) { close(id) }
        completePending(nil)
    }

    private func completePending(_ port: UInt16?) {
        let actions = pending
        pending.removeAll()
        for action in actions { action(port) }
    }

    private func accept(_ connection: NWConnection) {
        while headPhaseOrder.count >= Self.headPhaseClientLimit {
            close(headPhaseOrder.removeFirst())
        }
        let id = UUID()
        let deadline = DispatchWorkItem { [weak self] in
            guard let self, self.clients[id]?.headDeadline != nil else { return }
            self.close(id)
        }
        clients[id] = Client(connection: connection, headDeadline: deadline)
        headPhaseOrder.append(id)
        connection.stateUpdateHandler = { [weak self] state in
            switch state {
            case .failed, .cancelled: self?.close(id)
            default: break
            }
        }
        connection.start(queue: queue)
        scheduleHeadDeadline(queue, Self.requestHeadTimeout, deadline)
        receiveHeader(connection, id: id, pending: Data())
    }

    private func receiveHeader(_ connection: NWConnection, id: UUID, pending: Data) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: requestLimit - pending.count) {
            [weak self] fragment, _, complete, error in
            guard let self, self.clients[id] != nil else { return }
            guard error == nil, let fragment, !fragment.isEmpty else { self.close(id); return }
            let bytes = pending + fragment
            if let boundary = bytes.range(of: self.headerEnd) {
                let head = String(decoding: bytes[..<boundary.lowerBound], as: UTF8.self)
                self.dispatch(head, connection: connection, id: id, inputFinished: complete)
            } else if !complete && bytes.count < self.requestLimit {
                self.receiveHeader(connection, id: id, pending: bytes)
            } else {
                self.close(id)
            }
        }
    }

    private func dispatch(_ head: String, connection: NWConnection, id: UUID, inputFinished: Bool) {
        headPhaseOrder.removeAll { $0 == id }
        clients[id]?.headDeadline?.cancel()
        clients[id]?.headDeadline = nil
        // Reserve a response slot only after receiving a complete request head.
        guard activeClientCount < Self.activeClientLimit else { close(id); return }

        let lines = head.components(separatedBy: "\r\n")
        let words = lines[0].split(separator: " ", omittingEmptySubsequences: false)
        var hosts: [String] = []
        var ranges: [String] = []
        for line in lines.dropFirst() {
            guard let colon = line.firstIndex(of: ":") else { continue }
            let value = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
            switch line[..<colon].lowercased() {
            case "host": hosts.append(value)
            case "range": ranges.append(value)
            default: break
            }
        }

        let task: Task<Void, Never>
        if let port, words.count == 3, words[0] == "GET" || words[0] == "HEAD",
           words[2] == "HTTP/1.1" || words[2] == "HTTP/1.0", hosts == ["127.0.0.1:\(port)"],
           admitsSecret(words[1]), let handler = routes[String(words[1])] {
            clients[id]?.path = String(words[1])
            let request = Request(method: String(words[0]), range: ranges.first, hasMultipleRanges: ranges.count > 1)
            task = Task { [weak self] in
                await handler(request, connection)
                self?.queue.async { [weak self] in self?.close(id) }
            }
            if !inputFinished { watchDisconnect(connection, id: id) }
        } else {
            task = Task { [weak self] in
                _ = await Self.send(Self.head(status: 404, length: 0), on: connection, final: true)
                self?.queue.async { [weak self] in self?.close(id) }
            }
        }
        clients[id]?.task = task
        activeClientCount += 1
    }

    private func admitsSecret(_ target: Substring) -> Bool {
        let prefix = target.utf8.prefix(secretPrefix.utf8.count)
        guard prefix.count == secretPrefix.utf8.count else { return false }
        return zip(prefix, secretPrefix.utf8).reduce(UInt8(0)) { $0 | ($1.0 ^ $1.1) } == 0
    }

    private func watchDisconnect(_ connection: NWConnection, id: UUID) {
        // A second request or request body on a one-response connection is unsupported.
        connection.receive(minimumIncompleteLength: 1, maximumLength: 1) { [weak self] _, _, _, _ in
            self?.close(id)
        }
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
                     contentType: String? = nil, acceptsRanges: Bool = false) -> Data {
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
        var header = "HTTP/1.1 \(status) \(reason)\r\nConnection: close\r\nCache-Control: no-store\r\n"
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
