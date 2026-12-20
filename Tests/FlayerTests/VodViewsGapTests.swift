import AppKit
import Foundation
import SwiftUI
import Testing
@testable import Flayer

// What the views of the 影视 section add on top of their rules: the wiring of ⌘F, the singular sentences, the retry summary, the focus
// moves, the stall fail-over, the layering of an episode button, the warning words of a line row, and what the source manager's buttons
// and menu do to the store. None of them opens a window, plays a sound or touches the network.

private let a = VodSource(name: "示例源 A", baseURL: URL(string: "https://a.example.invalid")!, enabled: true)  // l10n-ignore
private let b = VodSource(name: "示例源 B", baseURL: URL(string: "https://b.example.invalid")!, enabled: true)  // l10n-ignore
private let c = VodSource(name: "示例源 C", baseURL: URL(string: "https://c.example.invalid")!, enabled: true)  // l10n-ignore

@MainActor private func makeSession(vodEnabled: Bool) throws -> (FlayerSession, FlayerPreferencesStore, URL) {
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent("Flayer-vodviews-" + UUID().uuidString)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    let controller = PlaybackCoordinator(configuration: .init(softwareRendering: true, audioEnabled: false, persistHistory: false),
                                         playlist: PlaylistStore(fileURL: folder.appendingPathComponent("playlist.json")),
                                         library: MediaLibrary(databaseURL: folder.appendingPathComponent("library.sqlite")))
    let session = FlayerSession(controller: controller)
    let prefs = FlayerPreferencesStore(fileURL: folder.appendingPathComponent("preferences.json"))
    prefs.value.vodEnabled = vodEnabled
    prefs.attach(to: session)
    return (session, prefs, folder)
}

private func title(_ offers: [VodOffer], key: String = "k-t") -> VodTitle {
    VodTitle(id: "m:\(key)", titleKey: key, title: "时轨之门", year: 2024, offers: offers)  // l10n-ignore
}

private func line(_ index: Int, episodes: Int) -> VodPlayLine {
    VodPlayLine(index: index, name: "线路\(index + 1)", episodes: (0..<episodes).map { i in  // l10n-ignore
        VodEpisode(number: i + 1, label: "\(i + 1)", streamURL: URL(string: "https://v.example.invalid/\(index)/\(i + 1).m3u8")!)
    })
}

private func offer(_ source: VodSource, lines: [VodPlayLine]) -> VodOffer {
    VodOffer(source: source, vodID: "v-\(source.name)", title: "时轨之门", year: 2024, lines: lines, detailLoaded: true)  // l10n-ignore
}

// MARK: - The page

@Suite("VOD page: ⌘F, singular sentences, the retry summary")
@MainActor struct VodPageWiringTests {
    private static func inChinese<T>(_ body: () throws -> T) rethrows -> T { try FlayerL10n.$override.withValue(.zhHans) { try body() } }

    @Test func commandFFocusesThePageFieldOnlyWhileThePageIsOnScreen() {
        func focuses(_ route: HomeRoute = .vod, enabled: Bool = true, media: Bool = false, detail: Bool = false, overlay: Bool = false) -> Bool {
            VodSearchShortcut.focusesPageField(route: route, vodEnabled: enabled, hasMedia: media, detailOpen: detail, overlayActive: overlay)
        }
        #expect(focuses())
        #expect(!focuses(.home) && !focuses(.recents) && !focuses(.drives), "on any other page ⌘F is 简索")
        #expect(!focuses(enabled: false) && !focuses(media: true) && !focuses(detail: true) && !focuses(overlay: true))
    }

    @Test func theMenuActionPutsTheFocusInTheFieldOnThePageAndOpensQuickSearchElsewhere() throws {
        let (session, prefs, folder) = try makeSession(vodEnabled: true)
        defer { try? FileManager.default.removeItem(at: folder); _ = prefs }
        session.presentVod()
        #expect(session.ui.navigation.route == .vod)
        let before = session.ui.vodSearchFocus
        session.presentQuickSearch()
        #expect(session.ui.vodSearchFocus == before + 1, "the page's field is asked to take the focus")
        #expect(session.ui.overlay == .none, "and 简索 stays closed")
        #expect(!session.hasVodLoaded, "nothing built the store on the way")

        session.ui.navigation.select(.home)
        session.presentQuickSearch()
        #expect(session.ui.overlay == .quickSearch(.files))
        #expect(session.ui.vodSearchFocus == before + 1)
    }

    @Test func withTheSectionOffCommandFIsAlwaysQuickSearch() throws {
        let (session, prefs, folder) = try makeSession(vodEnabled: false)
        defer { try? FileManager.default.removeItem(at: folder); _ = prefs }
        session.ui.navigation.select(.vod)   // a stale route
        session.presentQuickSearch()
        #expect(session.ui.overlay == .quickSearch(.files) && session.ui.vodSearchFocus == 0)
    }

