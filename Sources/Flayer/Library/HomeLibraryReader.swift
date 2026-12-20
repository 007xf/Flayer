import Foundation
import SQLite3

/// What `media_identity` knows about one media row (written by the poster resolver).
public struct HomeIdentity: Equatable, Sendable {
    public var title: String
    public var alternateTitle: String
    public var year: Int?
    public var season: Int?
    public var episode: Int?
    public var kind: MediaTitleKind
    public var guess: MediaKindGuess
    public var seriesKey: String
    /// Raw `media_identity.source` ("name", "nfo", ...). Only `"name"` identities heal from a fresh file-name parse.
    public var source: String
    /// True when the `artwork` row for `seriesKey` has `user_locked = 1`.
    public var userLocked: Bool
    /// Provider title stored on `artwork.matched_title` (for both manual and automatic online matches).
    public var matchedTitle: String?
    /// Provider year stored on `artwork.matched_year`.
    public var matchedYear: Int?
    /// Source of the `artwork` row (`online`, `user`, `generated`, etc.).
    public var artworkSource: ArtworkSource?
    /// Online provider id stored on `artwork` (`tmdb`, `bangumi`, ...).
    public var provider: String
    public var providerID: String
    /// TMDB movie / tv flag and genre ids stored on `artwork`.
    public var contentFacts: PosterContentFacts?
    /// Online-entry fold evidence stored in `artwork.fold_entry` for a `.user` row, decoded only when `artworkSource == .user` and bound to `artwork.file` (N2).
    public var foldEntry: ArtworkFoldEntry?

    public init(title: String, alternateTitle: String = "", year: Int? = nil, season: Int? = nil, episode: Int? = nil,
                kind: MediaTitleKind = .unknown, guess: MediaKindGuess = .unknown, seriesKey: String = "",
                source: IdentitySource = .name, userLocked: Bool = false,
                matchedTitle: String? = nil, matchedYear: Int? = nil, artworkSource: ArtworkSource? = nil,
                provider: String = "", providerID: String = "", contentFacts: PosterContentFacts? = nil,
                foldEntry: ArtworkFoldEntry? = nil) {
        self.init(title: title, alternateTitle: alternateTitle, year: year, season: season, episode: episode, kind: kind,
                  guess: guess, seriesKey: seriesKey, sourceRaw: source.rawValue, userLocked: userLocked,
                  matchedTitle: matchedTitle, matchedYear: matchedYear, artworkSource: artworkSource,
                  provider: provider, providerID: providerID, contentFacts: contentFacts, foldEntry: foldEntry)
    }

    init(title: String, alternateTitle: String = "", year: Int? = nil, season: Int? = nil, episode: Int? = nil,
         kind: MediaTitleKind = .unknown, guess: MediaKindGuess = .unknown, seriesKey: String = "",
         sourceRaw: String, userLocked: Bool = false,
         matchedTitle: String? = nil, matchedYear: Int? = nil, artworkSource: ArtworkSource? = nil,
         provider: String = "", providerID: String = "", contentFacts: PosterContentFacts? = nil,
         foldEntry: ArtworkFoldEntry? = nil) {
        self.title = title
        self.alternateTitle = alternateTitle
        self.year = year
        self.season = season
        self.episode = episode
        self.kind = kind
        self.guess = guess
        self.seriesKey = seriesKey
        self.source = sourceRaw
        self.userLocked = userLocked
        self.matchedTitle = matchedTitle
        self.matchedYear = matchedYear
        self.artworkSource = artworkSource
        self.provider = provider
        self.providerID = providerID
        self.contentFacts = contentFacts
        self.foldEntry = foldEntry
    }
}

/// Artwork metadata stored under a split unit's derived key `K#sN` (decision 1).
public struct HomeUnitArtwork: Equatable, Sendable {
    public var userLocked: Bool
    public var artworkSource: ArtworkSource?
    public var provider: String
    public var providerID: String
    public var matchedTitle: String?
    public var matchedYear: Int?
    public var contentFacts: PosterContentFacts?

