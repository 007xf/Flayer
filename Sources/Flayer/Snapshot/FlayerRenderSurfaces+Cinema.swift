import AppKit
import SwiftUI

extension FlayerRenderSurfaces {
    static let cinema: [FlayerRenderSurface] = [
        .init(name: "design-shelf", group: "design", size: CGSize(width: 1100, height: 640)) { env in
            env.fixture.apply(.home)
            var built = FlayerRenderBuilt(view: env.host(FlayerShelfGallery().flayerTextScaleRoot()))
            built.notes.append("The shelf with a short row (it does not overflow, so it has no arrows and no fade) and a long row (it overflows: the trailing 60 pt fade, and the page arrows, shown because the pointer is forced over the row). Posters are generated; the titles are invented.")
            return built
        },
        .init(name: "cinema-add-button", group: "cinema", size: CGSize(width: 640, height: 200)) { env in
            env.fixture.apply(.home)
            var built = FlayerRenderBuilt(view: env.host(CinemaAddButtonGallery().flayerTextScaleRoot()))
            built.notes.append("The three states of the detail card's button on the card's dark ground: not in the cinema (plus), in the cinema (check, on), busy (disabled).")
            return built
        },
        .init(name: "cinema-shelves", group: "cinema", size: CGSize(width: 1180, height: 3080)) { env in cinemaStage(env, cinemaInput(withCreator: true)) },
        .init(name: "cinema-more-menu", group: "cinema", size: CGSize(width: 760, height: 320)) { env in
            var narrow = cinemaInput()
            narrow.scanningCount = 1
            let cases: [(name: String, data: CinemaPageData, stopsScan: Bool)] = [
                ("Shelves", CinemaPageData.make(cinemaInput()), false), ("Wall", CinemaPageData.make(cinemaInput(mode: .posterWall)), false),
                ("Full browse", CinemaPageData.make(cinemaInput(mode: .posterWall, fullBrowse: true)), false),
                ("Short row with the search field open, while scanning", CinemaPageData.make(narrow), true)]
            var built = FlayerRenderBuilt(view: env.host(CinemaMoreMenuGallery(cases: cases.map { item in
                .init(name: item.name, sections: CinemaControls.menu(item.data, stopsScan: item.stopsScan, actions: CinemaPageActions()))
            }).flayerTextScaleRoot()))
            built.notes.append("The ⋯ menu of the cinema's top row cannot be opened offscreen: this lists what it holds in four states, drawn from the same entries as the real NSMenu.")
            return built
        },
        .init(name: "cinema-shelves-overflow", group: "cinema", size: CGSize(width: 1180, height: 1010)) { env in
            cinemaStage(env, cinemaOverflowInput(scoped: false))
        },
        .init(name: "cinema-wall-shelf-scope", group: "cinema", size: CGSize(width: 1180, height: 900)) { env in
            cinemaStage(env, cinemaOverflowInput(scoped: true))
        },
        .init(name: "cinema-wall-shelf-scope-narrow-520", group: "cinema", size: CGSize(width: 520, height: 900)) { env in
            cinemaStage(env, cinemaOverflowInput(scoped: true))
        },
        .init(name: "cinema-shelves-narrow-640", group: "cinema", size: CGSize(width: 640, height: 900)) { env in cinemaStage(env, cinemaInput()) },
        .init(name: "cinema-wall", group: "cinema", size: CGSize(width: 1180, height: 900)) { env in
            var input = cinemaInput(mode: .posterWall, count: 24)
            input.openingTitleID = input.allTitles[5].id
            return cinemaStage(env, input, hovered: cinemaNames[1])
        },
        .init(name: "cinema-wall-filtered", group: "cinema") { env in
            var input = cinemaInput()
            input.state.filter.category = .series
            input.state.unwatchedOnly = true
            input.filteredTitles = input.allTitles.filter { $0.category == .series && $0.watchProgress == nil }
            return cinemaStage(env, input)
        },
        .init(name: "cinema-full-browse", group: "cinema", size: CGSize(width: 1440, height: 900)) { env in
            var built = cinemaStage(env, cinemaInput(mode: .posterWall, fullBrowse: true, count: 24))
            built.notes.append("Full browse: the sidebar is hidden by the session, which a render cannot do; this shows the page in it (the segment is gone, the exit button shows).")
            return built
        },
        .init(name: "cinema-scanning", group: "cinema") { env in
            var input = cinemaInput()
            input.scanningCount = 2
            return cinemaStage(env, input)
        },
        .init(name: "cinema-notices", group: "cinema") { env in
            var input = cinemaInput()
            let volume = FL("备份盘")
            input.lastError = FL("请连接磁盘“\(verbatim: volume)”")
            input.lastNotice = FL("已添加到影院")
            input.hasLoadedOnce = true
            input.sources[1].isOnline = false
            input.sources[1].kind = .webDAV
            return cinemaStage(env, input)
        },
        .init(name: "cinema-scan-notice", group: "cinema", usesWindowSize: true) { env in
            var input = cinemaInput()
            input.scanReport = cinemaScanReport("src-c")
            return cinemaStage(env, input)
        },
        .init(name: "cinema-loading", group: "cinema") { env in
            var input = cinemaInput()
            input.hasLoadedOnce = false
            return cinemaStage(env, input)
        },
        .init(name: "cinema-empty-no-sources", group: "cinema") { env in
            var input = CinemaPageInput(hasLoadedOnce: true)
            input.sources = []
            return cinemaStage(env, input)
        },
        .init(name: "cinema-empty-scanning", group: "cinema") { env in
            var input = CinemaPageInput(hasLoadedOnce: true, sources: cinemaSources())
            input.scanningCount = 2
            return cinemaStage(env, input)
        },
        .init(name: "cinema-empty-offline", group: "cinema") { env in
            var sources = cinemaSources()
            for index in sources.indices { sources[index].isOnline = false }
            return cinemaStage(env, CinemaPageInput(hasLoadedOnce: true, sources: sources))
        },
        .init(name: "cinema-empty-no-titles", group: "cinema") { env in
            cinemaStage(env, CinemaPageInput(hasLoadedOnce: true, sources: cinemaSources()))
        },
        .init(name: "cinema-empty-no-match", group: "cinema") { env in
            var input = cinemaInput(mode: .posterWall)
            input.state.filter.query = "没有这部"  // l10n-ignore
            input.filteredTitles = []
            return cinemaStage(env, input, search: "没有这部")  // l10n-ignore
        },
        .init(name: "cinema-empty-error", group: "cinema") { env in
            cinemaStage(env, CinemaPageInput(hasLoadedOnce: false, lastError: CinemaError.invalidRecord.localizedDescription))
        },
        .init(name: "cinema-search-narrow", group: "cinema", size: CGSize(width: 640, height: 720)) { env in
            var input = cinemaInput(mode: .posterWall)
            input.state.filter.query = "星"  // l10n-ignore
            input.filteredTitles = input.allTitles.filter { $0.title.contains(input.state.filter.query) }
            return cinemaStage(env, input, search: input.state.filter.query)
        },
        .init(name: "cinema-shelves-creator-off", group: "cinema", size: CGSize(width: 1180, height: 3080)) { env in
            var input = cinemaInput(withCreator: true)
            input.creatorOn = false
            var built = cinemaStage(env, input)
            built.notes.append("The fixture holds a creator's video and a creator shelf; with the creator switch off neither shows.")
            return built
        },
        .init(name: "cinema-sources", group: "cinema") { env in
            cinemaSourcesDialog(env, CinemaSourcesData.make(sources: cinemaDialogSources(), summaries: cinemaDialogSummaries(), titles: cinemaTitles(), scanning: ["src-c"],
                                                          excluded: [], drives: [], organizerOn: true, isLoaded: true, page: .list, tab: .sources,
                                                          isAdding: false, error: nil, now: cinemaNow))
        },
        .init(name: "cinema-sources-scan-report", group: "cinema") { env in
            cinemaSourcesDialog(env, CinemaSourcesData.make(sources: cinemaDialogSources(), summaries: cinemaDialogSummaries(), reports: ["src-d": cinemaScanReport("src-d")],
                                                          titles: cinemaTitles(), scanning: [], excluded: [], drives: [], organizerOn: true, isLoaded: true,
                                                          page: .list, tab: .sources, isAdding: false, error: nil, now: cinemaNow))
        },
        .init(name: "cinema-sources-empty", group: "cinema") { env in
            cinemaSourcesDialog(env, CinemaSourcesData.make(sources: [], summaries: [:], titles: [], scanning: [], excluded: [], drives: [], organizerOn: false,
                                                          isLoaded: true, page: .list, tab: .sources, isAdding: false, error: nil))
        },
        .init(name: "cinema-sources-error", group: "cinema") { env in
            let reason = FL("文件夹不可读")
            return cinemaSourcesDialog(env, CinemaSourcesData.make(sources: cinemaSources(), summaries: cinemaSummaries(), titles: cinemaTitles(), scanning: ["src-b"],
                                                                 excluded: [], drives: [], organizerOn: true, isLoaded: true, page: .list, tab: .sources,
                                                                 isAdding: false, error: FL("无法添加这个来源：\(verbatim: reason)"), now: cinemaNow))
        },
        .init(name: "cinema-sources-remove-confirm", group: "cinema") { env in
            cinemaSourcesDialog(env, CinemaSourcesData.make(sources: cinemaSources(), summaries: [:], titles: [], scanning: [], excluded: [], drives: [],
                                                          organizerOn: false, isLoaded: true, page: .confirmRemove(cinemaSources()[0]), tab: .sources,
                                                          isAdding: false, error: nil))
        },
        .init(name: "cinema-sources-removed", group: "cinema") { env in
            cinemaSourcesDialog(env, CinemaSourcesData.make(sources: cinemaSources(), summaries: cinemaSummaries(), titles: cinemaTitles(), scanning: [],
                                                          excluded: cinemaExcluded(), drives: [], organizerOn: false, isLoaded: true, page: .list,
                                                          tab: .removed, isAdding: false, error: nil, now: cinemaNow))
        },
        .init(name: "cinema-sources-removed-empty", group: "cinema") { env in
            cinemaSourcesDialog(env, CinemaSourcesData.make(sources: cinemaSources(), summaries: cinemaSummaries(), titles: cinemaTitles(), scanning: [],
                                                          excluded: [], drives: [], organizerOn: false, isLoaded: true, page: .list, tab: .removed,
                                                          isAdding: false, error: nil, now: cinemaNow))
        },
        .init(name: "cinema-sources-drive-menu", group: "cinema") { env in
            var built = cinemaSourcesDialog(env, CinemaSourcesData.make(sources: cinemaSources(), summaries: cinemaSummaries(), titles: cinemaTitles(), scanning: [],
                                                                       excluded: [], drives: cinemaDrives(), organizerOn: false, isLoaded: true, page: .list,
                                                                       tab: .sources, isAdding: false, error: nil, now: cinemaNow))
            built.notes.append("The 添加网盘 menu is a system menu and cannot be drawn into a picture. Its items: 示例网盘（WebDAV）, 示例云盘（已添加）with a check and disabled, a divider, 打开 NAS 与媒体库…. With no drive connected the only enabled item is 打开 NAS 与媒体库….") // l10n-ignore
            return built
        },
        .init(name: "cinema-detail-file", group: "cinema") { env in cinemaDetailStage(env, cinemaDetailFile(), art: 2) },
        .init(name: "cinema-detail-series", group: "cinema") { env in
            var fixture = cinemaDetailFixture(cinemaDetailSeries(), art: 5)
            if let home = fixture.data.detail.homeTitle { fixture.titleFixture = FlayerRenderDetail.fixture(.series, title: home) }
            return cinemaDetailStage(env, fixture)
        },
        .init(name: "cinema-detail-offline", group: "cinema") { env in cinemaDetailStage(env, cinemaDetailOffline(), art: 4) },
        .init(name: "cinema-detail-vod", group: "cinema") { env in cinemaDetailStage(env, cinemaDetailVod(.ready), art: 3) },
        .init(name: "cinema-detail-vod-loading", group: "cinema") { env in cinemaDetailStage(env, cinemaDetailVod(.loading), art: 3) },
        .init(name: "cinema-detail-vod-failed", group: "cinema") { env in cinemaDetailStage(env, cinemaDetailVod(.failed), art: 3) },
        .init(name: "cinema-detail-creator", group: "cinema") { env in cinemaDetailStage(env, cinemaDetailCreator(), art: 6) },
        .init(name: "cinema-detail-narrow-560", group: "cinema", size: CGSize(width: 560, height: 900)) { env in cinemaDetailStage(env, cinemaDetailFile(), art: 2) },
        .init(name: "cinema-detail-poster-failed", group: "cinema") { env in
            var fixture = cinemaDetailFile()
            cinemaDetailSetLookup(&fixture, phase: .failed)
            return cinemaDetailStage(env, fixture, art: 2)
        },
        .init(name: "cinema-detail-poster-requested", group: "cinema") { env in
            var fixture = cinemaDetailFile()
            cinemaDetailSetLookup(&fixture, phase: .requested)
            return cinemaDetailStage(env, fixture, art: 2)
        },
        .init(name: "cinema-detail-menu", group: "cinema") { env in
            var fixture = cinemaDetailFile()
            cinemaDetailSetLookup(&fixture, phase: .failed)
            var built = cinemaDetailStage(env, fixture, art: 2)
            let menu = CinemaDetailRules.menu(title: fixture.data.title, copies: fixture.data.detail.sourceCopies, historyOn: true, lookup: .failed)
            let lines = CinemaDetailRules.menuSections(menu, copies: fixture.data.detail.sourceCopies, actions: CinemaDetailActions()).map { section in
                section.map { item in item.submenu.map { "\(item.title) > " + $0.map(\.title).joined(separator: " / ") } ?? item.title }.joined(separator: "; ")
            }
            built.notes.append("The ⋯ menu is a system menu and cannot be drawn into a picture. Its blocks, in order: " + lines.joined(separator: " | "))
            return built
        },
        .init(name: "cinema-remove-confirm", group: "cinema") { env in
            let prompt = CinemaAddRules.removalPrompt(name: cinemaNames[1], isSource: false)
            return dialog(env) {
                FlayerDialogFrame(title: prompt.title, symbol: prompt.symbol, message: prompt.message, confirmTitle: prompt.confirmTitle, isDestructive: true,
                                  onCancel: {}, onConfirm: {}) { EmptyView() }
            }
        },
        .init(name: "cinema-tags-dialog", group: "cinema") { env in
            dialog(env) { CinemaTagsForm(current: ["周末重温", "收藏"], onCancel: {}, onSave: { _ in }) }  // l10n-ignore
        },
    ]

