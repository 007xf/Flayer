import AppKit
import Combine
import SwiftUI

/// Everything a snapshot of the detail page needs to show it settled, without a library, a poster store or a network: the local
/// reading, the TMDB state, the pictures (drawn in code) and a few view choices. Only the snapshot renderer sets one (through the
/// environment); with one present the model starts from it and starts no task.
struct TitleDetailFixture {
    var local: TitleDetailLocal
    var enrichment: TitleDetailEnrichment<TMDBTitleDetails>?
    var seasons: [Int: TMDBSeasonDetails] = [:]
    var backdrop: NSImage?
    var tmdbBackdrop: NSImage?
    var images: [TMDBDetailImage: NSImage] = [:]
    /// The frames of local files that stand in for stills (and the poster slot), by file.
    var frames: [URL: NSImage] = [:]
    var missing: Set<Int64> = []
    var selectedSeason: TitleDetailSeason.ID?
    var overviewExpanded = false
    /// No poster in the wall's store and none from TMDB (the no-art case).
    var hidesPoster = false
    /// The page is scrolled to its list: the sticky title and play button show in the top row.
    var scrolled = false
    /// Optional explicit scroll section ID (`"detail-cast"`, `"detail-info"`) used by drive detail snapshots when `scrolled` is true.
    var scrollTargetID: String? = nil
    /// A drive page: the drive sent no data for the clicked file.
    var driveNoData = false
    /// A drive page: the matched poster (else the generated one).
    var poster: NSImage?
    /// Snapshot drive lookup for Home detail rows; nil falls back to `home?.drives` and `RemoteDriveRegistry.live`.
    var drives: (any RemoteDriveResolving)? = nil
    /// Snapshot candidate movie search results for `剧场版` matching.
    var movieCandidates: [TMDBMovieCandidate] = []
    /// Snapshot TMDB movie details keyed by movie provider ID.
    var filmDetails: [String: TMDBTitleDetails] = [:]
    /// Snapshot local film posters keyed by `TitleDetailMemberFilm.id`.
    var filmLocalPosters: [String: NSImage] = [:]
    /// Snapshot selected film id when `.films` is selected.
    var selectedFilmKey: String? = nil
    /// Snapshot selected collection part id when `local.isCollection` is true.
    var selectedCollectionPartKey: String? = nil
    /// Snapshot TMDB title details for `.related(key:)` groups, keyed by unit key.
    var relatedDetails: [String: TMDBTitleDetails] = [:]
    /// Snapshot TMDB enrichment states for `.related(key:)` groups (e.g. `.loading` or `.unavailable`), keyed by unit key.
    var relatedEnrichments: [String: TitleDetailEnrichment<TMDBTitleDetails>] = [:]
    /// Snapshot TMDB season details for `.related(key:)` groups, keyed by unit key -> season number.
    var relatedSeasonData: [String: [Int: TMDBSeasonDetails]] = [:]
}

private struct TitleDetailFixtureKey: EnvironmentKey {
    static let defaultValue: TitleDetailFixture? = nil
}

extension EnvironmentValues {
    var titleDetailFixture: TitleDetailFixture? {
        get { self[TitleDetailFixtureKey.self] }
        set { self[TitleDetailFixtureKey.self] = newValue }
    }
}

/// Outcome of changing membership of a film inside a collection page (UI spec §7).
enum CollectionMembershipOutcome: Equatable, Sendable {
    /// The collection still has at least two owned parts (`tileKey` is its updated Home tile key).
    case updated(remainingCount: Int, tileKey: String)
    /// Fewer than two owned parts remain, so the collection dissolved (`remainingTileKey` is the surviving film tile key if any).
    case dissolved(remainingTileKey: String?)
}

/// The state of one title's page and the work that fills it. The local reading comes first (a provisional one is built from the wall's
/// own title at once, so that the first frame is complete), TMDB enrichment follows as a stream, and pictures arrive as they are decoded.
/// Local content never waits for TMDB.
@MainActor
final class TitleDetailModel: ObservableObject {
    /// The library title the page shows; nil on a drive page.
    private(set) var title: HomeTitle?
    /// The drive item the page shows (drive-browser spec 5); nil on a library page.
    let drive: DriveDetailBinding?
    private let home: FlayerHomeService?
    /// A file page can be embedded in a surface with stricter consent than Home.
    let ownerAllowsLookup: @MainActor () -> Bool
    private let fixture: TitleDetailFixture?
    private var driveObservation: AnyCancellable?
    private var driveWatchObservation: AnyCancellable?

    private var baseLocal: TitleDetailLocal
    @Published private(set) var local: TitleDetailLocal
    /// nil until the stream has said anything (the overview area is then empty rather than a skeleton that may not be needed).
    @Published private(set) var enrichment: TitleDetailEnrichment<TMDBTitleDetails>?
    private var ownerWroteMatchingOff = false
    @Published private(set) var seasonData: [Int: TMDBSeasonDetails] = [:]
    @Published private(set) var poster: NSImage?
    @Published private(set) var backdrop: NSImage?
    /// `backdrop` was made for the title and came from an online service (a drive's page); else it is a frame of the file.
    private var backdropIsOnline = false
    /// The online services may not be used, and what they gave is gone. `lostOnlinePicture` (a drive's page): there was a wide one.
    @Published private(set) var isOffline = false
    private(set) var lostOnlinePicture = false
    @Published private(set) var tmdbBackdrop: NSImage?
    @Published private(set) var graded: HomeBackdrop.Result?
    @Published private(set) var missing: Set<Int64> = []
    /// The stills and portraits of the TMDB payload, and the frames of files. Not `@Published`: see `TitleDetailPictures`.
    private(set) var images = TitleDetailPictures<TMDBDetailImage, NSImage>()
    private(set) var frames = TitleDetailPictures<URL, NSImage>()
    @Published var selectedSeason: TitleDetailSeason.ID?
    /// Drive page: the drive sent no data for the clicked file (the notice above the card).
    @Published private(set) var driveNoData = false
    /// Season numbers whose TMDB fetch has finished applying `seasonData` (and any eager still prefetch).
    @Published private(set) var completedSeasonLoads = Set<Int>()
    /// TMDB movie search candidates for this series (cached 7 days in `TitleDetailCache`, Decision 5).
    @Published private(set) var movieCandidates: [TMDBMovieCandidate] = []
    /// Full TMDB movie details keyed by TMDB movie ID (loaded on demand for matched/selected films, collection parts, or length fallback).
    @Published private(set) var filmDetails: [String: TMDBTitleDetails] = [:]
    /// TMDB movie detail enrichment state keyed by TMDB movie ID (for collection parts).
    @Published private(set) var filmEnrichments: [String: TitleDetailEnrichment<TMDBTitleDetails>] = [:]
    /// Owned parts of a film collection ordered by release date ascending (empty for non-collection pages, 070-decision §5).
    @Published private(set) var collectionParts: [TitleDetailCollection.Part] = []
    /// Currently selected part key on a film collection page, remembered while the page stays open.
    @Published var selectedCollectionPartKey: String?
    /// Per-film TMDB match results keyed by `TitleDetailMemberFilm.id`.
    @Published private(set) var filmMatches: [String: SeriesFilmMatcher.FilmMatchResult] = [:]
    /// Films sorted by release date, part number, then name (Decisions 5, 10).
    @Published private(set) var sortedFilms: [TitleDetailMemberFilm] = []
    /// Currently selected film in `剧场版`, remembered while the page stays open (Decision 11).
    @Published var selectedFilmKey: String?
    /// Decoded local artwork posters for hand-matched Home member films, keyed by `TitleDetailMemberFilm.id`.
    @Published private(set) var filmLocalPosters: [String: NSImage] = [:]
    /// Full TMDB TV details keyed by TMDB TV ID for short web-series film units shown in `剧场版` (D2.5).
    @Published private(set) var filmTVDetails: [String: TMDBTitleDetails] = [:]
    /// Related-series TMDB details keyed by unit key (loaded lazily when `.related(key:)` is selected, D2.5, UI spec §1).
    @Published private(set) var relatedDetails: [String: TMDBTitleDetails] = [:]
    /// Related-series TMDB enrichment states keyed by unit key (loading / ready / unavailable).
    @Published private(set) var relatedEnrichments: [String: TitleDetailEnrichment<TMDBTitleDetails>] = [:]
    /// Related-series TMDB season details keyed by unit key -> season number (loaded lazily when `.related(key:)` is selected).
    @Published private(set) var relatedSeasonData: [String: [Int: TMDBSeasonDetails]] = [:]
    /// Decoded local poster files for `.related(key:)` groups, keyed by unit key.
    @Published private(set) var relatedLocalPosters: [String: NSImage] = [:]
    /// Segment briefly pulsed with an accent outline after a row is moved via `归为` (UI spec: 1.4 s).
    @Published private(set) var pulsingSegment: TitleDetailSeason.ID?
    /// File id fading out just before leaving its current group via `归为` (UI spec: 200 ms).
    @Published private(set) var fadingRowID: Int64?

    private struct DriveLookupKey: Equatable {
        var query: DriveLookupQuery?
        var season: Int?
        var isSeries: Bool
    }

    private struct SpecialFileMatchKey: Equatable {
        var id: Int64
        var episode: Int?
        var episodeEnd: Int?
        var fractionalEpisode: String?
        var specialTag: String?
        var episodeTitle: String?
        var duration: Double
        var manualTMDBRef: String?
    }

    private struct SpecialMatchCacheKey: Equatable {
        var files: [SpecialFileMatchKey]
        var season: TMDBSeasonDetails
        var expectedSeasonCount: Int?
        var seriesTitles: [String]
        var medianEpisodeSeconds: Double?
    }

    private var children: [Task<Void, Never>] = []
    private var missingTask: Task<Void, Never>?
    /// In-flight lazy duration-0 repair task for local files with a resume position; exposed for tests (070-decision §6).
    private(set) var localDurationRepairTask: Task<Void, Never>?
    /// In-flight bounded duration probe task; exposed for tests to await without polling sleeps.
    private(set) var durationProbeTask: Task<Void, Never>?
    /// In-flight season load tasks; exposed for tests to await without polling sleeps.
    private(set) var seasonLoadTasks: [Int: Task<Void, Never>] = [:]
    /// In-flight series movie search task; exposed for tests to await without polling sleeps.
    private(set) var movieCandidatesTask: Task<Void, Never>?
    /// In-flight movie detail fetch tasks; exposed for tests to await without polling sleeps.
    private(set) var movieDetailTasks: [String: Task<Void, Never>] = [:]
    /// In-flight Tier 4 composite subfolder unit search task; exposed for tests to await without polling sleeps.
    private(set) var unitResolutionTask: Task<Void, Never>?
    /// In-flight related-series detail/season load tasks, keyed by unit key.
    private(set) var relatedDetailTasks: [String: Task<Void, Never>] = [:]
    private(set) var relatedSeasonTasks: [String: [Int: Task<Void, Never>]] = [:]
    private var pulseTask: Task<Void, Never>?
    private var runGeneration = 0
    private var localReloadGeneration = 0
    /// In-flight Home local reload task (DB-only first, then folder discovery); exposed for tests to await discovery completion.
    private(set) var localReloadTask: Task<Void, Never>?
    private var requestedSeasons = Set<Int>()
    private var requestedImages = Set<TMDBDetailImage>()
    private var requestedFrames = Set<URL>()
    /// What is being fetched for a chosen work at this moment, from the call that asks for it to its end, however it ends. The number tells
    /// a fetch that was started again from the one before it.
    private let fetching = TitleDetailPictures<Fetch, Int>()
    private var fetchCount = 0

    private enum Fetch: Hashable {
        case image(TMDBDetailImage), frame(URL), filmPoster(String), relatedPoster(String)
        /// The details that name the pictures, and what comes before them for a film without a match: the page's own, and the search.
        case movie(String), tvFilm(String), related(String), title, movieSearch
    }
    private var requestedMovieCandidates = false
    private var movieCandidatesSettled = false
    private var requestedMovieDetails = Set<String>()
    private var requestedTVFilmDetails = Set<String>()
    /// Movie IDs whose detail fetch has reached a terminal state (fresh, stale, unavailable, or none).
    private var settledMovieDetails = Set<String>()
    private var requestedFilmPosterFiles = Set<String>()
    private var requestedRelatedPosterFiles = Set<String>()
    private var requestedRelatedDetails = Set<String>()
    private var requestedRelatedSeasons: [String: Set<Int>] = [:]
    private var onlineUnitResolutions: [String: SeriesUnitResolution] = [:]
    private var onlineUnitSuggestedCandidates: [String: [ArtworkSearchCandidate]] = [:]
    private var requestedOnlineUnitKeys = Set<String>()
    private var unitResolutionBudget = UnitResolutionBudget()
    private var loadedAnchorBangumiRelations: [BangumiRelatedSubject]? = nil
    /// Cached off-main unit offline state read once per page load and refreshed after hand matches / online unit results (S6).
    private var cachedUnitOfflineState = FlayerTitleDetailService.UnitOfflineState()
    private var unitOfflineStateLoaded = false
    private var persistedKnownUnitRoles: [String: String] = [:]
    private var requestedDurationProbePaths = Set<String>()
    private var attemptedDurationRepairPaths = Set<String>()
    private var probedDurations: [String: Double] = [:]
    /// Optional refusal callback wired by views to surface the existing "无法更新观看状态" OSD on failed marks.
    var onMarkRefused: (() -> Void)?
    /// True once the user explicitly selected a film row (until then, defaultFilmKey re-evaluates after sort updates).
    /// Preserved across `run()` restarts for the same `title.key` (e.g. poster decisions or preference toggles).
    private var userSelectedFilm = false
    /// The film ID explicitly selected by the user; restored if a `run()` restart briefly passes through a DB-only phase
    /// before folder discovery finishes.
    private var userSelectedFilmKey: String?
    /// True once the user explicitly selected a part on a collection page.
    private var userSelectedCollectionPart = false
    /// The collection part ID explicitly selected by the user while the page stays open.
    private var userSelectedCollectionPartKey: String?
    /// Last `title.key` that ran on this model, so `userSelectedFilm` only resets when a different title is loaded.
    private var lastRunTitleKey: String?
    private static let maximumDurationProbes = 8
    private var cachedSpecialMatches: (key: SpecialMatchCacheKey, result: [Int64: TMDBEpisodeDetails])?
    private(set) var specialMatchComputations = 0
    private var driveRowPictures: [Int64: DriveTilePicture] = [:]
    private var driveRunStarted = false
    private var driveLookupKey: DriveLookupKey?
    private var driveLookupTask: Task<Void, Never>?
    private var driveLookupImageTasks: [Task<Void, Never>] = []
    /// In-flight drive series unit discovery task; exposed for tests to await without polling sleeps (S3).
    private(set) var driveUnitDiscoveryTask: Task<Void, Never>?
    /// In-flight local-store watch-state refresh for discovered drive files; exposed for tests (S2).
    private(set) var driveWatchRefreshTask: Task<Void, Never>?
    private var driveAnchorProvider: String?
    private var driveAnchorProviderID: String?
    private var driveDiscoveredUnits: [TitleDetailDiscoveredUnit] = []
    private var driveDiscoveredExtraEpisodes: [TitleDetailFile] = []
    /// A drive predecessor's split season folders found by the page's unit discovery (`K#sN` related groups, 070 decision 1).
    private var driveDiscoveredSplitUnits: [DriveDetailSplitSeasonUnit] = []
    private var driveDiscoveredWatchPaths: [Int64: String] = [:]
    private var gradedSource: NSImage?

    var tmdb: TMDBTitleDetails? {
        if case .ready(let details, _)? = enrichment { return details }
        return nil
    }

    var isFixture: Bool { fixture != nil }
    var drives: any RemoteDriveResolving { fixture?.drives ?? home?.drives ?? RemoteDriveRegistry.live }
    var requestedSeasonNumbers: Set<Int> { requestedSeasons }
    var requestedImageEntries: Set<TMDBDetailImage> { requestedImages }

    /// The film currently selected when `剧场版` is active (or default film).
    var selectedFilm: TitleDetailMemberFilm? {
        if let key = selectedFilmKey, let hit = sortedFilms.first(where: { $0.id == key }) { return hit }
        return sortedFilms.first
    }

    /// TMDB match for `selectedFilm`, if identified.
    var selectedFilmMatch: SeriesFilmMatcher.FilmMatchResult? {
        selectedFilm.flatMap { filmMatches[$0.id] }
    }

    /// Full TMDB details for `selectedFilm`, if loaded (movie details or web-series TV details).
    var selectedFilmDetails: TMDBTitleDetails? {
        guard let film = selectedFilm else { return nil }
        return details(for: film)
    }

    /// Full TMDB details for `film`, supporting both movie matches and short web-series TV entries (D2.5).
    func details(for film: TitleDetailMemberFilm) -> TMDBTitleDetails? {
        if let match = filmMatches[film.id] {
            return filmDetails[match.tmdbMovieID] ?? match.details
        }
        if let tvID = film.lockedTMDBTVSeriesID {
            return filmTVDetails[tvID]
        }
        return nil
    }

    /// True when this detail page shows a TMDB film collection (070-decision §5, UI spec §7).
    var isCollection: Bool { local.isCollection }
    /// TMDB collection ID when `isCollection` is true.
    var collectionID: String? { local.collectionID }
    /// Localized collection name when `isCollection` is true.
    var collectionName: String? { local.collectionName }
    /// Part picker options ordered by release date ascending (disambiguating duplicate titles with year).
    var collectionPartOptions: [TitleDetailCollection.PartOption] {
        TitleDetailCollection.partOptions(parts: collectionParts)
    }
    /// The currently selected part on a film collection page.
    var selectedCollectionPart: TitleDetailCollection.Part? {
        guard local.isCollection else { return nil }
        if let key = selectedCollectionPartKey, let hit = collectionParts.first(where: { $0.id == key }) { return hit }
        return collectionParts.first
    }
    /// Loaded TMDB movie details for `selectedCollectionPart`.
    var selectedCollectionPartDetails: TMDBTitleDetails? {
        guard let movieID = selectedCollectionPart?.tmdbMovieID else { return nil }
        return filmDetails[movieID]
    }
    /// TMDB enrichment state for `selectedCollectionPart`.
    var selectedCollectionPartEnrichment: TitleDetailEnrichment<TMDBTitleDetails>? {
        guard let movieID = selectedCollectionPart?.tmdbMovieID else { return nil }
        return filmEnrichments[movieID] ?? filmDetails[movieID].map { .ready($0, freshness: .fresh) }
    }
    /// Single-film `TitleDetailLocal` projection of `selectedCollectionPart` for reusing film header, cast, and details views.
    var selectedCollectionPartLocal: TitleDetailLocal? {
        guard let part = selectedCollectionPart else { return nil }
        return TitleDetailCollection.selectedPartLocal(from: local, part: part)
    }
    /// File rows for `selectedCollectionPart` (two copies of one part yield two `TitleDetailFiles.Row`s).
    func selectedCollectionPartFileRows(
        drives: (any RemoteDriveResolving)? = nil
    ) -> [TitleDetailFiles.Row] {
        guard let partLocal = selectedCollectionPartLocal else { return [] }
        return TitleDetailFiles.rows(
            local: partLocal,
            tmdb: selectedCollectionPartDetails,
            missing: missing,
            drives: drives ?? self.drives
        )
    }
    /// Eyebrow for `selectedCollectionPart`: `合集 · <collection name> · <year> · <runtime>`.
    var selectedCollectionPartEyebrow: String? {
        guard let part = selectedCollectionPart else { return nil }
        return TitleDetailCollection.eyebrow(collectionName: local.collectionName, part: part, details: selectedCollectionPartDetails)
    }
    /// Summary line under the `电影` heading for `selectedCollectionPart`.
    var selectedCollectionPartSummary: String? {
        guard let part = selectedCollectionPart else { return nil }
        return TitleDetailCollection.summary(part: part)
    }
    /// Poster for `selectedCollectionPart`: part's local/cached/user poster first, then TMDB movie poster, then tile poster for display part.
    var selectedCollectionPartPoster: NSImage? {
        guard let part = selectedCollectionPart else { return nil }
        if let localPoster = filmLocalPosters[part.id] { return localPoster }
        if let poster = selectedCollectionPartDetails?.poster, let img = images[poster] { return img }
        if part.id == title?.key { return poster }
        return nil
    }
    /// Backdrop for `selectedCollectionPart`: TMDB backdrop, else extracted local frame.
    var selectedCollectionPartBackdrop: NSImage? {
        guard let part = selectedCollectionPart else { return nil }
        if let bd = selectedCollectionPartDetails?.backdrop, let img = images[bd] { return img }
        if let frame = part.playbackFile.frameThumbnailFile.flatMap({ frames[$0] }) { return frame }
        return nil
    }
    /// Card fade transition key for the selected collection part (`"part:<key>"`, UI spec §7).
    var selectedCollectionPartTransitionKey: String? {
        selectedCollectionPart.map { "part:\($0.id)" }
    }

    /// Active sharp backdrop shown on the right side of the header card: the selected collection part's backdrop on
    /// a collection page, the selected film's backdrop while `剧场版` is selected, the related series' backdrop while
    /// `.related` is selected, else the title's backdrop.
    var activeSharpBackdrop: NSImage? {
        if local.isCollection, let part = selectedCollectionPart {
            if let bd = selectedCollectionPartDetails?.backdrop.flatMap({ images[$0] }) {
                return bd
            }
            if let frame = part.playbackFile.frameThumbnailFile.flatMap({ frames[$0] }) {
                return frame
            }
            return part.id == title?.key ? (tmdbBackdrop ?? backdrop) : nil
        }
        if selectedSeason == .films, let film = selectedFilm {
            if let filmBackdrop = (selectedFilmDetails?.backdrop ?? selectedFilmMatch?.candidate?.backdrop).flatMap({ images[$0] }) {
                return filmBackdrop
            }
            if let frame = film.file.frameThumbnailFile.flatMap({ frames[$0] }) {
                return frame
            }
            return tmdbBackdrop ?? backdrop
        }
        if case .related(let key)? = selectedSeason {
            if let relBackdrop = relatedDetails[key]?.backdrop.flatMap({ images[$0] }) {
                return relBackdrop
            }
            if let relPoster = relatedDetails[key]?.poster.flatMap({ images[$0] }) ?? relatedLocalPosters[key] {
                return relPoster
            }
            return tmdbBackdrop ?? backdrop
        }
        return tmdbBackdrop ?? backdrop
    }

    /// Whether a picture of the page is only a frame of a file (`backdrop` is one unless it came from an online service), and not one that was made for the title.
    func isFrame(_ image: NSImage?) -> Bool {
        guard let image else { return false }
        return image === backdrop && !backdropIsOnline || frames.held.contains { $0 === image }
    }

