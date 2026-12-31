import AppKit
import os
import SwiftUI
import Testing
@testable import Flayer

/// 影视 in the room: which film is on the ground, what the light does, where the first shelf stands, and who may fetch a picture.
@Suite("VOD in the room", .serialized)
@MainActor struct VodRoomPageTests {
    private let first = VodFollowSamples.first, second = VodFollowSamples.second

    private func card(_ id: Int, _ kind: VodChartKind, title: String? = nil, poster: String? = nil) -> VodChartCard {
        VodChartCard(id: id, kind: kind, title: title ?? first, caption: "2026", rankChip: nil, posterURL: poster.flatMap(URL.init(string:)), spokenValue: "")
    }

    private func page(_ charts: VodChartsData, actions: VodChartsActions = .init(), modes: [VodPageMode] = [.search, .browse],
                      posters: ((VodChartCard) -> NSImage?)? = { _ in nil }) -> VodPageBody {
        var data = VodPageData(enabledSourceCount: 1)
        data.availability.charts = true
        return VodPageBody(data: data, draft: .constant(""), actions: VodPageActions(), modes: modes,
                           charts: { AnyView(VodChartsBody(data: charts, now: VodFollowSamples.date, posters: posters, actions: actions)) })
    }

    private func charts(_ count: Int) -> VodChartsData {
        VodChartsData(weekday: 1, today: 1, calendar: (1...count).map { card($0, .calendar, title: "\(first) \($0)") },
                      popular: (1...3).map { card($0, .popular, title: second) }, animeOnly: true, phase: .ready)
    }

    // MARK: The permission

    @Test func oneRuleDecidesWhetherAChartPictureMayBeFetched() {
        for consent: VodChartsTMDBConsent in [.allowed, .awaitsHomeNotice, .disabledInSettings] {
            #expect(VodChartsRules.allowsTMDBPicture(animeOnly: false, consent: consent) == (consent == .allowed))
            #expect(!VodChartsRules.allowsTMDBPicture(animeOnly: true, consent: consent), "the anime-only mode asks TMDB for nothing")
        }
        #expect(VodChartsRules.isTMDBPicture(card(1, .movies)) && !VodChartsRules.isTMDBPicture(card(1, .popular, poster: "https://img.invalid/a.jpg")))
        #expect(VodChartsRules.isTMDBPicture(card(1, .calendar, poster: "https://\(ArtworkService.tmdb.imageHost)/a.jpg")))
    }

    @Test func thePermissionFollowsTheSwitchesAtTheMomentItIsAsked() throws {
        let folder = try ArtworkTestSupport.scratchFolder("vod-room-permission")
        defer { try? FileManager.default.removeItem(at: folder) }
        let controller = PlaybackCoordinator(configuration: .init(softwareRendering: true, audioEnabled: false, persistHistory: false),
                                             playlist: PlaylistStore(fileURL: folder.appendingPathComponent("list.json")),
                                             library: MediaLibrary(databaseURL: folder.appendingPathComponent("db.sqlite")))
        let session = FlayerSession(controller: controller)
        let store = FlayerPreferencesStore(fileURL: folder.appendingPathComponent("prefs.json"))
        store.attach(to: session)
        let allowed: @MainActor () -> Bool = VodChartsRules.allowsTMDBPicture(in: session)
        for online in [true, false] {
            for animeOnly in [true, false] {
                store.value.onlinePosterMatching = online
                store.value.onlinePosterNoticeVersion = FlayerPreferences.currentOnlinePosterNoticeVersion
                store.value.vodSupply.options.animeOnlyCharts = animeOnly
                #expect(allowed() == (!animeOnly && store.value.allowsOnlinePosterMatching), "\(online) \(animeOnly)")
            }
        }
    }

    // MARK: The film

    @Test func aChartFilmIsNamedByItsChartAndNumberAndShowsItsPoster() {
        let image = NSImage(size: NSSize(width: 20, height: 30))
        let a = card(7, .calendar).roomSubject(poster: image), b = card(7, .popular).roomSubject(poster: image)
        #expect(a.id != b.id, "the same number in two charts is two films")
        #expect(a.source == .pictures(still: nil, poster: image))
        let rows = VodChartsRules.rows(for: charts(4))
        #expect(rows.map(\.kind) == [.calendar, .popular])
        #expect(VodChartsRules.current(nil, in: rows)?.place == .init(kind: .calendar, id: 1))
        #expect(VodChartsRules.current(.init(kind: .popular, id: 2), in: rows)?.place == .init(kind: .popular, id: 2))
        #expect(VodChartsRules.current(.init(kind: .popular, id: 99), in: rows)?.place == .init(kind: .calendar, id: 1), "a film that left the chart leaves the ground")
    }

