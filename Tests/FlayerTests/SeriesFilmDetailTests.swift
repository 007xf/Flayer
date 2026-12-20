import Foundation
import Testing
@testable import Flayer

private final class FilmSearchStubTransport: ArtworkTransport, @unchecked Sendable {
    private let lock = NSLock()
    private var requests: [URL] = []
    private let handler: @Sendable (URL) -> (status: Int, body: Data)

    init(handler: @escaping @Sendable (URL) -> (status: Int, body: Data)) {
        self.handler = handler
    }

    var recordedURLs: [URL] {
        lock.lock(); defer { lock.unlock() }
        return requests
    }

    func send(_ request: ArtworkHTTPRequest) async throws -> ArtworkHTTPResponse {
        lock.withLock { requests.append(request.url) }
        let reply = handler(request.url)
        return ArtworkHTTPResponse(status: reply.status, body: reply.body)
    }
}

private final class ReadyFilmDriveProvider: RemoteDriveProvider, @unchecked Sendable {
    let id: String
    let displayName: String
    let baseURL: URL
    private let ready: Bool
    private let listings: [String: [NetworkShareEntry]]

    init(id: String, displayName: String, baseURL: URL, ready: Bool, listings: [String: [NetworkShareEntry]]) {
        self.id = id
        self.displayName = displayName
        self.baseURL = WebDAVClient.directoryURL(baseURL)
        self.ready = ready
        self.listings = listings
    }

    var rootFolder: RemoteDriveFolder { RemoteDriveFolder(url: baseURL) }

    func list(_ folder: RemoteDriveFolder) async throws -> [NetworkShareEntry] {
        listings[WebDAVClient.directoryURL(folder.url).absoluteString] ?? []
    }

    func listIfReady(_ folder: RemoteDriveFolder) async -> [NetworkShareEntry]? {
        guard ready else { return nil }
        return listings[WebDAVClient.directoryURL(folder.url).absoluteString]
    }

    func ownership(of url: URL) -> Int? {
        WebDAVClient.isInside(url, base: baseURL) ? WebDAVClient.pathComponents(baseURL).count : nil
    }

    func playbackSource(for entry: NetworkShareEntry) async throws -> MediaSource { stableSource(for: entry) }
    func downloadSubtitle(_ entry: NetworkShareEntry) async throws -> URL { throw URLError(.resourceUnavailable) }
}

private final class ConcurrencyTracker: @unchecked Sendable {
    private let lock = NSLock()
    private var active = 0
    private(set) var maxActive = 0
    private(set) var probedURLs: [URL] = []

    func enter(_ url: URL) {
        lock.lock()
        active += 1
        if active > maxActive { maxActive = active }
        probedURLs.append(url)
        lock.unlock()
    }

    func leave() {
        lock.lock()
        active -= 1
        lock.unlock()
    }
}

@Suite("Series films: title detail discovery, matching, length fallback, and queues")
struct SeriesFilmDetailTests {
    private static let epoch = Date(timeIntervalSince1970: 1_760_000_000)

    private static func makeTempDir() throws -> URL {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("flayer-films-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private static func makeTMDBClient(transport: any ArtworkTransport) -> TMDBClient {
        let clock = FakeArtworkClock()
        let queue = ArtworkRequestQueue(transport: transport, clock: clock, minimumInterval: 0)
        let key = ResolvedMetadataKey(secret: MetadataSecret("test-tmdb-key-12345"), origin: .saved)
        return TMDBClient(key: key, queue: queue, clock: clock, userAgent: "FlayerTests/1.0")
    }

    @Test func folderDiscovererFindsFilmsFolderOnLocalDiskAndIgnoresDeeperSubfolders() async throws {
        let root = try Self.makeTempDir()
        defer { try? FileManager.default.removeItem(at: root) }
        let seriesRoot = root.appendingPathComponent("（2006）星环战记", isDirectory: true)
        let s01 = seriesRoot.appendingPathComponent("S01", isDirectory: true)
        let s02 = seriesRoot.appendingPathComponent("S02", isDirectory: true)
        let filmsDir = seriesRoot.appendingPathComponent("剧场版合集", isDirectory: true)
        let subDir = filmsDir.appendingPathComponent("特典", isDirectory: true)
        for dir in [s01, s02, filmsDir, subDir] {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        }
        let ep1 = s01.appendingPathComponent("【星环战记】【01】.mkv")
        let ep2 = s02.appendingPathComponent("【星环战记】【01】.mkv")
        let film1 = filmsDir.appendingPathComponent("【Ⅰ 起源】【01】.mkv")
        let film2 = filmsDir.appendingPathComponent("【Ⅱ 叛途】【02】.mkv")
        let film3 = filmsDir.appendingPathComponent("【Ⅲ 王道】【03】.mkv")
        let film4 = filmsDir.appendingPathComponent("【Ⅳ 复活的星环】.mkv")
        let nestedBonus = subDir.appendingPathComponent("making_of.mkv")
        for file in [ep1, ep2, film1, film2, film3, film4, nestedBonus] {
            FileManager.default.createFile(atPath: file.path, contents: Data())
        }

        let discoverer = TitleDetailFolderDiscoverer(cacheLifetime: 0)
        let existingEpisode = TitleDetailFile(id: 1, url: ep1, title: "01", season: 1, episode: 1, duration: 1440)
        let result = await discoverer.discoverAll(
            existingFiles: [existingEpisode],
            existingFilmURLs: [film1],
            keys: ["星环战记|2006"],
            isSeries: true
        )

        #expect(result.episodeFiles.map(\.url.lastPathComponent) == ["【星环战记】【01】.mkv"])
        let discoveredFilmNames = Set(result.filmFiles.map(\.url.lastPathComponent))
        #expect(discoveredFilmNames == ["【Ⅱ 叛途】【02】.mkv", "【Ⅲ 王道】【03】.mkv", "【Ⅳ 复活的星环】.mkv"],
                "film1 is deduplicated, films 2-4 are discovered, and deeper subfolder making_of.mkv is ignored")
    }

    @Test func folderDiscovererFindsFilmsFolderOnReadyDriveAndDoesNotCrowdOutAfterFourSeasons() async throws {
        let base = URL(string: "http://127.0.0.1:18080/dav/")!
        let rootURL = URL(string: "http://127.0.0.1:18080/dav/Anime/StarRing/")!
        let s1 = rootURL.appendingPathComponent("S01/", isDirectory: true)
        let s2 = rootURL.appendingPathComponent("S02/", isDirectory: true)
        let s3 = rootURL.appendingPathComponent("S03/", isDirectory: true)
        let s4 = rootURL.appendingPathComponent("S04/", isDirectory: true)
        let films = rootURL.appendingPathComponent("剧场版合集/", isDirectory: true)
        let ep1 = s1.appendingPathComponent("S01E01.mkv")
        let film2 = films.appendingPathComponent("Movie02.mkv")
        let nested = films.appendingPathComponent("Extras/", isDirectory: true)

        let listings: [String: [NetworkShareEntry]] = [
            rootURL.absoluteString: [
                NetworkShareEntry(url: s1, name: "S01", kind: .folder, size: nil, modified: nil),
                NetworkShareEntry(url: s2, name: "S02", kind: .folder, size: nil, modified: nil),
                NetworkShareEntry(url: s3, name: "S03", kind: .folder, size: nil, modified: nil),
                NetworkShareEntry(url: s4, name: "S04", kind: .folder, size: nil, modified: nil),
                NetworkShareEntry(url: films, name: "剧场版合集", kind: .folder, size: nil, modified: nil),
            ],
            s1.absoluteString: [NetworkShareEntry(url: ep1, name: "S01E01.mkv", kind: .media, size: nil, modified: nil)],
            s2.absoluteString: [],
            s3.absoluteString: [],
            s4.absoluteString: [],
            films.absoluteString: [
                NetworkShareEntry(url: film2, name: "Movie02.mkv", kind: .media, size: nil, modified: nil),
                NetworkShareEntry(url: nested, name: "Extras", kind: .folder, size: nil, modified: nil),
            ],
        ]

        let readyRegistry = RemoteDriveRegistry()
        readyRegistry.setProviders([ReadyFilmDriveProvider(id: "drv", displayName: "Drive", baseURL: base, ready: true, listings: listings)], for: RemoteDriveGroup("ready"))
        let discoverer = TitleDetailFolderDiscoverer(drives: readyRegistry, acceptsRemote: { readyRegistry.owns($0) }, cacheLifetime: 0)
        let existing = TitleDetailFile(id: 1, url: ep1, title: "S01E01", season: 1, episode: 1)
        let result = await discoverer.discoverAll(existingFiles: [existing], keys: ["starring"], isSeries: true)
        #expect(result.filmFiles.map(\.url) == [film2], "four season folders must not crowd out sibling films folder")

        let unreadyRegistry = RemoteDriveRegistry()
        unreadyRegistry.setProviders([ReadyFilmDriveProvider(id: "drv", displayName: "Drive", baseURL: base, ready: false, listings: listings)], for: RemoteDriveGroup("unready"))
        let passiveDiscoverer = TitleDetailFolderDiscoverer(drives: unreadyRegistry, acceptsRemote: { unreadyRegistry.owns($0) }, cacheLifetime: 0)
        let passiveResult = await passiveDiscoverer.discoverAll(existingFiles: [existing], keys: ["starring"], isSeries: true)
        #expect(passiveResult.filmFiles.isEmpty, "unready drive returns empty without launching helper")
    }

    @Test func manualPlacementsMoveFilesAcrossGroupsAndRespectSeasonOrUnnumberedForRegular() {
        let epURL = URL(fileURLWithPath: "/private/fixture/（2006）星环战记/S01/E03.mkv")
        let specialInS01URL = URL(fileURLWithPath: "/private/fixture/（2006）星环战记/S01/OVA.mkv")
        let filmInMoviesURL = URL(fileURLWithPath: "/private/fixture/（2006）星环战记/剧场版合集/【Ⅱ 叛途】【02】.mkv")
        let removedFilmURL = URL(fileURLWithPath: "/private/fixture/（2006）星环战记/剧场版合集/【Ⅲ 王道】【03】.mkv")

        let ep = TitleDetailFile(id: 1, url: epURL, title: "E03", season: 1, episode: 3, duration: 1440)
        let special = TitleDetailFile(id: 2, url: specialInS01URL, title: "OVA", season: 0, isSpecial: true, duration: 1500)
        let film2 = TitleDetailFile(id: -2, url: filmInMoviesURL, title: "【Ⅱ 叛途】【02】", duration: 7980)
        let film3 = TitleDetailFile(id: -3, url: removedFilmURL, title: "【Ⅲ 王道】【03】", duration: 8400)

        let placements: [String: MediaPlacementRecord] = [
            epURL.path: MediaPlacementRecord(path: epURL.path, role: .special, seriesKey: "星环战记|2006", tmdbRef: nil, updatedAt: Self.epoch),
            specialInS01URL.path: MediaPlacementRecord(path: specialInS01URL.path, role: .episode, seriesKey: "星环战记|2006", tmdbRef: nil, updatedAt: Self.epoch),
            filmInMoviesURL.path: MediaPlacementRecord(path: filmInMoviesURL.path, role: .episode, seriesKey: "星环战记|2006", tmdbRef: nil, updatedAt: Self.epoch),
            removedFilmURL.path: MediaPlacementRecord(path: removedFilmURL.path, role: .standalone, seriesKey: nil, tmdbRef: nil, updatedAt: Self.epoch),
        ]

        let applied = TitleDetailLocalReader.applyPlacements(
            episodeFiles: [ep, special],
            memberFilms: [],
            discoveredFilmFiles: [film2, film3],
            placementsByPath: placements,
            seriesKeys: ["星环战记|2006"],
            seriesTitles: ["星环战记"]
        )

        #expect(applied.films.isEmpty, "film2 moved to regular episode, film3 marked standalone")
        let movedEp = applied.episodes.first { $0.url == epURL }
        #expect(movedEp?.season == 0 && movedEp?.isSpecial == true && movedEp?.episode == nil && movedEp?.placementNote == .manual)

        let promotedSpecial = applied.episodes.first { $0.url == specialInS01URL }
        #expect(promotedSpecial?.season == 1 && promotedSpecial?.isSpecial == false && promotedSpecial?.placementNote == .manual,
                "归为 正片 on S01/OVA.mkv sends it to its folder's season (S01)")

