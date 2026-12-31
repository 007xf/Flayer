import Foundation
import Network
import Testing
import os
@testable import Flayer

// MARK: - Deterministic test helpers (no sleeps, no real services)

private extension DrivePictureState {
    var extractedPicture: DrivePicture? {
        if case .picture(let pic) = self { return pic }
        return nil
    }
}

private func syntheticRGBFrame(width: Int = 640, height: Int = 360, seed: UInt8 = 1) -> RGBFrame {
    var pixels = [UInt8](repeating: 0, count: width * height * 3)
    for y in 0..<height {
        for x in 0..<width {
            let i = (y * width + x) * 3
            pixels[i] = UInt8((x &+ Int(seed) &* 37) & 0xFF)
            pixels[i + 1] = UInt8((y &+ Int(seed) &* 53) & 0xFF)
            pixels[i + 2] = UInt8(((x ^ y) &+ Int(seed) &* 17) & 0xFF)
        }
    }
    return RGBFrame(width: width, height: height, pixels: pixels)!
}

private func syntheticOutcome(seed: UInt8 = 1) -> PosterFrameOutcome {
    let frame = syntheticRGBFrame(seed: seed)
    let score = FrameScore(meanLuma: 0.5, contrast: 0.25, saturation: 0.4, sharpness: 0.3,
                           dominantBin: 0.1, rejection: nil, value: 0.8)
    return .chosen(PosterFrameChoice(frame: frame, position: 5, score: score, handling: .sdr, candidates: []))
}

private func collectStates(_ stream: AsyncStream<DrivePictureState>) async -> [DrivePictureState] {
    var states: [DrivePictureState] = []
    for await state in stream { states.append(state) }
    return states
}

private func remoteRequest(driveID: String = "drive-a", name: String, order: Int = 0,
                           title: DriveLookupQuery? = nil, season: Int? = nil, episode: Int? = nil,
                           size: Int64? = 5_000_000, isAudio: Bool = false) -> DrivePictureRequest {
    let url = URL(string: "https://drive.example/\(driveID)/\(name)")!
    var source = MediaSource(url: url, kind: .url)
    source.driveID = driveID
    let id = DriveFileIdentity(source: .remote(driveID: driveID),
                               libraryPath: DriveFileIdentity.libraryPath(for: source),
                               size: size, modified: Date(timeIntervalSince1970: 1_750_000_000))
    return DrivePictureRequest(identity: id, source: source, isAudio: isAudio, title: title,
                               season: season, episode: episode, order: order)
}

private func localRequest(url: URL, shareID: UUID = UUID(), order: Int = 0,
                          title: DriveLookupQuery? = nil) -> DrivePictureRequest {
    let source = MediaSource(url: url, kind: .file)
    let id = DriveFileIdentity(source: .share(shareID),
                               libraryPath: url.path, size: 2_000_000, modified: nil)
    return DrivePictureRequest(identity: id, source: source, title: title, order: order)
}

/// Deterministic async barrier for verifying scheduler concurrency bounds, ordering and cancellation without sleeps.
private final class ControlledGate: @unchecked Sendable {
    private let lock = NSLock()
    private var activeTotal = 0
    private var maxTotal = 0
    private var activeByBucket: [String: Int] = [:]
    private var maxByBucket: [String: Int] = [:]
    private var startedOrder: [String] = []
    private var held: [String: [CheckedContinuation<Void, Never>]] = [:]
    private var pendingReleases: [String: Int] = [:]
    private var autoRelease = false
    private var countWaiters: [UUID: (target: Int, continuation: CheckedContinuation<Void, Never>)] = [:]
    private var keyWaiters: [String: [UUID: CheckedContinuation<Void, Never>]] = [:]

    var started: [String] { lock.withLock { startedOrder } }
    var peakTotal: Int { lock.withLock { maxTotal } }
    var peakByBucket: [String: Int] { lock.withLock { maxByBucket } }

    func enter(key: String, bucket: String) async {
        // Register the held continuation BEFORE resuming start waiters so a fast `waitUntilStarted` + `release`
        // can never outrace `held[key]` registration and drop the release signal.
        await withCheckedContinuation { continuation in
            let (resumeNow, readyWaiters) = lock.withLock { () -> (Bool, [CheckedContinuation<Void, Never>]) in
                startedOrder.append(key)
                activeTotal += 1
                if activeTotal > maxTotal { maxTotal = activeTotal }
                let nextBucket = activeByBucket[bucket, default: 0] + 1
                activeByBucket[bucket] = nextBucket
                if nextBucket > maxByBucket[bucket, default: 0] { maxByBucket[bucket] = nextBucket }
                let ready = drainWaitersLocked(key: key)
                if autoRelease {
                    return (true, ready)
                }
                if let pending = pendingReleases[key], pending > 0 {
                    if pending == 1 { pendingReleases.removeValue(forKey: key) } else { pendingReleases[key] = pending - 1 }
                    return (true, ready)
                }
                held[key, default: []].append(continuation)
                return (false, ready)
            }
            for waiter in readyWaiters { waiter.resume() }
            if resumeNow { continuation.resume() }
        }
    }

    func exit(bucket: String) {
        lock.withLock {
            activeTotal = max(0, activeTotal - 1)
            activeByBucket[bucket] = max(0, activeByBucket[bucket, default: 1] - 1)
        }
    }

    func waitUntilStarted(count target: Int) async {
        guard !Task.isCancelled else { return }
        let id = UUID()
        await withTaskCancellationHandler(operation: {
            await withCheckedContinuation { continuation in
                let already = lock.withLock { () -> Bool in
                    if Task.isCancelled || startedOrder.count >= target { return true }
                    countWaiters[id] = (target, continuation)
                    return false
                }
                if already { continuation.resume() }
            }
        }, onCancel: {
            let cont = self.lock.withLock { self.countWaiters.removeValue(forKey: id)?.continuation }
            cont?.resume()
        })
    }

    func waitUntilStarted(key: String) async {
        guard !Task.isCancelled else { return }
        let id = UUID()
        await withTaskCancellationHandler(operation: {
            await withCheckedContinuation { continuation in
                let already = lock.withLock { () -> Bool in
                    if Task.isCancelled || startedOrder.contains(key) { return true }
                    keyWaiters[key, default: [:]][id] = continuation
                    return false
                }
                if already { continuation.resume() }
            }
        }, onCancel: {
            let cont = self.lock.withLock { () -> CheckedContinuation<Void, Never>? in
                let removed = self.keyWaiters[key]?.removeValue(forKey: id)
                if self.keyWaiters[key]?.isEmpty == true { self.keyWaiters.removeValue(forKey: key) }
                return removed
            }
            cont?.resume()
        })
    }

    func release(key: String) {
        let cont: CheckedContinuation<Void, Never>? = lock.withLock {
            if var list = held[key], !list.isEmpty {
                let first = list.removeFirst()
                if list.isEmpty { held.removeValue(forKey: key) } else { held[key] = list }
                return first
            }
            pendingReleases[key, default: 0] += 1
            return nil
        }
        cont?.resume()
    }

    func releaseAllAndAutoRelease() {
        let list = lock.withLock { () -> [CheckedContinuation<Void, Never>] in
            autoRelease = true
            let values = held.values.flatMap { $0 }
            held.removeAll()
            pendingReleases.removeAll()
            return values
        }
        for c in list { c.resume() }
    }

    private func drainWaitersLocked(key: String) -> [CheckedContinuation<Void, Never>] {
        var ready: [CheckedContinuation<Void, Never>] = []
        var remaining: [UUID: (target: Int, continuation: CheckedContinuation<Void, Never>)] = [:]
        for (id, item) in countWaiters {
            if startedOrder.count >= item.target { ready.append(item.continuation) } else { remaining[id] = item }
        }
        countWaiters = remaining
        if let waiters = keyWaiters.removeValue(forKey: key) { ready.append(contentsOf: waiters.values) }
        return ready
    }
}

/// Deterministic controllable sleep for testing the 30 s queue wait and 15 s local deadline without real waiting.
private final class ControlledSleeper: @unchecked Sendable {
    private let lock = NSLock()
    private var waiters: [UUID: (duration: Duration, continuation: CheckedContinuation<Void, Error>)] = [:]
    private var cancelledCounts: [Duration: Int] = [:]
    private var activeWaiters: [UUID: (duration: Duration?, count: Int, continuation: CheckedContinuation<Void, Never>)] = [:]
    private var exactWaiters: [UUID: (duration: Duration?, count: Int, continuation: CheckedContinuation<Void, Never>)] = [:]

    func sleep(_ duration: Duration) async throws {
        try Task.checkCancellation()
        let id = UUID()
        try await withTaskCancellationHandler(operation: {
            try await withCheckedThrowingContinuation { continuation in
                let (cancelled, ready) = lock.withLock { () -> (Bool, [CheckedContinuation<Void, Never>]) in
                    if Task.isCancelled {
                        cancelledCounts[duration, default: 0] += 1
                        return (true, drainMatchingObserversLocked())
                    }
                    waiters[id] = (duration, continuation)
                    return (false, drainMatchingObserversLocked())
                }
                if cancelled {
                    continuation.resume(throwing: CancellationError())
                }
                for c in ready { c.resume() }
            }
        }, onCancel: {
            let (cont, ready) = self.lock.withLock { () -> (CheckedContinuation<Void, Error>?, [CheckedContinuation<Void, Never>]) in
                guard let removed = self.waiters.removeValue(forKey: id) else { return (nil, []) }
                self.cancelledCounts[removed.duration, default: 0] += 1
                return (removed.continuation, self.drainMatchingObserversLocked())
            }
            cont?.resume(throwing: CancellationError())
            for c in ready { c.resume() }
        })
    }

    func activeCount(matching duration: Duration? = nil) -> Int {
        lock.withLock { countLocked(matching: duration) }
    }

    func cancelledCount(matching duration: Duration? = nil) -> Int {
        lock.withLock {
            if let duration { return cancelledCounts[duration, default: 0] }
            return cancelledCounts.values.reduce(0, +)
        }
    }

    func waitForActiveWaiters(_ count: Int, matching duration: Duration? = nil) async {
        guard !Task.isCancelled else { return }
        let waiterID = UUID()
        await withTaskCancellationHandler(operation: {
            await withCheckedContinuation { continuation in
                let ready = lock.withLock { () -> Bool in
                    if Task.isCancelled || countLocked(matching: duration) >= count { return true }
                    activeWaiters[waiterID] = (duration, count, continuation)
                    return false
                }
                if ready { continuation.resume() }
            }
        }, onCancel: {
            let cont = self.lock.withLock { self.activeWaiters.removeValue(forKey: waiterID)?.continuation }
            cont?.resume()
        })
    }

    func waitForExactActiveCount(_ count: Int, matching duration: Duration? = nil) async {
        guard !Task.isCancelled else { return }
        let waiterID = UUID()
        await withTaskCancellationHandler(operation: {
            await withCheckedContinuation { continuation in
                let ready = lock.withLock { () -> Bool in
                    if Task.isCancelled || countLocked(matching: duration) == count { return true }
                    exactWaiters[waiterID] = (duration, count, continuation)
                    return false
                }
                if ready { continuation.resume() }
            }
        }, onCancel: {
            let cont = self.lock.withLock { self.exactWaiters.removeValue(forKey: waiterID)?.continuation }
            cont?.resume()
        })
    }

    func fireAll(matching duration: Duration? = nil) {
        let (list, ready) = lock.withLock { () -> ([CheckedContinuation<Void, Error>], [CheckedContinuation<Void, Never>]) in
            var out: [CheckedContinuation<Void, Error>] = []
            for (id, item) in waiters where duration == nil || item.duration == duration {
                out.append(item.continuation)
                waiters.removeValue(forKey: id)
            }
            return (out, drainMatchingObserversLocked())
        }
        for c in list { c.resume() }
        for c in ready { c.resume() }
    }

    private func countLocked(matching duration: Duration?) -> Int {
        duration.map { d in waiters.values.filter { $0.duration == d }.count } ?? waiters.count
    }

    private func drainMatchingObserversLocked() -> [CheckedContinuation<Void, Never>] {
        var out: [CheckedContinuation<Void, Never>] = []
        for (waiterID, w) in activeWaiters {
            if countLocked(matching: w.duration) >= w.count {
                out.append(w.continuation)
                activeWaiters.removeValue(forKey: waiterID)
            }
        }
        for (waiterID, w) in exactWaiters {
            if countLocked(matching: w.duration) == w.count {
                out.append(w.continuation)
                exactWaiters.removeValue(forKey: waiterID)
            }
        }
        return out
    }
}

/// Loopback TCP server simulating probe-3 no-data, stalled headers, partial body drops, and valid ranges.
private final class FaultyDriveServer: @unchecked Sendable {
    enum Mode: Sendable {
        /// Probe-3 form: 206 headers promising a body, then immediate TCP close with 0 body bytes.
        case headersThenImmediateEOF
        /// 206 headers promising a body, then connection held open with 0 body bytes until cancelled.
        case headersThenZeroBytesStall
        /// 206 headers promising 512 KiB, then `sentBytes` of body followed by abrupt TCP close.
        case headersPartialBodyThenDrop(sentBytes: Int)
        /// TCP connection accepted, zero response headers sent until cancelled.
        case stallBeforeHeaders
    }

    private let mode: Mode
    private let listener: NWListener
    private let queue = DispatchQueue(label: "test.faulty.drive.server")
    private let lock = NSLock()
    private var requests = 0
    private var heldConnections: [NWConnection] = []

    var requestCount: Int { lock.withLock { requests } }

    init(mode: Mode) throws {
        self.mode = mode
        let params = NWParameters.tcp
        params.requiredInterfaceType = .loopback
        self.listener = try NWListener(using: params, on: SyntheticFixturePorts.nextFramePort())
    }

    func start() async throws -> UInt16 {
        listener.newConnectionHandler = { [weak self] conn in self?.handle(conn) }
        return try await withCheckedThrowingContinuation { continuation in
            let done = OSAllocatedUnfairLock(initialState: false)
            listener.stateUpdateHandler = { [weak self] state in
                guard let self else { return }
                switch state {
                case .ready:
                    if done.withLock({ let was = $0; $0 = true; return !was }) {
                        continuation.resume(returning: self.listener.port?.rawValue ?? 0)
                    }
                case .failed(let error):
                    if done.withLock({ let was = $0; $0 = true; return !was }) {
                        continuation.resume(throwing: error)
                    }
                default: break
                }
            }
            listener.start(queue: queue)
        }
    }

    func stop() {
        let conns = lock.withLock { () -> [NWConnection] in
            let c = heldConnections
            heldConnections.removeAll()
            return c
        }
        for c in conns { c.cancel() }
        listener.cancel()
    }

    private func handle(_ connection: NWConnection) {
        connection.start(queue: queue)
        connection.receive(minimumIncompleteLength: 1, maximumLength: 16 * 1024) { [weak self] data, _, _, _ in
            guard let self, data != nil else { connection.cancel(); return }
            self.lock.withLock { self.requests += 1 }
            let header = """
            HTTP/1.1 206 Partial Content\r
            Content-Type: video/mp4\r
            Accept-Ranges: bytes\r
            Content-Range: bytes 0-524287/10000000\r
            Content-Length: 524288\r
            Connection: close\r
            \r\n
            """
            switch self.mode {
            case .headersThenImmediateEOF:
                self.lock.withLock { self.heldConnections.append(connection) }
                connection.send(content: Data(header.utf8), contentContext: .finalMessage, isComplete: true,
                                completion: .contentProcessed { _ in })
            case .headersThenZeroBytesStall:
                self.lock.withLock { self.heldConnections.append(connection) }
                connection.send(content: Data(header.utf8), completion: .contentProcessed { _ in })
            case .headersPartialBodyThenDrop(let sentBytes):
                self.lock.withLock { self.heldConnections.append(connection) }
                let body = Data(repeating: 0x42, count: sentBytes)
                // Flush headers + partial body before sending the premature TCP close so the body segment
                // reaches the client socket before EOF.
                connection.send(content: Data(header.utf8) + body, isComplete: false,
                                completion: .contentProcessed { _ in
                    connection.send(content: nil, contentContext: .finalMessage, isComplete: true,
                                    completion: .contentProcessed { _ in })
                })
            case .stallBeforeHeaders:
                self.lock.withLock { self.heldConnections.append(connection) }
            }
        }
    }
}

private struct TestDriveResolver: RemoteDriveResolving {
    let url: URL
    func owns(_ candidate: URL) -> Bool { candidate == url }
    func driveID(of candidate: URL) -> String? { owns(candidate) ? "test-drive" : nil }
    func resolve(_ source: MediaSource) async throws -> MediaSource { source }
    func resolveIfReady(_ source: MediaSource) async -> MediaSource? { source }
}

private final class OpenCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var openCalls = 0
    var opens: Int { lock.withLock { openCalls } }
    func increment() { lock.withLock { openCalls += 1 } }
}

private final class SimpleRangeOrigin: @unchecked Sendable {
    private let listener: NWListener
    private let data: Data
    private let etag: String?
    private let queue = DispatchQueue(label: "test.b6.origin")
    private let lock = NSLock()
    private var count = 0

    var requests: Int { lock.withLock { count } }

    init(data: Data, etag: String? = nil) throws {
        self.data = data
        self.etag = etag
        let params = NWParameters.tcp
        params.requiredInterfaceType = .loopback
        self.listener = try NWListener(using: params, on: SyntheticFixturePorts.nextFramePort())
    }

    func start() async throws -> URL {
        listener.newConnectionHandler = { [weak self] conn in self?.handle(conn) }
        let port: UInt16 = try await withCheckedThrowingContinuation { continuation in
            let done = OSAllocatedUnfairLock(initialState: false)
            listener.stateUpdateHandler = { [weak self] state in
                guard let self else { return }
                switch state {
                case .ready:
                    if done.withLock({ let was = $0; $0 = true; return !was }) {
                        continuation.resume(returning: self.listener.port?.rawValue ?? 0)
                    }
                case .failed(let e):
                    if done.withLock({ let was = $0; $0 = true; return !was }) {
                        continuation.resume(throwing: e)
                    }
                default: break
                }
            }
            listener.start(queue: queue)
        }
        return URL(string: "http://127.0.0.1:\(port)/clip.mkv")!
    }

    func stop() { listener.cancel() }

    private func handle(_ connection: NWConnection) {
        connection.start(queue: queue)
        connection.receive(minimumIncompleteLength: 1, maximumLength: 16 * 1024) { [weak self] req, _, _, _ in
            guard let self, let req, let text = String(data: req, encoding: .utf8) else { connection.cancel(); return }
            self.lock.withLock { self.count += 1 }
            var start = 0, end = self.data.count - 1
            for line in text.split(separator: "\r\n") {
                if line.lowercased().hasPrefix("range: bytes=") {
                    let parts = line.dropFirst("range: bytes=".count).split(separator: "-", omittingEmptySubsequences: false)
                    if let s = parts.first.flatMap({ Int($0) }) { start = s }
                    if parts.count > 1, let e = parts[1].isEmpty ? nil : Int(parts[1]) { end = min(e, self.data.count - 1) }
                }
            }
            let slice = self.data.subdata(in: start..<(end + 1))
            var head = "HTTP/1.1 206 Partial Content\r\nContent-Type: video/x-matroska\r\nAccept-Ranges: bytes\r\n"
            if let etag = self.etag { head += "ETag: \(etag)\r\n" }
            head += "Content-Range: bytes \(start)-\(end)/\(self.data.count)\r\nContent-Length: \(slice.count)\r\nConnection: close\r\n\r\n"
            connection.send(content: Data(head.utf8) + slice, isComplete: true, completion: .contentProcessed { _ in
                connection.cancel()
            })
        }
    }
}

// MARK: - Test Suite

@Suite("DrivePictureService & Drive Frame Sampling (B5, B6, B7)")
struct DrivePictureServiceTests {

    // The URL and every HTTP validator can stay identical across helper restarts. Exercise
    // the real listing, tile identity, JPEG encoder, memory service, failure table and disk index.
    @Test(.timeLimit(.minutes(1)))
    func adopted63QuarkFSRelistScopesPicturesAndFailuresButNotWatchHistory() async throws {
        let root = try ArtworkTestSupport.scratchFolder("drive-picture-restart")
        defer { try? FileManager.default.removeItem(at: root) }
        let xml = """
        <D:multistatus xmlns:D="DAV:">
          <D:response><D:href>/dav/movie.mkv</D:href><D:propstat><D:prop>
            <D:resourcetype/><D:getcontentlength>4500000</D:getcontentlength>
            <D:getlastmodified>Wed, 10 Jun 2026 12:00:00 GMT</D:getlastmodified>
            <D:getetag>"unchanged"</D:getetag>
          </D:prop><D:status>HTTP/1.1 200 OK</D:status></D:propstat></D:response>
        </D:multistatus>
        """
        let server = try LoopbackHTTPServer { _ in .init(status: 207, body: Data(xml.utf8)) }
        defer { server.stop() }
        let base = try await server.start().appendingPathComponent("dav", isDirectory: true)
        let firstID = "test-helper-13:100:200"
        let generation = OSAllocatedUnfairLock<String?>(initialState: firstID)
        var provider = WebDAVDriveProvider(id: "quarkfs", displayName: "Q", baseURL: { base }, isQuarkFS: true)
        provider.quarkFSGeneration = { generation.withLock { $0 } }
        let drive = provider
        func request(passive: Bool) async throws -> DrivePictureRequest {
            let rows: [NetworkShareEntry]
            if passive { rows = await drive.listIfReady(drive.rootFolder) ?? [] }
            else { rows = try await drive.list(drive.rootFolder) }
            let entry = try #require(rows.first { $0.kind == .media })
            let stable = drive.stableSource(for: entry)
            let identity = DriveFileIdentity(entry: entry, stable: stable, source: .remote(driveID: drive.id))
            return .init(identity: identity, source: stable)
        }

        let fc = DriveFrameCache(directory: root.appendingPathComponent("frames"))
        let samples = OSAllocatedUnfairLock(initialState: UInt8(0))
        let service = LiveDrivePictureService(lookup: nil, frameCache: fc, meteredMonitor: StaticDriveMeteredPathMonitor(),
            cachedBytesReader: { _, _ in
                let seed = samples.withLock { n in n += 1; return n }
                return syntheticOutcome(seed: seed)
            })
        defer { service.endSession(); fc.flush() }
        service.apply(.init(persistHistory: true, onlineMatching: false))
        let first = try await request(passive: false)
        let a = await collectStates(service.pictureStates(for: first))
        let red = try #require(a.last?.extractedPicture)
        #expect(red.kind == .cachedBytesFrame)
        #expect(fc.loadFrame(for: first.identity, persistHistory: true)?.imageData == red.imageData)
        let same = try await request(passive: true)
        #expect(same.identity.cacheKey == first.identity.cacheKey)
        #expect(service.cachedState(for: same.identity)?.extractedPicture?.imageData == red.imageData)
        let encoded = try JSONEncoder().encode(first.identity)
        #expect(!String(decoding: encoded, as: UTF8.self).contains(firstID))
        #expect(try JSONDecoder().decode(DriveFileIdentity.self, from: encoded) == first.identity)

        generation.withLock { $0 = "test-helper-13:100:201" }
        let next = try await request(passive: true)
        #expect(next.identity.libraryPath == first.identity.libraryPath)
        #expect(next.identity.modified == first.identity.modified && next.identity.size == first.identity.size)
        #expect(next.identity.etag == first.identity.etag && next.identity.etag != nil)
        #expect(next.identity.cacheKey != first.identity.cacheKey)
        #expect(service.cachedState(for: next.identity) == nil)
        #expect(fc.loadFrame(for: next.identity, persistHistory: true) == nil)
        let b = await collectStates(service.pictureStates(for: next))
        let blue = try #require(b.last?.extractedPicture)
        #expect(blue.cacheKey != red.cacheKey)
        #expect(blue.imageData != red.imageData)
        #expect(samples.withLock { $0 } == 2)
        #expect(fc.loadFrame(for: next.identity, persistHistory: true)?.imageData == blue.imageData)
        let failures = DriveFrameCache(directory: root.appendingPathComponent("failures"))
        failures.recordFailure(.noData, for: first.identity, persistHistory: true)
        #expect(failures.failure(for: first.identity) == .noData)
        #expect(failures.failure(for: next.identity) == nil)
        failures.flush()
        generation.withLock { $0 = nil }
        let unknown = try await request(passive: false)
        let later = try await request(passive: true)
        #expect(unknown.identity.cacheKey != later.identity.cacheKey)
        #expect(unknown.identity.libraryPath == later.identity.libraryPath)
        #expect(!unknown.identity.mayReuseFileFrame)
        #expect(service.cachedState(for: unknown.identity) == nil)
        #expect(fc.loadFrame(for: unknown.identity, persistHistory: true) == nil)
    }

    @Test(.timeLimit(.minutes(1)))
    func adopted63UnverifiedHelperOnlyDeliversOneShotFramesAndFailures() async throws {
        let root = try ArtworkTestSupport.scratchFolder("drive-picture-no-scope")
        defer { try? FileManager.default.removeItem(at: root) }
        let fc = DriveFrameCache(directory: root.appendingPathComponent("frames"))
        let source = remoteRequest(driveID: "quarkfs", name: "same.mkv")
        let calls = OSAllocatedUnfairLock(initialState: UInt8(0))
        let service = LiveDrivePictureService(lookup: nil, frameCache: fc, meteredMonitor: StaticDriveMeteredPathMonitor(),
            allowAutomaticQuarkFSRemoteSampling: true,
            remoteReader: { _, _, _ in
                let n = calls.withLock { value in value += 1; return value }
                if n == 1 {
                    return .init(outcome: .none(reason: "fixture", candidates: []), failure: .noData, bytesRead: 0)
                }
                return .init(outcome: syntheticOutcome(seed: n), failure: nil, bytesRead: 4096)
            })
        defer { service.endSession(); fc.flush() }
        service.apply(.init(persistHistory: true, onlineMatching: false))
        let failed = await collectStates(service.pictureStates(for: source))
        #expect(failed.last == .noData)
        #expect(service.cachedState(for: source.identity) == nil)
        #expect(fc.failure(for: source.identity) == nil)
        let a = await collectStates(service.pictureStates(for: source))
        let b = await collectStates(service.pictureStates(for: source))
        let imageA = try #require(a.last?.extractedPicture)
        let imageB = try #require(b.last?.extractedPicture)
        #expect(imageA.cacheKey != imageB.cacheKey)
        #expect(imageA.imageData != imageB.imageData)
        #expect(service.cachedState(for: source.identity) == nil)
        #expect(fc.loadFrame(for: source.identity, persistHistory: true) == nil)
        #expect(calls.withLock { $0 } == 3)
    }

    @Test func adopted63OrdinaryDrivePreservesFrameKeyAndFailurePolicy() throws {
        let root = try ArtworkTestSupport.scratchFolder("drive-picture-other-drive")
        defer { try? FileManager.default.removeItem(at: root) }
        let fc = DriveFrameCache(directory: root.appendingPathComponent("frames"))
        var id = remoteRequest(driveID: "ordinary-dav", name: "movie.mkv").identity
        id.etag = "strong"
        let oldKey = DriveBrowserHash.sha256Hex(["frame-v2", "remote:ordinary-dav", id.libraryPath,
                                                 "5000000", "etag:strong"].joined(separator: "\n"))
        #expect(id.cacheKey == oldKey)
        #expect(id.mayReuseFileFrame)
        fc.recordFailure(.noData, for: id, persistHistory: true)
        #expect(fc.failure(for: id) == .noData)
        fc.flush()
    }


    // MARK: 1. Picture order for every switch combination (spec 10.1)

    @Test func pictureOrderRespectsEverySwitchCombination() async throws {
        let root = try ArtworkTestSupport.scratchFolder("drive-picture-order")
        defer { try? FileManager.default.removeItem(at: root) }
        let frameCache = DriveFrameCache(directory: root.appendingPathComponent("drive-frames", isDirectory: true))
        let monitor = StaticDriveMeteredPathMonitor(isMetered: false)

        let seriesQuery = try #require(DriveLookupQuery(parsed: MediaTitleParser.parse(name: "Deep Sea (2024)", isFolder: true), kind: .series))
        let filmQuery = try #require(DriveLookupQuery(parsed: MediaTitleParser.parse(name: "Glass Harbor (2023)", isFolder: true), kind: .film))
        let stillRef = DriveArtworkRef(provider: "tmdb", id: "still:/ep1.jpg")
        let backdropRef = DriveArtworkRef(provider: "tmdb", id: "backdrop:/film.jpg")

        let fakeLookup = FakeDriveOnlineLookup()
        fakeLookup.setOutcome(.matched(DriveLookupMatch(
            titleKey: "deep sea", provider: "tmdb", providerID: "1", title: "Deep Sea", year: 2024,
            hasEpisodeStills: true)), for: seriesQuery)
        fakeLookup.setEpisodes([DriveEpisodeStill(episode: 1, title: "Pilot", still: stillRef)],
                               providerID: "1", season: 1)
        fakeLookup.setOutcome(.matched(DriveLookupMatch(
            titleKey: "glass harbor", provider: "tmdb", providerID: "2", title: "Glass Harbor", year: 2023,
            backdrop: backdropRef, hasEpisodeStills: false)), for: filmQuery)

        let lock = NSLock()
        var cachedByteKeys = Set<String>()
        var remoteCalls: [(url: URL, allowMetered: Bool)] = []
        var localCalls: [URL] = []

        let service = LiveDrivePictureService(
            lookup: fakeLookup,
            frameCache: frameCache,
            meteredMonitor: monitor,
            remoteReader: { source, allowMetered, _ in
                lock.withLock { remoteCalls.append((source.url, allowMetered)) }
                return RemotePosterSampleResult(outcome: syntheticOutcome(seed: 5), failure: nil, bytesRead: 65_536)
            },
            cachedBytesReader: { identity, _ in
                let covered = lock.withLock { cachedByteKeys.contains(identity.cacheKey) }
                return covered ? syntheticOutcome(seed: 4) : nil
            },
            localReader: { url in
                lock.withLock { localCalls.append(url) }
                return syntheticOutcome(seed: 6)
            }
        )

        // (a) All switches ON: series -> onlineStill; film -> onlineBackdrop (zero cachedBytes/drive reads).
        service.apply(DrivePicturePolicy(persistHistory: true, onlineMatching: true, frameReading: [:], networkMediaOpen: false))
        let epReq = remoteRequest(name: "ep1.mkv", title: seriesQuery, season: 1, episode: 1)
        let filmReq = remoteRequest(name: "film.mkv", title: filmQuery)
        let epStates = await collectStates(service.pictureStates(for: epReq))
        let filmStates = await collectStates(service.pictureStates(for: filmReq))
        #expect(epStates.last?.extractedPicture?.kind == .onlineStill)
        #expect(filmStates.last?.extractedPicture?.kind == .onlineBackdrop)
        #expect(lock.withLock { remoteCalls.isEmpty })

        // (b) Online matching OFF: falls through to cachedBytesFrame when covered (still zero drive reads).
        service.apply(DrivePicturePolicy(persistHistory: true, onlineMatching: false, frameReading: [:], networkMediaOpen: false))
        let cachedReq = remoteRequest(name: "cached.mkv", title: seriesQuery, season: 1, episode: 1)
        lock.withLock { cachedByteKeys.insert(cachedReq.identity.cacheKey) }
        let cachedStates = await collectStates(service.pictureStates(for: cachedReq))
        #expect(cachedStates.last?.extractedPicture?.kind == .cachedBytesFrame)
        #expect(lock.withLock { remoteCalls.isEmpty })

        // (c) Online matching OFF + no cached bytes -> driveFrame, persisted to drive-frames.
        let driveReq = remoteRequest(name: "drive-only.mkv", title: seriesQuery, season: 1, episode: 1)
        let driveStates = await collectStates(service.pictureStates(for: driveReq))
        #expect(driveStates.last?.extractedPicture?.kind == .driveFrame)
        #expect(lock.withLock { remoteCalls.count == 1 })
        #expect(frameCache.loadFrame(for: driveReq.identity, persistHistory: true) != nil)

        // (d) Frame reading OFF for drive-a: online still still wins; cachedBytes still wins;
        //     uncached file returns .generated(.frameReadingOff) with zero drive reads, and disk cache for drive-a is cleared!
        let otherDriveReq = remoteRequest(driveID: "drive-b", name: "other.mkv")
        _ = await collectStates(service.pictureStates(for: otherDriveReq))
        #expect(frameCache.loadFrame(for: otherDriveReq.identity, persistHistory: true) != nil)

        service.apply(DrivePicturePolicy(persistHistory: true, onlineMatching: true,
                                         frameReading: ["drive-a": false], networkMediaOpen: false))
        await service.drainBackgroundDiskWorkForTesting()
        #expect(frameCache.loadFrame(for: driveReq.identity, persistHistory: true) == nil)
        #expect(frameCache.loadFrame(for: otherDriveReq.identity, persistHistory: true) != nil)

        let offOnline = remoteRequest(name: "off-online.mkv", title: seriesQuery, season: 1, episode: 1)
        #expect((await collectStates(service.pictureStates(for: offOnline))).last?.extractedPicture?.kind == .onlineStill)
        let offCached = remoteRequest(name: "off-cached.mkv")
        lock.withLock { cachedByteKeys.insert(offCached.identity.cacheKey) }
        #expect((await collectStates(service.pictureStates(for: offCached))).last?.extractedPicture?.kind == .cachedBytesFrame)
        let callsBeforeOff = lock.withLock { remoteCalls.count }
        let offPlain = remoteRequest(name: "off-plain.mkv")
        #expect((await collectStates(service.pictureStates(for: offPlain))).last == .generated(.frameReadingOff))
        #expect(lock.withLock { remoteCalls.count == callsBeforeOff })

        // (e) Metered network: online & cachedBytes still win; uncached -> .generated(.metered);
        //     allowMeteredReadsForSession() unlocks remote read with allowMetered == true; endSession() resets it.
        service.apply(DrivePicturePolicy(persistHistory: true, onlineMatching: false, frameReading: [:], networkMediaOpen: false))
        monitor.setMetered(true)
        #expect(service.status.isMetered && !service.status.meteredReadsAllowed)
        let meteredReq = remoteRequest(name: "metered.mkv")
        let callsBeforeMetered = lock.withLock { remoteCalls.count }
        #expect((await collectStates(service.pictureStates(for: meteredReq))).last == .generated(.metered))
        #expect(lock.withLock { remoteCalls.count == callsBeforeMetered })

        service.allowMeteredReadsForSession()
        #expect(service.status.meteredReadsAllowed)
        let afterOverride = await collectStates(service.pictureStates(for: meteredReq))
        #expect(afterOverride.last?.extractedPicture?.kind == .driveFrame)
        #expect(lock.withLock { remoteCalls.last?.allowMetered == true })

        service.endSession()
        #expect(!service.status.meteredReadsAllowed)
        monitor.setMetered(false)

        // (f) History OFF: skips online, reads driveFrame into memory only (zero disk writes), dropped at endSession().
        let noHistCache = DriveFrameCache(directory: root.appendingPathComponent("no-hist-frames", isDirectory: true))
        let noHistService = LiveDrivePictureService(
            lookup: fakeLookup, frameCache: noHistCache, meteredMonitor: StaticDriveMeteredPathMonitor(),
            remoteReader: { _, _, _ in RemotePosterSampleResult(outcome: syntheticOutcome(seed: 7), failure: nil, bytesRead: 1024) },
            cachedBytesReader: { _, _ in nil },
            localReader: { _ in syntheticOutcome(seed: 8) }
        )
        noHistService.apply(DrivePicturePolicy(persistHistory: false, onlineMatching: true, frameReading: [:], networkMediaOpen: false))
        let privReq = remoteRequest(name: "private.mkv", title: seriesQuery, season: 1, episode: 1)
        let privStates = await collectStates(noHistService.pictureStates(for: privReq))
        #expect(privStates.last?.extractedPicture?.kind == .driveFrame)
        #expect(noHistService.cachedState(for: privReq.identity)?.extractedPicture?.kind == .driveFrame)
        #expect(!FileManager.default.fileExists(atPath: noHistCache.directory.path))
        noHistService.endSession()
        #expect(noHistService.cachedState(for: privReq.identity) == nil)

        // (g) Local share uses local sampler regardless of remote frameReading / metered / networkMediaOpen.
        monitor.setMetered(true)
        service.apply(DrivePicturePolicy(persistHistory: true, onlineMatching: false,
                                         frameReading: ["drive-a": false], networkMediaOpen: true))
        let shareReq = localRequest(url: root.appendingPathComponent("local-clip.mkv"))
        let shareStates = await collectStates(service.pictureStates(for: shareReq))
        #expect(shareStates.last?.extractedPicture?.kind == .shareFrame)
        #expect(lock.withLock { localCalls == [shareReq.source.url] })

        // (h) Audio item never reads and reports .notVideo.
        let audioReq = remoteRequest(name: "song.flac", isAudio: true)
        #expect((await collectStates(service.pictureStates(for: audioReq))) == [.generated(.failed(.notVideo))])
    }

    // MARK: 2. B5 No-data classification, loopback servers, 24 h memory & readAgain (spec 10.2)

    @Test(.enabled(if: ArtworkTestSupport.hasFFmpeg), .timeLimit(.minutes(1)))
    func noDataProbe3ImmediateEOFReturnsPromptlyBeforeDeadline() async throws {
        // Passing `firstByteNoDataDeadline: nil` proves `.noData` came from immediate EOF (`endedEarly`)
        // rather than waiting for the 15 s deadline — zero wall-clock assertion needed (N-tests).
        let server = try FaultyDriveServer(mode: .headersThenImmediateEOF)
        defer { server.stop() }
        let port = try await server.start()
        let url = try #require(URL(string: "http://127.0.0.1:\(port)/empty.mkv"))
        var source = MediaSource(url: url, kind: .url)
        source.driveID = "test-drive"

        let result = await PosterFrameSampler.chooseRemoteDetailed(
            from: source, drives: TestDriveResolver(url: url), tools: .locate(),
            allowMetered: false, deadline: .seconds(15),
            pathAllowsSampling: { true }
        )

        #expect(result.failure == .noData)
        #expect(result.outcome.failure == .noData)
        #expect(result.bytesRead == 0)
        #expect(server.requestCount >= 1)
    }

    @Test(.enabled(if: ArtworkTestSupport.hasFFmpeg), .timeLimit(.minutes(1)))
    func noDataHeadersThenZeroBytesStallClassifiesAtFirstByteDeadline() async throws {
        // pct:S6 & lead's deadline rule: overall deadline (3 s, started at relay) comfortably exceeds
        // firstByteNoDataDeadline (350 ms counted from headers), so this cannot flake under load.
        let server = try FaultyDriveServer(mode: .headersThenZeroBytesStall)
        defer { server.stop() }
        let port = try await server.start()
        let url = try #require(URL(string: "http://127.0.0.1:\(port)/stalled.mkv"))
        var source = MediaSource(url: url, kind: .url)
        source.driveID = "test-drive"

        let result = await PosterFrameSampler.chooseRemoteDetailed(
            from: source, drives: TestDriveResolver(url: url), tools: .locate(),
            allowMetered: false, deadline: .seconds(3), stallTimeout: .milliseconds(350),
            pathAllowsSampling: { true }
        )
        #expect(result.failure == .noData)
        #expect(result.bytesRead == 0)
    }

