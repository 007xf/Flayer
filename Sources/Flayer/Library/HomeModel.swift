import Foundation

// MARK: - Rules

/// The rules of the home screen that are plain functions: what counts as resumable, when the wall is "few", and the
/// remaining-time text.
public enum HomeRules {
    /// A saved position at or below this is not offered for resuming (the open path ignores it too).
    public static let resumeThreshold = 5.0
    /// A saved position this close to the end (or past it) starts from the beginning when the file is opened.
    public static let endMargin = 8.0

    /// Whether a saved position is one the player really resumes from: more than `resumeThreshold` seconds in, and not
    /// within `endMargin` seconds of the end. An unknown duration (0) does not rule a position out. This is the rule of
    /// `FlayerSession.resolveStartTime`; a position the player writes when a file ends is 0, and `saveResumePosition`
    /// turns a position at 95 % of a file longer than 30 s into "watched" with position 0.
    public static func isResumable(position: Double, duration: Double) -> Bool {
        guard position.isFinite, position > resumeThreshold else { return false }
        return duration <= 0 || position < duration - endMargin
    }

    /// The wall is "few" when it would fill at most half a row of `columns` tiles. The design mock-up shows three tiles
    /// at six columns in this state, so exactly half counts. An empty wall is few as well.
    public static func isFewTitles(wallCount: Int, columns: Int) -> Bool {
        wallCount * 2 <= max(columns, 1)
    }

    /// "剩余 12 分钟", "剩余 1 小时 2 分钟", "剩余不到 1 分钟". The seconds left are rounded up to whole minutes; a whole number of
    /// hours has no minutes part; nothing left (0 or less, or not a number) has no text.
    public static func remainingText(seconds: Double) -> String? {
        guard seconds.isFinite, seconds > 0 else { return nil }
        if seconds < 60 { return FL("剩余不到 1 分钟") }
        let minutes = Int((seconds / 60).rounded(.up))
        if minutes < 60 { return FL("剩余 \(minutes) 分钟") }
        let hours = minutes / 60, rest = minutes % 60
        return rest == 0 ? FL("剩余 \(hours) 小时") : FL("剩余 \(hours) 小时 \(rest) 分钟")
    }
}

// MARK: - Title

/// The line under a tile (and the first part of the hero's meta line).
public enum HomeCaption: Equatable, Sendable {
    case none
    /// A film: its year.
    case year(Int)
    /// A series that is not finished: where it will resume. A missing part is left out.
    case episode(season: Int?, episode: Int?)
    /// A series that is finished: how many episodes were played.
    case episodeCount(Int)

    public var text: String {
        switch self {
        case .none: return ""
        case .year(let year): return String(year)
        case .episode(let season, let episode):
            switch (season, episode) {
            case let (season?, episode?): return FL("第 \(season) 季 · 第 \(episode) 集")
            case let (nil, episode?): return FL("第 \(episode) 集")
            case let (season?, nil): return FL("第 \(season) 季")
            case (nil, nil): return ""
            }
        case .episodeCount(let count): return count == 1 ? FL("1 集") : FL("\(count) 集")
        }
    }
}

/// One played file of a title.
public struct HomeItem: Equatable, Sendable, Identifiable {
    public var id: Int64
    public var url: URL
    public var title: String
    public var season: Int?
    public var episode: Int?
    public var duration: Double
    public var resumePosition: Double
    public var watched: Bool
    public var lastPlayed: Date

    public var isResumable: Bool { HomeRules.isResumable(position: resumePosition, duration: duration) }
}

public enum HomeTitleKind: Equatable, Sendable {
    case film, series
}

/// A film, or all the played episodes of one series, as one tile.
public struct HomeTitle: Equatable, Sendable, Identifiable {
    /// The artwork key: what the poster resolver stores the poster under (for a merged series, the key that carries the year).
    public var key: String
    /// Every key that was folded into this title (just `key` unless keys that differ only by a year were merged).
    public var memberKeys: [String]
    public var id: String { key }
    public var displayTitle: String
    public var kind: HomeTitleKind
    public var guess: MediaKindGuess
    public var year: Int?
    /// Played files, most recent first.
    public var items: [HomeItem]
    /// The file the title resumes: the most recent resumable one, otherwise the most recently played.
    public var resumeItem: HomeItem
    public var lastPlayed: Date
    /// 0...1: how far the resumable file is (1 when the title is finished, 0 when nothing is resumable and it is not finished).
    public var progress: Double
    /// Nothing is left to resume and at least one file was watched to the end.
    public var isFinished: Bool
    /// At least one file can be resumed: the title belongs in 继续观看.
    public var isUnfinished: Bool
    /// Seconds left of the resumable file (nil when nothing is resumable or its duration is unknown).
    public var remainingSeconds: Double?
    public var caption: HomeCaption
    /// The files are on this Mac (the first of them can be shown in Finder).
    public var canReveal: Bool

