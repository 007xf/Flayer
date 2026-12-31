import Foundation
import CryptoKit

/// Where poster files live. Fetched and generated posters are cache and can always be rebuilt; images the
/// user chose are kept in Application Support until the user reverts them.
public struct ArtworkDirectories: Equatable, Sendable {
    public var cache: URL
    public var userImages: URL
    var titleDetails: URL {
        cache.deletingLastPathComponent().appendingPathComponent(cache.lastPathComponent + "-TitleDetails", isDirectory: true)
    }
    var titleStills: URL {
        cache.deletingLastPathComponent().appendingPathComponent(cache.lastPathComponent + "-TitleStills", isDirectory: true)
    }
    var driveFrames: URL {
        cache.appendingPathComponent(DriveFrameCache.folderName, isDirectory: true)
    }

    public init(cache: URL, userImages: URL) {
        self.cache = cache
        self.userImages = userImages
    }

    /// `~/Library/Caches/Flayer/Artwork` and `~/Library/Application Support/Flayer/Artwork`, resolved the same
    /// way the library resolves its own folder (so a scratch home keeps test runs inside the scratch home).
    public static func standard(fileManager: FileManager = .default) -> ArtworkDirectories {
        let caches = FlayerStorageLocations.caches(using: fileManager)
        let support = FlayerStorageLocations.applicationSupport(using: fileManager)
        return ArtworkDirectories(cache: caches.appendingPathComponent("Artwork", isDirectory: true),
                                  userImages: support.appendingPathComponent("Artwork", isDirectory: true))
    }

    /// For a library database that is not in the standard place: folders next to it.
    public static func beside(databaseURL: URL) -> ArtworkDirectories {
        let folder = databaseURL.deletingLastPathComponent()
        return ArtworkDirectories(cache: folder.appendingPathComponent("Artwork-cache", isDirectory: true),
                                  userImages: folder.appendingPathComponent("Artwork-user", isDirectory: true))
    }
}

public enum ArtworkSource: String, Sendable, Equatable {
    /// An image the user chose.
    case user
    /// A picture beside the video.
    case sidecar
    /// A cover inside the media file.
    case embedded
    /// Fetched from an online service.
    case online
    /// Drawn by Flayer.
    case generated
    /// A remembered failure to find artwork (not retried before it expires).
    case miss
}

public enum IdentitySource: String, Sendable, Equatable {
    case name, nfo
}

/// What was identified for one media row.
public struct MediaIdentityRecord: Equatable, Sendable {
    public var mediaID: Int64
    public var title: String
    public var alternateTitle: String
    public var year: Int?
    public var season: Int?
    public var seasonEnd: Int?
    public var episode: Int?
    public var episodeEnd: Int?
    public var kind: MediaTitleKind
    public var guess: MediaKindGuess
    public var seriesKey: String
    public var providerIDs: [String: String]
    public var source: IdentitySource
    public var identifiedAt: Date
    /// Size and modification date of the media file at the time, to notice a replaced file.
    public var fileSize: Int64
    public var fileModified: Date?

    public init(mediaID: Int64, parsed: ParsedMediaTitle, source: IdentitySource = .name, identifiedAt: Date = Date(),
                fileSize: Int64 = 0, fileModified: Date? = nil) {
        self.mediaID = mediaID
        self.title = parsed.title
        self.alternateTitle = parsed.alternateTitle ?? ""
        self.year = parsed.year
        self.season = parsed.season
        self.seasonEnd = parsed.seasonEnd
        self.episode = parsed.episode
        self.episodeEnd = parsed.episodeEnd
        self.kind = parsed.kind
        self.guess = parsed.kindGuess
        self.seriesKey = parsed.titleKey
        self.providerIDs = parsed.providerIDs
        self.source = source
        self.identifiedAt = identifiedAt
        self.fileSize = fileSize
        self.fileModified = fileModified
    }
}

/// The artwork decision for one title key.
public struct ArtworkRecord: Equatable, Sendable {
    public var titleKey: String
    public var source: ArtworkSource
    public var provider: String
    public var providerID: String
    /// File name inside the cache folder (or the user folder for `.user`); empty for a miss.
    public var fileName: String
    public var fileSize: Int64
    public var width: Int
    public var height: Int
    /// Size and date of the side-car file this was made from, to notice a changed file.
    public var sourceStamp: String
    public var fetchedAt: Date
    public var expiresAt: Date?
    public var attempts: Int
    /// The user chose this (an image, or a match): automatic work must not replace it.
    public var userLocked: Bool
    public var lastUsedAt: Date
    /// TMDB movie / tv flag and genre ids of the matched row, kept for the audio effects; nil when unknown or not from TMDB.
    public var contentFacts: PosterContentFacts? = nil
    /// Localized title as returned by the matched online provider (e.g. TMDB); nil when not from an online match.
    public var matchedTitle: String? = nil
    /// Release or first-air year as returned by the matched online provider; nil when unknown.
    public var matchedYear: Int? = nil
    /// Non-empty `'K#sN'` when a legacy shared-key lock was rescoped to unit `K#sN` (0.7.0 §3); nil otherwise.
    public var rescopedTo: String? = nil
    /// True when this row is a legacy locked row marked `rescoped_to = 'K#sN'` awaiting re-resolution of `K`.
    /// Public readers expose `userLocked = false` and `expiresAt = .distantPast` while this is true.
    public var isPendingRescope: Bool = false

    public func isExpired(at now: Date) -> Bool { expiresAt.map { $0 <= now } ?? false }
}

/// Manual placement role chosen by the user for a single media file path (`media_placement.role`).
public enum MediaPlacementRole: String, Sendable, Equatable, Codable {
    case episode
    case special
    case film
    case standalone
}

/// One per-file manual placement / match override row in `media_placement`.
public struct MediaPlacementRecord: Equatable, Sendable {
    public var path: String
    public var role: MediaPlacementRole
    /// Series key that owns this file when placed into a series (e.g. via "加入剧集…" or row menu), or nil for `.standalone`.
    public var seriesKey: String?
    /// Hand-chosen TMDB reference: a TMDB movie id for a film, or a season-0 episode number for a special.
    public var tmdbRef: String?
    public var updatedAt: Date

    public init(path: String, role: MediaPlacementRole, seriesKey: String? = nil, tmdbRef: String? = nil, updatedAt: Date = Date()) {
        self.path = path
        self.role = role
        self.seriesKey = seriesKey
        self.tmdbRef = tmdbRef
        self.updatedAt = updatedAt
    }
}

public enum ArtworkLookup: Equatable, Sendable {
    /// Nothing known (or the file is gone).
    case missing
    /// A usable picture.
    case ready(ArtworkRecord, URL)
    /// A record whose expiry date has passed: re-fetch, do not show.
    case expired(ArtworkRecord)
    /// A remembered failure that has not expired: do not ask again yet.
    case knownMiss(ArtworkRecord)
}

public enum ArtworkStoreError: Error, Equatable, Sendable {
    case notMigrated
    case locked
    case unsupported
    case fileWriteFailed
    /// The history was cleared after the work that wanted to write this began.
    case cleared
    /// Play history recording is turned off, so manual placement writes are refused.
    case historyOff
}

/// One film's collection membership (or a negative "checked, no collection" row when `collectionID` is empty)
/// stored in the additive `film_collection_member` table (070-decision §5).
public struct FilmCollectionMemberRecord: Equatable, Sendable {
    public var provider: String
    public var media: String
    public var memberID: String
    /// Empty string marks "checked, no collection" (rechecked after `ArtworkStore.filmCollectionNoCollectionTTL`).
    public var collectionID: String
    public var collectionName: String
    public var releaseDate: String
    public var checkedAt: Date

    public var hasCollection: Bool { !collectionID.isEmpty }

    public init(
        provider: String = ArtworkService.tmdb.rawValue,
        media: String = TMDBMediaType.movie.rawValue,
        memberID: String,
        collectionID: String,
        collectionName: String,
        releaseDate: String = "",
        checkedAt: Date
    ) {
        self.provider = provider
        self.media = media
        self.memberID = memberID
        self.collectionID = collectionID
        self.collectionName = collectionName
        self.releaseDate = releaseDate
        self.checkedAt = checkedAt
    }
}

/// A remembered match (or negative miss) shared across Home, Drive Browser, and Series Page unit resolution
/// (`online_match_cache`, D5.2). Additive table; never overwrites a user-locked `artwork` row.
public struct OnlineMatchCacheRecord: Equatable, Sendable {
    public var titleKey: String
    /// Canonical lookup bucket: `"series"`, `"film"`, or `"config"` (for persisted TMDB image configuration).
    public var kind: String
    public var provider: String
    public var providerID: String
    public var matchedTitle: String
    public var matchedYear: Int?
    public var originalTitle: String?
    public var contentFacts: PosterContentFacts?
    public var posterPath: String?
    public var backdropPath: String?
    public var overview: String?
    public var originalLanguage: String?
    /// Unit role written by the unified unit resolver: `"film"`, `"series"`, `"season:<N>"`, or nil (N3, A2).
    public var unitRole: String?
    /// Anchor series key when `unitRole == "season:<N>"` so Home folds numeric-unit seasons into the anchor (A2).
    public var anchorKey: String?
    public var isMiss: Bool
    public var fetchedAt: Date
    public var expiresAt: Date

    public init(
        titleKey: String,
        kind: String,
        provider: String,
        providerID: String,
        matchedTitle: String,
        matchedYear: Int? = nil,
        originalTitle: String? = nil,
        contentFacts: PosterContentFacts? = nil,
        posterPath: String? = nil,
        backdropPath: String? = nil,
        overview: String? = nil,
        originalLanguage: String? = nil,
        unitRole: String? = nil,
        anchorKey: String? = nil,
        isMiss: Bool = false,
        fetchedAt: Date = Date(),
        expiresAt: Date
    ) {
        self.titleKey = titleKey
        self.kind = kind
        self.provider = provider
        self.providerID = providerID
        self.matchedTitle = matchedTitle
        self.matchedYear = matchedYear
        self.originalTitle = originalTitle
        self.contentFacts = contentFacts
        self.posterPath = posterPath
        self.backdropPath = backdropPath
        self.overview = overview
        self.originalLanguage = originalLanguage
        self.unitRole = unitRole
        self.anchorKey = anchorKey
        self.isMiss = isMiss
        self.fetchedAt = fetchedAt
        self.expiresAt = expiresAt
    }

    public static func miss(titleKey: String, kind: String, now: Date = Date(), ttl: TimeInterval = ArtworkExpiry.miss) -> OnlineMatchCacheRecord {
        OnlineMatchCacheRecord(
            titleKey: titleKey,
            kind: kind,
            provider: "",
            providerID: "",
            matchedTitle: "",
            isMiss: true,
            fetchedAt: now,
            expiresAt: now.addingTimeInterval(ttl)
        )
    }

    public func isExpired(at now: Date) -> Bool { expiresAt <= now }
}

public enum ArtworkExpiry {
    public static let day: TimeInterval = 86_400
    /// TMDB data and images may be kept for six months at most.
    public static let tmdb: TimeInterval = 180 * day
    /// A title with no artwork found is not looked up again for 30 days unless the user asks.
    public static let miss: TimeInterval = 30 * day
}

/// Online-entry fold evidence stored in `artwork.fold_entry` on a `.user` image row (0.7.0 N2).
/// Bound to the row's `file` name inside the encoded JSON so any 0.6.2 rewrite of the row invalidates it automatically.
public struct ArtworkFoldEntry: Equatable, Sendable {
    public var provider: String
    public var media: TMDBMediaType
    public var providerID: String
    public var matchedTitle: String?
    /// Whether the replaced `.online` artwork row was user-locked prior to choosing a user image (preserves Pass-3 winner order).
    public var wasUserLocked: Bool

    public init(provider: String, media: TMDBMediaType, providerID: String, matchedTitle: String? = nil, wasUserLocked: Bool = false) {
        self.provider = provider
        self.media = media
        self.providerID = providerID
        self.matchedTitle = matchedTitle
        self.wasUserLocked = wasUserLocked
    }

    private struct Payload: Codable {
        var v: Int
        var file: String
        var provider: String
        var media: String
        var id: String
        var title: String?
        var locked: Bool?
    }

    private static func cleaned(_ text: String?) -> String? {
        guard let text else { return nil }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    public func encode(boundToFile fileName: String) -> String? {
        guard !fileName.isEmpty, !provider.isEmpty, !providerID.isEmpty else { return nil }
        let payload = Payload(v: 1, file: fileName, provider: provider, media: media.rawValue,
                              id: providerID, title: Self.cleaned(matchedTitle), locked: wasUserLocked)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        guard let data = try? encoder.encode(payload) else { return nil }
        return String(data: data, encoding: .utf8)
    }

    public static func decode(_ raw: String?, boundToFile fileName: String) -> ArtworkFoldEntry? {
        guard let raw, !raw.isEmpty, !fileName.isEmpty,
              let data = raw.data(using: .utf8),
              let payload = try? JSONDecoder().decode(Payload.self, from: data),
              payload.v == 1,
              payload.file == fileName,
              !payload.provider.isEmpty,
              !payload.id.isEmpty,
              let media = TMDBMediaType(rawValue: payload.media) else { return nil }
        return ArtworkFoldEntry(provider: payload.provider, media: media, providerID: payload.id,
                                matchedTitle: Self.cleaned(payload.title), wasUserLocked: payload.locked ?? false)
    }
}

/// SQLite records plus poster files. Safe to call from any thread: it owns a second connection to the library
/// database (WAL mode lets it work while the library, on the main actor, reads and writes) and serialises its
/// own compound operations.
public final class ArtworkStore: @unchecked Sendable {
    public static let defaultCacheLimit = 160 * 1024 * 1024

    /// Sentinel stored in `artwork.source_stamp` on `K` by `migrate070Scopes` alongside `rescoped_to = 'K#sN'`.
    /// Any subsequent 0.6.2 `upsert` (`setUserImage`, `lockMatch` to a different or identical entry, `store`)
    /// overwrites `source_stamp` (`""` or `"on"`) while keeping `rescoped_to`, immediately clearing pending-rescope
    /// so the user's new lock or image is never overwritten. 0.6.2 never reads `source_stamp` for `.online`/`.user`
    /// rows, and `markUsed` / `clearCache` / `clearOnlineArtwork` / `purgeExpired` / `trimCache` leave it untouched.
    public static let pendingRescopeStamp = "rescoped:070"

    /// SQL filter matching `RawArtworkEntry`: excludes pending-rescope rows and cleared rescope marker stubs
    /// so `HomeLibraryReader` and `TitleDetailLocalReader` stay aligned with `ArtworkStore`.
    public static func activeArtworkSQLClause(alias: String, hasRescopedTo: Bool) -> String {
        guard hasRescopedTo else { return "" }
        return " AND NOT (\(alias).user_locked = 1 AND \(alias).source = 'online' AND COALESCE(\(alias).rescoped_to, '') != '' AND \(alias).source_stamp = '\(pendingRescopeStamp)') AND NOT (\(alias).user_locked = 0 AND \(alias).source = 'miss' AND \(alias).file = '' AND \(alias).expires_at = 0 AND \(alias).rescoped_to IS NOT NULL)"
    }

    public let directories: ArtworkDirectories
    public let cacheLimit: Int
    private let database: SQLiteDatabase
    // The same database may have both library and resolver handles. A clear and the final
    // guard/write of another handle must not interleave between generation check and commit.
    private var lock: NSLock { clears.storeLock }
    private var closed = false
    private let clock: @Sendable () -> Date
    private let fileManager = FileManager.default
    private let detailPolicy: TitleDetailCachePolicy
    private let detailFiles: TitleDetailCacheFiles
    /// Counts clears of automatic data (clear history, clear cache). Work that began before a clear must not write after it.
    /// Shared by every store object on the same database file, because the library and the resolver each own one.
    private let clears: ClearCounter
    private var frameWorkEpoch = 0
    private var frameWorkEnabled = true
    private var playingSource: URL?
    private var remoteSamples: [URL: (UUID, Task<PosterFrameOutcome, Never>)] = [:]
    private var hasContentColumns = false
    private var hasMatchedTitleColumns = false
    private var hasPlacementTable = false
    private var hasOnlineMatchCacheTable = false
    private var hasOnlineMatchUnitColumns = false
    private var hasRescopedColumn = false
    private var hasFoldEntryColumn = false
    private var hasUnitDecisionTable = false
    private var hasFilmCollectionTable = false
    private var _migrate070ParseHook: (@Sendable () -> Void)?

    /// Test hook invoked right before each `MediaTitleParser.parse` call inside `migrate070Scopes`.
    var migrate070ParseHook: (@Sendable () -> Void)? {
        get { lock.withLock { _migrate070ParseHook } }
        set { lock.withLock { _migrate070ParseHook = newValue } }
    }

    public convenience init(databaseURL: URL, directories: ArtworkDirectories, cacheLimit: Int = ArtworkStore.defaultCacheLimit,
                clock: @escaping @Sendable () -> Date = { Date() }) throws {
        try self.init(databaseURL: databaseURL, directories: directories, cacheLimit: cacheLimit, clock: clock,
                      detailPolicy: .standard, detailFiles: .live)
    }

    init(databaseURL: URL, directories: ArtworkDirectories, cacheLimit: Int = ArtworkStore.defaultCacheLimit,
         clock: @escaping @Sendable () -> Date = { Date() }, detailPolicy: TitleDetailCachePolicy,
         detailFiles: TitleDetailCacheFiles) throws {
        self.detailPolicy = detailPolicy
        self.detailFiles = detailFiles
        self.directories = directories
        self.cacheLimit = max(1, cacheLimit)
        self.clock = clock
        self.database = try SQLiteDatabase(path: databaseURL.path)
        self.clears = ClearCounter.shared(forPath: databaseURL.standardizedFileURL.path)
        guard database.tableExists("media_identity"), database.tableExists("artwork") else { throw ArtworkStoreError.notMigrated }
        ensureContentColumns()
        ensureMatchedTitleColumns()
        ensurePlacementTable()
        ensureOnlineMatchCacheTable()
        ensureRescopedColumn()
        ensureFoldEntryColumn()
        ensureSeriesUnitDecisionTable()
        ensureFilmCollectionTable()
        removeRetiredFolders(for: directories.cache)
        removeRetiredFolders(for: directories.titleDetails)
        removeRetiredFolders(for: directories.titleStills)
        detailCache.prune(generation: clears.value)
        stillCache.prune(generation: clears.value)
    }

