import Darwin
import Foundation
import Network
import Testing
import os
@testable import Flayer

/// Verifies Z3: typed scan listing errors, refused children, passive non-prompting contract,
/// QuarkFS bridge status classification, OneDrive/Google Drive classification, Retry-After cap,
/// and POSIX errno classification against real loopback servers and temp folders.
@Suite("Cinema scan reasons (Z3)", .serialized, .timeLimit(.minutes(2)))
struct CinemaScanReasonsTests {
    private static func multistatus(_ rows: [String]) -> Data {
        Data(("<?xml version=\"1.0\" encoding=\"utf-8\"?><D:multistatus xmlns:D=\"DAV:\">"
            + rows.joined() + "</D:multistatus>").utf8)
    }

    private static func okRow(_ href: String, folder: Bool = false, size: Int? = nil) -> String {
        let type = folder ? "<D:resourcetype><D:collection/></D:resourcetype>" : "<D:resourcetype/>"
        let length = size.map { "<D:getcontentlength>\($0)</D:getcontentlength>" } ?? ""
        return "<D:response><D:href>\(href)</D:href><D:propstat><D:prop>\(type)\(length)</D:prop>"
            + "<D:status>HTTP/1.1 200 OK</D:status></D:propstat></D:response>"
    }

    private static func deniedRow(_ href: String, status: Int, folder: Bool = false) -> String {
        if folder {
            return "<D:response><D:href>\(href)</D:href><D:propstat><D:prop><D:resourcetype><D:collection/></D:resourcetype></D:prop>"
                + "<D:status>HTTP/1.1 \(status) Denied</D:status></D:propstat></D:response>"
        }
        return "<D:response><D:href>\(href)</D:href><D:status>HTTP/1.1 \(status) Denied</D:status></D:response>"
    }

    private final class RawTCPServer: @unchecked Sendable {
        enum Mode: Sendable { case silent, closeImmediately }
        private let mode: Mode
        private let queue = DispatchQueue(label: "flayer.tests.z3-raw-tcp")
        private let lock = NSLock()
        private var listener: NWListener?
        private var connections: [NWConnection] = []

        init(mode: Mode) { self.mode = mode }

        func start() async throws -> URL {
            let (listener, port) = try await RemoteCacheWiringTests.startNonEphemeralListener(on: queue) { [weak self] connection in
                self?.handle(connection)
            }
            lock.withLock { self.listener = listener }
            return URL(string: "http://127.0.0.1:\(port)")!
        }

        private func handle(_ connection: NWConnection) {
            lock.withLock { connections.append(connection) }
            connection.start(queue: queue)
            switch mode {
            case .silent:
                connection.receive(minimumIncompleteLength: 1, maximumLength: 4096) { _, _, _, _ in }
            case .closeImmediately:
                connection.receive(minimumIncompleteLength: 1, maximumLength: 4096) { _, _, _, _ in
                    connection.cancel()
                }
            }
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
    }