    public init(userLocked: Bool = false, artworkSource: ArtworkSource? = nil,
                provider: String = "", providerID: String = "",
                matchedTitle: String? = nil, matchedYear: Int? = nil,
                contentFacts: PosterContentFacts? = nil) {
        self.userLocked = userLocked
        self.artworkSource = artworkSource
        self.provider = provider
        self.providerID = providerID
        self.matchedTitle = matchedTitle
        self.matchedYear = matchedYear
        self.contentFacts = contentFacts
    }
}

/// TMDB movie collection facts joined in `HomeLibraryReader`'s single SQL statement (070-decision §5).
public struct HomeFilmCollection: Equatable, Sendable {
    public var provider: String
    public var memberID: String
    public var collectionID: String
    public var collectionName: String
    public var releaseDate: String?

    public init(provider: String = ArtworkService.tmdb.rawValue, memberID: String,
                collectionID: String, collectionName: String, releaseDate: String? = nil) {
        self.provider = provider
        self.memberID = memberID
        self.collectionID = collectionID
        self.collectionName = collectionName
        self.releaseDate = releaseDate
    }
}

/// One played media row, with its identification when there is one. This is everything the home screen needs from the
/// library, read in one statement.
public struct HomeMediaRow: Equatable, Sendable {
    public var mediaID: Int64
    public var url: URL
    /// The library's own title (the file name unless the file was probed).
    public var libraryTitle: String
    public var duration: Double
    public var lastPlayed: Date
    public var resumePosition: Double
    public var watched: Bool
    public var identity: HomeIdentity?
    /// Per-file manual placement override from `media_placement`, if any.
    public var placement: MediaPlacementRecord?
    /// Unit role persisted in `online_match_cache` by the unified unit resolver (`"film"`, `"series"`, `"season:<N>"`) (N3, A2).
    public var unitRole: String?
    /// Anchor series key persisted in `online_match_cache` when `unitRole == "season:<N>"` (A2).
    public var unitAnchorKey: String?
    /// Matched TMDB media (`movie` / `tv`) persisted in `online_match_cache` (used as fallback when `artwork.content_media` is absent, B1).
    public var unitContentMedia: TMDBMediaType?
    /// Sticky split/merge decision from `series_unit_decision` matching this row's `(anchorKey, season)` (0.7.0).
    public var unitDecision: SeriesUnitDecision?
    /// Artwork metadata stored under `K#sN` when `unitDecision` is present (0.7.0).
    public var unitArtwork: HomeUnitArtwork?
    /// TMDB movie collection membership joined from `film_collection_member` through `artwork` / `online_match_cache` (0.7.0 §5).
    public var filmCollection: HomeFilmCollection?

    public init(mediaID: Int64, url: URL, libraryTitle: String = "", duration: Double = 0, lastPlayed: Date, resumePosition: Double = 0,
                watched: Bool = false, identity: HomeIdentity? = nil, placement: MediaPlacementRecord? = nil,
                unitRole: String? = nil, unitAnchorKey: String? = nil, unitContentMedia: TMDBMediaType? = nil,
                unitDecision: SeriesUnitDecision? = nil, unitArtwork: HomeUnitArtwork? = nil,
                filmCollection: HomeFilmCollection? = nil) {
        self.mediaID = mediaID
        self.url = url
        self.libraryTitle = libraryTitle
        self.duration = duration
        self.lastPlayed = lastPlayed
        self.resumePosition = resumePosition
        self.watched = watched
        self.identity = identity
        self.placement = placement
        self.unitRole = unitRole
        self.unitAnchorKey = unitAnchorKey
        self.unitContentMedia = unitContentMedia
        self.unitDecision = unitDecision
        self.unitArtwork = unitArtwork
        self.filmCollection = filmCollection
    }
}

/// Reads the played rows for the home screen over a connection of its own, so the read can run on any thread while the
/// library (a main-actor object) keeps its own. One statement reads the whole list together with the identification
/// rows: the number of queries does not depend on the number of titles.
public final class HomeLibraryReader: @unchecked Sendable {
    /// The history keeps at most 1000 entries; the media table can hold more played rows only through old data.
    public static let defaultRowLimit = 1_000

