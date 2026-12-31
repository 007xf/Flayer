import AppKit
import SwiftUI
import Testing
@testable import Flayer

/// The cinema and its title page on the ground of the window, walked with real clicks and keys.
@Suite("Cinema in the room", .serialized)
@MainActor struct CinemaRoomTests {
    private static let size = CGSize(width: 1180, height: 760)

    private static func column(of window: CGSize) -> CGSize { CGSize(width: RoomLayout.frame(windowSize: window).contentWidth, height: window.height) }

    @MainActor private final class Seen { var actions: [String] = [], focused: String?, header: [String: CGRect] = [:] }

    private func title(_ name: String, progress: Double? = nil) -> CinemaTitle {
        var entry = CinemaEntry(id: name, sourceID: "s", title: name, isFilm: true, category: .movie,
                                stableURL: URL(fileURLWithPath: "/fixture/one.mkv", isDirectory: false))
        entry.availability = CinemaAvailability.available
        return CinemaTitle(id: name, title: name, year: 2014, category: .movie, entries: [entry], primaryEntryID: name, watchProgress: progress)
    }

    private var titles: [CinemaTitle] { ["时轨之门", "星环战记", "晴空物语", "雾港的回声"].enumerated().map { title($1, progress: $0 == 0 ? 0.4 : nil) } }

    private func input(scanning: Int = 0) -> CinemaPageInput {
        CinemaPageInput(hasLoadedOnce: true, sources: [CinemaSource(id: "s", kind: .localFolder, name: "A", path: "/a")], allTitles: titles, filteredTitles: titles,
                        hero: titles.prefix(2).map { CinemaHeroItem(title: $0) },
                        shelves: [CinemaShelf(id: "movies", title: FL("电影"), titles: titles, kind: .movies)], scanningCount: scanning)
    }

    /// `focused`: the film whose poster has the keyboard from the start, as after its title page was closed.
    private func withPage(_ input: CinemaPageInput, size: CGSize = size, scale: CGFloat = 1, stageModel: RoomStage? = nil, focused: String? = nil,
                          monitor: FlayerWindowController? = nil, _ run: (Seen, RoomPageStage) async throws -> Void) async throws {
        let seen = Seen()
        var actions = CinemaPageActions()
        actions.play = { title, fromStart in seen.actions.append((fromStart ? "restart." : "play.") + title.id) }
        actions.openDetail = { title, _ in seen.actions.append("detail." + title.id) }
        actions.heroPage = { seen.actions.append("hero.\($0)") }
        actions.focusChanged = { seen.focused = $0 }
        actions.setMode = { seen.actions.append("mode.\($0.rawValue)") }
        actions.manageSources = { seen.actions.append("sources") }
        actions.toggleFullBrowse = { seen.actions.append("browse") }
        let layout = HomeLayout.frame(windowWidth: size.width)
        let data = CinemaPageData.make(input)
        let page = CinemaPageBody(data: data, layout: layout, draft: .constant(""), searchExpanded: .constant(false),
                                  restore: focused.map { CinemaFocusRestore(titleID: $0, serial: 1) },
                                  artwork: CinemaPageLive.artwork(of: CinemaPageFixture(data: data)), actions: actions,
                                  headerMeasurement: { seen.header[$0] = $1 })
            .environment(\.roomFrame, RoomLayout.frame(windowSize: size)).environment(\.roomStage, stageModel)
        let stage = await RoomPageStage(page, size: Self.column(of: size), textScale: scale, monitor: monitor)
        defer { stage.close() }
        #expect(await stage.until { stage.frames["cinema.hero.play"] != nil || !stage.frames.isEmpty })
        try await run(seen, stage)
    }

