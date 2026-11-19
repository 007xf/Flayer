import Foundation
import Testing
@testable import Flayer

private func candidate(_ id: String, _ name: String, year: Int?, series: Bool? = nil) -> ArtworkCandidate {
    ArtworkCandidate(providerID: id, names: [name], year: year, imageText: "x", kindMatches: true, isSeries: series)
}

@Suite("Online artwork: the year rule by kind")
struct OnlineArtworkYearRuleTests {
    private func accepted(_ kind: MediaKindGuess, file: Int?, premiere: Int?, series: Bool? = nil) -> Bool {
        ArtworkTitleMatcher.best(for: ArtworkQuery(title: "Quiet Salt", year: file, kind: kind), among: [candidate("1", "Quiet Salt", year: premiere, series: series)]) != nil
    }

    @Test func aFilmIsWithinOneYear() {
        #expect(accepted(.film, file: 2020, premiere: 2020) && accepted(.film, file: 2020, premiere: 2021) && accepted(.film, file: 2020, premiere: 2019))
        #expect(!accepted(.film, file: 2020, premiere: 2022) && !accepted(.film, file: 2020, premiere: 2018) && !accepted(.film, file: 2021, premiere: 2016))
        #expect(accepted(.film, file: nil, premiere: 1999) && accepted(.film, file: 2020, premiere: nil))
    }

    @Test(arguments: [MediaKindGuess.series, .anime])
    func aSeriesAcceptsTheFileYearOfAnySeasonFromThePremiereOn(kind: MediaKindGuess) {
        #expect(accepted(kind, file: 2016, premiere: 2016) && accepted(kind, file: 2015, premiere: 2016), "one year before the premiere")
        #expect(accepted(kind, file: 2021, premiere: 2016) && accepted(kind, file: 2030, premiere: 2016), "a later season")
        #expect(!accepted(kind, file: 2014, premiere: 2016), "two years before the premiere is another show")
        #expect(accepted(kind, file: nil, premiere: 2016) && accepted(kind, file: 2021, premiere: nil))
    }

    @Test func theCandidateKindDecidesWhenTheQueryKindIsUnknown() {
        #expect(accepted(.unknown, file: 2021, premiere: 2016, series: true))
        #expect(!accepted(.unknown, file: 2021, premiere: 2016, series: false))
        #expect(accepted(.unknown, file: 2017, premiere: 2016, series: false))
    }

    @Test func theNearestYearWinsAmongSeveralThatPass() {
        let query = ArtworkQuery(title: "Quiet Salt", year: 2021, kind: .series)
        let rows = [candidate("old", "Quiet Salt", year: 2005), candidate("new", "Quiet Salt", year: 2016), candidate("later", "Quiet Salt", year: 2022)]
        #expect(ArtworkTitleMatcher.best(for: query, among: rows)?.candidate.providerID == "later", "2022 is within a year before its premiere and nearest")
        #expect(ArtworkTitleMatcher.best(for: query, among: rows.dropLast())?.candidate.providerID == "new")
        #expect(ArtworkTitleMatcher.best(for: query, among: rows.reversed())?.candidate.providerID == "later")
        let film = ArtworkQuery(title: "Quiet Salt", year: 2020, kind: .film)
        let remakes = [candidate("1985", "Quiet Salt", year: 1985), candidate("2019", "Quiet Salt", year: 2019), candidate("2020", "Quiet Salt", year: 2020)]
        #expect(ArtworkTitleMatcher.best(for: film, among: remakes)?.candidate.providerID == "2020")
        #expect(ArtworkTitleMatcher.best(for: film, among: [remakes[0], remakes[1]])?.candidate.providerID == "2019")
        #expect(ArtworkTitleMatcher.best(for: film, among: [remakes[0]]) == nil)
    }

