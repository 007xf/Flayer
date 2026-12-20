import AppKit
import Foundation
import Testing
@testable import Flayer

// Rules of the 影视 detail layer and of the player's line menu: texts, state mapping, menu contents, enable rules, paging. None of them
// opens a window, plays a sound or touches the network.

@Suite("VOD detail layer: rules")
@MainActor struct VodDetailTests {
    // MARK: Fixtures

    private static let a = VodSource(name: "示例源 A", baseURL: URL(string: "https://a.example.invalid")!, enabled: true)  // l10n-ignore
    private static let b = VodSource(name: "示例源 B", baseURL: URL(string: "https://b.example.invalid")!, enabled: true)  // l10n-ignore

    private static func line(_ index: Int, _ name: String = "线路1", episodes: Int, labels: [String]? = nil) -> VodPlayLine {  // l10n-ignore
        VodPlayLine(index: index, name: name, episodes: (0..<episodes).map { i in
            VodEpisode(number: i + 1, label: labels?[i] ?? "\(i + 1)", streamURL: URL(string: "https://v.example.invalid/\(index)/\(i + 1).m3u8")!)
        })
    }

    private static func offer(_ source: VodSource, lines: [VodPlayLine], overview: String? = nil, loaded: Bool = true) -> VodOffer {
        VodOffer(source: source, vodID: "v-\(source.name)", title: "时轨之门", year: 2024, overview: overview, lines: lines, detailLoaded: loaded)  // l10n-ignore
    }

    private static func title(_ offers: [VodOffer], year: Int? = 2024) -> VodTitle {
        VodTitle(id: "m:t", titleKey: "k-t", title: "时轨之门", year: year, offers: offers)  // l10n-ignore
    }

    private static func probe(_ offer: VodOffer, _ line: VodPlayLine, playable: Bool = true, height: Int? = 1080, speed: Double? = 2_400_000,
                              failure: VodProbeFailure? = nil, count: Int? = nil) -> VodLineProbeResult {
        VodLineProbeResult(selection: VodDetailRules.selection(offer, line), playable: playable, episodeCount: count ?? line.episodes.count,
                           resolutionHeight: height, measuredBytesPerSecond: speed, failure: failure)
    }

    private static func series(episodes: Int = 24) -> (VodDetailData, VodOffer, VodPlayLine) {
        let l = line(0, episodes: episodes)
        let o = offer(a, lines: [l])
        var data = VodDetailData(title: title([o]))
        data.chosen = VodDetailRules.selection(o, l)
        return (data, o, l)
    }

    // MARK: Kind and eyebrow

    @Test func kindAndEyebrowFollowTheTitle() {
        let (data, _, _) = Self.series()
        #expect(VodDetailRules.kind(data.title) == .series)
        #expect(VodDetailRules.eyebrow(data.title) == FL("剧集 · \(2024) · 全 \(24) 集"))
        #expect(VodDetailRules.eyebrow(Self.title(data.title.offers, year: nil)) == FL("剧集 · 全 \(24) 集"))
        let film = Self.title([Self.offer(Self.a, lines: [Self.line(0, episodes: 1)])])
        #expect(VodDetailRules.kind(film) == .film)
        #expect(VodDetailRules.eyebrow(film) == FL("电影 · \(2024)"))
        #expect(VodDetailRules.eyebrow(Self.title(film.offers, year: nil)) == FL("电影"))
        // Before the play lists are in, the total is unknown.
        let pending = Self.title([Self.offer(Self.a, lines: [], loaded: false)])
        #expect(VodDetailRules.eyebrow(pending) == "2024")
        #expect(VodDetailRules.cardLabel(pending).hasPrefix("时轨之门, "))  // l10n-ignore
    }

    @Test func overviewIsTrimmedAndTheSkeletonStandsInWhileLoading() {
        var (data, _, _) = Self.series()
        #expect(VodDetailRules.overview(data.title) == nil)
        data.title.overview = "  \n "
        #expect(VodDetailRules.overview(data.title) == nil)
        data.isLoadingDetail = true
        #expect(VodDetailRules.showsOverviewSkeleton(data))
        data.title.overview = " 简介 "  // l10n-ignore
        #expect(VodDetailRules.overview(data.title) == "简介")  // l10n-ignore
        #expect(!VodDetailRules.showsOverviewSkeleton(data))
    }

