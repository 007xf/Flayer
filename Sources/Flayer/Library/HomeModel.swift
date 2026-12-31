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

    /// The single watched predicate shared by Home, detail headers, file/episode rows, and drive items (070-decision §6).
    /// A re-watched item with a resumable position is in progress, never watched.
    public static func isWatched(watched: Bool, position: Double, duration: Double) -> Bool {
        watched && !isResumable(position: position, duration: duration)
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
    /// A season-0 special that is not finished: "特别篇", optionally followed by an episode/decimal label or parsed title/tag.
    case special(episode: Int? = nil, fractionalEpisode: String? = nil, detail: String? = nil)
    /// A series whose most recently played resumable item is one of its member films: "剧场版 · <film title>".
    case seriesFilm(title: String)
    /// A series that is finished: how many episodes were played.
    case episodeCount(Int)
    /// A film collection tile: how many distinct owned parts belong to it (`合集 · N 部`, 070-decision §5, UI spec §6).
    case collection(count: Int)

    public var text: String {
        switch self {
        case .none: return ""
        case .year(let year): return String(year)
        case .episode(let season, let episode):
            switch (season, episode) {
            case let (0?, episode?): return FL("特别篇") + " · " + FL("第 \(episode) 集")
            case (0?, nil): return FL("特别篇")
            case let (season?, episode?): return FL("第 \(season) 季 · 第 \(episode) 集")
            case let (nil, episode?): return FL("第 \(episode) 集")
            case let (season?, nil): return FL("第 \(season) 季")
            case (nil, nil): return ""
            }
        case .special(let episode, let fractionalEpisode, let detail):
            let base = FL("特别篇")
            if let episode {
                return base + " · " + FL("第 \(episode) 集")
            }
            if let fractionalEpisode, !fractionalEpisode.isEmpty {
                return base + " · " + FL("第 \(verbatim: fractionalEpisode) 集")
            }
            if let detail {
                let cleaned = detail.trimmingCharacters(in: .whitespacesAndNewlines)
                if !cleaned.isEmpty, cleaned != base, cleaned != "特别篇" {  // l10n-ignore: deduplicates filename tag against localized specials label
                    return base + " · " + cleaned
                }
            }
            return base
        case .seriesFilm(let title):
            let base = FL("剧场版", context: "film")
            let cleaned = title.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !cleaned.isEmpty else { return base }
            if cleaned.hasPrefix(base) { return cleaned }
            return base + " · " + cleaned
        case .episodeCount(let count): return count == 1 ? FL("1 集") : FL("\(count) 集")
        case .collection(let count): return FL("合集 · \(count) 部")
        }
    }
}

/// A film attached to a Home series (automatically by folder/title rules or manually via `media_placement`),
/// or one owned distinct part of a Home film collection (070-decision §5).
/// Stored separately from `HomeTitle.items` / `memberKeys` / `artworkItems` so the tile key, poster, and TMDB lookup stay clean.
public struct HomeMemberFilm: Equatable, Sendable, Identifiable {
    public var title: HomeTitle
    public var isManual: Bool
    /// Explicit matched title from `artwork.matched_title` when present; nil avoids exposing a raw filename stem.
    public var matchedTitle: String?
    /// Explicit matched year from `artwork.matched_year` when present; nil avoids leaking a filename-parsed year.
    public var matchedYear: Int?
    /// Release date from `film_collection_member` (YYYY-MM-DD), used to order collection parts without network calls.
    public var releaseDate: String?
    /// TMDB movie ID from `film_collection_member` (used on collection detail pages even when `artwork` is trimmed or user-imaged).
    public var tmdbMovieID: String?
    public var id: String { title.key }

    public init(title: HomeTitle, isManual: Bool = false, matchedTitle: String? = nil, matchedYear: Int? = nil,
                releaseDate: String? = nil, tmdbMovieID: String? = nil) {
        self.title = title
        self.isManual = isManual
        self.matchedTitle = matchedTitle
        self.matchedYear = matchedYear
        self.releaseDate = releaseDate
        self.tmdbMovieID = tmdbMovieID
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
    /// Original pre-fold key of this item (empty for legacy call sites). Used to order the display key's own files first for poster runs.
    public var sourceKey: String = ""

    public var isResumable: Bool { HomeRules.isResumable(position: resumePosition, duration: duration) }
    public var isWatched: Bool { HomeRules.isWatched(watched: watched, position: resumePosition, duration: duration) }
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
    /// Franchise films folded into this series (empty for standalone films). Strictly separate from `items` and `memberKeys`.
    public var memberFilms: [HomeMemberFilm] = []
    /// Non-nil when `resumeItem` belongs to one of `memberFilms` (resumed more recently than any resumable episode).
    public var resumesMemberFilmKey: String? = nil
    /// True when the tile or split unit is locked by the user (user-chosen image, hand match, or locked unit decision).
    /// A tile folded from several keys by online entry (decision 4) is locked when any online-folded member is, so restore on it
    /// reaches `key` and every key in `onlineFoldedMemberKeys` (`FlayerHomeService.restoreAutomaticPoster` does).
    public var isUserLocked: Bool = false
    /// Additional keys absorbed by Pass 3 (online-entry fold, decision 4) — distinct from Pass 1 year-less and A2 alias keys in `memberKeys`.
    public var onlineFoldedMemberKeys: [String] = []
    /// Keys absorbed by Pass 2 (A2 numeric-unit season aliases) — kept out of `artworkItems` so tile-wide locks never erase their alias season mapping.
    public var aliasMemberKeys: [String] = []
    /// All keys belonging to groups absorbed by Pass 3 (including their own Pass 1 year-less and Pass 2 alias members),
    /// kept out of `artworkItems` so the winner's poster runs never rewrite absorbed keys' `media_identity.series_key` (N3).
    public var absorbedFoldedKeys: [String] = []
    /// True when this tile folds two or more distinct owned films of one TMDB movie collection (070-decision §5).
    /// `key` stays a real part's key (never synthetic) and `kind` stays `.film`.
    public var isCollection: Bool = false
    /// TMDB collection ID (set on collection tiles and on standalone-opted-out films that belong to a collection).
    public var collectionID: String? = nil
    /// Localized collection name (set on collection tiles and on standalone-opted-out films that belong to a collection).
    public var collectionName: String? = nil
    /// Number of distinct owned films folded into this collection tile (0 when not a collection).
    public var collectionPartCount: Int = 0
    /// Display title of the part that `继续播放` targets on a collection tile (for hero / 接着看 meta line `合集 · <part>`).
    public var collectionTargetPartTitle: String? = nil
    /// True when this film tile has an explicit `.standalone` `media_placement` keeping it out of folds.
    public var hasStandalonePlacement: Bool = false

    /// Non-nil when this tile represents a split-off series sub-unit (`K#sN`).
    public var unitScope: SeriesUnitScope? { SeriesUnitScope.parse(key) }
    /// True when this tile is a split-off series sub-unit (`K#sN`).
    public var isSplitUnit: Bool { unitScope != nil }
    /// True when a plain film tile was kept out of a collection via `.standalone` and may offer `恢复自动判断` (UI spec §6).
    public var canRestoreCollectionMembership: Bool { !isCollection && hasStandalonePlacement && collectionID != nil }

    public var captionText: String { caption.text }

    /// "剩余 12 分钟" and the like; nil when there is nothing to say.
    public var remainingText: String? { remainingSeconds.flatMap(HomeRules.remainingText(seconds:)) }

    /// The hero's meta line: for a collection tile `合集 · <target part>` plus remaining time; otherwise caption + remaining time.
    public var metaLine: String {
        if isCollection,
           let target = collectionTargetPartTitle?.trimmingCharacters(in: .whitespacesAndNewlines),
           !target.isEmpty {
            let lead = FL("合集 · \(verbatim: target)")
            return [lead, remainingText ?? ""].filter { !$0.isEmpty }.joined(separator: " · ")
        }
        return [captionText, remainingText ?? ""].filter { !$0.isEmpty }.joined(separator: " · ")
    }

    /// Where "resume" starts: the saved position when the file is resumable, otherwise the start.
    public var resumeStartTime: Double? { resumeItem.isResumable ? resumeItem.resumePosition : nil }

    /// The files in the order the poster resolver looks at them (strictly episode-only for series so member films
    /// never overwrite their own `media_identity.series_key` with the series key). Winner's own files lead, followed by
    /// the winner's own Pass 1 year-less files (matching 0.6.2 re-keying), while A2 numeric-alias keys and every key of
    /// a Pass-3 absorbed group stay out so `ArtworkResolver.remember` never corrupts their separate keys (N3).
    public var artworkItems: [ArtworkItem] {
        let excluded = Set(aliasMemberKeys + onlineFoldedMemberKeys + absorbedFoldedKeys)
        let own = items.filter { $0.sourceKey.isEmpty || $0.sourceKey == key }
        let yearLessOthers = items.filter { !$0.sourceKey.isEmpty && $0.sourceKey != key && !excluded.contains($0.sourceKey) }
        let ordered: [HomeItem]
        if !own.isEmpty {
            let lead: HomeItem
            if resumesMemberFilmKey == nil, resumeItem.sourceKey.isEmpty || resumeItem.sourceKey == key {
                lead = resumeItem
            } else {
                lead = own.first(where: \.isResumable) ?? own[0]
            }
            ordered = [lead] + own.filter { $0.id != lead.id } + yearLessOthers
        } else {
            let lead = resumesMemberFilmKey != nil ? (items.first(where: \.isResumable) ?? items[0]) : resumeItem
            ordered = [lead] + items.filter { $0.id != lead.id }
        }
        return ordered.prefix(ArtworkIdentifier.maximumItems).map { ArtworkItem(mediaID: $0.id, url: $0.url, libraryTitle: $0.title) }
    }

    public var mediaIDs: [Int64] { items.map(\.id) }
    /// All distinct media ids of the title plus its attached member films / collection parts (used when removing the whole tile from Recent).
    public var allMediaIDsWithFilms: [Int64] {
        var seen = Set<Int64>()
        var result: [Int64] = []
        for id in items.map(\.id) + memberFilms.flatMap({ $0.title.mediaIDs }) where seen.insert(id).inserted {
            result.append(id)
        }
        return result
    }
    /// All distinct artwork keys of the title plus its attached member films / collection parts.
    public var allMemberKeysWithFilms: [String] {
        var seen = Set<String>()
        var result: [String] = []
        for key in memberKeys + memberFilms.flatMap({ $0.title.memberKeys }) where seen.insert(key).inserted {
            result.append(key)
        }
        return result
    }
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

    /// Looks up a member film folded inside any Home series by its film key.
    public func memberFilm(forKey key: String) -> (series: HomeTitle, film: HomeMemberFilm)? {
        for series in allTitles where !series.memberFilms.isEmpty {
            if let film = series.memberFilms.first(where: { $0.title.key == key || $0.title.memberKeys.contains(key) }) {
                return (series, film)
            }
        }
        return nil
    }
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
        var alternateTitle: String = ""
        var year: Int?
        var season: Int?
        var episode: Int?
        var isSeries: Bool
        var rawKind: MediaTitleKind = .unknown
        var guess: MediaKindGuess
        var fractionalEpisode: String? = nil
        var specialTag: String? = nil
        var episodeTitle: String? = nil
        var isSpecial: Bool = false
        var isSeriesMovie: Bool = false
        var hasOnlineMatch: Bool = false
        var matchedTitle: String? = nil
        var matchedYear: Int? = nil
        var contentFacts: PosterContentFacts? = nil
        /// Anchor series key when an A2 numeric unit (`2/`, `II/`) resolved to season N of the anchor.
        var anchorAliasKey: String? = nil
        /// Online match provider & id, user lock flag, and effective media kind (for F3 fold and tile lock state).
        var provider: String = ""
        var providerID: String = ""
        var userLocked: Bool = false
        var effectiveMedia: TMDBMediaType? = nil
        /// Pass-3 online-entry fold evidence (N2): active `.online` artwork, or `artwork.fold_entry` on a `.user` row.
        var canFoldByOnlineEntry: Bool = false
        var foldProvider: String = ""
        var foldProviderID: String = ""
        var foldMedia: TMDBMediaType? = nil
        var foldMatchedTitle: String? = nil
        /// Whether this item counts as user-locked for Pass-3 winner selection (preserves pre-image lock state on `.user` rows with valid `fold_entry`).
        var foldWinnerLocked: Bool = false
        /// Non-nil when this item was split out of `splitAnchorKey` via `series_unit_decision`.
        var splitAnchorKey: String? = nil
        /// Original pre-fold key of this item (preserved across `merged` folds).
        var sourceKey: String = ""
    }

