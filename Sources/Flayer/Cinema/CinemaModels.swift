import CryptoKit
import Foundation

enum CinemaSourceKind: String, CaseIterable, Codable, Sendable {
    case localFolder, removableVolume, webDAV, quarkFS, oneDrive, googleDrive, mountedShare

    var isRemote: Bool {
        switch self {
        case .localFolder, .removableVolume, .mountedShare: false
        case .webDAV, .quarkFS, .oneDrive, .googleDrive: true
        }
    }
}

/// A source stores an existing share identifier, never request headers or signed URLs.
/// For removable volumes, path is relative to the volume root, never the mount point.
struct CinemaSource: Identifiable, Codable, Equatable, Sendable {
    typealias Kind = CinemaSourceKind
    let id: String
    var kind: Kind
    var name: String
    var path: String
    var volumeUUID: String?
    var volumeName: String?
    var shareID: String?
    var isOnline: Bool
    var itemID: String?
    /// An internal registration identity, distinct from the stable source ID. Older payloads decode with no identity.
    var registrationID: UUID?
    /// Last committed generation, not a timestamp derived from media modification dates.
    var lastScannedAt: Date?
    var relativePathOnVolume: String? { kind == .removableVolume ? path : nil }

    init(
        id: String = UUID().uuidString, kind: Kind, name: String, path: String,
        volumeUUID: String? = nil, volumeName: String? = nil, shareID: String? = nil,
        isOnline: Bool = true, itemID: String? = nil
    ) {
        self.id = id
        self.kind = kind
        self.name = name
        self.path = path
        self.volumeUUID = volumeUUID
        self.volumeName = volumeName
        self.shareID = shareID
        self.isOnline = isOnline
        self.itemID = itemID
    }
}

enum CinemaMediaCategory: String, CaseIterable, Codable, Sendable {
    case movie, series, anime, collection, documentary, creatorVideo, other
}

struct CinemaGenre: RawRepresentable, Identifiable, Hashable, Codable, Sendable, ExpressibleByStringLiteral {
    var id: String { rawValue }
    let rawValue: String
    init(rawValue: String) { self.rawValue = rawValue }
    init(_ value: String) { self.init(rawValue: value) }
    init(stringLiteral value: String) { self.init(rawValue: value) }
}

enum CinemaAvailability: Codable, Equatable, Sendable {
    case available
    case offlineVolume(volumeName: String)
    case unavailable
}

enum CinemaError: Error, LocalizedError, Codable, Equatable, Sendable {
    case invalidSource, invalidEntry, unsafePath, sourceUnavailable, staleSource
    case offlineVolume(volumeName: String)
    case scanLimitExceeded, incompleteScan, emptyScan, invalidRecord

    var errorDescription: String? {
        switch self {
        case .invalidSource: return FL("无效的影院来源")
        case .invalidEntry: return FL("无效的影院条目")
        case .unsafePath: return FL("文件路径不安全")
        case .sourceUnavailable: return FL("此来源暂时不可用")
        case .staleSource: return FL("来源已更改，请重新扫描")
        case .offlineVolume(let volumeName): return FL("请连接磁盘“\(verbatim: volumeName)”")
        case .scanLimitExceeded: return FL("已达到扫描上限，请选择更小的文件夹")
        case .incompleteScan: return FL("扫描未完成，已保留原有条目")
        case .emptyScan: return FL("未找到视频，已保留原有条目")
        case .invalidRecord: return FL("无法读取影院记录")
        }
    }
}

/// Metadata is untrusted. A display field is never a fallback place to put an action,
/// a playable URL, a bearer credential or a provider's arbitrary payload.
enum CinemaMetadata {
    static func text(_ candidate: String?, limit: Int = 512) -> String? {
        guard let candidate, !candidate.isEmpty else { return nil }
        let value = String(candidate.prefix(limit)).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !value.isEmpty, !value.utf8.contains(0),
              value.range(of: #"(?i)://|%3a%2f%2f|(?:bearer|authorization|cookie|access_token|api_key|token|signature|password|x-amz-signature)\s*[:= ]"#,
                          options: .regularExpression) == nil else { return nil }
        return value
    }