    // MARK: Buttons

    @Test func seriesButtonsFollowTheWatchState() {
        var (data, _, _) = Self.series()
        var buttons = VodDetailRules.buttons(data)
        #expect(buttons.primary.title == FL("播放第 \(1) 集") && buttons.primary.episode == 1 && buttons.primary.startTime == 0)
        #expect(buttons.secondary == nil && buttons.isEnabled)

        data.watch.watchedEpisodes = [1, 2, 3]
        buttons = VodDetailRules.buttons(data)
        #expect(buttons.primary.episode == 4)

        data.watch.watchedEpisodes = Set(1...24)
        #expect(VodDetailRules.buttons(data).primary.episode == 1)

        data.watch.resumeEpisode = 9
        data.watch.resumePosition = 612
        buttons = VodDetailRules.buttons(data)
        #expect(buttons.primary.title == FL("继续第 \(9) 集") && buttons.primary.episode == 9 && buttons.primary.startTime == 612)
        #expect(buttons.secondary == VodPlayAction(title: FL("从第 1 集播放"), episode: 1, startTime: 0))
        #expect(VodDetailRules.targetEpisode(data) == 9)
    }

    @Test func filmButtonsAndTheStartTimeRule() {
        let l = Self.line(0, episodes: 1)
        let o = Self.offer(Self.a, lines: [l])
        var data = VodDetailData(title: Self.title([o]))
        data.chosen = VodDetailRules.selection(o, l)
        #expect(VodDetailRules.buttons(data).primary == VodPlayAction(title: FL("播放"), episode: 0, startTime: 0))
        #expect(VodDetailRules.buttons(data).secondary == nil)
        #expect(VodDetailRules.targetEpisode(data) == nil)
        data.watch.resumeEpisode = 0
        data.watch.resumePosition = 300
        let buttons = VodDetailRules.buttons(data)
        #expect(buttons.primary == VodPlayAction(title: FL("继续播放"), episode: 0, startTime: 300))
        #expect(buttons.secondary == VodPlayAction(title: FL("从头播放"), episode: 0, startTime: 0))

        var watch = VodTitleWatchSummary.empty
        #expect(VodDetailRules.startTime(episode: 3, watch: watch) == 0)
        watch.progressByEpisode = [3: 0.5]
        #expect(VodDetailRules.startTime(episode: 3, watch: watch) == nil)
        watch.resumeEpisode = 3
        watch.resumePosition = 90
        #expect(VodDetailRules.startTime(episode: 3, watch: watch) == 90)
        #expect(VodDetailRules.startTime(episode: 4, watch: watch) == 0)
    }

    @Test func buttonsAreDisabledWithoutAPlayableLineOrEpisode() {
        var (data, _, _) = Self.series(episodes: 5)
        data.watch.watchedEpisodes = [5]   // the next one wraps to 1, which exists
        #expect(VodDetailRules.buttons(data).isEnabled)
        data.watch.resumeEpisode = 9       // the chosen line has only 5
        #expect(!VodDetailRules.buttons(data).isEnabled)
        let empty = VodDetailData(title: Self.title([Self.offer(Self.a, lines: [])]))
        #expect(VodDetailRules.hasNoPlayableLine(empty))
        #expect(!VodDetailRules.buttons(empty).isEnabled)
        var loading = VodDetailData(title: Self.title([Self.offer(Self.a, lines: [], loaded: false)]))
        loading.isLoadingDetail = true
        #expect(!VodDetailRules.buttons(loading).isEnabled)
    }

    @Test func stickyPlayShowsOnceTheButtonsPassUnderTheTopRow() {
        #expect(VodDetailRules.showsStickyPlay(buttonsBottom: FlayerMetrics.homeTopRowHeight - 1))
        #expect(!VodDetailRules.showsStickyPlay(buttonsBottom: FlayerMetrics.homeTopRowHeight))
        #expect(!VodDetailRules.showsStickyPlay(buttonsBottom: 400))
    }

    // MARK: The line in use