    public func close() {
        lock.withLock {
            guard !closed else { return }
            closed = true
            frameWorkEnabled = false
            frameWorkEpoch &+= 1
            cancelRemoteSamplesLocked()
            database.close()
        }
    }

    struct ChoicePermit: Sendable, Equatable { let generation: Int; let epoch: Int }

    /// A different capability, issued only for an explicit *local* user-image selection.
    /// It cannot authorize a remote match, identity/decision row, or work from a prior privacy epoch.
    private let localImageOwner = UUID()
    struct LocalImagePermit: Sendable {
        fileprivate let storeID: UUID
        fileprivate let generation, epoch: Int
        fileprivate let recording: Bool
    }

    func manualLocalImagePermit(recording: Bool) throws -> LocalImagePermit {
        try lock.withLock {
            guard !closed else { throw ArtworkStoreError.cleared }
            guard frameWorkEnabled == recording else { throw ArtworkStoreError.historyOff }
            return .init(storeID: localImageOwner, generation: clears.value, epoch: frameWorkEpoch, recording: recording)
        }
    }

    func commitExplicitLocalImage(_ image: NormalizedArtwork, keys: [String],
                                  permit: LocalImagePermit) throws -> [ArtworkRecord] {
        try commitManualImage(image, keys: keys, match: nil, permit: nil, explicitLocal: permit)
    }

    func choicePermit() throws -> ChoicePermit {
        try lock.withLock {
            try validateChoiceLocked(nil, nil)
            return ChoicePermit(generation: clears.value, epoch: frameWorkEpoch)
        }
    }

    private func validateChoiceLocked(_ generation: Int?, _ epoch: Int?) throws {
        guard !closed else { throw ArtworkStoreError.cleared }
        guard frameWorkEnabled else { throw ArtworkStoreError.historyOff }
        guard generation == nil || generation == clears.value,
              epoch == nil || epoch == frameWorkEpoch else { throw ArtworkStoreError.cleared }
    }


    /// Two nullable columns on `artwork` for the content facts. Added in place when missing, without a version change: an
    /// existing library keeps every row as it is (the columns read as NULL), and an older build ignores the columns. When the
    /// columns cannot be added the store keeps working without them.
    private func ensureContentColumns() {
        func present() -> Bool { database.columnExists("content_media", in: "artwork") && database.columnExists("content_genres", in: "artwork") }
        if !present() {
            if !database.columnExists("content_media", in: "artwork") { _ = try? database.execute("ALTER TABLE artwork ADD COLUMN content_media TEXT;") }
            if !database.columnExists("content_genres", in: "artwork") { _ = try? database.execute("ALTER TABLE artwork ADD COLUMN content_genres TEXT;") }
        }
        hasContentColumns = present()
    }

    /// Two nullable columns on `artwork` for the matched online title and year. Additive and without a schema version bump.
    private func ensureMatchedTitleColumns() {
        func present() -> Bool { database.columnExists("matched_title", in: "artwork") && database.columnExists("matched_year", in: "artwork") }
        if !present() {
            if !database.columnExists("matched_title", in: "artwork") { _ = try? database.execute("ALTER TABLE artwork ADD COLUMN matched_title TEXT;") }
            if !database.columnExists("matched_year", in: "artwork") { _ = try? database.execute("ALTER TABLE artwork ADD COLUMN matched_year INTEGER;") }
        }
        hasMatchedTitleColumns = present()
    }

    /// Additive `media_placement` table for per-file manual placement overrides and hand-chosen TMDB refs.
    private func ensurePlacementTable() {
        if !database.tableExists("media_placement") {
            _ = try? database.execute(MediaLibrary.mediaPlacementSchema)
        }
        hasPlacementTable = database.tableExists("media_placement")
    }

    /// Additive `online_match_cache` table shared by Home, Drive Browser, and Series Page unit resolution (D5.2, N3, A2, S4).
    /// Added in place without bumping `ArtworkSchema.version` (stays 3) so 0.6.1 still opens the database cleanly.
    private func ensureOnlineMatchCacheTable() {
        if !database.tableExists("online_match_cache") {
            _ = try? database.execute("""
                CREATE TABLE IF NOT EXISTS online_match_cache (
                    title_key TEXT NOT NULL,
                    kind TEXT NOT NULL,
                    provider TEXT NOT NULL,
                    provider_id TEXT NOT NULL,
                    matched_title TEXT NOT NULL,
                    matched_year INTEGER,
                    original_title TEXT,
                    content_media TEXT,
                    content_genres TEXT,
                    poster_path TEXT,
                    backdrop_path TEXT,
                    overview TEXT,
                    original_language TEXT,
                    unit_role TEXT,
                    anchor_key TEXT,
                    is_miss INTEGER NOT NULL DEFAULT 0,
                    fetched_at REAL NOT NULL,
                    expires_at REAL NOT NULL,
                    PRIMARY KEY (title_key, kind)
                );
                """)
        } else {
            if !database.columnExists("original_title", in: "online_match_cache") {
                _ = try? database.execute("ALTER TABLE online_match_cache ADD COLUMN original_title TEXT;")
            }
            if !database.columnExists("unit_role", in: "online_match_cache") {
                _ = try? database.execute("ALTER TABLE online_match_cache ADD COLUMN unit_role TEXT;")
            }
            if !database.columnExists("anchor_key", in: "online_match_cache") {
                _ = try? database.execute("ALTER TABLE online_match_cache ADD COLUMN anchor_key TEXT;")
            }
        }
        hasOnlineMatchCacheTable = database.tableExists("online_match_cache")
        hasOnlineMatchUnitColumns = hasOnlineMatchCacheTable
            && database.columnExists("original_title", in: "online_match_cache")
            && database.columnExists("unit_role", in: "online_match_cache")
            && database.columnExists("anchor_key", in: "online_match_cache")
    }

    /// Nullable `rescoped_to` column on `artwork` marking a shared-key lock that 0.7.0 rescoped to `K#sN` (0.7.0 §3).
    /// Added in place without bumping `ArtworkSchema.version` (stays 3) so 0.6.2 still opens the database cleanly.
    private func ensureRescopedColumn() {
        if !database.columnExists("rescoped_to", in: "artwork") {
            _ = try? database.execute("ALTER TABLE artwork ADD COLUMN rescoped_to TEXT;")
        }
        hasRescopedColumn = database.columnExists("rescoped_to", in: "artwork")
    }

    /// Nullable `fold_entry` column on `artwork` carrying online-entry fold evidence bound to a `.user` row's `file` (0.7.0 N2).
    /// Added in place without bumping `ArtworkSchema.version` (stays 3) so 0.6.2 ignores it.
    private func ensureFoldEntryColumn() {
        if !database.columnExists("fold_entry", in: "artwork") {
            _ = try? database.execute("ALTER TABLE artwork ADD COLUMN fold_entry TEXT;")
        }
        hasFoldEntryColumn = database.columnExists("fold_entry", in: "artwork")
    }

    /// Additive `series_unit_decision` table for sticky per-(anchor_key, season) split/merge decisions (0.7.0 §1).
    private func ensureSeriesUnitDecisionTable() {
        if !database.tableExists("series_unit_decision") {
            _ = try? database.execute(ArtworkSchema.seriesUnitDecisionSchema)
        }
        hasUnitDecisionTable = database.tableExists("series_unit_decision")
    }

    /// Additive `film_collection_member` side table for TMDB movie collection membership (0.7.0 §5).
    /// Added without bumping `ArtworkSchema.version` (stays 3) so 0.6.2 opens and ignores it cleanly.
    private func ensureFilmCollectionTable() {
        if !database.tableExists("film_collection_member") {
            _ = try? database.execute(ArtworkSchema.filmCollectionMemberSchema)
        }
        hasFilmCollectionTable = database.tableExists("film_collection_member")
    }

    /// Changes whenever automatic data is cleared. A caller reads it before it starts working and hands it back
    /// to `store` / `saveIdentity`, which refuse to write when a clear happened in between.
    public var currentGeneration: Int { clears.value }

    var frameWorkToken: Int? {
        lock.withLock { frameWorkEnabled ? frameWorkEpoch : nil }
    }

    func setFrameWorkEnabled(_ enabled: Bool) {
        lock.withLock {
            guard !closed, frameWorkEnabled != enabled else { return }
            frameWorkEnabled = enabled
            frameWorkEpoch &+= 1
            if !enabled { cancelRemoteSamplesLocked() }
        }
    }

    func setArtworkPlaybackSource(_ url: URL?) {
        lock.withLock {
            playingSource = url
            if let url { remoteSamples[url]?.1.cancel() }
        }
    }

    func sampleRemote(_ url: URL, generation: Int, frameToken: Int,
                      operation: @escaping @Sendable () async -> PosterFrameOutcome) async -> PosterFrameOutcome {
        let sample: (UUID, Task<PosterFrameOutcome, Never>)? = lock.withLock {
            guard frameWorkEnabled, frameWorkEpoch == frameToken, generation == clears.value,
                  playingSource != url else { return nil }
            if let running = remoteSamples[url] { return running }
            let task = Task { await operation() }
            let entry = (UUID(), task)
            remoteSamples[url] = entry
            return entry
        }
        guard let (id, task) = sample else {
            return .none(reason: "remote sampling deferred during playback", candidates: [])
        }
        let outcome = await withTaskCancellationHandler { await task.value } onCancel: { task.cancel() }
        return lock.withLock {
            if remoteSamples[url]?.0 == id { remoteSamples[url] = nil }
            if task.isCancelled {
                return .none(reason: "remote sampling deferred during playback", candidates: [])
            }
            return outcome
        }
    }

    private func cancelRemoteSamplesLocked() {
        for (_, task) in remoteSamples.values { task.cancel() }
        remoteSamples.removeAll()
    }

    // MARK: Playback frames

    static let playbackFrameLimit = 24
    private static let playbackFrameEdge = 480
    private var playbackFramesDirectory: URL {
        directories.cache.appendingPathComponent("PlaybackFrames", isDirectory: true)
    }

    private func playbackFrameURL(for url: URL) -> URL {
        let version = url.isFileURL ? PosterFrameSampler.fileStamp(of: url) : ""
        let identity = url.isFileURL ? url.standardizedFileURL.absoluteString : url.absoluteString
        let digest = SHA256.hash(data: Data((identity + "\u{1}" + version).utf8))
        let name = digest.map { String(format: "%02x", $0) }.joined() + ".ppm"
        return playbackFramesDirectory.appendingPathComponent(name)
    }

