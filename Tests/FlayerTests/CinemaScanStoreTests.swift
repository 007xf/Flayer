import Darwin
import Foundation
import Testing
import os
@testable import Flayer

/// Verifies Z2: "what was not listed is never deleted" by inspecting exact before/after rows
/// (IDs, relative paths, titles, flags) across every reason, nested trees, Unicode forms,
/// manual/excluded/history preservation, CLI partial scans, and a 300-round randomized model test.
@Suite("Cinema scan store (Z2)", .serialized, .timeLimit(.minutes(2)))
struct CinemaScanStoreTests {
    private let fm = FileManager.default
    private let marker = Data("cinema store fixture".utf8)

    private func scratch(_ label: String) throws -> URL {
        let dir = fm.temporaryDirectory.appendingPathComponent("flayer-z2-\(label)-" + UUID().uuidString, isDirectory: true)
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.resolvingSymlinksInPath()
    }

    private final class EmptyVolumes: CinemaVolumeProbing, @unchecked Sendable {
        func mountedVolumes() -> [CinemaVolume] { [] }
    }

    private final class ScriptedRemote: CinemaRemoteListing, @unchecked Sendable {
        let base: URL
        let readyBox = OSAllocatedUnfairLock(initialState: true)
        let handler: @Sendable (RemoteDriveFolder, RemoteDriveScanOptions, Int) async throws -> RemoteDriveScanListing
        private let counts = OSAllocatedUnfairLock(initialState: [URL: Int]())

        init(base: URL, handler: @escaping @Sendable (RemoteDriveFolder, RemoteDriveScanOptions, Int) async throws -> RemoteDriveScanListing) {
            self.base = base
            self.handler = handler
        }

        func root(for source: CinemaSource) throws -> RemoteDriveFolder { RemoteDriveFolder(url: base) }
        func configuredRoot(for source: CinemaSource) throws -> RemoteDriveFolder { RemoteDriveFolder(url: base) }
        func isReady(for source: CinemaSource) -> Bool { readyBox.withLock { $0 } }

        func listForScan(_ folder: RemoteDriveFolder, source: CinemaSource, options: RemoteDriveScanOptions) async throws -> RemoteDriveScanListing {
            let attempt = counts.withLock { dict -> Int in
                dict[folder.url, default: 0] += 1
                return dict[folder.url, default: 0]
            }
            return try await handler(folder, options, attempt)
        }
    }

    private static func folderEntry(_ parent: URL, _ name: String) -> NetworkShareEntry {
        NetworkShareEntry(url: parent.appendingPathComponent(name, isDirectory: true), name: name, kind: .folder, size: nil, modified: nil)
    }

    private static func videoEntry(_ parent: URL, _ name: String) -> NetworkShareEntry {
        NetworkShareEntry(url: parent.appendingPathComponent(name, isDirectory: false), name: name, kind: .media, size: 10, modified: nil)
    }

    private static func remoteEntry(source: CinemaSource, base: URL, relativePath: String, title: String) -> CinemaEntry {
        let url = CinemaPath.scalarComponents(relativePath).reduce(base) { $0.appendingPathComponent($1, isDirectory: false) }
        let id = CinemaMetadata.key(source.id, url.absoluteString)
        return CinemaEntry(id: id, sourceID: source.id, relativePath: relativePath, title: title, stableURL: url)
    }

    private static func storedRows(in store: CinemaStore) throws -> [String: (path: String, title: String)] {
        let catalog = try store.loadCatalog(persistHistory: false)
        return Dictionary(uniqueKeysWithValues: catalog.entries.map { ($0.id, ($0.relativePath, $0.title)) })
    }

    @Test func reviewPartialEmptyRemoteCommitAdvancesFenceWithoutChangingEntryGenerations() throws {
        let db = try SQLiteDatabase(path: ":memory:")
        defer { db.close() }
        let store = try CinemaStore(database: db, volumeResolver: CinemaVolumeResolver(probe: EmptyVolumes()))
        let base = URL(string: "https://dav.example.com/dav/")!
        let source = CinemaSource(id: "review-fence", kind: .webDAV, name: "DAV", path: base.absoluteString, shareID: "dav")
        let registered = try store.upsertSource(source)
        let retained = Self.remoteEntry(source: source, base: base, relativePath: "Café/Film.mkv", title: "保留")
        let gone = Self.remoteEntry(source: source, base: base, relativePath: "Other/Film.mkv", title: "另一个")
        try store.commit(CinemaScanResult(entries: [retained, gone], missedPaths: []), for: registered)
        let oldA = try store.scanSnapshot(for: registered)
        let oldB = try store.scanSnapshot(for: registered)
        func generations() throws -> [String: String] {
            let rows = try db.query("SELECT id,generation FROM cinema_entry")
            return Dictionary(uniqueKeysWithValues: try rows.map {
                (try #require($0["id"]?.stringValue), try #require($0["generation"]?.stringValue))
            })
        }
        let before = try generations()
        let partial = CinemaScanResult(entries: [],
                                       missedPaths: [.init(components: ["Cafe\u{301}"], isFolder: true, reason: .timedOut)],
                                       sourceIsOnline: false)
        let outcome = try store.commit(partial, for: oldB, requiringUnchangedScan: true)
        #expect(outcome.keptEntries == 1)
        #expect(try generations() == before)
        let current = try store.scanSnapshot(for: registered)
        #expect((current.lastScannedAt ?? .distantPast) > (oldA.lastScannedAt ?? .distantFuture))
        #expect(!current.isOnline)
        #expect(!(try store.scanSnapshotIsCurrent(oldA)))
        #expect(throws: CinemaError.staleSource) {
            _ = try store.commit(CinemaScanResult(entries: [gone], missedPaths: []), for: oldA, requiringUnchangedScan: true)
        }
        #expect(try generations() == before)
        #expect(Set(try Self.storedRows(in: store).keys) == [retained.id, gone.id])
    }