    /// Counts from this call on, not from when the task begins: between the two the page is drawn once.
    private func begin(_ fetch: Fetch) -> Int {
        fetchCount += 1
        fetching[fetch] = fetchCount
        return fetchCount
    }

    private func end(_ fetch: Fetch, _ number: Int) {
        if fetching[fetch] == number { fetching[fetch] = nil }
    }

    private func isFetching(_ image: TMDBDetailImage?) -> Bool { image.map { fetching[.image($0)] != nil } ?? false }

    /// The pictures the window's ground may show for what is chosen on the page. They are only ever its own: a picture of the series shown
    /// under the name of a related one would be kept as that one's, and its real picture then never replaces it.
    struct GroundPictures {
        /// The chosen film, related series or part; nil: the title itself.
        var chosen: String?
        var still: NSImage?
        var poster: NSImage?
        /// One of them, or the details that may name one, is being fetched. A picture that is only named, that could not be had or that may
        /// not be asked for does not count.
        var mayCome = false

        var isEmpty: Bool { still == nil && poster == nil }
    }

    var groundPictures: GroundPictures {
        func image(_ ref: TMDBDetailImage?) -> NSImage? { ref.flatMap { images[$0] } }
        if let part = selectedCollectionPart, part.id != title?.key {
            let details = selectedCollectionPartDetails
            return GroundPictures(chosen: part.id, still: selectedCollectionPartBackdrop, poster: selectedCollectionPartPoster,
                                  mayCome: fixture != nil ? enrichment == .loading
                                      : part.tmdbMovieID.map { fetching[.movie($0)] != nil } ?? false || isFetching(details?.backdrop) || isFetching(details?.poster)
                                          || fetching[.filmPoster(part.id)] != nil || part.playbackFile.frameThumbnailFile.map { fetching[.frame($0)] != nil } ?? false)
        }
        if selectedSeason == .films, let film = selectedFilm {
            let details = selectedFilmDetails, match = selectedFilmMatch
            let still = image(details?.backdrop ?? match?.candidate?.backdrop) ?? film.file.frameThumbnailFile.flatMap { frames[$0] }
            return GroundPictures(chosen: film.id, still: still, poster: filmPosterImage(for: film),
                                  mayCome: fixture != nil ? enrichment == .loading
                                      : isFetchingDetails(of: film, match) || isFetching(details?.backdrop) || isFetching(details?.poster)
                                          || isFetching(match?.candidate?.backdrop) || isFetching(match?.candidate?.poster) || fetching[.filmPoster(film.id)] != nil
                                          || film.file.frameThumbnailFile.map { fetching[.frame($0)] != nil } ?? false)
        }
        if case .related(let key)? = selectedSeason {
            let details = relatedDetails[key]
            return GroundPictures(chosen: key, still: image(details?.backdrop), poster: image(details?.poster) ?? relatedLocalPosters[key],
                                  mayCome: fixture != nil ? relatedEnrichments[key] == .loading
                                      : fetching[.related(key)] != nil || fetching[.relatedPoster(key)] != nil || isFetching(details?.backdrop) || isFetching(details?.poster))
        }
        return GroundPictures(still: selectedCollectionPartBackdrop ?? tmdbBackdrop ?? backdrop, poster: poster)
    }

    /// The film's own details; for one without a match, what may still find it one.
    private func isFetchingDetails(of film: TitleDetailMemberFilm, _ match: SeriesFilmMatcher.FilmMatchResult?) -> Bool {
        if let match { return fetching[.movie(match.tmdbMovieID)] != nil }
        if let tvID = film.lockedTMDBTVSeriesID { return fetching[.tvFilm(tvID)] != nil }
        return fetching[.title] != nil || fetching[.movieSearch] != nil
    }

    /// Best poster image available for `film` (TMDB movie/TV poster, candidate poster, or local cached poster).
    func filmPosterImage(for film: TitleDetailMemberFilm) -> NSImage? {
        if let match = filmMatches[film.id] {
            if let poster = filmDetails[match.tmdbMovieID]?.poster, let image = images[poster] { return image }
            if let poster = match.candidate?.poster, let image = images[poster] { return image }
        }
        if let tvID = film.lockedTMDBTVSeriesID, let poster = filmTVDetails[tvID]?.poster, let image = images[poster] {
            return image
        }
        return filmLocalPosters[film.id]
    }

    /// Display title for a member film: matched TMDB movie/TV title, else user-locked matched title, else
    /// unit folder name (for folder film units, UI spec §3), else parsed fallback (`剧场版 Ⅰ · 起源`), never raw stem.
    func displayTitle(for film: TitleDetailMemberFilm) -> String {
        if let match = filmMatches[film.id] {
            if let title = filmDetails[match.tmdbMovieID]?.title?.trimmingCharacters(in: .whitespacesAndNewlines), !title.isEmpty {
                return title
            }
            if let title = match.candidate?.title.trimmingCharacters(in: .whitespacesAndNewlines), !title.isEmpty {
                return title
            }
        }
        if let tvID = film.lockedTMDBTVSeriesID,
           let title = filmTVDetails[tvID]?.title?.trimmingCharacters(in: .whitespacesAndNewlines), !title.isEmpty {
            return title
        }
        if let matched = film.matchedTitle?.trimmingCharacters(in: .whitespacesAndNewlines), !matched.isEmpty {
            return matched
        }
        if let folder = film.unitFolderName?.trimmingCharacters(in: .whitespacesAndNewlines), !folder.isEmpty {
            return folder
        }
        return film.descriptor.fallbackTitle(prefix: TitleDetailText.film)
    }

    /// Median regular-episode length in seconds, combining local episode durations with TMDB's episode runtime.
    var medianEpisodeSeconds: Double? {
        SeriesFilmMatcher.medianEpisodeDuration(files: baseLocal.files, tmdbRuntimeMinutes: tmdb?.runtimeMinutes)
    }

    init(title: HomeTitle, home: FlayerHomeService?, fixture: TitleDetailFixture? = nil,
         ownerAllowsLookup: @escaping @MainActor () -> Bool = { true }) {
        self.ownerAllowsLookup = ownerAllowsLookup
        self.title = title
        self.drive = nil
        self.home = home
        self.fixture = fixture
        if let fixture {
            baseLocal = fixture.local
            local = fixture.local
            enrichment = fixture.enrichment
            seasonData = fixture.seasons
            backdrop = fixture.backdrop
            tmdbBackdrop = fixture.tmdbBackdrop
            images = TitleDetailPictures(fixture.images)
            frames = TitleDetailPictures(fixture.frames)
            missing = fixture.missing
            movieCandidates = fixture.movieCandidates
            filmDetails = fixture.filmDetails
            filmLocalPosters = fixture.filmLocalPosters
            relatedDetails = fixture.relatedDetails
            relatedEnrichments = fixture.relatedEnrichments
            relatedSeasonData = fixture.relatedSeasonData
            selectedSeason = fixture.selectedSeason ?? TitleDetailEpisodes.initialSeason(fixture.local)
            selectedFilmKey = fixture.selectedFilmKey ?? TitleDetailEpisodes.defaultFilmKey(
                in: fixture.local.films,
                initialFilmKey: fixture.local.initialFilmKey
            )
            userSelectedFilm = fixture.selectedFilmKey != nil
            userSelectedFilmKey = fixture.selectedFilmKey
            userSelectedCollectionPart = fixture.selectedCollectionPartKey != nil
            userSelectedCollectionPartKey = fixture.selectedCollectionPartKey
            selectedCollectionPartKey = fixture.selectedCollectionPartKey
            lastRunTitleKey = title.key
            if !fixture.hidesPoster { poster = fixture.poster ?? home?.posters.cachedUpdate(for: title, pixelWidth: FlayerMetrics.posterPixelWidth)?.image }
            recomputeFixtureFilms()
            if let source = activeBackdropGroundSource {
                graded = HomeBackdrop.prepare(from: source)
                gradedSource = source
            }
        } else {
            let initial = Self.provisional(title)
            baseLocal = initial
            local = initial
            sortedFilms = initial.isCollection ? [] : initial.films
            let initialParts = TitleDetailCollection.parts(from: initial)
            collectionParts = initialParts
            selectedCollectionPartKey = TitleDetailCollection.defaultPartKey(in: initialParts, initialKey: initial.initialFilmKey)
            selectedSeason = TitleDetailEpisodes.initialSeason(initial)
            selectedFilmKey = TitleDetailEpisodes.defaultFilmKey(in: initial.films, initialFilmKey: initial.initialFilmKey)
            lastRunTitleKey = title.key
            poster = home?.posters.cachedUpdate(for: title, pixelWidth: FlayerMetrics.posterPixelWidth)?.image
            if let poster, let cached = HomeBackdrop.cachedResult(for: poster) { graded = cached; gradedSource = poster }
        }
    }

    /// The page of a drive item. A fixture (snapshots only) fills it settled and starts no task.
    init(drive: DriveDetailBinding, fixture: TitleDetailFixture? = nil) {
        ownerAllowsLookup = { true }
        title = nil
        self.drive = drive
        home = nil
        self.fixture = fixture
        if let fixture {
            baseLocal = fixture.local
            local = fixture.local
            enrichment = fixture.enrichment
            seasonData = fixture.seasons
            backdrop = fixture.backdrop
            tmdbBackdrop = fixture.tmdbBackdrop
            images = TitleDetailPictures(fixture.images)
            frames = TitleDetailPictures(fixture.frames)
            missing = fixture.missing
            driveNoData = fixture.driveNoData
            movieCandidates = fixture.movieCandidates
            filmDetails = fixture.filmDetails
            filmLocalPosters = fixture.filmLocalPosters
            relatedDetails = fixture.relatedDetails
            relatedEnrichments = fixture.relatedEnrichments
            relatedSeasonData = fixture.relatedSeasonData
            selectedSeason = fixture.selectedSeason ?? TitleDetailEpisodes.initialSeason(fixture.local)
            selectedFilmKey = fixture.selectedFilmKey ?? TitleDetailEpisodes.defaultFilmKey(
                in: fixture.local.films,
                initialFilmKey: fixture.local.initialFilmKey
            )
            userSelectedFilm = fixture.selectedFilmKey != nil
            userSelectedFilmKey = fixture.selectedFilmKey
            if !fixture.hidesPoster { poster = fixture.poster ?? drive.generatedPoster }
            recomputeFixtureFilms()
            if let source = activeBackdropGroundSource ?? fixture.tmdbBackdrop ?? fixture.backdrop ?? poster {
                graded = HomeBackdrop.prepare(from: source)
                gradedSource = source
            }
        } else {
            baseLocal = drive.local
            local = drive.local
            selectedSeason = TitleDetailEpisodes.initialSeason(drive.local)
            poster = drive.generatedPoster
            driveObservation = drive.$local.dropFirst().sink { [weak self] next in self?.driveLocalChanged(next) }
            driveWatchObservation = drive.$watchRefreshRevision.dropFirst().sink { [weak self] _ in
                self?.scheduleDriveDiscoveredWatchRefresh()
            }
        }
    }

    /// A reading built from the wall's own title: the files it knows, with no technical facts. It is replaced by the real one.
    static func provisional(_ title: HomeTitle) -> TitleDetailLocal {
        let files = title.items.map { item in
            let parsed = MediaTitleParser.parse(url: item.url)
            let isSpecial = item.season == 0 || (item.season == nil && parsed.kind == .special)
            return TitleDetailFile(id: item.id, url: item.url, title: item.title, season: item.season, episode: item.episode,
                                   episodeTitle: parsed.episodeTitle, isSpecial: isSpecial,
                                   fractionalEpisode: isSpecial && item.episode == nil ? parsed.fractionalEpisode : nil,
                                   specialTag: isSpecial ? parsed.specialTag : nil, duration: item.duration,
                                   resumePosition: item.resumePosition, watched: item.watched, lastPlayed: item.lastPlayed)
        }
        let seriesTitles = [title.displayTitle].filter { !$0.isEmpty }
        let films: [TitleDetailMemberFilm] = (title.kind == .series || title.isCollection) ? title.memberFilms.compactMap { member in
            let filmFiles = member.title.items.map { item in
                TitleDetailFile(id: item.id, url: item.url, title: item.title, duration: item.duration,
                                resumePosition: item.resumePosition, watched: item.watched, lastPlayed: item.lastPlayed)
            }
            guard let primary = filmFiles.first(where: { $0.id == member.title.resumeItem.id }) ?? filmFiles.first else { return nil }
            let note: TitleDetailPlacementNote? = member.isManual ? .manual : nil
            let descriptor = title.isCollection
                ? SeriesFilmRules.ParsedFilmDescriptor(partNumber: nil, subtitle: nil)
                : SeriesFilmRules.parseFilmDescriptor(from: primary.url, seriesTitles: seriesTitles)
            let matchedTitle = member.matchedTitle ?? (title.isCollection || descriptor.isEmpty ? member.title.displayTitle : nil)
            return TitleDetailMemberFilm(
                id: member.title.key,
                homeKey: member.title.key,
                memberKeys: member.title.memberKeys,
                file: primary,
                files: filmFiles,
                lockedTMDBMovieID: member.tmdbMovieID,
                isUserLocked: member.title.isUserLocked,
                matchedTitle: matchedTitle,
                matchedYear: member.matchedYear ?? member.title.year,
                placementNote: note,
                descriptor: descriptor,
                releaseDate: member.releaseDate
            )
        } : []
        let provisionalKind: TitleDetailKind = {
            if HomeModelBuilder.isNetworkKey(title.key) { return .other }
            return title.kind == .series ? .series : .film
        }()
        return TitleDetailLocal(titleKey: title.key, displayTitle: title.displayTitle, year: title.year,
                                kind: provisionalKind, files: files, preferredFileID: title.resumeItem.id,
                                films: films, initialFilmKey: title.resumesMemberFilmKey,
                                isUserLocked: title.isUserLocked,
                                isCollection: title.isCollection,
                                collectionID: title.collectionID,
                                collectionName: title.collectionName,
                                fileExists: { _ in true })
    }

    private func recomputeFixtureFilms() {
        if local.isCollection {
            filmMatches = [:]
            sortedFilms = []
            let parts = TitleDetailCollection.parts(from: local, movieDetails: filmDetails)
            collectionParts = parts
            if let pinned = userSelectedCollectionPartKey, parts.contains(where: { $0.id == pinned }) {
                selectedCollectionPartKey = pinned
            } else if !userSelectedCollectionPart || selectedCollectionPartKey == nil || !parts.contains(where: { $0.id == selectedCollectionPartKey }) {
                selectedCollectionPartKey = TitleDetailCollection.defaultPartKey(in: parts, initialKey: local.initialFilmKey)
            }
            return
        }
        collectionParts = []
        selectedCollectionPartKey = nil
        let allowsDriveFixtureFilms = local.isDrive && (!local.films.isEmpty || !local.relatedSeries.isEmpty)
        guard (!local.isDrive || allowsDriveFixtureFilms), local.kind == .series else {
            filmMatches = [:]
            sortedFilms = []
            return
        }
        let seriesTitles = ([local.displayTitle, tmdb?.title, tmdb?.originalTitle].compactMap { $0 }).filter { !$0.isEmpty }
        let matches = SeriesFilmMatcher.matchFilms(
            films: local.films,
            candidates: movieCandidates,
            candidateDetails: filmDetails,
            seriesTitles: seriesTitles,
            medianEpisodeSeconds: medianEpisodeSeconds
        )
        filmMatches = matches
        sortedFilms = SeriesFilmMatcher.sortFilms(local.films, matches: matches, movieDetails: filmDetails) { film, match in
            if let match {
                if let t = filmDetails[match.tmdbMovieID]?.title, !t.isEmpty { return t }
                if let t = match.candidate?.title, !t.isEmpty { return t }
            }
            if let tvID = film.lockedTMDBTVSeriesID, let t = filmTVDetails[tvID]?.title, !t.isEmpty { return t }
            if let t = film.matchedTitle, !t.isEmpty { return t }
            if let folder = film.unitFolderName, !folder.isEmpty { return folder }
            return film.descriptor.fallbackTitle(prefix: TitleDetailText.film)
        }
        if selectedFilmKey == nil || !sortedFilms.contains(where: { $0.id == selectedFilmKey }) {
            selectedFilmKey = TitleDetailEpisodes.defaultFilmKey(in: sortedFilms, initialFilmKey: local.initialFilmKey)
        }
    }

    /// Both ends of each asynchronous online operation use the same live check. This is not a
    /// privacy settings snapshot: a response may return before SwiftUI has restarted the page.
    private func mayLoadOnline(_ generation: Int) -> Bool {
        guard !Task.isCancelled, runGeneration == generation else { return false }
        guard ownerAllowsLookup() else {
            if enrichment != .some(.none(.matchingOff)) {
                ownerWroteMatchingOff = true
                enrichment = .none(.matchingOff)
            }
            // Without a title stream its .none answer cannot settle the specials check.
            if fixture == nil, let title, !HomeModelBuilder.isNetworkKey(title.key), !title.isCollection,
               !completedSeasonLoads.contains(0) {
                completedSeasonLoads.insert(0)
            }
            return false
        }
        return true
    }

    // MARK: Loading

    /// Keep local frames/posters and the file list; do not keep showing an old online detail.
    private func forgetOnlineDetails() {
        seasonData = [:]
        movieCandidates = []
        filmDetails = [:]
        filmTVDetails = [:]
        relatedDetails = [:]
        relatedEnrichments = [:]
        relatedSeasonData = [:]
        images.removeAll()
        tmdbBackdrop = nil
        if activeBackdropGroundSource == nil { gradedSource = nil; graded = nil } else { regrade() }
    }

    /// Reads the local details, then follows TMDB. Cancelled (and restarted) when the title, the interface language or the matching and
    /// history preferences change.
    func run() async {
        if let drive { await runDrive(drive); return }
        guard fixture == nil, let home, let title = self.title else { return }
        stop()
        runGeneration &+= 1
        let generation = runGeneration
        localReloadGeneration &+= 1
        let reloadSeq = localReloadGeneration
        requestedSeasons = []
        requestedImages = []
        requestedFrames = []
        requestedMovieCandidates = false
        movieCandidatesSettled = false
        requestedMovieDetails = []
        requestedTVFilmDetails = []
        settledMovieDetails = []
        filmEnrichments = [:]
        requestedFilmPosterFiles = []
        requestedRelatedPosterFiles = []
        requestedRelatedDetails = []
        requestedRelatedSeasons = [:]
        onlineUnitResolutions = [:]
        onlineUnitSuggestedCandidates = [:]
        requestedOnlineUnitKeys = []
        unitResolutionBudget = UnitResolutionBudget()
        loadedAnchorBangumiRelations = nil
        cachedUnitOfflineState = FlayerTitleDetailService.UnitOfflineState()
        unitOfflineStateLoaded = false
        persistedKnownUnitRoles = [:]
        requestedDurationProbePaths = []
        attemptedDurationRepairPaths = []
        probedDurations = [:]
        if lastRunTitleKey != title.key {
            userSelectedFilm = false
            userSelectedFilmKey = nil
            userSelectedCollectionPart = false
            userSelectedCollectionPartKey = nil
            lastRunTitleKey = title.key
        }
        completedSeasonLoads = []
        let service = home.titleDetail
        let isAllowed = mayLoadOnline(generation), isOffline = !isAllowed || !service.allowsStillLookup
        if self.isOffline != isOffline { self.isOffline = isOffline }
        if isOffline { forgetOnlineDetails() }
        if isAllowed {
            // A page-owned denial is not a settled answer for this newly allowed load. A denial
            // from the shared service (including Home's) retains its original loading order.
            if ownerWroteMatchingOff {
                ownerWroteMatchingOff = false
                if enrichment == .some(.none(.matchingOff)) { enrichment = nil }
            }
            children.append(Task { [weak self] in
                guard self?.mayLoadOnline(generation) == true else { return }
                for await update in home.posters.updates(for: title, pixelWidth: FlayerMetrics.posterPixelWidth) {
                    guard let self, self.mayLoadOnline(generation) else { break }
                    self.setPoster(update.image)
                }
            })
        }
        var tmdbTask: Task<Void, Never>?
        var localPosterRead = false
        for await detail in service.localDetailsUpdates(for: title, allowsAutoSplit: ownerAllowsLookup) {
            guard !Task.isCancelled, runGeneration == generation, detail.titleKey == title.key else { return }
            // A row action that reloaded the list in the meantime owns the rows; the online details and the backdrop still start here.
            if localReloadGeneration == reloadSeq { await applyHomeLocal(detail) }
            // localDetailsUpdates also finds a cold stored poster without starting the artwork resolver.
            if !ownerAllowsLookup(), poster == nil, !localPosterRead,
               let file = detail.posterFile, file.isFileURL {
                localPosterRead = true
                if let image = await home.posters.image(at: file, pixelWidth: FlayerMetrics.posterPixelWidth),
                   !Task.isCancelled, runGeneration == generation { setPoster(image) }
            }
            if tmdbTask == nil {
                if !title.isCollection {
                    children.append(Task { [weak self] in
                        let image = await service.localBackdrop(for: detail)
                        guard !Task.isCancelled, let self, self.runGeneration == generation else { return }
                        self.setBackdrop(image)
                    })
                }
                if mayLoadOnline(generation), !HomeModelBuilder.isNetworkKey(title.key) && !title.isCollection {
                    let number = begin(.title)
                    let task = Task { [weak self] in
                        defer { self?.end(.title, number) }
                        guard self?.mayLoadOnline(generation) == true else { return }
                        for await state in service.titleDetails(for: title) {
                            guard let self, self.mayLoadOnline(generation), self.title?.key == title.key else { break }
                            self.ownerWroteMatchingOff = false
                            self.enrichment = state
                            switch state {
                            case .ready(let details, _):
                                if !details.seasons.isEmpty,
                                   !details.seasons.contains(where: { $0.seasonNumber == 0 }) {
                                    self.completedSeasonLoads.insert(0)
                                }
                                self.recomputeSeriesFilmsAndLengthRules()
                                self.requestSeasonForSelection()
                                self.loadArt(details)
                            case .unavailable, .none:
                                self.completedSeasonLoads.insert(0)
                                self.recomputeSeriesFilmsAndLengthRules()
                            case .loading:
                                break
                            }
                        }
                    }
                    tmdbTask = task
                    children.append(task)
                }
            }
        }
        if let tmdbTask {
            await tmdbTask.value
        }
    }

    private func applyHomeLocal(_ detail: TitleDetailLocal) async {
        baseLocal = detail
        // S6: read unit offline state (placements, artwork, shared match cache, anchor info) once per load off the main actor.
        if let home, !detail.isDrive, detail.kind == .series {
            let generation = runGeneration
            let state = await home.titleDetail.loadUnitOfflineState(
                for: detail.discoveredUnits,
                anchorKey: detail.titleKey
            )
            guard !Task.isCancelled, runGeneration == generation else { return }
            cachedUnitOfflineState = state
        } else {
            cachedUnitOfflineState = FlayerTitleDetailService.UnitOfflineState()
        }
        unitOfflineStateLoaded = true
        recomputeSeriesFilmsAndLengthRules()
        requestSeasonForSelection()
        missingTask?.cancel()
        missingTask = Task { [weak self] in await self?.refreshMissing() }
        scheduleLocalDurationRepairIfNeeded(for: detail)
    }

