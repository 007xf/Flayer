import AppKit
import Foundation
import Testing
@testable import Flayer

/// Recording TMDB transport for film collection tests. Asserts that every API request is a clean GET to TMDB
/// carrying only numeric IDs / language / search query and never file paths, raw file names, or media URLs.
private actor CollectionTestTransport: ArtworkTransport {
    struct RecordedRequest: Sendable {
        let host: String
        let path: String
        let query: [String: String]
        let isImage: Bool
        let urlString: String
    }

    private var routes: [String: ArtworkHTTPResponse] = [:]
    private var failPaths = Set<String>()
    private var throwNetworkError = false
    private(set) var requests: [RecordedRequest] = []

    func setRoute(_ path: String, json object: [String: Any], status: Int = 200) {
        routes[path] = ArtworkHTTPResponse(status: status, body: FakeArtworkTransport.json(object))
    }

    func setRoute(_ path: String, response: ArtworkHTTPResponse) {
        routes[path] = response
    }

    func setFailing(_ path: String, fails: Bool = true) {
        if fails { failPaths.insert(path) } else { failPaths.remove(path) }
    }

    func setOffline(_ offline: Bool) {
        throwNetworkError = offline
    }

    func clearRequests() {
        requests.removeAll()
    }

    func send(_ request: ArtworkHTTPRequest) async throws -> ArtworkHTTPResponse {
        let components = URLComponents(url: request.url, resolvingAgainstBaseURL: false)
        var queryMap: [String: String] = [:]
        for item in components?.queryItems ?? [] {
            queryMap[item.name] = item.value ?? ""
        }
        requests.append(RecordedRequest(
            host: components?.host ?? "",
            path: request.url.path,
            query: queryMap,
            isImage: request.isImage,
            urlString: request.url.absoluteString
        ))
        if throwNetworkError {
            throw URLError(.notConnectedToInternet)
        }
        if failPaths.contains(request.url.path) {
            return ArtworkHTTPResponse(status: 500)
        }
        if request.isImage {
            return ArtworkHTTPResponse(status: 200, body: ArtworkTestSupport.jpeg(width: 400, height: 600, seed: 3))
        }
        if let response = routes[request.url.path] {
            return response
        }
        return ArtworkHTTPResponse(status: 404)
    }
}

@MainActor
@Suite("Film collections (0.7.0 section 5)", .serialized)
struct FilmCollectionTests {

    // Full, all-optional-columns 0.6.2 query; frozen fixture from the 4f69eff reader.
    private static let home062SQL = """
                SELECT m.id AS id, m.path AS path, m.title AS title, m.duration AS duration, m.last_played AS last_played,
                       m.resume_position AS resume_position, m.watched AS watched,
                       i.title AS i_title, i.alt_title AS i_alt_title, i.year AS i_year, i.season AS i_season, i.episode AS i_episode,
                       i.kind AS i_kind, i.guess AS i_guess, i.series_key AS i_series_key, i.source AS i_source,
                       a.user_locked AS a_user_locked, a.source AS a_source, a.provider AS a_provider, a.provider_id AS a_provider_id,
                       a.content_media AS a_content_media, a.content_genres AS a_content_genres,
                       a.matched_title AS a_matched_title, a.matched_year AS a_matched_year,
                       p.role AS p_role, p.series_key AS p_series_key, p.tmdb_ref AS p_tmdb_ref, p.updated_at AS p_updated_at,
                       (SELECT group_concat(title_key || char(31) || COALESCE(unit_role, '') || char(31) || COALESCE(anchor_key, '') || char(31) || COALESCE(content_media, ''), char(30)) FROM online_match_cache WHERE is_miss = 0 AND (unit_role IS NOT NULL OR anchor_key IS NOT NULL OR content_media IS NOT NULL)) AS c_unit_roles
                FROM media m
                LEFT JOIN media_identity i ON i.media_id = m.id
                LEFT JOIN artwork a ON a.title_key = i.series_key AND i.series_key != ''
                LEFT JOIN media_placement p ON p.path = m.path
                WHERE m.last_played IS NOT NULL
                ORDER BY m.last_played DESC, m.id DESC LIMIT ?

                """

    // MARK: Helpers

    private func makeStoreRig(
        label: String,
        transport: CollectionTestTransport = CollectionTestTransport(),
        hasTMDBKey: Bool = true,
        onlineEnabled: Bool = true
    ) throws -> (
        root: URL,
        library: MediaLibrary,
        store: ArtworkStore,
        clock: FakeArtworkClock,
        online: OnlineArtworkService,
        resolver: ArtworkResolver
    ) {
        let root = try ArtworkTestSupport.scratchFolder("film-col-\(label)")
        let library = MediaLibrary(databaseURL: root.appendingPathComponent("library.sqlite"))
        let clock = FakeArtworkClock()
        let store = try ArtworkStore(databaseURL: library.databaseURL, directories: library.artworkDirectories, clock: { clock.now() })
        let credentials = RecordingCredentials(hasTMDBKey ? [MetadataKeyLookup.tmdbAccount: OnlineFixtures.key] : [:])
        let online = OnlineArtworkService(
            transport: transport,
            clock: clock,
            keys: .fake(store: credentials),
            isSwitchOn: { onlineEnabled },
            isolated: false,
            minimumInterval: 0
        )
        let producer = ArtworkProducer(
            probe: LocalArtworkProbe(),
            providers: online.providers(),
            onlineEnabled: onlineEnabled
        )
        let resolver = ArtworkResolver(store: store, producer: producer, clock: { clock.now() })
        return (root, library, store, clock, online, resolver)
    }

    private func cleanup(_ root: URL, _ store: ArtworkStore? = nil, _ library: MediaLibrary? = nil) {
        store?.close()
        library?.close()
        try? FileManager.default.removeItem(at: root)
    }

    private func storeOnlineMovieMatch(
        store: ArtworkStore,
        now: Date = Date(),
        evidenceTTL: TimeInterval = 86_400,
        key: String,
        provider: String = "tmdb",
        providerID: String,
        title: String,
        year: Int,
        media: TMDBMediaType = .movie,
        userLocked: Bool = false,
        cacheToo: Bool = true
    ) throws {
        let normalized = try ArtworkImageNormalizer.normalize(ArtworkTestSupport.jpeg(width: 300, height: 450, seed: 5))
        let facts = PosterContentFacts(media: media, genreIDs: [18])
        if userLocked {
            try store.lockMatch(
                key: key,
                provider: provider,
                providerID: providerID,
                contentFacts: facts,
                matchedTitle: title,
                matchedYear: year
            )
            try store.store(
                normalized,
                key: key,
                source: .online,
                provider: provider,
                providerID: providerID,
                contentFacts: facts,
                matchedTitle: title,
                matchedYear: year
            )
        } else {
            try store.store(
                normalized,
                key: key,
                source: .online,
                provider: provider,
                providerID: providerID,
                expiresAt: now.addingTimeInterval(evidenceTTL),
                contentFacts: facts,
                matchedTitle: title,
                matchedYear: year
            )
        }
        if cacheToo {
            try store.saveOnlineMatch(OnlineMatchCacheRecord(
                titleKey: key,
                kind: media == .tv ? "series" : "film",
                provider: provider,
                providerID: providerID,
                matchedTitle: title,
                matchedYear: year,
                contentFacts: facts,
                fetchedAt: now,
                expiresAt: now.addingTimeInterval(30 * 86_400)
            ))
        }
    }

    private func insertFilmMedia(
        library: MediaLibrary,
        store: ArtworkStore,
        path: String,
        title: String,
        year: Int?,
        seriesKey: String,
        duration: Double = 6000,
        resumePosition: Double = 0,
        watched: Bool = false,
        lastPlayed: Date
    ) throws -> Int64 {
        let url = URL(fileURLWithPath: path)
        library.noteOpened(source: MediaSource(url: url, kind: .file, title: title))
        let id = try #require(library.item(for: url)).id
        if let db = library.database {
            try db.run(
                "UPDATE media SET duration = ?, resume_position = ?, watched = ?, last_played = ? WHERE id = ?",
                [.real(duration), .real(resumePosition), .integer(watched ? 1 : 0), .real(lastPlayed.timeIntervalSince1970), .integer(id)]
            )
        }
        var identityRec = MediaIdentityRecord(mediaID: id, parsed: MediaTitleParser.parse(url: url), source: .nfo)
        identityRec.title = title
        identityRec.year = year
        identityRec.season = nil
        identityRec.episode = nil
        identityRec.kind = .movie
        identityRec.guess = .film
        identityRec.seriesKey = seriesKey
        try store.saveIdentity(identityRec)
        return id
    }

    private func makeFilmRow(
        id: Int64,
        path: String,
        key: String,
        title: String,
        year: Int?,
        daysAgo: Double,
        duration: Double = 6000,
        resumePosition: Double = 0,
        watched: Bool = false,
        providerID: String = "701",
        matchedTitle: String? = nil,
        matchedYear: Int? = nil,
        userLocked: Bool = false,
        artworkSource: ArtworkSource? = .online,
        collection: HomeFilmCollection? = nil,
        placement: MediaPlacementRecord? = nil
    ) -> HomeMediaRow {
        let identity = HomeIdentity(
            title: title,
            year: year,
            season: nil,
            episode: nil,
            kind: .movie,
            seriesKey: key,
            source: .nfo,
            userLocked: userLocked,
            matchedTitle: matchedTitle,
            matchedYear: matchedYear ?? year,
            artworkSource: artworkSource,
            provider: artworkSource == .user ? "" : "tmdb",
            providerID: artworkSource == .user ? "" : providerID,
            contentFacts: PosterContentFacts(media: .movie, genreIDs: [18])
        )
        return HomeMediaRow(
            mediaID: id,
            url: URL(fileURLWithPath: path),
            libraryTitle: title,
            duration: duration,
            lastPlayed: HomeFixtures.epoch.addingTimeInterval(-daysAgo * 86_400),
            resumePosition: resumePosition,
            watched: watched,
            identity: identity,
            placement: placement,
            filmCollection: collection
        )
    }

