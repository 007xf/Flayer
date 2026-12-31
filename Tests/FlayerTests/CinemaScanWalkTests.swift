import Darwin
import Foundation
import Testing
import os
@testable import Flayer

/// Verifies Z1: resilient local and remote walks, `CinemaScanResult`, refused 207 children,
/// second tries (nested children, root retry, 20-retry cap, 5-minute budget), early stop rules,
/// progress advancement, bad-row/non-UTF-8 skipping, closing checks, and the walk invariant.
@Suite("Cinema scan walk (Z1)", .serialized, .timeLimit(.minutes(2)))
struct CinemaScanWalkTests {
    private let fm = FileManager.default
    private let marker = Data("cinema walk fixture".utf8)

    private func scratch(_ label: String) throws -> URL {
        let dir = fm.temporaryDirectory.appendingPathComponent("flayer-z1-\(label)-" + UUID().uuidString, isDirectory: true)
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.resolvingSymlinksInPath()
    }

    private final class EmptyVolumes: CinemaVolumeProbing, @unchecked Sendable {
        func mountedVolumes() -> [CinemaVolume] { [] }
    }

    private actor ProgressRecorder {
        private(set) var samples: [CinemaScanProgress] = []
        func record(_ value: CinemaScanProgress) { samples.append(value) }
    }

    private final class FakeClock: @unchecked Sendable {
        private let state = OSAllocatedUnfairLock(initialState: ContinuousClock.now)
        func now() -> ContinuousClock.Instant { state.withLock { $0 } }
        func advance(by duration: Duration) { state.withLock { $0 = $0.advanced(by: duration) } }
    }

    private final class MockRemoteListing: CinemaRemoteListing, @unchecked Sendable {
        struct State: Sendable {
            var revision: UInt64 = 1
            var configuredRoot: RemoteDriveFolder
            var ready: Bool = true
            var calls: [(path: String, isRetry: Bool)] = []
        }
        let base: URL
        let state: OSAllocatedUnfairLock<State>
        let handler: @Sendable (RemoteDriveFolder, RemoteDriveScanOptions, Int) async throws -> RemoteDriveScanListing
        private let counts = OSAllocatedUnfairLock(initialState: [URL: Int]())

        init(base: URL, handler: @escaping @Sendable (RemoteDriveFolder, RemoteDriveScanOptions, Int) async throws -> RemoteDriveScanListing) {
            self.base = base
            self.state = OSAllocatedUnfairLock(initialState: State(configuredRoot: RemoteDriveFolder(url: base)))
            self.handler = handler
        }

        var revision: UInt64 { state.withLock { $0.revision } }
        func root(for source: CinemaSource) throws -> RemoteDriveFolder { state.withLock { $0.configuredRoot } }
        func configuredRoot(for source: CinemaSource) throws -> RemoteDriveFolder { state.withLock { $0.configuredRoot } }
        func isReady(for source: CinemaSource) -> Bool { state.withLock { $0.ready } }

        func listForScan(_ folder: RemoteDriveFolder, source: CinemaSource, options: RemoteDriveScanOptions) async throws -> RemoteDriveScanListing {
            let attempt = counts.withLock { dict -> Int in
                dict[folder.url, default: 0] += 1
                return dict[folder.url, default: 0]
            }
            let rel = folder.url == base ? "" : folder.url.path.replacingOccurrences(of: base.path, with: "").trimmingCharacters(in: CharacterSet(charactersIn: "/"))
            state.withLock { $0.calls.append((rel, options.isRetry)) }
            return try await handler(folder, options, attempt)
        }
    }

    private static func folderEntry(_ parent: URL, _ name: String) -> NetworkShareEntry {
        NetworkShareEntry(url: parent.appendingPathComponent(name, isDirectory: true), name: name, kind: .folder, size: nil, modified: nil)
    }

    private static func videoEntry(_ parent: URL, _ name: String) -> NetworkShareEntry {
        NetworkShareEntry(url: parent.appendingPathComponent(name, isDirectory: false), name: name, kind: .media, size: 10, modified: nil)
    }