    /// The button in the corner of a poster of the wall is made for the pointer: before it comes and after it has gone, that corner plays the film as the rest does.
    @Test func theDetailButtonOfTheWallIsThereOnlyUnderThePointer() async throws {
        var asked: [String] = []
        var actions = CinemaPageActions()
        actions.play = { _, _ in asked.append("play") }
        actions.openDetail = { _, _ in asked.append("detail") }
        let stage = await RoomPageStage(CinemaTile(title: title("One"), surface: .wall, artwork: CinemaArtwork(), actions: actions).frame(width: 160).flayerLayoutProbe("tile").padding(20),
                                        size: CGSize(width: 260, height: 400))
        defer { stage.close() }
        let tile = try #require(stage.frames["tile"]), inset = FlayerMetrics.posterBadgeInset + FlayerMetrics.rowButton / 2
        let corner = CGPoint(x: tile.maxX - inset, y: tile.minY + inset), away = CGPoint(x: 250, y: 390)
        for (point, wanted) in [(away, "play"), (corner, "detail"), (away, "play")] {
            try await stage.hover(at: point)
            await stage.settle(30)
            try await stage.click(at: corner)
            #expect(asked.last == wanted, "the pointer at \(point): \(asked)")
        }
        #expect(asked.count == 3)
    }

    @Test func theFirstScreenHasTheFilmAndTheHeadOfOneShelf() async throws {
        try await withPage(input()) { _, stage in
            let play = try #require(stage.frames["cinema.hero.play"]), detail = try #require(stage.frames["cinema.hero.detail"])
            #expect(play.minX == 32 && abs(play.maxY - 442) <= 1 && detail.size == CGSize(width: 42, height: 42), "\(play)")
            let first = try #require(stage.frames["cinema.shelf.movies.时轨之门"]), second = try #require(stage.frames["cinema.shelf.movies.星环战记"]) // l10n-ignore
            #expect(abs(first.minX - 32) <= 0.5 && first.minY > play.maxY + RoomMetrics.heroShelfGap && first.minY < 760, "\(first)")
            #expect(second.minX > first.maxX)
            _ = try stage.picture()
        }
    }

    @Test func theFilmOfTheHeroIsOnTheGround() async throws {
        let model = RoomStage()
        try await withPage(input(), stageModel: model) { _, stage in
            #expect(await stage.until { model.subject.id == "时轨之门" }) // l10n-ignore
            #expect(model.focus == .clear)
        }
    }

    @Test func theHeroPlaysAndOpensAndAClickOnAPosterOpensItsPage() async throws {
        try await withPage(input()) { seen, stage in
            try await stage.click("cinema.hero.play")
            try await stage.click("cinema.hero.detail")
            #expect(seen.actions == ["play.时轨之门", "detail.时轨之门"]) // l10n-ignore
            seen.actions = []
            let poster = try #require(stage.frames["cinema.shelf.movies.星环战记"]) // l10n-ignore
            try await stage.click(at: CGPoint(x: poster.midX, y: min(poster.minY + 40, 740)))
            #expect(await stage.until { !seen.actions.isEmpty })
            #expect(seen.actions == ["detail.星环战记"]) // l10n-ignore
        }
    }

