import AppKit
import Foundation
import Testing
@testable import Flayer

@Suite("VOD page: entry, rules, texts, paging")
@MainActor struct VodPageTests {
    // MARK: Fixtures

    private static func source(_ name: String) -> VodSource {
        VodSource(name: name, baseURL: URL(string: "https://\(name.hashValue.magnitude).example.invalid")!, enabled: true)
    }

    private static let a = source("示例源 A"), b = source("示例源 B"), c = source("示例源 C")

    private static func offer(_ source: VodSource, _ title: String, year: Int? = nil, remarks: String? = nil) -> VodOffer {
        VodOffer(source: source, vodID: "\(title)-\(source.name)", title: title, year: year, remarks: remarks)
    }

    private static func card(_ title: String, year: Int? = 2024, remarks: String? = nil, sources: [VodSource]) -> VodTitle {
        VodTitle(id: "m:\(title)|\(year ?? 0)", titleKey: "key-\(title)", title: title, year: year, remarks: remarks,
                 offers: sources.map { offer($0, title, year: year, remarks: remarks) })
    }

    private static func failure(_ source: VodSource) -> VodSourceFailure { VodSourceFailure(source: source, error: .timeout) }

    // MARK: Entry and routes

    @Test func theSectionIsReachableOnlyWhileItIsOn() {
        #expect(VodAvailability.page(.vod, vodEnabled: false) == .home)
        #expect(VodAvailability.page(.vod, vodEnabled: true) == .vod)
        for page in [HomePage.home, .recents, .drives, .cinema] {
            #expect(VodAvailability.page(page, vodEnabled: false) == page)
            #expect(VodAvailability.page(page, vodEnabled: true) == page)
        }
    }

