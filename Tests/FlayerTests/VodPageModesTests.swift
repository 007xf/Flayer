import AppKit
import Foundation
import SwiftUI
import Testing
@testable import Flayer

@Suite("VOD 0.7: page gates, switching, progress and fixtures")
@MainActor struct VodPageModesTests {
    enum Gate: CaseIterable, Sendable {
        case master, browse, charts, follow, creators, streaming, variants, upcoming, importSources, cinema
    }

    private static func entry(_ gate: Gate, _ p: FlayerPreferences) -> Bool {
        let a = VodPageAvailability(p)
        let modes = VodPageRules.modes(a)
        var d = VodPageData(enabledSourceCount: 2, availability: a)
        switch gate {
        case .master: return VodAvailability.page(.vod, vodEnabled: p.vodEnabled) == .vod
        case .browse: return modes.contains(.browse)
        case .follow: return modes.contains(.follow)
        case .creators: return modes.contains(.creators)
        case .charts: return VodPageRules.content(d) == .charts
        case .streaming:
            d.phase = .searching
            d.answeredSourceCount = 1
            return VodPageRules.summaryText(mode: .search, data: d) == VodPageRules.streamingSummaryText(answered: 1, total: 2)
        case .variants:
            d.results = [Self.title]
            d.phase = .loaded
            d.hasVariantMatches = true
            d.variantTitleIDs = [Self.title.id]
            return VodPageRules.showsVariantNotice(d)
        case .upcoming:
            d.phase = .loaded
            return VodPageRules.showsUpcomingAction(d)
        case .importSources:
            d.enabledSourceCount = 0
            return VodPageRules.offersImport(d)
        case .cinema:
            d.cinemaTitleKeys = []
            return VodPageRules.showsCinemaAction(d)
        }
    }

    private static var title: VodTitle {
        VodTitle(id: "a", titleKey: "a", title: "时轨之门", year: 2024, offers: []) // l10n-ignore
    }

