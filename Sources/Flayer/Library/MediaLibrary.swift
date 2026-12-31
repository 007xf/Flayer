import Foundation
import AVFoundation
import Observation

/// SQLite backed media library: media index, folders, playlists, play history,
/// favorites, subtitles, bookmarks, resume positions and thumbnails.
///
/// Schema is versioned through PRAGMA user_version and migrated in place.
/// Scanning uses MediaProbe (Lead's Media core) for AVFoundation metadata.
@MainActor
public final class MediaLibrary: ObservableObject {
    public static let schemaVersion: Int32 = ArtworkSchema.version

    /// Database and filesystem are distinct durability boundaries. A committed result does not
    /// promise that asynchronous, best-effort thumbnail/remote cache retirement has finished.
    public enum HistoryClearResult: Equatable, Sendable {
        case databaseUnavailable, transactionFailed, committed, partial(cacheFailures: [String])
        case offlineIndexUnreadable(cacheFailures: [String])
        public var didCommit: Bool {
            switch self { case .committed, .partial, .offlineIndexUnreadable: return true; default: return false }
        }
    }
    public enum ScanOutcome: Equatable, Sendable { case completed, cancelled, failed }
    // Count full media aggregates, not bound-row updates; useful for deterministic performance regressions.
    private(set) var statisticsRefreshCount: Int = 0

    // MARK: Published state

    @Published public private(set) var recentItems: [LibraryItem] = []
    @Published public private(set) var favoriteItems: [LibraryItem] = []
    @Published public private(set) var items: [LibraryItem] = []
    @Published public private(set) var folders: [LibraryFolder] = []
    /// Independent of the shared lastError, which may be overwritten by unrelated operations.
    @Published public private(set) var catalogScanErrors: [Int64: LibraryCatalogError] = [:]
    @Published public private(set) var playlists: [LibraryPlaylistRecord] = []
    @Published public private(set) var history: [LibraryHistoryEntry] = []
    @Published public private(set) var statistics = LibraryStatistics()
    @Published public private(set) var isScanning = false
    @Published public private(set) var scanProgress: Double = 0
    @Published public private(set) var scanStatus: String = ""
    @Published public private(set) var lastError: String?

    private var activeCatalogScans = Set<Int64>()

    // MARK: Storage

    public let database: SQLiteDatabase?
    public let databaseURL: URL
    let subtitleCaches: FlayerSubtitleCaches
    /// The live platforms the user opened lately (ids and dates only), beside the database; emptied with the history.
    public var liveRecents: LivePlatformRecents { LivePlatformRecents(url: LivePlatformRecents.fileURL(besideDatabase: databaseURL)) }
    public let thumbnailsDirectory: URL
    /// Where poster files live (see `ArtworkDirectories`).
    public let artworkDirectories: ArtworkDirectories
    private let webResolutionDirectory: URL?
    private let drives: any RemoteDriveResolving
    lazy var webResolutionCache = WebResolutionCache(directory: webResolutionDirectory)
    /// Let Observation readers invalidate their current-item scopes on history clears.
    @MainActor @Observable fileprivate final class HistoryEpoch {
        var revision: UInt64 = 0
    }
    private let historyEpoch = HistoryEpoch()
    private(set) var historyRevision: UInt64 {
        get { historyEpoch.revision }
        set { historyEpoch.revision = newValue }
    }
    var sessionCloudItems: [String: [String: CloudPickedItem]] = [:]
    private var artworkStoreInstance: ArtworkStore?
    private var artworkResolverInstance: ArtworkResolver?
    private var storesChapterCount = false
    let chapterBackfill = LibraryChapterBackfill()
    private var trackProbes: [Int64: (token: UUID, task: Task<Void, Never>)] = [:]
    /// A clear between allocating a target row and committing the catalog must not strand the transfer.
    private var offlineTransfers: [UUID: Set<OfflineEpisodeIdentity>] = [:]
    var metadataProbe: @MainActor (MediaSource) async throws -> (metadata: MediaMetadata, audioTrackCount: Int?, subtitleTrackCount: Int?) = {
        try await MediaProbe.libraryMetadata(for: $0, network: NetworkSettings())
    }
    private let watchReader: MediaLibraryWatchReader
    private var watchStateListeners: [UUID: AsyncStream<Void>.Continuation] = [:]
    private var onVodHistoryCleared: (@MainActor () -> Void)?
    private var onVodPathsRemoved: (@MainActor ([String]) -> Void)?
    private let fileManager = FileManager.default

    func registerVodHistoryHooks(onClear: @escaping @MainActor () -> Void,
                                 onRemovePaths: @escaping @MainActor ([String]) -> Void) {
        onVodHistoryCleared = onClear
        onVodPathsRemoved = onRemovePaths
    }

    // MARK: Init

    public convenience init() {
        self.init(databaseURL: nil)
    }

    /// With no `databaseURL` the application's own folder is used (scratch storage in a test process); an explicit
    /// database location keeps its thumbnails and poster folders next to it unless `artworkDirectories` or
    /// `useApplicationSubtitleCaches` says otherwise.
    public convenience init(databaseURL: URL?, artworkDirectories: ArtworkDirectories? = nil, useApplicationSubtitleCaches: Bool = false) {
        self.init(databaseURL: databaseURL, artworkDirectories: artworkDirectories, drives: RemoteDriveRegistry.live,
                  useApplicationSubtitleCaches: useApplicationSubtitleCaches)
    }

    init(databaseURL: URL?, artworkDirectories: ArtworkDirectories? = nil, drives: any RemoteDriveResolving,
         useApplicationSubtitleCaches: Bool = false) {
        self.drives = drives
        let base = databaseURL?.deletingLastPathComponent() ?? FlayerStorageLocations.applicationSupport
        self.thumbnailsDirectory = base.appendingPathComponent("thumbnails", isDirectory: true)
        try? FileManager.default.createDirectory(at: thumbnailsDirectory, withIntermediateDirectories: true)
        let resolved = databaseURL ?? base.appendingPathComponent("library.sqlite")
        self.databaseURL = resolved
        self.subtitleCaches = (databaseURL == nil || useApplicationSubtitleCaches) ? .application : .besideDatabase(resolved)
        self.webResolutionDirectory = databaseURL.map {
            $0.deletingLastPathComponent().appendingPathComponent("WebResolution", isDirectory: true)
        } ?? FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first?
            .appendingPathComponent("Flayer/WebResolution", isDirectory: true)
        self.artworkDirectories = artworkDirectories ?? (databaseURL.map { ArtworkDirectories.beside(databaseURL: $0) } ?? .standard())
        var opened: SQLiteDatabase?
        do {
            opened = try SQLiteDatabase(path: resolved.path)
        } catch {
            opened = nil
        }
        self.database = opened
        self.watchReader = MediaLibraryWatchReader(databaseURL: resolved, available: opened != nil)
        self.watchReader.setOnBatchFailure { [weak self] in
            Task { @MainActor [weak self] in
                self?.notifyWatchStateChanged()
            }
        }
        if opened == nil {
            self.lastError = "Library database could not be opened at " + resolved.path
        } else {
            do {
                try migrate()
            } catch {
                self.lastError = "Library migration failed: " + error.localizedDescription
            }
        }
        refreshAll()
    }

    public func close() {
        cancelPlaybackMetadataProbes()
        lastYieldedResumePosition.removeAll()
        artworkResolverInstance = nil
        artworkStoreInstance?.close()
        artworkStoreInstance = nil
        watchReader.close()
        database?.close()
    }

    /// Identification rows and poster records for this library, opened on first use. Safe to use from any thread.
    public var artworkStore: ArtworkStore? {
        if let artworkStoreInstance { return artworkStoreInstance }
        guard database != nil, let store = try? ArtworkStore(databaseURL: databaseURL, directories: artworkDirectories) else { return nil }
        artworkStoreInstance = store
        return store
    }

    func setArtworkFrameWorkEnabledIfOpen(_ enabled: Bool) {
        artworkStoreInstance?.setFrameWorkEnabled(enabled)
    }

    /// The one poster resolver of this library (created on first use, with online matching off and no provider; the
    /// interface installs both). Everything the poster wall resolves goes through it.
    public var artworkResolver: ArtworkResolver? {
        if let artworkResolverInstance { return artworkResolverInstance }
        guard let store = artworkStore else { return nil }
        let resolver = ArtworkResolver(store: store)
        artworkResolverInstance = resolver
        return resolver
    }

    // MARK: Schema / migrations

    private func migrate() throws {
        guard let database else { return }
        let version = database.userVersion
        try database.execute(Self.baseSchema)
        if version < 2 {
            // v2: subtitle metadata, bookmarks and key/value store.
            try database.execute(Self.v2Schema)
            database.userVersion = 2
        }
        if version < 3 {
            // v3: what was identified for each media row, and the artwork record per title key.
            try database.transaction { try database.execute(ArtworkSchema.statements) }
            database.userVersion = 3
        }
        // An additive table keeps old media rows readable by either version. Missing rows mean the file
        // has not had a track probe, while NULL counts mean the probe could not read that track type.
        try database.execute(Self.trackCountsSchema)
        // Keep the three-column track table byte-for-byte compatible with v3 positional
        // inserts. No migration-time probes: an absent row means unknown, never zero.
        storesChapterCount = (try? database.execute(Self.chapterCountsSchema)) != nil
        try database.execute(Self.catalogSchema)
        // Per-file manual placement overrides (episode / special / film / standalone) and hand-chosen TMDB refs.
        // Additive without a schema version bump so previous builds still open this database.
        try database.execute(Self.mediaPlacementSchema)
        // Per-(anchor_key, season) unit split/merge decisions (0.7.0 §1), additive without a version bump.
        try database.execute(ArtworkSchema.seriesUnitDecisionSchema)
        // TMDB movie collection side table (0.7.0 §5), additive without a version bump.
        // Optional metadata must not prevent playback or opening an otherwise readable v3 library.
        _ = try? database.execute(ArtworkSchema.filmCollectionMemberSchema)
        // Side table mapping stable flayer-vod:// URLs to source/vod_id/line/episode (additive, schemaVersion stays 3).
        try database.execute(VodItemStore.schema)
        try database.execute(CloudPickedItemsStore.schema)
        // Private Cinema sources, entries, exclusions and title preferences (additive, schemaVersion stays 3).
        try CinemaSchema.migrate(database)
        // A database written by a newer Flayer keeps its own version number.
        if database.userVersion < MediaLibrary.schemaVersion {
            database.userVersion = MediaLibrary.schemaVersion
        }
    }

    static let baseSchema = """
    CREATE TABLE IF NOT EXISTS folders (
        id INTEGER PRIMARY KEY AUTOINCREMENT,
        path TEXT NOT NULL UNIQUE,
        recursive INTEGER NOT NULL DEFAULT 1,
        date_added REAL NOT NULL DEFAULT 0,
        last_scan REAL,
        item_count INTEGER NOT NULL DEFAULT 0
    );
    CREATE TABLE IF NOT EXISTS media (
        id INTEGER PRIMARY KEY AUTOINCREMENT,
        path TEXT NOT NULL UNIQUE,
        title TEXT NOT NULL DEFAULT '',
        kind TEXT NOT NULL DEFAULT 'video',
        container TEXT NOT NULL DEFAULT '',
        duration REAL NOT NULL DEFAULT 0,
        width INTEGER NOT NULL DEFAULT 0,
        height INTEGER NOT NULL DEFAULT 0,
        video_codec TEXT NOT NULL DEFAULT '',
        audio_codec TEXT NOT NULL DEFAULT '',
        file_size INTEGER NOT NULL DEFAULT 0,
        artist TEXT NOT NULL DEFAULT '',
        album TEXT NOT NULL DEFAULT '',
        date_added REAL NOT NULL DEFAULT 0,
        date_modified REAL,
        last_played REAL,
        play_count INTEGER NOT NULL DEFAULT 0,
        resume_position REAL NOT NULL DEFAULT 0,
        watched INTEGER NOT NULL DEFAULT 0,
        rating INTEGER NOT NULL DEFAULT 0,
        thumbnail_path TEXT,
        folder_id INTEGER REFERENCES folders(id) ON DELETE SET NULL
    );
    CREATE TABLE IF NOT EXISTS history (
        id INTEGER PRIMARY KEY AUTOINCREMENT,
        media_id INTEGER,
        path TEXT NOT NULL,
        title TEXT NOT NULL DEFAULT '',
        played_at REAL NOT NULL DEFAULT 0,
        position REAL NOT NULL DEFAULT 0
    );
    CREATE TABLE IF NOT EXISTS favorites (
        id INTEGER PRIMARY KEY AUTOINCREMENT,
        media_id INTEGER NOT NULL UNIQUE,
        date_added REAL NOT NULL DEFAULT 0,
        note TEXT NOT NULL DEFAULT ''
    );
    CREATE TABLE IF NOT EXISTS playlists (
        id INTEGER PRIMARY KEY AUTOINCREMENT,
        name TEXT NOT NULL,
        path TEXT,
        format TEXT NOT NULL DEFAULT 'm3u8',
        date_added REAL NOT NULL DEFAULT 0,
        date_modified REAL NOT NULL DEFAULT 0
    );
    CREATE TABLE IF NOT EXISTS playlist_items (
        id INTEGER PRIMARY KEY AUTOINCREMENT,
        playlist_id INTEGER NOT NULL REFERENCES playlists(id) ON DELETE CASCADE,
        position INTEGER NOT NULL DEFAULT 0,
        path TEXT NOT NULL,
        title TEXT NOT NULL DEFAULT '',
        duration REAL NOT NULL DEFAULT 0,
        kind TEXT NOT NULL DEFAULT 'file'
    );
    CREATE INDEX IF NOT EXISTS idx_media_title ON media(title);
    CREATE INDEX IF NOT EXISTS idx_media_last_played ON media(last_played DESC);
    CREATE INDEX IF NOT EXISTS idx_media_folder ON media(folder_id);
    CREATE INDEX IF NOT EXISTS idx_history_played ON history(played_at DESC);
    CREATE INDEX IF NOT EXISTS idx_playlist_items ON playlist_items(playlist_id, position);
    """

