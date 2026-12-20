import AppKit
import Foundation
import Testing
@testable import Flayer

@Suite("App shell: cinema route, sidebar, layout, session entry")
@MainActor struct AppShellNavigationTests {
    private func makeSession(vodEnabled: Bool, cinema: Bool) throws -> (FlayerSession, FlayerPreferencesStore, URL) {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("Flayer-appshell-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let c = PlaybackCoordinator(configuration: .init(softwareRendering: true, audioEnabled: false, persistHistory: false),
                                    playlist: PlaylistStore(fileURL: folder.appendingPathComponent("playlist.json")),
                                    library: MediaLibrary(databaseURL: folder.appendingPathComponent("library.sqlite")))
        let session = FlayerSession(controller: c)
        let prefs = FlayerPreferencesStore(fileURL: folder.appendingPathComponent("preferences.json"))
        prefs.value.vodEnabled = vodEnabled
        prefs.value.cinemaEnabled = cinema
        prefs.attach(to: session)
        return (session, prefs, folder)
    }

    // MARK: Route

    @Test func theCinemaRouteAndPageMapBothWays() {
        #expect(HomeRoute.root(of: .cinema) == .cinema)
        #expect(HomeRoute.cinema.page == .cinema)
        for page in [HomePage.home, .recents, .drives, .vod, .cinema] {
            #expect(HomeRoute.root(of: page).page == page)
        }
        #expect(HomeRoute.title(key: "k", from: .cinema).page == .cinema)
    }

    @Test func aTitleOpenedFromTheCinemaGoesBackToIt() {
        var navigation = HomeNavigation()
        navigation.select(.cinema)
        #expect(navigation.route == .cinema)
        navigation.openTitle(key: "title-1")
        #expect(navigation.route == .title(key: "title-1", from: .cinema))
        let wentBack = navigation.back()
        #expect(wentBack)
        #expect(navigation.route == .cinema)
        navigation.select(.home)
        #expect(navigation.route == .home)
    }

    @Test func theCinemaIsReachableOnlyWhileItIsOn() {
        #expect(CinemaPageAccess.page(.cinema, cinemaEnabled: false) == .home)
        #expect(CinemaPageAccess.page(.cinema, cinemaEnabled: true) == .cinema)
        for page in [HomePage.home, .recents, .drives, .vod] {
            #expect(CinemaPageAccess.page(page, cinemaEnabled: false) == page)
            #expect(CinemaPageAccess.page(page, cinemaEnabled: true) == page)
        }
    }

    // MARK: Sidebar and top row

    @Test func theSidebarAndTheTopRowListTheCinemaOnlyWhenOn() {
        #expect(HomePage.pageGroup(cinemaEnabled: false) == [.home, .recents])
        #expect(HomePage.pageGroup(cinemaEnabled: true) == [.home, .recents, .cinema])
        let off = HomeSidebar.entryTitles(cinemaEnabled: false), on = HomeSidebar.entryTitles(cinemaEnabled: true)
        #expect(on.count == off.count + 1)
        #expect(on.contains(HomePage.cinema.title))
        #expect(!off.contains(HomePage.cinema.title))
        #expect(HomeSidebar.width(titles: on) >= HomeSidebar.width(titles: off))
    }

    @Test func theNarrowSwitchWithThreeSegmentsIsWiderThanWithTwo() {
        let two = HomeTopRow.switchWidth(titles: HomePage.pageGroup(cinemaEnabled: false).map(\.title), textScale: 1)
        let three = HomeTopRow.switchWidth(titles: HomePage.pageGroup(cinemaEnabled: true).map(\.title), textScale: 1)
        #expect(three > two)
    }

    @Test func theCinemaBackLabelIsItsOwn() {
        #expect(HomePage.cinema.backLabel == FL("返回影院"))
        #expect(HomePage.cinema.backLabel != HomePage.home.backLabel)
    }

    // MARK: Layout

    @Test func aHiddenSidebarTakesNoWidthAtAnyWindowWidth() {
        for width in [CGFloat(720), 900, 1280, 1800] {
            let shown = HomeLayout.frame(windowWidth: width)
            let hidden = HomeLayout.frame(windowWidth: width, sidebarHidden: true)
            #expect(!hidden.sidebarVisible)
            #expect(hidden.contentWidth == width)
            #expect(hidden.compactTopRow)
            #expect(hidden.contentWidth >= shown.contentWidth)
        }
        #expect(HomeLayout.frame(windowWidth: 1280).sidebarVisible, "a window wide enough still shows it by default")
    }

