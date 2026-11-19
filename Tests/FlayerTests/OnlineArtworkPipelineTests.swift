import CryptoKit
import Foundation
import Testing
@testable import Flayer

private let allowedHosts = Set(ArtworkService.allCases.flatMap { [$0.apiHost, $0.imageHost] })

/// Every dump of a request (address, method, headers, body) in one string.
private func dump(_ request: ArtworkHTTPRequest) -> String {
    request.url.absoluteString + " " + request.method + " " + request.headers.map { "\($0.key)=\($0.value)" }.joined(separator: ";") + " "
        + (request.body.flatMap { String(data: $0, encoding: .utf8) } ?? "")
}

private func movieRouter(title: String = "Quiet Salt", year: String = "2020") -> FakeArtworkTransport.Router {
    var router = FakeArtworkTransport.Router()
    router.tmdbMovies = [OnlineFixtures.tmdbMovie(id: 501, title: title, date: year + "-06-05", poster: "/qs.jpg")]
    return router
}

@MainActor
@Suite("Online artwork: pipeline", .serialized)
struct OnlineArtworkPipelineTests {
    private struct Rig {
        let root: URL
        let library: MediaLibrary
        let store: ArtworkStore
        let clock: FakeArtworkClock
        let transport: FakeArtworkTransport
        let service: OnlineArtworkService
        let resolver: ArtworkResolver
    }

    private func rig(_ router: FakeArtworkTransport.Router = .init(), keys: MetadataKeyLookup = .fake(saved: OnlineFixtures.key), online: Bool = true,
                     isolated: Bool = false, isSwitchOn: @escaping @Sendable () -> Bool = { true }) throws -> Rig {
        let root = try ArtworkTestSupport.scratchFolder("online")
        let library = MediaLibrary(databaseURL: root.appendingPathComponent("library.sqlite"))
        let clock = FakeArtworkClock()
        let transport = FakeArtworkTransport(router)
        let store = try ArtworkStore(databaseURL: library.databaseURL, directories: library.artworkDirectories, clock: { clock.now() })
        let service = OnlineArtworkService.fake(transport: transport, clock: clock, keys: keys, isSwitchOn: isSwitchOn, isolated: isolated)
        let producer = ArtworkProducer(providers: service.providers(), onlineEnabled: online, sampleFrames: false)
        return Rig(root: root, library: library, store: store, clock: clock, transport: transport, service: service,
                   resolver: ArtworkResolver(store: store, producer: producer, clock: { clock.now() }))
    }

    private func finish(_ r: Rig) {
        r.store.close()
        r.library.close()
        try? FileManager.default.removeItem(at: r.root)
    }

    private let film = URL(string: "smb://nas/Films/Quiet.Salt.2020.1080p.BluRay.x264-GRP.mkv")!

    // MARK: What a request carries