    // MARK: 1. Producer: outside ArtworkProducer.produce, numeric IDs only, cap, priority, 30d negative cache, errors, providers

    @Test func producerRunsOutsideArtworkProduceAndOnlySendsNumericIDs() async throws {
        let transport = CollectionTestTransport()
        await transport.setRoute("/3/search/movie", json: [
            "results": [[
                "id": 701,
                "title": "Harbor Echo",
                "original_title": "Harbor Echo",
                "release_date": "1995-05-12",
                "poster_path": "/harbor.jpg",
                "genre_ids": [18],
                "popularity": 20.0
            ]]
        ])
        await transport.setRoute("/3/movie/701", json: [
            "id": 701,
            "title": "雾港的回声",
            "release_date": "1995-05-12",
            "belongs_to_collection": ["id": 9001, "name": "雾港的回声三部曲"]
        ])
        await transport.setRoute("/3/collection/9001", json: [
            "id": 9001,
            "name": "雾港的回声三部曲",
            "parts": [
                ["id": 701, "title": "雾港的回声", "release_date": "1995-05-12"],
                ["id": 702, "title": "灯塔的约定", "release_date": "2004-06-18"],
                ["id": 703, "title": "归航", "release_date": "2013-07-04"]
            ]
        ])

        let rig = try makeStoreRig(label: "outside-produce", transport: transport)
        defer { cleanup(rig.root, rig.store, rig.library) }

        let fileURL = rig.root.appendingPathComponent("Harbor Echo (1995).mkv")
        try Data([0]).write(to: fileURL)
        rig.library.noteOpened(source: MediaSource(url: fileURL, kind: .file, title: "Harbor Echo (1995)"))
        let id = try #require(rig.library.item(for: fileURL)).id

        // Step A: normal ArtworkResolver.resolve (ArtworkProducer.produce) must NEVER call /3/movie/{id} or /3/collection/{id}.
        let outcome = await rig.resolver.resolve(
            seriesKey: "harborecho|1995",
            items: [ArtworkItem(mediaID: id, url: fileURL, libraryTitle: "Harbor Echo (1995)")]
        )
        #expect(outcome.source == .online)
        let duringResolve = await transport.requests
        #expect(!duringResolve.contains(where: { $0.path.hasPrefix("/3/movie/") || $0.path.hasPrefix("/3/collection/") }))

        // Step B: bounded enrichment runs after the online match and only sends numeric IDs + language.
        await transport.clearRequests()
        let enrich = await rig.resolver.enrichFilmCollectionIfNeeded(forKey: "harborecho|1995", language: "zh-Hans")
        #expect(enrich == .storedCollection(collectionID: "9001", partCount: 3))

        let enrichRequests = await transport.requests
        #expect(enrichRequests.map(\.path) == ["/3/movie/701", "/3/collection/9001"])
        for req in enrichRequests {
            #expect(req.host == ArtworkService.tmdb.apiHost)
            #expect(Set(req.query.keys) == ["api_key", "language"])
            #expect(!req.urlString.contains("Harbor"))
            #expect(!req.urlString.contains(".mkv"))
            #expect(!req.urlString.contains(rig.root.path))
        }

        // All three parts are persisted with release dates, so enriching part 2 later needs 0 requests.
        let stored701 = rig.store.filmCollectionMember(provider: "tmdb", media: "movie", memberID: "701")
        let stored702 = rig.store.filmCollectionMember(provider: "tmdb", media: "movie", memberID: "702")
        let stored703 = rig.store.filmCollectionMember(provider: "tmdb", media: "movie", memberID: "703")
        #expect(stored701?.collectionID == "9001" && stored701?.collectionName == "雾港的回声三部曲" && stored701?.releaseDate == "1995-05-12")
        #expect(stored702?.collectionID == "9001" && stored702?.releaseDate == "2004-06-18")
        #expect(stored703?.collectionID == "9001" && stored703?.releaseDate == "2013-07-04")

        await transport.clearRequests()
        let secondPart = await rig.resolver.enrichFilmCollection(movieID: "702", language: "zh-Hans")
        #expect(secondPart == .skippedAlreadyFresh)
        #expect((await transport.requests).isEmpty)
    }

    @Test func enrichmentCapBoundsRequestsPerLaunch() async throws {
        let transport = CollectionTestTransport()
        for movieID in ["801", "802", "803", "804"] {
            await transport.setRoute("/3/movie/\(movieID)", json: ["id": Int(movieID)!, "title": "Film \(movieID)"])
        }
        let rig = try makeStoreRig(label: "cap", transport: transport)
        defer { cleanup(rig.root, rig.store, rig.library) }

        await rig.resolver.setFilmCollectionEnrichmentCap(2)
        for movieID in ["801", "802", "803", "804"] {
            try storeOnlineMovieMatch(store: rig.store, now: rig.clock.now(), key: "film\(movieID)|2020", providerID: movieID, title: "Film \(movieID)", year: 2020)
        }

        let r1 = await rig.resolver.enrichFilmCollectionIfNeeded(forKey: "film801|2020")
        let r2 = await rig.resolver.enrichFilmCollectionIfNeeded(forKey: "film802|2020")
        let r3 = await rig.resolver.enrichFilmCollectionIfNeeded(forKey: "film803|2020")
        let r4 = await rig.resolver.enrichFilmCollectionIfNeeded(forKey: "film804|2020")

        #expect(r1 == .storedNoCollection)
        #expect(r2 == .storedNoCollection)
        #expect(r3 == .skippedCapReached)
        #expect(r4 == .skippedCapReached)
        #expect(await rig.resolver.filmCollectionEnrichmentsUsed() == 2)
        #expect((await transport.requests).map(\.path) == ["/3/movie/801", "/3/movie/802"])
    }

    @Test func lowestPriorityYieldsToInteractiveAndBackground() async throws {
        actor GatedTransport: ArtworkTransport {
            private var holdFirst = true
            private var firstEntered: CheckedContinuation<Void, Never>?
            private var releaseFirst: CheckedContinuation<Void, Never>?
            private var entered = false
            private(set) var order: [String] = []

            func waitForBlocker() async {
                if entered { return }
                await withCheckedContinuation { firstEntered = $0 }
            }

            func releaseBlocker() {
                releaseFirst?.resume()
                releaseFirst = nil
            }

            func send(_ request: ArtworkHTTPRequest) async throws -> ArtworkHTTPResponse {
                if holdFirst {
                    holdFirst = false
                    entered = true
                    firstEntered?.resume()
                    firstEntered = nil
                    await withCheckedContinuation { releaseFirst = $0 }
                    return ArtworkHTTPResponse(status: 200, body: Data())
                }
                order.append(request.url.path)
                return ArtworkHTTPResponse(status: 200, body: Data())
            }
        }

        let transport = GatedTransport()
        let queue = ArtworkRequestQueue(
            transport: transport,
            clock: FakeArtworkClock(),
            minimumInterval: 0,
            tmdbMinimumInterval: 0,
            maximumInFlight: 1
        )
        func req(_ path: String, priority: ArtworkRequestPriority) -> ArtworkHTTPRequest {
            ArtworkHTTPRequest(
                service: .tmdb,
                url: URL(string: "https://api.themoviedb.org\(path)")!,
                priority: priority
            )
        }

        let blockerTask = Task { try? await queue.send(req("/3/movie/1", priority: .background)) }
        await transport.waitForBlocker()

        // Enqueue lowest first, then background, then interactive while the single slot is held.
        let lowestTask = Task { try? await queue.send(req("/3/movie/lowest", priority: .lowest)) }
        try await Task.sleep(for: .milliseconds(25))
        let backgroundTask = Task { try? await queue.send(req("/3/movie/background", priority: .background)) }
        try await Task.sleep(for: .milliseconds(25))
        let interactiveTask = Task { try? await queue.send(req("/3/movie/interactive", priority: .interactive)) }
        try await Task.sleep(for: .milliseconds(25))

        await transport.releaseBlocker()
        await blockerTask.value
        await interactiveTask.value
        await backgroundTask.value
        await lowestTask.value

        #expect(await transport.order == ["/3/movie/interactive", "/3/movie/background", "/3/movie/lowest"])
    }

