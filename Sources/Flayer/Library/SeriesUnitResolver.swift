import Foundation

/// Typed TMDB search hit handed into `SeriesUnitResolver` by injected fetchers (A1: no raw JSON in rules).
public struct UnitSearchCandidate: Equatable, Hashable, Sendable {
    public var media: TMDBMediaType
    public var id: String
    public var title: String
    public var originalTitle: String?
    public var year: Int?
    public var posterPath: String?
    public var backdropPath: String?
    public var overview: String?
    public var originalLanguage: String?
    public var genreIDs: [Int]

    public init(
        media: TMDBMediaType,
        id: String,
        title: String,
        originalTitle: String? = nil,
        year: Int? = nil,
        posterPath: String? = nil,
        backdropPath: String? = nil,
        overview: String? = nil,
        originalLanguage: String? = nil,
        genreIDs: [Int] = []
    ) {
        self.media = media
        self.id = id
        self.title = title
        self.originalTitle = originalTitle
        self.year = year
        self.posterPath = posterPath
        self.backdropPath = backdropPath
        self.overview = overview
        self.originalLanguage = originalLanguage
        self.genreIDs = genreIDs
    }

    public var allNames: [String] {
        [title, originalTitle].compactMap { raw -> String? in
            let t = raw?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            return t.isEmpty ? nil : t
        }
    }
}

/// Cached Bangumi anchor subject returned by the injected anchor finder (A3).
public struct BangumiAnchorSubject: Codable, Equatable, Sendable {
    public var id: String
    public var title: String
    public var year: Int?

    public init(id: String, title: String, year: Int? = nil) {
        self.id = id
        self.title = title
        self.year = year
    }
}

/// Wrapper returned by injected fetchers indicating whether a real HTTP request went out (false for cache hits)
/// and whether the provider was unavailable (so the resolver never persists a 30-day miss when a provider couldn't run, B2).
public struct UnitFetchResult<Value: Sendable>: Sendable {
    public var value: Value
    public var didSendRequest: Bool
    public var providerUnavailable: Bool

    public init(_ value: Value, didSendRequest: Bool = true, providerUnavailable: Bool = false) {
        self.value = value
        self.didSendRequest = didSendRequest
        self.providerUnavailable = providerUnavailable
    }
}

/// Error wrapper carrying whether an HTTP request was actually dispatched before failing, so the resolver
/// still charges the page budget on 5xx / decode / transport errors (N2).
public struct UnitFetchError: Error, Sendable {
    public let underlying: any Error
    public let didSendRequest: Bool

    public init(_ underlying: any Error, didSendRequest: Bool) {
        self.underlying = underlying
        self.didSendRequest = didSendRequest
    }
}

/// Pure injected fetchers for `SeriesUnitResolver` (A1: zero concrete HTTP clients or raw JSON inside the rules).
public struct UnitResolverFetchers: Sendable {
    public var searchTMDB: @Sendable (_ media: TMDBMediaType, _ query: String) async throws -> UnitFetchResult<[UnitSearchCandidate]>
    public var fetchCollectionParts: @Sendable (_ collectionID: String) async throws -> UnitFetchResult<[TMDBMovieCandidate]>
    public var findBangumiAnchor: @Sendable (_ title: String, _ year: Int?) async throws -> UnitFetchResult<BangumiAnchorSubject?>
    public var fetchBangumiRelations: @Sendable (_ subjectID: String) async throws -> UnitFetchResult<[BangumiRelatedSubject]>
    public var fetchAnchorSeasons: @Sendable (_ tmdbSeriesID: String) async throws -> UnitFetchResult<[TMDBSeasonSummary]>
    public var writeCache: @Sendable (_ record: OnlineMatchCacheRecord) async -> Void
    public var isAllowed: @Sendable () async -> Bool
    public var now: @Sendable () -> Date

    public init(
        searchTMDB: @escaping @Sendable (_ media: TMDBMediaType, _ query: String) async throws -> UnitFetchResult<[UnitSearchCandidate]> = { _, _ in .init([], didSendRequest: false) },
        fetchCollectionParts: @escaping @Sendable (_ collectionID: String) async throws -> UnitFetchResult<[TMDBMovieCandidate]> = { _ in .init([], didSendRequest: false) },
        findBangumiAnchor: @escaping @Sendable (_ title: String, _ year: Int?) async throws -> UnitFetchResult<BangumiAnchorSubject?> = { _, _ in .init(nil, didSendRequest: false) },
        fetchBangumiRelations: @escaping @Sendable (_ subjectID: String) async throws -> UnitFetchResult<[BangumiRelatedSubject]> = { _ in .init([], didSendRequest: false) },
        fetchAnchorSeasons: @escaping @Sendable (_ tmdbSeriesID: String) async throws -> UnitFetchResult<[TMDBSeasonSummary]> = { _ in .init([], didSendRequest: false) },
        writeCache: @escaping @Sendable (_ record: OnlineMatchCacheRecord) async -> Void = { _ in },
        isAllowed: @escaping @Sendable () async -> Bool = { true },
        now: @escaping @Sendable () -> Date = { Date() }
    ) {
        self.searchTMDB = searchTMDB
        self.fetchCollectionParts = fetchCollectionParts
        self.findBangumiAnchor = findBangumiAnchor
        self.fetchBangumiRelations = fetchBangumiRelations
        self.fetchAnchorSeasons = fetchAnchorSeasons
        self.writeCache = writeCache
        self.isAllowed = isAllowed
        self.now = now
    }
}

/// Centralized per-page and per-unit real-request budget tracker (A1, D2.3.4, A3).
public final class UnitResolutionBudget: @unchecked Sendable {
    public let pageLimit: Int
    private let lock = NSLock()
    private var totalSent = 0
    private var perUnit: [String: Int] = [:]

    public init(pageLimit: Int = SeriesUnitResolver.maxRequestsPerPageOpen) {
        self.pageLimit = max(0, pageLimit)
    }

    public var requestsSent: Int {
        lock.withLock { totalSent }
    }

    public var requestsByUnit: [String: Int] {
        lock.withLock { perUnit }
    }

    public func requestsSent(for unitKey: String) -> Int {
        lock.withLock { perUnit[unitKey] ?? 0 }
    }

    public func canSend(unitKey: String, unitLimit: Int) -> Bool {
        lock.withLock {
            totalSent < pageLimit && (perUnit[unitKey] ?? 0) < unitLimit
        }
    }

    public func record(unitKey: String, didSendRequest: Bool) {
        guard didSendRequest else { return }
        lock.withLock {
            totalSent += 1
            perUnit[unitKey, default: 0] += 1
        }
    }
}

/// Outcome of resolving one subfolder unit under a verified series or film root (D2.3–D2.5, S3, A2–A4).
public enum SeriesUnitResolution: Equatable, Sendable {
    /// Arc-named season folder (Tier 3b) or numeric unit `N >= 1` falling back to anchor season N (A2).
    case anchorSeason(Int)
    /// Single short video matched to an already-loaded Season 0 special (D2.3 tier 3c) or manual special placement.
    case anchorSpecial(episodeNumber: Int)
    /// Episode-like unit resolved to a related series (TMDB TV or non-TMDB such as Bangumi) (D2.5, S3, A3).
    case relatedTV(
        provider: String,
        providerID: String,
        title: String,
        year: Int?,
        posterPath: String?,
        backdropPath: String?,
        overview: String?,
        isUserLocked: Bool
    )
    /// Film-like unit (or user-locked movie on an episode-like unit, S3) resolved to a movie / Bangumi entry (D2.5 -> 剧场版 row).
    case filmMovie(
        provider: String,
        providerID: String,
        title: String,
        year: Int?,
        posterPath: String?,
        backdropPath: String?,
        overview: String?,
        isUserLocked: Bool
    )
    /// Film-like unit (e.g. short web series) resolved to a TV entry (D2.5 -> still one 剧场版 row).
    case filmTV(
        provider: String,
        providerID: String,
        title: String,
        year: Int?,
        posterPath: String?,
        backdropPath: String?,
        overview: String?,
        isUserLocked: Bool
    )
    /// Explicitly removed from parent series via `media_placement.role == .standalone`.
    case excludedStandalone
    /// Unmatched (D2.3 tier 5): episode-like -> `.relatedUnmatched(key:)`, film-like -> unmatched 剧场版 row.
    case unmatched

    /// Convenience factory preserving TMDB default provider for existing callers and tests.
    public static func filmMovie(
        providerID: String,
        title: String,
        year: Int?,
        posterPath: String?,
        backdropPath: String?,
        overview: String?,
        isUserLocked: Bool
    ) -> SeriesUnitResolution {
        .filmMovie(
            provider: ArtworkService.tmdb.rawValue,
            providerID: providerID,
            title: title,
            year: year,
            posterPath: posterPath,
            backdropPath: backdropPath,
            overview: overview,
            isUserLocked: isUserLocked
        )
    }

    /// Convenience factory preserving TMDB default provider for existing callers and tests.
    public static func filmTV(
        providerID: String,
        title: String,
        year: Int?,
        posterPath: String?,
        backdropPath: String?,
        overview: String?,
        isUserLocked: Bool
    ) -> SeriesUnitResolution {
        .filmTV(
            provider: ArtworkService.tmdb.rawValue,
            providerID: providerID,
            title: title,
            year: year,
            posterPath: posterPath,
            backdropPath: backdropPath,
            overview: overview,
            isUserLocked: isUserLocked
        )
    }
}

/// Unified, pure-rules 5-tier + Addendum A1–A4 subfolder unit resolver (D2.3, D2.4, D2.6, S2, S3, N4, A1–A4).
///
/// Called by the series page, the drive detail page, and Home's online pass through injected `UnitResolverFetchers`.
/// Contains zero concrete HTTP clients and zero raw JSON dictionary parsing.
public enum SeriesUnitResolver {
    public static let maxRequestsPerUnit = 2
    public static let maxRequestsPerFolderSeasonUnit = 3
    public static let maxRequestsPerRoleUnit = 4
    public static let maxUnitsPerPageOpen = 4
    public static let maxRequestsPerPageOpen = 8
    public static let positiveCacheTTL: TimeInterval = 7 * ArtworkExpiry.day
    private static let fallbackBangumiPosterURL = URL(string: "https://lain.bgm.tv/img/no_icon_subject.png")!

    public struct AnchorContext: Equatable, Sendable {
        public var seriesKey: String
        public var folderTitle: String
        public var folderYear: Int?
        public var tmdbTitle: String?
        public var tmdbOriginalTitle: String?
        public var tmdbYear: Int?
        public var tmdbSeasons: [TMDBSeasonSummary]
        /// Anchor's media kind (`.tv` for series anchors, `.movie` for film anchors in A3).
        public var anchorMedia: TMDBMediaType
        /// Anchor's provider (`"tmdb"`, `"bangumi"`, …) when known.
        public var provider: String?
        /// Anchor's TMDB ID (TV or movie) when known.
        public var tmdbID: String?
        /// Anchor's Bangumi subject ID when the anchor itself matched on Bangumi (A3).
        public var bangumiSubjectID: String?
        /// Anchor's TMDB genre IDs (16 = animation).
        public var genreIDs: [Int]
        /// Anchor's TMDB movie collection ID (`belongs_to_collection.id`) for film anchors (A3).
        public var collectionID: String?

        public init(
            seriesKey: String,
            folderTitle: String,
            folderYear: Int? = nil,
            tmdbTitle: String? = nil,
            tmdbOriginalTitle: String? = nil,
            tmdbYear: Int? = nil,
            tmdbSeasons: [TMDBSeasonSummary] = [],
            anchorMedia: TMDBMediaType = .tv,
            provider: String? = nil,
            tmdbID: String? = nil,
            bangumiSubjectID: String? = nil,
            genreIDs: [Int] = [],
            collectionID: String? = nil
        ) {
            self.seriesKey = seriesKey
            self.folderTitle = folderTitle
            self.folderYear = folderYear
            self.tmdbTitle = tmdbTitle
            self.tmdbOriginalTitle = tmdbOriginalTitle
            self.tmdbYear = tmdbYear
            self.tmdbSeasons = tmdbSeasons
            self.anchorMedia = anchorMedia
            self.provider = provider
            self.tmdbID = tmdbID
            self.bangumiSubjectID = bangumiSubjectID
            self.genreIDs = genreIDs
            self.collectionID = collectionID
        }