    @Test(arguments: Gate.allCases)
    func theMasterAndEachSwitchRemoveTheEntry(gate: Gate) {
        var p = FlayerPreferences()
        p.vodEnabled = true
        let pairs: [(Gate, VodFeature)] = [(.browse, .categoryBrowse), (.follow, .seriesSubscriptions),
                                          (.creators, .creatorSubscriptions), (.charts, .homeRankings),
                                          (.streaming, .streamSearch), (.variants, .variantSearch),
                                          (.upcoming, .upcomingSubscriptions), (.importSources, .sourceImport)]
        for (_, feature) in pairs { p.setVodOptIn(feature, to: true) }
        p.setLocalFeature(.cinema, to: true)
        let allEnabled = VodPageAvailability(p)
        #expect(Self.entry(gate, p))
        var off = p
        off.vodEnabled = false
        #expect(!Self.entry(gate, off))
        switch gate {
        case .master: p.vodEnabled = false
        case .cinema: p.setLocalFeature(.cinema, to: false)
        default:
            for (item, feature) in pairs where item == gate { p.setVodOptIn(feature, to: false) }
        }
        #expect(!Self.entry(gate, p))
        if gate == .follow { #expect(!Self.entry(.upcoming, p)) }
        if gate == .master || gate == .browse || gate == .cinema {
            let titles: Set<String> = [Self.title.titleKey]
            // The same context-menu input used by the grid, including stale keys after a switch is turned off.
            let available = VodBrowseData(availability: allEnabled, cinemaTitleKeys: titles)
            #expect(VodBrowseRules.cinemaMenuKeys(available) == titles)
            let disabled = VodBrowseData(availability: .init(p), cinemaTitleKeys: titles)
            #expect(VodBrowseRules.cinemaMenuKeys(disabled) == nil)
        }
    }

    @Test func aMissingMembershipSnapshotHidesBothKindsOfCinemaItem() {
        var d = VodPageData(enabledSourceCount: 1, phase: .loaded, results: [Self.title])
        d.availability.cinema = true
        for mode in [VodPageMode.search, .browse] {
            d.mode = mode
            d.cinemaTitleKeys = nil
            #expect(!VodPageRules.showsCinemaAction(d))
            d.cinemaTitleKeys = []
            #expect(VodPageRules.showsCinemaAction(d))
            d.cinemaTitleKeys = [Self.title.titleKey]
            #expect(VodPageRules.showsCinemaAction(d))
        }
        var a = VodPageAvailability()
        a.browse = true
        a.cinema = true
        var browse = VodBrowseData(availability: a)
        #expect(VodBrowseRules.cinemaMenuKeys(browse) == nil)
        browse.cinemaTitleKeys = []
        #expect(VodBrowseRules.cinemaMenuKeys(browse) == Set<String>())
        browse.cinemaTitleKeys = [Self.title.titleKey]
        #expect(VodBrowseRules.cinemaMenuKeys(browse) == Set([Self.title.titleKey]))
    }

    @Test func summaryUsesOnlyTheSelectedModeAndLoadedCounts() {
        FlayerL10n.$override.withValue(.zhHans) {
            var d = VodPageData(enabledSourceCount: 3)
            func summary(_ mode: VodPageMode) -> String? { VodPageRules.summaryText(mode: mode, data: d) }
            #expect(summary(.creators) == nil && summary(.browse) == nil && summary(.follow) == nil)
            d.modeCounts = .browse(total: 5)
            #expect(summary(.browse) == "共 5 部" && summary(.creators) == nil) // l10n-ignore
            d.modeCounts = .follow(series: 0, updated: 0)
            #expect(summary(.follow) == nil)
            d.modeCounts = .follow(series: 1, updated: 1)
            #expect(summary(.follow) == "1 部在追更 · 1 部有更新") // l10n-ignore
            d.modeCounts = .follow(series: 3, updated: 2)
            #expect(summary(.follow) == "3 部在追更 · 2 部有更新") // l10n-ignore
            d.modeCounts = .creators(people: 0, feeds: 0)
            #expect(summary(.creators) == nil)
            d.modeCounts = .creators(people: 1, feeds: 1)
            #expect(summary(.creators) == "1 位创作者 · 1 个订阅链接") // l10n-ignore
            d.modeCounts = .creators(people: 4, feeds: 0)
            #expect(summary(.creators) == "4 位创作者 · 0 个订阅链接") // l10n-ignore
        }
    }

    @Test func creatorCountSignalsAreSessionScoped() {
        let session = NSObject()
        let name = Notification.Name("Flayer.VodCreators.SummaryChanged")
        let event = Notification(name: name, object: session, userInfo: ["creators": 1, "feeds": 3])
        #expect(VodPageRules.creatorCounts(event, owner: session) == .creators(people: 1, feeds: 3))
        #expect(VodPageRules.creatorCounts(event, owner: NSObject()) == nil)
        let invalid = Notification(name: name, object: session, userInfo: ["creators": -1, "feeds": 0])
        #expect(VodPageRules.creatorCounts(invalid, owner: session) == nil)
    }

    @Test func streamUsesBatchCountsWithLegacyAndSlowFallbacks() {
        FlayerL10n.$override.withValue(.zhHans) {
            var d = VodPageData(enabledSourceCount: 5, phase: .searching, queriedSourceCount: 5)
            d.availability.streaming = true
            #expect(VodPageRules.summaryText(mode: .search, data: d) == VodPageRules.summaryText(.searching(sourceCount: 5)))
            d.answeredSourceCount = 3
            d.searchingSourceCount = 2
            #expect(VodPageRules.summaryText(mode: .search, data: d) == "已收到 3 / 5 个源的结果") // l10n-ignore
            #expect(VodPageRules.streamingSummaryText(answered: 0, total: 1) == "已收到 0 / 1 个源的结果") // l10n-ignore
            d.answeredSourceCount = 1
            d.searchingSourceCount = 1
            #expect(VodPageRules.summaryText(mode: .search, data: d) == "已收到 1 / 2 个源的结果") // l10n-ignore
            d.wait = .slow
            #expect(VodPageRules.summaryText(mode: .search, data: d) == VodPageRules.summaryText(.slow))
            #expect(VodPageRules.announcement(count: 7, answered: 3, streaming: true) == "已收到 3 个源的结果") // l10n-ignore
            #expect(VodPageRules.announcement(count: 7, answered: 1, streaming: true) == "已收到 1 个源的结果") // l10n-ignore
            #expect(VodPageRules.announcement(count: 7, answered: nil, streaming: true) == VodPageRules.announcement(count: 7))
            #expect(VodPageRules.announcement(count: 7, answered: 3, streaming: false) == VodPageRules.announcement(count: 7))
        }
    }

    @Test func variantsAndUpcomingAreStrictlyScopedToSearch() {
        var d = VodPageData(enabledSourceCount: 1, phase: .loaded, results: [Self.title])
        d.availability.variants = true
        d.hasVariantMatches = true
        #expect(!VodPageRules.showsVariantNotice(d))
        d.variantTitleIDs = [Self.title.id]
        #expect(VodPageRules.showsVariantNotice(d))
        let card = VodPageRules.card(for: Self.title, variant: true)
        #expect(card.isVariantMatch && card.spokenValue.contains(FL("经简繁转换找到")))
        d.mode = .follow
        #expect(!VodPageRules.showsVariantNotice(d))
        d.mode = .search
        d.results = []
        d.availability.upcoming = true
        #expect(!VodPageRules.showsUpcomingAction(d))
        d.availability.follow = true
        #expect(VodPageRules.showsUpcomingAction(d))
        d.availability.upcoming = false
        #expect(!VodPageRules.showsUpcomingAction(d))
    }

    @Test func escapeNeverDismissesAnInputMethodOrClearsTheStoredSearch() {
        var d = VodPageData(enabledSourceCount: 1, phase: .loaded, results: [Self.title])
        #expect(VodPageRules.escape(text: "", composing: false, data: d) == .ignored)
        d.availability.charts = true
        #expect(VodPageRules.escape(text: "a", composing: true, data: d) == .ignored)
        #expect(VodPageRules.escape(text: "", composing: true, data: d) == .ignored)
        #expect(VodPageRules.escape(text: "a", composing: false, data: d) == .clear)
        #expect(VodPageRules.escape(text: "", composing: false, data: d) == .charts)
        d.showsChartsOverResults = true
        #expect(VodPageRules.content(d) == .charts && !d.results.isEmpty)
        #expect(VodPageRules.escape(text: "", composing: false, data: d) == .ignored)
        d.mode = .browse
        #expect(!VodPageRules.offersCharts(d))
    }

    @Test func thePresetIsAnOfferOnlyBeforeAnyOptIn() {
        var p = FlayerPreferences()
        #expect(!VodPageRules.showsPresetPrompt(p, dismissed: false))
        p.vodEnabled = true
        #expect(VodPageRules.showsPresetPrompt(p, dismissed: false))
        #expect(!VodPageRules.showsPresetPrompt(p, dismissed: true))
        for feature in VodRecommendedSet.features {
            var altered = p
            altered.setVodOptIn(feature, to: true)
            #expect(!VodPageRules.showsPresetPrompt(altered, dismissed: false))
        }
    }

    // MARK: Header and posters

    private struct Marker: NSViewRepresentable {
        let view: NSView
        func makeNSView(context: Context) -> NSView { view }
        func updateNSView(_ nsView: NSView, context: Context) {}
    }

    private struct HeaderFrames {
        let title, field, sources, summary, link, header: CGRect
        let sourcesWidth, linkWidth: CGFloat
    }

    /// Use the actual controls, including the filled AppKit field. Coordinates start at the top left.
    private func headerFrames(_ fixture: VodPageFixture, width: CGFloat) -> HeaderFrames {
        let narrow = VodPageRules.isNarrow(width: width)
        let margin = narrow ? FlayerSpace.lg : FlayerMetrics.homeMargin
        let page = VodPageBody(data: fixture.data, draft: .constant(fixture.draft), actions: VodPageActions())
        let title = NSView(), field = NSView(), sources = NSView(), summary = NSView(), link = NSView(), header = NSView()
        let row = page.headerLayout(narrow: narrow, title: page.title.background(Marker(view: title)),
                                    field: page.searchField.background(Marker(view: field)),
                                    sources: page.sourceButton(narrow: narrow).background(Marker(view: sources)),
                                    summary: page.summaryText.background(Marker(view: summary)),
                                    link: page.chartsLink.background(Marker(view: link)))
            .background(Marker(view: header))
            .padding(.horizontal, margin)
            .frame(width: width, height: 200, alignment: .topLeading)
        let host = NSHostingView(rootView: row.flayerTextScaleRoot().flayerHostedRoot())
        host.frame = NSRect(x: 0, y: 0, width: width, height: 200)
        host.layoutSubtreeIfNeeded()
        func rect(_ marker: NSView) -> CGRect {
            guard marker.isDescendant(of: host) else { return .zero }
            var frame = marker.convert(marker.bounds, to: host)
            if !host.isFlipped { frame.origin.y = host.bounds.height - frame.maxY }
            return frame
        }
        func idealWidth(_ view: some View) -> CGFloat {
            NSHostingView(rootView: view.fixedSize().flayerTextScaleRoot().flayerHostedRoot()).fittingSize.width
        }
        return HeaderFrames(title: rect(title), field: rect(field), sources: rect(sources), summary: rect(summary),
                            link: rect(link), header: rect(header), sourcesWidth: idealWidth(page.sourceButton(narrow: narrow)),
                            linkWidth: idealWidth(page.chartsLink))
    }

    @Test(arguments: [FlayerL10n.Language.de, .ru])
    func filledSearchPreservesTheSourceButton(_ language: FlayerL10n.Language) throws {
        try FlayerL10n.$override.withValue(language) {
            for name in ["vod-search-streaming", "vod-search-variant"] {
                let fixture = try #require(FlayerRenderSurfaces.vodPageFixture(named: name))
                #expect(!fixture.draft.isEmpty)
                for width: CGFloat in [FlayerMetrics.vodNarrowBreakpoint, 1100] {
                    let f = headerFrames(fixture, width: width)
                    #expect(f.summary.width > 0 && f.field.width > 0 && f.sourcesWidth > 0)
                    #expect(abs(f.sources.width - f.sourcesWidth) <= 1)
                    #expect(f.field.maxX + FlayerSpace.sm <= f.sources.minX + 1)
                    #expect(abs(f.sources.maxX - (width - FlayerMetrics.homeMargin)) <= 1)
                }
            }
        }
    }

    @Test(arguments: [FlayerL10n.Language.zhHans, .de, .ru])
    func wideHeaderGivesSearchFieldPriorityOverLongSummary(_ language: FlayerL10n.Language) {
        FlayerL10n.$override.withValue(language) {
            var slow = VodPageData(enabledSourceCount: 12, phase: .searching, queriedSourceCount: 12, wait: .slow)
            slow.availability.streaming = false
            var searching = VodPageData(enabledSourceCount: 12, phase: .searching, queriedSourceCount: 12)
            searching.availability.streaming = false
            for data in [slow, searching] {
                let fixture = VodPageFixture(data: data, draft: "星环战记") // l10n-ignore
                for width: CGFloat in [900, 1200] {
                    let f = headerFrames(fixture, width: width)
                    #expect(f.summary.width > 0 && f.field.width > 0 && f.sourcesWidth > 0)
                    #expect(abs(f.field.width - FlayerMetrics.vodSearchFieldWidth) <= 1,
                            "\(language) at \(width) pt: search field lost width to summary (\(f.field.width) vs \(FlayerMetrics.vodSearchFieldWidth))")
                    #expect(abs(f.sources.width - f.sourcesWidth) <= 1)
                    #expect(f.summary.maxX <= f.field.minX + 1, "\(language) at \(width) pt: summary overlaps search field")
                    #expect(f.field.maxX + FlayerSpace.sm <= f.sources.minX + 1)
                    #expect(abs(f.sources.maxX - (width - FlayerMetrics.homeMargin)) <= 1)
                }
            }
            // Even when squeezed tighter than the wide breakpoint, the summary yields first and the source button is never cut.
            let tight = headerFrames(VodPageFixture(data: slow, draft: "星环战记"), width: FlayerMetrics.vodNarrowBreakpoint) // l10n-ignore
            #expect(abs(tight.sources.width - tight.sourcesWidth) <= 1)
            #expect(tight.field.width > 0 && tight.summary.maxX <= tight.field.minX + 1)
        }
    }

