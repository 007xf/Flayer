import Foundation

public enum TitleDetailKind: Equatable, Sendable {
    case film, series, other
}

/// Explains why a file was placed in a non-default group on a Home series page (Decisions 3, 4, 8).
public enum TitleDetailPlacementNote: Equatable, Sendable {
    /// Placed in 剧场版 by duration fallback (Decision 3).
    case byLengthFilm(folderLabel: String, fileMinutes: Int, episodeMinutes: Int)
    /// Placed in 特别篇 by duration fallback (Decision 3).
    case byLengthSpecial(folderLabel: String, fileMinutes: Int, episodeMinutes: Int, matchedName: String?)
    /// Placed by an explicit user choice in `media_placement` (Decision 4, 8).
    case manual
}

public struct TitleDetailTechnicalFacts: Equatable, Sendable {
    public struct Resolution: Equatable, Sendable {
        public let width: Int
        public let height: Int

        public init(width: Int, height: Int) {
            self.width = width
            self.height = height
        }
    }

    public let container: String?
    public let videoCodec: String?
    public let audioCodec: String?
    public let resolution: Resolution?
    public let audioTrackCount: Int?
    public let subtitleTrackCount: Int?
    /// nil = unavailable/unprobed, 0 = confirmed no chapters, positive = known count.
    public let chapterCount: Int?

    public init(container: String? = nil, videoCodec: String? = nil, audioCodec: String? = nil,
                resolution: Resolution? = nil, audioTrackCount: Int? = nil, subtitleTrackCount: Int? = nil) {
        self.init(container: container, videoCodec: videoCodec, audioCodec: audioCodec, resolution: resolution,
                  audioTrackCount: audioTrackCount, subtitleTrackCount: subtitleTrackCount, chapterCount: nil)
    }

    public init(container: String? = nil, videoCodec: String? = nil, audioCodec: String? = nil,
                resolution: Resolution? = nil, audioTrackCount: Int? = nil, subtitleTrackCount: Int? = nil,
                chapterCount: Int?) {
        self.container = container
        self.videoCodec = videoCodec
        self.audioCodec = audioCodec
        self.resolution = resolution
        self.audioTrackCount = audioTrackCount
        self.subtitleTrackCount = subtitleTrackCount
        self.chapterCount = chapterCount.flatMap { $0 >= 0 ? $0 : nil }
    }
}

/// One playable library file. A file spanning several episodes still produces one open request.
public struct TitleDetailFile: Equatable, Sendable, Identifiable {
    /// Another copy of the same episode (e.g., a drive copy when a local copy is primary, or another volume).
    public struct AlternateSource: Equatable, Sendable, Identifiable {
        public let id: Int64
        public let url: URL
        public let title: String
        public let duration: Double
        public let resumePosition: Double
        public let watched: Bool
        public let lastPlayed: Date?
        public let technical: TitleDetailTechnicalFacts

        public init(id: Int64, url: URL, title: String, duration: Double = 0, resumePosition: Double = 0,
                    watched: Bool = false, lastPlayed: Date? = nil, technical: TitleDetailTechnicalFacts = .init()) {
            self.id = id
            self.url = url
            self.title = title
            self.duration = duration.isFinite ? max(0, duration) : 0
            self.resumePosition = resumePosition.isFinite ? max(0, resumePosition) : 0
            self.watched = watched
            self.lastPlayed = lastPlayed
            self.technical = technical
        }

        init(file: TitleDetailFile) {
            self.init(id: file.id, url: file.url, title: file.title, duration: file.duration,
                      resumePosition: file.resumePosition, watched: file.watched, lastPlayed: file.lastPlayed,
                      technical: file.technical)
        }

    public var isResumable: Bool { HomeRules.isResumable(position: resumePosition, duration: duration) }
    public var isWatched: Bool { HomeRules.isWatched(watched: watched, position: resumePosition, duration: duration) }
    public var continueRequest: FlayerOpenRequest { .init(source: .url(url), startTime: isResumable ? resumePosition : 0) }
    public var playFromStartRequest: FlayerOpenRequest { .init(source: .url(url), startTime: 0) }
    }

    public let id: Int64
    public let url: URL
    public let title: String
    public let season: Int?
    public let seasonEnd: Int?
    public let episode: Int?
    public let episodeEnd: Int?
    public let episodeTitle: String?
    public let isSpecial: Bool
    public let fractionalEpisode: String?
    public let specialTag: String?
    public let duration: Double
    public let resumePosition: Double
    public let watched: Bool
    public let lastPlayed: Date?
    public let technical: TitleDetailTechnicalFacts
    public let frameThumbnailFile: URL?
    public let alternateSources: [AlternateSource]
    public let primaryResumePosition: Double
    public let primaryDuration: Double
    public let resumeSourceIsPrimary: Bool
    public let resumeSourceDuration: Double
    public let placementNote: TitleDetailPlacementNote?
    public let manualPlacement: MediaPlacementRecord?

    public init(id: Int64, url: URL, title: String, season: Int? = nil, seasonEnd: Int? = nil, episode: Int? = nil,
                episodeEnd: Int? = nil, episodeTitle: String? = nil, isSpecial: Bool = false,
                fractionalEpisode: String? = nil, specialTag: String? = nil, duration: Double = 0, resumePosition: Double = 0,
                watched: Bool = false, lastPlayed: Date? = nil, technical: TitleDetailTechnicalFacts = .init(),
                frameThumbnailFile: URL? = nil, alternateSources: [AlternateSource] = [],
                primaryResumePosition: Double? = nil, primaryDuration: Double? = nil,
                resumeSourceIsPrimary: Bool = true, resumeSourceDuration: Double? = nil,
                placementNote: TitleDetailPlacementNote? = nil, manualPlacement: MediaPlacementRecord? = nil) {
        self.id = id
        self.url = url
        self.title = title
        self.season = season
        self.seasonEnd = seasonEnd
        self.episode = episode
        self.episodeEnd = episodeEnd
        self.episodeTitle = episodeTitle
        self.isSpecial = isSpecial
        self.fractionalEpisode = fractionalEpisode
        self.specialTag = specialTag
        let clampedDuration = duration.isFinite ? max(0, duration) : 0
        let clampedResume = resumePosition.isFinite ? max(0, resumePosition) : 0
        self.duration = clampedDuration
        self.resumePosition = clampedResume
        self.watched = watched
        self.lastPlayed = lastPlayed
        self.technical = technical
        self.frameThumbnailFile = frameThumbnailFile
        self.alternateSources = alternateSources
        self.primaryResumePosition = primaryResumePosition.map { $0.isFinite ? max(0, $0) : 0 } ?? clampedResume
        self.primaryDuration = primaryDuration.map { $0.isFinite ? max(0, $0) : 0 } ?? clampedDuration
        self.resumeSourceIsPrimary = resumeSourceIsPrimary
        self.resumeSourceDuration = resumeSourceDuration.map { $0.isFinite ? max(0, $0) : 0 } ?? clampedDuration
        self.placementNote = placementNote
        self.manualPlacement = manualPlacement
    }

    func updating(
        season: Int?? = nil,
        seasonEnd: Int?? = nil,
        episode: Int?? = nil,
        episodeEnd: Int?? = nil,
        isSpecial: Bool? = nil,
        fractionalEpisode: String?? = nil,
        duration: Double? = nil,
        placementNote: TitleDetailPlacementNote?? = nil,
        manualPlacement: MediaPlacementRecord?? = nil
    ) -> TitleDetailFile {
        let resolvedDuration = duration ?? self.duration
        return TitleDetailFile(
            id: id,
            url: url,
            title: title,
            season: season ?? self.season,
            seasonEnd: seasonEnd ?? self.seasonEnd,
            episode: episode ?? self.episode,
            episodeEnd: episodeEnd ?? self.episodeEnd,
            episodeTitle: episodeTitle,
            isSpecial: isSpecial ?? self.isSpecial,
            fractionalEpisode: fractionalEpisode ?? self.fractionalEpisode,
            specialTag: specialTag,
            duration: resolvedDuration,
            resumePosition: resumePosition,
            watched: watched,
            lastPlayed: lastPlayed,
            technical: technical,
            frameThumbnailFile: frameThumbnailFile,
            alternateSources: alternateSources,
            primaryResumePosition: primaryResumePosition,
            primaryDuration: duration ?? primaryDuration,
            resumeSourceIsPrimary: resumeSourceIsPrimary,
            resumeSourceDuration: duration ?? resumeSourceDuration,
            placementNote: placementNote ?? self.placementNote,
            manualPlacement: manualPlacement ?? self.manualPlacement
        )
    }