    private func cards(_ count: Int, sources: [VodSource]) -> [VodTitle] {
        (0..<count).map { n in
            VodTitle(id: "m:\(n)", titleKey: "k\(n)", title: "片\(n)", year: 2024, offers: sources.map { offer($0, lines: [line(0, episodes: 3)]) })  // l10n-ignore
        }
    }

    @Test func everySingularSentencePicksItsOwnKey() {
        Self.inChinese {
            // (count == 1, sources == 1), (1, many), (many, 1), (many, many)
            #expect(VodPageRules.summaryText(.results(query: "时", count: 1, sourceCount: 1)) == "“时”· 1 部 · 来自 1 个源")
            #expect(VodPageRules.summaryText(.results(query: "时", count: 1, sourceCount: 3)) == "“时”· 1 部 · 来自 3 个源")
            #expect(VodPageRules.summaryText(.results(query: "时", count: 7, sourceCount: 1)) == "“时”· 7 部 · 来自 1 个源")
            #expect(VodPageRules.summaryText(.results(query: "时", count: 7, sourceCount: 3)) == "“时”· 7 部 · 来自 3 个源")
            #expect(VodPageRules.summaryText(.searching(sourceCount: 1)) == "正在 1 个源里搜索…")
            #expect(VodPageRules.summaryText(.searching(sourceCount: 2)) == "正在 2 个源里搜索…")
            #expect(VodPageRules.firstStateMessage(sourceCount: 1) == "在上面输入片名，按回车。会同时在已启用的 1 个源里找。")
            #expect(VodPageRules.firstStateMessage(sourceCount: 2) == "在上面输入片名，按回车。会同时在已启用的 2 个源里找。")
            let one = VodFailureNotice(failedCount: 1, names: ["示例源 C"], canRetry: true)  // l10n-ignore
            #expect(VodPageRules.noticeText(one) == "1 个源没有回应：示例源 C")  // l10n-ignore
            let two = VodFailureNotice(failedCount: 2, names: ["示例源 B", "示例源 C"], canRetry: true)  // l10n-ignore
            #expect(VodPageRules.noticeText(two) == "2 个源没有回应：示例源 B、示例源 C")  // l10n-ignore
        }
    }

    @Test func theSingularSentencesAreInEveryTableWithTheSamePlaceholders() throws {
        let keys = ["正在 1 个源里搜索…", "1 个源没有回应：%@", "“%@”· 1 部 · 来自 1 个源", "“%@”· 1 部 · 来自 %@ 个源", "“%@”· %@ 部 · 来自 1 个源",
                    "在上面输入片名，按回车。会同时在已启用的 1 个源里找。"]
        for language in FlayerL10n.Language.allCases where language != .zhHans {
            let url = FlayerLocalizationTests.root.appendingPathComponent("Sources/Flayer/Resources/Localization/\(language.rawValue).json")
            let root = try #require(try JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
            let table = try #require(root["strings"] as? [String: String])
            for key in keys {
                let text = try #require(table[key], "\(language.rawValue): missing \(key)")
                #expect(FlayerL10n.placeholderCount(text) == FlayerL10n.placeholderCount(key), "\(language.rawValue): placeholders of \(key) -> \(text)")
            }
        }
    }

    @Test func aRetryCountsOnlyTheSourcesItAsks() {
        let shown = cards(4, sources: [a, b])
        let failed = [VodSourceFailure(source: c, error: .timeout)]
        // Three sources were searched; one failed; the retry asks that one: the summary says 1, not 3.
        let retry = VodPageData(enabledSourceCount: 3, query: "时", phase: .searching, results: shown, failures: failed, queriedSourceCount: 3, wait: .quiet,  // l10n-ignore
                                searchingSourceCount: 1)
        #expect(VodPageRules.summary(retry) == .searching(sourceCount: 1))
        #expect(VodPageRules.content(retry) == .grid, "what is on screen stays")
        #expect(VodPageRules.failureNotice(retry)?.canRetry == false)
        // A fresh search asks every enabled source.
        let fresh = VodPageData(enabledSourceCount: 3, query: "时", phase: .searching, queriedSourceCount: 3, wait: .quiet, searchingSourceCount: 3)  // l10n-ignore
        #expect(VodPageRules.summary(fresh) == .searching(sourceCount: 3))
        // Without the count (a fixture) the queried count stands.
        let plain = VodPageData(enabledSourceCount: 3, query: "时", phase: .searching, queriedSourceCount: 2, wait: .quiet)  // l10n-ignore
        #expect(VodPageRules.summary(plain) == .searching(sourceCount: 2))
    }