        public var allAnchorTitles: [String] {
            var seen = Set<String>()
            var result: [String] = []
            for raw in [tmdbTitle, tmdbOriginalTitle, folderTitle].compactMap({ $0 }) {
                let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !trimmed.isEmpty else { continue }
                let norm = ArtworkTitleMatcher.normalize(trimmed)
                if seen.insert(norm).inserted { result.append(trimmed) }
            }
            return result
        }

        public var effectiveYear: Int? { tmdbYear ?? folderYear }

        /// True when the anchor is an anime series/film (TMDB genre 16, or matched on Bangumi) (A3).
        public var isAnimeAnchor: Bool {
            genreIDs.contains(16) || provider == ArtworkService.bangumi.rawValue || bangumiSubjectID != nil
        }
    }

    /// One file that carried a per-file `media_placement` inside a partially-placed or mixed-placement unit
    /// and therefore left the unit to be handled according to its own placement (0.7.0 BE3 part 4).
    public struct ExtractedPlacedFile: Equatable, Sendable {
        public var unitKey: String
        public var file: TitleDetailFile
        public var placement: MediaPlacementRecord

        public init(unitKey: String, file: TitleDetailFile, placement: MediaPlacementRecord) {
            self.unitKey = unitKey
            self.file = file
            self.placement = placement
        }
    }

    public struct OfflineResolutionOutput: Equatable, Sendable {
        public var resolved: [String: SeriesUnitResolution] = [:]
        /// Units not answered by Tiers 1–3 and not suppressed by a cached negative miss; eligible for online resolution.
        public var needsCompositeSearch: [TitleDetailDiscoveredUnit] = []
        /// TMDB movie IDs claimed by Tiers 1–3 so online tiers enforce cross-tier 1-to-1 assignment (S2).
        public var claimedMovieIDs: Set<String> = []
        /// TMDB TV IDs claimed by Tiers 1–3 so online tiers enforce cross-tier 1-to-1 assignment (S2).
        public var claimedTVIDs: Set<String> = []
        /// Bangumi subject IDs claimed by Tiers 1–3 (S2).
        public var claimedBangumiIDs: Set<String> = []
        /// Units whose file list changed because per-file placements were extracted from the unit (keyed by `unit.key`).
        /// When every file was extracted individually, `effectiveUnits[unit.key]` has an empty `files` array.
        public var effectiveUnits: [String: TitleDetailDiscoveredUnit] = [:]
        /// Files that left their unit because not every file of the unit shared one whole-unit placement.
        public var extractedPlacedFiles: [ExtractedPlacedFile] = []

        public init(
            resolved: [String: SeriesUnitResolution] = [:],
            needsCompositeSearch: [TitleDetailDiscoveredUnit] = [],
            claimedMovieIDs: Set<String> = [],
            claimedTVIDs: Set<String> = [],
            claimedBangumiIDs: Set<String> = [],
            effectiveUnits: [String: TitleDetailDiscoveredUnit] = [:],
            extractedPlacedFiles: [ExtractedPlacedFile] = []
        ) {
            self.resolved = resolved
            self.needsCompositeSearch = needsCompositeSearch
            self.claimedMovieIDs = claimedMovieIDs
            self.claimedTVIDs = claimedTVIDs
            self.claimedBangumiIDs = claimedBangumiIDs
            self.effectiveUnits = effectiveUnits
            self.extractedPlacedFiles = extractedPlacedFiles
        }
    }

    public struct OnlineResolutionOutput: Equatable, Sendable {
        public var resolved: [String: SeriesUnitResolution] = [:]
        /// Bangumi related candidates (A3: >= 2 matches) to list first when the user opens `匹配…`.
        public var suggestedCandidates: [String: [ArtworkSearchCandidate]] = [:]
        public var requestsSent: Int = 0
        public var requestsByUnit: [String: Int] = [:]
        /// Bangumi relations loaded for the anchor during this pass (reusable by A4).
        public var loadedBangumiRelations: [BangumiRelatedSubject] = []
    }

    // MARK: Automatic Folder-Season Split Types (0.7.0 §2, F1)

    /// One file belonging to a candidate `(anchorKey, season)` folder-season unit (from Home's full row set
    /// or detail folder discovery, never truncated to 16 files).
    public struct FolderSeasonUnitFile: Equatable, Sendable {
        public var episode: Int?
        public var episodeEnd: Int?
        public var seasonFromFolder: Bool
        public var isExtra: Bool
        public var isSpecial: Bool
        public var alternateTitle: String?

        public init(
            episode: Int? = nil,
            episodeEnd: Int? = nil,
            seasonFromFolder: Bool = false,
            isExtra: Bool = false,
            isSpecial: Bool = false,
            alternateTitle: String? = nil
        ) {
            self.episode = episode
            self.episodeEnd = episodeEnd
            self.seasonFromFolder = seasonFromFolder
            self.isExtra = isExtra
            self.isSpecial = isSpecial
            self.alternateTitle = alternateTitle
        }

        public init(parsed: ParsedMediaTitle) {
            self.episode = parsed.episode
            self.episodeEnd = parsed.episodeEnd
            self.seasonFromFolder = parsed.seasonFromFolder
            self.isExtra = parsed.kind == .extra
            self.isSpecial = parsed.kind == .special || parsed.season == 0
            self.alternateTitle = parsed.alternateTitle
        }
    }

    /// Candidate folder-label season unit `(anchorKey, season >= 2)` evaluated by `resolveFolderSeasonUnits`.
    public struct FolderSeasonUnitCandidate: Equatable, Sendable {
        public var anchorKey: String
        public var season: Int
        public var files: [FolderSeasonUnitFile]
        /// Cleaned alternate titles observed in unit 1 (`season == 1`) of the same anchor, used in Step 3.
        public var unit1AlternateTitles: [String]
        /// Persisted `series_unit_decision` row for `(anchorKey, season)`, if any.
        public var existingDecision: SeriesUnitDecision?

        public init(
            anchorKey: String,
            season: Int,
            files: [FolderSeasonUnitFile],
            unit1AlternateTitles: [String] = [],
            existingDecision: SeriesUnitDecision? = nil
        ) {
            self.anchorKey = anchorKey
            self.season = season
            self.files = files
            self.unit1AlternateTitles = unit1AlternateTitles
            self.existingDecision = existingDecision
        }
    }

    /// Stand-alone TMDB TV entry accepted for a folder-season unit split.
    public struct FolderSeasonSplitMatch: Equatable, Sendable {
        public var provider: String
        public var providerID: String
        public var media: TMDBMediaType
        public var matchedTitle: String
        public var matchedYear: Int?
        public var originalTitle: String?
        public var posterPath: String?
        public var backdropPath: String?
        public var overview: String?
        public var originalLanguage: String?
        public var genreIDs: [Int]

        public init(
            provider: String = ArtworkService.tmdb.rawValue,
            providerID: String,
            media: TMDBMediaType = .tv,
            matchedTitle: String,
            matchedYear: Int? = nil,
            originalTitle: String? = nil,
            posterPath: String? = nil,
            backdropPath: String? = nil,
            overview: String? = nil,
            originalLanguage: String? = nil,
            genreIDs: [Int] = []
        ) {
            self.provider = provider
            self.providerID = providerID
            self.media = media
            self.matchedTitle = matchedTitle
            self.matchedYear = matchedYear
            self.originalTitle = originalTitle
            self.posterPath = posterPath
            self.backdropPath = backdropPath
            self.overview = overview
            self.originalLanguage = originalLanguage
            self.genreIDs = genreIDs
        }
    }

    public enum FolderSeasonUnitOutcome: Equatable, Sendable {
        /// A decision row already exists (locked, or unlocked sticky row with no fresh positive contrary evidence).
        case keepExisting
        /// No split accepted (or unknown / offline / ineligible); write nothing and keep season N.
        case unchanged
        /// Accepted stand-alone TV entry for `(anchorKey, season)` -> write unlocked `split` decision.
        case split(FolderSeasonSplitMatch)
        /// Unlocked `split` row contradicted by a fresh positive TMDB anchor season list that now contains season N.
        case revertUnlockedSplit
    }

    public struct FolderSeasonResolutionOutput: Equatable, Sendable {
        public var outcomes: [Int: FolderSeasonUnitOutcome] = [:]
        public var requestsSent: Int = 0
        public var requestsByUnit: [String: Int] = [:]
        /// True when a needed online fetch failed, was disallowed, or the provider was unavailable (N9/C1):
        /// callers cool down retries rather than marking the file set permanently checked. Running out of the
        /// request budget is not a failure and does not set `incomplete`.
        public var incomplete: Bool = false

        public init(
            outcomes: [Int: FolderSeasonUnitOutcome] = [:],
            requestsSent: Int = 0,
            requestsByUnit: [String: Int] = [:],
            incomplete: Bool = false
        ) {
            self.outcomes = outcomes
            self.requestsSent = requestsSent
            self.requestsByUnit = requestsByUnit
            self.incomplete = incomplete
        }
    }

    // MARK: Offline Tiers 1–3 (zero network requests)