    private struct Group {
        var key: String
        var members: [String]
        /// Keys absorbed specifically by Pass 3 (online-entry fold, decision 4); excludes Pass 1 year-less and A2 alias keys.
        var onlineFoldedMembers: [String] = []
        /// Keys absorbed by Pass 2 (A2 numeric-unit season aliases).
        var aliasMembers: [String] = []
        /// Every key carried by groups absorbed in Pass 3 (own key + their year-less/alias/online members), excluded from winner's `artworkItems` (N3).
        var absorbedFoldedKeys: [String] = []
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
            if !item.isSeries, seriesKeys.contains(item.key), !item.key.hasSuffix(Self.filmKeySuffix) {
                if item.row.placement?.role == .film || item.row.placement?.role == .standalone {
                    // Files manually promoted out of a series folder keep distinct per-file keys so multiple
                    // promoted files from the same series don't collapse into a single film tile.
                    item.key = ArtworkIdentifier.fallbackKey(forTitle: item.row.url.isFileURL ? item.row.url.standardizedFileURL.path : item.row.url.absoluteString)
                } else {
                    item.key += Self.filmKeySuffix
                }
                item.sourceKey = item.key
            }
            if let at = index[item.key] {
                groups[at].items.append(item)
            } else {
                index[item.key] = groups.count
                groups.append(Group(key: item.key, members: [item.key], items: [item]))
            }
        }
        let mergedGroups = Self.merged(groups)
        let afterSeriesFilms = Self.foldMemberFilms(from: mergedGroups)
        var titles = Self.foldFilmCollections(from: afterSeriesFilms)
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
        let netKey = "network-\(row.mediaID)"
        return Prepared(row: row, key: netKey, title: title, year: nil, season: nil,
                        episode: nil, isSeries: false, rawKind: .unknown, guess: .unknown, sourceKey: netKey)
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

    /// True when a `.name`-sourced `media_identity` row had no episode number and a fresh parse
    /// now classifies the file as a special (e.g., a decimal recap previously stored as `kind = .episode, season = 1`).
    /// `.nfo` identities are never healed; user-locked posters keep their locked `seriesKey` and match while
    /// agreeing with `ArtworkResolver.remember(_:generation:)` on special classification.
    static func shouldHealStoredSpecialClassification(sourceRaw: String, storedEpisode: Int?,
                                                      storedKind: MediaTitleKind, storedSeason: Int?,
                                                      parsed: ParsedMediaTitle) -> Bool {
        guard sourceRaw == IdentitySource.name.rawValue, storedEpisode == nil, parsed.kind == .special else {
            return false
        }
        return storedKind != .special || storedSeason != parsed.season
    }

    /// True when a `.name`-sourced `media_identity` row written by 0.6.1 had `episode == nil` while the updated
    /// parser now extracts an episode number (D4.3). Heals episode/season fields without altering locked keys.
    static func shouldHealStoredEpisodeNumber(sourceRaw: String, storedEpisode: Int?, parsed: ParsedMediaTitle) -> Bool {
        sourceRaw == IdentitySource.name.rawValue && storedEpisode == nil && parsed.episode != nil
    }

    /// Parses `"season:<N>"` persisted by the unit resolver when a numeric unit resolved to season N of its anchor (A2).
    static func anchorSeasonNumber(from unitRole: String?) -> Int? {
        guard let unitRole, unitRole.hasPrefix("season:") else { return nil }
        let suffix = unitRole.dropFirst("season:".count)
        guard let n = Int(suffix), n >= 1 else { return nil }
        return n
    }

