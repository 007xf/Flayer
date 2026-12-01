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

    public init(id: Int64, url: URL, title: String, season: Int? = nil, seasonEnd: Int? = nil, episode: Int? = nil,
                episodeEnd: Int? = nil, episodeTitle: String? = nil, isSpecial: Bool = false, duration: Double = 0, resumePosition: Double = 0,
                watched: Bool = false, lastPlayed: Date? = nil, technical: TitleDetailTechnicalFacts = .init(),
                frameThumbnailFile: URL? = nil, alternateSources: [AlternateSource] = [],
                primaryResumePosition: Double? = nil, primaryDuration: Double? = nil,
                resumeSourceIsPrimary: Bool = true, resumeSourceDuration: Double? = nil) {
        self.id = id
        self.url = url
        self.title = title
        self.season = season
        self.seasonEnd = seasonEnd
        self.episode = episode
        self.episodeEnd = episodeEnd
        self.episodeTitle = episodeTitle
        self.isSpecial = isSpecial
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
    }

    /// Every URL belonging to this entry (primary copy first, followed by alternate copies).
    public var allURLs: [URL] { [url] + alternateSources.map(\.url) }
    /// Positive database `media.id` values across the primary and alternate copies.
    public var allMediaIDs: [Int64] { ([id] + alternateSources.map(\.id)).filter { $0 > 0 } }
    /// Whether this entry represents `fileID` as its primary copy or one of its alternate copies.
    public func contains(fileID: Int64) -> Bool { id == fileID || alternateSources.contains { $0.id == fileID } }

    public var progressFraction: Double {
        if watched && !isResumable { return 1 }
        guard duration > 0 else { return watched ? 1 : 0 }
        return min(1, resumePosition / duration)
    }

    var isSpecialGroupMember: Bool { season == 0 || (season == nil && isSpecial) }
    public var isResumable: Bool { HomeRules.isResumable(position: resumePosition, duration: duration) }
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
                files: [TitleDetailFile], preferredFileID: Int64? = nil, pinnedFileID: Int64? = nil, isDrive: Bool = false,
                fileExists: (URL) -> Bool = { FileManager.default.fileExists(atPath: $0.path) }) {
        self.titleKey = titleKey
        self.isDrive = isDrive
        self.displayTitle = displayTitle
        self.year = year
        self.kind = kind
        self.posterFile = posterFile
        let seasons = kind == .series ? Self.group(files, mergeCopies: !isDrive, fileExists: fileExists) : []
        self.seasons = seasons
        let resolvedFiles = kind == .series ? seasons.flatMap(\.episodes) : files
        self.files = resolvedFiles
        // Specials sort first in the picker but only count as next up when nothing else is unwatched.
        let ordered = seasons.flatMap(\.episodes)
        let next = ordered.first { !$0.watched && !$0.isSpecialGroupMember }
            ?? ordered.first { !$0.watched }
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

    private struct EpisodeMergeKey: Hashable {
        let episode: Int
        let episodeEnd: Int?
    }

    private static func group(_ files: [TitleDetailFile], mergeCopies: Bool,
                              fileExists: (URL) -> Bool) -> [TitleDetailSeason] {
        let groups = Dictionary(grouping: files) { file -> TitleDetailSeason.ID in
            if file.season == 0 || (file.season == nil && file.isSpecial) { return .specials }
            if let season = file.season, season > 0 { return .numbered(season) }
            return .unnumbered
        }
        return groups.map { id, seasonFiles in
            let entries: [TitleDetailFile] = mergeCopies
                ? mergeEpisodeCopies(seasonFiles, fileExists: fileExists)
                : seasonFiles
            return TitleDetailSeason(id: id, episodes: entries.sorted { left, right in
                switch (left.episode, right.episode) {
                case let (a?, b?) where a != b: return a < b
                case let (a?, b?) where a == b:
                    let leftEnd = (left.episodeEnd == a) ? nil : left.episodeEnd
                    let rightEnd = (right.episodeEnd == b) ? nil : right.episodeEnd
                    if leftEnd != rightEnd { return (leftEnd ?? a) < (rightEnd ?? b) }
                    if left.url.path != right.url.path { return left.url.path < right.url.path }
                    return left.id < right.id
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

    private static func mergeEpisodeCopies(_ files: [TitleDetailFile],
                                           fileExists: (URL) -> Bool) -> [TitleDetailFile] {
        var unnumbered: [TitleDetailFile] = []
        var byKey: [EpisodeMergeKey: [TitleDetailFile]] = [:]
        var keyOrder: [EpisodeMergeKey] = []
        for file in files {
            guard let episode = file.episode else {
                unnumbered.append(file)
                continue
            }
            let effectiveEnd = (file.episodeEnd == episode) ? nil : file.episodeEnd
            let key = EpisodeMergeKey(episode: episode, episodeEnd: effectiveEnd)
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
        let mergedFrame = primary.frameThumbnailFile ?? ranked.lazy.compactMap(\.frameThumbnailFile).first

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
            resumeSourceDuration: resumeSource.duration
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

        var queue: [MediaSource] = []
        queue.reserveCapacity(local.files.count)
        for file in local.files {
            if let source = singleSource(for: file, targetURL: targetURL, missing: missing, fileExists: fileExists, drives: drives) {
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

    /// Every URL of every entry (primary and alternates) for `HomeNavigation.origin`.
    public static func originURLs(for local: TitleDetailLocal) -> Set<URL> {
        Set(local.files.flatMap(\.allURLs))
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
