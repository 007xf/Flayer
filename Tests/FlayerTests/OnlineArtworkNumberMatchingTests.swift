import Foundation
import Testing
@testable import Flayer

private func candidate(_ id: String, _ names: [String], year: Int? = nil) -> ArtworkCandidate {
    ArtworkCandidate(providerID: id, names: names, year: year, imageText: "x", kindMatches: true)
}

@Suite("Online artwork: sequel and season numbers")
struct OnlineArtworkNumberMatchingTests {
    @Test(arguments: [
        ("Paper Lanterns II", "Paper Lanterns 2"), ("Paper Lanterns 2", "Paper Lanterns II"), ("Paper Lanterns Part Two", "Paper Lanterns 2"),
        ("Paper Lanterns Part 2", "Paper Lanterns II"), ("Paper Lanterns Pt. 2", "Paper Lanterns 2"), ("Paper Lanterns pt 2", "Paper Lanterns Part II"),
        ("Paper Lanterns II: Embers", "Paper Lanterns 2: Embers"), ("Paper Lanterns XII", "Paper Lanterns 12"), ("Paper Lanterns XX", "Paper Lanterns 20"),
        ("Paper Lanterns ２", "Paper Lanterns II"), ("Ｐaper Ｌanterns Ⅱ", "Paper Lanterns 2"), ("星河旅人2", "星河旅人 II"), ("星河旅人 第二部", "星河旅人 2"),
        ("Paper Lanterns III", "Paper Lanterns 3"), ("Paper Lanterns IV", "Paper Lanterns 4"), ("Paper Lanterns Part Ten", "Paper Lanterns X"),
    ])
    func theSameNumberInAnySpellingIsTheSameTitle(a: String, b: String) {
        #expect(ArtworkTitleMatcher.similarity(a, b) == 1, "\(a) / \(b)")
    }

    @Test(arguments: [
        // The wrong accepts of long titles: 0.857 similar, but another instalment.
        ("Paper Lanterns II", "Paper Lanterns"), ("Paper Lanterns", "Paper Lanterns II"), ("Harbour Lantern Festival 2", "Harbour Lantern Festival"),
        ("Harbour Lantern Festival", "Harbour Lantern Festival Part Two"), ("Paper Lanterns II", "Paper Lanterns III"), ("Paper Lanterns II", "Paper Lanterns 3"),
        ("Paper Lanterns Part 2", "Paper Lanterns Part 3"), ("星河旅人 II", "星河旅人"), ("星河旅人", "星河旅人 第二部"),
    ])
    func anotherNumberOrNoNumberIsAnotherTitle(a: String, b: String) {
        #expect(ArtworkTitleMatcher.similarity(a, b) == 0, "\(a) / \(b)")
    }

    @Test func numbersInTheMiddleOfATitleStillHaveToAgree() {
        #expect(ArtworkTitleMatcher.similarity("Rebuild 1.0 Harbour", "Rebuild 2.0 Harbour") == 0)
        #expect(ArtworkTitleMatcher.similarity("Rebuild 2.0 Harbour", "Rebuild 2.0 Harbour") == 1)
        // "x" between words is a word, not ten.
        #expect(ArtworkTitleMatcher.form(of: "Spy x Harbour").number == nil)
    }

    @Test(arguments: [
        ("Silver Corridor 第2季", 2), ("Silver Corridor 第二季", 2), ("Silver Corridor 第２季", 2), ("Silver Corridor Season 2", 2), ("Silver Corridor Season Two", 2),
        ("Silver Corridor S2", 2), ("Silver Corridor S02", 2), ("Silver Corridor 2nd Season", 2), ("Silver Corridor Second Season", 2), ("Silver Corridor 3rd Season", 3),
        ("Silver Corridor 第一季", 1), ("Silver Corridor 第三季", 3), ("Silver Corridor 第四季", 4), ("Silver Corridor 第五季", 5), ("Silver Corridor 第六季", 6),
        ("Silver Corridor 第七季", 7), ("Silver Corridor 第八季", 8), ("Silver Corridor 第九季", 9), ("Silver Corridor 第十季", 10), ("Silver Corridor 第十二季", 12),
        ("Silver Corridor 第二期", 2), ("银色回廊第二季", 2), ("Silver Corridor Season 2: Embers", 2),
    ])
    func everySeasonSpellingGivesTheSameSeasonAndTheSameWords(text: String, season: Int) {
        let form = ArtworkTitleMatcher.form(of: text)
        #expect(form.season == season && form.number == nil, "\(text)")
        let bare = ArtworkTitleMatcher.form(of: text.hasPrefix("银色") ? "银色回廊" : "Silver Corridor" + (text.hasSuffix(": Embers") ? ": Embers" : ""))
        #expect(form.core == bare.core, "\(text)")
    }