    @Test func webDAVScanListingClassifiesAllLoopbackFailuresAndReportsRefusedChildren() async throws {
        // Silent timeout
        let silent = RawTCPServer(mode: .silent)
        defer { silent.stop() }
        let silentBase = try await silent.start().appendingPathComponent("dav")
        let prepareCalls = OSAllocatedUnfairLock(initialState: 0)
        let silentDrive = WebDAVDriveProvider(
            id: "dav-silent", displayName: "DAV", baseURL: { silentBase },
            prepare: { _ in prepareCalls.withLock { $0 += 1 } }
        )
        do {
            _ = try await silentDrive.listForScan(silentDrive.rootFolder, options: .init(timeout: 0.25))
            Issue.record("Expected timedOut on silent server")
        } catch let error as RemoteDriveScanError {
            #expect(error.reason == .timedOut && error.httpStatus == nil)
        }
        #expect(prepareCalls.withLock { $0 } == 0)

        // Closed connection
        let closed = RawTCPServer(mode: .closeImmediately)
        defer { closed.stop() }
        let closedBase = try await closed.start().appendingPathComponent("dav")
        let closedDrive = WebDAVDriveProvider(id: "dav-closed", displayName: "DAV", baseURL: closedBase, credentials: { nil })
        do {
            _ = try await closedDrive.listForScan(closedDrive.rootFolder, options: .init(timeout: 2))
            Issue.record("Expected unreachable on closed connection")
        } catch let error as RemoteDriveScanError {
            #expect(error.reason == .unreachable && error.httpStatus == nil)
        }

        // Refused connection
        let stopped = RawTCPServer(mode: .closeImmediately)
        let refusedBase = try await stopped.start().appendingPathComponent("dav")
        stopped.stop()
        let refusedDrive = WebDAVDriveProvider(id: "dav-refused", displayName: "DAV", baseURL: refusedBase, credentials: { nil })
        do {
            _ = try await refusedDrive.listForScan(refusedDrive.rootFolder, options: .init(timeout: 2))
            Issue.record("Expected unreachable on refused port")
        } catch let error as RemoteDriveScanError {
            #expect(error.reason == .unreachable && error.httpStatus == nil)
        }

        // HTTP statuses, non-XML, redirect refused, oversized body, >20k rows, 207 refused children, outside row
        let other = try LoopbackHTTPServer { _ in .text("ok") }
        defer { other.stop() }
        let otherURL = try await other.start()
        let oversizedBody = Data(repeating: 0x41, count: WebDAVClient.listingLimit + 512)
        let tooManyRowsBody: Data = {
            var parts = ["<D:multistatus xmlns:D=\"DAV:\">"]
            parts.reserveCapacity(WebDAVClient.entryLimit + 5)
            for i in 0...(WebDAVClient.entryLimit) {
                parts.append("<D:response><D:href>/dav/many/\(i).mkv</D:href><D:propstat><D:prop><D:resourcetype/></D:prop><D:status>HTTP/1.1 200 OK</D:status></D:propstat></D:response>")
            }
            parts.append("</D:multistatus>")
            return Data(parts.joined().utf8)
        }()
        let server = try LoopbackHTTPServer { request in
            switch request.path {
            case "/dav/401/": return .init(status: 401)
            case "/dav/403/": return .init(status: 403)
            case "/dav/404/": return .init(status: 404)
            case "/dav/429/": return .init(status: 429, headers: ["Retry-After": "1"])
            case "/dav/503/": return .init(status: 503)
            case "/dav/nonxml/": return .init(status: 207, headers: ["Content-Type": "text/plain"], body: Data("not xml".utf8))
            case "/dav/redirect/": return .redirect(otherURL.appendingPathComponent("else").absoluteString, status: 302)
            case "/dav/toolarge/": return .init(status: 207, headers: ["Content-Type": "application/xml"], body: oversizedBody)
            case "/dav/many/": return .init(status: 207, headers: ["Content-Type": "application/xml"], body: tooManyRowsBody)
            case "/dav/outside/":
                return .init(status: 207, headers: ["Content-Type": "application/xml"], body: Self.multistatus([
                    Self.okRow("/dav/outside/", folder: true),
                    Self.okRow("/dav/outside/时轨之门.mkv", size: 10),
                    Self.okRow("/dav/elsewhere/other.mkv", size: 10)
                ]))
            case "/dav/partial207/":
                return .init(status: 207, headers: ["Content-Type": "application/xml"], body: Self.multistatus([
                    Self.okRow("/dav/partial207/", folder: true),
                    Self.okRow("/dav/partial207/时轨之门.mkv", size: 100),
                    Self.deniedRow("/dav/partial207/Locked/", status: 403, folder: true),
                    Self.deniedRow("/dav/partial207/星环战记.mkv", status: 500, folder: false)
                ]))
            default: return .notFound
            }
        }
        defer { server.stop() }
        let base = try await server.start().appendingPathComponent("dav")
        let drive = WebDAVDriveProvider(id: "dav-cases", displayName: "DAV", baseURL: base, credentials: { nil })

        let expectedCases: [(String, RemoteDriveScanReason, Int?)] = [
            ("401", .signInNeeded, 401),
            ("403", .forbidden, 403),
            ("404", .vanished, 404),
            ("429", .serverBusy, 429),
            ("503", .serverBusy, 503),
            ("nonxml", .unreadable, 207),
            ("redirect", .unreadable, nil),
            ("toolarge", .tooLarge, nil),
            ("many", .tooLarge, 207),
        ]
        for (path, expectedReason, expectedStatus) in expectedCases {
            let folder = RemoteDriveFolder(url: base.appendingPathComponent(path, isDirectory: true))
            do {
                _ = try await drive.listForScan(folder, options: .init(timeout: 5))
                Issue.record("Expected RemoteDriveScanError(\(expectedReason)) for /\(path)/")
            } catch let error as RemoteDriveScanError {
                #expect(error.reason == expectedReason, "path /\(path)/ got \(error.reason)")
                if let expectedStatus {
                    #expect(error.httpStatus == expectedStatus, "path /\(path)/ status got \(String(describing: error.httpStatus))")
                }
            }
        }

        // B2: 2xx outside row alongside valid inside rows is passed over and counted, not a whole-folder failure
        let outsideListing = try await drive.listForScan(
            RemoteDriveFolder(url: base.appendingPathComponent("outside", isDirectory: true)),
            options: .init(timeout: 5)
        )
        #expect(outsideListing.entries.map(\.name) == ["时轨之门.mkv"])
        #expect(outsideListing.refusedChildren.isEmpty && outsideListing.skippedRows == 1)

        // 207 with refused children returns accepted entries AND refusedChildren
        let partialFolder = RemoteDriveFolder(url: base.appendingPathComponent("partial207", isDirectory: true))
        let partial = try await drive.listForScan(partialFolder, options: .init(timeout: 5))
        #expect(partial.entries.map(\.name) == ["时轨之门.mkv"])
        #expect(partial.refusedChildren.count == 2)
        #expect(partial.refusedChildren.contains(RemoteDriveRefusedChild(name: "Locked", isFolder: true, reason: .forbidden, httpStatus: 403)))
        #expect(partial.refusedChildren.contains(RemoteDriveRefusedChild(name: "星环战记.mkv", isFolder: false, reason: .serverBusy, httpStatus: 500)))

        // Existing listIfReady keeps its old behaviour (nil on failure, drops refused children)
        #expect(await drive.listIfReady(RemoteDriveFolder(url: base.appendingPathComponent("403", isDirectory: true))) == nil)
        #expect(await drive.listIfReady(partialFolder)?.map(\.name) == ["时轨之门.mkv"])
    }

