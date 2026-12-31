import Darwin
import Foundation
import Testing
import os
@testable import Flayer

@Suite("Round 3: a missing listing is not a missing film", .serialized)
struct CinemaScanR3PreservationTests {
    private struct NoVolumes: CinemaVolumeProbing {
        func mountedVolumes() -> [CinemaVolume] { [] }
    }

    private static func folder(_ href: String) -> String {
        response(href, type: "<D:resourcetype><D:collection/></D:resourcetype>")
    }

    private static func response(_ href: String, type: String = "<D:resourcetype/>") -> String {
        "<D:response><D:href>\(href)</D:href><D:propstat><D:prop>\(type)</D:prop>"
            + "<D:status>HTTP/1.1 200 OK</D:status></D:propstat></D:response>"
    }

    private struct Observation {
        let result: CinemaScanResult?
        let listingFailure: CinemaScanListingError?
        let rows: Set<String>
        let logs: [String]
        let requests: [String]
    }

    /// Use actual Depth: 1 responses, real provider, production traversal and a private SQLite generation.
    /// Keep root listing refusal distinct from a store that declined an incorrectly empty candidate.
    private func exercise(rootPath: String = "/dav/", seed: [String], pages: [String: [String]],
                          folderStatuses: [String: Int] = [:]) async throws -> Observation {
        let requests = OSAllocatedUnfairLock(initialState: [String]())
        let server = try LoopbackHTTPServer { request in
            requests.withLock { $0.append(request.target) }
            guard request.method == "PROPFIND", request.header("depth") == "1" else { return .notFound }
            if let status = folderStatuses[request.target] {
                return .text("", status: status, type: "text/plain")
            }
            guard let rows = pages[request.target] else { return .notFound }
            return .text("<D:multistatus xmlns:D=\"DAV:\">" + rows.joined() + "</D:multistatus>",
                         status: 207, type: "application/xml")
        }
        defer { server.stop() }
        let host = try await server.start()
        let base = try #require(URL(string: host.absoluteString + rootPath))
        let resolver = CinemaVolumeResolver(probe: NoVolumes())
        let databaseFolder = try ArtworkTestSupport.scratchFolder("scan-r3-preservation")
        defer { try? FileManager.default.removeItem(at: databaseFolder) }
        let store = try CinemaStore(path: databaseFolder.appendingPathComponent("cinema.sqlite").path, volumeResolver: resolver)
        let drive = WebDAVDriveProvider(id: "r3-dav", displayName: "DAV", baseURL: base, credentials: { nil })
        let registry = RemoteDriveRegistry()
        registry.setProviders([drive], for: .webDAV)
        let source = CinemaSource(id: "r3-source", kind: .webDAV, name: "DAV", path: base.absoluteString, shareID: drive.id)
        try store.upsertSource(source)
        let initial = seed.enumerated().map { index, path in
            CinemaEntry(id: "seed-\(index)", sourceID: source.id, relativePath: path, title: "时轨之门",
                        stableURL: base.appendingPathComponent(path))
        }
        try store.commit(CinemaScanResult(entries: initial, missedPaths: []), for: source)
        let lines = OSAllocatedUnfairLock(initialState: [String]())
        let scanner = CinemaScanner(volumeResolver: resolver, remoteListing: CinemaLiveRemoteListing(registry: registry),
                                    logSink: { line in lines.withLock { $0.append(line) } })
        var result: CinemaScanResult?, listingFailure: CinemaScanListingError?
        do {
            let scanned = try await scanner.scan(source)
            try store.commit(scanned, for: source)
            result = scanned
        } catch let error as CinemaScanListingError {
            listingFailure = error
        } catch CinemaError.emptyScan {
            // No listingFailure: the A2 oracle must fail if only the store, not the listing, protected the root.
        }
        let rows = Set(try store.loadCatalog(persistHistory: false).entries.map(\.relativePath))
        return Observation(result: result, listingFailure: listingFailure, rows: rows,
                           logs: lines.withLock { $0 }, requests: requests.withLock { $0 })
    }