    static func poster(_ url: URL?) -> URL? {
        guard let url, url.absoluteString.utf8.count <= 8192,
              var parts = URLComponents(url: url, resolvingAgainstBaseURL: false),
              let scheme = parts.scheme?.lowercased(), ["http", "https"].contains(scheme),
              let host = parts.host, !host.isEmpty, host != "localhost", host != "::1", !host.hasPrefix("127."),
              text(parts.path, limit: 8192) != nil else { return nil }
        parts.user = nil
        parts.password = nil
        parts.query = nil
        parts.fragment = nil
        return parts.url
    }

    static func key(_ parts: String...) -> String {
        let input = parts.map { "\($0.utf8.count):\($0)" }.joined()
        return SHA256.hash(data: Data(input.utf8)).prefix(16).map { String(format: "%02x", $0) }.joined()
    }

    static func providerID(_ ids: [String: String], isFilm: Bool?) -> String? {
        for provider in ["tmdb", "imdb", "tvdb", "bangumi", "tvmaze"] {
            guard let id = ids[provider], !id.isEmpty, id.utf8.count < 64,
                  id.utf8.allSatisfy({ (48...57).contains($0) || (provider == "imdb" && $0 == 116) }) else { continue }
            if provider == "tmdb", let isFilm { return "tmdb:\(isFilm ? "movie" : "tv"):\(id)" }
            return "\(provider):\(id)"
        }
        return nil
    }
}

/// Intentionally not VodTitle: no offers, lines, endpoints, credentials or episode URLs.
struct CinemaVODSnapshot: Codable, Equatable, Sendable {
    let titleKey: String
    let title: String
    let year: Int?
    let season: Int?
    let isFilm: Bool
    let posterURL: URL?
    let overview: String?
    let remarks: String?
    let typeName: String?
    let area: String?
    let actors: String?
    let director: String?
    let preferredSourceID: UUID?
    let preferredSourceName: String?
    let vodID: String?
    let episodeCount: Int

    init(
        titleKey: String, title: String, year: Int? = nil, season: Int? = nil,
        isFilm: Bool = false, posterURL: URL? = nil, overview: String? = nil,
        remarks: String? = nil, typeName: String? = nil, area: String? = nil,
        actors: String? = nil, director: String? = nil, preferredSourceID: UUID? = nil,
        preferredSourceName: String? = nil, vodID: String? = nil, episodeCount: Int = 0
    ) {
        self.titleKey = CinemaMetadata.text(titleKey) ?? ""
        self.title = CinemaMetadata.text(title) ?? ""
        self.year = year
        self.season = season
        self.isFilm = isFilm
        self.posterURL = CinemaMetadata.poster(posterURL)
        self.overview = CinemaMetadata.text(overview, limit: 4096)
        self.remarks = CinemaMetadata.text(remarks)
        self.typeName = CinemaMetadata.text(typeName)
        self.area = CinemaMetadata.text(area)
        self.actors = CinemaMetadata.text(actors)
        self.director = CinemaMetadata.text(director)
        self.preferredSourceID = preferredSourceID
        self.preferredSourceName = CinemaMetadata.text(preferredSourceName)
        self.vodID = CinemaMetadata.text(vodID)
        self.episodeCount = max(0, episodeCount)
    }

    init(_ value: VodTitle, preferredOffer: VodOffer? = nil) {
        let offer = value.offers.first { $0.id == preferredOffer?.id } ?? value.offers.first
        self.init(titleKey: value.titleKey, title: value.title, year: value.year, season: value.season,
                  isFilm: value.isFilm, posterURL: value.posterURL ?? offer?.posterURL,
                  overview: value.overview ?? offer?.overview, remarks: value.remarks ?? offer?.remarks,
                  typeName: offer?.typeName, area: offer?.area, actors: offer?.actors, director: offer?.director,
                  preferredSourceID: offer?.source.id, preferredSourceName: offer?.source.name,
                  vodID: offer?.vodID, episodeCount: value.maxEpisodeCount)
    }
}

typealias CinemaVodSnapshot = CinemaVODSnapshot

/// No raw feed, media or original-page URL is part of this payload.
struct CinemaCreatorSnapshot: Codable, Equatable, Sendable {
    let feedID: UUID
    let feedName: String
    let itemID: String
    let title: String
    let date: Date?
    let hasMedia: Bool
    let canOpenOriginal: Bool

