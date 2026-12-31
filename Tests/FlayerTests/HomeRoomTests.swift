import AppKit
import SwiftUI
import Testing
@testable import Flayer

/// The home page and the title page on the ground of the window, walked with real clicks and keys through a window: where the first screen
/// stands, what a still does, and that the one top row follows the pages.
@Suite("Home and title page in the room", .serialized)
@MainActor struct HomeRoomTests {
    private final class KeyableWindow: NSWindow {
        override var canBecomeKey: Bool { true }
        override var isKeyWindow: Bool { true }
    }

    @MainActor private final class Stage {
        let window: NSWindow
        let host: NSHostingView<AnyView>
        private(set) var frames: [String: CGRect] = [:]
        /// Every place that was reported since `forget`.
        private(set) var reports: [String: [CGRect]] = [:]

        init(_ view: some View, size: CGSize, reduceMotion: Bool = true, increaseContrast: Bool? = nil) async {
            _ = NSApplication.shared
            host = NSHostingView(rootView: AnyView(EmptyView()))
            host.sizingOptions = []
            host.safeAreaRegions = []
            host.frame = CGRect(origin: .zero, size: size)
            window = KeyableWindow(contentRect: host.frame, styleMask: [.borderless], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.contentView = host
            window.setFrameOrigin(NSPoint(x: -20_000, y: -20_000))
            window.orderBack(nil)
            host.rootView = AnyView(view
                .environment(\.flayerLayoutProbe) { [weak self] in self?.frames[$0] = $1; self?.reports[$0, default: []].append($1) }
                .frame(width: size.width, height: size.height, alignment: .topLeading)
                .coordinateSpace(name: "flayerLayoutProbe")
                .environment(\.flayerTextScale, 1)
                .environment(\.flayerSnapshot, FlayerSnapshotContext(standInGlass: true, launchProgress: 1))
                .environment(\.flayerAccessibility, FlayerAccessibilityOverride(reduceMotion: reduceMotion, increaseContrast: increaseContrast))
                .flayerFamilyRoot(.room)
                .flayerHostedRoot())
            await settle()
        }

        func close() { window.contentView = nil; window.close() }

        func settle(_ passes: Int = 8) async {
            for _ in 0..<passes {
                host.layoutSubtreeIfNeeded()
                await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in DispatchQueue.main.async { done.resume() } }
                _ = RunLoop.main.run(mode: .default, before: .distantPast)
            }
            host.layoutSubtreeIfNeeded()
        }

        /// Until the condition holds, and then until the short fades of Reduce Motion have ended.
        func until(_ condition: () -> Bool) async -> Bool {
            for _ in 0..<400 {
                if condition() { try? await Task.sleep(for: .milliseconds(250)); await settle(); return true }
                try? await Task.sleep(for: .milliseconds(10))
                await settle(1)
            }
            return false
        }

        /// The places reported from here on: a page that is gone reports nothing more.
        func forget() { frames = [:]; reports = [:] }

        /// Whether the top row says that the page has gone under it.
        var rowIsOverPage: Bool { (frames["home.top.over"]?.height ?? 0) > 0 }