    @Test func noCollectionIsStoredAndRecheckedOnlyAfter30Days() async throws {
        // d4-refute #3: "checked, no collection" avoids per-launch request storms and rechecks after 30 days.
        let transport = CollectionTestTransport()
        await transport.setRoute("/3/movie/710", json: [
            "id": 710,
            "title": "孤屿灯影",
            "release_date": "2019-03-01",
            "belongs_to_collection": NSNull()
        ])
        let rig = try makeStoreRig(label: "no-col-30d", transport: transport)
        defer { cleanup(rig.root, rig.store, rig.library) }

        try storeOnlineMovieMatch(store: rig.store, now: rig.clock.now(), evidenceTTL: 90 * 86_400, key: "孤屿灯影|2019", providerID: "710", title: "孤屿灯影", year: 2019)

        let first = await rig.resolver.enrichFilmCollectionIfNeeded(forKey: "孤屿灯影|2019")
        #expect(first == .storedNoCollection)
        let stored = try #require(rig.store.filmCollectionMember(provider: "tmdb", media: "movie", memberID: "710"))
        #expect(!stored.hasCollection && stored.collectionID.isEmpty)

        // Day 29: still fresh -> 0 requests.
        rig.clock.advance(days: 29)
        await transport.clearRequests()
        let day29 = await rig.resolver.enrichFilmCollectionIfNeeded(forKey: "孤屿灯影|2019")
        #expect(day29 == .skippedAlreadyFresh)
        #expect((await transport.requests).isEmpty)

        // Day 31: expired -> rechecked, now belongs to a collection.
        rig.clock.advance(days: 2)
        await transport.setRoute("/3/movie/710", json: [
            "id": 710,
            "title": "孤屿灯影",
            "release_date": "2019-03-01",
            "belongs_to_collection": ["id": 9010, "name": "孤屿系列"]
        ])
        await transport.setRoute("/3/collection/9010", json: [
            "id": 9010,
            "name": "孤屿系列",
            "parts": [
                ["id": 710, "title": "孤屿灯影", "release_date": "2019-03-01"],
                ["id": 711, "title": "孤屿灯影 2", "release_date": "2024-03-01"]
            ]
        ])
        let day31 = await rig.resolver.enrichFilmCollectionIfNeeded(forKey: "孤屿灯影|2019")
        #expect(day31 == .storedCollection(collectionID: "9010", partCount: 2))
        #expect(rig.store.filmCollectionMember(provider: "tmdb", media: "movie", memberID: "710")?.collectionID == "9010")
    }

    @Test func offlineNoKeyAndFailedFetchStoreNothing() async throws {
        let transport = CollectionTestTransport()
        // 1. HTTP 500 failure -> unknown, nothing written.
        await transport.setFailing("/3/movie/720", fails: true)
        let rig = try makeStoreRig(label: "errors", transport: transport)
        defer { cleanup(rig.root, rig.store, rig.library) }
        try storeOnlineMovieMatch(store: rig.store, now: rig.clock.now(), key: "failfilm|2020", providerID: "720", title: "Fail Film", year: 2020)

        let httpFail = await rig.resolver.enrichFilmCollectionIfNeeded(forKey: "failfilm|2020")
        #expect(httpFail == .unknown)
        #expect(rig.store.filmCollectionMember(provider: "tmdb", media: "movie", memberID: "720") == nil)

        // 2. Offline network error -> unknown, nothing written.
        await transport.setFailing("/3/movie/720", fails: false)
        await transport.setOffline(true)
        let offline = await rig.resolver.enrichFilmCollectionIfNeeded(forKey: "failfilm|2020")
        #expect(offline == .unknown)
        #expect(rig.store.filmCollectionMember(provider: "tmdb", media: "movie", memberID: "720") == nil)

        // 3. Collection fetch failure after movie succeeded -> unknown, nothing written.
        await transport.setOffline(false)
        await transport.setRoute("/3/movie/721", json: [
            "id": 721,
            "title": "Partial Fail",
            "belongs_to_collection": ["id": 9021, "name": "Partial Collection"]
        ])
        await transport.setFailing("/3/collection/9021", fails: true)
        try storeOnlineMovieMatch(store: rig.store, now: rig.clock.now(), key: "partialfail|2020", providerID: "721", title: "Partial Fail", year: 2020)
        let colFail = await rig.resolver.enrichFilmCollectionIfNeeded(forKey: "partialfail|2020")
        #expect(colFail == .unknown)
        #expect(rig.store.filmCollectionMember(provider: "tmdb", media: "movie", memberID: "721") == nil)

        // 4. No TMDB API key -> unknown, 0 HTTP requests, nothing written.
        let noKeyTransport = CollectionTestTransport()
        let noKeyRig = try makeStoreRig(label: "nokey", transport: noKeyTransport, hasTMDBKey: false)
        defer { cleanup(noKeyRig.root, noKeyRig.store, noKeyRig.library) }
        try storeOnlineMovieMatch(store: noKeyRig.store, now: noKeyRig.clock.now(), key: "nokeyfilm|2020", providerID: "722", title: "No Key Film", year: 2020)
        let noKey = await noKeyRig.resolver.enrichFilmCollectionIfNeeded(forKey: "nokeyfilm|2020")
        #expect(noKey == .unknown)
        #expect((await noKeyTransport.requests).isEmpty)
        #expect(noKeyRig.store.filmCollectionMember(provider: "tmdb", media: "movie", memberID: "722") == nil)
    }

    @Test func bangumiTVMazeAndTVMatchesAreNeverAsked() async throws {
        // d4-refute #12: Bangumi and TVmaze matches (and TV entries) are never asked for film collections.
        let transport = CollectionTestTransport()
        let rig = try makeStoreRig(label: "providers", transport: transport)
        defer { cleanup(rig.root, rig.store, rig.library) }

        try storeOnlineMovieMatch(store: rig.store, now: rig.clock.now(), key: "bgmfilm|2020", provider: "bangumi", providerID: "301", title: "晴空物语", year: 2020)
        try storeOnlineMovieMatch(store: rig.store, now: rig.clock.now(), key: "tvmazefilm|2020", provider: "tvmaze", providerID: "302", title: "Sky Tale", year: 2020)
        try storeOnlineMovieMatch(store: rig.store, now: rig.clock.now(), key: "tvshow|2020", provider: "tmdb", providerID: "303", title: "时轨之门", year: 2020, media: .tv)

        #expect(await rig.resolver.enrichFilmCollectionIfNeeded(forKey: "bgmfilm|2020") == .skippedIneligible)
        #expect(await rig.resolver.enrichFilmCollectionIfNeeded(forKey: "tvmazefilm|2020") == .skippedIneligible)
        #expect(await rig.resolver.enrichFilmCollectionIfNeeded(forKey: "tvshow|2020") == .skippedIneligible)
        #expect((await transport.requests).isEmpty)
        #expect(rig.store.allFilmCollectionMembers().isEmpty)
    }

    @Test func historyOffWritesNothingAndDetailPageWriteThroughStoresCollection() async throws {
        let transport = CollectionTestTransport()
        await transport.setRoute("/3/movie/730", json: [
            "id": 730,
            "title": "雾港的回声",
            "original_language": "zh",
            "release_date": "1995-05-12",
            "overview": "海雾中的约定。",
            "belongs_to_collection": ["id": 9030, "name": "雾港的回声三部曲"],
            "credits": ["cast": [], "crew": []]
        ])
        await transport.setRoute("/3/collection/9030", json: [
            "id": 9030,
            "name": "雾港的回声三部曲",
            "parts": [
                ["id": 730, "title": "雾港的回声", "release_date": "1995-05-12"],
                ["id": 731, "title": "灯塔的约定", "release_date": "2004-06-18"]
            ]
        ])
        await transport.setRoute("/3/movie/732", json: [
            "id": 732,
            "title": "独行旅人",
            "original_language": "zh",
            "release_date": "2020-01-01",
            "overview": "没有续集的单部电影。",
            "credits": ["cast": [], "crew": []]
        ])

        let rig = try makeStoreRig(label: "write-through", transport: transport)
        defer { cleanup(rig.root, rig.store, rig.library) }
        try storeOnlineMovieMatch(store: rig.store, now: rig.clock.now(), key: "雾港的回声|1995", providerID: "730", title: "雾港的回声", year: 1995)
        try storeOnlineMovieMatch(store: rig.store, now: rig.clock.now(), key: "独行旅人|2020", providerID: "732", title: "独行旅人", year: 2020)

        // History off: resolver writes nothing and sends 0 requests.
        await rig.resolver.setRecordsHistory(false)
        #expect(await rig.resolver.enrichFilmCollectionIfNeeded(forKey: "雾港的回声|1995") == .skippedIneligible)
        #expect((await transport.requests).isEmpty)
        #expect(rig.store.allFilmCollectionMembers().isEmpty)

        // Detail page write-through with history on writes both collection and no-collection rows.
        await rig.resolver.setRecordsHistory(true)
        var discoveredCallbacks = 0
        let detailService = FlayerTitleDetailService(
            reader: .init(databaseURL: rig.library.databaseURL, fileExists: { _ in true }),
            store: rig.store,
            posters: FlayerPosterStore(artworkStore: rig.store, resolver: nil, isPassive: true),
            online: rig.online,
            allowsMatching: { true },
            recordsHistory: { true },
            isPassive: false,
            now: { [clock = rig.clock] in clock.now() }
        )
        detailService.onFilmCollectionDiscovered = { discoveredCallbacks += 1 }

        let title730 = HomeFixtures.title("雾港的回声 (1995).mkv")
        for await _ in detailService.titleDetails(for: title730, language: "zh-Hans") {}
        await detailService.waitForFilmCollectionWriteThroughs()

        #expect(discoveredCallbacks == 1)
        #expect(rig.store.filmCollectionMember(provider: "tmdb", media: "movie", memberID: "730")?.collectionID == "9030")
        #expect(rig.store.filmCollectionMember(provider: "tmdb", media: "movie", memberID: "731")?.releaseDate == "2004-06-18")

        let title732 = HomeFixtures.title("独行旅人 (2020).mkv")
        for await _ in detailService.titleDetails(for: title732, language: "zh-Hans") {}
        await detailService.waitForFilmCollectionWriteThroughs()

        let noCol = try #require(rig.store.filmCollectionMember(provider: "tmdb", media: "movie", memberID: "732"))
        #expect(!noCol.hasCollection)
    }

    // MARK: 2. Storage, 0.6.2 compatibility, clear paths & single-SQL Home reader

