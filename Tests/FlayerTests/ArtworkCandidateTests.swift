import Foundation
import Testing
@testable import Flayer

private let imageHosts = Set(ArtworkService.allCases.map(\.imageHost))
private let allHosts = Set(ArtworkService.allCases.flatMap { [$0.apiHost, $0.imageHost] })

private func router() -> FakeArtworkTransport.Router {
    var router = FakeArtworkTransport.Router()
    router.tmdbMovies = [
        OnlineFixtures.tmdbMovie(id: 501, title: "Quiet Salt", date: "2020-06-05", poster: "/qs.jpg"),
        OnlineFixtures.tmdbMovie(id: 502, title: "Quiet Salt Returns", date: "2023-01-01", poster: "/qs2.jpg"),
        OnlineFixtures.tmdbMovie(id: 503, title: "Quiet Salt Adult", date: "2021-01-01", poster: "/qs3.jpg", adult: true),
        OnlineFixtures.tmdbMovie(id: 504, title: "Quiet Salt No Picture", date: "2019-01-01", poster: nil),
    ]
    router.tmdbShows = [OnlineFixtures.tmdbShow(id: 601, name: "Quiet Salt Chronicles", date: "2018-03-01", poster: "/qc.jpg")]
    router.tvmaze = [OnlineFixtures.tvmazeRow(id: 31, name: "Quiet Salt Diaries", premiered: "2017-02-02")]
    router.bangumi = [
        OnlineFixtures.bangumiRow(id: 11, name: "Quiet Salt", nameCN: "静盐", date: "2016-04-01", type: 2, platform: "TV"),
        OnlineFixtures.bangumiRow(id: 12, name: "Quiet Salt Movie", date: "2018-07-07", type: 2, platform: "剧场版"),  // l10n-ignore
        OnlineFixtures.bangumiRow(id: 13, name: "Quiet Salt Live", date: "2015-05-05", type: 6, platform: "TV"),
        OnlineFixtures.bangumiRow(id: 14, name: "Quiet Salt Hidden", date: "2014-05-05", type: 2, platform: "TV", nsfw: true),
    ]
    return router
}

@MainActor
@Suite("Artwork candidates and the user's choices", .serialized)
struct ArtworkCandidateTests {
    private struct Rig {
        let root: URL
        let library: MediaLibrary
        let store: ArtworkStore
        let clock: FakeArtworkClock
        let transport: FakeArtworkTransport
        let service: OnlineArtworkService
        let resolver: ArtworkResolver
    }

    private func rig(_ router: FakeArtworkTransport.Router = router(), online: Bool = true) throws -> Rig {
        let root = try ArtworkTestSupport.scratchFolder("candidates")
        let library = MediaLibrary(databaseURL: root.appendingPathComponent("library.sqlite"))
        let clock = FakeArtworkClock()
        let transport = FakeArtworkTransport(router)
        let store = try ArtworkStore(databaseURL: library.databaseURL, directories: library.artworkDirectories, clock: { clock.now() })
        let service = OnlineArtworkService.fake(transport: transport, clock: clock, keys: .fake(saved: OnlineFixtures.key))
        let producer = ArtworkProducer(providers: service.providers(), onlineEnabled: online, sampleFrames: false)
        return Rig(root: root, library: library, store: store, clock: clock, transport: transport, service: service,
                   resolver: ArtworkResolver(store: store, producer: producer, clock: { clock.now() }))
    }

    private func finish(_ r: Rig) {
        r.store.close()
        r.library.close()
        try? FileManager.default.removeItem(at: r.root)
    }

    private let film = URL(fileURLWithPath: "/Volumes/Private Archive/Quiet.Salt.2020.1080p.WEB-DL.mkv")

    // MARK: Listing

