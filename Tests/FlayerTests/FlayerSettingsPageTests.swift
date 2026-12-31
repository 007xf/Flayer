import AppKit
import SwiftUI
import Testing
@testable import Flayer

@Suite("Settings as a page: the way there and back")
struct SettingsRouteTests {
    @Test func theyRememberThePageTheyWereOpenedFrom() {
        for page in [HomePage.home, .recents, .drives, .vod, .cinema] {
            var navigation = HomeNavigation()
            navigation.select(page)
            navigation.openSettings()
            #expect(navigation.route == .settings && navigation.route.page == .settings)
            navigation.openSettings()
            let closed = navigation.closeSettings()
            #expect(closed && navigation.route == HomeRoute.root(of: page), "asking twice keeps the way back to \(page)")
            let again = navigation.closeSettings()
            #expect(!again, "closed once")
        }
    }

    @Test func aTitlesPageIsStillThereAfterwards() {
        var navigation = HomeNavigation()
        navigation.select(.recents)
        navigation.openTitle(key: "title-1")
        navigation.openSettings()
        navigation.closeSettings()
        #expect(navigation.route == .title(key: "title-1", from: .recents))
        let back = navigation.back()
        #expect(back && navigation.route == .recents)
    }

    @Test func aChoiceInTheSidebarForgetsTheWayBack() {
        var navigation = HomeNavigation()
        navigation.select(.vod)
        navigation.openSettings()
        navigation.select(.recents)
        let closed = navigation.closeSettings()
        #expect(!closed && navigation.route == .recents && navigation.settingsOrigin == nil)
    }

    @Test func aFilmStartedFromThemLeadsBackToThePageBehind() {
        var navigation = HomeNavigation()
        navigation.select(.drives)
        navigation.openSettings()
        navigation.mediaChanged(url: nil, hasMedia: true)
        #expect(navigation.route == .drives)
        navigation.mediaChanged(url: nil, hasMedia: false)
        #expect(navigation.route == .drives)
    }

    @Test func aTitleFoundFromThemBelongsToThePageBehind() {
        var navigation = HomeNavigation()
        navigation.select(.cinema)
        navigation.openSettings()
        navigation.openTitle(key: "title-1")
        #expect(navigation.route == .title(key: "title-1", from: .cinema))
    }
}

@Suite("Settings as a page: keys")
struct SettingsKeyRouteTests {
    private func route(_ code: UInt16, _ flags: NSEvent.ModifierFlags = [], _ change: (inout FlayerKeyContext) -> Void = { _ in }) -> FlayerKeyRoute {
        var context = FlayerKeyContext(settingsOnScreen: true)
        change(&context)
        return FlayerKeyRouting.route(keyCode: code, flags: flags, context)
    }

