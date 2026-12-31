import AppKit
import Foundation
import SwiftUI
import Testing
@testable import Flayer

/// Synthetic titles only: invented names, no files, no network.
@Suite("Cinema page: rules, phases, filters, keyboard, session")
@MainActor struct CinemaPageTests {
    private func entry(_ id: String, title: String, category: CinemaMediaCategory? = .movie, creator: Bool = false, vod: Bool = false) -> CinemaEntry {
        let snapshot = creator ? CinemaCreatorSnapshot(feedID: UUID(), feedName: "Channel", itemID: id, title: title, hasMedia: true, canOpenOriginal: true) : nil
        return CinemaEntry(id: id, sourceID: "s1", title: title, category: creator ? .creatorVideo : category, creator: snapshot)
    }

    private func title(_ name: String, category: CinemaMediaCategory = .movie, year: Int? = 2024, progress: Double? = nil, creator: Bool = false,
                       pinned: Bool = false) -> CinemaTitle {
        CinemaTitle(id: name, title: name, year: year, category: category, entries: [entry(name, title: name, category: category, creator: creator)],
                    isPinned: pinned, watchProgress: progress)
    }

    private let gate = "时轨之门", ring = "星环战记", sky = "晴空物语", harbor = "雾港的回声" // l10n-ignore

    // MARK: Phases

    @Test func thePhaseFollowsTheTableInOrder() {
        func phase(loaded: Bool = true, error: String? = nil, sources: Int = 1, titles: Int = 1, scanning: Int = 0, offline: Bool = false,
                   grid: Bool = false, matches: Int = 1) -> CinemaPagePhase {
            CinemaPageRules.phase(hasLoadedOnce: loaded, lastError: error, sourceCount: sources, titleCount: titles, scanningCount: scanning,
                                  allSourcesOffline: offline, showsGrid: grid, matchCount: matches)
        }
        #expect(phase(loaded: false) == .loading)
        #expect(phase(loaded: false, error: "e") == .failed("e"))
        #expect(phase(sources: 0, titles: 0) == .noSources)
        #expect(phase(titles: 0, scanning: 2) == .scanningEmpty(2))
        #expect(phase(titles: 0, offline: true) == .allOffline)
        #expect(phase(titles: 0) == .noTitles)
        #expect(phase(grid: true, matches: 0) == .noMatch)
        #expect(phase() == .content)
        // A failure after the first load never replaces the page.
        #expect(phase(error: "later") == .content)
    }

    @Test func onlyTheFirstLoadShowsTheSkeleton() {
        #expect(!CinemaPageRules.isLoaded(hasLoadedOnce: false, isLoading: true, lastError: nil))
        #expect(CinemaPageRules.isLoaded(hasLoadedOnce: false, isLoading: false, lastError: nil))
        #expect(!CinemaPageRules.isLoaded(hasLoadedOnce: false, isLoading: false, lastError: "e"))
        #expect(CinemaPageRules.isLoaded(hasLoadedOnce: true, isLoading: true, lastError: nil))
    }

    // MARK: Grid, mode, full browse

    @Test func fullBrowseAlwaysShowsTheWallWithoutTheMode() {
        let state = CinemaFilterState()
        #expect(CinemaPageRules.effectiveMode(displayMode: .shelves, fullBrowse: true) == .posterWall)
        #expect(CinemaPageRules.effectiveMode(displayMode: .shelves, fullBrowse: false) == .shelves)
        #expect(CinemaPageRules.showsGrid(mode: .shelves, fullBrowse: true, state: state))
        #expect(!CinemaPageRules.showsGrid(mode: .shelves, fullBrowse: false, state: state))
    }

    @Test func aFilterASearchOrASortOpensTheGridAndAJumpToo() {
        var state = CinemaFilterState()
        state.filter.query = "星"  // l10n-ignore
        #expect(CinemaPageRules.showsGrid(mode: .shelves, fullBrowse: false, state: state))
        state = CinemaFilterState(); state.filter.sortOrder = .title
        #expect(CinemaPageRules.showsGrid(mode: .shelves, fullBrowse: false, state: state))
        #expect(CinemaPageRules.showsGrid(mode: .shelves, fullBrowse: false, state: CinemaFilterState(), jumped: true))
    }

    @Test func theFilterCountSkipsTheSortButTheResetButtonDoesNot() {
        var state = CinemaFilterState()
        state.filter.sortOrder = .year
        #expect(state.activeCount == 0 && !state.hasFilter && state.hasChanges)
        state.myListOnly = true; state.unwatchedOnly = true; state.sourceFilterID = "s1"; state.filter.category = .movie
        state.filter.genre = "科幻"; state.filter.query = "  x " // l10n-ignore
        #expect(state.activeCount == 6)
        state.filter.query = "   "
        #expect(state.activeCount == 5)
    }

    @Test func theClickRuleBelongsToTheSurfaceOnScreen() {
        #expect(CinemaPageRules.surface(showsGrid: false, mode: .shelves, fullBrowse: false) == .shelves)
        #expect(CinemaPageRules.surface(showsGrid: true, mode: .posterWall, fullBrowse: false) == .wall)
        #expect(CinemaPageRules.surface(showsGrid: true, mode: .shelves, fullBrowse: true) == .wall)
    }

    @Test func aWallClickPlaysAndSpaceOpensTheDetail() {
        #expect(CinemaPosterRule.outcome(.click, on: .wall) == .play)
        #expect(CinemaPosterRule.outcome(.space, on: .wall) == .openDetail(armsDoubleClick: false))
        #expect(CinemaPosterRule.outcome(.infoButton, on: .wall) == .openDetail(armsDoubleClick: false))
        #expect(CinemaPosterRule.outcome(.click, on: .shelves) == .openDetail(armsDoubleClick: true))
        #expect(CinemaPosterRule.outcome(.doubleClick, on: .shelves) == .play)
        #expect(CinemaPosterRule.outcome(.hoverPlayButton, on: .shelves) == .play)
        #expect(CinemaPosterRule.outcome(.returnKey, on: .wall) == .play)
        #expect(CinemaPosterRule.outcome(.commandReturn, on: .shelves) == .play)
        #expect(CinemaPosterRule.hasHoverPlay(on: .shelves) && !CinemaPosterRule.hasHoverPlay(on: .wall))
        #expect(CinemaPosterRule.hasInfoButton(on: .wall) && !CinemaPosterRule.hasInfoButton(on: .shelves))
    }

    // MARK: Creator filter

    @Test func creatorTitlesVanishWithTheCreatorSwitchOff() {
        let films = title(gate), clip = title("Short", creator: true)
        #expect(CinemaPageRules.isCreatorOnly(clip) && !CinemaPageRules.isCreatorOnly(films))
        #expect(CinemaPageRules.visible([films, clip], creatorOn: false).map(\.id) == [gate])
        #expect(CinemaPageRules.visible([films, clip], creatorOn: true).count == 2)
        let shelf = CinemaShelf(id: "creatorPicks", title: "x", titles: [clip])
        #expect(CinemaPageRules.visibleShelves([shelf], creatorOn: false).isEmpty)
        #expect(CinemaPageRules.visibleHero([CinemaHeroItem(title: clip), CinemaHeroItem(title: films)], creatorOn: false).map(\.id) == [gate])
    }

