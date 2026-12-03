import Foundation
import Testing
import os
@testable import Flayer

/// Stub `URLProtocol` so `DriveOnlineLookupTests` exercises real `URLSession` URL/header/body serialization
/// without ever touching a network socket.
private final class DriveLookupStubURLProtocol: URLProtocol, @unchecked Sendable {
    struct RecordedRequest: Sendable {
        let method: String
        let url: URL
        let headers: [String: String]
        let body: Data?
    }

    struct StubResponse: Sendable {
        let status: Int
        let body: Data
        let headers: [String: String]
        let error: Error?

        static func json(_ object: Any, status: Int = 200) -> StubResponse {
            let data = (try? JSONSerialization.data(withJSONObject: object)) ?? Data()
            return StubResponse(status: status, body: data, headers: ["Content-Type": "application/json"], error: nil)
        }

        static func image(_ data: Data, status: Int = 200) -> StubResponse {
            StubResponse(status: status, body: data, headers: ["Content-Type": "image/jpeg"], error: nil)
        }

        static func failing(_ error: Error) -> StubResponse {
            StubResponse(status: 0, body: Data(), headers: [:], error: error)
        }
    }

    private static let lock = NSLock()
    nonisolated(unsafe) private static var handler: (@Sendable (URLRequest) -> StubResponse)?
    nonisolated(unsafe) private static var log: [RecordedRequest] = []

    static func install(_ responder: @escaping @Sendable (URLRequest) -> StubResponse) {
        lock.withLock {
            log.removeAll()
            handler = responder
        }
    }

    static func reset() {
        lock.withLock {
            log.removeAll()
            handler = nil
        }
    }

    static var recordedRequests: [RecordedRequest] {
        lock.withLock { log }
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        let body: Data? = request.httpBody ?? request.httpBodyStream.map { stream in
            stream.open()
            defer { stream.close() }
            var collected = Data()
            let buffer = UnsafeMutablePointer<UInt8>.allocate(capacity: 4096)
            defer { buffer.deallocate() }
            while stream.hasBytesAvailable {
                let n = stream.read(buffer, maxLength: 4096)
                if n > 0 { collected.append(buffer, count: n) } else { break }
            }
            return collected
        }
        let captured = RecordedRequest(
            method: request.httpMethod ?? "GET",
            url: request.url ?? URL(string: "about:blank")!,
            headers: request.allHTTPHeaderFields ?? [:],
            body: body
        )
        let responder = Self.lock.withLock { () -> (@Sendable (URLRequest) -> StubResponse)? in
            Self.log.append(captured)
            return Self.handler
        }
        guard let responder else {
            client?.urlProtocol(self, didFailWithError: URLError(.notConnectedToInternet))
            return
        }
        let reply = responder(request)
        if let error = reply.error {
            client?.urlProtocol(self, didFailWithError: error)
            return
        }
        let http = HTTPURLResponse(url: captured.url, statusCode: reply.status, httpVersion: "HTTP/1.1",
                                   headerFields: reply.headers)!
        client?.urlProtocol(self, didReceive: http, cacheStoragePolicy: .notAllowed)
        if !reply.body.isEmpty {
            client?.urlProtocol(self, didLoad: reply.body)
        }
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}

private final class URLProtocolArtworkTransport: ArtworkTransport, @unchecked Sendable {
    private let session: URLSession

    init() {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [DriveLookupStubURLProtocol.self]
        self.session = URLSession(configuration: config)
    }

    func send(_ request: ArtworkHTTPRequest) async throws -> ArtworkHTTPResponse {
        var urlRequest = URLRequest(url: request.url)
        urlRequest.httpMethod = request.method
        urlRequest.httpBody = request.body
        for (k, v) in request.headers { urlRequest.setValue(v, forHTTPHeaderField: k) }
        let (data, response) = try await session.data(for: urlRequest)
        guard let http = response as? HTTPURLResponse else { throw ArtworkOnlineError.badResponse }
        return ArtworkHTTPResponse(status: http.statusCode, body: data,
                                   retryAfter: http.value(forHTTPHeaderField: "Retry-After"))
    }
}

@MainActor
@Suite("DriveLookup (B8)", .serialized)
struct DriveLookupTests {
    private func makeLookup(root: URL,
                            tmdbKey: String? = OnlineFixtures.key,
                            language: String = "en",
                            clock: FakeArtworkClock = FakeArtworkClock(),
                            policyProvider: (@Sendable () -> DrivePicturePolicy)? = nil) throws -> (LiveDriveOnlineLookup, MediaLibrary) {
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let library = MediaLibrary(databaseURL: root.appendingPathComponent("library.sqlite"))
        let transport = URLProtocolArtworkTransport()
        let online = OnlineArtworkService.fake(transport: transport, clock: clock, keys: .fake(saved: tmdbKey))
        let lookup = LiveDriveOnlineLookup(online: online, artworkStore: library.artworkStore,
                                           language: { language },
                                           clock: { clock.now() },
                                           policyProvider: policyProvider)
        return (lookup, library)
    }

    @Test func privacyOnlyCleanedTitleKindAndYearLeaveInRequests() async throws {
        let root = try ArtworkTestSupport.scratchFolder("drive-lookup-privacy")
        defer { try? FileManager.default.removeItem(at: root); DriveLookupStubURLProtocol.reset() }

        let stillJPEG = ArtworkTestSupport.jpeg(width: 300, height: 169, seed: 2)
        DriveLookupStubURLProtocol.install { req in
            switch req.url?.path {
            case "/3/configuration":
                return .json(["images": ["secure_base_url": "https://image.tmdb.org/t/p/",
                                         "poster_sizes": ["w342", "w500"]]])
            case "/3/search/tv":
                return .json(["page": 1, "results": [
                    OnlineFixtures.tmdbShow(id: 901, name: "Deep Sea", date: "2023-05-01", poster: "/ds.jpg")
                ]])
            case "/3/tv/901":
                return .json(["id": 901, "name": "Deep Sea", "original_language": "en",
                              "overview": "Beneath the shelf.", "poster_path": "/ds.jpg",
                              "backdrop_path": "/ds-wide.jpg"])
            case "/3/tv/901/credits":
                return .json(["cast": [], "crew": []])
            case "/3/tv/901/season/1":
                return .json(["season_number": 1, "name": "Season 1", "episodes": [
                    ["episode_number": 3, "name": "The Trench", "still_path": "/ep3.jpg"]
                ]])
            case "/t/p/w300/ep3.jpg":
                return .image(stillJPEG)
            default:
                return .json(["results": []])
            }
        }

        let (lookup, library) = try makeLookup(root: root)
        defer { library.close() }

        // Parse a noisy file path carrying host, user, release group, resolution and container.
        let noisyPath = "/Volumes/secret-nas.local/alice/[SubGroup] Deep Sea (2023) S01E03 1080p WEB-DL.mkv"
        let parsed = MediaTitleParser.parse(path: noisyPath)
        let query = try #require(DriveLookupQuery(parsed: parsed, kind: .series))
        #expect(query.title == "Deep Sea")
        #expect(query.year == 2023)

        let policy = DrivePicturePolicy(persistHistory: true, onlineMatching: true)
        let outcome = await lookup.lookup(query, policy: policy)
        guard case .matched(let match) = outcome else {
            Issue.record("Expected matched TMDB show, got \(outcome)")
            return
        }
        #expect(match.provider == "tmdb" && match.providerID == "901")
        #expect(match.hasEpisodeStills)
        #expect(match.overview == "Beneath the shelf.")
        #expect(match.backdrop == DriveArtworkRef(provider: "tmdb", id: "backdrop:/ds-wide.jpg"))

        let episodes = await lookup.seasonEpisodes(of: match, season: 1, policy: policy)
        #expect(episodes.count == 1)
        #expect(episodes[0].episode == 3 && episodes[0].title == "The Trench")
        let stillRef = try #require(episodes[0].still)
        let img = await lookup.imageData(stillRef, policy: policy)
        #expect(img != nil && !(img?.isEmpty ?? true))

        // Verify EVERY serialized HTTP request (URL, headers, body) leaks ZERO path/host/user/group/codec/extension.
        let recorded = DriveLookupStubURLProtocol.recordedRequests
        #expect(!recorded.isEmpty)
        for req in recorded {
            let urlText = req.url.absoluteString
            let bodyText = req.body.map { String(decoding: $0, as: UTF8.self) } ?? ""
            let headerText = req.headers.map { "\($0.key):\($0.value)" }.joined(separator: "\n")
            let combined = urlText + "\n" + bodyText + "\n" + headerText
            for forbidden in ["secret-nas", "alice", "SubGroup", "1080p", "WEB-DL", "S01E03", ".mkv", "Volumes"] {
                #expect(!combined.localizedCaseInsensitiveContains(forbidden),
                        "Outbound request leaked \(forbidden): \(urlText)")
            }
        }