    /// Every URL belonging to this entry (primary copy first, followed by alternate copies).
    public var allURLs: [URL] { [url] + alternateSources.map(\.url) }
    /// Positive database `media.id` values across the primary and alternate copies.
    public var allMediaIDs: [Int64] { ([id] + alternateSources.map(\.id)).filter { $0 > 0 } }
    /// Whether this entry represents `fileID` as its primary copy or one of its alternate copies.
    public func contains(fileID: Int64) -> Bool { id == fileID || alternateSources.contains { $0.id == fileID } }

    public var progressFraction: Double {
        if isWatched { return 1 }
        guard duration > 0 else { return 0 }
        return min(1, resumePosition / duration)
    }

    var isSpecialGroupMember: Bool { season == 0 || (season == nil && (isSpecial || fractionalEpisode != nil)) }

    /// Parses a decimal fractional episode label such as `"8.5"` or `"08.75"` into its whole episode number (`8`),
    /// numeric sort value (`8.5`), and normalized display label (`"8.5"`). Returns nil when absent or not a decimal.
    public static func decimalSpecialOrder(_ fractional: String?) -> (whole: Int, value: Double, normalized: String)? {
        guard let raw = fractional?.trimmingCharacters(in: .whitespacesAndNewlines),
              let dot = raw.firstIndex(of: "."),
              let whole = Int(raw[..<dot]), whole >= 0,
              let value = Double(raw), value.isFinite else {
            return nil
        }
        let suffix = String(raw[dot...])
        guard suffix.count > 1, suffix.dropFirst().allSatisfy(\.isNumber) else { return nil }
        return (whole, value, "\(whole)\(suffix)")
    }
    public var isResumable: Bool { HomeRules.isResumable(position: resumePosition, duration: duration) }
    public var isWatched: Bool { HomeRules.isWatched(watched: watched, position: resumePosition, duration: duration) }
    public var continueRequest: FlayerOpenRequest {
        guard !alternateSources.isEmpty else {
            return .init(source: .url(url), startTime: isResumable ? resumePosition : nil)
        }
        guard isResumable else {
            return .init(source: .url(url), startTime: 0)
        }
        if resumeSourceIsPrimary {
            return .init(source: .url(url), startTime: resumePosition)
        }
        if primaryDuration > 0, resumeSourceDuration > 0, abs(primaryDuration - resumeSourceDuration) <= 2.0 {
            return .init(source: .url(url), startTime: resumePosition)
        }
        let ownResumable = HomeRules.isResumable(position: primaryResumePosition, duration: primaryDuration)
        return .init(source: .url(url), startTime: ownResumable ? primaryResumePosition : 0)
    }
    public var playFromStartRequest: FlayerOpenRequest { .init(source: .url(url), startTime: 0) }

    /// Stable negative 64-bit FNV-1a id for files without a `media.id` row (in-memory only).
    /// Always strictly negative (`< 0`), so it can never collide with a SQLite `media.id` (`>= 1`).
    public static func ephemeralID(for url: URL) -> Int64 {
        let path = url.isFileURL ? url.standardizedFileURL.path : url.absoluteString
        var hash: UInt64 = 0xcbf29ce484222325
        for byte in path.utf8 { hash ^= UInt64(byte); hash = hash &* 0x100000001b3 }
        let signed = Int64(bitPattern: hash | 0x8000_0000_0000_0000)
        return signed == Int64.min ? -1 : signed
    }
}

public struct TitleDetailSeason: Equatable, Sendable, Identifiable {
    public enum ID: Hashable, Sendable {
        case films
        case specials
        case numbered(Int)
        case related(key: String)
        case relatedUnmatched(key: String)
        case unnumbered

        public var seasonNumber: Int? {
            switch self {
            case .films: nil
            case .specials: 0
            case .numbered(let number): number
            case .related: nil
            case .relatedUnmatched: nil
            case .unnumbered: nil
            }
        }

        public var isRelatedGroup: Bool {
            switch self {
            case .related, .relatedUnmatched: return true
            default: return false
            }
        }

        public var relatedKey: String? {
            switch self {
            case .related(let key), .relatedUnmatched(let key): return key
            default: return nil
            }
        }
    }

    public let id: ID
    public let episodes: [TitleDetailFile]
    public var seasonNumber: Int? { id.seasonNumber }
}

/// Classification of a non-season subfolder discovered directly under a verified series root (D2.2).
public enum TitleDetailUnitClassification: String, Equatable, Sendable {
    case episodeLike
    case filmLike
}

/// A non-season, non-films, non-ancillary subfolder discovered directly under a verified series root (D2.1).
public struct TitleDetailDiscoveredUnit: Equatable, Sendable, Identifiable {
    public var id: String { key }
    /// Stable trimmed relative key (e.g. `"0"`, `"雾港的回声"`, `"静默星图的计算"`).
    public let key: String
    /// Trimmed display folder name.
    public let folderName: String
    /// Folder URL on disk or ready remote drive.
    public let folderURL: URL
    /// True when the trimmed folder name is a weak unit (D1.4: 0-99 or Roman numeral II-XII).
    public let isWeakUnit: Bool
    /// Composite title (`"<anchor> <folderName>"` or `folderName` when already prefixed).
    public let compositeTitle: String
    /// Canonical composite title key shared with Home, Drive Browser, and `online_match_cache`.
    public let compositeKey: String
    /// Enclosing series folder's cleaned title and optional year.
    public let anchorTitle: String
    public let anchorYear: Int?
    /// Optional role word when the folder name describes a relation (`前传`, `后传`, `外传`, `总集篇`, `番外`/`OVA` …) (A3).
    public let roleWord: UnitRoleWord?
    /// Ordered video files inside this unit.
    public let files: [TitleDetailFile]
    /// Initial D2.2 classification (re-evaluated once durations settle).
    public let classification: TitleDetailUnitClassification

    public init(
        key: String,
        folderName: String,
        folderURL: URL,
        isWeakUnit: Bool,
        compositeTitle: String,
        compositeKey: String,
        anchorTitle: String,
        anchorYear: Int? = nil,
        roleWord: UnitRoleWord? = nil,
        files: [TitleDetailFile],
        classification: TitleDetailUnitClassification
    ) {
        self.key = key
        self.folderName = folderName
        self.folderURL = folderURL
        self.isWeakUnit = isWeakUnit
        self.compositeTitle = compositeTitle
        self.compositeKey = compositeKey
        self.anchorTitle = anchorTitle
        self.anchorYear = anchorYear
        self.roleWord = roleWord
        self.files = files
        self.classification = classification
    }
}

/// One related-series (`.related`) or unmatched-related (`.relatedUnmatched`) episode group on a Home series page (D2.5, UI spec §§0-2).
/// Strictly separated from the parent series' own `files`, `nextUp`, and regular-season playback queue.
public struct TitleDetailRelatedSeries: Equatable, Sendable, Identifiable {
    public var id: String { key }
    public let key: String
    public let folderName: String
    public let compositeKey: String
    public let compositeTitle: String
    /// Provider name (`tmdb`, `bangumi`, `tvmaze`, …) for the matched related entry (S3, A3).
    public let provider: String?
    /// Provider-scoped identifier (equals `tmdbSeriesID` for TMDB TV matches; holds Bangumi subject id for Bangumi matches).
    public let providerID: String?
    /// Content media of the matched entry (`tv` vs `movie`) so non-TV locks never trigger `/3/tv/<id>` (S3).
    public let contentMedia: TMDBMediaType?
    /// Matched TMDB TV series ID (non-nil only when `provider == "tmdb"` and `contentMedia != .movie`).
    public let tmdbSeriesID: String?
    public let matchedTitle: String?
    public let matchedYear: Int?
    public let isUserLocked: Bool
    public let posterFile: URL?
    /// Remote poster URL for non-TMDB matches (e.g. Bangumi fallback in A3) when no local cached file exists yet.
    public let posterURL: URL?
    public let folderURL: URL?
    public let episodes: [TitleDetailFile]
    /// Ambiguous Bangumi related candidates (A3: >= 2 matches) listed first when the user opens `匹配…`.
    public let suggestedCandidates: [ArtworkSearchCandidate]
    /// Non-nil when this related group represents a split-off season unit `(K, N)` (`K#sN`, 0.7.0 decision §1).
    public let splitUnitScope: SeriesUnitScope?

    /// True when this group represents a split-off season unit `(K, N)`.
    public var isSplitUnit: Bool { splitUnitScope != nil }