    @Test func aTitleWithoutEntriesIsNotCreatorOnly() {
        let empty = CinemaTitle(id: "e", title: "e", category: .other, entries: [])
        #expect(!CinemaPageRules.isCreatorOnly(empty))
    }

    // MARK: Text

    @Test func theShelfNamedByTheBackendForVodIsSaidInTheGlossary() {
        let vod = CinemaShelf(id: "vodPicks", title: "点播精选", titles: []) // l10n-ignore
        #expect(CinemaPageRules.shelfTitle(vod) == "影视精选") // l10n-ignore
        let other = CinemaShelf(id: "recentlyAdded", title: "最近添加", titles: []) // l10n-ignore
        #expect(CinemaPageRules.shelfTitle(other) == "最近添加") // l10n-ignore
    }

    @Test func theSummaryCountsOrReportsTheFilter() {
        let plain = CinemaFilterState()
        #expect(CinemaPageRules.summary(total: 12, shown: 12, sourceCount: 2, state: plain) == .counts(titles: 12, sources: 2))
        var filtered = plain; filtered.myListOnly = true
        #expect(CinemaPageRules.summary(total: 12, shown: 3, sourceCount: 2, state: filtered) == .filtered(shown: 3, total: 12))
        var sorted = plain; sorted.filter.sortOrder = .title
        #expect(CinemaPageRules.summary(total: 12, shown: 12, sourceCount: 2, state: sorted) == .counts(titles: 12, sources: 2), "a sort is not a filter")
        #expect(CinemaPageRules.Summary.counts(titles: 12, sources: 0).text == "12 部影片") // l10n-ignore
        #expect(CinemaPageRules.Summary.counts(titles: 12, sources: 2).text == "12 部影片 · 2 个来源") // l10n-ignore
        #expect(CinemaPageRules.Summary.filtered(shown: 3, total: 12).text == "显示 3 部，共 12 部") // l10n-ignore
    }

    @Test func theCaptionIsTheYearOrTheEpisodeCountOrTheCategory() {
        #expect(CinemaPageRules.caption(title(gate, year: 2021)) == "2021")
        #expect(CinemaPageRules.caption(title(sky, year: nil)) == CinemaMediaCategory.movie.displayName)
    }

    @Test func theSpokenValueNamesProgressAvailabilityAndTheList() {
        let plain = title(gate, progress: 0.4, pinned: true)
        let spoken = CinemaPageRules.spokenValue(plain)
        #expect(spoken.contains("在我的片单里")) // l10n-ignore
        var offline = title(ring)
        offline.entries[0].availability = .offlineVolume(volumeName: "Disk")
        #expect(CinemaPageRules.spokenValue(offline).contains("离线磁盘")) // l10n-ignore
        var gone = title(harbor)
        gone.entries[0].availability = .unavailable
        #expect(CinemaPageRules.spokenValue(gone).contains("暂时不可用")) // l10n-ignore
    }

    // MARK: Jumps and filter menu