    @Test(arguments: [FlayerL10n.Language.zhHans, .de, .ru])
    func chartLinkKeepsSummaryUnderTitleAndAlignsItsTextWithSources(_ language: FlayerL10n.Language) throws {
        try FlayerL10n.$override.withValue(language) {
            var fixture = try #require(FlayerRenderSurfaces.vodPageFixture(named: "vod-search-results-charts-link"))
            let withLink = headerFrames(fixture, width: 1100)
            fixture.data.availability.charts = false
            let plain = headerFrames(fixture, width: 1100)
            #expect(withLink.link.width > 0 && plain.link == .zero)
            #expect(withLink.summary.height > 0 && plain.summary.height > 0)
            #expect(abs(withLink.summary.minY - plain.summary.minY) <= 1)
            #expect(abs(withLink.summary.minY - withLink.title.maxY - FlayerSpace.xxs) <= 1)
            #expect(abs(withLink.link.maxX - withLink.sources.maxX) <= 1)
            #expect(abs(withLink.link.width + FlayerMetrics.chipPadding - withLink.linkWidth) <= 1)
        }
    }

    @Test func narrowEmptySummaryLeavesOnlyOneLargeGapAfterSearch() throws {
        let fixture = try #require(FlayerRenderSurfaces.vodPageFixture(named: "vod-modes-narrow-640"))
        let empty = headerFrames(fixture, width: 640)
        #expect(empty.field.height > 0 && empty.summary == .zero && empty.link == .zero)
        #expect(abs(empty.header.maxY - empty.field.maxY - FlayerSpace.lg) <= 1)
        let results = try #require(FlayerRenderSurfaces.vodPageFixture(named: "vod-search-variant"))
        let filled = headerFrames(results, width: 640)
        #expect(filled.summary.height > 0 && filled.summary.minY >= filled.field.maxY)
    }

