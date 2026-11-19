import Foundation
import Testing
@testable import Flayer

private let agent = "Flayer/\(AppInfo.version) (+https://github.com/007xf/Flayer)"

private func queue(_ transport: FakeArtworkTransport, _ clock: FakeArtworkClock = FakeArtworkClock()) -> ArtworkRequestQueue {
    ArtworkRequestQueue(transport: transport, clock: clock)
}

private func tmdbClient(_ transport: FakeArtworkTransport, clock: FakeArtworkClock = FakeArtworkClock(), key: String = OnlineFixtures.key) -> TMDBClient {
    TMDBClient(key: ResolvedMetadataKey(secret: MetadataSecret(key), origin: .saved), queue: queue(transport, clock), clock: clock, userAgent: agent)
}

@Suite("Online artwork: confidence rule")
struct OnlineArtworkMatchingTests {
    @Test func theThresholdIsStated() {
        #expect(ArtworkTitleMatcher.threshold == 0.85)
        // One wrong character is tolerated from seven characters on, not below.
        #expect(ArtworkTitleMatcher.similarity("abcdefg", "abcdefh") >= ArtworkTitleMatcher.threshold)
        #expect(ArtworkTitleMatcher.similarity("abcdef", "abcdeg") < ArtworkTitleMatcher.threshold)
    }

    @Test(arguments: [
        ("Quiet Salt", "Quiet Salt"), ("quiet salt", "QUIET  SALT!"), ("Amélie Rosen", "Amelie Rosen"), ("The Last Harbour", "Last Harbour"),
        ("Lanterns of Harrow Bay", "Lantern of Harrow Bay"), ("Quiet Salt", "Quiet Salt (2020)"), ("Ｑuiet Ｓalt", "Quiet Salt"),
        ("夜航列车的最后一站", "夜航列车的最后一站"), ("夜航列车的最后一站", "夜航列车的最后一战"), ("夜航　列车", "夜航列车"),
        ("ガンマ要塞", "ガンマ要塞"),
    ])
    func exactAndCloseTitlesAreAccepted(query: String, name: String) {
        #expect(ArtworkTitleMatcher.similarity(query, name) >= ArtworkTitleMatcher.threshold, "\(query) / \(name)")
    }

    @Test(arguments: [
        ("Alien", "Aliens"), ("Ember", "Embers"), ("Cars", "Cars 2"), ("Toy Harbour 2", "Toy Harbour 3"), ("Quiet Salt", "Quiet Salt Returns"),
        ("Quiet Salt", "Loud Pepper"), ("春日", "春天"), ("灯塔", "灯塔2"), ("夜航列车", "夜航列车 最终季"), ("ガンマ要塞", "カンマ要塞"), ("", "Quiet Salt"),
    ])
    func nearMissesAreRejected(query: String, name: String) {
        #expect(ArtworkTitleMatcher.similarity(query, name) < ArtworkTitleMatcher.threshold, "\(query) / \(name)")
    }

    @Test func anyNameOfACandidateCounts() {
        let query = ArtworkQuery(title: "天空要塞", year: 2018, kind: .anime)
        let candidate = ArtworkCandidate(providerID: "1", names: ["Sora no Toride", "天空要塞"], year: 2018, imageText: "x", kindMatches: true)
        #expect(ArtworkTitleMatcher.best(for: query, among: [candidate])?.similarity == 1)
        let romaji = ArtworkQuery(title: "Sora no Toride", year: nil, kind: .anime)
        #expect(ArtworkTitleMatcher.best(for: romaji, among: [candidate])?.similarity == 1)
    }

    @Test func theYearMustBeWithinOneWhenBothSidesHaveOne() {
        func accepted(_ queryYear: Int?, _ candidateYear: Int?) -> Bool {
            ArtworkTitleMatcher.best(for: ArtworkQuery(title: "Quiet Salt", year: queryYear, kind: .film),
                                     among: [ArtworkCandidate(providerID: "1", names: ["Quiet Salt"], year: candidateYear, imageText: "x", kindMatches: true)]) != nil
        }
        #expect(accepted(2020, 2020) && accepted(2020, 2021) && accepted(2020, 2019) && accepted(nil, 1999) && accepted(2020, nil))
        #expect(!accepted(2020, 2022) && !accepted(2020, 2018))
    }