    /// Lazily repairs local files with stored `duration == 0` and `resumePosition > 0` when their page opens (070-decision §6, F5).
    /// Probes off the main thread, skips files that are still growing/downloading, writes only with history on, and reloads Home + page.
    private func scheduleLocalDurationRepairIfNeeded(for detail: TitleDetailLocal) {
        guard fixture == nil, drive == nil, let home,
              home.preferences.value.persistHistory, !home.posters.isPassive else { return }
        var seen = Set<String>()
        var candidates: [URL] = []
        for file in detail.files + detail.films.flatMap(\.files) where file.url.isFileURL && file.duration <= 0 && file.resumePosition > 0 {
            let key = TitleDetailFolderDiscoverer.normalizedPath(for: file.url)
            guard !attemptedDurationRepairPaths.contains(key), seen.insert(key).inserted else { continue }
            attemptedDurationRepairPaths.insert(key)
            candidates.append(file.url)
        }
        guard !candidates.isEmpty else { return }
        let generation = runGeneration
        let previousTask = localDurationRepairTask
        let task = Task { @MainActor [weak self] in
            if let previousTask { await previousTask.value }
            guard let self, !Task.isCancelled, self.runGeneration == generation else { return }
            var repairedAny = false
            for url in candidates {
                guard !Task.isCancelled, self.runGeneration == generation,
                      home.preferences.value.persistHistory else { break }
                guard let duration = await home.titleDetail.probeLocalDurationForRepair(for: url) else { continue }
                guard !Task.isCancelled, self.runGeneration == generation,
                      home.preferences.value.persistHistory else { break }
                if home.library.repairLocalDuration(url: url, duration: duration, persistHistory: home.preferences.value.persistHistory) {
                    repairedAny = true
                }
            }
            guard repairedAny, !Task.isCancelled, self.runGeneration == generation else { return }
            await home.model.refreshAndWait()
            guard !Task.isCancelled, self.runGeneration == generation else { return }
            await self.reloadHomeLocal()
        }
        localDurationRepairTask = task
        children.append(task)
    }

    private func refreshUnitOfflineStateOffMain() async {
        guard fixture == nil, baseLocal.kind == .series else { return }
        let generation = runGeneration
        if let home, drive == nil {
            let state = await home.titleDetail.loadUnitOfflineState(
                for: baseLocal.discoveredUnits,
                anchorKey: baseLocal.titleKey
            )
            guard !Task.isCancelled, runGeneration == generation else { return }
            cachedUnitOfflineState = state
            unitOfflineStateLoaded = true
        } else if let drive {
            let driveState = await drive.loadUnitOfflineState(baseLocal.discoveredUnits, baseLocal.titleKey)
            guard !Task.isCancelled, runGeneration == generation else { return }
            cachedUnitOfflineState = FlayerTitleDetailService.UnitOfflineState(
                placements: driveState.placements,
                artwork: driveState.artwork,
                cache: driveState.cache,
                posterFiles: driveState.posterFiles,
                anchorProvider: driveState.anchorProvider,
                anchorProviderID: driveState.anchorProviderID,
                anchorGenreIDs: driveState.anchorGenreIDs
            )
            unitOfflineStateLoaded = true
        }
    }

    /// Recomputes film matching, length-based promotion (Decision 3), film sort order, and lazy network/probe work.
    private func recomputeSeriesFilmsAndLengthRules() {
        guard fixture == nil else {
            recomputeFixtureFilms()
            return
        }
        if baseLocal.isCollection {
            local = baseLocal
            filmMatches = [:]
            sortedFilms = []
            selectedSeason = nil
            let parts = TitleDetailCollection.parts(from: baseLocal, movieDetails: filmDetails)
            collectionParts = parts
            if let pinned = userSelectedCollectionPartKey, parts.contains(where: { $0.id == pinned }) {
                selectedCollectionPartKey = pinned
            } else if !userSelectedCollectionPart || selectedCollectionPartKey == nil || !parts.contains(where: { $0.id == selectedCollectionPartKey }) {
                selectedCollectionPartKey = TitleDetailCollection.defaultPartKey(in: parts, initialKey: baseLocal.initialFilmKey)
            }
            requestSelectedCollectionPartAssetsIfNeeded()
            regrade()
            return
        }
        collectionParts = []
        selectedCollectionPartKey = nil
        let hasDriveUnits = baseLocal.isDrive
            && (!baseLocal.discoveredUnits.isEmpty || !baseLocal.relatedSeries.isEmpty || !baseLocal.films.isEmpty)
        guard (!baseLocal.isDrive || hasDriveUnits), baseLocal.kind == .series else {
            local = baseLocal
            filmMatches = [:]
            sortedFilms = []
            if selectedSeason.map({ id in baseLocal.seasons.contains { $0.id == id } }) != true {
                selectedSeason = TitleDetailEpisodes.initialSeason(baseLocal)
            }
            return
        }

        // 1. Apply any probed durations (including session-cached probe results) onto files whose DB/discovery duration was 0.
        func resolvedProbedDuration(for url: URL) -> Double? {
            let key = TitleDetailFolderDiscoverer.normalizedPath(for: url)
            if let localProbed = probedDurations[key], localProbed > 0 { return localProbed }
            if let cached = home?.titleDetail.cachedProbedDuration(for: url), cached > 0 { return cached }
            return nil
        }
        let episodesWithProbes: [TitleDetailFile] = baseLocal.files.map { file in
            guard file.duration <= 0, let probed = resolvedProbedDuration(for: file.url) else { return file }
            return file.updating(duration: probed)
        }
        let filmsWithProbes: [TitleDetailMemberFilm] = baseLocal.films.map { film in
            let updatedParts = film.files.map { part -> TitleDetailFile in
                guard part.duration <= 0, let probed = resolvedProbedDuration(for: part.url) else { return part }
                return part.updating(duration: probed)
            }
            let primary = updatedParts.first(where: { $0.id == film.file.id }) ?? updatedParts.first ?? film.file
            return TitleDetailMemberFilm(
                id: film.id,
                homeKey: film.homeKey,
                memberKeys: film.memberKeys,
                file: primary,
                files: updatedParts,
                lockedTMDBMovieID: film.lockedTMDBMovieID,
                lockedTMDBTVSeriesID: film.lockedTMDBTVSeriesID,
                isUserLocked: film.isUserLocked,
                matchedTitle: film.matchedTitle,
                matchedYear: film.matchedYear,
                posterFile: film.posterFile,
                manualPlacement: film.manualPlacement,
                placementNote: film.placementNote,
                descriptor: film.descriptor,
                unitFolderName: film.unitFolderName,
                unitCompositeKey: film.unitCompositeKey
            )
        }

        let seriesTitles = ([baseLocal.displayTitle, tmdb?.title, tmdb?.originalTitle].compactMap { $0 }).filter { !$0.isEmpty }
        let seriesYear = TitleDetailFormat.year(of: tmdb?.releaseDate) ?? baseLocal.year
        let seriesFacts: PosterContentFacts? = {
            guard let genres = tmdb?.genres, !genres.isEmpty else { return nil }
            return PosterContentFacts(media: .tv, genreIDs: genres.map(\.id))
        }()
        let median = SeriesFilmMatcher.medianEpisodeDuration(files: episodesWithProbes, tmdbRuntimeMinutes: tmdb?.runtimeMinutes)
        let filteredCandidates = SeriesFilmMatcher.filterCandidates(
            movieCandidates,
            seriesTitles: seriesTitles,
            seriesYear: seriesYear,
            seriesFacts: seriesFacts
        )

        // 1b. Reclassify & resolve discovered subfolder units (D2.2–D2.5) through Tiers 1–3 offline + cached Tier 4 results.
        let discoveredUnitsWithProbes: [TitleDetailDiscoveredUnit] = baseLocal.discoveredUnits.compactMap { unit in
            let updatedFiles = unit.files.map { file -> TitleDetailFile in
                guard file.duration <= 0, let probed = resolvedProbedDuration(for: file.url) else { return file }
                return file.updating(duration: probed)
            }
            guard let classification = TitleDetailFolderDiscoverer.classifyUnit(
                files: updatedFiles,
                isWeakUnit: unit.isWeakUnit,
                seriesMedianEpisodeSeconds: median
            ) else { return nil }
            return TitleDetailDiscoveredUnit(
                key: unit.key,
                folderName: unit.folderName,
                folderURL: unit.folderURL,
                isWeakUnit: unit.isWeakUnit,
                compositeTitle: unit.compositeTitle,
                compositeKey: unit.compositeKey,
                anchorTitle: unit.anchorTitle,
                anchorYear: unit.anchorYear,
                roleWord: unit.roleWord,
                files: updatedFiles,
                classification: classification
            )
        }

        // S6: read strictly from the off-main cached snapshot (zero synchronous SQLite queries on the main actor).
        let unitOfflineState = cachedUnitOfflineState
        let anchorGenreIDs: [Int] = {
            if let g = tmdb?.genres.map(\.id), !g.isEmpty { return g }
            return unitOfflineState.anchorGenreIDs
        }()
        let anchorProvider = unitOfflineState.anchorProvider ?? driveAnchorProvider ?? (tmdb != nil ? ArtworkService.tmdb.rawValue : nil)
        let resolvedAnchorID = unitOfflineState.anchorProviderID ?? driveAnchorProviderID
        let anchorTMDBID = (anchorProvider == ArtworkService.tmdb.rawValue) ? resolvedAnchorID : nil
        let anchorBangumiID = (anchorProvider == ArtworkService.bangumi.rawValue) ? resolvedAnchorID : nil

        let anchorContext = SeriesUnitResolver.AnchorContext(
            seriesKey: baseLocal.titleKey,
            folderTitle: discoveredUnitsWithProbes.first?.anchorTitle.isEmpty == false
                ? discoveredUnitsWithProbes.first!.anchorTitle
                : baseLocal.displayTitle,
            folderYear: discoveredUnitsWithProbes.first?.anchorYear ?? baseLocal.year,
            tmdbTitle: tmdb?.title,
            tmdbOriginalTitle: tmdb?.originalTitle,
            tmdbYear: TitleDetailFormat.year(of: tmdb?.releaseDate),
            tmdbSeasons: tmdb?.seasons ?? [],
            anchorMedia: .tv,
            provider: anchorProvider,
            tmdbID: anchorTMDBID,
            bangumiSubjectID: anchorBangumiID,
            genreIDs: anchorGenreIDs,
            collectionID: tmdb?.collectionID
        )

        // A3: check whether Season 0 has finished loading and which specials files matched Season 0 episodes.
        let season0EpisodesForUnits = seasonData[0]?.episodes ?? []
        let season0Checked = completedSeasonLoads.contains(0)
        var matchedSpecialsPaths = Set<String>()
        if !season0EpisodesForUnits.isEmpty {
            let specialFiles = episodesWithProbes.filter(\.isSpecialGroupMember)
            if !specialFiles.isEmpty {
                let expectedCount = tmdb?.seasons.first(where: { $0.seasonNumber == 0 })?.episodeCount
                let manualMap = Self.manualSpecialMatches(from: specialFiles)
                let matched = TitleDetailSpecialMatcher.match(
                    files: specialFiles,
                    episodes: season0EpisodesForUnits,
                    expectedSeasonCount: expectedCount,
                    seriesTitles: seriesTitles,
                    manualMatches: manualMap
                )
                for file in specialFiles where matched[file.id] != nil {
                    for url in file.allURLs {
                        matchedSpecialsPaths.insert(TitleDetailFolderDiscoverer.normalizedPath(for: url))
                    }
                }
            }
        }

        let offlineUnits = SeriesUnitResolver.resolveOffline(
            units: discoveredUnitsWithProbes,
            anchor: anchorContext,
            placementsByPath: unitOfflineState.placements,
            artworkRecords: unitOfflineState.artwork,
            onlineMatchCache: unitOfflineState.cache,
            movieCandidates: filteredCandidates,
            movieDetails: filmDetails,
            season0Episodes: season0EpisodesForUnits,
            season0Checked: season0Checked,
            matchedSpecialsPaths: matchedSpecialsPaths,
            seriesMedianEpisodeSeconds: median,
            drives: drives
        )

        // B1: When the series page (which listed the folder) reuses a Tier 2 cache row whose `unit_role`
        // was left nil by Home/Drive (e.g. a short web series matched to TV), persist the known folder role
        // (`"film"` / `"series"`) off the main actor so Home folds it accordingly.
        if unitOfflineStateLoaded, historyOn, (home != nil || drive != nil) {
            var roleUpdates: [OnlineMatchCacheRecord] = []
            for rawUnit in discoveredUnitsWithProbes {
                let unit = offlineUnits.effectiveUnits[rawUnit.key] ?? rawUnit
                guard !unit.files.isEmpty, !unit.compositeKey.isEmpty else { continue }
                guard let cached = unitOfflineState.cache[unit.compositeKey],
                      !cached.isMiss,
                      cached.unitRole?.hasPrefix("season:") != true,
                      offlineUnits.resolved[unit.key] != nil else { continue }
                let expectedRole = unit.classification == .filmLike ? "film" : "series"
                guard cached.unitRole != expectedRole,
                      persistedKnownUnitRoles[unit.compositeKey] != expectedRole else { continue }
                persistedKnownUnitRoles[unit.compositeKey] = expectedRole
                var updated = cached
                updated.unitRole = expectedRole
                roleUpdates.append(updated)
            }
            if !roleUpdates.isEmpty {
                let generation = runGeneration
                children.append(Task { [weak self] in
                    guard let self else { return }
                    let didWrite: Bool
                    if let home = self.home, self.drive == nil {
                        didWrite = await home.titleDetail.persistKnownUnitRoles(roleUpdates)
                    } else if let drive = self.drive {
                        didWrite = await drive.persistKnownUnitRoles(roleUpdates)
                    } else {
                        didWrite = false
                    }
                    guard didWrite, !Task.isCancelled, self.runGeneration == generation else { return }
                    await self.refreshUnitOfflineStateOffMain()
                    self.home?.model.refresh()
                })
            }
        }

        var resolvedUnits: [String: SeriesUnitResolution] = offlineUnits.resolved
        for (unitKey, onlineRes) in onlineUnitResolutions where resolvedUnits[unitKey] == nil {
            resolvedUnits[unitKey] = onlineRes
        }

        var episodeLikeUnitDirs = Set<String>()
        var extraUnitEpisodes: [TitleDetailFile] = []
        var relatedGroups: [TitleDetailRelatedSeries] = []
        var unitFilms: [TitleDetailMemberFilm] = []
        var absorbedFilmIDs = Set<String>()
        var excludedUnitURLs = Set<String>()
        var excludedEpisodeURLs = Set<String>()
        var unitMatchedCandidates: [String: SeriesFilmMatcher.FilmMatchResult] = [:]

        // 0.7.0 BE3 part 4: files extracted from partially-placed or mixed-placement units follow their own placement.
        if !offlineUnits.extractedPlacedFiles.isEmpty {
            var seriesKeys = Set([baseLocal.titleKey])
            if let title { seriesKeys.formUnion(title.memberKeys) }
            let existingBaseEpisodePaths = Set(episodesWithProbes.map { TitleDetailFolderDiscoverer.normalizedPath(for: $0.url) })
            let existingBaseFilmPaths = Set(filmsWithProbes.flatMap(\.files).map { TitleDetailFolderDiscoverer.normalizedPath(for: $0.url) })
            var seenExtractedEpisodePaths = Set<String>()
            var seenExtractedFilmPaths = Set<String>()

            func belongsToThisSeries(_ record: MediaPlacementRecord) -> Bool {
                guard let target = record.seriesKey, !target.isEmpty else { return true }
                return seriesKeys.contains(target)
            }

            for extracted in offlineUnits.extractedPlacedFiles {
                let file = extracted.file
                let record = extracted.placement
                let normPath = TitleDetailFolderDiscoverer.normalizedPath(for: file.url)
                switch record.role {
                case .standalone:
                    excludedUnitURLs.insert(normPath)
                    excludedEpisodeURLs.insert(normPath)
                case .film:
                    excludedEpisodeURLs.insert(normPath)
                    guard belongsToThisSeries(record) else {
                        excludedUnitURLs.insert(normPath)
                        continue
                    }
                    guard !existingBaseFilmPaths.contains(normPath),
                          seenExtractedFilmPaths.insert(normPath).inserted else { continue }
                    let lockedID = record.tmdbRef.flatMap { TMDBClient.validDetailProviderID($0) ? $0 : nil }
                    let updatedFile = file.updating(
                        season: .some(nil),
                        seasonEnd: .some(nil),
                        episode: .some(nil),
                        episodeEnd: .some(nil),
                        isSpecial: false,
                        fractionalEpisode: .some(nil),
                        placementNote: .some(.manual),
                        manualPlacement: .some(record)
                    )
                    unitFilms.append(TitleDetailMemberFilm(
                        id: "film-manual:\(record.path)",
                        file: updatedFile,
                        lockedTMDBMovieID: lockedID,
                        isUserLocked: lockedID != nil,
                        manualPlacement: record,
                        placementNote: .manual,
                        descriptor: SeriesFilmRules.parseFilmDescriptor(from: file.url, seriesTitles: seriesTitles)
                    ))
                case .special:
                    excludedUnitURLs.insert(normPath)
                    guard belongsToThisSeries(record) else {
                        excludedEpisodeURLs.insert(normPath)
                        continue
                    }
                    guard !existingBaseEpisodePaths.contains(normPath),
                          seenExtractedEpisodePaths.insert(normPath).inserted else { continue }
                    let wasAutoSpecial = file.isSpecialGroupMember
                    let note: TitleDetailPlacementNote? = (wasAutoSpecial && record.tmdbRef != nil) ? nil : .manual
                    extraUnitEpisodes.append(file.updating(
                        season: .some(0),
                        seasonEnd: .some(nil),
                        episode: wasAutoSpecial ? nil : .some(nil),
                        episodeEnd: wasAutoSpecial ? nil : .some(nil),
                        isSpecial: true,
                        placementNote: .some(note),
                        manualPlacement: .some(record)
                    ))
                case .episode:
                    excludedUnitURLs.insert(normPath)
                    guard belongsToThisSeries(record) else {
                        excludedEpisodeURLs.insert(normPath)
                        continue
                    }
                    guard !existingBaseEpisodePaths.contains(normPath),
                          seenExtractedEpisodePaths.insert(normPath).inserted else { continue }
                    let parentName = file.url.deletingLastPathComponent().lastPathComponent
                    let folderSeason = MediaTitleParser.seasonNumber(ofFolderName: parentName)
                    let targetSeason: Int? = (folderSeason != nil && folderSeason! > 0) ? folderSeason : nil
                    extraUnitEpisodes.append(file.updating(
                        season: .some(targetSeason),
                        seasonEnd: .some(nil),
                        episode: file.isSpecialGroupMember ? .some(nil) : nil,
                        episodeEnd: file.isSpecialGroupMember ? .some(nil) : nil,
                        isSpecial: false,
                        fractionalEpisode: .some(nil),
                        placementNote: .some(.manual),
                        manualPlacement: .some(record)
                    ))
                }
            }
        }

        for rawUnit in discoveredUnitsWithProbes {
            let unit = offlineUnits.effectiveUnits[rawUnit.key] ?? rawUnit
            guard !unit.files.isEmpty else { continue }
            // A3: a specials folder whose Season 0 check either hasn't finished or matched Season 0 stays in Season 0.
            if unit.roleWord == .specials {
                let hasActiveResolution = resolvedUnits[unit.key] != nil
                let isPendingFallback = offlineUnits.needsCompositeSearch.contains(where: { $0.key == unit.key })
                if !hasActiveResolution && !isPendingFallback { continue }
            }
            let resolution = resolvedUnits[unit.key] ?? .unmatched
            let suggested = onlineUnitSuggestedCandidates[unit.key] ?? []
            // If a specials folder reached A3 side-story and came back unmatched with 0 Bangumi candidates, keep it in Season 0.
            if unit.roleWord == .specials, case .unmatched = resolution, suggested.isEmpty {
                continue
            }
            if unit.classification == .episodeLike {
                episodeLikeUnitDirs.insert(SeriesFilmRules.directoryKey(for: unit.folderURL))
            }
            switch resolution {
            case .excludedStandalone:
                for f in unit.files {
                    let p = TitleDetailFolderDiscoverer.normalizedPath(for: f.url)
                    excludedUnitURLs.insert(p)
                    excludedEpisodeURLs.insert(p)
                }
            case .anchorSeason(let seasonNumber):
                for file in unit.files {
                    extraUnitEpisodes.append(TitleDetailFile(
                        id: file.id, url: file.url, title: file.title, season: seasonNumber, seasonEnd: file.seasonEnd,
                        episode: file.episode, episodeEnd: file.episodeEnd, episodeTitle: file.episodeTitle,
                        isSpecial: false, fractionalEpisode: file.fractionalEpisode, specialTag: file.specialTag,
                        duration: file.duration, resumePosition: file.resumePosition, watched: file.watched,
                        lastPlayed: file.lastPlayed, technical: file.technical, frameThumbnailFile: file.frameThumbnailFile,
                        alternateSources: file.alternateSources, placementNote: file.placementNote, manualPlacement: file.manualPlacement
                    ))
                }
            case .anchorSpecial:
                for file in unit.files {
                    let placement = file.manualPlacement ?? file.allURLs.lazy.compactMap {
                        MediaLibrary.placementPath(for: $0, drives: self.drives).flatMap { unitOfflineState.placements[$0] }
                    }.first
                    extraUnitEpisodes.append(TitleDetailFile(
                        id: file.id, url: file.url, title: file.title, season: 0, seasonEnd: nil,
                        episode: file.episode, episodeEnd: file.episodeEnd, episodeTitle: file.episodeTitle,
                        isSpecial: true, fractionalEpisode: file.fractionalEpisode, specialTag: file.specialTag,
                        duration: file.duration, resumePosition: file.resumePosition, watched: file.watched,
                        lastPlayed: file.lastPlayed, technical: file.technical, frameThumbnailFile: file.frameThumbnailFile,
                        alternateSources: file.alternateSources, placementNote: file.placementNote, manualPlacement: placement
                    ))
                }
            case .relatedTV(let provider, let providerID, let matchedTitle, let matchedYear, let posterPath, _, _, let isLocked):
                for f in unit.files {
                    let p = TitleDetailFolderDiscoverer.normalizedPath(for: f.url)
                    excludedUnitURLs.insert(p)
                    excludedEpisodeURLs.insert(p)
                }
                let isTMDB = provider == ArtworkService.tmdb.rawValue
                let liveYear = isTMDB ? (TitleDetailFormat.year(of: relatedDetails[unit.key]?.releaseDate) ?? matchedYear) : matchedYear
                let liveTitle = isTMDB ? relatedDetails[unit.key]?.title?.trimmingCharacters(in: .whitespacesAndNewlines) : nil
                let remotePosterURL: URL? = (!isTMDB ? posterPath.flatMap { URL(string: $0) } : nil)
                relatedGroups.append(TitleDetailRelatedSeries(
                    key: unit.key,
                    folderName: unit.folderName,
                    compositeKey: unit.compositeKey,
                    compositeTitle: unit.compositeTitle,
                    provider: provider,
                    providerID: providerID,
                    contentMedia: .tv,
                    tmdbSeriesID: isTMDB ? providerID : nil,
                    matchedTitle: (liveTitle?.isEmpty == false ? liveTitle : nil) ?? matchedTitle,
                    matchedYear: liveYear,
                    isUserLocked: isLocked,
                    posterFile: unitOfflineState.posterFiles[unit.compositeKey],
                    posterURL: remotePosterURL,
                    folderURL: unit.folderURL,
                    episodes: unit.files,
                    suggestedCandidates: suggested
                ))
            case .filmMovie(let provider, let providerID, let matchedTitle, let matchedYear, let posterPath, let backdropPath, let overview, let isLocked):
                for f in unit.files {
                    excludedEpisodeURLs.insert(TitleDetailFolderDiscoverer.normalizedPath(for: f.url))
                }
                let isTMDB = provider == ArtworkService.tmdb.rawValue
                let remotePosterURL: URL? = (!isTMDB ? posterPath.flatMap { URL(string: $0) } : nil)
                let merged = Self.buildUnitFilm(
                    unit: unit,
                    existingFilms: filmsWithProbes,
                    absorbedFilmIDs: &absorbedFilmIDs,
                    provider: provider,
                    providerID: providerID,
                    lockedMovieID: isTMDB ? providerID : nil,
                    lockedTVID: nil,
                    isUserLocked: isLocked,
                    matchedTitle: matchedTitle,
                    matchedYear: matchedYear,
                    posterFile: unitOfflineState.posterFiles[unit.compositeKey],
                    posterURL: remotePosterURL,
                    suggestedCandidates: suggested,
                    seriesTitles: seriesTitles
                )
                unitFilms.append(merged)
                if isTMDB {
                    let cand = filteredCandidates.first(where: { $0.id == providerID }) ?? TMDBMovieCandidate(
                        id: providerID,
                        title: matchedTitle,
                        overview: overview,
                        releaseDate: matchedYear.map { "\($0)-01-01" },
                        poster: posterPath.flatMap { TMDBDetailImage(kind: .poster, path: $0) },
                        backdrop: backdropPath.flatMap { TMDBDetailImage(kind: .backdrop, path: $0) }
                    )
                    unitMatchedCandidates[merged.id] = SeriesFilmMatcher.FilmMatchResult(
                        tmdbMovieID: providerID,
                        candidate: cand,
                        details: filmDetails[providerID],
                        matchedByLength: false
                    )
                }
            case .filmTV(let provider, let providerID, let matchedTitle, let matchedYear, let posterPath, _, _, let isLocked):
                for f in unit.files {
                    excludedEpisodeURLs.insert(TitleDetailFolderDiscoverer.normalizedPath(for: f.url))
                }
                let isTMDB = provider == ArtworkService.tmdb.rawValue
                let remotePosterURL: URL? = (!isTMDB ? posterPath.flatMap { URL(string: $0) } : nil)
                let merged = Self.buildUnitFilm(
                    unit: unit,
                    existingFilms: filmsWithProbes,
                    absorbedFilmIDs: &absorbedFilmIDs,
                    provider: provider,
                    providerID: providerID,
                    lockedMovieID: nil,
                    lockedTVID: isTMDB ? providerID : nil,
                    isUserLocked: isLocked,
                    matchedTitle: matchedTitle,
                    matchedYear: matchedYear,
                    posterFile: unitOfflineState.posterFiles[unit.compositeKey],
                    posterURL: remotePosterURL,
                    suggestedCandidates: suggested,
                    seriesTitles: seriesTitles
                )
                unitFilms.append(merged)
            case .unmatched:
                if unit.classification == .episodeLike {
                    for f in unit.files {
                        let p = TitleDetailFolderDiscoverer.normalizedPath(for: f.url)
                        excludedUnitURLs.insert(p)
                        excludedEpisodeURLs.insert(p)
                    }
                    relatedGroups.append(TitleDetailRelatedSeries(
                        key: unit.key,
                        folderName: unit.folderName,
                        compositeKey: unit.compositeKey,
                        compositeTitle: unit.compositeTitle,
                        tmdbSeriesID: nil,
                        matchedTitle: nil,
                        matchedYear: nil,
                        isUserLocked: false,
                        posterFile: nil,
                        folderURL: unit.folderURL,
                        episodes: unit.files,
                        suggestedCandidates: suggested
                    ))
                } else {
                    let merged = Self.buildUnitFilm(
                        unit: unit,
                        existingFilms: filmsWithProbes,
                        absorbedFilmIDs: &absorbedFilmIDs,
                        provider: nil,
                        providerID: nil,
                        lockedMovieID: nil,
                        lockedTVID: nil,
                        isUserLocked: false,
                        matchedTitle: nil,
                        matchedYear: nil,
                        posterFile: unitOfflineState.posterFiles[unit.compositeKey],
                        posterURL: nil,
                        suggestedCandidates: suggested,
                        seriesTitles: seriesTitles
                    )
                    unitFilms.append(merged)
                }
            }
        }

        let remainingBaseFilms = filmsWithProbes.filter { film in
            guard !absorbedFilmIDs.contains(film.id) else { return false }
            if film.manualPlacement?.role == .film { return true }
            let path = TitleDetailFolderDiscoverer.normalizedPath(for: film.file.url)
            return !excludedUnitURLs.contains(path)
        }
        let allFilmsBeforeLength = remainingBaseFilms + unitFilms
        let filteredBaseEpisodes = excludedEpisodeURLs.isEmpty
            ? episodesWithProbes
            : episodesWithProbes.filter { !excludedEpisodeURLs.contains(TitleDetailFolderDiscoverer.normalizedPath(for: $0.url)) }
        let allEpisodesWithUnits = filteredBaseEpisodes + extraUnitEpisodes

        // 2. Match current films (first without length tier to see which candidate runtimes must settle).
        let nonLengthMatches = SeriesFilmMatcher.matchFilms(
            films: allFilmsBeforeLength,
            candidates: movieCandidates,
            candidateDetails: filmDetails,
            seriesTitles: seriesTitles,
            seriesYear: seriesYear,
            seriesFacts: seriesFacts,
            medianEpisodeSeconds: median,
            episodeLikeUnitDirectories: episodeLikeUnitDirs,
            allowLengthTier: false
        )
        let neededRuntimeIDs = SeriesFilmMatcher.candidateIDsNeedingRuntime(
            films: allFilmsBeforeLength,
            candidates: filteredCandidates,
            existingMatches: nonLengthMatches,
            candidateDetails: filmDetails,
            episodeFiles: allEpisodesWithUnits,
            medianEpisodeSeconds: median,
            seriesTitles: seriesTitles,
            seriesYear: seriesYear,
            seriesFacts: seriesFacts
        )
        let unsettledRuntimeIDs = neededRuntimeIDs.filter { !settledMovieDetails.contains($0) }
        let lengthTierReady = unsettledRuntimeIDs.isEmpty

        var baseMatches: [String: SeriesFilmMatcher.FilmMatchResult] = lengthTierReady
            ? SeriesFilmMatcher.matchFilms(
                films: allFilmsBeforeLength,
                candidates: movieCandidates,
                candidateDetails: filmDetails,
                seriesTitles: seriesTitles,
                seriesYear: seriesYear,
                seriesFacts: seriesFacts,
                medianEpisodeSeconds: median,
                episodeLikeUnitDirectories: episodeLikeUnitDirs,
                allowLengthTier: true
            )
            : nonLengthMatches
        for (filmID, unitMatch) in unitMatchedCandidates where baseMatches[filmID] == nil {
            baseMatches[filmID] = unitMatch
        }

        // 3. Determine Season 0 numbers already claimed by existing specials (so length promotion won't collide).
        let season0Episodes = seasonData[0]?.episodes ?? []
        var claimedSpecialNumbers = Set<Int>()
        if !season0Episodes.isEmpty {
            let existingSpecialFiles = allEpisodesWithUnits.filter(\.isSpecialGroupMember)
            if !existingSpecialFiles.isEmpty {
                let expectedCount = tmdb?.seasons.first(where: { $0.seasonNumber == 0 })?.episodeCount
                let manualMap = Self.manualSpecialMatches(from: existingSpecialFiles)
                let matched = TitleDetailSpecialMatcher.match(
                    files: existingSpecialFiles,
                    episodes: season0Episodes,
                    expectedSeasonCount: expectedCount,
                    seriesTitles: seriesTitles,
                    medianEpisodeSeconds: median,
                    manualMatches: manualMap
                )
                claimedSpecialNumbers = Set(matched.values.map(\.number))
            }
        }

        // 4. Length fallback classification for undecided/contradictory episode files (Decision 3).
        // Film length promotion waits until every needed candidate runtime has loaded or failed.
        let lengthResult = SeriesFilmMatcher.classifyByLength(
            episodeFiles: allEpisodesWithUnits,
            existingFilmMatches: baseMatches,
            movieCandidates: filteredCandidates,
            movieDetails: filmDetails,
            season0Episodes: season0Episodes,
            claimedSpecialNumbers: claimedSpecialNumbers,
            medianEpisodeSeconds: median,
            seriesTitles: seriesTitles,
            seriesYear: seriesYear,
            seriesFacts: seriesFacts,
            allowFilmLengthTier: lengthTierReady
        )

        let combinedFilms = allFilmsBeforeLength + lengthResult.promotedFilms
        let combinedMatches = baseMatches.merging(lengthResult.promotedFilmMatches) { current, _ in current }
        let sorted = SeriesFilmMatcher.sortFilms(combinedFilms, matches: combinedMatches, movieDetails: filmDetails) { film, match in
            if let match {
                if let t = filmDetails[match.tmdbMovieID]?.title, !t.isEmpty { return t }
                if let t = match.candidate?.title, !t.isEmpty { return t }
            }
            if let tvID = film.lockedTMDBTVSeriesID, let t = filmTVDetails[tvID]?.title, !t.isEmpty { return t }
            if let t = film.matchedTitle, !t.isEmpty { return t }
            if let folder = film.unitFolderName, !folder.isEmpty { return folder }
            return film.descriptor.fallbackTitle(prefix: TitleDetailText.film)
        }

        // A split season folder stays reachable as a related group of the predecessor: the groups the reader (local) or the drive
        // discovery built are carried over next to the ones resolved from discovered units (070 decision 1).
        for group in baseLocal.relatedSeries where group.isSplitUnit && !relatedGroups.contains(where: { $0.key == group.key }) {
            relatedGroups.append(group)
        }
        let effectiveLocal = baseLocal.replacing(
            files: lengthResult.episodeFiles,
            preferredFileID: baseLocal.playbackFile?.id,
            films: sorted,
            relatedSeries: relatedGroups,
            discoveredUnits: baseLocal.discoveredUnits,
            fileExists: { _ in true }
        )

        local = effectiveLocal
        filmMatches = combinedMatches
        sortedFilms = sorted

        // Keep selection valid; fall back to default group if current group became empty.
        let validSelection: Bool = {
            guard let id = selectedSeason else { return false }
            if id == .films { return !sorted.isEmpty }
            return effectiveLocal.seasons.contains { $0.id == id }
        }()
        if !validSelection {
            // If an unmatched related group just resolved to `.related(key:)`, keep the user on that group!
            if case .relatedUnmatched(let key)? = selectedSeason,
               effectiveLocal.seasons.contains(where: { $0.id == .related(key: key) }) {
                selectedSeason = .related(key: key)
            } else {
                selectedSeason = TitleDetailEpisodes.initialSeason(effectiveLocal)
            }
        }
        // Recompute defaultFilmKey as release dates arrive until the user explicitly selects a film row.
        if let pinnedKey = userSelectedFilmKey, sorted.contains(where: { $0.id == pinnedKey }) {
            selectedFilmKey = pinnedKey
        } else if !userSelectedFilm || selectedFilmKey == nil || !sorted.contains(where: { $0.id == selectedFilmKey }) {
            selectedFilmKey = TitleDetailEpisodes.defaultFilmKey(in: sorted, initialFilmKey: effectiveLocal.initialFilmKey)
        }

        // Trigger lazy fetches & bounded duration probes.
        let hasUnresolvedFilmUnit = offlineUnits.needsCompositeSearch.contains {
            $0.classification == TitleDetailUnitClassification.filmLike && $0.roleWord == nil
        }
        requestMovieCandidatesIfNeeded(
            episodes: allEpisodesWithUnits,
            films: allFilmsBeforeLength,
            hasUnresolvedFilmUnit: hasUnresolvedFilmUnit,
            medianEpisodeSeconds: median,
            seriesYear: seriesYear,
            seriesFacts: seriesFacts
        )
        // A3: if an episode-like specials/OVA folder exists and Season 0 hasn't been checked yet, request Season 0 first.
        if discoveredUnitsWithProbes.contains(where: { $0.roleWord == .specials && $0.classification == .episodeLike }),
           !completedSeasonLoads.contains(0),
           tmdb?.seasons.contains(where: { $0.seasonNumber == 0 }) == true {
            requestSeason(0)
        }
        requestOnlineUnitResolutionsIfNeeded(
            offline: offlineUnits,
            anchor: anchorContext,
            movieCandidates: filteredCandidates
        )
        for movieID in unsettledRuntimeIDs {
            requestMovieDetails(movieID: movieID)
        }
        requestSeason0ForLengthIfNeeded(episodes: allEpisodesWithUnits)
        requestSelectedFilmAssetsIfNeeded()
        if case .related(let relKey)? = selectedSeason {
            requestRelatedSeriesDataIfNeeded(for: relKey)
        }
        requestDurationProbesIfNeeded(
            episodes: allEpisodesWithUnits,
            films: allFilmsBeforeLength,
            matches: combinedMatches,
            filteredCandidates: filteredCandidates
        )
        regrade()
    }