    @Test func theSidebarListsVodBetweenLiveAndNASOnlyWhenOn() {
        #expect(HomeOpenAction.entries(vodEnabled: false) == [.open, .url, .live, .nas])
        #expect(HomeOpenAction.entries(vodEnabled: true) == [.open, .url, .live, .vod, .nas])
        #expect(HomeOpenAction.allCases == [.open, .url, .live, .nas], "the four entries that are always there stay what they were")
        let without = ["首页", "最近播放"] + HomeOpenAction.entries(vodEnabled: false).map(\.title) + ["设置"]
        let titles = ["首页", "最近播放"] + HomeOpenAction.entries(vodEnabled: true).map(\.title) + ["设置"]
        #expect(!without.contains("影视"))
        let live = titles.firstIndex(of: HomeOpenAction.live.title), vod = titles.firstIndex(of: "影视"), nas = titles.firstIndex(of: HomeOpenAction.nas.title)
        #expect(live != nil && vod == live.map { $0 + 1 } && nas == vod.map { $0 + 1 })
        #expect(HomeSidebar.width(titles: titles) >= HomeSidebar.width(titles: without))
        // With the cinema on, its row follows 最近播放 and the sidebar is not narrower.
        let withCinema = ["首页", "最近播放", HomePage.cinema.title] + HomeOpenAction.entries(vodEnabled: true).map(\.title) + ["设置"]
        #expect(HomeSidebar.entryTitles(cinemaEnabled: true).prefix(3) == ["首页", "最近播放", HomePage.cinema.title][...])
        #expect(HomeSidebar.width(titles: withCinema) >= HomeSidebar.width(titles: titles))
        // With the section off (the default and the public build) the list the sidebar draws is today's.
        if !FlayerPreferencesStore.shared.value.vodEnabled { #expect(HomeOpenAction.shown == HomeOpenAction.allCases) }
    }

    @Test func theVodEntryIsAPageWithoutEllipsisOrCard() {
        #expect(HomeOpenAction.vod.title == "影视" && !HomeOpenAction.vod.title.hasSuffix("…"))
        #expect(HomeOpenAction.vod.symbol == "film.stack")
        #expect(HomeOpenAction.vod.card == nil)
        #expect(HomeOpenAction.vod.page == .vod && HomeOpenAction.nas.page == .drives && HomeOpenAction.live.page == .live)
        #expect(HomeOpenAction.cards == [.open, .url, .live])
    }

    @Test func theVodRouteIsAPageOfTheColumn() {
        #expect(HomeRoute.root(of: .vod) == .vod && HomeRoute.vod.page == .vod && HomeRoute.vod.titleKey == nil)
        var navigation = HomeNavigation()
        navigation.select(.vod)
        #expect(navigation.route == .vod)
        let wentBack = navigation.back()
        #expect(!wentBack, "the page is not a title page: there is nothing to go back from")
        navigation.select(.home)
        #expect(navigation.route == .home)
    }

    private func makeSession(vodEnabled: Bool) throws -> (FlayerSession, FlayerPreferencesStore, URL) {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("Flayer-vodpage-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let c = PlaybackCoordinator(configuration: .init(softwareRendering: true, audioEnabled: false, persistHistory: false),
                                    playlist: PlaylistStore(fileURL: folder.appendingPathComponent("playlist.json")),
                                    library: MediaLibrary(databaseURL: folder.appendingPathComponent("library.sqlite")))
        let session = FlayerSession(controller: c)
        let prefs = FlayerPreferencesStore(fileURL: folder.appendingPathComponent("preferences.json"))
        prefs.value.vodEnabled = vodEnabled
        prefs.attach(to: session)
        return (session, prefs, folder)
    }

    @Test func presentingVodNeedsTheSwitchAndSwitchingOffLeavesThePage() throws {
        let (off, _, offFolder) = try makeSession(vodEnabled: false)
        defer { try? FileManager.default.removeItem(at: offFolder) }
        off.presentVod()
        #expect(off.ui.navigation.route == .home, "no route into the section while it is off")

        let (on, prefs, onFolder) = try makeSession(vodEnabled: true)
        defer { try? FileManager.default.removeItem(at: onFolder) }
        on.presentVod()
        #expect(on.ui.navigation.route == .vod)
        prefs.value.vodEnabled = false
        #expect(on.ui.navigation.route == .home, "switching the section off while its page is open goes back to the home page")
        #expect(!on.hasVodLoaded, "nothing built the store on the way")
    }

    // MARK: State mapping

    private func data(sources: Int = 2, query: String = "时", phase: VodStore.SearchPhase = .idle, results: [VodTitle] = [],
                      failures: [VodSourceFailure] = [], queried: Int? = nil, wait: DriveListingPhase = .idle,
                      availability: VodPageAvailability = .init(), configuredSourceCount: Int = 0) -> VodPageData {
        VodPageData(enabledSourceCount: sources, query: query, phase: phase, results: results, failures: failures,
                    queriedSourceCount: queried ?? sources, hasMore: false, isLoadingMore: false, wait: wait,
                    availability: availability, configuredSourceCount: configuredSourceCount)
    }

    @Test func everyStateMapsToItsContent() {
        let one = Self.card("时轨之门", sources: [Self.a])
        #expect(VodPageRules.content(data(sources: 0)) == .noSources)
        var availability = VodPageAvailability()
        availability.charts = true
        #expect(VodPageRules.content(data(sources: 0, availability: availability, configuredSourceCount: 2)) == .noUsableSources)
        #expect(VodPageRules.content(data(sources: 0, availability: availability)) == .noSources)
        #expect(VodPageRules.content(data(query: "", availability: availability)) == .charts)
        #expect(VodPageRules.content(data(sources: 0, phase: .loaded, results: [one])) == .noSources, "no enabled source wins over what is left")
        #expect(VodPageRules.content(data(query: "")) == .first)
        #expect(VodPageRules.content(data(phase: .searching, wait: .quiet)) == .blank)
        #expect(VodPageRules.content(data(phase: .searching, wait: .skeleton)) == .skeleton)
        #expect(VodPageRules.content(data(phase: .searching, wait: .slow)) == .skeleton)
        #expect(VodPageRules.content(data(phase: .searching, results: [one], wait: .skeleton)) == .grid, "what has returned shows at once")
        #expect(VodPageRules.content(data(phase: .loaded, results: [one])) == .grid)
        #expect(VodPageRules.content(data(phase: .loaded)) == .noResults)
        #expect(VodPageRules.content(data(phase: .loaded, failures: [Self.failure(Self.a)], queried: 2)) == .noResults, "one source answered with nothing")
        #expect(VodPageRules.content(data(phase: .loaded, failures: [Self.failure(Self.a), Self.failure(Self.b)])) == .allFailed)
        #expect(VodPageRules.content(data(sources: 1, phase: .loaded, failures: [Self.failure(Self.a)])) == .allFailed)
    }

    @Test(arguments: 0..<16)
    func optionalModesAreOrderedAndFallbackIsAlwaysSearch(mask: Int) {
        var a = VodPageAvailability()
        a.browse = mask & 1 != 0
        a.follow = mask & 2 != 0
        a.creators = mask & 4 != 0
        a.charts = mask & 8 != 0
        var expected: [VodPageMode] = [.search]
        if a.browse { expected.append(.browse) }
        if a.follow { expected.append(.follow) }
        if a.creators { expected.append(.creators) }
        let modes = VodPageRules.modes(a)
        #expect(modes == expected)
        #expect(VodPageRules.showsModePicker(modes) == (expected.count > 1))
        for mode in VodPageMode.allCases {
            #expect(VodPageRules.effectiveMode(stored: mode, available: modes) == (expected.contains(mode) ? mode : .search))
        }
        #expect(data().mode == .search && data().availability == VodPageAvailability())
        #expect(data().cinemaTitleKeys == nil && data().answeredSourceCount == nil)
    }

    @Test func theSummaryFollowsTheSearch() {
        let cards = [Self.card("时轨之门", sources: [Self.a, Self.b]), Self.card("星环战记", sources: [Self.b])]
        #expect(VodPageRules.summary(data(sources: 0)) == .none)
        #expect(VodPageRules.summary(data()) == .none)
        #expect(VodPageRules.summary(data(phase: .searching, queried: 3, wait: .quiet)) == .searching(sourceCount: 3))
        #expect(VodPageRules.summary(data(phase: .searching, wait: .skeleton)) == .searching(sourceCount: 2))
        #expect(VodPageRules.summary(data(phase: .searching, results: cards, wait: .slow)) == .slow)
        #expect(VodPageRules.summary(data(phase: .loaded, results: cards)) == .results(query: "时", count: 2, sourceCount: 2))
        #expect(VodPageRules.summary(data(phase: .loaded)) == .none)
        #expect(VodPageRules.showsSpinner(data(phase: .searching)) && !VodPageRules.showsSpinner(data(phase: .loaded)))
    }

    @Test func theNoticeNamesTheFailedSourcesAndHidesRetryWhileSearching() {
        let card = Self.card("时轨之门", sources: [Self.a])
        #expect(VodPageRules.failureNotice(data(phase: .loaded, results: [card])) == nil)
        let notice = VodPageRules.failureNotice(data(sources: 3, phase: .loaded, results: [card], failures: [Self.failure(Self.c)]))
        #expect(notice == VodFailureNotice(failedCount: 1, names: ["示例源 C"], canRetry: true))
        let running = VodPageRules.failureNotice(data(sources: 3, phase: .searching, results: [card], failures: [Self.failure(Self.c)], wait: .skeleton))
        #expect(running?.canRetry == false, "a retry would drop the sources that are still pending")
        #expect(VodPageRules.failureNotice(data(sources: 1, phase: .loaded, failures: [Self.failure(Self.a)])) == nil, "the all-failed state has its own buttons")
        #expect(VodPageRules.failureNotice(data(sources: 0, failures: [Self.failure(Self.a)])) == nil)
    }

    @Test func failedNamesListThreeAtMostThenTwoAndTheTotal() {
        #expect(VodPageRules.failedNames(["A"], count: 1) == "A")
        #expect(VodPageRules.failedNames(["A", "B", "C"], count: 3) == "A、B、C")
        #expect(VodPageRules.failedNames(["A", "B", "C", "D", "E"], count: 5) == "A、B 等 5 个")
        let notice = VodFailureNotice(failedCount: 2, names: ["示例源 B", "示例源 C"], canRetry: true)
        #expect(VodPageRules.noticeText(notice) == "2 个源没有回应：示例源 B、示例源 C")
    }

    @Test func summaryTextsAreTheSpecifiedOnes() {
        #expect(VodPageRules.summaryText(.searching(sourceCount: 3)) == "正在 3 个源里搜索…")
        #expect(VodPageRules.summaryText(.slow) == "有的源响应较慢，先显示已经返回的结果")
        #expect(VodPageRules.summaryText(.results(query: "时", count: 10, sourceCount: 3)) == "“时”· 10 部 · 来自 3 个源")
        #expect(VodPageRules.summaryText(.none) == nil)
        #expect(VodPageRules.announcement(count: 10) == "找到 10 部")
        let long = String(repeating: "雾", count: 60)
        let text = VodPageRules.summaryText(.results(query: long, count: 1, sourceCount: 1)) ?? ""
        #expect(text.contains("…") && text.count < 60, "a long query is cut in its middle")
        #expect(VodPageRules.fullSummaryText(.results(query: long, count: 1, sourceCount: 1))?.contains(long) == true)
        #expect(VodPageRules.shortened("雾港", limit: 24) == "雾港")
        let cut = VodPageRules.shortened("0123456789ABCDEFGHIJKLMNOPQRSTUVWXYZ", limit: 11)
        #expect(cut.count == 11 && cut.hasPrefix("01234") && cut.hasSuffix("VWXYZ") && cut.contains("…"))
    }

    // MARK: Search field

    @Test func theFieldSubmitsTrimmedTextAndNeverAnEmptyOne() {
        #expect(VodPageRules.submission(from: "  时轨之门 \n") == "时轨之门")
        #expect(VodPageRules.submission(from: "") == nil && VodPageRules.submission(from: "   ") == nil)
        #expect(VodPageRules.escapeClearsField(text: "时") && !VodPageRules.escapeClearsField(text: ""))
        #expect(VodPageRules.searchEnabled(data(sources: 2)) && !VodPageRules.searchEnabled(data(sources: 0)))
        #expect(VodPageRules.focusesSearchOnEntry(data()) && !VodPageRules.focusesSearchOnEntry(data(sources: 0)))
        #expect(!VodPageRules.focusesSearchOnEntry(data(phase: .loaded, results: [Self.card("时轨之门", sources: [Self.a])])), "a page with results keeps the focus where it is")
    }

    // MARK: Cards

    @Test func aCardsCaptionIsYearAndRemarksOrTheOneThatExists() {
        #expect(VodPageRules.caption(year: 2024, remarks: "全 24 集") == "2024 · 全 24 集")
        #expect(VodPageRules.caption(year: nil, remarks: "HD") == "HD")
        #expect(VodPageRules.caption(year: 2023, remarks: nil) == "2023")
        #expect(VodPageRules.caption(year: 2023, remarks: "  ") == "2023")
        #expect(VodPageRules.caption(year: nil, remarks: nil) == nil)
    }

    @Test func theChipShowsFromTwoSourcesAndTheHelpNamesThem() {
        #expect(VodPageRules.chip(sourceCount: 1) == nil && VodPageRules.chip(sourceCount: 0) == nil)
        #expect(VodPageRules.chip(sourceCount: 2) == "2 个源" && VodPageRules.chip(sourceCount: 3) == "3 个源")
        let two = Self.card("时轨之门", year: 2024, sources: [Self.a, Self.b])
        #expect(VodPageRules.help(for: two) == "时轨之门（2024）· 来自 示例源 A、示例源 B")
        let undated = Self.card("雾港的回声", year: nil, sources: [Self.c])
        #expect(VodPageRules.help(for: undated) == "雾港的回声 · 来自 示例源 C")
    }

    @Test func aCardCarriesProgressFinishedStateAndTheChipInItsSpokenValue() {
        let two = Self.card("时轨之门", year: 2024, remarks: "全 24 集", sources: [Self.a, Self.b])
        let plain = VodPageRules.card(for: two)
        #expect(plain.caption == "2024 · 全 24 集" && plain.chip == "2 个源" && plain.progress == nil && !plain.isFinished)
        #expect(plain.spokenValue == "2024 · 全 24 集, 2 个源")
        var watch = VodTitleWatchSummary.empty
        watch.cardProgress = 0.4
        let partway = VodPageRules.card(for: two, watch: watch)
        #expect(partway.progress == 0.4 && !partway.isFinished && partway.spokenValue.contains("2 个源"))
        watch.isFinished = true
        watch.cardProgress = 1
        let done = VodPageRules.card(for: two, watch: watch)
        #expect(done.progress == nil && done.isFinished && done.spokenValue.contains("已看完"))
        let single = VodPageRules.card(for: Self.card("晴空物语", year: nil, sources: [Self.a]))
        #expect(single.caption == nil && single.chip == nil && single.spokenValue == "")
    }

    // MARK: Paging, layout, timing

    @Test func pagingArithmetic() {
        #expect(VodPaging.pageSize == 60)
        #expect(VodPaging.visibleCount(total: 25, limit: 60) == 25 && VodPaging.visibleCount(total: 100, limit: 60) == 60)
        #expect(!VodPaging.showsMore(total: 25, limit: 60, hasMore: false))
        #expect(VodPaging.showsMore(total: 25, limit: 60, hasMore: true), "a source has another page")
        #expect(VodPaging.showsMore(total: 100, limit: 60, hasMore: false), "cards are held back")
        let held = VodPaging.step(total: 200, limit: 60, hasMore: true)
        #expect(held.limit == 120 && !held.loadsNextPage, "more is loaded than shown: no request")
        let reach = VodPaging.step(total: 100, limit: 60, hasMore: true)
        #expect(reach.limit == 120 && reach.loadsNextPage, "the raise passes what is loaded: the next page is asked for")
        let last = VodPaging.step(total: 100, limit: 60, hasMore: false)
        #expect(last.limit == 120 && !last.loadsNextPage)
    }

    @Test func narrowBelow720() {
        #expect(VodPageRules.isNarrow(width: 719) && VodPageRules.isNarrow(width: 640))
        #expect(!VodPageRules.isNarrow(width: 720) && !VodPageRules.isNarrow(width: 1000))
        #expect(FlayerMetrics.vodSearchFieldWidth == 260)
    }

    @Test func theWaitClockKeepsTheDriveBrowsersRhythm() {
        #expect(VodSearchClock.phase(after: .zero) == .quiet)
        #expect(VodSearchClock.phase(after: .milliseconds(599)) == .quiet)
        #expect(VodSearchClock.phase(after: .milliseconds(600)) == .skeleton)
        #expect(VodSearchClock.phase(after: .milliseconds(9_999)) == .skeleton)
        #expect(VodSearchClock.phase(after: .seconds(10)) == .slow)
        #expect(VodSearchClock.schedule.map(\.phase) == [.quiet, .skeleton, .slow])
    }

    // MARK: Poster cache

    @Test func onlyPlainWebAddressesAreFetchedAndPicturesAreScaledDown() throws {
        #expect(VodPosterCache.isLoadable(URL(string: "https://a.example.invalid/p.jpg")!))
        #expect(VodPosterCache.isLoadable(URL(string: "http://127.0.0.1:1/p.png")!))
        #expect(!VodPosterCache.isLoadable(URL(string: "file:///tmp/p.png")!))
        #expect(!VodPosterCache.isLoadable(URL(string: "ftp://a.example.invalid/p.png")!))
        #expect(!VodPosterCache.isLoadable(URL(string: "https://user:pw@a.example.invalid/p.png")!))

        let rep = try #require(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 1000, pixelsHigh: 1500, bitsPerSample: 8, samplesPerPixel: 4,
                                                hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0))
        let png = try #require(rep.representation(using: .png, properties: [:]))
        let image = try #require(VodPosterCache.decode(png, maximumPixel: 486))
        #expect(image.size.height == 486 && image.size.width == 324)
        #expect(VodPosterCache.decode(Data("<html></html>".utf8), maximumPixel: 486) == nil)
        #expect(VodPosterCache.decode(Data(), maximumPixel: 486) == nil)
    }
}

