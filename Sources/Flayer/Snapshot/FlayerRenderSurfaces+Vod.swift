import AppKit
import SwiftUI

extension FlayerRenderSurfaces {
    private static let vodNarrow640 = CGSize(width: 640, height: 400)
    /// A column whose inner width (its width less both margins) is under 560 pt, where the detail card puts the poster above the title.
    private static let vodDetailCompactSize = CGSize(width: 520, height: 1500)
    /// The detail layer scrolls in the real window; its samples are drawn this tall so the episode grid under the lines is in the picture.
    private static let vodDetailTall = CGSize(width: 1180, height: 1200)

    private static func vodSource(_ name: String, _ host: String) -> VodSource {
        VodSource(name: name, baseURL: URL(string: "https://\(host).example.invalid")!, enabled: true)
    }

    private static let vodA = vodSource("示例源 A", "a"), vodB = vodSource("示例源 B", "b"), vodC = vodSource("示例源 C", "c")  // l10n-ignore

    /// Invented titles, as the spec row of vod-results-grid lists them; the posters are drawn in code.
    private static func vodTitles() -> [VodTitle] {
        let names: [(String, Int?, String?, [VodSource])] = [
            ("时轨之门", 2024, "全 24 集", [vodA, vodB, vodC]),  // l10n-ignore
            ("星环战记", 2023, "更新至 18 集", [vodA, vodB]),  // l10n-ignore
            ("晴空物语", 2021, "HD", [vodA]),  // l10n-ignore
            ("雾港的回声", 2022, "全 12 集", [vodB, vodC]),  // l10n-ignore
            ("时轨之门 第二季", 2025, "更新至 6 集", [vodA, vodC]),  // l10n-ignore
            ("星环战记 剧场版", 2024, "HD", [vodA, vodB]),  // l10n-ignore
            ("晴空物语 第二季", 2023, "全 12 集", [vodB]),  // l10n-ignore
            ("雾港的回声 剧场版", 2024, "HD", [vodA]),  // l10n-ignore
            ("时轨之门 剧场版", 2025, nil, [vodC]),  // l10n-ignore
            ("星环战记 第二季", 2025, "更新至 3 集", [vodB]),  // l10n-ignore
        ]
        return names.map { name, year, remarks, sources in
            VodTitle(id: "m:\(name)", titleKey: "k-\(name)", title: name, year: year, remarks: remarks,
                     offers: sources.map { VodOffer(source: $0, vodID: "\(name)-\($0.name)", title: name, year: year, remarks: remarks) })
        }
    }

    private static func vodFixture(_ data: VodPageData, draft: String = "", withPosters: Bool = true, watched: Bool = false) -> VodPageFixture {
        var fixture = VodPageFixture(data: data, draft: draft)
        for (index, title) in data.results.enumerated() where withPosters {
            fixture.posters[title.id] = FlayerRenderImages.poster(seed: index + 3, size: NSSize(width: 264, height: 396), playMark: false)
        }
        if watched, data.results.count > 2 {
            var partway = VodTitleWatchSummary.empty
            partway.cardProgress = 0.45
            fixture.watch[data.results[1].titleKey] = partway
            var done = VodTitleWatchSummary.empty
            done.isFinished = true
            done.cardProgress = 1
            fixture.watch[data.results[2].titleKey] = done
        }
        return fixture
    }

    private static func vodStage(_ env: FlayerRenderEnv, _ fixture: VodPageFixture) -> FlayerRenderBuilt {
        homeStage(env, .many) { session in
            FlayerPreferencesStore.shared.value.vodEnabled = true
            session.snapshotVodPage = fixture
            session.ui.navigation.select(.vod)
        }
    }


    // MARK: Detail layer

    /// A line with no name of its own, so the interface names it 线路 n; every episode is labelled by its number.
    private static func vodLine(_ index: Int, episodes: Int) -> VodPlayLine {
        VodPlayLine(index: index, name: "", episodes: (1...max(episodes, 1)).map { number in
            VodEpisode(number: number, label: "\(number)", streamURL: URL(string: "https://v.example.invalid/\(index)/\(number).m3u8")!)
        })
    }

    private static func vodOffer(_ source: VodSource, _ name: String, year: Int?, lines: [VodPlayLine], overview: String? = nil) -> VodOffer {
        VodOffer(source: source, vodID: "\(name)-\(source.name)", title: name, year: year, remarks: nil, overview: overview,
                 lines: lines, detailLoaded: true)
    }