    init(feedID: UUID, feedName: String, itemID: String, title: String, date: Date? = nil,
         hasMedia: Bool, canOpenOriginal: Bool) {
        self.feedID = feedID
        self.feedName = CinemaMetadata.text(feedName) ?? ""
        self.itemID = CinemaMetadata.text(itemID) ?? ""
        self.title = CinemaMetadata.text(title) ?? ""
        self.date = date
        self.hasMedia = hasMedia
        self.canOpenOriginal = canOpenOriginal
    }

    init(feed: CreatorFeedListing, item: CreatorItemListing) {
        self.init(feedID: feed.id, feedName: feed.name, itemID: item.id, title: item.title,
                  date: item.date, hasMedia: item.hasMedia, canOpenOriginal: item.canOpenOriginal)
    }
}


/// One physical copy or one explicitly added metadata-only action. Watch values and
/// library attributes below are hydrated at read time, not a second history database.
struct CinemaEntry: Identifiable, Codable, Equatable, Sendable {
    let id: String
    var sourceID: String?
    var relativePath: String
    var mediaID: Int64?
    var title: String
    var year: Int?
    var season: Int?
    var episode: Int?
    var isFilm: Bool?
    var category: CinemaMediaCategory?
    var genres: [CinemaGenre]
    var posterURL: URL?
    var overview: String?
    var vod: CinemaVODSnapshot?
    var creator: CinemaCreatorSnapshot?
    var availability: CinemaAvailability
    var addedAt: Date
    var providerID: String?
    var identityKey: String?
    /// Hydrated by the existing library join; not written into the curated entry payload.
    var usedNFOIdentity: Bool?
    var storedPosterFacts: PosterLookupFacts?
    var watchProgress: Double?
    var lastPlayedAt: Date?
    var isFavorite: Bool
    /// The library's AUTOINCREMENT favorite row, hydrated only for the current snapshot.
    var favoriteRowID: Int64?
    var collectionIDs: [String]
    var collectionNames: [String]
    var stableURL: URL?
    var duration: Double
    var resumePosition: Double
    var watched: Bool
    var videoHeight: Int?
    var audioCodec: String?
    var hasHDR: Bool?

    var isAvailable: Bool {
        get { availability == .available }
        set { availability = newValue ? .available : .unavailable }
    }
    var isResumable: Bool {
        HomeRules.isResumable(position: resumePosition, duration: duration)
    }

    init(
        id: String, sourceID: String? = nil, relativePath: String = "", mediaID: Int64? = nil,
        title: String, year: Int? = nil, season: Int? = nil, episode: Int? = nil,
        isFilm: Bool? = nil, category: CinemaMediaCategory? = nil, genres: [CinemaGenre] = [],
        posterURL: URL? = nil, overview: String? = nil, vod: CinemaVODSnapshot? = nil,
        creator: CinemaCreatorSnapshot? = nil, isAvailable: Bool = true, addedAt: Date = Date(),
        providerID: String? = nil, identityKey: String? = nil, watchProgress: Double? = nil,
        lastPlayedAt: Date? = nil, isFavorite: Bool = false, collectionIDs: [String] = [],
        collectionNames: [String] = [], stableURL: URL? = nil, duration: Double = 0,
        resumePosition: Double = 0, watched: Bool = false, videoHeight: Int? = nil,
        audioCodec: String? = nil, hasHDR: Bool? = nil
    ) {
        self.id = id
        self.sourceID = sourceID
        self.relativePath = relativePath
        self.mediaID = mediaID
        self.title = title
        self.year = year
        self.season = season
        self.episode = episode
        self.isFilm = isFilm
        self.category = category
        self.genres = genres
        self.posterURL = posterURL
        self.overview = overview
        self.vod = vod
        self.creator = creator
        self.availability = isAvailable ? .available : .unavailable
        self.addedAt = addedAt
        self.providerID = providerID
        self.identityKey = identityKey
        self.watchProgress = watchProgress
        self.lastPlayedAt = lastPlayedAt
        self.isFavorite = isFavorite
        self.collectionIDs = collectionIDs
        self.collectionNames = collectionNames
        self.stableURL = stableURL
        self.duration = duration
        self.resumePosition = resumePosition
        self.watched = watched
        self.videoHeight = videoHeight
        self.audioCodec = audioCodec
        self.hasHDR = hasHDR
    }