    /// True when this group has any matched online identity (TMDB TV or non-TMDB such as Bangumi).
    public var isMatched: Bool {
        tmdbSeriesID != nil || (provider != nil && providerID != nil)
    }

    /// True only when this group should fetch `/3/tv/<id>` TMDB TV details and season episodes (S3).
    public var canFetchTMDBTVData: Bool {
        guard let id = tmdbSeriesID, !id.isEmpty else { return false }
        let resolvedProvider = provider ?? ArtworkService.tmdb.rawValue
        return resolvedProvider == ArtworkService.tmdb.rawValue && contentMedia != .movie
    }

    public var seasonID: TitleDetailSeason.ID {
        isMatched ? .related(key: key) : .relatedUnmatched(key: key)
    }

    public init(
        key: String,
        folderName: String,
        compositeKey: String,
        compositeTitle: String,
        provider: String? = nil,
        providerID: String? = nil,
        contentMedia: TMDBMediaType? = nil,
        tmdbSeriesID: String? = nil,
        matchedTitle: String? = nil,
        matchedYear: Int? = nil,
        isUserLocked: Bool = false,
        posterFile: URL? = nil,
        posterURL: URL? = nil,
        folderURL: URL? = nil,
        episodes: [TitleDetailFile],
        suggestedCandidates: [ArtworkSearchCandidate] = [],
        splitUnitScope: SeriesUnitScope? = nil
    ) {
        self.key = key
        self.folderName = folderName
        self.compositeKey = compositeKey
        self.compositeTitle = compositeTitle
        let resolvedProvider = provider ?? (tmdbSeriesID != nil ? ArtworkService.tmdb.rawValue : nil)
        let resolvedProviderID = providerID ?? tmdbSeriesID
        let effectiveTMDBSeriesID: String? = {
            guard resolvedProvider == ArtworkService.tmdb.rawValue, contentMedia != .movie else { return nil }
            return tmdbSeriesID ?? resolvedProviderID
        }()
        self.provider = resolvedProvider
        self.providerID = resolvedProviderID
        self.contentMedia = contentMedia ?? (effectiveTMDBSeriesID != nil ? .tv : nil)
        self.tmdbSeriesID = effectiveTMDBSeriesID
        self.matchedTitle = matchedTitle
        self.matchedYear = matchedYear
        self.isUserLocked = isUserLocked
        self.posterFile = posterFile
        self.posterURL = posterURL
        self.folderURL = folderURL
        self.episodes = episodes
        self.suggestedCandidates = suggestedCandidates
        self.splitUnitScope = splitUnitScope
    }

    /// Display name for a `.related` segment/header when TMDB details are not loaded yet (UI spec §0).
    public func displayTitle(parentTitle: String, tmdbTitle: String? = nil) -> String {
        if let tmdb = tmdbTitle?.trimmingCharacters(in: .whitespacesAndNewlines), !tmdb.isEmpty { return tmdb }
        if let matched = matchedTitle?.trimmingCharacters(in: .whitespacesAndNewlines), !matched.isEmpty { return matched }
        let trimmedFolder = folderName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard isMatched else { return trimmedFolder }
        let trimmedParent = parentTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedParent.isEmpty else { return trimmedFolder }
        let parentKey = MediaTitleParser.titleKey(title: trimmedParent, year: nil)
        let folderKey = MediaTitleParser.titleKey(title: trimmedFolder, year: nil)
        if !parentKey.isEmpty && folderKey.hasPrefix(parentKey) {
            return trimmedFolder
        }
        return "\(trimmedParent) \(trimmedFolder)"
    }
}

/// What the season-scoped match dialog (`匹配本季…`, or the match dialog of a split unit's own page) needs (0.7.0 decision 3, UI spec 4).
public struct UnitMatchContext: Equatable, Sendable {
    /// `(anchor key K, folder season N)`: the unit the dialog acts on.
    public let scope: SeriesUnitScope
    /// Name of the unit's folder as the dialog's scope line shows it ("只改「第二季」文件夹里的 13 集").
    public let folderName: String
    public let fileCount: Int
    public let season: Int
    /// The text the search box starts with: the unit's stored matched title when split, else the unit's own alternate title when
    /// it differs from unit 1's, else `<anchor title> <N>`.
    public let initialQuery: String
    /// The anchor's own entry, always offered in the list (choosing it writes a locked `merge`). Its `providerID` is empty when no
    /// answer for the anchor is known yet (for example right after the 0.7.0 scope migration); the screen then passes
    /// `isAnchorCandidate: true` to `FlayerHomeService.choose(_:forUnit:isAnchorCandidate:)` for that row.
    public let anchorCandidate: ArtworkSearchCandidate?

    public init(scope: SeriesUnitScope, folderName: String, fileCount: Int, season: Int, initialQuery: String,
                anchorCandidate: ArtworkSearchCandidate?) {
        self.scope = scope
        self.folderName = folderName
        self.fileCount = fileCount
        self.season = season
        self.initialQuery = initialQuery
        self.anchorCandidate = anchorCandidate
    }
}

/// One theatrical film entry shown inside a series' `剧场版` group on a Home title detail page.
/// Kept strictly separate from `TitleDetailLocal.seasons` and `TitleDetailLocal.files` so series poster,
/// series TMDB lookup, `nextUp`, and episode queues remain episode-only.
public struct TitleDetailMemberFilm: Equatable, Sendable, Identifiable {
    public let id: String
    public let homeKey: String?
    public let memberKeys: [String]
    public let file: TitleDetailFile
    public let files: [TitleDetailFile]
    public let lockedTMDBMovieID: String?
    /// Hand or automatic TMDB TV series ID when a film-like unit (short web series) or locked TV match is represented in `剧场版` (D2.5, D3.3).
    public let lockedTMDBTVSeriesID: String?
    public let isUserLocked: Bool
    public let matchedTitle: String?
    public let matchedYear: Int?
    public let posterFile: URL?
    public let manualPlacement: MediaPlacementRecord?
    public let placementNote: TitleDetailPlacementNote?
    public let descriptor: SeriesFilmRules.ParsedFilmDescriptor
    /// Subfolder name when this film entry represents a subfolder unit under the series root (D2.2, UI spec §3).
    public let unitFolderName: String?
    /// Composite title key for a subfolder unit so `匹配…` applies to the whole unit (D2.6).
    public let unitCompositeKey: String?
    /// Provider name for non-TMDB matches (e.g. Bangumi fallback in A3).
    public let provider: String?
    /// Provider-scoped ID for non-TMDB matches.
    public let providerID: String?
    /// Remote poster URL for non-TMDB matches when no local poster file exists yet.
    public let posterURL: URL?
    /// Ambiguous Bangumi related candidates (A3: >= 2 matches) listed first in `匹配…`.
    public let suggestedCandidates: [ArtworkSearchCandidate]
    /// Release date from `film_collection_member` (YYYY-MM-DD) for film collection part ordering (070-decision §5).
    public let releaseDate: String?

    public init(
        id: String,
        homeKey: String? = nil,
        memberKeys: [String] = [],
        file: TitleDetailFile,
        files: [TitleDetailFile]? = nil,
        lockedTMDBMovieID: String? = nil,
        lockedTMDBTVSeriesID: String? = nil,
        isUserLocked: Bool = false,
        matchedTitle: String? = nil,
        matchedYear: Int? = nil,
        posterFile: URL? = nil,
        posterURL: URL? = nil,
        provider: String? = nil,
        providerID: String? = nil,
        manualPlacement: MediaPlacementRecord? = nil,
        placementNote: TitleDetailPlacementNote? = nil,
        descriptor: SeriesFilmRules.ParsedFilmDescriptor = .init(partNumber: nil, subtitle: nil),
        unitFolderName: String? = nil,
        unitCompositeKey: String? = nil,
        suggestedCandidates: [ArtworkSearchCandidate] = [],
        releaseDate: String? = nil
    ) {
        self.id = id
        self.homeKey = homeKey
        self.memberKeys = memberKeys
        self.file = file
        let resolvedFiles = (files?.isEmpty == false) ? files! : [file]
        self.files = resolvedFiles
        self.lockedTMDBMovieID = lockedTMDBMovieID
        self.lockedTMDBTVSeriesID = lockedTMDBTVSeriesID
        self.isUserLocked = isUserLocked
        self.matchedTitle = matchedTitle
        self.matchedYear = matchedYear
        self.posterFile = posterFile
        self.posterURL = posterURL
        self.provider = provider ?? ((lockedTMDBMovieID != nil || lockedTMDBTVSeriesID != nil) ? ArtworkService.tmdb.rawValue : nil)
        self.providerID = providerID ?? lockedTMDBMovieID ?? lockedTMDBTVSeriesID
        self.manualPlacement = manualPlacement
        self.placementNote = placementNote
        self.descriptor = descriptor
        self.unitFolderName = unitFolderName
        self.unitCompositeKey = unitCompositeKey
        self.suggestedCandidates = suggestedCandidates
        self.releaseDate = releaseDate
    }