    private static func vodSelection(_ offer: VodOffer, _ line: VodPlayLine) -> VodLineSelection {
        VodDetailRules.selection(offer, line)
    }

    /// A finished probe. The declared bitrate is chosen so that the speed reads as `ratio` times it (>= 1.5 smooth, 1.0 to 1.5 may buffer).
    private static func vodProbe(_ offer: VodOffer, _ line: VodPlayLine, height: Int? = 1080, speed: Double? = 5_800_000, ratio: Double? = 3,
                                 failure: VodProbeFailure? = nil) -> (VodLineSelection, VodLineProbeResult) {
        let selection = vodSelection(offer, line)
        let bandwidth: Int? = {
            guard let speed, let ratio, ratio > 0 else { return nil }
            return Int(speed * 8 / ratio)
        }()
        return (selection, VodLineProbeResult(selection: selection, playable: failure == nil, episodeCount: line.episodes.count,
                                              resolutionHeight: height, bandwidthBitsPerSecond: bandwidth, measuredBytesPerSecond: speed,
                                              failure: failure))
    }

    private static let vodOverview = "一座城市的钟声每晚响起十二下，只有一位修表匠知道，第十三下藏着通往昨天的门。他带着一只坏掉的怀表，踏上了寻找第一声钟响的旅程。"  // l10n-ignore

    private static func vodDetailStage(_ env: FlayerRenderEnv, _ fixture: VodDetailFixture) -> FlayerRenderBuilt {
        homeStage(env, .many) { session in
            FlayerPreferencesStore.shared.value.vodEnabled = true
            session.snapshotVodDetail = fixture
            session.ui.navigation.select(.vod)
        }
    }

    private static func vodPoster(_ seed: Int) -> NSImage {
        FlayerRenderImages.poster(seed: seed, size: NSSize(width: 368, height: 552), playMark: false)
    }

    /// 时轨之门, 24 episodes, 1-4 watched and 5 stopped at 40 %. Lines: A 1 (1080p, smooth), A 2 (720p, may buffer), B 1 (still being measured),
    /// C 1 (does not open). With `unavailable` the title was opened from a remembered item of 示例源 B, which is deleted: only A and C remain.
    private static func vodSeries(unavailable: Bool = false) -> VodDetailFixture {
        let a1 = vodLine(0, episodes: 24), a2 = vodLine(1, episodes: 24), b1 = vodLine(0, episodes: 24), c1 = vodLine(0, episodes: 24)
        let offerA = vodOffer(vodA, "时轨之门", year: 2024, lines: [a1, a2], overview: vodOverview)  // l10n-ignore
        let offerB = vodOffer(vodB, "时轨之门", year: 2024, lines: [b1], overview: vodOverview)  // l10n-ignore
        let offerC = vodOffer(vodC, "时轨之门", year: 2024, lines: [c1])  // l10n-ignore
        let offers = unavailable ? [offerA, offerC] : [offerA, offerB, offerC]
        let title0 = VodTitle(id: "m:时轨之门", titleKey: "k-时轨之门", title: "时轨之门", year: 2024, remarks: "全 24 集", offers: offers)  // l10n-ignore
        var title = title0
        title.overview = vodOverview
        var data = VodDetailData(title: title)
        for (offer, line, height, speed, ratio, failure) in [(offerA, a1, 1080, 5_800_000.0, 3.0, nil), (offerA, a2, 720, 2_100_000.0, 1.25, nil),
                                                             (offerC, c1, nil, nil, nil, VodProbeFailure.timeout)] as [(VodOffer, VodPlayLine, Int?, Double?, Double?, VodProbeFailure?)] {
            let probe = vodProbe(offer, line, height: height, speed: speed, ratio: ratio, failure: failure)
            data.probes[probe.0] = probe.1
        }
        data.isProbing = !unavailable
        data.chosen = vodSelection(offerA, a1)
        var summary = VodTitleWatchSummary.empty
        summary.watchedEpisodes = Set(1...4)
        summary.progressByEpisode = [5: 0.4]
        summary.resumeEpisode = 5
        summary.resumePosition = 560
        data.watch = summary
        if unavailable { data.origin = VodRememberedOrigin(sourceID: vodB.id, sourceName: vodB.name) }
        return VodDetailFixture(data: data, poster: vodPoster(3))
    }

