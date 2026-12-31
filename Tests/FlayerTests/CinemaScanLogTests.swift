import Darwin
import Foundation
import Testing
import os
@testable import Flayer

/// Verifies Z6 (structured `Logger(subsystem: "app.flayer", category: "cinema-scan")`
/// logging with strict no-PII/no-path/no-name privacy) and end-to-end `CinemaService`
/// persistence guarantees for early stops, closing checks, cancellation, and replacement.
@Suite("Cinema scan logging and lifecycle guarantees (Z6)", .serialized, .timeLimit(.minutes(2)))
struct CinemaScanLogTests {
    private let fm = FileManager.default
    private let marker = Data("cinema z6 fixture".utf8)

    private func scratch(_ label: String) throws -> URL {
        let dir = fm.temporaryDirectory.appendingPathComponent("flayer-z6-\(label)-" + UUID().uuidString, isDirectory: true)
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.resolvingSymlinksInPath()
    }

    private final class EmptyVolumes: CinemaVolumeProbing, @unchecked Sendable {
        func mountedVolumes() -> [CinemaVolume] { [] }
    }

    private final class ControlledRemote: CinemaRemoteListing, @unchecked Sendable {
        let base: URL
        private let state: OSAllocatedUnfairLock<(revision: UInt64, ready: Bool)>
        let handler: @Sendable (RemoteDriveFolder, CinemaSource, RemoteDriveScanOptions) async throws -> RemoteDriveScanListing

        init(base: URL, revision: UInt64 = 1, ready: Bool = true,
             handler: @escaping @Sendable (RemoteDriveFolder, CinemaSource, RemoteDriveScanOptions) async throws -> RemoteDriveScanListing) {
            self.base = base
            self.state = OSAllocatedUnfairLock(initialState: (revision, ready))
            self.handler = handler
        }

        var revision: UInt64 { state.withLock { $0.revision } }
        func bumpRevision() { state.withLock { $0.revision += 1 } }
        func setReady(_ ready: Bool) { state.withLock { $0.ready = ready } }
        func root(for source: CinemaSource) throws -> RemoteDriveFolder { RemoteDriveFolder(url: base) }
        func configuredRoot(for source: CinemaSource) throws -> RemoteDriveFolder { RemoteDriveFolder(url: base) }
        func isReady(for source: CinemaSource) -> Bool { state.withLock { $0.ready } }
        func listForScan(_ folder: RemoteDriveFolder, source: CinemaSource, options: RemoteDriveScanOptions) async throws -> RemoteDriveScanListing {
            try await handler(folder, source, options)
        }
    }

