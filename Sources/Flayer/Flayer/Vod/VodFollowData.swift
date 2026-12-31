import Foundation

/// Public only after the parent VOD switch and the corresponding opt-in are on.
public enum VodFollowError: String, Error, Equatable, Sendable {
    case disabled, invalidInput, notFound, ambiguous, noSources, unavailable, stale, storage, conflict, limit
}
public enum VodChartKind: String, Codable, Hashable, CaseIterable, Sendable {
    case calendar, popular, movies, tvSeries, variety
}
public enum VodFollowFeature: String, Codable, Sendable { case subscriptions, preferences, upgrades, upcoming, calendar, popular }
public struct VodFollowPreferences: Codable, Equatable, Sendable {
    public var preferredSourceID: UUID?
    public var preferredLine: String?
    public var minimumHeight: Int
    public var allowUpgrade: Bool
    public init(preferredSourceID: UUID? = nil, preferredLine: String? = nil, minimumHeight: Int = 0, allowUpgrade: Bool = false) {
        self.preferredSourceID = preferredSourceID
        self.preferredLine = preferredLine
        self.minimumHeight = minimumHeight
        self.allowUpgrade = allowUpgrade
    }
}
public struct VodFollowRecord: Codable, Equatable, Identifiable, Sendable {
    public let id: UUID
    public let title: String
    public let year: Int?
    public let season: Int?
    public let subscribedAt: Date
    public internal(set) var enabled = true
    public internal(set) var isUpcoming = false
    public internal(set) var resolvedYear: Int?
    public internal(set) var resolvedCard: String?
    public internal(set) var watchedThrough: Int
    public internal(set) var watchedLater: Set<Int> = []
    public internal(set) var knownEpisodes: Set<Int> = []
    public internal(set) var lastAvailableEpisodes: Set<Int> = []
    public internal(set) var preferences: VodFollowPreferences
    public internal(set) var lastSuccess: Date?
    public internal(set) var nextCheck: Date
    public internal(set) var failures = 0
    // Baseline facts only; never persist a provider URL, media locator, redirect or a probe payload.
    public internal(set) var previousEpisode: Int?
    public internal(set) var previousHeight: Int?
    public internal(set) var previousSourceID: UUID?
    public internal(set) var previousLine: String?
    public internal(set) var lastUpgrade: VodFollowUpgrade?
    public var nextEpisode: Int { watchedThrough + 1 }
    /// While episode N is still open, a quality observation may affect N+1, never the running N.
    var upgradeEpisode: Int? {
        guard let previousEpisode else { return nil }
        if previousEpisode == nextEpisode - 1 { return nextEpisode <= VodFollowState.maximumEpisodes ? nextEpisode : nil }
        guard previousEpisode == nextEpisode else { return nil }
        var candidate = previousEpisode + 1
        while candidate <= VodFollowState.maximumEpisodes && hasWatched(candidate) { candidate += 1 }
        return candidate <= VodFollowState.maximumEpisodes ? candidate : nil
    }
    var suggestedEpisode: Int { upgradeEpisode ?? nextEpisode }
    public var waitingForPremiere: Bool { knownEpisodes.isEmpty }
    public func hasWatched(_ episode: Int) -> Bool { episode > 0 && (episode <= watchedThrough || watchedLater.contains(episode)) }
    public var availableUnwatched: [Int] { lastAvailableEpisodes.filter { !hasWatched($0) }.sorted() }
    public var missingNumbers: [Int] {
        guard let high = knownEpisodes.max(), nextEpisode < high else { return [] }
        return (nextEpisode..<high).filter { !hasWatched($0) && !knownEpisodes.contains($0) }
    }
}
public struct VodFollowUpgrade: Codable, Equatable, Sendable {
    public let episode: Int
    public let sourceID: UUID
    public let line: String
    public let height: Int
    /// An opaque fingerprint, never a provider item locator or a media URL.
    public internal(set) var routeKey: String? = nil
}
public struct VodFollowEvent: Codable, Identifiable, Equatable, Sendable {
    public enum Kind: String, Codable, Sendable {
        case firstAvailable, episodesAdded, gapsFilled, qualityUpgrade

        var requiredFeature: VodFollowFeature {
            switch self {
            case .firstAvailable: .upcoming
            case .episodesAdded: .subscriptions
            case .gapsFilled: .preferences
            case .qualityUpgrade: .upgrades
            }
        }
    }
    public let id: UUID
    public let subscriptionID: UUID
    public let kind: Kind
    public let episodes: [Int]
    public let upgrade: VodFollowUpgrade?
    public let createdAt: Date

    func isVisible(allowing allows: (VodFollowFeature) -> Bool) -> Bool {
        guard allows(.subscriptions), allows(kind.requiredFeature) else { return false }
        switch kind {
        case .firstAvailable: return true
        case .episodesAdded, .gapsFilled: return !episodes.isEmpty
        case .qualityUpgrade: return upgrade != nil
        }
    }
}
public struct VodChartEntry: Equatable, Identifiable, Sendable {
    public let id: Int
    public let title: String
    public let originalTitle: String
    public let year: Int?
    /// Bangumi convention: Monday = 1 ... Sunday = 7; nil on the popularity chart.
    public let weekday: Int?
    public internal(set) var posterURL: URL?
    /// A validated TMDB image path, carried only by the in-memory chart page.
    public internal(set) var backdropPath: String?
    public internal(set) var score: Double?
    public internal(set) var rank: Int?