    @Test func theStoreCountsTheSourcesOfASearchAndOfARetry() async throws {
        let folder = try ArtworkTestSupport.scratchFolder("vod-retrycount")
        let prefs = FlayerPreferencesStore(fileURL: folder.appendingPathComponent("prefs.json"))
        let library = MediaLibrary(databaseURL: folder.appendingPathComponent("lib.sqlite"))
        let store = VodStore(preferences: { prefs }, library: library, client: VodCMSClient(timeout: 5))
        defer { library.close(); store.itemStore.close() }
        // No source is enabled: the search ends at once and asks none.
        #expect(store.searchingSourceCount == 0)
        await store.search("时").value   // l10n-ignore
        #expect(store.searchingSourceCount == 0)
        await store.retryFailedSources().value
        #expect(store.searchingSourceCount == 0, "nothing failed, nothing was retried")
    }
}

// MARK: - Focus

@Suite("VOD detail: keyboard moves")
struct VodFocusTests {
    @Test @MainActor func commandFFocusesSearchWithoutLeavingFollow() throws {
        let (session, prefs, folder) = try makeSession(vodEnabled: true)
        defer { try? FileManager.default.removeItem(at: folder); _ = prefs }
        try prefs.setVodFeature(.seriesSubscriptions, enabled: true)
        session.presentVod()
        session.ui.vodPageMode = .follow
        let before = session.ui.vodSearchFocus
        session.presentQuickSearch()
        #expect(session.ui.vodPageMode == .follow)
        #expect(session.ui.vodSearchFocus == before + 1)
        #expect(session.ui.overlay == .none)
        #expect(!session.hasVodLoaded)
    }

    @Test func aListMovesUpAndDownAndStopsAtItsEnds() {
        #expect(VodFocusMove.target(from: 0, arrow: .down, count: 3, columns: 1) == 1)
        #expect(VodFocusMove.target(from: 2, arrow: .up, count: 3, columns: 1) == 1)
        #expect(VodFocusMove.target(from: 0, arrow: .up, count: 3, columns: 1) == nil)
        #expect(VodFocusMove.target(from: 2, arrow: .down, count: 3, columns: 1) == nil)
        #expect(VodFocusMove.target(from: 5, arrow: .down, count: 3, columns: 1) == nil, "an index that is not in the list goes nowhere")
        #expect(VodFocusMove.target(from: 0, arrow: .down, count: 0, columns: 1) == nil)
    }

    @Test func disabledItemsArePassedOver() {
        let enabled: (Int) -> Bool = { $0 != 1 }
        #expect(VodFocusMove.target(from: 0, arrow: .down, count: 4, columns: 1, isEnabled: enabled) == 2)
        #expect(VodFocusMove.target(from: 2, arrow: .up, count: 4, columns: 1, isEnabled: enabled) == 0)
        #expect(VodFocusMove.target(from: 2, arrow: .up, count: 3, columns: 1, isEnabled: { $0 == 2 }) == nil)
    }

    @Test func aGridMovesByOneAndByARow() {
        // 24 buttons, 5 to a row
        #expect(VodFocusMove.target(from: 7, arrow: .right, count: 24, columns: 5) == 8)
        #expect(VodFocusMove.target(from: 7, arrow: .left, count: 24, columns: 5) == 6)
        #expect(VodFocusMove.target(from: 7, arrow: .down, count: 24, columns: 5) == 12)
        #expect(VodFocusMove.target(from: 7, arrow: .up, count: 24, columns: 5) == 2)
        #expect(VodFocusMove.target(from: 2, arrow: .up, count: 24, columns: 5) == nil)
        #expect(VodFocusMove.target(from: 23, arrow: .right, count: 24, columns: 5) == nil)
        // Down from a column the last, short row does not reach: the last item.
        #expect(VodFocusMove.target(from: 18, arrow: .down, count: 24, columns: 5) == 23)
        #expect(VodFocusMove.target(from: 23, arrow: .down, count: 24, columns: 5) == nil)
    }

    @Test func theColumnsOfAnAdaptiveGridFollowItsWidth() {
        #expect(VodFocusMove.columns(width: 0, minimum: 52, spacing: 8) == 1)
        #expect(VodFocusMove.columns(width: 52, minimum: 52, spacing: 8) == 1)
        #expect(VodFocusMove.columns(width: 112, minimum: 52, spacing: 8) == 2)
        #expect(VodFocusMove.columns(width: 600, minimum: 52, spacing: 8) == 10)
    }

    @Test func theArrowKeysMapToArrows() {
        #expect(VodFocusMove.arrow(of: .upArrow) == .up && VodFocusMove.arrow(of: .downArrow) == .down)
        #expect(VodFocusMove.arrow(of: .leftArrow) == .left && VodFocusMove.arrow(of: .rightArrow) == .right)
        #expect(VodFocusMove.arrow(of: .return) == nil)
    }