    @Test func tvmazeAcceptsALaterSeasonYear() throws {
        let rows = [OnlineFixtures.tvmazeRow(id: 1, name: "Harbour Lights", premiered: "2016-05-01")]
        #expect(TVmazeClient.choose(from: rows, for: ArtworkQuery(title: "Harbour Lights", year: 2021, kind: .series), service: .tvmaze)?.providerID == "1")
        #expect(TVmazeClient.choose(from: rows, for: ArtworkQuery(title: "Harbour Lights", year: 2013, kind: .series), service: .tvmaze) == nil)
    }

    @Test func bangumiTreatsAnAnimeFilmAsAFilmAndEverythingElseAsASeries() {
        let rows = [OnlineFixtures.bangumiRow(id: 1, name: "Sora no Toride", nameCN: "天空要塞", date: "2016-04-01")]
        #expect(BangumiClient.choose(from: rows, for: ArtworkQuery(title: "天空要塞", year: 2021, kind: .anime), service: .bangumi)?.providerID == "1")
        let film = [OnlineFixtures.bangumiRow(id: 2, name: "Sora no Toride", nameCN: "天空要塞", date: "2016-04-01", platform: "剧场版")]
        #expect(BangumiClient.choose(from: film, for: ArtworkQuery(title: "天空要塞", year: 2021, kind: .film), service: .bangumi) == nil)
        #expect(BangumiClient.choose(from: film, for: ArtworkQuery(title: "天空要塞", year: 2016, kind: .film), service: .bangumi)?.providerID == "2")
        #expect(BangumiClient.isSeries(type: 2, platform: "TV") && !BangumiClient.isSeries(type: 2, platform: "剧场版") && BangumiClient.isSeries(type: 6, platform: nil))
    }

    @Test func tmdbNeverSendsTheYearAndFindsAFileWhoseYearIsOffByOne() async throws {
        let transport = FakeArtworkTransport()
        transport.update {
            $0.tmdbMovies = [OnlineFixtures.tmdbMovie(id: 501, title: "Quiet Salt", date: "2020-06-05", poster: "/qs.jpg")]
            $0.tmdbShows = [OnlineFixtures.tmdbShow(id: 9, name: "Harbour Lights", date: "2016-01-10", poster: "/hl.jpg")]
        }
        let client = TMDBClient(key: ResolvedMetadataKey(secret: MetadataSecret(OnlineFixtures.key), origin: .saved), queue: ArtworkRequestQueue(transport: transport, clock: FakeArtworkClock()),
                                clock: FakeArtworkClock(), userAgent: "Flayer/test")
        #expect(try await client.match(for: ArtworkQuery(title: "Quiet Salt", year: 2021, kind: .film))?.providerID == "501")
        #expect(try await client.match(for: ArtworkQuery(title: "Quiet Salt", year: 2023, kind: .film)) == nil)
        #expect(try await client.match(for: ArtworkQuery(title: "Harbour Lights", year: 2021, kind: .series))?.providerID == "9", "a later season")
        let searches = transport.requests.filter { $0.url.path.hasPrefix("/3/search") }
        #expect(searches.count == 3, "one search per query")
        for search in searches {
            let names = URLComponents(url: search.url, resolvingAgainstBaseURL: false)?.queryItems?.map(\.name) ?? []
            #expect(!names.contains { $0.contains("year") }, "\(names)")
        }
    }

    @Test func theYearOfARowDecidesBetweenTMDBEntriesLocally() {
        let rows = [OnlineFixtures.tmdbMovie(id: 1, title: "Quiet Salt", date: "1985-01-01", poster: "/a.jpg"), OnlineFixtures.tmdbMovie(id: 2, title: "Quiet Salt", date: "2020-01-01", poster: "/b.jpg")]
        #expect(TMDBClient.choose(from: rows, for: ArtworkQuery(title: "Quiet Salt", year: 2020, kind: .film), media: .movie)?.id == "2")
        #expect(TMDBClient.choose(from: rows, for: ArtworkQuery(title: "Quiet Salt", year: 1986, kind: .film), media: .movie)?.id == "1")
    }
}
