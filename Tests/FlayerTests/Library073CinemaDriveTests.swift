import AppKit
import SwiftUI
import Testing
@testable import Flayer

/// In-memory fixtures; offscreen windows never order front or open a file, service or account.
@Suite("Library 073: Cinema and drives", .serialized)
@MainActor struct Library073CinemaDriveTests {
    private final class Measurements { var frames: [String: CGRect] = [:] }

    private func hosted<V: View, R>(_ content: V, width: CGFloat, height: CGFloat,
                                    inspect: (NSView) throws -> R) rethrows -> R {
        _ = NSApplication.shared
        let view = content.frame(width: width, height: height, alignment: .topLeading)
            .background(Color.white).coordinateSpace(name: "flayerLayoutProbe")
            .environment(\.colorScheme, .light).environment(\.flayerTextScale, 1)
            .environment(\.flayerHoverOverride, false)
            .environment(\.flayerAccessibility, .init(reduceMotion: true, reduceTransparency: true, increaseContrast: false))
        let host = NSHostingView(rootView: view)
        host.frame = CGRect(x: 0, y: 0, width: width, height: height)
        let window = NSWindow(contentRect: host.frame, styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.appearance = NSAppearance(named: .aqua)
        window.contentView = host
        defer { window.contentView = nil; window.close() }
        settle(host)
        return try inspect(host)
    }

    private func settle(_ host: NSView) {
        for _ in 0..<3 {
            host.layoutSubtreeIfNeeded()
            host.window?.displayIfNeeded()
            _ = RunLoop.main.run(mode: .default, before: .distantPast)
        }
    }

    private func measured<V: View>(_ content: V, width: CGFloat, height: CGFloat) -> [String: CGRect] {
        let result = Measurements()
        hosted(content.environment(\.flayerLayoutProbe) { result.frames[$0] = $1 }, width: width, height: height) { _ in }
        return result.frames
    }

    private func title(_ name: String = "时轨之门", availability: CinemaAvailability = .available, progress: Double? = nil) -> CinemaTitle { // l10n-ignore
        var entry = CinemaEntry(id: name, title: name, isFilm: true)
        entry.availability = availability
        return CinemaTitle(id: name, title: name, category: .movie, entries: [entry], primaryEntryID: entry.id, watchProgress: progress)
    }

    private func page(_ input: CinemaPageInput, layout: HomeLayout.Frame = HomeLayout.frame(windowWidth: 1000),
                      actions: CinemaPageActions = .init(), measurement: CinemaMeasurement? = nil) -> CinemaPageBody {
        CinemaPageBody(data: .make(input), layout: layout, draft: .constant(""), searchExpanded: .constant(false),
                       artwork: CinemaArtwork(), actions: actions, headerMeasurement: measurement)
    }

    @Test func skeletonBarsActuallyCenterOnTheGridPictureButStayLeadingInTheList() throws {
        for layout: DriveBrowserLayout in [.grid, .list] {
            let result = measured(DriveSkeleton(layout: layout).fixedSize(horizontal: false, vertical: true), width: 336, height: 1700)
            let picture = try #require(result["drive.skeleton.0.picture"])
            let long = try #require(result["drive.skeleton.0.long"])
            let short = try #require(result["drive.skeleton.0.short"])
            #expect(long.width > short.width && short.width > 0 && short.minY >= long.maxY)
            if layout == .grid {
                #expect(abs(picture.minY - FlayerSpace.xs) <= 1, "where the first tile will stand")
                #expect(abs(long.midX - picture.midX) <= 1 && abs(short.midX - picture.midX) <= 1)
                #expect(abs(long.width / picture.width - 0.6) < 0.02 && abs(short.width / picture.width - 0.4) < 0.02)
                #expect(long.minY >= picture.maxY)
            } else {
                #expect(long.minX > picture.maxX && abs(long.minX - short.minX) <= 1)
            }
        }
    }

    @Test func offlineAndUnavailablePosterChipsUseExactlyOneBottomInsetOrProgressLift() throws {
        for availability: CinemaAvailability in [.offlineVolume(volumeName: "fixture-volume"), .unavailable] {
            for progress: Double? in [nil, 0.4] {
                let data = title(availability: availability, progress: progress)
                let tile = CinemaTile(title: data, surface: .wall, artwork: CinemaArtwork(), actions: CinemaPageActions())
                    .frame(width: 140).fixedSize(horizontal: false, vertical: true).flayerLayoutProbe("tile")
                let result = measured(tile, width: 140, height: 300)
                let cell = try #require(result["tile"])
                let badge = try #require(result["cinema.tile.availability"])
                let bottom = cell.minY + cell.width / FlayerMetrics.posterAspect
                let inset = progress == nil ? FlayerMetrics.posterBadgeInset : FlayerMetrics.posterProgressControlClearance
                #expect(abs(badge.minX - cell.minX - FlayerMetrics.posterBadgeInset) <= 1)
                #expect(abs(bottom - badge.maxY - inset) <= 1)
            }
        }
    }

    @Test func posterChipsKeepTheirShortTextOrTheirWholeSymbolInsideTheNarrowestPicture() throws {
        // `HomeLayout.columnCount` adds a column only when every tile keeps `homeTileMin`, and `tileWidth` shares what is left, so no
        // window of the cinema (640 pt and wider) draws a poster narrower than this.
        let width = FlayerMetrics.homeTileMin
        let inset = FlayerMetrics.posterBadgeInset
        let drawn: [FlayerL10n.Language: (offline: String, unavailable: String)] = [
            .zhHans: ("离线磁盘", "暂时不可用"), .zhHant: ("離線磁碟", "暫時無法使用"), .en: ("Offline", "Unavailable"), // l10n-ignore
            .ja: ("オフライン", "利用不可"), .ko: ("오프라인", "사용 불가"), .es: ("Sin conexión", "No disponible"), // l10n-ignore
            .fr: ("Hors ligne", "Indisponible"), .de: ("Offline", "Nicht verfügbar"), .ptBR: ("Offline", "Indisponível"), // l10n-ignore
            .ru: ("Не подключён", "Недоступно")] // l10n-ignore
        var symbolOnly = 0
        for language in FlayerL10n.Language.allCases {
            try FlayerL10n.$override.withValue(language) {
                let expected = try #require(drawn[language])
                #expect(FL("离线磁盘", context: "poster") == expected.offline)
                #expect(FL("暂时不可用", context: "poster") == expected.unavailable)
                for offline in [true, false] {
                    let data = title(availability: offline ? .offlineVolume(volumeName: "fixture-volume") : .unavailable)
                    let badge = offline ? FlayerBadge(text: expected.offline, tone: .neutral, symbol: "externaldrive.badge.xmark")
                        : FlayerBadge(text: expected.unavailable, tone: .warning)
                    for scale in [1, FlayerTextSize.largest.scale] {
                        let full = try #require(measured(badge.flayerLayoutProbe("badge").environment(\.flayerTextScale, scale),
                                                         width: 400, height: 60)["badge"])
                        let tile = CinemaTile(title: data, surface: .wall, artwork: CinemaArtwork(), actions: CinemaPageActions())
                            .frame(width: width).fixedSize(horizontal: false, vertical: true).flayerLayoutProbe("tile")
                            .environment(\.flayerTextScale, scale)
                        let result = measured(tile, width: width, height: 420)
                        let cell = try #require(result["tile"])
                        let chip = try #require(result["cinema.tile.availability"])
                        let note: Comment = "\(language) offline \(offline) scale \(scale): chip \(chip.width), text \(full.width)"
                        #expect(chip.minX >= cell.minX + inset - 0.5 && chip.maxX <= cell.maxX - inset + 0.5, note)
                        #expect(chip.height >= FlayerMetrics.badgeHeight - 0.5, note)
                        if scale == 1 || full.width <= width - 2 * inset {
                            #expect(abs(chip.width - full.width) <= 0.5, note)
                        } else {
                            symbolOnly += 1
                            #expect(chip.width >= FlayerMetrics.badgeHeight && chip.width <= 3 * FlayerMetrics.badgeHeight, note)
                        }
                    }
                }
            }
        }
        #expect(symbolOnly > 0, "no language reached the symbol, so the narrow form was not measured")
    }

    @Test func vodPosterChipsStayInsideThePictureAndKeepTheirSizeAtTheStandardTextSize() throws {
        // The chart shelf draws `posterWidth`, and no wall tile is narrower (`homeTileMin`); both are 132 pt.
        let width = FlayerMetrics.posterWidth
        #expect(width == FlayerMetrics.homeTileMin)
        let inset = FlayerSpace.sm
        for language in FlayerL10n.Language.allCases {
            try FlayerL10n.$override.withValue(language) {
                let sources = try #require(VodPageRules.chip(sourceCount: 99))
                let rank = FL("第 \(99) 名"), variant = FL("繁简")
                let name = VodTitle(id: "fixture", titleKey: "fixture", title: "时轨之门", offers: []) // l10n-ignore
                let chart = VodChartCard(id: 1, kind: .popular, title: name.title, caption: nil, rankChip: rank, posterURL: nil,
                                         spokenValue: rank)
                func card(variant isVariant: Bool) -> VodPosterCard {
                    VodPosterCard(title: name, card: VodCardModel(id: name.id, title: name.title, chip: sources, isFinished: false,
                                                                  help: name.title, spokenValue: "", isVariantMatch: isVariant),
                                  loadsPicture: false, open: {})
                }
                let surfaces: [(AnyView, [String])] = [
                    (AnyView(card(variant: false)), [sources]), (AnyView(card(variant: true)), [variant, sources]),
                    (AnyView(VodChartTile(card: chart, picture: nil, loadsPicture: false, reserveTitleLines: false, open: {})), [rank])]
                for scale in [1, FlayerTextSize.largest.scale] {
                    for (surface, texts) in surfaces {
                        let tile = surface.frame(width: width).fixedSize(horizontal: false, vertical: true).flayerLayoutProbe("tile")
                            .environment(\.flayerTextScale, scale)
                        let result = measured(tile, width: width, height: 420)
                        let cell = try #require(result["tile"])
                        for text in texts {
                            let ideal = try #require(measured(VodSourceChip(text: text, inset: false).environment(\.flayerTextScale, scale),
                                                              width: 400, height: 60)["vod.poster.chip." + text])
                            let chip = try #require(result["vod.poster.chip." + text])
                            let note: Comment = "\(language) \(text) scale \(scale): chip \(chip.size), ideal \(ideal.size)"
                            #expect(chip.minX >= cell.minX + inset - 0.5 && chip.maxX <= cell.maxX - inset + 0.5, note)
                            if scale == 1 {
                                #expect(abs(chip.width - ideal.width) <= 0.5 && abs(chip.height - ideal.height) <= 0.5, note)
                            }
                            // The text shrinks to 0.8 at the least; past that it would be cut to an ellipsis inside the same frame.
                            let padding = 2 * FlayerSpace.gap
                            #expect((ideal.width - padding) * 0.8 <= width - 2 * inset - padding, note)
                        }
                    }
                }
            }
        }
    }

    @Test func aShelfAndThePageItOpensNameSeveralTitlesInThePlural() throws {
        let plural: [FlayerL10n.Language: (films: String, series: String, collections: String)] = [
            .zhHans: ("电影", "剧集", "合集"), .zhHant: ("電影", "劇集", "合集"), .en: ("Films", "Series", "Collections"), // l10n-ignore
            .ja: ("映画", "シリーズ", "コレクション"), .ko: ("영화", "시리즈", "컬렉션"), .es: ("Películas", "Series", "Colecciones"), // l10n-ignore
            .fr: ("Films", "Séries", "Collections"), .de: ("Filme", "Serien", "Sammlungen"), .ptBR: ("Filmes", "Séries", "Coleções"), // l10n-ignore
            .ru: ("Фильмы", "Сериалы", "Коллекции")] // l10n-ignore
        for language in FlayerL10n.Language.allCases {
            try FlayerL10n.$override.withValue(language) {
                let expected = try #require(plural[language])
                let entries = [CinemaEntry(id: "film", title: "时轨之门", isFilm: true), // l10n-ignore
                               CinemaEntry(id: "series", title: "星环战记", season: 1, episode: 1), // l10n-ignore
                               CinemaEntry(id: "set", title: "晴空物语", category: .collection)] // l10n-ignore
                let shelves = CinemaCatalogBuilder.build(CinemaCatalogInput(entries: entries)).shelves
                let cases: [(String, CinemaMediaCategory, String)] = [("movies", .movie, expected.films), ("series", .series, expected.series),
                                                                      ("collections", .collection, expected.collections)]
                for (id, category, title) in cases {
                    #expect(shelves.first { $0.id == id }?.title == title, "\(language) shelf \(id)")
                    #expect(CinemaShelfJump.category(category).shelfTitle == title, "\(language) page \(id)")
                }
                #expect(CinemaMediaCategory.movie.displayName == FL("电影"))
                #expect(CinemaMediaCategory.series.displayName == FL("剧集", context: "series"))
                #expect(CinemaMediaCategory.collection.displayName == FL("合集"))
                for category: CinemaMediaCategory in [.anime, .documentary, .creatorVideo, .other] {
                    #expect(CinemaShelfJump.category(category).shelfTitle == category.displayName)
                }
            }
        }
    }

    @Test func realModeSegmentReadsTheVisibleSurfaceAndItsShelvesActionResetsTheJump() {
        let movie = title()
        var input = CinemaPageInput(hasLoadedOnce: true, allTitles: [movie], filteredTitles: [movie])
        input.state.shelfScope = .continueWatching
        input.state.filter.query = "fixture"
        input.jumpedToGrid = true
        var events: [String] = []
        var actions = CinemaPageActions()
        actions.resetFilters = {
            events.append("reset")
            input.state = CinemaFilterState()
            input.jumpedToGrid = false
        }
        actions.setMode = { mode in
            events.append("mode")
            input.displayMode = mode
        }
        let segment = page(input, actions: actions).modeSelection
        #expect(segment.wrappedValue == .posterWall)
        segment.wrappedValue = .shelves
        #expect(events == ["reset", "mode"])
        #expect(page(input, actions: actions).modeSelection.wrappedValue == .shelves && !CinemaPageData.make(input).showsGrid)
        events.removeAll()
        page(input, actions: actions).modeSelection.wrappedValue = .posterWall
        #expect(events == ["mode"] && CinemaPageData.make(input).showsGrid)
    }

    @Test func shelfProvenanceIsDifferentFromAnOrdinaryFilterAndDoesNotAlterItsCount() {
        let movie = title()
        let shelf = CinemaShelf(id: "movies", title: "Feature films", titles: [movie], kind: .movies)
        var input = CinemaPageInput(hasLoadedOnce: true, allTitles: [movie], filteredTitles: [movie], shelves: [shelf])
        input.state.filter.category = .movie
        let plain = CinemaPageData.make(input)
        #expect(plain.shelfPageTitle == nil)
        input.openedShelf = .category(.movie)
        input.jumpedToGrid = true
        let entered = CinemaPageData.make(input)
        #expect(entered.shelfPageTitle == FL("电影") && entered.state.activeCount == plain.state.activeCount && entered.state.activeCount == 1)
        input.state.filter.category = .series
        #expect(CinemaPageData.make(input).shelfPageTitle == nil)
    }

    @Test func shelfHeadersHaveOneBackAndSecondLineAcrossWidthsAndLongLanguages() throws {
        for language: FlayerL10n.Language in [.de, .fr, .ru] {
            try FlayerL10n.$override.withValue(language) {
                let movie = title()
                for width: CGFloat in [520, 1220] {
                    let layout = HomeLayout.frame(windowWidth: width, sidebarHidden: true)
                    var input = CinemaPageInput(hasLoadedOnce: true, allTitles: [movie], filteredTitles: [movie])
                    input.state.shelfScope = .continueWatching
                    input.isNarrow = width < FlayerMetrics.cinemaNarrowBreakpoint
                    let result = Measurements()
                    let view = page(input, layout: layout) { result.frames[$0] = $1 }
                    hosted(view, width: width, height: 600) { _ in }
                    let back = try #require(result.frames["backShelf"])
                    let title = try #require(result.frames["title"])
                    let summary = try #require(result.frames["summary"])
                    // The one way back stands in the row of the controls; the name of the shelf and its count stand under it.
                    let controls = try #require(result.frames["controls"])
                    #expect(back.width > 0 && title.width > 0 && back.minX >= controls.minX - 1 && abs(back.midY - controls.midY) <= 1)
                    #expect(title.minY >= back.maxY && summary.minX > title.maxX && summary.maxX <= width, "\(title) \(summary)")
                    #expect(result.frames["reset"] == nil && result.frames["words"] != nil)
                }
            }
        }
    }

    @Test func theSourcesStayReachableInTheirRowWhenThereIsNothingToFilter() throws {
        for width: CGFloat in [520, 1220] {
            let layout = HomeLayout.frame(windowWidth: width, sidebarHidden: true)
            var input = CinemaPageInput(hasLoadedOnce: true)
            input.isNarrow = width < FlayerMetrics.cinemaNarrowBreakpoint
            let result = Measurements()
            let view = page(input, layout: layout) { result.frames[$0] = $1 }
            hosted(view, width: width, height: 600) { _ in }
            // The sources are in the menu of the ⋯ button, and are then all it holds.
            let more = try #require(result.frames["more"])
            let row = try #require(result.frames["controls"])
            #expect(more.width == RoomMetrics.topButton && abs(more.midY - row.midY) <= 1 && more.minX >= row.minX - 1 && more.maxX <= row.maxX + 1)
            var managed = 0, actions = CinemaPageActions()
            actions.manageSources = { managed += 1 }
            let entries = CinemaControls.menu(.make(input), stopsScan: false, actions: actions).flatMap { $0 }
            #expect(entries.map(\.title) == [FL("管理来源")] && entries.allSatisfy(\.isEnabled))
            entries.first?.run?()
            #expect(managed == 1)
            #expect(result.frames["title"] == nil && result.frames["words"] == nil && result.frames["field"] == nil && result.frames["searchIcon"] == nil)
        }
    }

    @Test func onlyTheDuplicateSingletonContinueShelfIsSuppressedIrrespectiveOfCarouselPage() {
        let first = title("时轨之门"), second = title("星环战记") // l10n-ignore
        let one = CinemaShelf(id: "continueWatching", title: "Continue", titles: [first], kind: .continueWatching)
        let movies = CinemaShelf(id: "movies", title: "Movies", titles: [first], kind: .movies)
        var input = CinemaPageInput(hasLoadedOnce: true, allTitles: [first, second], filteredTitles: [first, second],
                                    hero: [.init(title: first), .init(title: second)], shelves: [one, movies])
        input.heroIndex = 1
        #expect(CinemaPageData.make(input).shelves.map(\.id) == ["movies"] && input.shelves.count == 2)
        input.hero.reverse()
        #expect(CinemaPageData.make(input).shelves.map(\.id) == ["continueWatching", "movies"])
        input.hero.reverse()
        input.shelves[0].titles.append(second)
        #expect(CinemaPageData.make(input).shelves.first?.titles.count == 2)
        input.shelves[0] = one
        input.hero = []
        #expect(CinemaPageData.make(input).shelves.first?.id == "continueWatching")
    }

    @Test func jellyfinGridReusesWallBreakpointsWithoutADeadStripAtTheRight() {
        for width: CGFloat in [280, 430, 601, 801, 1080] {
            let columns = NASLibraryGrid.columns(innerWidth: width)
            #expect(columns.count == HomeLayout.columnCount(innerWidth: width))
            let expectedWidth = (width - CGFloat(columns.count - 1) * FlayerMetrics.homeTileGap) / CGFloat(columns.count)
            for column in columns {
                #expect(column.spacing == FlayerMetrics.homeTileGap)
                if case .flexible(let minimum, let maximum) = column.size {
                    #expect(minimum <= expectedWidth && maximum >= expectedWidth)
                } else { Issue.record("a fixed/adaptive column leaves the actual row width unresolved") }
            }
        }
    }

    private func detailData(progress: Double? = 0.4) -> CinemaDetailData {
        let item = title(progress: progress)
        let detail = CinemaTitleDetail(title: item, homeTitle: nil, sourceCopies: [], episodes: [], memberFilms: [], vodDetail: nil,
                                       creatorDetail: nil, overview: nil, badges: [], genres: [], genreNames: [], categoryDisplayName: item.category.displayName)
        return CinemaDetailData(title: item, detail: detail)
    }

    /// The line and its text are `RoomHero`'s; here only that a started film has them and another one does not.
    @Test func aStartedFilmHasTheProgressLineBetweenItsWordsAndTheButtons() throws {
        func card(_ progress: Double?) throws -> CGRect {
            let card = CinemaDetailCard(data: detailData(progress: progress), scrollSpace: "fixture", expanded: false,
                                        toggleExpanded: {}, actions: CinemaDetailActions()).fixedSize(horizontal: false, vertical: true)
            let frames = measured(card, width: 920, height: 720)
            let play = try #require(frames["cinema.detail.play"]), list = try #require(frames["cinema.detail.list"]), more = try #require(frames["cinema.detail.more"])
            #expect(play.height == RoomMetrics.heroButton && play.maxX < list.minX && list.maxX < more.minX && abs(play.midY - more.midY) <= 0.5)
            return play
        }
        let started = try card(0.4), fresh = try card(nil)
        #expect(started.minY - fresh.minY >= RoomMetrics.heroProgressTop + 3, "\(started) \(fresh)")
    }

    @Test func actualDetailScrollChangesBarGroundBeforeTheHeroButtonsLeave() throws {
        let folder = try ArtworkTestSupport.scratchFolder("073-cinema-scroll")
        defer { try? FileManager.default.removeItem(at: folder) }
        let player = PlaybackCoordinator(configuration: .init(softwareRendering: true, audioEnabled: false, persistHistory: false),
                                         playlist: PlaylistStore(fileURL: folder.appendingPathComponent("playlist.json")),
                                         library: MediaLibrary(databaseURL: folder.appendingPathComponent("library.sqlite")))
        let session = FlayerSession(controller: player)
        let movie = title()
        let episodes = (1...30).map { CinemaEntry(id: "row-\($0)", title: movie.title, season: 1, episode: $0) }
        let detail = CinemaTitleDetail(title: movie, homeTitle: nil, sourceCopies: [], episodes: episodes, memberFilms: [],
                                       vodDetail: nil, creatorDetail: nil, overview: nil, badges: [], genres: [], genreNames: [],
                                       categoryDisplayName: movie.category.displayName)
        var ground = false, compactPlay = false
        var actions = CinemaDetailActions()
        actions.sticky = { compactPlay = $0 }
        let view = CinemaDetailBody(session: session, data: .init(title: movie, detail: detail), scrolled: { ground = $0 }, actions: actions)
        try hosted(view, width: 900, height: 470) { host in
            func findScroll(_ node: NSView) -> NSScrollView? {
                if let scroll = node as? NSScrollView, (scroll.documentView?.frame.height ?? 0) > scroll.contentSize.height + 20 { return scroll }
                for child in node.subviews { if let found = findScroll(child) { return found } }
                return nil
            }
            let scroll = try #require(findScroll(host))
            let document = try #require(scroll.documentView)
            func setOffset(_ offset: CGFloat) {
                let top = document.isFlipped ? document.bounds.minY : document.bounds.maxY - scroll.contentSize.height
                let y = document.isFlipped ? top + offset : top - offset
                scroll.contentView.scroll(to: CGPoint(x: 0, y: y))
                scroll.reflectScrolledClipView(scroll.contentView)
                host.layoutSubtreeIfNeeded()
                host.window?.displayIfNeeded()
                _ = RunLoop.main.run(mode: .default, before: .distantPast)
                host.layoutSubtreeIfNeeded()
            }
            setOffset(0)
            #expect(!ground && !compactPlay)
            setOffset(4)
            #expect(ground && !compactPlay)
            setOffset(min(800, document.bounds.height - scroll.contentSize.height))
            #expect(ground && compactPlay)
            setOffset(0)
            #expect(!ground && !compactPlay)
        }
        #expect(!session.hasCinemaLoaded)
    }

    private struct Pixels {
        let width: Int
        let height: Int
        let bytes: [UInt8]
        subscript(_ x: Int, _ y: Int, _ c: Int) -> Int { Int(bytes[4 * (y * width + x) + c]) }
    }

    private func pixels<V: View>(_ content: V, width: Int, height: Int) throws -> Pixels {
        try hosted(content, width: CGFloat(width), height: CGFloat(height)) { try pixels($0) }
    }

    private func pixels(_ host: NSView) throws -> Pixels {
        let width = Int(host.bounds.width), height = Int(host.bounds.height)
        let rep = try #require(host.bitmapImageRepForCachingDisplay(in: host.bounds))
        host.cacheDisplay(in: host.bounds, to: rep)
        let image = try #require(rep.cgImage)
        let space = try #require(CGColorSpace(name: CGColorSpace.sRGB))
        var bytes = [UInt8](repeating: 0, count: 4 * width * height)
        try bytes.withUnsafeMutableBytes { buffer in
            let ctx = try #require(CGContext(data: buffer.baseAddress, width: width, height: height, bitsPerComponent: 8,
                                             bytesPerRow: 4 * width, space: space,
                                             bitmapInfo: CGBitmapInfo.byteOrder32Big.rawValue | CGImageAlphaInfo.premultipliedLast.rawValue))
            ctx.draw(image, in: CGRect(x: 0, y: 0, width: CGFloat(width), height: CGFloat(height)))
        }
        return Pixels(width: width, height: height, bytes: bytes)
    }

    @Test func disconnectDimsOnlyTheRealGridAndRowPicturesWithoutChangingLabelPixels() throws {
        let name = "时轨之门.mkv" // l10n-ignore
        let entry = NetworkShareEntry(url: URL(fileURLWithPath: "/fixture/" + name), name: name, kind: .media, size: 1200, modified: nil)
        let item = DriveItemData.make(entry: entry, episode: nil, episodeTitle: nil, watch: nil, folder: nil)
        let photo = NSImage(size: CGSize(width: 16, height: 9), flipped: false) { rect in
            NSColor.black.setFill(); NSBezierPath(rect: rect).fill(); return true
        }
        let state = DrivePictureState.picture(.init(kind: .driveFrame, imageData: Data(), pixelWidth: 16, pixelHeight: 9, cacheKey: "fixture"))
        let reference = try pixels(Color.black.opacity(0.5), width: 48, height: 48)
        for layout: DriveBrowserLayout in [.grid, .list] {
            func render(disconnected: Bool) throws -> Pixels {
                let context = DriveItemContext(disconnected: disconnected, hoveredOverride: false)
                if layout == .grid {
                    return try pixels(DriveGridTileBody(item: item, state: state, image: photo, context: context)
                        .frame(width: 240).fixedSize(horizontal: false, vertical: true), width: 240, height: 200)
                }
                return try pixels(DriveListRowBody(item: item, state: state, image: photo, context: context)
                    .frame(width: 600).fixedSize(horizontal: false, vertical: true), width: 600, height: 96)
            }
            let active = try render(disconnected: false), lost = try render(disconnected: true)
            for c in 0..<3 {
                #expect(active[40, 40, c] < 8)
                #expect(abs(lost[40, 40, c] - reference[24, 24, c]) < 16, "actual image blends like a half-opaque black patch")
            }
            let xs = layout == .grid ? (4..<236) : (150..<430)
            let ys = layout == .grid ? (142..<188) : (8..<80)
            var ink = 0, changedInk = 0
            for y in ys {
                for x in xs where (0..<3).contains(where: { active[x, y, $0] < 215 }) {
                    ink += 1
                    if (0..<3).contains(where: { abs(active[x, y, $0] - lost[x, y, $0]) > 4 }) { changedInk += 1 }
                }
            }
            #expect(ink > 12 && changedInk == 0, "real title/caption ink must not fade (\(changedInk)/\(ink))")
        }
    }

    @Test func failuresKeepSpecificDetailsButDoNotRepeatGenericHeadings() {
        for language: FlayerL10n.Language in [.zhHans, .de, .fr, .ru] {
            FlayerL10n.$override.withValue(language) {
                #expect(CinemaPageBody.failureDetail(" ") == nil)
                #expect(CinemaPageBody.failureDetail(CinemaError.invalidRecord.localizedDescription) == nil)
                #expect(CinemaPageBody.failureDetail(CinemaError.sourceUnavailable.localizedDescription) == CinemaError.sourceUnavailable.localizedDescription)
            }
        }
    }

    // MARK: Round 2: hosted product surfaces

    @MainActor private struct Scratch {
        let folder: URL
        let session: FlayerSession
        let preferences: FlayerPreferencesStore

        init() throws {
            folder = try ArtworkTestSupport.scratchFolder("073-cinema-drive")
            let library = MediaLibrary(databaseURL: folder.appendingPathComponent("library.sqlite"), drives: RemoteDriveRegistry())
            let player = PlaybackCoordinator(configuration: .init(softwareRendering: true, audioEnabled: false, persistHistory: false),
                                             playlist: PlaylistStore(fileURL: folder.appendingPathComponent("playlist.json")), library: library)
            session = FlayerSession(controller: player)
            preferences = FlayerPreferencesStore(fileURL: folder.appendingPathComponent("preferences.json"),
                                                  mediaServerTokens: MemoryMediaServerTokenStore())
            preferences.value.persistHistory = false
            // Point the views at scratch settings without running the app's launch-time provider discovery.
            session.attachedPreferences = preferences
            let fake = FakeHandoffSystem()
            session.handoff = HandoffCoordinator(system: fake, targets: HandoffTargets(system: fake, cloudHelperInstalled: { false }),
                                                 preferences: preferences)
        }

        func drive(_ volumes: [URL] = []) -> NASBrowserState {
            let environment = NASBrowserEnvironment(
                mounter: FakeShareMounter(mountPoint: folder), playlist: session.controller.playlist,
                open: { _ in Issue.record("test fixture opened media") },
                openItem: { _, _ in Issue.record("test fixture opened a server item") },
                loadSubtitle: { _ in Issue.record("test fixture opened a subtitle") },
                makeClient: { MediaServerClient(account: $0, tokens: MemoryMediaServerTokenStore(), deviceID: "fixture") },
                probe: { _ in throw CancellationError() }, dismiss: {}, mountedVolumes: { volumes })
            return NASBrowserState(environment: environment, services: .fakes())
        }

        func close() {
            if session.hasCinemaLoaded { session.cinema.stop() }
            session.controller.library.close()
            try? FileManager.default.removeItem(at: folder)
        }
    }

    private func clip(_ image: Pixels, _ rect: CGRect) -> [UInt8] {
        let x0 = max(0, Int(ceil(rect.minX))), x1 = min(image.width, Int(floor(rect.maxX)))
        let y0 = max(0, Int(ceil(rect.minY))), y1 = min(image.height, Int(floor(rect.maxY)))
        guard x0 < x1, y0 < y1 else { return [] }
        var bytes: [UInt8] = []
        for y in y0..<y1 { bytes.append(contentsOf: image.bytes[(4 * (y * image.width + x0))..<(4 * (y * image.width + x1))]) }
        return bytes
    }

    private func colorCount(_ image: Pixels, in rect: CGRect, like reference: Pixels, tolerance: Int = 6) -> Int {
        let target = (0..<3).map { reference[reference.width / 2, reference.height / 2, $0] }
        let bytes = clip(image, rect)
        return stride(from: 0, to: bytes.count, by: 4).reduce(into: 0) { count, i in
            if (0..<3).allSatisfy({ abs(Int(bytes[i + $0]) - target[$0]) <= tolerance }) { count += 1 }
        }
    }

    @Test func liveJumpSurvivesViewReplacementButDoesNotReturnAfterAFilterMenuChange() async throws {
        let rig = try Scratch()
        defer { rig.close() }
        rig.preferences.value.vodEnabled = true
        rig.preferences.value.cinemaEnabled = true
        let library = rig.session.controller.library
        let store = try CinemaStore(path: library.databaseURL.path, artworkDirectories: library.artworkDirectories)
        try store.addManualEntry(.vod(CinemaVODSnapshot(titleKey: "fixture-movie", title: "时轨之门", isFilm: true))) // l10n-ignore
        try store.addManualEntry(.vod(CinemaVODSnapshot(titleKey: "fixture-series", title: "星环战记", isFilm: false))) // l10n-ignore
        let posters = FlayerPosterStore(artworkStore: nil, resolver: nil, isPassive: true)
        let artwork = CinemaArtworkService(posters: posters, allowsOnlineEnrichment: { false }, isPassive: true,
                                           artworkDirectories: library.artworkDirectories, remoteFetcher: { _ in nil })
        let cinema = CinemaService(library: library, store: store, volumeMonitor: CinemaVolumeMonitor(notificationCenter: NotificationCenter()),
                                   artwork: artwork, preferencesProvider: { rig.preferences }, drivesProvider: { RemoteDriveRegistry() },
                                   mountedSharesProvider: { [] })
        rig.session.cinemaStorage = cinema
        await cinema.refresh().value
        try #require(cinema.shelves.contains { $0.kind == .movies })
        try #require(cinema.shelves.contains { $0.kind == .series })
        let pageState = rig.session.cinemaPage
        pageState.hasLoadedOnce = true
        let width: CGFloat = 920
        func live() -> CinemaPageLive {
            CinemaPageLive(session: rig.session, layout: HomeLayout.frame(windowWidth: width, sidebarHidden: true), scrolled: { _ in })
        }
        // The same actions used by the shelf's Show All control, mode selector, and category menu.
        let firstPage = live()
        firstPage.actions(cinema, page: pageState).jump(.category(.movie))
        var frames = measured(firstPage, width: width, height: 640)
        try #require(frames["cinema.header.shelfBack"] != nil)
        // A fresh hosting tree owns no state from the first page, as on return from playback.
        frames = measured(live(), width: width, height: 640)
        #expect(frames["cinema.header.shelfBack"] != nil && frames["cinema.header.shelfTitle"] != nil)
        let menus = live().actions(cinema, page: pageState)
        menus.setCategory(.series)
        #expect(pageState.openedShelf == nil)
        #expect(measured(live(), width: width, height: 640)["cinema.header.shelfBack"] == nil)
        menus.setCategory(.movie)
        #expect(cinema.filter.category == .movie)
        #expect(measured(live(), width: width, height: 640)["cinema.header.shelfBack"] == nil)
        menus.jump(.category(.movie))
        menus.selectMode(.shelves)
        #expect(pageState.openedShelf == nil && cinema.filter.category == nil)
        #expect(measured(live(), width: width, height: 640)["cinema.header.shelfBack"] == nil)
    }


    /// The first word turns the shelves into a wall. The field must be the same one before and after, or the second word goes nowhere.
    @Test func theSearchFieldOfANarrowWindowKeepsTheKeyboardWhileThePageChangesUnderIt() async throws {
        let rig = try Scratch()
        defer { rig.close() }
        rig.preferences.value.vodEnabled = true
        rig.preferences.value.cinemaEnabled = true
        rig.preferences.value.cinema.autoRefreshOnOpen = false
        let library = rig.session.controller.library
        let store = try CinemaStore(path: library.databaseURL.path, artworkDirectories: library.artworkDirectories)
        for (key, name) in [("a", "时轨之门"), ("b", "星环战记")] { // l10n-ignore
            try store.addManualEntry(.vod(CinemaVODSnapshot(titleKey: key, title: name, isFilm: true)))
        }
        let artwork = CinemaArtworkService(posters: FlayerPosterStore(artworkStore: nil, resolver: nil, isPassive: true), allowsOnlineEnrichment: { false },
                                           isPassive: true, artworkDirectories: library.artworkDirectories, remoteFetcher: { _ in nil })
        let cinema = CinemaService(library: library, store: store, volumeMonitor: CinemaVolumeMonitor(notificationCenter: NotificationCenter()),
                                   artwork: artwork, preferencesProvider: { rig.preferences }, drivesProvider: { RemoteDriveRegistry() },
                                   mountedSharesProvider: { [] })
        rig.session.cinemaStorage = cinema
        await cinema.refresh().value
        rig.session.cinemaPage.hasLoadedOnce = true
        let size = CGSize(width: 640, height: 720)
        let live = CinemaPageLive(session: rig.session, layout: HomeLayout.frame(windowWidth: size.width), scrolled: { _ in })
        let page = live.environment(\.roomFrame, RoomLayout.frame(windowSize: size))
        let stage = await RoomPageStage(page, size: size)
        defer { stage.close() }
        /// Into whatever has the keyboard, as a key press would; false when nothing that takes text has it.
        @MainActor func type(_ word: String?) -> Bool {
            guard let editor = stage.window.firstResponder as? NSTextView, editor.isEditable else { return false }
            if let word { editor.insertText(word, replacementRange: NSRange(location: NSNotFound, length: 0)) } else {
                editor.selectAll(nil)
                editor.deleteBackward(nil)
            }
            return true
        }
        @MainActor func settled(on query: String, wall: Bool) async -> Bool {
            guard await stage.until({ cinema.filter.query == query }) else { return false }
            stage.forget()
            // Longer than the pause after which a word counts, and than the change of the page.
            try? await Task.sleep(for: .milliseconds(400))
            await stage.settle()
            return CinemaPageData.make(live.input(cinema, page: rig.session.cinemaPage)).showsGrid == wall
        }
        #expect(stage.frames["cinema.header.field"] == nil, "a short row starts with the magnifier")
        try #require(await stage.until { stage.frames["cinema.header.searchIcon"] != nil })
        try await stage.click("cinema.header.searchIcon")
        #expect(await stage.until { stage.window.firstResponder is NSTextView }, "the field opens with the keyboard in it")
        #expect(type("时")) // l10n-ignore
        #expect(await settled(on: "时", wall: true)) // l10n-ignore
        #expect(type("轨"), "the field lost the keyboard when the wall came") // l10n-ignore
        #expect(await settled(on: "时轨", wall: true)) // l10n-ignore
        #expect(type(nil))
        #expect(await settled(on: "", wall: false))
        #expect(type("星"), "the field lost the keyboard when the shelves came back") // l10n-ignore
        #expect(await settled(on: "星", wall: true)) // l10n-ignore
        cinema.stop()
    }

    /// The whole way with the mouse: a poster near the edge of the window is clicked, its detail closes, and the page stands where it stood.
    @Test func theLivePageStandsWhereItWasLeftWhenTheDetailCloses() async throws {
        let rig = try Scratch()
        defer { rig.close() }
        rig.preferences.value.vodEnabled = true
        rig.preferences.value.cinemaEnabled = true
        rig.preferences.value.cinema.autoRefreshOnOpen = false
        let library = rig.session.controller.library, folder = rig.folder.resolvingSymlinksInPath()
        let store = try CinemaStore(path: library.databaseURL.path, artworkDirectories: library.artworkDirectories)
        let source = try store.upsertSource(CinemaSource(id: "fixture-source", kind: .localFolder, name: "Fixture", path: folder.path))
        let entries = try ["28", "12", "16", "35", "80", "18"].enumerated().flatMap { row, genre in
            try (0..<3).map { i in
                let leaf = "clip-\(row)-\(i).mkv"
                try Data("fixture".utf8).write(to: folder.appendingPathComponent(leaf))
                return CinemaEntry(id: "fixture-\(row)-\(i)", sourceID: source.id, relativePath: leaf, title: "Film \(row) \(i)", isFilm: true, genres: [CinemaGenre(genre)])
            }
        }
        try store.commit(CinemaScanResult(entries: entries, missedPaths: []), for: source)
        let artwork = CinemaArtworkService(posters: FlayerPosterStore(artworkStore: nil, resolver: nil, isPassive: true), allowsOnlineEnrichment: { false },
                                           isPassive: true, artworkDirectories: library.artworkDirectories, remoteFetcher: { _ in nil })
        let cinema = CinemaService(library: library, store: store, volumeMonitor: CinemaVolumeMonitor(notificationCenter: NotificationCenter()),
                                   artwork: artwork, preferencesProvider: { rig.preferences }, drivesProvider: { RemoteDriveRegistry() },
                                   mountedSharesProvider: { [] })
        defer { cinema.stop() }
        rig.session.cinemaStorage = cinema
        await cinema.refresh().value
        rig.session.cinemaPage.hasLoadedOnce = true
        let size = CGSize(width: 1000, height: 700)
        let live = CinemaPageLive(session: rig.session, layout: HomeLayout.frame(windowWidth: size.width), scrolled: { _ in })
        let stage = await RoomPageStage(live.environment(\.roomFrame, RoomLayout.frame(windowSize: size)), size: size)
        defer { stage.close() }
        func scroller(_ view: NSView) -> NSScrollView? {
            if let scroll = view as? NSScrollView, (scroll.documentView?.frame.height ?? 0) > scroll.contentSize.height + 100 { return scroll }
            return view.subviews.lazy.compactMap(scroller).first
        }
        try #require(await stage.until { scroller(stage.host) != nil && stage.frames.keys.contains { $0.hasPrefix("cinema.shelf.") } },
                     "\(cinema.shelves.map(\.id)), \(stage.frames.keys.sorted())")
        try await stage.scroll(to: 420)
        stage.forget(); try await stage.scroll(to: 424)
        let page = try #require(scroller(stage.host)), left = page.contentView.bounds.minY
        // To centre this one would move the page.
        let posters = stage.frames.filter { $0.key.hasPrefix("cinema.shelf.") && $0.value.minY > 90 && $0.value.maxY < size.height - 20 && $0.value.maxX < size.width - 40 }
        let poster = try #require(posters.max { abs($0.value.midY - size.height / 2) < abs($1.value.midY - size.height / 2) }, "\(stage.frames)")
        try #require(abs(poster.value.midY - size.height / 2) > 60, "\(posters)")
        try await stage.click(at: CGPoint(x: poster.value.midX, y: poster.value.minY + 40))
        try #require(await stage.until { cinema.selectedTitle != nil }, "the click opens the detail")
        let title = try #require(cinema.selectedTitle?.id)
        try #require(rig.session.cinemaPage.focusedTitleID == title)
        cinema.closeDetail()
        // Longer than the pause before the poster has the focus again, and than a change of the page.
        try await Task.sleep(for: .milliseconds(700))
        await stage.settle()
        #expect(rig.session.cinemaPage.focusedTitleID == title && abs(page.contentView.bounds.minY - left) <= 0.5, "from \(left) to \(page.contentView.bounds.minY)")
        // The wall of a whole shelf takes the place of the shelves. When it is left they stand where they stood.
        rig.session.cinemaPage.showsGridForJump = true
        rig.session.cinemaPage.openedShelf = .recentlyAdded
        try #require(await stage.until { page.window == nil }, "the wall is there and the shelves are gone")
        rig.session.closeCinemaShelf()
        try await Task.sleep(for: .milliseconds(700))
        await stage.settle()
        let shelves = try #require(scroller(stage.host))
        #expect(!rig.session.isCinemaShelfOpen && abs(shelves.contentView.bounds.minY - left) <= 0.5, "from \(left) to \(shelves.contentView.bounds.minY)")
        // A wall that is opened from there begins at its head all the same.
        rig.session.cinemaPage.showsGridForJump = true
        rig.session.cinemaPage.openedShelf = .recentlyAdded
        var leaving: Set<CGFloat> = []
        try #require(await stage.until { if shelves.window != nil { leaving.insert(shelves.contentView.bounds.minY.rounded()) }; return shelves.window == nil })
        #expect(leaving == [left.rounded()], "the shelves do not move while they go")
        try await Task.sleep(for: .milliseconds(700))
        await stage.settle()
        let wall = try #require(scroller(stage.host), "a wall that is higher than the window")
        #expect(rig.session.isCinemaShelfOpen && abs(wall.contentView.bounds.minY) <= 0.5, "\(wall.contentView.bounds)")
    }

    @Test func openedShelfHeadingAndBackSurviveARealCatalogueShrinking() async throws {
        let rig = try Scratch()
        defer { rig.close() }
        rig.preferences.value.vodEnabled = true
        rig.preferences.value.cinemaEnabled = true
        rig.preferences.value.persistHistory = true
        rig.preferences.value.cinema.autoRefreshOnOpen = false
        let library = rig.session.controller.library
        let folder = rig.folder.resolvingSymlinksInPath()
        let store = try CinemaStore(path: library.databaseURL.path, artworkDirectories: library.artworkDirectories)
        let source = try store.upsertSource(CinemaSource(id: "fixture-source", kind: .localFolder, name: "Fixture", path: folder.path))
        let genre = CinemaGenre("28")
        let entries = try ["时轨之门", "星环战记"].enumerated().map { i, title in // l10n-ignore
            let leaf = "clip-\(i).mkv"
            try Data("fixture".utf8).write(to: folder.appendingPathComponent(leaf))
            return CinemaEntry(id: "fixture-\(i)", sourceID: source.id, relativePath: leaf, title: title, isFilm: true, genres: [genre])
        }
        try store.commit(CinemaScanResult(entries: entries, missedPaths: []), for: source)
        let posters = FlayerPosterStore(artworkStore: nil, resolver: nil, isPassive: true)
        let artwork = CinemaArtworkService(posters: posters, allowsOnlineEnrichment: { false }, isPassive: true,
                                           artworkDirectories: library.artworkDirectories, remoteFetcher: { _ in nil })
        let cinema = CinemaService(library: library, store: store, volumeMonitor: CinemaVolumeMonitor(notificationCenter: NotificationCenter()),
                                   artwork: artwork, preferencesProvider: { rig.preferences }, drivesProvider: { RemoteDriveRegistry() },
                                   mountedSharesProvider: { [] })
        rig.session.cinemaStorage = cinema
        await cinema.refresh().value
        let first = try #require(cinema.snapshot.allTitles.first { $0.entries.contains { $0.id == entries[0].id } })
        let second = try #require(cinema.snapshot.allTitles.first { $0.entries.contains { $0.id == entries[1].id } })
        let pageState = rig.session.cinemaPage
        pageState.hasLoadedOnce = true
        let width: CGFloat = 920
        @MainActor func live() -> CinemaPageLive {
            CinemaPageLive(session: rig.session, layout: HomeLayout.frame(windowWidth: width, sidebarHidden: true), scrolled: { _ in })
        }
        let actions = live().actions(cinema, page: pageState)
        @MainActor func visibleHeader() -> [String: CGRect] {
            // Each call rebuilds the shipped page, as after playback. Stop only its fixture's observers before the next write.
            defer { cinema.stop() }
            return measured(live(), width: width, height: 640)
        }
        @MainActor func expectHeader(_ title: String) {
            let frames = visibleHeader()
            #expect(frames["cinema.header.shelfBack"] != nil && frames["cinema.header.shelfTitle." + title] != nil)
        }
        /// The way back as it is on screen: the button of the live page in a window, pressed with the mouse.
        @MainActor func clickBack() async throws {
            let stage = await RoomPageStage(live(), size: CGSize(width: width, height: 640))
            defer { stage.close(); cinema.stop() }
            try #require(await stage.until { stage.frames["cinema.header.shelfBack"] != nil })
            try await stage.click("cinema.header.shelfBack")
            #expect(await stage.until { pageState.openedShelf == nil }, "a press on the button leaves the shelf")
        }
        @MainActor func expectReset() {
            #expect(pageState.openedShelf == nil)
            #expect(visibleHeader()["cinema.header.shelfBack"] == nil)
        }

        // The last unseen title is marked watched while its shelf is open.
        let markFirst = await cinema.markWatched(first, watched: true)
        try #require(markFirst)
        let unwatched = try #require(cinema.shelves.first { $0.kind == .unwatched })
        #expect(unwatched.titles.map(\.id) == [second.id])
        actions.jump(try #require(CinemaPageRules.jump(for: unwatched.kind)))
        expectHeader(FL("未观看"))
        let markSecond = await cinema.markWatched(second, watched: true)
        try #require(markSecond)
        #expect(cinema.filteredTitles.isEmpty && !cinema.shelves.contains { $0.kind == .unwatched })
        expectHeader(FL("未观看"))
        try await clickBack()
        #expect(!cinema.unwatchedOnly)
        expectReset()

        // A genre falls below the two-title threshold, although one matching title can still be shown.
        let genreShelf = try #require(cinema.shelves.first {
            if case .genre(id: "28", name: _) = $0.kind { return true }
            return false
        })
        actions.jump(try #require(CinemaPageRules.jump(for: genreShelf.kind)))
        expectHeader(genreShelf.title)
        try await cinema.removeFromCinema(title: first)
        #expect(cinema.filteredTitles.map(\.id) == [second.id] && !cinema.shelves.contains { $0.id == genreShelf.id })
        expectHeader(genreShelf.title)
        try await clickBack()
        #expect(cinema.filter.genre == nil)
        expectReset()

        // Emptying My List does not leave the person on an unnamed filtered page.
        try await cinema.setInMyList(true, for: second)
        let myList = try #require(cinema.shelves.first { $0.kind == .myList })
        actions.jump(try #require(CinemaPageRules.jump(for: myList.kind)))
        expectHeader(FL("我的片单"))
        try await cinema.setInMyList(false, for: second)
        #expect(cinema.filteredTitles.isEmpty && !cinema.shelves.contains { $0.kind == .myList })
        expectHeader(FL("我的片单"))
        try await clickBack()
        #expect(!cinema.myListOnly)
        expectReset()
    }

    @Test func jellyfinPosterCacheKeepsNinetyTwoXPosters() async throws {
        let rig = try Scratch()
        defer { rig.close() }
        let state = rig.drive()
        let width = CGFloat(NASBrowserState.posterPixelWidth)
        let image = NSImage(size: CGSize(width: width, height: width / FlayerMetrics.posterAspect))
        let items = try (0..<90).map { i -> MediaServerItem in
            let sample = ["Id": "cached-\(i)", "Name": "晴空物语", "Type": "Movie"] // l10n-ignore
            return try JSONDecoder().decode(MediaServerItem.self, from: JSONEncoder().encode(sample))
        }
        let images = Dictionary(uniqueKeysWithValues: items.map { ($0.id, image) })
        state.seedForSnapshot(selection: nil, items: items, totalItems: items.count, posters: images)
        var retained = 0
        for item in items { if await state.poster(for: item) === image { retained += 1 } }
        #expect(retained == 90, "the shipped cache, with actual tile byte accounting, must keep all 90 posters")
    }

    @Test func failedCinemaPageDrawsNoSecondLineForEitherGenericFailure() throws {
        for language: FlayerL10n.Language in [.zhHans, .de, .fr, .ru] {
            try FlayerL10n.$override.withValue(language) {
                @MainActor func block(_ error: String) throws -> (CGRect, [UInt8]) {
                    let measurement = Measurements()
                    let view = page(CinemaPageInput(hasLoadedOnce: false, lastError: error))
                        .environment(\.flayerLayoutProbe) { measurement.frames[$0] = $1 }
                    return try hosted(view, width: 900, height: 710) { host in
                        let rect = try #require(measurement.frames["emptyState.block"])
                        return (rect, clip(try pixels(host), rect))
                    }
                }
                let (base, blank) = try block(" ")
                #expect(!blank.isEmpty)
                let (rect, image) = try block(CinemaError.invalidRecord.localizedDescription)
                #expect(rect == base && image == blank, "the real failed area must paint only its generic heading")
                let (specific, specificImage) = try block(CinemaError.sourceUnavailable.localizedDescription)
                #expect(specific.height > base.height && specificImage != blank, "a real distinct cause still appears below the heading")
            }
        }
    }

    @Test func realCinemaDetailLayerPaintsTheGroundAtFourPointsBeforeStickyPlay() throws {
        let rig = try Scratch()
        defer { rig.close() }
        let movie = title()
        let detail = CinemaTitleDetail(title: movie, homeTitle: nil, sourceCopies: [],
                                       episodes: (1...30).map { CinemaEntry(id: "row-\($0)", title: movie.title, season: 1, episode: $0) },
                                       memberFilms: [], vodDetail: nil, creatorDetail: nil, overview: nil, badges: [],
                                       genres: [], genreNames: [], categoryDisplayName: movie.category.displayName)
        rig.session.snapshotCinemaDetail = CinemaDetailFixture(data: CinemaDetailData(title: movie, detail: detail))
        let m = Measurements(), width: CGFloat = 900
        let layer = CinemaDetailLive(session: rig.session, layout: HomeLayout.frame(windowWidth: width, sidebarHidden: true),
                                     page: .cinema, selectPage: { _ in })
            .environment(\.flayerLayoutProbe) { m.frames[$0] = $1 }
        try hosted(layer, width: width, height: 470) { host in
            func findScroll(_ node: NSView) -> NSScrollView? {
                if let scroll = node as? NSScrollView, (scroll.documentView?.frame.height ?? 0) > scroll.contentSize.height + 20 { return scroll }
                for child in node.subviews { if let found = findScroll(child) { return found } }
                return nil
            }
            let scroll = try #require(findScroll(host)), document = try #require(scroll.documentView)
            #expect(m.frames["home.top.ground"] == nil)
            let top = document.isFlipped ? document.bounds.minY : document.bounds.maxY - scroll.contentSize.height
            scroll.contentView.scroll(to: CGPoint(x: 0, y: document.isFlipped ? top + 4 : top - 4))
            scroll.reflectScrolledClipView(scroll.contentView)
            settle(host)
            let bar = try #require(m.frames["home.top.ground"])
            #expect(bar.width >= width - 1 && bar.height >= FlayerMetrics.homeTopRowHeight - 1)
            #expect(m.frames["home.top.play"] == nil)
        }
        #expect(!rig.session.hasCinemaLoaded)
    }

    @Test func jellyfinRenderedCellsFillTheRowAndBoundTheDecodedPosterAtTwoX() throws {
        let rig = try Scratch()
        defer { rig.close() }
        let state = rig.drive()
        let items = try (0..<8).map { i -> MediaServerItem in
            let sample = ["Id": "item-\(i)", "Name": "时轨之门", "Type": "Movie"] // l10n-ignore
            return try JSONDecoder().decode(MediaServerItem.self, from: JSONEncoder().encode(sample))
        }
        state.seedForSnapshot(selection: nil, items: items, totalItems: items.count)
        let next = CGFloat(FlayerMetrics.homeMinimumColumns + 1) * FlayerMetrics.homeTileMin
            + CGFloat(FlayerMetrics.homeMinimumColumns) * FlayerMetrics.homeTileGap
        for width in [next - 1, next, next + 1, 760, 1080] {
            let m = measured(NASLibraryGrid(state: state, innerWidth: width), width: width, height: 1400)
            let count = HomeLayout.columnCount(innerWidth: width)
            let cells = try (0..<count).map { i in try #require(m["nas.library.poster.item-\(i)"]) }
            let first = try #require(cells.first), last = try #require(cells.last)
            #expect(abs(first.minX) <= 1 && abs(last.maxX - width) <= 1)
            #expect(cells.allSatisfy { abs($0.minY - first.minY) <= 1 && abs($0.width - first.width) <= 1 })
            for pair in zip(cells, cells.dropFirst()) {
                #expect(abs(pair.1.minX - pair.0.maxX - FlayerMetrics.homeTileGap) <= 1)
            }
            #expect(CGFloat(NASBrowserState.posterPixelWidth) >= 2 * first.width - 1)
            if width == next - 1 { #expect(CGFloat(NASBrowserState.posterPixelWidth) <= 2 * first.width + 2) }
        }
    }

    @Test func noDataCaptionFitsTheActualMinimumGridCellInAllTenLanguages() throws {
        let name = "时轨之门.mkv" // l10n-ignore
        let entry = NetworkShareEntry(url: URL(fileURLWithPath: "/fixture/" + name), name: name, kind: .media, size: 0, modified: nil)
        let item = DriveItemData.make(entry: entry, episode: nil, episodeTitle: nil, watch: nil, folder: nil)
        let available = DriveGridMetrics.minimumTileWidth - 2 * FlayerSpace.xs
        for language in FlayerL10n.Language.allCases {
            try FlayerL10n.$override.withValue(language) {
                let tile = DriveGridTileBody(item: item, state: .noData, image: nil, context: .init())
                let caption = try #require(tile.caption)
                let natural = FlayerFit.textWidth(caption, font: FlayerFit.nsFont(.cardCaption))
                #expect(natural <= available, "\(language.rawValue): \(caption) \(natural)pt > \(available)pt")
            }
        }
    }

    @Test func realDriveCapsuleKeepsOnlyTheDistinguishingTailAndTheFullBackLabel() throws {
        let rig = try Scratch()
        defer { rig.close() }
        let prefix = String(repeating: "时轨之门 ", count: 36) // l10n-ignore
        let folder = URL(fileURLWithPath: "/fixture/parent"), child = folder.appendingPathComponent("child")
        for language: FlayerL10n.Language in [.de, .fr, .ru] {
            try FlayerL10n.$override.withValue(language) {
                let width: CGFloat = 520
                @MainActor func sample(_ tail: String) throws -> (Pixels, CGRect) {
                    let state = rig.drive()
                    let parent = prefix + tail
                    state.seedForSnapshot(selection: .volume(folder),
                                          path: [.init(title: parent, target: .folder(folder)),
                                                 .init(title: "雾港的回声", target: .folder(child))], // l10n-ignore
                                          error: FL("连接超时"))
                    let m = Measurements()
                    let browser = DriveBrowserView(session: rig.session, host: .page, state: state, preferences: rig.preferences)
                    // These are the actual button and the full text bound to both help and accessibilityLabel.
                    #expect(browser.folderBackButton.title == parent && browser.folderBackButton.truncationMode == .middle)
                    #expect(browser.folderBackLabel == FL("返回 \(verbatim: parent)"))
                    let view = browser.environment(\.flayerLayoutProbe) { m.frames[$0] = $1 }
                    return try hosted(view, width: width, height: 620) { host in
                        let back = try #require(m.frames["drive.header.back"])
                        let cap = (width - 2 * FlayerSpace.lg) * HomeBackBarGeometry.stickyShare
                        #expect(back.width > 2 * FlayerMetrics.chipHeight && back.width <= cap + 1)
                        let label = try #require(m.frames["flayer.pill.label." + parent])
                        #expect(label.minX > back.minX && label.maxX <= back.maxX)
                        let trailing = try #require(m.frames["drive.header.actions"])
                        let options = try #require(m.frames["drive.header.options"])
                        #expect(abs(trailing.height - FlayerMetrics.compactFieldHeight) < 0.5)
                        #expect(abs(options.midY - trailing.midY) < 0.5 && options.maxX <= width - FlayerSpace.lg + 1)
                        return (try pixels(host), label)
                    }
                }
                let (first, a) = try sample("星环战记"), (second, b) = try sample("晴空物语") // l10n-ignore
                let common = a.intersection(b)
                #expect(common.width > 12 && common.height > 4)
                let suffix = CGRect(x: common.midX, y: common.minY, width: common.width / 2, height: common.height)
                let firstInk = clip(first, suffix), secondInk = clip(second, suffix)
                #expect(!firstInk.isEmpty && firstInk != secondInk, "changing only a far-away suffix changes the ink at the same painted coordinates")
            }
        }
    }

    @Test func driveRootSubtitleTracksSourcesAndOnlyTheFirstEmptyActionIsPrimary() throws {
        let rig = try Scratch()
        defer { rig.close() }
        let width: CGFloat = 760, height: CGFloat = 520
        let primary = try pixels(Rectangle().fill(FlayerToken(role: .prominentFill)), width: 20, height: 20)
        for hasSource in [false, true] {
            let volumes = hasSource ? [URL(fileURLWithPath: "/fixture/volume")] : []
            let state = rig.drive(volumes)
            state.seedForSnapshot(selection: nil, volumes: volumes)
            let m = Measurements()
            let view = DriveBrowserView(session: rig.session, host: .page, state: state, preferences: rig.preferences)
                .environment(\.flayerLayoutProbe) { m.frames[$0] = $1 }
            try hosted(view, width: width, height: height) { host in
                #expect((m.frames["drive.header.rootSubtitle"] != nil) == hasSource)
                #expect(m.frames["drive.header.breadcrumb"] == nil)
                if !hasSource {
                    let server = try #require(m.frames["flayer.pill.label." + FL("添加服务器…")])
                    let share = try #require(m.frames["flayer.pill.label." + FL("添加共享…")])
                    #expect(server.maxX < share.minX && abs(server.midY - share.midY) <= 1)
                    let bmp = try pixels(host)
                    #expect(colorCount(bmp, in: server.insetBy(dx: -3, dy: -3), like: primary) > 24)
                    #expect(colorCount(bmp, in: share.insetBy(dx: -3, dy: -3), like: primary) == 0)
                }
            }
        }
    }

    @Test func listAndGridActuallyPaintTheNoDataCaptionWithWarningText() throws {
        let name = "时轨之门.mkv" // l10n-ignore
        let entry = NetworkShareEntry(url: URL(fileURLWithPath: "/fixture/" + name), name: name, kind: .media, size: 0, modified: nil)
        let item = DriveItemData.make(entry: entry, episode: nil, episodeTitle: nil, watch: nil, folder: nil)
        let warningText = try pixels(FlayerPalette.warningText, width: 20, height: 20)
        let warning = try pixels(FlayerPalette.warning, width: 20, height: 20)
        let m = Measurements()
        let row = DriveListRowBody(item: item, state: .noData, image: nil, context: .init(hoveredOverride: false))
            .fixedSize(horizontal: false, vertical: true)
            .environment(\.flayerLayoutProbe) { m.frames[$0] = $1 }
        try hosted(row, width: 650, height: 126) { host in
            let text = try #require(m.frames["drive.list.noData"]), bmp = try pixels(host)
            #expect(colorCount(bmp, in: text, like: warningText) > 2)
            #expect(colorCount(bmp, in: text, like: warning) == 0)
        }
        let width = Int(DriveGridMetrics.minimumTileWidth)
        let tile = DriveGridTileBody(item: item, state: .noData, image: nil, context: .init(hoveredOverride: false))
            .fixedSize(horizontal: false, vertical: true)
        let img = try pixels(tile, width: width, height: 185)
        let belowPoster = ceil(CGFloat(width) * 9 / 16) + FlayerSpace.lg
        let caption = CGRect(x: 0, y: belowPoster, width: CGFloat(width), height: 185 - belowPoster)
        #expect(colorCount(img, in: caption, like: warningText) > 2)
        #expect(colorCount(img, in: caption, like: warning) == 0)
    }

    @Test func scanningEmptyDoesNotDrawTheIdleGlyphAndOffersOneStopControl() throws {
        let source = CinemaSource(id: "fixture", kind: .webDAV, name: "fixture", path: "/fixture")
        let input = CinemaPageInput(hasLoadedOnce: true, sources: [source], scanningCount: 1)
        let m = Measurements(), width: CGFloat = 780, height: CGFloat = 660
        let label = FL("停止扫描")
        var stopped = 0, actions = CinemaPageActions()
        actions.stopScan = { stopped += 1 }
        let body = page(input, actions: actions) { m.frames[$0] = $1 }
        let state = body.scanningEmptyState(count: 1)
        #expect(state.isBusy && state.actionTitle == label && state.secondActionTitle == nil && state.secondAction == nil)
        let stop = try #require(state.action)
        stop()
        #expect(stopped == 1)
        let view = body.environment(\.flayerLayoutProbe) { m.frames[$0] = $1 }
        let accent = try pixels(FlayerPalette.accent, width: 20, height: 20)
        try hosted(view, width: width, height: height) { host in
            let tile = try #require(m.frames["emptyState.tile"])
            let button = try #require(m.frames["flayer.pill.label." + label])
            let header = try #require(m.frames["controls"])
            #expect(button.minY > header.maxY && m.frames["scan"] == nil && m.frames["stop"] == nil)
            #expect(colorCount(try pixels(host), in: tile, like: accent) == 0)
        }
        let idle = FlayerEmptyState(symbol: "arrow.clockwise", title: FL("正在扫描 \(1) 个来源"), scale: .adaptive)
            .environment(\.flayerLayoutProbe) { m.frames[$0] = $1 }
        try hosted(idle, width: width, height: 380) { host in
            let tile = try #require(m.frames["emptyState.tile"])
            #expect(colorCount(try pixels(host), in: tile, like: accent) > 1, "the assertion distinguishes an idle glyph from the scanning state")
        }
    }

    @Test func realAddAndDriveFailureNoticesUseDifferentStatusColorsAndSurfaceBodyType() throws {
        let rig = try Scratch()
        defer { rig.close() }
        let message = FL("连接超时")
        let live = try pixels(FlayerPalette.live, width: 20, height: 20)
        let warning = try pixels(FlayerPalette.warning, width: 20, height: 20)
        let m = Measurements()
        let dialog = CinemaSourcesDialogBody(data: CinemaSourcesData(error: message), actions: .init())
            .environment(\.flayerLayoutProbe) { m.frames[$0] = $1 }
        try hosted(dialog, width: FlayerMetrics.cinemaSourcesDialogWidth, height: 580) { host in
            let notice = try #require(m.frames["cinema.sources.addError"]), bmp = try pixels(host)
            #expect(colorCount(bmp, in: notice, like: live) > 1)
            #expect(colorCount(bmp, in: notice, like: warning) == 0)
        }
        let state = rig.drive()
        let folder = URL(fileURLWithPath: "/fixture/parent")
        state.seedForSnapshot(selection: .volume(folder), path: [.init(title: "时轨之门", target: .folder(folder))], // l10n-ignore
                              error: message, disconnected: true)
        let drive = DriveBrowserView(session: rig.session, host: .page, state: state, preferences: rig.preferences)
            .environment(\.flayerLayoutProbe) { m.frames[$0] = $1 }
        try hosted(drive, width: 900, height: 650) { host in
            let notice = try #require(m.frames["drive.notice.disconnected"]), bmp = try pixels(host)
            #expect(colorCount(bmp, in: notice, like: warning) > 1)
            #expect(colorCount(bmp, in: notice, like: live) == 0)
            let label = try #require(m.frames["drive.notice.detail"])
            let body = NSHostingView(rootView: Text(message).flayerFont(.surfaceBody).environment(\.flayerTextScale, 1)).fittingSize.height
            let caption = NSHostingView(rootView: Text(message).flayerFont(.cardCaption).environment(\.flayerTextScale, 1)).fittingSize.height
            #expect(abs(label.height - body) <= 1 && abs(label.height - caption) > 1)
        }
    }

    @Test func sourcesRowPaintsOnlyTheFreshScanSummaryButKeepsFullHelpAndSpeech() throws {
        for language: FlayerL10n.Language in [.de, .fr, .ru] {
            try FlayerL10n.$override.withValue(language) {
                let source = CinemaSource(id: "fixture", kind: .webDAV, name: "fixture", path: "/fixture", isOnline: true)
                let parts = FL("\(verbatim: source.kind.displayName) · \(0) 部")
                let reason = FL("连接超时") + String(repeating: " X", count: 60)
                let full = FL("上次扫描出错：\(verbatim: reason)") + " · " + parts
                func data(scanning: Bool, reason: String) -> CinemaSourcesData {
                    CinemaSourcesData.make(sources: [source], summaries: [source.id: .init(entryCount: 0, lastScannedAt: .distantPast, lastError: reason)],
                                           titles: [], scanning: scanning ? [source.id] : [], excluded: [], drives: [], organizerOn: false,
                                           isLoaded: true, page: .list, tab: .sources, isAdding: false, error: nil)
                }
                @MainActor func textArea(_ data: CinemaSourcesData, expected: String? = nil) throws -> [UInt8] {
                    if let expected {
                        let row = try #require(data.rows.first)
                        #expect(row.helpText == full && row.accessibilityValue == expected)
                        #expect(row.displayedSubtitle == (row.isScanning ? parts : full))
                    }
                    let m = Measurements()
                    let view = CinemaSourcesDialogBody(data: data, actions: .init(), rowMeasurement: { m.frames[$0] = $1 })
                    return try hosted(view, width: FlayerMetrics.cinemaSourcesDialogWidth, height: 590) { host in
                        let text = try #require(m.frames["text"])
                        return clip(try pixels(host), CGRect(x: text.minX + FlayerSpace.xl, y: text.minY,
                                                            width: 230, height: text.height))
                    }
                }
                let failed = data(scanning: false, reason: reason)
                #expect(failed.rows.first?.subtitle == full)
                let failedInk = try textArea(failed, expected: full)
                var oldOrder = failed
                oldOrder.rows[0].subtitle = parts + " · " + FL("上次扫描出错：\(verbatim: reason)")
                #expect(failedInk != (try textArea(oldOrder)), "the error-first ordering affects actual text pixels")
                let changedReason = FL("磁盘读取超时") + String(repeating: " Y", count: 60)
                let scanning = try textArea(data(scanning: true, reason: reason), expected: FL("正在扫描…") + " · " + full)
                let scanningDifferentHistory = try textArea(data(scanning: true, reason: changedReason))
                #expect(!scanning.isEmpty && scanning == scanningDifferentHistory, "changing the previous failure must not change the displayed text while scanning")
            }
        }
    }
}