    /// Every piece of the first screen that holds words: wholly inside the window, and as wide and as high as its words are.
    @Test func nothingIsCutOffWithLargeTextInANarrowWindow() async throws {
        let size = CGSize(width: 640, height: 720), scale = FlayerTextSize.largest.scale
        var narrow = input(scanning: 2)
        narrow.isNarrow = true
        try await withPage(narrow, size: size, scale: scale) { seen, stage in
            let play = try #require(stage.frames["cinema.hero.play"]), detail = try #require(stage.frames["cinema.hero.detail"])
            #expect(play.minX >= 0 && play.maxX <= size.width && detail.minX >= 0 && detail.maxX <= size.width, "\(play) \(detail)")
            let scan = try #require(seen.header["scan"], "the scan can be seen and stopped"), more = try #require(seen.header["more"])
            #expect(scan.minX >= 0 && scan.maxX <= more.minX && more.maxX <= size.width && scan.height == RoomMetrics.topBarHeight, "\(scan) \(more)")
            @MainActor func words(_ id: String, _ text: String, _ font: NSFont, tracking: CGFloat = 0) throws {
                let frame = try #require(stage.frames[id], "no \(id)")
                #expect(frame.minX >= 0 && frame.maxX <= size.width, "\(id) \(frame)")
                #expect(frame.width + 1 >= FlayerFit.textWidth(text, font: font) + CGFloat(text.count) * tracking * font.pointSize && frame.height + 1 >= font.ascender - font.descender, "\(id) is cut: \(frame)")
            }
            let hero = try #require(narrow.hero.first).title
            try words("room.hero.title", hero.title, .systemFont(ofSize: RoomLayout.frame(windowSize: size).titleSize * scale, weight: .bold), tracking: FlayerTextStyle.roomTitle.tracking)
            try words("room.hero.meta", CinemaPageRules.heroFacts(hero), FlayerFit.nsFont(.roomMeta, scale: scale))
            try words("room.shelf.title." + FL("电影"), FL("电影"), FlayerFit.nsFont(.roomShelf, scale: scale))
            let pager = try #require(stage.frames["cinema.hero.pager"])
            #expect(pager.minX >= 0 && pager.maxX <= size.width && pager.width >= 2 * RoomMetrics.rowButton && pager.height >= RoomMetrics.rowButton, "\(pager)")
        }
    }

    // MARK: The keyboard

    private static func vertical(_ view: NSView) -> NSScrollView? {
        if let scroll = view as? NSScrollView, (scroll.documentView?.frame.height ?? 0) > scroll.contentSize.height + 100 { return scroll }
        return view.subviews.lazy.compactMap(vertical).first
    }

    private func films(_ prefix: String, _ count: Int) -> [CinemaTitle] { (0..<count).map { title("\(prefix) \($0)") } }

    @Test func goingUpFromTheFirstShelfShowsTheFirstScreenAgain() async throws {
        var page = input()
        let second = films("晴空物语", 4), third = films("雾港的回声", 4) // l10n-ignore
        page.shelves += [CinemaShelf(id: "b", title: "B", titles: second, kind: .series), CinemaShelf(id: "c", title: "C", titles: third, kind: .recentlyAdded)]
        let hero = titles[0].id
        page.shelves[0].titles.removeFirst()
        try await withPage(page, focused: "星环战记") { seen, stage in // l10n-ignore
            #expect(await stage.until { seen.focused == "星环战记" }) // l10n-ignore
            let scroll = try #require(Self.vertical(stage.host))
            try await stage.press("\u{F701}", code: 125)
            #expect(await stage.until { seen.focused == second[0].id })
            #expect(await stage.until { scroll.contentView.bounds.minY > 100 }, "the second shelf is brought into view")
            try await stage.press("\u{F700}", code: 126)
            #expect(await stage.until { seen.focused == "星环战记" }) // l10n-ignore
            try await stage.press("\u{F700}", code: 126)
            #expect(await stage.until { seen.focused == hero })
            #expect(await stage.until { abs(scroll.contentView.bounds.minY) <= 0.5 }, "\(scroll.contentView.bounds)")
            let name = try #require(stage.frames["room.hero.title"])
            #expect(name.minY >= RoomMetrics.pageTop && name.maxY < 760, "the whole name is under the top row: \(name)")
        }
    }

    /// The page as it stands under a detail layer: a request for the focus can come while it is on screen.
    private struct Covered: View {
        let data: CinemaPageData, actions: CinemaPageActions
        @ObservedObject var restore: FlayerLocal<CinemaFocusRestore?>
        var body: some View {
            CinemaPageBody(data: data, layout: HomeLayout.frame(windowWidth: CinemaRoomTests.size.width), draft: .constant(""), searchExpanded: .constant(false),
                           restore: restore.value, artwork: CinemaPageLive.artwork(of: CinemaPageFixture(data: data)), actions: actions)
                .environment(\.roomFrame, RoomLayout.frame(windowSize: CinemaRoomTests.size))
        }
    }

