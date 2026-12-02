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

/// The state of one title's page and the work that fills it. The local reading comes first (a provisional one is built from the wall's
/// own title at once, so that the first frame is complete), TMDB enrichment follows as a stream, and pictures arrive as they are decoded.
/// Local content never waits for TMDB.
@MainActor
final class TitleDetailModel: ObservableObject {
    /// The library title the page shows; nil on a drive page.
    let title: HomeTitle?
    /// The drive item the page shows (drive-browser spec 5); nil on a library page.
    let drive: DriveDetailBinding?
    private let home: FlayerHomeService?
    private let fixture: TitleDetailFixture?
    private var driveObservation: AnyCancellable?

    private var baseLocal: TitleDetailLocal
    @Published private(set) var local: TitleDetailLocal
    /// nil until the stream has said anything (the overview area is then empty rather than a skeleton that may not be needed).
    @Published private(set) var enrichment: TitleDetailEnrichment<TMDBTitleDetails>?
    @Published private(set) var seasonData: [Int: TMDBSeasonDetails] = [:]
    @Published private(set) var poster: NSImage?
    @Published private(set) var backdrop: NSImage?
    @Published private(set) var tmdbBackdrop: NSImage?
    @Published private(set) var graded: HomeBackdrop.Result?
    @Published private(set) var missing: Set<Int64> = []
    @Published private(set) var images: [TMDBDetailImage: NSImage] = [:]
    @Published private(set) var frames: [URL: NSImage] = [:]
    @Published var selectedSeason: TitleDetailSeason.ID?
    /// Drive page: the drive sent no data for the clicked file (the notice above the card).
    @Published private(set) var driveNoData = false
    /// Season numbers whose TMDB fetch has finished applying `seasonData` (and any eager still prefetch).
    @Published private(set) var completedSeasonLoads = Set<Int>()
    /// TMDB movie search candidates for this series (cached 7 days in `TitleDetailCache`, Decision 5).
    @Published private(set) var movieCandidates: [TMDBMovieCandidate] = []
    /// Full TMDB movie details keyed by TMDB movie ID (loaded on demand for matched/selected films or length fallback).
    @Published private(set) var filmDetails: [String: TMDBTitleDetails] = [:]
    /// Per-film TMDB match results keyed by `TitleDetailMemberFilm.id`.
    @Published private(set) var filmMatches: [String: SeriesFilmMatcher.FilmMatchResult] = [:]
    /// Films sorted by release date, part number, then name (Decisions 5, 10).
    @Published private(set) var sortedFilms: [TitleDetailMemberFilm] = []
    /// Currently selected film in `剧场版`, remembered while the page stays open (Decision 11).
    @Published var selectedFilmKey: String?
    /// Decoded local artwork posters for hand-matched Home member films, keyed by `TitleDetailMemberFilm.id`.
    @Published private(set) var filmLocalPosters: [String: NSImage] = [:]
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
    /// In-flight bounded duration probe task; exposed for tests to await without polling sleeps.
    private(set) var durationProbeTask: Task<Void, Never>?
    /// In-flight season load tasks; exposed for tests to await without polling sleeps.
    private(set) var seasonLoadTasks: [Int: Task<Void, Never>] = [:]
    /// In-flight series movie search task; exposed for tests to await without polling sleeps.
    private(set) var movieCandidatesTask: Task<Void, Never>?
    /// In-flight movie detail fetch tasks; exposed for tests to await without polling sleeps.
    private(set) var movieDetailTasks: [String: Task<Void, Never>] = [:]
    private var pulseTask: Task<Void, Never>?
    private var runGeneration = 0
    private var localReloadGeneration = 0
    /// In-flight Home local reload task (DB-only first, then folder discovery); exposed for tests to await discovery completion.
    private(set) var localReloadTask: Task<Void, Never>?
    private var requestedSeasons = Set<Int>()
    private var requestedImages = Set<TMDBDetailImage>()
    private var requestedFrames = Set<URL>()
    private var requestedMovieCandidates = false
    private var requestedMovieDetails = Set<String>()
    /// Movie IDs whose detail fetch has reached a terminal state (fresh, stale, unavailable, or none).
    private var settledMovieDetails = Set<String>()
    private var requestedFilmPosterFiles = Set<String>()
    private var requestedDurationProbePaths = Set<String>()
    private var probedDurations: [String: Double] = [:]
    /// True once the user explicitly selected a film row (until then, defaultFilmKey re-evaluates after sort updates).
    /// Preserved across `run()` restarts for the same `title.key` (e.g. poster decisions or preference toggles).
    private var userSelectedFilm = false
    /// The film ID explicitly selected by the user; restored if a `run()` restart briefly passes through a DB-only phase
    /// before folder discovery finishes.
    private var userSelectedFilmKey: String?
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