    @Test func aFilmSearchListsWhatTMDBAndBangumiAnswerWithoutTheConfidenceRule() async throws {
        let r = try rig()
        defer { finish(r) }
        let search = await r.resolver.searchCandidates(ArtworkQuery(title: "Quiet Salt", year: 2020, kind: .film))
        #expect(search.state == .searched && search.failedServices.isEmpty)
        let byService = Dictionary(grouping: search.candidates, by: \.service)
        #expect(Set(byService.keys) == [.tmdb, .bangumi], "TVmaze has no films")
        // TMDB: adult entries and entries without a picture are left out; the year is not a filter, the user chooses.
        #expect(byService[.tmdb]?.map(\.providerID) == ["501", "502"] && byService[.tmdb]?.allSatisfy { $0.kind == .film } == true)
        #expect(byService[.tmdb]?.map(\.year) == [2020, 2023] && byService[.tmdb]?.first?.title == "Quiet Salt")
        #expect(byService[.bangumi]?.map(\.providerID) == ["11", "12", "13"], "an adult subject is never listed")
        #expect(byService[.bangumi]?.map(\.kind) == [.anime, .film, .series] && byService[.bangumi]?.first?.title == "静盐", "the Chinese name comes first")
        for candidate in search.candidates {
            #expect(candidate.posterURL.scheme == "https" && imageHosts.contains(candidate.posterURL.host ?? ""))
            #expect(candidate.serviceName == candidate.service.displayName && candidate.id == candidate.service.rawValue + ":" + candidate.providerID)
        }
    }

    @Test func aSeriesSearchListsTVmazeAndTMDBShowsInChainOrder() async throws {
        let r = try rig()
        defer { finish(r) }
        let search = await r.resolver.searchCandidates(ArtworkQuery(title: "Quiet Salt", kind: .series))
        #expect(search.candidates.map(\.service) == [.tmdb, .tvmaze, .bangumi, .bangumi, .bangumi])
        #expect(search.candidates.first { $0.service == .tmdb }?.kind == .series && search.candidates.first { $0.service == .tvmaze }?.kind == .series)
    }

    @Test func eachServiceListsAtMostEightCandidates() async throws {
        var many = router()
        many.tvmaze = (1...20).map { OnlineFixtures.tvmazeRow(id: $0, name: "Quiet Salt \($0)", premiered: "2017-02-02") }
        let r = try rig(many)
        defer { finish(r) }
        let search = await r.resolver.searchCandidates(ArtworkQuery(title: "Quiet Salt", kind: .series))
        #expect(search.candidates.filter { $0.service == .tvmaze }.count == ArtworkCandidateLimit.perService)
    }

