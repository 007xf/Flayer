import AppKit
import SwiftUI
import Testing
@testable import Flayer

/// While the camera moves back from a film, the pages are used already and the film is closed only on arrival. The real window controller
/// with its own camera; its window is on the screen, all but transparent.
@Suite("The pages on the way back from a film", .serialized, .timeLimit(.minutes(2)))
@MainActor struct WayBackPagesTests {
    /// Remembered frames in memory, with the system's rule: while a name is followed, whatever frame the window gets is stored.
    @MainActor private final class Frames {
        private(set) var stored: [NSRect] = []
        private(set) var following = ""
        private var ear: NSObjectProtocol?
        var frames: FlayerWindowFrames {
            .init(save: { window, _ in self.stored.append(window.frame) }, recall: { _, _ in }, follow: { window, name in self.following = name; self.look(at: window) })
        }
        private func look(at window: NSWindow) { if !following.isEmpty { stored.append(window.frame) } }
        func listen(to window: NSWindow) {
            let center = NotificationCenter.default
            ear = center.addObserver(forName: NSWindow.didMoveNotification, object: window, queue: nil) { [unowned self, unowned window] _ in
                MainActor.assumeIsolated { self.look(at: window) }
            }
        }
        func forget() { stored = [] }
        func close() { ear.map(NotificationCenter.default.removeObserver); ear = nil }
    }

    /// The camera's time. Stopped, the camera stands at a point of its way for as long as a test needs, on a busy machine as well.
    @MainActor private final class Clock {
        private var stopped: Double?
        var now: Double { stopped ?? CACurrentMediaTime() }
        func stop() { stopped = now }
        func goOn() { stopped = nil }
        func advance(_ seconds: Double) { stopped = now + seconds }
    }

    @MainActor private struct Stage {
        let clock = Clock()
        let controller: FlayerWindowController, player: PlaybackCoordinator, folder: URL, window: FlayerWindow
        var session: FlayerSession { controller.session }
        var ui: FlayerUIState { controller.session.ui }

        func settle() async { for _ in 0..<50 { await Task.yield() } }

        /// The limit only ends a test that has failed.
        func until(_ seconds: Double = 15, _ look: @MainActor () -> Bool) async -> Bool {
            let end = ProcessInfo.processInfo.systemUptime + seconds
            while !look() {
                guard ProcessInfo.processInfo.systemUptime < end else { return false }
                try? await Task.sleep(for: .milliseconds(5))
            }
            return true
        }

        /// A film that rests in the window.
        func play(_ size: CGSize = CGSize(width: 1600, height: 900)) async throws {
            session.model.phase = .playing
            session.model.media = FlayerMediaInfo(title: "Sky Tale", sourceURL: folder.appendingPathComponent("before.mkv"), engine: .mpv, renderer: "gpu")
            player.firstFrame.setDisplaySize(size)
            await settle()
            let camera = try #require(controller.camera)
            try #require(await until { camera.isRunning == false && ui.roomMove == nil && camera.filmSizeOnTheWay == nil && camera.holdsWindow })
        }

        /// Sets out, and lets the pages hear that the film stands still now. The camera stays on its way until `goOn`.
        func leaveAndStay() async throws {
            let clock = clock
            try #require(controller.camera).clock = { clock.now }
            clock.stop()
            try await leave()
        }
        func goOn() { clock.goOn() }

        /// Takes the stopped camera on in small steps until something is to be seen.
        func advance(until look: @MainActor () -> Bool) async throws -> Bool {
            let camera = try #require(controller.camera)
            return await until {
                if look() { return true }
                clock.advance(1.0 / 240)
                camera.mediaChanged(aspect: nil, keepsWindow: nil)
                return look()
            }
        }

        /// Sets out, and lets the pages hear that the film stands still now.
        func leave() async throws {
            session.leavePlayback()
            try #require(ui.roomMove == .leaving && session.hasMedia)
            session.model.phase = .paused
            await settle()
            try #require(ui.roomMove == .leaving && session.hasMedia, "still on the way")
        }

        /// The views of the pages ask the application's own settings, where the cinema is off, and would leave its page. Without them the
        /// route is only what the session and the window make of it.
        func emptyPages() throws {
            let pages = try #require((window.contentView as? FlayerCanvasView)?.layers.pages as? FlayerChromeHostingView)
            pages.rootView = AnyView(EmptyView())
        }

        func arrived() async -> Bool { await until { ui.roomMove == nil && !session.hasMedia } }

