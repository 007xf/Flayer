import Foundation
import Testing
@testable import Flayer

/// The library database at schema version 2 (what the released code writes) must open with the current code,
/// keep every row, and gain the version 3 tables.
@MainActor
@Suite("Library schema migration")
struct LibraryMigrationTests {
    /// Builds a version 2 database with the very statements the version 2 code ran (`baseSchema` and
    /// `v2Schema` are unchanged), and rows written the way `noteOpened`, favorites, playlists, subtitles and
    /// bookmarks write them.
    private func makeVersion2Database(at url: URL) throws -> [String: [[String: SQLiteValue]]] {
        let db = try SQLiteDatabase(path: url.path)
        try db.execute(MediaLibrary.baseSchema)
        try db.execute(MediaLibrary.v2Schema)
        db.userVersion = 2
        let now = 1_700_000_000.0
        try db.run("INSERT INTO folders (id, path, recursive, date_added, item_count) VALUES (1, '/media/films', 1, ?, 2)", [.real(now)])
        try db.run("""
            INSERT INTO media (id, path, title, kind, container, duration, width, height, video_codec, audio_codec, file_size, artist, album,
                               date_added, date_modified, last_played, play_count, resume_position, watched, rating, thumbnail_path, folder_id)
            VALUES (1, '/media/films/Silent Harbor (2014).mkv', 'Silent Harbor (2014)', 'file', 'mkv', 6120.5, 1920, 1080, 'hevc', 'aac', 123456789, '', '',
                    ?, ?, ?, 3, 1500.25, 0, 4, NULL, 1)
            """, [.real(now), .real(now - 100), .real(now + 5000)])
        try db.run("""
            INSERT INTO media (id, path, title, kind, container, date_added, last_played, play_count, resume_position, watched)
            VALUES (2, '/media/Night Shift S01E05.mp4', 'Night Shift S01E05', 'file', 'mp4', ?, ?, 1, 0, 1)
            """, [.real(now), .real(now + 100)])
        try db.run("INSERT INTO media (id, path, title, kind, container, date_added) VALUES (3, 'https://live.example.test/room/42', '42', 'url', '', ?)", [.real(now)])
        try db.run("INSERT INTO history (id, media_id, path, title, played_at, position) VALUES (1, 1, '/media/films/Silent Harbor (2014).mkv', 'Silent Harbor (2014)', ?, 0)", [.real(now + 5000)])
        try db.run("INSERT INTO favorites (media_id, date_added, note) VALUES (2, ?, 'keep')", [.real(now)])
        try db.run("INSERT INTO playlists (id, name, path, format, date_added, date_modified) VALUES (1, 'Evening', '', 'm3u8', ?, ?)", [.real(now), .real(now)])
        try db.run("INSERT INTO playlist_items (playlist_id, position, path, title, duration, kind) VALUES (1, 0, '/media/films/Silent Harbor (2014).mkv', 'Silent Harbor', 0, 'file')")
        try db.run("INSERT INTO subtitles (media_id, path, language, format, date_added, auto_loaded) VALUES (1, '/media/films/Silent Harbor (2014).srt', 'en', 'srt', ?, 1)", [.real(now)])
        try db.run("INSERT INTO bookmarks (media_id, path, time, title, date_added) VALUES (1, '/media/films/Silent Harbor (2014).mkv', 61.5, 'scene', ?)", [.real(now)])
        try db.run("INSERT INTO settings (key, value) VALUES ('example', 'value')")
        var snapshot: [String: [[String: SQLiteValue]]] = [:]
        for table in ["folders", "media", "history", "favorites", "playlists", "playlist_items", "subtitles", "bookmarks", "settings"] {
            snapshot[table] = try db.query("SELECT * FROM \(table) ORDER BY 1")
        }
        db.close()
        return snapshot
    }

