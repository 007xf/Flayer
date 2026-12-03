import Foundation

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

    public init(title: String, alternateTitle: String = "", year: Int? = nil, season: Int? = nil, episode: Int? = nil,
                kind: MediaTitleKind = .unknown, guess: MediaKindGuess = .unknown, seriesKey: String = "",
                source: IdentitySource = .name, userLocked: Bool = false,
                matchedTitle: String? = nil, matchedYear: Int? = nil, artworkSource: ArtworkSource? = nil,
                provider: String = "", providerID: String = "", contentFacts: PosterContentFacts? = nil) {
        self.init(title: title, alternateTitle: alternateTitle, year: year, season: season, episode: episode, kind: kind,
                  guess: guess, seriesKey: seriesKey, sourceRaw: source.rawValue, userLocked: userLocked,
                  matchedTitle: matchedTitle, matchedYear: matchedYear, artworkSource: artworkSource,
                  provider: provider, providerID: providerID, contentFacts: contentFacts)
    }

    init(title: String, alternateTitle: String = "", year: Int? = nil, season: Int? = nil, episode: Int? = nil,
         kind: MediaTitleKind = .unknown, guess: MediaKindGuess = .unknown, seriesKey: String = "",
         sourceRaw: String, userLocked: Bool = false,
         matchedTitle: String? = nil, matchedYear: Int? = nil, artworkSource: ArtworkSource? = nil,
         provider: String = "", providerID: String = "", contentFacts: PosterContentFacts? = nil) {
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

    public init(mediaID: Int64, url: URL, libraryTitle: String = "", duration: Double = 0, lastPlayed: Date, resumePosition: Double = 0,
                watched: Bool = false, identity: HomeIdentity? = nil, placement: MediaPlacementRecord? = nil,
                unitRole: String? = nil, unitAnchorKey: String? = nil, unitContentMedia: TMDBMediaType? = nil) {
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
    }
}

/// Reads the played rows for the home screen over a connection of its own, so the read can run on any thread while the
/// library (a main-actor object) keeps its own. One statement reads the whole list together with the identification
/// rows: the number of queries does not depend on the number of titles.
public final class HomeLibraryReader: @unchecked Sendable {
    /// The history keeps at most 1000 entries; the media table can hold more played rows only through old data.
    public static let defaultRowLimit = 1_000

    private let databaseURL: URL
    private let lock = NSLock()
    private var database: SQLiteDatabase?
    private var hasContentColumns = false
    private var hasMatchedTitleColumns = false
    private var hasPlacementTable = false
    private var hasUnitRoleColumns = false
    private var statements = 0
    private var mainThreadStatements = 0

    public init(databaseURL: URL) {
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
    }