    private static func buildUnitFilm(
        unit: TitleDetailDiscoveredUnit,
        existingFilms: [TitleDetailMemberFilm],
        absorbedFilmIDs: inout Set<String>,
        provider: String?,
        providerID: String?,
        lockedMovieID: String?,
        lockedTVID: String?,
        isUserLocked: Bool,
        matchedTitle: String?,
        matchedYear: Int?,
        posterFile: URL?,
        posterURL: URL?,
        suggestedCandidates: [ArtworkSearchCandidate],
        seriesTitles: [String]
    ) -> TitleDetailMemberFilm {
        let unitPaths = Set(unit.files.map { TitleDetailFolderDiscoverer.normalizedPath(for: $0.url) })
        let overlapping = existingFilms.filter { existing in
            existing.files.contains { unitPaths.contains(TitleDetailFolderDiscoverer.normalizedPath(for: $0.url)) }
        }
        for film in overlapping { absorbedFilmIDs.insert(film.id) }
        let primaryExisting = overlapping.first

        // Merge library watch/resume/id state from overlapping DB film rows onto the unit's full ordered file list.
        var existingFilesByPath: [String: TitleDetailFile] = [:]
        for film in overlapping {
            for f in film.files {
                existingFilesByPath[TitleDetailFolderDiscoverer.normalizedPath(for: f.url)] = f
            }
        }
        let mergedFiles: [TitleDetailFile] = unit.files.map { f in
            let p = TitleDetailFolderDiscoverer.normalizedPath(for: f.url)
            if let dbFile = existingFilesByPath[p] {
                return dbFile.duration > 0 || f.duration <= 0 ? dbFile : dbFile.updating(duration: f.duration)
            }
            return f
        }
        let primaryFile = mergedFiles.first(where: \.isResumable) ?? mergedFiles.first(where: { !$0.watched }) ?? mergedFiles[0]
        let descriptor = SeriesFilmRules.parseFilmDescriptor(from: primaryFile.url, seriesTitles: seriesTitles)
        return TitleDetailMemberFilm(
            id: primaryExisting?.id ?? "unit:\(unit.key)",
            homeKey: primaryExisting?.homeKey,
            memberKeys: primaryExisting?.memberKeys ?? [],
            file: primaryFile,
            files: mergedFiles,
            lockedTMDBMovieID: primaryExisting?.lockedTMDBMovieID ?? lockedMovieID,
            lockedTMDBTVSeriesID: primaryExisting?.lockedTMDBTVSeriesID ?? lockedTVID,
            isUserLocked: (primaryExisting?.isUserLocked ?? false) || isUserLocked,
            matchedTitle: matchedTitle ?? primaryExisting?.matchedTitle,
            matchedYear: matchedYear ?? primaryExisting?.matchedYear,
            posterFile: primaryExisting?.posterFile ?? posterFile,
            posterURL: posterURL ?? primaryExisting?.posterURL,
            provider: provider ?? primaryExisting?.provider,
            providerID: providerID ?? primaryExisting?.providerID,
            manualPlacement: primaryExisting?.manualPlacement,
            placementNote: primaryExisting?.placementNote,
            descriptor: descriptor,
            unitFolderName: unit.folderName,
            unitCompositeKey: unit.compositeKey,
            suggestedCandidates: suggestedCandidates
        )
    }

    /// Launches unified online unit resolution once off-main offline state, anchor TMDB state, and
    /// `seriesMovieCandidates` (for non-role film-like units) have settled, sharing one per-page budget (A1, S2, S3, S6).
    private func requestOnlineUnitResolutionsIfNeeded(
        offline: SeriesUnitResolver.OfflineResolutionOutput,
        anchor: SeriesUnitResolver.AnchorContext,
        movieCandidates: [TMDBMovieCandidate]
    ) {
        guard fixture == nil,
              unitOfflineStateLoaded,
              historyOn,
              !offline.needsCompositeSearch.isEmpty else { return }
        if let drive {
            guard drive.allowsOnlineLookup() else { return }
        } else if let home {
            guard home.preferences.value.allowsOnlinePosterMatching, mayLoadOnline(runGeneration) else { return }
        } else {
            return
        }
        if enrichment == nil || enrichment == .loading { return }
        let waitingForMovies = requestedMovieCandidates && !movieCandidatesSettled
        let eligible = offline.needsCompositeSearch.filter { unit in
            guard !requestedOnlineUnitKeys.contains(unit.key) else { return false }
            if unit.classification == .filmLike && unit.roleWord == nil && waitingForMovies { return false }
            return true
        }
        let remainingUnitSlots = max(0, SeriesUnitResolver.maxUnitsPerPageOpen - requestedOnlineUnitKeys.count)
        guard remainingUnitSlots > 0, !eligible.isEmpty else { return }
        let batch = Array(eligible.prefix(remainingUnitSlots))
        for unit in batch { requestedOnlineUnitKeys.insert(unit.key) }

        var batchOffline = offline
        batchOffline.needsCompositeSearch = batch
        let budget = unitResolutionBudget
        let preloadedRelations = loadedAnchorBangumiRelations
        let currentFilmDetails = filmDetails

        let generation = runGeneration
        let previous = unitResolutionTask
        let task = Task { [weak self] in
            if let previous { await previous.value }
            guard !Task.isCancelled, let self, self.runGeneration == generation else { return }
            let output: SeriesUnitResolver.OnlineResolutionOutput
            if let drive = self.drive {
                output = await drive.resolveUnitsOnline(
                    batchOffline,
                    anchor,
                    movieCandidates,
                    currentFilmDetails,
                    preloadedRelations,
                    budget
                )
            } else if let service = self.home?.titleDetail, self.mayLoadOnline(generation) {
                output = await service.resolveUnitsOnline(
                    offline: batchOffline,
                    anchor: anchor,
                    movieCandidates: movieCandidates,
                    movieDetails: currentFilmDetails,
                    preloadedBangumiRelations: preloadedRelations,
                    budget: budget
                )
            } else {
                return
            }
            guard self.mayLoadOnline(generation) else { return }
            if !output.loadedBangumiRelations.isEmpty {
                self.loadedAnchorBangumiRelations = output.loadedBangumiRelations
            }
            var changed = false
            for (k, v) in output.resolved {
                self.onlineUnitResolutions[k] = v
                changed = true
            }
            for (k, cands) in output.suggestedCandidates where !cands.isEmpty {
                self.onlineUnitSuggestedCandidates[k] = cands
                changed = true
            }
            if changed {
                await self.refreshUnitOfflineStateOffMain()
                guard !Task.isCancelled, self.runGeneration == generation else { return }
                self.recomputeSeriesFilmsAndLengthRules()
            }
        }
        unitResolutionTask = task
        children.append(task)
    }