    @Test func kindDisagreementRejectsTheCandidateAndTheBestAcceptedOneWins() {
        let query = ArtworkQuery(title: "Quiet Salt", year: 2020, kind: .film)
        let wrongKind = ArtworkCandidate(providerID: "1", names: ["Quiet Salt"], year: 2020, imageText: "x", kindMatches: false)
        let lowerScore = ArtworkCandidate(providerID: "2", names: ["Quiet Salts Of Old"], year: 2020, imageText: "x", kindMatches: true)
        let exact = ArtworkCandidate(providerID: "3", names: ["Quiet Salt"], year: 2019, imageText: "x", kindMatches: true)
        let exactSameYear = ArtworkCandidate(providerID: "4", names: ["Quiet Salt"], year: 2020, imageText: "x", kindMatches: true)
        #expect(ArtworkTitleMatcher.best(for: query, among: [wrongKind]) == nil)
        #expect(ArtworkTitleMatcher.best(for: query, among: [wrongKind, lowerScore, exact])?.candidate.providerID == "3")
        #expect(ArtworkTitleMatcher.best(for: query, among: [exact, exactSameYear])?.candidate.providerID == "4", "an exact year breaks a tie")
    }
}

@Suite("Online artwork: network rules")
struct OnlineArtworkNetworkRuleTests {
    @Test func theHostsAreExactlyTheOnesOfTheBrief() {
        #expect(ArtworkService.allCases.map(\.apiHost) == ["api.bgm.tv", "api.tvmaze.com", "api.themoviedb.org"])
        #expect(ArtworkService.allCases.map(\.imageHost) == ["lain.bgm.tv", "static.tvmaze.com", "image.tmdb.org"])
    }

    @Test func onlyTheExactHostOverHTTPSIsPermitted() {
        func ok(_ text: String, _ service: ArtworkService, image: Bool = false) -> Bool { ArtworkNetworkPolicy.permits(URL(string: text)!, service: service, isImage: image) }
        #expect(ok("https://api.bgm.tv/v0/search/subjects", .bangumi))
        #expect(ok("https://API.BGM.TV/x", .bangumi))
        #expect(ok("https://lain.bgm.tv/a.jpg", .bangumi, image: true))
        #expect(!ok("http://api.bgm.tv/x", .bangumi), "plain HTTP")
        #expect(!ok("https://evil.api.bgm.tv/x", .bangumi), "a sub-domain is not the host")
        #expect(!ok("https://api.bgm.tv.example.com/x", .bangumi), "a suffix trick")
        #expect(!ok("https://notapi.bgm.tv/x", .bangumi))
        #expect(!ok("https://api.bgm.tv:8443/x", .bangumi), "another port")
        #expect(!ok("https://" + "user:secret" + "@" + "api.bgm.tv/x", .bangumi), "credentials in the address")
        #expect(!ok("https://api.tvmaze.com/x", .bangumi), "another service's host")
        #expect(!ok("https://lain.bgm.tv/a.jpg", .bangumi), "an image host is not an API host")
        #expect(!ok("https://api.bgm.tv/a.jpg", .bangumi, image: true), "an API host is not an image host")
        #expect(!ok("ftp://api.bgm.tv/x", .bangumi) && !ok("file:///etc/passwd", .bangumi))
    }

    @Test func anHTTPImageAddressIsUpgradedAndAnythingElseIsRefused() {
        #expect(ArtworkNetworkPolicy.imageURL(from: "http://lain.bgm.tv/pic/cover/l/a.jpg", service: .bangumi)?.absoluteString == "https://lain.bgm.tv/pic/cover/l/a.jpg")
        #expect(ArtworkNetworkPolicy.imageURL(from: "//lain.bgm.tv/pic/a.jpg", service: .bangumi)?.absoluteString == "https://lain.bgm.tv/pic/a.jpg")
        #expect(ArtworkNetworkPolicy.imageURL(from: "https://lain.bgm.tv/a.jpg", service: .bangumi) != nil)
        #expect(ArtworkNetworkPolicy.imageURL(from: "http://static.tvmaze.com/a.jpg", service: .bangumi) == nil, "another service's image host")
        #expect(ArtworkNetworkPolicy.imageURL(from: "http://evil.example/a.jpg", service: .bangumi) == nil)
        #expect(ArtworkNetworkPolicy.imageURL(from: "https://lain.bgm.tv.evil.example/a.jpg", service: .bangumi) == nil)
        #expect(ArtworkNetworkPolicy.imageURL(from: "javascript:alert(1)", service: .bangumi) == nil && ArtworkNetworkPolicy.imageURL(from: "", service: .bangumi) == nil)
    }