    @Test(arguments: [false, true]) func a1MixedAndUniformNormalizationAtRootAndSubfolder(selectFolderAsRoot: Bool) async throws {
        let nfc = "/dav/Caf%C3%A9/", nfd = "/dav/Cafe%CC%81/"
        for selfHref in [nfc, nfd] {
            let root = selectFolderAsRoot ? nfc : "/dav/"
            let prefix = selectFolderAsRoot ? "" : "Café/"
            let file = prefix + "Film.mkv"
            var pages = [nfc: [Self.folder(selfHref), Self.response(nfd + "Film.mkv"), Self.response(nfc + "next.mkv")]]
            if !selectFolderAsRoot {
                pages["/dav/"] = [Self.folder("/dav/"), Self.folder(nfc), Self.response("/dav/top.mkv")]
            }
            // Even if all the source's own and child rows use the other spelling, the root is not unreadable.
            if selfHref == nfd { pages[nfc] = [Self.folder(nfd), Self.response(nfd + "Film.mkv"), Self.response(nfd + "next.mkv")] }
            let observed = try await exercise(rootPath: root, seed: [file, "gone.mkv"], pages: pages)
            #expect(observed.listingFailure == nil)
            #expect(observed.result?.isPartial == false)
            #expect(observed.rows == Set([file, prefix + "next.mkv"] + (selectFolderAsRoot ? [] : ["top.mkv"])))
        }
    }

    @Test func a2Empty207BelowRootPreservesExistingFilmButPrunesListedSibling() async throws {
        let observed = try await exercise(seed: ["Album/Film.mkv", "gone.mkv"], pages: [
            "/dav/": [Self.folder("/dav/"), Self.folder("/dav/Album/"), Self.response("/dav/ok.mkv")],
            "/dav/Album/": []
        ])
        #expect(observed.result?.missedPaths == [CinemaMissedPath(components: ["Album"], isFolder: true, reason: .unreadable, httpStatus: 207)])
        #expect(observed.rows == ["Album/Film.mkv", "ok.mkv"])
    }

    @Test func a2Empty207AtRootIsAnUnreadableListingNotAnEmptyGeneration() async throws {
        let observed = try await exercise(seed: ["Film.mkv"], pages: ["/dav/": []])
        #expect(observed.listingFailure == CinemaScanListingError(reason: .unreadable, httpStatus: 207))
        #expect(observed.rows == ["Film.mkv"])
    }

    @Test(arguments: [false, true]) func a2ChildOnly207IsACompleteListing(root: Bool) async throws {
        let observed: Observation
        let expected: Set<String>
        if root {
            observed = try await exercise(seed: ["Film.mkv", "gone.mkv"], pages: ["/dav/": [Self.response("/dav/new.mkv")]])
            expected = ["new.mkv"]
        } else {
            observed = try await exercise(seed: ["Album/Film.mkv", "gone.mkv"], pages: [
                "/dav/": [Self.folder("/dav/"), Self.folder("/dav/Album/"), Self.response("/dav/ok.mkv")],
                "/dav/Album/": [Self.response("/dav/Album/new.mkv")]
            ])
            expected = ["Album/new.mkv", "ok.mkv"]
        }
        #expect(observed.listingFailure == nil)
        #expect(observed.result?.isPartial == false)
        #expect(observed.rows == expected)
    }

    @Test func a2AnIgnoredDirectChildStillCountsAsInsideTheRequestedFolder() async throws {
        let observed = try await exercise(seed: ["Album/gone.mkv"], pages: [
            "/dav/": [Self.folder("/dav/"), Self.folder("/dav/Album/"), Self.response("/dav/ok.mkv")],
            "/dav/Album/": [Self.response("/dav/Album/.private")]
        ])
        #expect(observed.result?.isPartial == false)
        #expect(observed.rows == ["ok.mkv"])
    }