    private let databaseURL: URL
    private let now: @Sendable () -> Date
    private let lock = NSLock()
    private var database: SQLiteDatabase?
    private var hasContentColumns = false
    private var hasMatchedTitleColumns = false
    private var hasPlacementTable = false
    private var hasUnitRoleColumns = false
    private var hasOnlineMatchCacheTable = false
    private var hasRescopedToColumn = false
    private var hasFoldEntryColumn = false
    private var hasUnitDecisionTable = false
    private var hasFilmCollectionTable = false
    private var lastReadSteps = 0
    var lastQueryVMSteps: Int { lock.lock(); defer { lock.unlock() }; return lastReadSteps }
    private var statements = 0
    private var mainThreadStatements = 0

    public init(databaseURL: URL, now: @escaping @Sendable () -> Date = { Date() }) {
        self.now = now
        self.databaseURL = databaseURL
    }

    /// Statements run so far (for tests: building a model must stay bounded).
    public var queryCount: Int { lock.lock(); defer { lock.unlock() }; return statements }
    /// Statements that ran on the main thread (for tests: the read must stay off it).
    public var mainThreadQueryCount: Int { lock.lock(); defer { lock.unlock() }; return mainThreadStatements }

    public func close() {
        lock.lock(); defer { lock.unlock() }
        database?.close()
        database = nil
        hasContentColumns = false
        hasMatchedTitleColumns = false
        hasPlacementTable = false
        hasUnitRoleColumns = false
        hasOnlineMatchCacheTable = false
        hasRescopedToColumn = false
        hasFoldEntryColumn = false
        hasUnitDecisionTable = false
        hasFilmCollectionTable = false
    }

    private static func registerLookupKeys(on database: SQLiteDatabase) throws {
        // These functions inspect only the text supplied by this read on its private connection.
        try database.registerDirectScalar("flayer_home_key", arity: 3) { context, count, values in
            guard count == 3, let values else { sqlite3_result_null(context); return }
            let key: String
            if let raw = sqlite3_value_text(values[1]) {
                let year = sqlite3_value_type(values[2]) == SQLITE_NULL ? nil : Int(sqlite3_value_int64(values[2]))
                key = MediaTitleParser.titleKey(title: String(cString: raw), year: year)
            } else if let raw = sqlite3_value_text(values[0]) {
                let url = MediaLibrary.url(fromStored: String(cString: raw))
                key = MediaTitleParser.parse(url: url).titleKey
            } else { sqlite3_result_null(context); return }
            SQLiteDatabase.returnText(key, to: context)
        }
        // The same composite-folder eligibility used by the poster resolver. Plain homonyms
        // must never borrow an alternate media kind when their own cache entry expires.
        try database.registerDirectScalar("flayer_home_class", arity: 1) { context, count, values in
            guard count == 1, let values, let path = sqlite3_value_text(values[0]) else {
                sqlite3_result_null(context); return
            }
            let url = MediaLibrary.url(fromStored: String(cString: path))
            let parsed = MediaTitleParser.parse(url: url)
            let kind = ([.episode, .special, .seriesFolder].contains(parsed.kind) || parsed.kindGuess == .series) ? "series" : "film"
            SQLiteDatabase.returnText(kind + (CompositeTitleContext(parsed: parsed) == nil ? ":0" : ":1"), to: context)
        }
        try database.registerDirectScalar("flayer_home_fold_id", arity: 2) { context, count, values in
            guard count == 2, let values, let payload = sqlite3_value_text(values[0]),
                  let file = sqlite3_value_text(values[1]),
                  let entry = ArtworkFoldEntry.decode(String(cString: payload), boundToFile: String(cString: file)),
                  entry.provider == ArtworkService.tmdb.rawValue, entry.media == .movie else {
                sqlite3_result_null(context); return
            }
            SQLiteDatabase.returnText(entry.providerID, to: context)
        }
    }

