import AppKit
import SwiftUI
import Testing
@testable import Flayer

@Suite("VOD 073: search, categories, charts and follow-list presentation", .serialized)
@MainActor struct Vod073SearchLayoutTests {
    @MainActor private final class Frames { var values: [String: CGRect] = [:] }

    /// Geometry comes from the shipped views in a window that is never ordered on screen.
    private func measure(_ view: some View, width: CGFloat, height: CGFloat) -> [String: CGRect] {
        _ = NSApplication.shared
        let frames = Frames()
        let root = view.frame(width: width, height: height, alignment: .topLeading)
            .coordinateSpace(name: "flayerLayoutProbe")
            .environment(\.flayerLayoutProbe) { id, rect in frames.values[id] = rect }
            .environment(\.flayerTextScale, 1)
            .environment(\.flayerAccessibility, FlayerAccessibilityOverride(reduceMotion: true))
            .flayerHostedRoot()
        let host = NSHostingView(rootView: root)
        host.frame = CGRect(x: 0, y: 0, width: width, height: height)
        let window = NSWindow(contentRect: host.frame, styleMask: [.borderless], backing: .buffered, defer: false)
        window.contentView = host
        for _ in 0..<6 {
            host.layoutSubtreeIfNeeded()
            _ = RunLoop.main.run(mode: .default, before: .distantPast)
        }
        return withExtendedLifetime(window) { frames.values }
    }

