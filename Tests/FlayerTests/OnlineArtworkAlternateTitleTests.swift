import Foundation
import Testing
@testable import Flayer

private let agent = "Flayer/test"

private func queue(_ transport: FakeArtworkTransport) -> ArtworkRequestQueue { ArtworkRequestQueue(transport: transport, clock: FakeArtworkClock()) }

private func tmdb(_ transport: FakeArtworkTransport) -> TMDBClient {
    TMDBClient(key: ResolvedMetadataKey(secret: MetadataSecret(OnlineFixtures.key), origin: .saved), queue: queue(transport), clock: FakeArtworkClock(), userAgent: agent)
}

private func keyword(_ request: ArtworkHTTPRequest) -> String? {
    request.body.flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }?["keyword"] as? String
}

@Suite("Online artwork: alternate titles")
struct OnlineArtworkAlternateTitleTests {
    @Test func theAlternateTitleIsMatchedAgainstTheNamesToo() {
        let query = ArtworkQuery(title: "寂静果园", alternateTitle: "Quiet Orchard", year: 2020, kind: .film)
        let latinOnly = ArtworkCandidate(providerID: "1", names: ["Quiet Orchard"], year: 2020, imageText: "x", kindMatches: true)
        let chineseOnly = ArtworkCandidate(providerID: "2", names: ["寂静果园"], year: 2020, imageText: "x", kindMatches: true)
        let neither = ArtworkCandidate(providerID: "3", names: ["Loud Garden"], year: 2020, imageText: "x", kindMatches: true)
        #expect(ArtworkTitleMatcher.best(for: query, among: [latinOnly])?.candidate.providerID == "1")
        #expect(ArtworkTitleMatcher.best(for: query, among: [chineseOnly])?.candidate.providerID == "2")
        #expect(ArtworkTitleMatcher.best(for: query, among: [neither]) == nil)
        #expect(ArtworkTitleMatcher.best(for: ArtworkQuery(title: "寂静果园", year: 2020, kind: .film), among: [latinOnly]) == nil, "without the alternate title there is no match")
    }

    @Test func theAlternateTitleIsOnlyAskedWhenItIsAnotherTitle() {
        #expect(ArtworkQuery(title: "寂静果园", alternateTitle: "Quiet Orchard").titles == ["寂静果园", "Quiet Orchard"])
        #expect(ArtworkQuery(title: "Quiet Orchard", alternateTitle: "quiet  ORCHARD!").titles == ["Quiet Orchard"])
        #expect(ArtworkQuery(title: "Quiet Orchard", alternateTitle: "  ").titles == ["Quiet Orchard"])
        #expect(ArtworkQuery(title: "Quiet Orchard", alternateTitle: nil).titles == ["Quiet Orchard"])
    }

    @Test func tvmazeAsksOnceMoreWithTheAlternateTitleWhenTheFirstFindsNothing() async throws {
        let transport = FakeArtworkTransport()
        transport.update { $0.tvmaze = [OnlineFixtures.tvmazeRow(id: 8, name: "Quiet Orchard", premiered: "2020-03-01")] }
        let client = TVmazeClient(queue: queue(transport), userAgent: agent)
        // The row carries the Latin name, so the first search (whatever its words) is already answered with it: one request.
        let first = try #require(try await client.match(for: ArtworkQuery(title: "Quiet Orchard", alternateTitle: "寂静果园", year: 2020, kind: .series)))
        #expect(first.providerID == "8" && transport.count == 1)
        // A service that finds nothing for the first search; the router is filled while that search is answered.
        let picky = FakeArtworkTransport()
        picky.onSend = { [weak picky] _ in picky?.update { $0.tvmaze = [OnlineFixtures.tvmazeRow(id: 8, name: "Quiet Orchard", premiered: "2020-03-01")] } }
        let second = try #require(try await TVmazeClient(queue: queue(picky), userAgent: agent).match(for: ArtworkQuery(title: "寂静果园", alternateTitle: "Quiet Orchard", year: 2020, kind: .series)))
        #expect(second.providerID == "8" && picky.count == 2, "two searches")
        let queries = picky.requests.filter { !$0.isImage }.compactMap { URLComponents(url: $0.url, resolvingAgainstBaseURL: false)?.queryItems?.first?.value }
        #expect(queries == ["寂静果园", "Quiet Orchard"])
    }