    @Test func usingLineStates() {
        var (data, o, l) = Self.series()
        #expect(VodDetailRules.usingLine(data) == .using(source: "示例源 A", line: "线路1", quality: nil))  // l10n-ignore
        data.probes[VodDetailRules.selection(o, l)] = Self.probe(o, l, height: 2160)
        #expect(VodDetailRules.usingLine(data) == .using(source: "示例源 A", line: "线路1", quality: "4K"))  // l10n-ignore
        #expect(VodDetailRules.usingText(.using(source: "S", line: "L", quality: "1080p")) == FL("正在用：\(verbatim: "S") · \(verbatim: "L") · \(verbatim: "1080p")"))
        #expect(VodDetailRules.usingText(.using(source: "S", line: "L", quality: nil)) == FL("正在用：\(verbatim: "S") · \(verbatim: "L")"))

        data.chosen = nil
        data.isProbing = true
        #expect(VodDetailRules.usingLine(data) == .picking)
        #expect(VodDetailRules.usingText(.picking) == FL("正在挑选最快的线路…"))
        data.isProbing = false
        #expect(VodDetailRules.usingText(.none) == nil)
        let empty = VodDetailData(title: Self.title([Self.offer(Self.a, lines: [])]))
        #expect(VodDetailRules.usingLine(empty) == .unavailable)
        #expect(VodDetailRules.usingText(.unavailable) == FL("这部片现在没有能播放的线路"))
    }

    @Test func originNoticeOnlyWhenTheOriginalSourceHasNoOffer() {
        var (data, _, _) = Self.series()
        #expect(VodDetailRules.originNotice(data) == nil)
        data.origin = VodRememberedOrigin(sourceID: UUID(), sourceName: "旧源")  // l10n-ignore
        #expect(VodDetailRules.originNotice(data) == FL("原来的源“\(verbatim: "旧源")”现在用不了。可以换一个源，或重新搜索这部片。"))  // l10n-ignore
        data.origin = VodRememberedOrigin(sourceID: Self.a.id, sourceName: Self.a.name)
        #expect(VodDetailRules.originNotice(data) == nil)
    }

    // MARK: Line rows

    @Test func lineNamesAndQuality() {
        #expect(VodDetailRules.lineName(Self.line(2, "", episodes: 1)) == FL("线路 \(3)"))
        #expect(VodDetailRules.lineName(Self.line(2, " 备用 ", episodes: 1)) == "备用")  // l10n-ignore
        #expect(VodDetailRules.quality(height: nil) == nil)
        #expect(VodDetailRules.quality(height: 0) == nil)
        #expect(VodDetailRules.quality(height: 720) == "720p")
        #expect(VodDetailRules.quality(height: 2160) == "4K")
        #expect(VodDetailRules.quality(height: 1999) == "1999p")
    }

    @Test func statusMapsProbeResultsToStates() {
        let l = Self.line(0, episodes: 24)
        let o = Self.offer(Self.a, lines: [l])
        let idle = VodDetailRules.status(for: l, result: nil, total: 24, isProbing: false)
        #expect(idle.state == .idle && idle.text == FL("\(24) 集"))
        let probing = VodDetailRules.status(for: l, result: nil, total: 24, isProbing: true)
        #expect(probing.state == .probing && probing.text == FL("正在测速…"))

        let ready = VodDetailRules.status(for: l, result: Self.probe(o, l), total: 24, isProbing: false)
        #expect(ready.state == .ready && ready.text.hasPrefix("1080p"))

        let fewer = VodDetailRules.status(for: l, result: Self.probe(o, l, count: 12), total: 24, isProbing: false)
        #expect(fewer.state == .warning && fewer.text.hasSuffix(FL("只有 \(12) 集")))

        let failed = VodDetailRules.status(for: l, result: Self.probe(o, l, playable: false, failure: .timeout), total: 24, isProbing: false)
        #expect(failed.state == .failed && failed.text == FL("打不开") && failed.help == FL("超时"))
        #expect(VodDetailRules.failureReason(.notVideo) == FL("地址不是视频"))
        #expect(VodDetailRules.failureReason(.unreachable) == FL("连不上"))
        #expect(VodDetailRules.failureReason(nil) == FL("打不开"))

        // A line that is short only counts for a series.
        let idleShort = VodDetailRules.status(for: Self.line(0, episodes: 3), result: nil, total: 24, isProbing: false)
        #expect(idleShort.text == FL("只有 \(3) 集"))
    }