    @Test func everyKeyButEscapeIsLeftToThePage() {
        // Space, the arrows, F, M, Return, Backspace, ⌘Z, ⌘1.
        for code: UInt16 in [49, 123, 124, 125, 126, 3, 46, 36, 51] { #expect(route(code) == .passThrough, "key \(code)") }
        #expect(route(6, .command) == .passThrough && route(18, .command) == .passThrough)
        #expect(route(49) { $0.overlayActive = true } == .passThrough, "over a film too")
    }

    @Test func escapeIsThePagesUnlessSomethingSmallerWantsIt() {
        #expect(route(53) == .escapeSettings)
        #expect(route(53) { $0.overlayActive = true } == .escapeSettings, "over a film: not the plain closing of an overlay")
        #expect(route(53) { $0.textEditing = true } == .escapeSettings)
        #expect(route(53) { $0.controlFocused = true } == .escapeSettings)
        #expect(route(53) { $0.markedText = true } == .passThrough, "the input method cancels its composition")
        #expect(route(53) { $0.popoverOpen = true } == .passThrough, "the popover closes")
        #expect(route(53, .command) == .passThrough)
    }

    @Test func anOpenDrawerTakesTheEscapeOnEveryPage() {
        for settings in [true, false] {
            func pressed(_ code: UInt16 = 53, _ flags: NSEvent.ModifierFlags = [], _ change: (inout FlayerKeyContext) -> Void = { _ in }) -> FlayerKeyRoute {
                var context = FlayerKeyContext(settingsOnScreen: settings)
                context.drawerOpen = true
                change(&context)
                return FlayerKeyRouting.route(keyCode: code, flags: flags, context)
            }
            #expect(pressed() == .closeDrawer, "settings \(settings)")
            #expect(pressed(53, []) { $0.controlFocused = true } == .closeDrawer)
            #expect(pressed(53, []) { $0.markedText = true } != .closeDrawer)
            #expect(pressed(53, .command) != .closeDrawer && pressed(49) != .closeDrawer)
        }
    }
}

@Suite("Settings as a page: opening and leaving", .serialized)
@MainActor struct SettingsPresentationTests {
    private func withController(_ body: (FlayerWindowController, FlayerSession, NSWindow) throws -> Void) async throws {
        _ = NSApplication.shared
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("Flayer-settings-page-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let coordinator = PlaybackCoordinator(configuration: .init(softwareRendering: true, audioEnabled: false, persistHistory: false),
                                              playlist: PlaylistStore(fileURL: folder.appendingPathComponent("playlist.json")),
                                              library: MediaLibrary(databaseURL: folder.appendingPathComponent("library.sqlite")))
        let session = FlayerSession(controller: coordinator)
        let preferences = FlayerPreferencesStore(fileURL: folder.appendingPathComponent("preferences.json"))
        preferences.attach(to: session)
        let controller = FlayerWindowController(session: session)
        session.customBinding = { _ in nil }
        try body(controller, session, #require(controller.window))
        FlayerSettingsWindowController.use(nil)
        await coordinator.shutdown(); coordinator.library.close()
    }

    private func play(_ session: FlayerSession) {
        session.model.phase = .playing
        session.model.media = FlayerMediaInfo(title: "Sky Tale", engine: .mpv, renderer: "gpu")
    }

    private func key(_ code: UInt16, in window: NSWindow) throws -> NSEvent {
        try #require(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: window.windowNumber, context: nil,
                                      characters: "", charactersIgnoringModifiers: "", isARepeat: false, keyCode: code))
    }

    @Test func withoutAFilmTheyAreAPage() async throws {
        try await withController { controller, session, window in
            session.ui.navigation.select(.recents)
            session.enterSettings(page: .pane(.audio))
            #expect(session.ui.navigation.route == .settings && session.ui.overlay == .none && session.settingsOnScreen)
            let state = FlayerSettingsWindowController.state(for: session)
            #expect(state.selection == .pane(.audio))
            session.enterSettings()
            #expect(state.selection == .pane(.audio), "without a category the last one stays")
            let space = try key(49, in: window)
            #expect(controller.handleMonitored(space, in: window) === space, "Space is the page's")
            state.search = "HDR"
            #expect(try controller.handleMonitored(key(53, in: window), in: window) == nil)
            #expect(state.search.isEmpty && session.settingsOnScreen, "Escape clears the search first")
            #expect(try controller.handleMonitored(key(53, in: window), in: window) == nil)
            #expect(session.ui.navigation.route == .recents && !session.settingsOnScreen)
        }
    }

    @Test func overAFilmTheyAreALayerAndTheFilmGoesOn() async throws {
        try await withController { controller, session, window in
            play(session)
            session.enterSettings(page: .pane(.subtitles))
            #expect(session.ui.overlay == .settings && session.ui.navigation.route == .home && session.settingsOnScreen)
            #expect(session.model.phase == .playing)
            let space = try key(49, in: window)
            #expect(controller.handleMonitored(space, in: window) === space, "Space does not pause the film")
            #expect(try controller.handleMonitored(key(53, in: window), in: window) == nil)
            #expect(session.ui.overlay == .none && session.model.media != nil, "Escape goes back to the film, it does not close it")
        }
    }

    @Test func thePanelWithTheButtonComesBack() async throws {
        try await withController { _, session, _ in
            play(session)
            for (overlay, returns) in [(FlayerOverlay.translate, true), (.nasBrowser, true), (.palette, false)] {
                session.ui.overlay = overlay
                session.enterSettings(page: .pane(.translation))
                session.enterSettings()
                #expect(session.ui.overlay == .settings)
                session.leaveSettings()
                #expect(session.ui.overlay == (returns ? overlay : .none), "\(overlay)")
            }
        }
    }