    @Test(arguments: [CinemaDisplayMode.shelves, .posterWall]) func thePageStandsWhereItWasLeftWhenTheDetailCloses(_ mode: CinemaDisplayMode) async throws {
        var page = input()
        page.displayMode = mode
        page.hero = []
        let many = films("星环战记", 80) // l10n-ignore
        if mode == .posterWall { page.allTitles = many; page.filteredTitles = many } else {
            page.shelves = (0..<6).map { CinemaShelf(id: "s\($0)", title: "S\($0)", titles: Array(many[($0 * 4)..<($0 * 4 + 4)]), kind: .movies) }
        }
        let seen = Seen(), restore = FlayerLocal<CinemaFocusRestore?>(nil)
        var actions = CinemaPageActions()
        actions.focusChanged = { seen.focused = $0 }
        let stage = await RoomPageStage(Covered(data: CinemaPageData.make(page), actions: actions, restore: restore), size: Self.column(of: Self.size))
        defer { stage.close() }
        try await stage.scroll(to: 60)
        let scroll = try #require(Self.vertical(stage.host)), left = scroll.contentView.bounds.minY
        // A poster above the middle of the window and one below it: to centre either would move the page.
        for (serial, index) in [0, mode == .posterWall ? RoomLayout.frame(windowSize: Self.size).wall.columns : 4].enumerated() {
            restore.value = CinemaFocusRestore(titleID: many[index].id, serial: serial + 1, keepsPlace: true)
            #expect(await stage.until { seen.focused == many[index].id }, "\(seen.focused ?? "none")")
            try await Task.sleep(for: .milliseconds(400))
            await stage.settle()
            #expect(abs(scroll.contentView.bounds.minY - left) <= 0.5, "\(mode), \(index): from \(left) to \(scroll.contentView.bounds.minY)")
        }
    }

    /// Out first, then in: the page is gone before the detail begins to come, and waits for the detail on the way back.
    @Test func thePageSinksBeforeTheDetailComes() throws {
        let file = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Sources/Flayer/Flayer/Features/Cinema/CinemaPageView.swift")
        let source = try String(contentsOf: file, encoding: .utf8)
        #expect(source.contains(".animation(FlayerMotion.adaptive(showingDetail ? FlayerMotion.pageOut : FlayerMotion.page, reduceMotion: reduceMotion), value: showingDetail)"))
    }

    @Test(arguments: [CinemaDisplayMode.shelves, .posterWall]) func theKeysOfAPosterTheArrowsReached(_ mode: CinemaDisplayMode) async throws {
        var page = input()
        page.displayMode = mode
        page.hero = []
        let films = titles, surface: CinemaPosterRule.Surface = mode == .shelves ? .shelves : .wall
        func wanted(_ gesture: CinemaPosterRule.Gesture) -> [String] {
            CinemaPosterRule.outcome(gesture, on: surface) == .play ? ["play." + films[1].id] : ["detail." + films[1].id]
        }
        // The rule of the page: a click and Return do the same, and Space opens the title where Return plays.
        #expect(wanted(.returnKey) == [(mode == .shelves ? "detail." : "play.") + films[1].id] && wanted(.commandReturn) == ["play." + films[1].id])
        try await withPage(page, focused: films[0].id) { seen, stage in
            #expect(await stage.until { seen.focused == films[0].id })
            try await stage.press("\u{F703}", code: 124)
            #expect(await stage.until { seen.focused == films[1].id })
            try await stage.press("\r", code: 36)
            #expect(seen.actions == wanted(.returnKey), "Return, \(mode): \(seen.actions)")
            seen.actions = []
            try await stage.press("\r", code: 36, modifiers: .command)
            #expect(seen.actions == wanted(.commandReturn), "Return with the command key, \(mode): \(seen.actions)")
            seen.actions = []
            try await stage.press(" ", code: 49)
            #expect(seen.actions == wanted(.space), "Space, \(mode): \(seen.actions)")
        }
    }