    /// 星环战记, 120 episodes, the second page (51 to 100) shown, 63 episodes watched.
    private static func vodSeries120() -> VodDetailFixture {
        let a1 = vodLine(0, episodes: 120), b1 = vodLine(0, episodes: 120)
        let offerA = vodOffer(vodA, "星环战记", year: 2023, lines: [a1], overview: vodOverview)  // l10n-ignore
        let offerB = vodOffer(vodB, "星环战记", year: 2023, lines: [b1])  // l10n-ignore
        let title0 = VodTitle(id: "m:星环战记", titleKey: "k-星环战记", title: "星环战记", year: 2023, remarks: "全 120 集", offers: [offerA, offerB])  // l10n-ignore
        var title = title0
        title.overview = vodOverview
        var data = VodDetailData(title: title)
        for (offer, line, height, speed) in [(offerA, a1, 1080, 5_800_000.0), (offerB, b1, 720, 2_100_000.0)] {
            let probe = vodProbe(offer, line, height: height, speed: speed)
            data.probes[probe.0] = probe.1
        }
        data.chosen = vodSelection(offerA, a1)
        var summary = VodTitleWatchSummary.empty
        summary.watchedEpisodes = Set(1...63)
        summary.resumeEpisode = 64
        summary.resumePosition = 0
        data.watch = summary
        var fixture = VodDetailFixture(data: data, poster: vodPoster(4))
        fixture.episodePage = 1
        return fixture
    }

    /// 晴空物语, a film of 2021 with two lines (one per source).
    private static func vodFilm() -> VodDetailFixture {
        let a1 = vodLine(0, episodes: 1), b1 = vodLine(0, episodes: 1)
        let offerA = vodOffer(vodA, "晴空物语", year: 2021, lines: [a1], overview: vodOverview)  // l10n-ignore
        let offerB = vodOffer(vodB, "晴空物语", year: 2021, lines: [b1])  // l10n-ignore
        let title0 = VodTitle(id: "m:晴空物语", titleKey: "k-晴空物语", title: "晴空物语", year: 2021, remarks: "HD", offers: [offerA, offerB])  // l10n-ignore
        var title = title0
        title.overview = vodOverview
        var data = VodDetailData(title: title)
        for (offer, line, height, speed) in [(offerA, a1, 1080, 5_800_000.0), (offerB, b1, 720, 2_100_000.0)] {
            let probe = vodProbe(offer, line, height: height, speed: speed)
            data.probes[probe.0] = probe.1
        }
        data.chosen = vodSelection(offerA, a1)
        return VodDetailFixture(data: data, poster: vodPoster(5))
    }

    /// 雾港的回声, every line still being measured.
    private static func vodProbing() -> VodDetailFixture {
        let a1 = vodLine(0, episodes: 12), a2 = vodLine(1, episodes: 12), b1 = vodLine(0, episodes: 12)
        let offerA = vodOffer(vodA, "雾港的回声", year: 2022, lines: [a1, a2], overview: vodOverview)  // l10n-ignore
        let offerB = vodOffer(vodB, "雾港的回声", year: 2022, lines: [b1])  // l10n-ignore
        let title0 = VodTitle(id: "m:雾港的回声", titleKey: "k-雾港的回声", title: "雾港的回声", year: 2022, remarks: "全 12 集", offers: [offerA, offerB])  // l10n-ignore
        var title = title0
        title.overview = vodOverview
        var data = VodDetailData(title: title)
        data.isProbing = true
        // As the store has it while nothing is measured yet: the first line is the one that would play.
        data.chosen = vodSelection(offerA, a1)
        return VodDetailFixture(data: data, poster: vodPoster(6))
    }

    /// The line menu of the player (UI spec 1.4) for 时轨之门 playing on 示例源 A, line 1.
    private static func vodLineMenuModel() -> VodLineMenuModel {
        let fixture = vodSeries()
        let title = fixture.data.title
        return VodLineMenuRules.model(title: title, probes: fixture.data.probes, current: fixture.data.chosen, manual: nil, isSwitching: false)
    }