        func click(_ id: String, count: Int = 1) async throws {
            let frame = try #require(frames[id], "no \(id)")
            let at = NSPoint(x: frame.midX, y: host.bounds.height - frame.midY)
            for number in 1...count {
                for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
                    window.sendEvent(try #require(NSEvent.mouseEvent(with: type, location: at, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                                                                     windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: number,
                                                                     pressure: type == .leftMouseDown ? 1 : 0)))
                }
            }
            await settle()
        }

        /// Presses at a point (from the top left corner) as the running app sees it. `count`: what the system would count for this click.
        func press(at point: CGPoint, count: Int, passes: Int = 8) async throws {
            for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
                try await dispatch(try #require(NSEvent.mouseEvent(with: type, location: NSPoint(x: point.x, y: host.bounds.height - point.y), modifierFlags: [],
                                                             timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber, context: nil,
                                                             eventNumber: 0, clickCount: count, pressure: type == .leftMouseDown ? 1 : 0)), passes: type == .leftMouseDown ? 1 : passes)
            }
        }

        func key(_ characters: String, code: UInt16, _ flags: NSEvent.ModifierFlags = []) async throws {
            for type in [NSEvent.EventType.keyDown, .keyUp] {
                try await dispatch(try #require(NSEvent.keyEvent(with: type, location: .zero, modifierFlags: flags, timestamp: ProcessInfo.processInfo.systemUptime,
                                                           windowNumber: window.windowNumber, context: nil, characters: characters,
                                                           charactersIgnoringModifiers: characters, isARepeat: false, keyCode: code)), passes: type == .keyDown ? 1 : 8)
            }
        }

        /// Hands the event to the window and lets the application answer `currentEvent` with it, as it does for one that came through its
        /// queue; the queue itself cannot be run here (it belongs to the loop the tests are in).
        private func dispatch(_ event: NSEvent, passes: Int) async throws {
            let getter = try #require(class_getInstanceMethod(NSApplication.self, #selector(getter: NSApplication.currentEvent)))
            let answer: @convention(block) (AnyObject) -> NSEvent? = { _ in event }
            let original = method_setImplementation(getter, imp_implementationWithBlock(answer))
            defer { method_setImplementation(getter, original) }
            try #require(NSApp.currentEvent === event)
            // A press goes through the application, where the monitors of the page see it first.
            if event.type == .leftMouseDown || event.type == .leftMouseUp { NSApp.sendEvent(event) } else { window.sendEvent(event) }
            await settle(passes)
        }

        /// What Tab does in the window: AppKit moves on to the next stop. (A Tab key that does not come through the application's own queue
        /// is not acted upon.)
        func tab() async {
            window.selectNextKeyView(nil)
            await settle()
        }

        func verticalScroll() -> NSScrollView? {
            func find(_ node: NSView) -> NSScrollView? {
                if let scroll = node as? NSScrollView, (scroll.documentView?.frame.height ?? 0) > scroll.contentSize.height + 100 { return scroll }
                return node.subviews.lazy.compactMap(find).first
            }
            return find(host)
        }

        /// The row of stills: the scroll view that is wider inside than it is itself.
        func row() -> NSScrollView? {
            func find(_ node: NSView) -> NSScrollView? {
                if let scroll = node as? NSScrollView, (scroll.documentView?.frame.width ?? 0) > scroll.contentSize.width + 20 { return scroll }
                return node.subviews.lazy.compactMap(find).first
            }
            return find(host)
        }

        /// The colours along a horizontal line, one for each pixel, as they are in the picture of the window.
        func pixels(atY y: CGFloat) throws -> [(red: CGFloat, green: CGFloat, blue: CGFloat)] {
            host.layoutSubtreeIfNeeded()
            let rep = try #require(host.bitmapImageRepForCachingDisplay(in: host.bounds))
            host.cacheDisplay(in: host.bounds, to: rep)
            let line = Int(y * CGFloat(rep.pixelsHigh) / host.bounds.height)
            return try (0..<rep.pixelsWide).map { x in
                let color = try #require(rep.colorAt(x: x, y: line))
                return (color.redComponent, color.greenComponent, color.blueComponent)
            }
        }

        func scroll(to y: CGFloat) async throws {
            let scroll = try #require(verticalScroll())
            scroll.contentView.scroll(to: CGPoint(x: 0, y: y))
            scroll.reflectScrolledClipView(scroll.contentView)
            await settle()
        }
    }

    private static let size = CGSize(width: 1180, height: 760)

    /// The home page as the window has it: gone while something plays.
    private struct HomeWhileIdle: View {
        let session: FlayerSession, leaves: Bool
        var body: some View { if !leaves || !session.hasMedia { HomeView(session: session) } }
    }

    private func withHome(_ titles: [(name: String, position: Double, watched: Bool)],
                          reduceMotion: Bool = true, leavesForPlayback: Bool = false, prepare: (FlayerSession) -> Void = { _ in },
                          _ run: (FlayerSession, Stage) async throws -> Void) async throws {
        let rig = try HomeLibraryRig(label: "home-room"); defer { rig.finish() }
        for (index, title) in titles.enumerated() { try rig.insert(title.name, daysAgo: Double(index + 1), position: title.position, watched: title.watched) }
        let prefs = FlayerPreferencesStore(fileURL: rig.root.appendingPathComponent("prefs.json"))
        let defaults = FlayerInMemoryDefaults()
        let playlist = PlaylistStore(fileURL: rig.root.appendingPathComponent("playlist.json"), defaults: defaults, persistHistory: false)
        let session = FlayerSession(controller: PlaybackCoordinator(configuration: .init(softwareRendering: true, audioEnabled: false, persistHistory: false),
                                                                    playlist: playlist, library: rig.library, commandDefaults: defaults))
        session.home = FlayerHomeService(library: rig.library, preferences: prefs, online: nil, builder: HomeFixtures.builder, isPassive: true)
        session.attachedPreferences = prefs
        await session.home.model.refreshAndWait()
        prepare(session)
        try await FlayerPreferencesStore.$scopedStore.withValue(prefs) {
            let frame = RoomLayout.frame(windowSize: Self.size)
            let stage = await Stage(HomeWhileIdle(session: session, leaves: leavesForPlayback).environment(\.roomFrame, frame).environment(\.roomStage, session.ui.stage), size: Self.size,
                                    reduceMotion: reduceMotion)
            defer { stage.close() }
            #expect(await stage.until { stage.frames["home.hero.play"] != nil || stage.frames["home.first.open"] != nil })
            try await run(session, stage)
        }
        await session.controller.shutdown()
    }

    private let library: [(name: String, position: Double, watched: Bool)] = [
        ("Night Shift S02E05.mkv", 1500, false), ("Harbor Lights (2021).mkv", 900, false), ("Copper Hills (2014).mkv", 0, true)]

    @Test func theFirstScreenStandsWhereTheSampleHasItAndTheRestBeginsBelowTheWindow() async throws {
        try await withHome(library) { session, stage in
            let play = try #require(stage.frames["home.hero.play"]), detail = try #require(stage.frames["home.hero.detail"])
            #expect(abs(play.maxY - 442) <= 1 && play.minX == 248 && detail.size == CGSize(width: 42, height: 42), "\(play)")
            let keys = HomeView.stills(session.home.model.model).map(\.key)
            #expect(keys.count == 2)
            let first = try #require(stage.frames["home.strip.poster." + keys[0]]), second = try #require(stage.frames["home.strip.poster." + keys[1]])
            #expect(abs(first.minX - 248) <= 0.5 && first.width == 236 && abs(second.minX - first.maxX - 18) <= 0.5, "\(first) \(second)")
            #expect(first.minY > 498 + 14 + 18 && first.maxY < 760)
            #expect(session.ui.stage.subject.id == keys[0] && session.ui.stage.focus == .clear)
            #expect(stage.frames["home.top.field"] == CGRect(x: 248, y: 16, width: 560, height: 44))
            let count = try #require(stage.frames["home.wall.count." + HomeWallSection.countText(shown: 1)])
            #expect(count.minY >= 760, "\(count)")
        }
    }

    @Test func aClickOnAnotherStillPutsItsFilmOnTheGroundAndTheChoiceIsKeptInTheSession() async throws {
        try await withHome(library) { session, stage in
            let keys = HomeView.stills(session.home.model.model).map(\.key)
            try await stage.click("home.strip.poster." + keys[1])
            #expect(await stage.until { session.ui.stage.subject.id == keys[1] })
            #expect(session.ui.homeSelection == HomeSelection(key: keys[1], newest: keys[0]))
            #expect(!session.isOpening && session.ui.navigation.route == .home, "choosing neither plays nor opens a page")
        }
    }

    @Test func theDetailButtonOpensThePageUnderTheSameTopRowAndBackReturns() async throws {
        try await withHome(library) { session, stage in
            let key = try #require(HomeView.stills(session.home.model.model).first?.key)
            #expect(stage.frames["home.top.field"] != nil && stage.frames["home.top.back"] == nil)
            let button = try #require(stage.frames["home.hero.detail"])
            stage.forget()
            try await stage.press(at: CGPoint(x: button.midX, y: button.midY), count: 1)
            #expect(session.ui.navigation.route == .title(key: key, from: .home))
            #expect(await stage.until { stage.frames["detail.hero.play"] != nil && stage.frames["home.top.back"] != nil })
            let play = try #require(stage.frames["detail.hero.play"]), back = try #require(stage.frames["home.top.back"])
            #expect(abs(play.maxY - 478) <= 1 && play.minX == 248, "\(play)")
            #expect(back == CGRect(x: 248, y: 16, width: 44, height: 44))
            #expect(session.ui.stage.subject.id == key)
            #expect(stage.frames["home.top.field"] == nil, "the search field folds into a button here")
            // A second row would have a second set of commands.
            #expect(stage.reports["home.top.commands", default: []].allSatisfy { $0 == stage.frames["home.top.commands"] })
            stage.forget()
            try await stage.press(at: CGPoint(x: back.midX, y: back.midY), count: 1)
            #expect(session.ui.navigation.route == .home)
            #expect(await stage.until { stage.frames["home.top.field"] != nil && stage.frames["home.hero.play"] != nil })
            #expect(stage.frames["home.top.field"]?.width == 560)
        }
    }

    @Test func theGroundLosesItsFocusBelowTheFirstScreenAndFindsItAgain() async throws {
        try await withHome(library) { session, stage in
            try await stage.scroll(to: 60)
            #expect(session.ui.stage.focus == .clear)
            try await stage.scroll(to: 140)
            #expect(await stage.until { session.ui.stage.focus == .soft })
            try await stage.scroll(to: 0)
            #expect(await stage.until { session.ui.stage.focus == .clear })
        }
    }

    @Test func withNothingLeftToFinishTheHeroIsTheFilmWatchedLast() async throws {
        try await withHome([("Copper Hills (2014).mkv", 0, true)]) { session, stage in
            #expect(HomeView.stills(session.home.model.model).isEmpty)
            #expect(stage.frames["home.hero.fromStart"] == nil && stage.frames["home.hero.detail"] != nil)
            #expect(stage.frames["home.wall.card.open"] != nil, "a short library ends with the opening actions")
            #expect(session.ui.stage.subject.id == session.home.model.model.allTitles.first?.key)
        }
    }

    @Test func theFirstLaunchHasTwoButtonsAndNoWall() async throws {
        try await withHome([]) { session, stage in
            let open = try #require(stage.frames["home.first.open"]), url = try #require(stage.frames["home.first.url"])
            #expect(abs(open.maxY - 442) <= 1 && open.minX == 248 && abs(url.minX - open.maxX - 10) <= 0.5)
            #expect(!stage.frames.keys.contains { $0.hasPrefix("home.wall.") || $0.hasPrefix("home.strip.") })
            #expect(session.ui.stage.subject == .empty)
        }
    }

    // MARK: The title page

    private func file(_ id: Int64, episode: Int? = nil, title: String) -> TitleDetailFile {
        TitleDetailFile(id: id, url: URL(fileURLWithPath: "/fixture/\(id).mkv"), title: title, season: episode == nil ? nil : 1, episode: episode, duration: 1800)
    }

    @Test func aRelatedPosterBecomesTheFilmOfThePageAndPlaysOnTheNextClick() async throws {
        let rig = try HomeLibraryRig(label: "detail-room"); defer { rig.finish() }
        let first = file(20, title: "星环战记"), second = file(21, title: "晴空物语") // l10n-ignore
        let films = [TitleDetailMemberFilm(id: "one", file: first, matchedTitle: first.title), TitleDetailMemberFilm(id: "two", file: second, matchedTitle: second.title)]
        let local = TitleDetailLocal(titleKey: "k", displayTitle: "时轨之门", kind: .series, files: [file(1, episode: 1, title: "时轨之门"), first, second], films: films) // l10n-ignore
        let model = TitleDetailModel(title: HomeFixtures.title("Night Shift S02E05.mkv"), home: nil, fixture: TitleDetailFixture(local: local))
        let chrome = try PlayerChromeFixture()
        defer { withExtendedLifetime(chrome) {} }
        let session = chrome.session
        var chosen: [String] = [], played: [Int64] = []
        let rows = { (selected: String?) in
            TitleDetailFilms.rows(films: films, matches: [:], movieDetails: [:], selectedFilmKey: selected, missing: [], drives: RemoteDriveRegistry())
        }
        for selected in [nil, "one"] as [String?] {
            let shelf = TitleDetailRelatedShelf(films: films, rows: rows(selected), related: [], activeGroup: selected == nil ? .numbered(1) : .films, model: model,
                                                session: session, choose: { _, film in chosen.append(film ?? "-") }, play: { id, _ in played.append(id) },
                                                reveal: { _ in }, revealFolder: { _ in })
            let stage = await Stage(shelf.padding(32), size: CGSize(width: 700, height: 340))
            defer { stage.close() }
            let tile = try #require(stage.frames["detail.film.20.tile"])
            #expect(tile.width == FlayerMetrics.homeTileMin)
            try await stage.click("detail.film.20.tile")
        }
        #expect(chosen == ["one"] && played == [20], "\(chosen) \(played)")
        #expect(TitleDetailRelatedShelf.title(hasFilms: true, hasSeries: false) == TitleDetailText.films)
        #expect(TitleDetailRelatedShelf.title(hasFilms: true, hasSeries: true) == FL("相关作品和剧场版"))
    }

    // MARK: The keyboard, VoiceOver and coming back

    @Test func aKeyOnAStillIsTheGestureOfItsRule() {
        #expect(HomeStripPoster.gesture(for: .return, modifiers: []) == .returnKey)
        #expect(HomeStripPoster.gesture(for: .return, modifiers: .command) == .commandReturn)
        #expect(HomeStripPoster.gesture(for: .space, modifiers: []) == .spaceKey)
        #expect(HomeStripPoster.gesture(for: .tab, modifiers: []) == nil)
    }

    /// The keys go through a window to the still that has the keyboard: the one whose page was just left.
    @Test func theKeysReachTheStillThatHasTheKeyboard() async throws {
        for (characters, code, flags) in [("\r", 36, NSEvent.ModifierFlags.command), ("\r", 36, []), (" ", 49, [])] as [(String, UInt16, NSEvent.ModifierFlags)] {
            var opened: [FlayerOpenRequest] = []
            try await withHome(library) { session, stage in
                session.home.opener = { opened.append($0) }
                let keys = HomeView.stills(session.home.model.model).map(\.key)
                session.ui.navigation.openTitle(key: keys[1])
                #expect(await stage.until { stage.frames["detail.hero.play"] != nil })
                stage.forget()
                _ = session.ui.navigation.back()
                #expect(await stage.until { stage.frames["home.hero.play"] != nil })
                try await stage.key(characters, code: code, flags)
                if code == 49 {
                    #expect(session.ui.navigation.route == .title(key: keys[1], from: .home) && opened.isEmpty, "Space opens its page")
                } else if flags.isEmpty {
                    #expect(session.ui.homeSelection?.key == keys[1] && opened.isEmpty && session.ui.navigation.route == .home, "Return chooses it")
                } else {
                    #expect(opened.count == 1 && session.ui.homeSelection == nil, "⌘Return plays it")
                }
            }
        }
    }

    @Test func aStillIsReadOutWithItsSeasonAndEpisode() {
        let title = HomeFixtures.title("Night Shift S02E05.mkv", position: 1500)
        #expect(title.remainingText != nil && !title.captionText.isEmpty)
        let card = RoomStillCard(title: title.displayTitle, caption: title.remainingText, spokenCaption: HomeStripPoster.spokenCaption(title), progress: title.progress, action: {})
        #expect(card.spokenValue.contains(title.captionText) && card.spokenValue.contains(title.remainingText ?? "-"), "\(card.spokenValue)")
        // Nothing is said twice when the caption is all there is.
        let finished = HomeFixtures.title("Night Shift S02E05.mkv", watched: true)
        #expect(finished.remainingText == nil && HomeStripPoster.spokenCaption(finished) == finished.captionText)
    }

    @Test func withoutAnyRecordThePageOfRecentsIsTheFirstLaunchToo() async throws {
        try await withHome([]) { session, stage in
            stage.forget()
            session.ui.navigation.select(.recents)
            #expect(await stage.until { stage.frames["home.first.open"] != nil })
            let open = try #require(stage.frames["home.first.open"])
            #expect(abs(open.maxY - 442) <= 1 && open.minX == 248)
            #expect(!stage.frames.keys.contains { $0.hasPrefix("home.wall.") })
        }
    }

    /// With nothing left to finish the hero's button is the way in, and the focus goes back to it: Space opens the page again.
    @Test func backFromThePageTheHeroOpenedTheButtonHasTheKeyboardAndThePageStays() async throws {
        try await withHome([("Copper Hills (2014).mkv", 0, true)] + (1...24).map { ("Old Film \($0) (19\(70 + $0)).mkv", 0, true) }) { session, stage in
            let key = try #require(session.home.model.model.allTitles.first?.key), button = try #require(stage.frames["home.hero.detail"])
            try await stage.press(at: CGPoint(x: button.midX, y: button.midY), count: 1)
            #expect(await stage.until { stage.frames["home.top.back"] != nil })
            let back = try #require(stage.frames["home.top.back"])
            stage.forget()
            try await stage.press(at: CGPoint(x: back.midX, y: back.midY), count: 1)
            #expect(await stage.until { stage.frames["home.hero.detail"] != nil })
            #expect(stage.frames["home.hero.detail"] == button, "the page has not moved")
            #expect((stage.verticalScroll()?.contentView.bounds.minY ?? 0) <= 0.5)
            try await stage.key(" ", code: 49)
            #expect(session.ui.navigation.route == .title(key: key, from: .home), "Space presses the button that has the focus")
        }
    }

    @Test func aPageThatIsBuiltAgainBeginsClearAndUnscrolled() async throws {
        try await withHome(library, prepare: { $0.attachedPreferences?.value.cinemaEnabled = true }) { session, stage in
            for (isDrives, leave) in [(false, { session.ui.navigation.select(.cinema) }), (true, { session.ui.navigation.select(.drives) }),
                                      (false, { session.ui.navigation.openTitle(key: session.home.model.model.allTitles[0].key) })] {
                try await stage.scroll(to: 200)
                #expect(await stage.until { session.ui.stage.focus == .soft && stage.frames["home.top.ground"] != nil })
                let page = try #require(stage.verticalScroll())
                leave()
                // The ground of the drives is out of focus as well: there the page itself has to be gone.
                if isDrives { #expect(await stage.until { page.window == nil }) }
                else { #expect(await stage.until { session.ui.stage.focus != .soft }) }
                stage.forget()
                session.ui.navigation.select(.home)
                #expect(await stage.until { stage.frames["home.hero.play"] != nil })
                #expect((stage.verticalScroll()?.contentView.bounds.minY ?? 0) <= 0.5)
                #expect(session.ui.stage.focus == .clear && !stage.rowIsOverPage)
            }
        }
    }

    /// The page that is left fades out under the new one: it has no say in the ground any more, and it stays the page it was.
    @Test(arguments: [true, false]) func aPageThatIsLeftChangesNeitherTheFocusNorItself(reduceMotion: Bool) async throws {
        // 影院 hangs under the switch of 影视. The whole process has these settings: the sidebar is also evaluated outside the task of the test.
        defer { FlayerPreferencesStore.setProcessWideStore(nil) }
        try await withHome(library, reduceMotion: reduceMotion, prepare: {
            $0.attachedPreferences?.value.vodEnabled = true
            $0.attachedPreferences?.value.cinemaEnabled = true
            FlayerPreferencesStore.setProcessWideStore($0.attachedPreferences)
        }) { session, stage in
            let ground = session.ui.stage
            var rows: [String: CGRect] = [:]
            var page = HomePage.home
            @MainActor func go(to next: HomePage, _ focus: RoomFocus) async throws {
                let old = stage.host.pageScrollers, way = "\(page) to \(next)"
                try #require(!old.isEmpty, "\(way): there is a page to leave")
                var said: [RoomFocus] = []
                ground.onFocus = { said.append($0) }
                defer { ground.onFocus = nil }
                // A row says where it is when it moves, not each time.
                rows.merge(stage.frames) { $1 }
                stage.forget()
                switch next {
                // What their rows do. They are not pressed: 直播 would read the pasteboard, and a press that missed them would open a panel.
                case .drives: session.presentDriveBrowser(); await stage.settle()
                case .live: session.presentLive(prefill: ""); await stage.settle()
                default:
                    let row = try #require(rows[next.sidebarRow], "\(next) has a row in the sidebar")
                    try await stage.press(at: CGPoint(x: row.midX, y: row.midY), count: 1)
                }
                try #require(session.ui.navigation.route == HomeRoute.root(of: next))
                try #require(await stage.until { old.allSatisfy { $0.window == nil } }, "\(way): the old page is gone")
                #expect(ground.focus == focus, "\(way): \(said)")
                if page == .recents, next != .home { #expect(stage.reports["home.hero.play"] == nil, "\(way): the old page became the home page") }
                page = next
            }
            for next in [HomePage.drives, .live] {
                try await go(to: .recents, .soft)
                try await go(to: next, .soft)
                try await go(to: .home, .clear)
                try await go(to: next, .soft)
            }
            try await go(to: .recents, .soft)
            try await go(to: .cinema, .clear)
            try await go(to: .recents, .soft)
            try await go(to: .home, .clear)
            // Read further down, the home page has the ground out of focus itself; the next visit begins at its head.
            try await stage.scroll(to: 200)
            #expect(await stage.until { ground.focus == .soft })
            try await go(to: .drives, .soft)
            try await go(to: .home, .clear)
        }
    }

    /// A flick of the wheel goes on while the page fades out: that is not how far the page is scrolled that is there now.
    @Test func aPageThatStillGlidesWhileItSinksLeavesTheNextOneClear() async throws {
        try await withHome((1...30).map { ("Old Film \($0) (19\(60 + $0)).mkv", $0 < 3 ? 900.0 : 0, $0 >= 3) }, reduceMotion: false) { session, stage in
            let ground = session.ui.stage, home = try #require(stage.frames[HomePage.home.sidebarRow])
            var glided = false
            for _ in 0..<5 where !glided {
                session.ui.navigation.select(.recents)
                #expect(await stage.until { ground.focus == .soft && stage.host.pageScrollers.count == 1 })
                let old = try #require(stage.host.pageScrollers.first)
                try await stage.press(at: CGPoint(x: home.midX, y: home.midY), count: 1, passes: 1)
                // On a busy machine it may be gone by now; then once more.
                glided = old.window != nil
                for y in [CGFloat(200), 300, 400] where glided {
                    old.contentView.scroll(to: CGPoint(x: 0, y: y))
                    old.reflectScrolledClipView(old.contentView)
                    await stage.settle(1)
                }
                try #require(await stage.until { old.window == nil })
                #expect(ground.focus == .clear && !stage.rowIsOverPage && session.ui.navigation.route == .home, "\(ground.focus)")
            }
            try #require(glided, "the page that left was never there to glide")
        }
    }

    /// The same on a page that keeps its own account of how far it is scrolled.
    @Test func aTitlePageThatStillGlidesHasNoSayInTheGroundAnyMore() async throws {
        try await withHome(library, reduceMotion: false) { session, stage in
            let ground = session.ui.stage, key = try #require(session.home.model.model.allTitles.first?.key)
            @MainActor func scroll(_ page: NSScrollView, to y: CGFloat) async {
                page.contentView.scroll(to: CGPoint(x: 0, y: y))
                page.reflectScrolledClipView(page.contentView)
                await stage.settle(1)
            }
            var glided = false
            for _ in 0..<5 where !glided {
                session.ui.navigation.openTitle(key: key)
                #expect(await stage.until { stage.frames["detail.hero.play"] != nil && stage.host.pageScrollers.count == 1 })
                let old = try #require(stage.host.pageScrollers.first)
                await scroll(old, to: 200)
                #expect(await stage.until { ground.focus == .soft }, "it does put the ground out of focus while it is the page")
                await scroll(old, to: 0)
                #expect(await stage.until { ground.focus == .clear })
                let isBack = session.ui.navigation.back()
                try #require(isBack)
                await stage.settle(1)
                glided = old.window != nil
                for y in [CGFloat(100), 200, 300] where glided { await scroll(old, to: y) }
                try #require(await stage.until { old.window == nil })
                #expect(ground.focus == .clear && session.ui.navigation.route == .home, "\(ground.focus)")
            }
            try #require(glided, "the page that left was never there to glide")
        }
    }

    /// Left, and opened again before it has gone: it comes back as it was, and the ground is its own again.
    @Test func aPageThatIsOpenedAgainWhileItSinksHasTheGroundAgain() async throws {
        defer { FlayerPreferencesStore.setProcessWideStore(nil) }
        try await withHome(library, reduceMotion: false, prepare: {
            $0.attachedPreferences?.value.vodEnabled = true
            $0.attachedPreferences?.value.cinemaEnabled = true
            FlayerPreferencesStore.setProcessWideStore($0.attachedPreferences)
        }) { session, stage in
            let ground = session.ui.stage, key = try #require(session.home.model.model.allTitles.last?.key)
            @MainActor func change(_ how: (inout HomeNavigation) -> Void) {
                withAnimation(FlayerMotion.optional(FlayerMotion.page, reduceMotion: false)) { how(&session.ui.navigation) }
            }
            let ways: [(page: HomePage, focus: RoomFocus, away: (inout HomeNavigation) -> Void, other: RoomFocus, back: (inout HomeNavigation) -> Void)] = [
                (.recents, .soft, { $0.openTitle(key: key) }, .clear, { _ = $0.back() }),
                (.recents, .soft, { $0.select(.cinema) }, .clear, { $0.select(.recents) }),
                (.home, .clear, { $0.select(.drives) }, .soft, { $0.select(.home) })]
            for (index, way) in ways.enumerated() {
                var wasThere = false
                for pause in [10, 60, 120] {
                    change { $0.select(way.page) }
                    #expect(await stage.until { ground.focus == way.focus && stage.host.pageScrollers.count == 1 }, "way \(index)")
                    try await Task.sleep(for: .milliseconds(500))
                    await stage.settle()
                    let old = stage.host.pageScrollers, film = ground.subject
                    change(way.away)
                    await stage.settle(2)
                    #expect(ground.focus == way.other, "way \(index): \(ground.focus)")
                    try await Task.sleep(for: .milliseconds(pause))
                    if old.contains(where: { $0.window != nil }) { wasThere = true }
                    change(way.back)
                    try await Task.sleep(for: .milliseconds(700))
                    await stage.settle()
                    #expect(ground.focus == way.focus, "way \(index), back after \(pause) ms: \(ground.focus)")
                    // Back from a title the poster that opened it has the keyboard, and its film is the one the page is at.
                    let expected = index == 0 ? key : film.id
                    #expect(ground.subject.id == expected, "way \(index), back after \(pause) ms: \(ground.subject.id), not \(expected)")
                }
                #expect(wasThere, "way \(index): the page had always gone before it was opened again")
            }
        }
    }

    /// The rule alone. What a page says while another one is shown is not heard; when it is shown again it says it anew.
    @Test func onlyThePageThatIsShownTellsTheGround() async throws {
        struct Harness: View {
            let ui: FlayerUIState
            @ObservedObject var film: FlayerLocal<String>
            @ObservedObject var focus: FlayerLocal<RoomFocus>
            var body: some View {
                Color.clear.roomSubject(RoomSubject(id: film.value, source: .none)).roomFocus(focus.value)
                    .modifier(PageOfRoute(route: .recents, ui: ui)).environment(\.roomStage, ui.stage)
            }
        }
        let ui = FlayerUIState(), film = FlayerLocal("first"), focus = FlayerLocal(RoomFocus.soft)
        ui.navigation.select(.recents)
        let stage = await Stage(Harness(ui: ui, film: film, focus: focus), size: CGSize(width: 200, height: 120)); defer { stage.close() }
        #expect(ui.stage.subject.id == "first" && ui.stage.focus == .soft)
        ui.navigation.select(.live)
        await stage.settle()
        ui.stage.show(RoomSubject(id: "other", source: .none)); ui.stage.setFocus(.clear)
        film.value = "second"; focus.value = .list
        await stage.settle()
        #expect(ui.stage.subject.id == "other" && ui.stage.focus == .clear, "\(ui.stage.subject.id) \(ui.stage.focus)")
        ui.navigation.select(.recents)
        await stage.settle()
        #expect(ui.stage.subject.id == "second" && ui.stage.focus == .list, "\(ui.stage.subject.id) \(ui.stage.focus)")
        // The settings over it are no other page: that is `PageBehindSettings`.
        ui.navigation.openSettings()
        focus.value = .soft
        await stage.settle()
        #expect(ui.stage.focus == .soft)
    }

    @Test func recentsHaveTheGroundOutOfFocusAgainAfterATitleAndAfterAFilm() async throws {
        try await withHome(library, leavesForPlayback: true) { session, stage in
            let ground = session.ui.stage, key = try #require(session.home.model.model.allTitles.first?.key)
            session.ui.navigation.select(.recents)
            #expect(await stage.until { ground.focus == .soft })
            let old = stage.host.pageScrollers
            stage.forget()
            // As a click on a tile does it.
            withAnimation(FlayerMotion.adaptive(FlayerMotion.page, reduceMotion: true)) { session.ui.navigation.openTitle(key: key) }
            #expect(await stage.until { old.allSatisfy { $0.window == nil } && stage.frames["home.top.back"] != nil })
            #expect(ground.focus == .clear, "the title page is about its film")
            #expect(stage.reports["home.hero.play"] == nil, "the old page became the home page")
            let back = try #require(stage.frames["home.top.back"])
            try await stage.press(at: CGPoint(x: back.midX, y: back.midY), count: 1)
            #expect(session.ui.navigation.route == .recents)
            #expect(await stage.until { ground.focus == .soft })
            session.model.media = FlayerMediaInfo(title: "a", sourceURL: URL(fileURLWithPath: "/fixture/a.mkv"), engine: .mpv, renderer: "Fixture")
            session.model.phase = .playing
            #expect(await stage.until { stage.host.pageScrollers.isEmpty }, "the page is gone while something plays")
            session.model.media = nil
            session.model.phase = .idle
            #expect(await stage.until { !stage.host.pageScrollers.isEmpty })
            #expect(ground.focus == .soft, "back from the film")
        }
    }

    /// The page is still sinking when it is opened again.
    @Test func aPageThatIsOpenedAgainWhileItSinksKeepsItsBackButton() async throws {
        try await withHome(library, reduceMotion: false) { session, stage in
            let key = try #require(session.home.model.model.allTitles.first?.key)
            session.ui.navigation.openTitle(key: key)
            #expect(await stage.until { stage.frames["home.top.back"] != nil })
            let back = try #require(stage.frames["home.top.back"])
            for pause in [20, 120, 300] {
                try await Task.sleep(for: .milliseconds(700))
                await stage.settle()
                try await stage.press(at: CGPoint(x: back.midX, y: back.midY), count: 1, passes: 2)
                #expect(session.ui.navigation.route == .home, "after \(pause) ms the button was there to be pressed")
                try await Task.sleep(for: .milliseconds(pause))
                await stage.settle(2)
                withAnimation(FlayerMotion.optional(FlayerMotion.page, reduceMotion: false)) { session.ui.navigation.openTitle(key: key) }
                await stage.settle(2)
            }
            try await Task.sleep(for: .milliseconds(700))
            await stage.settle()
            try await stage.press(at: CGPoint(x: back.midX, y: back.midY), count: 1)
            #expect(session.ui.navigation.route == .home && session.ui.overlay == .none)
        }
    }

    /// A still that is cut by the window's edge: the row must not move under the pointer before the second click of a double-click.
    @Test func aClickOnAStillAtTheEdgeLeavesTheRowWhereItIs() async throws {
        try await withHome((1...8).map { ("Harbor Lights \($0) (20\(10 + $0)).mkv", 900, false) }) { session, stage in
            var opened: [URL] = []
            session.home.opener = { if case .url(let url) = $0.source { opened.append(url) } }
            let titles = HomeView.stills(session.home.model.model)
            let cut = try #require(titles.first { title in
                let frame = stage.frames["home.strip.poster." + title.key] ?? .zero
                return frame.minX < Self.size.width - 40 && frame.maxX > Self.size.width + 20
            })
            let before = try #require(stage.frames["home.strip.poster." + cut.key]), point = CGPoint(x: before.minX + 40, y: before.minY + 24)
            try await stage.press(at: point, count: 1)
            try await Task.sleep(for: .milliseconds(200))
            await stage.settle()
            let after = try #require(stage.frames["home.strip.poster." + cut.key])
            #expect(session.ui.homeSelection?.key == cut.key && abs(after.minX - before.minX) <= 0.5, "\(before) \(after)")
            try await stage.press(at: point, count: 2)
            #expect(opened == [cut.resumeItem.url])
        }
    }

    /// Large stills, and a note of which films were asked for.
    @MainActor private final class LargeStills: RoomPictureProviding {
        private(set) var asked: [String] = []
        private let picture: RoomStagePicture?
        init() { picture = RoomStageTests.bitmap(2400, 1350).map { RoomStagePicture($0) } }
        func cached(_ subject: RoomSubject) -> RoomStagePicture? { nil }
        func updates(for subject: RoomSubject) -> AsyncStream<RoomStagePicture?> { AsyncStream { $0.yield(picture); $0.finish() } }
        func stills(for subject: RoomSubject) -> AsyncStream<RoomStagePicture?> { asked.append(subject.id); return updates(for: subject) }
    }

    /// One colour all over, so that a test can say which picture is drawn.
    private static func plain(_ color: NSColor, _ width: Int, _ height: Int) throws -> CGImage {
        let context = try #require(CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                             bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        context.setFillColor(color.cgColor)
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        return try #require(context.makeImage())
    }

    enum Hue { case red, green, blue, other }

    private static func hue(_ color: (red: CGFloat, green: CGFloat, blue: CGFloat)) -> Hue {
        let all = [(Hue.red, color.red), (.green, color.green), (.blue, color.blue)].sorted { $0.1 > $1.1 }
        return all[0].1 > 0.3 && all[0].1 > all[1].1 * 1.8 ? all[0].0 : .other
    }

    private static func hue(of image: CGImage?) -> Hue? {
        guard let image, let color = NSBitmapImageRep(cgImage: image).colorAt(x: image.width / 2, y: image.height / 2)?.usingColorSpace(.sRGB) else { return nil }
        return hue((red: color.redComponent, green: color.greenComponent, blue: color.blueComponent))
    }

    /// What is drawn in the upper middle of a film's card.
    private func cardHue(_ key: String, _ stage: Stage) -> Hue? {
        guard let frame = stage.frames["home.strip.poster." + key], let line = try? stage.pixels(atY: frame.minY + 50) else { return nil }
        let scale: CGFloat = CGFloat(line.count) / stage.host.bounds.width, x = Int(frame.midX * scale)
        guard line.indices.contains(x) else { return nil }
        let color: (red: CGFloat, green: CGFloat, blue: CGFloat) = line[x]
        return Self.hue(color)
    }

    /// Gives every film a red still and can take it back.
    @MainActor private final class TakenBackStills: RoomPictureProviding {
        private var streams: [AsyncStream<RoomStagePicture?>.Continuation] = []
        private let picture: RoomStagePicture?
        init(_ picture: CGImage) { self.picture = RoomStagePicture(picture) }
        func cached(_ subject: RoomSubject) -> RoomStagePicture? { nil }
        func updates(for subject: RoomSubject) -> AsyncStream<RoomStagePicture?> { AsyncStream { $0.finish() } }
        func stills(for subject: RoomSubject) -> AsyncStream<RoomStagePicture?> {
            AsyncStream { streams.append($0); $0.yield(picture) }
        }
        func takeBack() { for stream in streams { stream.yield(nil) } }
    }

    /// The match of a film was corrected: its card does not go on with the other film's still, nor does the next page that is opened.
    @Test func aStillThatIsTakenBackLeavesItsCard() async throws {
        let pictures = TakenBackStills(try Self.plain(.red, 640, 360)), poster = NSImage(cgImage: try Self.plain(.green, 200, 300), size: NSSize(width: 200, height: 300))
        try await withHome([("Harbor Lights (2021).mkv", 900, false)], prepare: { session in
            session.ui.stage.provider = pictures
            for title in session.home.model.model.allTitles { session.home.posters.seed(poster, forKey: title.key) }
        }) { session, stage in
            let key = try #require(HomeView.stills(session.home.model.model).first?.key), images = HomeStillImages.of(pictures)
            #expect(await stage.until { cardHue(key, stage) == .red }, "\(String(describing: cardHue(key, stage)))")
            pictures.takeBack()
            #expect(await stage.until { cardHue(key, stage) == .green }, "\(String(describing: cardHue(key, stage)))")
            #expect(images.image(for: key) == nil)
        }
    }

    /// Gives every film a red still from an online service, once, and says nothing when that may not be shown any more.
    @MainActor final class SilentStills: RoomPictureProviding {
        @Observable @MainActor final class Permission { var isRefused = false }
        let permission = Permission()
        private let picture: RoomStagePicture
        init(_ image: CGImage) {
            var picture = RoomStagePicture(image)
            picture.isOnline = true
            self.picture = picture
        }
        func cached(_ subject: RoomSubject) -> RoomStagePicture? { nil }
        func updates(for subject: RoomSubject) -> AsyncStream<RoomStagePicture?> { AsyncStream { $0.finish() } }
        func stills(for subject: RoomSubject) -> AsyncStream<RoomStagePicture?> { AsyncStream { $0.yield(picture) } }
        func isRefused(_ subject: RoomSubject) -> Bool { permission.isRefused }
    }

    /// A card that is out of sight listens to nobody, and the small pictures are kept for the next page: both ask before they show one.
    @Test func aCardShowsNoOnlineStillWithoutThePermissionAlsoWhenNobodyTookItBack() async throws {
        let pictures = SilentStills(try Self.plain(.red, 640, 360)), poster = NSImage(cgImage: try Self.plain(.green, 200, 300), size: NSSize(width: 200, height: 300))
        try await withHome([("Harbor Lights (2021).mkv", 900, false)], prepare: { session in
            session.ui.stage.provider = pictures
            for title in session.home.model.model.allTitles { session.home.posters.seed(poster, forKey: title.key) }
        }) { session, stage in
            let key = try #require(HomeView.stills(session.home.model.model).first?.key), images = HomeStillImages.of(pictures)
            #expect(await stage.until { cardHue(key, stage) == .red }, "\(String(describing: cardHue(key, stage)))")
            pictures.permission.isRefused = true
            #expect(await stage.until { cardHue(key, stage) == .green }, "\(String(describing: cardHue(key, stage)))")
            #expect(images.image(for: key) != nil && images.image(for: key, isRefused: true) == nil, "it is only not shown")
            pictures.permission.isRefused = false
            #expect(await stage.until { cardHue(key, stage) == .red }, "\(String(describing: cardHue(key, stage)))")
        }
    }

    /// A wide cover from the poster store is what is in memory; the still comes once and is kept small.
    @MainActor private final class WideCover: RoomPictureProviding {
        private let cover: NSImage, still: RoomStagePicture
        private var gave = false
        init(cover: CGImage, still: CGImage) {
            self.cover = NSImage(cgImage: cover, size: NSSize(width: cover.width, height: cover.height)); self.still = RoomStagePicture(still)
        }
        func cached(_ subject: RoomSubject) -> RoomStagePicture? { RoomStagePicture(cover) }
        func updates(for subject: RoomSubject) -> AsyncStream<RoomStagePicture?> { AsyncStream { $0.finish() } }
        func stills(for subject: RoomSubject) -> AsyncStream<RoomStagePicture?> {
            defer { gave = true }
            return AsyncStream { if !gave { $0.yield(still) }; $0.finish() }
        }
    }

    @Test func aWideCoverDoesNotTakeThePlaceOfTheStillOnACard() async throws {
        let pictures = WideCover(cover: try Self.plain(.green, 640, 360), still: try Self.plain(.red, 640, 360))
        try await withHome([("Harbor Lights (2021).mkv", 900, false)], prepare: { $0.ui.stage.provider = pictures }) { session, stage in
            let key = try #require(HomeView.stills(session.home.model.model).first?.key)
            #expect(await stage.until { cardHue(key, stage) == .red })
            session.ui.navigation.openTitle(key: key)
            #expect(await stage.until { stage.frames["detail.hero.play"] != nil })
            stage.forget()
            _ = session.ui.navigation.back()
            #expect(await stage.until { stage.frames["home.strip.poster." + key] != nil })
            try await Task.sleep(for: .milliseconds(300))
            await stage.settle()
            #expect(cardHue(key, stage) == .red, "\(String(describing: cardHue(key, stage)))")
        }
    }

    // MARK: A film that is matched, or matched differently, while its page stays open

    /// Two films of the same name: 71 has a red still, 72 a blue one; both posters are green. What is held is answered when the test says so.
    /// With `secondHasStill` false the blue one is missing at the service: 72 has a poster only.
    private final class TwoFilms: ArtworkTransport, @unchecked Sendable {
        private let lock = NSLock(), pictures: [String: Data], secondHasStill: Bool
        private var held: Set<String>, sent: [String] = []
        init(pictures: [String: Data], holding held: Set<String>, secondHasStill: Bool) { self.pictures = pictures; self.held = held; self.secondHasStill = secondHasStill }
        func hold(_ paths: Set<String>) { lock.withLock { held = paths } }
        /// The large pictures that were fetched.
        var paths: [String] { lock.withLock { sent } }

        func send(_ request: ArtworkHTTPRequest) async throws -> ArtworkHTTPResponse {
            let path = request.url.path
            lock.withLock { sent.append(path) }
            while lock.withLock({ held.contains { path.hasSuffix($0) } }) { try await Task.sleep(for: .milliseconds(5)) }
            func json(_ object: Any) -> ArtworkHTTPResponse { ArtworkHTTPResponse(status: 200, body: FakeArtworkTransport.json(object)) }
            if request.isImage {
                guard let data = pictures[request.url.lastPathComponent] else { return ArtworkHTTPResponse(status: 404) }
                return ArtworkHTTPResponse(status: 200, body: data)
            }
            switch path {
            case "/3/search/movie":
                return json(["page": 1, "results": [["id": 71, "title": "Harbor Lights", "original_title": "Harbor Lights", "release_date": "2021-05-01", "poster_path": "/poster.jpg"],
                                                    ["id": 72, "title": "Harbor Lights", "original_title": "Harbor Lights", "release_date": "1998-05-01", "poster_path": "/poster.jpg"]]])
            case "/3/movie/71": return json(["id": 71, "title": "Harbor Lights", "release_date": "2021-05-01", "backdrop_path": "/first.jpg"])
            case "/3/movie/72":
                var film: [String: Any] = ["id": 72, "title": "Harbor Lights", "release_date": "1998-05-01"]
                if secondHasStill { film["backdrop_path"] = "/second.jpg" }
                return json(film)
            case "/3/search/tv": return json(["page": 1, "results": [Any]()])
            case "/3/configuration": return json(["images": ["secure_base_url": "https://image.tmdb.org/t/p/", "poster_sizes": ["w500", "original"]]])
            case "/v0/search/subjects": return json(["total": 0, "data": [Any]()])
            case "/search/shows": return json([Any]())
            default: return ArtworkHTTPResponse(status: 404)
            }
        }
    }

    enum Consent { case given, unanswered, switchedOff }

    /// The home page of a library with one film, which is matched by the app itself.
    /// With `framed` the film's file is there, and a grey frame can be taken from it. `beside`: another film, without a match, is in the row too.
    private func withMatchedHome(_ consent: Consent = .given, holding held: Set<String> = [], secondHasStill: Bool = true, framed: Bool = false, beside: String? = nil,
                                 _ run: (FlayerSession, Stage, TwoFilms, HomeTitle) async throws -> Void) async throws {
        let rig = try HomeLibraryRig(label: "home-match"); defer { rig.finish() }
        if framed {
            try Data([1]).write(to: rig.insert("Harbor Lights (2021).mkv", daysAgo: 1, position: 900, folder: rig.root.path).url)
        } else {
            try rig.insert("Harbor Lights (2021).mkv", daysAgo: 1, position: 900)
        }
        if let beside { try rig.insert(beside, daysAgo: 2, position: 900) }
        func jpeg(_ color: NSColor, _ width: Int, _ height: Int) throws -> Data { ArtworkTestSupport.encode(try Self.plain(color, width, height), type: .jpeg) }
        let films = TwoFilms(pictures: ["first.jpg": try jpeg(.red, 1280, 720), "second.jpg": try jpeg(.blue, 1280, 720), "poster.jpg": try jpeg(.green, 500, 750)], holding: held, secondHasStill: secondHasStill)
        let prefs = FlayerPreferencesStore(fileURL: rig.root.appendingPathComponent("prefs.json"), mediaServerTokens: MemoryMediaServerTokenStore())
        prefs.value.persistHistory = true
        switch consent {
        case .given: prefs.keepOnlinePosterMatching()
        case .unanswered: break
        case .switchedOff: prefs.turnOffOnlinePosterMatching()
        }
        let defaults = FlayerInMemoryDefaults()
        let playlist = PlaylistStore(fileURL: rig.root.appendingPathComponent("playlist.json"), defaults: defaults, persistHistory: false)
        let session = FlayerSession(controller: PlaybackCoordinator(configuration: .init(softwareRendering: true, audioEnabled: false, persistHistory: false),
                                                                    playlist: playlist, library: rig.library, commandDefaults: defaults))
        session.attachedPreferences = prefs
        if framed {
            let frame = try jpeg(.gray, 640, 360)
            session.slots.set(FlayerThumbnailCache(directory: rig.root.appendingPathComponent("rows", isDirectory: true), persistsThumbnails: { false },
                                                   extractFrame: { _, _, _ in NSImage(data: frame).map { .init(image: $0) } }), for: FlayerSession.stillThumbnailsSlot)
        }
        let online = OnlineArtworkService.fake(transport: films, clock: FakeArtworkClock(), keys: .fake(saved: OnlineFixtures.key))
        session.home = FlayerHomeService(library: rig.library, preferences: prefs, online: online, builder: HomeFixtures.builder, drives: RemoteDriveRegistry(), isPassive: false)
        defer { session.home.model.reader.close() }
        session.home.applyPreferences()
        await session.home.settled()
        await session.home.model.refreshAndWait()
        let title = try #require(HomeView.stills(session.home.model.model).first)
        try await FlayerPreferencesStore.$scopedStore.withValue(prefs) {
            session.ui.stage.setGeometry(RoomGeometry(size: CGSize(width: 118, height: 76), contentX: 21, scale: 1))
            let stage = await Stage(HomeView(session: session).environment(\.roomFrame, RoomLayout.frame(windowSize: Self.size)).environment(\.roomStage, session.ui.stage), size: Self.size)
            defer { stage.close() }
            #expect(await stage.until { stage.frames["home.strip.poster." + title.key] != nil })
            try await run(session, stage, films, title)
        }
        session.ui.stage.reset()
        await session.controller.shutdown()
    }

    /// 匹配海报… of the film's menu, as the menu runs it, and a click on the other film in the dialog.
    private func matchDifferently(_ title: HomeTitle, _ session: FlayerSession) async throws {
        @MainActor final class Receipt { var dialog: HomeMatchDialog? }
        let receipt = Receipt()
        await HomeMatchDialog.$inspectPresentation.withValue({ shown in receipt.dialog = shown }) {
            HomeTitleActions(session: session).perform(.matchPoster, on: title)
            for _ in 0..<50 where receipt.dialog == nil { await Task.yield() }
        }
        let model = try #require(receipt.dialog).model
        await model.search()
        let other = try #require(model.candidates.first { $0.providerID == "72" }, "\(model.candidates.map(\.id)) \(model.phase)")
        #expect(await model.choose(other), "\(model.errorText ?? "")")
    }

    @Test func aFilmThatIsMatchedDifferentlyLosesItsStillEverywhereAtOnceAndGetsTheOther() async throws {
        try await withMatchedHome { session, stage, films, title in
            let ground = session.ui.stage, url = title.resumeItem.url
            #expect(await stage.until { Self.hue(of: ground.still) == .red && cardHue(title.key, stage) == .red }, "\(films.paths)")
            #expect(Self.hue(of: session.roomCue(for: url).still) == .red)
            await ground.settle()
            films.hold(["/second.jpg"])
            try await matchDifferently(title, session)
            #expect(session.roomCue(for: url).still == nil, "not even the film that is started now")
            #expect(await stage.until { ground.ground?.kind == .poster && ground.still == nil && cardHue(title.key, stage) == .green },
                    "\(String(describing: ground.ground?.kind)) \(String(describing: cardHue(title.key, stage)))")
            films.hold([])
            #expect(await stage.until { Self.hue(of: ground.still) == .blue && cardHue(title.key, stage) == .blue }, "\(films.paths)")
            await ground.settle()
            #expect(ground.ground?.kind == .still && Self.hue(of: session.roomCue(for: url).still) == .blue)
            #expect(session.ui.navigation.route == .home && ground.subject.id == title.key, "the page was never left")
            // Each large picture was fetched once, however often the service was asked.
            let large = films.paths.filter { $0.hasSuffix("/original/first.jpg") || $0.hasSuffix("/original/second.jpg") }
            #expect(large.count == 2, "\(films.paths)")
        }
    }

    @Test func aFilmThatIsMatchedDifferentlyOnItsPageShowsTheOtherPictureThere() async throws {
        try await withMatchedHome { session, stage, films, title in
            let ground = session.ui.stage, url = title.resumeItem.url
            #expect(await stage.until { Self.hue(of: ground.still) == .red })
            session.ui.navigation.openTitle(key: title.key)
            #expect(await stage.until { if case .pictures = ground.subject.source { return stage.frames["detail.hero.play"] != nil && Self.hue(of: ground.still) == .red } else { return false } },
                    "\(films.paths)")
            films.hold(["/second.jpg"])
            try await matchDifferently(title, session)
            // The page still has the first film's picture: it is not handed over any more, and the poster stands there meanwhile.
            #expect(await stage.until { ground.ground?.kind == .poster && ground.still == nil }, "\(String(describing: ground.ground?.kind))")
            films.hold([])
            #expect(await stage.until { Self.hue(of: ground.still) == .blue }, "\(films.paths)")
            await ground.settle()
            #expect(Self.hue(of: session.roomCue(for: url).still) == .blue)
        }
    }

    /// The film it really is has no large picture: the poster is all there is, and the other film's picture must not stay, neither the one
    /// from the service nor the smaller one of the page (`early`: the service's has not come by then).
    @Test func theWrongFilmsPictureGoesFromThePageAlsoWhenTheRightFilmHasNone() async throws {
        for early in [false, true] {
            try await withMatchedHome(holding: early ? ["/original/first.jpg"] : [], secondHasStill: false) { session, stage, films, title in
                let ground = session.ui.stage, url = title.resumeItem.url
                #expect(await stage.until { early ? ground.ground?.kind == .poster : Self.hue(of: ground.still) == .red })
                session.ui.navigation.openTitle(key: title.key)
                #expect(await stage.until { if case .pictures = ground.subject.source { return Self.hue(of: ground.still) == .red } else { return false } }, "\(films.paths)")
                await ground.settle()
                #expect(ground.knownPicture(for: title.key)?.isStandIn == early)
                try await matchDifferently(title, session)
                #expect(session.roomCue(for: url).still == nil, "\(early): not even the film that is started now")
                #expect(await stage.until { ground.ground?.kind == .poster && ground.still == nil }, "\(early) \(String(describing: ground.ground?.kind))")
                films.hold([])
                try await Task.sleep(for: .milliseconds(500))
                await stage.settle()
                #expect(ground.ground?.kind == .poster && ground.still == nil && session.roomCue(for: url).still == nil, "\(early): and it stays away")
                _ = session.ui.navigation.back()
                #expect(await stage.until { if case .title = ground.subject.source { return stage.frames["home.strip.poster." + title.key] != nil } else { return false } })
                await ground.settle()
                #expect(ground.ground?.kind == .poster && ground.still == nil && session.roomCue(for: url).still == nil, "\(early): nor on the home page")
                #expect(await stage.until { cardHue(title.key, stage) == .green })
            }
        }
    }

    /// A frame of the file is there without any permission. The film's own still takes its place once it can be had, and the frame stays
    /// until that moment.
    @Test func aFrameOfTheFileGivesWayToTheFilmsStillOnTheSamePage() async throws {
        for consent in [Consent.unanswered, .switchedOff, .given] {
            try await withMatchedHome(consent, holding: consent == .given ? ["/3/search/movie", "/original/first.jpg"] : ["/original/first.jpg"], framed: true) { session, stage, films, title in
                let ground = session.ui.stage, url = title.resumeItem.url
                #expect(await stage.until { Self.hue(of: ground.still) == .other && ground.knownPicture(for: title.key)?.isStandIn == false }, "\(consent)")
                await ground.settle()
                #expect(!films.paths.contains { $0.hasSuffix("first.jpg") }, "\(consent) \(films.paths)")
                switch consent {
                case .unanswered: session.home.keepOnlineMatching()
                case .switchedOff: await session.home.turnOnOnlineMatching()
                case .given: films.hold(["/original/first.jpg"])
                }
                var wasGone = false
                @MainActor func look() { if ground.still == nil || ground.ground?.kind != .still { wasGone = true } }
                #expect(await stage.until { look(); return films.paths.contains { $0.hasSuffix("/original/first.jpg") } }, "\(consent) \(films.paths)")
                #expect(Self.hue(of: ground.still) == .other, "\(consent)")
                films.hold([])
                #expect(await stage.until { look(); return Self.hue(of: ground.still) == .red && cardHue(title.key, stage) == .red }, "\(consent) \(films.paths)")
                #expect(!wasGone, "\(consent)")
                #expect(Self.hue(of: session.roomCue(for: url).still) == .red)
                #expect(films.paths.filter { $0.hasSuffix("/original/first.jpg") }.count == 1, "\(consent) \(films.paths)")
                #expect(session.ui.navigation.route == .home)
            }
        }
    }

    /// The first answer was "not yet"; the page stays where it is.
    @Test func aFilmGetsItsStillAsSoonAsItMayBeAskedForOrIsMatched() async throws {
        for consent in [Consent.unanswered, .switchedOff, .given] {
            try await withMatchedHome(consent, holding: consent == .given ? ["/3/search/movie"] : []) { session, stage, films, title in
                let ground = session.ui.stage
                if consent == .given { #expect(await stage.until { films.paths.contains("/3/search/movie") }) }
                try await Task.sleep(for: .milliseconds(300))
                await stage.settle()
                #expect(ground.still == nil && !films.paths.contains { $0.hasSuffix("/first.jpg") }, "\(consent) \(films.paths)")
                switch consent {
                case .unanswered: session.home.keepOnlineMatching()
                case .switchedOff: await session.home.turnOnOnlineMatching()
                case .given: films.hold([])
                }
                #expect(await stage.until { Self.hue(of: ground.still) == .red && cardHue(title.key, stage) == .red }, "\(consent) \(films.paths)")
                #expect(films.paths.filter { $0.hasSuffix("/original/first.jpg") }.count == 1, "\(consent) \(films.paths)")
                #expect(session.ui.navigation.route == .home)
                // Switched off again: a picture that may not be shown any more goes.
                guard consent == .switchedOff else { return }
                session.home.turnOffOnlineMatching()
                #expect(await stage.until { ground.still == nil && cardHue(title.key, stage) != .red })
            }
        }
    }

    /// 在线匹配 is switched off while the page of a film is open. The page shows only its own pictures and nobody listens to the stills service
    /// there: the large still goes from the ground all the same, and neither the card nor the ground of the home page brings it back.
    @Test func aStillFromAnOnlineServiceGoesFromTheFilmsPageAndStaysAwayFromTheHomePage() async throws {
        try await withMatchedHome { session, stage, films, title in
            let ground = session.ui.stage, url = title.resumeItem.url
            #expect(await stage.until { Self.hue(of: ground.still) == .red && cardHue(title.key, stage) == .red }, "\(films.paths)")
            session.ui.navigation.openTitle(key: title.key)
            #expect(await stage.until { if case .pictures(.some, _) = ground.subject.source { return stage.frames["detail.hero.play"] != nil && Self.hue(of: ground.still) == .red } else { return false } },
                    "the page has its own, smaller one")
            await ground.settle()
            #expect(ground.knownPicture(for: title.key)?.isStandIn == false, "and the one of the service stands there")
            session.home.turnOffOnlineMatching()
            #expect(session.roomCue(for: url).still == nil, "not even the film that is started now")
            #expect(await stage.until { ground.ground?.kind == .poster && ground.still == nil }, "\(String(describing: ground.ground?.kind))")
            stage.forget()
            _ = session.ui.navigation.back()
            #expect(await stage.until { stage.frames["home.strip.poster." + title.key] != nil })
            for _ in 0..<50 {
                try await Task.sleep(for: .milliseconds(10))
                await stage.settle(1)
                guard cardHue(title.key, stage) != .red, ground.still == nil else { Issue.record("it came back"); break }
            }
            await session.home.turnOnOnlineMatching()
            #expect(await stage.until { Self.hue(of: ground.still) == .red && cardHue(title.key, stage) == .red }, "and with the permission it is there again")
        }
    }

    /// A film's still was on the ground of the home page, then another film's; 在线匹配 is switched off, and the film's card shows a frame of the file
    /// now. The room still keeps the still. The page of the film, opened from the menu of its card, does not bring it back.
    @Test func aFilmsPageDoesNotBringBackTheOnlineStillWhenItsCardHasAFrameOfTheFile() async throws {
        try await withMatchedHome(framed: true, beside: "Quiet Salt (2020).mkv") { session, stage, films, title in
            let ground = session.ui.stage, url = title.resumeItem.url, stills = HomeView.stills(session.home.model.model)
            let other = try #require(stills.first { $0.key != title.key })
            #expect(await stage.until { Self.hue(of: ground.still) == .red && cardHue(title.key, stage) == .red }, "\(films.paths)")
            await ground.settle()
            session.ui.homeSelection = HomeSelection(key: other.key, newest: stills[0].key)
            #expect(await stage.until { ground.subject.id == other.key && Self.hue(of: ground.still) != .red })
            await ground.settle()
            #expect(Self.hue(of: ground.knownPicture(for: title.key)?.image) == .red, "it is kept")
            session.home.turnOffOnlineMatching()
            #expect(await stage.until {
                guard let now = session.home.model.model.allTitles.first(where: { $0.key == title.key }) else { return false }
                return session.stills.cached(.home(now))?.source == .frame && cardHue(title.key, stage) == .other
            }, "the card has the frame")
            #expect(ground.subject.id == other.key && session.home.posters.cachedUpdate(for: title, pixelWidth: FlayerMetrics.posterPixelWidth) != nil,
                    "the page begins with its poster")
            var cameBack = false
            session.ui.navigation.openTitle(key: title.key)
            #expect(await stage.until {
                if ground.subject.id == title.key, Self.hue(of: ground.still) == .red { cameBack = true }
                return ground.subject.id == title.key && stage.frames["detail.hero.play"] != nil
            })
            for _ in 0..<50 {
                try await Task.sleep(for: .milliseconds(10))
                await stage.settle(1)
                if Self.hue(of: ground.still) == .red || Self.hue(of: ground.knownPicture(for: title.key)?.image) == .red { cameBack = true }
            }
            #expect(!cameBack && Self.hue(of: session.roomCue(for: url).still) != .red)
        }
    }

    /// Of the films in the row only those that can be seen bring a large still into memory, and what is kept of it is small.
    @Test func onlyTheStillsInSightAreAskedForAndSmallOnesAreKept() async throws {
        let pictures = LargeStills()
        try await withHome((1...12).map { ("Harbor Lights \($0) (20\(10 + $0)).mkv", 900, false) }, prepare: { $0.ui.stage.provider = pictures }) { session, stage in
            let keys = HomeView.stills(session.home.model.model).map(\.key), images = HomeStillImages.of(pictures)
            #expect(keys.count == 6, "the row ends there")
            let frames = stage.frames, width = Self.size.width
            let first = keys.filter { key in frames["home.strip.poster." + key].map { $0.minX < width && $0.maxX > 0 } ?? false }
            #expect((3...6).contains(first.count), "\(first.count)")
            #expect(await stage.until { first.allSatisfy { images.image(for: $0) != nil } })
            #expect(Set(pictures.asked) == Set(first), "\(pictures.asked)")
            #expect(first.allSatisfy { images.image(for: $0)?.cgImage(forProposedRect: nil, context: nil, hints: nil)?.width == 472 })
            // The row is moved to its end.
            @MainActor func row(_ node: NSView) -> NSScrollView? {
                if let scroll = node as? NSScrollView, let width = scroll.documentView?.frame.width, width > scroll.contentSize.width + 100 { return scroll }
                return node.subviews.lazy.compactMap(row).first
            }
            let scroll = try #require(row(stage.host)), last = try #require(keys.last)
            #expect(images.image(for: last) == nil)
            scroll.contentView.scroll(to: CGPoint(x: (scroll.documentView?.frame.width ?? 0) - scroll.contentSize.width, y: 0))
            scroll.reflectScrolledClipView(scroll.contentView)
            #expect(await stage.until { images.image(for: last) != nil })
        }
    }

    enum EdgeOfTheRow: CaseIterable { case windowMargin, fade }

    /// The row goes on past both edges of the text column: into the window's margin at the right, and under the fade at the left. Beyond the
    /// column the system gives a picture no clicks (the content margins of a scroll view); wherever it does, the row must stay.
    @Test(arguments: EdgeOfTheRow.allCases)
    func aClickOnAPictureThatIsCutByAnEdgeOfTheColumnLeavesTheRowWhereItIs(_ edge: EdgeOfTheRow) async throws {
        try await withHome((1...8).map { ("Harbor Lights \($0) (20\(10 + $0)).mkv", 900, false) }) { session, stage in
            let layout = RoomLayout.frame(windowSize: Self.size), right = Self.size.width - layout.margin
            let titles = HomeView.stills(session.home.model.model), row = try #require(stage.row())
            @MainActor func frame(_ index: Int) throws -> CGRect { try #require(stage.frames["home.strip.poster." + titles[index].key]) }
            // Twelve points of the picture are left in the column, the rest is beyond it.
            let index = edge == .windowMargin ? 3 : 1, place = try frame(index)
            let by = edge == .windowMargin ? place.minX - (right - 12) : place.maxX - (layout.lead + 12)
            row.contentView.scroll(to: NSPoint(x: row.contentView.bounds.minX + by, y: row.contentView.bounds.minY))
            row.reflectScrolledClipView(row.contentView)
            await stage.settle()
            let before = row.contentView.bounds.minX, now = try frame(index)
            let beyond = edge == .windowMargin ? right + layout.margin / 2 : layout.lead - layout.leadInContent / 2
            let inside = edge == .windowMargin ? right - 6 : layout.lead + 6
            #expect(now.minX < beyond && beyond < now.maxX && now.minX < inside && inside < now.maxX, "\(now)")
            for x in [beyond, inside] {
                try await stage.press(at: CGPoint(x: x, y: now.minY + 24), count: 1)
                try await Task.sleep(for: .milliseconds(200))
                await stage.settle()
                #expect(abs(row.contentView.bounds.minX - before) <= 0.5, "at \(x): \(before) \(row.contentView.bounds.minX)")
            }
            #expect(session.ui.homeSelection?.key == titles[index].key, "the click in the column is on the picture")
        }
    }

    // MARK: The ring of the keyboard

    /// What the ring of a button changes along the middle of it, as contrast with what was there.
    private func ring(_ style: FlayerPillButton.Style, increaseContrast: Bool) async throws -> (strongest: CGFloat, wide: Int, darkens: Bool) {
        let stage = await Stage(ZStack {
            Color.black
            FlayerScrollView(.vertical, showsIndicators: false) {
                FlayerPillButton(title: "Play", symbol: "play.fill", style: style, size: .hero) {}.roomKeyStop {}.flayerLayoutProbe("button").padding(40)
            }
        }.environment(\.flayerKeyboardFocus, nil), size: CGSize(width: 320, height: 160), increaseContrast: increaseContrast)
        defer { stage.close() }
        let button = try #require(stage.frames["button"]), before = try stage.pixels(atY: button.midY)
        await stage.tab()
        #expect(await stage.until { true })
        let after = try stage.pixels(atY: button.midY)
        func light(_ c: (red: CGFloat, green: CGFloat, blue: CGFloat)) -> CGFloat {
            func linear(_ v: CGFloat) -> CGFloat { v <= 0.04045 ? v / 12.92 : pow((v + 0.055) / 1.055, 2.4) }
            return 0.2126 * linear(c.red) + 0.7152 * linear(c.green) + 0.0722 * linear(c.blue)
        }
        // The left end of the button only: the glyph and the words begin behind it.
        let scale = CGFloat(after.count) / 320, part = Int((button.minX - 6) * scale)..<Int((button.minX + 10) * scale)
        let ratios = part.map { x -> CGFloat in
            let a = light(before[x]), b = light(after[x])
            return (max(a, b) + 0.05) / (min(a, b) + 0.05)
        }
        return (ratios.max() ?? 1, ratios.filter { $0 >= 3 }.count, part.contains { light(after[$0]) < light(before[$0]) - 0.02 })
    }

    /// On the page the ring lies within the button. White on a white button nobody sees.
    @Test(arguments: [false, true])
    func theRingOfTheWhiteButtonStandsOutFromIt(_ increaseContrast: Bool) async throws {
        let white = try await ring(.prominent, increaseContrast: increaseContrast)
        #expect(white.strongest >= 3 && white.wide >= 2, "\(white)")
        let glass = try await ring(.secondary, increaseContrast: increaseContrast)
        #expect(glass.strongest >= 3 && !glass.darkens, "the other buttons keep the ring they have: \(glass)")
    }

    // MARK: What plays decides the film of the page

    @Test func whateverStartsPlayingTakesTheChoiceBack() async throws {
        try await withHome(library) { session, _ in
            let model = session.home.model.model, stills = HomeView.stills(model)
            session.ui.homeSelection = HomeSelection(key: stills[1].key, newest: stills[0].key)
            #expect(HomeView.current(model, selection: session.ui.homeSelection)?.key == stills[1].key)
            // The first one is played by a key, a menu or a drop: nothing of that asks the page.
            session.model.media = FlayerMediaInfo(title: "a", sourceURL: stills[0].resumeItem.url, engine: .mpv, renderer: "Fixture")
            session.model.phase = .playing
            for _ in 0..<200 where session.ui.homeSelection?.key == stills[1].key { try await Task.sleep(for: .milliseconds(5)) }
            #expect(HomeView.current(model, selection: session.ui.homeSelection)?.key == stills[0].key)
            session.model.media = nil
            session.model.phase = .idle
            // The film that was chosen stays chosen when it is the one that plays, and an unknown file leaves no choice.
            #expect(HomeSelection.playing(stills[1].resumeItem.url, in: model) == HomeSelection(key: stills[1].key, newest: stills[0].key))
            #expect(HomeSelection.playing(URL(fileURLWithPath: "/fixture/elsewhere.mkv"), in: model) == nil)
        }
    }

    // MARK: 剧集更新

    private static func follow(_ n: Int, _ event: String, episode: Int = 12) -> HomeFollowUpdateRowData {
        HomeFollowUpdateRowData(id: UUID(uuidString: String(format: "00000000-0000-4000-8000-%012d", n))!, title: "星环战记 第二季", event: event, // l10n-ignore
                                fullText: "星环战记 第二季 · " + event, episode: episode, eventIDs: []) // l10n-ignore
    }

    @Test(arguments: FlayerL10n.Language.allCases)
    func everyLineOfNewsSaysWhichEpisodeItPlays(_ language: FlayerL10n.Language) async throws {
        try await FlayerL10n.$override.withValue(language) {
            let upgrade = VodFollowUpgrade(episode: 124, sourceID: UUID(), line: "line-fixture", height: 2160)
            let rows = [HomeFollowUpdatesRules.eventText(kind: .episodesAdded, episodes: [123, 124, 125], upgrade: nil),
                        HomeFollowUpdatesRules.eventText(kind: .gapsFilled, episodes: [7], upgrade: nil),
                        HomeFollowUpdatesRules.eventText(kind: .qualityUpgrade, episodes: [], upgrade: upgrade),
                        HomeFollowUpdatesRules.eventText(kind: .firstAvailable, episodes: [1], upgrade: nil)].enumerated().map { Self.follow($0 + 1, $1, episode: 124) }
            let data = HomeFollowUpdatesData(rows: rows, totalRows: rows.count, notice: nil)
            // Told once for the language, not once for each of the 96 places.
            var faults: [String] = []
            for size in [FlayerTextSize.standard, .large, .larger, .largest] {
                for width in [CGFloat(520), 700, 1180] {
                    let frame = RoomLayout.frame(windowSize: CGSize(width: width, height: 760))
                    let stage = await Stage(HomeFollowUpdatesSection(data: data).environment(\.flayerTextScale, size.scale).padding(.leading, 40)
                        .frame(width: 40 + frame.innerWidth), size: CGSize(width: 40 + frame.innerWidth, height: 900))
                    defer { stage.close() }
                    for row in rows {
                        let id = "home.follow.\(row.id).", context = "\(language) \(size) \(width) \(row.event)"
                        let line = try #require(stage.frames[id + "row"]), cross = try #require(stage.frames[id + "ignore"])
                        if line.maxX > 40 + frame.innerWidth + 0.5 { faults.append("\(context): \(line) is wider than the page") }
                        for (part, text) in [("event", row.event), ("play", FL("播放第 \(row.episode) 集"))] {
                            guard let place = stage.frames[id + part] else { faults.append("\(context): no \(part)"); continue }
                            let natural = FlayerFit.textWidth(text, font: FlayerFit.nsFont(.roomCaption, scale: size.scale))
                            let single = FlayerFit.nsFont(.roomCaption, scale: size.scale).pointSize * 1.9
                            if place.width < natural - 2 && place.height <= single { faults.append("\(context): \(part) is cut, \(place) for \(natural)") }
                            if place.maxX > cross.minX || place.minY < line.minY || place.maxY > line.maxY + 0.5 { faults.append("\(context): \(part) \(place) leaves \(line)") }
                        }
                    }
                }
            }
            #expect(faults.isEmpty, "\(faults.count) faults, first: \(faults.prefix(3).joined(separator: "; "))")
        }
    }

    /// Below the first screen: on a page that is on screen, and on one that comes up for the click.
    @Test(arguments: [HomePage.home, .recents])
    func aClickOnTheNotificationBringsTheNewsUnderTheTopRow(from page: HomePage) async throws {
        let films = (1...30).map { ("Harbor Lights \($0) (19\(60 + $0)).mkv", $0 < 3 ? 900.0 : 0, $0 >= 3) }
        try await withHome(films, prepare: { $0.snapshotFollowUpdates = HomeFollowUpdatesData(rows: [Self.follow(1, "a"), Self.follow(2, "b")], totalRows: 2, notice: nil) }) { session, stage in
            #expect(try #require(stage.frames["home.follow.header"]).minY >= 760, "it is below the first screen")
            if page != .home {
                session.ui.navigation.select(page)
                #expect(await stage.until { stage.frames["home.recents.title"] != nil })
                #expect(await stage.until { session.ui.stage.focus == .soft }, "the wall stands on the film out of focus")
            }
            stage.forget()
            session.showFollowUpdatesFromNotification()
            #expect(await stage.until { (stage.frames["home.follow.header"]?.minY ?? 999) < 200 })
            let header = try #require(stage.frames["home.follow.header"])
            #expect(abs(header.minY - RoomMetrics.pageTop) <= 1, "\(header)")
            #expect(session.ui.navigation.route == .home && !session.homeFollowScrollRequest.isPending)
            // Answered once: the page is the user's again.
            try await stage.scroll(to: 0)
            await stage.settle()
            #expect((stage.verticalScroll()?.contentView.bounds.minY ?? -1) <= 0.5)
        }
    }

    /// A click on the notification while something plays is answered when the home page is back, unless the user went somewhere else first.
    @Test(arguments: [nil, HomePage.vod, .recents])
    func theNewsAskedForDuringPlaybackIsShownOnlyOnTheWayStraightHome(over page: HomePage?) async throws {
        let films = (1...30).map { ("Harbor Lights \($0) (19\(60 + $0)).mkv", $0 < 3 ? 900.0 : 0, $0 >= 3) }
        try await withHome(films, leavesForPlayback: true,
                           prepare: { $0.snapshotFollowUpdates = HomeFollowUpdatesData(rows: [Self.follow(1, "a")], totalRows: 1, notice: nil) }) { session, stage in
            session.model.media = FlayerMediaInfo(title: "a", sourceURL: URL(fileURLWithPath: "/fixture/a.mkv"), engine: .mpv, renderer: "Fixture")
            session.model.phase = .playing
            #expect(await stage.until { stage.verticalScroll() == nil }, "the page is gone while something plays")
            session.showFollowUpdatesFromNotification()
            await stage.settle()
            #expect(session.homeFollowScrollRequest.isPending)
            if let page {
                session.ui.navigation.select(page)
                session.ui.navigation.select(.home)
            }
            stage.forget()
            session.model.media = nil
            session.model.phase = .idle
            #expect(await stage.until { stage.frames["home.follow.header"] != nil })
            // Longer than the block waits for a layout.
            for _ in 0..<30 { try await Task.sleep(for: .milliseconds(20)); await stage.settle(1) }
            let top = try #require(stage.verticalScroll()).contentView.bounds.minY, header = try #require(stage.frames["home.follow.header"])
            if page == nil { #expect(abs(header.minY - RoomMetrics.pageTop) <= 1, "\(header)") } else { #expect(top <= 0.5, "\(top)") }
            #expect(!session.homeFollowScrollRequest.isPending)
        }
    }

    /// Tab goes from the line to its cross, and there the keys are the cross's own.
    @Test func theCrossOfALineIsAStopOfItsOwn() async throws {
        var done: [String] = []
        let focus = FlayerKeyboardFocus()
        let rows = [Self.follow(1, "a"), Self.follow(2, "b")]
        var actions = HomeFollowUpdatesActions()
        actions.play = { done.append("play \($0.event)") }
        actions.ignore = { done.append("ignore \($0.event)") }
        let stage = await Stage(HomeFollowUpdatesSection(data: HomeFollowUpdatesData(rows: rows, totalRows: 2, notice: nil), actions: actions).padding(40)
                                    .environment(\.flayerKeyboardFocus, focus), size: CGSize(width: 760, height: 300))
        defer { stage.close() }
        for stop in 0..<4 {
            await stage.tab()
            // The ring says so to the window, which otherwise gives Space to the player.
            #expect(focus.owners.count == 1, "stop \(stop): \(focus.owners.count) rings")
            try await stage.key(" ", code: 49)
        }
        #expect(done == ["play a", "ignore a", "play b", "ignore b"], "\(done)")
    }

    // MARK: The title page

    private static func picture(_ width: CGFloat, _ height: CGFloat) -> NSImage {
        NSImage(size: NSSize(width: width, height: height), flipped: false) { rect in
            NSColor(red: 0.3, green: 0.5, blue: 0.7, alpha: 1).setFill()
            rect.fill()
            return true
        }
    }

    @MainActor private struct Page {
        let session: FlayerSession, title: HomeTitle, films: [TitleDetailMemberFilm], related: TitleDetailRelatedSeries
        var stage: RoomStage { session.ui.stage }
    }

    /// The page of a series of twelve episodes with two films and one related series.
    private func withTitlePage(films: Bool = true, menu: (@MainActor ([[HomeMenuAnchor.MenuItem]]) -> Void)? = nil,
                               change: (inout TitleDetailFixture) -> Void = { _ in }, _ run: (Page, Stage) async throws -> Void) async throws {
        let chrome = try PlayerChromeFixture()
        defer { withExtendedLifetime(chrome) {} }
        let members = films ? [TitleDetailMemberFilm(id: "one", file: file(20, title: "星环战记"), matchedTitle: "星环战记"), // l10n-ignore
                               TitleDetailMemberFilm(id: "two", file: file(21, title: "晴空物语"), matchedTitle: "晴空物语")] : [] // l10n-ignore
        let related = TitleDetailRelatedSeries(key: "0", folderName: "0", compositeKey: "k0", compositeTitle: "雾港的回声", tmdbSeriesID: "9102", // l10n-ignore
                                               matchedTitle: "雾港的回声", folderURL: URL(fileURLWithPath: "/fixture/0"), // l10n-ignore
                                               episodes: [file(30, episode: 1, title: "a"), file(31, episode: 2, title: "b")])
        let first = TitleDetailFile(id: 1, url: URL(fileURLWithPath: "/fixture/1.mkv"), title: "1", season: 1, episode: 1, duration: 1800, resumePosition: 600,
                                    lastPlayed: HomeFixtures.epoch)
        let local = TitleDetailLocal(titleKey: "k", displayTitle: "时轨之门", kind: .series, // l10n-ignore
                                     files: [first] + (2...12).map { file(Int64($0), episode: $0, title: "\($0)") } + members.map(\.file),
                                     films: members, relatedSeries: [related])
        var fixture = TitleDetailFixture(local: local)
        change(&fixture)
        let title = HomeFixtures.title("Night Shift S01E01.mkv")
        chrome.session.ui.navigation.openTitle(key: title.key)
        let frame = RoomLayout.frame(windowSize: Self.size)
        let stage = await Stage(TitleDetailScreen(session: chrome.session, title: title, layout: HomeLayout.frame(windowWidth: Self.size.width), height: Self.size.height,
                                                  fixture: fixture, selectPage: { _ in })
            .environment(\.roomFrame, frame).environment(\.roomStage, chrome.session.ui.stage).environment(\.titleDetailFixture, fixture)
            .environment(\.titleDetailMenuReceipt, menu), size: Self.size)
        defer { stage.close() }
        #expect(await stage.until { stage.frames["detail.hero.play"] != nil })
        try await run(Page(session: chrome.session, title: title, films: members, related: related), stage)
    }

    /// Scrolls until the tile stands in the middle of the window, or as near to it as the end of the page allows, and says where.
    private func bringUp(_ id: String, _ stage: Stage) async throws -> CGPoint {
        let scroll = try #require(stage.verticalScroll())
        // The parts of the page are made as they come up.
        for _ in 0..<20 where stage.frames[id] == nil { try await stage.scroll(to: scroll.contentView.bounds.minY + 200) }
        // A place that was noted before the page went back to its head is an old one, so it is measured again after every step.
        for _ in 0..<4 {
            let frame = try #require(stage.frames[id], "no \(id)")
            let end = max((scroll.documentView?.frame.height ?? 0) - scroll.contentSize.height, 0)
            try await stage.scroll(to: min(max(scroll.contentView.bounds.minY + frame.midY - Self.size.height / 2, 0), end))
        }
        let now = try #require(stage.frames[id])
        #expect(now.minY > RoomMetrics.pageTop && now.maxY < Self.size.height, "\(id) \(now) \(scroll.contentView.bounds) of \(scroll.documentView?.frame.height ?? 0)")
        return CGPoint(x: now.midX, y: now.midY)
    }

    private static let relatedPoster = TMDBDetailImage(kind: .poster, path: "/related.jpg")!

    /// Two upright pictures, and the ground takes the last: it has to be the related series' own.
    @Test func aRelatedSeriesWithNothingButAPosterIsWhatTheGroundShows() async throws {
        try await withTitlePage(change: { (fixture: inout TitleDetailFixture) in
            var details = TMDBTitleDetails()
            details.poster = Self.relatedPoster
            fixture.poster = Self.picture(200, 300)
            fixture.relatedDetails = ["0": details]
            fixture.relatedEnrichments = ["0": .ready(details, freshness: .fresh)]
            fixture.images = [Self.relatedPoster: Self.picture(220, 330)]
        }) { page, stage in
            try await stage.press(at: try await bringUp("detail.related.0.tile", stage), count: 1)
            let id = page.title.key + "|0"
            #expect(await stage.until { page.stage.subject.id == id })
            let shown = try #require(page.stage.knownPicture(for: id)?.image)
            #expect(shown.width * 330 == shown.height * 220 && shown.height % 330 == 0, "\(shown.width) x \(shown.height)")
        }
    }

    /// The still of the page's own title must not be kept as the related series': a still is never replaced by a poster.
    @Test func untilTheRelatedSeriesHasItsPictureTheGroundStaysAndNothingIsKeptForIt() async throws {
        try await withTitlePage(change: { (fixture: inout TitleDetailFixture) in
            fixture.backdrop = Self.picture(320, 180)
            fixture.relatedEnrichments = ["0": .loading]
        }) { page, stage in
            #expect(page.stage.subject.id == page.title.key && page.stage.still != nil)
            try await stage.press(at: try await bringUp("detail.related.0.tile", stage), count: 1)
            await stage.settle()
            let id = page.title.key + "|0"
            #expect(page.stage.subject.id == page.title.key && page.stage.still != nil, "\(page.stage.subject.id)")
            #expect(page.stage.knownPicture(for: id) == nil)
            page.stage.show(RoomSubject(id: id, source: .pictures(still: nil, poster: Self.picture(220, 330))))
            #expect(page.stage.knownPicture(for: id)?.kind == .poster, "its own picture is taken when it comes")
        }
    }

    /// Answers what the page of a series asks for; what is held is answered when the test says so.
    private final class Answers: ArtworkTransport, @unchecked Sendable {
        private let lock = NSLock()
        private var held: Set<String>
        init(holding held: Set<String>) { self.held = held }
        func release() { lock.withLock { held = [] } }

        func send(_ request: ArtworkHTTPRequest) async throws -> ArtworkHTTPResponse {
            let path = request.url.path
            while lock.withLock({ held.contains(path) }) { try await Task.sleep(for: .milliseconds(5)) }
            func json(_ object: [String: Any]) -> ArtworkHTTPResponse { ArtworkHTTPResponse(status: 200, body: FakeArtworkTransport.json(object)) }
            if request.isImage {
                if path.hasSuffix("/missing.jpg") { return ArtworkHTTPResponse(status: 404) }
                return ArtworkHTTPResponse(status: 200, body: ArtworkTestSupport.jpeg(width: 640, height: 360, seed: path.hasSuffix("/a.jpg") ? 3 : 7))
            }
            switch path {
            case "/3/tv/9102": return json(["id": 9102, "name": "A", "backdrop_path": "/a.jpg"])
            case "/3/tv/9103": return json(["id": 9103, "name": "B", "poster_path": "/missing.jpg", "backdrop_path": "/missing.jpg"])
            case "/3/tv/9104": return json(["id": 9104, "name": "C", "backdrop_path": "/c.jpg"])
            case "/3/movie/7001": return json(["id": 7001, "title": "D", "backdrop_path": "/d.jpg"])
            default: return ArtworkHTTPResponse(status: 404)
            }
        }
    }

    /// A page that loads what it shows: a series with a frame of its own, three related series (the first has a picture, the second names
    /// two that cannot be fetched, the third has one) and two films (one TMDB knows, one with nothing but a frame).
    @MainActor private struct LivePage {
        let session: FlayerSession, title: HomeTitle, answers: Answers, stage: Stage, tiles: [Chosen: (tile: String, key: String)]
        var ground: RoomStage { session.ui.stage }
        func id(_ chosen: Chosen) -> String { title.key + "|" + (tiles[chosen]?.key ?? "-") }

        /// What the ground was about at any time until it is about `last`, or for so many passes.
        func subjects(until last: String? = nil, passes: Int = 400) async -> Set<String> {
            var seen: Set<String> = [ground.subject.id]
            for _ in 0..<passes where ground.subject.id != last {
                await stage.settle(1)
                seen.insert(ground.subject.id)
                try? await Task.sleep(for: .milliseconds(2))
            }
            return seen
        }
    }

    enum Chosen: CaseIterable { case pictured, failing, series, film, frameOnly }

    private func choose(_ chosen: Chosen, _ page: LivePage) async throws {
        let tile = try #require(page.tiles[chosen]?.tile)
        try await page.stage.press(at: try await bringUp(tile, page.stage), count: 1)
        // A choice takes the page back to its head; until it is there it cannot be scrolled to the next one.
        #expect(await page.stage.until { (page.stage.verticalScroll()?.contentView.bounds.minY ?? 0) <= 0.5 }, "the page is at its head")
        try await Task.sleep(for: .milliseconds(400))
        await page.stage.settle()
    }

    private func withLivePage(holding held: Set<String> = [], matching: Bool = true, _ run: (LivePage) async throws -> Void) async throws {
        let chrome = try PlayerChromeFixture()
        defer { withExtendedLifetime(chrome) {} }
        let rig = try HomeLibraryRig(label: "title-ground"); defer { rig.finish() }
        let store = try #require(rig.library.artworkStore), database = try #require(rig.library.database)
        store.saveTMDBImageConfig(base: "https://image.tmdb.org/t/p/", size: "w500")
        let base = rig.root.appendingPathComponent("星环战记 (2011)", isDirectory: true), folder = base.appendingPathComponent("S01", isDirectory: true) // l10n-ignore
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        func item(_ name: String, in folder: URL, episode: Int?, frame: (width: Int, height: Int)?) throws -> HomeItem {
            let (id, url) = try rig.insert(name, daysAgo: Double(episode ?? 5), duration: episode == nil ? 6000 : 1440, folder: folder.path)
            try Data([0]).write(to: url)
            if let frame {
                let file = rig.root.appendingPathComponent("frame-\(id).jpg")
                try ArtworkTestSupport.jpeg(width: frame.width, height: frame.height).write(to: file)
                try database.run("UPDATE media SET thumbnail_path = ? WHERE id = ?", [.text(file.path), .integer(id)])
            }
            var parsed = MediaTitleParser.parse(url: url)
            if let episode { parsed.title = "星环战记"; parsed.year = 2011; parsed.season = 1; parsed.episode = episode; parsed.kind = .episode } // l10n-ignore
            try store.saveIdentity(MediaIdentityRecord(mediaID: id, parsed: parsed))
            return HomeItem(id: id, url: url, title: name, season: episode == nil ? nil : 1, episode: episode, duration: episode == nil ? 6000 : 1440,
                            resumePosition: 0, watched: false, lastPlayed: HomeFixtures.epoch)
        }
        let items = try (1...2).map { try item("S01E0\($0).mkv", in: folder, episode: $0, frame: (320, 180)) }
        func member(_ name: String, _ key: String, frame: (width: Int, height: Int)?) throws -> HomeMemberFilm {
            let file = try item(name, in: rig.root, episode: nil, frame: frame)
            return HomeMemberFilm(title: HomeTitle(key: key, memberKeys: [key], displayTitle: key, kind: .film, guess: .film, year: 2012, items: [file], resumeItem: file,
                                                   lastPlayed: HomeFixtures.epoch, progress: 0, isFinished: false, isUnfinished: false, remainingSeconds: nil,
                                                   caption: .year(2012), canReveal: false))
        }
        let known = try member("时轨之门 (2012).mkv", "时轨之门|2012", frame: nil), bare = try member("晴空物语 (2013).mkv", "晴空物语|2013", frame: (480, 270)) // l10n-ignore
        try store.lockMatch(key: known.title.key, provider: "tmdb", providerID: "7001", contentFacts: PosterContentFacts(media: .movie, genreIDs: []), confirmedTileWide: true)
        let key = "星环战记|2011" // l10n-ignore
        let title = HomeTitle(key: key, memberKeys: [key], displayTitle: "星环战记", kind: .series, guess: .anime, year: 2011, items: items, resumeItem: items[0], // l10n-ignore
                              lastPlayed: HomeFixtures.epoch, progress: 0, isFinished: false, isUnfinished: false, remainingSeconds: nil,
                              caption: .year(2011), canReveal: false, memberFilms: [known, bare])
        let units: [(name: String, chosen: Chosen, tv: String)] = [("雾港的回声", .pictured, "9102"), ("晴空物语", .failing, "9103"), ("时轨之门", .series, "9104")] // l10n-ignore
        for unit in units {
            let place = base.appendingPathComponent(unit.name, isDirectory: true)
            try FileManager.default.createDirectory(at: place, withIntermediateDirectories: true)
            for n in 1...4 { try Data([0]).write(to: place.appendingPathComponent("S01E0\(n).mkv")) }
        }
        let prefs = FlayerPreferencesStore(fileURL: rig.root.appendingPathComponent("prefs.json"), mediaServerTokens: MemoryMediaServerTokenStore())
        prefs.value.persistHistory = true
        if matching { prefs.keepOnlinePosterMatching() }
        let answers = Answers(holding: held)
        let online = OnlineArtworkService.fake(transport: answers, clock: FakeArtworkClock(), keys: .fake(saved: OnlineFixtures.key), isSwitchOn: { matching })
        let home = FlayerHomeService(library: rig.library, preferences: prefs, online: online, builder: HomeModelBuilder(fileExists: { _ in true }),
                                     drives: RemoteDriveRegistry(), isPassive: false, probeDuration: { _ in 1440 })
        defer { home.model.reader.close() }
        // The folders beside the season become related series by a choice of the user's.
        let read = await home.titleDetail.localDetailsWithDiscovery(for: title)
        for unit in units {
            let found = try #require(read.discoveredUnits.first { $0.folderName == unit.name }, "\(read.discoveredUnits.map(\.folderName))")
            try store.lockMatch(key: found.compositeKey, provider: "tmdb", providerID: unit.tv, contentFacts: PosterContentFacts(media: .tv, genreIDs: [16]),
                                matchedTitle: unit.name, confirmedTileWide: true)
        }
        chrome.session.home = home
        chrome.session.ui.navigation.openTitle(key: title.key)
        let frame = RoomLayout.frame(windowSize: Self.size)
        let stage = await Stage(TitleDetailScreen(session: chrome.session, title: title, layout: HomeLayout.frame(windowWidth: Self.size.width), height: Self.size.height,
                                                  fixture: nil, selectPage: { _ in })
            .environment(\.roomFrame, frame).environment(\.roomStage, chrome.session.ui.stage), size: Self.size)
        defer { stage.close() }
        var tiles: [Chosen: (tile: String, key: String)] = [:]
        // The shelf has a tile for each once the folders are read; the keys are the page's own.
        let model = TitleDetailModel(title: title, home: home)
        await model.run()
        for unit in units {
            let group = try #require(model.local.relatedSeries.first { $0.tmdbSeriesID == unit.tv }, "\(model.local.seasons.map(\.id)) \(model.local.discoveredUnits.map(\.classification))")
            tiles[unit.chosen] = ("detail.related.\(group.key).tile", group.key)
        }
        for (film, chosen) in [(known, Chosen.film), (bare, .frameOnly)] {
            let found = try #require(model.sortedFilms.first { $0.id == film.title.key }, "\(model.sortedFilms.map(\.id))")
            tiles[chosen] = ("detail.film.\(found.file.id).tile", found.id)
        }
        model.stop()
        let page = LivePage(session: chrome.session, title: title, answers: answers, stage: stage, tiles: tiles)
        #expect(await stage.until { page.ground.subject.id == title.key && page.ground.still != nil }, "the page begins with the title's own picture")
        try await run(page)
    }

    /// A picture that is named but cannot be had is no reason to wait: the ground is the title's own again, and says so.
    /// The second time its details are known from the start, with the names of the pictures in them.
    @Test func aRelatedSeriesWhosePicturesCannotBeFetchedLeavesTheGroundToTheTitle() async throws {
        try await withLivePage { page in
            for time in 1...2 {
                try await choose(.pictured, page)
                #expect(await page.stage.until { page.ground.subject.id == page.id(.pictured) }, "\(time) \(page.ground.subject.id)")
                try await choose(.failing, page)
                #expect(await page.stage.until { page.ground.subject.id == page.title.key }, "\(time) \(page.ground.subject.id)")
                let own = try #require(page.ground.still)
                #expect(own.width == 320, "\(time) \(own.width) x \(own.height)")
                #expect(page.ground.knownPicture(for: page.id(.failing)) == nil)
            }
        }
    }

    /// From the click until its own picture is there the ground stays with the one before. The series' picture never comes in between.
    @Test(arguments: [Chosen.series, .film])
    func untilTheDetailsOfTheChosenOneAreThereTheGroundStaysWithTheOneBefore(_ next: Chosen) async throws {
        try await withLivePage(holding: ["/3/tv/9104", "/3/movie/7001"]) { page in
            try await choose(.pictured, page)
            #expect(await page.stage.until { page.ground.subject.id == page.id(.pictured) }, "\(page.ground.subject.id)")
            let tile = try #require(page.tiles[next]?.tile), point = try await bringUp(tile, page.stage)
            try await page.stage.press(at: point, count: 1, passes: 1)
            let waiting = await page.subjects(passes: 80)
            #expect(waiting == [page.id(.pictured)], "\(waiting)")
            page.answers.release()
            let coming = await page.subjects(until: page.id(next))
            #expect(page.ground.subject.id == page.id(next) && coming.isSubset(of: [page.id(.pictured), page.id(next)]), "\(coming)")
            #expect(await page.stage.until { page.ground.knownPicture(for: page.id(next))?.kind == .still })
        }
    }

    /// A film with a frame, without a poster and without a match, online and with the matching switched off: the frame is its picture.
    @Test(arguments: [true, false])
    func aFilmWithNothingButAFrameIsWhatTheGroundShows(matching: Bool) async throws {
        try await withLivePage(matching: matching) { page in
            try await choose(.frameOnly, page)
            #expect(await page.stage.until { page.ground.subject.id == page.id(.frameOnly) }, "\(page.ground.subject.id)")
            let shown = try #require(page.ground.still)
            #expect(shown.width == 480, "\(shown.width) x \(shown.height)")
        }
    }

    /// With the matching switched off nothing is asked for, so there is nothing to wait for.
    @Test func whatMayNotBeAskedForIsNotWaitedFor() async throws {
        try await withLivePage(matching: false) { page in
            try await choose(.frameOnly, page)
            _ = await page.stage.until { page.ground.subject.id == page.id(.frameOnly) }
            for next in [Chosen.series, .film] {
                try await choose(next, page)
                #expect(await page.stage.until { page.ground.subject.id == page.title.key }, "\(next) \(page.ground.subject.id)")
            }
        }
    }

    enum Work: CaseIterable { case film, series }

    @Test(arguments: Work.allCases)
    func theSecondClickPlaysTheWorkThatTheFirstOneChoseWhereverItsPosterIsNow(_ work: Work) async throws {
        try await withTitlePage { page, stage in
            var opened: [URL] = []
            page.session.home.opener = { if case .url(let url) = $0.source { opened.append(url) } }
            let point = try await bringUp(work == .film ? "detail.film.21.tile" : "detail.related.0.tile", stage)
            let expected = work == .film ? page.films[1].file.url : page.related.episodes[0].url
            #expect((stage.verticalScroll()?.contentView.bounds.minY ?? 0) > 100, "the shelf is reached by scrolling")
            try await stage.press(at: point, count: 1)
            #expect(await stage.until { (stage.verticalScroll()?.contentView.bounds.minY ?? 0) <= 0.5 }, "the page is at its head")
            #expect(opened.isEmpty)
            try await stage.press(at: point, count: 2)
            try await stage.press(at: point, count: 3)
            #expect(opened == [expected], "\(opened)")
        }
    }

    /// Nothing lies over the page for any other click: after a choice its first button works at once.
    @Test func aSingleClickAfterTheChoiceReachesWhatItIsOn() async throws {
        try await withTitlePage { page, stage in
            var opened: [URL] = []
            page.session.home.opener = { if case .url(let url) = $0.source { opened.append(url) } }
            let poster = try await bringUp("detail.film.21.tile", stage)
            try await stage.press(at: poster, count: 1)
            #expect(await stage.until { (stage.verticalScroll()?.contentView.bounds.minY ?? 0) <= 0.5 })
            let play = try #require(stage.frames["detail.hero.play"])
            // A double-click that began somewhere else is not the shelf's either.
            try await stage.press(at: CGPoint(x: play.midX, y: play.midY), count: 1)
            #expect(opened == [page.films[1].file.url])
        }
    }

    @Test func onlyTheClickThatGoesOnFromTheChoiceIsTaken() throws {
        func event(_ type: NSEvent.EventType, _ count: Int, x: CGFloat = 100) throws -> NSEvent {
            try #require(NSEvent.mouseEvent(with: type, location: NSPoint(x: x, y: 100), modifierFlags: [], timestamp: 0, windowNumber: 7, context: nil,
                                            eventNumber: 0, clickCount: count, pressure: 1))
        }
        var plays = 0
        let click = TitleDetailSecondClick()
        click.play = { plays += 1 }
        click.arm(by: try event(.leftMouseUp, 1))
        #expect(try click.takes(event(.leftMouseDown, 2)) && click.takes(event(.leftMouseUp, 2)) && plays == 1)
        #expect(try click.takes(event(.leftMouseDown, 3)) && click.takes(event(.leftMouseUp, 3)) && plays == 1, "a third click does not start it again")
        // Somewhere else; after a first click of its own, although it is where the poster was; and after a choice by the keyboard.
        click.arm(by: try event(.leftMouseUp, 1))
        #expect(try !click.takes(event(.leftMouseDown, 2, x: 140)) && !click.takes(event(.leftMouseUp, 2, x: 140)))
        #expect(try !click.takes(event(.leftMouseDown, 1)) && !click.takes(event(.leftMouseUp, 1)) && !click.takes(event(.leftMouseDown, 2)))
        click.arm(by: nil)
        #expect(try !click.takes(event(.leftMouseDown, 2)) && plays == 1)
    }

    @Test func commandReturnStartsTheTitleAgainAndTheMenuKeyOpensItsMenu() async throws {
        var menus: [[[HomeMenuAnchor.MenuItem]]] = []
        try await withTitlePage(menu: { menus.append($0) }) { page, stage in
            var opened: [FlayerOpenRequest] = []
            page.session.home.opener = { opened.append($0) }
            try await stage.key("\r", code: 36, .command)
            #expect(opened.count == 1 && opened.first?.startTime == 0, "\(opened)")
            try await stage.key(String(UnicodeScalar(NSMenuFunctionKey)!), code: 110)
            let titles = try #require(menus.first).flatMap { $0 }.map(\.title)
            #expect(menus.count == 1 && titles.contains(TitleDetailText.playFromStart) && titles.contains(FL("匹配海报…")), "\(titles)")
        }
    }

    @Test func aFilmOnTheShelfSaysWhatIsMissingAndWhyItIsThere() async throws {
        let parts = [file(40, title: "a"), TitleDetailFile(id: 41, url: URL(fileURLWithPath: "/fixture/41.mkv"), title: "b", duration: 1800, resumePosition: 600,
                                                          lastPlayed: HomeFixtures.epoch), file(42, title: "c")]
        let long = TitleDetailMemberFilm(id: "long", file: parts[0], files: parts, matchedTitle: "晴空物语", // l10n-ignore
                                         placementNote: .byLengthFilm(folderLabel: "S1", fileMinutes: 90, episodeMinutes: 24))
        let gone = TitleDetailMemberFilm(id: "gone", file: file(43, title: "d"), matchedTitle: "雾港的回声", placementNote: .manual) // l10n-ignore
        let rows = TitleDetailFilms.rows(films: [long, gone], matches: [:], movieDetails: [:], selectedFilmKey: nil, missing: [42, 43], drives: RemoteDriveRegistry())
        #expect(rows[0].status != .none && rows[0].tileCaption != rows[0].caption && !rows[0].isMissing)
        #expect(rows[0].tileNote == FL("缺 \(1) 部分"), "\(rows[0].tileNote)")
        #expect(rows[1].isMissing && rows[1].tileCaption == FL("找不到文件"))
        // Both notes stand under the posters, whole.
        let local = TitleDetailLocal(titleKey: "k", displayTitle: "时轨之门", kind: .series, files: [file(1, episode: 1, title: "1")] + parts + [gone.file], films: [long, gone]) // l10n-ignore
        let model = TitleDetailModel(title: HomeFixtures.title("Night Shift S02E05.mkv"), home: nil, fixture: TitleDetailFixture(local: local))
        let chrome = try PlayerChromeFixture()
        defer { withExtendedLifetime(chrome) {} }
        let shelf = TitleDetailRelatedShelf(films: [long, gone], rows: rows, related: [], activeGroup: .numbered(1), model: model, session: chrome.session,
                                            choose: { _, _ in }, play: { _, _ in }, reveal: { _ in }, revealFolder: { _ in })
        let stage = await Stage(shelf.padding(32), size: CGSize(width: 700, height: 420))
        defer { stage.close() }
        let tile = try #require(stage.frames["detail.film.\(rows[0].fileID).tile"]), note = try #require(stage.frames["detail.film.\(rows[0].fileID).note"])
        let why = try #require(stage.frames["detail.film.\(rows[0].fileID).placement"]), manual = try #require(stage.frames["detail.film.43.placement"])
        #expect(note.maxX <= tile.maxX + 0.5 && why.maxX <= tile.maxX + 0.5 && why.minY >= note.maxY - 0.5 && manual.height > 8, "\(tile) \(note) \(why) \(manual)")
        // The films are counted beside related series as well.
        #expect(TitleDetailRelatedShelf.count(films: [long, gone], hasSeries: false) == TitleDetailFilms.summary(films: [long, gone]))
        #expect(TitleDetailRelatedShelf.count(films: [long, gone], hasSeries: true)?.hasSuffix(TitleDetailFilms.summary(films: [long, gone])) == true)
        #expect(TitleDetailRelatedShelf.count(films: [], hasSeries: true) == nil)
    }

    // MARK: Rules

    @Test func aWallMakesRoomForOneMorePosterRatherThanEndShort() {
        for width in stride(from: CGFloat(640), through: 2200, by: 20) {
            let frame = RoomLayout.frame(windowSize: CGSize(width: width, height: 760))
            let wall = frame.wall
            #expect(wall.columns >= frame.posterColumns && wall.columns <= frame.posterColumns + 1)
            #expect(wall.posterWidth <= frame.posterWidth && wall.posterWidth >= frame.posterWidth * RoomMetrics.wallPosterGive - 1)
            #expect(CGFloat(wall.columns) * wall.posterWidth + CGFloat(wall.columns - 1) * frame.pictureGap <= frame.innerWidth + 0.5, "\(width)")
        }
        #expect(RoomLayout.frame(windowSize: CGSize(width: 1180, height: 760)).wall.columns == 6)
    }

    @Test func theTopRowBelongsToTheNewestPageAndGoesBackWhenItLeaves() {
        let bar = RoomBarModel(), home = UUID(), detail = UUID()
        #expect(bar.items == nil)
        bar.set(home, RoomBarItems(page: .home))
        bar.set(detail, RoomBarItems(page: .home, detail: .init(backTitle: "a", backLabel: "b", back: {})))
        #expect(bar.items?.detail != nil)
        bar.set(home, RoomBarItems(page: .home, scrolled: true))
        #expect(bar.items?.detail != nil, "the page that sinks does not take the row back")
        bar.remove(detail)
        #expect(bar.items == RoomBarItems(page: .home, scrolled: true))
        // A page that is opened again while it sinks is there without having reported again.
        bar.set(detail, RoomBarItems(page: .home, titleKey: "k"))
        bar.set(UUID(), RoomBarItems(page: .home))
        #expect(bar.items(showing: "k")?.titleKey == "k" && bar.items(showing: nil)?.titleKey == nil && bar.items(showing: "other")?.titleKey == nil)
        // The same look is the same row, whatever its closures are; another title is not.
        #expect(RoomBarItems(page: .home, detail: .init(backTitle: "a", backLabel: "b", back: {})) == RoomBarItems(page: .home, detail: .init(backTitle: "a", backLabel: "b", back: { _ = 1 })))
        #expect(RoomBarItems(page: .home, detail: .init(backTitle: "a", backLabel: "b", back: {})) != RoomBarItems(page: .home, detail: .init(backTitle: "a", backLabel: "b", back: {}, stickyTitle: "c")))
    }
}
