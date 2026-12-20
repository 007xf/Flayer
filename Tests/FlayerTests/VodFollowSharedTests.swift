import Foundation
import Testing
@testable import Flayer

/// The rules the 追更 list, the 影视 detail and the home screen's 剧集更新 share (app-shell 8, vod-page 5.5).
@MainActor
@Suite("Shared follow rules")
struct VodFollowSharedTests {
    private func title(_ name: String, year: Int? = nil, season: Int? = nil) -> VodTitle {
        VodTitle(id: "m:\(name)", titleKey: "k-\(name)", title: name, year: year, season: season, offers: [])
    }

    private func record(_ name: String, year: Int? = nil, season: Int? = nil, at date: Date = Date(timeIntervalSince1970: 1_750_000_000)) -> VodFollowRecord {
        VodFollowRecord(id: UUID(), title: name, year: year, season: season, subscribedAt: date, watchedThrough: 0, preferences: .init(), nextCheck: date)
    }

    // MARK: Texts

    @Test func everyFollowErrorHasItsOwnTextExceptDisabled() {
        let expected: [VodFollowError: String] = [
            .invalidInput: "片名、年份或季数不符合要求。",  // l10n-ignore
            .notFound: "找不到这条追更记录，可能已经取消。",  // l10n-ignore
            .ambiguous: "影视源里有多部同名的剧，暂时无法确定是哪一部。",  // l10n-ignore
            .noSources: "没有可用的影视源。",  // l10n-ignore
            .unavailable: "影视源暂时没有回应，请稍后重试。",  // l10n-ignore
            .stale: "追更记录已经变化，请重试。",  // l10n-ignore
            .storage: "无法读写追更记录。",  // l10n-ignore
            .conflict: "追更记录刚被别处修改，请重试。",  // l10n-ignore
        ]
        FlayerL10n.$override.withValue(.zhHans) {
            #expect(VodFollowListRules.message(for: .disabled) == nil)
            for (error, text) in expected { #expect(VodFollowListRules.message(for: error) == text, "\(error)") }
            #expect(VodFollowListRules.message(for: .limit) == "追更数量已达上限（\(VodFollowState.maximumSubscriptions) 部）。先取消一些不再看的剧。")  // l10n-ignore
        }
        #expect(Set(VodFollowError.allCases_forTests).count == 10)
    }

    @Test(arguments: FlayerL10n.Language.allCases)
    func everyTextIsTranslatedAndTheLimitKeepsItsNumber(language: FlayerL10n.Language) {
        FlayerL10n.$override.withValue(language) {
            for error in VodFollowError.allCases_forTests where error != .disabled {
                let text = VodFollowListRules.message(for: error) ?? ""
                #expect(!text.isEmpty, "\(language) \(error)")
                if ![.zhHans, .zhHant, .ja].contains(language) { #expect(text.range(of: "[\\u4E00-\\u9FFF]", options: .regularExpression) == nil, "\(language) \(error): \(text)") }
            }
            #expect(VodFollowListRules.message(for: .limit)?.contains("\(VodFollowState.maximumSubscriptions)") == true, "\(language)")
        }
    }

    // MARK: Which record

    @Test func aRecordIsFoundByNameAndSeasonAndTheSameYearComesFirst() {
        let early = Date(timeIntervalSince1970: 1_700_000_000), late = Date(timeIntervalSince1970: 1_750_000_000)
        let a = record("时轨之门", at: late), b = record("时轨之门", at: early)  // l10n-ignore
        #expect(VodFollowRules.record(for: title("时轨之门"), in: [a, b])?.id == b.id)  // l10n-ignore
        #expect(VodFollowRules.record(for: title("星环战记"), in: [a, b]) == nil)  // l10n-ignore
        let dated = record("晴空物语", year: 2021, at: late), other = record("晴空物语", year: 2021, at: early)  // l10n-ignore
        #expect(VodFollowRules.record(for: title("晴空物语", year: 2021), in: [dated, other])?.id == other.id)  // l10n-ignore
        #expect(VodFollowRules.record(for: title("晴空物语", year: 2020), in: [dated, other]) == nil)  // l10n-ignore
        #expect(VodFollowRules.record(for: title("雾港的回声", season: 2), in: [record("雾港的回声", season: 1)]) == nil)  // l10n-ignore
    }

    // MARK: The playing flow

    /// Records what the flow did, and answers as a scenario says.
    @MainActor private final class Stage {
        var log: [String] = []
        var results: [VodTitle] = []
        var movedAwayAfter: Int?
        var checks = 0
        var canPlay = true
        var acknowledged: Set<UUID> = []

        func steps() -> VodFollowPlayback.Steps {
            .init(
                acknowledge: { [self] ids in log.append("acknowledge"); acknowledged = ids },
                presentSearch: { [self] in log.append("present") },
                search: { [self] text in log.append("search:\(text)") },
                userMovedAway: { [self] _ in
                    checks += 1
                    return movedAwayAfter.map { checks > $0 } ?? false
                },
                matches: { [self] _ in log.append("matches"); return results },
                openDetail: { [self] match in log.append("detail"); return match },
                play: { [self] _, episode in log.append("play:\(episode)"); return canPlay })
        }
    }

    private func item(_ name: String) -> VodTitle { title(name) }

    @Test func noMatchLeavesTheResultsOnScreen() async {
        let stage = Stage()
        let outcome = await VodFollowPlayback.run(record("时轨之门"), episode: 3, acknowledging: [], steps: stage.steps())  // l10n-ignore
        #expect(outcome == .results)
        #expect(stage.log == ["present", "search:时轨之门", "matches"])  // l10n-ignore
    }

    @Test func twoMatchesLeaveTheResultsOnScreen() async {
        let stage = Stage()
        stage.results = [item("时轨之门"), item("时轨之门")]  // l10n-ignore
        let outcome = await VodFollowPlayback.run(record("时轨之门"), episode: 3, acknowledging: [], steps: stage.steps())  // l10n-ignore
        #expect(outcome == .results)
        #expect(!stage.log.contains("detail") && !stage.log.contains("play:3"))
    }

    @Test func oneMatchOpensTheDetailAndPlaysTheEpisode() async {
        let stage = Stage()
        stage.results = [item("星环战记")]  // l10n-ignore
        let id = UUID()
        let outcome = await VodFollowPlayback.run(record("星环战记"), episode: 5, acknowledging: [id], steps: stage.steps())  // l10n-ignore
        #expect(outcome == .playing)
        #expect(stage.log == ["present", "search:星环战记", "matches", "detail", "acknowledge", "play:5"])  // l10n-ignore
        #expect(stage.acknowledged == [id])
    }

    @Test func withoutAnEpisodeOnlyTheDetailOpens() async {
        let stage = Stage()
        stage.results = [item("晴空物语")]  // l10n-ignore
        let outcome = await VodFollowPlayback.run(record("晴空物语"), episode: nil, acknowledging: [], steps: stage.steps())  // l10n-ignore
        #expect(outcome == .detail)
        #expect(!stage.log.contains("acknowledge") && !stage.log.contains { $0.hasPrefix("play") })
    }

    @Test func anAddressThatCannotBeHadLeavesTheDetailOpen() async {
        let stage = Stage()
        stage.results = [item("晴空物语")]  // l10n-ignore
        stage.canPlay = false
        let outcome = await VodFollowPlayback.run(record("晴空物语"), episode: 2, acknowledging: [], steps: stage.steps())  // l10n-ignore
        #expect(outcome == .detail)
    }

    @Test func leavingBeforeTheSearchEndsOpensNothing() async {
        let stage = Stage()
        stage.results = [item("雾港的回声")]  // l10n-ignore
        stage.movedAwayAfter = 0
        let outcome = await VodFollowPlayback.run(record("雾港的回声"), episode: 1, acknowledging: [], steps: stage.steps())  // l10n-ignore
        #expect(outcome == .abandoned)
        #expect(!stage.log.contains("matches") && !stage.log.contains("detail"))
    }

    @Test func leavingWhileTheDetailLoadsPlaysNothing() async {
        let stage = Stage()
        stage.results = [item("雾港的回声")]  // l10n-ignore
        stage.movedAwayAfter = 1
        let outcome = await VodFollowPlayback.run(record("雾港的回声"), episode: 1, acknowledging: [], steps: stage.steps())  // l10n-ignore
        #expect(outcome == .abandoned)
        #expect(stage.log.contains("detail") && !stage.log.contains("play:1"))
    }
}

extension VodFollowError {
    /// Every case, for the tests (the type is not `CaseIterable`).
    static let allCases_forTests: [VodFollowError] = [.disabled, .invalidInput, .notFound, .ambiguous, .noSources, .unavailable, .stale, .storage, .conflict, .limit]
}