        // pct:S10 positive assertions: exact query parameters on TMDB search, details, season, and image download.
        let searchReqs = recorded.filter { $0.url.path == "/3/search/tv" }
        #expect(searchReqs.count == 1)
        let searchItems = try #require(URLComponents(url: searchReqs[0].url, resolvingAgainstBaseURL: false)?.queryItems)
        #expect(searchItems.count == 4)
        #expect(Set(searchItems.map(\.name)) == Set(["query", "language", "include_adult", "api_key"]))
        let searchMap = Dictionary(uniqueKeysWithValues: searchItems.map { ($0.name, $0.value ?? "") })
        #expect(searchMap["query"] == "Deep Sea")
        #expect(searchMap["language"] == "zh-CN")
        #expect(searchMap["include_adult"] == "false")
        #expect(searchMap["year"] == nil && searchMap["first_air_date_year"] == nil)

        for detailPath in ["/3/tv/901", "/3/tv/901/credits", "/3/tv/901/season/1"] {
            let matchReq = try #require(recorded.first { $0.url.path == detailPath })
            let items = try #require(URLComponents(url: matchReq.url, resolvingAgainstBaseURL: false)?.queryItems)
            if detailPath == "/3/tv/901" {
                #expect(Set(items.map(\.name)) == Set(["language", "append_to_response", "api_key"]))
                #expect(items.first { $0.name == "append_to_response" }?.value == "credits")
            } else {
                #expect(items.count == 2)
                #expect(Set(items.map(\.name)) == Set(["language", "api_key"]))
            }
        }
        let imageReq = try #require(recorded.first { $0.url.path == "/t/p/w300/ep3.jpg" })
        #expect((URLComponents(url: imageReq.url, resolvingAgainstBaseURL: false)?.queryItems ?? []).isEmpty)

        // pct:S10 positive inspection of TVmaze and Bangumi requests with noisy file paths (no TMDB key).
        DriveLookupStubURLProtocol.install { req in
            switch req.url?.path {
            case "/search/shows":
                return .json([OnlineFixtures.tvmazeRow(id: 303, name: "Canal Drift", premiered: "2021-01-01")])
            case "/v0/search/subjects":
                return .json(["total": 1, "data": [
                    OnlineFixtures.bangumiRow(id: 808, name: "Nocturne Rail", date: "2022-04-01", type: 6)
                ]])
            default:
                return .json([:], status: 404)
            }
        }
        let (fallbackLookup, fallbackLib) = try makeLookup(root: root.appendingPathComponent("fallback", isDirectory: true),
                                                           tmdbKey: nil)
        defer { fallbackLib.close() }
        let noisyTVmaze = "/Volumes/private-smb.local/bob/[FansubGroup] Canal Drift (2021) S01E02 2160p HEVC.mkv"
        let parsedTVmaze = MediaTitleParser.parse(path: noisyTVmaze)
        let tvmazeQuery = try #require(DriveLookupQuery(parsed: parsedTVmaze, kind: .series))
        #expect(tvmazeQuery.title == "Canal Drift")
        guard case .matched(let tvmazeMatch) = await fallbackLookup.lookup(tvmazeQuery, policy: policy) else {
            Issue.record("Expected TVmaze fallback match")
            return
        }
        #expect(tvmazeMatch.provider == "tvmaze")
        #expect(tvmazeMatch.details == nil)

        let noisyBangumi = "/Volumes/private-smb.local/bob/[SubTeam] Nocturne Rail (2022) 1080p x265.mkv"
        let parsedBangumi = MediaTitleParser.parse(path: noisyBangumi)
        let bangumiQuery = try #require(DriveLookupQuery(parsed: parsedBangumi, kind: .film))
        #expect(bangumiQuery.title == "Nocturne Rail")
        guard case .matched(let bangumiMatch) = await fallbackLookup.lookup(bangumiQuery, policy: policy) else {
            Issue.record("Expected Bangumi fallback match")
            return
        }
        #expect(bangumiMatch.provider == "bangumi")
        #expect(bangumiMatch.details == nil)

        let fallbackRequests = DriveLookupStubURLProtocol.recordedRequests
        let tvmazeReq = try #require(fallbackRequests.first { $0.url.path == "/search/shows" })
        #expect(tvmazeReq.method == "GET")
        let tvmazeItems = try #require(URLComponents(url: tvmazeReq.url, resolvingAgainstBaseURL: false)?.queryItems)
        #expect(tvmazeItems.count == 1 && tvmazeItems[0].name == "q" && tvmazeItems[0].value == "Canal Drift")
        #expect(tvmazeReq.body == nil || tvmazeReq.body?.isEmpty == true)

        let bangumiReq = try #require(fallbackRequests.first { $0.url.path == "/v0/search/subjects" })
        #expect(bangumiReq.method == "POST")
        let bangumiItems = try #require(URLComponents(url: bangumiReq.url, resolvingAgainstBaseURL: false)?.queryItems)
        #expect(bangumiItems.count == 1 && bangumiItems[0].name == "limit" && bangumiItems[0].value == "10")
        let bangumiBody = try #require(bangumiReq.body)
        let bangumiJSON = try #require(try JSONSerialization.jsonObject(with: bangumiBody) as? [String: Any])
        #expect(Set(bangumiJSON.keys) == Set(["keyword", "filter"]))
        #expect(bangumiJSON["keyword"] as? String == "Nocturne Rail")
        let bangumiFilter = try #require(bangumiJSON["filter"] as? [String: Any])
        #expect(Set(bangumiFilter.keys) == Set(["type", "nsfw"]))
        #expect(bangumiFilter["nsfw"] as? Bool == false)
        #expect(bangumiFilter["type"] as? [Int] == [6, 2])

        for req in fallbackRequests {
            let text = req.url.absoluteString + "\n" + (req.body.map { String(decoding: $0, as: UTF8.self) } ?? "")
            for forbidden in ["private-smb", "bob", "FansubGroup", "SubTeam", "2160p", "1080p", "HEVC", "x265", "S01E02", ".mkv", "Volumes"] {
                #expect(!text.localizedCaseInsensitiveContains(forbidden), "Fallback request leaked \(forbidden)")
            }
        }
    }

