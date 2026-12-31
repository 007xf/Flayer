import AppKit
import SwiftUI
import Testing
@testable import Flayer

/// What the start of a film does to the pages in the window: nothing, until the camera has taken them away or has come back. The pages are
/// the real ones in a host of their own, the camera has a clock in the test's hand, and what the player reports is written by the test.
@Suite("The pages while a film starts", .serialized)
@MainActor struct RoomPagesHeldTests {
    @MainActor private final class Stage {
        let session: FlayerSession
        let rig: HomeLibraryRig
        let pages: NSWindow, host: NSHostingView<AnyView>
        /// The window the camera moves; it is never shown.
        let moved = NSWindow(contentRect: NSRect(x: 100, y: 120, width: 1180, height: 760), styleMask: [.titled, .resizable, .fullSizeContentView], backing: .buffered, defer: true)
        private(set) var camera: RoomCamera!
        private(set) var evaluations: [String] = []
        var frames: [String: CGRect] = [:]
        var ui: FlayerUIState { session.ui }
        var store: FlayerHomeModelStore { session.home.model }

        init(session: FlayerSession, rig: HomeLibraryRig, reducesMotion: Bool) async {
            _ = NSApplication.shared
            self.session = session; self.rig = rig
            // Every page but the first one of the process.
            _ = FlayerLaunchState.takeDecision(hasMedia: true)
            let size = CGSize(width: 1180, height: 760)
            host = NSHostingView(rootView: AnyView(EmptyView()))
            host.sizingOptions = []; host.safeAreaRegions = []
            host.frame = CGRect(origin: .zero, size: size)
            pages = NSWindow(contentRect: host.frame, styleMask: [.borderless], backing: .buffered, defer: false)
            pages.isReleasedWhenClosed = false
            pages.contentView = host
            pages.setFrameOrigin(NSPoint(x: -20_000, y: -20_000))
            pages.orderBack(nil)
            moved.isReleasedWhenClosed = false
            let view = RoomStageView(stage: session.ui.stage)
            moved.contentView?.addSubview(view)
            camera = RoomCamera(window: moved, view: view, ui: session.ui, around: .init(
                hasMedia: { session.hasMedia }, isSeen: { true }, isFree: { true }, firstFrame: { true }, reducesMotion: { false },
                pause: { if session.hasMedia { session.model.phase = .paused } }, close: { session.model.media = nil; session.model.phase = .idle },
                contentX: { _ in 216 }, frozen: { nil }, holdsWindow: { _ in }, changed: {}))
            // The way goes on when the test says so and not by the time the library takes.
            camera.clock = { 0 }
            session.roomCamera = camera
            host.rootView = AnyView(RoomPagesView(session: session, isHosted: true)
                .environment(\.flayerLayoutProbe) { [weak self] in self?.frames[$0] = $1 }
                .frame(width: size.width, height: size.height, alignment: .topLeading)
                .coordinateSpace(name: "flayerLayoutProbe")
                .environment(\.flayerTextScale, 1)
                .environment(\.flayerSnapshot, FlayerSnapshotContext(standInGlass: true, launchProgress: 1))
                .environment(\.flayerAccessibility, FlayerAccessibilityOverride(reduceMotion: reducesMotion))
                .flayerHostedRoot())
        }

        func close() { session.ui.pagesObserver = nil; pages.contentView = nil; pages.close(); moved.close() }

        func settle(_ passes: Int = 8) async {
            for _ in 0..<passes {
                host.layoutSubtreeIfNeeded()
                await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in DispatchQueue.main.async { done.resume() } }
                _ = RunLoop.main.run(mode: .default, before: .distantPast)
            }
            host.layoutSubtreeIfNeeded()
        }

        /// Longer than the pause after which the store reads the library, and until its reading is over.
        func settleLibrary(builds: Int) async -> Bool {
            for _ in 0..<400 {
                if store.builds >= builds { await settle(); return true }
                try? await Task.sleep(for: .milliseconds(10))
                await settle(1)
            }
            return false
        }

        /// Counts the evaluations from here on.
        func watch() {
            evaluations = []
            session.ui.pagesObserver = { [weak self] name in if let self { self.evaluations.append(name + " after " + self.step) } }
        }
        /// What was done last, for the messages.
        private var step = "nothing"
        var evaluatedHome: Bool { evaluations.contains { $0.hasPrefix("home") } }

