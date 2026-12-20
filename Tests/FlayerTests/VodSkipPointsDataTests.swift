import Testing
@testable import Flayer

struct VodSkipPointsDataTests {
    private var markers: VodSkipPoints {
        .init(introEnd: 92, outroStart: 2_530, middle: [.init(start: 1_265, end: 1_360), .init(start: 1_800, end: 1_845)])
    }

    private func make(_ points: VodSkipPoints?, unreadable: Bool = false, isVod: Bool = true, episode: Int = 1,
                      draft: Double? = nil, midroll: Bool = true, persistent: Bool = true, menuIsFilm: Bool? = nil) -> VodSkipPointsData {
        FlayerL10n.$override.withValue(.zhHans) {
            VodSkipRules.data(markers: points, unreadable: unreadable, isVod: isVod, episodeNumber: episode,
                              draft: draft, showsMidroll: midroll, isPersistent: persistent,
                              menu: .init(isPresent: isVod, showsMidroll: midroll, canMark: !unreadable && isVod,
                                          canEndMidroll: draft != nil && midroll, isFilm: menuIsFilm ?? (isVod && episode == 0)))
        }
    }

    @Test func nonVodAndUnreadableHideEvenStaleData() {
        let local = make(markers, unreadable: true, isVod: false, episode: 0, draft: 4, persistent: false)
        #expect(local.phase == .notVod)
        #expect(FlayerL10n.$override.withValue(.zhHans) { local.title } == "本剧跳过点")
        let failed = make(markers, unreadable: true, draft: 4, persistent: false)
        #expect(failed.phase == .unreadable)
        for data in [local, failed] {
            #expect(data.rows.isEmpty)
            #expect(data.persistenceNote == nil)
            #expect(!data.canClear && !data.menu.canMark)
        }
    }

    @Test func emptyAndFilmStillAllowMarking() {
        let empty = make(nil)
        #expect(empty.phase == .ready && empty.rows.isEmpty)
        #expect(!empty.canClear && empty.menu.canMark)
        #expect(empty.persistenceNote == nil)
        let film = make(.init(outroStart: 3), episode: 0, persistent: false)
        #expect(FlayerL10n.$override.withValue(.zhHans) { film.title } == "本片跳过点" && film.menu.isFilm)
        #expect(film.rows.first?.seekTime == 0)
        #expect(film.persistenceNote == "播放历史已关闭，跳过点只保存到退出 Flayer 为止。")
        #expect(film.canClear)
    }

    @Test func theHeadingAndClearLabelUseTheSameFilmOrSeriesIdentityEvenWhenTheMenuDisagrees() {
        FlayerL10n.$override.withValue(.zhHans) {
            let film = make(markers, episode: 0, menuIsFilm: false)
            #expect(film.isFilm && !film.menu.isFilm && film.canClear)
            #expect(film.title == "本片跳过点")
            #expect(film.clearAccessibilityLabel == "清除本片跳过点")

            let series = make(markers, episode: 1, menuIsFilm: true)
            #expect(!series.isFilm && series.menu.isFilm && series.canClear)
            #expect(series.title == "本剧跳过点")
            #expect(series.clearAccessibilityLabel == "清除本剧跳过点")

            let local = make(markers, isVod: false, episode: 0, menuIsFilm: true)
            #expect(!local.isFilm && !local.canClear)
            #expect(local.title == "本剧跳过点")
        }
    }

    @Test func rowsInSourceTimeHaveStableOrderAndUseTheEndOfEachSkip() {
        let data = make(markers, draft: 2_000)
        #expect(data.phase == .ready && data.canClear && data.showsMidroll)
        #expect(FlayerL10n.$override.withValue(.zhHans) { data.title } == "本剧跳过点" && data.persistenceNote == nil)
        #expect(data.rows.map(\.title) == ["片头", "片尾", "片中段", "片中段", "片中段"])
        #expect(data.rows.map(\.detail) == ["到 01:32", "从 42:10 起", "21:05–22:40", "30:00–30:45", "起点 33:20，等待结束点"])
        #expect(data.rows.map(\.seekTime) == [92, 2_525, 1_360, 1_845, nil])
        #expect(data.rows.map(\.ref) == [.intro, .outro, .middle(0), .middle(1), nil])
        #expect(Set(data.rows.map(\.id)).count == data.rows.count)
        var reduced = markers
        reduced.middle.removeFirst()
        let next = make(reduced)
        #expect(next.rows.last?.id == data.rows.dropLast().last?.id)
        #expect(next.rows.last?.ref == .middle(0))
    }

    @Test func draftIsNotAStoredMarkerAndMidrollIsIndependentlyGated() {
        let draft = make(.init(), draft: 1_265)
        #expect(!draft.canClear && draft.menu.canEndMidroll)
        #expect(draft.rows.first?.detail == "起点 21:05，等待结束点")
        #expect(draft.rows.first?.isDraft == true && draft.rows.first?.seekTime == nil)
        let hidden = make(markers, draft: 1_265, midroll: false)
        #expect(!hidden.showsMidroll && !hidden.menu.canEndMidroll)
        #expect(hidden.rows.map(\.ref) == [.intro, .outro])
        let hiddenOnly = make(.init(middle: markers.middle), draft: 12, midroll: false)
        #expect(hiddenOnly.rows.isEmpty && !hiddenOnly.canClear)
    }

    @Test func eachRemoveButtonForwardsItsOwnReferenceAndTheDraftOnlyDiscards() {
        var removed: [VodSkipPointRef] = []
        var discards = 0
        let actions = VodSkipPointsActions(remove: { removed.append($0) }, discardDraft: { discards += 1 })
        let data = make(markers, draft: 2_000)
        for row in data.rows { actions.removeAction(for: row)() }
        #expect(removed == [.intro, .outro, .middle(0), .middle(1)])
        #expect(discards == 1)
    }
}
