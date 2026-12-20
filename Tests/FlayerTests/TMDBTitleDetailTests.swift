import Foundation
import Testing
@testable import Flayer

@Suite struct TMDBTitleDetailTests {
    @Test func movieReadsDetailsAndOrderedCreditsFromExistingID() async throws {
        let transport = DetailTransport([
            .init("/3/movie/41", "fr-FR"): .json([
                "id": 41, "title": "Le phare", "original_title": "The Lighthouse", "original_language": "en",
                "overview": "Une tempête approche.", "tagline": "Restez à quai.", "runtime": 112,
                "release_date": "2025-10-09", "vote_average": 7.25, "genres": [["id": 18, "name": "Drame"]],
                "production_countries": [["iso_3166_1": "CA", "name": "Canada"]], "poster_path": "/poster.jpg", "backdrop_path": "/wide.jpg"
            ]),
            .init("/3/movie/41/credits", "fr-FR"): .json([
                "cast": [["id": 2, "order": 3, "name": "Alex Snow", "character": "Léo"],
                         ["id": 1, "order": 0, "name": "Sage Lake", "character": "Camille", "profile_path": "/sage.jpg"],
                         ["id": 3, "order": 1]],
                "crew": [["name": "Robin Bay", "job": "Producer"], ["id": 4, "name": "River Hall", "job": "Director"]]
            ])
        ])
        let details = try await client(transport).titleDetails(media: .movie, providerID: "41", language: "fr")

        #expect(details.title == "Le phare")
        #expect(details.originalTitle == "The Lighthouse")
        #expect(details.originalLanguage == "en")
        #expect(details.overview == "Une tempête approche.")
        #expect(details.tagline == "Restez à quai.")
        #expect(details.runtimeMinutes == 112)
        #expect(details.releaseDate == "2025-10-09")
        #expect(details.voteAverage == 7.25)
        #expect(details.genres == [TMDBGenre(id: 18, name: "Drame")])
        #expect(details.productionCountries == [TMDBProductionCountry(code: "CA", name: "Canada")])
        #expect(details.cast.map(\.name) == ["Sage Lake", "Alex Snow"])
        #expect(details.cast.map(\.character) == ["Camille", "Léo"])
        #expect(details.directors.map(\.name) == ["River Hall"])
        #expect(details.seasons.isEmpty && details.creators.isEmpty)
        #expect(details.poster?.url?.path == "/t/p/w500/poster.jpg")
        #expect(details.backdrop?.url?.path == "/t/p/w780/wide.jpg")
        #expect(details.cast.first?.profile?.url?.path == "/t/p/w185/sage.jpg")
        let exchanges = await transport.exchanges
        #expect(exchanges.map(\.route) == [.init("/3/movie/41", "fr-FR"), .init("/3/movie/41/credits", "fr-FR")])
        let onlyExpectedAPIData = exchanges.allSatisfy { $0.onlyExpectedAPIData }
        #expect(onlyExpectedAPIData)
    }