    @Test func aSeasonMarkerAndAPartCanFollowEachOther() {
        let form = ArtworkTitleMatcher.form(of: "Silver Corridor Season 3 Part 2")
        #expect(form.season == 3 && form.number == 2 && form.core == ArtworkTitleMatcher.normalize("Silver Corridor"))
    }

    @Test func aTitleThatIsOnlyAMarkerKeepsIt() {
        #expect(ArtworkTitleMatcher.form(of: "II").core == "ii" && ArtworkTitleMatcher.form(of: "II").number == nil)
        #expect(ArtworkTitleMatcher.form(of: "S2").season == nil)
    }

    @Test func aSeasonInTheQueryIsIgnoredWhenTheCandidateIsTheSeriesItself() {
        for query in ["星河旅人 第2季", "星河旅人 第二季", "Star River Traveller Season 2", "Star River Traveller S2"] {
            let names = query.hasPrefix("星河") ? "星河旅人" : "Star River Traveller"
            let found = ArtworkTitleMatcher.best(for: ArtworkQuery(title: query, year: nil, kind: .anime), among: [candidate("1", [names])])
            #expect(found?.candidate.providerID == "1", "\(query)")
        }
    }

    @Test func theEntryWithTheSeasonAskedForWinsOverTheSeriesEntryAndOverOtherSeasons() {
        let rows = [candidate("base", ["Star River Traveller"]), candidate("s2", ["Star River Traveller 2nd Season"]), candidate("s3", ["Star River Traveller Season 3"])]
        for query in ["Star River Traveller 第二季", "Star River Traveller S2", "Star River Traveller Season Two", "Star River Traveller 2"] {
            #expect(ArtworkTitleMatcher.best(for: ArtworkQuery(title: query, kind: .anime), among: rows)?.candidate.providerID == "s2", "\(query)")
            #expect(ArtworkTitleMatcher.best(for: ArtworkQuery(title: query, kind: .anime), among: rows.reversed())?.candidate.providerID == "s2", "reversed: \(query)")
        }
        #expect(ArtworkTitleMatcher.best(for: ArtworkQuery(title: "Star River Traveller S3", kind: .anime), among: rows)?.candidate.providerID == "s3")
        // Another season is not the one asked for, and the plain title is not a season entry.
        #expect(ArtworkTitleMatcher.best(for: ArtworkQuery(title: "Star River Traveller S4", kind: .anime), among: [rows[1], rows[2]]) == nil)
        #expect(ArtworkTitleMatcher.best(for: ArtworkQuery(title: "Star River Traveller", kind: .anime), among: [rows[1], rows[2]]) == nil)
        #expect(ArtworkTitleMatcher.best(for: ArtworkQuery(title: "Star River Traveller", kind: .anime), among: rows)?.candidate.providerID == "base")
    }

    @Test func aBareNumberInTheQueryStandsForTheSeasonOfASeasonEntry() {
        let season = candidate("s2", ["星河旅人 第2季"])
        #expect(ArtworkTitleMatcher.best(for: ArtworkQuery(title: "星河旅人2", kind: .anime), among: [season])?.candidate.providerID == "s2")
        #expect(ArtworkTitleMatcher.best(for: ArtworkQuery(title: "星河旅人 第二季", kind: .anime), among: [candidate("n", ["星河旅人 2"])])?.candidate.providerID == "n")
        #expect(ArtworkTitleMatcher.best(for: ArtworkQuery(title: "星河旅人", kind: .anime), among: [season]) == nil)
    }

    @Test func aSequelEntryIsNeverTheAnswerForTheBaseTitleAndTheBaseEntryNeverForTheSequel() {
        let longBase = "Harbour Lantern Festival"
        #expect(ArtworkTitleMatcher.best(for: ArtworkQuery(title: longBase + " II", kind: .film), among: [candidate("1", [longBase])]) == nil)
        #expect(ArtworkTitleMatcher.best(for: ArtworkQuery(title: longBase, kind: .film), among: [candidate("2", [longBase + " II"])]) == nil)
        #expect(ArtworkTitleMatcher.best(for: ArtworkQuery(title: longBase + " 2", kind: .film), among: [candidate("1", [longBase]), candidate("2", [longBase + " II"])])?.candidate.providerID == "2")
    }