    @Test func theTopRowOffersTheSidebarBackOnlyWhenItWasHiddenInAWideEnoughIdleWindow() {
        // Hidden by the user, a window that fits the sidebar, nothing playing: the button is there.
        #expect(HomeLayout.showsSidebarButton(windowWidth: 1280, sidebarHidden: true, playing: false))
        #expect(HomeLayout.showsSidebarButton(windowWidth: 968, sidebarHidden: true, playing: false), "the narrowest width that still fits the sidebar")
        // Not hidden: the sidebar is there (or the window is narrow), no button.
        #expect(!HomeLayout.showsSidebarButton(windowWidth: 1280, sidebarHidden: false, playing: false))
        // Too narrow for the sidebar: it has none to show, even if it was hidden.
        #expect(!HomeLayout.showsSidebarButton(windowWidth: 967, sidebarHidden: true, playing: false))
        #expect(!HomeLayout.showsSidebarButton(windowWidth: 700, sidebarHidden: true, playing: false))
        // Playing: the menu item is disabled, so the button is absent.
        #expect(!HomeLayout.showsSidebarButton(windowWidth: 1280, sidebarHidden: true, playing: true))
        // A language with a wider sidebar fits the same windows (the width at which the sidebar hides does not depend on the language).
        #expect(HomeLayout.showsSidebarButton(windowWidth: 968, sidebarWidth: 264, sidebarHidden: true, playing: false))
    }

    @Test func hidingTheSidebarSurvivesNavigation() {
        var navigation = HomeNavigation()
        navigation.setSidebarHidden(true)
        navigation.select(.recents)
        navigation.select(.cinema)
        navigation.openTitle(key: "title-1")
        _ = navigation.back()
        navigation.mediaChanged(url: nil, hasMedia: false)
        #expect(navigation.sidebarHidden)
        navigation.setSidebarHidden(false)
        #expect(!navigation.sidebarHidden)
    }

    // MARK: Session entry

    @Test func presentingTheCinemaNeedsBothSwitchesAndSwitchingOffLeavesThePage() throws {
        let (masterOff, _, folderA) = try makeSession(vodEnabled: false, cinema: true)
        defer { try? FileManager.default.removeItem(at: folderA) }
        masterOff.presentCinema()
        #expect(masterOff.ui.navigation.route == .home, "the master switch is off")

        let (cinemaOff, _, folderB) = try makeSession(vodEnabled: true, cinema: false)
        defer { try? FileManager.default.removeItem(at: folderB) }
        cinemaOff.presentCinema()
        #expect(cinemaOff.ui.navigation.route == .home, "the cinema switch is off")

        let (on, prefs, folderC) = try makeSession(vodEnabled: true, cinema: true)
        defer { try? FileManager.default.removeItem(at: folderC) }
        on.presentCinema()
        #expect(on.ui.navigation.route == .cinema)
        prefs.setLocalFeature(.cinema, enabled: false)
        #expect(on.ui.navigation.route == .home, "switching the cinema off while its page is open goes back to the home page")
        #expect(!on.hasCinemaLoaded, "nothing built the cinema service on the way")

        on.presentCinema()
        prefs.value.vodEnabled = false
        #expect(on.ui.navigation.route == .home, "switching the master switch off does the same")
    }
}

// MARK: - Keys of the cinema page and ⌘Z

@Suite("App shell: key routing of the cinema page and the undo chord")
@MainActor struct AppShellKeyRoutingTests {
    private let modifierSets: [NSEvent.ModifierFlags] = [[], .shift, .command, .option]

    private func route(_ code: UInt16, _ flags: NSEvent.ModifierFlags, _ context: FlayerKeyContext) -> FlayerKeyRoute {
        FlayerKeyRouting.route(keyCode: code, flags: flags, context)
    }

    // MARK: cinemaOnScreen