    public var allURLs: [URL] { files.flatMap(\.allURLs) }
    public var allMediaIDs: [Int64] { files.flatMap(\.allMediaIDs) }
    public var isResumable: Bool { file.isResumable }
    public var isWatched: Bool { file.isWatched }
    public var lastPlayed: Date? { files.compactMap(\.lastPlayed).max() ?? file.lastPlayed }

    public func contains(fileID: Int64) -> Bool {
        file.contains(fileID: fileID) || files.contains { $0.contains(fileID: fileID) }
    }

    public func contains(url: URL) -> Bool {
        files.contains { entry in
            TitleDetailQueueBuilder.urlsMatch(entry.url, url)
                || entry.alternateSources.contains { TitleDetailQueueBuilder.urlsMatch($0.url, url) }
        }
    }

    func updating(file newFile: TitleDetailFile) -> TitleDetailMemberFilm {
        let updatedFiles = files.map { $0.id == newFile.id ? newFile : $0 }
        return TitleDetailMemberFilm(
            id: id,
            homeKey: homeKey,
            memberKeys: memberKeys,
            file: newFile,
            files: updatedFiles,
            lockedTMDBMovieID: lockedTMDBMovieID,
            lockedTMDBTVSeriesID: lockedTMDBTVSeriesID,
            isUserLocked: isUserLocked,
            matchedTitle: matchedTitle,
            matchedYear: matchedYear,
            posterFile: posterFile,
            manualPlacement: manualPlacement,
            placementNote: placementNote,
            descriptor: descriptor,
            unitFolderName: unitFolderName,
            unitCompositeKey: unitCompositeKey,
            releaseDate: releaseDate
        )
    }
}

public struct TitleDetailLocal: Equatable, Sendable, Identifiable {
    public var id: String { titleKey }
    public let titleKey: String
    public let displayTitle: String
    public let year: Int?
    public let kind: TitleDetailKind
    public let posterFile: URL?
    public let files: [TitleDetailFile]
    public let seasons: [TitleDetailSeason]
    public let nextUp: TitleDetailFile?
    public let playbackFile: TitleDetailFile?
    /// The page was opened on this file (a file clicked in a drive folder): it is the playback file whatever else is next up.
    public let pinnedFileID: Int64?
    /// The files come from a drive folder listing, not from the library (the page differs in its texts, its menus and what it plays).
    public let isDrive: Bool
    /// User-locked matched title from `artwork.matched_title` (non-nil only when the title has a user-locked online match).
    public let matchedTitle: String?
    /// Theatrical films belonging to this series (empty for non-series and always empty for drive pages, Decision 14).
    public let films: [TitleDetailMemberFilm]
    /// When the Home tile was resuming a member film, opening the page selects `剧场版` and this film (Decision 9).
    public let initialFilmKey: String?
    /// Related-series and unmatched-related episode groups shown in the picker after numbered seasons (D2.5, UI spec §0).
    /// Always empty for non-series and drive pages.
    public let relatedSeries: [TitleDetailRelatedSeries]
    /// Raw subfolder units discovered under verified series roots, carried for 5-tier unit resolution in `TitleDetailModel`.
    public let discoveredUnits: [TitleDetailDiscoveredUnit]
    /// True when the title's active artwork row (or split unit decision) is user-locked (user image or hand match).
    public let isUserLocked: Bool
    /// Non-nil when this page is a split unit's own page (`K#sN`).
    public let splitUnitScope: SeriesUnitScope?
    /// Unit decisions (`split` or `merge`) known for this series' anchor key, keyed by folder season number.
    public let unitDecisionsBySeason: [Int: SeriesUnitDecision]
    /// True when this page represents a folded TMDB film collection (`kind` stays `.film`, parts live in `films`, 070-decision §5).
    public let isCollection: Bool
    /// TMDB collection ID when `isCollection == true`.
    public let collectionID: String?
    /// Localized collection name when `isCollection == true`.
    public let collectionName: String?
    /// The distinct unit (folder-season) numbers >= 1 of this key, ascending (0.7.0 decision 1, "two or more units").
    /// Precomputed once during initialization (off-main when built by reader/service/discoverer) so repeated view/menu
    /// accesses perform zero `MediaTitleParser.parse` calls.
    public let unitSeasons: [Int]

    private enum CachedFolderSeason: Equatable, Sendable {
        case none
        case season(Int)

        var seasonNumber: Int? {
            if case .season(let number) = self { return number }
            return nil
        }
    }

    /// Precomputed folder-season unit files by season number (N >= 2) for O(1) lookups without re-parsing on the main actor.
    private let folderSeasonFilesBySeason: [Int: [TitleDetailFile]]
    /// Per-URL folder-season parse cache carried across `replacing(...)` so main-actor rebuilds never re-parse unchanged URLs.
    private let folderSeasonByURL: [URL: CachedFolderSeason]

    #if DEBUG
    private final class ParseObserverRegistry: @unchecked Sendable {
        private let lock = NSLock()
        private var observers: [UUID: @Sendable (URL) -> Void] = [:]

        func add(_ observer: @escaping @Sendable (URL) -> Void) -> UUID {
            let id = UUID()
            lock.withLock { observers[id] = observer }
            return id
        }

        func remove(_ id: UUID) {
            _ = lock.withLock { observers.removeValue(forKey: id) }
        }

        func notify(_ url: URL) {
            let snapshot = lock.withLock { Array(observers.values) }
            for observer in snapshot { observer(url) }
        }
    }

    private static let parseObserverRegistry = ParseObserverRegistry()

    /// Test-only hook observing every `MediaTitleParser.parse(url:)` invocation made by `TitleDetailLocal`'s unit-season cache.
    static func withUnitParseObserverForTesting<T>(
        _ observer: @escaping @Sendable (URL) -> Void,
        body: () throws -> T
    ) rethrows -> T {
        let id = parseObserverRegistry.add(observer)
        defer { parseObserverRegistry.remove(id) }
        return try body()
    }
    #endif

    public var backdropFile: URL? { playbackFile?.frameThumbnailFile ?? files.lazy.compactMap(\.frameThumbnailFile).first }
    public var backdropSource: URL? {
        if let url = playbackFile?.url, url.isFileURL { return url }
        return files.first { $0.url.isFileURL }?.url
    }
    /// True when this detail page represents a resumed web video (`network-<mediaID>` key).
    public var isWebVideo: Bool { HomeModelBuilder.isNetworkKey(titleKey) }
    public var continueRequest: FlayerOpenRequest? { playbackFile?.continueRequest }
    public var playFromStartRequest: FlayerOpenRequest? { playbackFile?.playFromStartRequest }

    public func film(forFileID fileID: Int64) -> TitleDetailMemberFilm? {
        films.first { $0.contains(fileID: fileID) }
    }

    public func film(forURL url: URL) -> TitleDetailMemberFilm? {
        films.first { $0.contains(url: url) }
    }

    public func relatedGroup(for key: String) -> TitleDetailRelatedSeries? {
        relatedSeries.first { $0.key == key }
    }

    public func relatedGroup(forSplitSeason season: Int) -> TitleDetailRelatedSeries? {
        relatedSeries.first { $0.splitUnitScope?.season == season }
    }

    private static func folderSeasonNumber(for url: URL) -> Int? {
        #if DEBUG
        parseObserverRegistry.notify(url)
        #endif
        let parsed = MediaTitleParser.parse(url: url)
        guard parsed.seasonFromFolder, let season = parsed.season, season >= 2 else { return nil }
        return season
    }

    /// The files of a numbered season `season` (>= 2) of this page that come from a folder label (a candidate or merged unit).
    /// O(1) lookup against the map precomputed during initialization.
    func folderSeasonFiles(season: Int) -> [TitleDetailFile] {
        guard season >= 2 else { return [] }
        return folderSeasonFilesBySeason[season] ?? []
    }

