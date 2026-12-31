import Foundation
import Network
import Testing
import os
@testable import Flayer

/// The whole remote path against a loopback HTTP server with Range support and the real ffmpeg and ffprobe:
/// drive source -> bounded byte source -> loopback relay -> tools. Skipped without ffmpeg. No real service is contacted.
@Suite("Remote poster sampling over loopback", .serialized)
struct RemotePosterLoopbackTests {
    /// Deterministic sleeper for remote sampling deadline/stall tests (zero wall-clock sleeps to make tests pass).
    private final class ScriptedSleeper: @unchecked Sendable {
        private struct Waiter {
            let id: UUID
            let duration: Duration
            let continuation: CheckedContinuation<Void, Error>
        }
        private let lock = NSLock()
        private var waiters: [Waiter] = []
        private var startedCounts: [Duration: Int] = [:]
        private var cancelledCounts: [Duration: Int] = [:]
        private var startedObservers: [UUID: (duration: Duration, target: Int, continuation: CheckedContinuation<Void, Never>)] = [:]
        private var activeObservers: [UUID: (duration: Duration, target: Int, continuation: CheckedContinuation<Void, Never>)] = [:]

        func sleep(_ duration: Duration) async throws {
            try Task.checkCancellation()
            let id = UUID()
            try await withTaskCancellationHandler(operation: {
                try await withCheckedThrowingContinuation { continuation in
                    let (cancelled, ready) = lock.withLock { () -> (Bool, [CheckedContinuation<Void, Never>]) in
                        if Task.isCancelled {
                            // Never registered as an active waiter; match the early Task.checkCancellation() path
                            // so an already-cancelled watchdog cannot bump cancelledCounts on its detached task later.
                            return (true, [])
                        }
                        waiters.append(Waiter(id: id, duration: duration, continuation: continuation))
                        startedCounts[duration, default: 0] += 1
                        var out: [CheckedContinuation<Void, Never>] = []
                        for (obsID, obs) in startedObservers {
                            if startedCounts[obs.duration, default: 0] >= obs.target {
                                out.append(obs.continuation)
                                startedObservers.removeValue(forKey: obsID)
                            }
                        }
                        for (obsID, obs) in activeObservers {
                            let active = waiters.filter { $0.duration == obs.duration }.count
                            if active >= obs.target {
                                out.append(obs.continuation)
                                activeObservers.removeValue(forKey: obsID)
                            }
                        }
                        return (false, out)
                    }
                    if cancelled {
                        continuation.resume(throwing: CancellationError())
                        return
                    }
                    for c in ready { c.resume() }
                }
            }, onCancel: {
                let cont = self.lock.withLock { () -> CheckedContinuation<Void, Error>? in
                    guard let idx = self.waiters.firstIndex(where: { $0.id == id }) else { return nil }
                    let w = self.waiters.remove(at: idx)
                    self.cancelledCounts[w.duration, default: 0] += 1
                    return w.continuation
                }
                cont?.resume(throwing: CancellationError())
            })
        }

        func startedCount(matching duration: Duration) -> Int {
            lock.withLock { startedCounts[duration, default: 0] }
        }

        func activeCount(matching duration: Duration) -> Int {
            lock.withLock { waiters.filter { $0.duration == duration }.count }
        }

        func cancelledCount(matching duration: Duration) -> Int {
            lock.withLock { cancelledCounts[duration, default: 0] }
        }

        func waitForStarted(_ target: Int, matching duration: Duration) async {
            guard !Task.isCancelled else { return }
            let obsID = UUID()
            await withTaskCancellationHandler(operation: {
                await withCheckedContinuation { continuation in
                    let ready = lock.withLock { () -> Bool in
                        if Task.isCancelled || startedCounts[duration, default: 0] >= target { return true }
                        startedObservers[obsID] = (duration, target, continuation)
                        return false
                    }
                    if ready { continuation.resume() }
                }
            }, onCancel: {
                let cont = self.lock.withLock { self.startedObservers.removeValue(forKey: obsID)?.continuation }
                cont?.resume()
            })
        }

        func waitForActive(_ target: Int, matching duration: Duration) async {
            guard !Task.isCancelled else { return }
            let obsID = UUID()
            await withTaskCancellationHandler(operation: {
                await withCheckedContinuation { continuation in
                    let ready = lock.withLock { () -> Bool in
                        if Task.isCancelled || waiters.filter({ $0.duration == duration }).count >= target { return true }
                        activeObservers[obsID] = (duration, target, continuation)
                        return false
                    }
                    if ready { continuation.resume() }
                }
            }, onCancel: {
                let cont = self.lock.withLock { self.activeObservers.removeValue(forKey: obsID)?.continuation }
                cont?.resume()
            })
        }

        func fireAll(matching duration: Duration) {
            let list = lock.withLock { () -> [CheckedContinuation<Void, Error>] in
                var out: [CheckedContinuation<Void, Error>] = []
                waiters.removeAll { w in
                    if w.duration == duration { out.append(w.continuation); return true }
                    return false
                }
                return out
            }
            for c in list { c.resume() }
        }
    }

    private struct LoggedRange: Equatable, Sendable {
        let start: Int64
        let end: Int64
    }

    /// Programmable loopback range server supporting per-range delays, steady trickle delivery,
    /// scripted stalls (before headers, after headers with 0 bytes, or after partial body), and pretended file sizes.
    private final class ScriptedRangeServer: @unchecked Sendable {
        enum Behavior: Sendable {
            case immediate
            case delayHeadersAndBody(TimeInterval)
            case trickle(sliceCount: Int, interval: TimeInterval)
            case stallBeforeHeaders
            case headersThenZeroBytesStall(onHeadersSent: (@Sendable () -> Void)? = nil)
            case headersThenGatedBody(gate: DispatchSemaphore)
            case gatedOneByteTrickle(gate: DispatchSemaphore, maxAdditionalBytes: Int)
            case partialBodyThenStall(initialBytes: Int, secondBytes: Int, secondGate: DispatchSemaphore?)
            case httpError(Int)
        }

        private let lock = NSLock()
        private let listener: NWListener
        private let queue = DispatchQueue(label: "loopback.scripted.range.server", attributes: .concurrent)
        private let data: Data
        private let pretendedTotalLength: Int64?
        private let behaviorForRange: @Sendable (LoggedRange, Int) -> Behavior
        private let onRangeReceived: (@Sendable (LoggedRange, Int) -> Void)?
        private var logged: [LoggedRange] = []
        private var served: Int64 = 0
        private var held: [NWConnection] = []
        private var stopped = false

        var loggedRanges: [LoggedRange] { lock.withLock { logged } }
        var bytesServed: Int64 { lock.withLock { served } }
        var requestCount: Int { lock.withLock { logged.count } }

        init(data: Data, pretendedTotalLength: Int64? = nil,
             onRangeReceived: (@Sendable (LoggedRange, Int) -> Void)? = nil,
             behaviorForRange: @escaping @Sendable (LoggedRange, Int) -> Behavior = { _, _ in .immediate }) throws {
            self.data = data
            self.pretendedTotalLength = pretendedTotalLength
            self.onRangeReceived = onRangeReceived
            self.behaviorForRange = behaviorForRange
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
                stopped = true
                let list = held
                held.removeAll()
                return list
            }
            for c in conns { c.cancel() }
            listener.cancel()
        }

        private func isStopped() -> Bool { lock.withLock { stopped } }

        private func slicePayload(start: Int64, end: Int64) -> Data {
            let count = Int(end - start + 1)
            if start >= 0 && end < Int64(data.count) {
                return data.subdata(in: Int(start)..<(Int(end) + 1))
            }
            // Synthesize zero padding beyond `data.count` when pretending a larger total file size.
            var out = Data(count: count)
            if start < Int64(data.count) {
                let copyEnd = min(Int64(data.count) - 1, end)
                let copyLen = Int(copyEnd - start + 1)
                out.replaceSubrange(0..<copyLen, with: data.subdata(in: Int(start)..<(Int(copyEnd) + 1)))
            }
            return out
        }

