import Foundation

/// Additive only: neither media schema version nor the lifetime of a library record
/// is controlled by cinema. A savepoint also works inside a caller-owned migration.
enum CinemaSchema {
    static let statements = """
        CREATE TABLE IF NOT EXISTS cinema_source (
            id TEXT PRIMARY KEY NOT NULL,
            payload BLOB NOT NULL,
            online INTEGER NOT NULL DEFAULT 1 CHECK(online IN (0,1))
        );
        CREATE TABLE IF NOT EXISTS cinema_entry (
            id TEXT PRIMARY KEY NOT NULL,
            source_id TEXT REFERENCES cinema_source(id) ON DELETE CASCADE,
            manual INTEGER NOT NULL CHECK(manual IN (0,1)),
            added_at REAL NOT NULL,
            generation TEXT NOT NULL,
            payload BLOB NOT NULL,
            CHECK(source_id IS NOT NULL OR manual = 1)
        );
        CREATE INDEX IF NOT EXISTS cinema_entry_source ON cinema_entry(source_id,manual,generation);
        CREATE INDEX IF NOT EXISTS cinema_entry_added ON cinema_entry(added_at DESC,id);
        CREATE TABLE IF NOT EXISTS cinema_exclusion (
            entry_id TEXT PRIMARY KEY NOT NULL
        );
        CREATE TABLE IF NOT EXISTS cinema_title_pref (
            title_id TEXT PRIMARY KEY NOT NULL,
            payload BLOB NOT NULL
        );
        """

    static func migrate(_ db: SQLiteDatabase) throws {
        try db.execute("SAVEPOINT cinema_schema")
        do {
            try db.execute(statements)
            try db.execute("RELEASE cinema_schema")
        } catch {
            try? db.execute("ROLLBACK TO cinema_schema; RELEASE cinema_schema")
            throw error
        }
    }
}
