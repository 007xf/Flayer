import AppKit
import Foundation
import SwiftUI
import Testing
@testable import Flayer

/// Main-window key routing with 键盘导航: focused controls keep Space, Return and the arrows,
/// Tab moves focus, Escape returns the keys to the player and overlays keep their Escape.
@Suite("Flayer keyboard focus routing")
struct FlayerKeyRoutingTests {
    private let space: UInt16 = 49, ret: UInt16 = 36, keypadEnter: UInt16 = 76, tab: UInt16 = 48, esc: UInt16 = 53
    private let left: UInt16 = 123, right: UInt16 = 124, down: UInt16 = 125, up: UInt16 = 126
    /// Arrow events carry these flags; they must still count as bare keys.
    private let arrowFlags: NSEvent.ModifierFlags = [.numericPad, .function]

    private func event(_ keyCode: UInt16, _ flags: NSEvent.ModifierFlags = [], _ characters: String = " ") throws -> NSEvent {
        try #require(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: flags, timestamp: 0, windowNumber: 0, context: nil,
                                      characters: characters, charactersIgnoringModifiers: characters, isARepeat: false, keyCode: keyCode))
    }

    private func route(_ keyCode: UInt16, _ flags: NSEvent.ModifierFlags = [], _ context: FlayerKeyContext) throws -> FlayerKeyRoute {
        let event = try event(keyCode, flags)
        return FlayerKeyRouting.route(keyCode: event.keyCode, flags: event.modifierFlags, context)
    }

    @Test func focusedControlsKeepSpaceReturnAndArrows() throws {
        let focused = FlayerKeyContext(controlFocused: true)
        let idle = FlayerKeyContext()
        for key in [space, ret, keypadEnter] {
            #expect(try route(key, [], focused) == .passThrough, "key \(key) operates the focused control")
            #expect(try route(key, [], idle) == .player, "key \(key) stays a player key without focus")
        }
        for key in [left, right, down, up] {
            #expect(try route(key, arrowFlags, focused) == .passThrough)
            #expect(try route(key, arrowFlags.union(.shift), focused) == .passThrough, "⇧ arrows adjust the focused control too")
            #expect(try route(key, arrowFlags, idle) == .player)
        }
        // Chords keep going to the bindings and the menu, focus or not.
        #expect(try route(40, .command, focused) == .player)
        #expect(try route(space, .command, focused) == .player)
        #expect(try route(left, arrowFlags.union(.option), focused) == .player)
    }

    @Test func tabMovesFocusWithKeyboardNavigationAndStaysABindingOtherwise() throws {
        let navigation = FlayerKeyContext(fullKeyboardAccess: true)
        #expect(try route(tab, [], navigation) == .passThrough, "Tab moves focus even when the classic layout binds it")
        #expect(try route(tab, .shift, navigation) == .passThrough)
        #expect(try route(tab, [], FlayerKeyContext(controlFocused: true)) == .passThrough)
        // Neither keyboard navigation nor a focused control: Tab is OSD信息 under the classic layout.
        #expect(try route(tab, [], FlayerKeyContext()) == .player)
        #expect(try route(tab, .shift, FlayerKeyContext()) == .player)
        #expect(try route(tab, .control, navigation) == .player)
    }

    @Test func escapeClosesOverlaysThenReturnsFocusThenReachesThePlayer() throws {
        // Regression (doc 70 item 18): an overlay's search field has focus and Escape still closes it.
        #expect(try route(esc, [], FlayerKeyContext(overlayActive: true, textEditing: true)) == .closeOverlay)
        #expect(try route(esc, [], FlayerKeyContext(overlayActive: true)) == .closeOverlay)
        // An input method is composing: Escape cancels the composition, not the overlay.
        #expect(try route(esc, [], FlayerKeyContext(overlayActive: true, textEditing: true, markedText: true)) == .passThrough)
        #expect(try route(esc, [], FlayerKeyContext(textEditing: true)) == .passThrough)
        #expect(try route(esc, [], FlayerKeyContext(controlFocused: true)) == .resignControlFocus)
        #expect(try route(esc, [], FlayerKeyContext(controlFocused: true, fullKeyboardAccess: true)) == .resignControlFocus)
        #expect(try route(esc, [], FlayerKeyContext()) == .player, "full screen / mini mode exit")
    }

    @Test func overlaysAndTextEditingReceiveEverythingElse() throws {
        let overlay = FlayerKeyContext(overlayActive: true)
        for key in [space, ret, tab, left, 40] { #expect(try route(key, [], overlay) == .passThrough) }
        #expect(try route(40, .command, overlay) == .passThrough)
        let typing = FlayerKeyContext(textEditing: true)
        for key in [space, ret, tab, left, 1] { #expect(try route(key, [], typing) == .passThrough) }
    }

    @Test func capsLockDoesNotTurnKeysIntoChords() throws {
        let navigation = FlayerKeyContext(fullKeyboardAccess: true)
        let focused = FlayerKeyContext(controlFocused: true)
        // Regression: with Caps Lock on, Tab went to the classic-layout binding instead of moving focus.
        #expect(try route(tab, .capsLock, navigation) == .passThrough)
        #expect(try route(tab, [.capsLock, .shift], navigation) == .passThrough)
        #expect(try route(space, .capsLock, focused) == .passThrough)
        #expect(try route(left, arrowFlags.union(.capsLock), focused) == .passThrough)
        #expect(try route(tab, [.capsLock, .control], navigation) == .player, "a real chord stays a chord")
        #expect(FlayerKeyRouting.chordModifiers([.capsLock, .numericPad, .function, .shift]) == .shift)
        #expect(FlayerKeyRouting.chordModifiers([.capsLock, .command]) == .command)
    }

    @Test func bareNavigationChordsAreFlaggedInTheRecorder() {
        #expect(FlayerKeyChord(key: "tab").overlapsKeyboardNavigation)
        #expect(FlayerKeyChord(key: "tab", shift: true).overlapsKeyboardNavigation)
        #expect(FlayerKeyChord(key: "space").overlapsKeyboardNavigation)
        #expect(FlayerKeyChord(key: "return").overlapsKeyboardNavigation)
        #expect(FlayerKeyChord(key: "left").overlapsKeyboardNavigation)
        #expect(FlayerKeyChord(key: "down", shift: true).overlapsKeyboardNavigation)
        #expect(!FlayerKeyChord(key: "left", command: true).overlapsKeyboardNavigation)
        #expect(!FlayerKeyChord(key: "space", option: true).overlapsKeyboardNavigation)
        #expect(!FlayerKeyChord(key: "k").overlapsKeyboardNavigation)
        #expect(!FlayerKeyChord(key: "pageup").overlapsKeyboardNavigation)
    }

    @Test func driveBrowserPageHostRoutesBareNavigationAndEscapeToBrowserAndLeavesClassicChordsOffScreen() throws {
        let backspace: UInt16 = 51
        let browser = FlayerKeyContext(driveBrowserOnScreen: true)
        let offScreen = FlayerKeyContext(driveBrowserOnScreen: false)

        for key in [left, right, down, up] {
            #expect(try route(key, arrowFlags, browser) == .passThrough)
            #expect(try route(key, arrowFlags.union(.shift), browser) == .passThrough)
            #expect(try route(key, arrowFlags, offScreen) == .player)
        }
        for key in [ret, keypadEnter, backspace] {
            #expect(try route(key, [], browser) == .passThrough)
            #expect(try route(key, [], offScreen) == .player)
        }
        #expect(try route(esc, [], browser) == .passThrough)
        #expect(try route(esc, [], FlayerKeyContext(controlFocused: true, driveBrowserOnScreen: true)) == .passThrough)
        #expect(try route(esc, [], FlayerKeyContext(controlFocused: true, driveBrowserOnScreen: false)) == .resignControlFocus)
        #expect(try route(esc, [], FlayerKeyContext(overlayActive: true, driveBrowserOnScreen: true)) == .closeOverlay)
        // Classic chords keep working when the drive browser is not on screen, and non-browser chords stay player chords.
        for code in [UInt16(18), 19, 15] {
            #expect(try route(code, .command, browser) == .passThrough)
            #expect(try route(code, .command, offScreen) == .player)
        }
        #expect(try route(40, .command, browser) == .player)
        #expect(try route(space, [], browser) == .player)
    }
}

@Suite("Flayer keyboard focus tracker")
struct FlayerKeyboardFocusTrackerTests {
    @Test func setUnsetAndClear() {
        let tracker = FlayerKeyboardFocus()
        let a = UUID(), b = UUID()
        #expect(!tracker.isActive)
        tracker.set(a, focused: true)
        tracker.set(b, focused: true)
        #expect(tracker.isActive && tracker.owners == [a, b])
        tracker.set(a, focused: false)
        #expect(tracker.isActive && tracker.owners == [b])
        tracker.set(a, focused: false)
        #expect(tracker.owners == [b], "unsetting twice is harmless")
        tracker.clear()
        #expect(!tracker.isActive && tracker.owners.isEmpty)
    }

    @Test func scopedTrackerForwardsAndReportsItsOwnState() {
        let window = FlayerKeyboardFocus()
        let scope = FlayerKeyboardFocus()
        scope.parent = window
        var changes: [Bool] = []
        scope.onChange = { changes.append($0) }
        let mute = UUID(), slider = UUID()
        scope.set(mute, focused: true)
        #expect(window.isActive && scope.isActive)
        // Focus moves from the mute button to the slider inside the same group.
        scope.set(slider, focused: true)
        scope.set(mute, focused: false)
        scope.set(slider, focused: false)
        #expect(!window.isActive && !scope.isActive)
        #expect(changes == [true, false], "the group reports entering and leaving once each")
        window.clear()
        #expect(changes == [true, false])
    }

    @Test func autoHideWaitsWhileAControlHasKeyboardFocus() {
        #expect(FlayerUIState.shouldAutoHide(autoHide: true, playing: true, pointerInside: false, overlay: .none, keyboardFocused: false))
        #expect(!FlayerUIState.shouldAutoHide(autoHide: true, playing: true, pointerInside: false, overlay: .none, keyboardFocused: true))
        #expect(!FlayerUIState.shouldAutoHide(autoHide: true, playing: true, pointerInside: true, overlay: .none, keyboardFocused: false))
        #expect(!FlayerUIState.shouldAutoHide(autoHide: true, playing: true, pointerInside: false, overlay: .palette, keyboardFocused: false))
        #expect(!FlayerUIState.shouldAutoHide(autoHide: true, playing: false, pointerInside: false, overlay: .none, keyboardFocused: false))
        #expect(!FlayerUIState.shouldAutoHide(autoHide: false, playing: true, pointerInside: false, overlay: .none, keyboardFocused: false))
    }
}

@Suite("Flayer keyboard focus in the player window", .serialized)
@MainActor struct FlayerKeyboardFocusWindowTests {
    private func makeController() throws -> (FlayerWindowController, PlaybackCoordinator, URL) {
        _ = NSApplication.shared
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("Flayer-focus-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let c = PlaybackCoordinator(configuration: .init(softwareRendering: true, audioEnabled: false, persistHistory: false),
            playlist: PlaylistStore(fileURL: folder.appendingPathComponent("playlist.json")),
            library: MediaLibrary(databaseURL: folder.appendingPathComponent("library.sqlite")))
        return (FlayerWindowController(session: FlayerSession(controller: c)), c, folder)
    }

    @Test func resignControlFocusClearsTheTrackerAndRestoresTheChromeResponder() async throws {
        let (controller, c, folder) = try makeController()
        defer { try? FileManager.default.removeItem(at: folder) }
        let window = try #require(controller.window)
        let ui = controller.session.ui
        ui.keyboardFocus.set(UUID(), focused: true)
        #expect(!controller.keyContext(in: window).controlFocused, "focus the mouse put on a control does not hold the keys")
        controller.noteFocusMove(try #require(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: window.windowNumber,
                                                              context: nil, characters: "\t", charactersIgnoringModifiers: "\t", isARepeat: false, keyCode: 48)))
        #expect(controller.keyContext(in: window).controlFocused, "focus moved with Tab marks a focused control")
        let space = try #require(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: window.windowNumber,
                                                  context: nil, characters: " ", charactersIgnoringModifiers: " ", isARepeat: false, keyCode: 49))
        #expect(FlayerKeyRouting.route(keyCode: space.keyCode, flags: space.modifierFlags, controller.keyContext(in: window)) == .passThrough)

        controller.perform(.resignControlFocus)
        #expect(!ui.keyboardFocus.isActive)
        #expect(window.firstResponder is FlayerChromeHostingView, "keys go back to the chrome hosting view")
        #expect(!controller.keyContext(in: window).controlFocused)
        #expect(FlayerKeyRouting.route(keyCode: space.keyCode, flags: space.modifierFlags, controller.keyContext(in: window)) == .player)
        await c.shutdown(); c.library.close()
    }

    /// With 键盘导航 on AppKit also makes a clicked switch or pop-up menu first responder; only focus
    /// that Tab moved there takes Space, Return and the arrows from the player.
    @Test func aClickedAppKitControlLeavesThePlayerKeysAlone() async throws {
        let (controller, c, folder) = try makeController()
        defer { try? FileManager.default.removeItem(at: folder) }
        let window = try #require(controller.window)
        let control = FocusableControl(frame: NSRect(x: 0, y: 0, width: 40, height: 20))
        window.contentView?.addSubview(control)
        let click = try #require(NSEvent.mouseEvent(with: .leftMouseDown, location: .zero, modifierFlags: [], timestamp: 0,
                                                    windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1))
        let tab = try #require(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: window.windowNumber,
                                                context: nil, characters: "\t", charactersIgnoringModifiers: "\t", isARepeat: false, keyCode: 48))
        func spaceRoute(_ fullKeyboardAccess: Bool = true) -> FlayerKeyRoute {
            FlayerKeyRouting.route(keyCode: 49, flags: [], controller.keyContext(in: window, fullKeyboardAccess: fullKeyboardAccess))
        }

        controller.noteFocusMove(click)
        #expect(window.makeFirstResponder(control))
        #expect(!controller.keyContext(in: window, fullKeyboardAccess: true).controlFocused, "focus from a click is not keyboard focus")
        #expect(spaceRoute() == .player)

        controller.noteFocusMove(tab)
        #expect(controller.keyContext(in: window, fullKeyboardAccess: true).controlFocused)
        #expect(spaceRoute() == .passThrough, "Space operates the control Tab reached")
        #expect(spaceRoute(false) == .player, "without keyboard navigation an AppKit control never holds the keys")

        // A click elsewhere hands the keys back although AppKit leaves the control first responder.
        controller.noteFocusMove(click)
        #expect(window.firstResponder === control)
        #expect(spaceRoute() == .player)

        controller.noteFocusMove(tab)
        controller.perform(.resignControlFocus)
        #expect(!controller.focusMovedByKeyboard)
        #expect(window.firstResponder is FlayerChromeHostingView)
        await c.shutdown(); c.library.close()
    }

    private func keyEvent(_ window: NSWindow, _ code: UInt16, repeating: Bool = false, up: Bool = false, flags: NSEvent.ModifierFlags = []) throws -> NSEvent {
        try #require(NSEvent.keyEvent(with: up ? .keyUp : .keyDown, location: .zero, modifierFlags: flags, timestamp: 0, windowNumber: window.windowNumber,
                                      context: nil, characters: " ", charactersIgnoringModifiers: " ", isARepeat: repeating, keyCode: code))
    }

    private func clickEvent(_ window: NSWindow) throws -> NSEvent {
        try #require(NSEvent.mouseEvent(with: .leftMouseDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: window.windowNumber,
                                        context: nil, eventNumber: 0, clickCount: 1, pressure: 1))
    }

    /// A control the mouse clicked (SwiftUI reports its focus to the tracker) must not take Space and the arrows from the player;
    /// a control Tab reached keeps them; a text field keeps its typing.
    @Test func aClickedControlLeavesSpaceAndTheArrowsToThePlayerATabbedOneKeepsThem() async throws {
        let (controller, c, folder) = try makeController()
        defer { try? FileManager.default.removeItem(at: folder) }
        let window = try #require(controller.window)
        controller.session.customBinding = { _ in nil }
        let ui = controller.session.ui
        let space = try keyEvent(window, 49), right = try keyEvent(window, 124, flags: [.numericPad, .function])
        let tab = try keyEvent(window, 48)

        // Clicked: the tracker has the button, the keys stay the player's.
        controller.noteFocusMove(try clickEvent(window))
        ui.keyboardFocus.set(UUID(), focused: true)
        #expect(ui.keyboardFocus.isActive && !ui.keyboardFocus.holdsKeys)
        #expect(FlayerKeyRouting.route(keyCode: 49, flags: [], controller.keyContext(in: window)) == .player)
        #expect(controller.handleMonitored(space, in: window) == nil, "Space is consumed by the player")
        #expect(FlayerUIState.shouldAutoHide(autoHide: true, playing: true, pointerInside: false, overlay: .none, keyboardFocused: ui.keyboardFocus.holdsKeys),
                "a clicked control does not hold the chrome up either")
        #expect(controller.handleMonitored(right, in: window) == nil, "→ is consumed by the hold machine (the player)")
        controller.holdSeek.cancel(.focusLost)

        // Tab-focused: Space and the arrows go to the control.
        controller.noteFocusMove(tab)
        #expect(ui.keyboardFocus.holdsKeys)
        #expect(FlayerKeyRouting.route(keyCode: 49, flags: [], controller.keyContext(in: window)) == .passThrough)
        #expect(controller.handleMonitored(space, in: window) === space, "Space reaches the focused control")
        #expect(controller.handleMonitored(right, in: window) === right, "→ reaches the focused control, the hold machine is not entered")
        #expect(!controller.holdSeek.machine.isActive)

        // A click gives the keys back although the control is still focused.
        controller.noteFocusMove(try clickEvent(window))
        #expect(controller.handleMonitored(space, in: window) == nil)
        await c.shutdown(); c.library.close()
    }

    @Test func aTextFieldKeepsItsKeys() async throws {
        let (controller, c, folder) = try makeController()
        defer { try? FileManager.default.removeItem(at: folder) }
        let window = try #require(controller.window)
        let field = NSTextView(frame: NSRect(x: 0, y: 0, width: 80, height: 20))
        window.contentView?.addSubview(field)
        #expect(window.makeFirstResponder(field))
        let space = try keyEvent(window, 49), right = try keyEvent(window, 124, flags: [.numericPad, .function])
        #expect(controller.keyContext(in: window).textEditing)
        #expect(controller.handleMonitored(space, in: window) === space)
        #expect(controller.handleMonitored(right, in: window) === right)
        #expect(!controller.holdSeek.machine.isActive)
        await c.shutdown(); c.library.close()
    }

    /// A held Space repeats: the repeats must not toggle again.
    @Test func aHeldSpaceTogglesOnceNotOncePerRepeat() async throws {
        let (controller, c, folder) = try makeController()
        defer { try? FileManager.default.removeItem(at: folder) }
        let window = try #require(controller.window)
        controller.session.customBinding = { _ in nil }
        c.model.media = .init(title: "Fixture", isLive: false, engine: .mpv, renderer: "Fixture")
        c.model.phase = .playing
        c.play()
        #expect(c.webQuality.playsAfterSwitch)
        #expect(controller.handleKey(try keyEvent(window, 49)))
        #expect(!c.webQuality.playsAfterSwitch, "the press paused")
        c.model.phase = .paused   // the engine followed; a repeat that toggled would now play again
        #expect(controller.handleKey(try keyEvent(window, 49, repeating: true)), "the repeat is consumed")
        #expect(controller.handleKey(try keyEvent(window, 49, repeating: true)))
        #expect(!c.webQuality.playsAfterSwitch, "repeats do not toggle again")
        #expect(controller.handleKey(try keyEvent(window, 49)), "the next press toggles")
        #expect(c.webQuality.playsAfterSwitch)
        await c.shutdown(); c.library.close()
    }

    /// When an overlay or sheet closes the keys come back to the player: the field editor of its text field no longer owns them.
    @Test func closingAnOverlayGivesTheKeysBackToThePlayer() async throws {
        let (controller, c, folder) = try makeController()
        defer { try? FileManager.default.removeItem(at: folder) }
        let window = try #require(controller.window)
        let ui = controller.session.ui
        ui.overlay = .openURL
        controller.applyKeyOwnership()
        let field = NSTextView(frame: NSRect(x: 0, y: 0, width: 80, height: 20))
        window.contentView?.addSubview(field)
        #expect(window.makeFirstResponder(field))
        #expect(controller.keyContext(in: window).textEditing)
        ui.overlay = .none
        controller.applyKeyOwnership()
        #expect(window.firstResponder is FlayerChromeHostingView)
        #expect(!controller.keyContext(in: window).textEditing)
        #expect(FlayerKeyRouting.route(keyCode: 49, flags: [], controller.keyContext(in: window)) == .player)
        await c.shutdown(); c.library.close()
    }

    @Test func anOverlayOpeningEndsAPressedArrow() async throws {
        let (controller, c, folder) = try makeController()
        defer { try? FileManager.default.removeItem(at: folder) }
        let window = try #require(controller.window)
        controller.session.customBinding = { _ in nil }
        #expect(controller.handleMonitored(try keyEvent(window, 124, flags: [.numericPad, .function]), in: window) == nil)
        #expect(controller.holdSeek.machine.isPending)
        controller.session.ui.overlay = .palette
        controller.applyKeyOwnership()
        #expect(!controller.holdSeek.machine.isActive)
        controller.session.ui.overlay = .none
        controller.applyKeyOwnership()
        await c.shutdown(); c.library.close()
    }

    /// The classic layout (and any custom Space binding) reaches play/pause through the binding, not the built-in branch.
    @Test func aHeldSpaceBoundToPlayPauseTogglesOnceNotOncePerRepeat() async throws {
        let (controller, c, folder) = try makeController()
        defer { try? FileManager.default.removeItem(at: folder) }
        let window = try #require(controller.window)
        let catalog = try #require(c.commandRuntime?.catalog)
        let toggle = try #require(catalog.records.first { $0.action?.name == "togglePlay" })
        controller.session.customBinding = { $0.keyCode == 49 ? FlayerCommandID(rawValue: toggle.id) : nil }
        c.model.media = .init(title: "Fixture", isLive: false, engine: .mpv, renderer: "Fixture")
        c.model.phase = .playing
        c.play()
        #expect(controller.session.isPlayPauseToggle(FlayerCommandID(rawValue: toggle.id)))
        #expect(c.webQuality.playsAfterSwitch)
        #expect(controller.handleKey(try keyEvent(window, 49)))
        #expect(!c.webQuality.playsAfterSwitch, "the press paused")
        c.model.phase = .paused   // the engine followed; a repeat that toggled would now play again
        #expect(controller.handleKey(try keyEvent(window, 49, repeating: true)), "the repeat is consumed")
        #expect(controller.handleKey(try keyEvent(window, 49, repeating: true)))
        #expect(!c.webQuality.playsAfterSwitch, "repeats do not toggle again through the binding")
        #expect(controller.handleKey(try keyEvent(window, 49)), "the next press toggles")
        #expect(c.webQuality.playsAfterSwitch)
        await c.shutdown(); c.library.close()
    }

    /// A hold running in the window (the coordinator may refuse it; the machine is what must end).
    private func startHold(_ controller: FlayerWindowController, _ window: NSWindow) throws -> ManualHoldClock {
        let clock = ManualHoldClock()
        controller.holdSeek = FlayerHoldSeekDriver(session: controller.session, environment: clock.environment)
        controller.session.customBinding = { _ in nil }
        #expect(controller.handleMonitored(try keyEvent(window, 124, flags: [.numericPad, .function]), in: window) == nil)
        clock.advance(by: FlayerHoldSeekMachine.holdDelay)
        #expect(controller.holdSeek.machine.isHolding)
        return clock
    }

    @Test func theWindowLosingKeyEndsARunningHold() async throws {
        let (controller, c, folder) = try makeController()
        defer { try? FileManager.default.removeItem(at: folder) }
        let window = try #require(controller.window)
        _ = try startHold(controller, window)
        controller.windowDidResignKey(Notification(name: NSWindow.didResignKeyNotification, object: window))
        #expect(!controller.holdSeek.machine.isActive)
        await c.shutdown(); c.library.close()
    }

    @Test(arguments: ["source", "mini", "fullscreen"])
    func aSourceMiniOrFullscreenChangeEndsARunningHold(_ change: String) async throws {
        let (controller, c, folder) = try makeController()
        defer { try? FileManager.default.removeItem(at: folder) }
        let window = try #require(controller.window)
        let ui = controller.session.ui
        controller.applyKeyOwnership()   // records the current context
        _ = try startHold(controller, window)
        controller.applyKeyOwnership()
        #expect(controller.holdSeek.machine.isHolding, "nothing changed: the hold goes on")
        switch change {
        case "source": c.model.media = .init(title: "Other", sourceURL: URL(fileURLWithPath: "/tmp/other.mkv"), isLive: false, engine: .mpv, renderer: "Fixture")
        case "mini": ui.isMiniMode = true
        default: ui.isFullscreen = true
        }
        controller.applyKeyOwnership()
        #expect(!controller.holdSeek.machine.isActive, "\(change) change ends the hold")
        await c.shutdown(); c.library.close()
    }

    /// A menu or a click can take the key-up of the held arrow while the window stays key: the hold must still end.
    @Test(arguments: ["leftClick", "rightClick", "menu"])
    func aClickOrAMenuOpeningEndsARunningHold(_ cause: String) async throws {
        let (controller, c, folder) = try makeController()
        defer { try? FileManager.default.removeItem(at: folder) }
        let window = try #require(controller.window)
        _ = try startHold(controller, window)
        switch cause {
        case "leftClick": controller.handleMouseDown(try clickEvent(window))
        case "rightClick":
            controller.handleMouseDown(try #require(NSEvent.mouseEvent(with: .rightMouseDown, location: .zero, modifierFlags: [], timestamp: 0,
                                                                       windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1)))
        default: NotificationCenter.default.post(name: NSMenu.didBeginTrackingNotification, object: NSMenu())
        }
        #expect(!controller.holdSeek.machine.isActive, "\(cause) ends the hold")
        await c.shutdown(); c.library.close()
    }

    /// With VoiceOver on, focus follows its cursor without a Tab press: the control keeps the keys.
    @Test func aVoiceOverFocusedControlKeepsTheKeys() async throws {
        let (controller, c, folder) = try makeController()
        defer { try? FileManager.default.removeItem(at: folder) }
        let window = try #require(controller.window)
        let probe = FlayerKeyboardFocus.voiceOverEnabled
        defer { FlayerKeyboardFocus.voiceOverEnabled = probe }
        FlayerKeyboardFocus.voiceOverEnabled = { false }
        controller.noteFocusMove(try clickEvent(window))
        controller.session.ui.keyboardFocus.set(UUID(), focused: true)
        #expect(!controller.keyContext(in: window).controlFocused)
        FlayerKeyboardFocus.voiceOverEnabled = { true }
        #expect(controller.keyContext(in: window).controlFocused)
        #expect(FlayerKeyRouting.route(keyCode: 49, flags: [], controller.keyContext(in: window)) == .passThrough)
        await c.shutdown(); c.library.close()
    }

    @Test func theHideIsScheduledAgainWhenPlaybackStartsRunning() {
        #expect(FlayerUIState.shouldRescheduleHide(wasRunning: false, isRunning: true))
        #expect(!FlayerUIState.shouldRescheduleHide(wasRunning: true, isRunning: true))
        #expect(!FlayerUIState.shouldRescheduleHide(wasRunning: true, isRunning: false))
        #expect(!FlayerUIState.shouldRescheduleHide(wasRunning: false, isRunning: false))
    }

    @Test func capsLockStillReachesTheBuiltInKeys() async throws {
        let (controller, c, folder) = try makeController()
        defer { try? FileManager.default.removeItem(at: folder) }
        let window = try #require(controller.window)
        controller.session.customBinding = { _ in nil }
        let ui = controller.session.ui
        func key(_ code: UInt16, _ flags: NSEvent.ModifierFlags, _ characters: String) throws -> NSEvent {
            try #require(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: flags, timestamp: 0, windowNumber: window.windowNumber,
                                          context: nil, characters: characters, charactersIgnoringModifiers: characters, isARepeat: false, keyCode: code))
        }
        // The inspector opens only while something is playing (it has nothing to show on the home screen).
        controller.session.model.phase = .playing
        controller.session.model.media = FlayerMediaInfo(title: "t", engine: .mpv, renderer: "gpu")
        let visible = ui.inspectorVisible
        #expect(controller.handleKey(try key(34, .capsLock, "I")), "I toggles the inspector with Caps Lock on")
        #expect(ui.inspectorVisible != visible)
        #expect(controller.handleKey(try key(34, [.capsLock, .shift], "I")))
        #expect(ui.inspectorVisible == visible)
        #expect(controller.handleKey(try key(123, [.numericPad, .function, .shift], "\u{F702}")), "⇧← is the long seek")
        #expect(!controller.handleKey(try key(34, [.capsLock, .command], "i")), "chords are not built-in keys")
        await c.shutdown(); c.library.close()
    }

    @Test func overlayStateFeedsTheKeyContext() async throws {
        let (controller, c, folder) = try makeController()
        defer { try? FileManager.default.removeItem(at: folder) }
        let window = try #require(controller.window)
        #expect(!controller.keyContext(in: window).overlayActive)
        controller.session.ui.overlay = .palette
        #expect(controller.keyContext(in: window).overlayActive)
        #expect(FlayerKeyRouting.route(keyCode: 53, flags: [], controller.keyContext(in: window)) == .closeOverlay)
        controller.session.ui.overlay = .none
        await c.shutdown(); c.library.close()
    }

    @Test(arguments: [DriveBrowserHost.page, DriveBrowserHost.overlay])
    func driveBrowserDoubleClickInBothHostsClosesDetailAndPlays(_ host: DriveBrowserHost) async throws {
        let (controller, c, folder) = try makeController()
        defer { try? FileManager.default.removeItem(at: folder) }
        let window = try #require(controller.window)
        let fileA = folder.appendingPathComponent("Deep Sea S01E01.mp4")
        let fileB = folder.appendingPathComponent("Deep Sea S01E02.mp4")
        let entries = [
            NetworkShareEntry(url: fileA, name: "Deep Sea S01E01.mp4", kind: .media, size: 100, modified: nil),
            NetworkShareEntry(url: fileB, name: "Deep Sea S01E02.mp4", kind: .media, size: 100, modified: nil),
        ]
        var opened: [FlayerOpenRequest] = []
        var now = Date(timeIntervalSince1970: 1_000)
        let env = NASBrowserEnvironment(
            mounter: NetFSShareMounter(), playlist: c.playlist, open: { opened.append($0) }, openItem: { _, _ in }, loadSubtitle: { _ in },
            makeClient: { MediaServerClient(account: $0, tokens: MemoryMediaServerTokenStore(), deviceID: "test") },
            probe: { _ in throw CancellationError() }, dismiss: {}, mountedVolumes: { [] }, drives: { [] })
        let browser = NASBrowserState(environment: env, services: .fakes())
        browser.openDetail = { [weak browser] entry in browser?.showDetail(entry) }
        browser.doubleClickClock = { now }
        browser.doubleClickInterval = { 0.5 }
        browser.seedForSnapshot(selection: .volume(folder), path: [.init(title: "Vol", target: .folder(folder))], files: entries)
        controller.session.driveBrowser = browser

        if host == .page {
            controller.session.ui.navigation.select(.drives)
            controller.session.ui.overlay = .none
        } else {
            c.model.media = .init(title: "Playing", isLive: false, engine: .mpv, renderer: "Fixture")
            c.model.phase = .playing
            controller.session.ui.overlay = .nasBrowser
        }

        func mouse(_ count: Int, type: NSEvent.EventType = .leftMouseDown) throws -> NSEvent {
            try #require(NSEvent.mouseEvent(with: type, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: window.windowNumber,
                                            context: nil, eventNumber: 0, clickCount: count, pressure: 1))
        }

        // First real click: mouse-down passes through to the tile, which opens detail and arms double-click.
        #expect(!controller.handleMouseDown(try mouse(1)))
        browser.click(entries[1], command: false, shift: false, clickCount: 1, in: entries, mediaIsOpen: host == .overlay, fromMouse: true)
        #expect(browser.detail?.entry == entries[1])
        #expect(browser.armedDoubleClick?.entry == entries[1])

        // Second real click within double-click interval: consumed by the window, closes detail, plays the entry.
        now = now.addingTimeInterval(0.2)
        #expect(controller.handleMouseDown(try mouse(2)))
        #expect(browser.detail == nil && browser.armedDoubleClick == nil)
        #expect(opened.count == 1)
        if case .url(let url)? = opened.first?.source { #expect(url == fileB) } else { Issue.record("expected url open") }
        #expect(!controller.handleMouseDown(try mouse(2)), "a third click is not consumed")
        #expect(opened.count == 1)

        // Second click after interval elapsed disarms and does not play.
        browser.click(entries[0], command: false, shift: false, clickCount: 1, in: entries, mediaIsOpen: host == .overlay, fromMouse: true)
        #expect(browser.armedDoubleClick != nil)
        now = now.addingTimeInterval(1.0)
        #expect(!controller.handleMouseDown(try mouse(2)))
        #expect(browser.armedDoubleClick == nil && browser.detail?.entry == entries[0] && opened.count == 1)
        browser.closeDetail()

        // Right-click disarms.
        browser.click(entries[0], command: false, shift: false, clickCount: 1, in: entries, mediaIsOpen: host == .overlay, fromMouse: true)
        #expect(!controller.handleMouseDown(try mouse(1, type: .rightMouseDown)))
        #expect(browser.armedDoubleClick == nil)
        #expect(!controller.handleMouseDown(try mouse(2)))
        #expect(opened.count == 1)
        browser.closeDetail()

        // Key-down disarms.
        browser.click(entries[0], command: false, shift: false, clickCount: 1, in: entries, mediaIsOpen: host == .overlay, fromMouse: true)
        _ = controller.handleMonitored(try keyEvent(window, 0), in: window)
        #expect(browser.armedDoubleClick == nil)
        #expect(!controller.handleMouseDown(try mouse(2)))
        #expect(opened.count == 1)
        browser.closeDetail()

        // Keyboard open (fromMouse == false) never arms.
        browser.click(entries[0], command: false, shift: false, clickCount: 1, in: entries, mediaIsOpen: host == .overlay, fromMouse: false)
        #expect(browser.detail?.entry == entries[0] && browser.armedDoubleClick == nil)
        #expect(!controller.handleMouseDown(try mouse(2)))
        #expect(opened.count == 1)

        await c.shutdown(); c.library.close()
    }

    @Test func driveBrowserEscapeArrowsAndBackspaceGoThroughWindowMonitorRespectingTextEditing() async throws {
        let (controller, c, folder) = try makeController()
        defer { try? FileManager.default.removeItem(at: folder) }
        let window = try #require(controller.window)
        controller.session.customBinding = { _ in nil }
        let fileA = folder.appendingPathComponent("A.mp4")
        let entries = [NetworkShareEntry(url: fileA, name: "A.mp4", kind: .media, size: 100, modified: nil)]
        let env = NASBrowserEnvironment(
            mounter: NetFSShareMounter(), playlist: c.playlist, open: { _ in }, openItem: { _, _ in }, loadSubtitle: { _ in },
            makeClient: { MediaServerClient(account: $0, tokens: MemoryMediaServerTokenStore(), deviceID: "test") },
            probe: { _ in throw CancellationError() }, dismiss: {}, mountedVolumes: { [] }, drives: { [] })
        let browser = NASBrowserState(environment: env, services: .fakes())
        browser.seedForSnapshot(selection: .volume(folder),
                                path: [.init(title: "Vol", target: .folder(folder)),
                                       .init(title: "Sub", target: .folder(folder.appendingPathComponent("Sub")))],
                                files: entries, filter: "a", selected: [fileA])
        controller.session.driveBrowser = browser
        controller.session.ui.navigation.select(.drives)

        // Page host Escape order: filter -> selection -> nothing (passes through).
        #expect(controller.handleMonitored(try keyEvent(window, 53), in: window) == nil)
        #expect(browser.filter.isEmpty && !browser.itemSelection.isEmpty)
        #expect(controller.handleMonitored(try keyEvent(window, 53), in: window) == nil)
        #expect(browser.itemSelection.isEmpty)
        let esc3 = try keyEvent(window, 53)
        #expect(controller.handleMonitored(esc3, in: window) === esc3)

        // Overlay host Escape order: filter -> selection -> close overlay.
        browser.filter = "a"
        browser.selectAll(in: entries)
        controller.session.ui.overlay = .nasBrowser
        #expect(controller.handleMonitored(try keyEvent(window, 53), in: window) == nil)
        #expect(browser.filter.isEmpty && !browser.itemSelection.isEmpty && controller.session.ui.overlay == .nasBrowser)
        #expect(controller.handleMonitored(try keyEvent(window, 53), in: window) == nil)
        #expect(browser.itemSelection.isEmpty && controller.session.ui.overlay == .nasBrowser)
        #expect(controller.handleMonitored(try keyEvent(window, 53), in: window) == nil)
        #expect(controller.session.ui.overlay == .none)

        // Page host bare arrow after a mouse click starts focus without entering holdSeek.
        controller.handleMouseDown(try clickEvent(window))
        let beforeFocusReq = browser.focusStartRequest
        let down = try keyEvent(window, 125, flags: [.numericPad, .function])
        #expect(controller.handleMonitored(down, in: window) == nil)
        #expect(browser.focusStartRequest == beforeFocusReq + 1)
        #expect(!controller.holdSeek.machine.isActive)

        // Backspace in a text field passes through without navigating up.
        let field = NSTextView(frame: NSRect(x: 0, y: 0, width: 80, height: 20))
        window.contentView?.addSubview(field)
        #expect(window.makeFirstResponder(field))
        let bs = try keyEvent(window, 51)
        #expect(controller.handleMonitored(bs, in: window) === bs)
        #expect(browser.path.count == 2, "text editing keeps Backspace")

        // Backspace outside text editing goes up one level.
        controller.resignControlFocus()
        browser.hasKeyboardItemFocus = false
        #expect(controller.handleMonitored(try keyEvent(window, 51), in: window) == nil)
        #expect(browser.path.count == 1)

        // Drive menu items require the player window to be key when another window is key.
        let other = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 100, height: 100), styleMask: [.titled], backing: .buffered, defer: false)
        #expect(!FlayerMenuBuilder.mainWindowAcceptsDriveMenu(keyWindow: other))
        #expect(FlayerMenuBuilder.mainWindowAcceptsDriveMenu(keyWindow: window))
        #expect(FlayerMenuBuilder.mainWindowAcceptsDriveMenu(keyWindow: nil))

        await c.shutdown(); c.library.close()
    }

    @Test func drivePageEscapeLeavesFullscreenAndMiniModeOnlyWhenNothingToClear() async throws {
        let (controller, c, folder) = try makeController()
        defer { try? FileManager.default.removeItem(at: folder) }
        let window = try #require(controller.window)
        controller.session.customBinding = { _ in nil }
        var fullscreenToggleCount = 0
        controller.fullscreenToggler = { _ in
            fullscreenToggleCount += 1
            controller.session.ui.isFullscreen.toggle()
        }
        let fileA = folder.appendingPathComponent("A.mp4")
        let entries = [NetworkShareEntry(url: fileA, name: "A.mp4", kind: .media, size: 100, modified: nil)]
        let env = NASBrowserEnvironment(
            mounter: NetFSShareMounter(), playlist: c.playlist, open: { _ in }, openItem: { _, _ in }, loadSubtitle: { _ in },
            makeClient: { MediaServerClient(account: $0, tokens: MemoryMediaServerTokenStore(), deviceID: "test") },
            probe: { _ in throw CancellationError() }, dismiss: {}, mountedVolumes: { [] }, drives: { [] })
        let browser = NASBrowserState(environment: env, services: .fakes())
        browser.seedForSnapshot(selection: .volume(folder),
                                path: [.init(title: "Vol", target: .folder(folder))],
                                files: entries, filter: "a", selected: [fileA])
        browser.isFilterFieldOpen = true
        controller.session.driveBrowser = browser
        controller.session.ui.navigation.select(.drives)
        controller.session.ui.isFullscreen = true

        // Filter clears first (and closes the compact filter field), then selection; neither leaves full screen.
        #expect(controller.handleMonitored(try keyEvent(window, 53), in: window) == nil)
        #expect(browser.filter.isEmpty && !browser.isFilterFieldOpen && controller.session.ui.isFullscreen && fullscreenToggleCount == 0)
        #expect(controller.handleMonitored(try keyEvent(window, 53), in: window) == nil)
        #expect(browser.itemSelection.isEmpty && controller.session.ui.isFullscreen && fullscreenToggleCount == 0)

        // An open empty compact filter field also closes on Esc via the window monitor without leaving full screen.
        browser.isFilterFieldOpen = true
        #expect(controller.handleMonitored(try keyEvent(window, 53), in: window) == nil)
        #expect(!browser.isFilterFieldOpen && controller.session.ui.isFullscreen && fullscreenToggleCount == 0)

        // With detail level open, Esc goes back one level (closes detail) and does not leave full screen.
        browser.showDetail(entries[0])
        #expect(browser.detail != nil)
        #expect(controller.handleMonitored(try keyEvent(window, 53), in: window) == nil)
        #expect(browser.detail == nil && controller.session.ui.isFullscreen && fullscreenToggleCount == 0)

        // With nothing left to clear (no filter, no selection, no detail), Esc leaves full screen.
        #expect(controller.handleMonitored(try keyEvent(window, 53), in: window) == nil)
        #expect(!controller.session.ui.isFullscreen && fullscreenToggleCount == 1)

        // Same for mini mode.
        controller.session.ui.isMiniMode = true
        #expect(controller.handleMonitored(try keyEvent(window, 53), in: window) == nil)
        #expect(!controller.session.ui.isMiniMode)

        // In the overlay host, Esc closes an open detail page before closing the overlay panel.
        c.model.media = .init(title: "Playing", isLive: false, engine: .mpv, renderer: "Fixture")
        c.model.phase = .playing
        controller.session.ui.overlay = .nasBrowser
        browser.showDetail(entries[0])
        #expect(browser.detail != nil)
        #expect(controller.handleMonitored(try keyEvent(window, 53), in: window) == nil)
        #expect(browser.detail == nil && controller.session.ui.overlay == .nasBrowser)
        #expect(controller.handleMonitored(try keyEvent(window, 53), in: window) == nil)
        #expect(controller.session.ui.overlay == .none)

        await c.shutdown(); c.library.close()
    }

    @Test func driveEscapeClosesDetailBeforeFilterAndSelectionWhenAllThreeArePresent() async throws {
        // review-4 note 1: with a filter, a selection, and an open detail level all present at once,
        // Esc unwinds strictly in order: detail -> filter (and compact field) -> selection -> fullscreen/overlay.
        let (controller, c, folder) = try makeController()
        defer { try? FileManager.default.removeItem(at: folder) }
        let window = try #require(controller.window)
        controller.session.customBinding = { _ in nil }
        var fullscreenToggleCount = 0
        controller.fullscreenToggler = { _ in
            fullscreenToggleCount += 1
            controller.session.ui.isFullscreen.toggle()
        }
        let fileA = folder.appendingPathComponent("A.mp4")
        let entries = [NetworkShareEntry(url: fileA, name: "A.mp4", kind: .media, size: 100, modified: nil)]
        let env = NASBrowserEnvironment(
            mounter: NetFSShareMounter(), playlist: c.playlist, open: { _ in }, openItem: { _, _ in }, loadSubtitle: { _ in },
            makeClient: { MediaServerClient(account: $0, tokens: MemoryMediaServerTokenStore(), deviceID: "test") },
            probe: { _ in throw CancellationError() }, dismiss: {}, mountedVolumes: { [] }, drives: { [] })
        let browser = NASBrowserState(environment: env, services: .fakes())
        controller.session.driveBrowser = browser
        controller.session.ui.navigation.select(.drives)
        controller.session.ui.isFullscreen = true

        // Page host: seed filter + open compact field + detail + selection all simultaneously
        // (toggle selection after showDetail, which normally clears selection, to pin Esc precedence).
        browser.seedForSnapshot(selection: .volume(folder),
                                path: [.init(title: "Vol", target: .folder(folder))],
                                files: entries, filter: "a")
        browser.isFilterFieldOpen = true
        browser.showDetail(entries[0])
        browser.selectAll(in: entries)
        #expect(browser.detail != nil && browser.filter == "a" && browser.isFilterFieldOpen && browser.itemSelection.contains(fileA))

        // 1. Detail closes first; filter and selection stay intact.
        #expect(controller.handleMonitored(try keyEvent(window, 53), in: window) == nil)
        #expect(browser.detail == nil && browser.filter == "a" && browser.isFilterFieldOpen && browser.itemSelection.contains(fileA) && fullscreenToggleCount == 0)

        // 2. Filter (and compact field) clears next; selection stays intact.
        #expect(controller.handleMonitored(try keyEvent(window, 53), in: window) == nil)
        #expect(browser.detail == nil && browser.filter.isEmpty && !browser.isFilterFieldOpen && browser.itemSelection.contains(fileA) && fullscreenToggleCount == 0)

        // 3. Selection clears third.
        #expect(controller.handleMonitored(try keyEvent(window, 53), in: window) == nil)
        #expect(browser.detail == nil && browser.filter.isEmpty && browser.itemSelection.isEmpty && fullscreenToggleCount == 0)

        // 4. With all three gone, Esc leaves full screen.
        #expect(controller.handleMonitored(try keyEvent(window, 53), in: window) == nil)
        #expect(!controller.session.ui.isFullscreen && fullscreenToggleCount == 1)

        // Overlay host: same detail -> filter -> selection -> overlay dismiss order.
        c.model.media = .init(title: "Playing", isLive: false, engine: .mpv, renderer: "Fixture")
        c.model.phase = .playing
        controller.session.ui.overlay = .nasBrowser
        browser.seedForSnapshot(selection: .volume(folder),
                                path: [.init(title: "Vol", target: .folder(folder))],
                                files: entries, filter: "a")
        browser.isFilterFieldOpen = true
        browser.showDetail(entries[0])
        browser.selectAll(in: entries)

        #expect(controller.handleMonitored(try keyEvent(window, 53), in: window) == nil)
        #expect(browser.detail == nil && browser.filter == "a" && browser.itemSelection.contains(fileA) && controller.session.ui.overlay == .nasBrowser)
        #expect(controller.handleMonitored(try keyEvent(window, 53), in: window) == nil)
        #expect(browser.filter.isEmpty && !browser.isFilterFieldOpen && browser.itemSelection.contains(fileA) && controller.session.ui.overlay == .nasBrowser)
        #expect(controller.handleMonitored(try keyEvent(window, 53), in: window) == nil)
        #expect(browser.itemSelection.isEmpty && controller.session.ui.overlay == .nasBrowser)
        #expect(controller.handleMonitored(try keyEvent(window, 53), in: window) == nil)
        #expect(controller.session.ui.overlay == .none)

        await c.shutdown(); c.library.close()
    }

    @Test func driveOverlayArrowsAndBackspaceWorkAfterClickAndNeverStealFromTabFocusedControls() async throws {
        let (controller, c, folder) = try makeController()
        defer { try? FileManager.default.removeItem(at: folder) }
        let window = try #require(controller.window)
        controller.session.customBinding = { _ in nil }
        let fileA = folder.appendingPathComponent("A.mp4")
        let entries = [NetworkShareEntry(url: fileA, name: "A.mp4", kind: .media, size: 100, modified: nil)]
        let env = NASBrowserEnvironment(
            mounter: NetFSShareMounter(), playlist: c.playlist, open: { _ in }, openItem: { _, _ in }, loadSubtitle: { _ in },
            makeClient: { MediaServerClient(account: $0, tokens: MemoryMediaServerTokenStore(), deviceID: "test") },
            probe: { _ in throw CancellationError() }, dismiss: {}, mountedVolumes: { [] }, drives: { [] })
        let browser = NASBrowserState(environment: env, services: .fakes())
        let subPath: [NASBrowserState.Crumb] = [
            .init(title: "Vol", target: .folder(folder)),
            .init(title: "Sub", target: .folder(folder.appendingPathComponent("Sub"))),
        ]
        browser.seedForSnapshot(selection: .volume(folder), path: subPath, files: entries)
        controller.session.driveBrowser = browser

        // Overlay host after a mouse click: bare arrows start item focus, bare Backspace goes up.
        c.model.media = .init(title: "Playing", isLive: false, engine: .mpv, renderer: "Fixture")
        c.model.phase = .playing
        controller.session.ui.overlay = .nasBrowser
        controller.handleMouseDown(try clickEvent(window))
        let beforeFocus = browser.focusStartRequest
        let down = try keyEvent(window, 125, flags: [.numericPad, .function])
        #expect(controller.handleMonitored(down, in: window) == nil)
        #expect(browser.focusStartRequest == beforeFocus + 1)

        // Backspace in a text field inside the overlay passes through.
        let field = NSTextView(frame: NSRect(x: 0, y: 0, width: 80, height: 20))
        window.contentView?.addSubview(field)
        #expect(window.makeFirstResponder(field))
        let bsText = try keyEvent(window, 51)
        #expect(controller.handleMonitored(bsText, in: window) === bsText)
        #expect(browser.path.count == 2)

        // Backspace in the overlay after clicking outside text editing goes up one level.
        controller.resignControlFocus()
        controller.handleMouseDown(try clickEvent(window))
        browser.hasKeyboardItemFocus = false
        #expect(controller.handleMonitored(try keyEvent(window, 51), in: window) == nil)
        #expect(browser.path.count == 1)

        // Tab-focused non-tile control (controlFocused == true) keeps both arrows and Backspace in both hosts.
        for host: DriveBrowserHost in [.overlay, .page] {
            browser.seedForSnapshot(selection: .volume(folder), path: subPath, files: entries)
            browser.hasKeyboardItemFocus = false
            if host == .overlay {
                c.model.media = .init(title: "Playing", isLive: false, engine: .mpv, renderer: "Fixture")
                c.model.phase = .playing
                controller.session.ui.overlay = .nasBrowser
            } else {
                c.model.media = nil
                c.model.phase = .idle
                controller.session.ui.overlay = .none
                controller.session.ui.navigation.select(.drives)
            }
            let ownerID = UUID()
            controller.session.ui.keyboardFocus.setFocusMovedByKeyboard(true)
            controller.session.ui.keyboardFocus.set(ownerID, focused: true)
            #expect(controller.keyContext(in: window).controlFocused)
            let before = browser.focusStartRequest
            let arrowEvt = try keyEvent(window, 125, flags: [.numericPad, .function])
            #expect(controller.handleMonitored(arrowEvt, in: window) === arrowEvt, "\(host): Tab-focused control keeps arrows")
            #expect(browser.focusStartRequest == before)
            let bsEvt = try keyEvent(window, 51)
            #expect(controller.handleMonitored(bsEvt, in: window) === bsEvt, "\(host): Tab-focused control keeps Backspace")
            #expect(browser.path.count == 2)
            controller.session.ui.keyboardFocus.set(ownerID, focused: false)
        }

        await c.shutdown(); c.library.close()
    }
}