    /// Played rows, most recent first. An unreadable library gives an empty list.
    public func rows(limit: Int = HomeLibraryReader.defaultRowLimit) -> [HomeMediaRow] {
        lock.lock(); defer { lock.unlock() }
        if database == nil {
            database = try? SQLiteDatabase(path: databaseURL.path)
            if let database {
                hasContentColumns = database.columnExists("content_media", in: "artwork")
                    && database.columnExists("content_genres", in: "artwork")
                hasMatchedTitleColumns = database.columnExists("matched_title", in: "artwork")
                    && database.columnExists("matched_year", in: "artwork")
                hasPlacementTable = database.tableExists("media_placement")
                hasUnitRoleColumns = database.tableExists("online_match_cache")
                    && database.columnExists("unit_role", in: "online_match_cache")
                    && database.columnExists("anchor_key", in: "online_match_cache")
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
        if !hasUnitRoleColumns {
            hasUnitRoleColumns = database.tableExists("online_match_cache")
                && database.columnExists("unit_role", in: "online_match_cache")
                && database.columnExists("anchor_key", in: "online_match_cache")
        }
        statements += 1
        if Thread.isMainThread { mainThreadStatements += 1 }
        let contentFields = hasContentColumns ? ", a.content_media AS a_content_media, a.content_genres AS a_content_genres" : ""
        let matchedFields = hasMatchedTitleColumns ? ", a.matched_title AS a_matched_title, a.matched_year AS a_matched_year" : ""
        let placementFields = hasPlacementTable ? ", p.role AS p_role, p.series_key AS p_series_key, p.tmdb_ref AS p_tmdb_ref, p.updated_at AS p_updated_at" : ""
        let placementJoin = hasPlacementTable ? "LEFT JOIN media_placement p ON p.path = m.path" : ""
        let unitRoleSubquery = hasUnitRoleColumns
            ? ", (SELECT group_concat(title_key || char(31) || COALESCE(unit_role, '') || char(31) || COALESCE(anchor_key, '') || char(31) || COALESCE(content_media, ''), char(30)) FROM online_match_cache WHERE is_miss = 0 AND (unit_role IS NOT NULL OR anchor_key IS NOT NULL OR content_media IS NOT NULL)) AS c_unit_roles"
            : ""
        let result = try? database.query("""
            SELECT m.id AS id, m.path AS path, m.title AS title, m.duration AS duration, m.last_played AS last_played,
                   m.resume_position AS resume_position, m.watched AS watched,
                   i.title AS i_title, i.alt_title AS i_alt_title, i.year AS i_year, i.season AS i_season, i.episode AS i_episode,
                   i.kind AS i_kind, i.guess AS i_guess, i.series_key AS i_series_key, i.source AS i_source,
                   a.user_locked AS a_user_locked, a.source AS a_source, a.provider AS a_provider, a.provider_id AS a_provider_id\(contentFields)\(matchedFields)\(placementFields)\(unitRoleSubquery)
            FROM media m
            LEFT JOIN media_identity i ON i.media_id = m.id
            LEFT JOIN artwork a ON a.title_key = i.series_key AND i.series_key != ''
            \(placementJoin)
            WHERE m.last_played IS NOT NULL
            ORDER BY m.last_played DESC, m.id DESC LIMIT ?
            """, [.integer(Int64(max(1, limit)))])
        let rawRows = result ?? []
        let unitRoleMap = Self.parseUnitRoles(rawRows.first?["c_unit_roles"]?.stringValue)
        return rawRows.compactMap { Self.row(from: $0, unitRoleMap: unitRoleMap) }
    }

    private static func parseUnitRoles(_ raw: String?) -> [String: (role: String?, anchorKey: String?, media: TMDBMediaType?)] {
        guard let raw, !raw.isEmpty else { return [:] }
        var map: [String: (role: String?, anchorKey: String?, media: TMDBMediaType?)] = [:]
        for entry in raw.split(separator: "\u{1E}", omittingEmptySubsequences: true) {
            let parts = entry.split(separator: "\u{1F}", omittingEmptySubsequences: false)
            guard parts.count >= 3 else { continue }
            let key = String(parts[0])
            let role = parts[1].isEmpty ? nil : String(parts[1])
            let anchor = parts[2].isEmpty ? nil : String(parts[2])
            let media: TMDBMediaType? = parts.count >= 4 ? TMDBMediaType(rawValue: String(parts[3])) : nil
            if !key.isEmpty && (role != nil || anchor != nil || media != nil) {
                let prev = map[key]
                map[key] = (role ?? prev?.role, anchor ?? prev?.anchorKey, media ?? prev?.media)
            }
        }
        return map
    }

    static func row(from values: [String: SQLiteValue], unitRoleMap: [String: (role: String?, anchorKey: String?, media: TMDBMediaType?)] = [:]) -> HomeMediaRow? {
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
                                    contentFacts: contentFacts)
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
        var resolvedUnitRole: String?
        var resolvedAnchorKey: String?
        var resolvedUnitMedia: TMDBMediaType?
        if !unitRoleMap.isEmpty {
            let lookupKey: String = {
                if let stored = identity?.seriesKey, !stored.isEmpty { return stored }
                let parsed = url.isFileURL ? MediaTitleParser.parse(url: url) : MediaTitleParser.parse(path: url.path)
                return parsed.titleKey
            }()
            if let entry = unitRoleMap[lookupKey] {
                resolvedUnitRole = entry.role
                resolvedAnchorKey = entry.anchorKey
                resolvedUnitMedia = entry.media
            }
        }
        return HomeMediaRow(mediaID: id, url: url, libraryTitle: values["title"]?.stringValue ?? "",
                            duration: values["duration"]?.doubleValue ?? 0, lastPlayed: Date(timeIntervalSince1970: played),
                            resumePosition: values["resume_position"]?.doubleValue ?? 0, watched: (values["watched"]?.intValue ?? 0) != 0,
                            identity: identity, placement: placement,
                            unitRole: resolvedUnitRole, unitAnchorKey: resolvedAnchorKey,
                            unitContentMedia: resolvedUnitMedia)
    }
}