    @Test func redirectsStayInsideTheHostsOfTheServiceOverHTTPS() {
        let policy = BoundedHTTPTransfer.RedirectPolicy.httpsHosts(ArtworkNetworkPolicy.hosts(of: .tmdb), maximum: ArtworkNetworkPolicy.maximumRedirects)
        let original = URL(string: "https://api.themoviedb.org/3/search/movie")
        func follows(_ text: String, count: Int = 0) -> Bool { BoundedHTTPTransfer.allows(policy, from: original, to: URL(string: text), count: count) }
        #expect(follows("https://api.themoviedb.org/3/other") && follows("https://image.tmdb.org/t/p/w500/a.jpg"))
        #expect(!follows("https://evil.example/x"), "another host")
        #expect(!follows("http://api.themoviedb.org/x"), "downgrade to HTTP")
        #expect(!follows("https://api.tvmaze.com/x"), "another service of the allow-list")
        #expect(!follows("https://api.themoviedb.org/x", count: ArtworkNetworkPolicy.maximumRedirects), "too many hops")
    }

    @Test func theRealTransportRefusesAnAddressOutsideTheListWithoutSendingAnything() async {
        let transport = BoundedArtworkTransport()
        for text in ["http://api.bgm.tv/x", "https://example.com/x", "https://api.bgm.tv" + "@" + "example.com/x", "https://api.tvmaze.com/search/shows?q=a"] {
            let request = ArtworkHTTPRequest(service: .bangumi, url: URL(string: text)!)
            await #expect(throws: ArtworkOnlineError.hostNotAllowed) { _ = try await transport.send(request) }
        }
    }

    @Test func theCapsAreStated() {
        #expect(ArtworkNetworkPolicy.jsonByteLimit == 2 * 1024 * 1024 && ArtworkNetworkPolicy.imageByteLimit == 8 * 1024 * 1024)
        #expect(ArtworkNetworkPolicy.byteLimit(isImage: true) == ArtworkImageNormalizer.maximumInputBytes)
        #expect(ArtworkNetworkPolicy.maximumRedirects == 2)
    }

    @Test func anOversizedOrBrokenAnswerIsNotUsed() async throws {
        let transport = FakeArtworkTransport()
        let client = BangumiClient(queue: queue(transport), userAgent: agent)
        transport.update { $0.bangumi = [OnlineFixtures.bangumiRow(id: 1, name: String(repeating: "x", count: 3_000_000))] }
        await #expect(throws: ArtworkOnlineError.badResponse) { _ = try await client.match(for: ArtworkQuery(title: "Quiet Salt", kind: .anime)) }
        #expect(ArtworkJSON.root(Data("not json".utf8)) == nil && ArtworkJSON.root(Data()) == nil)
        // Rows of the wrong shape are skipped, not trusted.
        transport.update { $0.bangumi = [["id": "x"], ["id": 3, "name": 5], ["id": 4, "name": "Quiet Salt", "images": "none"]] }
        let skipped = try await client.match(for: ArtworkQuery(title: "Quiet Salt", kind: .anime))
        #expect(skipped == nil)
    }
}

@Suite("Online artwork: the three clients")
struct OnlineArtworkClientTests {
    @Test func bangumiBuildsOnePOSTSearchAndPrefersTheChineseName() async throws {
        let transport = FakeArtworkTransport()
        transport.update {
            $0.bangumi = [OnlineFixtures.bangumiRow(id: 7, name: "Sora no Toride", nameCN: "天空要塞", date: "2018-04-02", image: "http://lain.bgm.tv/pic/cover/l/aa/bb/7.jpg"),
                          OnlineFixtures.bangumiRow(id: 8, name: "Sora no Toride", nameCN: "天空要塞", date: "2018-04-02", image: "https://lain.bgm.tv/pic/cover/l/aa/bb/8.jpg", nsfw: true)]
        }
        let client = BangumiClient(queue: queue(transport), userAgent: agent)
        let match = try #require(try await client.match(for: ArtworkQuery(title: "天空要塞", year: 2018, kind: .anime)))
        #expect(match.provider == "bangumi" && match.providerID == "7" && match.title == "天空要塞" && match.year == 2018)
        #expect(match.imageURL.absoluteString == "https://lain.bgm.tv/pic/cover/l/aa/bb/7.jpg", "an http address is upgraded; the adult entry is never used")
        let request = try #require(transport.requests.first)
        #expect(transport.count == 1 && request.method == "POST" && request.service == .bangumi && !request.isImage)
        let parts = try #require(URLComponents(url: request.url, resolvingAgainstBaseURL: false))
        #expect(parts.scheme == "https" && parts.host == "api.bgm.tv" && parts.path == "/v0/search/subjects")
        #expect(parts.queryItems == [URLQueryItem(name: "limit", value: "10")])
        #expect(request.headers["User-Agent"] == agent && request.headers["Content-Type"] == "application/json")
        let bodyData = try #require(request.body)
        let body = try #require(try JSONSerialization.jsonObject(with: bodyData) as? [String: Any])
        #expect(Set(body.keys) == ["keyword", "filter"] && body["keyword"] as? String == "天空要塞")
        let filter = try #require(body["filter"] as? [String: Any])
        #expect(filter["type"] as? [Int] == [2] && filter["nsfw"] as? Bool == false, "anime first, adult entries excluded")
    }