    @Test func theClientsApplyTheSameRule() throws {
        let query = ArtworkQuery(title: "Paper Lanterns II", kind: .series)
        let tvmazeRows = [OnlineFixtures.tvmazeRow(id: 1, name: "Paper Lanterns"), OnlineFixtures.tvmazeRow(id: 2, name: "Paper Lanterns 2")]
        #expect(TVmazeClient.choose(from: tvmazeRows, for: query, service: .tvmaze)?.providerID == "2")
        #expect(TVmazeClient.choose(from: [tvmazeRows[0]], for: query, service: .tvmaze) == nil)
        let bangumi = [OnlineFixtures.bangumiRow(id: 1, name: "Sora no Toride", nameCN: "天空要塞"), OnlineFixtures.bangumiRow(id: 2, name: "Sora no Toride 2nd Season", nameCN: "天空要塞 第二季")]
        #expect(BangumiClient.choose(from: bangumi, for: ArtworkQuery(title: "天空要塞 第2季", kind: .anime), service: .bangumi)?.providerID == "2")
        #expect(BangumiClient.choose(from: [bangumi[0]], for: ArtworkQuery(title: "天空要塞 第2季", kind: .anime), service: .bangumi)?.providerID == "1")
        #expect(BangumiClient.choose(from: [bangumi[1]], for: ArtworkQuery(title: "天空要塞", kind: .anime), service: .bangumi) == nil)
        let movies = [OnlineFixtures.tmdbMovie(id: 1, title: "Paper Lanterns"), OnlineFixtures.tmdbMovie(id: 2, title: "Paper Lanterns 2")]
        #expect(TMDBClient.choose(from: movies, for: ArtworkQuery(title: "Paper Lanterns II", kind: .film), media: .movie)?.id == "2")
        #expect(TMDBClient.choose(from: [movies[0]], for: ArtworkQuery(title: "Paper Lanterns II", kind: .film), media: .movie) == nil)
    }
}

@Suite("Online artwork: Traditional and Simplified Chinese")
struct OnlineArtworkChineseScriptTests {
    @Test(arguments: [
        ("銀色回廊", "银色回廊"), ("银色回廊", "銀色回廊"), ("夜航列車的最後一站", "夜航列车的最后一站"), ("燈塔守望者", "灯塔守望者"),
        ("銀色回廊 第二季", "银色回廊 第2季"), ("銀色回廊 第二季", "銀色回廊 2nd Season"), ("風之谷 II", "风之谷 2"),
    ])
    func bothScriptsCompareEqual(a: String, b: String) {
        #expect(ArtworkTitleMatcher.similarity(a, b) == 1, "\(a) / \(b)")
    }

    @Test func kanaAndLatinTitlesAreNotChangedByTheTransform() {
        #expect(ArtworkTitleMatcher.normalize("ガンマ要塞 Quiet Salt") == "ガンマ要塞quietsalt")
        #expect(ArtworkTitleMatcher.similarity("ガンマ要塞", "カンマ要塞") < ArtworkTitleMatcher.threshold, "a voicing mark still counts")
        #expect(ArtworkTitleMatcher.similarity("銀色回廊", "金色回廊") < ArtworkTitleMatcher.threshold, "other characters still differ")
    }

    @Test func aTraditionalQueryFindsASimplifiedRowAndWhatIsSentStaysAsTyped() async throws {
        let rows = [OnlineFixtures.bangumiRow(id: 5, name: "Silver Corridor", nameCN: "银色回廊", date: "2019-04-01")]
        let query = ArtworkQuery(title: "銀色回廊", year: 2019, kind: .anime)
        #expect(BangumiClient.choose(from: rows, for: query, service: .bangumi)?.providerID == "5")
        let body = try #require(BangumiClient.requestBody(for: query))
        #expect(String(decoding: body, as: UTF8.self).contains("銀色回廊"))
        let transport = FakeArtworkTransport()
        transport.update { $0.tvmaze = [OnlineFixtures.tvmazeRow(id: 3, name: "银色回廊", premiered: "2019-04-01")] }
        let client = TVmazeClient(queue: ArtworkRequestQueue(transport: transport, clock: FakeArtworkClock()), userAgent: "Flayer/test")
        #expect(try await client.match(for: ArtworkQuery(title: "銀色回廊", year: 2019, kind: .series))?.providerID == "3")
        #expect(transport.requests.first?.url.absoluteString.contains("%E9%8A%80%E8%89%B2%E5%9B%9E%E5%BB%8A") == true)
    }
}
