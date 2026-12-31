import Darwin
import Foundation
import Network

/// One private HTTP endpoint for a single extraction. Only URLs registered by this relay
/// (the selected stream and a VOD playlist's references) can be requested by the child.
final class LoopbackAudioRelay: @unchecked Sendable {
    private let queue = DispatchQueue(label: "Flayer.AudioRelay")
    private let listener: NWListener
    private let token = UUID().uuidString
    private let origin: URL
    private let headers: [String: String]
    private let requireFiniteLength: Bool
    private let reauthorize: (@Sendable (MediaSource) throws -> MediaSource)?
    private let onBodyDelivered: (@Sendable (Int) -> Void)?
    private let onProgress: (@Sendable (Progress) -> Void)?
    private var meter: ProgressMeter
    private var ready: CheckedContinuation<URL, Error>?
    private var base: URL?
    private var rootPath: String?
    private var resources: [String: URL] = [:]
    private var connections: [ObjectIdentifier: NWConnection] = [:]
    private var transfers: [ObjectIdentifier: Transfer] = [:]
    private let meterLock = NSLock()
    private let bodyStateLock = NSLock()
    private var bodyBytesReceived: Int64 = 0
    private var deliveredBodyPrefix = false
    private var earlyBodyEnd = false
    private var closed = false
    private var lastFailure: AudioExtractionError?
    /// Test seam, default false and set by no app code: when true the transfers ignore `didReceive data`, so the
    /// library has the body bytes (task metrics) but none are delivered. Read once when the relay is created.
    @TaskLocal static var dropDataCallbacksForTesting = false
    private let dropData = LoopbackAudioRelay.dropDataCallbacksForTesting

    /// A test-only observation point on the relay queue, captured when this relay is created.
    @TaskLocal static var beforeReadyResumeForTesting: (@Sendable () -> Void)? = nil
    private let beforeReadyResume = LoopbackAudioRelay.beforeReadyResumeForTesting