    private func requestMovieCandidatesIfNeeded(
        episodes: [TitleDetailFile],
        films: [TitleDetailMemberFilm],
        hasUnresolvedFilmUnit: Bool = false,
        medianEpisodeSeconds: Double?,
        seriesYear: Int?,
        seriesFacts: PosterContentFacts?
    ) {
        guard fixture == nil, !requestedMovieCandidates, mayLoadOnline(runGeneration), let details = tmdb else { return }
        let hasUnmatchedFilm = films.contains { $0.lockedTMDBMovieID == nil && $0.lockedTMDBTVSeriesID == nil }
        // Only search for episode outliers once a long duration is actually known — never for ordinary series with unknown-duration extras.
        let hasKnownOutlierEpisode: Bool = {
            let threshold = medianEpisodeSeconds.map { SeriesFilmMatcher.filmLengthThreshold(medianEpisodeSeconds: $0) }
                ?? SeriesFilmMatcher.minimumFilmSeconds
            return episodes.contains { file in
                file.manualPlacement == nil && !TitleDetailFormat.isRange(file) && file.duration >= threshold
            }
        }()
        guard hasUnmatchedFilm || hasKnownOutlierEpisode || hasUnresolvedFilmUnit else { return }
        // Only the series' TMDB title (and original title) is ever sent — never a file or folder name (Decision 5).
        let searchTitles = [details.title, details.originalTitle].compactMap { $0 }.filter { !$0.isEmpty }
        guard !searchTitles.isEmpty else { return }

        if let drive {
            guard drive.allowsOnlineLookup(),
                  let tmdbID = driveAnchorProviderID ?? cachedUnitOfflineState.anchorProviderID,
                  (driveAnchorProvider ?? cachedUnitOfflineState.anchorProvider) == ArtworkService.tmdb.rawValue,
                  TMDBClient.validDetailProviderID(tmdbID) else { return }
            requestedMovieCandidates = true
            let generation = runGeneration
            let number = begin(.movieSearch)
            let task = Task { [weak self] in
                defer {
                    if !Task.isCancelled, let self, self.runGeneration == generation, !self.movieCandidatesSettled {
                        self.movieCandidatesSettled = true
                        self.recomputeSeriesFilmsAndLengthRules()
                    }
                    self?.end(.movieSearch, number)
                }
                let candidates = await drive.seriesMovieCandidates(tmdbID, searchTitles, seriesYear, seriesFacts)
                guard !Task.isCancelled, let self, self.runGeneration == generation else { return }
                self.movieCandidates = candidates
                self.movieCandidatesSettled = true
                self.recomputeSeriesFilmsAndLengthRules()
            }
            movieCandidatesTask = task
            children.append(task)
            return
        }

        guard let service = home?.titleDetail, let title else { return }
        requestedMovieCandidates = true
        let generation = runGeneration
        let number = begin(.movieSearch)
        let task = Task { [weak self] in
            defer {
                if !Task.isCancelled, let self, self.runGeneration == generation, !self.movieCandidatesSettled {
                    self.movieCandidatesSettled = true
                    self.recomputeSeriesFilmsAndLengthRules()
                }
                self?.end(.movieSearch, number)
            }
            guard self?.mayLoadOnline(generation) == true else { return }
            for await state in service.seriesMovieCandidates(
                for: title,
                seriesTitles: searchTitles,
                seriesYear: seriesYear,
                seriesFacts: seriesFacts
            ) {
                guard let self, self.mayLoadOnline(generation) else { break }
                switch state {
                case .ready(let candidates, let freshness):
                    self.movieCandidates = candidates
                    if freshness != .refreshing { self.movieCandidatesSettled = true }
                    self.recomputeSeriesFilmsAndLengthRules()
                case .unavailable, .none:
                    self.movieCandidatesSettled = true
                    self.recomputeSeriesFilmsAndLengthRules()
                case .loading:
                    break
                }
            }
        }
        movieCandidatesTask = task
        children.append(task)
    }

    private func requestSeason0ForLengthIfNeeded(episodes: [TitleDetailFile]) {
        guard fixture == nil, drive == nil, let seasons = tmdb?.seasons,
              seasons.contains(where: { $0.seasonNumber == 0 }) else { return }
        let hasUndecidedWithDuration = episodes.contains { file in
            file.manualPlacement == nil && !file.isSpecialGroupMember
                && file.episode == nil && file.fractionalEpisode == nil
                && file.duration > 0 && !TitleDetailFormat.isRange(file)
        }
        if hasUndecidedWithDuration {
            requestSeason(0)
        }
    }

    private func requestSelectedFilmAssetsIfNeeded() {
        guard fixture == nil, (home != nil || drive != nil) else { return }
        let generation = runGeneration
        // Decode local poster files (or non-TMDB remote poster URLs such as Bangumi fallback) for member films.
        for film in sortedFilms {
            if let home, let posterFile = film.posterFile,
               filmLocalPosters[film.id] == nil,
               requestedFilmPosterFiles.insert(film.id).inserted {
                let number = begin(.filmPoster(film.id))
                children.append(Task { [weak self] in
                    defer { self?.end(.filmPoster(film.id), number) }
                    guard let image = await home.posters.image(at: posterFile, pixelWidth: FlayerMetrics.posterPixelWidth),
                          !Task.isCancelled, let self, self.runGeneration == generation else { return }
                    self.filmLocalPosters[film.id] = image
                    self.regrade()
                })
            } else if film.posterFile == nil,
                      let posterURL = film.posterURL,
                      let provider = film.provider, provider != ArtworkService.tmdb.rawValue,
                      filmLocalPosters[film.id] == nil,
                      requestedFilmPosterFiles.insert(film.id).inserted {
                let number = begin(.filmPoster(film.id))
                children.append(Task { [weak self] in
                    defer { self?.end(.filmPoster(film.id), number) }
                    guard let self else { return }
                    let image: NSImage?
                    if let service = self.home?.titleDetail {
                        guard self.mayLoadOnline(generation) else { return }
                        image = await service.remotePosterImage(url: posterURL, provider: provider, pixelWidth: FlayerMetrics.posterPixelWidth)
                    } else if let drive = self.drive {
                        image = await drive.lookupImage(DriveArtworkRef(provider: provider, id: "url:" + posterURL.absoluteString))
                    } else {
                        image = nil
                    }
                    guard let image, self.mayLoadOnline(generation) else { return }
                    self.filmLocalPosters[film.id] = image
                    self.regrade()
                })
            }
            if let match = filmMatches[film.id] {
                if selectedSeason == .films, let poster = match.candidate?.poster {
                    request(poster, width: FlayerMetrics.posterPixelWidth)
                }
                if selectedSeason == .films || (film.lockedTMDBMovieID != nil && match.candidate == nil) {
                    requestMovieDetails(movieID: match.tmdbMovieID)
                }
            } else if let tvID = film.lockedTMDBTVSeriesID, selectedSeason == .films {
                requestTVFilmDetails(tvID: tvID)
            }
        }
        // Load full details, poster, backdrop, and cast portraits for the selected film when `剧场版` is active.
        if selectedSeason == .films, let film = selectedFilm {
            // Its own picture, whatever TMDB knows about it.
            if home != nil, let frame = film.file.frameThumbnailFile { requestFrame(frame) }
            if let match = filmMatches[film.id] {
                requestMovieDetails(movieID: match.tmdbMovieID)
                if let details = filmDetails[match.tmdbMovieID] {
                    loadFilmArt(details)
                } else if let backdrop = match.candidate?.backdrop {
                    request(backdrop, width: FlayerMetrics.detailBackdropPixelWidth)
                }
            } else if let tvID = film.lockedTMDBTVSeriesID {
                requestTVFilmDetails(tvID: tvID)
                if let details = filmTVDetails[tvID] {
                    loadFilmArt(details)
                }
            }
        }
    }

    private func requestTVFilmDetails(tvID: String) {
        guard fixture == nil, mayLoadOnline(runGeneration),
              TMDBClient.validDetailProviderID(tvID),
              requestedTVFilmDetails.insert(tvID).inserted else { return }
        let generation = runGeneration
        if let drive {
            let number = begin(.tvFilm(tvID))
            let task = Task { [weak self] in
                defer { self?.end(.tvFilm(tvID), number) }
                guard let details = await drive.relatedTVDetails(tvID),
                      !Task.isCancelled, let self, self.runGeneration == generation else { return }
                self.filmTVDetails[tvID] = details
                self.loadFilmArt(details)
                self.recomputeSeriesFilmsAndLengthRules()
            }
            children.append(task)
            return
        }
        guard let service = home?.titleDetail else { return }
        let number = begin(.tvFilm(tvID))
        let task = Task { [weak self] in
            defer { self?.end(.tvFilm(tvID), number) }
            guard self?.mayLoadOnline(generation) == true else { return }
            for await state in service.tvDetails(tvID: tvID) {
                guard let self, self.mayLoadOnline(generation) else { break }
                if case .ready(let details, _) = state {
                    self.filmTVDetails[tvID] = details
                    self.loadFilmArt(details)
                    self.recomputeSeriesFilmsAndLengthRules()
                }
            }
        }
        children.append(task)
    }

    /// A drive may decline a lookup for three different privacy reasons. None is a failed request.
    private var relatedLookupsAllowed: Bool {
        guard let drive else { return true }
        return drive.historyOn() && drive.allowsOnlineLookup()
    }

    /// If consent changes mid-request, leave the group retryable rather than recording an online failure.
    private func mayRequestRelatedDetails(_ key: String) -> Bool {
        guard !relatedLookupsAllowed else { return true }
        if relatedDetails[key] == nil {
            requestedRelatedDetails.remove(key)
            if relatedEnrichments[key] != nil { relatedEnrichments[key] = nil }
        }
        return false
    }

    /// Lazily fetches TMDB title + season data for a `.related(key:)` group ONLY when the user selects it AND
    /// the group is a TMDB TV match (`group.canFetchTMDBTVData`, S3). Non-TMDB matches (e.g. Bangumi) load only
    /// their local/remote poster with ZERO `/3/tv/<id>` requests.
    private func requestRelatedSeriesDataIfNeeded(for key: String) {
        guard fixture == nil, (home != nil || drive != nil), mayRequestRelatedDetails(key),
              let group = local.relatedGroup(for: key) else { return }
        let generation = runGeneration
        if let home, let posterFile = group.posterFile,
           relatedLocalPosters[key] == nil,
           requestedRelatedPosterFiles.insert(key).inserted {
            let number = begin(.relatedPoster(key))
            children.append(Task { [weak self] in
                defer { self?.end(.relatedPoster(key), number) }
                guard let image = await home.posters.image(at: posterFile, pixelWidth: FlayerMetrics.posterPixelWidth),
                      !Task.isCancelled, let self, self.runGeneration == generation else { return }
                self.relatedLocalPosters[key] = image
                self.regrade()
            })
        } else if group.posterFile == nil,
                  let posterURL = group.posterURL,
                  let provider = group.provider, provider != ArtworkService.tmdb.rawValue,
                  relatedLocalPosters[key] == nil,
                  requestedRelatedPosterFiles.insert(key).inserted {
            let number = begin(.relatedPoster(key))
            children.append(Task { [weak self] in
                defer { self?.end(.relatedPoster(key), number) }
                guard let self else { return }
                let image: NSImage?
                if let service = self.home?.titleDetail {
                    guard self.mayLoadOnline(generation) else { return }
                    image = await service.remotePosterImage(url: posterURL, provider: provider, pixelWidth: FlayerMetrics.posterPixelWidth)
                } else if let drive = self.drive {
                    guard self.relatedLookupsAllowed else {
                        self.requestedRelatedPosterFiles.remove(key)
                        return
                    }
                    image = await drive.lookupImage(DriveArtworkRef(provider: provider, id: "url:" + posterURL.absoluteString))
                    guard self.runGeneration == generation, !Task.isCancelled else { return }
                    guard self.relatedLookupsAllowed else {
                        self.requestedRelatedPosterFiles.remove(key)
                        return
                    }
                } else {
                    image = nil
                }
                guard let image, self.mayLoadOnline(generation) else { return }
                self.relatedLocalPosters[key] = image
                self.regrade()
            })
        }
        guard mayLoadOnline(generation), group.canFetchTMDBTVData,
              let tvID = group.tmdbSeriesID,
              TMDBClient.validDetailProviderID(tvID) else { return }
        if requestedRelatedDetails.insert(key).inserted {
            if let drive {
                let number = begin(.related(key))
                let task = Task { [weak self] in
                    defer { self?.end(.related(key), number) }
                    guard let self, !Task.isCancelled, self.runGeneration == generation, self.mayRequestRelatedDetails(key) else { return }
                    self.relatedEnrichments[key] = .loading
                    let result = await drive.relatedTVDetails(tvID)
                    guard !Task.isCancelled, self.runGeneration == generation, self.mayRequestRelatedDetails(key) else { return }
                    if let details = result {
                        self.relatedEnrichments[key] = .ready(details, freshness: .fresh)
                        self.relatedDetails[key] = details
                        if let poster = details.poster { self.request(poster, width: FlayerMetrics.posterPixelWidth) }
                        if let backdrop = details.backdrop { self.request(backdrop, width: FlayerMetrics.detailBackdropPixelWidth) }
                        for member in TitleDetailCast.items(details) {
                            if let profile = member.profile { self.request(profile, width: FlayerMetrics.detailProfilePixelWidth) }
                        }
                        self.requestRelatedSeasons(for: group, tvID: tvID, originalLanguage: details.originalLanguage)
                        self.regrade()
                    } else {
                        self.relatedEnrichments[key] = .unavailable
                    }
                }
                relatedDetailTasks[key] = task
                children.append(task)
                return
            }
            guard let service = home?.titleDetail else { return }
            let number = begin(.related(key))
            let task = Task { [weak self] in
                defer { self?.end(.related(key), number) }
                guard self?.mayLoadOnline(generation) == true else { return }
                for await state in service.tvDetails(tvID: tvID) {
                    guard let self, self.mayLoadOnline(generation) else { break }
                    self.relatedEnrichments[key] = state
                    if case .ready(let details, _) = state {
                        self.relatedDetails[key] = details
                        if let poster = details.poster {
                            self.request(poster, width: FlayerMetrics.posterPixelWidth)
                        }
                        if let backdrop = details.backdrop {
                            self.request(backdrop, width: FlayerMetrics.detailBackdropPixelWidth)
                        }
                        for member in TitleDetailCast.items(details) {
                            if let profile = member.profile {
                                self.request(profile, width: FlayerMetrics.detailProfilePixelWidth)
                            }
                        }
                        self.requestRelatedSeasons(for: group, tvID: tvID, originalLanguage: details.originalLanguage)
                        self.regrade()
                    }
                }
            }
            relatedDetailTasks[key] = task
            children.append(task)
        } else {
            requestRelatedSeasons(for: group, tvID: tvID, originalLanguage: relatedDetails[key]?.originalLanguage)
        }
    }

    private func requestRelatedSeasons(for group: TitleDetailRelatedSeries, tvID: String, originalLanguage: String?) {
        guard fixture == nil, (home != nil || drive != nil), relatedLookupsAllowed, mayLoadOnline(runGeneration) else { return }
        var seasonNumbers = Set(group.episodes.compactMap(\.season).filter { $0 > 0 })
        if seasonNumbers.isEmpty { seasonNumbers.insert(1) }
        let generation = runGeneration
        for seasonNumber in seasonNumbers.sorted() {
            guard requestedRelatedSeasons[group.key, default: []].insert(seasonNumber).inserted else { continue }
            if let drive {
                let task = Task { [weak self] in
                    guard let self, !Task.isCancelled, self.runGeneration == generation else { return }
                    guard self.relatedLookupsAllowed else {
                        self.requestedRelatedSeasons[group.key]?.remove(seasonNumber)
                        return
                    }
                    let result = await drive.relatedTVSeason(tvID, seasonNumber, originalLanguage)
                    guard !Task.isCancelled, self.runGeneration == generation else { return }
                    guard self.relatedLookupsAllowed else {
                        self.requestedRelatedSeasons[group.key]?.remove(seasonNumber)
                        return
                    }
                    guard let season = result else { return }
                    var map = self.relatedSeasonData[group.key] ?? [:]
                    map[seasonNumber] = season
                    self.relatedSeasonData[group.key] = map
                    for episode in season.episodes {
                        if let still = episode.still {
                            self.request(still, width: FlayerMetrics.detailStillPixelWidth)
                        }
                    }
                }
                relatedSeasonTasks[group.key, default: [:]][seasonNumber] = task
                children.append(task)
                continue
            }
            guard let service = home?.titleDetail else { continue }
            let task = Task { [weak self] in
                guard self?.mayLoadOnline(generation) == true else { return }
                for await state in service.tvSeasonDetails(tvID: tvID, seasonNumber: seasonNumber, originalLanguage: originalLanguage) {
                    guard let self, self.mayLoadOnline(generation) else { break }
                    if case .ready(let season, _) = state {
                        var map = self.relatedSeasonData[group.key] ?? [:]
                        map[seasonNumber] = season
                        self.relatedSeasonData[group.key] = map
                        for episode in season.episodes {
                            if let still = episode.still {
                                self.request(still, width: FlayerMetrics.detailStillPixelWidth)
                            }
                        }
                    }
                }
            }
            relatedSeasonTasks[group.key, default: [:]][seasonNumber] = task
            children.append(task)
        }
    }

    private func requestSelectedCollectionPartAssetsIfNeeded() {
        guard fixture == nil, drive == nil, local.isCollection, let home else { return }
        let generation = runGeneration
        for part in collectionParts {
            if let posterFile = part.film.posterFile,
               filmLocalPosters[part.id] == nil,
               requestedFilmPosterFiles.insert(part.id).inserted {
                let number = begin(.filmPoster(part.id))
                children.append(Task { [weak self] in
                    defer { self?.end(.filmPoster(part.id), number) }
                    guard let image = await home.posters.image(at: posterFile, pixelWidth: FlayerMetrics.posterPixelWidth),
                          !Task.isCancelled, let self, self.runGeneration == generation else { return }
                    self.filmLocalPosters[part.id] = image
                    self.regrade()
                })
            }
        }
        if let part = selectedCollectionPart {
            if let movieID = part.tmdbMovieID {
                requestMovieDetails(movieID: movieID)
                if let details = filmDetails[movieID] {
                    loadFilmArt(details)
                }
            }
            if let frame = part.playbackFile.frameThumbnailFile {
                requestFrame(frame)
            }
        }
    }

    private func requestMovieDetails(movieID: String) {
        guard fixture == nil, mayLoadOnline(runGeneration),
              TMDBClient.validDetailProviderID(movieID),
              requestedMovieDetails.insert(movieID).inserted else { return }
        let generation = runGeneration
        if let drive {
            let number = begin(.movie(movieID))
            let task = Task { [weak self] in
                defer { self?.end(.movie(movieID), number) }
                self?.filmEnrichments[movieID] = .loading
                let details = await drive.movieDetails(movieID)
                guard !Task.isCancelled, let self, self.runGeneration == generation else { return }
                if let details {
                    self.filmDetails[movieID] = details
                    self.filmEnrichments[movieID] = .ready(details, freshness: .fresh)
                    self.loadFilmArt(details)
                } else {
                    self.filmEnrichments[movieID] = .unavailable
                }
                self.settledMovieDetails.insert(movieID)
                self.recomputeSeriesFilmsAndLengthRules()
            }
            movieDetailTasks[movieID] = task
            children.append(task)
            return
        }
        guard let service = home?.titleDetail else { return }
        let number = begin(.movie(movieID))
        let task = Task { [weak self] in
            defer { self?.end(.movie(movieID), number) }
            guard self?.mayLoadOnline(generation) == true else { return }
            for await state in service.movieDetails(movieID: movieID) {
                guard let self, self.mayLoadOnline(generation) else { break }
                self.filmEnrichments[movieID] = state
                switch state {
                case .ready(let details, let freshness):
                    self.filmDetails[movieID] = details
                    self.loadFilmArt(details)
                    if freshness != .refreshing {
                        self.settledMovieDetails.insert(movieID)
                    }
                    self.recomputeSeriesFilmsAndLengthRules()
                case .unavailable, .none:
                    self.settledMovieDetails.insert(movieID)
                    self.recomputeSeriesFilmsAndLengthRules()
                case .loading:
                    break
                }
            }
            guard !Task.isCancelled, let self, self.runGeneration == generation else { return }
            if !self.settledMovieDetails.contains(movieID) {
                self.settledMovieDetails.insert(movieID)
                self.recomputeSeriesFilmsAndLengthRules()
            }
        }
        movieDetailTasks[movieID] = task
        children.append(task)
    }

    private func loadFilmArt(_ details: TMDBTitleDetails) {
        if let poster = details.poster {
            request(poster, width: FlayerMetrics.posterPixelWidth)
        }
        if let backdrop = details.backdrop {
            request(backdrop, width: FlayerMetrics.detailBackdropPixelWidth)
        }
        let isSelectedCollectionPart = local.isCollection
            && selectedCollectionPart?.tmdbMovieID != nil
            && selectedCollectionPartDetails == details
        if (selectedSeason == .films && selectedFilmMatch?.tmdbMovieID != nil) || isSelectedCollectionPart {
            for member in TitleDetailCast.items(details) {
                if let profile = member.profile {
                    request(profile, width: FlayerMetrics.detailProfilePixelWidth)
                }
            }
        }
    }

    /// Bounded duration probe (at most 2 concurrent, capped per page, cached across reopens, cancelled on page close,
    /// never starts QuarkFS) for files whose duration is unknown and that have candidates or season-0 data to match against (Decision 3).
    private func requestDurationProbesIfNeeded(
        episodes: [TitleDetailFile],
        films: [TitleDetailMemberFilm],
        matches: [String: SeriesFilmMatcher.FilmMatchResult],
        filteredCandidates: [TMDBMovieCandidate]
    ) {
        guard fixture == nil, drive == nil, historyOn, let home,
              home.preferences.value.allowsOnlinePosterMatching else { return }
        let hasCandidates = !filteredCandidates.isEmpty
        let hasSeason0 = !(seasonData[0]?.episodes.isEmpty ?? true)
        guard hasCandidates || hasSeason0 else { return }

        var urlsToProbe: [URL] = []
        func consider(_ url: URL) {
            guard requestedDurationProbePaths.count < Self.maximumDurationProbes else { return }
            guard !home.titleDetail.hasCachedDurationProbe(for: url) else { return }
            let key = TitleDetailFolderDiscoverer.normalizedPath(for: url)
            if requestedDurationProbePaths.insert(key).inserted {
                urlsToProbe.append(url)
            }
        }

        // Undecided non-manually-placed episode files with unknown duration (only when candidates or season-0 data exist).
        for file in episodes {
            guard file.manualPlacement == nil, file.duration <= 0,
                  file.episode == nil, file.fractionalEpisode == nil,
                  !file.isSpecialGroupMember, !TitleDetailFormat.isRange(file) else { continue }
            consider(file.url)
        }
        // Unmatched films with unknown duration (only when candidate movies exist).
        if hasCandidates {
            for film in films where matches[film.id] == nil && film.file.duration <= 0 {
                consider(film.file.url)
            }
        }
        guard !urlsToProbe.isEmpty else { return }
        let generation = runGeneration
        let service = home.titleDetail
        let previousTask = durationProbeTask
        let task = Task { [weak self] in
            if let previousTask { await previousTask.value }
            guard !Task.isCancelled else { return }
            let maxConcurrent = 2
            await withTaskGroup(of: (String, Double?).self) { group in
                var index = 0
                func enqueueNext() {
                    guard index < urlsToProbe.count, !Task.isCancelled else { return }
                    let url = urlsToProbe[index]
                    let key = TitleDetailFolderDiscoverer.normalizedPath(for: url)
                    index += 1
                    group.addTask {
                        guard !Task.isCancelled else { return (key, nil) }
                        let duration = await service.probeDuration(for: url)
                        return (key, duration)
                    }
                }
                for _ in 0..<min(maxConcurrent, urlsToProbe.count) { enqueueNext() }
                while let (key, duration) = await group.next() {
                    guard !Task.isCancelled, let self, self.runGeneration == generation else {
                        group.cancelAll()
                        break
                    }
                    if let duration, duration > 0 {
                        self.probedDurations[key] = duration
                        self.recomputeSeriesFilmsAndLengthRules()
                    }
                    enqueueNext()
                }
            }
        }
        durationProbeTask = task
        children.append(task)
    }