    static let v2Schema = """
    CREATE TABLE IF NOT EXISTS subtitles (
        id INTEGER PRIMARY KEY AUTOINCREMENT,
        media_id INTEGER,
        path TEXT NOT NULL,
        language TEXT NOT NULL DEFAULT '',
        format TEXT NOT NULL DEFAULT '',
        date_added REAL NOT NULL DEFAULT 0,
        auto_loaded INTEGER NOT NULL DEFAULT 0
    );
    CREATE TABLE IF NOT EXISTS bookmarks (
        id INTEGER PRIMARY KEY AUTOINCREMENT,
        media_id INTEGER,
        path TEXT NOT NULL,
        time REAL NOT NULL DEFAULT 0,
        title TEXT NOT NULL DEFAULT '',
        date_added REAL NOT NULL DEFAULT 0,
        thumbnail_path TEXT
    );
    CREATE TABLE IF NOT EXISTS settings (
        key TEXT PRIMARY KEY,
        value TEXT NOT NULL DEFAULT ''
    );
    CREATE INDEX IF NOT EXISTS idx_subtitles_media ON subtitles(media_id);
    CREATE INDEX IF NOT EXISTS idx_bookmarks_media ON bookmarks(media_id);
    """

    private static let trackCountsSchema = """
    CREATE TABLE IF NOT EXISTS media_track_counts (
        media_id INTEGER PRIMARY KEY REFERENCES media(id) ON DELETE CASCADE,
        audio_count INTEGER,
        subtitle_count INTEGER
    );
    """

    private static let chapterCountsSchema = """
    CREATE TABLE IF NOT EXISTS media_chapter_counts (
        media_id INTEGER PRIMARY KEY REFERENCES media(id) ON DELETE CASCADE,
        chapter_count INTEGER NOT NULL CHECK (chapter_count >= 0)
    );
    """

    static let mediaPlacementSchema = """
    CREATE TABLE IF NOT EXISTS media_placement (
        path TEXT PRIMARY KEY,
        role TEXT NOT NULL,
        series_key TEXT,
        tmdb_ref TEXT,
        updated_at REAL NOT NULL
    );
    CREATE INDEX IF NOT EXISTS idx_media_placement_series ON media_placement(series_key);
    """

    // MARK: Refresh

    public func refreshAll() {
        refreshRecent()
        refreshFavorites()
        refreshFolders()
        refreshPlaylists()
        refreshHistory()
        refreshStatistics()
        if items.isEmpty { items = recentItems }
    }

    public func refreshRecent(limit: Int = 100) {
        recentItems = queryItems("""
            SELECT * FROM media WHERE last_played IS NOT NULL
            ORDER BY last_played DESC LIMIT ?
            """, [.integer(Int64(limit))])
    }

    public func refreshFavorites() {
        favoriteItems = queryItems("""
            SELECT media.* FROM media
            JOIN favorites ON favorites.media_id = media.id
            ORDER BY favorites.date_added DESC
            """)
    }

    public func refreshFolders() {
        folders = (try? database?.query("SELECT * FROM folders ORDER BY date_added ASC"))?.compactMap { row in
            guard let path = row["path"]?.stringValue else { return nil }
            var folder = LibraryFolder(url: URL(fileURLWithPath: path), recursive: (row["recursive"]?.intValue ?? 1) != 0)
            folder.id = row["id"]?.intValue ?? 0
            folder.dateAdded = Self.date(row["date_added"]) ?? Date()
            folder.lastScan = Self.date(row["last_scan"])
            folder.itemCount = Int(row["item_count"]?.intValue ?? 0)
            return folder
        } ?? []
    }

    public func refreshPlaylists() {
        playlists = (try? database?.query("""
            SELECT p.*, (SELECT COUNT(*) FROM playlist_items i WHERE i.playlist_id = p.id) AS item_count
            FROM playlists p ORDER BY p.date_modified DESC
            """))?.compactMap { row in
            guard let name = row["name"]?.stringValue else { return nil }
            var record = LibraryPlaylistRecord(name: name)
            record.id = row["id"]?.intValue ?? 0
            if let path = row["path"]?.stringValue, !path.isEmpty {
                record.path = URL(fileURLWithPath: path)
            }
            record.format = row["format"]?.stringValue ?? "m3u8"
            record.dateAdded = Self.date(row["date_added"]) ?? Date()
            record.dateModified = Self.date(row["date_modified"]) ?? Date()
            record.itemCount = Int(row["item_count"]?.intValue ?? 0)
            return record
        } ?? []
    }

    public func refreshHistory(limit: Int = 200) {
        history = historyEntries(limit: limit)
    }

    public func refreshStatistics() {
        statisticsRefreshCount += 1
        guard let database else { return }
        var stats = LibraryStatistics()
        if let row = try? database.query("""
            SELECT COUNT(*) AS c, COALESCE(SUM(watched),0) AS w, COALESCE(SUM(duration),0) AS d,
                   COALESCE(SUM(file_size),0) AS s, COALESCE(SUM(play_count),0) AS p
            FROM media
            """).first {
            stats.itemCount = Int(row["c"]?.intValue ?? 0)
            stats.watchedCount = Int(row["w"]?.intValue ?? 0)
            stats.totalDuration = row["d"]?.doubleValue ?? 0
            stats.totalFileSize = row["s"]?.intValue ?? 0
            stats.totalPlayCount = Int(row["p"]?.intValue ?? 0)
        }
        stats.favoriteCount = Int((try? database.scalarInt("SELECT COUNT(*) FROM favorites")) ?? 0)
        stats.folderCount = Int((try? database.scalarInt("SELECT COUNT(*) FROM folders")) ?? 0)
        statistics = stats
    }

    // MARK: Media lookup

    public func item(id: Int64) -> LibraryItem? {
        queryItems("SELECT * FROM media WHERE id = ? LIMIT 1", [.integer(id)]).first
    }

    public func item(for url: URL) -> LibraryItem? {
        queryItems("SELECT * FROM media WHERE path = ? LIMIT 1", [.text(storedPath(for: url))]).first
    }

    /// A lookup never indexes an episode, records playback, or follows a canonicalized URL to another row.
    func existingOfflineMediaID(for url: URL) -> Int64? {
        guard OfflinePersonalFileSource.clean(url), storedPath(for: url) == url.absoluteString,
              let id = mediaID(forPath: url.absoluteString), id > 0 else { return nil }
        return id
    }

    /// Materialize only a validated episode selected for transfer, not the entire drive listing.
    func beginOfflineTransfer(_ ref: OfflineEpisodeRef, source: OfflinePersonalFileSource, jobID: UUID) throws -> OfflineEpisodeIdentity {
        try Task.checkCancellation()
        try source.check(ref, allowingPageID: true)
        var target = ref
        if ref.mediaID < 0 {
            guard storedPath(for: ref.url) == ref.url.absoluteString else { throw OfflineEpisodeError.unsupported }
            if existingOfflineMediaID(for: ref.url) == nil {
                try upsertBasic(source: MediaSource(url: ref.url, kind: .url), folderID: nil, fileSize: 0, dateModified: nil)
            }
            guard let id = existingOfflineMediaID(for: ref.url) else { throw OfflineEpisodeError.storeUnavailable }
            target = .init(mediaID: id, url: ref.url)
        }
        let id = try OfflineEpisodeService.identity(target, source: source)
        offlineTransfers[jobID, default: []].insert(id)
        return id
    }

    func finishOfflineTransfers(_ jobID: UUID) { offlineTransfers.removeValue(forKey: jobID) }

    /// Limit the query to the store, not the library or the whole series. A reused ID with a different path is not a match.
    func offlineRows(for entries: [OfflineEpisodeIdentity]) throws -> [OfflineEpisodeIdentity: URL] {
        guard let database else { throw OfflineEpisodeError.storeUnavailable }
        let byID = Dictionary(grouping: entries, by: \.mediaID), ids = Array(byID.keys)
        var matches: [OfflineEpisodeIdentity: URL] = [:]
        for start in stride(from: 0, to: ids.count, by: 500) {
            let chunk = ids[start..<min(start + 500, ids.count)]
            let marks = Array(repeating: "?", count: chunk.count).joined(separator: ",")
            for row in try database.query("SELECT id,path FROM media WHERE id IN (\(marks))", chunk.map(SQLiteValue.integer)) {
                guard let id = row["id"]?.intValue, let candidates = byID[id], let path = row["path"]?.stringValue,
                      let url = URL(string: path), OfflinePersonalFileSource.clean(url) else { continue }
                let locator = offlineHash(path)
                for entry in candidates where entry.locator == locator { matches[entry] = url }
            }
        }
        return matches
    }

    public func isFavorite(url: URL) -> Bool {
        guard let mediaID = mediaID(for: url) else { return false }
        return (try? database?.scalarInt("SELECT COUNT(*) FROM favorites WHERE media_id = ?", [.integer(mediaID)])) ?? 0 > 0
    }

    public func resumePosition(for url: URL) -> Double? {
        // A previous release may already have a history row under its legacy URL spelling.
        if !url.isFileURL, let canonical = MediaPersistence.canonicalWebVideoURL(url),
           mediaID(forPath: canonical.absoluteString) != nil {
            return resumePosition(forPath: canonical.absoluteString)
        }
        return resumePosition(forPath: requestedStoragePath(for: url))
    }

    /// The coordinator supplies the already-normalized source, including the original drive identity.
    func resumePosition(for source: MediaSource, legacyURL: URL? = nil) -> Double? {
        guard CloudDriveAddress.matchesDeclaredAccount(of: source) else { return nil }
        let path = Self.playbackPath(for: source)
        if let legacyURL, legacyURL != source.url, mediaID(forPath: path) == nil {
            return resumePosition(forPath: storedPath(for: legacyURL))
        }
        return resumePosition(forPath: path)
    }

    private func resumePosition(forPath path: String) -> Double? {
        guard let database, let stored = try? CloudDriveAddress.existingLibraryPath(for: path, in: database),
              let rows = try? database.query("SELECT resume_position FROM media WHERE path = ? LIMIT 1",
                                             [.text(stored)]) else { return nil }
        guard let value = rows.first?["resume_position"]?.doubleValue, value > 0 else { return nil }
        return value
    }

    public func duration(for url: URL) -> Double {
        item(for: url)?.duration ?? 0
    }

    // MARK: Playback bookkeeping (AppState contract)

    /// Records an opened media item: updates play count/last played and inserts a
    /// history row; probes metadata asynchronously for new items and backfills missing track counts.
    public func noteOpened(source: MediaSource) {
        guard let source = MediaPersistence.source(source) else { return }
        recordOpened(source)
    }

    /// The resume source is sanitized before it reaches the library. The existing history rules still
    /// apply when an open has no resume identity (for example, a platform's live-room page).
    @discardableResult
    func notePlaybackOpened(source: MediaSource, resumeSource: MediaSource?, liveRoom: LiveRoomInfo? = nil) -> LiveHistoryVisit? {
        guard let saved = resumeSource ?? MediaPersistence.source(source) else { return nil }
        return recordOpened(saved, liveRoom: liveRoom)
    }

    /// Saves the embedded track counts reported by the engine for an opened local or drive file.
    func recordTrackCounts(for source: MediaSource, tracks: [FlayerTrack]) {
        recordTrackCounts(for: source, tracks: tracks, chapterCount: nil)
    }