    @Test func additiveTableKeepsSchemaVersionThreeAnd062Compatibility() throws {
        let root = try ArtworkTestSupport.scratchFolder("col-compat")
        defer { try? FileManager.default.removeItem(at: root) }
        let dbURL = root.appendingPathComponent("library.sqlite")

        // Build a 0.6.2-era version-3 database without `film_collection_member`.
        let legacy = try SQLiteDatabase(path: dbURL.path)
        try legacy.execute(MediaLibrary.baseSchema)
        try legacy.execute(MediaLibrary.v2Schema)
        try legacy.execute(ArtworkSchema.statements)
        legacy.userVersion = 3
        try legacy.run("""
            INSERT INTO artwork (title_key, source, provider, provider_id, file, file_size, width, height, source_stamp, fetched_at, user_locked, last_used_at)
            VALUES ('harborecho|1995', 'online', 'tmdb', '701', 'poster.jpg', 100, 300, 450, 'on', 1000, 0, 1000)
            """)
        #expect(!legacy.tableExists("film_collection_member"))
        legacy.close()

        // Open in 0.7.0: additive table created, user_version remains 3, NO column added to artwork.
        let library = MediaLibrary(databaseURL: dbURL)
        defer { library.close() }
        let db = try #require(library.database)
        #expect(MediaLibrary.schemaVersion == 3 && db.userVersion == 3)
        #expect(db.tableExists("film_collection_member"))
        #expect(!db.columnExists("collection_id", in: "artwork"))

        let store = try #require(library.artworkStore)
        try store.saveFilmCollectionMembers([
            FilmCollectionMemberRecord(memberID: "701", collectionID: "9001", collectionName: "雾港的回声三部曲", releaseDate: "1995-05-12", checkedAt: Date())
        ], persistHistory: true)
        #expect(store.filmCollectionMember(provider: "tmdb", media: "movie", memberID: "701")?.collectionID == "9001")

        // A 0.6.2 query over `artwork` still succeeds and returns the original row untouched.
        let rows062 = try db.query("SELECT title_key, source, provider, provider_id FROM artwork WHERE title_key = 'harborecho|1995'")
        #expect(rows062.count == 1 && rows062[0]["provider_id"]?.stringValue == "701")
    }

    @Test func clearPathsAndPurgeExpiredRemoveFilmCollectionData() throws {
        // d4-refute #4: every automatic-data clear path and "clear history and library" must wipe `film_collection_member`.
        let rig = try makeStoreRig(label: "clears")
        defer { cleanup(rig.root, rig.store, rig.library) }

        func seed() throws {
            try rig.store.saveFilmCollectionMembers([
                FilmCollectionMemberRecord(memberID: "701", collectionID: "9001", collectionName: "雾港的回声三部曲", releaseDate: "1995-05-12", checkedAt: rig.clock.now()),
                FilmCollectionMemberRecord(memberID: "799", collectionID: "", collectionName: "", releaseDate: "", checkedAt: rig.clock.now())
            ], persistHistory: true)
            #expect(rig.store.allFilmCollectionMembers().count == 2)
        }

        try seed()
        rig.store.clearCache()
        #expect(rig.store.allFilmCollectionMembers().isEmpty)

        try seed()
        _ = rig.store.clearOnlineArtwork()
        #expect(rig.store.allFilmCollectionMembers().isEmpty)

        try seed()
        try rig.store.clearAutomatic()
        #expect(rig.store.allFilmCollectionMembers().isEmpty)

        try seed()
        rig.library.clearHistory()
        #expect(rig.store.allFilmCollectionMembers().isEmpty)

        // Expiry: no-collection expires after 30d; a confirmed collection remains available offline even after its refresh deadline.
        try seed()
        rig.clock.advance(days: 31)
        _ = rig.store.purgeExpired()
        #expect(rig.store.filmCollectionMember(provider: "tmdb", media: "movie", memberID: "799") == nil)
        #expect(rig.store.filmCollectionMember(provider: "tmdb", media: "movie", memberID: "701") != nil)

        rig.clock.advance(days: 60)
        _ = rig.store.purgeExpired()
        #expect(rig.store.allFilmCollectionMembers().map(\.memberID) == ["701"])
    }

    @Test func homeReaderSingleSQLJoinsArtworkAndOnlineMatchCacheAndRespectsLocksAndMedia() throws {
        // Covers d4-refute #2 (user image + oc), #5 (offline trimCache -> oc), #7 (lockMatch outside collection -> no stale fallback), #13 (1 SQL).
        let rig = try makeStoreRig(label: "reader-join")
        defer { cleanup(rig.root, rig.store, rig.library) }
        let now = rig.clock.now()

        let p1 = rig.root.appendingPathComponent("Harbor Echo (1995).mkv").path
        let p2 = rig.root.appendingPathComponent("Lantern Pier (2004).mkv").path
        let p3 = rig.root.appendingPathComponent("Homeward (2013).mkv").path
        let pTV = rig.root.appendingPathComponent("Harbor TV S01E01.mkv").path
        for p in [p1, p2, p3, pTV] { try Data([1]).write(to: URL(fileURLWithPath: p)) }

        _ = try insertFilmMedia(library: rig.library, store: rig.store, path: p1, title: "Harbor Echo", year: 1995, seriesKey: "harborecho|1995", lastPlayed: now)
        _ = try insertFilmMedia(library: rig.library, store: rig.store, path: p2, title: "Lantern Pier", year: 2004, seriesKey: "lanternpier|2004", lastPlayed: now.addingTimeInterval(-60))
        _ = try insertFilmMedia(library: rig.library, store: rig.store, path: p3, title: "Homeward", year: 2013, seriesKey: "homeward|2013", lastPlayed: now.addingTimeInterval(-120))
        // TV series sharing numeric provider_id "701" must NEVER join the movie collection row.
        let tvURL = URL(fileURLWithPath: pTV)
        rig.library.noteOpened(source: MediaSource(url: tvURL, kind: .file, title: "Harbor TV S01E01"))
        let tvID = try #require(rig.library.item(for: tvURL)).id
        var tvIdentity = MediaIdentityRecord(mediaID: tvID, parsed: MediaTitleParser.parse(url: tvURL), source: .nfo)
        tvIdentity.title = "Harbor TV"
        tvIdentity.year = nil
        tvIdentity.season = 1
        tvIdentity.episode = 1
        tvIdentity.kind = .episode
        tvIdentity.guess = .series
        tvIdentity.seriesKey = "harbortv"
        try rig.store.saveIdentity(tvIdentity)

        try storeOnlineMovieMatch(store: rig.store, now: rig.clock.now(), key: "harborecho|1995", providerID: "701", title: "雾港的回声", year: 1995)
        try storeOnlineMovieMatch(store: rig.store, now: rig.clock.now(), key: "lanternpier|2004", providerID: "702", title: "灯塔的约定", year: 2004)
        try storeOnlineMovieMatch(store: rig.store, now: rig.clock.now(), key: "homeward|2013", providerID: "703", title: "归航", year: 2013)
        try storeOnlineMovieMatch(store: rig.store, now: rig.clock.now(), key: "harbortv", providerID: "701", title: "雾港剧集", year: 2020, media: .tv)

        try rig.store.saveFilmCollectionMembers([
            FilmCollectionMemberRecord(memberID: "701", collectionID: "9001", collectionName: "雾港的回声三部曲", releaseDate: "1995-05-12", checkedAt: now),
            FilmCollectionMemberRecord(memberID: "702", collectionID: "9001", collectionName: "雾港的回声三部曲", releaseDate: "2004-06-18", checkedAt: now),
            FilmCollectionMemberRecord(memberID: "703", collectionID: "9001", collectionName: "雾港的回声三部曲", releaseDate: "2013-07-04", checkedAt: now)
        ], persistHistory: true)

        // Part 2 gets a custom user image (artwork.source = 'user', empty provider_id) -> setUserImage binds the movie identity to the selected file (d4-refute #2).
        let customImg = try ArtworkImageNormalizer.normalize(ArtworkTestSupport.jpeg(width: 400, height: 600, seed: 12))
        try rig.store.setUserImage(customImg, key: "lanternpier|2004")

        // Part 1's automatic artwork row is deleted (simulating trimCache/purgeExpired offline) -> online_match_cache keeps it joined (d4-refute #5).
        try rig.library.database?.run("DELETE FROM artwork WHERE title_key = 'harborecho|1995'")

        // Part 3 is hand-matched to movie 999 outside the collection -> MUST NOT fall back to old oc 703 (d4-refute #7).
        try rig.store.lockMatch(
            key: "homeward|2013",
            provider: "tmdb",
            providerID: "999",
            contentFacts: PosterContentFacts(media: .movie, genreIDs: []),
            matchedTitle: "独立纪录片",
            matchedYear: 2013
        )

        let reader = HomeLibraryReader(databaseURL: rig.library.databaseURL, now: { [clock = rig.clock] in clock.now() })
        let rows = reader.rows()
        #expect(reader.queryCount == 1, "Home reader must stay ONE SQL statement")

        let byKey = Dictionary(uniqueKeysWithValues: rows.compactMap { row -> (String, HomeMediaRow)? in
            guard let k = row.identity?.seriesKey else { return nil }
            return (k, row)
        })
        #expect(byKey["harborecho|1995"]?.filmCollection?.collectionID == "9001", "trimmed artwork falls back through online_match_cache")
        #expect(byKey["lanternpier|2004"]?.filmCollection?.collectionID == "9001", "user image keeps collection via file-bound fold_entry")
        #expect(byKey["lanternpier|2004"]?.identity?.userLocked == true)
        #expect(byKey["lanternpier|2004"]?.identity?.artworkSource == .user)
        #expect(byKey["homeward|2013"]?.filmCollection == nil, "hand-match outside collection immediately leaves collection")
        #expect(byKey["harbortv"]?.filmCollection == nil, "TV match with same numeric ID never joins movie collection")
        let oldRows = try #require(rig.library.database).query(Self.home062SQL, [.integer(1000)])
        let oldMedia = Set(oldRows.compactMap { $0["i_series_key"]?.stringValue })
        #expect(oldMedia.contains("harborecho|1995") && oldMedia.contains("lanternpier|2004"))
        #expect(oldRows.allSatisfy { $0["fc_collection_id"] == nil })

    }