    func stop() {
        runGeneration &+= 1
        localReloadGeneration &+= 1
        localReloadTask?.cancel()
        localReloadTask = nil
        missingTask?.cancel()
        missingTask = nil
        localDurationRepairTask?.cancel()
        localDurationRepairTask = nil
        durationProbeTask?.cancel()
        durationProbeTask = nil
        seasonLoadTasks = [:]
        movieCandidatesTask = nil
        movieDetailTasks = [:]
        unitResolutionTask?.cancel()
        unitResolutionTask = nil
        relatedDetailTasks = [:]
        relatedSeasonTasks = [:]
        pulseTask?.cancel()
        pulseTask = nil
        stopDriveWork()
        for picture in driveRowPictures.values { picture.disappear() }
        driveRowPictures = [:]
        cachedSpecialMatches = nil
    }

    private func stopDriveWork() {
        for task in children { task.cancel() }
        children = []
        fetching.removeAll()
        driveUnitDiscoveryTask?.cancel()
        driveUnitDiscoveryTask = nil
        driveWatchRefreshTask?.cancel()
        driveWatchRefreshTask = nil
        unitResolutionTask?.cancel()
        unitResolutionTask = nil
        movieCandidatesTask?.cancel()
        movieCandidatesTask = nil
        cancelDriveLookup()
        driveRunStarted = false
        driveLookupKey = nil
    }

    /// Resets non-online episode-row pictures in place so online stills appear when lookup becomes allowed without reopening the page (consent:N4).
    func resetDriveRowPicturesForOnlineLookup() {
        for picture in driveRowPictures.values {
            if case .picture(let pic) = picture.state, pic.kind == .onlineStill || pic.kind == .onlineBackdrop { continue }
            picture.reset()
        }
    }

    private func cancelDriveLookup() {
        driveLookupTask?.cancel()
        driveLookupTask = nil
        for task in driveLookupImageTasks { task.cancel() }
        driveLookupImageTasks = []
    }

    private func lookupKey(for drive: DriveDetailBinding) -> DriveLookupKey {
        DriveLookupKey(query: drive.query, season: drive.season, isSeries: drive.local.kind == .series)
    }

    /// Per-row picture model for a drive detail episode row (250 ms rule, shared 60-request gate, cancel and drop decoded image on disappear).
    func drivePicture(for fileID: Int64, order: Int) -> DriveTilePicture? {
        guard fixture == nil, let drive else { return nil }
        if let existing = driveRowPictures[fileID] { return existing }
        guard let file = local.files.first(where: { $0.id == fileID }),
              let model = drive.rowPicture(file, order) else { return nil }
        driveRowPictures[fileID] = model
        return model
    }

    private func setPoster(_ image: NSImage) {
        poster = image
        regrade()
    }

    private func setBackdrop(_ image: NSImage?, isOnline: Bool = false) {
        backdrop = image
        backdropIsOnline = isOnline
        regrade()
    }

    private var activeBackdropGroundSource: NSImage? {
        if local.isCollection, let part = selectedCollectionPart {
            if let img = selectedCollectionPartDetails?.backdrop.flatMap({ images[$0] }) {
                return img
            }
            if let frame = part.playbackFile.frameThumbnailFile.flatMap({ frames[$0] }) {
                return frame
            }
            if let img = selectedCollectionPartPoster {
                return img
            }
        }
        if selectedSeason == .films, let film = selectedFilm {
            if let img = (selectedFilmDetails?.backdrop ?? selectedFilmMatch?.candidate?.backdrop).flatMap({ images[$0] }) {
                return img
            }
            if let img = filmPosterImage(for: film) {
                return img
            }
        }
        if case .related(let key)? = selectedSeason {
            if let img = relatedDetails[key]?.backdrop.flatMap({ images[$0] }) {
                return img
            }
            if let img = relatedDetails[key]?.poster.flatMap({ images[$0] }) ?? relatedLocalPosters[key] {
                return img
            }
        }
        return tmdbBackdrop ?? backdrop ?? poster
    }

    /// The ground of the card is the graded, blurred copy of the active backdrop, else the local frame, else the poster.
    private func regrade() {
        guard fixture == nil, let source = activeBackdropGroundSource, source !== gradedSource else { return }
        gradedSource = source
        children.append(Task { [weak self] in
            let result = await HomeBackdrop.prepareOffMain(source)
            guard !Task.isCancelled, let self, self.gradedSource === source else { return }
            withAnimation(FlayerMotion.optional(FlayerMotion.standard, reduceMotion: FlayerAccessibility.reduceMotion)) { self.graded = result }
        })
    }

    private func loadArt(_ details: TMDBTitleDetails) {
        if let backdrop = details.backdrop {
            children.append(Task { [weak self] in
                guard let self, let image = await self.fetch(backdrop, width: FlayerMetrics.detailBackdropPixelWidth), !Task.isCancelled, self.ownerAllowsLookup() else { return }
                withAnimation(FlayerMotion.optional(FlayerMotion.standard, reduceMotion: FlayerAccessibility.reduceMotion)) { self.tmdbBackdrop = image }
                self.regrade()
            })
        }
        // The wall's poster wins; TMDB's only stands in when the wall has none.
        if poster == nil, let remote = details.poster {
            children.append(Task { [weak self] in
                guard let self, let image = await self.fetch(remote, width: FlayerMetrics.posterPixelWidth), self.poster == nil, !Task.isCancelled, self.ownerAllowsLookup() else { return }
                self.setPoster(image)
            })
        }
        for member in TitleDetailCast.items(details) {
            if let profile = member.profile { request(profile, width: FlayerMetrics.detailProfilePixelWidth) }
        }
        // Request the selected season's poster if TMDB gave one in season summaries.
        requestSelectedSeasonPoster()
    }

    private func requestSelectedSeasonPoster() {
        guard fixture == nil, !local.isDrive, local.kind == .series, let id = selectedSeason,
              let number = id.seasonNumber else { return }
        if let poster = seasonData[number]?.poster ?? tmdb?.seasons.first(where: { $0.seasonNumber == number })?.poster {
            request(poster, width: FlayerMetrics.posterPixelWidth)
        }
    }

    /// A picture of the TMDB payload for a row or an avatar, requested once; it arrives in `images`.
    func request(_ image: TMDBDetailImage, width: Int) {
        guard fixture == nil, mayLoadOnline(runGeneration), requestedImages.insert(image).inserted else { return }
        let number = begin(.image(image))
        children.append(Task { [weak self] in
            defer { self?.end(.image(image), number) }
            guard let self, let decoded = await self.fetch(image, width: width), !Task.isCancelled, self.ownerAllowsLookup() else { return }
            withAnimation(FlayerMotion.optional(FlayerMotion.standard, reduceMotion: FlayerAccessibility.reduceMotion)) { self.images[image] = decoded }
            self.regrade()
        })
    }

    /// The frame of a local file (an episode or film row's still when TMDB has none), decoded or extracted off the main actor.
    func requestFrame(_ url: URL, width: Int = FlayerMetrics.detailStillPixelWidth) {
        if let drive { requestDriveFrame(url, drive: drive); return }
        guard fixture == nil, let home, requestedFrames.insert(url).inserted else { return }
        let number = begin(.frame(url))
        children.append(Task { [weak self] in
            defer { self?.end(.frame(url), number) }
            guard let decoded = await home.titleDetail.localFrame(for: url, pixelWidth: width), !Task.isCancelled else { return }
            self?.frames[url] = decoded
        })
    }

    /// Resolves the best ready `NSImage` for a film file row following 070-decision §6's priority order:
    /// matched 16:9 backdrop -> extracted frame (local thumbnail cache or drive picture) -> poster -> nil.
    func fileRowImage(for row: TitleDetailFiles.Row, posterOverride: NSImage? = nil) -> NSImage? {
        if let still = row.still, let image = images[still] {
            return image
        }
        if row.isDrive {
            if let picture = drivePicture(for: row.id, order: row.order),
               let image = picture.image {
                return image
            }
        } else if let frameURL = row.localFrame, let image = frames[frameURL] {
            return image
        }
        return posterOverride ?? poster
    }

    private func fetch(_ image: TMDBDetailImage, width: Int) async -> NSImage? {
        if let drive {
            let ref = DriveArtworkRef(provider: ArtworkService.tmdb.rawValue, id: "\(image.kind.rawValue):\(image.path)")
            return await drive.lookupImage(ref)
        }
        let generation = runGeneration
        guard let service = home?.titleDetail, let title, mayLoadOnline(generation) else { return nil }
        let decoded = await service.onlineImage(image, for: title, pixelWidth: width)
        return mayLoadOnline(generation) ? decoded : nil
    }

    // MARK: Seasons

    private static func manualSpecialMatches(from files: [TitleDetailFile]) -> [Int64: Int] {
        var result: [Int64: Int] = [:]
        for file in files {
            if let ref = file.manualPlacement?.tmdbRef, let epNumber = Int(ref), epNumber >= 0 {
                result[file.id] = epNumber
            }
        }
        return result
    }

    /// Memoized Season 0 matching for Home `.specials` rows, keyed by the specials files and `seasonData[0]`
    /// so unrelated `@Published` updates (stills, missing-file checks, backdrop grading) reuse the previous match.
    func specialMatches(for group: TitleDetailSeason) -> [Int64: TMDBEpisodeDetails] {
        guard !local.isDrive, group.id == .specials, let season = seasonData[0] else {
            return [:]
        }
        let expectedCount = tmdb?.seasons.first(where: { $0.seasonNumber == 0 })?.episodeCount
        let tmdbTitles = [tmdb?.title, tmdb?.originalTitle].compactMap { $0 }
        let seriesTitles = ([local.displayTitle] + tmdbTitles).filter { !$0.isEmpty }
        let median = medianEpisodeSeconds
        let fileKeys = group.episodes.map {
            SpecialFileMatchKey(
                id: $0.id, episode: $0.episode, episodeEnd: $0.episodeEnd,
                fractionalEpisode: $0.fractionalEpisode, specialTag: $0.specialTag,
                episodeTitle: $0.episodeTitle, duration: $0.duration,
                manualTMDBRef: $0.manualPlacement?.tmdbRef
            )
        }
        let key = SpecialMatchCacheKey(
            files: fileKeys,
            season: season,
            expectedSeasonCount: expectedCount,
            seriesTitles: seriesTitles,
            medianEpisodeSeconds: median
        )
        if let cached = cachedSpecialMatches, cached.key == key {
            return cached.result
        }
        specialMatchComputations += 1
        let manualMap = Self.manualSpecialMatches(from: group.episodes)
        let result = TitleDetailSpecialMatcher.match(
            files: group.episodes,
            episodes: season.episodes,
            expectedSeasonCount: expectedCount,
            seriesTitles: seriesTitles,
            medianEpisodeSeconds: median,
            manualMatches: manualMap
        )
        cachedSpecialMatches = (key, result)
        return result
    }

    func select(season id: TitleDetailSeason.ID) {
        selectedSeason = id
        requestSeasonForSelection()
        if id == .films {
            requestSelectedFilmAssetsIfNeeded()
        } else if case .related(let key) = id {
            requestRelatedSeriesDataIfNeeded(for: key)
        } else {
            requestSelectedSeasonPoster()
        }
        regrade()
    }

    // MARK: Unit scope (0.7.0 decision 3: `匹配本季…`, restore for a unit)

    /// The unit `(K, N)` the selected group is, or nil. Non-nil when
    /// - the page itself is a split unit's own page (`local.splitUnitScope`), whatever is selected;
    /// - the selection is a split unit's related group (`.related(key:)` of the predecessor's page);
    /// - the selection is a numbered season N >= 2 whose files take N from a folder label, of a key with two or more units
    ///   (`local.hasMultipleUnits`).
    /// Nil for season 1, specials, unnumbered files, films and a conventional layout (season written in the file names).
    var selectedUnitScope: SeriesUnitScope? {
        guard local.kind == .series else { return nil }
        if let scope = local.splitUnitScope { return scope }
        guard let id = selectedSeason else { return nil }
        if let key = id.relatedKey {
            return local.relatedGroup(for: key)?.splitUnitScope
        }
        guard case .numbered(let season) = id, season >= 2, local.hasMultipleUnits,
              local.hasFolderSeasonFiles(season: season) else { return nil }
        return SeriesUnitScope(anchorKey: local.titleKey, season: season)
    }

    /// The selected unit is user-locked: its `K#sN` artwork row (a hand match) or its `(K, N)` decision row is locked, so
    /// `恢复本季自动识别` may be offered. False when there is no selected unit.
    var isSelectedUnitLocked: Bool {
        guard let scope = selectedUnitScope else { return false }
        if let group = local.relatedGroup(forSplitSeason: scope.season), group.splitUnitScope == scope, group.isUserLocked { return true }
        if let decision = local.unitDecisionsBySeason[scope.season], decision.anchorKey == scope.anchorKey, decision.userLocked { return true }
        return local.splitUnitScope == scope && local.isUserLocked
    }

    /// What the season-scoped match dialog needs for the selected unit; nil when `selectedUnitScope` is nil.
    func unitMatchContext() -> UnitMatchContext? {
        guard let scope = selectedUnitScope else { return nil }
        let files: [TitleDetailFile]
        var folderName: String?
        var storedTitle: String?
        let decision = local.unitDecisionsBySeason[scope.season].flatMap { $0.anchorKey == scope.anchorKey ? $0 : nil }
        if local.splitUnitScope != nil {
            files = local.files
            storedTitle = decision?.isSplit == true ? decision?.matchedTitle : nil
        } else if let key = selectedSeason?.relatedKey, let group = local.relatedGroup(for: key) {
            files = group.episodes
            folderName = group.folderName
            storedTitle = group.matchedTitle ?? (decision?.isSplit == true ? decision?.matchedTitle : nil)
        } else {
            files = local.seasons.first { $0.id == .numbered(scope.season) }?.episodes ?? []
        }
        if folderName?.isEmpty != false {
            let names = Dictionary(grouping: files) { $0.url.deletingLastPathComponent().lastPathComponent }
            folderName = names.filter { !$0.key.isEmpty && $0.key != "/" }
                .max { lhs, rhs in lhs.value.count != rhs.value.count ? lhs.value.count < rhs.value.count : lhs.key > rhs.key }?.key
        }
        let pageIsUnit = local.splitUnitScope != nil
        let anchor = anchorCandidate(for: scope, anchorTitle: pageIsUnit ? nil : local.displayTitle)
        let anchorTitle = anchor.title
        let anchorNorm = ArtworkTitleMatcher.normalize(anchorTitle)
        var query = "\(anchorTitle) \(scope.season)"
        if let stored = storedTitle?.trimmingCharacters(in: .whitespacesAndNewlines), !stored.isEmpty {
            query = stored
        } else if let alternate = Self.dominantAlternateTitle(of: files) {
            let unit1 = Set(local.files.filter { $0.season == 1 }.compactMap { Self.alternateTitle(of: $0) }.map(ArtworkTitleMatcher.normalize))
            let norm = ArtworkTitleMatcher.normalize(alternate)
            if !norm.isEmpty, norm != anchorNorm, !unit1.contains(norm) { query = alternate }
        }
        return UnitMatchContext(scope: scope, folderName: folderName ?? "", fileCount: files.count, season: scope.season,
                                initialQuery: query, anchorCandidate: anchor)
    }

    private func anchorCandidate(for scope: SeriesUnitScope, anchorTitle: String?) -> ArtworkSearchCandidate {
        let posterFile = local.splitUnitScope == nil ? local.posterFile : nil
        if let home {
            let fallback = driveAnchorProvider.flatMap { provider in driveAnchorProviderID.map { (provider: provider, providerID: $0) } }
            return home.anchorCandidate(for: scope, anchorTitle: anchorTitle, posterFile: posterFile, fallback: fallback)
        }
        let keyBase = scope.anchorKey.split(separator: "|", maxSplits: 1).first.map(String.init) ?? scope.anchorKey
        let trimmed = anchorTitle?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return ArtworkSearchCandidate(
            service: driveAnchorProvider.flatMap(ArtworkService.init(rawValue:)) ?? .tmdb,
            providerID: driveAnchorProviderID ?? "", title: trimmed.isEmpty ? keyBase : trimmed,
            year: SeriesUnitScope.year(ofKey: scope.anchorKey), kind: .series,
            posterURL: posterFile ?? FlayerHomeService.noPosterURL)
    }

    private static func alternateTitle(of file: TitleDetailFile) -> String? {
        let value = MediaTitleParser.parse(url: file.url).alternateTitle?.trimmingCharacters(in: .whitespacesAndNewlines)
        return value?.isEmpty == false ? value : nil
    }

    /// The alternate title most of the files carry (first seen wins a tie); nil when none has one.
    private static func dominantAlternateTitle(of files: [TitleDetailFile]) -> String? {
        var counts: [String: (raw: String, count: Int, order: Int)] = [:]
        for (order, file) in files.enumerated() {
            guard let alternate = alternateTitle(of: file) else { continue }
            let norm = ArtworkTitleMatcher.normalize(alternate)
            guard !norm.isEmpty else { continue }
            if var entry = counts[norm] { entry.count += 1; counts[norm] = entry } else { counts[norm] = (alternate, 1, order) }
        }
        return counts.values.max { $0.count != $1.count ? $0.count < $1.count : $0.order > $1.order }?.raw
    }

    /// The segment that shows folder season `season` of this page: the numbered season, or the split unit's related group.
    /// After `.mergedIntoAnchor` the view opens the anchor's page and selects this. Nil when the page has no such group yet.
    func seasonID(forFolderSeason season: Int) -> TitleDetailSeason.ID? { Self.seasonID(forFolderSeason: season, in: local) }

    /// The same for a given page content (the view reads the new content, not the model's value from before the change).
    static func seasonID(forFolderSeason season: Int, in local: TitleDetailLocal) -> TitleDetailSeason.ID? {
        if local.seasons.contains(where: { $0.id == .numbered(season) }) { return .numbered(season) }
        return local.relatedGroup(forSplitSeason: season)?.seasonID
    }

    /// `匹配本季…`: matches the selected unit and reloads the page. Choosing the anchor's own entry (`isAnchorCandidate`) writes a
    /// locked `merge`. On a split the related group is selected once the page has reloaded.
    func matchSelectedUnit(_ candidate: ArtworkSearchCandidate, isAnchorCandidate: Bool = false) async -> Result<UnitMatchOutcome, HomeActionError> {
        guard let home, let scope = selectedUnitScope else { return .failure(.posterStoreUnavailable) }
        let result = await home.choose(candidate, forUnit: scope, isAnchorCandidate: isAnchorCandidate)
        if case .success(let outcome) = result {
            await reloadHomeLocal()
            if case .split = outcome, let id = seasonID(forFolderSeason: scope.season), local.splitUnitScope == nil { select(season: id) }
        }
        return result
    }

    /// `恢复本季自动识别`: deletes the selected unit's lock and decision and reloads the page.
    func restoreSelectedUnit() async -> Result<UnitMatchOutcome, HomeActionError> {
        guard let home, let scope = selectedUnitScope else { return .failure(.posterStoreUnavailable) }
        let result = await home.restoreAutomaticUnit(scope)
        if case .success = result {
            await reloadHomeLocal()
            if local.splitUnitScope == nil, let id = seasonID(forFolderSeason: scope.season) { select(season: id) }
        }
        return result
    }

    func select(filmKey id: String) {
        userSelectedFilm = true
        userSelectedFilmKey = id
        guard selectedFilmKey != id else { return }
        selectedFilmKey = id
        requestSelectedFilmAssetsIfNeeded()
        regrade()
    }

    // MARK: Film collection parts (070-decision §5, UI spec §3 & §7)

    /// Selects a part on a film collection page, loading its TMDB details/art and regrading the backdrop ground.
    func selectCollectionPart(key: String) {
        guard local.isCollection else { return }
        userSelectedCollectionPart = true
        userSelectedCollectionPartKey = key
        guard selectedCollectionPartKey != key else { return }
        selectedCollectionPartKey = key
        requestSelectedCollectionPartAssetsIfNeeded()
        regrade()
    }

    /// `不并入合集` from the collection page's poster menu: keeps ONLY the selected part out of collection folding.
    @discardableResult
    func keepSelectedCollectionPartOutOfCollection() async -> Result<CollectionMembershipOutcome, HomeActionError> {
        guard fixture == nil, drive == nil, let home, let currentTitle = title,
              local.isCollection, let part = selectedCollectionPart else {
            return .failure(.saveFailed)
        }
        let otherPartKeys = Set(collectionParts.filter { $0.id != part.id }.map(\.id))
        let result = await home.keepPartOutOfCollection(partKey: part.id, in: currentTitle)
        switch result {
        case .failure(let error):
            return .failure(error)
        case .success:
            return await finishCollectionMembershipMutation(
                previousCollectionID: currentTitle.collectionID,
                otherPartKeys: otherPartKeys,
                mutatedPartKey: part.id,
                home: home
            )
        }
    }

    /// `匹配海报…` on a collection page: matches the selected part's key. Moving the film to an entry outside the
    /// collection removes it from the fold (and dissolves the collection if fewer than two parts remain, d4-refute #7/#11).
    @discardableResult
    func matchSelectedCollectionPart(_ candidate: ArtworkSearchCandidate) async -> Result<CollectionMembershipOutcome, HomeActionError> {
        guard fixture == nil, drive == nil, let home, let currentTitle = title,
              local.isCollection, let part = selectedCollectionPart,
              let memberTitle = currentTitle.memberFilms.first(where: { $0.title.key == part.id })?.title else {
            return .failure(.posterStoreUnavailable)
        }
        let otherPartKeys = Set(collectionParts.filter { $0.id != part.id }.map(\.id))

        let result = await home.choose(candidate, for: memberTitle)

        switch result {
        case .failure(let error):
            return .failure(error)
        case .success:
            await home.model.refreshAndWait()
            filmLocalPosters.removeValue(forKey: part.id)
            requestedFilmPosterFiles.remove(part.id)
            if let oldID = part.tmdbMovieID {
                requestedMovieDetails.remove(oldID)
                settledMovieDetails.remove(oldID)
                filmEnrichments.removeValue(forKey: oldID)
            }
            if candidate.service == .tmdb, candidate.kind != .series {
                requestedMovieDetails.remove(candidate.providerID)
                settledMovieDetails.remove(candidate.providerID)
                filmEnrichments.removeValue(forKey: candidate.providerID)
            }
            return await finishCollectionMembershipMutation(
                previousCollectionID: currentTitle.collectionID,
                otherPartKeys: otherPartKeys,
                mutatedPartKey: part.id,
                home: home
            )
        }
    }

    /// `选择图片…` on a collection page: chooses a custom image for the selected part's key (UI spec §3).
    @discardableResult
    func chooseImageForSelectedCollectionPart(at fileURL: URL) async -> Result<Void, HomeActionError> {
        guard fixture == nil, drive == nil, let home, let currentTitle = title,
              local.isCollection, let part = selectedCollectionPart,
              let memberTitle = currentTitle.memberFilms.first(where: { $0.title.key == part.id })?.title else {
            return .failure(.posterStoreUnavailable)
        }

        let result = await home.chooseImage(for: memberTitle, at: fileURL)

        if case .success = result {
            await home.model.refreshAndWait()
            filmLocalPosters.removeValue(forKey: part.id)
            requestedFilmPosterFiles.remove(part.id)
            syncCollectionTitleFromHome()
            await reloadHomeLocal()
        }
        return result
    }