    public var captionText: String { caption.text }

    /// "剩余 12 分钟" and the like; nil when there is nothing to say.
    public var remainingText: String? { remainingSeconds.flatMap(HomeRules.remainingText(seconds:)) }

    /// The hero's meta line: the caption, then the time left, joined with " · ".
    public var metaLine: String {
        [captionText, remainingText ?? ""].filter { !$0.isEmpty }.joined(separator: " · ")
    }

    /// Where "resume" starts: the saved position when the file is resumable, otherwise the start.
    public var resumeStartTime: Double? { resumeItem.isResumable ? resumeItem.resumePosition : nil }

    /// The files in the order the poster resolver looks at them (the file that resumes first, then the most recent).
    public var artworkItems: [ArtworkItem] {
        let ordered = [resumeItem] + items.filter { $0.id != resumeItem.id }
        return ordered.prefix(ArtworkIdentifier.maximumItems).map { ArtworkItem(mediaID: $0.id, url: $0.url, libraryTitle: $0.title) }
    }

    public var mediaIDs: [Int64] { items.map(\.id) }
}

// MARK: - Model

/// What the home screen shows, prepared off the main actor from one read of the library.
public struct HomeModel: Equatable, Sendable {
    /// The most recent unfinished title, or nil.
    public var hero: HomeTitle?
    /// 接着看: the other unfinished titles, most recent first (at most `HomeModelBuilder.maximumContinueTitles`, the five of the widest strip; the view shows as many as fit).
    public var continueWatching: [HomeTitle]
    /// 最近播放: every title by most recent play, without the hero's.
    public var wall: [HomeTitle]
    /// Every title by most recent play (the 最近播放 page shows this, with no hero).
    public var allTitles: [HomeTitle]

    public static let empty = HomeModel(hero: nil, continueWatching: [], wall: [], allTitles: [])

    /// Nothing was ever played that can still be shown: the first-launch state.
    public var isEmpty: Bool { allTitles.isEmpty }

    public func title(forKey key: String) -> HomeTitle? { allTitles.first { $0.key == key || $0.memberKeys.contains(key) } }
}

// MARK: - Builder

/// Turns the played rows into the model: titles, the three lists, captions and progress. Pure apart from the two
/// existence checks it is given.
public struct HomeModelBuilder: Sendable {
    public static let maximumTitles = 120
    public static let maximumContinueTitles = 5
    /// Added to the key of a film whose title key is also the key of a series. The key is also the poster's key, so the two get
    /// separate pictures; a film key that carries it keeps it afterwards (its stored identification says so).
    public static let filmKeySuffix = "#film"

    public var fileExists: @Sendable (URL) -> Bool
    public var acceptsRemote: @Sendable (URL) -> Bool

    /// `fileExists` decides which local files are still there; `acceptsRemote` which non-file addresses are files of a remote drive.
    public init(fileExists: @escaping @Sendable (URL) -> Bool = { FileManager.default.fileExists(atPath: $0.path) },
                acceptsRemote: @escaping @Sendable (URL) -> Bool = { RemoteDriveRegistry.live.owns($0) }) {
        self.fileExists = fileExists
        self.acceptsRemote = acceptsRemote
    }

    private struct Prepared {
        var row: HomeMediaRow
        var key: String
        var title: String
        var year: Int?
        var season: Int?
        var episode: Int?
        var isSeries: Bool
        var guess: MediaKindGuess
    }

    private struct Group {
        var key: String
        var members: [String]
        var items: [Prepared]
        var isSeries: Bool { items.contains { $0.isSeries } }
    }