@Suite("VOD catalog: interim results while a search runs")
struct VodCatalogProgressTests {
    private final class Log: @unchecked Sendable {
        private let lock = NSLock()
        private var items: [VodSearchResult] = []
        func add(_ value: VodSearchResult) { lock.lock(); items.append(value); lock.unlock() }
        var values: [VodSearchResult] { lock.lock(); defer { lock.unlock() }; return items }
    }

    private static func listing(_ id: String, _ name: String) -> LoopbackHTTPServer.Response {
        .json(["code": 1, "page": 1, "pagecount": 1, "limit": 20, "total": 1,
               "list": [["vod_id": id, "vod_name": name, "vod_year": "2024", "vod_play_from": "x", "vod_play_url": "正片$https://cdn.example.invalid/m.m3u8"]]])
    }

    @Test func everyAnsweringSourceButTheLastReportsWhatHasReturned() async throws {
        let a = try LoopbackHTTPServer { _ in Self.listing("1", "时轨之门") }
        let b = try LoopbackHTTPServer { _ in Self.listing("2", "星环战记") }
        let c = try LoopbackHTTPServer { _ in .text("<?xml version=\"1.0\"?><rss/>", type: "application/xml") }
        let urlA = try await a.start(), urlB = try await b.start(), urlC = try await c.start()
        defer { a.stop(); b.stop(); c.stop() }
        let sources = [VodSource(name: "示例源 A", baseURL: urlA), VodSource(name: "示例源 B", baseURL: urlB), VodSource(name: "示例源 C", baseURL: urlC)]

        let log = Log()
        let catalog = VodCatalog(client: VodCMSClient(timeout: 5), maxConcurrency: 1, perSourceTimeout: 5)
        let final = await catalog.search(query: "时", sources: sources, progress: { log.add($0) })

        let interim = log.values
        #expect(interim.count == 2, "after the first and the second source; the last one is the return value")
        #expect(interim.first?.titles.map(\.title) == ["时轨之门"])
        #expect(interim.first?.failures.isEmpty == true)
        #expect(interim.last?.titles.count == 2)
        #expect(final.titles.count == 2 && final.failures.count == 1 && final.queriedSourceCount == 3)

        let plain = await catalog.search(query: "时", sources: sources)
        #expect(plain.titles.map(\.title) == final.titles.map(\.title), "a progress hook does not change the result")
    }