    /// Full TMDB details for `selectedFilm`, if loaded.
    var selectedFilmDetails: TMDBTitleDetails? {
        guard let match = selectedFilmMatch else { return nil }
        return filmDetails[match.tmdbMovieID] ?? match.details
    }

    /// Active sharp backdrop shown on the right side of the header card: the selected film's backdrop while
    /// `剧场版` is selected, else the series' backdrop (UI spec: Backdrop).
    var activeSharpBackdrop: NSImage? {
        if !local.isDrive, selectedSeason == .films, let film = selectedFilm {
            if let filmBackdrop = (selectedFilmDetails?.backdrop ?? selectedFilmMatch?.candidate?.backdrop).flatMap({ images[$0] }) {
                return filmBackdrop
            }
            if let frame = film.file.frameThumbnailFile.flatMap({ frames[$0] }) {
                return frame
            }
            return tmdbBackdrop ?? backdrop
        }
        return tmdbBackdrop ?? backdrop
    }

    /// Best poster image available for `film` (TMDB movie poster, candidate poster, or local cached poster).
    func filmPosterImage(for film: TitleDetailMemberFilm) -> NSImage? {
        if let match = filmMatches[film.id] {
            if let poster = filmDetails[match.tmdbMovieID]?.poster, let image = images[poster] { return image }
            if let poster = match.candidate?.poster, let image = images[poster] { return image }
        }
        return filmLocalPosters[film.id]
    }

    /// Display title for a member film: matched TMDB movie title, else user-locked matched title, else
    /// parsed fallback (`剧场版 Ⅰ · 起源`), never raw stem (Decisions 5 & 6).
    func displayTitle(for film: TitleDetailMemberFilm) -> String {
        if let match = filmMatches[film.id] {
            if let title = filmDetails[match.tmdbMovieID]?.title?.trimmingCharacters(in: .whitespacesAndNewlines), !title.isEmpty {
                return title
            }
            if let title = match.candidate?.title.trimmingCharacters(in: .whitespacesAndNewlines), !title.isEmpty {
                return title
            }
        }
        if let matched = film.matchedTitle?.trimmingCharacters(in: .whitespacesAndNewlines), !matched.isEmpty {
            return matched
        }
        return film.descriptor.fallbackTitle(prefix: TitleDetailText.films)
    }

    /// Median regular-episode length in seconds, combining local episode durations with TMDB's episode runtime.
    var medianEpisodeSeconds: Double? {
        SeriesFilmMatcher.medianEpisodeDuration(files: baseLocal.files, tmdbRuntimeMinutes: tmdb?.runtimeMinutes)
    }