    /// Runs Tiers 1, 2, and 3 synchronously with ZERO network requests.
    /// Specials/OVA folders (`unit.roleWord == .specials`) stay in Season 0 unless `season0Checked == true`,
    /// the unit is `.episodeLike`, and none of its files matched Season 0 (`matchedSpecialsPaths`) (A3).
    public static func resolveOffline(
        units: [TitleDetailDiscoveredUnit],
        anchor: AnchorContext,
        placementsByPath: [String: MediaPlacementRecord],
        artworkRecords: [String: ArtworkRecord],
        onlineMatchCache: [String: OnlineMatchCacheRecord],
        movieCandidates: [TMDBMovieCandidate],
        movieDetails: [String: TMDBTitleDetails] = [:],
        season0Episodes: [TMDBEpisodeDetails] = [],
        season0Checked: Bool = false,
        matchedSpecialsPaths: Set<String> = [],
        seriesMedianEpisodeSeconds: Double? = nil,
        drives: any RemoteDriveResolving = RemoteDriveRegistry.live,
        now: Date = Date()
    ) -> OfflineResolutionOutput {
        var output = OfflineResolutionOutput()
        guard !units.isEmpty else { return output }

        func recordClaim(_ resolution: SeriesUnitResolution) {
            switch resolution {
            case .filmMovie(let provider, let id, _, _, _, _, _, _):
                if provider == ArtworkService.bangumi.rawValue { output.claimedBangumiIDs.insert(id) }
                else { output.claimedMovieIDs.insert(id) }
            case .relatedTV(let provider, let id, _, _, _, _, _, _),
                 .filmTV(let provider, let id, _, _, _, _, _, _):
                if provider == ArtworkService.bangumi.rawValue { output.claimedBangumiIDs.insert(id) }
                else { output.claimedTVIDs.insert(id) }
            default:
                break
            }
        }

        var unresolved: [TitleDetailDiscoveredUnit] = []

        // Tier 1 (Hand choice) & Tier 2 (Stored match / cached negative miss).
        for unit in units {
            if unit.roleWord == .specials {
                // A3: specials/OVA folders go to Season 0 first; only fall through as a side story when
                // episode-like, Season 0 has been checked, and zero files in the folder matched Season 0.
                guard unit.classification == .episodeLike, season0Checked else { continue }
                let hasSeason0Match = unit.files.contains { file in
                    file.allURLs.contains { matchedSpecialsPaths.contains(TitleDetailFolderDiscoverer.normalizedPath(for: $0)) }
                }
                if hasSeason0Match { continue }
            }

            var workingUnit = unit
            switch evaluateTier1Placements(
                unit: unit,
                placementsByPath: placementsByPath,
                artworkRecords: artworkRecords,
                drives: drives
            ) {
            case .wholeUnit(let hand):
                output.resolved[unit.key] = hand
                recordClaim(hand)
                continue
            case .split(let remainingFiles, let extracted):
                for entry in extracted {
                    output.extractedPlacedFiles.append(
                        ExtractedPlacedFile(unitKey: unit.key, file: entry.file, placement: entry.placement)
                    )
                    if entry.placement.role == .film,
                       let ref = entry.placement.tmdbRef,
                       TMDBClient.validDetailProviderID(ref) {
                        output.claimedMovieIDs.insert(ref)
                    }
                }
                if remainingFiles.isEmpty {
                    output.effectiveUnits[unit.key] = TitleDetailDiscoveredUnit(
                        key: unit.key,
                        folderName: unit.folderName,
                        folderURL: unit.folderURL,
                        isWeakUnit: unit.isWeakUnit,
                        compositeTitle: unit.compositeTitle,
                        compositeKey: unit.compositeKey,
                        anchorTitle: unit.anchorTitle,
                        anchorYear: unit.anchorYear,
                        roleWord: unit.roleWord,
                        files: [],
                        classification: unit.classification
                    )
                    continue
                }
                let reducedClassification = TitleDetailFolderDiscoverer.classifyUnit(
                    files: remainingFiles,
                    isWeakUnit: unit.isWeakUnit,
                    seriesMedianEpisodeSeconds: seriesMedianEpisodeSeconds
                ) ?? unit.classification
                let reducedUnit = TitleDetailDiscoveredUnit(
                    key: unit.key,
                    folderName: unit.folderName,
                    folderURL: unit.folderURL,
                    isWeakUnit: unit.isWeakUnit,
                    compositeTitle: unit.compositeTitle,
                    compositeKey: unit.compositeKey,
                    anchorTitle: unit.anchorTitle,
                    anchorYear: unit.anchorYear,
                    roleWord: unit.roleWord,
                    files: remainingFiles,
                    classification: reducedClassification
                )
                output.effectiveUnits[unit.key] = reducedUnit
                workingUnit = reducedUnit
            case .none:
                break
            }

            if let lockedArt = resolveTier1LockedArtwork(
                unit: workingUnit,
                artworkRecords: artworkRecords
            ) {
                output.resolved[workingUnit.key] = lockedArt
                recordClaim(lockedArt)
                continue
            }

            if let stored = resolveTier2Stored(
                unit: workingUnit,
                anchor: anchor,
                artworkRecords: artworkRecords,
                onlineMatchCache: onlineMatchCache,
                now: now
            ) {
                output.resolved[workingUnit.key] = stored
                recordClaim(stored)
                continue
            }

            unresolved.append(workingUnit)
        }

        guard !unresolved.isEmpty else { return output }

        // Tier 3 (Already-fetched lists — ZERO new requests). Role-word units skip composite/list heuristics.
        // 3a. Film-like units vs `seriesMovieCandidates` (strict D2.4 acceptance + 1-to-1).
        let filmUnits = unresolved.filter { $0.classification == .filmLike && $0.roleWord == nil }
        if !filmUnits.isEmpty && !movieCandidates.isEmpty {
            let matched = matchFilmUnitsToMovieCandidates(
                units: filmUnits,
                anchor: anchor,
                movieCandidates: movieCandidates,
                movieDetails: movieDetails,
                claimedMovieIDs: output.claimedMovieIDs
            )
            for (unitKey, resolution) in matched {
                output.resolved[unitKey] = resolution
                recordClaim(resolution)
            }
        }

        // 3b. Multi-file non-weak, non-role units vs anchor TMDB season names (arc-named season folders).
        let episodeUnits = unresolved.filter {
            ($0.classification == .episodeLike || $0.files.count >= 2)
                && !$0.isWeakUnit
                && $0.roleWord == nil
                && output.resolved[$0.key] == nil
        }
        if !episodeUnits.isEmpty && !anchor.tmdbSeasons.isEmpty {
            let regularSeasons = anchor.tmdbSeasons.filter { $0.seasonNumber > 0 }
            var edges: [(String, Int)] = []
            for unit in episodeUnits {
                let unitNorm = ArtworkTitleMatcher.normalize(unit.folderName)
                guard !unitNorm.isEmpty else { continue }
                for season in regularSeasons {
                    guard let name = season.name?.trimmingCharacters(in: .whitespacesAndNewlines), !name.isEmpty else { continue }
                    let seasonNorm = ArtworkTitleMatcher.normalize(name)
                    if seasonNorm == unitNorm {
                        edges.append((unit.key, season.seasonNumber))
                        continue
                    }
                    let stripped = stripAnchorPrefix(seasonNorm, anchorTitles: anchor.allAnchorTitles)
                    if !stripped.isEmpty && stripped == unitNorm {
                        edges.append((unit.key, season.seasonNumber))
                    }
                }
            }
            for (unitKey, seasonNumber) in SeriesFilmMatcher.resolveStrictUniquePairs(edges) {
                output.resolved[unitKey] = .anchorSeason(seasonNumber)
            }
        }

        // 3c. Single short video unit vs already-loaded Season 0 specials.
        let singleShortUnits = unresolved.filter { unit in
            guard output.resolved[unit.key] == nil, unit.roleWord == nil, unit.files.count == 1 else { return false }
            let duration = unit.files[0].duration
            guard duration > 0 else { return false }
            let shortLimit = seriesMedianEpisodeSeconds.map { $0 * 0.60 } ?? 900.0
            return duration < shortLimit
        }
        if !singleShortUnits.isEmpty && !season0Episodes.isEmpty {
            var edges: [(String, Int)] = []
            for unit in singleShortUnits {
                let unitNorm = ArtworkTitleMatcher.normalize(unit.folderName)
                guard !unitNorm.isEmpty else { continue }
                for ep in season0Episodes {
                    guard let name = ep.name?.trimmingCharacters(in: .whitespacesAndNewlines), !name.isEmpty else { continue }
                    let epNorm = ArtworkTitleMatcher.normalize(name)
                    if epNorm == unitNorm || stripAnchorPrefix(epNorm, anchorTitles: anchor.allAnchorTitles) == unitNorm {
                        edges.append((unit.key, ep.number))
                    }
                }
            }
            for (unitKey, epNumber) in SeriesFilmMatcher.resolveStrictUniquePairs(edges) {
                output.resolved[unitKey] = .anchorSpecial(episodeNumber: epNumber)
            }
        }

        output.needsCompositeSearch = unresolved.filter { output.resolved[$0.key] == nil }
        return output
    }

    // MARK: Unified Online Resolution (D2.3.4, S2, S3, N4, A1–A4)

