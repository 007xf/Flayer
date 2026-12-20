import Foundation

/// One row of the additive `vod_item` side table.
/// Stores only which configured source, `vod_id`, line, and episode serve a stable `flayer-vod://` URL —
/// never any stream, playlist, or segment URL.
public struct VodItemRecord: Equatable, Hashable, Sendable {
    public var path: String
    public var titleKey: String
    public var title: String
    public var year: Int?
    public var sourceID: UUID
    public var vodID: String
    public var line: String
    public var episode: Int
    public var episodeLabel: String
    public var posterURL: URL?
    public var updatedAt: Date

    public init(path: String, titleKey: String, title: String, year: Int? = nil,
                sourceID: UUID, vodID: String, line: String, episode: Int,
                episodeLabel: String = "", posterURL: URL? = nil, updatedAt: Date = Date()) {
        self.path = path
        self.titleKey = titleKey
        self.title = title
        self.year = year
        self.sourceID = sourceID
        self.vodID = vodID
        self.line = line
        self.episode = episode
        self.episodeLabel = episodeLabel
        self.posterURL = posterURL
        self.updatedAt = updatedAt
    }
}

/// Manages the additive `vod_item` SQLite side table alongside an in-memory session map.
///
/// - When history recording (`persistHistory`) is on, writes go to SQLite (`vod_item`).
/// - When history recording is off, writes stay strictly in the in-memory session map and never touch SQLite.
/// - Safe to read from any thread over its own WAL SQLite connection (separate from `MediaLibrary`'s handle).
/// - Reads tolerate databases that predate `vod_item` (returns `nil` / `[]` when the table is missing).
public final class VodItemStore: @unchecked Sendable {
    public enum StoreError: Error, Equatable, Sendable {
        case unavailable
    }

    public static let tableName = "vod_item"

    /// Additive schema executed by `MediaLibrary.migrate()` without bumping `schemaVersion` (stays 3).
    public static let schema = """
    CREATE TABLE IF NOT EXISTS vod_item (
        path TEXT PRIMARY KEY,
        title_key TEXT NOT NULL,
        title TEXT NOT NULL,
        year INTEGER,
        source_id TEXT NOT NULL,
        vod_id TEXT NOT NULL,
        line TEXT NOT NULL,
        episode INTEGER NOT NULL DEFAULT 0,
        episode_label TEXT NOT NULL DEFAULT '',
        poster_url TEXT,
        updated_at REAL NOT NULL
    );
    CREATE INDEX IF NOT EXISTS idx_vod_item_title_key ON vod_item(title_key);
    CREATE INDEX IF NOT EXISTS idx_vod_item_episode ON vod_item(title_key, episode, updated_at DESC);
    CREATE INDEX IF NOT EXISTS idx_vod_item_recent ON vod_item(title_key, updated_at DESC);
    CREATE TABLE IF NOT EXISTS vod_line_choice (
        title_key TEXT PRIMARY KEY, source_id TEXT NOT NULL, vod_id TEXT NOT NULL,
        line TEXT NOT NULL, line_index INTEGER NOT NULL
    );
    CREATE TRIGGER IF NOT EXISTS vod_remove_orphan_choice AFTER DELETE ON vod_item
    WHEN NOT EXISTS (SELECT 1 FROM vod_item WHERE title_key = OLD.title_key)
    BEGIN DELETE FROM vod_line_choice WHERE title_key = OLD.title_key; END;
    """

    private let databaseURL: URL?
    private let readOnly: Bool
    private let lock = NSLock()
    private var database: SQLiteDatabase?
    private var sessionMap: [String: VodItemRecord] = [:]

    public init(databaseURL: URL?, readOnly: Bool = false) {
        self.databaseURL = databaseURL
        self.readOnly = readOnly
    }

    deinit {
        database?.close()
    }

    public func close() {
        lock.lock()
        defer { lock.unlock() }
        database?.close()
        database = nil
    }

    /// Saves `record` to SQLite when `persistHistory` is true, or strictly to the in-memory session map otherwise.
    /// Propagates SQLite open/write errors without erasing any existing `sessionMap` entry.
    public func save(_ record: VodItemRecord, persistHistory: Bool) throws {
        var sanitized = record
        sanitized.posterURL = VodIdentity.sanitizedPosterURL(record.posterURL)

        lock.lock()
        defer { lock.unlock() }
        guard persistHistory else {
            sessionMap[sanitized.path] = sanitized
            return
        }
        let db = try openDatabaseForWriteLocked()
        try db.run("""
            INSERT INTO vod_item (path, title_key, title, year, source_id, vod_id, line, episode, episode_label, poster_url, updated_at)
            VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
            ON CONFLICT(path) DO UPDATE SET
                title_key = excluded.title_key,
                title = excluded.title,
                year = excluded.year,
                source_id = excluded.source_id,
                vod_id = excluded.vod_id,
                line = excluded.line,
                episode = excluded.episode,
                episode_label = excluded.episode_label,
                poster_url = excluded.poster_url,
                updated_at = excluded.updated_at
            """, [
                .text(sanitized.path),
                .text(sanitized.titleKey),
                .text(sanitized.title),
                sanitized.year.map { .integer(Int64($0)) } ?? .null,
                .text(sanitized.sourceID.uuidString),
                .text(sanitized.vodID),
                .text(sanitized.line),
                .integer(Int64(sanitized.episode)),
                .text(sanitized.episodeLabel),
                sanitized.posterURL.map { .text($0.absoluteString) } ?? .null,
                .real(sanitized.updatedAt.timeIntervalSince1970),
            ])
        // Remove any stale sessionMap override only AFTER the durable SQLite write succeeds.
        sessionMap.removeValue(forKey: sanitized.path)
    }

