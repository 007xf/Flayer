import Foundation
import Network
import Testing
import os
@testable import Flayer

/// Verifies Z5: QuarkFS scan timeouts (10 s first try, 20 s second try), other WebDAV whole-listing
/// timeout (20 s), and that pictures (`listIfReady`) keep their 2 s passive limit.
@Suite("Cinema scan timing (Z5)", .serialized, .timeLimit(.minutes(2)))
struct CinemaScanTimingTests {
    private static func multistatus(_ rows: [String]) -> Data {
        Data(("<?xml version=\"1.0\" encoding=\"utf-8\"?><D:multistatus xmlns:D=\"DAV:\">"
            + rows.joined() + "</D:multistatus>").utf8)
    }

    private static func okRow(_ href: String, folder: Bool = false) -> String {
        let type = folder ? "<D:resourcetype><D:collection/></D:resourcetype>" : "<D:resourcetype/>"
        return "<D:response><D:href>\(href)</D:href><D:propstat><D:prop>\(type)</D:prop>"
            + "<D:status>HTTP/1.1 200 OK</D:status></D:propstat></D:response>"
    }

    /// Loopback HTTP server that delays sending each response by a per-request duration on its own queue.
    private final class DelayedWebDAVServer: @unchecked Sendable {
        struct Reply: Sendable {
            let delay: TimeInterval
            let status: Int
            let body: Data
        }
        private let queue = DispatchQueue(label: "flayer.tests.z5-delayed-dav")
        private let lock = NSLock()
        private var listener: NWListener?
        private var connections: [NWConnection] = []
        private var counts: [String: Int] = [:]
        private let handler: @Sendable (String, Int) -> Reply

        init(handler: @escaping @Sendable (String, Int) -> Reply) {
            self.handler = handler
        }

        func requestCount(for path: String) -> Int {
            lock.withLock { counts[path, default: 0] }
        }

        func start() async throws -> URL {
            let (listener, port) = try await RemoteCacheWiringTests.startNonEphemeralListener(on: queue) { [weak self] connection in
                self?.accept(connection)
            }
            lock.withLock { self.listener = listener }
            return URL(string: "http://127.0.0.1:\(port)")!
        }

        func stop() {
            let (listener, open) = lock.withLock { () -> (NWListener?, [NWConnection]) in
                let l = self.listener; self.listener = nil
                let c = self.connections; self.connections.removeAll()
                return (l, c)
            }
            listener?.cancel()
            open.forEach { $0.cancel() }
        }

        private func accept(_ connection: NWConnection) {
            lock.withLock { connections.append(connection) }
            connection.start(queue: queue)
            receive(connection, buffer: Data())
        }

        private func receive(_ connection: NWConnection, buffer: Data) {
            connection.receive(minimumIncompleteLength: 1, maximumLength: 64 * 1024) { [weak self] chunk, _, complete, error in
                guard let self else { connection.cancel(); return }
                var data = buffer
                if let chunk { data.append(chunk) }
                if let (request, _) = LoopbackHTTPServer.parseWithRemainder(data) {
                    let count = self.lock.withLock { () -> Int in
                        self.counts[request.path, default: 0] += 1
                        return self.counts[request.path, default: 0]
                    }
                    let reply = self.handler(request.path, count)
                    let send: @Sendable () -> Void = {
                        let head = "HTTP/1.1 \(reply.status) Status\r\nContent-Type: application/xml; charset=utf-8\r\nContent-Length: \(reply.body.count)\r\nConnection: close\r\n\r\n"
                        connection.send(content: Data(head.utf8) + reply.body, contentContext: .finalMessage, isComplete: true,
                                        completion: .contentProcessed { _ in connection.cancel() })
                    }
                    if reply.delay > 0 {
                        self.queue.asyncAfter(deadline: .now() + reply.delay, execute: send)
                    } else {
                        send()
                    }
                } else if error != nil || complete {
                    connection.cancel()
                } else {
                    self.receive(connection, buffer: data)
                }
            }
        }
    }

    private final class EmptyVolumes: CinemaVolumeProbing, @unchecked Sendable {
        func mountedVolumes() -> [CinemaVolume] { [] }
    }

    @Test func defaultTimingConstantsMatchSpecification() {
        #expect(CinemaScanner.quarkFSFirstTryTimeout == 10)
        #expect(CinemaScanner.quarkFSSecondTryTimeout == 20)
        #expect(CinemaScanner.webDAVListingTimeout == 20)
        #expect(WebDAVRetryPolicy.Budget.defaultPassiveDeadline == .seconds(2))
        let defaults = CinemaScanner.ScanTiming()
        #expect(defaults.quarkFSFirstTryTimeout == 10)
        #expect(defaults.quarkFSSecondTryTimeout == 20)
        #expect(defaults.webDAVTimeout == 20)
    }