    @Test func bangumiKindsChooseTheSubjectTypes() {
        #expect(BangumiClient.subjectTypes(for: .anime) == [2] && BangumiClient.subjectTypes(for: .series) == [6, 2])
        #expect(BangumiClient.subjectTypes(for: .film) == [6, 2] && BangumiClient.subjectTypes(for: .unknown) == [2, 6])
        #expect(BangumiClient.kindMatches(.anime, type: 6, platform: nil) == false && BangumiClient.kindMatches(.anime, type: 2, platform: "TV"))
        #expect(BangumiClient.kindMatches(.film, type: 2, platform: "TV") == false && BangumiClient.kindMatches(.film, type: 2, platform: "剧场版"))  // l10n-ignore
        #expect(BangumiClient.kindMatches(.film, type: 6, platform: nil) && BangumiClient.kindMatches(.series, type: 6, platform: nil))
    }

    @Test func bangumiSkipsAnEntryWithoutAPictureOrOnAnotherHost() async throws {
        let transport = FakeArtworkTransport()
        transport.update {
            $0.bangumi = [OnlineFixtures.bangumiRow(id: 1, name: "Quiet Salt Chronicle", image: nil),
                          OnlineFixtures.bangumiRow(id: 2, name: "Quiet Salt Chronicle", image: "http://evil.example/p.jpg"),
                          OnlineFixtures.bangumiRow(id: 3, name: "Quiet Salt Chronicle", image: "http://lain.bgm.tv.evil.example/p.jpg")]
        }
        let client = BangumiClient(queue: queue(transport), userAgent: agent)
        #expect(try await client.match(for: ArtworkQuery(title: "Quiet Salt Chronicle", kind: .anime)) == nil)
        #expect(try await client.poster(for: ArtworkQuery(title: "Quiet Salt Chronicle", kind: .anime)) == nil)
        #expect(transport.requests.allSatisfy { $0.url.scheme == "https" && ArtworkNetworkPolicy.permits($0.url, service: .bangumi, isImage: $0.isImage) })
        #expect(transport.requests.allSatisfy { !$0.isImage }, "no picture was requested")
    }

    @Test func tvmazeBuildsOneGETSearchWithOnlyTheTitleAndNeverAsksForAFilm() async throws {
        let transport = FakeArtworkTransport()
        transport.update { $0.tvmaze = [OnlineFixtures.tvmazeRow(id: 31, name: "Harbour & Co.", premiered: "2015-09-01")] }
        let client = TVmazeClient(queue: queue(transport), userAgent: agent)
        let match = try #require(try await client.match(for: ArtworkQuery(title: "Harbour & Co.", year: 2015, kind: .series)))
        #expect(match.providerID == "31" && match.title == "Harbour & Co." && match.year == 2015)
        #expect(match.imageURL.host == "static.tvmaze.com")
        let request = try #require(transport.requests.first)
        #expect(request.method == "GET" && request.body == nil && request.headers["User-Agent"] == agent)
        let parts = try #require(URLComponents(url: request.url, resolvingAgainstBaseURL: false))
        #expect(parts.host == "api.tvmaze.com" && parts.path == "/search/shows" && parts.queryItems == [URLQueryItem(name: "q", value: "Harbour & Co.")])
        #expect(request.url.absoluteString.hasSuffix("q=Harbour%20%26%20Co."), "an ampersand in a title cannot split the query: \(request.url)")
        #expect(try await client.match(for: ArtworkQuery(title: "Harbour & Co.", kind: .film)) == nil)
        #expect(transport.count == 1)
    }