    private static func nonEmpty(_ text: String?) -> String? {
        guard let text else { return nil }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    /// A hand placement that names another series (the anchor itself or a different unit) beats the split decision: the file is
    /// that series' episode and reads its own season again, with none of the unit's title, year or poster. A placement that
    /// names the unit's own key, or none at all, leaves the split in place.
    private static func placementOverridesSplit(_ row: HomeMediaRow, _ decision: SeriesUnitDecision) -> Bool {
        guard let role = row.placement?.role, role == .episode || role == .special,
              let target = nonEmpty(row.placement?.seriesKey) else { return false }
        return target != decision.unitKey
    }

    private static func prepare(_ row: HomeMediaRow) -> Prepared {
        let fallbackTitle = row.libraryTitle.isEmpty ? row.url.deletingPathExtension().lastPathComponent : row.libraryTitle
        let parsed = MediaTitleParser.parse(url: row.url)
        let manualRole = row.placement?.role
        let isFilmUnitRole = row.unitRole == "film"
        let anchorSeason = Self.anchorSeasonNumber(from: row.unitRole)
        let anchorAliasKey: String? = (manualRole == nil && anchorSeason != nil)
            ? row.unitAnchorKey?.trimmingCharacters(in: .whitespacesAndNewlines)
            : nil
        if let identity = row.identity,
           !shouldHealStoredIdentity(storedKey: identity.seriesKey, sourceRaw: identity.source, userLocked: identity.userLocked, parsed: parsed) {
            let lockedTitle = identity.userLocked ? Self.nonEmpty(identity.matchedTitle) : nil
            let baseTitle = identity.title.isEmpty ? fallbackTitle : identity.title
            var title = lockedTitle ?? baseTitle
            var year = (identity.userLocked ? identity.matchedYear : nil) ?? identity.year
            var key = identity.seriesKey
            if key.isEmpty { key = MediaTitleParser.titleKey(title: baseTitle, year: identity.year) }
            if key.isEmpty { key = ArtworkIdentifier.fallbackKey(forTitle: baseTitle) }
            let healSpecial = shouldHealStoredSpecialClassification(
                sourceRaw: identity.source, storedEpisode: identity.episode,
                storedKind: identity.kind, storedSeason: identity.season, parsed: parsed
            )
            let healEpisode = !healSpecial && shouldHealStoredEpisodeNumber(
                sourceRaw: identity.source, storedEpisode: identity.episode, parsed: parsed
            )
            let kind: MediaTitleKind = healSpecial ? parsed.kind : (healEpisode && identity.kind == .unknown ? parsed.kind : identity.kind)
            var season = healSpecial ? parsed.season : (healEpisode ? (parsed.season ?? identity.season) : identity.season)
            let episode = healSpecial ? parsed.episode : (healEpisode ? parsed.episode : identity.episode)
            // D3.1 + N3 + B1 + S3: an identity whose matched media is `.tv` (from `artwork`, `.user` `fold_entry`, or `online_match_cache`)
            // is a series unless `media_placement` says film/standalone OR the series-page unit resolver explicitly
            // persisted `unit_role == "film"` (which also overrides `.episode` kind for weak-unit single films).
            let userFoldEntry: ArtworkFoldEntry? = (identity.artworkSource == .user) ? identity.foldEntry : nil
            var effectiveMedia = identity.contentFacts?.media ?? userFoldEntry?.media ?? row.unitContentMedia
            var isSeries = ([.episode, .special, .seriesFolder].contains(kind) || effectiveMedia == .tv) && !isFilmUnitRole
            var isSpecial = kind == .special || season == 0
            var effectiveAlias: String? = nil
            if !identity.userLocked, let anchorSeason, let anchorAliasKey, !anchorAliasKey.isEmpty {
                isSeries = true
                if season == nil { season = anchorSeason }
                effectiveAlias = anchorAliasKey
            }
            var userLocked = identity.userLocked || identity.artworkSource == .user
            var hasOnlineMatch = identity.artworkSource == .online
            var matchedTitle = identity.matchedTitle
            var matchedYear = identity.matchedYear
            var contentFacts = identity.contentFacts
            var provider = identity.provider
            var providerID = identity.providerID
            var canFoldByOnlineEntry = false
            var foldProvider = ""
            var foldProviderID = ""
            var foldMedia: TMDBMediaType? = nil
            var foldMatchedTitle: String? = nil
            var foldWinnerLocked = userLocked
            if identity.artworkSource == .online, !identity.provider.isEmpty, !identity.providerID.isEmpty {
                canFoldByOnlineEntry = true
                foldProvider = identity.provider
                foldProviderID = identity.providerID
                foldMedia = effectiveMedia
                foldMatchedTitle = identity.matchedTitle
            } else if let foldEntry = userFoldEntry {
                // N2: `.user` artwork rows carry Pass-3 fold evidence in `artwork.fold_entry` (bound to `artwork.file`).
                canFoldByOnlineEntry = true
                foldProvider = foldEntry.provider
                foldProviderID = foldEntry.providerID
                foldMedia = foldEntry.media
                foldMatchedTitle = foldEntry.matchedTitle
                foldWinnerLocked = foldEntry.wasUserLocked
            }
            var splitAnchorKey: String? = nil
            // Apply sticky unit split decision BEFORE manual placement switch so manual placements keep winning (decision 1).
            if manualRole != .film && manualRole != .standalone,
               let decision = row.unitDecision, decision.isSplit, !Self.placementOverridesSplit(row, decision),
               decision.anchorKey == key, season == decision.season {
                key = decision.unitKey
                season = 1
                isSeries = true
                isSpecial = false
                effectiveAlias = nil
                splitAnchorKey = decision.anchorKey
                canFoldByOnlineEntry = false
                foldProvider = ""
                foldProviderID = ""
                foldMedia = nil
                foldMatchedTitle = nil
                let unitArt = row.unitArtwork
                let unitMatchedTitle = Self.nonEmpty(unitArt?.matchedTitle) ?? Self.nonEmpty(decision.matchedTitle)
                let unitMatchedYear = unitArt?.matchedYear ?? decision.matchedYear
                title = unitMatchedTitle ?? Self.nonEmpty(identity.alternateTitle) ?? baseTitle
                year = unitMatchedYear
                userLocked = (unitArt?.userLocked ?? false) || decision.userLocked
                foldWinnerLocked = userLocked
                matchedTitle = unitMatchedTitle
                matchedYear = unitMatchedYear
                if let unitArt {
                    hasOnlineMatch = unitArt.artworkSource == .online
                    provider = unitArt.provider
                    providerID = unitArt.providerID
                    contentFacts = unitArt.contentFacts ?? decision.media.map { PosterContentFacts(media: $0, genreIDs: []) }
                    effectiveMedia = unitArt.contentFacts?.media ?? decision.media
                } else {
                    hasOnlineMatch = false
                    provider = Self.nonEmpty(decision.provider) ?? ""
                    providerID = Self.nonEmpty(decision.providerID) ?? ""
                    contentFacts = decision.media.map { PosterContentFacts(media: $0, genreIDs: []) }
                    effectiveMedia = decision.media
                }
            }
            if let manualRole {
                switch manualRole {
                case .film, .standalone:
                    isSeries = false
                    isSpecial = false
                case .episode:
                    isSeries = true
                    isSpecial = false
                    if season == 0 { season = nil }
                    if let target = row.placement?.seriesKey, !target.isEmpty {
                        key = target
                        if SeriesUnitScope.parse(target) == nil { splitAnchorKey = nil }
                    }
                case .special:
                    isSeries = true
                    isSpecial = true
                    season = 0
                    if let target = row.placement?.seriesKey, !target.isEmpty {
                        key = target
                        if SeriesUnitScope.parse(target) == nil { splitAnchorKey = nil }
                    }
                }
            }
            let useParsedSpecial = healSpecial || isSpecial
            let resolvedGuess: MediaKindGuess = {
                if identity.guess != .unknown { return identity.guess }
                if userLocked, let facts = contentFacts {
                    if facts.genreIDs.contains(16) { return .anime }
                    return facts.media == .movie ? .film : .series
                }
                return .unknown
            }()
            return Prepared(row: row, key: key, title: title, alternateTitle: identity.alternateTitle, year: year, season: season, episode: episode,
                            isSeries: isSeries, rawKind: kind, guess: resolvedGuess,
                            fractionalEpisode: useParsedSpecial && episode == nil ? parsed.fractionalEpisode : nil,
                            specialTag: useParsedSpecial ? parsed.specialTag : nil,
                            episodeTitle: useParsedSpecial ? parsed.episodeTitle : nil,
                            isSpecial: isSpecial,
                            isSeriesMovie: parsed.isSeriesMovie,
                            hasOnlineMatch: hasOnlineMatch,
                            matchedTitle: matchedTitle,
                            matchedYear: matchedYear,
                            contentFacts: contentFacts,
                            anchorAliasKey: effectiveAlias,
                            provider: provider,
                            providerID: providerID,
                            userLocked: userLocked,
                            effectiveMedia: effectiveMedia,
                            canFoldByOnlineEntry: canFoldByOnlineEntry,
                            foldProvider: foldProvider,
                            foldProviderID: foldProviderID,
                            foldMedia: foldMedia,
                            foldMatchedTitle: foldMatchedTitle,
                            foldWinnerLocked: foldWinnerLocked,
                            splitAnchorKey: splitAnchorKey,
                            sourceKey: key)
        }
        let epFallback = parsed.episodeTitle?.trimmingCharacters(in: .whitespacesAndNewlines)
        var title = parsed.title.isEmpty
            ? ((epFallback?.isEmpty == false) ? epFallback! : fallbackTitle)
            : parsed.title
        var key = parsed.titleKey
        if key.isEmpty { key = ArtworkIdentifier.fallbackKey(forTitle: fallbackTitle) }
        var year = parsed.year
        var season = parsed.season
        var isSeries = ([.episode, .special, .seriesFolder].contains(parsed.kind) || row.unitContentMedia == .tv) && !isFilmUnitRole
        var isSpecial = parsed.kind == .special || parsed.season == 0
        var effectiveAlias: String? = nil
        if let anchorSeason, let anchorAliasKey, !anchorAliasKey.isEmpty {
            isSeries = true
            if season == nil { season = anchorSeason }
            effectiveAlias = anchorAliasKey
        }
        var userLocked = false
        var hasOnlineMatch = false
        var matchedTitle: String? = nil
        var matchedYear: Int? = nil
        var contentFacts: PosterContentFacts? = nil
        var provider = ""
        var providerID = ""
        var effectiveMedia: TMDBMediaType? = row.unitContentMedia
        var splitAnchorKey: String? = nil
        // Apply sticky unit split decision even when no media_identity exists (history off, unplayed, newly added, or healed).
        if manualRole != .film && manualRole != .standalone,
           let decision = row.unitDecision, decision.isSplit, !Self.placementOverridesSplit(row, decision),
           decision.anchorKey == key, season == decision.season {
            key = decision.unitKey
            season = 1
            isSeries = true
            isSpecial = false
            effectiveAlias = nil
            splitAnchorKey = decision.anchorKey
            let unitArt = row.unitArtwork
            let unitMatchedTitle = Self.nonEmpty(unitArt?.matchedTitle) ?? Self.nonEmpty(decision.matchedTitle)
            let unitMatchedYear = unitArt?.matchedYear ?? decision.matchedYear
            title = unitMatchedTitle ?? Self.nonEmpty(parsed.alternateTitle) ?? title
            year = unitMatchedYear
            userLocked = (unitArt?.userLocked ?? false) || decision.userLocked
            matchedTitle = unitMatchedTitle
            matchedYear = unitMatchedYear
            if let unitArt {
                hasOnlineMatch = unitArt.artworkSource == .online
                provider = unitArt.provider
                providerID = unitArt.providerID
                contentFacts = unitArt.contentFacts ?? decision.media.map { PosterContentFacts(media: $0, genreIDs: []) }
                effectiveMedia = unitArt.contentFacts?.media ?? decision.media
            } else {
                hasOnlineMatch = false
                provider = Self.nonEmpty(decision.provider) ?? ""
                providerID = Self.nonEmpty(decision.providerID) ?? ""
                contentFacts = decision.media.map { PosterContentFacts(media: $0, genreIDs: []) }
                effectiveMedia = decision.media
            }
        }
        if let manualRole {
            switch manualRole {
            case .film, .standalone:
                isSeries = false
                isSpecial = false
            case .episode:
                isSeries = true
                isSpecial = false
                if season == 0 { season = nil }
                if let target = row.placement?.seriesKey, !target.isEmpty {
                    key = target
                    if SeriesUnitScope.parse(target) == nil { splitAnchorKey = nil }
                }
            case .special:
                isSeries = true
                isSpecial = true
                season = 0
                if let target = row.placement?.seriesKey, !target.isEmpty {
                    key = target
                    if SeriesUnitScope.parse(target) == nil { splitAnchorKey = nil }
                }
            }
        }
        return Prepared(row: row, key: key, title: title, alternateTitle: parsed.alternateTitle ?? "", year: year, season: season, episode: parsed.episode,
                        isSeries: isSeries, rawKind: parsed.kind, guess: parsed.kindGuess,
                        fractionalEpisode: parsed.episode == nil ? parsed.fractionalEpisode : nil,
                        specialTag: parsed.specialTag,
                        episodeTitle: parsed.episodeTitle,
                        isSpecial: isSpecial,
                        isSeriesMovie: parsed.isSeriesMovie,
                        hasOnlineMatch: hasOnlineMatch,
                        matchedTitle: matchedTitle,
                        matchedYear: matchedYear,
                        contentFacts: contentFacts,
                        anchorAliasKey: effectiveAlias,
                        provider: provider,
                        providerID: providerID,
                        userLocked: userLocked,
                        effectiveMedia: effectiveMedia,
                        splitAnchorKey: splitAnchorKey,
                        sourceKey: key)
    }

    private struct OnlineFoldKey: Hashable {
        var provider: String
        var media: TMDBMediaType
        var providerID: String
        var isSeries: Bool
    }

    /// Keys of the same series that differ only by a year that some files carry and others lack are one title: the files
    /// without a year join the group that has one. Only when exactly one year occurs for that series (two different years
    /// may be two series), and only for groups of episodes. Also folds A2 numeric-unit season aliases into their anchor series,
    /// and (pass 3, decision 4) folds distinct keys that resolved to the same online entry.
    private static func merged(_ groups: [Group]) -> [Group] {
        func base(_ key: String) -> String { String(key.split(separator: "|", maxSplits: 1, omittingEmptySubsequences: false).first ?? "") }
        var byBase: [String: [Int]] = [:]
        // Skip K#sN split unit keys so they neither disable year-less folding on anchor K nor absorb undated anchor files (d2.md H6).
        for (at, group) in groups.enumerated() where group.isSeries && !SeriesUnitScope.isUnitKey(group.key) {
            byBase[base(group.key), default: []].append(at)
        }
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
        // A2: fold composite numeric-unit keys (`2/`, `II/`) that resolved to season N of an anchor series into the anchor group.
        for source in result.indices where !absorbed.contains(source) && result[source].isSeries && !SeriesUnitScope.isUnitKey(result[source].key) {
            guard let aliasKey = result[source].items.compactMap(\.anchorAliasKey).first, !aliasKey.isEmpty else { continue }
            let target = result.indices.first(where: { idx in
                guard idx != source, !absorbed.contains(idx), result[idx].isSeries else { return false }
                return result[idx].key == aliasKey || result[idx].members.contains(aliasKey)
            })
            guard let target else { continue }
            let anchorTitle = result[target].items.first?.title
            let foldedItems = result[source].items.map { item -> Prepared in
                var copy = item
                if let anchorTitle, !anchorTitle.isEmpty { copy.title = anchorTitle }
                return copy
            }
            result[target].items = (result[target].items + foldedItems).sorted(by: newestFirst)
            for memberKey in result[source].members where !result[target].members.contains(memberKey) {
                result[target].members.append(memberKey)
            }
            for aliasMember in [result[source].key] + result[source].aliasMembers
            where aliasMember != result[target].key && !result[target].aliasMembers.contains(aliasMember) {
                result[target].aliasMembers.append(aliasMember)
            }
            absorbed.insert(source)
        }
        // Pass 3 (F3, decision 4): fold groups sharing the same online entry `(provider, media kind, id)` and `isSeries`.
        // Split units (`K#sN`) never participate in Pass 3 with keys outside their unit (Ruling 2: S3/F3).
        var byOnline: [OnlineFoldKey: [Int]] = [:]
        for idx in result.indices where !absorbed.contains(idx) {
            let group = result[idx]
            guard !isNetworkKey(group.key), !group.members.contains(where: isNetworkKey),
                  !SeriesUnitScope.isUnitKey(group.key),
                  !group.items.contains(where: { $0.row.placement?.role == .standalone || $0.row.placement?.role == .film }) else { continue }
            let ownItems = group.items.filter { $0.sourceKey.isEmpty || $0.sourceKey == group.key }
            let probeItems = ownItems.isEmpty ? group.items : ownItems
            let onlineItems = probeItems.filter { $0.canFoldByOnlineEntry && !$0.foldProvider.isEmpty && !$0.foldProviderID.isEmpty }
            guard !onlineItems.isEmpty else { continue }
            let distinctIDs = Set(onlineItems.map { "\($0.foldProvider.lowercased())|\($0.foldProviderID)" })
            guard distinctIDs.count == 1, let lead = onlineItems.first else { continue }
            // Only a recorded media kind is proof: a series and a film of one id are two works, and a guess from the title
            // shape is not a record. Unknown, or two kinds in one group, never folds.
            let kinds = Set(onlineItems.compactMap(\.foldMedia))
            guard kinds.count == 1, let media = kinds.first else { continue }
            let foldKey = OnlineFoldKey(provider: lead.foldProvider.lowercased(), media: media, providerID: lead.foldProviderID, isSeries: group.isSeries)
            byOnline[foldKey, default: []].append(idx)
        }

        func groupIsLocked(_ group: Group) -> Bool {
            let own = group.items.filter { $0.sourceKey.isEmpty || $0.sourceKey == group.key }
            if !own.isEmpty { return own.contains(where: \.foldWinnerLocked) }
            return group.items.contains(where: \.foldWinnerLocked)
        }

        func groupMatchedTitle(_ group: Group) -> String? {
            let own = group.items.filter { $0.sourceKey.isEmpty || $0.sourceKey == group.key }
            let pool = own.isEmpty ? group.items : own
            return pool.compactMap { Self.nonEmpty($0.matchedTitle) ?? Self.nonEmpty($0.foldMatchedTitle) }.sorted().first
        }

        func groupDisplayTitle(_ group: Group) -> String {
            let own = group.items.filter { $0.sourceKey.isEmpty || $0.sourceKey == group.key }
            let pool = own.isEmpty ? group.items : own
            let preferred = group.isSeries ? (pool.filter { $0.row.placement == nil }) : pool
            let candidates = preferred.isEmpty ? pool : preferred
            if let locked = candidates.filter(\.userLocked).compactMap({ Self.nonEmpty($0.matchedTitle) }).sorted().first {
                return locked
            }
            return candidates.compactMap { Self.nonEmpty($0.title) }.sorted().first ?? group.items[0].title
        }

        func splitAnchors(of group: Group) -> Set<String> {
            var anchors = Set<String>()
            if let scope = SeriesUnitScope.parse(group.key) { anchors.insert(scope.anchorKey) }
            for item in group.items {
                if let a = item.splitAnchorKey, !a.isEmpty { anchors.insert(a) }
                if item.row.unitRole == "series", let a = Self.nonEmpty(item.row.unitAnchorKey) { anchors.insert(a) }
            }
            return anchors
        }

        func cannotFoldPair(_ a: Group, _ b: Group) -> Bool {
            let aKeys = Set([a.key] + a.members)
            let bKeys = Set([b.key] + b.members)
            return !splitAnchors(of: a).isDisjoint(with: bKeys) || !splitAnchors(of: b).isDisjoint(with: aKeys)
        }

        for indices in byOnline.values where indices.count > 1 {
            let lockedIndices = indices.filter { groupIsLocked(result[$0]) }
            let singleLocked: Int? = lockedIndices.count == 1 ? lockedIndices[0] : nil
            let bucketFallbackMatchedTitle = indices.compactMap { groupMatchedTitle(result[$0]) }.sorted().first

            func baseMatchesTitle(_ idx: Int) -> Bool {
                guard let matched = groupMatchedTitle(result[idx]) ?? bucketFallbackMatchedTitle else { return false }
                let groupBase = SeriesFilmRules.baseKey(of: result[idx].key)
                let stripped = ArtworkTitleMatcher.stripTrailingYear(matched)
                let matchedBase = SeriesFilmRules.baseKey(of: MediaTitleParser.titleKey(title: stripped, year: nil))
                return !groupBase.isEmpty && !matchedBase.isEmpty && groupBase == matchedBase
            }

            // Total, play-order-free winner order (decision 4):
            // 1. single user-locked group; 2. dated over undated; 3. base matches matched title; 4. more items; 5. lexical.
            let ranked = indices.sorted { a, b in
                if let singleLocked {
                    if a == singleLocked { return true }
                    if b == singleLocked { return false }
                }
                let aDated = SeriesUnitScope.year(ofKey: result[a].key) != nil
                let bDated = SeriesUnitScope.year(ofKey: result[b].key) != nil
                if aDated != bDated { return aDated }
                let aMatches = baseMatchesTitle(a)
                let bMatches = baseMatchesTitle(b)
                if aMatches != bMatches { return aMatches }
                let aCount = result[a].items.count
                let bCount = result[b].items.count
                if aCount != bCount { return aCount > bCount }
                return result[a].key < result[b].key
            }

            // Cluster compatibly in winner order so a split unit never folds into its anchor even when other duplicates fold.
            var leaders: [Int] = []
            var leaderTitles: [Int: String] = [:]
            for idx in ranked {
                if let target = leaders.first(where: { !cannotFoldPair(result[$0], result[idx]) }) {
                    let targetTitle = leaderTitles[target] ?? groupDisplayTitle(result[target])
                    let foldedItems = result[idx].items.map { item -> Prepared in
                        var copy = item
                        if !targetTitle.isEmpty { copy.title = targetTitle }
                        return copy
                    }
                    result[target].items = (result[target].items + foldedItems).sorted(by: newestFirst)
                    for memberKey in result[idx].members where !result[target].members.contains(memberKey) {
                        result[target].members.append(memberKey)
                    }
                    for foldedKey in [result[idx].key] + result[idx].onlineFoldedMembers
                    where foldedKey != result[target].key && !result[target].onlineFoldedMembers.contains(foldedKey) {
                        result[target].onlineFoldedMembers.append(foldedKey)
                    }
                    for aliasMember in result[idx].aliasMembers
                    where aliasMember != result[target].key && !result[target].aliasMembers.contains(aliasMember) {
                        result[target].aliasMembers.append(aliasMember)
                    }
                    // N3: track EVERY key of the absorbed group (including its own Pass-1 year-less and Pass-2 alias members)
                    // so `artworkItems` never treats them as the winner's year-less keys and never re-keys their files.
                    let allAbsorbed = [result[idx].key] + result[idx].members + result[idx].onlineFoldedMembers
                        + result[idx].aliasMembers + result[idx].absorbedFoldedKeys
                    for absorbedKey in allAbsorbed
                    where absorbedKey != result[target].key && !result[target].absorbedFoldedKeys.contains(absorbedKey) {
                        result[target].absorbedFoldedKeys.append(absorbedKey)
                    }
                    absorbed.insert(idx)
                } else {
                    leaders.append(idx)
                    leaderTitles[idx] = groupDisplayTitle(result[idx])
                }
            }
        }
        return result.enumerated().filter { !absorbed.contains($0.offset) }.map(\.element)
    }

    private static func newestFirst(_ a: Prepared, _ b: Prepared) -> Bool {
        a.row.lastPlayed != b.row.lastPlayed ? a.row.lastPlayed > b.row.lastPlayed : a.row.mediaID > b.row.mediaID
    }

    private struct SeriesProfile {
        var titleIndex: Int
        var key: String
        var memberKeys: Set<String>
        var baseKeys: Set<String>
        var rootKeys: Set<String>
        var knownTitles: [String]
        var premiereYear: Int?
        var contentFacts: PosterContentFacts?
    }

    /// Evaluates manual placement precedence and automatic membership rules (folder rule + matched-title rule
    /// with Guards 1-7), folding qualifying films into their parent series' `memberFilms`.
    /// Returns each surviving title paired with its source group so Pass 4 (`foldFilmCollections`) can inspect placements and collection rows.
    private static func foldMemberFilms(from groups: [Group]) -> [(group: Group, title: HomeTitle)] {
        var built = groups.map(Self.title(from:))
        var seriesProfiles: [SeriesProfile] = []
        seriesProfiles.reserveCapacity(groups.count)
        // Track non-generic bare-season-folder parents (`（2006）星环战记` for `S01/[Group] Hoshi no Wa - 01.mkv`)
        // and every series group that occupies each directory so only roots uniquely claimed by a single series
        // are accepted when the file title uses a different script than the folder name.
        var candidateRootsByProfile: [Int: Set<String>] = [:]
        var seriesDirectoryOccupants: [String: Set<Int>] = [:]

        for (idx, group) in groups.enumerated() where group.isSeries {
            let isSplitUnit = SeriesUnitScope.isUnitKey(group.key)
            let memberKeySet = Set(group.members + [group.key])
            let baseKeys = Set(memberKeySet.map(SeriesFilmRules.baseKey(of:)).filter { !$0.isEmpty })
            var rootKeys = Set<String>()
            var candidateRoots = Set<String>()
            var knownTitles: [String] = []
            var seenTitles = Set<String>()
            func addTitle(_ text: String?) {
                guard let text else { return }
                let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !trimmed.isEmpty, seenTitles.insert(trimmed).inserted else { return }
                knownTitles.append(trimmed)
            }
            addTitle(built[idx].displayTitle)
            for item in group.items {
                if isSplitUnit {
                    // A split unit (`K#sN`) occupies only its own season folder and never contests its anchor's
                    // enclosing series root directory (d1.md H9), so the anchor keeps owning its member films.
                    if let parent = SeriesFilmRules.parentDirectory(of: item.row.url) {
                        seriesDirectoryOccupants[SeriesFilmRules.directoryKey(for: parent), default: []].insert(idx)
                    }
                    addTitle(item.title)
                    addTitle(item.matchedTitle)
                    addTitle(item.alternateTitle)
                    continue
                }
                let itemParsed = MediaTitleParser.parse(url: item.row.url)
                if let root = SeriesFilmRules.seriesRootDirectory(forEpisodeURL: item.row.url, seriesBaseKeys: baseKeys) {
                    let key = SeriesFilmRules.directoryKey(for: root)
                    // When D1.6 promoted a cross-script folder above a season folder (`alternateTitle != nil`),
                    // keep 0.6.1's unique-occupant candidate check so a shared non-generic shelf never swallows
                    // sibling series' movies, while leaving verified same-script roots untouched (N5).
                    if itemParsed.alternateTitle != nil,
                       let candidate = SeriesFilmRules.candidateSeasonParentRoot(forEpisodeURL: item.row.url),
                       SeriesFilmRules.directoryKey(for: candidate) == key {
                        candidateRoots.insert(key)
                    } else {
                        rootKeys.insert(key)
                    }
                    seriesDirectoryOccupants[key, default: []].insert(idx)
                } else if let candidate = SeriesFilmRules.candidateSeasonParentRoot(forEpisodeURL: item.row.url) {
                    let key = SeriesFilmRules.directoryKey(for: candidate)
                    candidateRoots.insert(key)
                    seriesDirectoryOccupants[key, default: []].insert(idx)
                }
                // Record ancestor folders (parent, grandparent, and season-parent's parent) so a shared
                // non-generic folder holding multiple unrelated series is never treated as a single series' root.
                // A child unit subfolder whose `enclosingSeriesTitle` names the grandparent (e.g. ` 0/` inside
                // `（2011）时轨之门/`) belongs to that parent series and does not contest it.
                let enclosingBase = itemParsed.enclosingSeriesTitle.map { SeriesFilmRules.baseKey(of: MediaTitleParser.titleKey(title: $0, year: nil)) } ?? ""
                if let parent = SeriesFilmRules.parentDirectory(of: item.row.url) {
                    seriesDirectoryOccupants[SeriesFilmRules.directoryKey(for: parent), default: []].insert(idx)
                    if let grand = SeriesFilmRules.parentDirectory(of: parent) {
                        let grandBase = SeriesFilmRules.baseKey(of: MediaTitleParser.parse(name: grand.lastPathComponent, isFolder: true).titleKey)
                        let isChildUnitOfGrand = !enclosingBase.isEmpty && enclosingBase == grandBase
                        if !isChildUnitOfGrand {
                            seriesDirectoryOccupants[SeriesFilmRules.directoryKey(for: grand), default: []].insert(idx)
                        }
                        if MediaTitleParser.seasonNumber(ofFolderName: parent.lastPathComponent) != nil,
                           let great = SeriesFilmRules.parentDirectory(of: grand) {
                            seriesDirectoryOccupants[SeriesFilmRules.directoryKey(for: great), default: []].insert(idx)
                        }
                    }
                }
                addTitle(item.title)
                addTitle(item.matchedTitle)
                addTitle(item.alternateTitle)
            }
            let premiereYear = group.items.compactMap { $0.matchedYear ?? $0.year }.min() ?? built[idx].year
            let contentFacts = group.items.compactMap(\.contentFacts).first
            let profileIdx = seriesProfiles.count
            if !candidateRoots.isEmpty {
                candidateRootsByProfile[profileIdx] = candidateRoots
            }
            seriesProfiles.append(SeriesProfile(
                titleIndex: idx,
                key: group.key,
                memberKeys: memberKeySet,
                baseKeys: baseKeys,
                rootKeys: rootKeys,
                knownTitles: knownTitles,
                premiereYear: premiereYear,
                contentFacts: contentFacts
            ))
        }
        for (profileIdx, candidates) in candidateRootsByProfile {
            let titleIdx = seriesProfiles[profileIdx].titleIndex
            for rootKey in candidates {
                let occupants = seriesDirectoryOccupants[rootKey] ?? []
                if occupants == [titleIdx] {
                    seriesProfiles[profileIdx].rootKeys.insert(rootKey)
                }
            }
        }
        guard !seriesProfiles.isEmpty else {
            return Array(zip(groups, built)).map { (group: $0, title: $1) }
        }

        func resolveSeriesIndex(forSeriesKey targetKey: String) -> Int? {
            if let exact = seriesProfiles.first(where: { $0.key == targetKey }) { return exact.titleIndex }
            if let member = seriesProfiles.first(where: { $0.memberKeys.contains(targetKey) }) { return member.titleIndex }
            let targetBase = SeriesFilmRules.baseKey(of: targetKey)
            guard !targetBase.isEmpty else { return nil }
            let byBase = seriesProfiles.filter { $0.baseKeys.contains(targetBase) }
            return byBase.count == 1 ? byBase[0].titleIndex : nil
        }

        var absorbedIndices = Set<Int>()
        var filmsBySeries: [Int: [HomeMemberFilm]] = [:]

        for (idx, group) in groups.enumerated() where !group.isSeries {
            let filmTitle = built[idx]
            // Guard 2: exclude network streams, home videos, and screen recordings.
            guard !isNetworkKey(group.key),
                  !group.items.contains(where: { $0.rawKind == .homeVideo || $0.rawKind == .recording }) else {
                continue
            }

            // Guard 1: manual placement always wins (latest updatedAt if a multi-file film has multiple placement rows).
            let filmMatchedTitle = group.items.compactMap(\.matchedTitle).first { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
            let filmMatchedYear = group.items.compactMap(\.matchedYear).first
            let placements = group.items.compactMap(\.row.placement).sorted { $0.updatedAt > $1.updatedAt }
            if let manual = placements.first {
                switch manual.role {
                case .standalone:
                    continue
                case .film:
                    if let targetKey = manual.seriesKey, let seriesIdx = resolveSeriesIndex(forSeriesKey: targetKey) {
                        filmsBySeries[seriesIdx, default: []].append(HomeMemberFilm(title: filmTitle, isManual: true, matchedTitle: filmMatchedTitle, matchedYear: filmMatchedYear))
                        absorbedIndices.insert(idx)
                    }
                    continue
                case .episode, .special:
                    // Handled during prepare (becomes series item) or left untouched if no matching series key.
                    continue
                }
            }

            // Guard 6b (D3.2 + N3 + B1): a TV match is never automatically folded into another series as a film,
            // EXCEPT when the unified unit resolver explicitly classified that unit as film-like (`unit_role == "film"`).
            let isFilmLikeUnit = group.items.contains(where: { $0.row.unitRole == "film" })
            if !isFilmLikeUnit, group.items.contains(where: { ($0.contentFacts?.media ?? $0.row.unitContentMedia) == .tv }) {
                continue
            }

            // Rule A (Decision 1 + D2.5 extended Rule A + S3): file directly inside a films folder, a named
            // subfolder, or a weak unit folder explicitly classified `unit_role == "film"`, directly inside a unique verified series root.
            let folderMatches = seriesProfiles.filter { profile in
                group.items.contains {
                    SeriesFilmRules.isFileDirectlyInFilmsFolder(fileURL: $0.row.url, seriesRootKeys: profile.rootKeys)
                        || SeriesFilmRules.isFileDirectlyInNamedSubfolder(fileURL: $0.row.url, seriesRootKeys: profile.rootKeys)
                        || (isFilmLikeUnit && SeriesFilmRules.isFileDirectlyInWeakUnitSubfolder(fileURL: $0.row.url, seriesRootKeys: profile.rootKeys))
                }
            }
            if folderMatches.count == 1 {
                filmsBySeries[folderMatches[0].titleIndex, default: []].append(HomeMemberFilm(title: filmTitle, isManual: false, matchedTitle: filmMatchedTitle, matchedYear: filmMatchedYear))
                absorbedIndices.insert(idx)
                continue
            } else if folderMatches.count > 1 {
                // Ambiguous across multiple series: stay standalone (Guard 7).
                continue
            }

            // Rule B (Decision 2 + Guards 3-7): requires an online match OR parsed isSeriesMovie.
            let hasOnline = group.items.contains(where: \.hasOnlineMatch)
            let isSeriesMovie = group.items.contains(where: \.isSeriesMovie)
            guard hasOnline || isSeriesMovie else { continue }

            let effectiveFilmTitle: String = {
                if let matched = filmMatchedTitle { return matched }
                return filmTitle.displayTitle
            }()
            let filmYear = group.items.compactMap { $0.matchedYear ?? $0.year }.first ?? filmTitle.year
            let filmFacts = group.items.compactMap(\.contentFacts).first

            let titleMatches = seriesProfiles.filter { profile in
                SeriesFilmRules.matchesSeriesByTitle(
                    filmTitle: effectiveFilmTitle,
                    filmYear: filmYear,
                    filmFacts: filmFacts,
                    seriesTitles: profile.knownTitles,
                    seriesYear: profile.premiereYear,
                    seriesFacts: profile.contentFacts
                )
            }
            if titleMatches.count == 1 {
                filmsBySeries[titleMatches[0].titleIndex, default: []].append(HomeMemberFilm(title: filmTitle, isManual: false, matchedTitle: filmMatchedTitle, matchedYear: filmMatchedYear))
                absorbedIndices.insert(idx)
            }
        }

        // Fold attached films onto their parent series tiles (Decision 9).
        let profilesByIndex = Dictionary(uniqueKeysWithValues: seriesProfiles.map { ($0.titleIndex, $0) })
        for (seriesIdx, films) in filmsBySeries {
            var series = built[seriesIdx]
            let orderedFilms = films.sorted { $0.title.lastPlayed > $1.title.lastPlayed }
            series.memberFilms = orderedFilms
            if let latestFilmPlay = orderedFilms.map(\.title.lastPlayed).max(), latestFilmPlay > series.lastPlayed {
                series.lastPlayed = latestFilmPlay
            }
            let latestResumableMember = orderedFilms.filter(\.title.isUnfinished).max { $0.title.lastPlayed < $1.title.lastPlayed }
            if let member = latestResumableMember, (!series.isUnfinished || member.title.lastPlayed > series.resumeItem.lastPlayed) {
                let film = member.title
                series.resumeItem = film.resumeItem
                series.resumesMemberFilmKey = film.key
                series.isUnfinished = true
                series.isFinished = false
                series.progress = film.progress
                series.remainingSeconds = film.remainingSeconds
                let captionTitle: String = {
                    if let matched = member.matchedTitle?.trimmingCharacters(in: .whitespacesAndNewlines), !matched.isEmpty {
                        return matched
                    }
                    let knownSeriesTitles = profilesByIndex[seriesIdx]?.knownTitles ?? [series.displayTitle]
                    let descriptor = SeriesFilmRules.parseFilmDescriptor(from: film.resumeItem.url, seriesTitles: knownSeriesTitles)
                    if !descriptor.isEmpty {
                        return descriptor.fallbackTitle(prefix: FL("剧场版", context: "film"))
                    }
                    return film.displayTitle
                }()
                series.caption = .seriesFilm(title: captionTitle)
                series.canReveal = film.canReveal
            } else if !series.isUnfinished && !series.isFinished && orderedFilms.contains(where: { $0.title.isFinished }) {
                series.isFinished = true
                series.progress = 1
            }
            built[seriesIdx] = series
        }

        return built.enumerated()
            .filter { !absorbedIndices.contains($0.offset) }
            .map { (group: groups[$0.offset], title: $0.element) }
    }

    /// Pass 4 (F4, 070-decision §5): folds two or more distinct owned films of one TMDB movie collection into one tile.
    /// Runs after BE2's Pass 3 online-entry fold and after `foldMemberFilms`, before final sort and the 120-tile cap.
    /// Skips series, `network-` keys, home videos/recordings, and films with `.standalone` / `.film` placements.
    /// Keeps a real part's key (never synthetic) — user-locked/user-image part first, otherwise earliest by release date.
    private static func foldFilmCollections(from entries: [(group: Group, title: HomeTitle)]) -> [HomeTitle] {
        struct EligibleFilm {
            var index: Int
            var group: Group
            var title: HomeTitle
            var collection: HomeFilmCollection
            var matchedTitle: String?
            var matchedYear: Int?
        }

        var output = entries.map(\.title)
        var byCollection: [String: [EligibleFilm]] = [:]

        for (idx, entry) in entries.enumerated() {
            let group = entry.group
            guard !group.isSeries, output[idx].kind == .film else { continue }
            guard !isNetworkKey(group.key),
                  !group.members.contains(where: isNetworkKey),
                  !group.items.contains(where: { $0.rawKind == .homeVideo || $0.rawKind == .recording }) else {
                continue
            }

            let collections = group.items.compactMap(\.row.filmCollection).filter {
                $0.provider.lowercased() == ArtworkService.tmdb.rawValue && !$0.collectionID.isEmpty && !$0.memberID.isEmpty
            }
            let distinctCollectionIDs = Set(collections.map(\.collectionID))
            let distinctMemberIDs = Set(collections.map(\.memberID))
            let resolvedCollection: HomeFilmCollection? = (distinctCollectionIDs.count == 1 && distinctMemberIDs.count == 1)
                ? collections.first : nil

            let placements = group.items.compactMap(\.row.placement).sorted { $0.updatedAt > $1.updatedAt }
            if let manual = placements.first {
                switch manual.role {
                case .standalone:
                    output[idx].hasStandalonePlacement = true
                    if let resolvedCollection {
                        output[idx].collectionID = resolvedCollection.collectionID
                        output[idx].collectionName = Self.nonEmpty(resolvedCollection.collectionName)
                    }
                    continue
                case .film, .episode, .special:
                    continue
                }
            }

            guard let collection = resolvedCollection else { continue }
            let matchedTitle = group.items.compactMap { Self.nonEmpty($0.matchedTitle) }.first
            let matchedYear = group.items.compactMap(\.matchedYear).first
            byCollection[collection.collectionID, default: []].append(
                EligibleFilm(index: idx, group: group, title: output[idx], collection: collection,
                             matchedTitle: matchedTitle, matchedYear: matchedYear)
            )
        }

        guard !byCollection.isEmpty else { return output }

        func combineSameMemberCopies(_ copies: [EligibleFilm]) -> (member: HomeMemberFilm, collectionName: String?) {
            // Rank copies deterministically without play order: user-locked/user-image first, then dated, then more items, then lexical.
            let ranked = copies.sorted { a, b in
                if a.title.isUserLocked != b.title.isUserLocked { return a.title.isUserLocked }
                let aDated = SeriesUnitScope.year(ofKey: a.title.key) != nil
                let bDated = SeriesUnitScope.year(ofKey: b.title.key) != nil
                if aDated != bDated { return aDated }
                if a.title.items.count != b.title.items.count { return a.title.items.count > b.title.items.count }
                return a.title.key < b.title.key
            }
            let lead = ranked[0]
            let collectionName = ranked.compactMap { Self.nonEmpty($0.collection.collectionName) }.first
            let releaseDate = ranked.compactMap { Self.nonEmpty($0.collection.releaseDate) }.first
            let matchedTitle = ranked.compactMap(\.matchedTitle).first
            let matchedYear = ranked.compactMap(\.matchedYear).first ?? releaseDate.flatMap { date -> Int? in
                date.count >= 4 ? Int(date.prefix(4)).flatMap { $0 > 0 ? $0 : nil } : nil
            }
            if ranked.count == 1 {
                let member = HomeMemberFilm(
                    title: lead.title,
                    isManual: false,
                    matchedTitle: matchedTitle,
                    matchedYear: matchedYear,
                    releaseDate: releaseDate,
                    tmdbMovieID: lead.collection.memberID
                )
                return (member, collectionName)
            }
            // Merge multiple surviving groups of the same movie ID (e.g., one with custom user image and one online) into one part.
            var combinedItems: [HomeItem] = []
            var seenItemIDs = Set<Int64>()
            for copy in ranked {
                for item in copy.title.items where seenItemIDs.insert(item.id).inserted {
                    combinedItems.append(item)
                }
            }
            combinedItems.sort { $0.lastPlayed != $1.lastPlayed ? $0.lastPlayed > $1.lastPlayed : $0.id > $1.id }
            var combinedKeys: [String] = []
            var seenKeys = Set<String>()
            for copy in ranked {
                for key in [copy.title.key] + copy.title.memberKeys where !key.isEmpty && seenKeys.insert(key).inserted {
                    combinedKeys.append(key)
                }
            }
            let resumeIndex = combinedItems.firstIndex(where: \.isResumable)
            let resume = combinedItems[resumeIndex ?? 0]
            let unfinished = resumeIndex != nil
            let finished = !unfinished && combinedItems.contains(where: \.isWatched)
            var progress = 0.0
            var remaining: Double? = nil
            if unfinished, resume.duration > 0 {
                progress = min(max(resume.resumePosition / resume.duration, 0), 1)
                remaining = resume.duration - resume.resumePosition
            } else if finished {
                progress = 1
            }
            var mergedTitle = lead.title
            mergedTitle.memberKeys = combinedKeys
            // Grouping by collection-member ID is a presentation fold, not an identity migration.
            // Never feed another copy's previously independent key into the winning poster run.
            let foreignKeys = ranked.dropFirst().flatMap { [$0.title.key] + $0.title.memberKeys + $0.title.absorbedFoldedKeys }
            mergedTitle.absorbedFoldedKeys = Array(Set(lead.title.absorbedFoldedKeys + foreignKeys).subtracting([lead.title.key])).sorted()
            mergedTitle.items = combinedItems
            mergedTitle.resumeItem = resume
            mergedTitle.lastPlayed = combinedItems[0].lastPlayed
            mergedTitle.progress = progress
            mergedTitle.isFinished = finished
            mergedTitle.isUnfinished = unfinished
            mergedTitle.remainingSeconds = remaining
            mergedTitle.canReveal = combinedItems.contains { $0.url.isFileURL }
            mergedTitle.isUserLocked = ranked.contains { $0.title.isUserLocked }
            let member = HomeMemberFilm(
                title: mergedTitle,
                isManual: false,
                matchedTitle: matchedTitle,
                matchedYear: matchedYear,
                releaseDate: releaseDate,
                tmdbMovieID: lead.collection.memberID
            )
            return (member, collectionName)
        }

        func partSortKey(_ part: HomeMemberFilm) -> (date: String, title: String, key: String) {
            let date: String
            if let rd = Self.nonEmpty(part.releaseDate) {
                date = rd
            } else if let y = part.matchedYear ?? part.title.year {
                date = String(format: "%04d-99-99", y)
            } else {
                date = "9999-99-99"
            }
            let name = (Self.nonEmpty(part.matchedTitle) ?? part.title.displayTitle).lowercased()
            return (date, name, part.title.key)
        }

        var absorbedIndices = Set<Int>()
        var replacements: [Int: HomeTitle] = [:]

        for collectionID in byCollection.keys.sorted() {
            guard let films = byCollection[collectionID] else { continue }
            let byMember = Dictionary(grouping: films) { $0.collection.memberID }
            // Must have at least 2 distinct owned films (one film owned in 2 copies stays a plain film tile, d4-refute #6).
            guard byMember.count >= 2 else { continue }

            var parts: [(member: HomeMemberFilm, collectionName: String?)] = []
            parts.reserveCapacity(byMember.count)
            for memberID in byMember.keys.sorted() {
                if let copies = byMember[memberID] {
                    parts.append(combineSameMemberCopies(copies))
                }
            }
            parts.sort { lhs, rhs in
                let a = partSortKey(lhs.member)
                let b = partSortKey(rhs.member)
                if a.date != b.date { return a.date < b.date }
                if a.title != b.title { return a.title < b.title }
                return a.key < b.key
            }

            let orderedParts = parts.map(\.member)
            // Display part (real key, never synthetic): user-locked/user-image part first (in release-date order),
            // otherwise the earliest part by release date. Play order never decides the key or poster.
            let displayPart = orderedParts.first(where: { $0.title.isUserLocked }) ?? orderedParts[0]
            let resolvedCollectionName = parts.compactMap(\.collectionName).first
                ?? Self.nonEmpty(displayPart.matchedTitle)
                ?? displayPart.title.displayTitle

            // Unfinished rule (070-decision §5): any part is resumable, OR an earlier part is watched and a later one is not.
            let resumableParts = orderedParts.filter { $0.title.isUnfinished }
            let watchedFlags = orderedParts.map { $0.title.isFinished }
            let watchedCount = watchedFlags.filter { $0 }.count
            let hasEarlierWatchedLaterUnwatched: Bool = {
                guard let firstWatched = watchedFlags.firstIndex(of: true) else { return false }
                return watchedFlags[(firstWatched + 1)...].contains(false)
            }()
            let isUnfinished = !resumableParts.isEmpty || hasEarlierWatchedLaterUnwatched
            let isFinished = !isUnfinished && watchedCount == orderedParts.count

            // Play target: resumable part (most recent if several), else first unwatched part by release date, else first part.
            let targetPart: HomeMemberFilm = {
                if !resumableParts.isEmpty {
                    return resumableParts.max { lhs, rhs in
                        if lhs.title.lastPlayed != rhs.title.lastPlayed { return lhs.title.lastPlayed < rhs.title.lastPlayed }
                        return lhs.title.key > rhs.title.key
                    } ?? resumableParts[0]
                }
                return orderedParts.first(where: { !$0.title.isFinished }) ?? orderedParts[0]
            }()
            let targetPartTitle = Self.nonEmpty(targetPart.matchedTitle) ?? targetPart.title.displayTitle

            // Tile progress: resumable part's fraction; else when unfinished, watchedParts / ownedParts; else 1 if finished, else 0.
            let progress: Double
            let remainingSeconds: Double?
            if targetPart.title.isUnfinished {
                progress = targetPart.title.progress
                remainingSeconds = targetPart.title.remainingSeconds
            } else if isUnfinished {
                progress = Double(watchedCount) / Double(orderedParts.count)
                remainingSeconds = nil
            } else if isFinished {
                progress = 1
                remainingSeconds = nil
            } else {
                progress = 0
                remainingSeconds = nil
            }

            let lastPlayed = orderedParts.map(\.title.lastPlayed).max() ?? displayPart.title.lastPlayed
            let canReveal = orderedParts.contains { $0.title.items.contains { $0.url.isFileURL } }
            let earliestYear = orderedParts.compactMap { $0.matchedYear ?? $0.title.year }.min()

            let tile = HomeTitle(
                key: displayPart.title.key,
                memberKeys: displayPart.title.memberKeys,
                displayTitle: resolvedCollectionName,
                kind: .film,
                guess: displayPart.title.guess,
                year: earliestYear,
                items: displayPart.title.items,
                resumeItem: targetPart.title.resumeItem,
                lastPlayed: lastPlayed,
                progress: progress,
                isFinished: isFinished,
                isUnfinished: isUnfinished,
                remainingSeconds: remainingSeconds,
                caption: .collection(count: orderedParts.count),
                canReveal: canReveal,
                memberFilms: orderedParts,
                resumesMemberFilmKey: targetPart.title.key,
                isUserLocked: displayPart.title.isUserLocked,
                onlineFoldedMemberKeys: displayPart.title.onlineFoldedMemberKeys,
                aliasMemberKeys: displayPart.title.aliasMemberKeys,
                absorbedFoldedKeys: displayPart.title.absorbedFoldedKeys,
                isCollection: true,
                collectionID: collectionID,
                collectionName: resolvedCollectionName,
                collectionPartCount: orderedParts.count,
                collectionTargetPartTitle: targetPartTitle,
                hasStandalonePlacement: false
            )

            let anchorIdx = films.map(\.index).min() ?? films[0].index
            replacements[anchorIdx] = tile
            for film in films where film.index != anchorIdx {
                absorbedIndices.insert(film.index)
            }
        }

        var finalTitles: [HomeTitle] = []
        finalTitles.reserveCapacity(output.count - absorbedIndices.count)
        for idx in output.indices where !absorbedIndices.contains(idx) {
            finalTitles.append(replacements[idx] ?? output[idx])
        }
        return finalTitles
    }

    private static func title(from group: Group) -> HomeTitle {
        let items = group.items
        let isSeries = group.isSeries
        let homeItems = items.map { entry in
            HomeItem(id: entry.row.mediaID, url: entry.row.url, title: entry.row.libraryTitle, season: entry.season, episode: entry.episode,
                     duration: entry.row.duration, resumePosition: entry.row.resumePosition, watched: entry.row.watched, lastPlayed: entry.row.lastPlayed,
                     sourceKey: entry.sourceKey)
        }
        let resumeIndex = homeItems.firstIndex(where: \.isResumable)
        let resume = homeItems[resumeIndex ?? 0]
        let resumeEntry = items[resumeIndex ?? 0]
        let unfinished = resumeIndex != nil
        let finished = !unfinished && homeItems.contains(where: \.isWatched)
        var progress = 0.0
        var remaining: Double?
        if unfinished, resume.duration > 0 {
            progress = min(max(resume.resumePosition / resume.duration, 0), 1)
            remaining = resume.duration - resume.resumePosition
        } else if finished {
            progress = 1
        }
        let ownItems = items.filter { $0.sourceKey.isEmpty || $0.sourceKey == group.key }
        let titlePool = ownItems.isEmpty ? items : ownItems
        let year = (ownItems.isEmpty ? nil : ownItems.compactMap(\.year).first) ?? resumeEntry.year ?? items.compactMap(\.year).first
        let caption: HomeCaption
        if !isSeries {
            caption = year.map(HomeCaption.year) ?? .none
        } else if unfinished, resume.season == 0 || (resume.season == nil && resumeEntry.isSpecial) {
            let detail: String? = {
                if let episodeTitle = resumeEntry.episodeTitle {
                    let cleaned = FlayerDisplayText.sanitized(episodeTitle).trimmingCharacters(in: .whitespacesAndNewlines)
                    if !cleaned.isEmpty { return cleaned }
                }
                return resumeEntry.specialTag
            }()
            caption = .special(
                episode: resume.episode,
                fractionalEpisode: resume.episode == nil ? resumeEntry.fractionalEpisode : nil,
                detail: (resume.episode == nil && resumeEntry.fractionalEpisode == nil) ? detail : nil
            )
        } else if unfinished, resume.season != nil || resume.episode != nil {
            caption = .episode(season: resume.season, episode: resume.episode)
        } else {
            caption = .episodeCount(homeItems.count)
        }
        // A manually placed film moved into a series as episode/special should not rename the series tile
        // when it happens to be the most recently played item; folded titles prefer the display key's own items.
        let titleSource = isSeries
            ? (titlePool.first { $0.row.placement == nil } ?? titlePool[0])
            : titlePool[0]
        let lockScope = Set([group.key] + group.onlineFoldedMembers)
        let isUserLocked = items.contains { ($0.sourceKey.isEmpty || lockScope.contains($0.sourceKey)) && $0.userLocked }
        return HomeTitle(key: group.key, memberKeys: group.members, displayTitle: titleSource.title, kind: isSeries ? .series : .film,
                         guess: items.map(\.guess).first { $0 != .unknown } ?? .unknown, year: year, items: homeItems, resumeItem: resume,
                         lastPlayed: homeItems[0].lastPlayed, progress: progress, isFinished: finished, isUnfinished: unfinished,
                         remainingSeconds: remaining, caption: caption, canReveal: resume.url.isFileURL,
                         isUserLocked: isUserLocked, onlineFoldedMemberKeys: group.onlineFoldedMembers,
                         aliasMemberKeys: group.aliasMembers, absorbedFoldedKeys: group.absorbedFoldedKeys)
    }
}