    init(id: Int, title: String, originalTitle: String, year: Int?, weekday: Int?) {
        self.id = id
        self.title = title
        self.originalTitle = originalTitle
        self.year = year
        self.weekday = weekday
    }
}
public struct VodChartPage: Equatable, Sendable {
    public let entries: [VodChartEntry]
    public let fetchedAt: Date
}
struct VodFollowState: Codable {
    static let maximumEpisodes = 4096
    static let maximumSubscriptions = 256
    var version = 1
    var subscriptionsEnabled = false
    // Missing from earlier v1 snapshots. Only true constitutes an opt-in.
    var systemNotificationsEnabled: Bool?
    var preferencesEnabled = false
    var upcomingEnabled = false
    var upgradesEnabled = false
    var calendarEnabled = false
    var popularEnabled = false
    var intervalHours = 6
    var records: [VodFollowRecord] = []
    var events: [VodFollowEvent] = []
    func allows(_ feature: VodFollowFeature) -> Bool {
        switch feature {
        case .subscriptions: return subscriptionsEnabled
        case .preferences: return preferencesEnabled
        case .upcoming: return upcomingEnabled
        case .upgrades: return upgradesEnabled
        case .calendar: return calendarEnabled
        case .popular: return popularEnabled
        }
    }
    static func plain(_ s: String, max: Int = 240) -> String? {
        let t = s.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !t.isEmpty, t.utf8.count <= max, !t.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains),
            !t.contains("://"), !t.contains("//"), !t.contains("\\"), !t.lowercased().hasPrefix("data:"),
            !t.lowercased().hasPrefix("magnet:")
        else { return nil }
        return t
    }
    static func valid(_ p: VodFollowPreferences) -> Bool {
        (0...8640).contains(p.minimumHeight) && (p.preferredLine == nil || plain(p.preferredLine!, max: 100) == p.preferredLine)
    }
    func validate() -> Bool {
        let max = Self.maximumEpisodes
        return version == 1 && (1...168).contains(intervalHours) && records.count <= Self.maximumSubscriptions && events.count <= 256
            && Set(records.map(\.id)).count == records.count
            && records.allSatisfy { r in
                Self.plain(r.title) == r.title && r.year.map { (1900...2200).contains($0) } != false
                    && r.season.map { (0...99).contains($0) } != false && (0...max).contains(r.watchedThrough)
                    && Self.valid(r.preferences) && r.lastAvailableEpisodes.isSubset(of: r.knownEpisodes)
                    && r.resolvedYear.map { (1900...2200).contains($0) } != false
                    && r.resolvedCard.map { Self.plain($0, max: 150) == $0 } != false
                    && r.knownEpisodes.allSatisfy { (1...max).contains($0) }
                    && r.watchedLater.allSatisfy { $0 > r.watchedThrough && $0 <= max } && (0...16).contains(r.failures)
                    && r.previousEpisode.map { (1...max).contains($0) } != false
                    && r.previousHeight.map { (1...8640).contains($0) } != false
                    && r.previousLine.map { Self.plain($0, max: 100) == $0 } != false
                    && r.lastUpgrade.map {
                        (1...max).contains($0.episode) && (1...8640).contains($0.height) && Self.plain($0.line, max: 100) == $0.line
                    } != false
            }
            && events.allSatisfy { e in
                records.contains { $0.id == e.subscriptionID } && e.episodes.count <= max
                    && e.episodes.allSatisfy { (1...max).contains($0) }
            }
    }
}

/// One explicit, revision-checked atomic snapshot. Loading a fresh or disabled library creates no file.
@MainActor final class VodFollowPersistence {
    private let url: URL?
    private var revision: Int64 = 0
    init(url: URL?) { self.url = url }
    func load() throws -> VodFollowState {
        guard let url, FileManager.default.fileExists(atPath: url.path) else { return .init() }
        do {
            let db = try SQLiteDatabase(path: url.path, readOnly: true)
            defer { db.close() }
            guard db.tableExists("vod_follow_snapshot") else { return .init() }
            guard
                let row = try db.query(
                    "SELECT revision,length(payload) AS bytes,CASE WHEN length(payload)<=2097152 THEN payload END AS payload FROM vod_follow_snapshot WHERE id=1"
                ).first
            else { return .init() }
            guard let data = row["payload"]?.dataValue, let rev = row["revision"]?.intValue, rev > 0 else {
                throw VodFollowError.storage
            }
            let state = try JSONDecoder().decode(VodFollowState.self, from: data)
            guard state.validate() else { throw VodFollowError.storage }
            revision = rev
            return state
        } catch { throw VodFollowError.storage }
    }
    func save(_ state: VodFollowState) throws {
        guard state.validate() else { throw VodFollowError.invalidInput }
        guard let url else { return }
        do {
            let data = try JSONEncoder().encode(state)
            guard data.count <= 2_097_152 else { throw VodFollowError.limit }
            try FileManager.default.createDirectory(
                at: url.deletingLastPathComponent(), withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            let db = try SQLiteDatabase(path: url.path)
            defer { db.close() }
            try db.transaction {
                try db.execute(
                    "CREATE TABLE IF NOT EXISTS vod_follow_snapshot(id INTEGER PRIMARY KEY CHECK(id=1),revision INTEGER NOT NULL,payload BLOB NOT NULL)"
                )
                let n =
                    revision == 0
                    ? try db.run("INSERT OR IGNORE INTO vod_follow_snapshot(id,revision,payload) VALUES(1,1,?)", [.blob(data)])
                    : try db.run(
                        "UPDATE vod_follow_snapshot SET revision=revision+1,payload=? WHERE id=1 AND revision=?",
                        [.blob(data), .integer(revision)])
                guard n == 1 else { throw VodFollowError.conflict }
            }
            revision += 1
        } catch let e as VodFollowError { throw e } catch { throw VodFollowError.storage }
    }
}