    /// `rows` must be most recent first, as the reader returns them.
    public func build(rows: [HomeMediaRow]) -> HomeModel {
        var groups: [Group] = []
        var index: [String: Int] = [:]
        let prepared = rows.compactMap(prepareSource)
        // A film and a series with the same cleaned title (and year) are two titles: the film takes a key of its own.
        let seriesKeys = Set(prepared.filter(\.isSeries).map(\.key))
        for var item in prepared {
            if !item.isSeries, seriesKeys.contains(item.key), !item.key.hasSuffix(Self.filmKeySuffix) { item.key += Self.filmKeySuffix }
            if let at = index[item.key] {
                groups[at].items.append(item)
            } else {
                index[item.key] = groups.count
                groups.append(Group(key: item.key, members: [item.key], items: [item]))
            }
        }
        var titles = Self.merged(groups).map(Self.title(from:))
        titles.sort { $0.lastPlayed > $1.lastPlayed }
        if titles.count > Self.maximumTitles { titles = Array(titles.prefix(Self.maximumTitles)) }
        let unfinished = titles.filter(\.isUnfinished)
        let hero = unfinished.first
        return HomeModel(hero: hero, continueWatching: Array(unfinished.dropFirst().prefix(Self.maximumContinueTitles)),
                         wall: titles.filter { $0.key != hero?.key }, allTitles: titles)
    }

    private func prepareSource(_ row: HomeMediaRow) -> Prepared? {
        if row.url.isFileURL {
            return !LibraryItem(url: row.url).isAudio && fileExists(row.url) ? Self.prepare(row) : nil
        }
        if acceptsRemote(row.url) { return Self.prepare(row) }
        // A saved position establishes that the network source actually played on demand.
        // Pages named "watch" on different sites still have distinct rows and tiles.
        guard HomeRules.isResumable(position: row.resumePosition, duration: row.duration), !LibraryItem(url: row.url).isAudio,
              MediaPersistence.resumeSource(MediaSource(url: row.url, kind: .url))?.url == row.url ||
                MediaPersistence.canonicalWebVideoURL(row.url) == row.url else { return nil }
        let title = row.libraryTitle.isEmpty ? row.url.lastPathComponent : row.libraryTitle
        return Prepared(row: row, key: "network-\(row.mediaID)", title: title, year: nil, season: nil,
                        episode: nil, isSeries: false, guess: .unknown)
    }

    static let networkKeyPrefix = "network-"

    static func isNetworkKey(_ key: String) -> Bool {
        key.hasPrefix(networkKeyPrefix)
    }

    /// Whether `storedKey` is a legitimate alias of `parsed` (exact key, `#film` collision suffix for a non-series,
    /// or a year-less series folded into a dated series key).
    static func isLegitimateSeriesKeyAlias(storedKey: String, parsed: ParsedMediaTitle) -> Bool {
        let freshKey = parsed.titleKey
        guard !freshKey.isEmpty, !storedKey.isEmpty, !isNetworkKey(storedKey) else { return false }
        if storedKey == freshKey { return true }
        let isSeries = [.episode, .special, .seriesFolder].contains(parsed.kind)
        if !isSeries, storedKey == freshKey + filmKeySuffix { return true }
        if isSeries, !freshKey.contains("|"), storedKey.hasPrefix(freshKey + "|") {
            let suffix = storedKey.dropFirst(freshKey.count + 1)
            if suffix.count == 4, suffix.allSatisfy({ $0.isASCII && $0.isNumber }) { return true }
        }
        return false
    }

    /// True when a stored `media_identity` row should be replaced by a fresh parse of the file name.
    /// Identities from an NFO file, another non-name source, or locked by the user keep their key,
    /// unless the stored key is a transient `network-…` key on a URL that is now owned.
    static func shouldHealStoredIdentity(storedKey: String, sourceRaw: String, userLocked: Bool, parsed: ParsedMediaTitle) -> Bool {
        if isNetworkKey(storedKey) { return true }
        guard !userLocked, sourceRaw == IdentitySource.name.rawValue else { return false }
        guard !parsed.titleKey.isEmpty else { return false }
        return !isLegitimateSeriesKeyAlias(storedKey: storedKey, parsed: parsed)
    }