    /// True when numbered season `season` (>= 2) has at least one folder-season unit file (O(1), precomputed).
    func hasFolderSeasonFiles(season: Int) -> Bool {
        guard season >= 2 else { return false }
        return !(folderSeasonFilesBySeason[season]?.isEmpty ?? true)
    }

    /// The key has two or more units, so the screen may offer `匹配本季…` (O(1), precomputed).
    public var hasMultipleUnits: Bool { unitSeasons.count >= 2 }

    public func relatedGroup(containing url: URL) -> TitleDetailRelatedSeries? {
        relatedSeries.first { group in
            group.episodes.contains { file in
                TitleDetailQueueBuilder.urlsMatch(file.url, url)
                    || file.alternateSources.contains { TitleDetailQueueBuilder.urlsMatch($0.url, url) }
            }
        }
    }

    public func file(forID fileID: Int64) -> TitleDetailFile? {
        if let ep = files.first(where: { $0.contains(fileID: fileID) }) { return ep }
        for group in relatedSeries {
            if let ep = group.episodes.first(where: { $0.contains(fileID: fileID) }) { return ep }
        }
        if let film = film(forFileID: fileID) {
            return film.files.first(where: { $0.contains(fileID: fileID) }) ?? film.file
        }
        return nil
    }

    public init(titleKey: String, displayTitle: String, year: Int? = nil, kind: TitleDetailKind, posterFile: URL? = nil,
                files: [TitleDetailFile], preferredFileID: Int64? = nil, pinnedFileID: Int64? = nil, isDrive: Bool = false,
                matchedTitle: String? = nil, films: [TitleDetailMemberFilm] = [], initialFilmKey: String? = nil,
                relatedSeries: [TitleDetailRelatedSeries] = [], discoveredUnits: [TitleDetailDiscoveredUnit] = [],
                isUserLocked: Bool = false, splitUnitScope: SeriesUnitScope? = nil,
                unitDecisionsBySeason: [Int: SeriesUnitDecision] = [:],
                isCollection: Bool = false, collectionID: String? = nil, collectionName: String? = nil,
                fileExists: (URL) -> Bool = { FileManager.default.fileExists(atPath: $0.path) }) {
        self.init(
            titleKey: titleKey,
            displayTitle: displayTitle,
            year: year,
            kind: kind,
            posterFile: posterFile,
            files: files,
            preferredFileID: preferredFileID,
            pinnedFileID: pinnedFileID,
            isDrive: isDrive,
            matchedTitle: matchedTitle,
            films: films,
            initialFilmKey: initialFilmKey,
            relatedSeries: relatedSeries,
            discoveredUnits: discoveredUnits,
            isUserLocked: isUserLocked,
            splitUnitScope: splitUnitScope,
            unitDecisionsBySeason: unitDecisionsBySeason,
            isCollection: isCollection,
            collectionID: collectionID,
            collectionName: collectionName,
            cachedFolderSeasons: [:],
            fileExists: fileExists
        )
    }

    private init(titleKey: String, displayTitle: String, year: Int?, kind: TitleDetailKind, posterFile: URL?,
                 files: [TitleDetailFile], preferredFileID: Int64?, pinnedFileID: Int64?, isDrive: Bool,
                 matchedTitle: String?, films: [TitleDetailMemberFilm], initialFilmKey: String?,
                 relatedSeries: [TitleDetailRelatedSeries], discoveredUnits: [TitleDetailDiscoveredUnit],
                 isUserLocked: Bool, splitUnitScope: SeriesUnitScope?,
                 unitDecisionsBySeason: [Int: SeriesUnitDecision],
                 isCollection: Bool, collectionID: String?, collectionName: String?,
                 cachedFolderSeasons: [URL: CachedFolderSeason],
                 fileExists: (URL) -> Bool) {
        self.titleKey = titleKey
        self.isDrive = isDrive
        self.matchedTitle = matchedTitle
        self.displayTitle = displayTitle
        self.year = year
        self.kind = kind
        self.posterFile = posterFile
        self.isUserLocked = isUserLocked
        let resolvedSplitScope = splitUnitScope ?? SeriesUnitScope.parse(titleKey)
        self.splitUnitScope = resolvedSplitScope
        self.unitDecisionsBySeason = unitDecisionsBySeason
        let resolvedCollection = isCollection && !isDrive && kind != .series
        self.isCollection = resolvedCollection
        self.collectionID = resolvedCollection ? collectionID : nil
        self.collectionName = resolvedCollection ? collectionName : nil
        let resolvedFilms: [TitleDetailMemberFilm] = {
            if resolvedCollection { return films }
            guard kind == .series else { return [] }
            // Decision 14: Home library member films never appear on drive detail pages,
            // while 0.6.2 S3 unit-discovered films (`unitFolderName != nil`) do.
            return isDrive ? films.filter { $0.unitFolderName != nil } : films
        }()
        self.films = resolvedFilms
        if let initialFilmKey, resolvedFilms.contains(where: { $0.id == initialFilmKey }) {
            self.initialFilmKey = initialFilmKey
        } else {
            self.initialFilmKey = nil
        }
        let resolvedUnits = (kind == .series) ? discoveredUnits : []
        self.discoveredUnits = resolvedUnits

        let baseSeasons = kind == .series ? Self.group(files, mergeCopies: !isDrive, fileExists: fileExists) : []
        let resolvedRelated: [TitleDetailRelatedSeries]
        if kind == .series && !relatedSeries.isEmpty {
            let nonEmpty = relatedSeries.filter { !$0.episodes.isEmpty }
            let matchedRelated = nonEmpty
                .filter(\.isMatched)
                .sorted { lhs, rhs in
                    switch (lhs.matchedYear, rhs.matchedYear) {
                    case let (a?, b?) where a != b: return a < b
                    case (_?, nil): return true
                    case (nil, _?): return false
                    default: break
                    }
                    let lt = lhs.displayTitle(parentTitle: displayTitle)
                    let rt = rhs.displayTitle(parentTitle: displayTitle)
                    let cmp = lt.localizedStandardCompare(rt)
                    if cmp != .orderedSame { return cmp == .orderedAscending }
                    return lhs.key < rhs.key
                }
            let unmatchedRelated = nonEmpty
                .filter { !$0.isMatched }
                .sorted { lhs, rhs in
                    let cmp = lhs.folderName.localizedStandardCompare(rhs.folderName)
                    if cmp != .orderedSame { return cmp == .orderedAscending }
                    return lhs.key < rhs.key
                }
            resolvedRelated = matchedRelated + unmatchedRelated
        } else {
            resolvedRelated = []
        }
        self.relatedSeries = resolvedRelated

        // UI spec §0 order: 特别篇, numbered seasons, related series, unmatched related groups, 未编号.
        if kind == .series {
            let beforeUnnumbered = baseSeasons.filter { $0.id != .unnumbered }
            let unnumberedSeasons = baseSeasons.filter { $0.id == .unnumbered }
            let relatedSeasons = resolvedRelated.map { group in
                TitleDetailSeason(id: group.seasonID, episodes: group.episodes.sorted(by: Self.compareEpisodes))
            }
            self.seasons = beforeUnnumbered + relatedSeasons + unnumberedSeasons
        } else {
            self.seasons = []
        }

        let resolvedFiles = kind == .series ? baseSeasons.flatMap(\.episodes) : files
        self.files = resolvedFiles

        // Precompute folder-season unit facts once here (off-main when built by reader/service/discoverer) so repeated
        // main-actor reads (`unitSeasons`, `hasMultipleUnits`, `folderSeasonFiles(season:)`) perform zero parsing.
        if kind == .series {
            var parsedByURL: [URL: CachedFolderSeason] = [:]
            var folderBySeason: [Int: [TitleDetailFile]] = [:]
            var foundSeasons = Set<Int>()
            if let scope = resolvedSplitScope {
                foundSeasons.insert(1)
                foundSeasons.insert(scope.season)
            }
            for group in resolvedRelated {
                if let scope = group.splitUnitScope { foundSeasons.insert(scope.season) }
            }
            for (season, decision) in unitDecisionsBySeason where decision.isSplit && season >= 2 {
                foundSeasons.insert(season)
            }
            for seasonGroup in baseSeasons {
                switch seasonGroup.id {
                case .numbered(1):
                    if resolvedSplitScope == nil, !seasonGroup.episodes.isEmpty {
                        foundSeasons.insert(1)
                    }
                case .numbered(let season) where season >= 2:
                    var matched: [TitleDetailFile] = []
                    for file in seasonGroup.episodes where !file.isSpecialGroupMember {
                        let cached: CachedFolderSeason
                        if let existing = cachedFolderSeasons[file.url] {
                            cached = existing
                        } else if let already = parsedByURL[file.url] {
                            cached = already
                        } else {
                            let parsed = Self.folderSeasonNumber(for: file.url)
                            cached = parsed.map(CachedFolderSeason.season) ?? .none
                        }
                        parsedByURL[file.url] = cached
                        if cached.seasonNumber == season {
                            matched.append(file)
                        }
                    }
                    if !matched.isEmpty {
                        folderBySeason[season] = matched
                        if resolvedSplitScope == nil {
                            foundSeasons.insert(season)
                        }
                    }
                default:
                    break
                }
            }
            self.folderSeasonByURL = parsedByURL
            self.folderSeasonFilesBySeason = folderBySeason
            self.unitSeasons = foundSeasons.sorted()
        } else {
            self.folderSeasonByURL = [:]
            self.folderSeasonFilesBySeason = [:]
            self.unitSeasons = []
        }

        // Specials sort first in the picker but only count as next up when nothing else is unwatched.
        // Rows moved out of their season (manually or by length) and related-series episodes never count as parent next-up (D2.5).
        let ordered = baseSeasons.flatMap(\.episodes)
        let next = ordered.first { !$0.watched && !$0.isSpecialGroupMember }
            ?? ordered.first { !$0.watched && $0.placementNote == nil }
        self.nextUp = next
        // The wall tile resumes `preferredFileID`; when that file is resumable the page's Continue must agree with it.
        let preferred = preferredFileID.flatMap { id in resolvedFiles.first { $0.contains(fileID: id) } }
        let pinned = pinnedFileID.flatMap { id in resolvedFiles.first { $0.contains(fileID: id) } }
        self.pinnedFileID = pinned?.id
        if let pinned {
            self.playbackFile = pinned
        } else if let preferred, preferred.isResumable {
            self.playbackFile = preferred
        } else {
            self.playbackFile = next ?? preferred ?? resolvedFiles.first
        }
    }

