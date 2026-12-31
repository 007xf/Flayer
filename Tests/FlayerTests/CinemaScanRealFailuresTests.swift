import Darwin
import Foundation
import Network
import Testing
import os
@testable import Flayer

/// Real failures at loopback/temporary-folder boundaries must retain their typed scan reasons.
@Suite("Cinema scan real failures", .serialized, .timeLimit(.minutes(2)))
struct CinemaScanRealFailuresTests {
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

    /// Minimal raw TCP loopback listener for "no answer" (hold open) and "closed connection" (immediate FIN/RST).
    private final class RawLoopbackServer: @unchecked Sendable {
        enum Mode: Sendable { case silent, closeImmediately }
        private let mode: Mode
        private let queue = DispatchQueue(label: "flayer.tests.raw-loopback")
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

    @Test func webDAVAndBoundedHTTPClassifyLoopbackFailures() async throws {
        // 1. No answer (timeout)
        let silent = RawLoopbackServer(mode: .silent)
        defer { silent.stop() }
        let silentBase = try await silent.start().appendingPathComponent("dav")
        let silentTransferConfig = BoundedHTTPTransfer.hardenedConfiguration(timeout: 0.25)
        silentTransferConfig.timeoutIntervalForResource = 0.25
        silentTransferConfig.connectionProxyDictionary = [:]
        var req = URLRequest(url: silentBase.appendingPathComponent("f/"))
        req.httpMethod = "PROPFIND"
        do {
            _ = try await BoundedHTTPTransfer(configuration: silentTransferConfig, maximumBytes: 1024, preserveURLErrorCode: true).run(req)
            Issue.record("Expected silent timeout")
        } catch {
            #expect((error as? URLError)?.code == .timedOut)
            #expect((WebDAVClient.scanError(for: error) as? RemoteDriveScanError)?.reason == .timedOut)
        }
        do {
            _ = try await BoundedHTTPTransfer(configuration: silentTransferConfig, maximumBytes: 1024, preserveURLErrorCode: false).run(req)
            Issue.record("Expected silent timeout")
        } catch {
            #expect((WebDAVClient.scanError(for: error) as? RemoteDriveScanError)?.reason == .timedOut)
        }
        let silentClient = WebDAVClient(baseURL: silentBase, authorization: { _ in nil }, timeout: 0.25)
        do {
            _ = try await silentClient.listForScan(silentBase)
            Issue.record("Expected webdav silent timeout")
        } catch {
            #expect((error as? RemoteDriveScanError)?.reason == .timedOut)
        }

        // 2. Closed connection
        let closed = RawLoopbackServer(mode: .closeImmediately)
        defer { closed.stop() }
        let closedBase = try await closed.start().appendingPathComponent("dav")
        var closedReq = URLRequest(url: closedBase.appendingPathComponent("f/"))
        closedReq.httpMethod = "PROPFIND"
        do {
            _ = try await BoundedHTTPTransfer(configuration: silentTransferConfig, maximumBytes: 1024, preserveURLErrorCode: true).run(closedReq)
            Issue.record("Expected closed connection")
        } catch {
            #expect((error as? URLError)?.code == .networkConnectionLost)
            #expect((WebDAVClient.scanError(for: error) as? RemoteDriveScanError)?.reason == .unreachable)
        }
        do {
            _ = try await BoundedHTTPTransfer(configuration: silentTransferConfig, maximumBytes: 1024, preserveURLErrorCode: false).run(closedReq)
            Issue.record("Expected closed connection")
        } catch {
            #expect((WebDAVClient.scanError(for: error) as? RemoteDriveScanError)?.reason == .unreachable)
        }
        let closedClient = WebDAVClient(baseURL: closedBase, authorization: { _ in nil }, timeout: 2)
        do {
            _ = try await closedClient.listForScan(closedBase)
            Issue.record("Expected webdav closed connection")
        } catch {
            #expect((error as? RemoteDriveScanError)?.reason == .unreachable)
        }

        // 3. Refused connection (stopped loopback server)
        let stopped = RawLoopbackServer(mode: .closeImmediately)
        let refusedBase = try await stopped.start().appendingPathComponent("dav")
        stopped.stop()
        var refusedReq = URLRequest(url: refusedBase.appendingPathComponent("f/"))
        refusedReq.httpMethod = "PROPFIND"
        do {
            _ = try await BoundedHTTPTransfer(configuration: silentTransferConfig, maximumBytes: 1024, preserveURLErrorCode: true).run(refusedReq)
            Issue.record("Expected refused connection")
        } catch {
            #expect((error as? URLError)?.code == .cannotConnectToHost)
            #expect((WebDAVClient.scanError(for: error) as? RemoteDriveScanError)?.reason == .unreachable)
        }
        let refusedClient = WebDAVClient(baseURL: refusedBase, authorization: { _ in nil }, timeout: 2)
        do {
            _ = try await refusedClient.listForScan(refusedBase)
            Issue.record("Expected webdav refused connection")
        } catch {
            #expect((error as? RemoteDriveScanError)?.reason == .unreachable)
        }

        // 4. HTTP statuses, non-XML, too-large, refused redirect, 207 with refused children
        let other = try LoopbackHTTPServer { _ in .text("ok") }
        defer { other.stop() }
        let otherURL = try await other.start()
        let oversizedBody = Data(repeating: 0x41, count: WebDAVClient.listingLimit + 1024)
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
        let dav = WebDAVClient(baseURL: base, authorization: { _ in nil }, timeout: 5)
        let expected: [(String, RemoteDriveScanReason, Int?)] = [
            ("401", .signInNeeded, 401), ("403", .forbidden, 403), ("404", .vanished, 404),
            ("429", .serverBusy, 429), ("503", .serverBusy, 503), ("nonxml", .unreadable, 207),
            ("redirect", .unreadable, nil), ("toolarge", .tooLarge, nil)
        ]
        for (path, reason, status) in expected {
            let folder = base.appendingPathComponent(path, isDirectory: true)
            do {
                _ = try await dav.listForScan(folder)
                Issue.record("Expected error for /\(path)/")
            } catch {
                #expect((error as? RemoteDriveScanError) == .init(reason: reason, httpStatus: status), "WebDAV /\(path)/")
            }
        }
        let partialFolder = base.appendingPathComponent("partial207", isDirectory: true)
        let partialRows = try await dav.list(partialFolder)
        #expect(partialRows.map(\.name) == ["时轨之门.mkv"]) // browsing returns only usable entries
        let partialScan = try await dav.listForScan(partialFolder)
        #expect(partialScan.entries.map(\.name) == ["时轨之门.mkv"])
        #expect(partialScan.refusedChildren.count == 2)
        #expect(partialScan.refusedChildren.contains(.init(name: "Locked", isFolder: true, reason: .forbidden, httpStatus: 403)))
        #expect(partialScan.refusedChildren.contains(.init(name: "星环战记.mkv", isFolder: false, reason: .serverBusy, httpStatus: 500)))
    }