    /// `恢复自动海报` on a collection page: restores the selected part's key (UI spec §3).
    @discardableResult
    func restoreAutomaticPosterForSelectedCollectionPart() async -> Result<Void, HomeActionError> {
        guard fixture == nil, drive == nil, let home, let currentTitle = title,
              local.isCollection, let part = selectedCollectionPart,
              let memberTitle = currentTitle.memberFilms.first(where: { $0.title.key == part.id })?.title else {
            return .failure(.posterStoreUnavailable)
        }

        let result = await home.restoreAutomaticPoster(for: memberTitle)

        if case .success = result {
            await home.model.refreshAndWait()
            filmLocalPosters.removeValue(forKey: part.id)
            requestedFilmPosterFiles.remove(part.id)
            syncCollectionTitleFromHome()
            await reloadHomeLocal()
        }
        return result
    }

    private func finishCollectionMembershipMutation(
        previousCollectionID: String?,
        otherPartKeys: Set<String>,
        mutatedPartKey: String,
        home: FlayerHomeService
    ) async -> Result<CollectionMembershipOutcome, HomeActionError> {
        if let updated = home.model.model.allTitles.first(where: {
            $0.isCollection && previousCollectionID != nil && $0.collectionID == previousCollectionID
        }) {
            title = updated
            lastRunTitleKey = updated.key
            if !updated.memberFilms.contains(where: { $0.title.key == mutatedPartKey }),
               userSelectedCollectionPartKey == mutatedPartKey {
                userSelectedCollectionPart = false
                userSelectedCollectionPartKey = nil
            }
            await reloadHomeLocal()
            return .success(.updated(remainingCount: updated.collectionPartCount, tileKey: updated.key))
        }
        let surviving = home.model.model.allTitles.first { otherPartKeys.contains($0.key) }
            ?? home.model.model.allTitles.first { $0.key == mutatedPartKey }
        return .success(.dissolved(remainingTileKey: surviving?.key))
    }

    private func syncCollectionTitleFromHome() {
        guard local.isCollection, let home, let currentID = title?.collectionID ?? local.collectionID else { return }
        if let updated = home.model.model.allTitles.first(where: { $0.isCollection && $0.collectionID == currentID }) {
            let keyChanged = updated.key != title?.key
            title = updated
            if keyChanged {
                lastRunTitleKey = updated.key
            }
        }
    }

    /// A numbered season (and the specials) asks for its TMDB data when it is shown. The unnumbered group (file names without a
    /// season, as most anime releases are named) asks, once TMDB's season list is there, for the seasons its episode numbers fall in.
    private func requestSeasonForSelection() {
        guard fixture == nil, title != nil, local.kind == .series, let id = selectedSeason else { return }
        if id == .films {
            requestSelectedFilmAssetsIfNeeded()
            return
        }
        if case .related(let key) = id {
            requestRelatedSeriesDataIfNeeded(for: key)
            return
        }
        if let number = id.seasonNumber {
            requestSelectedSeasonPoster()
            if number == 0, let seasons = tmdb?.seasons, !seasons.isEmpty,
               !seasons.contains(where: { $0.seasonNumber == 0 }) {
                completedSeasonLoads.insert(0)
                return
            }
            requestSeason(number)
        } else if id == .unnumbered, let seasons = tmdb?.seasons, let group = local.seasons.first(where: { $0.id == .unnumbered }) {
            for number in TitleDetailEpisodes.tmdbSeasons(forUnnumbered: group, seasons: seasons) { requestSeason(number) }
        }
    }

    private func requestSeason(_ number: Int) {
        guard fixture == nil, drive == nil, let service = home?.titleDetail, let title = self.title, mayLoadOnline(runGeneration) else {
            completedSeasonLoads.insert(number)
            return
        }
        guard requestedSeasons.insert(number).inserted else { return }
        let original = tmdb?.originalLanguage
        let generation = runGeneration
        let task = Task { [weak self] in
            defer {
                if !Task.isCancelled, let self, self.runGeneration == generation {
                    self.completedSeasonLoads.insert(number)
                }
            }
            guard self?.mayLoadOnline(generation) == true else { return }
            for await state in service.seasonDetails(for: title, seasonNumber: number, originalLanguage: original) {
                guard let self, self.mayLoadOnline(generation) else { break }
                switch state {
                case .ready(let season, let freshness):
                    withAnimation(FlayerMotion.optional(FlayerMotion.quick, reduceMotion: FlayerAccessibility.reduceMotion)) { self.seasonData[number] = season }
                    if let poster = season.poster {
                        self.request(poster, width: FlayerMetrics.posterPixelWidth)
                    }
                    if number != 0 {
                        for episode in season.episodes { if let still = episode.still { self.request(still, width: FlayerMetrics.detailStillPixelWidth) } }
                    } else {
                        self.recomputeSeriesFilmsAndLengthRules()
                    }
                    if freshness != .refreshing {
                        self.completedSeasonLoads.insert(number)
                    }
                case .unavailable, .none:
                    self.completedSeasonLoads.insert(number)
                case .loading:
                    break
                }
            }
        }
        seasonLoadTasks[number] = task
        children.append(task)
    }

    // MARK: Files

    /// Which files are not on disk: checked off the main actor, for file URLs only (an unmounted volume counts as missing).
    func refreshMissing() async {
        guard fixture == nil, drive == nil else { return }
        var files = local.files.filter { $0.url.isFileURL }.map { ($0.id, $0.url.path) }
        for group in local.relatedSeries {
            for f in group.episodes where f.url.isFileURL {
                files.append((f.id, f.url.path))
            }
        }
        for film in local.films {
            for f in film.files where f.url.isFileURL {
                files.append((f.id, f.url.path))
            }
        }
        let gone = await Task.detached(priority: .utility) { () -> Set<Int64> in
            Set(files.filter { !FileManager.default.fileExists(atPath: $0.1) }.map(\.0))
        }.value
        if !Task.isCancelled, gone != missing { missing = gone }
    }

    // MARK: Playing & row actions

    var historyOn: Bool {
        if let drive { return drive.historyOn() }
        return home?.preferences.value.persistHistory ?? false
    }

    private func findFile(fileID: Int64) -> TitleDetailFile? {
        local.file(forID: fileID)
    }

    /// Marks every copy of the row watched or unwatched in the library and reloads the page's local reading.
    func markWatched(fileID: Int64, watched: Bool, drives: any RemoteDriveResolving = RemoteDriveRegistry.live) {
        if let drive {
            drive.mark(fileID: fileID, watched: watched)
            return
        }
        children.append(Task { [weak self] in
            await self?.markWatchedAndReload(fileID: fileID, watched: watched, drives: drives)
        })
    }

    @discardableResult
    func markWatchedAndReload(fileID: Int64, watched: Bool,
                              drives: any RemoteDriveResolving = RemoteDriveRegistry.live) async -> DriveMarkResult {
        guard drive == nil, let home, let file = findFile(fileID: fileID) else {
            return DriveMarkResult()
        }
        let sources: [MediaSource] = file.allURLs.map { url in
            if url.isFileURL {
                return MediaSource(url: url, kind: .file, title: url.deletingPathExtension().lastPathComponent)
            }
            return MediaPersistence.source(forURL: url, drives: drives)
                ?? MediaSource(url: url, kind: .url, title: url.deletingPathExtension().lastPathComponent)
        }
        let result = home.library.setWatched(sources, watched: watched, persistHistory: home.preferences.value.persistHistory)
        guard !result.historyOff else {
            onMarkRefused?()
            return result
        }
        if result.marked.isEmpty {
            onMarkRefused?()
            return result
        }
        if local.isCollection {
            await home.model.refreshAndWait()
            syncCollectionTitleFromHome()
        } else {
            home.model.refresh()
        }
        await reloadHomeLocal()
        return result
    }

    /// Marks every copy of this Home film page (or the active target on a drive page) watched or unwatched in one
    /// transaction and reloads both Home and the page (070-decision §6, UI spec §2).
    func markFilmWatched(_ watched: Bool, drives: (any RemoteDriveResolving)? = nil) {
        if let drive {
            guard let target = local.playbackFile else {
                onMarkRefused?()
                return
            }
            drive.setWatched(target, watched)
            return
        }
        children.append(Task { [weak self] in
            await self?.markFilmWatchedAndReload(watched, drives: drives)
        })
    }

    @discardableResult
    func markFilmWatchedAndReload(_ watched: Bool,
                                  drives: (any RemoteDriveResolving)? = nil) async -> DriveMarkResult {
        if let drive {
            guard let target = local.playbackFile else {
                onMarkRefused?()
                return DriveMarkResult()
            }
            drive.setWatched(target, watched)
            return DriveMarkResult()
        }
        guard let home else {
            onMarkRefused?()
            return DriveMarkResult()
        }
        let driveResolver = drives ?? home.drives
        var seen = Set<String>()
        var urls: [URL] = []
        let targetFiles: [TitleDetailFile] = {
            if local.isCollection, let part = selectedCollectionPart {
                return part.film.files.isEmpty ? [part.film.file] : part.film.files
            }
            return local.files
        }()
        for file in targetFiles {
            for url in file.allURLs {
                let key = TitleDetailFolderDiscoverer.normalizedPath(for: url)
                if seen.insert(key).inserted { urls.append(url) }
            }
        }
        guard !urls.isEmpty else {
            onMarkRefused?()
            return DriveMarkResult()
        }
        let sources: [MediaSource] = urls.map { url in
            if url.isFileURL {
                return MediaSource(url: url, kind: .file, title: url.deletingPathExtension().lastPathComponent)
            }
            return MediaPersistence.source(forURL: url, drives: driveResolver)
                ?? MediaSource(url: url, kind: .url, title: url.deletingPathExtension().lastPathComponent)
        }
        let result = home.library.setWatched(sources, watched: watched, persistHistory: home.preferences.value.persistHistory)
        guard !result.historyOff, !result.marked.isEmpty else {
            onMarkRefused?()
            return result
        }
        await home.model.refreshAndWait()
        syncCollectionTitleFromHome()
        await reloadHomeLocal()
        return result
    }

    /// Removes every copy of the row from the recent list and reloads the page's local reading.
    func removeFromRecent(fileID: Int64) {
        guard drive == nil else { return }
        children.append(Task { [weak self] in
            await self?.removeFromRecentAndReload(fileID: fileID)
        })
    }

    func removeFromRecentAndReload(fileID: Int64) async {
        guard drive == nil, let home, let title, let file = findFile(fileID: fileID) else { return }
        var ids = Set(file.allMediaIDs)
        for url in file.allURLs {
            if let id = home.library.item(for: url)?.id, id > 0 {
                ids.insert(id)
            }
        }
        guard !ids.isEmpty else { return }
        let removesWholeTitle = !title.allMediaIDsWithFilms.isEmpty && Set(title.allMediaIDsWithFilms).isSubset(of: ids)
        home.library.removeFromRecent(mediaIDs: Array(ids), titleKeys: removesWholeTitle ? title.allMemberKeysWithFilms : [])
        home.model.refresh()
        await reloadHomeLocal()
    }

    // MARK: Manual placement & row matching (Decisions 4, 8, 13)

    /// Reclassifies a row on this Home series page (`正片`, `特别篇`, or `剧场版`), fading out the row,
    /// pulsing the destination segment for 1.4 s, and posting a VoiceOver announcement (UI spec).
    func setPlacement(for file: TitleDetailFile, role: MediaPlacementRole, tmdbRef: String? = nil,
                      preserveExistingTMDBRef: Bool = false) {
        guard fixture == nil, drive == nil else { return }
        children.append(Task { [weak self] in
            await self?.setPlacementAndReload(
                for: file,
                role: role,
                tmdbRef: tmdbRef,
                preserveExistingTMDBRef: preserveExistingTMDBRef
            )
        })
    }

    @discardableResult
    func setPlacementAndReload(
        for file: TitleDetailFile,
        role: MediaPlacementRole,
        tmdbRef: String? = nil,
        preserveExistingTMDBRef: Bool = false
    ) async -> Bool {
        guard fixture == nil, drive == nil, let home, let title,
              let artworkStore = home.library.artworkStore else { return false }
        let persist = home.preferences.value.persistHistory
        let paths = file.allURLs.compactMap { MediaLibrary.placementPath(for: $0, drives: drives) }
        guard !paths.isEmpty else { return false }

        let targetSegment = Self.targetSegment(for: file, role: role)
        let movesOutOfCurrent = targetSegment != selectedSeason && role != .standalone

        if movesOutOfCurrent && !FlayerAccessibility.reduceMotion {
            withAnimation(.easeOut(duration: 0.2)) { fadingRowID = file.id }
            try? await Task.sleep(for: .milliseconds(200))
        }
        defer { fadingRowID = nil }

        do {
            try artworkStore.setPlacements(
                paths: paths,
                role: role,
                seriesKey: role == .standalone ? nil : title.key,
                tmdbRef: tmdbRef,
                preserveExistingTMDBRef: preserveExistingTMDBRef,
                persistHistory: persist
            )
        } catch {
            return false
        }

        if role != .film, let pinnedKey = userSelectedFilmKey,
           let pinnedFilm = sortedFilms.first(where: { $0.id == pinnedKey }),
           pinnedFilm.files.contains(where: { $0.id == file.id }) {
            userSelectedFilmKey = nil
            userSelectedFilm = false
        }
        home.model.refresh()
        await reloadHomeLocal()

        if let targetSegment, movesOutOfCurrent {
            triggerSegmentPulse(targetSegment)
            let groupName = TitleDetailEpisodes.title(for: targetSegment)
            Self.announce(FL("已归为 \(verbatim: groupName)"))
        }
        return true
    }

    /// Removes a film row from this series (`role = .standalone`, preserving existing `tmdb_ref`, Decision 8).
    func removeFilmFromSeries(_ film: TitleDetailMemberFilm) {
        guard fixture == nil, drive == nil else { return }
        children.append(Task { [weak self] in
            await self?.removeFilmFromSeriesAndReload(film)
        })
    }

    @discardableResult
    func removeFilmFromSeriesAndReload(_ film: TitleDetailMemberFilm) async -> Bool {
        guard fixture == nil, drive == nil, let home,
              let artworkStore = home.library.artworkStore else { return false }
        let persist = home.preferences.value.persistHistory
        let paths = film.allURLs.compactMap { MediaLibrary.placementPath(for: $0, drives: drives) }
        guard !paths.isEmpty else { return false }
        do {
            try artworkStore.setPlacements(
                paths: paths,
                role: .standalone,
                seriesKey: nil,
                tmdbRef: nil,
                preserveExistingTMDBRef: true,
                persistHistory: persist
            )
        } catch {
            return false
        }
        if userSelectedFilmKey == film.id {
            userSelectedFilmKey = nil
            userSelectedFilm = false
        }
        home.model.refresh()
        await reloadHomeLocal()
        return true
    }

    /// Deletes the manual `media_placement` row(s) for `file` so automatic rules apply again (Decision 8).
    func restoreAutomaticPlacement(for file: TitleDetailFile) {
        guard fixture == nil, drive == nil else { return }
        children.append(Task { [weak self] in
            await self?.restoreAutomaticPlacementAndReload(for: file)
        })
    }

    @discardableResult
    func restoreAutomaticPlacementAndReload(for file: TitleDetailFile) async -> Bool {
        guard fixture == nil, drive == nil, let home,
              let artworkStore = home.library.artworkStore else { return false }
        let persist = home.preferences.value.persistHistory
        let paths = file.allURLs.compactMap { MediaLibrary.placementPath(for: $0, drives: drives) }
        guard !paths.isEmpty else { return false }
        do {
            try artworkStore.removePlacements(forPaths: paths, persistHistory: persist)
        } catch {
            return false
        }
        home.model.refresh()
        await reloadHomeLocal()
        return true
    }

    /// Saves a hand-picked TMDB Season 0 episode match for a special row (`media_placement.tmdb_ref`).
    func chooseSpecialEpisode(_ episodeNumber: Int, for file: TitleDetailFile) {
        setPlacement(for: file, role: .special, tmdbRef: String(episodeNumber))
    }

    /// Saves a hand-picked TMDB match for a film row (`media_placement.tmdb_ref`, plus `artwork` lock on Home key
    /// and/or `unitCompositeKey` so every file of a subfolder unit follows the choice, D2.6).
    func chooseFilmMatch(_ candidate: ArtworkSearchCandidate, for film: TitleDetailMemberFilm) async -> Bool {
        guard fixture == nil, drive == nil, let home, let title,
              let artworkStore = home.library.artworkStore else { return false }
        let persist = home.preferences.value.persistHistory
        guard persist, let permit = try? artworkStore.choicePermit() else { return false }
        let paths = film.allURLs.compactMap { MediaLibrary.placementPath(for: $0, drives: drives) }
        guard !paths.isEmpty else { return false }
        if let homeKey = film.homeKey, let filmTitle = title.memberFilms.first(where: { $0.title.key == homeKey })?.title {
            _ = await home.choose(candidate, for: filmTitle)
        }
        if let compositeKey = film.unitCompositeKey, !compositeKey.isEmpty {
            if let resolver = home.resolver {
                do { _ = try await resolver.choose(candidate, forKey: compositeKey) }
                catch is CancellationError { return false }
                catch let e as ArtworkStoreError where e == .historyOff || e == .cleared { return false }
                catch ArtworkChoiceError.historyOff { return false }
                catch { /* A film placement may still be recorded without a poster. */ }
            } else {
                do { try artworkStore.lockMatch(
                    key: compositeKey,
                    provider: candidate.service.rawValue,
                    providerID: candidate.providerID,
                    contentFacts: candidate.contentFacts ?? PosterContentFacts(media: candidate.kind == .series ? .tv : .movie, genreIDs: []),
                    matchedTitle: candidate.title,
                    matchedYear: candidate.year, ifGeneration: permit.generation, ifFrameToken: permit.epoch
                ) } catch { return false }
            }
        }
        do {
            try artworkStore.setPlacements(
                paths: paths,
                role: .film,
                seriesKey: title.key,
                tmdbRef: candidate.providerID,
                preserveExistingTMDBRef: false,
                persistHistory: home.preferences.value.persistHistory, ifGeneration: permit.generation, ifFrameToken: permit.epoch
            )
        } catch {
            return false
        }
        // Clear cached poster & reload details for the newly selected ID.
        if candidate.kind == .series {
            requestedTVFilmDetails.remove(candidate.providerID)
        } else {
            requestedMovieDetails.remove(candidate.providerID)
            settledMovieDetails.remove(candidate.providerID)
        }
        home.model.refresh()
        await reloadHomeLocal()
        if candidate.kind == .series {
            requestTVFilmDetails(tvID: candidate.providerID)
        } else {
            requestMovieDetails(movieID: candidate.providerID)
        }
        return true
    }

    /// Saves a hand-picked TV match for an unmatched related subfolder unit (`.relatedUnmatched(key:)` -> `.related(key:)`, D2.6, UI spec §2).
    func chooseRelatedSeriesMatch(_ candidate: ArtworkSearchCandidate, forUnitKey key: String) async -> Bool {
        guard fixture == nil, drive == nil, let home,
              let artworkStore = home.library.artworkStore,
              let group = local.relatedGroup(for: key),
              !group.compositeKey.isEmpty else { return false }
        guard home.preferences.value.persistHistory, let permit = try? artworkStore.choicePermit() else { return false }
        let isMovieChoice = (candidate.contentFacts?.media == .movie) || (candidate.contentFacts == nil && candidate.kind == .film)
        let facts = candidate.contentFacts ?? PosterContentFacts(media: isMovieChoice ? .movie : .tv, genreIDs: [])
        do {
            if let resolver = home.resolver {
                do {
                    _ = try await resolver.choose(candidate, forKey: group.compositeKey)
                } catch let reason as ArtworkChoiceError where reason == .noPicture || reason == .unusablePicture || reason == .matchingOff {
                    guard !Task.isCancelled, home.preferences.value.persistHistory else { return false }
                    try artworkStore.lockMatch(key: group.compositeKey, provider: candidate.service.rawValue, providerID: candidate.providerID,
                        contentFacts: facts, matchedTitle: candidate.title, matchedYear: candidate.year,
                        ifGeneration: permit.generation, ifFrameToken: permit.epoch)
                }
            } else {
                try artworkStore.lockMatch(key: group.compositeKey, provider: candidate.service.rawValue, providerID: candidate.providerID,
                    contentFacts: facts, matchedTitle: candidate.title, matchedYear: candidate.year,
                    ifGeneration: permit.generation, ifFrameToken: permit.epoch)
            }
        } catch { return false }
        if isMovieChoice {
            onlineUnitResolutions[key] = .filmMovie(
                provider: candidate.service.rawValue,
                providerID: candidate.providerID,
                title: candidate.title,
                year: candidate.year,
                posterPath: candidate.service == .tmdb ? nil : candidate.posterURL.absoluteString,
                backdropPath: nil,
                overview: nil,
                isUserLocked: true
            )
            selectedSeason = .films
        } else {
            onlineUnitResolutions[key] = .relatedTV(
                provider: candidate.service.rawValue,
                providerID: candidate.providerID,
                title: candidate.title,
                year: candidate.year,
                posterPath: candidate.service == .tmdb ? nil : candidate.posterURL.absoluteString,
                backdropPath: nil,
                overview: nil,
                isUserLocked: true
            )
            selectedSeason = .related(key: key)
        }
        requestedRelatedDetails.remove(key)
        requestedRelatedSeasons[key] = nil
        await refreshUnitOfflineStateOffMain()
        recomputeSeriesFilmsAndLengthRules()
        if !isMovieChoice {
            requestRelatedSeriesDataIfNeeded(for: key)
        }
        home.model.refresh()
        return true
    }

    /// Loads TMDB Season 0 details if not yet loaded (for the special `匹配…` dialog).
    /// Immediately marks season 0 complete when online matching/history is off, TMDB has no match,
    /// or the series has no Season 0, so the dialog shows its empty state instead of spinning forever.
    func ensureSeason0Loaded() {
        if fixture != nil || drive != nil {
            completedSeasonLoads.insert(0)
            return
        }
        guard let home, title != nil else {
            completedSeasonLoads.insert(0)
            return
        }
        if !home.preferences.value.allowsOnlinePosterMatching || !historyOn {
            completedSeasonLoads.insert(0)
            return
        }
        if let enrichment {
            switch enrichment {
            case .none, .unavailable:
                completedSeasonLoads.insert(0)
                return
            case .ready(let details, _):
                if !details.seasons.isEmpty, !details.seasons.contains(where: { $0.seasonNumber == 0 }) {
                    completedSeasonLoads.insert(0)
                    return
                }
            case .loading:
                break
            }
        }
        requestSeason(0)
    }