    // MARK: 0.7.0 page states (kept independent of the live store)
    private static let vodPageSamples = [
        "vod-modes-search-first",
        "vod-modes-narrow-640",
        "vod-search-full",
        "vod-search-streaming",
        "vod-search-variant",
        "vod-search-no-results-upcoming",
        "vod-charts",
        "vod-charts-posters",
        "vod-charts-loading",
        "vod-charts-failed",
        "vod-charts-stale",
        "vod-charts-narrow-640",
        "vod-search-results-charts-link",
        "vod-browse-grid",
        "vod-browse-loading",
        "vod-browse-empty",
        "vod-browse-cooldown",
        "vod-browse-error",
        "vod-browse-narrow-640",
        "vod-empty-first",
        "vod-empty-no-usable-sources",
        "vod-empty-first-no-import",
    ]

    static func vodPageFixture(named name: String) -> VodPageFixture? {
        var availability = VodPageAvailability()
        switch name {
        case "vod-modes-search-first", "vod-modes-narrow-640":
            availability.browse = true
            availability.follow = true
            availability.creators = true
            return vodFixture(VodPageData(enabledSourceCount: 3, availability: availability))
        case "vod-search-full":
            availability.browse = true
            availability.follow = true
            let query = "星环战记"  // l10n-ignore
            let data = VodPageData(enabledSourceCount: 3, query: query, phase: .loaded,
                                   results: vodTitles().filter { $0.title.hasPrefix(query) },
                                   failures: [VodSourceFailure(source: vodC, error: .timeout)], queriedSourceCount: 3,
                                   availability: availability)
            return vodFixture(data, draft: data.query)
        case "vod-search-streaming":
            availability.streaming = true
            let data = VodPageData(enabledSourceCount: 5, query: "时", phase: .searching, results: Array(vodTitles().prefix(7)), // l10n-ignore
                                   failures: [VodSourceFailure(source: vodC, error: .timeout)], queriedSourceCount: 5,
                                   searchingSourceCount: 2, availability: availability, answeredSourceCount: 3)
            return vodFixture(data, draft: data.query)
        case "vod-search-variant", "vod-search-results-charts-link":
            availability.variants = name == "vod-search-variant"
            availability.charts = !availability.variants
            let results = vodTitles()
            let variantIDs: Set<String> = availability.variants ? [results[0].id, results[2].id] : []
            let data = VodPageData(enabledSourceCount: 3, query: "时", phase: .loaded, results: results, // l10n-ignore
                                   queriedSourceCount: 3, availability: availability,
                                   hasVariantMatches: !variantIDs.isEmpty, variantTitleIDs: variantIDs)
            return vodFixture(data, draft: data.query)
        case "vod-search-no-results-upcoming":
            availability.follow = true
            availability.upcoming = true
            let data = VodPageData(enabledSourceCount: 3, query: "晴空物语 第二季", phase: .loaded, // l10n-ignore
                                   queriedSourceCount: 3, availability: availability)
            return vodFixture(data, draft: data.query)
        case "vod-empty-first", "vod-empty-no-usable-sources", "vod-empty-first-no-import":
            availability.importSources = name == "vod-empty-first"
            availability.presetPrompt = name == "vod-empty-first"
            return vodFixture(VodPageData(availability: availability, configuredSourceCount: name == "vod-empty-no-usable-sources" ? 2 : 0))
        case "vod-charts", "vod-charts-posters", "vod-charts-loading", "vod-charts-failed", "vod-charts-stale", "vod-charts-narrow-640", "vod-charts-tmdb-consent":
            availability.charts = true
            var fixture = vodFixture(VodPageData(enabledSourceCount: 3, availability: availability))
            fixture.charts = chartFixture(named: name)
            return fixture
        case "vod-browse-grid", "vod-browse-loading", "vod-browse-empty", "vod-browse-cooldown", "vod-browse-error", "vod-browse-narrow-640":
            availability.browse = true
            return browseFixture(named: name, availability: availability)
        default: return nil
        }
    }