        func run(_ seconds: Double) async {
            step = "the way"
            for frame in 0..<Int((seconds * 60).rounded()) { camera.step(1.0 / 60); if frame % 10 == 0 { await settle(1) } }
            await settle()
        }

        /// The camera is told of the film, then the player opens it.
        func order(_ url: URL) async {
            step = "the order"
            camera.enter(session.roomCue(for: url))
            await settle(2)
            step = "opening"
            session.model.phase = .opening(.probingMedia)
            await settle()
        }

        func info(_ url: URL, fps: Double = 24) -> FlayerMediaInfo {
            FlayerMediaInfo(title: "Sky Tale", sourceURL: url, width: 1920, height: 1080, framesPerSecond: fps, engine: .mpv, renderer: "gpu")
        }

        func plays(_ url: URL) async {
            step = "the media"
            session.model.media = info(url)
            session.model.phase = .playing
            camera.mediaChanged(aspect: 16.0 / 9, keepsWindow: false, file: url)
            await settle()
        }

        /// What the window does a moment after the film has it.
        func takePagesDown() async { step = "the end of the pages"; ui.pagesMounted = false; await settle() }

        var current: String? { HomeView.current(store.model, selection: ui.homeSelection)?.key }
        func key(of url: URL) -> String? { store.model.allTitles.first { $0.items.contains { $0.url == url } || $0.resumeItem.url == url }?.key }
    }

    /// A library of three films, two of them unfinished, and a live room.
    private func withPages(reducesMotion: Bool = true, _ run: (Stage, [URL]) async throws -> Void) async throws {
        let rig = try HomeLibraryRig(label: "pages-held"); defer { rig.finish() }
        let files = [try rig.insert("Night Shift (2015).mkv", daysAgo: 1, position: 1500).url, try rig.insert("Harbor Lights (2021).mkv", daysAgo: 2, position: 900).url,
                     try rig.insert("Copper Hills (2014).mkv", daysAgo: 3, watched: true).url]
        try #require(rig.library.database).run("""
            INSERT INTO media (path, title, kind, container, file_size, date_added, last_played, play_count, duration, resume_position)
            VALUES ('https://live.bilibili.com/1001', 'A room', 'url', '', 0, 1, 1, 1, 0, 0)
            """, [])
        rig.library.refreshRecent()
        let prefs = FlayerPreferencesStore(fileURL: rig.root.appendingPathComponent("prefs.json")), defaults = FlayerInMemoryDefaults()
        let playlist = PlaylistStore(fileURL: rig.root.appendingPathComponent("playlist.json"), defaults: defaults, persistHistory: false)
        let session = FlayerSession(controller: PlaybackCoordinator(configuration: .init(softwareRendering: true, audioEnabled: false, persistHistory: false),
                                                                    playlist: playlist, library: rig.library, commandDefaults: defaults))
        session.home = FlayerHomeService(library: rig.library, preferences: prefs, online: nil, builder: HomeFixtures.builder, isPassive: true)
        session.attachedPreferences = prefs
        await session.home.model.refreshAndWait()
        #expect(HomeView.liveRooms(from: rig.library.recentItems, detector: session.liveDetector).count == 1)
        try await FlayerPreferencesStore.$scopedStore.withValue(prefs) {
            let stage = await Stage(session: session, rig: rig, reducesMotion: reducesMotion)
            defer { stage.close() }
            for _ in 0..<400 where stage.frames["home.hero.play"] == nil { try await Task.sleep(for: .milliseconds(10)); await stage.settle(1) }
            #expect(stage.frames["home.hero.play"] != nil)
            // The page asks for the library once more when it appears.
            try await Task.sleep(for: .milliseconds(400))
            await stage.settle()
            stage.watch()
            try await run(stage, files)
        }
        await session.controller.shutdown()
    }

    /// A new film from the order to play until the player has the window: its state, its tracks, its rate that never stands still, the
    /// history. Then the pages are gone, and only then they are told: the page that leaves the tree is not built once more for it, whether
    /// things glide in it or not.
    @Test(arguments: [true, false]) func aFilmThatStartsDoesNotEvaluateThePages(reducesMotion: Bool) async throws {
        try await withPages(reducesMotion: reducesMotion) { stage, files in
            let session = stage.session, before = stage.store.model, builds = stage.store.builds
            let new = try stage.rig.insert("Paper Moons (2012).mkv", daysAgo: 0, position: 60).url
            await stage.order(new)
            session.model.phase = .loading
            await stage.settle()
            await stage.plays(new)
            session.model.tracks = [FlayerTrack(id: .init(kind: .audio, raw: "1"), title: "", codec: "aac")]
            for fps in [23.97, 24.02, 23.99] { session.model.media = stage.info(new, fps: fps); await stage.settle(2) }
            stage.rig.library.refreshRecent()
            #expect(await stage.settleLibrary(builds: builds + 1), "the history was read again on the way")
            #expect(stage.ui.roomMove == .entering && stage.store.model == before)
            await stage.run(2.5)
            #expect(stage.ui.roomMove == nil && session.hasMedia)
            #expect(stage.evaluations.isEmpty, "\(stage.evaluations)")
            #expect(stage.store.model == before, "nothing changes on pages that are still there")
            await stage.takePagesDown()
            #expect(!stage.evaluatedHome, "\(stage.evaluations)")
            #expect(stage.store.model.hero?.items.first?.url == new && stage.current == stage.key(of: new) && stage.key(of: new) != nil)
        }
    }

    @Test func whatThePlayerReportsAgainAndAgainLeavesThePageAlone() async throws {
        try await withPages { stage, files in
            // The first film is the current one already, so that nothing at all is new to the page.
            stage.ui.homeSelection = HomeSelection.playing(files[0], in: stage.store.model)
            stage.session.model.media = stage.info(files[0]); stage.session.model.phase = .playing
            await stage.settle()
            stage.watch()
            for fps in [23.97, 24.02, 23.99] { stage.session.model.media = stage.info(files[0], fps: fps); await stage.settle(2) }
            stage.session.model.phase = .paused; await stage.settle(2)
            stage.session.model.phase = .playing; await stage.settle(2)
            #expect(stage.evaluations.isEmpty, "\(stage.evaluations)")
        }
    }

    /// Wanted again when they have just been taken down, or long after.
    @Test(arguments: [1, 12]) func thePagesThatComeBackAreBuilt(updates: Int) async throws {
        try await withPages(reducesMotion: false) { stage, files in
            await stage.order(files[0]); await stage.plays(files[0])
            await stage.run(2.5)
            stage.ui.pagesMounted = false
            await stage.settle(updates)
            stage.frames = [:]
            stage.ui.pagesMounted = true
            await stage.settle()
            #expect(stage.evaluatedHome && stage.frames["home.hero.play"] != nil && stage.frames["home.top.field"] != nil, "\(stage.frames.keys.sorted())")
        }
    }

    @Test func aHistoryThatDrawsTheSameLinesLeavesThePageAlone() async throws {
        try await withPages { stage, _ in
            let builds = stage.store.builds, items = stage.rig.library.recentItems
            try #require(stage.rig.library.database).run("UPDATE media SET play_count = 7 WHERE kind = 'url'", [])
            stage.rig.library.refreshRecent()
            #expect(stage.rig.library.recentItems != items)
            #expect(await stage.settleLibrary(builds: builds + 1))
            #expect(stage.evaluations.isEmpty, "\(stage.evaluations)")
            try #require(stage.rig.library.database).run("UPDATE media SET title = 'Another name' WHERE kind = 'url'", [])
            stage.rig.library.refreshRecent()
            await stage.settle()
            #expect(stage.evaluatedHome, "a line that reads otherwise is drawn")
        }
    }

    @Test func theLinesOfTheLiveRoomsAreComparedWithTheirPlatform() {
        var item = LibraryItem(url: URL(string: "https://live.example.com/1")!)
        item.id = 4; item.title = "A room"
        let one = FlayerLivePlatformInfo(id: "a", displayName: "A", brandColorHex: 1), two = FlayerLivePlatformInfo(id: "a", displayName: "A", brandColorHex: 2)
        var renamed = item, played = item
        renamed.title = "B room"; played.playCount = 9; played.lastPlayed = Date()
        #expect(HomeView.looksSame([(item, one)], [(played, one)]))
        #expect(!HomeView.looksSame([(item, one)], [(item, two)]) && !HomeView.looksSame([(item, one)], [(renamed, one)]) && !HomeView.looksSame([(item, one)], []))
    }

    /// A film of the row, started from a menu: it is the current one when the pages come back, and not before they are gone.
    @Test func theFilmThatPlaysIsTheCurrentOneOnceThePagesAreGone() async throws {
        try await withPages { stage, files in
            let old = stage.current
            #expect(old == stage.key(of: files[0]))
            await stage.order(files[1]); await stage.plays(files[1])
            await stage.run(2.5)
            #expect(stage.current == old && stage.evaluations.isEmpty, "\(stage.evaluations)")
            await stage.takePagesDown()
            #expect(stage.current == stage.key(of: files[1]))
            // At rest in the film another one follows: nobody sees the pages, they are told at once.
            await stage.plays(files[0])
            #expect(stage.current == stage.key(of: files[0]))
        }
    }

    /// A film the library has no position of yet is the current one only when one is kept. The ground is its own before the pages are back,
    /// so that the way back does not begin over the film before it.
    @Test func theGroundIsThatOfTheFilmThatPlaysBeforeThePagesAreBack() async throws {
        try await withPages(reducesMotion: false) { stage, files in
            let old = try #require(stage.key(of: files[0])), ground = stage.ui.stage, builds = stage.store.builds
            #expect(ground.subject.id == old)
            let new = try stage.rig.insert("Paper Moons (2012).mkv", daysAgo: 0).url
            await stage.order(new); await stage.plays(new)
            stage.rig.library.refreshRecent()
            #expect(await stage.settleLibrary(builds: builds + 1))
            await stage.run(2.5)
            #expect(ground.subject.id == old, "nothing changes while the pages are there")
            await stage.takePagesDown()
            let key = try #require(stage.key(of: new))
            #expect(stage.current == old && ground.subject.id == old, "it has only been opened")
            stage.rig.library.saveResumePosition(url: new, seconds: 60)
            #expect(await wait(until: { ground.subject.id == key }))
            #expect(!stage.ui.pagesMounted && stage.current == key && !stage.evaluatedHome, "\(stage.evaluations)")
            // Nothing is read again for the positions that follow.
            let read = stage.store.builds
            stage.rig.library.saveResumePosition(url: new, seconds: 90)
            await stage.settle(20)
            #expect(stage.store.builds == read)
            stage.ui.pagesMounted = true
            await stage.settle()
            #expect(ground.subject.id == key && stage.session.watchedFilm == nil)
        }
    }

    @Test func twoFilmsInOneWayInLeaveTheSecond() async throws {
        try await withPages { stage, files in
            await stage.order(files[0]); await stage.plays(files[0])
            await stage.order(files[1]); await stage.plays(files[1])
            await stage.run(2.5)
            await stage.takePagesDown()
            #expect(stage.current == stage.key(of: files[1]))
        }
    }

    /// Turned round half way: the pages come back as they were, and get what is new when the window rests.
    @Test func aCameraThatTurnsRoundLosesNothing() async throws {
        try await withPages { stage, files in
            let before = stage.store.model, builds = stage.store.builds
            let new = try stage.rig.insert("Paper Moons (2012).mkv", daysAgo: 0, position: 60).url
            await stage.order(new); await stage.plays(new)
            await stage.run(0.2)
            stage.rig.library.refreshRecent()
            #expect(await stage.settleLibrary(builds: builds + 1))
            #expect(stage.camera.leave(still: nil) && stage.ui.roomMove == .leaving)
            await stage.run(0.1)
            #expect(stage.ui.roomMove == .leaving && stage.store.model == before && stage.evaluations.isEmpty, "\(stage.evaluations)")
            await stage.run(2.5)
            #expect(stage.ui.roomMove == nil && !stage.session.hasMedia && stage.ui.pagesMounted)
            #expect(stage.store.model.hero?.items.first?.url == new && stage.current == stage.key(of: new) && stage.key(of: new) != nil)
            #expect(!stage.session.pagesAreHeld)
        }
    }

    /// The film was chosen on the page while the camera was still on its way back.
    @Test func aChoiceMadeOnTheWayBackStays() async throws {
        try await withPages { stage, files in
            await stage.order(files[1]); await stage.plays(files[1])
            await stage.run(0.2)
            _ = stage.camera.leave(still: nil)
            let chosen = HomeSelection(key: try #require(stage.key(of: files[0])), newest: stage.key(of: files[0]))
            stage.ui.homeSelection = chosen
            stage.session.model.phase = .playing; await stage.settle()
            stage.session.model.phase = .paused; await stage.settle()
            await stage.run(2.5)
            #expect(!stage.session.hasMedia && stage.ui.homeSelection == chosen)
        }
    }

    @Test func anOpenThatFailsLeavesTheChoiceAndGivesThePagesBack() async throws {
        try await withPages { stage, files in
            let chosen = HomeSelection(key: try #require(stage.key(of: files[1])), newest: stage.key(of: files[0])), builds = stage.store.builds
            stage.ui.homeSelection = chosen
            await stage.settle()
            await stage.order(files[0])
            stage.session.model.phase = .failed(FlayerError(category: .unsupportedFormat, message: "x"))
            stage.camera.openEnded()
            let new = try stage.rig.insert("Paper Moons (2012).mkv", daysAgo: 0, position: 60).url
            stage.rig.library.refreshRecent()
            #expect(await stage.settleLibrary(builds: builds + 1))
            #expect(stage.key(of: new) == nil)
            #expect(stage.ui.homeSelection == chosen, "what never played takes no choice back")
            await stage.run(2.5)
            #expect(stage.ui.roomMove == nil && !stage.session.pagesAreHeld && stage.key(of: new) != nil && stage.ui.homeSelection == chosen)
        }
    }

    /// The page says what a drop does while nothing plays. Over a film the player says it, also while the pages are still in the tree.
    @Test func thePageSaysNothingAboutADropWhileAFilmPlays() async throws {
        try await withPages { stage, files in
            stage.ui.dropTargeted = true
            await stage.settle()
            #expect(stage.frames["home.drop.line"] != nil && stage.evaluations.isEmpty, "\(stage.evaluations)")
            stage.ui.dropTargeted = false
            try await Task.sleep(for: .milliseconds(300))
            await stage.settle()
            await stage.order(files[0]); await stage.plays(files[0])
            stage.frames = [:]
            stage.ui.dropTargeted = true
            await stage.settle()
            #expect(stage.frames["home.drop.line"] == nil && stage.evaluations.isEmpty, "\(stage.evaluations)")
            await stage.run(2.5)
            #expect(stage.ui.pagesMounted && stage.frames["home.drop.line"] == nil && stage.evaluations.isEmpty, "\(stage.evaluations)")
        }
    }

    // MARK: The store and the navigation

    @Test func aStoreThatIsHeldPublishesOnReleaseAndItsCallersWaitForThat() async throws {
        let rig = try HomeLibraryRig(label: "store-held"); defer { rig.finish() }
        try rig.insert("Harbor Lights (2021).mkv", daysAgo: 2, position: 900)
        let store = FlayerHomeModelStore(library: rig.library, builder: HomeFixtures.builder)
        defer { store.reader.close() }
        store.hold()
        var isBack = false
        let caller = Task { await store.refreshAndWait(); isBack = true }
        #expect(await wait(until: { store.builds == 1 }))
        for _ in 0..<50 { await Task.yield() }
        #expect(!isBack && !store.hasLoaded && store.model == .empty, "an empty library is not what it knows")
        try rig.insert("Paper Moons (2012).mkv", daysAgo: 0, position: 60)
        store.refresh()
        #expect(await wait(until: { store.builds == 2 }))
        store.release()
        await caller.value
        #expect(isBack && store.hasLoaded && store.model.allTitles.count == 2, "the latest one")
        await store.refreshAndWait()
        #expect(store.builds == 3, "and it goes on as before")
    }

    @Test func aBuildThatFindsNothingNewTellsNobody() async throws {
        let rig = try HomeLibraryRig(label: "store-same"); defer { rig.finish() }
        try rig.insert("Harbor Lights (2021).mkv", daysAgo: 2, position: 900)
        let store = FlayerHomeModelStore(library: rig.library, builder: HomeFixtures.builder)
        defer { store.reader.close() }
        await store.refreshAndWait()
        var told = 0
        let watching = store.objectWillChange.sink { told += 1 }
        await store.refreshAndWait()
        #expect(told == 0 && store.builds == 2)
        watching.cancel()
    }

    @Test func aNavigationThatStaysAsItIsTellsNobody() {
        final class Count { var value = 0 }
        let ui = FlayerUIState(options: FlayerUIOptions()), count = Count(), url = URL(fileURLWithPath: "/fixture/a.mkv")
        ui.navigation.openTitle(key: "film")
        ui.navigation.playbackStartedFromDetail(key: "film", urls: [url])
        withObservationTracking { _ = ui.navigation } onChange: { MainActor.assumeIsolated { count.value += 1 } }
        ui.updateNavigation { $0.mediaChanged(url: url, hasMedia: true) }
        ui.updateNavigation { $0.widenOrigin(key: "film", urls: [url]) }
        #expect(count.value == 0)
        ui.updateNavigation { $0.mediaChanged(url: nil, hasMedia: false) }
        #expect(count.value == 1 && ui.navigation.origin == nil)
    }
}