    @Test func policyOffSendsZeroRequestsAndWritesNothingToDisk() async throws {
        let root = try ArtworkTestSupport.scratchFolder("drive-lookup-off")
        defer { try? FileManager.default.removeItem(at: root); DriveLookupStubURLProtocol.reset() }

        DriveLookupStubURLProtocol.install { _ in
            Issue.record("No HTTP request may be sent when policy.allowsOnlineLookup is false")
            return .json([:])
        }

        let (lookup, library) = try makeLookup(root: root)
        defer { library.close() }

        let query = try #require(DriveLookupQuery(parsed: MediaTitleParser.parse(name: "Deep Sea (2023)", isFolder: true), kind: .series))
        let fakeMatch = DriveLookupMatch(titleKey: "deep sea", provider: "tmdb", providerID: "901",
                                         title: "Deep Sea", year: 2023, hasEpisodeStills: true)
        let fakeRef = DriveArtworkRef(provider: "tmdb", id: "still:/ep1.jpg")

        for policy in [
            DrivePicturePolicy(persistHistory: false, onlineMatching: true),
            DrivePicturePolicy(persistHistory: true, onlineMatching: false),
            DrivePicturePolicy(persistHistory: false, onlineMatching: false),
        ] {
            #expect(await lookup.lookup(query, policy: policy) == .notAllowed)
            #expect(await lookup.seasonEpisodes(of: fakeMatch, season: 1, policy: policy).isEmpty)
            #expect(await lookup.imageData(fakeRef, policy: policy) == nil)
        }

        #expect(DriveLookupStubURLProtocol.recordedRequests.isEmpty)
        #expect(!FileManager.default.fileExists(atPath: library.artworkDirectories.titleDetails.path))
    }

    @Test func tmdbSeasonStillsAreFetchedOncePerFolderEvenUnderConcurrency() async throws {
        let root = try ArtworkTestSupport.scratchFolder("drive-lookup-season-once")
        defer { try? FileManager.default.removeItem(at: root); DriveLookupStubURLProtocol.reset() }

        DriveLookupStubURLProtocol.install { req in
            switch req.url?.path {
            case "/3/tv/77/season/2":
                return .json(["season_number": 2, "name": "Season 2", "episodes": [
                    ["episode_number": 1, "name": "One", "still_path": "/s2e1.jpg"],
                    ["episode_number": 2, "name": "Two", "still_path": "/s2e2.jpg"],
                    ["episode_number": 3, "name": "Three", "still_path": "/s2e3.jpg"],
                ]])
            default:
                return .json([:], status: 404)
            }
        }

        let (lookup, library) = try makeLookup(root: root)
        defer { library.close() }

        let match = DriveLookupMatch(titleKey: "harbor", provider: "tmdb", providerID: "77",
                                     title: "Harbor", year: 2024, hasEpisodeStills: true)
        let policy = DrivePicturePolicy(persistHistory: true, onlineMatching: true)

        // 8 concurrent callers for the same folder/season must coalesce into ONE season request.
        let results = await withTaskGroup(of: [DriveEpisodeStill].self) { group in
            for _ in 0..<8 {
                group.addTask { await lookup.seasonEpisodes(of: match, season: 2, policy: policy) }
            }
            var all: [[DriveEpisodeStill]] = []
            for await r in group { all.append(r) }
            return all
        }
        for episodes in results {
            #expect(episodes.map(\.episode) == [1, 2, 3])
        }
        // A later call hits cache too.
        let again = await lookup.seasonEpisodes(of: match, season: 2, policy: policy)
        #expect(again.map(\.episode) == [1, 2, 3])

        let seasonRequests = DriveLookupStubURLProtocol.recordedRequests.filter { $0.url.path == "/3/tv/77/season/2" }
        #expect(seasonRequests.count == 1)
    }

    @Test func filmBackdropAndNonTMDBProvidersReportHasEpisodeStillsFalse() async throws {
        let root = try ArtworkTestSupport.scratchFolder("drive-lookup-film-providers")
        defer { try? FileManager.default.removeItem(at: root); DriveLookupStubURLProtocol.reset() }

        let backdropJPEG = ArtworkTestSupport.jpeg(width: 640, height: 360, seed: 9)
        DriveLookupStubURLProtocol.install { req in
            switch req.url?.path {
            case "/3/configuration":
                return .json(["images": ["secure_base_url": "https://image.tmdb.org/t/p/",
                                         "poster_sizes": ["w342", "w500"]]])
            case "/3/search/movie":
                return .json(["page": 1, "results": [
                    OnlineFixtures.tmdbMovie(id: 55, title: "Glass Harbor", date: "2022-09-10", poster: "/gh.jpg")
                ]])
            case "/3/movie/55":
                return .json(["id": 55, "title": "Glass Harbor", "original_language": "en",
                              "poster_path": "/gh.jpg", "backdrop_path": "/gh-back.jpg"])
            case "/3/movie/55/credits":
                return .json(["cast": [], "crew": []])
            case "/t/p/w780/gh-back.jpg":
                return .image(backdropJPEG)
            case "/search/shows":
                return .json([OnlineFixtures.tvmazeRow(id: 303, name: "Canal Drift", premiered: "2021-01-01")])
            case "/v0/search/subjects":
                return .json(["total": 0, "data": []])
            default:
                return .json(["results": []])
            }
        }

        let policy = DrivePicturePolicy(persistHistory: true, onlineMatching: true)

        // Film via TMDB -> backdrop present, hasEpisodeStills == false.
        let (tmdbLookup, lib1) = try makeLookup(root: root.appendingPathComponent("tmdb", isDirectory: true),
                                                tmdbKey: OnlineFixtures.key)
        defer { lib1.close() }
        let filmQuery = try #require(DriveLookupQuery(parsed: MediaTitleParser.parse(name: "Glass Harbor (2022)", isFolder: true), kind: .film))
        guard case .matched(let filmMatch) = await tmdbLookup.lookup(filmQuery, policy: policy) else {
            Issue.record("Expected matched TMDB film")
            return
        }
        #expect(!filmMatch.hasEpisodeStills)
        let backdropRef = try #require(filmMatch.backdrop)
        let backdropBytes = await tmdbLookup.imageData(backdropRef, policy: policy)
        #expect(backdropBytes != nil && !(backdropBytes?.isEmpty ?? true))

        // TVmaze fallback (no TMDB key) -> hasEpisodeStills == false, seasonEpisodes makes 0 requests.
        let (tvmazeLookup, lib2) = try makeLookup(root: root.appendingPathComponent("tvmaze", isDirectory: true),
                                                  tmdbKey: nil)
        defer { lib2.close() }
        let showQuery = try #require(DriveLookupQuery(parsed: MediaTitleParser.parse(name: "Canal Drift (2021)", isFolder: true), kind: .series))
        guard case .matched(let tvMatch) = await tvmazeLookup.lookup(showQuery, policy: policy) else {
            Issue.record("Expected matched TVmaze show")
            return
        }
        #expect(tvMatch.provider == "tvmaze")
        #expect(!tvMatch.hasEpisodeStills)
        let countBefore = DriveLookupStubURLProtocol.recordedRequests.count
        #expect(await tvmazeLookup.seasonEpisodes(of: tvMatch, season: 1, policy: policy).isEmpty)
        #expect(DriveLookupStubURLProtocol.recordedRequests.count == countBefore)
    }

    @Test func serverAndTransportFailuresNeverThrow() async throws {
        let root = try ArtworkTestSupport.scratchFolder("drive-lookup-errors")
        defer { try? FileManager.default.removeItem(at: root); DriveLookupStubURLProtocol.reset() }

        DriveLookupStubURLProtocol.install { req in
            if req.url?.path.contains("season") == true {
                return .failing(URLError(.notConnectedToInternet))
            }
            return StubResponse(status: 500, body: Data("not json {{{".utf8), headers: [:], error: nil)
        }

        let (lookup, library) = try makeLookup(root: root)
        defer { library.close() }
        let policy = DrivePicturePolicy(persistHistory: true, onlineMatching: true)
        let query = try #require(DriveLookupQuery(parsed: MediaTitleParser.parse(name: "Broken Signal", isFolder: true), kind: .series))
        #expect(await lookup.lookup(query, policy: policy) == .noMatch)

        let match = DriveLookupMatch(titleKey: "broken", provider: "tmdb", providerID: "12",
                                     title: "Broken", hasEpisodeStills: true)
        #expect(await lookup.seasonEpisodes(of: match, season: 1, policy: policy).isEmpty)
        #expect(await lookup.imageData(DriveArtworkRef(provider: "tmdb", id: "still:/x.jpg"), policy: policy) == nil)
    }

