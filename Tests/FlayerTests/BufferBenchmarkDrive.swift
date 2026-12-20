import Foundation
import Network

/// Serves one synthetic file without mapping it into memory. Network state and pacing run on one queue.
final class BufferBenchmarkDrive: @unchecked Sendable {
    enum Profile: Sendable {
        case steady(bytesPerSecond: Double)
        case alternating(fastBytesPerSecond: Double, fastSeconds: Double,
                         slowBytesPerSecond: Double, slowSeconds: Double)

        fileprivate var isValid: Bool {
            switch self {
            case let .steady(rate):
                return rate.isFinite && rate > 0
            case let .alternating(fast, fastTime, slow, slowTime):
                return [fast, fastTime, slow, slowTime, fast * fastTime + slow * slowTime]
                    .allSatisfy { $0.isFinite && $0 > 0 }
            }
        }

        fileprivate func allowedBytes(at elapsed: Double) -> Double {
            switch self {
            case let .steady(rate):
                return elapsed * rate
            case let .alternating(fast, fastTime, slow, slowTime):
                let period = fastTime + slowTime
                let cycles = (elapsed / period).rounded(.down)
                let phase = elapsed - cycles * period
                return cycles * (fast * fastTime + slow * slowTime)
                    + min(phase, fastTime) * fast + max(0, phase - fastTime) * slow
            }
        }

        fileprivate func elapsed(forAllowedBytes bytes: Double) -> Double {
            switch self {
            case let .steady(rate):
                return bytes / rate
            case let .alternating(fast, fastTime, slow, slowTime):
                let fastBytes = fast * fastTime
                let cycleBytes = fastBytes + slow * slowTime
                let cycles = (bytes / cycleBytes).rounded(.down)
                let remainder = bytes - cycles * cycleBytes
                return cycles * (fastTime + slowTime)
                    + min(remainder, fastBytes) / fast + max(0, remainder - fastBytes) / slow
            }
        }
    }

    struct Request: Sendable, Codable {
        let method: String
        let range: String?
        let startedAt: Double
        let status: Int
        let bodyOffset: Int64?
        let bodyEndExclusive: Int64?
        var finishedAt: Double?
        var bytesSent: Int64 = 0
    }

    struct Snapshot: Sendable {
        /// Only media GET bodies, counted on successful Network.framework send completions.
        let bytesSent: Int64
        let requests: [Request]
        let activeGETCount: Int
    }

    private enum FixtureError: Error {
        case emptyFile, invalidThrottle, alreadyStarted
    }

    private final class Peer: @unchecked Sendable {
        let connection: NWConnection
        var requestIndex: Int?
        var fileHandle: FileHandle?
        var offset: Int64 = 0
        var end: Int64 = 0
        var closed = false

        init(connection: NWConnection) {
            self.connection = connection
        }
    }

    private static let chunkSize = 64 * 1024
    // Catch up delayed ticks without letting a blocked TCP sender accumulate unbounded credit.
    private static let maxCredit = Double(4 * chunkSize)
    private static let mediaPath = "/fixture.mkv"

    let size: Int64
    let etag = "\"buffer-benchmark-v1\""
    let lastModified = "Wed, 01 Jan 2025 00:00:00 GMT"

    private let file: URL
    private let profile: Profile
    private let queue = DispatchQueue(label: "Flayer.Tests.BufferBenchmarkDrive")
    private let queueKey = DispatchSpecificKey<Bool>()
    private var listener: NWListener?
    private var port: UInt16 = 0
    private var starting = false
    private var stopped = false
    private var profileEpoch: Double?
    private var pacedBytes: Double = 0
    private var peers: [ObjectIdentifier: Peer] = [:]
    private var requests: [Request] = []
    private let starts = AsyncStream.makeStream(of: Request.self, bufferingPolicy: .bufferingNewest(16))
    private let completions = AsyncStream.makeStream(of: Request.self, bufferingPolicy: .bufferingNewest(16))

    init(file: URL, profile: Profile) throws {
        guard profile.isValid else { throw FixtureError.invalidThrottle }
        guard let count = try file.resourceValues(forKeys: [.fileSizeKey]).fileSize, count > 0 else {
            throw FixtureError.emptyFile
        }
        self.file = file
        self.size = Int64(count)
        self.profile = profile
        queue.setSpecific(key: queueKey, value: true)
    }

    deinit { stop() }

    func start() async throws -> URL {
        try onQueue {
            guard !starting, listener == nil, !stopped else { throw FixtureError.alreadyStarted }
            starting = true
        }
        defer { onQueue { starting = false } }
        let (created, assignedPort) = try await RemoteCacheWiringTests.startNonEphemeralListener(on: queue) { [weak self] connection in
            guard let self else { connection.cancel(); return }
            self.accept(connection)
        }
        return try onQueue {
            guard !stopped else {
                created.cancel()
                throw CancellationError()
            }
            listener = created
            port = assignedPort
            return URL(string: "http://127.0.0.1:\(assignedPort)/")!
        }
    }