    @Test func seriesSummariesDoNotFetchEpisodesUntilSeasonOpens() async throws {
        let titlePath = "/3/tv/16", seasonPath = "/3/tv/16/season/0"
        let transport = DetailTransport([
            .init(titlePath, "en-US"): .json([
                "id": 16, "name": "The Waystation", "original_language": "en", "first_air_date": "2024-07-06",
                "episode_run_time": [0, 36], "origin_country": ["GB"], "poster_path": "//untrusted.example/series.jpg",
                "created_by": [["id": 9, "name": "Robin Pine"]],
                "seasons": [["season_number": 2, "name": "Season Two", "episode_count": 7], ["season_number": 0, "name": "Specials"],
                            ["season_number": 1, "name": "Series One", "episode_count": 10, "air_date": "2024-07-06"], ["name": "Unnumbered"]]
            ]),
            .init(titlePath + "/credits", "en-US"): .json(["cast": [["name": "Sage Lake", "profile_path": NSNull()]]]),
            .init(seasonPath, "en-US"): .json([
                "season_number": 0, "name": "Specials",
                "episodes": [["episode_number": 2, "name": "Lost luggage", "overview": "One case goes missing.",
                              "air_date": "2025-09-15", "runtime": 22, "still_path": "/still.jpg"],
                             ["episode_number": 1, "runtime": NSNull(), "still_path": "/../unsafe.jpg"], ["name": "No number"], NSNull()] as [Any]
            ])
        ])
        let client = client(transport)
        let title = try await client.titleDetails(media: .tv, providerID: "16", language: "en")
        #expect(title.releaseDate == "2024-07-06")
        #expect(title.runtimeMinutes == 36)
        #expect(title.productionCountries == [TMDBProductionCountry(code: "GB", name: nil)])
        #expect(title.creators.map(\.name) == ["Robin Pine"])
        #expect(title.poster == nil && title.voteAverage == nil && title.overview == nil && title.tagline == nil)
        #expect(title.cast.first?.character == nil && title.cast.first?.profile == nil)
        #expect(title.seasons.map(\.seasonNumber) == [0, 1, 2])
        #expect(title.seasons.map(\.episodeCount) == [nil, 10, 7])
        #expect(title.seasons.first?.airDate == nil)
        let titleExchanges = await transport.exchanges
        #expect(titleExchanges.map(\.route.path) == [titlePath, titlePath + "/credits"])

        let season = try await client.seasonDetails(providerID: "16", seasonNumber: 0, language: "en-US", originalLanguage: title.originalLanguage)
        #expect(season.seasonNumber == 0 && season.name == "Specials")
        #expect(season.episodes.map(\.number) == [1, 2])
        #expect(season.episodes.first?.name == nil && season.episodes.first?.runtimeMinutes == nil && season.episodes.first?.still == nil)
        let episode = try #require(season.episodes.last)
        #expect(episode.name == "Lost luggage")
        #expect(episode.overview == "One case goes missing.")
        #expect(episode.airDate == "2025-09-15")
        #expect(episode.runtimeMinutes == 22)
        #expect(episode.still?.url?.path == "/t/p/w300/still.jpg")
        let allExchanges = await transport.exchanges
        #expect(allExchanges.map(\.route.path) == [titlePath, titlePath + "/credits", seasonPath])
    }