    // MARK: Fixtures

    private static let cinemaNames = ["时轨之门", "星环战记", "晴空物语", "雾港的回声"] // l10n-ignore
    private static let cinemaNow = Date(timeIntervalSinceReferenceDate: 784_000_000)

    private static func cinemaSources() -> [CinemaSource] {
        [CinemaSource(id: "src-a", kind: .localFolder, name: "示例影片", path: "/示例/影片"), // l10n-ignore
         CinemaSource(id: "src-b", kind: .removableVolume, name: "示例磁盘", path: "/影片", volumeName: "示例磁盘"), // l10n-ignore
         CinemaSource(id: "src-c", kind: .webDAV, name: "示例网盘", path: "/")] // l10n-ignore
    }

    private static func cinemaSummaries() -> [String: CinemaSourceScanSummary] {
        ["src-a": CinemaSourceScanSummary(entryCount: 12, lastScannedAt: cinemaNow.addingTimeInterval(-7200), lastError: nil),
         "src-b": CinemaSourceScanSummary(entryCount: 3, lastScannedAt: cinemaNow.addingTimeInterval(-86400), lastError: FL("磁盘读取超时")),
         "src-c": CinemaSourceScanSummary(entryCount: 0, lastScannedAt: nil, lastError: nil)]
    }