    /// Played rows, most recent first. An unreadable library gives an empty list.
    public func rows(limit: Int = HomeLibraryReader.defaultRowLimit) -> [HomeMediaRow] {
        lock.lock(); defer { lock.unlock() }
        if database == nil {
            do {
                let connection = try SQLiteDatabase(path: databaseURL.path, readOnly: true)
                try Self.registerLookupKeys(on: connection)
                database = connection
            } catch { return [] }
            if let database {
                hasContentColumns = database.columnExists("content_media", in: "artwork")
                    && database.columnExists("content_genres", in: "artwork")
                hasMatchedTitleColumns = database.columnExists("matched_title", in: "artwork")
                    && database.columnExists("matched_year", in: "artwork")
                hasPlacementTable = database.tableExists("media_placement")
                hasOnlineMatchCacheTable = database.tableExists("online_match_cache")
                hasUnitRoleColumns = hasOnlineMatchCacheTable
                    && database.columnExists("unit_role", in: "online_match_cache")
                    && database.columnExists("anchor_key", in: "online_match_cache")
                hasRescopedToColumn = database.columnExists("rescoped_to", in: "artwork")
                hasFoldEntryColumn = database.columnExists("fold_entry", in: "artwork")
                hasUnitDecisionTable = database.tableExists("series_unit_decision")
                hasFilmCollectionTable = database.tableExists("film_collection_member")
            }
        }
        guard let database else { return [] }
        // Re-check lazily if the artwork store added the additive columns after the reader first opened.
        if !hasMatchedTitleColumns {
            hasMatchedTitleColumns = database.columnExists("matched_title", in: "artwork")
                && database.columnExists("matched_year", in: "artwork")
        }
        if !hasContentColumns {
            hasContentColumns = database.columnExists("content_media", in: "artwork")
                && database.columnExists("content_genres", in: "artwork")
        }
        if !hasPlacementTable {
            hasPlacementTable = database.tableExists("media_placement")
        }
        if !hasOnlineMatchCacheTable {
            hasOnlineMatchCacheTable = database.tableExists("online_match_cache")
        }
        if !hasUnitRoleColumns {
            hasUnitRoleColumns = hasOnlineMatchCacheTable
                && database.columnExists("unit_role", in: "online_match_cache")
                && database.columnExists("anchor_key", in: "online_match_cache")
        }
        if !hasRescopedToColumn {
            hasRescopedToColumn = database.columnExists("rescoped_to", in: "artwork")
        }
        if !hasFoldEntryColumn {
            hasFoldEntryColumn = database.columnExists("fold_entry", in: "artwork")
        }
        if !hasUnitDecisionTable {
            hasUnitDecisionTable = database.tableExists("series_unit_decision")
        }
        if !hasFilmCollectionTable {
            hasFilmCollectionTable = database.tableExists("film_collection_member")
        }
        statements += 1
        if Thread.isMainThread { mainThreadStatements += 1 }
        let activeA = ArtworkStore.activeArtworkSQLClause(alias: "a", hasRescopedTo: hasRescopedToColumn)
        let activeU = ArtworkStore.activeArtworkSQLClause(alias: "u", hasRescopedTo: hasRescopedToColumn)
        let contentFields = hasContentColumns ? ", a.content_media AS a_content_media, a.content_genres AS a_content_genres" : ""
        let matchedFields = hasMatchedTitleColumns ? ", a.matched_title AS a_matched_title, a.matched_year AS a_matched_year" : ""
        let foldEntryFields = hasFoldEntryColumn ? ", a.file AS a_file, a.fold_entry AS a_fold_entry" : ""
        let placementFields = hasPlacementTable ? ", p.role AS p_role, p.series_key AS p_series_key, p.tmdb_ref AS p_tmdb_ref, p.updated_at AS p_updated_at" : ""
        let placementJoin = hasPlacementTable ? "LEFT JOIN media_placement p ON p.path = m.path" : ""
        // Only inspect at most two indexed candidates per displayed media row. Resolve the whole row
        // (role, anchor and media) from the same winner, never mix a movie with a series of the same name.
        let cacheJoin: String
        if hasOnlineMatchCacheTable {
            let cacheKey = "COALESCE(NULLIF(i.series_key, ''), flayer_home_key(m.path, NULL, NULL))"
            let sameFilm = hasContentColumns ? " AND (a.content_media IS NULL OR a.content_media = f.content_media)" : ""
            let sameSeries = hasContentColumns ? " AND (a.content_media IS NULL OR a.content_media = tv.content_media)" : ""
            let filmFirst = """
                CASE WHEN i.kind = 'movie' THEN 1
                     WHEN i.kind IN ('episode','special','seriesFolder') THEN 0
                     WHEN i.guess = 'film' THEN 1 WHEN i.guess = 'series' THEN 0
                     ELSE flayer_home_class(m.path) LIKE 'film:%' END
                """
            cacheJoin = """
                LEFT JOIN online_match_cache f ON f.title_key = \(cacheKey) AND f.kind = 'film' AND f.is_miss = 0 AND f.expires_at > ?1
                LEFT JOIN online_match_cache tv ON tv.title_key = \(cacheKey) AND tv.kind = 'series' AND tv.is_miss = 0 AND tv.expires_at > ?1
                LEFT JOIN online_match_cache oc ON oc.rowid = CASE
                    WHEN a.source = 'online' THEN CASE
                        WHEN f.provider = a.provider AND f.provider_id = a.provider_id\(sameFilm) THEN f.rowid
                        WHEN tv.provider = a.provider AND tv.provider_id = a.provider_id\(sameSeries) THEN tv.rowid END
                    WHEN a.source = 'user' THEN NULL
                    WHEN f.rowid IS NULL AND tv.rowid IS NULL THEN NULL
                    WHEN \(filmFirst) THEN COALESCE(f.rowid, CASE WHEN flayer_home_class(m.path) LIKE '%:1' THEN tv.rowid END)
                    ELSE COALESCE(tv.rowid, CASE WHEN flayer_home_class(m.path) LIKE '%:1' THEN f.rowid END) END
                """
        } else { cacheJoin = "" }
        let unitRoleSubquery = hasUnitRoleColumns
            ? ", oc.unit_role AS c_role, oc.anchor_key AS c_anchor, oc.content_media AS c_media" : ""
        let collectionFields = hasFilmCollectionTable ? ", fc.provider AS fc_provider, fc.member_id AS fc_member_id, fc.collection_id AS fc_collection_id, fc.collection_name AS fc_collection_name, fc.release_date AS fc_release_date" : ""
        let collectionJoin: String
        if hasFilmCollectionTable {
            // A custom poster only inherits membership through the bound, versioned fold payload.
            // With malformed/legacy payloads, a replaced file or a miss/generated row, fail closed.
            let bound = hasFoldEntryColumn ? "flayer_home_fold_id(a.fold_entry, a.file)" : "NULL"
            let artMedia = hasContentColumns ? "COALESCE(a.content_media, 'movie') = 'movie'" : "1"
            let cachedMovie = hasOnlineMatchCacheTable ? "CASE WHEN oc.provider = 'tmdb' AND oc.kind = 'film' AND COALESCE(oc.content_media,'movie') = 'movie' THEN oc.provider_id END" : "NULL"
            collectionJoin = """
                LEFT JOIN film_collection_member fc ON fc.provider = 'tmdb' AND fc.media = 'movie' AND fc.collection_id != ''
                    AND fc.member_id = CASE
                        WHEN a.source = 'online' AND a.provider = 'tmdb' AND \(artMedia) THEN a.provider_id
                        WHEN a.source = 'user' THEN \(bound)
                        WHEN a.title_key IS NULL THEN \(cachedMovie)
                    END
                """
        } else { collectionJoin = "" }
        let unitDecisionSubquery: String
        if hasUnitDecisionTable {
            let uContentMedia = hasContentColumns ? "COALESCE(u.content_media, '')" : "''"
            let uContentGenres = hasContentColumns ? "COALESCE(u.content_genres, '')" : "''"
            let uMatchedTitle = hasMatchedTitleColumns ? "replace(replace(COALESCE(u.matched_title, ''), char(30), ' '), char(31), ' ')" : "''"
            let uMatchedYear = hasMatchedTitleColumns ? "COALESCE(u.matched_year, '')" : "''"
            unitDecisionSubquery = """
                , CASE WHEN EXISTS (SELECT 1 FROM series_unit_decision) THEN (SELECT group_concat(
                    d.anchor_key || char(31) || d.season || char(31) || d.decision || char(31) ||
                    COALESCE(d.provider, '') || char(31) || COALESCE(d.provider_id, '') || char(31) ||
                    COALESCE(d.media, '') || char(31) || replace(replace(COALESCE(d.matched_title, ''), char(30), ' '), char(31), ' ') || char(31) ||
                    COALESCE(d.matched_year, '') || char(31) || d.user_locked || char(31) || d.decided_at || char(31) ||
                    CASE WHEN u.title_key IS NOT NULL THEN '1' ELSE '' END || char(31) ||
                    COALESCE(u.user_locked, 0) || char(31) || COALESCE(u.source, '') || char(31) ||
                    COALESCE(u.provider, '') || char(31) || COALESCE(u.provider_id, '') || char(31) ||
                    \(uContentMedia) || char(31) || \(uContentGenres) || char(31) ||
                    \(uMatchedTitle) || char(31) || \(uMatchedYear),
                    char(30)
                )
                FROM series_unit_decision d
                LEFT JOIN artwork u ON u.title_key = d.anchor_key || '#s' || d.season\(activeU)
                WHERE d.anchor_key IN (i.series_key, flayer_home_key(m.path, NULL, NULL),
                    CASE WHEN i.series_key = '' THEN flayer_home_key(m.path, COALESCE(NULLIF(i.title, ''), m.title), i.year) END)
                ) END AS c_unit_decisions
                """
        } else {
            unitDecisionSubquery = ""
        }
        do {
            let statement = try database.prepare("""
            SELECT m.id AS id, m.path AS path, m.title AS title, m.duration AS duration, m.last_played AS last_played,
                   m.resume_position AS resume_position, m.watched AS watched,
                   i.title AS i_title, i.alt_title AS i_alt_title, i.year AS i_year, i.season AS i_season, i.episode AS i_episode,
                   i.kind AS i_kind, i.guess AS i_guess, i.series_key AS i_series_key, i.source AS i_source,
                   a.user_locked AS a_user_locked, a.source AS a_source, a.provider AS a_provider, a.provider_id AS a_provider_id\(contentFields)\(matchedFields)\(foldEntryFields)\(placementFields)\(collectionFields)\(unitRoleSubquery)\(unitDecisionSubquery)
            FROM (SELECT id, path, title, duration, last_played, resume_position, watched
                  FROM media WHERE last_played IS NOT NULL
                  ORDER BY last_played DESC, id DESC LIMIT ?2) m
            LEFT JOIN media_identity i ON i.media_id = m.id
            LEFT JOIN artwork a ON a.title_key = i.series_key AND i.series_key != ''\(activeA) AND (a.user_locked != 0 OR a.source = 'user' OR a.expires_at IS NULL OR a.expires_at > ?1)
            \(placementJoin)
            \(cacheJoin)
            \(collectionJoin)
            ORDER BY m.last_played DESC, m.id DESC
            """)
            try statement.bind([.real(now().timeIntervalSince1970), .integer(Int64(max(1, limit)))])
            var page: [HomeMediaRow] = []
            while try statement.step() {
                let row = statement.row
                if let media = Self.row(from: row, unitDecisionMap: Self.parseUnitDecisions(row["c_unit_decisions"]?.stringValue)) {
                    page.append(media)
                }
            }
            lastReadSteps = statement.virtualMachineSteps
            return page
        } catch { lastReadSteps = 0; return [] }
    }