    @Test(.enabled(if: ArtworkTestSupport.hasFFmpeg), .timeLimit(.minutes(1)))
    func overallDeadlineExpiringBeforeFirstByteDeadlineIsTimedOutNeverNoData() async throws {
        // Lead's deadline rule (core:S-1 / N-1 / whole:F4): headers arrived, overall deadline (300 ms) expires
        // before the 12 s silence window counted from the headers -> `.timedOut`, never `.noData`.
        let server = try FaultyDriveServer(mode: .headersThenZeroBytesStall)
        defer { server.stop() }
        let port = try await server.start()
        let url = try #require(URL(string: "http://127.0.0.1:\(port)/slow-body.mkv"))
        var source = MediaSource(url: url, kind: .url)
        source.driveID = "test-drive"

        let result = await PosterFrameSampler.chooseRemoteDetailed(
            from: source, drives: TestDriveResolver(url: url), tools: .locate(),
            allowMetered: false, deadline: .milliseconds(300), stallTimeout: .seconds(12),
            pathAllowsSampling: { true }
        )
        #expect(result.failure == .timedOut)
        #expect(result.bytesRead == 0)
    }

    @Test(.enabled(if: ArtworkTestSupport.hasFFmpeg), .timeLimit(.minutes(1)))
    func dropBeforeFourBytePrefixIsNoDataUsingSharedDriveFileBodyFailureRule() async throws {
        // N-1 / pct:S7: unified `DriveFileBodyFailure.minimumPrefix` (`min(length, 4)`) treats a close
        // after only 2 bytes of a 512 KiB range as `.noData`.
        let server = try FaultyDriveServer(mode: .headersPartialBodyThenDrop(sentBytes: 2))
        defer { server.stop() }
        let port = try await server.start()
        let url = try #require(URL(string: "http://127.0.0.1:\(port)/short-prefix.mkv"))
        var source = MediaSource(url: url, kind: .url)
        source.driveID = "test-drive"

        let result = await PosterFrameSampler.chooseRemoteDetailed(
            from: source, drives: TestDriveResolver(url: url), tools: .locate(),
            allowMetered: false, deadline: .seconds(2), pathAllowsSampling: { true }
        )
        #expect(result.failure == .noData)
    }

    @Test(.enabled(if: ArtworkTestSupport.hasFFmpeg), .timeLimit(.minutes(1)))
    func legacyChooseRemoteKeepsThreeSecondTimeoutAndNetworkRetryMapping() async throws {
        // core:S-4 / N-a / N-tests: pin the legacy 3 s constants directly (avoiding flaky wall-clock checks)
        // and verify stalled headers classify as "drive sample timed out" -> `.network` (10 min retry).
        #expect(PosterFrameSampler.legacyOverallDeadline == .seconds(8))
        #expect(PosterFrameSampler.legacyChunkTimeout == 3.0)
        #expect(PosterFrameSampler.legacyProbeTimeout == 3.0)
        #expect(PosterFrameSampler.legacyRWTimeout == 3.0)
        #expect(ArtworkFrameAttempt.reason(for: "drive sample timed out") == .network)
        #expect(ArtworkFrameAttempt.reason(for: "drive sent no data") == .unreadable)

        let server = try FaultyDriveServer(mode: .headersThenZeroBytesStall)
        defer { server.stop() }
        let port = try await server.start()
        let url = try #require(URL(string: "http://127.0.0.1:\(port)/legacy-stall.mkv"))
        var source = MediaSource(url: url, kind: .url)
        source.driveID = "test-drive"

        let outcome = await PosterFrameSampler.chooseRemote(
            from: source, drives: TestDriveResolver(url: url), tools: .locate(),
            pathAllowsSampling: { true }
        )
        guard case .none(let reason, _) = outcome else {
            Issue.record("Expected .none timeout outcome, got \(outcome)")
            return
        }
        #expect(reason == "drive sample timed out")
        #expect(ArtworkFrameAttempt.reason(for: reason) == .network)
    }