    /// Only what is in sight is built: a poster that has the keyboard and is scrolled away must still be the place the arrows go on from.
    @Test func theArrowsGoOnFromAPosterThatWasScrolledFarAway() async throws {
        var page = input()
        let many = films("星环战记", 200) // l10n-ignore
        page.displayMode = .posterWall
        page.allTitles = many
        page.filteredTitles = many
        try await withPage(page, focused: many[0].id) { seen, stage in
            #expect(await stage.until { seen.focused == many[0].id })
            try await stage.scroll(to: 6000)
            #expect(seen.focused == many[0].id, "scrolling moves no focus: \(seen.focused ?? "none")")
            try await stage.press("\u{F703}", code: 124)
            #expect(await stage.until { seen.focused == many[1].id }, "\(seen.focused ?? "none")")
        }
        page = input()
        page.hero = []
        page.shelves = [CinemaShelf(id: "many", title: "Many", titles: many, kind: .movies)]
        try await withPage(page, focused: many[0].id) { seen, stage in
            #expect(await stage.until { seen.focused == many[0].id })
            try await stage.scroll(to: 8000, across: true)
            #expect(seen.focused == many[0].id, "\(seen.focused ?? "none")")
            try await stage.press("\u{F703}", code: 124)
            #expect(await stage.until { seen.focused == many[1].id }, "\(seen.focused ?? "none")")
        }
    }

    /// The arrows are the page's in any case; Space is not, unless a control says that it has the keyboard.
    @Test func aPosterThatWasScrolledFarAwayKeepsSpaceFromThePlayer() async throws {
        let f = try PlayerChromeFixture(), keys = RoomPageStage.monitor(for: f.session, page: .cinema), focus = f.session.ui.keyboardFocus
        var page = input()
        let many = films("星环战记", 200) // l10n-ignore
        page.displayMode = .posterWall
        page.allTitles = many
        page.filteredTitles = many
        try await withPage(page, focused: many[0].id, monitor: keys) { seen, stage in
            #expect(await stage.until { seen.focused == many[0].id })
            focus.setFocusMovedByKeyboard(true)
            try await stage.scroll(to: 6000)
            #expect(await stage.until { focus.owners.count == 1 })
            try await stage.press(" ", code: 49)
            try await stage.press("\u{F703}", code: 124)
            #expect(await stage.until { seen.focused == many[1].id }, "\(seen.focused ?? "none")")
            #expect(stage.takenByWindow.isEmpty && focus.owners.count == 1, "\(stage.takenByWindow)")
        }
    }

    @Test func theMoreButtonShowsItsMenuAndTheEntriesWork() async throws {
        let shown = HomeMenuAnchor.present
        defer { HomeMenuAnchor.present = shown }
        var menus: [NSMenu] = []
        HomeMenuAnchor.present = { menu, _, _ in menus.append(menu); return false }
        try await withPage(input()) { seen, stage in
            try await stage.click("cinema.header.more")
            let menu = try #require(menus.first)
            #expect(menus.count == 1)
            #expect(menu.items.map { $0.isSeparatorItem ? "-" : $0.title } == [FL("货架"), FL("海报墙"), "-", FL("管理来源"), "-", FL("全屏浏览")])
            #expect(menu.items.map(\.state) == [.on, .off, .off, .off, .off, .off] && menu.items.filter { !$0.isSeparatorItem }.allSatisfy { $0.isEnabled })
            for entry in [1, 3] { menu.performActionForItem(at: entry) }
            #expect(seen.actions == ["mode.\(CinemaDisplayMode.posterWall.rawValue)", "sources"], "\(seen.actions)")
        }
    }

    @Test func goingDownTheWallBringsRowsIntoSightThatWereNotBuilt() async throws {
        var page = input()
        let many = films("星环战记", 80) // l10n-ignore
        page.displayMode = .posterWall
        page.allTitles = many
        page.filteredTitles = many
        try await withPage(page, focused: many[0].id) { seen, stage in
            #expect(await stage.until { seen.focused == many[0].id })
            let columns = RoomLayout.frame(windowSize: Self.size).wall.columns, scroll = try #require(Self.vertical(stage.host))
            for row in 1...6 {
                try await stage.press("\u{F701}", code: 125)
                #expect(await stage.until { seen.focused == many[row * columns].id }, "row \(row): \(seen.focused ?? "nothing")")
            }
            #expect(await stage.until { scroll.contentView.bounds.minY > 4 * RoomLayout.frame(windowSize: Self.size).wall.posterWidth })
        }
    }