    @Test func aFollowedSeriesTakesThePictureOfItsOwnTitleOnly() {
        let record = VodFollowSamples.record(first)   // of 2026
        func title(_ key: String, _ name: String, _ kind: HomeTitleKind, _ year: Int?) -> HomeTitle {
            var title = HomeFixtures.title("\(name).mkv")
            title.key = key; title.displayTitle = name; title.kind = kind; title.year = year
            return title
        }
        let film = title("film", first, .film, 2026), other = title("other", second, .series, 2026), old = title("old", first, .series, 1999)
        let own = title("own", first, .series, 2026), undated = title("undated", first, .series, nil)
        #expect(VodFollowListLive.title(for: record, among: [film, other, old, own])?.key == "own")
        #expect(VodFollowListLive.title(for: record, among: [film, other, old, undated])?.key == "undated")
        for wrong in [film, other, old] { #expect(VodFollowListLive.title(for: record, among: [wrong]) == nil, "\(wrong.key)") }
        #expect(VodFollowListLive.title(for: record, among: []) == nil)
        let rows = VodFollowSamples.list.rows
        #expect(VodFollowListBody.current(nil, in: rows)?.id == rows.first?.id)
        #expect(VodFollowListBody.current(rows[2].id, in: rows)?.id == rows[2].id)
        #expect(VodFollowListBody.current(UUID(), in: rows)?.id == rows.first?.id)
    }

    /// A shelf of the room builds all its tiles at once. Only those in sight may ask for their poster, as in the shelf before it.
    @Test func onlyThePostersInSightAreFetched() async throws {
        let asked = OSAllocatedUnfairLock(initialState: Set<URL>())
        let cache = VodPosterCache { request in
            if let url = request.url { asked.withLock { _ = $0.insert(url) } }
            return nil
        }
        var data = charts(4)
        data.calendar = (1...24).map { card($0, .calendar, poster: "https://img.invalid/\($0).jpg") }
        data.popular = nil
        let size = CGSize(width: 1100, height: 760), frame = RoomLayout.frame(windowSize: size, sidebarHidden: true)
        let stage = await RoomPageStage(page(data, posters: nil).environment(\.vodPosterCache, cache), size: size)
        let inSight = Int((frame.innerWidth + frame.margin) / (frame.posterWidth + frame.pictureGap)) + 1
        #expect(await stage.until { asked.withLock { $0.count } >= inSight - 1 })
        await stage.settle(20)
        let count = asked.withLock { $0.count }
        #expect(count <= inSight, "\(count) posters were asked for, \(inSight) are in sight")
        // The row runs on: what comes into sight is asked for, and only that.
        let row = try #require(Self.scrollView(in: stage.host) { ($0.documentView?.frame.width ?? 0) > $0.contentSize.width + 200 })
        row.contentView.scroll(to: NSPoint(x: row.contentView.bounds.minX + 3 * (frame.posterWidth + frame.pictureGap), y: row.contentView.bounds.minY))
        row.reflectScrolledClipView(row.contentView)
        #expect(await stage.until { asked.withLock { $0.count } >= count + 3 }, "the posters that came into sight were not asked for")
        await stage.settle(20)
        #expect(asked.withLock { $0.count } <= count + 4)
        stage.close()
    }

    // MARK: Places

    @Test func theFirstChartStandsAtTheLowerEdgeAndNothingMovesWhenItArrives() async throws {
        for size in [CGSize(width: 1180, height: 760), CGSize(width: 700, height: 600), CGSize(width: 1600, height: 1000)] {
            let frame = RoomLayout.frame(windowSize: size, sidebarHidden: true)
            var loading = charts(12); loading.calendar = nil; loading.popular = nil; loading.phase = .skeleton
            var tops = [CGFloat]()
            for data in [loading, charts(12)] {
                let stage = await RoomPageStage(page(data), size: size)
                let shelf = try #require(stage.frames["vod.chart.shelf.\(VodChartKind.calendar)"])
                #expect(abs(shelf.minY - frame.shelfTop(belowWords: true)) <= 1, "\(size): \(shelf.minY)")
                tops.append(shelf.minY)
                stage.close()
            }
            #expect(tops[0] == tops[1])
        }
    }

    @Test func aChartOpensAsAWallOnlyWhenThereIsMoreThanOneRowOfIt() async throws {
        #expect(!VodChartsRules.offersWall(count: 6, columns: 6) && VodChartsRules.offersWall(count: 7, columns: 6))
        let size = CGSize(width: 1100, height: 760)
        let stage = await RoomPageStage(page(charts(24)), size: size)
        let shelf = try #require(stage.frames["vod.chart.shelf.\(VodChartKind.calendar)"]), field = try #require(stage.frames["vod.search"])
        try await stage.click(at: CGPoint(x: shelf.minX + 20, y: shelf.minY + 12))
        #expect(await stage.until { stage.frames["vod.chart.wall.title"] != nil }, "the title of a long chart opens it")
        // The keyboard is on the way back now, or, after a press into it, in the empty search field: Escape closes the wall from both.
        for clickField in [false, true] {
            if clickField {
                try await stage.click(at: CGPoint(x: shelf.minX + 20, y: shelf.minY + 12))
                #expect(await stage.until { stage.frames["vod.chart.wall.title"] != nil })
                try await stage.click(at: CGPoint(x: field.midX, y: field.midY))
            }
            stage.forget()
            try await stage.press("\u{1b}", code: 53)
            #expect(await stage.until { stage.frames["vod.hero.search"] != nil }, "Escape goes back to the shelves (field: \(clickField))")
            await stage.settle()
            stage.forget()
        }
        stage.close()
    }

    @Test func theButtonsOfTheFilmDoWhatTheMenuOfItsTileDoes() async throws {
        var searched = [Int](), ahead = [Int](), actions = VodChartsActions()
        actions.open = { searched.append($0.id) }
        actions.upcoming = { ahead.append($0.id) }
        var data = charts(5)
        for allowed in [false, true] {
            data.allowsUpcoming = allowed
            let stage = await RoomPageStage(page(data, actions: actions), size: CGSize(width: 1100, height: 760))
            try await stage.click("vod.hero.search")
            #expect((stage.frames["vod.hero.upcoming"] != nil) == allowed)
            if allowed { try await stage.click("vod.hero.upcoming") }
            stage.close()
        }
        #expect(searched == [1, 1] && ahead == [1])
    }

    @Test func aSectionAloneIsATitleAndPressesNothing() async throws {
        let stage = await RoomPageStage(page(charts(5), modes: [.search]), size: CGSize(width: 1100, height: 760))
        let title = try #require(stage.frames["vod.mode.title"])
        #expect(title.width > 20 && title.height > 15 && title.minY >= RoomMetrics.pageTop - 1)
        #expect(!stage.frames.keys.contains { $0.hasPrefix("roomWords.\(FL("热门"))") })
        stage.close()
    }

    @Test func aLongNameLeavesRoomForWhatHappened() {
        let short = VodFollowColumns.fit(titles: [first], available: 560, textScale: 1)
        let long = VodFollowColumns.fit(titles: [String(repeating: first, count: 12)], available: 560, textScale: 1)
        #expect(!short.stacked && short.title == RoomMetrics.rowTitleWidth && !long.stacked && long.title == 560 - FlayerMetrics.vodFollowFactsWidth)
        #expect(VodFollowColumns.fit(titles: [first], available: 400, textScale: 1).stacked)
    }

    /// A film without a still stands sharp at the right: no button and no word of the list lies over it.
    @Test func theFollowLinesEndBeforeThePosterOnTheGround() async throws {
        for size in [CGSize(width: 700, height: 600), CGSize(width: 1100, height: 760), CGSize(width: 1600, height: 1000)] {
            let frame = RoomLayout.frame(windowSize: size, sidebarHidden: true)
            let poster = try #require(RoomGroundMaker.posterFrame(RoomGeometry(size: frame.size, contentX: frame.contentX)))
            var data = VodPageData(enabledSourceCount: 1, mode: .follow)
            data.availability.follow = true
            let list = VodFollowSamples.list
            let stage = await RoomPageStage(VodPageBody(data: data, draft: .constant(""), actions: VodPageActions(), modes: [.search, .follow],
                                                        sections: { _ in AnyView(VodFollowListBody(data: list)) }), size: size)
            let rows = stage.frames.filter { $0.key.hasPrefix("vod.follow.") }
            #expect(rows.count > list.rows.count)
            for (name, place) in rows { #expect(place.maxX <= poster.minX, "\(size) \(name): \(place)") }
            let row = try #require(rows["vod.follow.row.\(list.rows[0].id)"])
            #expect(abs(row.minX - (frame.lead - RoomMetrics.beamLead)) <= 1, "the name stands on the margin, the light begins before it")
            stage.close()
        }
    }

    private static func scrollView(in view: NSView, where fits: (NSScrollView) -> Bool) -> NSScrollView? {
        if let scroll = view as? NSScrollView, fits(scroll) { return scroll }
        for child in view.subviews { if let found = scrollView(in: child, where: fits) { return found } }
        return nil
    }

    // MARK: The keyboard

    /// The page with a state of its own, as the store gives it: a submitted search runs and then has results.
    private final class Model: ObservableObject {
        @Published var data: VodPageData
        @Published var draft = ""
        var results: [VodTitle] = []
        var closeWall: (() -> Void)?
        init(charts: Bool = true) {
            data = VodPageData(enabledSourceCount: 1)
            data.availability.charts = charts
        }
    }

    private struct Harness: View {
        @ObservedObject var model: Model
        let modes: [VodPageMode]
        let charts: VodChartsData
        var body: some View {
            var actions = VodPageActions()
            actions.selectMode = { model.data.mode = $0 }
            actions.wallOpened = { model.closeWall = $0 }
            actions.submit = { model.data.mode = .search; model.data.query = $0; model.data.phase = .loaded; model.data.results = model.results }
            return VodPageBody(data: model.data, draft: $model.draft, posters: { _ in nil }, actions: actions, modes: modes,
                               sections: { mode in AnyView(Text(verbatim: "\(mode)").flayerLayoutProbe("section.\(mode)")) },
                               charts: { AnyView(VodChartsBody(data: charts, now: VodFollowSamples.date, posters: { _ in nil })) })
        }
    }

    private func results(_ count: Int) -> [VodTitle] {
        (0..<count).map { VodTitle(id: "m:\($0)", titleKey: "k-\($0)", title: "\(first) \($0)", year: 2024, offers: []) }
    }

    @Test func theArrowsGoOnFromWordToWord() async throws {
        // Without a source the search field takes no keyboard; it would keep the key loop of a window off the screen to itself.
        let model = Model()
        model.data.enabledSourceCount = 0
        let stage = await RoomPageStage(Harness(model: model, modes: [.search, .browse, .follow, .creators], charts: charts(5)), size: CGSize(width: 1100, height: 760))
        stage.window.recalculateKeyViewLoop()
        for _ in 0..<12 where model.data.mode == .search {
            stage.window.selectNextKeyView(nil)
            await stage.settle()
            try await stage.press("\u{F703}", code: 124)
        }
        #expect(model.data.mode == .browse, "the first arrow")
        try await stage.press("\u{F703}", code: 124)
        #expect(model.data.mode == .follow, "the second arrow: the words kept the keyboard")
        try await stage.press("\u{F703}", code: 124)
        #expect(model.data.mode == .creators && stage.frames["section.creators"] != nil)
        try await stage.press("\u{F702}", code: 123)
        #expect(model.data.mode == .follow, "and back out of the section that scrolls itself")
        stage.close()
    }

    /// A new search from 追更 or from the charts, without Return in the field, begins at its head, and so does coming back to it.
    @Test(arguments: [VodPageMode.follow, .search]) func aNewSearchDoesNotStandWhereTheOneBeforeWasLeft(from start: VodPageMode) async throws {
        let model = Model()
        model.data.query = first; model.data.phase = .loaded; model.data.results = results(60)
        let stage = await RoomPageStage(Harness(model: model, modes: [.search, .browse, .follow], charts: charts(5)), size: CGSize(width: 1100, height: 760))
        defer { stage.close() }
        func offset() -> CGFloat { Self.scrollView(in: stage.host) { $0.contentSize.height > 500 }?.contentView.bounds.minY ?? -1 }
        try await stage.scroll(to: 640)
        await stage.settle(20)
        if start == .follow { model.data.mode = .follow } else { model.data.showsChartsOverResults = true }
        #expect(await stage.until { stage.frames[start == .follow ? "section.follow" : "vod.hero.search"] != nil })
        await stage.settle(20)
        // The other search has begun and its results are not there yet when the person goes elsewhere.
        model.data.query = second; model.data.results = []; model.data.phase = .searching; model.data.showsChartsOverResults = false; model.data.mode = .search
        await stage.settle(20)
        model.data.mode = .browse
        await stage.settle(20)
        model.data.results = results(60); model.data.phase = .loaded
        model.data.mode = .search
        #expect(await stage.until { stage.frames["vod.results.title"] != nil })
        await stage.settle(40)
        #expect(abs(offset()) <= 1, "the new results stand at \(offset())")
    }

    @Test func theWindowClosesAnOpenWallOnEscapeBeforeItTakesTheKeyForAnythingElse() async throws {
        let rig = try HomeLibraryRig(label: "vod-wall-escape")
        defer { rig.finish() }
        let session = FlayerSession(controller: PlaybackCoordinator(configuration: .init(softwareRendering: true, audioEnabled: false, persistHistory: false),
                                                                    playlist: PlaylistStore(fileURL: rig.root.appendingPathComponent("list.json")), library: rig.library))
        let store = FlayerPreferencesStore(fileURL: rig.root.appendingPathComponent("prefs.json"))
        store.value.vodEnabled = true
        store.attach(to: session)
        let controller = FlayerWindowController(session: session), window = try #require(controller.window)
        func escape() throws -> NSEvent? {
            let event = try #require(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: window.windowNumber, context: nil,
                                                      characters: "\u{1b}", charactersIgnoringModifiers: "\u{1b}", isARepeat: false, keyCode: 53))
            return controller.handleMonitored(event, in: window)
        }
        let model = Model()
        let stage = await RoomPageStage(Harness(model: model, modes: [.search, .browse], charts: charts(24)), size: CGSize(width: 1100, height: 760))
        #expect(model.closeWall == nil)
        let shelf = try #require(stage.frames["vod.chart.shelf.\(VodChartKind.calendar)"])
        try await stage.click(at: CGPoint(x: shelf.minX + 20, y: shelf.minY + 12))
        #expect(await stage.until { model.closeWall != nil && stage.frames["vod.chart.wall.title"] != nil })
        session.closeVodWall = model.closeWall
        stage.forget()
        // The window's own page looks at the preferences of the app and goes home when 影视 is off there: the route is set for the key.
        session.ui.navigation.select(.vod)
        #expect(try escape() == nil, "the window takes the key")
        #expect(await stage.until { stage.frames["vod.hero.search"] != nil }, "and the wall closes")
        #expect(model.closeWall == nil, "nothing is left to close")
        // Playing, or on another page, the key keeps its meaning.
        var closed = 0
        session.closeVodWall = { closed += 1 }
        session.ui.navigation.select(.home)
        _ = try escape()
        #expect(closed == 0)
        stage.close()
        withExtendedLifetime((controller, store)) {}
    }