    @Test func thePosterThatOpenedTheLayerGetsTheFocusBackWhileItIsStillShown() {
        #expect(VodFocusRules.posterToRestore(opened: "m:1", shown: ["m:0", "m:1"]) == "m:1")
        #expect(VodFocusRules.posterToRestore(opened: "m:9", shown: ["m:0", "m:1"]) == nil, "a card the new results no longer hold")
        #expect(VodFocusRules.posterToRestore(opened: nil, shown: ["m:0"]) == nil)
    }
}

// MARK: - Stall fail-over

@Suite("VOD player: leaving a stalled line")
@MainActor struct VodStallTests {
    private let t0 = Date(timeIntervalSince1970: 1_800_000_000)

    private func observe(_ tracker: inout VodStallTracker, at seconds: Double, buffering: Bool = true, vod: Bool = true, switching: Bool = false) -> Bool {
        tracker.observe(isVodPlayback: vod, isBuffering: buffering, isSwitching: switching, now: t0.addingTimeInterval(seconds))
    }

    @Test func aStallLeavesTheLineOnlyAfterMoreThanFiveSeconds() {
        var tracker = VodStallTracker()
        #expect(!observe(&tracker, at: 0))
        #expect(!observe(&tracker, at: 3))
        #expect(!observe(&tracker, at: 5), "exactly five seconds is not more than five")
        #expect(observe(&tracker, at: 6))
    }

    @Test func aBreakInTheStallStartsTheCountAgain() {
        var tracker = VodStallTracker()
        _ = observe(&tracker, at: 0)
        _ = observe(&tracker, at: 4)
        #expect(!observe(&tracker, at: 5, buffering: false))
        #expect(!observe(&tracker, at: 6))
        #expect(!observe(&tracker, at: 10))
        #expect(observe(&tracker, at: 12))
    }

    @Test func aStallThatGoesOnWaitsAnotherFullStretchBeforeTheNextMove() {
        var tracker = VodStallTracker()
        _ = observe(&tracker, at: 0)
        #expect(observe(&tracker, at: 6))
        #expect(!observe(&tracker, at: 7))
        #expect(!observe(&tracker, at: 11))
        #expect(observe(&tracker, at: 12))
    }

    @Test func otherPlaybackAndARunningSwitchNeverCount() {
        var tracker = VodStallTracker()
        _ = observe(&tracker, at: 0)
        #expect(!observe(&tracker, at: 10, vod: false), "not a 影视 item")
        #expect(tracker.stalledSince == nil)
        _ = observe(&tracker, at: 11)
        #expect(!observe(&tracker, at: 30, switching: true), "the switch that is reopening the video is not a stall")
        #expect(!observe(&tracker, at: 31))
    }

    private func fixture() -> (title: VodTitle, lines: [VodLineSelection]) {
        let oa = offer(a, lines: [line(0, episodes: 12), line(1, episodes: 12), line(2, episodes: 3)]), ob = offer(b, lines: [line(0, episodes: 12)])
        let t = title([oa, ob])
        return (t, VodDetailRules.allSelections(t))
    }

    private func result(_ selection: VodLineSelection, speed: Double?, playable: Bool = true) -> VodLineProbeResult {
        VodLineProbeResult(selection: selection, playable: playable, episodeCount: 12, measuredBytesPerSecond: speed)
    }

    @Test func theNextLineIsTheFastestOtherOneThatCarriesTheEpisode() {
        let f = fixture()
        let probes = [f.lines[1]: result(f.lines[1], speed: 1_000_000), f.lines[3]: result(f.lines[3], speed: 4_000_000)]
        // Playing line 0 of A; episode 8 is on every line but A's third.
        #expect(VodStallRules.nextLine(title: f.title, probes: probes, current: f.lines[0], tried: [], episode: 8) == f.lines[3])
        // The fastest was left already: the next one.
        #expect(VodStallRules.nextLine(title: f.title, probes: probes, current: f.lines[0], tried: [f.lines[3]], episode: 8) == f.lines[1])
        // Episode 2 is on A's third line too, which was never measured: it comes after the measured ones.
        #expect(VodStallRules.nextLine(title: f.title, probes: probes, current: f.lines[0], tried: [f.lines[3], f.lines[1]], episode: 2) == f.lines[2])
        // Nothing else carries episode 8.
        #expect(VodStallRules.nextLine(title: f.title, probes: probes, current: f.lines[0], tried: [f.lines[3], f.lines[1]], episode: 8) == nil)
    }

    @Test func aLineThatDidNotOpenIsNeverChosenAndAFilmTakesAnyLine() {
        let f = fixture()
        let probes = [f.lines[1]: result(f.lines[1], speed: nil, playable: false), f.lines[3]: result(f.lines[3], speed: nil, playable: false)]
        #expect(VodStallRules.nextLine(title: f.title, probes: probes, current: f.lines[0], tried: [], episode: 5) == nil, "the third line has only three episodes")
        #expect(VodStallRules.nextLine(title: f.title, probes: probes, current: f.lines[0], tried: [], episode: 0) == f.lines[2], "a film: any line with an item")
    }