    @Test func fallbackPreservesInterfaceTextThenFillsFromEnglishAndOriginal() async throws {
        // D5.5: translation fallbacks run only when title or overview is missing (not tagline/genres/cast character),
        // and season fallback runs only when empty or more than half the episodes lack an overview.
        let titlePath = "/3/tv/57", creditsPath = titlePath + "/credits", seasonPath = titlePath + "/season/4"
        let transport = DetailTransport([
            .init(titlePath, "zh-TW"): .json(["name": "夜班", "original_language": "ja", "overview": " "]),
            .init(titlePath, "en-US"): .json(["name": "Night Shift", "overview": " "]),
            .init(titlePath, "ja-JP"): .json(["name": "夜勤", "original_name": "夜勤", "overview": "夜の勤務。", "tagline": "夜は長い。",
                                                "genres": [["id": 18, "name": "ドラマ"]]]),
            .init(creditsPath, "zh-TW"): .json(["cast": [["id": 1, "name": "小川"]]]),
            .init(creditsPath, "en-US"): .json(["cast": [["id": 1, "name": "Ogawa", "character": "The guard"]]]),
            .init(seasonPath, "zh-TW"): .json(["name": "第四季", "episodes": [["episode_number": 1, "name": "交班"]]]),
            .init(seasonPath, "en-US"): .json(["name": "Season Four", "overview": "The final shift.", "episodes": [["episode_number": 1, "name": "Handover"]]]),
            .init(seasonPath, "ja-JP"): .json(["name": "第四期", "episodes": [["episode_number": 1, "overview": "交代の時間。"]]])
        ])
        let client = client(transport)
        let title = try await client.titleDetails(media: .tv, providerID: "57", language: "zh-Hant")
        #expect(title.title == "夜班" && title.originalTitle == "夜勤")
        #expect(title.overview == "夜の勤務。" && title.tagline == "夜は長い。")
        #expect(title.genres.map(\.name) == ["ドラマ"])
        // Cast already present in zh-TW -> no extra credits fallback just for missing character name.
        #expect(title.cast.map(\.name) == ["小川"] && title.cast.map(\.character) == [nil])
        let season = try await client.seasonDetails(providerID: "57", seasonNumber: 4, language: "zh-Hant", originalLanguage: title.originalLanguage)
        #expect(season.name == "第四季" && season.overview == "The final shift.")
        #expect(season.episodes.first?.name == "交班" && season.episodes.first?.overview == "交代の時間。")
        let exchanges = await transport.exchanges
        #expect(exchanges.map(\.route) == [
            .init(titlePath, "zh-TW"), .init(titlePath, "en-US"), .init(titlePath, "ja-JP"),
            .init(creditsPath, "zh-TW"),
            .init(seasonPath, "zh-TW"), .init(seasonPath, "en-US"), .init(seasonPath, "ja-JP")
        ])
        let onlyExpectedAPIData = exchanges.allSatisfy { $0.onlyExpectedAPIData }
        #expect(onlyExpectedAPIData)
    }

    @Test func embeddedCreditsAndTightenedFallbacksEliminateExtraRequests() async throws {
        // D5.5: append_to_response=credits eliminates /credits; no fallback for missing tagline or <= half missing episode overviews.
        let titlePath = "/3/tv/61", seasonPath = titlePath + "/season/1"
        let transport = DetailTransport([
            .init(titlePath, "zh-CN"): .json([
                "id": 61, "name": "时轨之门", "original_language": "ja", "overview": "关于时间线的故事。",
                "credits": ["cast": [["id": 1, "order": 0, "name": "林澈"]], "crew": []]
            ]),
            .init(seasonPath, "zh-CN"): .json([
                "season_number": 1, "name": "第一季",
                "episodes": [
                    ["episode_number": 1, "name": "起点", "overview": "第一集简介。"],
                    ["episode_number": 2, "name": "分歧"]
                ]
            ])
        ])
        let c = client(transport)
        let title = try await c.titleDetails(media: .tv, providerID: "61", language: "zh")
        #expect(title.title == "时轨之门" && title.cast.map(\.name) == ["林澈"])
        let season = try await c.seasonDetails(providerID: "61", seasonNumber: 1, language: "zh", originalLanguage: "ja")
        #expect(season.episodes.count == 2)
        let exchanges = await transport.exchanges
        #expect(exchanges.map(\.route) == [.init(titlePath, "zh-CN"), .init(seasonPath, "zh-CN")])
        let onlyExpectedAPIData = exchanges.allSatisfy { $0.onlyExpectedAPIData }
        #expect(onlyExpectedAPIData)
    }

    @Test func imageRequestsAreValidatedUnauthenticatedAndNormalized() async throws {
        let route = DetailTransport.Route("/t/p/w780/frame.jpg", nil)
        let transport = DetailTransport([route: .init(status: 200, body: ArtworkTestSupport.jpeg(width: 320, height: 180, seed: 7))])
        let image = try #require(TMDBDetailImage(kind: .backdrop, path: "/frame.jpg"))
        let result = try await client(transport).detailImage(image)
        #expect(result.width == 320 && result.height == 180)
        #expect(!result.data.isEmpty)
        #expect(TMDBDetailImage(kind: .profile, path: "/x.jpg?anything=1") == nil)
        #expect(TMDBDetailImage(kind: .profile, path: "/a/b.jpg") == nil)
        #expect(TMDBDetailImage(kind: .profile, path: "https://untrusted.example/image.jpg") == nil)
        let exchanges = await transport.exchanges
        #expect(exchanges.map(\.route) == [route])
        #expect(exchanges.first?.onlyExpectedImageData == true)
    }

    @Test func malformedIDsAndSeasonNumbersNeverReachTransport() async {
        let transport = DetailTransport([:])
        let client = client(transport)
        await #expect(throws: ArtworkOnlineError.badResponse) {
            _ = try await client.titleDetails(media: .movie, providerID: "7/looks-like-a-file.mkv", language: "en")
        }
        await #expect(throws: ArtworkOnlineError.badResponse) {
            _ = try await client.seasonDetails(providerID: "7", seasonNumber: -1, language: "en", originalLanguage: nil)
        }
        let exchanges = await transport.exchanges
        #expect(exchanges.isEmpty)
    }

    @Test func aRefreshInvalidatedAfterDetailsSendsNoCreditsOrFallback() async {
        let route = DetailTransport.Route("/3/movie/19", "en-US")
        let transport = DetailTransport([route: .json(["id": 19, "title": "Phosphor"])])
        let client = client(transport)
        await #expect(throws: ArtworkOnlineError.disabled) {
            _ = try await client.titleDetails(media: .movie, providerID: "19", language: "en", isAllowed: { await transport.exchanges.isEmpty })
        }
        let exchanges = await transport.exchanges
        #expect(exchanges.map(\.route) == [route])
    }

    @Test func authenticationIsExcludedFromErrorsAndCacheData() async {
        let path = "/3/movie/43"
        let route = DetailTransport.Route(path, "de-DE")
        let failing = DetailTransport([:], failingRoute: route)
        do {
            _ = try await client(failing).titleDetails(media: .movie, providerID: "43", language: "de")
            Issue.record("The transport failure should be surfaced.")
        } catch {
            let sanitized = (error as? ArtworkOnlineError) == .network
            #expect(sanitized)
        }
        let failureExchanges = await failing.exchanges
        #expect(failureExchanges.map(\.route) == [route])

        let responding = DetailTransport([route: .json(["id": 43, "title": OnlineFixtures.key])])
        let client = client(responding)
        await #expect(throws: ArtworkOnlineError.badResponse) {
            _ = try await client.titleDetails(media: .movie, providerID: "43", language: "de")
        }
        let safe = client.detailCacheDataIsSafe(Data("A film overview".utf8))
        let unsafe = client.detailCacheDataIsSafe(Data(OnlineFixtures.key.utf8))
        #expect(safe && !unsafe)
    }

    @Test func decodedImagePathsAndProviderIDValidationPreserveURLInvariants() throws {
        let defaultSeed = UInt64(419)
        let seed = ProcessInfo.processInfo.environment["FLAYER_TMDB_DETAIL_TEST_SEED"].flatMap(UInt64.init) ?? defaultSeed
        var state = seed
        for _ in 0..<128 {
            state = state &* 2_862_933_555_777_941_757 &+ 3_037_000_493
            let id = String(state % 10_000_000 + 1)
            #expect(TMDBClient.validDetailProviderID(id), "seed \(seed) id \(id)")
            #expect(!TMDBClient.validDetailProviderID(id + "/0"), "seed \(seed) id \(id)")
            let path = "/image-\(id).jpg"
            let image = try #require(TMDBDetailImage(kind: .still, path: path))
            let decoded = try JSONDecoder().decode(TMDBDetailImage.self, from: JSONEncoder().encode(image))
            #expect(decoded.url?.host == ArtworkService.tmdb.imageHost && decoded.url?.path == "/t/p/w300" + path,
                    "seed \(seed) path \(path)")
        }
        let decoded = try JSONDecoder().decode(TMDBDetailImage.self, from: Data(#"{"kind":"still","path":"/x.jpg?query=y"}"#.utf8))
        #expect(decoded.url == nil)
    }

    @Test func movieCollectionReferenceAndCollectionDetailsSendOnlyNumericIDsAndFallBackToEnglishName() async throws {
        let transport = DetailTransport([
            .init("/3/movie/701", "zh-CN"): .json([
                "id": 701,
                "title": "雾港的回声",
                "release_date": "1995-05-12",
                "belongs_to_collection": ["id": 9001, "name": "雾港的回声三部曲"]
            ]),
            .init("/3/collection/9001", "zh-CN"): .json([
                "id": 9001,
                "name": "",
                "parts": [
                    ["id": 701, "title": "雾港的回声", "release_date": "1995-05-12"],
                    ["id": 702, "title": "灯塔的约定", "release_date": "2004-06-18"]
                ]
            ]),
            .init("/3/collection/9001", "en-US"): .json([
                "id": 9001,
                "name": "Harbor Echo Trilogy",
                "parts": [
                    ["id": 701, "title": "Harbor Echo", "release_date": "1995-05-12"],
                    ["id": 702, "title": "Lantern Pier", "release_date": "2004-06-18"]
                ]
            ])
        ])
        let c = client(transport)
        let ref = try #require(try await c.movieCollectionReference(movieID: "701", language: "zh-Hans"))
        #expect(ref.movieID == "701")
        #expect(ref.collectionID == "9001")
        #expect(ref.collectionName == "雾港的回声三部曲")
        #expect(ref.releaseDate == "1995-05-12")

        let details = try #require(try await c.collectionDetails(collectionID: "9001", language: "zh-Hans"))
        #expect(details.id == "9001")
        #expect(details.name == "Harbor Echo Trilogy")
        #expect(details.parts.map(\.id) == ["701", "702"])
        #expect(details.parts.map(\.releaseDate) == ["1995-05-12", "2004-06-18"])

        await #expect(throws: ArtworkOnlineError.badResponse) {
            _ = try await c.movieCollectionReference(movieID: "701/Harbor.mkv", language: "zh-Hans")
        }
        await #expect(throws: ArtworkOnlineError.badResponse) {
            _ = try await c.collectionDetails(collectionID: "../9001", language: "zh-Hans")
        }

        let exchanges = await transport.exchanges
        #expect(exchanges.map(\.route) == [
            .init("/3/movie/701", "zh-CN"),
            .init("/3/collection/9001", "zh-CN"),
            .init("/3/collection/9001", "en-US")
        ])
        let onlyExpectedAPIData = exchanges.allSatisfy { $0.onlyExpectedAPIData }
        #expect(onlyExpectedAPIData)
    }

    private func client(_ transport: DetailTransport) -> TMDBClient {
        let clock = FakeArtworkClock()
        let service = OnlineArtworkService.fake(transport: transport, clock: clock, keys: .fake(saved: OnlineFixtures.key))
        return service.tmdbClient()!
    }
}