    @Test func quarkFSScanSucceedsAfterTwoSecondsWhilePicturesStillStopAtTwoSeconds() async throws {
        // An answer after 2.3 s exceeds the 2 s picture budget (`listIfReady`),
        // but succeeds on the first try of a QuarkFS scan (10 s first limit).
        let server = DelayedWebDAVServer { path, _ in
            if path == "/dav/" {
                return .init(delay: 0, status: 207, body: Self.multistatus([
                    Self.okRow("/dav/", folder: true),
                    Self.okRow("/dav/Slow/", folder: true)
                ]))
            }
            return .init(delay: 2.3, status: 207, body: Self.multistatus([
                Self.okRow("/dav/Slow/", folder: true),
                Self.okRow("/dav/Slow/时轨之门.mkv")
            ]))
        }
        defer { server.stop() }
        let base = try await server.start().appendingPathComponent("dav")
        let drive = WebDAVDriveProvider(
            id: "quarkfs", displayName: "QuarkFS", baseURL: { base },
            isQuarkFS: true, isReadyPassively: { true }
        )
        let registry = RemoteDriveRegistry()
        registry.setProviders([drive], for: .quarkFS)

        // 1. Pictures (`listIfReady`) STILL stop at 2 s -> returns nil on 2.3 s reply!
        let slowFolder = RemoteDriveFolder(url: base.appendingPathComponent("Slow", isDirectory: true))
        let pictureListing = await drive.listIfReady(slowFolder)
        #expect(pictureListing == nil)

        // 2. QuarkFS scan with default timing (10 s first limit) succeeds on the first try!
        let source = CinemaSource(kind: .quarkFS, name: "QuarkFS", path: drive.rootFolder.url.absoluteString, shareID: "quarkfs")
        let scanner = CinemaScanner(volumeResolver: CinemaVolumeResolver(probe: EmptyVolumes()),
                                    remoteListing: CinemaLiveRemoteListing(registry: registry))
        let result = try await scanner.scan(source)
        #expect(result.entries.map(\.relativePath) == ["Slow/时轨之门.mkv"])
        #expect(result.missedPaths.isEmpty)
        // 1 request from listIfReady + 1 request from scan first try = 2 total (no retry needed for scan).
        #expect(server.requestCount(for: "/dav/Slow/") == 2)
    }

    @Test func quarkFSScanWithScaledLimitsRetriesAfterFirstLimitAndSucceedsOnSecondLimit() async throws {
        // Scaled limits: first try 0.35 s, second try 1.4 s. Server answers in 0.70 s:
        // exceeds first limit -> times out -> succeeds on second try!
        let server = DelayedWebDAVServer { path, _ in
            if path == "/dav/" {
                return .init(delay: 0, status: 207, body: Self.multistatus([
                    Self.okRow("/dav/", folder: true),
                    Self.okRow("/dav/Slow/", folder: true)
                ]))
            }
            return .init(delay: 0.70, status: 207, body: Self.multistatus([
                Self.okRow("/dav/Slow/", folder: true),
                Self.okRow("/dav/Slow/星环战记.mkv")
            ]))
        }
        defer { server.stop() }
        let base = try await server.start().appendingPathComponent("dav")
        let drive = WebDAVDriveProvider(
            id: "quarkfs", displayName: "QuarkFS", baseURL: { base },
            isQuarkFS: true, isReadyPassively: { true }
        )
        let registry = RemoteDriveRegistry()
        registry.setProviders([drive], for: .quarkFS)
        let source = CinemaSource(kind: .quarkFS, name: "QuarkFS", path: drive.rootFolder.url.absoluteString, shareID: "quarkfs")

        var timing = CinemaScanner.ScanTiming()
        timing.quarkFSFirstTryTimeout = 0.35
        timing.quarkFSSecondTryTimeout = 1.4
        let scanner = CinemaScanner(volumeResolver: CinemaVolumeResolver(probe: EmptyVolumes()),
                                    remoteListing: CinemaLiveRemoteListing(registry: registry),
                                    timing: timing)
        let result = try await scanner.scan(source)
        #expect(result.entries.map(\.relativePath) == ["Slow/星环战记.mkv"])
        #expect(result.missedPaths.isEmpty)
        #expect(server.requestCount(for: "/dav/Slow/") == 2)
    }

    @Test func otherWebDAVScanEnforcesWholeListingTimeoutOnBothTries() async throws {
        // Non-QuarkFS WebDAV uses webDAVTimeout (20 s default; scaled to 0.35 s here) on both tries.
        let server = DelayedWebDAVServer { path, _ in
            if path == "/dav/" {
                return .init(delay: 0, status: 207, body: Self.multistatus([
                    Self.okRow("/dav/", folder: true),
                    Self.okRow("/dav/Good/", folder: true),
                    Self.okRow("/dav/Slow/", folder: true)
                ]))
            }
            if path == "/dav/Good/" {
                return .init(delay: 0, status: 207, body: Self.multistatus([
                    Self.okRow("/dav/Good/", folder: true),
                    Self.okRow("/dav/Good/晴空物语.mkv")
                ]))
            }
            return .init(delay: 0.90, status: 207, body: Self.multistatus([
                Self.okRow("/dav/Slow/", folder: true),
                Self.okRow("/dav/Slow/雾港的回声.mkv")
            ]))
        }
        defer { server.stop() }
        let base = try await server.start().appendingPathComponent("dav")
        let drive = WebDAVDriveProvider(id: "dav-timing", displayName: "DAV", baseURL: base, credentials: { nil })
        let registry = RemoteDriveRegistry()
        registry.setProviders([drive], for: .webDAV)
        let source = CinemaSource(kind: .webDAV, name: "DAV", path: drive.rootFolder.url.absoluteString, shareID: drive.id)

        var timing = CinemaScanner.ScanTiming()
        timing.webDAVTimeout = 0.35
        let scanner = CinemaScanner(volumeResolver: CinemaVolumeResolver(probe: EmptyVolumes()),
                                    remoteListing: CinemaLiveRemoteListing(registry: registry),
                                    timing: timing)
        let result = try await scanner.scan(source)
        #expect(result.entries.map(\.relativePath) == ["Good/晴空物语.mkv"])
        #expect(result.missedPaths == [CinemaMissedPath(components: ["Slow"], isFolder: true, reason: .timedOut)])
        #expect(server.requestCount(for: "/dav/Slow/") == 2)
    }
}