    @Test func tmdbBuildsTheMovieSearchWithLanguageAdultFlagAndKeyButNoYear() async throws {
        let transport = FakeArtworkTransport()
        transport.update { $0.tmdbMovies = [OnlineFixtures.tmdbMovie(id: 501, title: "静谧之盐", original: "Quiet Salt", date: "2020-06-05", poster: "/qs.jpg")] }
        let client = tmdbClient(transport)
        let match = try #require(try await client.match(for: ArtworkQuery(title: "Quiet Salt", year: 2020, kind: .film)))
        #expect(match.providerID == "501" && match.title == "静谧之盐" && match.year == 2020)
        #expect(match.imageURL.absoluteString == "https://image.tmdb.org/t/p/w500/qs.jpg")
        let search = try #require(transport.requests.first)
        let parts = try #require(URLComponents(url: search.url, resolvingAgainstBaseURL: false))
        #expect(parts.scheme == "https" && parts.host == "api.themoviedb.org" && parts.path == "/3/search/movie")
        #expect(parts.queryItems == [URLQueryItem(name: "query", value: "Quiet Salt"), URLQueryItem(name: "language", value: "zh-CN"),
                                     URLQueryItem(name: "include_adult", value: "false"), URLQueryItem(name: "api_key", value: OnlineFixtures.key)])
        #expect(search.method == "GET" && search.headers["User-Agent"] == agent)
        #expect(transport.requests.map(\.url.path) == ["/3/search/movie", "/3/configuration"])
    }

    @Test func tmdbSearchesTVForSeriesAndBothForAnimeAndUnknown() async throws {
        let transport = FakeArtworkTransport()
        transport.update { $0.tmdbShows = [OnlineFixtures.tmdbShow(id: 9, name: "Harbour Lights", date: "2018-01-10", poster: "/hl.jpg")] }
        let client = tmdbClient(transport)
        let series = try #require(try await client.match(for: ArtworkQuery(title: "Harbour Lights", year: 2018, kind: .series)))
        #expect(series.providerID == "9")
        let search = try #require(transport.requests.first)
        let parts = try #require(URLComponents(url: search.url, resolvingAgainstBaseURL: false))
        #expect(parts.path == "/3/search/tv" && parts.queryItems?.contains { $0.name.contains("year") } == false, "the year is applied locally, never sent as a filter")
        // Unknown kind: TV first, then movies when TV finds nothing.
        let other = FakeArtworkTransport()
        other.update { $0.tmdbMovies = [OnlineFixtures.tmdbMovie(id: 4, title: "Paper Moons", date: "2011-02-02", poster: "/pm.jpg")] }
        let found = try #require(try await tmdbClient(other).match(for: ArtworkQuery(title: "Paper Moons", kind: .unknown)))
        #expect(found.providerID == "4" && other.requests.map(\.url.path).prefix(2) == ["/3/search/tv", "/3/search/movie"])
        let items = other.requests.first.flatMap { URLComponents(url: $0.url, resolvingAgainstBaseURL: false)?.queryItems } ?? []
        #expect(!items.contains { $0.name.contains("year") })
    }

    @Test func tmdbNeverUsesAnAdultEntryOrOneWithoutAPoster() async throws {
        let transport = FakeArtworkTransport()
        transport.update {
            $0.tmdbMovies = [OnlineFixtures.tmdbMovie(id: 1, title: "Quiet Salt", date: "2020-01-01", poster: "/a.jpg", adult: true),
                             OnlineFixtures.tmdbMovie(id: 2, title: "Quiet Salt", date: "2020-01-01", poster: nil),
                             OnlineFixtures.tmdbMovie(id: 3, title: "Quiet Salt", date: "2020-01-01", poster: "/../../etc/passwd")]
        }
        #expect(try await tmdbClient(transport).match(for: ArtworkQuery(title: "Quiet Salt", year: 2020, kind: .film)) == nil)
        #expect(TMDBClient.validPosterPath("/ab-C_1.jpg") && !TMDBClient.validPosterPath("ab.jpg") && !TMDBClient.validPosterPath("/a?b=1") && !TMDBClient.validPosterPath("/a//../b"))
    }

    @Test func tmdbTakesTheNearestPosterSizeTheConfigurationLists() async throws {
        #expect(TMDBClient.nearestPosterSize(["w92", "w154", "w185", "w342", "w500", "w780", "original"]) == "w500")
        #expect(TMDBClient.nearestPosterSize(["w154", "w342", "w780", "original"]) == "w342")
        #expect(TMDBClient.nearestPosterSize(["original"]) == "w500", "nothing to choose from: the default")
        let transport = FakeArtworkTransport()
        transport.update { $0.tmdbMovies = [OnlineFixtures.tmdbMovie(id: 1, title: "Quiet Salt", date: "2020-01-01", poster: "/qs.jpg")]; $0.tmdbPosterSizes = ["w185", "w780"] }
        let match = try #require(try await tmdbClient(transport).match(for: ArtworkQuery(title: "Quiet Salt", year: 2020, kind: .film)))
        #expect(match.imageURL.absoluteString == "https://image.tmdb.org/t/p/w185/qs.jpg" || match.imageURL.absoluteString == "https://image.tmdb.org/t/p/w780/qs.jpg")
        // A configuration that cannot be read gives the defaults, once.
        let broken = FakeArtworkTransport()
        broken.update { $0.tmdbMovies = [OnlineFixtures.tmdbMovie(id: 1, title: "Quiet Salt", date: "2020-01-01", poster: "/qs.jpg")]; $0.tmdbPosterSizes = nil }
        let client = tmdbClient(broken)
        #expect(try await client.match(for: ArtworkQuery(title: "Quiet Salt", year: 2020, kind: .film))?.imageURL.absoluteString == "https://image.tmdb.org/t/p/w500/qs.jpg")
        _ = try await client.match(for: ArtworkQuery(title: "Quiet Salt", year: 2020, kind: .film))
        #expect(broken.requests.filter { $0.url.path == "/3/configuration" }.count == 1)
    }

    @Test func aPosterIsDownloadedFromTheImageHostAndExpiresInSixMonths() async throws {
        let clock = FakeArtworkClock()
        let transport = FakeArtworkTransport()
        transport.update {
            $0.bangumi = [OnlineFixtures.bangumiRow(id: 7, name: "Sora no Toride", nameCN: "天空要塞", date: "2018-04-02")]
            $0.tvmaze = [OnlineFixtures.tvmazeRow(id: 31, name: "Harbour Lights", premiered: "2015-09-01")]
            $0.tmdbMovies = [OnlineFixtures.tmdbMovie(id: 501, title: "Quiet Salt", date: "2020-06-05", poster: "/qs.jpg")]
        }
        let shared = queue(transport, clock)
        let clients: [(any ArtworkProvider, ArtworkQuery)] = [
            (BangumiClient(queue: shared, clock: clock, userAgent: agent), ArtworkQuery(title: "天空要塞", kind: .anime)),
            (TVmazeClient(queue: shared, clock: clock, userAgent: agent), ArtworkQuery(title: "Harbour Lights", kind: .series)),
            (TMDBClient(key: ResolvedMetadataKey(secret: MetadataSecret(OnlineFixtures.key), origin: .saved), queue: shared, clock: clock, userAgent: agent),
             ArtworkQuery(title: "Quiet Salt", year: 2020, kind: .film)),
        ]
        for (provider, query) in clients {
            let before = clock.now()
            let poster = try #require(try await provider.poster(for: query), "\(provider.identifier)")
            #expect(poster.provider == provider.identifier && !poster.data.isEmpty)
            let expires = try #require(poster.expiresAt)
            #expect(abs(expires.timeIntervalSince(before) - 180 * 86_400) < 10, "\(provider.identifier) expires after 180 days")
        }
        let images = transport.requests.filter(\.isImage)
        #expect(images.map(\.url.host) == ["lain.bgm.tv", "static.tvmaze.com", "image.tmdb.org"])
        #expect(images.allSatisfy { $0.url.scheme == "https" && $0.method == "GET" && $0.headers["User-Agent"] == agent })
        #expect(ArtworkExpiry.tmdb == 180 * ArtworkExpiry.day)
    }

    @Test func aPictureThatIsGoneMeansNoPosterFromThatService() async throws {
        let transport = FakeArtworkTransport()
        transport.update { $0.tvmaze = [OnlineFixtures.tvmazeRow(id: 31, name: "Harbour Lights")]; $0.imageStatus = 404 }
        #expect(try await TVmazeClient(queue: queue(transport), userAgent: agent).poster(for: ArtworkQuery(title: "Harbour Lights", kind: .series)) == nil)
        transport.update { $0.imageStatus = 500 }
        await #expect(throws: ArtworkOnlineError.http(500)) { _ = try await TVmazeClient(queue: queue(transport), userAgent: agent).poster(for: ArtworkQuery(title: "Harbour Lights", kind: .series)) }
    }
}