    static func vod(_ snapshot: CinemaVODSnapshot) -> Self {
        let id = CinemaMetadata.key("vod", snapshot.titleKey, snapshot.preferredSourceID?.uuidString ?? "",
                                    snapshot.vodID ?? "")
        return Self(id: id, title: snapshot.title, year: snapshot.year, season: snapshot.season,
                    isFilm: snapshot.isFilm, posterURL: snapshot.posterURL, overview: snapshot.overview,
                    vod: snapshot, identityKey: snapshot.titleKey)
    }

    static func creator(_ snapshot: CinemaCreatorSnapshot) -> Self {
        Self(id: CinemaMetadata.key("creator", snapshot.feedID.uuidString, snapshot.itemID),
             title: snapshot.title, category: .creatorVideo, creator: snapshot,
             isAvailable: snapshot.hasMedia || snapshot.canOpenOriginal)
    }
}

/// The public value used by browsing code. Raw media/share URLs never belong here.
struct CinemaTitle: Identifiable, Codable, Equatable, Sendable {
    let id: String
    var title: String
    var year: Int?
    var category: CinemaMediaCategory
    /// The user's override, even when it happens to equal the inferred category.
    var customCategory: CinemaMediaCategory?
    var hasCustomCategory: Bool { customCategory != nil }
    var genres: [CinemaGenre]
    var entries: [CinemaEntry]
    var primaryEntryID: String?
    var posterURL: URL?
    var overview: String?
    var isPinned: Bool
    var tags: [String]
    var watchProgress: Double?
    var lastPlayedAt: Date?
    var isFavorite: Bool
    var addedAt: Date

    var memberFilms: [CinemaTitle]
    var badges: [String]

    var primaryEntry: CinemaEntry? {
        if let selected = entries.first(where: { $0.id == primaryEntryID && $0.isAvailable }) {
            return selected
        }
        return entries.first(where: \.isAvailable) ?? entries.first
    }
    /// Other copies of the selected *unit*, never the next episode or collection part.
    var alternateSources: [CinemaEntry] {
        guard let selected = primaryEntry else { return [] }
        if let film = memberFilms.first(where: { $0.entries.contains(where: { $0.id == selected.id }) }) {
            return film.alternateSources
        }
        return entries.filter { entry in
            guard entry.id != selected.id, entry.vod == nil, entry.creator == nil else { return false }
            if let episode = selected.episode, episode > 0 {
                return entry.episode == episode && (entry.season ?? 1) == (selected.season ?? 1)
            }
            return selected.isFilm != false && selected.season == nil && selected.episode == nil
                && category != .series && entry.season == nil && entry.episode == nil
        }
    }
    /// An explicit Cinema removal must not change the library's favorite flag.
    var excludesFavoriteFromMyList: Bool?
    var inMyList: Bool { isPinned || (isFavorite && excludesFavoriteFromMyList != true) }
    var latestFavoriteID: Int64? {
        entries.lazy.filter(\.isFavorite).compactMap(\.favoriteRowID).max()
    }
    var isAvailable: Bool { entries.contains(where: \.isAvailable) }
    var availability: CinemaAvailability { primaryEntry?.availability ?? .unavailable }
    var playableCount: Int { Self.episodeCount(in: entries.filter(\.isAvailable)) }
    var episodeCount: Int { Self.episodeCount(in: entries) }

    private static func episodeCount(in entries: [CinemaEntry]) -> Int {
        var seen = Set<String>()
        var count = 0
        for entry in entries {
            if let episode = entry.episode, episode > 0 {
                let key = "\(entry.season ?? 1):\(episode)"
                if !seen.insert(key).inserted { continue }
            }
            count += 1
        }
        return max(count, entries.compactMap(\.vod?.episodeCount).max() ?? 0)
    }

    init(
        id: String, title: String, year: Int? = nil, category: CinemaMediaCategory,
        genres: [CinemaGenre] = [], entries: [CinemaEntry], primaryEntryID: String? = nil,
        posterURL: URL? = nil, overview: String? = nil, isPinned: Bool = false,
        tags: [String] = [], watchProgress: Double? = nil, lastPlayedAt: Date? = nil,
        isFavorite: Bool = false, addedAt: Date? = nil,
        memberFilms: [CinemaTitle] = [], badges: [String] = []
    ) {
        self.id = id
        self.title = title
        self.year = year
        self.category = category
        self.genres = genres
        self.entries = entries
        self.primaryEntryID = primaryEntryID
        self.posterURL = posterURL
        self.overview = overview
        self.isPinned = isPinned
        self.tags = tags
        self.watchProgress = watchProgress
        self.lastPlayedAt = lastPlayedAt
        self.isFavorite = isFavorite
        self.memberFilms = memberFilms
        self.badges = badges
        self.addedAt = addedAt ?? entries.map(\.addedAt).max() ?? .distantPast
    }
}