    @MainActor
    @Test func oneDriveAndGoogleDriveScanListingClassifyCloudErrorsAndCapRetryAfter() async throws {
        let clock = CloudTestClock()
        let other = try await CloudStubServer.start { _, _ in .json("{}") }
        defer { other.stop() }
        let big = Data(repeating: 0x20, count: 4 * 1024 * 1024 + 512)
        let flipSignIn = OSAllocatedUnfairLock(initialState: false)
        let api = try await CloudStubServer.start { request, _ in
            switch request.path {
            case "/v1.0/me/drive/items/s401/children": return .status(401)
            case "/v1.0/me/drive/items/s403/children": return .status(403)
            case "/v1.0/me/drive/items/s404/children": return .status(404)
            case "/v1.0/me/drive/items/s429big/children": return .status(429, headers: ["Retry-After": "300"])
            case "/v1.0/me/drive/items/s503/children": return .status(503)
            case "/v1.0/me/drive/items/badjson/children": return .init(status: 200, body: Data("not-json".utf8))
            case "/v1.0/me/drive/items/redirect/children": return .status(302, headers: ["Location": other.address + "/x"])
            case "/v1.0/me/drive/items/toolarge/children": return .init(status: 200, body: big)
            case "/v1.0/me/drive/items/midloss/children":
                flipSignIn.withLock { $0 = true }
                return .json(#"{"value":[]}"#)
            default: return .status(404)
            }
        }
        defer { api.stop() }
        let tokens = try await CloudStubServer.start { _, _ in .json(#"{"access_token":"refreshed","expires_in":3600}"#) }
        defer { tokens.stop() }
        let key = CloudRandom.accountKey()
        let vault = CloudTokenVault(store: InMemoryCloudCredentials())
        try vault.save(CloudTokenRecord(refreshToken: "r", accessToken: "a", accessTokenExpiry: clock.now.addingTimeInterval(3600)),
                       service: .oneDrive, accountKey: key)
        let endpoint = CloudTokenEndpoint(service: .oneDrive, url: URL(string: tokens.address + "/token")!,
                                          clientID: "stub", clientSecret: nil, clock: clock.clock)
        let manager = CloudTokenManager(service: .oneDrive, accountKey: key, vault: vault, endpoint: endpoint, clock: clock.clock)
        let client = CloudHTTPClient(service: .oneDrive, tokens: manager, clock: clock.clock, timeout: 5)
        let apiBase = URL(string: api.address + "/v1.0")!
        let provider = CloudOneDriveProvider(accountKey: key, displayName: "OneDrive", client: client, apiBase: apiBase,
                                             needsSignIn: { flipSignIn.withLock { $0 } })
        let address = CloudDriveAddress(service: .oneDrive, accountKey: key)

        let expectedCases: [(String, RemoteDriveScanReason, Int?)] = [
            ("s401", .signInNeeded, 401),
            ("s403", .forbidden, 403),
            ("s404", .vanished, 404),
            ("s429big", .serverBusy, 429),
            ("s503", .serverBusy, 503),
            ("badjson", .unreadable, 200),
            ("redirect", .unreadable, nil),
            ("toolarge", .tooLarge, nil),
        ]
        for (itemID, expectedReason, expectedStatus) in expectedCases {
            let folder = RemoteDriveFolder(url: address.url(itemID: itemID, name: itemID), itemID: itemID)
            do {
                _ = try await provider.listForScan(folder, options: .init(maximumRetryWait: 30))
                Issue.record("Expected RemoteDriveScanError(\(expectedReason)) for \(itemID)")
            } catch let error as RemoteDriveScanError {
                #expect(error.reason == expectedReason, "item \(itemID) got \(error.reason)")
                if let expectedStatus {
                    #expect(error.httpStatus == expectedStatus, "item \(itemID) status got \(String(describing: error.httpStatus))")
                }
            }
        }
        // Retry-After: 300 with 30 s cap must NEVER sleep 300 s (total sleeps <= 30 s).
        #expect(clock.sleeps.reduce(0, +) <= 30)

        // Mid-listing sign-in loss throws .signInNeeded, NEVER CancellationError.
        let midFolder = RemoteDriveFolder(url: address.url(itemID: "midloss", name: "midloss"), itemID: "midloss")
        do {
            _ = try await provider.listForScan(midFolder, options: .init(maximumRetryWait: 30))
            Issue.record("Expected .signInNeeded on mid-listing sign-out")
        } catch let error as RemoteDriveScanError {
            #expect(error.reason == .signInNeeded)
        }

        // Already needsSignIn before listing -> .signInNeeded without hitting API.
        let beforeRequests = api.requests.count
        do {
            _ = try await provider.listForScan(provider.rootFolder, options: .init(maximumRetryWait: 30))
            Issue.record("Expected .signInNeeded before listing")
        } catch let error as RemoteDriveScanError {
            #expect(error.reason == .signInNeeded)
        }
        #expect(api.requests.count == beforeRequests)

        // Google Drive needing sign-in -> .signInNeeded.
        let gDir = FileManager.default.temporaryDirectory.appendingPathComponent("flayer-z3-gd-" + UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: gDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: gDir) }
        let gLibrary = MediaLibrary(databaseURL: gDir.appendingPathComponent("library.sqlite"), drives: RemoteDriveRegistry())
        defer { gLibrary.close() }
        let gItems = CloudPickedItemsStore(library: gLibrary, recordsHistory: { false })
        let gClient = CloudHTTPClient(service: .googleDrive, tokens: manager, clock: clock.clock, timeout: 5)
        let gProvider = CloudGoogleDriveProvider(
            accountKey: key, displayName: "Google Drive", client: gClient,
            items: gItems, needsSignIn: { true }
        )
        do {
            _ = try await gProvider.listForScan(gProvider.rootFolder, options: .init())
            Issue.record("Expected .signInNeeded for Google Drive")
        } catch let error as RemoteDriveScanError {
            #expect(error.reason == .signInNeeded)
        }
    }

    @Test func quarkFSScanListingClassifiesBridgeStatesNeverStartsHelperAndNeverThrowsCancellationOnDrop() async throws {
        let fm = FileManager.default
        let dir = fm.temporaryDirectory.appendingPathComponent("flayer-z3-qfs-" + UUID().uuidString, isDirectory: true)
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: dir) }
        let fakeBundle = dir.appendingPathComponent("QuarkFS.app", isDirectory: true)
        try fm.createDirectory(at: fakeBundle, withIntermediateDirectories: true)
        let credsURL = dir.appendingPathComponent("WebDAV-Credentials.json")
        let engineURL = dir.appendingPathComponent("Runtime/WebDAV-engine.json")
        try fm.createDirectory(at: engineURL.deletingLastPathComponent(), withIntermediateDirectories: true)

        let launchCount = OSAllocatedUnfairLock(initialState: 0)
        func makeBridge(running: @escaping @Sendable () -> Bool,
                        listeners: @escaping @Sendable (Int) -> [QuarkFSBridge.LoopbackListener],
                        port: Int = 18686) -> WebDAVDriveProvider {
            let settingsData = try! JSONSerialization.data(withJSONObject: ["infusePort": port])
            let bridge = QuarkFSBridge(
                credentialsURL: credsURL,
                engineRecordURL: engineURL,
                installedApplication: { fakeBundle },
                installedVersion: { "2.1.0" },
                applicationRunning: running,
                processFacts: { pid in
                    QuarkFSBridge.ProcessFacts(startSeconds: 100, startMicroseconds: 200,
                                               path: fakeBundle.appendingPathComponent("Contents/MacOS/QuarkFS").path)
                },
                loopbackListeners: listeners,
                readSettings: { settingsData }
            )
            let starter = QuarkFSStarter(bridge: bridge, launch: { launchCount.withLock { $0 += 1 } })
            return bridge.provider(starter: starter)
        }

        // 1. Missing credentials on 2.1.0 -> needsSetup -> .signInNeeded
        let needsSetup = makeBridge(running: { false }, listeners: { _ in [] })
        do {
            _ = try await needsSetup.listForScan(needsSetup.rootFolder, options: .init(timeout: 2))
            Issue.record("Expected .signInNeeded for QuarkFS needsSetup")
        } catch let error as RemoteDriveScanError {
            #expect(error.reason == .signInNeeded)
        }

        // Create valid credentials + engine record for remaining states
        let credsJSON = #"{"username":"u","password":"0123456789012345678901234567890123456789"}"#
        try Data(credsJSON.utf8).write(to: credsURL)
        #expect(credsURL.path.withCString { Darwin.chmod($0, 0o600) } == 0)
        try Data(#"{"pid":4242,"startSeconds":100,"startMicroseconds":200}"#.utf8).write(to: engineURL)
        #expect(engineURL.path.withCString { Darwin.chmod($0, 0o600) } == 0)

        // 2. notRunning -> .notRunning
        let notRunning = makeBridge(running: { false }, listeners: { _ in [] })
        do {
            _ = try await notRunning.listForScan(notRunning.rootFolder, options: .init(timeout: 2))
            Issue.record("Expected .notRunning")
        } catch let error as RemoteDriveScanError {
            #expect(error.reason == .notRunning)
        }

        // 3. webDAVStopped -> .notRunning
        let stopped = makeBridge(running: { true }, listeners: { _ in [] })
        do {
            _ = try await stopped.listForScan(stopped.rootFolder, options: .init(timeout: 2))
            Issue.record("Expected .notRunning for webDAVStopped")
        } catch let error as RemoteDriveScanError {
            #expect(error.reason == .notRunning)
        }

        // 4. portTaken -> .notRunning
        let taken = makeBridge(running: { true }, listeners: { _ in [.init(pid: 9999, path: "/usr/bin/other", loopbackOnly: true)] })
        do {
            _ = try await taken.listForScan(taken.rootFolder, options: .init(timeout: 2))
            Issue.record("Expected .notRunning for portTaken")
        } catch let error as RemoteDriveScanError {
            #expect(error.reason == .notRunning)
        }

        // 5. Mid-request drop: QuarkFS answers PROPFIND, then stops before listForScan finishes -> .notRunning, NOT CancellationError!
        let stillRunning = OSAllocatedUnfairLock(initialState: true)
        let server = try LoopbackHTTPServer { _ in
            stillRunning.withLock { $0 = false }
            return .init(status: 207, headers: ["Content-Type": "application/xml"], body: Self.multistatus([
                Self.okRow("/", folder: true),
                Self.okRow("/时轨之门.mkv", size: 10)
            ]))
        }
        defer { server.stop() }
        let url = try await server.start()
        let port = try #require(url.port)
        let midDrop = makeBridge(
            running: { stillRunning.withLock { $0 } },
            listeners: { _ in [.init(pid: 4242, path: fakeBundle.appendingPathComponent("Contents/MacOS/QuarkFS").path, loopbackOnly: true)] },
            port: port
        )
        do {
            _ = try await midDrop.listForScan(midDrop.rootFolder, options: .init(timeout: 2))
            Issue.record("Expected .notRunning when helper quits mid-request")
        } catch let error as RemoteDriveScanError {
            #expect(error.reason == .notRunning)
        } catch is CancellationError {
            Issue.record("Losing readiness must NEVER throw CancellationError")
        }

        // Starter was never invoked on any passive scan call
        #expect(launchCount.withLock { $0 } == 0)
    }

    @Test func posixErrnoClassifiesScanReasons() {
        #expect(CinemaScanReason.forErrno(EACCES) == .forbidden)
        #expect(CinemaScanReason.forErrno(EPERM) == .forbidden)
        #expect(CinemaScanReason.forErrno(ENOENT) == .vanished)
        #expect(CinemaScanReason.forErrno(ENOTDIR) == .vanished)
        #expect(CinemaScanReason.forErrno(ETIMEDOUT) == .timedOut)
        #expect(CinemaScanReason.forErrno(EHOSTDOWN) == .unreachable)
        #expect(CinemaScanReason.forErrno(ENETDOWN) == .unreachable)
        #expect(CinemaScanReason.forErrno(ENOTCONN) == .unreachable)
        #expect(CinemaScanReason.forErrno(EIO) == .other)
    }
}