    private static func chartFixture(named name: String) -> VodChartsFixture {
        let now = Date(timeIntervalSince1970: 1_797_206_400)
        var fixture = VodChartsFixture(data: VodChartsData(weekday: 3, today: 3, phase: .ready), now: now)
        if name == "vod-charts-loading" {
            fixture.data.phase = .skeleton
        } else if name == "vod-charts-failed" {
            fixture.data.failure = .unavailable
        } else {
            let pictures = name == "vod-charts-posters"
            func cards(_ kind: VodChartKind, count: Int) -> [VodChartCard] {
                vodTitles().prefix(count).enumerated().map { index, title in
                    let id = (kind == .calendar ? 100 : 200) + index
                    var entry = VodChartEntry(id: id, title: title.title, originalTitle: title.title, year: title.year,
                                              weekday: kind == .calendar ? 3 : nil)
                    if pictures {
                        entry.rank = kind == .popular ? index + 1 : nil
                        entry.score = 9.2 - Double(index) / 10
                        entry.posterURL = URL(string: "https://poster.example.invalid/\(id)")
                        fixture.posters[id] = FlayerRenderImages.poster(seed: index + 3, size: NSSize(width: 264, height: 396), playMark: false)
                    }
                    return VodChartsRules.card(from: entry, kind: kind)
                }
            }
            let calendar = cards(.calendar, count: 7)
            let popular = cards(.popular, count: 10)
            fixture.data.calendar = calendar
            fixture.data.popular = popular
            if name == "vod-charts-stale" { fixture.data.failure = .staleCache(fetchedAt: now.addingTimeInterval(-7_200)) }
            if name == "vod-charts-tmdb-consent" { fixture.data.tmdbConsent = .awaitsHomeNotice }
            fixture.data.narrow = name.hasSuffix("-narrow-640")
        }
        return fixture
    }

    private static func browseFixture(named name: String, availability: VodPageAvailability) -> VodPageFixture {
        var sources = VodBrowseRules.sources([vodA, vodB, vodC])
        if name == "vod-browse-narrow-640" {
            sources[0].name = "示例源 A · 周末电影、国产动画、纪录片和家庭节目收藏" // l10n-ignore
        }
        let categories = [VodSourceCategory(id: 1, parentID: nil, name: "动画"), // l10n-ignore
                          VodSourceCategory(id: 2, parentID: 1, name: "国产动画")] // l10n-ignore
        let selection = VodBrowseSelection(sourceID: vodA.id, categoryID: 2, year: 2024, genre: "奇幻") // l10n-ignore
        var browse = VodBrowseData(sources: sources, selection: selection, categories: .loaded(categories),
                                   genres: ["奇幻"], phase: .ready) // l10n-ignore
        switch name {
        case "vod-browse-loading": browse.phase = .skeleton
        case "vod-browse-empty": break
        case "vod-browse-cooldown":
            let now = Date(timeIntervalSince1970: 1_797_206_400)
            let retry = now.addingTimeInterval(10_800)
            browse.sources = VodBrowseRules.sources([vodB, vodC])
            browse.pausedName = vodA.name
            browse.failure = .cooldown(retryAt: retry)
            browse.cooldownDuration = VodBrowseRules.duration(until: retry, now: now)
        case "vod-browse-error":
            browse.failure = VodBrowseRules.failure(for: VodClientError.timeout)
        default:
            let names = vodTitles()
            browse.titles = (0..<18).map { index in
                let title = names[index % names.count].title
                let item = VodOffer(source: vodA, vodID: "vod-page-\(index)", title: title, year: 2024, remarks: nil)
                return VodTitle(id: "m:\(index)", titleKey: "k-\(index)", title: title, year: 2024, offers: [item])
            }
            browse.page = 1
            browse.pageCount = 3
            browse.total = 54
        }
        var fixture = vodFixture(VodPageData(enabledSourceCount: browse.sources.count, availability: availability, mode: .browse,
                                             modeCounts: .browse(total: browse.total)))
        fixture.browse = browse
        for (index, title) in browse.titles.enumerated() {
            fixture.posters[title.id] = FlayerRenderImages.poster(seed: index + 3, size: NSSize(width: 264, height: 396), playMark: false)
        }
        return fixture
    }

    private static let vodPageSurfaces: [FlayerRenderSurface] = vodPageSamples.map { name in
        let size = name.hasSuffix("-narrow-640") ? vodNarrow640 : CGSize(width: 1100, height: 720)
        return FlayerRenderSurface(name: name, group: "vod", size: size) { env in
            guard let fixture = vodPageFixture(named: name) else { throw CocoaError(.fileReadCorruptFile) }
            var built = vodStage(env, fixture)
            built.notes.append("The renderer does not draw AppKit field contents or opened system menus. The mode, result and filter states come from the fixture.")
            if name == "vod-browse-grid" || name == "vod-browse-narrow-640" {
                built.notes.append("18 cards and another page; scroll below the captured viewport for the remaining rows and the Show More button.")
            }
            return built
        }
    }