        /// What the window's own monitor does with a press or a key; true when it keeps it.
        func press(count: Int) throws -> Bool {
            let event = try #require(NSEvent.mouseEvent(with: .leftMouseDown, location: .zero, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                                                        windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: count, pressure: 1))
            return controller.handleMonitored(event, in: window) == nil
        }
        func key(_ code: UInt16, _ characters: String, _ flags: NSEvent.ModifierFlags) throws -> Bool {
            let event = try #require(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: flags, timestamp: 0, windowNumber: window.windowNumber, context: nil,
                                                      characters: characters, charactersIgnoringModifiers: characters, isARepeat: false, keyCode: code))
            return controller.handleMonitored(event, in: window) == nil
        }

        /// The file the player was last ordered to open.
        var ordered: String? {
            guard case .url(let url)? = player.lastOpenRequest?.source else { return nil }
            return url.lastPathComponent
        }
    }

    private func withStage(_ memory: Frames? = nil, _ run: @MainActor (Stage) async throws -> Void) async throws {
        _ = NSApplication.shared
        let memory = memory ?? Frames(), folder = try ArtworkTestSupport.scratchFolder("way-back")
        defer { try? FileManager.default.removeItem(at: folder) }
        let preferences = FlayerPreferencesStore(fileURL: folder.appendingPathComponent("preferences.json"), mediaServerTokens: MemoryMediaServerTokenStore())
        preferences.value.vodEnabled = true
        preferences.value.cinemaEnabled = true
        preferences.value.cinema.onlineEnrichment = false
        try await FlayerPreferencesStore.$scopedStore.withValue(preferences) {
            let player = PlaybackCoordinator(configuration: .init(defaultEngine: .mpv, softwareRendering: false, audioEnabled: false, hardwareDecoding: false, persistHistory: false),
                                             playlist: PlaylistStore(fileURL: folder.appendingPathComponent("playlist.json"), persistHistory: false),
                                             library: MediaLibrary(databaseURL: folder.appendingPathComponent("library.sqlite"), drives: RemoteDriveRegistry()))
            let session = FlayerSession(controller: player)
            session.attachedPreferences = preferences
            session.customBinding = { _ in nil }
            let controller = FlayerWindowController(session: session, frames: memory.frames)
            let window = try #require(controller.window as? FlayerWindow), screen = try #require(NSScreen.main).visibleFrame
            window.alphaValue = 0.02; window.ignoresMouseEvents = true
            controller.isSeen = { true }
            memory.listen(to: window)
            window.orderFrontRegardless()
            // In this order: the system moves a window that comes to the screen.
            window.setFrame(NSRect(x: screen.minX + 60, y: screen.minY + 40, width: 1000, height: 700), display: false)
            @MainActor func end() async { memory.close(); window.orderOut(nil); await player.shutdown(); player.library.close() }
            do { try await run(Stage(controller: controller, player: player, folder: folder, window: window)) } catch { await end(); throw error }
            await end()
        }
    }

    private func title(_ url: URL) -> HomeTitle {
        let item = HomeItem(id: 1, url: url, title: "k", season: nil, episode: nil, duration: 5400, resumePosition: 0, watched: false, lastPlayed: Date(timeIntervalSince1970: 0))
        return HomeTitle(key: "k", memberKeys: ["k"], displayTitle: "k", kind: .film, guess: .film, year: 2021, items: [item], resumeItem: item,
                         lastPlayed: Date(timeIntervalSince1970: 0), progress: 0, isFinished: false, isUnfinished: true, remainingSeconds: nil,
                         caption: .year(2021), canReveal: true)
    }

    private func picture(_ name: String, in folder: URL) throws -> URL {
        let url = folder.appendingPathComponent(name)
        try ArtworkTestSupport.png(width: 64, height: 48).write(to: url)
        return url
    }

    // MARK: Double clicks

    /// The whole of it with a real file: the title plays, the camera turns round, the film before it is not closed once more, and the way
    /// back from the new one ends on the title's page.
    @Test func aDoubleClickOnTheWallPlaysThatTitle() async throws {
        try await withStage { stage in
            let file = try picture("k.png", in: stage.folder), session = stage.session, ui = stage.ui
            try await stage.play()
            session.leavePlayback()
            ui.navigation.openStandaloneTitle(title(file))
            ui.navigation.openTitleByClick(title(file))
            let before = stage.player.generation
            // The pause of the film that is being left is told while the second click is still to come.
            session.model.phase = .paused
            await stage.settle()
            try #require(ui.roomMove == .leaving && session.hasMedia)
            #expect(ui.navigation.armedDoubleClick?.key == "k" && ui.navigation.route == .title(key: "k", from: .home))
            #expect(try stage.press(count: 2), "the second click is not for the page")
            #expect(ui.roomMove == .entering, "the camera turns round")
            #expect(await stage.until { session.model.media?.sourceURL == file && ui.roomMove == nil })
            await stage.settle()
            #expect(stage.ordered == "k.png" && session.hasMedia)
            #expect(stage.player.generation == before &+ 1, "one open and no close")
            #expect(ui.navigation.route == .title(key: "k", from: .home) && ui.navigation.origin?.key == "k", "\(ui.navigation.route)")
            #expect(try !stage.press(count: 2), "a third click is the film's")

            session.leavePlayback()
            #expect(await stage.arrived())
            #expect(stage.player.generation == before &+ 2, "closed once")
            #expect(ui.navigation.route == .title(key: "k", from: .home))
        }
    }

    @Test func aDoubleClickInTheCinemaPlaysThatTitle() async throws {
        try await withStage { stage in
            let session = stage.session, file = try picture("Deep Sea.2024.mkv", in: stage.folder)
            _ = try await session.cinema.addLocalFile(file)
            let film = try #require(session.cinema.snapshot.allTitles.first)
            try stage.emptyPages()
            session.ui.navigation.select(.cinema)
            try await stage.play()
            try await stage.leave()
            session.cinemaPage.armedTitleID = film.id
            session.cinema.openDetail(for: film)
            #expect(try stage.press(count: 2))
            #expect(session.cinemaPage.armedTitleID == nil && !session.isCinemaDetailOpen)
            #expect(await stage.until { stage.ordered == file.lastPathComponent }, "\(stage.ordered ?? "nothing"), \(session.cinema.lastError ?? "")")
            session.cinema.stop()
        }
    }

    private func browser(_ stage: Stage, loadSubtitle: @escaping (URL) -> Void = { _ in }) -> NASBrowserState {
        let session = stage.session
        let state = NASBrowserState(environment: NASBrowserEnvironment(
            mounter: NetFSShareMounter(), playlist: stage.player.playlist, open: { [weak session] in session?.open($0) }, openItem: { _, _ in }, loadSubtitle: loadSubtitle,
            makeClient: { MediaServerClient(account: $0, tokens: MemoryMediaServerTokenStore(), deviceID: "test") },
            probe: { _ in throw CancellationError() }, dismiss: {}, mountedVolumes: { [] }, drives: { [] }), services: .fakes())
        state.openDetail = { [weak state] in state?.showDetail($0) }
        let now = Date()
        state.doubleClickClock = { now }
        return state
    }

    @Test func aDoubleClickInADrivePlaysThatFile() async throws {
        try await withStage { stage in
            let session = stage.session, folder = stage.folder, state = browser(stage)
            let files = try ["Deep Sea S01E01.mkv", "Deep Sea S01E02.mkv"].map { NetworkShareEntry(url: try picture($0, in: folder), name: $0, kind: .media, size: 100, modified: nil) }
            state.seedForSnapshot(selection: .volume(folder), path: [.init(title: "Vol", target: .folder(folder))], files: files)
            session.driveBrowser = state
            session.ui.navigation.select(.drives)
            try await stage.play()
            session.leavePlayback()
            #expect(try !stage.press(count: 1))
            state.click(files[1], command: false, shift: false, clickCount: 1, in: files, mediaIsOpen: session.filmIsHere, fromMouse: true)
            session.model.phase = .paused
            await stage.settle()
            try #require(session.ui.roomMove == .leaving)
            #expect(state.armedDoubleClick?.entry == files[1], "the pause of the film did not end the double click")
            #expect(try stage.press(count: 2))
            #expect(state.detail == nil && state.armedDoubleClick == nil)
            #expect(await stage.until { stage.ordered == "Deep Sea S01E02.mkv" }, "\(stage.ordered ?? "nothing")")
        }
    }

    // MARK: Entries

    @Test func theEntriesLeadToTheirPagesAndTheFilmIsClosedOnce() async throws {
        let entries: [(HomePage, HomeRoute, @MainActor (FlayerSession) -> Void)] = [
            (.home, .live, { HomeOpenAction.live.run(session: $0) }), (.home, .drives, { HomeOpenAction.nas.run(session: $0) }), (.home, .cinema, { $0.presentCinema() })]
        for (from, to, enter) in entries {
            try await withStage { stage in
                let session = stage.session
                session.driveBrowser = browser(stage)
                if to == .cinema { try stage.emptyPages() }
                session.ui.navigation.select(from)
                try await stage.play()
                try await stage.leave()
                let before = stage.player.generation
                enter(session)
                #expect(session.ui.overlay == .none && session.ui.navigation.route == to, "\(to): \(session.ui.overlay), \(session.ui.navigation.route)")
                #expect(session.ui.roomMove == .leaving && session.hasMedia && stage.player.generation == before, "\(to): the way goes on")
                #expect(await stage.arrived())
                await stage.settle()
                #expect(stage.player.generation == before &+ 1, "\(to): closed once, on arrival")
                #expect(session.ui.overlay == .none && session.ui.navigation.route == to, "\(to): the page stays")
            }
        }
    }

    @Test func aFollowNoticeUncoversTheHomePage() async throws {
        try await withStage { stage in
            try await stage.play()
            try await stage.leave()
            stage.ui.overlay = .palette
            stage.session.showFollowUpdatesFromNotification()
            #expect(stage.ui.overlay == .none && stage.ui.navigation.route == .home)
        }
    }

    // MARK: The cinema

    /// The page under a search is at rest: the search is drawn once with all it shows, and nothing draws the window again before a key is
    /// pressed. Only the real window shows this, where the page and what lies over it are two hosting views.
    @Test func theFieldOfASearchHasTheKeysAlthoughNothingIsDrawnAfterIt() async throws {
        try await withStage { stage in
            let window = stage.window, ui = stage.ui
            _ = await stage.until(1.5) { false }
            for overlay in [FlayerOverlay.palette, .mediaSearch, .quickSearch(.files)] {
                ui.overlay = overlay
                window.contentView?.needsLayout = true
                window.contentView?.layoutSubtreeIfNeeded()
                CATransaction.flush()
                #expect(await stage.until(2) { window.firstResponder is NSTextView }, "\(overlay): \(String(describing: window.firstResponder))")
                ui.overlay = .none
                _ = await stage.until(0.6) { false }
            }
        }
    }

    /// The keys do what the button 返回影院 does, after whatever lies over the wall.
    @Test func escapeLeavesAShelfThatStandsOpenAsAWall() async throws {
        try await withStage { stage in
            let session = stage.session, ui = stage.ui
            try stage.emptyPages()
            session.presentCinema()
            try #require(ui.navigation.route == .cinema)
            let cinema = session.cinema, page = session.cinemaPage
            @MainActor func open() { cinema.setShelfScope(.continueWatching); page.openedShelf = .scope(.continueWatching) }
            #expect(!session.isCinemaShelfOpen)
            _ = try stage.key(53, "\u{1b}", [])
            #expect(ui.navigation.route == .cinema, "nothing is open: the page stays")
            let keys: [(UInt16, String, NSEvent.ModifierFlags)] = [(53, "\u{1b}", []), (33, "[", .command)]
            for (code, characters, flags) in keys {
                open()
                try #require(session.isCinemaShelfOpen)
                #expect(try stage.key(code, characters, flags))
                #expect(!session.isCinemaShelfOpen && cinema.shelfScope == nil && page.openedShelf == nil && ui.navigation.route == .cinema, "\(code)")
            }
            open()
            ui.overlay = .palette
            #expect(try stage.key(53, "\u{1b}", []))
            #expect(ui.overlay == .none && session.isCinemaShelfOpen, "the overlay first")
            #expect(try stage.key(53, "\u{1b}", []))
            #expect(!session.isCinemaShelfOpen)
            cinema.stop()
        }
    }

    // MARK: 影视

    /// ⌘F is for the field of the page again, and ⌘[ for the detail and for a chart that stands open as a wall. A bare Esc does nothing until
    /// the page has arrived, as on every page: it may be the one that left the film, still held.
    @Test func theKeysOfVodAreThePages() async throws {
        try await withStage { stage in
            let session = stage.session, ui = stage.ui
            try stage.emptyPages()
            session.presentVod()
            try #require(ui.navigation.route == .vod)
            try await stage.play()
            let asked = ui.vodSearchFocus
            session.presentQuickSearch()
            #expect(ui.overlay == .quickSearch(.files) && ui.vodSearchFocus == asked, "over the film")
            ui.overlay = .none
            try await stage.leaveAndStay()
            session.presentQuickSearch()
            #expect(ui.overlay == .none && ui.vodSearchFocus == asked + 1)

            var walls = 0
            session.closeVodWall = { walls += 1 }
            #expect(try stage.key(53, "\u{1b}", []) && walls == 0)
            #expect(try stage.key(33, "[", .command) && walls == 1)
            session.vod.openDetail(for: VodTitle(id: "v", titleKey: "k", title: "k", offers: []), autoProbe: false)
            try #require(session.vod.selectedTitle != nil)
            #expect(try stage.key(33, "[", .command))
            #expect(session.vod.selectedTitle == nil && walls == 1 && session.model.rate == 1)
            stage.goOn()
        }
    }

    /// The search for a followed title ends when a film stands in front of the page. The one that is left does not.
    @Test func aFollowedTitleIsSearchedForWhileTheFilmIsLeft() async throws {
        try await withStage { stage in
            let session = stage.session
            try stage.emptyPages()
            let steps = VodFollowPlayback.Steps.live(session: session)
            steps.presentSearch()
            #expect(!steps.userMovedAway(""))
            try await stage.play()
            #expect(steps.userMovedAway(""), "over the film")
            try await stage.leaveAndStay()
            #expect(!steps.userMovedAway(""))
            stage.goOn()
            #expect(await stage.arrived())
            #expect(!steps.userMovedAway(""))
        }
    }

    /// A saved video plays after a save that was confirmed on the way back, but not after one that was confirmed over the film.
    @Test func aSavedVideoWaitsForNoFilmThatIsLeft() async throws {
        try await withStage { stage in
            let session = stage.session, hooks = VodPanSouSaveHooks.live(session)
            try await stage.play()
            let overTheFilm = hooks.playback.openingMark()
            #expect(hooks.hasMediaOpen() && overTheFilm())
            try await stage.leaveAndStay()
            let onTheWay = hooks.playback.openingMark()
            #expect(!hooks.hasMediaOpen() && !overTheFilm() && onTheWay())
            stage.goOn()
            #expect(await stage.arrived())
            #expect(!overTheFilm() && onTheWay())
        }
    }

    /// Whether subscriptions are on: the store asks again with every look at an item.
    @MainActor private final class Grant {
        var asked = 0, at = Int.max
        var then: () -> Void = {}
        func answer(_ epoch: UInt64?) -> UInt64? {
            asked += 1
            if asked == at { then() }
            return epoch
        }
    }

    /// A film is being left, and a creator's post with a sound file is there to be opened.
    private func withPost(_ run: @MainActor (Stage, Grant, @MainActor () async throws -> CreatorActivation) async throws -> Void) async throws {
        let wav = Data(SurroundFixtures.wav(channels: 1, rate: 16000, data: [UInt8](repeating: 0, count: 16000 * 2 * 30)))
        let feed = """
        <rss version="2.0"><channel><item><guid isPermaLink="false">id1</guid><title>Synthetic WAV</title>
        <enclosure url="/tone.wav" type="audio/wav"/></item></channel></rss>
        """
        let server = try LoopbackHTTPServer { request in
            switch request.path {
            case "/feed": .text(feed, type: "application/rss+xml")
            case "/tone.wav": .init(headers: ["Content-Type": "audio/wav"], body: wav)
            default: .notFound
            }
        }
        let origin = try await server.start()
        defer { server.stop() }
        try await withStage { stage in
            let session = stage.session, preferences = try #require(session.attachedPreferences)
            try preferences.setVodFeature(.creatorSubscriptions, enabled: true)
            let grant = Grant()
            let store = CreatorSubscriptionStore(backing: CreatorTestBacking(), enabled: { grant.answer(preferences.creatorGrant) })
            let id = try await store.subscribe(origin.appendingPathComponent("feed").absoluteString)
            _ = try await store.refresh(id)
            let post = try #require(try await store.items(for: id).first)
            try await stage.play()
            try await stage.leaveAndStay()
            try await run(stage, grant) { try await session.openSubscriptionItem(feed: id, item: post.id, using: store, browse: { _ in false }) }
        }
    }

    /// The player opens a creator's post directly. The camera knows of it all the same, so its arrival does not close it; and when it arrives
    /// while the post is still being looked at, that is no other film.
    @Test(arguments: [false, true]) func aCreatorsPostPlaysWhileTheFilmIsLeft(arrivesFirst: Bool) async throws {
        try await withPost { stage, grant, open in
            let session = stage.session, camera = try #require(stage.controller.camera), before = stage.player.generation
            if arrivesFirst {
                // The first look is the order itself.
                grant.at = grant.asked + 2
                grant.then = {
                    stage.clock.advance(5)
                    camera.mediaChanged(aspect: nil, keepsWindow: nil)
                    #expect(session.ui.roomMove == nil && !session.hasMedia && stage.player.generation == before &+ 1, "arrived, and the film is closed")
                }
            }
            let opened = try await open()
            #expect(opened == .playing)
            #expect(session.ui.roomMove == .entering, "the camera turns round")
            stage.goOn()
            #expect(await stage.until { session.ui.roomMove == nil })
            await stage.settle()
            #expect(session.hasMedia && session.model.media?.title == "Synthetic WAV")
            #expect(stage.player.generation == before &+ (arrivesFirst ? 2 : 1), "one open, and no close of it")
        }
    }

    /// With mpv's log on the post is refused before anything is opened. The film goes on being left, and the notice can be read.
    @Test func aCreatorsPostThatIsRefusedDoesNotTurnTheCameraRound() async throws {
        try await withPost { stage, _, open in
            let session = stage.session, before = stage.player.generation
            stage.player.diagnosticLogEnabled = { true }
            await #expect(throws: CreatorFeedError.privateDiagnostics) { try await open() }
            #expect(session.ui.roomMove == .leaving && session.hasMedia, "the way back goes on")
            stage.goOn()
            #expect(await stage.arrived())
            #expect(stage.player.generation == before &+ 1, "the film is closed, once")
        }
    }

    // MARK: A media server

    private static let item = MediaServerItemRef(id: "item01", title: "Movie 1")

    /// A server that answers with a plan at once and keeps its subtitle back until the gate is open: only then is the item played.
    private func slowServer(_ gate: FileGate) throws -> MockMediaServer {
        let mock = try MockMediaServer(kind: .jellyfin)
        mock.configure {
            $0.mediaSources = MockMediaServer.directSources(subtitles: [
                ["Type": "Subtitle", "Index": 2, "Codec": "subrip", "Language": "chi", "IsExternal": true, "DeliveryMethod": "External"]])
            $0.files["/Videos/item01/ms01/Subtitles/2/Stream.srt"] = Data("1\n00:00:00,000 --> 00:00:01,000\nHi\n".utf8)
            $0.fileGate = gate
        }
        return mock
    }

    enum Answer: CaseIterable { case onTheWay, afterArrival, afterAnotherFilm, afterAnotherFilmWasLeft }

    /// The film is closed on arrival, and that is nothing else that was opened. Another film is.
    @Test(arguments: Answer.allCases) func aServersItemPlaysWheneverItsAnswerComes(_ answer: Answer) async throws {
        let gate = FileGate(), mock = try slowServer(gate)
        defer { gate.open(); mock.server.stop() }
        let client = mock.client(base: try await mock.start()).0
        try await withStage { stage in
            let session = stage.session, other = try picture("k.png", in: stage.folder)
            try await stage.play()
            try await stage.leaveAndStay()
            let opening = session.openMediaServerItem(Self.item, client: client, reportProgress: false)
            #expect(await stage.until { !session.mediaServer.preparingFolders.isEmpty })
            try #require(session.ui.roomMove == .leaving && stage.ordered == nil)
            if answer == .afterAnotherFilm || answer == .afterAnotherFilmWasLeft {
                session.open(.init(source: .url(other)))
                stage.goOn()
                #expect(await stage.until { session.model.media?.sourceURL == other && session.ui.roomMove == nil })
            }
            if answer == .afterAnotherFilmWasLeft { session.leavePlayback() }
            if answer == .afterArrival || answer == .afterAnotherFilmWasLeft {
                stage.goOn()
                #expect(await stage.arrived())
            }
            gate.open()
            if answer == .onTheWay || answer == .afterArrival {
                #expect(await stage.until { stage.ordered == "stream.mp4" }, "\(answer): \(stage.ordered ?? "nothing")")
                opening.cancel()
            } else {
                await opening.value
                #expect(stage.ordered == "k.png", "\(answer): the other film stays")
            }
            stage.goOn()
        }
    }

    /// Going back takes back what was ordered from the panel over the film, whether its answer comes on the way or later.
    @Test(arguments: [true, false]) func goingBackWithdrawsWhatWasOrderedOverTheFilm(comesOnTheWay: Bool) async throws {
        let gate = FileGate(), mock = try slowServer(gate)
        defer { gate.open(); mock.server.stop() }
        let client = mock.client(base: try await mock.start()).0
        try await withStage { stage in
            let session = stage.session
            try await stage.play()
            let film = stage.ordered
            let opening = session.openMediaServerItem(Self.item, client: client, reportProgress: false)
            #expect(await stage.until { !session.mediaServer.preparingFolders.isEmpty })
            try await stage.leaveAndStay()
            try #require(session.ui.roomMove == .leaving)
            if !comesOnTheWay {
                stage.goOn()
                #expect(await stage.arrived())
            }
            gate.open()
            await opening.value
            #expect(stage.ordered == film && session.ui.roomMove == (comesOnTheWay ? .leaving : nil), "\(stage.ordered ?? "nothing")")
            #expect(session.mediaServer.active == nil && session.openFailure == nil)
            stage.goOn()
            #expect(await stage.arrived())
        }
    }

    /// Nor is the user told that such an item cannot be played.
    @Test func goingBackForgetsWhatCouldNotBePlayedOverTheFilm() async throws {
        let mock = try MockMediaServer(kind: .jellyfin)
        defer { mock.server.stop() }
        let signedOut = mock.client(base: try await mock.start(), token: nil).0
        try await withStage { stage in
            let session = stage.session
            try await stage.play()
            session.ui.osd = nil
            // It begins only when this test waits for something, and by then the film has been left.
            let opening = session.openMediaServerItem(Self.item, client: signedOut, reportProgress: false)
            try await stage.leaveAndStay()
            await opening.value
            #expect(session.ui.osd == nil && session.failedOnTheWay == nil)
            stage.goOn()
            #expect(await stage.arrived())
            await stage.settle()
            #expect(session.openFailure == nil && session.currentError == nil)
        }
    }

    /// The card has no place while there is a film: it comes when that is closed, and 重试 is for the item. So also when the film that is
    /// left turns out on the way to be one that cannot be opened: the player is closed on arrival all the same.
    @Test(arguments: [false, true]) func whatAServerCouldNotPlayIsToldOnArrival(theFilmFailsToo: Bool) async throws {
        let mock = try MockMediaServer(kind: .jellyfin)
        defer { mock.server.stop() }
        let signedOut = mock.client(base: try await mock.start(), token: nil).0
        try await withStage { stage in
            let session = stage.session
            try await stage.play()
            try await stage.leaveAndStay()
            session.ui.osd = nil
            if theFilmFailsToo {
                session.model.media = nil
                session.model.phase = .failed(FlayerError(category: .fileNotFound, message: "gone"))
            }
            await session.openMediaServerItem(Self.item, client: signedOut, reportProgress: false).value
            try #require(session.ui.roomMove == .leaving && session.hasMedia == !theFilmFailsToo)
            #expect(session.openFailure == nil && session.ui.osd == nil)
            stage.goOn()
            #expect(await stage.arrived())
            await stage.settle()
            let failure = try #require(session.openFailure, "the card")
            #expect(session.mediaServer.last?.failure == failure)
            session.retryLastOpen()
            #expect(session.openFailure == nil && session.mediaServer.last?.item.id == "item01")
            await session.mediaServer.pending?.value
            #expect(session.openFailure == failure, "tried again")
        }
    }

    enum Later: CaseIterable { case anotherFilm, anotherItem }

    /// What was chosen after it counts.
    @Test(arguments: Later.allCases) func whatAServerCouldNotPlayIsForgottenFor(_ later: Later) async throws {
        let gate = FileGate(), mock = try slowServer(gate)
        defer { gate.open(); mock.server.stop() }
        let base = try await mock.start(), signedOut = mock.client(base: base, token: nil).0, client = mock.client(base: base).0
        try await withStage { stage in
            let session = stage.session, other = try picture("k.png", in: stage.folder)
            try await stage.play()
            try await stage.leaveAndStay()
            await session.openMediaServerItem(Self.item, client: signedOut, reportProgress: false).value
            switch later {
            case .anotherFilm:
                session.open(.init(source: .url(other)))
                stage.goOn()
                #expect(await stage.until { session.model.media?.sourceURL == other && session.ui.roomMove == nil })
                #expect(session.openFailure == nil && session.currentError == nil)
                session.leavePlayback()
            case .anotherItem:
                session.openMediaServerItem(Self.item, client: client, reportProgress: false)
                stage.goOn()
            }
            #expect(await stage.arrived())
            await stage.settle()
            #expect(session.openFailure == nil, "\(later)")
            session.mediaServer.pending?.cancel()
        }
    }

    @Test func anErrorOfTheFilmThatIsLeftIsNotTold() async throws {
        try await withStage { stage in
            try await stage.play()
            try await stage.leaveAndStay()
            stage.session.report(FlayerError(category: .network, message: "x"))
            stage.goOn()
            #expect(await stage.arrived())
            await stage.settle()
            #expect(stage.session.openFailure == nil)
        }
    }

    // MARK: The film's own controls

    @Test func theWheelAndAPinchAreNotForTheFilmThatIsLeft() async throws {
        try await withStage { stage in
            let session = stage.session
            let pages = try #require((stage.window.contentView as? FlayerCanvasView)?.layers.pages as? FlayerChromeHostingView)
            let wheel = try #require(CGEvent(scrollWheelEvent2Source: nil, units: .line, wheelCount: 1, wheel1: -3, wheel2: 0, wheel3: 0).flatMap(NSEvent.init(cgEvent:)))
            @MainActor func pinch() { pages.magnifyHandler?(0, .began); pages.magnifyHandler?(0.5, .changed); pages.magnifyHandler?(0.5, .ended) }
            try #require(stage.player.commandRuntime?.mediaService?.preferences.controlsSystemVolume != true, "the test never touches the volume of the Mac")
            try await stage.play()
            session.model.capabilities.supportsVideoFilters = true
            let volume = session.model.volume
            #expect(pages.scrollHandler?(wheel) == true && session.model.volume < volume, "over a film the wheel is the volume")
            pinch()
            #expect(session.ui.video.zoom == 1.5, "over a film a pinch is its size")
            try await stage.leaveAndStay()
            session.model.capabilities.supportsVideoFilters = true
            let left = session.model.volume
            #expect(pages.scrollHandler?(wheel) == false && session.model.volume == left, "on the way back the wheel is for the pages")
            pinch()
            #expect(session.ui.video.zoom == 1.5, "on the way back a pinch is for nobody")
            stage.goOn()
            #expect(await stage.arrived())
        }
    }

    @Test func shiftAndSpaceDoNotStartTheFilmThatIsLeft() async throws {
        try await withStage { stage in
            try await stage.play()
            stage.player.pause(); stage.session.model.phase = .paused
            #expect(try stage.key(49, " ", .shift) && stage.player.userWantsPlayback, "over a film")
            try await stage.leaveAndStay()
            try #require(!stage.player.userWantsPlayback)
            #expect(try stage.key(49, " ", .shift) && !stage.player.userWantsPlayback, "on the way back")
            stage.goOn()
            #expect(await stage.arrived())
        }
    }

    /// Space on a file in the panel over the film, and ⌘W with the panel open.
    @Test func spaceInTheDrivePanelDoesNotStartTheFilmThatIsLeft() async throws {
        try await withStage { stage in
            let state = browser(stage), entry = NetworkShareEntry(url: stage.folder.appendingPathComponent("Deep Sea.mkv"), name: "Deep Sea.mkv", kind: .media, size: 100, modified: nil)
            let panel = DriveBrowserView(session: stage.session, host: .overlay, state: state, preferences: stage.session.attachedPreferences)
            @MainActor func space() { panel.context(for: state.itemData(for: entry), in: [entry], compact: false).onSpace() }
            try await stage.play()
            stage.player.pause(); stage.session.model.phase = .paused
            space()
            #expect(stage.player.userWantsPlayback, "over a film")
            try await stage.leaveAndStay()
            try #require(!stage.player.userWantsPlayback)
            space()
            #expect(!stage.player.userWantsPlayback, "on the way back")
            stage.goOn()
            #expect(await stage.arrived())
        }
    }

    // MARK: Pages

    /// When the camera arrives a drive full of videos stays as it is.
    @Test(arguments: [NetworkShareEntry.Kind.media, .folder, .subtitle]) func onlyASubtitleOfADriveAsksForTheFilm(_ kind: NetworkShareEntry.Kind) async throws {
        final class Heard: @unchecked Sendable { var change = false }
        try await withStage { stage in
            let state = browser(stage), entry = NetworkShareEntry(url: stage.folder.appendingPathComponent("Deep Sea"), name: "Deep Sea", kind: kind, size: 100, modified: nil)
            let page = DriveBrowserView(session: stage.session, host: .page, state: state, preferences: stage.session.attachedPreferences), heard = Heard()
            stage.session.model.phase = .playing
            stage.session.model.media = FlayerMediaInfo(title: "Sky Tale", engine: .mpv, renderer: "gpu")
            let item = state.itemData(for: entry)
            withObservationTracking { #expect(page.context(for: item, in: [entry], compact: false).mediaIsOpen == (kind == .subtitle)) } onChange: { heard.change = true }
            stage.ui.roomMove = .leaving
            #expect(heard.change == (kind == .subtitle))
            stage.ui.roomMove = nil
        }
    }

    /// A slow source says what it plays only when the film has been left. With the pages still there from the way in, and without.
    @Test(arguments: [true, false], [true, false]) func aFilmHeardOfOnTheWayBackTakesNoChoiceBack(chosen: Bool, pagesHeld: Bool) async throws {
        try await withStage { stage in
            let session = stage.session, ui = stage.ui, url = stage.folder.appendingPathComponent("slow.mkv")
            let old = HomeSelection(key: "old", newest: nil), another = HomeSelection(key: "another", newest: nil)
            let camera = try #require(stage.controller.camera), clock = stage.clock
            if pagesHeld {
                camera.clock = { clock.now }
                clock.stop()
                ui.homeSelection = old
                camera.enter(session.roomCue(for: url))
                session.model.phase = .opening(.probingMedia)
                await stage.settle()
                #expect(try await stage.advance { ui.roomLights.current.pages < 0.9 })
                try #require(ui.roomMove == .entering && session.pagesAreHeld)
            } else {
                try await stage.play()
                session.model.media = nil
                session.model.phase = .opening(.probingMedia)
                await stage.settle()
                ui.homeSelection = old
                try #require(!session.pagesAreHeld)
                camera.clock = { clock.now }
                clock.stop()
            }
            session.leavePlayback()
            try #require(ui.roomMove == .leaving && session.hasMedia)
            if chosen { ui.homeSelection = another }
            session.model.media = FlayerMediaInfo(title: "Slow", sourceURL: url, engine: .mpv, renderer: "gpu")
            session.model.phase = .paused
            await stage.settle()
            try #require(ui.roomMove == .leaving)
            stage.goOn()
            #expect(await stage.arrived())
            await stage.settle()
            #expect(ui.homeSelection == (chosen ? another : HomeSelection.playing(url, in: session.home.model.model)))
        }
    }

    /// ⌘[ would otherwise be the player's.
    @Test func theShortcutBackIsThePages() async throws {
        try await withStage { stage in
            let session = stage.session, ui = stage.ui, film = title(stage.folder.appendingPathComponent("k.mkv"))
            try await stage.play()
            try await stage.leave()
            ui.navigation.openStandaloneTitle(film)
            #expect(try stage.key(33, "[", .command))
            #expect(ui.navigation.route == .home)
            #expect(session.model.rate == 1)
        }
    }

    /// What the user does on the pages meanwhile outlives the news from the player.
    @Test func whatTheFilmStillSaysDoesNotMoveThePages() async throws {
        try await withStage { stage in
            let session = stage.session, ui = stage.ui, choice = HomeSelection(key: "another", newest: nil)
            try await stage.play()
            session.leavePlayback()
            session.enterSettings()
            ui.homeSelection = choice
            #expect(ui.overlay == .none && ui.navigation.route == .settings && session.settingsOnScreen)
            #expect(FlayerSettingsOverlay.backTitle(session) == FL("返回"))
            session.model.phase = .paused
            await stage.settle()
            try #require(ui.roomMove == .leaving)
            #expect(ui.navigation.route == .settings && ui.homeSelection == choice)
            #expect(await stage.arrived())
            #expect(ui.navigation.route == .settings)
        }
    }

    /// Everything the menus go by, but for the settings, by name.
    private func facts(_ input: FlayerMenuGateInput) -> [String: String] {
        Dictionary(uniqueKeysWithValues: Mirror(reflecting: input).children.compactMap { part in
            part.label.flatMap { $0 == "preferences" ? nil : ($0, String(reflecting: part.value)) }
        })
    }

    /// The film has something for every menu; on the way back they say what they say when it is closed.
    @Test func theMenusKnowNothingMoreOfTheFilmThatIsLeft() async throws {
        try await withStage { stage in
            let session = stage.session, menus = FlayerMenuBuilder(session: session)
            try stage.emptyPages()
            try await stage.play()
            session.model.live = FlayerLiveState(platform: .init(id: "fixture", displayName: "Fixture", brandColorHex: 0), roomID: "room", roomTitle: "Sky Tale")
            session.ui.vodPlayback.markers = VodSkipPoints(introEnd: 5)
            session.vodPendingUndo.skip = (UUID(), .intro)
            let over = menus.gateInput(for: session)
            #expect(over.canReturnToLive && over.isLocalFilePlayback && over.skipMenu.hasPoints && over.pendingUndoTitle != nil, "\(facts(over))")
            try await stage.leaveAndStay()
            session.ui.vodPlayback.markers = VodSkipPoints(introEnd: 5)
            session.vodPendingUndo.skip = (UUID(), .intro)
            let onTheWay = facts(menus.gateInput(for: session))
            stage.goOn()
            #expect(await stage.arrived())
            session.vodPlaybackItemChanged()
            let after = facts(menus.gateInput(for: session))
            #expect(onTheWay == after, "\(onTheWay.filter { after[$0.key] != $0.value }) and then \(after.filter { onTheWay[$0.key] != $0.value })")
        }
    }

    /// The menu bar, the menu of all commands and the status item.
    @Test func noMenuStartsTheFilmThatIsLeft() async throws {
        @MainActor func find(_ title: String, in menu: NSMenu) -> (NSMenu, Int)? {
            for (index, item) in menu.items.enumerated() {
                if item.title == title, item.submenu == nil { return (menu, index) }
                if let found = item.submenu.flatMap({ find(title, in: $0) }) { return found }
            }
            return nil
        }
        try await withStage { stage in
            let session = stage.session, player = stage.player, menus = FlayerMenuBuilder(session: session), bar = menus.mainMenu(registeringIn: nil)
            let play = try #require(find(FL("播放/暂停"), in: bar)), faster = try #require(find(FL("加速"), in: bar))
            let command = try #require(session.commandEntries.first { session.isPlayPauseToggle($0.id) }).id
            let ways: [(String, @MainActor () -> Void)] = [
                ("the menu bar", { play.0.performActionForItem(at: play.1) }), ("a command", { session.perform(command) }),
                ("the status item", { FlayerStatusItemActions.live(session: session).togglePlay() })]
            try await stage.play()
            session.model.capabilities.canChangeRate = true
            for (name, press) in ways {
                player.pause(); session.model.phase = .paused
                press()
                #expect(player.userWantsPlayback, "over a film \(name) starts it")
            }
            let rate = session.model.rate
            try await stage.leaveAndStay()
            for (name, press) in ways {
                player.pause(); session.model.phase = .paused
                press()
                #expect(!player.userWantsPlayback, "on the way back \(name) does not")
            }
            session.ui.osd = nil
            faster.0.performActionForItem(at: faster.1)
            #expect(session.ui.osd == nil && session.model.rate == rate, "nor does the menu bar make it faster")
            stage.goOn()
            #expect(await stage.arrived())
        }
    }

    /// The player opens these files by itself, and the camera would close them on arrival.
    @Test func aCommandDoesNotGoOnInTheListWhileTheFilmIsLeft() async throws {
        try await withStage { stage in
            let session = stage.session, runtime = try #require(session.controller.commandRuntime), list = try #require(runtime.playlistServices).playlist
            let command = try #require(session.commandEntries.first { runtime.catalog.record(for: $0.id)?.action?.name == "playlistNext" }).id
            try await stage.play()
            let first = try #require(session.model.media?.sourceURL), second = try picture("second.png", in: stage.folder)
            list.load(sources: [MediaSource(url: first), MediaSource(url: second)])
            let current = list.currentItem?.url, ordered = stage.ordered
            #expect(current == first && ordered != "second.png")
            try await stage.leaveAndStay()
            session.perform(command)
            await stage.settle()
            #expect(list.currentItem?.url == current && stage.ordered == ordered, "\(stage.ordered ?? "nothing")")
            stage.goOn()
            #expect(await stage.arrived())
            session.perform(command)
            #expect(await stage.until { stage.ordered == "second.png" }, "in the room it plays: \(stage.ordered ?? "nothing")")
        }
    }

    /// The session's own panel: it does not ask whether the player still has the same film.
    @Test func anAddressCanBeAskedForWhileTheFilmIsLeft() async throws {
        try await withStage { stage in
            let session = stage.session, runtime = try #require(session.controller.commandRuntime)
            let command = try #require(session.commandEntries.first {
                let action = runtime.catalog.record(for: $0.id)?.action
                return action?.name == "requestUI" && action?.parameter == "openURL"
            }).id
            try await stage.play()
            try await stage.leaveAndStay()
            session.perform(command)
            #expect(session.ui.overlay == .openURL)
            stage.goOn()
            #expect(await stage.arrived())
            #expect(session.ui.overlay == .openURL)
        }
    }

    @Test func theCommandsThatWaitWhileAFilmIsLeft() async throws {
        try await withStage { stage in
            let session = stage.session, catalog = try #require(session.controller.commandRuntime).catalog
            var waits: Set<String> = [], goes: Set<String> = []
            for entry in session.commandEntries {
                guard let action = catalog.record(for: entry.id)?.action else { continue }
                let name = action.name + (action.parameter.map { ":" + $0 } ?? "")
                if session.isForTheFilm(entry.id) { waits.insert(name) } else { goes.insert(name) }
            }
            let film: Set = ["togglePlay", "playlistNext", "playlistPrevious", "playlistReopen", "playlistPlaySelected", "system.playlist:playAlbum",
                             "system.openDevice:camera", "system.openDevice:screen", "system.favoriteFolder", "system.abSubtitle", "input:seekTime",
                             "input:recordVideo", "input:appendURL", "requestUI:loadSubtitle", "requestUI:loadSecondarySubtitle", "requestUI:loadAudio"]
            let pages: Set = ["requestUI:openFile", "requestUI:openFolder", "requestUI:openURL", "requestUI:openLive", "requestUI:fullscreen", "requestUI:quit",
                              "requestSettings:general", "frontend.miniMode", "frontend.homepage", "playlistShuffle", "playlistClear", "playlistRepeat:cycle",
                              "recordStop", "system.playlist:paste", "system.openRemote", "skipToggle"]
            #expect(film.isSubset(of: waits), "\(film.subtracting(waits))")
            #expect(pages.isSubset(of: goes), "\(pages.subtracting(goes))")
        }
    }

    @Test func theMenusAreThoseOfThePages() async throws {
        try await withStage { stage in
            let session = stage.session, menus = FlayerMenuBuilder(session: session)
            try stage.emptyPages()
            session.ui.navigation.select(.cinema)
            try await stage.play()
            #expect(menus.gateInput(for: session).hasMedia && session.inspectorCanShow)
            try await stage.leave()
            let input = menus.gateInput(for: session)
            #expect(!input.hasMedia && input.cinemaOnScreen && !session.inspectorCanShow)
            session.ui.navigation.select(.drives)
            #expect(menus.gateInput(for: session).driveBrowserOnScreen)
        }
    }

    // MARK: Subtitles

    /// A subtitle file in the drive's page: the same press loads it into a film that plays, and does nothing on the way back.
    @Test func aSubtitleOfTheDrivePageIsNotForTheFilmThatIsLeft() async throws {
        try await withStage { stage in
            let session = stage.session, root = stage.folder, size = CGSize(width: 1180, height: 760)
            var loaded: [URL] = []
            let state = browser(stage) { loaded.append($0) }
            let folder = NetworkShareEntry(url: root.appendingPathComponent("Extras"), name: "Extras", kind: .folder, size: nil, modified: nil)
            let words = NetworkShareEntry(url: root.appendingPathComponent("Deep Sea.srt"), name: "Deep Sea.srt", kind: .subtitle, size: 100, modified: nil)
            state.seedForSnapshot(selection: .volume(root), path: [.init(title: "Vol", target: .folder(root))], files: [folder, words])
            let preferences = try #require(session.attachedPreferences)
            preferences.value.driveBrowserLayout = .grid
            preferences.value.driveBrowserShowsSubtitles = true
            let page = await RoomPageStage(DriveBrowserView(session: session, host: .page, state: state, preferences: preferences)
                .environment(\.roomFrame, RoomLayout.frame(windowSize: size)), size: CGSize(width: RoomLayout.frame(windowSize: size).contentWidth, height: size.height))
            defer { page.close() }
            session.model.phase = .playing
            session.model.media = FlayerMediaInfo(title: "Sky Tale", engine: .mpv, renderer: "gpu")
            #expect(await page.until { page.frames["drive.item.Deep Sea.srt"] != nil })
            let place = try #require(page.frames["drive.item.Deep Sea.srt"]), tile = CGPoint(x: place.minX + 80, y: place.minY + 60)
            _ = try page.picture()
            try await page.click(at: tile)
            #expect(loaded == [words.url], "over a film the press finds the subtitle")
            session.ui.roomMove = .leaving
            await page.settle()
            try await page.click(at: tile)
            #expect(loaded == [words.url], "on the way back it does nothing")
            session.ui.roomMove = nil
        }
    }

    /// One whose download ends on the way back, and one that is dropped on the page.
    @Test func noSubtitleReachesTheFilmThatIsLeft() async throws {
        try await withStage { stage in
            let session = stage.session, words = stage.folder.appendingPathComponent("a.srt"), gone = stage.folder.appendingPathComponent("gone.srt")
            try Data("1\n00:00:00,000 --> 00:00:01,000\nHi\n".utf8).write(to: words)
            try await stage.play()
            // The player complains of a file that is not there: a sign that it was asked.
            session.ui.osd = nil
            NASBrowserEnvironment.live(session: session).loadSubtitle(gone)
            await stage.settle()
            #expect(session.ui.osd != nil, "over a film the player is asked")
            try await stage.leaveAndStay()
            session.ui.osd = nil
            NASBrowserEnvironment.live(session: session).loadSubtitle(gone)
            await stage.settle()
            #expect(session.ui.osd == nil, "on the way back it is not: \(String(describing: session.ui.osd))")
            await session.open(.init(source: .files([words]))).value
            #expect(session.ui.osd?.text == FL("请先打开视频，再加载字幕"), "\(String(describing: session.ui.osd))")
        }
    }

    // MARK: The window's buttons

    /// Pressed on the way: while the button is held the window stands where it is seen, and nothing of that is remembered. Before the button
    /// does anything the window is where the way ends. All of it by the controller's own wiring.
    @Test(arguments: ["minimize", "zoom"]) func aWindowButtonFindsAndLeavesTheWindowOfTheRoom(_ name: String) async throws {
        @MainActor final class Target: NSObject { var act: () -> Void = {}; @objc func go(_ sender: Any?) { act() } }
        let memory = Frames()
        try await withStage(memory) { stage in
            let window = stage.window, ui = stage.ui, camera = try #require(stage.controller.camera)
            let room = window.frame
            try await stage.play(CGSize(width: 2390, height: 1000))
            #expect(memory.following.isEmpty && window.frame.height < room.height, "the film's own size is not remembered")
            let clock = stage.clock
            camera.clock = { clock.now }
            clock.stop()
            stage.session.leavePlayback()
            let button = try #require(window.standardWindowButton(name == "zoom" ? .zoomButton : .miniaturizeButton)), target = Target()
            var found: [NSRect] = [], heard: [NSRect] = []
            button.target = target; button.action = #selector(Target.go(_:))
            target.act = {
                heard = memory.stored
                if name == "zoom" { window.zoom(nil) } else { stage.controller.windowWillMiniaturize(Notification(name: NSWindow.willMiniaturizeNotification, object: window)); found.append(window.frame) }
            }
            // The window has to be seen somewhere else than it is, or there is nothing to put back.
            #expect(try await stage.advance { camera.shownOffset.map { abs($0.width) + abs($0.height) > 20 } ?? false && ui.roomLights.current.pages > 0 })
            let offset = try #require(camera.shownOffset), middle = button.convert(NSPoint(x: button.bounds.midX, y: button.bounds.midY), to: nil)
            func event(_ type: NSEvent.EventType, _ place: NSPoint) throws -> NSEvent {
                try #require(NSEvent.mouseEvent(with: type, location: place, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                                                context: nil, eventNumber: 0, clickCount: 1, pressure: 1))
            }
            let place = NSPoint(x: middle.x + offset.width, y: middle.y + offset.height), onScreen = window.convertPoint(toScreen: place)
            memory.forget()
            window.sendEvent(try event(.leftMouseDown, place))
            let aside = window.frame
            #expect(ui.roomMove == nil && aside.size == room.size && aside != room, "held: \(aside), the room \(room)")
            clock.goOn()
            window.sendEvent(try event(.leftMouseUp, window.convertPoint(fromScreen: onScreen)))
            #expect(!heard.isEmpty && !memory.stored.contains(aside), "where it stood for the button is not remembered: \(memory.stored)")
            #expect(heard.last == room && !memory.following.isEmpty, "\(heard)")
            if name == "zoom" {
                #expect(await stage.until { window.isZoomed && window.frame != room })
                window.zoom(nil)
                #expect(await stage.until { window.frame == room }, "back from the large window: \(window.frame), the room \(room)")
            } else {
                #expect(found == [room], "before it is minimized: \(found), the room \(room)")
            }
            #expect(window.frame == room && memory.stored.last == room, "\(window.frame), stored \(String(describing: memory.stored.last))")
        }
    }
}