    @Test func integerAffinityRejectsDamagedRealsWithoutChangingFractionTruncation() throws {
        let db = try SQLiteDatabase(path: ":memory:")
        defer { db.close() }
        try db.execute("CREATE TABLE sample(item_count INTEGER); INSERT INTO sample VALUES(1.0e30),(-1.0e30)")
        let rows = try db.query("SELECT item_count FROM sample")
        #expect(rows.count == 2)
        for row in rows {
            let count = try #require(row["item_count"])
            #expect(count.intValue == nil)
            #expect(count.boolValue == nil)
        }
        #expect(SQLiteValue.integer(Int64.max).intValue == Int64.max)
        #expect(SQLiteValue.real(Double(Int64.max)).intValue == nil)
        #expect(SQLiteValue.real(Double(Int64.max).nextDown).intValue == Int64.max - 1_023)
        #expect(SQLiteValue.real(Double(Int64.min)).intValue == Int64.min)
        #expect(SQLiteValue.real(Double(Int64.min).nextDown).intValue == nil)
        #expect(SQLiteValue.real(.nan).intValue == nil)
        #expect(SQLiteValue.real(.infinity).intValue == nil)
        #expect(SQLiteValue.real(-.infinity).intValue == nil)
        #expect(SQLiteValue.real(3.9).intValue == 3)
        #expect(SQLiteValue.real(-3.9).intValue == -3)
    }

    @Test func versionTwoDatabaseOpensWithRowsIntactAndNewTablesPresent() throws {
        let folder = try ArtworkTestSupport.scratchFolder("migrate")
        defer { try? FileManager.default.removeItem(at: folder) }
        let url = folder.appendingPathComponent("library.sqlite")
        let before = try makeVersion2Database(at: url)
        // Precondition: this really is a version 2 database without the new tables.
        let old = try SQLiteDatabase(path: url.path)
        #expect(old.userVersion == 2 && !old.tableExists("media_identity") && !old.tableExists("artwork"))
        old.close()

        let library = MediaLibrary(databaseURL: url)
        let db = try #require(library.database)
        #expect(MediaLibrary.schemaVersion == 3 && db.userVersion == 3)
        #expect(library.lastError == nil, "\(library.lastError ?? "")")
        #expect(db.tableExists("media_identity") && db.tableExists("artwork"))
        #expect(db.columnExists("series_key", in: "media_identity") && db.columnExists("expires_at", in: "artwork") && db.columnExists("user_locked", in: "artwork"))
        // Every old row, every column, unchanged.
        for (table, rows) in before {
            let after = try db.query("SELECT * FROM \(table) ORDER BY 1")
            #expect(after == rows, "\(table) changed by the migration")
        }
        // And the library reads them as before.
        #expect(library.item(for: URL(fileURLWithPath: "/media/films/Silent Harbor (2014).mkv"))?.duration == 6120.5)
        #expect(library.resumePosition(for: URL(fileURLWithPath: "/media/films/Silent Harbor (2014).mkv")) == 1500.25)
        #expect(library.recentItems.map(\.title) == ["Silent Harbor (2014)", "Night Shift S01E05"])
        #expect(library.favoriteItems.map(\.title) == ["Night Shift S01E05"])
        #expect(library.playlists.map(\.name) == ["Evening"] && library.folders.count == 1)
        // The new tables work against the old rows.
        let store = try #require(library.artworkStore)
        try store.saveIdentity(MediaIdentityRecord(mediaID: 1, parsed: MediaTitleParser.parse(path: "Silent Harbor (2014).mkv")))
        #expect(store.identity(mediaID: 1)?.title == "Silent Harbor")
        library.close()
    }

    @Test func migrationRunsOnceAndReopeningChangesNothing() throws {
        let folder = try ArtworkTestSupport.scratchFolder("migrate")
        defer { try? FileManager.default.removeItem(at: folder) }
        let url = folder.appendingPathComponent("library.sqlite")
        _ = try makeVersion2Database(at: url)
        let first = MediaLibrary(databaseURL: url)
        let store = try #require(first.artworkStore)
        try store.saveIdentity(MediaIdentityRecord(mediaID: 2, parsed: MediaTitleParser.parse(path: "Night Shift S01E05.mp4")))
        first.close()
        let second = MediaLibrary(databaseURL: url)
        let db = try #require(second.database)
        #expect(db.userVersion == 3 && second.lastError == nil)
        #expect(try db.scalarInt("SELECT COUNT(*) FROM media_identity") == 1, "the new row survives a reopen")
        #expect(try db.scalarInt("SELECT COUNT(*) FROM media") == 3)
        second.close()
    }