    @Test func aLongShelfBuildsOnlyThePostersInSightAndTheArrowsReachItsLast() async throws {
        var page = input()
        let many = films("星环战记", 40) // l10n-ignore
        page.hero = []
        page.shelves = [CinemaShelf(id: "many", title: "Many", titles: many, kind: .movies), CinemaShelf(id: "b", title: "B", titles: titles, kind: .series)]
        for scale in [CGFloat(1), FlayerTextSize.largest.scale] {
            try await withPage(page, scale: scale, focused: many[0].id) { seen, stage in
                #expect(await stage.until { seen.focused == many[0].id })
                let frame = RoomLayout.frame(windowSize: Self.size), visible = Int((frame.contentWidth / (frame.posterWidth + frame.pictureGap)).rounded(.up))
                let built = stage.frames.keys.filter { $0.hasPrefix("cinema.shelf.many.") }.count
                #expect(built >= visible - 1 && built <= visible + 4, "\(built) posters for \(visible) in sight")
                let tile = try #require(stage.frames["cinema.shelf.many." + many[0].id])
                #expect(tile.height <= CinemaShelvesView.rowHeight(posterWidth: frame.posterWidth, textScale: scale) + 0.5, "\(tile) fits the height the row is told")
                let below = try #require(stage.frames["cinema.shelf.b." + titles[0].id])
                for film in many.dropFirst() {
                    try await stage.press("\u{F703}", code: 124)
                    guard await stage.until({ seen.focused == film.id }) else { Issue.record("the arrows stop before \(film.id), at \(seen.focused ?? "nothing")"); return }
                }
                let last = try #require(stage.frames["cinema.shelf.many." + many[39].id])
                #expect(await stage.until { (stage.frames["cinema.shelf.many." + many[39].id]?.maxX ?? .infinity) <= Self.size.width }, "\(last)")
                #expect(stage.frames["cinema.shelf.b." + titles[0].id]?.minY == below.minY, "the row keeps its height while it is scrolled")
            }
        }
    }

    // MARK: The title page

    private func withDetail(_ change: (inout CinemaEntry) -> Void = { _ in }, _ run: (FlayerSession, Seen, RoomPageStage) async throws -> Void) async throws {
        let folder = try ArtworkTestSupport.scratchFolder("cinema-room-detail")
        defer { try? FileManager.default.removeItem(at: folder) }
        let library = MediaLibrary(databaseURL: folder.appendingPathComponent("library.sqlite"))
        defer { library.close() }
        let session = FlayerSession(controller: PlaybackCoordinator(
            configuration: .init(softwareRendering: true, audioEnabled: false, persistHistory: false),
            playlist: PlaylistStore(fileURL: folder.appendingPathComponent("playlist.json")), library: library))
        var movie = title("时轨之门", progress: 0.4) // l10n-ignore
        change(&movie.entries[0])
        let detail = CinemaTitleDetail(title: movie, homeTitle: movie.asHomeTitle(), sourceCopies: [], episodes: [], memberFilms: [], vodDetail: nil, creatorDetail: nil,
                                       overview: nil, badges: [], genres: [], genreNames: [], categoryDisplayName: movie.category.displayName)
        session.report(FlayerError(category: .network, message: FL("连接超时"), detail: "HTTP 404"))
        let seen = Seen()
        var actions = CinemaDetailActions()
        actions.play = { seen.actions.append($0 ? "restart" : "play") }
        actions.toggleMyList = { seen.actions.append("list") }
        let page = CinemaDetailBody(session: session, data: CinemaDetailData(title: movie, detail: detail),
                                    titleFixture: TitleDetailFixture(local: TitleDetailLocal(titleKey: "k", displayTitle: movie.title, kind: .film, files: [])), actions: actions)
            .environment(\.roomFrame, RoomLayout.frame(windowSize: Self.size))
        let stage = await RoomPageStage(page, size: Self.column(of: Self.size))
        defer { stage.close() }
        try await run(session, seen, stage)
        await session.controller.shutdown()
    }