    private static func cinemaScanReport(_ sourceID: String) -> CinemaScanReport {
        CinemaScanReport(sourceID: sourceID, sourceName: "示例网盘", outcome: .partial, missedFolders: 3, reasons: [.timedOut: 3], keptEntries: 5, finishedAt: cinemaNow) // l10n-ignore
    }

    private static func cinemaDrives() -> [CinemaConnectableDrive] {
        [CinemaConnectableDrive(id: "d1", displayName: "示例网盘", kind: .webDAV, rootURL: URL(fileURLWithPath: "/"), isAlreadyAdded: false), // l10n-ignore
         CinemaConnectableDrive(id: "d2", displayName: "示例云盘", kind: .oneDrive, rootURL: URL(fileURLWithPath: "/"), isAlreadyAdded: true)] // l10n-ignore
    }

    /// The list's four rows: an online folder, an unplugged disk, a drive that is scanning, a drive with an error.
    private static func cinemaDialogSources() -> [CinemaSource] {
        [CinemaSource(id: "src-a", kind: .localFolder, name: "示例影片", path: "/示例/影片"), // l10n-ignore
         CinemaSource(id: "src-b", kind: .removableVolume, name: "示例磁盘", path: "/影片", volumeName: "示例磁盘", isOnline: false), // l10n-ignore
         CinemaSource(id: "src-c", kind: .quarkFS, name: "示例云盘", path: "/"), // l10n-ignore
         CinemaSource(id: "src-d", kind: .webDAV, name: "示例网盘", path: "/")] // l10n-ignore
    }