    @Test func aDatabaseFromANewerVersionKeepsItsVersionNumber() throws {
        let folder = try ArtworkTestSupport.scratchFolder("migrate")
        defer { try? FileManager.default.removeItem(at: folder) }
        let url = folder.appendingPathComponent("library.sqlite")
        _ = try makeVersion2Database(at: url)
        let db = try SQLiteDatabase(path: url.path)
        db.userVersion = 7
        db.close()
        let library = MediaLibrary(databaseURL: url)
        #expect(try #require(library.database).userVersion == 7)
        library.close()
    }

    @Test func aFreshDatabaseStartsAtVersionThree() throws {
        let folder = try ArtworkTestSupport.scratchFolder("migrate")
        defer { try? FileManager.default.removeItem(at: folder) }
        let library = MediaLibrary(databaseURL: folder.appendingPathComponent("library.sqlite"))
        let db = try #require(library.database)
        #expect(db.userVersion == 3 && db.tableExists("media_identity") && db.tableExists("artwork") && db.tableExists("subtitles"))
        library.close()
    }

    @Test func identityRowsGoWhenTheirMediaRowIsDeleted() throws {
        let folder = try ArtworkTestSupport.scratchFolder("migrate")
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appendingPathComponent("Film (2001).mkv")
        try Data([1]).write(to: file)
        let library = MediaLibrary(databaseURL: folder.appendingPathComponent("library.sqlite"))
        defer { library.close() }
        library.noteOpened(source: MediaSource(url: file))
        let id = try #require(library.item(for: file)).id
        let store = try #require(library.artworkStore)
        try store.saveIdentity(MediaIdentityRecord(mediaID: id, parsed: MediaTitleParser.parse(url: file)))
        #expect(store.identityCount == 1)
        library.deleteItem(url: file)
        #expect(store.identityCount == 0, "ON DELETE CASCADE")
    }

    @Test func additivePlacementTableAndMatchedTitleColumnsKeepSchemaVersionThree() throws {
        let folder = try ArtworkTestSupport.scratchFolder("migrate-additive")
        defer { try? FileManager.default.removeItem(at: folder) }
        let url = folder.appendingPathComponent("library.sqlite")
        // Build an older version-3 database without media_placement or matched_title/matched_year.
        let legacy = try SQLiteDatabase(path: url.path)
        try legacy.execute(MediaLibrary.baseSchema)
        try legacy.execute(MediaLibrary.v2Schema)
        try legacy.execute(ArtworkSchema.statements)
        legacy.userVersion = 3
        try legacy.run("""
            INSERT INTO artwork (title_key, source, provider, provider_id, file, file_size, width, height, source_stamp, fetched_at, user_locked, last_used_at)
            VALUES ('star-ring|2006', 'online', 'tmdb', '42', 'poster.jpg', 100, 300, 450, 'on', 1000, 1, 1000)
            """)
        #expect(!legacy.tableExists("media_placement"))
        #expect(!legacy.columnExists("matched_title", in: "artwork"))
        #expect(!legacy.columnExists("matched_year", in: "artwork"))
        legacy.close()

        let library = MediaLibrary(databaseURL: url)
        defer { library.close() }
        let db = try #require(library.database)
        #expect(MediaLibrary.schemaVersion == 3 && db.userVersion == 3)
        #expect(db.tableExists("media_placement"))
        let store = try #require(library.artworkStore)
        #expect(db.columnExists("matched_title", in: "artwork") && db.columnExists("matched_year", in: "artwork"))
        // Existing artwork row survives intact with nil matched_title / matched_year.
        let existing = try #require(store.record(forKey: "star-ring|2006"))
        #expect(existing.providerID == "42" && existing.userLocked && existing.matchedTitle == nil && existing.matchedYear == nil)
        // New placement row writes and reads back cleanly, and reopening is idempotent.
        try store.setPlacement(path: "/private/fixture/film1.mkv", role: .film, seriesKey: "star-ring|2006", tmdbRef: "9001")
        #expect(store.placement(forPath: "/private/fixture/film1.mkv")?.tmdbRef == "9001")
        library.close()

        let reopened = MediaLibrary(databaseURL: url)
        defer { reopened.close() }
        #expect(try #require(reopened.database).userVersion == 3)
        #expect(reopened.artworkStore?.placement(forPath: "/private/fixture/film1.mkv")?.seriesKey == "star-ring|2006")
    }
}