    // MARK: The page in the room, at the three widths of the design

    enum VodRoomSample: String, CaseIterable {
        case charts, loading, wall, browse, follow, results, sources, error
        var widths: [CGFloat] {
            switch self {
            case .charts, .browse, .follow, .results: [700, 1180, 1600]
            default: [1180]
            }
        }
    }

    static func vodRoomFixture(_ sample: VodRoomSample) -> VodPageFixture {
        var availability = VodPageAvailability()
        availability.charts = true
        availability.browse = true
        availability.follow = true
        availability.upcoming = true
        availability.creators = true
        availability.importSources = true
        switch sample {
        case .charts, .loading, .wall:
            var fixture = vodFixture(VodPageData(enabledSourceCount: 3, availability: availability))
            fixture.charts = chartFixture(named: sample == .loading ? "vod-charts-loading" : "vod-charts-posters")
            fixture.charts?.data.allowsUpcoming = true
            if sample == .wall { fixture.charts?.wall = .popular }
            return fixture
        case .browse: return browseFixture(named: "vod-browse-grid", availability: availability)
        case .error: return browseFixture(named: "vod-browse-error", availability: availability)
        case .follow:
            let list = VodFollowSamples.list
            let updated = list.rows.filter { $0.group == .updated }.count
            var fixture = vodFixture(VodPageData(enabledSourceCount: 3, availability: availability, mode: .follow,
                                                 modeCounts: .follow(series: list.rows.count, updated: updated)))
            fixture.follow = list
            for (index, row) in list.rows.enumerated() { fixture.posters[row.title] = vodPoster(index + 3) }
            return fixture
        case .results:
            let data = VodPageData(enabledSourceCount: 3, query: "时", phase: .loaded, results: vodTitles(), // l10n-ignore
                                   queriedSourceCount: 3, availability: availability)
            return vodFixture(data, draft: data.query, watched: true)
        case .sources: return vodFixture(VodPageData(enabledSourceCount: 0, availability: availability))
        }
    }

    static let vodRoom: [FlayerRenderSurface] = VodRoomSample.allCases.flatMap { sample in
        sample.widths.map { width in
            FlayerRenderSurface(name: "vod-room-\(sample)-\(Int(width))", group: "vod",
                                size: CGSize(width: width, height: width == 1600 ? 1000 : width == 700 ? 600 : 760)) { env in
                vodStage(env, vodRoomFixture(sample))
            }
        }
    }

