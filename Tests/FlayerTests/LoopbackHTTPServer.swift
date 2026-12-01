import Foundation
import Network

/// In-process HTTP/1.1 fixture on 127.0.0.1 with an ephemeral port, reachable by
/// URLSession and by mpv/FFmpeg alike. It answers GET, HEAD and POST (Content-Length
/// bodies), serves single byte ranges for 200 responses, closes each connection
/// after one response, records every request in memory and prints nothing.
final class LoopbackHTTPServer: @unchecked Sendable {
    struct Request: Sendable {
        let method: String
        /// Request target as sent: path plus query.
        let target: String
        let path: String
        let query: [String: String]
        /// Lowercased names.
        let headers: [String: String]
        let body: Data

        func header(_ name: String) -> String? { headers[name.lowercased()] }
    }

    struct Response: Sendable {
        var status: Int
        var headers: [String: String]
        var body: Data
        var chunked: Bool
        var truncatedAfter: Int?
        var advertisesRanges: Bool

        init(status: Int = 200, headers: [String: String] = [:], body: Data = Data(), chunked: Bool = false,
             truncatedAfter: Int? = nil, advertisesRanges: Bool = true) {
            self.status = status; self.headers = headers; self.body = body; self.chunked = chunked
            self.truncatedAfter = truncatedAfter
            self.advertisesRanges = advertisesRanges
        }