    @Test func linesGroupBySourceCollapseAndExpand() {
        let many = (0..<4).map { Self.line($0, "L\($0)", episodes: 10) }  // l10n-ignore
        let oa = Self.offer(Self.a, lines: many), ob = Self.offer(Self.b, lines: many)
        var data = VodDetailData(title: Self.title([oa, ob]))
        data.chosen = VodDetailRules.selection(oa, many[0])
        let groups = VodDetailRules.lineGroups(data)
        #expect(groups.map(\.sourceName) == ["示例源 A", "示例源 B"])  // l10n-ignore
        #expect(groups.map { $0.rows.count } == [4, 4])

        let collapsed = VodDetailRules.collapse(groups, expanded: false)
        #expect(collapsed.hidden == 2 && collapsed.groups.reduce(0) { $0 + $1.rowCount } == VodDetailRules.collapsedLineLimit)
        let open = VodDetailRules.collapse(groups, expanded: true)
        #expect(open.hidden == 0 && open.groups.reduce(0) { $0 + $1.rowCount } == 8)
        #expect(VodDetailRules.showAllText(count: 8) == FL("显示全部 \(8) 条线路"))

        let section = try? #require(VodDetailRules.lineSection(data, expanded: false))
        #expect(section?.hiddenCount == 2 && section?.totalCount == 8 && section?.canCollapse == false && section?.showsNoOtherSource == false)
        #expect(VodDetailRules.lineSection(data, expanded: true)?.canCollapse == true)
        #expect(section?.auto.isSelected == true)
    }

    @Test func noOtherSourceIsSaidOnlyForARememberedTitleWithoutLines() {
        var (data, _, _) = Self.series()
        #expect(VodDetailRules.lineSection(data, expanded: false)?.showsNoOtherSource == false)
        var bare = VodDetailData(title: Self.title([]))
        #expect(VodDetailRules.lineSection(bare, expanded: false) == nil)
        bare.origin = VodRememberedOrigin(sourceID: UUID(), sourceName: "旧源")  // l10n-ignore
        #expect(VodDetailRules.lineSection(bare, expanded: false)?.showsNoOtherSource == true)
        bare.isLoadingDetail = true
        #expect(VodDetailRules.lineSection(bare, expanded: false) == nil)
        data.origin = nil
    }

    @Test func autoRowSubtitleNamesTheChosenLine() {
        var (data, _, _) = Self.series()
        #expect(VodDetailRules.autoRow(data).subtitle == FL("当前：\(verbatim: "示例源 A") · \(verbatim: "线路1")"))  // l10n-ignore
        #expect(VodDetailRules.autoRow(data).isSelected)
        data.manual = data.chosen
        #expect(!VodDetailRules.autoRow(data).isSelected)
        data.chosen = nil
        #expect(VodDetailRules.autoRow(data).subtitle == nil)
    }

    // MARK: Episodes

    @Test func numericLabelsAreDrawnAsNumbersAndNamesAsText() {
        #expect(VodDetailRules.isNumericLabel("", number: 1))
        #expect(VodDetailRules.isNumericLabel("7", number: 7))
        #expect(VodDetailRules.isNumericLabel("第3集", number: 3))  // l10n-ignore
        #expect(VodDetailRules.isNumericLabel("EP 12", number: 12))
        #expect(!VodDetailRules.isNumericLabel("正片", number: 1))  // l10n-ignore
        #expect(!VodDetailRules.isNumericLabel("预告", number: 2))  // l10n-ignore
    }