    var fileURL: URL {
        onQueue { URL(string: "http://127.0.0.1:\(port)\(Self.mediaPath)")! }
    }

    var startedRequests: AsyncStream<Request> { starts.stream }
    var finishedRequests: AsyncStream<Request> { completions.stream }

    func stop() {
        onQueue {
            stopped = true
            listener?.cancel()
            listener = nil
            for peer in Array(peers.values) { finish(peer) }
            starts.continuation.finish()
            completions.continuation.finish()
        }
    }

    func snapshot() -> Snapshot {
        onQueue {
            let transfers = requests.filter { $0.method == "GET" && $0.bodyOffset != nil }
            return Snapshot(bytesSent: transfers.reduce(0) { $0 + $1.bytesSent }, requests: requests,
                            activeGETCount: transfers.filter { $0.finishedAt == nil }.count)
        }
    }

    private func onQueue<T>(_ body: () throws -> T) rethrows -> T {
        if DispatchQueue.getSpecific(key: queueKey) == true { return try body() }
        return try queue.sync(execute: body)
    }

    private func accept(_ connection: NWConnection) {
        guard !stopped else { connection.cancel(); return }
        let peer = Peer(connection: connection)
        peers[ObjectIdentifier(connection)] = peer
        connection.stateUpdateHandler = { [weak self, weak peer] state in
            guard let self, let peer else { return }
            switch state {
            case .failed, .cancelled: self.finish(peer)
            default: break
            }
        }
        connection.start(queue: queue)
        receiveRequest(peer, pending: Data())
    }

    private func receiveRequest(_ peer: Peer, pending: Data) {
        peer.connection.receive(minimumIncompleteLength: 1, maximumLength: 16 * 1024) { [weak self, weak peer] chunk, _, complete, error in
            guard let self, let peer, !peer.closed else { return }
            let bytes = pending + (chunk ?? Data())
            if let request = LoopbackHTTPServer.parse(bytes) {
                self.respond(to: request, on: peer)
            } else if complete || error != nil || bytes.count >= 16 * 1024 {
                self.finish(peer)
            } else {
                self.receiveRequest(peer, pending: bytes)
            }
        }
    }

    private func respond(to request: LoopbackHTTPServer.Request, on peer: Peer) {
        peer.connection.receive(minimumIncompleteLength: 1, maximumLength: 1) { [weak self, weak peer] _, _, complete, error in
            guard let self, let peer else { return }
            if complete || error != nil { self.finish(peer) }
        }
        var headers: [String: String] = [:]
        var body = Data()
        var media: Range<Int64>?
        let status: Int
        let reason: String
        switch (request.method, request.path) {
        case ("PROPFIND", "/"), ("PROPFIND", Self.mediaPath):
            (status, reason) = (207, "Multi-Status")
            headers["Content-Type"] = "application/xml; charset=utf-8"
            body = properties(root: request.path == "/", includeChildren: request.header("Depth") != "0")
        case ("GET", Self.mediaPath), ("HEAD", Self.mediaPath):
            headers = ["Accept-Ranges": "bytes", "ETag": etag, "Last-Modified": lastModified,
                       "Content-Type": "video/x-matroska"]
            if request.method == "GET", let rawRange = request.header("Range") {
                if let range = byteRange(rawRange) {
                    (status, reason) = (206, "Partial Content")
                    media = range
                    headers["Content-Range"] = "bytes \(range.lowerBound)-\(range.upperBound - 1)/\(size)"
                } else {
                    (status, reason) = (416, "Range Not Satisfiable")
                    headers["Content-Range"] = "bytes */\(size)"
                }
            } else {
                (status, reason) = (200, "OK")
                if request.method == "GET" { media = 0..<size }
                else { headers["Content-Length"] = String(size) }
            }
        default:
            (status, reason) = (404, "Not Found")
        }

        peer.requestIndex = requests.count
        let recorded = Request(method: request.method, range: request.header("Range"), startedAt: Self.now,
                               status: status, bodyOffset: media?.lowerBound, bodyEndExclusive: media?.upperBound)
        requests.append(recorded)
        starts.continuation.yield(recorded)
        headers["Content-Length"] = headers["Content-Length"] ?? String(media.map { $0.upperBound - $0.lowerBound } ?? Int64(body.count))
        headers["Connection"] = "close"
        var wire = Data("HTTP/1.1 \(status) \(reason)\r\n".utf8)
        for (key, value) in headers { wire.append(contentsOf: "\(key): \(value)\r\n".utf8) }
        wire.append(contentsOf: "\r\n".utf8)

        guard let media else {
            let bodyCount = body.count
            wire.append(body)
            peer.connection.send(content: wire, contentContext: .finalMessage, isComplete: true,
                                 completion: .contentProcessed { [weak self, weak peer] error in
                guard let self, let peer else { return }
                if error == nil { self.count(bodyCount, on: peer) }
                self.finish(peer)
            })
            return
        }
        do {
            let handle = try FileHandle(forReadingFrom: file)
            peer.fileHandle = handle
            try handle.seek(toOffset: UInt64(media.lowerBound))
        } catch {
            finish(peer)
            return
        }
        peer.offset = media.lowerBound
        peer.end = media.upperBound
        peer.connection.send(content: wire, completion: .contentProcessed { [weak self, weak peer] error in
            guard let self, let peer else { return }
            if error == nil { self.sendChunk(to: peer) }
            else { self.finish(peer) }
        })
    }