    @Test func theAutomaticMoveHasItsOwnOSD() {
        let shown = VodLineMenuRules.osd(.automatic(VodLineName(source: "示例源 B", line: "线路1")))  // l10n-ignore
        #expect(shown.text == FL("卡住了，已换到 \(verbatim: "示例源 B") · \(verbatim: "线路1")") && shown.symbol == "arrow.triangle.2.circlepath")  // l10n-ignore
    }

    @Test func theStoreIsBuiltOnFirstUseNotBefore() throws {
        let (session, prefs, folder) = try makeSession(vodEnabled: true)
        defer { try? FileManager.default.removeItem(at: folder); _ = prefs }
        #expect(!session.hasVodLoaded)
        _ = session.vod
        #expect(session.hasVodLoaded)
    }
}

// MARK: - The detail layer's rows and buttons

@Suite("VOD detail: layering, warning words, probing buttons, breakpoint")
@MainActor struct VodDetailViewsTests {
    private static func data(probing: Bool, chosenSet: Bool, film: Bool = false) -> VodDetailData {
        let l = line(0, episodes: film ? 1 : 24)
        let o = offer(a, lines: [l])
        var data = VodDetailData(title: title([o]))
        data.isProbing = probing
        if chosenSet { data.chosen = VodDetailRules.selection(o, l) }
        return data
    }