    init(title: HomeTitle, home: FlayerHomeService?, fixture: TitleDetailFixture? = nil) {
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
            images = fixture.images
            frames = fixture.frames
            missing = fixture.missing
            movieCandidates = fixture.movieCandidates
            filmDetails = fixture.filmDetails
            filmLocalPosters = fixture.filmLocalPosters
            selectedSeason = fixture.selectedSeason ?? TitleDetailEpisodes.initialSeason(fixture.local)
            selectedFilmKey = fixture.selectedFilmKey ?? TitleDetailEpisodes.defaultFilmKey(
                in: fixture.local.films,
                initialFilmKey: fixture.local.initialFilmKey
            )
            userSelectedFilm = fixture.selectedFilmKey != nil
            userSelectedFilmKey = fixture.selectedFilmKey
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
            sortedFilms = initial.films
            selectedSeason = TitleDetailEpisodes.initialSeason(initial)
            selectedFilmKey = TitleDetailEpisodes.defaultFilmKey(in: initial.films, initialFilmKey: initial.initialFilmKey)
            lastRunTitleKey = title.key
            poster = home?.posters.cachedUpdate(for: title, pixelWidth: FlayerMetrics.posterPixelWidth)?.image
            if let poster, let cached = HomeBackdrop.cachedResult(for: poster) { graded = cached; gradedSource = poster }
        }
    }

    /// The page of a drive item. A fixture (snapshots only) fills it settled and starts no task.
    init(drive: DriveDetailBinding, fixture: TitleDetailFixture? = nil) {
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
            images = fixture.images
            frames = fixture.frames
            missing = fixture.missing
            driveNoData = fixture.driveNoData
            selectedSeason = fixture.selectedSeason ?? TitleDetailEpisodes.initialSeason(fixture.local)
            if !fixture.hidesPoster { poster = fixture.poster ?? drive.generatedPoster }
            if let source = fixture.tmdbBackdrop ?? fixture.backdrop ?? poster {
                graded = HomeBackdrop.prepare(from: source)
                gradedSource = source
            }
        } else {
            baseLocal = drive.local
            local = drive.local
            selectedSeason = TitleDetailEpisodes.initialSeason(drive.local)
            poster = drive.generatedPoster
            driveObservation = drive.$local.dropFirst().sink { [weak self] next in self?.driveLocalChanged(next) }
        }
    }

    /// A reading built from the wall's own title: the files it knows, with no technical facts. It is replaced by the real one.
    static func provisional(_ title: HomeTitle) -> TitleDetailLocal {
        let files = title.items.map { item in
            let parsed = item.url.isFileURL ? MediaTitleParser.parse(url: item.url) : MediaTitleParser.parse(path: item.url.path)
            let isSpecial = item.season == 0 || (item.season == nil && parsed.kind == .special)
            return TitleDetailFile(id: item.id, url: item.url, title: item.title, season: item.season, episode: item.episode,
                                   episodeTitle: parsed.episodeTitle, isSpecial: isSpecial,
                                   fractionalEpisode: isSpecial && item.episode == nil ? parsed.fractionalEpisode : nil,
                                   specialTag: isSpecial ? parsed.specialTag : nil, duration: item.duration,
                                   resumePosition: item.resumePosition, watched: item.watched, lastPlayed: item.lastPlayed)
        }
        let seriesTitles = [title.displayTitle].filter { !$0.isEmpty }
        let films: [TitleDetailMemberFilm] = title.kind == .series ? title.memberFilms.compactMap { member in
            let filmFiles = member.title.items.map { item in
                TitleDetailFile(id: item.id, url: item.url, title: item.title, duration: item.duration,
                                resumePosition: item.resumePosition, watched: item.watched, lastPlayed: item.lastPlayed)
            }
            guard let primary = filmFiles.first(where: { $0.id == member.title.resumeItem.id }) ?? filmFiles.first else { return nil }
            let note: TitleDetailPlacementNote? = member.isManual ? .manual : nil
            let descriptor = SeriesFilmRules.parseFilmDescriptor(from: primary.url, seriesTitles: seriesTitles)
            let matchedTitle = member.matchedTitle ?? (descriptor.isEmpty ? member.title.displayTitle : nil)
            return TitleDetailMemberFilm(
                id: member.title.key,
                homeKey: member.title.key,
                memberKeys: member.title.memberKeys,
                file: primary,
                files: filmFiles,
                matchedTitle: matchedTitle,
                matchedYear: member.matchedYear,
                placementNote: note,
                descriptor: descriptor
            )
        } : []
        return TitleDetailLocal(titleKey: title.key, displayTitle: title.displayTitle, year: title.year,
                                kind: title.kind == .series ? .series : .film, files: files, preferredFileID: title.resumeItem.id,
                                films: films, initialFilmKey: title.resumesMemberFilmKey,
                                fileExists: { _ in true })
    }

    private func recomputeFixtureFilms() {
        guard !local.isDrive, local.kind == .series else {
            filmMatches = [:]
            sortedFilms = []
            return
        }
        let seriesTitles = ([local.displayTitle, tmdb?.title, tmdb?.originalTitle].compactMap { $0 }).filter { !$0.isEmpty }
        let matches = SeriesFilmMatcher.matchFilms(
            films: local.films,
            candidates: movieCandidates,
            candidateDetails: filmDetails,
            seriesTitles: seriesTitles
        )
        filmMatches = matches
        sortedFilms = SeriesFilmMatcher.sortFilms(local.films, matches: matches, movieDetails: filmDetails) { film, match in
            if let match {
                if let t = filmDetails[match.tmdbMovieID]?.title, !t.isEmpty { return t }
                if let t = match.candidate?.title, !t.isEmpty { return t }
            }
            if let t = film.matchedTitle, !t.isEmpty { return t }
            return film.descriptor.fallbackTitle(prefix: TitleDetailText.films)
        }
        if selectedFilmKey == nil || !sortedFilms.contains(where: { $0.id == selectedFilmKey }) {
            selectedFilmKey = TitleDetailEpisodes.defaultFilmKey(in: sortedFilms, initialFilmKey: local.initialFilmKey)
        }
    }

    // MARK: Loading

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
        requestedMovieDetails = []
        settledMovieDetails = []
        requestedFilmPosterFiles = []
        requestedDurationProbePaths = []
        probedDurations = [:]
        if lastRunTitleKey != title.key {
            userSelectedFilm = false
            userSelectedFilmKey = nil
            lastRunTitleKey = title.key
        }
        completedSeasonLoads = []
        let service = home.titleDetail
        children.append(Task { [weak self] in
            for await update in home.posters.updates(for: title, pixelWidth: FlayerMetrics.posterPixelWidth) {
                guard !Task.isCancelled, let self, self.runGeneration == generation else { break }
                self.setPoster(update.image)
            }
        })
        var tmdbTask: Task<Void, Never>?
        for await detail in service.localDetailsUpdates(for: title) {
            guard !Task.isCancelled, runGeneration == generation, detail.titleKey == title.key else { return }
            // A row action that reloaded the list in the meantime owns the rows; the online details and the backdrop still start here.
            if localReloadGeneration == reloadSeq { applyHomeLocal(detail) }
            if tmdbTask == nil {
                children.append(Task { [weak self] in
                    let image = await service.localBackdrop(for: detail)
                    guard !Task.isCancelled, let self, self.runGeneration == generation else { return }
                    self.setBackdrop(image)
                })
                let task = Task { [weak self] in
                    for await state in service.titleDetails(for: title) {
                        guard !Task.isCancelled, let self, self.runGeneration == generation, self.title?.key == title.key else { break }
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
                        case .loading:
                            break
                        }
                    }
                }
                tmdbTask = task
                children.append(task)
            }
        }
        if let tmdbTask {
            await tmdbTask.value
        }
    }

    private func applyHomeLocal(_ detail: TitleDetailLocal) {
        baseLocal = detail
        recomputeSeriesFilmsAndLengthRules()
        requestSeasonForSelection()
        missingTask?.cancel()
        missingTask = Task { [weak self] in await self?.refreshMissing() }
    }

    /// Recomputes film matching, length-based promotion (Decision 3), film sort order, and lazy network/probe work.
    private func recomputeSeriesFilmsAndLengthRules() {
        guard fixture == nil else {
            recomputeFixtureFilms()
            return
        }
        guard !baseLocal.isDrive, baseLocal.kind == .series else {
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
            guard film.file.duration <= 0, let probed = resolvedProbedDuration(for: film.file.url) else { return film }
            return film.updating(file: film.file.updating(duration: probed))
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

        // 2. Match current films (first without length tier to see which candidate runtimes must settle).
        let nonLengthMatches = SeriesFilmMatcher.matchFilms(
            films: filmsWithProbes,
            candidates: movieCandidates,
            candidateDetails: filmDetails,
            seriesTitles: seriesTitles,
            seriesYear: seriesYear,
            seriesFacts: seriesFacts,
            allowLengthTier: false
        )
        let neededRuntimeIDs = SeriesFilmMatcher.candidateIDsNeedingRuntime(
            films: filmsWithProbes,
            candidates: filteredCandidates,
            existingMatches: nonLengthMatches,
            candidateDetails: filmDetails,
            episodeFiles: episodesWithProbes,
            medianEpisodeSeconds: median,
            seriesTitles: seriesTitles,
            seriesYear: seriesYear,
            seriesFacts: seriesFacts
        )
        let unsettledRuntimeIDs = neededRuntimeIDs.filter { !settledMovieDetails.contains($0) }
        let lengthTierReady = unsettledRuntimeIDs.isEmpty

        let baseMatches = SeriesFilmMatcher.matchFilms(
            films: filmsWithProbes,
            candidates: movieCandidates,
            candidateDetails: filmDetails,
            seriesTitles: seriesTitles,
            seriesYear: seriesYear,
            seriesFacts: seriesFacts,
            allowLengthTier: lengthTierReady
        )

        // 3. Determine Season 0 numbers already claimed by existing specials (so length promotion won't collide).
        let season0Episodes = seasonData[0]?.episodes ?? []
        var claimedSpecialNumbers = Set<Int>()
        if !season0Episodes.isEmpty {
            let existingSpecialFiles = episodesWithProbes.filter(\.isSpecialGroupMember)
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
            episodeFiles: episodesWithProbes,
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

        let combinedFilms = filmsWithProbes + lengthResult.promotedFilms
        let combinedMatches = baseMatches.merging(lengthResult.promotedFilmMatches) { current, _ in current }
        let sorted = SeriesFilmMatcher.sortFilms(combinedFilms, matches: combinedMatches, movieDetails: filmDetails) { film, match in
            if let match {
                if let t = filmDetails[match.tmdbMovieID]?.title, !t.isEmpty { return t }
                if let t = match.candidate?.title, !t.isEmpty { return t }
            }
            if let t = film.matchedTitle, !t.isEmpty { return t }
            return film.descriptor.fallbackTitle(prefix: TitleDetailText.films)
        }

        let effectiveLocal = TitleDetailLocal(
            titleKey: baseLocal.titleKey,
            displayTitle: baseLocal.displayTitle,
            year: baseLocal.year,
            kind: baseLocal.kind,
            posterFile: baseLocal.posterFile,
            files: lengthResult.episodeFiles,
            preferredFileID: baseLocal.playbackFile?.id,
            pinnedFileID: baseLocal.pinnedFileID,
            isDrive: baseLocal.isDrive,
            matchedTitle: baseLocal.matchedTitle,
            films: sorted,
            initialFilmKey: baseLocal.initialFilmKey,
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
            selectedSeason = TitleDetailEpisodes.initialSeason(effectiveLocal)
        }
        // Recompute defaultFilmKey as release dates arrive until the user explicitly selects a film row.
        if let pinnedKey = userSelectedFilmKey, sorted.contains(where: { $0.id == pinnedKey }) {
            selectedFilmKey = pinnedKey
        } else if !userSelectedFilm || selectedFilmKey == nil || !sorted.contains(where: { $0.id == selectedFilmKey }) {
            selectedFilmKey = TitleDetailEpisodes.defaultFilmKey(in: sorted, initialFilmKey: effectiveLocal.initialFilmKey)
        }

        // Trigger lazy fetches & bounded duration probes.
        requestMovieCandidatesIfNeeded(
            episodes: episodesWithProbes,
            films: filmsWithProbes,
            medianEpisodeSeconds: median,
            seriesYear: seriesYear,
            seriesFacts: seriesFacts
        )
        for movieID in unsettledRuntimeIDs {
            requestMovieDetails(movieID: movieID)
        }
        requestSeason0ForLengthIfNeeded(episodes: episodesWithProbes)
        requestSelectedFilmAssetsIfNeeded()
        requestDurationProbesIfNeeded(
            episodes: episodesWithProbes,
            films: filmsWithProbes,
            matches: combinedMatches,
            filteredCandidates: filteredCandidates
        )
        regrade()
    }

    private func requestMovieCandidatesIfNeeded(
        episodes: [TitleDetailFile],
        films: [TitleDetailMemberFilm],
        medianEpisodeSeconds: Double?,
        seriesYear: Int?,
        seriesFacts: PosterContentFacts?
    ) {
        guard fixture == nil, drive == nil, !requestedMovieCandidates,
              let home, let title, let details = tmdb else { return }
        let hasUnmatchedFilm = films.contains { $0.lockedTMDBMovieID == nil }
        // Only search for episode outliers once a long duration is actually known — never for ordinary series with unknown-duration extras.
        let hasKnownOutlierEpisode: Bool = {
            let threshold = medianEpisodeSeconds.map { SeriesFilmMatcher.filmLengthThreshold(medianEpisodeSeconds: $0) }
                ?? SeriesFilmMatcher.minimumFilmSeconds
            return episodes.contains { file in
                file.manualPlacement == nil && !TitleDetailFormat.isRange(file) && file.duration >= threshold
            }
        }()
        guard hasUnmatchedFilm || hasKnownOutlierEpisode else { return }
        // Only the series' TMDB title (and original title) is ever sent — never a file or folder name (Decision 5).
        let searchTitles = [details.title, details.originalTitle].compactMap { $0 }.filter { !$0.isEmpty }
        guard !searchTitles.isEmpty else { return }
        requestedMovieCandidates = true
        let generation = runGeneration
        let task = Task { [weak self] in
            for await state in home.titleDetail.seriesMovieCandidates(
                for: title,
                seriesTitles: searchTitles,
                seriesYear: seriesYear,
                seriesFacts: seriesFacts
            ) {
                guard !Task.isCancelled, let self, self.runGeneration == generation else { break }
                if case .ready(let candidates, _) = state {
                    self.movieCandidates = candidates
                    self.recomputeSeriesFilmsAndLengthRules()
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
        guard fixture == nil, drive == nil, let home else { return }
        let generation = runGeneration
        // Decode local poster files for any hand-matched Home member films.
        for film in sortedFilms {
            if let posterFile = film.posterFile,
               filmLocalPosters[film.id] == nil,
               requestedFilmPosterFiles.insert(film.id).inserted {
                children.append(Task { [weak self] in
                    guard let image = await home.posters.image(at: posterFile, pixelWidth: FlayerMetrics.posterPixelWidth),
                          !Task.isCancelled, let self, self.runGeneration == generation else { return }
                    self.filmLocalPosters[film.id] = image
                    self.regrade()
                })
            }
            if let match = filmMatches[film.id] {
                if let poster = match.candidate?.poster {
                    request(poster, width: FlayerMetrics.posterPixelWidth)
                }
                if film.lockedTMDBMovieID != nil || selectedSeason == .films {
                    requestMovieDetails(movieID: match.tmdbMovieID)
                }
            }
        }
        // Always load full details, poster, backdrop, and cast portraits for the selected film.
        if let film = selectedFilm, let match = filmMatches[film.id] {
            requestMovieDetails(movieID: match.tmdbMovieID)
            if let details = filmDetails[match.tmdbMovieID] {
                loadFilmArt(details)
            } else if let backdrop = match.candidate?.backdrop {
                request(backdrop, width: FlayerMetrics.detailBackdropPixelWidth)
            }
        }
    }

    private func requestMovieDetails(movieID: String) {
        guard fixture == nil, drive == nil, let home,
              TMDBClient.validDetailProviderID(movieID),
              requestedMovieDetails.insert(movieID).inserted else { return }
        let generation = runGeneration
        let task = Task { [weak self] in
            for await state in home.titleDetail.movieDetails(movieID: movieID) {
                guard !Task.isCancelled, let self, self.runGeneration == generation else { break }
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
        if selectedSeason == .films, selectedFilmMatch?.tmdbMovieID != nil {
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
              home.preferences.value.onlinePosterMatching else { return }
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
        durationProbeTask?.cancel()
        durationProbeTask = nil
        seasonLoadTasks = [:]
        movieCandidatesTask = nil
        movieDetailTasks = [:]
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

    private func setBackdrop(_ image: NSImage?) {
        backdrop = image
        regrade()
    }

    private var activeBackdropGroundSource: NSImage? {
        if !local.isDrive, selectedSeason == .films, let film = selectedFilm {
            if let img = (selectedFilmDetails?.backdrop ?? selectedFilmMatch?.candidate?.backdrop).flatMap({ images[$0] }) {
                return img
            }
            if let img = filmPosterImage(for: film) {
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
                guard let self, let image = await self.fetch(backdrop, width: FlayerMetrics.detailBackdropPixelWidth), !Task.isCancelled else { return }
                withAnimation(FlayerMotion.optional(FlayerMotion.standard, reduceMotion: FlayerAccessibility.reduceMotion)) { self.tmdbBackdrop = image }
                self.regrade()
            })
        }
        // The wall's poster wins; TMDB's only stands in when the wall has none.
        if poster == nil, let remote = details.poster {
            children.append(Task { [weak self] in
                guard let self, let image = await self.fetch(remote, width: FlayerMetrics.posterPixelWidth), self.poster == nil, !Task.isCancelled else { return }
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
        guard fixture == nil, requestedImages.insert(image).inserted else { return }
        children.append(Task { [weak self] in
            guard let self, let decoded = await self.fetch(image, width: width), !Task.isCancelled else { return }
            withAnimation(FlayerMotion.optional(FlayerMotion.standard, reduceMotion: FlayerAccessibility.reduceMotion)) { self.images[image] = decoded }
            self.regrade()
        })
    }

    /// The frame of a local file (an episode row's still when TMDB has none), decoded off the main actor.
    func requestFrame(_ url: URL, width: Int = FlayerMetrics.detailStillPixelWidth) {
        if let drive { requestDriveFrame(url, drive: drive); return }
        guard fixture == nil, let home, requestedFrames.insert(url).inserted else { return }
        children.append(Task { [weak self] in
            guard let decoded = await home.posters.image(at: url, pixelWidth: width), !Task.isCancelled else { return }
            self?.frames[url] = decoded
        })
    }

    private func fetch(_ image: TMDBDetailImage, width: Int) async -> NSImage? {
        guard let home, let title else { return nil }
        return await home.titleDetail.onlineImage(image, for: title, pixelWidth: width)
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
        } else {
            requestSelectedSeasonPoster()
        }
        regrade()
    }

    func select(filmKey id: String) {
        userSelectedFilm = true
        userSelectedFilmKey = id
        guard selectedFilmKey != id else { return }
        selectedFilmKey = id
        requestSelectedFilmAssetsIfNeeded()
        regrade()
    }

    /// A numbered season (and the specials) asks for its TMDB data when it is shown. The unnumbered group (file names without a
    /// season, as most anime releases are named) asks, once TMDB's season list is there, for the seasons its episode numbers fall in.
    private func requestSeasonForSelection() {
        guard fixture == nil, title != nil, local.kind == .series, let id = selectedSeason else { return }
        if id == .films {
            requestSelectedFilmAssetsIfNeeded()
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
        guard fixture == nil, drive == nil, let home, let title = self.title else {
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
            for await state in home.titleDetail.seasonDetails(for: title, seasonNumber: number, originalLanguage: original) {
                guard !Task.isCancelled, let self, self.runGeneration == generation else { break }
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
        if let ep = local.files.first(where: { $0.id == fileID }) { return ep }
        if let film = local.film(forFileID: fileID) {
            return film.files.first(where: { $0.id == fileID }) ?? film.file
        }
        return nil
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
        guard !result.historyOff else { return result }
        home.model.refresh()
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

    /// Saves a hand-picked TMDB movie match for a film row (`media_placement.tmdb_ref`, plus `artwork` lock when it has a Home key).
    func chooseFilmMatch(_ candidate: ArtworkSearchCandidate, for film: TitleDetailMemberFilm) async -> Bool {
        guard fixture == nil, drive == nil, let home, let title,
              let artworkStore = home.library.artworkStore else { return false }
        let persist = home.preferences.value.persistHistory
        let paths = film.allURLs.compactMap { MediaLibrary.placementPath(for: $0, drives: drives) }
        guard !paths.isEmpty else { return false }
        if let homeKey = film.homeKey, let filmTitle = title.memberFilms.first(where: { $0.title.key == homeKey })?.title {
            _ = await home.choose(candidate, for: filmTitle)
        }
        do {
            try artworkStore.setPlacements(
                paths: paths,
                role: .film,
                seriesKey: title.key,
                tmdbRef: candidate.providerID,
                preserveExistingTMDBRef: false,
                persistHistory: persist
            )
        } catch {
            return false
        }
        // Clear cached poster & reload movie details for the newly selected movie ID.
        requestedMovieDetails.remove(candidate.providerID)
        settledMovieDetails.remove(candidate.providerID)
        home.model.refresh()
        await reloadHomeLocal()
        requestMovieDetails(movieID: candidate.providerID)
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
        if !home.preferences.value.onlinePosterMatching || !historyOn {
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
        guard fixture == nil, drive == nil, let home, let title else { return }
        let generation = runGeneration
        localReloadGeneration &+= 1
        let reloadSeq = localReloadGeneration
        localReloadTask?.cancel()
        let service = home.titleDetail
        await withCheckedContinuation { (firstApplied: CheckedContinuation<Void, Never>) in
            var resumed = false
            let resumeOnce = {
                guard !resumed else { return }
                resumed = true
                firstApplied.resume()
            }
            localReloadTask = Task { [weak self] in
                defer { resumeOnce() }
                for await detail in service.localDetailsUpdates(for: title) {
                    guard !Task.isCancelled, let self,
                          self.runGeneration == generation,
                          self.localReloadGeneration == reloadSeq,
                          detail.titleKey == title.key else { return }
                    self.applyHomeLocal(detail)
                    resumeOnce()
                }
            }
        }
    }

    /// Opens an alternate copy of an episode row from the context menu using that copy's own resume position.
    func playAlternate(url: URL, fileID: Int64, session: FlayerSession,
                       drives: (any RemoteDriveResolving)? = nil) {
        guard drive == nil, let file = local.files.first(where: { $0.id == fileID }),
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
            // A drive file is opened through its provider (the browser resolves the address and builds the queue); the request only says
            // which file and whether to start over.
            guard case .url(let url) = request.source, let file = local.files.first(where: { $0.url == url }) else { return }
            drive.play(file, request.startTime == 0)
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

    /// Looks the title up online through the seam while the clicked file's picture is read; the local content never waits for either.
    private func runDrive(_ drive: DriveDetailBinding) async {
        guard fixture == nil else { return }
        stopDriveWork()
        requestedFrames = []
        driveRunStarted = true
        regrade()
        if drive.canLookUp { resetDriveRowPicturesForOnlineLookup() }
        if let file = local.playbackFile { requestDriveFrame(file.url, drive: drive) }
        guard drive.canLookUp else { return }
        let key = lookupKey(for: drive)
        driveLookupKey = key
        let task = Task<Void, Never> { [weak self] in await self?.runDriveLookup(drive, key: key) }
        driveLookupTask = task
        await task.value
    }

    private func runDriveLookup(_ drive: DriveDetailBinding, key: DriveLookupKey) async {
        enrichment = .loading
        let result = await drive.lookup()
        guard !Task.isCancelled, driveLookupKey == key else { return }
        withAnimation(FlayerMotion.optional(FlayerMotion.standard, reduceMotion: FlayerAccessibility.reduceMotion)) {
            enrichment = result.enrichment
            seasonData = result.seasons
            if !result.images.isEmpty { images.merge(result.images) { _, new in new } }
            if let image = result.backdrop { tmdbBackdrop = image }
        }
        if let image = result.poster { setPoster(image) } else { regrade() }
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
            if let image = result.image {
                setBackdrop(image)
            }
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

    private func driveLocalChanged(_ next: TitleDetailLocal) {
        baseLocal = next
        local = next
        if selectedSeason.map({ id in next.seasons.contains { $0.id == id } }) != true { selectedSeason = TitleDetailEpisodes.initialSeason(next) }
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
        durationProbeTask?.cancel()
        pulseTask?.cancel()
        for task in children { task.cancel() }
        driveLookupTask?.cancel()
        for task in driveLookupImageTasks { task.cancel() }
    }
}