    /// Runs the unified online unit resolution pass over `offline.needsCompositeSearch` using injected `fetchers`
    /// and a single centralized `budget`. Writes every automatic match to the shared match cache via `fetchers.writeCache`.
    /// Pass `classificationKnown: true` only when the caller listed the folder (series pages); Home and single-title
    /// drive lookups pass `false` so `unit_role` is never written from a parser-inferred classification (B1).
    public static func resolveOnline(
        offline: OfflineResolutionOutput,
        anchor: AnchorContext,
        movieCandidates: [TMDBMovieCandidate] = [],
        movieDetails: [String: TMDBTitleDetails] = [:],
        preloadedBangumiRelations: [BangumiRelatedSubject]? = nil,
        fetchers: UnitResolverFetchers,
        budget: UnitResolutionBudget = UnitResolutionBudget(),
        classificationKnown: Bool = true
    ) async -> OnlineResolutionOutput {
        var output = OnlineResolutionOutput()
        let units = Array(offline.needsCompositeSearch.prefix(maxUnitsPerPageOpen))
        guard !units.isEmpty else { return output }

        var claimedMovieIDs = offline.claimedMovieIDs
        var claimedTVIDs = offline.claimedTVIDs
        var claimedBangumiIDs = offline.claimedBangumiIDs
        var resolved: [String: SeriesUnitResolution] = [:]
        var suggestedCandidates: [String: [ArtworkSearchCandidate]] = [:]
        var sawErrorByUnit: [String: Bool] = [:]
        var ambiguousUnits = Set<String>()
        var incompleteUnits = Set<String>()

        func effectiveUnitRole(for unit: TitleDetailDiscoveredUnit) -> String? {
            guard classificationKnown else { return nil }
            return unit.classification == .filmLike ? "film" : "series"
        }

        func isClaimed(provider: String, media: TMDBMediaType?, id: String) -> Bool {
            if provider == ArtworkService.bangumi.rawValue { return claimedBangumiIDs.contains(id) }
            if media == .movie { return claimedMovieIDs.contains(id) }
            return claimedTVIDs.contains(id)
        }

        func claim(provider: String, media: TMDBMediaType?, id: String) {
            if provider == ArtworkService.bangumi.rawValue { claimedBangumiIDs.insert(id) }
            else if media == .movie { claimedMovieIDs.insert(id) }
            else { claimedTVIDs.insert(id) }
        }

        func persistMatch(
            unit: TitleDetailDiscoveredUnit,
            provider: String,
            providerID: String,
            title: String,
            year: Int?,
            originalTitle: String?,
            media: TMDBMediaType?,
            genreIDs: [Int],
            posterPath: String?,
            backdropPath: String?,
            overview: String?,
            originalLanguage: String?,
            unitRole: String?,
            anchorKey: String? = nil
        ) async {
            guard !unit.compositeKey.isEmpty, await fetchers.isAllowed() else { return }
            let now = fetchers.now()
            let cacheKind = unit.classification == .episodeLike ? "series" : "film"
            let facts = media.map { PosterContentFacts(media: $0, genreIDs: genreIDs) }
            let record = OnlineMatchCacheRecord(
                titleKey: unit.compositeKey,
                kind: cacheKind,
                provider: provider,
                providerID: providerID,
                matchedTitle: title,
                matchedYear: year,
                originalTitle: originalTitle,
                contentFacts: facts,
                posterPath: posterPath,
                backdropPath: backdropPath,
                overview: overview,
                originalLanguage: originalLanguage,
                unitRole: unitRole,
                anchorKey: anchorKey,
                isMiss: false,
                fetchedAt: now,
                expiresAt: now.addingTimeInterval(positiveCacheTTL)
            )
            await fetchers.writeCache(record)
        }

        func persistMiss(unit: TitleDetailDiscoveredUnit) async {
            guard !unit.compositeKey.isEmpty, await fetchers.isAllowed() else { return }
            let now = fetchers.now()
            let cacheKind = unit.classification == .episodeLike ? "series" : "film"
            await fetchers.writeCache(.miss(titleKey: unit.compositeKey, kind: cacheKind, now: now))
        }

        func runFetcher<T>(
            unitKey: String,
            _ call: () async throws -> UnitFetchResult<T>
        ) async throws -> UnitFetchResult<T> {
            let outer = ArtworkRequestTally.current
            let local = ArtworkRequestTally()
            defer {
                if let outer {
                    for (service, count) in local.byService {
                        for _ in 0..<count { outer.add(service) }
                    }
                }
            }
            do {
                let res = try await ArtworkRequestTally.$current.withValue(local) {
                    try await call()
                }
                let sentCount = max(local.total, res.didSendRequest ? 1 : 0)
                for _ in 0..<sentCount {
                    budget.record(unitKey: unitKey, didSendRequest: true)
                }
                return res
            } catch let wrapped as UnitFetchError {
                let sentCount = max(local.total, wrapped.didSendRequest ? 1 : 0)
                for _ in 0..<sentCount {
                    budget.record(unitKey: unitKey, didSendRequest: true)
                }
                throw wrapped.underlying
            } catch {
                if local.total > 0 {
                    for _ in 0..<local.total {
                        budget.record(unitKey: unitKey, didSendRequest: true)
                    }
                }
                throw error
            }
        }

        // 1. A3 Film Anchor Collection Parts: fetch TMDB collection parts once when anchor is a movie with `belongs_to_collection`.
        if anchor.anchorMedia == .movie,
           let collectionID = anchor.collectionID, !collectionID.isEmpty,
           units.contains(where: { $0.classification == .filmLike && $0.roleWord != .specials }),
           !Task.isCancelled, await fetchers.isAllowed(),
           budget.canSend(unitKey: "__collection__", unitLimit: 1) {
            do {
                let fetched = try await runFetcher(unitKey: "__collection__") {
                    try await fetchers.fetchCollectionParts(collectionID)
                }
                if !fetched.value.isEmpty {
                    var combinedByID = Dictionary(uniqueKeysWithValues: movieCandidates.map { ($0.id, $0) })
                    var combined = movieCandidates
                    for part in fetched.value where combinedByID[part.id] == nil {
                        combinedByID[part.id] = part
                        combined.append(part)
                    }
                    let filmUnits = units.filter { $0.classification == .filmLike && $0.roleWord != .specials && resolved[$0.key] == nil }
                    let matched = matchFilmUnitsToMovieCandidates(
                        units: filmUnits,
                        anchor: anchor,
                        movieCandidates: combined,
                        movieDetails: movieDetails,
                        claimedMovieIDs: claimedMovieIDs
                    )
                    for unit in filmUnits {
                        guard let res = matched[unit.key],
                              case .filmMovie(let prov, let id, let title, let year, let posterPath, let backdropPath, let overview, _) = res else { continue }
                        resolved[unit.key] = res
                        claim(provider: prov, media: .movie, id: id)
                        let cand = combinedByID[id]
                        await persistMatch(
                            unit: unit,
                            provider: prov,
                            providerID: id,
                            title: title,
                            year: year,
                            originalTitle: cand?.originalTitle,
                            media: .movie,
                            genreIDs: cand?.genreIDs ?? [],
                            posterPath: posterPath,
                            backdropPath: backdropPath,
                            overview: overview,
                            originalLanguage: nil,
                            unitRole: classificationKnown ? "film" : nil
                        )
                    }
                }
            } catch {
                // Collection parts are best-effort; continue to composite search.
            }
        }

        // 2. D2.3.4 + N4: Bounded composite search for non-role-word units.
        let regularUnits = units.filter { $0.roleWord == nil && resolved[$0.key] == nil }
        struct CandidateID: Hashable {
            let media: TMDBMediaType
            let id: String
        }
        var compositeCandidatesByUnit: [String: (unit: TitleDetailDiscoveredUnit, candidates: [UnitSearchCandidate])] = [:]

        let primaryAnchor = anchor.tmdbTitle?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty ?? anchor.folderTitle
        let secondaryAnchor: String? = {
            let folder = anchor.folderTitle.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !folder.isEmpty, ArtworkTitleMatcher.normalize(folder) != ArtworkTitleMatcher.normalize(primaryAnchor) else { return nil }
            return folder
        }()

        func compositeQuery(anchorName: String, subName: String) -> String {
            let trimmedSub = subName.trimmingCharacters(in: .whitespacesAndNewlines)
            let aKey = MediaTitleParser.titleKey(title: anchorName, year: nil)
            let sKey = MediaTitleParser.titleKey(title: trimmedSub, year: nil)
            if !aKey.isEmpty && sKey.hasPrefix(aKey) { return trimmedSub }
            return "\(anchorName) \(trimmedSub)"
        }

        var compositeStopped = false
        for unit in regularUnits {
            let allowedNow = compositeStopped || Task.isCancelled ? false : await fetchers.isAllowed()
            if !allowedNow {
                compositeStopped = true
                incompleteUnits.insert(unit.key)
                continue
            }
            let context = compositeContext(for: unit, anchor: anchor)
            var attempts: [(media: TMDBMediaType, query: String)] = []
            var seenAttempts = Set<String>()
            func appendAttempt(_ media: TMDBMediaType, _ query: String) {
                let cleaned = query.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !cleaned.isEmpty, PreparedTitle.looksLikeATitle(cleaned) else { return }
                let dedupeKey = "\(media.rawValue)|\(ArtworkTitleMatcher.normalize(cleaned))"
                if seenAttempts.insert(dedupeKey).inserted {
                    attempts.append((media, cleaned))
                }
            }

            switch unit.classification {
            case .episodeLike:
                appendAttempt(.tv, compositeQuery(anchorName: primaryAnchor, subName: unit.folderName))
                if let secondaryAnchor {
                    appendAttempt(.tv, compositeQuery(anchorName: secondaryAnchor, subName: unit.folderName))
                } else if unit.isWeakUnit, let numeric = MediaTitleParser.weakUnitNumericValue(unit.folderName),
                          numeric >= 2, unit.folderName != String(numeric) {
                    // e.g. `Ⅱ/` (`II`) -> also try `<anchor> 2` if `<anchor> II` returns nothing.
                    appendAttempt(.tv, compositeQuery(anchorName: primaryAnchor, subName: String(numeric)))
                }
            case .filmLike:
                // D2.3.4 + N4: movie then TV; also retry with the folder's anchor title when it differs from TMDB's title.
                appendAttempt(.movie, compositeQuery(anchorName: primaryAnchor, subName: unit.folderName))
                if let secondaryAnchor {
                    appendAttempt(.movie, compositeQuery(anchorName: secondaryAnchor, subName: unit.folderName))
                }
                appendAttempt(.tv, compositeQuery(anchorName: primaryAnchor, subName: unit.folderName))
                if let secondaryAnchor {
                    appendAttempt(.tv, compositeQuery(anchorName: secondaryAnchor, subName: unit.folderName))
                }
            }

            let compositeUnitBudget = (unit.classification == .filmLike && secondaryAnchor != nil)
                ? (maxRequestsPerUnit + 1)
                : maxRequestsPerUnit

            var passing: [UnitSearchCandidate] = []
            var sawError = false
            var cutOff = false
            for attempt in attempts {
                let allowedAttempt = Task.isCancelled ? false : await fetchers.isAllowed()
                if !allowedAttempt {
                    compositeStopped = true
                    cutOff = true
                    break
                }
                guard budget.canSend(unitKey: unit.key, unitLimit: compositeUnitBudget) else {
                    if budget.requestsSent >= budget.pageLimit {
                        cutOff = true
                    }
                    break
                }
                do {
                    let fetched = try await runFetcher(unitKey: unit.key) {
                        try await fetchers.searchTMDB(attempt.media, attempt.query)
                    }
                    if fetched.providerUnavailable {
                        cutOff = true
                        break
                    }
                    let hits = fetched.value.filter { cand in
                        !isClaimed(provider: ArtworkService.tmdb.rawValue, media: cand.media, id: cand.id)
                            && CompositeTitleRule.accepts(
                                anchorTitles: context.anchorTitles,
                                anchorYear: context.anchorYear,
                                unitTitle: context.unitTitle,
                                candidateNames: cand.allNames,
                                candidateYear: cand.year
                            )
                    }
                    if !hits.isEmpty {
                        passing = hits
                        break
                    }
                } catch is CancellationError {
                    sawError = true
                    compositeStopped = true
                    break
                } catch {
                    sawError = true
                }
            }
            if sawError { sawErrorByUnit[unit.key] = true }
            if cutOff { incompleteUnits.insert(unit.key) }
            compositeCandidatesByUnit[unit.key] = (unit, passing)
        }

        // Strict cross-unit 1-to-1 assignment for composite hits (D2.4 + S2).
        var compositeEdges: [(String, CandidateID)] = []
        var compositeLookup: [CandidateID: UnitSearchCandidate] = [:]
        for (unitKey, entry) in compositeCandidatesByUnit {
            if entry.candidates.count == 1 {
                let c = entry.candidates[0]
                let cid = CandidateID(media: c.media, id: c.id)
                compositeLookup[cid] = c
                compositeEdges.append((unitKey, cid))
            } else if entry.candidates.count > 1 {
                ambiguousUnits.insert(unitKey)
            }
        }
        let assignedComposite = SeriesFilmMatcher.resolveStrictUniquePairs(compositeEdges)
        for (unitKey, entry) in compositeCandidatesByUnit {
            if let cid = assignedComposite[unitKey], let chosen = compositeLookup[cid] {
                let resolution = makeResolution(
                    unit: entry.unit,
                    provider: ArtworkService.tmdb.rawValue,
                    candidate: chosen,
                    classificationKnown: classificationKnown
                )
                resolved[unitKey] = resolution
                claim(provider: ArtworkService.tmdb.rawValue, media: chosen.media, id: chosen.id)
                await persistMatch(
                    unit: entry.unit,
                    provider: ArtworkService.tmdb.rawValue,
                    providerID: chosen.id,
                    title: chosen.title,
                    year: chosen.year,
                    originalTitle: chosen.originalTitle,
                    media: chosen.media,
                    genreIDs: chosen.genreIDs,
                    posterPath: chosen.posterPath,
                    backdropPath: chosen.backdropPath,
                    overview: chosen.overview,
                    originalLanguage: chosen.originalLanguage,
                    unitRole: effectiveUnitRole(for: entry.unit)
                )
            } else if entry.candidates.count == 1 {
                // Lost a strict 1-to-1 conflict across two units -> ambiguous, do not persist negative miss or fall back to A4.
                ambiguousUnits.insert(unitKey)
            }
        }

        // 3. A2 Numeric unit fallback (`N >= 1`): if `<anchor> N` found no related series and anchor TMDB details
        // list season N, resolve as `.anchorSeason(N)`. `0` NEVER becomes season 0 automatically.
        // S4: applies ONLY to episode-like units (never film-like single long files in `2/`).
        // B1: only the series page (which listed the folder, `classificationKnown == true`) writes `unit_role = "season:N"`.
        var cachedAnchorSeasons: [TMDBSeasonSummary] = anchor.tmdbSeasons
        var fetchedAnchorSeasonsOnce = false
        for unit in regularUnits where resolved[unit.key] == nil && !ambiguousUnits.contains(unit.key) {
            guard unit.classification == .episodeLike,
                  unit.isWeakUnit,
                  let numeric = MediaTitleParser.weakUnitNumericValue(unit.folderName),
                  numeric >= 1 else { continue }
            guard classificationKnown else {
                // Folder has not been listed yet: defer A2 season fallback to the series page without freezing a miss.
                incompleteUnits.insert(unit.key)
                continue
            }
            if cachedAnchorSeasons.isEmpty, !fetchedAnchorSeasonsOnce,
               anchor.anchorMedia == .tv,
               let tmdbID = anchor.tmdbID, !tmdbID.isEmpty {
                let a2Budget = budget.requestsSent(for: unit.key) + 1
                let allowedA2 = Task.isCancelled ? false : await fetchers.isAllowed()
                if !allowedA2 || !budget.canSend(unitKey: unit.key, unitLimit: a2Budget) {
                    incompleteUnits.insert(unit.key)
                    continue
                }
                do {
                    let fetched = try await runFetcher(unitKey: unit.key) {
                        try await fetchers.fetchAnchorSeasons(tmdbID)
                    }
                    if fetched.providerUnavailable {
                        incompleteUnits.insert(unit.key)
                        continue
                    }
                    fetchedAnchorSeasonsOnce = true
                    cachedAnchorSeasons = fetched.value
                } catch {
                    sawErrorByUnit[unit.key] = true
                    continue
                }
            }
            if cachedAnchorSeasons.contains(where: { $0.seasonNumber == numeric }) {
                resolved[unit.key] = .anchorSeason(numeric)
                await persistMatch(
                    unit: unit,
                    provider: anchor.provider ?? ArtworkService.tmdb.rawValue,
                    providerID: anchor.tmdbID ?? "",
                    title: anchor.tmdbTitle ?? anchor.folderTitle,
                    year: anchor.effectiveYear,
                    originalTitle: anchor.tmdbOriginalTitle,
                    media: .tv,
                    genreIDs: anchor.genreIDs,
                    posterPath: nil,
                    backdropPath: nil,
                    overview: nil,
                    originalLanguage: nil,
                    unitRole: "season:\(numeric)",
                    anchorKey: anchor.seriesKey.isEmpty ? nil : anchor.seriesKey
                )
            }
        }

        // 4. A3 Role-word units (`前传`, `后传`, `外传`, `总集篇`, and Season-0-failed `番外`/`OVA`/`SP`).
        // D2.3.4 composite search is skipped for role words. Live-action anchors make ZERO Bangumi/relation requests.
        let roleUnits = units.filter { $0.roleWord != nil && resolved[$0.key] == nil }
        var anchorBangumiID: String? = anchor.bangumiSubjectID
        var searchedAnchorBangumi = (anchorBangumiID != nil)
        var loadedRelations: [BangumiRelatedSubject]? = preloadedBangumiRelations
        var fetchedRelations = (preloadedBangumiRelations != nil)
        var roleStopped = false

        for unit in roleUnits {
            guard let rawRole = unit.roleWord else { continue }
            guard anchor.isAnimeAnchor else {
                // Live-action anchor: zero Bangumi/relation requests; stays unmatched with `匹配…`.
                resolved[unit.key] = .unmatched
                continue
            }
            let allowedRole = roleStopped || Task.isCancelled ? false : await fetchers.isAllowed()
            if !allowedRole {
                roleStopped = true
                incompleteUnits.insert(unit.key)
                continue
            }
            let effectiveRole: UnitRoleWord = (rawRole == .specials) ? .sideStory : rawRole
            var sawError = false
            var roleIncomplete = false

            if !searchedAnchorBangumi {
                if budget.canSend(unitKey: unit.key, unitLimit: maxRequestsPerRoleUnit) {
                    do {
                        let fetched = try await runFetcher(unitKey: unit.key) {
                            try await fetchers.findBangumiAnchor(primaryAnchor, anchor.effectiveYear)
                        }
                        if fetched.providerUnavailable {
                            roleIncomplete = true
                        } else {
                            anchorBangumiID = fetched.value?.id
                            searchedAnchorBangumi = true
                        }
                    } catch is CancellationError {
                        sawError = true
                        roleStopped = true
                    } catch {
                        sawError = true
                    }
                } else {
                    roleIncomplete = true
                }
            }
            guard let bgmID = anchorBangumiID, !bgmID.isEmpty else {
                if sawError { sawErrorByUnit[unit.key] = true }
                if roleIncomplete { incompleteUnits.insert(unit.key) }
                resolved[unit.key] = .unmatched
                if !sawError && !roleIncomplete && searchedAnchorBangumi {
                    await persistMiss(unit: unit)
                }
                continue
            }

            if !fetchedRelations {
                if budget.canSend(unitKey: unit.key, unitLimit: maxRequestsPerRoleUnit) {
                    do {
                        let fetched = try await runFetcher(unitKey: unit.key) {
                            try await fetchers.fetchBangumiRelations(bgmID)
                        }
                        if fetched.providerUnavailable {
                            roleIncomplete = true
                        } else {
                            loadedRelations = fetched.value
                            fetchedRelations = true
                        }
                    } catch is CancellationError {
                        sawError = true
                        roleStopped = true
                    } catch {
                        sawError = true
                    }
                } else {
                    roleIncomplete = true
                }
            }
            guard let relations = loadedRelations else {
                if sawError { sawErrorByUnit[unit.key] = true }
                if roleIncomplete { incompleteUnits.insert(unit.key) }
                resolved[unit.key] = .unmatched
                continue
            }

            let targetRelations = effectiveRole.bangumiRelationValues
            let matchingAnime = relations.filter { rel in
                rel.type == 2 && targetRelations.contains(normalizedBangumiRelation(rel.relation))
            }

            if matchingAnime.isEmpty {
                resolved[unit.key] = .unmatched
                if !sawError && !roleIncomplete { await persistMiss(unit: unit) }
                continue
            }

            if matchingAnime.count >= 2 {
                // A3: >= 2 matches -> stay unmatched and list those Bangumi subjects first in `匹配…`.
                resolved[unit.key] = .unmatched
                ambiguousUnits.insert(unit.key)
                suggestedCandidates[unit.key] = matchingAnime.map { rel in
                    ArtworkSearchCandidate(
                        service: .bangumi,
                        providerID: String(rel.id),
                        title: rel.preferredTitle,
                        year: rel.year,
                        kind: unit.classification == .filmLike ? .film : .anime,
                        posterURL: rel.posterURL ?? fallbackBangumiPosterURL
                    )
                }
                continue
            }

            // Exactly 1 matching Bangumi anime relation: search TMDB with cleaned title + year (existing matcher >= 0.85, year +-1).
            let rel = matchingAnime[0]
            let searchTitles = [rel.preferredTitle, rel.alternateTitle].compactMap { raw -> String? in
                let t = raw?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                return (t.isEmpty || !PreparedTitle.looksLikeATitle(t)) ? nil : t
            }
            let mediaOrder: [TMDBMediaType] = unit.classification == .episodeLike ? [.tv] : [.movie, .tv]
            var acceptedTMDB: UnitSearchCandidate?
            var tmdbCutOffByBudget = false
            var tmdbUnavailable = false

            tmdbLoop: for media in mediaOrder {
                for title in searchTitles {
                    let allowedTMDB = Task.isCancelled ? false : await fetchers.isAllowed()
                    if !allowedTMDB {
                        sawError = true
                        roleStopped = true
                        break tmdbLoop
                    }
                    guard budget.canSend(unitKey: unit.key, unitLimit: maxRequestsPerRoleUnit) else {
                        if budget.requestsSent >= budget.pageLimit {
                            tmdbCutOffByBudget = true
                        }
                        break tmdbLoop
                    }
                    do {
                        let fetched = try await runFetcher(unitKey: unit.key) {
                            try await fetchers.searchTMDB(media, title)
                        }
                        if fetched.providerUnavailable {
                            tmdbUnavailable = true
                            break tmdbLoop
                        }
                        let available = fetched.value.filter { !isClaimed(provider: ArtworkService.tmdb.rawValue, media: $0.media, id: $0.id) }
                        if let best = chooseByTitleMatcher(
                            candidates: available,
                            title: rel.preferredTitle,
                            alternateTitle: rel.alternateTitle,
                            year: rel.year,
                            unitClassification: unit.classification,
                            requireStrictYearWindow: true
                        ) {
                            acceptedTMDB = best
                            break tmdbLoop
                        }
                    } catch is CancellationError {
                        sawError = true
                        roleStopped = true
                        break tmdbLoop
                    } catch {
                        sawError = true
                    }
                }
            }

            if let chosen = acceptedTMDB {
                let res = makeResolution(
                    unit: unit,
                    provider: ArtworkService.tmdb.rawValue,
                    candidate: chosen,
                    classificationKnown: classificationKnown
                )
                resolved[unit.key] = res
                claim(provider: ArtworkService.tmdb.rawValue, media: chosen.media, id: chosen.id)
                await persistMatch(
                    unit: unit,
                    provider: ArtworkService.tmdb.rawValue,
                    providerID: chosen.id,
                    title: chosen.title,
                    year: chosen.year,
                    originalTitle: chosen.originalTitle,
                    media: chosen.media,
                    genreIDs: chosen.genreIDs,
                    posterPath: chosen.posterPath,
                    backdropPath: chosen.backdropPath,
                    overview: chosen.overview,
                    originalLanguage: chosen.originalLanguage,
                    unitRole: effectiveUnitRole(for: unit)
                )
            } else if !sawError && !tmdbCutOffByBudget && !tmdbUnavailable {
                // Not on TMDB -> fall back to the Bangumi subject itself (name, poster, year) with local rows (A3).
                let bgmRelID = String(rel.id)
                if !isClaimed(provider: ArtworkService.bangumi.rawValue, media: nil, id: bgmRelID) {
                    claim(provider: ArtworkService.bangumi.rawValue, media: nil, id: bgmRelID)
                    let posterString = rel.posterURL?.absoluteString
                    let res: SeriesUnitResolution = unit.classification == .episodeLike
                        ? .relatedTV(
                            provider: ArtworkService.bangumi.rawValue,
                            providerID: bgmRelID,
                            title: rel.preferredTitle,
                            year: rel.year,
                            posterPath: posterString,
                            backdropPath: nil,
                            overview: nil,
                            isUserLocked: false
                        )
                        : .filmMovie(
                            provider: ArtworkService.bangumi.rawValue,
                            providerID: bgmRelID,
                            title: rel.preferredTitle,
                            year: rel.year,
                            posterPath: posterString,
                            backdropPath: nil,
                            overview: nil,
                            isUserLocked: false
                        )
                    resolved[unit.key] = res
                    await persistMatch(
                        unit: unit,
                        provider: ArtworkService.bangumi.rawValue,
                        providerID: bgmRelID,
                        title: rel.preferredTitle,
                        year: rel.year,
                        originalTitle: rel.alternateTitle,
                        media: unit.classification == .episodeLike ? .tv : .movie,
                        genreIDs: [16],
                        posterPath: posterString,
                        backdropPath: nil,
                        overview: nil,
                        originalLanguage: nil,
                        unitRole: effectiveUnitRole(for: unit)
                    )
                } else {
                    resolved[unit.key] = .unmatched
                }
            } else {
                if sawError { sawErrorByUnit[unit.key] = true }
                if tmdbCutOffByBudget || tmdbUnavailable { incompleteUnits.insert(unit.key) }
                resolved[unit.key] = .unmatched
            }
        }

        // 5. A4 Named units with real titles: after composite search fails, search once by own cleaned name.
        // S2: A4 gets its own 1-request allowance on top of composite search (still bounded by `budget.pageLimit`).
        // Requires >= 3 CJK or >= 4 Latin chars, not a role word, existing matcher >= 0.85, same animation/live-action
        // genre as anchor, kind fitting unit shape, and year >= anchorYear - 10 (or in already-loaded Bangumi relations).
        let ownNameEligible = regularUnits.filter { unit in
            resolved[unit.key] == nil
                && !ambiguousUnits.contains(unit.key)
                && !unit.isWeakUnit
                && unit.roleWord == nil
                && hasSubstantialOwnTitle(unit.folderName)
                && PreparedTitle.looksLikeATitle(unit.folderName)
        }
        var ownNameHits: [String: (unit: TitleDetailDiscoveredUnit, candidate: UnitSearchCandidate)] = [:]
        var ownNameStopped = false
        for unit in ownNameEligible {
            let allowedOwnName = ownNameStopped || Task.isCancelled ? false : await fetchers.isAllowed()
            if !allowedOwnName {
                ownNameStopped = true
                incompleteUnits.insert(unit.key)
                continue
            }
            let ownNameBudget = budget.requestsSent(for: unit.key) + 1
            guard budget.canSend(unitKey: unit.key, unitLimit: ownNameBudget) else {
                incompleteUnits.insert(unit.key)
                continue
            }
            let media: TMDBMediaType = unit.classification == .episodeLike ? .tv : .movie
            do {
                let fetched = try await runFetcher(unitKey: unit.key) {
                    try await fetchers.searchTMDB(media, unit.folderName)
                }
                if fetched.providerUnavailable {
                    incompleteUnits.insert(unit.key)
                    continue
                }
                let filtered = fetched.value.filter { cand in
                    guard !isClaimed(provider: ArtworkService.tmdb.rawValue, media: cand.media, id: cand.id) else { return false }
                    guard genreConsistent(candidate: cand, anchor: anchor) else { return false }
                    if let anchorYear = anchor.effectiveYear, let candYear = cand.year, candYear < anchorYear - 10 {
                        // Exemption: anime anchor whose Bangumi relations are already loaded and include this title.
                        guard anchor.isAnimeAnchor, let relations = loadedRelations, !relations.isEmpty,
                              matchesAnyBangumiRelation(candidate: cand, relations: relations) else {
                            return false
                        }
                    }
                    return true
                }
                if let best = chooseByTitleMatcher(
                    candidates: filtered,
                    title: unit.folderName,
                    alternateTitle: nil,
                    year: nil,
                    unitClassification: unit.classification,
                    requireStrictYearWindow: false
                ) {
                    ownNameHits[unit.key] = (unit, best)
                }
            } catch is CancellationError {
                sawErrorByUnit[unit.key] = true
                ownNameStopped = true
            } catch {
                sawErrorByUnit[unit.key] = true
            }
        }
        let ownNameEdges = ownNameHits.map { ($0.key, CandidateID(media: $0.value.candidate.media, id: $0.value.candidate.id)) }
        let assignedOwnName = SeriesFilmMatcher.resolveStrictUniquePairs(ownNameEdges)
        for (unitKey, hit) in ownNameHits {
            if assignedOwnName[unitKey] != nil {
                let res = makeResolution(
                    unit: hit.unit,
                    provider: ArtworkService.tmdb.rawValue,
                    candidate: hit.candidate,
                    classificationKnown: classificationKnown
                )
                resolved[unitKey] = res
                claim(provider: ArtworkService.tmdb.rawValue, media: hit.candidate.media, id: hit.candidate.id)
                await persistMatch(
                    unit: hit.unit,
                    provider: ArtworkService.tmdb.rawValue,
                    providerID: hit.candidate.id,
                    title: hit.candidate.title,
                    year: hit.candidate.year,
                    originalTitle: hit.candidate.originalTitle,
                    media: hit.candidate.media,
                    genreIDs: hit.candidate.genreIDs,
                    posterPath: hit.candidate.posterPath,
                    backdropPath: hit.candidate.backdropPath,
                    overview: hit.candidate.overview,
                    originalLanguage: hit.candidate.originalLanguage,
                    unitRole: effectiveUnitRole(for: hit.unit)
                )
            } else {
                ambiguousUnits.insert(unitKey)
            }
        }

        // 6. Finalize unresolved units and persist genuine negative misses ONLY when every applicable tier actually ran
        // without error, ambiguity, budget exhaustion, cancellation, or unavailable provider (B2).
        for unit in units where resolved[unit.key] == nil {
            resolved[unit.key] = .unmatched
            if sawErrorByUnit[unit.key] != true
                && !ambiguousUnits.contains(unit.key)
                && !incompleteUnits.contains(unit.key) {
                await persistMiss(unit: unit)
            }
        }

        output.resolved = resolved
        output.suggestedCandidates = suggestedCandidates
        output.requestsSent = budget.requestsSent
        output.requestsByUnit = budget.requestsByUnit
        output.loadedBangumiRelations = loadedRelations ?? []
        return output
    }

