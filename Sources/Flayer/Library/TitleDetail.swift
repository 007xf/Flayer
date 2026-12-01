import Foundation

public enum TitleDetailKind: Equatable, Sendable {
    case film, series, other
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

    public init(container: String? = nil, videoCodec: String? = nil, audioCodec: String? = nil,
                resolution: Resolution? = nil, audioTrackCount: Int? = nil, subtitleTrackCount: Int? = nil) {
        self.container = container
        self.videoCodec = videoCodec
        self.audioCodec = audioCodec
        self.resolution = resolution
        self.audioTrackCount = audioTrackCount
        self.subtitleTrackCount = subtitleTrackCount
    }
}

/// One playable library file. A file spanning several episodes still produces one open request.
public struct TitleDetailFile: Equatable, Sendable, Identifiable {
    public let id: Int64
    public let url: URL
    public let title: String
    public let season: Int?
    public let seasonEnd: Int?
    public let episode: Int?
    public let episodeEnd: Int?
    public let episodeTitle: String?
    public let isSpecial: Bool
    public let duration: Double
    public let resumePosition: Double
    public let watched: Bool
    public let lastPlayed: Date?
    public let technical: TitleDetailTechnicalFacts
    public let frameThumbnailFile: URL?

    public init(id: Int64, url: URL, title: String, season: Int? = nil, seasonEnd: Int? = nil, episode: Int? = nil,
                episodeEnd: Int? = nil, episodeTitle: String? = nil, isSpecial: Bool = false, duration: Double = 0, resumePosition: Double = 0,
                watched: Bool = false, lastPlayed: Date? = nil, technical: TitleDetailTechnicalFacts = .init(),
                frameThumbnailFile: URL? = nil) {
        self.id = id
        self.url = url
        self.title = title
        self.season = season
        self.seasonEnd = seasonEnd
        self.episode = episode
        self.episodeEnd = episodeEnd
        self.episodeTitle = episodeTitle
        self.isSpecial = isSpecial
        self.duration = duration.isFinite ? max(0, duration) : 0
        self.resumePosition = resumePosition.isFinite ? max(0, resumePosition) : 0
        self.watched = watched
        self.lastPlayed = lastPlayed
        self.technical = technical
        self.frameThumbnailFile = frameThumbnailFile
    }

    public var progressFraction: Double {
        if watched && !isResumable { return 1 }
        guard duration > 0 else { return watched ? 1 : 0 }
        return min(1, resumePosition / duration)
    }

    var isSpecialGroupMember: Bool { season == 0 || (season == nil && isSpecial) }
    public var isResumable: Bool { HomeRules.isResumable(position: resumePosition, duration: duration) }
    public var continueRequest: FlayerOpenRequest { .init(source: .url(url), startTime: isResumable ? resumePosition : nil) }
    public var playFromStartRequest: FlayerOpenRequest { .init(source: .url(url), startTime: 0) }
}

public struct TitleDetailSeason: Equatable, Sendable, Identifiable {
    public enum ID: Hashable, Sendable {
        case specials
        case numbered(Int)
        case unnumbered

        public var seasonNumber: Int? {
            switch self {
            case .specials: 0
            case .numbered(let number): number
            case .unnumbered: nil
            }
        }
    }

    public let id: ID
    public let episodes: [TitleDetailFile]
    public var seasonNumber: Int? { id.seasonNumber }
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

    public var backdropFile: URL? { playbackFile?.frameThumbnailFile ?? files.lazy.compactMap(\.frameThumbnailFile).first }
    public var backdropSource: URL? {
        if let url = playbackFile?.url, url.isFileURL { return url }
        return files.first { $0.url.isFileURL }?.url
    }
    public var continueRequest: FlayerOpenRequest? { playbackFile?.continueRequest }
    public var playFromStartRequest: FlayerOpenRequest? { playbackFile?.playFromStartRequest }

    public init(titleKey: String, displayTitle: String, year: Int? = nil, kind: TitleDetailKind, posterFile: URL? = nil,
                files: [TitleDetailFile], preferredFileID: Int64? = nil, pinnedFileID: Int64? = nil, isDrive: Bool = false) {
        self.titleKey = titleKey
        self.isDrive = isDrive
        self.displayTitle = displayTitle
        self.year = year
        self.kind = kind
        self.posterFile = posterFile
        let seasons = kind == .series ? Self.group(files) : []
        self.seasons = seasons
        self.files = kind == .series ? seasons.flatMap(\.episodes) : files
        // Specials sort first in the picker but only count as next up when nothing else is unwatched.
        let ordered = seasons.flatMap(\.episodes)
        let next = ordered.first { !$0.watched && !$0.isSpecialGroupMember }
            ?? ordered.first { !$0.watched }
        self.nextUp = next
        // The wall tile resumes `preferredFileID`; when that file is resumable the page's Continue must agree with it.
        let preferred = files.first { $0.id == preferredFileID }
        let pinned = files.first { $0.id == pinnedFileID }
        self.pinnedFileID = pinned?.id
        if let pinned {
            self.playbackFile = pinned
        } else if let preferred, preferred.isResumable {
            self.playbackFile = preferred
        } else {
            self.playbackFile = next ?? preferred ?? files.first
        }
    }

    private static func group(_ files: [TitleDetailFile]) -> [TitleDetailSeason] {
        let groups = Dictionary(grouping: files) { file -> TitleDetailSeason.ID in
            if file.season == 0 || (file.season == nil && file.isSpecial) { return .specials }
            if let season = file.season, season > 0 { return .numbered(season) }
            return .unnumbered
        }
        return groups.map { id, episodes in
            TitleDetailSeason(id: id, episodes: episodes.sorted { left, right in
                switch (left.episode, right.episode) {
                case let (a?, b?) where a != b: return a < b
                case (_?, nil): return true
                case (nil, _?): return false
                default:
                    if left.url.path != right.url.path { return left.url.path < right.url.path }
                    return left.id < right.id
                }
            })
        }.sorted { left, right in
            switch (left.seasonNumber, right.seasonNumber) {
            case let (a?, b?): return a < b
            case (_?, nil): return true
            default: return false
            }
        }
    }
}