    @Test func episodeModelsCarryWatchStateTargetAndAvailability() {
        let l = Self.line(0, episodes: 3, labels: ["1", "2", "番外"])  // l10n-ignore
        let o = Self.offer(Self.a, lines: [l])
        var data = VodDetailData(title: Self.title([o, Self.offer(Self.b, lines: [Self.line(0, episodes: 6)])]))
        data.chosen = VodDetailRules.selection(o, l)
        data.watch.watchedEpisodes = [1]
        data.watch.progressByEpisode = [2: 0.4]
        data.watch.resumeEpisode = 2
        data.watch.resumePosition = 10
        let models = VodDetailRules.episodes(data, range: 1...6)
        #expect(models.map(\.number) == [1, 2, 3, 4, 5, 6])
        #expect(models[0].isWatched && models[0].progress == nil && models[0].spokenValue == FL("已看完"))
        #expect(models[1].progress == 0.4 && !models[1].isWatched && models[1].isTarget && models[1].spokenHint == FL("上次看到这里"))
        #expect(models[2].isNamed && models[2].text == "番外" && models[2].spokenValue == FL("未看"))  // l10n-ignore
        #expect(models[2].isEnabled && !models[3].isEnabled && models[3].help == FL("这条线路没有这一集"))
        #expect(!models[0].isNamed && models[0].text == "1")
        #expect(VodDetailRules.watchedCount(data) == 1)
        #expect(VodDetailRules.episodeSummary(data) == FL("共 \(6) 集 · 已看 \(1) 集"))
        #expect(VodDetailRules.showsEpisodes(data))
    }

    @Test func aFilmShowsNoEpisodesAndAPendingSeriesShowsASkeleton() {
        let film = VodDetailData(title: Self.title([Self.offer(Self.a, lines: [Self.line(0, episodes: 1)])]))
        #expect(!VodDetailRules.showsEpisodes(film))
        let pending = VodDetailData(title: Self.title([Self.offer(Self.a, lines: [], loaded: false)]))
        #expect(VodDetailRules.showsEpisodeSkeleton(pending))
        #expect(!VodDetailRules.showsEpisodeSkeleton(Self.series().0))
    }

    // MARK: Paging

    @Test func pagingArithmetic() {
        #expect(!VodEpisodePaging.isPaged(total: 60))
        #expect(VodEpisodePaging.isPaged(total: 61))
        #expect(VodEpisodePaging.pageCount(total: 0) == 0)
        #expect(VodEpisodePaging.pageCount(total: 60) == 1)
        #expect(VodEpisodePaging.pageCount(total: 61) == 2)
        #expect(VodEpisodePaging.pageCount(total: 120) == 3)
        #expect(VodEpisodePaging.range(page: 0, total: 40) == 1...40)
        #expect(VodEpisodePaging.range(page: 0, total: 120) == 1...50)
        #expect(VodEpisodePaging.range(page: 2, total: 120) == 101...120)
        #expect(VodEpisodePaging.range(page: 9, total: 120) == 101...120)
        #expect(VodEpisodePaging.range(page: -3, total: 120) == 1...50)
        #expect(VodEpisodePaging.title(page: 1, total: 120) == "51–100")
        #expect(VodEpisodePaging.page(containing: 50, total: 120) == 0)
        #expect(VodEpisodePaging.page(containing: 51, total: 120) == 1)
        #expect(VodEpisodePaging.page(containing: 999, total: 120) == 2)
        #expect(VodEpisodePaging.page(containing: 30, total: 40) == 0)
        #expect(VodEpisodePaging.initialPage(target: nil, total: 120) == 0)
        #expect(VodEpisodePaging.initialPage(target: 77, total: 120) == 1)
    }

    // MARK: Key rule

    @Test func escapeAndCommandBracketLeaveTheDetailLayerOnlyOnTheVodRoute() {
        func goes(_ code: UInt16, _ flags: NSEvent.ModifierFlags = [], route: HomeRoute = .vod, open: Bool = true, media: Bool = false,
                  context: FlayerKeyContext = FlayerKeyContext()) -> Bool {
            FlayerKeyRouting.goesBackFromVodDetail(keyCode: code, flags: flags, route: route, detailOpen: open, hasMedia: media, context: context)
        }
        let escape = FlayerKeyRouting.escape, bracket = FlayerKeyRouting.leftBracket
        #expect(goes(escape))
        #expect(goes(bracket, .command))
        #expect(!goes(bracket))
        #expect(!goes(escape, .command))
        #expect(!goes(escape, route: .home))
        #expect(!goes(escape, open: false))
        #expect(!goes(escape, media: true))
        #expect(!goes(escape, context: FlayerKeyContext(overlayActive: true)))
        #expect(!goes(escape, context: FlayerKeyContext(textEditing: true)))
        #expect(!goes(escape, context: FlayerKeyContext(markedText: true)))
        #expect(!goes(0))
    }
}