    /// A copy with other files and optionally other related groups, films, discovered units or pinned file, carrying every
    /// other field of this page (title, year, kind, poster, drive flag, matched title, initial film, the unit lock and the unit
    /// scope data). Every rebuild of a page that starts from an existing `TitleDetailLocal` goes through this helper so that
    /// `isUserLocked`, `splitUnitScope` and `unitDecisionsBySeason` are never dropped (070 decision 1).
    /// `nil` keeps this page's own value; `preferredFileID` is the file the next-up logic prefers.
    func replacing(files: [TitleDetailFile],
                   preferredFileID: Int64? = nil,
                   films: [TitleDetailMemberFilm]? = nil,
                   relatedSeries: [TitleDetailRelatedSeries]? = nil,
                   discoveredUnits: [TitleDetailDiscoveredUnit]? = nil,
                   pinnedFileID: Int64?? = nil,
                   fileExists: (URL) -> Bool = { FileManager.default.fileExists(atPath: $0.path) }) -> TitleDetailLocal {
        TitleDetailLocal(
            titleKey: titleKey,
            displayTitle: displayTitle,
            year: year,
            kind: kind,
            posterFile: posterFile,
            files: files,
            preferredFileID: preferredFileID,
            pinnedFileID: pinnedFileID ?? self.pinnedFileID,
            isDrive: isDrive,
            matchedTitle: matchedTitle,
            films: films ?? self.films,
            initialFilmKey: initialFilmKey,
            relatedSeries: relatedSeries ?? self.relatedSeries,
            discoveredUnits: discoveredUnits ?? self.discoveredUnits,
            isUserLocked: isUserLocked,
            splitUnitScope: splitUnitScope,
            unitDecisionsBySeason: unitDecisionsBySeason,
            isCollection: isCollection,
            collectionID: collectionID,
            collectionName: collectionName,
            cachedFolderSeasons: folderSeasonByURL,
            fileExists: fileExists
        )
    }

    private enum EpisodeMergeKey: Hashable {
        case numbered(episode: Int, episodeEnd: Int?, specialTag: String?, originSeason: Int?)
        case fractional(label: String, normalizedTitle: String)
        case fractionalUntitled(label: String, originSeason: Int?)
    }

    private static func sourceRootKey(of url: URL) -> String {
        if url.isFileURL {
            let components = url.standardizedFileURL.pathComponents
            if components.count >= 3, components[0] == "/", components[1] == "Volumes", !components[2].isEmpty {
                return "volume:" + components[2]
            }
            return "volume:/"
        }
        let scheme = (url.scheme ?? "").lowercased()
        let host = (url.host ?? "").lowercased()
        let port = url.port.map { ":\($0)" } ?? ""
        return "remote:\(scheme)://\(host)\(port)"
    }

    private static func fractionalSortKey(_ label: String?) -> (Int, Int)? {
        guard let label else { return nil }
        let parts = label.split(separator: ".", maxSplits: 1, omittingEmptySubsequences: false)
        guard parts.count == 2, let whole = Int(parts[0]) else { return nil }
        let fracStr = String(parts[1])
        guard (1...2).contains(fracStr.count), fracStr.allSatisfy({ $0.isASCII && $0.isNumber }),
              let rawFrac = Int(fracStr) else { return nil }
        let hundredths = fracStr.count == 1 ? rawFrac * 10 : rawFrac
        return (whole, hundredths)
    }

    private static func group(_ files: [TitleDetailFile], mergeCopies: Bool,
                              fileExists: (URL) -> Bool) -> [TitleDetailSeason] {
        let groups = Dictionary(grouping: files) { file -> TitleDetailSeason.ID in
            if file.isSpecialGroupMember { return .specials }
            if let season = file.season, season > 0 { return .numbered(season) }
            return .unnumbered
        }
        return groups.map { id, seasonFiles in
            let entries: [TitleDetailFile] = mergeCopies
                ? mergeEpisodeCopies(seasonFiles, isSpecials: id == .specials, fileExists: fileExists)
                : seasonFiles
            return TitleDetailSeason(id: id, episodes: entries.sorted(by: Self.compareEpisodes))
        }.sorted { left, right in
            switch (left.seasonNumber, right.seasonNumber) {
            case let (a?, b?): return a < b
            case (_?, nil): return true
            default: return false
            }
        }
    }

    /// Strict total order for episode rows (D4.1, S5): season (numbered seasons before nil), episode, episode end,
    /// fractional episode; unnumbered files after numbered ones by `localizedStandardCompare` on whitespace-collapsed
    /// width-folded name, then path, then id.
    static func compareEpisodes(_ left: TitleDetailFile, _ right: TitleDetailFile) -> Bool {
        let ls = left.season ?? Int.max
        let rs = right.season ?? Int.max
        if ls != rs { return ls < rs }
        switch (left.episode, right.episode) {
        case let (a?, b?) where a != b: return a < b
        case let (a?, b?) where a == b:
            let leftEnd = (left.episodeEnd == a) ? nil : left.episodeEnd
            let rightEnd = (right.episodeEnd == b) ? nil : right.episodeEnd
            if leftEnd != rightEnd { return (leftEnd ?? a) < (rightEnd ?? b) }
        case (_?, nil): return true
        case (nil, _?): return false
        default:
            switch (Self.fractionalSortKey(left.fractionalEpisode), Self.fractionalSortKey(right.fractionalEpisode)) {
            case let (a?, b?) where a != b: return a < b
            case (_?, nil): return true
            case (nil, _?): return false
            default: break
            }
        }
        let leftName = MediaTitleParser.collapsedWidthFoldedName(left.title)
        let rightName = MediaTitleParser.collapsedWidthFoldedName(right.title)
        let cmp = leftName.localizedStandardCompare(rightName)
        if cmp != .orderedSame { return cmp == .orderedAscending }
        if left.url.path != right.url.path { return left.url.path < right.url.path }
        return left.id < right.id
    }