    private static func unstatedType(_ href: String, type404: Bool) -> String {
        let failed = type404 ? "<D:propstat><D:prop><D:resourcetype/></D:prop><D:status>HTTP/1.1 404 Not Found</D:status></D:propstat>" : ""
        return "<D:response><D:href>\(href)</D:href><D:propstat><D:prop><D:getcontentlength>27</D:getcontentlength></D:prop>"
            + "<D:status>HTTP/1.1 200 OK</D:status></D:propstat>\(failed)</D:response>"
    }

    @Test(arguments: [false, true]) func a3UnknownNonVideoProtectsSubtreeWithoutMakingScanPartial(type404: Bool) async throws {
        let rows = [Self.folder("/dav/"), Self.response("/dav/control.mkv")] +
            ["Film.mkv", "Ambiguous", "Archive.m3u", ".private", "@eaDir", "Bundle.photoslibrary"].map { Self.unstatedType("/dav/" + $0, type404: type404) }
        let observed = try await exercise(seed: ["Ambiguous/Seen.mkv", "Ambiguous2/Gone.mkv", "Film.mkv/Seen.mkv", "Archive.m3u/Seen.mkv", ".private/old.mkv", "@eaDir/old.mkv",
                                                "Bundle.photoslibrary/old.mkv", "gone.mkv"],
                                          pages: ["/dav/": rows])
        #expect(observed.result?.isPartial == false)
        #expect(observed.result?.skippedRows == 2) // Only Ambiguous and Archive.m3u, not the published inferred video.
        #expect(observed.rows == ["Film.mkv", "control.mkv", "Ambiguous/Seen.mkv", "Film.mkv/Seen.mkv", "Archive.m3u/Seen.mkv"])
    }

    @Test(arguments: [false, true]) func a3TrailingSlashWithoutTypeIsAnUnreadableFolder(type404: Bool) async throws {
        let observed = try await exercise(seed: ["Album/Film.mkv", "gone.mkv"], pages: [
            "/dav/": [Self.folder("/dav/"), Self.response("/dav/control.mkv"), Self.unstatedType("/dav/Album/", type404: type404)]
        ])
        let missed = try #require(observed.result?.missedPaths)
        #expect(missed.count == 1 && missed.first?.components == ["Album"] && missed.first?.isFolder == true && missed.first?.reason == .unreadable)
        #expect(observed.rows == ["Album/Film.mkv", "control.mkv"])
    }

    @Test(arguments: [401, 429, 500]) func refusedChildDoesNotStopTheScan(status: Int) async throws {
        let refusal = "<D:response><D:href>/dav/Refused/</D:href><D:status>HTTP/1.1 \(status) Failure</D:status></D:response>"
        let observed = try await exercise(seed: ["Refused/Film.mkv", "Waiting/Film.mkv", "gone.mkv"], pages: [
            "/dav/": [Self.folder("/dav/"), Self.folder("/dav/Waiting/"), Self.response("/dav/new.mkv"), refusal],
            "/dav/Waiting/": [Self.folder("/dav/Waiting/"), Self.response("/dav/Waiting/Next.mkv")]
        ])
        let result = try #require(observed.result)
        let reason: CinemaScanReason = status == 401 ? .signInNeeded : .serverBusy
        #expect(result.isPartial)
        #expect(result.sourceIsOnline)
        #expect(observed.requests == ["/dav/", "/dav/Waiting/"])
        #expect(result.missedPaths == [.init(components: ["Refused"], isFolder: true, reason: reason, httpStatus: status)])
        #expect(observed.rows == ["Refused/Film.mkv", "Waiting/Next.mkv", "new.mkv"])
    }