    // MARK: 3. Home fold rules (F4 + d4-refute #1, #2, #6, #8, #10, #13)

    @Test func f4FoldsTwoDistinctFilmsWhileTwoCopiesOfOneFilmStayPlainFilm() throws {
        // F4 shape + d4-refute #6: Pass 3 merges 2 copies of part 1, Pass 4 folds part 1 + part 2 into one collection tile.
        let builder = HomeModelBuilder(fileExists: { _ in true }, acceptsRemote: { _ in true })
        let col701 = HomeFilmCollection(provider: "tmdb", memberID: "701", collectionID: "9001", collectionName: "雾港的回声三部曲", releaseDate: "1995-05-12")
        let col702 = HomeFilmCollection(provider: "tmdb", memberID: "702", collectionID: "9001", collectionName: "雾港的回声三部曲", releaseDate: "2004-06-18")

        let copy1 = makeFilmRow(id: 1, path: "/Volumes/Drive/Movies/Harbor Echo (1995).mkv", key: "harborecho|1995", title: "Harbor Echo", year: 1995, daysAgo: 3, providerID: "701", matchedTitle: "雾港的回声", collection: col701)
        let copy2 = makeFilmRow(id: 2, path: "/Volumes/Drive/Movies/雾港的回声 (1995) 4K.mkv", key: "雾港的回声|1995", title: "雾港的回声", year: 1995, daysAgo: 2, providerID: "701", matchedTitle: "雾港的回声", collection: col701)
        let part2 = makeFilmRow(id: 3, path: "/Volumes/Drive/Movies/灯塔的约定 (2004).mkv", key: "灯塔的约定|2004", title: "灯塔的约定", year: 2004, daysAgo: 1, providerID: "702", matchedTitle: "灯塔的约定", collection: col702)

        // Two copies of one film only -> stays a plain film tile (not a collection).
        let singleModel = builder.build(rows: [copy2, copy1])
        #expect(singleModel.allTitles.count == 1)
        let plainTile = try #require(singleModel.allTitles.first)
        #expect(!plainTile.isCollection)
        #expect(plainTile.kind == .film && plainTile.caption == .year(1995))
        #expect(Set(plainTile.mediaIDs) == [1, 2])

        // Two distinct films (3 files across 3 keys) -> ONE collection tile with 2 parts.
        let colModel = builder.build(rows: [part2, copy2, copy1])
        #expect(colModel.allTitles.count == 1)
        let tile = try #require(colModel.allTitles.first)
        #expect(tile.isCollection)
        #expect(tile.kind == .film)
        #expect(tile.displayTitle == "雾港的回声三部曲")
        #expect(tile.collectionID == "9001")
        #expect(tile.collectionName == "雾港的回声三部曲")
        #expect(tile.collectionPartCount == 2)
        #expect(tile.caption == .collection(count: 2))
        #expect(tile.memberFilms.count == 2)
        #expect(tile.memberFilms[0].title.mediaIDs.count == 2, "two copies of part 1 stay merged inside part 1")
        #expect(tile.memberFilms[1].title.mediaIDs == [3])
        // Real part key (never synthetic like "collection:9001").
        #expect(tile.key == tile.memberFilms[0].title.key)
        #expect(!tile.key.hasPrefix("collection:"))
        #expect(Set(tile.allMediaIDsWithFilms) == [1, 2, 3])
    }

    @Test func standalonePlacementSkipsFoldAndOffersRestore() throws {
        // d4-refute #1: film with media_placement.role = standalone is never folded and exposes canRestoreCollectionMembership.
        let builder = HomeModelBuilder(fileExists: { _ in true }, acceptsRemote: { _ in true })
        let col701 = HomeFilmCollection(provider: "tmdb", memberID: "701", collectionID: "9001", collectionName: "雾港的回声三部曲", releaseDate: "1995-05-12")
        let col702 = HomeFilmCollection(provider: "tmdb", memberID: "702", collectionID: "9001", collectionName: "雾港的回声三部曲", releaseDate: "2004-06-18")
        let p2Path = "/Volumes/Drive/Movies/灯塔的约定 (2004).mkv"

        let rows = [
            makeFilmRow(id: 1, path: "/Volumes/Drive/Movies/雾港的回声 (1995).mkv", key: "雾港的回声|1995", title: "雾港的回声", year: 1995, daysAgo: 2, providerID: "701", matchedTitle: "雾港的回声", collection: col701),
            makeFilmRow(id: 2, path: p2Path, key: "灯塔的约定|2004", title: "灯塔的约定", year: 2004, daysAgo: 1, providerID: "702", matchedTitle: "灯塔的约定", collection: col702,
                        placement: MediaPlacementRecord(path: p2Path, role: .standalone))
        ]
        let model = builder.build(rows: rows)
        #expect(model.allTitles.count == 2)
        #expect(model.allTitles.allSatisfy { !$0.isCollection })
        let standalone = try #require(model.allTitles.first(where: { $0.key == "灯塔的约定|2004" }))
        #expect(standalone.hasStandalonePlacement)
        #expect(standalone.collectionID == "9001")
        #expect(standalone.canRestoreCollectionMembership)
        let other = try #require(model.allTitles.first(where: { $0.key == "雾港的回声|1995" }))
        #expect(!other.canRestoreCollectionMembership)
    }

    @Test func displayPartPrefersUserLockedOrUserImageIndependentOfPlayOrder() throws {
        // d4-refute #2: user-locked or user-image part wins tile key & poster; play order never decides.
        let builder = HomeModelBuilder(fileExists: { _ in true }, acceptsRemote: { _ in true })
        let col701 = HomeFilmCollection(provider: "tmdb", memberID: "701", collectionID: "9001", collectionName: "雾港的回声三部曲", releaseDate: "1995-05-12")
        let col702 = HomeFilmCollection(provider: "tmdb", memberID: "702", collectionID: "9001", collectionName: "雾港的回声三部曲", releaseDate: "2004-06-18")
        let col703 = HomeFilmCollection(provider: "tmdb", memberID: "703", collectionID: "9001", collectionName: "雾港的回声三部曲", releaseDate: "2013-07-04")

        for (d1, d2, d3) in [(1.0, 5.0, 2.0), (5.0, 1.0, 2.0), (3.0, 4.0, 0.5)] {
            // Part 2 has custom user image -> always wins tile key regardless of play order.
            let withUserImage = [
                makeFilmRow(id: 1, path: "/Movies/1.mkv", key: "雾港的回声|1995", title: "雾港的回声", year: 1995, daysAgo: d1, providerID: "701", matchedTitle: "雾港的回声", collection: col701),
                makeFilmRow(id: 2, path: "/Movies/2.mkv", key: "灯塔的约定|2004", title: "灯塔的约定", year: 2004, daysAgo: d2, providerID: "702", matchedTitle: "灯塔的约定", userLocked: true, artworkSource: .user, collection: col702),
                makeFilmRow(id: 3, path: "/Movies/3.mkv", key: "归航|2013", title: "归航", year: 2013, daysAgo: d3, providerID: "703", matchedTitle: "归航", collection: col703)
            ].sorted { $0.lastPlayed > $1.lastPlayed }
            let tileLocked = try #require(builder.build(rows: withUserImage).allTitles.first)
            #expect(tileLocked.key == "灯塔的约定|2004")
            #expect(tileLocked.isUserLocked)

            // None locked -> earliest release date (part 1) always wins regardless of play order.
            let noneLocked = [
                makeFilmRow(id: 1, path: "/Movies/1.mkv", key: "雾港的回声|1995", title: "雾港的回声", year: 1995, daysAgo: d1, providerID: "701", matchedTitle: "雾港的回声", collection: col701),
                makeFilmRow(id: 2, path: "/Movies/2.mkv", key: "灯塔的约定|2004", title: "灯塔的约定", year: 2004, daysAgo: d2, providerID: "702", matchedTitle: "灯塔的约定", collection: col702),
                makeFilmRow(id: 3, path: "/Movies/3.mkv", key: "归航|2013", title: "归航", year: 2013, daysAgo: d3, providerID: "703", matchedTitle: "归航", collection: col703)
            ].sorted { $0.lastPlayed > $1.lastPlayed }
            let tileAuto = try #require(builder.build(rows: noneLocked).allTitles.first)
            #expect(tileAuto.key == "雾港的回声|1995")
            #expect(!tileAuto.isUserLocked)
        }
    }