    @Test func atMostTwoSearchesAreMadeWhenNothingMatches() async throws {
        let transport = FakeArtworkTransport()
        transport.update { $0.tvmaze = [OnlineFixtures.tvmazeRow(id: 8, name: "Loud Garden")]; $0.bangumi = [OnlineFixtures.bangumiRow(id: 1, name: "Loud Garden")] }
        let tvmaze = TVmazeClient(queue: queue(transport), userAgent: agent)
        #expect(try await tvmaze.match(for: ArtworkQuery(title: "寂静果园", alternateTitle: "Quiet Orchard", kind: .series)) == nil)
        #expect(transport.requests(for: .tvmaze).count == 2)
        let bangumi = BangumiClient(queue: queue(transport), userAgent: agent)
        #expect(try await bangumi.match(for: ArtworkQuery(title: "寂静果园", alternateTitle: "Quiet Orchard", kind: .anime)) == nil)
        #expect(transport.requests(for: .bangumi).count == 2)
        #expect(transport.requests(for: .bangumi).compactMap(keyword) == ["寂静果园", "Quiet Orchard"])
        // No alternate title, or the same one: one search.
        let single = FakeArtworkTransport()
        single.update { $0.tvmaze = [] }
        _ = try await TVmazeClient(queue: queue(single), userAgent: agent).match(for: ArtworkQuery(title: "Quiet Orchard", kind: .series))
        _ = try await TVmazeClient(queue: queue(single), userAgent: agent).match(for: ArtworkQuery(title: "Quiet Orchard", alternateTitle: "quiet orchard", kind: .series))
        #expect(single.count == 2)
    }

    @Test func bangumiFindsTheEntryThroughItsOwnNameWithTheAlternateTitle() async throws {
        let transport = FakeArtworkTransport()
        transport.update { $0.bangumi = [OnlineFixtures.bangumiRow(id: 4, name: "Quiet Orchard", nameCN: "寂静果园", date: "2020-04-01")] }
        let client = BangumiClient(queue: queue(transport), userAgent: agent)
        // One row holds the two names: a combined title is matched through either, with one search.
        let match = try #require(try await client.match(for: ArtworkQuery(title: "寂静果园", alternateTitle: "Quiet Orchard", year: 2020, kind: .anime)))
        #expect(match.providerID == "4" && transport.count == 1)
    }

    @Test func tmdbAsksTheAlternateTitleOnlyAfterTheTitleMissed() async throws {
        let transport = FakeArtworkTransport()
        transport.update { $0.tmdbMovies = [OnlineFixtures.tmdbMovie(id: 7, title: "Loud Garden", poster: "/lg.jpg")] }
        let client = tmdb(transport)
        #expect(try await client.match(for: ArtworkQuery(title: "寂静果园", alternateTitle: "Quiet Orchard", kind: .film)) == nil)
        let searches = transport.requests.filter { $0.url.path == "/3/search/movie" }
        #expect(searches.count == 2 && transport.count == 2)
        let texts = searches.compactMap { URLComponents(url: $0.url, resolvingAgainstBaseURL: false)?.queryItems?.first { $0.name == "query" }?.value }
        #expect(texts == ["寂静果园", "Quiet Orchard"])

        let found = FakeArtworkTransport()
        found.update { $0.tmdbMovies = [OnlineFixtures.tmdbMovie(id: 7, title: "寂静果园", original: "Quiet Orchard", poster: "/qo.jpg")] }
        #expect(try await tmdb(found).match(for: ArtworkQuery(title: "Quiet Orchard", alternateTitle: "寂静果园", kind: .film))?.providerID == "7")
        #expect(found.requests.map(\.url.path) == ["/3/search/movie", "/3/configuration"], "found by the first title: one search")

        // Anime and unknown ask tv and movie for each title: four searches at most.
        let both = FakeArtworkTransport()
        _ = try await tmdb(both).match(for: ArtworkQuery(title: "寂静果园", alternateTitle: "Quiet Orchard", kind: .anime))
        #expect(both.requests.map(\.url.path) == ["/3/search/tv", "/3/search/movie", "/3/search/tv", "/3/search/movie"])
    }

    @Test func theProducerPassesTheAlternateTitleOfADualTitleNameAndOnlyWhenItLooksLikeATitle() async throws {
        let dual = await ArtworkIdentifier.prepare(items: [ArtworkItem(url: URL(fileURLWithPath: "/Films/寂静果园 ／ Quiet Orchard (2020) 1080p.mkv"))])
        let item = try #require(dual).representative
        #expect(item.parsed.title == "寂静果园" && item.alternateTitleForOnline == "Quiet Orchard")
        var stamp = item
        stamp.parsed.alternateTitle = "20240101 123456"
        #expect(stamp.alternateTitleForOnline == nil)
        stamp.parsed.alternateTitle = nil
        #expect(stamp.alternateTitleForOnline == nil)
    }
}