    private typealias UnitDecisionEntry = (decision: SeriesUnitDecision, artwork: HomeUnitArtwork?)

    private static func parseUnitDecisions(_ raw: String?) -> [SeriesUnitScope: UnitDecisionEntry] {
        guard let raw, !raw.isEmpty else { return [:] }
        func nonEmpty(_ sub: Substring) -> String? {
            let trimmed = String(sub).trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? nil : trimmed
        }
        var map: [SeriesUnitScope: UnitDecisionEntry] = [:]
        for entry in raw.split(separator: "\u{1E}", omittingEmptySubsequences: true) {
            let parts = entry.split(separator: "\u{1F}", omittingEmptySubsequences: false)
            guard parts.count >= 10,
                  let season = Int(parts[1]),
                  let scope = SeriesUnitScope(anchorKey: String(parts[0]), season: season),
                  let kind = SeriesUnitDecisionKind(rawValue: String(parts[2])) else { continue }
            let decision = SeriesUnitDecision(
                anchorKey: scope.anchorKey,
                season: scope.season,
                decision: kind,
                provider: nonEmpty(parts[3]),
                providerID: nonEmpty(parts[4]),
                media: TMDBMediaType(rawValue: String(parts[5])),
                matchedTitle: nonEmpty(parts[6]),
                matchedYear: Int(parts[7]),
                userLocked: (Int(parts[8]) ?? 0) != 0,
                decidedAt: Date(timeIntervalSince1970: Double(parts[9]) ?? 0)
            )
            var unitArtwork: HomeUnitArtwork?
            if parts.count >= 19, parts[10] == "1" {
                let uFacts = PosterContentFacts.fromColumns(
                    media: nonEmpty(parts[15]),
                    genres: nonEmpty(parts[16])
                )
                unitArtwork = HomeUnitArtwork(
                    userLocked: (Int(parts[11]) ?? 0) != 0,
                    artworkSource: ArtworkSource(rawValue: String(parts[12])),
                    provider: String(parts[13]),
                    providerID: String(parts[14]),
                    matchedTitle: nonEmpty(parts[17]),
                    matchedYear: Int(parts[18]),
                    contentFacts: uFacts
                )
            }
            map[scope] = (decision, unitArtwork)
        }
        return map
    }