    @Test func theMiniPlayerAndDesktopPlaybackAreLeftFirst() async throws {
        try await withController { _, session, _ in
            play(session)
            var commands: [FlayerWindowCommand] = []
            session.onWindowCommand = { commands.append($0) }
            session.ui.isMiniMode = true
            session.enterSettings()
            session.ui.isMiniMode = false
            session.ui.isDesktopMode = true
            session.enterSettings()
            let names = commands.map { "\($0)" }
            #expect(names == ["toggleMini", "toggleDesktopMode"], "\(names)")
            session.ui.isDesktopMode = false
        }
    }

    /// The layer stays as it is when the film ends under it; only the panel that waited over the film is gone.
    @Test func whenTheFilmEndsUnderThemTheyStayAndLeadToThePageBehind() async throws {
        try await withController { controller, session, window in
            session.ui.navigation.select(.recents)
            play(session)
            session.ui.overlay = .translate
            session.enterSettings(page: .pane(.audio))
            #expect(FlayerSettingsOverlay.backTitle(session) == FL("返回播放"))
            session.model.media = nil
            session.model.phase = .idle
            session.settingsLostTheFilm()
            #expect(session.ui.overlay == .settings && session.ui.navigation.route == .recents && session.settingsOnScreen)
            #expect(FlayerSettingsOverlay.backTitle(session) == FL("返回"))
            session.enterSettings(page: .pane(.video))
            #expect(session.ui.overlay == .settings && session.ui.navigation.route == .recents, "⌘, shows the layer that is there")
            #expect(FlayerSettingsWindowController.state(for: session).selection == .pane(.video))
            let space = try key(49, in: window)
            #expect(controller.handleMonitored(space, in: window) === space)
            #expect(try controller.handleMonitored(key(53, in: window), in: window) == nil)
            #expect(session.ui.overlay == .none && session.ui.navigation.route == .recents && !session.settingsOnScreen, "not the panel over the film that ended")
        }
    }

    @Test func aFilmThatDoesNotOpenLeavesThemWhereTheyAre() async throws {
        try await withController { _, session, _ in
            session.ui.navigation.select(.recents)
            play(session)
            session.enterSettings()
            session.model.media = nil
            for phase in [FlayerPhase.loading, .failed(FlayerError(category: .timeout, message: "A")), .idle] {
                session.model.phase = phase
                session.settingsLostTheFilm()
                #expect(session.ui.overlay == .settings && session.ui.navigation.route == .recents, "\(phase)")
            }
            play(session)
            #expect(session.ui.overlay == .settings, "the next film goes on under them")
            session.leaveSettings()
            #expect(session.ui.overlay == .none && session.model.media != nil)
        }
    }

    @Test func aPageSwitchedOffInTheLayerIsNotReturnedToAfterTheFilm() async throws {
        try await withController { _, session, _ in
            let preferences = try #require(session.attachedPreferences)
            preferences.value.vodEnabled = true
            session.ui.navigation.select(.vod)
            play(session)
            session.enterSettings()
            preferences.value.vodEnabled = false
            session.model.media = nil
            session.model.phase = .idle
            session.settingsLostTheFilm()
            session.leaveSettings()
            #expect(session.ui.overlay == .none && session.ui.navigation.route == .home)
        }
    }

    // MARK: The drawer, the search and the palette

    @Test func escapeClosesTheDrawerFirstOnEveryPage() async throws {
        try await withController { controller, session, window in
            let cover = session.ui.roomCover, escape = try key(53, in: window)
            for page in [HomePage.home, .drives, .vod] {
                session.ui.navigation.select(page)
                var closed = 0
                cover.drawerAppeared(UUID()) { closed += 1 }
                #expect(controller.handleMonitored(escape, in: window) == nil)
                #expect(closed == 1 && !cover.isDrawerOpen && session.ui.navigation.route == .root(of: page), "\(page)")
            }
            session.ui.navigation.select(.recents)
            session.enterSettings()
            var closed = 0
            cover.drawerAppeared(UUID()) { closed += 1 }
            #expect(controller.handleMonitored(escape, in: window) == nil)
            #expect(closed == 1 && session.settingsOnScreen, "the settings stay")
            #expect(controller.handleMonitored(escape, in: window) == nil)
            #expect(!session.settingsOnScreen && session.ui.navigation.route == .recents, "the second Escape leaves them")
        }
    }