    init(upstream: URL, headers: [String: String], requireFiniteLength: Bool = false,
         clock: @escaping @Sendable () -> TimeInterval = { ProcessInfo.processInfo.systemUptime },
         authorize: (@Sendable (MediaSource) throws -> MediaSource)? = nil,
         onBodyDelivered: (@Sendable (Int) -> Void)? = nil, onProgress: (@Sendable (Progress) -> Void)? = nil) throws {
        guard let components = URLComponents(url: upstream, resolvingAgainstBaseURL: true),
              let url = Self.withoutUserInfo(components) else { throw AudioExtractionError.network }
        origin = url
        var validated: [String: String] = [:]
        let fieldName = CharacterSet(charactersIn: "!#$%&'*+-.^_`|~0123456789abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ")
        for (name, value) in headers {
            guard !name.isEmpty, name.unicodeScalars.allSatisfy(fieldName.contains),
                  !value.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains) else {
                throw AudioExtractionError.network
            }
            validated[name.lowercased()] = value
        }
        if let user = components.user, validated["authorization"] == nil {
            let credential = Data((user + ":" + (components.password ?? "")).utf8).base64EncodedString()
            validated["authorization"] = "Basic " + credential
        }
        self.headers = validated
        self.requireFiniteLength = requireFiniteLength
        self.reauthorize = authorize
        self.onBodyDelivered = onBodyDelivered
        self.onProgress = onProgress
        meter = ProgressMeter(clock: clock)
        let parameters = NWParameters.tcp
        do {
            parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: try RelayListenPort.next(.audio))
            listener = try NWListener(using: parameters)
        } catch { throw AudioExtractionError.network }
    }

    deinit { listener.cancel() }

    func start() async throws -> URL {
        try await withTaskCancellationHandler {
            try Task.checkCancellation()
            let endpoint: URL = try await withCheckedThrowingContinuation { continuation in
                queue.async {
                    guard !self.closed else { continuation.resume(throwing: CancellationError()); return }
                    self.ready = continuation
                    self.listener.stateUpdateHandler = { [weak self] state in self?.listenerState(state) }
                    self.listener.newConnectionHandler = { [weak self] connection in
                        guard let self else { connection.cancel(); return }
                        self.accept(connection)
                    }
                    self.listener.start(queue: self.queue)
                }
            }
            try Task.checkCancellation()
            return endpoint
        } onCancel: { cancel() }
    }

    func close() {
        queue.sync { closeOnQueue() }
    }

    func cancel() {
        // The cancelling thread can hold Swift's task-status lock while this queue is
        // resuming the same task. Hand off cleanup without synchronously waiting for it.
        queue.async { self.closeOnQueue() }
    }

    private func closeOnQueue() {
        guard !closed else { return }
        closed = true
        let pending = ready
        ready = nil
        listener.cancel()
        pending?.resume(throwing: CancellationError())
        for transfer in transfers.values { transfer.cancel() }
        for connection in connections.values { connection.cancel() }
        transfers.removeAll()
        connections.removeAll()
        resources.removeAll()
    }

    var failure: AudioExtractionError? { queue.sync { lastFailure } }

    var bodyEndedEarly: Bool {
        bodyStateLock.withLock { earlyBodyEnd && !deliveredBodyPrefix }
    }

    private func noteBodyBytes(_ count: Int, complete: Bool = false) {
        guard count > 0 || complete else { return }
        bodyStateLock.withLock {
            bodyBytesReceived = bodyBytesReceived > Int64.max - Int64(count) ? Int64.max : bodyBytesReceived + Int64(count)
            if bodyBytesReceived >= 4 || (complete && bodyBytesReceived > 0) {
                deliveredBodyPrefix = true
                earlyBodyEnd = false
            }
        }
    }

    private func noteEarlyBodyEnd() {
        bodyStateLock.withLock {
            if !deliveredBodyPrefix { earlyBodyEnd = true }
        }
    }

    private func listenerState(_ state: NWListener.State) {
        guard let ready else { return }
        switch state {
        case .ready:
            self.ready = nil
            guard let port = listener.port, let base = URL(string: "http://127.0.0.1:\(port.rawValue)"),
                  let root = register(origin, base: base) else {
                ready.resume(throwing: AudioExtractionError.network)
                return
            }
            self.base = base
            rootPath = root.path
            beforeReadyResume?()
            ready.resume(returning: root)
        case .failed, .cancelled, .waiting:
            self.ready = nil
            ready.resume(throwing: AudioExtractionError.network)
        default: break
        }
    }

    private func register(_ url: URL, base: URL, fallbackExtension: String = "ts") -> URL? {
        guard resources.count < 100_000 else { return nil }
        let supported = ["m3u8", "m4a", "aac", "ts", "m4s", "mp4", "mp3", "webm", "wav", "key", "vtt", "cmfa", "cmfv"]
        let ext = url.pathExtension.lowercased()
        let suffix = supported.contains(ext) ? ext : fallbackExtension
        let local = base.appendingPathComponent(token).appendingPathComponent("\(resources.count).\(suffix)")
        resources[local.path] = url
        return local
    }

    private func accept(_ connection: NWConnection) {
        guard !closed, connections.count < 16 else { connection.cancel(); return }
        let id = ObjectIdentifier(connection)
        connections[id] = connection
        connection.stateUpdateHandler = { [weak self, weak connection] state in
            guard let self, let connection else { return }
            switch state {
            case .failed, .cancelled: self.remove(connection)
            default: break
            }
        }
        connection.start(queue: queue)
        readRequest(connection, Data())
    }

    private func remove(_ connection: NWConnection) {
        let id = ObjectIdentifier(connection)
        connections.removeValue(forKey: id)
        transfers.removeValue(forKey: id)?.cancel()
    }

    private func readRequest(_ connection: NWConnection, _ pending: Data) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 16 * 1024) { [weak self] data, _, end, error in
            guard let self, !self.closed, error == nil else { connection.cancel(); return }
            let bytes = pending + (data ?? Data())
            if let endOfHeader = bytes.range(of: Data("\r\n\r\n".utf8)), endOfHeader.upperBound <= 16 * 1024 {
                self.forward(String(decoding: bytes[..<endOfHeader.lowerBound], as: UTF8.self), connection)
            } else if !end, bytes.count < 16 * 1024 {
                self.readRequest(connection, bytes)
            } else { connection.cancel() }
        }
    }

    private func forward(_ text: String, _ connection: NWConnection) {
        let lines = text.components(separatedBy: "\r\n")
        let first = lines.first?.split(separator: " ") ?? []
        guard first.count == 3, first[0] == "GET" || first[0] == "HEAD",
              let upstream = resources[String(first[1])] else {
            connection.send(content: Data("HTTP/1.1 404 Not Found\r\nContent-Length: 0\r\nConnection: close\r\n\r\n".utf8),
                            completion: .contentProcessed { _ in connection.cancel() })
            return
        }
        var request = URLRequest(url: upstream)
        request.httpMethod = String(first[0])
        let range = lines.dropFirst().compactMap { line -> String? in
            guard let colon = line.firstIndex(of: ":"), line[..<colon].lowercased() == "range" else { return nil }
            let value = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
            guard value.range(of: #"^bytes=(?:[0-9]+-[0-9]*|-[0-9]+)$"#, options: .regularExpression) != nil else { return nil }
            return value
        }.first
        request.setValue(range, forHTTPHeaderField: "Range")
        do {
            try authorize(&request)
        } catch {
            recordOnQueue(.network)
            connection.send(content: Data("HTTP/1.1 502 Relay\r\nConnection: close\r\nContent-Length: 0\r\n\r\n".utf8),
                            completion: .contentProcessed { _ in connection.cancel() })
            return
        }
        let transfer = Transfer(relay: self, connection: connection, request: request, isRoot: String(first[1]) == rootPath)
        transfers[ObjectIdentifier(connection)] = transfer
        start(transfer, request: transfer.request)
    }

    /// Confined to the relay queue. Every local connection owns its own hardened session, and with it its own
    /// serial delegate queue. Sharing one session would let a connection whose local socket is not being read
    /// (FFmpeg opens a seek's connection before it closes the previous one) block the callbacks of every other
    /// connection while it waits for a send acknowledgement. A resumed request reuses the transfer's session.
    private func start(_ transfer: Transfer, request: URLRequest) {
        guard !closed, transfers[ObjectIdentifier(transfer.connection)] === transfer else { return }
        if transfer.session == nil {
            let configuration = BoundedHTTPTransfer.hardenedConfiguration(timeout: 30)
            // The relay's active extraction can last longer than the bounded downloader's 10-minute budget.
            configuration.timeoutIntervalForResource = AudioExtractor.absoluteLimit
            // A private origin can refer to other private HTTP endpoints, including from HTTPS.
            // A session-wide proxy must never receive those plaintext requests.
            if origin.scheme?.lowercased() == "http" || Self.isPrivateHost(origin.host) {
                configuration.connectionProxyDictionary = [:]
            } else {
                WebDAVClient.applyProxy(WebDAVClient.proxyURL, to: configuration, for: request)
            }
            transfer.session = URLSession(configuration: configuration,
                                          delegate: SessionDelegate(transfer: transfer, dropData: dropData), delegateQueue: nil)
        }
        guard let session = transfer.session else { return }
        let task = session.dataTask(with: request)
        transfer.task = task
        task.resume()
    }

    struct Progress: Equatable, Sendable {
        var bytesReceived: Int64 = 0
        var contiguousBytes: Int64 = 0
        var totalBytes: Int64?
        var bytesPerSecond: Double = 0
    }

    /// Range bookkeeping covers only byte offsets. No media data is retained here.
    struct ProgressMeter {
        private let clock: @Sendable () -> TimeInterval
        private var ranges: [Range<Int64>] = []
        private var delivered: Int64 = 0
        private var samples: [(time: TimeInterval, delivered: Int64)] = []
        private var snapshot = Progress()
        private var emitted: Progress?
        private var lastUpdate: TimeInterval?
        private static let window: TimeInterval = 5
        private static let interval: TimeInterval = 0.25

        init(clock: @escaping @Sendable () -> TimeInterval) { self.clock = clock }

        mutating func receiving(totalBytes: Int64?) -> Progress? {
            if let totalBytes, totalBytes >= 0 { snapshot.totalBytes = totalBytes }
            return report(now: clock(), force: snapshot.totalBytes != emitted?.totalBytes)
        }

        mutating func received(offset: Int64?, count: Int) -> Progress? {
            guard count > 0 else { return nil }
            let now = clock()
            if samples.isEmpty { samples.append((now, delivered)) }
            delivered += Int64(count)
            if let offset, offset >= 0, offset <= Int64.max - Int64(count) {
                addCoverage(offset..<(offset + Int64(count)))
            } else {
                snapshot.bytesReceived += Int64(count)
            }
            let firstProgress = emitted?.bytesReceived == 0
            let reachedEnd = snapshot.contiguousBytes == snapshot.totalBytes
                && snapshot.contiguousBytes != emitted?.contiguousBytes
            return report(now: now, force: firstProgress || reachedEnd)
        }

        private mutating func addCoverage(_ range: Range<Int64>) {
            let first = ranges.firstIndex { $0.upperBound >= range.lowerBound } ?? ranges.count
            var last = first
            var lower = range.lowerBound, upper = range.upperBound
            var previousBytes: Int64 = 0
            while last < ranges.count, ranges[last].lowerBound <= upper {
                lower = min(lower, ranges[last].lowerBound)
                upper = max(upper, ranges[last].upperBound)
                previousBytes += ranges[last].upperBound - ranges[last].lowerBound
                last += 1
            }
            // Bound sparse metadata even when a source provokes thousands of tiny distant reads.
            guard first < last || ranges.count < 4_096 else { return }
            ranges.replaceSubrange(first..<last, with: [lower..<upper])
            snapshot.bytesReceived += (upper - lower) - previousBytes
            if ranges.first?.lowerBound == 0 { snapshot.contiguousBytes = ranges[0].upperBound }
        }

        private mutating func report(now: TimeInterval, force: Bool) -> Progress? {
            if samples.isEmpty { samples.append((now, delivered)) }
            guard force || lastUpdate.map({ now - $0 >= Self.interval }) ?? true else { return nil }
            while samples.count > 1, samples[1].time <= now - Self.window { samples.removeFirst() }
            if let first = samples.first, now > first.time, delivered > first.delivered {
                snapshot.bytesPerSecond = Double(delivered - first.delivered) / (now - first.time)
            } else { snapshot.bytesPerSecond = 0 }
            if samples.last?.time != now { samples.append((now, delivered)) }
            guard snapshot != emitted else { return nil }
            lastUpdate = now
            emitted = snapshot
            return snapshot
        }
    }

    // Called from the delegate queues of several transfer sessions, so the meter is guarded by a lock.
    private func receiveHeader(totalBytes: Int64?) {
        guard let onProgress else { return }
        let progress = meterLock.withLock { meter.receiving(totalBytes: totalBytes) }
        if let progress { onProgress(progress) }
    }

    private func deliver(offset: Int64?, count: Int) {
        onBodyDelivered?(count)
        guard let onProgress else { return }
        let progress = meterLock.withLock { meter.received(offset: offset, count: count) }
        if let progress { onProgress(progress) }
    }

    private func authorize(_ request: inout URLRequest) throws {
        guard let url = request.url else {
            if reauthorize != nil { throw AudioExtractionError.network }
            request.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
            request.httpShouldHandleCookies = false
            return
        }
        let reserved = ["host", "range", "connection", "content-length", "transfer-encoding", "accept-encoding"]
        if Self.sameOrigin(origin, url) {
            var requestHeaders = headers
            if let reauthorize {
                var candidate = MediaSource(url: url, kind: .url)
                candidate.headers = headers
                let updated = try reauthorize(candidate)
                requestHeaders = [:]
                for (name, value) in updated.headers {
                    requestHeaders[name.lowercased()] = value
                }
            }
            for (name, value) in requestHeaders where !reserved.contains(name) {
                request.setValue(value, forHTTPHeaderField: name)
            }
        } else if let reauthorize {
            // Cross-origin request: never sends drive credentials; still allow the authorizer to inspect the target.
            _ = try reauthorize(MediaSource(url: url, kind: .url))
        }
        request.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
        request.httpShouldHandleCookies = false
    }

    private static func sameOrigin(_ lhs: URL, _ rhs: URL) -> Bool {
        let scheme = lhs.scheme?.lowercased()
        let port = scheme == "https" ? 443 : 80
        return scheme == rhs.scheme?.lowercased() && lhs.host?.lowercased() == rhs.host?.lowercased()
            && (lhs.port ?? port) == (rhs.port ?? port)
    }

    private static func withoutUserInfo(_ original: URLComponents) -> URL? {
        var components = original
        guard let scheme = components.scheme?.lowercased(), scheme == "http" || scheme == "https",
              components.host?.isEmpty == false else { return nil }
        components.user = nil
        components.password = nil
        components.fragment = nil
        return components.url
    }

    private func permitted(_ target: URL?, relativeTo current: URL) -> URL? {
        guard let target, let components = URLComponents(url: target.absoluteURL, resolvingAgainstBaseURL: true),
              components.user == nil, components.password == nil,
              let url = Self.withoutUserInfo(components) else { return nil }
        return Self.admits(url, origin: origin, current: current) ? url : nil
    }

    /// Whether a URL reached through a playlist or a redirect may be fetched. authorize restores the original
    /// headers only to requests sent to the original origin, so nothing secret goes elsewhere. Beyond that:
    /// - the same origin as the document that referenced it is always fine;
    /// - another origin must use https (signed CDN addresses), and must not be a loopback, link-local, private-range
    ///   or single-label host, because a public page must not make this process fetch from the user's own machine or
    ///   network. When the original origin is itself such a host (a NAS on the LAN), other such hosts are allowed,
    ///   over plain http as well.
    static func admits(_ url: URL, origin: URL, current: URL) -> Bool {
        if sameOrigin(current, url) { return true }
        let originIsPrivate = isPrivateHost(origin.host)
        let targetIsPrivate = isPrivateHost(url.host)
        if url.scheme?.lowercased() == "https" { return originIsPrivate || !targetIsPrivate }
        return originIsPrivate && targetIsPrivate && url.scheme?.lowercased() == "http"
    }

    /// Loopback, link-local, RFC 1918, carrier-grade NAT and unique-local addresses, "localhost", mDNS ".local" names
    /// and single-label host names. Host names that resolve to such addresses are not detected here.
    static func isPrivateHost(_ host: String?) -> Bool {
        guard var name = host?.lowercased(), !name.isEmpty else { return true }
        if name.hasPrefix("["), name.hasSuffix("]") { name = String(name.dropFirst().dropLast()) }
        if name.hasSuffix(".") { name.removeLast() }
        var v4 = in_addr()
        // Match the legacy IPv4 spellings accepted by the networking stack as well as dotted quads.
        if inet_aton(name, &v4) == 1 { return isPrivate(v4: UInt32(bigEndian: v4.s_addr)) }
        var v6 = in6_addr()
        if inet_pton(AF_INET6, name, &v6) == 1 {
            let bytes = withUnsafeBytes(of: &v6) { Array($0) }
            if bytes.dropLast().allSatisfy({ $0 == 0 }) && (bytes.last == 0 || bytes.last == 1) { return true }
            if bytes[0] == 0xfe && bytes[1] & 0xc0 == 0x80 { return true }
            if bytes[0] & 0xfe == 0xfc { return true }
            if bytes[0..<10].allSatisfy({ $0 == 0 }) && bytes[10] == 0xff && bytes[11] == 0xff {
                return isPrivate(v4: UInt32(bytes[12]) << 24 | UInt32(bytes[13]) << 16 | UInt32(bytes[14]) << 8 | UInt32(bytes[15]))
            }
            return false
        }
        return name == "localhost" || name.hasSuffix(".localhost") || name.hasSuffix(".local") || !name.contains(".")
    }

    private static func isPrivate(v4 address: UInt32) -> Bool {
        let first = address >> 24, second = (address >> 16) & 0xff
        switch first {
        case 0, 10, 127: return true
        case 100: return second >= 64 && second <= 127
        case 169: return second == 254
        case 172: return second >= 16 && second <= 31
        case 192: return second == 168
        default: return false
        }
    }

    private func recordOnQueue(_ failure: AudioExtractionError) {
        guard !closed else { return }
        if lastFailure == nil || failure == .expired || failure == .live { lastFailure = failure }
    }

    private func record(_ failure: AudioExtractionError) {
        queue.sync { recordOnQueue(failure) }
    }

    private func rewritePlaylist(_ data: Data, at upstream: URL) throws -> Data {
        guard let text = String(data: data, encoding: .utf8), text.hasPrefix("#EXTM3U") else {
            throw AudioExtractionError.network
        }
        let lines = text.components(separatedBy: .newlines)
        let master = lines.contains { $0.hasPrefix("#EXT-X-STREAM-INF:") || $0.hasPrefix("#EXT-X-I-FRAME-STREAM-INF:") }
        guard master || lines.contains(where: { $0.trimmingCharacters(in: .whitespaces) == "#EXT-X-ENDLIST" }) else {
            throw AudioExtractionError.live
        }
        let quotedURI = try NSRegularExpression(pattern: #"\bURI="([^"]+)""#)
        return try queue.sync {
            guard !closed, let base else { throw CancellationError() }
            func local(_ value: String, extension fallback: String) throws -> String {
                guard let url = permitted(URL(string: value, relativeTo: upstream), relativeTo: upstream),
                      let local = register(url, base: base, fallbackExtension: fallback) else {
                    throw AudioExtractionError.network
                }
                return local.absoluteString
            }
            let rewritten = try lines.map { raw -> String in
                var line = raw.trimmingCharacters(in: .whitespaces)
                if line.isEmpty { return line }
                if !line.hasPrefix("#") { return try local(line, extension: master ? "m3u8" : "ts") }
                if line.hasPrefix("#EXT-X-CONTENT-STEERING:") { return "" }
                if line.hasPrefix("#EXT") {
                    let regexMatches = quotedURI.matches(in: line, range: NSRange(line.startIndex..., in: line))
                    for match in regexMatches.reversed() {
                        guard let range = Range(match.range(at: 1), in: line) else { continue }
                        let suffix: String
                        if line.hasPrefix("#EXT-X-KEY:") || line.hasPrefix("#EXT-X-SESSION-KEY:") { suffix = "key" }
                        else { suffix = master || line.hasPrefix("#EXT-X-RENDITION-REPORT:") ? "m3u8" : "ts" }
                        let replacement = try local(String(line[range]), extension: suffix)
                        line.replaceSubrange(range, with: replacement)
                    }
                }
                return line
            }
            return Data(rewritten.joined(separator: "\n").utf8)
        }
    }

    /// Routes the ordered callbacks of one transfer's session to that transfer.
    private final class SessionDelegate: NSObject, URLSessionDataDelegate, @unchecked Sendable {
        private weak var transfer: Transfer?
        private let dropData: Bool

        init(transfer: Transfer, dropData: Bool = false) {
            self.transfer = transfer
            self.dropData = dropData
        }

        func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                        newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
            completionHandler(transfer?.redirect(response, to: request.url))
        }

        func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
                        completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
            completionHandler(transfer?.receive(response) ?? .cancel)
        }

        func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
            guard !dropData else { return }
            transfer?.receive(data, task: dataTask)
        }

        func urlSession(_ session: URLSession, task: URLSessionTask, didFinishCollecting metrics: URLSessionTaskMetrics) {
            transfer?.recordWireBytes(metrics.transactionMetrics.last?.countOfResponseBodyBytesReceived ?? 0)
        }

        func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
            transfer?.complete(error: error)
        }
    }

    /// One local HTTP response. Waiting for its socket's send acknowledgement bounds the buffered body and
    /// makes the resume offset exactly the bytes already handed to the local transport.
    private final class Transfer: @unchecked Sendable {
        private weak var relay: LoopbackAudioRelay?
        let connection: NWConnection
        let request: URLRequest
        private let isRoot: Bool
        // Only the relay queue accesses the transfer's URLSession and its current task.
        var session: URLSession?
        var task: URLSessionDataTask?
        private let sendLock = NSLock()
        private var pendingSend: DispatchSemaphore?
        private var sendSucceeded = false
        private var cancelled = false
        // The session's delegate queue owns transfer response and resume state.
        private var redirects = 0
        private var resumeRequest: URLRequest?
        private var bodyRange: BodyRange?
        private var expectedEnd: Int64?
        private var delivered: Int64 = 0
        private var requiredPrefix = 0
        private var receivedBytes = 0
        /// Body bytes the library received for the task's last transaction (task metrics, delivered before
        /// `didCompleteWithError`); used only for the "ended before the prefix" decision.
        private var wireBytes = 0
        private var playlistURL: URL?
        private var playlist = Data()
        private var sniffing: HTTPURLResponse?
        private var prefix = Data()
        private var chunked = false
        private var responded = false
        private var refused = false

        private struct BodyRange {
            let start: Int64
            let end: Int64?
            let total: Int64?
            let resumable: Bool
            let validator: String?
            let url: URL

            init?(_ response: HTTPURLResponse) {
                let encoding = response.value(forHTTPHeaderField: "Content-Encoding")?.lowercased() ?? "identity"
                guard encoding == "identity", let url = response.url else { return nil }
                self.url = url
                let length = response.value(forHTTPHeaderField: "Content-Length").flatMap(Int64.init)
                if response.statusCode == 206 {
                    guard let value = response.value(forHTTPHeaderField: "Content-Range")?.lowercased(),
                          value.hasPrefix("bytes ") else { return nil }
                    let parts = value.dropFirst(6).split(separator: "/", omittingEmptySubsequences: false)
                    guard parts.count == 2 else { return nil }
                    let bounds = parts[0].split(separator: "-", omittingEmptySubsequences: false)
                    guard bounds.count == 2, let lower = Int64(bounds[0]), let upper = Int64(bounds[1]),
                          lower >= 0, upper >= lower, upper < Int64.max,
                          length.map({ $0 == upper - lower + 1 }) ?? true else { return nil }
                    let size = Int64(parts[1])
                    guard (size.map { upper < $0 } ?? (parts[1] == "*")) else { return nil }
                    start = lower
                    end = upper + 1
                    total = size
                    resumable = true
                } else {
                    start = 0
                    end = length.flatMap { $0 >= 0 ? $0 : nil }
                    total = end
                    resumable = response.value(forHTTPHeaderField: "Accept-Ranges")?
                        .split(separator: ",").contains { $0.trimmingCharacters(in: .whitespaces).lowercased() == "bytes" } == true
                }
                if let tag = response.value(forHTTPHeaderField: "ETag"), tag.hasPrefix("\"") {
                    validator = tag
                } else {
                    validator = response.value(forHTTPHeaderField: "Last-Modified")
                }
            }
        }

        init(relay: LoopbackAudioRelay, connection: NWConnection, request: URLRequest, isRoot: Bool) {
            self.relay = relay
            self.connection = connection
            self.request = request
            self.isRoot = isRoot
        }

        func cancel() {
            sendLock.lock()
            cancelled = true
            pendingSend?.signal()
            sendLock.unlock()
            task?.cancel()
            task = nil
            session?.invalidateAndCancel()
            session = nil
        }

        private var isCancelled: Bool { sendLock.lock(); defer { sendLock.unlock() }; return cancelled }

        func redirect(_ response: HTTPURLResponse, to redirected: URL?) -> URLRequest? {
            guard let relay, let current = response.url, redirects < 5,
                  let target = relay.permitted(redirected, relativeTo: current) else { return nil }
            redirects += 1
            var next = URLRequest(url: target)
            next.httpMethod = request.httpMethod
            let active = resumeRequest ?? request
            next.setValue(active.value(forHTTPHeaderField: "Range"), forHTTPHeaderField: "Range")
            if let resumeURL = resumeRequest?.url, LoopbackAudioRelay.sameOrigin(resumeURL, target) {
                next.setValue(active.value(forHTTPHeaderField: "If-Range"), forHTTPHeaderField: "If-Range")
            }
            do {
                try relay.authorize(&next)
            } catch {
                reject(.network, status: 502)
                connection.cancel()
                return nil
            }
            return next
        }

        func receive(_ response: URLResponse) -> URLSession.ResponseDisposition {
            guard !isCancelled, !refused else { return .cancel }
            guard let http = response as? HTTPURLResponse, let url = http.url else {
                reject(.network, status: 502)
                return .cancel
            }
            guard (200...299).contains(http.statusCode) else {
                let expired = [401, 403, 410].contains(http.statusCode)
                reject(expired ? .expired : .network, status: expired ? http.statusCode : 502)
                return .cancel
            }
            if resumeRequest != nil {
                guard http.statusCode == 206, let original = bodyRange, let resumed = BodyRange(http),
                      resumed.start == original.start + delivered,
                      original.end.map({ $0 == resumed.end }) ?? true,
                      original.end != nil || (resumed.total != nil && resumed.total == resumed.end),
                      original.total.map({ $0 == resumed.total }) ?? true,
                      original.validator.map({ $0 == resumed.validator }) ?? true else {
                    if isRoot, requiredPrefix > 0, receivedBytes < requiredPrefix {
                        relay?.noteEarlyBodyEnd()
                    }
                    reject(.network, status: 502)
                    return .cancel
                }
                expectedEnd = resumed.end
                if isRoot { relay?.receiveHeader(totalBytes: resumed.total) }
                return .allow
            }
            let head = request.httpMethod == "HEAD"
            requiredPrefix = head ? 0 : DriveFileBodyFailure.minimumPrefix(in: http)
            receivedBytes = 0
            wireBytes = 0
            if isRoot && !head { relay?.receiveHeader(totalBytes: nil) }
            let mime = http.mimeType?.lowercased() ?? ""
            if !head && (mime.contains("mpegurl") || url.pathExtension.lowercased() == "m3u8") {
                playlistURL = url
                return .allow
            }
            let range = http.value(forHTTPHeaderField: "Content-Range")
            if !head && (range == nil || range?.hasPrefix("bytes 0-") == true) {
                sniffing = http
            } else {
                beginBody(http, head: head)
            }
            if head || refused { connection.cancel() }
            return head || refused ? .cancel : .allow
        }

        private func beginBody(_ http: HTTPURLResponse, head: Bool = false) {
            bodyRange = BodyRange(http)
            expectedEnd = bodyRange?.end
            let size: Int64?
            if http.statusCode == 206 {
                size = http.value(forHTTPHeaderField: "Content-Range")?.split(separator: "/").last.flatMap { Int64($0) }
            } else {
                size = http.value(forHTTPHeaderField: "Content-Length").flatMap { Int64($0) }
            }
            if isRoot && relay?.requireFiniteLength == true && !head && size == nil {
                reject(.live, status: 502)
                return
            }
            if isRoot && !head { relay?.receiveHeader(totalBytes: bodyRange?.total) }
            var responseHeaders: [String: String] = [:]
            for field in ["Content-Range", "Accept-Ranges", "Content-Type"] {
                if let value = http.value(forHTTPHeaderField: field),
                   !value.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains) {
                    responseHeaders[field] = value
                }
            }
            let encoding = http.value(forHTTPHeaderField: "Content-Encoding")?.lowercased() ?? "identity"
            if http.expectedContentLength >= 0 && encoding == "identity" {
                responseHeaders["Content-Length"] = String(http.expectedContentLength)
            } else if !head {
                chunked = true
                responseHeaders["Transfer-Encoding"] = "chunked"
            }
            responded = true
            _ = send(Self.header(status: http.statusCode, fields: responseHeaders))
        }

        private func nextBody(_ data: Data, atEnd: Bool = false) -> Data? {
            guard let sniffing else { return data }
            prefix.append(data)
            guard prefix.count >= 10 || atEnd else { return nil }
            let prefixed = prefix
            prefix.removeAll()
            self.sniffing = nil
            if prefixed.starts(with: "#EXTM3U".utf8) {
                playlistURL = sniffing.url
            }
            else { beginBody(sniffing) }
            return refused ? nil : prefixed
        }

        func recordWireBytes(_ count: Int64) {
            wireBytes = max(0, Int(clamping: count))
        }

        func receive(_ data: Data, task: URLSessionDataTask) {
            guard !isCancelled, !refused else { task.cancel(); return }
            if !data.isEmpty {
                receivedBytes += data.count
                if isRoot { relay?.noteBodyBytes(data.count) }
            }
            guard let data = nextBody(data) else {
                if refused { task.cancel(); connection.cancel() }
                return
            }
            if playlistURL != nil {
                guard data.count <= 4 * 1024 * 1024 - playlist.count else {
                    reject(.network, status: 502)
                    task.cancel()
                    return
                }
                playlist.append(data)
            } else {
                sendBody(data)
            }
        }

        func complete(error: Error?) {
            guard !isCancelled, !refused, (error as? URLError)?.code != .cancelled else {
                connection.cancel()
                return
            }
            if sniffing != nil, let tail = nextBody(Data(), atEnd: true) {
                if playlistURL != nil { playlist = tail }
                else { sendBody(tail) }
            }
            // Bytes the library received but never handed over are a lost connection, not "no data".
            let endedBeforePrefix = isRoot && DriveFileBodyFailure.endedEarly(received: max(receivedBytes, wireBytes),
                                                                              required: requiredPrefix, error: error)
            if error != nil || (expectedEnd.map { delivered < $0 - (bodyRange?.start ?? 0) } ?? false) || endedBeforePrefix {
                if resume() { return }
                if endedBeforePrefix { relay?.noteEarlyBodyEnd() }
                reject(.network, status: 502)
                connection.cancel()
                return
            }
            if isRoot, receivedBytes > 0 { relay?.noteBodyBytes(0, complete: true) }
            if let playlistURL, let relay {
                do {
                    let content = try relay.rewritePlaylist(playlist, at: playlistURL)
                    if send(Self.header(status: 200, fields: ["Content-Type": "application/vnd.apple.mpegurl",
                                                              "Content-Length": String(content.count)]) + content) {
                        relay.deliver(offset: nil, count: content.count)
                    }
                } catch is CancellationError {
                    // The relay has already closed the connection.
                } catch {
                    reject((error as? AudioExtractionError) ?? .network, status: 502)
                }
            } else if chunked {
                _ = send(Data("0\r\n\r\n".utf8))
            }
            connection.cancel()
        }

        private func resume() -> Bool {
            guard let relay, resumeRequest == nil, request.httpMethod == "GET", playlistURL == nil,
                  let range = bodyRange, range.resumable, delivered > 0,
                  range.end.map({ delivered < $0 - range.start }) ?? true else {
                return false
            }
            var next = URLRequest(url: range.url)
            next.httpMethod = "GET"
            let lastByte = range.end.map { String($0 - 1) } ?? ""
            next.setValue("bytes=\(range.start + delivered)-\(lastByte)", forHTTPHeaderField: "Range")
            next.setValue(range.validator, forHTTPHeaderField: "If-Range")
            do {
                try relay.authorize(&next)
            } catch {
                return false
            }
            resumeRequest = next
            redirects = 0
            relay.queue.sync { relay.start(self, request: next) }
            return true
        }

        private func reject(_ failure: AudioExtractionError, status: Int) {
            if !isCancelled { relay?.record(failure) }
            if !responded {
                _ = send(Self.header(status: status, fields: ["Content-Length": "0"]))
            }
            responded = true
            refused = true
        }

        private func send(_ bytes: Data) -> Bool {
            let sent = DispatchSemaphore(value: 0)
            sendLock.lock()
            guard !cancelled else { sendLock.unlock(); return false }
            pendingSend = sent
            sendSucceeded = false
            sendLock.unlock()
            connection.send(content: bytes, completion: .contentProcessed { [self] error in
                sendLock.lock()
                if pendingSend === sent { sendSucceeded = error == nil }
                sendLock.unlock()
                sent.signal()
            })
            sent.wait()
            sendLock.lock()
            pendingSend = nil
            defer { sendLock.unlock() }
            return sendSucceeded && !cancelled
        }

        private func sendBody(_ bytes: Data) {
            guard !bytes.isEmpty else { return }
            if let expectedEnd, let range = bodyRange, Int64(bytes.count) > expectedEnd - range.start - delivered {
                reject(.network, status: 502)
                connection.cancel()
                return
            }
            let packet = chunked ? Data((String(bytes.count, radix: 16) + "\r\n").utf8) + bytes + Data("\r\n".utf8) : bytes
            if send(packet) {
                let offset = isRoot ? bodyRange.map { $0.start + delivered } : nil
                delivered += Int64(bytes.count)
                relay?.deliver(offset: offset, count: bytes.count)
            } else {
                connection.cancel()
            }
        }

        private static func header(status: Int, fields: [String: String]) -> Data {
            let lines = ["HTTP/1.1 \(status) Relay", "Connection: close"] + fields.map { "\($0): \($1)" }
            return Data((lines.joined(separator: "\r\n") + "\r\n\r\n").utf8)
        }
    }
}