    @Test func onlyRowsAndShelvesWithWrappingPostersReserveTheExtraLine() {
        let short = Self.title.title, long = String(repeating: short, count: 6)
        let titles = [short, short, long, short, short]
        let width = 2 * FlayerMetrics.posterWidth + FlayerSpace.md
        let two = VodPosterRows.columnCount(width: width)
        let one = VodPosterRows.columnCount(width: width - 1)
        #expect(two == 2 && one == 1)
        for scale: CGFloat in [1, 1.4] {
            #expect(VodPosterRows.reservations(titles: titles, columns: two, textScale: scale) == [false, true, false])
            #expect(VodPosterRows.reservations(titles: titles, columns: one, textScale: scale) == [false, false, true, false, false])
            #expect(!VodPosterRows.shelfReservesTitleLines(titles: [short, short], textScale: scale))
            #expect(VodPosterRows.shelfReservesTitleLines(titles: titles, textScale: scale))
        }
        let medium = short + short
        #expect(VodPosterRows.reservations(titles: [medium], columns: 1, textScale: 1) == [false])
        #expect(VodPosterRows.reservations(titles: [medium], columns: 1, textScale: 1.4) == [true])
    }

    @Test func pageSurfacesAreRegisteredExactlyOnce() {
        let expected = FlayerRenderExpected.vodPage
        #expect(expected.count == 22 && Set(expected).count == expected.count)
        for name in expected {
            let surfaces = FlayerRenderSurfaces.all.filter { $0.name == name }
            #expect(surfaces.count == 1, "\(name)")
            let target = name.hasSuffix("-narrow-640") ? CGSize(width: 640, height: 400) : CGSize(width: 1100, height: 720)
            #expect(surfaces.first?.size == target, "\(name)")
        }
    }