    @Test func reviewMountedRootReplacedAtSamePathDoesNotCommitNewGeneration() async throws {
        let parent = try scratch("mounted-identity")
        defer { try? fm.removeItem(at: parent) }
        let root = parent.appendingPathComponent("Share", isDirectory: true)
        let retired = parent.appendingPathComponent("Retired", isDirectory: true)
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        try marker.write(to: root.appendingPathComponent("old.mkv"))
        let resolver = CinemaVolumeResolver(probe: EmptyVolumes())
        let db = try SQLiteDatabase(path: ":memory:")
        defer { db.close() }
        let store = try CinemaStore(database: db, volumeResolver: resolver)
        let source = CinemaSource(id: "same-mount", kind: .mountedShare, name: "Share", path: root.path)
        let registered = try store.upsertSource(source)
        let old = CinemaEntry(id: "old-share-entry", sourceID: source.id, relativePath: "old.mkv",
                              title: "保留", stableURL: root.appendingPathComponent("old.mkv"))
        try store.commit(CinemaScanResult(entries: [old], missedPaths: []), for: registered)
        let before = try store.scanSnapshot(for: registered)
        let originalIdentity = try CinemaDirectory.Identity(root)
        // The mock substitutes a real temporary directory at the exact same pathname; no actual SMB mount.
        let listing = ScriptedRemote(base: root) { folder, _, _ in
            try FileManager.default.moveItem(at: root, to: retired)
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            try Data().write(to: root.appendingPathComponent("new.mkv"))
            return RemoteDriveScanListing(entries: [Self.videoEntry(folder.url, "new.mkv")])
        }
        let scanner = CinemaScanner(volumeResolver: resolver, remoteListing: listing)
        do {
            let result = try await scanner.scan(before)
            try store.commit(result, for: before, requiringUnchangedScan: true)
            Issue.record("a new mounted root at the same path was mistaken for the old source")
        } catch let error as CinemaScanListingError {
            #expect(error.reason == .vanished)
        }
        #expect(try CinemaDirectory.Identity(root) != originalIdentity)
        #expect(FileManager.default.fileExists(atPath: retired.appendingPathComponent("old.mkv").path))
        #expect(try store.scanSnapshotIsCurrent(before))
        #expect(Set(try Self.storedRows(in: store).keys) == [old.id])
    }

    @Test func reviewCancelledMatchingSnapshotCannotSetSourceOffline() async throws {
        let db = try SQLiteDatabase(path: ":memory:")
        defer { db.close() }
        let store = try CinemaStore(database: db, volumeResolver: CinemaVolumeResolver(probe: EmptyVolumes()))
        let source = CinemaSource(id: "cancel-fence", kind: .webDAV, name: "DAV", path: "https://dav.example.com/dav/", shareID: "dav")
        let snapshot = try store.upsertSource(source)
        let cancelled = Task.detached {
            withUnsafeCurrentTask { $0?.cancel() }
            do {
                try store.setOnline(false, sourceID: source.id, matching: snapshot)
                return false
            } catch is CancellationError {
                return true
            } catch {
                return false
            }
        }
        #expect(await cancelled.value)
        #expect(try store.sources().first?.isOnline == true)
        #expect(try store.scanSnapshotIsCurrent(snapshot))
    }

    @Test func everyReasonPreservesEntriesInAndBelowMissedFolderWhileUpdatingAddingAndPruningElsewhere() async throws {
        let base = URL(string: "https://dav.example.com/dav/")!
        let source = CinemaSource(id: "dav-reasons", kind: .webDAV, name: "DAV", path: base.absoluteString, shareID: "dav")

        for reason in CinemaScanReason.allCases {
            let db = try SQLiteDatabase(path: ":memory:")
            defer { db.close() }
            let store = try CinemaStore(database: db, volumeResolver: CinemaVolumeResolver(probe: EmptyVolumes()))
            try store.upsertSource(source)

            // Seed initial snapshot:
            // - Target/时轨之门.mkv and Target/Deep/星环战记.mkv (will be missed)
            // - Other/晴空物语.mkv (stays and gets updated)
            // - Other/Old.mkv (vanishes in complete listing of Other -> must be deleted)
            let keptDirect = Self.remoteEntry(source: source, base: base, relativePath: "Target/时轨之门.mkv", title: "时轨之门")
            let keptNested = Self.remoteEntry(source: source, base: base, relativePath: "Target/Deep/星环战记.mkv", title: "星环战记")
            let updatedOld = Self.remoteEntry(source: source, base: base, relativePath: "Other/晴空物语.mkv", title: "晴空物语")
            let vanished = Self.remoteEntry(source: source, base: base, relativePath: "Other/Old.mkv", title: "晴空物语")
            try store.commit(CinemaScanResult(entries: [keptDirect, keptNested, updatedOld, vanished], missedPaths: []), for: source)

            var updatedNew = updatedOld
            updatedNew.title = "雾港的回声"
            let added = Self.remoteEntry(source: source, base: base, relativePath: "Other/雾港的回声.mkv", title: "雾港的回声")
            let partial = CinemaScanResult(
                entries: [updatedNew, added],
                missedPaths: [CinemaMissedPath(components: ["Target"], isFolder: true, reason: reason)],
                sourceIsOnline: reason != .signInNeeded && reason != .notRunning
            )
            let outcome = try store.commit(partial, for: source)
            #expect(outcome.keptEntries == 2, "reason \(reason.rawValue)")

            let rows = try Self.storedRows(in: store)
            #expect(rows[keptDirect.id]?.path == "Target/时轨之门.mkv", "direct missed row kept for \(reason.rawValue)")
            #expect(rows[keptNested.id]?.path == "Target/Deep/星环战记.mkv", "nested missed row kept for \(reason.rawValue)")
            #expect(rows[updatedNew.id]?.title == "雾港的回声", "updated row written for \(reason.rawValue)")
            #expect(rows[added.id]?.path == "Other/雾港的回声.mkv", "new row added for \(reason.rawValue)")
            #expect(rows[vanished.id] == nil, "vanished row pruned for \(reason.rawValue)")
            #expect(Set(rows.keys) == [keptDirect.id, keptNested.id, updatedNew.id, added.id], "exact row set for \(reason.rawValue)")
        }
    }