    static let vod: [FlayerRenderSurface] = vodPageSurfaces + vodRoom + [
        .init(name: "vod-charts-tmdb-consent", group: "vod", size: CGSize(width: 1100, height: 720)) { env in
            guard let fixture = vodPageFixture(named: "vod-charts-tmdb-consent") else { throw CocoaError(.fileReadCorruptFile) }
            var built = vodStage(env, fixture)
            built.notes.append("The renderer does not draw AppKit field contents or opened system menus. The mode, result and filter states come from the fixture.")
            return built
        },
        .init(name: "vod-results-grid", group: "vod", usesWindowSize: true) { env in
            let results = vodTitles()
            let data = VodPageData(enabledSourceCount: 3, query: "时", phase: .loaded, results: results, queriedSourceCount: 3)  // l10n-ignore
            return vodStage(env, vodFixture(data, draft: "时", watched: true))  // l10n-ignore
        },
        .init(name: "vod-results-partial-failure", group: "vod", usesWindowSize: true) { env in
            let results = vodTitles()
            let data = VodPageData(enabledSourceCount: 3, query: "时", phase: .loaded, results: results,  // l10n-ignore
                                   failures: [VodSourceFailure(source: vodC, error: .timeout)], queriedSourceCount: 3)
            return vodStage(env, vodFixture(data, draft: "时", watched: true))  // l10n-ignore
        },
        // The same results as vod-results-grid (spec section 5), in the 640 x 400 window.
        .init(name: "vod-results-narrow-640", group: "vod", size: vodNarrow640) { env in
            let results = vodTitles()
            let data = VodPageData(enabledSourceCount: 3, query: "时", phase: .loaded, results: results, queriedSourceCount: 3)  // l10n-ignore
            return vodStage(env, vodFixture(data, draft: "时", watched: true))  // l10n-ignore
        },
        .init(name: "vod-searching", group: "vod", usesWindowSize: true) { env in
            let data = VodPageData(enabledSourceCount: 3, query: "时", phase: .searching, queriedSourceCount: 3, wait: .skeleton)  // l10n-ignore
            return vodStage(env, vodFixture(data, draft: "时"))  // l10n-ignore
        },
        .init(name: "vod-empty-no-sources", group: "vod", usesWindowSize: true) { env in
            vodStage(env, vodFixture(VodPageData(enabledSourceCount: 0)))
        },
        .init(name: "vod-empty-no-results", group: "vod", usesWindowSize: true) { env in
            let data = VodPageData(enabledSourceCount: 3, query: "雾港的回声 第九季", phase: .loaded, queriedSourceCount: 3)  // l10n-ignore
            return vodStage(env, vodFixture(data, draft: "雾港的回声 第九季"))  // l10n-ignore
        },
        .init(name: "vod-empty-all-failed", group: "vod", usesWindowSize: true) { env in
            let data = VodPageData(enabledSourceCount: 3, query: "时", phase: .loaded,  // l10n-ignore
                                   failures: [vodA, vodB, vodC].map { VodSourceFailure(source: $0, error: .unreachable) }, queriedSourceCount: 3)
            return vodStage(env, vodFixture(data, draft: "时"))  // l10n-ignore
        },
        .init(name: "vod-detail-series", group: "vod", size: vodDetailTall) { env in vodDetailStage(env, vodSeries()) },
        .init(name: "vod-detail-series-700", group: "vod", size: CGSize(width: 700, height: 600)) { env in vodDetailStage(env, vodSeries()) },
        .init(name: "vod-detail-series-120", group: "vod", size: vodDetailTall) { env in vodDetailStage(env, vodSeries120()) },
        .init(name: "vod-detail-film", group: "vod", usesWindowSize: true) { env in vodDetailStage(env, vodFilm()) },
        .init(name: "vod-detail-probing", group: "vod", size: vodDetailTall) { env in vodDetailStage(env, vodProbing()) },
        .init(name: "vod-detail-unavailable", group: "vod", size: vodDetailTall) { env in vodDetailStage(env, vodSeries(unavailable: true)) },
        .init(name: "vod-detail-narrow-640", group: "vod", size: vodNarrow640) { env in vodDetailStage(env, vodSeries()) },
        // Not in the specification's list: at 640 pt the card is still the wide one (the column is 576 pt inside its margins), so the
        // compact card (poster above the title, buttons wrapping) is drawn at a width that is under the 560 pt breakpoint.
        .init(name: "vod-detail-narrow-520", group: "vod", size: vodDetailCompactSize) { env in vodDetailStage(env, vodSeries()) },
        // A pop-up menu cannot be drawn by the image renderer: the picture shows the transport bar with the menu's label.
        .init(name: "player-vod-line-menu", group: "player", usesWindowSize: true, overVideo: true) { env in
            var built = mainStage(env, .playing) { session in
                let identity = VodStableIdentity(titleKey: "3f9a1c7e5b2d4086", episodeNumber: 5, displayName: "episode-5")
                if let existing = session.model.media {
                    session.model.media = FlayerMediaInfo(
                        title: "时轨之门 第 5 集", subtitle: nil, sourceURL: VodURLCodec.encode(identity),  // l10n-ignore
                        isLive: false, isAudioOnly: false, container: existing.container,
                        videoCodec: existing.videoCodec, videoProfile: existing.videoProfile, bitDepth: existing.bitDepth,
                        width: existing.width, height: existing.height, framesPerSecond: existing.framesPerSecond,
                        audioCodec: existing.audioCodec, audioChannels: existing.audioChannels, audioSampleRate: existing.audioSampleRate,
                        bitrate: existing.bitrate, hardwareDecoding: existing.hardwareDecoding, engine: existing.engine, renderer: existing.renderer)
                }
                session.snapshotVodLineMenu = vodLineMenuModel()
            }
            built.notes.append("The pop-up menu itself is not drawn by the image renderer; the label of the transport bar names the source and the line that play. The menu's rows are covered by VodLineMenuTests.")
            return built
        },
    ]

    static func resetVod(_ session: FlayerSession) {}
}
