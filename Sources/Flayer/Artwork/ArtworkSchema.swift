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

    /// Additive 0.7.0 table storing sticky per-(anchor_key, season) split/merge decisions (070-decision §1).
    /// Added in place without bumping `version` (stays 3) so 0.6.2 still opens the database cleanly.
    public static let seriesUnitDecisionSchema = """
    CREATE TABLE IF NOT EXISTS series_unit_decision (
        anchor_key TEXT NOT NULL,
        season INTEGER NOT NULL,
        decision TEXT NOT NULL,
        provider TEXT,
        provider_id TEXT,
        media TEXT,
        matched_title TEXT,
        matched_year INTEGER,
        user_locked INTEGER NOT NULL DEFAULT 0,
        decided_at REAL NOT NULL,
        PRIMARY KEY (anchor_key, season)
    );
    """

    /// Additive 0.7.0 side table storing TMDB film collection membership and negative "checked, no collection" rows (070-decision §5).
    /// Keyed `(provider, media, member_id)` with no `user_version` bump (stays 3) so 0.6.2 still opens the database cleanly.
    public static let filmCollectionMemberSchema = """
    CREATE TABLE IF NOT EXISTS film_collection_member (
        provider TEXT NOT NULL,
        media TEXT NOT NULL,
        member_id TEXT NOT NULL,
        collection_id TEXT NOT NULL DEFAULT '',
        collection_name TEXT NOT NULL DEFAULT '',
        release_date TEXT NOT NULL DEFAULT '',
        checked_at REAL NOT NULL,
        PRIMARY KEY (provider, media, member_id)
    );
    CREATE INDEX IF NOT EXISTS idx_film_collection_id ON film_collection_member(provider, media, collection_id);
    """
}