    @Test func cloudAndOneDriveClassifyLoopbackFailures() async throws {
        let clock = CloudTestClock()
        let other = try await CloudStubServer.start { _, _ in .json("{}") }
        defer { other.stop() }
        let big = Data(repeating: 0x20, count: 4 * 1024 * 1024 + 512)
        let api = try await CloudStubServer.start { request, _ in
            switch request.path {
            case "/v1.0/me/drive/items/s401/children": return .status(401)
            case "/v1.0/me/drive/items/s403/children": return .status(403)
            case "/v1.0/me/drive/items/s404/children": return .status(404)
            case "/v1.0/me/drive/items/s429/children": return .status(429, headers: ["Retry-After": "1"])
            case "/v1.0/me/drive/items/s503/children": return .status(503)
            case "/v1.0/me/drive/items/badjson/children": return .init(status: 200, body: Data("not-json".utf8))
            case "/v1.0/me/drive/items/redirect/children": return .status(302, headers: ["Location": other.address + "/x"])
            case "/v1.0/me/drive/items/toolarge/children": return .init(status: 200, body: big)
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
        let provider = CloudOneDriveProvider(accountKey: key, displayName: "OneDrive", client: client, apiBase: apiBase)
        let address = CloudDriveAddress(service: .oneDrive, accountKey: key)

        let expected: [(String, RemoteDriveScanReason, Int?)] = [
            ("s401", .signInNeeded, 401), ("s403", .forbidden, 403), ("s404", .vanished, 404),
            ("s429", .serverBusy, 429), ("s503", .serverBusy, 503), ("badjson", .unreadable, 200),
            ("redirect", .unreadable, nil), ("toolarge", .tooLarge, nil)
        ]
        for (itemID, reason, status) in expected {
            let directURL = URL(string: api.address + "/v1.0/me/drive/items/\(itemID)/children")!
            do {
                _ = try await client.json([String: String].self, CloudRequest(url: directURL, maximumRetryWait: 0))
                Issue.record("Expected CloudHTTPClient error for \(itemID)")
            } catch {
                #expect((error as? CloudError)?.scanError == .init(reason: reason, httpStatus: status), "CloudHTTP \(itemID)")
            }
            let folder = RemoteDriveFolder(url: address.url(itemID: itemID, name: itemID), itemID: itemID)
            do {
                _ = try await provider.listForScan(folder, options: .init(maximumRetryWait: 0))
                Issue.record("Expected OneDrive provider error for \(itemID)")
            } catch {
                #expect((error as? RemoteDriveScanError) == .init(reason: reason, httpStatus: status), "OneDrive \(itemID)")
            }
        }
    }

    private struct NoVolumes: CinemaVolumeProbing {
        func mountedVolumes() -> [CinemaVolume] { [] }
    }

    private static func oneDriveFixture(_ api: CloudStubServer, limits: CloudOneDriveProvider.ScanListingLimits = .init())
        -> (CloudOneDriveProvider, CloudDriveAddress) {
        let clock = CloudTestClock()
        let key = CloudRandom.accountKey()
        let record = CloudTokenRecord(refreshToken: UUID().uuidString, accessToken: UUID().uuidString,
                                      accessTokenExpiry: clock.now.addingTimeInterval(3600))
        let endpoint = CloudTokenEndpoint(service: .oneDrive, url: URL(string: api.address + "/unused")!,
                                          clientID: "stub", clientSecret: nil, clock: clock.clock)
        let manager = CloudTokenManager(service: .oneDrive, accountKey: key, vault: CloudTokenVault(store: InMemoryCloudCredentials()),
                                        endpoint: endpoint, clock: clock.clock, initialRecord: record)
        let client = CloudHTTPClient(service: .oneDrive, tokens: manager, clock: clock.clock, timeout: 5)
        let provider = CloudOneDriveProvider(accountKey: key, displayName: "OneDrive", client: client,
                                             apiBase: URL(string: api.address + "/v1.0")!, scanListingLimits: limits)
        return (provider, CloudDriveAddress(service: .oneDrive, accountKey: key))
    }

    @Test(arguments: ["missing-name", "empty-name", "invalid-id", "partial-206"])
    func oneDriveMalformedLaterPageNeverPrunesUnlistedExistingRows(scenario: String) async throws {
        let malformed: String
        let status: Int
        switch scenario {
        case "missing-name":
            malformed = #"{"id":"existing","file":{"mimeType":"video/mp4"}}"#; status = 200
        case "empty-name":
            malformed = #"{"id":"existing","name":"","folder":{}}"#; status = 200
        case "invalid-id":
            malformed = #"{"id":"","name":"Sub","folder":{}}"#; status = 200
        case "partial-206":
            malformed = #"{"id":"partial","name":"Partial.mkv","file":{"mimeType":"video/mp4"}}"#; status = 206
        default:
            Issue.record("Unexpected fixture scenario")
            return
        }
        let api = try await CloudStubServer.start { request, _ in
            switch request.path {
            case "/v1.0/me/drive/root/children":
                return .json(#"{"value":[{"id":"album","name":"Album","folder":{}},{"id":"anchor","name":"Anchor.mkv","file":{"mimeType":"video/mp4"}},{"id":"metadata","name":"Readme.txt","file":{"mimeType":"text/plain"}},{"id":"","name":".DS_Store","file":{}}]}"#)
            case "/v1.0/me/drive/items/album/children":
                return .json(#"{"value":[{"id":"staged","name":"Staged.mkv","file":{"mimeType":"video/mp4"}}],"@odata.nextLink":"/v1.0/me/drive/album-page2"}"#)
            case "/v1.0/me/drive/album-page2":
                return .json("{\"value\":[" + malformed + "]}", status: status)
            default:
                return .status(404)
            }
        }
        defer { api.stop() }
        let (drive, address) = Self.oneDriveFixture(api)
        let registry = RemoteDriveRegistry()
        registry.setProviders([drive], for: RemoteDriveGroup("r3-onedrive"))
        let resolver = CinemaVolumeResolver(probe: NoVolumes())
        let db = try SQLiteDatabase(path: ":memory:")
        defer { db.close() }
        let store = try CinemaStore(database: db, volumeResolver: resolver)
        let source = try store.upsertSource(CinemaSource(id: "od-r3", kind: .oneDrive, name: "OneDrive",
                                                        path: drive.rootFolder.url.absoluteString, shareID: drive.id))
        let old = CinemaEntry(id: "prior-film", sourceID: source.id, relativePath: "Album/Film.mkv",
                              title: "Film", stableURL: address.url(itemID: "existing", name: "Film.mkv"))
        let oldSubtree = CinemaEntry(id: "prior-subtree", sourceID: source.id, relativePath: "Album/Sub/Film2.mkv",
                                     title: "Film2", stableURL: address.url(itemID: "subtree-film", name: "Film2.mkv"))
        let gone = CinemaEntry(id: "gone", sourceID: source.id, relativePath: "Gone.mkv", title: "Gone",
                               stableURL: address.url(itemID: "gone", name: "Gone.mkv"))
        try store.commit(CinemaScanResult(entries: [old, oldSubtree, gone], missedPaths: []), for: source)

        let scan = try await CinemaScanner(volumeResolver: resolver, remoteListing: CinemaLiveRemoteListing(registry: registry)).scan(source)
        #expect(scan.entries.map(\.relativePath) == ["Anchor.mkv"])
        #expect(scan.missedPaths == [CinemaMissedPath(components: ["Album"], isFolder: true, reason: .unreadable, httpStatus: status)])
        #expect(api.requests.map(\.path) == ["/v1.0/me/drive/root/children", "/v1.0/me/drive/items/album/children",
                                            "/v1.0/me/drive/album-page2"])
        let committed = try store.commit(scan, for: source)
        #expect(committed.keptEntries == 2)
        let rows = try store.loadCatalog(persistHistory: false).entries
        #expect(Set(rows.map(\.relativePath)) == ["Anchor.mkv", "Album/Film.mkv", "Album/Sub/Film2.mkv"])
        #expect(Set(rows.map(\.id)).isSuperset(of: [old.id, oldSubtree.id]))

        // Ordinary browse is unchanged: it drops malformed rows and accepts the old 2xx behavior.
        let browsed = try await drive.list(RemoteDriveFolder(url: address.url(itemID: "album", name: "Album"), itemID: "album"))
        let expectedBrowse: Set<String> = status == 206 ? ["Staged.mkv", "Partial.mkv"] : ["Staged.mkv"]
        #expect(Set(browsed.map(\.name)) == expectedBrowse)
    }

    @Test func oneDriveScanCapsRawRowsAndUniquePagesButNotOrdinaryBrowse() async throws {
        let api = try await CloudStubServer.start { request, _ in
            switch request.path {
            case "/v1.0/me/drive/items/rows/children":
                return .json(#"{"value":[{"id":"a","name":"A.mkv","file":{"mimeType":"video/mp4"}},{"id":"ignored","name":".meta","file":{}}],"@odata.nextLink":"/v1.0/me/drive/raw-page2"}"#)
            case "/v1.0/me/drive/raw-page2":
                return .json(#"{"value":[{"id":"document","name":"Readme.txt","file":{"mimeType":"text/plain"}}],"@odata.nextLink":"/v1.0/me/drive/raw-page3"}"#)
            case "/v1.0/me/drive/raw-page3":
                return .json(#"{"value":[{"id":"b","name":"B.mkv","file":{"mimeType":"video/mp4"}}]}"#)
            case "/v1.0/me/drive/items/pages/children":
                return .json(#"{"value":[],"@odata.nextLink":"/v1.0/me/drive/empty-page2"}"#)
            case "/v1.0/me/drive/empty-page2":
                return .json(#"{"value":[],"@odata.nextLink":"/v1.0/me/drive/empty-page3"}"#)
            case "/v1.0/me/drive/empty-page3":
                return .json(#"{"value":[]}"#)
            case "/v1.0/me/drive/items/boundary/children":
                return .json(#"{"value":[{"id":"a","name":"A.mkv","file":{"mimeType":"video/mp4"}}],"@odata.nextLink":"/v1.0/me/drive/boundary-page2"}"#)
            case "/v1.0/me/drive/boundary-page2":
                return .json(#"{"value":[{"id":"metadata","name":"Readme.txt","file":{"mimeType":"text/plain"}}]}"#)
            default:
                return .status(404)
            }
        }
        defer { api.stop() }
        let (rowDrive, address) = Self.oneDriveFixture(api, limits: .init(rows: 2, pages: 10))
        let (pageDrive, pageAddress) = Self.oneDriveFixture(api, limits: .init(rows: 20, pages: 2))
        func folder(_ name: String, _ addr: CloudDriveAddress) -> RemoteDriveFolder {
            RemoteDriveFolder(url: addr.url(itemID: name, name: name), itemID: name)
        }
        let rows = folder("rows", address)
        await #expect(throws: RemoteDriveScanError(reason: .tooLarge)) {
            _ = try await rowDrive.listForScan(rows)
        }
        #expect(api.requests.map(\.path) == ["/v1.0/me/drive/items/rows/children", "/v1.0/me/drive/raw-page2"])

        let pageStart = api.requests.count
        await #expect(throws: RemoteDriveScanError(reason: .tooLarge)) {
            _ = try await pageDrive.listForScan(folder("pages", pageAddress))
        }
        #expect(api.requests.dropFirst(pageStart).map(\.path) == ["/v1.0/me/drive/items/pages/children", "/v1.0/me/drive/empty-page2"])

        let (boundaryDrive, boundaryAddress) = Self.oneDriveFixture(api, limits: .init(rows: 2, pages: 2))
        let boundaryStart = api.requests.count
        let accepted = try await boundaryDrive.listForScan(folder("boundary", boundaryAddress))
        #expect(accepted.entries.map(\.name) == ["A.mkv"])
        #expect(api.requests.dropFirst(boundaryStart).map(\.path) == ["/v1.0/me/drive/items/boundary/children", "/v1.0/me/drive/boundary-page2"])

        let browseStart = api.requests.count
        let browsed = try await rowDrive.list(rows)
        #expect(Set(browsed.map(\.name)) == ["A.mkv", "B.mkv"])
        #expect(api.requests.dropFirst(browseStart).map(\.path) == ["/v1.0/me/drive/items/rows/children",
                                                                    "/v1.0/me/drive/raw-page2", "/v1.0/me/drive/raw-page3"])
    }

    @Test func localDirectoryClassifiesFilesystemFailures() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent("flayer-scan-raw-" + UUID().uuidString, isDirectory: true)
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        defer {
            // Restore permissions before cleanup.
            let locked = root.appendingPathComponent("locked", isDirectory: true)
            _ = locked.path.withCString { Darwin.chmod($0, 0o700) }
            try? fm.removeItem(at: root)
        }

        // 1. chmod 000 subfolder -> openat errno
        let locked = root.appendingPathComponent("locked", isDirectory: true)
        try fm.createDirectory(at: locked, withIntermediateDirectories: true)
        #expect(locked.path.withCString { Darwin.chmod($0, 0o000) } == 0)
        let parentFD = root.path.withCString { Darwin.open($0, CatalogDisk.directoryFlags) }
        #expect(parentFD >= 0)
        defer { if parentFD >= 0 { close(parentFD) } }
        errno = 0
        let lockedFD = openat(parentFD, "locked", CatalogDisk.directoryFlags)
        let lockedErrno = errno
        if lockedFD >= 0 { close(lockedFD) }
        #expect(lockedFD < 0 && lockedErrno == EACCES)
        #expect(CinemaScanReason.forErrno(lockedErrno) == .forbidden)

        // 2. File removed between readdir and fstatat
        let vanishDir = root.appendingPathComponent("vanish", isDirectory: true)
        try fm.createDirectory(at: vanishDir, withIntermediateDirectories: true)
        let targetFile = vanishDir.appendingPathComponent("时轨之门.mkv")
        try Data("x".utf8).write(to: targetFile)
        let vanishFD = vanishDir.path.withCString { Darwin.open($0, CatalogDisk.directoryFlags) }
        #expect(vanishFD >= 0)
        let dir = fdopendir(vanishFD)
        #expect(dir != nil)
        defer { if let dir { closedir(dir) } }
        var seenFile = false
        while let raw = readdir(dir) {
            let len = Int(raw.pointee.d_namlen)
            let name = withUnsafeBytes(of: &raw.pointee.d_name) { String(bytes: $0.prefix(len), encoding: .utf8) }
            if name == "时轨之门.mkv" {
                seenFile = true
                try fm.removeItem(at: targetFile)
                var st = stat()
                errno = 0
                let rc = fstatat(dirfd(dir), "时轨之门.mkv", &st, AT_SYMLINK_NOFOLLOW)
                let err = errno
                #expect(rc != 0 && err == ENOENT)
                #expect(CinemaScanReason.forErrno(err) == .vanished)
            }
        }
        #expect(seenFile)

        // 3. Folder replaced during reading (inode changes)
        let swapDir = root.appendingPathComponent("swap", isDirectory: true)
        try fm.createDirectory(at: swapDir, withIntermediateDirectories: true)
        let swapFD = swapDir.path.withCString { Darwin.open($0, CatalogDisk.directoryFlags) }
        #expect(swapFD >= 0)
        var beforeStat = stat()
        #expect(fstat(swapFD, &beforeStat) == 0)
        let registered = try CinemaDirectory.Identity(swapFD)
        close(swapFD)
        let movedAside = root.appendingPathComponent("swap-old", isDirectory: true)
        try fm.moveItem(at: swapDir, to: movedAside)
        try fm.createDirectory(at: swapDir, withIntermediateDirectories: true)
        let afterFD = swapDir.path.withCString { Darwin.open($0, CatalogDisk.directoryFlags) }
        #expect(afterFD >= 0)
        var afterStat = stat()
        #expect(fstat(afterFD, &afterStat) == 0)
        let replaced = try CinemaDirectory.Identity(afterFD)
        close(afterFD)
        #expect(replaced != registered)
        #expect(beforeStat.st_ino != afterStat.st_ino)

        // 4. Non-UTF-8 filename probe on local filesystem (APFS typically rejects invalid UTF-8 with EILSEQ)
        let nonUTF8Dir = root.appendingPathComponent("nonutf8", isDirectory: true)
        try fm.createDirectory(at: nonUTF8Dir, withIntermediateDirectories: true)
        let dirFD = nonUTF8Dir.path.withCString { Darwin.open($0, CatalogDisk.directoryFlags) }
        #expect(dirFD >= 0)
        defer { if dirFD >= 0 { close(dirFD) } }
        let badBytes: [CChar] = [CChar(bitPattern: 0xFF), CChar(bitPattern: 0xFE), 0x2E, 0x6D, 0x6B, 0x76, 0]
        errno = 0
        let createdFD = badBytes.withUnsafeBufferPointer { buf in
            openat(dirFD, buf.baseAddress!, O_CREAT | O_WRONLY | O_CLOEXEC, 0o600)
        }
        let nonUTF8Errno = errno
        if createdFD >= 0 {
            close(createdFD)
            let report = try CinemaDirectory.read(nonUTF8Dir.resolvingSymlinksInPath(), limit: 8)
            #expect(report.rows.isEmpty && report.skippedInvalidUTF8 == 1)
        } else {
            #expect(nonUTF8Errno == EILSEQ || nonUTF8Errno == EINVAL)
            // This filesystem rejected the name; exercise the shipped decoder, not a fictitious directory row.
            let decoded = badBytes.withUnsafeBytes { CinemaDirectory.decodeEntryName(UnsafeRawBufferPointer(rebasing: $0.dropLast())) }
            #expect(decoded == nil)
        }
    }
}