/// Stands in for an AppKit-backed SwiftUI switch or pop-up button, which accepts first responder.
private final class FocusableControl: NSControl {
    override var acceptsFirstResponder: Bool { true }
}

/// Every chrome button carries the flame focus ring and Reduce Motion reaches every transition.
@Suite("Flayer focus and motion source guards")
struct FlayerFocusSourceGuardTests {
    static var flayerRoot: URL {
        URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Sources/Flayer/Flayer")
    }

    static func sources(in folders: [String]) throws -> [(name: String, text: String)] {
        try folders.flatMap { folder -> [(name: String, text: String)] in
            let url = flayerRoot.appendingPathComponent(folder)
            let names = try FileManager.default.contentsOfDirectory(atPath: url.path).filter { $0.hasSuffix(".swift") }.sorted()
            return try names.map { ("\(folder)/\($0)", try String(contentsOf: url.appendingPathComponent($0), encoding: .utf8)) }
        }
    }

    @Test func chromeButtonsUseStylesThatDrawTheFocusRing() throws {
        let files = try Self.sources(in: ["Chrome", "Inspector", "Overlays", "Features", "Dialogs", "DesignSystem", "Panels"])
        #expect(files.count > 10)
        for file in files {
            #expect(!file.text.contains(".buttonStyle(.plain)"), "\(file.name): use FlayerPlainButtonStyle, which carries the focus ring")
            #expect(!file.text.contains(".buttonStyle(PlainButtonStyle())"), "\(file.name)")
        }
    }