    /// Single-unit entry point called by the drive detail page and Home's online pass for a composite title (A1).
    /// Runs the exact same offline + online rules as the series page and writes to the shared match cache.
    public static func resolveSingleUnit(
        unit: TitleDetailDiscoveredUnit,
        anchor: AnchorContext,
        placementsByPath: [String: MediaPlacementRecord] = [:],
        artworkRecords: [String: ArtworkRecord] = [:],
        onlineMatchCache: [String: OnlineMatchCacheRecord] = [:],
        movieCandidates: [TMDBMovieCandidate] = [],
        movieDetails: [String: TMDBTitleDetails] = [:],
        season0Episodes: [TMDBEpisodeDetails] = [],
        season0Checked: Bool = false,
        matchedSpecialsPaths: Set<String> = [],
        fetchers: UnitResolverFetchers,
        budget: UnitResolutionBudget = UnitResolutionBudget(),
        drives: any RemoteDriveResolving = RemoteDriveRegistry.live,
        classificationKnown: Bool = false
    ) async -> (resolution: SeriesUnitResolution, suggestedCandidates: [ArtworkSearchCandidate], requestsSent: Int) {
        let offline = resolveOffline(
            units: [unit],
            anchor: anchor,
            placementsByPath: placementsByPath,
            artworkRecords: artworkRecords,
            onlineMatchCache: onlineMatchCache,
            movieCandidates: movieCandidates,
            movieDetails: movieDetails,
            season0Episodes: season0Episodes,
            season0Checked: season0Checked,
            matchedSpecialsPaths: matchedSpecialsPaths,
            drives: drives,
            now: fetchers.now()
        )
        if let hit = offline.resolved[unit.key] {
            return (hit, [], 0)
        }
        guard !offline.needsCompositeSearch.isEmpty else {
            return (.unmatched, [], 0)
        }
        let online = await resolveOnline(
            offline: offline,
            anchor: anchor,
            movieCandidates: movieCandidates,
            movieDetails: movieDetails,
            fetchers: fetchers,
            budget: budget,
            classificationKnown: classificationKnown
        )
        return (
            online.resolved[unit.key] ?? .unmatched,
            online.suggestedCandidates[unit.key] ?? [],
            online.requestsSent
        )
    }