    @Test func theSameHostedPosterWallReflowsWhenItsWindowNarrowsAndWidens() throws {
        _ = NSApplication.shared
        let fixture = try #require(FlayerRenderSurfaces.vodPageFixture(named: "vod-browse-grid"))
        let browse = try #require(fixture.browse)
        let frames = Frames()
        let root = VodPageBody(data: fixture.data, draft: .constant(fixture.draft), actions: VodPageActions(),
                               modes: VodPageRules.modes(fixture.data.availability),
                               sections: { _ in AnyView(VodBrowseBody(data: browse, posters: { _ in nil })) })
            .coordinateSpace(name: "flayerLayoutProbe")
            .environment(\.flayerLayoutProbe) { id, rect in frames.values[id] = rect }
            .environment(\.flayerTextScale, 1)
            .environment(\.flayerAccessibility, FlayerAccessibilityOverride(reduceMotion: true))
            .flayerHostedRoot()
        let host = NSHostingView(rootView: root)
        host.sizingOptions = []
        let window = NSWindow(contentRect: CGRect(x: 0, y: 0, width: 1100, height: 900), styleMask: [.borderless],
                              backing: .buffered, defer: false)
        window.contentView = host
        // The page and its measured-width state survive every resize; fresh snapshots would conceal a stuck wall.
        for width: CGFloat in [1100, 640, 900, 1600, 700] {
            let room = RoomLayout.frame(windowSize: CGSize(width: width, height: 900), sidebarHidden: true)
            let columns = room.wall.columns
            window.setContentSize(NSSize(width: width, height: 900))
            for _ in 0..<6 {
                host.layoutSubtreeIfNeeded()
                _ = RunLoop.main.run(mode: .default, before: .distantPast)
            }
            #expect(abs(host.bounds.width - width) <= 1)
            let cells = try browse.titles.prefix(columns + 1).map { item in
                try #require(frames.values["vod.browse.poster.\(item.id)"])
            }
            let first = try #require(cells.first)
            let firstRow = cells.prefix { abs($0.minY - first.minY) <= 1 }
            #expect(firstRow.count == columns, "At \(width) pt, the actual first row must have \(columns) posters")
            let last = try #require(firstRow.last)
            let margin = room.margin
            #expect(abs(first.minX - margin) <= 1 && abs(first.width - room.wall.posterWidth) <= 1)
            // The posters keep their size, so a row may end short of the margin, but by less than one more poster.
            let right = width - margin
            #expect(last.maxX <= right + 1 && last.maxX > right - room.wall.posterWidth - room.pictureGap,
                    "At \(width) pt the last poster ended at \(last.maxX), outside the proposed edge \(right)")
            #expect(cells[columns].minY > first.maxY)
        }
        withExtendedLifetime(window) {}
    }

    @Test func bothSkeletonEntrypointsCentreTheirPaintedBarsAndUseTheWallOrShelfWidths() throws {
        let width: CGFloat = 828
        let wall = measure(VodSkeletonGrid().environment(\.vodGridInnerWidth, width), width: width, height: 900)
        var charts = try #require(FlayerRenderSurfaces.vodPageFixture(named: "vod-charts-loading")?.charts)
        charts.data.animeOnly = true
        let shelf = measure(charts.body, width: width, height: 900)
        let actual = HomeLayout.tileWidth(innerWidth: width, columns: HomeLayout.columnCount(innerWidth: width))
        for (frames, prefix, tileWidth, gap) in [(wall, "vod.loading.grid", actual, FlayerMetrics.homeTileGap),
                                                (shelf, "vod.loading.\(VodChartKind.calendar)", FlayerMetrics.posterWidth, RoomMetrics.pictureGap)] {
            let picture = try #require(frames["\(prefix).0.picture"])
            let second = try #require(frames["\(prefix).1.picture"])
            #expect(abs(picture.width - tileWidth) <= 1)
            #expect(abs(second.minX - picture.maxX - gap) <= 1)
            let fractions: [(String, CGFloat)] = [("title", 0.7), ("caption", 0.45)]
            for (name, fraction) in fractions {
                let bar = try #require(frames["\(prefix).0.\(name)"])
                #expect(abs(bar.midX - picture.midX) <= 1 && abs(bar.width - fraction * picture.width) <= 1)
                #expect(bar.minY >= picture.maxY && bar.height > 0)
            }
        }
        let lastBar = try #require(wall["vod.loading.grid.0.caption"])
        let nextRow = try #require(wall["vod.loading.grid.\(HomeLayout.columnCount(innerWidth: width)).picture"])
        #expect(abs(nextRow.minY - lastBar.maxY - FlayerSpace.xl) <= 1)
    }

    @Test func loadedChartShelvesKeepRealCards132WideAndAPictureGapApart() throws {
        let fixture = try #require(FlayerRenderSurfaces.vodPageFixture(named: "vod-charts-posters")?.charts)
        let frames = measure(fixture.body, width: 900, height: 900)
        let calendar = try #require(fixture.data.calendar), popular = try #require(fixture.data.popular)
        for (kind, cards) in [(VodChartKind.calendar, calendar), (.popular, popular)] {
            let visible = try cards.prefix(3).map { card in
                try #require(frames["vod.chart.card.\(kind).\(card.id)"])
            }
            #expect(visible.count == 3)
            for tile in visible { #expect(abs(tile.width - 132) <= 1) }
            for (before, after) in zip(visible, visible.dropFirst()) {
                #expect(abs(after.minX - before.maxX - RoomMetrics.pictureGap) <= 1 && abs(after.minY - before.minY) <= 1)
            }
        }
        let upper = try #require(frames["vod.chart.shelf.\(VodChartKind.calendar)"])
        let lower = try #require(frames["vod.chart.shelf.\(VodChartKind.popular)"])
        #expect(abs(lower.minY - upper.maxY - FlayerMetrics.detailSectionGap) <= 1)

        // Measure the mounted chart shelves too, not just the shared constant or the standalone skeleton tile.
        var loading = try #require(FlayerRenderSurfaces.vodPageFixture(named: "vod-charts-loading")?.charts)
        loading.data.animeOnly = true
        let skeleton = measure(loading.body, width: 900, height: 900)
        let skeletonUpper = try #require(skeleton["vod.chart.shelf.\(VodChartKind.calendar)"])
        let skeletonLower = try #require(skeleton["vod.chart.shelf.\(VodChartKind.popular)"])
        let loadingGap = skeletonLower.minY - skeletonUpper.maxY
        #expect(abs(loadingGap - FlayerMetrics.detailSectionGap) <= 1, "Loading shelves left \(loadingGap) pt")
        #expect(abs(loadingGap - (lower.minY - upper.maxY)) <= 1)
        for kind in [VodChartKind.calendar, .popular] {
            let first = try #require(skeleton["vod.loading.\(kind).0.picture"])
            let second = try #require(skeleton["vod.loading.\(kind).1.picture"])
            #expect(abs(first.width - 132) <= 1 && abs(second.width - 132) <= 1)
            #expect(abs(second.minX - first.maxX - RoomMetrics.pictureGap) <= 1 && abs(second.minY - first.minY) <= 1)
        }
    }

    @Test func resultsUseTheAvailableWidthRatherThanMeasuringTitlesAt132() throws {
        let width: CGFloat = 828, scale: CGFloat = 1
        let columns = HomeLayout.columnCount(innerWidth: width)
        let tileWidth = HomeLayout.tileWidth(innerWidth: width, columns: columns)
        #expect(columns == 5 && abs(tileWidth - 149.6) < 0.01)
        // Select a font-metric witness, not a language-dependent hard-coded character count.
        let candidate = try #require((1...30).map { String(String(repeating: VodFollowSamples.first, count: 8).prefix($0)) }.first { title in
            DriveGridMetrics.needsTwoTitleLines(titles: [title], titleWidth: FlayerMetrics.posterWidth, textScale: scale)
                && !DriveGridMetrics.needsTwoTitleLines(titles: [title], titleWidth: tileWidth, textScale: scale)
        })
        let rows = (0..<(columns + 1)).map { i in
            VodTitle(id: "p\(i)", titleKey: "k\(i)", title: i == 0 ? candidate : VodFollowSamples.second, year: nil, offers: [])
        }
        let grid = VodPosterGrid(titles: rows) { title, reserve in
            Color.clear.frame(height: FlayerMetrics.rowButton)
                .flayerLayoutProbe("result.\(title.id).\(reserve)")
        }
        let frames = measure(grid.environment(\.vodGridInnerWidth, width), width: width, height: 300)
        let first = try #require(frames["result.p0.false"])
        let second = try #require(frames["result.p1.false"])
        let nextRow = try #require(frames["result.p\(columns).false"])
        #expect(abs(first.width - tileWidth) <= 1 && abs(second.minX - first.maxX - FlayerMetrics.homeTileGap) <= 1)
        #expect(abs(nextRow.minY - first.maxY - FlayerSpace.xl) <= 1)
    }

    @Test func searchAndEachChartKindUseTheSharedTitleFallbackAndKeepRank() throws {
        let result = try #require(FlayerRenderSurfaces.vodPageFixture(named: "vod-search-full")?.data.results.first)
        let grid = VodPosterCard(title: result, card: VodPageRules.card(for: result), loadsPicture: false, open: {}).posterTile(image: nil)
        #expect(grid.placeholderText == result.title && grid.placeholderSymbol == "film")
        for kind: VodChartKind in [.calendar, .popular, .movies, .tvSeries, .variety] {
            for title in [VodFollowSamples.first, ""] {
                var entry = VodChartEntry(id: 17, title: title, originalTitle: title, year: nil, weekday: nil)
                entry.rank = 2
                let card = VodChartsRules.card(from: entry, kind: kind)
                let tile = VodChartTile(card: card, picture: nil, loadsPicture: false, reserveTitleLines: false, open: {}).posterTile(image: nil)
                #expect(tile.placeholderText == title && tile.placeholderSymbol == "film")
                #expect((tile.pictureChip != nil) == (kind == .popular))
            }
        }
    }

    @Test(arguments: [FlayerL10n.Language.de, .fr, .ru])
    func actualCategoryWordsKeepWholeLabelsAndClearThePostersAt640(_ language: FlayerL10n.Language) throws {
        try FlayerL10n.$override.withValue(language) {
            var data = try #require(FlayerRenderSurfaces.vodPageFixture(named: "vod-browse-narrow-640")?.browse)
            data.selection.year = nil; data.selection.genre = nil
            let width: CGFloat = 640 - 2 * FlayerSpace.lg
            let frames = measure(VodBrowseBody(data: data, posters: { _ in nil }).environment(\.vodGridInnerWidth, width),
                                 width: width, height: 840)
            let t = VodBrowseRules.buttonTitles(data)
            let choices: [(String, String)] = [
                (t.source, FL("源：\(verbatim: t.source)")), (t.category, FL("分类：\(verbatim: t.category)")),
                (t.year, FL("年份：\(verbatim: t.year)")), (t.genre, FL("类型：\(verbatim: t.genre)"))
            ]
            for (title, label) in choices {
                let ideal = NSHostingView(rootView: Text(title).flayerFont(.roomButton).fixedSize().environment(\.flayerTextScale, 1)).fittingSize.width
                let text = try #require(frames["vod.browse.word.\(title)"]), drawn = try #require(frames["vod.browse.filter.\(label)"])
                #expect(abs(text.width - ideal) <= 1 && drawn.maxX >= text.maxX + FlayerSpace.gap && drawn.minX >= -1 && drawn.maxX <= width + 1,
                        "\(language): \(title) lost its label or arrow: \(drawn), \(text), ideal \(ideal)")
            }
            let filters = try #require(frames["vod.browse.filters"])
            let posterID = try #require(data.titles.first?.id)
            let poster = try #require(frames["vod.browse.poster.\(posterID)"])
            #expect(abs(poster.minY - filters.maxY - FlayerSpace.lg) <= 1)
        }
    }

    @Test(arguments: [FlayerL10n.Language.de, .fr, .ru])
    func veryLongSourceAndParentChildCategoryStayInsideTheActual640ptFilterRow(_ language: FlayerL10n.Language) throws {
        try FlayerL10n.$override.withValue(language) {
            let fixture = try #require(FlayerRenderSurfaces.vodPageFixture(named: "vod-browse-narrow-640"))
            var browse = try #require(fixture.browse)
            let selected = try #require(browse.sources.firstIndex { $0.id == browse.selection.sourceID })
            let long = String(repeating: FL("管理影视源") + " · ", count: 24)
            browse.sources[selected].name = long + "A"
            browse.categories = .loaded([VodSourceCategory(id: 101, parentID: nil, name: long + "B"),
                                         VodSourceCategory(id: 102, parentID: 101, name: long + "C")])
            browse.selection.categoryID = 102
            let titles = VodBrowseRules.buttonTitles(browse)
            #expect(titles.category == long + "B › " + long + "C")
            let frames = measure(VodPageBody(data: fixture.data, draft: .constant(fixture.draft), actions: VodPageActions(),
                                             modes: VodPageRules.modes(fixture.data.availability),
                                             sections: { _ in AnyView(VodBrowseBody(data: browse, posters: { _ in nil })) }),
                                 width: 640, height: 900)
            let row = try #require(frames["vod.browse.filters"])
            let margin = RoomLayout.frame(windowSize: CGSize(width: 640, height: 900), sidebarHidden: true).margin
            #expect(row.minX >= margin - 1 && row.maxX <= 640 - margin + 1)
            let labels = [FL("源：\(verbatim: titles.source)"), FL("分类：\(verbatim: titles.category)"),
                          FL("年份：\(verbatim: titles.year)"), FL("类型：\(verbatim: titles.genre)")]
            for label in labels {
                let cap = try #require(frames["vod.browse.filter.\(label)"])
                #expect(cap.width > 0 && cap.minX >= row.minX - 1 && cap.maxX <= row.maxX + 1, "\(language): \(cap) outside \(row)")
            }
            for title in [titles.source, titles.category] {
                let label = try #require(frames["vod.browse.word.\(title)"])
                let natural = NSHostingView(rootView: Text(title).flayerFont(.roomButton).fixedSize()
                    .environment(\.flayerTextScale, 1)).fittingSize.width
                #expect(label.width > 0 && label.width < natural - 1, "The long name must yield before the chevron")
            }
            let clear = try #require(frames["vod.browse.word.\(FL("清除筛选"))"])
            #expect(clear.minX >= row.minX && clear.maxX <= row.maxX)
        }
    }

    @Test func firstNoticeRunsOnlyTheChosenActionAndMakesOptInPrimary() {
        var calls = [String]()
        var actions = VodPageActions()
        actions.applyPreset = { calls.append("enable") }
        actions.dismissPreset = { calls.append("dismiss") }
        let page = VodPageBody(data: VodPageData(), draft: .constant(""), actions: actions)
        let items = page.recommendationNotice.actions
        #expect(items.map(\.title) == [FL("开启推荐功能"), FL("不用了")])
        #expect(items.map(\.isPrimary) == [true, false] && calls.isEmpty)
        for item in items { item.action() }
        #expect(calls == ["enable", "dismiss"])
    }

    @Test func failureHasOneActionAndEmptyStatesActuallyScaleWithThePage() throws {
        func frames(_ name: String, height: CGFloat) throws -> [String: CGRect] {
            let f = try #require(FlayerRenderSurfaces.vodPageFixture(named: name))
            let page = VodPageBody(data: f.data, draft: .constant(f.draft), actions: VodPageActions(),
                                   modes: VodPageRules.modes(f.data.availability),
                                   sections: { _ in AnyView(VodBrowseBody(data: f.browse ?? VodBrowseData(), posters: { _ in nil })) },
                                   charts: { AnyView(f.charts?.body) })
            return measure(page, width: 900, height: height)
        }
        for name in ["vod-charts-failed", "vod-browse-empty", "vod-browse-cooldown", "vod-browse-error"] {
            let large = try frames(name, height: 820), small = try frames(name, height: 400)
            let l = try #require(large["emptyState.tile"]), s = try #require(small["emptyState.tile"])
            #expect(abs(l.width - FlayerMetrics.emptyTileLarge) <= 1 && abs(s.width - FlayerMetrics.actionIconTile) <= 1)
            #expect(large["vod.chart.notice"] == nil && small["vod.chart.notice"] == nil)
        }
        var fixture = try #require(FlayerRenderSurfaces.vodPageFixture(named: "vod-charts-failed")?.charts)
        var retries = 0, actions = VodChartsActions()
        actions.retry = { retries += 1 }
        for animeOnly in [false, true] {
            fixture.data.animeOnly = animeOnly
            let body = VodChartsBody(data: fixture.data, now: fixture.now, actions: actions)
            let empty = body.unavailableState
            #expect(empty.title == FL("无法载入热门榜单") && empty.actionTitle == FL("重试") && empty.secondActionTitle == nil)
            #expect(empty.message == FL("请稍后重试。"))
            #expect((body.unavailableAttribution?.contains("Bangumi") == true) == animeOnly)
            empty.action?()
        }
        #expect(retries == 2)
        let stale = try frames("vod-charts-stale", height: 820)
        #expect(stale["vod.chart.notice"] != nil && stale["emptyState.tile"] == nil)
    }

    @Test(arguments: [FlayerL10n.Language.zhHans, .de, .fr, .ru])
    func failedChartOnlyInvitesToRetryAndKeepsItsProviderSeparate(_ language: FlayerL10n.Language) throws {
        try FlayerL10n.$override.withValue(language) {
            var fixture = try #require(FlayerRenderSurfaces.vodPageFixture(named: "vod-charts-failed")?.charts)
            for animeOnly in [false, true] {
                fixture.data.animeOnly = animeOnly
                let chart = VodChartsBody(data: fixture.data, now: fixture.now)
                let empty = chart.unavailableState
                #expect(empty.title == FL("无法载入热门榜单") && empty.message == FL("请稍后重试。"))
                #expect(empty.actionTitle == FL("重试") && empty.secondActionTitle == nil)
                #expect(chart.unavailableAttribution == (animeOnly ? VodChartsRules.attribution(for: fixture.data) : nil))
            }
        }
    }

    @Test func followAccessoriesAndBellLabelsMatchTheActualRowsInBothWidths() throws {
        let data = VodFollowSamples.list
        let updated = try #require(data.rows.first { $0.group == .updated && $0.playEpisode != nil })
        let active = try #require(data.rows.first { $0.group == .active && $0.playEpisode != nil })
        for width: CGFloat in [640, 980] {
            let frames = measure(VodFollowListBody(data: data), width: width, height: 950)
            let play1 = try #require(frames["vod.follow.play.\(updated.id)"])
            let play2 = try #require(frames["vod.follow.play.\(active.id)"])
            let dismiss = try #require(frames["vod.follow.dismiss.\(updated.id)"])
            let slot = try #require(frames["vod.follow.slot.\(active.id)"])
            #expect(abs(play1.maxX - play2.maxX) <= 1 && abs(dismiss.midX - slot.midX) <= 1)
            #expect(abs(slot.width - FlayerMetrics.rowButton) <= 1 && abs(slot.minX - play2.maxX - FlayerSpace.sm) <= 1)
            for group in [VodFollowGroup.waiting, .paused] {
                let item = try #require(data.rows.first { $0.group == group })
                let accessory = try #require(frames["vod.follow.accessory.\(item.id)"])
                #expect(item.symbol == (group == .waiting ? "bell" : "bell.slash"))
                #expect(abs(accessory.width - (2 * FlayerMetrics.rowButton + FlayerSpace.sm)) <= 1,
                        "Only the reserved slot and the more button remain; the heading is not repeated as a badge")
            }
        }
        let error = try #require(data.rows.first { row in row.subtitleAttributed.runs.contains { $0.foregroundColor == FlayerPalette.warningText } })
        for scale: CGFloat in [1, 1.4] {
            let update = updated.displaySubtitle(textScale: scale)
            let emphasized = try #require(update.runs.first { $0.foregroundColor == FlayerPalette.Surface.text })
            #expect(emphasized.font == FlayerTextStyle.cardCaption.font(scale: scale).weight(.semibold))
            #expect(!update.runs.contains { $0.foregroundColor == FlayerPalette.accent })
            #expect(error.displaySubtitle(textScale: scale).runs.contains { $0.foregroundColor == FlayerPalette.warningText })
        }
    }
}