private actor DetailTransport: ArtworkTransport {
    struct Route: Hashable, Sendable {
        let path: String
        let language: String?

        init(_ path: String, _ language: String?) {
            self.path = path
            self.language = language
        }
    }

    struct Exchange: Sendable {
        let route: Route
        let onlyExpectedAPIData: Bool
        let onlyExpectedImageData: Bool
    }

    private let responses: [Route: ArtworkHTTPResponse]
    private let failingRoute: Route?
    private(set) var exchanges: [Exchange] = []

    init(_ responses: [Route: ArtworkHTTPResponse], failingRoute: Route? = nil) {
        self.responses = responses
        self.failingRoute = failingRoute
    }

    func send(_ request: ArtworkHTTPRequest) async throws -> ArtworkHTTPResponse {
        let components = URLComponents(url: request.url, resolvingAgainstBaseURL: false)
        let query = components?.queryItems ?? []
        let route = Route(request.url.path, query.first { $0.name == "language" }?.value)
        let clean = request.method == "GET" && request.body == nil && components?.scheme == "https" && components?.fragment == nil
            && request.headers.keys.allSatisfy { $0 == "Accept" || $0 == "User-Agent" }
        let queryNames = query.map(\.name).sorted()
        let allowedQuery = queryNames == ["api_key", "language"]
            || (queryNames == ["api_key", "append_to_response", "language"]
                && query.first { $0.name == "append_to_response" }?.value == "credits")
        let onlyExpectedAPIData = clean && !request.isImage && !request.followsRedirects && components?.host == ArtworkService.tmdb.apiHost
            && allowedQuery && query.first { $0.name == "api_key" }?.value == OnlineFixtures.key
        let onlyExpectedImageData = clean && request.isImage && components?.host == ArtworkService.tmdb.imageHost && query.isEmpty
        exchanges.append(Exchange(route: route, onlyExpectedAPIData: onlyExpectedAPIData, onlyExpectedImageData: onlyExpectedImageData))
        if route == failingRoute {
            throw URLError(.cannotConnectToHost, userInfo: [NSURLErrorFailingURLErrorKey: request.url])
        }
        return responses[route] ?? ArtworkHTTPResponse(status: 404)
    }
}

private extension ArtworkHTTPResponse {
    static func json(_ object: [String: Any]) -> Self {
        Self(status: 200, body: FakeArtworkTransport.json(object))
    }
}