    /// A title-level hand pick is a preference, not proof that a source carries every episode.
    /// Only retain a choice for watched titles; deleting the last episode removes it via the trigger.
    func setChoice(_ choice: VodLineSelection?, for titleKey: String) throws {
        lock.lock()
        defer { lock.unlock() }
        guard !readOnly, let db = openDatabaseLocked(createTableIfNeeded: false),
              db.tableExists("vod_line_choice") else { return }
        guard let choice else {
            try db.run("DELETE FROM vod_line_choice WHERE title_key = ?", [.text(titleKey)])
            return
        }
        try db.run("""
            INSERT INTO vod_line_choice(title_key,source_id,vod_id,line,line_index)
            SELECT ?,?,?,?,? WHERE EXISTS (SELECT 1 FROM vod_item WHERE title_key = ?)
            ON CONFLICT(title_key) DO UPDATE SET source_id=excluded.source_id,vod_id=excluded.vod_id,
            line=excluded.line,line_index=excluded.line_index
            """, [.text(titleKey), .text(choice.sourceID.uuidString), .text(choice.vodID),
                   .text(choice.lineName), .integer(Int64(choice.lineIndex)), .text(titleKey)])
    }

    func choice(for titleKey: String) -> VodLineSelection? {
        lock.lock()
        defer { lock.unlock() }
        guard let db = openDatabaseLocked(createTableIfNeeded: false), db.tableExists("vod_line_choice"),
              let row = (try? db.query("SELECT * FROM vod_line_choice WHERE title_key=?", [.text(titleKey)]))?.first,
              let id = row["source_id"]?.stringValue.flatMap(UUID.init(uuidString:)),
              let vodID = row["vod_id"]?.stringValue, let name = row["line"]?.stringValue,
              let rawIndex = row["line_index"]?.intValue, let index = Int(exactly: rawIndex) else { return nil }
        return VodLineSelection(sourceID: id, vodID: vodID, lineName: name, lineIndex: index)
    }

    func sessionRecord(for path: String) -> VodItemRecord? {
        lock.lock()
        defer { lock.unlock() }
        return sessionMap[path]
    }

    /// Reads the item for `path`, checking the in-memory session map first and falling back to SQLite.
    public func record(forPath path: String) -> VodItemRecord? {
        lock.lock()
        defer { lock.unlock() }
        if let inMemory = sessionMap[path] {
            return inMemory
        }
        guard let db = openDatabaseLocked(createTableIfNeeded: false),
              db.tableExists(Self.tableName),
              let rows = try? db.query("SELECT * FROM vod_item WHERE path = ? LIMIT 1", [.text(path)]),
              let row = rows.first else {
            return nil
        }
        return Self.decode(row)
    }

    /// Returns all records for `titleKey`, most recently updated first (merging session map overrides).
    public func records(forTitleKey titleKey: String) -> [VodItemRecord] {
        lock.lock()
        defer { lock.unlock() }
        var byPath: [String: VodItemRecord] = [:]
        if let db = openDatabaseLocked(createTableIfNeeded: false),
           db.tableExists(Self.tableName),
           let rows = try? db.query("SELECT * FROM vod_item WHERE title_key = ? ORDER BY updated_at DESC", [.text(titleKey)]) {
            for row in rows {
                if let record = Self.decode(row) {
                    byPath[record.path] = record
                }
            }
        }
        for (path, record) in sessionMap where record.titleKey == titleKey {
            byPath[path] = record
        }
        return byPath.values.sorted { $0.updatedAt > $1.updatedAt }
    }

    /// Indexed LIMIT 1 lookups for the common durable-only case. No full series materialization
    /// on each episode open. With private-session overrides, preserve the exact merge semantics.
    func canonicalRecord(forTitleKey key: String, episode: Int?) -> VodItemRecord? {
        lock.lock()
        if sessionMap.values.contains(where: { $0.titleKey == key }) {
            lock.unlock()
            let records = records(forTitleKey: key)
            return episode.flatMap { number in records.first(where: { $0.episode == number }) } ?? records.first
        }
        defer { lock.unlock() }
        guard let db = openDatabaseLocked(createTableIfNeeded: false), db.tableExists(Self.tableName) else { return nil }
        if let episode,
           let row = (try? db.query("SELECT * FROM vod_item WHERE title_key=? AND episode=? ORDER BY updated_at DESC LIMIT 1",
                                    [.text(key), .integer(Int64(episode))]))?.first,
           let match = Self.decode(row) { return match }
        return (try? db.query("SELECT * FROM vod_item WHERE title_key=? ORDER BY updated_at DESC LIMIT 1", [.text(key)]))?.first.flatMap(Self.decode)
    }

