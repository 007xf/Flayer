import Foundation
import Testing
@testable import Flayer

@MainActor
@Suite("Playback open is one durable transaction", .serialized)
struct PlaybackOpenTransactionTests {
    private func withLibrary(_ body: (MediaLibrary, SQLiteDatabase, URL) throws -> Void) throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("flayer-open-atomic-\(UUID())", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let library = MediaLibrary(databaseURL: root.appendingPathComponent("library.sqlite"))
        defer { library.close() }
        try body(library, #require(library.database), root)
    }

    @Test func historyInsertFailureRollsBackCountAndNewMediaUntilAnActualSuccessfulRetry() throws {
        try withLibrary { library, db, _ in
            // Network-shaped identities avoid the local-file metadata worker. No network I/O is involved.
            let first = MediaSource(url: URL(string: "https://example.invalid/first.mp4")!)
            let fresh = MediaSource(url: URL(string: "https://example.invalid/fresh.mp4")!)
            library.notePlaybackOpened(source: first, resumeSource: first)
            let record = try #require(library.item(for: first.url))
            let oldDate = try #require(record.lastPlayed)
            let firstRefresh = library.statisticsRefreshCount
            #expect(record.playCount == 1)
            try db.execute("CREATE TEMP TRIGGER deny_history BEFORE INSERT ON history BEGIN SELECT RAISE(ABORT,'blocked history insert'); END;")

            library.notePlaybackOpened(source: first, resumeSource: first)
            library.notePlaybackOpened(source: fresh, resumeSource: fresh)
            #expect(library.lastError?.contains("blocked history insert") == true)
            #expect(library.statisticsRefreshCount == firstRefresh)
            #expect(library.history.count == 1 && library.statistics.totalPlayCount == 1)
            let check = MediaLibrary(databaseURL: library.databaseURL)
            defer { check.close() }
            #expect(check.item(for: first.url)?.playCount == 1)
            #expect(check.item(for: first.url)?.lastPlayed == oldDate)
            #expect(check.item(for: fresh.url) == nil)
            #expect(check.historyEntries().map(\.mediaID) == [record.id])

            try db.execute("DROP TRIGGER deny_history")
            library.notePlaybackOpened(source: first, resumeSource: first)
            #expect(check.item(for: first.url)?.playCount == 2)
            #expect(check.historyEntries().map(\.mediaID) == [record.id, record.id])
            #expect(library.statistics.totalPlayCount == 2)
            #expect(library.statisticsRefreshCount == firstRefresh + 1)
            #expect(check.database?.userVersion == 3)
        }
    }

    @Test func failedPruneRollsBackBothWritesAndKeepsAllPriorRows() throws {
        try withLibrary { library, db, _ in
            let incoming = MediaSource(url: URL(string: "https://example.invalid/next.mp4")!)
            try db.execute("""
                WITH RECURSIVE n(x) AS (SELECT 1 UNION ALL SELECT x+1 FROM n WHERE x<1000)
                INSERT INTO history(path,title,played_at) SELECT 'old-'||x,'old',x FROM n;
                CREATE TEMP TRIGGER deny_prune BEFORE DELETE ON history
                BEGIN SELECT RAISE(ABORT,'blocked history trim'); END;
                """)
            let before = library.statisticsRefreshCount
            library.notePlaybackOpened(source: incoming, resumeSource: incoming)
            #expect(library.lastError?.contains("blocked history trim") == true)
            let check = MediaLibrary(databaseURL: library.databaseURL)
            defer { check.close() }
            let reader = try #require(check.database)
            #expect(check.item(for: incoming.url) == nil)
            #expect(try reader.scalarInt("SELECT COUNT(*) FROM history") == 1000)
            #expect(try reader.scalarInt("SELECT MIN(id) FROM history") == 1)
            #expect(library.statisticsRefreshCount == before)
            try db.execute("DROP TRIGGER deny_prune")
            library.notePlaybackOpened(source: incoming, resumeSource: incoming)
            #expect(try reader.scalarInt("SELECT COUNT(*) FROM history") == 1000)
            #expect(try reader.scalarInt("SELECT MIN(id) FROM history") == 2)
            #expect(check.historyEntries(limit: 1).first?.url == incoming.url)
            #expect(check.item(for: incoming.url)?.playCount == 1)
        }
    }

    @Test func failedCommitIsRolledBackBeforePublishingOrLaunchingLocalProbe() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("flayer-open-commit-\(UUID())", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let library = MediaLibrary(databaseURL: root.appendingPathComponent("library.sqlite"))
        defer { library.close() }
        let db = try #require(library.database)
        let media = MediaSource(url: root.appendingPathComponent("sample.mp4"))
        try Data([1, 2, 3]).write(to: media.url)
        var probes = 0
        library.metadataProbe = { _ in probes += 1; return (MediaMetadata(), 0, 0) }
        try db.execute("""
            CREATE TABLE open_parent(id INTEGER PRIMARY KEY);
            CREATE TABLE open_child(parentID INTEGER REFERENCES open_parent(id) DEFERRABLE INITIALLY DEFERRED);
            CREATE TRIGGER defer_failure AFTER INSERT ON history BEGIN INSERT INTO open_child VALUES(42); END;
            """)
        let before = library.statisticsRefreshCount
        library.noteOpened(source: media)
        await library.waitForPendingPlaybackMetadataProbes()
        #expect(library.lastError != nil && library.statisticsRefreshCount == before && probes == 0)
        #expect(library.item(for: media.url) == nil)
        #expect(try db.scalarInt("SELECT COUNT(*) FROM history") == 0)
        #expect(try db.scalarInt("SELECT COUNT(*) FROM open_child") == 0)
        try db.execute("DROP TRIGGER defer_failure")
        library.noteOpened(source: media)
        await library.waitForPendingPlaybackMetadataProbes()
        #expect(library.item(for: media.url)?.playCount == 1)
        #expect(library.historyEntries().count == 1 && probes == 1)
    }
}