    static func row(from values: [String: SQLiteValue],
                    unitDecisionMap: [SeriesUnitScope: (decision: SeriesUnitDecision, artwork: HomeUnitArtwork?)] = [:]) -> HomeMediaRow? {
        guard let path = values["path"]?.stringValue, let id = values["id"]?.intValue,
              let played = values["last_played"]?.doubleValue, played > 0 else { return nil }
        var identity: HomeIdentity?
        let identityTitle = values["i_title"]?.stringValue ?? ""
        let identityKey = values["i_series_key"]?.stringValue ?? ""
        if !identityTitle.isEmpty || !identityKey.isEmpty {
            let sourceRaw = values["i_source"]?.stringValue ?? IdentitySource.name.rawValue
            let userLocked = (values["a_user_locked"]?.intValue ?? 0) != 0
            let matchedTitle = values["a_matched_title"]?.stringValue.flatMap { value -> String? in
                let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
                return trimmed.isEmpty ? nil : trimmed
            }
            let matchedYear = values["a_matched_year"].flatMap { value -> Int? in
                if case .null = value { return nil }
                return value.intValue.map(Int.init)
            }
            let artworkSource = values["a_source"]?.stringValue.flatMap(ArtworkSource.init(rawValue:))
            let contentFacts = PosterContentFacts.fromColumns(
                media: values["a_content_media"]?.stringValue,
                genres: values["a_content_genres"]?.stringValue
            )
            let foldEntry: ArtworkFoldEntry? = (artworkSource == .user)
                ? ArtworkFoldEntry.decode(values["a_fold_entry"]?.stringValue, boundToFile: values["a_file"]?.stringValue ?? "")
                : nil
            identity = HomeIdentity(title: identityTitle,
                                    alternateTitle: values["i_alt_title"]?.stringValue ?? "",
                                    year: values["i_year"]?.intValue.map(Int.init),
                                    season: values["i_season"]?.intValue.map(Int.init),
                                    episode: values["i_episode"]?.intValue.map(Int.init),
                                    kind: values["i_kind"]?.stringValue.flatMap(MediaTitleKind.init(rawValue:)) ?? .unknown,
                                    guess: values["i_guess"]?.stringValue.flatMap(MediaKindGuess.init(rawValue:)) ?? .unknown,
                                    seriesKey: identityKey, sourceRaw: sourceRaw, userLocked: userLocked,
                                    matchedTitle: matchedTitle, matchedYear: matchedYear,
                                    artworkSource: artworkSource,
                                    provider: values["a_provider"]?.stringValue ?? "",
                                    providerID: values["a_provider_id"]?.stringValue ?? "",
                                    contentFacts: contentFacts,
                                    foldEntry: foldEntry)
        }
        var placement: MediaPlacementRecord?
        if let rawRole = values["p_role"]?.stringValue, let role = MediaPlacementRole(rawValue: rawRole) {
            let seriesKey = values["p_series_key"]?.stringValue.flatMap { value -> String? in
                let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
                return trimmed.isEmpty ? nil : trimmed
            }
            let tmdbRef = values["p_tmdb_ref"]?.stringValue.flatMap { value -> String? in
                let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
                return trimmed.isEmpty ? nil : trimmed
            }
            placement = MediaPlacementRecord(
                path: path, role: role, seriesKey: seriesKey, tmdbRef: tmdbRef,
                updatedAt: Date(timeIntervalSince1970: values["p_updated_at"]?.doubleValue ?? 0)
            )
        }
        let url = MediaLibrary.url(fromStored: path)
        var parsedCache: ParsedMediaTitle?
        func parsedTitle() -> ParsedMediaTitle {
            if let existing = parsedCache { return existing }
            let parsed = MediaTitleParser.parse(url: url)
            parsedCache = parsed
            return parsed
        }
        let resolvedUnitRole = values["c_role"]?.stringValue
        let resolvedAnchorKey = values["c_anchor"]?.stringValue
        let resolvedUnitMedia = values["c_media"]?.stringValue.flatMap(TMDBMediaType.init(rawValue:))
        var resolvedUnitDecision: SeriesUnitDecision?
        var resolvedUnitArtwork: HomeUnitArtwork?
        if !unitDecisionMap.isEmpty {
            let parsed = parsedTitle()
            let lookupAnchor: String
            let lookupSeason: Int?
            if let identity,
               !HomeModelBuilder.shouldHealStoredIdentity(storedKey: identity.seriesKey, sourceRaw: identity.source, userLocked: identity.userLocked, parsed: parsed) {
                var key = identity.seriesKey
                if key.isEmpty {
                    let baseTitle = identity.title.isEmpty ? (values["title"]?.stringValue ?? "") : identity.title
                    key = MediaTitleParser.titleKey(title: baseTitle, year: identity.year)
                }
                let healSpecial = HomeModelBuilder.shouldHealStoredSpecialClassification(
                    sourceRaw: identity.source, storedEpisode: identity.episode,
                    storedKind: identity.kind, storedSeason: identity.season, parsed: parsed
                )
                let healEpisode = !healSpecial && HomeModelBuilder.shouldHealStoredEpisodeNumber(
                    sourceRaw: identity.source, storedEpisode: identity.episode, parsed: parsed
                )
                lookupAnchor = key
                lookupSeason = healSpecial ? parsed.season : (healEpisode ? (parsed.season ?? identity.season) : identity.season)
            } else {
                lookupAnchor = parsed.titleKey
                lookupSeason = parsed.season
            }
            if let lookupSeason, lookupSeason >= 1,
               let scope = SeriesUnitScope(anchorKey: lookupAnchor, season: lookupSeason),
               let entry = unitDecisionMap[scope] {
                resolvedUnitDecision = entry.decision
                resolvedUnitArtwork = entry.artwork
            }
        }
        var filmCollection: HomeFilmCollection?
        if let fcCollectionID = values["fc_collection_id"]?.stringValue, !fcCollectionID.isEmpty,
           let fcMemberID = values["fc_member_id"]?.stringValue, !fcMemberID.isEmpty,
           let fcProvider = values["fc_provider"]?.stringValue, !fcProvider.isEmpty {
            let fcName = values["fc_collection_name"]?.stringValue.flatMap { value -> String? in
                let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
                return trimmed.isEmpty ? nil : trimmed
            } ?? ""
            let fcRelease = values["fc_release_date"]?.stringValue.flatMap { value -> String? in
                let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
                return trimmed.isEmpty ? nil : trimmed
            }
            filmCollection = HomeFilmCollection(
                provider: fcProvider,
                memberID: fcMemberID,
                collectionID: fcCollectionID,
                collectionName: fcName,
                releaseDate: fcRelease
            )
        }
        return HomeMediaRow(mediaID: id, url: url, libraryTitle: values["title"]?.stringValue ?? "",
                            duration: values["duration"]?.doubleValue ?? 0, lastPlayed: Date(timeIntervalSince1970: played),
                            resumePosition: values["resume_position"]?.doubleValue ?? 0, watched: (values["watched"]?.intValue ?? 0) != 0,
                            identity: identity, placement: placement,
                            unitRole: resolvedUnitRole, unitAnchorKey: resolvedAnchorKey,
                            unitContentMedia: resolvedUnitMedia,
                            unitDecision: resolvedUnitDecision, unitArtwork: resolvedUnitArtwork,
                            filmCollection: filmCollection)
    }
}