    // MARK: Automatic Folder-Season Split Pass (0.7.0 §2, F1)

    /// Evaluates candidate folder-label season units (`season >= 2`, `seasonFromFolder == true`) for one anchor series
    /// using the 5-step rule from 0.7.0 §2. Reuses `UnitResolverFetchers` and `UnitResolutionBudget` with zero direct
    /// SQLite or HTTP access; callers persist returned `.split` decisions only when history recording is on.
    public static func resolveFolderSeasonUnits(
        anchor: AnchorContext,
        anchorIsUserLocked: Bool = false,
        candidates: [FolderSeasonUnitCandidate],
        claimedTVIDs: Set<String> = [],
        fetchers: UnitResolverFetchers,
        budget: UnitResolutionBudget = UnitResolutionBudget()
    ) async -> FolderSeasonResolutionOutput {
        var outcomes: [Int: FolderSeasonUnitOutcome] = [:]
        guard !candidates.isEmpty else {
            return FolderSeasonResolutionOutput(
                outcomes: outcomes,
                requestsSent: budget.requestsSent,
                requestsByUnit: budget.requestsByUnit
            )
        }

        // Deduplicate by season in deterministic ascending order.
        var bySeason: [Int: FolderSeasonUnitCandidate] = [:]
        for candidate in candidates where bySeason[candidate.season] == nil {
            bySeason[candidate.season] = candidate
        }
        let sortedCandidates = bySeason.values.sorted { $0.season < $1.season }

        var claimed = claimedTVIDs
        var anchorSeasons = anchor.tmdbSeasons
        var fetchedAnchorSeasonsOnce = false
        var anchorSeasonsUnavailable = false
        var incomplete = false

        let anchorNorms = Set(anchor.allAnchorTitles.map(ArtworkTitleMatcher.normalize).filter { !$0.isEmpty })
        let primaryAnchor = anchor.tmdbTitle?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty
            ?? anchor.folderTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        let originalAnchor = anchor.tmdbOriginalTitle?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty

        for candidate in sortedCandidates {
            let season = candidate.season

            // Step 1: A locked decision row wins; an unlocked existing row is sticky (never re-asked while it exists),
            // and only a fresh positive contrary TMDB season list containing N reverts an unlocked split.
            if let existing = candidate.existingDecision {
                if existing.userLocked {
                    outcomes[season] = .keepExisting
                    continue
                }
                if existing.isSplit {
                    if anchor.provider == ArtworkService.tmdb.rawValue,
                       anchor.anchorMedia == .tv,
                       !anchor.tmdbSeasons.isEmpty,
                       anchor.tmdbSeasons.contains(where: { $0.seasonNumber == season }) {
                        outcomes[season] = .revertUnlockedSplit
                    } else {
                        outcomes[season] = .keepExisting
                    }
                    continue
                }
                outcomes[season] = .keepExisting
                continue
            }

            // Candidate gate: folder-label season N >= 2; explicit SxxEyy/S2/第2季, season 0, and specials never qualify.
            guard season >= 2 else {
                outcomes[season] = .unchanged
                continue
            }
            let regularFiles = candidate.files.filter { !$0.isExtra && !$0.isSpecial }
            guard !regularFiles.isEmpty, regularFiles.allSatisfy(\.seasonFromFolder) else {
                outcomes[season] = .unchanged
                continue
            }

            // Step 3 (pure-local restart & alternate-title signals checked before any network call):
            // at least two numbered regular files with >= 2 distinct episode numbers and lowest <= 2.
            var distinctEpisodes = Set<Int>()
            var numberedFileCount = 0
            for file in regularFiles {
                guard let ep = file.episode, ep >= 1 else { continue }
                numberedFileCount += 1
                if let end = file.episodeEnd, end > ep, end - ep <= 20 {
                    for n in ep...end { distinctEpisodes.insert(n) }
                } else {
                    distinctEpisodes.insert(ep)
                }
            }
            guard numberedFileCount >= 2, distinctEpisodes.count >= 2,
                  let minEpisode = distinctEpisodes.min(), minEpisode <= 2,
                  let highestEpisode = distinctEpisodes.max() else {
                outcomes[season] = .unchanged
                continue
            }

            let unit1AltNorms = Set(candidate.unit1AlternateTitles.map(ArtworkTitleMatcher.normalize).filter { !$0.isEmpty })
            var matchingAltCount = 0
            var altFrequencies: [String: (raw: String, count: Int, order: Int)] = [:]
            for (idx, file) in regularFiles.enumerated() {
                guard let rawAlt = file.alternateTitle?.trimmingCharacters(in: .whitespacesAndNewlines),
                      !rawAlt.isEmpty else { continue }
                let form = ArtworkTitleMatcher.form(of: rawAlt)
                guard form.season == nil, form.number == season, !form.core.isEmpty else { continue }
                let norm = ArtworkTitleMatcher.normalize(rawAlt)
                guard !norm.isEmpty, !unit1AltNorms.contains(norm), !anchorNorms.contains(norm) else { continue }
                matchingAltCount += 1
                if var entry = altFrequencies[norm] {
                    entry.count += 1
                    altFrequencies[norm] = entry
                } else {
                    altFrequencies[norm] = (rawAlt, 1, idx)
                }
            }
            let hasMatchingAltTitle = matchingAltCount * 2 >= regularFiles.count
            let dominantAltTitle: String? = hasMatchingAltTitle
                ? altFrequencies.values.max(by: { lhs, rhs in
                    lhs.count != rhs.count ? lhs.count < rhs.count : lhs.order > rhs.order
                })?.raw
                : nil

            // Step 2: Positive TMDB anchor evidence required; Bangumi/TVmaze/no-key/locked/offline/fetch-fail = unknown.
            guard !anchorIsUserLocked,
                  anchor.provider == ArtworkService.tmdb.rawValue,
                  anchor.anchorMedia == .tv,
                  let anchorTMDBID = anchor.tmdbID,
                  TMDBClient.validDetailProviderID(anchorTMDBID) else {
                outcomes[season] = .unchanged
                continue
            }

            if anchorSeasons.isEmpty {
                if !fetchedAnchorSeasonsOnce && !anchorSeasonsUnavailable {
                    let anchorBudgetKey = "__anchor_seasons__:\(anchorTMDBID)"
                    let allowed = Task.isCancelled ? false : await fetchers.isAllowed()
                    if !allowed {
                        anchorSeasonsUnavailable = true
                    } else if budget.canSend(unitKey: anchorBudgetKey, unitLimit: 1) {
                        do {
                            let fetched = try await runBudgetedFetcher(unitKey: anchorBudgetKey, budget: budget) {
                                try await fetchers.fetchAnchorSeasons(anchorTMDBID)
                            }
                            if fetched.providerUnavailable {
                                anchorSeasonsUnavailable = true
                            } else {
                                fetchedAnchorSeasonsOnce = true
                                anchorSeasons = fetched.value
                            }
                        } catch {
                            anchorSeasonsUnavailable = true
                        }
                    }
                }
                if anchorSeasonsUnavailable {
                    incomplete = true
                }
                guard !anchorSeasons.isEmpty else {
                    outcomes[season] = .unchanged
                    continue
                }
            }

            // If the anchor's fetched TMDB season list contains season N: keep season N, even if a separate "Title N" exists.
            if anchorSeasons.contains(where: { $0.seasonNumber == season }) {
                outcomes[season] = .unchanged
                continue
            }

            // Step 4: Bounded online check sending ONLY "<anchor title> <N>" and the unit's cleaned alternate title.
            var searchQueries: [String] = []
            var seenQueryNorms = Set<String>()
            func appendQuery(_ raw: String) {
                let cleaned = raw.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !cleaned.isEmpty, PreparedTitle.looksLikeATitle(cleaned) else { return }
                let norm = ArtworkTitleMatcher.normalize(cleaned)
                guard !norm.isEmpty, seenQueryNorms.insert(norm).inserted else { return }
                searchQueries.append(cleaned)
            }
            if !primaryAnchor.isEmpty {
                appendQuery("\(primaryAnchor) \(season)")
            }
            if let dominantAltTitle {
                appendQuery(dominantAltTitle)
            }
            guard let primaryQuery = searchQueries.first else {
                outcomes[season] = .unchanged
                continue
            }

            let primaryNorm = ArtworkTitleMatcher.normalize(primaryQuery)
            let matcherAlternate: String? = {
                if let dominantAltTitle, ArtworkTitleMatcher.normalize(dominantAltTitle) != primaryNorm {
                    return dominantAltTitle
                }
                if let originalAnchor {
                    let origComposite = "\(originalAnchor) \(season)"
                    if ArtworkTitleMatcher.normalize(origComposite) != primaryNorm {
                        return origComposite
                    }
                }
                return nil
            }()
            // Query year MUST be nil (composite floor `candidateYear >= anchorYear - 1` is enforced below, not `yearAgrees`).
            let matchQuery = ArtworkQuery(title: primaryQuery, alternateTitle: matcherAlternate, year: nil, kind: .series)
            let unitBudgetKey = SeriesUnitScope.unitKey(anchorKey: candidate.anchorKey, season: season)

            var matchedCandidate: UnitSearchCandidate?
            for queryText in searchQueries {
                let allowed = Task.isCancelled ? false : await fetchers.isAllowed()
                guard allowed else {
                    incomplete = true
                    break
                }
                guard budget.canSend(unitKey: unitBudgetKey, unitLimit: maxRequestsPerFolderSeasonUnit) else {
                    break
                }
                do {
                    let fetched = try await runBudgetedFetcher(unitKey: unitBudgetKey, budget: budget) {
                        try await fetchers.searchTMDB(.tv, queryText)
                    }
                    if fetched.providerUnavailable {
                        incomplete = true
                        break
                    }
                    let eligible = fetched.value.filter { cand in
                        guard cand.media == .tv,
                              cand.id != anchorTMDBID,
                              !claimed.contains(cand.id),
                              TMDBClient.validDetailProviderID(cand.id),
                              let candYear = cand.year else { return false }
                        if let anchorYear = anchor.effectiveYear, candYear < anchorYear - 1 {
                            return false
                        }
                        return true
                    }
                    guard !eligible.isEmpty else { continue }
                    let matcherCandidates = eligible.map { cand in
                        ArtworkCandidate(
                            providerID: cand.id,
                            names: cand.allNames,
                            year: cand.year,
                            imageText: cand.posterPath,
                            kindMatches: true,
                            isSeries: true
                        )
                    }
                    func isExactCoreAndNumber(_ comparison: ArtworkTitleMatcher.Comparison) -> Bool {
                        comparison.exactNumber && comparison.similarity >= 1 - 1e-9
                    }
                    let exactWinner: ArtworkCandidate? = {
                        if let best = ArtworkTitleMatcher.bestMatch(for: matchQuery, among: matcherCandidates, preferExactNumber: true),
                           isExactCoreAndNumber(best.comparison) {
                            return best.candidate
                        }
                        let exactOnly = matcherCandidates.filter { cand in
                            guard let match = ArtworkTitleMatcher.bestMatch(for: matchQuery, among: [cand], preferExactNumber: true) else {
                                return false
                            }
                            return isExactCoreAndNumber(match.comparison)
                        }
                        guard let exactBest = ArtworkTitleMatcher.bestMatch(for: matchQuery, among: exactOnly, preferExactNumber: true),
                              isExactCoreAndNumber(exactBest.comparison) else { return nil }
                        return exactBest.candidate
                    }()
                    if let winner = exactWinner,
                       let found = eligible.first(where: { $0.id == winner.providerID }) {
                        matchedCandidate = found
                        break
                    }
                } catch {
                    incomplete = true
                    break
                }
            }

            guard let chosen = matchedCandidate else {
                outcomes[season] = .unchanged
                continue
            }

            // Fetch candidate TV entry's seasons by returned TMDB ID to check distinct episode count.
            let allowedDetails = Task.isCancelled ? false : await fetchers.isAllowed()
            guard allowedDetails else {
                incomplete = true
                outcomes[season] = .unchanged
                continue
            }
            guard budget.canSend(unitKey: unitBudgetKey, unitLimit: maxRequestsPerFolderSeasonUnit) else {
                outcomes[season] = .unchanged
                continue
            }
            let candidateSeasons: [TMDBSeasonSummary]
            do {
                let fetched = try await runBudgetedFetcher(unitKey: unitBudgetKey, budget: budget) {
                    try await fetchers.fetchAnchorSeasons(chosen.id)
                }
                guard !fetched.providerUnavailable else {
                    incomplete = true
                    outcomes[season] = .unchanged
                    continue
                }
                candidateSeasons = fetched.value
            } catch {
                incomplete = true
                outcomes[season] = .unchanged
                continue
            }

            let season1Count = candidateSeasons.first(where: { $0.seasonNumber == 1 })?.episodeCount
            let regularSum = candidateSeasons
                .filter { $0.seasonNumber > 0 }
                .compactMap(\.episodeCount)
                .filter { $0 > 0 }
                .reduce(0, +)
            let candidateEpisodeCount = (season1Count ?? 0) > 0 ? season1Count! : regularSum
            guard candidateEpisodeCount > 0 else {
                outcomes[season] = .unchanged
                continue
            }

            let upperTolerance = min(3, max(1, candidateEpisodeCount / 4))
            guard distinctEpisodes.count <= candidateEpisodeCount + upperTolerance,
                  highestEpisode <= candidateEpisodeCount + upperTolerance else {
                outcomes[season] = .unchanged
                continue
            }
            if !hasMatchingAltTitle {
                let lowerTolerance = candidateEpisodeCount >= 6 ? 2 : (candidateEpisodeCount >= 4 ? 1 : 0)
                guard distinctEpisodes.count >= candidateEpisodeCount - lowerTolerance else {
                    outcomes[season] = .unchanged
                    continue
                }
            }

            // Step 5: Accepted -> split.
            claimed.insert(chosen.id)
            outcomes[season] = .split(FolderSeasonSplitMatch(
                provider: ArtworkService.tmdb.rawValue,
                providerID: chosen.id,
                media: .tv,
                matchedTitle: chosen.title,
                matchedYear: chosen.year,
                originalTitle: chosen.originalTitle,
                posterPath: chosen.posterPath,
                backdropPath: chosen.backdropPath,
                overview: chosen.overview,
                originalLanguage: chosen.originalLanguage,
                genreIDs: chosen.genreIDs
            ))
        }

        return FolderSeasonResolutionOutput(
            outcomes: outcomes,
            requestsSent: budget.requestsSent,
            requestsByUnit: budget.requestsByUnit,
            incomplete: incomplete
        )
    }