    private static func cinemaDialogSummaries() -> [String: CinemaSourceScanSummary] {
        ["src-a": CinemaSourceScanSummary(entryCount: 12, lastScannedAt: cinemaNow.addingTimeInterval(-7200), lastError: nil),
         "src-b": CinemaSourceScanSummary(entryCount: 3, lastScannedAt: cinemaNow.addingTimeInterval(-86400), lastError: nil),
         "src-c": CinemaSourceScanSummary(entryCount: 0, lastScannedAt: nil, lastError: nil),
         "src-d": CinemaSourceScanSummary(entryCount: 0, lastScannedAt: cinemaNow.addingTimeInterval(-3600), lastError: FL("连接超时"))]
    }

    /// Three removed groups: a film, a film with two files, and a series of 24 files.
    private static func cinemaExcluded() -> [CinemaEntry] {
        var entries = [CinemaEntry(id: "x0", sourceID: "src-a", title: cinemaNames[0], year: 2021, category: .movie, addedAt: cinemaNow.addingTimeInterval(-300)),
                       CinemaEntry(id: "x1", sourceID: "src-a", title: cinemaNames[2], year: 2023, category: .movie, addedAt: cinemaNow.addingTimeInterval(-200)),
                       CinemaEntry(id: "x2", sourceID: "src-a", title: cinemaNames[2], year: 2023, category: .movie, addedAt: cinemaNow.addingTimeInterval(-200))]
        entries += (1...24).map { (number: Int) -> CinemaEntry in
            CinemaEntry(id: "xs\(number)", sourceID: "src-b", title: cinemaNames[3], year: 2024, season: 1, episode: number, category: .series, addedAt: cinemaNow.addingTimeInterval(-100))
        }
        return entries
    }