    @Test(.timeLimit(.minutes(1)))
    func hostSchedulerStopsFurtherChunksOncePlayerRegistersForOrigin() async throws {
        // core:S-1: RemotePosterByteSource acquires `.background` permits from RemoteCacheHostScheduler
        // and stops issuing further chunks immediately once a player registers for that origin.
        let scheduler = RemoteCacheHostScheduler()
        let observerEvents = OSAllocatedUnfairLock(initialState: [Bool]())
        let observerID = scheduler.observePlayerChanges { active in
            observerEvents.withLock { $0.append(active) }
        }
        defer { scheduler.removePlayerObserver(observerID) }

        let url = try #require(URL(string: "http://127.0.0.1:43210/movie.mkv"))
        let origin = try #require(RemoteCacheHostScheduler.originKey(for: url))
        var source = MediaSource(url: url, kind: .url)
        source.driveID = "test-drive"

        let transferCalls = OSAllocatedUnfairLock(initialState: 0)
        let byteSource = try #require(RemotePosterByteSource(
            source: source, chunkSize: 16, byteLimit: 64, requestLimit: 4,
            hostScheduler: scheduler,
            transfer: { req, count in
                transferCalls.withLock { $0 += 1 }
                let rangeHeader = req.value(forHTTPHeaderField: "Range") ?? "bytes=0-15"
                let start = Int(rangeHeader.dropFirst(6).split(separator: "-").first ?? "0") ?? 0
                let end = start + count - 1
                let http = HTTPURLResponse(
                    url: url, statusCode: 206, httpVersion: "HTTP/1.1",
                    headerFields: [
                        "Content-Range": "bytes \(start)-\(end)/64",
                        "Content-Length": "\(count)",
                    ]
                )!
                return BoundedHTTPTransfer.Response(http: http, data: Data(repeating: 0xAA, count: count),
                                                    sha256: "", byteCount: count)
            }
        ))

        // Chunk 0 succeeds while no player is registered.
        let chunk0 = await byteSource.read(at: 0)
        #expect(chunk0?.data.count == 16)
        #expect(transferCalls.withLock { $0 } == 1)

        // Player registers for this origin -> observer fires, and chunk 1 is refused with 0 extra transfers.
        let playerID = UUID()
        scheduler.register(playerID, host: origin)
        #expect(scheduler.hasAnyActivePlayer)
        #expect(scheduler.hasActivePlayer(for: origin))

        let chunk1 = await byteSource.read(at: 16)
        #expect(chunk1 == nil)
        #expect(transferCalls.withLock { $0 } == 1)
        #expect(await byteSource.lastFailure == "remote sampling deferred during playback")
        #expect(await byteSource.lastFailureKind == .deferredForPlayback)

        scheduler.unregister(playerID)
        #expect(!scheduler.hasAnyActivePlayer)
        #expect(observerEvents.withLock { $0 } == [true, false])
    }

    @Test(.timeLimit(.minutes(1)))
    func playerRegistrationCancelsInFlightPictureChunksAndFreesOriginLanesAtOnce() async throws {
        // R2-S2: when 3 picture chunks hold all 3 lanes of an origin and a player registers on that
        // origin, in-flight picture chunks are cancelled immediately, end as `.deferredForPlayback`,
        // and the player acquires its lane without waiting for chunk timeouts.
        let scheduler = RemoteCacheHostScheduler()
        let url = try #require(URL(string: "http://127.0.0.1:43211/movie.mkv"))
        let origin = try #require(RemoteCacheHostScheduler.originKey(for: url))
        var source = MediaSource(url: url, kind: .url)
        source.driveID = "test-drive"

        let entered = ControlledGate()
        var sources: [RemotePosterByteSource] = []
        var chunkTasks: [Task<RemotePosterByteSource.Chunk?, Never>] = []
        for i in 0..<3 {
            let bs = try #require(RemotePosterByteSource(
                source: source, chunkSize: 16, byteLimit: 64, requestLimit: 4,
                hostScheduler: scheduler,
                transfer: { _, _ in
                    let contBox = OSAllocatedUnfairLock<(cancelled: Bool, cont: CheckedContinuation<BoundedHTTPTransfer.Response, Error>?)>(initialState: (false, nil))
                    return try await withTaskCancellationHandler {
                        try await withCheckedThrowingContinuation { cont in
                            let shouldCancel = contBox.withLock { state -> Bool in
                                if state.cancelled { return true }
                                state.cont = cont
                                return false
                            }
                            if shouldCancel {
                                cont.resume(throwing: CancellationError())
                            } else {
                                Task { await entered.enter(key: "chunk-\(i)", bucket: "origin") }
                            }
                        }
                    } onCancel: {
                        let cont = contBox.withLock { state -> CheckedContinuation<BoundedHTTPTransfer.Response, Error>? in
                            state.cancelled = true
                            let c = state.cont
                            state.cont = nil
                            return c
                        }
                        cont?.resume(throwing: CancellationError())
                    }
                }
            ))
            sources.append(bs)
            chunkTasks.append(Task { await bs.read(at: 0) })
        }
        // Wait until all 3 background permits are held on `origin`.
        await entered.waitUntilStarted(count: 3)

        // Register a player on `origin` and immediately request a `.player` permit.
        // Because all 3 background chunks are cancelled on register, their permits release at once
        // and the player acquires its lane immediately.
        let playerID = UUID()
        let playerPermitTask = Task {
            scheduler.register(playerID, host: origin)
            return try await scheduler.acquire(host: origin, priority: .player, playerReader: playerID)
        }
        let playerPermit = try await playerPermitTask.value
        playerPermit.release()
        scheduler.unregister(playerID)
        entered.releaseAllAndAutoRelease()

        for (bs, task) in zip(sources, chunkTasks) {
            let chunk = await task.value
            #expect(chunk == nil)
            #expect(await bs.lastFailureKind == .deferredForPlayback)
            await bs.close()
        }
    }

    @Test(.timeLimit(.minutes(1)))
    func playbackDeferralDuringReadNeverRemembersFailureAndReReadsAfterUnregister() async throws {
        // R2-B1 / F1 (service-level test): a player registering mid-read defers the read with
        // `.deferredForPlayback`, records ZERO failure in memory or on disk, keeps the tile's stream
        // alive in paused state, and completes with `.driveFrame` once the player unregisters.
        let root = try ArtworkTestSupport.scratchFolder("drive-picture-deferral-reread")
        defer { try? FileManager.default.removeItem(at: root) }
        let frameCache = DriveFrameCache(directory: root.appendingPathComponent("drive-frames", isDirectory: true))
        let scheduler = RemoteCacheHostScheduler()
        let gate = ControlledGate()
        let attemptCount = OSAllocatedUnfairLock(initialState: 0)

        let service = LiveDrivePictureService(
            lookup: nil, frameCache: frameCache, hostScheduler: scheduler,
            meteredMonitor: StaticDriveMeteredPathMonitor(),
            remoteReader: { source, _, _ in
                let attempt = attemptCount.withLock { count -> Int in count += 1; return count }
                await gate.enter(key: "attempt-\(attempt)", bucket: "drive-a")
                defer { gate.exit(bucket: "drive-a") }
                if attempt == 1 {
                    return RemotePosterSampleResult(
                        outcome: .none(reason: "remote sampling deferred during playback", candidates: []),
                        failure: .deferredForPlayback, bytesRead: 0
                    )
                }
                return RemotePosterSampleResult(outcome: syntheticOutcome(seed: 6), failure: nil, bytesRead: 1024)
            },
            cachedBytesReader: { _, _ in nil }
        )
        service.apply(DrivePicturePolicy(persistHistory: true, onlineMatching: false))

        let req = remoteRequest(name: "deferred-mid-read.mkv")
        let stream = service.pictureStates(for: req)
        let streamTask = Task { await collectStates(stream) }
        await gate.waitUntilStarted(key: "attempt-1")

        // Player registers while attempt 1 is running -> attempt 1 unwinds as `.deferredForPlayback`.
        let playerID = UUID()
        let origin = try #require(RemoteCacheHostScheduler.originKey(for: req.source.url))
        scheduler.register(playerID, host: origin)
        #expect(service.status.pausedForNetworkPlayback)
        gate.release(key: "attempt-1")

        // pct:N-3: deterministically wait until the deferred entry has ACTUALLY been re-queued into
        // `.frameQueued` (not on `pausedForNetworkPlayback`, which was already true after register).
        await service.waitForFrameQueuedForTesting(identity: req.identity)
        #expect(service.queuedCountForTesting == 1)
        #expect(frameCache.failure(for: req.identity) == nil)
        #expect(service.cachedState(for: req.identity) == nil)

        // Player unregisters -> queued entry immediately starts attempt 2 and finishes with `.driveFrame`!
        gate.releaseAllAndAutoRelease()
        scheduler.unregister(playerID)
        let states = await streamTask.value
        #expect(states.first == .loading)
        #expect(states.last?.extractedPicture?.kind == .driveFrame)
        #expect(attemptCount.withLock { $0 } == 2)
        #expect(frameCache.failure(for: req.identity) == nil)
        #expect(service.status.driveReadsFinished == 1)
        #expect(service.status.driveReadsTotal == 1)
    }

    @Test(.timeLimit(.minutes(1)))
    func deferredTileRequeuedDuringLongPlaybackStillApplies30SecondWaitLimit() async throws {
        // core:N-4: a tile re-queued into `.frameQueued` after playback deferral receives the normal
        // 30 s wait timer so it does not stay `.loading` for an entire movie, and finishes once playback ends.
        let root = try ArtworkTestSupport.scratchFolder("drive-picture-deferral-wait-timer")
        defer { try? FileManager.default.removeItem(at: root) }
        let frameCache = DriveFrameCache(directory: root.appendingPathComponent("drive-frames", isDirectory: true))
        let scheduler = RemoteCacheHostScheduler()
        let gate = ControlledGate()
        let sleeper = ControlledSleeper()
        let attempts = OSAllocatedUnfairLock(initialState: 0)

        let service = LiveDrivePictureService(
            lookup: nil, frameCache: frameCache, hostScheduler: scheduler,
            meteredMonitor: StaticDriveMeteredPathMonitor(),
            remoteReader: { _, _, _ in
                let n = attempts.withLock { c -> Int in c += 1; return c }
                await gate.enter(key: "defer-wait-\(n)", bucket: "drive-a")
                defer { gate.exit(bucket: "drive-a") }
                if n == 1 {
                    return RemotePosterSampleResult(
                        outcome: .none(reason: "remote sampling deferred during playback", candidates: []),
                        failure: .deferredForPlayback, bytesRead: 0
                    )
                }
                return RemotePosterSampleResult(outcome: syntheticOutcome(seed: 11), failure: nil, bytesRead: 512)
            },
            cachedBytesReader: { _, _ in nil },
            sleep: { try await sleeper.sleep($0) },
            queueWaitLimit: .seconds(30)
        )
        service.apply(DrivePicturePolicy(persistHistory: true, onlineMatching: false))

        let req = remoteRequest(name: "long-film-deferred.mkv")
        let stream = service.pictureStates(for: req)
        var iterator = stream.makeAsyncIterator()
        #expect(await iterator.next() == .loading)
        await gate.waitUntilStarted(key: "defer-wait-1")

        let playerID = UUID()
        let origin = try #require(RemoteCacheHostScheduler.originKey(for: req.source.url))
        scheduler.register(playerID, host: origin)
        gate.release(key: "defer-wait-1")

        // Entry re-enters `.frameQueued` AND arms a fresh 30 s wait timer.
        await service.waitForFrameQueuedForTesting(identity: req.identity)
        await sleeper.waitForActiveWaiters(1, matching: .seconds(30))
        sleeper.fireAll(matching: .seconds(30))

        // whole:F2 / scheduler:F2: yields provisional `.generated(.waitedTooLong)` and stays subscribed!
        #expect(await iterator.next() == .generated(.waitedTooLong))
        #expect(frameCache.failure(for: req.identity) == nil)

        // When the film eventually finishes, the still-subscribed tile receives the real frame live!
        gate.releaseAllAndAutoRelease()
        scheduler.unregister(playerID)
        await gate.waitUntilStarted(key: "defer-wait-2")
        let final = await iterator.next()
        #expect(final?.extractedPicture?.kind == .driveFrame)
        #expect(await iterator.next() == nil)
        #expect(service.cachedState(for: req.identity)?.extractedPicture?.kind == .driveFrame)
    }

    @Test(.timeLimit(.minutes(1)))
    func originDeferralBetweenChunksMarksReadStateDeferredEvenWithNoChunkInFlight() async throws {
        // core:N-2: when a player registers on the byte source's origin while no chunk is currently
        // in flight (e.g. while ffmpeg is decoding between range requests), readState is still marked
        // deferred immediately so an expiring overall deadline is never remembered as a 24 h timeout.
        let scheduler = RemoteCacheHostScheduler()
        let url = try #require(URL(string: "http://127.0.0.1:43219/decode-gap.mkv"))
        let origin = try #require(RemoteCacheHostScheduler.originKey(for: url))
        var source = MediaSource(url: url, kind: .url)
        source.driveID = "test-drive"

        let payload = Data(repeating: 0x33, count: 16)
        let readState = RemotePosterReadState()
        let byteSource = try #require(RemotePosterByteSource(
            source: source, chunkSize: 16, byteLimit: 64, requestLimit: 4,
            hostScheduler: scheduler,
            readState: readState,
            transfer: { req, _ in
                let http = HTTPURLResponse(url: req.url!, statusCode: 206, httpVersion: "HTTP/1.1",
                                           headerFields: ["Content-Range": "bytes 0-15/64", "Content-Length": "16"])!
                return .init(http: http, data: payload, sha256: "", byteCount: payload.count)
            }
        ))

        // Chunk 0 succeeds and finishes completely (0 chunks in flight afterwards).
        let chunk0 = await byteSource.read(at: 0)
        #expect(chunk0?.data == payload)
        #expect(readState.snapshot().lastFailureKind != .deferredForPlayback)

        // Player registers while NO chunk is in flight -> readState becomes deferred at once.
        let playerID = UUID()
        scheduler.register(playerID, host: origin)
        defer { scheduler.unregister(playerID) }
        #expect(readState.snapshot().lastFailureKind == .deferredForPlayback)
        await byteSource.close()
    }

    @Test func redirectTransactionBodyBeforeHeadersOnly206StillClassifiesAsNoDataWithZeroBytes() throws {
        // core:S-2: a 302 redirect carrying a small HTML body in front of a headers-only 206 response
        // must NOT inflate bytesRead or suppress `.noData` classification.
        let redirectURL = try #require(URL(string: "https://webdav.example/file.mkv"))
        let cdnURL = try #require(URL(string: "https://cdn.example/signed/file.mkv"))
        let http302 = try #require(HTTPURLResponse(
            url: redirectURL, statusCode: 302, httpVersion: "HTTP/1.1",
            headerFields: ["Location": cdnURL.absoluteString, "Content-Length": "48"]
        ))
        let http206 = try #require(HTTPURLResponse(
            url: cdnURL, statusCode: 206, httpVersion: "HTTP/1.1",
            headerFields: ["Content-Range": "bytes 0-524287/10000000", "Content-Length": "524288"]
        ))
        let now = Date(timeIntervalSince1970: 1_800_000_000)

        // Case 1: 302 (48-byte redirect body) -> 206 (headers only, 0 body bytes) + connection lost => .noData & 0 bytes.
        let reported1 = OSAllocatedUnfairLock(initialState: Int64(0))
        let transfer1 = RemotePosterChunkTransfer(
            configuration: BoundedHTTPTransfer.hardenedConfiguration(timeout: 3),
            maximumBytes: 524_288,
            firstByteNoDataTimeout: 8,
            clock: { now },
            onBytesReceived: { delta in reported1.withLock { $0 += delta } }
        )
        let result1 = transfer1.evaluateMetricsForTesting([
            .init(response: http302, headerBytesReceived: 120, bodyBytesReceived: 48, responseStartDate: now),
            .init(response: http206, headerBytesReceived: 180, bodyBytesReceived: 0, responseStartDate: now),
        ], error: URLError(.networkConnectionLost))
        guard case .failure(let err1 as RemotePosterChunkTransfer.TransferFailure) = result1 else {
            Issue.record("Expected TransferFailure.noData, got \(result1)")
            return
        }
        #expect(err1 == .noData)
        #expect(reported1.withLock { $0 } == 0)

        // Case 2: 302 (48-byte redirect body) -> 206 (256 real body bytes) + connection lost => .network & 256 bytes (not 304).
        let reported2 = OSAllocatedUnfairLock(initialState: Int64(0))
        let transfer2 = RemotePosterChunkTransfer(
            configuration: BoundedHTTPTransfer.hardenedConfiguration(timeout: 3),
            maximumBytes: 524_288,
            firstByteNoDataTimeout: 8,
            clock: { now },
            onBytesReceived: { delta in reported2.withLock { $0 += delta } }
        )
        let result2 = transfer2.evaluateMetricsForTesting([
            .init(response: http302, headerBytesReceived: 120, bodyBytesReceived: 48, responseStartDate: now),
            .init(response: http206, headerBytesReceived: 180, bodyBytesReceived: 256, responseStartDate: now),
        ], receivedResponse: http206, error: URLError(.networkConnectionLost))
        guard case .failure(let err2 as RemotePosterChunkTransfer.TransferFailure) = result2 else {
            Issue.record("Expected TransferFailure.network, got \(result2)")
            return
        }
        #expect(err2 == .network)
        #expect(reported2.withLock { $0 } == 256)
    }

    @Test(.enabled(if: ArtworkTestSupport.hasFFmpeg), .timeLimit(.minutes(1)))
    func overallDeadlineBoundsSlowDriveResolveForBothDetailedAndLegacyChooseRemote() async throws {
        // R2-S3 / F2: a slow/stalled `drives.resolve` is cut off by `overallDeadline` as `.timedOut`
        // for both `chooseRemoteDetailed` and legacy `chooseRemote`.
        struct HangingResolveDrive: RemoteDriveResolving {
            let url: URL
            func owns(_ candidate: URL) -> Bool { candidate == url }
            func driveID(of candidate: URL) -> String? { owns(candidate) ? "slow-dav" : nil }
            func resolveIfReady(_ source: MediaSource) async -> MediaSource? { try? await resolve(source) }
            func resolve(_ source: MediaSource) async throws -> MediaSource {
                try await Task.sleep(for: .seconds(60))
                return source
            }
        }

        let url = try #require(URL(string: "https://dav.example/slow-resolve.mkv"))
        var source = MediaSource(url: url, kind: .url)
        source.driveID = "slow-dav"
        let drive = HangingResolveDrive(url: url)

        let detailed = await PosterFrameSampler.chooseRemoteDetailed(
            from: source, drives: drive, tools: .locate(),
            allowMetered: true, deadline: .milliseconds(200)
        )
        #expect(detailed.failure == .timedOut)
        #expect(detailed.bytesRead == 0)

        let legacy = await PosterFrameSampler.chooseRemoteLegacy(
            from: source, drives: drive, tools: .locate(),
            overallDeadline: .milliseconds(200), hostScheduler: nil, pathAllowsSampling: { true }
        )
        guard case .none(let reason, _) = legacy else {
            Issue.record("Expected legacy timeout, got \(legacy)")
            return
        }
        #expect(reason == "drive sample timed out")
        #expect(ArtworkFrameAttempt.reason(for: reason) == .network)
    }

    @Test(.enabled(if: ArtworkTestSupport.hasFFmpeg), .timeLimit(.minutes(1)))
    func legacyChooseRemoteDefersWhenPlayerIsRegisteredOnOrigin() async throws {
        // F3: deliberately pin that legacy `chooseRemote` takes `.background` permits from the shared
        // `RemoteCacheHostScheduler` and defers cleanly (`.playing`, 60 s retry) when a player is on that origin.
        let server = try FaultyDriveServer(mode: .headersThenZeroBytesStall)
        defer { server.stop() }
        let port = try await server.start()
        let url = try #require(URL(string: "http://127.0.0.1:\(port)/poster-wall.mkv"))
        let origin = try #require(RemoteCacheHostScheduler.originKey(for: url))
        var source = MediaSource(url: url, kind: .url)
        source.driveID = "test-drive"

        let scheduler = RemoteCacheHostScheduler()
        let playerID = UUID()
        scheduler.register(playerID, host: origin)
        defer { scheduler.unregister(playerID) }

        let outcome = await PosterFrameSampler.chooseRemoteLegacy(
            from: source, drives: TestDriveResolver(url: url), tools: .locate(),
            overallDeadline: .seconds(2), hostScheduler: scheduler, pathAllowsSampling: { true }
        )
        guard case .none(let reason, _) = outcome else {
            Issue.record("Expected deferred outcome, got \(outcome)")
            return
        }
        #expect(reason == "remote sampling deferred during playback")
        #expect(ArtworkFrameAttempt.reason(for: reason) == .playing)
        #expect(server.requestCount == 0, "No upstream request should leave while a player owns this origin")

        // pct:N-1: pin the legacy `chooseRemote` scheduler selection directly.
        #expect(PosterFrameSampler.legacyHostScheduler(isIsolated: false) === RemoteMediaCache.shared.hostScheduler)
        #expect(PosterFrameSampler.legacyHostScheduler(isIsolated: true) == nil)
    }

    @Test(.timeLimit(.minutes(1)))
    func localStatPoolsIsolatePosterWallFromDriveBrowserAndRespectStatDeadline() async throws {
        // groups:S1: poster wall and drive browser use separate 2-slot stat queues, and a stat that
        // misses its deadline lets its caller continue with "not a local file" while the stuck thread
        // keeps only its own slot and total stuck threads stay bounded.
        #expect(PosterFrameSampler.maxConcurrentLocalStats == 2)
        let browserGate = DispatchSemaphore(value: 0)
        let browserTwoActive = DispatchSemaphore(value: 0)
        let browserStats = OSAllocatedUnfairLock(initialState: (active: 0, peak: 0, total: 0))
        let wallGate = DispatchSemaphore(value: 0)
        let wallTwoActive = DispatchSemaphore(value: 0)
        let wallBothExited = DispatchSemaphore(value: 0)
        let wallStats = OSAllocatedUnfairLock(initialState: (active: 0, peak: 0, total: 0, exited: 0))
        let wallSleeper = ControlledSleeper()
        let noTools = EmbeddedCoverTools(ffprobe: nil, ffmpeg: nil)
        defer {
            for _ in 0..<10 { browserGate.signal(); wallGate.signal() }
        }

        let root = try ArtworkTestSupport.scratchFolder("poster-local-stat-isolation")
        defer { try? FileManager.default.removeItem(at: root) }

        // Production `.posterWall` and `.driveBrowser` resolve to two separate bounded slot pools;
        // exercise the semaphore-blocking scenarios on per-test isolated pools so parallel tests never overlap.
        #expect(!PosterFrameSampler.sharesStatPoolForTesting(.posterWall, .driveBrowser))
        #expect(PosterFrameSampler.sharesStatPoolForTesting(.posterWall, .posterWall))
        #expect(PosterFrameSampler.sharesStatPoolForTesting(.driveBrowser, .driveBrowser))
        let browserPool = PosterFrameSampler.makeIsolatedStatPoolForTesting(name: "isolation-browser")
        let wallPool = PosterFrameSampler.makeIsolatedStatPoolForTesting(name: "isolation-wall")

        // 1. Block BOTH drive-browser stat slots on real OS threads.
        var browserTasks: [Task<PosterFrameOutcome, Never>] = []
        for i in 0..<2 {
            let url = root.appendingPathComponent("dead-share-\(i).mkv")
            browserTasks.append(Task {
                await PosterFrameSampler.choose(from: url, tools: noTools, pool: browserPool, statTimeout: nil, stat: { _ in
                    let reachedCap = browserStats.withLock { s -> Bool in
                        s.active += 1
                        s.total += 1
                        s.peak = max(s.peak, s.active)
                        return s.active == PosterFrameSampler.maxConcurrentLocalStats
                    }
                    if reachedCap { browserTwoActive.signal() }
                    browserGate.wait()
                    browserStats.withLock { s in s.active -= 1 }
                    return false
                })
            })
        }
        let browserFilled = await Task.detached(priority: .userInitiated) {
            browserTwoActive.wait(timeout: .now() + .seconds(5)) == .success
        }.value
        #expect(browserFilled)

        // While both drive-browser slots are genuinely blocked, a healthy poster-wall stat still completes!
        let healthyWallURL = root.appendingPathComponent("healthy-wall.mkv")
        let healthyWallOutcome = await PosterFrameSampler.choose(from: healthyWallURL, tools: noTools, pool: wallPool, stat: { _ in true })
        guard case .none(let wallReason, _) = healthyWallOutcome else {
            Issue.record("Expected ffmpeg-unavailable outcome after stat returned true"); return
        }
        #expect(wallReason == "ffmpeg tools unavailable", "Poster wall stat must complete despite both drive-browser slots being stuck")

        // Release drive-browser slots so we can test the reverse direction too.
        for _ in 0..<2 { browserGate.signal() }
        for task in browserTasks { _ = await task.value }
        #expect(browserStats.withLock { $0.active } == 0)

        // 2. Now block BOTH poster-wall slots on real OS threads AND enqueue 4 more poster-wall callers
        //    with an injected per-stat deadline.
        var wallTasks: [Task<PosterFrameOutcome, Never>] = []
        for i in 0..<6 {
            let url = root.appendingPathComponent("stuck-wall-\(i).mkv")
            wallTasks.append(Task {
                await PosterFrameSampler.choose(
                    from: url,
                    tools: noTools,
                    pool: wallPool,
                    statTimeout: .seconds(5),
                    sleep: { try await wallSleeper.sleep($0) },
                    stat: { _ in
                        let reachedCap = wallStats.withLock { s -> Bool in
                            s.active += 1
                            s.total += 1
                            s.peak = max(s.peak, s.active)
                            return s.active == PosterFrameSampler.maxConcurrentLocalStats
                        }
                        if reachedCap { wallTwoActive.signal() }
                        wallGate.wait()
                        let done = wallStats.withLock { s -> Bool in
                            s.active -= 1
                            s.exited += 1
                            return s.exited == PosterFrameSampler.maxConcurrentLocalStats
                        }
                        if done { wallBothExited.signal() }
                        return true
                    }
                )
            })
        }
        let wallFilled = await Task.detached(priority: .userInitiated) {
            wallTwoActive.wait(timeout: .now() + .seconds(5)) == .success
        }.value
        #expect(wallFilled)
        // Timer starts only when each stat actually begins on a slot -> only the 2 running stats have active timers!
        await wallSleeper.waitForActiveWaiters(2, matching: .seconds(5))
        #expect(wallStats.withLock { $0.peak } == PosterFrameSampler.maxConcurrentLocalStats)
        #expect(wallStats.withLock { $0.total } == PosterFrameSampler.maxConcurrentLocalStats)

        // Fire the 2 running stats' deadlines: both slots become stuck -> the 2 running stats AND the 4 queued
        // callers return immediately with `localStatTimedOutReason` (never `"not a local file"`), while only
        // 2 threads ever entered `stat`.
        wallSleeper.fireAll(matching: .seconds(5))
        for task in wallTasks {
            let outcome = await task.value
            guard case .none(let reason, _) = outcome else {
                Issue.record("Expected timed-out stat to return localStatTimedOutReason"); return
            }
            #expect(reason == PosterFrameSampler.localStatTimedOutReason)
            #expect(outcome.failure == .timedOut)
        }
        #expect(wallStats.withLock { $0.total } == PosterFrameSampler.maxConcurrentLocalStats)
        #expect(wallStats.withLock { $0.active } == PosterFrameSampler.maxConcurrentLocalStats)

        // With both poster-wall slots stuck, a fresh call returns `localStatTimedOutReason` AT ONCE
        // without queueing, waiting on its sleeper, or invoking `stat`.
        let neverFiringSleeper = ControlledSleeper()
        let extraStatEntered = OSAllocatedUnfairLock(initialState: false)
        let fastFailOutcome = await PosterFrameSampler.choose(
            from: healthyWallURL,
            tools: noTools,
            pool: wallPool,
            statTimeout: .seconds(5),
            sleep: { try await neverFiringSleeper.sleep($0) },
            stat: { _ in extraStatEntered.withLock { $0 = true }; return true }
        )
        guard case .none(let fastFailReason, _) = fastFailOutcome else {
            Issue.record("Expected fast-fail timeout while both pool slots are stuck"); return
        }
        #expect(fastFailReason == PosterFrameSampler.localStatTimedOutReason)
        #expect(fastFailOutcome.failure == .timedOut)
        #expect(!extraStatEntered.withLock { $0 }, "Fast-fail while both slots are stuck must not enter stat")

        // Meanwhile, a healthy drive-browser stat on its own slots still completes while both poster-wall threads remain stuck!
        let healthyBrowserURL = root.appendingPathComponent("healthy-browser.mkv")
        let healthyBrowserOutcome = await PosterFrameSampler.choose(from: healthyBrowserURL, tools: noTools, pool: browserPool, stat: { _ in true })
        guard case .none(let browserReason, _) = healthyBrowserOutcome else {
            Issue.record("Expected ffmpeg-unavailable outcome after browser stat returned true"); return
        }
        #expect(browserReason == "ffmpeg tools unavailable", "Drive browser stat must complete despite both poster-wall slots being stuck")

        // Cooperative pool stays responsive throughout.
        let ping = await Task.detached(priority: .utility) { 7 }.value
        #expect(ping == 7)

        // Unblock the 2 stuck poster-wall threads; slots drain cleanly back to 0 and work again.
        for _ in 0..<2 { wallGate.signal() }
        let exited = await Task.detached(priority: .userInitiated) {
            wallBothExited.wait(timeout: .now() + .seconds(5)) == .success
        }.value
        #expect(exited)
        await PosterFrameSampler.waitForLocalStatPoolCountsForTesting(maxRunning: 0, maxStuck: 0, in: wallPool)
        #expect(wallStats.withLock { $0.active } == 0)
        // A fresh healthy poster-wall stat proves the 2 slots freed cleanly.
        let recoveredOutcome = await PosterFrameSampler.choose(from: healthyWallURL, tools: noTools, pool: wallPool, stat: { _ in true })
        guard case .none(let recoveredReason, _) = recoveredOutcome else {
            Issue.record("Expected recovered poster-wall stat to succeed"); return
        }
        #expect(recoveredReason == "ffmpeg tools unavailable")
        #expect(wallStats.withLock { $0.peak } == PosterFrameSampler.maxConcurrentLocalStats)
    }

    @Test(.timeLimit(.minutes(1)))
    func queuedHealthyStatBehindSlowButFinishingStatIsNotTimedOutByQueueWait() async throws {
        // Fix round 2: deadline counts the stat itself, not time waited in the pool queue.
        // A queued healthy stat sitting behind a slow-but-finishing stat (even while the other slot
        // times out!) must NOT start its timer while queued and must succeed once a slot opens.
        let root = try ArtworkTestSupport.scratchFolder("poster-local-stat-queue-wait")
        defer { try? FileManager.default.removeItem(at: root) }
        let noTools = EmbeddedCoverTools(ffprobe: nil, ffmpeg: nil)
        let testPool = PosterFrameSampler.makeIsolatedStatPoolForTesting(name: "queue-wait")

        let slot1Gate = DispatchSemaphore(value: 0)
        let slot1Exited = DispatchSemaphore(value: 0)
        let slot2Gate = DispatchSemaphore(value: 0)
        let bothStarted = DispatchSemaphore(value: 0)
        let startedCount = OSAllocatedUnfairLock(initialState: 0)
        defer {
            slot1Gate.signal()
            slot2Gate.signal()
        }

        let slot1Sleeper = ControlledSleeper()
        let slot2Sleeper = ControlledSleeper()
        let queuedSleeper = ControlledSleeper()

        let task1 = Task {
            await PosterFrameSampler.choose(
                from: root.appendingPathComponent("slot1-stuck.mkv"),
                tools: noTools, pool: testPool, statTimeout: .seconds(5),
                sleep: { try await slot1Sleeper.sleep($0) },
                stat: { _ in
                    if startedCount.withLock({ $0 += 1; return $0 == 2 }) { bothStarted.signal() }
                    slot1Gate.wait()
                    slot1Exited.signal()
                    return true
                }
            )
        }
        let task2 = Task {
            await PosterFrameSampler.choose(
                from: root.appendingPathComponent("slot2-slow.mkv"),
                tools: noTools, pool: testPool, statTimeout: .seconds(5),
                sleep: { try await slot2Sleeper.sleep($0) },
                stat: { _ in
                    if startedCount.withLock({ $0 += 1; return $0 == 2 }) { bothStarted.signal() }
                    slot2Gate.wait()
                    return true
                }
            )
        }

        let ready = await Task.detached(priority: .userInitiated) {
            bothStarted.wait(timeout: .now() + .seconds(5)) == .success
        }.value
        #expect(ready)
        await slot1Sleeper.waitForActiveWaiters(1, matching: .seconds(5))
        await slot2Sleeper.waitForActiveWaiters(1, matching: .seconds(5))

        // Enqueue a healthy 3rd stat while both slots are busy and wait until it is registered in queuedWaiters.
        let queuedTask = Task {
            await PosterFrameSampler.choose(
                from: root.appendingPathComponent("queued-healthy.mkv"),
                tools: noTools, pool: testPool, statTimeout: .seconds(5),
                sleep: { try await queuedSleeper.sleep($0) },
                stat: { _ in true }
            )
        }
        await PosterFrameSampler.waitForLocalStatQueuedCountForTesting(1, in: testPool)

        // Time out slot 1 ONLY (1/2 stuck, not both). Firing queuedSleeper now is a no-op because
        // queuedTask's timer has NOT started while waiting in the queue!
        slot1Sleeper.fireAll(matching: .seconds(5))
        guard case .none(let r1, _) = await task1.value else {
            Issue.record("Expected slot1 to time out"); return
        }
        #expect(r1 == PosterFrameSampler.localStatTimedOutReason)
        queuedSleeper.fireAll(matching: .seconds(5))

        // Now slot 2 (slow-but-finishing) completes -> queuedTask gets slot 2, runs fast, and succeeds!
        slot2Gate.signal()
        guard case .none(let r2, _) = await task2.value else {
            Issue.record("Expected slot2 to complete after stat returned true"); return
        }
        #expect(r2 == "ffmpeg tools unavailable")

        guard case .none(let rQueued, _) = await queuedTask.value else {
            Issue.record("Expected queued healthy stat to succeed once slot2 freed"); return
        }
        #expect(rQueued == "ffmpeg tools unavailable", "Queued healthy stat must not be timed out by queue wait")

        // Clean up stuck slot1 thread so the pool drains to 0 stuck slots.
        slot1Gate.signal()
        let cleaned = await Task.detached(priority: .userInitiated) {
            slot1Exited.wait(timeout: .now() + .seconds(5)) == .success
        }.value
        #expect(cleaned)
        await PosterFrameSampler.waitForLocalStatPoolCountsForTesting(maxRunning: 0, maxStuck: 0, in: testPool)
    }

    @Test(.timeLimit(.minutes(1)))
    func cancelledHealthyRunningStatsDoNotFalseTimeoutQueuedCaller() async throws {
        // S1(a): cancelling two running stats on a working disk (before their deadline fires) must NOT
        // mark them stuck or fail a live queued caller; once the stats return, the queued caller succeeds.
        let root = try ArtworkTestSupport.scratchFolder("poster-local-stat-cancel-healthy")
        defer { try? FileManager.default.removeItem(at: root) }
        let noTools = EmbeddedCoverTools(ffprobe: nil, ffmpeg: nil)
        let testPool = PosterFrameSampler.makeIsolatedStatPoolForTesting(name: "cancel-healthy")

        let slot1Gate = DispatchSemaphore(value: 0)
        let slot2Gate = DispatchSemaphore(value: 0)
        let bothStarted = DispatchSemaphore(value: 0)
        let startedCount = OSAllocatedUnfairLock(initialState: 0)
        defer {
            slot1Gate.signal()
            slot2Gate.signal()
        }

        let sleeper = ControlledSleeper()
        let task1 = Task {
            await PosterFrameSampler.choose(
                from: root.appendingPathComponent("healthy-cancel-1.mkv"),
                tools: noTools, pool: testPool, statTimeout: .seconds(5),
                sleep: { try await sleeper.sleep($0) },
                stat: { _ in
                    if startedCount.withLock({ $0 += 1; return $0 == 2 }) { bothStarted.signal() }
                    slot1Gate.wait()
                    return true
                }
            )
        }
        let task2 = Task {
            await PosterFrameSampler.choose(
                from: root.appendingPathComponent("healthy-cancel-2.mkv"),
                tools: noTools, pool: testPool, statTimeout: .seconds(5),
                sleep: { try await sleeper.sleep($0) },
                stat: { _ in
                    if startedCount.withLock({ $0 += 1; return $0 == 2 }) { bothStarted.signal() }
                    slot2Gate.wait()
                    return true
                }
            )
        }

        let ready = await Task.detached(priority: .userInitiated) {
            bothStarted.wait(timeout: .now() + .seconds(5)) == .success
        }.value
        #expect(ready)
        await sleeper.waitForActiveWaiters(2, matching: .seconds(5))

        // Queue a 3rd live caller behind the two running stats.
        let liveQueuedTask = Task {
            await PosterFrameSampler.choose(
                from: root.appendingPathComponent("live-queued.mkv"),
                tools: noTools, pool: testPool, statTimeout: .seconds(5),
                sleep: { try await sleeper.sleep($0) },
                stat: { _ in true }
            )
        }
        await PosterFrameSampler.waitForLocalStatQueuedCountForTesting(1, in: testPool)

        // Cancel BOTH running callers while their stats are still running (deadline has NOT fired).
        task1.cancel()
        task2.cancel()
        _ = await task1.value
        _ = await task2.value

        // Before the abandoned deadline fires: stuck == 0 and the 3rd live caller is still queued (NOT failed!).
        let snapBeforeDeadline = PosterFrameSampler.localStatPoolSnapshotForTesting(testPool)
        #expect(snapBeforeDeadline.running == PosterFrameSampler.maxConcurrentLocalStats)
        #expect(snapBeforeDeadline.stuck == 0, "Cancelled healthy stats must not be counted as stuck before their deadline passes")
        #expect(snapBeforeDeadline.queued == 1, "Live queued caller must not be false-timed-out by cancelled healthy stats")

        // The two healthy stats finish normally -> the 3rd live caller executes and gets its real result.
        slot1Gate.signal()
        slot2Gate.signal()
        guard case .none(let liveReason, _) = await liveQueuedTask.value else {
            Issue.record("Expected live queued caller to complete after healthy stats returned"); return
        }
        #expect(liveReason == "ffmpeg tools unavailable")
        await PosterFrameSampler.waitForLocalStatPoolCountsForTesting(maxRunning: 0, maxStuck: 0, in: testPool)
        let finalSnap = PosterFrameSampler.localStatPoolSnapshotForTesting(testPool)
        #expect(finalSnap.running == 0 && finalSnap.stuck == 0 && finalSnap.queued == 0)
    }

    @Test(.timeLimit(.minutes(1)))
    func cancelledHungRunningStatsBecomeStuckAfterAbandonedDeadlineAndPoolRecovers() async throws {
        // S1(b)+(c): when both slots hang and both callers are cancelled, their abandoned deadlines stay
        // armed; once the deadline passes, stuck reaches 2, both the live queued caller and any fresh caller
        // fail fast with `localStatTimedOutReason`, and the pool serves again once a stuck stat returns.
        let root = try ArtworkTestSupport.scratchFolder("poster-local-stat-cancel-hung")
        defer { try? FileManager.default.removeItem(at: root) }
        let noTools = EmbeddedCoverTools(ffprobe: nil, ffmpeg: nil)
        let testPool = PosterFrameSampler.makeIsolatedStatPoolForTesting(name: "cancel-hung")

        let slot1Gate = DispatchSemaphore(value: 0)
        let slot2Gate = DispatchSemaphore(value: 0)
        let slot1Exited = DispatchSemaphore(value: 0)
        let slot2Exited = DispatchSemaphore(value: 0)
        let bothStarted = DispatchSemaphore(value: 0)
        let startedCount = OSAllocatedUnfairLock(initialState: 0)
        defer {
            slot1Gate.signal()
            slot2Gate.signal()
        }

        let abandonedSleeper = ControlledSleeper()
        let neverFiringSleeper = ControlledSleeper()

        let task1 = Task {
            await PosterFrameSampler.choose(
                from: root.appendingPathComponent("cancel-slot1.mkv"),
                tools: noTools, pool: testPool, statTimeout: .seconds(5),
                sleep: { try await abandonedSleeper.sleep($0) },
                stat: { _ in
                    if startedCount.withLock({ $0 += 1; return $0 == 2 }) { bothStarted.signal() }
                    slot1Gate.wait()
                    slot1Exited.signal()
                    return true
                }
            )
        }
        let task2 = Task {
            await PosterFrameSampler.choose(
                from: root.appendingPathComponent("cancel-slot2.mkv"),
                tools: noTools, pool: testPool, statTimeout: .seconds(5),
                sleep: { try await abandonedSleeper.sleep($0) },
                stat: { _ in
                    if startedCount.withLock({ $0 += 1; return $0 == 2 }) { bothStarted.signal() }
                    slot2Gate.wait()
                    slot2Exited.signal()
                    return true
                }
            )
        }

        let ready = await Task.detached(priority: .userInitiated) {
            bothStarted.wait(timeout: .now() + .seconds(5)) == .success
        }.value
        #expect(ready)
        await abandonedSleeper.waitForActiveWaiters(2, matching: .seconds(5))

        // First verify cancelling a queued caller while both slots are busy cleans up cleanly.
        let cancelledQueuedEntered = OSAllocatedUnfairLock(initialState: false)
        let queuedToCancel = Task {
            await PosterFrameSampler.choose(
                from: root.appendingPathComponent("cancel-queued.mkv"),
                tools: noTools, pool: testPool, statTimeout: .seconds(5),
                sleep: { try await neverFiringSleeper.sleep($0) },
                stat: { _ in cancelledQueuedEntered.withLock { $0 = true }; return true }
            )
        }
        await PosterFrameSampler.waitForLocalStatQueuedCountForTesting(1, in: testPool)
        queuedToCancel.cancel()
        _ = await queuedToCancel.value
        #expect(!cancelledQueuedEntered.withLock { $0 })
        #expect(PosterFrameSampler.localStatPoolSnapshotForTesting(testPool).queued == 0)

        // Queue a live 3rd caller, then cancel BOTH hung running callers before their deadlines fire.
        let liveQueuedEntered = OSAllocatedUnfairLock(initialState: false)
        let liveQueuedTask = Task {
            await PosterFrameSampler.choose(
                from: root.appendingPathComponent("live-queued-hung.mkv"),
                tools: noTools, pool: testPool, statTimeout: .seconds(5),
                sleep: { try await neverFiringSleeper.sleep($0) },
                stat: { _ in liveQueuedEntered.withLock { $0 = true }; return true }
            )
        }
        await PosterFrameSampler.waitForLocalStatQueuedCountForTesting(1, in: testPool)

        task1.cancel()
        task2.cancel()
        _ = await task1.value
        _ = await task2.value
        // Before the abandoned deadlines fire, stuck is still 0.
        let snapBeforeDeadline = PosterFrameSampler.localStatPoolSnapshotForTesting(testPool)
        #expect(snapBeforeDeadline.running == PosterFrameSampler.maxConcurrentLocalStats)
        #expect(snapBeforeDeadline.stuck == 0)

        // Now the abandoned 5 s deadlines fire -> stuck == 2 and the queued live caller fails fast!
        abandonedSleeper.fireAll(matching: .seconds(5))
        await PosterFrameSampler.waitForLocalStatStuckCountForTesting(PosterFrameSampler.maxConcurrentLocalStats, in: testPool)
        let snapAfterDeadline = PosterFrameSampler.localStatPoolSnapshotForTesting(testPool)
        #expect(snapAfterDeadline.running == PosterFrameSampler.maxConcurrentLocalStats)
        #expect(snapAfterDeadline.stuck == PosterFrameSampler.maxConcurrentLocalStats)

        guard case .none(let queuedReason, _) = await liveQueuedTask.value else {
            Issue.record("Expected queued live caller to fail fast once both abandoned stats timed out"); return
        }
        #expect(queuedReason == PosterFrameSampler.localStatTimedOutReason)
        #expect(!liveQueuedEntered.withLock { $0 })

        // A fresh new caller also returns `localStatTimedOutReason` at once without entering `stat`.
        let extraStatEntered = OSAllocatedUnfairLock(initialState: false)
        let extraOutcome = await PosterFrameSampler.choose(
            from: root.appendingPathComponent("fourth-call.mkv"),
            tools: noTools, pool: testPool, statTimeout: .seconds(5),
            sleep: { try await neverFiringSleeper.sleep($0) },
            stat: { _ in extraStatEntered.withLock { $0 = true }; return true }
        )
        guard case .none(let extraReason, _) = extraOutcome else {
            Issue.record("Expected fresh caller to time out immediately when both abandoned slots are stuck"); return
        }
        #expect(extraReason == PosterFrameSampler.localStatTimedOutReason)
        #expect(extraOutcome.failure == .timedOut)
        #expect(!extraStatEntered.withLock { $0 })

        // When one stuck stat finally returns, its slot is freed and the pool serves a healthy stat again.
        slot1Gate.signal()
        let firstExited = await Task.detached(priority: .userInitiated) {
            slot1Exited.wait(timeout: .now() + .seconds(5)) == .success
        }.value
        #expect(firstExited)
        await PosterFrameSampler.waitForLocalStatPoolCountsForTesting(maxRunning: 1, maxStuck: 1, in: testPool)
        let recoveredOutcome = await PosterFrameSampler.choose(
            from: root.appendingPathComponent("recovered-after-one-slot.mkv"),
            tools: noTools, pool: testPool, statTimeout: .seconds(5),
            sleep: { try await neverFiringSleeper.sleep($0) },
            stat: { _ in true }
        )
        guard case .none(let recoveredReason, _) = recoveredOutcome else {
            Issue.record("Expected pool to recover once a stuck slot exited"); return
        }
        #expect(recoveredReason == "ffmpeg tools unavailable")

        // Release the remaining blocked thread so the pool returns cleanly to (0, 0, 0).
        slot2Gate.signal()
        let secondExited = await Task.detached(priority: .userInitiated) {
            slot2Exited.wait(timeout: .now() + .seconds(5)) == .success
        }.value
        #expect(secondExited)
        await PosterFrameSampler.waitForLocalStatPoolCountsForTesting(maxRunning: 0, maxStuck: 0, in: testPool)
        let finalSnap = PosterFrameSampler.localStatPoolSnapshotForTesting(testPool)
        #expect(finalSnap.running == 0 && finalSnap.stuck == 0 && finalSnap.queued == 0)
    }

    @Test(.timeLimit(.minutes(1)))
    func nilTimeoutAbandonedStatMarksStuckAcrossCancelAndDeadlineOrders() async throws {
        // T1 + P1: exercise the drive-browser `statTimeout: nil` path with the default 5 s abandoned deadline
        // across all three orderings: (i) cancel while running, then default deadline fires -> stuck == 1;
        // (ii) default deadline fires while waiting -> NOT stuck, then cancel -> stuck == 1 at once (`markStuckNow`);
        // (iii) cancel while running and stat returns before deadline -> never stuck.
        let root = try ArtworkTestSupport.scratchFolder("poster-local-stat-nil-abandoned")
        defer { try? FileManager.default.removeItem(at: root) }
        let noTools = EmbeddedCoverTools(ffprobe: nil, ffmpeg: nil)

        // (i) Cancelled while running, then injected default 5 s deadline fires -> stuck == 1; returns -> (0, 0, 0).
        do {
            let pool = PosterFrameSampler.makeIsolatedStatPoolForTesting(name: "nil-cancel-then-deadline")
            let sleeper = ControlledSleeper()
            let started = DispatchSemaphore(value: 0)
            let gate = DispatchSemaphore(value: 0)
            defer { gate.signal() }

            let task = Task {
                await PosterFrameSampler.choose(
                    from: root.appendingPathComponent("nil-case-1.mkv"),
                    tools: noTools, pool: pool, statTimeout: nil,
                    sleep: { try await sleeper.sleep($0) },
                    stat: { _ in
                        started.signal()
                        gate.wait()
                        return true
                    }
                )
            }
            let didStart = await Task.detached(priority: .userInitiated) {
                started.wait(timeout: .now() + .seconds(5)) == .success
            }.value
            #expect(didStart)
            await sleeper.waitForActiveWaiters(1, matching: PosterFrameSampler.defaultLocalStatTimeout)

            task.cancel()
            let beforeFire = PosterFrameSampler.localStatPoolSnapshotForTesting(pool)
            #expect(beforeFire.running == 1 && beforeFire.stuck == 0 && beforeFire.queued == 0)

            sleeper.fireAll(matching: PosterFrameSampler.defaultLocalStatTimeout)
            await PosterFrameSampler.waitForLocalStatDeadlinePassCountForTesting(1, in: pool)
            let afterFire = PosterFrameSampler.localStatPoolSnapshotForTesting(pool)
            #expect(afterFire.running == 1 && afterFire.stuck == 1 && afterFire.queued == 0,
                    "Abandoned nil-timeout stat must enter activeStuck once the default 5 s deadline fires")

            gate.signal()
            _ = await task.value
            await PosterFrameSampler.waitForLocalStatPoolCountsForTesting(maxRunning: 0, maxStuck: 0, in: pool)
            let finalSnap = PosterFrameSampler.localStatPoolSnapshotForTesting(pool)
            #expect(finalSnap.running == 0 && finalSnap.stuck == 0 && finalSnap.queued == 0)
        }

        // (ii) Default 5 s deadline fires first while nil caller still waits -> NOT stuck;
        //      then caller is cancelled -> stuck == 1 at once (`markStuckNow`); returns -> (0, 0, 0).
        do {
            let pool = PosterFrameSampler.makeIsolatedStatPoolForTesting(name: "nil-deadline-then-cancel")
            let sleeper = ControlledSleeper()
            let started = DispatchSemaphore(value: 0)
            let gate = DispatchSemaphore(value: 0)
            defer { gate.signal() }

            let task = Task {
                await PosterFrameSampler.choose(
                    from: root.appendingPathComponent("nil-case-2.mkv"),
                    tools: noTools, pool: pool, statTimeout: nil,
                    sleep: { try await sleeper.sleep($0) },
                    stat: { _ in
                        started.signal()
                        gate.wait()
                        return true
                    }
                )
            }
            let didStart = await Task.detached(priority: .userInitiated) {
                started.wait(timeout: .now() + .seconds(5)) == .success
            }.value
            #expect(didStart)
            await sleeper.waitForActiveWaiters(1, matching: PosterFrameSampler.defaultLocalStatTimeout)

            sleeper.fireAll(matching: PosterFrameSampler.defaultLocalStatTimeout)
            await PosterFrameSampler.waitForLocalStatDeadlinePassCountForTesting(1, in: pool)
            let whileStillWaiting = PosterFrameSampler.localStatPoolSnapshotForTesting(pool)
            #expect(whileStillWaiting.running == 1 && whileStillWaiting.stuck == 0 && whileStillWaiting.queued == 0,
                    "Uncancelled nil-timeout caller has no per-stat deadline of its own and must not be marked stuck")

            task.cancel()
            let immediatelyAfterCancel = PosterFrameSampler.localStatPoolSnapshotForTesting(pool)
            #expect(immediatelyAfterCancel.running == 1 && immediatelyAfterCancel.stuck == 1 && immediatelyAfterCancel.queued == 0,
                    "Cancelling after the default deadline already passed must mark the stat stuck at once")

            gate.signal()
            _ = await task.value
            await PosterFrameSampler.waitForLocalStatPoolCountsForTesting(maxRunning: 0, maxStuck: 0, in: pool)
            let finalSnap = PosterFrameSampler.localStatPoolSnapshotForTesting(pool)
            #expect(finalSnap.running == 0 && finalSnap.stuck == 0 && finalSnap.queued == 0)
        }

        // (iii) Nil caller cancelled while running whose stat returns before the deadline was never stuck.
        do {
            let pool = PosterFrameSampler.makeIsolatedStatPoolForTesting(name: "nil-cancel-returns-early")
            let sleeper = ControlledSleeper()
            let started = DispatchSemaphore(value: 0)
            let gate = DispatchSemaphore(value: 0)
            defer { gate.signal() }

            let task = Task {
                await PosterFrameSampler.choose(
                    from: root.appendingPathComponent("nil-case-3.mkv"),
                    tools: noTools, pool: pool, statTimeout: nil,
                    sleep: { try await sleeper.sleep($0) },
                    stat: { _ in
                        started.signal()
                        gate.wait()
                        return true
                    }
                )
            }
            let didStart = await Task.detached(priority: .userInitiated) {
                started.wait(timeout: .now() + .seconds(5)) == .success
            }.value
            #expect(didStart)
            await sleeper.waitForActiveWaiters(1, matching: PosterFrameSampler.defaultLocalStatTimeout)

            task.cancel()
            let beforeReturn = PosterFrameSampler.localStatPoolSnapshotForTesting(pool)
            #expect(beforeReturn.running == 1 && beforeReturn.stuck == 0 && beforeReturn.queued == 0)

            gate.signal()
            _ = await task.value
            await PosterFrameSampler.waitForLocalStatPoolCountsForTesting(maxRunning: 0, maxStuck: 0, in: pool)
            let finalSnap = PosterFrameSampler.localStatPoolSnapshotForTesting(pool)
            #expect(finalSnap.running == 0 && finalSnap.stuck == 0 && finalSnap.queued == 0)
        }
    }

    @Test(.timeLimit(.minutes(1)))
    func productionCallSitesSelectPosterWallAndDriveBrowserPools() async throws {
        // T4: verify the two production call sites pick their intended static pools so swapping them fails a test.
        let root = try ArtworkTestSupport.scratchFolder("poster-local-stat-pool-selection")
        defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appendingPathComponent("sample.mkv")
        try Data([0]).write(to: file)
        let noTools = EmbeddedCoverTools(ffprobe: nil, ffmpeg: nil)

        let wallObserved = OSAllocatedUnfairLock(initialState: [PosterFrameSampler.LocalStatPool]())
        _ = await PosterFrameSampler.$observedStatPoolForTesting.withValue({ pool in
            wallObserved.withLock { $0.append(pool) }
        }) {
            await PosterFrameSampler.choose(from: file, tools: noTools)
        }
        let wallPools = wallObserved.withLock { $0 }
        #expect(wallPools.count == 1)
        #expect(PosterFrameSampler.sharesStatPoolForTesting(wallPools[0], .posterWall))
        #expect(!PosterFrameSampler.sharesStatPoolForTesting(wallPools[0], .driveBrowser))

        let browserObserved = OSAllocatedUnfairLock(initialState: [PosterFrameSampler.LocalStatPool]())
        let browserReader = LiveDrivePictureService.defaultLocalReader(tools: noTools)
        _ = await PosterFrameSampler.$observedStatPoolForTesting.withValue({ pool in
            browserObserved.withLock { $0.append(pool) }
        }) {
            await browserReader(file)
        }
        let browserPools = browserObserved.withLock { $0 }
        #expect(browserPools.count == 1)
        #expect(PosterFrameSampler.sharesStatPoolForTesting(browserPools[0], .driveBrowser))
        #expect(!PosterFrameSampler.sharesStatPoolForTesting(browserPools[0], .posterWall))
    }

    @Test(.timeLimit(.minutes(1)))
    func localStatTimeoutMapsToTenMinuteMemoryOnlyFailureInDriveBrowserAndPosterWall() async throws {
        // Fix round 2: local stat timeout maps to `.network` (10 min retry, never 24 h `.unreadable`)
        // for the poster wall, and to `.timedOut` remembered in memory ONLY for 10 min (not on disk,
        // not 24 h) for the drive browser.
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        #expect(PosterFrameFailure.from(reason: PosterFrameSampler.localStatTimedOutReason) == .timedOut)
        let wallAttempt = ArtworkFrameAttempt(reason: ArtworkFrameAttempt.reason(for: PosterFrameSampler.localStatTimedOutReason), at: now)
        #expect(wallAttempt.reason == .network)
        #expect(wallAttempt.retryAt == now.addingTimeInterval(600))

        let root = try ArtworkTestSupport.scratchFolder("drive-picture-local-stat-timeout-10m")
        defer { try? FileManager.default.removeItem(at: root) }
        let clock = FakeArtworkClock(now)
        let frameCacheDir = root.appendingPathComponent("drive-frames", isDirectory: true)
        let frameCache = DriveFrameCache(directory: frameCacheDir, clock: { clock.now() })
        let reads = OSAllocatedUnfairLock(initialState: 0)
        let shouldTimeOut = OSAllocatedUnfairLock(initialState: true)

        let service = LiveDrivePictureService(
            lookup: nil, frameCache: frameCache, meteredMonitor: StaticDriveMeteredPathMonitor(),
            remoteReader: { _, _, _ in
                RemotePosterSampleResult(outcome: .none(reason: "unused", candidates: []), failure: .unavailable, bytesRead: 0)
            },
            cachedBytesReader: { _, _ in nil },
            localReader: { _ in
                reads.withLock { $0 += 1 }
                if shouldTimeOut.withLock({ $0 }) {
                    return .none(reason: PosterFrameSampler.localStatTimedOutReason, candidates: [])
                }
                return syntheticOutcome(seed: 5)
            },
            clock: { clock.now() }
        )
        service.apply(DrivePicturePolicy(persistHistory: true, onlineMatching: false))

        let req = localRequest(url: root.appendingPathComponent("waking-disk.mkv"), order: 0)
        let first = await collectStates(service.pictureStates(for: req))
        #expect(first.last == .generated(.failed(.timedOut)))
        #expect(reads.withLock { $0 } == 1)

        // Never persisted to disk (even with persistHistory == true): a fresh service / cache sees no disk failure.
        await service.drainBackgroundDiskWorkForTesting()
        #expect(frameCache.failureEntry(for: req.identity) == nil, "Local timeout must not persist to disk")

        // Within 10 minutes (at +5 min): remembered in memory -> zero new local reads.
        clock.advance(seconds: 300)
        let within10m = await collectStates(service.pictureStates(for: req))
        #expect(within10m.last == .generated(.failed(.timedOut)))
        #expect(reads.withLock { $0 } == 1)

        // Past 10 minutes (at +10 min + 1 s, well before 24 h): memory entry expires and retries cleanly!
        shouldTimeOut.withLock { $0 = false }
        clock.advance(seconds: 301)
        let after10m = await collectStates(service.pictureStates(for: req))
        #expect(after10m.last?.extractedPicture?.kind == .shareFrame)
        #expect(reads.withLock { $0 } == 2)
    }

    @Test(.enabled(if: ArtworkTestSupport.hasFFmpeg), .timeLimit(.minutes(1)))
    func laterRangeEOFAfterInitialBodyBytesIsUnavailableNeverNoData() async throws {
        // N-b: if chunk 0 delivered body bytes (e.g. partial container header) and a later seek range
        // returns headers + immediate EOF, the file-level classification must be `.unavailable`, NEVER `.noData`.
        final class FirstChunkThenEOFServer: @unchecked Sendable {
            private let listener: NWListener
            private let queue = DispatchQueue(label: "test.nb.server")
            private let lock = NSLock()
            private var held: [NWConnection] = []
            private var requests = 0

            init() throws {
                let params = NWParameters.tcp
                params.requiredInterfaceType = .loopback
                self.listener = try NWListener(using: params, on: SyntheticFixturePorts.nextFramePort())
            }

            func start() async throws -> UInt16 {
                listener.newConnectionHandler = { [weak self] conn in self?.handle(conn) }
                return try await withCheckedThrowingContinuation { cont in
                    let done = OSAllocatedUnfairLock(initialState: false)
                    listener.stateUpdateHandler = { [weak self] state in
                        guard let self else { return }
                        switch state {
                        case .ready:
                            if done.withLock({ let old = $0; $0 = true; return !old }) {
                                cont.resume(returning: self.listener.port?.rawValue ?? 0)
                            }
                        case .failed(let e):
                            if done.withLock({ let old = $0; $0 = true; return !old }) {
                                cont.resume(throwing: e)
                            }
                        default: break
                        }
                    }
                    listener.start(queue: queue)
                }
            }

            func stop() {
                let conns = lock.withLock { let c = held; held.removeAll(); return c }
                for c in conns { c.cancel() }
                listener.cancel()
            }

            private func handle(_ conn: NWConnection) {
                conn.start(queue: queue)
                conn.receive(minimumIncompleteLength: 1, maximumLength: 16 * 1024) { [weak self] data, _, _, _ in
                    guard let self, data != nil else { conn.cancel(); return }
                    let n = self.lock.withLock { self.requests += 1; self.held.append(conn); return self.requests }
                    if n == 1 {
                        // Valid 206 MP4 ftyp + moov-at-end header so ffprobe seeks to a later range.
                        var body = Data(repeating: 0, count: 524_288)
                        let ftyp: [UInt8] = [0x00, 0x00, 0x00, 0x18, 0x66, 0x74, 0x79, 0x70,
                                             0x69, 0x73, 0x6F, 0x6D, 0x00, 0x00, 0x02, 0x00,
                                             0x69, 0x73, 0x6F, 0x6D, 0x6D, 0x70, 0x34, 0x31,
                                             // mdat box pointing to offset 2_000_000 (forces ffprobe seek)
                                             0x00, 0x1E, 0x84, 0x68, 0x6D, 0x64, 0x61, 0x74]
                        body.replaceSubrange(0..<ftyp.count, with: ftyp)
                        let head = "HTTP/1.1 206 Partial Content\r\nContent-Type: video/mp4\r\nAccept-Ranges: bytes\r\nContent-Range: bytes 0-524287/3000000\r\nContent-Length: 524288\r\nConnection: close\r\n\r\n"
                        conn.send(content: Data(head.utf8) + body, contentContext: .finalMessage, isComplete: true,
                                  completion: .contentProcessed { _ in })
                    } else {
                        // Subsequent range request returns 206 headers + immediate 0-byte EOF!
                        let head = "HTTP/1.1 206 Partial Content\r\nContent-Type: video/mp4\r\nAccept-Ranges: bytes\r\nContent-Range: bytes 1572864-2097151/3000000\r\nContent-Length: 524288\r\nConnection: close\r\n\r\n"
                        conn.send(content: Data(head.utf8), contentContext: .finalMessage, isComplete: true,
                                  completion: .contentProcessed { _ in })
                    }
                }
            }
        }

        let server = try FirstChunkThenEOFServer()
        defer { server.stop() }
        let port = try await server.start()
        let url = try #require(URL(string: "http://127.0.0.1:\(port)/tail-eof.mp4"))
        var source = MediaSource(url: url, kind: .url)
        source.driveID = "test-drive"

        let result = await PosterFrameSampler.chooseRemoteDetailed(
            from: source, drives: TestDriveResolver(url: url), tools: .locate(),
            allowMetered: true, deadline: .seconds(4), pathAllowsSampling: { true }
        )
        #expect(result.bytesRead >= 524_288)
        #expect(result.failure != .noData, "Earlier body bytes already arrived, so later range EOF must never be .noData")
    }

    @Test(.enabled(if: ArtworkTestSupport.hasFFmpeg))
    func dropAfterBodyBytesArrivedIsNeverNoDataAndReportsBytesRead() async throws {
        let server = try FaultyDriveServer(mode: .headersPartialBodyThenDrop(sentBytes: 256))
        defer { server.stop() }
        let port = try await server.start()
        let url = try #require(URL(string: "http://127.0.0.1:\(port)/partial.mkv"))
        var source = MediaSource(url: url, kind: .url)
        source.driveID = "test-drive"

        let result = await PosterFrameSampler.chooseRemoteDetailed(
            from: source, drives: TestDriveResolver(url: url), tools: .locate(),
            allowMetered: false, deadline: .seconds(2), pathAllowsSampling: { true }
        )
        #expect(result.failure != .noData)
        #expect(result.failure == .unavailable)
        #expect(result.bytesRead >= 256)
    }

    @Test(.enabled(if: ArtworkTestSupport.hasFFmpeg))
    func stallBeforeHeadersClassifiesAsTimedOutNotNoData() async throws {
        let server = try FaultyDriveServer(mode: .stallBeforeHeaders)
        defer { server.stop() }
        let port = try await server.start()
        let url = try #require(URL(string: "http://127.0.0.1:\(port)/hang.mkv"))
        var source = MediaSource(url: url, kind: .url)
        source.driveID = "test-drive"

        let result = await PosterFrameSampler.chooseRemoteDetailed(
            from: source, drives: TestDriveResolver(url: url), tools: .locate(),
            allowMetered: false, deadline: .milliseconds(350), pathAllowsSampling: { true }
        )
        #expect(result.failure == .timedOut)
        #expect(result.bytesRead == 0)
    }

    @Test func byteSourceBudgetExhaustedAndMeteredPathTypedFailures() async throws {
        let url = try #require(URL(string: "https://drive.example/video.mkv"))
        var source = MediaSource(url: url, kind: .url)
        source.driveID = "test-drive"

        let byteSource = try #require(RemotePosterByteSource(
            source: source, chunkSize: 1024, byteLimit: 512, requestLimit: 4,
            transfer: { _, _ in
                Issue.record("Transfer must not run when byte budget is already smaller than one chunk")
                throw URLError(.cancelled)
            }
        ))
        #expect(await byteSource.read(at: 0) == nil)
        #expect(await byteSource.lastFailureKind == .budgetExhausted)

        let metered = await PosterFrameSampler.chooseRemoteDetailed(
            from: source, drives: TestDriveResolver(url: url), tools: .locate(),
            allowMetered: false, deadline: .seconds(2), pathAllowsSampling: { false }
        )
        #expect(metered.failure == .metered)
        #expect(metered.bytesRead == 0)
    }

    @Test func noDataRememberedFor24HoursAndClearedByReadAgain() async throws {
        let root = try ArtworkTestSupport.scratchFolder("drive-picture-nodata-memory")
        defer { try? FileManager.default.removeItem(at: root) }
        let clock = FakeArtworkClock(Date(timeIntervalSince1970: 1_800_000_000))
        let frameCache = DriveFrameCache(directory: root.appendingPathComponent("drive-frames", isDirectory: true),
                                         clock: { clock.now() })
        let lock = NSLock()
        var reads = 0
        var shouldFail = true

        let service = LiveDrivePictureService(
            lookup: nil, frameCache: frameCache, meteredMonitor: StaticDriveMeteredPathMonitor(),
            remoteReader: { _, _, _ in
                let fail = lock.withLock { () -> Bool in reads += 1; return shouldFail }
                if fail {
                    return RemotePosterSampleResult(outcome: .none(reason: "drive sent no data", candidates: []),
                                                    failure: .noData, bytesRead: 0)
                }
                return RemotePosterSampleResult(outcome: syntheticOutcome(seed: 9), failure: nil, bytesRead: 4096)
            },
            cachedBytesReader: { _, _ in nil },
            localReader: { _ in .none(reason: "unused", candidates: []) },
            clock: { clock.now() }
        )
        service.apply(DrivePicturePolicy(persistHistory: true, onlineMatching: false))
        let req = remoteRequest(name: "nodata.mkv")

        // First read fails with .noData.
        #expect((await collectStates(service.pictureStates(for: req))).last == .noData)
        #expect(lock.withLock { reads == 1 })

        // Second request within 24 h makes ZERO reads.
        clock.advance(seconds: 3_600)
        #expect((await collectStates(service.pictureStates(for: req))).last == .noData)
        #expect(lock.withLock { reads == 1 })

        // Also persists to disk so a fresh service instance within 24 h still makes ZERO reads.
        let secondService = LiveDrivePictureService(
            lookup: nil, frameCache: frameCache, meteredMonitor: StaticDriveMeteredPathMonitor(),
            remoteReader: { _, _, _ in
                lock.withLock { reads += 1 }
                return RemotePosterSampleResult(outcome: syntheticOutcome(seed: 9), failure: nil, bytesRead: 4096)
            },
            cachedBytesReader: { _, _ in nil },
            localReader: { _ in .none(reason: "unused", candidates: []) },
            clock: { clock.now() }
        )
        secondService.apply(DrivePicturePolicy(persistHistory: true, onlineMatching: false))
        #expect((await collectStates(secondService.pictureStates(for: req))).last == .noData)
        #expect(lock.withLock { reads == 1 })

        // `readAgain` clears both memory and disk failure memory -> reads again and succeeds!
        lock.withLock { shouldFail = false }
        service.readAgain([req.identity])
        await service.drainBackgroundDiskWorkForTesting()
        let retried = await collectStates(service.pictureStates(for: req))
        #expect(retried.last?.extractedPicture?.kind == .driveFrame)
        #expect(lock.withLock { reads == 2 })

        // Separate file verifies automatic expiry after 24 h without readAgain.
        let req2 = remoteRequest(name: "nodata-expire.mkv")
        lock.withLock { shouldFail = true }
        #expect((await collectStates(service.pictureStates(for: req2))).last == .noData)
        #expect(lock.withLock { reads == 3 })
        clock.advance(seconds: 24 * 3_600 + 1)
        lock.withLock { shouldFail = false }
        let afterTTL = await collectStates(service.pictureStates(for: req2))
        #expect(afterTTL.last?.extractedPicture?.kind == .driveFrame)
        #expect(lock.withLock { reads == 4 })
    }

    // MARK: 3. B6 Cached bytes through RemoteMediaCache loopback without upstream fetch

    @Test(.enabled(if: ArtworkTestSupport.hasFFmpeg))
    func cachedBytesYieldsFrameThroughLoopbackWithZeroUpstreamFetches() async throws {
        let root = try ArtworkTestSupport.scratchFolder("drive-picture-b6")
        defer { try? FileManager.default.removeItem(at: root) }

        let clip = root.appendingPathComponent("sample.mkv")
        try await ArtworkTestSupport.makeVideo(at: clip, seconds: 3, size: "160x120")
        let bytes = try Data(contentsOf: clip)

        let origin = try SimpleRangeOrigin(data: bytes, etag: "\"v1-etag\"")
        defer { origin.stop() }
        let originURL = try await origin.start()

        let cacheRoot = root.appendingPathComponent("RemoteBytes", isDirectory: true)
        let stableURL = URL(string: "https://drive.example/dav/Movies/sample.mkv")!
        let driveID = "webdav-b6"

        // Populate RemoteMediaCache the exact way playback does (using ETag validator!).
        let writerCache = RemoteMediaCache(root: cacheRoot, capacity: 1 << 23, blockSize: 16 * 1024,
                                           minimumFreeSpace: 1024, freeSpace: { _ in 1 << 30 }, clock: { 0 })
        let playbackIdentity = try #require(RemoteCacheRouting.driveIdentity(
            driveID: driveID, stable: stableURL,
            version: RemoteDriveVersion(size: Int64(bytes.count), etag: "\"v1-etag\"", modified: nil)
        ))
        let desc = RemoteCacheDescriptor(identity: playbackIdentity, upstream: .init(url: originURL),
                                         contentType: "video/x-matroska", fileExtension: "mkv")
        let routeURL = try #require(await writerCache.localURL(for: desc))
        let (fetched, _) = try await URLSession(configuration: .ephemeral).data(from: routeURL)
        #expect(fetched.count == bytes.count)
        await writerCache.release(routeURL)
        #expect(origin.requests > 0)

        // Open a fresh RemoteMediaCache over the same folder with a transport that FAILS and counts any upstream open.
        let openCounter = OpenCounter()
        let failingTransport = RemoteCacheHTTPTransport { _ in
            openCounter.increment()
            throw URLError(.notConnectedToInternet)
        }
        let readOnlyCache = RemoteMediaCache(root: cacheRoot, capacity: 1 << 23, blockSize: 16 * 1024,
                                             minimumFreeSpace: 1024,
                                             freeSpace: { _ in 1 << 30 }, clock: { 0 },
                                             transport: failingTransport)
        let frameCache = DriveFrameCache(directory: root.appendingPathComponent("drive-frames", isDirectory: true))
        let service = LiveDrivePictureService(
            lookup: nil, frameCache: frameCache, remoteCache: readOnlyCache,
            meteredMonitor: StaticDriveMeteredPathMonitor(),
            remoteReader: { _, _, _ in
                Issue.record("Remote drive reader must not run when cached bytes already cover the file")
                return RemotePosterSampleResult(outcome: .none(reason: "should not run", candidates: []),
                                                failure: .unavailable, bytesRead: 0)
            }
        )
        // Neither an unknown validator nor a different same-size version may expose the old frame.
        let sameStamp = Date(timeIntervalSince1970: 1_700_000_000)
        #expect(await readOnlyCache.cachedDriveIdentity(driveID: driveID, stable: stableURL, size: Int64(bytes.count), modified: nil) == nil)
        #expect(await readOnlyCache.cachedDriveIdentity(driveID: driveID, stable: stableURL, size: Int64(bytes.count), modified: sameStamp, etag: "\"v2-etag\"") == nil)
        // Even with frameReading OFF, a verified match produces a picture with 0 upstream requests.
        service.apply(DrivePicturePolicy(persistHistory: true, onlineMatching: false,
                                         frameReading: [driveID: false], networkMediaOpen: false))

        var source = MediaSource(url: stableURL, kind: .url)
        source.driveID = driveID
        let id = DriveFileIdentity(source: .remote(driveID: driveID),
                                   libraryPath: DriveFileIdentity.libraryPath(for: source),
                                   size: Int64(bytes.count),
                                   modified: Date(timeIntervalSince1970: 1_700_000_000), etag: "\"v1-etag\"")
        let req = DrivePictureRequest(identity: id, source: source, order: 0)
        let states = await collectStates(service.pictureStates(for: req))
        #expect(states.last?.extractedPicture?.kind == .cachedBytesFrame)
        #expect(openCounter.opens == 0)

        // An uncached file makes ZERO upstream fetches too and falls cleanly to .frameReadingOff.
        let missURL = URL(string: "https://drive.example/dav/Movies/missing.mkv")!
        var missSource = MediaSource(url: missURL, kind: .url)
        missSource.driveID = driveID
        let missID = DriveFileIdentity(source: .remote(driveID: driveID),
                                       libraryPath: DriveFileIdentity.libraryPath(for: missSource),
                                       size: 9_999_999, modified: nil)
        let missStates = await collectStates(service.pictureStates(for: DrivePictureRequest(identity: missID, source: missSource)))
        #expect(missStates.last == .generated(.frameReadingOff))
        #expect(openCounter.opens == 0)

        // core:N-2 / pct:N2: a modified-keyed entry is NOT reused when the file's `modified` date changed
        // even if the size is identical; neither date nor ETag lookups cross validators.
        let modURL = URL(string: "https://drive.example/dav/Movies/replaced.mkv")!
        let modT1 = Date(timeIntervalSince1970: 1_700_000_100)
        let modT2 = Date(timeIntervalSince1970: 1_700_000_999)
        let modIdentity = try #require(RemoteCacheRouting.driveIdentity(
            driveID: driveID, stable: modURL,
            version: RemoteDriveVersion(size: Int64(bytes.count), etag: nil, modified: modT1)
        ))
        let modDesc = RemoteCacheDescriptor(identity: modIdentity, upstream: .init(url: originURL),
                                            contentType: "video/x-matroska", fileExtension: "mkv")
        let modRoute = try #require(await writerCache.localURL(for: modDesc))
        _ = try await URLSession(configuration: .ephemeral).data(from: modRoute)
        await writerCache.release(modRoute)

        let validatorCache = RemoteMediaCache(root: cacheRoot, capacity: 1 << 23, blockSize: 16 * 1024,
                                              minimumFreeSpace: 1024,
                                              freeSpace: { _ in 1 << 30 }, clock: { 0 },
                                              transport: failingTransport)
        let matchedSameMod = await validatorCache.cachedDriveIdentity(driveID: driveID, stable: modURL,
                                                                      size: Int64(bytes.count), modified: modT1)
        let mismatchNewMod = await validatorCache.cachedDriveIdentity(driveID: driveID, stable: modURL,
                                                                      size: Int64(bytes.count), modified: modT2)
        #expect(matchedSameMod == modIdentity)
        #expect(mismatchNewMod == nil, "Replaced same-size file with new modified timestamp must not reuse stale cached bytes")
    }

    // MARK: 4. B7 Scheduler: limits, ordering, playback gate, drop vs finish, cap 60, 30 s wait (spec 10.3)

    @Test(.timeLimit(.minutes(1)))
    func schedulerEnforcesConcurrencyLimitsAndVisibleFirstOrder() async throws {
        let root = try ArtworkTestSupport.scratchFolder("drive-picture-limits")
        defer { try? FileManager.default.removeItem(at: root) }
        let remoteGate = ControlledGate()
        let localGate = ControlledGate()
        let frameCache = DriveFrameCache(directory: root.appendingPathComponent("drive-frames", isDirectory: true))

        let service = LiveDrivePictureService(
            lookup: nil, frameCache: frameCache, meteredMonitor: StaticDriveMeteredPathMonitor(),
            remoteReader: { source, _, _ in
                let key = source.url.lastPathComponent
                let drive = source.driveID ?? "unknown"
                await remoteGate.enter(key: key, bucket: drive)
                defer { remoteGate.exit(bucket: drive) }
                return RemotePosterSampleResult(outcome: syntheticOutcome(seed: 1), failure: nil, bytesRead: 1000)
            },
            cachedBytesReader: { _, _ in nil },
            localReader: { url in
                let key = url.lastPathComponent
                await localGate.enter(key: key, bucket: "local")
                defer { localGate.exit(bucket: "local") }
                return syntheticOutcome(seed: 2)
            }
        )
        service.apply(DrivePicturePolicy(persistHistory: true, onlineMatching: false))

        // Pause remote reads while queuing 3 items on drive-a, 2 on drive-b, and 2 on drive-c with out-of-order priorities.
        service.apply(DrivePicturePolicy(persistHistory: true, onlineMatching: false, networkMediaOpen: true))
        let remoteReqs = [
            remoteRequest(driveID: "drive-a", name: "a-order30.mkv", order: 30),
            remoteRequest(driveID: "drive-a", name: "a-order05.mkv", order: 5),
            remoteRequest(driveID: "drive-a", name: "a-order01.mkv", order: 1),
            remoteRequest(driveID: "drive-b", name: "b-order02.mkv", order: 2),
            remoteRequest(driveID: "drive-b", name: "b-order04.mkv", order: 4),
            remoteRequest(driveID: "drive-c", name: "c-order10.mkv", order: 10),
            remoteRequest(driveID: "drive-c", name: "c-order03.mkv", order: 3),
        ]
        var remoteTasks: [Task<[DrivePictureState], Never>] = []
        for req in remoteReqs {
            let stream = service.pictureStates(for: req)
            remoteTasks.append(Task { await collectStates(stream) })
        }
        // Wait until all 7 have finished preStage and are sitting in frameQueued (driveReadsTotal == 7).
        for await status in service.statusUpdates() {
            if status.driveReadsTotal == 7 { break }
        }
        #expect(remoteGate.started.isEmpty)

        // Release playback gate -> at most 1 per remote drive and 3 overall must start (orders 1, 2, 3 -> 1 per drive).
        service.apply(DrivePicturePolicy(persistHistory: true, onlineMatching: false, networkMediaOpen: false))
        await remoteGate.waitUntilStarted(count: 3)
        #expect(remoteGate.peakTotal == 3)
        #expect(remoteGate.peakByBucket["drive-a", default: 0] == 1)
        #expect(remoteGate.peakByBucket["drive-b", default: 0] == 1)
        #expect(remoteGate.peakByBucket["drive-c", default: 0] == 1)
        let firstThree = Set(remoteGate.started.prefix(3))
        #expect(firstThree == Set(["a-order01.mkv", "b-order02.mkv", "c-order03.mkv"]))

        // Release all remaining remote reads and assert limits were never exceeded.
        remoteGate.releaseAllAndAutoRelease()
        for task in remoteTasks {
            let states = await task.value
            #expect(states.last?.extractedPicture?.kind == .driveFrame)
        }
        #expect(remoteGate.peakTotal <= 3)
        #expect(remoteGate.peakByBucket["drive-a", default: 0] == 1)
        #expect(remoteGate.peakByBucket["drive-b", default: 0] == 1)
        #expect(remoteGate.peakByBucket["drive-c", default: 0] == 1)
        #expect(service.status.driveReadsFinished == 7)
        #expect(service.status.bytesRead == 7_000)

        // Local shares allow at most 2 concurrent reads.
        var localTasks: [Task<[DrivePictureState], Never>] = []
        for i in 0..<5 {
            let req = localRequest(url: root.appendingPathComponent("local-\(i).mkv"), order: i)
            let stream = service.pictureStates(for: req)
            localTasks.append(Task { await collectStates(stream) })
        }
        await localGate.waitUntilStarted(count: 2)
        #expect(localGate.peakTotal == 2)
        localGate.releaseAllAndAutoRelease()
        for task in localTasks {
            #expect((await task.value).last?.extractedPicture?.kind == .shareFrame)
        }
        #expect(localGate.peakTotal <= 2)
    }

    @Test(.timeLimit(.minutes(1)))
    func playbackGatePausesDriveReadsWhileOnlineStillsStillLoad() async throws {
        let root = try ArtworkTestSupport.scratchFolder("drive-picture-playback-gate")
        defer { try? FileManager.default.removeItem(at: root) }
        let frameCache = DriveFrameCache(directory: root.appendingPathComponent("drive-frames", isDirectory: true))
        let gate = ControlledGate()
        let fakeLookup = FakeDriveOnlineLookup()
        let query = try #require(DriveLookupQuery(parsed: MediaTitleParser.parse(name: "Deep Sea (2024)", isFolder: true), kind: .series))
        let stillRef = DriveArtworkRef(provider: "tmdb", id: "still:/ep2.jpg")
        fakeLookup.setOutcome(.matched(DriveLookupMatch(
            titleKey: "deep sea", provider: "tmdb", providerID: "10", title: "Deep Sea", year: 2024,
            hasEpisodeStills: true)), for: query)
        fakeLookup.setEpisodes([DriveEpisodeStill(episode: 2, title: "Drift", still: stillRef)],
                               providerID: "10", season: 1)

        let service = LiveDrivePictureService(
            lookup: fakeLookup, frameCache: frameCache, meteredMonitor: StaticDriveMeteredPathMonitor(),
            remoteReader: { source, _, _ in
                await gate.enter(key: source.url.lastPathComponent, bucket: "drive-a")
                defer { gate.exit(bucket: "drive-a") }
                return RemotePosterSampleResult(outcome: syntheticOutcome(seed: 3), failure: nil, bytesRead: 512)
            },
            cachedBytesReader: { _, _ in nil }
        )
        service.apply(DrivePicturePolicy(persistHistory: true, onlineMatching: true, networkMediaOpen: true))
        #expect(service.status.pausedForNetworkPlayback)

        let onlineReq = remoteRequest(name: "online-ep2.mkv", order: 1, title: query, season: 1, episode: 2)
        let driveReq = remoteRequest(name: "needs-drive.mkv", order: 0)

        let driveStream = service.pictureStates(for: driveReq)
        let driveTask = Task { await collectStates(driveStream) }
        // Online still completes immediately even while networkMediaOpen == true!
        let onlineStates = await collectStates(service.pictureStates(for: onlineReq))
        #expect(onlineStates.last?.extractedPicture?.kind == .onlineStill)

        // Wait until driveReq reaches frameQueued; ZERO drive reads may start while networkMediaOpen == true.
        for await status in service.statusUpdates() {
            if status.driveReadsTotal == 1 { break }
        }
        #expect(gate.started.isEmpty)

        // Closing network playback lets the queued drive read start and finish.
        gate.releaseAllAndAutoRelease()
        service.apply(DrivePicturePolicy(persistHistory: true, onlineMatching: true, networkMediaOpen: false))
        #expect(!service.status.pausedForNetworkPlayback)
        let driveStates = await driveTask.value
        #expect(driveStates.last?.extractedPicture?.kind == .driveFrame)
        #expect(gate.started == ["needs-drive.mkv"])
    }

    @Test(.timeLimit(.minutes(1)))
    func dropBeforeStartNeverReadsWhileStartedReadFinishesAndCaches() async throws {
        let root = try ArtworkTestSupport.scratchFolder("drive-picture-drop-finish")
        defer { try? FileManager.default.removeItem(at: root) }
        let frameCache = DriveFrameCache(directory: root.appendingPathComponent("drive-frames", isDirectory: true))
        let gate = ControlledGate()

        let service = LiveDrivePictureService(
            lookup: nil, frameCache: frameCache, meteredMonitor: StaticDriveMeteredPathMonitor(),
            remoteReader: { source, _, _ in
                let key = source.url.lastPathComponent
                let drive = source.driveID ?? "unknown"
                await gate.enter(key: key, bucket: drive)
                defer { gate.exit(bucket: drive) }
                return RemotePosterSampleResult(outcome: syntheticOutcome(seed: 4), failure: nil, bytesRead: 2048)
            },
            cachedBytesReader: { _, _ in nil }
        )
        service.apply(DrivePicturePolicy(persistHistory: true, onlineMatching: false))

        let reqA = remoteRequest(driveID: "drive-a", name: "started-a.mkv", order: 1)
        let reqB = remoteRequest(driveID: "drive-b", name: "started-b.mkv", order: 2)
        let reqC = remoteRequest(driveID: "drive-a", name: "queued-c.mkv", order: 3)

        let taskA = Task { for await _ in service.pictureStates(for: reqA) {} }
        let taskB = Task { await collectStates(service.pictureStates(for: reqB)) }
        await gate.waitUntilStarted(count: 2)

        // Enqueue C while drive-a's single active slot is occupied by A, wait until C is in frameQueued, then cancel C's consumer.
        let taskC = Task { for await _ in service.pictureStates(for: reqC) {} }
        for await status in service.statusUpdates() {
            if status.driveReadsTotal == 3 { break }
        }
        taskC.cancel()
        await taskC.value
        // Wait until C is removed from the queue (driveReadsTotal drops back to 2).
        for await status in service.statusUpdates() {
            if status.driveReadsTotal == 2 { break }
        }

        // Cancel A AFTER it already started reading -> A must still finish and cache its frame!
        taskA.cancel()
        await taskA.value

        gate.releaseAllAndAutoRelease()
        _ = await taskB.value
        for await status in service.statusUpdates() {
            if status.driveReadsFinished == 2 { break }
        }

        #expect(!gate.started.contains("queued-c.mkv"), "Dropped queued request must never start reading")
        #expect(gate.started.contains("started-a.mkv"))
        #expect(service.cachedState(for: reqA.identity)?.extractedPicture?.kind == .driveFrame)
        #expect(frameCache.loadFrame(for: reqA.identity, persistHistory: true)?.kind == .driveFrame)
    }

    @Test func queueNeverExceeds60EntriesUnder2400Requests() async throws {
        let root = try ArtworkTestSupport.scratchFolder("drive-picture-cap60")
        defer { try? FileManager.default.removeItem(at: root) }
        let frameCache = DriveFrameCache(directory: root.appendingPathComponent("drive-frames", isDirectory: true))
        let service = LiveDrivePictureService(
            lookup: nil, frameCache: frameCache, meteredMonitor: StaticDriveMeteredPathMonitor(),
            remoteReader: { _, _, _ in RemotePosterSampleResult(outcome: syntheticOutcome(seed: 1), failure: nil, bytesRead: 64) },
            cachedBytesReader: { _, _ in nil }
        )
        // Pause remote reads so every admitted item stays queued at frameQueued.
        service.apply(DrivePicturePolicy(persistHistory: true, onlineMatching: false, networkMediaOpen: true))

        var streams: [AsyncStream<DrivePictureState>] = []
        streams.reserveCapacity(2_400)
        for i in 0..<2_400 {
            let req = remoteRequest(name: "clip-\(i).mkv", order: i)
            streams.append(service.pictureStates(for: req))
        }
        #expect(service.maxObservedQueueCountForTesting <= 60)
        #expect(service.queuedCountForTesting <= 60)

        // End session so the <= 60 still-queued streams terminate cleanly, then drain all 2,400 streams.
        service.endSession()
        var waitedCount = 0
        for stream in streams {
            let states = await collectStates(stream)
            if states.contains(.generated(.waitedTooLong)) { waitedCount += 1 }
        }
        #expect(service.maxObservedQueueCountForTesting <= 60)
        #expect(waitedCount >= 2_300)
    }

    @Test(.timeLimit(.minutes(1)))
    func queueWaitTimeoutYieldsWaitedTooLongAndRequeuesAtTheBack() async throws {
        let root = try ArtworkTestSupport.scratchFolder("drive-picture-wait")
        defer { try? FileManager.default.removeItem(at: root) }
        let frameCache = DriveFrameCache(directory: root.appendingPathComponent("drive-frames", isDirectory: true))
        let gate = ControlledGate()
        let sleeper = ControlledSleeper()

        let service = LiveDrivePictureService(
            lookup: nil, frameCache: frameCache, meteredMonitor: StaticDriveMeteredPathMonitor(),
            remoteReader: { source, _, _ in
                let key = source.url.lastPathComponent
                await gate.enter(key: key, bucket: "drive-a")
                defer { gate.exit(bucket: "drive-a") }
                return RemotePosterSampleResult(outcome: syntheticOutcome(seed: 8), failure: nil, bytesRead: 256)
            },
            cachedBytesReader: { _, _ in nil },
            sleep: { try await sleeper.sleep($0) },
            queueWaitLimit: .seconds(30)
        )
        service.apply(DrivePicturePolicy(persistHistory: true, onlineMatching: false))

        // Fill drive-a's single active slot.
        let slot1 = remoteRequest(name: "slot-1.mkv", order: 1)
        let t1 = Task { await collectStates(service.pictureStates(for: slot1)) }
        await gate.waitUntilStarted(count: 1)

        // Enqueue Q (order 3) which must wait; fire the 30 s timers deterministically.
        // whole:F2 / scheduler:F2 / live:F3: both running slot-1 and queued Q obey the 30 s provisional rule;
        // Q receives provisional `.generated(.waitedTooLong)` while staying subscribed and keeping foreground
        // priority; it moves to the back only when its tile scrolls away.
        let reqQ = remoteRequest(name: "requeued-q.mkv", order: 3)
        let qWaitReceived = DispatchSemaphore(value: 0)
        let qObserved = OSAllocatedUnfairLock(initialState: [DrivePictureState]())
        let taskQ = Task {
            for await next in service.pictureStates(for: reqQ) {
                qObserved.withLock { $0.append(next) }
                if next == .generated(.waitedTooLong) { qWaitReceived.signal() }
            }
        }
        for await status in service.statusUpdates() {
            if status.driveReadsTotal == 2 { break }
        }
        await sleeper.waitForActiveWaiters(2, matching: .seconds(30))
        sleeper.fireAll(matching: .seconds(30))

        let gotProvisional = await Task.detached(priority: .userInitiated) {
            qWaitReceived.wait(timeout: .now() + .seconds(10)) == .success
        }.value
        #expect(gotProvisional)
        #expect(qObserved.withLock { $0 } == [.loading, .generated(.waitedTooLong)])
        #expect(service.status.driveReadsTotal == 2, "still-subscribed tile keeps its foreground batch count")

        // Now Q scrolls away before its read starts -> moves to background behind visible items!
        taskQ.cancel()
        await taskQ.value
        for await status in service.statusUpdates() {
            if status.driveReadsTotal == 1 { break }
        }

        // Enqueue a newer visible item V with a LARGER numeric order (999) than Q's 3.
        // Because Q scrolled away after waitedTooLong and moved to the back, V must start strictly BEFORE Q!
        let reqV = remoteRequest(name: "visible-v.mkv", order: 999)
        let taskV = Task { await collectStates(service.pictureStates(for: reqV)) }
        for await status in service.statusUpdates() {
            if status.driveReadsTotal == 2 { break }
        }

        // Release slot-1 -> V must take the freed slot before background-requeued Q!
        gate.release(key: "slot-1.mkv")
        await gate.waitUntilStarted(key: "visible-v.mkv")
        #expect(!gate.started.contains("requeued-q.mkv"), "Visible item must run ahead of background-requeued item")

        // Now release everything -> Q runs in background and populates memory + disk cache without notifying Q!
        gate.releaseAllAndAutoRelease()
        let t1States = await t1.value
        #expect(t1States.count == 3 && t1States[0] == .loading && t1States[1] == .generated(.waitedTooLong)
                && t1States[2].extractedPicture?.kind == .driveFrame)
        #expect((await taskV.value).last?.extractedPicture?.kind == .driveFrame)
        for await status in service.statusUpdates() {
            if status.driveReadsFinished == 3 { break }
        }
        #expect(gate.started.last == "requeued-q.mkv")
        #expect(qObserved.withLock { $0 } == [.loading, .generated(.waitedTooLong)],
                "scrolled-away tile receives nothing after leaving")
        #expect(service.cachedState(for: reqQ.identity)?.extractedPicture?.kind == .driveFrame)
        #expect(frameCache.loadFrame(for: reqQ.identity, persistHistory: true)?.kind == .driveFrame)
    }

    // MARK: 5. Fix round 1 regression tests (B-2/B1, S-1, S-5/S1, S-6, S-8/N-4, N-3, N3)

    @Test(.timeLimit(.minutes(1)))
    func memoryPictureCacheCapsBytesWithLRUAndEndSessionDropsPicturesRegardlessOfHistory() async throws {
        // core:B-2 / pct:B1 & core:S-2: bounded LRU for `.picture` states + `endSession()` drops picture
        // bytes even with `persistHistory == true` and flushes the `drive-frames` index to disk.
        let root = try ArtworkTestSupport.scratchFolder("drive-picture-memory-lru")
        defer { try? FileManager.default.removeItem(at: root) }
        let frameCache = DriveFrameCache(directory: root.appendingPathComponent("drive-frames", isDirectory: true),
                                         flushDelay: .seconds(60))
        // Measure one encoded synthetic frame to set a tight 2.5-picture cap deterministically.
        let sampleEncoded = try #require(DriveFrameEncoder.encodeJPEG(syntheticRGBFrame(seed: 1)))
        let oneSize = sampleEncoded.data.count
        let cap = oneSize * 2 + oneSize / 2

        let service = LiveDrivePictureService(
            lookup: nil, frameCache: frameCache, meteredMonitor: StaticDriveMeteredPathMonitor(),
            remoteReader: { source, _, _ in
                let seed = UInt8((source.url.lastPathComponent.utf8.reduce(0, &+)) & 0x7F)
                return RemotePosterSampleResult(outcome: syntheticOutcome(seed: seed), failure: nil, bytesRead: 256)
            },
            cachedBytesReader: { _, _ in nil },
            memoryPictureByteLimit: cap
        )
        service.apply(DrivePicturePolicy(persistHistory: true, onlineMatching: false))

        let reqs = (0..<5).map { remoteRequest(name: "lru-\($0).mkv", order: $0) }
        for req in reqs.prefix(2) {
            let states = await collectStates(service.pictureStates(for: req))
            #expect(states.last?.extractedPicture?.kind == .driveFrame)
            #expect(service.memoryPictureBytesForTesting <= cap)
        }
        // Touch reqs[0] so reqs[1] becomes the least-recently-used item before inserting reqs[2].
        #expect(service.cachedState(for: reqs[0].identity)?.extractedPicture != nil)
        _ = await collectStates(service.pictureStates(for: reqs[2]))
        #expect(service.memoryPictureBytesForTesting <= cap)
        #expect(service.cachedState(for: reqs[0].identity) != nil, "Recently touched picture should stay in LRU")
        #expect(service.cachedState(for: reqs[1].identity) == nil, "Least recently used picture should be evicted")

        for req in reqs.dropFirst(3) {
            _ = await collectStates(service.pictureStates(for: req))
            #expect(service.memoryPictureBytesForTesting <= cap)
        }
        #expect(service.memoryPictureBytesForTesting > 0 && service.memoryPictureBytesForTesting <= cap)

        // With persistHistory == true, endSession() STILL drops all in-memory picture bytes and flushes disk index.
        service.endSession()
        await service.drainBackgroundDiskWorkForTesting()
        #expect(service.memoryPictureBytesForTesting == 0)
        for req in reqs {
            #expect(service.cachedState(for: req.identity) == nil)
            #expect(frameCache.loadFrame(for: req.identity, persistHistory: true) != nil)
        }
        #expect(FileManager.default.fileExists(atPath: frameCache.indexURL.path))
    }

    @Test(.timeLimit(.minutes(1)))
    func hostSchedulerPlayerRegistrationPausesServiceRemoteReadsWithoutPolicyFlag() async throws {
        // core:S-1 (service side): `RemoteCacheHostScheduler` player registration updates
        // `status.pausedForNetworkPlayback` and pauses remote reads even while `policy.networkMediaOpen == false`.
        let root = try ArtworkTestSupport.scratchFolder("drive-picture-scheduler-gate")
        defer { try? FileManager.default.removeItem(at: root) }
        let frameCache = DriveFrameCache(directory: root.appendingPathComponent("drive-frames", isDirectory: true))
        let scheduler = RemoteCacheHostScheduler()
        let gate = ControlledGate()

        let service = LiveDrivePictureService(
            lookup: nil, frameCache: frameCache, hostScheduler: scheduler,
            meteredMonitor: StaticDriveMeteredPathMonitor(),
            remoteReader: { source, _, _ in
                await gate.enter(key: source.url.lastPathComponent, bucket: "drive-a")
                defer { gate.exit(bucket: "drive-a") }
                return RemotePosterSampleResult(outcome: syntheticOutcome(seed: 2), failure: nil, bytesRead: 128)
            },
            cachedBytesReader: { _, _ in nil }
        )
        service.apply(DrivePicturePolicy(persistHistory: true, onlineMatching: false, networkMediaOpen: false))
        #expect(!service.status.pausedForNetworkPlayback)

        let playerID = UUID()
        let origin = try #require(RemoteCacheHostScheduler.originKey(for: URL(string: "https://drive.example/a.mkv")!))
        scheduler.register(playerID, host: origin)
        #expect(service.status.pausedForNetworkPlayback)

        let req = remoteRequest(name: "paused-by-scheduler.mkv")
        let task = Task { await collectStates(service.pictureStates(for: req)) }
        for await status in service.statusUpdates() {
            if status.driveReadsTotal == 1 { break }
        }
        #expect(gate.started.isEmpty)

        gate.releaseAllAndAutoRelease()
        scheduler.unregister(playerID)
        #expect(!service.status.pausedForNetworkPlayback)
        let states = await task.value
        #expect(states.last?.extractedPicture?.kind == .driveFrame)
        #expect(gate.started == ["paused-by-scheduler.mkv"])
    }

    @Test(.timeLimit(.minutes(1)))
    func endSessionDuringPreStagePreventsMemoryRetentionAndDriveReads() async throws {
        // core:S-5 / pct:S1: comparing against live `state.sessionEpoch` ensures pre-stage work
        // in flight across `endSession()` neither caches pictures with history off nor proceeds to drive reads.
        let root = try ArtworkTestSupport.scratchFolder("drive-picture-prestage-epoch")
        defer { try? FileManager.default.removeItem(at: root) }
        let frameCache = DriveFrameCache(directory: root.appendingPathComponent("drive-frames", isDirectory: true))
        let preStageGate = ControlledGate()
        let remoteReads = OSAllocatedUnfairLock(initialState: 0)

        let service = LiveDrivePictureService(
            lookup: nil, frameCache: frameCache, meteredMonitor: StaticDriveMeteredPathMonitor(),
            remoteReader: { _, _, _ in
                remoteReads.withLock { $0 += 1 }
                return RemotePosterSampleResult(outcome: syntheticOutcome(seed: 3), failure: nil, bytesRead: 100)
            },
            cachedBytesReader: { _, source in
                let name = source.url.lastPathComponent
                await preStageGate.enter(key: name, bucket: "cb")
                defer { preStageGate.exit(bucket: "cb") }
                return name == "hit.mkv" ? syntheticOutcome(seed: 4) : nil
            }
        )
        service.apply(DrivePicturePolicy(persistHistory: false, onlineMatching: false))

        let hitReq = remoteRequest(name: "hit.mkv", order: 0)
        let missReq = remoteRequest(name: "miss.mkv", order: 1)
        let tHit = Task { await collectStates(service.pictureStates(for: hitReq)) }
        let tMiss = Task { await collectStates(service.pictureStates(for: missReq)) }
        await preStageGate.waitUntilStarted(count: 2)

        // Close the browser session while both are mid-flight.
        service.endSession()
        preStageGate.releaseAllAndAutoRelease()
        _ = await tHit.value
        _ = await tMiss.value
        await service.drainBackgroundDiskWorkForTesting()

        #expect(service.cachedState(for: hitReq.identity) == nil)
        #expect(service.cachedState(for: missReq.identity) == nil)
        #expect(service.memoryPictureBytesForTesting == 0)
        #expect(remoteReads.withLock { $0 } == 0, "Stale session entry must never start a drive frame read after endSession")
    }

    @Test(.timeLimit(.minutes(1)))
    func localShareReadTimesOutAtLocalDeadlineAndFreesPermitForNextShare() async throws {
        // core:S-6 + R2-B2: a single hung SMB share times out at `localDeadline` (using 1 of the 2
        // abandoned-reader budget slots), delivering `.generated(.failed(.timedOut))` while a healthy
        // share still succeeds on the remaining slot.
        let root = try ArtworkTestSupport.scratchFolder("drive-picture-local-deadline")
        defer { try? FileManager.default.removeItem(at: root) }
        let frameCache = DriveFrameCache(directory: root.appendingPathComponent("drive-frames", isDirectory: true))
        let sleeper = ControlledSleeper()
        let hungSem = DispatchSemaphore(value: 0)
        let startedSem = DispatchSemaphore(value: 0)
        defer { hungSem.signal() }

        let service = LiveDrivePictureService(
            lookup: nil, frameCache: frameCache, meteredMonitor: StaticDriveMeteredPathMonitor(),
            remoteReader: { _, _, _ in RemotePosterSampleResult(outcome: .none(reason: "unused", candidates: []), failure: .unavailable, bytesRead: 0) },
            cachedBytesReader: { _, _ in nil },
            blockingLocalReader: { url in
                if url.lastPathComponent.hasPrefix("hung-") {
                    startedSem.signal()
                    hungSem.wait()
                    return .none(reason: "test cleanup", candidates: [])
                }
                return syntheticOutcome(seed: 5)
            },
            sleep: { try await sleeper.sleep($0) },
            localDeadline: .seconds(15),
            queueWaitLimit: .seconds(30)
        )
        service.apply(DrivePicturePolicy(persistHistory: true, onlineMatching: false))

        let hung1 = localRequest(url: root.appendingPathComponent("hung-1.mkv"), order: 0)
        let good = localRequest(url: root.appendingPathComponent("good-2.mkv"), order: 1)

        let t1 = Task { await collectStates(service.pictureStates(for: hung1)) }
        await sleeper.waitForActiveWaiters(1, matching: .seconds(15))
        #expect(startedSem.wait(timeout: .now() + .seconds(5)) == .success)
        sleeper.fireAll(matching: .seconds(15))
        #expect((await t1.value).last == .generated(.failed(.timedOut)))
        #expect(service.abandonedLocalCountForTesting == 1)

        // Budget still has 1 slot left -> healthy local share succeeds immediately.
        let t2 = Task { await collectStates(service.pictureStates(for: good)) }
        #expect((await t2.value).last?.extractedPicture?.kind == .shareFrame)
    }

    @Test(.timeLimit(.minutes(1)))
    func hungLocalShareReadersRunOffCooperativePoolAndAreCappedAtAbandonedBudget() async throws {
        // R2-B2: readers that genuinely block an OS thread via `DispatchSemaphore` run off the Swift
        // cooperative pool, are bounded by `maxAbandonedLocal` (2), and while the budget is full
        // every additional local request fails immediately with `.timedOut` without starting a reader.
        let root = try ArtworkTestSupport.scratchFolder("drive-picture-local-abandoned-cap")
        defer { try? FileManager.default.removeItem(at: root) }
        let frameCache = DriveFrameCache(directory: root.appendingPathComponent("drive-frames", isDirectory: true))
        let sleeper = ControlledSleeper()
        let blockSem = DispatchSemaphore(value: 0)
        let startedCount = OSAllocatedUnfairLock(initialState: 0)
        let bothStarted = DispatchSemaphore(value: 0)
        let releasedCount = OSAllocatedUnfairLock(initialState: 0)
        let allReleased = DispatchSemaphore(value: 0)
        defer {
            for _ in 0..<10 { blockSem.signal() }
        }

        let service = LiveDrivePictureService(
            lookup: nil, frameCache: frameCache, meteredMonitor: StaticDriveMeteredPathMonitor(),
            remoteReader: { _, _, _ in RemotePosterSampleResult(outcome: .none(reason: "unused", candidates: []), failure: .unavailable, bytesRead: 0) },
            cachedBytesReader: { _, _ in nil },
            blockingLocalReader: { url in
                if url.lastPathComponent.hasPrefix("stale-") {
                    let count = startedCount.withLock { c -> Int in c += 1; return c }
                    if count == 2 { bothStarted.signal() }
                    blockSem.wait()
                    let done = releasedCount.withLock { c -> Int in c += 1; return c }
                    if done == 2 { allReleased.signal() }
                    return .none(reason: "stale cleanup", candidates: [])
                }
                return syntheticOutcome(seed: 9)
            },
            sleep: { try await sleeper.sleep($0) },
            localDeadline: .seconds(15),
            queueWaitLimit: .seconds(30),
            maxLocal: 2,
            maxAbandonedLocal: 2
        )
        service.apply(DrivePicturePolicy(persistHistory: true, onlineMatching: false))

        // Submit 10 stale share requests.
        var tasks: [Task<[DrivePictureState], Never>] = []
        for i in 0..<10 {
            let req = localRequest(url: root.appendingPathComponent("stale-\(i).mkv"), order: i)
            tasks.append(Task { await collectStates(service.pictureStates(for: req)) })
        }

        // Only 2 readers start and both block their dedicated off-pool threads on `blockSem`.
        await sleeper.waitForActiveWaiters(2, matching: .seconds(15))
        #expect(bothStarted.wait(timeout: .now() + .seconds(5)) == .success)
        #expect(startedCount.withLock { $0 } == 2)

        // Fire both 15 s local deadlines -> abandoned budget hits 2/2, all 10 requests receive `.timedOut`,
        // and NO 3rd reader is ever started!
        sleeper.fireAll(matching: .seconds(15))
        for task in tasks {
            #expect((await task.value).last == .generated(.failed(.timedOut)))
        }
        #expect(startedCount.withLock { $0 } == 2, "At most maxAbandonedLocal (2) hung readers may ever be started")
        #expect(service.abandonedLocalCountForTesting == 2)

        // An 11th request arriving while the budget is full also returns `.timedOut` immediately with 0 starts.
        let extra = localRequest(url: root.appendingPathComponent("stale-10.mkv"), order: 10)
        #expect((await collectStates(service.pictureStates(for: extra))).last == .generated(.failed(.timedOut)))
        #expect(startedCount.withLock { $0 } == 2)

        // Unblock the 2 hung threads -> budget reclaims deterministically and a healthy share succeeds.
        blockSem.signal()
        blockSem.signal()
        #expect(allReleased.wait(timeout: .now() + .seconds(5)) == .success)
        await service.waitForAbandonedLocalDrainForTesting()
        #expect(service.abandonedLocalCountForTesting == 0)
        let recovered = localRequest(url: root.appendingPathComponent("healthy-after-recovery.mkv"), order: 11)
        #expect((await collectStates(service.pictureStates(for: recovered))).last?.extractedPicture?.kind == .shareFrame)
    }

    @Test(.timeLimit(.minutes(1)))
    func productionChoosePathBlocksOffCooperativePoolInStatStepAndRespectsAbandonedBudget() async throws {
        // core:N-1: exercises the production async `localReader` path (`PosterFrameSampler.choose`
        // running its `stat` step on `PosterFrameSampler`'s bounded local stat pool, NOT `blockingLocalReader`),
        // proving blocked stats run off the Swift cooperative pool and are bounded by `maxAbandonedLocal`.
        let root = try ArtworkTestSupport.scratchFolder("drive-picture-local-stat-prod-path")
        defer { try? FileManager.default.removeItem(at: root) }
        let frameCache = DriveFrameCache(directory: root.appendingPathComponent("drive-frames", isDirectory: true))
        let testPool = PosterFrameSampler.makeIsolatedStatPoolForTesting(name: "prod-path-browser")
        let sleeper = ControlledSleeper()
        let statBlockSem = DispatchSemaphore(value: 0)
        let statCalls = OSAllocatedUnfairLock(initialState: 0)
        let bothInStat = DispatchSemaphore(value: 0)
        let releasedStatCalls = OSAllocatedUnfairLock(initialState: 0)
        let bothReleased = DispatchSemaphore(value: 0)
        defer {
            for _ in 0..<8 { statBlockSem.signal() }
        }

        let service = LiveDrivePictureService(
            lookup: nil, frameCache: frameCache, meteredMonitor: StaticDriveMeteredPathMonitor(),
            remoteReader: { _, _, _ in RemotePosterSampleResult(outcome: .none(reason: "unused", candidates: []), failure: .unavailable, bytesRead: 0) },
            cachedBytesReader: { _, _ in nil },
            localReader: { url in
                await PosterFrameSampler.choose(from: url, tools: .locate(), pool: testPool, statTimeout: nil, stat: { target in
                    if target.lastPathComponent.hasPrefix("stale-stat-") {
                        let count = statCalls.withLock { c -> Int in c += 1; return c }
                        if count == 2 { bothInStat.signal() }
                        statBlockSem.wait()
                        let done = releasedStatCalls.withLock { c -> Int in c += 1; return c }
                        if done == 2 { bothReleased.signal() }
                        return false
                    }
                    return false
                })
            },
            sleep: { try await sleeper.sleep($0) },
            localDeadline: .seconds(15),
            queueWaitLimit: .seconds(30),
            maxLocal: 2,
            maxAbandonedLocal: 2
        )
        service.apply(DrivePicturePolicy(persistHistory: true, onlineMatching: false))

        var tasks: [Task<[DrivePictureState], Never>] = []
        for i in 0..<6 {
            let req = localRequest(url: root.appendingPathComponent("stale-stat-\(i).mkv"), order: i)
            tasks.append(Task { await collectStates(service.pictureStates(for: req)) })
        }

        await sleeper.waitForActiveWaiters(2, matching: .seconds(15))
        #expect(bothInStat.wait(timeout: .now() + .seconds(5)) == .success)
        #expect(statCalls.withLock { $0 } == 2)

        // Fire both 15 s deadlines: all 6 requests fail with `.timedOut` and NO 3rd stat starts.
        sleeper.fireAll(matching: .seconds(15))
        for task in tasks {
            #expect((await task.value).last == .generated(.failed(.timedOut)))
        }
        #expect(statCalls.withLock { $0 } == 2)
        #expect(service.abandonedLocalCountForTesting == 2)

        // Cooperative pool stays responsive while both local stat pool threads are blocked.
        let poolPing = await Task.detached(priority: .utility) { 42 }.value
        #expect(poolPing == 42)

        // Unblock both stat calls -> abandoned budget drains back to 0.
        statBlockSem.signal()
        statBlockSem.signal()
        #expect(bothReleased.wait(timeout: .now() + .seconds(5)) == .success)
        await service.waitForAbandonedLocalDrainForTesting()
        #expect(service.abandonedLocalCountForTesting == 0)
    }

    @Test(.timeLimit(.minutes(1)))
    func startedRemoteReadFinishingAfterEndSessionDoesNotRetainPictureInMemory() async throws {
        // N-tests (pct:N8): exercises the live `entry.sessionEpoch == state.sessionEpoch` comparison on
        // a `.frameRunning` entry (which `endSession` leaves in `state.entries` to finish).
        // With history off: neither disk nor memory retains the picture; with history on: disk keeps it
        // while memory stays empty; in both cases session status counters stay 0.
        let root = try ArtworkTestSupport.scratchFolder("drive-picture-started-after-end")
        defer { try? FileManager.default.removeItem(at: root) }

        // (a) History OFF
        let noHistCache = DriveFrameCache(directory: root.appendingPathComponent("no-hist", isDirectory: true))
        let gateOff = ControlledGate()
        let serviceOff = LiveDrivePictureService(
            lookup: nil, frameCache: noHistCache, meteredMonitor: StaticDriveMeteredPathMonitor(),
            remoteReader: { source, _, _ in
                await gateOff.enter(key: source.url.lastPathComponent, bucket: "drive-a")
                defer { gateOff.exit(bucket: "drive-a") }
                return RemotePosterSampleResult(outcome: syntheticOutcome(seed: 1), failure: nil, bytesRead: 2048)
            },
            cachedBytesReader: { _, _ in nil }
        )
        serviceOff.apply(DrivePicturePolicy(persistHistory: false, onlineMatching: false))
        let reqOff = remoteRequest(name: "in-flight-off.mkv")
        let taskOff = Task { await collectStates(serviceOff.pictureStates(for: reqOff)) }
        await gateOff.waitUntilStarted(key: "in-flight-off.mkv")
        serviceOff.endSession()
        gateOff.release(key: "in-flight-off.mkv")
        _ = await taskOff.value
        await serviceOff.drainBackgroundDiskWorkForTesting()

        #expect(serviceOff.cachedState(for: reqOff.identity) == nil)
        #expect(serviceOff.memoryPictureBytesForTesting == 0)
        #expect(serviceOff.status.driveReadsFinished == 0 && serviceOff.status.bytesRead == 0)
        #expect(!FileManager.default.fileExists(atPath: noHistCache.directory.path))

        // (b) History ON
        let histCache = DriveFrameCache(directory: root.appendingPathComponent("with-hist", isDirectory: true))
        let gateOn = ControlledGate()
        let serviceOn = LiveDrivePictureService(
            lookup: nil, frameCache: histCache, meteredMonitor: StaticDriveMeteredPathMonitor(),
            remoteReader: { source, _, _ in
                await gateOn.enter(key: source.url.lastPathComponent, bucket: "drive-a")
                defer { gateOn.exit(bucket: "drive-a") }
                return RemotePosterSampleResult(outcome: syntheticOutcome(seed: 2), failure: nil, bytesRead: 4096)
            },
            cachedBytesReader: { _, _ in nil }
        )
        serviceOn.apply(DrivePicturePolicy(persistHistory: true, onlineMatching: false))
        let reqOn = remoteRequest(name: "in-flight-on.mkv")
        let taskOn = Task { await collectStates(serviceOn.pictureStates(for: reqOn)) }
        await gateOn.waitUntilStarted(key: "in-flight-on.mkv")
        serviceOn.endSession()
        gateOn.release(key: "in-flight-on.mkv")
        _ = await taskOn.value
        await serviceOn.drainBackgroundDiskWorkForTesting()

        #expect(serviceOn.cachedState(for: reqOn.identity) == nil)
        #expect(serviceOn.memoryPictureBytesForTesting == 0)
        #expect(serviceOn.status.driveReadsFinished == 0 && serviceOn.status.bytesRead == 0)
        #expect(histCache.loadFrame(for: reqOn.identity, persistHistory: true)?.kind == .driveFrame)
    }

    enum ReopenedRemoteRead: CaseIterable, Sendable {
        case picture, noData, deferredThenPicture, retiredDeferred, disabledDeferred
    }

    @Test(.timeLimit(.minutes(1)), arguments: ReopenedRemoteRead.allCases)
    func reopenedFolderAdoptsAnInFlightFrameRead(_ result: ReopenedRemoteRead) async throws {
        let root = try ArtworkTestSupport.scratchFolder("drive-picture-reopened-read")
        defer { try? FileManager.default.removeItem(at: root) }
        let gate = ControlledGate()
        let sleeper = ControlledSleeper()
        let service = LiveDrivePictureService(
            lookup: nil, frameCache: DriveFrameCache(directory: root.appendingPathComponent("frames")),
            meteredMonitor: StaticDriveMeteredPathMonitor(),
            remoteReader: { _, _, _ in
                await gate.enter(key: "read", bucket: "drive")
                defer { gate.exit(bucket: "drive") }
                switch result {
                case .noData:
                    return RemotePosterSampleResult(outcome: .none(reason: "drive sent no data", candidates: []),
                                                    failure: .noData, bytesRead: 0)
                case .deferredThenPicture, .retiredDeferred, .disabledDeferred:
                    if gate.started.count == 1 {
                        return RemotePosterSampleResult(outcome: .none(reason: "remote sampling deferred during playback", candidates: []),
                                                        failure: .deferredForPlayback, bytesRead: 0)
                    }
                    fallthrough
                case .picture:
                    return RemotePosterSampleResult(outcome: syntheticOutcome(), failure: nil, bytesRead: 2_048)
                }
            },
            cachedBytesReader: { _, _ in nil }, sleep: { try await sleeper.sleep($0) }
        )
        service.apply(DrivePicturePolicy(persistHistory: false, onlineMatching: false))
        let url = URL(string: "https://example.org")!.appendingPathComponent("时轨之门.mkv")
        var source = MediaSource(url: url, kind: .url)
        source.driveID = "drive"
        let identity = DriveFileIdentity(source: .remote(driveID: "drive"),
                                         libraryPath: DriveFileIdentity.libraryPath(for: source), size: 5_000_000,
                                         modified: Date(timeIntervalSince1970: 1_750_000_000))
        let request = DrivePictureRequest(identity: identity, source: source)
        let oldStream = service.pictureStates(for: request)
        let oldTile = Task { await collectStates(oldStream) }
        await gate.waitUntilStarted(key: "read")
        oldTile.cancel()
        _ = await oldTile.value
        await service.drainTerminationsForTesting()
        service.endSession()

        let reopened = service.pictureStates(for: request)
        #expect(service.status.driveReadsTotal == 1 && service.status.driveReadsFinished == 0)
        if result == .retiredDeferred {
            service.resetFolderBatch()
        } else if result == .disabledDeferred {
            service.apply(DrivePicturePolicy(persistHistory: false, onlineMatching: false, frameReading: ["drive": false]))
        }
        gate.releaseAllAndAutoRelease()
        let states = await collectStates(reopened)
        #expect(states.first == .loading)
        #expect(states.last?.isFinal == true)
        let status = service.status
        #expect(!status.isReading)
        switch result {
        case .retiredDeferred, .disabledDeferred:
            #expect(states == [.loading, .generated(result == .retiredDeferred ? .notRead : .frameReadingOff)])
            #expect(status.driveReadsFinished == 0 && status.driveReadsTotal == 0)
            #expect(status.bytesRead == 0 && status.readFailures.isEmpty)
            #expect(gate.started.count == 1)
            #expect(service.memoryPictureBytesForTesting == 0)
        case .noData:
            #expect(states.last == .noData)
            #expect(status.driveReadsFinished == 1 && status.driveReadsTotal == 1)
            #expect(status.readFailures == DrivePictureFailureCounts(noData: 1))
            #expect(gate.started.count == 1)
        case .picture, .deferredThenPicture:
            #expect(states.last?.extractedPicture?.kind == .driveFrame)
            #expect(status.driveReadsFinished == 1 && status.driveReadsTotal == 1)
            #expect(status.readFailures.isEmpty)
            #expect(gate.started.count == (result == .picture ? 1 : 2))
            #expect(status.bytesRead == (result == .picture ? 0 : 2_048))
            if result == .picture {
                #expect(service.memoryPictureBytesForTesting == 0)
            }
        }
        await service.drainBackgroundDiskWorkForTesting()
    }

    @Test(.timeLimit(.minutes(1)))
    func reopenedDeferredReadReplacesOldSessionWaitTimer() async throws {
        let root = try ArtworkTestSupport.scratchFolder("drive-picture-reopened-wait-timer")
        defer { try? FileManager.default.removeItem(at: root) }
        let gate = ControlledGate()
        defer { gate.releaseAllAndAutoRelease() }
        let sleeper = ControlledSleeper()
        let scheduler = RemoteCacheHostScheduler()
        let playerID = UUID()
        let (timerCancellations, cancellationEvents) = AsyncStream.makeStream(of: Duration.self)
        defer { cancellationEvents.finish() }

        let service = LiveDrivePictureService(
            lookup: nil, frameCache: DriveFrameCache(directory: root.appendingPathComponent("frames")),
            hostScheduler: scheduler, meteredMonitor: StaticDriveMeteredPathMonitor(),
            remoteReader: { _, _, _ in
                await gate.enter(key: "read", bucket: "drive")
                defer { gate.exit(bucket: "drive") }
                if gate.started.count == 1 {
                    return RemotePosterSampleResult(outcome: .none(reason: "remote sampling deferred during playback", candidates: []),
                                                    failure: .deferredForPlayback, bytesRead: 0)
                }
                return RemotePosterSampleResult(outcome: syntheticOutcome(), failure: nil, bytesRead: 2_048)
            },
            cachedBytesReader: { _, _ in nil },
            sleep: { duration in
                do {
                    try await sleeper.sleep(duration)
                } catch {
                    cancellationEvents.yield(duration)
                    throw error
                }
            },
            queueWaitLimit: .seconds(30)
        )
        service.apply(DrivePicturePolicy(persistHistory: false, onlineMatching: false))

        let url = URL(string: "https://example.org")!.appendingPathComponent("时轨之门.mkv")
        var source = MediaSource(url: url, kind: .url)
        source.driveID = "drive"
        let identity = DriveFileIdentity(source: .remote(driveID: "drive"),
                                         libraryPath: DriveFileIdentity.libraryPath(for: source), size: 5_000_000,
                                         modified: Date(timeIntervalSince1970: 1_750_000_000))
        let request = DrivePictureRequest(identity: identity, source: source)
        let origin = try #require(RemoteCacheHostScheduler.originKey(for: url))

        let oldStream = service.pictureStates(for: request)
        let oldTile = Task { await collectStates(oldStream) }
        await gate.waitUntilStarted(key: "read")
        await sleeper.waitForActiveWaiters(1, matching: .seconds(30))
        #expect(sleeper.activeCount(matching: .seconds(30)) == 1)
        oldTile.cancel()
        _ = await oldTile.value
        await service.drainTerminationsForTesting()
        service.endSession()

        let reopened = service.pictureStates(for: request)
        var iterator = reopened.makeAsyncIterator()
        #expect(await iterator.next() == .loading)
        #expect(sleeper.cancelledCount(matching: .seconds(30)) == 0)
        scheduler.register(playerID, host: origin)
        defer { scheduler.unregister(playerID) }
        #expect(service.status.pausedForNetworkPlayback)
        gate.release(key: "read")

        // The old sleeper was deliberately left active across endSession(). Its captured epoch is no
        // longer valid. The cancellation event (not just a snapshot of the queue) proves replacement.
        // With the old timer left in place this await cannot succeed before the test's time limit.
        var cancellations = timerCancellations.makeAsyncIterator()
        try #require(await cancellations.next() == .seconds(30))
        await sleeper.waitForActiveWaiters(1, matching: .seconds(30))
        #expect(sleeper.cancelledCount(matching: .seconds(30)) == 1)
        #expect(sleeper.activeCount(matching: .seconds(30)) == 1)
        #expect(service.queuedCountForTesting == 1 && gate.started.count == 1)
        #expect(service.status.driveReadsFinished == 0 && service.status.driveReadsTotal == 1)

        // A fresh subscriber to the queued entry still sees loading until the new timer is fired.
        let observer = service.pictureStates(for: request)
        var observerIterator = observer.makeAsyncIterator()
        #expect(await observerIterator.next() == .loading)
        sleeper.fireAll(matching: .seconds(30))
        #expect(await iterator.next() == .generated(.waitedTooLong))
        #expect(await observerIterator.next() == .generated(.waitedTooLong))
        #expect(sleeper.activeCount(matching: .seconds(30)) == 0)
        #expect(service.status.driveReadsFinished == 0 && service.status.driveReadsTotal == 1)
        #expect(service.status.readFailures.isEmpty)

        // Each stream got one provisional state, then exactly one final picture and no extra state.
        gate.releaseAllAndAutoRelease()
        scheduler.unregister(playerID)
        #expect((await iterator.next())?.extractedPicture?.kind == .driveFrame)
        #expect((await observerIterator.next())?.extractedPicture?.kind == .driveFrame)
        #expect(await iterator.next() == nil)
        #expect(await observerIterator.next() == nil)
        #expect(gate.started.count == 2)
        #expect(service.status.driveReadsFinished == 1 && service.status.driveReadsTotal == 1)
        #expect(service.status.bytesRead == 2_048 && service.status.readFailures.isEmpty)
        #expect(sleeper.cancelledCount(matching: .seconds(30)) == 1)
        await service.drainBackgroundDiskWorkForTesting()
    }

    @Test(.timeLimit(.minutes(1)))
    func removingOneDrivePreservesOtherDrives24HourFailureMemory() async throws {
        // core:S-8 & core:N-4: removing/disabling drive A clears ONLY drive A and leaves drive B's
        // 24 h `.noData` failure memory intact even with `persistHistory == false`.
        let root = try ArtworkTestSupport.scratchFolder("drive-picture-per-source-removal")
        defer { try? FileManager.default.removeItem(at: root) }
        let frameCache = DriveFrameCache(directory: root.appendingPathComponent("drive-frames", isDirectory: true))
        let readsByDrive = OSAllocatedUnfairLock(initialState: [String: Int]())

        let service = LiveDrivePictureService(
            lookup: nil, frameCache: frameCache, meteredMonitor: StaticDriveMeteredPathMonitor(),
            remoteReader: { source, _, _ in
                let drive = source.driveID ?? "unknown"
                readsByDrive.withLock { $0[drive, default: 0] += 1 }
                if drive == "drive-b" {
                    return RemotePosterSampleResult(outcome: .none(reason: "drive sent no data", candidates: []),
                                                    failure: .noData, bytesRead: 0)
                }
                return RemotePosterSampleResult(outcome: syntheticOutcome(seed: 1), failure: nil, bytesRead: 128)
            },
            cachedBytesReader: { _, _ in nil }
        )
        service.apply(DrivePicturePolicy(persistHistory: false, onlineMatching: false))

        let reqA = remoteRequest(driveID: "drive-a", name: "a.mkv")
        let reqB = remoteRequest(driveID: "drive-b", name: "b.mkv")
        #expect((await collectStates(service.pictureStates(for: reqA))).last?.extractedPicture?.kind == .driveFrame)
        #expect((await collectStates(service.pictureStates(for: reqB))).last == .noData)
        #expect(readsByDrive.withLock { $0["drive-b"] } == 1)

        // Disable drive A (triggers removeSource for drive-a only).
        service.apply(DrivePicturePolicy(persistHistory: false, onlineMatching: false, frameReading: ["drive-a": false]))
        await service.drainBackgroundDiskWorkForTesting()

        // Drive B's 24 h `.noData` memory must remain intact (0 new reads on revisit).
        #expect((await collectStates(service.pictureStates(for: reqB))).last == .noData)
        #expect(readsByDrive.withLock { $0["drive-b"] } == 1)
    }

    @Test(.timeLimit(.minutes(1)))
    func authFailureIsRememberedInMemoryOnlyNotPersistedFor24Hours() async throws {
        // pct:N3: token/auth failure does not get persisted to `drive-frames` for 24 h, so a fresh
        // session after re-authentication retries cleanly.
        let root = try ArtworkTestSupport.scratchFolder("drive-picture-auth-memory-only")
        defer { try? FileManager.default.removeItem(at: root) }
        let frameCache = DriveFrameCache(directory: root.appendingPathComponent("drive-frames", isDirectory: true))
        let reads = OSAllocatedUnfairLock(initialState: 0)

        let service1 = LiveDrivePictureService(
            lookup: nil, frameCache: frameCache, meteredMonitor: StaticDriveMeteredPathMonitor(),
            remoteReader: { _, _, _ in
                reads.withLock { $0 += 1 }
                return RemotePosterSampleResult(outcome: .none(reason: "drive access expired or denied", candidates: []),
                                                failure: .unavailable, bytesRead: 0, isAuthFailure: true)
            },
            cachedBytesReader: { _, _ in nil }
        )
        service1.apply(DrivePicturePolicy(persistHistory: true, onlineMatching: false))

        let req = remoteRequest(name: "expired-token.mkv")
        #expect((await collectStates(service1.pictureStates(for: req))).last == .generated(.failed(.unavailable)))
        #expect(reads.withLock { $0 } == 1)
        // Remembered in memory during the current session (0 extra reads).
        #expect((await collectStates(service1.pictureStates(for: req))).last == .generated(.failed(.unavailable)))
        #expect(reads.withLock { $0 } == 1)
        // NOT written to disk failure memory!
        #expect(frameCache.failure(for: req.identity) == nil)

        // Fresh service instance retries and succeeds once token is valid again.
        let service2 = LiveDrivePictureService(
            lookup: nil, frameCache: frameCache, meteredMonitor: StaticDriveMeteredPathMonitor(),
            remoteReader: { _, _, _ in
                reads.withLock { $0 += 1 }
                return RemotePosterSampleResult(outcome: syntheticOutcome(seed: 7), failure: nil, bytesRead: 512)
            },
            cachedBytesReader: { _, _ in nil }
        )
        service2.apply(DrivePicturePolicy(persistHistory: true, onlineMatching: false))
        #expect((await collectStates(service2.pictureStates(for: req))).last?.extractedPicture?.kind == .driveFrame)
        #expect(reads.withLock { $0 } == 2)
    }

    @Test(.timeLimit(.minutes(1)))
    func cachedBytesSamplingSharesTwoPermitLocalPool() async throws {
        // core:N-3: cached-bytes ffmpeg sampling and local share reads share the 2-permit local pool.
        let root = try ArtworkTestSupport.scratchFolder("drive-picture-local-pool-n3")
        defer { try? FileManager.default.removeItem(at: root) }
        let frameCache = DriveFrameCache(directory: root.appendingPathComponent("drive-frames", isDirectory: true))
        let poolGate = ControlledGate()

        let service = LiveDrivePictureService(
            lookup: nil, frameCache: frameCache, meteredMonitor: StaticDriveMeteredPathMonitor(),
            remoteReader: { _, _, _ in RemotePosterSampleResult(outcome: .none(reason: "unused", candidates: []), failure: .unavailable, bytesRead: 0) },
            cachedBytesReader: { _, source in
                await poolGate.enter(key: source.url.lastPathComponent, bucket: "pool")
                defer { poolGate.exit(bucket: "pool") }
                return syntheticOutcome(seed: 3)
            },
            localReader: { url in
                await poolGate.enter(key: url.lastPathComponent, bucket: "pool")
                defer { poolGate.exit(bucket: "pool") }
                return syntheticOutcome(seed: 4)
            }
        )
        service.apply(DrivePicturePolicy(persistHistory: true, onlineMatching: false))

        var tasks: [Task<[DrivePictureState], Never>] = []
        for i in 0..<3 {
            let req = remoteRequest(name: "cb-\(i).mkv", order: i)
            tasks.append(Task { await collectStates(service.pictureStates(for: req)) })
        }
        for i in 0..<2 {
            let req = localRequest(url: root.appendingPathComponent("share-\(i).mkv"), order: 10 + i)
            tasks.append(Task { await collectStates(service.pictureStates(for: req)) })
        }

        await poolGate.waitUntilStarted(count: 2)
        #expect(poolGate.peakTotal == 2)
        poolGate.releaseAllAndAutoRelease()
        for task in tasks {
            let kind = (await task.value).last?.extractedPicture?.kind
            #expect(kind == .cachedBytesFrame || kind == .shareFrame)
        }
        #expect(poolGate.peakTotal <= 2)
    }

    @Test(.timeLimit(.minutes(1)))
    func networkMediaOpenCancelsInFlightRemoteReadAsDeferralWithoutScheduler() async throws {
        // tog:S3: with no RemoteCacheHostScheduler (cache off / diagnostic log / uncacheable source),
        // flipping networkMediaOpen = true cancels already-running remote reads, requeues them without
        // remembering any failure, and lets them finish cleanly once playback ends.
        let root = try ArtworkTestSupport.scratchFolder("drive-picture-defer-no-scheduler")
        defer { try? FileManager.default.removeItem(at: root) }
        let frameCache = DriveFrameCache(directory: root.appendingPathComponent("drive-frames", isDirectory: true))
        let stateLock = NSLock()
        var attempts = 0
        var cancelledCount = 0
        var enteredFirst: CheckedContinuation<Void, Never>?
        var firstEntered = false
        var firstGate: CheckedContinuation<Void, Error>?

        let service = LiveDrivePictureService(
            lookup: nil, frameCache: frameCache, remoteCache: nil, hostScheduler: nil,
            meteredMonitor: StaticDriveMeteredPathMonitor(),
            allowAutomaticQuarkFSRemoteSampling: true,
            remoteReader: { _, _, _ in
                let attempt: Int = stateLock.withLock { attempts += 1; return attempts }
                if attempt == 1 {
                    do {
                        try await withTaskCancellationHandler {
                            try await withCheckedThrowingContinuation { cont in
                                let waiter: CheckedContinuation<Void, Never>? = stateLock.withLock {
                                    firstGate = cont
                                    firstEntered = true
                                    let w = enteredFirst; enteredFirst = nil; return w
                                }
                                waiter?.resume()
                            }
                        } onCancel: {
                            let cont: CheckedContinuation<Void, Error>? = stateLock.withLock {
                                cancelledCount += 1
                                let c = firstGate; firstGate = nil; return c
                            }
                            cont?.resume(throwing: CancellationError())
                        }
                    } catch {
                        // Simulates RemotePosterFrameSampler returning `.unavailable` on Task cancellation.
                        return RemotePosterSampleResult(outcome: .none(reason: "drive sample cancelled", candidates: []),
                                                        failure: .unavailable, bytesRead: 0)
                    }
                }
                return RemotePosterSampleResult(outcome: syntheticOutcome(seed: 9), failure: nil, bytesRead: 4096)
            },
            cachedBytesReader: { _, _ in nil }
        )
        service.apply(DrivePicturePolicy(persistHistory: true, onlineMatching: false, networkMediaOpen: false))

        let req = remoteRequest(driveID: "quarkfs", name: "movie.mkv")
        let task = Task { await collectStates(service.pictureStates(for: req)) }

        // Wait until the first remote read is running.
        await withCheckedContinuation { cont in
            let already: Bool = stateLock.withLock {
                if firstEntered { return true }
                enteredFirst = cont
                return false
            }
            if already { cont.resume() }
        }

        // Open a network video with no scheduler: cancels the running read and requeues it cleanly.
        service.apply(DrivePicturePolicy(persistHistory: true, onlineMatching: false, networkMediaOpen: true))
        await service.waitForFrameQueuedForTesting(identity: req.identity)

        #expect(stateLock.withLock { cancelledCount } == 1, "running remote read must be cancelled when networkMediaOpen turns true")
        #expect(frameCache.failure(for: req.identity) == nil, "deferral must not persist a failure")
        #expect(service.cachedState(for: req.identity) == nil, "deferral must not remember a failure in memory")
        #expect(service.status.pausedForNetworkPlayback)

        // End playback: the requeued read resumes and completes with the picture.
        service.apply(DrivePicturePolicy(persistHistory: true, onlineMatching: false, networkMediaOpen: false))
        let states = await task.value
        #expect(states.last?.extractedPicture?.kind == .driveFrame)
        #expect(stateLock.withLock { attempts } == 2)
        #expect(frameCache.failure(for: req.identity) == nil)
    }

    @MainActor
    @Test(.timeLimit(.minutes(1)))
    func settingsChangesTakeEffectImmediatelyWhileBrowserIsClosed() async throws {
        // tog:S5: flipping persistHistory, onlinePosterMatching or driveFrameReading in Settings applies
        // immediately to the picture service and lookup even with no DriveBrowserView mounted; reads that
        // finish afterwards write nothing to drive-frames.
        let root = try ArtworkTestSupport.scratchFolder("drive-picture-settings-closed")
        defer { try? FileManager.default.removeItem(at: root) }
        let library = MediaLibrary(databaseURL: root.appendingPathComponent("library.sqlite"))
        defer { library.close() }
        let config = PlaybackCoordinatorConfiguration(softwareRendering: true, audioEnabled: false,
                                                      persistHistory: true, playbackRangeStorageURL: nil)
        let coordinator = PlaybackCoordinator(
            configuration: config,
            playlist: PlaylistStore(fileURL: root.appendingPathComponent("playlist.json"), persistHistory: false),
            library: library, installsCommandRuntime: false
        )
        let session = FlayerSession(controller: coordinator)
        let prefsStore = FlayerPreferencesStore(fileURL: root.appendingPathComponent("preferences.json"))
        prefsStore.value.onlinePosterNoticeVersion = FlayerPreferences.currentOnlinePosterNoticeVersion
        prefsStore.value.persistHistory = true
        prefsStore.value.onlinePosterMatching = true
        prefsStore.attach(to: session)

        let frameCache = DriveFrameCache(directories: library.artworkDirectories)
        let policyBox = DriveLivePolicyBox(DrivePicturePolicy(preferences: prefsStore.value, networkMediaOpen: false))
        let lookup = LiveDriveOnlineLookup(online: nil, artworkStore: library.artworkStore, policyProvider: { policyBox.current })
        let gate = ControlledGate()
        let pictures = LiveDrivePictureService(
            lookup: lookup, frameCache: frameCache, policyBox: policyBox,
            meteredMonitor: StaticDriveMeteredPathMonitor(),
            remoteReader: { source, _, _ in
                await gate.enter(key: source.url.lastPathComponent, bucket: "remote")
                defer { gate.exit(bucket: "remote") }
                return RemotePosterSampleResult(outcome: syntheticOutcome(seed: 12), failure: nil, bytesRead: 2048)
            },
            cachedBytesReader: { _, _ in nil }
        )
        let env = NASBrowserEnvironment(
            mounter: NetFSShareMounter(), playlist: coordinator.playlist, open: { _ in }, openItem: { _, _ in },
            loadSubtitle: { _ in }, makeClient: { MediaServerClient(account: $0, tokens: MemoryMediaServerTokenStore(), deviceID: "test") },
            probe: { _ in throw CancellationError() }, dismiss: {}, mountedVolumes: { [] }, drives: { [] }
        )
        session.driveBrowser = NASBrowserState(
            environment: env,
            services: DriveBrowserServices(listing: FakeDriveListing(), watch: FakeDriveWatchStore(), pictures: pictures, lookup: lookup)
        )
        session.syncDrivePicturePolicy(preferences: prefsStore.value)

        // Start a remote read, then close the browser (endSession) while the read is still in flight.
        let req1 = remoteRequest(driveID: "drive-a", name: "hist-off.mkv")
        let t1 = Task { await collectStates(pictures.pictureStates(for: req1)) }
        await gate.waitUntilStarted(key: "hist-off.mkv")
        pictures.endSession()

        // Flip persistHistory OFF in Settings while no browser view is mounted; then let the read finish.
        prefsStore.value.persistHistory = false
        gate.release(key: "hist-off.mkv")
        _ = await t1.value
        await pictures.drainBackgroundDiskWorkForTesting()
        await prefsStore.drainDriveFrameCleanupForTesting()
        #expect(!policyBox.current.persistHistory && !policyBox.current.allowsOnlineLookup)
        #expect(frameCache.loadFrame(for: req1.identity, persistHistory: true) == nil, "in-flight read must write nothing after history turned off")
        #expect(!FileManager.default.fileExists(atPath: library.artworkDirectories.driveFrames.path))

        // Re-enable history, flip onlinePosterMatching OFF -> policyBox updates at once without any view mounted.
        prefsStore.value.persistHistory = true
        #expect(policyBox.current.allowsOnlineLookup)
        prefsStore.value.onlinePosterMatching = false
        #expect(!policyBox.current.allowsOnlineLookup)

        // Start another read for drive-b, flip drive-b's frame switch OFF while in flight -> writes nothing.
        let req2 = remoteRequest(driveID: "drive-b", name: "drive-off.mkv")
        let t2 = Task { await collectStates(pictures.pictureStates(for: req2)) }
        await gate.waitUntilStarted(key: "drive-off.mkv")
        prefsStore.value.setReadsDriveFrames(false, driveID: "drive-b")
        gate.release(key: "drive-off.mkv")
        _ = await t2.value
        await pictures.drainBackgroundDiskWorkForTesting()
        await prefsStore.drainDriveFrameCleanupForTesting()
        #expect(!policyBox.current.readsFrames(from: .remote(driveID: "drive-b")))
        #expect(frameCache.loadFrame(for: req2.identity, persistHistory: true) == nil, "in-flight read must write nothing after drive switch turned off")

        await coordinator.shutdown()
    }

    // MARK: 6. T26: Per-drive single read, slow-drive backoff, and 10-minute memory-only remote timeout

    @Test(.timeLimit(.minutes(1)))
    func singleConcurrentReadPerRemoteDriveWhileTwoRemoteDrivesReadTogether() async throws {
        let root = try ArtworkTestSupport.scratchFolder("drive-picture-one-per-drive")
        defer { try? FileManager.default.removeItem(at: root) }
        let frameCache = DriveFrameCache(directory: root.appendingPathComponent("drive-frames", isDirectory: true))
        let gate = ControlledGate()

        let service = LiveDrivePictureService(
            lookup: nil, frameCache: frameCache, meteredMonitor: StaticDriveMeteredPathMonitor(),
            remoteReader: { source, _, _ in
                let key = source.url.lastPathComponent
                let drive = source.driveID ?? "unknown"
                await gate.enter(key: key, bucket: drive)
                defer { gate.exit(bucket: drive) }
                return RemotePosterSampleResult(outcome: syntheticOutcome(seed: 5), failure: nil, bytesRead: 512)
            },
            cachedBytesReader: { _, _ in nil }
        )
        service.apply(DrivePicturePolicy(persistHistory: true, onlineMatching: false))

        let reqs = [
            remoteRequest(driveID: "drive-a", name: "a1.mkv", order: 1),
            remoteRequest(driveID: "drive-a", name: "a2.mkv", order: 2),
            remoteRequest(driveID: "drive-a", name: "a3.mkv", order: 3),
            remoteRequest(driveID: "drive-b", name: "b1.mkv", order: 4),
            remoteRequest(driveID: "drive-b", name: "b2.mkv", order: 5),
        ]
        let tasks = reqs.map { req in Task { await collectStates(service.pictureStates(for: req)) } }

        // Wait until all 5 reach the frame queue, then confirm exactly 1 per drive (2 total) started.
        for await status in service.statusUpdates() {
            if status.driveReadsTotal == 5 { break }
        }
        await gate.waitUntilStarted(count: 2)
        #expect(gate.peakTotal == 2)
        #expect(gate.peakByBucket["drive-a", default: 0] == 1)
        #expect(gate.peakByBucket["drive-b", default: 0] == 1)

        // Releasing b1 starts b2 while drive-a is still blocked on a1 (never 2 on drive-a or drive-b).
        gate.release(key: "b1.mkv")
        await gate.waitUntilStarted(key: "b2.mkv")
        #expect(gate.peakByBucket["drive-a", default: 0] == 1)
        #expect(gate.peakByBucket["drive-b", default: 0] == 1)

        gate.releaseAllAndAutoRelease()
        for task in tasks {
            #expect((await task.value).last?.extractedPicture?.kind == .driveFrame)
        }
        #expect(gate.peakByBucket["drive-a", default: 0] == 1)
        #expect(gate.peakByBucket["drive-b", default: 0] == 1)
        #expect(gate.peakTotal == 2)
    }

    @Test(.timeLimit(.minutes(1)))
    func slowDriveBackoffPausesOnlyTimedOutDriveKeepsQueuedTilesAliveAndEscalates30To240Seconds() async throws {
        #expect(LiveDrivePictureService.slowDriveBackoffSchedule == [30, 60, 120, 240])
        let root = try ArtworkTestSupport.scratchFolder("drive-picture-slow-backoff")
        defer { try? FileManager.default.removeItem(at: root) }
        let start = Date(timeIntervalSince1970: 1_800_000_000)
        let clock = FakeArtworkClock(start)
        let sleeper = ControlledSleeper()
        let frameCache = DriveFrameCache(directory: root.appendingPathComponent("drive-frames", isDirectory: true),
                                         clock: { clock.now() })
        let gate = ControlledGate()
        let nextResultByName = OSAllocatedUnfairLock(initialState: [String: RemotePosterSampleResult]())

        let timeoutResult = RemotePosterSampleResult(
            outcome: .none(reason: "drive sample timed out", candidates: []),
            failure: .timedOut, bytesRead: 0
        )
        let successResult = RemotePosterSampleResult(
            outcome: syntheticOutcome(seed: 6), failure: nil, bytesRead: 1024
        )

        // scheduler:F3: distinct queueWaitLimit (17 s) so queue-wait timers cannot be confused with 30 s pause.
        let service = LiveDrivePictureService(
            lookup: nil, frameCache: frameCache, meteredMonitor: StaticDriveMeteredPathMonitor(),
            remoteReader: { source, _, _ in
                let name = source.url.lastPathComponent
                let drive = source.driveID ?? "unknown"
                await gate.enter(key: name, bucket: drive)
                defer { gate.exit(bucket: drive) }
                return nextResultByName.withLock { $0[name] } ?? timeoutResult
            },
            cachedBytesReader: { _, _ in nil },
            clock: { clock.now() },
            sleep: { try await sleeper.sleep($0) },
            queueWaitLimit: .seconds(17)
        )
        service.apply(DrivePicturePolicy(persistHistory: true, onlineMatching: false))

        // Helper: deterministic settle round-trip on an independent drive so any mistakenly dispatched read
        // on drive-a would have already entered the reader gate before a negative assertion runs (scheduler:F3).
        var probeSeq = 0
        func settleViaHealthyDriveB() async {
            probeSeq += 1
            let probeName = "probe-b-\(probeSeq).mkv"
            nextResultByName.withLock { $0[probeName] = successResult }
            let probeReq = remoteRequest(driveID: "drive-b", name: probeName, order: 500 + probeSeq)
            let probeTask = Task { await collectStates(service.pictureStates(for: probeReq)) }
            await gate.waitUntilStarted(key: probeName)
            gate.release(key: probeName)
            #expect((await probeTask.value).last?.extractedPicture?.kind == .driveFrame)
        }

        // Queue a1 (active) and a2 (waiting on drive-a). a1 times out -> drive-a pauses 30 s.
        nextResultByName.withLock {
            $0["a1.mkv"] = timeoutResult
            $0["a2.mkv"] = timeoutResult
        }
        let reqA1 = remoteRequest(driveID: "drive-a", name: "a1.mkv", order: 1)
        let reqA2 = remoteRequest(driveID: "drive-a", name: "a2.mkv", order: 2)
        let taskA1 = Task { await collectStates(service.pictureStates(for: reqA1)) }
        await gate.waitUntilStarted(key: "a1.mkv")

        let taskA2 = Task { await collectStates(service.pictureStates(for: reqA2)) }
        await service.waitForFrameQueuedForTesting(identity: reqA2.identity)
        // live:F3: both running a1 and queued a2 keep active 17 s wait timers until they finish.
        await sleeper.waitForActiveWaiters(2, matching: .seconds(17))

        gate.release(key: "a1.mkv")
        let a1States = await taskA1.value
        #expect(a1States.last == .generated(.failed(.timedOut)))
        await sleeper.waitForExactActiveCount(1, matching: .seconds(17))

        // drive-a is now paused for 30 s AND has foreground waiter a2 -> slowDrivePausedUntil reports drive-a only!
        await sleeper.waitForActiveWaiters(1, matching: .seconds(30))
        #expect(service.status.isPausedForSlowDrive("drive-a"))
        #expect(!service.status.isPausedForSlowDrive("drive-b"))
        #expect(service.status.slowDrivePausedUntil(forDriveID: "drive-a") == start.addingTimeInterval(30))
        #expect(service.status.driveReadsFinished == 1)
        #expect(service.status.driveReadsTotal == 2)
        #expect(service.cachedState(for: reqA2.identity) == nil)

        // Another drive (drive-b) is NOT blocked by drive-a's pause and settles scheduling cleanly.
        await settleViaHealthyDriveB()
        #expect(!gate.started.contains("a2.mkv"), "Paused drive-a must not start a2 before the 30 s pause ends")

        // Advance clock and fire the 30 s pause timer -> pause ends and queued a2 starts automatically!
        clock.advance(seconds: 30)
        sleeper.fireAll(matching: .seconds(30))
        await gate.waitUntilStarted(key: "a2.mkv")
        #expect(!service.status.isPausedForSlowDrive("drive-a"))
        #expect(service.status.slowDrivePausedUntil(forDriveID: "drive-a") == nil)

        // When a2 times out with NO foreground waiters left on drive-a:
        // coordinator pauses drive-a for 60 s, while `status.slowDrivePausedUntil` stays empty (whole:F3)!
        gate.release(key: "a2.mkv")
        #expect((await taskA2.value).last == .generated(.failed(.timedOut)))
        #expect(service.pausedUntilForTesting(driveID: "drive-a") == clock.now().addingTimeInterval(60))
        #expect(service.status.slowDrivePausedUntil.isEmpty,
                "slowDrivePausedUntil must be empty when no foreground tile is waiting on the paused drive")
        await sleeper.waitForActiveWaiters(1, matching: .seconds(60))

        // Verify the rest of the escalating backoff series: 120 s, 240 s, 240 s (cap at 240 s — whole:F3).
        let expectedDelays: [(name: String, delay: Int64)] = [
            ("a3.mkv", 120),
            ("a4.mkv", 240),
            ("a5.mkv", 240),
        ]
        var prevDelay: Int64 = 60
        for step in expectedDelays {
            nextResultByName.withLock { $0[step.name] = timeoutResult }
            let req = remoteRequest(driveID: "drive-a", name: step.name, order: 10)
            let task = Task { await collectStates(service.pictureStates(for: req)) }
            await service.waitForFrameQueuedForTesting(identity: req.identity)
            // Once a foreground tile is waiting on paused drive-a, status reports the pause deadline!
            #expect(service.status.slowDrivePausedUntil(forDriveID: "drive-a") == clock.now().addingTimeInterval(TimeInterval(prevDelay)))
            await settleViaHealthyDriveB()
            #expect(!gate.started.contains(step.name), "Queued \(step.name) must wait for \(prevDelay) s pause")

            clock.advance(seconds: TimeInterval(prevDelay))
            sleeper.fireAll(matching: .seconds(prevDelay))
            await gate.waitUntilStarted(key: step.name)
            #expect(!service.status.isPausedForSlowDrive("drive-a"))
            gate.release(key: step.name)
            #expect((await task.value).last == .generated(.failed(.timedOut)))
            #expect(service.pausedUntilForTesting(driveID: "drive-a") == clock.now().addingTimeInterval(TimeInterval(step.delay)))
            #expect(service.status.slowDrivePausedUntil.isEmpty)
            await sleeper.waitForActiveWaiters(1, matching: .seconds(step.delay))
            prevDelay = step.delay
        }

        // A succeeding frame read resets the series back to 30 s!
        nextResultByName.withLock {
            $0["a-ok.mkv"] = successResult
            $0["a-after-reset.mkv"] = timeoutResult
        }
        clock.advance(seconds: 240)
        sleeper.fireAll(matching: .seconds(240))
        let okReq = remoteRequest(driveID: "drive-a", name: "a-ok.mkv", order: 20)
        let okTask = Task { await collectStates(service.pictureStates(for: okReq)) }
        await gate.waitUntilStarted(key: "a-ok.mkv")
        gate.release(key: "a-ok.mkv")
        #expect((await okTask.value).last?.extractedPicture?.kind == .driveFrame)
        #expect(service.pausedUntilForTesting(driveID: "drive-a") == nil)

        let afterResetReq = remoteRequest(driveID: "drive-a", name: "a-after-reset.mkv", order: 21)
        let afterResetTask = Task { await collectStates(service.pictureStates(for: afterResetReq)) }
        await gate.waitUntilStarted(key: "a-after-reset.mkv")
        gate.release(key: "a-after-reset.mkv")
        #expect((await afterResetTask.value).last == .generated(.failed(.timedOut)))
        #expect(service.pausedUntilForTesting(driveID: "drive-a") == clock.now().addingTimeInterval(30),
                "Backoff series must restart at 30 s after a successful frame read")
        await sleeper.waitForActiveWaiters(1, matching: .seconds(30))
        service.endSession()
    }

    @Test(.timeLimit(.minutes(1)))
    func nonTimeoutResultsDoNotPauseAndSpecifiedOutcomesResetBackoffSeries() async throws {
        let root = try ArtworkTestSupport.scratchFolder("drive-picture-backoff-resets")
        defer { try? FileManager.default.removeItem(at: root) }
        let clock = FakeArtworkClock(Date(timeIntervalSince1970: 1_800_000_000))
        let sleeper = ControlledSleeper()
        let frameCache = DriveFrameCache(directory: root.appendingPathComponent("drive-frames", isDirectory: true),
                                         clock: { clock.now() })
        let nextOutcome = OSAllocatedUnfairLock<RemotePosterSampleResult>(
            initialState: RemotePosterSampleResult(outcome: .none(reason: "no data", candidates: []), failure: .noData, bytesRead: 0)
        )

        let service = LiveDrivePictureService(
            lookup: nil, frameCache: frameCache, meteredMonitor: StaticDriveMeteredPathMonitor(),
            remoteReader: { _, _, _ in nextOutcome.withLock { $0 } },
            cachedBytesReader: { _, _ in nil },
            clock: { clock.now() },
            sleep: { try await sleeper.sleep($0) },
            queueWaitLimit: .seconds(17)
        )
        service.apply(DrivePicturePolicy(persistHistory: true, onlineMatching: false))

        // 1. `.noData`, `.metered`, and `.deferredForPlayback` must NOT trigger slow-drive pause.
        nextOutcome.withLock {
            $0 = RemotePosterSampleResult(outcome: .none(reason: "no data", candidates: []), failure: .noData, bytesRead: 0)
        }
        #expect((await collectStates(service.pictureStates(for: remoteRequest(driveID: "drive-nd", name: "nd.mkv")))).last == .noData)
        #expect(service.pausedUntilForTesting(driveID: "drive-nd") == nil)

        nextOutcome.withLock {
            $0 = RemotePosterSampleResult(outcome: .none(reason: "metered", candidates: []), failure: .metered, bytesRead: 0)
        }
        #expect((await collectStates(service.pictureStates(for: remoteRequest(driveID: "drive-metered", name: "metered.mkv")))).last == .generated(.metered))
        #expect(service.pausedUntilForTesting(driveID: "drive-metered") == nil)

        // Playback deferral requeues without triggering slow-drive pause.
        let deferredCount = OSAllocatedUnfairLock(initialState: 0)
        let deferredService = LiveDrivePictureService(
            lookup: nil, frameCache: frameCache, meteredMonitor: StaticDriveMeteredPathMonitor(),
            remoteReader: { _, _, _ in
                let n = deferredCount.withLock { c -> Int in c += 1; return c }
                if n == 1 {
                    return RemotePosterSampleResult(outcome: .none(reason: "deferred", candidates: []), failure: .deferredForPlayback, bytesRead: 0)
                }
                return RemotePosterSampleResult(outcome: syntheticOutcome(seed: 1), failure: nil, bytesRead: 256)
            },
            cachedBytesReader: { _, _ in nil },
            clock: { clock.now() },
            sleep: { try await sleeper.sleep($0) },
            queueWaitLimit: .seconds(17)
        )
        deferredService.apply(DrivePicturePolicy(persistHistory: true, onlineMatching: false))
        let deferredReq = remoteRequest(driveID: "drive-def", name: "deferred.mkv")
        let deferredStates = await collectStates(deferredService.pictureStates(for: deferredReq))
        #expect(deferredStates.last?.extractedPicture?.kind == .driveFrame)
        #expect(deferredService.pausedUntilForTesting(driveID: "drive-def") == nil)
        #expect(deferredCount.withLock { $0 } == 2)

        // 2. `.noData`, `.notVideo`, and `.budgetExhausted` each reset an escalated backoff series back to 30 s.
        let resetFailures: [(label: String, failure: PosterFrameFailure)] = [
            ("nodata", .noData),
            ("notvideo", .notVideo),
            ("budget", .budgetExhausted),
        ]
        for (idx, item) in resetFailures.enumerated() {
            let drive = "drive-reset-\(item.label)"
            nextOutcome.withLock {
                $0 = RemotePosterSampleResult(outcome: .none(reason: "timed out", candidates: []), failure: .timedOut, bytesRead: 0)
            }
            _ = await collectStates(service.pictureStates(for: remoteRequest(driveID: drive, name: "to-\(idx)-a.mkv")))
            #expect(service.pausedUntilForTesting(driveID: drive) == clock.now().addingTimeInterval(30))
            #expect(service.status.slowDrivePausedUntil.isEmpty)
            await sleeper.waitForActiveWaiters(1, matching: .seconds(30))
            clock.advance(seconds: 30)
            sleeper.fireAll(matching: .seconds(30))
            await sleeper.waitForExactActiveCount(0, matching: .seconds(30))

            nextOutcome.withLock {
                $0 = RemotePosterSampleResult(outcome: .none(reason: item.label, candidates: []), failure: item.failure, bytesRead: 0)
            }
            _ = await collectStates(service.pictureStates(for: remoteRequest(driveID: drive, name: "reset-\(item.label).mkv")))
            #expect(service.pausedUntilForTesting(driveID: drive) == nil)

            // Next timeout on the same drive must start at 30 s again (NOT escalate to 60 s)!
            nextOutcome.withLock {
                $0 = RemotePosterSampleResult(outcome: .none(reason: "timed out", candidates: []), failure: .timedOut, bytesRead: 0)
            }
            _ = await collectStates(service.pictureStates(for: remoteRequest(driveID: drive, name: "to-\(idx)-b.mkv")))
            #expect(service.pausedUntilForTesting(driveID: drive) == clock.now().addingTimeInterval(30),
                    "\(item.label) must reset backoff series to 30 s")
            await sleeper.waitForActiveWaiters(1, matching: .seconds(30))
            clock.advance(seconds: 30)
            sleeper.fireAll(matching: .seconds(30))
            await sleeper.waitForExactActiveCount(0, matching: .seconds(30))
        }
        service.endSession()
    }

    @Test(.timeLimit(.minutes(1)))
    func slowDrivePauseResetsOnReadAgainDriveSwitchAndClearHistoryNotOnPlaybackOrEndSession() async throws {
        // scheduler:F3 + whole:F7: distinct 17 s queueWaitLimit vs 30 s pause; prove timer cancellation on every reset;
        // prove starting playback / endSession does NOT reset the backoff series, while readAgain, drive switch,
        // and clearing history DO reset it.
        let root = try ArtworkTestSupport.scratchFolder("drive-picture-pause-manual-resets")
        defer { try? FileManager.default.removeItem(at: root) }
        let clock = FakeArtworkClock(Date(timeIntervalSince1970: 1_800_000_000))
        let sleeper = ControlledSleeper()
        let frameCache = DriveFrameCache(directory: root.appendingPathComponent("drive-frames", isDirectory: true),
                                         clock: { clock.now() })
        let gate = ControlledGate()
        let shouldTimeOut = OSAllocatedUnfairLock(initialState: true)

        let service = LiveDrivePictureService(
            lookup: nil, frameCache: frameCache, meteredMonitor: StaticDriveMeteredPathMonitor(),
            remoteReader: { source, _, _ in
                let name = source.url.lastPathComponent
                await gate.enter(key: name, bucket: source.driveID ?? "unknown")
                defer { gate.exit(bucket: source.driveID ?? "unknown") }
                if shouldTimeOut.withLock({ $0 }) {
                    return RemotePosterSampleResult(outcome: .none(reason: "timed out", candidates: []), failure: .timedOut, bytesRead: 0)
                }
                return RemotePosterSampleResult(outcome: syntheticOutcome(seed: 4), failure: nil, bytesRead: 512)
            },
            cachedBytesReader: { _, _ in nil },
            clock: { clock.now() },
            sleep: { try await sleeper.sleep($0) },
            queueWaitLimit: .seconds(17)
        )
        service.apply(DrivePicturePolicy(persistHistory: true, onlineMatching: false))

        // (a) `readAgain` cancels active pause timer, clears pause, starts already-queued tile, and resets backoff to 30 s.
        let r1 = remoteRequest(driveID: "drive-a", name: "ra-1.mkv", order: 1)
        let r2 = remoteRequest(driveID: "drive-a", name: "ra-2.mkv", order: 2)
        let t1 = Task { await collectStates(service.pictureStates(for: r1)) }
        await gate.waitUntilStarted(key: "ra-1.mkv")
        let t2 = Task { await collectStates(service.pictureStates(for: r2)) }
        await service.waitForFrameQueuedForTesting(identity: r2.identity)

        gate.release(key: "ra-1.mkv")
        #expect((await t1.value).last == .generated(.failed(.timedOut)))
        #expect(service.status.slowDrivePausedUntil(forDriveID: "drive-a") == clock.now().addingTimeInterval(30))
        await sleeper.waitForActiveWaiters(1, matching: .seconds(30))
        let cancelledBeforeReadAgain = sleeper.cancelledCount(matching: .seconds(30))

        // Settle via independent drive-b to prove ra-2 did not start during pause.
        shouldTimeOut.withLock { $0 = false }
        let probe1 = remoteRequest(driveID: "drive-b", name: "probe-1.mkv", order: 99)
        let tp1 = Task { await collectStates(service.pictureStates(for: probe1)) }
        await gate.waitUntilStarted(key: "probe-1.mkv")
        gate.release(key: "probe-1.mkv")
        #expect((await tp1.value).last?.extractedPicture?.kind == .driveFrame)
        #expect(!gate.started.contains("ra-2.mkv"))
        shouldTimeOut.withLock { $0 = true }

        service.readAgain([r1.identity])
        await sleeper.waitForExactActiveCount(0, matching: .seconds(30))
        #expect(sleeper.cancelledCount(matching: .seconds(30)) == cancelledBeforeReadAgain + 1,
                "readAgain must cancel the pending 30 s pause timer")
        #expect(!service.status.isPausedForSlowDrive("drive-a"))
        await gate.waitUntilStarted(key: "ra-2.mkv")
        gate.release(key: "ra-2.mkv")
        #expect((await t2.value).last == .generated(.failed(.timedOut)))
        #expect(service.pausedUntilForTesting(driveID: "drive-a") == clock.now().addingTimeInterval(30),
                "readAgain must reset backoff series to 30 s (not escalate to 60 s)")
        await sleeper.waitForActiveWaiters(1, matching: .seconds(30))

        // (b) whole:F7: starting playback (`networkMediaOpen`) and `endSession()` must NOT reset the backoff series!
        service.apply(DrivePicturePolicy(persistHistory: true, onlineMatching: false, networkMediaOpen: true))
        service.endSession()
        #expect(sleeper.activeCount(matching: .seconds(30)) == 1,
                "starting playback / endSession must keep the pause timer intact")
        #expect(service.pausedUntilForTesting(driveID: "drive-a") == clock.now().addingTimeInterval(30))
        service.apply(DrivePicturePolicy(persistHistory: true, onlineMatching: false, networkMediaOpen: false))
        // After the 30 s pause elapses, the next timeout escalates to 60 s (proving series was preserved!).
        clock.advance(seconds: 30)
        sleeper.fireAll(matching: .seconds(30))
        await sleeper.waitForExactActiveCount(0, matching: .seconds(30))

        let s1 = remoteRequest(driveID: "drive-a", name: "sess-1.mkv", order: 1)
        let ts1 = Task { await collectStates(service.pictureStates(for: s1)) }
        await gate.waitUntilStarted(key: "sess-1.mkv")
        gate.release(key: "sess-1.mkv")
        #expect((await ts1.value).last == .generated(.failed(.timedOut)))
        #expect(service.pausedUntilForTesting(driveID: "drive-a") == clock.now().addingTimeInterval(60),
                "Playback / endSession must NOT reset backoff; second consecutive timeout must escalate to 60 s")
        await sleeper.waitForActiveWaiters(1, matching: .seconds(60))

        // (c) Switching per-drive frame switch OFF and back ON cancels the 60 s pause timer and resets backoff to 30 s.
        let cancelledBeforeSwitch = sleeper.cancelledCount(matching: .seconds(60))
        service.apply(DrivePicturePolicy(persistHistory: true, onlineMatching: false, frameReading: ["drive-a": false]))
        await sleeper.waitForExactActiveCount(0, matching: .seconds(60))
        #expect(sleeper.cancelledCount(matching: .seconds(60)) == cancelledBeforeSwitch + 1,
                "drive switch off must cancel the pending pause timer")
        #expect(service.pausedUntilForTesting(driveID: "drive-a") == nil)
        service.apply(DrivePicturePolicy(persistHistory: true, onlineMatching: false, frameReading: ["drive-a": true]))

        let sw1 = remoteRequest(driveID: "drive-a", name: "switch-1.mkv", order: 1)
        let tsw1 = Task { await collectStates(service.pictureStates(for: sw1)) }
        await gate.waitUntilStarted(key: "switch-1.mkv")
        gate.release(key: "switch-1.mkv")
        #expect((await tsw1.value).last == .generated(.failed(.timedOut)))
        #expect(service.pausedUntilForTesting(driveID: "drive-a") == clock.now().addingTimeInterval(30),
                "Switching drive frame reading off and on must reset backoff series to 30 s")
        await sleeper.waitForActiveWaiters(1, matching: .seconds(30))

        // (d) Clearing history (`DriveFrameCache.clear()`) cancels the pause timer and resets backoff to 30 s!
        let cancelledBeforeClear = sleeper.cancelledCount(matching: .seconds(30))
        frameCache.clear()
        await sleeper.waitForExactActiveCount(0, matching: .seconds(30))
        #expect(sleeper.cancelledCount(matching: .seconds(30)) == cancelledBeforeClear + 1,
                "clearing history must cancel the pending pause timer")
        #expect(service.pausedUntilForTesting(driveID: "drive-a") == nil)

        let cl1 = remoteRequest(driveID: "drive-a", name: "clear-1.mkv", order: 1)
        let tcl1 = Task { await collectStates(service.pictureStates(for: cl1)) }
        await gate.waitUntilStarted(key: "clear-1.mkv")
        gate.release(key: "clear-1.mkv")
        #expect((await tcl1.value).last == .generated(.failed(.timedOut)))
        #expect(service.pausedUntilForTesting(driveID: "drive-a") == clock.now().addingTimeInterval(30),
                "Clearing history must reset backoff series to 30 s")
        service.endSession()
    }

    @Test(.timeLimit(.minutes(1)))
    func playbackStillStopsRemoteReadsDuringAndAfterSlowDrivePause() async throws {
        let root = try ArtworkTestSupport.scratchFolder("drive-picture-pause-playback")
        defer { try? FileManager.default.removeItem(at: root) }
        let clock = FakeArtworkClock(Date(timeIntervalSince1970: 1_800_000_000))
        let sleeper = ControlledSleeper()
        let frameCache = DriveFrameCache(directory: root.appendingPathComponent("drive-frames", isDirectory: true),
                                         clock: { clock.now() })
        let scheduler = RemoteCacheHostScheduler()
        let gate = ControlledGate()
        let firstTimeout = OSAllocatedUnfairLock(initialState: true)

        let service = LiveDrivePictureService(
            lookup: nil, frameCache: frameCache, hostScheduler: scheduler,
            meteredMonitor: StaticDriveMeteredPathMonitor(),
            remoteReader: { source, _, _ in
                let name = source.url.lastPathComponent
                await gate.enter(key: name, bucket: source.driveID ?? "unknown")
                defer { gate.exit(bucket: source.driveID ?? "unknown") }
                if firstTimeout.withLock({ let was = $0; $0 = false; return was }) {
                    return RemotePosterSampleResult(outcome: .none(reason: "timed out", candidates: []), failure: .timedOut, bytesRead: 0)
                }
                return RemotePosterSampleResult(outcome: syntheticOutcome(seed: 8), failure: nil, bytesRead: 512)
            },
            cachedBytesReader: { _, _ in nil },
            clock: { clock.now() },
            sleep: { try await sleeper.sleep($0) },
            queueWaitLimit: .seconds(17)
        )
        service.apply(DrivePicturePolicy(persistHistory: true, onlineMatching: false))

        let req1 = remoteRequest(driveID: "drive-a", name: "p1.mkv", order: 1)
        let req2 = remoteRequest(driveID: "drive-a", name: "p2.mkv", order: 2)
        let t1 = Task { await collectStates(service.pictureStates(for: req1)) }
        await gate.waitUntilStarted(key: "p1.mkv")
        let t2 = Task { await collectStates(service.pictureStates(for: req2)) }
        await service.waitForFrameQueuedForTesting(identity: req2.identity)

        gate.release(key: "p1.mkv")
        #expect((await t1.value).last == .generated(.failed(.timedOut)))
        #expect(service.status.isPausedForSlowDrive("drive-a"))
        await sleeper.waitForActiveWaiters(1, matching: .seconds(30))

        // Start playback on origin before the slow-drive pause finishes.
        let playerID = UUID()
        let origin = try #require(RemoteCacheHostScheduler.originKey(for: req2.source.url))
        scheduler.register(playerID, host: origin)
        #expect(service.status.pausedForNetworkPlayback)

        // Expire the 30 s slow-drive pause while playback is active -> p2 MUST NOT start!
        clock.advance(seconds: 30)
        sleeper.fireAll(matching: .seconds(30))
        for await status in service.statusUpdates() {
            if !status.isPausedForSlowDrive("drive-a") { break }
        }
        #expect(!service.status.isPausedForSlowDrive("drive-a"))
        #expect(service.status.pausedForNetworkPlayback)
        // Deterministic settle: run a local share read through the service's pump so any mistakenly
        // scheduled detached remote read would have already started before checking `gate.started` (scheduler:F3).
        let localProbe = DrivePictureRequest(
            identity: DriveFileIdentity(source: .share(UUID()), libraryPath: "/tmp/nonexistent-settle.mkv", size: 1, modified: nil),
            source: MediaSource(url: URL(fileURLWithPath: "/tmp/nonexistent-settle.mkv"), kind: .file),
            order: 99
        )
        _ = await collectStates(service.pictureStates(for: localProbe))
        #expect(!gate.started.contains("p2.mkv"), "Playback must still block remote reads after slow-drive pause ends")

        // End playback -> p2 starts and finishes cleanly.
        gate.releaseAllAndAutoRelease()
        scheduler.unregister(playerID)
        #expect((await t2.value).last?.extractedPicture?.kind == .driveFrame)
        #expect(gate.started == ["p1.mkv", "p2.mkv"])
    }

    @Test(.timeLimit(.minutes(1)))
    func remoteTimeoutIsRememberedTenMinutesInMemoryOnlyWithNoDiskRowWhileOtherFailuresKeep24Hours() async throws {
        let root = try ArtworkTestSupport.scratchFolder("drive-picture-remote-timeout-10m")
        defer { try? FileManager.default.removeItem(at: root) }
        let start = Date(timeIntervalSince1970: 1_800_000_000)
        let clock = FakeArtworkClock(start)
        let sleeper = ControlledSleeper()
        let frameCache = DriveFrameCache(directory: root.appendingPathComponent("drive-frames", isDirectory: true),
                                         clock: { clock.now() })
        let reads = OSAllocatedUnfairLock(initialState: [String: Int]())
        let failureByName = OSAllocatedUnfairLock<[String: PosterFrameFailure]>(initialState: [
            "slow-timeout.mkv": .timedOut,
            "not-a-video.mkv": .notVideo,
            "huge-budget.mkv": .budgetExhausted,
        ])

        let service = LiveDrivePictureService(
            lookup: nil, frameCache: frameCache, meteredMonitor: StaticDriveMeteredPathMonitor(),
            remoteReader: { source, _, _ in
                let name = source.url.lastPathComponent
                reads.withLock { $0[name, default: 0] += 1 }
                if let failure = failureByName.withLock({ $0[name] }) {
                    return RemotePosterSampleResult(outcome: .none(reason: "scripted \(failure)", candidates: []),
                                                    failure: failure, bytesRead: 0)
                }
                return RemotePosterSampleResult(outcome: syntheticOutcome(seed: 9), failure: nil, bytesRead: 1024)
            },
            cachedBytesReader: { _, _ in nil },
            clock: { clock.now() },
            sleep: { try await sleeper.sleep($0) },
            queueWaitLimit: .seconds(17)
        )
        service.apply(DrivePicturePolicy(persistHistory: true, onlineMatching: false))

        let timeoutReq = remoteRequest(driveID: "drive-a", name: "slow-timeout.mkv")
        let notVideoReq = remoteRequest(driveID: "drive-b", name: "not-a-video.mkv")
        let budgetReq = remoteRequest(driveID: "drive-b", name: "huge-budget.mkv")

        #expect((await collectStates(service.pictureStates(for: timeoutReq))).last == .generated(.failed(.timedOut)))
        #expect((await collectStates(service.pictureStates(for: notVideoReq))).last == .generated(.failed(.notVideo)))
        #expect((await collectStates(service.pictureStates(for: budgetReq))).last == .generated(.failed(.budgetExhausted)))
        await service.drainBackgroundDiskWorkForTesting()

        // Decision 4: remote `.timedOut` has NO row in DriveFrameCache; `.notVideo` & `.budgetExhausted` DO persist!
        #expect(frameCache.failureEntry(for: timeoutReq.identity) == nil, "Remote timeout must not write to drive-frames index")
        #expect(frameCache.failure(for: timeoutReq.identity) == nil)
        #expect(frameCache.failure(for: notVideoReq.identity) == .notVideo)
        #expect(frameCache.failure(for: budgetReq.identity) == .budgetExhausted)

        // Clear drive-a's 30 s pause so any retry is governed purely by the 10-minute memory failure TTL.
        await sleeper.waitForActiveWaiters(1, matching: .seconds(30))
        clock.advance(seconds: 30)
        sleeper.fireAll(matching: .seconds(30))
        await sleeper.waitForExactActiveCount(0, matching: .seconds(30))
        #expect(service.pausedUntilForTesting(driveID: "drive-a") == nil)

        // At +5 min (300 s after timeout): still remembered in memory -> ZERO new remote read.
        clock.advance(seconds: 270)
        #expect((await collectStates(service.pictureStates(for: timeoutReq))).last == .generated(.failed(.timedOut)))
        #expect(reads.withLock { $0["slow-timeout.mkv"] } == 1)

        // At +10 min + 1 s (601 s after timeout): memory TTL expired -> reads again and succeeds!
        failureByName.withLock {
            $0["slow-timeout.mkv"] = nil
            $0["not-a-video.mkv"] = nil
            $0["huge-budget.mkv"] = nil
        }
        clock.advance(seconds: 301)
        #expect((await collectStates(service.pictureStates(for: timeoutReq))).last?.extractedPicture?.kind == .driveFrame)
        #expect(reads.withLock { $0["slow-timeout.mkv"] } == 2)

        // Meanwhile `.notVideo` and `.budgetExhausted` are STILL remembered at +12 hours (24 h TTL)!
        clock.advance(seconds: 12 * 3_600)
        #expect((await collectStates(service.pictureStates(for: notVideoReq))).last == .generated(.failed(.notVideo)))
        #expect((await collectStates(service.pictureStates(for: budgetReq))).last == .generated(.failed(.budgetExhausted)))
        #expect(reads.withLock { $0["not-a-video.mkv"] } == 1)
        #expect(reads.withLock { $0["huge-budget.mkv"] } == 1)

        // After 24 h, `.notVideo` and `.budgetExhausted` expire and succeed too.
        clock.advance(seconds: 12 * 3_600 + 1)
        #expect((await collectStates(service.pictureStates(for: notVideoReq))).last?.extractedPicture?.kind == .driveFrame)
        #expect((await collectStates(service.pictureStates(for: budgetReq))).last?.extractedPicture?.kind == .driveFrame)
        #expect(reads.withLock { $0["not-a-video.mkv"] } == 2)
        #expect(reads.withLock { $0["huge-budget.mkv"] } == 2)
    }

    @Test(.timeLimit(.minutes(1)))
    func provisionalWaitedTooLongDeliversRealFramesLiveAndHandlesScrollAwayAndPausedDrive() async throws {
        // whole:F2 / scheduler:F2 (changed Decision 3):
        // (a) 1 drive, 3 tiles, read 1 takes 40 s -> tiles 2 & 3 show provisional `.generated(.waitedTooLong)` at 30 s,
        //     stay subscribed, keep foreground priority, and receive real frames live in order; nothing counted as failed.
        // (b) Tile scrolled away before its read finishes gets nothing more and its frame lands in cache.
        // (c) Paused drive: waiting tiles show provisional `.generated(.waitedTooLong)` at wait limit, resume after pause,
        //     and receive their real frames live; nothing counted as failed.
        let root = try ArtworkTestSupport.scratchFolder("drive-picture-provisional-live")
        defer { try? FileManager.default.removeItem(at: root) }
        let start = Date(timeIntervalSince1970: 1_800_000_000)
        let clock = FakeArtworkClock(start)
        let sleeper = ControlledSleeper()
        let frameCache = DriveFrameCache(directory: root.appendingPathComponent("drive-frames", isDirectory: true),
                                         clock: { clock.now() })
        let gate = ControlledGate()
        let nextResult = OSAllocatedUnfairLock(initialState: [String: RemotePosterSampleResult]())
        let ok = RemotePosterSampleResult(outcome: syntheticOutcome(seed: 12), failure: nil, bytesRead: 1024)
        let timedOut = RemotePosterSampleResult(outcome: .none(reason: "timed out", candidates: []), failure: .timedOut, bytesRead: 0)

        // Part (a): 1 drive, 3 tiles, read 1 takes 40 s (queueWaitLimit = 30 s).
        // live:F3: ALL THREE tiles (including running t1) receive provisional `.generated(.waitedTooLong)` at 30 s.
        // live:F2: a competing visible tile `t-later.mkv` (order 5) added at t = 31 s must NOT overtake t2 or t3!
        do {
            let service = LiveDrivePictureService(
                lookup: nil, frameCache: frameCache, meteredMonitor: StaticDriveMeteredPathMonitor(),
                remoteReader: { source, _, _ in
                    let name = source.url.lastPathComponent
                    await gate.enter(key: name, bucket: source.driveID ?? "unknown")
                    defer { gate.exit(bucket: source.driveID ?? "unknown") }
                    return nextResult.withLock { $0[name] } ?? ok
                },
                cachedBytesReader: { _, _ in nil },
                clock: { clock.now() },
                sleep: { try await sleeper.sleep($0) },
                queueWaitLimit: .seconds(30)
            )
            service.apply(DrivePicturePolicy(persistHistory: true, onlineMatching: false))

            let r1 = remoteRequest(driveID: "drive-slow", name: "t1.mkv", order: 1)
            let r2 = remoteRequest(driveID: "drive-slow", name: "t2.mkv", order: 2)
            let r3 = remoteRequest(driveID: "drive-slow", name: "t3.mkv", order: 3)

            var it1 = service.pictureStates(for: r1).makeAsyncIterator()
            #expect(await it1.next() == .loading)
            await gate.waitUntilStarted(key: "t1.mkv")

            var it2 = service.pictureStates(for: r2).makeAsyncIterator()
            var it3 = service.pictureStates(for: r3).makeAsyncIterator()
            #expect(await it2.next() == .loading)
            #expect(await it3.next() == .loading)
            await service.waitForFrameQueuedForTesting(identity: r2.identity)
            await service.waitForFrameQueuedForTesting(identity: r3.identity)
            await sleeper.waitForActiveWaiters(3, matching: .seconds(30))

            // t = 30 s while read 1 is still running (read 1 takes 40 s): ALL THREE tiles (running t1 + queued t2, t3)
            // receive provisional `.generated(.waitedTooLong)` so no tile shimmers longer than 30 s!
            clock.advance(seconds: 30)
            sleeper.fireAll(matching: .seconds(30))
            #expect(await it1.next() == .generated(.waitedTooLong))
            #expect(await it2.next() == .generated(.waitedTooLong))
            #expect(await it3.next() == .generated(.waitedTooLong))
            #expect(service.status.driveReadsTotal == 3, "provisional waitedTooLong keeps foreground batch count")
            #expect(frameCache.failure(for: r1.identity) == nil
                    && frameCache.failure(for: r2.identity) == nil
                    && frameCache.failure(for: r3.identity) == nil)
            #expect(service.cachedState(for: r1.identity) == nil
                    && service.cachedState(for: r2.identity) == nil
                    && service.cachedState(for: r3.identity) == nil)

            // t = 31 s (live:F2): add a lower-priority visible competitor `t-later.mkv` (order 5).
            // Because t2 (order 2) and t3 (order 3) kept foreground priority (requeueGeneration == 0),
            // t2 and t3 MUST start strictly BEFORE `t-later.mkv`!
            clock.advance(seconds: 1)
            let rLater = remoteRequest(driveID: "drive-slow", name: "t-later.mkv", order: 5)
            var itLater = service.pictureStates(for: rLater).makeAsyncIterator()
            #expect(await itLater.next() == .loading)
            await service.waitForFrameQueuedForTesting(identity: rLater.identity)

            // t = 40 s: read 1 finishes -> t1 swaps live to its real frame, then t2, t3, t-later run in strict order!
            clock.advance(seconds: 9)
            gate.release(key: "t1.mkv")
            #expect((await it1.next())?.extractedPicture?.kind == .driveFrame)
            #expect(await it1.next() == nil)

            // Release each subsequent read by arrival count so any priority regression (e.g. `t-later.mkv`
            // overtaking `t2.mkv`) completes and fails immediately on the exact order expectation below.
            await gate.waitUntilStarted(count: 2)
            gate.release(key: gate.started[1])
            await gate.waitUntilStarted(count: 3)
            gate.release(key: gate.started[2])
            await gate.waitUntilStarted(count: 4)
            gate.release(key: gate.started[3])

            #expect((await it2.next())?.extractedPicture?.kind == .driveFrame)
            #expect(await it2.next() == nil)
            #expect((await it3.next())?.extractedPicture?.kind == .driveFrame)
            #expect(await it3.next() == nil)
            #expect((await itLater.next())?.extractedPicture?.kind == .driveFrame)
            #expect(await itLater.next() == nil)

            #expect(gate.started == ["t1.mkv", "t2.mkv", "t3.mkv", "t-later.mkv"],
                    "provisional tiles must keep foreground priority ahead of later lower-priority requests")
            #expect(service.status.driveReadsFinished == 4 && service.status.driveReadsTotal == 4)
            #expect(frameCache.failure(for: r2.identity) == nil && frameCache.failure(for: r3.identity) == nil)
        }

        // Part (b): scroll-away BOTH before the read starts AND during a running read (`hasStartedFrameRead == true`) ->
        // the frame still completes into memory + disk cache and never triggers a duplicate read.
        do {
            let gateB = ControlledGate()
            let sleeperB = ControlledSleeper()
            let service = LiveDrivePictureService(
                lookup: nil, frameCache: frameCache, meteredMonitor: StaticDriveMeteredPathMonitor(),
                remoteReader: { source, _, _ in
                    let name = source.url.lastPathComponent
                    await gateB.enter(key: name, bucket: source.driveID ?? "unknown")
                    defer { gateB.exit(bucket: source.driveID ?? "unknown") }
                    return ok
                },
                cachedBytesReader: { _, _ in nil },
                clock: { clock.now() },
                sleep: { try await sleeperB.sleep($0) },
                queueWaitLimit: .seconds(30)
            )
            service.apply(DrivePicturePolicy(persistHistory: true, onlineMatching: false))

            let r1 = remoteRequest(driveID: "drive-away", name: "a1.mkv", order: 1)
            let rAway = remoteRequest(driveID: "drive-away", name: "away.mkv", order: 2)
            let t1 = Task { await collectStates(service.pictureStates(for: r1)) }
            await gateB.waitUntilStarted(key: "a1.mkv")

            let sawWait = DispatchSemaphore(value: 0)
            let awayObserved = OSAllocatedUnfairLock(initialState: [DrivePictureState]())
            let awayTask = Task {
                for await state in service.pictureStates(for: rAway) {
                    awayObserved.withLock { $0.append(state) }
                    if state == .generated(.waitedTooLong) { sawWait.signal() }
                }
            }
            await service.waitForFrameQueuedForTesting(identity: rAway.identity)
            await sleeperB.waitForActiveWaiters(2, matching: .seconds(30))
            sleeperB.fireAll(matching: .seconds(30))
            let gotWait = await Task.detached(priority: .userInitiated) {
                sawWait.wait(timeout: .now() + .seconds(10)) == .success
            }.value
            #expect(gotWait)

            // (b1) Tile scrolls away before its read starts -> consumer cancelled, read completes into cache later.
            awayTask.cancel()
            await awayTask.value
            await service.drainTerminationsForTesting()
            gateB.release(key: "a1.mkv")
            _ = await t1.value
            await gateB.waitUntilStarted(key: "away.mkv")
            gateB.release(key: "away.mkv")
            for await status in service.statusUpdates() {
                if status.driveReadsFinished == 2 { break }
            }
            #expect(awayObserved.withLock { $0 } == [.loading, .generated(.waitedTooLong)])
            #expect(service.cachedState(for: rAway.identity)?.extractedPicture?.kind == .driveFrame)
            #expect(frameCache.loadFrame(for: rAway.identity, persistHistory: true)?.kind == .driveFrame)

            // (b2) live:F2: tile scrolls away DURING a running read (`hasStartedFrameRead == true`) ->
            // read finishes into both in-memory cache and disk cache without cancelling or re-reading.
            let rRunAway = remoteRequest(driveID: "drive-away-running", name: "running-away.mkv", order: 1)
            let runAwayTask = Task {
                for await _ in service.pictureStates(for: rRunAway) {}
            }
            await gateB.waitUntilStarted(key: "running-away.mkv")
            runAwayTask.cancel()
            await runAwayTask.value
            await service.drainTerminationsForTesting()
            gateB.release(key: "running-away.mkv")
            for await status in service.statusUpdates() {
                if status.driveReadsFinished == 3 { break }
            }
            #expect(service.cachedState(for: rRunAway.identity)?.extractedPicture?.kind == .driveFrame)
            #expect(frameCache.loadFrame(for: rRunAway.identity, persistHistory: true)?.kind == .driveFrame)
            #expect((await collectStates(service.pictureStates(for: rRunAway))).last?.extractedPicture?.kind == .driveFrame)
            #expect(gateB.started.filter { $0 == "running-away.mkv" }.count == 1,
                    "returning tile reuses cached frame from the completed running read with zero second read")
        }

        // Part (c): paused drive (distinct 17 s wait limit vs 30 s pause) -> tiles show generated during pause,
        // resume after pause, and receive real frames live; nothing counted as failed.
        do {
            let gateC = ControlledGate()
            let sleeperC = ControlledSleeper()
            let service = LiveDrivePictureService(
                lookup: nil, frameCache: frameCache, meteredMonitor: StaticDriveMeteredPathMonitor(),
                remoteReader: { source, _, _ in
                    let name = source.url.lastPathComponent
                    await gateC.enter(key: name, bucket: source.driveID ?? "unknown")
                    defer { gateC.exit(bucket: source.driveID ?? "unknown") }
                    return nextResult.withLock { $0[name] } ?? ok
                },
                cachedBytesReader: { _, _ in nil },
                clock: { clock.now() },
                sleep: { try await sleeperC.sleep($0) },
                queueWaitLimit: .seconds(17)
            )
            service.apply(DrivePicturePolicy(persistHistory: true, onlineMatching: false))
            nextResult.withLock { $0["p-timeout.mkv"] = timedOut }

            let p0 = remoteRequest(driveID: "drive-paused", name: "p-timeout.mkv", order: 1)
            let p1 = remoteRequest(driveID: "drive-paused", name: "p-live-1.mkv", order: 2)
            let p2 = remoteRequest(driveID: "drive-paused", name: "p-live-2.mkv", order: 3)

            let t0 = Task { await collectStates(service.pictureStates(for: p0)) }
            await gateC.waitUntilStarted(key: "p-timeout.mkv")
            var it1 = service.pictureStates(for: p1).makeAsyncIterator()
            var it2 = service.pictureStates(for: p2).makeAsyncIterator()
            #expect(await it1.next() == .loading)
            #expect(await it2.next() == .loading)
            await service.waitForFrameQueuedForTesting(identity: p1.identity)
            await service.waitForFrameQueuedForTesting(identity: p2.identity)
            await sleeperC.waitForActiveWaiters(3, matching: .seconds(17))

            // p0 times out -> drive pauses 30 s; wait timers (17 s) stay armed!
            gateC.release(key: "p-timeout.mkv")
            #expect((await t0.value).last == .generated(.failed(.timedOut)))
            await sleeperC.waitForActiveWaiters(1, matching: .seconds(30))
            #expect(service.status.isPausedForSlowDrive("drive-paused"))
            #expect(sleeperC.activeCount(matching: .seconds(17)) == 2)

            // Wait timer fires WHILE drive is still paused -> tiles show provisional generated and stay subscribed!
            clock.advance(seconds: 17)
            sleeperC.fireAll(matching: .seconds(17))
            #expect(await it1.next() == .generated(.waitedTooLong))
            #expect(await it2.next() == .generated(.waitedTooLong))
            #expect(service.status.isPausedForSlowDrive("drive-paused"),
                    "still-subscribed tiles keep slow-drive pause visible on the drive")
            #expect(frameCache.failure(for: p1.identity) == nil && frameCache.failure(for: p2.identity) == nil)

            // Pause ends -> tiles resume in order and receive real frames live!
            clock.advance(seconds: 13)
            sleeperC.fireAll(matching: .seconds(30))
            gateC.releaseAllAndAutoRelease()
            #expect((await it1.next())?.extractedPicture?.kind == .driveFrame)
            #expect(await it1.next() == nil)
            #expect((await it2.next())?.extractedPicture?.kind == .driveFrame)
            #expect(await it2.next() == nil)
            #expect(gateC.started == ["p-timeout.mkv", "p-live-1.mkv", "p-live-2.mkv"])
            #expect(!service.status.isPausedForSlowDrive("drive-paused"))
        }
    }

    @Test(.timeLimit(.minutes(1)))
    func cancellingConsumerWhileDriveIsPausedDropsRequestAndClearsWaitingPauseStatus() async throws {
        // scheduler:F3 (Item 6e) + whole:F3: cancelling a queued tile's consumer while its drive is paused
        // drops it so it never reads after the pause ends, and clears `status.slowDrivePausedUntil[drive]`
        // immediately once no foreground waiters remain.
        let root = try ArtworkTestSupport.scratchFolder("drive-picture-cancel-while-paused")
        defer { try? FileManager.default.removeItem(at: root) }
        let clock = FakeArtworkClock(Date(timeIntervalSince1970: 1_800_000_000))
        let sleeper = ControlledSleeper()
        let frameCache = DriveFrameCache(directory: root.appendingPathComponent("drive-frames", isDirectory: true),
                                         clock: { clock.now() })
        let gate = ControlledGate()
        let firstTimeout = OSAllocatedUnfairLock(initialState: true)

        let service = LiveDrivePictureService(
            lookup: nil, frameCache: frameCache, meteredMonitor: StaticDriveMeteredPathMonitor(),
            remoteReader: { source, _, _ in
                let name = source.url.lastPathComponent
                await gate.enter(key: name, bucket: source.driveID ?? "unknown")
                defer { gate.exit(bucket: source.driveID ?? "unknown") }
                if firstTimeout.withLock({ let was = $0; $0 = false; return was }) {
                    return RemotePosterSampleResult(outcome: .none(reason: "timed out", candidates: []), failure: .timedOut, bytesRead: 0)
                }
                return RemotePosterSampleResult(outcome: syntheticOutcome(seed: 14), failure: nil, bytesRead: 256)
            },
            cachedBytesReader: { _, _ in nil },
            clock: { clock.now() },
            sleep: { try await sleeper.sleep($0) },
            queueWaitLimit: .seconds(17)
        )
        service.apply(DrivePicturePolicy(persistHistory: true, onlineMatching: false))

        let r1 = remoteRequest(driveID: "drive-a", name: "c1.mkv", order: 1)
        let r2 = remoteRequest(driveID: "drive-a", name: "c2-drop.mkv", order: 2)
        let t1 = Task { await collectStates(service.pictureStates(for: r1)) }
        await gate.waitUntilStarted(key: "c1.mkv")

        let t2 = Task { await collectStates(service.pictureStates(for: r2)) }
        await service.waitForFrameQueuedForTesting(identity: r2.identity)

        // c1 times out -> drive-a pauses 30 s and status reports drive-a paused because c2 is waiting.
        gate.release(key: "c1.mkv")
        #expect((await t1.value).last == .generated(.failed(.timedOut)))
        await sleeper.waitForActiveWaiters(1, matching: .seconds(30))
        #expect(service.status.isPausedForSlowDrive("drive-a"))

        // Cancel c2's consumer before its 17 s wait timer fires -> dropped immediately, status pause clears!
        t2.cancel()
        _ = await t2.value
        for await status in service.statusUpdates() {
            if !status.isPausedForSlowDrive("drive-a") { break }
        }
        #expect(!service.status.isPausedForSlowDrive("drive-a"),
                "cancelling last waiting tile must clear slow-drive pause from status immediately")
        #expect(service.pausedUntilForTesting(driveID: "drive-a") != nil,
                "underlying drive pause remains active even when status hides it with zero waiters")

        // Expire the 30 s pause and run a fresh tile c3 on drive-a -> c3 reads, c2 NEVER reads!
        clock.advance(seconds: 30)
        sleeper.fireAll(matching: .seconds(30))
        await sleeper.waitForExactActiveCount(0, matching: .seconds(30))
        gate.releaseAllAndAutoRelease()

        let r3 = remoteRequest(driveID: "drive-a", name: "c3-after.mkv", order: 3)
        #expect((await collectStates(service.pictureStates(for: r3))).last?.extractedPicture?.kind == .driveFrame)
        #expect(gate.started == ["c1.mkv", "c3-after.mkv"], "cancelled tile must never start after pause ends")
    }

    @Test(.timeLimit(.minutes(1)))
    func legacyDiskTimedOutRowForRemoteIsIgnoredAndRemovedWhileNoDataIsHonored() async throws {
        // scheduler:F1: upgraded 0.5.0 users can have 24 h remote `.timedOut` rows in `drive-frames/index.json`.
        // When met, `LiveDrivePictureService` must ignore and remove them (reading cleanly), while still
        // honoring persisted `.noData` rows with zero reads.
        let root = try ArtworkTestSupport.scratchFolder("drive-picture-legacy-timedout-disk")
        defer { try? FileManager.default.removeItem(at: root) }
        let clock = FakeArtworkClock(Date(timeIntervalSince1970: 1_800_000_000))
        let cacheDir = root.appendingPathComponent("drive-frames", isDirectory: true)
        let frameCache = DriveFrameCache(directory: cacheDir, clock: { clock.now() })

        let timedOutReq = remoteRequest(driveID: "drive-a", name: "legacy-timeout.mkv", order: 1)
        let noDataReq = remoteRequest(driveID: "drive-a", name: "legacy-nodata.mkv", order: 2)

        // Seed 0.5.0-style persisted failure rows directly in DriveFrameCache and flush to disk.
        frameCache.recordFailure(.timedOut, for: timedOutReq.identity, persistHistory: true)
        frameCache.recordFailure(.noData, for: noDataReq.identity, persistHistory: true)
        frameCache.flush()
        #expect(frameCache.failure(for: timedOutReq.identity) == .timedOut)
        #expect(frameCache.failure(for: noDataReq.identity) == .noData)

        let reads = OSAllocatedUnfairLock(initialState: [String]())
        let service = LiveDrivePictureService(
            lookup: nil, frameCache: frameCache, meteredMonitor: StaticDriveMeteredPathMonitor(),
            remoteReader: { source, _, _ in
                reads.withLock { $0.append(source.url.lastPathComponent) }
                return RemotePosterSampleResult(outcome: syntheticOutcome(seed: 19), failure: nil, bytesRead: 512)
            },
            cachedBytesReader: { _, _ in nil },
            clock: { clock.now() }
        )
        service.apply(DrivePicturePolicy(persistHistory: true, onlineMatching: false))

        // Remote `.timedOut` disk row is ignored -> reads cleanly and removes the legacy row!
        let toStates = await collectStates(service.pictureStates(for: timedOutReq))
        #expect(toStates.last?.extractedPicture?.kind == .driveFrame)
        #expect(reads.withLock { $0 } == ["legacy-timeout.mkv"])
        #expect(frameCache.failureEntry(for: timedOutReq.identity) == nil,
                "legacy remote .timedOut row must be removed from index when encountered")
        // Verify on-disk index.json also no longer contains the legacy timedOut key.
        let diskData = try Data(contentsOf: frameCache.indexURL)
        let diskIndex = try JSONDecoder().decode(DriveFrameCache.Index.self, from: diskData)
        #expect(diskIndex.failures[timedOutReq.identity.cacheKey] == nil)

        // Remote `.noData` disk row is STILL honored with zero remote reads!
        let ndStates = await collectStates(service.pictureStates(for: noDataReq))
        #expect(ndStates.last == .noData)
        #expect(reads.withLock { $0 } == ["legacy-timeout.mkv"])
        #expect(frameCache.failure(for: noDataReq.identity) == .noData)
    }

    @Test(.timeLimit(.minutes(1)))
    func sharedProcessCoordinatorEnforcesOneSlotAndSharedBackoffAcrossTwoServices() async throws {
        // whole:F7: two LiveDrivePictureService instances (e.g., two windows) sharing one
        // RemoteDrivePictureCoordinator enforce 1 active read per drive across both services and share
        // per-drive backoff; endSession does not reset backoff, while readAgain and clearHistory do.
        let root = try ArtworkTestSupport.scratchFolder("drive-picture-shared-coordinator")
        defer { try? FileManager.default.removeItem(at: root) }
        let clock = FakeArtworkClock(Date(timeIntervalSince1970: 1_800_000_000))
        let sleeper = ControlledSleeper()
        let frameCache = DriveFrameCache(directory: root.appendingPathComponent("drive-frames", isDirectory: true),
                                         clock: { clock.now() })
        let coordinator = RemoteDrivePictureCoordinator(clock: { clock.now() }, sleep: { try await sleeper.sleep($0) })
        let gate = ControlledGate()
        let nextOutcome = OSAllocatedUnfairLock(initialState: [String: RemotePosterSampleResult]())
        let ok = RemotePosterSampleResult(outcome: syntheticOutcome(seed: 21), failure: nil, bytesRead: 256)
        let timedOut = RemotePosterSampleResult(outcome: .none(reason: "timed out", candidates: []), failure: .timedOut, bytesRead: 0)

        func makeWindowService() -> LiveDrivePictureService {
            let svc = LiveDrivePictureService(
                lookup: nil, frameCache: frameCache, driveCoordinator: coordinator,
                meteredMonitor: StaticDriveMeteredPathMonitor(),
                remoteReader: { source, _, _ in
                    let name = source.url.lastPathComponent
                    await gate.enter(key: name, bucket: source.driveID ?? "unknown")
                    defer { gate.exit(bucket: source.driveID ?? "unknown") }
                    return nextOutcome.withLock { $0[name] } ?? ok
                },
                cachedBytesReader: { _, _ in nil },
                clock: { clock.now() },
                sleep: { try await sleeper.sleep($0) },
                queueWaitLimit: .seconds(17)
            )
            svc.apply(DrivePicturePolicy(persistHistory: true, onlineMatching: false))
            return svc
        }

        let win1 = makeWindowService()
        let win2 = makeWindowService()

        // 1. Window 1 starts reading on drive-a; Window 2 queues on drive-a -> strictly 1 active read across both!
        nextOutcome.withLock { $0["w1-timeout.mkv"] = timedOut }
        let req1 = remoteRequest(driveID: "drive-a", name: "w1-timeout.mkv", order: 1)
        let req2 = remoteRequest(driveID: "drive-a", name: "w2-wait.mkv", order: 1)
        let t1 = Task { await collectStates(win1.pictureStates(for: req1)) }
        await gate.waitUntilStarted(key: "w1-timeout.mkv")

        let t2 = Task { await collectStates(win2.pictureStates(for: req2)) }
        await win2.waitForFrameQueuedForTesting(identity: req2.identity)

        // Settle via drive-b on Window 2 to confirm w2-wait did not start while Window 1 holds drive-a.
        let reqB = remoteRequest(driveID: "drive-b", name: "w2-b.mkv", order: 2)
        let tB = Task { await collectStates(win2.pictureStates(for: reqB)) }
        await gate.waitUntilStarted(key: "w2-b.mkv")
        gate.release(key: "w2-b.mkv")
        #expect((await tB.value).last?.extractedPicture?.kind == .driveFrame)
        #expect(!gate.started.contains("w2-wait.mkv"), "Window 2 must respect Window 1's active slot on drive-a")
        #expect(gate.peakByBucket["drive-a", default: 0] == 1)

        // 2. Window 1's read times out -> drive-a pauses 30 s across BOTH windows;
        //    Window 2 (which has w2-wait queued) shows paused, Window 1 (no waiter) does not!
        gate.release(key: "w1-timeout.mkv")
        #expect((await t1.value).last == .generated(.failed(.timedOut)))
        await sleeper.waitForActiveWaiters(1, matching: .seconds(30))
        for await status in win2.statusUpdates() {
            if status.isPausedForSlowDrive("drive-a") { break }
        }
        #expect(win2.status.slowDrivePausedUntil(forDriveID: "drive-a") == clock.now().addingTimeInterval(30))
        #expect(!win1.status.isPausedForSlowDrive("drive-a"))

        // Window 1 ending its session must NOT clear Window 2's shared pause!
        win1.endSession()
        #expect(win2.status.isPausedForSlowDrive("drive-a"))
        #expect(sleeper.activeCount(matching: .seconds(30)) == 1)

        // 3. Clearing history (`frameCache.clear()`) resets the shared coordinator and immediately resumes Window 2!
        frameCache.clear()
        await sleeper.waitForExactActiveCount(0, matching: .seconds(30))
        await gate.waitUntilStarted(key: "w2-wait.mkv")
        gate.release(key: "w2-wait.mkv")
        #expect((await t2.value).last?.extractedPicture?.kind == .driveFrame)
        #expect(!win2.status.isPausedForSlowDrive("drive-a"))
        #expect(gate.peakByBucket["drive-a", default: 0] == 1)
    }

    @Test(.timeLimit(.minutes(1)))
    func liveServiceForwardsListingFileSizeToRemoteFrameReader() async throws {
        let root = try ArtworkTestSupport.scratchFolder("drive-picture-file-size")
        defer { try? FileManager.default.removeItem(at: root) }
        let frameCache = DriveFrameCache(directory: root.appendingPathComponent("drive-frames", isDirectory: true))
        let observedSizes = OSAllocatedUnfairLock(initialState: [String: Int64?]())

        let service = LiveDrivePictureService(
            lookup: nil, frameCache: frameCache, meteredMonitor: StaticDriveMeteredPathMonitor(),
            sizedRemoteReader: { source, fileSize, _, _ in
                observedSizes.withLock { $0[source.url.lastPathComponent] = fileSize }
                return RemotePosterSampleResult(outcome: syntheticOutcome(seed: 3), failure: nil, bytesRead: 256)
            },
            cachedBytesReader: { _, _ in nil }
        )
        service.apply(DrivePicturePolicy(persistHistory: true, onlineMatching: false))

        let small = remoteRequest(driveID: "drive-a", name: "900mb.mkv", size: 900_000_000)
        let large = remoteRequest(driveID: "drive-a", name: "1.5gib.mkv", size: 1_610_612_736)
        let unknown = remoteRequest(driveID: "drive-a", name: "unknown.mkv", size: nil)

        for req in [small, large, unknown] {
            #expect((await collectStates(service.pictureStates(for: req))).last?.extractedPicture?.kind == .driveFrame)
        }
        let captured = observedSizes.withLock { $0 }
        #expect(captured["900mb.mkv"] == .some(900_000_000))
        #expect(captured["1.5gib.mkv"] == .some(1_610_612_736))
        #expect(captured["unknown.mkv"] == .some(nil))
    }

    @Test(.timeLimit(.minutes(1)))
    func cachedBytesReadsReceiveTenSecondDeadlineWhileRemoteReadsReceiveFortyFiveSeconds() async throws {
        // reads:F2 / whole:F5: verifies through `LiveDrivePictureService`'s real `remoteCache` wiring
        // (without `customCachedBytesReader`) that cached-bytes sampling receives `defaultCachedBytesDeadline` (10 s)
        // while remote drive reads receive `defaultRemoteDeadline` (45 s).
        let root = try ArtworkTestSupport.scratchFolder("drive-picture-cached-deadline-10s")
        defer { try? FileManager.default.removeItem(at: root) }

        let payload = Data(repeating: 0x5A, count: 64 * 1024)
        let origin = try SimpleRangeOrigin(data: payload, etag: "\"v1-deadline\"")
        defer { origin.stop() }
        let originURL = try await origin.start()

        let cacheRoot = root.appendingPathComponent("RemoteBytes", isDirectory: true)
        let driveID = "webdav-deadline"
        let cachedURL = URL(string: "https://drive.example/dav/Movies/cached.mkv")!
        let uncachedURL = URL(string: "https://drive.example/dav/Movies/uncached.mkv")!

        let remoteCache = RemoteMediaCache(root: cacheRoot, capacity: 1 << 23, blockSize: 16 * 1024,
                                           minimumFreeSpace: 1024, freeSpace: { _ in 1 << 30 }, clock: { 0 })
        let playbackIdentity = try #require(RemoteCacheRouting.driveIdentity(
            driveID: driveID, stable: cachedURL,
            version: RemoteDriveVersion(size: Int64(payload.count), etag: "\"v1-deadline\"", modified: nil)
        ))
        let desc = RemoteCacheDescriptor(identity: playbackIdentity, upstream: .init(url: originURL),
                                         contentType: "video/x-matroska", fileExtension: "mkv")
        let routeURL = try #require(await remoteCache.localURL(for: desc))
        let (fetched, _) = try await URLSession(configuration: .ephemeral).data(from: routeURL)
        #expect(fetched.count == payload.count)
        await remoteCache.release(routeURL)

        let capturedCachedDeadline = OSAllocatedUnfairLock<Duration?>(initialState: nil)
        let capturedRemoteDeadline = OSAllocatedUnfairLock<Duration?>(initialState: nil)
        let frameCache = DriveFrameCache(directory: root.appendingPathComponent("drive-frames", isDirectory: true))
        let service = LiveDrivePictureService(
            lookup: nil, frameCache: frameCache, remoteCache: remoteCache,
            meteredMonitor: StaticDriveMeteredPathMonitor(),
            remoteReader: { _, _, deadline in
                capturedRemoteDeadline.withLock { $0 = deadline }
                return RemotePosterSampleResult(outcome: syntheticOutcome(seed: 10), failure: nil, bytesRead: 256)
            },
            cachedBytesSampler: { _, _, _, _, _, deadline in
                capturedCachedDeadline.withLock { $0 = deadline }
                return syntheticOutcome(seed: 11)
            }
        )
        service.apply(DrivePicturePolicy(persistHistory: true, onlineMatching: false))

        let cachedID = DriveFileIdentity(source: .remote(driveID: driveID), libraryPath: cachedURL.absoluteString,
                                         size: Int64(payload.count), modified: nil, etag: "\"v1-deadline\"")
        let cachedReq = DrivePictureRequest(identity: cachedID, source: MediaSource(url: cachedURL, kind: .url), order: 1)
        let cachedStates = await collectStates(service.pictureStates(for: cachedReq))
        #expect(cachedStates.last?.extractedPicture?.kind == .cachedBytesFrame)

        let uncachedID = DriveFileIdentity(source: .remote(driveID: driveID), libraryPath: uncachedURL.absoluteString,
                                           size: Int64(payload.count), modified: nil)
        let uncachedReq = DrivePictureRequest(identity: uncachedID, source: MediaSource(url: uncachedURL, kind: .url), order: 2)
        let uncachedStates = await collectStates(service.pictureStates(for: uncachedReq))
        #expect(uncachedStates.last?.extractedPicture?.kind == .driveFrame)

        #expect(capturedCachedDeadline.withLock { $0 } == .seconds(10),
                "cached-bytes reads must receive 10 s deadline, not 45 s")
        #expect(capturedRemoteDeadline.withLock { $0 } == .seconds(45),
                "remote drive reads must keep 45 s deadline")
    }

    @Test(.timeLimit(.minutes(1)))
    func clockExpiredPauseClearedBySiblingPumpWakesWaitingService() async throws {
        // live:F1: two services A and B share one RemoteDrivePictureCoordinator.
        // Drive D pauses in B while B still has a waiting tile. The clock passes the pause end BEFORE
        // the sleep task fires, and A pumps for an unrelated drive E. A's cleanup cancels the stale timer
        // AND notifies B so B immediately starts its queued read and clears its slow-drive pause status.
        let root = try ArtworkTestSupport.scratchFolder("drive-picture-clock-expired-sibling")
        defer { try? FileManager.default.removeItem(at: root) }
        let clock = FakeArtworkClock(Date(timeIntervalSince1970: 1_800_000_000))
        let sleeper = ControlledSleeper()
        let frameCache = DriveFrameCache(directory: root.appendingPathComponent("drive-frames", isDirectory: true),
                                         clock: { clock.now() })
        let coordinator = RemoteDrivePictureCoordinator(clock: { clock.now() }, sleep: { try await sleeper.sleep($0) })
        let gate = ControlledGate()
        let nextOutcome = OSAllocatedUnfairLock(initialState: [String: RemotePosterSampleResult]())
        let ok = RemotePosterSampleResult(outcome: syntheticOutcome(seed: 22), failure: nil, bytesRead: 256)
        let timedOut = RemotePosterSampleResult(outcome: .none(reason: "timed out", candidates: []), failure: .timedOut, bytesRead: 0)

        func makeService() -> LiveDrivePictureService {
            let svc = LiveDrivePictureService(
                lookup: nil, frameCache: frameCache, driveCoordinator: coordinator,
                meteredMonitor: StaticDriveMeteredPathMonitor(),
                remoteReader: { source, _, _ in
                    let name = source.url.lastPathComponent
                    await gate.enter(key: name, bucket: source.driveID ?? "unknown")
                    defer { gate.exit(bucket: source.driveID ?? "unknown") }
                    return nextOutcome.withLock { $0[name] } ?? ok
                },
                cachedBytesReader: { _, _ in nil },
                clock: { clock.now() },
                sleep: { try await sleeper.sleep($0) },
                queueWaitLimit: .seconds(17)
            )
            svc.apply(DrivePicturePolicy(persistHistory: true, onlineMatching: false))
            return svc
        }

        let winA = makeService()
        let winB = makeService()

        nextOutcome.withLock { $0["b1-timeout.mkv"] = timedOut }
        let reqB1 = remoteRequest(driveID: "drive-d", name: "b1-timeout.mkv", order: 1)
        let reqB2 = remoteRequest(driveID: "drive-d", name: "b2-wait.mkv", order: 2)
        let taskB1 = Task { await collectStates(winB.pictureStates(for: reqB1)) }
        await gate.waitUntilStarted(key: "b1-timeout.mkv")
        let taskB2 = Task { await collectStates(winB.pictureStates(for: reqB2)) }
        await winB.waitForFrameQueuedForTesting(identity: reqB2.identity)

        gate.release(key: "b1-timeout.mkv")
        #expect((await taskB1.value).last == .generated(.failed(.timedOut)))
        await sleeper.waitForActiveWaiters(1, matching: .seconds(30))
        #expect(winB.status.isPausedForSlowDrive("drive-d"))

        // Advance the clock past the 30 s pause end WITHOUT firing the 30 s pause sleep task!
        clock.advance(seconds: 30)

        // Now winA pumps for an unrelated drive-e -> winA cleans up drive-d's clock-expired pause,
        // cancels the stale timer, and notifies winB so winB wakes and starts b2-wait.mkv immediately!
        let reqA = remoteRequest(driveID: "drive-e", name: "a-unrelated.mkv", order: 1)
        let taskA = Task { await collectStates(winA.pictureStates(for: reqA)) }
        await gate.waitUntilStarted(key: "a-unrelated.mkv")
        gate.release(key: "a-unrelated.mkv")
        #expect((await taskA.value).last?.extractedPicture?.kind == .driveFrame)

        await sleeper.waitForExactActiveCount(0, matching: .seconds(30))
        await gate.waitUntilStarted(key: "b2-wait.mkv")
        #expect(!winB.status.isPausedForSlowDrive("drive-d"),
                "winB's pause status must clear once winA notifies it of the clock-expired pause")
        gate.release(key: "b2-wait.mkv")
        #expect((await taskB2.value).last?.extractedPicture?.kind == .driveFrame)
    }

    @Test(.timeLimit(.minutes(1)))
    func resubscribingPastWaitYieldsGeneratedFirstWithNoLoadingFlicker() async throws {
        // live:F4 + live:F3: returning to an entry that already passed the 30 s wait (whether queued in background
        // or still running its own frame read) must emit `.generated(.waitedTooLong)` as the FIRST state, never `.loading`.
        let root = try ArtworkTestSupport.scratchFolder("drive-picture-resubscribe-no-flicker")
        defer { try? FileManager.default.removeItem(at: root) }
        let sleeper = ControlledSleeper()
        let gate = ControlledGate()
        let frameCache = DriveFrameCache(directory: root.appendingPathComponent("drive-frames", isDirectory: true))
        let service = LiveDrivePictureService(
            lookup: nil, frameCache: frameCache, meteredMonitor: StaticDriveMeteredPathMonitor(),
            remoteReader: { source, _, _ in
                let name = source.url.lastPathComponent
                await gate.enter(key: name, bucket: source.driveID ?? "unknown")
                defer { gate.exit(bucket: source.driveID ?? "unknown") }
                return RemotePosterSampleResult(outcome: syntheticOutcome(seed: 23), failure: nil, bytesRead: 256)
            },
            cachedBytesReader: { _, _ in nil },
            sleep: { try await sleeper.sleep($0) },
            queueWaitLimit: .seconds(30)
        )
        service.apply(DrivePicturePolicy(persistHistory: true, onlineMatching: false))

        let r1 = remoteRequest(driveID: "drive-a", name: "run-slow.mkv", order: 1)
        let r2 = remoteRequest(driveID: "drive-a", name: "queued-slow.mkv", order: 2)

        var firstIt1 = service.pictureStates(for: r1).makeAsyncIterator()
        #expect(await firstIt1.next() == .loading)
        await gate.waitUntilStarted(key: "run-slow.mkv")

        let qSawWait = DispatchSemaphore(value: 0)
        let firstTask2 = Task {
            for await next in service.pictureStates(for: r2) {
                if next == .generated(.waitedTooLong) { qSawWait.signal() }
            }
        }
        await service.waitForFrameQueuedForTesting(identity: r2.identity)
        await sleeper.waitForActiveWaiters(2, matching: .seconds(30))
        sleeper.fireAll(matching: .seconds(30))

        #expect(await firstIt1.next() == .generated(.waitedTooLong))
        let gotWait2 = await Task.detached(priority: .userInitiated) {
            qSawWait.wait(timeout: .now() + .seconds(10)) == .success
        }.value
        #expect(gotWait2)

        // Scroll r2 away (moves to background requeue) and re-subscribe BEFORE r1 finishes:
        // FIRST state on the new stream must be `.generated(.waitedTooLong)`, NEVER `.loading`!
        firstTask2.cancel()
        await firstTask2.value
        for await status in service.statusUpdates() {
            if status.driveReadsTotal == 1 { break }
        }

        var returnIt2 = service.pictureStates(for: r2).makeAsyncIterator()
        #expect(await returnIt2.next() == .generated(.waitedTooLong),
                "re-subscribing to a queued entry past 30 s must start with .generated(.waitedTooLong), not .loading")

        // Also re-subscribe to the still-running entry r1 past 30 s: FIRST state must be `.generated(.waitedTooLong)`!
        var returnIt1 = service.pictureStates(for: r1).makeAsyncIterator()
        #expect(await returnIt1.next() == .generated(.waitedTooLong),
                "re-subscribing to a running entry past 30 s must start with .generated(.waitedTooLong), not .loading")

        gate.releaseAllAndAutoRelease()
        #expect((await firstIt1.next())?.extractedPicture?.kind == .driveFrame)
        #expect((await returnIt1.next())?.extractedPicture?.kind == .driveFrame)
        #expect(await returnIt1.next() == nil)
        #expect((await returnIt2.next())?.extractedPicture?.kind == .driveFrame)
        #expect(await returnIt2.next() == nil)
    }

    @Test(.timeLimit(.minutes(1)))
    func backoffAgesOutAfterTenMinutesAndSettingsAndHistoryResetsWorkWithNoBrowserOpen() async throws {
        // live:F5:
        // (1) Backoff ages out back to 30 s when more than 10 minutes pass after the last pause ended
        //     (while a timeout within 10 minutes still escalates); two distinct driveIDs on the same host
        //     are tracked separately.
        // (2) Toggling a drive's switch in Settings (`FlayerPreferencesStore`) resets its backoff on the
        //     coordinator even when NO drive browser / `LiveDrivePictureService` is currently open.
        // (3) `DriveFrameCache.clear(in:driveCoordinator:)` and `DriveFrameCache.removeSource(_:in:driveCoordinator:)`
        //     reset backoff on the coordinator even when NO drive browser is currently open.
        let root = try ArtworkTestSupport.scratchFolder("drive-picture-backoff-ageout-and-settings")
        defer { try? FileManager.default.removeItem(at: root) }
        let clock = FakeArtworkClock(Date(timeIntervalSince1970: 1_800_000_000))
        let sleeper = ControlledSleeper()
        let dirs = ArtworkDirectories(cache: root.appendingPathComponent("cache", isDirectory: true),
                                      userImages: root.appendingPathComponent("user", isDirectory: true))
        let frameCache = DriveFrameCache(directories: dirs, clock: { clock.now() })
        let coordinator = RemoteDrivePictureCoordinator(clock: { clock.now() }, sleep: { try await sleeper.sleep($0) })
        let timedOut = RemotePosterSampleResult(outcome: .none(reason: "timed out", candidates: []), failure: .timedOut, bytesRead: 0)
        let ok = RemotePosterSampleResult(outcome: syntheticOutcome(seed: 24), failure: nil, bytesRead: 256)

        func makeService(shouldTimeOut: @escaping @Sendable (MediaSource) -> Bool = { _ in true }) -> LiveDrivePictureService {
            let svc = LiveDrivePictureService(
                lookup: nil, frameCache: frameCache, driveCoordinator: coordinator,
                meteredMonitor: StaticDriveMeteredPathMonitor(),
                remoteReader: { source, _, _ in shouldTimeOut(source) ? timedOut : ok },
                cachedBytesReader: { _, _ in nil },
                clock: { clock.now() },
                sleep: { try await sleeper.sleep($0) },
                queueWaitLimit: .seconds(17)
            )
            svc.apply(DrivePicturePolicy(persistHistory: true, onlineMatching: false))
            return svc
        }

        // (1) Idle age-out (> 10 min) vs escalation (<= 10 min), plus distinct driveIDs on the same host.
        do {
            let service = makeService { $0.driveID == "same-host-acct-1" }
            var src1 = MediaSource(url: URL(string: "https://same-host.example/dav/a1.mkv")!, kind: .url)
            src1.driveID = "same-host-acct-1"
            var src2 = MediaSource(url: URL(string: "https://same-host.example/dav/a2.mkv")!, kind: .url)
            src2.driveID = "same-host-acct-2"
            let reqAcct1 = DrivePictureRequest(
                identity: DriveFileIdentity(source: .remote(driveID: "same-host-acct-1"), libraryPath: "/a1.mkv", size: 100, modified: nil),
                source: src1
            )
            let reqAcct2 = DrivePictureRequest(
                identity: DriveFileIdentity(source: .remote(driveID: "same-host-acct-2"), libraryPath: "/a2.mkv", size: 100, modified: nil),
                source: src2
            )

            // Timeout #1 on account 1 -> pauses 30 s; account 2 on the same host is completely unaffected!
            #expect((await collectStates(service.pictureStates(for: reqAcct1))).last == .generated(.failed(.timedOut)))
            #expect(coordinator.pausedUntil(forDriveID: "same-host-acct-1", at: clock.now()) == clock.now().addingTimeInterval(30))
            #expect(coordinator.pausedUntil(forDriveID: "same-host-acct-2", at: clock.now()) == nil)
            #expect((await collectStates(service.pictureStates(for: reqAcct2))).last?.extractedPicture?.kind == .driveFrame)

            await sleeper.waitForActiveWaiters(1, matching: .seconds(30))
            clock.advance(seconds: 30)
            sleeper.fireAll(matching: .seconds(30))
            await sleeper.waitForExactActiveCount(0, matching: .seconds(30))

            // 599 s after pause ended (<= 10 min) -> timeout #2 STILL escalates to 60 s!
            clock.advance(seconds: 599)
            let req2 = remoteRequest(driveID: "same-host-acct-1", name: "within-10m.mkv")
            #expect((await collectStates(service.pictureStates(for: req2))).last == .generated(.failed(.timedOut)))
            #expect(coordinator.pausedUntil(forDriveID: "same-host-acct-1", at: clock.now()) == clock.now().addingTimeInterval(60),
                    "timeout within 10 min of last pause end must still escalate to 60 s")
            await sleeper.waitForActiveWaiters(1, matching: .seconds(60))
            clock.advance(seconds: 60)
            sleeper.fireAll(matching: .seconds(60))
            await sleeper.waitForExactActiveCount(0, matching: .seconds(60))

            // 601 s after pause ended (> 10 min) -> series ages out and timeout #3 pauses for 30 s (NOT 120 s)!
            clock.advance(seconds: 601)
            let req3 = remoteRequest(driveID: "same-host-acct-1", name: "after-10m.mkv")
            #expect((await collectStates(service.pictureStates(for: req3))).last == .generated(.failed(.timedOut)))
            #expect(coordinator.pausedUntil(forDriveID: "same-host-acct-1", at: clock.now()) == clock.now().addingTimeInterval(30),
                    "backoff series must age out back to 30 s after >10 min idle")
            await sleeper.waitForActiveWaiters(1, matching: .seconds(30))
            clock.advance(seconds: 30)
            sleeper.fireAll(matching: .seconds(30))
            await sleeper.waitForExactActiveCount(0, matching: .seconds(30))
            service.endSession()
        }

        // Helper: escalate a drive to 60 s pause in a temporary service, then destroy the service (no browser open).
        func escalateTo60SecondsAndCloseBrowser(driveID: String) async {
            let svc = makeService()
            _ = await collectStates(svc.pictureStates(for: remoteRequest(driveID: driveID, name: "esc-1.mkv")))
            #expect(coordinator.pausedUntil(forDriveID: driveID, at: clock.now()) == clock.now().addingTimeInterval(30))
            await sleeper.waitForActiveWaiters(1, matching: .seconds(30))
            clock.advance(seconds: 30)
            sleeper.fireAll(matching: .seconds(30))
            await sleeper.waitForExactActiveCount(0, matching: .seconds(30))

            _ = await collectStates(svc.pictureStates(for: remoteRequest(driveID: driveID, name: "esc-2.mkv")))
            #expect(coordinator.pausedUntil(forDriveID: driveID, at: clock.now()) == clock.now().addingTimeInterval(60))
            await sleeper.waitForActiveWaiters(1, matching: .seconds(60))
            svc.endSession()
        }

        // (2) Settings switch toggle with NO drive browser open resets the coordinator!
        await escalateTo60SecondsAndCloseBrowser(driveID: "drive-settings")
        let prefsURL = root.appendingPathComponent("prefs.json")
        await MainActor.run {
            let store = FlayerPreferencesStore(fileURL: prefsURL)
            store.drivePictureCoordinator = coordinator
            store.value.driveFrameReading["drive-settings"] = false
            store.value.driveFrameReading["drive-settings"] = true
        }
        await sleeper.waitForExactActiveCount(0, matching: .seconds(60))
        #expect(coordinator.pausedUntil(forDriveID: "drive-settings", at: clock.now()) == nil)
        do {
            let freshService = makeService()
            _ = await collectStates(freshService.pictureStates(for: remoteRequest(driveID: "drive-settings", name: "post-settings.mkv")))
            #expect(coordinator.pausedUntil(forDriveID: "drive-settings", at: clock.now()) == clock.now().addingTimeInterval(30),
                    "Settings drive switch toggle with no browser open must reset backoff back to 30 s")
            await sleeper.waitForActiveWaiters(1, matching: .seconds(30))
            freshService.endSession()
        }

        // (3a) Clearing history (`DriveFrameCache.clear(in:driveCoordinator:)`) with NO browser open resets backoff!
        await escalateTo60SecondsAndCloseBrowser(driveID: "drive-clear")
        DriveFrameCache.clear(in: dirs, driveCoordinator: coordinator)
        await sleeper.waitForExactActiveCount(0, matching: .seconds(60))
        #expect(coordinator.pausedUntil(forDriveID: "drive-clear", at: clock.now()) == nil)
        do {
            let freshService = makeService()
            _ = await collectStates(freshService.pictureStates(for: remoteRequest(driveID: "drive-clear", name: "post-clear.mkv")))
            #expect(coordinator.pausedUntil(forDriveID: "drive-clear", at: clock.now()) == clock.now().addingTimeInterval(30),
                    "clearing history with no browser open must reset backoff back to 30 s")
            await sleeper.waitForActiveWaiters(1, matching: .seconds(30))
            freshService.endSession()
        }

        // (3b) Removing a drive source (`DriveFrameCache.removeSource(_:in:driveCoordinator:)`) with NO browser open resets backoff!
        await escalateTo60SecondsAndCloseBrowser(driveID: "drive-rm")
        DriveFrameCache.removeSource(.remote(driveID: "drive-rm"), in: dirs, driveCoordinator: coordinator)
        await sleeper.waitForExactActiveCount(0, matching: .seconds(60))
        #expect(coordinator.pausedUntil(forDriveID: "drive-rm", at: clock.now()) == nil)
        do {
            let freshService = makeService()
            _ = await collectStates(freshService.pictureStates(for: remoteRequest(driveID: "drive-rm", name: "post-rm.mkv")))
            #expect(coordinator.pausedUntil(forDriveID: "drive-rm", at: clock.now()) == clock.now().addingTimeInterval(30),
                    "removing a drive with no browser open must reset backoff back to 30 s")
            await sleeper.waitForActiveWaiters(1, matching: .seconds(30))
            freshService.endSession()
        }
    }

    // MARK: 7. T25: Per-folder failure counts, remembered failures, and readAgain

    @Test(.timeLimit(.minutes(1)))
    func readFailuresCountTimedOutNoDataBudgetAndOtherWithoutCountingMeteredOrAudioAndResetOnEndSession() async throws {
        let root = try ArtworkTestSupport.scratchFolder("drive-picture-read-failures")
        defer { try? FileManager.default.removeItem(at: root) }
        let clock = FakeArtworkClock(Date(timeIntervalSince1970: 1_800_000_000))
        let sleeper = ControlledSleeper()
        let frameCache = DriveFrameCache(directory: root.appendingPathComponent("drive-frames", isDirectory: true),
                                         clock: { clock.now() })
        let monitor = StaticDriveMeteredPathMonitor(isMetered: false)

        let service = LiveDrivePictureService(
            lookup: nil, frameCache: frameCache, meteredMonitor: monitor,
            remoteReader: { source, _, _ in
                switch source.url.lastPathComponent {
                case "timeout.mkv":
                    return RemotePosterSampleResult(outcome: .none(reason: "timed out", candidates: []), failure: .timedOut, bytesRead: 1_024)
                case "nodata.mkv":
                    return RemotePosterSampleResult(outcome: .none(reason: "no data", candidates: []), failure: .noData, bytesRead: 0)
                case "budget.mkv":
                    return RemotePosterSampleResult(outcome: .none(reason: "budget exhausted", candidates: []), failure: .budgetExhausted, bytesRead: 12_000_000)
                case "notvideo.mkv":
                    return RemotePosterSampleResult(outcome: .none(reason: "not a video", candidates: []), failure: .notVideo, bytesRead: 512)
                case "unavail.mkv":
                    return RemotePosterSampleResult(outcome: .none(reason: "unavailable", candidates: []), failure: .unavailable, bytesRead: 256)
                case "metered-read.mkv":
                    return RemotePosterSampleResult(outcome: .none(reason: "metered", candidates: []), failure: .metered, bytesRead: 0)
                default:
                    return RemotePosterSampleResult(outcome: syntheticOutcome(seed: 3), failure: nil, bytesRead: 2_048)
                }
            },
            cachedBytesReader: { _, _ in nil },
            clock: { clock.now() },
            sleep: { try await sleeper.sleep($0) },
            queueWaitLimit: .seconds(17)
        )
        service.apply(DrivePicturePolicy(persistHistory: true, onlineMatching: false))

        let reqTimeout = remoteRequest(name: "timeout.mkv", order: 1)
        let reqNoData = remoteRequest(name: "nodata.mkv", order: 2)
        let reqBudget = remoteRequest(name: "budget.mkv", order: 3)
        let reqNotVideo = remoteRequest(name: "notvideo.mkv", order: 4)
        let reqUnavail = remoteRequest(name: "unavail.mkv", order: 5)
        let reqMeteredRead = remoteRequest(name: "metered-read.mkv", order: 6)
        let reqOk = remoteRequest(name: "ok.mkv", order: 7)
        var reqAudio = remoteRequest(name: "track.flac", order: 8)
        reqAudio.isAudio = true

        #expect((await collectStates(service.pictureStates(for: reqTimeout))).last == .generated(.failed(.timedOut)))
        // Expire the 30 s slow-drive pause deterministically (no real waiting).
        await sleeper.waitForActiveWaiters(1, matching: .seconds(30))
        clock.advance(seconds: 30)
        sleeper.fireAll(matching: .seconds(30))
        await sleeper.waitForExactActiveCount(0, matching: .seconds(30))

        #expect((await collectStates(service.pictureStates(for: reqNoData))).last == .noData)
        #expect((await collectStates(service.pictureStates(for: reqBudget))).last == .generated(.failed(.budgetExhausted)))
        #expect((await collectStates(service.pictureStates(for: reqNotVideo))).last == .generated(.failed(.notVideo)))
        #expect((await collectStates(service.pictureStates(for: reqUnavail))).last == .generated(.failed(.unavailable)))
        #expect((await collectStates(service.pictureStates(for: reqMeteredRead))).last == .generated(.metered))
        #expect((await collectStates(service.pictureStates(for: reqOk))).last?.extractedPicture?.kind == .driveFrame)
        #expect((await collectStates(service.pictureStates(for: reqAudio))).last == .generated(.failed(.notVideo)))

        // A metered deferral via path monitor must not be counted either.
        monitor.setMetered(true)
        let reqMeteredPolicy = remoteRequest(name: "metered-policy.mkv", order: 9)
        #expect((await collectStates(service.pictureStates(for: reqMeteredPolicy))).last == .generated(.metered))

        let counts = service.status.readFailures
        #expect(counts == DrivePictureFailureCounts(timedOut: 1, noData: 1, budgetExhausted: 1, other: 1))
        #expect(counts.total == 4)

        // Session reset clears readFailures along with the batch counters.
        service.endSession()
        #expect(service.status.readFailures == DrivePictureFailureCounts())
        #expect(service.status.readFailures.isEmpty)
    }

    @Test(.timeLimit(.minutes(1)))
    func readFailuresResetPerFolderBatchAndCountRememberedFailuresOncePerVisit() async throws {
        let root = try ArtworkTestSupport.scratchFolder("drive-picture-folder-batch")
        defer { try? FileManager.default.removeItem(at: root) }
        let clock = FakeArtworkClock(Date(timeIntervalSince1970: 1_800_000_000))
        let sleeper = ControlledSleeper()
        let cacheDir = root.appendingPathComponent("drive-frames", isDirectory: true)
        let frameCache = DriveFrameCache(directory: cacheDir, clock: { clock.now() })
        let monitor = StaticDriveMeteredPathMonitor(isMetered: false)

        let reader: LiveDrivePictureService.RemoteFrameReader = { source, _, _ in
            switch source.url.lastPathComponent {
            case "a-timeout.mkv":
                return RemotePosterSampleResult(outcome: .none(reason: "timed out", candidates: []), failure: .timedOut, bytesRead: 1_024)
            case "a-nodata.mkv":
                return RemotePosterSampleResult(outcome: .none(reason: "no data", candidates: []), failure: .noData, bytesRead: 0)
            case "a-budget.mkv":
                return RemotePosterSampleResult(outcome: .none(reason: "budget exhausted", candidates: []), failure: .budgetExhausted, bytesRead: 0)
            default:
                return RemotePosterSampleResult(outcome: syntheticOutcome(seed: 11), failure: nil, bytesRead: 2_048)
            }
        }
        let service = LiveDrivePictureService(
            lookup: nil, frameCache: frameCache, meteredMonitor: monitor,
            remoteReader: reader, cachedBytesReader: { _, _ in nil },
            clock: { clock.now() },
            sleep: { try await sleeper.sleep($0) },
            queueWaitLimit: .seconds(17)
        )
        service.apply(DrivePicturePolicy(persistHistory: true, onlineMatching: false))

        let reqATimeout = remoteRequest(name: "a-timeout.mkv", order: 1)
        let reqANoData = remoteRequest(name: "a-nodata.mkv", order: 2)
        let reqABudget = remoteRequest(name: "a-budget.mkv", order: 3)
        let reqBOk = remoteRequest(name: "b-ok.mkv", order: 1)

        // Folder A: three failures (1,024 bytes read). Expire the 30 s slow-drive pause after timeout deterministically.
        #expect((await collectStates(service.pictureStates(for: reqATimeout))).last == .generated(.failed(.timedOut)))
        await sleeper.waitForActiveWaiters(1, matching: .seconds(30))
        clock.advance(seconds: 30)
        sleeper.fireAll(matching: .seconds(30))
        await sleeper.waitForExactActiveCount(0, matching: .seconds(30))

        #expect((await collectStates(service.pictureStates(for: reqANoData))).last == .noData)
        #expect((await collectStates(service.pictureStates(for: reqABudget))).last == .generated(.failed(.budgetExhausted)))
        #expect(service.status.driveReadsFinished == 3 && service.status.driveReadsTotal == 3)
        #expect(service.status.bytesRead == 1_024)
        #expect(service.status.readFailures == DrivePictureFailureCounts(timedOut: 1, noData: 1, budgetExhausted: 1))

        // Move to Folder B: per-folder read and failure counters reset, while session bytes stay cumulative (look:S3).
        service.resetFolderBatch()
        #expect(service.status.driveReadsFinished == 0 && service.status.driveReadsTotal == 0)
        #expect(service.status.bytesRead == 1_024 && service.status.readFailures.isEmpty)

        // Folder B succeeds (2,048 bytes): no failure carried over from Folder A, and session bytes add up across folders.
        #expect((await collectStates(service.pictureStates(for: reqBOk))).last?.extractedPicture?.kind == .driveFrame)
        #expect(service.status.driveReadsFinished == 1 && service.status.driveReadsTotal == 1)
        #expect(service.status.bytesRead == 3_072 && service.status.readFailures.isEmpty)

        // Return to Folder A: cachedState is pure read-only (code:N2) and does not mutate status;
        // recordRememberedFailures counts each remembered failure (including in-memory timedOut) once per visit
        // into both readFailures and finished/total (merge:F3) so failures never exceed reads.
        service.resetFolderBatch()
        #expect(service.cachedState(for: reqATimeout.identity) == .generated(.failed(.timedOut)))
        #expect(service.cachedState(for: reqANoData.identity) == .noData)
        #expect(service.cachedState(for: reqABudget.identity) == .generated(.failed(.budgetExhausted)))
        #expect(service.status.readFailures.isEmpty, "cachedState must not mutate or broadcast during view-body evaluation")
        service.recordRememberedFailures([reqATimeout.identity, reqANoData.identity, reqABudget.identity])
        service.recordRememberedFailures([reqATimeout.identity, reqANoData.identity, reqABudget.identity])
        #expect((await collectStates(service.pictureStates(for: reqANoData))).last == .noData)
        #expect(service.status.driveReadsFinished == 3 && service.status.driveReadsTotal == 3)
        #expect(service.status.bytesRead == 3_072)
        #expect(service.status.readFailures == DrivePictureFailureCounts(timedOut: 1, noData: 1, budgetExhausted: 1))

        // endSession resets session bytes as well as per-folder counters.
        service.endSession()
        #expect(service.status.bytesRead == 0 && service.status.readFailures.isEmpty)
        await service.drainBackgroundDiskWorkForTesting()

        // Reopened fresh service (disk cache only): 24 h disk-persisted failures (.noData, .budgetExhausted) come
        // back with zero remote reads and count under their reasons AND in finished/total (merge:F3), while remote
        // .timedOut is NOT persisted on disk (T26 Decision 4) and is read again cleanly!
        let reopenedReads = DriveFakeLock(0)
        let reopened = LiveDrivePictureService(
            lookup: nil, frameCache: DriveFrameCache(directory: cacheDir, clock: { clock.now() }), meteredMonitor: monitor,
            remoteReader: { _, _, _ in
                reopenedReads.withLock { $0 += 1 }
                return RemotePosterSampleResult(outcome: syntheticOutcome(seed: 99), failure: nil, bytesRead: 999)
            },
            cachedBytesReader: { _, _ in nil },
            clock: { clock.now() },
            sleep: { try await sleeper.sleep($0) },
            queueWaitLimit: .seconds(17)
        )
        reopened.apply(DrivePicturePolicy(persistHistory: true, onlineMatching: false))
        #expect((await collectStates(reopened.pictureStates(for: reqANoData))).last == .noData)
        #expect((await collectStates(reopened.pictureStates(for: reqABudget))).last == .generated(.failed(.budgetExhausted)))
        #expect(reopenedReads.withLock { $0 } == 0, "disk-remembered .noData and .budgetExhausted must not trigger remote reads")
        #expect(reopened.status.driveReadsFinished == 2 && reopened.status.driveReadsTotal == 2)
        #expect(reopened.status.readFailures == DrivePictureFailureCounts(noData: 1, budgetExhausted: 1))

        #expect((await collectStates(reopened.pictureStates(for: reqATimeout))).last?.extractedPicture?.kind == .driveFrame,
                "remote .timedOut is memory-only and must be read again in a fresh service")
        #expect(reopened.cachedState(for: reqATimeout.identity)?.extractedPicture?.kind == .driveFrame)
        #expect(reopenedReads.withLock { $0 } == 1)
        #expect(reopened.status.driveReadsTotal == 3 && reopened.status.driveReadsFinished == 3)
        #expect(reopened.status.readFailures == DrivePictureFailureCounts(noData: 1, budgetExhausted: 1))
    }

    @Test(.timeLimit(.minutes(1)))
    func readAgainClearsFailureCountsAndHandlesSecondBatchWithoutDoubleCounting() async throws {
        let root = try ArtworkTestSupport.scratchFolder("drive-picture-read-again-counts")
        defer { try? FileManager.default.removeItem(at: root) }
        let clock = FakeArtworkClock(Date(timeIntervalSince1970: 1_800_000_000))
        let sleeper = ControlledSleeper()
        let frameCache = DriveFrameCache(directory: root.appendingPathComponent("drive-frames", isDirectory: true),
                                         clock: { clock.now() })
        let monitor = StaticDriveMeteredPathMonitor(isMetered: false)
        let attempts = DriveFakeLock<[String: Int]>([:])

        let service = LiveDrivePictureService(
            lookup: nil, frameCache: frameCache, meteredMonitor: monitor,
            remoteReader: { source, _, _ in
                let name = source.url.lastPathComponent
                let count = attempts.withLock { dict -> Int in
                    let next = (dict[name] ?? 0) + 1
                    dict[name] = next
                    return next
                }
                switch name {
                case "a.mkv":
                    if count == 1 {
                        return RemotePosterSampleResult(outcome: .none(reason: "timed out", candidates: []), failure: .timedOut, bytesRead: 1_000)
                    }
                    return RemotePosterSampleResult(outcome: syntheticOutcome(seed: 1), failure: nil, bytesRead: 2_000)
                case "b.mkv":
                    if count <= 2 {
                        return RemotePosterSampleResult(outcome: .none(reason: "no data", candidates: []), failure: .noData, bytesRead: 0)
                    }
                    return RemotePosterSampleResult(outcome: syntheticOutcome(seed: 2), failure: nil, bytesRead: 2_000)
                default:
                    return RemotePosterSampleResult(outcome: .none(reason: "timed out", candidates: []), failure: .timedOut, bytesRead: 500)
                }
            },
            cachedBytesReader: { _, _ in nil },
            clock: { clock.now() },
            sleep: { try await sleeper.sleep($0) },
            queueWaitLimit: .seconds(17)
        )
        service.apply(DrivePicturePolicy(persistHistory: true, onlineMatching: false))

        let reqA = remoteRequest(name: "a.mkv", order: 1)
        let reqB = remoteRequest(name: "b.mkv", order: 2)
        let reqC = remoteRequest(name: "c.mkv", order: 3)

        #expect((await collectStates(service.pictureStates(for: reqA))).last == .generated(.failed(.timedOut)))
        await sleeper.waitForActiveWaiters(1, matching: .seconds(30))
        clock.advance(seconds: 30)
        sleeper.fireAll(matching: .seconds(30))
        await sleeper.waitForExactActiveCount(0, matching: .seconds(30))

        #expect((await collectStates(service.pictureStates(for: reqB))).last == .noData)
        #expect(service.status.driveReadsFinished == 2 && service.status.driveReadsTotal == 2)
        #expect(service.status.bytesRead == 1_000)
        #expect(service.status.readFailures == DrivePictureFailureCounts(timedOut: 1, noData: 1))

        // Single-file readAgain while B is still counted (code:S2 + merge:F4): A's failure and its earlier batch
        // count are replaced (2/2 -> 1/1) while B stays counted, and re-reading A brings the 2-file folder back to 2/2.
        service.readAgain([reqA.identity])
        #expect(service.status.readFailures == DrivePictureFailureCounts(noData: 1))
        #expect(service.status.driveReadsFinished == 1 && service.status.driveReadsTotal == 1)
        #expect(service.status.bytesRead == 1_000)
        #expect((await collectStates(service.pictureStates(for: reqA))).last?.extractedPicture?.kind == .driveFrame)
        #expect(service.status.driveReadsFinished == 2 && service.status.driveReadsTotal == 2)
        #expect(service.status.bytesRead == 3_000)
        #expect(service.status.readFailures == DrivePictureFailureCounts(noData: 1))

        // Retry B (covers EVERY remaining counted failure): folder finished/total reset, session bytes stay.
        service.readAgain([reqB.identity])
        #expect(service.status.readFailures.isEmpty)
        #expect(service.status.driveReadsFinished == 0 && service.status.driveReadsTotal == 0)
        #expect(service.status.bytesRead == 3_000)
        #expect((await collectStates(service.pictureStates(for: reqB))).last == .noData)
        #expect(service.status.readFailures == DrivePictureFailureCounts(noData: 1))

        // Retry B and succeed -> readFailures clears to empty, session bytes accumulate.
        service.readAgain([reqB.identity])
        #expect((await collectStates(service.pictureStates(for: reqB))).last?.extractedPicture?.kind == .driveFrame)
        #expect(service.status.readFailures.isEmpty)
        #expect(service.status.driveReadsFinished == 1 && service.status.driveReadsTotal == 1)
        #expect(service.status.bytesRead == 5_000)

        // Second batch in the same folder: C fails -> counted alongside the batch.
        #expect((await collectStates(service.pictureStates(for: reqC))).last == .generated(.failed(.timedOut)))
        #expect(service.status.driveReadsFinished == 2 && service.status.driveReadsTotal == 2)
        #expect(service.status.bytesRead == 5_500)
        #expect(service.status.readFailures == DrivePictureFailureCounts(timedOut: 1))

        // FakeDrivePictureService matches live service on remembered-failure totals (merge:F3),
        // single-file count replacement (merge:F4), all-failures reset, and session bytes.
        let fake = FakeDrivePictureService(
            script: [reqA.identity: .generated(.failed(.timedOut)), reqB.identity: .noData],
            status: DrivePictureSessionStatus(driveReadsFinished: 4, driveReadsTotal: 4, bytesRead: 12_000)
        )
        fake.recordRememberedFailures([reqA.identity, reqB.identity])
        #expect(fake.status.readFailures == DrivePictureFailureCounts(timedOut: 1, noData: 1))
        #expect(fake.status.driveReadsFinished == 6 && fake.status.driveReadsTotal == 6)
        fake.readAgain([reqA.identity])
        #expect(fake.status.readFailures == DrivePictureFailureCounts(noData: 1))
        #expect(fake.status.driveReadsFinished == 5 && fake.status.driveReadsTotal == 5 && fake.status.bytesRead == 12_000)
        fake.readAgain([reqB.identity])
        #expect(fake.status.readFailures.isEmpty)
        #expect(fake.status.driveReadsFinished == 0 && fake.status.driveReadsTotal == 0 && fake.status.bytesRead == 12_000)
    }

    @Test(.timeLimit(.minutes(1)))
    func deferredForPlaybackDroppedAndStaleBatchReadsDoNotCorruptFailureCounts() async throws {
        let root = try ArtworkTestSupport.scratchFolder("drive-picture-defer-drop-stale")
        defer { try? FileManager.default.removeItem(at: root) }
        let clock = FakeArtworkClock(Date(timeIntervalSince1970: 1_800_000_000))
        let sleeper = ControlledSleeper()
        let frameCache = DriveFrameCache(directory: root.appendingPathComponent("drive-frames", isDirectory: true),
                                         clock: { clock.now() })
        let monitor = StaticDriveMeteredPathMonitor(isMetered: false)

        final class Gate: @unchecked Sendable {
            private let lock = NSLock()
            private var waiters: [String: CheckedContinuation<Void, Never>] = [:]
            private var released: Set<String> = []
            private var started: Set<String> = []
            private var startedWaiters: [String: CheckedContinuation<Void, Never>] = [:]

            func enter(_ name: String) async {
                await withCheckedContinuation { cont in
                    let (resumeNow, notify) = lock.withLock { () -> (Bool, CheckedContinuation<Void, Never>?) in
                        started.insert(name)
                        let notify = startedWaiters.removeValue(forKey: name)
                        if released.remove(name) != nil {
                            return (true, notify)
                        }
                        waiters[name] = cont
                        return (false, notify)
                    }
                    notify?.resume()
                    if resumeNow { cont.resume() }
                }
            }

            func waitStarted(_ name: String) async {
                let already = lock.withLock { started.contains(name) }
                if already { return }
                await withCheckedContinuation { cont in
                    let done: Bool = lock.withLock {
                        if started.contains(name) { return true }
                        startedWaiters[name] = cont
                        return false
                    }
                    if done { cont.resume() }
                }
            }

            func release(_ name: String) {
                let cont: CheckedContinuation<Void, Never>? = lock.withLock {
                    if let waiting = waiters.removeValue(forKey: name) { return waiting }
                    released.insert(name)
                    return nil
                }
                cont?.resume()
            }
        }

        let gate = Gate()
        let attempts = DriveFakeLock<[String: Int]>([:])
        let service = LiveDrivePictureService(
            lookup: nil, frameCache: frameCache, meteredMonitor: monitor,
            remoteReader: { source, _, _ in
                let name = source.url.lastPathComponent
                let attempt = attempts.withLock { dict -> Int in
                    let next = (dict[name] ?? 0) + 1
                    dict[name] = next
                    return next
                }
                switch name {
                case "deferred-fail.mkv":
                    if attempt == 1 {
                        return RemotePosterSampleResult(outcome: .none(reason: "deferred", candidates: []), failure: .deferredForPlayback, bytesRead: 0)
                    }
                    return RemotePosterSampleResult(outcome: .none(reason: "timed out", candidates: []), failure: .timedOut, bytesRead: 512)
                case "deferred-ok.mkv":
                    if attempt == 1 {
                        return RemotePosterSampleResult(outcome: .none(reason: "deferred", candidates: []), failure: .deferredForPlayback, bytesRead: 0)
                    }
                    return RemotePosterSampleResult(outcome: syntheticOutcome(seed: 5), failure: nil, bytesRead: 1_024)
                case "hold1.mkv":
                    await gate.enter(name)
                    return RemotePosterSampleResult(outcome: syntheticOutcome(seed: 7), failure: nil, bytesRead: 128)
                case "stale-fail.mkv":
                    await gate.enter(name)
                    return RemotePosterSampleResult(outcome: .none(reason: "timed out", candidates: []), failure: .timedOut, bytesRead: 256)
                default:
                    return RemotePosterSampleResult(outcome: .none(reason: "unavailable", candidates: []), failure: .unavailable, bytesRead: 0)
                }
            },
            cachedBytesReader: { _, _ in nil },
            clock: { clock.now() },
            sleep: { try await sleeper.sleep($0) },
            queueWaitLimit: .seconds(17)
        )
        service.apply(DrivePicturePolicy(persistHistory: true, onlineMatching: false))

        // 1. Playback deferral followed by retry: counted ONCE by final outcome (failure or success).
        let reqDeferredFail = remoteRequest(name: "deferred-fail.mkv", order: 1)
        let reqDeferredOk = remoteRequest(name: "deferred-ok.mkv", order: 2)
        #expect((await collectStates(service.pictureStates(for: reqDeferredFail))).last == .generated(.failed(.timedOut)))
        await sleeper.waitForActiveWaiters(1, matching: .seconds(30))
        clock.advance(seconds: 30)
        sleeper.fireAll(matching: .seconds(30))
        await sleeper.waitForExactActiveCount(0, matching: .seconds(30))

        #expect((await collectStates(service.pictureStates(for: reqDeferredOk))).last?.extractedPicture?.kind == .driveFrame)
        #expect(service.status.driveReadsFinished == 2 && service.status.driveReadsTotal == 2)
        #expect(service.status.readFailures == DrivePictureFailureCounts(timedOut: 1))

        // 2. Dropped queued read (cancelled before starting) is never counted.
        // With 1 concurrent read per remote drive, holding hold1.mkv keeps dropped.mkv queued until cancelled.
        service.resetFolderBatch()
        let hold1 = remoteRequest(name: "hold1.mkv", order: 1)
        let dropped = remoteRequest(name: "dropped.mkv", order: 2)
        let t1 = Task { await collectStates(service.pictureStates(for: hold1)) }
        await gate.waitStarted("hold1.mkv")
        let tDropped = Task { await collectStates(service.pictureStates(for: dropped)) }
        await service.waitForFrameQueuedForTesting(identity: dropped.identity)
        #expect(service.status.driveReadsTotal == 2, "dropped entry must enter frameQueued and be counted before cancellation")
        tDropped.cancel()
        _ = await tDropped.value
        await service.drainTerminationsForTesting()
        gate.release("hold1.mkv")
        _ = await t1.value
        #expect(service.status.driveReadsFinished == 1 && service.status.driveReadsTotal == 1)
        #expect(service.status.readFailures.isEmpty)

        // 3. In-flight read that finishes AFTER leaving the folder (resetFolderBatch) does not pollute the new folder,
        //    while its session bytes still accumulate on the session counter.
        let bytesBeforeStale = service.status.bytesRead
        service.resetFolderBatch()
        let staleFail = remoteRequest(name: "stale-fail.mkv", order: 1)
        let tStale = Task { await collectStates(service.pictureStates(for: staleFail)) }
        await gate.waitStarted("stale-fail.mkv")
        service.resetFolderBatch()
        gate.release("stale-fail.mkv")
        _ = await tStale.value
        #expect(service.status.driveReadsFinished == 0 && service.status.driveReadsTotal == 0)
        #expect(service.status.bytesRead == bytesBeforeStale + 256 && service.status.readFailures.isEmpty)
    }

    @Test(.timeLimit(.minutes(1)))
    func revisitRememberedFailuresCountIntoFinishedAndTotalAlongsideNewReads() async throws {
        // merge:F3: on a revisit of a 5-video folder where 3 failures are remembered and 2 unread videos now read,
        // finished/total includes the 3 remembered failures so the line reads 5/5 (never 2/2 with 3 failures).
        let root = try ArtworkTestSupport.scratchFolder("drive-picture-revisit-totals")
        defer { try? FileManager.default.removeItem(at: root) }
        let clock = FakeArtworkClock(Date(timeIntervalSince1970: 1_800_000_000))
        let sleeper = ControlledSleeper()
        let frameCache = DriveFrameCache(directory: root.appendingPathComponent("drive-frames", isDirectory: true),
                                         clock: { clock.now() })
        let service = LiveDrivePictureService(
            lookup: nil, frameCache: frameCache,
            meteredMonitor: StaticDriveMeteredPathMonitor(isMetered: false),
            remoteReader: { source, _, _ in
                switch source.url.lastPathComponent {
                case "f1.mkv":
                    return RemotePosterSampleResult(outcome: .none(reason: "timed out", candidates: []), failure: .timedOut, bytesRead: 512)
                case "f2.mkv":
                    return RemotePosterSampleResult(outcome: .none(reason: "no data", candidates: []), failure: .noData, bytesRead: 0)
                case "f3.mkv":
                    return RemotePosterSampleResult(outcome: .none(reason: "budget", candidates: []), failure: .budgetExhausted, bytesRead: 0)
                default:
                    return RemotePosterSampleResult(outcome: syntheticOutcome(seed: 17), failure: nil, bytesRead: 1_024)
                }
            },
            cachedBytesReader: { _, _ in nil },
            clock: { clock.now() },
            sleep: { try await sleeper.sleep($0) },
            queueWaitLimit: .seconds(17)
        )
        service.apply(DrivePicturePolicy(persistHistory: true, onlineMatching: false))

        let r1 = remoteRequest(name: "f1.mkv", order: 1)
        let r2 = remoteRequest(name: "f2.mkv", order: 2)
        let r3 = remoteRequest(name: "f3.mkv", order: 3)
        let r4 = remoteRequest(name: "new4.mkv", order: 4)
        let r5 = remoteRequest(name: "new5.mkv", order: 5)

        // Visit 1: first 3 videos fail.
        #expect((await collectStates(service.pictureStates(for: r1))).last == .generated(.failed(.timedOut)))
        await sleeper.waitForActiveWaiters(1, matching: .seconds(30))
        clock.advance(seconds: 30)
        sleeper.fireAll(matching: .seconds(30))
        await sleeper.waitForExactActiveCount(0, matching: .seconds(30))
        #expect((await collectStates(service.pictureStates(for: r2))).last == .noData)
        #expect((await collectStates(service.pictureStates(for: r3))).last == .generated(.failed(.budgetExhausted)))
        #expect(service.status.driveReadsFinished == 3 && service.status.driveReadsTotal == 3)

        // Visit 2 (revisit): reset batch, recount remembered failures for all 5 videos, then read the 2 unread videos.
        service.resetFolderBatch()
        service.recordRememberedFailures([r1.identity, r2.identity, r3.identity, r4.identity, r5.identity])
        #expect(service.status.driveReadsFinished == 3 && service.status.driveReadsTotal == 3)
        #expect(service.status.readFailures == DrivePictureFailureCounts(timedOut: 1, noData: 1, budgetExhausted: 1))

        #expect((await collectStates(service.pictureStates(for: r4))).last?.extractedPicture?.kind == .driveFrame)
        #expect((await collectStates(service.pictureStates(for: r5))).last?.extractedPicture?.kind == .driveFrame)
        #expect(service.status.driveReadsFinished == 5 && service.status.driveReadsTotal == 5)
        #expect(service.status.readFailures.total == 3 && service.status.readFailures.total <= service.status.driveReadsFinished)
        FlayerL10n.$override.withValue(.en) {
            let line = DriveFootnote.text(provider: nil, status: service.status, showsDone: true) ?? ""
            #expect(line.contains("5/5") && line.contains("3 videos had no frame"))
        }
    }

    @Test(.timeLimit(.minutes(1)))
    func readAgainDuringActiveFolderReadsReplacesEarlierCountWithoutExceedingFileCount() async throws {
        // merge:F4: calling readAgain for a file that already finished while other reads of the same folder are
        // still running replaces that file's earlier count instead of adding to it (6-file folder ends at 6/6, not 7/7).
        let root = try ArtworkTestSupport.scratchFolder("drive-picture-readagain-midbatch")
        defer { try? FileManager.default.removeItem(at: root) }
        let clock = FakeArtworkClock(Date(timeIntervalSince1970: 1_800_000_000))
        let sleeper = ControlledSleeper()
        let frameCache = DriveFrameCache(directory: root.appendingPathComponent("drive-frames", isDirectory: true),
                                         clock: { clock.now() })

        final class HoldGate: @unchecked Sendable {
            private let lock = NSLock()
            private var started = false
            private var startedWaiter: CheckedContinuation<Void, Never>?
            private var releaseWaiter: CheckedContinuation<Void, Never>?
            private var released = false

            func enter() async {
                let notify: CheckedContinuation<Void, Never>? = lock.withLock {
                    started = true
                    let w = startedWaiter; startedWaiter = nil; return w
                }
                notify?.resume()
                await withCheckedContinuation { cont in
                    let already: Bool = lock.withLock {
                        if released { return true }
                        releaseWaiter = cont
                        return false
                    }
                    if already { cont.resume() }
                }
            }

            func waitStarted() async {
                if lock.withLock({ started }) { return }
                await withCheckedContinuation { cont in
                    let already: Bool = lock.withLock {
                        if started { return true }
                        startedWaiter = cont
                        return false
                    }
                    if already { cont.resume() }
                }
            }

            func release() {
                let cont: CheckedContinuation<Void, Never>? = lock.withLock {
                    released = true
                    let w = releaseWaiter; releaseWaiter = nil; return w
                }
                cont?.resume()
            }
        }

        let gate = HoldGate()
        let v1Attempts = DriveFakeLock(0)
        let service = LiveDrivePictureService(
            lookup: nil, frameCache: frameCache,
            meteredMonitor: StaticDriveMeteredPathMonitor(isMetered: false),
            remoteReader: { source, _, _ in
                switch source.url.lastPathComponent {
                case "v1.mkv":
                    let n = v1Attempts.withLock { $0 += 1; return $0 }
                    if n == 1 {
                        return RemotePosterSampleResult(outcome: .none(reason: "no data", candidates: []), failure: .noData, bytesRead: 0)
                    }
                    return RemotePosterSampleResult(outcome: syntheticOutcome(seed: 1), failure: nil, bytesRead: 512)
                case "v2.mkv":
                    await gate.enter()
                    return RemotePosterSampleResult(outcome: syntheticOutcome(seed: 2), failure: nil, bytesRead: 512)
                default:
                    return RemotePosterSampleResult(outcome: syntheticOutcome(seed: 3), failure: nil, bytesRead: 512)
                }
            },
            cachedBytesReader: { _, _ in nil },
            clock: { clock.now() },
            sleep: { try await sleeper.sleep($0) },
            queueWaitLimit: .seconds(17)
        )
        service.apply(DrivePicturePolicy(persistHistory: true, onlineMatching: false))

        let reqs = (1...6).map { remoteRequest(name: "v\($0).mkv", order: $0) }

        // v1 fails first; then v2 starts and blocks on the gate while v3..v6 queue behind it on the same drive.
        #expect((await collectStates(service.pictureStates(for: reqs[0]))).last == .noData)
        #expect(service.status.driveReadsFinished == 1 && service.status.driveReadsTotal == 1)
        #expect(service.status.readFailures == DrivePictureFailureCounts(noData: 1))

        let t2 = Task { await collectStates(service.pictureStates(for: reqs[1])) }
        await gate.waitStarted()
        let queuedTasks = reqs[2...].map { req in Task { await collectStates(service.pictureStates(for: req)) } }
        for req in reqs[2...] {
            await service.waitForFrameQueuedForTesting(identity: req.identity)
        }
        #expect(service.status.driveReadsFinished == 1 && service.status.driveReadsTotal == 6 && service.status.isReading)

        // Read v1 again while v2..v6 are still active: v1's earlier 1/1 is replaced (1/6 -> 0/5),
        // and re-subscribing v1 brings total back to 6 (0/6), NOT 7!
        service.readAgain([reqs[0].identity])
        #expect(service.status.readFailures.isEmpty)
        #expect(service.status.driveReadsFinished == 0 && service.status.driveReadsTotal == 5 && service.status.isReading)
        // Calling readAgain a second time for v1 before it finishes must not underflow.
        service.readAgain([reqs[0].identity])
        #expect(service.status.driveReadsFinished == 0 && service.status.driveReadsTotal == 5)

        let t1Retry = Task { await collectStates(service.pictureStates(for: reqs[0])) }
        await service.waitForFrameQueuedForTesting(identity: reqs[0].identity)
        #expect(service.status.driveReadsFinished == 0 && service.status.driveReadsTotal == 6)

        gate.release()
        _ = await t2.value
        for task in queuedTasks { _ = await task.value }
        let retryStates = await t1Retry.value
        #expect(retryStates.last?.extractedPicture?.kind == .driveFrame)
        #expect(service.status.driveReadsFinished == 6 && service.status.driveReadsTotal == 6,
                "6-video folder must end at 6/6, never 7/7")
        #expect(service.status.readFailures.isEmpty)
    }

    @Test(.timeLimit(.minutes(1)))
    func provisionalScrollAwayReturnAndFolderEpochGuardKeepBatchTotalsExact() async throws {
        // merge:F1 (Rule 2):
        // 1. Provisional tile scrolling away before its read starts lowers the folder's total (2 -> 1) while staying queued.
        // 2. Returning in the same batch yields `.generated(.waitedTooLong)` first and raises total back to 2 exactly once.
        // 3. After `resetFolderBatch()`, cancelling the left folder's provisional tile does NOT lower the new folder's total
        //    (`entry.folderBatchEpoch == state.folderBatchEpoch` guard).
        // 4. Navigating back (`resetFolderBatch()`) and re-subscribing X yields `.generated(.waitedTooLong)` and raises total +1 once.
        let root = try ArtworkTestSupport.scratchFolder("drive-picture-rule2-epoch")
        defer { try? FileManager.default.removeItem(at: root) }
        let clock = FakeArtworkClock(Date(timeIntervalSince1970: 1_800_000_000))
        let sleeper = ControlledSleeper()
        let frameCache = DriveFrameCache(directory: root.appendingPathComponent("drive-frames", isDirectory: true),
                                         clock: { clock.now() })
        let gate = ControlledGate()
        let service = LiveDrivePictureService(
            lookup: nil, frameCache: frameCache,
            meteredMonitor: StaticDriveMeteredPathMonitor(isMetered: false),
            remoteReader: { source, _, _ in
                let name = source.url.lastPathComponent
                let drive = source.driveID ?? "drive-a"
                await gate.enter(key: name, bucket: drive)
                defer { gate.exit(bucket: drive) }
                return RemotePosterSampleResult(outcome: syntheticOutcome(seed: 31), failure: nil, bytesRead: 512)
            },
            cachedBytesReader: { _, _ in nil },
            clock: { clock.now() },
            sleep: { try await sleeper.sleep($0) },
            queueWaitLimit: .seconds(30)
        )
        service.apply(DrivePicturePolicy(persistHistory: true, onlineMatching: false))

        let reqH = remoteRequest(driveID: "drive-a", name: "hold.mkv", order: 1)
        let reqX = remoteRequest(driveID: "drive-a", name: "tile-x.mkv", order: 2)
        let reqY = remoteRequest(driveID: "drive-a", name: "tile-y.mkv", order: 1)

        // Hold drive-a with running read H, then queue X behind it (total == 2).
        let tH = Task { await collectStates(service.pictureStates(for: reqH)) }
        await gate.waitUntilStarted(key: "hold.mkv")
        #expect(service.status.driveReadsTotal == 1 && service.status.driveReadsFinished == 0)

        let x1First = DriveFakeLock<[DrivePictureState]>([])
        let tX1 = Task {
            for await st in service.pictureStates(for: reqX) {
                x1First.withLock { $0.append(st) }
            }
        }
        await service.waitForFrameQueuedForTesting(identity: reqX.identity)
        #expect(service.status.driveReadsTotal == 2 && service.status.driveReadsFinished == 0)

        // Fire the 30 s wait timer so X becomes provisional `.generated(.waitedTooLong)` while staying subscribed.
        await sleeper.waitForActiveWaiters(2, matching: .seconds(30))
        clock.advance(seconds: 30)
        sleeper.fireAll(matching: .seconds(30))
        for _ in 0..<3_000 {
            if x1First.withLock({ $0.last == .generated(.waitedTooLong) }) { break }
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
        #expect(x1First.withLock { $0 } == [.loading, .generated(.waitedTooLong)])
        #expect(service.status.driveReadsTotal == 2 && service.status.driveReadsFinished == 0)

        // 1. Cancel X's stream (provisional scroll-away before read starts): total drops 2 -> 1 while X stays queued.
        tX1.cancel()
        _ = await tX1.value
        await service.drainTerminationsForTesting()
        #expect(service.status.driveReadsTotal == 1 && service.status.driveReadsFinished == 0,
                "provisional scroll-away must decrement the current folder batch's total")

        // 2. Subscribe X again in the SAME batch: first state is `.generated(.waitedTooLong)` and total returns to 2 ONCE.
        let x2States = DriveFakeLock<[DrivePictureState]>([])
        let tX2 = Task {
            for await st in service.pictureStates(for: reqX) {
                x2States.withLock { $0.append(st) }
            }
        }
        for _ in 0..<3_000 {
            if x2States.withLock({ !$0.isEmpty }) { break }
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
        #expect(x2States.withLock { $0.first } == .generated(.waitedTooLong),
                "returning provisional tile must receive .waitedTooLong first without .loading flicker")
        #expect(service.status.driveReadsTotal == 2 && service.status.driveReadsFinished == 0,
                "same-batch return must raise total back to 2 exactly once")

        // A second concurrent subscription on the already-returned X must NOT double-count total.
        let x2ExtraStates = DriveFakeLock<[DrivePictureState]>([])
        let tX2Extra = Task {
            for await st in service.pictureStates(for: reqX) {
                x2ExtraStates.withLock { $0.append(st) }
            }
        }
        for _ in 0..<3_000 {
            if x2ExtraStates.withLock({ !$0.isEmpty }) { break }
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
        #expect(service.status.driveReadsTotal == 2)
        tX2Extra.cancel()
        _ = await tX2Extra.value
        await service.drainTerminationsForTesting()
        #expect(service.status.driveReadsTotal == 2)

        // 3. Leave the folder (`resetFolderBatch()`), enqueue Y in the NEW batch (total == 1),
        //    then cancel old-batch X's stream: the folder-epoch guard MUST keep new-batch total at 1.
        service.resetFolderBatch()
        #expect(service.status.driveReadsTotal == 0 && service.status.driveReadsFinished == 0)
        let tY = Task { await collectStates(service.pictureStates(for: reqY)) }
        await service.waitForFrameQueuedForTesting(identity: reqY.identity)
        #expect(service.status.driveReadsTotal == 1 && service.status.driveReadsFinished == 0)

        tX2.cancel()
        _ = await tX2.value
        await service.drainTerminationsForTesting()
        #expect(service.status.driveReadsTotal == 1 && service.status.driveReadsFinished == 0,
                "cancelling a provisional tile from the left folder must not decrement the new folder's total")

        // 4. Navigate back (`resetFolderBatch()`) and re-subscribe X: first state is `.generated(.waitedTooLong)`,
        //    and total rises by +1 exactly once.
        service.resetFolderBatch()
        #expect(service.status.driveReadsTotal == 0 && service.status.driveReadsFinished == 0)
        let x3States = DriveFakeLock<[DrivePictureState]>([])
        let tX3 = Task {
            for await st in service.pictureStates(for: reqX) {
                x3States.withLock { $0.append(st) }
            }
        }
        for _ in 0..<3_000 {
            if x3States.withLock({ !$0.isEmpty }) { break }
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
        #expect(x3States.withLock { $0.first } == .generated(.waitedTooLong))
        #expect(service.status.driveReadsTotal == 1 && service.status.driveReadsFinished == 0,
                "re-subscribing provisional X in a new folder batch must raise total by +1 once")

        // Release H -> Y (order 1) starts next, then X (order 2); stale H and Y do not pollute the latest batch (only X counts -> 1/1).
        gate.release(key: "hold.mkv")
        _ = await tH.value
        await gate.waitUntilStarted(key: "tile-y.mkv")
        gate.release(key: "tile-y.mkv")
        _ = await tY.value
        await gate.waitUntilStarted(key: "tile-x.mkv")
        gate.release(key: "tile-x.mkv")
        _ = await tX3.value

        #expect(x3States.withLock { $0.last?.extractedPicture?.kind } == .driveFrame)
        #expect(service.status.driveReadsFinished == 1 && service.status.driveReadsTotal == 1)
    }
}