    func recordTrackCounts(for source: MediaSource, tracks: [FlayerTrack], chapterCount: Int?) {
        guard (source.url.isFileURL || source.driveID != nil), !source.isLiveStream, !source.isImage,
              !tracks.isEmpty || (storesChapterCount && (chapterCount ?? -1) >= 0),
              let saved = MediaPersistence.source(source), let database,
              let mediaID = mediaID(forPath: Self.playbackPath(for: saved)) else { return }
        let embedded = tracks.lazy.filter { !$0.isExternal }
        if (try? storeTrackCounts(in: database, mediaID: mediaID,
                                  audio: embedded.filter { $0.id.kind == .audio }.count,
                                  subtitle: embedded.filter { $0.id.kind == .subtitle }.count,
                                  chapterCount: chapterCount, chaptersOnly: tracks.isEmpty)) != nil {
            notifyWatchStateChanged()
        }
    }

    @discardableResult
    private func recordOpened(_ source: MediaSource, liveRoom: LiveRoomInfo? = nil) -> LiveHistoryVisit? {
        guard let database else { return nil }
        let room = liveRoom.flatMap { $0.isLive == true && Self.isLiveHistoryPage(source.url) ? $0 : nil }
        let freshTitle = room == nil ? source.displayTitle : MediaSource(url: source.url).displayTitle
        let requestedPath = Self.playbackPath(for: source)
        let now = Date().timeIntervalSince1970
        // Filesystem metadata is only a best-effort hint for a new row, not its identity.
        // Never stat a volume under an SQLite writer lock, or on the normal repeated-open path.
        var fileSize: Int64 = 0
        var modified = now
        if source.url.isFileURL, mediaID(forPath: requestedPath) == nil,
           let attributes = try? fileManager.attributesOfItem(atPath: source.url.path) {
            fileSize = (attributes[.size] as? NSNumber)?.int64Value ?? 0
            modified = (attributes[.modificationDate] as? Date)?.timeIntervalSince1970 ?? now
        }
        do {
            let record = try database.transaction { () -> (id: Int64, isNew: Bool, visit: LiveHistoryVisit?) in
                let path = try CloudDriveAddress.existingLibraryPath(for: requestedPath, in: database)
                // The lookup that decides UPDATE vs INSERT must occur in this write transaction.
                let existingID = try database.scalarInt("SELECT id FROM media WHERE path = ? LIMIT 1", [.text(path)])
                let recordID: Int64
                if let existingID {
                    try database.run("UPDATE media SET last_played = ?, play_count = play_count + 1 WHERE id = ?",
                                     [.real(now), .integer(existingID)])
                    recordID = existingID
                } else {
                    try database.run("""
                        INSERT INTO media (path, title, kind, container, file_size, date_added, date_modified, last_played, play_count)
                        VALUES (?, ?, ?, ?, ?, ?, ?, ?, 1)
                        """, [.text(path), .text(freshTitle), .text(source.kind.rawValue),
                             .text(source.url.pathExtension.lowercased()), .integer(fileSize),
                             .real(now), .real(modified), .real(now)])
                    recordID = database.lastInsertRowID
                }
                try database.run("INSERT INTO history (media_id, path, title, played_at, position) VALUES (?, ?, ?, ?, 0)",
                                 [.integer(recordID), .text(requestedPath), .text(source.displayTitle), .real(now)])
                let historyID = database.lastInsertRowID
                var visit: LiveHistoryVisit?
                if let room {
                    let title = room.titleIsFallback ? nil : Self.safeRoomText(room.title, source: source)
                    let artist = Self.safeRoomText(room.streamer, source: source)
                    if title != nil || artist != nil {
                        try database.run("UPDATE media SET title=COALESCE(?,title), artist=COALESCE(?,artist) WHERE id=?",
                                         [title.map(SQLiteValue.text) ?? .null, artist.map(SQLiteValue.text) ?? .null, .integer(recordID)])
                    }
                    visit = LiveHistoryVisit(id: recordID, historyID: historyID, path: path, revision: historyRevision)
                }
                // Read the existing chronological index and delete only the surplus (usually zero or one),
                // rather than checking every row against a materialized set of 1,000 retained IDs.
                try database.run("DELETE FROM history WHERE id IN (SELECT id FROM history ORDER BY played_at DESC LIMIT -1 OFFSET 1000)")
                return (recordID, existingID == nil, visit)
            }
            // Publish and launch asynchronous metadata work only after a successful COMMIT.
            refreshRecent()
            refreshHistory()
            refreshStatistics()
            notifyWatchStateChanged()
            if record.visit != nil { refreshFavorites() }
            if source.url.isFileURL, record.id > 0 {
                let tracksMissing = !tracksWereProbed(mediaID: record.id)
                let needsMetadata = record.isNew || duration(for: source.url) <= 0
                if tracksMissing || needsMetadata {
                    startPlaybackMetadataProbe(source: source, mediaID: record.id, needsMetadata: needsMetadata, needsTrackCounts: tracksMissing)
                } else if storesChapterCount && source.isLocalFile && source.driveID == nil && !source.isLiveStream && !source.isImage {
                    chapterBackfill.enqueue(mediaID: record.id, in: self)
                }
            }
            return record.visit
        } catch {
            lastError = error.localizedDescription
            Log.library.error("Library noteOpened failed: \(error.localizedDescription, privacy: .public)")
            return nil
        }
    }

    /// Persists the resume position for the current media (called periodically).
    public func saveResumePosition(url: URL, seconds: Double) {
        saveResumePosition(path: storedPath(for: url), seconds: seconds)
    }

    /// Runtime metadata supplies duration for both local files and network items, letting the 95 % rule mark local films watched.
    func saveResumePosition(source: MediaSource, seconds: Double, duration: Double? = nil) {
        guard CloudDriveAddress.matchesDeclaredAccount(of: source) else { return }
        saveResumePosition(path: Self.playbackPath(for: source), seconds: seconds, duration: duration)
    }

    private func saveResumePosition(path requested: String, seconds: Double, duration: Double? = nil) {
        guard seconds.isFinite, let database,
              let path = try? CloudDriveAddress.existingLibraryPath(for: requested, in: database),
              let activeID = try? database.scalarInt("SELECT id FROM media WHERE path = ?", [.text(path)]) else { return }
        let rows = (try? database.query("SELECT duration, resume_position, watched FROM media WHERE id = ?", [.integer(activeID)])) ?? []
        let previousRow = rows.first
        let previousDuration = previousRow?["duration"]?.doubleValue ?? 0
        let previousPosition = previousRow?["resume_position"]?.doubleValue ?? 0
        let previousWatched = (previousRow?["watched"]?.intValue ?? 0) != 0
        let measuredDuration = duration.flatMap { $0.isFinite && $0 > 0 ? $0 : nil }
        let total = measuredDuration ?? previousDuration
        var position = max(0, seconds)
        var watched = 0
        if total > 30, position >= total * 0.95 {
            watched = 1
            position = 0
        }
        let newWatched = previousWatched || (watched != 0)
        let durationBecameKnown = previousDuration <= 0 && (measuredDuration ?? 0) > 0
        let baselinePosition = lastYieldedResumePosition[path] ?? previousPosition
        let movedEnough = abs(position - baselinePosition) >= 1.0
        do {
            try database.run("""
                UPDATE media SET resume_position = ?, last_played = ?, watched = MAX(watched, ?), play_count = MAX(play_count, 1),
                                 duration = COALESCE(?, duration)
                WHERE id = ?
                """, [.real(position), .real(Date().timeIntervalSince1970), .integer(Int64(watched)),
                      measuredDuration.map(SQLiteValue.real) ?? .null, .integer(activeID)])
            if newWatched != previousWatched || durationBecameKnown || movedEnough {
                if lastYieldedResumePosition.count >= Self.lastYieldedPositionLimit {
                    lastYieldedResumePosition.removeAll(keepingCapacity: true)
                }
                lastYieldedResumePosition[path] = position
                notifyWatchStateChanged()
            } else if lastYieldedResumePosition[path] == nil {
                if lastYieldedResumePosition.count >= Self.lastYieldedPositionLimit {
                    lastYieldedResumePosition.removeAll(keepingCapacity: true)
                }
                lastYieldedResumePosition[path] = previousPosition
            }
        } catch {
            lastError = error.localizedDescription
        }
    }

    public func markWatched(url: URL, watched: Bool = true) {
        guard let database, let mediaID = mediaID(for: url) else { return }
        let changed = (try? database.run("UPDATE media SET watched = ?, resume_position = CASE WHEN ? = 1 THEN 0 ELSE resume_position END WHERE id = ?",
                                         [.integer(watched ? 1 : 0), .integer(watched ? 1 : 0), .integer(mediaID)])) ?? 0
        if watched { lastYieldedResumePosition.removeValue(forKey: storedPath(for: url)) }
        refreshRecent()
        refreshStatistics()
        if changed > 0 { notifyWatchStateChanged() }
    }

    /// Detects whether a local file is still being written or downloaded so lazy duration repair never marks an
    /// incomplete download watched (070-decision §6, F5).
    ///
    /// A file is treated as growing when any of the following hold:
    /// 1. Its own extension is a known partial-download suffix (`.part`, `.crdownload`, `.download`, `.!qb`, `.bc!`, `.tmp`, `.partial`, `.aria2`, `.ytdl`, `.downloading`), or a sibling download marker exists (`<path>.aria2`, `<path>.part`, `<path>.!qb`, `<path>.bc!`, `<path>.crdownload`, `<path>.download`, `<path>.ytdl`).
    /// 2. Its size is `<= 0` or cannot be stat'd before or after probing.
    /// 3. Its file size or modification timestamp changed between the pre-probe stat and the post-probe stat.
    /// 4. Its modification timestamp is within `quietWindow` (10 seconds) of `now` (or in the future), indicating recent writes.
    struct LocalFileGrowthCheck: Sendable {
        struct Snapshot: Equatable, Sendable {
            var size: Int64
            var modifiedAt: Date
        }

        static let defaultQuietWindow: TimeInterval = 10.0
        static let partialDownloadExtensions: Set<String> = [
            "part", "crdownload", "download", "!qb", "bc!", "tmp", "partial", "aria2", "ytdl", "downloading"
        ]
        static let sidecarDownloadSuffixes: [String] = [
            ".aria2", ".part", ".!qb", ".bc!", ".crdownload", ".download", ".ytdl"
        ]

        var quietWindow: TimeInterval
        var now: @Sendable () -> Date
        var stat: @Sendable (URL) -> Snapshot?
        var fileExists: @Sendable (String) -> Bool

        init(
            quietWindow: TimeInterval = defaultQuietWindow,
            now: @escaping @Sendable () -> Date = { Date() },
            stat: @escaping @Sendable (URL) -> Snapshot? = Self.liveStat,
            fileExists: @escaping @Sendable (String) -> Bool = { FileManager.default.fileExists(atPath: $0) }
        ) {
            self.quietWindow = quietWindow
            self.now = now
            self.stat = stat
            self.fileExists = fileExists
        }

        static func liveStat(_ url: URL) -> Snapshot? {
            guard url.isFileURL,
                  let attrs = try? FileManager.default.attributesOfItem(atPath: url.path),
                  let size = (attrs[.size] as? NSNumber)?.int64Value,
                  let modified = attrs[.modificationDate] as? Date else {
                return nil
            }
            return Snapshot(size: size, modifiedAt: modified)
        }

        func hasActiveDownloadMarker(for url: URL) -> Bool {
            guard url.isFileURL else { return true }
            let ext = url.pathExtension.lowercased()
            if Self.partialDownloadExtensions.contains(ext) { return true }
            let base = url.path
            return Self.sidecarDownloadSuffixes.contains { fileExists(base + $0) }
        }

        /// Returns a pre-probe snapshot only when the file already looks settled; nil means the file is missing or growing.
        func preProbeSnapshot(for url: URL) -> Snapshot? {
            guard url.isFileURL, !hasActiveDownloadMarker(for: url),
                  let snap = stat(url), snap.size > 0 else {
                return nil
            }
            let age = now().timeIntervalSince(snap.modifiedAt)
            guard age >= quietWindow else { return nil }
            return snap
        }

        /// Confirms the file did not change during the probe and still looks settled afterwards.
        func isSettledAfterProbe(url: URL, before: Snapshot) -> Bool {
            guard url.isFileURL, !hasActiveDownloadMarker(for: url),
                  let after = stat(url), after.size > 0 else {
                return false
            }
            guard after.size == before.size, after.modifiedAt == before.modifiedAt else {
                return false
            }
            let age = now().timeIntervalSince(after.modifiedAt)
            return age >= quietWindow
        }
    }