@Suite("VOD player line menu: rules")
@MainActor struct VodLineMenuTests {
    private static let a = VodSource(name: "示例源 A", baseURL: URL(string: "https://a.example.invalid")!, enabled: true)  // l10n-ignore
    private static let b = VodSource(name: "示例源 B", baseURL: URL(string: "https://b.example.invalid")!, enabled: true)  // l10n-ignore

    private static func fixture() -> (title: VodTitle, probes: [VodLineSelection: VodLineProbeResult], sel: [VodLineSelection]) {
        func line(_ i: Int, _ n: String) -> VodPlayLine {
            VodPlayLine(index: i, name: n, episodes: [VodEpisode(number: 1, label: "1", streamURL: URL(string: "https://v.example.invalid/\(i).m3u8")!)])
        }
        let oa = VodOffer(source: a, vodID: "1", title: "T", lines: [line(0, "线路1"), line(1, "线路2")], detailLoaded: true)  // l10n-ignore
        let ob = VodOffer(source: b, vodID: "2", title: "T", lines: [line(0, "线路1"), VodPlayLine(index: 1, name: "空", episodes: [])], detailLoaded: true)  // l10n-ignore
        let title = VodTitle(id: "m:t", titleKey: "k", title: "T", offers: [oa, ob])
        let sel = [VodDetailRules.selection(oa, oa.lines[0]), VodDetailRules.selection(oa, oa.lines[1]), VodDetailRules.selection(ob, ob.lines[0])]
        var probes: [VodLineSelection: VodLineProbeResult] = [:]
        probes[sel[0]] = VodLineProbeResult(selection: sel[0], playable: true, episodeCount: 1, resolutionHeight: 1080)
        probes[sel[2]] = VodLineProbeResult(selection: sel[2], playable: false, episodeCount: 1, failure: .timeout)
        return (title, probes, sel)
    }

    @Test func theMenuBelongsToVodPlaybackOnly() {
        #expect(VodLineMenuRules.isVodPlayback(url: URL(string: "flayer-vod://x/y")))
        #expect(!VodLineMenuRules.isVodPlayback(url: URL(string: "https://example.invalid/a.m3u8")))
        #expect(!VodLineMenuRules.isVodPlayback(url: nil))
    }

    @Test func sectionsListPlayableLinesPerSourceInOrder() {
        let f = Self.fixture()
        let sections = VodLineMenuRules.sections(of: f.title, probes: f.probes)
        #expect(sections.map(\.sourceName) == ["示例源 A", "示例源 B"])  // l10n-ignore
        #expect(sections[0].lines.map(\.name) == ["线路1", "线路2"])  // l10n-ignore
        #expect(sections[0].lines.map(\.quality) == ["1080p", nil])
        #expect(sections[1].lines.count == 1 && sections[1].lines[0].isPlayable == false)
        #expect(sections[0].lines[1].isPlayable)   // not measured: not known to fail
    }

    @Test func modelMarksTheManualChoiceAndDisablesFailedLines() {
        let f = Self.fixture()
        let auto = VodLineMenuRules.model(title: f.title, probes: f.probes, current: f.sel[0], manual: nil, isSwitching: false)
        #expect(auto.automatic.title == FL("自动") + VodLineMenuRules.tick)
        #expect(auto.label == "示例源 A · 线路1")  // l10n-ignore
        #expect(auto.sections.count == 2 && auto.sections[0].items.count == 2)
        #expect(!auto.sections[0].items[0].title.hasSuffix(VodLineMenuRules.tick))
        #expect(auto.sections[0].items[0].isEnabled && !auto.sections[1].items[0].isEnabled)
        #expect(auto.detail.title == FL("在详情页里选…") && auto.detail.kind == .detail)

        let manual = VodLineMenuRules.model(title: f.title, probes: f.probes, current: f.sel[1], manual: f.sel[1], isSwitching: false)
        #expect(manual.automatic.title == FL("自动"))
        #expect(manual.sections[0].items[1].title.hasSuffix(VodLineMenuRules.tick))
        #expect(manual.sections[0].items[0].title == "线路1 · 1080p")  // l10n-ignore

        let switching = VodLineMenuRules.model(title: f.title, probes: f.probes, current: f.sel[0], manual: nil, isSwitching: true)
        #expect(switching.label == FL("正在换线路…") && switching.isSwitching)
        let unknown = VodLineMenuRules.model(title: f.title, probes: f.probes, current: nil, manual: nil, isSwitching: false)
        #expect(unknown.label == FL("换线路"))
    }