    @Test func nestedRetryEarlyStopParentRemovalPrefixesDuplicatesUnicodeAndRenamedFolder() async throws {
        let base = URL(string: "https://dav.example.com/dav/")!
        let source = CinemaSource(id: "dav-edge", kind: .webDAV, name: "DAV", path: base.absoluteString, shareID: "dav")
        let db = try SQLiteDatabase(path: ":memory:")
        defer { db.close() }
        let store = try CinemaStore(database: db, volumeResolver: CinemaVolumeResolver(probe: EmptyVolumes()))
        try store.upsertSource(source)

        // 1. Nested retry: Slow succeeds on retry -> L1 -> L2Good (updated, old removed) & L2Bad (fails -> rows kept)
        let l2GoodKeep = Self.remoteEntry(source: source, base: base, relativePath: "Slow/L1/L2Good/时轨之门.mkv", title: "时轨之门")
        let l2GoodGone = Self.remoteEntry(source: source, base: base, relativePath: "Slow/L1/L2Good/Gone.mkv", title: "晴空物语")
        let l2BadStay = Self.remoteEntry(source: source, base: base, relativePath: "Slow/L1/L2Bad/星环战记.mkv", title: "星环战记")
        try store.commit(CinemaScanResult(entries: [l2GoodKeep, l2GoodGone, l2BadStay], missedPaths: []), for: source)

        let nestedListing = ScriptedRemote(base: base) { folder, options, attempt in
            switch folder.url.path.trimmingCharacters(in: CharacterSet(charactersIn: "/")) {
            case "dav": return RemoteDriveScanListing(entries: [Self.folderEntry(base, "Slow")])
            case "dav/Slow":
                if attempt == 1 { throw RemoteDriveScanError(reason: .timedOut) }
                #expect(options.isRetry)
                return RemoteDriveScanListing(entries: [Self.folderEntry(folder.url, "L1")])
            case "dav/Slow/L1":
                return RemoteDriveScanListing(entries: [Self.folderEntry(folder.url, "L2Good"), Self.folderEntry(folder.url, "L2Bad")])
            case "dav/Slow/L1/L2Good":
                return RemoteDriveScanListing(entries: [Self.videoEntry(folder.url, "时轨之门.mkv"), Self.videoEntry(folder.url, "雾港的回声.mkv")])
            case "dav/Slow/L1/L2Bad":
                throw RemoteDriveScanError(reason: .forbidden, httpStatus: 403)
            default: return RemoteDriveScanListing(entries: [])
            }
        }
        let nestedScan = try await CinemaScanner(volumeResolver: CinemaVolumeResolver(probe: EmptyVolumes()),
                                                 remoteListing: nestedListing).scan(source)
        try store.commit(nestedScan, for: source)
        let afterNested = try Self.storedRows(in: store)
        #expect(afterNested[l2BadStay.id]?.path == "Slow/L1/L2Bad/星环战记.mkv")
        #expect(afterNested[l2GoodKeep.id]?.path == "Slow/L1/L2Good/时轨之门.mkv")
        #expect(afterNested[l2GoodGone.id] == nil)
        #expect(afterNested.values.contains { $0.path == "Slow/L1/L2Good/雾港的回声.mkv" })

        // 2. Missed folder no longer named by parent in next scan -> NOW its entries are removed!
        let parentClean = CinemaScanResult(entries: [l2GoodKeep], missedPaths: [])
        try store.commit(parentClean, for: source)
        let afterParentDrop = try Self.storedRows(in: store)
        #expect(Set(afterParentDrop.keys) == [l2GoodKeep.id])

        // 3. Films vs Films 2 AND same folder name in two places (A/Shared vs B/Shared)
        let filmsRow = Self.remoteEntry(source: source, base: base, relativePath: "Films/时轨之门.mkv", title: "时轨之门")
        let films2Row = Self.remoteEntry(source: source, base: base, relativePath: "Films 2/星环战记.mkv", title: "星环战记")
        let aShared = Self.remoteEntry(source: source, base: base, relativePath: "A/Shared/晴空物语.mkv", title: "晴空物语")
        let bShared = Self.remoteEntry(source: source, base: base, relativePath: "B/Shared/雾港的回声.mkv", title: "雾港的回声")
        let anchor = Self.remoteEntry(source: source, base: base, relativePath: "Top/时轨之门.mkv", title: "时轨之门")
        try store.commit(CinemaScanResult(entries: [filmsRow, films2Row, aShared, bShared, anchor], missedPaths: []), for: source)
        try store.commit(CinemaScanResult(
            entries: [anchor],
            missedPaths: [
                CinemaMissedPath(components: ["Films"], isFolder: true, reason: .timedOut),
                CinemaMissedPath(components: ["A", "Shared"], isFolder: true, reason: .forbidden)
            ]
        ), for: source)
        let afterPrefix = try Self.storedRows(in: store)
        #expect(Set(afterPrefix.keys) == [anchor.id, filmsRow.id, aShared.id])
        #expect(afterPrefix[films2Row.id] == nil, "Films must not protect Films 2")
        #expect(afterPrefix[bShared.id] == nil, "A/Shared must not protect B/Shared")

        // 4. Composed NFC vs decomposed NFD names, plus combining mark at start of child component
        let nfcName = "Caf\u{00E9}"
        let nfdName = "Cafe\u{0301}"
        let combiningChild = "\u{0301}时轨之门.mkv"
        let nfcEntry = Self.remoteEntry(source: source, base: base, relativePath: "\(nfcName)/时轨之门.mkv", title: "时轨之门")
        let nfdEntry = Self.remoteEntry(source: source, base: base, relativePath: "\(nfdName)/星环战记.mkv", title: "星环战记")
        let combiningEntry = Self.remoteEntry(source: source, base: base, relativePath: "Comb/\(combiningChild)", title: "晴空物语")
        try store.commit(CinemaScanResult(entries: [anchor, nfcEntry, nfdEntry, combiningEntry], missedPaths: []), for: source)
        try store.commit(CinemaScanResult(
            entries: [anchor],
            missedPaths: [
                CinemaMissedPath(components: [nfdName], isFolder: true, reason: .timedOut),
                CinemaMissedPath(components: ["Comb", combiningChild], isFolder: false, reason: .serverBusy)
            ]
        ), for: source)
        let afterUnicode = try Self.storedRows(in: store)
        #expect(Set(afterUnicode.keys) == [anchor.id, nfcEntry.id, nfdEntry.id, combiningEntry.id])

        // 5. Folder missed twice and listed the third time
        let fKeep = Self.remoteEntry(source: source, base: base, relativePath: "Retry/时轨之门.mkv", title: "时轨之门")
        let fGone = Self.remoteEntry(source: source, base: base, relativePath: "Retry/Gone.mkv", title: "星环战记")
        let fNew = Self.remoteEntry(source: source, base: base, relativePath: "Retry/晴空物语.mkv", title: "晴空物语")
        try store.commit(CinemaScanResult(entries: [anchor, fKeep, fGone], missedPaths: []), for: source)
        for _ in 0..<2 {
            try store.commit(CinemaScanResult(entries: [anchor], missedPaths: [CinemaMissedPath(components: ["Retry"], isFolder: true, reason: .timedOut)]), for: source)
            #expect(Set(try Self.storedRows(in: store).keys) == [anchor.id, fKeep.id, fGone.id])
        }
        try store.commit(CinemaScanResult(entries: [anchor, fKeep, fNew], missedPaths: []), for: source)
        #expect(Set(try Self.storedRows(in: store).keys) == [anchor.id, fKeep.id, fNew.id])

        // 6. Accepted case: folder renamed on drive (OldDir -> NewDir) and missed under NewDir loses OldDir entries until next good scan
        let oldDirEntry = Self.remoteEntry(source: source, base: base, relativePath: "OldDir/时轨之门.mkv", title: "时轨之门")
        try store.commit(CinemaScanResult(entries: [anchor, oldDirEntry], missedPaths: []), for: source)
        try store.commit(CinemaScanResult(entries: [anchor], missedPaths: [CinemaMissedPath(components: ["NewDir"], isFolder: true, reason: .timedOut)]), for: source)
        #expect(Set(try Self.storedRows(in: store).keys) == [anchor.id])
        let newDirEntry = Self.remoteEntry(source: source, base: base, relativePath: "NewDir/时轨之门.mkv", title: "时轨之门")
        try store.commit(CinemaScanResult(entries: [anchor, newDirEntry], missedPaths: []), for: source)
        #expect(Set(try Self.storedRows(in: store).keys) == [anchor.id, newDirEntry.id])

        // 7. Refused 207 single file protects only that file while vanished sibling in same folder is removed
        let refusedFile = Self.remoteEntry(source: source, base: base, relativePath: "Mix/时轨之门.mkv", title: "时轨之门")
        let vanishedSibling = Self.remoteEntry(source: source, base: base, relativePath: "Mix/Gone.mkv", title: "星环战记")
        try store.commit(CinemaScanResult(entries: [anchor, refusedFile, vanishedSibling], missedPaths: []), for: source)
        try store.commit(CinemaScanResult(
            entries: [anchor],
            missedPaths: [CinemaMissedPath(components: ["Mix", "时轨之门.mkv"], isFolder: false, reason: .serverBusy, httpStatus: 500)]
        ), for: source)
        #expect(Set(try Self.storedRows(in: store).keys) == [anchor.id, refusedFile.id])

        // 8. Early stop during second tries protects both retried-failed and remaining unretried folders
        let s1 = Self.remoteEntry(source: source, base: base, relativePath: "Slow1/时轨之门.mkv", title: "时轨之门")
        let s2 = Self.remoteEntry(source: source, base: base, relativePath: "Slow2/星环战记.mkv", title: "星环战记")
        let s3 = Self.remoteEntry(source: source, base: base, relativePath: "Slow3/晴空物语.mkv", title: "晴空物语")
        let s4 = Self.remoteEntry(source: source, base: base, relativePath: "Slow4/雾港的回声.mkv", title: "雾港的回声")
        try store.commit(CinemaScanResult(entries: [anchor, s1, s2, s3, s4], missedPaths: []), for: source)
        let retryStopListing = ScriptedRemote(base: base) { folder, _, _ in
            switch folder.url.path.trimmingCharacters(in: CharacterSet(charactersIn: "/")) {
            case "dav":
                return RemoteDriveScanListing(entries: [
                    Self.folderEntry(base, "Top"),
                    Self.folderEntry(base, "Ok4"), Self.folderEntry(base, "Slow4"),
                    Self.folderEntry(base, "Ok3"), Self.folderEntry(base, "Slow3"),
                    Self.folderEntry(base, "Ok2"), Self.folderEntry(base, "Slow2"),
                    Self.folderEntry(base, "Ok1"), Self.folderEntry(base, "Slow1")
                ])
            case "dav/Top":
                return RemoteDriveScanListing(entries: [Self.videoEntry(folder.url, "时轨之门.mkv")])
            case let p where p.hasPrefix("dav/Ok"):
                return RemoteDriveScanListing(entries: [])
            default:
                throw RemoteDriveScanError(reason: .timedOut)
            }
        }
        let earlyRetryScan = try await CinemaScanner(volumeResolver: CinemaVolumeResolver(probe: EmptyVolumes()),
                                                     remoteListing: retryStopListing).scan(source)
        try store.commit(earlyRetryScan, for: source)
        #expect(Set(try Self.storedRows(in: store).keys) == [anchor.id, s1.id, s2.id, s3.id, s4.id])
    }