struct CinemaHeroItem: Identifiable, Codable, Equatable, Sendable {
    var id: String { title.id }
    var title: CinemaTitle
}

/// Transient browsing state only. Unlike stored media filters this deliberately has no Codable conformance.
enum CinemaShelfScope: Equatable, Sendable {
    case continueWatching, creatorPicks, vodPicks
}

enum CinemaShelfKind: Codable, Equatable, Sendable {
    case continueWatching, myList, recentlyAdded, movies, series, anime, collections
    case creatorPicks, vodPicks, unwatched, other
    case genre(id: String, name: String)
    case source(id: String, name: String, kind: CinemaSourceKind)
}

struct CinemaShelf: Identifiable, Codable, Equatable, Sendable {
    let id: String
    var title: String
    var titles: [CinemaTitle]
    var kind: CinemaShelfKind

    init(id: String, title: String, titles: [CinemaTitle], kind: CinemaShelfKind? = nil) {
        self.id = id
        self.title = title
        self.titles = titles
        if let kind { self.kind = kind; return }
        switch id {
        case "continueWatching": self.kind = .continueWatching
        case "myList": self.kind = .myList
        case "recentlyAdded": self.kind = .recentlyAdded
        case "movies": self.kind = .movies
        case "series": self.kind = .series
        case "anime": self.kind = .anime
        case "collections": self.kind = .collections
        case "creatorPicks": self.kind = .creatorPicks
        case "vodPicks": self.kind = .vodPicks
        case "unwatched": self.kind = .unwatched
        default: self.kind = .other
        }
    }
}

struct CinemaHomeSnapshot: Codable, Equatable, Sendable {
    var heroCandidates: [CinemaHeroItem] = []
    var continueWatching: [CinemaTitle] = []
    var shelves: [CinemaShelf] = []
    var allTitles: [CinemaTitle] = []
}

enum CinemaSortOrder: String, CaseIterable, Codable, Sendable {
    case recentlyAdded, recentlyPlayed, title, year
}

struct CinemaFilter: Codable, Equatable, Sendable {
    var category: CinemaMediaCategory?
    var genre: CinemaGenre?
    var query: String = ""
    var sortOrder: CinemaSortOrder = .recentlyAdded
}

struct CinemaTitlePreference: Codable, Equatable, Sendable {
    let titleID: String
    var isPinned: Bool = false
    var category: CinemaMediaCategory?
    var tags: [String] = []
    /// A missing override keeps older records' automatic favorite membership.
    var excludesFavoriteFromMyList: Bool? = nil
    /// A later favorite must win even if Cinema was closed throughout the off/on transition.
    var excludedThroughFavoriteID: Int64? = nil

    func exclusion(for title: CinemaTitle) -> Bool? {
        guard title.isFavorite, excludesFavoriteFromMyList == true else { return nil }
        if let prior = excludedThroughFavoriteID, let current = title.latestFavoriteID, current > prior { return nil }
        return true
    }
    var inMyList: Bool {
        get { isPinned }
        set { isPinned = newValue }
    }
    var customCategory: CinemaMediaCategory? {
        get { category }
        set { category = newValue }
    }
    var customTags: [String] {
        get { tags }
        set { tags = newValue }
    }
}

struct CinemaCatalogInput: Codable, Equatable, Sendable {
    var sources: [CinemaSource] = []
    var entries: [CinemaEntry] = []
    var preferences: [String: CinemaTitlePreference] = [:]
    var excludedIDs: Set<String> = []
}