    @Test func theCinemaPageIsOnScreenOnlyWithBothSwitchesNoMediaNoOverlayAndNoTitlePage() {
        let ui = FlayerUIState()
        #expect(!ui.cinemaOnScreen(hasMedia: false, cinemaEnabled: true), "the home page")
        ui.navigation.select(.cinema)
        #expect(ui.cinemaOnScreen(hasMedia: false, cinemaEnabled: true))
        #expect(!ui.cinemaOnScreen(hasMedia: false, cinemaEnabled: false), "the switch is off")
        #expect(!ui.cinemaOnScreen(hasMedia: true, cinemaEnabled: true), "something plays")
        ui.overlay = .palette
        #expect(!ui.cinemaOnScreen(hasMedia: false, cinemaEnabled: true), "an overlay is open")
        ui.overlay = .none
        ui.navigation.openTitle(key: "title-a")
        #expect(ui.navigation.route.page == .cinema && ui.navigation.route.titleKey != nil)
        #expect(!ui.cinemaOnScreen(hasMedia: false, cinemaEnabled: true), "a title page opened from the cinema is the title page's")
        ui.navigation.select(.vod)
        #expect(!ui.cinemaOnScreen(hasMedia: false, cinemaEnabled: true))
    }

    // MARK: route, key by key

    @Test(arguments: [false, true])
    func onTheCinemaPageEveryKeyGoesWhereItWentExceptEscTheArrowsReturnAndCommandOneTwo(controlFocused: Bool) {
        let base = FlayerKeyContext(controlFocused: controlFocused)
        let cinema = FlayerKeyContext(controlFocused: controlFocused, cinemaOnScreen: true)
        for code in UInt16(0)...127 {
            for flags in modifierSets {
                let modifiers = FlayerKeyRouting.chordModifiers(flags)
                let bare = modifiers.isEmpty || modifiers == .shift
                let takenByThePage: Bool
                if code == 53 { takenByThePage = true }
                else if modifiers == .command, code == 18 || code == 19 { takenByThePage = true }
                else if bare, [36, 76, 123, 124, 125, 126].contains(code) { takenByThePage = true }
                else { takenByThePage = false }
                let expected: FlayerKeyRoute = takenByThePage ? .passThrough : route(code, flags, base)
                #expect(route(code, flags, cinema) == expected, "key \(code), modifiers \(flags.rawValue)")
            }
        }
    }

    @Test func backspaceStaysThePlayersOnTheCinemaPageAndTheDriveBrowsersOnItsOwn() {
        #expect(route(51, [], FlayerKeyContext(cinemaOnScreen: true)) == .player, "the cinema has no one-level-up")
        #expect(route(51, [], FlayerKeyContext(driveBrowserOnScreen: true)) == .passThrough)
        #expect(FlayerKeyRouting.pageNavigationKeys == [36, 76, 123, 124, 125, 126])
        #expect(FlayerKeyRouting.driveBrowserNavigationKeys == FlayerKeyRouting.pageNavigationKeys.union([51]))
    }

    @Test func spaceReachesAFocusedPosterAndStaysThePlayersWithNoFocus() {
        #expect(route(49, [], FlayerKeyContext(controlFocused: true, cinemaOnScreen: true)) == .passThrough)
        #expect(route(49, [], FlayerKeyContext(controlFocused: false, cinemaOnScreen: true)) == .player)
    }

    @Test func overlaysTextFieldsAndCompositionKeepTheirKeysOnTheCinemaPage() {
        let overlay = FlayerKeyContext(overlayActive: true, cinemaOnScreen: true)
        #expect(route(53, [], overlay) == .closeOverlay)
        let editing = FlayerKeyContext(textEditing: true, cinemaOnScreen: true)
        #expect(route(53, [], editing) == .passThrough)
        #expect(route(123, [], editing) == .passThrough)
        let composing = FlayerKeyContext(textEditing: true, markedText: true, cinemaOnScreen: true)
        #expect(route(53, [], composing) == .passThrough)
        let overlayComposing = FlayerKeyContext(overlayActive: true, markedText: true, cinemaOnScreen: true)
        #expect(route(53, [], overlayComposing) == .passThrough, "Esc belongs to the input method")
    }

    @Test func theCinemaPageDoesNotChangeTheDriveBrowsersKeys() {
        let before = FlayerKeyContext(driveBrowserOnScreen: true, cinemaOnScreen: false)
        for code in UInt16(0)...127 {
            for flags in modifierSets {
                #expect(route(code, flags, before) == route(code, flags, FlayerKeyContext(driveBrowserOnScreen: true)))
            }
        }
    }

    // MARK: ⌘Z while a skip can be undone