    @Test func theProgressLineLiesInsideTheOutlineOfTheTargetEpisode() {
        #expect(VodDetailRules.progressInset(isTarget: false) == 0)
        #expect(VodDetailRules.progressInset(isTarget: true) >= FlayerMetrics.selectionOutlineWidth,
                "the 2 pt accent outline would paint over a line at the very edge")
        #expect(FlayerMetrics.vodEpisodeProgressHeight == 2)
    }

    @Test func anEpisodeInProgressThatIsAlsoTheTargetKeepsItsProgress() {
        var data = Self.data(probing: false, chosenSet: true)
        var watch = VodTitleWatchSummary.empty
        watch.watchedEpisodes = Set(1...4)
        watch.progressByEpisode = [5: 0.4]
        watch.resumeEpisode = 5
        watch.resumePosition = 560
        data.watch = watch
        let five = VodDetailRules.episodes(data, range: 1...6)[4]
        #expect(five.isTarget && five.progress == 0.4 && !five.isWatched, "the one button carries both marks")
    }

    @Test func theWarningWordsOfALineRowAreTheOnesThatWarn() {
        let l = line(0, episodes: 24)
        let o = offer(a, lines: [l])
        let slow = VodLineProbeResult(selection: VodDetailRules.selection(o, l), playable: true, episodeCount: 24, resolutionHeight: 720,
                                      bandwidthBitsPerSecond: 1_600_000, measuredBytesPerSecond: 250_000)
        let status = VodDetailRules.status(for: l, result: slow, total: 24, isProbing: false)
        #expect(status.state == .warning && status.warnings == [FL("可能偶尔缓冲")])
        let few = VodDetailRules.status(for: l, result: VodLineProbeResult(selection: slow.selection, playable: true, episodeCount: 12, resolutionHeight: 1080,
                                                                           bandwidthBitsPerSecond: 400_000, measuredBytesPerSecond: 5_800_000), total: 24, isProbing: false)
        #expect(few.warnings == [FL("只有 \(12) 集")])
        let smooth = VodDetailRules.status(for: l, result: VodLineProbeResult(selection: slow.selection, playable: true, episodeCount: 24, resolutionHeight: 1080,
                                                                              bandwidthBitsPerSecond: 400_000, measuredBytesPerSecond: 5_800_000), total: 24, isProbing: false)
        #expect(smooth.warnings.isEmpty && smooth.state == .ready)
    }

    @Test func onlyTheWarningWordsTakeTheWarningColour() {
        let text = "720p · 2.1 MB/s · \(FL("可能偶尔缓冲")) · \(FL("\(24) 集"))"
        let attributed = VodDetailRules.attributedStatus(text, warnings: [FL("可能偶尔缓冲")])
        let colored = attributed.runs.filter { $0.foregroundColor != nil }.map { String(attributed[$0.range].characters) }
        #expect(colored == [FL("可能偶尔缓冲")])
        #expect(String(attributed.characters) == text, "the text itself is unchanged")
        #expect(VodDetailRules.attributedStatus(text, warnings: []).runs.allSatisfy { $0.foregroundColor == nil })
    }

    @Test func theLineRowsOfAFilmDoNotJumpWhileTheLinesAreMeasured() {
        // A film's lines have no episode count to say: before a measurement the row would have no second line.
        func height(probing: Bool, probed: Bool) -> CGFloat {
            let l = line(0, episodes: 1)
            let o = offer(a, lines: [l])
            var data = VodDetailData(title: title([o]))
            data.isProbing = probing
            data.chosen = VodDetailRules.selection(o, l)
            if probed {
                let selection = VodDetailRules.selection(o, l)
                data.probes[selection] = VodLineProbeResult(selection: selection, playable: true, episodeCount: 1, resolutionHeight: 1080,
                                                            bandwidthBitsPerSecond: 400_000, measuredBytesPerSecond: 5_800_000)
            }
            let host = NSHostingView(rootView: VodLinesSection(data: data, expanded: false, toggle: {}, actions: VodDetailActions()).frame(width: 520))
            host.frame = NSRect(x: 0, y: 0, width: 520, height: 10)
            host.layoutSubtreeIfNeeded()
            return host.fittingSize.height
        }
        let idle = height(probing: false, probed: false), probing = height(probing: true, probed: false), done = height(probing: false, probed: true)
        #expect(idle > 0 && idle == probing && probing == done, "idle \(idle), probing \(probing), done \(done)")
    }

    @Test func theMainButtonPlaysWhileTheLinesAreStillBeingMeasured() {
        // As the store has it: before any result the first line is the chosen one.
        let measuring = VodDetailRules.buttons(Self.data(probing: true, chosenSet: true))
        #expect(measuring.isEnabled && measuring.primary.title == FL("播放第 \(1) 集"))
        // And with no line chosen yet while the measurement runs.
        #expect(VodDetailRules.buttons(Self.data(probing: true, chosenSet: false)).isEnabled)
        #expect(VodDetailRules.buttons(Self.data(probing: true, chosenSet: false, film: true)).isEnabled)
        // Not while the play lists have not arrived (nothing to play from), and not when no line can play.
        var loading = Self.data(probing: false, chosenSet: false)
        loading.isLoadingDetail = true
        loading.title = title([offer(a, lines: [])])
        #expect(!VodDetailRules.buttons(loading).isEnabled)
        var dead = Self.data(probing: false, chosenSet: true)
        for selection in VodDetailRules.allSelections(dead.title) {
            dead.probes[selection] = VodLineProbeResult(selection: selection, playable: false, episodeCount: 0, failure: .timeout)
        }
        #expect(!VodDetailRules.buttons(dead).isEnabled)
    }

    @Test func theCardTakesItsCompactFormUnder560PointsInsideTheMargins() {
        #expect(VodDetailRules.isCompact(innerWidth: 559) && !VodDetailRules.isCompact(innerWidth: 560))
        #expect(VodDetailRules.innerWidth(columnWidth: 640) == 576, "a 640 pt window still has the wide card")
        #expect(!VodDetailRules.isCompact(innerWidth: VodDetailRules.innerWidth(columnWidth: 640)))
        #expect(VodDetailRules.isCompact(innerWidth: VodDetailRules.innerWidth(columnWidth: 520)))
        #expect(VodDetailRules.innerWidth(columnWidth: 40) == 0)
    }

    @Test func choosingALineInTheLayerOnlyRemembersItAndDoesNotStartPlayback() throws {
        let (session, prefs, folder) = try makeSession(vodEnabled: true)
        defer { try? FileManager.default.removeItem(at: folder); _ = prefs }
        let first = line(0, episodes: 12), second = line(1, episodes: 12)
        let o = offer(a, lines: [first, second])
        let t = title([o])
        prefs.value.vodSources = [a]
        let pick = VodDetailRules.selection(o, second)
        VodDetailPlayback.selectLine(pick, title: t, session: session)
        #expect(session.vod.manualSelections[t.titleKey] == pick, "the choice is remembered")
        #expect(!session.hasMedia && session.model.phase == .idle, "and nothing opened")
        VodDetailPlayback.selectLine(nil, title: t, session: session)
        #expect(session.vod.manualSelections[t.titleKey] == nil, "automatic again")
        #expect(!session.hasMedia)
    }

    @Test func inTheDetailPageOpensThePanelOverThePlayingVideoOnly() throws {
        let (session, prefs, folder) = try makeSession(vodEnabled: true)
        defer { try? FileManager.default.removeItem(at: folder); _ = prefs }
        VodLinePlayback.openDetail(session: session)
        #expect(session.ui.overlay == .none, "with no 影视 item playing there is nothing to open")
        let identity = VodStableIdentity(titleKey: "k-t", episodeNumber: 3, displayName: "episode-3")
        session.model.media = FlayerMediaInfo(title: "时轨之门 第 3 集", sourceURL: VodURLCodec.encode(identity), engine: .mpv, renderer: "Test")  // l10n-ignore
        VodLinePlayback.openDetail(session: session)
        #expect(session.ui.overlay == .vodDetail)
    }
}

// MARK: - The source manager's buttons and menu