        let promotedFilm = applied.episodes.first { $0.url == filmInMoviesURL }
        #expect(promotedFilm?.season == nil && promotedFilm?.isSpecial == false && promotedFilm?.placementNote == .manual,
                "归为 正片 on 剧场版合集/ sends it to 未编号 because the parent folder has no season")
    }

    @Test func tmdbMovieSearchSendsOnlySeriesTitleFiltersUnrelatedAndCachesSevenDays() async throws {
        let dir = try Self.makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        let payload: [String: Any] = [
            "results": [
                ["id": 101, "title": "星环战记 Ⅰ 起源", "release_date": "2017-10-21", "poster_path": "/p1.jpg"],
                ["id": 102, "title": "星环战记 Ⅱ 叛途", "release_date": "2018-02-10", "poster_path": "/p2.jpg"],
                ["id": 103, "title": "星环战记 Ⅲ 王道", "release_date": "2018-05-26", "poster_path": "/p3.jpg"],
                ["id": 104, "title": "星环战记 复活的星环", "release_date": "2019-02-09", "poster_path": "/p4.jpg"],
                ["id": 999, "title": "毫不相干的电影", "release_date": "2020-01-01", "poster_path": "/p9.jpg"],
                ["id": 998, "title": "星环战记 成人番外", "adult": true, "release_date": "2021-01-01"],
            ]
        ]
        let body = try JSONSerialization.data(withJSONObject: payload)
        let transport = FilmSearchStubTransport { _ in (200, body) }
        let client = Self.makeTMDBClient(transport: transport)

        let candidates = try await client.searchSeriesMovies(titles: ["星环战记"], language: "zh-Hans")
        #expect(candidates.map(\.id) == ["101", "102", "103", "104"])
        #expect(transport.recordedURLs.count == 1)
        let queryItems = URLComponents(url: transport.recordedURLs[0], resolvingAgainstBaseURL: false)?.queryItems ?? []
        let sentQuery = queryItems.first(where: { $0.name == "query" })?.value
        #expect(sentQuery == "星环战记", "only the series TMDB title may be sent, never a filename")
        #expect(queryItems.first(where: { $0.name == "include_adult" })?.value == "false")

        // Verify 7-day caching and generation clear in TitleDetailCache.
        let clears = ClearCounter()
        let cache = TitleDetailCache(directory: dir.appendingPathComponent("detail-cache"), clears: clears)
        let entry = TitleDetailCache.Entry(value: candidates, expiresAt: Self.epoch.addingTimeInterval(TitleDetailCache.lifetime))
        let encoded = try JSONEncoder().encode(entry)
        #expect(client.detailCacheDataIsSafe(encoded))
        cache.write(encoded, key: "series-movies/555/zh-CN", extension: "json", generation: clears.value)
        let hit = cache.read([TMDBMovieCandidate].self, key: "series-movies/555/zh-CN", generation: clears.value)
        #expect(hit?.value.map(\.id) == ["101", "102", "103", "104"])

        // Clearing cache invalidates the generation.
        clears.increment {
            try? FileManager.default.removeItem(at: cache.directory)
        }
        let afterClear = cache.read([TMDBMovieCandidate].self, key: "series-movies/555/zh-CN", generation: clears.value)
        #expect(afterClear == nil)
    }

    @Test func ownersFourFilmsMatchOneToOneSortByReleaseDateAndSkipRuntimeFetches() {
        let f1URL = URL(fileURLWithPath: "/private/fixture/（2006）星环战记/剧场版合集/【Ⅰ 起源】【01】.mkv")
        let f2URL = URL(fileURLWithPath: "/private/fixture/（2006）星环战记/剧场版合集/【Ⅱ 叛途】【02】.mkv")
        let f3URL = URL(fileURLWithPath: "/private/fixture/（2006）星环战记/剧场版合集/【Ⅲ 王道】【03】.mkv")
        let f4URL = URL(fileURLWithPath: "/private/fixture/（2006）星环战记/剧场版合集/【Ⅳ 复活的星环】.mkv")

        let films: [TitleDetailMemberFilm] = [
            TitleDetailMemberFilm(
                id: "untitled-f1", homeKey: "untitled-f1",
                file: TitleDetailFile(id: 10, url: f1URL, title: "f1", duration: 8100, resumePosition: 2000, lastPlayed: Self.epoch),
                lockedTMDBMovieID: "101", isUserLocked: true, matchedTitle: "星环战记 Ⅰ 起源", matchedYear: 2017,
                descriptor: SeriesFilmRules.parseFilmDescriptor(from: f1URL, seriesTitles: ["星环战记"])
            ),
            TitleDetailMemberFilm(
                id: "film-path:f4",
                file: TitleDetailFile(id: -4, url: f4URL, title: "f4"),
                descriptor: SeriesFilmRules.parseFilmDescriptor(from: f4URL, seriesTitles: ["星环战记"])
            ),
            TitleDetailMemberFilm(
                id: "film-path:f3",
                file: TitleDetailFile(id: -3, url: f3URL, title: "f3"),
                descriptor: SeriesFilmRules.parseFilmDescriptor(from: f3URL, seriesTitles: ["星环战记"])
            ),
            TitleDetailMemberFilm(
                id: "film-path:f2",
                file: TitleDetailFile(id: -2, url: f2URL, title: "f2"),
                descriptor: SeriesFilmRules.parseFilmDescriptor(from: f2URL, seriesTitles: ["星环战记"])
            ),
        ]

        let candidates: [TMDBMovieCandidate] = [
            TMDBMovieCandidate(id: "101", title: "星环战记 Ⅰ 起源", releaseDate: "2017-10-21"),
            TMDBMovieCandidate(id: "102", title: "星环战记 Ⅱ 叛途", releaseDate: "2018-02-10"),
            TMDBMovieCandidate(id: "103", title: "星环战记 Ⅲ 王道", releaseDate: "2018-05-26"),
            TMDBMovieCandidate(id: "104", title: "星环战记 复活的星环", releaseDate: "2019-02-09"),
        ]

        let matches = SeriesFilmMatcher.matchFilms(films: films, candidates: candidates, seriesTitles: ["星环战记"])
        #expect(matches["untitled-f1"]?.tmdbMovieID == "101")
        #expect(matches["film-path:f2"]?.tmdbMovieID == "102")
        #expect(matches["film-path:f3"]?.tmdbMovieID == "103")
        #expect(matches["film-path:f4"]?.tmdbMovieID == "104")

        // No runtime fetches needed because every film matched without length fallback.
        let needed = SeriesFilmMatcher.candidateIDsNeedingRuntime(
            films: films, candidates: candidates, existingMatches: matches,
            candidateDetails: [:], episodeFiles: [], medianEpisodeSeconds: 1440
        )
        #expect(needed.isEmpty)

        let sorted = SeriesFilmMatcher.sortFilms(films, matches: matches) { film, match in
            match?.candidate?.title ?? film.descriptor.fallbackTitle(prefix: "剧场版")
        }
        #expect(sorted.map(\.id) == ["untitled-f1", "film-path:f2", "film-path:f3", "film-path:f4"])
    }

    @Test func ambiguousFilmStaysUnmatchedWithParsedFallbackTitle() {
        let urlA = URL(fileURLWithPath: "/private/fixture/星环战记/剧场版/【Ⅰ 序章】.mkv")
        let urlB = URL(fileURLWithPath: "/private/fixture/星环战记/剧场版/【Ⅰ 剧场版】.mkv")
        let filmA = TitleDetailMemberFilm(
            id: "a", file: TitleDetailFile(id: -1, url: urlA, title: "【Ⅰ 序章】"),
            descriptor: SeriesFilmRules.parseFilmDescriptor(from: urlA, seriesTitles: ["星环战记"])
        )
        let filmB = TitleDetailMemberFilm(
            id: "b", file: TitleDetailFile(id: -2, url: urlB, title: "【Ⅰ 剧场版】"),
            descriptor: SeriesFilmRules.parseFilmDescriptor(from: urlB, seriesTitles: ["星环战记"])
        )
        let candidates = [TMDBMovieCandidate(id: "101", title: "星环战记 Ⅰ 起源", releaseDate: "2017-10-21")]

        let matches = SeriesFilmMatcher.matchFilms(films: [filmA, filmB], candidates: candidates, seriesTitles: ["星环战记"])
        #expect(matches.isEmpty, "two films contending for part 1 must stay unmatched")
        #expect(filmA.descriptor.fallbackTitle(prefix: "剧场版") == "剧场版 Ⅰ · 序章")
    }

    @Test func lengthRulePromotesUnusableNamedFilmInSeasonFolderAndRespectsAmbiguityAndManualOverrides() {
        let ep1 = TitleDetailFile(id: 1, url: URL(fileURLWithPath: "/private/fixture/星环战记/S01/E01.mkv"), title: "E01", season: 1, episode: 1, duration: 24 * 60)
        let ep2 = TitleDetailFile(id: 2, url: URL(fileURLWithPath: "/private/fixture/星环战记/S01/E02.mkv"), title: "E02", season: 1, episode: 2, duration: 24 * 60)
        let ep3 = TitleDetailFile(id: 3, url: URL(fileURLWithPath: "/private/fixture/星环战记/S01/E03.mkv"), title: "E03", season: 1, episode: 3, duration: 24 * 60)
        let outlier = TitleDetailFile(id: 4, url: URL(fileURLWithPath: "/private/fixture/星环战记/S01/a1b2c3d4e5f6.mkv"), title: "a1b2c3d4e5f6", season: 1, episode: nil, duration: 135 * 60)
        let multiEpRange = TitleDetailFile(id: 5, url: URL(fileURLWithPath: "/private/fixture/星环战记/S01/E04-E08.mkv"), title: "E04-E08", season: 1, episode: 4, episodeEnd: 8, duration: 112 * 60)

        let candidates = [
            TMDBMovieCandidate(id: "101", title: "星环战记 Ⅰ 起源", releaseDate: "2017-10-21"),
            TMDBMovieCandidate(id: "104", title: "星环战记 复活的星环", releaseDate: "2019-02-09"),
        ]
        let details: [String: TMDBTitleDetails] = [
            "101": TMDBTitleDetails(title: "星环战记 Ⅰ 起源", runtimeMinutes: 135, releaseDate: "2017-10-21"),
            "104": TMDBTitleDetails(title: "星环战记 复活的星环", runtimeMinutes: 112, releaseDate: "2019-02-09"),
        ]

        let median = SeriesFilmMatcher.medianEpisodeDuration(files: [ep1, ep2, ep3, outlier, multiEpRange], tmdbRuntimeMinutes: 24)
        #expect(median == 1440.0)

        let result = SeriesFilmMatcher.classifyByLength(
            episodeFiles: [ep1, ep2, ep3, outlier, multiEpRange],
            existingFilmMatches: [:],
            movieCandidates: candidates,
            movieDetails: details,
            season0Episodes: [],
            claimedSpecialNumbers: [],
            medianEpisodeSeconds: median,
            seriesTitles: ["星环战记"],
            folderLabel: { _ in "第 1 季" }
        )

        #expect(result.promotedFilms.count == 1)
        #expect(result.promotedFilms[0].file.id == 4)
        #expect(result.promotedFilms[0].placementNote == .byLengthFilm(folderLabel: "第 1 季", fileMinutes: 135, episodeMinutes: 24))
        #expect(result.promotedFilmMatches[result.promotedFilms[0].id]?.tmdbMovieID == "101")
        #expect(result.episodeFiles.map(\.id) == [1, 2, 3, 5], "multi-episode range is never promoted as a film")

        // When two candidates share 135 min (±3%), ambiguity blocks promotion.
        let ambiguousDetails: [String: TMDBTitleDetails] = [
            "101": TMDBTitleDetails(title: "星环战记 Ⅰ 起源", runtimeMinutes: 135),
            "104": TMDBTitleDetails(title: "星环战记 Ⅱ 叛途", runtimeMinutes: 133),
        ]
        let ambiguous = SeriesFilmMatcher.classifyByLength(
            episodeFiles: [ep1, ep2, ep3, outlier],
            existingFilmMatches: [:],
            movieCandidates: candidates,
            movieDetails: ambiguousDetails,
            season0Episodes: [],
            claimedSpecialNumbers: [],
            medianEpisodeSeconds: median,
            seriesTitles: ["星环战记"]
        )
        #expect(ambiguous.promotedFilms.isEmpty, "ambiguous candidate runtimes must not promote")
    }

    @Test func specialMatcherLengthTierAndManualMatchTierFollowDecisionRules() {
        let epShort = TMDBEpisodeDetails(number: 1, name: "Mini Short", runtimeMinutes: 12)
        let epNormalLike = TMDBEpisodeDetails(number: 2, name: "Recap Normal", runtimeMinutes: 24)
        let epLongOva = TMDBEpisodeDetails(number: 3, name: "Long OVA", runtimeMinutes: 48)

        let shortFile = TitleDetailFile(id: 1, url: URL(fileURLWithPath: "/private/fixture/Show/Specials/clip_a.mkv"), title: "clip_a", season: 0, isSpecial: true, duration: 12 * 60 + 30)
        let normalLikeFile = TitleDetailFile(id: 2, url: URL(fileURLWithPath: "/private/fixture/Show/Specials/clip_b.mkv"), title: "clip_b", season: 0, isSpecial: true, duration: 24 * 60)
        let manualFile = TitleDetailFile(id: 3, url: URL(fileURLWithPath: "/private/fixture/Show/Specials/clip_c.mkv"), title: "clip_c", season: 0, isSpecial: true, duration: 12 * 60)

        let matched = TitleDetailSpecialMatcher.match(
            files: [shortFile, normalLikeFile, manualFile],
            episodes: [epShort, epNormalLike, epLongOva],
            expectedSeasonCount: 3,
            seriesTitles: ["Show"],
            medianEpisodeSeconds: 24 * 60,
            manualMatches: [3: 3]
        )

        #expect(matched[3]?.number == 3, "manual tmdb_ref always wins")
        #expect(matched[1]?.number == 1, "12.5 min special uniquely matches 12 min Season 0 episode")
        #expect(matched[2] == nil, "24 min Season 0 runtime within ±3 min of regular 24 min episode length must not match by length")
    }

    @Test func queueNextUpAndDriveDetailIsolationHoldForSeriesWithFilms() {
        let ep1 = TitleDetailFile(id: 1, url: URL(fileURLWithPath: "/private/fixture/星环战记/S01/E01.mkv"), title: "E01", season: 1, episode: 1, watched: true)
        let ep2 = TitleDetailFile(id: 2, url: URL(fileURLWithPath: "/private/fixture/星环战记/S01/E02.mkv"), title: "E02", season: 1, episode: 2, watched: true)
        let movedSpecial = TitleDetailFile(id: 3, url: URL(fileURLWithPath: "/private/fixture/星环战记/S01/Extra.mkv"), title: "Extra", season: 0, isSpecial: true, watched: false, placementNote: .manual)
        let film1File = TitleDetailFile(id: 10, url: URL(fileURLWithPath: "/private/fixture/星环战记/剧场版合集/F1.mkv"), title: "F1", duration: 8100, resumePosition: 1000)
        let film2File = TitleDetailFile(id: 11, url: URL(fileURLWithPath: "/private/fixture/星环战记/剧场版合集/F2.mkv"), title: "F2", duration: 7980)
        let film1 = TitleDetailMemberFilm(id: "f1", file: film1File)
        let film2 = TitleDetailMemberFilm(id: "f2", file: film2File)

        let local = TitleDetailLocal(
            titleKey: "星环战记|2006", displayTitle: "星环战记", year: 2006, kind: .series,
            files: [ep1, ep2, movedSpecial], films: [film1, film2], initialFilmKey: "f1",
            fileExists: { _ in true }
        )

        #expect(local.nextUp == nil, "nextUp never selects a film or a manually moved special")
        #expect(TitleDetailEpisodes.initialSeason(local) == .films, "opening while resuming a film selects 剧场版")
        #expect(TitleDetailEpisodes.options(local).map(\.id) == [.films, .specials, .numbered(1)], "picker order: 剧场版, 特别篇, 第 1 季")

        // Episode queue never contains films.
        let episodeQueue = TitleDetailQueueBuilder.sources(for: local, targetURL: ep2.url, fileExists: { _ in true })
        #expect(episodeQueue.map(\.url) == [ep1.url, ep2.url])

        // Film queue contains ONLY that 1 film.
        let filmQueue = TitleDetailQueueBuilder.sources(for: local, targetURL: film1File.url, fileExists: { _ in true })
        #expect(filmQueue.map(\.url) == [film1File.url])

        // Origin URLs include films so closing playback returns to the series page.
        let origins = TitleDetailQueueBuilder.originURLs(for: local)
        #expect(origins.contains(film1File.url) && origins.contains(film2File.url) && origins.contains(ep1.url))

        // Decision 14: Drive detail pages never show films.
        let driveLocal = TitleDetailLocal(
            titleKey: "星环战记|2006", displayTitle: "星环战记", year: 2006, kind: .series,
            files: [ep1, ep2], isDrive: true, films: [film1, film2], initialFilmKey: "f1",
            fileExists: { _ in true }
        )
        #expect(driveLocal.films.isEmpty)
        #expect(driveLocal.initialFilmKey == nil)
        #expect(!TitleDetailEpisodes.options(driveLocal).contains { $0.id == .films })
    }

    @Test @MainActor func boundedDurationProbeCapsConcurrencyAtTwoAndPromotesOutlierToFilms() async throws {
        let rig = try HomeLibraryRig(label: "duration-probe")
        defer { rig.finish() }
        let library = rig.library

        let tracker = ConcurrencyTracker()
        let s01Folder = "/private/fixture/星环战记/S01"
        let filmsFolder = "/private/fixture/星环战记/剧场版合集"
        let (id1, ep1URL) = try rig.insert("E01.mkv", daysAgo: 2, duration: 1440, position: 0, watched: true, folder: s01Folder)
        let (id2, ep2URL) = try rig.insert("E02.mkv", daysAgo: 1, duration: 1440, position: 0, watched: false, folder: s01Folder)
        let (id3, u1) = try rig.insert("unknown_a.mkv", daysAgo: 3, duration: 0, position: 0, watched: false, folder: s01Folder)
        let (id4, u2) = try rig.insert("unknown_b.mkv", daysAgo: 4, duration: 0, position: 0, watched: false, folder: s01Folder)
        let (id5, u3) = try rig.insert("unknown_c.mkv", daysAgo: 5, duration: 0, position: 0, watched: false, folder: s01Folder)
        let (id6, u4) = try rig.insert("unknown_d.mkv", daysAgo: 6, duration: 0, position: 0, watched: false, folder: s01Folder)
        // One known member film with known duration triggers series movie candidate lookup so length fallback has candidates.
        let (idFilm, existingFilmURL) = try rig.insert("【Ⅱ 叛途】【02】.mkv", daysAgo: 7, duration: 133 * 60, position: 0, watched: false, folder: filmsFolder)
        let store = try #require(library.artworkStore)
        func saveEp(_ id: Int64, ep: Int?) throws {
            var p = ParsedMediaTitle()
            p.title = "星环战记"
            p.year = 2006
            p.season = 1
            p.episode = ep
            p.kind = .episode
            try store.saveIdentity(MediaIdentityRecord(mediaID: id, parsed: p))
        }
        try saveEp(id1, ep: 1)
        try saveEp(id2, ep: 2)
        for id in [id3, id4, id5, id6] { try saveEp(id, ep: nil) }

        // Seed artwork match + pre-populated 7-day TMDB caches so zero network is needed.
        let cache = store.detailCache
        let gen = store.currentGeneration
        let expires = Date().addingTimeInterval(TitleDetailCache.lifetime)
        let tvDetails = TMDBTitleDetails(title: "星环战记", runtimeMinutes: 24, releaseDate: "2006-10-05")
        let season1 = TMDBSeasonDetails(seasonNumber: 1, name: "第 1 季", overview: nil, airDate: "2006-10-05", poster: nil, episodes: [])
        let movieCandidates = [
            TMDBMovieCandidate(id: "101", title: "星环战记 Ⅰ 起源", releaseDate: "2017-10-21", genreIDs: [16]),
            TMDBMovieCandidate(id: "102", title: "星环战记 Ⅱ 叛途", releaseDate: "2018-02-10", genreIDs: [16]),
        ]
        let movie101 = TMDBTitleDetails(title: "星环战记 Ⅰ 起源", runtimeMinutes: 135, releaseDate: "2017-10-21")
        let movie102 = TMDBTitleDetails(title: "星环战记 Ⅱ 叛途", runtimeMinutes: 133, releaseDate: "2018-02-10")
        let lang = TMDBDetailLanguage.interfaceCode(FlayerL10n.current.rawValue)
        cache.write(try JSONEncoder().encode(TitleDetailCache.Entry(value: tvDetails, expiresAt: expires)), key: "tv/555/\(lang)", extension: "json", generation: gen)
        cache.write(try JSONEncoder().encode(TitleDetailCache.Entry(value: season1, expiresAt: expires)), key: "tv/555/\(lang)/season/1", extension: "json", generation: gen)
        cache.write(try JSONEncoder().encode(TitleDetailCache.Entry(value: movieCandidates, expiresAt: expires)), key: "series-movies/555/\(lang)", extension: "json", generation: gen)
        cache.write(try JSONEncoder().encode(TitleDetailCache.Entry(value: movie101, expiresAt: expires)), key: "movie/101/\(lang)", extension: "json", generation: gen)
        cache.write(try JSONEncoder().encode(TitleDetailCache.Entry(value: movie102, expiresAt: expires)), key: "movie/102/\(lang)", extension: "json", generation: gen)

        let normalized = try ArtworkImageNormalizer.normalize(ArtworkTestSupport.jpeg(width: 300, height: 450))
        try store.store(
            normalized,
            key: "星环战记|2006",
            source: .online,
            provider: ArtworkService.tmdb.rawValue,
            providerID: "555",
            contentFacts: PosterContentFacts(media: .tv, genreIDs: [16]),
            matchedTitle: "星环战记",
            matchedYear: 2006
        )

        let items = [
            HomeItem(id: id1, url: ep1URL, title: "E01", season: 1, episode: 1, duration: 1440, resumePosition: 0, watched: true, lastPlayed: Self.epoch),
            HomeItem(id: id2, url: ep2URL, title: "E02", season: 1, episode: 2, duration: 1440, resumePosition: 0, watched: false, lastPlayed: Self.epoch),
            HomeItem(id: id3, url: u1, title: "unknown_a", season: 1, episode: nil, duration: 0, resumePosition: 0, watched: false, lastPlayed: Self.epoch),
            HomeItem(id: id4, url: u2, title: "unknown_b", season: 1, episode: nil, duration: 0, resumePosition: 0, watched: false, lastPlayed: Self.epoch),
            HomeItem(id: id5, url: u3, title: "unknown_c", season: 1, episode: nil, duration: 0, resumePosition: 0, watched: false, lastPlayed: Self.epoch),
            HomeItem(id: id6, url: u4, title: "unknown_d", season: 1, episode: nil, duration: 0, resumePosition: 0, watched: false, lastPlayed: Self.epoch),
        ]
        let existingFilmItem = HomeItem(id: idFilm, url: existingFilmURL, title: "【Ⅱ 叛途】【02】", season: nil, episode: nil, duration: 133 * 60, resumePosition: 0, watched: false, lastPlayed: Self.epoch)
        let existingFilmTitle = HomeTitle(
            key: "untitled-f2", memberKeys: ["untitled-f2"], displayTitle: "【Ⅱ 叛途】【02】", kind: .film, guess: .anime, year: nil,
            items: [existingFilmItem], resumeItem: existingFilmItem, lastPlayed: Self.epoch, progress: 0,
            isFinished: false, isUnfinished: false, remainingSeconds: nil, caption: .year(2018), canReveal: false
        )
        let seriesTitle = HomeTitle(
            key: "星环战记|2006", memberKeys: ["星环战记|2006"], displayTitle: "星环战记", kind: .series, guess: .anime,
            year: 2006, items: items, resumeItem: items[0], lastPlayed: Self.epoch, progress: 0,
            isFinished: false, isUnfinished: false, remainingSeconds: nil, caption: .year(2006), canReveal: false,
            memberFilms: [HomeMemberFilm(title: existingFilmTitle, isManual: false)]
        )

        let prefs = FlayerPreferencesStore(fileURL: rig.root.appendingPathComponent("prefs.json"))
        prefs.value.persistHistory = true
        prefs.value.onlinePosterMatching = true

        let transport = FilmSearchStubTransport { _ in (404, Data()) }
        let clock = FakeArtworkClock()
        let credentials = RecordingCredentials([MetadataKeyLookup.tmdbAccount: OnlineFixtures.key])
        let online = OnlineArtworkService(
            transport: transport,
            clock: clock,
            keys: .fake(store: credentials),
            isSwitchOn: { true },
            isolated: false,
            minimumInterval: 0
        )
        let home = FlayerHomeService(
            library: library, preferences: prefs, online: online,
            builder: HomeModelBuilder(fileExists: { _ in true }), isPassive: false,
            probeDuration: { url in
                tracker.enter(url)
                await Task.yield()
                tracker.leave()
                return url == u1 ? 135 * 60 : 24 * 60
            }
        )
        defer { home.model.reader.close() }
        let model = TitleDetailModel(title: seriesTitle, home: home)
        await model.run()
        await model.movieCandidatesTask?.value
        await model.durationProbeTask?.value
        for task in model.movieDetailTasks.values { await task.value }

        #expect(tracker.probedURLs.count == 4, "all 4 undecided files with duration 0 are probed")
        #expect(tracker.maxActive <= 2, "at most 2 concurrent probes run at a time (Decision 3)")
        #expect(model.sortedFilms.contains(where: { $0.file.url == u1 }))
        #expect(model.sortedFilms.first(where: { $0.file.url == u1 })?.placementNote == TitleDetailPlacementNote.byLengthFilm(folderLabel: "第 1 季", fileMinutes: 135, episodeMinutes: 24))
        #expect(transport.recordedURLs.isEmpty, "cached TMDB responses require zero network calls")
        model.stop()

        // Re-opening the same page reuses cached probe results without calling probeDuration again.
        let model2 = TitleDetailModel(title: seriesTitle, home: home)
        await model2.run()
        await model2.movieCandidatesTask?.value
        await model2.durationProbeTask?.value
        for task in model2.movieDetailTasks.values { await task.value }
        #expect(tracker.probedURLs.count == 4, "cached probe durations must not re-probe across page opens")
        #expect(model2.sortedFilms.contains(where: { $0.file.url == u1 }))
        model2.stop()
    }

    @Test func headerCardFollowsEveryGroupAndUnmatchedFilm() throws {
        let s1ep1 = TitleDetailFile(id: 1, url: URL(fileURLWithPath: "/private/fixture/星环战记/S01/E01.mkv"), title: "E01", season: 1, episode: 1, duration: 1440, watched: true)
        let s1ep2 = TitleDetailFile(id: 2, url: URL(fileURLWithPath: "/private/fixture/星环战记/S01/E02.mkv"), title: "E02", season: 1, episode: 2, duration: 1440, resumePosition: 600, watched: false, lastPlayed: Date(timeIntervalSince1970: 200))
        let s2ep1 = TitleDetailFile(id: 3, url: URL(fileURLWithPath: "/private/fixture/星环战记/S02/E01.mkv"), title: "E01", season: 2, episode: 1, duration: 1440)
        let sp1 = TitleDetailFile(id: 4, url: URL(fileURLWithPath: "/private/fixture/星环战记/Specials/SP01.mkv"), title: "SP01", season: 0, episode: 1, isSpecial: true, duration: 1440)
        let un1 = TitleDetailFile(id: 5, url: URL(fileURLWithPath: "/private/fixture/星环战记/Extra.mkv"), title: "Extra", duration: 600)

        let matchedFilmFile = TitleDetailFile(id: 10, url: URL(fileURLWithPath: "/private/fixture/星环战记/剧场版合集/【Ⅳ 复活的星环】.mkv"), title: "复活的星环", duration: 6720, resumePosition: 3960, watched: false, lastPlayed: Date(timeIntervalSince1970: 500))
        let matchedFilm = TitleDetailMemberFilm(id: "f1", file: matchedFilmFile, descriptor: .init(partNumber: 4, romanLabel: "Ⅳ", subtitle: "复活的星环"))
        let unmatchedFilmFile = TitleDetailFile(id: 11, url: URL(fileURLWithPath: "/private/fixture/星环战记/剧场版合集/【Ⅴ 归途】.mkv"), title: "归途", duration: 5880)
        let unmatchedFilm = TitleDetailMemberFilm(id: "f2", file: unmatchedFilmFile, descriptor: .init(partNumber: 5, romanLabel: "Ⅴ", subtitle: "归途"))

        let local = TitleDetailLocal(
            titleKey: "star-ring",
            displayTitle: "星环战记",
            year: 2006,
            kind: .series,
            files: [s1ep1, s1ep2, s2ep1, sp1, un1],
            preferredFileID: 2,
            films: [matchedFilm, unmatchedFilm],
            fileExists: { _ in true }
        )

        let s1Poster = TMDBDetailImage(kind: .poster, path: "/s1.jpg")
        let s2Poster = TMDBDetailImage(kind: .poster, path: "/s2.jpg")
        let spPoster = TMDBDetailImage(kind: .poster, path: "/s0.jpg")
        let filmPoster = TMDBDetailImage(kind: .poster, path: "/film4.jpg")

        var seriesTMDB = TMDBTitleDetails()
        seriesTMDB.title = "星环战记"
        seriesTMDB.overview = "木星轨道的战事。"
        seriesTMDB.genres = [TMDBGenre(id: 1, name: "科幻")]
        seriesTMDB.creators = [TMDBPerson(id: 1, name: "远山朔", profile: nil)]
        seriesTMDB.seasons = [
            TMDBSeasonSummary(seasonNumber: 0, name: "特别篇", overview: nil, airDate: nil, episodeCount: 2, poster: nil),
            TMDBSeasonSummary(seasonNumber: 1, name: "第 1 季", overview: "第一季简介。", airDate: "2006-04-01", episodeCount: 25, poster: s1Poster),
            TMDBSeasonSummary(seasonNumber: 2, name: "第二章", overview: "第二季简介。", airDate: "2008-04-01", episodeCount: 25, poster: s2Poster),
        ]

        let seasonData: [Int: TMDBSeasonDetails] = [
            1: TMDBSeasonDetails(seasonNumber: 1, name: "第 1 季", overview: "第一季简介。", airDate: "2006-04-01", poster: s1Poster, episodes: []),
            2: TMDBSeasonDetails(seasonNumber: 2, name: "第二章", overview: "第二季简介。", airDate: "2008-04-01", poster: s2Poster, episodes: []),
        ]

        // 1. Picker order & VoiceOver labels
        let options = TitleDetailEpisodes.options(local)
        #expect(options.map(\.id) == [.films, .specials, .numbered(1), .numbered(2), .unnumbered])
        #expect(options[0].accessibilityLabel == "剧场版，2 部")
        #expect(options[2].accessibilityLabel == "第 1 季，2 集")

        // 2. Season 1 (resuming ep 2)
        let s1Card = try #require(TitleDetailCard.presentation(
            local: local, tmdb: seriesTMDB, enrichment: .ready(seriesTMDB, freshness: .fresh),
            seasonData: seasonData, selectedGroup: .numbered(1),
            selectedFilm: nil, filmMatch: nil, filmDetails: nil, missing: []
        ))
        #expect(s1Card.eyebrow == "剧集 · 第 1 季 · 2006 · 25 集")
        #expect(s1Card.titlePrimary == "星环战记")
        #expect(s1Card.titleSecondary == "第 1 季")
        #expect(s1Card.posterTMDB == s1Poster)
        #expect(s1Card.overviewArea == .overview("第一季简介。"))
        #expect(s1Card.primary.title == "继续播放" && s1Card.primary.showsFromStart == true)
        #expect(s1Card.resume?.caption.contains("第 1 季 · 第 2 集") == true)
        #expect(s1Card.fallbackChip == nil)
        if case .url(let contURL)? = s1Card.continueRequest?.source { #expect(contURL == s1ep2.url) } else { Issue.record("missing continueRequest") }
        if case .url(let startURL)? = s1Card.playFromStartRequest?.source { #expect(startURL == s1ep1.url) } else { Issue.record("missing playFromStartRequest") }

        // 3. Season 2 (nothing in progress)
        let s2Card = try #require(TitleDetailCard.presentation(
            local: local, tmdb: seriesTMDB, enrichment: .ready(seriesTMDB, freshness: .fresh),
            seasonData: seasonData, selectedGroup: .numbered(2),
            selectedFilm: nil, filmMatch: nil, filmDetails: nil, missing: []
        ))
        #expect(s2Card.eyebrow == "剧集 · 第 2 季 · 2008 · 25 集")
        #expect(s2Card.titleSecondary == "第二章")
        #expect(s2Card.posterTMDB == s2Poster)
        #expect(s2Card.overviewArea == .overview("第二季简介。"))
        #expect(s2Card.primary.title == "播放" && s2Card.primary.showsFromStart == false)
        #expect(s2Card.resume == nil)

        // 4. Specials without season-0 poster/overview → fallback chip + series overview
        let spFallbackCard = try #require(TitleDetailCard.presentation(
            local: local, tmdb: seriesTMDB, enrichment: .ready(seriesTMDB, freshness: .fresh),
            seasonData: seasonData, selectedGroup: .specials,
            selectedFilm: nil, filmMatch: nil, filmDetails: nil, missing: []
        ))
        #expect(spFallbackCard.eyebrow == "剧集 · 特别篇 · 2 集")
        #expect(spFallbackCard.fallbackChip == "特别篇没有单独的海报和简介，显示的是剧集的")
        #expect(spFallbackCard.posterTMDB == nil)
        #expect(spFallbackCard.overviewArea == .overview("木星轨道的战事。"))

        // 5. Specials WITH season-0 poster → uses it and hides chip
        var seasonDataWithS0 = seasonData
        seasonDataWithS0[0] = TMDBSeasonDetails(seasonNumber: 0, name: "特别篇", overview: "特别篇独立简介。", airDate: nil, poster: spPoster, episodes: [])
        let spOwnCard = try #require(TitleDetailCard.presentation(
            local: local, tmdb: seriesTMDB, enrichment: .ready(seriesTMDB, freshness: .fresh),
            seasonData: seasonDataWithS0, selectedGroup: .specials,
            selectedFilm: nil, filmMatch: nil, filmDetails: nil, missing: []
        ))
        #expect(spOwnCard.fallbackChip == nil)
        #expect(spOwnCard.posterTMDB == spPoster)
        #expect(spOwnCard.overviewArea == .overview("特别篇独立简介。"))

        // 6. Unnumbered → unnumbered fallback chip
        let unCard = try #require(TitleDetailCard.presentation(
            local: local, tmdb: seriesTMDB, enrichment: .ready(seriesTMDB, freshness: .fresh),
            seasonData: seasonData, selectedGroup: .unnumbered,
            selectedFilm: nil, filmMatch: nil, filmDetails: nil, missing: []
        ))
        #expect(unCard.fallbackChip == "未编号的文件没有单独的海报和简介，显示的是剧集的")

        // 7. Matched film in 剧场版
        let candidate = TMDBMovieCandidate(id: "4004", title: "复活的星环", releaseDate: "2019-02-09", poster: filmPoster)
        var movieDetails = TMDBTitleDetails()
        movieDetails.title = "复活的星环"
        movieDetails.releaseDate = "2019-02-09"
        movieDetails.runtimeMinutes = 112
        movieDetails.overview = "正篇结束一年后的完全新作。"
        movieDetails.genres = [TMDBGenre(id: 1, name: "动画"), TMDBGenre(id: 2, name: "科幻")]
        movieDetails.directors = [TMDBPerson(id: 9, name: "白川由纪", profile: nil)]
        movieDetails.poster = filmPoster
        let matchResult = SeriesFilmMatcher.FilmMatchResult(tmdbMovieID: "4004", candidate: candidate, details: movieDetails, matchedByLength: false)

        let filmCard = try #require(TitleDetailCard.presentation(
            local: local, tmdb: seriesTMDB, enrichment: .ready(seriesTMDB, freshness: .fresh),
            seasonData: seasonData, selectedGroup: .films,
            selectedFilm: matchedFilm, filmMatch: matchResult, filmDetails: movieDetails, missing: []
        ))
        #expect(filmCard.eyebrow == "剧场版 · 2019 · 1 小时 52 分钟")
        #expect(filmCard.titlePrimary == "复活的星环" && filmCard.titleSecondary == nil)
        #expect(filmCard.metaLine == "动画 · 科幻 · 导演 白川由纪")
        #expect(filmCard.overviewArea == .overview("正篇结束一年后的完全新作。"))
        #expect(filmCard.posterTMDB == filmPoster && filmCard.usesFilmPlaceholderWhenNoPoster == true)
        #expect(filmCard.primary.title == "继续播放" && filmCard.primary.showsFromStart == true)
        #expect(filmCard.resume?.caption == "剩余 46 分钟")
        #expect(filmCard.isUnmatchedFilm == false)

        // 8. Unmatched film in 剧场版
        let unmatchedCard = try #require(TitleDetailCard.presentation(
            local: local, tmdb: seriesTMDB, enrichment: .ready(seriesTMDB, freshness: .fresh),
            seasonData: seasonData, selectedGroup: .films,
            selectedFilm: unmatchedFilm, filmMatch: nil, filmDetails: nil, missing: []
        ))
        #expect(unmatchedCard.titlePrimary == "剧场版 Ⅴ · 归途")
        #expect(unmatchedCard.isUnmatchedFilm == true)
        #expect(unmatchedCard.usesFilmPlaceholderWhenNoPoster == true)
        #expect(unmatchedCard.overviewArea == .hint(.init(text: "还没有这部电影的资料。", offersMatch: true, matchButtonTitle: "匹配…")))
    }

    @Test func filmRowsPlacementNotesMenusAndAddToSeries() {
        let f1 = TitleDetailMemberFilm(
            id: "f1",
            file: TitleDetailFile(id: 1, url: URL(fileURLWithPath: "/private/fixture/星环战记/S01/unknown.mkv"), title: "unknown", duration: 135 * 60, watched: true),
            placementNote: .byLengthFilm(folderLabel: "第 1 季", fileMinutes: 135, episodeMinutes: 24),
            descriptor: .init(partNumber: 1, romanLabel: "Ⅰ", subtitle: "起源")
        )
        let f2 = TitleDetailMemberFilm(
            id: "f2",
            file: TitleDetailFile(id: 2, url: URL(fileURLWithPath: "/private/fixture/星环战记/剧场版合集/【Ⅳ 复活的星环】.mkv"), title: "复活的星环", duration: 112 * 60, resumePosition: 66 * 60),
            descriptor: .init(partNumber: 4, romanLabel: "Ⅳ", subtitle: "复活的星环")
        )
        let f3 = TitleDetailMemberFilm(
            id: "f3",
            file: TitleDetailFile(id: 3, url: URL(fileURLWithPath: "/private/fixture/星环战记/剧场版合集/【Ⅴ 归途】.mkv"), title: "归途", duration: 98 * 60,
                                  placementNote: .manual,
                                  manualPlacement: MediaPlacementRecord(path: "/private/fixture/星环战记/剧场版合集/【Ⅴ 归途】.mkv", role: .film, seriesKey: "star-ring", tmdbRef: nil, updatedAt: Self.epoch)),
            placementNote: .manual,
            descriptor: .init(partNumber: 5, romanLabel: "Ⅴ", subtitle: "归途")
        )

        var d1 = TMDBTitleDetails(); d1.title = "星环战记 Ⅰ 起源"; d1.releaseDate = "2017-10-21"; d1.runtimeMinutes = 135; d1.overview = "第一部剧场版。"
        var d2 = TMDBTitleDetails(); d2.title = "复活的星环"; d2.releaseDate = "2019-02-09"; d2.runtimeMinutes = 112; d2.overview = "完全新作。"
        let matches: [String: SeriesFilmMatcher.FilmMatchResult] = [
            "f1": .init(tmdbMovieID: "1", candidate: .init(id: "1", title: "星环战记 Ⅰ 起源", releaseDate: "2017-10-21"), details: d1, matchedByLength: true),
            "f2": .init(tmdbMovieID: "2", candidate: .init(id: "2", title: "复活的星环", releaseDate: "2019-02-09"), details: d2, matchedByLength: false),
        ]

        #expect(TitleDetailFilms.summary(films: [f1, f2, f3]) == "3 部 · 已看 1 部")
        let rows = TitleDetailFilms.rows(films: [f1, f2, f3], matches: matches, movieDetails: ["1": d1, "2": d2], selectedFilmKey: "f2", missing: [])
        #expect(rows.count == 3)
        #expect(rows[0].title == "星环战记 Ⅰ 起源")
        #expect(rows[0].caption == "2017 · 135 分钟")
        #expect(rows[0].isWatched == true && rows[0].isSelected == false)
        #expect(rows[0].accessibilityLabel == "星环战记 Ⅰ 起源，2017 年，135 分钟，已看完，按时长归类")
        #expect(TitleDetailPlacementFormat.tooltip(for: rows[0].placementNote!) == "这个文件在“第 1 季”文件夹里，但长 135 分钟，远超本季每集的 24 分钟，所以归为剧场版。")

        #expect(rows[1].isSelected == true && rows[1].isResumable == true)
        #expect(rows[1].accessibilityLabel == "复活的星环，2019 年，112 分钟，剩余 46 分钟")

        #expect(rows[2].isUnmatched == true && rows[2].title == "剧场版 Ⅴ · 归途" && rows[2].hasManualPlacement == true)
        #expect(rows[2].accessibilityLabel == "剧场版 Ⅴ · 归途，98 分钟，手动归类，未匹配")
        #expect(TitleDetailPlacementFormat.tooltip(for: .manual) == "你手动把它归到了这里。可以在菜单里“恢复自动判断”。")

        // Row menu sections
        let epMenu = TitleDetailRowMenu.PlacementSection.forEpisodeRow(groupID: .numbered(1), hasManualPlacement: false, isDrive: false)
        #expect(epMenu == .init(currentRole: .episode, offersMatch: false, offersRemoveFromSeries: false, offersRestoreAutomatic: false))
        let spMenu = TitleDetailRowMenu.PlacementSection.forEpisodeRow(groupID: .specials, hasManualPlacement: true, isDrive: false)
        #expect(spMenu == .init(currentRole: .special, offersMatch: true, offersRemoveFromSeries: false, offersRestoreAutomatic: true))
        let driveMenu = TitleDetailRowMenu.PlacementSection.forEpisodeRow(groupID: .numbered(1), hasManualPlacement: false, isDrive: true)
        #expect(driveMenu == nil, "Drive detail rows never show placement menus (Decision 14)")
        let filmMenu = TitleDetailRowMenu.PlacementSection.forFilmRow(hasManualPlacement: false)
        #expect(filmMenu == .init(currentRole: .film, offersMatch: true, offersRemoveFromSeries: true, offersRestoreAutomatic: false))

        // Standalone film HomeTitleAction groups
        let filmItem = HomeItem(id: 1, url: URL(fileURLWithPath: "/private/fixture/独行.mkv"), title: "独行", duration: 6000, resumePosition: 0, watched: false, lastPlayed: Self.epoch)
        let standaloneFilm = HomeTitle(
            key: "solo", memberKeys: ["solo"], displayTitle: "独行", kind: .film, guess: .film, year: nil,
            items: [filmItem], resumeItem: filmItem, lastPlayed: Self.epoch, progress: 0,
            isFinished: false, isUnfinished: false, remainingSeconds: nil, caption: .year(2020), canReveal: false
        )
        let withAdd = HomeTitleAction.groups(for: standaloneFilm, isLocked: false, canAddToSeries: true)
        #expect(withAdd.flatMap { $0 }.contains(.addToSeries))
        let withoutAdd = HomeTitleAction.groups(for: standaloneFilm, isLocked: false, canAddToSeries: false)
        #expect(!withoutAdd.flatMap { $0 }.contains(.addToSeries))
    }

    @Test @MainActor func manualPlacementPersistsReloadsAndHonorsHistoryOff() async throws {
        let rig = try HomeLibraryRig(label: "manual-placement")
        defer { rig.finish() }
        let s1 = rig.root.appendingPathComponent("星环战记/S01")
        try FileManager.default.createDirectory(at: s1, withIntermediateDirectories: true)
        let (id1, ep1URL) = try rig.insert("S01E01.mkv", daysAgo: 2, duration: 1440, position: 1440, watched: true, folder: s1.path)
        let (id2, ep2URL) = try rig.insert("S01E02.mkv", daysAgo: 1, duration: 1440, position: 0, watched: false, folder: s1.path)
        try Data().write(to: ep1URL)
        try Data().write(to: ep2URL)

        let library = rig.library
        let store = try #require(library.artworkStore)
        for (id, ep) in [(id1, 1), (id2, 2)] {
            var p = ParsedMediaTitle()
            p.title = "星环战记"
            p.season = 1
            p.episode = ep
            p.kind = .episode
            try store.saveIdentity(MediaIdentityRecord(mediaID: id, parsed: p))
        }
        let prefs = FlayerPreferencesStore(fileURL: rig.root.appendingPathComponent("prefs.json"))
        prefs.value.persistHistory = true
        prefs.value.onlinePosterMatching = false
        let transport = FilmSearchStubTransport { _ in (404, Data()) }
        let online = OnlineArtworkService(
            transport: transport,
            clock: FakeArtworkClock(),
            keys: .fake(store: RecordingCredentials([:])),
            isSwitchOn: { false },
            isolated: false,
            minimumInterval: 0
        )
        let home = FlayerHomeService(
            library: library, preferences: prefs, online: online,
            builder: HomeModelBuilder(fileExists: { _ in true }), isPassive: false
        )
        defer { home.model.reader.close() }
        let items = [
            HomeItem(id: id1, url: ep1URL, title: "S01E01", season: 1, episode: 1, duration: 1440, resumePosition: 1440, watched: true, lastPlayed: Self.epoch),
            HomeItem(id: id2, url: ep2URL, title: "S01E02", season: 1, episode: 2, duration: 1440, resumePosition: 0, watched: false, lastPlayed: Self.epoch),
        ]
        let seriesTitle = HomeTitle(
            key: "星环战记", memberKeys: ["星环战记"], displayTitle: "星环战记", kind: .series, guess: .series,
            year: nil, items: items, resumeItem: items[1], lastPlayed: Self.epoch, progress: 0,
            isFinished: false, isUnfinished: false, remainingSeconds: nil, caption: .episodeCount(2), canReveal: false
        )
        let model = TitleDetailModel(title: seriesTitle, home: home)
        await model.run()
        if let reloadTask = model.localReloadTask { await reloadTask.value }

        // Move ep2 to 剧场版 manually
        let ep2 = try #require(model.local.files.first { $0.url == ep2URL })
        let moved = await model.setPlacementAndReload(for: ep2, role: .film)
        #expect(moved == true)
        #expect(model.sortedFilms.contains(where: { $0.file.url == ep2URL }))
        #expect(model.sortedFilms.first(where: { $0.file.url == ep2URL })?.placementNote == TitleDetailPlacementNote.manual)
        #expect(!model.local.files.contains(where: { $0.url == ep2URL }))

        // Remove film from series (standalone)
        let filmRow = try #require(model.sortedFilms.first { $0.file.url == ep2URL })
        let removed = await model.removeFilmFromSeriesAndReload(filmRow)
        #expect(removed == true)
        #expect(!model.sortedFilms.contains(where: { $0.file.url == ep2URL }))
        #expect(!model.local.files.contains(where: { $0.url == ep2URL }))

        // Restore automatic placement → back in Season 1
        let restored = await model.restoreAutomaticPlacementAndReload(for: ep2)
        #expect(restored == true)
        #expect(model.local.files.contains(where: { $0.url == ep2URL }))
        #expect(model.sortedFilms.isEmpty)

        // When persistHistory is off, manual placement writes are refused (Decision 8),
        // while deleting an existing manual placement still succeeds.
        let storedBefore = await model.setPlacementAndReload(for: ep2, role: .film)
        #expect(storedBefore == true)
        prefs.value.persistHistory = false
        let refused = await model.setPlacementAndReload(for: ep2, role: .special)
        #expect(refused == false)
        let deletedWhileOff = await model.restoreAutomaticPlacementAndReload(for: ep2)
        #expect(deletedWhileOff == true)
        let remainingPlacements = library.artworkStore?.allPlacements() ?? [:]
        #expect(remainingPlacements.isEmpty)
        model.stop()
    }

    // MARK: Review items & end-to-end coverage

    @Test func folderDiscovererDoesNotListSharedLibraryMoviesFolderFromRuleBOrManualMemberFilm() async throws {
        let lib = try Self.makeTempDir()
        defer { try? FileManager.default.removeItem(at: lib) }
        // Series lives in <lib>/剧集/（2006）星环战记/S01/, while movies live in shared <lib>/电影/.
        let seriesS01 = lib.appendingPathComponent("剧集/（2006）星环战记/S01", isDirectory: true)
        let sharedMovies = lib.appendingPathComponent("电影", isDirectory: true)
        let siblingSharedMovies = lib.appendingPathComponent("Movies", isDirectory: true)
        for dir in [seriesS01, sharedMovies, siblingSharedMovies] {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        }
        let ep1 = seriesS01.appendingPathComponent("【S01】【01】.mkv")
        let joinedFilm = sharedMovies.appendingPathComponent("星环战记 剧场版.mkv")
        let unrelated1 = sharedMovies.appendingPathComponent("暮色港口.mkv")
        let unrelated2 = sharedMovies.appendingPathComponent("白昼列车.mkv")
        let unrelated3 = siblingSharedMovies.appendingPathComponent("雾海灯塔.mkv")
        for f in [ep1, joinedFilm, unrelated1, unrelated2, unrelated3] {
            FileManager.default.createFile(atPath: f.path, contents: Data())
        }

        let discoverer = TitleDetailFolderDiscoverer(cacheLifetime: 0)
        let existingEpisode = TitleDetailFile(id: 1, url: ep1, title: "01", season: 1, episode: 1, duration: 1440)
        let result = await discoverer.discoverAll(
            existingFiles: [existingEpisode],
            existingFilmURLs: [joinedFilm],
            keys: ["星环战记|2006"],
            isSeries: true
        )
        #expect(result.filmFiles.isEmpty,
                "a member film inside shared <lib>/电影/ must never list <lib>/电影/ or enqueue <lib> as a series root")
    }

    @Test func folderDiscovererAcceptsUniqueDifferentScriptSeriesRootAndRejectsGenericOrSharedRoots() async throws {
        let lib = try Self.makeTempDir()
        defer { try? FileManager.default.removeItem(at: lib) }

        // Positive: `动漫/（2006）星环战记/S01/[Group] Hoshi no Wa - 01.mkv` + sibling `剧场版合集/` + ancillary `Subtitles/`.
        let starRoot = lib.appendingPathComponent("动漫/（2006）星环战记", isDirectory: true)
        let starS01 = starRoot.appendingPathComponent("S01", isDirectory: true)
        let starFilms = starRoot.appendingPathComponent("剧场版合集", isDirectory: true)
        let starSubs = starRoot.appendingPathComponent("Subtitles", isDirectory: true)
        for dir in [starS01, starFilms, starSubs] {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        }
        let starEp1 = starS01.appendingPathComponent("[Group] Hoshi no Wa - 01.mkv")
        let starFilm1 = starFilms.appendingPathComponent("【Ⅰ 起源】【01】.mkv")
        FileManager.default.createFile(atPath: starEp1.path, contents: Data())
        FileManager.default.createFile(atPath: starFilm1.path, contents: Data())

        let discoverer = TitleDetailFolderDiscoverer(cacheLifetime: 0)
        let positive = await discoverer.discoverAll(
            existingFiles: [TitleDetailFile(id: 1, url: starEp1, title: "01", season: 1, episode: 1, duration: 1440)],
            existingFilmURLs: [],
            keys: ["hoshinowa"],
            isSeries: true
        )
        #expect(positive.filmFiles.map(\.url) == [starFilm1.standardizedFileURL],
                "different-script series root uniquely containing S01/ and 剧场版合集/ must be accepted")

        // Negative 1: generic container (`Downloads/Season 1/` + `Downloads/Movies/`).
        let dlSeason = lib.appendingPathComponent("Downloads/Season 1", isDirectory: true)
        let dlMovies = lib.appendingPathComponent("Downloads/Movies", isDirectory: true)
        try FileManager.default.createDirectory(at: dlSeason, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: dlMovies, withIntermediateDirectories: true)
        let dlEp = dlSeason.appendingPathComponent("[Group] Hoshi no Wa - 01.mkv")
        let dlMovie = dlMovies.appendingPathComponent("暮色港口.mkv")
        FileManager.default.createFile(atPath: dlEp.path, contents: Data())
        FileManager.default.createFile(atPath: dlMovie.path, contents: Data())
        let genericResult = await discoverer.discoverAll(
            existingFiles: [TitleDetailFile(id: 2, url: dlEp, title: "01", season: 1, episode: 1, duration: 1440)],
            existingFilmURLs: [],
            keys: ["hoshinowa"],
            isSeries: true
        )
        #expect(genericResult.filmFiles.isEmpty, "generic container Downloads must never be accepted as a series root")

        // Negative 2: non-generic shared folder holding another series' subfolder alongside Season 1/ and Movies/.
        let shelf1 = lib.appendingPathComponent("MyShelf", isDirectory: true)
        let shelf1S1 = shelf1.appendingPathComponent("Season 1", isDirectory: true)
        let shelf1Other = shelf1.appendingPathComponent("白昼列车", isDirectory: true)
        let shelf1Movies = shelf1.appendingPathComponent("Movies", isDirectory: true)
        for dir in [shelf1S1, shelf1Other, shelf1Movies] {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        }
        let shelf1Ep = shelf1S1.appendingPathComponent("[Group] Hoshi no Wa - 01.mkv")
        let shelf1Movie = shelf1Movies.appendingPathComponent("暮色港口.mkv")
        FileManager.default.createFile(atPath: shelf1Ep.path, contents: Data())
        FileManager.default.createFile(atPath: shelf1Movie.path, contents: Data())
        let sharedFolderResult = await discoverer.discoverAll(
            existingFiles: [TitleDetailFile(id: 3, url: shelf1Ep, title: "01", season: 1, episode: 1, duration: 1440)],
            existingFilmURLs: [],
            keys: ["hoshinowa"],
            isSeries: true
        )
        #expect(sharedFolderResult.filmFiles.isEmpty, "shared folder containing another series subfolder must be rejected")

        // Negative 3: non-generic shared folder holding a direct episode file of another series.
        let shelf2 = lib.appendingPathComponent("MyShelfDirect", isDirectory: true)
        let shelf2S1 = shelf2.appendingPathComponent("Season 1", isDirectory: true)
        let shelf2Movies = shelf2.appendingPathComponent("Movies", isDirectory: true)
        for dir in [shelf2S1, shelf2Movies] {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        }
        let shelf2Ep = shelf2S1.appendingPathComponent("[Group] Hoshi no Wa - 01.mkv")
        let shelf2OtherEp = shelf2.appendingPathComponent("白昼列车 - 01.mkv")
        let shelf2Movie = shelf2Movies.appendingPathComponent("暮色港口.mkv")
        for f in [shelf2Ep, shelf2OtherEp, shelf2Movie] {
            FileManager.default.createFile(atPath: f.path, contents: Data())
        }
        let sharedDirectResult = await discoverer.discoverAll(
            existingFiles: [TitleDetailFile(id: 4, url: shelf2Ep, title: "01", season: 1, episode: 1, duration: 1440)],
            existingFilmURLs: [],
            keys: ["hoshinowa"],
            isSeries: true
        )
        #expect(sharedDirectResult.filmFiles.isEmpty, "shared folder containing a direct episode file of another series must be rejected")
    }

    @Test func singleGroupSeriesWithoutFilmsReturnsNilCardPresentation() throws {
        // 1. Flat anime folder with only .unnumbered episodes and no films → nil (keeps today's card and no chip).
        let un1 = TitleDetailFile(id: 1, url: URL(fileURLWithPath: "/private/fixture/晴空物语/晴空物语 - 01.mkv"), title: "01", season: nil, episode: 1)
        let un2 = TitleDetailFile(id: 2, url: URL(fileURLWithPath: "/private/fixture/晴空物语/晴空物语 - 02.mkv"), title: "02", season: nil, episode: 2)
        let flatLocal = TitleDetailLocal(
            titleKey: "晴空物语", displayTitle: "晴空物语", year: 2021, kind: .series,
            files: [un1, un2], preferredFileID: 1, fileExists: { _ in true }
        )
        #expect(TitleDetailEpisodes.options(flatLocal).isEmpty)
        let flatCard = TitleDetailCard.presentation(
            local: flatLocal, tmdb: TMDBTitleDetails(title: "晴空物语：完整版"), enrichment: nil, seasonData: [:],
            selectedGroup: .unnumbered, selectedFilm: nil, filmMatch: nil, filmDetails: nil, missing: []
        )
        #expect(flatCard == nil, "single-group unnumbered series with no picker must not show GroupPresentation or fallback chip")
        #expect(TitleDetailCard.stickyTitle(presentation: flatCard, local: flatLocal) == "晴空物语",
                "without a group card, sticky top-bar title keeps local.displayTitle instead of switching to TMDB title")

        // 2. Single numbered season with no films and no specials → nil.
        let s1e1 = TitleDetailFile(id: 3, url: URL(fileURLWithPath: "/private/fixture/白昼列车/S01/E01.mkv"), title: "E01", season: 1, episode: 1)
        let singleSeasonLocal = TitleDetailLocal(
            titleKey: "白昼列车", displayTitle: "白昼列车", year: 2022, kind: .series,
            files: [s1e1], preferredFileID: 3, fileExists: { _ in true }
        )
        #expect(TitleDetailEpisodes.options(singleSeasonLocal).isEmpty)
        let singleSeasonCard = TitleDetailCard.presentation(
            local: singleSeasonLocal, tmdb: nil, enrichment: nil, seasonData: [:],
            selectedGroup: .numbered(1), selectedFilm: nil, filmMatch: nil, filmDetails: nil, missing: []
        )
        #expect(singleSeasonCard == nil, "single numbered season with no picker must use today's series card")

        // 3. Series with .films selected (even if only .films exists) DOES return GroupPresentation.
        let film = TitleDetailMemberFilm(
            id: "f1",
            file: TitleDetailFile(id: 10, url: URL(fileURLWithPath: "/private/fixture/星环战记/剧场版/【Ⅰ 起源】.mkv"), title: "起源"),
            descriptor: .init(partNumber: 1, romanLabel: "Ⅰ", subtitle: "起源")
        )
        let filmsOnlyLocal = TitleDetailLocal(
            titleKey: "星环战记", displayTitle: "星环战记", year: 2006, kind: .series,
            files: [], films: [film], fileExists: { _ in true }
        )
        let filmCard = try #require(TitleDetailCard.presentation(
            local: filmsOnlyLocal, tmdb: nil, enrichment: nil, seasonData: [:],
            selectedGroup: .films, selectedFilm: film, filmMatch: nil, filmDetails: nil, missing: []
        ))
        #expect(filmCard.titlePrimary == "剧场版 Ⅰ · 起源")
        #expect(TitleDetailCard.stickyTitle(presentation: filmCard, local: filmsOnlyLocal) == filmCard.fullTitle)
    }

    @Test @MainActor func ensureSeason0LoadedCompletesImmediatelyOnNoMatchMatchingOffOrMissingSeasonZero() async throws {
        let rig = try HomeLibraryRig(label: "season0-terminal")
        defer { rig.finish() }
        let s1 = rig.root.appendingPathComponent("星环战记/S01", isDirectory: true)
        try FileManager.default.createDirectory(at: s1, withIntermediateDirectories: true)
        let (epID, epURL) = try rig.insert("S01E01.mkv", daysAgo: 1, duration: 1440, folder: s1.path)
        let prefs = FlayerPreferencesStore(fileURL: rig.root.appendingPathComponent("prefs.json"))
        prefs.value.persistHistory = true
        prefs.value.onlinePosterMatching = false

        let transport = FilmSearchStubTransport { _ in (404, Data()) }
        let switchLock = NSLock()
        nonisolated(unsafe) var matchingSwitch = false
        let online = OnlineArtworkService(
            transport: transport,
            clock: FakeArtworkClock(),
            keys: .fake(store: RecordingCredentials([MetadataKeyLookup.tmdbAccount: OnlineFixtures.key])),
            isSwitchOn: { switchLock.withLock { matchingSwitch } },
            isolated: false,
            minimumInterval: 0
        )
        let home = FlayerHomeService(
            library: rig.library, preferences: prefs, online: online,
            builder: HomeModelBuilder(fileExists: { _ in true }), isPassive: false
        )
        defer { home.model.reader.close() }
        let item = HomeItem(id: epID, url: epURL, title: "S01E01", season: 1, episode: 1, duration: 1440, resumePosition: 0, watched: false, lastPlayed: Self.epoch)
        let seriesTitle = HomeTitle(
            key: "星环战记", memberKeys: ["星环战记"], displayTitle: "星环战记", kind: .series, guess: .anime,
            year: 2006, items: [item], resumeItem: item, lastPlayed: Self.epoch, progress: 0,
            isFinished: false, isUnfinished: false, remainingSeconds: nil, caption: .episodeCount(1), canReveal: false
        )

        // 1. Matching off → marks season 0 complete immediately.
        let modelOff = TitleDetailModel(title: seriesTitle, home: home)
        modelOff.ensureSeason0Loaded()
        await modelOff.seasonLoadTasks[0]?.value
        #expect(modelOff.completedSeasonLoads.contains(0))
        modelOff.stop()

        // 2. Matching on, but no TMDB match stored → marks season 0 complete without spinning forever.
        prefs.value.onlinePosterMatching = true
        switchLock.withLock { matchingSwitch = true }
        let modelNoMatch = TitleDetailModel(title: seriesTitle, home: home)
        await modelNoMatch.run()
        modelNoMatch.ensureSeason0Loaded()
        await modelNoMatch.seasonLoadTasks[0]?.value
        #expect(modelNoMatch.completedSeasonLoads.contains(0))
        modelNoMatch.stop()

        // 3. Matching on + TMDB details ready with ONLY season 1 (no season 0) → marks season 0 complete.
        let store = try #require(rig.library.artworkStore)
        let lang = TMDBDetailLanguage.interfaceCode(FlayerL10n.current.rawValue)
        let normalized = try ArtworkImageNormalizer.normalize(ArtworkTestSupport.jpeg(width: 200, height: 300))
        try store.store(normalized, key: "星环战记", source: .online, provider: ArtworkService.tmdb.rawValue, providerID: "555",
                        contentFacts: PosterContentFacts(media: .tv, genreIDs: [16]), matchedTitle: "星环战记", matchedYear: 2006)
        var tvNoS0 = TMDBTitleDetails(title: "星环战记", runtimeMinutes: 24, releaseDate: "2006-04-06")
        tvNoS0.seasons = [TMDBSeasonSummary(seasonNumber: 1, name: "第 1 季", overview: nil, airDate: "2006-04-06", episodeCount: 12, poster: nil)]
        let expires = Date().addingTimeInterval(TitleDetailCache.lifetime)
        store.detailCache.write(try JSONEncoder().encode(TitleDetailCache.Entry(value: tvNoS0, expiresAt: expires)),
                                key: "tv/555/\(lang)", extension: "json", generation: store.currentGeneration)
        // run() legitimately preloads the selected first season. Seed that unrelated result locally,
        // but deliberately do NOT seed season 0: an incorrect specials fetch must still hit the stub.
        let selectedSeason = TMDBSeasonDetails(seasonNumber: 1, name: "第 1 季", overview: nil,
                                               airDate: "2006-04-06", poster: nil, episodes: [])
        store.detailCache.write(try JSONEncoder().encode(TitleDetailCache.Entry(value: selectedSeason, expiresAt: expires)),
                                key: "tv/555/\(lang)/season/1", extension: "json", generation: store.currentGeneration)
        let modelNoS0 = TitleDetailModel(title: seriesTitle, home: home)
        await modelNoS0.run()
        modelNoS0.ensureSeason0Loaded()
        await modelNoS0.seasonLoadTasks[0]?.value
        await modelNoS0.seasonLoadTasks[1]?.value
        #expect(modelNoS0.completedSeasonLoads.contains(0))
        #expect(transport.recordedURLs.isEmpty, "absent Season 0 must not even hit the network")
        modelNoS0.stop()
    }

    @Test @MainActor func filmMatchDialogInitialTitleUsesOnlyTMDBSeriesTitleNeverFileName() throws {
        let filmFile = TitleDetailFile(id: 1, url: URL(fileURLWithPath: "/private/fixture/星环战记/Movies/SecretLocalSubtitle_01_(2019).mkv"), title: "SecretLocalSubtitle_01_(2019)")
        // Even if a year somehow appears on an unmatched film, initialMatchYear must remain nil.
        let film = TitleDetailMemberFilm(
            id: "f1", file: filmFile,
            matchedYear: 2019,
            descriptor: .init(partNumber: 1, romanLabel: "Ⅰ", subtitle: "SecretLocalSubtitle")
        )
        let local = TitleDetailLocal(
            titleKey: "星环战记", displayTitle: "LocalFolderTitle", year: 2006, kind: .series,
            files: [], films: [film], fileExists: { _ in true }
        )
        let seriesTitle = HomeTitle(
            key: "星环战记", memberKeys: ["星环战记"], displayTitle: "LocalFolderTitle", kind: .series, guess: .anime,
            year: 2006, items: [], resumeItem: HomeItem(id: 1, url: filmFile.url, title: "f", season: nil, episode: nil, duration: 0, resumePosition: 0, watched: false, lastPlayed: Self.epoch),
            lastPlayed: Self.epoch, progress: 0, isFinished: false, isUnfinished: false, remainingSeconds: nil, caption: .none, canReveal: false
        )

        // With TMDB matched series: initial title is strictly TMDB series title, never the filename subtitle;
        // initial year is nil for an unmatched film (never a filename year).
        let tmdbDetails = TMDBTitleDetails(title: "星环战记")
        let fixtureMatched = TitleDetailFixture(local: local, enrichment: .ready(tmdbDetails, freshness: .fresh))
        let modelMatched = TitleDetailModel(title: seriesTitle, home: nil, fixture: fixtureMatched)
        let initialMatched = TitleDetailFilmActions.initialMatchTitle(for: film, model: modelMatched)
        #expect(initialMatched == "星环战记")
        #expect(!initialMatched.contains("SecretLocalSubtitle"))
        #expect(TitleDetailFilmActions.initialMatchYear(for: film, model: modelMatched) == nil)

        // Without TMDB series match: initial title is empty and year is nil so nothing from folder/file name is sent online.
        let fixtureUnmatched = TitleDetailFixture(local: local, enrichment: .none(.noMatch))
        let modelUnmatched = TitleDetailModel(title: seriesTitle, home: nil, fixture: fixtureUnmatched)
        #expect(TitleDetailFilmActions.initialMatchTitle(for: film, model: modelUnmatched) == "")
        #expect(TitleDetailFilmActions.initialMatchYear(for: film, model: modelUnmatched) == nil)

        // Matched film uses its TMDB release date year (candidate/details or stored online artwork match).
        let candidate = TMDBMovieCandidate(id: "9001", title: "星环战记 Ⅰ 起源", releaseDate: "2017-10-21", genreIDs: [16])
        let matchedFilm = TitleDetailMemberFilm(
            id: "f2", file: filmFile, lockedTMDBMovieID: "9001", isUserLocked: true, matchedYear: 2017,
            descriptor: .init(partNumber: 1, romanLabel: "Ⅰ", subtitle: "起源")
        )
        let localMatched = TitleDetailLocal(
            titleKey: "星环战记", displayTitle: "LocalFolderTitle", year: 2006, kind: .series,
            files: [], films: [matchedFilm], fileExists: { _ in true }
        )
        let modelWithFilmMatch = TitleDetailModel(
            title: seriesTitle, home: nil,
            fixture: TitleDetailFixture(local: localMatched, enrichment: .ready(tmdbDetails, freshness: .fresh), movieCandidates: [candidate])
        )
        #expect(TitleDetailFilmActions.initialMatchYear(for: matchedFilm, model: modelWithFilmMatch) == 2017)

        // End-to-end via TitleDetailLocalReader: a filename year `(2019)` with no online artwork row never sets matchedYear,
        // while a stored online artwork match DOES preserve matchedYear.
        let rig = try HomeLibraryRig(label: "film-match-year-privacy")
        defer { rig.finish() }
        let sRoot = rig.root.appendingPathComponent("（2006）星环战记", isDirectory: true)
        let s01 = sRoot.appendingPathComponent("S01", isDirectory: true)
        let filmsDir = sRoot.appendingPathComponent("剧场版合集", isDirectory: true)
        try FileManager.default.createDirectory(at: s01, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: filmsDir, withIntermediateDirectories: true)
        let (epID, _) = try rig.insert("【S01】【01】.mkv", daysAgo: 3, duration: 1440, folder: s01.path)
        let (_, unmatchedURL) = try rig.insert("【Ⅴ 归途】(2019).mkv", daysAgo: 2, duration: 7200, folder: filmsDir.path)
        let (lockedFilmID, lockedURL) = try rig.insert("【Ⅰ 起源】(2017).mkv", daysAgo: 1, duration: 8100, folder: filmsDir.path)

        let store = try #require(rig.library.artworkStore)
        var epParsed = ParsedMediaTitle()
        epParsed.title = "星环战记"; epParsed.year = 2006; epParsed.season = 1; epParsed.episode = 1; epParsed.kind = .episode
        try store.saveIdentity(MediaIdentityRecord(mediaID: epID, parsed: epParsed))

        let reader = HomeLibraryReader(databaseURL: rig.library.databaseURL)
        defer { reader.close() }
        let builder = HomeModelBuilder(fileExists: { _ in true })
        let lockedRow = try #require(reader.rows().first { $0.mediaID == lockedFilmID })
        let soloLockedTitle = try #require(builder.build(rows: [lockedRow]).allTitles.first)
        try store.lockMatch(
            key: soloLockedTitle.key,
            provider: ArtworkService.tmdb.rawValue,
            providerID: "9001",
            contentFacts: PosterContentFacts(media: .movie, genreIDs: [16]),
            matchedTitle: "星环战记 Ⅰ 起源",
            matchedYear: 2017
        )

        let homeModel = builder.build(rows: reader.rows())
        let builtSeries = try #require(homeModel.allTitles.first { $0.kind == .series })
        let detailReader = TitleDetailLocalReader(databaseURL: rig.library.databaseURL, fileExists: { _ in true })
        let detailLocal = detailReader.read(title: builtSeries, posterFile: nil)
        let readUnmatched = try #require(detailLocal.films.first { $0.file.url == unmatchedURL })
        let readLocked = try #require(detailLocal.films.first { $0.file.url == lockedURL })
        #expect(readUnmatched.matchedYear == nil, "filename year (2019) must not populate matchedYear when no online match exists")
        #expect(readLocked.matchedYear == 2017 && readLocked.lockedTMDBMovieID == "9001")
    }

    @Test @MainActor func plainSeriesWithUnknownDurationExtrasDoesNotSearchMoviesOrProbeAndProbesRespectCap() async throws {
        let rig = try HomeLibraryRig(label: "probe-gating")
        defer { rig.finish() }
        let s01 = rig.root.appendingPathComponent("晴空物语/S01", isDirectory: true)
        try FileManager.default.createDirectory(at: s01, withIntermediateDirectories: true)
        let (ep1ID, ep1URL) = try rig.insert("S01E01.mkv", daysAgo: 2, duration: 1440, folder: s01.path)
        let (extraID, extraURL) = try rig.insert("MysteryExtra.mkv", daysAgo: 1, duration: 0, folder: s01.path)

        let store = try #require(rig.library.artworkStore)
        func saveIdentity(_ id: Int64, ep: Int?) throws {
            var p = ParsedMediaTitle(); p.title = "晴空物语"; p.year = 2021; p.season = 1; p.episode = ep; p.kind = .episode
            try store.saveIdentity(MediaIdentityRecord(mediaID: id, parsed: p))
        }
        try saveIdentity(ep1ID, ep: 1)
        try saveIdentity(extraID, ep: nil)

        let normalized = try ArtworkImageNormalizer.normalize(ArtworkTestSupport.jpeg(width: 200, height: 300))
        try store.store(normalized, key: "晴空物语|2021", source: .online, provider: ArtworkService.tmdb.rawValue, providerID: "777",
                        contentFacts: PosterContentFacts(media: .tv, genreIDs: [16]), matchedTitle: "晴空物语", matchedYear: 2021)
        let lang = TMDBDetailLanguage.interfaceCode(FlayerL10n.current.rawValue)
        let expires = Date().addingTimeInterval(TitleDetailCache.lifetime)
        let tvDetails = TMDBTitleDetails(title: "晴空物语", runtimeMinutes: 24, releaseDate: "2021-04-01")
        let season1 = TMDBSeasonDetails(seasonNumber: 1, name: "第 1 季", overview: nil, airDate: "2021-04-01", poster: nil, episodes: [])
        store.detailCache.write(try JSONEncoder().encode(TitleDetailCache.Entry(value: tvDetails, expiresAt: expires)), key: "tv/777/\(lang)", extension: "json", generation: store.currentGeneration)
        store.detailCache.write(try JSONEncoder().encode(TitleDetailCache.Entry(value: season1, expiresAt: expires)), key: "tv/777/\(lang)/season/1", extension: "json", generation: store.currentGeneration)

        let prefs = FlayerPreferencesStore(fileURL: rig.root.appendingPathComponent("prefs.json"))
        prefs.value.persistHistory = true
        prefs.value.onlinePosterMatching = true
        let transport = FilmSearchStubTransport { _ in (200, Data("{\"results\":[]}".utf8)) }
        let online = OnlineArtworkService(
            transport: transport,
            clock: FakeArtworkClock(),
            keys: .fake(store: RecordingCredentials([MetadataKeyLookup.tmdbAccount: OnlineFixtures.key])),
            isSwitchOn: { true },
            isolated: false,
            minimumInterval: 0
        )
        let probeTracker = ConcurrencyTracker()
        let home = FlayerHomeService(
            library: rig.library, preferences: prefs, online: online,
            builder: HomeModelBuilder(fileExists: { _ in true }), isPassive: false,
            probeDuration: { url in
                probeTracker.enter(url)
                probeTracker.leave()
                return 24 * 60
            }
        )
        defer { home.model.reader.close() }

        let items = [
            HomeItem(id: ep1ID, url: ep1URL, title: "S01E01", season: 1, episode: 1, duration: 1440, resumePosition: 0, watched: false, lastPlayed: Self.epoch),
            HomeItem(id: extraID, url: extraURL, title: "MysteryExtra", season: 1, episode: nil, duration: 0, resumePosition: 0, watched: false, lastPlayed: Self.epoch),
        ]
        let title = HomeTitle(
            key: "晴空物语|2021", memberKeys: ["晴空物语|2021"], displayTitle: "晴空物语", kind: .series, guess: .anime,
            year: 2021, items: items, resumeItem: items[0], lastPlayed: Self.epoch, progress: 0,
            isFinished: false, isUnfinished: false, remainingSeconds: nil, caption: .year(2021), canReveal: false
        )

        let model = TitleDetailModel(title: title, home: home)
        await model.run()
        await model.movieCandidatesTask?.value
        await model.durationProbeTask?.value
        #expect(transport.recordedURLs.isEmpty, "plain series with no films and unknown-duration extra must not send movie search")
        #expect(probeTracker.probedURLs.isEmpty, "plain series with no candidates or season 0 must not run duration probes")
        model.stop()

        // Now verify per-page probe cap (8 max): seed 12 unknown-duration extras + 1 known member film & candidates.
        var capItems = [items[0]]
        for idx in 1...12 {
            let (id, url) = try rig.insert("extra_\(idx).mkv", daysAgo: Double(idx + 2), duration: 0, folder: s01.path)
            try saveIdentity(id, ep: nil)
            capItems.append(HomeItem(id: id, url: url, title: "extra_\(idx)", season: 1, episode: nil, duration: 0, resumePosition: 0, watched: false, lastPlayed: Self.epoch))
        }
        let filmsDir = rig.root.appendingPathComponent("晴空物语/Movies", isDirectory: true)
        try FileManager.default.createDirectory(at: filmsDir, withIntermediateDirectories: true)
        let (fID, fURL) = try rig.insert("Movie01.mkv", daysAgo: 20, duration: 6000, folder: filmsDir.path)
        let filmItem = HomeItem(id: fID, url: fURL, title: "Movie01", season: nil, episode: nil, duration: 6000, resumePosition: 0, watched: false, lastPlayed: Self.epoch)
        let filmTitle = HomeTitle(key: "untitled-cap-f", memberKeys: ["untitled-cap-f"], displayTitle: "Movie01", kind: .film, guess: .anime, year: nil,
                                  items: [filmItem], resumeItem: filmItem, lastPlayed: Self.epoch, progress: 0, isFinished: false, isUnfinished: false, remainingSeconds: nil, caption: .none, canReveal: false)
        let capCandidates = [TMDBMovieCandidate(id: "888", title: "晴空物语 剧场版", releaseDate: "2023-01-01", genreIDs: [16])]
        store.detailCache.write(try JSONEncoder().encode(TitleDetailCache.Entry(value: capCandidates, expiresAt: expires)), key: "series-movies/777/\(lang)", extension: "json", generation: store.currentGeneration)
        store.detailCache.write(try JSONEncoder().encode(TitleDetailCache.Entry(value: TMDBTitleDetails(title: "晴空物语 剧场版", runtimeMinutes: 100), expiresAt: expires)), key: "movie/888/\(lang)", extension: "json", generation: store.currentGeneration)

        let capSeries = HomeTitle(
            key: "晴空物语|2021", memberKeys: ["晴空物语|2021"], displayTitle: "晴空物语", kind: .series, guess: .anime,
            year: 2021, items: capItems, resumeItem: capItems[0], lastPlayed: Self.epoch, progress: 0,
            isFinished: false, isUnfinished: false, remainingSeconds: nil, caption: .year(2021), canReveal: false,
            memberFilms: [HomeMemberFilm(title: filmTitle, isManual: false)]
        )
        let capModel = TitleDetailModel(title: capSeries, home: home)
        await capModel.run()
        await capModel.movieCandidatesTask?.value
        await capModel.durationProbeTask?.value
        #expect(probeTracker.probedURLs.count == 8, "duration probes must be capped at 8 per page")
        capModel.stop()
    }

    @Test @MainActor func driveDurationProbeUsesResolveIfReadyAndRespectsHistoryOffAndPassiveMode() async throws {
        final class SpyDriveResolver: RemoteDriveResolving, @unchecked Sendable {
            private let lock = NSLock()
            private(set) var resolveCalls = 0
            private(set) var resolveIfReadyCalls = 0
            func owns(_ url: URL) -> Bool { url.host == "drive-probe.example.invalid" }
            func driveID(of url: URL) -> String? { owns(url) ? "spy-drive" : nil }
            func displayName(of url: URL) -> String? { owns(url) ? "Spy Drive" : nil }
            func resolve(_ source: MediaSource) async throws -> MediaSource {
                lock.withLock { resolveCalls += 1 }
                return source
            }
            func resolveIfReady(_ source: MediaSource) async -> MediaSource? {
                lock.withLock { resolveIfReadyCalls += 1 }
                return nil
            }
        }

        let spy = SpyDriveResolver()
        let remoteURL = URL(string: "https://drive-probe.example.invalid/dav/ep.mkv")!
        let fakeTools = EmbeddedCoverTools(ffprobe: URL(fileURLWithPath: "/usr/bin/true"), ffmpeg: nil)
        let duration = await PosterFrameSampler.probeDuration(for: remoteURL, drives: spy, tools: fakeTools)
        #expect(duration == nil)
        #expect(spy.resolveIfReadyCalls == 1, "drive probe must check resolveIfReady")
        #expect(spy.resolveCalls == 0, "drive probe must NEVER call resolve or launch QuarkFS")

        // FlayerTitleDetailService.probeDuration skips when history is off or passive.
        let rig = try HomeLibraryRig(label: "probe-passive-guard")
        defer { rig.finish() }
        let prefs = FlayerPreferencesStore(fileURL: rig.root.appendingPathComponent("prefs.json"))
        let tracker = ConcurrencyTracker()
        prefs.value.persistHistory = false
        let homeOff = FlayerHomeService(
            library: rig.library, preferences: prefs, online: nil,
            drives: spy, isPassive: false,
            probeDuration: { url in tracker.enter(url); tracker.leave(); return 100 }
        )
        defer { homeOff.model.reader.close() }
        let resOff = await homeOff.titleDetail.probeDuration(for: remoteURL)
        #expect(resOff == nil && tracker.probedURLs.isEmpty, "probeDuration must do nothing while persistHistory is off")

        prefs.value.persistHistory = true
        let homePassive = FlayerHomeService(
            library: rig.library, preferences: prefs, online: nil,
            drives: spy, isPassive: true,
            probeDuration: { url in tracker.enter(url); tracker.leave(); return 100 }
        )
        defer { homePassive.model.reader.close() }
        let resPassive = await homePassive.titleDetail.probeDuration(for: remoteURL)
        #expect(resPassive == nil && tracker.probedURLs.isEmpty, "probeDuration must do nothing in passive mode")
    }

    @Test func candidateFilteringEnforcesRuleBGuardsAndLengthTierWaitsForAllCandidateRuntimes() {
        let animeFacts = PosterContentFacts(media: .tv, genreIDs: [16, 878])
        let candidates: [TMDBMovieCandidate] = [
            TMDBMovieCandidate(id: "101", title: "星环战记 Ⅰ 起源", releaseDate: "2017-10-21", genreIDs: [16, 878]),
            TMDBMovieCandidate(id: "102", title: "星环战记 真人版", releaseDate: "2020-05-01", genreIDs: [28, 18]), // live-action rejected
            TMDBMovieCandidate(id: "103", title: "星环战记 序章", releaseDate: "1995-01-01", genreIDs: [16]), // prequel year rejected
            TMDBMovieCandidate(id: "104", title: "星环战记", releaseDate: "2018-01-01", genreIDs: [16]), // exact-name collision rejected
            TMDBMovieCandidate(id: "105", title: "星环战记物语", releaseDate: "2018-06-01", genreIDs: [16]), // no-boundary compound rejected
        ]
        let filtered = SeriesFilmMatcher.filterCandidates(
            candidates,
            seriesTitles: ["星环战记"],
            seriesYear: 2006,
            seriesFacts: animeFacts
        )
        #expect(filtered.map(\.id) == ["101"], "Rule B guards filter live-action, prequel, exact collision, and no-boundary candidates")

        // Deferred length tier: when allowLengthTier == false (some runtimes not yet settled), Tier 3 does not fire prematurely.
        let film = TitleDetailMemberFilm(
            id: "u1",
            file: TitleDetailFile(id: -1, url: URL(fileURLWithPath: "/private/fixture/星环战记/Movies/mystery.mkv"), title: "mystery", duration: 135 * 60),
            descriptor: .init()
        )
        let detail101 = ["101": TMDBTitleDetails(title: "星环战记 Ⅰ 起源", runtimeMinutes: 135, releaseDate: "2017-10-21")]
        let deferred = SeriesFilmMatcher.matchFilms(
            films: [film],
            candidates: [candidates[0]],
            candidateDetails: detail101,
            seriesTitles: ["星环战记"],
            seriesYear: 2006,
            seriesFacts: animeFacts,
            allowLengthTier: false
        )
        #expect(deferred.isEmpty, "length tier must wait until all candidate runtimes have settled")

        let settled = SeriesFilmMatcher.matchFilms(
            films: [film],
            candidates: [candidates[0]],
            candidateDetails: detail101,
            seriesTitles: ["星环战记"],
            seriesYear: 2006,
            seriesFacts: animeFacts,
            allowLengthTier: true
        )
        #expect(settled["u1"]?.tmdbMovieID == "101" && settled["u1"]?.matchedByLength == true)
    }

    @Test @MainActor func defaultFilmSelectionRecomputesUntilUserExplicitlySelectsAFilm() async throws {
        let rig = try HomeLibraryRig(label: "default-film-reselect")
        defer { rig.finish() }
        let root = rig.root.appendingPathComponent("（2006）星环战记", isDirectory: true)
        let s01 = root.appendingPathComponent("S01", isDirectory: true)
        let filmsDir = root.appendingPathComponent("剧场版合集", isDirectory: true)
        try FileManager.default.createDirectory(at: s01, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: filmsDir, withIntermediateDirectories: true)
        let (epID, epURL) = try rig.insert("S01E01.mkv", daysAgo: 2, duration: 1440, folder: s01.path)
        let filmEarlier = filmsDir.appendingPathComponent("【Ⅰ 起源】【01】.mkv")
        let filmLater = filmsDir.appendingPathComponent("【Ⅱ 叛途】【02】.mkv")
        FileManager.default.createFile(atPath: filmEarlier.path, contents: Data())
        FileManager.default.createFile(atPath: filmLater.path, contents: Data())

        let store = try #require(rig.library.artworkStore)
        var p = ParsedMediaTitle(); p.title = "星环战记"; p.year = 2006; p.season = 1; p.episode = 1; p.kind = .episode
        try store.saveIdentity(MediaIdentityRecord(mediaID: epID, parsed: p))
        let normalized = try ArtworkImageNormalizer.normalize(ArtworkTestSupport.jpeg(width: 200, height: 300))
        try store.store(normalized, key: "星环战记|2006", source: .online, provider: ArtworkService.tmdb.rawValue, providerID: "555",
                        contentFacts: PosterContentFacts(media: .tv, genreIDs: [16]), matchedTitle: "星环战记", matchedYear: 2006)
        let lang = TMDBDetailLanguage.interfaceCode(FlayerL10n.current.rawValue)
        let expires = Date().addingTimeInterval(TitleDetailCache.lifetime)
        let tvDetails = TMDBTitleDetails(title: "星环战记", runtimeMinutes: 24, releaseDate: "2006-04-06")
        store.detailCache.write(try JSONEncoder().encode(TitleDetailCache.Entry(value: tvDetails, expiresAt: expires)), key: "tv/555/\(lang)", extension: "json", generation: store.currentGeneration)

        // Return candidates with filmLater actually having an EARLIER release date than filmEarlier so sort order changes after search!
        let searchBody = try JSONSerialization.data(withJSONObject: [
            "page": 1, "total_pages": 1,
            "results": [
                ["id": 201, "title": "星环战记 Ⅰ 起源", "release_date": "2019-05-01", "genre_ids": [16]],
                ["id": 202, "title": "星环战记 Ⅱ 叛途", "release_date": "2017-01-01", "genre_ids": [16]],
            ],
        ])
        let transport = FilmSearchStubTransport { url in
            if url.path.contains("/search/movie") { return (200, searchBody) }
            return (404, Data())
        }
        let prefs = FlayerPreferencesStore(fileURL: rig.root.appendingPathComponent("prefs.json"))
        prefs.value.persistHistory = true
        prefs.value.onlinePosterMatching = true
        let online = OnlineArtworkService(
            transport: transport,
            clock: FakeArtworkClock(),
            keys: .fake(store: RecordingCredentials([MetadataKeyLookup.tmdbAccount: OnlineFixtures.key])),
            isSwitchOn: { true },
            isolated: false,
            minimumInterval: 0
        )
        let home = FlayerHomeService(
            library: rig.library, preferences: prefs, online: online,
            builder: HomeModelBuilder(fileExists: { _ in true }), isPassive: false
        )
        defer { home.model.reader.close() }
        let epItem = HomeItem(id: epID, url: epURL, title: "S01E01", season: 1, episode: 1, duration: 1440, resumePosition: 0, watched: false, lastPlayed: Self.epoch)
        let series = HomeTitle(
            key: "星环战记|2006", memberKeys: ["星环战记|2006"], displayTitle: "星环战记", kind: .series, guess: .anime,
            year: 2006, items: [epItem], resumeItem: epItem, lastPlayed: Self.epoch, progress: 0,
            isFinished: false, isUnfinished: false, remainingSeconds: nil, caption: .year(2006), canReveal: false
        )

        let model = TitleDetailModel(title: series, home: home)
        await model.run()
        await model.movieCandidatesTask?.value
        // Without explicit user selection, selectedFilmKey follows the newly sorted earliest film (2017 = filmLater).
        #expect(model.sortedFilms.first?.file.url == filmLater)
        #expect(model.selectedFilm?.file.url == filmLater)

        // Once the user explicitly selects filmEarlier, subsequent updates — including a full run() restart
        // triggered by loadKey changes (poster decision, language, matching, history) — keep that choice.
        let earlierID = try #require(model.sortedFilms.first(where: { $0.file.url == filmEarlier })?.id)
        model.select(filmKey: earlierID)
        #expect(model.selectedFilmKey == earlierID)
        await model.run()
        await model.movieCandidatesTask?.value
        #expect(model.selectedFilmKey == earlierID, "restarting run() on the same title must not reset the user's film pick")
        #expect(model.selectedFilm?.file.url == filmEarlier)
        model.stop()
    }

    @Test func tmdbMovieSearchMergesMultiplePagesUpToCap() async throws {
        let p1 = try JSONSerialization.data(withJSONObject: [
            "page": 1, "total_pages": 5,
            "results": [
                ["id": 101, "title": "星环战记 Ⅰ 起源", "release_date": "2017-10-21", "genre_ids": [16]],
                ["id": 999, "title": "毫不相干", "release_date": "2017-10-21", "genre_ids": [18]],
            ],
        ])
        let p2 = try JSONSerialization.data(withJSONObject: [
            "page": 2, "total_pages": 5,
            "results": [
                ["id": 101, "title": "星环战记 Ⅰ 起源", "release_date": "2017-10-21", "genre_ids": [16]],
                ["id": 102, "title": "星环战记 Ⅱ 叛途", "release_date": "2018-02-10", "genre_ids": [16]],
            ],
        ])
        let p3 = try JSONSerialization.data(withJSONObject: [
            "page": 3, "total_pages": 5,
            "results": [
                ["id": 103, "title": "星环战记 Ⅲ 王道", "release_date": "2018-05-26", "genre_ids": [16]],
            ],
        ])
        let transport = FilmSearchStubTransport { url in
            let page = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.first(where: { $0.name == "page" })?.value ?? "1"
            switch page {
            case "1": return (200, p1)
            case "2": return (200, p2)
            case "3": return (200, p3)
            default: return (500, Data())
            }
        }
        let client = Self.makeTMDBClient(transport: transport)
        let results = try await client.searchSeriesMovies(
            titles: ["星环战记"],
            language: "zh-Hans",
            seriesYear: 2006,
            seriesFacts: PosterContentFacts(media: .tv, genreIDs: [16]),
            maxPages: 3
        )
        #expect(results.map(\.id) == ["101", "102", "103"], "merges unique candidates across pages 1..3")
        #expect(transport.recordedURLs.count == 3, "stops at maxPages=3 even when total_pages=5")
    }

    @Test func endToEndUnplayedFilmsDiscoverMergeApplyAndSortWithNoPlacementNote() async throws {
        let root = try Self.makeTempDir()
        defer { try? FileManager.default.removeItem(at: root) }
        let seriesRoot = root.appendingPathComponent("（2006）星环战记", isDirectory: true)
        let s01 = seriesRoot.appendingPathComponent("S01", isDirectory: true)
        let filmsDir = seriesRoot.appendingPathComponent("剧场版合集", isDirectory: true)
        try FileManager.default.createDirectory(at: s01, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: filmsDir, withIntermediateDirectories: true)

        let ep1 = s01.appendingPathComponent("【星环战记】【01】.mkv")
        let f1 = filmsDir.appendingPathComponent("【Ⅰ 起源】【01】.mkv")
        let f2 = filmsDir.appendingPathComponent("【Ⅱ 叛途】【02】.mkv")
        let f3 = filmsDir.appendingPathComponent("【Ⅲ 王道】【03】.mkv")
        let f4 = filmsDir.appendingPathComponent("【Ⅳ 复活的星环】.mkv")
        for f in [ep1, f1, f2, f3, f4] { FileManager.default.createFile(atPath: f.path, contents: Data()) }

        let existingEp = TitleDetailFile(id: 1, url: ep1, title: "01", season: 1, episode: 1, duration: 1440)
        let initial = TitleDetailLocal(
            titleKey: "星环战记|2006", displayTitle: "星环战记", year: 2006, kind: .series,
            files: [existingEp], preferredFileID: 1, fileExists: { _ in true }
        )
        let discoverer = TitleDetailFolderDiscoverer(cacheLifetime: 0)
        let discovered = await discoverer.discoverAll(
            existingFiles: [existingEp],
            existingFilmURLs: [],
            keys: ["星环战记|2006"],
            isSeries: true
        )
        let merged = FlayerTitleDetailService.merging(
            initial: initial,
            rawFiles: [existingEp],
            rawFilms: [],
            discoveredEpisodes: discovered.episodeFiles,
            discoveredFilms: discovered.filmFiles,
            placementsByPath: [:],
            seriesKeys: ["星环战记|2006"],
            seriesTitles: ["星环战记"],
            preferredFileID: 1,
            fileExists: { _ in true }
        )
        #expect(merged.films.count == 4)
        #expect(merged.films.allSatisfy { $0.placementNote == nil }, "normal films-folder files carry no placement note")
        let candidates = [
            TMDBMovieCandidate(id: "101", title: "星环战记 Ⅰ 起源", releaseDate: "2017-10-21", genreIDs: [16]),
            TMDBMovieCandidate(id: "102", title: "星环战记 Ⅱ 叛途", releaseDate: "2018-02-10", genreIDs: [16]),
            TMDBMovieCandidate(id: "103", title: "星环战记 Ⅲ 王道", releaseDate: "2018-05-26", genreIDs: [16]),
            TMDBMovieCandidate(id: "104", title: "星环战记 复活的星环", releaseDate: "2019-02-09", genreIDs: [16]),
        ]
        let matches = SeriesFilmMatcher.matchFilms(films: merged.films, candidates: candidates, seriesTitles: ["星环战记"])
        let sorted = SeriesFilmMatcher.sortFilms(merged.films, matches: matches) { film, match in
            match?.candidate?.title ?? film.descriptor.fallbackTitle(prefix: "剧场版")
        }
        #expect(sorted.compactMap { matches[$0.id]?.tmdbMovieID } == ["101", "102", "103", "104"])
    }

    @Test @MainActor func productionTitleDetailMovieSearchSendsOnlySeriesTitleAndCachesSevenDays() async throws {
        let rig = try HomeLibraryRig(label: "prod-movie-search")
        defer { rig.finish() }
        let root = rig.root.appendingPathComponent("（2006）星环战记", isDirectory: true)
        let s01 = root.appendingPathComponent("S01", isDirectory: true)
        let filmsDir = root.appendingPathComponent("剧场版合集", isDirectory: true)
        try FileManager.default.createDirectory(at: s01, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: filmsDir, withIntermediateDirectories: true)
        let (epID, epURL) = try rig.insert("S01E01.mkv", daysAgo: 2, duration: 1440, folder: s01.path)
        // Oddly named film whose filename MUST NEVER appear in any outgoing URL!
        let oddFilm = filmsDir.appendingPathComponent("PRIVATE_SECRET_FILENAME_9981.mkv")
        FileManager.default.createFile(atPath: oddFilm.path, contents: Data())

        let store = try #require(rig.library.artworkStore)
        var p = ParsedMediaTitle(); p.title = "星环战记"; p.year = 2006; p.season = 1; p.episode = 1; p.kind = .episode
        try store.saveIdentity(MediaIdentityRecord(mediaID: epID, parsed: p))
        let normalized = try ArtworkImageNormalizer.normalize(ArtworkTestSupport.jpeg(width: 200, height: 300))
        try store.store(normalized, key: "星环战记|2006", source: .online, provider: ArtworkService.tmdb.rawValue, providerID: "555",
                        contentFacts: PosterContentFacts(media: .tv, genreIDs: [16]), matchedTitle: "星环战记", matchedYear: 2006)
        let lang = TMDBDetailLanguage.interfaceCode(FlayerL10n.current.rawValue)
        let expires = Date().addingTimeInterval(TitleDetailCache.lifetime)
        let tvDetails = TMDBTitleDetails(title: "星环战记", originalTitle: "Star Ring Chronicle", runtimeMinutes: 24, releaseDate: "2006-04-06")
        store.detailCache.write(try JSONEncoder().encode(TitleDetailCache.Entry(value: tvDetails, expiresAt: expires)), key: "tv/555/\(lang)", extension: "json", generation: store.currentGeneration)

        let searchBody = try JSONSerialization.data(withJSONObject: [
            "page": 1, "total_pages": 1,
            "results": [["id": 101, "title": "星环战记 Ⅰ 起源", "release_date": "2017-10-21", "genre_ids": [16]]],
        ])
        let movieBody = try JSONSerialization.data(withJSONObject: [
            "id": 101, "title": "星环战记 Ⅰ 起源", "release_date": "2017-10-21", "runtime": 135, "overview": "起源",
        ])
        let transport = FilmSearchStubTransport { url in
            if url.path.contains("/search/movie") { return (200, searchBody) }
            if url.path.contains("/movie/101") { return (200, movieBody) }
            return (404, Data())
        }
        let prefs = FlayerPreferencesStore(fileURL: rig.root.appendingPathComponent("prefs.json"))
        prefs.value.persistHistory = true
        prefs.value.onlinePosterMatching = true
        let online = OnlineArtworkService(
            transport: transport,
            clock: FakeArtworkClock(),
            keys: .fake(store: RecordingCredentials([MetadataKeyLookup.tmdbAccount: OnlineFixtures.key])),
            isSwitchOn: { true },
            isolated: false,
            minimumInterval: 0
        )
        let home = FlayerHomeService(
            library: rig.library, preferences: prefs, online: online,
            builder: HomeModelBuilder(fileExists: { _ in true }), isPassive: false,
            probeDuration: { _ in nil }
        )
        defer { home.model.reader.close() }
        let epItem = HomeItem(id: epID, url: epURL, title: "S01E01", season: 1, episode: 1, duration: 1440, resumePosition: 0, watched: false, lastPlayed: Self.epoch)
        let series = HomeTitle(
            key: "星环战记|2006", memberKeys: ["星环战记|2006"], displayTitle: "星环战记", kind: .series, guess: .anime,
            year: 2006, items: [epItem], resumeItem: epItem, lastPlayed: Self.epoch, progress: 0,
            isFinished: false, isUnfinished: false, remainingSeconds: nil, caption: .year(2006), canReveal: false
        )

        let model = TitleDetailModel(title: series, home: home)
        await model.run()
        await model.movieCandidatesTask?.value
        let searchRequests = transport.recordedURLs.filter { $0.path.contains("/search/movie") }
        #expect(!searchRequests.isEmpty)
        for url in transport.recordedURLs {
            let text = url.absoluteString.removingPercentEncoding ?? url.absoluteString
            #expect(!text.contains("PRIVATE_SECRET_FILENAME_9981"), "filename must NEVER be sent online")
            #expect(!text.contains("剧场版合集"), "folder name must NEVER be sent online")
        }
        let sentQueries = Set(searchRequests.compactMap { URLComponents(url: $0, resolvingAgainstBaseURL: false)?.queryItems?.first(where: { $0.name == "query" })?.value })
        #expect(sentQueries.isSubset(of: ["星环战记", "Star Ring Chronicle"]))
        model.stop()

        // Second open reuses the 7-day cache with zero extra /search/movie requests.
        let countAfterFirst = transport.recordedURLs.filter { $0.path.contains("/search/movie") }.count
        let model2 = TitleDetailModel(title: series, home: home)
        await model2.run()
        await model2.movieCandidatesTask?.value
        #expect(transport.recordedURLs.filter { $0.path.contains("/search/movie") }.count == countAfterFirst)
        model2.stop()
    }

    @Test @MainActor func filmMatchingTiersTwoThreeAndChooseFilmMatchTMDBRefPath() async throws {
        // Tier 2 (part number only, no subtitle) & Tier 3 (length only, no name/part)
        let fPart = TitleDetailMemberFilm(
            id: "part-only",
            file: TitleDetailFile(id: -1, url: URL(fileURLWithPath: "/private/fixture/星环战记/Movies/Movie 02.mkv"), title: "Movie 02"),
            descriptor: SeriesFilmRules.parseFilmDescriptor(from: URL(fileURLWithPath: "/private/fixture/星环战记/Movies/Movie 02.mkv"), seriesTitles: ["星环战记"])
        )
        let fLength = TitleDetailMemberFilm(
            id: "length-only",
            file: TitleDetailFile(id: -2, url: URL(fileURLWithPath: "/private/fixture/星环战记/Movies/disc_09.mkv"), title: "disc_09", duration: 112 * 60),
            descriptor: SeriesFilmRules.parseFilmDescriptor(from: URL(fileURLWithPath: "/private/fixture/星环战记/Movies/disc_09.mkv"), seriesTitles: ["星环战记"])
        )
        let candidates = [
            TMDBMovieCandidate(id: "202", title: "星环战记 Ⅱ 叛途", releaseDate: "2018-02-10", genreIDs: [16]),
            TMDBMovieCandidate(id: "204", title: "星环战记 复活的星环", releaseDate: "2019-02-09", genreIDs: [16]),
        ]
        let details: [String: TMDBTitleDetails] = [
            "202": TMDBTitleDetails(title: "星环战记 Ⅱ 叛途", runtimeMinutes: 133, releaseDate: "2018-02-10"),
            "204": TMDBTitleDetails(title: "星环战记 复活的星环", runtimeMinutes: 112, releaseDate: "2019-02-09"),
        ]
        let matches = SeriesFilmMatcher.matchFilms(films: [fPart, fLength], candidates: candidates, candidateDetails: details, seriesTitles: ["星环战记"])
        #expect(matches["part-only"]?.tmdbMovieID == "202" && matches["part-only"]?.matchedByLength == false)
        #expect(matches["length-only"]?.tmdbMovieID == "204" && matches["length-only"]?.matchedByLength == true)

        // chooseFilmMatch persists media_placement.tmdb_ref and keeps it locked on reload.
        let rig = try HomeLibraryRig(label: "choose-film-match")
        defer { rig.finish() }
        let root = rig.root.appendingPathComponent("（2006）星环战记", isDirectory: true)
        let s01 = root.appendingPathComponent("S01", isDirectory: true)
        let filmsDir = root.appendingPathComponent("剧场版合集", isDirectory: true)
        try FileManager.default.createDirectory(at: s01, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: filmsDir, withIntermediateDirectories: true)
        let (epID, epURL) = try rig.insert("S01E01.mkv", daysAgo: 2, duration: 1440, folder: s01.path)
        let unplayedFilm = filmsDir.appendingPathComponent("mystery_film.mkv")
        FileManager.default.createFile(atPath: unplayedFilm.path, contents: Data())
        let store = try #require(rig.library.artworkStore)
        var p = ParsedMediaTitle(); p.title = "星环战记"; p.year = 2006; p.season = 1; p.episode = 1; p.kind = .episode
        try store.saveIdentity(MediaIdentityRecord(mediaID: epID, parsed: p))

        let prefs = FlayerPreferencesStore(fileURL: rig.root.appendingPathComponent("prefs.json"))
        prefs.value.persistHistory = true
        prefs.value.onlinePosterMatching = false
        let home = FlayerHomeService(library: rig.library, preferences: prefs, online: nil,
                                     builder: HomeModelBuilder(fileExists: { _ in true }), isPassive: false)
        defer { home.model.reader.close() }
        let epItem = HomeItem(id: epID, url: epURL, title: "S01E01", season: 1, episode: 1, duration: 1440, resumePosition: 0, watched: false, lastPlayed: Self.epoch)
        let series = HomeTitle(key: "星环战记|2006", memberKeys: ["星环战记|2006"], displayTitle: "星环战记", kind: .series, guess: .anime,
                               year: 2006, items: [epItem], resumeItem: epItem, lastPlayed: Self.epoch, progress: 0,
                               isFinished: false, isUnfinished: false, remainingSeconds: nil, caption: .year(2006), canReveal: false)
        let model = TitleDetailModel(title: series, home: home)
        await model.run()
        let discoveredFilm = try #require(model.sortedFilms.first { $0.file.url == unplayedFilm })
        let candidate = ArtworkSearchCandidate(
            service: .tmdb, providerID: "204", title: "星环战记 复活的星环", year: 2019, kind: .film,
            posterURL: URL(string: "https://image.tmdb.org/t/p/w500/f204.jpg")!
        )
        let ok = await model.chooseFilmMatch(candidate, for: discoveredFilm)
        #expect(ok == true)
        await model.localReloadTask?.value
        let placementPath = try #require(MediaLibrary.placementPath(for: unplayedFilm))
        let placement = try #require(store.placement(forPath: placementPath))
        #expect(placement.role == .film && placement.seriesKey == "星环战记|2006" && placement.tmdbRef == "204")
        #expect(model.sortedFilms.first(where: { $0.file.url == unplayedFilm })?.lockedTMDBMovieID == "204")
        model.stop()
    }

    @Test func inlineDecimalSpecialPointerRowsPlacementCountsNextUpQueuesAndDriveIsolation() throws {
        // Multi-season series: S01 (E1..E25), S02 (E1..E2), plus decimal specials S01 8.5, 17.5, 25.5,
        // S02 1.5, and non-decimal OVA / SP01.
        var files: [TitleDetailFile] = []
        for n in 1...25 {
            files.append(TitleDetailFile(
                id: Int64(n),
                url: URL(fileURLWithPath: "/private/fixture/星环战记/S01/星环战记 S01E\(String(format: "%02d", n)).mkv"),
                title: "S01E\(n)", season: 1, episode: n, duration: 1440, watched: n <= 8
            ))
        }
        for n in 1...2 {
            files.append(TitleDetailFile(
                id: Int64(200 + n),
                url: URL(fileURLWithPath: "/private/fixture/星环战记/S02/星环战记 S02E\(String(format: "%02d", n)).mkv"),
                title: "S02E\(n)", season: 2, episode: n, duration: 1440
            ))
        }
        let sp85 = TitleDetailFile(
            id: 501, url: URL(fileURLWithPath: "/private/fixture/星环战记/S01/【S01】【08.5】【面具之轨迹】.mkv"),
            title: "08.5", season: 0, episode: nil, episodeTitle: "面具之轨迹", isSpecial: true, fractionalEpisode: "8.5",
            duration: 1440, watched: true
        )
        let sp175 = TitleDetailFile(
            id: 502, url: URL(fileURLWithPath: "/private/fixture/星环战记/S01/【S01】【17.5】【星环前夜】.mkv"),
            title: "17.5", season: 0, episode: nil, episodeTitle: "星环前夜", isSpecial: true, fractionalEpisode: "17.5",
            duration: 1440, resumePosition: 720
        )
        let sp255 = TitleDetailFile(
            id: 503, url: URL(fileURLWithPath: "/private/fixture/星环战记/S01/【S01】【25.5】.mkv"),
            title: "25.5", season: 0, episode: nil, episodeTitle: nil, isSpecial: true, fractionalEpisode: "25.5",
            duration: 1440
        )
        let spS2 = TitleDetailFile(
            id: 504, url: URL(fileURLWithPath: "/private/fixture/星环战记/S02/【S02】【01.5】【序幕】.mkv"),
            title: "S02 1.5", season: 0, episode: nil, episodeTitle: "序幕", isSpecial: true, fractionalEpisode: "1.5",
            duration: 1440
        )
        let spOVA = TitleDetailFile(
            id: 505, url: URL(fileURLWithPath: "/private/fixture/星环战记/S01/【S01】【OVA】【晴空】.mkv"),
            title: "OVA", season: 0, episode: nil, episodeTitle: "晴空", isSpecial: true, specialTag: "OVA",
            duration: 1800
        )
        let spInt = TitleDetailFile(
            id: 506, url: URL(fileURLWithPath: "/private/fixture/星环战记/Specials/SP01.mkv"),
            title: "SP01", season: 0, episode: 1, isSpecial: true, duration: 900
        )
        files.append(contentsOf: [sp85, sp175, sp255, spS2, spOVA, spInt])

        let local = TitleDetailLocal(
            titleKey: "星环战记", displayTitle: "星环战记", year: 2006, kind: .series,
            files: files, preferredFileID: 8, fileExists: { _ in true }
        )
        let s1Group = try #require(local.seasons.first { $0.id == .numbered(1) })
        #expect(s1Group.episodes.count == 25, "decimal specials do not enter season episode count")
        #expect(local.nextUp?.id == 9, "nextUp stays E9 and never picks a decimal special")

        let season0 = TMDBSeasonDetails(seasonNumber: 0, episodes: [
            TMDBEpisodeDetails(number: 1, name: "SP 01 幕后花絮", overview: nil, airDate: nil, runtimeMinutes: 15, still: nil),
            TMDBEpisodeDetails(number: 2, name: "8.5 假面之轨迹", overview: nil, airDate: nil, runtimeMinutes: 24, still: nil),
        ])

        FlayerL10n.$override.withValue(.zhHans) {
            #expect(TitleDetailEpisodes.summary(group: s1Group, local: local, tmdbSeason: nil, showsSeasonName: true) == "第 1 季 · 25 集 · 已看 8 集")

            let itemsWithTMDB = TitleDetailEpisodes.listItems(
                group: s1Group, local: local, season: nil, tmdbReady: true, missing: [], season0Details: season0
            )
            // 25 regular episodes + 3 S01 decimal specials (8.5, 17.5, 25.5); S02 1.5, OVA, SP01 excluded!
            #expect(itemsWithTMDB.count == 28)
            let ids = itemsWithTMDB.map(\.id)
            // 8.5 between 8 and 9
            #expect(ids[7] == 8 && ids[8] == 501 && ids[9] == 9)
            // 17.5 between 17 and 18 (index shifted +1 by 8.5)
            #expect(ids[17] == 17 && ids[18] == 502 && ids[19] == 18)
            // 25.5 at the very end after 25
            #expect(ids[26] == 25 && ids[27] == 503)
            #expect(!ids.contains(504) && !ids.contains(505) && !ids.contains(506))

            if case .specialPointer(let p85) = itemsWithTMDB[8] {
                #expect(p85.label == "特别篇 8.5 · 假面之轨迹")
                #expect(p85.status == .watched)
                #expect(p85.accessibilityLabel == "特别篇 8.5，假面之轨迹，位于第 8 集之后，已看完")
            } else { Issue.record("expected pointer row for 8.5") }

            if case .specialPointer(let p175) = itemsWithTMDB[18] {
                #expect(p175.label == "特别篇 17.5 · 星环前夜")
                #expect(p175.status == .remaining("剩余 12 分钟"))
            } else { Issue.record("expected pointer row for 17.5") }

            if case .specialPointer(let p255) = itemsWithTMDB[27] {
                #expect(p255.label == "特别篇 25.5")
                #expect(p255.status == .none)
                #expect(p255.accessibilityLabel == "特别篇 25.5，位于第 25 集之后")
            } else { Issue.record("expected pointer row for 25.5") }

            // Without season 0 loaded, falls back to parsed episodeTitle.
            let itemsNoS0 = TitleDetailEpisodes.listItems(group: s1Group, local: local, season: nil, tmdbReady: false, missing: [])
            if case .specialPointer(let p85Local) = itemsNoS0[8] {
                #expect(p85Local.label == "特别篇 8.5 · 面具之轨迹")
                #expect(p85Local.accessibilityLabel == "特别篇 8.5，面具之轨迹，位于第 8 集之后，已看完")
            } else { Issue.record("expected local fallback pointer row for 8.5") }
        }

        // Queue shape 1: played from pointer row → full flattened regular queue (all non-special seasons)
        // with 8.5 inserted between S1E8 and S1E9 so playback continues through S1E25 and on into S2E1.
        let pointerQueue = TitleDetailQueueBuilder.sourcesForInlineSpecial(
            in: local, seasonNumber: 1, specialURL: sp85.url, fileExists: { _ in true }
        )
        #expect(pointerQueue.count == 28)
        #expect(pointerQueue[7].url == files[7].url)   // S1E8
        #expect(pointerQueue[8].url == sp85.url)       // Special 8.5 (current)
        #expect(pointerQueue[9].url == files[8].url)   // S1E9 (next up!)
        #expect(pointerQueue[25].url == files[24].url) // S1E25
        #expect(pointerQueue[26].url == files[25].url) // S2E1 (continues into season 2!)
        #expect(pointerQueue[27].url == files[26].url) // S2E2
        #expect(TitleDetailQueueBuilder.currentSource(for: sp85.url, in: pointerQueue)?.url == sp85.url)

        // Playing trailing S1 special 25.5 continues directly into S2E1.
        let trailingPointerQueue = TitleDetailQueueBuilder.sourcesForInlineSpecial(
            in: local, seasonNumber: 1, specialURL: sp255.url, fileExists: { _ in true }
        )
        #expect(trailingPointerQueue.count == 28)
        #expect(trailingPointerQueue[24].url == files[24].url) // S1E25
        #expect(trailingPointerQueue[25].url == sp255.url)     // Special 25.5 (current)
        #expect(trailingPointerQueue[26].url == files[25].url) // S2E1 (next up!)

        // Queue shape 2: played from 特别篇 → specials only.
        let specialsQueue = TitleDetailQueueBuilder.sources(for: local, targetURL: sp85.url, fileExists: { _ in true })
        #expect(specialsQueue.count == 6)
        #expect(specialsQueue.allSatisfy { url in [sp85, sp175, sp255, spS2, spOVA, spInt].map(\.url).contains(url.url) })

        // Queue shape 3: regular episode E8 still advances straight to E9 (no special in default queue).
        let regularQueue = TitleDetailQueueBuilder.sources(for: local, targetURL: files[7].url, fileExists: { _ in true })
        #expect(regularQueue[7].url == files[7].url && regularQueue[8].url == files[8].url)
        #expect(!regularQueue.contains(where: { $0.url == sp85.url }))

        // Single-season series takes ALL decimal specials regardless of origin season folder.
        let singleSeasonFiles = Array(files.prefix(25)) + [sp85, spS2, spOVA]
        let singleSeasonLocal = TitleDetailLocal(
            titleKey: "星环战记", displayTitle: "星环战记", year: 2006, kind: .series,
            files: singleSeasonFiles, fileExists: { _ in true }
        )
        let singleS1 = try #require(singleSeasonLocal.seasons.first { $0.id == .numbered(1) })
        let singleItems = TitleDetailEpisodes.listItems(group: singleS1, local: singleSeasonLocal, season: nil, tmdbReady: false, missing: [])
        #expect(singleItems.contains(where: { $0.id == 501 }) && singleItems.contains(where: { $0.id == 504 }))
        #expect(!singleItems.contains(where: { $0.id == 505 }), "OVA still excluded")

        // Dot-separated scene filenames like `Show.S01E08.5.1080p.mkv` still resolve origin season 1.
        #expect(MediaTitleParser.specialOriginSeason(of: URL(fileURLWithPath: "/private/fixture/夜班医生/夜班医生.S01E08.5.1080p.mkv")) == 1)

        // Drive page shows NO pointer rows.
        let driveLocal = TitleDetailLocal(
            titleKey: "drive:1", displayTitle: "星环战记", year: 2006, kind: .series,
            files: singleSeasonFiles, isDrive: true, fileExists: { _ in true }
        )
        let driveS1 = try #require(driveLocal.seasons.first { $0.id == .numbered(1) })
        let driveItems = TitleDetailEpisodes.listItems(group: driveS1, local: driveLocal, season: nil, tmdbReady: false, missing: [])
        #expect(driveItems.allSatisfy { if case .episode = $0 { return true } else { return false } })
    }
}
