import Foundation

/// Library schema version 3: what was identified for each media row, and the artwork record per title key.
/// The statements are idempotent; `MediaLibrary.migrate()` runs them once when `user_version` is below 3.
public enum ArtworkSchema {
    public static let version: Int32 = 3

    public static let statements = """
    CREATE TABLE IF NOT EXISTS media_identity (
        media_id INTEGER PRIMARY KEY REFERENCES media(id) ON DELETE CASCADE,
        title TEXT NOT NULL DEFAULT '',
        alt_title TEXT NOT NULL DEFAULT '',
        year INTEGER,
        season INTEGER,
        season_end INTEGER,
        episode INTEGER,
        episode_end INTEGER,
        kind TEXT NOT NULL DEFAULT 'unknown',
        guess TEXT NOT NULL DEFAULT 'unknown',
        series_key TEXT NOT NULL DEFAULT '',
        provider_ids TEXT NOT NULL DEFAULT '',
        source TEXT NOT NULL DEFAULT 'name',
        identified_at REAL NOT NULL DEFAULT 0,
        file_size INTEGER NOT NULL DEFAULT 0,
        file_modified REAL NOT NULL DEFAULT 0
    );
    CREATE INDEX IF NOT EXISTS idx_media_identity_key ON media_identity(series_key);
    CREATE TABLE IF NOT EXISTS artwork (
        title_key TEXT PRIMARY KEY,
        source TEXT NOT NULL,
        provider TEXT NOT NULL DEFAULT '',
        provider_id TEXT NOT NULL DEFAULT '',
        file TEXT NOT NULL DEFAULT '',
        file_size INTEGER NOT NULL DEFAULT 0,
        width INTEGER NOT NULL DEFAULT 0,
        height INTEGER NOT NULL DEFAULT 0,
        source_stamp TEXT NOT NULL DEFAULT '',
        fetched_at REAL NOT NULL DEFAULT 0,
        expires_at REAL,
        attempts INTEGER NOT NULL DEFAULT 0,
        user_locked INTEGER NOT NULL DEFAULT 0,
        last_used_at REAL NOT NULL DEFAULT 0
    );
    CREATE INDEX IF NOT EXISTS idx_artwork_used ON artwork(last_used_at);
    """
}