@Suite("VOD source manager: what the menu and the buttons do")
@MainActor struct VodSourceOperationsTests {
    private static func store(sources: [VodSource]) throws -> (VodStore, MediaLibrary, FlayerPreferencesStore) {
        let folder = try ArtworkTestSupport.scratchFolder("vod-operations")
        let prefs = FlayerPreferencesStore(fileURL: folder.appendingPathComponent("prefs.json"))
        prefs.value.vodSources = sources
        let library = MediaLibrary(databaseURL: folder.appendingPathComponent("lib.sqlite"))
        return (VodStore(preferences: { prefs }, library: library, client: VodCMSClient(timeout: 5)), library, prefs)
    }

    private static func rows(_ store: VodStore) -> [VodSourceRow] { VodSourceManagerRules.rows(sources: store.sources, states: store.sourceTestStates) }

    private let yes = VodSourceDialogAnswers(confirmDelete: { _ in true }, rename: { $0 + " 2" })
    private let no = VodSourceDialogAnswers(confirmDelete: { _ in false }, rename: { _ in nil })

    @Test func theMovesOfTheMenuChangeTheOrderOfTheSourcesInTheStore() throws {
        let (store, library, prefs) = try Self.store(sources: [a, b, c])
        defer { library.close(); store.itemStore.close(); _ = prefs }
        func order() -> [String] { store.sources.map(\.name) }
        #expect(order() == ["示例源 A", "示例源 B", "示例源 C"])  // l10n-ignore
        VodSourceManagerOperations.perform(.moveToTop, on: Self.rows(store)[2], store: store, dialogs: yes)
        #expect(order() == ["示例源 C", "示例源 A", "示例源 B"])  // l10n-ignore
        VodSourceManagerOperations.perform(.moveDown, on: Self.rows(store)[0], store: store, dialogs: yes)
        #expect(order() == ["示例源 A", "示例源 C", "示例源 B"])  // l10n-ignore
        VodSourceManagerOperations.perform(.moveUp, on: Self.rows(store)[2], store: store, dialogs: yes)
        #expect(order() == ["示例源 A", "示例源 B", "示例源 C"])  // l10n-ignore
        #expect(prefs.value.vodSources.map(\.name) == order(), "the order is the preferences' order")
    }

    @Test func deleteNeedsTheAnswerAndTheNameIsShownToTheDialog() throws {
        let (store, library, prefs) = try Self.store(sources: [a, b])
        defer { library.close(); store.itemStore.close(); _ = prefs }
        var asked: [String] = []
        let spy = VodSourceDialogAnswers(confirmDelete: { asked.append($0); return false }, rename: { _ in nil })
        VodSourceManagerOperations.perform(.delete, on: Self.rows(store)[1], store: store, dialogs: spy)
        #expect(asked == ["示例源 B"] && store.sources.count == 2, "cancelled: nothing is deleted")  // l10n-ignore
        VodSourceManagerOperations.perform(.delete, on: Self.rows(store)[1], store: store, dialogs: no)
        #expect(store.sources.count == 2)
        VodSourceManagerOperations.perform(.delete, on: Self.rows(store)[1], store: store, dialogs: yes)
        #expect(store.sources.map(\.name) == ["示例源 A"])  // l10n-ignore
    }

    @Test func renameTakesTheAnswerAndAnEmptyNameGoesBackToTheHost() throws {
        let (store, library, prefs) = try Self.store(sources: [a])
        defer { library.close(); store.itemStore.close(); _ = prefs }
        VodSourceManagerOperations.perform(.rename, on: Self.rows(store)[0], store: store, dialogs: yes)
        #expect(store.sources[0].name == "示例源 A 2")  // l10n-ignore
        VodSourceManagerOperations.perform(.rename, on: Self.rows(store)[0], store: store, dialogs: no)
        #expect(store.sources[0].name == "示例源 A 2", "cancel keeps the name")  // l10n-ignore
        let empty = VodSourceDialogAnswers(confirmDelete: { _ in false }, rename: { _ in "" })
        VodSourceManagerOperations.perform(.rename, on: Self.rows(store)[0], store: store, dialogs: empty)
        #expect(store.sources[0].name == "a.example.invalid", "an empty name is the site's address again (the hint of the add section says so)")
    }

    @Test func addingEmptiesTheFieldsAndAWrongOrRepeatedAddressStaysWithItsNote() throws {
        let (store, library, prefs) = try Self.store(sources: [])
        defer { library.close(); store.itemStore.close(); _ = prefs }
        var draft = VodSourceDraft(address: "https://d.example.invalid", name: "示例源 D")  // l10n-ignore
        VodSourceManagerOperations.add(&draft, store: store, testImmediately: false)
        #expect(draft == .empty && store.sources.map(\.name) == ["示例源 D"])  // l10n-ignore

        var repeated = VodSourceDraft(address: "https://d.example.invalid", name: "")
        VodSourceManagerOperations.add(&repeated, store: store, testImmediately: false)
        #expect(store.sources.count == 1 && repeated.address == "https://d.example.invalid")
        #expect(VodSourceManagerRules.addressNote(repeated) == FL("这个影视源已经添加过了"), "the store's refusal is shown under the fields")

        var wrong = VodSourceDraft(address: "not an address", name: "")
        VodSourceManagerOperations.add(&wrong, store: store, testImmediately: false)
        #expect(store.sources.count == 1 && wrong.addressVisited, "a wrong address adds nothing and is called wrong now")
    }