    /// Lazily repairs a local file row whose stored `duration <= 0` once an off-main probe returns a settled duration (070-decision §6).
    /// Writes nothing when `persistHistory == false` or when the row already has a positive duration.
    /// Applies the existing 95 % watched rule (`duration > 30 && previousPosition >= duration * 0.95`).
    @discardableResult
    func repairLocalDuration(url: URL, duration measuredDuration: Double, persistHistory: Bool) -> Bool {
        guard persistHistory, url.isFileURL, measuredDuration.isFinite, measuredDuration > 0,
              let database else { return false }
        let path = storedPath(for: url)
        guard let activeID = mediaID(forPath: path),
              let row = (try? database.query("SELECT duration, resume_position, watched FROM media WHERE id = ?", [.integer(activeID)]))?.first else {
            return false
        }
        let previousDuration = row["duration"]?.doubleValue ?? 0
        guard previousDuration <= 0 else { return false }
        let previousPosition = row["resume_position"]?.doubleValue ?? 0
        // A settled-looking partial download can yield a shorter duration than a point the user
        // already reached. Do not throw away that resume position; leave the row eligible for repair.
        guard previousPosition <= measuredDuration + max(1, measuredDuration * 0.01) else { return false }
        let markWatchedNow = measuredDuration > 30 && previousPosition >= measuredDuration * 0.95
        do {
            if markWatchedNow {
                try database.run(
                    "UPDATE media SET duration = ?, watched = 1, resume_position = 0 WHERE id = ?",
                    [.real(measuredDuration), .integer(activeID)]
                )
                lastYieldedResumePosition.removeValue(forKey: path)
            } else {
                try database.run(
                    "UPDATE media SET duration = ? WHERE id = ?",
                    [.real(measuredDuration), .integer(activeID)]
                )
            }
            refreshRecent()
            refreshStatistics()
            notifyWatchStateChanged()
            return true
        } catch {
            lastError = error.localizedDescription
            return false
        }
    }

    // MARK: Batch watch state & marking (B3, B4, B10)

    nonisolated static let watchStateBatchSize = MediaLibraryWatchReader.batchSize

    /// Number of batched SQL queries executed by `watchStates(for:)` (for tests).
    nonisolated var watchStateQueryCount: Int { watchReader.queryCount }

    /// Number of `watchStates(for:)` SQL queries that ran on the main thread (always 0).
    nonisolated var watchStateMainThreadQueryCount: Int { watchReader.mainThreadQueryCount }

    /// Reads watch state and technical facts for `paths` in batches of 500 off the main actor, over a separate
    /// read-only SQLite connection so reads stay safe alongside WAL playback writes. Missing paths are omitted.
    nonisolated func watchStates(for paths: [String]) async -> [String: DriveWatchState] {
        await watchReader.watchStates(for: paths)
    }

    /// Marks every persistable source in one transaction, inserting a `media` row when a file has never been played.
    /// Watched sets `watched = 1, resume_position = 0`; unwatched sets `watched = 0, resume_position = 0`.
    /// With `persistHistory == false` nothing is written and `DriveMarkResult.refusedHistoryOff` is returned.
    /// Never stats files on disk; new rows start with `file_size = 0` and `date_modified = NULL` (filled later by a probe or scan).
    @discardableResult
    func setWatched(_ sources: [MediaSource], watched: Bool, persistHistory: Bool) -> DriveMarkResult {
        guard persistHistory else { return .refusedHistoryOff }
        guard !sources.isEmpty else { return DriveMarkResult() }
        guard let database else {
            return DriveMarkResult(notMarked: sources.map(Self.playbackPath(for:)))
        }

        var seen = Set<String>()
        var targets: [(source: MediaSource, path: String)] = []
        var rejected: [String] = []
        var allPaths: [String] = []
        for source in sources {
            let rawPath = Self.playbackPath(for: source)
            guard !source.isLiveStream,
                  let saved = MediaPersistence.source(source) ?? MediaPersistence.resumeSource(source) else {
                if seen.insert(rawPath).inserted {
                    rejected.append(rawPath)
                    allPaths.append(rawPath)
                }
                continue
            }
            let path = Self.playbackPath(for: saved)
            if seen.insert(path).inserted {
                targets.append((saved, path))
                allPaths.append(path)
            }
        }

        guard !targets.isEmpty else {
            return DriveMarkResult(marked: [], notMarked: rejected)
        }

        let now = Date().timeIntervalSince1970
        let watchedValue: Int64 = watched ? 1 : 0
        var storedPaths: [String] = []
        do {
            try database.transaction {
                for (saved, requested) in targets {
                    let path = try CloudDriveAddress.existingLibraryPath(for: requested, in: database)
                    storedPaths.append(path)
                    try database.run("""
                        INSERT INTO media (path, title, kind, container, file_size, date_added, date_modified,
                                           last_played, play_count, resume_position, watched)
                        VALUES (?, ?, ?, ?, 0, ?, NULL, NULL, 0, 0, ?)
                        ON CONFLICT(path) DO UPDATE SET watched = excluded.watched, resume_position = 0
                        """, [.text(path), .text(saved.displayTitle), .text(saved.kind.rawValue),
                             .text(saved.url.pathExtension.lowercased()),
                             .real(now), .integer(watchedValue)])
                }
            }
        } catch {
            lastError = error.localizedDescription
            Log.library.error("Library setWatched failed: \(Self.safeErrorSummary(error), privacy: .public)")
            return DriveMarkResult(marked: [], notMarked: allPaths)
        }

        for path in storedPaths {
            lastYieldedResumePosition.removeValue(forKey: path)
        }
        refreshRecent()
        refreshStatistics()
        notifyWatchStateChanged()
        return DriveMarkResult(marked: targets.map(\.path), notMarked: rejected)
    }

    /// A new stream per caller for changes to watch state or favorites shared with Cinema.
    func watchStateChanges() -> AsyncStream<Void> {
        let (stream, continuation) = AsyncStream.makeStream(of: Void.self, bufferingPolicy: .bufferingNewest(1))
        let id = UUID()
        continuation.onTermination = { [weak self] _ in
            Task { @MainActor in self?.watchStateListeners[id] = nil }
        }
        watchStateListeners[id] = continuation
        return stream
    }

    /// Total synchronous watch-state notifications emitted by this library (for deterministic negative tests).
    private(set) var watchStateNotificationCount = 0
    private static let lastYieldedPositionLimit = 2_000
    private var lastYieldedResumePosition: [String: Double] = [:]

    func notifyWatchStateChanged() {
        watchStateNotificationCount += 1
        for listener in watchStateListeners.values { listener.yield() }
    }

    /// The organizer's SQLite transaction has committed. Do not manufacture a replacement ID
    /// by rescanning unrelated files: catalog membership was updated with the SQLite path change.
    func organizerDidFinish(_ receipt: LocalFileOrganizer.Receipt, root: URL) async {
        var changed = Set<String>()
        let base = root.standardizedFileURL.path
        for (i,e) in receipt.entries.enumerated() {
            changed.formUnion(OrganizerLibraryIndex.variants(base + "/" + e.from))
            if let to = e.to { changed.formUnion(OrganizerLibraryIndex.variants(base + "/" + to)) }
            else { changed.insert("flayer-organizer-trash://local/\(receipt.id.uuidString)/\(i)") }
        }
        for p in changed { lastYieldedResumePosition.removeValue(forKey: p) }
        let marks = Array(repeating:"?",count:changed.count).joined(separator:",")
        let replacements = Dictionary(uniqueKeysWithValues: queryItems(
            "SELECT * FROM media WHERE path IN (\(marks))", changed.map(SQLiteValue.text)
        ).map { ($0.id,$0) })
        // Unrelated media probes remain active. The same SQLite IDs invalidate only their own probes.
        for id in replacements.keys { trackProbes.removeValue(forKey:id)?.task.cancel() }
        let current = items
        refreshAll()
        if !current.isEmpty && !replacements.isEmpty { items = current.map { replacements[$0.id] ?? $0 } }
        notifyWatchStateChanged()
        // The durable index transaction already reconciled just the selected catalog entries.

    }

    public func setRating(_ rating: Int, for url: URL) {
        guard let database, let mediaID = mediaID(for: url) else { return }
        try? database.run("UPDATE media SET rating = ? WHERE id = ?", [.integer(Int64(max(0, min(5, rating)))), .integer(mediaID)])
    }

    public func deleteItem(url: URL) {
        guard let database, let mediaID = mediaID(for: url) else { return }
        let path = storedPath(for: url)
        trackProbes.removeValue(forKey: mediaID)?.task.cancel()
        do {
            try database.transaction {
                try database.run("DELETE FROM history WHERE media_id = ?", [.integer(mediaID)])
                try database.run("DELETE FROM favorites WHERE media_id = ?", [.integer(mediaID)])
                try database.run("DELETE FROM subtitles WHERE media_id = ?", [.integer(mediaID)])
                try database.run("DELETE FROM bookmarks WHERE media_id = ?", [.integer(mediaID)])
                if database.tableExists(VodItemStore.tableName) {
                    try database.run("DELETE FROM vod_item WHERE path = ?", [.text(path)])
                }
                try database.run("DELETE FROM media WHERE id = ?", [.integer(mediaID)])
            }
            removeOwnedRoomPicture(path)
            onVodPathsRemoved?([path])
        } catch {
            lastError = error.localizedDescription
        }
        refreshAll()
        notifyWatchStateChanged()
    }

    /// 清除播放历史: the play history, what the recent list is built from (`last_played`), resume positions and
    /// the finished / play-count marks of every item, and everything the poster wall derived from them
    /// (identification rows, and every artwork record and file that is not an image the user chose).
    /// Keeps media with a reason to exist independently of playback, and deletes playback-only rows.
    @discardableResult
    public func clearHistory() -> HistoryClearResult {
        clearHistory(translationCacheDirectory: nil)
    }

    @discardableResult
    func clearHistory(translationCacheDirectory: URL?) -> HistoryClearResult {
        guard let database else {
            lastError = "Library database unavailable"
            return .databaseUnavailable
        }
        let copies = try? OfflineEpisodeDisk.storedIdentities(beside: databaseURL)
        do {
            try database.transaction {
                let rows = try offlineRows(for: (copies ?? []) + offlineTransfers.values.flatMap { $0 })
                var retainedIDs = Set(rows.keys.map(\.mediaID))
                if copies == nil {
                    // We cannot check the store's locators. Keep only rows eligible to be personal-file originals.
                    for row in try database.query("SELECT id,path FROM media WHERE id > 0 AND (path LIKE 'https://%' OR path LIKE 'http://%')") {
                        guard let id = row["id"]?.intValue, let path = row["path"]?.stringValue,
                              let url = URL(string: path), !url.hasDirectoryPath,
                              OfflinePersonalFileSource.clean(url), !WebDAVClient.hasEncodedSeparatorOrDot(url),
                              OfflinePersonalFileSource.mediaExtensions.contains(url.pathExtension.lowercased()) else { continue }
                        retainedIDs.insert(id)
                    }
                }
                // Only database Int64 primary keys enter the predicate, never paths or catalog text.
                let ids = retainedIDs.map { String($0) }.joined(separator: ",")
                let keep = Self.retainedWithoutPlayback + (ids.isEmpty ? "" : " OR media.id IN (\(ids))")
                try database.run("DELETE FROM history")
                try SeriesTrackStore.clear(database)
                if database.tableExists(VodItemStore.tableName) {
                    try database.run("DELETE FROM vod_item")
                }
                try database.run("DELETE FROM cloud_item")
                // A downloaded subtitle recorded as manual points into a folder that was just cleared: drop the record,
                // so it neither dangles nor keeps its media row alive. The user's own files are not in these folders.
                for folder in [subtitleCaches.online, subtitleCaches.classicOnline] {
                    let prefix = storedPath(for: folder).replacingOccurrences(of: "\\", with: "\\\\")
                        .replacingOccurrences(of: "%", with: "\\%").replacingOccurrences(of: "_", with: "\\_") + "/%"
                    try database.run("DELETE FROM subtitles WHERE path LIKE ? ESCAPE '\\'", [.text(prefix)])
                }
                // The subtitle table predates cascading references. Remove the automatic associations
                // of deleted media in the same transaction, leaving the actual subtitle files alone.
                try database.run("""
                    DELETE FROM subtitles WHERE media_id IN (
                        SELECT id FROM media WHERE NOT (\(keep))
                    )
                    """)
                try database.run("DELETE FROM media WHERE NOT (\(keep))")
                // Drive track counts come from playback even if the media row survives as a favorite or bookmark.
                try database.run("DELETE FROM media_track_counts WHERE media_id IN (SELECT id FROM media WHERE path NOT LIKE '/%' AND instr(path, '://') > 0)")
                if storesChapterCount {
                    try database.run("DELETE FROM media_chapter_counts WHERE media_id IN (SELECT id FROM media WHERE path NOT LIKE '/%' AND instr(path, '://') > 0)")
                }
                _ = try resetLiveRoomRows(try database.query("SELECT id,path FROM media WHERE path LIKE 'https://%' OR path LIKE 'http://%'"), in: database)
                try database.run("UPDATE media SET last_played = NULL, resume_position = 0, watched = 0, play_count = 0, thumbnail_path = NULL")
            }
        } catch {
            lastError = error.localizedDescription
            return .transactionFailed
        }
        // This actor does not suspend across the transaction; fence probes only once it commits.
        historyRevision &+= 1
        cancelPlaybackMetadataProbes()
        var failures: [String] = []
        func clear(_ label: String, _ work: () throws -> Void) {
            do { try work() } catch { failures.append(label) }
        }
        sessionCloudItems.removeAll()
        clear("thumbnails") {
            // Only touch the app-owned cache; user-provided thumbnail paths are references, never delete targets.
            let fm = FileManager.default
            if (try? fm.attributesOfItem(atPath: thumbnailsDirectory.path)) != nil {
                try fm.removeItem(at: thumbnailsDirectory)
            }
            try fm.createDirectory(at: thumbnailsDirectory, withIntermediateDirectories: true)
        }
        clear("web") { try webResolutionCache.clearChecked() }
        clear("live") { try liveRecents.clearChecked() }
        clear("subtitles") { try subtitleCaches.clear(translationDirectory: translationCacheDirectory) }
        DriveFrameCache.clear(in: artworkDirectories)
        clear("artwork") {
            if let store = artworkStore {
                try store.clearAutomatic()
            } else {
                // The automatic rows can still be cleared if creating the secondary store failed.
                // Report partial: its files cannot then be certified as removed.
                try database.transaction {
                    try database.run("DELETE FROM media_identity")
                    try database.run("DELETE FROM artwork WHERE source != 'user'")
                    for table in ["online_match_cache", "film_collection_member", "series_unit_decision"] where database.tableExists(table) {
                        try database.execute("DELETE FROM " + table)
                    }
                }
                throw SQLiteError.execute("artwork file cache unavailable")
            }
        }
        lastYieldedResumePosition.removeAll()
        watchReader.clearCachedStates()
        onVodHistoryCleared?()
        refreshAll()
        items = recentItems   // the default list is the recent list: no stale rows after a clear
        notifyWatchStateChanged()
        lastError = failures.isEmpty ? nil : "Cache cleanup incomplete: " + failures.joined(separator: ", ")
        if copies == nil { return .offlineIndexUnreadable(cacheFailures: failures) }
        return failures.isEmpty ? .committed : .partial(cacheFailures: failures)
    }