    @Test func localScanSurvivesOneUnreadableSubfolder() async throws {
        let root = try scratch("chmod")
        let good = root.appendingPathComponent("Good", isDirectory: true)
        let locked = root.appendingPathComponent("Locked", isDirectory: true)
        try fm.createDirectory(at: good, withIntermediateDirectories: true)
        try fm.createDirectory(at: locked, withIntermediateDirectories: true)
        try marker.write(to: good.appendingPathComponent("时轨之门.2024.mkv"))
        try marker.write(to: locked.appendingPathComponent("星环战记.2024.mkv"))
        #expect(locked.path.withCString { Darwin.chmod($0, 0o000) } == 0)
        defer {
            _ = locked.path.withCString { Darwin.chmod($0, 0o700) }
            try? fm.removeItem(at: root)
        }
        let source = CinemaSource(kind: .localFolder, name: "时轨之门", path: root.path)
        let scanner = CinemaScanner(volumeResolver: CinemaVolumeResolver(probe: EmptyVolumes()))
        let result = try await scanner.scan(source)
        #expect(result.entries.map(\.relativePath) == ["Good/时轨之门.2024.mkv"])
        #expect(result.sourceIsOnline)
        #expect(result.missedPaths == [CinemaMissedPath(components: ["Locked"], isFolder: true, reason: .forbidden, posixErrno: EACCES)])
    }

    @Test func localScanMissesFolderWhenFileRemovedOrFolderReplacedDuringRead() async throws {
        // 1. File removed between readdir and fstatat makes its folder missed (.vanished, ENOENT)
        let root = try scratch("race")
        defer { try? fm.removeItem(at: root) }
        let good = root.appendingPathComponent("Good", isDirectory: true)
        let vanish = root.appendingPathComponent("Vanish", isDirectory: true)
        let swap = root.appendingPathComponent("Swap", isDirectory: true)
        for dir in [good, vanish, swap] { try fm.createDirectory(at: dir, withIntermediateDirectories: true) }
        try marker.write(to: good.appendingPathComponent("时轨之门.mkv"))
        let goneFile = vanish.appendingPathComponent("星环战记.mkv")
        try marker.write(to: goneFile)
        try marker.write(to: swap.appendingPathComponent("晴空物语.mkv"))

        let didRemove = OSAllocatedUnfairLock(initialState: false)
        let didSwap = OSAllocatedUnfairLock(initialState: false)
        let scanner = CinemaScanner(volumeResolver: CinemaVolumeResolver(probe: EmptyVolumes())) { folder, name in
            if folder == vanish, name == "星环战记.mkv", didRemove.withLock({ let w = $0; $0 = true; return !w }) {
                try? FileManager.default.removeItem(at: goneFile)
            }
            if folder == swap, name == "晴空物语.mkv", didSwap.withLock({ let w = $0; $0 = true; return !w }) {
                let aside = root.appendingPathComponent("SwapOld", isDirectory: true)
                try? FileManager.default.moveItem(at: swap, to: aside)
                try? FileManager.default.createDirectory(at: swap, withIntermediateDirectories: true)
            }
        }
        let source = CinemaSource(kind: .localFolder, name: "时轨之门", path: root.path)
        let result = try await scanner.scan(source)
        #expect(result.entries.map(\.relativePath) == ["Good/时轨之门.mkv"])
        #expect(result.missedPaths.contains(CinemaMissedPath(components: ["Vanish"], isFolder: true, reason: .vanished, posixErrno: ENOENT)))
        #expect(result.missedPaths.contains(CinemaMissedPath(components: ["Swap"], isFolder: true, reason: .vanished)))
    }