    /// Every folder put aside logs drive kind, reason, status/errno, and duration; every finished scan
    /// logs outcome, listed/missed/skipped counts, and the 7 duration histogram buckets
    /// (`<=0.5`, `<=1`, `<=2`, `<=5`, `<=10`, `<=30`, `>30` seconds).
    @Test func logsMissedFoldersAndDurationHistogramAcrossAllSevenBuckets() async throws {
        let base = URL(string: "https://sentinel-host.example.invalid/dav/")!
        let source = CinemaSource(
            id: "z6-hist",
            kind: .webDAV,
            name: "SENTINEL_SOURCE_时轨之门",
            path: base.absoluteString,
            shareID: "dav-z6"
        )

        // Synthetic clock advancing by exact bucket durations on each folder read:
        // root: 0.2s (<=0.5), d1: 0.8s (<=1), d2: 1.5s (<=2), d3: 3.5s (<=5),
        // d4: 8.0s (<=10), d5: 20.0s (<=30), d6: 35.0s (>30, fails with HTTP 403).
        let clock = OSAllocatedUnfairLock(initialState: ContinuousClock.now)
        var timing = CinemaScanner.ScanTiming()
        timing.now = { clock.withLock { $0 } }

        let listing = ControlledRemote(base: base) { folder, _, _ in
            let seg = folder.url.path.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
            switch seg {
            case "dav":
                clock.withLock { $0 = $0.advanced(by: .milliseconds(200)) }
                return RemoteDriveScanListing(
                    entries: [
                        NetworkShareEntry(url: base.appendingPathComponent("d1", isDirectory: true), name: "d1", kind: .folder, size: nil, modified: nil),
                        NetworkShareEntry(url: base.appendingPathComponent("d2", isDirectory: true), name: "d2", kind: .folder, size: nil, modified: nil),
                        NetworkShareEntry(url: base.appendingPathComponent("d3", isDirectory: true), name: "d3", kind: .folder, size: nil, modified: nil),
                        NetworkShareEntry(url: base.appendingPathComponent("d4", isDirectory: true), name: "d4", kind: .folder, size: nil, modified: nil),
                        NetworkShareEntry(url: base.appendingPathComponent("d5", isDirectory: true), name: "d5", kind: .folder, size: nil, modified: nil),
                        NetworkShareEntry(url: base.appendingPathComponent("SENTINEL_FOLDER_星环战记", isDirectory: true), name: "SENTINEL_FOLDER_星环战记", kind: .folder, size: nil, modified: nil),
                        NetworkShareEntry(url: base.appendingPathComponent("bad\\SENTINEL_FILE_晴空物语.mkv"), name: "bad\\SENTINEL_FILE_晴空物语.mkv", kind: .media, size: nil, modified: nil),
                    ],
                    refusedChildren: [
                        RemoteDriveRefusedChild(name: "SENTINEL_REFUSED_雾港的回声", isFolder: true, reason: .forbidden, httpStatus: 403)
                    ]
                )
            case "dav/d1":
                clock.withLock { $0 = $0.advanced(by: .milliseconds(800)) }
                return RemoteDriveScanListing(entries: [
                    NetworkShareEntry(url: base.appendingPathComponent("d1/时轨之门.mkv"), name: "时轨之门.mkv", kind: .media, size: nil, modified: nil)
                ])
            case "dav/d2":
                clock.withLock { $0 = $0.advanced(by: .milliseconds(1_500)) }
                return RemoteDriveScanListing(entries: [])
            case "dav/d3":
                clock.withLock { $0 = $0.advanced(by: .milliseconds(3_500)) }
                return RemoteDriveScanListing(entries: [])
            case "dav/d4":
                clock.withLock { $0 = $0.advanced(by: .milliseconds(8_000)) }
                return RemoteDriveScanListing(entries: [])
            case "dav/d5":
                clock.withLock { $0 = $0.advanced(by: .milliseconds(20_000)) }
                return RemoteDriveScanListing(entries: [])
            default:
                clock.withLock { $0 = $0.advanced(by: .milliseconds(35_000)) }
                throw RemoteDriveScanError(reason: .forbidden, httpStatus: 403)
            }
        }

        let lines = OSAllocatedUnfairLock(initialState: [String]())
        let scanner = CinemaScanner(
            volumeResolver: CinemaVolumeResolver(probe: EmptyVolumes()),
            remoteListing: listing,
            timing: timing,
            logSink: { line in lines.withLock { $0.append(line) } }
        )
        let result = try await scanner.scan(source)
        #expect(result.isPartial && result.listedFolders == 6 && result.skippedRows == 1)

        let emitted = lines.withLock { $0 }
        let missedLines = emitted.filter { $0.hasPrefix("folder_missed ") }
        let finishedLines = emitted.filter { $0.hasPrefix("scan_finished ") }

        // 2 missed folders: SENTINEL_FOLDER_星环战记 (403, 35000ms) + refused child folder (403, 200ms)
        #expect(missedLines.count == 2, "expected 2 folder_missed lines, got \(missedLines)")
        #expect(missedLines.contains {
            $0.contains("kind=webDAV") && $0.contains("reason=forbidden")
                && $0.contains("status=403") && $0.contains("errno=0") && $0.contains("duration_ms=35000")
        }, "missing failed folder line in \(missedLines)")
        #expect(missedLines.contains {
            $0.contains("kind=webDAV") && $0.contains("reason=forbidden")
                && $0.contains("status=403") && $0.contains("errno=0") && $0.contains("duration_ms=200")
        }, "missing refused child folder line in \(missedLines)")

        #expect(finishedLines.count == 1, "expected 1 scan_finished line, got \(finishedLines)")
        let summary = try #require(finishedLines.first)
        #expect(summary.contains("kind=webDAV"))
        #expect(summary.contains("outcome=partial"))
        #expect(summary.contains("listed=6"))
        #expect(summary.contains("missed=2"))
        #expect(summary.contains("skipped=1"))
        #expect(summary.contains("le_0_5=1"))
        #expect(summary.contains("le_1=1"))
        #expect(summary.contains("le_2=1"))
        #expect(summary.contains("le_5=1"))
        #expect(summary.contains("le_10=1"))
        #expect(summary.contains("le_30=1"))
        #expect(summary.contains("gt_30=1"))

        // Strict privacy: no source name, folder name, file name, host, or path in ANY log line.
        let forbidden = [
            "SENTINEL", "时轨之门", "星环战记", "晴空物语", "雾港的回声",
            "sentinel-host", "example.invalid", "/dav", "d1", "d2", "d3", "d4", "d5", ".mkv"
        ]
        for line in emitted {
            for secret in forbidden {
                #expect(!line.contains(secret), "log line leaked '\(secret)': \(line)")
            }
        }
    }

    /// Local disk EACCES logs numeric errno without leaking path/name, and complete/failed/cancelled
    /// scans all emit a clean `scan_finished` line with zero error descriptions or secrets.
    @Test func logsLocalErrnoCompleteFailedAndCancelledWithoutLeakingNamesOrErrorDescriptions() async throws {
        let root = try scratch("SENTINEL_LOCAL_ROOT")
        let goodDir = root.appendingPathComponent("SENTINEL_GOOD_DIR", isDirectory: true)
        let lockedDir = root.appendingPathComponent("SENTINEL_LOCKED_DIR", isDirectory: true)
        try fm.createDirectory(at: goodDir, withIntermediateDirectories: true)
        try fm.createDirectory(at: lockedDir, withIntermediateDirectories: true)
        try marker.write(to: goodDir.appendingPathComponent("时轨之门.mkv"))
        try marker.write(to: lockedDir.appendingPathComponent("星环战记.mkv"))
        #expect(lockedDir.path.withCString { Darwin.chmod($0, 0o000) } == 0)
        defer {
            _ = lockedDir.path.withCString { Darwin.chmod($0, 0o700) }
            try? fm.removeItem(at: root)
        }

        let lines = OSAllocatedUnfairLock(initialState: [String]())
        let resolver = CinemaVolumeResolver(probe: EmptyVolumes())
        var localSource = try resolver.source(for: root)
        localSource.name = "SENTINEL_USER_SOURCE_NAME"
        let scanner = CinemaScanner(
            volumeResolver: resolver,
            logSink: { line in lines.withLock { $0.append(line) } }
        )

        // 1. Local partial scan -> logs errno=13 (EACCES) and outcome=partial
        _ = try await scanner.scan(localSource)
        let partialLogs = lines.withLock { let copy = $0; $0.removeAll(); return copy }
        #expect(partialLogs.contains {
            $0.hasPrefix("folder_missed ") && $0.contains("kind=localFolder")
                && $0.contains("reason=forbidden") && $0.contains("status=0") && $0.contains("errno=\(EACCES)")
        }, "missing EACCES folder_missed line in \(partialLogs)")
        #expect(partialLogs.contains {
            $0.hasPrefix("scan_finished ") && $0.contains("kind=localFolder")
                && $0.contains("outcome=partial") && $0.contains("listed=2") && $0.contains("missed=1")
        }, "missing partial scan_finished line in \(partialLogs)")

        // 2. Local complete scan -> no folder_missed, outcome=complete
        #expect(lockedDir.path.withCString { Darwin.chmod($0, 0o700) } == 0)
        _ = try await scanner.scan(localSource)
        let completeLogs = lines.withLock { let copy = $0; $0.removeAll(); return copy }
        #expect(!completeLogs.contains { $0.hasPrefix("folder_missed ") })
        #expect(completeLogs.contains {
            $0.hasPrefix("scan_finished ") && $0.contains("outcome=complete") && $0.contains("listed=3") && $0.contains("missed=0")
        }, "missing complete scan_finished line in \(completeLogs)")

        // 3. Remote root failure with arbitrary NSError carrying secret description -> outcome=failed, never logs description
        let base = URL(string: "https://sentinel-host.example.invalid/dav/")!
        let remoteSource = CinemaSource(id: "z6-fail", kind: .webDAV, name: "SENTINEL_REMOTE",
                                        path: base.absoluteString, shareID: "sentinel-account-id")
        let failListing = ControlledRemote(base: base) { _, _, _ in
            throw NSError(domain: "Test", code: 1,
                          userInfo: [NSLocalizedDescriptionKey: "SENTINEL_ERROR_DESCRIPTION_SECRET sentinel-account@example.invalid"])
        }
        let failScanner = CinemaScanner(volumeResolver: resolver, remoteListing: failListing,
                                        logSink: { line in lines.withLock { $0.append(line) } })
        do {
            _ = try await failScanner.scan(remoteSource)
            Issue.record("expected failure")
        } catch {}
        let failedLogs = lines.withLock { let copy = $0; $0.removeAll(); return copy }
        #expect(failedLogs.contains { $0.hasPrefix("scan_finished ") && $0.contains("outcome=failed") },
                "missing failed scan_finished line in \(failedLogs)")

        // 4. Cancelled scan -> outcome=cancelled
        let cancelListing = ControlledRemote(base: base) { _, _, _ in throw CancellationError() }
        let cancelScanner = CinemaScanner(volumeResolver: resolver, remoteListing: cancelListing,
                                          logSink: { line in lines.withLock { $0.append(line) } })
        do {
            _ = try await cancelScanner.scan(remoteSource)
            Issue.record("expected cancellation")
        } catch is CancellationError {}
        let cancelLogs = lines.withLock { let copy = $0; $0.removeAll(); return copy }
        #expect(cancelLogs.contains { $0.hasPrefix("scan_finished ") && $0.contains("outcome=cancelled") },
                "missing cancelled scan_finished line in \(cancelLogs)")

        // Verify ALL captured log lines across all 4 scans contain ZERO sentinel values or paths.
        let allLogs = partialLogs + completeLogs + failedLogs + cancelLogs
        let forbidden = [
            "SENTINEL", root.path, "时轨之门", "星环战记", "sentinel-account", "sentinel-host", "SECRET"
        ]
        for line in allLogs {
            for token in forbidden {
                #expect(!line.contains(token), "log leaked '\(token)': \(line)")
            }
        }
    }

    /// End-to-end `CinemaService` verification of online flag after each early stop,
    /// closing-check revision mismatch, mid-scan cancellation, and mid-scan source replacement.
    @MainActor
    @Test func servicePersistsEarlyStopOnlineFlagsAndWritesNothingOnClosingCheckCancelOrReplacement() async throws {
        let root = try scratch("svc-guarantees")
        defer { try? fm.removeItem(at: root) }
        let library = MediaLibrary(databaseURL: root.appendingPathComponent("lib.sqlite"), drives: RemoteDriveRegistry())
        defer { library.close() }
        let db = try #require(library.database)
        let resolver = CinemaVolumeResolver(probe: EmptyVolumes())
        let store = try CinemaStore(database: db, volumeResolver: resolver, artworkDirectories: library.artworkDirectories)
        let base = URL(string: "https://dav.example.com/dav/")!

        func makeService(listing: ControlledRemote) -> CinemaService {
            let prefs = FlayerPreferencesStore(fileURL: root.appendingPathComponent("prefs-\(UUID().uuidString).json"),
                                               mediaServerTokens: MemoryMediaServerTokenStore())
            prefs.value.onlinePosterMatching = false
            let posters = FlayerPosterStore(artworkStore: nil, resolver: nil, isPassive: true)
            let artwork = CinemaArtworkService(posters: posters, allowsOnlineEnrichment: { false }, isPassive: true,
                                               artworkDirectories: library.artworkDirectories, remoteFetcher: { _ in nil })
            return CinemaService(
                library: library, store: store, scanner: CinemaScanner(volumeResolver: resolver, remoteListing: listing),
                volumeResolver: resolver, volumeMonitor: CinemaVolumeMonitor(notificationCenter: NotificationCenter()),
                artwork: artwork, preferencesProvider: { prefs }, drivesProvider: { RemoteDriveRegistry() },
                mountedSharesProvider: { [] }
            )
        }

        // 1. Online flag after each early stop:
        //    signInNeeded -> false, notRunning -> false, 429 -> true, 3-in-a-row -> true
        let earlyCases: [(id: String, kind: CinemaSourceKind, err: RemoteDriveScanError, expectOnline: Bool)] = [
            ("early-401", .webDAV, RemoteDriveScanError(reason: .signInNeeded, httpStatus: 401), false),
            ("early-quark", .quarkFS, RemoteDriveScanError(reason: .notRunning), false),
            ("early-429", .webDAV, RemoteDriveScanError(reason: .serverBusy, httpStatus: 429), true),
            ("early-streak", .webDAV, RemoteDriveScanError(reason: .serverBusy, httpStatus: 503), true)
        ]
        for testCase in earlyCases {
            let src = try store.upsertSource(CinemaSource(id: testCase.id, kind: testCase.kind, name: "时轨之门",
                                                          path: base.absoluteString, shareID: testCase.kind == .quarkFS ? "quarkfs" : "dav"))
            let seeded = [
                CinemaEntry(id: "\(testCase.id)-a", sourceID: src.id, relativePath: "A/时轨之门.mkv", title: "时轨之门",
                            stableURL: base.appendingPathComponent("A/时轨之门.mkv")),
                CinemaEntry(id: "\(testCase.id)-w", sourceID: src.id, relativePath: "W/星环战记.mkv", title: "星环战记",
                            stableURL: base.appendingPathComponent("W/星环战记.mkv"))
            ]
            try store.commit(CinemaScanResult(entries: seeded, missedPaths: []), for: src)
            let listing = ControlledRemote(base: base) { folder, _, _ in
                let seg = folder.url.path.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
                if seg == "dav" {
                    return RemoteDriveScanListing(entries: [
                        NetworkShareEntry(url: base.appendingPathComponent("W", isDirectory: true), name: "W", kind: .folder, size: nil, modified: nil),
                        NetworkShareEntry(url: base.appendingPathComponent("F3", isDirectory: true), name: "F3", kind: .folder, size: nil, modified: nil),
                        NetworkShareEntry(url: base.appendingPathComponent("F2", isDirectory: true), name: "F2", kind: .folder, size: nil, modified: nil),
                        NetworkShareEntry(url: base.appendingPathComponent("F1", isDirectory: true), name: "F1", kind: .folder, size: nil, modified: nil),
                        NetworkShareEntry(url: base.appendingPathComponent("A", isDirectory: true), name: "A", kind: .folder, size: nil, modified: nil)
                    ])
                }
                if seg == "dav/A" {
                    return RemoteDriveScanListing(entries: [
                        NetworkShareEntry(url: base.appendingPathComponent("A/时轨之门.mkv"), name: "时轨之门.mkv", kind: .media, size: nil, modified: nil)
                    ])
                }
                throw testCase.err
            }
            let service = makeService(listing: listing)
            defer { service.stop() }
            await service.refresh().value
            await service.scanSource(id: src.id)
            let updatedSource = try #require(try store.sources().first { $0.id == src.id })
            #expect(updatedSource.isOnline == testCase.expectOnline, "online flag mismatch for \(testCase.id)")
            let paths = Set(try store.loadCatalog(persistHistory: false).entries.filter { $0.sourceID == src.id }.map(\.relativePath))
            #expect(paths == ["A/时轨之门.mkv", "W/星环战记.mkv"], "waiting folder W must stay preserved for \(testCase.id)")
            #expect(service.scanReports[src.id]?.outcome == .partial)
        }

        // 2. Closing check failure (registry revision bumped mid-walk) -> NOTHING written
        let revSrc = try store.upsertSource(CinemaSource(id: "rev-src", kind: .webDAV, name: "晴空物语",
                                                         path: base.absoluteString, shareID: "dav"))
        let revSeed = CinemaEntry(id: "rev-e1", sourceID: revSrc.id, relativePath: "晴空物语.mkv", title: "晴空物语",
                                  stableURL: base.appendingPathComponent("晴空物语.mkv"))
        try store.commit(CinemaScanResult(entries: [revSeed], missedPaths: []), for: revSrc)
        let beforeRevScan = try #require(try store.sources().first { $0.id == revSrc.id }?.lastScannedAt)
        let revBox = OSAllocatedUnfairLock<ControlledRemote?>(initialState: nil)
        let revListing = ControlledRemote(base: base) { _, _, _ in
            revBox.withLock { $0 }?.bumpRevision()
            return RemoteDriveScanListing(entries: [
                NetworkShareEntry(url: base.appendingPathComponent("雾港的回声.mkv"), name: "雾港的回声.mkv", kind: .media, size: nil, modified: nil)
            ])
        }
        revBox.withLock { $0 = revListing }
        let revService = makeService(listing: revListing)
        defer { revService.stop() }
        await revService.refresh().value
        await revService.scanSource(id: revSrc.id)
        #expect(Set(try store.loadCatalog(persistHistory: false).entries.filter { $0.sourceID == revSrc.id }.map(\.relativePath)) == ["晴空物语.mkv"])
        #expect(try store.sources().first { $0.id == revSrc.id }?.lastScannedAt == beforeRevScan)

        // 3. Cancelled mid-scan -> NOTHING written
        let cancelSrc = try store.upsertSource(CinemaSource(id: "cancel-src", kind: .webDAV, name: "雾港的回声",
                                                            path: base.absoluteString, shareID: "dav"))
        let cancelSeed = CinemaEntry(id: "cancel-e1", sourceID: cancelSrc.id, relativePath: "雾港的回声.mkv", title: "雾港的回声",
                                     stableURL: base.appendingPathComponent("雾港的回声.mkv"))
        try store.commit(CinemaScanResult(entries: [cancelSeed], missedPaths: []), for: cancelSrc)
        let beforeCancelScan = try #require(try store.sources().first { $0.id == cancelSrc.id }?.lastScannedAt)
        let cancelListing = ControlledRemote(base: base) { folder, _, _ in
            let seg = folder.url.path.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
            if seg == "dav" {
                return RemoteDriveScanListing(entries: [
                    NetworkShareEntry(url: base.appendingPathComponent("Sub", isDirectory: true), name: "Sub", kind: .folder, size: nil, modified: nil),
                    NetworkShareEntry(url: base.appendingPathComponent("时轨之门.mkv"), name: "时轨之门.mkv", kind: .media, size: nil, modified: nil)
                ])
            }
            throw CancellationError()
        }
        let cancelService = makeService(listing: cancelListing)
        defer { cancelService.stop() }
        await cancelService.refresh().value
        await cancelService.scanSource(id: cancelSrc.id)
        #expect(Set(try store.loadCatalog(persistHistory: false).entries.filter { $0.sourceID == cancelSrc.id }.map(\.relativePath)) == ["雾港的回声.mkv"])
        #expect(try store.sources().first { $0.id == cancelSrc.id }?.lastScannedAt == beforeCancelScan)

        // 4. Source removed and re-registered mid-scan -> NOTHING written to new registration
        let repSrc = try store.upsertSource(CinemaSource(id: "rep-src", kind: .webDAV, name: "星环战记",
                                                         path: base.absoluteString, shareID: "dav"))
        let repSeed = CinemaEntry(id: "rep-e1", sourceID: repSrc.id, relativePath: "星环战记.mkv", title: "星环战记",
                                  stableURL: base.appendingPathComponent("星环战记.mkv"))
        try store.commit(CinemaScanResult(entries: [repSeed], missedPaths: []), for: repSrc)
        let repListing = ControlledRemote(base: base) { _, _, _ in
            try store.removeSource(id: repSrc.id)
            let replacement = CinemaSource(id: repSrc.id, kind: .webDAV, name: "星环战记",
                                           path: base.absoluteString, shareID: "dav")
            _ = try store.upsertSource(replacement)
            return RemoteDriveScanListing(entries: [
                NetworkShareEntry(url: base.appendingPathComponent("时轨之门.mkv"), name: "时轨之门.mkv", kind: .media, size: nil, modified: nil)
            ])
        }
        let repService = makeService(listing: repListing)
        defer { repService.stop() }
        await repService.refresh().value
        await repService.scanSource(id: repSrc.id)
        #expect(try store.loadCatalog(persistHistory: false).entries.filter { $0.sourceID == repSrc.id }.isEmpty, "stale scan must not commit into replaced registration")
    }
}