    private static func runBudgetedFetcher<T>(
        unitKey: String,
        budget: UnitResolutionBudget,
        _ call: () async throws -> UnitFetchResult<T>
    ) async throws -> UnitFetchResult<T> {
        let outer = ArtworkRequestTally.current
        let local = ArtworkRequestTally()
        defer {
            if let outer {
                for (service, count) in local.byService {
                    for _ in 0..<count { outer.add(service) }
                }
            }
        }
        do {
            let res = try await ArtworkRequestTally.$current.withValue(local) {
                try await call()
            }
            let sentCount = max(local.total, res.didSendRequest ? 1 : 0)
            for _ in 0..<sentCount {
                budget.record(unitKey: unitKey, didSendRequest: true)
            }
            return res
        } catch let wrapped as UnitFetchError {
            let sentCount = max(local.total, wrapped.didSendRequest ? 1 : 0)
            for _ in 0..<sentCount {
                budget.record(unitKey: unitKey, didSendRequest: true)
            }
            throw wrapped.underlying
        } catch {
            if local.total > 0 {
                for _ in 0..<local.total {
                    budget.record(unitKey: unitKey, didSendRequest: true)
                }
            }
            throw error
        }
    }

    // MARK: Tier & Matching Helpers

    private static func matchFilmUnitsToMovieCandidates(
        units: [TitleDetailDiscoveredUnit],
        anchor: AnchorContext,
        movieCandidates: [TMDBMovieCandidate],
        movieDetails: [String: TMDBTitleDetails],
        claimedMovieIDs: Set<String>
    ) -> [String: SeriesUnitResolution] {
        let available = movieCandidates.filter { !claimedMovieIDs.contains($0.id) }
        guard !available.isEmpty else { return [:] }
        let byID = Dictionary(uniqueKeysWithValues: available.map { ($0.id, $0) })
        var edges: [(String, String)] = []
        for unit in units {
            let context = compositeContext(for: unit, anchor: anchor)
            var passing: [TMDBMovieCandidate] = []
            for candidate in available {
                let titles = [candidate.title, candidate.originalTitle].compactMap { $0 }
                let year = TitleDetailFormat.year(of: candidate.releaseDate)
                if CompositeTitleRule.accepts(
                    anchorTitles: context.anchorTitles,
                    anchorYear: context.anchorYear,
                    unitTitle: context.unitTitle,
                    candidateNames: titles,
                    candidateYear: year
                ) {
                    passing.append(candidate)
                }
            }
            if passing.count == 1 {
                edges.append((unit.key, passing[0].id))
            } else if passing.count > 1 {
                // D2.4: runtime only breaks ties between candidates that ALREADY pass the name rule.
                let unitSeconds = totalDurationSeconds(of: unit)
                if unitSeconds > 0 {
                    let runtimeHits = passing.filter { cand in
                        guard let runtime = movieDetails[cand.id]?.runtimeMinutes, runtime > 0 else { return false }
                        return SeriesFilmMatcher.durationsMatch(fileSeconds: unitSeconds, candidateMinutes: runtime)
                    }
                    if runtimeHits.count == 1 {
                        edges.append((unit.key, runtimeHits[0].id))
                    }
                }
            }
        }
        var out: [String: SeriesUnitResolution] = [:]
        for (unitKey, movieID) in SeriesFilmMatcher.resolveStrictUniquePairs(edges) {
            guard let candidate = byID[movieID] else { continue }
            out[unitKey] = .filmMovie(
                provider: ArtworkService.tmdb.rawValue,
                providerID: candidate.id,
                title: candidate.title,
                year: TitleDetailFormat.year(of: candidate.releaseDate),
                posterPath: candidate.poster?.path,
                backdropPath: candidate.backdrop?.path,
                overview: candidate.overview,
                isUserLocked: false
            )
        }
        return out
    }

    private static func makeResolution(
        unit: TitleDetailDiscoveredUnit,
        provider: String,
        candidate: UnitSearchCandidate,
        classificationKnown: Bool = true
    ) -> SeriesUnitResolution {
        if !classificationKnown {
            // B1: when folder contents have not been listed (Home / Drive single-title lookup), accepted media decides.
            if candidate.media == .tv {
                return .relatedTV(
                    provider: provider,
                    providerID: candidate.id,
                    title: candidate.title,
                    year: candidate.year,
                    posterPath: candidate.posterPath,
                    backdropPath: candidate.backdropPath,
                    overview: candidate.overview,
                    isUserLocked: false
                )
            }
            return .filmMovie(
                provider: provider,
                providerID: candidate.id,
                title: candidate.title,
                year: candidate.year,
                posterPath: candidate.posterPath,
                backdropPath: candidate.backdropPath,
                overview: candidate.overview,
                isUserLocked: false
            )
        }
        switch (unit.classification, candidate.media) {
        case (.episodeLike, _):
            return .relatedTV(
                provider: provider,
                providerID: candidate.id,
                title: candidate.title,
                year: candidate.year,
                posterPath: candidate.posterPath,
                backdropPath: candidate.backdropPath,
                overview: candidate.overview,
                isUserLocked: false
            )
        case (.filmLike, .movie):
            return .filmMovie(
                provider: provider,
                providerID: candidate.id,
                title: candidate.title,
                year: candidate.year,
                posterPath: candidate.posterPath,
                backdropPath: candidate.backdropPath,
                overview: candidate.overview,
                isUserLocked: false
            )
        case (.filmLike, .tv):
            return .filmTV(
                provider: provider,
                providerID: candidate.id,
                title: candidate.title,
                year: candidate.year,
                posterPath: candidate.posterPath,
                backdropPath: candidate.backdropPath,
                overview: candidate.overview,
                isUserLocked: false
            )
        }
    }