    @Test func commandZIsTheMenusWhileAnUndoIsPendingAndNothingElseChanges() {
        let pending = FlayerKeyContext(skipUndoPending: true)
        for code in UInt16(0)...127 {
            for flags in modifierSets {
                let isUndoChord = code == 6 && FlayerKeyRouting.chordModifiers(flags) == .command
                let expected: FlayerKeyRoute = isUndoChord ? .passThrough : route(code, flags, FlayerKeyContext())
                #expect(route(code, flags, pending) == expected, "key \(code), modifiers \(flags.rawValue)")
            }
        }
        #expect(route(6, .command, FlayerKeyContext()) == .player, "without a pending undo the chord is not special")
        #expect(route(6, [.command, .shift], pending) == .player, "⇧⌘Z is redo, not ours")
        #expect(route(6, .command, FlayerKeyContext(overlayActive: true, skipUndoPending: true)) == .passThrough)
    }

    // MARK: goesBackFromCinemaDetail

    private func goesBack(_ code: UInt16, _ flags: NSEvent.ModifierFlags = [], route: HomeRoute = .cinema, detailOpen: Bool = true, hasMedia: Bool = false,
                          context: FlayerKeyContext = FlayerKeyContext()) -> Bool {
        FlayerKeyRouting.goesBackFromCinemaDetail(keyCode: code, flags: flags, route: route, detailOpen: detailOpen, hasMedia: hasMedia, context: context)
    }

    @Test func theCinemaDetailLayerGoesBackOnEscAndCommandLeftBracket() {
        #expect(goesBack(53))
        #expect(goesBack(33, .command))
        #expect(!goesBack(33), "a bare [ is not ours")
        #expect(!goesBack(53, .shift) && !goesBack(53, .command) && !goesBack(33, [.command, .shift]))
        #expect(!goesBack(36) && !goesBack(51) && !goesBack(123))
    }

    @Test func theCinemaDetailLayerGoesBackOnlyWhenAllSixConditionsHold() {
        #expect(goesBack(53))
        #expect(!goesBack(53, route: .home), "1: the cinema page is not the route")
        #expect(!goesBack(53, route: .vod))
        #expect(!goesBack(53, route: .title(key: "k", from: .cinema)))
        #expect(!goesBack(53, detailOpen: false), "2: no detail layer")
        #expect(!goesBack(53, hasMedia: true), "3: something plays")
        #expect(!goesBack(53, context: FlayerKeyContext(overlayActive: true)), "4: an overlay is open")
        #expect(!goesBack(53, context: FlayerKeyContext(textEditing: true)), "5: a text field is edited")
        #expect(!goesBack(53, context: FlayerKeyContext(markedText: true)), "6: an input method is composing")
        #expect(goesBack(53, context: FlayerKeyContext(controlFocused: true)), "a focused control does not stop it")
    }

    // MARK: exitsCinemaFullBrowse

    private func exits(_ code: UInt16, _ flags: NSEvent.ModifierFlags = [], route: HomeRoute = .cinema, detailOpen: Bool = false, fullBrowse: Bool = true,
                       hasMedia: Bool = false, context: FlayerKeyContext = FlayerKeyContext()) -> Bool {
        FlayerKeyRouting.exitsCinemaFullBrowse(keyCode: code, flags: flags, route: route, detailOpen: detailOpen, fullBrowse: fullBrowse,
                                               hasMedia: hasMedia, context: context)
    }

    @Test func fullBrowseEndsOnABareEscOnTheCinemaPageOnlyWhileNoDetailLayerIsOpen() {
        #expect(exits(53))
        #expect(!exits(53, .shift) && !exits(53, .command) && !exits(33, .command) && !exits(36))
        #expect(!exits(53, route: .home))
        #expect(!exits(53, detailOpen: true), "the detail layer closes first")
        #expect(!exits(53, fullBrowse: false))
        #expect(!exits(53, hasMedia: true))
        #expect(!exits(53, context: FlayerKeyContext(overlayActive: true)))
        #expect(!exits(53, context: FlayerKeyContext(textEditing: true)))
        #expect(!exits(53, context: FlayerKeyContext(markedText: true)))
    }

    @Test func escClosesTheDetailLayerFirstAndThenEndsFullBrowse() {
        #expect(goesBack(53, detailOpen: true) && !exits(53, detailOpen: true))
        #expect(!goesBack(53, detailOpen: false) && exits(53, detailOpen: false))
    }

    // MARK: The window