    @Test func transitionsGoThroughTheReduceMotionHelper() throws {
        let files = try Self.sources(in: ["Chrome", "Inspector", "Overlays", "Features", "Dialogs", "DesignSystem", "Panels", "Window", "Settings"])
        for file in files where file.name != "DesignSystem/FlayerTokens.swift" {
            for (index, line) in file.text.components(separatedBy: "\n").enumerated() where line.contains(".transition(") {
                #expect(!line.contains(".move(edge") && !line.contains(".scale(scale"),
                        "\(file.name):\(index + 1) moves or scales without FlayerMotion.transition")
            }
        }
    }
}

/// Buttons and menus in the top bar, transport and inspector must announce what they do.
@Suite("Flayer chrome accessibility labels", .serialized)
@MainActor struct FlayerChromeAccessibilityLabelTests {
    @Test(.disabled("SwiftUI builds no accessibility tree in the headless test host (verified: the hosting view reports no children even when its window is ordered in); the packaged-app AX dump covers this"))
    func everyChromeButtonHasALabel() async throws {
        _ = NSApplication.shared
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("Flayer-ax-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let c = PlaybackCoordinator(configuration: .init(softwareRendering: true, audioEnabled: false, persistHistory: false),
            playlist: PlaylistStore(fileURL: folder.appendingPathComponent("playlist.json")),
            library: MediaLibrary(databaseURL: folder.appendingPathComponent("library.sqlite")))
        let session = FlayerSession(controller: c)
        var roots: [AnyView] = [AnyView(TopBarView(session: session)), AnyView(TransportBarView(session: session))]
        for tab in FlayerInspectorTab.allCases {
            session.ui.inspectorTab = tab
            roots.append(AnyView(InspectorView(session: session)))
        }
        for root in roots {
            let host = NSHostingView(rootView: root.frame(width: 900, height: 600))
            let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 900, height: 600), styleMask: [.titled], backing: .buffered, defer: false)
            window.contentView = host
            host.layoutSubtreeIfNeeded()
            var unlabeled: [String] = []
            func walk(_ element: Any, depth: Int) {
                guard depth < 24, let node = element as? NSAccessibilityProtocol else { return }
                let role = node.accessibilityRole()
                if [.button, .popUpButton, .menuButton].contains(role),
                   (node.accessibilityLabel() ?? "").isEmpty, (node.accessibilityTitle() ?? "").isEmpty {
                    unlabeled.append(role?.rawValue ?? "?")
                }
                for child in node.accessibilityChildren() ?? [] { walk(child, depth: depth + 1) }
            }
            walk(host, depth: 0)
            #expect(unlabeled.isEmpty, "unlabeled controls: \(unlabeled)")
        }
        await c.shutdown(); c.library.close()
    }
}