@Suite("Online artwork: request queue")
struct OnlineArtworkQueueTests {
    private func request(_ service: ArtworkService = .bangumi) -> ArtworkHTTPRequest {
        let path = [ArtworkService.bangumi: "/v0/search/subjects", .tvmaze: "/search/shows", .tmdb: "/3/search/movie"][service]!
        return ArtworkHTTPRequest(service: service, url: ArtworkURL.make(host: service.apiHost, path: path, query: [("a", "b")])!)
    }

    @Test func atMostTwoRequestsPerSecondPerService() async throws {
        let clock = FakeArtworkClock()
        let transport = FakeArtworkTransport()
        let stamps = TimeBox()
        transport.onSend = { _ in stamps.add(clock.now()) }
        let queue = ArtworkRequestQueue(transport: transport, clock: clock)
        let start = clock.now()
        for _ in 0..<5 { _ = try await queue.send(request()) }
        let offsets = stamps.values.map { $0.timeIntervalSince(start) }
        #expect(offsets == [0, 0.5, 1.0, 1.5, 2.0], "\(offsets)")
        let counted = await queue.requestCounts[.bangumi]
        #expect(counted == 5)
        // Another service has its own budget: its first request does not wait.
        let before = clock.sleeps.count
        _ = try await queue.send(request(.tvmaze))
        #expect(clock.sleeps.count == before)
    }