    @Test func failedSeason404AndLookupTransportErrorsCacheInMemoryFor60Seconds() async throws {
        // pct:B3 / core:S-7: N calls for a missing season (404) or failing lookup send at most one
        // round of requests (<= language fallback count <= 3) during the 60 s memory TTL, write nothing
        // to disk, and retry once 60 s have elapsed.
        let root = try ArtworkTestSupport.scratchFolder("drive-lookup-failure-ttl")
        defer { try? FileManager.default.removeItem(at: root); DriveLookupStubURLProtocol.reset() }

        let clock = FakeArtworkClock(Date(timeIntervalSince1970: 1_800_000_000))
        DriveLookupStubURLProtocol.install { req in
            if req.url?.path == "/3/tv/404/season/9" {
                return .json(["status_message": "Not found"], status: 404)
            }
            if req.url?.path == "/t/p/w300/missing.jpg" {
                return StubResponse(status: 404, body: Data(), headers: [:], error: nil)
            }
            return StubResponse(status: 500, body: Data("boom".utf8), headers: [:], error: nil)
        }

        // Use "zh" so TMDB exercises language fallback (zh-CN -> en-US, at most 3 languages).
        let (lookup, library) = try makeLookup(root: root, language: "zh", clock: clock)
        defer { library.close() }
        let policy = DrivePicturePolicy(persistHistory: true, onlineMatching: true)

        let match = DriveLookupMatch(titleKey: "missing season", provider: "tmdb", providerID: "404",
                                     title: "Missing Season", hasEpisodeStills: true)

        // 10 calls (concurrent burst + sequential) against a 404 season must send <= 3 requests total, NOT 10x.
        await withTaskGroup(of: [DriveEpisodeStill].self) { group in
            for _ in 0..<5 {
                group.addTask { await lookup.seasonEpisodes(of: match, season: 9, policy: policy) }
            }
            for await episodes in group { #expect(episodes.isEmpty) }
        }
        for _ in 0..<5 {
            #expect(await lookup.seasonEpisodes(of: match, season: 9, policy: policy).isEmpty)
        }
        let seasonReqsWithinTTL = DriveLookupStubURLProtocol.recordedRequests.filter { $0.url.path == "/3/tv/404/season/9" }
        #expect(seasonReqsWithinTTL.count >= 1 && seasonReqsWithinTTL.count <= 3)

        // 5 sequential lookup calls against a 500 server send only 1 round within 60 s.
        let query = try #require(DriveLookupQuery(parsed: MediaTitleParser.parse(name: "Outage Show (2024)", isFolder: true), kind: .series))
        #expect(await lookup.lookup(query, policy: policy) == .noMatch)
        let afterFirstLookup = DriveLookupStubURLProtocol.recordedRequests.count
        for _ in 0..<4 {
            #expect(await lookup.lookup(query, policy: policy) == .noMatch)
        }
        #expect(DriveLookupStubURLProtocol.recordedRequests.count == afterFirstLookup)

        // Image 404 failure is also remembered in memory for 60 s.
        let missingRef = DriveArtworkRef(provider: "tmdb", id: "still:/missing.jpg")
        #expect(await lookup.imageData(missingRef, policy: policy) == nil)
        let imgReqs1 = DriveLookupStubURLProtocol.recordedRequests.filter { $0.url.path == "/t/p/w300/missing.jpg" }.count
        #expect(imgReqs1 == 1)
        for _ in 0..<4 {
            #expect(await lookup.imageData(missingRef, policy: policy) == nil)
        }
        let imgReqs2 = DriveLookupStubURLProtocol.recordedRequests.filter { $0.url.path == "/t/p/w300/missing.jpg" }.count
        #expect(imgReqs2 == 1)

        // Failure memory lives in memory ONLY — nothing written to titleDetails on disk.
        let diskFiles = (try? FileManager.default.contentsOfDirectory(atPath: library.artworkDirectories.titleDetails.path)) ?? []
        #expect(diskFiles.isEmpty)

        // Advancing clock past 60 s allows retry for season, lookup, and image.
        clock.advance(seconds: 61)
        let beforeRetrySeason = DriveLookupStubURLProtocol.recordedRequests.filter { $0.url.path == "/3/tv/404/season/9" }.count
        _ = await lookup.seasonEpisodes(of: match, season: 9, policy: policy)
        let afterRetrySeason = DriveLookupStubURLProtocol.recordedRequests.filter { $0.url.path == "/3/tv/404/season/9" }.count
        #expect(afterRetrySeason > beforeRetrySeason)

        let beforeRetryLookup = DriveLookupStubURLProtocol.recordedRequests.count
        _ = await lookup.lookup(query, policy: policy)
        #expect(DriveLookupStubURLProtocol.recordedRequests.count > beforeRetryLookup)

        _ = await lookup.imageData(missingRef, policy: policy)
        let imgReqsAfterTTL = DriveLookupStubURLProtocol.recordedRequests.filter { $0.url.path == "/t/p/w300/missing.jpg" }.count
        #expect(imgReqsAfterTTL == 2)
    }

    @Test func livePolicySupplierStopsInFlightFollowUpSendsAndBlocksDiskWrites() async throws {
        // pct:S9: flipping onlineMatching or persistHistory off via the live policy supplier while
        // a lookup or season call is in flight prevents follow-up sends and writes zero files to disk.
        let root = try ArtworkTestSupport.scratchFolder("drive-lookup-live-policy")
        defer { try? FileManager.default.removeItem(at: root); DriveLookupStubURLProtocol.reset() }

        let livePolicy = OSAllocatedUnfairLock(initialState: DrivePicturePolicy(persistHistory: true, onlineMatching: true))
        DriveLookupStubURLProtocol.install { req in
            switch req.url?.path {
            case "/3/search/tv":
                // Flip onlineMatching OFF mid-flight before /3/configuration or /3/tv/901 can be requested.
                livePolicy.withLock { $0.onlineMatching = false }
                return .json(["page": 1, "results": [
                    OnlineFixtures.tmdbShow(id: 901, name: "Deep Sea", date: "2023-05-01", poster: "/ds.jpg")
                ]])
            case "/3/tv/901/season/1":
                // Flip persistHistory OFF mid-flight before the season response can be written to disk.
                livePolicy.withLock { $0.persistHistory = false }
                return .json(["season_number": 1, "name": "Season 1", "episodes": [
                    ["episode_number": 1, "name": "Pilot", "still_path": "/s1e1.jpg"]
                ]])
            default:
                Issue.record("Unexpected follow-up request after policy turned off: \(req.url?.path ?? "")")
                return .json([:], status: 500)
            }
        }

        let (lookup, library) = try makeLookup(root: root, policyProvider: { livePolicy.withLock { $0 } })
        defer { library.close() }

        let staleAllowed = DrivePicturePolicy(persistHistory: true, onlineMatching: true)
        let query = try #require(DriveLookupQuery(parsed: MediaTitleParser.parse(name: "Deep Sea (2023)", isFolder: true), kind: .series))
        let outcome = await lookup.lookup(query, policy: staleAllowed)
        #expect(outcome == .notAllowed)
        #expect(DriveLookupStubURLProtocol.recordedRequests.map(\.url.path) == ["/3/search/tv"])
        #expect(!FileManager.default.fileExists(atPath: library.artworkDirectories.titleDetails.path))

        // Re-enable policy for season test, then flip persistHistory OFF during the season response.
        livePolicy.withLock { $0 = DrivePicturePolicy(persistHistory: true, onlineMatching: true) }
        let match = DriveLookupMatch(titleKey: "deep sea", provider: "tmdb", providerID: "901",
                                     title: "Deep Sea", hasEpisodeStills: true)
        let episodes = await lookup.seasonEpisodes(of: match, season: 1, policy: staleAllowed)
        #expect(episodes.isEmpty)
        #expect(!FileManager.default.fileExists(atPath: library.artworkDirectories.titleDetails.path))
    }

    @Test func tmdbMatchPopulatesTitleDetailsAndReusesSharedTitleDetailCache() async throws {
        let root = try ArtworkTestSupport.scratchFolder("drive-lookup-details")
        defer { try? FileManager.default.removeItem(at: root); DriveLookupStubURLProtocol.reset() }

        let clock = FakeArtworkClock(Date(timeIntervalSince1970: 1_800_000_000))
        let profileJPEG = ArtworkTestSupport.jpeg(width: 185, height: 278, seed: 4)
        DriveLookupStubURLProtocol.install { req in
            switch req.url?.path {
            case "/3/configuration":
                return .json(["images": ["secure_base_url": "https://image.tmdb.org/t/p/",
                                         "poster_sizes": ["w342", "w500"]]])
            case "/3/search/tv":
                return .json(["page": 1, "results": [
                    OnlineFixtures.tmdbShow(id: 901, name: "Deep Sea", date: "2023-05-01", poster: "/ds.jpg")
                ]])
            case "/3/tv/901":
                return .json([
                    "id": 901,
                    "name": "Deep Sea",
                    "original_name": "Deep Sea Original",
                    "original_language": "en",
                    "overview": "Beneath the shelf.",
                    "first_air_date": "2023-05-01",
                    "genres": [["id": 99, "name": "Documentary"]],
                    "created_by": [["id": 11, "name": "A. Creator"]],
                    "production_countries": [["iso_3166_1": "JP", "name": "Japan"]],
                    "poster_path": "/ds.jpg",
                    "backdrop_path": "/ds-wide.jpg",
                ])
            case "/3/tv/901/credits":
                return .json([
                    "cast": [
                        ["id": 21, "name": "Lin", "character": "Captain", "order": 0, "profile_path": "/actor1.jpg"]
                    ],
                    "crew": [],
                ])
            case "/t/p/w185/actor1.jpg":
                return .image(profileJPEG)
            case "/3/search/movie":
                return .json(["page": 1, "results": [
                    OnlineFixtures.tmdbMovie(id: 55, title: "Glass Harbor", date: "2022-09-10", poster: "/gh.jpg")
                ]])
            default:
                return .json([:], status: 404)
            }
        }

        let (lookup, library) = try makeLookup(root: root, clock: clock)
        defer { library.close() }

        let noisyPath = "/Volumes/nas.local/alice/[Group] Deep Sea (2023) S01E01 1080p.mkv"
        let query = try #require(DriveLookupQuery(parsed: MediaTitleParser.parse(path: noisyPath), kind: .series))
        let policy = DrivePicturePolicy(persistHistory: true, onlineMatching: true)

        // Policy off sends zero requests.
        #expect(await lookup.lookup(query, policy: DrivePicturePolicy(persistHistory: false, onlineMatching: true)) == .notAllowed)
        #expect(DriveLookupStubURLProtocol.recordedRequests.isEmpty)

        guard case .matched(let match) = await lookup.lookup(query, policy: policy) else {
            Issue.record("Expected TMDB match")
            return
        }
        let details = try #require(match.details)
        #expect(details.title == "Deep Sea")
        #expect(details.overview == "Beneath the shelf.")
        #expect(details.releaseDate == "2023-05-01")
        #expect(details.genres.map(\.name) == ["Documentary"])
        #expect(details.creators.map(\.name) == ["A. Creator"])
        #expect(details.productionCountries.map(\.code) == ["JP"])
        #expect(details.cast.count == 1 && details.cast[0].name == "Lin" && details.cast[0].character == "Captain")
        let profile = try #require(details.cast[0].profile)
        let profileData = await lookup.imageData(DriveArtworkRef(provider: "tmdb", id: "profile:" + profile.path), policy: policy)
        #expect(profileData != nil && !(profileData?.isEmpty ?? true))

        // Verify exact recorded path set, cleaned search params, and detail/credits query params (`pct:N-2`).
        let recorded = DriveLookupStubURLProtocol.recordedRequests
        #expect(Set(recorded.map(\.url.path)) == Set([
            "/3/search/tv", "/3/configuration", "/3/tv/901", "/3/tv/901/credits", "/t/p/w185/actor1.jpg",
        ]))
        let searchReqs = recorded.filter { $0.url.path == "/3/search/tv" }
        #expect(searchReqs.count == 1)
        let searchItems = try #require(URLComponents(url: searchReqs[0].url, resolvingAgainstBaseURL: false)?.queryItems)
        #expect(Set(searchItems.map(\.name)) == Set(["query", "language", "include_adult", "api_key"]))
        #expect(searchItems.first { $0.name == "query" }?.value == "Deep Sea")
        let detailReqs = recorded.filter { $0.url.path == "/3/tv/901" }
        let creditsReqs = recorded.filter { $0.url.path == "/3/tv/901/credits" }
        #expect(detailReqs.count == 1)
        #expect(creditsReqs.count == 1)
        let detailItems = try #require(URLComponents(url: detailReqs[0].url, resolvingAgainstBaseURL: false)?.queryItems)
        let creditsItems = try #require(URLComponents(url: creditsReqs[0].url, resolvingAgainstBaseURL: false)?.queryItems)
        #expect(Set(detailItems.map(\.name)) == Set(["language", "append_to_response", "api_key"]))
        #expect(detailItems.first { $0.name == "append_to_response" }?.value == "credits")
        #expect(Set(creditsItems.map(\.name)) == Set(["language", "api_key"]))

        // A second LiveDriveOnlineLookup over the same ArtworkStore restores details from disk with ZERO extra requests.
        let secondOnline = OnlineArtworkService.fake(transport: URLProtocolArtworkTransport(), clock: clock,
                                                     keys: .fake(saved: OnlineFixtures.key))
        let secondLookup = LiveDriveOnlineLookup(online: secondOnline, artworkStore: library.artworkStore,
                                                 language: { "en" }, clock: { clock.now() })
        let reqCountBeforeCached = DriveLookupStubURLProtocol.recordedRequests.count
        guard case .matched(let cachedMatch) = await secondLookup.lookup(query, policy: policy) else {
            Issue.record("Expected cached TMDB match")
            return
        }
        #expect(cachedMatch.details == details)
        #expect(DriveLookupStubURLProtocol.recordedRequests.count == reqCountBeforeCached)

        // Pre-populated library TitleDetailCache entry ("movie/55/en-US") is reused with ZERO /3/movie/55 requests.
        var preCached = TMDBTitleDetails()
        preCached.title = "Glass Harbor"
        preCached.overview = "From library cache."
        preCached.releaseDate = "2022-09-10"
        preCached.genres = [TMDBGenre(id: 18, name: "Drama")]
        let cache = try #require(library.artworkStore?.detailCache)
        let entry = TitleDetailCache.Entry(value: preCached, expiresAt: clock.now().addingTimeInterval(TitleDetailCache.lifetime))
        let encoded = try JSONEncoder().encode(entry)
        cache.write(encoded, key: "movie/55/en-US", extension: "json", generation: library.artworkStore?.currentGeneration ?? 0)

        let filmQuery = try #require(DriveLookupQuery(parsed: MediaTitleParser.parse(name: "Glass Harbor (2022)", isFolder: true), kind: .film))
        guard case .matched(let filmMatch) = await lookup.lookup(filmQuery, policy: policy) else {
            Issue.record("Expected TMDB film match")
            return
        }
        #expect(filmMatch.details == preCached)
        #expect(DriveLookupStubURLProtocol.recordedRequests.filter { $0.url.path == "/3/movie/55" }.isEmpty)
    }

    @Test func failedTitleDetailsAreRememberedInMemoryFor60Seconds() async throws {
        // pct:S-1: a transient details failure must NOT freeze a details-less TMDB match on disk for
        // 30 days; within 60 s both the same query and other queries see details == nil with no extra
        // details calls, and after 60 s the SAME query retries and delivers full TMDBTitleDetails.
        let root = try ArtworkTestSupport.scratchFolder("drive-lookup-details-fail")
        defer { try? FileManager.default.removeItem(at: root); DriveLookupStubURLProtocol.reset() }

        let clock = FakeArtworkClock(Date(timeIntervalSince1970: 1_800_000_000))
        let failDetails = OSAllocatedUnfairLock(initialState: true)
        DriveLookupStubURLProtocol.install { req in
            switch req.url?.path {
            case "/3/configuration":
                return .json(["images": ["secure_base_url": "https://image.tmdb.org/t/p/",
                                         "poster_sizes": ["w342", "w500"]]])
            case "/3/search/tv":
                return .json(["page": 1, "results": [
                    OnlineFixtures.tmdbShow(id: 902, name: "Storm Line", date: "2024-01-01", poster: "/sl.jpg")
                ]])
            case "/3/tv/902":
                if failDetails.withLock({ $0 }) {
                    return StubResponse(status: 500, body: Data("error".utf8), headers: [:], error: nil)
                }
                return .json([
                    "id": 902,
                    "name": "Storm Line",
                    "original_language": "en",
                    "overview": "Recovered after outage.",
                    "first_air_date": "2024-01-01",
                    "genres": [["id": 18, "name": "Drama"]],
                    "created_by": [["id": 12, "name": "B. Director"]],
                    "production_countries": [["iso_3166_1": "GB", "name": "United Kingdom"]],
                    "poster_path": "/sl.jpg",
                    "backdrop_path": "/sl-bg.jpg",
                ])
            case "/3/tv/902/credits":
                return .json([
                    "cast": [
                        ["id": 31, "name": "Morgan", "character": "Lead", "order": 0, "profile_path": "/m.jpg"]
                    ],
                    "crew": [],
                ])
            default:
                return .json([:], status: 404)
            }
        }

        let (lookup, library) = try makeLookup(root: root, clock: clock)
        defer { library.close() }
        let policy = DrivePicturePolicy(persistHistory: true, onlineMatching: true)

        // First call fails details -> match returned with details == nil, NOTHING persisted to titleDetails on disk.
        let q1 = try #require(DriveLookupQuery(parsed: MediaTitleParser.parse(name: "Storm Line (2024)", isFolder: true), kind: .series))
        let q2 = try #require(DriveLookupQuery(parsed: MediaTitleParser.parse(name: "Storm Line", isFolder: true), kind: .series))
        guard case .matched(let m1) = await lookup.lookup(q1, policy: policy) else {
            Issue.record("Expected first Storm Line match")
            return
        }
        #expect(m1.details == nil)
        #expect(DriveLookupStubURLProtocol.recordedRequests.filter { $0.url.path == "/3/tv/902" }.count == 1)
        let diskAfterFail = (try? FileManager.default.contentsOfDirectory(atPath: library.artworkDirectories.titleDetails.path)) ?? []
        #expect(diskAfterFail.isEmpty, "Details-less TMDB match after failure must not be persisted for 30 days")

        // Within 60 s: repeating the SAME query q1 AND a distinct query q2 sends 0 extra /3/tv/902 calls.
        guard case .matched(let m1Again) = await lookup.lookup(q1, policy: policy),
              case .matched(let m2) = await lookup.lookup(q2, policy: policy) else {
            Issue.record("Expected cached Storm Line matches within 60 s")
            return
        }
        #expect(m1Again.details == nil && m2.details == nil)
        #expect(DriveLookupStubURLProtocol.recordedRequests.filter { $0.url.path == "/3/tv/902" }.count == 1)

        // After 61 s with details healthy again: re-querying the SAME query q1 delivers full details!
        failDetails.withLock { $0 = false }
        clock.advance(seconds: 61)
        guard case .matched(let m1Recovered) = await lookup.lookup(q1, policy: policy) else {
            Issue.record("Expected recovered Storm Line match after 60 s")
            return
        }
        let recovered = try #require(m1Recovered.details)
        #expect(recovered.overview == "Recovered after outage.")
        #expect(recovered.genres.map(\.name) == ["Drama"])
        #expect(recovered.creators.map(\.name) == ["B. Director"])
        #expect(recovered.productionCountries.map(\.code) == ["GB"])
        #expect(recovered.cast.map(\.name) == ["Morgan"])
        #expect(DriveLookupStubURLProtocol.recordedRequests.filter { $0.url.path == "/3/tv/902" }.count == 2)
    }

    @Test func livePolicyFlipBetweenMatchAndDetailsStopsDetailsSendAndHistoryFlipBlocksDiskWrite() async throws {
        // pct:N-2: (a) flipping onlineMatching OFF between match completion and details request sends
        // zero /3/tv/<id> requests and writes nothing; (b) flipping persistHistory OFF during the
        // details response writes zero files to titleDetails on disk.
        let root = try ArtworkTestSupport.scratchFolder("drive-lookup-policy-between-match-details")
        defer { try? FileManager.default.removeItem(at: root); DriveLookupStubURLProtocol.reset() }

        // (a) Flip onlineMatching OFF inside /3/configuration (last call of TMDB match(for:)) so match
        // returns an ArtworkMatch and LiveDriveOnlineLookup checks policy right before fetchTMDBDetails.
        let livePolicy = OSAllocatedUnfairLock(initialState: DrivePicturePolicy(persistHistory: true, onlineMatching: true))
        let flipAtConfig = OSAllocatedUnfairLock(initialState: true)
        let flipHistoryAtDetails = OSAllocatedUnfairLock(initialState: false)

        DriveLookupStubURLProtocol.install { req in
            switch req.url?.path {
            case "/3/search/tv":
                return .json(["page": 1, "results": [
                    OnlineFixtures.tmdbShow(id: 905, name: "Harbor Light", date: "2024-03-01", poster: "/hl.jpg")
                ]])
            case "/3/configuration":
                if flipAtConfig.withLock({ $0 }) {
                    livePolicy.withLock { $0.onlineMatching = false }
                }
                return .json(["images": ["secure_base_url": "https://image.tmdb.org/t/p/",
                                         "poster_sizes": ["w342", "w500"]]])
            case "/3/tv/905":
                if flipHistoryAtDetails.withLock({ $0 }) {
                    livePolicy.withLock { $0.persistHistory = false }
                }
                return .json([
                    "id": 905, "name": "Harbor Light", "original_language": "en",
                    "overview": "Lights at dusk.", "first_air_date": "2024-03-01",
                    "genres": [["id": 18, "name": "Drama"]], "created_by": [], "production_countries": [],
                ])
            case "/3/tv/905/credits":
                return .json(["cast": [], "crew": []])
            default:
                return .json([:], status: 404)
            }
        }

        let (lookup, library) = try makeLookup(root: root, policyProvider: { livePolicy.withLock { $0 } })
        defer { library.close() }
        let staleAllowed = DrivePicturePolicy(persistHistory: true, onlineMatching: true)
        let q = try #require(DriveLookupQuery(parsed: MediaTitleParser.parse(name: "Harbor Light (2024)", isFolder: true), kind: .series))

        #expect(await lookup.lookup(q, policy: staleAllowed) == .notAllowed)
        #expect(DriveLookupStubURLProtocol.recordedRequests.filter { $0.url.path == "/3/tv/905" }.isEmpty,
                "Details must not be requested once onlineMatching turned off after match")
        #expect(!FileManager.default.fileExists(atPath: library.artworkDirectories.titleDetails.path))

        // (b) Re-enable policy, let details request start, and flip persistHistory OFF during /3/tv/905:
        // returns .notAllowed and writes zero files to titleDetails on disk.
        flipAtConfig.withLock { $0 = false }
        flipHistoryAtDetails.withLock { $0 = true }
        livePolicy.withLock { $0 = DrivePicturePolicy(persistHistory: true, onlineMatching: true) }
        #expect(await lookup.lookup(q, policy: staleAllowed) == .notAllowed)
        #expect(!FileManager.default.fileExists(atPath: library.artworkDirectories.titleDetails.path))
    }

    @Test func failureMemoryCapsAt512EntriesAndSweepsExpiredRows() async throws {
        // pct:N-2: exercises `sweepFailureMemory(now:)` cap at `maxFailureMemoryEntries` (512) and
        // expiry sweeping after 60 s without real sleeps or URLSession overhead.
        final class FastFailingTransport: ArtworkTransport, @unchecked Sendable {
            let calls = OSAllocatedUnfairLock(initialState: [String: Int]())
            func send(_ request: ArtworkHTTPRequest) async throws -> ArtworkHTTPResponse {
                calls.withLock { $0[request.url.path, default: 0] += 1 }
                return ArtworkHTTPResponse(status: 404, body: Data(), retryAfter: nil)
            }
        }

        let root = try ArtworkTestSupport.scratchFolder("drive-lookup-failure-cap")
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let library = MediaLibrary(databaseURL: root.appendingPathComponent("library.sqlite"))
        defer { library.close() }

        let transportClock = FakeArtworkClock(Date(timeIntervalSince1970: 1_800_000_000))
        let lookupClock = FakeArtworkClock(Date(timeIntervalSince1970: 1_800_000_000))
        let transport = FastFailingTransport()
        let online = OnlineArtworkService.fake(transport: transport, clock: transportClock, keys: .fake(saved: OnlineFixtures.key))
        let lookup = LiveDriveOnlineLookup(online: online, artworkStore: library.artworkStore,
                                           language: { "en" }, clock: { lookupClock.now() })
        let policy = DrivePicturePolicy(persistHistory: true, onlineMatching: true)

        // Record 520 distinct failing image refs spaced 0.01 s apart (all unexpired within 60 s TTL).
        let total = LiveDriveOnlineLookup.maxFailureMemoryEntries + 8
        for i in 0..<total {
            lookupClock.advance(seconds: 0.01)
            let ref = DriveArtworkRef(provider: "tmdb", id: "still:/cap-\(i).jpg")
            #expect(await lookup.imageData(ref, policy: policy) == nil)
        }
        let countsAfterOverflow = await lookup.failureMemoryCountsForTesting
        #expect(countsAfterOverflow.images == LiveDriveOnlineLookup.maxFailureMemoryEntries)

        // Oldest ref (`cap-0`) was evicted by the 512 cap, so calling it again issues a 2nd request,
        // whereas the newest ref (`cap-519`) is still remembered (stays at 1 request).
        let oldest = DriveArtworkRef(provider: "tmdb", id: "still:/cap-0.jpg")
        let newest = DriveArtworkRef(provider: "tmdb", id: "still:/cap-\(total - 1).jpg")
        #expect(await lookup.imageData(newest, policy: policy) == nil)
        #expect(transport.calls.withLock { $0["/t/p/w300/cap-\(total - 1).jpg"] } == 1)
        #expect(await lookup.imageData(oldest, policy: policy) == nil)
        #expect(transport.calls.withLock { $0["/t/p/w300/cap-0.jpg"] } == 2)

        // Advancing lookup clock past 60 s and recording 1 new failure sweeps all 512 expired entries down to 1.
        lookupClock.advance(seconds: 65)
        let fresh = DriveArtworkRef(provider: "tmdb", id: "still:/after-sweep.jpg")
        #expect(await lookup.imageData(fresh, policy: policy) == nil)
        let countsAfterSweep = await lookup.failureMemoryCountsForTesting
        #expect(countsAfterSweep.images == 1)
    }

    @Test func unacknowledgedOnlineNoticeBlocksEveryNetworkRequestUntilAcknowledged() async throws {
        final class CountingTransport: ArtworkTransport, @unchecked Sendable {
            let count = OSAllocatedUnfairLock(initialState: 0)
            func send(_ request: ArtworkHTTPRequest) async throws -> ArtworkHTTPResponse {
                count.withLock { $0 += 1 }
                if request.url.path == "/3/configuration" {
                    let body = try JSONSerialization.data(withJSONObject: ["images": ["secure_base_url": "https://image.tmdb.org/t/p/"]])
                    return ArtworkHTTPResponse(status: 200, body: body, retryAfter: nil)
                }
                if request.url.path == "/3/search/movie" {
                    let body = try JSONSerialization.data(withJSONObject: [
                        "results": [["id": 77, "title": "Quiet Harbor", "release_date": "2023-05-01", "poster_path": "/p.jpg"]]
                    ])
                    return ArtworkHTTPResponse(status: 200, body: body, retryAfter: nil)
                }
                if request.url.path == "/3/movie/77" {
                    let body = try JSONSerialization.data(withJSONObject: [
                        "id": 77, "title": "Quiet Harbor", "overview": "A quiet film."
                    ])
                    return ArtworkHTTPResponse(status: 200, body: body, retryAfter: nil)
                }
                return ArtworkHTTPResponse(status: 404, body: Data(), retryAfter: nil)
            }
        }

        let root = try ArtworkTestSupport.scratchFolder("drive-lookup-notice-gate")
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let library = MediaLibrary(databaseURL: root.appendingPathComponent("library.sqlite"))
        defer { library.close() }

        let clock = FakeArtworkClock(Date(timeIntervalSince1970: 1_800_000_000))
        let transport = CountingTransport()
        let online = OnlineArtworkService.fake(transport: transport, clock: clock, keys: .fake(saved: OnlineFixtures.key))
        let policyBox = DriveLivePolicyBox(DrivePicturePolicy(persistHistory: true, onlineMatching: true, onlineNoticeAcknowledged: false))
        let lookup = LiveDriveOnlineLookup(online: online, artworkStore: library.artworkStore,
                                           language: { "en" }, clock: { clock.now() },
                                           policyProvider: { policyBox.current })
        let query = try #require(DriveLookupQuery(parsed: MediaTitleParser.parse(name: "Quiet Harbor (2023)", isFolder: true), kind: .film))

        // Before acknowledgement (including legacy v1 dismissed only): 0 HTTP calls.
        var prefs = FlayerPreferences()
        prefs.onlinePosterNoticeDismissed = true
        let unacked = DrivePicturePolicy(preferences: prefs, networkMediaOpen: false)
        policyBox.current = unacked
        #expect(await lookup.lookup(query, policy: unacked) == .notAllowed)
        #expect(await lookup.imageData(DriveArtworkRef(provider: "tmdb", id: "poster:/p.jpg"), policy: unacked) == nil)
        #expect(transport.count.withLock { $0 } == 0)

        // After v2 acknowledgement: lookup succeeds.
        prefs.onlinePosterNoticeVersion = FlayerPreferences.currentOnlinePosterNoticeVersion
        let acked = DrivePicturePolicy(preferences: prefs, networkMediaOpen: false)
        policyBox.current = acked
        guard case .matched(let match) = await lookup.lookup(query, policy: acked) else {
            Issue.record("Expected lookup match after notice acknowledgement")
            return
        }
        #expect(match.providerID == "77" && match.overview == "A quiet film.")
        #expect(transport.count.withLock { $0 } > 0)
    }

    @Test func failureMemoryCapsAt512ForLookupSeasonAndDetailsMemories() async throws {
        // be-b-review-4 N-2: exercises the 512 cap, oldest-entry eviction, and >60 s expiry sweep
        // for lookup, season, and details failure memories (in addition to images).
        final class ScriptedCapTransport: ArtworkTransport, @unchecked Sendable {
            enum Mode { case failSearch, failSeason, matchButFailDetails }
            let mode = OSAllocatedUnfairLock(initialState: Mode.failSearch)
            let calls = OSAllocatedUnfairLock(initialState: [String: Int]())

            func send(_ request: ArtworkHTTPRequest) async throws -> ArtworkHTTPResponse {
                let path = request.url.path
                let query = request.url.query ?? ""
                let key = query.isEmpty ? path : "\(path)?\(query)"
                calls.withLock { $0[key, default: 0] += 1 }
                if path == "/3/configuration" {
                    let body = try JSONSerialization.data(withJSONObject: [
                        "images": ["secure_base_url": "https://image.tmdb.org/t/p/", "poster_sizes": ["w342", "w500"]]
                    ])
                    return ArtworkHTTPResponse(status: 200, body: body, retryAfter: nil)
                }
                switch mode.withLock { $0 } {
                case .failSearch:
                    return ArtworkHTTPResponse(status: 500, body: Data(), retryAfter: nil)
                case .failSeason:
                    return ArtworkHTTPResponse(status: 404, body: Data(), retryAfter: nil)
                case .matchButFailDetails:
                    if path == "/3/search/movie" {
                        // Extract numeric suffix from "CapDetail <N>" so each query maps to a distinct TMDB id.
                        let comps = URLComponents(url: request.url, resolvingAgainstBaseURL: false)
                        let q = comps?.queryItems?.first(where: { $0.name == "query" })?.value ?? ""
                        let id = Int(q.split(separator: " ").last.map(String.init) ?? "0") ?? 0
                        let body = try JSONSerialization.data(withJSONObject: [
                            "page": 1,
                            "results": [[
                                "id": 10_000 + id,
                                "title": q,
                                "release_date": "2024-01-01",
                                "poster_path": "/p\(id).jpg"
                            ]]
                        ])
                        return ArtworkHTTPResponse(status: 200, body: body, retryAfter: nil)
                    }
                    // Details endpoint (`/3/movie/<id>`) returns 500.
                    return ArtworkHTTPResponse(status: 500, body: Data(), retryAfter: nil)
                }
            }
        }

        let root = try ArtworkTestSupport.scratchFolder("drive-lookup-all-caps")
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let library = MediaLibrary(databaseURL: root.appendingPathComponent("library.sqlite"))
        defer { library.close() }

        let transportClock = FakeArtworkClock(Date(timeIntervalSince1970: 1_800_000_000))
        let lookupClock = FakeArtworkClock(Date(timeIntervalSince1970: 1_800_000_000))
        let transport = ScriptedCapTransport()
        let online = OnlineArtworkService.fake(transport: transport, clock: transportClock, keys: .fake(saved: OnlineFixtures.key))
        let lookup = LiveDriveOnlineLookup(online: online, artworkStore: library.artworkStore,
                                           language: { "en" }, clock: { lookupClock.now() })
        let policy = DrivePicturePolicy(persistHistory: true, onlineMatching: true)
        let total = LiveDriveOnlineLookup.maxFailureMemoryEntries + 6

        // 1. Lookup failure memory cap (500 transport errors).
        transport.mode.withLock { $0 = .failSearch }
        for i in 0..<total {
            lookupClock.advance(seconds: 0.01)
            let q = try #require(DriveLookupQuery(parsed: MediaTitleParser.parse(name: "CapLookup \(i) (2024)", isFolder: true), kind: .film))
            #expect(await lookup.lookup(q, policy: policy) == .noMatch)
        }
        #expect(await lookup.failureMemoryCountsForTesting.lookup == LiveDriveOnlineLookup.maxFailureMemoryEntries)
        let newestLookup = try #require(DriveLookupQuery(parsed: MediaTitleParser.parse(name: "CapLookup \(total - 1) (2024)", isFolder: true), kind: .film))
        let oldestLookup = try #require(DriveLookupQuery(parsed: MediaTitleParser.parse(name: "CapLookup 0 (2024)", isFolder: true), kind: .film))
        let callsBeforeNewestLookup = transport.calls.withLock { $0.values.reduce(0, +) }
        #expect(await lookup.lookup(newestLookup, policy: policy) == .noMatch)
        #expect(transport.calls.withLock { $0.values.reduce(0, +) } == callsBeforeNewestLookup, "newest lookup failure still cached")
        #expect(await lookup.lookup(oldestLookup, policy: policy) == .noMatch)
        #expect(transport.calls.withLock { $0.values.reduce(0, +) } > callsBeforeNewestLookup, "oldest lookup failure was evicted by cap")

        // 2. Season failure memory cap (404 seasons).
        transport.mode.withLock { $0 = .failSeason }
        for i in 0..<total {
            lookupClock.advance(seconds: 0.01)
            let match = DriveLookupMatch(titleKey: "cap season \(i)", provider: "tmdb", providerID: "\(20_000 + i)",
                                         title: "Cap Season \(i)", hasEpisodeStills: true)
            #expect(await lookup.seasonEpisodes(of: match, season: 1, policy: policy).isEmpty)
        }
        #expect(await lookup.failureMemoryCountsForTesting.season == LiveDriveOnlineLookup.maxFailureMemoryEntries)
        let newestSeasonMatch = DriveLookupMatch(titleKey: "cap season \(total - 1)", provider: "tmdb",
                                                 providerID: "\(20_000 + total - 1)", title: "Cap Season", hasEpisodeStills: true)
        let oldestSeasonMatch = DriveLookupMatch(titleKey: "cap season 0", provider: "tmdb",
                                                 providerID: "20000", title: "Cap Season", hasEpisodeStills: true)
        let callsBeforeNewestSeason = transport.calls.withLock { $0.values.reduce(0, +) }
        #expect(await lookup.seasonEpisodes(of: newestSeasonMatch, season: 1, policy: policy).isEmpty)
        #expect(transport.calls.withLock { $0.values.reduce(0, +) } == callsBeforeNewestSeason, "newest season failure still cached")
        #expect(await lookup.seasonEpisodes(of: oldestSeasonMatch, season: 1, policy: policy).isEmpty)
        #expect(transport.calls.withLock { $0.values.reduce(0, +) } > callsBeforeNewestSeason, "oldest season failure was evicted by cap")

        // 3. Details failure memory cap (TMDB search succeeds, details 500 -> both failedDetails and details-failed lookup capped at 512).
        lookupClock.advance(seconds: 70)
        transport.mode.withLock { $0 = .matchButFailDetails }
        for i in 0..<total {
            lookupClock.advance(seconds: 0.01)
            let q = try #require(DriveLookupQuery(parsed: MediaTitleParser.parse(name: "CapDetail \(i) (2024)", isFolder: true), kind: .film))
            let outcome = await lookup.lookup(q, policy: policy)
            if case .matched(let m) = outcome { #expect(m.details == nil) } else { Issue.record("expected match for CapDetail \(i)") }
        }
        let detailCapCounts = await lookup.failureMemoryCountsForTesting
        #expect(detailCapCounts.details == LiveDriveOnlineLookup.maxFailureMemoryEntries)
        #expect(detailCapCounts.lookup == LiveDriveOnlineLookup.maxFailureMemoryEntries)
        // Advancing past 60 s and recording one more failure sweeps all three memories down.
        lookupClock.advance(seconds: 70)
        let sweepQuery = try #require(DriveLookupQuery(parsed: MediaTitleParser.parse(name: "CapDetail 9999 (2024)", isFolder: true), kind: .film))
        _ = await lookup.lookup(sweepQuery, policy: policy)
        let afterSweep = await lookup.failureMemoryCountsForTesting
        #expect(afterSweep.details == 1)
        #expect(afterSweep.lookup == 1)
        #expect(afterSweep.season == 0)
    }
}

private typealias StubResponse = DriveLookupStubURLProtocol.StubResponse