    @Test func aSearchSendsOnlyTheEditedTitleNeverAPathAFileNameOrAHash() async throws {
        let r = try rig()
        defer { finish(r) }
        _ = await r.resolver.searchCandidates(ArtworkQuery(title: "Quiet Salt", year: 2020, kind: .film))
        #expect(!r.transport.requests.isEmpty)
        for request in r.transport.requests {
            let text = request.url.absoluteString + " " + request.headers.map { "\($0.key)=\($0.value)" }.joined(separator: ";") + " " + (request.body.flatMap { String(data: $0, encoding: .utf8) } ?? "")
            for token in ["Private", "Archive", "1080p", "WEB-DL", ".mkv", "Volumes"] { #expect(!text.localizedCaseInsensitiveContains(token), "\(token) in a request") }
            #expect(request.url.scheme == "https" && allHosts.contains(request.url.host ?? ""))
        }
        let searches = r.transport.requests.filter { !$0.isImage }
        #expect(searches.contains { $0.url.absoluteString.contains("Quiet%20Salt") })
    }

    @Test func withMatchingOffNothingIsAskedAndTheStateSaysSo() async throws {
        let r = try rig(online: false)
        defer { finish(r) }
        let search = await r.resolver.searchCandidates(ArtworkQuery(title: "Quiet Salt", kind: .film))
        #expect(search.state == .matchingOff && search.candidates.isEmpty && r.transport.count == 0)
        let preview = await r.resolver.previewData(for: ArtworkSearchCandidate(service: .tmdb, providerID: "1", title: "x", kind: .film,
                                                                              posterURL: URL(string: "https://image.tmdb.org/t/p/w500/a.jpg")!))
        #expect(preview == nil && r.transport.count == 0)
    }

    @Test func withoutAnyServiceForTheKindTheStateSaysSo() async throws {
        let root = try ArtworkTestSupport.scratchFolder("candidates-none")
        defer { try? FileManager.default.removeItem(at: root) }
        let library = MediaLibrary(databaseURL: root.appendingPathComponent("library.sqlite"))
        defer { library.close() }
        let store = try ArtworkStore(databaseURL: library.databaseURL, directories: library.artworkDirectories)
        let resolver = ArtworkResolver(store: store, producer: ArtworkProducer(providers: [], onlineEnabled: true, sampleFrames: false))
        let search = await resolver.searchCandidates(ArtworkQuery(title: "Quiet Salt", kind: .film))
        #expect(search.state == .noServices && search.candidates.isEmpty)
        store.close()
    }

    @Test func aFailingServiceIsReportedAndTheOthersAreStillListed() async throws {
        var failing = router()
        failing.statuses = [.bangumi: 500]
        let r = try rig(failing)
        defer { finish(r) }
        let search = await r.resolver.searchCandidates(ArtworkQuery(title: "Quiet Salt", kind: .film))
        #expect(search.failedServices == [.bangumi] && search.candidates.allSatisfy { $0.service == .tmdb } && !search.candidates.isEmpty)
    }

    @Test func aPreviewFetchesOnlyThePictureOfTheCandidateFromItsImageHost() async throws {
        let r = try rig()
        defer { finish(r) }
        let search = await r.resolver.searchCandidates(ArtworkQuery(title: "Quiet Salt", kind: .film))
        let before = r.transport.count
        let candidate = try #require(search.candidates.first)
        let data = await r.resolver.previewData(for: candidate)
        #expect(data?.isEmpty == false && r.transport.count == before + 1)
        let request = try #require(r.transport.requests.last)
        #expect(request.isImage && request.url == candidate.posterURL)
    }

    // MARK: Choosing

    @Test func choosingACandidateStoresItLocksTheTitleAndAutomaticWorkLeavesItAlone() async throws {
        let r = try rig()
        defer { finish(r) }
        let search = await r.resolver.searchCandidates(ArtworkQuery(title: "Quiet Salt", year: 2020, kind: .film))
        let candidate = try #require(search.candidates.first { $0.service == .tmdb && $0.providerID == "502" })
        let record = try await r.resolver.choose(candidate, forKey: "quietsalt|2020")
        #expect(record.source == .online && record.provider == "tmdb" && record.providerID == "502" && record.userLocked)
        let stored = try #require(r.store.record(forKey: "quietsalt|2020"))
        #expect(stored.userLocked && stored.provider == "tmdb" && stored.providerID == "502" && stored.fileName.isEmpty == false)
        #expect(FileManager.default.fileExists(atPath: try #require(r.store.fileURL(for: stored)).path))
        let requests = r.transport.count
        let outcome = await r.resolver.resolve(seriesKey: "quietsalt|2020", items: [ArtworkItem(url: film)], force: true)
        #expect(outcome.reusedExisting && outcome.record?.providerID == "502" && r.transport.count == requests, "a chosen match is not searched again, not even by force")
    }

    @Test func choosingReplacesAnImageTheUserChoseBefore() async throws {
        let r = try rig()
        defer { finish(r) }
        let file = r.root.appendingPathComponent("mine.png")
        try ArtworkTestSupport.png(width: 300, height: 450, seed: 3).write(to: file)
        let first = try await r.resolver.chooseImage(at: file, forKey: "quietsalt|2020")
        #expect(first.source == .user && first.userLocked)
        let userFile = try #require(r.store.fileURL(for: first))
        let search = await r.resolver.searchCandidates(ArtworkQuery(title: "Quiet Salt", kind: .film))
        try await r.resolver.choose(try #require(search.candidates.first), forKey: "quietsalt|2020")
        let now = try #require(r.store.record(forKey: "quietsalt|2020"))
        #expect(now.source == .online && now.userLocked && !FileManager.default.fileExists(atPath: userFile.path))
    }

    @Test func choosingWithMatchingOffOrWithAPictureThatCannotBeFetchedChangesNothing() async throws {
        let off = try rig(online: false)
        defer { finish(off) }
        let candidate = ArtworkSearchCandidate(service: .tmdb, providerID: "502", title: "Quiet Salt Returns", kind: .film, posterURL: URL(string: "https://image.tmdb.org/t/p/w500/qs2.jpg")!)
        await #expect(throws: ArtworkChoiceError.matchingOff) { try await off.resolver.choose(candidate, forKey: "quietsalt|2020") }
        #expect(off.store.record(forKey: "quietsalt|2020") == nil && off.transport.count == 0)

        var gone = router()
        gone.imageStatus = 404
        let r = try rig(gone)
        defer { finish(r) }
        let search = await r.resolver.searchCandidates(ArtworkQuery(title: "Quiet Salt", kind: .film))
        await #expect(throws: ArtworkChoiceError.noPicture) { try await r.resolver.choose(try #require(search.candidates.first), forKey: "quietsalt|2020") }
        #expect(r.store.record(forKey: "quietsalt|2020") == nil)

        var broken = router()
        broken.imageData = Data("this is not a picture".utf8)
        let s = try rig(broken)
        defer { finish(s) }
        let list = await s.resolver.searchCandidates(ArtworkQuery(title: "Quiet Salt", kind: .film))
        await #expect(throws: ArtworkChoiceError.unusablePicture) { try await s.resolver.choose(try #require(list.candidates.first), forKey: "quietsalt|2020") }
        #expect(s.store.record(forKey: "quietsalt|2020") == nil)
    }

    @Test func anImageTheUserChoosesIsValidatedStoredAndLocksTheTitleUntilItIsRestored() async throws {
        let r = try rig(online: false)
        defer { finish(r) }
        let bad = r.root.appendingPathComponent("notes.png")
        try Data("plain text, not a picture".utf8).write(to: bad)
        await #expect(throws: ArtworkImageError.self) { try await r.resolver.chooseImage(at: bad, forKey: "quietsalt|2020") }
        #expect(r.store.record(forKey: "quietsalt|2020") == nil)

        let good = r.root.appendingPathComponent("mine.png")
        try ArtworkTestSupport.png(width: 300, height: 450, seed: 8).write(to: good)
        let record = try await r.resolver.chooseImage(at: good, forKey: "quietsalt|2020")
        #expect(record.source == .user && record.userLocked && record.width <= 600 && record.height <= 900)
        let outcome = await r.resolver.resolve(seriesKey: "quietsalt|2020", items: [ArtworkItem(url: film)], force: true)
        #expect(outcome.source == .user && outcome.reusedExisting, "automatic work does not replace the user's image")

        try await r.resolver.restoreAutomatic(forKey: "quietsalt|2020")
        #expect(r.store.record(forKey: "quietsalt|2020") == nil)
        let again = await r.resolver.resolve(seriesKey: "quietsalt|2020", items: [ArtworkItem(url: film)])
        #expect(again.source == .generated, "back to the source order")
    }

    // MARK: The online step is separate from the first run

    @Test func aRunWithoutTheOnlineStepMakesTheGeneratedPosterAtOnceAndALaterRunAsksTheServices() async throws {
        let r = try rig()
        defer { finish(r) }
        let first = await r.resolver.resolve(seriesKey: "quietsalt|2020", items: [ArtworkItem(url: film)], onlineAllowed: false)
        #expect(first.source == .generated && r.transport.count == 0, "nothing was asked")
        let kept = await r.resolver.resolve(seriesKey: "quietsalt|2020", items: [ArtworkItem(url: film)], onlineAllowed: false)
        #expect(kept.reusedExisting && r.transport.count == 0)
        let second = await r.resolver.resolve(seriesKey: "quietsalt|2020", items: [ArtworkItem(url: film)])
        #expect(second.source == .online && second.record?.provider == "tmdb" && r.transport.count > 0)
    }

    // MARK: Reading the services' answers

    @Test func theRowParsersSkipAdultEntriesAndEntriesWithoutAPoster() {
        let tmdb = TMDBClient.candidateRows(from: [
            OnlineFixtures.tmdbMovie(id: 1, title: "A One"), OnlineFixtures.tmdbMovie(id: 2, title: "B Two", adult: true),
            OnlineFixtures.tmdbMovie(id: 3, title: "C Three", poster: nil), OnlineFixtures.tmdbMovie(id: 4, title: "D Four", poster: "/../x.jpg"),
        ], media: .movie)
        #expect(tmdb.map(\.id) == ["1"])
        let tvmaze = TVmazeClient.candidates(from: [OnlineFixtures.tvmazeRow(id: 1, name: "One"), OnlineFixtures.tvmazeRow(id: 2, name: "Two", image: nil),
                                                   OnlineFixtures.tvmazeRow(id: 3, name: "Three", image: "https://evil.example.com/a.jpg")], service: .tvmaze)
        #expect(tvmaze.map(\.providerID) == ["1"], "a picture off the service's image host is no candidate")
        let bangumi = BangumiClient.candidates(from: [OnlineFixtures.bangumiRow(id: 1, name: "One", image: "http://lain.bgm.tv/pic/1.jpg"),
                                                     OnlineFixtures.bangumiRow(id: 2, name: "Two", image: nil)], service: .bangumi)
        #expect(bangumi.map(\.providerID) == ["1"] && bangumi[0].posterURL.scheme == "https", "an http address is upgraded, never used as it is")
    }
}