    private func makeController(cinema: Bool) throws -> (FlayerWindowController, FlayerPreferencesStore, URL) {
        _ = NSApplication.shared
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("Flayer-appshell-keys-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let c = PlaybackCoordinator(configuration: .init(softwareRendering: true, audioEnabled: false, persistHistory: false),
                                    playlist: PlaylistStore(fileURL: folder.appendingPathComponent("playlist.json")),
                                    library: MediaLibrary(databaseURL: folder.appendingPathComponent("library.sqlite")))
        let session = FlayerSession(controller: c)
        let prefs = FlayerPreferencesStore(fileURL: folder.appendingPathComponent("preferences.json"))
        prefs.value.vodEnabled = true
        prefs.value.cinemaEnabled = cinema
        prefs.attach(to: session)
        return (FlayerWindowController(session: session), prefs, folder)
    }

    private func key(_ code: UInt16, flags: NSEvent.ModifierFlags = [], window: NSWindow) throws -> NSEvent {
        try #require(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: flags, timestamp: 0, windowNumber: window.windowNumber,
                                      context: nil, characters: " ", charactersIgnoringModifiers: " ", isARepeat: false, keyCode: code))
    }

    @Test func theWindowKnowsWhenTheCinemaPageIsOnScreen() throws {
        let (controller, prefs, folder) = try makeController(cinema: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let window = try #require(controller.window)
        #expect(!controller.keyContext(in: window).cinemaOnScreen)
        controller.session.presentCinema()
        #expect(controller.keyContext(in: window).cinemaOnScreen)
        #expect(!controller.keyContext(in: window).skipUndoPending, "nothing can be undone yet")
        controller.session.model.phase = .playing
        controller.session.model.media = FlayerMediaInfo(title: "Sky Tale", engine: .mpv, renderer: "gpu")
        #expect(!controller.keyContext(in: window).cinemaOnScreen, "playing")
        controller.session.model.phase = .idle
        controller.session.model.media = nil
        prefs.setLocalFeature(.cinema, enabled: false)
        #expect(!controller.keyContext(in: window).cinemaOnScreen)
        #expect(!controller.session.hasCinemaLoaded, "asking never builds the cinema service")
    }

    @Test func escAndTheArrowsGoToTheCinemaPageWhichRegistersItsKeys() throws {
        let (controller, prefs, folder) = try makeController(cinema: true)
        defer { withExtendedLifetime(prefs) {}; try? FileManager.default.removeItem(at: folder) }   // the session holds its preferences weakly
        let window = try #require(controller.window)
        controller.session.presentCinema()
        var received: [CinemaPageKey] = []
        controller.session.cinemaPageKeys = { received.append($0); return true }
        #expect(controller.handleMonitored(try key(53, window: window), in: window) == nil, "Esc taken by the poster")
        #expect(controller.handleMonitored(try key(126, window: window), in: window) == nil, "an arrow sends the focus into the page")
        #expect(received == [.escape, .moveFocusIn(arrowKeyCode: 126)])
        controller.session.ui.keyboardFocus.resetForSnapshot()

        controller.session.cinemaPageKeys = { received.append($0); return false }
        #expect(controller.handleMonitored(try key(53, window: window), in: window) != nil, "Esc nobody took goes on to SwiftUI")
        #expect(controller.handleMonitored(try key(125, window: window), in: window) != nil)
        #expect(controller.handleMonitored(try key(18, flags: .command, window: window), in: window) != nil, "⌘1 reaches the menu")
        #expect(controller.handleMonitored(try key(19, flags: .command, window: window), in: window) != nil, "⌘2 reaches the menu")
        #expect(received.count == 4)
        let count = received.count
        _ = controller.handleMonitored(try key(126, flags: .shift, window: window), in: window)
        #expect(received.count == count, "a modified arrow is not the page's")
    }

    @Test func withTheCinemaSwitchOffTheWindowKeepsTodaysRoutes() throws {
        let (controller, prefs, folder) = try makeController(cinema: false)
        defer { withExtendedLifetime(prefs) {}; try? FileManager.default.removeItem(at: folder) }   // the session holds its preferences weakly
        let window = try #require(controller.window)
        controller.session.presentCinema()
        var asked = false
        controller.session.cinemaPageKeys = { _ in asked = true; return true }
        _ = controller.handleMonitored(try key(126, window: window), in: window)
        #expect(!asked && !controller.keyContext(in: window).cinemaOnScreen)
    }
}