    @Test func concurrentRequestsAreSpacedToo() async throws {
        let clock = FakeArtworkClock()
        let transport = FakeArtworkTransport()
        let queue = ArtworkRequestQueue(transport: transport, clock: clock)
        let start = clock.now()
        try await withThrowingTaskGroup(of: Void.self) { group in
            for _ in 0..<6 { group.addTask { _ = try await queue.send(self.request()) } }
            try await group.waitForAll()
        }
        // The first request goes at once; the others are given slots half a second apart, whatever order they arrive in.
        let slots = clock.sleeps.map { $0.timeIntervalSince(start) }.sorted()
        #expect(slots.count == 5 && transport.count == 6)
        for (index, slot) in slots.enumerated() { #expect(abs(slot - 0.5 * Double(index + 1)) < 1e-6, "\(slots)") }
    }

    @Test func fewRequestsAreInFlightOverall() async throws {
        let transport = FakeArtworkTransport()
        let running = ConcurrencyGauge()
        transport.onSend = { _ in running.begin(); try? await Task.sleep(nanoseconds: 40_000_000); running.end() }
        let queue = ArtworkRequestQueue(transport: transport, clock: FakeArtworkClock())
        try await withThrowingTaskGroup(of: Void.self) { group in
            for index in 0..<9 { group.addTask { _ = try await queue.send(self.request(ArtworkService.allCases[index % 3])) } }
            try await group.waitForAll()
        }
        let total = await queue.totalRequests
        #expect(running.maximum <= ArtworkRequestQueue.maximumInFlight && running.maximum >= 2, "max \(running.maximum)")
        #expect(total == 9 && ArtworkRequestQueue.maximumInFlight == 3)
    }

    @Test func a429BacksTheServiceOffForRetryAfterAndIsNotAnAnswer() async throws {
        let clock = FakeArtworkClock()
        let transport = FakeArtworkTransport()
        transport.update { $0.statuses[.tvmaze] = 429; $0.retryAfter[.tvmaze] = "120" }
        let queue = ArtworkRequestQueue(transport: transport, clock: clock)
        await #expect(throws: ArtworkOnlineError.rateLimited) { _ = try await queue.send(request(.tvmaze)) }
        let tvmazeBackedOff = await queue.isBackedOff(.tvmaze), bangumiBackedOff = await queue.isBackedOff(.bangumi)
        #expect(tvmazeBackedOff && !bangumiBackedOff)
        let sent = transport.count
        clock.advance(seconds: 60)
        await #expect(throws: ArtworkOnlineError.backedOff) { _ = try await queue.send(request(.tvmaze)) }
        #expect(transport.count == sent, "nothing is sent while backed off")
        _ = try await queue.send(request(.bangumi))   // another service is not affected
        clock.advance(seconds: 61)
        transport.update { $0.statuses[.tvmaze] = nil; $0.tvmaze = [] }
        _ = try await queue.send(request(.tvmaze))
        let stillBackedOff = await queue.isBackedOff(.tvmaze)
        #expect(!stillBackedOff)
    }

    @Test func aServiceUnavailableAnswerBacksOffAndTheRetryAfterIsCapped() async throws {
        #expect(ArtworkRequestQueue.pause(retryAfter: "5", streak: 0, now: Date()) == 5)
        #expect(ArtworkRequestQueue.pause(retryAfter: "99999", streak: 0, now: Date()) == ArtworkRequestQueue.maximumBackoff)
        #expect(ArtworkRequestQueue.pause(retryAfter: nil, streak: 0, now: Date()) == 30)
        #expect(ArtworkRequestQueue.pause(retryAfter: nil, streak: 1, now: Date()) == 60)
        #expect(ArtworkRequestQueue.pause(retryAfter: "garbage", streak: 9, now: Date()) == ArtworkRequestQueue.maximumBackoff)
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX"); formatter.timeZone = TimeZone(identifier: "GMT"); formatter.dateFormat = "EEE, dd MMM yyyy HH:mm:ss zzz"
        let inNinety = formatter.string(from: now.addingTimeInterval(90))
        #expect(abs(ArtworkRequestQueue.pause(retryAfter: inNinety, streak: 0, now: now) - 90) < 1.5, "an HTTP date works too")
        let clock = FakeArtworkClock()
        let transport = FakeArtworkTransport()
        transport.update { $0.statuses[.bangumi] = 503 }
        let queue = ArtworkRequestQueue(transport: transport, clock: clock)
        await #expect(throws: ArtworkOnlineError.rateLimited) { _ = try await queue.send(request()) }
        let backedOff = await queue.isBackedOff(.bangumi)
        clock.advance(seconds: 31)
        let free = !(await queue.isBackedOff(.bangumi))
        #expect(backedOff && free, "30 s without a Retry-After header")
    }

    @Test func otherStatusesAreErrorsWithoutAddresses() async throws {
        let transport = FakeArtworkTransport()
        transport.update { $0.statuses[.bangumi] = 500; $0.statuses[.tvmaze] = 401 }
        let queue = ArtworkRequestQueue(transport: transport, clock: FakeArtworkClock())
        await #expect(throws: ArtworkOnlineError.http(500)) { _ = try await queue.send(request()) }
        await #expect(throws: ArtworkOnlineError.unauthorized) { _ = try await queue.send(request(.tvmaze)) }
        let backedOff = await queue.isBackedOff(.bangumi)
        #expect(!backedOff, "a 500 is not a back-off")
    }

    @Test func nothingIsSentWhenTheSwitchIsOffOrTheAddressIsNotAllowed() async {
        let transport = FakeArtworkTransport()
        let on = FlagBox(true)
        let queue = ArtworkRequestQueue(transport: transport, clock: FakeArtworkClock(), isEnabled: { on.value })
        on.value = false
        await #expect(throws: ArtworkOnlineError.disabled) { _ = try await queue.send(self.request()) }
        on.value = true
        let bad = ArtworkHTTPRequest(service: .bangumi, url: URL(string: "https://example.com/x")!)
        await #expect(throws: ArtworkOnlineError.hostNotAllowed) { _ = try await queue.send(bad) }
        let total = await queue.totalRequests
        #expect(transport.count == 0 && total == 0)
    }

    @Test func theSwitchIsCheckedAgainAfterAWait() async throws {
        let transport = FakeArtworkTransport()
        let on = FlagBox(true)
        // The second request has to wait for its slot; the user turns the switch off while it waits.
        let queue = ArtworkRequestQueue(transport: transport, clock: SleepHook { on.value = false }, isEnabled: { on.value })
        _ = try await queue.send(request())
        await #expect(throws: ArtworkOnlineError.disabled) { _ = try await queue.send(self.request()) }
        #expect(transport.count == 1)
    }
}

// MARK: Small helpers

final class TimeBox: @unchecked Sendable {
    private let lock = NSLock()
    private var list: [Date] = []
    func add(_ date: Date) { lock.lock(); list.append(date); lock.unlock() }
    var values: [Date] { lock.lock(); defer { lock.unlock() }; return list }
}

final class ConcurrencyGauge: @unchecked Sendable {
    private let lock = NSLock()
    private var current = 0, peak = 0
    func begin() { lock.lock(); current += 1; peak = max(peak, current); lock.unlock() }
    func end() { lock.lock(); current -= 1; lock.unlock() }
    var maximum: Int { lock.lock(); defer { lock.unlock() }; return peak }
}

final class FlagBox: @unchecked Sendable {
    private let lock = NSLock()
    private var flag: Bool
    init(_ value: Bool) { flag = value }
    var value: Bool { get { lock.lock(); defer { lock.unlock() }; return flag } set { lock.lock(); flag = newValue; lock.unlock() } }
}

/// A clock whose `sleep` runs a hook (the user acts while a request waits).
struct SleepHook: ArtworkClock {
    let clock = FakeArtworkClock()
    let hook: @Sendable () -> Void
    init(_ hook: @escaping @Sendable () -> Void) { self.hook = hook }
    func now() -> Date { clock.now() }
    func sleep(until date: Date) async throws { hook(); try await clock.sleep(until: date) }
}