    /// `count` synthetic titles: the four invented names in turn (a repeat carries a number), a progress on the first, a finished one, a
    /// pinned pair, one whose disk is unplugged and, from a fifth title on, one that is unavailable.
    private static func cinemaTitles(count: Int = 4) -> [CinemaTitle] {
        let categories: [CinemaMediaCategory] = [.movie, .series, .movie, .anime]
        return (0..<count).map { index in
            let base = index % 4
            let name = index < 4 ? cinemaNames[base] : "\(cinemaNames[base]) \(index / 4 + 1)"
            let progress: Double? = index == 0 ? 0.4 : (index == 2 ? 1 : nil)
            var entry = CinemaEntry(id: "e\(index)", sourceID: base == 3 ? "src-b" : "src-a", title: name, category: categories[base], watchProgress: progress)
            if index == 3 { entry.availability = .offlineVolume(volumeName: "示例磁盘") } // l10n-ignore
            if index == 4 { entry.availability = .unavailable }
            return CinemaTitle(id: "t\(index)", title: name, year: 2021 + index % 8, category: categories[base], genres: base == 0 ? ["878"] : [], entries: [entry],
                               isPinned: index == 1 || index == 5, watchProgress: progress, addedAt: cinemaNow.addingTimeInterval(Double(-index) * 3600))
        }
    }

    private static func cinemaCreatorTitle() -> CinemaTitle {
        let creator = CinemaCreatorSnapshot(feedID: UUID(uuidString: "00000000-0000-0000-0000-000000000001")!, feedName: "示例频道", itemID: "item-1", // l10n-ignore
                                            title: "雾港的回声 · 幕后", date: cinemaNow, hasMedia: true, canOpenOriginal: true) // l10n-ignore
        return CinemaTitle(id: "tc", title: creator.title, category: .creatorVideo, entries: [CinemaEntry(id: "c1", title: creator.title, creator: creator)], addedAt: cinemaNow)
    }

    /// The synthetic page: `count` titles, three hero items (the first with progress), six shelves and, on request, a creator's video with its shelf.
    private static func cinemaInput(mode: CinemaDisplayMode = .shelves, fullBrowse: Bool = false, count: Int = 12, withCreator: Bool = false) -> CinemaPageInput {
        var titles = cinemaTitles(count: count)
        let creator = cinemaCreatorTitle()
        var shelfTitles = titles
        if withCreator { titles.append(creator) }
        var input = CinemaPageInput(hasLoadedOnce: true, sources: cinemaSources(), allTitles: titles, filteredTitles: titles)
        input.hero = shelfTitles.prefix(3).map { CinemaHeroItem(title: $0) }
        shelfTitles = Array(shelfTitles.prefix(12))
        let genre = FL("科幻")
        input.shelves = [CinemaShelf(id: "continue", title: FL("继续观看"), titles: [shelfTitles[0]], kind: .continueWatching),
                         CinemaShelf(id: "myList", title: FL("我的片单"), titles: shelfTitles.filter(\.inMyList), kind: .myList),
                         CinemaShelf(id: "recent", title: FL("最近添加"), titles: shelfTitles, kind: .recentlyAdded),
                         CinemaShelf(id: "movies", title: FL("电影", context: "films"), titles: shelfTitles.filter { $0.category == .movie }, kind: .movies),
                         CinemaShelf(id: "series", title: CinemaMediaCategory.series.shelfTitle, titles: shelfTitles.filter { $0.category == .series }, kind: .series),
                         CinemaShelf(id: "genre-878", title: genre, titles: shelfTitles.filter { $0.genres.contains("878") }, kind: .genre(id: "878", name: genre))]
        if withCreator { input.shelves.append(CinemaShelf(id: "creatorPicks", title: FL("创作者精选"), titles: [creator], kind: .creatorPicks)) }
        input.displayMode = mode
        input.fullBrowse = fullBrowse
        return input
    }

    /// The same synthetic catalog before and after the real Continue Watching shelf jump.
    private static func cinemaOverflowInput(scoped: Bool) -> CinemaPageInput {
        var entries: [CinemaEntry] = (0..<60).map { i in
            let name = "\(cinemaNames[i % cinemaNames.count]) \(i + 1)"
            let id = "overflow-\(i)"
            let snapshot = CinemaVODSnapshot(titleKey: id, title: name, isFilm: true)
            return CinemaEntry(id: id, title: name, isFilm: true, vod: snapshot, addedAt: cinemaNow.addingTimeInterval(Double(i)),
                               watchProgress: 0.4, lastPlayedAt: cinemaNow.addingTimeInterval(Double(-i)))
        }
        entries.append(CinemaEntry(id: "not-in-scope", title: cinemaNames[0], isFilm: true, addedAt: cinemaNow))
        let snapshot = CinemaCatalogBuilder.build(CinemaCatalogInput(entries: entries))
        var input = CinemaPageInput(hasLoadedOnce: true, allTitles: snapshot.allTitles, filteredTitles: snapshot.allTitles,
                                    shelves: snapshot.shelves.filter { $0.kind == .continueWatching || $0.kind == .vodPicks })
        if scoped, let jump = CinemaPageRules.jump(for: .continueWatching) {
            input.state = CinemaPageRules.apply(jump, to: input.state).state
            input.filteredTitles = CinemaCatalogBuilder.filtered(snapshot.allTitles, by: input.state.filter, shelfScope: input.state.shelfScope)
        }
        return input
    }