    private static func targetSegment(for file: TitleDetailFile, role: MediaPlacementRole) -> TitleDetailSeason.ID? {
        switch role {
        case .film: return .films
        case .special: return .specials
        case .episode:
            let parentName = file.url.deletingLastPathComponent().lastPathComponent
            if let season = MediaTitleParser.seasonNumber(ofFolderName: parentName), season > 0 {
                return .numbered(season)
            }
            return .unnumbered
        case .standalone:
            return nil
        }
    }

    private func triggerSegmentPulse(_ segment: TitleDetailSeason.ID) {
        pulseTask?.cancel()
        pulsingSegment = segment
        pulseTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(1400))
            guard !Task.isCancelled, let self, self.pulsingSegment == segment else { return }
            withAnimation(FlayerMotion.optional(FlayerMotion.standard, reduceMotion: FlayerAccessibility.reduceMotion)) {
                self.pulsingSegment = nil
            }
        }
    }

    private static func announce(_ message: String) {
        guard !FlayerSnapshotMode.isActive else { return }
        NSAccessibility.post(
            element: NSApp as Any,
            notification: .announcementRequested,
            userInfo: [
                .announcement: message,
                .priority: NSAccessibilityPriorityLevel.high.rawValue
            ]
        )
    }

    private func reloadHomeLocal() async {
        guard fixture == nil, drive == nil, let service = home?.titleDetail, let title else { return }
        let generation = runGeneration
        localReloadGeneration &+= 1
        let reloadSeq = localReloadGeneration
        localReloadTask?.cancel()
        await withCheckedContinuation { (firstApplied: CheckedContinuation<Void, Never>) in
            var resumed = false
            let resumeOnce = {
                guard !resumed else { return }
                resumed = true
                firstApplied.resume()
            }
            localReloadTask = Task { [weak self, ownerAllowsLookup] in
                defer { resumeOnce() }
                for await detail in service.localDetailsUpdates(for: title, allowsAutoSplit: ownerAllowsLookup) {
                    guard !Task.isCancelled, let self,
                          self.runGeneration == generation,
                          self.localReloadGeneration == reloadSeq,
                          detail.titleKey == title.key else { return }
                    await self.applyHomeLocal(detail)
                    resumeOnce()
                }
            }
        }
    }

    /// Opens an alternate copy of an episode row from the context menu using that copy's own resume position.
    func playAlternate(url: URL, fileID: Int64, session: FlayerSession,
                       drives: (any RemoteDriveResolving)? = nil) {
        guard drive == nil, let file = local.file(forID: fileID),
              let alternate = file.alternateSources.first(where: { $0.url == url }) else { return }
        play(alternate.continueRequest, session: session, drives: drives)
    }

    /// Opens a decimal special from its inline pointer row inside numbered season `seasonNumber`,
    /// loading that season's regular queue with the special inserted at its position so playback advances to E(N+1).
    func playInlineSpecial(fileID: Int64, inSeason seasonNumber: Int, fromStart: Bool, session: FlayerSession,
                           drives: (any RemoteDriveResolving)? = nil) {
        guard drive == nil, let file = local.files.first(where: { $0.id == fileID }), !missing.contains(fileID) else { return }
        let request = fromStart ? file.playFromStartRequest : file.continueRequest
        playInlineSpecialRequest(request, inSeason: seasonNumber, session: session, drives: drives)
    }

    /// Opens an alternate copy of a decimal special from its inline pointer row's context menu.
    func playInlineSpecialAlternate(url: URL, fileID: Int64, inSeason seasonNumber: Int, session: FlayerSession,
                                    drives: (any RemoteDriveResolving)? = nil) {
        guard drive == nil, let file = local.files.first(where: { $0.id == fileID }),
              let alternate = file.alternateSources.first(where: { $0.url == url }) else { return }
        playInlineSpecialRequest(alternate.continueRequest, inSeason: seasonNumber, session: session, drives: drives)
    }

    private func playInlineSpecialRequest(_ request: FlayerOpenRequest, inSeason seasonNumber: Int,
                                          session: FlayerSession, drives: (any RemoteDriveResolving)? = nil) {
        guard drive == nil, let title else { return }
        let resolver = drives ?? home?.drives ?? session.home.drives
        var originURLs = TitleDetailQueueBuilder.originURLs(for: local)
        if case .url(let targetURL) = request.source {
            let queue = TitleDetailQueueBuilder.sourcesForInlineSpecial(
                in: local,
                seasonNumber: seasonNumber,
                specialURL: targetURL,
                missing: missing,
                drives: resolver
            )
            if !queue.isEmpty {
                session.controller.playlist.load(sources: queue)
                if let current = TitleDetailQueueBuilder.currentSource(for: targetURL, in: queue) {
                    session.controller.playlist.setCurrent(current)
                }
            }
            originURLs.insert(targetURL)
        }
        session.ui.navigation.playbackStartedFromDetail(key: title.key, urls: originURLs)
        session.home.opener(request)
    }

    /// Opens a file of the title, replacing the playlist with the title's episodes in order (or 1-item queue for a film),
    /// and remembers that this page started playback so the app returns here when media closes.
    func play(_ request: FlayerOpenRequest, session: FlayerSession,
              drives: (any RemoteDriveResolving)? = nil) {
        if let drive {
            // A drive file is opened through its provider; discovered unit and sibling-season rows queue their own
            // group in order (related episodes, film parts, or merged sibling season) starting at the chosen row (S2).
            guard case .url(let url) = request.source else { return }
            if let related = local.relatedGroup(containing: url),
               let file = related.episodes.first(where: { $0.url == url }) {
                let ordered = local.seasons.first(where: { $0.id == related.seasonID })?.episodes
                    ?? related.episodes.sorted(by: TitleDetailLocal.compareEpisodes)
                drive.playQueue(file, ordered, request.startTime == 0)
                return
            }
            if let film = local.film(forURL: url),
               let file = film.files.first(where: { $0.url == url }) {
                drive.playQueue(file, film.files, request.startTime == 0)
                return
            }
            guard let file = local.files.first(where: { $0.url == url }) else { return }
            let isSiblingSeasonFile = driveDiscoveredExtraEpisodes.contains(where: { $0.id == file.id })
            if isSiblingSeasonFile,
               let season = local.seasons.first(where: { $0.episodes.contains(where: { $0.id == file.id }) }) {
                drive.playQueue(file, season.episodes, request.startTime == 0)
            } else {
                drive.playQueue(file, nil, request.startTime == 0)
            }
            return
        }
        guard let title else { return }
        let resolver = drives ?? home?.drives ?? session.home.drives
        var originURLs = TitleDetailQueueBuilder.originURLs(for: local)
        if case .url(let targetURL) = request.source {
            let queue = TitleDetailQueueBuilder.sources(for: local, targetURL: targetURL, missing: missing, drives: resolver)
            if !queue.isEmpty {
                session.controller.playlist.load(sources: queue)
                if let current = TitleDetailQueueBuilder.currentSource(for: targetURL, in: queue) {
                    session.controller.playlist.setCurrent(current)
                }
            }
            originURLs.insert(targetURL)
        }
        session.ui.navigation.playbackStartedFromDetail(key: title.key, urls: originURLs)
        session.home.opener(request)
    }

    // MARK: Drive page

    /// Looks the title up online through the seam while the clicked file's picture is read and (for series) sibling
    /// subfolder units are discovered; local content never waits for online lookups (S3).
    private func runDrive(_ drive: DriveDetailBinding) async {
        guard fixture == nil else { return }
        stopDriveWork()
        runGeneration &+= 1
        let generation = runGeneration
        requestedFrames = []
        requestedImages = []
        requestedMovieCandidates = false
        movieCandidatesSettled = false
        requestedMovieDetails = []
        requestedTVFilmDetails = []
        settledMovieDetails = []
        requestedFilmPosterFiles = []
        requestedRelatedPosterFiles = []
        requestedRelatedDetails = []
        requestedRelatedSeasons = [:]
        onlineUnitResolutions = [:]
        onlineUnitSuggestedCandidates = [:]
        requestedOnlineUnitKeys = []
        unitResolutionBudget = UnitResolutionBudget()
        loadedAnchorBangumiRelations = nil
        cachedUnitOfflineState = FlayerTitleDetailService.UnitOfflineState()
        unitOfflineStateLoaded = false
        persistedKnownUnitRoles = [:]
        driveAnchorProvider = nil
        driveAnchorProviderID = nil
        driveDiscoveredUnits = []
        driveDiscoveredExtraEpisodes = []
        driveDiscoveredSplitUnits = []
        driveDiscoveredWatchPaths = [:]
        movieCandidates = []
        filmDetails = [:]
        filmTVDetails = [:]
        relatedDetails = [:]
        relatedEnrichments = [:]
        relatedSeasonData = [:]
        driveRunStarted = true
        isOffline = !drive.allowsOnlineLookup()
        if isOffline {
            // As a page of the library does: the file's own frame and the poster stay, what was fetched for the title goes.
            if tmdbBackdrop != nil || backdropIsOnline { lostOnlinePicture = true }
            images.removeAll()
            tmdbBackdrop = nil
            if backdropIsOnline { setBackdrop(nil) }
        }
        regrade()
        if drive.canLookUp { resetDriveRowPicturesForOnlineLookup() }
        if let file = local.playbackFile { requestDriveFrame(file.url, drive: drive) }

        if baseLocal.kind == .series {
            let discoveryTask = Task<Void, Never> { [weak self] in
                await self?.runDriveUnitDiscovery(drive, generation: generation)
            }
            driveUnitDiscoveryTask = discoveryTask
        }

        if drive.canLookUp {
            let key = lookupKey(for: drive)
            driveLookupKey = key
            let task = Task<Void, Never> { [weak self] in await self?.runDriveLookup(drive, key: key) }
            driveLookupTask = task
            await task.value
        }
        if let discoveryTask = driveUnitDiscoveryTask {
            await discoveryTask.value
        }
    }

    private func runDriveUnitDiscovery(_ drive: DriveDetailBinding, generation: Int) async {
        let discovered = await drive.discoverUnits()
        guard !Task.isCancelled, runGeneration == generation else { return }
        // S1 + S1-b: keep 0.6.1 drive pages unchanged unless at least one real (non-specials) unit was discovered
        // (or a split season folder: it is the predecessor's related group, 070 decision 1).
        guard discovered.units.contains(where: { $0.roleWord != .specials }) || !discovered.splitSeasonUnits.isEmpty else { return }
        drive.mergeDiscoveredEntries(discovered)
        driveDiscoveredSplitUnits = discovered.splitSeasonUnits
        driveDiscoveredUnits = discovered.units
        driveDiscoveredExtraEpisodes = discovered.extraEpisodes
        driveDiscoveredWatchPaths = discovered.stableSourcesByID.mapValues { DriveFileIdentity.libraryPath(for: $0) }
        let mergedFiles = drive.local.files + discovered.extraEpisodes
        baseLocal = drive.local.replacing(
            files: mergedFiles,
            preferredFileID: drive.local.playbackFile?.id,
            relatedSeries: driveSplitRelatedGroups(for: drive.local),
            discoveredUnits: discovered.units,
            fileExists: { _ in true }
        )
        await refreshUnitOfflineStateOffMain()
        guard !Task.isCancelled, runGeneration == generation else { return }
        recomputeSeriesFilmsAndLengthRules()
    }

    /// Re-reads watch states for discovered drive unit and sibling-season files strictly from the local store
    /// without listing the drive again (S2).
    private func scheduleDriveDiscoveredWatchRefresh() {
        guard let drive, fixture == nil,
              (!driveDiscoveredUnits.isEmpty || !driveDiscoveredExtraEpisodes.isEmpty || !driveDiscoveredSplitUnits.isEmpty) else { return }
        driveWatchRefreshTask?.cancel()
        let generation = runGeneration
        driveWatchRefreshTask = Task { [weak self] in
            await self?.refreshDriveDiscoveredWatchStates(drive: drive, generation: generation)
        }
    }

    private func refreshDriveDiscoveredWatchStates(drive: DriveDetailBinding, generation: Int) async {
        let paths = Array(Set(driveDiscoveredWatchPaths.values))
        guard !paths.isEmpty else { return }
        let updated = await drive.readWatchStates(paths)
        guard !Task.isCancelled, runGeneration == generation else { return }

        func applyWatch(_ file: TitleDetailFile) -> TitleDetailFile {
            guard let path = driveDiscoveredWatchPaths[file.id] else { return file }
            let state = updated[path]
            let resolution: TitleDetailTechnicalFacts.Resolution? = {
                if let width = state?.videoWidth, let height = state?.videoHeight, width > 0, height > 0 {
                    return .init(width: width, height: height)
                }
                return file.technical.resolution
            }()
            let tech = TitleDetailTechnicalFacts(
                container: file.technical.container,
                videoCodec: file.technical.videoCodec,
                audioCodec: file.technical.audioCodec,
                resolution: resolution,
                audioTrackCount: state?.audioTrackCount ?? file.technical.audioTrackCount,
                subtitleTrackCount: state?.subtitleTrackCount ?? file.technical.subtitleTrackCount,
                // nil is unknown and stays unknown; only a known 0 or a positive count is carried (back-end item R7).
                chapterCount: state?.chapterCount ?? file.technical.chapterCount
            )
            let duration = (state?.duration ?? 0) > 0 ? (state?.duration ?? file.duration) : file.duration
            return TitleDetailFile(
                id: file.id,
                url: file.url,
                title: file.title,
                season: file.season,
                seasonEnd: file.seasonEnd,
                episode: file.episode,
                episodeEnd: file.episodeEnd,
                episodeTitle: file.episodeTitle,
                isSpecial: file.isSpecial,
                fractionalEpisode: file.fractionalEpisode,
                specialTag: file.specialTag,
                duration: duration,
                resumePosition: state?.position ?? 0,
                watched: state?.watched ?? false,
                lastPlayed: state?.lastPlayed,
                technical: tech,
                frameThumbnailFile: file.frameThumbnailFile,
                alternateSources: file.alternateSources,
                placementNote: file.placementNote,
                manualPlacement: file.manualPlacement
            )
        }

        let refreshedUnits: [TitleDetailDiscoveredUnit] = driveDiscoveredUnits.map { unit in
            TitleDetailDiscoveredUnit(
                key: unit.key,
                folderName: unit.folderName,
                folderURL: unit.folderURL,
                isWeakUnit: unit.isWeakUnit,
                compositeTitle: unit.compositeTitle,
                compositeKey: unit.compositeKey,
                anchorTitle: unit.anchorTitle,
                anchorYear: unit.anchorYear,
                roleWord: unit.roleWord,
                files: unit.files.map(applyWatch),
                classification: unit.classification
            )
        }
        let refreshedExtras = driveDiscoveredExtraEpisodes.map(applyWatch)
        let refreshedSplits = driveDiscoveredSplitUnits.map { unit -> DriveDetailSplitSeasonUnit in
            var copy = unit
            copy.files = unit.files.map(applyWatch)
            return copy
        }
        driveDiscoveredUnits = refreshedUnits
        driveDiscoveredExtraEpisodes = refreshedExtras
        driveDiscoveredSplitUnits = refreshedSplits
        drive.updateDiscoveredFiles(refreshedUnits.flatMap(\.files) + refreshedExtras + refreshedSplits.flatMap(\.files))

        baseLocal = drive.local.replacing(
            files: drive.local.files + refreshedExtras,
            preferredFileID: drive.local.playbackFile?.id,
            relatedSeries: driveSplitRelatedGroups(for: drive.local),
            discoveredUnits: refreshedUnits,
            fileExists: { _ in true }
        )
        recomputeSeriesFilmsAndLengthRules()
    }

    private func runDriveLookup(_ drive: DriveDetailBinding, key: DriveLookupKey) async {
        enrichment = .loading
        let result = await drive.lookup()
        guard !Task.isCancelled, driveLookupKey == key else { return }
        driveAnchorProvider = result.provider
        driveAnchorProviderID = result.providerID
        withAnimation(FlayerMotion.optional(FlayerMotion.standard, reduceMotion: FlayerAccessibility.reduceMotion)) {
            enrichment = result.enrichment
            seasonData = result.seasons
            images.merge(result.images)
            if let image = result.backdrop { tmdbBackdrop = image }
        }
        if let image = result.poster { setPoster(image) } else { regrade() }
        if !baseLocal.discoveredUnits.isEmpty {
            recomputeSeriesFilmsAndLengthRules()
        }
        // Fetch poster, backdrop and cast portraits progressively after overview & episodes are already displayed.
        if result.poster == nil, let ref = result.posterRef {
            driveLookupImageTasks.append(Task { [weak self] in
                guard !Task.isCancelled, let image = await drive.lookupImage(ref), !Task.isCancelled, let self, self.driveLookupKey == key else { return }
                self.setPoster(image)
            })
        }
        if result.backdrop == nil, let ref = result.backdropRef {
            driveLookupImageTasks.append(Task { [weak self] in
                guard !Task.isCancelled, let image = await drive.lookupImage(ref), !Task.isCancelled, let self, self.driveLookupKey == key else { return }
                withAnimation(FlayerMotion.optional(FlayerMotion.standard, reduceMotion: FlayerAccessibility.reduceMotion)) {
                    self.tmdbBackdrop = image
                }
                self.regrade()
            })
        }
        if case .ready(let details, _)? = result.enrichment, let provider = result.provider {
            let profiles = TitleDetailCast.items(details).compactMap(\.profile)
            if !profiles.isEmpty {
                driveLookupImageTasks.append(Task { [weak self] in
                    let maxConcurrent = 4
                    await withTaskGroup(of: (TMDBDetailImage, NSImage?).self) { group in
                        var next = 0
                        for _ in 0..<min(maxConcurrent, profiles.count) {
                            let profile = profiles[next]
                            next += 1
                            let ref = DriveArtworkRef(provider: provider, id: "profile:" + profile.path)
                            group.addTask {
                                guard !Task.isCancelled else { return (profile, nil) }
                                return (profile, await drive.lookupImage(ref))
                            }
                        }
                        while let (profile, image) = await group.next() {
                            guard !Task.isCancelled, let self, self.driveLookupKey == key else { group.cancelAll(); break }
                            if let image {
                                withAnimation(FlayerMotion.optional(FlayerMotion.standard, reduceMotion: FlayerAccessibility.reduceMotion)) {
                                    self.images[profile] = image
                                }
                            }
                            if next < profiles.count {
                                let upcoming = profiles[next]
                                next += 1
                                let ref = DriveArtworkRef(provider: provider, id: "profile:" + upcoming.path)
                                group.addTask {
                                    guard !Task.isCancelled else { return (upcoming, nil) }
                                    return (upcoming, await drive.lookupImage(ref))
                                }
                            }
                        }
                    }
                })
            }
        }
    }

    /// The frame of the clicked drive file (used as the header card's ground and no-data check); episode rows use `drivePicture(for:order:)`.
    private func requestDriveFrame(_ url: URL, drive: DriveDetailBinding) {
        guard fixture == nil, requestedFrames.insert(url).inserted, let file = local.files.first(where: { $0.url == url }) else { return }
        let pinned = file.id == local.pinnedFileID
        guard pinned else { return }
        children.append(Task { [weak self] in
            let result = await drive.frame(file)
            guard !Task.isCancelled, let self else { return }
            let isOnline = result.kind?.isOnline ?? false
            // The service may still have an online picture in its memory after the permission has gone.
            if let image = result.image, !isOnline || drive.allowsOnlineLookup() { setBackdrop(image, isOnline: isOnline) }
            driveNoData = result.noData
        })
    }

    /// 重新读取: forgets the failure of the clicked file and reads its picture again.
    func readDriveFrameAgain() {
        guard let drive, let file = local.playbackFile else { return }
        drive.readAgain(file)
        driveNoData = false
        requestedFrames.remove(file.url)
        driveRowPictures[file.id]?.reset()
        requestDriveFrame(file.url, drive: drive)
    }

    /// The predecessor's split season folders of a drive page as related groups (`K#sN`), built from the decisions the page's
    /// reading carries and the folders its discovery listed. Empty for a unit's own page and when nothing was discovered.
    private func driveSplitRelatedGroups(for local: TitleDetailLocal) -> [TitleDetailRelatedSeries] {
        guard local.kind == .series, local.splitUnitScope == nil, !driveDiscoveredSplitUnits.isEmpty else { return [] }
        var filesBySeason: [Int: [TitleDetailFile]] = [:]
        var folders: [Int: (folderName: String, folderURL: URL)] = [:]
        for unit in driveDiscoveredSplitUnits {
            filesBySeason[unit.seasonNumber, default: []].append(contentsOf: unit.files)
            folders[unit.seasonNumber] = (unit.folderName, unit.folderURL)
        }
        return TitleDetailLocalReader.buildSplitRelatedSeries(
            decisions: local.unitDecisionsBySeason.filter { $0.value.isSplit },
            filesBySeason: filesBySeason,
            folderInfoBySeason: folders,
            artworkByKey: [:],
            posterFiles: [:],
            anchorTitle: local.displayTitle
        )
    }

    private func driveLocalChanged(_ next: TitleDetailLocal) {
        if next.kind == .series && (!driveDiscoveredUnits.isEmpty || !driveDiscoveredExtraEpisodes.isEmpty || !driveDiscoveredSplitUnits.isEmpty) {
            baseLocal = next.replacing(
                files: next.files + driveDiscoveredExtraEpisodes,
                preferredFileID: next.playbackFile?.id,
                relatedSeries: driveSplitRelatedGroups(for: next),
                discoveredUnits: driveDiscoveredUnits,
                fileExists: { _ in true }
            )
            recomputeSeriesFilmsAndLengthRules()
        } else {
            baseLocal = next
            local = next
            if selectedSeason.map({ id in next.seasons.contains { $0.id == id } }) != true { selectedSeason = TitleDetailEpisodes.initialSeason(next) }
        }
        guard let drive, fixture == nil, driveRunStarted else { return }
        let nextKey = lookupKey(for: drive)
        guard nextKey != driveLookupKey else { return }
        cancelDriveLookup()
        if drive.canLookUp {
            driveLookupKey = nextKey
            driveLookupTask = Task { [weak self] in await self?.runDriveLookup(drive, key: nextKey) }
        } else {
            driveLookupKey = nil
            enrichment = nil
            seasonData = [:]
        }
    }

    deinit {
        localReloadTask?.cancel()
        missingTask?.cancel()
        localDurationRepairTask?.cancel()
        durationProbeTask?.cancel()
        driveUnitDiscoveryTask?.cancel()
        driveWatchRefreshTask?.cancel()
        pulseTask?.cancel()
        for task in children { task.cancel() }
        driveLookupTask?.cancel()
        for task in driveLookupImageTasks { task.cancel() }
    }
}