    @Test func theMenuOfARowIsInTwoGroupsWithDeleteAlone() {
        let row = VodSourceRow(id: UUID(), name: "示例源 A", host: "a.example.invalid", enabled: true, outcome: .none, canMoveUp: false, canMoveDown: true)  // l10n-ignore
        let groups = VodSourceMoreButton.sections(for: row) { _, _ in }
        #expect(groups.count == 2 && groups[0].count == 5 && groups[1].count == 1)
        #expect(groups[0].map(\.title) == [VodSourceAction.test, .rename, .moveUp, .moveDown, .moveToTop].map(\.title) && groups[1][0].title == VodSourceAction.delete.title)
        #expect(groups[0][2].isEnabled == false && groups[0][4].isEnabled == false && groups[0][3].isEnabled, "the top row cannot move up")
    }

    @Test func theDeleteAlertIsAWarningWhoseDefaultButtonIsCancelAndWhoseOtherButtonIsDestructive() {
        let built = VodSourceDialogs.deleteAlert(name: "示例源 A")  // l10n-ignore
        #expect(built.alert.alertStyle == .warning)
        #expect(built.alert.buttons.map(\.title) == [FL("取消"), FL("删除", context: "button")])
        #expect(built.alert.buttons[0] === built.cancel && built.cancel.keyEquivalent == "\r", "Return is the first button: cancel")
        #expect(built.delete.hasDestructiveAction && !built.cancel.hasDestructiveAction)
        #expect(!built.alert.showsSuppressionButton, "no \"do not ask again\"")
        #expect(VodSourceDialogs.isPlainEscape(keyCode: 53, flags: []), "Esc cancels as Return does")
        #expect(!VodSourceDialogs.isPlainEscape(keyCode: 53, flags: .command) && !VodSourceDialogs.isPlainEscape(keyCode: 36, flags: []))
    }

    @Test func theRenameAlertHoldsTheCurrentNameAndReturnsItTrimmed() {
        let built = VodSourceDialogs.renameAlert(current: "示例源 A")  // l10n-ignore
        #expect(built.field.stringValue == "示例源 A" && built.alert.buttons.map(\.title) == [FL("好"), FL("取消")])  // l10n-ignore
        #expect(built.alert.buttons[1].keyEquivalent == "\u{1b}", "Esc is the second button's")
        #expect(VodSourceDialogs.renamedName(from: "  新名字 \n") == "新名字")  // l10n-ignore
        #expect(VodSourceDialogs.renamedName(from: "   ") == "", "nothing left: the store resets it to the host")
    }

    @Test func theOffNoteStandsOnlyWhileTheSwitchIsOffAndTheSourcesStayEditable() {
        #expect(VodSourceManagerRules.showsOffNote(vodEnabled: false) && !VodSourceManagerRules.showsOffNote(vodEnabled: true))
        // The manager's own sections do not look at the switch: the rows carry no such input, and the menu is the same either way.
        let row = VodSourceRow(id: UUID(), name: "示例源 A", host: "a.example.invalid", enabled: true, outcome: .none, canMoveUp: true, canMoveDown: true)  // l10n-ignore
        let items = VodSourceManagerRules.menu(for: row)
        let allEnabled = items.allSatisfy { $0.isEnabled }
        #expect(allEnabled)
    }

    @Test func aFixtureNeverBuildsTheStore() throws {
        let (session, prefs, folder) = try makeSession(vodEnabled: false)
        defer { try? FileManager.default.removeItem(at: folder); _ = prefs }
        let fixture = VodSourceManagerFixture(sources: [a, b], states: [a.id: .finished(.reachable(latencyMs: 120)), b.id: .testing], vodEnabled: false)
        for view in [AnyView(VodSettingsPane(session: session, fixture: fixture)),
                     AnyView(VodSourceManagerSheet(session: session, focusAddress: false, fixture: fixture, heightOverride: 560, close: {}))] {
            let host = NSHostingView(rootView: view.frame(width: 520, height: 560))
            host.frame = NSRect(x: 0, y: 0, width: 520, height: 560)
            host.layoutSubtreeIfNeeded()
        }
        #expect(!session.hasVodLoaded, "a picture never creates the store, and so never starts a test")
        #expect(fixture.sources.count == 2)
    }
}