    private static func cinemaStage(_ env: FlayerRenderEnv, _ input: CinemaPageInput, search: String = "", hovered: String? = nil) -> FlayerRenderBuilt {
        var input = input
        input.isNarrow = env.size.width < 760
        var fixture = CinemaPageFixture(data: CinemaPageData.make(input), searchText: search)
        for (index, title) in input.allTitles.enumerated() {
            fixture.images[title.id] = FlayerRenderImages.poster(seed: index + 2, size: NSSize(width: 300, height: 450), playMark: false)
        }
        if let hovered, let id = input.allTitles.first(where: { $0.title == hovered })?.id { fixture.hoveredTitleID = id }
        var built = homeStage(env, .many) { session in
            FlayerPreferencesStore.shared.value.vodEnabled = true
            FlayerPreferencesStore.shared.value.cinemaEnabled = true
            session.snapshotCinema = fixture
            session.ui.navigation.select(.cinema)
        }
        built.notes.append("Synthetic titles only (the four invented names); the page is a fixture, the service is never built.")
        return built
    }

    private static func cinemaSourcesDialog(_ env: FlayerRenderEnv, _ data: CinemaSourcesData) -> FlayerRenderBuilt {
        dialog(env, width: FlayerMetrics.cinemaSourcesDialogWidth) {
            CinemaSourcesDialogBody(data: data, skeletonShown: true, actions: CinemaSourcesActions())
        }
    }

    // MARK: Detail fixtures

    private static func cinemaDetailEntry(_ id: String, _ name: String, source: String, path: String, episode: Int? = nil, progress: Double? = nil,
                                          height: Int = 2160, offline: String? = nil) -> CinemaEntry {
        var entry = CinemaEntry(id: id, sourceID: source, title: name, year: 2021, episode: episode, isFilm: episode == nil, isAvailable: true,
                                watchProgress: progress, stableURL: URL(fileURLWithPath: path), duration: 7200,
                                resumePosition: progress.map { $0 * 7200 } ?? 0, videoHeight: height, hasHDR: height >= 2160)
        if let offline { entry.availability = .offlineVolume(volumeName: offline) }
        return entry
    }

    private static func cinemaDetailFixture(_ built: (title: CinemaTitle, detail: CinemaTitleDetail), art: Int) -> CinemaDetailFixture {
        let image = FlayerRenderImages.poster(seed: art, size: NSSize(width: 600, height: 900), playMark: false)
        return CinemaDetailFixture(data: CinemaDetailData(title: built.title, detail: built.detail), art: HomeArt(image: image, backdrop: image))
    }

    private static func cinemaDetailStage(_ env: FlayerRenderEnv, _ built: (title: CinemaTitle, detail: CinemaTitleDetail), art: Int) -> FlayerRenderBuilt {
        cinemaDetailStage(env, cinemaDetailFixture(built, art: art))
    }

    private static func cinemaDetailStage(_ env: FlayerRenderEnv, _ fixture: CinemaDetailFixture, art: Int = 0) -> FlayerRenderBuilt {
        var built = homeStage(env, .many) { session in
            FlayerPreferencesStore.shared.value.vodEnabled = true
            FlayerPreferencesStore.shared.value.cinemaEnabled = true
            session.snapshotCinemaDetail = fixture
            session.ui.navigation.select(.cinema)
        }
        built.notes.append("Synthetic title (the invented names); the layer is a fixture, the service is never built.")
        return built
    }

    private static func cinemaDetailFile() -> CinemaDetailFixture {
        let first = cinemaDetailEntry("f1", cinemaNames[0], source: "src-a", path: "/示例/影片/时轨之门/时轨之门.2021.2160p.mkv", progress: 0.4) // l10n-ignore
        let second = cinemaDetailEntry("f2", cinemaNames[0], source: "src-b", path: "/Volumes/示例磁盘/时轨之门.1080p.mkv", height: 1080, offline: "示例磁盘") // l10n-ignore
        let title = CinemaTitle(id: "d0", title: cinemaNames[0], year: 2021, category: .movie, genres: ["878", "9648"], entries: [first, second], primaryEntryID: "f1",
                                overview: "时轨之门每隔七年开启一次，守门人在两段时间之间做出选择。", // l10n-ignore
                                isPinned: true, tags: ["周末重温", "收藏"], watchProgress: 0.4, addedAt: cinemaNow) // l10n-ignore
        var fixture = cinemaDetailFixture((title, CinemaDetailService().detail(for: title, sources: cinemaSources())), art: 2)
        if let home = fixture.data.detail.homeTitle { fixture.titleFixture = FlayerRenderDetail.fixture(.film, title: home) }
        return fixture
    }