    @Test func eachShelfJumpsToTheFilterItStandsFor() {
        #expect(CinemaPageRules.jump(for: .myList) == .myList)
        #expect(CinemaPageRules.jump(for: .movies) == .category(.movie))
        #expect(CinemaPageRules.jump(for: .collections) == .category(.collection))
        #expect(CinemaPageRules.jump(for: .genre(id: "g", name: "G")) == .genre(CinemaGenre("g"), name: "G"))
        #expect(CinemaPageRules.jump(for: .source(id: "s1", name: "n", kind: .localFolder)) == .source("s1", name: "n"))
        for kind in [CinemaShelfKind.continueWatching, .creatorPicks, .vodPicks] { #expect(CinemaPageRules.jump(for: kind) != nil) }
        #expect(CinemaPageRules.jump(for: .other) == nil)
    }

    @Test func showAllNeedsAJumpAndMoreTitlesThanTheRowShows() {
        let shelf = CinemaShelf(id: "movies", title: "m", titles: [title(gate), title(ring), title(sky)], kind: .movies)
        #expect(CinemaPageRules.showsAll(shelf, visibleCount: 2))
        #expect(!CinemaPageRules.showsAll(shelf, visibleCount: 3))
        let picks = CinemaShelf(id: "vodPicks", title: "v", titles: [title(gate), title(ring), title(sky)], kind: .vodPicks)
        #expect(CinemaPageRules.showsAll(picks, visibleCount: 1))
    }

    @Test func aJumpSetsItsFilterAndRecentlyAddedOnlyOpensTheGrid() {
        let base = CinemaFilterState()
        #expect(CinemaPageRules.apply(.myList, to: base).state.myListOnly)
        #expect(CinemaPageRules.apply(.unwatched, to: base).state.unwatchedOnly)
        #expect(CinemaPageRules.apply(.category(.anime), to: base).state.filter.category == .anime)
        #expect(CinemaPageRules.apply(.source("s9", name: "fixture"), to: base).state.sourceFilterID == "s9")
        let recent = CinemaPageRules.apply(.recentlyAdded, to: base)
        #expect(recent.opensGrid && recent.state.activeCount == 0)
        #expect(!CinemaPageRules.apply(.myList, to: base).opensGrid)
    }

    @Test func theFilterMenuListsOnlyWhatIsThereAndSourcesFromTwo() {
        var a = title(gate), b = title(ring, category: .series)
        a.genres = ["科幻"]; b.genres = ["科幻", "冒险"] // l10n-ignore
        let one = [CinemaSource(kind: .localFolder, name: "A", path: "/a")]
        let two = one + [CinemaSource(kind: .localFolder, name: "B", path: "/b")]
        let menu = CinemaPageRules.filterMenu(titles: [a, b], sources: one, state: CinemaFilterState(), narrow: false)
        #expect(menu.categories == [.movie, .series])
        #expect(menu.genres.count == 2)
        #expect(!menu.showsSources && !menu.includesSort && !menu.canReset)
        let narrow = CinemaPageRules.filterMenu(titles: [a], sources: two, state: CinemaFilterState(), narrow: true)
        #expect(narrow.showsSources && narrow.includesSort)
    }

    @Test func theFilterButtonCarriesTheCountForTheEyeAndForVoiceOver() {
        var state = CinemaFilterState(); state.myListOnly = true; state.unwatchedOnly = true
        let menu = CinemaPageRules.filterMenu(titles: [], sources: [], state: state, narrow: false)
        #expect(menu.buttonTitle == "筛选 · 2" && menu.spokenValue == "2 项筛选") // l10n-ignore
        let none = CinemaPageRules.filterMenu(titles: [], sources: [], state: CinemaFilterState(), narrow: false)
        #expect(none.buttonTitle == "筛选" && none.spokenValue == nil) // l10n-ignore
    }

    // MARK: Notices

    @Test func noticesStackInOrderAndAnErrorBeforeTheFirstLoadIsThePageNotAStrip() {
        let offline = CinemaSource(kind: .webDAV, name: "N", path: "/", isOnline: false)
        let list = CinemaPageRules.notices(phase: .content, lastError: "boom", organizerOn: true, organizerText: "org", sources: [offline],
                                           hasTitles: true, lastNotice: "done")
        #expect(list == [.error("boom"), .organizer("org"), .offlineRemote(1), .notice("done")])
        let failed = CinemaPageRules.notices(phase: .failed("boom"), lastError: "boom", organizerOn: false, organizerText: nil, sources: [],
                                             hasTitles: false, lastNotice: nil)
        #expect(failed.isEmpty)
        let noTitles = CinemaPageRules.notices(phase: .noTitles, lastError: nil, organizerOn: false, organizerText: nil, sources: [offline],
                                               hasTitles: false, lastNotice: nil)
        #expect(noTitles.isEmpty)
        let hiddenOrganizer = CinemaPageRules.notices(phase: .content, lastError: nil, organizerOn: false, organizerText: "org", sources: [],
                                                      hasTitles: true, lastNotice: nil)
        #expect(hiddenOrganizer.isEmpty)
    }

    @Test func theControlsExistOnlyWithTitlesOrAFilterThatMatchedNone() {
        for phase in [CinemaPagePhase.loading, .failed("e"), .noSources, .scanningEmpty(1), .allOffline, .noTitles] {
            #expect(!CinemaPageRules.showsControls(phase))
        }
        #expect(CinemaPageRules.showsControls(.content) && CinemaPageRules.showsControls(.noMatch))
    }

    // MARK: Keyboard and search

    @Test func arrowsMoveInsideARowAndBetweenRows() {
        let rows: [[CinemaFocusID]] = [[.hero(gate)], [.tile(gate, shelf: "a"), .tile(ring, shelf: "a"), .tile(sky, shelf: "a")], [.tile(harbor, shelf: "b")]]
        #expect(CinemaPageRules.shelfMove(from: .tile(ring, shelf: "a"), arrow: .right, rows: rows) == .tile(sky, shelf: "a"))
        #expect(CinemaPageRules.shelfMove(from: .tile(sky, shelf: "a"), arrow: .right, rows: rows) == nil)
        #expect(CinemaPageRules.shelfMove(from: .tile(gate, shelf: "a"), arrow: .left, rows: rows) == nil)
        #expect(CinemaPageRules.shelfMove(from: .tile(sky, shelf: "a"), arrow: .down, rows: rows) == .tile(harbor, shelf: "b"))
        #expect(CinemaPageRules.shelfMove(from: .tile(ring, shelf: "a"), arrow: .up, rows: rows) == .hero(gate))
        #expect(CinemaPageRules.shelfMove(from: .hero(gate), arrow: .up, rows: rows) == nil)
        #expect(CinemaPageRules.shelfMove(from: .tile("nope"), arrow: .down, rows: rows) == nil)
    }

    @Test func aBareArrowFocusesTheRememberedTitleElseTheFirst() {
        let ids: [CinemaFocusID] = [.tile(gate), .tile(ring)]
        #expect(CinemaPageRules.initialFocus(remembered: ring, ids: ids) == .tile(ring))
        #expect(CinemaPageRules.initialFocus(remembered: "gone", ids: ids) == .tile(gate))
        #expect(CinemaPageRules.initialFocus(remembered: nil, ids: []) == nil)
    }

    @Test func theSearchDraftWaitsForTheInputMethodAndSkipsAnUnchangedWord() {
        #expect(CinemaPageRules.searchDelay == 0.15)
        #expect(!CinemaPageRules.commitsSearchDraft("xing", current: "", hasMarkedText: true))
        #expect(CinemaPageRules.commitsSearchDraft("星", current: "", hasMarkedText: false)) // l10n-ignore
        #expect(!CinemaPageRules.commitsSearchDraft("星", current: "星", hasMarkedText: false)) // l10n-ignore
    }

    // MARK: Tile menu

    @Test func theTileMenuResumesOffersRestartAndAlwaysEndsWithTheConfirmedRemoval() {
        let started = title(gate, progress: 0.4)
        let groups = CinemaPageRules.tileMenu(for: started, historyOn: true)
        #expect(groups[0].map(\.action) == [.play(resume: true), .playFromStart, .openDetail])
        #expect(groups.last?.map(\.action) == [.remove])
        #expect(groups.last?.first?.title == "从影院移除…") // l10n-ignore
        let fresh = CinemaPageRules.tileMenu(for: title(ring), historyOn: true)
        #expect(fresh[0].map(\.action) == [.play(resume: false), .openDetail])
    }

    @Test func markWatchedIsFileOnlyAndNeedsTheHistory() {
        let file = title(gate)
        let on = CinemaPageRules.tileMenu(for: file, historyOn: true)[1]
        #expect(on.contains { $0.action == .markWatched(true) && $0.isEnabled })
        let off = CinemaPageRules.tileMenu(for: file, historyOn: false)[1]
        #expect(off.contains { $0.action == .markWatched(true) && !$0.isEnabled && $0.help != nil })
        let clip = CinemaPageRules.tileMenu(for: title("Short", creator: true), historyOn: true)[1]
        #expect(!clip.contains { if case .markWatched = $0.action { true } else { false } })
        let done = CinemaPageRules.tileMenu(for: title(sky, progress: 1), historyOn: true)[1]
        #expect(done.contains { $0.action == .markWatched(false) })
    }

    @Test func theSpokenActionsAreTheOneTheClickDoesNotDoAndTheList() {
        let on = CinemaPageRules.tileSpokenActions(for: title(gate), on: .shelves).map(\.action)
        #expect(on == [.play(resume: false), .toggleMyList(inList: false)])
        let wall = CinemaPageRules.tileSpokenActions(for: title(gate, pinned: true), on: .wall).map(\.action)
        #expect(wall == [.openDetail, .toggleMyList(inList: true)])
    }

    // MARK: Data

    @Test func theDataIsOneValueBuiltFromTheInput() {
        var input = CinemaPageInput()
        input.hasLoadedOnce = true
        input.sources = [CinemaSource(kind: .localFolder, name: "A", path: "/a")]
        input.allTitles = [title(gate), title(ring), title("Short", creator: true)]
        input.filteredTitles = input.allTitles
        input.creatorOn = false
        let data = CinemaPageData.make(input)
        #expect(data.phase == .content && data.totalCount == 2 && !data.showsGrid)
        #expect(data.showsControls && data.showsSegment)
        #expect(data == CinemaPageData.make(input))
        input.fullBrowse = true
        let full = CinemaPageData.make(input)
        #expect(full.showsGrid && full.clickRule == .wall && full.showsControls && !full.showsSegment)
    }

    @Test func theCreatorSwitchRemovesCreatorTitlesFromTheGridAndTheCount() {
        var input = CinemaPageInput()
        input.hasLoadedOnce = true
        input.sources = [CinemaSource(kind: .localFolder, name: "A", path: "/a")]
        input.allTitles = [title(gate), title("Short", creator: true)]
        input.filteredTitles = input.allTitles
        input.displayMode = .posterWall
        input.creatorOn = false
        #expect(CinemaPageData.make(input).gridTitles.map(\.id) == [gate])
        input.creatorOn = true
        #expect(CinemaPageData.make(input).gridTitles.count == 2)
    }

    @Test func aScanningCountShowsTheIndicator() {
        var input = CinemaPageInput(); input.hasLoadedOnce = true; input.scanningCount = 1
        #expect(CinemaPageData.make(input).showsScanIndicator)
    }

    // MARK: Picture review

    @Test func headerGivesWayInOrderAtTheMeasuredEdges() {
        func fit(_ available: CGFloat, scan: CGFloat = 200) -> CinemaControlsForm? { .choose(available: available, fixed: 300, scan: scan, scanIcon: 80) }
        #expect(fit(900) == CinemaControlsForm() && fit(900)?.searchWidth == RoomMetrics.searchWidthCinema)
        #expect(fit(899) == CinemaControlsForm(compactScan: true))
        #expect(fit(780) == CinemaControlsForm(compactScan: true))
        #expect(fit(779) == CinemaControlsForm(searchWidth: 399, compactScan: true))
        #expect(fit(580) == CinemaControlsForm(searchWidth: 200, compactScan: true))
        #expect(fit(579) == nil, "no room for a field of 200")
        #expect(fit(700, scan: 0) == CinemaControlsForm())
        #expect(fit(699, scan: 0) == CinemaControlsForm(searchWidth: 399))
        #expect(fit(500, scan: 0)?.searchWidth == 200)
        #expect(fit(499, scan: 0) == nil)

        // The short row: the filter and the scan stay as long as they fit; an open field takes 150 before them and what is left after them.
        func short(_ available: CGFloat, open: Bool) -> CinemaControlsForm { .narrow(available: available, fixed: 100, filter: 50, scan: 80, isOpen: open) }
        func form(_ width: CGFloat, filter: Bool, scan: Bool) -> CinemaControlsForm {
            CinemaControlsForm(searchWidth: width, compactScan: true, isNarrow: true, showsFilter: filter, showsScan: scan)
        }
        #expect(short(230, open: false) == form(0, filter: true, scan: true) && short(229, open: false) == form(0, filter: true, scan: false))
        #expect(short(149, open: false) == form(0, filter: false, scan: false))
        #expect(short(380, open: true) == form(150, filter: true, scan: true) && short(480, open: true) == form(250, filter: true, scan: true))
        #expect(short(379, open: true) == form(229, filter: true, scan: false) && short(299, open: true) == form(199, filter: false, scan: false))
        #expect(short(900, open: true).searchWidth == RoomMetrics.searchWidthCinema)
    }

    @Test func emptyScanningHasOnlyTheEmptyStatesStopControl() {
        let source = CinemaSource(kind: .localFolder, name: "A", path: "/a")
        var input = CinemaPageInput(hasLoadedOnce: true, sources: [source], scanningCount: 2)
        let empty = CinemaPageData.make(input)
        #expect(empty.phase == .scanningEmpty(2))
        #expect(!empty.showsScanIndicator)
        input.allTitles = [title(gate)]
        #expect(CinemaPageData.make(input).showsScanIndicator)
        let symbols = [CinemaNotice.error("e"), .offlineRemote(1), .notice("n")].map { CinemaPageBody.noticeSymbol($0) }
        #expect(Set(symbols).count == 3)
    }

    /// The controls stand in one line with the window's own buttons, each as high as the row. Which form they take in which window is
    /// written down here, for a page with and without a running scan.
    @Test(arguments: [FlayerL10n.Language.de, .ru])
    func headerKeepsOneLineWithoutClipping(language: FlayerL10n.Language) throws {
        try FlayerL10n.$override.withValue(language) {
            // Window width, scan, then: a magnifier instead of the field, the width of the field, the words of the scan beside the shelves
            // and on the wall (which has no filter button and so more room).
            let table: [(width: CGFloat, count: Int, isNarrow: Bool, field: CGFloat?, words: (shelves: Bool, wall: Bool))] = [
                (640, 0, true, nil, (false, false)), (640, 2, true, nil, (false, false)),
                (1180, 0, false, 400, (false, false)), (1180, 2, false, 400, (false, true)),
                (1440, 0, false, 400, (false, false)), (1440, 2, false, 400, (true, true))]
            for (width, count, isNarrow, field, scanWords) in table {
                let layout = HomeLayout.frame(windowWidth: width)
                for filtered in [false, true] {
                    let item = title(ring)
                    var input = CinemaPageInput(hasLoadedOnce: true, sources: [CinemaSource(kind: .localFolder, name: "A", path: "/a")], allTitles: [item],
                                                filteredTitles: [item], shelves: [CinemaShelf(id: "movies", title: FL("电影"), titles: [item], kind: .movies)],
                                                scanningCount: count)
                    input.isNarrow = layout.innerWidth < FlayerMetrics.cinemaNarrowBreakpoint
                    input.state.unwatchedOnly = filtered
                    let data = CinemaPageData.make(input)
                    let frames = hostedHeader(data, layout: layout)
                    let row = try #require(frames["controls"])
                    #expect(row.minX >= 0 && row.maxX <= layout.contentWidth + 0.5)
                    #expect((frames["scan"] != nil) == (count > 0))
                    #expect((frames["reset"] != nil) == filtered, "the wall that a filter opens has its words")
                    #expect(abs(row.height - RoomMetrics.topBarHeight) <= 0.5, "\(row)")
                    #expect((frames["searchIcon"] != nil) == isNarrow && frames["field"].map { ($0.width * 2).rounded() / 2 } == field, "\(width) \(count) \(String(describing: frames["field"]))")
                    #expect((frames["scanText"] != nil) == (filtered ? scanWords.wall : scanWords.shelves), "\(width) \(count) \(filtered)")
                    // On the wall the filter is a line of words, on the shelves a round button.
                    #expect((frames["filter"] != nil) == !filtered && (frames["words"] != nil) == filtered)
                    let keys = isNarrow ? ["scan", "searchIcon", "filter", "more"] : ["field", "scan", "filter", "more"]
                    let controls = keys.compactMap { frames[$0] }
                    #expect(controls.count == 2 + (filtered ? 0 : 1) + (count > 0 ? 1 : 0))
                    for rect in controls {
                        #expect(rect.width >= RoomMetrics.topButton - 0.5 && abs(rect.height - RoomMetrics.topBarHeight) <= 0.5, "\(width) \(rect)")
                        #expect(rect.minX >= row.minX - 0.5 && rect.maxX <= row.maxX + 0.5, "\(width) \(rect) \(row)")
                        #expect(abs(rect.midY - row.midY) <= 0.5)
                    }
                    for (leading, trailing) in zip(controls, controls.dropFirst()) { #expect(leading.maxX <= trailing.minX) }
                    if let text = frames["scanText"] {
                        let caption = FL("正在扫描 \(count) 个来源")
                        #expect(text.width + 1 >= FlayerFit.textWidth(caption, font: FlayerFit.nsFont(.roomCaption)))
                        #expect(text.height <= row.height)
                    }
                }
            }
        }
    }

    private func hostedHeader(_ data: CinemaPageData, layout: HomeLayout.Frame) -> [String: CGRect] {
        var frames: [String: CGRect] = [:]
        let view = CinemaPageBody(data: data, layout: layout, draft: .constant(""), searchExpanded: .constant(false),
                                  artwork: CinemaPageLive.artwork(of: CinemaPageFixture(data: data)), actions: CinemaPageActions(),
                                  headerMeasurement: { frames[$0] = $1 })
        let host = NSHostingView(rootView: view.frame(width: layout.contentWidth, height: 720).flayerFamilyRoot(.room).flayerTextScaleRoot().flayerHostedRoot())
        host.frame = CGRect(x: 0, y: 0, width: layout.contentWidth, height: 720)
        let window = NSWindow(contentRect: host.frame, styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        defer { window.contentView = nil; window.close() }
        host.layoutSubtreeIfNeeded()
        window.displayIfNeeded()
        return frames
    }

    @Test func seriesHeadingsAreLocalizedWithoutChangingTheShelfID() throws {
        for language in [FlayerL10n.Language.de, .ru] {
            try FlayerL10n.$override.withValue(language) {
                let item = CinemaEntry(id: "one", title: ring, season: 1, episode: 1)
                let input = CinemaCatalogInput(entries: [item])
                let shelves = CinemaCatalogBuilder.build(input).shelves
                let series = try #require(shelves.first { $0.id == "series" })
                #expect(series.kind == .series)
                #expect(series.title == FL("剧集", context: "shelf"))
                #expect(CinemaMediaCategory.series.displayName == FL("剧集", context: "series"))
                #expect(series.title != CinemaMediaCategory.series.displayName)
                #expect(CinemaMediaCategory.series.rawValue == "series")
            }
        }
    }

    @Test func pluralSourcesAndTitleActionsKeepTheirOwnLocalizedKeys() {
        for language in FlayerL10n.Language.allCases {
            FlayerL10n.$override.withValue(language) {
                let keys = [FL("来源", context: "cinema"), FL("恢复", context: "cinema"), FL("剧集", context: "series")]
                let anyMissing = keys.contains(where: \.isEmpty)
                #expect(!anyMissing)
                switch language {
                case .de:
                    #expect(keys == ["Quellen", "Wiederherstellen", "Serie"])
                    #expect([FL("来源"), FL("恢复"), FL("剧集")] == ["Quelle", "Zurücksetzen", "Folge"])
                case .ru:
                    #expect(keys == ["Источники", "Вернуть", "Сериал"])
                    #expect([FL("来源"), FL("恢复"), FL("剧集")] == ["Источник", "Сбросить", "Серии"])
                default: break
                }
            }
        }
    }

    // MARK: Session

    private func makeSession(cinema: Bool) throws -> (FlayerSession, FlayerPreferencesStore, URL) {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("Flayer-cinema-page-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let c = PlaybackCoordinator(configuration: .init(softwareRendering: true, audioEnabled: false, persistHistory: false),
                                    playlist: PlaylistStore(fileURL: folder.appendingPathComponent("playlist.json")),
                                    library: MediaLibrary(databaseURL: folder.appendingPathComponent("library.sqlite")))
        let session = FlayerSession(controller: c)
        let prefs = FlayerPreferencesStore(fileURL: folder.appendingPathComponent("preferences.json"))
        prefs.value.vodEnabled = true
        prefs.value.cinemaEnabled = cinema
        prefs.attach(to: session)
        return (session, prefs, folder)
    }

    @Test func withTheCinemaOffNothingBuildsTheServiceOrEntersFullBrowse() throws {
        let (session, _, folder) = try makeSession(cinema: false)
        defer { try? FileManager.default.removeItem(at: folder) }
        session.toggleCinemaFullBrowse()
        session.setCinemaDisplayMode(.posterWall)
        session.closeCinemaDetail()
        session.exitCinemaFullBrowse()
        session.cinemaDisarm()
        #expect(!session.isCinemaFullBrowse && !session.isCinemaDetailOpen)
        #expect(!session.cinemaPlayForSecondClick(clickCount: 2))
        session.cinemaFeatureChanged(enabled: false)
        #expect(!session.hasCinemaLoaded)
    }

    @Test func fullBrowseHidesTheSidebarAndPutsItBackWithoutTouchingTheMode() throws {
        let (session, prefs, folder) = try makeSession(cinema: true)
        defer { withExtendedLifetime(prefs) { try? FileManager.default.removeItem(at: folder) } }
        var commands = 0
        session.onWindowCommand = { _ in commands += 1 }
        session.ui.navigation.setSidebarHidden(false)
        session.toggleCinemaFullBrowse()
        #expect(session.isCinemaFullBrowse && session.ui.navigation.sidebarHidden)
        #expect(commands == 1)
        #expect(!session.hasCinemaLoaded)
        session.ui.isFullscreen = true
        session.toggleCinemaFullBrowse()
        #expect(!session.isCinemaFullBrowse && !session.ui.navigation.sidebarHidden)
        // The window was not full screen when browsing began, so it leaves full screen too.
        #expect(commands == 2)
    }

    @Test func fullBrowseKeepsAWindowThatWasAlreadyFullScreenAndASidebarThatWasHidden() throws {
        let (session, prefs, folder) = try makeSession(cinema: true)
        defer { withExtendedLifetime(prefs) { try? FileManager.default.removeItem(at: folder) } }
        var commands = 0
        session.onWindowCommand = { _ in commands += 1 }
        session.ui.isFullscreen = true
        session.ui.navigation.setSidebarHidden(true)
        session.toggleCinemaFullBrowse()
        #expect(session.isCinemaFullBrowse && commands == 0)
        session.exitCinemaFullBrowse()
        #expect(!session.isCinemaFullBrowse && commands == 0 && session.ui.navigation.sidebarHidden)
        session.exitCinemaFullBrowse()
        #expect(commands == 0)
    }

    @Test func switchingTheCinemaOffEndsFullBrowse() throws {
        let (session, prefs, folder) = try makeSession(cinema: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        session.onWindowCommand = { _ in }
        session.toggleCinemaFullBrowse()
        #expect(session.isCinemaFullBrowse)
        prefs.value.cinemaEnabled = false
        session.cinemaFeatureChanged(enabled: false)
        #expect(!session.isCinemaFullBrowse && !session.hasCinemaLoaded)
    }

    @Test func theDisplayModeReadsThePreferenceUntilTheServiceExists() throws {
        let (session, prefs, folder) = try makeSession(cinema: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        prefs.value.cinema.defaultDisplayMode = "posterWall"
        #expect(session.cinemaDisplayMode == .posterWall)
        session.setCinemaDisplayMode(.shelves)
        #expect(session.cinemaDisplayMode == .posterWall && !session.hasCinemaLoaded)
    }

    @Test func aSecondClickPlaysOnlyAnArmedTitleAndOnlyOnce() throws {
        let (session, prefs, folder) = try makeSession(cinema: true)
        defer { withExtendedLifetime(prefs) { try? FileManager.default.removeItem(at: folder) } }
        #expect(!session.cinemaPlayForSecondClick(clickCount: 2))
        session.cinemaPage.armedTitleID = gate
        #expect(!session.cinemaPlayForSecondClick(clickCount: 1))
        session.cinemaDisarm()
        #expect(session.cinemaPage.armedTitleID == nil)
        #expect(!session.cinemaPlayForSecondClick(clickCount: 2))
    }

    @Test func theSourcesFormClosesWhenTheCinemaIsSwitchedOff() throws {
        let (session, prefs, folder) = try makeSession(cinema: true)
        defer { withExtendedLifetime(prefs) { try? FileManager.default.removeItem(at: folder) } }
        var closed = 0
        session.cinemaPage.dismissSources = { closed += 1 }
        session.cinemaFeatureChanged(enabled: false)
        #expect(closed == 1)
        session.cinemaFeatureChanged(enabled: true)
        #expect(closed == 1)
    }

    // MARK: View level (stage 2)

    @Test func aPressMapsTheClickCountToTheSurfacesRule() {
        typealias Rule = CinemaPosterRule
        #expect(Rule.press(clickCount: 1, on: .shelves) == .openDetail(armsDoubleClick: true))
        #expect(Rule.press(clickCount: 2, on: .shelves) == .play)
        #expect(Rule.press(clickCount: 1, on: .wall) == .play)
        #expect(Rule.press(clickCount: 2, on: .wall) == .nothing, "a double click on the wall already played with its first click")
        // A key or VoiceOver press has no click: it opens the detail but arms nothing.
        #expect(Rule.press(clickCount: 0, on: .shelves) == .openDetail(armsDoubleClick: false))
        #expect(Rule.press(clickCount: 0, on: .wall) == .play)
        #expect(Rule.pressReturn(command: true, on: .shelves) == .play && Rule.pressReturn(command: true, on: .wall) == .play)
        #expect(Rule.pressReturn(command: false, on: .shelves) == .openDetail(armsDoubleClick: false))
        #expect(Rule.pressReturn(command: false, on: .wall) == .play)
    }

    @Test func theTileMenuRunsOnThePagesActions() {
        var log: [String] = []
        var actions = CinemaPageActions()
        actions.play = { t, fromStart in log.append("play \(t.id) \(fromStart)") }
        actions.openDetail = { t, arm in log.append("open \(t.id) \(arm)") }
        actions.toggleMyList = { log.append("list \($0.id)") }
        actions.markWatched = { t, w in log.append("watched \(t.id) \(w)") }
        actions.remove = { log.append("remove \($0.id)") }
        let t = title(gate)
        for action in [CinemaPageRules.TileAction.play(resume: false), .playFromStart, .openDetail, .toggleMyList(inList: false), .markWatched(true), .markWatched(false), .remove] {
            CinemaTileRunner.run(action, on: t, with: actions)
        }
        #expect(log == ["play \(gate) false", "play \(gate) true", "open \(gate) false", "list \(gate)", "watched \(gate) true",
                        "watched \(gate) false", "remove \(gate)"])
    }

    @Test func theHeroPagerGoesRoundInBothDirections() {
        #expect(CinemaHero.page(from: 0, delta: 1, count: 3) == 1)
        #expect(CinemaHero.page(from: 2, delta: 1, count: 3) == 0)
        #expect(CinemaHero.page(from: 0, delta: -1, count: 3) == 2)
        #expect(CinemaHero.page(from: 0, delta: 1, count: 0) == 0)
    }

    @Test func theWallGridUsesTheLayoutsColumns() {
        let layout = HomeLayout.frame(windowWidth: 1100)
        #expect(CinemaWallGrid.columns(layout).count == layout.columns)
    }

    @Test func aFixturePageNeverBuildsTheServiceAndTheNoticeButtonsAreTheSpecifiedOnes() throws {
        let (session, prefs, folder) = try makeSession(cinema: true)
        defer { withExtendedLifetime(prefs) { try? FileManager.default.removeItem(at: folder) } }
        var input = CinemaPageInput(hasLoadedOnce: true, sources: [], allTitles: [title(gate)], filteredTitles: [title(gate)])
        input.hero = [CinemaHeroItem(title: title(gate))]
        session.snapshotCinema = CinemaPageFixture(data: CinemaPageData.make(input))
        let layout = HomeLayout.frame(windowWidth: 1100)
        let view = CinemaPageView(session: session, layout: layout, page: .home, selectPage: { _ in })
        let host = NSHostingView(rootView: view.frame(width: 1100, height: 700))
        host.layoutSubtreeIfNeeded()
        #expect(!session.hasCinemaLoaded, "a fixture is drawn without the service")
        #expect(!session.hasVodLoaded, "and without the 影视 store")
        #expect(CinemaPageBody.noticeButton(.error("e")) == FL("知道了"))
        #expect(CinemaPageBody.noticeButton(.notice("n")) == FL("知道了"))
        #expect(CinemaPageBody.noticeButton(.organizer("o")) == FL("继续处理"))
        #expect(CinemaPageBody.noticeButton(.offlineRemote(1)) == FL("管理来源"))
    }

    // MARK: Added in the repair round

    @Test func eachOfTheSixFiltersOpensTheGridOnItsOwn() {
        let changes: [(inout CinemaFilterState) -> Void] = [
            { $0.filter.query = "星" }, // l10n-ignore
            { $0.filter.category = .series },
            { $0.filter.genre = "科幻" }, // l10n-ignore
            { $0.sourceFilterID = "s1" },
            { $0.myListOnly = true },
            { $0.unwatchedOnly = true }
        ]
        for change in changes {
            var state = CinemaFilterState()
            #expect(!CinemaPageRules.showsGrid(mode: .shelves, fullBrowse: false, state: state))
            change(&state)
            #expect(state.activeCount == 1)
            #expect(CinemaPageRules.showsGrid(mode: .shelves, fullBrowse: false, state: state))
            // Clearing it again goes back to the shelves.
            state = CinemaFilterState()
            #expect(!CinemaPageRules.showsGrid(mode: .shelves, fullBrowse: false, state: state))
        }
    }

    @Test func theHeroEyebrowNamesWhyTheTitleIsThere() {
        #expect(CinemaPageRules.heroEyebrow(title(gate, progress: 0.4)) == "继续观看") // l10n-ignore
        #expect(CinemaPageRules.heroEyebrow(title(ring, pinned: true)) == "我的片单") // l10n-ignore
        #expect(CinemaPageRules.heroEyebrow(title(sky)) == "最近添加") // l10n-ignore
        // A finished title that is in the list shows the list, not the progress.
        #expect(CinemaPageRules.heroEyebrow(title(harbor, progress: 1, pinned: true)) == "我的片单") // l10n-ignore
    }

    @Test func theSystemLeavingFullScreenEndsFullBrowseWithoutAnotherWindowCommand() throws {
        #expect(CinemaPageRules.leavesFullBrowse(isFullscreen: false, browsing: true))
        #expect(!CinemaPageRules.leavesFullBrowse(isFullscreen: true, browsing: true))
        #expect(!CinemaPageRules.leavesFullBrowse(isFullscreen: false, browsing: false))
        let (session, prefs, folder) = try makeSession(cinema: true)
        defer { withExtendedLifetime(prefs) { try? FileManager.default.removeItem(at: folder) } }
        var commands = 0
        session.onWindowCommand = { _ in commands += 1 }
        session.ui.navigation.setSidebarHidden(false)
        session.toggleCinemaFullBrowse()
        #expect(commands == 1 && session.isCinemaFullBrowse)
        session.ui.isFullscreen = true
        // The user leaves full screen with the window's own button: the window is already out of it.
        session.ui.isFullscreen = false
        if CinemaPageRules.leavesFullBrowse(isFullscreen: session.ui.isFullscreen, browsing: session.isCinemaFullBrowse) { session.exitCinemaFullBrowse() }
        #expect(!session.isCinemaFullBrowse && !session.ui.navigation.sidebarHidden)
        #expect(commands == 1, "no second command: the window is out of full screen already")
    }

    @Test(arguments: [NSAppearance.Name.aqua, .darkAqua])
    func openingSpinnerOnCinemaPosterHasStrongContrastInBothAppearances(_ appearance: NSAppearance.Name) throws {
        let width: CGFloat = 160
        let posterHeight = width / FlayerMetrics.posterAspect
        let tile = CinemaTile(title: title(gate), surface: .wall, isOpening: true, artwork: CinemaArtwork(), actions: CinemaPageActions())
            .frame(width: width)
            .environment(\.colorScheme, appearance == .darkAqua ? .dark : .light)
            .flayerTextScaleRoot()
            .flayerHostedRoot()
        let host = NSHostingView(rootView: tile)
        host.appearance = NSAppearance(named: appearance)
        let height = max(host.fittingSize.height, posterHeight + 60)
        host.frame = NSRect(x: 0, y: 0, width: width, height: height)
        let window = NSWindow(contentRect: host.frame, styleMask: [.borderless], backing: .buffered, defer: false)
        window.appearance = NSAppearance(named: appearance)
        window.contentView = host
        host.layoutSubtreeIfNeeded()
        host.layoutSubtreeIfNeeded()
        let rep = try #require(host.bitmapImageRepForCachingDisplay(in: host.bounds))
        host.cacheDisplay(in: host.bounds, to: rep)

        let scale = CGFloat(rep.pixelsWide) / CGFloat(rep.size.width)
        let centerX = width / 2
        let centerY = posterHeight / 2
        let radius = FlayerMetrics.rowButton / 2 - 2
        let centerPxX = centerX * scale
        let centerPxY = centerY * scale
        let radiusPx = radius * scale
        var minLuminance = 1.0
        var maxLuminance = 0.0
        func relLuminance(_ c: NSColor) -> Double {
            let s = c.usingColorSpace(.sRGB) ?? c
            func lin(_ v: CGFloat) -> Double { let x = Double(v); return x <= 0.03928 ? x / 12.92 : pow((x + 0.055) / 1.055, 2.4) }
            return 0.2126 * lin(s.redComponent) + 0.7152 * lin(s.greenComponent) + 0.0722 * lin(s.blueComponent)
        }
        let pxMinX = max(0, Int(floor(centerPxX - radiusPx)))
        let pxMaxX = min(rep.pixelsWide - 1, Int(ceil(centerPxX + radiusPx)))
        let pxMinY = max(0, Int(floor(centerPxY - radiusPx)))
        let pxMaxY = min(rep.pixelsHigh - 1, Int(ceil(centerPxY + radiusPx)))
        for y in pxMinY...pxMaxY {
            for x in pxMinX...pxMaxX {
                let dx = CGFloat(x) + 0.5 - centerPxX
                let dy = CGFloat(y) + 0.5 - centerPxY
                guard dx * dx + dy * dy <= radiusPx * radiusPx else { continue }
                if let c = rep.colorAt(x: x, y: y) {
                    let l = relLuminance(c)
                    minLuminance = min(minLuminance, l)
                    maxLuminance = max(maxLuminance, l)
                }
            }
        }
        let contrast = (maxLuminance + 0.05) / (minLuminance + 0.05)
        #expect(minLuminance < 0.05 && maxLuminance >= 0.7 && contrast >= 4.5,
                "\(appearance.rawValue): spinner contrast \(contrast) (minL=\(minLuminance), maxL=\(maxLuminance)) is too weak on dark opening disc")
    }

    @Test func largeShelfCatalogCapsCarouselWhilePreservingTotalCountAndPosterWallGrid() {
        let many = (1...60).map { title("Title \($0)") }
        let shelf = CinemaShelf(id: "movies", title: FL("电影"), titles: many, kind: .movies)
        var input = CinemaPageInput(hasLoadedOnce: true, sources: [CinemaSource(kind: .localFolder, name: "A", path: "/a")],
                                    allTitles: many, filteredTitles: many, shelves: [shelf])
        input.displayMode = .shelves
        let shelvesData = CinemaPageData.make(input)
        #expect(shelvesData.shelves.count == 1)
        #expect(shelvesData.shelves[0].titles.count == CinemaPageRules.shelfCarouselLimit)
        #expect(shelvesData.shelfTotalCounts["movies"] == 60)
        #expect(shelvesData.gridTitles.isEmpty)
        #expect(CinemaPageRules.showsAll(shelvesData.shelves[0], totalCount: 60, visibleCount: 6))

        input.displayMode = .posterWall
        let wallData = CinemaPageData.make(input)
        #expect(wallData.shelves.isEmpty)
        #expect(wallData.gridTitles.count == 60)
    }

    @Test func narrowHeaderControlsAreHitTestableAndClickableInsideFullWindowWhileScanning() async throws {
        _ = NSApplication.shared
        _ = FlayerLaunchState.takeDecision(hasMedia: true)
        let (session, prefs, folder) = try makeSession(cinema: true)
        defer { withExtendedLifetime(prefs) { try? FileManager.default.removeItem(at: folder) } }
        let savedShared = FlayerPreferencesStore.shared.value
        defer { FlayerPreferencesStore.shared.value = savedShared }
        FlayerPreferencesStore.shared.value.vodEnabled = true
        FlayerPreferencesStore.shared.value.cinemaEnabled = true

        let item = title(gate)
        var input = CinemaPageInput(hasLoadedOnce: true, sources: [CinemaSource(kind: .webDAV, name: "Remote", path: "https://example.invalid/")],
                                    allTitles: [item], filteredTitles: [item], scanningCount: 1)
        input.isNarrow = true
        let data = CinemaPageData.make(input)
        session.snapshotCinema = CinemaPageFixture(data: data)
        session.ui.navigation.select(.cinema)

        // 1. Dispatch real mouseDown + mouseUp events into a movable-by-background FlayerWindow hosting
        //    CinemaPageBody + HomeTopRow + FlayerActionNoticeLive (hidden) while scanning is active.
        var clicked: [String] = []
        var actions = CinemaPageActions()
        actions.manageSources = { clicked.append("sources") }
        actions.setMode = { clicked.append("mode:\($0.rawValue)") }
        actions.toggleFullBrowse = { clicked.append("browse") }
        actions.stopScan = { clicked.append("stop") }
        let expanded = Binding(get: { false }, set: { if $0 { clicked.append("search") } })
        var frames: [String: CGRect] = [:]
        let layout = HomeLayout.frame(windowWidth: 900)
        let page = ZStack(alignment: .top) {
            CinemaPageBody(data: data, layout: layout, draft: .constant(""), searchExpanded: expanded,
                           artwork: CinemaPageLive.artwork(of: CinemaPageFixture(data: data)), actions: actions,
                           headerMeasurement: { frames[$0] = $1 })
            HomeTopRow(compact: layout.compactTopRow, scrolled: false, page: .cinema, selectPage: { _ in },
                       openSearch: {}, openPalette: {}, openAction: { _ in })
            FlayerActionNoticeLive(session: session)
        }
        let testWin = FlayerWindow(contentRect: NSRect(x: 100, y: 100, width: layout.contentWidth, height: 700),
                                   styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
                                   backing: .buffered, defer: false)
        testWin.titlebarAppearsTransparent = true
        testWin.titleVisibility = .hidden
        testWin.isMovableByWindowBackground = true
        testWin.isReleasedWhenClosed = false
        let host = FlayerChromeHostingView(rootView: AnyView(page.flayerTextScaleRoot().flayerHostedRoot()))
        host.frame = testWin.contentView?.bounds ?? NSRect(x: 0, y: 0, width: layout.contentWidth, height: 700)
        host.autoresizingMask = [.width, .height]
        testWin.contentView = host
        testWin.makeKeyAndOrderFront(nil)
        defer { testWin.orderOut(nil); testWin.contentView = nil; testWin.close() }
        host.layoutSubtreeIfNeeded()
        testWin.displayIfNeeded()
        try await Task.sleep(for: .milliseconds(120))
        host.layoutSubtreeIfNeeded()

        func hitTest(topLeftPt: NSPoint) -> NSView? {
            let pt = NSPoint(x: topLeftPt.x, y: host.isFlipped ? topLeftPt.y : (host.bounds.height - topLeftPt.y))
            return host.hitTest(pt)
        }
        func click(topLeftPt: NSPoint) async {
            let winPt = NSPoint(x: topLeftPt.x, y: host.bounds.height - topLeftPt.y)
            let now = ProcessInfo.processInfo.systemUptime
            if let down = NSEvent.mouseEvent(with: .leftMouseDown, location: winPt, modifierFlags: [], timestamp: now,
                                             windowNumber: testWin.windowNumber, context: nil, eventNumber: 1, clickCount: 1, pressure: 1),
               let up = NSEvent.mouseEvent(with: .leftMouseUp, location: winPt, modifierFlags: [], timestamp: now + 0.02,
                                           windowNumber: testWin.windowNumber, context: nil, eventNumber: 2, clickCount: 1, pressure: 0) {
                testWin.sendEvent(down)
                testWin.sendEvent(up)
            }
            try? await Task.sleep(for: .milliseconds(50))
        }

        let searchRect = try #require(frames["searchIcon"])
        let filterRect = try #require(frames["filter"])
        let moreRect = try #require(frames["more"])
        let scanRect = try #require(frames["scan"])
        for (name, rect) in [("search", searchRect), ("filter", filterRect), ("more", moreRect), ("scan", scanRect)] {
            #expect(rect.width > 0 && rect.height > 0, "\(name) has zero size")
            #expect(hitTest(topLeftPt: NSPoint(x: rect.midX, y: rect.midY)) != nil, "\(name) center missed hitTest")
        }
        // Verify that the whole round filter button is hit-testable.
        #expect(hitTest(topLeftPt: NSPoint(x: filterRect.minX + 4, y: filterRect.midY)) != nil)
        #expect(hitTest(topLeftPt: NSPoint(x: filterRect.maxX - 4, y: filterRect.midY)) != nil)

        await click(topLeftPt: NSPoint(x: searchRect.midX, y: searchRect.midY))
        await click(topLeftPt: NSPoint(x: scanRect.maxX - 12, y: scanRect.midY))
        #expect(clicked == ["search", "stop"])
        // The rest is in the menu of the ⋯ button. The menu itself would block the test, so its entries are run as the menu runs them.
        clicked = []
        let entries = CinemaControls.menu(data, stopsScan: false, actions: actions).flatMap { $0 }
        #expect(entries.map(\.title) == [FL("货架"), FL("海报墙"), FL("管理来源"), FL("全屏浏览")] && entries.map(\.isChecked) == [true, false, false, false])
        #expect(entries.map(\.isEnabled) == [true, true, true, true])
        for entry in entries.dropFirst() { entry.run?() }
        #expect(clicked == ["mode:posterWall", "sources", "browse"])
        #expect(CinemaControls.menu(data, stopsScan: true, actions: actions).flatMap { $0 }.map(\.title).contains(FL("停止扫描")))

        // 2. Verify the real FlayerWindowController routes header-band hits directly to FlayerChromeHostingView.
        let controller = FlayerWindowController(session: session)
        let window = try #require(controller.window)
        window.setContentSize(NSSize(width: 960, height: 700))
        window.orderBack(nil)
        defer { window.orderOut(nil); window.close() }
        window.layoutIfNeeded()
        let content = try #require(window.contentView)
        for yFromTop in [26.0, 74.0, 128.0, 165.0] {
            let pt = NSPoint(x: content.bounds.width - 40, y: content.isFlipped ? yFromTop : content.bounds.height - yFromTop)
            let hit = content.hitTest(pt)
            #expect(hit is FlayerChromeHostingView || hit?.isDescendant(of: content) == true,
                    "Header band at yFromTop=\(yFromTop) did not route to chrome hosting view")
        }
    }
}

@Suite("Cinema categories: poster matching")
@MainActor struct HomeMatchCategoryTests {
    @Test func matchingATitleUsesTheCategoryNotAnEpisode() {
        for language in FlayerL10n.Language.allCases {
            FlayerL10n.$override.withValue(language) {
                #expect(HomeMatchDialog.kindName(.series) == FL("剧集", context: "series"))
                #expect(HomeMatchDialog.kindName(.film) == FL("电影"))
                #expect(HomeMatchDialog.kindName(.anime) == FL("动画"))
                if language == .de || language == .ru {
                    #expect(HomeMatchDialog.kindName(.series) != FL("剧集"))
                }
            }
        }
    }
}
