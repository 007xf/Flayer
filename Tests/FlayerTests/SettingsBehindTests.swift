import AppKit
import SwiftUI
import Testing
@testable import Flayer

/// What must not be lost: the page behind the settings, and the settings themselves when the window changes width or the film ends under
/// them. Everything here runs in real hosted views in windows off the screen.
@Suite("Settings: nothing behind them or in them is built again", .serialized)
@MainActor struct SettingsBehindTests {
    private final class KeyableWindow: NSWindow {
        override var canBecomeKey: Bool { true }
        override var isKeyWindow: Bool { true }
    }

    private final class Frames { var all: [String: CGRect] = [:] }

    /// On the main actor: a nested type does not take that over from the suite, and its `async` parts would lay the window out on another
    /// thread while the main one draws it.
    @MainActor private final class Stage {
        let window: NSWindow
        let host: NSView
        let frames = Frames()

        init<V: View>(_ view: V, size: CGSize, reduceTransparency: Bool = false, textScale: CGFloat = 1) async {
            _ = NSApplication.shared
            let frames = frames
            // The view takes the size of the window, so that a test can change it.
            let root = view
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                .coordinateSpace(name: "flayerLayoutProbe")
                .environment(\.flayerLayoutProbe) { frames.all[$0] = $1 }
                .environment(\.flayerTextScale, textScale)
                .environment(\.flayerSnapshot, FlayerSnapshotContext(standInGlass: !reduceTransparency, launchProgress: 1))
                .environment(\.flayerAccessibility, FlayerAccessibilityOverride(reduceMotion: true, reduceTransparency: reduceTransparency))
                .flayerFamilyRoot(.room)
                .flayerHostedRoot(focus: FlayerKeyboardFocus())
            let host = NSHostingView(rootView: root)
            host.sizingOptions = []
            host.safeAreaRegions = []
            host.frame = CGRect(origin: .zero, size: size)
            self.host = host
            window = KeyableWindow(contentRect: host.frame, styleMask: [.borderless], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.contentView = host
            window.setFrameOrigin(NSPoint(x: -20_000, y: -20_000))
            window.orderBack(nil)
            await settle()
        }

        func close() { window.contentView = nil; window.close() }

        func settle() async {
            for _ in 0..<3 {
                for _ in 0..<4 {
                    host.layoutSubtreeIfNeeded()
                    await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in DispatchQueue.main.async { done.resume() } }
                    _ = RunLoop.main.run(mode: .default, before: .distantPast)
                }
                // The short fade of Reduce Motion.
                try? await Task.sleep(for: .milliseconds(120))
            }
            host.layoutSubtreeIfNeeded()
        }

        func resize(_ width: CGFloat) async {
            window.setContentSize(NSSize(width: width, height: host.frame.height))
            await settle()
        }