    private static func mergeEpisodeCopies(_ files: [TitleDetailFile],
                                           isSpecials: Bool,
                                           fileExists: (URL) -> Bool) -> [TitleDetailFile] {
        var unnumbered: [TitleDetailFile] = []
        var byKey: [EpisodeMergeKey: [TitleDetailFile]] = [:]
        var keyOrder: [EpisodeMergeKey] = []
        for file in files {
            let key: EpisodeMergeKey
            if let episode = file.episode {
                let effectiveEnd = (file.episodeEnd == episode) ? nil : file.episodeEnd
                let tag = isSpecials ? file.specialTag : nil
                let originSeason = isSpecials ? MediaTitleParser.specialOriginSeason(of: file.url) : nil
                key = .numbered(episode: episode, episodeEnd: effectiveEnd, specialTag: tag, originSeason: originSeason)
            } else if let fractional = file.fractionalEpisode, !fractional.isEmpty {
                let normalizedTitle = MediaTitleParser.titleKey(title: file.episodeTitle ?? "", year: nil)
                if normalizedTitle.isEmpty {
                    let originSeason = isSpecials ? MediaTitleParser.specialOriginSeason(of: file.url) : nil
                    key = .fractionalUntitled(label: fractional, originSeason: originSeason)
                } else {
                    key = .fractional(label: fractional, normalizedTitle: normalizedTitle)
                }
            } else {
                unnumbered.append(file)
                continue
            }
            if byKey[key] == nil { keyOrder.append(key) }
            byKey[key, default: []].append(file)
        }
        var result: [TitleDetailFile] = []
        result.reserveCapacity(keyOrder.count + unnumbered.count)
        for key in keyOrder {
            guard let bucket = byKey[key], !bucket.isEmpty else { continue }
            if bucket.count == 1 {
                result.append(bucket[0])
                continue
            }
            if case .fractionalUntitled = key {
                let distinctSources = Set(bucket.map { sourceRootKey(of: $0.url) })
                if distinctSources.count != bucket.count {
                    result.append(contentsOf: bucket)
                    continue
                }
            }
            result.append(mergeCopies(bucket, fileExists: fileExists))
        }
        result.append(contentsOf: unnumbered)
        return result
    }

    private static func normalizedURLKey(_ url: URL) -> String {
        url.isFileURL ? url.standardizedFileURL.path : url.absoluteString
    }

    private static func mergeCopies(_ bucket: [TitleDetailFile],
                                    fileExists: (URL) -> Bool) -> TitleDetailFile {
        // Flatten any pre-existing alternates safely while deduplicating identical URLs.
        var expanded: [TitleDetailFile] = []
        var seenURLs = Set<String>()
        for item in bucket {
            let primaryKey = normalizedURLKey(item.url)
            if seenURLs.insert(primaryKey).inserted {
                expanded.append(item)
            }
            for alt in item.alternateSources {
                let altKey = normalizedURLKey(alt.url)
                guard seenURLs.insert(altKey).inserted else { continue }
                expanded.append(TitleDetailFile(
                    id: alt.id, url: alt.url, title: alt.title,
                    season: item.season, seasonEnd: item.seasonEnd,
                    episode: item.episode, episodeEnd: item.episodeEnd,
                    episodeTitle: item.episodeTitle, isSpecial: item.isSpecial,
                    fractionalEpisode: item.fractionalEpisode, specialTag: item.specialTag,
                    duration: alt.duration, resumePosition: alt.resumePosition,
                    watched: alt.watched, lastPlayed: alt.lastPlayed,
                    technical: alt.technical
                ))
            }
        }
        guard expanded.count > 1 else { return expanded[0] }

        func copyRank(_ file: TitleDetailFile) -> Int {
            if file.url.isFileURL { return fileExists(file.url) ? 0 : 2 }
            return 1
        }
        let ranked = expanded.map { (file: $0, rank: copyRank($0)) }.sorted { left, right in
            if left.rank != right.rank { return left.rank < right.rank }
            switch (left.file.lastPlayed, right.file.lastPlayed) {
            case let (a?, b?) where a != b: return a > b
            case (_?, nil): return true
            case (nil, _?): return false
            default: break
            }
            if (left.file.id > 0) != (right.file.id > 0) { return left.file.id > 0 }
            if left.file.url.path != right.file.url.path { return left.file.url.path < right.file.url.path }
            return left.file.id < right.file.id
        }.map(\.file)

        let primary = ranked[0]
        let alternates = Array(ranked.dropFirst())

        var mostRecent: TitleDetailFile?
        for copy in ranked {
            guard let played = copy.lastPlayed else { continue }
            if mostRecent == nil || played > (mostRecent?.lastPlayed ?? .distantPast) {
                mostRecent = copy
            }
        }
        let latestWatchedDate = ranked.filter(\.watched).compactMap(\.lastPlayed).max()
        let overriddenByRecentResume: Bool = {
            guard let recent = mostRecent, recent.isResumable else { return false }
            guard let watchedDate = latestWatchedDate else { return true }
            return (recent.lastPlayed ?? .distantPast) >= watchedDate
        }()
        let mergedWatched = ranked.contains(where: \.watched) && !overriddenByRecentResume
        let mergedLastPlayed = mostRecent?.lastPlayed
        let resumeSource: TitleDetailFile = {
            if let recent = mostRecent { return recent }
            if !mergedWatched {
                if primary.isResumable { return primary }
                if let resumable = ranked.first(where: \.isResumable) { return resumable }
            }
            return primary
        }()
        let resumeSourceIsPrimary = normalizedURLKey(resumeSource.url) == normalizedURLKey(primary.url)
        let mergedResumePosition: Double = {
            if let recent = mostRecent { return recent.resumePosition }
            if !mergedWatched {
                if primary.isResumable { return primary.resumePosition }
                if let resumable = ranked.first(where: \.isResumable) { return resumable.resumePosition }
            }
            return mergedWatched ? 0 : primary.resumePosition
        }()
        let mergedDuration: Double = {
            if let recent = mostRecent, recent.duration > 0 { return recent.duration }
            if primary.duration > 0 { return primary.duration }
            return ranked.first(where: { $0.duration > 0 })?.duration ?? 0
        }()
        let mergedEpisodeTitle = primary.episodeTitle ?? ranked.lazy.compactMap(\.episodeTitle).first
        let mergedFractionalEpisode = primary.fractionalEpisode ?? ranked.lazy.compactMap(\.fractionalEpisode).first
        let mergedSpecialTag = primary.specialTag ?? ranked.lazy.compactMap(\.specialTag).first
        let mergedFrame = primary.frameThumbnailFile ?? ranked.lazy.compactMap(\.frameThumbnailFile).first
        let mergedPlacementNote = primary.placementNote ?? ranked.lazy.compactMap(\.placementNote).first
        let mergedManualPlacement = primary.manualPlacement ?? ranked.lazy.compactMap(\.manualPlacement).first

        return TitleDetailFile(
            id: primary.id,
            url: primary.url,
            title: primary.title,
            season: primary.season,
            seasonEnd: primary.seasonEnd,
            episode: primary.episode,
            episodeEnd: primary.episodeEnd,
            episodeTitle: mergedEpisodeTitle,
            isSpecial: primary.isSpecial,
            fractionalEpisode: mergedFractionalEpisode,
            specialTag: mergedSpecialTag,
            duration: mergedDuration,
            resumePosition: mergedResumePosition,
            watched: mergedWatched,
            lastPlayed: mergedLastPlayed,
            technical: primary.technical,
            frameThumbnailFile: mergedFrame,
            alternateSources: alternates.map(TitleDetailFile.AlternateSource.init(file:)),
            primaryResumePosition: primary.primaryResumePosition,
            primaryDuration: primary.primaryDuration,
            resumeSourceIsPrimary: resumeSourceIsPrimary,
            resumeSourceDuration: resumeSource.duration,
            placementNote: mergedPlacementNote,
            manualPlacement: mergedManualPlacement
        )
    }
}