    private static func chooseByTitleMatcher(
        candidates: [UnitSearchCandidate],
        title: String,
        alternateTitle: String?,
        year: Int?,
        unitClassification: TitleDetailUnitClassification,
        requireStrictYearWindow: Bool
    ) -> UnitSearchCandidate? {
        let filtered: [UnitSearchCandidate]
        if requireStrictYearWindow, let targetYear = year {
            filtered = candidates.filter { cand in
                guard let cy = cand.year else { return true }
                return abs(cy - targetYear) <= 1
            }
        } else {
            filtered = candidates
        }
        guard !filtered.isEmpty else { return nil }
        let kind: MediaKindGuess = unitClassification == .filmLike ? .film : .series
        let query = ArtworkQuery(title: title, alternateTitle: alternateTitle, year: year, kind: kind)
        let matcherCandidates = filtered.map { cand in
            ArtworkCandidate(
                providerID: cand.id,
                names: cand.allNames,
                year: cand.year,
                imageText: cand.posterPath,
                kindMatches: true,
                isSeries: cand.media == .tv
            )
        }
        guard let best = ArtworkTitleMatcher.best(for: query, among: matcherCandidates),
              best.similarity >= 0.85 else { return nil }
        return filtered.first(where: { $0.id == best.candidate.providerID })
    }

    private static func genreConsistent(candidate: UnitSearchCandidate, anchor: AnchorContext) -> Bool {
        let candidateIsAnime = candidate.genreIDs.contains(16)
        if anchor.isAnimeAnchor {
            return candidateIsAnime
        }
        if !anchor.genreIDs.isEmpty {
            return !candidateIsAnime
        }
        return true
    }

    private static func matchesAnyBangumiRelation(
        candidate: UnitSearchCandidate,
        relations: [BangumiRelatedSubject]
    ) -> Bool {
        let candNames = candidate.allNames
        guard !candNames.isEmpty else { return false }
        for rel in relations where rel.type == 2 {
            let relNames = [rel.nameCN, rel.name].filter { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
            for cn in candNames {
                for rn in relNames {
                    if ArtworkTitleMatcher.similarity(cn, rn) >= 0.85 {
                        return true
                    }
                }
            }
        }
        return false
    }

    /// True when `name` contains at least 3 CJK or 4 Latin characters (A4 own-name search threshold).
    public static func hasSubstantialOwnTitle(_ name: String) -> Bool {
        let norm = CompositeTitleRule.normalize(name)
        var cjk = 0
        var latin = 0
        for scalar in norm.unicodeScalars {
            if (0x3400...0x4DBF).contains(scalar.value)
                || (0x4E00...0x9FFF).contains(scalar.value)
                || (0xF900...0xFAFF).contains(scalar.value)
                || (0x20000...0x2FA1F).contains(scalar.value)
                || (0x3040...0x30FF).contains(scalar.value)
                || (0xAC00...0xD7AF).contains(scalar.value) {
                cjk += 1
            } else if scalar.value < 0x0250, CharacterSet.letters.contains(scalar) {
                latin += 1
            }
        }
        return cjk >= 3 || latin >= 4
    }

    private static func normalizedBangumiRelation(_ raw: String) -> String {
        SeriesFilmRules.foldForComparison(raw.trimmingCharacters(in: .whitespacesAndNewlines))
    }

    private enum Tier1PlacementDecision {
        case wholeUnit(SeriesUnitResolution)
        case split(remainingFiles: [TitleDetailFile], extracted: [(file: TitleDetailFile, placement: MediaPlacementRecord)])
        case none
    }

    private static func evaluateTier1Placements(
        unit: TitleDetailDiscoveredUnit,
        placementsByPath: [String: MediaPlacementRecord],
        artworkRecords: [String: ArtworkRecord],
        drives: any RemoteDriveResolving
    ) -> Tier1PlacementDecision {
        guard !unit.files.isEmpty else { return .none }
        // 1a. Per-file `media_placement` overrides on unit files.
        // A placement decides for the whole unit ONLY when EVERY file of the unit carries that same whole-unit placement;
        // otherwise placed files leave the unit to be handled individually and the unplaced files resolve on their own.
        var placed: [(file: TitleDetailFile, placement: MediaPlacementRecord)] = []
        var unplaced: [TitleDetailFile] = []
        for file in unit.files {
            if let record = file.allURLs.lazy.compactMap({ url in
                MediaLibrary.placementPath(for: url, drives: drives).flatMap { placementsByPath[$0] }
            }).first {
                placed.append((file, record))
            } else {
                unplaced.append(file)
            }
        }
        guard !placed.isEmpty else { return .none }

        if unplaced.isEmpty {
            let records = placed.map(\.placement)
            if records.allSatisfy({ $0.role == .standalone }) {
                return .wholeUnit(.excludedStandalone)
            }
            if records.allSatisfy({ $0.role == .film }) {
                let refs = records.compactMap { ref -> String? in
                    guard let value = ref.tmdbRef, !value.isEmpty else { return nil }
                    return value
                }
                if refs.count == records.count, Set(refs).count == 1, let filmRef = refs.first {
                    if let art = artworkRecords[unit.compositeKey], art.userLocked,
                       art.provider == ArtworkService.tmdb.rawValue, art.providerID == filmRef,
                       art.contentFacts?.media == .tv {
                        return .wholeUnit(.filmTV(
                            provider: art.provider,
                            providerID: filmRef,
                            title: art.matchedTitle ?? unit.folderName,
                            year: art.matchedYear,
                            posterPath: nil,
                            backdropPath: nil,
                            overview: nil,
                            isUserLocked: true
                        ))
                    }
                    let matchedTitle = artworkRecords[unit.compositeKey]?.matchedTitle ?? unit.folderName
                    let matchedYear = artworkRecords[unit.compositeKey]?.matchedYear
                    return .wholeUnit(.filmMovie(
                        provider: ArtworkService.tmdb.rawValue,
                        providerID: filmRef,
                        title: matchedTitle,
                        year: matchedYear,
                        posterPath: nil,
                        backdropPath: nil,
                        overview: nil,
                        isUserLocked: true
                    ))
                }
            }
            if records.allSatisfy({ $0.role == .special }) {
                let episodeNumbers = records.compactMap { record -> Int? in
                    guard let specRef = record.tmdbRef, let epNum = Int(specRef), epNum >= 0 else { return nil }
                    return epNum
                }
                if episodeNumbers.count == records.count, Set(episodeNumbers).count == 1, let epNum = episodeNumbers.first {
                    return .wholeUnit(.anchorSpecial(episodeNumber: epNum))
                }
            }
            return .split(remainingFiles: [], extracted: placed)
        }

        return .split(remainingFiles: unplaced, extracted: placed)
    }

    private static func resolveTier1LockedArtwork(
        unit: TitleDetailDiscoveredUnit,
        artworkRecords: [String: ArtworkRecord]
    ) -> SeriesUnitResolution? {
        // 1b. User-locked `artwork` row for the unit's composite key.
        if !unit.compositeKey.isEmpty,
           let locked = artworkRecords[unit.compositeKey],
           locked.userLocked,
           locked.source == .online,
           !locked.providerID.isEmpty {
            return resolutionFromArtwork(locked, unit: unit, isUserLocked: true)
        }
        return nil
    }

    private static func resolveTier2Stored(
        unit: TitleDetailDiscoveredUnit,
        anchor: AnchorContext,
        artworkRecords: [String: ArtworkRecord],
        onlineMatchCache: [String: OnlineMatchCacheRecord],
        now: Date
    ) -> SeriesUnitResolution? {
        guard !unit.compositeKey.isEmpty else { return nil }
        // 2a. Unexpired automatic online artwork row (written earlier by Home).
        if let art = artworkRecords[unit.compositeKey],
           art.source == .online, !art.isExpired(at: now),
           !art.providerID.isEmpty {
            return resolutionFromArtwork(art, unit: unit, isUserLocked: art.userLocked)
        }
        // 2b. Unexpired shared `online_match_cache` row (written earlier by Home, Drive Browser, or Series Page).
        if let cached = onlineMatchCache[unit.compositeKey], !cached.isExpired(at: now) {
            if cached.isMiss {
                return .unmatched
            }
            // A2: stored numeric-unit season alias (`unit_role = "season:<N>"`).
            if let seasonNum = HomeModelBuilder.anchorSeasonNumber(from: cached.unitRole),
               cached.anchorKey == nil || cached.anchorKey == anchor.seriesKey
                || SeriesFilmRules.baseKey(of: cached.anchorKey ?? "") == SeriesFilmRules.baseKey(of: anchor.seriesKey) {
                return .anchorSeason(seasonNum)
            }
            guard !cached.providerID.isEmpty else { return nil }
            let media = cached.contentFacts?.media
            switch unit.classification {
            case .episodeLike:
                if media == .movie { return nil }
                return .relatedTV(
                    provider: cached.provider,
                    providerID: cached.providerID,
                    title: cached.matchedTitle.isEmpty ? unit.compositeTitle : cached.matchedTitle,
                    year: cached.matchedYear,
                    posterPath: cached.posterPath,
                    backdropPath: cached.backdropPath,
                    overview: cached.overview,
                    isUserLocked: false
                )
            case .filmLike:
                if media == .tv {
                    return .filmTV(
                        provider: cached.provider,
                        providerID: cached.providerID,
                        title: cached.matchedTitle.isEmpty ? unit.folderName : cached.matchedTitle,
                        year: cached.matchedYear,
                        posterPath: cached.posterPath,
                        backdropPath: cached.backdropPath,
                        overview: cached.overview,
                        isUserLocked: false
                    )
                }
                return .filmMovie(
                    provider: cached.provider,
                    providerID: cached.providerID,
                    title: cached.matchedTitle.isEmpty ? unit.folderName : cached.matchedTitle,
                    year: cached.matchedYear,
                    posterPath: cached.posterPath,
                    backdropPath: cached.backdropPath,
                    overview: cached.overview,
                    isUserLocked: false
                )
            }
        }
        return nil
    }

    private static func resolutionFromArtwork(
        _ record: ArtworkRecord,
        unit: TitleDetailDiscoveredUnit,
        isUserLocked: Bool
    ) -> SeriesUnitResolution? {
        let media = record.contentFacts?.media
        switch unit.classification {
        case .episodeLike:
            // S3: a user-locked movie on an episode-like unit becomes a 剧场版 film row because hand choices always win.
            if media == .movie {
                guard isUserLocked else { return nil }
                return .filmMovie(
                    provider: record.provider,
                    providerID: record.providerID,
                    title: record.matchedTitle ?? unit.folderName,
                    year: record.matchedYear,
                    posterPath: nil,
                    backdropPath: nil,
                    overview: nil,
                    isUserLocked: true
                )
            }
            return .relatedTV(
                provider: record.provider,
                providerID: record.providerID,
                title: record.matchedTitle ?? unit.compositeTitle,
                year: record.matchedYear,
                posterPath: nil,
                backdropPath: nil,
                overview: nil,
                isUserLocked: isUserLocked
            )
        case .filmLike:
            if media == .tv {
                return .filmTV(
                    provider: record.provider,
                    providerID: record.providerID,
                    title: record.matchedTitle ?? unit.folderName,
                    year: record.matchedYear,
                    posterPath: nil,
                    backdropPath: nil,
                    overview: nil,
                    isUserLocked: isUserLocked
                )
            }
            return .filmMovie(
                provider: record.provider,
                providerID: record.providerID,
                title: record.matchedTitle ?? unit.folderName,
                year: record.matchedYear,
                posterPath: nil,
                backdropPath: nil,
                overview: nil,
                isUserLocked: isUserLocked
            )
        }
    }

    static func compositeContext(for unit: TitleDetailDiscoveredUnit, anchor: AnchorContext) -> CompositeTitleContext {
        CompositeTitleContext(
            anchorTitles: anchor.allAnchorTitles.isEmpty ? [unit.anchorTitle] : anchor.allAnchorTitles,
            anchorYear: anchor.effectiveYear ?? unit.anchorYear,
            unitTitle: unit.folderName
        )
    }

    private static func totalDurationSeconds(of unit: TitleDetailDiscoveredUnit) -> Double {
        unit.files.reduce(0.0) { $0 + max($1.duration, 0) }
    }

    private static func stripAnchorPrefix(_ normalized: String, anchorTitles: [String]) -> String {
        let sorted = anchorTitles.map(ArtworkTitleMatcher.normalize).filter { !$0.isEmpty }.sorted { $0.count > $1.count }
        for anchor in sorted where normalized.hasPrefix(anchor) && normalized.count > anchor.count {
            return String(normalized.dropFirst(anchor.count))
        }
        return normalized
    }
}

private extension String {
    var nilIfEmpty: String? { isEmpty ? nil : self }
}
