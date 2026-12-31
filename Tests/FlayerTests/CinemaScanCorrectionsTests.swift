import Darwin
import Foundation
import Testing
import os
@testable import Flayer

/// Regression tests for Round 2 corrections (A1–A3, B1–B3, C1–C7, D2, D4).
/// Run once before applying fixes (`scan-r2-red`) to confirm every correction fails
/// against the pre-fix tree, and again after fixes (`scan-r2-green`).
@Suite("Cinema scan round-2 corrections", .serialized, .timeLimit(.minutes(2)))
struct CinemaScanCorrectionsTests {
    private let fm = FileManager.default
    private let marker = Data("cinema r2 fixture".utf8)

    private func scratch(_ label: String) throws -> URL {
        let dir = fm.temporaryDirectory.appendingPathComponent("flayer-r2-\(label)-" + UUID().uuidString, isDirectory: true)
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.resolvingSymlinksInPath()
    }

    private final class EmptyVolumes: CinemaVolumeProbing, @unchecked Sendable {
        func mountedVolumes() -> [CinemaVolume] { [] }
    }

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

    private final class ScriptedRemote: CinemaRemoteListing, @unchecked Sendable {
        private let state: OSAllocatedUnfairLock<(root: RemoteDriveFolder, configured: RemoteDriveFolder, ready: Bool, rev: UInt64)>
        let handler: @Sendable (RemoteDriveFolder, CinemaSource, RemoteDriveScanOptions) async throws -> RemoteDriveScanListing

        init(root: RemoteDriveFolder, configured: RemoteDriveFolder? = nil, ready: Bool = true, revision: UInt64 = 1,
             handler: @escaping @Sendable (RemoteDriveFolder, CinemaSource, RemoteDriveScanOptions) async throws -> RemoteDriveScanListing) {
            self.state = OSAllocatedUnfairLock(initialState: (root, configured ?? root, ready, revision))
            self.handler = handler
        }

        var revision: UInt64 { state.withLock { $0.rev } }
        func setReady(_ value: Bool) { state.withLock { $0.ready = value } }
        func setConfiguredRoot(_ folder: RemoteDriveFolder) { state.withLock { $0.configured = folder } }
        func root(for source: CinemaSource) throws -> RemoteDriveFolder { state.withLock { $0.root } }
        func configuredRoot(for source: CinemaSource) throws -> RemoteDriveFolder { state.withLock { $0.configured } }
        func isReady(for source: CinemaSource) -> Bool { state.withLock { $0.ready } }
        func listForScan(_ folder: RemoteDriveFolder, source: CinemaSource, options: RemoteDriveScanOptions) async throws -> RemoteDriveScanListing {
            try await handler(folder, source, options)
        }
    }

    // MARK: - A1: NFC / NFD sibling folders

    @Test func a1SiblingFoldersDifferingOnlyInUnicodeFormAreBothWalkedAndNeverDeleted() async throws {
        // 1. Real WebDAV 207 listing with both /dav/Caf%C3%A9/ (NFC) and /dav/Cafe%CC%81/ (NFD)
        let server = try LoopbackHTTPServer { req in
            switch req.target {
            case "/dav/", "/dav":
                return .init(status: 207, headers: ["Content-Type": "application/xml"], body: Self.multistatus([
                    Self.okRow("/dav/", folder: true),
                    Self.okRow("/dav/Caf%C3%A9/", folder: true),
                    Self.okRow("/dav/Cafe%CC%81/", folder: true)
                ]))
            case "/dav/Caf%C3%A9/":
                return .init(status: 207, headers: ["Content-Type": "application/xml"], body: Self.multistatus([
                    Self.okRow("/dav/Caf%C3%A9/", folder: true),
                    Self.okRow("/dav/Caf%C3%A9/%E6%97%B6%E8%BD%A8%E4%B9%8B%E9%97%A8.mkv", size: 100)
                ]))
            case "/dav/Cafe%CC%81/":
                return .init(status: 207, headers: ["Content-Type": "application/xml"], body: Self.multistatus([
                    Self.okRow("/dav/Cafe%CC%81/", folder: true),
                    Self.okRow("/dav/Cafe%CC%81/%E6%98%9F%E7%8E%AF%E6%88%98%E8%AE%B0.mkv", size: 200)
                ]))
            default:
                return .init(status: 404, body: Data())
            }
        }
        defer { server.stop() }
        let base = try await server.start().appendingPathComponent("dav", isDirectory: true)
        let drive = WebDAVDriveProvider(id: "dav-a1", displayName: "DAV", baseURL: base, credentials: { nil })
        let rootListing = try await drive.listForScan(drive.rootFolder, options: .init(timeout: 5))
        #expect(rootListing.entries.count == 2, "WebDAV listForScan must keep both NFC and NFD sibling folders")

        let registry = RemoteDriveRegistry()
        registry.setProviders([drive], for: .webDAV)
        let source = CinemaSource(id: "a1-dav", kind: .webDAV, name: "DAV", path: base.absoluteString, shareID: "dav-a1")
        let scanner = CinemaScanner(volumeResolver: CinemaVolumeResolver(probe: EmptyVolumes()),
                                    remoteListing: CinemaLiveRemoteListing(registry: registry))
        let scan = try await scanner.scan(source)
        #expect(!scan.isPartial)
        #expect(scan.listedFolders == 3, "root + NFC Café + NFD Café must all be listed")
        #expect(Set(scan.entries.map(\.title)) == ["时轨之门", "星环战记"])

        // 2. OneDrive sibling folders with two distinct itemIDs and NFC vs NFD names, one failing
        let odRoot = URL(string: "flayer-onedrive://drive-a1/root")!
        let odNFC = URL(string: "flayer-onedrive://drive-a1/item-nfc")!
        let odNFD = URL(string: "flayer-onedrive://drive-a1/item-nfd")!
        let odSource = CinemaSource(id: "a1-od", kind: .oneDrive, name: "OD", path: odRoot.absoluteString, shareID: "od-a1")
        let odListing = ScriptedRemote(root: RemoteDriveFolder(url: odRoot, itemID: "root")) { folder, _, _ in
            switch folder.itemID {
            case "root":
                return RemoteDriveScanListing(entries: [
                    NetworkShareEntry(url: odNFC, name: "Caf\u{00E9}", kind: .folder, size: nil, modified: nil, itemID: "item-nfc"),
                    NetworkShareEntry(url: odNFD, name: "Cafe\u{0301}", kind: .folder, size: nil, modified: nil, itemID: "item-nfd")
                ])
            case "item-nfc":
                return RemoteDriveScanListing(entries: [
                    NetworkShareEntry(url: URL(string: "flayer-onedrive://drive-a1/v1")!, name: "时轨之门.mkv", kind: .media, size: 10, modified: nil, itemID: "v1")
                ])
            case "item-nfd":
                throw RemoteDriveScanError(reason: .forbidden, httpStatus: 403)
            default:
                return RemoteDriveScanListing(entries: [])
            }
        }
        let odScan = try await CinemaScanner(volumeResolver: CinemaVolumeResolver(probe: EmptyVolumes()),
                                             remoteListing: odListing).scan(odSource)
        #expect(odScan.isPartial, "NFD sibling failure must make the scan partial, never drop it")
        #expect(odScan.listedFolders == 2)
        #expect(odScan.missedPaths.count == 1 && odScan.missedPaths.first?.reason == .forbidden)
        #expect(odScan.entries.map(\.title) == ["时轨之门"])
    }