    @Test func emptyMissedPathCorruptedRowAndNothingFoundWithMissedPathsBehaveAsSpecified() throws {
        let root = try scratch("special")
        defer { try? fm.removeItem(at: root) }
        let db = try SQLiteDatabase(path: ":memory:")
        defer { db.close() }
        let store = try CinemaStore(database: db, volumeResolver: CinemaVolumeResolver(probe: EmptyVolumes()))

        // Local folder: nothing found + missed subfolder removes deleted top-level film, keeps missed subfolder entry
        let local = CinemaSource(id: "loc", kind: .localFolder, name: "时轨之门", path: root.path)
        try store.upsertSource(local)
        let topFilm = CinemaEntry(id: "top-1", sourceID: local.id, relativePath: "时轨之门.mkv", title: "时轨之门",
                                  stableURL: root.appendingPathComponent("时轨之门.mkv"))
        let subFilm = CinemaEntry(id: "sub-1", sourceID: local.id, relativePath: "Locked/星环战记.mkv", title: "星环战记",
                                  stableURL: root.appendingPathComponent("Locked/星环战记.mkv"))
        try store.commit(CinemaScanResult(entries: [topFilm, subFilm], missedPaths: []), for: local)

        // Empty missed path is an error, never "keep all"
        #expect(throws: CinemaError.invalidEntry) {
            try store.commit(CinemaScanResult(entries: [], missedPaths: [CinemaMissedPath(components: [], isFolder: true, reason: .timedOut)]), for: local)
        }
        #expect(Set(try Self.storedRows(in: store).keys) == [topFilm.id, subFilm.id])