    private static func cinemaDetailSetLookup(_ fixture: inout CinemaDetailFixture, phase: CinemaLookupPhase) {
        fixture.data.posterNote = CinemaDetailRules.posterNote(origin: .some(.localImage), lookup: .failed(cinemaNow))
        fixture.data.lookup = phase
    }

    private static func cinemaDetailSeries() -> (title: CinemaTitle, detail: CinemaTitleDetail) {
        let entries = (1...12).map { number in
            cinemaDetailEntry("s\(number)", cinemaNames[1], source: "src-a", path: "/示例/影片/星环战记/S01E\(number).mkv", episode: number, progress: number == 4 ? 0.4 : nil) // l10n-ignore
        }
        let title = CinemaTitle(id: "d1", title: cinemaNames[1], year: 2022, category: .series, genres: ["10765"], entries: entries, primaryEntryID: "s4",
                                overview: "星环舰队在边境遭遇无法解释的信号。", tags: [], watchProgress: 0.4, addedAt: cinemaNow) // l10n-ignore
        return (title, CinemaDetailService().detail(for: title, sources: cinemaSources()))
    }

    private static func cinemaDetailOffline() -> (title: CinemaTitle, detail: CinemaTitleDetail) {
        let entries = (1...3).map { (number: Int) -> CinemaEntry in
            cinemaDetailEntry("o\(number)", cinemaNames[3], source: "src-b", path: "/Volumes/示例磁盘/雾港的回声/S01E\(number).mkv", episode: number, offline: "示例磁盘") // l10n-ignore
        }
        let title = CinemaTitle(id: "d3", title: cinemaNames[3], year: 2024, category: .series, entries: entries, overview: "港口小镇里，每一段回声都对应一段旧事。", addedAt: cinemaNow) // l10n-ignore
        return (title, CinemaDetailService().detail(for: title, sources: cinemaSources()))
    }

    private enum VodScene { case ready, loading, failed }

    private static func cinemaDetailVod(_ scene: VodScene) -> (title: CinemaTitle, detail: CinemaTitleDetail) {
        let snapshot = CinemaVODSnapshot(titleKey: "vod-1", title: cinemaNames[2], year: 2023, isFilm: false, overview: "晴空下的小镇，每一集都是一个新的故事。", // l10n-ignore
                                         remarks: "更新至24集", typeName: "剧集", area: "示例地区", actors: "示例演员甲 / 示例演员乙", director: "示例导演", // l10n-ignore
                                         preferredSourceName: "示例影视源", vodID: "1", episodeCount: 24) // l10n-ignore
        let entry = CinemaEntry(id: "v1", title: cinemaNames[2], year: 2023, vod: snapshot)
        let title = CinemaTitle(id: "d2", title: cinemaNames[2], year: 2023, category: .series, entries: [entry], overview: snapshot.overview, addedAt: cinemaNow)
        let base = CinemaDetailService().detail(for: title, sources: cinemaSources())
        var live: VodTitle?
        if scene == .ready {
            let source = VodSource(name: "示例影视源", baseURL: URL(string: "https://example.invalid")!) // l10n-ignore
            let episodes = (1...24).map { VodEpisode(number: $0, label: "第\($0)集", streamURL: URL(string: "https://example.invalid/\($0).m3u8")!) } // l10n-ignore
            let offer = VodOffer(source: source, vodID: "1", title: cinemaNames[2], year: 2023, area: "示例地区", actors: "示例演员甲 / 示例演员乙", director: "示例导演", // l10n-ignore
                                 lines: [VodPlayLine(index: 0, name: "线路一", episodes: episodes)], detailLoaded: true) // l10n-ignore
            live = VodTitle(id: "vod-1", titleKey: "vod-1", title: cinemaNames[2], year: 2023, offers: [offer])
        }
        let state = CinemaVodDetailState(snapshot: snapshot, liveTitle: live, isVodEnabled: true, isLoading: scene == .loading)
        let detail = CinemaTitleDetail(title: base.title, homeTitle: nil, sourceCopies: base.sourceCopies, episodes: [], memberFilms: [], vodDetail: state,
                                       creatorDetail: nil, overview: base.overview, badges: [], genres: [], genreNames: [], categoryDisplayName: base.categoryDisplayName)
        return (title, detail)
    }

