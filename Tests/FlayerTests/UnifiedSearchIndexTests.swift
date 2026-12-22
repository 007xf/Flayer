import Foundation
import Testing
@testable import Flayer

@MainActor
@Suite("Search: indexed ranking and online re-entry")
struct UnifiedSearchIndexTests {
    private let gate = "时轨之门", star = "星环战记", sky = "晴空物语", harbor = "雾港的回声" // l10n-ignore

    private func movie(_ id: String, _ name: String, _ timestamp: Int = 1) -> CinemaTitle {
        let entry = CinemaEntry(id: id, title: name, isFilm: true, stableURL: URL(fileURLWithPath: "/fixture/\(id)"))
        return CinemaTitle(id: id, title: name, year: 2024, category: .movie, entries: [entry],
                           addedAt: Date(timeIntervalSince1970: Double(timestamp)))
    }

    @Test func precomputedKeysKeepDirectSubstringPinyinInitialsExtraAndMissingScores() {
        let candidates = [(gate, ["2024", harbor]), (star, ["2024"]), (sky, [gate]), (harbor, [sky])]
        for (title, extras) in candidates {
            let keys = MediaSearchRules.Keys(title: title, extras: extras)
            for query in ["时轨", "之门", "sgzm", "shigui", "guizhi", "2024", "wugang", "时轨 2024", "1899", "  "] {
                #expect(MediaSearchRules.score(terms: MediaSearchRules.terms(for: query), keys: keys)
                        == MediaSearchRules.matchScore(query: query, title: title, extraFields: extras))
            }
        }
        let exact = MediaSearchRules.Keys(title: gate, extras: [harbor])
        let scores: [(String, Int?)] = [("时轨", 30), ("之门", 20), ("sgzm", 15), ("shigui", 15),
                                        ("guizhi", 12), ("wugang", 5), ("1899", nil)]
        for (query, score) in scores {
            #expect(MediaSearchRules.score(terms: MediaSearchRules.terms(for: query), keys: exact) == score)
        }
    }

    @Test func overlayReusesKeysAndRankingUntilTheirInputsChange() throws {
        let index = MediaSearchIndex()
        var titles = [movie("a", gate, 3), movie("b", star, 2)]
        var home = try #require(titles[1].asHomeTitle())
        let lang = FlayerL10n.current
        #expect(index.results(for: gate, cinema: titles, home: [home], language: lang).cinema == [0])
        #expect(index.buildCount == 1 && index.keyBuildCount == 3 && index.scoringPassCount == 1)
        // Selection moves or an online partial redraws the overlay with identical local inputs.
        _ = index.results(for: gate, cinema: titles, home: [home], language: lang)
        #expect(index.buildCount == 1 && index.keyBuildCount == 3 && index.scoringPassCount == 1)
        #expect(index.results(for: "2024", cinema: titles, home: [home], language: lang).cinema == [0, 1])
        #expect(index.buildCount == 1 && index.keyBuildCount == 3 && index.scoringPassCount == 2)
        titles[0].title = sky
        #expect(index.results(for: gate, cinema: titles, home: [home], language: lang).cinema.isEmpty)
        #expect(index.keyBuildCount == 4)
        titles[1].tags = [harbor]
        #expect(index.results(for: harbor, cinema: titles, home: [home], language: lang).cinema == [1])
        #expect(index.keyBuildCount == 5)
        home.collectionName = harbor
        #expect(index.results(for: harbor, cinema: titles, home: [home], language: lang).home == [0])
        #expect(index.keyBuildCount == 6)
        let alternate: FlayerL10n.Language = lang == .en ? .zhHans : .en
        _ = index.results(for: harbor, cinema: titles, home: [home], language: alternate)
        #expect(index.keyBuildCount == 9)
        titles[1].lastPlayedAt = Date.distantFuture
        #expect(index.results(for: "2024", cinema: titles, home: [home], language: alternate).cinema == [1, 0])
        #expect(index.keyBuildCount == 9)
        titles.removeFirst()
        #expect(index.results(for: harbor, cinema: titles, home: [home], language: alternate).cinema == [0])
    }

    @Test func changingInterfaceLanguageInvalidatesCategoryAndHomeCaption() throws {
        let index = MediaSearchIndex()
        let film = movie("a", gate)
        var home = try #require(film.asHomeTitle())
        home.year = nil
        home.caption = .episodeCount(9)
        let zh = FlayerL10n.$override.withValue(.zhHans) {
            let category = MediaSearchRules.cinemaCategoryLabel(.movie), caption = home.captionText
            #expect(index.results(for: category, cinema: [film], home: [home], language: FlayerL10n.current).cinema == [0])
            #expect(index.results(for: caption, cinema: [film], home: [home], language: FlayerL10n.current).home == [0])
            return (category, caption)
        }
        FlayerL10n.$override.withValue(.en) {
            let category = MediaSearchRules.cinemaCategoryLabel(.movie), caption = home.captionText
            #expect(zh.0 != category && zh.1 != caption)
            #expect(index.results(for: category, cinema: [film], home: [home], language: FlayerL10n.current).cinema == [0])
            #expect(index.results(for: caption, cinema: [film], home: [home], language: FlayerL10n.current).home == [0])
            #expect(index.results(for: zh.0, cinema: [film], home: [home], language: FlayerL10n.current).cinema.isEmpty)
            #expect(index.results(for: zh.1, cinema: [film], home: [home], language: FlayerL10n.current).home.isEmpty)
        }
        #expect(index.buildCount == 2 && index.keyBuildCount == 4)
    }

    @Test func duplicateRowKeepsTheFirstLocationAndDoesNotTrap() {
        let index = MediaSearchIndex()
        let first = movie("duplicate", star), second = movie("duplicate", gate)
        #expect(index.results(for: star, cinema: [first, second], home: [], language: .en).cinema == [0])
        #expect(MediaSearchRules.firstRowIndices(["a", "b", "a"]) == ["a": 0, "b": 1])
    }

    @Test func freshSearchingLoadedEmptyAndCancelledAgreeWithReturn() {
        let cases: [(String, VodStore.SearchPhase, Bool, Bool)] = [
            (sky, .loaded, false, false), (gate, .searching, true, true),
            (gate, .loaded, true, true), (gate, .idle, true, false), (gate, .idle, false, true)
        ]
        for (last, phase, empty, searched) in cases {
            #expect(MediaSearchRules.searched(query: gate, lastSubmitted: last, phase: phase, resultsEmpty: empty) == searched)
            let action = MediaSearchRules.returnAction(query: .media(gate), navigated: false, hasSelection: true,
                                                      vodCanSearch: true, lastOnlineQuery: last,
                                                      onlinePhase: phase, onlineResultsEmpty: empty)
            #expect(action == (searched ? .activateSelected : .searchOnline(gate)))
        }
        let selected = MediaSearchRules.returnAction(query: .media(gate), navigated: true, hasSelection: true,
                                                    vodCanSearch: true, lastOnlineQuery: gate, onlinePhase: .idle, onlineResultsEmpty: true)
        #expect(selected == .activateSelected)
    }
}