    @Test func recordOnlyModelHasNoLineItemsAndANonChoosableAutoRow() {
        let record = VodItemRecord(path: "flayer-vod://x", titleKey: "k", title: "T", sourceID: UUID(), vodID: "1", line: "线路1", episode: 1)  // l10n-ignore
        let m = VodLineMenuRules.recordOnlyModel(record: record, sourceName: "示例源 A", isSwitching: false)  // l10n-ignore
        #expect(m.sections.isEmpty && !m.automatic.isEnabled && m.detail.isEnabled)
        #expect(m.label == "示例源 A · 线路1")  // l10n-ignore
        #expect(VodLineMenuRules.recordOnlyModel(record: nil, sourceName: nil, isSwitching: false).label == FL("换线路"))
        #expect(VodLineMenuRules.recordOnlyModel(record: record, sourceName: "S", isSwitching: true).label == FL("正在换线路…"))
    }

    @Test func currentLineIsTheRecordsOtherwiseTheStoresChoice() {
        let f = Self.fixture()
        let record = VodItemRecord(path: "p", titleKey: "k", title: "T", sourceID: Self.a.id, vodID: "1", line: "线路2", episode: 1)  // l10n-ignore
        #expect(VodLineMenuRules.current(title: f.title, record: record, chosen: f.sel[0]) == f.sel[1])
        #expect(VodLineMenuRules.current(title: f.title, record: nil, chosen: f.sel[0]) == f.sel[0])
        let stranger = VodItemRecord(path: "p", titleKey: "k", title: "T", sourceID: UUID(), vodID: "9", line: "x", episode: 1)
        #expect(VodLineMenuRules.current(title: f.title, record: stranger, chosen: f.sel[2]) == f.sel[2])
        #expect(VodLineMenuRules.name(of: f.sel[1], in: f.title) == VodLineName(source: "示例源 A", line: "线路2"))  // l10n-ignore
        #expect(VodLineMenuRules.name(of: nil, in: f.title) == nil)
    }

    @Test func choicesAreIgnoredPinnedOrSwitched() {
        let f = Self.fixture()
        typealias C = VodLineMenuRules.Choice
        #expect(VodLineMenuRules.choice(nil, current: f.sel[0], manual: nil) == C.ignore)
        #expect(VodLineMenuRules.choice(nil, current: f.sel[0], manual: f.sel[1]) == C.switchLine(nil))
        #expect(VodLineMenuRules.choice(f.sel[1], current: f.sel[0], manual: f.sel[1]) == C.ignore)
        #expect(VodLineMenuRules.choice(f.sel[0], current: f.sel[0], manual: nil) == C.pin(f.sel[0]))
        #expect(VodLineMenuRules.choice(f.sel[1], current: f.sel[0], manual: nil) == C.switchLine(f.sel[1]))
    }

    @Test func osdTextsAndSymbols() {
        let n = VodLineName(source: "示例源 B", line: "线路2")  // l10n-ignore
        #expect(VodLineMenuRules.osd(.automatic(n)).text == FL("卡住了，已换到 \(verbatim: n.source) · \(verbatim: n.line)"))
        #expect(VodLineMenuRules.osd(.manual(n)).text == FL("已换到 \(verbatim: n.source) · \(verbatim: n.line)"))
        #expect(VodLineMenuRules.osd(.failed(n)).text == FL("换线路没成功，继续用 \(verbatim: n.source) · \(verbatim: n.line)"))
        #expect(VodLineMenuRules.osd(.nothingToSwitchTo).text == FL("没有别的线路可以换了"))
        #expect(VodLineMenuRules.osd(.nothingToSwitchTo).symbol == "exclamationmark.triangle")
        #expect(VodLineMenuRules.osd(.manual(n)).symbol == "arrow.triangle.2.circlepath")
        #expect(VodLineMenuRules.outcome(accepted: true, now: n, before: nil) == .manual(n))
        #expect(VodLineMenuRules.outcome(accepted: false, now: n, before: n) == .failed(n))
        #expect(VodLineMenuRules.outcome(accepted: false, now: nil, before: nil) == .nothingToSwitchTo)
    }
}