extension CinemaTitle {
    /// The existing detail/playback contract requires real stable file addresses. A
    /// metadata-only VOD or creator action must go through its owner, not a fake URL.
    func asHomeTitle() -> HomeTitle? {
        if !memberFilms.isEmpty {
            let available = memberFilms.compactMap { child -> HomeMemberFilm? in
                guard let mapped = child.asHomeTitle() else { return nil }
                let provider = child.primaryEntry?.providerID
                let movieID = provider?.hasPrefix("tmdb:movie:") == true ? provider?.split(separator: ":").last.map(String.init) : nil
                return HomeMemberFilm(title: mapped, matchedTitle: child.title, matchedYear: child.year, tmdbMovieID: movieID)
            }
            let selected = memberFilms.first { child in child.entries.contains(where: { $0.id == primaryEntryID }) }
            guard var anchor = selected?.asHomeTitle() ?? available.first?.title else { return nil }
            anchor.collectionTargetPartTitle = anchor.displayTitle
            anchor.displayTitle = title
            anchor.memberFilms = available
            anchor.isCollection = true
            anchor.collectionPartCount = memberFilms.count
            anchor.collectionID = entries.lazy.flatMap(\.collectionIDs).first
            anchor.collectionName = title
            anchor.caption = .collection(count: memberFilms.count)
            return anchor
        }

        let ordered = entries.filter { $0.isAvailable && $0.vod == nil && $0.creator == nil && $0.stableURL != nil }
            .sorted {
                let left = $0.lastPlayedAt ?? .distantPast, right = $1.lastPlayedAt ?? .distantPast
                return left == right ? $0.id < $1.id : left > right
            }
        guard let primary = ordered.first(where: { $0.id == primaryEntryID })
            ?? ordered.first(where: \.isResumable) ?? ordered.first else { return nil }
        let key = primary.identityKey.flatMap { $0.isEmpty ? nil : $0 }
            ?? MediaTitleParser.titleKey(title: title, year: year)

        func item(_ entry: CinemaEntry) -> HomeItem? {
            guard let url = entry.stableURL else { return nil }
            let generated = Int64(CinemaMetadata.key(entry.id).prefix(15), radix: 16) ?? 0
            return HomeItem(id: entry.mediaID ?? (-1 - generated), url: url, title: entry.title,
                            season: entry.season, episode: entry.episode, duration: entry.duration,
                            resumePosition: entry.resumePosition, watched: entry.watched,
                            lastPlayed: entry.lastPlayedAt ?? .distantPast, sourceKey: entry.identityKey ?? key)
        }
        guard var resume = item(primary) else { return nil }
        // The builder computed this fraction for the selected episode/film only.
        // Never transfer another episode's history or revive an older unfinished copy.
        if let fraction = watchProgress, fraction.isFinite, fraction > 0, fraction <= 1 {
            if fraction == 1 {
                resume.resumePosition = 0
                resume.watched = true
            } else if resume.duration > 0 {
                resume.resumePosition = fraction * resume.duration
                resume.watched = false
            }
        }
        let items = ordered.compactMap { entry -> HomeItem? in
            if entry.id == primary.id { return resume }
            let sameFilm = primary.isFilm == true && entry.isFilm == true
            let sameEpisode = primary.episode != nil && primary.episode == entry.episode
                && (primary.season ?? 1) == (entry.season ?? 1)
            if sameFilm || sameEpisode { return nil }
            return item(entry)
        }
        let series = category == .series || (category != .collection &&
            (primary.isFilm == false || primary.episode != nil || primary.season != nil))
        let caption: HomeCaption
        if series {
            caption = resume.isResumable ? .episode(season: resume.season, episode: resume.episode) : .episodeCount(episodeCount)
        } else {
            caption = year.map(HomeCaption.year) ?? .none
        }
        let unfinished = items.contains(where: \.isResumable)
        let finished = !unfinished && items.contains(where: \.isWatched)
        let progress = resume.isResumable && resume.duration > 0
            ? min(1, resume.resumePosition / resume.duration) : (finished ? 1.0 : 0.0)
        let keys = [key] + Set(ordered.compactMap(\.identityKey)).subtracting(["", key]).sorted()
        return HomeTitle(key: key, memberKeys: keys, displayTitle: title, kind: series ? .series : .film,
                         guess: category == .anime ? .anime : (series ? .series : .film), year: year,
                         items: items, resumeItem: resume, lastPlayed: items.first?.lastPlayed ?? .distantPast,
                         progress: progress, isFinished: finished, isUnfinished: unfinished,
                         remainingSeconds: resume.isResumable && resume.duration > 0 ? resume.duration - resume.resumePosition : nil,
                         caption: caption, canReveal: items.allSatisfy { $0.url.isFileURL },
                         collectionID: primary.collectionIDs.first, collectionName: primary.collectionNames.first)
    }
}