    private func watched(duration: Double, position: Double) -> CinemaTitle {
        var film = title("时轨之门", progress: 0.4) // l10n-ignore
        film.entries[0].duration = duration
        film.entries[0].resumePosition = position
        return film
    }

    @Test func whatIsLeftOfAFilmIsInMinutesWhenItsLengthIsKnownAndInPercentOtherwise() {
        #expect(CinemaPageRules.heroRemaining(watched(duration: 7200, position: 2880)) == HomeRules.remainingText(seconds: 4320))
        #expect(CinemaPageRules.heroRemaining(watched(duration: 0, position: 0)) == FL("已看 \(verbatim: "40%")"))
        #expect(CinemaPageRules.heroRemaining(title("时轨之门")) == nil, "a film nobody started says nothing") // l10n-ignore
    }

    @Test func theTitlePageSaysHowMuchOfTheFilmIsLeft() async throws {
        let left = try #require(HomeRules.remainingText(seconds: 4320))
        try await withDetail({ $0.duration = 7200; $0.resumePosition = 2880 }) { _, _, stage in
            #expect(await stage.until { stage.frames["room.hero.remaining." + left] != nil })
        }
        try await withDetail { _, _, stage in
            #expect(await stage.until { stage.frames["room.hero.remaining." + FL("已看 \(verbatim: "40%")")] != nil })
        }
    }

    /// The picture behind this page fills the window; nothing of it may take a click from the card above the title.
    @Test func theButtonsOfTheErrorCardAndThoseUnderItAnswerClicks() async throws {
        // The button writes to the clipboard of whoever runs the tests: it must hold afterwards what it held before. Only the answer is
        // reported, never what is on it.
        @MainActor func held() -> [[String: Data]] {
            (NSPasteboard.general.pasteboardItems ?? []).map { item in Dictionary(item.types.map { ($0.rawValue, item.data(forType: $0) ?? Data()) }, uniquingKeysWith: { $1 }) }
        }
        let owners = try MainClipboardBackup(), before = held()
        defer { owners.restore() }
        try await pressTheErrorsButtons()
        let isUntouched = held() == before
        #expect(isUntouched, "the copied details are still on the clipboard")
    }

    private func pressTheErrorsButtons() async throws {
        let clipboard = try MainClipboardBackup()
        defer { clipboard.restore() }
        try await withDetail { session, seen, stage in
            #expect(session.openFailure != nil)
            #expect(stage.frames["cinema.detail.failure"] != nil)
            let close = "flayer.pill.label." + FL("关闭", context: "close"), copy = "flayer.pill.label." + FL("复制详情")
            #expect(stage.frames[copy] != nil && session.ui.osd == nil)
            try await stage.click(copy)
            #expect(session.ui.osd?.text == FL("错误详情已复制"))
            try await stage.click("cinema.detail.play")
            try await stage.click("cinema.detail.list")
            #expect(seen.actions == ["play", "list"])
            try await stage.click(close)
            #expect(await stage.until { session.ui.lastError == nil })
        }
    }

    @Test func theTitlePageStandsLikeEveryTitlePage() async throws {
        try await withDetail { session, _, stage in
            session.ui.lastError = nil
            await stage.settle()
            let frame = RoomLayout.frame(windowSize: Self.size)
            #expect(await stage.until { abs((stage.frames["cinema.detail.play"]?.maxY ?? 0) - frame.heroBottom - RoomMetrics.titlePageDrop) <= 1 })
            let play = try #require(stage.frames["cinema.detail.play"])
            #expect(play.minX == frame.leadInContent && abs(play.maxY - frame.heroBottom - RoomMetrics.titlePageDrop) <= 1, "\(play)")
        }
    }
}