    func savePlaybackFrame(_ frame: RGBFrame, for url: URL, generation: Int, frameToken: Int) -> Bool {
        guard max(frame.width, frame.height) <= Self.playbackFrameEdge else { return false }
        let target = playbackFrameURL(for: url)
        var data = Data("P6\n\(frame.width) \(frame.height)\n255\n".utf8)
        data.append(contentsOf: frame.pixels)
        return lock.withLock {
            guard frameWorkEnabled, frameWorkEpoch == frameToken, generation == clears.value else { return false }
            do {
                try fileManager.createDirectory(at: playbackFramesDirectory, withIntermediateDirectories: true)
                try data.write(to: target, options: .atomic)
                let others = try fileManager.contentsOfDirectory(at: playbackFramesDirectory, includingPropertiesForKeys: [.contentModificationDateKey])
                    .filter { $0 != target }
                    .map { ($0, (try? $0.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast) }
                    .sorted { $0.1 > $1.1 }
                for (old, _) in others.dropFirst(Self.playbackFrameLimit - 1) { try? fileManager.removeItem(at: old) }
                return true
            } catch { return false }
        }
    }

    func playbackFrame(for url: URL, generation: Int, frameToken: Int) -> RGBFrame? {
        let target = playbackFrameURL(for: url)
        return lock.withLock {
            guard frameWorkEnabled, frameWorkEpoch == frameToken, generation == clears.value,
                  let data = try? Data(contentsOf: target) else { return nil }
            return RGBFrame.parsePPM(data, maximumPixels: Self.playbackFrameEdge * Self.playbackFrameEdge)?.frame
        }
    }

    func hasPlaybackFrame(for url: URL) -> Bool {
        let target = playbackFrameURL(for: url)
        return lock.withLock { frameWorkEnabled && fileManager.fileExists(atPath: target.path) }
    }

    var stillCache: TitleDetailCache {
        TitleDetailCache(directory: directories.titleStills, clears: clears,
                         policy: .init(maxAge: 30 * 86_400, maxBytes: 200 * 1024 * 1024), files: detailFiles, clock: clock)
    }

    var detailCache: TitleDetailCache {
        TitleDetailCache(directory: directories.titleDetails, clears: clears, policy: detailPolicy, files: detailFiles, clock: clock)
    }

    // MARK: Identity rows

    public func saveIdentity(_ record: MediaIdentityRecord, ifGeneration expected: Int? = nil) throws {
        lock.lock(); defer { lock.unlock() }
        if let expected, expected != clears.value { throw ArtworkStoreError.cleared }
        try database.run("""
            INSERT INTO media_identity (media_id, title, alt_title, year, season, season_end, episode, episode_end, kind, guess,
                                        series_key, provider_ids, source, identified_at, file_size, file_modified)
            VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
            ON CONFLICT(media_id) DO UPDATE SET title=excluded.title, alt_title=excluded.alt_title, year=excluded.year,
                season=excluded.season, season_end=excluded.season_end, episode=excluded.episode, episode_end=excluded.episode_end,
                kind=excluded.kind, guess=excluded.guess, series_key=excluded.series_key, provider_ids=excluded.provider_ids,
                source=excluded.source, identified_at=excluded.identified_at, file_size=excluded.file_size, file_modified=excluded.file_modified
            """, [.integer(record.mediaID), .text(record.title), .text(record.alternateTitle), Self.optional(record.year),
                  Self.optional(record.season), Self.optional(record.seasonEnd), Self.optional(record.episode), Self.optional(record.episodeEnd),
                  .text(record.kind.rawValue), .text(record.guess.rawValue), .text(record.seriesKey),
                  .text(Self.encode(ids: record.providerIDs)), .text(record.source.rawValue), .real(record.identifiedAt.timeIntervalSince1970),
                  .integer(record.fileSize), .real(record.fileModified?.timeIntervalSince1970 ?? 0)])
    }

    public func identity(mediaID: Int64) -> MediaIdentityRecord? {
        identities(mediaIDs: [mediaID])[mediaID]
    }

    /// One query per 500 ids, for building the whole wall at once.
    public func identities(mediaIDs: [Int64]) -> [Int64: MediaIdentityRecord] {
        lock.lock(); defer { lock.unlock() }
        var result: [Int64: MediaIdentityRecord] = [:]
        var remaining = mediaIDs[...]
        while !remaining.isEmpty {
            let chunk = Array(remaining.prefix(500))
            remaining = remaining.dropFirst(chunk.count)
            let marks = Array(repeating: "?", count: chunk.count).joined(separator: ",")
            guard let rows = try? database.query("SELECT * FROM media_identity WHERE media_id IN (\(marks))", chunk.map { .integer($0) }) else { continue }
            for row in rows { if let record = Self.identity(from: row) { result[record.mediaID] = record } }
        }
        return result
    }

    public func removeIdentity(mediaID: Int64) throws {
        lock.lock(); defer { lock.unlock() }
        try database.run("DELETE FROM media_identity WHERE media_id = ?", [.integer(mediaID)])
    }

    public var identityCount: Int {
        lock.lock(); defer { lock.unlock() }
        return Int((try? database.scalarInt("SELECT COUNT(*) FROM media_identity")) ?? 0)
    }

    // MARK: Artwork records

    public func record(forKey key: String) -> ArtworkRecord? {
        records(forKeys: [key])[key]
    }

    /// A user-selected picture carries the previous match only while its filename binding still agrees.
    func boundFoldEntry(forKey key: String) -> ArtworkFoldEntry? {
        lock.lock(); defer { lock.unlock() }
        guard let raw = rawRecordsLocked([key])[key], raw.record.source == .user,
              !raw.isPendingRescope, !raw.isClearedStub else { return nil }
        return ArtworkFoldEntry.decode(raw.rawFoldEntry, boundToFile: raw.record.fileName)
    }

    public func records(forKeys keys: [String]) -> [String: ArtworkRecord] {
        lock.lock(); defer { lock.unlock() }
        return recordsLocked(keys)
    }

    private struct RawArtworkEntry {
        var record: ArtworkRecord
        /// Exact SQL `rescoped_to` value: `nil` (NULL, unmigrated), `""` (0.7.0 tile-wide confirmed), or `'K#sN'`.
        var rawRescopedTo: String?
        /// Exact SQL `fold_entry` value stored on a `.user` artwork row (N2).
        var rawFoldEntry: String?

        var isClearedStub: Bool {
            !record.userLocked
                && record.source == .miss
                && record.fileName.isEmpty
                && record.expiresAt == Date(timeIntervalSince1970: 0)
                && rawRescopedTo != nil
        }

        var isPendingRescope: Bool {
            record.userLocked
                && record.source == .online
                && !(rawRescopedTo ?? "").isEmpty
                && record.sourceStamp == ArtworkStore.pendingRescopeStamp
        }

        var isEffectivelyLocked: Bool {
            record.userLocked && !isPendingRescope
        }

        var effectiveRecord: ArtworkRecord? {
            if isClearedStub { return nil }
            var copy = record
            if isPendingRescope {
                copy.userLocked = false
                copy.expiresAt = .distantPast
                copy.rescopedTo = rawRescopedTo
                copy.isPendingRescope = true
            } else {
                copy.rescopedTo = ArtworkStore.nonEmpty(rawRescopedTo)
                copy.isPendingRescope = false
            }
            return copy
        }
    }

    private func rawRecordsLocked(_ keys: [String]) -> [String: RawArtworkEntry] {
        var result: [String: RawArtworkEntry] = [:]
        var remaining = keys[...]
        while !remaining.isEmpty {
            let chunk = Array(remaining.prefix(500))
            remaining = remaining.dropFirst(chunk.count)
            let marks = Array(repeating: "?", count: chunk.count).joined(separator: ",")
            guard let rows = try? database.query("SELECT * FROM artwork WHERE title_key IN (\(marks))", chunk.map { .text($0) }) else { continue }
            for row in rows { if let entry = Self.rawEntry(from: row) { result[entry.record.titleKey] = entry } }
        }
        return result
    }

    private func recordsLocked(_ keys: [String]) -> [String: ArtworkRecord] {
        var result: [String: ArtworkRecord] = [:]
        for (key, entry) in rawRecordsLocked(keys) {
            if let effective = entry.effectiveRecord { result[key] = effective }
        }
        return result
    }

    private func clearToRescopedStubLocked(titleKey: String) throws {
        var assignments = [
            "source = 'miss'", "provider = ''", "provider_id = ''",
            "file = ''", "file_size = 0", "width = 0", "height = 0",
            "source_stamp = ''", "expires_at = 0", "user_locked = 0"
        ]
        if hasContentColumns {
            assignments.append(contentsOf: ["content_media = NULL", "content_genres = NULL"])
        }
        if hasMatchedTitleColumns {
            assignments.append(contentsOf: ["matched_title = NULL", "matched_year = NULL"])
        }
        if hasFoldEntryColumn {
            assignments.append("fold_entry = NULL")
        }
        try database.run("UPDATE artwork SET \(assignments.joined(separator: ", ")) WHERE title_key = ?", [.text(titleKey)])
    }

    /// The TMDB facts stored with the poster match of a title key, if there are any.
    public func contentFacts(forKey key: String) -> PosterContentFacts? {
        guard let rec = record(forKey: key), !rec.isPendingRescope else { return nil }
        return rec.contentFacts
    }

    /// The facts of the title a library item was identified as (`media_identity.series_key`, then the artwork record of that key).
    public func contentFacts(forMediaID mediaID: Int64) -> PosterContentFacts? {
        guard let identity = identity(mediaID: mediaID), !identity.seriesKey.isEmpty else { return nil }
        return contentFacts(forKey: identity.seriesKey)
    }

    public var recordCount: Int {
        lock.lock(); defer { lock.unlock() }
        if hasRescopedColumn {
            return Int((try? database.scalarInt("""
                SELECT COUNT(*) FROM artwork
                WHERE NOT (user_locked = 0 AND source = 'miss' AND file = '' AND expires_at = 0 AND rescoped_to IS NOT NULL)
                """)) ?? 0)
        }
        return Int((try? database.scalarInt("SELECT COUNT(*) FROM artwork")) ?? 0)
    }

    public func fileURL(for record: ArtworkRecord) -> URL? {
        guard !record.fileName.isEmpty, !record.fileName.contains("/") else { return nil }
        return (record.source == .user ? directories.userImages : directories.cache).appendingPathComponent(record.fileName)
    }

    /// What the wall may use for a key right now. Expiry dates are honoured: an expired record is never `ready`.
    public func lookup(key: String) -> ArtworkLookup {
        lock.lock(); defer { lock.unlock() }
        guard let raw = rawRecordsLocked([key])[key], let record = raw.effectiveRecord else { return .missing }
        if raw.isPendingRescope { return .expired(record) }
        let now = clock()
        if record.source == .miss {
            return record.isExpired(at: now) ? .missing : .knownMiss(record)
        }
        if record.isExpired(at: now) { return .expired(record) }
        guard let url = fileURL(for: record), fileManager.fileExists(atPath: url.path) else {
            // The file was removed behind our back: forget the record unless the user's choice hangs on it.
            if !raw.record.userLocked {
                if raw.rawRescopedTo != nil {
                    _ = try? clearToRescopedStubLocked(titleKey: key)
                } else {
                    _ = try? database.run("DELETE FROM artwork WHERE title_key = ?", [.text(key)])
                }
            }
            return .missing
        }
        return .ready(record, url)
    }

    // MARK: Writing artwork

    func refreshGeneratedStamp(_ existing: ArtworkRecord, stamp: String, renewedOnlineAttempt: Bool,
                               generation: Int, frameToken: Int) -> ArtworkRecord? {
        lock.withLock {
            guard frameWorkEnabled, frameWorkEpoch == frameToken, generation == clears.value,
                  let raw = rawRecordsLocked([existing.titleKey])[existing.titleKey],
                  !raw.record.userLocked, !raw.isClearedStub,
                  var current = raw.effectiveRecord,
                  current.source == .generated, current.fileName == existing.fileName,
                  current.sourceStamp == existing.sourceStamp else { return nil }
            current.sourceStamp = stamp
            if renewedOnlineAttempt { current.fetchedAt = clock() }
            do {
                try database.run("UPDATE artwork SET source_stamp = ?, fetched_at = ? WHERE title_key = ?",
                                 [.text(stamp), .real(current.fetchedAt.timeIntervalSince1970), .text(current.titleKey)])
                return current
            } catch { return nil }
        }
    }

    /// Stores a fetched, extracted or generated picture for a key (not for user images or misses).
    @discardableResult
    public func store(_ image: NormalizedArtwork, key: String, source: ArtworkSource, provider: String = "", providerID: String = "",
                      expiresAt: Date? = nil, sourceStamp: String = "", contentFacts: PosterContentFacts? = nil,
                      matchedTitle: String? = nil, matchedYear: Int? = nil,
                      ifGeneration expected: Int? = nil, ifFrameToken frameToken: Int? = nil) throws -> ArtworkRecord {
        guard source != .user, source != .miss, !key.isEmpty else { throw ArtworkStoreError.unsupported }
        lock.lock(); defer { lock.unlock() }
        guard !closed else { throw ArtworkStoreError.cleared }
        if let expected, expected != clears.value { throw ArtworkStoreError.cleared }
        if let frameToken, !frameWorkEnabled || frameToken != frameWorkEpoch { throw ArtworkStoreError.cleared }
        let existingRaw = rawRecordsLocked([key])[key]
        if let existingRaw, existingRaw.isEffectivelyLocked {
            if existingRaw.record.source == .user { throw ArtworkStoreError.locked }
            // A chosen match stays that match: only the same provider id may refresh its picture.
            if existingRaw.record.provider != provider || existingRaw.record.providerID != providerID { throw ArtworkStoreError.locked }
        }
        let name = try write(image, key: key, into: directories.cache)
        let now = clock()
        // The facts and matched title belong to the matched online entry: refreshing the same provider id without new values keeps the stored ones.
        let sameTitle = existingRaw.map {
            !$0.isPendingRescope && !$0.isClearedStub && $0.record.provider == provider && $0.record.providerID == providerID && !provider.isEmpty
        } ?? false
        let facts = contentFacts ?? (sameTitle ? existingRaw?.record.contentFacts : nil)
        let normalizedTitle = Self.nonEmpty(matchedTitle) ?? (sameTitle ? existingRaw?.record.matchedTitle : nil)
        let resolvedYear = matchedYear ?? (sameTitle ? existingRaw?.record.matchedYear : nil)
        let effectiveLocked = existingRaw?.isEffectivelyLocked ?? false
        let preservedMarker = existingRaw?.rawRescopedTo
        let record = ArtworkRecord(titleKey: key, source: source, provider: provider, providerID: providerID, fileName: name,
                                   fileSize: Int64(image.data.count), width: image.width, height: image.height, sourceStamp: sourceStamp,
                                   fetchedAt: now, expiresAt: expiresAt, attempts: 0, userLocked: effectiveLocked, lastUsedAt: now,
                                   contentFacts: facts, matchedTitle: normalizedTitle, matchedYear: resolvedYear,
                                   rescopedTo: Self.nonEmpty(preservedMarker), isPendingRescope: false)
        do { try upsert(record, rawRescopedTo: preservedMarker) } catch {
            try? fileManager.removeItem(at: directories.cache.appendingPathComponent(name))
            throw error
        }
        removeFile(of: existingRaw?.record, except: name)
        return record
    }

    /// The user chose this picture for the title. Kept in Application Support until reverted.
    /// When `key` is a unit key (`K#sN`), also locks any existing `series_unit_decision` row for that unit
    /// atomically in the same SQL transaction so automatic split passes never revert a user-imaged unit.
    @discardableResult
    public func setUserImage(_ image: NormalizedArtwork, key: String) throws -> ArtworkRecord {
        try commitManualImage(image, keys: [key], match: nil, permit: nil)[0]
    }

    struct ManualMatch {
        let provider: String
        let id: String
        let expires: Date?
        let facts: PosterContentFacts?
        let title: String?
        let year: Int?
    }

    /// One transaction for the whole folded tile. Superseded files stay intact until COMMIT;
    /// new files belong to this operation and are removed if any member fails.
    func commitManualImage(_ image: NormalizedArtwork, keys: [String], match: ManualMatch?,
                           permit: ChoicePermit?) throws -> [ArtworkRecord] {
        try commitManualImage(image, keys: keys, match: match, permit: permit, explicitLocal: nil)
    }

    private func commitManualImage(_ image: NormalizedArtwork, keys: [String], match: ManualMatch?,
                                   permit: ChoicePermit?, explicitLocal: LocalImagePermit?) throws -> [ArtworkRecord] {
        guard !keys.isEmpty, keys.allSatisfy({ !$0.isEmpty }), Set(keys).count == keys.count else {
            throw ArtworkStoreError.unsupported
        }
        lock.lock(); defer { lock.unlock() }
        if let local = explicitLocal {
            guard match == nil, permit == nil else { throw ArtworkStoreError.unsupported }
            guard !closed, local.storeID == localImageOwner, local.generation == clears.value, local.epoch == frameWorkEpoch else { throw ArtworkStoreError.cleared }
            guard local.recording == frameWorkEnabled else { throw ArtworkStoreError.historyOff }
        } else {
            try validateChoiceLocked(permit?.generation, permit?.epoch)
        }
        let prior = rawRecordsLocked(keys)
        let folder = match == nil ? directories.userImages : directories.cache
        var staged = [ArtworkRecord]()
        staged.reserveCapacity(keys.count)
        let now = clock()
        do {
            try database.transaction {
                for key in keys {
                    let existingRaw = prior[key]
                    let unitScope = SeriesUnitScope.parse(key)
                    let name = try write(image, key: key, into: folder)
                    let record = ArtworkRecord(titleKey: key, source: match == nil ? .user : .online,
                        provider: match?.provider ?? "", providerID: match?.id ?? "", fileName: name,
                        fileSize: Int64(image.data.count), width: image.width, height: image.height,
                        sourceStamp: match == nil ? "" : "on", fetchedAt: now, expiresAt: match?.expires,
                        attempts: 0, userLocked: true, lastUsedAt: now, contentFacts: match?.facts,
                        matchedTitle: Self.nonEmpty(match?.title), matchedYear: match?.year)
                    staged.append(record)
                    if match != nil {
                        try upsert(record, rawRescopedTo: "")
                        continue
                    }
                    let encodedFoldEntry: String? = {
                        guard unitScope == nil,
                              let existing = existingRaw,
                              !existing.isPendingRescope,
                              !existing.isClearedStub else { return nil }
                        if existing.record.source == .online,
                           !existing.record.provider.isEmpty,
                           !existing.record.providerID.isEmpty,
                           let media = existing.record.contentFacts?.media
                               ?? cachedMediaForFoldLocked(titleKey: key, provider: existing.record.provider, providerID: existing.record.providerID) {
                            return ArtworkFoldEntry(
                                provider: existing.record.provider,
                                media: media,
                                providerID: existing.record.providerID,
                                matchedTitle: existing.record.matchedTitle,
                                wasUserLocked: existing.isEffectivelyLocked
                            ).encode(boundToFile: name)
                        }
                        if existing.record.source == .user,
                           let inherited = ArtworkFoldEntry.decode(existing.rawFoldEntry, boundToFile: existing.record.fileName) {
                            return inherited.encode(boundToFile: name)
                        }
                        return nil
                    }()
                    try upsert(record, rawRescopedTo: "", rawFoldEntry: encodedFoldEntry)
                    if let unitScope, hasUnitDecisionTable, explicitLocal?.recording != false {
                        try database.run("UPDATE series_unit_decision SET user_locked = 1 WHERE anchor_key = ? AND season = ?",
                                         [.text(unitScope.anchorKey), .integer(Int64(unitScope.season))])
                    }
                }
            }
        } catch {
            for record in staged { removeFile(of: record, except: nil) }
            throw error
        }
        for record in staged { removeFile(of: prior[record.titleKey]?.record, except: record.fileName) }
        return staged
    }

    /// Read-only lookup of `online_match_cache.content_media` used inside `setUserImage`'s transaction when an
    /// active `.online` row has NULL `content_media` (never writes to `online_match_cache`).
    private func cachedMediaForFoldLocked(titleKey: String, provider: String, providerID: String) -> TMDBMediaType? {
        guard hasOnlineMatchCacheTable else { return nil }
        guard let rows = try? database.query("""
            SELECT content_media FROM online_match_cache
            WHERE title_key = ? AND is_miss = 0 AND content_media IS NOT NULL AND content_media != '' AND expires_at > ?
            ORDER BY CASE WHEN provider = ? AND provider_id = ? THEN 0 ELSE 1 END, fetched_at DESC, kind ASC
            LIMIT 1
            """, [.text(titleKey), .real(clock().timeIntervalSince1970), .text(provider), .text(providerID)]),
              let raw = rows.first?["content_media"]?.stringValue else { return nil }
        return TMDBMediaType(rawValue: raw)
    }

    /// Stores a user-chosen image on unit `scope` (`K#sN`) and atomically locks any existing unit decision.
    @discardableResult
    public func setUserImage(_ image: NormalizedArtwork, forUnit scope: SeriesUnitScope) throws -> ArtworkRecord {
        try setUserImage(image, key: scope.unitKey)
    }

    /// Back to automatic artwork: the user's image and the lock are removed.
    public func revertUserChoice(key: String) throws {
        lock.lock(); defer { lock.unlock() }
        let existingRaw = rawRecordsLocked([key])[key]
        if existingRaw?.rawRescopedTo != nil {
            try clearToRescopedStubLocked(titleKey: key)
        } else {
            try database.run("DELETE FROM artwork WHERE title_key = ?", [.text(key)])
        }
        removeFile(of: existingRaw?.record, except: nil)
    }

    /// The user picked a candidate (provider and id); the automatic work keeps to it. The picture comes with a later `store`.
    /// Passing `confirmedTileWide: true` marks the row (`rescoped_to = ''`) so `migrate070Scopes` never re-scopes a deliberate 0.7.0 lock.
    public func lockMatch(key: String, provider: String, providerID: String,
                          contentFacts: PosterContentFacts? = nil,
                          matchedTitle: String? = nil, matchedYear: Int? = nil,
                          confirmedTileWide: Bool = false, ifGeneration generation: Int? = nil, ifFrameToken token: Int? = nil) throws {
        guard !key.isEmpty, !provider.isEmpty, !providerID.isEmpty else { throw ArtworkStoreError.unsupported }
        lock.lock(); defer { lock.unlock() }
        let existingRaw = rawRecordsLocked([key])[key]
        try validateChoiceLocked(generation, token)
        if existingRaw?.record.source == .user && existingRaw?.isEffectivelyLocked == true { throw ArtworkStoreError.locked }
        let now = clock()
        let marker: String? = (confirmedTileWide || existingRaw?.rawRescopedTo != nil) ? "" : nil
        try upsert(ArtworkRecord(titleKey: key, source: .online, provider: provider, providerID: providerID, fileName: "", fileSize: 0, width: 0,
                                 height: 0, sourceStamp: "", fetchedAt: now, expiresAt: now, attempts: 0, userLocked: true, lastUsedAt: now,
                                 contentFacts: contentFacts, matchedTitle: Self.nonEmpty(matchedTitle), matchedYear: matchedYear),
                   rawRescopedTo: marker)
        removeFile(of: existingRaw?.record, except: nil)
    }

    /// Remembers that nothing was found, so the title is not asked about again until `retryAfter` has passed.
    public func recordMiss(key: String, retryAfter: TimeInterval = ArtworkExpiry.miss) throws {
        guard !key.isEmpty else { throw ArtworkStoreError.unsupported }
        lock.lock(); defer { lock.unlock() }
        let existingRaw = rawRecordsLocked([key])[key]
        if let existingRaw, !existingRaw.isPendingRescope, !existingRaw.isClearedStub,
           existingRaw.isEffectivelyLocked || (existingRaw.record.source != .miss && !existingRaw.record.isExpired(at: clock())) {
            throw ArtworkStoreError.locked
        }
        let now = clock()
        let preservedMarker = existingRaw?.rawRescopedTo
        let previousAttempts = (existingRaw?.isClearedStub == true || existingRaw?.isPendingRescope == true) ? 0 : (existingRaw?.record.attempts ?? 0)
        try upsert(ArtworkRecord(titleKey: key, source: .miss, provider: "", providerID: "", fileName: "", fileSize: 0, width: 0, height: 0,
                                 sourceStamp: "", fetchedAt: now, expiresAt: now.addingTimeInterval(retryAfter), attempts: previousAttempts + 1,
                                 userLocked: false, lastUsedAt: now),
                   rawRescopedTo: preservedMarker)
        removeFile(of: existingRaw?.record, except: nil)
    }

    /// Notes that the wall showed these titles (for least-recently-used trimming).
    public func markUsed(keys: [String]) {
        guard !keys.isEmpty else { return }
        lock.lock(); defer { lock.unlock() }
        let stamp = clock().timeIntervalSince1970
        var remaining = keys[...]
        while !remaining.isEmpty {
            let chunk = Array(remaining.prefix(500))
            remaining = remaining.dropFirst(chunk.count)
            let marks = Array(repeating: "?", count: chunk.count).joined(separator: ",")
            _ = try? database.run("UPDATE artwork SET last_used_at = ? WHERE title_key IN (\(marks))", [.real(stamp)] + chunk.map { .text($0) })
        }
    }

    // MARK: Expiry, trimming, clearing

    /// Deletes automatic records (and their files) whose expiry date has passed. A user lock keeps its record.
    @discardableResult
    public func purgeExpired() -> Int {
        lock.lock(); defer { lock.unlock() }
        let now = clock().timeIntervalSince1970
        guard let rows = try? database.query("SELECT * FROM artwork WHERE expires_at IS NOT NULL AND expires_at <= ? AND source != 'user'", [.real(now)]) else { return 0 }
        var removed = 0
        for row in rows {
            guard let raw = Self.rawEntry(from: row), !raw.isClearedStub, !raw.isPendingRescope else { continue }
            do {
                try evictLocked(raw)
                removeFile(of: raw.record, except: nil)
                removed += 1
            } catch { continue }
        }
        if hasFilmCollectionTable {
            let noCollectionCutoff = now - Self.filmCollectionNoCollectionTTL
            _ = try? database.run(
                "DELETE FROM film_collection_member WHERE collection_id = '' AND checked_at <= ?",
                [.real(noCollectionCutoff)]
            )
        }
        return removed
    }

    public var cacheBytes: Int {
        lock.lock(); defer { lock.unlock() }
        return Int((try? database.scalarInt("SELECT COALESCE(SUM(file_size), 0) FROM artwork WHERE source != 'user' AND file != ''")) ?? 0)
    }

    /// Least recently used first, until the cache is at most 80 % of the limit. Files nobody refers to go too.
    public func trimCache() {
        lock.lock(); defer { lock.unlock() }
        sweepOrphans()
        let total = Int((try? database.scalarInt("SELECT COALESCE(SUM(file_size), 0) FROM artwork WHERE source != 'user' AND file != ''")) ?? 0)
        guard total > cacheLimit, let rows = try? database.query("SELECT * FROM artwork WHERE source != 'user' AND file != '' ORDER BY last_used_at ASC, fetched_at ASC") else { return }
        var size = total
        let target = cacheLimit * 4 / 5
        for row in rows where size > target {
            guard let raw = Self.rawEntry(from: row), !raw.isPendingRescope else { continue }
            do {
                try evictLocked(raw, expiredAt: clock())
                removeFile(of: raw.record, except: nil)
                size -= Int(raw.record.fileSize)
            } catch { continue }
        }
    }

    private func evictLocked(_ raw: RawArtworkEntry, expiredAt: Date? = nil, preserveRawLock: Bool = false) throws {
        if raw.isEffectivelyLocked || (preserveRawLock && raw.record.userLocked) {
            try database.run("UPDATE artwork SET file = '', file_size = 0, width = 0, height = 0, expires_at = COALESCE(?,expires_at) WHERE title_key = ?",
                             [SQLiteValue.date(expiredAt), .text(raw.record.titleKey)])
        } else if raw.rawRescopedTo != nil {
            try clearToRescopedStubLocked(titleKey: raw.record.titleKey)
        } else {
            try database.run("DELETE FROM artwork WHERE title_key = ?", [.text(raw.record.titleKey)])
        }
    }

    /// 清除缩略图缓存: every poster file in the cache folder goes. Records of automatic artwork are dropped;
    /// a match the user chose keeps its provider id (and is fetched again). Does not touch `series_unit_decision` or `rescoped_to`.
    public func clearCache() { try? clearCacheChecked() }

    func clearCacheChecked() throws {
        lock.lock(); defer { lock.unlock() }
        guard !closed else { throw ArtworkStoreError.cleared }
        clearDetailCache()
        cancelRemoteSamplesLocked()
        try database.transaction {
            if hasRescopedColumn {
                try database.run("DELETE FROM artwork WHERE source != 'user' AND user_locked = 0 AND rescoped_to IS NULL")
                let marked = try database.query("SELECT title_key FROM artwork WHERE source != 'user' AND user_locked = 0 AND rescoped_to IS NOT NULL")
                for row in marked {
                    if let key = row["title_key"]?.stringValue { try clearToRescopedStubLocked(titleKey: key) }
                }
            } else {
                try database.run("DELETE FROM artwork WHERE source != 'user' AND user_locked = 0")
            }
            try database.run("UPDATE artwork SET file = '', file_size = 0, width = 0, height = 0, expires_at = ? WHERE source != 'user' AND user_locked = 1",
                             [.real(clock().timeIntervalSince1970)])
            if hasOnlineMatchCacheTable { try database.run("DELETE FROM online_match_cache") }
            if hasFilmCollectionTable { try database.run("DELETE FROM film_collection_member") }
        }
        DriveFrameCache.clear(in: directories)
        retireCacheFolder(directories.cache)
    }

    /// Clears the posters that came from an online service ("clear downloaded posters" in Settings): their files and records
    /// go (a match the user chose keeps its provider id and is fetched again). Posters that were drawn or found next to the
    /// file stay. Does not touch `series_unit_decision` or `rescoped_to`. Returns how many records were removed.
    @discardableResult
    public func clearOnlineArtwork() -> Int {
        lock.lock(); defer { lock.unlock() }
        guard !closed else { return 0 }
        clearDetailCache()
        cancelRemoteSamplesLocked()
        do {
            let rows = try database.query("SELECT * FROM artwork WHERE source = 'online'").compactMap(Self.rawEntry)
            try database.transaction {
                for raw in rows { try evictLocked(raw, expiredAt: clock(), preserveRawLock: true) }
                if hasOnlineMatchCacheTable { try database.run("DELETE FROM online_match_cache") }
                if hasFilmCollectionTable { try database.run("DELETE FROM film_collection_member") }
            }
            for raw in rows { removeFile(of: raw.record, except: nil) }
            DriveFrameCache.clear(in: directories)
            return rows.count
        } catch { return 0 }
    }

    /// One title leaves the recent list: the identification rows of its files and the automatic artwork of its keys go
    /// (an image or a match the user chose stays). Work for this title that is running right now may still write one record
    /// afterwards; the cache trimming removes it, and it is not shown because the title is not in the recent list.
    public func forget(mediaIDs: [Int64], titleKeys: [String]) {
        lock.lock(); defer { lock.unlock() }
        var remaining = mediaIDs[...]
        while !remaining.isEmpty {
            let chunk = Array(remaining.prefix(500))
            remaining = remaining.dropFirst(chunk.count)
            let marks = Array(repeating: "?", count: chunk.count).joined(separator: ",")
            _ = try? database.run("DELETE FROM media_identity WHERE media_id IN (\(marks))", chunk.map { .integer($0) })
        }
        let rawRows = rawRecordsLocked(titleKeys)
        for raw in rawRows.values where !raw.record.userLocked && raw.record.source != .user && !raw.isClearedStub {
            guard (try? evictLocked(raw)) != nil else { continue }
            removeFile(of: raw.record, except: nil)
        }
        if hasOnlineMatchCacheTable {
            let locked = Set(rawRows.values.filter(\.isEffectivelyLocked).map(\.record.titleKey))
            let removable = titleKeys.filter { !$0.isEmpty && !locked.contains($0) }
            var remainingKeys = removable[...]
            while !remainingKeys.isEmpty {
                let chunk = Array(remainingKeys.prefix(500))
                remainingKeys = remainingKeys.dropFirst(chunk.count)
                let marks = Array(repeating: "?", count: chunk.count).joined(separator: ",")
                _ = try? database.run("DELETE FROM online_match_cache WHERE title_key IN (\(marks))", chunk.map { .text($0) })
            }
        }
    }

    /// 清除播放历史: all identification rows, `series_unit_decision` (matching user-locked online artwork),
    /// and every artwork record and file that is not a user's own image.
    public func clearAutomatic() throws {
        lock.lock(); defer { lock.unlock() }
        guard !closed else { throw ArtworkStoreError.cleared }
        clearDetailCache()
        DriveFrameCache.clear(in: directories)
        cancelRemoteSamplesLocked()
        // Playback frames are small and bounded. Delete them before returning, including when SQL fails.
        try? fileManager.removeItem(at: playbackFramesDirectory)
        try database.transaction {
            try database.run("DELETE FROM media_identity")
            try database.run("DELETE FROM artwork WHERE source != 'user'")
            if hasOnlineMatchCacheTable {
                try database.run("DELETE FROM online_match_cache")
            }
            if hasFilmCollectionTable {
                try database.run("DELETE FROM film_collection_member")
            }
            if hasUnitDecisionTable {
                try database.run("DELETE FROM series_unit_decision")
            }
        }
        retireCacheFolder(directories.cache)
    }

    private func clearDetailCache() {
        clears.increment {
            retireCacheFolder(directories.titleDetails, removeNowOnFailure: true)
            retireCacheFolder(directories.titleStills, removeNowOnFailure: true)
        }
    }

    // MARK: Files

    private func write(_ image: NormalizedArtwork, key: String, into folder: URL) throws -> String {
        guard image.fileExtension == "jpg" || image.fileExtension == "png", !image.data.isEmpty else { throw ArtworkStoreError.unsupported }
        do {
            try fileManager.createDirectory(at: folder, withIntermediateDirectories: true)
            let digest = SHA256.hash(data: Data(key.utf8)).prefix(10).map { String(format: "%02x", $0) }.joined()
            let name = digest + "-" + UUID().uuidString + "." + image.fileExtension
            try image.data.write(to: folder.appendingPathComponent(name), options: .atomic)
            return name
        } catch {
            throw ArtworkStoreError.fileWriteFailed
        }
    }

    private func removeFile(of record: ArtworkRecord?, except keep: String?) {
        guard let record, !record.fileName.isEmpty, record.fileName != keep, let url = fileURL(for: record) else { return }
        try? fileManager.removeItem(at: url)
    }

    /// Takes the cache folder out of use with one rename and deletes it on a background queue, so clearing never
    /// waits for thousands of file deletions (the caller may be the main actor). The folder is made again by the
    /// next write. A folder left behind by a quit in the middle is removed at the next start.
    private func retireCacheFolder(_ folder: URL, removeNowOnFailure: Bool = false) {
        guard fileManager.fileExists(atPath: folder.path) else { return }
        let retired = folder.deletingLastPathComponent().appendingPathComponent(folder.lastPathComponent + Self.retiredMarker + UUID().uuidString, isDirectory: true)
        do {
            try fileManager.moveItem(at: folder, to: retired)
        } catch {
            if removeNowOnFailure {
                try? fileManager.removeItem(at: folder)
                return
            }
            // Could not rename: fall back to deleting the files one by one, still off this thread.
            let urls = (try? fileManager.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? []
            DispatchQueue.global(qos: .utility).async { for url in urls { try? FileManager.default.removeItem(at: url) } }
            return
        }
        DispatchQueue.global(qos: .utility).async { try? FileManager.default.removeItem(at: retired) }
    }

    private static let retiredMarker = ".retired-"

    private func removeRetiredFolders(for folder: URL) {
        let parent = folder.deletingLastPathComponent()
        let prefix = folder.lastPathComponent + Self.retiredMarker
        guard let urls = try? fileManager.contentsOfDirectory(at: parent, includingPropertiesForKeys: nil) else { return }
        let stale = urls.filter { $0.lastPathComponent.hasPrefix(prefix) }
        guard !stale.isEmpty else { return }
        DispatchQueue.global(qos: .utility).async { for url in stale { try? FileManager.default.removeItem(at: url) } }
    }

    private func sweepOrphans() {
        guard let urls = try? fileManager.contentsOfDirectory(at: directories.cache, includingPropertiesForKeys: nil), !urls.isEmpty else { return }
        guard let rows = try? database.query("SELECT file FROM artwork WHERE file != ''") else { return }
        let known = Set(rows.compactMap { $0["file"]?.stringValue })
        for url in urls where url.lastPathComponent != playbackFramesDirectory.lastPathComponent
            && url.lastPathComponent != DriveFrameCache.folderName
            && !known.contains(url.lastPathComponent) {
            try? fileManager.removeItem(at: url)
        }
    }

    // MARK: Shared online match cache (D5.2)

    public static let tmdbConfigCacheKey = "__tmdb_image_config__"
    public static let tmdbConfigCacheKind = "config"
    public static let tmdbConfigTTL: TimeInterval = 30 * ArtworkExpiry.day

    /// Reads an unexpired match (or negative miss) from `online_match_cache`. Returns nil when absent or expired.
    public func onlineMatch(forKey titleKey: String, kind: String) -> OnlineMatchCacheRecord? {
        guard !titleKey.isEmpty, !kind.isEmpty else { return nil }
        lock.lock(); defer { lock.unlock() }
        guard hasOnlineMatchCacheTable else { return nil }
        guard let row = (try? database.query(
            "SELECT * FROM online_match_cache WHERE title_key = ? AND kind = ? LIMIT 1",
            [.text(titleKey), .text(kind)]
        ))?.first,
              let record = Self.onlineMatchRecord(from: row) else {
            return nil
        }
        return record.isExpired(at: clock()) ? nil : record
    }

    /// The unexpired matches (and misses) of many titles, of both kinds: what `onlineMatch(forKey:kind:)` answers for each of them, 500 keys a
    /// statement. The lock is let go between two statements, so that a long list does not hold up the resolver.
    public func onlineMatches(forKeys keys: [String]) -> [OnlineMatchCacheRecord] {
        var result: [OnlineMatchCacheRecord] = []
        var remaining = Array(Set(keys.filter { !$0.isEmpty }))[...]
        while !remaining.isEmpty {
            let chunk = Array(remaining.prefix(500))
            remaining = remaining.dropFirst(chunk.count)
            lock.lock(); defer { lock.unlock() }
            guard hasOnlineMatchCacheTable else { return result }
            let marks = Array(repeating: "?", count: chunk.count).joined(separator: ",")
            guard let rows = try? database.query("SELECT * FROM online_match_cache WHERE title_key IN (\(marks)) AND kind IN ('series', 'film')",
                                                 chunk.map { .text($0) }) else { continue }
            let now = clock()
            result += rows.compactMap(Self.onlineMatchRecord(from:)).filter { !$0.isExpired(at: now) }
        }
        return result
    }

    /// Reads the persisted TMDB image configuration `(secureBaseURL, posterSize)` when unexpired (30-day TTL, D5.5).
    public func tmdbImageConfig() -> (base: String, size: String)? {
        guard let record = onlineMatch(forKey: Self.tmdbConfigCacheKey, kind: Self.tmdbConfigCacheKind),
              !record.isMiss,
              let base = record.posterPath, !base.isEmpty,
              let size = record.backdropPath, !size.isEmpty else {
            return nil
        }
        return (base, size)
    }

    /// Persists the TMDB image configuration for 30 days (D5.5). Respects generation guard.
    public func saveTMDBImageConfig(base: String, size: String, ifGeneration generation: Int? = nil) {
        let now = clock()
        let record = OnlineMatchCacheRecord(
            titleKey: Self.tmdbConfigCacheKey,
            kind: Self.tmdbConfigCacheKind,
            provider: ArtworkService.tmdb.rawValue,
            providerID: "config",
            matchedTitle: "",
            posterPath: base,
            backdropPath: size,
            isMiss: false,
            fetchedAt: now,
            expiresAt: now.addingTimeInterval(Self.tmdbConfigTTL)
        )
        try? saveOnlineMatch(record, ifGeneration: generation)
    }

    /// Stores an automatic match or negative miss in `online_match_cache`. Never writes if `ifGeneration` is stale
    /// (history/cache was cleared while work ran) or if the key has a user-locked `artwork` row.
    /// When `preserveUnitRoleIfUnchangedProvider` is true (Home/Drive single-title lookups whose folder classification
    /// is unknown, S4), an existing `unit_role` and `anchor_key` written by the series page are kept when the new
    /// non-miss match has the same provider and provider ID.
    public func saveOnlineMatch(
        _ record: OnlineMatchCacheRecord,
        ifGeneration generation: Int? = nil,
        preserveUnitRoleIfUnchangedProvider: Bool = false
    ) throws {
        guard !record.titleKey.isEmpty, !record.kind.isEmpty else { return }
        lock.lock(); defer { lock.unlock() }
        guard hasOnlineMatchCacheTable else { return }
        if let generation, generation != clears.value {
            throw ArtworkStoreError.cleared
        }
        if record.kind != Self.tmdbConfigCacheKind,
           rawRecordsLocked([record.titleKey])[record.titleKey]?.isEffectivelyLocked == true {
            return
        }
        let factCols = record.contentFacts?.columnValues
        if hasOnlineMatchUnitColumns {
            var effectiveUnitRole = Self.nonEmpty(record.unitRole)
            var effectiveAnchorKey = Self.nonEmpty(record.anchorKey)
            if preserveUnitRoleIfUnchangedProvider, !record.isMiss,
               (effectiveUnitRole == nil || effectiveAnchorKey == nil),
               !record.provider.isEmpty, !record.providerID.isEmpty,
               let existing = (try? database.query("""
                   SELECT unit_role, anchor_key FROM online_match_cache
                   WHERE title_key = ? AND is_miss = 0 AND provider = ? AND provider_id = ?
                     AND (unit_role IS NOT NULL OR anchor_key IS NOT NULL)
                   ORDER BY CASE WHEN kind = ? THEN 0 ELSE 1 END, fetched_at DESC
                   LIMIT 1
                   """, [.text(record.titleKey), .text(record.provider), .text(record.providerID), .text(record.kind)]))?.first {
                if effectiveUnitRole == nil { effectiveUnitRole = Self.nonEmpty(existing["unit_role"]?.stringValue) }
                if effectiveAnchorKey == nil { effectiveAnchorKey = Self.nonEmpty(existing["anchor_key"]?.stringValue) }
            }
            try database.run("""
                INSERT INTO online_match_cache (
                    title_key, kind, provider, provider_id, matched_title, matched_year, original_title,
                    content_media, content_genres, poster_path, backdrop_path, overview,
                    original_language, unit_role, anchor_key, is_miss, fetched_at, expires_at
                ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
                ON CONFLICT(title_key, kind) DO UPDATE SET
                    provider=excluded.provider,
                    provider_id=excluded.provider_id,
                    matched_title=excluded.matched_title,
                    matched_year=excluded.matched_year,
                    original_title=excluded.original_title,
                    content_media=excluded.content_media,
                    content_genres=excluded.content_genres,
                    poster_path=excluded.poster_path,
                    backdrop_path=excluded.backdrop_path,
                    overview=excluded.overview,
                    original_language=excluded.original_language,
                    unit_role=excluded.unit_role,
                    anchor_key=excluded.anchor_key,
                    is_miss=excluded.is_miss,
                    fetched_at=excluded.fetched_at,
                    expires_at=excluded.expires_at
                """, [
                    .text(record.titleKey),
                    .text(record.kind),
                    .text(record.provider),
                    .text(record.providerID),
                    .text(record.matchedTitle),
                    Self.optional(record.matchedYear),
                    Self.nonEmpty(record.originalTitle).map(SQLiteValue.text) ?? .null,
                    factCols.map { .text($0.media) } ?? .null,
                    factCols.map { .text($0.genres) } ?? .null,
                    Self.nonEmpty(record.posterPath).map(SQLiteValue.text) ?? .null,
                    Self.nonEmpty(record.backdropPath).map(SQLiteValue.text) ?? .null,
                    Self.nonEmpty(record.overview).map(SQLiteValue.text) ?? .null,
                    Self.nonEmpty(record.originalLanguage).map(SQLiteValue.text) ?? .null,
                    effectiveUnitRole.map(SQLiteValue.text) ?? .null,
                    effectiveAnchorKey.map(SQLiteValue.text) ?? .null,
                    .integer(record.isMiss ? 1 : 0),
                    .real(record.fetchedAt.timeIntervalSince1970),
                    .real(record.expiresAt.timeIntervalSince1970)
                ])
        } else {
            try database.run("""
                INSERT INTO online_match_cache (
                    title_key, kind, provider, provider_id, matched_title, matched_year,
                    content_media, content_genres, poster_path, backdrop_path, overview,
                    original_language, is_miss, fetched_at, expires_at
                ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
                ON CONFLICT(title_key, kind) DO UPDATE SET
                    provider=excluded.provider,
                    provider_id=excluded.provider_id,
                    matched_title=excluded.matched_title,
                    matched_year=excluded.matched_year,
                    content_media=excluded.content_media,
                    content_genres=excluded.content_genres,
                    poster_path=excluded.poster_path,
                    backdrop_path=excluded.backdrop_path,
                    overview=excluded.overview,
                    original_language=excluded.original_language,
                    is_miss=excluded.is_miss,
                    fetched_at=excluded.fetched_at,
                    expires_at=excluded.expires_at
                """, [
                    .text(record.titleKey),
                    .text(record.kind),
                    .text(record.provider),
                    .text(record.providerID),
                    .text(record.matchedTitle),
                    Self.optional(record.matchedYear),
                    factCols.map { .text($0.media) } ?? .null,
                    factCols.map { .text($0.genres) } ?? .null,
                    Self.nonEmpty(record.posterPath).map(SQLiteValue.text) ?? .null,
                    Self.nonEmpty(record.backdropPath).map(SQLiteValue.text) ?? .null,
                    Self.nonEmpty(record.overview).map(SQLiteValue.text) ?? .null,
                    Self.nonEmpty(record.originalLanguage).map(SQLiteValue.text) ?? .null,
                    .integer(record.isMiss ? 1 : 0),
                    .real(record.fetchedAt.timeIntervalSince1970),
                    .real(record.expiresAt.timeIntervalSince1970)
                ])
        }
    }

    /// Reads stored anchor titles (`matched_title` and `original_title`) for an enclosing series folder's key
    /// from `artwork` and `online_match_cache` so Home, Drive Browser, and Series Page share the exact same
    /// D2.4 composite anchor titles (S4).
    public func storedAnchorTitles(enclosingTitle: String, enclosingYear: Int?) -> [String] {
        let trimmed = enclosingTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return [] }
        let datedKey = enclosingYear.map { MediaTitleParser.titleKey(title: trimmed, year: $0) } ?? ""
        let plainKey = MediaTitleParser.titleKey(title: trimmed, year: nil)
        let keys = Array(Set([datedKey, plainKey].filter { !$0.isEmpty }))
        guard !keys.isEmpty else { return [] }

        lock.lock(); defer { lock.unlock() }
        var titles: [String] = []
        var seen = Set<String>()
        func append(_ raw: String?) {
            guard let t = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !t.isEmpty else { return }
            let norm = ArtworkTitleMatcher.normalize(t)
            if !norm.isEmpty && seen.insert(norm).inserted {
                titles.append(t)
            }
        }
        let artRows = recordsLocked(keys)
        for key in [datedKey, plainKey] where !key.isEmpty {
            if let rec = artRows[key], !rec.isPendingRescope, rec.userLocked || rec.source == .online {
                append(rec.matchedTitle)
            }
        }
        if hasOnlineMatchCacheTable {
            let now = clock()
            for key in [datedKey, plainKey] where !key.isEmpty {
                for kind in ["series", "film"] {
                    if let row = (try? database.query(
                        "SELECT * FROM online_match_cache WHERE title_key = ? AND kind = ? LIMIT 1",
                        [.text(key), .text(kind)]
                    ))?.first,
                       let rec = Self.onlineMatchRecord(from: row),
                       !rec.isMiss, !rec.isExpired(at: now) {
                        append(rec.matchedTitle)
                        append(rec.originalTitle)
                    }
                }
            }
        }
        return titles
    }

    /// Reads stored enclosing anchor identity (provider, providerID, matchedTitle, originalTitle, year, contentFacts)
    /// from `artwork` / `online_match_cache` for A1/A3/A4 unit resolution on Home and Drive Browser.
    public func storedAnchorMatch(enclosingTitle: String, enclosingYear: Int?) -> (provider: String, providerID: String, title: String?, originalTitle: String?, year: Int?, contentFacts: PosterContentFacts?)? {
        let trimmed = enclosingTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let datedKey = enclosingYear.map { MediaTitleParser.titleKey(title: trimmed, year: $0) } ?? ""
        let plainKey = MediaTitleParser.titleKey(title: trimmed, year: nil)
        let keys = [datedKey, plainKey].filter { !$0.isEmpty }
        guard !keys.isEmpty else { return nil }

        lock.lock(); defer { lock.unlock() }
        let artRows = recordsLocked(keys)
        let now = clock()
        for key in keys {
            if let rec = artRows[key], !rec.isPendingRescope,
               rec.userLocked || (rec.source == .online && !rec.isExpired(at: now)),
               !rec.provider.isEmpty, !rec.providerID.isEmpty {
                var origTitle: String?
                if hasOnlineMatchCacheTable,
                   let row = (try? database.query(
                       "SELECT * FROM online_match_cache WHERE title_key = ? AND is_miss = 0 LIMIT 1",
                       [.text(key)]
                   ))?.first,
                   let cached = Self.onlineMatchRecord(from: row),
                   cached.provider == rec.provider, cached.providerID == rec.providerID {
                    origTitle = cached.originalTitle
                }
                return (rec.provider, rec.providerID, rec.matchedTitle, origTitle, rec.matchedYear, rec.contentFacts)
            }
        }
        if hasOnlineMatchCacheTable {
            for key in keys {
                for kind in ["series", "film"] {
                    if let row = (try? database.query(
                        "SELECT * FROM online_match_cache WHERE title_key = ? AND kind = ? LIMIT 1",
                        [.text(key), .text(kind)]
                    ))?.first,
                       let rec = Self.onlineMatchRecord(from: row),
                       !rec.isMiss, !rec.isExpired(at: now),
                       !rec.provider.isEmpty, !rec.providerID.isEmpty {
                        return (rec.provider, rec.providerID, rec.matchedTitle.isEmpty ? nil : rec.matchedTitle, rec.originalTitle, rec.matchedYear, rec.contentFacts)
                    }
                }
            }
        }
        return nil
    }

    public var onlineMatchCacheCount: Int {
        lock.lock(); defer { lock.unlock() }
        guard hasOnlineMatchCacheTable else { return 0 }
        return Int((try? database.scalarInt("SELECT COUNT(*) FROM online_match_cache WHERE kind != ?", [.text(Self.tmdbConfigCacheKind)])) ?? 0)
    }

    // MARK: Idempotent 0.6.1 migration (D4.3, D6.1-D6.4)

    public struct Migration061Summary: Equatable, Sendable {
        public var healedEpisodes = 0
        public var migratedLockedEpisodeKeys = 0
        public var copiedLockedArtwork = 0
    }

    /// Additive, idempotent migration for databases written by Flayer 0.6.1 (D4.3, D6.1-D6.4):
    /// - D6.1 / D4.3: heals `episode IS NULL` on name-sourced `media_identity` rows (updating episode/episode_end/season
    ///   only; never alters a user-locked key or its `artwork` row, e.g. `晴空物話|2009`).
    /// - D6.2: when a name-sourced row points at a user-locked `artwork` row keyed by an episode title (e.g. `零点的回响`
    ///   locked to TV `时轨之门 0`) and the 0.6.2 parser yields a different key, copies the locked `artwork` row to the new
    ///   key via `INSERT OR IGNORE` (never overwriting an existing row), re-points `media_identity` to the new key, and
    ///   keeps the old `artwork` row intact so 0.6.1 still finds it after a downgrade.
    /// - D6.4: never modifies `media_placement`.
    /// - History off: writes nothing and returns an empty summary.
    @discardableResult
    public func migrate061Identities(persistHistory: Bool = true, ifFrameToken token: Int? = nil) -> Migration061Summary {
        var summary = Migration061Summary()
        guard persistHistory else { return summary }
        lock.lock(); defer { lock.unlock() }
        guard frameWorkEnabled && (token == nil || token == frameWorkEpoch) else { return summary }
        guard database.tableExists("media"), database.tableExists("media_identity"), database.tableExists("artwork") else {
            return summary
        }
        guard let rows = try? database.query("""
            SELECT m.id AS media_id, m.path AS path, i.series_key AS series_key,
                   i.season AS season, i.episode AS episode, i.episode_end AS episode_end,
                   i.kind AS kind, i.source AS source
            FROM media m
            JOIN media_identity i ON i.media_id = m.id
            WHERE i.source = 'name'
            """) else {
            return summary
        }
        guard !rows.isEmpty else { return summary }

        let oldKeys = Array(Set(rows.compactMap { $0["series_key"]?.stringValue }.filter { !$0.isEmpty }))
        let artworkByKey = rawRecordsLocked(oldKeys)

        let committed: Void? = try? fileTransaction { journal in
            for row in rows {
                guard let mediaID = row["media_id"]?.intValue,
                      let path = row["path"]?.stringValue, !path.isEmpty,
                      let oldKey = row["series_key"]?.stringValue, !oldKey.isEmpty else {
                    continue
                }
                let storedSeason: Int? = row["season"].flatMap { if case .null = $0 { return nil }; return $0.intValue.map(Int.init) }
                let storedEpisode: Int? = row["episode"].flatMap { if case .null = $0 { return nil }; return $0.intValue.map(Int.init) }
                let storedEpisodeEnd: Int? = row["episode_end"].flatMap { if case .null = $0 { return nil }; return $0.intValue.map(Int.init) }

                let parsed = MediaTitleParser.parse(url: MediaLibrary.url(fromStored: path))
                let newKey = parsed.titleKey
                guard !newKey.isEmpty else { continue }

                // D6.2: user-locked row keyed by an episode title (or whose locked matched_title normalizes to the new key).
                if oldKey != newKey, let lockedRaw = artworkByKey[oldKey], lockedRaw.isEffectivelyLocked {
                    let locked = lockedRaw.record
                    let oldBase = SeriesFilmRules.baseKey(of: oldKey)
                    let newBase = SeriesFilmRules.baseKey(of: newKey)
                    let epKey = parsed.episodeTitle.map { MediaTitleParser.titleKey(title: $0, year: nil) } ?? ""
                    let matchesEpisodeTitle = !epKey.isEmpty && (oldKey == epKey || oldBase == epKey)
                    let matchedNorm = locked.matchedTitle.map { MediaTitleParser.titleKey(title: $0, year: nil) } ?? ""
                    let matchesLockedTitle = !matchedNorm.isEmpty && (matchedNorm == newBase || matchedNorm == newKey)

                    if matchesEpisodeTitle || matchesLockedTitle {
                        let copyOutcome = try copyLockedArtworkRow(from: locked, toKey: newKey, rawRescopedTo: nil, journal: &journal)
                        guard copyOutcome != .skipped else { continue }
                        if copyOutcome == .copied { summary.copiedLockedArtwork += 1 }
                        let effectiveSeason = parsed.season ?? storedSeason
                        let effectiveEpisode = parsed.episode ?? storedEpisode
                        let effectiveEpisodeEnd = parsed.episodeEnd ?? storedEpisodeEnd
                        try database.run("""
                            UPDATE media_identity
                            SET title = ?, alt_title = ?, year = ?, season = ?, season_end = ?,
                                episode = ?, episode_end = ?, kind = ?, guess = ?, series_key = ?
                            WHERE media_id = ?
                            """, [
                                .text(parsed.title),
                                .text(parsed.alternateTitle ?? ""),
                                Self.optional(parsed.year),
                                Self.optional(effectiveSeason),
                                Self.optional(parsed.seasonEnd),
                                Self.optional(effectiveEpisode),
                                Self.optional(effectiveEpisodeEnd),
                                .text(parsed.kind.rawValue),
                                .text(parsed.kindGuess.rawValue),
                                .text(newKey),
                                .integer(mediaID),
                            ])
                        summary.migratedLockedEpisodeKeys += 1
                        continue
                    }
                }

                // D4.3 & D6.1 & S10: heal missing episode number without changing series_key, locked artwork,
                // or a non-unknown stored kind (matches HomeModel in-memory heal).
                if storedEpisode == nil, let parsedEpisode = parsed.episode {
                    let effectiveSeason = storedSeason ?? parsed.season
                    let effectiveEpisodeEnd = storedEpisodeEnd ?? parsed.episodeEnd
                    let storedKindRaw = row["kind"]?.stringValue ?? MediaTitleKind.unknown.rawValue
                    let effectiveKind: String = (storedKindRaw == MediaTitleKind.unknown.rawValue)
                        ? parsed.kind.rawValue
                        : storedKindRaw
                    try database.run("""
                        UPDATE media_identity
                        SET season = ?, episode = ?, episode_end = ?, kind = ?
                        WHERE media_id = ?
                        """, [
                            Self.optional(effectiveSeason),
                            Self.optional(parsedEpisode),
                            Self.optional(effectiveEpisodeEnd),
                            .text(effectiveKind),
                            .integer(mediaID),
                        ])
                    summary.healedEpisodes += 1
                }
            }
        }
        return committed != nil ? summary : Migration061Summary()
    }

    private struct ArtworkFileJournal {
        var onCommit: [(ArtworkRecord, String)] = []
        var onRollback: [URL] = []
    }

    private func fileTransaction<T>(_ body: (inout ArtworkFileJournal) throws -> T) throws -> T {
        var journal = ArtworkFileJournal()
        do {
            let value = try database.transaction { try body(&journal) }
            for (record, keep) in journal.onCommit { removeFile(of: record, except: keep) }
            return value
        } catch {
            for file in journal.onRollback { try? fileManager.removeItem(at: file) }
            throw error
        }
    }

    private enum LockedArtworkCopyOutcome {
        case copied
        case alreadyLocked
        case skipped
    }

    /// Copies a user-locked `artwork` row to `newKey` (B1, N6):
    /// - If `newKey` already holds a `user_locked == 1` row, skips without copying any file (returns `.alreadyLocked`).
    /// - If `newKey` holds an unlocked row (automatic/generated/miss), replaces it so the hand choice always wins.
    /// - Duplicates any backing image file only when writing, removes the copied file on any failure or 0-row change,
    ///   and cleans up the replaced unlocked row's file after commit.
    private func copyLockedArtworkRow(from record: ArtworkRecord, toKey newKey: String, rawRescopedTo: String? = nil, journal: inout ArtworkFileJournal) throws -> LockedArtworkCopyOutcome {
        let existingRaw = rawRecordsLocked([newKey])[newKey]
        if let existingRaw, existingRaw.isEffectivelyLocked {
            return .alreadyLocked
        }
        var copiedFileName = record.fileName
        var newlyCopiedURL: URL?
        if !record.fileName.isEmpty {
            guard let sourceURL = fileURL(for: record), fileManager.fileExists(atPath: sourceURL.path) else { return .skipped }
            let folder = record.source == .user ? directories.userImages : directories.cache
            let ext = sourceURL.pathExtension.isEmpty ? "jpg" : sourceURL.pathExtension
            let digest = SHA256.hash(data: Data(newKey.utf8)).prefix(10).map { String(format: "%02x", $0) }.joined()
            let candidateName = digest + "-" + UUID().uuidString + "." + ext
            let destURL = folder.appendingPathComponent(candidateName)
            try fileManager.createDirectory(at: folder, withIntermediateDirectories: true)
            try fileManager.copyItem(at: sourceURL, to: destURL)
            copiedFileName = candidateName
            newlyCopiedURL = destURL
        }
        var columns = ["title_key", "source", "provider", "provider_id", "file", "file_size", "width", "height",
                       "source_stamp", "fetched_at", "expires_at", "attempts", "user_locked", "last_used_at"]
        var values: [SQLiteValue] = [
            .text(newKey), .text(record.source.rawValue), .text(record.provider), .text(record.providerID),
            .text(copiedFileName), .integer(record.fileSize), .integer(Int64(record.width)), .integer(Int64(record.height)),
            .text(record.sourceStamp), .real(record.fetchedAt.timeIntervalSince1970), SQLiteValue.date(record.expiresAt),
            .integer(Int64(record.attempts)), .integer(1), .real(record.lastUsedAt.timeIntervalSince1970)
        ]
        if hasContentColumns {
            let factCols = record.contentFacts?.columnValues
            columns.append(contentsOf: ["content_media", "content_genres"])
            values.append(factCols.map { .text($0.media) } ?? .null)
            values.append(factCols.map { .text($0.genres) } ?? .null)
        }
        if hasMatchedTitleColumns {
            columns.append(contentsOf: ["matched_title", "matched_year"])
            values.append(Self.nonEmpty(record.matchedTitle).map(SQLiteValue.text) ?? .null)
            values.append(Self.optional(record.matchedYear))
        }
        if hasRescopedColumn {
            columns.append("rescoped_to")
            values.append(rawRescopedTo.map(SQLiteValue.text) ?? .null)
        }
        let colList = columns.joined(separator: ", ")
        let placeholders = Array(repeating: "?", count: columns.count).joined(separator: ", ")
        do {
            if let existingRaw, !existingRaw.isEffectivelyLocked {
                try database.run("DELETE FROM artwork WHERE title_key = ?", [.text(newKey)])
            }
            try database.run("INSERT OR IGNORE INTO artwork (\(colList)) VALUES (\(placeholders))", values)
            let changed = (try? database.scalarInt("SELECT changes()")) ?? 0
            if changed <= 0 {
                if let newlyCopiedURL { try? fileManager.removeItem(at: newlyCopiedURL) }
                return rawRecordsLocked([newKey])[newKey]?.isEffectivelyLocked == true ? .alreadyLocked : .skipped
            }
            if let existingRaw {
                journal.onCommit.append((existingRaw.record, copiedFileName))
            }
            if let newlyCopiedURL { journal.onRollback.append(newlyCopiedURL) }
            return .copied
        } catch {
            if let newlyCopiedURL { try? fileManager.removeItem(at: newlyCopiedURL) }
            throw error
        }
    }

    // MARK: Library rows in a folder (read-only)

    /// The stored library files that lie directly in one of `folders` (not deeper), for the automatic folder-season pass
    /// (070-decision §2: the pass sees the unit's unplayed files too, not only the played rows Home reads). One read-only
    /// `SELECT path FROM media` per folder: a prefix `LIKE` with escaping (as `MediaLibrary.clearHistory` does), then the
    /// prefix is checked again exactly and deeper paths are rejected here, because `LIKE` ignores ASCII case and matches
    /// every depth. Nothing is written.
    public func libraryMediaURLs(inParentFolders folders: [URL], limitPerFolder: Int = 2000) -> [URL] {
        var prefixes: [String] = []
        var seen = Set<String>()
        for folder in folders {
            var prefix = folder.isFileURL ? folder.standardizedFileURL.path : folder.absoluteString
            guard !prefix.isEmpty else { continue }
            if !prefix.hasSuffix("/") { prefix += "/" }
            if seen.insert(prefix).inserted { prefixes.append(prefix) }
        }
        guard !prefixes.isEmpty else { return [] }
        lock.lock(); defer { lock.unlock() }
        var result: [URL] = []
        var known = Set<String>()
        for prefix in prefixes {
            let pattern = prefix.replacingOccurrences(of: "\\", with: "\\\\")
                .replacingOccurrences(of: "%", with: "\\%")
                .replacingOccurrences(of: "_", with: "\\_") + "%"
            guard let rows = try? database.query("SELECT path FROM media WHERE path LIKE ? ESCAPE '\\' LIMIT ?",
                                                 [.text(pattern), .integer(Int64(max(1, limitPerFolder)))]) else { continue }
            for row in rows {
                guard let path = row["path"]?.stringValue, path.hasPrefix(prefix) else { continue }
                let rest = path.dropFirst(prefix.count)
                guard !rest.isEmpty, !rest.contains("/"), known.insert(path).inserted else { continue }
                result.append(MediaLibrary.url(fromStored: path))
            }
        }
        return result
    }

    // MARK: Series unit decisions & 0.7.0 scope migration (070-decision §§1, 3)

    public func unitDecision(anchorKey: String, season: Int) -> SeriesUnitDecision? {
        guard !anchorKey.isEmpty, season >= 1 else { return nil }
        lock.lock(); defer { lock.unlock() }
        return unitDecisionLocked(anchorKey: anchorKey, season: season)
    }

    private func unitDecisionLocked(anchorKey: String, season: Int) -> SeriesUnitDecision? {
        guard hasUnitDecisionTable,
              let row = (try? database.query("""
                  SELECT anchor_key, season, decision, provider, provider_id, media,
                         matched_title, matched_year, user_locked, decided_at
                  FROM series_unit_decision
                  WHERE anchor_key = ? AND season = ? LIMIT 1
                  """, [.text(anchorKey), .integer(Int64(season))]))?.first else {
            return nil
        }
        return Self.unitDecision(from: row)
    }

    public func unitDecisions(forAnchorKey anchorKey: String) -> [SeriesUnitDecision] {
        guard !anchorKey.isEmpty else { return [] }
        return unitDecisions(forAnchorKeys: [anchorKey])
    }

    public func unitDecisions(forAnchorKeys keys: [String]) -> [SeriesUnitDecision] {
        let nonEmpty = Array(Set(keys.filter { !$0.isEmpty }))
        guard !nonEmpty.isEmpty else { return [] }
        lock.lock(); defer { lock.unlock() }
        guard hasUnitDecisionTable else { return [] }
        var result: [SeriesUnitDecision] = []
        var remaining = nonEmpty[...]
        while !remaining.isEmpty {
            let chunk = Array(remaining.prefix(500))
            remaining = remaining.dropFirst(chunk.count)
            let marks = Array(repeating: "?", count: chunk.count).joined(separator: ",")
            guard let rows = try? database.query("""
                SELECT anchor_key, season, decision, provider, provider_id, media,
                       matched_title, matched_year, user_locked, decided_at
                FROM series_unit_decision
                WHERE anchor_key IN (\(marks))
                ORDER BY anchor_key ASC, season ASC
                """, chunk.map { .text($0) }) else { continue }
            for row in rows {
                if let decision = Self.unitDecision(from: row) { result.append(decision) }
            }
        }
        return result
    }

    public func allUnitDecisions() -> [SeriesUnitDecision] {
        lock.lock(); defer { lock.unlock() }
        guard hasUnitDecisionTable,
              let rows = try? database.query("""
                  SELECT anchor_key, season, decision, provider, provider_id, media,
                         matched_title, matched_year, user_locked, decided_at
                  FROM series_unit_decision
                  ORDER BY anchor_key ASC, season ASC
                  """) else { return [] }
        return rows.compactMap(Self.unitDecision(from:))
    }

    public var unitDecisionCount: Int {
        lock.lock(); defer { lock.unlock() }
        guard hasUnitDecisionTable else { return 0 }
        return Int((try? database.scalarInt("SELECT COUNT(*) FROM series_unit_decision")) ?? 0)
    }

    /// Writes a per-(anchor_key, season) decision. Refuses writes when `persistHistory == false`, when `ifGeneration` is stale,
    /// or when an unlocked write tries to overwrite an existing user-locked decision.
    @discardableResult
    public func saveUnitDecision(_ decision: SeriesUnitDecision, persistHistory: Bool = true,
                                 ifGeneration expected: Int? = nil) throws -> SeriesUnitDecision {
        guard persistHistory else { throw ArtworkStoreError.historyOff }
        guard SeriesUnitScope(anchorKey: decision.anchorKey, season: decision.season) != nil else {
            throw ArtworkStoreError.unsupported
        }
        lock.lock(); defer { lock.unlock() }
        guard hasUnitDecisionTable else { throw ArtworkStoreError.notMigrated }
        if let expected, expected != clears.value { throw ArtworkStoreError.cleared }
        if let existing = unitDecisionLocked(anchorKey: decision.anchorKey, season: decision.season),
           existing.userLocked, !decision.userLocked {
            throw ArtworkStoreError.locked
        }
        var stored = decision
        stored.provider = Self.nonEmpty(decision.provider)
        stored.providerID = Self.nonEmpty(decision.providerID)
        stored.matchedTitle = Self.nonEmpty(decision.matchedTitle)
        if stored.decidedAt.timeIntervalSince1970 <= 0 { stored.decidedAt = clock() }
        try upsertUnitDecisionLocked(stored)
        return stored
    }

    private func upsertUnitDecisionLocked(_ record: SeriesUnitDecision) throws {
        try database.run("""
            INSERT INTO series_unit_decision (
                anchor_key, season, decision, provider, provider_id, media,
                matched_title, matched_year, user_locked, decided_at
            ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
            ON CONFLICT(anchor_key, season) DO UPDATE SET
                decision=excluded.decision,
                provider=excluded.provider,
                provider_id=excluded.provider_id,
                media=excluded.media,
                matched_title=excluded.matched_title,
                matched_year=excluded.matched_year,
                user_locked=excluded.user_locked,
                decided_at=excluded.decided_at
            """, [
                .text(record.anchorKey),
                .integer(Int64(record.season)),
                .text(record.decision.rawValue),
                record.provider.map(SQLiteValue.text) ?? .null,
                record.providerID.map(SQLiteValue.text) ?? .null,
                record.media.map { .text($0.rawValue) } ?? .null,
                record.matchedTitle.map(SQLiteValue.text) ?? .null,
                Self.optional(record.matchedYear),
                .integer(record.userLocked ? 1 : 0),
                .real(record.decidedAt.timeIntervalSince1970)
            ])
    }

    /// Deletes a per-(anchor_key, season) decision row. Allowed even while play history is off (deleting stored state
    /// never records new history, matching `removePlacement` and `revertUserChoice`).
    public func removeUnitDecision(anchorKey: String, season: Int) throws {
        guard !anchorKey.isEmpty, season >= 1 else { return }
        lock.lock(); defer { lock.unlock() }
        guard hasUnitDecisionTable else { return }
        try database.run("DELETE FROM series_unit_decision WHERE anchor_key = ? AND season = ?",
                         [.text(anchorKey), .integer(Int64(season))])
    }

    /// Atomically locks `scope.unitKey` to an online match (with picture) and writes a locked `split` decision
    /// in one SQLite transaction. On any failure, the transaction rolls back and the new cache file is removed,
    /// leaving prior artwork, image files, and decision rows completely untouched.
    @discardableResult
    public func commitUnitMatch(
        _ image: NormalizedArtwork,
        scope: SeriesUnitScope,
        provider: String,
        providerID: String,
        expiresAt: Date? = nil,
        sourceStamp: String = "on",
        contentFacts: PosterContentFacts? = nil,
        matchedTitle: String? = nil,
        matchedYear: Int? = nil,
        persistHistory: Bool = true,
        ifGeneration expected: Int? = nil, ifFrameToken token: Int? = nil
    ) throws -> (record: ArtworkRecord, decision: SeriesUnitDecision) {
        guard persistHistory else { throw ArtworkStoreError.historyOff }
        guard !provider.isEmpty, !providerID.isEmpty else { throw ArtworkStoreError.unsupported }
        lock.lock(); defer { lock.unlock() }
        guard hasUnitDecisionTable else { throw ArtworkStoreError.notMigrated }
        try validateChoiceLocked(expected, token)
        let key = scope.unitKey
        let existingRaw = rawRecordsLocked([key])[key]
        let name = try write(image, key: key, into: directories.cache)
        let now = clock()
        let normalizedTitle = Self.nonEmpty(matchedTitle)
        let record = ArtworkRecord(
            titleKey: key, source: .online, provider: provider, providerID: providerID, fileName: name,
            fileSize: Int64(image.data.count), width: image.width, height: image.height, sourceStamp: sourceStamp,
            fetchedAt: now, expiresAt: expiresAt, attempts: 0, userLocked: true, lastUsedAt: now,
            contentFacts: contentFacts, matchedTitle: normalizedTitle, matchedYear: matchedYear
        )
        let decision = SeriesUnitDecision(
            anchorKey: scope.anchorKey, season: scope.season, decision: .split,
            provider: Self.nonEmpty(provider), providerID: Self.nonEmpty(providerID),
            media: contentFacts?.media ?? .tv, matchedTitle: normalizedTitle, matchedYear: matchedYear,
            userLocked: true, decidedAt: now
        )
        do {
            try database.transaction {
                try upsert(record, rawRescopedTo: "")
                try upsertUnitDecisionLocked(decision)
            }
        } catch {
            try? fileManager.removeItem(at: directories.cache.appendingPathComponent(name))
            throw error
        }
        removeFile(of: existingRaw?.record, except: name)
        return (record, decision)
    }

    /// Atomically writes a locked `merge` decision for `scope` and clears any `K#sN` artwork row in one SQLite
    /// transaction. On any failure, both writes roll back and any existing `K#sN` poster file is left untouched.
    @discardableResult
    public func commitUnitMerge(
        scope: SeriesUnitScope,
        persistHistory: Bool = true,
        ifGeneration expected: Int? = nil
    ) throws -> SeriesUnitDecision {
        guard persistHistory else { throw ArtworkStoreError.historyOff }
        lock.lock(); defer { lock.unlock() }
        guard hasUnitDecisionTable else { throw ArtworkStoreError.notMigrated }
        if let expected, expected != clears.value { throw ArtworkStoreError.cleared }
        let key = scope.unitKey
        let existingRaw = rawRecordsLocked([key])[key]
        let decision = SeriesUnitDecision(
            anchorKey: scope.anchorKey, season: scope.season, decision: .merge,
            userLocked: true, decidedAt: clock()
        )
        try database.transaction {
            try upsertUnitDecisionLocked(decision)
            if let existingRaw {
                if existingRaw.rawRescopedTo != nil {
                    try clearToRescopedStubLocked(titleKey: key)
                } else {
                    try database.run("DELETE FROM artwork WHERE title_key = ?", [.text(key)])
                }
            }
        }
        removeFile(of: existingRaw?.record, except: nil)
        return decision
    }

    /// Atomically deletes both the `K#sN` artwork lock/row and any decision row (locked or unlocked) for `scope`.
    /// Allowed with play history off since deleting stored state never records new history.
    public func restoreUnit(scope: SeriesUnitScope) throws {
        lock.lock(); defer { lock.unlock() }
        let key = scope.unitKey
        let existingRaw = rawRecordsLocked([key])[key]
        try database.transaction {
            if existingRaw?.rawRescopedTo != nil {
                try clearToRescopedStubLocked(titleKey: key)
            } else {
                try database.run("DELETE FROM artwork WHERE title_key = ?", [.text(key)])
            }
            if hasUnitDecisionTable {
                try database.run("DELETE FROM series_unit_decision WHERE anchor_key = ? AND season = ?",
                                 [.text(scope.anchorKey), .integer(Int64(scope.season))])
            }
        }
        removeFile(of: existingRaw?.record, except: nil)
    }

    /// Conditionally deletes an unlocked `series_unit_decision` row ONLY if it still has `user_locked = 0` and
    /// `decided_at == expectedDecidedAt`, AND `K#sN` holds no effective user lock or `.user` image in `artwork`.
    /// Removes an unlocked `K#sN` artwork row in the same transaction only when the conditional delete removed the row.
    @discardableResult
    public func removeUnlockedUnitDecisionIfUnchanged(
        anchorKey: String,
        season: Int,
        expectedDecidedAt: Date
    ) throws -> Bool {
        guard let scope = SeriesUnitScope(anchorKey: anchorKey, season: season) else { return false }
        lock.lock(); defer { lock.unlock() }
        guard hasUnitDecisionTable else { return false }
        let key = scope.unitKey
        let existingArt = rawRecordsLocked([key])[key]
        if let existingArt, existingArt.isEffectivelyLocked || existingArt.record.source == .user {
            return false
        }
        let deleted = try database.transaction { () -> Bool in
            try database.run("""
                DELETE FROM series_unit_decision
                WHERE anchor_key = ? AND season = ? AND user_locked = 0 AND decided_at = ?
                """, [.text(anchorKey), .integer(Int64(season)), .real(expectedDecidedAt.timeIntervalSince1970)])
            guard ((try? database.scalarInt("SELECT changes()")) ?? 0) > 0 else { return false }
            if let existingArt, !existingArt.isClearedStub,
               !existingArt.isEffectivelyLocked, existingArt.record.source != .user {
                if existingArt.rawRescopedTo != nil {
                    try clearToRescopedStubLocked(titleKey: key)
                } else {
                    try database.run("DELETE FROM artwork WHERE title_key = ?", [.text(key)])
                }
            }
            return true
        }
        if deleted, let existingArt, !existingArt.isClearedStub,
           !existingArt.isEffectivelyLocked, existingArt.record.source != .user {
            removeFile(of: existingArt.record, except: nil)
        }
        return deleted
    }

    /// Local-only, idempotent 0.7.0 scope migration for existing shared-key locks (070-decision §3, F2):
    /// Re-scopes a legacy locked `artwork` row (`user_locked = 1, rescoped_to IS NULL`) on key `K` to `K#sN`
    /// ONLY when all exact local evidence holds (no network requests):
    /// - `K` has ≥ 2 distinct units (`season >= 1`), including unit 1;
    /// - `matched_year` is strictly later than `K`'s year;
    /// - For exactly one unit `N >= 2` (with no existing decision): `matched_title` equals `composite(anchor title, N)`
    ///   or unit `N`'s own alternate title, and unit `N`'s alternate title is non-empty and differs from unit 1's.
    /// Copies the lock to `K#sN` (marked `rescoped_to = ''`, so the copy is never examined itself), writes a locked `split`
    /// decision, sets `artwork.rescoped_to = 'K#sN'` and `source_stamp = 'rescoped:070'` on `K` (K's row stays intact for
    /// 0.6.2 downgrade; any subsequent 0.6.2 upsert overwrites `source_stamp` and turns off pending-rescope), drops
    /// `online_match_cache` rows of `K`, and returns the rescoped scopes.
    ///
    /// Applies cheap SQL filters first (skipping dated keys with `matched_year <= year(K)` and single-season keys when no
    /// unidentified media can supply a second season) and parses paths strictly outside `ArtworkStore.lock`.
    @discardableResult
    public func migrate070Scopes(persistHistory: Bool = true, ifFrameToken token: Int? = nil) -> [SeriesUnitScope] {
        guard persistHistory else { return [] }

        struct Candidate {
            let anchorKey: String
            let keyYear: Int?
            let provider: String
            let providerID: String
            let matchedTitle: String
            let matchedTitleKey: String
            let matchedYear: Int
        }
        struct IdentityStats {
            let distinctSeasons: Int
            let nullSeasons: Int
            let minSeason: Int?
            let minYear: Int?
            let distinctYears: Int
            let nullYears: Int
        }
        struct RawIdentityRow {
            let path: String
            let title: String?
            let altTitle: String?
            let year: Int?
            let season: Int?
        }

        // Step 1 (short lock): cheap SQL candidate scan.
        let initialRows: [[String: SQLiteValue]]
        let parseHook: (@Sendable () -> Void)?
        lock.lock()
        let ready = frameWorkEnabled && (token == nil || token == frameWorkEpoch) && hasRescopedColumn && hasUnitDecisionTable && hasMatchedTitleColumns
            && database.tableExists("media") && database.tableExists("media_identity") && database.tableExists("artwork")
        if ready, let rows = try? database.query("""
            SELECT * FROM artwork
            WHERE user_locked = 1
              AND source = 'online'
              AND rescoped_to IS NULL
              AND matched_title IS NOT NULL
              AND matched_title != ''
              AND matched_year IS NOT NULL
            """) {
            initialRows = rows
        } else {
            initialRows = []
        }
        parseHook = _migrate070ParseHook
        lock.unlock()
        guard !initialRows.isEmpty else { return [] }

        // Step 2 (unlocked, 0 parses): cheap per-row validation & dated-key year filter.
        var candidates: [Candidate] = []
        candidates.reserveCapacity(initialRows.count)
        for artRow in initialRows {
            guard let raw = Self.rawEntry(from: artRow),
                  raw.isEffectivelyLocked,
                  raw.rawRescopedTo == nil else { continue }
            let anchorKey = raw.record.titleKey
            guard !anchorKey.isEmpty,
                  !SeriesUnitScope.isUnitKey(anchorKey),
                  !anchorKey.hasSuffix("#film"),
                  !HomeModelBuilder.isNetworkKey(anchorKey),
                  let matchedTitle = Self.nonEmpty(raw.record.matchedTitle),
                  let matchedYear = raw.record.matchedYear else { continue }
            let keyYear = SeriesUnitScope.year(ofKey: anchorKey)
            if let keyYear, matchedYear <= keyYear { continue }
            let matchedTitleKey = MediaTitleParser.titleKey(title: matchedTitle, year: nil)
            guard !matchedTitleKey.isEmpty else { continue }
            candidates.append(Candidate(
                anchorKey: anchorKey,
                keyYear: keyYear,
                provider: raw.record.provider,
                providerID: raw.record.providerID,
                matchedTitle: matchedTitle,
                matchedTitleKey: matchedTitleKey,
                matchedYear: matchedYear
            ))
        }
        guard !candidates.isEmpty else { return [] }

        // Step 3 (short lock): SQL GROUP BY season/year summary per candidate key + check for unidentified media.
        var statsByKey: [String: IdentityStats] = [:]
        var hasUnidentifiedMedia = false
        var step3Failed = false
        lock.lock()
        var remainingKeys = candidates.map(\.anchorKey)[...]
        while !remainingKeys.isEmpty {
            let chunk = Array(remainingKeys.prefix(500))
            remainingKeys = remainingKeys.dropFirst(chunk.count)
            let marks = Array(repeating: "?", count: chunk.count).joined(separator: ",")
            do {
                let rows = try database.query("""
                    SELECT series_key,
                           COUNT(DISTINCT CASE WHEN season >= 1 THEN season END) AS distinct_seasons,
                           SUM(CASE WHEN season IS NULL THEN 1 ELSE 0 END) AS null_seasons,
                           MIN(CASE WHEN season >= 1 THEN season END) AS min_season,
                           MIN(year) AS min_year,
                           COUNT(DISTINCT year) AS distinct_years,
                           SUM(CASE WHEN year IS NULL THEN 1 ELSE 0 END) AS null_years
                    FROM media_identity
                    WHERE source = 'name' AND series_key IN (\(marks))
                    GROUP BY series_key
                    """, chunk.map { .text($0) })
                for row in rows {
                    guard let key = row["series_key"]?.stringValue, !key.isEmpty else { continue }
                    let minSeason: Int? = row["min_season"].flatMap { if case .null = $0 { return nil }; return $0.intValue.map(Int.init) }
                    let minYear: Int? = row["min_year"].flatMap { if case .null = $0 { return nil }; return $0.intValue.map(Int.init) }
                    statsByKey[key] = IdentityStats(
                        distinctSeasons: Int(row["distinct_seasons"]?.intValue ?? 0),
                        nullSeasons: Int(row["null_seasons"]?.intValue ?? 0),
                        minSeason: minSeason,
                        minYear: minYear,
                        distinctYears: Int(row["distinct_years"]?.intValue ?? 0),
                        nullYears: Int(row["null_years"]?.intValue ?? 0)
                    )
                }
            } catch {
                step3Failed = true
                break
            }
        }
        if !step3Failed {
            do {
                let unidentCheck = try database.query("""
                    SELECT 1 FROM media m
                    LEFT JOIN media_identity i ON i.media_id = m.id
                    WHERE i.media_id IS NULL
                    LIMIT 1
                    """)
                hasUnidentifiedMedia = !unidentCheck.isEmpty
            } catch {
                step3Failed = true
            }
        }
        lock.unlock()
        guard !step3Failed else { return [] }

        // Step 4 (unlocked, 0 parses): eliminate candidates that cannot qualify based on SQL GROUP BY stats.
        let qualifying: [Candidate] = candidates.filter { c in
            let stats = statsByKey[c.anchorKey]
            // For an undated key K, any unidentified row with `parsed.titleKey == K` has `parsed.year == nil`,
            // so `rowYears` can only come from `media_identity` rows (either stored `year` or `parsed.year` when `year IS NULL`).
            if c.keyYear == nil {
                guard let stats else { return false }
                if stats.distinctYears > 1 { return false }
                if stats.distinctYears == 1, let rowYear = stats.minYear, c.matchedYear <= rowYear { return false }
                if stats.distinctYears == 0 && stats.nullYears == 0 { return false }
            }
            if !hasUnidentifiedMedia {
                guard let stats else { return false }
                if stats.nullSeasons == 0 && (stats.distinctSeasons < 2 || stats.minSeason != 1) {
                    return false
                }
            }
            return true
        }
        guard !qualifying.isEmpty else { return [] }

        // Step 5 (short lock to fetch paths, unlocked parsing): unidentified rows only when at least one candidate qualifies.
        var unidentifiedByKey: [String: [ParsedMediaTitle]] = [:]
        if hasUnidentifiedMedia {
            let unidentPaths: [String]
            var unidentFailed = false
            lock.lock()
            do {
                let rows = try database.query("""
                    SELECT m.path AS path FROM media m
                    LEFT JOIN media_identity i ON i.media_id = m.id
                    WHERE i.media_id IS NULL
                    """)
                unidentPaths = rows.compactMap { row in
                    guard let path = row["path"]?.stringValue, !path.isEmpty else { return nil }
                    return path
                }
            } catch {
                unidentPaths = []
                unidentFailed = true
            }
            lock.unlock()
            guard !unidentFailed else { return [] }

            let qualifyingKeys = Set(qualifying.map(\.anchorKey))
            for path in unidentPaths {
                parseHook?()
                let parsed = MediaTitleParser.parse(url: MediaLibrary.url(fromStored: path))
                let key = parsed.titleKey
                if qualifyingKeys.contains(key) {
                    unidentifiedByKey[key, default: []].append(parsed)
                }
            }
        }

        struct SeasonEvidence {
            var altKeys: Set<String> = []
        }

        // N1: confirm under the commit lock that the row is still the exact one Step 1 evaluated.
        func matchesStep1(_ currentRaw: RawArtworkEntry, _ candidate: Candidate) -> Bool {
            currentRaw.isEffectivelyLocked
                && currentRaw.rawRescopedTo == nil
                && currentRaw.record.provider == candidate.provider
                && currentRaw.record.providerID == candidate.providerID
                && Self.nonEmpty(currentRaw.record.matchedTitle) == candidate.matchedTitle
                && currentRaw.record.matchedYear == candidate.matchedYear
        }

        // R3/S7: record "examined, stays tile-wide" (`rescoped_to = ''`) once full evaluation completed with no error,
        // so later launches never re-parse non-qualifying rows or unidentified media for them.
        func markExaminedStaysTileWide(_ candidate: Candidate) {
            lock.lock(); defer { lock.unlock() }
            guard frameWorkEnabled && (token == nil || token == frameWorkEpoch),
                  let currentRaw = rawRecordsLocked([candidate.anchorKey])[candidate.anchorKey],
                  matchesStep1(currentRaw, candidate) else { return }
            _ = try? database.run(
                "UPDATE artwork SET rescoped_to = '' WHERE title_key = ? AND rescoped_to IS NULL",
                [.text(candidate.anchorKey)]
            )
        }

        var migrated: [SeriesUnitScope] = []
        for candidate in qualifying {
            let anchorKey = candidate.anchorKey

            // Per-candidate short lock to fetch its identity rows.
            let rawRows: [RawIdentityRow]
            var rowsFailed = false
            lock.lock()
            do {
                let rows = try database.query("""
                    SELECT m.path AS path, i.title AS title, i.alt_title AS alt_title,
                           i.year AS year, i.season AS season
                    FROM media m
                    JOIN media_identity i ON i.media_id = m.id
                    WHERE i.series_key = ? AND i.source = 'name'
                    """, [.text(anchorKey)])
                rawRows = rows.compactMap { row -> RawIdentityRow? in
                    guard let path = row["path"]?.stringValue, !path.isEmpty else { return nil }
                    let storedSeason: Int? = row["season"].flatMap { if case .null = $0 { return nil }; return $0.intValue.map(Int.init) }
                    let storedYear: Int? = row["year"].flatMap { if case .null = $0 { return nil }; return $0.intValue.map(Int.init) }
                    return RawIdentityRow(
                        path: path,
                        title: Self.nonEmpty(row["title"]?.stringValue),
                        altTitle: Self.nonEmpty(row["alt_title"]?.stringValue),
                        year: storedYear,
                        season: storedSeason
                    )
                }
            } catch {
                rawRows = []
                rowsFailed = true
            }
            lock.unlock()
            guard !rowsFailed else { continue }

            // Parse strictly outside `lock`.
            var unitsBySeason: [Int: SeasonEvidence] = [:]
            var anchorTitles = Set<String>()
            var rowYears = Set<Int>()
            for row in rawRows {
                parseHook?()
                let parsed = MediaTitleParser.parse(url: MediaLibrary.url(fromStored: row.path))
                if let t = row.title { anchorTitles.insert(t) }
                if let t = Self.nonEmpty(parsed.title) { anchorTitles.insert(t) }
                if let y = row.year ?? parsed.year { rowYears.insert(y) }
                guard let season = row.season ?? parsed.season, season >= 1 else { continue }
                var ev = unitsBySeason[season] ?? SeasonEvidence()
                if let alt = row.altTitle ?? Self.nonEmpty(parsed.alternateTitle) {
                    let altKey = MediaTitleParser.titleKey(title: alt, year: nil)
                    if !altKey.isEmpty { ev.altKeys.insert(altKey) }
                }
                unitsBySeason[season] = ev
            }
            if let extras = unidentifiedByKey[anchorKey] {
                for parsed in extras {
                    if let t = Self.nonEmpty(parsed.title) { anchorTitles.insert(t) }
                    if let y = parsed.year { rowYears.insert(y) }
                    guard let season = parsed.season, season >= 1 else { continue }
                    var ev = unitsBySeason[season] ?? SeasonEvidence()
                    if let alt = Self.nonEmpty(parsed.alternateTitle) {
                        let altKey = MediaTitleParser.titleKey(title: alt, year: nil)
                        if !altKey.isEmpty { ev.altKeys.insert(altKey) }
                    }
                    unitsBySeason[season] = ev
                }
            }

            // Require ≥ 2 distinct units (including unit 1) and matched_year > K's year.
            guard unitsBySeason.count >= 2, let unit1 = unitsBySeason[1] else {
                markExaminedStaysTileWide(candidate)
                continue
            }
            let anchorYear = candidate.keyYear ?? (rowYears.count == 1 ? rowYears.first : nil)
            guard let anchorYear, candidate.matchedYear > anchorYear else {
                markExaminedStaysTileWide(candidate)
                continue
            }

            var matchingSeasons: [Int] = []
            for (season, ev) in unitsBySeason where season >= 2 {
                // Unit N's alternate title must be present and differ from unit 1's (rejects C4 same-work folds).
                guard !ev.altKeys.isEmpty, ev.altKeys.isDisjoint(with: unit1.altKeys) else { continue }
                let matchesComposite = anchorTitles.contains { anchor in
                    MediaTitleParser.titleKey(title: "\(anchor) \(season)", year: nil) == candidate.matchedTitleKey
                }
                let matchesUnitAlt = ev.altKeys.contains(candidate.matchedTitleKey)
                if matchesComposite || matchesUnitAlt {
                    matchingSeasons.append(season)
                }
            }
            guard matchingSeasons.count == 1,
                  let targetSeason = matchingSeasons.first,
                  let scope = SeriesUnitScope(anchorKey: anchorKey, season: targetSeason) else {
                markExaminedStaysTileWide(candidate)
                continue
            }

            // Per-candidate commit under short lock: re-verify current DB state matches Step 1 before writing (N1).
            var didMigrate = false
            lock.lock()
            if frameWorkEnabled && (token == nil || token == frameWorkEpoch),
               let currentRaw = rawRecordsLocked([anchorKey])[anchorKey],
               matchesStep1(currentRaw, candidate) {
                if unitDecisionLocked(anchorKey: anchorKey, season: targetSeason) == nil,
                   rawRecordsLocked([scope.unitKey])[scope.unitKey]?.isEffectivelyLocked != true {
                    let decision = SeriesUnitDecision(
                        anchorKey: anchorKey,
                        season: targetSeason,
                        decision: .split,
                        provider: Self.nonEmpty(currentRaw.record.provider),
                        providerID: Self.nonEmpty(currentRaw.record.providerID),
                        media: currentRaw.record.contentFacts?.media ?? .tv,
                        matchedTitle: candidate.matchedTitle,
                        matchedYear: candidate.matchedYear,
                        userLocked: true,
                        decidedAt: clock()
                    )
                    let written: Bool? = try? fileTransaction { journal in
                        let copyOutcome = try copyLockedArtworkRow(from: currentRaw.record, toKey: scope.unitKey, rawRescopedTo: "", journal: &journal)
                        guard copyOutcome == .copied else { return false }
                        try upsertUnitDecisionLocked(decision)
                        try database.run("UPDATE artwork SET rescoped_to = ?, source_stamp = ? WHERE title_key = ?",
                                         [.text(scope.unitKey), .text(Self.pendingRescopeStamp), .text(anchorKey)])
                        if hasOnlineMatchCacheTable {
                            try database.run("DELETE FROM online_match_cache WHERE title_key = ?", [.text(anchorKey)])
                        }
                        return true
                    }
                    if written == true {
                        didMigrate = true
                    }
                }
            }
            lock.unlock()
            if didMigrate { migrated.append(scope) }
        }
        return migrated
    }

    private static func unitDecision(from row: [String: SQLiteValue]) -> SeriesUnitDecision? {
        guard let anchorKey = row["anchor_key"]?.stringValue, !anchorKey.isEmpty,
              let seasonVal = row["season"]?.intValue, seasonVal >= 1,
              let rawDecision = row["decision"]?.stringValue,
              let kind = SeriesUnitDecisionKind(rawValue: rawDecision) else { return nil }
        let matchedYear: Int? = row["matched_year"].flatMap { value in
            if case .null = value { return nil }
            return value.intValue.map(Int.init)
        }
        return SeriesUnitDecision(
            anchorKey: anchorKey,
            season: Int(seasonVal),
            decision: kind,
            provider: Self.nonEmpty(row["provider"]?.stringValue),
            providerID: Self.nonEmpty(row["provider_id"]?.stringValue),
            media: Self.nonEmpty(row["media"]?.stringValue).flatMap(TMDBMediaType.init(rawValue:)),
            matchedTitle: Self.nonEmpty(row["matched_title"]?.stringValue),
            matchedYear: matchedYear,
            userLocked: (row["user_locked"]?.intValue ?? 0) != 0,
            decidedAt: Date(timeIntervalSince1970: row["decided_at"]?.doubleValue ?? 0)
        )
    }

    private static func onlineMatchRecord(from row: [String: SQLiteValue]) -> OnlineMatchCacheRecord? {
        guard let titleKey = row["title_key"]?.stringValue,
              let kind = row["kind"]?.stringValue else { return nil }
        let matchedYear: Int? = row["matched_year"].flatMap { value in
            if case .null = value { return nil }
            return value.intValue.map(Int.init)
        }
        return OnlineMatchCacheRecord(
            titleKey: titleKey,
            kind: kind,
            provider: row["provider"]?.stringValue ?? "",
            providerID: row["provider_id"]?.stringValue ?? "",
            matchedTitle: row["matched_title"]?.stringValue ?? "",
            matchedYear: matchedYear,
            originalTitle: Self.nonEmpty(row["original_title"]?.stringValue),
            contentFacts: PosterContentFacts.fromColumns(media: row["content_media"]?.stringValue, genres: row["content_genres"]?.stringValue),
            posterPath: Self.nonEmpty(row["poster_path"]?.stringValue),
            backdropPath: Self.nonEmpty(row["backdrop_path"]?.stringValue),
            overview: Self.nonEmpty(row["overview"]?.stringValue),
            originalLanguage: Self.nonEmpty(row["original_language"]?.stringValue),
            unitRole: Self.nonEmpty(row["unit_role"]?.stringValue),
            anchorKey: Self.nonEmpty(row["anchor_key"]?.stringValue),
            isMiss: (row["is_miss"]?.intValue ?? 0) != 0,
            fetchedAt: Date(timeIntervalSince1970: row["fetched_at"]?.doubleValue ?? 0),
            expiresAt: Date(timeIntervalSince1970: row["expires_at"]?.doubleValue ?? 0)
        )
    }

    // MARK: Manual placements

    public func placement(forPath path: String) -> MediaPlacementRecord? {
        guard !path.isEmpty else { return nil }
        return placements(forPaths: [path])[path]
    }

    public func placements(forPaths paths: [String]) -> [String: MediaPlacementRecord] {
        guard !paths.isEmpty else { return [:] }
        lock.lock(); defer { lock.unlock() }
        guard hasPlacementTable else { return [:] }
        var result: [String: MediaPlacementRecord] = [:]
        var remaining = paths[...]
        while !remaining.isEmpty {
            let chunk = Array(remaining.prefix(500))
            remaining = remaining.dropFirst(chunk.count)
            guard let rows = try? Self.placementRows(forPaths: chunk[...], in: database) else { continue }
            for row in rows {
                if let record = Self.placement(from: row) { result[row["requested_path"]?.stringValue ?? record.path] = record }
            }
        }
        return result
    }

    static func placementRows(forPaths paths: ArraySlice<String>, in database: SQLiteDatabase) throws -> [[String: SQLiteValue]] {
        let fields = "p.path, p.role, p.series_key, p.tmdb_ref, p.updated_at"
        let sql: String
        if let aliases = CloudDriveAddress.batchAliases(for: paths, table: .placement) {
            sql = """
                \(aliases.cte) SELECT r.lookup AS requested_path, \(fields) FROM requested r
                JOIN media_placement p ON p.path = \(aliases.selectedPath)
                """
        } else {
            let marks = Array(repeating: "?", count: paths.count).joined(separator: ",")
            sql = "SELECT \(fields) FROM media_placement p WHERE p.path IN (\(marks))"
        }
        return try database.query(sql, paths.map(SQLiteValue.text))
    }

    public func placements(forSeriesKeys keys: [String]) -> [MediaPlacementRecord] {
        let nonEmpty = keys.filter { !$0.isEmpty }
        guard !nonEmpty.isEmpty else { return [] }
        lock.lock(); defer { lock.unlock() }
        guard hasPlacementTable else { return [] }
        var result: [MediaPlacementRecord] = []
        var remaining = nonEmpty[...]
        while !remaining.isEmpty {
            let chunk = Array(remaining.prefix(500))
            remaining = remaining.dropFirst(chunk.count)
            let marks = Array(repeating: "?", count: chunk.count).joined(separator: ",")
            guard let rows = try? database.query("SELECT path, role, series_key, tmdb_ref, updated_at FROM media_placement WHERE series_key IN (\(marks))",
                                                 chunk.map { .text($0) }) else { continue }
            for row in rows {
                if let record = Self.placement(from: row) { result.append(record) }
            }
        }
        return result
    }

    public func allPlacements() -> [String: MediaPlacementRecord] {
        lock.lock(); defer { lock.unlock() }
        guard hasPlacementTable,
              let rows = try? database.query("SELECT path, role, series_key, tmdb_ref, updated_at FROM media_placement") else { return [:] }
        var result: [String: MediaPlacementRecord] = [:]
        for row in rows {
            if let record = Self.placement(from: row) { result[record.path] = record }
        }
        return result
    }

    public var placementCount: Int {
        lock.lock(); defer { lock.unlock() }
        guard hasPlacementTable else { return 0 }
        return Int((try? database.scalarInt("SELECT COUNT(*) FROM media_placement")) ?? 0)
    }

    @discardableResult
    public func setPlacement(path: String, role: MediaPlacementRole, seriesKey: String? = nil, tmdbRef: String? = nil,
                             persistHistory: Bool = true) throws -> MediaPlacementRecord {
        guard persistHistory else { throw ArtworkStoreError.historyOff }
        guard !path.isEmpty else { throw ArtworkStoreError.unsupported }
        lock.lock(); defer { lock.unlock() }
        guard hasPlacementTable else { throw ArtworkStoreError.notMigrated }
        return try database.transaction {
            let path = try CloudDriveAddress.existingLibraryPath(for: path, in: database, table: .placement)
            let now = clock()
            let normalizedSeries = Self.nonEmpty(seriesKey)
            let normalizedRef = Self.nonEmpty(tmdbRef)
            let record = MediaPlacementRecord(path: path, role: role, seriesKey: normalizedSeries, tmdbRef: normalizedRef, updatedAt: now)
            try database.run("""
                INSERT INTO media_placement (path, role, series_key, tmdb_ref, updated_at)
                VALUES (?, ?, ?, ?, ?)
                ON CONFLICT(path) DO UPDATE SET role=excluded.role, series_key=excluded.series_key,
                    tmdb_ref=excluded.tmdb_ref, updated_at=excluded.updated_at
                """, [.text(record.path), .text(record.role.rawValue),
                      record.seriesKey.map(SQLiteValue.text) ?? .null,
                      record.tmdbRef.map(SQLiteValue.text) ?? .null,
                      .real(record.updatedAt.timeIntervalSince1970)])
            return record
        }
    }

    public func setPlacements(paths: [String], role: MediaPlacementRole, seriesKey: String? = nil, tmdbRef: String? = nil,
                              preserveExistingTMDBRef: Bool = false, persistHistory: Bool = true,
                              ifGeneration generation: Int? = nil, ifFrameToken epoch: Int? = nil) throws {
        guard persistHistory else { throw ArtworkStoreError.historyOff }
        let valid = paths.filter { !$0.isEmpty }
        guard !valid.isEmpty else { throw ArtworkStoreError.unsupported }
        lock.lock(); defer { lock.unlock() }
        try validateChoiceLocked(generation, epoch)
        guard hasPlacementTable else { throw ArtworkStoreError.notMigrated }
        let now = clock().timeIntervalSince1970
        let normalizedSeries = Self.nonEmpty(seriesKey)
        let explicitRef = Self.nonEmpty(tmdbRef)
        try database.transaction {
            for requested in valid {
                let path = try CloudDriveAddress.existingLibraryPath(for: requested, in: database, table: .placement)
                let effectiveRef: String?
                if explicitRef != nil {
                    effectiveRef = explicitRef
                } else if preserveExistingTMDBRef {
                    let existing = (try? database.query("SELECT tmdb_ref FROM media_placement WHERE path = ? LIMIT 1", [.text(path)]))?.first
                    effectiveRef = Self.nonEmpty(existing?["tmdb_ref"]?.stringValue)
                } else {
                    effectiveRef = nil
                }
                try database.run("""
                    INSERT INTO media_placement (path, role, series_key, tmdb_ref, updated_at)
                    VALUES (?, ?, ?, ?, ?)
                    ON CONFLICT(path) DO UPDATE SET role=excluded.role, series_key=excluded.series_key,
                        tmdb_ref=excluded.tmdb_ref, updated_at=excluded.updated_at
                    """, [.text(path), .text(role.rawValue),
                          normalizedSeries.map(SQLiteValue.text) ?? .null,
                          effectiveRef.map(SQLiteValue.text) ?? .null,
                          .real(now)])
            }
        }
    }

    /// Removes one manual placement row. Always allowed even when play history is off, since deleting
    /// stored state never records new history.
    public func removePlacement(forPath path: String, persistHistory: Bool = true) throws {
        try removePlacements(forPaths: [path], persistHistory: persistHistory)
    }

    /// Removes manual placement rows for `paths`. Always allowed even when play history is off, since deleting
    /// stored state never records new history.
    public func removePlacements(forPaths paths: [String], persistHistory: Bool = true) throws {
        _ = persistHistory
        let valid = paths.filter { !$0.isEmpty }
        guard !valid.isEmpty else { return }
        lock.lock(); defer { lock.unlock() }
        guard hasPlacementTable else { return }
        try database.transaction {
            var remaining = valid[...]
            while !remaining.isEmpty {
                let chunk = Array(remaining.prefix(500))
                remaining = remaining.dropFirst(chunk.count)
                let marks = Array(repeating: "?", count: chunk.count).joined(separator: ",")
                let bindings = try chunk.map { SQLiteValue.text(try CloudDriveAddress.existingLibraryPath(for: $0, in: database, table: .placement)) }
                try database.run("DELETE FROM media_placement WHERE path IN (\(marks))", bindings)
            }
        }
    }

    /// Deletes every row in `media_placement` (used by Settings › 清除手动归类).
    /// Always allowed even when play history is off, since deleting stored state never records new history.
    @discardableResult
    public func clearAllPlacements() throws -> Int {
        lock.lock(); defer { lock.unlock() }
        guard hasPlacementTable else { return 0 }
        let before = Int((try? database.query("SELECT COUNT(*) AS c FROM media_placement"))?.first?["c"]?.intValue ?? 0)
        try database.run("DELETE FROM media_placement")
        return before
    }

    // MARK: Rows

    private func upsert(_ record: ArtworkRecord, rawRescopedTo: String? = nil, rawFoldEntry: String? = nil) throws {
        var columns = ["title_key", "source", "provider", "provider_id", "file", "file_size", "width", "height",
                       "source_stamp", "fetched_at", "expires_at", "attempts", "user_locked", "last_used_at"]
        var values: [SQLiteValue] = [.text(record.titleKey), .text(record.source.rawValue), .text(record.provider), .text(record.providerID), .text(record.fileName),
                  .integer(record.fileSize), .integer(Int64(record.width)), .integer(Int64(record.height)), .text(record.sourceStamp),
                  .real(record.fetchedAt.timeIntervalSince1970), SQLiteValue.date(record.expiresAt), .integer(Int64(record.attempts)),
                  .integer(record.userLocked ? 1 : 0), .real(record.lastUsedAt.timeIntervalSince1970)]
        if hasContentColumns {
            let factCols = record.contentFacts?.columnValues
            columns.append(contentsOf: ["content_media", "content_genres"])
            values.append(factCols.map { .text($0.media) } ?? .null)
            values.append(factCols.map { .text($0.genres) } ?? .null)
        }
        if hasMatchedTitleColumns {
            columns.append(contentsOf: ["matched_title", "matched_year"])
            values.append(Self.nonEmpty(record.matchedTitle).map(SQLiteValue.text) ?? .null)
            values.append(Self.optional(record.matchedYear))
        }
        if hasRescopedColumn {
            columns.append("rescoped_to")
            values.append(rawRescopedTo.map(SQLiteValue.text) ?? .null)
        }
        if hasFoldEntryColumn {
            columns.append("fold_entry")
            values.append(rawFoldEntry.map(SQLiteValue.text) ?? .null)
        }
        let colList = columns.joined(separator: ", ")
        let placeholders = Array(repeating: "?", count: columns.count).joined(separator: ", ")
        let updates = columns.dropFirst().map { "\($0)=excluded.\($0)" }.joined(separator: ", ")
        try database.run("INSERT INTO artwork (\(colList)) VALUES (\(placeholders)) ON CONFLICT(title_key) DO UPDATE SET \(updates)", values)
    }

    private static func rawEntry(from row: [String: SQLiteValue]) -> RawArtworkEntry? {
        guard let key = row["title_key"]?.stringValue, let raw = row["source"]?.stringValue, let source = ArtworkSource(rawValue: raw) else { return nil }
        let matchedYear: Int? = row["matched_year"].flatMap { value in
            if case .null = value { return nil }
            return value.intValue.map(Int.init)
        }
        let rawRescopedTo: String? = row["rescoped_to"].flatMap { value in
            if case .null = value { return nil }
            return value.stringValue
        }
        let rawFoldEntry: String? = row["fold_entry"].flatMap { value in
            if case .null = value { return nil }
            return value.stringValue
        }
        let record = ArtworkRecord(titleKey: key, source: source, provider: row["provider"]?.stringValue ?? "", providerID: row["provider_id"]?.stringValue ?? "",
                                   fileName: row["file"]?.stringValue ?? "", fileSize: row["file_size"]?.intValue ?? 0,
                                   width: Int(row["width"]?.intValue ?? 0), height: Int(row["height"]?.intValue ?? 0), sourceStamp: row["source_stamp"]?.stringValue ?? "",
                                   fetchedAt: Date(timeIntervalSince1970: row["fetched_at"]?.doubleValue ?? 0),
                                   expiresAt: row["expires_at"].flatMap { value -> Date? in if case .null = value { return nil }; return value.doubleValue.map { Date(timeIntervalSince1970: $0) } },
                                   attempts: Int(row["attempts"]?.intValue ?? 0), userLocked: (row["user_locked"]?.intValue ?? 0) != 0,
                                   lastUsedAt: Date(timeIntervalSince1970: row["last_used_at"]?.doubleValue ?? 0),
                                   contentFacts: PosterContentFacts.fromColumns(media: row["content_media"]?.stringValue, genres: row["content_genres"]?.stringValue),
                                   matchedTitle: Self.nonEmpty(row["matched_title"]?.stringValue),
                                   matchedYear: matchedYear,
                                   rescopedTo: Self.nonEmpty(rawRescopedTo),
                                   isPendingRescope: false)
        return RawArtworkEntry(record: record, rawRescopedTo: rawRescopedTo, rawFoldEntry: rawFoldEntry)
    }

    static func placement(from row: [String: SQLiteValue]) -> MediaPlacementRecord? {
        guard let path = row["path"]?.stringValue, !path.isEmpty,
              let rawRole = row["role"]?.stringValue,
              let role = MediaPlacementRole(rawValue: rawRole) else { return nil }
        return MediaPlacementRecord(
            path: path,
            role: role,
            seriesKey: Self.nonEmpty(row["series_key"]?.stringValue),
            tmdbRef: Self.nonEmpty(row["tmdb_ref"]?.stringValue),
            updatedAt: Date(timeIntervalSince1970: row["updated_at"]?.doubleValue ?? 0)
        )
    }

    private static func nonEmpty(_ text: String?) -> String? {
        guard let text else { return nil }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    private static func identity(from row: [String: SQLiteValue]) -> MediaIdentityRecord? {
        guard let id = row["media_id"]?.intValue else { return nil }
        func int(_ name: String) -> Int? { row[name].flatMap { if case .null = $0 { return nil }; return $0.intValue.map(Int.init) } }
        var record = MediaIdentityRecord(mediaID: id, parsed: ParsedMediaTitle())
        record.title = row["title"]?.stringValue ?? ""
        record.alternateTitle = row["alt_title"]?.stringValue ?? ""
        record.year = int("year"); record.season = int("season"); record.seasonEnd = int("season_end")
        record.episode = int("episode"); record.episodeEnd = int("episode_end")
        record.kind = MediaTitleKind(rawValue: row["kind"]?.stringValue ?? "") ?? .unknown
        record.guess = MediaKindGuess(rawValue: row["guess"]?.stringValue ?? "") ?? .unknown
        record.seriesKey = row["series_key"]?.stringValue ?? ""
        record.providerIDs = decode(ids: row["provider_ids"]?.stringValue ?? "")
        record.source = IdentitySource(rawValue: row["source"]?.stringValue ?? "") ?? .name
        record.identifiedAt = Date(timeIntervalSince1970: row["identified_at"]?.doubleValue ?? 0)
        record.fileSize = row["file_size"]?.intValue ?? 0
        let modified = row["file_modified"]?.doubleValue ?? 0
        record.fileModified = modified > 0 ? Date(timeIntervalSince1970: modified) : nil
        return record
    }

    // MARK: Film collection membership (070-decision §5)

    /// Recheck interval for "checked, no collection" rows (30 days).
    public static let filmCollectionNoCollectionTTL: TimeInterval = 30 * ArtworkExpiry.day
    /// Refresh interval; preserve confirmed memberships until a successful refresh or explicit clear.
    public static let filmCollectionPositiveTTL: TimeInterval = 90 * ArtworkExpiry.day

    public func filmCollectionMember(
        provider: String = ArtworkService.tmdb.rawValue,
        media: String = TMDBMediaType.movie.rawValue,
        memberID: String
    ) -> FilmCollectionMemberRecord? {
        guard !provider.isEmpty, !media.isEmpty, !memberID.isEmpty else { return nil }
        lock.lock(); defer { lock.unlock() }
        guard hasFilmCollectionTable else { return nil }
        guard let row = (try? database.query(
            "SELECT * FROM film_collection_member WHERE provider = ? AND media = ? AND member_id = ? LIMIT 1",
            [.text(provider), .text(media), .text(memberID)]
        ))?.first else { return nil }
        return Self.filmCollectionMemberRecord(from: row)
    }

    public func filmCollectionMembers(
        provider: String = ArtworkService.tmdb.rawValue,
        media: String = TMDBMediaType.movie.rawValue,
        collectionID: String
    ) -> [FilmCollectionMemberRecord] {
        guard !provider.isEmpty, !media.isEmpty, !collectionID.isEmpty else { return [] }
        lock.lock(); defer { lock.unlock() }
        guard hasFilmCollectionTable else { return [] }
        let rows = (try? database.query(
            "SELECT * FROM film_collection_member WHERE provider = ? AND media = ? AND collection_id = ? ORDER BY release_date ASC, member_id ASC",
            [.text(provider), .text(media), .text(collectionID)]
        )) ?? []
        return rows.compactMap(Self.filmCollectionMemberRecord(from:))
    }

    public func allFilmCollectionMembers() -> [FilmCollectionMemberRecord] {
        lock.lock(); defer { lock.unlock() }
        guard hasFilmCollectionTable else { return [] }
        let rows = (try? database.query("SELECT * FROM film_collection_member ORDER BY collection_id ASC, release_date ASC, member_id ASC")) ?? []
        return rows.compactMap(Self.filmCollectionMemberRecord(from:))
    }

    /// Saves one or more film collection membership rows atomically. Writes nothing when `persistHistory == false`.
    public func saveFilmCollectionMembers(
        _ records: [FilmCollectionMemberRecord],
        persistHistory: Bool = true,
        ifGeneration expected: Int? = nil
    ) throws {
        guard persistHistory, !records.isEmpty else { return }
        lock.lock(); defer { lock.unlock() }
        if let expected, expected != clears.value { throw ArtworkStoreError.cleared }
        guard hasFilmCollectionTable else { return }
        try database.transaction {
            for record in records where !record.provider.isEmpty && !record.media.isEmpty && !record.memberID.isEmpty {
                try database.run("""
                    INSERT INTO film_collection_member (provider, media, member_id, collection_id, collection_name, release_date, checked_at)
                    VALUES (?, ?, ?, ?, ?, ?, ?)
                    ON CONFLICT(provider, media, member_id) DO UPDATE SET
                        collection_id = excluded.collection_id,
                        collection_name = excluded.collection_name,
                        release_date = excluded.release_date,
                        checked_at = excluded.checked_at
                    """, [
                        .text(record.provider), .text(record.media), .text(record.memberID),
                        .text(record.collectionID), .text(record.collectionName), .text(record.releaseDate),
                        .real(record.checkedAt.timeIntervalSince1970)
                    ])
            }
        }
    }

    /// Stores a negative "checked, no collection" row (rechecked after 30 days). Writes nothing when `persistHistory == false`.
    public func saveFilmNoCollection(
        provider: String = ArtworkService.tmdb.rawValue,
        media: String = TMDBMediaType.movie.rawValue,
        memberID: String,
        checkedAt: Date? = nil,
        persistHistory: Bool = true,
        ifGeneration expected: Int? = nil
    ) throws {
        try saveFilmCollectionMembers(
            [FilmCollectionMemberRecord(
                provider: provider, media: media, memberID: memberID,
                collectionID: "", collectionName: "", releaseDate: "",
                checkedAt: checkedAt ?? clock()
            )],
            persistHistory: persistHistory,
            ifGeneration: expected
        )
    }

    private static func filmCollectionMemberRecord(from row: [String: SQLiteValue]) -> FilmCollectionMemberRecord? {
        guard let provider = row["provider"]?.stringValue,
              let media = row["media"]?.stringValue,
              let memberID = row["member_id"]?.stringValue,
              let checkedAt = row["checked_at"]?.doubleValue else { return nil }
        return FilmCollectionMemberRecord(
            provider: provider,
            media: media,
            memberID: memberID,
            collectionID: row["collection_id"]?.stringValue ?? "",
            collectionName: row["collection_name"]?.stringValue ?? "",
            releaseDate: row["release_date"]?.stringValue ?? "",
            checkedAt: Date(timeIntervalSince1970: checkedAt)
        )
    }

    private static func optional(_ value: Int?) -> SQLiteValue { value.map { .integer(Int64($0)) } ?? .null }

    private static func encode(ids: [String: String]) -> String {
        ids.sorted { $0.key < $1.key }.map { "\($0.key):\($0.value)" }.joined(separator: ",")
    }

    private static func decode(ids: String) -> [String: String] {
        var result: [String: String] = [:]
        for part in ids.split(separator: ",") {
            let pair = part.split(separator: ":", maxSplits: 1).map(String.init)
            if pair.count == 2 { result[pair[0]] = pair[1] }
        }
        return result
    }
}

/// A counter per database file, shared by all `ArtworkStore` objects that open it.
final class ClearCounter: @unchecked Sendable {
    private static let lock = NSLock()
    nonisolated(unsafe) private static var counters: [String: ClearCounter] = [:]

    static func shared(forPath path: String) -> ClearCounter {
        lock.lock(); defer { lock.unlock() }
        if let existing = counters[path] { return existing }
        let made = ClearCounter()
        counters[path] = made
        return made
    }

    let storeLock = NSLock()
    private let guardLock = NSLock()
    private var count = 0
    var value: Int { guardLock.lock(); defer { guardLock.unlock() }; return count }
    func increment(clearing: () -> Void) {
        guardLock.lock(); defer { guardLock.unlock() }
        count += 1
        clearing()
    }

    func withGeneration<Value>(_ expected: Int, _ work: () -> Value?) -> Value? {
        guardLock.lock(); defer { guardLock.unlock() }
        guard expected == count else { return nil }
        return work()
    }
}