    private func byteRange(_ header: String) -> Range<Int64>? {
        guard header.lowercased().hasPrefix("bytes=") else { return nil }
        let pieces = header.dropFirst(6).split(separator: "-", maxSplits: 1, omittingEmptySubsequences: false)
        guard pieces.count == 2 else { return nil }
        if pieces[0].isEmpty {
            guard let suffix = Int64(pieces[1]), suffix > 0 else { return nil }
            return max(0, size - suffix)..<size
        }
        guard let first = Int64(pieces[0]), first >= 0, first < size else { return nil }
        if pieces[1].isEmpty { return first..<size }
        guard let last = Int64(pieces[1]), last >= first else { return nil }
        return first..<(min(last, size - 1) + 1)
    }

    private func properties(root: Bool, includeChildren: Bool) -> Data {
        let collection = """
        <D:response><D:href>/</D:href><D:propstat><D:prop><D:resourcetype><D:collection/></D:resourcetype></D:prop><D:status>HTTP/1.1 200 OK</D:status></D:propstat></D:response>
        """
        let media = """
        <D:response><D:href>\(Self.mediaPath)</D:href><D:propstat><D:prop><D:resourcetype/><D:getcontentlength>\(size)</D:getcontentlength><D:getetag>\(etag)</D:getetag><D:getlastmodified>\(lastModified)</D:getlastmodified></D:prop><D:status>HTTP/1.1 200 OK</D:status></D:propstat></D:response>
        """
        let rows = root ? collection + (includeChildren ? media : "") : media
        return Data("<?xml version=\"1.0\" encoding=\"utf-8\"?><D:multistatus xmlns:D=\"DAV:\">\(rows)</D:multistatus>".utf8)
    }

    private static var now: Double { ProcessInfo.processInfo.systemUptime }

    private func sendChunk(to peer: Peer) {
        guard !peer.closed, let handle = peer.fileHandle else { return }
        let count = Int(min(Int64(Self.chunkSize), peer.end - peer.offset))
        let now = Self.now
        let epoch = profileEpoch ?? now
        profileEpoch = epoch
        let allowed = profile.allowedBytes(at: now - epoch)
        pacedBytes = max(pacedBytes, allowed - Self.maxCredit)
        let next = pacedBytes + Double(count)
        if next > allowed {
            // All requests share this byte budget, including probes and reopened streams.
            let delay = max(0, epoch + profile.elapsed(forAllowedBytes: next) - now)
            queue.asyncAfter(deadline: .now() + delay) { [weak self, weak peer] in
                guard let self, let peer else { return }
                self.sendChunk(to: peer)
            }
            return
        }
        guard let data = try? handle.read(upToCount: count), data.count == count else {
            finish(peer)
            return
        }
        pacedBytes = next
        peer.offset += Int64(count)
        let last = peer.offset == peer.end
        peer.connection.send(content: data, contentContext: last ? .finalMessage : .defaultMessage, isComplete: true,
                             completion: .contentProcessed { [weak self, weak peer] error in
            guard let self, let peer else { return }
            if error == nil { self.count(count, on: peer) }
            if last || error != nil { self.finish(peer) }
            else { self.sendChunk(to: peer) }
        })
    }

    private func count(_ bytes: Int, on peer: Peer) {
        guard let index = peer.requestIndex else { return }
        requests[index].bytesSent += Int64(bytes)
    }

    private func finish(_ peer: Peer) {
        guard !peer.closed else { return }
        peer.closed = true
        if let index = peer.requestIndex {
            requests[index].finishedAt = Self.now
            completions.continuation.yield(requests[index])
        }
        try? peer.fileHandle?.close()
        peer.fileHandle = nil
        peer.connection.cancel()
        peers.removeValue(forKey: ObjectIdentifier(peer.connection))
    }
}