    @Test func collectionUnfinishedFinishedTargetPartProgressAndLastPlayed() throws {
        // Decision §5 + d4-refute #8: half-watched part surfaces in 接着看 with newest part's lastPlayed,
        // earlier-watched/later-unwatched shows watched/owned progress, all watched is finished, later-only watched is not unfinished.
        let builder = HomeModelBuilder(fileExists: { _ in true }, acceptsRemote: { _ in true })
        let col701 = HomeFilmCollection(provider: "tmdb", memberID: "701", collectionID: "9001", collectionName: "雾港的回声三部曲", releaseDate: "1995-05-12")
        let col702 = HomeFilmCollection(provider: "tmdb", memberID: "702", collectionID: "9001", collectionName: "雾港的回声三部曲", releaseDate: "2004-06-18")

        // Case A: part 1 finished (played 5d ago), part 2 resumable at 40% (played 1d ago).
        let caseARows = [
            makeFilmRow(id: 2, path: "/Movies/2.mkv", key: "灯塔的约定|2004", title: "灯塔的约定", year: 2004, daysAgo: 1, duration: 6000, resumePosition: 2400, watched: false, providerID: "702", matchedTitle: "灯塔的约定", collection: col702),
            makeFilmRow(id: 1, path: "/Movies/1.mkv", key: "雾港的回声|1995", title: "雾港的回声", year: 1995, daysAgo: 5, duration: 6000, resumePosition: 0, watched: true, providerID: "701", matchedTitle: "雾港的回声", collection: col701)
        ]
        let modelA = builder.build(rows: caseARows)
        let tileA = try #require(modelA.allTitles.first)
        #expect(tileA.isUnfinished && !tileA.isFinished)
        #expect(modelA.hero?.key == tileA.key, "sole unfinished collection becomes the hero")
        #expect(tileA.resumeItem.id == 2)
        #expect(abs(tileA.progress - 0.4) < 0.001)
        #expect(tileA.collectionTargetPartTitle == "灯塔的约定")
        #expect(tileA.metaLine.hasPrefix("合集 · 灯塔的约定"))
        #expect(tileA.lastPlayed == caseARows[0].lastPlayed)

        // When a newer unfinished title occupies the hero, the half-watched collection appears in 接着看 (d4-refute #8).
        let newerHero = makeFilmRow(id: 99, path: "/Movies/Newest (2025).mkv", key: "newest|2025", title: "Newest", year: 2025, daysAgo: 0.1, duration: 6000, resumePosition: 1000, watched: false, providerID: "999", matchedTitle: "Newest", collection: nil)
        let modelWithHero = builder.build(rows: [newerHero] + caseARows)
        #expect(modelWithHero.hero?.key == "newest|2025")
        #expect(modelWithHero.continueWatching.map(\.key) == [tileA.key])

        // Case B: part 1 finished, part 2 unwatched (none resumable) -> unfinished, target = part 2, progress = 1/2.
        let caseBRows = [
            makeFilmRow(id: 1, path: "/Movies/1.mkv", key: "雾港的回声|1995", title: "雾港的回声", year: 1995, daysAgo: 1, duration: 6000, resumePosition: 0, watched: true, providerID: "701", matchedTitle: "雾港的回声", collection: col701),
            makeFilmRow(id: 2, path: "/Movies/2.mkv", key: "灯塔的约定|2004", title: "灯塔的约定", year: 2004, daysAgo: 3, duration: 6000, resumePosition: 0, watched: false, providerID: "702", matchedTitle: "灯塔的约定", collection: col702)
        ]
        let tileB = try #require(builder.build(rows: caseBRows).allTitles.first)
        #expect(tileB.isUnfinished && !tileB.isFinished)
        #expect(tileB.resumeItem.id == 2)
        #expect(tileB.collectionTargetPartTitle == "灯塔的约定")
        #expect(abs(tileB.progress - 0.5) < 0.001)

        // Case C: all parts watched -> finished.
        let caseCRows = [
            makeFilmRow(id: 1, path: "/Movies/1.mkv", key: "雾港的回声|1995", title: "雾港的回声", year: 1995, daysAgo: 2, duration: 6000, resumePosition: 0, watched: true, providerID: "701", matchedTitle: "雾港的回声", collection: col701),
            makeFilmRow(id: 2, path: "/Movies/2.mkv", key: "灯塔的约定|2004", title: "灯塔的约定", year: 2004, daysAgo: 1, duration: 6000, resumePosition: 0, watched: true, providerID: "702", matchedTitle: "灯塔的约定", collection: col702)
        ]
        let tileC = try #require(builder.build(rows: caseCRows).allTitles.first)
        #expect(tileC.isFinished && !tileC.isUnfinished)
        #expect(tileC.progress == 1)

        // Case D: part 2 watched, part 1 unwatched (none resumable) -> not unfinished, not finished, progress 0.
        let caseDRows = [
            makeFilmRow(id: 2, path: "/Movies/2.mkv", key: "灯塔的约定|2004", title: "灯塔的约定", year: 2004, daysAgo: 1, duration: 6000, resumePosition: 0, watched: true, providerID: "702", matchedTitle: "灯塔的约定", collection: col702),
            makeFilmRow(id: 1, path: "/Movies/1.mkv", key: "雾港的回声|1995", title: "雾港的回声", year: 1995, daysAgo: 2, duration: 6000, resumePosition: 0, watched: false, providerID: "701", matchedTitle: "雾港的回声", collection: col701)
        ]
        let tileD = try #require(builder.build(rows: caseDRows).allTitles.first)
        #expect(!tileD.isUnfinished && !tileD.isFinished)
        #expect(tileD.progress == 0)
    }

    @Test func ordinarySingleFilmsStayUnchanged() throws {
        // d4-refute #13: ordinary library with single films and no shared collection is unchanged.
        let builder = HomeModelBuilder(fileExists: { _ in true }, acceptsRemote: { _ in true })
        let rows = [
            makeFilmRow(id: 1, path: "/Movies/Solo A (2020).mkv", key: "soloa|2020", title: "Solo A", year: 2020, daysAgo: 1, providerID: "11", matchedTitle: "Solo A", collection: nil),
            makeFilmRow(id: 2, path: "/Movies/Solo B (2021).mkv", key: "solob|2021", title: "Solo B", year: 2021, daysAgo: 2, providerID: "12", matchedTitle: "Solo B", collection: nil)
        ]
        let model = builder.build(rows: rows)
        #expect(model.allTitles.count == 2)
        #expect(model.allTitles.allSatisfy { !$0.isCollection && $0.kind == .film })
    }

    // MARK: 4. Home actions (removeFromRecent, keepOutOfCollection, restoreAutomatic) & Detail page

    @Test func removeFromRecentKeepOutAndRestoreAutomaticWorkEndToEnd() async throws {
        // Covers d4-refute #1, #10 and UI spec §6.
        let rig = try makeStoreRig(label: "home-actions")
        defer { cleanup(rig.root, rig.store, rig.library) }
        let libStore = try #require(rig.library.artworkStore)
        let now = Date()

        let f1 = rig.root.appendingPathComponent("雾港的回声 (1995).mkv")
        let f2 = rig.root.appendingPathComponent("灯塔的约定 (2004).mkv")
        try Data([1]).write(to: f1)
        try Data([2]).write(to: f2)

        _ = try insertFilmMedia(library: rig.library, store: libStore, path: f1.path, title: "雾港的回声", year: 1995, seriesKey: "雾港的回声|1995", lastPlayed: now.addingTimeInterval(-60))
        _ = try insertFilmMedia(library: rig.library, store: libStore, path: f2.path, title: "灯塔的约定", year: 2004, seriesKey: "灯塔的约定|2004", lastPlayed: now)
        try storeOnlineMovieMatch(store: libStore, key: "雾港的回声|1995", providerID: "701", title: "雾港的回声", year: 1995)
        try storeOnlineMovieMatch(store: libStore, key: "灯塔的约定|2004", providerID: "702", title: "灯塔的约定", year: 2004)
        try libStore.saveFilmCollectionMembers([
            FilmCollectionMemberRecord(memberID: "701", collectionID: "9001", collectionName: "雾港的回声三部曲", releaseDate: "1995-05-12", checkedAt: now),
            FilmCollectionMemberRecord(memberID: "702", collectionID: "9001", collectionName: "雾港的回声三部曲", releaseDate: "2004-06-18", checkedAt: now)
        ], persistHistory: true)

        let prefs = FlayerPreferencesStore(fileURL: rig.root.appendingPathComponent("prefs-actions.json"))
        prefs.value.persistHistory = true
        prefs.value.onlinePosterMatching = false
        let home = FlayerHomeService(library: rig.library, preferences: prefs, online: rig.online, isPassive: true, opener: { _ in })
        await home.settled()
        await home.model.refreshAndWait()

        #expect(home.model.model.allTitles.count == 1)
        let colTile = try #require(home.model.model.allTitles.first)
        #expect(colTile.isCollection && colTile.collectionPartCount == 2)

        // 1. "不并入合集" on the Home collection tile splits it into 2 standalone film tiles.
        let keepOut = await home.keepOutOfCollection(colTile)
        if case .failure(let error) = keepOut { Issue.record("keepOutOfCollection failed: \(error)") }
        #expect(home.model.model.allTitles.count == 2)
        #expect(home.model.model.allTitles.allSatisfy { !$0.isCollection && $0.canRestoreCollectionMembership })

        // 2. "恢复自动判断" on both tiles folds them back into one collection tile.
        for tile in home.model.model.allTitles {
            let restored = await home.restoreAutomaticCollectionMembership(for: tile)
            if case .failure(let error) = restored { Issue.record("restore failed: \(error)") }
        }
        #expect(home.model.model.allTitles.count == 1)
        let refolded = try #require(home.model.model.allTitles.first)
        #expect(refolded.isCollection)

        // 3. "从最近播放中移除" removes ALL parts so no leftover part reappears (d4-refute #10).
        home.removeFromRecent(refolded)
        await home.model.refreshAndWait()
        #expect(home.model.model.allTitles.isEmpty)
    }