    // MARK: - A2: Refused child with video-like name protects both itself and everything below it

    @Test func a2RefusedChildWithVideoLikeNameProtectsBothItselfAndItsSubtree() async throws {
        let server = try LoopbackHTTPServer { req in
            if req.path == "/dav/" || req.path == "/dav" {
                return .init(status: 207, headers: ["Content-Type": "application/xml"], body: Self.multistatus([
                    Self.okRow("/dav/", folder: true),
                    Self.okRow("/dav/Keep.mkv", size: 10),
                    Self.deniedRow("/dav/Film.2020.mkv", status: 403, folder: false)
                ]))
            }
            return .init(status: 404, body: Data())
        }
        defer { server.stop() }
        let root = try scratch("a2")
        defer { try? fm.removeItem(at: root) }
        let base = try await server.start().appendingPathComponent("dav", isDirectory: true)
        let drive = WebDAVDriveProvider(id: "dav-a2", displayName: "DAV", baseURL: base, credentials: { nil })
        let registry = RemoteDriveRegistry()
        registry.setProviders([drive], for: .webDAV)
        let source = CinemaSource(id: "a2-src", kind: .webDAV, name: "DAV", path: base.absoluteString, shareID: "dav-a2")

        let store = try CinemaStore(path: root.appendingPathComponent("cinema.sqlite").path,
                                    volumeResolver: CinemaVolumeResolver(probe: EmptyVolumes()))
        try store.upsertSource(source)
        let seedEntries = [
            CinemaEntry(id: "e-self", sourceID: source.id, relativePath: "Film.2020.mkv", title: "晴空物语",
                        stableURL: base.appendingPathComponent("Film.2020.mkv")),
            CinemaEntry(id: "e-below", sourceID: source.id, relativePath: "Film.2020.mkv/时轨之门.mkv", title: "时轨之门",
                        stableURL: base.appendingPathComponent("Film.2020.mkv/时轨之门.mkv")),
            CinemaEntry(id: "e-gone", sourceID: source.id, relativePath: "Gone.mkv", title: "星环战记",
                        stableURL: base.appendingPathComponent("Gone.mkv"))
        ]
        try store.commit(CinemaScanResult(entries: seedEntries, missedPaths: []), for: source)

        let scan = try await CinemaScanner(volumeResolver: CinemaVolumeResolver(probe: EmptyVolumes()),
                                           remoteListing: CinemaLiveRemoteListing(registry: registry)).scan(source)
        try store.commit(scan, for: source)
        let remaining = Set(try store.loadCatalog(persistHistory: false).entries.map(\.relativePath))
        #expect(remaining == ["Film.2020.mkv", "Film.2020.mkv/时轨之门.mkv", "Keep.mkv"],
                "refused child named Film.2020.mkv must protect both itself and everything below it")
    }

    // MARK: - A3: 207 row whose own status is 2xx but resourcetype propstat was refused

    @Test func a3WebDAV207RowWithRefusedResourcetypePropstatBecomesRefusedChild() async throws {
        let server = try LoopbackHTTPServer { req in
            switch req.path {
            case "/dav/", "/dav":
                // RestrictedFolder has 200 OK for getlastmodified, 403 Forbidden for resourcetype!
                let restrictedRow = """
                <D:response>
                  <D:href>/dav/RestrictedFolder</D:href>
                  <D:propstat><D:prop><D:getlastmodified>Wed, 01 Jan 2025 00:00:00 GMT</D:getlastmodified></D:prop><D:status>HTTP/1.1 200 OK</D:status></D:propstat>
                  <D:propstat><D:prop><D:resourcetype/></D:prop><D:status>HTTP/1.1 403 Forbidden</D:status></D:propstat>
                </D:response>
                """
                // NormalFolder has 200 OK for resourcetype, 404 for optional getetag (must NOT be refused!)
                let normalRow = """
                <D:response>
                  <D:href>/dav/NormalFolder/</D:href>
                  <D:propstat><D:prop><D:resourcetype><D:collection/></D:resourcetype></D:prop><D:status>HTTP/1.1 200 OK</D:status></D:propstat>
                  <D:propstat><D:prop><D:getetag/></D:prop><D:status>HTTP/1.1 404 Not Found</D:status></D:propstat>
                </D:response>
                """
                return .init(status: 207, headers: ["Content-Type": "application/xml"], body: Self.multistatus([
                    Self.okRow("/dav/", folder: true),
                    restrictedRow,
                    normalRow
                ]))
            case "/dav/NormalFolder/":
                return .init(status: 207, headers: ["Content-Type": "application/xml"], body: Self.multistatus([
                    Self.okRow("/dav/NormalFolder/", folder: true),
                    Self.okRow("/dav/NormalFolder/ok.mkv", size: 42)
                ]))
            default:
                return .init(status: 404, body: Data())
            }
        }
        defer { server.stop() }
        let base = try await server.start().appendingPathComponent("dav", isDirectory: true)
        let drive = WebDAVDriveProvider(id: "dav-a3", displayName: "DAV", baseURL: base, credentials: { nil })
        let listing = try await drive.listForScan(drive.rootFolder, options: .init(timeout: 5))
        #expect(listing.entries.map(\.name) == ["NormalFolder"])
        #expect(listing.refusedChildren.count == 1)
        #expect(listing.refusedChildren.first?.name == "RestrictedFolder")
        #expect(listing.refusedChildren.first?.reason == .forbidden && listing.refusedChildren.first?.httpStatus == 403)
    }

    // MARK: - B1: Bad name (/, ., ..) or URL refused by CinemaPath skipped individually

    @Test func b1SlashDotDoubleDotAndOverlongURLRowsAreSkippedIndividuallyAndKnownRowsKept() async throws {
        let root = try scratch("b1")
        defer { try? fm.removeItem(at: root) }
        let base = URL(string: "https://dav.example.com/dav/")!
        let overlong = URL(string: "https://dav.example.com/dav/" + String(repeating: "a", count: 8_300) + ".mkv")!
        let source = CinemaSource(id: "b1-src", kind: .webDAV, name: "DAV", path: base.absoluteString, shareID: "dav-b1")

        let store = try CinemaStore(path: root.appendingPathComponent("cinema.sqlite").path,
                                    volumeResolver: CinemaVolumeResolver(probe: EmptyVolumes()))
        try store.upsertSource(source)
        let knownAtSkipped = CinemaEntry(id: "e-known", sourceID: source.id, relativePath: "晴空物语.mkv", title: "晴空物语",
                                         stableURL: base.appendingPathComponent("晴空物语.mkv"))
        let vanished = CinemaEntry(id: "e-vanished", sourceID: source.id, relativePath: "旧片.mkv", title: "旧片",
                                   stableURL: base.appendingPathComponent("旧片.mkv"))
        try store.commit(CinemaScanResult(entries: [knownAtSkipped, vanished], missedPaths: []), for: source)

        let listing = ScriptedRemote(root: RemoteDriveFolder(url: base)) { _, _, _ in
            RemoteDriveScanListing(entries: [
                NetworkShareEntry(url: base.appendingPathComponent("good.mkv"), name: "时轨之门.mkv", kind: .media, size: 10, modified: nil),
                NetworkShareEntry(url: base.appendingPathComponent("slash.mkv"), name: "2024/01 星环战记.mkv", kind: .media, size: 10, modified: nil),
                NetworkShareEntry(url: base.appendingPathComponent("dot"), name: ".", kind: .folder, size: nil, modified: nil),
                NetworkShareEntry(url: base.appendingPathComponent("dotdot"), name: "..", kind: .folder, size: nil, modified: nil),
                NetworkShareEntry(url: overlong, name: "晴空物语.mkv", kind: .media, size: 10, modified: nil)
            ])
        }
        let scan = try await CinemaScanner(volumeResolver: CinemaVolumeResolver(probe: EmptyVolumes()),
                                           remoteListing: listing).scan(source)
        #expect(!scan.isPartial)
        #expect(scan.entries.map(\.relativePath) == ["时轨之门.mkv"])
        #expect(scan.skippedRows == 4)

        try store.commit(scan, for: source)
        let paths = Set(try store.loadCatalog(persistHistory: false).entries.map(\.relativePath))
        #expect(paths == ["时轨之门.mkv", "晴空物语.mkv"],
                "known entry at individually skipped row must survive commit while vanished sibling is pruned")
    }

    // MARK: - B2 + D4: WebDAV 2xx unattributable/outside rows passed over & counted; refused or all-outside fails

    @Test func b2AndD4WebDAV2xxUnattributableOrOutsideRowsArePassedOverUnlessRefusedOrAllOutside() async throws {
        let server = try LoopbackHTTPServer { req in
            switch req.path {
            case "/dav/mixed/", "/dav/mixed":
                return .init(status: 207, headers: ["Content-Type": "application/xml"], body: Self.multistatus([
                    Self.okRow("/dav/mixed/", folder: true),
                    Self.okRow("/dav/mixed/ok.mkv", size: 10),
                    Self.okRow("/dav/mixed/bad%5Cname.mkv", size: 10),
                    Self.okRow("/other/outside.mkv", size: 10)
                ]))
            case "/dav/refused-outside/", "/dav/refused-outside":
                return .init(status: 207, headers: ["Content-Type": "application/xml"], body: Self.multistatus([
                    Self.okRow("/dav/refused-outside/", folder: true),
                    Self.okRow("/dav/refused-outside/ok.mkv", size: 10),
                    Self.deniedRow("/other/secret/", status: 403, folder: true)
                ]))
            case "/dav/refused-empty/", "/dav/refused-empty":
                return .init(status: 207, headers: ["Content-Type": "application/xml"], body: Self.multistatus([
                    Self.okRow("/dav/refused-empty/", folder: true),
                    Self.okRow("/dav/refused-empty/ok.mkv", size: 10),
                    "<D:response><D:href></D:href><D:status>HTTP/1.1 403 Forbidden</D:status></D:response>"
                ]))
            case "/dav/all-outside/", "/dav/all-outside":
                return .init(status: 207, headers: ["Content-Type": "application/xml"], body: Self.multistatus([
                    Self.okRow("/other/only-outside.mkv", size: 10)
                ]))
            default:
                return .init(status: 404, body: Data())
            }
        }
        defer { server.stop() }
        let base = try await server.start().appendingPathComponent("dav", isDirectory: true)
        let drive = WebDAVDriveProvider(id: "dav-b2", displayName: "DAV", baseURL: base, credentials: { nil })

        // 1. 2xx bad%5Cname + 2xx outside row alongside valid inside row -> passed over & counted
        let mixed = try await drive.listForScan(RemoteDriveFolder(url: base.appendingPathComponent("mixed", isDirectory: true)),
                                                options: .init(timeout: 5))
        #expect(mixed.entries.map(\.name) == ["ok.mkv"])
        #expect(mixed.refusedChildren.isEmpty)
        #expect(mixed.skippedRows == 2)

        // 2. Refused outside row -> whole folder fails with 403
        do {
            _ = try await drive.listForScan(RemoteDriveFolder(url: base.appendingPathComponent("refused-outside", isDirectory: true)),
                                            options: .init(timeout: 5))
            Issue.record("Expected unattributable refused outside row to fail folder")
        } catch let err as RemoteDriveScanError {
            #expect(err.reason == .forbidden && err.httpStatus == 403)
        }

        // 3. Refused empty href -> whole folder fails with 403
        do {
            _ = try await drive.listForScan(RemoteDriveFolder(url: base.appendingPathComponent("refused-empty", isDirectory: true)),
                                            options: .init(timeout: 5))
            Issue.record("Expected unattributable refused empty href to fail folder")
        } catch let err as RemoteDriveScanError {
            #expect(err.reason == .forbidden && err.httpStatus == 403)
        }

        // 4. Only outside 2xx rows (0 inside) -> fails with unreadable
        do {
            _ = try await drive.listForScan(RemoteDriveFolder(url: base.appendingPathComponent("all-outside", isDirectory: true)),
                                            options: .init(timeout: 5))
            Issue.record("Expected all-outside 207 response to fail folder")
        } catch let err as RemoteDriveScanError {
            #expect(err.reason == .unreadable && err.httpStatus == 207)
        }
    }

    // MARK: - B3: Refused housekeeping / ignored / non-descendable folders do not make scan partial

    @Test func b3RefusedHousekeepingAndIgnoredFoldersDoNotMakeScanPartial() async throws {
        let server = try LoopbackHTTPServer { req in
            if req.path == "/dav/" || req.path == "/dav" {
                return .init(status: 207, headers: ["Content-Type": "application/xml"], body: Self.multistatus([
                    Self.okRow("/dav/", folder: true),
                    Self.okRow("/dav/ok.mkv", size: 10),
                    Self.deniedRow("/dav/@eaDir/", status: 403, folder: true),
                    Self.deniedRow("/dav/%23recycle/", status: 403, folder: true),
                    Self.deniedRow("/dav/.Spotlight-V100/", status: 403, folder: true),
                    Self.deniedRow("/dav/Archive.photoslibrary/", status: 403, folder: true)
                ]))
            }
            return .init(status: 404, body: Data())
        }
        defer { server.stop() }
        let base = try await server.start().appendingPathComponent("dav", isDirectory: true)
        let drive = WebDAVDriveProvider(id: "dav-b3", displayName: "DAV", baseURL: base, credentials: { nil })
        let registry = RemoteDriveRegistry()
        registry.setProviders([drive], for: .webDAV)
        let source = CinemaSource(id: "b3-src", kind: .webDAV, name: "DAV", path: base.absoluteString, shareID: "dav-b3")
        let scan = try await CinemaScanner(volumeResolver: CinemaVolumeResolver(probe: EmptyVolumes()),
                                           remoteListing: CinemaLiveRemoteListing(registry: registry)).scan(source)
        #expect(!scan.isPartial && scan.missedPaths.isEmpty,
                "refused @eaDir, #recycle, hidden dotfolder, and .photoslibrary must not make a scan partial")
        #expect(scan.entries.map(\.relativePath) == ["ok.mkv"])
    }

    // MARK: - C1: BackendCLI returns exit code 3 on partial scan

    @MainActor
    @Test func c1BackendCLIReturnsPartialScanExitCodeThreeAndZeroOnCleanScan() async throws {
        let root = try scratch("c1-cli")
        let media = root.appendingPathComponent("Media", isDirectory: true)
        let good = media.appendingPathComponent("Good", isDirectory: true)
        let locked = media.appendingPathComponent("Locked", isDirectory: true)
        try fm.createDirectory(at: good, withIntermediateDirectories: true)
        try fm.createDirectory(at: locked, withIntermediateDirectories: true)
        try marker.write(to: good.appendingPathComponent("时轨之门.mkv"))
        try marker.write(to: locked.appendingPathComponent("星环战记.mkv"))
        #expect(locked.path.withCString { Darwin.chmod($0, 0o000) } == 0)
        defer {
            _ = locked.path.withCString { Darwin.chmod($0, 0o700) }
            try? fm.removeItem(at: root)
        }
        let dbPath = root.appendingPathComponent("cinema.sqlite").path
        let addExit = await BackendCLI.run(["backend", "cinema", "add-folder", "--db", dbPath, "--path", media.path])
        #expect(addExit == CinemaCommand.partialScanExitCode && addExit == 3)

        let scanExit = await BackendCLI.run(["backend", "cinema", "scan", "--db", dbPath])
        #expect(scanExit == CinemaCommand.partialScanExitCode && scanExit == 3)

        #expect(locked.path.withCString { Darwin.chmod($0, 0o700) } == 0)
        let cleanExit = await BackendCLI.run(["backend", "cinema", "scan", "--db", dbPath])
        #expect(cleanExit == 0)
    }

    // MARK: - C2: CinemaScanListingError conforms to LocalizedError with failed-scan text

    @Test func c2CinemaScanListingErrorProvidesLocalizedFailedScanTextWithoutPathOrName() {
        for language in [FlayerL10n.Language.zhHans, .en] {
            FlayerL10n.$override.withValue(language) {
                for reason in CinemaScanReason.allCases {
                    let error = CinemaScanListingError(reason: reason, httpStatus: 403, posixErrno: EACCES)
                    let expected = FL("没有扫描成功：\(verbatim: reason.localizedLabel)")
                    #expect(error.localizedDescription == expected, "\(language.rawValue) \(reason.rawValue)")
                    #expect(!error.localizedDescription.contains("couldn’t be completed"))
                    #expect(!error.localizedDescription.contains("couldn't be completed"))
                }
            }
        }
    }

    // MARK: - C3 + C4: refresh() keeps non-scan action errors; complete scan of A keeps same-text error of B

    @MainActor
    @Test func c3AndC4RefreshKeepsActionErrorsAndCompleteScanOfAKeepsSameTextFailureOfB() async throws {
        let root = try scratch("c3-c4")
        let dirA = root.appendingPathComponent("DirA", isDirectory: true)
        let dirB = root.appendingPathComponent("DirB", isDirectory: true)
        try fm.createDirectory(at: dirA, withIntermediateDirectories: true)
        try fm.createDirectory(at: dirB, withIntermediateDirectories: true)
        try marker.write(to: dirA.appendingPathComponent("时轨之门.mkv"))
        try marker.write(to: dirB.appendingPathComponent("星环战记.mkv"))
        defer { try? fm.removeItem(at: root) }

        let library = MediaLibrary(databaseURL: root.appendingPathComponent("lib.sqlite"), drives: RemoteDriveRegistry())
        defer { library.close() }
        let db = try #require(library.database)
        let resolver = CinemaVolumeResolver(probe: EmptyVolumes())
        let store = try CinemaStore(database: db, volumeResolver: resolver, artworkDirectories: library.artworkDirectories)

        let baseA = URL(string: "https://dav-a.example.com/dav/")!
        let baseB = URL(string: "https://dav-b.example.com/dav/")!
        let failFlags = OSAllocatedUnfairLock(initialState: ["a": true, "b": true])
        let multiRemote = ScriptedRemote(root: RemoteDriveFolder(url: baseA)) { _, source, _ in
            let key = source.id == "src-a" ? "a" : "b"
            if failFlags.withLock({ $0[key] }) == true {
                throw NSError(domain: "Fixture", code: 9, userInfo: [NSLocalizedDescriptionKey: "raw boom"])
            }
            let base = source.id == "src-a" ? baseA : baseB
            let file = source.id == "src-a" ? "时轨之门.mkv" : "星环战记.mkv"
            return RemoteDriveScanListing(entries: [
                NetworkShareEntry(url: base.appendingPathComponent(file), name: file, kind: .media, size: 10, modified: nil)
            ])
        }
        // Override root(for:) per source using a thin adapter
        final class MultiRootRemote: CinemaRemoteListing, @unchecked Sendable {
            let baseA: URL
            let baseB: URL
            let inner: ScriptedRemote
            init(baseA: URL, baseB: URL, inner: ScriptedRemote) { self.baseA = baseA; self.baseB = baseB; self.inner = inner }
            func root(for source: CinemaSource) throws -> RemoteDriveFolder {
                RemoteDriveFolder(url: source.id == "src-a" ? baseA : baseB)
            }
            func configuredRoot(for source: CinemaSource) throws -> RemoteDriveFolder { try root(for: source) }
            func listForScan(_ folder: RemoteDriveFolder, source: CinemaSource, options: RemoteDriveScanOptions) async throws -> RemoteDriveScanListing {
                try await inner.listForScan(folder, source: source, options: options)
            }
        }

        let prefs = FlayerPreferencesStore(fileURL: root.appendingPathComponent("prefs.json"),
                                           mediaServerTokens: MemoryMediaServerTokenStore())
        prefs.value.onlinePosterMatching = false
        prefs.value.persistHistory = false
        let posters = FlayerPosterStore(artworkStore: nil, resolver: nil, isPassive: true)
        let artwork = CinemaArtworkService(posters: posters, allowsOnlineEnrichment: { false }, isPassive: true,
                                           artworkDirectories: library.artworkDirectories, remoteFetcher: { _ in nil })
        let service = CinemaService(
            library: library, store: store,
            scanner: CinemaScanner(volumeResolver: resolver, remoteListing: MultiRootRemote(baseA: baseA, baseB: baseB, inner: multiRemote)),
            volumeResolver: resolver, volumeMonitor: CinemaVolumeMonitor(notificationCenter: NotificationCenter()),
            artwork: artwork, preferencesProvider: { prefs }, drivesProvider: { RemoteDriveRegistry() },
            mountedSharesProvider: { [] }
        )
        defer { service.stop() }

        // C3: action errors (markWatched with history off, play with missing entry) survive refresh()
        _ = try await service.addLocalOrUSBFolder(dirA, customName: "时轨之门", scanImmediately: true)
        let title = try #require(service.snapshot.allTitles.first)
        let marked = await service.markWatched(title, watched: true)
        #expect(!marked && service.lastError == FL("记录播放历史已关闭"))
        await service.refresh().value
        #expect(service.lastError == FL("记录播放历史已关闭"), "refresh() must not wipe action error from markWatched")

        let unplayable = CinemaTitle(id: "empty-title", title: "晴空物语", category: .movie, entries: [], primaryEntryID: nil)
        let played = await service.play(unplayable)
        #expect(!played && service.lastError == FL("无法打开所选影片"))
        await service.refresh().value
        #expect(service.lastError == FL("无法打开所选影片"), "refresh() must not wipe action error from play")

        // C4: Source A and Source B both fail with FL("影院扫描失败"); completing A must NOT clear B's failure!
        let srcA = try store.upsertSource(CinemaSource(id: "src-a", kind: .webDAV, name: "时轨之门", path: baseA.absoluteString, shareID: "dav-a"))
        let srcB = try store.upsertSource(CinemaSource(id: "src-b", kind: .webDAV, name: "星环战记", path: baseB.absoluteString, shareID: "dav-b"))
        await service.refresh().value
        await service.scanSource(id: srcA.id)
        await service.scanSource(id: srcB.id)
        #expect(service.lastError == FL("影院扫描失败"))
        #expect(service.scanSummaries[srcA.id]?.lastError == FL("影院扫描失败"))
        #expect(service.scanSummaries[srcB.id]?.lastError == FL("影院扫描失败"))

        // Now A succeeds cleanly while B is still failed
        failFlags.withLock { $0["a"] = false }
        await service.scanSource(id: srcA.id)
        #expect(service.scanSummaries[srcA.id]?.lastError == nil)
        #expect(service.scanSummaries[srcB.id]?.lastError == FL("影院扫描失败"))
        #expect(service.lastError == FL("影院扫描失败"),
                "completing source A must not clear source B's failure just because both shared the same text")

        // Now B also succeeds cleanly -> lastError clears
        failFlags.withLock { $0["b"] = false }
        await service.scanSource(id: srcB.id)
        #expect(service.lastError == nil)
    }

    // MARK: - C5: Multi-reason wording across all 9 languages (no double periods, grammatical Japanese)

    @Test func c5MultiReasonMessagesAvoidDoublePeriodsAndUngrammaticalJapaneseAcrossAllLanguages() {
        let badJapanese = ["ますなど", "ませんなど", "ましたなど", "ですなど"]
        for language in FlayerL10n.Language.allCases {
            FlayerL10n.$override.withValue(language) {
                for primary in CinemaScanReason.allCases {
                    let secondary: CinemaScanReason = primary == .forbidden ? .timedOut : .forbidden
                    let reports = [
                        CinemaScanReport(sourceID: "s", sourceName: "时轨之门", outcome: .partial, missedFolders: 3,
                                         reasons: [primary: 2, secondary: 1], keptEntries: 1, finishedAt: Date(timeIntervalSince1970: 1)),
                        CinemaScanReport(sourceID: "s", sourceName: "时轨之门", outcome: .partial, missedFolders: 3,
                                         reasons: [primary: 2, secondary: 1], keptEntries: 0, finishedAt: Date(timeIntervalSince1970: 1)),
                        CinemaScanReport(sourceID: "s", sourceName: "时轨之门", outcome: .failed, missedFolders: 0,
                                         reasons: [primary: 2, secondary: 1], keptEntries: 1, finishedAt: Date(timeIntervalSince1970: 1)),
                        CinemaScanReport(sourceID: "s", sourceName: "时轨之门", outcome: .failed, missedFolders: 0,
                                         reasons: [primary: 2, secondary: 1], keptEntries: 0, finishedAt: Date(timeIntervalSince1970: 1))
                    ]
                    for report in reports {
                        #expect(!report.message.contains(".."), "\(language.rawValue) \(primary.rawValue): \(report.message)")
                        #expect(!report.message.contains("。。"), "\(language.rawValue) \(primary.rawValue): \(report.message)")
                        #expect(!report.shortMessage.contains(".."), "\(language.rawValue) \(primary.rawValue): \(report.shortMessage)")
                        if language == .ja {
                            for bad in badJapanese {
                                #expect(!report.message.contains(bad), "ja ungrammatical '\(bad)' in \(report.message)")
                                #expect(!report.shortMessage.contains(bad), "ja ungrammatical '\(bad)' in \(report.shortMessage)")
                            }
                        }
                    }
                    if [.en, .fr, .de, .ru].contains(language) {
                        let combined = FL("\(verbatim: primary.localizedLabel)等")
                        #expect(!combined.hasSuffix("."), "\(language.rawValue) multi-reason ends with period: \(combined)")
                    }
                }
            }
        }
    }

    // MARK: - C7: Progress counts a timed-out folder exactly once

    @Test func c7ProgressCountsTimedOutFolderExactlyOnce() async throws {
        let base = URL(string: "https://dav.example.com/dav/")!
        let source = CinemaSource(id: "c7-src", kind: .webDAV, name: "DAV", path: base.absoluteString, shareID: "dav-c7")

        for retrySucceeds in [true, false] {
            let listing = ScriptedRemote(root: RemoteDriveFolder(url: base)) { folder, _, options in
                switch folder.url.path.trimmingCharacters(in: CharacterSet(charactersIn: "/")) {
                case "dav":
                    return RemoteDriveScanListing(entries: [
                        NetworkShareEntry(url: base.appendingPathComponent("Fast", isDirectory: true), name: "Fast", kind: .folder, size: nil, modified: nil),
                        NetworkShareEntry(url: base.appendingPathComponent("Slow", isDirectory: true), name: "Slow", kind: .folder, size: nil, modified: nil)
                    ])
                case "dav/Fast":
                    return RemoteDriveScanListing(entries: [
                        NetworkShareEntry(url: base.appendingPathComponent("Fast/时轨之门.mkv"), name: "时轨之门.mkv", kind: .media, size: 10, modified: nil)
                    ])
                case "dav/Slow":
                    if !options.isRetry || !retrySucceeds {
                        throw RemoteDriveScanError(reason: .timedOut)
                    }
                    return RemoteDriveScanListing(entries: [
                        NetworkShareEntry(url: base.appendingPathComponent("Slow/星环战记.mkv"), name: "星环战记.mkv", kind: .media, size: 10, modified: nil)
                    ])
                default:
                    return RemoteDriveScanListing(entries: [])
                }
            }
            let samples = OSAllocatedUnfairLock(initialState: [CinemaScanProgress]())
            let scanner = CinemaScanner(volumeResolver: CinemaVolumeResolver(probe: EmptyVolumes()), remoteListing: listing)
            _ = try await scanner.scan(source) { p in samples.withLock { $0.append(p) } }
            let final = try #require(samples.withLock { $0.last })
            #expect(final.foldersScanned == 3,
                    "root + Fast + Slow must be counted once each (3 total, retrySucceeds=\(retrySucceeds)), got \(final.foldersScanned)")
        }
    }

    // MARK: - D2: Missing lifecycle & edge cases

    @MainActor
    @Test func d2MissingWalkStoreAndServiceEdgeCases() async throws {
        let root = try scratch("d2")
        defer { try? fm.removeItem(at: root) }
        let library = MediaLibrary(databaseURL: root.appendingPathComponent("lib.sqlite"), drives: RemoteDriveRegistry())
        defer { library.close() }
        let db = try #require(library.database)
        let resolver = CinemaVolumeResolver(probe: EmptyVolumes())
        let store = try CinemaStore(database: db, volumeResolver: resolver, artworkDirectories: library.artworkDirectories)
        let base = URL(string: "https://dav.example.com/dav/")!

        // (1) Drive loses readiness mid-walk -> early stop, sourceIsOnline == false, closing check succeeds without readiness
        let dropSrc = try store.upsertSource(CinemaSource(id: "d2-drop", kind: .webDAV, name: "时轨之门", path: base.absoluteString, shareID: "dav"))
        try store.commit(CinemaScanResult(entries: [
            CinemaEntry(id: "d-a", sourceID: dropSrc.id, relativePath: "A/时轨之门.mkv", title: "时轨之门", stableURL: base.appendingPathComponent("A/时轨之门.mkv")),
            CinemaEntry(id: "d-b", sourceID: dropSrc.id, relativePath: "B/星环战记.mkv", title: "星环战记", stableURL: base.appendingPathComponent("B/星环战记.mkv")),
            CinemaEntry(id: "d-c", sourceID: dropSrc.id, relativePath: "C/晴空物语.mkv", title: "晴空物语", stableURL: base.appendingPathComponent("C/晴空物语.mkv"))
        ], missedPaths: []), for: dropSrc)
        let dropBox = OSAllocatedUnfairLock<ScriptedRemote?>(initialState: nil)
        let visitedC = OSAllocatedUnfairLock(initialState: false)
        let dropListing = ScriptedRemote(root: RemoteDriveFolder(url: base)) { folder, _, _ in
            switch folder.url.path.trimmingCharacters(in: CharacterSet(charactersIn: "/")) {
            case "dav":
                return RemoteDriveScanListing(entries: [
                    NetworkShareEntry(url: base.appendingPathComponent("C", isDirectory: true), name: "C", kind: .folder, size: nil, modified: nil),
                    NetworkShareEntry(url: base.appendingPathComponent("B", isDirectory: true), name: "B", kind: .folder, size: nil, modified: nil),
                    NetworkShareEntry(url: base.appendingPathComponent("A", isDirectory: true), name: "A", kind: .folder, size: nil, modified: nil)
                ])
            case "dav/A":
                return RemoteDriveScanListing(entries: [
                    NetworkShareEntry(url: base.appendingPathComponent("A/时轨之门.mkv"), name: "时轨之门.mkv", kind: .media, size: 10, modified: nil)
                ])
            case "dav/B":
                dropBox.withLock { $0 }?.setReady(false)
                throw RemoteDriveScanError(reason: .unreachable)
            default:
                visitedC.withLock { $0 = true }
                return RemoteDriveScanListing(entries: [])
            }
        }
        dropBox.withLock { $0 = dropListing }
        let dropScan = try await CinemaScanner(volumeResolver: resolver, remoteListing: dropListing).scan(dropSrc)
        #expect(dropScan.isPartial && !dropScan.sourceIsOnline)
        #expect(!visitedC.withLock { $0 }, "waiting folder C must be put aside when drive loses readiness")
        #expect(Set(dropScan.missedPaths.map(\.components)) == [["B"], ["C"]])

        // (4) lastScannedAt advances with a partial scan
        var past = try #require(try store.sources().first { $0.id == dropSrc.id })
        let oldDate = Date(timeIntervalSince1970: 1_000)
        past.lastScannedAt = oldDate
        let oldPayload = try JSONEncoder().encode(past)
        try db.withLock { try db.run("UPDATE cinema_source SET payload=? WHERE id=?", [.blob(oldPayload), .text(dropSrc.id)]) }
        try store.commit(dropScan, for: dropSrc)
        let afterDrop = try #require(try store.sources().first { $0.id == dropSrc.id })
        #expect(afterDrop.isOnline == false)
        #expect((afterDrop.lastScannedAt ?? .distantPast) > oldDate, "lastScannedAt must advance on a partial scan")

        // (3) Folder discovered inside a second try gets its own second try
        let childAttempts = OSAllocatedUnfairLock(initialState: [Bool]())
        let nestedRetryListing = ScriptedRemote(root: RemoteDriveFolder(url: base)) { folder, _, options in
            switch folder.url.path.trimmingCharacters(in: CharacterSet(charactersIn: "/")) {
            case "dav":
                return RemoteDriveScanListing(entries: [
                    NetworkShareEntry(url: base.appendingPathComponent("P", isDirectory: true), name: "P", kind: .folder, size: nil, modified: nil)
                ])
            case "dav/P":
                if !options.isRetry { throw RemoteDriveScanError(reason: .timedOut) }
                return RemoteDriveScanListing(entries: [
                    NetworkShareEntry(url: base.appendingPathComponent("P/Child", isDirectory: true), name: "Child", kind: .folder, size: nil, modified: nil)
                ])
            case "dav/P/Child":
                childAttempts.withLock { $0.append(options.isRetry) }
                if !options.isRetry { throw RemoteDriveScanError(reason: .timedOut) }
                return RemoteDriveScanListing(entries: [
                    NetworkShareEntry(url: base.appendingPathComponent("P/Child/雾港的回声.mkv"), name: "雾港的回声.mkv", kind: .media, size: 10, modified: nil)
                ])
            default:
                return RemoteDriveScanListing(entries: [])
            }
        }
        let nestedScan = try await CinemaScanner(volumeResolver: resolver, remoteListing: nestedRetryListing).scan(dropSrc)
        #expect(!nestedScan.isPartial)
        #expect(childAttempts.withLock { $0 } == [false, true], "folder discovered in a second try must get its own first + second try")
        #expect(nestedScan.entries.map(\.relativePath) == ["P/Child/雾港的回声.mkv"])

        // (5a) Changed configuredRoot on remote ends scan with .staleSource
        let changedRootBox = OSAllocatedUnfairLock<ScriptedRemote?>(initialState: nil)
        let changedRootListing = ScriptedRemote(root: RemoteDriveFolder(url: base)) { _, _, _ in
            changedRootBox.withLock { $0 }?.setConfiguredRoot(RemoteDriveFolder(url: URL(string: "https://dav.example.com/other/")!))
            return RemoteDriveScanListing(entries: [
                NetworkShareEntry(url: base.appendingPathComponent("时轨之门.mkv"), name: "时轨之门.mkv", kind: .media, size: 10, modified: nil)
            ])
        }
        changedRootBox.withLock { $0 = changedRootListing }
        await #expect(throws: CinemaError.staleSource) {
            _ = try await CinemaScanner(volumeResolver: resolver, remoteListing: changedRootListing).scan(dropSrc)
        }

        // (5b) Changed local root identity (folder moved aside and recreated with new inode) must report the lost directory, not discard the scan as a new registration.
        let swapParent = root.appendingPathComponent("SwapParent", isDirectory: true)
        let swapRoot = swapParent.appendingPathComponent("Root", isDirectory: true)
        let swapSub = swapRoot.appendingPathComponent("Sub", isDirectory: true)
        try fm.createDirectory(at: swapSub, withIntermediateDirectories: true)
        try marker.write(to: swapSub.appendingPathComponent("时轨之门.mkv"))
        let swapped = OSAllocatedUnfairLock(initialState: false)
        let swapSource = try resolver.source(for: swapRoot)
        let swapScanner = CinemaScanner(volumeResolver: resolver, diskAfterReaddir: { folder, _ in
            if folder.lastPathComponent == "Sub", swapped.withLock({ let was = $0; $0 = true; return !was }) {
                let aside = swapParent.appendingPathComponent("Aside", isDirectory: true)
                try? FileManager.default.moveItem(at: swapRoot, to: aside)
                try? FileManager.default.createDirectory(at: swapRoot, withIntermediateDirectories: true)
            }
        })
        await #expect(throws: CinemaScanListingError(reason: .vanished)) {
            _ = try await swapScanner.scan(swapSource)
        }

        // (6) Source registered anew behind CinemaService's back loses its report on refresh()
        //     even when scanSource ran BEFORE any refresh() ever ran on this service instance!
        let backDir = root.appendingPathComponent("BehindBack", isDirectory: true)
        let backGood = backDir.appendingPathComponent("Good", isDirectory: true)
        let backLocked = backDir.appendingPathComponent("Locked", isDirectory: true)
        try fm.createDirectory(at: backGood, withIntermediateDirectories: true)
        try fm.createDirectory(at: backLocked, withIntermediateDirectories: true)
        try marker.write(to: backGood.appendingPathComponent("时轨之门.mkv"))
        try marker.write(to: backLocked.appendingPathComponent("星环战记.mkv"))
        #expect(backLocked.path.withCString { Darwin.chmod($0, 0o000) } == 0)
        defer { _ = backLocked.path.withCString { Darwin.chmod($0, 0o700) } }

        let backSrc = try store.upsertSource(try resolver.source(for: backDir))
        let prefs = FlayerPreferencesStore(fileURL: root.appendingPathComponent("d2-prefs.json"),
                                           mediaServerTokens: MemoryMediaServerTokenStore())
        prefs.value.onlinePosterMatching = false
        let posters = FlayerPosterStore(artworkStore: nil, resolver: nil, isPassive: true)
        let artwork = CinemaArtworkService(posters: posters, allowsOnlineEnrichment: { false }, isPassive: true,
                                           artworkDirectories: library.artworkDirectories, remoteFetcher: { _ in nil })
        let freshService = CinemaService(
            library: library, store: store, scanner: CinemaScanner(volumeResolver: resolver),
            volumeResolver: resolver, volumeMonitor: CinemaVolumeMonitor(notificationCenter: NotificationCenter()),
            artwork: artwork, preferencesProvider: { prefs }, drivesProvider: { RemoteDriveRegistry() },
            mountedSharesProvider: { [] }
        )
        defer { freshService.stop() }

        // Scan BEFORE any prior refresh()!
        await freshService.scanSource(id: backSrc.id)
        #expect(freshService.scanReports[backSrc.id] != nil)
        #expect(freshService.lastError != nil)

        // Remove and re-register behind freshService's back directly in store
        try store.removeSource(id: backSrc.id)
        _ = try store.upsertSource(try resolver.source(for: backDir))
        await freshService.refresh().value
        #expect(freshService.scanReports[backSrc.id] == nil,
                "source re-registered behind service's back must lose its report on refresh()")
        #expect(freshService.scanSummaries[backSrc.id]?.lastError == nil)
        #expect(freshService.lastError == nil)
    }

    // MARK: - D4: A local directory fails after a real sibling was staged

    @Test func d4DiskFolderFailsOnlyAfterOneStagedVideoAndDropsIt() async throws {
        // Whichever name readdir yields second vanishes before fstatat; the first was already staged.
        let root = try scratch("d4-disk")
        let good = root.appendingPathComponent("Good", isDirectory: true)
        let mid = root.appendingPathComponent("Mid", isDirectory: true)
        try fm.createDirectory(at: good, withIntermediateDirectories: true)
        try fm.createDirectory(at: mid, withIntermediateDirectories: true)
        try marker.write(to: good.appendingPathComponent("时轨之门.mkv"))
        try marker.write(to: mid.appendingPathComponent("星环战记.mkv"))
        try marker.write(to: mid.appendingPathComponent("晴空物语.mkv"))
        defer { try? fm.removeItem(at: root) }

        let resolver = CinemaVolumeResolver(probe: EmptyVolumes())
        let diskSource = try resolver.source(for: root)
        let encountered = OSAllocatedUnfairLock(initialState: [String]())
        let scanner = CinemaScanner(volumeResolver: resolver, diskAfterReaddir: { folder, name in
            guard folder.lastPathComponent == "Mid" else { return }
            let index = encountered.withLock { names in names.append(name); return names.count }
            if index == 2 { try? FileManager.default.removeItem(at: folder.appendingPathComponent(name)) }
        })
        let diskScan = try await scanner.scan(diskSource)
        let names = encountered.withLock { $0 }
        #expect(Set(names) == ["星环战记.mkv", "晴空物语.mkv"] && names.count == 2)
        let first = try #require(names.first), broken = try #require(names.last)
        #expect(fm.fileExists(atPath: mid.appendingPathComponent(first).path))
        #expect(!fm.fileExists(atPath: mid.appendingPathComponent(broken).path))
        #expect(diskScan.isPartial)
        #expect(diskScan.missedPaths.map(\.components) == [["Mid"]])
        #expect(diskScan.missedPaths.first?.reason == .vanished)
        #expect(diskScan.entries.map(\.relativePath) == ["Good/时轨之门.mkv"],
                "partial rows already read from Mid before break-off must be dropped")
    }

    // MARK: - C6: Single missedFolderCount property on CinemaScanResult

    @Test func c6MissedFolderCountIsSingleSourceOfTruthAcrossResultCases() {
        let clean = CinemaScanResult(entries: [], missedPaths: [])
        #expect(clean.missedFolderCount == 0)

        let directFolders = CinemaScanResult(entries: [], missedPaths: [
            CinemaMissedPath(components: ["A"], isFolder: true, reason: .forbidden),
            CinemaMissedPath(components: ["B"], isFolder: true, reason: .timedOut),
            CinemaMissedPath(components: ["C", "时轨之门.mkv"], isFolder: false, reason: .serverBusy)
        ])
        #expect(directFolders.missedFolderCount == 2)

        let twoFilesSameFolder = CinemaScanResult(entries: [], missedPaths: [
            CinemaMissedPath(components: ["A", "时轨之门.mkv"], isFolder: false, reason: .serverBusy),
            CinemaMissedPath(components: ["A", "星环战记.mkv"], isFolder: false, reason: .forbidden)
        ])
        #expect(twoFilesSameFolder.missedFolderCount == 1)

        let twoFilesDifferentFolders = CinemaScanResult(entries: [], missedPaths: [
            CinemaMissedPath(components: ["A", "时轨之门.mkv"], isFolder: false, reason: .serverBusy),
            CinemaMissedPath(components: ["B", "星环战记.mkv"], isFolder: false, reason: .forbidden)
        ])
        #expect(twoFilesDifferentFolders.missedFolderCount == 2)
    }

    // MARK: - R3: application-visible outcomes (production scanner, store and service)

    @MainActor
    @Test func r3C1ReplacingLocalRootReportsFailureAndKeepsPreviousGeneration() async throws {
        let work = try scratch("c1-service")
        defer { try? fm.removeItem(at: work) }
        let folder = work.appendingPathComponent("Library", isDirectory: true)
        let sub = folder.appendingPathComponent("Sub", isDirectory: true)
        try fm.createDirectory(at: sub, withIntermediateDirectories: true)
        let video = sub.appendingPathComponent("时轨之门.mkv")
        try marker.write(to: video)

        let library = MediaLibrary(databaseURL: work.appendingPathComponent("db.sqlite"), drives: RemoteDriveRegistry())
        defer { library.close() }
        let db = try #require(library.database)
        let resolver = CinemaVolumeResolver(probe: EmptyVolumes())
        let store = try CinemaStore(database: db, volumeResolver: resolver, artworkDirectories: library.artworkDirectories)
        let source = try store.upsertSource(try resolver.source(for: folder))
        let first = try await CinemaScanner(volumeResolver: resolver).scan(source)
        #expect(first.entries.map(\.relativePath) == ["Sub/时轨之门.mkv"])
        try store.commit(first, for: source)
        let oldGeneration = try #require(try store.sources().first?.lastScannedAt)
        let moved = work.appendingPathComponent("Original", isDirectory: true)
        let scanner = CinemaScanner(volumeResolver: resolver, diskAfterReaddir: { directory, name in
            if directory.lastPathComponent == "Sub" && name == video.lastPathComponent {
                try? FileManager.default.moveItem(at: folder, to: moved)
                try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
            }
        })
        let prefs = FlayerPreferencesStore(fileURL: work.appendingPathComponent("prefs.json"),
                                          mediaServerTokens: MemoryMediaServerTokenStore())
        prefs.value.onlinePosterMatching = false
        let artwork = CinemaArtworkService(posters: FlayerPosterStore(artworkStore: nil, resolver: nil, isPassive: true),
                                          allowsOnlineEnrichment: { false }, isPassive: true,
                                          artworkDirectories: library.artworkDirectories, remoteFetcher: { _ in nil })
        let service = CinemaService(library: library, store: store, scanner: scanner, volumeResolver: resolver,
                                    volumeMonitor: CinemaVolumeMonitor(notificationCenter: NotificationCenter()),
                                    artwork: artwork, preferencesProvider: { prefs },
                                    drivesProvider: { RemoteDriveRegistry() }, mountedSharesProvider: { [] })
        defer { service.stop() }
        await service.scanSource(id: source.id)
        #expect(fm.fileExists(atPath: moved.appendingPathComponent("Sub/时轨之门.mkv").path))
        #expect(fm.fileExists(atPath: folder.path))
        let after = try store.loadCatalog(persistHistory: false)
        #expect(after.entries.map(\.id) == first.entries.map(\.id))
        #expect(after.sources.first?.lastScannedAt == oldGeneration)
        #expect(service.scanProgress[source.id] == nil)
        let report = try #require(service.scanReports[source.id], "replaced folder must not disappear as a stale registration")
        #expect(report.outcome == .failed && report.reasons == [.vanished: 1] && report.keptEntries == 1)
        #expect(service.lastError == report.message)
    }

    @MainActor
    @Test func r3C2SuccessfulActionRestoresUndismissedReportAndPlayFailureWinsOverRefresh() async throws {
        let work = try scratch("c2-service")
        defer { try? fm.removeItem(at: work) }
        let library = MediaLibrary(databaseURL: work.appendingPathComponent("db.sqlite"), drives: RemoteDriveRegistry())
        defer { library.close() }
        let db = try #require(library.database)
        let resolver = CinemaVolumeResolver(probe: EmptyVolumes())
        let store = try CinemaStore(database: db, volumeResolver: resolver, artworkDirectories: library.artworkDirectories)
        let base = URL(string: "https://dav.example.com/dav/")!
        let source = try store.upsertSource(CinemaSource(id: "r3-c2", kind: .webDAV, name: "时轨之门", path: base.absoluteString, shareID: "dav"))
        let remote = ScriptedRemote(root: RemoteDriveFolder(url: base)) { _, _, _ in
            throw RemoteDriveScanError(reason: .forbidden, httpStatus: 403)
        }
        let prefs = FlayerPreferencesStore(fileURL: work.appendingPathComponent("prefs.json"),
                                          mediaServerTokens: MemoryMediaServerTokenStore())
        prefs.value.onlinePosterMatching = false
        let artwork = CinemaArtworkService(posters: FlayerPosterStore(artworkStore: nil, resolver: nil, isPassive: true),
                                          allowsOnlineEnrichment: { false }, isPassive: true,
                                          artworkDirectories: library.artworkDirectories, remoteFetcher: { _ in nil })
        // Refresh while the shipped play handler is suspended, without sleeping or relying on scheduling.
        @MainActor final class Handler {
            weak var service: CinemaService?
            var banner: String?
            func fail() async -> Bool {
                guard let service else { return false }
                await service.refresh().value
                banner = service.lastError
                return false
            }
        }
        let handler = Handler()
        let service = CinemaService(library: library, store: store,
                                    scanner: CinemaScanner(volumeResolver: resolver, remoteListing: remote), volumeResolver: resolver,
                                    volumeMonitor: CinemaVolumeMonitor(notificationCenter: NotificationCenter()),
                                    artwork: artwork, preferencesProvider: { prefs },
                                    drivesProvider: { RemoteDriveRegistry() }, mountedSharesProvider: { [] },
                                    playVod: { _, _, _ in await handler.fail() },
                                    playCreator: { _, _ in await handler.fail() })
        handler.service = service
        defer { service.stop() }
        await service.scanSource(id: source.id)
        let report = try #require(service.scanReports[source.id])
        #expect(report.outcome == .failed && report.reasons == [.forbidden: 1])
        let title = CinemaTitle(id: "empty", title: "晴空物语", category: .movie, entries: [], primaryEntryID: nil)
        let opened = await service.play(title)
        #expect(!opened && service.lastError == FL("无法打开所选影片"))
        try await service.restoreAllExcluded()
        #expect(service.lastError == report.message, "success must clear action origin without dismissing the scan report")
        let vod = CinemaEntry.vod(CinemaVODSnapshot(titleKey: "video", title: "时轨之门", isFilm: true))
        let creator = CinemaEntry.creator(CinemaCreatorSnapshot(feedID: UUID(), feedName: "星环战记", itemID: "item", title: "晴空物语",
                                                               hasMedia: true, canOpenOriginal: true))
        for (entry, expected) in [(vod, FL("请先在设置中启用影视功能")), (creator, FL("无法打开所选影片"))] {
            handler.banner = nil
            let success = await service.playEntry(entry, in: title)
            #expect(!success)
            #expect(handler.banner == report.message, "the refresh really ran inside the handler")
            #expect(service.lastError == expected, "a scan banner isn't a playback error")
            await service.refresh().value
            #expect(service.lastError == expected)
        }
    }

    @Test func r3C3JapaneseTwoReasonsDoesNotCallTheOneOtherReasonSeveral() {
        FlayerL10n.$override.withValue(.ja) {
            let report = CinemaScanReport(sourceID: "s", sourceName: "时轨之门", outcome: .partial, missedFolders: 2,
                                          reasons: [.forbidden: 1, .timedOut: 1], keptEntries: 1, finishedAt: Date())
            #expect(report.message.contains("（ほか）"))
            #expect(report.shortMessage.contains("（ほか）"))
        }
    }
}