/// Shared playback queue builder used by both the Home title page and Home tile play.
public enum TitleDetailQueueBuilder {
    /// Builds the queue in season and episode order using the primary copy of each entry (substituting `targetURL`
    /// when playing an alternate copy), skipping missing local files, and tagging drive items with their `driveID`
    /// synchronously without network calls.
    public static func sources(
        for local: TitleDetailLocal,
        targetURL: URL? = nil,
        missing: Set<Int64> = [],
        fileExists: ((URL) -> Bool)? = nil,
        drives: any RemoteDriveResolving = RemoteDriveRegistry.live
    ) -> [MediaSource] {
        // A series' theatrical film plays its own parts in order; a collection part's multiple files are copies of one film so only the chosen copy plays.
        if let targetURL, let film = local.film(forURL: targetURL) {
            if film.files.count > 1 && !local.isCollection {
                var queue: [MediaSource] = []
                queue.reserveCapacity(film.files.count)
                for part in film.files {
                    let isTarget = urlsMatch(part.url, targetURL) || part.alternateSources.contains { urlsMatch($0.url, targetURL) }
                    if let source = singleSource(for: part, targetURL: isTarget ? targetURL : nil, missing: missing, fileExists: fileExists, drives: drives) {
                        queue.append(source)
                    }
                }
                return queue
            }
            let chosenFile = film.files.first {
                urlsMatch($0.url, targetURL) || $0.alternateSources.contains { urlsMatch($0.url, targetURL) }
            } ?? film.file
            return singleSource(for: chosenFile, targetURL: targetURL, missing: missing, fileExists: fileExists, drives: drives).map { [$0] } ?? []
        }

        // A related-series or unmatched-related group plays its own isolated queue (D2.5, UI spec §1).
        if let targetURL, let related = local.relatedGroup(containing: targetURL) {
            let groupEpisodes = local.seasons.first(where: { $0.id == related.seasonID })?.episodes ?? related.episodes
            var queue: [MediaSource] = []
            queue.reserveCapacity(groupEpisodes.count)
            for file in groupEpisodes {
                if let source = singleSource(for: file, targetURL: targetURL, missing: missing, fileExists: fileExists, drives: drives) {
                    queue.append(source)
                }
            }
            return queue
        }

        if local.kind != .series {
            if let targetURL {
                if let file = local.files.first(where: { urlsMatch($0.url, targetURL) || $0.alternateSources.contains { urlsMatch($0.url, targetURL) } }) {
                    return singleSource(for: file, targetURL: targetURL, missing: missing, fileExists: fileExists, drives: drives).map { [$0] } ?? []
                }
                return makeSource(url: targetURL, title: "", isPrimaryMissing: false, fileExists: fileExists, drives: drives).map { [$0] } ?? []
            }
            guard let chosen = local.playbackFile ?? local.files.first else { return [] }
            return singleSource(for: chosen, targetURL: nil, missing: missing, fileExists: fileExists, drives: drives).map { [$0] } ?? []
        }

        let targetFile: TitleDetailFile? = {
            if let targetURL {
                return local.files.first {
                    urlsMatch($0.url, targetURL) || $0.alternateSources.contains { urlsMatch($0.url, targetURL) }
                }
            }
            return local.playbackFile
        }()

        let queueFiles: [TitleDetailFile]
        if let targetFile, targetFile.isSpecialGroupMember {
            queueFiles = local.seasons.first(where: { $0.id == .specials })?.episodes
                ?? local.files.filter(\.isSpecialGroupMember)
        } else {
            let regular = local.seasons.filter { $0.id != .specials && !$0.id.isRelatedGroup }.flatMap(\.episodes)
            queueFiles = regular.isEmpty ? local.files : regular
        }

        var queue: [MediaSource] = []
        queue.reserveCapacity(queueFiles.count)
        for file in queueFiles {
            if let source = singleSource(for: file, targetURL: targetURL, missing: missing, fileExists: fileExists, drives: drives) {
                queue.append(source)
            }
        }
        return queue
    }

    /// Builds the playback queue when a decimal special is started from its inline pointer row inside a numbered
    /// season (`seasonNumber`): the full flattened regular queue across all non-special seasons in order, with
    /// `specialURL` inserted at the special's decimal position inside `seasonNumber` (after episode N, before
    /// episode N+1), so playback continues through the season and into the next season just like an episode row.
    public static func sourcesForInlineSpecial(
        in local: TitleDetailLocal,
        seasonNumber: Int,
        specialURL: URL,
        missing: Set<Int64> = [],
        fileExists: ((URL) -> Bool)? = nil,
        drives: any RemoteDriveResolving = RemoteDriveRegistry.live
    ) -> [MediaSource] {
        guard !local.isDrive else {
            return sources(for: local, targetURL: specialURL, missing: missing, fileExists: fileExists, drives: drives)
        }
        let specials = local.seasons.first(where: { $0.id == .specials })?.episodes
            ?? local.files.filter(\.isSpecialGroupMember)
        guard let specialFile = specials.first(where: {
            urlsMatch($0.url, specialURL) || $0.alternateSources.contains { urlsMatch($0.url, specialURL) }
        }) else {
            return sources(for: local, targetURL: specialURL, missing: missing, fileExists: fileExists, drives: drives)
        }
        let regularSeasons = local.seasons.filter { $0.id != .specials && !$0.id.isRelatedGroup }
        guard regularSeasons.contains(where: { $0.id == .numbered(seasonNumber) }),
              let order = TitleDetailFile.decimalSpecialOrder(specialFile.fractionalEpisode) else {
            return sources(for: local, targetURL: specialURL, missing: missing, fileExists: fileExists, drives: drives)
        }

        var queueFiles: [TitleDetailFile] = []
        queueFiles.reserveCapacity(regularSeasons.reduce(1) { $0 + $1.episodes.count })
        for group in regularSeasons {
            if group.id == .numbered(seasonNumber) {
                var inserted = false
                for ep in group.episodes {
                    if !inserted, let epStart = ep.episode, order.whole < epStart {
                        queueFiles.append(specialFile)
                        inserted = true
                    }
                    queueFiles.append(ep)
                    if !inserted, let epEnd = ep.episodeEnd ?? ep.episode, order.whole <= epEnd {
                        queueFiles.append(specialFile)
                        inserted = true
                    }
                }
                if !inserted {
                    queueFiles.append(specialFile)
                }
            } else {
                queueFiles.append(contentsOf: group.episodes)
            }
        }

        var queue: [MediaSource] = []
        queue.reserveCapacity(queueFiles.count)
        for file in queueFiles {
            let matchTarget: URL? = (file.id == specialFile.id) ? specialURL : nil
            if let source = singleSource(for: file, targetURL: matchTarget, missing: missing, fileExists: fileExists, drives: drives) {
                queue.append(source)
            }
        }
        return queue
    }

    private static func singleSource(
        for file: TitleDetailFile,
        targetURL: URL?,
        missing: Set<Int64>,
        fileExists: ((URL) -> Bool)?,
        drives: any RemoteDriveResolving
    ) -> MediaSource? {
        let chosenURL: URL
        let chosenTitle: String
        let isPrimary: Bool
        if let targetURL, !urlsMatch(file.url, targetURL),
           let alternate = file.alternateSources.first(where: { urlsMatch($0.url, targetURL) }) {
            chosenURL = alternate.url
            chosenTitle = alternate.title
            isPrimary = false
        } else {
            chosenURL = file.url
            chosenTitle = file.title
            isPrimary = true
        }
        return makeSource(url: chosenURL, title: chosenTitle, isPrimaryMissing: isPrimary && missing.contains(file.id),
                          fileExists: fileExists, drives: drives)
    }

    private static func makeSource(
        url chosenURL: URL,
        title chosenTitle: String,
        isPrimaryMissing: Bool,
        fileExists: ((URL) -> Bool)?,
        drives: any RemoteDriveResolving
    ) -> MediaSource? {
        if chosenURL.isFileURL {
            if isPrimaryMissing { return nil }
            if let fileExists, !fileExists(chosenURL) { return nil }
            let trimmed = chosenTitle.trimmingCharacters(in: .whitespacesAndNewlines)
            return MediaSource(
                url: chosenURL,
                kind: .file,
                title: trimmed.isEmpty ? chosenURL.deletingPathExtension().lastPathComponent : trimmed
            )
        } else {
            var source = MediaPersistence.source(forURL: chosenURL, drives: drives)
                ?? MediaSource(url: chosenURL, kind: .url)
            if source.driveID == nil { source.driveID = drives.driveID(of: chosenURL) }
            let trimmed = chosenTitle.trimmingCharacters(in: .whitespacesAndNewlines)
            let fallback = chosenURL.deletingPathExtension().lastPathComponent
            source.title = !trimmed.isEmpty ? trimmed : fallback
            return source
        }
    }

    /// Every URL of every entry (primary, alternates, related series, and member films) for `HomeNavigation.origin`.
    public static func originURLs(for local: TitleDetailLocal) -> Set<URL> {
        var urls = Set(local.files.flatMap(\.allURLs))
        for group in local.relatedSeries {
            urls.formUnion(group.episodes.flatMap(\.allURLs))
        }
        for film in local.films {
            urls.formUnion(film.allURLs)
        }
        return urls
    }

    /// Returns the source in `queue` matching `url` (comparing standardized file URLs for local files).
    public static func currentSource(for url: URL, in queue: [MediaSource]) -> MediaSource? {
        queue.first { urlsMatch($0.url, url) }
    }

    static func urlsMatch(_ lhs: URL, _ rhs: URL) -> Bool {
        if lhs == rhs { return true }
        if lhs.isFileURL && rhs.isFileURL {
            return lhs.standardizedFileURL == rhs.standardizedFileURL
        }
        return false
    }
}