    @Test func collectionDetailPagePartsQueueSwitchingPerPartMarkAndKeepOut() async throws {
        // Covers d4-refute #7, #9, #11 and UI spec §7.
        let transport = CollectionTestTransport()
        await transport.setRoute("/3/movie/701", json: [
            "id": 701, "title": "雾港的回声", "original_language": "zh", "release_date": "1995-05-12",
            "runtime": 108, "overview": "第一部的故事。", "backdrop_path": "/b701.jpg", "poster_path": "/p701.jpg",
            "belongs_to_collection": ["id": 9001, "name": "雾港的回声三部曲"],
            "credits": ["cast": [["id": 1, "order": 0, "name": "林澈", "character": "船长"]], "crew": []]
        ])
        await transport.setRoute("/3/movie/702", json: [
            "id": 702, "title": "灯塔的约定", "original_language": "zh", "release_date": "2004-06-18",
            "runtime": 112, "overview": "第二部的故事。", "backdrop_path": "/b702.jpg", "poster_path": "/p702.jpg",
            "belongs_to_collection": ["id": 9001, "name": "雾港的回声三部曲"],
            "credits": ["cast": [["id": 2, "order": 0, "name": "沈岚", "character": "守塔人"]], "crew": []]
        ])
        await transport.setRoute("/3/movie/703", json: [
            "id": 703, "title": "归航", "original_language": "zh", "release_date": "2013-07-04",
            "runtime": 120, "overview": "终章的故事。", "backdrop_path": "/b703.jpg", "poster_path": "/p703.jpg",
            "belongs_to_collection": ["id": 9001, "name": "雾港的回声三部曲"],
            "credits": ["cast": [], "crew": []]
        ])
        await transport.setRoute("/3/collection/9001", json: [
            "id": 9001, "name": "雾港的回声三部曲",
            "parts": [
                ["id": 701, "title": "雾港的回声", "release_date": "1995-05-12"],
                ["id": 702, "title": "灯塔的约定", "release_date": "2004-06-18"],
                ["id": 703, "title": "归航", "release_date": "2013-07-04"]
            ]
        ])

        let rig = try makeStoreRig(label: "detail-col", transport: transport)
        defer { cleanup(rig.root, rig.store, rig.library) }
        let libStore = try #require(rig.library.artworkStore)
        let now = Date()

        let f1a = rig.root.appendingPathComponent("Harbor Echo (1995) 1080p.mkv")
        let f1b = rig.root.appendingPathComponent("雾港的回声 (1995) 4K.mkv")
        let f2 = rig.root.appendingPathComponent("灯塔的约定 (2004).mkv")
        let f3 = rig.root.appendingPathComponent("归航 (2013).mkv")
        for f in [f1a, f1b, f2, f3] { try Data([1]).write(to: f) }

        // Part 1 watched (2 copies under 2 keys), Part 2 resumable at 40%, Part 3 unwatched.
        _ = try insertFilmMedia(library: rig.library, store: libStore, path: f1a.path, title: "Harbor Echo", year: 1995, seriesKey: "harborecho|1995", duration: 6480, resumePosition: 0, watched: true, lastPlayed: now.addingTimeInterval(-300))
        _ = try insertFilmMedia(library: rig.library, store: libStore, path: f1b.path, title: "雾港的回声", year: 1995, seriesKey: "雾港的回声|1995", duration: 6480, resumePosition: 0, watched: false, lastPlayed: now.addingTimeInterval(-250))
        _ = try insertFilmMedia(library: rig.library, store: libStore, path: f2.path, title: "灯塔的约定", year: 2004, seriesKey: "灯塔的约定|2004", duration: 6720, resumePosition: 2688, watched: false, lastPlayed: now.addingTimeInterval(-10))
        _ = try insertFilmMedia(library: rig.library, store: libStore, path: f3.path, title: "归航", year: 2013, seriesKey: "归航|2013", duration: 7200, resumePosition: 0, watched: false, lastPlayed: now.addingTimeInterval(-500))

        try storeOnlineMovieMatch(store: libStore, key: "harborecho|1995", providerID: "701", title: "雾港的回声", year: 1995)
        try storeOnlineMovieMatch(store: libStore, key: "雾港的回声|1995", providerID: "701", title: "雾港的回声", year: 1995)
        try storeOnlineMovieMatch(store: libStore, key: "灯塔的约定|2004", providerID: "702", title: "灯塔的约定", year: 2004)
        try storeOnlineMovieMatch(store: libStore, key: "归航|2013", providerID: "703", title: "归航", year: 2013)
        try libStore.saveFilmCollectionMembers([
            FilmCollectionMemberRecord(memberID: "701", collectionID: "9001", collectionName: "雾港的回声三部曲", releaseDate: "1995-05-12", checkedAt: now),
            FilmCollectionMemberRecord(memberID: "702", collectionID: "9001", collectionName: "雾港的回声三部曲", releaseDate: "2004-06-18", checkedAt: now),
            FilmCollectionMemberRecord(memberID: "703", collectionID: "9001", collectionName: "雾港的回声三部曲", releaseDate: "2013-07-04", checkedAt: now)
        ], persistHistory: true)

        let prefs = FlayerPreferencesStore(fileURL: rig.root.appendingPathComponent("prefs-detail.json"))
        prefs.value.persistHistory = true
        prefs.value.onlinePosterMatching = true
        let home = FlayerHomeService(library: rig.library, preferences: prefs, online: rig.online, isPassive: false, opener: { _ in })
        await home.settled()
        await home.model.refreshAndWait()

        let colTile = try #require(home.model.model.allTitles.first)
        #expect(colTile.isCollection && colTile.collectionPartCount == 3)

        let detail = TitleDetailModel(title: colTile, home: home)
        await detail.run()
        for task in detail.movieDetailTasks.values { await task.value }

        // Collection page keeps kind = .film (never .series, d4-refute #9).
        #expect(detail.local.kind == .film)
        #expect(detail.local.seasons.isEmpty)
        #expect(detail.isCollection)
        #expect(detail.collectionName == "雾港的回声三部曲")
        #expect(detail.collectionParts.map(\.title) == ["雾港的回声", "灯塔的约定", "归航"])

        // Default selection picks the resumable part (Part 2: 灯塔的约定).
        #expect(detail.selectedCollectionPart?.id == "灯塔的约定|2004")
        #expect(detail.selectedCollectionPartDetails?.title == "灯塔的约定")
        #expect(detail.selectedCollectionPartEyebrow?.hasPrefix("合集 · 雾港的回声三部曲 · 2004") == true)
        #expect(detail.selectedCollectionPartTransitionKey == "part:灯塔的约定|2004")
        #expect(detail.selectedCollectionPartSummary?.contains("2004") == true)
        #expect(detail.selectedCollectionPartFileRows().count == 1)

        // Switch to Part 1: two copies of Part 1 appear as two TitleDetailFiles.Rows, and queue stays 1 copy.
        let part1Key = try #require(detail.collectionParts.first?.id)
        detail.selectCollectionPart(key: part1Key)
        if let t = detail.movieDetailTasks["701"] { await t.value }
        #expect(detail.selectedCollectionPart?.id == part1Key)
        #expect(detail.selectedCollectionPartDetails?.title == "雾港的回声")
        #expect(detail.selectedCollectionPartFileRows().count == 2)
        #expect(detail.selectedCollectionPartSummary?.contains("2 个") == true)
        let queue = TitleDetailQueueBuilder.sources(for: detail.local, targetURL: f1a, fileExists: { _ in true })
        #expect(queue.map(\.url) == [f1a], "collection playback queues only the chosen single copy")

        // Switch to Part 3 and mark watched -> marks ONLY Part 3.
        detail.selectCollectionPart(key: "归航|2013")
        _ = await detail.markFilmWatchedAndReload(true)
        #expect(detail.collectionParts.first(where: { $0.id == "归航|2013" })?.isWatched == true)
        #expect(detail.collectionParts.first(where: { $0.id == "灯塔的约定|2004" })?.isResumable == true)

        // Keep Part 3 out of the collection -> 2 parts remain (.updated).
        let keepPart3 = await detail.keepSelectedCollectionPartOutOfCollection()
        switch keepPart3 {
        case .success(.updated(let remaining, _)):
            #expect(remaining == 2)
        default:
            Issue.record("Expected .updated(remainingCount: 2), got \(keepPart3)")
        }
        #expect(detail.collectionParts.count == 2)

        // Hand-match Part 2 to an outside movie (999) -> takes it out of the 2-part collection (.dissolved, d4-refute #7/#11).
        detail.selectCollectionPart(key: "灯塔的约定|2004")
        let outsideCandidate = ArtworkSearchCandidate(
            service: .tmdb,
            providerID: "999",
            title: "独立纪录片",
            year: 2004,
            kind: .film,
            posterURL: URL(string: "https://image.tmdb.org/t/p/w500/outside.jpg")!,
            contentFacts: PosterContentFacts(media: .movie, genreIDs: [99])
        )
        let rematch = await detail.matchSelectedCollectionPart(outsideCandidate)
        switch rematch {
        case .success(.dissolved(let surviving)):
            #expect(surviving != nil)
        default:
            Issue.record("Expected .dissolved when matching leaves 1 part, got \(rematch)")
        }
        #expect(home.model.model.allTitles.count == 3)
        #expect(home.model.model.allTitles.allSatisfy { !$0.isCollection })
    }