    private static func cinemaDetailCreator() -> (title: CinemaTitle, detail: CinemaTitleDetail) {
        let creator = CinemaCreatorSnapshot(feedID: UUID(uuidString: "00000000-0000-0000-0000-000000000001")!, feedName: "示例频道", itemID: "item-1", // l10n-ignore
                                            title: "雾港的回声 · 幕后", date: cinemaNow, hasMedia: true, canOpenOriginal: true) // l10n-ignore
        let entry = CinemaEntry(id: "c1", title: creator.title, creator: creator)
        let title = CinemaTitle(id: "d4", title: creator.title, category: .creatorVideo, entries: [entry], addedAt: cinemaNow)
        return (title, CinemaDetailService().detail(for: title, sources: cinemaSources()))
    }

    static func resetCinema(_ session: FlayerSession) {
        session.snapshotCinema = nil
        session.snapshotCinemaDetail = nil
    }
}

/// A shelf in each of its two shapes.
private struct FlayerShelfGallery: View {
    private struct Tile: Identifiable { let id: Int; let title: String; let image: NSImage }

    private func tiles(_ count: Int) -> [Tile] {
        let names = ["时轨之门", "星环战记", "晴空物语", "雾港的回声"] // l10n-ignore
        return (0..<count).map { Tile(id: $0, title: names[$0 % names.count], image: FlayerRenderImages.poster(seed: $0 + 2, size: NSSize(width: 300, height: 450), playMark: false)) }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: FlayerSpace.xxl) {
            FlayerShelf(title: FL("继续观看"), count: FL("\(3) 部"), items: tiles(3), itemWidth: 150) { tile in
                FlayerPosterTile(title: tile.title, caption: "2024", image: tile.image, progress: tile.id == 0 ? 0.4 : nil) {}
            }
            FlayerShelf(title: FL("最近添加"), count: FL("\(12) 部"), trailing: FlayerShelfTrailing(title: FL("显示全部")) {}, items: tiles(12), itemWidth: 150) { tile in
                FlayerPosterTile(title: tile.title, caption: "2023", image: tile.image) {}
            }
            .environment(\.flayerHoverOverride, true)
        }
        .padding(FlayerSpace.xxl)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(FlayerPalette.Surface.background)
    }
}

/// The add button on the detail card's ground.
private struct CinemaAddButtonGallery: View {
    var body: some View {
        HStack(spacing: FlayerSpace.xxl) {
            CinemaAddButton(isInCinema: false) {}
            CinemaAddButton(isInCinema: true) {}
            CinemaAddButton(isInCinema: false, isBusy: true) {}
        }
        .padding(FlayerSpace.xxl)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Image(nsImage: FlayerRenderImages.poster(seed: 5, size: NSSize(width: 640, height: 200), playMark: false)).resizable())
        .flayerFamilyRoot(.onVideo)
    }
}

/// What the ⋯ menu of the cinema holds, as stand-ins for the system's menus.
private struct CinemaMoreMenuGallery: View {
    struct Case: Identifiable {
        let name: String
        let sections: [[HomeMenuAnchor.MenuItem]]
        var id: String { name }
    }

    let cases: [Case]

    var body: some View {
        HStack(alignment: .top, spacing: FlayerSpace.lg) {
            ForEach(cases) { item in
                VStack(alignment: .leading, spacing: FlayerSpace.sm) {
                    Text(item.name).flayerFont(.eyebrow).foregroundStyle(FlayerPalette.textTertiary).lineLimit(3, reservesSpace: true)
                    VStack(alignment: .leading, spacing: 0) {
                        ForEach(Array(item.sections.enumerated()), id: \.offset) { index, section in
                            if index > 0 { Rectangle().fill(FlayerPalette.hairline).frame(height: 1).padding(.vertical, FlayerSpace.xs) }
                            ForEach(Array(section.enumerated()), id: \.offset) { _, entry in
                                HStack(spacing: FlayerSpace.sm) {
                                    Image(systemName: "checkmark").font(.flayerGlyph(FlayerGlyph.sm, weight: .semibold)).opacity(entry.isChecked ? 1 : 0)
                                    Text(entry.title).flayerFont(.rowLabel)
                                }
                                .foregroundStyle(FlayerPalette.textPrimary)
                                .padding(.horizontal, FlayerSpace.sm).frame(height: FlayerMetrics.sidebarRowHeight - FlayerSpace.sm)
                            }
                        }
                    }
                    .padding(FlayerSpace.xs)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(RoundedRectangle(cornerRadius: FlayerRadius.md, style: .continuous).fill(FlayerPalette.raised))
                    .overlay(RoundedRectangle(cornerRadius: FlayerRadius.md, style: .continuous).strokeBorder(FlayerPalette.hairline))
                }
            }
        }
        .padding(FlayerSpace.xl)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(FlayerPalette.Surface.background)
    }
}