    @Test func invalidUTF8AndUnstorableRowsAreSkippedIndividuallyWithoutBlockingTheSource() async throws {
        // Direct verification of invalid UTF-8 d_name decoding (APFS rejects creating such files with EILSEQ)
        let badBytes: [UInt8] = [0xFF, 0xFE, 0x2E, 0x6D, 0x6B, 0x76]
        let decodedBad = badBytes.withUnsafeBytes { CinemaDirectory.decodeEntryName($0) }
        #expect(decodedBad == nil)
        let goodBytes = Array("时轨之门.mkv".utf8)
        let decodedGood = goodBytes.withUnsafeBytes { CinemaDirectory.decodeEntryName($0) }
        #expect(decodedGood == "时轨之门.mkv")

        // Local file whose title is rejected by CinemaMetadata.text is skipped by itself
        let root = try scratch("badrow")
        defer { try? fm.removeItem(at: root) }
        try marker.write(to: root.appendingPathComponent("晴空物语.2024.mkv"))
        try marker.write(to: root.appendingPathComponent("signature=1 时轨之门.mkv"))
        let localSource = CinemaSource(kind: .localFolder, name: "晴空物语", path: root.path)
        let localResult = try await CinemaScanner(volumeResolver: CinemaVolumeResolver(probe: EmptyVolumes())).scan(localSource)
        #expect(localResult.entries.map(\.relativePath) == ["晴空物语.2024.mkv"])
        #expect(localResult.skippedRows == 1)
        #expect(localResult.preservedSkippedPaths == [["signature=1 时轨之门.mkv"]])
        #expect(localResult.missedPaths.isEmpty)

        // Remote rows with unsafe backslash name or remote relativePath rejected by CinemaMetadata.text ("Token Ring")
        let base = URL(string: "https://dav.example.com/dav/")!
        let listing = MockRemoteListing(base: base) { folder, _, _ in
            if folder.url == base {
                return RemoteDriveScanListing(entries: [
                    Self.videoEntry(base, "星环战记.mkv"),
                    Self.videoEntry(base, "bad\\name.mkv"),
                    Self.folderEntry(base, "Token Ring")
                ])
            }
            return RemoteDriveScanListing(entries: [Self.videoEntry(folder.url, "雾港的回声.mkv")])
        }
        let remoteSource = CinemaSource(kind: .webDAV, name: "星环战记", path: base.absoluteString, shareID: "dav")
        let remoteResult = try await CinemaScanner(volumeResolver: CinemaVolumeResolver(probe: EmptyVolumes()),
                                                   remoteListing: listing).scan(remoteSource)
        #expect(remoteResult.entries.map(\.relativePath) == ["星环战记.mkv"])
        #expect(remoteResult.skippedRows == 2)
        #expect(remoteResult.preservedSkippedPaths.contains(["bad\\name.mkv"]))
        #expect(remoteResult.preservedSkippedPaths.contains(["Token Ring", "雾港的回声.mkv"]))
    }