        func click(_ x: CGFloat, _ y: CGFloat) async throws {
            for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
                window.sendEvent(try #require(NSEvent.mouseEvent(with: type, location: NSPoint(x: x, y: host.bounds.height - y), modifierFlags: [],
                                                                 timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                                                                 context: nil, eventNumber: 0, clickCount: 1, pressure: type == .leftMouseDown ? 1 : 0)))
                // Held as a hand does.
                if type == .leftMouseDown { try await Task.sleep(for: .milliseconds(40)) }
            }
            await settle()
        }

        private func all<T: NSView>(_ type: T.Type, in view: NSView) -> [T] { ((view as? T).map { [$0] } ?? []) + view.subviews.flatMap { all(type, in: $0) } }

        /// The fields a user could type into, without the search of the settings.
        var fields: [NSTextField] {
            all(NSTextField.self, in: host).filter { field in
                field.isEditable && (field.placeholderString ?? field.placeholderAttributedString?.string) != FL("搜索设置")
            }
        }

        var switches: [NSSwitch] { all(NSSwitch.self, in: host) }

        /// The scrolling part with the most to scroll.
        var scroller: NSScrollView? {
            all(NSScrollView.self, in: host).filter { !($0.documentView is NSTextView) }.max { hidden($0) < hidden($1) }
        }

        private func hidden(_ scroll: NSScrollView) -> CGFloat { (scroll.documentView?.frame.height ?? 0) - scroll.contentView.bounds.height }

        func scroll(to y: CGFloat) async throws -> NSScrollView {
            let scroll = try #require(scroller)
            let space = hidden(scroll)
            try #require(space > y + 20, "nothing to scroll: \(space)")
            scroll.contentView.scroll(to: NSPoint(x: scroll.contentView.bounds.minX, y: y))
            scroll.reflectScrolledClipView(scroll.contentView)
            await settle()
            try #require(abs(scroll.contentView.bounds.minY - y) < 1)
            return scroll
        }

        func type(_ text: String, into field: NSTextField) async throws {
            window.makeKey()
            try #require(window.makeFirstResponder(field))
            let editor = try #require(window.firstResponder as? NSTextView)
            editor.insertText(text, replacementRange: NSRange(location: NSNotFound, length: 0))
            await settle()
            try #require(field.stringValue == text, "typed \(field.stringValue)")
        }

        func press(_ code: UInt16, _ characters: String) async throws {
            for type in [NSEvent.EventType.keyDown, .keyUp] {
                window.sendEvent(try #require(NSEvent.keyEvent(with: type, location: .zero, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                                                               windowNumber: window.windowNumber, context: nil, characters: characters,
                                                               charactersIgnoringModifiers: characters, isARepeat: false, keyCode: code)))
            }
            await settle()
        }

        /// The view that has the keyboard; for a field the field, not its editor.
        var focusedView: NSView? {
            let view = window.firstResponder as? NSView
            return (view as? NSTextView)?.delegate as? NSView ?? view
        }
        var focus: String { focusedView.map { "\(NSStringFromClass(Swift.type(of: $0))) \($0.convert($0.bounds, to: host))" } ?? "\(String(describing: window.firstResponder))" }

        /// What VoiceOver comes to, in its order.
        func spoken() async -> [String] {
            // SwiftUI builds its tree only for an app that somebody reads.
            let app = NSApplication.shared, read = NSAccessibility.Attribute(rawValue: "AXEnhancedUserInterface")
            app.accessibilitySetValue(true, forAttribute: read)
            defer { app.accessibilitySetValue(false, forAttribute: read) }
            await settle()
            var found: [String] = []
            // The nodes of SwiftUI answer these without the protocol.
            func ask(_ object: NSObject, _ name: String) -> Any? {
                object.responds(to: Selector((name))) ? object.perform(Selector((name)))?.takeUnretainedValue() : nil
            }
            func visit(_ object: NSObject, _ depth: Int) {
                guard depth < 40 else { return }
                let words = ["accessibilityLabel", "accessibilityTitle", "accessibilityPlaceholderValue", "accessibilityValue"]
                    .compactMap { ask(object, $0) as? String }.filter { !$0.isEmpty }
                if !words.isEmpty { found.append(words.joined(separator: " | ")) }
                // The plain children come in the order of drawing. The other objects throw when they are asked for the order of reading.
                let ordered = object === host || NSStringFromClass(Swift.type(of: object)).hasSuffix("SwiftUI.AccessibilityNode")
                let children = ask(object, ordered ? "accessibilityChildrenInNavigationOrder" : "accessibilityChildren")
                for child in children as? NSArray ?? [] { if let child = child as? NSObject { visit(child, depth + 1) } }
            }
            visit(host, 0)
            return found
        }

        /// The picture once two in a row, a settling apart, are the same.
        func standingPicture() async throws -> NSBitmapImageRep {
            var last = try picture()
            for _ in 0..<30 {
                await settle()
                let now = try picture()
                if now.tiffRepresentation == last.tiffRepresentation { return now }
                last = now
            }
            Issue.record("the picture never stands still")
            return last
        }

        func picture() throws -> NSBitmapImageRep {
            let rep = try #require(host.bitmapImageRepForCachingDisplay(in: host.bounds))
            host.cacheDisplay(in: host.bounds, to: rep)
            return rep
        }
    }

    /// The share of the points that differ, one point in every nine looked at.
    private func difference(_ a: NSBitmapImageRep, _ b: NSBitmapImageRep) -> Double {
        guard a.pixelsWide == b.pixelsWide, a.pixelsHigh == b.pixelsHigh else { return 1 }
        var changed = 0, looked = 0
        for y in stride(from: 0, to: a.pixelsHigh, by: 6) {
            for x in stride(from: 0, to: a.pixelsWide, by: 6) {
                guard let p = a.colorAt(x: x, y: y)?.usingColorSpace(.sRGB), let q = b.colorAt(x: x, y: y)?.usingColorSpace(.sRGB) else { continue }
                looked += 1
                if abs(p.redComponent - q.redComponent) + abs(p.greenComponent - q.greenComponent) + abs(p.blueComponent - q.blueComponent) > 0.15 { changed += 1 }
            }
        }
        return Double(changed) / Double(max(looked, 1))
    }

    private func withSession(_ label: String, prepare: (HomeLibraryRig, FlayerPreferencesStore) throws -> Void = { _, _ in },
                             _ body: @MainActor (FlayerSession) async throws -> Void) async throws {
        let rig = try HomeLibraryRig(label: label); defer { rig.finish() }
        let prefs = FlayerPreferencesStore(fileURL: rig.root.appendingPathComponent("prefs.json"))
        try prepare(rig, prefs)
        let defaults = FlayerInMemoryDefaults()
        let coordinator = PlaybackCoordinator(configuration: .init(softwareRendering: true, audioEnabled: false, persistHistory: false),
                                              playlist: PlaylistStore(fileURL: rig.root.appendingPathComponent("playlist.json"), defaults: defaults, persistHistory: false),
                                              library: rig.library, commandDefaults: defaults)
        let session = FlayerSession(controller: coordinator)
        session.home = FlayerHomeService(library: rig.library, preferences: prefs, online: nil, builder: HomeFixtures.builder, isPassive: true)
        prefs.attach(to: session)
        // What SwiftUI updates between two steps of a test runs outside the scope of the task.
        FlayerPreferencesStore.setProcessWideStore(prefs)
        defer { FlayerPreferencesStore.setProcessWideStore(nil) }
        let outcome: Result<Void, any Error>
        do {
            try await FlayerPreferencesStore.$scopedStore.withValue(prefs) {
                await session.home.model.refreshAndWait()
                try await body(session)
            }
            outcome = .success(())
        } catch { outcome = .failure(error) }
        FlayerSettingsWindowController.use(nil)
        await coordinator.shutdown()
        try outcome.get()
    }

    private struct NoService: VodPanSouTransporting {
        func exchange(_ request: URLRequest, limit: Int) async throws -> VodPanSouReply { throw VodPanSouError.network }
    }

    private func play(_ session: FlayerSession) {
        session.model.phase = .playing
        session.model.media = FlayerMediaInfo(title: "Sky Tale", engine: .mpv, renderer: "gpu")
    }

    // MARK: The page behind

    @Test func theHomePageKeepsItsScrollPosition() async throws {
        let names = ["Alpha", "Bravo", "Cedar", "Delta", "Ember", "Fable", "Grove", "Harbor", "Indigo", "Juniper", "Karma", "Lagoon", "Meadow", "Nectar",
                     "Opal", "Prairie", "Quartz", "Ripple", "Saffron", "Timber", "Umber", "Velvet", "Willow", "Yonder"]
        try await withSession("settings-behind-home", prepare: { rig, _ in
            for (index, name) in names.enumerated() { try rig.insert("Fixture \(name).mkv", daysAgo: Double(index) / 10, position: 600) }
        }) { session in
            for page in [HomePage.home, .recents] {
                session.ui.navigation.select(page)
                let stage = await Stage(HomeView(session: session), size: CGSize(width: 1180, height: 620)); defer { stage.close() }
                let scroll = try await stage.scroll(to: 180)
                // A film of 最近播放 without a picture gets its letter only when its tile has the answer, and the letter fades in.
                if page == .recents { try await awaitLetters(stage, scroll, session) }
                let before = try page == .recents ? await stage.standingPicture() : stage.picture()
                session.enterSettings(page: .pane(.playback))
                await stage.settle()
                #expect(session.settingsOnScreen && stage.scroller !== nil)
                #expect(try difference(before, stage.picture()) > 0.02, "the settings are seen, not the page")
                #expect(scroll.window === stage.window, "\(page) is still there")
                session.leaveSettings()
                await stage.settle()
                #expect(scroll.window === stage.window && abs(scroll.contentView.bounds.minY - 180) < 1, "\(page): \(scroll.contentView.bounds)")
                #expect(try difference(before, stage.picture()) < 0.004, "\(page) looks as it did")
            }
        }
    }

    /// Until every film whose picture is in sight in `scroll` has its answer.
    private func awaitLetters(_ stage: Stage, _ scroll: NSScrollView, _ session: FlayerSession) async throws {
        let prefix = "home.recents.row.", sight = scroll.convert(scroll.bounds, to: stage.host)
        func inSight() -> [String] {
            stage.frames.all.compactMap { id, frame in
                let picture = CGRect(x: frame.minX, y: frame.minY, width: frame.width, height: frame.width * 9 / 16).intersection(sight)
                return id.hasPrefix(prefix) && picture.height >= 2 ? String(id.dropFirst(prefix.count)) : nil
            }
        }
        var waiting = inSight()
        for _ in 0..<100 where waiting.isEmpty || !waiting.allSatisfy({ session.recentsArt.found(for: $0) != nil }) {
            try await Task.sleep(for: .milliseconds(50))
            await stage.settle()
            waiting = inSight()
        }
        try #require(!waiting.isEmpty, "no film is in sight")
        let without = waiting.filter { session.recentsArt.found(for: $0) == nil }
        try #require(without.isEmpty, "no answer for \(without.count) of \(waiting.count) films in sight")
    }

    /// The page that was behind the settings is on its way out when another page takes its place: it must not name its film any more.
    @Test func thePageChosenInTheSettingsHasItsOwnFilmOnTheGround() async throws {
        try await withSession("settings-behind-ground", prepare: { rig, prefs in
            for (index, name) in ["Alpha", "Bravo"].enumerated() { try rig.insert("Fixture \(name).mkv", daysAgo: Double(index) / 10, position: 600) }
            prefs.value.vodEnabled = true
            prefs.value.cinemaEnabled = true
        }) { session in
            var entry = CinemaEntry(id: "film", sourceID: "s", title: "Film", isFilm: true, category: .movie, stableURL: URL(fileURLWithPath: "/fixture/film.mkv"))
            entry.availability = CinemaAvailability.available
            let film = CinemaTitle(id: "film", title: "Film", year: 2014, category: .movie, entries: [entry], primaryEntryID: "film", watchProgress: nil)
            session.snapshotCinema = CinemaPageFixture(data: CinemaPageData.make(CinemaPageInput(
                hasLoadedOnce: true, sources: [CinemaSource(id: "s", kind: .localFolder, name: "A", path: "/a")], allTitles: [film], filteredTitles: [film],
                hero: [CinemaHeroItem(title: film)], shelves: [CinemaShelf(id: "movies", title: "Movies", titles: [film], kind: .movies)])))
            let model = session.home.model.model, ground = session.ui.stage
            let own = try #require(HomeView.current(model, selection: nil)?.key), other = try #require(model.allTitles.first { $0.key != own }?.key)
            let ways: [(String, String, () -> Void)] = [("the cinema", "film", { session.ui.navigation.select(.cinema) }),
                                                        ("a title page", other, { session.ui.navigation.openTitle(key: other) })]
            let stage = await Stage(HomeView(session: session).environment(\.roomStage, ground), size: CGSize(width: 1180, height: 760)); defer { stage.close() }
            for (name, shown, open) in ways {
                open()
                await stage.settle()
                try #require(ground.subject.id == shown, "\(name): \(ground.subject.id)")
                session.enterSettings(page: .pane(.playback))
                await stage.settle()
                session.leaveSettings()
                await stage.settle()
                #expect(ground.subject.id == shown, "\(name) is there again: \(ground.subject.id)")
                session.enterSettings()
                await stage.settle()
                // As the sidebar does it.
                withAnimation(FlayerMotion.adaptive(FlayerMotion.page, reduceMotion: true)) { session.ui.navigation.select(.home) }
                await stage.settle()
                #expect(session.ui.navigation.route == .home && ground.subject.id == own, "from \(name): \(ground.subject.id)")
            }
        }
    }

    /// The settings come and go as every page does. A view without a transition is out of the tree in the very pass that drops it.
    @Test func theSettingsFadeLikeEveryPage() async throws {
        try await withSession("settings-behind-fade") { session in
            let stage = await Stage(HomeView(session: session).environment(\.flayerAccessibility, FlayerAccessibilityOverride(reduceMotion: false)),
                                    size: CGSize(width: 1180, height: 620)); defer { stage.close() }
            session.enterSettings(page: .pane(.playback))
            await stage.settle()
            let control = try #require(stage.switches.first, "a page of the settings with a switch")
            var passes = 0
            session.ui.pagesObserver = { _ in passes += 1 }
            session.leaveSettings()
            for _ in 0..<200 where passes == 0 {
                await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in DispatchQueue.main.async { done.resume() } }
                stage.host.layoutSubtreeIfNeeded()
            }
            try #require(passes > 0, "the page was drawn without them")
            #expect(control.window === stage.window, "they are still sinking")
            session.ui.pagesObserver = nil
            for _ in 0..<10 where control.window != nil { await stage.settle() }
            #expect(control.window == nil, "and then gone")
        }
    }

    /// The page behind takes no click: a still that lies where the settings are empty is not chosen.
    @Test func thePageBehindTakesNoClicks() async throws {
        try await withSession("settings-behind-clicks", prepare: { rig, _ in
            for (index, name) in ["Alpha", "Bravo", "Cedar", "Delta", "Ember", "Fable"].enumerated() {
                try rig.insert("Fixture \(name).mkv", daysAgo: Double(index) / 10, position: 600)
            }
        }) { session in
            let stage = await Stage(HomeView(session: session), size: CGSize(width: 1180, height: 760)); defer { stage.close() }
            // The last still that begins left of the window's margin, near that margin: the rows of the settings end before it.
            let name = "home.strip.poster.", margin = RoomLayout.frame(windowSize: CGSize(width: 1180, height: 760)).margin
            let stills = stage.frames.all.filter { $0.key.hasPrefix(name) && $0.value.width > 0 }
            let place = try #require(stills.filter { $0.value.minX < 1180 - margin - 40 }.max { $0.value.minX < $1.value.minX }, "\(stage.frames.all)")
            let x = min(place.value.maxX, 1180 - margin) - 12
            try #require(x > 1060, "\(stills)")
            let key = String(place.key.dropFirst(name.count)), before = session.ui.homeSelection
            try #require(before?.key != key)
            session.enterSettings(page: .pane(.advanced))
            await stage.settle()
            try await stage.click(x, place.value.minY + 24)
            #expect(session.ui.navigation.route == .settings && session.ui.navigation.settingsOrigin == .home)
            #expect(session.ui.homeSelection == before)
            session.leaveSettings()
            await stage.settle()
            #expect(session.ui.navigation.route == .home)
            try await stage.click(x, place.value.minY + 24)
            #expect(session.ui.homeSelection?.key == key, "the same click does reach the page once the settings are left")
        }
    }

    /// The modifier alone, with nothing over the page that could take the click or hide the picture.
    @Test func aPageBehindTheSettingsIsNeitherClickedNorDrawn() async throws {
        let behind = FlayerLocal(false)
        var presses = 0
        struct Harness: View {
            @ObservedObject var behind: FlayerLocal<Bool>
            let press: () -> Void
            var body: some View {
                Button(action: press) { Color.red.contentShape(Rectangle()) }.buttonStyle(.plain).modifier(PageBehindSettings(isBehind: behind.value))
            }
        }
        let size = CGSize(width: 200, height: 120)
        let empty = await Stage(Color.clear, size: size); defer { empty.close() }
        let blank = try empty.picture()
        let stage = await Stage(Harness(behind: behind) { presses += 1 }, size: size); defer { stage.close() }
        for isBehind in [false, true, false] {
            behind.value = isBehind
            await stage.settle()
            presses = 0
            try await stage.click(100, 60)
            #expect(presses == (isBehind ? 0 : 1), "behind \(isBehind)")
            let drawn = try difference(blank, stage.picture())
            #expect(isBehind ? drawn == 0 : drawn > 0.9, "behind \(isBehind): \(drawn) of the picture is drawn")
        }
    }

    /// A popover hangs on the page, which is no longer taken down: without help it would stand over the settings.
    @Test(arguments: [true, false])
    func aPopoverOfThePageIsClosed(theWindowKnowsIt: Bool) async throws {
        try await withSession("settings-behind-popover") { session in
            struct Harness: View {
                let session: FlayerSession
                let cover: RoomCover?
                @ObservedObject var open: FlayerLocal<Bool>
                var body: some View {
                    VodFollowButton(model: VodFollowButtonModel(kind: .following, recordID: UUID(), titleName: "Fixture"), actions: VodDetailActions(),
                                    preferences: VodFollowPreferencesModel(current: .init(), showsChoices: true, showsUpgrade: true, sources: [], lineNames: []),
                                    preferencesOpen: $open.value)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        .modifier(PageBehindSettings(isBehind: session.ui.navigation.route == .settings))
                        .environment(\.roomCover, cover)
                }
            }
            let open = FlayerLocal(false)
            let stage = await Stage(Harness(session: session, cover: theWindowKnowsIt ? session.ui.roomCover : nil, open: open),
                                    size: CGSize(width: 600, height: 400)); defer { stage.close() }
            open.value = true
            for _ in 0..<10 where !FlayerWindowController.hasPopover(stage.window) { await stage.settle() }
            try #require(FlayerWindowController.hasPopover(stage.window), "the popover is open")
            session.enterSettings()
            for _ in 0..<10 where theWindowKnowsIt && FlayerWindowController.hasPopover(stage.window) { await stage.settle() }
            await stage.settle()
            #expect(FlayerWindowController.hasPopover(stage.window) == !theWindowKnowsIt)
            #expect(open.value == !theWindowKnowsIt)
            open.value = false
            for _ in 0..<10 where FlayerWindowController.hasPopover(stage.window) { await stage.settle() }
            #expect(!FlayerWindowController.hasPopover(stage.window))
        }
    }

    /// The popovers of the pages that can lie behind the settings.
    @Test func everyPopoverOfAPageIsKnownToTheWindow() throws {
        for name in ["Chrome/TitleDetailView.swift", "Features/Vod/VodFollowButton.swift", "Features/Vod/VodFollowListView.swift"] {
            let parts = try source(name).components(separatedBy: ".popover(isPresented:")
            #expect(parts.count > 1, "\(name)")
            for before in parts.dropLast() { #expect(before.suffix(120).contains(".roomPopover(isPresented:"), "\(name): a popover without it") }
        }
    }

    /// 加入剧集… is answered when the settings are already open: the page behind them becomes the series, and they stay.
    @Test func aFilmPutIntoASeriesBehindThemOpensTheSeriesThere() async throws {
        try await withSession("settings-behind-series", prepare: { rig, _ in
            try rig.insert("Fixture Alpha.mkv", daysAgo: 0, position: 600)
        }) { session in
            let film = try #require(session.home.model.model.allTitles.first)
            session.ui.navigation.select(.recents)
            session.ui.navigation.openTitle(key: film.key)
            session.enterSettings()
            HomeTitleActions(session: session).showSeries("series", insteadOf: film)
            #expect(session.ui.navigation.route == .settings && session.ui.navigation.routeBehindSettings == .title(key: "series", from: .recents))
            HomeTitleActions(session: session).showSeries("other", insteadOf: film)
            session.leaveSettings()
            #expect(session.ui.navigation.route == .title(key: "series", from: .recents), "only the film's own page is replaced")
        }
    }

    @Test func aTitlesPageKeepsTheChosenSeason() async throws {
        try await withSession("settings-behind-season", prepare: { rig, _ in
            for (index, name) in ["S01E01", "S01E02", "S01E03", "S02E01", "S02E02"].enumerated() {
                try rig.insert("Fixture Alpha \(name).mkv", daysAgo: Double(index) / 10, position: index == 0 ? 600 : 0)
            }
        }) { session in
            let title = try #require(session.home.model.model.allTitles.first)
            session.ui.navigation.select(.recents)
            session.ui.navigation.openTitle(key: title.key)
            let stage = await Stage(HomeView(session: session), size: CGSize(width: 1180, height: 1300)); defer { stage.close() }
            let heading = try #require(stage.frames.all["detail.episodes.heading"], "\(stage.frames.all.keys.sorted())")
            let first = try stage.picture()
            // The seasons are words in a line under the heading.
            let words = stage.frames.all.filter { $0.key.hasPrefix("roomWords.") && heading.insetBy(dx: -1, dy: -1).contains($0.value) }
                .map(\.value).sorted { $0.minX < $1.minX }
            try #require(words.count == 2, "\(words)")
            try await stage.click(words[1].midX, words[1].midY)
            let chosen = try stage.picture()
            try #require(difference(first, chosen) > 0.001, "the other season is shown")
            let scroll = try #require(stage.scroller)
            session.enterSettings(page: .pane(.audio))
            await stage.settle()
            #expect(scroll.window === stage.window)
            session.leaveSettings()
            await stage.settle()
            #expect(session.ui.navigation.route == .title(key: title.key, from: .recents))
            #expect(scroll.window === stage.window)
            #expect(try difference(chosen, stage.picture()) < 0.0005, "the chosen season is still shown")
        }
    }

    @Test func aVodTitleKeepsItsTabAndTheConditionsOfTheNetDiskSearch() async throws {
        try await withSession("settings-behind-vod", prepare: { _, prefs in
            prefs.value.vodEnabled = true
            try prefs.setVodFeature(.panSou, enabled: true)
            // Without an address the tab shows only the way to the settings, and no field for the conditions.
            try prefs.setVodPanSouEndpoint("http://127.0.0.1:9")
        }) { session in
            // Neither the keychain nor the network is asked.
            session.vodPanSou = VodPanSouConnection(preferences: { [weak session] in session?.attachedPreferences ?? .shared },
                                                    vault: PanSaveVault(), transport: NoService())
            let title = VodTitle(id: "m:fixture", titleKey: "fixture", title: "Fixture Alpha", year: 2024, offers: [])
            session.ui.navigation.select(.vod)
            await session.vod.openDetail(for: title, autoProbe: false).value
            let stage = await Stage(HomeView(session: session), size: CGSize(width: 1180, height: 900)); defer { stage.close() }
            // The page underneath has its search field in the window's top row; the tab of the lines has none.
            let pageFields = stage.fields
            @MainActor func tabField() -> NSTextField? { stage.fields.first { found in !pageFields.contains { $0 === found } } }
            let lines = try #require(stage.frames.all["vod.detail.lines"], "\(stage.frames.all.keys.sorted())")
            // The two tabs are words above the lines: the second one is the last that a press finds.
            for x in stride(from: CGFloat(200), through: 20, by: -20) where tabField() == nil {
                try await stage.click(lines.minX + x, lines.minY - FlayerSpace.lg - 14)
            }
            let field = try #require(tabField(), "the net-disk tab is chosen")
            try await stage.type("HD", into: field)

            session.enterSettings(page: .vod)
            await stage.settle()
            #expect(field.window === stage.window && !field.isEnabled, "still built, without the keyboard")
            #expect(stage.window.firstResponder !== field.currentEditor() || field.currentEditor() == nil, "what is typed does not go to the page behind")
            session.leaveSettings()
            await stage.settle()
            #expect(field.window === stage.window && field.isEnabled && field.stringValue == "HD")
            #expect(stage.fields.contains { $0 === field }, "the tab is still the chosen one")
        }
    }

    // MARK: The window's top row

    /// Every page and every kind of detail, alone and with the settings over it: what is drawn twice is said twice. The row does not move
    /// when the settings come and go.
    @Test func theWindowHasOneTopRowOnEveryPageAndWithTheSettingsOpen() async throws {
        let volume = URL(fileURLWithPath: "/volume-fixture")
        try await withSession("settings-one-row", prepare: { rig, prefs in
            try rig.insert("Fixture Alpha.mkv", daysAgo: 0, position: 600)
            prefs.value.vodEnabled = true
            prefs.value.cinemaEnabled = true
        }) { session in
            @MainActor func select(_ page: HomePage) { session.ui.navigation.select(page) }
            let film = try #require(session.home.model.model.allTitles.first)
            let title = VodTitle(id: "m:fixture", titleKey: "fixture", title: "Fixture Alpha", year: 2024, offers: [])
            let entry = CinemaEntry(id: "f1", sourceID: "src", title: "Fixture Alpha", year: 2021, episode: nil, isFilm: true, isAvailable: true, watchProgress: nil,
                                    stableURL: URL(fileURLWithPath: "/fixture.mkv"), duration: 7200, resumePosition: 0, videoHeight: 2160, hasHDR: true)
            let owned = CinemaTitle(id: "d0", title: "Fixture Alpha", year: 2021, category: .movie, genres: [], entries: [entry], primaryEntryID: "f1",
                                    overview: "", isPinned: false, tags: [], watchProgress: nil, addedAt: Date())
            let video = NetworkShareEntry(url: volume.appendingPathComponent("Fixture Alpha.mkv"), name: "Fixture Alpha.mkv", kind: .media, size: 1200, modified: nil)
            let places: [(String, Bool, () async -> Void)] = [
                ("home", false, { select(.home) }), ("recents", false, { select(.recents) }), ("live", false, { select(.live) }), ("vod", false, { select(.vod) }),
                ("cinema", false, { select(.cinema) }), ("drives", false, { select(.drives) }),
                ("a title", true, { select(.home); session.ui.navigation.openTitle(key: film.key) }),
                ("a title of 影视", true, { select(.vod); await session.vod.openDetail(for: title, autoProbe: false).value }),
                ("a title of the cinema", true, { session.vod.closeDetail(); session.cinema.openDetail(for: owned); select(.cinema) }),
                ("a video of a drive", true, {
                    session.cinema.closeDetail()
                    select(.drives)
                    session.driveBrowser.seedForSnapshot(selection: .volume(volume), path: [.init(title: "volume", target: .folder(volume))], files: [video])
                    session.driveBrowser.showDetail(video)
                })]
            let stage = await Stage(HomeView(session: session), size: CGSize(width: 1180, height: 760)); defer { stage.close() }
            @MainActor func rows() async -> Int { await stage.spoken().filter { $0.contains(FL("命令面板")) }.count }
            for (name, isDetail, go) in places {
                await go()
                await stage.settle()
                #expect(await rows() == 1, "\(name)")
                #expect(await stage.spoken().contains { $0.contains("返回") } == isDetail, "\(name): a way back is in the row of a detail, and there only")  // l10n-ignore
                let commands = try #require(stage.frames.all["home.top.commands"], "\(name)")
                session.enterSettings(page: .pane(.playback))
                await stage.settle()
                #expect(await rows() == 1, "\(name), under the settings")
                #expect(stage.frames.all["home.top.commands"] == commands, "\(name): the row stays where it is")
                #expect(stage.fields.filter(\.isEnabled).isEmpty, "\(name): the search of the settings is the only field to type into")
                session.leaveSettings()
                await stage.settle()
                #expect(await rows() == 1, "\(name), after the settings")
                #expect(stage.frames.all["home.top.commands"] == commands, "\(name)")
            }
        }
    }

    // MARK: The settings themselves

    @Test func aNarrowerWindowAndBackChangesNothingInTheRows() async throws {
        try await withSession("settings-widths") { session in
            let state = FlayerSettingsState(session: session)
            state.selection = .pane(.input)
            let stage = await Stage(FlayerSettingsRoot(state: state), size: CGSize(width: 900, height: 620)); defer { stage.close() }
            let field = try #require(stage.fields.first)
            try await stage.type("a", into: field)
            let scroll = try await stage.scroll(to: 40)
            let scrolled = 40 + scroll.contentInsets.top
            #expect(field.convert(field.bounds, to: stage.host).minX > 200, "beside the column")
            for width in [CGFloat(640), 900] {
                await stage.resize(width)
                let lead = scroll.convert(scroll.bounds, to: stage.host).minX
                #expect(width == 640 ? lead < 100 : lead > 200, "\(width): the rows begin at \(lead)")
                // The pop-up takes its place above the first row, so the way from the start of the rows is what must not change.
                #expect(scroll.window === stage.window && abs(scroll.contentView.bounds.minY + scroll.contentInsets.top - scrolled) < 1,
                        "\(width): \(scroll.contentView.bounds), inset \(scroll.contentInsets.top)")
                #expect(stage.fields.first?.stringValue == "a", "\(width)")
            }
            #expect(stage.frames.all["settings.popup"] != nil, "the pop-up was there at 640")
        }
    }

    /// The search first, then the categories, then the rows, on the page and over a film: for VoiceOver.
    @Test(arguments: [false, true])
    func theyAreReadFromTheSearchToTheCategoriesToTheRows(overFilm: Bool) async throws {
        try await withSession("settings-order") { session in
            if overFilm { play(session) }
            session.enterSettings(page: .pane(.input))
            let size = CGSize(width: 1180, height: 760)
            let stage = overFilm ? await Stage(OverlayHostView(session: session), size: size) : await Stage(HomeView(session: session), size: size)
            defer { stage.close() }
            let spoken = await stage.spoken()
            func place(_ words: String) -> Int? { spoken.firstIndex { $0.contains(words) } }
            let search = try #require(place(FL("搜索设置")), "\(spoken)")
            let category = try #require(place(FL("解码与内核")), "\(spoken)")
            let row = try #require(place(FL("使用经典默认键位（Ctrl → ⌘，Alt → ⌥）")), "\(spoken)")
            #expect(search < category && category < row, "search \(search), categories \(category), rows \(row)")
        }
    }

    /// The same for the Tab key.
    @Test(arguments: [false, true])
    func theTabKeyGoesFromTheSearchToTheCategoriesToTheRows(overFilm: Bool) async throws {
        try await withSession("settings-tab") { session in
            if overFilm { play(session) }
            session.enterSettings(page: .pane(.input))
            let state = FlayerSettingsWindowController.state(for: session)
            let size = CGSize(width: 1180, height: 760)
            let stage = overFilm ? await Stage(OverlayHostView(session: session), size: size) : await Stage(HomeView(session: session), size: size)
            defer { stage.close() }
            state.searchFocus += 1
            await stage.settle()
            let editor = try #require(stage.window.firstResponder as? NSTextView, "the search has the cursor: \(stage.focus)")
            try await stage.press(48, "\t")
            #expect(stage.window.firstResponder !== editor)
            // Off screen a Tab key pressed on any focusable view of SwiftUI goes nowhere, on a bare one between two fields too. So this asks
            // for the view that Tab goes to.
            let rows = try #require(stage.scroller)
            let list = try #require(stage.focusedView), next = try #require(list.nextValidKeyView, "after \(stage.focus) nothing")
            #expect(next.isDescendant(of: rows), "after \(stage.focus) the rows: \(next.convert(next.bounds, to: stage.host))")
            // The arrows choose a category: that is how one sees that the list has the keyboard.
            if !(stage.window.firstResponder is NSControl) { try await stage.press(125, "\u{F701}") }
            #expect(state.selection == .pane(.appearance), "after the search the categories: \(stage.focus)")
        }
    }

    @Test func theEndOfTheFilmChangesNothingInTheLayer() async throws {
        try await withSession("settings-film-ends") { session in
            session.ui.navigation.select(.recents)
            play(session)
            session.enterSettings(page: .pane(.input))
            let stage = await Stage(OverlayHostView(session: session), size: CGSize(width: 1180, height: 620)); defer { stage.close() }
            let field = try #require(stage.fields.first)
            try await stage.type("a", into: field)
            let scroll = try await stage.scroll(to: 40)
            session.model.media = nil
            session.model.phase = .idle
            await stage.settle()
            #expect(session.ui.overlay == .settings && session.ui.navigation.route == .recents)
            #expect(field.window === stage.window && field.stringValue == "a" && scroll.window === stage.window && abs(scroll.contentView.bounds.minY - 40) < 1)
            session.leaveSettings()
            await stage.settle()
            #expect(session.ui.overlay == .none && field.window == nil)
        }
    }

    @Test func thePaletteLiesOverThemAndTheyAreNotBuiltAgain() async throws {
        try await withSession("settings-palette") { session in
            play(session)
            session.enterSettings(page: .pane(.input))
            let stage = await Stage(OverlayHostView(session: session), size: CGSize(width: 1180, height: 620)); defer { stage.close() }
            let field = try #require(stage.fields.first)
            try await stage.type("a", into: field)
            session.ui.overlay = .palette
            await stage.settle()
            #expect(field.window === stage.window && !field.isEnabled, "under the palette they take nothing")
            session.ui.overlay = .none
            await stage.settle()
            #expect(session.ui.overlay == .settings && field.window === stage.window && field.isEnabled && field.stringValue == "a")
        }
    }

    // MARK: Over a film

    @Test func theLayerOverAFilmKeepsEveryClick() async throws {
        try await withSession("settings-clicks") { session in
            play(session)
            var reached = 0
            for width in [CGFloat(1180), 640] {
                let film = ZStack {
                    // A button, as the events of a test do not set off a tap gesture; which view a press meets is decided the same way.
                    Button { reached += 1 } label: { Color.gray.contentShape(Rectangle()) }.buttonStyle(.plain)
                    OverlayHostView(session: session)
                }
                let stage = await Stage(film, size: CGSize(width: width, height: 620)); defer { stage.close() }
                // Without the layer the same places do reach the film.
                reached = 0
                try await stage.click(6, 300)
                try await stage.click(width - 6, 300)
                try #require(reached == 2, "\(width): the film takes a click")
                reached = 0
                session.enterSettings(page: .pane(.audio))
                await stage.settle()
                // The edges all round, where nothing of the rows lies, and beside, under and between the rows.
                let sides = stride(from: CGFloat(100), through: 600, by: 100).flatMap { [(CGFloat(6), $0), (width - 6, $0)] }
                for (x, y) in sides + [(width - 40, 38), (width / 2, 4), (width / 2, 610)] {
                    try await stage.click(x, y)
                    #expect(reached == 0 && session.ui.overlay == .settings, "\(width): \(x), \(y)")
                }
                let back = try #require(stage.frames.all["settings.back"])
                #expect(back.minX >= FlayerMetrics.trafficLightClearance - 0.5, "\(back) lies under the window's buttons")
                session.leaveSettings()
            }
            session.enterSettings(page: .pane(.audio))
            session.ui.isFullscreen = true
            let stage = await Stage(OverlayHostView(session: session), size: CGSize(width: 1180, height: 620)); defer { stage.close() }
            try await stage.click(try #require(stage.frames.all["settings.back"]).midX, try #require(stage.frames.all["settings.back"]).midY)
            #expect(session.ui.overlay == .none, "the button itself takes its click")
        }
    }

    @Test func withReducedTransparencyNothingOfTheFilmShowsThrough() async throws {
        try await withSession("settings-opaque") { session in
            play(session)
            session.enterSettings(page: .pane(.audio))
            @MainActor func picture(_ film: Color, reduced: Bool = true) async throws -> NSBitmapImageRep {
                let stage = await Stage(ZStack { film; OverlayHostView(session: session) }, size: CGSize(width: 1180, height: 620), reduceTransparency: reduced)
                defer { stage.close() }
                return try stage.picture()
            }
            let red = try await picture(.red), green = try await picture(.green)
            #expect(difference(red, green) == 0, "the ground is opaque")
            let redThrough = try await picture(.red, reduced: false), greenThrough = try await picture(.green, reduced: false)
            #expect(difference(redThrough, greenThrough) > 0.05, "the pictures do tell the two films apart")
        }
    }

    /// A list that was open before them keeps its search and its place under them, unseen and out of reach.
    @Test(arguments: [FlayerOverlay.none, .settings, .palette])
    func theInspectorWaitsUnseenUnderThem(overlay: FlayerOverlay) async throws {
        try await withSession("settings-inspector") { session in
            play(session)
            session.ui.inspectorTab = .playlist
            session.ui.inspectorVisible = true
            if overlay != .none { session.enterSettings(page: .pane(.audio)) }
            if overlay == .palette { session.ui.overlay = .palette }
            try #require(session.ui.overlay == overlay)
            let stage = await Stage(PlayerChromeView(session: session), size: CGSize(width: 1180, height: 760)); defer { stage.close() }
            #expect(stage.frames.all["player.inspector"] != nil, "\(overlay)")
            #expect(session.listIsOpen && session.listShown == (overlay == .none) && !session.controlsShown == (overlay != .none), "\(overlay)")
        }
    }

    // MARK: The drawer

    @Test func theDrawerTellsTheWindowThatItIsOpen() async {
        let cover = RoomCover(), open = FlayerLocal(true)
        struct Harness: View {
            @ObservedObject var open: FlayerLocal<Bool>
            var body: some View { ZStack { if open.value { RoomDrawer(width: 216, close: { open.value = false }) { Color.clear } } } }
        }
        let stage = await Stage(Harness(open: open).environment(\.roomCover, cover), size: CGSize(width: 700, height: 400)); defer { stage.close() }
        #expect(cover.isDrawerOpen)
        cover.closeDrawer()
        #expect(!cover.isDrawerOpen && !open.value, "closed at once")
        await stage.settle()
        open.value = true
        await stage.settle()
        #expect(cover.isDrawerOpen)
        open.value = false
        await stage.settle()
        #expect(!cover.isDrawerOpen, "a drawer closed by a click is not open any more")
    }

    // MARK: Text sizes

    private static let scales = FlayerTextSize.allCases.map(\.scale)

    /// The widest readings of the sliders in the settings stand on one line, whole, at every text size.
    @Test func theValueBesideASliderNeverWraps() async throws {
        for scale in Self.scales {
            for (range, format) in [(-12.0...12.0, { FlayerL10n.decimal("%+.1f dB", $0) }), (100.0...2000.0, { "\(Int($0)) nit" })] as [(ClosedRange<Double>, (Double) -> String)] {
                let frames = Frames()
                let form = Form { SettingsSlider(title: "A", value: .constant(range.upperBound), range: range, step: 0.5, format: format) }
                    .settingsPageForm(width: 600)
                    .environment(\.flayerTextScale, scale)
                    .coordinateSpace(name: "flayerLayoutProbe").environment(\.flayerLayoutProbe) { frames.all[$0] = $1 }
                let host = NSHostingView(rootView: form.frame(width: 600, height: 200))
                host.frame = NSRect(x: 0, y: 0, width: 600, height: 200)
                for _ in 0..<4 { host.layoutSubtreeIfNeeded(); RunLoop.main.run(until: Date().addingTimeInterval(0.02)) }
                let frame = try #require(frames.all["settings.slider.value"])
                let one = NSHostingView(rootView: Text(format(range.upperBound)).flayerFont(.roomMeta).monospacedDigit().fixedSize().environment(\.flayerTextScale, scale)).fittingSize
                #expect(frame.height <= one.height + 1, "\(scale) \(format(range.upperBound)): \(frame) against one line \(one)")
                #expect(frame.width >= one.width - 1 && frame.maxX <= 600.5, "\(scale) \(format(range.upperBound)): \(frame) against \(one)")
            }
        }
    }

    /// At every text size and in every language: no word of a category is broken, no name needs more than three lines (two at the normal
    /// size), the row is as high as its name, and the rows of the form keep their least width beside the column or lie under the pop-up.
    @Test(arguments: FlayerL10n.Language.allCases)
    func theCategoriesFitAtEveryTextSize(_ language: FlayerL10n.Language) {
        FlayerL10n.$override.withValue(language) {
            for scale in Self.scales {
                let width = FlayerSettingsSidebarMetrics.width(textScale: scale), text = width - RoomMetrics.beamLead * 2
                let font = FlayerFit.nsFont(.roomCategory, scale: scale)
                for page in FlayerSettingsPage.all {
                    let id = "\(language.rawValue) \(scale) \(page.title)"
                    for word in page.title.split(whereSeparator: \.isWhitespace) {
                        #expect(FlayerFit.textWidth(String(word), font: font) <= text + 0.5, "\(id): \(word) is broken")
                    }
                    let lines = FlayerFit.lineCount(page.title, font: font, width: text)
                    #expect(lines <= (scale > 1 ? 3 : 2), "\(id): \(lines) lines")
                    let row = NSHostingView(rootView: SettingsSidebarRow(title: page.title) {}.environment(\.flayerTextScale, scale).frame(width: width)).fittingSize
                    #expect(row.height >= CGFloat(lines) * floor(font.ascender - font.descender), "\(id): \(row) for \(lines) lines")
                }
                #expect(SettingsPaneTestWidths.narrowestPage(textScale: scale) >= RoomFormMetrics.minimumWidth, "\(language.rawValue) \(scale)")
            }
        }
    }

    // MARK: Rows

    private final class Box: ObservableObject { @Published var on = false }

    /// A click on the switch turns it; a click on the row's words does nothing. The same clicks on a row that is a button do count.
    @Test func theSwitchTakesTheClickAndTheRowDoesNot() async throws {
        let box = Box()
        var pressed = 0
        let form = Form {
            Toggle(isOn: Binding(get: { box.on }, set: { box.on = $0 })) { Text("A"); Text("B").settingsCaption() }
            Button { pressed += 1 } label: { Text("Row").frame(maxWidth: .infinity, minHeight: 40, alignment: .leading).contentShape(Rectangle()) }
                .buttonStyle(.plain).flayerLayoutProbe("row")
        }.formStyle(RoomFormStyle(width: 400, top: 0, fadeEnd: 0))
        let stage = await Stage(form, size: CGSize(width: 400, height: 260)); defer { stage.close() }
        let control = try #require(stage.switches.first, "the system's switch")
        let frame = control.convert(control.bounds, to: stage.host)
        #expect(frame.maxX > 380, "the switch ends at the right edge: \(frame)")
        let hit = try #require(stage.host.hitTest(control.convert(NSPoint(x: control.bounds.midX, y: control.bounds.midY), to: stage.host.superview)))
        #expect(hit === control || hit.isDescendant(of: control), "nothing lies over the switch: \(hit)")
        control.performClick(nil)
        await stage.settle()
        #expect(box.on)
        let row = try #require(stage.frames.all["row"])
        // On the title, on the line under it and on the empty part of the row; then the same places of the button's row.
        for (x, y) in [(CGFloat(6), CGFloat(-6)), (6, 8), (200, 0)] {
            try await stage.click(x, frame.midY + y)
            #expect(box.on && pressed == 0, "a click at \(x), \(y) leaves the switch alone")
            try await stage.click(x, row.midY + y)
            #expect(pressed == 1 && box.on, "the same click presses a row that is a button")
            pressed = 0
        }
    }

    // MARK: Sheets

    /// A sheet that a row opens looks as if it had been opened directly, whatever heading or row it hangs on.
    @Test(arguments: [CGFloat(1), 1.5])
    func aSheetInheritsNothingOfTheRoom(textScale: CGFloat) async throws {
        struct Read: View {
            @Environment(\.flayerFamily) private var family
            @Environment(\.roomForm) private var roomForm
            @Environment(\.font) private var font
            @Environment(\.multilineTextAlignment) private var alignment
            @Environment(\.colorScheme) private var scheme
            let into: (FlayerFamily, Bool, Font?, TextAlignment, ColorScheme) -> Void
            var body: some View {
                into(family, roomForm, font, alignment, scheme)
                return Text("Sheet")
            }
        }
        var got: (FlayerFamily, Bool, Font?, TextAlignment, ColorScheme)?
        func heading<V: View>(_ sheet: V) -> some View {
            sheet.environment(\.roomForm, true).flayerFont(size: RoomFormMetrics.headingSize, weight: .semibold)
                .foregroundStyle(FlayerPalette.textTertiary).multilineTextAlignment(.trailing).flayerFamilyRoot(.room)
                .environment(\.flayerTextScale, textScale)
        }
        _ = NSHostingView(rootView: heading(Read { got = ($0, $1, $2, $3, $4) }.roomFormSheet())).fittingSize
        let read = try #require(got)
        let dark = NSApplication.shared.effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        #expect(read.0 == .surface && !read.1 && read.2 == FlayerTextStyle.inherited(scale: textScale) && read.3 == .leading && read.4 == (dark ? .dark : .light), "\(read)")

        func picture<V: View>(_ view: V) throws -> NSBitmapImageRep {
            let host = NSHostingView(rootView: view.frame(width: 200, height: 60).background(dark ? Color.black : .white))
            host.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
            host.frame = NSRect(x: 0, y: 0, width: 200, height: 60)
            host.layoutSubtreeIfNeeded()
            let rep = try #require(host.bitmapImageRepForCachingDisplay(in: host.bounds))
            host.cacheDisplay(in: host.bounds, to: rep)
            return rep
        }
        let words = VStack { Text("Sheet"); Text("Second").foregroundStyle(.secondary); Text("Third").font(.caption) }
        func opened<V: View>(_ sheet: V) -> some View {   // from the main window, whose root has the type of the text size
            sheet.flayerFamilyRoot(.surface).environment(\.colorScheme, dark ? .dark : .light)
                .font(FlayerTextStyle.inherited(scale: textScale)).environment(\.flayerTextScale, textScale)
        }
        let direct = try picture(opened(words))
        #expect(try difference(direct, picture(heading(words.roomFormSheet()))) == 0, "drawn as if opened directly")
        #expect(try difference(direct, picture(heading(words))) > 0, "without it the heading would show")

        // The three sheets themselves, fields, switches and buttons included.
        try await withSession("settings-sheets", prepare: { _, prefs in prefs.value.vodEnabled = true }) { session in
            let sheets: [(String, AnyView)] = [
                ("sources", AnyView(VodSourceSubpageSheet(session: session, page: .importConfig, fixture: VodSourceManagerFixture(sources: [])))),
                ("rules", AnyView(VodHLSRulesSheet(session: session, fixture: VodSettingsSample.rules.panelFixture(), close: {}))),
                ("offline", AnyView(OfflineEpisodesSheetBody(model: OfflineEpisodesSheetModel(fixture: OfflineEpisodesSheetFixture.full()), close: {}))),
            ]
            for (name, sheet) in sheets {
                var pictures: [NSBitmapImageRep] = [], lines: [CGRect?] = []
                for view in [AnyView(opened(sheet)), AnyView(heading(sheet.roomFormSheet())), AnyView(Color.clear)] {
                    let stage = await Stage(view.background(dark ? Color.black : .white), size: CGSize(width: 760, height: 640), textScale: textScale)
                    stage.window.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
                    await stage.settle()
                    // As it stands in the end: the hairline over a footer comes and goes with a fade once the form knows its own height, and
                    // on a busy machine that ends later than `settle`.
                    var last = try stage.picture()
                    for _ in 0..<10 {
                        await stage.settle()
                        let next = try stage.picture(), stands = difference(last, next) == 0
                        last = next
                        if stands { break }
                    }
                    pictures.append(last)
                    lines.append(stage.frames.all["vod.source.footer.hairline"])
                    stage.close()
                }
                #expect(difference(pictures[0], pictures[2]) > 0.01, "\(name): something is drawn")
                #expect(difference(pictures[0], pictures[1]) == 0, "\(name): as if opened from the main window, the hairlines \(lines)")
            }
        }
    }

    private func source(_ name: String) throws -> String {
        let sources = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Sources/Flayer/Flayer")
        return try String(contentsOf: sources.appendingPathComponent(name), encoding: .utf8)
    }

    /// The three sheets of the settings go through it.
    @Test func everySheetOfTheSettingsPageLeavesTheRoom() throws {
        var sheets = 0
        for name in ["Settings/VodFeatureSettingsSections.swift", "Features/Vod/VodSourceManagerView.swift"] {
            let parts = try source(name).components(separatedBy: ".sheet(").dropFirst()
            for part in parts {
                sheets += 1
                #expect(part.prefix(900).contains(".roomFormSheet()"), "\(name): a sheet without it")
            }
        }
        #expect(sheets == 3)
    }
}
