import Foundation

/// What `media_identity` knows about one media row (written by the poster resolver).
public struct HomeIdentity: Equatable, Sendable {
    public var title: String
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

    public init(title: String, year: Int? = nil, season: Int? = nil, episode: Int? = nil, kind: MediaTitleKind = .unknown,
                guess: MediaKindGuess = .unknown, seriesKey: String = "", source: IdentitySource = .name, userLocked: Bool = false) {
        self.init(title: title, year: year, season: season, episode: episode, kind: kind, guess: guess, seriesKey: seriesKey,
                  sourceRaw: source.rawValue, userLocked: userLocked)
    }

    init(title: String, year: Int? = nil, season: Int? = nil, episode: Int? = nil, kind: MediaTitleKind = .unknown,
         guess: MediaKindGuess = .unknown, seriesKey: String = "", sourceRaw: String, userLocked: Bool = false) {
        self.title = title
        self.year = year
        self.season = season
        self.episode = episode
        self.kind = kind
        self.guess = guess
        self.seriesKey = seriesKey
        self.source = sourceRaw
        self.userLocked = userLocked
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

    public init(mediaID: Int64, url: URL, libraryTitle: String = "", duration: Double = 0, lastPlayed: Date, resumePosition: Double = 0,
                watched: Bool = false, identity: HomeIdentity? = nil) {
        self.mediaID = mediaID
        self.url = url
        self.libraryTitle = libraryTitle
        self.duration = duration
        self.lastPlayed = lastPlayed
        self.resumePosition = resumePosition
        self.watched = watched
        self.identity = identity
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
    }

    /// Played rows, most recent first. An unreadable library gives an empty list.
    public func rows(limit: Int = HomeLibraryReader.defaultRowLimit) -> [HomeMediaRow] {
        lock.lock(); defer { lock.unlock() }
        if database == nil { database = try? SQLiteDatabase(path: databaseURL.path) }
        guard let database else { return [] }
        statements += 1
        if Thread.isMainThread { mainThreadStatements += 1 }
        let result = try? database.query("""
            SELECT m.id AS id, m.path AS path, m.title AS title, m.duration AS duration, m.last_played AS last_played,
                   m.resume_position AS resume_position, m.watched AS watched,
                   i.title AS i_title, i.year AS i_year, i.season AS i_season, i.episode AS i_episode,
                   i.kind AS i_kind, i.guess AS i_guess, i.series_key AS i_series_key, i.source AS i_source,
                   a.user_locked AS a_user_locked
            FROM media m
            LEFT JOIN media_identity i ON i.media_id = m.id
            LEFT JOIN artwork a ON a.title_key = i.series_key AND i.series_key != ''
            WHERE m.last_played IS NOT NULL
            ORDER BY m.last_played DESC, m.id DESC LIMIT ?
            """, [.integer(Int64(max(1, limit)))])
        return (result ?? []).compactMap(Self.row(from:))
    }

    static func row(from values: [String: SQLiteValue]) -> HomeMediaRow? {
        guard let path = values["path"]?.stringValue, let id = values["id"]?.intValue,
              let played = values["last_played"]?.doubleValue, played > 0 else { return nil }
        var identity: HomeIdentity?
        let identityTitle = values["i_title"]?.stringValue ?? ""
        let identityKey = values["i_series_key"]?.stringValue ?? ""
        if !identityTitle.isEmpty || !identityKey.isEmpty {
            let sourceRaw = values["i_source"]?.stringValue ?? IdentitySource.name.rawValue
            let userLocked = (values["a_user_locked"]?.intValue ?? 0) != 0
            identity = HomeIdentity(title: identityTitle, year: values["i_year"]?.intValue.map(Int.init), season: values["i_season"]?.intValue.map(Int.init),
                                    episode: values["i_episode"]?.intValue.map(Int.init),
                                    kind: values["i_kind"]?.stringValue.flatMap(MediaTitleKind.init(rawValue:)) ?? .unknown,
                                    guess: values["i_guess"]?.stringValue.flatMap(MediaKindGuess.init(rawValue:)) ?? .unknown,
                                    seriesKey: identityKey, sourceRaw: sourceRaw, userLocked: userLocked)
        }
        return HomeMediaRow(mediaID: id, url: MediaLibrary.url(fromStored: path), libraryTitle: values["title"]?.stringValue ?? "",
                            duration: values["duration"]?.doubleValue ?? 0, lastPlayed: Date(timeIntervalSince1970: played),
                            resumePosition: values["resume_position"]?.doubleValue ?? 0, watched: (values["watched"]?.intValue ?? 0) != 0,
                            identity: identity)
    }
}