    /// 从最近播放中移除: the files leave the recent list and the history, and lose their resume position and watched mark,
    /// as if they had never been played; what the poster wall derived for them (identification rows and the automatic poster
    /// of `titleKeys`) goes too. Favorites, bookmarks, subtitles and the media rows themselves stay.
    /// An image or a match the user chose for a title is kept.
    public func removeFromRecent(mediaIDs: [Int64], titleKeys: [String] = []) {
        guard let database, !mediaIDs.isEmpty else { return }
        var removedPaths: [String] = []
        let ids = Array(Set(mediaIDs)).sorted()
        do {
            let hasVod = database.tableExists(VodItemStore.tableName)
            try database.transaction {
                for start in stride(from: 0, to: ids.count, by: 500) {
                    let chunk = ids[start..<min(start + 500, ids.count)]
                    let marks = Array(repeating: "?", count: chunk.count).joined(separator: ",")
                    let values = chunk.map(SQLiteValue.integer)
                    let rows = try database.query("SELECT id,path FROM media WHERE id IN (\(marks))", values)
                    removedPaths += rows.compactMap { $0["path"]?.stringValue }
                    _ = try resetLiveRoomRows(rows, in: database)
                    try database.run("DELETE FROM history WHERE media_id IN (\(marks))", values)
                    if hasVod {
                        try database.run("DELETE FROM vod_item WHERE path IN (SELECT path FROM media WHERE id IN (\(marks)))", values)
                    }
                    try database.run("UPDATE media SET last_played = NULL, resume_position = 0, watched = 0, play_count = 0 WHERE id IN (\(marks))", values)
                }
            }
        } catch {
            lastError = error.localizedDescription
            return
        }
        for id in ids { trackProbes.removeValue(forKey: id)?.task.cancel() }
        removedPaths.forEach(removeOwnedRoomPicture)
        if !removedPaths.isEmpty { onVodPathsRemoved?(removedPaths) }
        artworkStore?.forget(mediaIDs: mediaIDs, titleKeys: titleKeys)
        refreshFavorites()
        refreshRecent()
        refreshHistory()
        refreshStatistics()
        items = recentItems
        notifyWatchStateChanged()
    }

    /// Removes opened network addresses (the "open URL" drop-down history); local files stay.
    public func clearURLHistory() {
        webResolutionCache.clear()
        liveRecents.clear()
        // An organizer tombstone retains a local file's history for Undo; it is not a network address.
        guard let database else { return }
        do {
            let paths = try database.transaction {
                let rows = try database.query("SELECT id,path FROM media WHERE path LIKE 'https://%' OR path LIKE 'http://%'")
                let paths = try resetLiveRoomRows(rows, in: database)
                try database.run("DELETE FROM history WHERE path LIKE '%://%' AND path NOT LIKE 'flayer-organizer-trash:%'")
                return paths
            }
            paths.forEach(removeOwnedRoomPicture)
            if !paths.isEmpty {
                refreshRecent(); refreshFavorites(); refreshStatistics(); notifyWatchStateChanged()
            }
            refreshHistory()
        } catch { lastError = error.localizedDescription }
    }

    // MARK: Search

    private static let retainedWithoutPlayback = """
        media.folder_id IS NOT NULL OR media.rating > 0
        OR EXISTS (SELECT 1 FROM favorites WHERE media_id = media.id)
        OR EXISTS (SELECT 1 FROM bookmarks WHERE media_id = media.id)
        OR EXISTS (SELECT 1 FROM subtitles WHERE media_id = media.id AND auto_loaded = 0)
        OR media.path IN (SELECT path FROM playlist_items)
        """