        private func handle(_ connection: NWConnection) {
            connection.start(queue: queue)
            connection.receive(minimumIncompleteLength: 1, maximumLength: 16 * 1024) { [weak self] request, _, _, _ in
                guard let self, let request, let text = String(data: request, encoding: .utf8) else {
                    connection.cancel()
                    return
                }
                let total = self.pretendedTotalLength ?? Int64(self.data.count)
                var start: Int64 = 0
                var end: Int64 = total - 1
                for line in text.split(separator: "\r\n") {
                    if line.lowercased().hasPrefix("range: bytes=") {
                        let parts = line.dropFirst("range: bytes=".count).split(separator: "-", omittingEmptySubsequences: false)
                        if let first = parts.first.flatMap({ Int64($0) }) { start = first }
                        if parts.count > 1, let last = Int64(parts[1]) { end = min(last, total - 1) }
                    }
                }
                guard start >= 0, start < total, start <= end else {
                    connection.send(content: Data("HTTP/1.1 416 Range Not Satisfiable\r\nContent-Length: 0\r\nConnection: close\r\n\r\n".utf8),
                                    completion: .contentProcessed { _ in connection.cancel() })
                    return
                }
                let loggedRange = LoggedRange(start: start, end: end)
                let index = self.lock.withLock { () -> Int in
                    self.logged.append(loggedRange)
                    self.held.append(connection)
                    return self.logged.count
                }
                self.onRangeReceived?(loggedRange, index)
                let behavior = self.behaviorForRange(loggedRange, index)
                let body = self.slicePayload(start: start, end: end)
                let head = "HTTP/1.1 206 Partial Content\r\nContent-Type: video/x-matroska\r\nAccept-Ranges: bytes\r\n"
                    + "Content-Range: bytes \(start)-\(end)/\(total)\r\nContent-Length: \(body.count)\r\nConnection: close\r\n\r\n"

                switch behavior {
                case .immediate:
                    self.lock.withLock { self.served += Int64(body.count) }
                    connection.send(content: Data(head.utf8) + body, contentContext: .finalMessage, isComplete: true,
                                    completion: .contentProcessed { _ in })
                case .delayHeadersAndBody(let delay):
                    self.queue.asyncAfter(deadline: .now() + delay) { [weak self] in
                        guard let self, !self.isStopped() else { connection.cancel(); return }
                        self.lock.withLock { self.served += Int64(body.count) }
                        connection.send(content: Data(head.utf8) + body, contentContext: .finalMessage, isComplete: true,
                                        completion: .contentProcessed { _ in })
                    }
                case .trickle(let sliceCount, let interval):
                    let count = max(1, min(sliceCount, body.count))
                    let baseSize = body.count / count
                    connection.send(content: Data(head.utf8), contentContext: .defaultMessage, isComplete: true,
                                    completion: .contentProcessed { [weak self] err in
                        guard let self, err == nil, !self.isStopped() else { connection.cancel(); return }
                        func sendSlice(_ i: Int) {
                            guard !self.isStopped() else { connection.cancel(); return }
                            let lo = i * baseSize
                            let hi = (i == count - 1) ? body.count : (i + 1) * baseSize
                            let piece = body.subdata(in: lo..<hi)
                            let isLast = (i == count - 1)
                            self.lock.withLock { self.served += Int64(piece.count) }
                            connection.send(content: piece,
                                            contentContext: isLast ? .finalMessage : .defaultMessage,
                                            isComplete: true,
                                            completion: .contentProcessed { err in
                                if err != nil || isLast { return }
                                self.queue.asyncAfter(deadline: .now() + interval) { sendSlice(i + 1) }
                            })
                        }
                        sendSlice(0)
                    })
                case .stallBeforeHeaders:
                    break
                case .headersThenZeroBytesStall(let onHeadersSent):
                    connection.send(content: Data(head.utf8), contentContext: .defaultMessage, isComplete: true,
                                    completion: .contentProcessed { _ in onHeadersSent?() })
                case .httpError(let status):
                    let errHead = "HTTP/1.1 \(status) Error\r\nContent-Length: 0\r\nConnection: close\r\n\r\n"
                    connection.send(content: Data(errHead.utf8), contentContext: .finalMessage, isComplete: true,
                                    completion: .contentProcessed { _ in })
                case .headersThenGatedBody(let gate):
                    connection.send(content: Data(head.utf8), contentContext: .defaultMessage, isComplete: true,
                                    completion: .contentProcessed { [weak self] err in
                        guard let self, err == nil, !self.isStopped() else { return }
                        DispatchQueue.global(qos: .utility).async { [weak self] in
                            _ = gate.wait(timeout: .now() + .seconds(30))
                            guard let self, !self.isStopped() else { return }
                            self.lock.withLock { self.served += Int64(body.count) }
                            connection.send(content: body, contentContext: .finalMessage, isComplete: true,
                                            completion: .contentProcessed { _ in })
                        }
                    })
                case .gatedOneByteTrickle(let gate, let maxAdditionalBytes):
                    let firstByte = body.subdata(in: 0..<1)
                    self.lock.withLock { self.served += 1 }
                    connection.send(content: Data(head.utf8) + firstByte, contentContext: .defaultMessage, isComplete: true,
                                    completion: .contentProcessed { [weak self] err in
                        guard let self, err == nil, !self.isStopped() else { return }
                        DispatchQueue.global(qos: .utility).async { [weak self] in
                            var pos = 1
                            let limit = min(body.count, 1 + maxAdditionalBytes)
                            while pos < limit {
                                _ = gate.wait(timeout: .now() + .seconds(30))
                                guard let self, !self.isStopped() else { return }
                                let piece = body.subdata(in: pos..<(pos + 1))
                                pos += 1
                                self.lock.withLock { self.served += 1 }
                                let sem = DispatchSemaphore(value: 0)
                                connection.send(content: piece, contentContext: .defaultMessage, isComplete: true,
                                                completion: .contentProcessed { _ in sem.signal() })
                                _ = sem.wait(timeout: .now() + .seconds(5))
                            }
                        }
                    })
                case .partialBodyThenStall(let initialBytes, let secondBytes, let secondGate):
                    let firstLen = min(max(1, initialBytes), body.count)
                    let firstPart = body.subdata(in: 0..<firstLen)
                    self.lock.withLock { self.served += Int64(firstPart.count) }
                    connection.send(content: Data(head.utf8) + firstPart, contentContext: .defaultMessage, isComplete: true,
                                    completion: .contentProcessed { [weak self] err in
                        guard let self, err == nil, !self.isStopped() else { return }
                        guard secondBytes > 0, firstLen < body.count else { return }
                        let secondLen = min(secondBytes, body.count - firstLen)
                        let secondPart = body.subdata(in: firstLen..<(firstLen + secondLen))
                        if let secondGate {
                            DispatchQueue.global(qos: .utility).async { [weak self] in
                                _ = secondGate.wait(timeout: .now() + .seconds(30))
                                guard let self, !self.isStopped() else { return }
                                self.lock.withLock { self.served += Int64(secondPart.count) }
                                connection.send(content: secondPart, contentContext: .defaultMessage, isComplete: true,
                                                completion: .contentProcessed { _ in })
                            }
                        }
                    })
                }
            }
        }
    }

    private final class RangeServer: @unchecked Sendable {
        private let lock = NSLock()
        private var served = 0
        private var requests = 0
        private var seenAuthorization: [String] = []
        private let listener: NWListener
        private let data: Data
        private let queue = DispatchQueue(label: "loopback.range.server")

        var bytesServed: Int { lock.withLock { served } }
        var requestCount: Int { lock.withLock { requests } }
        var authorizations: [String] { lock.withLock { seenAuthorization } }

        init(data: Data) throws {
            self.data = data
            let parameters = NWParameters.tcp
            parameters.requiredInterfaceType = .loopback
            listener = try NWListener(using: parameters, on: SyntheticFixturePorts.nextFramePort())
        }

        func start() async throws -> UInt16 {
            listener.newConnectionHandler = { [weak self] connection in self?.handle(connection) }
            return try await withCheckedThrowingContinuation { continuation in
                let once = NSLock()
                var finished = false
                listener.stateUpdateHandler = { [weak self] state in
                    once.lock(); defer { once.unlock() }
                    guard !finished, let self else { return }
                    switch state {
                    case .ready:
                        finished = true
                        continuation.resume(returning: self.listener.port?.rawValue ?? 0)
                    case .failed(let error):
                        finished = true
                        continuation.resume(throwing: error)
                    default: break
                    }
                }
                listener.start(queue: queue)
            }
        }

        func stop() { listener.cancel() }

        private func handle(_ connection: NWConnection) {
            connection.start(queue: queue)
            connection.receive(minimumIncompleteLength: 1, maximumLength: 16 * 1024) { [weak self] request, _, _, _ in
                guard let self, let request, let text = String(data: request, encoding: .utf8) else { connection.cancel(); return }
                var start = 0, end = self.data.count - 1
                var authorization = ""
                for line in text.split(separator: "\r\n") {
                    let lower = line.lowercased()
                    if lower.hasPrefix("range: bytes=") {
                        let parts = line.dropFirst("range: bytes=".count).split(separator: "-", omittingEmptySubsequences: false)
                        if let first = parts.first.flatMap({ Int($0) }) { start = first }
                        if parts.count > 1, let last = Int(parts[1]) { end = min(last, self.data.count - 1) }
                    }
                    if lower.hasPrefix("authorization:") { authorization = String(line.dropFirst("authorization:".count)).trimmingCharacters(in: .whitespaces) }
                }
                guard start < self.data.count, start <= end else {
                    connection.send(content: Data("HTTP/1.1 416 Range Not Satisfiable\\r\\nContent-Length: 0\\r\\nConnection: close\\r\\n\\r\\n".utf8),
                                    completion: .contentProcessed { _ in connection.cancel() })
                    return
                }
                let body = self.data.subdata(in: start..<(end + 1))
                self.lock.withLock { self.served += body.count; self.requests += 1; self.seenAuthorization.append(authorization) }
                var head = "HTTP/1.1 206 Partial Content\r\nContent-Type: video/mp4\r\nAccept-Ranges: bytes\r\n"
                head += "Content-Range: bytes \(start)-\(end)/\(self.data.count)\r\nContent-Length: \(body.count)\r\nConnection: close\r\n\r\n"
                connection.send(content: Data(head.utf8) + body, completion: .contentProcessed { _ in connection.cancel() })
            }
        }
    }

    private struct LoopbackDrive: RemoteDriveResolving {
        let url: URL
        func owns(_ url: URL) -> Bool { url == self.url }
        func driveID(of url: URL) -> String? { owns(url) ? "fixture" : nil }
        func resolveIfReady(_ source: MediaSource) async -> MediaSource? { try? await resolve(source) }
        func resolve(_ source: MediaSource) async throws -> MediaSource {
            var playable = source
            playable.headers = ["Authorization": "Bearer fixture-token"]
            return playable
        }
    }

    /// Plain mpeg4 in MP4 puts the index (moov) at the end of the file; Matroska keeps its cues at the end.
    @Test(.enabled(if: ArtworkTestSupport.hasFFmpeg), arguments: ["mp4", "mkv"])
    func aLargeFileWithItsIndexAtTheEndYieldsAFrameWithinTheByteBudget(container: String) async throws {
        let folder = try ArtworkTestSupport.scratchFolder("remote-loopback")
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appendingPathComponent("clip.\(container)")
        let ffmpeg = try #require(ArtworkTestSupport.ffmpeg)
        let made = try await BackendProcess.run(executable: ffmpeg, arguments: [
            "-hide_banner", "-loglevel", "error", "-y", "-f", "lavfi", "-i", "testsrc2=s=1280x720:d=120:r=25",
            "-c:v", "mpeg4", "-b:v", "3M", "-pix_fmt", "yuv420p", file.path], timeout: 120)
        #expect(made.status == 0, "ffmpeg: \(String(decoding: made.stderr, as: UTF8.self))")
        let bytes = try Data(contentsOf: file)
        #expect(bytes.count > 12 * 1024 * 1024, "the fixture must be larger than the byte budget")

        let server = try RangeServer(data: bytes)
        defer { server.stop() }
        let port = try await server.start()
        let url = try #require(URL(string: "http://127.0.0.1:\(port)/clip.\(container)"))
        let drive = LoopbackDrive(url: url)
        var source = MediaSource(url: url, kind: .url)
        source.driveID = "fixture"
        let outcome = await PosterFrameSampler.chooseRemote(from: source, drives: drive, tools: .locate(), pathAllowsSampling: { true })
        let choice = try #require(outcome.choice, "no frame: \(outcome)")
        #expect(choice.frame.width >= 64 && choice.frame.height >= 36)
        #expect(server.bytesServed <= 12 * 1024 * 1024, "served \(server.bytesServed) bytes")
        #expect(server.requestCount <= 24, "made \(server.requestCount) requests")
        #expect(server.authorizations.allSatisfy { $0 == "Bearer fixture-token" } && server.requestCount > 0)
    }

    // MARK: - T26: slow cloud drive reads, stall rule, single-seek, -threads 1, 12/24 MiB budget

    private static func makeGeneratedVideo(at file: URL, seconds: Int, size: String, rate: Int,
                                           bitrate: String, extraFilter: String? = nil,
                                           attachment: URL? = nil) async throws -> Data {
        let ffmpeg = try #require(ArtworkTestSupport.ffmpeg)
        var args = ["-hide_banner", "-loglevel", "error", "-y"]
        if let extraFilter {
            args += ["-filter_complex", extraFilter]
        } else {
            args += ["-f", "lavfi", "-i", "testsrc2=s=\(size):d=\(seconds):r=\(rate)"]
        }
        args += ["-c:v", "mpeg4", "-b:v", bitrate, "-pix_fmt", "yuv420p"]
        if let attachment {
            args += ["-attach", attachment.path, "-metadata:s:t", "mimetype=application/octet-stream"]
        }
        args.append(file.path)
        let made = try await BackendProcess.run(executable: ffmpeg, arguments: args, timeout: 120)
        #expect(made.status == 0, "ffmpeg: \(String(decoding: made.stderr, as: UTF8.self))")
        return try Data(contentsOf: file)
    }

    @Test(.enabled(if: ArtworkTestSupport.hasFFmpeg), .timeLimit(.minutes(1)))
    func slowDriveOverThreeSecondsPerRangeStillYieldsAFrame() async throws {
        let folder = try ArtworkTestSupport.scratchFolder("t26-slow-per-range")
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appendingPathComponent("clip.mkv")
        let bytes = try await Self.makeGeneratedVideo(at: file, seconds: 12, size: "320x240", rate: 10, bitrate: "400k")
        #expect(bytes.count > 512 * 1024, "fixture must span at least two 512 KiB chunks")

        // Every new range takes 3.2 s (> old 3.0 s frameTimeout) before delivering headers and body.
        let server = try ScriptedRangeServer(data: bytes) { _, _ in
            .delayHeadersAndBody(3.2)
        }
        defer { server.stop() }
        let port = try await server.start()
        let url = try #require(URL(string: "http://127.0.0.1:\(port)/slow.mkv"))
        var source = MediaSource(url: url, kind: .url)
        source.driveID = "fixture"

        let result = await PosterFrameSampler.chooseRemoteDetailed(
            from: source, drives: LoopbackDrive(url: url), tools: .locate(),
            allowMetered: true, pathAllowsSampling: { true }
        )
        let choice = try #require(result.choice, "slow drive (>3 s/range) must yield a frame: \(result.outcome)")
        #expect(choice.frame.width >= 64 && choice.frame.height >= 36)
        #expect(result.failure == nil)
        #expect(server.requestCount >= 2)
    }

    @Test(.enabled(if: ArtworkTestSupport.hasFFmpeg), .timeLimit(.minutes(1)))
    func slowSteadyFrameClusterOverTenSecondsStillYieldsAFrame() async throws {
        let folder = try ArtworkTestSupport.scratchFolder("t26-slow-trickle")
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appendingPathComponent("clip.mkv")
        // Use a high-bitrate fixture (> 5 MiB) so the 12 % keyframe sits strictly past chunk 0 (512 KiB).
        let bytes = try await Self.makeGeneratedVideo(at: file, seconds: 15, size: "1280x720", rate: 25, bitrate: "3M")
        #expect(bytes.count > 5_000_000, "fixture must place the 12 % cluster strictly past chunk 0")

        let tailStart = Int64(bytes.count) - 512 * 1024
        let trickledMiddle = OSAllocatedUnfairLock(initialState: false)
        // Head and tail arrive immediately; the first middle cluster chunk trickles steadily over ~10.5 s
        // (22 slices * 0.5 s = 10.5 s > old 10 s defaultRemoteDeadline), never stalling for 12 s.
        let server = try ScriptedRangeServer(data: bytes) { range, _ in
            if range.start > 0 && range.start < tailStart {
                let firstMiddle = trickledMiddle.withLock { already -> Bool in
                    if already { return false }
                    already = true
                    return true
                }
                if firstMiddle { return .trickle(sliceCount: 22, interval: 0.5) }
            }
            return .immediate
        }
        defer { server.stop() }
        let port = try await server.start()
        let url = try #require(URL(string: "http://127.0.0.1:\(port)/trickle.mkv"))
        var source = MediaSource(url: url, kind: .url)
        source.driveID = "fixture"

        let started = ContinuousClock.now
        let result = await PosterFrameSampler.chooseRemoteDetailed(
            from: source, drives: LoopbackDrive(url: url), tools: .locate(),
            allowMetered: true, pathAllowsSampling: { true }
        )
        let elapsed = ContinuousClock.now - started
        let choice = try #require(result.choice, "steady >10 s cluster delivery must yield a frame: \(result.outcome)")
        #expect(choice.frame.width >= 64 && choice.frame.height >= 36)
        #expect(trickledMiddle.withLock { $0 }, "middle cluster chunk must have been trickled")
        #expect(elapsed >= .seconds(10), "trickled delivery should exceed the old 10 s deadline")
    }

    @Test(.enabled(if: ArtworkTestSupport.hasFFmpeg), .timeLimit(.minutes(1)))
    func stallAfterBytesTimesOutAtTwelveSecondsOfSilenceNotEarlierNotLater() async throws {
        // Part 1: Deterministic injected-clock / sleeper proof at exact 12 s stall rule.
        let payload = Data(repeating: 0x55, count: 1_048_576)
        let secondChunkGate = DispatchSemaphore(value: 0)
        defer { secondChunkGate.signal() }
        let server = try ScriptedRangeServer(data: payload) { _, _ in
            .partialBodyThenStall(initialBytes: 4096, secondBytes: 4096, secondGate: secondChunkGate)
        }
        defer { server.stop() }
        let port = try await server.start()
        let url = try #require(URL(string: "http://127.0.0.1:\(port)/stall-after-bytes.mkv"))
        var source = MediaSource(url: url, kind: .url)
        source.driveID = "fixture"

        let clock = FakeArtworkClock(Date(timeIntervalSince1970: 1_800_000_000))
        let sleeper = ScriptedSleeper()
        let first4K = DispatchSemaphore(value: 0)
        let second8K = DispatchSemaphore(value: 0)
        let milestones = OSAllocatedUnfairLock(initialState: (saw4K: false, saw8K: false))
        let readTask = Task {
            await PosterFrameSampler.chooseRemoteDetailed(
                from: source, drives: LoopbackDrive(url: url), tools: .locate(),
                allowMetered: true,
                deadline: PosterFrameSampler.defaultRemoteDeadline,
                stallTimeout: PosterFrameSampler.defaultRemoteStallTimeout,
                pathAllowsSampling: { true },
                clock: { clock.now() },
                sleep: { try await sleeper.sleep($0) },
                onBytesReceived: { total in
                    let (sig4K, sig8K) = milestones.withLock { m -> (Bool, Bool) in
                        var s4 = false, s8 = false
                        if total >= 4096 && !m.saw4K { m.saw4K = true; s4 = true }
                        if total >= 8192 && !m.saw8K { m.saw8K = true; s8 = true }
                        return (s4, s8)
                    }
                    if sig4K { first4K.signal() }
                    if sig8K { second8K.signal() }
                }
            )
        }

        // Wait until first 4 KiB chunk actually arrived in URLSession AND its fresh 12 s watchdog is parked.
        let gotFirst4K = await Task.detached(priority: .userInitiated) {
            first4K.wait(timeout: .now() + .seconds(15)) == .success
        }.value
        #expect(gotFirst4K)
        await sleeper.waitForActive(1, matching: .seconds(12))
        #expect(sleeper.activeCount(matching: .seconds(45)) == 1)

        // Advance 11 s (< 12 s) and send a second 4 KiB chunk: previous 12 s watchdog is cancelled and re-armed.
        let startedBeforeSecond = sleeper.startedCount(matching: .seconds(12))
        let cancelledBeforeSecond = sleeper.cancelledCount(matching: .seconds(12))
        clock.advance(seconds: 11)
        secondChunkGate.signal()
        let gotSecond8K = await Task.detached(priority: .userInitiated) {
            second8K.wait(timeout: .now() + .seconds(15)) == .success
        }.value
        #expect(gotSecond8K)
        #expect(sleeper.cancelledCount(matching: .seconds(12)) >= cancelledBeforeSecond + 1,
                "receiving bytes after 11 s must reset the 12 s stall timer, not time out early")
        await sleeper.waitForStarted(startedBeforeSecond + 1, matching: .seconds(12))
        await sleeper.waitForActive(1, matching: .seconds(12))

        // Now 12 s of complete silence elapses -> firing the active 12 s stall timer ends the read as `.timedOut`.
        clock.advance(seconds: 12)
        sleeper.fireAll(matching: .seconds(12))
        let result = await readTask.value
        #expect(result.failure == .timedOut)
        #expect(result.bytesRead >= 8192)
        #expect(server.requestCount == 1, "a stall must stop the read without issuing extra range requests")

        // Part 2: Real-clock scaled verification (500 ms stall): bytes spaced 250 ms apart survive, then silence times out.
        let gate2 = DispatchSemaphore(value: 0)
        defer { gate2.signal() }
        let realServer = try ScriptedRangeServer(data: payload) { _, _ in
            .partialBodyThenStall(initialBytes: 4096, secondBytes: 4096, secondGate: gate2)
        }
        defer { realServer.stop() }
        let port2 = try await realServer.start()
        let url2 = try #require(URL(string: "http://127.0.0.1:\(port2)/stall-scaled.mkv"))
        var source2 = MediaSource(url: url2, kind: .url)
        source2.driveID = "fixture"
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 0.25) { gate2.signal() }
        let scaled = await PosterFrameSampler.chooseRemoteDetailed(
            from: source2, drives: LoopbackDrive(url: url2), tools: .locate(),
            allowMetered: true, deadline: .seconds(10), stallTimeout: .milliseconds(500),
            pathAllowsSampling: { true }
        )
        #expect(scaled.failure == .timedOut)
        #expect(scaled.bytesRead >= 8192)
    }

    @Test(.enabled(if: ArtworkTestSupport.hasFFmpeg), .timeLimit(.minutes(1)))
    func noHeadersHeadersWithoutBodyAndOverallFortyFiveSecondCapClassifyCleanly() async throws {
        #expect(PosterFrameSampler.defaultRemoteDeadline == .seconds(45))
        #expect(PosterFrameSampler.defaultRemoteStallTimeout == .seconds(12))
        #expect(PosterFrameSampler.defaultCachedBytesDeadline == .seconds(10))

        let payload = Data(repeating: 0x33, count: 1_048_576)

        // (a) No headers within 12 s -> `.timedOut` with 0 bytes read.
        do {
            let server = try ScriptedRangeServer(data: payload) { _, _ in .stallBeforeHeaders }
            defer { server.stop() }
            let port = try await server.start()
            let url = try #require(URL(string: "http://127.0.0.1:\(port)/no-headers.mkv"))
            var source = MediaSource(url: url, kind: .url)
            source.driveID = "fixture"
            let clock = FakeArtworkClock(Date(timeIntervalSince1970: 1_800_000_000))
            let sleeper = ScriptedSleeper()
            let task = Task {
                await PosterFrameSampler.chooseRemoteDetailed(
                    from: source, drives: LoopbackDrive(url: url), tools: .locate(),
                    allowMetered: true, pathAllowsSampling: { true },
                    clock: { clock.now() }, sleep: { try await sleeper.sleep($0) }
                )
            }
            await sleeper.waitForActive(1, matching: .seconds(12))
            #expect(sleeper.activeCount(matching: .seconds(8)) == 0)
            clock.advance(seconds: 12)
            sleeper.fireAll(matching: .seconds(12))
            let result = await task.value
            #expect(result.failure == .timedOut)
            #expect(result.bytesRead == 0)
        }

        // (b) whole:F4 unified 12 s silence rule:
        //     Head sends 206 headers and zero body bytes ever -> NO 8 s cutoff; classifies as `.noData` at 12 s.
        //     Tested with exact injected-clock 12 s (no 8 s timer) through `RemotePosterByteSource` +
        //     `RemotePosterChunkTransfer.deliverResponseForTesting`, AND end-to-end through `chooseRemoteDetailed`.
        do {
            let server = try ScriptedRangeServer(data: payload) { _, _ in .stallBeforeHeaders }
            defer { server.stop() }
            let port = try await server.start()
            let url = try #require(URL(string: "http://127.0.0.1:\(port)/delegate-12s-nodata.mkv"))
            var source = MediaSource(url: url, kind: .url)
            source.driveID = "fixture"
            let clock = FakeArtworkClock(Date(timeIntervalSince1970: 1_800_000_000))
            let sleeper = ScriptedSleeper()
            let config = BoundedHTTPTransfer.hardenedConfiguration(timeout: 60)
            let readState = RemotePosterReadState()
            let transferRef = OSAllocatedUnfairLock<RemotePosterChunkTransfer?>(initialState: nil)
            let byteSource = try #require(RemotePosterByteSource(
                source: source,
                stallTimeout: 12,
                stopAfterTimeout: true,
                clock: { clock.now() },
                sleep: { try await sleeper.sleep($0) },
                readState: readState,
                transfer: { req, limit in
                    let transfer = RemotePosterChunkTransfer(
                        configuration: config, maximumBytes: limit,
                        stallTimeout: 12, firstByteNoDataTimeout: nil,
                        clock: { clock.now() }, sleep: { try await sleeper.sleep($0) },
                        onHeadersExpectingBody: { reqPrefix, at in
                            readState.noteHeadersExpectingBody(requiredPrefix: reqPrefix, at: at)
                        },
                        onHeadersMetrics: { start, elapsed in
                            readState.noteHeadersMetrics(responseStartDate: start, elapsed: elapsed)
                        },
                        onBytesReceived: { readState.addBytes($0) }
                    )
                    transferRef.withLock { $0 = transfer }
                    return try await transfer.run(req)
                }
            ))
            let readTask = Task { await byteSource.read(at: 0) }
            await sleeper.waitForActive(1, matching: .seconds(12))
            let http206 = try #require(HTTPURLResponse(
                url: url, statusCode: 206, httpVersion: "HTTP/1.1",
                headerFields: ["Content-Range": "bytes 0-524287/1048576", "Content-Length": "524288"]
            ))
            let transfer = try #require(transferRef.withLock { $0 })
            transfer.deliverResponseForTesting(http206)
            await sleeper.waitForStarted(2, matching: .seconds(12))
            await sleeper.waitForActive(1, matching: .seconds(12))
            // Advance past the old 8 s window -> NO 8 s timer exists, read stays alive!
            clock.advance(seconds: 8)
            #expect(sleeper.activeCount(matching: .seconds(8)) == 0, "drive-browser path must not arm an 8 s timer")
            #expect(sleeper.activeCount(matching: .seconds(12)) == 1)
            #expect(sleeper.cancelledCount(matching: .seconds(12)) == 1)
            // At 12 s of silence with zero bytes ever delivered -> `.noData`.
            clock.advance(seconds: 4)
            sleeper.fireAll(matching: .seconds(12))
            #expect(await readTask.value == nil)
            #expect(await byteSource.lastFailureKind == .noData)
            #expect(readState.snapshot().bytesRead == 0)

            // End-to-end loopback `chooseRemoteDetailed` with headers-then-zero-bytes stall -> `.noData`.
            let e2eServer = try ScriptedRangeServer(data: payload) { _, _ in .headersThenZeroBytesStall() }
            defer { e2eServer.stop() }
            let e2ePort = try await e2eServer.start()
            let e2eURL = try #require(URL(string: "http://127.0.0.1:\(e2ePort)/head-e2e-nodata.mkv"))
            var e2eSource = MediaSource(url: e2eURL, kind: .url)
            e2eSource.driveID = "fixture"
            let e2eResult = await PosterFrameSampler.chooseRemoteDetailed(
                from: e2eSource, drives: LoopbackDrive(url: e2eURL), tools: .locate(),
                allowMetered: true, deadline: .seconds(3), stallTimeout: .milliseconds(350),
                pathAllowsSampling: { true }
            )
            #expect(e2eResult.failure == .noData)
            #expect(e2eResult.bytesRead == 0)
        }

        //     Overall deadline expiring before 12 s after headers -> `.timedOut`, never `.noData`.
        do {
            let server = try ScriptedRangeServer(data: payload) { _, _ in .headersThenZeroBytesStall() }
            defer { server.stop() }
            let port = try await server.start()
            let url = try #require(URL(string: "http://127.0.0.1:\(port)/headers-early-cap.mkv"))
            var source = MediaSource(url: url, kind: .url)
            source.driveID = "fixture"
            let earlyResult = await PosterFrameSampler.chooseRemoteDetailed(
                from: source, drives: LoopbackDrive(url: url), tools: .locate(),
                allowMetered: true, deadline: .milliseconds(300), stallTimeout: .seconds(12),
                pathAllowsSampling: { true }
            )
            #expect(earlyResult.failure == .timedOut)
            #expect(earlyResult.bytesRead == 0)
        }

        // (c) whole:F4 middle range after head delivered bytes:
        //     - Middle range sends headers and then nothing for 12 s -> `.timedOut` at 12 s (NOT `.noData`, NOT `.unavailable`).
        //     - Middle range whose first byte arrives at 10 s (past old 8 s, before 12 s) -> NOT a failure, yields a frame!
        do {
            let folder = try ArtworkTestSupport.scratchFolder("t26-middle-12s-rule")
            defer { try? FileManager.default.removeItem(at: folder) }
            let clip = folder.appendingPathComponent("clip.mkv")
            let bytes = try await Self.makeGeneratedVideo(at: clip, seconds: 30, size: "640x360", rate: 15, bitrate: "1200k")
            #expect(bytes.count > 2_500_000)
            let tailStart = Int64(bytes.count) - 2 * 512 * 1024

            // (c1) Middle range sends 206 headers then 0 body bytes -> `.timedOut` at 12 s.
            let midStallHit = DispatchSemaphore(value: 0)
            let stallServer = try ScriptedRangeServer(
                data: bytes,
                behaviorForRange: { range, _ in
                    if range.start == 0 || range.start >= tailStart { return .immediate }
                    return .headersThenZeroBytesStall(onHeadersSent: { midStallHit.signal() })
                }
            )
            defer { stallServer.stop() }
            let stallPort = try await stallServer.start()
            let stallURL = try #require(URL(string: "http://127.0.0.1:\(stallPort)/mid-headers-stall.mkv"))
            var stallSource = MediaSource(url: stallURL, kind: .url)
            stallSource.driveID = "fixture"

            let stallClock = FakeArtworkClock(Date(timeIntervalSince1970: 1_800_000_000))
            let stallSleeper = ScriptedSleeper()
            let stallTask = Task {
                await PosterFrameSampler.chooseRemoteDetailed(
                    from: stallSource, drives: LoopbackDrive(url: stallURL), tools: .locate(),
                    allowMetered: true, pathAllowsSampling: { true },
                    clock: { stallClock.now() }, sleep: { try await stallSleeper.sleep($0) }
                )
            }
            let sawMidStall = await Task.detached(priority: .userInitiated) {
                midStallHit.wait(timeout: .now() + .seconds(15)) == .success
            }.value
            #expect(sawMidStall)
            await stallSleeper.waitForActive(1, matching: .seconds(12))
            stallClock.advance(seconds: 8)
            await stallSleeper.waitForActive(1, matching: .seconds(12))
            #expect(stallSleeper.activeCount(matching: .seconds(8)) == 0)
            #expect(stallSleeper.activeCount(matching: .seconds(45)) == 1, "read must stay alive past old 8 s window")
            stallClock.advance(seconds: 4)
            await stallSleeper.waitForActive(1, matching: .seconds(12))
            stallSleeper.fireAll(matching: .seconds(12))
            let stallResult = await stallTask.value
            #expect(stallResult.failure == .timedOut, "middle range headers + 12 s silence after head bytes must be .timedOut")
            #expect(stallResult.bytesRead >= 524_288)

            // (c2) Middle range sends 206 headers immediately and first byte arrives at t=10 s -> succeeds!
            let midBodyGate = DispatchSemaphore(value: 0)
            defer { midBodyGate.signal() }
            let midTenHit = DispatchSemaphore(value: 0)
            let gatedOnce = OSAllocatedUnfairLock(initialState: false)
            let tenSecServer = try ScriptedRangeServer(
                data: bytes,
                onRangeReceived: { range, _ in
                    if range.start > 0 && range.start < tailStart { midTenHit.signal() }
                },
                behaviorForRange: { range, _ in
                    if range.start > 0 && range.start < tailStart {
                        let first = gatedOnce.withLock { already -> Bool in
                            if already { return false }
                            already = true
                            return true
                        }
                        if first { return .headersThenGatedBody(gate: midBodyGate) }
                    }
                    return .immediate
                }
            )
            defer { tenSecServer.stop() }
            let tenPort = try await tenSecServer.start()
            let tenURL = try #require(URL(string: "http://127.0.0.1:\(tenPort)/mid-10s-first-byte.mkv"))
            var tenSource = MediaSource(url: tenURL, kind: .url)
            tenSource.driveID = "fixture"

            let tenClock = FakeArtworkClock(Date(timeIntervalSince1970: 1_800_000_000))
            let tenSleeper = ScriptedSleeper()
            let tenTask = Task {
                await PosterFrameSampler.chooseRemoteDetailed(
                    from: tenSource, drives: LoopbackDrive(url: tenURL), tools: .locate(),
                    allowMetered: true, pathAllowsSampling: { true },
                    clock: { tenClock.now() }, sleep: { try await tenSleeper.sleep($0) }
                )
            }
            let sawMidTen = await Task.detached(priority: .userInitiated) {
                midTenHit.wait(timeout: .now() + .seconds(15)) == .success
            }.value
            #expect(sawMidTen)
            await tenSleeper.waitForActive(1, matching: .seconds(12))
            // Advance 10 s (> old 8 s window, < 12 s silence rule), confirm still waiting, then deliver body.
            tenClock.advance(seconds: 10)
            await tenSleeper.waitForActive(1, matching: .seconds(12))
            #expect(tenSleeper.activeCount(matching: .seconds(8)) == 0)
            #expect(tenSleeper.activeCount(matching: .seconds(45)) == 1, "read must stay alive at t=10 s")
            midBodyGate.signal()
            let tenResult = await tenTask.value
            #expect(tenResult.choice != nil, "first byte at 10 s (< 12 s) must NOT fail")
            #expect(tenResult.failure == nil)
        }

        // (d) Overall 45 s cap stops a slow transfer as `.timedOut` even when the stall timer has not fired.
        do {
            let server = try ScriptedRangeServer(data: payload) { _, _ in
                .partialBodyThenStall(initialBytes: 4096, secondBytes: 0, secondGate: nil)
            }
            defer { server.stop() }
            let port = try await server.start()
            let url = try #require(URL(string: "http://127.0.0.1:\(port)/cap-45s.mkv"))
            var source = MediaSource(url: url, kind: .url)
            source.driveID = "fixture"
            let clock = FakeArtworkClock(Date(timeIntervalSince1970: 1_800_000_000))
            let sleeper = ScriptedSleeper()
            let task = Task {
                await PosterFrameSampler.chooseRemoteDetailed(
                    from: source, drives: LoopbackDrive(url: url), tools: .locate(),
                    allowMetered: true, pathAllowsSampling: { true },
                    clock: { clock.now() }, sleep: { try await sleeper.sleep($0) }
                )
            }
            await sleeper.waitForStarted(2, matching: .seconds(12))
            await sleeper.waitForActive(1, matching: .seconds(45))
            clock.advance(seconds: 45)
            sleeper.fireAll(matching: .seconds(45))
            let result = await task.value
            #expect(result.failure == .timedOut)
            #expect(result.bytesRead >= 4096)
        }
    }

    @Test(.enabled(if: ArtworkTestSupport.hasFFmpeg), .timeLimit(.minutes(1)))
    func secondPositionIsReadOnlyWhenFirstPositionWasRejectedByScorer() async throws {
        let folder = try ArtworkTestSupport.scratchFolder("t26-second-position")
        defer { try? FileManager.default.removeItem(at: folder) }

        // (a) First position (12 % = 1.2 s) is black and rejected by PosterFrameScorer -> 45 % (4.5 s) IS read.
        let blackThenGood = folder.appendingPathComponent("black-then-good.mkv")
        let blackGoodBytes = try await Self.makeGeneratedVideo(
            at: blackThenGood, seconds: 10, size: "320x240", rate: 10, bitrate: "400k",
            extraFilter: "color=c=black:s=320x240:d=3:r=10[a];testsrc2=s=320x240:d=7:r=10[b];[a][b]concat=n=2:v=1:a=0,format=yuv420p"
        )
        let serverA = try ScriptedRangeServer(data: blackGoodBytes)
        defer { serverA.stop() }
        let portA = try await serverA.start()
        let urlA = try #require(URL(string: "http://127.0.0.1:\(portA)/rejected-first.mkv"))
        var sourceA = MediaSource(url: urlA, kind: .url)
        sourceA.driveID = "fixture"
        let resultA = await PosterFrameSampler.chooseRemoteDetailed(
            from: sourceA, drives: LoopbackDrive(url: urlA), tools: .locate(),
            allowMetered: true, pathAllowsSampling: { true }
        )
        let choiceA = try #require(resultA.choice, "must fall through to second position after black frame rejection")
        #expect(abs(choiceA.position - 4.5) < 0.25, "expected second position ~4.5 s, got \(choiceA.position)")
        #expect(choiceA.candidates.count == 2)
        #expect(choiceA.candidates[0].score?.rejection == .nearBlack)
        #expect(choiceA.candidates[1].score?.isAcceptable == true)

        // (b) First position (12 %) stalls/times out -> read ends with ZERO follow-up request for 45 %.
        let multiChunk = folder.appendingPathComponent("multi-chunk.mkv")
        let multiBytes = try await Self.makeGeneratedVideo(
            at: multiChunk, seconds: 30, size: "640x360", rate: 15, bitrate: "1200k"
        )
        #expect(multiBytes.count > 2_500_000, "fixture must place 12 % and 45 % in separate 512 KiB chunks")
        let tailStart = Int64(multiBytes.count) - 2 * 512 * 1024
        let middleHit = DispatchSemaphore(value: 0)
        let serverB = try ScriptedRangeServer(
            data: multiBytes,
            onRangeReceived: { range, _ in
                if range.start > 0 && range.start < tailStart { middleHit.signal() }
            },
            behaviorForRange: { range, _ in
                if range.start == 0 || range.start >= tailStart { return .immediate }
                return .stallBeforeHeaders
            }
        )
        defer { serverB.stop() }
        let portB = try await serverB.start()
        let urlB = try #require(URL(string: "http://127.0.0.1:\(portB)/timeout-first.mkv"))
        var sourceB = MediaSource(url: urlB, kind: .url)
        sourceB.driveID = "fixture"

        let clock = FakeArtworkClock(Date(timeIntervalSince1970: 1_800_000_000))
        let sleeper = ScriptedSleeper()
        let taskB = Task {
            await PosterFrameSampler.chooseRemoteDetailed(
                from: sourceB, drives: LoopbackDrive(url: urlB), tools: .locate(),
                allowMetered: true, pathAllowsSampling: { true },
                clock: { clock.now() }, sleep: { try await sleeper.sleep($0) }
            )
        }
        let hitMiddle = await Task.detached(priority: .userInitiated) {
            middleHit.wait(timeout: .now() + .seconds(15)) == .success
        }.value
        #expect(hitMiddle, "first frame position (12 %) must reach a middle range after ffprobe succeeds")
        await sleeper.waitForActive(1, matching: .seconds(12))
        clock.advance(seconds: 12)
        sleeper.fireAll(matching: .seconds(12))

        let resultB = await taskB.value
        #expect(resultB.failure == .timedOut)
        let middleRanges = serverB.loggedRanges.filter { $0.start > 0 && $0.start < tailStart }
        #expect(middleRanges.count == 1,
                "timed-out first position must not trigger a second far seek; saw middle ranges: \(middleRanges)")
    }

    @Test(.enabled(if: ArtworkTestSupport.hasFFmpeg), .timeLimit(.minutes(1)))
    func singleDecoderThreadDoesNotGrowBytesRequestedForOneFrame() async throws {
        let folder = try ArtworkTestSupport.scratchFolder("t26-single-thread")
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appendingPathComponent("clip.mkv")
        let bytes = try await Self.makeGeneratedVideo(
            at: file, seconds: 30, size: "640x360", rate: 15, bitrate: "1200k"
        )
        #expect(bytes.count > 2_500_000)

        let serverMulti = try ScriptedRangeServer(data: bytes)
        defer { serverMulti.stop() }
        let portMulti = try await serverMulti.start()
        let urlMulti = try #require(URL(string: "http://127.0.0.1:\(portMulti)/multi.mkv"))
        var srcMulti = MediaSource(url: urlMulti, kind: .url)
        srcMulti.driveID = "fixture"
        let resMulti = await PosterFrameSampler.chooseRemoteDetailed(
            from: srcMulti, drives: LoopbackDrive(url: urlMulti), tools: .locate(),
            allowMetered: true, singleDecoderThread: false, pathAllowsSampling: { true }
        )
        #expect(resMulti.choice != nil)

        let serverSingle = try ScriptedRangeServer(data: bytes)
        defer { serverSingle.stop() }
        let portSingle = try await serverSingle.start()
        let urlSingle = try #require(URL(string: "http://127.0.0.1:\(portSingle)/single.mkv"))
        var srcSingle = MediaSource(url: urlSingle, kind: .url)
        srcSingle.driveID = "fixture"
        let resSingle = await PosterFrameSampler.chooseRemoteDetailed(
            from: srcSingle, drives: LoopbackDrive(url: urlSingle), tools: .locate(),
            allowMetered: true, singleDecoderThread: true, pathAllowsSampling: { true }
        )
        #expect(resSingle.choice != nil)
        #expect(serverSingle.bytesServed <= serverMulti.bytesServed,
                "single decoder thread requested \(serverSingle.bytesServed) bytes vs multi-thread \(serverMulti.bytesServed) bytes")
        #expect(serverSingle.requestCount <= serverMulti.requestCount,
                "single decoder thread made \(serverSingle.requestCount) requests vs multi-thread \(serverMulti.requestCount)")
    }

    @Test(.enabled(if: ArtworkTestSupport.hasFFmpeg), .timeLimit(.minutes(1)))
    func byteBudgetStopsAt12MiBBelow1GiBAndAllowsUpTo24MiBAt1Point5GiB() async throws {
        let folder = try ArtworkTestSupport.scratchFolder("t26-budget")
        defer { try? FileManager.default.removeItem(at: folder) }
        // Build an MKV with a 13 MiB attachment ahead of the video clusters (mirroring real MKVs with embedded fonts).
        let attachment = folder.appendingPathComponent("fonts.bin")
        try Data(repeating: 0x2A, count: 13 * 1024 * 1024).write(to: attachment)
        let file = folder.appendingPathComponent("attached.mkv")
        let bytes = try await Self.makeGeneratedVideo(
            at: file, seconds: 4, size: "320x240", rate: 10, bitrate: "400k", attachment: attachment
        )
        #expect(bytes.count > 13 * 1024 * 1024)

        let size900MB: Int64 = 900_000_000
        let size1Point5GiB: Int64 = 1_610_612_736

        // 900 MB entry (< 1 GiB): capped at 12 MiB / 24 requests -> budget exhausted before reaching video clusters.
        let serverSmall = try ScriptedRangeServer(data: bytes, pretendedTotalLength: size900MB)
        defer { serverSmall.stop() }
        let portSmall = try await serverSmall.start()
        let urlSmall = try #require(URL(string: "http://127.0.0.1:\(portSmall)/900mb.mkv"))
        var srcSmall = MediaSource(url: urlSmall, kind: .url)
        srcSmall.driveID = "fixture"
        let resSmall = await PosterFrameSampler.chooseRemoteDetailed(
            from: srcSmall, drives: LoopbackDrive(url: urlSmall), tools: .locate(),
            allowMetered: true, fileSize: size900MB, pathAllowsSampling: { true }
        )
        #expect(resSmall.choice == nil)
        #expect(resSmall.failure == .budgetExhausted)
        #expect(serverSmall.bytesServed <= 12 * 1024 * 1024)
        #expect(serverSmall.requestCount <= 24)
        #expect(resSmall.bytesRead == serverSmall.bytesServed)

        // 1.5 GiB entry (>= 1 GiB): budget expands to 24 MiB / 48 requests -> reads past 12 MiB and decodes the frame.
        let serverLarge = try ScriptedRangeServer(data: bytes, pretendedTotalLength: size1Point5GiB)
        defer { serverLarge.stop() }
        let portLarge = try await serverLarge.start()
        let urlLarge = try #require(URL(string: "http://127.0.0.1:\(portLarge)/1500mib.mkv"))
        var srcLarge = MediaSource(url: urlLarge, kind: .url)
        srcLarge.driveID = "fixture"
        let resLarge = await PosterFrameSampler.chooseRemoteDetailed(
            from: srcLarge, drives: LoopbackDrive(url: urlLarge), tools: .locate(),
            allowMetered: true, fileSize: size1Point5GiB, pathAllowsSampling: { true }
        )
        #expect(resLarge.choice != nil, "1.5 GiB entry must be allowed up to 24 MiB to pass the 13 MiB attachment: \(resLarge.outcome)")
        #expect(serverLarge.bytesServed > 12 * 1024 * 1024 && serverLarge.bytesServed <= 24 * 1024 * 1024)
        #expect(serverLarge.requestCount > 24 && serverLarge.requestCount <= 48)
        #expect(resLarge.bytesRead == serverLarge.bytesServed)

        // Also pin the exact 24 MiB / 48-request hard stop on a 1.5 GiB byte source.
        let largeBudget = RemotePosterReadBudget.forFileSize(size1Point5GiB)
        let syntheticTransfer: RemotePosterByteSource.Transfer = { req, count in
            guard let range = req.value(forHTTPHeaderField: "Range"),
                  let start = Int64(range.dropFirst(6).split(separator: "-").first ?? ""),
                  let url = req.url,
                  let http = HTTPURLResponse(
                      url: url, statusCode: 206, httpVersion: "HTTP/1.1",
                      headerFields: ["Content-Range": "bytes \(start)-\(start + Int64(count) - 1)/\(size1Point5GiB)",
                                     "Content-Length": "\(count)"]
                  ) else {
                throw URLError(.badServerResponse)
            }
            return BoundedHTTPTransfer.Response(http: http, data: Data(repeating: 0x01, count: count),
                                                sha256: "", byteCount: count)
        }
        let largeSource = try #require(RemotePosterByteSource(
            source: srcLarge, chunkSize: 512 * 1024,
            byteLimit: largeBudget.byteLimit, requestLimit: largeBudget.requestLimit,
            transfer: syntheticTransfer
        ))
        for i in 0..<48 {
            let chunk = await largeSource.read(at: Int64(i) * 512 * 1024)
            #expect(chunk != nil, "chunk \(i) within 24 MiB budget must succeed")
        }
        #expect(await largeSource.read(at: 48 * 512 * 1024) == nil)
        #expect(await largeSource.lastFailureKind == .budgetExhausted)
    }

    @Test(.enabled(if: ArtworkTestSupport.hasFFmpeg), .timeLimit(.minutes(1)))
    func legacyChooseRemoteRequestsSecondPositionAfterFirstPositionChunkTimeout() async throws {
        // whole:F1 / reads:F1: legacy poster-wall reads must NOT short-circuit after a 3 s chunk timeout
        // and must still serve cached header chunks and request the 45 % range.
        let folder = try ArtworkTestSupport.scratchFolder("t26-legacy-second-pos")
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appendingPathComponent("legacy-30s.mkv")
        let bytes = try await Self.makeGeneratedVideo(
            at: file, seconds: 30, size: "640x360", rate: 15, bitrate: "1200k"
        )
        #expect(bytes.count > 2_500_000, "fixture must place 12 % and 45 % in separate 512 KiB chunks")
        let tailStart = Int64(bytes.count) - 2 * 512 * 1024
        let stalledFirstMiddle = OSAllocatedUnfairLock<Int64?>(initialState: nil)

        let server = try ScriptedRangeServer(data: bytes) { range, _ in
            if range.start == 0 || range.start >= tailStart { return .immediate }
            let isFirstStall = stalledFirstMiddle.withLock { existing -> Bool in
                if let existing { return existing == range.start }
                existing = range.start
                return true
            }
            return isFirstStall ? .stallBeforeHeaders : .immediate
        }
        defer { server.stop() }
        let port = try await server.start()
        let url = try #require(URL(string: "http://127.0.0.1:\(port)/legacy.mkv"))
        var source = MediaSource(url: url, kind: .url)
        source.driveID = "fixture"

        let outcome = await PosterFrameSampler.chooseRemoteLegacy(
            from: source, drives: LoopbackDrive(url: url), tools: .locate(),
            overallDeadline: PosterFrameSampler.legacyOverallDeadline,
            hostScheduler: nil, pathAllowsSampling: { true }
        )
        let stalledStart = try #require(stalledFirstMiddle.withLock { $0 }, "first middle range (12 %) must have been requested")
        let middleStarts = Set(server.loggedRanges.filter { $0.start > 0 && $0.start < tailStart }.map(\.start))
        #expect(middleStarts.contains(stalledStart))
        #expect(middleStarts.count >= 2,
                "legacy read must still request the 45 % range after the 12 % chunk timed out at 3 s; saw \(middleStarts)")
        let headRequests = server.loggedRanges.filter { $0.start == 0 }
        #expect(headRequests.count == 1, "cached header chunk must remain readable without refetching")
        let choice = try #require(outcome.choice, "legacy 45 % attempt should succeed after 12 % chunk timeout: \(outcome)")
        #expect(choice.position > 10.0, "expected frame from second position (~13.5 s), got \(choice.position)")
    }

    @Test(.enabled(if: ArtworkTestSupport.hasFFmpeg), .timeLimit(.minutes(1)))
    func legacyChooseRemoteMixedTimeoutThen500PreservesPrePackageReason() async throws {
        // reads:F1: legacy poster-wall reads must not carry sticky `.timedOut` across ranges:
        // when the 12 % chunk times out at 3 s and the 45 % chunk answers HTTP 500, the outcome
        // keeps the later 500 failure reason ("drive byte range unavailable") just like the pre-refactor behaviour,
        // NOT "drive sample timed out" (which would change ArtworkFramePolicy's retry class).
        let folder = try ArtworkTestSupport.scratchFolder("t26-legacy-mixed-500")
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appendingPathComponent("legacy-mixed.mkv")
        let bytes = try await Self.makeGeneratedVideo(
            at: file, seconds: 30, size: "640x360", rate: 15, bitrate: "1200k"
        )
        #expect(bytes.count > 2_500_000)
        let tailStart = Int64(bytes.count) - 2 * 512 * 1024
        let stalledFirstMiddle = OSAllocatedUnfairLock<Int64?>(initialState: nil)

        let server = try ScriptedRangeServer(data: bytes) { range, _ in
            if range.start == 0 || range.start >= tailStart { return .immediate }
            let isFirstStall = stalledFirstMiddle.withLock { existing -> Bool in
                if let existing { return existing == range.start }
                existing = range.start
                return true
            }
            return isFirstStall ? .stallBeforeHeaders : .httpError(500)
        }
        defer { server.stop() }
        let port = try await server.start()
        let url = try #require(URL(string: "http://127.0.0.1:\(port)/legacy-mixed.mkv"))
        var source = MediaSource(url: url, kind: .url)
        source.driveID = "fixture"

        let outcome = await PosterFrameSampler.chooseRemoteLegacy(
            from: source, drives: LoopbackDrive(url: url), tools: .locate(),
            overallDeadline: PosterFrameSampler.legacyOverallDeadline,
            hostScheduler: nil, pathAllowsSampling: { true }
        )
        let stalledStart = try #require(stalledFirstMiddle.withLock { $0 })
        let middleStarts = Set(server.loggedRanges.filter { $0.start > 0 && $0.start < tailStart }.map(\.start))
        #expect(middleStarts.contains(stalledStart))
        #expect(middleStarts.count >= 2, "legacy read must still reach the 45 % region after 12 % timed out")
        guard case .none(let reason, _) = outcome else {
            Issue.record("expected .none failure, got \(outcome)")
            return
        }
        #expect(reason == "drive byte range unavailable",
                "legacy read must preserve pre-package 500 reason rather than sticky timeout; got '\(reason)'")
    }

    @Test(.enabled(if: ArtworkTestSupport.hasFFmpeg), .timeLimit(.minutes(1)))
    func firstPositionNonStallFailureDoesNotRequestSecondPosition() async throws {
        // reads:F2 / Item 6c: when the 12 % position fails WITHOUT a stall or byte-source failure
        // (HTTP 206 delivers full bytes, ffmpeg decodes no frame from a corrupt cluster), the sampler's
        // `retrySecondPositionOnlyAfterScoredRejection` gate must stop before requesting 45 %.
        let folder = try ArtworkTestSupport.scratchFolder("t26-nonstall-first-fail")
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appendingPathComponent("corrupt-12pct.mkv")
        let cleanBytes = try await Self.makeGeneratedVideo(
            at: file, seconds: 30, size: "640x360", rate: 15, bitrate: "1200k"
        )
        #expect(cleanBytes.count > 2_500_000)
        let tailStart = Int64(cleanBytes.count) - 2 * 512 * 1024

        // First discover which 512 KiB chunk(s) ffmpeg requests for 12 % on the clean fixture.
        let probeServer = try ScriptedRangeServer(data: cleanBytes)
        defer { probeServer.stop() }
        let probePort = try await probeServer.start()
        let probeURL = try #require(URL(string: "http://127.0.0.1:\(probePort)/probe.mkv"))
        var probeSrc = MediaSource(url: probeURL, kind: .url)
        probeSrc.driveID = "fixture"
        let probeRes = await PosterFrameSampler.chooseRemoteDetailed(
            from: probeSrc, drives: LoopbackDrive(url: probeURL), tools: .locate(),
            allowMetered: true, pathAllowsSampling: { true }
        )
        #expect(probeRes.choice != nil)
        let firstPosMiddleChunks = Set(probeServer.loggedRanges.filter { $0.start > 0 && $0.start < tailStart }.map(\.start))
        #expect(!firstPosMiddleChunks.isEmpty)

        // Fail ONLY the 12 % middle chunk(s) with HTTP 500 immediately (no stall, no timeout, no byte-source
        // short-circuit!) so ffprobe reads valid head + cues, ffmpeg at 12 % fails with `.failed`, and 45 %
        // remains valid on the server. Without `retrySecondPositionOnlyAfterScoredRejection`, ffmpeg would
        // request the 45 % chunk and decode a valid frame.
        let maxFirstPosEnd = (firstPosMiddleChunks.max() ?? 0) + 512 * 1024

        let server = try ScriptedRangeServer(data: cleanBytes) { range, _ in
            if firstPosMiddleChunks.contains(range.start) { return .httpError(500) }
            return .immediate
        }
        defer { server.stop() }
        let port = try await server.start()
        let url = try #require(URL(string: "http://127.0.0.1:\(port)/fail-12.mkv"))
        var source = MediaSource(url: url, kind: .url)
        source.driveID = "fixture"

        let result = await PosterFrameSampler.chooseRemoteDetailed(
            from: source, drives: LoopbackDrive(url: url), tools: .locate(),
            allowMetered: true, pathAllowsSampling: { true }
        )
        #expect(result.choice == nil, "first position failed to decode and must not fall through to 45 %")
        #expect(result.failure == .unavailable, "non-stall 500 range failure must classify as .unavailable, not .timedOut")
        let fortyFivePercentRanges = server.loggedRanges.filter { $0.start >= maxFirstPosEnd && $0.start < tailStart }
        #expect(fortyFivePercentRanges.isEmpty,
                "sampler gate must stop before requesting the 45 % region; saw \(fortyFivePercentRanges)")
    }

    @Test(.enabled(if: ArtworkTestSupport.hasFFmpeg), .timeLimit(.minutes(1)))
    func trickleOneByteEveryElevenSecondsStaysAliveUntilFortyFiveSecondCap() async throws {
        // reads:F8 / Item 6d: a trickle delivering 1 byte every 11 s (< 12 s stall) re-arms the 12 s
        // stall watchdog on every byte and is kept alive until stopped at the 45 s cap as `.timedOut`.
        let payload = Data(repeating: 0x42, count: 1_048_576)

        // Part 1: Direct transfer proof using `onBytesReceived` synchronization so mutating the stall re-arm fails immediately.
        do {
            let sendGate = DispatchSemaphore(value: 0)
            defer { for _ in 0..<8 { sendGate.signal() } }
            let server = try ScriptedRangeServer(data: payload) { _, _ in
                .gatedOneByteTrickle(gate: sendGate, maxAdditionalBytes: 5)
            }
            defer { server.stop() }
            let port = try await server.start()
            let url = try #require(URL(string: "http://127.0.0.1:\(port)/trickle-direct.mkv"))
            let clock = FakeArtworkClock(Date(timeIntervalSince1970: 1_800_000_000))
            let sleeper = ScriptedSleeper()
            let receivedSem = DispatchSemaphore(value: 0)
            let receivedTotal = OSAllocatedUnfairLock<Int64>(initialState: 0)
            let config = BoundedHTTPTransfer.hardenedConfiguration(timeout: 60)
            let transfer = RemotePosterChunkTransfer(
                configuration: config, maximumBytes: 524_288,
                stallTimeout: 12, firstByteNoDataTimeout: nil,
                clock: { clock.now() }, sleep: { try await sleeper.sleep($0) },
                onBytesReceived: { delta in
                    receivedTotal.withLock { $0 += delta }
                    receivedSem.signal()
                }
            )
            var req = URLRequest(url: url)
            req.setValue("bytes=0-524287", forHTTPHeaderField: "Range")
            let transferTask = Task { try await transfer.run(req) }

            await sleeper.waitForActive(1, matching: .seconds(12))
            let gotFirst = await Task.detached(priority: .userInitiated) {
                receivedSem.wait(timeout: .now() + .seconds(10)) == .success
            }.value
            #expect(gotFirst)
            // Ensure the post-byte-1 watchdog is actively parked in `sleeper` before sending byte 2.
            await sleeper.waitForActive(1, matching: .seconds(12))

            var rearmedAllSteps = true
            for step in 1...4 {
                let beforeStarted = sleeper.startedCount(matching: .seconds(12))
                let beforeCancelled = sleeper.cancelledCount(matching: .seconds(12))
                clock.advance(seconds: 11)
                sendGate.signal()
                let gotNext = await Task.detached(priority: .userInitiated) {
                    receivedSem.wait(timeout: .now() + .seconds(10)) == .success
                }.value
                #expect(gotNext)
                // Cancelling the active watchdog happens synchronously inside `didReceive chunk:` before `onBytesReceived`.
                let didCancelPrevious = sleeper.cancelledCount(matching: .seconds(12)) == beforeCancelled + 1
                #expect(didCancelPrevious,
                        "byte \(step + 1) at t=\(step * 11) s must cancel and re-arm the 12 s stall watchdog")
                guard didCancelPrevious else {
                    rearmedAllSteps = false
                    break
                }
                await sleeper.waitForStarted(beforeStarted + 1, matching: .seconds(12))
                await sleeper.waitForActive(1, matching: .seconds(12))
                #expect(sleeper.activeCount(matching: .seconds(12)) == 1)
            }
            #expect(rearmedAllSteps)
            #expect(receivedTotal.withLock { $0 } >= 5)
            transferTask.cancel()
            _ = try? await transferTask.value
        }

        // Part 2: End-to-end `chooseRemoteDetailed` keeping the trickle alive at 11/22/33/44 s and stopping at 45 s cap.
        do {
            let sendGate = DispatchSemaphore(value: 0)
            defer { for _ in 0..<8 { sendGate.signal() } }
            let server = try ScriptedRangeServer(data: payload) { _, _ in
                .gatedOneByteTrickle(gate: sendGate, maxAdditionalBytes: 5)
            }
            defer { server.stop() }
            let port = try await server.start()
            let url = try #require(URL(string: "http://127.0.0.1:\(port)/trickle-45s-cap.mkv"))
            var source = MediaSource(url: url, kind: .url)
            source.driveID = "fixture"
            let clock = FakeArtworkClock(Date(timeIntervalSince1970: 1_800_000_000))
            let sleeper = ScriptedSleeper()

            let byteReceivedSem = DispatchSemaphore(value: 0)
            let readTask = Task {
                await PosterFrameSampler.chooseRemoteDetailed(
                    from: source, drives: LoopbackDrive(url: url), tools: .locate(),
                    allowMetered: true, pathAllowsSampling: { true },
                    clock: { clock.now() }, sleep: { try await sleeper.sleep($0) },
                    onBytesReceived: { _ in byteReceivedSem.signal() }
                )
            }
            await sleeper.waitForActive(1, matching: .seconds(45))
            let gotByte1 = await Task.detached(priority: .userInitiated) {
                byteReceivedSem.wait(timeout: .now() + .seconds(15)) == .success
            }.value
            #expect(gotByte1)
            await sleeper.waitForActive(1, matching: .seconds(12))
            for step in 1...4 {
                let beforeStarted = sleeper.startedCount(matching: .seconds(12))
                let beforeCancelled = sleeper.cancelledCount(matching: .seconds(12))
                clock.advance(seconds: 11)
                sendGate.signal()
                let gotNextByte = await Task.detached(priority: .userInitiated) {
                    byteReceivedSem.wait(timeout: .now() + .seconds(15)) == .success
                }.value
                #expect(gotNextByte)
                #expect(sleeper.cancelledCount(matching: .seconds(12)) >= beforeCancelled + 1)
                await sleeper.waitForStarted(beforeStarted + 1, matching: .seconds(12))
                await sleeper.waitForActive(1, matching: .seconds(12))
                #expect(sleeper.activeCount(matching: .seconds(45)) == 1,
                        "read must stay alive at t=\(step * 11) s while 1 byte arrives every 11 s")
            }
            clock.advance(seconds: 1)
            sleeper.fireAll(matching: .seconds(45))
            let result = await readTask.value
            #expect(result.failure == .timedOut)
            #expect(result.bytesRead >= 5)
            #expect(sleeper.cancelledCount(matching: .seconds(12)) >= 4)
        }
    }

    @Test(.timeLimit(.minutes(1)))
    func recordedTimedOutIsNotOverwrittenByLaterNonDeferralFailure() async throws {
        // reads:F6 + reads:F1:
        // (1) Drive-browser path (`stickyTimedOut: true`, `stopAfterTimeout: true`): once `.timedOut` is recorded
        //     on a read, a later non-deferral failure (e.g. from a concurrent in-flight range request) must not
        //     overwrite it; playback deferral still supersedes it.
        let browserReadState = RemotePosterReadState(stickyTimedOut: true)
        browserReadState.recordFailure("drive sample timed out", kind: .timedOut)
        browserReadState.recordFailure("drive range request failed", kind: .unavailable)
        browserReadState.recordFailure("drive sent no data", kind: .noData)
        #expect(browserReadState.snapshot().lastFailureKind == .timedOut)
        #expect(browserReadState.snapshot().lastFailure == "drive sample timed out")

        let url = try #require(URL(string: "https://drive.example/sticky-timeout.mkv"))
        var source = MediaSource(url: url, kind: .url)
        source.driveID = "fixture"
        let bothStarted = DispatchSemaphore(value: 0)
        let releaseSecond = DispatchSemaphore(value: 0)
        let startedCount = OSAllocatedUnfairLock(initialState: 0)
        let browserTransfer: RemotePosterByteSource.Transfer = { req, _ in
            let range = req.value(forHTTPHeaderField: "Range") ?? ""
            let n = startedCount.withLock { c -> Int in c += 1; return c }
            if n == 2 { bothStarted.signal() }
            if range.hasPrefix("bytes=0-") {
                _ = await Task.detached(priority: .userInitiated) {
                    bothStarted.wait(timeout: .now() + .seconds(5))
                }.value
                throw RemotePosterChunkTransfer.TransferFailure.timedOut
            }
            _ = await Task.detached(priority: .userInitiated) {
                releaseSecond.wait(timeout: .now() + .seconds(5))
            }.value
            throw RemotePosterChunkTransfer.TransferFailure.network
        }
        let browserSource = try #require(RemotePosterByteSource(
            source: source, stopAfterTimeout: true, readState: browserReadState, transfer: browserTransfer
        ))
        let r1 = Task { await browserSource.read(at: 0) }
        let r2 = Task { await browserSource.read(at: 512 * 1024) }
        #expect(await r1.value == nil)
        #expect(await browserSource.lastFailureKind == .timedOut)
        releaseSecond.signal()
        #expect(await r2.value == nil)
        #expect(await browserSource.lastFailureKind == .timedOut,
                "concurrent .unavailable on drive-browser path must not overwrite .timedOut")
        #expect(browserReadState.snapshot().lastFailureKind == .timedOut)
        #expect(browserReadState.snapshot().lastFailure == "drive sample timed out")

        // Playback deferral still supersedes `.timedOut` because deferral is not a failure.
        browserReadState.markDeferredForPlayback()
        #expect(browserReadState.snapshot().lastFailureKind == .deferredForPlayback)

        // (2) Legacy poster-wall path (`stickyTimedOut: false`, `stopAfterTimeout: false`):
        //     keeps pre-package last-writer-wins behavior AND does not refuse later ranges after `.metered`.
        let legacyReadState = RemotePosterReadState(stickyTimedOut: false)
        let legacyCalls = OSAllocatedUnfairLock(initialState: 0)
        let legacyTransfer: RemotePosterByteSource.Transfer = { _, _ in
            let n = legacyCalls.withLock { c -> Int in c += 1; return c }
            if n == 1 { throw RemotePosterChunkTransfer.TransferFailure.metered }
            if n == 2 { throw RemotePosterChunkTransfer.TransferFailure.timedOut }
            throw RemotePosterChunkTransfer.TransferFailure.network
        }
        let legacySource = try #require(RemotePosterByteSource(
            source: source, stopAfterTimeout: false, readState: legacyReadState, transfer: legacyTransfer
        ))
        #expect(await legacySource.read(at: 0) == nil)
        #expect(await legacySource.lastFailureKind == .metered)
        #expect(await legacySource.read(at: 512 * 1024) == nil)
        #expect(legacyCalls.withLock { $0 } == 2, "legacy path must still request later ranges after .metered")
        #expect(await legacySource.lastFailureKind == .timedOut)
        #expect(await legacySource.read(at: 1024 * 1024) == nil)
        #expect(legacyCalls.withLock { $0 } == 3)
        #expect(await legacySource.lastFailureKind == .unavailable,
                "legacy path must keep last-writer-wins failure classification")
        #expect(legacyReadState.snapshot().lastFailureKind == .unavailable)
    }
}