    @Test(arguments: FlayerRenderExpected.vodPage)
    func everyFixtureLaysOutWithoutCreatingABackend(name: String) throws {
        let folder = try ArtworkTestSupport.scratchFolder("vod-fixture")
        defer { try? FileManager.default.removeItem(at: folder) }
        let controller = PlaybackCoordinator(configuration: .init(softwareRendering: true, audioEnabled: false, persistHistory: false),
                                             playlist: PlaylistStore(fileURL: folder.appendingPathComponent("list.json")),
                                             library: MediaLibrary(databaseURL: folder.appendingPathComponent("db.sqlite")))
        let session = FlayerSession(controller: controller)
        let prefs = FlayerPreferencesStore(fileURL: folder.appendingPathComponent("prefs.json"))
        prefs.attach(to: session)
        let fixture = try #require(FlayerRenderSurfaces.vodPageFixture(named: name))
        session.snapshotVodPage = fixture
        let size = try #require(FlayerRenderSurfaces.all.first { $0.name == name }?.size)
        let view = VodPageView(session: session, actions: VodPageActions()).frame(width: size.width, height: size.height)
        let host = NSHostingView(rootView: view.flayerTextScaleRoot().flayerHostedRoot())
        host.frame = NSRect(origin: .zero, size: size)
        host.layoutSubtreeIfNeeded()
        #expect(!session.hasVodLoaded && !session.hasCinemaLoaded && session.offlineIfLoaded == nil, "\(name)")
        let data = fixture.data
        switch name {
        case "vod-search-full":
            #expect(data.mode == .search && VodPageRules.modes(data.availability) == [.search, .browse, .follow])
            #expect(data.phase == .loaded && VodPageRules.content(data) == .grid)
            #expect(VodPageRules.summary(data) == .results(query: data.query, count: 3, sourceCount: 2))
            #expect(VodPageRules.summaryText(mode: data.mode, data: data) != nil)
            let notice = try #require(VodPageRules.failureNotice(data))
            #expect(notice.failedCount == 1 && notice.canRetry)
        case "vod-search-streaming":
            #expect(data.phase == .searching && VodPageRules.content(data) == .grid)
            #expect(data.results.count == 7 && data.answeredSourceCount == 3)
            #expect(data.queriedSourceCount == 5 && data.failures.count == 1)
        case "vod-search-variant":
            #expect(data.variantTitleIDs.count == 2 && VodPageRules.showsVariantNotice(data))
        case "vod-search-no-results-upcoming":
            #expect(VodPageRules.content(data) == .noResults && VodPageRules.showsUpcomingAction(data))
        case "vod-search-results-charts-link":
            #expect(VodPageRules.content(data) == .grid && VodPageRules.offersCharts(data))
        case "vod-modes-search-first", "vod-modes-narrow-640":
            #expect(data.mode == .search && VodPageRules.content(data) == .first && VodPageRules.modes(data.availability).count == 4)
        case "vod-browse-grid", "vod-browse-narrow-640":
            let rows = try #require(fixture.browse)
            #expect(data.mode == .browse && VodBrowseRules.content(rows) == .grid)
            #expect(rows.titles.count == 18 && Set(rows.titles.map(\.id)).count == 18 && rows.page < rows.pageCount)
            #expect(rows.selection.year == 2024 && rows.selection.categoryID == 2)
            if name == "vod-browse-narrow-640" {
                let wide = try #require(FlayerRenderSurfaces.vodPageFixture(named: "vod-browse-grid")?.browse)
                #expect(rows.selection.sourceID == wide.selection.sourceID)
                #expect(VodBrowseRules.buttonTitles(rows).source.count > VodBrowseRules.buttonTitles(wide).source.count)
            }
        case "vod-browse-loading", "vod-browse-empty", "vod-browse-cooldown", "vod-browse-error":
            let rows = try #require(fixture.browse)
            let states: [String: VodBrowseContent] = ["vod-browse-loading": .skeleton, "vod-browse-empty": .empty,
                                                    "vod-browse-cooldown": .cooldown, "vod-browse-error": .error]
            #expect(data.mode == .browse && VodBrowseRules.content(rows) == states[name] && rows.titles.isEmpty)
        case "vod-charts", "vod-charts-posters":
            let charts = try #require(fixture.charts)
            #expect(VodPageRules.content(data) == .charts && charts.data.phase == .ready)
            #expect(charts.data.today == 3 && charts.data.popular?.count == 10)
            #expect(charts.posters.isEmpty == (name == "vod-charts"))
        case "vod-charts-loading", "vod-charts-failed", "vod-charts-stale", "vod-charts-narrow-640":
            let charts = try #require(fixture.charts)
            #expect(VodPageRules.content(data) == .charts)
            switch name {
            case "vod-charts-loading":
                #expect(charts.data.phase == .skeleton && !charts.data.hasPages)
            case "vod-charts-failed":
                #expect(charts.data.failure == .unavailable && !charts.data.hasPages)
            case "vod-charts-stale":
                #expect(charts.data.hasPages && charts.data.failure == .staleCache(fetchedAt: charts.now.addingTimeInterval(-7_200)))
            default:
                #expect(charts.data.narrow && charts.data.hasPages && charts.data.failure == nil)
            }
        case "vod-empty-first":
            #expect(VodPageRules.content(data) == .noSources && data.availability.presetPrompt && VodPageRules.offersImport(data))
        case "vod-empty-no-usable-sources":
            #expect(VodPageRules.content(data) == .noUsableSources)
        case "vod-empty-first-no-import":
            #expect(VodPageRules.content(data) == .noSources && !data.availability.presetPrompt && !VodPageRules.offersImport(data))
        default:
            Issue.record("No state assertions for fixture \(name)")
        }
    }

    @Test func pageWatchCachePrunesOffscreenKeysAndInvalidatesClosedDetailTitle() {
        var a = VodTitleWatchSummary.empty; a.resumeEpisode = 2
        var b = VodTitleWatchSummary.empty; b.resumeEpisode = 5
        var c = VodTitleWatchSummary.empty; c.resumeEpisode = 1
        let cache = ["k-a": a, "k-b": b, "k-c": c]
        let pruned = VodPageWatchCache.pruned(cache, keeping: ["k-a", "k-c"])
        #expect(Set(pruned.keys) == ["k-a", "k-c"])
        let invalidated = VodPageWatchCache.invalidating(pruned, titleKey: "k-a")
        #expect(Set(invalidated.keys) == ["k-c"])
    }
}