    @Test func aRequestCarriesOnlyTheTitleTheYearAndTheKindNeverAPathAFileNameOrAHash() async throws {
        var router = movieRouter()
        router.tvmaze = [OnlineFixtures.tvmazeRow(id: 31, name: "Harbour Lights", premiered: "2018-01-01")]
        router.bangumi = [OnlineFixtures.bangumiRow(id: 1, name: "Nothing Alike Here")]
        let r = try rig(router)
        defer { finish(r) }
        let telling = ["Volumes", "Private Archive", "Harbour Crew", "Family Videos", "HASH0F3A9C", ".mkv", "1080p", "WEB-DL", "x264"]
        let folder = "/Volumes/Private Archive/Harbour Crew Family Videos/"
        // A film, a series that TMDB does not have (so TVmaze and Bangumi are asked too), with files whose names carry noise.
        for name in ["Quiet Salt (2020) [1080p] [WEB-DL x264] [HASH0F3A9C].mkv", "Harbour Lights S01E02 1080p WEB-DL HASH0F3A9C.mkv", "Unlisted Show S02E03 1080p WEB-DL x264 HASH0F3A9C.mkv"] {
            _ = await r.resolver.resolve(ArtworkItem(url: URL(fileURLWithPath: folder + name)))
        }
        let requests = r.transport.requests
        #expect(requests.count >= 6)
        for request in requests {
            let text = dump(request)
            for token in telling { #expect(!text.localizedCaseInsensitiveContains(token), "\(token) in \(request.service) request") }
            #expect(request.url.scheme == "https" && allowedHosts.contains(request.url.host ?? ""))
        }
        let searched = requests.filter { !$0.isImage }.map(dump).joined(separator: "\n")
        #expect(searched.contains("Quiet%20Salt") && searched.contains("Harbour%20Lights") && searched.contains("Unlisted%20Show"))
        #expect(r.transport.requests(for: .bangumi).contains { $0.method == "POST" }, "Bangumi was asked about the series")
    }

    @Test func theKeyTravelsOnlyInRequestsToTheTMDBAPIHost() async throws {
        let r = try rig(movieRouter())
        defer { finish(r) }
        _ = await r.resolver.resolve(ArtworkItem(url: film))
        let withKey = r.transport.requests.filter { dump($0).contains(OnlineFixtures.key) }
        #expect(!withKey.isEmpty)
        #expect(withKey.allSatisfy { $0.service == .tmdb && $0.url.host == "api.themoviedb.org" && !$0.isImage })
        #expect(withKey.allSatisfy { !($0.headers.values.joined().contains(OnlineFixtures.key)) && $0.body == nil })
        #expect(r.transport.requests.filter(\.isImage).allSatisfy { !dump($0).contains(OnlineFixtures.key) })
    }

    // MARK: Which service answered

    @Test func aHitSaysWhichServiceAnsweredAndHowManyRequestsWentOut() async throws {
        let r = try rig(movieRouter())
        defer { finish(r) }
        let outcome = await r.resolver.resolve(ArtworkItem(url: film))
        #expect(outcome.source == .online && outcome.record?.provider == "tmdb" && outcome.record?.providerID == "501")
        #expect(outcome.report.onlineProvider == "tmdb" && outcome.report.onlineState == "hit")
        #expect(outcome.report.httpRequests == 3 && outcome.report.httpRequestsByService == ["tmdb": 3], "search, configuration, picture")
        #expect(await r.resolver.statistics.httpRequests == 3)
        #expect(r.transport.count == 3)
    }

    // MARK: Miss memory, error retry, force

    @Test func aClearMissIsRememberedForThirtyDaysUnlessForced() async throws {
        let r = try rig()
        defer { finish(r) }
        let first = await r.resolver.resolve(ArtworkItem(url: film))
        #expect(first.source == .generated && first.report.onlineState == "miss")
        let asked = r.transport.count
        #expect(asked == 2, "TMDB, then Bangumi")
        r.clock.advance(days: 29)
        let early = await r.resolver.resolve(ArtworkItem(url: film))
        #expect(early.reusedExisting && r.transport.count == asked)
        let forced = await r.resolver.resolve(ArtworkItem(url: film), force: true)
        #expect(forced.report.onlineState == "miss" && r.transport.count > asked, "the caller may force a new look")
        let afterForce = r.transport.count
        r.clock.advance(days: 29)
        #expect(await r.resolver.resolve(ArtworkItem(url: film)).reusedExisting && r.transport.count == afterForce, "a forced look starts the thirty days again")
        r.clock.advance(days: 2)
        _ = await r.resolver.resolve(ArtworkItem(url: film))
        #expect(r.transport.count > afterForce, "after thirty days the title is asked about again")
    }

    @Test func aNetworkErrorIsRetriedNoSoonerThanAnHourLater() async throws {
        var router = FakeArtworkTransport.Router()
        router.statuses = [.tmdb: 500, .bangumi: 500]
        let r = try rig(router)
        defer { finish(r) }
        let first = await r.resolver.resolve(ArtworkItem(url: film))
        #expect(first.source == .generated && first.report.onlineState == "error")
        let asked = r.transport.count
        r.clock.advance(seconds: 1_800)
        #expect(await r.resolver.resolve(ArtworkItem(url: film)).reusedExisting && r.transport.count == asked)
        r.clock.advance(seconds: 1_900)
        r.transport.update { $0.statuses = [:]; $0.tmdbMovies = movieRouter().tmdbMovies }
        let later = await r.resolver.resolve(ArtworkItem(url: film))
        #expect(later.source == .online && r.transport.count > asked)
    }

    @Test func aRateLimitBacksOffAndIsNotRememberedAsAMiss() async throws {
        var router = FakeArtworkTransport.Router()
        router.statuses = [.tmdb: 429]
        router.retryAfter = [.tmdb: "90"]
        let r = try rig(router)
        defer { finish(r) }
        let first = await r.resolver.resolve(ArtworkItem(url: film))
        #expect(first.report.onlineState == "error" && first.record?.sourceStamp.contains("|e") == true, "an error to look at again in an hour, not a miss for thirty days")
        let tmdbRequests = r.transport.requests(for: .tmdb).count
        #expect(tmdbRequests == 1)
        // Another title while TMDB is backed off: TMDB gets nothing more.
        _ = await r.resolver.resolve(ArtworkItem(url: URL(string: "smb://nas/Films/Other.Film.2019.mkv")!))
        #expect(r.transport.requests(for: .tmdb).count == 1)
        // An hour later it is asked again, and the service has recovered.
        r.clock.advance(seconds: 3_700)
        r.transport.update { $0.statuses = [:]; $0.retryAfter = [:]; $0.tmdbMovies = movieRouter().tmdbMovies }
        #expect(await r.resolver.resolve(ArtworkItem(url: film)).source == .online)
    }

    @Test func aMissWithoutTMDBIsLookedAtAgainWhenAKeyAppears() async throws {
        let keys = MetadataKeyLookup.fake()
        let r = try rig(keys: keys)
        defer { finish(r) }
        #expect(r.service.providers().map(\.identifier) == ["bangumi", "tvmaze"], "no key: no TMDB, silently")
        let first = await r.resolver.resolve(ArtworkItem(url: film))
        #expect(first.report.onlineState == "partial" && first.report.networkRequests == 1, "\(first.report.onlineState) \(first.report.networkRequests)")
        let asked = r.transport.count
        r.clock.advance(days: 1)
        #expect(await r.resolver.resolve(ArtworkItem(url: film)).reusedExisting && r.transport.count == asked)
        // A key is saved in Settings; the providers are installed again.
        try keys.saveTMDBKey(OnlineFixtures.key)
        r.transport.update { $0.tmdbMovies = movieRouter().tmdbMovies }
        await r.resolver.applyOnline(r.service, switchOn: true)
        #expect(r.service.providers().map(\.identifier) == ["bangumi", "tvmaze", "tmdb"])
        let later = await r.resolver.resolve(ArtworkItem(url: film))
        #expect(later.source == .online && later.record?.provider == "tmdb")
    }

    // MARK: The switch and the UI-test mode

    @Test func withTheSwitchOffNoRequestIsMade() async throws {
        let on = FlagBox(true)
        let r = try rig(movieRouter(), online: false, isSwitchOn: { on.value })
        defer { finish(r) }
        // The resolver's own default is off.
        #expect(await r.resolver.resolve(ArtworkItem(url: film)).source == .generated && r.transport.count == 0)
        // Installed and switched off in the preference: still nothing.
        on.value = false
        await r.resolver.applyOnline(r.service, switchOn: false)
        #expect(await r.resolver.resolve(ArtworkItem(url: film), force: true).source == .generated && r.transport.count == 0)
        // The user turns it off while the resolver still believes it is on: the queue refuses every request.
        await r.resolver.setOnlineEnabled(true)
        let forced = await r.resolver.resolve(ArtworkItem(url: film), force: true)
        #expect(forced.source == .generated && r.transport.count == 0 && forced.report.httpRequests == 0)
        // Back on: the title is asked about.
        on.value = true
        await r.resolver.applyOnline(r.service, switchOn: true)
        #expect(await r.resolver.resolve(ArtworkItem(url: film)).source == .online && r.transport.count > 0)
    }

    @Test func aUITestOrSnapshotRunMakesNoRequestAndReadsNoSecretStore() async throws {
        let credentials = RecordingCredentials([MetadataKeyLookup.tmdbAccount: OnlineFixtures.key])
        let keys = MetadataKeyLookup.fake(builtIn: OnlineFixtures.otherKey, store: credentials, isolated: true)
        let r = try rig(movieRouter(), keys: keys, online: true, isolated: true)
        defer { finish(r) }
        #expect(r.service.isEnabled == false && r.service.providers().isEmpty && r.service.tmdbKeyOrigin == nil)
        #expect(keys.tmdbKey() == nil && !keys.hasSavedKey && !keys.hasBuiltInKey)
        let saved = try keys.saveTMDBKey(OnlineFixtures.key)
        #expect(!saved)
        try keys.removeSavedTMDBKey()
        await r.resolver.applyOnline(r.service, switchOn: true)
        let outcome = await r.resolver.resolve(ArtworkItem(url: film))
        #expect(outcome.source == .generated && r.transport.count == 0)
        // Even a queue that someone hands a request directly refuses it.
        let url = ArtworkURL.make(host: "api.bgm.tv", path: "/v0/search/subjects")!
        await #expect(throws: ArtworkOnlineError.disabled) { _ = try await r.service.queue.send(ArtworkHTTPRequest(service: .bangumi, url: url)) }
        #expect(r.transport.count == 0)
        #expect(credentials.reads == 0 && credentials.writes == 0, "no secret store was touched")
    }

    @Test func theHeadlessCommandHonoursOfflineAndTheIsolatedMode() async throws {
        let folder = try ArtworkTestSupport.scratchFolder("postercmd-online")
        defer { try? FileManager.default.removeItem(at: folder) }
        let clock = FakeArtworkClock()
        let transport = FakeArtworkTransport(movieRouter())
        let live = OnlineArtworkService.fake(transport: transport, clock: clock, keys: .fake(saved: OnlineFixtures.key))
        var request = PosterCommand.Request()
        request.input = "smb://nas.local/media/Quiet.Salt.2020.mkv"
        request.out = folder.appendingPathComponent("a.png").path
        // Online: the service answers, and the JSON says which one and how many requests.
        let json = try await PosterCommand.run(request, online: live)
        let online = try #require(json["online"] as? [String: Any])
        #expect(json["source"] as? String == "online" && online["provider"] as? String == "tmdb" && online["requests"] as? Int == 3)
        #expect(online["enabled"] as? Bool == true && online["state"] as? String == "hit" && online["tmdbKey"] as? String == "saved")
        #expect((online["requestsByService"] as? [String: Int]) == ["tmdb": 3])
        let text = String(decoding: try JSONSerialization.data(withJSONObject: json), as: UTF8.self)
        #expect(!text.contains(OnlineFixtures.key), "the key is never in the report")
        #expect(Array(try Data(contentsOf: URL(fileURLWithPath: request.out)).prefix(4)) == [0x89, 0x50, 0x4E, 0x47])
        // --offline: the service is not even consulted.
        let before = transport.count
        request.offline = true; request.out = folder.appendingPathComponent("b.png").path
        let offline = try await PosterCommand.run(request, online: live)
        #expect(offline["source"] as? String == "generated" && (offline["online"] as? [String: Any])?["requests"] as? Int == 0 && transport.count == before)
        #expect((offline["online"] as? [String: Any])?["enabled"] as? Bool == false)
        // An isolated (UI-test) service: no request.
        request.offline = false; request.out = folder.appendingPathComponent("c.png").path
        let isolated = OnlineArtworkService.fake(transport: transport, clock: clock, keys: .fake(saved: OnlineFixtures.key, isolated: true), isolated: true)
        let json3 = try await PosterCommand.run(request, online: isolated)
        #expect(json3["source"] as? String == "generated" && transport.count == before && (json3["online"] as? [String: Any])?["state"] as? String == "off")
    }

    @Test func theIsolatedModeFollowsTheSnapshotRendererAndTheUITestRoot() {
        #expect(!FlayerSnapshotMode.isActive)
        let before = ArtworkOnlineEnvironment.isIsolated
        FlayerSnapshotMode.isActive = true
        let during = ArtworkOnlineEnvironment.isIsolated
        FlayerSnapshotMode.isActive = false
        #expect(during && before == FlayerUITestEnvironment.requested)
        #expect(OnlineArtworkService(transport: FakeArtworkTransport(), isolated: true).providers().isEmpty)
    }

    // MARK: Key lookup

    @Test func theKeyIsLookedUpInOrderSavedThenBuiltInThenNone() {
        let both = MetadataKeyLookup.fake(saved: OnlineFixtures.key, builtIn: OnlineFixtures.otherKey)
        #expect(both.tmdbKey()?.origin == .saved && both.tmdbKey()?.secret.reveal() == OnlineFixtures.key)
        let builtIn = MetadataKeyLookup.fake(builtIn: OnlineFixtures.otherKey)
        #expect(builtIn.tmdbKey()?.origin == .builtIn && builtIn.tmdbKey()?.secret.reveal() == OnlineFixtures.otherKey && !builtIn.hasSavedKey && builtIn.hasBuiltInKey)
        #expect(MetadataKeyLookup.fake().tmdbKey() == nil)
        // A saved value that is not a key is skipped, a built-in file of the wrong shape is ignored.
        #expect(MetadataKeyLookup.fake(saved: "not-a-key", builtIn: OnlineFixtures.otherKey).tmdbKey()?.origin == .builtIn)
        #expect(MetadataKeyLookup.fake(saved: "xyz", builtIn: "short").tmdbKey() == nil)
        let wrongFormat = MetadataKeyLookup(store: MetadataCredentialStore(RecordingCredentials()), bundleResource: { Data(#"{"format":2,"tmdb":"\#(OnlineFixtures.key)"}"#.utf8) }, isolated: false)
        #expect(wrongFormat.tmdbKey() == nil)
        let oversized = MetadataKeyLookup(store: MetadataCredentialStore(RecordingCredentials()), bundleResource: { Data(repeating: 0x20, count: 10_000) }, isolated: false)
        #expect(oversized.tmdbKey() == nil)
        #expect(MetadataKeyLookup.service == "org.flayer.metadata" && MetadataKeyLookup.bundleResourceName == "MetadataKeys")
    }

    @Test func aSavedKeyIsNormalisedAndWrittenToTheStoreOnlyWhenValid() throws {
        let store = RecordingCredentials()
        let keys = MetadataKeyLookup.fake(store: store)
        let accepted = try keys.saveTMDBKey("  \(OnlineFixtures.key.uppercased())\n")
        #expect(accepted)
        #expect(store.writes == 1 && keys.tmdbKey()?.secret.reveal() == OnlineFixtures.key)
        let refused = try keys.saveTMDBKey("12345")
        #expect(!refused && store.writes == 1)
        try keys.removeSavedTMDBKey()
        #expect(keys.tmdbKey() == nil)
    }

    @Test func aMainBundleWithoutTheResourceHasNoBuiltInKey() {
        #expect(MetadataKeyLookup.mainBundleResource() == nil, "the source tree and a test run have no key resource")
    }

    // MARK: 401 and secrecy

    @Test func a401TurnsTMDBOffForTheSessionWithoutAnyMessage() async throws {
        var router = movieRouter()
        router.statuses = [.tmdb: 401]
        let r = try rig(router)
        defer { finish(r) }
        let client = try #require(r.service.tmdbClient())
        #expect(client.isAvailable)
        await #expect(throws: ArtworkOnlineError.unavailable) { _ = try await client.match(for: ArtworkQuery(title: "Quiet Salt", year: 2020, kind: .film)) }
        #expect(!client.isAvailable)
        let sent = r.transport.count
        await #expect(throws: ArtworkOnlineError.unavailable) { _ = try await client.match(for: ArtworkQuery(title: "Another Film", kind: .film)) }
        #expect(r.transport.count == sent, "no further request")
        // A title is still answered by the other services, and the refused key is not an error state.
        r.transport.update { $0.bangumi = [OnlineFixtures.bangumiRow(id: 3, name: "Quiet Salt", date: "2020-03-01", type: 6, platform: "电影")] }  // l10n-ignore
        let outcome = await r.resolver.resolve(ArtworkItem(url: film))
        #expect(outcome.source == .online && outcome.record?.provider == "bangumi" && outcome.report.httpRequestsByService["tmdb"] == nil)
        // A new key gets its chance: the service builds a new client.
        let keys = r.service.keys
        try keys.saveTMDBKey(OnlineFixtures.otherKey)
        #expect(r.service.tmdbClient()?.isAvailable == true)
    }

    @Test func theKeyNeverAppearsInAnErrorADescriptionOrAReport() async throws {
        var router = movieRouter()
        let key = OnlineFixtures.key
        var texts: [String] = []
        let secret = MetadataSecret(key)
        let resolved = ResolvedMetadataKey(secret: secret, origin: .saved)
        texts += ["\(secret)", String(describing: secret), String(reflecting: secret), "\(resolved)", String(reflecting: resolved), "\(Mirror(reflecting: secret).children.count)"]
        for status in [401, 403, 404, 429, 500, 503] {
            router.statuses = [.tmdb: status]
            let transport = FakeArtworkTransport(router)
            let client = tmdbClient(transport)
            do { _ = try await client.match(for: ArtworkQuery(title: "Quiet Salt", year: 2020, kind: .film)) } catch {
                texts += ["\(error)", error.localizedDescription, String(reflecting: error), String(describing: error)]
            }
            texts += ["\(client)", String(reflecting: client)]
        }
        for failing in [ArtworkOnlineError.network, .timeout, .tooLarge, .redirectRefused, .hostNotAllowed, .badResponse, .http(500), .unauthorized, .rateLimited, .backedOff, .disabled, .unavailable] {
            texts += [failing.description, failing.localizedDescription, "\(failing)"]
        }
        for text in texts { #expect(!text.contains(key), "a description holds the key") }
        let r = try rig(movieRouter())
        defer { finish(r) }
        let outcome = await r.resolver.resolve(ArtworkItem(url: film))
        let report = "\(outcome.report) \(outcome.record as Any) \(await r.resolver.statistics)"
        #expect(!report.contains(key))
    }

    private func tmdbClient(_ transport: FakeArtworkTransport) -> TMDBClient {
        TMDBClient(key: ResolvedMetadataKey(secret: MetadataSecret(OnlineFixtures.key), origin: .saved),
                   queue: ArtworkRequestQueue(transport: transport, clock: FakeArtworkClock()), clock: FakeArtworkClock(), userAgent: "Flayer/test")
    }

    // MARK: Expiry

    @Test func aDownloadedPosterExpiresAfterSixMonthsAndIsThenFetchedAgainOrDropped() async throws {
        let r = try rig(movieRouter())
        defer { finish(r) }
        let first = await r.resolver.resolve(ArtworkItem(url: film))
        let record = try #require(first.record)
        let fetched = record.fetchedAt
        let expires = try #require(record.expiresAt)
        #expect(first.source == .online && abs(expires.timeIntervalSince(fetched) - 180 * 86_400) < 10)
        let asked = r.transport.count
        r.clock.advance(days: 179)
        let still = await r.resolver.resolve(ArtworkItem(url: film))
        #expect(still.reusedExisting && still.source == .online && r.transport.count == asked)
        r.clock.advance(days: 2)
        let fresh = await r.resolver.resolve(ArtworkItem(url: film))
        #expect(fresh.source == .online && !fresh.reusedExisting && r.transport.count > asked, "fetched again")
        let renewed = try #require(fresh.record)
        #expect(renewed.fetchedAt > fetched)
        // Expired again with the switch off: the poster is dropped and the generated one is shown; nothing is asked.
        let count = r.transport.count
        r.clock.advance(days: 181)
        await r.resolver.setOnlineEnabled(false)
        let dropped = await r.resolver.resolve(ArtworkItem(url: film))
        #expect(dropped.source == .generated && r.transport.count == count)
    }
}

/// Real network, never part of a normal run: `FLAYER_ARTWORK_NETWORK_TEST=1` asks Bangumi and TVmaze about a few long-established
/// public titles (one request per title) and checks that a plausible poster address on an allowed host comes back.
/// `FLAYER_ARTWORK_NETWORK_TEST_TMDB=1` adds TMDB with the release key read from the Keychain at run time; only the owner runs that one.
@Suite("Online artwork: real network (gated)", .serialized)
struct OnlineArtworkNetworkSmokeTests {
    private static let enabled = ProcessInfo.processInfo.environment["FLAYER_ARTWORK_NETWORK_TEST"] == "1"
    private static let tmdbEnabled = ProcessInfo.processInfo.environment["FLAYER_ARTWORK_NETWORK_TEST_TMDB"] == "1"
    private let agent = OnlineArtworkService.userAgent

    private func queue() -> ArtworkRequestQueue { ArtworkRequestQueue() }

    @Test(.enabled(if: OnlineArtworkNetworkSmokeTests.enabled), arguments: [("魔法少女小圆", 2011), ("进击的巨人", 2013), ("星际牛仔", 1998)])
    func bangumiAnswersForLongEstablishedAnime(title: String, year: Int) async throws {
        let client = BangumiClient(queue: queue(), userAgent: agent)
        let match = try #require(try await client.match(for: ArtworkQuery(title: title, year: year, kind: .anime)), "\(title)")
        #expect(ArtworkNetworkPolicy.permits(match.imageURL, service: .bangumi, isImage: true) && match.imageURL.scheme == "https")
        #expect(match.similarity >= ArtworkTitleMatcher.threshold)
    }

    @Test(.enabled(if: OnlineArtworkNetworkSmokeTests.enabled), arguments: [("Breaking Bad", 2008), ("The Wire", 2002), ("Attack on Titan", 2013)])
    func tvmazeAnswersForLongEstablishedShows(title: String, year: Int) async throws {
        let client = TVmazeClient(queue: queue(), userAgent: agent)
        let match = try #require(try await client.match(for: ArtworkQuery(title: title, year: year, kind: .series)), "\(title)")
        #expect(ArtworkNetworkPolicy.permits(match.imageURL, service: .tvmaze, isImage: true) && match.imageURL.scheme == "https")
    }

    @Test(.enabled(if: OnlineArtworkNetworkSmokeTests.tmdbEnabled), arguments: [("Casablanca", 1942, MediaKindGuess.film), ("Breaking Bad", 2008, MediaKindGuess.series)])
    func tmdbAnswersWithTheReleaseKey(title: String, year: Int, kind: MediaKindGuess) async throws {
        // The key is read from the release Keychain item in this process and goes nowhere but the request. Never printed.
        let output = try Self.releaseKey()
        let client = TMDBClient(key: ResolvedMetadataKey(secret: MetadataSecret(output), origin: .builtIn), queue: queue(), userAgent: agent)
        let match = try #require(try await client.match(for: ArtworkQuery(title: title, year: year, kind: kind)), "\(title)")
        #expect(ArtworkNetworkPolicy.permits(match.imageURL, service: .tmdb, isImage: true))
    }

    private static func releaseKey() throws -> String {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/security")
        process.arguments = ["find-generic-password", "-s", "app.flayer.release.tmdb", "-a", "flayer", "-w"]
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice
        try process.run()
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        guard process.terminationStatus == 0, let text = MetadataKeyLookup.normalized(String(decoding: data, as: UTF8.self)) else { throw ArtworkOnlineError.unauthorized }
        return text
    }
}