        static func json(_ object: Any, status: Int = 200) -> Response {
            let data = (try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])) ?? Data()
            return Response(status: status, headers: ["Content-Type": "application/json"], body: data)
        }
        static func text(_ text: String, status: Int = 200, type: String = "text/plain; charset=utf-8") -> Response {
            Response(status: status, headers: ["Content-Type": type], body: Data(text.utf8))
        }
        static func redirect(_ location: String, status: Int = 302) -> Response {
            Response(status: status, headers: ["Location": location])
        }
        static let notFound = Response(status: 404)
        static let unauthorized = Response(status: 401)
    }

    typealias Route = @Sendable (Request) -> Response

    private let queue = DispatchQueue(label: "flayer.tests.loopback-http")
    private let keepAlive: Bool
    private var listener: NWListener?
    private var stopped = false
    private let lock = NSLock()
    private var route: Route
    private var recorded: [Request] = []
    private var accepted = 0
    private var connections: [ObjectIdentifier: NWConnection] = [:]
    private var readyPort: UInt16 = 0
    private var held: [NWConnection] = []

    init(keepAlive: Bool = false, route: @escaping Route) throws {
        self.keepAlive = keepAlive
        self.route = route
    }

    deinit { stop() }

    /// Starts listening; returns http://127.0.0.1:<port>.
    func start() async throws -> URL {
        let (created, port) = try await RemoteCacheWiringTests.startNonEphemeralListener(on: queue) { [weak self] connection in
            self?.accept(connection)
        }
        let shouldCancel = lock.withLock { () -> Bool in
            if stopped { return true }
            listener = created
            readyPort = port
            return false
        }
        if shouldCancel {
            created.cancel()
            throw CancellationError()
        }
        return URL(string: "http://127.0.0.1:\(port)")!
    }

    var baseURL: URL { lock.lock(); defer { lock.unlock() }; return URL(string: "http://127.0.0.1:\(readyPort)")! }

    var requests: [Request] { lock.lock(); defer { lock.unlock() }; return recorded }

    var acceptedConnections: Int { lock.lock(); defer { lock.unlock() }; return accepted }

    func setRoute(_ route: @escaping Route) { lock.lock(); self.route = route; lock.unlock() }

    func clearRequests() { lock.lock(); recorded.removeAll(); lock.unlock() }

    func clearAcceptedConnections() { lock.lock(); accepted = 0; lock.unlock() }

    func stop() {
        let (active, open) = lock.withLock { () -> (NWListener?, [NWConnection]) in
            stopped = true
            let active = listener
            listener = nil
            let open = Array(connections.values)
            connections.removeAll()
            return (active, open)
        }
        active?.cancel()
        open.forEach { $0.cancel() }
    }

    // MARK: Connection handling

    private func accept(_ connection: NWConnection) {
        lock.lock()
        accepted += 1
        connections[ObjectIdentifier(connection)] = connection
        lock.unlock()
        connection.stateUpdateHandler = { [weak self, weak connection] state in
            guard let self, let connection else { return }
            switch state {
            case .failed, .cancelled:
                self.lock.lock(); self.connections.removeValue(forKey: ObjectIdentifier(connection)); self.lock.unlock()
            default: break
            }
        }
        connection.start(queue: queue)
        receive(connection, buffer: Data())
    }

    private func receive(_ connection: NWConnection, buffer: Data) {
        if let (request, remainder) = Self.parseWithRemainder(buffer) {
            respond(to: request, on: connection, remainder: remainder)
            return
        }
        connection.receive(minimumIncompleteLength: 1, maximumLength: 64 * 1024) { [weak self] chunk, _, complete, error in
            guard let self else { connection.cancel(); return }
            var data = buffer
            if let chunk { data.append(chunk) }
            if let (request, remainder) = Self.parseWithRemainder(data) {
                self.respond(to: request, on: connection, remainder: remainder)
            } else if error != nil || complete || data.count > 16 * 1024 * 1024 {
                connection.cancel()
            } else {
                self.receive(connection, buffer: data)
            }
        }
    }

    private func respond(to request: Request, on connection: NWConnection, remainder: Data) {
        lock.lock(); recorded.append(request); let route = self.route; lock.unlock()
        var response = route(request)
        var status = response.status
        var body = response.body
        if status == 200, let range = request.header("range"), let slice = Self.byteRange(range, length: body.count) {
            if slice.isEmpty {
                status = 416
                response.headers["Content-Range"] = "bytes */\(body.count)"
                body = Data()
            } else {
                status = 206
                response.headers["Content-Range"] = "bytes \(slice.lowerBound)-\(slice.upperBound - 1)/\(body.count)"
                body = body.subdata(in: slice)
            }
        }
        if response.advertisesRanges && (response.status == 200 || status == 206) {
            response.headers["Accept-Ranges"] = "bytes"
        }
        var head = "HTTP/1.1 \(status) \(Self.reason(status))\r\n"
        let chunked = response.chunked && status == 200
        if chunked { response.headers["Transfer-Encoding"] = "chunked" }
        else { response.headers["Content-Length"] = String(body.count) }
        let shouldKeepAlive = keepAlive && response.truncatedAfter == nil
            && request.header("connection")?.lowercased() != "close"
        response.headers["Connection"] = shouldKeepAlive ? "keep-alive" : "close"
        for (name, value) in response.headers.sorted(by: { $0.key < $1.key }) { head += "\(name): \(value)\r\n" }
        head += "\r\n"
        var payload = Data(head.utf8)
        if request.method != "HEAD" {
            if chunked && !body.isEmpty {
                payload.append(Data("\(String(body.count, radix: 16))\r\n".utf8))
                payload.append(body)
                payload.append(Data("\r\n".utf8))
            } else if !chunked {
                if let truncatedAfter = response.truncatedAfter { payload.append(contentsOf: body.prefix(truncatedAfter)) }
                else { payload.append(body) }
            }
            if chunked { payload.append(Data("0\r\n\r\n".utf8)) }
        }
        if response.truncatedAfter != nil {
            // A deliberate truncation keeps the connection open after the partial body and closes it only when the
            // test calls releaseTruncated(), so the test decides when the peer sees the early end.
            lock.lock(); held.append(connection); lock.unlock()
            connection.send(content: payload, completion: .contentProcessed { _ in })
            return
        }
        if shouldKeepAlive {
            connection.send(content: payload, contentContext: .defaultMessage, isComplete: false, completion: .contentProcessed { [weak self] error in
                guard let self, error == nil else { connection.cancel(); return }
                self.receive(connection, buffer: remainder)
            })
            return
        }
        connection.send(content: payload, contentContext: .finalMessage, isComplete: true, completion: .contentProcessed { _ in
            connection.cancel()
        })
    }

    /// Closes every connection that is holding a deliberately truncated response open.
    func releaseTruncated() {
        lock.lock(); let open = held; held.removeAll(); lock.unlock()
        open.forEach { $0.cancel() }
    }

    /// A complete request (headers plus Content-Length body), or nil when more bytes are needed.
    static func parse(_ data: Data) -> Request? {
        parseWithRemainder(data)?.0
    }

    static func parseWithRemainder(_ data: Data) -> (Request, Data)? {
        guard let end = data.range(of: Data("\r\n\r\n".utf8)) else { return nil }
        let head = String(decoding: data[data.startIndex..<end.lowerBound], as: UTF8.self)
        var lines = head.components(separatedBy: "\r\n")
        let start = lines.removeFirst().split(separator: " ", omittingEmptySubsequences: true)
        guard start.count >= 2 else { return nil }
        var headers: [String: String] = [:]
        for line in lines {
            guard let colon = line.firstIndex(of: ":") else { continue }
            headers[line[..<colon].trimmingCharacters(in: .whitespaces).lowercased()] = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
        }
        let length = Int(headers["content-length"] ?? "") ?? 0
        let bodyStart = end.upperBound
        guard data.count - bodyStart >= length else { return nil }
        let bodyEnd = bodyStart + length
        let target = String(start[1])
        let parts = URLComponents(string: target)
        var query: [String: String] = [:]
        for item in parts?.queryItems ?? [] { query[item.name] = item.value ?? "" }
        let request = Request(method: String(start[0]).uppercased(), target: target, path: parts?.path ?? target, query: query,
                              headers: headers, body: data.subdata(in: bodyStart..<bodyEnd))
        let remainder = bodyEnd < data.endIndex ? data.subdata(in: bodyEnd..<data.endIndex) : Data()
        return (request, remainder)
    }

    /// "bytes=a-b", "bytes=a-" or "bytes=-n"; an empty range means unsatisfiable.
    static func byteRange(_ header: String, length: Int) -> Range<Int>? {
        let value = header.trimmingCharacters(in: .whitespaces)
        guard value.lowercased().hasPrefix("bytes="), !value.contains(",") else { return nil }
        let spec = value.dropFirst(6).split(separator: "-", maxSplits: 1, omittingEmptySubsequences: false)
        guard spec.count == 2 else { return nil }
        let first = Int(spec[0].trimmingCharacters(in: .whitespaces)), last = Int(spec[1].trimmingCharacters(in: .whitespaces))
        switch (first, last) {
        case let (start?, end?): return start < length && start <= end ? start..<min(end + 1, length) : 0..<0
        case let (start?, nil): return start < length ? start..<length : 0..<0
        case let (nil, suffix?): return suffix > 0 ? max(0, length - suffix)..<length : 0..<0
        default: return nil
        }
    }

    private static func reason(_ status: Int) -> String {
        switch status {
        case 200: return "OK"
        case 204: return "No Content"
        case 206: return "Partial Content"
        case 301: return "Moved Permanently"
        case 302: return "Found"
        case 307: return "Temporary Redirect"
        case 400: return "Bad Request"
        case 401: return "Unauthorized"
        case 403: return "Forbidden"
        case 404: return "Not Found"
        case 416: return "Range Not Satisfiable"
        default: return "Status"
        }
    }

    private final class Once: @unchecked Sendable {
        private let lock = NSLock()
        private var done = false
        func run(_ body: () -> Void) {
            lock.lock()
            guard !done else { lock.unlock(); return }
            done = true
            lock.unlock()
            body()
        }
    }
}