    @Test func commandFGoesToTheirOwnSearchField() async throws {
        try await withController { _, session, _ in
            let state = FlayerSettingsWindowController.state(for: session)
            session.enterSettings()
            session.presentQuickSearch()
            #expect(state.searchFocus == 1 && session.ui.overlay == .none && session.settingsOnScreen, "the page")
            session.leaveSettings()
            play(session)
            session.ui.overlay = .translate
            session.enterSettings()
            session.presentQuickSearch()
            #expect(state.searchFocus == 2 && session.ui.overlay == .settings, "the layer")
            session.ui.overlay = .palette
            session.presentQuickSearch()
            #expect(state.searchFocus == 3 && session.ui.overlay == .settings, "from the palette over the layer")
            session.leaveSettings()
            #expect(session.ui.overlay == .translate)
            session.presentQuickSearch()
            #expect(state.searchFocus == 3 && session.ui.overlay == .quickSearch(.files), "without the settings the quick search opens as before")
        }
    }

    @Test func thePaletteOverThemGivesThemBack() async throws {
        try await withController { _, session, _ in
            play(session)
            session.ui.overlay = .nasBrowser
            session.enterSettings()
            session.ui.overlay = .palette
            #expect(session.ui.settingsUnderPalette && session.ui.overlayHidesControls)
            session.ui.overlay = .none
            #expect(session.ui.overlay == .settings && !session.ui.settingsUnderPalette)
            session.leaveSettings()
            #expect(session.ui.overlay == .nasBrowser, "the panel they were opened from is not forgotten")
            // A command that leads somewhere else.
            session.enterSettings()
            session.ui.overlay = .palette
            session.ui.overlay = .mediaSearch
            #expect(!session.ui.settingsUnderPalette)
            session.ui.overlay = .none
            #expect(session.ui.overlay == .none, "they do not come back")
            session.enterSettings()
            session.ui.overlay = .palette
            session.ui.overlay = .none
            session.ui.toggleInspector()
            #expect(session.ui.overlay == .none && session.ui.inspectorVisible, "the inspector is not opened behind them")
        }
    }

    /// The inspector is open on another tab, unseen under the settings: one command is enough to see the tab that was asked for.
    @Test func aTabOfTheInspectorAskedForFromThemIsShownAtOnce() async throws {
        try await withController { _, session, _ in
            play(session)
            for fromPalette in [false, true] {
                session.ui.inspectorTab = .playlist
                session.ui.inspectorVisible = true
                session.enterSettings()
                if fromPalette {
                    session.ui.overlay = .palette
                    session.ui.overlay = .none   // the palette closes, then runs the command
                }
                #expect(session.ui.overlay == .settings)
                session.ui.toggleInspector(.info)
                #expect(session.ui.overlay == .none && session.ui.inspectorVisible && session.ui.inspectorTab == .info, "palette \(fromPalette)")
            }
            // A palette that stays open for the next command: the settings do not come back over the inspector.
            session.ui.inspectorTab = .playlist
            session.enterSettings()
            session.ui.overlay = .palette
            session.ui.toggleInspector(.info)
            #expect(session.ui.overlay == .palette && session.ui.inspectorVisible && session.ui.inspectorTab == .info)
            session.ui.overlay = .none
            #expect(session.ui.overlay == .none)
            // Without the settings as before: another tab, then away.
            session.ui.toggleInspector(.playlist)
            #expect(session.ui.inspectorVisible && session.ui.inspectorTab == .playlist)
            session.ui.toggleInspector(.playlist)
            #expect(!session.ui.inspectorVisible)
        }
    }

    @Test func theyAreLeftBeforeTheWindowBecomesTheMiniPlayer() async throws {
        try await withController { _, session, _ in
            play(session)
            session.ui.overlay = .translate
            session.enterSettings()
            session.onWindowCommand?(.toggleMini)
            #expect(session.ui.isMiniMode && session.ui.overlay == .none && !session.settingsOnScreen, "neither the settings nor the panel under them")
            session.onWindowCommand?(.toggleMini)
            session.enterSettings()
            session.leaveSettings(forGood: true)   // what desktop playback calls after its question
            #expect(session.ui.overlay == .none && session.model.media != nil)
        }
    }

    @Test func aPageThatWasSwitchedOffInThemIsNotReturnedTo() async throws {
        try await withController { _, session, _ in
            let preferences = try #require(session.attachedPreferences)
            preferences.value.vodEnabled = true
            session.ui.navigation.select(.vod)
            session.enterSettings()
            preferences.value.vodEnabled = false
            session.leaveSettings()
            #expect(session.ui.navigation.route == .home)
        }
    }