    /// A search from the charts, from another section and over the results of the one before. It must also come to an end: two scroll
    /// commands in one update once kept the layout busy for ever (run this one alone with a time limit).
    @Test func theSearchFieldKeepsTheKeyboardWhenTheResultsTakeThePlaceOfTheCharts() async throws {
        for start in [VodPageMode.search, .browse, .follow] {
            let model = Model()
            model.results = results(30)
            model.data.mode = start
            let stage = await RoomPageStage(Harness(model: model, modes: [.search, .browse, .follow], charts: charts(5)), size: CGSize(width: 1100, height: 760))
            try await stage.click("vod.search")
            #expect(stage.window.firstResponder is NSText, "\(start): the field has the keyboard")
            for query in [first, second] {
                model.draft = query
                await stage.settle()
                try await stage.press("\r", code: 36)
                #expect(await stage.until { stage.frames["vod.results.title"] != nil }, "\(start): Return searched")
                await stage.settle(20)
                #expect(model.data.query == query && model.data.mode == .search)
                #expect(stage.window.firstResponder is NSText, "\(start): and the field still has it over the results")
            }
            stage.close()
        }
    }

    @Test func theResultsStandWhereTheyWereLeft() async throws {
        let model = Model()
        model.data.query = first; model.data.phase = .loaded; model.data.results = results(60)
        let stage = await RoomPageStage(Harness(model: model, modes: [.search, .browse], charts: charts(5)), size: CGSize(width: 1100, height: 760))
        func page() throws -> NSScrollView { try #require(Self.scrollView(in: stage.host) { $0.contentSize.height > 500 }) }
        let scroll = try page()
        scroll.contentView.scroll(to: NSPoint(x: 0, y: 640))
        scroll.reflectScrolledClipView(scroll.contentView)
        await stage.settle(20)
        let left = try page().contentView.bounds.minY
        #expect(abs(left - 640) <= 2)
        model.data.mode = .browse
        #expect(await stage.until { stage.frames["section.browse"] != nil })
        await stage.settle(20)
        #expect(try page().contentView.bounds.minY <= 1, "another section begins at its head")
        model.data.mode = .search
        await stage.settle(40)
        #expect(await stage.until { ((try? page().contentView.bounds.minY) ?? 0) > 600 })
        let back = try page().contentView.bounds.minY
        #expect(abs(back - left) <= 2, "the results stand at \(back), left at \(left)")
        stage.close()
    }

    // MARK: 追更

    @Test func theLightOnALineReadsOnlyAPosterThatIsKept() async throws {
        let rig = try HomeLibraryRig(label: "vod-follow-poster")
        defer { rig.finish() }
        let art = try #require(rig.library.artworkStore)
        let posters = FlayerPosterStore(artworkStore: art, resolver: rig.library.artworkResolver, isPassive: false)
        posters.onlineActive = true
        let list = VodFollowSamples.list
        var titles = [HomeTitle]()
        for row in list.rows.prefix(2) {
            var title = HomeFixtures.title("\(row.title).mkv")
            title.key = "k-\(row.title)"; title.displayTitle = row.title; title.kind = .series; title.year = nil
            titles.append(title)
        }
        #expect(await posters.storedImage(for: titles[0], pixelWidth: 600) == nil)
        try art.setUserImage(try Self.artwork(), key: titles[0].key)
        #expect(await posters.storedImage(for: titles[0], pixelWidth: 600) != nil, "a poster in the store is read from its file")
        var reads = [String](), actions = VodFollowListActions()
        actions.picture = { record in
            guard var picture = VodFollowListLive.picture(for: record, among: titles, posters: posters) else { return nil }
            let load = picture.load, key = picture.key
            picture.load = { reads.append(key); return await load() }
            return picture
        }
        var data = VodPageData(enabledSourceCount: 1, mode: .follow)
        data.availability.follow = true
        let stage = await RoomPageStage(VodPageBody(data: data, draft: .constant(""), actions: VodPageActions(), modes: [.search, .follow],
                                                    sections: { _ in AnyView(VodFollowListBody(data: list, actions: actions, requestedFocus: .row(list.rows[1].id))) }),
                                        size: CGSize(width: 1100, height: 760))
        #expect(await stage.until { reads == [titles[0].key, titles[1].key] }, "the page and then the line the light rests on: \(reads)")
        await stage.settle(20)
        #expect(posters.pipelinesStarted == 0 && posters.isIdle, "no title was given to the poster service")
        stage.close()
    }

    private static func artwork() throws -> NormalizedArtwork {
        try ArtworkImageNormalizer.normalize(ArtworkTestSupport.jpeg(width: 300, height: 450, seed: 1))
    }

    @Test func theAddButtonKeepsItsWordsInANarrowWindow() async throws {
        for language in [FlayerL10n.Language.zhHans, .de, .ru] {
            try await FlayerL10n.$override.withValue(language) {
                for width: CGFloat in [640, 700] {
                    var data = VodPageData(enabledSourceCount: 1, mode: .follow)
                    data.availability.follow = true
                    let list = VodFollowSamples.list
                    let stage = await RoomPageStage(VodPageBody(data: data, draft: .constant(""), actions: VodPageActions(), modes: [.search, .follow],
                                                                sections: { _ in AnyView(VodFollowListBody(data: list)) }), size: CGSize(width: width, height: 600))
                    let ideal = NSHostingView(rootView: Text(FL("提前追更未开播的剧…")).flayerFont(.cardCaption, emphasized: true).fixedSize()
                        .environment(\.flayerTextScale, 1)).fittingSize.width
                    let button = try #require(stage.frames["vod.follow.add"])
                    #expect(button.width >= ideal && button.minX >= 0, "\(language) \(width): \(button), the words need \(ideal)")
                    stage.close()
                }
            }
        }
    }

    // MARK: The window's row

    /// The page in line with the real row of the window: the field, however full, ends before 源, and both buttons do what they say.
    @Test func theFieldLeavesTheButtonsOfTheWindowsRowFree() async throws {
        let rig = try HomeLibraryRig(label: "vod-row")
        defer { rig.finish() }
        for (width, language) in [(CGFloat(700), FlayerL10n.Language.zhHans), (1180, .zhHans), (700, .ru)] {
            try await FlayerL10n.$override.withValue(language) {
                let window = CGSize(width: width, height: 760), frame = RoomLayout.frame(windowSize: window)
                var managed = [Bool](), imported = 0, actions = VodPageActions()
                actions.manageSources = { managed.append($0) }
                actions.importSources = { imported += 1 }
                let controller = PlaybackCoordinator(configuration: .init(softwareRendering: true, audioEnabled: false, persistHistory: false),
                                                     playlist: PlaylistStore(fileURL: rig.root.appendingPathComponent("list.json")), library: rig.library)
                let session = FlayerSession(controller: controller)
                var data = VodPageData(enabledSourceCount: 1, query: first, phase: .loaded, results: results(3))
                data.availability.importSources = true
                session.snapshotVodPage = VodPageFixture(data: data)
                let compact = !frame.sidebarVisible
                let long = String(repeating: first, count: 40), search = VodSearchModel()
                let view = ZStack(alignment: .top) {
                    VodPageBody(data: data, draft: .constant(long), search: search, posters: { _ in nil }, actions: actions, modes: [.search, .browse])
                    HomeTopRow(compact: compact, scrolled: false, page: .vod, selectPage: { _ in }, openSearch: {}, openPalette: {}, openAction: { _ in },
                               searchWidth: RoomMetrics.searchWidthCinema, trailing: AnyView(VodTopButtons(session: session, actions: actions)),
                               field: AnyView(VodSearchField(model: search)))
                }.environment(\.roomFrame, frame)
                let stage = await RoomPageStage(view, size: CGSize(width: frame.contentWidth, height: 760))
                let field = try #require(stage.frames["vod.search"]), sources = try #require(stage.frames["vod.bar.sources"]), more = try #require(stage.frames["vod.bar.more"])
                #expect(field.maxX <= sources.minX && sources.maxX <= more.minX, "\(width): \(field) \(sources) \(more)")
                #expect(abs(field.midY - sources.midY) <= 1 && more.maxX <= frame.contentWidth - frame.margin)
                if let mark = stage.frames["home.top.selector"] { #expect(mark.maxX <= field.minX) }
                #expect(stage.frames["home.top.searchIcon"] == nil, "one magnifier")
                try await stage.click("vod.bar.sources")
                #expect(managed == [false])
                let menu = VodTopButtons.menu(data.availability, actions: actions)
                #expect(menu.map(\.id) == [FL("导入 TVBox 配置…"), FL("管理影视源")])
                menu[0].run(); menu[1].run()
                #expect(imported == 1 && managed == [false, false])
                stage.close()
            }
        }
    }

    // MARK: The poster on the ground

    @Test func thePosterOnTheGroundEndsAboveTheFirstShelfInEveryWidth() throws {
        for size in [CGSize(width: 1180, height: 760), CGSize(width: 1440, height: 900), CGSize(width: 1600, height: 1000), CGSize(width: 1920, height: 1080)] {
            let frame = RoomLayout.frame(windowSize: size)
            let poster = try #require(RoomGroundMaker.posterFrame(RoomGeometry(size: size, contentX: frame.contentX)))
            for top in [frame.shelfTop, frame.shelfTop(belowWords: true)] { #expect(poster.maxY + 20 <= top, "\(size): \(poster.maxY), the shelf begins at \(top)") }
            #expect(poster.height >= 300, "\(size)")
        }
    }
}