        // Corrupted stale row is removed cleanly during partial commit without failing the transaction
        try db.run("INSERT INTO cinema_entry(id,source_id,manual,added_at,generation,payload) VALUES('corrupt',?,0,1,'old',?)",
                   [.text(local.id), .blob(Data("not-json".utf8))])
        let localOutcome = try store.commit(CinemaScanResult(entries: [], missedPaths: [CinemaMissedPath(components: ["Locked"], isFolder: true, reason: .forbidden)]), for: local)
        #expect(localOutcome.keptEntries == 1)
        #expect(try db.scalarInt("SELECT count(*) FROM cinema_entry WHERE id='corrupt'") == 0)
        #expect(Set(try Self.storedRows(in: store).keys) == [subFilm.id])

        // Remote source: nothing found + missed paths writes nothing and removes nothing
        let base = URL(string: "https://dav.example.com/dav/")!
        let remote = CinemaSource(id: "rem", kind: .webDAV, name: "DAV", path: base.absoluteString, shareID: "dav")
        try store.upsertSource(remote)
        let rTop = Self.remoteEntry(source: remote, base: base, relativePath: "时轨之门.mkv", title: "时轨之门")
        let rSub = Self.remoteEntry(source: remote, base: base, relativePath: "Locked/星环战记.mkv", title: "星环战记")
        try store.commit(CinemaScanResult(entries: [rTop, rSub], missedPaths: []), for: remote)
        let remoteOutcome = try store.commit(CinemaScanResult(
            entries: [],
            missedPaths: [CinemaMissedPath(components: ["Locked"], isFolder: true, reason: .timedOut)],
            sourceIsOnline: false
        ), for: remote)
        #expect(remoteOutcome.keptEntries == 1)
        let remoteRows = try store.loadCatalog(persistHistory: false).entries.filter { $0.sourceID == remote.id }
        #expect(Set(remoteRows.map(\.id)) == [rTop.id, rSub.id])
        let storedRemote = try #require(try store.sources().first { $0.id == remote.id })
        #expect(!storedRemote.isOnline)
    }

    @Test func manualEntriesExclusionsFavoritesMarksAndProgressSurvivePartialScan() throws {
        let root = try scratch("curation")
        defer { try? fm.removeItem(at: root) }
        let db = try SQLiteDatabase(path: root.appendingPathComponent("lib.sqlite").path)
        defer { db.close() }
        try db.execute(MediaLibrary.baseSchema)
        try db.execute(MediaLibrary.v2Schema)
        let store = try CinemaStore(database: db, volumeResolver: CinemaVolumeResolver(probe: EmptyVolumes()))
        let source = CinemaSource(id: "loc-cur", kind: .localFolder, name: "时轨之门", path: root.path)
        try store.upsertSource(source)

        let keptVisible = CinemaEntry(id: "vis", sourceID: source.id, relativePath: "Missed/时轨之门.mkv", title: "时轨之门",
                                      stableURL: root.appendingPathComponent("Missed/时轨之门.mkv"))
        let keptHidden = CinemaEntry(id: "hid", sourceID: source.id, relativePath: "Missed/星环战记.mkv", title: "星环战记",
                                     stableURL: root.appendingPathComponent("Missed/星环战记.mkv"))
        let otherStay = CinemaEntry(id: "oth", sourceID: source.id, relativePath: "Good/晴空物语.mkv", title: "晴空物语",
                                    stableURL: root.appendingPathComponent("Good/晴空物语.mkv"))
        let manualFile = CinemaEntry(id: "man-file", sourceID: source.id, relativePath: "Manual/雾港的回声.mkv", title: "雾港的回声",
                                     stableURL: root.appendingPathComponent("Manual/雾港的回声.mkv"))
        let manualVOD = CinemaEntry.vod(CinemaVODSnapshot(titleKey: "vod-1", title: "时轨之门"))
        try store.commit(CinemaScanResult(entries: [keptVisible, keptHidden, otherStay], missedPaths: []), for: source)
        try store.addManualEntry(manualFile)
        try store.addManualEntry(manualVOD)
        try store.exclude(entryID: keptHidden.id)
        try db.run("INSERT INTO media(path,title,duration,resume_position,last_played) VALUES(?, '时轨之门', 120, 45, 1700000000)",
                   [.text(keptVisible.stableURL!.path)])
        let mediaID = db.lastInsertRowID
        try db.run("INSERT INTO favorites(media_id) VALUES(?)", [.integer(mediaID)])
        let initialTitle = try #require(CinemaCatalogBuilder.build(try store.loadCatalog(persistHistory: true)).allTitles.first {
            $0.entries.contains { $0.id == keptVisible.id }
        })
        try store.setPreference(CinemaTitlePreference(titleID: initialTitle.id, isPinned: true, category: .documentary, tags: ["收藏"]))

        let outcome = try store.commit(CinemaScanResult(
            entries: [otherStay],
            missedPaths: [CinemaMissedPath(components: ["Missed"], isFolder: true, reason: .forbidden)]
        ), for: source)
        // keptEntries counts visible (not excluded), not manual, not found now, inside a missed path -> only keptVisible!
        #expect(outcome.keptEntries == 1)

        let after = try store.loadCatalog(persistHistory: true)
        #expect(Set(after.entries.map(\.id)) == [keptVisible.id, otherStay.id, manualFile.id, manualVOD.id])
        #expect(after.excludedIDs.contains(keptHidden.id))
        let hydrated = try #require(after.entries.first { $0.id == keptVisible.id })
        #expect(hydrated.isFavorite && hydrated.resumePosition == 45 && hydrated.watchProgress == 0.375)
        let pref = try #require(try store.preference(forTitleID: initialTitle.id))
        #expect(pref.isPinned && pref.category == .documentary && pref.tags == ["收藏"])
        // Hidden entry still exists in cinema_entry and returns if restored!
        try store.restore(entryID: keptHidden.id)
        #expect(try store.loadCatalog(persistHistory: true).entries.contains { $0.id == keptHidden.id })
    }

    @Test func onlineFlagCancellationAndReplacedSourceAreEnforced() throws {
        let base = URL(string: "https://dav.example.com/dav/")!
        let db = try SQLiteDatabase(path: ":memory:")
        defer { db.close() }
        let store = try CinemaStore(database: db, volumeResolver: CinemaVolumeResolver(probe: EmptyVolumes()))
        let source = try store.upsertSource(CinemaSource(id: "dav-online", kind: .webDAV, name: "DAV", path: base.absoluteString, shareID: "dav"))
        let a = Self.remoteEntry(source: source, base: base, relativePath: "A/时轨之门.mkv", title: "时轨之门")
        let b = Self.remoteEntry(source: source, base: base, relativePath: "B/星环战记.mkv", title: "星环战记")
        try store.commit(CinemaScanResult(entries: [a, b], missedPaths: []), for: source)

        // Early stop with sourceIsOnline == false marks source offline while keeping B
        let snap1 = try store.scanSnapshot(for: source)
        try store.commit(CinemaScanResult(entries: [a], missedPaths: [CinemaMissedPath(components: ["B"], isFolder: true, reason: .signInNeeded)], sourceIsOnline: false),
                         for: snap1, requiringUnchangedScan: true)
        #expect(try store.sources().first?.isOnline == false)
        #expect(Set(try Self.storedRows(in: store).keys) == [a.id, b.id])

        // Replaced source rejects stale commit with nothing written
        let snap2 = try store.scanSnapshot(for: source)
        try store.removeSource(id: source.id)
        _ = try store.upsertSource(CinemaSource(id: "dav-online", kind: .webDAV, name: "DAV", path: base.absoluteString, shareID: "dav"))
        #expect(throws: CinemaError.staleSource) {
            try store.commit(CinemaScanResult(entries: [a], missedPaths: []), for: snap2, requiringUnchangedScan: true)
        }
        #expect(try Self.storedRows(in: store).isEmpty)
    }

    @MainActor
    @Test func cliPartialScanPreservesUnreadableSubfolderRowsAndReturnsPartialExitCode() async throws {
        let root = try scratch("cli")
        let media = root.appendingPathComponent("Media", isDirectory: true)
        let good = media.appendingPathComponent("Good", isDirectory: true)
        let locked = media.appendingPathComponent("Locked", isDirectory: true)
        try fm.createDirectory(at: good, withIntermediateDirectories: true)
        try fm.createDirectory(at: locked, withIntermediateDirectories: true)
        let goodStay = good.appendingPathComponent("时轨之门.mkv")
        let goodGone = good.appendingPathComponent("Old.mkv")
        let lockedFile = locked.appendingPathComponent("星环战记.mkv")
        try marker.write(to: goodStay)
        try marker.write(to: goodGone)
        try marker.write(to: lockedFile)
        defer {
            _ = locked.path.withCString { Darwin.chmod($0, 0o700) }
            try? fm.removeItem(at: root)
        }
        let dbURL = root.appendingPathComponent("cinema.sqlite")
        let resolver = CinemaVolumeResolver(probe: EmptyVolumes())

        let initial = try await CinemaCommand.execute(["add-folder", "--db", dbURL.path, "--path", media.path, "--name", "时轨之门"], resolver: resolver)
        #expect(initial.exitCode == 0)
        #expect(initial.output["scannedEntries"] as? Int == 3)

        // Make Locked unreadable, remove Good/Old.mkv, add Good/晴空物语.mkv
        #expect(locked.path.withCString { Darwin.chmod($0, 0o000) } == 0)
        try fm.removeItem(at: goodGone)
        try marker.write(to: good.appendingPathComponent("晴空物语.mkv"))

        let partial = try await CinemaCommand.execute(["scan", "--db", dbURL.path], resolver: resolver)
        #expect(partial.exitCode == CinemaCommand.partialScanExitCode)
        #expect(partial.output["partial"] as? Bool == true)
        let reasons = try #require(partial.output["reasons"] as? [String: Int])
        #expect(reasons[CinemaScanReason.forbidden.rawValue] == 1)
        let jsonBytes = try JSONSerialization.data(withJSONObject: partial.output, options: [.withoutEscapingSlashes])
        #expect(jsonBytes.range(of: Data(root.path.utf8)) == nil)

        let store = try CinemaStore(path: dbURL.path, volumeResolver: resolver)
        let paths = Set(try Self.storedRows(in: store).values.map(\.path))
        #expect(paths == ["Good/时轨之门.mkv", "Good/晴空物语.mkv", "Locked/星环战记.mkv"])
    }

    // MARK: Randomized model test (300 rounds, fixed seed)

    private struct ModelAttempt: Equatable, Sendable {
        let path: [String]
        let retry: Bool
    }

    private struct SeededPRNG {
        private var state: UInt64
        init(seed: UInt64) { self.state = seed == 0 ? 0x9E37_79B9_7F4A_7C15 : seed }
        mutating func next() -> UInt64 {
            state &+= 0x9E37_79B9_7F4A_7C15
            var z = state
            z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
            z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
            return z ^ (z >> 31)
        }
        mutating func int(in range: Range<Int>) -> Int {
            range.lowerBound + Int(next() % UInt64(range.count))
        }
        mutating func chance(_ percent: Int) -> Bool { int(in: 0..<100) < percent }
    }

    @Test func randomTreeWithRandomFailuresMatchesSimpleModelAcross300Rounds() async throws {
        let seed: UInt64 = ProcessInfo.processInfo.environment["FLAYER_SCAN_MODEL_SEED"].flatMap(UInt64.init) ?? 0x5CA1_2026_080
        var rng = SeededPRNG(seed: seed)
        let base = URL(string: "https://dav.example.com/dav/")!
        let source = CinemaSource(id: "dav-model", kind: .webDAV, name: "DAV", path: base.absoluteString, shareID: "dav")
        let db = try SQLiteDatabase(path: ":memory:")
        defer { db.close() }
        let store = try CinemaStore(database: db, volumeResolver: CinemaVolumeResolver(probe: EmptyVolumes()))
        try store.upsertSource(source)

        // Candidate folders covering nesting, sibling prefixes ("Films" vs "Films 2"), shared names, NFC/NFD
        let folderPool: [[String]] = [
            ["Films"], ["Films 2"], ["Films", "Sub"], ["Films", "Shared"],
            ["Series"], ["Series", "Shared"], ["Series", "S1"], ["Series", "S1", "Special"],
            ["Caf\u{00E9}"], ["Extra"]
        ]
        let sampleFiles = ["时轨之门.mkv", "星环战记.mkv", "晴空物语.mkv", "雾港的回声.mkv"]
        let failureReasons: [RemoteDriveScanReason] = [.forbidden, .timedOut, .unreachable, .serverBusy, .unreadable, .tooLarge, .vanished, .signInNeeded, .notRunning]

        // Ground truth server state: which folders exist and what files sit in each folder (including root [])
        var serverFolders = Set<[String]>(folderPool)
        var serverFiles: [[String]: Set<String>] = [:]
        serverFiles[[]] = ["时轨之门.mkv"]
        for folder in folderPool {
            serverFiles[folder] = [sampleFiles[rng.int(in: 0..<sampleFiles.count)]]
        }

        // Independent plain path helpers (never calling CinemaPath.scalarComponents or CinemaPath.matchesMissedPath)
        func plainSplit(_ relativePath: String) -> [String] {
            relativePath.unicodeScalars.split(separator: "/", omittingEmptySubsequences: false).map {
                String(String.UnicodeScalarView($0))
            }
        }
        func plainMatchesPrefix(_ entry: [String], _ prefix: [String]) -> Bool {
            guard !prefix.isEmpty, entry.count >= prefix.count else { return false }
            return zip(entry, prefix).allSatisfy {
                $0.precomposedStringWithCanonicalMapping == $1.precomposedStringWithCanonicalMapping
            }
        }
        func expectedEntryID(relativePath: String) -> String {
            let comps = plainSplit(relativePath)
            let url = comps.reduce(base) { $0.appendingPathComponent($1, isDirectory: false) }
            return CinemaMetadata.key(source.id, url.absoluteString)
        }

        let nonEarlyReasons: [RemoteDriveScanReason] = [.forbidden, .vanished, .unreadable, .tooLarge, .other]
        // Reference model: currently stored rows [id: relativePath], computed purely from generated tree + failures
        var modelRows: [String: String] = [:]

        for round in 0..<300 {
            // Mutate server tree between rounds
            if round > 0 {
                for folder in folderPool {
                    if rng.chance(15) {
                        if serverFolders.contains(folder) {
                            serverFolders = serverFolders.filter { !($0.count >= folder.count && Array($0.prefix(folder.count)) == folder) }
                            for key in Array(serverFiles.keys) where key.count >= folder.count && Array(key.prefix(folder.count)) == folder {
                                serverFiles.removeValue(forKey: key)
                            }
                        } else {
                            var prefix: [String] = []
                            for comp in folder {
                                prefix.append(comp)
                                serverFolders.insert(prefix)
                            }
                            serverFiles[folder] = [sampleFiles[rng.int(in: 0..<sampleFiles.count)]]
                        }
                    } else if serverFolders.contains(folder) {
                        var files = serverFiles[folder] ?? []
                        let picked = sampleFiles[rng.int(in: 0..<sampleFiles.count)]
                        if rng.chance(40) { files.insert(picked) }
                        if rng.chance(30) { files.remove(picked) }
                        serverFiles[folder] = files
                    }
                }
                if rng.chance(85) { serverFiles[[]] = ["时轨之门.mkv"] } else { serverFiles[[]] = [] }
            }

            // Early-stop fixtures also exercise 429 and 503, sign-in, offline helper and transient streaks.
            let allowEarlyStop = round > 0 && rng.chance(30)
            var folderFailures: [[String]: (first: RemoteDriveScanReason, status: Int?, retrySucceeds: Bool)] = [:]
            var refusedFileInFolder: [[String]: (name: String, reason: RemoteDriveScanReason)] = [:]
            if round > 0 {
                var timeoutsAssigned = 0
                for folder in serverFolders.sorted(by: { $0.lexicographicallyPrecedes($1) }) where rng.chance(30) {
                    if allowEarlyStop {
                        let reason = failureReasons[rng.int(in: 0..<failureReasons.count)]
                        let status: Int? = reason == .serverBusy ? (rng.chance(50) ? 429 : 503) : nil
                        folderFailures[folder] = (reason, status, reason == .timedOut && rng.chance(50))
                    } else {
                        let useTimeout = timeoutsAssigned < 2 && rng.chance(25)
                        let reason: RemoteDriveScanReason = useTimeout
                            ? .timedOut
                            : nonEarlyReasons[rng.int(in: 0..<nonEarlyReasons.count)]
                        if useTimeout { timeoutsAssigned += 1 }
                        folderFailures[folder] = (reason, nil, reason == .timedOut && rng.chance(50))
                    }
                }
                for folder in serverFolders.sorted(by: { $0.lexicographicallyPrecedes($1) }) where folderFailures[folder] == nil && rng.chance(12) {
                    if let victim = serverFiles[folder]?.sorted().first {
                        refusedFileInFolder[folder] = (victim, .serverBusy)
                    }
                }
            }
            let useNFD = rng.chance(35)
            let snapshotFolders = serverFolders
            let snapshotFiles = serverFiles
            let snapshotFailures = folderFailures
            let snapshotRefused = refusedFileInFolder
            let serverRequests = OSAllocatedUnfairLock(initialState: [ModelAttempt]())

            let listing = ScriptedRemote(base: base) { folder, options, _ in
                let rawRel = folder.url.path.replacingOccurrences(of: base.path, with: "").trimmingCharacters(in: CharacterSet(charactersIn: "/"))
                let relComponents = rawRel.isEmpty ? [] : plainSplit(rawRel)
                let canonical = relComponents.map { $0 == "Cafe\u{0301}" ? "Caf\u{00E9}" : $0 }
                serverRequests.withLock { $0.append(ModelAttempt(path: canonical, retry: options.isRetry)) }
                if let failure = snapshotFailures[canonical] {
                    if !(options.isRetry && failure.retrySucceeds) {
                        throw RemoteDriveScanError(reason: failure.first, httpStatus: failure.status)
                    }
                }
                var entries: [NetworkShareEntry] = []
                var refused: [RemoteDriveRefusedChild] = []
                let childFolders = snapshotFolders.filter { $0.count == canonical.count + 1 && Array($0.prefix(canonical.count)) == canonical }
                    .sorted { $0.lexicographicallyPrecedes($1) }
                for child in childFolders {
                    let rawName = child.last!
                    let name = (useNFD && rawName == "Caf\u{00E9}") ? "Cafe\u{0301}" : rawName
                    entries.append(Self.folderEntry(folder.url, name))
                }
                let refusedSpec = snapshotRefused[canonical]
                for file in (snapshotFiles[canonical] ?? []).sorted() {
                    if let refusedSpec, refusedSpec.name == file {
                        refused.append(RemoteDriveRefusedChild(name: file, isFolder: false, reason: refusedSpec.reason, httpStatus: 500))
                    } else {
                        entries.append(Self.videoEntry(folder.url, file))
                    }
                }
                return RemoteDriveScanListing(entries: entries, refusedChildren: refused)
            }

            let scanResult = try await CinemaScanner(volumeResolver: CinemaVolumeResolver(probe: EmptyVolumes()),
                                                     remoteListing: listing).scan(source)

            // The oracle consumes only the generated server tree and fault schedule. A premature stop
            // must disagree even when the database happened to contain no film in the skipped folder.
            var stack: [[String]] = [[]]
            var retryQueue: [[String]] = []
            var expectedRequests: [ModelAttempt] = []
            var expectedListed = Set<[String]>()
            var firstStreak = 0, retryStreak = 0
            while !stack.isEmpty || !retryQueue.isEmpty {
                let retry = stack.isEmpty
                let path = retry ? retryQueue.removeFirst() : stack.removeLast()
                expectedRequests.append(ModelAttempt(path: path, retry: retry))
                if let f = snapshotFailures[path], !(retry && f.retrySucceeds) {
                    if f.first == .signInNeeded || f.first == .notRunning || f.status == 429 { break }
                    let transient = f.first == .unreachable || f.first == .timedOut || f.status == 503
                    if retry {
                        retryStreak = transient ? retryStreak + 1 : 0
                        if retryStreak == 3 { break }
                    } else {
                        firstStreak = transient ? firstStreak + 1 : 0
                        if firstStreak == 3 { break }
                        if f.first == .timedOut { retryQueue.append(path) }
                    }
                } else {
                    expectedListed.insert(path)
                    if retry { retryStreak = 0 }
                    // A successful retry discovers fresh folders that start a new first pass.
                    firstStreak = 0
                    let children = snapshotFolders.filter {
                        $0.count == path.count + 1 && Array($0.dropLast()) == path
                    }.sorted { $0.lexicographicallyPrecedes($1) }
                    stack.append(contentsOf: children)
                }
            }
            let actualRequests = serverRequests.withLock { $0 }
            #expect(actualRequests == expectedRequests, "request order or stop mismatch, seed=\(seed) round=\(round)")

            // Compute expected missed paths & found rows purely from (snapshotFolders, snapshotFiles, expectedListed, snapshotRefused)
            var expectedMissedPrefixes: [[String]] = []
            for folder in snapshotFolders {
                let parent = Array(folder.dropLast())
                if expectedListed.contains(parent) && !expectedListed.contains(folder) {
                    expectedMissedPrefixes.append(folder)
                }
            }
            for (folder, refused) in snapshotRefused where expectedListed.contains(folder) {
                expectedMissedPrefixes.append(folder + [refused.name])
            }

            var expectedFound: [String: String] = [:] // id -> relativePath
            for folder in expectedListed {
                let refusedName = snapshotRefused[folder]?.name
                let displayFolder = folder.map { (useNFD && $0 == "Caf\u{00E9}") ? "Cafe\u{0301}" : $0 }
                for file in snapshotFiles[folder] ?? [] where file != refusedName {
                    let relPath = (displayFolder + [file]).joined(separator: "/")
                    expectedFound[expectedEntryID(relativePath: relPath)] = relPath
                }
            }

            if expectedFound.isEmpty && expectedMissedPrefixes.isEmpty {
                #expect(throws: CinemaError.emptyScan, "seed=\(seed) round=\(round)") {
                    try store.commit(scanResult, for: source)
                }
            } else {
                try store.commit(scanResult, for: source)
                if !(expectedFound.isEmpty && !expectedMissedPrefixes.isEmpty) {
                    var nextModel: [String: String] = [:]
                    for (id, relPath) in modelRows {
                        let comps = plainSplit(relPath)
                        if expectedMissedPrefixes.contains(where: { plainMatchesPrefix(comps, $0) }) {
                            nextModel[id] = relPath
                        }
                    }
                    for (id, relPath) in expectedFound {
                        nextModel[id] = relPath
                    }
                    modelRows = nextModel
                }
            }

            let actualRows = try Self.storedRows(in: store).mapValues(\.path)
            #expect(actualRows == modelRows, "Independent model mismatch at seed=\(seed) round=\(round)")
        }
    }
}