    @Test func theWindowLeavesTheKeysToARecordingShortcut() async throws {
        try await withController { controller, session, window in
            session.enterSettings(page: .pane(.input))
            let center = NotificationCenter()
            let recorder = FlayerKeyRecorder(bindings: FlayerKeyBindings(defaults: TemporaryDefaults.make()),
                                             environment: .init(addMonitor: { _ in 1 }, removeMonitor: { _ in }, center: center))
            recorder.start(FlayerCommandID(rawValue: "101_0_9_0"), in: window)
            #expect(FlayerKeyRecorder.isWaiting(in: window))
            for code: UInt16 in [53, 49, 98] {
                let event = try key(code, in: window)
                #expect(controller.handleMonitored(event, in: window) === event, "key \(code) is the recorder's")
            }
            #expect(session.settingsOnScreen, "Escape ends the recording, not the page")
            recorder.stop()
            #expect(!FlayerKeyRecorder.isWaiting(in: window))
            #expect(try controller.handleMonitored(key(53, in: window), in: window) == nil)
            #expect(!session.settingsOnScreen)
        }
    }

    @Test func anOpenPopoverIsSeen() async throws {
        try await withController { _, _, window in
            #expect(!FlayerWindowController.hasPopover(window))
        }
        let window = NSWindow(contentRect: NSRect(x: -4000, y: -4000, width: 200, height: 100), styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.orderBack(nil)
        defer { window.close() }
        let popover = NSPopover()
        popover.animates = false
        popover.contentViewController = NSViewController()
        popover.contentViewController?.view = NSView(frame: NSRect(x: 0, y: 0, width: 40, height: 20))
        popover.show(relativeTo: NSRect(x: 0, y: 0, width: 200, height: 100), of: try #require(window.contentView), preferredEdge: .minY)
        #expect(FlayerWindowController.hasPopover(window))
        popover.close()
    }
}

@Suite("Settings as a page: the form", .serialized)
@MainActor struct RoomFormTests {
    @Test func aSentenceStandsUnderItsRowAndTheRuleAfterIt() {
        let metrics = RoomFormMetrics.self
        #expect(metrics.hasRule(after: .standard, next: .standard) && metrics.hasRule(after: .standard, next: nil))
        #expect(!metrics.hasRule(after: .standard, next: .note) && metrics.hasRule(after: .note, next: .standard))
        #expect(!metrics.hasRule(after: .bare, next: nil))
        #expect(metrics.top(of: .note, isFirst: false) == 0 && metrics.top(of: .note, isFirst: true) == metrics.rowPadding)
        #expect(metrics.bottom(of: .standard, next: .note) < metrics.bottom(of: .standard, next: .standard))
    }

    @Test func theCategoriesFoldWhereTheSidebarGoes() {
        func column(_ content: CGFloat, inner: CGFloat = 700, column: CGFloat = 176) -> Bool {
            FlayerSettingsLayout.showsColumn(contentWidth: content, innerWidth: inner, columnWidth: column)
        }
        #expect(column(760) && !column(759))
        let least = RoomFormMetrics.minimumWidth + FlayerSettingsLayout.formLead(columnWidth: 300)
        #expect(column(900, inner: least, column: 300) && !column(900, inner: least - 1, column: 300), "a wide column must leave the rows their least width")
        let anchor = FlayerSettingsLayout.revealAnchor(viewportHeight: 760)
        #expect(anchor.y > 0 && anchor.y < 0.2)
        #expect(FlayerSettingsLayout.revealAnchor(viewportHeight: nil) == .top)
    }

    @Test func aSliderWithoutTicksKeepsItsSteps() {
        #expect(abs(SettingsSlider.snapped(0.0537, range: 0.01...0.2, step: 0.01) - 0.05) < 1e-9)
        #expect(abs(SettingsSlider.snapped(0.26, range: -12...12, step: 0.5) - 0.5) < 1e-9)
        #expect(SettingsSlider.snapped(101, range: 20...100, step: 1) == 100 && SettingsSlider.snapped(3, range: 20...100, step: 1) == 20)
        #expect(SettingsSlider.snapped(1.98, range: 0.6...1.95, step: 0.5) == 1.95, "a step beyond the end is the end")
    }
}