    /// Searches the library and publishes the results into items.
    public func search(_ query: String) {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            items = recentItems
            return
        }
        items = searchResults(trimmed, limit: 500)
    }

    public func searchResults(_ query: String, limit: Int = 200) -> [LibraryItem] {
        let literal = query.replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "%", with: "\\%").replacingOccurrences(of: "_", with: "\\_")
        let pattern = "%" + literal + "%"
        return queryItems(#"""
            SELECT * FROM media
            WHERE (last_played IS NOT NULL OR \#(Self.retainedWithoutPlayback))
              AND (title LIKE ? ESCAPE '\' OR path LIKE ? ESCAPE '\' OR artist LIKE ? ESCAPE '\' OR album LIKE ? ESCAPE '\')
            ORDER BY last_played DESC, date_added DESC LIMIT ?
            """#, [.text(pattern), .text(pattern), .text(pattern), .text(pattern), .integer(Int64(limit))])
    }

    /// Indexed descendant range, bounded and read-only. Opaque cloud item IDs carry no folder ancestry.
    func newestStillItems(in folder: URL, limit: Int = 60) -> [LibraryItem] {
        guard limit > 0, folder.user == nil, folder.password == nil, folder.query == nil, folder.fragment == nil,
              folder.isFileURL || (["http", "https"].contains(folder.scheme?.lowercased() ?? "") && folder.host != nil)
        else { return [] }
        let path = folder.isFileURL ? folder.standardizedFileURL.path : folder.absoluteString
        let root = path.hasSuffix("/") ? String(path.dropLast()) : path
        // Audio files are left out before the limit. LIKE ignores the case of ASCII letters.
        let audio = LibraryItem.audioExtensions.sorted()
        let videosOnly = String(repeating: " AND path NOT LIKE ?", count: audio.count)
        // In the BINARY collation '0' is the immediate successor of '/': underscores and % are literal.
        guard let database, let rows = try? database.query("""
            SELECT * FROM media WHERE path >= ? AND path < ?\(videosOnly)
            ORDER BY date_added DESC,id LIMIT ?
            """, [.text(root + "/"), .text(root + "0")] + audio.map { .text("%." + $0) }
                + [.integer(Int64(min(limit, 60)))]) else { return [] }
        return rows.compactMap { row in
            guard var item = Self.item(fromRow: row), let added = row["date_added"]?.doubleValue, added.isFinite else { return nil }
            // A legacy zero is an old row, not "now". Keep the stored order across the cinema and listing merge.
            item.dateAdded = Date(timeIntervalSince1970: added)
            return item
        }
    }

    public func allItems(limit: Int = 500) -> [LibraryItem] {
        queryItems("SELECT * FROM media ORDER BY date_added DESC LIMIT ?", [.integer(Int64(limit))])
    }

    public func recent(limit: Int = 50) -> [LibraryItem] {
        queryItems("SELECT * FROM media WHERE last_played IS NOT NULL ORDER BY last_played DESC LIMIT ?",
                   [.integer(Int64(limit))])
    }

    public func items(inFolder folderID: Int64, limit: Int = 500) -> [LibraryItem] {
        queryItems("SELECT * FROM media WHERE folder_id = ? ORDER BY path ASC LIMIT ?",
                   [.integer(folderID), .integer(Int64(limit))])
    }

    // MARK: Folders & scanning

    @discardableResult
    public func addFolder(_ url: URL, recursive: Bool = true) -> LibraryFolder? {
        guard let database, url.isFileURL else { return nil }
        let path = url.standardizedFileURL.path
        do {
            try database.run("""
                INSERT INTO folders (path, recursive, date_added, item_count) VALUES (?, ?, ?, 0)
                ON CONFLICT(path) DO UPDATE SET recursive = excluded.recursive
                """, [.text(path), .integer(recursive ? 1 : 0), .real(Date().timeIntervalSince1970)])
            refreshFolders()
            return folders.first { $0.url.path == path }
        } catch {
            lastError = error.localizedDescription
            return nil
        }
    }

    public func removeFolder(id: Int64) {
        try? database?.run("DELETE FROM folders WHERE id = ?", [.integer(id)])
        refreshFolders()
        if !folders.contains(where: { $0.id == id }) { catalogScanErrors[id] = nil }
    }

    /// Scans every configured folder for new/changed media files.
    public func scanAllFolders() async {
        guard !isScanning, database != nil else { return }
        isScanning = true
        scanProgress = 0
        defer {
            isScanning = false
            scanProgress = 0
            scanStatus = ""
        }
        let targets = folders
        guard !targets.isEmpty else {
            scanStatus = "No library folders configured"
            return
        }
        for (index, folder) in targets.enumerated() {
            if Task.isCancelled { break }
            scanStatus = "Scanning " + folder.url.lastPathComponent
            if await scanFolder(folder) == .cancelled { break }
            scanProgress = Double(index + 1) / Double(targets.count)
        }
        refreshAll()
        notifyWatchStateChanged()
    }

    /// Commit small batches; never hold a database transaction across a metadata await. A cancelled
    /// or failed scan preserves prior commits and counts but never overwrites the last successful scan.
    @discardableResult
    public func scanFolder(_ requested: LibraryFolder) async -> ScanOutcome {
        if Task.isCancelled { return .cancelled }
        guard let database else {
            catalogScanErrors[requested.id] = .databaseUnavailable
            lastError = LibraryCatalogError.databaseUnavailable.localizedDescription
            return .failed
        }
        func failed(_ error: Error) -> ScanOutcome {
            lastError = error.localizedDescription
            // An in-flight scan must not repopulate an error for a folder removed during its await.
            if folders.contains(where: { $0.id == requested.id }) {
                catalogScanErrors[requested.id] = (error as? LibraryCatalogError) ?? .scanIncomplete
            }
            return .failed
        }
        let folder: LibraryFolder, boundaries: LegacyCatalogBoundaries
        var stamp: SQLiteDatabase.ObservationStamp
        do {
            // Read the stamp first; a concurrent registration during setup forces a recheck.
            stamp = try database.observationStamp()
            let scope = try durableScanScope(requested, in: database)
            folder = scope.folder
            if let kind = scope.kind {
                guard activeCatalogScans.insert(folder.id).inserted else { return .failed }
                defer { activeCatalogScans.remove(folder.id) }
                try await scanCatalog(folder, kind: kind)
                catalogScanErrors[folder.id] = nil
                refreshFolders()
                refreshStatistics()
                notifyWatchStateChanged()
                return .completed
            }
            boundaries = try legacyCatalogBoundaries(folder, in: database)
        } catch is CancellationError { return .cancelled }
        catch { return failed(error) }
        let root = folder.url, recursive = folder.recursive
        let listing = Task.detached(priority: .utility) {
            try PlaylistStore.checkedMediaFiles(in: root, recursive: recursive, excludingSubtrees: boundaries.excludedSubtrees)
        }
        var touched: Set<Int64> = [folder.id]
        var changed = false
        defer {
            for id in touched {
                _ = try? database.run("UPDATE folders SET item_count = (SELECT COUNT(*) FROM media WHERE folder_id = ?) WHERE id = ?",
                                      [.integer(id), .integer(id)])
            }
            refreshFolders()
            refreshStatistics()
            if changed { notifyWatchStateChanged() }
        }
        do {
            let files = try await withTaskCancellationHandler(operation: { try await listing.value }, onCancel: { listing.cancel() })
            // Compute stable ownership from configured roots, rather than whichever scan ran last.
            func requireLegacyScope() throws {
                let now = try database.observationStamp()
                guard now != stamp else { return }
                guard try durableScanScope(folder, in: database).kind == nil,
                      try legacyCatalogBoundaries(folder, in: database) == boundaries else { throw LibraryCatalogError.sourceChanged }
                stamp = now
            }
            try requireLegacyScope()
            var ownership = LibraryScanOwnership(
                try durableScanFolders(database).map { ($0.id, $0.url.standardizedFileURL.path, $0.recursive) },
                fallback: folder.id)
            // Include old-library chapter availability in the path lookup, not a separate query per file.
            let lookup = storesChapterCount
                ? "SELECT m.*, c.media_id AS chapter_id FROM media m LEFT JOIN media_chapter_counts c ON c.media_id=m.id WHERE m.path=? LIMIT 1"
                : "SELECT * FROM media WHERE path=? LIMIT 1"
            var pending: [() throws -> Void] = []
            func flush() throws {
                guard !pending.isEmpty else { return }
                try Task.checkCancellation()
                try database.transaction {
                    try requireLegacyScope()
                    for write in pending { try write() }
                }
                changed = true
                pending.removeAll(keepingCapacity: true)
            }
            for (index, file) in files.enumerated() {
                try Task.checkCancellation()
                scanStatus = "Scanning " + file.lastPathComponent
                scanProgress = Double(index) / Double(files.count)
                let path = file.standardizedFileURL.path
                let owner = ownership.owners(path: path, directory: file.deletingLastPathComponent().standardizedFileURL.path).library
                let attributes = try fileManager.attributesOfItem(atPath: path)
                let size = (attributes[.size] as? NSNumber)?.int64Value ?? 0
                let modified = (attributes[.modificationDate] as? Date) ?? Date()
                let row = try database.query(lookup, [.text(path)]).first
                let existing = row.flatMap(Self.item(fromRow:))
                if let old = existing?.folderID { touched.insert(old) }
                touched.insert(owner)
                if let existing, existing.fileSize == size, existing.dateModified == modified,
                   existing.duration > 0, tracksWereProbed(mediaID: existing.id) {
                    if storesChapterCount && !boundaries.insideRegisteredMount && row?["chapter_id"]?.intValue == nil {
                        chapterBackfill.enqueue(mediaID: existing.id, in: self)
                    }
                    if existing.folderID != owner {
                        pending.append { _ = try database.run("UPDATE media SET folder_id = ? WHERE id = ?", [.integer(owner), .integer(existing.id)]) }
                    }
                } else {
                    var source = MediaSource(url: file)
                    source.title = file.deletingPathExtension().lastPathComponent
                    let candidate = source
                    // An externally changed plain folder may now be a metadata-only wall.
                    // Do not open another payload or commit a stale probe if its registration changed.
                    try requireLegacyScope()
                    let probe = boundaries.insideRegisteredMount ? nil : try? await metadataProbe(candidate)
                    try Task.checkCancellation()
                    pending.append {
                        if let probe {
                            _ = try self.upsert(metadata: probe.metadata, audioTrackCount: probe.audioTrackCount,
                                    subtitleTrackCount: probe.subtitleTrackCount, for: candidate, folderID: owner,
                                    dateModified: modified, inScanTransaction: true)
                        } else {
                            try self.upsertBasic(source: candidate, folderID: owner, fileSize: size, dateModified: modified)
                        }
                    }
                }
                if pending.count >= 32 { try flush() }
                if index % 32 == 31 { await Task.yield() }
            }
            try Task.checkCancellation()
            try flush()
            try database.transaction {
                try requireLegacyScope()
                try database.run("UPDATE folders SET last_scan = ? WHERE id = ?", [.real(Date().timeIntervalSince1970), .integer(folder.id)])
            }
            catalogScanErrors[folder.id] = nil
            return .completed
        } catch is CancellationError {
            return .cancelled
        } catch {
            return failed(error)
        }
    }

    func cancelPlaybackMetadataProbes() {
        chapterBackfill.cancel()
        for probe in trackProbes.values { probe.task.cancel() }
        trackProbes.removeAll()
    }

    /// Awaits every in-flight playback metadata probe (used by tests to avoid polling sleeps).
    func waitForPendingPlaybackMetadataProbes() async {
        while !trackProbes.isEmpty {
            let tasks = trackProbes.values.map(\.task)
            for task in tasks { await task.value }
        }
        await chapterBackfill.wait()
    }

    private func startPlaybackMetadataProbe(source: MediaSource, mediaID: Int64, needsMetadata: Bool, needsTrackCounts: Bool) {
        guard trackProbes[mediaID] == nil else { return }
        let token = UUID()
        let task = Task { [weak self] in
            guard let self, !Task.isCancelled else { return }
            defer {
                if trackProbes[mediaID]?.token == token { trackProbes[mediaID] = nil }
            }
            guard let probe = try? await self.metadataProbe(source),
                  let database, trackProbes[mediaID]?.token == token, self.mediaID(for: source.url) == mediaID,
                  !Task.isCancelled else { return }
            let storeTracks = needsTrackCounts && !tracksWereProbed(mediaID: mediaID)
            let durationStillZero = duration(for: source.url) <= 0
            // The playback engine may have supplied better counts while this probe ran.
            // Backfill only the previously unknown chapter fact in that case.
            let chapters = probe.metadata.probedChapterCount
            guard storeTracks || (needsMetadata && durationStillZero) || (storesChapterCount && chapters != nil) else { return }
            if needsMetadata && durationStillZero {
                if (try? upsert(metadata: probe.metadata, audioTrackCount: probe.audioTrackCount, subtitleTrackCount: probe.subtitleTrackCount,
                                for: source, folderID: nil, dateModified: nil, storeTrackCounts: storeTracks)) != nil {
                    refreshRecent()
                    refreshStatistics()
                    notifyWatchStateChanged()
                }
            } else {
                if (try? storeTrackCounts(in: database, mediaID: mediaID, audio: storeTracks ? probe.audioTrackCount : nil,
                                          subtitle: storeTracks ? probe.subtitleTrackCount : nil, chapterCount: chapters,
                                          chaptersOnly: !storeTracks, fillMissingChapterOnly: true)) != nil {
                    notifyWatchStateChanged()
                }
            }
        }
        trackProbes[mediaID] = (token, task)
    }

    @discardableResult
    private func upsert(metadata: MediaMetadata, audioTrackCount: Int?, subtitleTrackCount: Int?,
                        for source: MediaSource, folderID: Int64?, dateModified: Date?,
                        storeTrackCounts shouldStoreTracks: Bool = true, inScanTransaction: Bool = false) throws -> Int64 {
        guard let database else { throw SQLiteError.execute("database unavailable") }
        let path = storedPath(for: source.url)
        let title = metadata.title.isEmpty ? source.displayTitle : metadata.title
        let duration = metadata.duration
        let video = metadata.videoTracks.first
        let audio = metadata.audioTracks.first
        let now = Date()
        var modified = dateModified
        if modified == nil, let attributes = try? fileManager.attributesOfItem(atPath: source.url.path),
           let date = attributes[.modificationDate] as? Date {
            modified = date
        }
        let values: [SQLiteValue] = [
            .text(title), .text(metadata.container), .real(duration),
            .integer(Int64(video?.width ?? 0)), .integer(Int64(video?.height ?? 0)),
            .text(video?.codec ?? ""), .text(audio?.codec ?? ""),
            .integer(metadata.fileSize), .text(metadata.artist), .text(metadata.album),
            .real(Self.timestamp(modified)), folderID.map(SQLiteValue.integer) ?? .null
        ]
        let existingID = mediaID(forPath: path)
        func writeRow() throws -> Int64 {
            let id: Int64
            if let existingID {
                let folderValue = values[11]
                // A duration that is known is never replaced by 0 (a probe that could not read the container).
                let updateValues = Array(values.prefix(3)) + [values[2]] + Array(values[3..<11]) + [folderValue, folderValue, .integer(existingID)]
                try database.run("""
                    UPDATE media SET title=?, container=?, duration=CASE WHEN ? > 0 THEN ? ELSE duration END, width=?, height=?, video_codec=?, audio_codec=?,
                        file_size=?, artist=?, album=?, date_modified=?, folder_id = CASE WHEN ?>0 THEN ? ELSE folder_id END
                    WHERE id = ?
                    """, updateValues)
                id = existingID
            } else {
                try database.run("""
                    INSERT INTO media (path, kind, date_added, last_played, title, container, duration, width, height,
                                       video_codec, audio_codec, file_size, artist, album, date_modified, folder_id)
                    VALUES (?, ?, ?, NULL, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
                    """, [.text(path), .text(source.kind.rawValue), .real(now.timeIntervalSince1970)] + values)
                id = database.lastInsertRowID
            }
            if shouldStoreTracks || (storesChapterCount && metadata.probedChapterCount != nil) {
                try storeTrackCounts(in: database, mediaID: id, audio: shouldStoreTracks ? audioTrackCount : nil,
                                     subtitle: shouldStoreTracks ? subtitleTrackCount : nil, chapterCount: metadata.probedChapterCount,
                                     // The engine can publish chapters before its track list. A late playback
                                     // probe may only fill gaps, even when audio/subtitle counts were missing.
                                     chaptersOnly: !shouldStoreTracks, fillMissingChapterOnly: !inScanTransaction,
                                     replaceChapters: inScanTransaction && existingID != nil)
            }
            return id
        }
        let id = try inScanTransaction ? writeRow() : database.transaction { try writeRow() }
        if existingID == nil && !inScanTransaction { refreshStatistics() }
        return id
    }

    private func tracksWereProbed(mediaID: Int64) -> Bool {
        (try? database?.scalarInt("SELECT 1 FROM media_track_counts WHERE media_id = ?", [.integer(mediaID)])) == 1
    }

    private func storeTrackCounts(in database: SQLiteDatabase, mediaID: Int64, audio: Int?, subtitle: Int?,
                                  chapterCount: Int? = nil, chaptersOnly: Bool = false,
                                  fillMissingChapterOnly: Bool = false, replaceChapters: Bool = false) throws {
        if !chaptersOnly {
            try database.run("""
                INSERT INTO media_track_counts (media_id, audio_count, subtitle_count) VALUES (?, ?, ?)
                ON CONFLICT(media_id) DO UPDATE SET
                    audio_count = COALESCE(excluded.audio_count, media_track_counts.audio_count),
                    subtitle_count = COALESCE(excluded.subtitle_count, media_track_counts.subtitle_count)
                """, [.integer(mediaID), audio.map { .integer(Int64($0)) } ?? .null,
                      subtitle.map { .integer(Int64($0)) } ?? .null])
        }
        guard storesChapterCount else { return }
        if let chapterCount, chapterCount >= 0 {
            let update = fillMissingChapterOnly ? "NOTHING" : "UPDATE SET chapter_count = excluded.chapter_count"
            try database.run("""
                INSERT INTO media_chapter_counts (media_id, chapter_count) VALUES (?, ?)
                ON CONFLICT(media_id) DO \(update)
                """, [.integer(mediaID), .integer(Int64(chapterCount))])
        } else if replaceChapters {
            // A file replaced at the same path cannot inherit its predecessor's chapter count.
            try database.run("DELETE FROM media_chapter_counts WHERE media_id = ?", [.integer(mediaID)])
        }
    }

    /// Discover both optional tables with the original single schema check. This also
    /// supports read-only pre-upgrade v3 libraries without attempting to create anything.
    nonisolated static func technicalProjection(_ database: SQLiteDatabase) -> (fields: String, joins: String) {
        let rows = try? database.query("""
            SELECT name FROM sqlite_master WHERE type='table'
            AND name IN ('media_track_counts', 'media_chapter_counts')
            """)
        let names = Set((rows ?? []).compactMap { $0["name"]?.stringValue })
        var fields = "", joins = ""
        if names.contains("media_track_counts") {
            fields += ", t.audio_count, t.subtitle_count"
            joins += " LEFT JOIN media_track_counts t ON t.media_id = m.id"
        }
        if names.contains("media_chapter_counts") {
            fields += ", ch.chapter_count"
            joins += " LEFT JOIN media_chapter_counts ch ON ch.media_id = m.id"
        }
        return (fields, joins)
    }

    nonisolated static func storedChapterCount(in row: [String: SQLiteValue]) -> Int? {
        guard case .integer(let count)? = row["chapter_count"], count >= 0 else { return nil }
        return Int(exactly: count)
    }

    private func upsertBasic(source: MediaSource, folderID: Int64?, fileSize: Int64, dateModified: Date?) throws {
        guard let database else { return }
        let path = storedPath(for: source.url)
        let now = Date()
        try database.run("""
            INSERT INTO media (path, title, kind, container, file_size, date_added, date_modified, folder_id)
            VALUES (?, ?, ?, ?, ?, ?, ?, ?)
            ON CONFLICT(path) DO UPDATE SET folder_id = COALESCE(excluded.folder_id, media.folder_id)
            """, [.text(path), .text(source.displayTitle), .text(source.kind.rawValue),
                 .text(source.url.pathExtension.lowercased()), .integer(fileSize),
                 .real(now.timeIntervalSince1970), .real(Self.timestamp(dateModified)), folderID.map(SQLiteValue.integer) ?? .null])
    }

    // MARK: Favorites

    @discardableResult
    public func toggleFavorite(url: URL) -> Bool {
        do { return try toggleFavoritePersisted(url: url) }
        catch { lastError = error.localizedDescription; return isFavorite(url: url) }
    }

    /// Returns the committed favorite state. No probe, history row, resume point or play-count change.
    @discardableResult
    func toggleFavoritePersisted(url: URL) throws -> Bool {
        guard let database, let source = MediaPersistence.source(forURL: url, drives: drives)
                ?? MediaPersistence.source(MediaSource(url: url)) else { throw SQLiteError.execute("Favorite unavailable") }
        let requested = requestedStoragePath(for: source.url)
        guard requested != "nonpersistent-media" else { throw SQLiteError.execute("Favorite unavailable") }
        let result = try database.transaction {
            let path = try CloudDriveAddress.existingLibraryPath(for: requested, in: database)
            try database.run("""
                INSERT INTO media (path, title, kind, container, date_added) VALUES (?, ?, ?, ?, ?)
                ON CONFLICT(path) DO NOTHING
                """, [.text(path), .text(source.displayTitle), .text(source.kind.rawValue),
                      .text(source.url.pathExtension.lowercased()), .real(Date().timeIntervalSince1970)])
            guard let id = try database.scalarInt("SELECT id FROM media WHERE path = ?", [.text(path)])
                else { throw SQLiteError.execute("Favorite item unavailable") }
            if try database.run("DELETE FROM favorites WHERE media_id = ?", [.integer(id)]) > 0 { return false }
            try database.run("INSERT INTO favorites(media_id, date_added) VALUES(?, ?)",
                             [.integer(id), .real(Date().timeIntervalSince1970)])
            return true
        }
        refreshFavorites()
        refreshStatistics()
        notifyWatchStateChanged()
        return result
    }

    public func removeFavorite(id: Int64) {
        let removed = try? database?.run("DELETE FROM favorites WHERE id = ?", [.integer(id)])
        refreshFavorites()
        refreshStatistics()
        if (removed ?? 0) > 0 { notifyWatchStateChanged() }
    }

    // MARK: History

    public func historyEntries(limit: Int = 100) -> [LibraryHistoryEntry] {
        guard let rows = try? database?.query("""
            SELECT h.*,m.title AS latest_title FROM history h LEFT JOIN media m
                ON m.id=h.media_id AND m.path=h.path AND m.last_played=h.played_at
            ORDER BY h.played_at DESC LIMIT ?
            """, [.integer(Int64(limit))]) else { return [] }
        return rows.compactMap { row in
            guard let path = row["path"]?.stringValue else { return nil }
            let url = Self.url(fromStored: path)
            // Quick Search reads this projection. Older events retain their original label; no duplicate metadata is stored.
            let liveTitle = row["latest_title"]?.stringValue.flatMap { Self.isLiveHistoryPage(url) && !$0.isEmpty ? $0 : nil }
            var entry = LibraryHistoryEntry(url: url, title: liveTitle ?? row["title"]?.stringValue ?? "")
            entry.id = row["id"]?.intValue ?? 0
            entry.mediaID = row["media_id"]?.intValue
            entry.playedAt = Self.date(row["played_at"]) ?? Date()
            entry.position = row["position"]?.doubleValue ?? 0
            return entry
        }
    }

    // MARK: Playlists (library persistence)

    @discardableResult
    public func savePlaylist(name: String, sources: [MediaSource], path: URL? = nil, format: String = "m3u8") throws -> LibraryPlaylistRecord {
        guard let database else { throw SQLiteError.execute("database unavailable") }
        let now = Date()
        var playlistID: Int64 = 0
        try database.transaction {
            if let existing = try database.query("SELECT id FROM playlists WHERE name = ? LIMIT 1", [.text(name)]).first?["id"]?.intValue {
                playlistID = existing
                try database.run("UPDATE playlists SET path = ?, format = ?, date_modified = ? WHERE id = ?",
                                 [.text(path?.path ?? ""), .text(format), .real(now.timeIntervalSince1970), .integer(existing)])
                try database.run("DELETE FROM playlist_items WHERE playlist_id = ?", [.integer(existing)])
            } else {
                try database.run("INSERT INTO playlists (name, path, format, date_added, date_modified) VALUES (?, ?, ?, ?, ?)",
                                 [.text(name), .text(path?.path ?? ""), .text(format),
                                  .real(now.timeIntervalSince1970), .real(now.timeIntervalSince1970)])
                playlistID = database.lastInsertRowID
            }
            for (index, source) in sources.enumerated() {
                try database.run("INSERT INTO playlist_items (playlist_id, position, path, title, duration, kind) VALUES (?, ?, ?, ?, 0, ?)",
                                 [.integer(playlistID), .integer(Int64(index)), .text(storedPath(for: source.url)),
                                  .text(source.displayTitle), .text(source.kind.rawValue)])
            }
        }
        refreshPlaylists()
        guard let record = playlists.first(where: { $0.id == playlistID }) else {
            throw SQLiteError.execute("playlist save failed")
        }
        return record
    }

    @discardableResult
    public func importPlaylistFile(at url: URL) throws -> LibraryPlaylistRecord {
        let entries = try PlaylistCodec.parse(url: url)
        let format = PlaylistCodec.format(for: url)?.rawValue ?? "m3u8"
        return try savePlaylist(name: url.deletingPathExtension().lastPathComponent,
                                sources: entries.map(\.source),
                                path: url,
                                format: format)
    }

    public func loadPlaylistItems(id: Int64) -> [MediaSource] {
        guard let database else { return [] }
        let rows = (try? database.query("""
            SELECT * FROM playlist_items WHERE playlist_id = ? ORDER BY position ASC
            """, [.integer(id)])) ?? []
        return rows.compactMap { row in
            guard let path = row["path"]?.stringValue else { return nil }
            let url = Self.url(fromStored: path)
            guard !LocalFileOrganizer.isTrashedLibraryURL(url) else { return nil }
            var source = MediaSource(url: url, kind: url.isFileURL ? .file : .url)
            if let title = row["title"]?.stringValue, !title.isEmpty { source.title = title }
            return source
        }
    }

    public func exportPlaylist(id: Int64, to url: URL, format: PlaylistFormat? = nil) throws {
        let sources = loadPlaylistItems(id: id)
        try PlaylistCodec.write(items: sources, to: url, format: format)
    }

    public func deletePlaylist(id: Int64) {
        guard let database else { return }
        try? database.run("DELETE FROM playlist_items WHERE playlist_id = ?", [.integer(id)])
        try? database.run("DELETE FROM playlists WHERE id = ?", [.integer(id)])
        refreshPlaylists()
    }

    public func renamePlaylist(id: Int64, to name: String) {
        try? database?.run("UPDATE playlists SET name = ?, date_modified = ? WHERE id = ?",
                           [.text(name), .real(Date().timeIntervalSince1970), .integer(id)])
        refreshPlaylists()
    }

    // MARK: Subtitles records

    public func recordSubtitle(url: URL, for mediaURL: URL, language: String, format: String, autoLoaded: Bool) {
        guard let database, let mediaID = mediaID(for: mediaURL) else { return }
        try? database.run("""
            INSERT INTO subtitles (media_id, path, language, format, date_added, auto_loaded)
            VALUES (?, ?, ?, ?, ?, ?)
            """, [.integer(mediaID), .text(storedPath(for: url)), .text(language), .text(format),
                 .real(Date().timeIntervalSince1970), .integer(autoLoaded ? 1 : 0)])
    }

    public func subtitles(for mediaURL: URL) -> [LibrarySubtitleRecord] {
        guard let database, let activeID = mediaID(for: mediaURL) else { return [] }
        let rows = (try? database.query("SELECT * FROM subtitles WHERE media_id = ? ORDER BY date_added DESC",
                                        [.integer(activeID)])) ?? []
        return rows.compactMap { row in
            guard let path = row["path"]?.stringValue else { return nil }
            var record = LibrarySubtitleRecord(url: URL(fileURLWithPath: path),
                                               language: row["language"]?.stringValue ?? "",
                                               format: row["format"]?.stringValue ?? "",
                                               autoLoaded: (row["auto_loaded"]?.intValue ?? 0) != 0)
            record.id = row["id"]?.intValue ?? 0
            record.mediaID = row["media_id"]?.intValue
            record.dateAdded = Self.date(row["date_added"]) ?? Date()
            return record
        }
    }

    // MARK: Bookmarks

    @discardableResult
    public func addBookmark(url: URL, time: Double, title: String = "") -> LibraryBookmark? {
        guard let database, let saved = MediaPersistence.source(forURL: url, drives: drives) else { return nil }
        let url = saved.url
        if mediaID(for: url) == nil {
            noteOpened(source: saved)
        }
        let activeID = mediaID(for: url) ?? 0
        do {
            try database.run("""
                INSERT INTO bookmarks (media_id, path, time, title, date_added) VALUES (?, ?, ?, ?, ?)
                """, [.integer(activeID), .text(storedPath(for: url)), .real(max(0, time)),
                     .text(title), .real(Date().timeIntervalSince1970)])
            var bookmark = LibraryBookmark(url: url, time: max(0, time), title: title)
            bookmark.id = database.lastInsertRowID
            bookmark.mediaID = activeID
            return bookmark
        } catch {
            lastError = error.localizedDescription
            return nil
        }
    }

    public func bookmarks(for mediaURL: URL) -> [LibraryBookmark] {
        guard let database, let activeID = mediaID(for: mediaURL) else { return [] }
        let rows = (try? database.query("SELECT * FROM bookmarks WHERE media_id = ? ORDER BY time ASC",
                                        [.integer(activeID)])) ?? []
        return rows.compactMap { row in
            guard let path = row["path"]?.stringValue else { return nil }
            var bookmark = LibraryBookmark(url: Self.url(fromStored: path),
                                           time: row["time"]?.doubleValue ?? 0,
                                           title: row["title"]?.stringValue ?? "")
            bookmark.id = row["id"]?.intValue ?? 0
            bookmark.mediaID = row["media_id"]?.intValue
            bookmark.thumbnailPath = row["thumbnail_path"]?.stringValue
            bookmark.dateAdded = Self.date(row["date_added"]) ?? Date()
            return bookmark
        }
    }

    public func removeBookmark(id: Int64) {
        try? database?.run("DELETE FROM bookmarks WHERE id = ?", [.integer(id)])
    }

    // MARK: Thumbnails

    /// Suggested cache location for a snapshot of the given media.
    public func suggestedThumbnailURL(for mediaURL: URL) -> URL {
        let base = mediaURL.deletingPathExtension().lastPathComponent
        let sanitized = base.replacingOccurrences(of: "/", with: "_")
        let hash = Self.stableHash(mediaURL.path)
        return thumbnailsDirectory.appendingPathComponent(sanitized + "-" + String(format: "%08x", hash) + ".png")
    }

    public func setThumbnail(path: String, for url: URL) {
        try? database?.run("UPDATE media SET thumbnail_path = ? WHERE path = ?",
                           [.text(path), .text(storedPath(for: url))])
    }

    public func thumbnailPath(for url: URL) -> String? {
        item(for: url)?.thumbnailPath
    }

    // MARK: Helpers

    private func mediaID(for url: URL) -> Int64? {
        mediaID(forPath: requestedStoragePath(for: url))
    }

    private func mediaID(forPath path: String) -> Int64? {
        guard let database, let stored = try? CloudDriveAddress.existingLibraryPath(for: path, in: database) else { return nil }
        return (try? database.query("SELECT id FROM media WHERE path = ? LIMIT 1", [.text(stored)]))?.first?["id"]?.intValue
    }

    private func queryItems(_ sql: String, _ bindings: [SQLiteValue] = []) -> [LibraryItem] {
        guard let database, let rows = try? database.query(sql, bindings) else { return [] }
        return rows.compactMap(Self.item(fromRow:))
    }

    static func item(fromRow row: [String: SQLiteValue]) -> LibraryItem? {
        guard let path = row["path"]?.stringValue else { return nil }
        var item = LibraryItem(url: url(fromStored: path), title: row["title"]?.stringValue ?? "")
        item.id = row["id"]?.intValue ?? 0
        item.kind = row["kind"]?.stringValue ?? "file"
        item.container = row["container"]?.stringValue ?? ""
        item.duration = row["duration"]?.doubleValue ?? 0
        item.width = Int(row["width"]?.intValue ?? 0)
        item.height = Int(row["height"]?.intValue ?? 0)
        item.videoCodec = row["video_codec"]?.stringValue ?? ""
        item.audioCodec = row["audio_codec"]?.stringValue ?? ""
        item.fileSize = row["file_size"]?.intValue ?? 0
        item.artist = row["artist"]?.stringValue ?? ""
        item.album = row["album"]?.stringValue ?? ""
        item.dateAdded = date(row["date_added"]) ?? Date()
        item.dateModified = date(row["date_modified"])
        item.lastPlayed = date(row["last_played"])
        item.playCount = Int(row["play_count"]?.intValue ?? 0)
        item.resumePosition = row["resume_position"]?.doubleValue ?? 0
        item.watched = (row["watched"]?.intValue ?? 0) != 0
        item.rating = Int(row["rating"]?.intValue ?? 0)
        item.thumbnailPath = row["thumbnail_path"]?.stringValue
        if let folder = row["folder_id"]?.intValue, folder > 0 { item.folderID = folder }
        return item
    }

    private func storedPath(for url: URL) -> String {
        let requested = requestedStoragePath(for: url)
        guard let database else { return requested }
        return (try? CloudDriveAddress.existingLibraryPath(for: requested, in: database)) ?? "nonpersistent-media"
    }

    private func requestedStoragePath(for url: URL) -> String {
        if url.isFileURL { return url.standardizedFileURL.path }
        let route = url.absoluteString
        // Locate a saved cloud item even when its account is currently offline; writers still validate the source.
        if CloudDriveAddress.resourceRoot(for: route) != nil { return route }
        if let legacy = MediaPersistence.source(forURL: url, drives: drives) { return legacy.url.absoluteString }
        let source = MediaSource(url: url, kind: .url)
        return MediaPersistence.resumeSource(source)?.url.absoluteString
            ?? MediaPersistence.canonicalWebVideoURL(url)?.absoluteString ?? "nonpersistent-media"
    }

    nonisolated static func playbackPath(for source: MediaSource) -> String {
        source.url.isFileURL ? source.url.standardizedFileURL.path : source.url.absoluteString
    }

    /// Canonical persistence key for `media_placement.path`, matching `media.path` for local files and drive files.
    /// Returns nil for non-persistable URLs (live streams, credentialed URLs, unknown remote URLs).
    nonisolated static func placementPath(for url: URL, drives: any RemoteDriveResolving = RemoteDriveRegistry.live) -> String? {
        if url.isFileURL { return url.standardizedFileURL.path }
        guard let saved = MediaPersistence.source(forURL: url, drives: drives) else { return nil }
        return playbackPath(for: saved)
    }

    nonisolated static func url(fromStored path: String) -> URL {
        if path.contains("://") {
            return URL(string: path) ?? URL(fileURLWithPath: path)
        }
        return URL(fileURLWithPath: path)
    }

    private static func date(_ value: SQLiteValue?) -> Date? {
        guard let seconds = value?.doubleValue, seconds > 0 else { return nil }
        return Date(timeIntervalSince1970: seconds)
    }

    private static func timestamp(_ date: Date?) -> Double {
        date?.timeIntervalSince1970 ?? 0
    }

    private static func stableHash(_ text: String) -> UInt32 {
        var hash: UInt32 = 2_166_136_261
        for byte in text.utf8 {
            hash ^= UInt32(byte)
            hash = hash &* 16_777_619
        }
        return hash
    }
}

/// Runs batched watch-state queries off the main actor over a dedicated read-only SQLite connection.
/// Because `MediaLibrary` opens its database in WAL mode, a separate read-only connection lets reads
/// run safely alongside main-actor playback writes without touching the library's thread-confined handle.
private final class MediaLibraryWatchReader: @unchecked Sendable {
    static let batchSize = 500
    private static let cachedStateLimit = 10_000

    private final class CancellationFlag: @unchecked Sendable {
        private let lock = NSLock()
        private var cancelled = false

        func cancel() {
            lock.lock()
            cancelled = true
            lock.unlock()
        }

        var isCancelled: Bool {
            lock.lock()
            defer { lock.unlock() }
            return cancelled
        }
    }

    private let databaseURL: URL
    private let queue = DispatchQueue(label: "app.flayer.library.watch-reader", qos: .userInitiated)
    private let statsLock = NSLock()
    private var database: SQLiteDatabase?
    private var projection = (fields: "", joins: "")
    private var lastKnownStates: [String: DriveWatchState] = [:]
    private var emittedFailureRecoveryYield = false
    private var onBatchFailure: (@Sendable () -> Void)?
    private var isClosed: Bool
    private var queries = 0
    private var mainThreadQueries = 0

    init(databaseURL: URL, available: Bool) {
        self.databaseURL = databaseURL
        self.isClosed = !available
    }

    func setOnBatchFailure(_ handler: @escaping @Sendable () -> Void) {
        queue.async { [self] in
            self.onBatchFailure = handler
        }
    }

    deinit {
        database?.close()
    }

    var queryCount: Int {
        statsLock.lock()
        defer { statsLock.unlock() }
        return queries
    }

    var mainThreadQueryCount: Int {
        statsLock.lock()
        defer { statsLock.unlock() }
        return mainThreadQueries
    }

    func clearCachedStates() {
        queue.async { [self] in
            self.lastKnownStates.removeAll()
            self.emittedFailureRecoveryYield = false
        }
    }

    func close() {
        queue.sync {
            isClosed = true
            lastKnownStates.removeAll()
            emittedFailureRecoveryYield = false
            onBatchFailure = nil
            database?.close()
            database = nil
            projection = ("", "")
        }
    }

    func watchStates(for paths: [String]) async -> [String: DriveWatchState] {
        let unique = Self.deduplicated(paths)
        guard !unique.isEmpty, !Task.isCancelled else { return [:] }

        let flag = CancellationFlag()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                queue.async { [self] in
                    let result = self.readOnQueue(unique, cancelled: flag)
                    continuation.resume(returning: result)
                }
            }
        } onCancel: {
            flag.cancel()
        }
    }

    private static func deduplicated(_ paths: [String]) -> [String] {
        var seen = Set<String>()
        seen.reserveCapacity(paths.count)
        var unique: [String] = []
        unique.reserveCapacity(paths.count)
        for path in paths where seen.insert(path).inserted { unique.append(path) }
        return unique
    }

    private func openDatabaseOnQueue() -> SQLiteDatabase? {
        if let database { return database }
        var lastError: Error?
        for attempt in 1...2 {
            do {
                let opened = try SQLiteDatabase(path: databaseURL.path, readOnly: true)
                database = opened
                projection = MediaLibrary.technicalProjection(opened)
                return opened
            } catch {
                lastError = error
                if attempt == 1 {
                    Log.library.error("Library watchStates reader open failed, retrying once: \(Self.safeErrorSummary(error), privacy: .public)")
                }
            }
        }
        if let lastError {
            Log.library.error("Library watchStates reader open failed after retry: \(Self.safeErrorSummary(lastError), privacy: .public)")
        }
        return nil
    }

    private func cachedResultOnQueue(for paths: [String]) -> [String: DriveWatchState] {
        var result: [String: DriveWatchState] = [:]
        for path in paths {
            if let previous = lastKnownStates[path] {
                result[path] = previous
            }
        }
        return result
    }

    private func emitFailureRecoveryOnceOnQueue() {
        guard !isClosed, !emittedFailureRecoveryYield else { return }
        emittedFailureRecoveryYield = true
        onBatchFailure?()
    }

    private func readOnQueue(_ paths: [String], cancelled: CancellationFlag) -> [String: DriveWatchState] {
        guard !isClosed, !cancelled.isCancelled else { return [:] }
        guard let database = openDatabaseOnQueue() else {
            emitFailureRecoveryOnceOnQueue()
            return cachedResultOnQueue(for: paths)
        }

        let (countsFields, countsJoin) = projection
        var result: [String: DriveWatchState] = [:]
        result.reserveCapacity(paths.count)
        var anyBatchFailed = false

        var start = 0
        while start < paths.count {
            if cancelled.isCancelled { return [:] }
            let end = min(start + Self.batchSize, paths.count)
            let batch = paths[start..<end]
            let fields = "m.watched, m.resume_position, m.duration, m.last_played, m.width, m.height" + countsFields
            let sql: String
            if let aliases = CloudDriveAddress.batchAliases(for: batch, table: .media) {
                sql = """
                    \(aliases.cte) SELECT r.lookup AS path, \(fields) FROM requested r
                    JOIN media m ON m.path = \(aliases.selectedPath)\(countsJoin)
                    """
            } else {
                let placeholders = Array(repeating: "?", count: batch.count).joined(separator: ",")
                sql = "SELECT m.path, \(fields) FROM media m\(countsJoin) WHERE m.path IN (\(placeholders))"
            }
            let bindings = batch.map(SQLiteValue.text)

            var rows: [[String: SQLiteValue]]?
            var lastError: Error?
            for attempt in 1...2 {
                if cancelled.isCancelled { return [:] }
                let onMain = Thread.isMainThread
                statsLock.lock()
                queries += 1
                if onMain { mainThreadQueries += 1 }
                statsLock.unlock()

                do {
                    rows = try database.query(sql, bindings)
                    break
                } catch {
                    lastError = error
                    if attempt == 1 {
                        Log.library.error("Library watchStates batch query failed (count: \(batch.count)), retrying once: \(Self.safeErrorSummary(error), privacy: .public)")
                    }
                }
            }

            if let rows {
                var returnedPaths = Set<String>()
                returnedPaths.reserveCapacity(rows.count)
                for row in rows {
                    guard let path = row["path"]?.stringValue else { continue }
                    returnedPaths.insert(path)
                    let state = Self.watchState(from: row)
                    result[path] = state
                    lastKnownStates[path] = state
                }
                for path in batch where !returnedPaths.contains(path) {
                    lastKnownStates.removeValue(forKey: path)
                }
                if lastKnownStates.count > Self.cachedStateLimit {
                    var trimmed: [String: DriveWatchState] = [:]
                    for path in paths {
                        if let state = result[path] ?? lastKnownStates[path] {
                            trimmed[path] = state
                        }
                    }
                    lastKnownStates = trimmed
                }
            } else {
                anyBatchFailed = true
                if let lastError {
                    Log.library.error("Library watchStates batch query failed after retry (count: \(batch.count)): \(Self.safeErrorSummary(lastError), privacy: .public)")
                }
                for path in batch {
                    if let previous = lastKnownStates[path] {
                        result[path] = previous
                    }
                }
            }
            start = end
        }
        if anyBatchFailed {
            emitFailureRecoveryOnceOnQueue()
        } else {
            emittedFailureRecoveryYield = false
        }
        return result
    }

    private static func watchState(from row: [String: SQLiteValue]) -> DriveWatchState {
        let watched = (row["watched"]?.intValue ?? 0) != 0
        let position = row["resume_position"]?.doubleValue.flatMap { $0.isFinite && $0 > 0 ? $0 : nil }
        let duration = row["duration"]?.doubleValue.flatMap { $0.isFinite && $0 > 0 ? $0 : nil }
        let lastPlayed = row["last_played"]?.doubleValue.flatMap { $0.isFinite && $0 > 0 ? Date(timeIntervalSince1970: $0) : nil }
        let width = row["width"]?.intValue.flatMap { $0 > 0 ? Int($0) : nil }
        let height = row["height"]?.intValue.flatMap { $0 > 0 ? Int($0) : nil }
        let audio = row["audio_count"]?.intValue.flatMap { $0 >= 0 ? Int($0) : nil }
        let subtitle = row["subtitle_count"]?.intValue.flatMap { $0 >= 0 ? Int($0) : nil }
        return DriveWatchState(
            watched: watched, position: position, duration: duration, lastPlayed: lastPlayed,
            videoWidth: width, videoHeight: height, audioTrackCount: audio, subtitleTrackCount: subtitle,
            chapterCount: MediaLibrary.storedChapterCount(in: row))
    }

    private static func safeErrorSummary(_ error: Error) -> String {
        MediaLibrary.safeErrorSummary(error)
    }
}

extension MediaLibrary {
    nonisolated static func safeErrorSummary(_ error: Error) -> String {
        if let sqliteError = error as? SQLiteError {
            let (kind, detail): (String, String) = switch sqliteError {
            case .open(let message): ("open", message)
            case .prepare(let message): ("prepare", message)
            case .step(let message): ("step", message)
            case .execute(let message): ("execute", message)
            case .bind(let message): ("bind", message)
            }
            if detail.contains("/") || detail.contains("\\") || detail.contains("://") {
                return "sqlite.\(kind)"
            }
            return "sqlite.\(kind): \(detail)"
        }
        return String(describing: type(of: error))
    }
}