    @Test func refusedChildThenFolder401StopsAndPreservesUnvisitedFolders() async throws {
        let refusal = "<D:response><D:href>/dav/Refused/</D:href><D:status>HTTP/1.1 401 Unauthorized</D:status></D:response>"
        // The provider sorts folder names before the scanner's LIFO walk. Waiting is requested
        // first; Queued's deliberately valid page must not be requested after Waiting's HTTP 401.
        let observed = try await exercise(seed: ["Refused/Film.mkv", "Waiting/Film.mkv", "Queued/Film.mkv", "gone.mkv"], pages: [
            "/dav/": [Self.folder("/dav/"), Self.folder("/dav/Queued/"), Self.folder("/dav/Waiting/"),
                      Self.response("/dav/new.mkv"), refusal],
            "/dav/Queued/": [Self.folder("/dav/Queued/"), Self.response("/dav/Queued/Next.mkv")]
        ], folderStatuses: ["/dav/Waiting/": 401])
        let result = try #require(observed.result)
        #expect(result.isPartial)
        #expect(!result.sourceIsOnline)
        #expect(observed.requests == ["/dav/", "/dav/Waiting/"])
        #expect(Set(result.missedPaths) == Set(["Refused", "Waiting", "Queued"].map {
            CinemaMissedPath(components: [$0], isFolder: true, reason: .signInNeeded, httpStatus: 401)
        }))
        #expect(observed.rows == ["Refused/Film.mkv", "Waiting/Film.mkv", "Queued/Film.mkv", "new.mkv"])
    }

    @Test func correction3UnknownNonVideoRowsDoNotConsumeTheWalkLimit() async throws {
        // 10,001 untyped poster/metadata names fit the DAV page cap but exceed the default walk cap by themselves.
        let page = [Self.folder("/dav/"), Self.response("/dav/new.mkv")]
            + (0..<10_001).map { Self.unstatedType("/dav/Meta\($0).nfo", type404: false) }
        let observed = try await exercise(seed: ["Meta0.nfo/Film.mkv", "gone.mkv"], pages: ["/dav/": page])
        #expect(observed.result?.isPartial == false)
        #expect(observed.result?.skippedRows == 10_001)
        #expect(observed.rows == ["Meta0.nfo/Film.mkv", "new.mkv"])
    }

    @Test func correction2LargeStaleGenerationKeepsExactRowsAndReportsCommitDuration() throws {
        let db = try SQLiteDatabase(path: ":memory:")
        defer { db.close() }
        let store = try CinemaStore(database: db, volumeResolver: CinemaVolumeResolver(probe: NoVolumes()))
        let base = try #require(URL(string: "https://dav.example.com/dav/"))
        let source = CinemaSource(id: "scale-source", kind: .webDAV, name: "DAV", path: base.absoluteString, shareID: "dav")
        try store.upsertSource(source)
        func fixture(_ id: String, _ path: String) -> CinemaEntry {
            CinemaEntry(id: id, sourceID: source.id, relativePath: path, title: "时轨之门", stableURL: base.appendingPathComponent(path))
        }
        var initial = [CinemaEntry](), expected = Set<String>()
        var missed = [CinemaMissedPath](), preserved = [[String]]()
        for i in 0..<5_000 {
            // Swift String/Array hashing must preserve the same canonical (not byte or case insensitive) equality.
            let folder = "Café-\(i)"
            missed.append(.init(components: ["Cafe\u{301}-\(i)"], isFolder: true, reason: .timedOut))
            preserved.append(["Meta\(i)"])
            let a = "missed-\(i)a", b = "missed-\(i)b", p = "preserved-\(i)"
            initial += [fixture(a, folder + "/One.mkv"), fixture(b, folder + "/Child/Two.mkv"),
                        fixture(p, "Meta\(i)/Old.mkv"), fixture("gone-\(i)", "café-\(i)/Gone.mkv")]
            expected.formUnion([a, b, p])
        }
        try #require(initial.count == 20_000)
        try store.commit(CinemaScanResult(entries: initial, missedPaths: []), for: source)
        let fresh = fixture("fresh", "new.mkv")
        expected.insert(fresh.id)
        let candidate = CinemaScanResult(entries: [fresh], missedPaths: missed, preservedSkippedPaths: preserved)
        let start = ContinuousClock.now
        let outcome = try store.commit(candidate, for: source)
        let elapsed = start.duration(to: .now)
        // Time is diagnostic, not a gate; compare the equivalent linear matcher and set matcher on these same rows.
        print("scan-r3-prefix-scale: actual commit \(elapsed); stale=20000 missed=5000 preserved=5000 kept=\(outcome.keptEntries)")
        #expect(outcome.keptEntries == 10_000)
        let actual = Set(try db.query("SELECT id FROM cinema_entry WHERE source_id=? AND manual=0", [.text(source.id)]).compactMap { $0["id"]?.stringValue })
        #expect(actual == expected)
    }

    @MainActor @Test func a4RenamedUnrepresentableGooglePickPreservesOnlyTheSameStableID() async throws {
        let tmp = try ArtworkTestSupport.scratchFolder("scan-r3-cloud")
        defer { try? FileManager.default.removeItem(at: tmp) }
        let registry = RemoteDriveRegistry()
        let library = MediaLibrary(databaseURL: tmp.appendingPathComponent("library.sqlite"), drives: registry)
        defer { library.close() }
        let picks = CloudPickedItemsStore(library: library, recordsHistory: { false })
        let key = CloudRandom.accountKey()
        let clock = CloudTestClock()
        let server = try await CloudStubServer.start { _, _ in .status(500) }
        defer { server.stop() }
        let endpoint = CloudTokenEndpoint(service: .googleDrive, url: URL(string: server.address + "/unused")!,
                                          clientID: "stub", clientSecret: nil, clock: clock.clock)
        // Domain: a signed-in local picker. Supply generated, inert in-memory data, never Keychain or OAuth.
        let signedIn = CloudTokenRecord(refreshToken: UUID().uuidString, accessToken: UUID().uuidString,
                                        accessTokenExpiry: clock.now.addingTimeInterval(3600))
        let manager = CloudTokenManager(service: .googleDrive, accountKey: key, vault: CloudTokenVault(store: InMemoryCloudCredentials()),
                                        endpoint: endpoint, clock: clock.clock, initialRecord: signedIn)
        let drive = CloudGoogleDriveProvider(accountKey: key, displayName: "Drive",
                                             client: CloudHTTPClient(service: .googleDrive, tokens: manager, clock: clock.clock),
                                             items: picks, apiBase: URL(string: server.address)!)
        registry.setProviders([drive], for: RemoteDriveGroup("r3-google"))
        func pick(_ id: String, _ name: String) -> CloudPickedItem {
            CloudPickedItem(accountKey: key, fileID: id, name: name, mimeType: "video/mp4", size: 8, version: nil, addedAt: clock.now)
        }
        try picks.save([pick("same", "ACDC Live.mkv"), pick("control", "星环战记.mkv")], accountKey: key, context: picks.writeContext())
        let resolver = CinemaVolumeResolver(probe: NoVolumes())
        let source = CinemaSource(id: "g-source", kind: .googleDrive, name: "Drive", path: drive.rootFolder.url.absoluteString, shareID: drive.id)
        let store = try CinemaStore(path: tmp.appendingPathComponent("cinema.sqlite").path, volumeResolver: resolver)
        try store.upsertSource(source)
        let scanner = CinemaScanner(volumeResolver: resolver, remoteListing: CinemaLiveRemoteListing(registry: registry))
        let initial = try await scanner.scan(source)
        let initialID = try #require(initial.entries.first(where: { $0.relativePath == "ACDC Live.mkv" })?.id)
        let address = CloudDriveAddress(service: .googleDrive, accountKey: key)
        let gone = try CinemaEntry.remoteFile(address.url(itemID: "gone", name: "晴空物语.mkv"), source: source, name: "晴空物语.mkv")
        try store.commit(CinemaScanResult(entries: initial.entries + [gone], missedPaths: []), for: source)
        try picks.save([pick("same", "AC/DC Live.mkv")], accountKey: key, context: picks.writeContext())
        let scanned = try await scanner.scan(source)
        #expect(!scanned.isPartial && scanned.skippedRows == 1)
        try store.commit(scanned, for: source)
        let retained = try store.loadCatalog(persistHistory: false).entries
        #expect(retained.contains { $0.id == initialID && $0.relativePath == "ACDC Live.mkv" })
        #expect(Set(retained.map(\.relativePath)) == ["ACDC Live.mkv", "星环战记.mkv"])
        #expect(server.requests.isEmpty)
    }

    @Test(arguments: ["", "/outside/other.mkv", "/dav/bad%5Cname.mkv"])
    func b1StatuslessUnattributableRowIsSkippedButDirectChildIsMissed(href: String) async throws {
        let bare: (String) -> String = { "<D:response><D:href>\($0)</D:href></D:response>" }
        let observed = try await exercise(seed: ["Named/film.mkv", "gone.mkv"], pages: [
            "/dav/": [Self.folder("/dav/"), Self.response("/dav/live.mkv"), bare(href), bare("/dav/Named")]
        ])
        let scan = try #require(observed.result)
        #expect(scan.skippedRows == 1 && scan.missedPaths.count == 1 && scan.missedPaths[0].components == ["Named"])
        #expect(observed.rows == ["live.mkv", "Named/film.mkv"])
    }

    @Test func c4LogCountsTheParentOfARefusedFileLikeTheReport() async throws {
        let observed = try await exercise(seed: ["gone.mkv"], pages: [
            "/dav/": [Self.folder("/dav/"), Self.response("/dav/live.mkv"),
                      "<D:response><D:href>/dav/File.mkv</D:href><D:status>HTTP/1.1 403 Forbidden</D:status></D:response>"]
        ])
        let scan = try #require(observed.result)
        #expect(scan.missedFolderCount == 1)
        #expect(observed.logs.contains { $0.hasPrefix("scan_finished ") && $0.contains(" missed=\(scan.missedFolderCount) ") })
    }

    @Test func c5ProductionBudgetCountsUndecodableInputWhenVolumeRejectsItsCreation() throws {
        var visited = 0
        func consume(_ bytes: [UInt8]) throws -> CinemaDirectory.DirectoryName {
            try bytes.withUnsafeBytes { try CinemaDirectory.budgetedName($0, visited: &visited, limit: 1) }
        }
        for dot in [[UInt8(46)], [46, 46]] {
            guard case .dot = try consume(dot) else { Issue.record("structural entry must not consume a slot"); return }
        }
        guard case .invalidUTF8 = try consume([0xff]) else { Issue.record("invalid byte accepted as a filename"); return }
        #expect(visited == 1)
        do { _ = try consume(Array("visible.mkv".utf8)); Issue.record("a second non-dot dirent exceeded the budget") }
        catch let error as CinemaError { #expect(error == .scanLimitExceeded) }
    }

    @Test func c5RawFilenameConsumesOneDirectorySlotOnSupportingFilesystems() throws {
        let root = try ArtworkTestSupport.scratchFolder("scan-r3-raw-name").resolvingSymlinksInPath()
        defer { try? FileManager.default.removeItem(at: root) }
        let dirFD = root.path.withCString { Darwin.open($0, O_RDONLY | O_DIRECTORY) }
        try #require(dirFD >= 0)
        defer { Darwin.close(dirFD) }
        let invalid: [CChar] = [-1, 0]
        let file = invalid.withUnsafeBufferPointer { Darwin.openat(dirFD, $0.baseAddress!, O_WRONLY | O_CREAT | O_EXCL, mode_t(0o600)) }
        let createErrno = errno
        if file >= 0 {
            Darwin.close(file)
            defer { _ = invalid.withUnsafeBufferPointer { Darwin.unlinkat(dirFD, $0.baseAddress!, 0) } }
            #expect(throws: CinemaError.scanLimitExceeded) { _ = try CinemaDirectory.read(root, limit: 0) }
            let page = try CinemaDirectory.read(root, limit: 1)
            #expect(page.visited == 1 && page.skippedInvalidUTF8 == 1 && page.rows.isEmpty)
        } else {
            #expect(createErrno == EILSEQ || createErrno == EINVAL)
            print("scan-r3-c5: filesystem refused invalid d_name; openat errno=\(createErrno)")
        }
        try Data().write(to: root.appendingPathComponent("visible.mkv"))
        #expect(throws: CinemaError.scanLimitExceeded) { _ = try CinemaDirectory.read(root, limit: 0) }
        #expect(try CinemaDirectory.read(root, limit: 1).visited == 1)
    }
}