    public func latestRecord(forTitleKey titleKey: String) -> VodItemRecord? {
        canonicalRecord(forTitleKey: titleKey, episode: nil)
    }

    /// Returns all records currently persisted in SQLite (or empty if the table is missing).
    public func persistedRecords() -> [VodItemRecord] {
        lock.lock()
        defer { lock.unlock() }
        guard let db = openDatabaseLocked(createTableIfNeeded: false),
              db.tableExists(Self.tableName),
              let rows = try? db.query("SELECT * FROM vod_item ORDER BY updated_at DESC") else {
            return []
        }
        return rows.compactMap(Self.decode)
    }

    /// Returns the number of entries currently in the in-memory session map.
    public var sessionCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return sessionMap.count
    }

    /// Removes matching paths from both the session map and SQLite (when present).
    public func delete(paths: [String]) throws {
        guard !paths.isEmpty else { return }
        lock.lock()
        defer { lock.unlock() }
        for path in paths {
            sessionMap.removeValue(forKey: path)
        }
        guard !readOnly,
              let db = openDatabaseLocked(createTableIfNeeded: false),
              db.tableExists(Self.tableName) else {
            return
        }
        let placeholders = Array(repeating: "?", count: paths.count).joined(separator: ",")
        try db.run("DELETE FROM vod_item WHERE path IN (\(placeholders))", paths.map(SQLiteValue.text))
    }

    /// Removes every entry from both the session map and SQLite (when present).
    public func deleteAll() throws {
        lock.lock()
        defer { lock.unlock() }
        sessionMap.removeAll()
        guard !readOnly,
              let db = openDatabaseLocked(createTableIfNeeded: false),
              db.tableExists(Self.tableName) else {
            return
        }
        try db.run("DELETE FROM vod_item")
    }

    /// Clears only the in-memory session map (used when `MediaLibrary` already deleted SQLite rows).
    public func clearSessionMap(paths: [String]? = nil) {
        lock.lock()
        defer { lock.unlock() }
        if let paths {
            for path in paths { sessionMap.removeValue(forKey: path) }
        } else {
            sessionMap.removeAll()
        }
    }

    // MARK: Internals

    private func openDatabaseForWriteLocked() throws -> SQLiteDatabase {
        guard let databaseURL, !readOnly else { throw StoreError.unavailable }
        if database == nil {
            database = try SQLiteDatabase(path: databaseURL.path, readOnly: false)
        }
        guard let db = database else { throw StoreError.unavailable }
        if !db.tableExists("vod_line_choice") {
            try db.execute(Self.schema)
        }
        return db
    }

    private func openDatabaseLocked(createTableIfNeeded: Bool) -> SQLiteDatabase? {
        guard let databaseURL else { return nil }
        if readOnly && !FileManager.default.fileExists(atPath: databaseURL.path) {
            return nil
        }
        if !createTableIfNeeded && !FileManager.default.fileExists(atPath: databaseURL.path) {
            return nil
        }
        if database == nil {
            database = try? SQLiteDatabase(path: databaseURL.path, readOnly: readOnly)
        }
        guard let db = database else { return nil }
        if createTableIfNeeded && !readOnly && !db.tableExists(Self.tableName) {
            try? db.execute(Self.schema)
        }
        return db
    }

    private static func decode(_ row: [String: SQLiteValue]) -> VodItemRecord? {
        guard let path = row["path"]?.stringValue,
              let titleKey = row["title_key"]?.stringValue,
              let title = row["title"]?.stringValue,
              let rawSourceID = row["source_id"]?.stringValue,
              let sourceID = UUID(uuidString: rawSourceID),
              let vodID = row["vod_id"]?.stringValue,
              let line = row["line"]?.stringValue else {
            return nil
        }
        let year: Int? = {
            guard let val = row["year"] else { return nil }
            if case .null = val { return nil }
            return val.intValue.map(Int.init)
        }()
        let episode = Int(row["episode"]?.intValue ?? 0)
        let episodeLabel = row["episode_label"]?.stringValue ?? ""
        let posterURL: URL? = row["poster_url"]?.stringValue.flatMap { raw in
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? nil : URL(string: trimmed)
        }
        let updatedAt = Date(timeIntervalSince1970: row["updated_at"]?.doubleValue ?? 0)
        return VodItemRecord(
            path: path,
            titleKey: titleKey,
            title: title,
            year: year,
            sourceID: sourceID,
            vodID: vodID,
            line: line,
            episode: episode,
            episodeLabel: episodeLabel,
            posterURL: posterURL,
            updatedAt: updatedAt
        )
    }
}