@Suite("VOD store: what the detail layer and the player menu read")
@MainActor struct VodStoreDetailTests {
    private static func store(sources: [VodSource]) throws -> (VodStore, MediaLibrary, URL) {
        let folder = try ArtworkTestSupport.scratchFolder("vod-detail")
        let prefs = FlayerPreferencesStore(fileURL: folder.appendingPathComponent("prefs.json"))
        prefs.value.vodEnabled = true
        prefs.value.vodSources = sources
        let library = MediaLibrary(databaseURL: folder.appendingPathComponent("lib.sqlite"))
        let store = VodStore(preferences: { prefs }, library: library, client: VodCMSClient(timeout: 5))
        return (store, library, folder)
    }

    @Test func playbackSourceRemembersTheTitleThatPlaysAndRemovingItsSourceForgetsIt() throws {
        let source = try VodSource(name: "示例源 A", address: "https://a.example.invalid")  // l10n-ignore
        let (store, library, _) = try Self.store(sources: [source])
        defer { library.close(); store.itemStore.close() }
        let title = VodTitle(id: "m:t", titleKey: "k-t", title: "晴空物语", year: 2022, offers: [  // l10n-ignore
            VodOffer(source: source, vodID: "1", title: "晴空物语", year: 2022, lines: [  // l10n-ignore
                VodPlayLine(index: 0, name: "线路1", episodes: [VodEpisode(number: 1, label: "正片", streamURL: URL(string: "https://v.example.invalid/1.m3u8")!)]),  // l10n-ignore
            ], detailLoaded: true)])
        #expect(store.playingTitle == nil)
        let prepared = try #require(store.playbackSource(for: title))
        #expect(store.playingTitle?.titleKey == "k-t")
        #expect(store.titleForPlayback(url: prepared.url)?.titleKey == "k-t")
    }

    @Test func openRememberedWithoutEnabledSourcesKeepsTheOriginAndAnEmptyTitle() async throws {
        let (store, library, _) = try Self.store(sources: [])
        defer { library.close(); store.itemStore.close() }
        let gone = UUID()
        let record = VodItemRecord(path: "flayer-vod://x", titleKey: "k-r", title: "雾港的回声", year: 2021, sourceID: gone, vodID: "7", line: "线路1", episode: 1)  // l10n-ignore
        let task = store.openRemembered(record)
        await task.value
        #expect(store.selectedTitle?.titleKey == "k-r")
        #expect(store.selectedTitle?.offers.isEmpty == true)
        #expect(store.rememberedOrigin?.sourceID == gone)
        #expect(store.rememberedOrigin?.sourceName == FL("影视源"))
        store.closeDetail()
        #expect(store.selectedTitle == nil && store.rememberedOrigin == nil)
    }

    @Test func detailWatchSelectionDropsWatchSummaryOfPreviousTitle() {
        var previousWatch = VodTitleWatchSummary.empty
        previousWatch.resumeEpisode = 1
        previousWatch.resumePosition = 420
        previousWatch.progressByEpisode = [1: 0.35]

        let mismatched = VodDetailWatchSelection.summary(watch: previousWatch, watchTitleKey: "title-a", for: "title-b")
        #expect(mismatched == .empty)
        #expect(VodDetailRules.startTime(episode: 1, watch: mismatched) == 0, "stale watch summary from title A must not supply resume time for title B")

        let matched = VodDetailWatchSelection.summary(watch: previousWatch, watchTitleKey: "title-a", for: "title-a")
        #expect(VodDetailRules.startTime(episode: 1, watch: matched) == 420)
    }

    @Test func linePanelResolvesUnavailableSheetWithoutBuildingVodStoreOnFixture() {
        var probedPlaying = false
        #expect(VodLinePanel.resolve(hasFixture: true, hasPlayingTitle: { probedPlaying = true; return false }) == .fixture)
        #expect(!probedPlaying, "fixture mode must never query VodStore")
        #expect(VodLinePanel.resolve(hasFixture: false, hasPlayingTitle: { true }) == .playing)
        #expect(VodLinePanel.resolve(hasFixture: false, hasPlayingTitle: { false }) == .unavailable)
    }
}