    private static func prepare(_ row: HomeMediaRow) -> Prepared {
        let fallbackTitle = row.libraryTitle.isEmpty ? row.url.deletingPathExtension().lastPathComponent : row.libraryTitle
        let parsed = row.url.isFileURL ? MediaTitleParser.parse(url: row.url) : MediaTitleParser.parse(path: row.url.path)
        if let identity = row.identity,
           !shouldHealStoredIdentity(storedKey: identity.seriesKey, sourceRaw: identity.source, userLocked: identity.userLocked, parsed: parsed) {
            let title = identity.title.isEmpty ? fallbackTitle : identity.title
            var key = identity.seriesKey
            if key.isEmpty { key = MediaTitleParser.titleKey(title: title, year: identity.year) }
            if key.isEmpty { key = ArtworkIdentifier.fallbackKey(forTitle: title) }
            return Prepared(row: row, key: key, title: title, year: identity.year, season: identity.season, episode: identity.episode,
                            isSeries: [.episode, .special, .seriesFolder].contains(identity.kind), guess: identity.guess)
        }
        let title = parsed.title.isEmpty ? fallbackTitle : parsed.title
        var key = parsed.titleKey
        if key.isEmpty { key = ArtworkIdentifier.fallbackKey(forTitle: title) }
        return Prepared(row: row, key: key, title: title, year: parsed.year, season: parsed.season, episode: parsed.episode,
                        isSeries: [.episode, .special, .seriesFolder].contains(parsed.kind), guess: parsed.kindGuess)
    }

    /// Keys of the same series that differ only by a year that some files carry and others lack are one title: the files
    /// without a year join the group that has one. Only when exactly one year occurs for that series (two different years
    /// may be two series), and only for groups of episodes.
    private static func merged(_ groups: [Group]) -> [Group] {
        func base(_ key: String) -> String { String(key.split(separator: "|", maxSplits: 1, omittingEmptySubsequences: false).first ?? "") }
        var byBase: [String: [Int]] = [:]
        for (at, group) in groups.enumerated() where group.isSeries { byBase[base(group.key), default: []].append(at) }
        var absorbed = Set<Int>()
        var result = groups
        for (name, members) in byBase where members.count > 1 {
            let dated = members.filter { groups[$0].key != name }
            let plain = members.filter { groups[$0].key == name }
            guard dated.count == 1, let target = dated.first, plain.count == 1, let source = plain.first else { continue }
            result[target].items = (result[target].items + groups[source].items).sorted(by: newestFirst)
            result[target].members.append(name)
            absorbed.insert(source)
        }
        return result.enumerated().filter { !absorbed.contains($0.offset) }.map(\.element)
    }

    private static func newestFirst(_ a: Prepared, _ b: Prepared) -> Bool {
        a.row.lastPlayed != b.row.lastPlayed ? a.row.lastPlayed > b.row.lastPlayed : a.row.mediaID > b.row.mediaID
    }

    private static func title(from group: Group) -> HomeTitle {
        let items = group.items
        let isSeries = group.isSeries
        let homeItems = items.map { entry in
            HomeItem(id: entry.row.mediaID, url: entry.row.url, title: entry.row.libraryTitle, season: entry.season, episode: entry.episode,
                     duration: entry.row.duration, resumePosition: entry.row.resumePosition, watched: entry.row.watched, lastPlayed: entry.row.lastPlayed)
        }
        let resumeIndex = homeItems.firstIndex(where: \.isResumable)
        let resume = homeItems[resumeIndex ?? 0]
        let resumeEntry = items[resumeIndex ?? 0]
        let unfinished = resumeIndex != nil
        let finished = !unfinished && homeItems.contains(where: \.watched)
        var progress = 0.0
        var remaining: Double?
        if unfinished, resume.duration > 0 {
            progress = min(max(resume.resumePosition / resume.duration, 0), 1)
            remaining = resume.duration - resume.resumePosition
        } else if finished {
            progress = 1
        }
        let year = resumeEntry.year ?? items.compactMap(\.year).first
        let caption: HomeCaption
        if !isSeries {
            caption = year.map(HomeCaption.year) ?? .none
        } else if unfinished, resume.season != nil || resume.episode != nil {
            caption = .episode(season: resume.season, episode: resume.episode)
        } else {
            caption = .episodeCount(homeItems.count)
        }
        return HomeTitle(key: group.key, memberKeys: group.members, displayTitle: items[0].title, kind: isSeries ? .series : .film,
                         guess: items.map(\.guess).first { $0 != .unknown } ?? .unknown, year: year, items: homeItems, resumeItem: resume,
                         lastPlayed: homeItems[0].lastPlayed, progress: progress, isFinished: finished, isUnfinished: unfinished,
                         remainingSeconds: remaining, caption: caption, canReveal: resume.url.isFileURL)
    }
}