    @Test func duplicatePartTitlesDisambiguateWithYearAndAllFourStringsLocalized() throws {
        // UI spec §7 duplicate title disambiguation.
        let f1 = TitleDetailFile(id: 1, url: URL(fileURLWithPath: "/Movies/Echo (1995).mkv"), title: "雾港的回声")
        let f2 = TitleDetailFile(id: 2, url: URL(fileURLWithPath: "/Movies/Echo (2015).mkv"), title: "雾港的回声")
        let p1 = TitleDetailCollection.Part(
            id: "a", title: "雾港的回声", year: 1995, releaseDate: "1995-01-01", tmdbMovieID: "1",
            film: TitleDetailMemberFilm(id: "a", file: f1, files: [f1]), isUserLocked: false,
            isResumable: false, isWatched: false, fileCount: 1, playbackFile: f1, remainingText: nil
        )
        let p2 = TitleDetailCollection.Part(
            id: "b", title: "雾港的回声", year: 2015, releaseDate: "2015-01-01", tmdbMovieID: "2",
            film: TitleDetailMemberFilm(id: "b", file: f2, files: [f2]), isUserLocked: false,
            isResumable: false, isWatched: false, fileCount: 1, playbackFile: f2, remainingText: nil
        )
        let options = TitleDetailCollection.partOptions(parts: [p1, p2])
        #expect(options.map(\.title) == ["雾港的回声 · 1995", "雾港的回声 · 2015"])

        // Verify the 4 new strings exist and have valid placeholders across all 9 translation JSONs.
        let requiredKeys = ["合集", "合集 · %@ 部", "合集 · %@", "不并入合集"]
        let root = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Sources/Flayer/Resources/Localization")
        for lang in ["en", "zh-Hant", "ja", "ko", "de", "es", "fr", "pt-BR", "ru"] {
            let data = try Data(contentsOf: root.appendingPathComponent("\(lang).json"))
            let json = try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
            let strings = try #require(json["strings"] as? [String: String])
            for key in requiredKeys {
                let value = try #require(strings[key], "missing \(key) in \(lang).json")
                #expect(!value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                #expect(FlayerL10n.placeholderCount(key) == FlayerL10n.placeholderCount(value), "\(lang): \(key) -> \(value)")
            }
        }
        #expect(HomeCaption.collection(count: 2).text == "合集 · 2 部")
        #expect(TitleDetailCollection.keepOutOfCollectionTitle == "不并入合集")
    }
    @Test func sameNameKindsExpiryAndManualArtworkSelectOneCompleteCacheRow() throws {
        let rig = try makeStoreRig(label: "candidate")
        defer { cleanup(rig.root, rig.store, rig.library) }
        let db = try #require(rig.library.database)
        let now = rig.clock.now()
        let url = rig.root.appendingPathComponent("晴空物语.mkv")
        _ = try insertFilmMedia(library: rig.library, store: rig.store, path: url.path, title: "晴空物语",
                                year: nil, seriesKey: "晴空物语", lastPlayed: now)
        let reader = HomeLibraryReader(databaseURL: rig.library.databaseURL, now: { [clock = rig.clock] in clock.now() })
        defer { reader.close() }
        let film = OnlineMatchCacheRecord(titleKey: "晴空物语", kind: "film", provider: "tmdb", providerID: "701",
                matchedTitle: "晴空物语", contentFacts: .init(media: .movie, genreIDs: []), unitRole: "film",
                fetchedAt: now, expiresAt: now.addingTimeInterval(60))
        let tv = OnlineMatchCacheRecord(titleKey: "晴空物语", kind: "series", provider: "tmdb", providerID: "702",
                matchedTitle: "晴空物语", contentFacts: .init(media: .tv, genreIDs: []), unitRole: "season:2",
                anchorKey: "归航", fetchedAt: now, expiresAt: now.addingTimeInterval(180))
        for firstFilm in [true, false] {
            try db.run("DELETE FROM online_match_cache")
            for choice in firstFilm ? [film, tv] : [tv, film] { try rig.store.saveOnlineMatch(choice) }
            let row = try #require(reader.rows().first)
            #expect(row.unitRole == "film" && row.unitAnchorKey == nil && row.unitContentMedia == .movie)
        }
        rig.clock.advance(seconds: 60)
        let ordinary = try #require(reader.rows().first)
        #expect(ordinary.unitRole == nil && ordinary.unitContentMedia == nil && ordinary.unitAnchorKey == nil,
                "a plain film must not borrow the unexpired homonymous TV entry")
        // A new authoritative TV lock still wins while its own cache entry is valid.
        try rig.store.lockMatch(key: "晴空物语", provider: "tmdb", providerID: "702", contentFacts: .init(media: .tv, genreIDs: []))
        let locked = try #require(reader.rows().first)
        #expect(locked.unitRole == "season:2" && locked.unitAnchorKey == "归航" && locked.unitContentMedia == .tv)
        rig.clock.advance(seconds: 180)
        let expired = try #require(reader.rows().first)
        #expect(expired.unitRole == nil && expired.unitAnchorKey == nil && expired.unitContentMedia == nil)
        #expect(expired.identity?.userLocked == true && expired.identity?.contentFacts?.media == .tv)
    }

    @Test func badOrReplacedUserPictureNeverBorrowsOldFilmCache() throws {
        let rig = try makeStoreRig(label: "replacement")
        defer { cleanup(rig.root, rig.store, rig.library) }
        let db = try #require(rig.library.database)
        let key = "归航"
        _ = try insertFilmMedia(library: rig.library, store: rig.store, path: rig.root.appendingPathComponent("归航.mkv").path,
                                title: key, year: nil, seriesKey: key, lastPlayed: rig.clock.now())
        try storeOnlineMovieMatch(store: rig.store, now: rig.clock.now(), key: key, providerID: "701", title: key, year: 2000)
        try rig.store.saveFilmCollectionMembers([.init(memberID: "701", collectionID: "9001", collectionName: "晴空物语",
                                                      releaseDate: "2000-01-01", checkedAt: rig.clock.now())], persistHistory: true)
        let image = try ArtworkImageNormalizer.normalize(ArtworkTestSupport.jpeg(width: 200, height: 300, seed: 12))
        try rig.store.setUserImage(image, key: key)
        let reader = HomeLibraryReader(databaseURL: rig.library.databaseURL, now: { [clock = rig.clock] in clock.now() })
        defer { reader.close() }
        #expect(reader.rows().first?.filmCollection?.collectionID == "9001")
        for update in ["file = 'later.jpg'", "fold_entry = '{'", "source = 'generated'", "source = 'miss'"] {
            try db.run("UPDATE artwork SET \(update) WHERE title_key = ?", [.text(key)])
            let row = try #require(reader.rows().first)
            #expect(row.filmCollection == nil)
        }
    }

    @Test func unrelatedCacheDoesNotIncreasePageWork() throws {
        let rig = try makeStoreRig(label: "bounded")
        defer { cleanup(rig.root, rig.store, rig.library) }
        let db = try #require(rig.library.database)
        let now = rig.clock.now()
        for i in 0..<8 {
            let key = "归航\(i)"
            _ = try insertFilmMedia(library: rig.library, store: rig.store, path: rig.root.appendingPathComponent("\(key).mkv").path,
                                    title: key, year: nil, seriesKey: key, lastPlayed: now.addingTimeInterval(Double(i)))
        }
        let reader = HomeLibraryReader(databaseURL: rig.library.databaseURL, now: { [clock = rig.clock] in clock.now() })
        defer { reader.close() }
        func legacySteps() throws -> Int {
            let query = try db.prepare(Self.home062SQL)
            try query.bind([.integer(8)])
            var count = 0
            while try query.step() { _ = query.row; count += 1 }
            #expect(count == 8)
            return query.virtualMachineSteps
        }
        let oldSmall = try legacySteps()
        let before = reader.rows(limit: 8)
        let small = reader.lastQueryVMSteps
        try db.run("""
            WITH RECURSIVE nums(n) AS (SELECT 1 UNION ALL SELECT n+1 FROM nums WHERE n<5000)
            INSERT INTO online_match_cache
                (title_key,kind,provider,provider_id,matched_title,content_media,unit_role,is_miss,fetched_at,expires_at)
            SELECT 'other' || n,'film','tmdb',CAST(n AS TEXT),'其他','movie','film',0,?,? FROM nums
            """, [.real(now.timeIntervalSince1970), .real(now.addingTimeInterval(86400).timeIntervalSince1970)])
        // Eight displayed media; the unrelated 5,000 candidates must not be copied or aggregated per result.
        let after = reader.rows(limit: 8)
        let large = reader.lastQueryVMSteps
        let oldLarge = try legacySteps()
        print("Flayer 0.6.2 Home SQL page=8 unrelatedCandidates=0/5000 sqliteVMsteps=\(oldSmall)/\(oldLarge)")
        #expect(oldLarge > oldSmall + 5000)
        print("Flayer Home page=8 unrelatedCandidates=0/5000 sqliteVMsteps=\(small)/\(large)")
        #expect(before.count == 8 && before == after && reader.queryCount == 2)
        #expect(small > 0 && large <= small * 2 + 100)
    }

    @Test func cachedOnlyCopyNeverRewritesTheOtherCopiesIdentityForAPoster() throws {
        let one = HomeFilmCollection(memberID: "701", collectionID: "9001", collectionName: "归航", releaseDate: "2000-01-01")
        let two = HomeFilmCollection(memberID: "702", collectionID: "9001", collectionName: "归航", releaseDate: "2004-01-01")
        let rows = [
            makeFilmRow(id: 1, path: "/Films/雾港.mkv", key: "雾港", title: "雾港", year: 2000, daysAgo: 1, artworkSource: nil, collection: one),
            makeFilmRow(id: 2, path: "/Films/归途.mkv", key: "归途", title: "归途", year: 2000, daysAgo: 2, artworkSource: nil, collection: one),
            makeFilmRow(id: 3, path: "/Films/灯塔.mkv", key: "灯塔", title: "灯塔", year: 2004, daysAgo: 3, providerID: "702", artworkSource: nil, collection: two)
        ]
        let home = HomeModelBuilder(fileExists: { _ in true }).build(rows: rows)
        let tile = try #require(home.allTitles.first)
        #expect(tile.isCollection && tile.collectionPartCount == 2)
        let part = try #require(tile.memberFilms.first { $0.tmdbMovieID == "701" }?.title)
        #expect(part.items.count == 2)
        #expect(part.artworkItems.count == 1 && tile.artworkItems.count == 1)
        #expect(part.artworkItems.first?.mediaID == tile.artworkItems.first?.mediaID)
    }

}