    @Test func remoteScanSurvivesFailingSubfolderRetriesTimeoutAndWalksNestedChildren() async throws {
        let base = URL(string: "https://dav.example.com/dav/")!
        let listing = MockRemoteListing(base: base) { folder, options, attempt in
            switch folder.url.path.trimmingCharacters(in: CharacterSet(charactersIn: "/")) {
            case "dav":
                return RemoteDriveScanListing(entries: [
                    Self.folderEntry(base, "Good"),
                    Self.folderEntry(base, "Bad"),
                    Self.folderEntry(base, "Slow")
                ])
            case "dav/Good":
                return RemoteDriveScanListing(entries: [Self.videoEntry(folder.url, "时轨之门.mkv")])
            case "dav/Bad":
                throw RemoteDriveScanError(reason: .forbidden, httpStatus: 403)
            case "dav/Slow":
                if attempt == 1 {
                    #expect(!options.isRetry)
                    throw RemoteDriveScanError(reason: .timedOut)
                }
                #expect(options.isRetry)
                return RemoteDriveScanListing(entries: [
                    Self.videoEntry(folder.url, "晴空物语.mkv"),
                    Self.folderEntry(folder.url, "L1")
                ])
            case "dav/Slow/L1":
                #expect(!options.isRetry)
                return RemoteDriveScanListing(entries: [
                    Self.folderEntry(folder.url, "L2Good"),
                    Self.folderEntry(folder.url, "L2Bad")
                ])
            case "dav/Slow/L1/L2Good":
                return RemoteDriveScanListing(entries: [Self.videoEntry(folder.url, "雾港的回声.mkv")])
            case "dav/Slow/L1/L2Bad":
                throw RemoteDriveScanError(reason: .forbidden, httpStatus: 403)
            default:
                return RemoteDriveScanListing(entries: [])
            }
        }
        let source = CinemaSource(kind: .webDAV, name: "时轨之门", path: base.absoluteString, shareID: "dav")
        let progress = ProgressRecorder()
        let result = try await CinemaScanner(volumeResolver: CinemaVolumeResolver(probe: EmptyVolumes()),
                                             remoteListing: listing).scan(source) { await progress.record($0) }
        #expect(Set(result.entries.map(\.relativePath)) == [
            "Good/时轨之门.mkv",
            "Slow/晴空物语.mkv",
            "Slow/L1/L2Good/雾港的回声.mkv"
        ])
        #expect(result.missedPaths == [
            CinemaMissedPath(components: ["Bad"], isFolder: true, reason: .forbidden, httpStatus: 403),
            CinemaMissedPath(components: ["Slow", "L1", "L2Bad"], isFolder: true, reason: .forbidden, httpStatus: 403)
        ])
        #expect(result.sourceIsOnline)
        let samples = await progress.samples
        #expect((samples.last?.foldersScanned ?? 0) >= 6)
    }

    @Test func rootTimeoutGetsOneSecondTryBeforeFailing() async throws {
        let base = URL(string: "https://dav.example.com/dav/")!
        let source = CinemaSource(kind: .webDAV, name: "时轨之门", path: base.absoluteString, shareID: "dav")

        // Root times out once, succeeds on second try
        let recovers = MockRemoteListing(base: base) { folder, options, attempt in
            if attempt == 1 {
                #expect(!options.isRetry)
                throw RemoteDriveScanError(reason: .timedOut)
            }
            #expect(options.isRetry)
            return RemoteDriveScanListing(entries: [Self.videoEntry(folder.url, "时轨之门.mkv")])
        }
        let recovered = try await CinemaScanner(volumeResolver: CinemaVolumeResolver(probe: EmptyVolumes()),
                                                remoteListing: recovers).scan(source)
        #expect(recovered.entries.map(\.relativePath) == ["时轨之门.mkv"])
        #expect(recovers.state.withLock { $0.calls.count } == 2)

        // Root times out twice -> fails scan after exactly 2 tries
        let alwaysTimesOut = MockRemoteListing(base: base) { _, _, _ in
            throw RemoteDriveScanError(reason: .timedOut)
        }
        await #expect(throws: CinemaScanListingError(reason: .timedOut)) {
            _ = try await CinemaScanner(volumeResolver: CinemaVolumeResolver(probe: EmptyVolumes()),
                                        remoteListing: alwaysTimesOut).scan(source)
        }
        #expect(alwaysTimesOut.state.withLock { $0.calls.count } == 2)

        // Root 403 -> fails on first try without retrying
        let forbidden = MockRemoteListing(base: base) { _, _, _ in
            throw RemoteDriveScanError(reason: .forbidden, httpStatus: 403)
        }
        await #expect(throws: CinemaScanListingError(reason: .forbidden, httpStatus: 403)) {
            _ = try await CinemaScanner(volumeResolver: CinemaVolumeResolver(probe: EmptyVolumes()),
                                        remoteListing: forbidden).scan(source)
        }
        #expect(forbidden.state.withLock { $0.calls.count } == 1)
    }

    @Test func secondTriesRespectMax20CapAnd5MinuteBudget() async throws {
        let base = URL(string: "https://dav.example.com/dav/")!
        let source = CinemaSource(kind: .webDAV, name: "时轨之门", path: base.absoluteString, shareID: "dav")

        // Interleave Ok and Slow so 3-in-a-row never fires, producing 25 timed-out folders.
        let countListing = MockRemoteListing(base: base) { folder, options, _ in
            if folder.url == base {
                var rows: [NetworkShareEntry] = []
                for i in 0..<25 {
                    rows.append(Self.folderEntry(base, String(format: "Ok%02d", i)))
                    rows.append(Self.folderEntry(base, String(format: "Slow%02d", i)))
                }
                return RemoteDriveScanListing(entries: rows)
            }
            if folder.url.lastPathComponent.hasPrefix("Ok") {
                return RemoteDriveScanListing(entries: [Self.videoEntry(folder.url, "时轨之门.mkv")])
            }
            if !options.isRetry { throw RemoteDriveScanError(reason: .timedOut) }
            // Succeed on retry so we don't hit 3-in-a-row retry stop; cap at 20 retries must stop at 20!
            return RemoteDriveScanListing(entries: [Self.videoEntry(folder.url, "星环战记.mkv")])
        }
        let capped = try await CinemaScanner(volumeResolver: CinemaVolumeResolver(probe: EmptyVolumes()),
                                             remoteListing: countListing).scan(source)
        let retryCalls = countListing.state.withLock { $0.calls.filter(\.isRetry).count }
        #expect(retryCalls == 20)
        #expect(capped.missedPaths.count == 5)
        #expect(capped.missedPaths.allSatisfy { $0.reason == .timedOut })

        // 5-minute retry budget with injected clock (each retry advances clock by 120 s -> stops after 3 retries = 360 s)
        let clock = FakeClock()
        let budgetListing = MockRemoteListing(base: base) { folder, options, _ in
            if folder.url == base {
                var rows: [NetworkShareEntry] = []
                for i in 0..<6 {
                    rows.append(Self.folderEntry(base, "Ok\(i)"))
                    rows.append(Self.folderEntry(base, "Slow\(i)"))
                }
                return RemoteDriveScanListing(entries: rows)
            }
            if folder.url.lastPathComponent.hasPrefix("Ok") {
                return RemoteDriveScanListing(entries: [Self.videoEntry(folder.url, "时轨之门.mkv")])
            }
            if !options.isRetry { throw RemoteDriveScanError(reason: .timedOut) }
            clock.advance(by: .seconds(120))
            return RemoteDriveScanListing(entries: [Self.videoEntry(folder.url, "晴空物语.mkv")])
        }
        var timing = CinemaScanner.ScanTiming()
        timing.now = { clock.now() }
        let budgeted = try await CinemaScanner(volumeResolver: CinemaVolumeResolver(probe: EmptyVolumes()),
                                               remoteListing: budgetListing, timing: timing).scan(source)
        let budgetRetries = budgetListing.state.withLock { $0.calls.filter(\.isRetry).count }
        #expect(budgetRetries == 3)
        #expect(budgeted.missedPaths.count == 3)
        #expect(budgeted.missedPaths.allSatisfy { $0.reason == .timedOut })
    }

    @Test func earlyStopRulesCoverImmediateReasonsAndThreeInARowInBothPhases() async throws {
        let base = URL(string: "https://dav.example.com/dav/")!
        let source = CinemaSource(kind: .webDAV, name: "时轨之门", path: base.absoluteString, shareID: "dav")

        // 1. Immediate early stop on signInNeeded (marks sourceIsOnline == false, puts waiting aside, closing check survives)
        let signInListing = MockRemoteListing(base: base) { folder, _, _ in
            if folder.url == base {
                return RemoteDriveScanListing(entries: [
                    Self.folderEntry(base, "F3"),
                    Self.folderEntry(base, "F2"),
                    Self.folderEntry(base, "F1")
                ])
            }
            if folder.url.lastPathComponent == "F1" {
                throw RemoteDriveScanError(reason: .signInNeeded, httpStatus: 401)
            }
            return RemoteDriveScanListing(entries: [Self.videoEntry(folder.url, "时轨之门.mkv")])
        }
        let signInResult = try await CinemaScanner(volumeResolver: CinemaVolumeResolver(probe: EmptyVolumes()),
                                                   remoteListing: signInListing).scan(source)
        #expect(!signInResult.sourceIsOnline)
        #expect(Set(signInResult.missedPaths.map(\.components)) == [["F1"], ["F2"], ["F3"]])
        #expect(signInListing.state.withLock { $0.calls.map(\.path) } == ["", "F1"])

        // 2. Immediate early stop on 429 rate limit
        let rateListing = MockRemoteListing(base: base) { folder, _, _ in
            if folder.url == base {
                return RemoteDriveScanListing(entries: [
                    Self.folderEntry(base, "F3"),
                    Self.folderEntry(base, "F2"),
                    Self.folderEntry(base, "F1")
                ])
            }
            if folder.url.lastPathComponent == "F1" {
                throw RemoteDriveScanError(reason: .serverBusy, httpStatus: 429)
            }
            return RemoteDriveScanListing(entries: [Self.videoEntry(folder.url, "时轨之门.mkv")])
        }
        let rateResult = try await CinemaScanner(volumeResolver: CinemaVolumeResolver(probe: EmptyVolumes()),
                                                 remoteListing: rateListing).scan(source)
        #expect(rateResult.sourceIsOnline)
        #expect(Set(rateResult.missedPaths.map(\.components)) == [["F1"], ["F2"], ["F3"]])
        #expect(rateListing.state.withLock { $0.calls.map(\.path) } == ["", "F1"])

        // 3. Three consecutive unreachable/5xx/timedOut in first walk stops early
        let streakListing = MockRemoteListing(base: base) { folder, _, _ in
            if folder.url == base {
                return RemoteDriveScanListing(entries: [
                    Self.folderEntry(base, "NeverVisited"),
                    Self.folderEntry(base, "Fail3"),
                    Self.folderEntry(base, "Fail2"),
                    Self.folderEntry(base, "Fail1")
                ])
            }
            switch folder.url.lastPathComponent {
            case "Fail1": throw RemoteDriveScanError(reason: .unreachable)
            case "Fail2": throw RemoteDriveScanError(reason: .serverBusy, httpStatus: 503)
            case "Fail3": throw RemoteDriveScanError(reason: .timedOut)
            default: return RemoteDriveScanListing(entries: [])
            }
        }
        let streakResult = try await CinemaScanner(volumeResolver: CinemaVolumeResolver(probe: EmptyVolumes()),
                                                   remoteListing: streakListing).scan(source)
        #expect(Set(streakResult.missedPaths.map(\.components)) == [["Fail1"], ["Fail2"], ["Fail3"], ["NeverVisited"]])
        #expect(!streakListing.state.withLock { $0.calls.map(\.path).contains("NeverVisited") })

        // 4. Three consecutive failures during second tries stops retry phase early
        let retryStreakListing = MockRemoteListing(base: base) { folder, options, _ in
            if folder.url == base {
                return RemoteDriveScanListing(entries: [
                    Self.folderEntry(base, "Ok4"), Self.folderEntry(base, "Slow4"),
                    Self.folderEntry(base, "Ok3"), Self.folderEntry(base, "Slow3"),
                    Self.folderEntry(base, "Ok2"), Self.folderEntry(base, "Slow2"),
                    Self.folderEntry(base, "Ok1"), Self.folderEntry(base, "Slow1")
                ])
            }
            if folder.url.lastPathComponent.hasPrefix("Ok") {
                return RemoteDriveScanListing(entries: [Self.videoEntry(folder.url, "时轨之门.mkv")])
            }
            throw RemoteDriveScanError(reason: .timedOut)
        }
        let retryStreakResult = try await CinemaScanner(volumeResolver: CinemaVolumeResolver(probe: EmptyVolumes()),
                                                        remoteListing: retryStreakListing).scan(source)
        #expect(retryStreakListing.state.withLock { $0.calls.filter(\.isRetry).count } == 3)
        #expect(Set(retryStreakResult.missedPaths.map(\.components)) == [["Slow1"], ["Slow2"], ["Slow3"], ["Slow4"]])
    }

    @Test func realLoopback207RefusedChildrenBecomeMissedPathsInScanResult() async throws {
        let xml = """
        <?xml version="1.0" encoding="utf-8"?>
        <D:multistatus xmlns:D="DAV:">
          <D:response><D:href>/dav/</D:href><D:propstat><D:prop><D:resourcetype><D:collection/></D:resourcetype></D:prop><D:status>HTTP/1.1 200 OK</D:status></D:propstat></D:response>
          <D:response><D:href>/dav/时轨之门.mkv</D:href><D:propstat><D:prop><D:resourcetype/><D:getcontentlength>10</D:getcontentlength></D:prop><D:status>HTTP/1.1 200 OK</D:status></D:propstat></D:response>
          <D:response><D:href>/dav/Locked/</D:href><D:propstat><D:prop><D:resourcetype><D:collection/></D:resourcetype></D:prop><D:status>HTTP/1.1 403 Forbidden</D:status></D:propstat></D:response>
          <D:response><D:href>/dav/星环战记.mkv</D:href><D:status>HTTP/1.1 500 Internal Server Error</D:status></D:response>
        </D:multistatus>
        """
        let server = try LoopbackHTTPServer { _ in .init(status: 207, headers: ["Content-Type": "application/xml"], body: Data(xml.utf8)) }
        defer { server.stop() }
        let base = try await server.start().appendingPathComponent("dav")
        let drive = WebDAVDriveProvider(id: "dav-207", displayName: "DAV", baseURL: base, credentials: { nil })
        let registry = RemoteDriveRegistry()
        registry.setProviders([drive], for: .webDAV)
        let source = CinemaSource(kind: .webDAV, name: "DAV", path: drive.rootFolder.url.absoluteString, shareID: drive.id)
        let scanner = CinemaScanner(volumeResolver: CinemaVolumeResolver(probe: EmptyVolumes()),
                                    remoteListing: CinemaLiveRemoteListing(registry: registry))
        let result = try await scanner.scan(source)
        #expect(result.entries.map(\.relativePath) == ["时轨之门.mkv"])
        #expect(result.missedPaths.contains(CinemaMissedPath(components: ["Locked"], isFolder: true, reason: .forbidden, httpStatus: 403)))
        #expect(result.missedPaths.contains(CinemaMissedPath(components: ["星环战记.mkv"], isFolder: false, reason: .serverBusy, httpStatus: 500)))
    }

    @Test func closingCheckAndLimitsFailWholeScanAndOneDriveNeedsSignInMapsBeforeWalk() async throws {
        let base = URL(string: "https://dav.example.com/dav/")!
        let source = CinemaSource(kind: .webDAV, name: "DAV", path: base.absoluteString, shareID: "dav")

        // Revision change mid-scan fails closing check with staleSource
        let flipRevision = MockRemoteListing(base: base) { folder, _, _ in
            RemoteDriveScanListing(entries: [Self.videoEntry(folder.url, "时轨之门.mkv")])
        }
        let wrapper = RevisionFlipListing(inner: flipRevision)
        await #expect(throws: CinemaError.staleSource) {
            _ = try await CinemaScanner(volumeResolver: CinemaVolumeResolver(probe: EmptyVolumes()),
                                        remoteListing: wrapper).scan(source)
        }

        // Depth limit still throws scanLimitExceeded
        let deep = MockRemoteListing(base: base) { folder, _, _ in
            RemoteDriveScanListing(entries: [Self.folderEntry(folder.url, "Deep")])
        }
        await #expect(throws: CinemaError.scanLimitExceeded) {
            _ = try await CinemaScanner(volumeResolver: CinemaVolumeResolver(probe: EmptyVolumes()),
                                        remoteListing: deep, maxDepth: 1).scan(source)
        }

        // OneDrive needing sign-in before walk throws CinemaScanListingError(.signInNeeded), not sourceUnavailable
        let key = CloudRandom.accountKey()
        let clock = CloudTestClock()
        let vault = CloudTokenVault(store: InMemoryCloudCredentials())
        let endpoint = CloudTokenEndpoint(service: .oneDrive, url: URL(string: "http://127.0.0.1:1/token")!,
                                          clientID: "stub", clientSecret: nil, clock: clock.clock)
        let manager = CloudTokenManager(service: .oneDrive, accountKey: key, vault: vault, endpoint: endpoint, clock: clock.clock)
        let client = CloudHTTPClient(service: .oneDrive, tokens: manager, clock: clock.clock, timeout: 5)
        let od = CloudOneDriveProvider(accountKey: key, displayName: "OneDrive", client: client, needsSignIn: { true })
        let registry = RemoteDriveRegistry()
        registry.setProviders([od], for: .webDAV)
        let odSource = CinemaSource(kind: .oneDrive, name: "OneDrive", path: od.rootFolder.url.absoluteString, shareID: od.id)
        await #expect(throws: CinemaScanListingError(reason: .signInNeeded)) {
            _ = try await CinemaScanner(volumeResolver: CinemaVolumeResolver(probe: EmptyVolumes()),
                                        remoteListing: CinemaLiveRemoteListing(registry: registry)).scan(odSource)
        }
    }

    private struct RevisionFlipListing: CinemaRemoteListing {
        let inner: MockRemoteListing
        var revision: UInt64 { inner.revision }
        func root(for source: CinemaSource) throws -> RemoteDriveFolder { try inner.root(for: source) }
        func configuredRoot(for source: CinemaSource) throws -> RemoteDriveFolder { try inner.configuredRoot(for: source) }
        func listForScan(_ folder: RemoteDriveFolder, source: CinemaSource, options: RemoteDriveScanOptions) async throws -> RemoteDriveScanListing {
            inner.state.withLock { $0.revision += 1 }
            return try await inner.listForScan(folder, source: source, options: options)
        }
    }

    @Test func walkInvariantEnforcesDisjointExactPartitionOfAcceptedFolders() throws {
        let root = CinemaScanner.FolderKey.diskPath([])
        let a = CinemaScanner.FolderKey.diskPath(["A"])
        let b = CinemaScanner.FolderKey.diskPath(["B"])
        let nfc = CinemaScanner.FolderKey.diskPath(["Caf\u{00E9}"])
        let nfd = CinemaScanner.FolderKey.diskPath(["Cafe\u{0301}"])
        #expect(nfc != nfd, "FolderKey must distinguish NFC and NFD sibling folders")

        let accepted: Set<CinemaScanner.FolderKey> = [root, a, b]
        let missedPath = CinemaMissedPath(components: ["B"], isFolder: true, reason: .forbidden)

        // Valid partition passes (including NFC listed + NFD missed as distinct FolderKeys)
        try CinemaScanner.verifyWalkInvariant(root: root, accepted: accepted, listed: [root, a], missed: [b], missedPaths: [missedPath])
        try CinemaScanner.verifyWalkInvariant(
            root: root, accepted: [root, nfc, nfd], listed: [root, nfc], missed: [nfd],
            missedPaths: [CinemaMissedPath(components: ["Cafe\u{0301}"], isFolder: true, reason: .forbidden)]
        )

        // Missing folder (neither listed nor missed) fails
        #expect(throws: CinemaScanListingError.self) {
            try CinemaScanner.verifyWalkInvariant(root: root, accepted: accepted, listed: [root, a], missed: [], missedPaths: [])
        }
        // Folder in both listed and missed fails
        #expect(throws: CinemaScanListingError.self) {
            try CinemaScanner.verifyWalkInvariant(root: root, accepted: accepted, listed: [root, a, b], missed: [b], missedPaths: [missedPath])
        }
        // Root in missed fails
        #expect(throws: CinemaScanListingError.self) {
            try CinemaScanner.verifyWalkInvariant(root: root, accepted: [root], listed: [], missed: [root],
                                                  missedPaths: [CinemaMissedPath(components: [], isFolder: true, reason: .timedOut)])
        }
        // Missed folder absent from missedPaths fails
        #expect(throws: CinemaScanListingError.self) {
            try CinemaScanner.verifyWalkInvariant(root: root, accepted: accepted, listed: [root, a], missed: [b], missedPaths: [])
        }
        // Empty path in missedPaths fails
        #expect(throws: CinemaScanListingError.self) {
            try CinemaScanner.verifyWalkInvariant(root: root, accepted: [root], listed: [root], missed: [],
                                                  missedPaths: [CinemaMissedPath(components: [], isFolder: true, reason: .other)])
        }
    }
}