    @Test func noQueryOrNoSourceReportsNothing() async {
        let log = Log()
        let catalog = VodCatalog(client: VodCMSClient(timeout: 5), maxConcurrency: 1, perSourceTimeout: 5)
        let result = await catalog.search(query: "  ", sources: [], progress: { log.add($0) })
        #expect(result.queriedSourceCount == 0 && log.values.isEmpty)
    }
}

@Suite("VOD page surfaces")
@MainActor struct VodPageRenderTests {
    static let names = ["vod-results-grid", "vod-results-partial-failure", "vod-results-narrow-640", "vod-searching",
                        "vod-empty-first", "vod-empty-no-sources", "vod-empty-no-results", "vod-empty-all-failed"]

    /// Gated like the other render tests (FLAYER_RENDER_UI_TEST=1): every 影视 surface renders in both appearances and is not blank.
    /// `FLAYER_VOD_RENDER_OUT` keeps the pictures in that folder.
    @Test(.enabled(if: ProcessInfo.processInfo.environment["FLAYER_RENDER_UI_TEST"] == "1"))
    func everyVodSurfaceRendersInBothAppearances() throws {
        let kept = ProcessInfo.processInfo.environment["FLAYER_VOD_RENDER_OUT"]
        let out = kept.map { URL(fileURLWithPath: $0, isDirectory: true) }
            ?? FileManager.default.temporaryDirectory.appendingPathComponent("flayer-vod-render-" + UUID().uuidString, isDirectory: true)
        defer { if kept == nil { try? FileManager.default.removeItem(at: out) } }
        var arguments = ["--render-ui", "--out", out.path]
        for name in Self.names { arguments += ["--surface", name] }
        #expect(FlayerRenderUI.run(arguments: arguments) == 0)
        for name in Self.names {
            for appearance in ["light", "dark"] {
                let data = try Data(contentsOf: out.appendingPathComponent("\(name)--\(appearance).png"))
                let rep = try #require(NSBitmapImageRep(data: data))
                var seen = Set<UInt32>()
                for y in stride(from: 0, to: rep.pixelsHigh, by: 9) {
                    for x in stride(from: 0, to: rep.pixelsWide, by: 9) {
                        guard let c = rep.colorAt(x: x, y: y)?.usingColorSpace(.sRGB) else { continue }
                        seen.insert(UInt32(c.redComponent * 255) << 16 | UInt32(c.greenComponent * 255) << 8 | UInt32(c.blueComponent * 255))
                    }
                }
                #expect(seen.count > 8, "\(name)--\(appearance) is blank")
            }
        }
    }
}
