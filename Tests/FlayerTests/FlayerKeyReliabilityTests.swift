import AppKit
import SwiftUI
import Foundation
import Testing
@testable import Flayer

private func keyEvent(_ code: UInt16, flags: NSEvent.ModifierFlags = [], repeating: Bool = false, up: Bool = false, windowNumber: Int = 0) throws -> NSEvent {
    try #require(NSEvent.keyEvent(with: up ? .keyUp : .keyDown, location: .zero, modifierFlags: flags, timestamp: 0, windowNumber: windowNumber,
                                  context: nil, characters: " ", charactersIgnoringModifiers: " ", isARepeat: repeating, keyCode: code))
}

/// The chrome hosting view of a player window: SwiftUI controls leave it first responder, so a test that stands for the owner's real
/// case makes it first responder before it sets the tracker or the flag.
@MainActor private func makeChromeFirstResponder(_ window: NSWindow) throws {
    func find(_ view: NSView?) -> NSView? {
        guard let view else { return nil }
        if view is FlayerChromeHostingView { return view }
        for sub in view.subviews { if let found = find(sub) { return found } }
        return nil
    }
    let host = try #require(find(window.contentView))
    #expect(window.makeFirstResponder(host))
    #expect(window.firstResponder === host)
}

/// The classic key monitor and the keys that only it used to carry out.
@Suite("Flayer legacy hotkeys in the new UI")
@MainActor struct FlayerLegacyHotkeyTests {
    private final class Spy: LegacyHotkeyMonitor { var installs = 0; func install() { installs += 1 } }

    @Test func theLaunchStepInstallsTheLegacyMonitorForTheClassicUIOnlyAndNeverBuildsItOtherwise() {
        let spy = Spy()
        var built = 0
        func monitor() -> Spy { built += 1; return spy }
        // The calls sit outside #expect: the macro evaluates call arguments eagerly, which would defeat the autoclosure under test.
        let newUI = HotkeyManager.installAtLaunch(classicUI: false, enabled: true, monitor: monitor())
        let newUIOff = HotkeyManager.installAtLaunch(classicUI: false, enabled: false, monitor: monitor())
        let classicOff = HotkeyManager.installAtLaunch(classicUI: true, enabled: false, monitor: monitor())
        #expect(!newUI, "the new UI never installs it")
        #expect(!newUIOff)
        #expect(!classicOff, "hotkeys switched off in the classic settings")
        #expect(built == 0 && spy.installs == 0, "the monitor is not even created outside the classic UI with hotkeys on")
        let classicOn = HotkeyManager.installAtLaunch(classicUI: true, enabled: true, monitor: monitor())
        #expect(classicOn)
        #expect(built == 1 && spy.installs == 1)
    }

    @Test func onlyF7IsALegacyKeyAndItIsBareOnly() {
        #expect(FlayerLegacyKey(keyCode: 98, modifiers: []) == .settings)
        #expect(FlayerLegacyKey(keyCode: 96, modifiers: []) == nil, "F5 does nothing new")
        #expect(FlayerLegacyKey(keyCode: 97, modifiers: []) == nil, "F6 does nothing new")
        #expect(FlayerLegacyKey(keyCode: 98, modifiers: .command) == nil)
        #expect(FlayerLegacyKey(keyCode: 49, modifiers: []) == nil)
        #expect(FlayerLegacyKey.keepsFullscreenWithBuiltInKeysOff(keyCode: 36, modifiers: []))
        #expect(!FlayerLegacyKey.keepsFullscreenWithBuiltInKeysOff(keyCode: 36, modifiers: .shift))
        #expect(!FlayerLegacyKey.keepsFullscreenWithBuiltInKeysOff(keyCode: 49, modifiers: []))
    }
}

@Suite("Flayer key reliability in the player window", .serialized)
@MainActor struct FlayerKeyReliabilityWindowTests {
    private func makeController() throws -> (FlayerWindowController, PlaybackCoordinator, URL) {
        _ = NSApplication.shared
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("Flayer-keys-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let c = PlaybackCoordinator(configuration: .init(softwareRendering: true, audioEnabled: false, persistHistory: false),
            playlist: PlaylistStore(fileURL: folder.appendingPathComponent("playlist.json")),
            library: MediaLibrary(databaseURL: folder.appendingPathComponent("library.sqlite")))
        return (FlayerWindowController(session: FlayerSession(controller: c)), c, folder)
    }

    private func startMedia(_ controller: FlayerWindowController) {
        controller.session.model.phase = .playing
        controller.session.model.media = FlayerMediaInfo(title: "Sky Tale", engine: .mpv, renderer: "gpu")
    }

    private func stopMedia(_ controller: FlayerWindowController) {
        controller.session.model.media = nil
        controller.session.model.phase = .idle
    }

    @Test func f7OpensSettingsAndF5AndF6AreConsumedWithoutAnyAction() async throws {
        let (controller, c, folder) = try makeController()
        defer { try? FileManager.default.removeItem(at: folder) }
        let window = try #require(controller.window)
        controller.session.customBinding = { _ in nil }
        var shown: [FlayerSettingsPane?] = []
        controller.session.onShowSettings = { shown.append($0) }
        #expect(controller.handleMonitored(try keyEvent(98, windowNumber: window.windowNumber), in: window) == nil)
        #expect(shown.count == 1 && shown[0] == nil, "F7 opens the settings window")
        startMedia(controller)
        let ui = controller.session.ui
        ui.inspectorVisible = false
        for code: UInt16 in [96, 97] {
            let event = try keyEvent(code, windowNumber: window.windowNumber)
            #expect(controller.handleMonitored(event, in: window) == nil, "F\(code - 91) is consumed silently (no action, no beep), as before")
        }
        #expect(!ui.inspectorVisible, "F6 does not toggle the playlist")
        let shifted = try keyEvent(96, flags: .shift, windowNumber: window.windowNumber)
        #expect(controller.handleMonitored(shifted, in: window) === shifted, "only the bare key is swallowed")
        // Behind an open overlay without a field F7 still worked; with a field editor it types.
        ui.overlay = .palette
        #expect(controller.handleMonitored(try keyEvent(98, windowNumber: window.windowNumber), in: window) == nil)
        #expect(shown.count == 2)
        let field = NSTextView(frame: NSRect(x: 0, y: 0, width: 80, height: 20))
        window.contentView?.addSubview(field)
        #expect(window.makeFirstResponder(field))
        let typed = try keyEvent(98, windowNumber: window.windowNumber)
        #expect(controller.handleMonitored(typed, in: window) === typed, "a text field keeps its keys")
        #expect(shown.count == 2)
        ui.overlay = .none
        await c.shutdown(); c.library.close()
    }

    @Test func returnTogglesFullScreenWithTheBuiltInKeysOnAndOff() async throws {
        let (controller, c, folder) = try makeController()
        defer { try? FileManager.default.removeItem(at: folder) }
        let window = try #require(controller.window)
        controller.session.customBinding = { _ in nil }
        startMedia(controller)
        var toggles = 0
        controller.fullscreenToggler = { _ in toggles += 1 }
        let ui = controller.session.ui
        let saved = ui.options
        defer { ui.options = saved }
        for off in [false, true] {
            ui.options.ignoreDefaultShortcuts = off
            let before = toggles
            #expect(controller.handleKey(try keyEvent(36, windowNumber: window.windowNumber)), "Return (built-in keys off: \(off))")
            #expect(toggles == before + 1, "full screen toggled once (built-in keys off: \(off))")
        }
        await c.shutdown(); c.library.close()
    }

    @Test func behindAnOverlayACustomBindingOnF7WinsOverTheSettingsWindow() async throws {
        let (controller, c, folder) = try makeController()
        defer { try? FileManager.default.removeItem(at: folder) }
        let window = try #require(controller.window)
        var shown = 0
        controller.session.onShowSettings = { _ in shown += 1 }
        let catalog = try #require(c.commandRuntime?.catalog)
        let command = try #require(catalog.records.first { $0.action?.name == "togglePlay" })
        startMedia(controller)
        controller.session.customBinding = { $0.keyCode == 98 ? FlayerCommandID(rawValue: command.id) : nil }
        controller.session.ui.overlay = .palette
        let event = try keyEvent(98, windowNumber: window.windowNumber)
        #expect(controller.handleMonitored(event, in: window) === event, "the user's binding keeps the key; the overlay passes it on")
        #expect(shown == 0)
        controller.session.customBinding = { _ in nil }
        #expect(controller.handleMonitored(try keyEvent(98, windowNumber: window.windowNumber), in: window) == nil)
        #expect(shown == 1, "unbound, F7 opens the settings window as before")
        controller.session.ui.overlay = .none
        await c.shutdown(); c.library.close()
    }

    @Test func aCustomBindingOnAFunctionKeyBeatsTheLegacyMeaning() async throws {
        let (controller, c, folder) = try makeController()
        defer { try? FileManager.default.removeItem(at: folder) }
        let window = try #require(controller.window)
        var shown = 0
        controller.session.onShowSettings = { _ in shown += 1 }
        let catalog = try #require(c.commandRuntime?.catalog)
        let command = try #require(catalog.records.first { $0.action?.name == "togglePlay" })
        startMedia(controller)
        controller.session.customBinding = { $0.keyCode == 98 ? FlayerCommandID(rawValue: command.id) : nil }
        #expect(controller.session.controller.state(of: FlayerCommandID(rawValue: command.id)).isEnabled)
        _ = controller.handleKey(try keyEvent(98, windowNumber: window.windowNumber))
        #expect(shown == 0, "the binding decides, the legacy meaning is not run as well")
        await c.shutdown(); c.library.close()
    }

    // MARK: Focus at the start of playback

    /// Every kind of control that can hold keyboard focus when a file starts: SwiftUI controls report to the tracker (a Home tile, a
    /// drive-browser row, a detail-page button, a detail-page row), AppKit controls become first responder (a segmented picker, a switch).
    private enum FocusKind: CaseIterable { case homeTile, driveRow, detailButton, detailRow, segmentedPicker, appKitSwitch, leftOverFieldEditor }

    private final class Picker: NSSegmentedControl { override var acceptsFirstResponder: Bool { true } }
    private final class Switch: NSButton { override var acceptsFirstResponder: Bool { true } }

    private func focus(_ kind: FocusKind, _ controller: FlayerWindowController, _ window: NSWindow, byKeyboard: Bool) throws {
        let ui = controller.session.ui
        switch kind {
        case .homeTile, .driveRow, .detailButton, .detailRow:
            // SwiftUI leaves the hosting view first responder and reports the focus ring to the tracker.
            try makeChromeFirstResponder(window)
            ui.keyboardFocus.set(UUID(), focused: true)
        case .segmentedPicker:
            let picker = Picker(labels: ["首页", "最近播放"], trackingMode: .selectOne, target: nil, action: nil)
            window.contentView?.addSubview(picker)
            #expect(window.makeFirstResponder(picker))
        case .appKitSwitch:
            let toggle = Switch(frame: NSRect(x: 0, y: 0, width: 40, height: 20))
            window.contentView?.addSubview(toggle)
            #expect(window.makeFirstResponder(toggle))
        case .leftOverFieldEditor:
            let field = NSTextView(frame: NSRect(x: 0, y: 0, width: 80, height: 20))
            window.contentView?.addSubview(field)
            #expect(window.makeFirstResponder(field))
        }
        if byKeyboard { controller.noteFocusMove(try keyEvent(48, windowNumber: window.windowNumber)) }
        else { controller.noteFocusMove(try #require(NSEvent.mouseEvent(with: .leftMouseDown, location: .zero, modifierFlags: [], timestamp: 0,
                                                                         windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1))) }
    }

    @Test(arguments: [true, false])
    func spaceReturnAndTheArrowsReachThePlayerOnceMediaStartsWhateverHeldFocus(byKeyboard: Bool) async throws {
        for kind in FocusKind.allCases {
            let (controller, c, folder) = try makeController()
            defer { try? FileManager.default.removeItem(at: folder) }
            let window = try #require(controller.window)
            controller.session.customBinding = { _ in nil }
            let ui = controller.session.ui
            try focus(kind, controller, window, byKeyboard: byKeyboard)
            controller.applyKeyOwnership()   // nothing is playing yet: the page keeps its focus
            // Before the start: a Tab-focused (or typed-in) control keeps the keys; a clicked SwiftUI control never did.
            let before = FlayerKeyRouting.route(keyCode: 49, flags: [], controller.keyContext(in: window, fullKeyboardAccess: true))
            if byKeyboard || kind == .leftOverFieldEditor { #expect(before == .passThrough, "\(kind) before the start") }

            startMedia(controller)
            controller.applyKeyOwnership()   // the file started
            #expect(!ui.keyboardFocus.isActive, "\(kind): the tracker is cleared (keyboard: \(byKeyboard))")
            #expect(window.firstResponder is FlayerChromeHostingView, "\(kind): the chrome view has the keys again")
            let context = controller.keyContext(in: window, fullKeyboardAccess: true)
            for code: UInt16 in [49, 36, 123, 124, 125, 126] {
                #expect(FlayerKeyRouting.route(keyCode: code, flags: [], context) == .player, "\(kind): key \(code) goes to the player (keyboard: \(byKeyboard))")
            }
            let space = try keyEvent(49, windowNumber: window.windowNumber)
            #expect(controller.handleMonitored(space, in: window) == nil, "\(kind): Space is consumed by the player")
            controller.holdSeek.cancel(.focusLost)
            await c.shutdown(); c.library.close()
        }
    }

    @Test func aFieldInAnOpenOverlayKeepsItsKeysWhenMediaStarts() async throws {
        let (controller, c, folder) = try makeController()
        defer { try? FileManager.default.removeItem(at: folder) }
        let window = try #require(controller.window)
        controller.session.ui.overlay = .palette
        controller.applyKeyOwnership()
        let field = NSTextView(frame: NSRect(x: 0, y: 0, width: 80, height: 20))
        window.contentView?.addSubview(field)
        #expect(window.makeFirstResponder(field))
        startMedia(controller)
        controller.applyKeyOwnership()
        #expect(window.firstResponder === field, "a search or rename field being edited over the picture is not taken from the user")
        let space = try keyEvent(49, windowNumber: window.windowNumber)
        #expect(controller.handleMonitored(space, in: window) === space)
        // Closing the overlay then gives the keys back.
        controller.session.ui.overlay = .none
        controller.applyKeyOwnership()
        #expect(window.firstResponder is FlayerChromeHostingView)
        #expect(!FlayerKeyOwnership.returnsKeysToPlayerAtPlaybackStart(overlayOpen: true))
        #expect(FlayerKeyOwnership.returnsKeysToPlayerAtPlaybackStart(overlayOpen: false))
        await c.shutdown(); c.library.close()
    }

    @Test func eachNewMediaTakesTheKeysBackNotOnlyTheFirst() async throws {
        let (controller, c, folder) = try makeController()
        defer { try? FileManager.default.removeItem(at: folder) }
        let window = try #require(controller.window)
        for _ in 0..<2 {
            controller.session.ui.keyboardFocus.set(UUID(), focused: true)
            controller.noteFocusMove(try keyEvent(48, windowNumber: window.windowNumber))
            #expect(controller.keyContext(in: window).controlFocused)
            startMedia(controller); controller.applyKeyOwnership()
            #expect(!controller.keyContext(in: window).controlFocused)
            stopMedia(controller); controller.applyKeyOwnership()
        }
        await c.shutdown(); c.library.close()
    }

    // MARK: Built-in keys off

    @Test func withTheBuiltInKeysOffTheFirstPressPerFileSaysSoWhateverTheOSDSettingIs() async throws {
        let (controller, c, folder) = try makeController()
        defer { try? FileManager.default.removeItem(at: folder) }
        let window = try #require(controller.window)
        let ui = controller.session.ui
        let saved = ui.options
        defer { ui.options = saved }
        ui.options.osdMessages = false
        ui.options.ignoreDefaultShortcuts = true
        controller.session.customBinding = { _ in nil }
        #expect(!controller.session.noteBuiltInKeyIgnored(keyCode: 49), "nothing is loaded: no notice")
        startMedia(controller)
        #expect(controller.handleKey(try keyEvent(49, windowNumber: window.windowNumber)), "the key does nothing, but it is consumed as the classic table did: it cannot beep")
        #expect(ui.osd?.symbol == "keyboard", "the notice shows although 显示操作提示 is off")
        ui.osd = nil
        #expect(controller.handleKey(try keyEvent(124, flags: [.numericPad, .function], windowNumber: window.windowNumber)))
        #expect(ui.osd == nil, "once per opened file")
        #expect(controller.session.noteBuiltInKeyIgnored(keyCode: 123, generation: 999_999), "another file: again")
        ui.osd = nil
        #expect(!controller.session.noteBuiltInKeyIgnored(keyCode: 123, generation: 999_999))
        #expect(!controller.session.noteBuiltInKeyIgnored(keyCode: 0, generation: 1_000_000), "A is not one of the named keys")
        // F7 and Return keep working with the keys off; a custom binding is not "ignored".
        var shown = 0
        controller.session.onShowSettings = { _ in shown += 1 }
        #expect(controller.handleKey(try keyEvent(98, windowNumber: window.windowNumber)))
        #expect(shown == 1)
        // Space, the arrows, M and "." are swallowed (nothing reaches the responder chain); F is not one of them; a shifted key is not either.
        for code: UInt16 in [49, 123, 124, 125, 126, 46, 47] {
            #expect(controller.handleKey(try keyEvent(code, windowNumber: window.windowNumber)), "key \(code) is consumed")
        }
        #expect(!controller.handleKey(try keyEvent(3, windowNumber: window.windowNumber)), "F is not swallowed")
        #expect(!controller.handleKey(try keyEvent(49, flags: .shift, windowNumber: window.windowNumber)))
        // A focused control still gets its keys: the route leaves the event alone.
        controller.session.ui.keyboardFocus.set(UUID(), focused: true)
        controller.noteFocusMove(try keyEvent(48, windowNumber: window.windowNumber))
        let space = try keyEvent(49, windowNumber: window.windowNumber)
        #expect(controller.handleMonitored(space, in: window) === space)
        await c.shutdown(); c.library.close()
    }

    @Test func aRoutedAwaySpaceWritesOneLineNamingTheKeyTheRouteAndTheFocusOwner() async throws {
        let (controller, c, folder) = try makeController()
        defer { try? FileManager.default.removeItem(at: folder) }
        let window = try #require(controller.window)
        controller.session.customBinding = { _ in nil }
        var lines: [String] = []
        controller.routeLogSink = { lines.append($0) }
        // Nothing loaded: nothing to say.
        _ = controller.handleMonitored(try keyEvent(49, windowNumber: window.windowNumber), in: window)
        #expect(lines.isEmpty)
        startMedia(controller)
        controller.session.ui.keyboardFocus.set(UUID(), focused: true)
        controller.noteFocusMove(try keyEvent(48, windowNumber: window.windowNumber))
        _ = controller.handleMonitored(try keyEvent(49, windowNumber: window.windowNumber), in: window)
        #expect(lines == ["key space not routed to the player: route passThrough, focus owner FlayerWindow"])
        // The hosting view is first responder while a SwiftUI control holds the keys: the line then names the tracker.
        try makeChromeFirstResponder(window)
        lines.removeAll()
        _ = controller.handleMonitored(try keyEvent(49, windowNumber: window.windowNumber), in: window)
        #expect(lines == ["key space not routed to the player: route passThrough, focus owner FlayerKeyboardFocus"])
        lines.removeAll()
        // Unrelated keys write nothing.
        _ = controller.handleMonitored(try keyEvent(0, windowNumber: window.windowNumber), in: window)
        #expect(lines.isEmpty)
        await c.shutdown(); c.library.close()
    }

    // MARK: Returning the keys: one condition

    // The three clauses of the one condition (the first responder is not the chrome view; the tracker reports a control; focus was
    // moved by the keyboard) and the unconditional clear each have a test below that fails without them. The window is never shown,
    // so its first responder is the window itself until `makeChromeFirstResponder`: every test but the first starts from the chrome view.

    @Test func aFirstResponderOtherThanTheChromeViewTakesTheKeysBackWhenMediaStarts() async throws {
        let (controller, c, folder) = try makeController()
        defer { try? FileManager.default.removeItem(at: folder) }
        let window = try #require(controller.window)
        let ui = controller.session.ui
        let field = NSTextView(frame: NSRect(x: 0, y: 0, width: 80, height: 20))
        window.contentView?.addSubview(field)
        #expect(window.makeFirstResponder(field))
        #expect(!ui.keyboardFocus.isActive && !ui.keyboardFocus.focusMovedByKeyboard, "only the first-responder clause applies")
        startMedia(controller)
        controller.applyKeyOwnership()
        #expect(window.firstResponder is FlayerChromeHostingView)
        await c.shutdown(); c.library.close()
    }

    @Test func aTrackerReportedControlWithTheChromeViewFirstResponderLosesTheKeysWhenMediaStarts() async throws {
        let (controller, c, folder) = try makeController()
        defer { try? FileManager.default.removeItem(at: folder) }
        let window = try #require(controller.window)
        let ui = controller.session.ui
        try makeChromeFirstResponder(window)
        ui.keyboardFocus.set(UUID(), focused: true)   // a Home tile or a drive row; no key was pressed, so the flag is false
        #expect(ui.keyboardFocus.isActive && !ui.keyboardFocus.focusMovedByKeyboard)
        startMedia(controller)
        controller.applyKeyOwnership()
        #expect(!ui.keyboardFocus.isActive, "the tracker clause released the control")
        await c.shutdown(); c.library.close()
    }

    @Test func aTrackerFocusedControlStillHasTheKeysWhenTheOverlayThatWasOpenAtStartCloses() async throws {
        let (controller, c, folder) = try makeController()
        defer { try? FileManager.default.removeItem(at: folder) }
        let window = try #require(controller.window)
        controller.session.customBinding = { _ in nil }
        let ui = controller.session.ui
        try makeChromeFirstResponder(window)
        ui.overlay = .nasBrowser
        controller.applyKeyOwnership()
        ui.keyboardFocus.set(UUID(), focused: true)           // a row of the browser panel, reached with the arrows
        startMedia(controller)
        controller.applyKeyOwnership()                        // playback starts with the overlay open
        #expect(ui.keyboardFocus.isActive, "the overlay's control keeps its focus while the overlay is open")
        ui.overlay = .none
        controller.applyKeyOwnership()                        // the overlay closes
        #expect(!ui.keyboardFocus.isActive, "the deferred restore also sees a tracker-reported control")
        #expect(FlayerKeyRouting.route(keyCode: 49, flags: [], controller.keyContext(in: window, fullKeyboardAccess: true)) == .player)
        await c.shutdown(); c.library.close()
    }

    @Test func aKeyboardMovedFlagAloneIsClearedWhenTheOverlayCloses() async throws {
        let (controller, c, folder) = try makeController()
        defer { try? FileManager.default.removeItem(at: folder) }
        let window = try #require(controller.window)
        let ui = controller.session.ui
        try makeChromeFirstResponder(window)
        ui.overlay = .nasBrowser
        controller.applyKeyOwnership()
        startMedia(controller)
        controller.applyKeyOwnership()
        controller.noteFocusMove(try keyEvent(48, windowNumber: window.windowNumber))   // Tab inside the overlay; the control is gone
        #expect(ui.keyboardFocus.focusMovedByKeyboard && !ui.keyboardFocus.isActive, "no owner, only the flag")
        #expect(window.firstResponder is FlayerChromeHostingView)
        ui.overlay = .none
        controller.applyKeyOwnership()
        #expect(!ui.keyboardFocus.focusMovedByKeyboard, "the flag clause returned the keys and cleared it")
        await c.shutdown(); c.library.close()
    }

    @Test func theKeyboardMovedFlagIsAlwaysClearedWhenMediaStartsEvenWithAnOverlayOpen() async throws {
        let (controller, c, folder) = try makeController()
        defer { try? FileManager.default.removeItem(at: folder) }
        let window = try #require(controller.window)
        let ui = controller.session.ui
        try makeChromeFirstResponder(window)
        ui.overlay = .nasBrowser
        controller.applyKeyOwnership()
        controller.noteFocusMove(try keyEvent(48, windowNumber: window.windowNumber))
        #expect(ui.keyboardFocus.focusMovedByKeyboard && !ui.keyboardFocus.isActive)
        startMedia(controller)
        controller.applyKeyOwnership()   // an overlay is open: no keys are returned, but the stale flag goes
        #expect(!ui.keyboardFocus.focusMovedByKeyboard)
        // A control focused later without a click or a Tab does not inherit the stale flag.
        ui.keyboardFocus.set(UUID(), focused: true)
        #expect(!ui.keyboardFocus.holdsKeys)
        await c.shutdown(); c.library.close()
    }
}

@Suite("Flayer key route diagnostic")
struct FlayerKeyRouteDiagnosticTests {
    @Test func theLineNamesTheKeyTheRouteAndTheFocusOwnerOnly() {
        var diagnostic = FlayerKeyRouteDiagnostic()
        let line = diagnostic.line(keyCode: 49, flags: [], isRepeat: false, route: "passThrough", owner: "NSTextView", now: 0)
        #expect(line == "key space not routed to the player: route passThrough, focus owner NSTextView")
        #expect(!(line ?? "").contains("/"))
    }

    @Test func onlySpaceAndTheArrowsAreLoggedNotRepeatsNotChordsAndNotTheSameLineTwiceQuickly() {
        var diagnostic = FlayerKeyRouteDiagnostic()
        #expect(diagnostic.line(keyCode: 0, flags: [], isRepeat: false, route: "passThrough", owner: "X", now: 0) == nil)
        #expect(diagnostic.line(keyCode: 49, flags: [], isRepeat: true, route: "passThrough", owner: "X", now: 0) == nil)
        #expect(diagnostic.line(keyCode: 49, flags: .command, isRepeat: false, route: "passThrough", owner: "X", now: 0) == nil)
        #expect(diagnostic.line(keyCode: 124, flags: [.numericPad, .function], isRepeat: false, route: "playerUnhandled", owner: "X", now: 0) != nil)
        #expect(diagnostic.line(keyCode: 124, flags: [.numericPad, .function], isRepeat: false, route: "playerUnhandled", owner: "X", now: 1) == nil)
        #expect(diagnostic.line(keyCode: 124, flags: [.numericPad, .function], isRepeat: false, route: "playerUnhandled", owner: "X", now: 6) != nil)
        #expect(diagnostic.line(keyCode: 124, flags: [.numericPad, .function], isRepeat: false, route: "passThrough", owner: "X", now: 6.5) != nil, "another route is news")
    }
}

// MARK: - Hold-seek

@Suite("Flayer hold seek: lost key-ups and the switch", .serialized)
@MainActor struct FlayerHoldSeekRecoveryTests {
    private let left: UInt16 = 123, right: UInt16 = 124

    private final class Prefs { var value = FlayerPreferences() }

    private func make(_ prefs: Prefs) throws -> (FlayerHoldSeekDriver, FlayerSession, PlaybackCoordinator, ManualHoldClock, URL) {
        _ = NSApplication.shared
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("Flayer-holdrec-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let c = PlaybackCoordinator(configuration: .init(softwareRendering: true, audioEnabled: false, persistHistory: false),
            playlist: PlaylistStore(fileURL: folder.appendingPathComponent("playlist.json")),
            library: MediaLibrary(databaseURL: folder.appendingPathComponent("library.sqlite")))
        let session = FlayerSession(controller: c)
        session.customBinding = { _ in nil }
        let clock = ManualHoldClock()
        return (FlayerHoldSeekDriver(session: session, environment: clock.environment, preferences: { prefs.value }, builtInKeysOff: { false }), session, c, clock, folder)
    }

    private func event(_ code: UInt16, repeating: Bool = false, up: Bool = false) throws -> NSEvent { try keyEvent(code, flags: [.numericPad, .function], repeating: repeating, up: up) }

    @Test func aPendingPressWhoseKeyUpWasLostStillSeeksOnce() async throws {
        let (driver, session, c, clock, folder) = try make(Prefs())
        defer { try? FileManager.default.removeItem(at: folder) }
        #expect(try driver.keyDown(event(right), routedToPlayer: true))
        #expect(session.ui.osd == nil)
        clock.keyDown = false   // released, but no key-up event arrived
        clock.advance(by: 0.35)
        #expect(!driver.machine.isActive && clock.pendingTimers == 0)
        #expect(session.ui.osd?.text == FlayerL10n.display(FlayerSeekRefusal.noMedia.message), "the tap ran (nothing is open, so it says so)")
        let osd = session.ui.osd
        // A late key-up is no second tap.
        _ = try driver.keyUp(event(right, up: true))
        #expect(session.ui.osd == osd)
        await c.shutdown(); c.library.close()
    }

    @Test func switchingTheHoldOffClearsAPendingAndARunningPress() async throws {
        let prefs = Prefs()
        let (driver, _, c, clock, folder) = try make(prefs)
        defer { try? FileManager.default.removeItem(at: folder) }
        #expect(try driver.keyDown(event(left), routedToPlayer: true))
        #expect(driver.machine.isPending)
        driver.preferencesChanged()
        #expect(driver.machine.isPending, "the switch is still on")
        prefs.value.holdArrowScrub = false
        driver.preferencesChanged()
        #expect(!driver.machine.isActive && clock.pendingTimers == 0)

        prefs.value.holdArrowScrub = true
        #expect(try driver.keyDown(event(right), routedToPlayer: true))
        clock.advance(by: 0.35)
        #expect(driver.machine.isHolding)
        prefs.value.holdArrowScrub = false
        driver.preferencesChanged()
        #expect(!driver.machine.isActive && clock.pendingTimers == 0 && !driver.hasStartedHold)
        // The key may still be down: with the switch off its repeats take the normal path.
        #expect(try !driver.keyDown(event(right, repeating: true), routedToPlayer: true))
        await c.shutdown(); c.library.close()
    }

    @Test func theSwitchTurnedOffDuringTheDelayClearsThePressWithoutAnyObservedChange() async throws {
        let prefs = Prefs()
        let (driver, _, c, clock, folder) = try make(prefs)
        defer { try? FileManager.default.removeItem(at: folder) }
        #expect(try driver.keyDown(event(right), routedToPlayer: true))
        prefs.value.holdArrowScrub = false      // nothing re-runs the key-ownership check
        clock.advance(by: 0.35)                 // the delay fires
        #expect(!driver.machine.isActive && !driver.hasStartedHold, "no hold starts with the switch off")
        await c.shutdown(); c.library.close()
    }

    @Test func theSwitchTurnedOffDuringAHoldEndsItAtTheNextWatchdogTick() async throws {
        let prefs = Prefs()
        let (driver, _, c, clock, folder) = try make(prefs)
        defer { try? FileManager.default.removeItem(at: folder) }
        #expect(try driver.keyDown(event(right), routedToPlayer: true))
        clock.advance(by: 0.35)
        #expect(driver.machine.isHolding)
        prefs.value.holdArrowScrub = false      // nothing re-runs the key-ownership check; the key is still down
        clock.advance(by: FlayerHoldSeekDriver.watchdogInterval)
        #expect(!driver.machine.isActive && !driver.hasStartedHold && clock.pendingTimers == 0, "the watchdog checks the switch itself")
        await c.shutdown(); c.library.close()
    }

    @Test func theWindowControllerClearsAPressWhenTheSwitchIsOffAtKeyOwnershipTime() async throws {
        let prefs = Prefs()
        _ = NSApplication.shared
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("Flayer-holdwin-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let c = PlaybackCoordinator(configuration: .init(softwareRendering: true, audioEnabled: false, persistHistory: false),
            playlist: PlaylistStore(fileURL: folder.appendingPathComponent("playlist.json")),
            library: MediaLibrary(databaseURL: folder.appendingPathComponent("library.sqlite")))
        let controller = FlayerWindowController(session: FlayerSession(controller: c))
        let clock = ManualHoldClock()
        controller.holdSeek = FlayerHoldSeekDriver(session: controller.session, environment: clock.environment, preferences: { prefs.value }, builtInKeysOff: { false })
        controller.session.customBinding = { _ in nil }
        #expect(try controller.holdSeek.keyDown(event(left), routedToPlayer: true))
        #expect(controller.holdSeek.machine.isPending)
        controller.applyKeyOwnership()
        #expect(controller.holdSeek.machine.isPending, "the switch is on")
        prefs.value.holdArrowScrub = false
        controller.applyKeyOwnership()
        #expect(!controller.holdSeek.machine.isActive && clock.pendingTimers == 0)
        await c.shutdown(); c.library.close()
    }
}

@Suite("Flayer hold seek machine: lost key-ups")
struct FlayerHoldSeekMachineRecoveryTests {
    private let right: UInt16 = 124

    @Test func aMissedKeyUpOfAPendingPressIsATapAndOfAHoldAnEnd() {
        var machine = FlayerHoldSeekMachine()
        #expect(machine.keyDown(right, isRepeat: false, eligible: true, at: 0) == .swallow)
        #expect(machine.cancel(.missedKeyUp) == .tapSeek(.forward))
        #expect(!machine.isActive)
        #expect(machine.keyDown(right, isRepeat: false, eligible: true, at: 1) == .swallow)
        #expect(machine.tick(at: 1.4) == .beginHold(.forward))
        #expect(machine.cancel(.missedKeyUp) == .endHold)
        #expect(machine.cancel(.missedKeyUp) == .swallow, "nothing left to cancel")
    }

    @Test func aFreshPressAfterACancelledOneIsNotSwallowedForWantOfItsPredecessorsKeyUp() {
        var machine = FlayerHoldSeekMachine()
        _ = machine.keyDown(right, isRepeat: false, eligible: true, at: 0)
        _ = machine.cancel(.interrupted)
        #expect(machine.keyDown(right, isRepeat: true, eligible: true, at: 0.1) == .swallow, "repeats of the cancelled press stay swallowed")
        #expect(machine.keyDown(right, isRepeat: false, eligible: true, at: 3) == .swallow)
        #expect(machine.isPending, "the key-up of the first press never came; this is a new press")
        #expect(machine.keyUp(right, at: 3.1) == .tapSeek(.forward))
    }

    @Test func disablingClearsEverything() {
        var machine = FlayerHoldSeekMachine()
        _ = machine.keyDown(right, isRepeat: false, eligible: true, at: 0)
        _ = machine.cancel(.interrupted)
        #expect(machine.cancel(.disabled) == .swallow)
        #expect(!machine.isActive)
        #expect(machine.keyUp(right, at: 1) == .passThrough, "nothing stays ignored")
    }
}

// MARK: - Recorder and bindings

@Suite("Flayer key recorder", .serialized)
@MainActor struct FlayerKeyRecorderTests {
    private final class Stub {
        var handlers: [Int: (NSEvent) -> NSEvent?] = [:]
        var added = 0, removed = 0
        var nextToken = 0
        var center = NotificationCenter()
        var environment: FlayerKeyRecorder.Environment {
            .init(addMonitor: { [self] handler in added += 1; nextToken += 1; handlers[nextToken] = handler; return nextToken },
                  removeMonitor: { [self] token in removed += 1; handlers[token as! Int] = nil }, center: center)
        }
    }

    private func bindings() -> FlayerKeyBindings {
        FlayerKeyBindings(defaults: TemporaryDefaults.make())
    }

    private let command = FlayerCommandID(rawValue: "101_0_9_0")
    private let other = FlayerCommandID(rawValue: "115_0_0")

    private func window() -> NSWindow { NSWindow(contentRect: NSRect(x: 0, y: 0, width: 100, height: 100), styleMask: [.titled], backing: .buffered, defer: true) }

    @Test func theMonitorBelongsToTheSettingsWindowAndNeverOutlivesIt() throws {
        let stub = Stub(), settings = window(), player = window()
        let recorder = FlayerKeyRecorder(bindings: bindings(), environment: stub.environment)
        recorder.start(command, in: settings)
        recorder.start(command, in: settings)
        #expect(stub.added == 2 && stub.removed == 1 && recorder.installedMonitors == 1 && stub.handlers.count == 1, "never two monitors")
        // A key of the player window is neither recorded nor swallowed, and it ends the recording (the settings window is not key).
        let space = try keyEvent(49)
        #expect(recorder.handle(space, from: player, keyWindow: player) === space)
        #expect(recorder.recording == nil && recorder.installedMonitors == 0)
        // The pane disappearing ends it.
        recorder.start(command, in: settings)
        recorder.stop()
        #expect(recorder.installedMonitors == 0 && stub.handlers.isEmpty && recorder.recording == nil)
        // So does the window losing key, and closing.
        for name in [NSWindow.didResignKeyNotification, NSWindow.willCloseNotification] {
            recorder.start(command, in: settings)
            stub.center.post(name: name, object: player)
            #expect(recorder.recording == command, "another window's notification is not ours")
            stub.center.post(name: name, object: settings)
            #expect(recorder.installedMonitors == 0 && recorder.recording == nil, "\(name.rawValue)")
        }
        #expect(stub.added == stub.removed + recorder.installedMonitors)
        // Without a window nothing is recorded.
        recorder.start(command, in: nil)
        #expect(recorder.installedMonitors == 0)
    }

    @Test func aBuiltInSingleKeyNeedsAConfirmationAndIsNeverAConflict() throws {
        let store = bindings(), stub = Stub(), settings = window()
        let recorder = FlayerKeyRecorder(bindings: store, environment: stub.environment)
        let space = FlayerKeyChord(key: "space")
        for chord in [space, FlayerKeyChord(key: "left"), FlayerKeyChord(key: "f"), FlayerKeyChord(key: "m"), FlayerKeyChord(key: "right", shift: true)] {
            #expect(store.builtInConflict(for: chord) != nil, "\(chord.key)")
            #expect(store.conflicts(for: chord, excluding: command).isEmpty, "bind deletes what conflicts() returns: a built-in key must not be in it")
        }
        #expect(store.builtInConflict(for: FlayerKeyChord(key: "space", command: true)) == nil)
        #expect(store.builtInConflict(for: FlayerKeyChord(key: "x")) == nil)
        #expect(store.builtInConflict(for: FlayerKeyChord(key: "f5")) == nil)

        recorder.start(command, in: settings)
        let event = try keyEvent(49)
        #expect(recorder.handle(event, from: settings, keyWindow: settings) == nil)
        #expect(recorder.confirmation?.builtIn == .playPause && store.chord(for: command) == nil, "the first press only asks")
        #expect(recorder.recording == command)
        #expect(recorder.handle(try keyEvent(123), from: settings, keyWindow: settings) == nil)
        #expect(recorder.confirmation?.builtIn == .seekBack, "another key asks again")
        #expect(recorder.handle(try keyEvent(123), from: settings, keyWindow: settings) == nil)
        #expect(store.chord(for: command)?.key == "left" && recorder.result?.replacedBuiltIn == .seekBack && recorder.recording == nil)
        // Escape cancels the question.
        recorder.start(other, in: settings)
        _ = recorder.handle(event, from: settings, keyWindow: settings)
        #expect(recorder.confirmation != nil)
        #expect(recorder.handle(try keyEvent(53), from: settings, keyWindow: settings) == nil)
        #expect(recorder.confirmation == nil && recorder.recording == nil && store.chord(for: other) == nil)
    }

    @Test func withTheBuiltInKeysOffNothingIsAskedAndACommandsKeyIsStillRemovedFromTheOtherCommand() throws {
        let store = bindings(), stub = Stub(), settings = window()
        let recorder = FlayerKeyRecorder(bindings: store, environment: stub.environment, builtInKeysOff: { true })
        recorder.start(command, in: settings)
        _ = recorder.handle(try keyEvent(49), from: settings, keyWindow: settings)
        #expect(store.chord(for: command)?.key == "space" && recorder.confirmation == nil)
        recorder.start(other, in: settings)
        _ = recorder.handle(try keyEvent(49), from: settings, keyWindow: settings)
        #expect(store.chord(for: other)?.key == "space" && store.chord(for: command) == nil, "bind still takes the chord from the other command")
        #expect(recorder.result?.removedFrom == [command])
    }

    @Test func resettingTheKeyboardSettingsClearsTheFourThingsAndLeavesTheOthers() async throws {
        let store = bindings()
        let c = PlaybackCoordinator(configuration: .init(softwareRendering: true, audioEnabled: false, persistHistory: false),
            playlist: PlaylistStore(fileURL: FileManager.default.temporaryDirectory.appendingPathComponent("playlist-" + UUID().uuidString + ".json")),
            library: MediaLibrary(databaseURL: FileManager.default.temporaryDirectory.appendingPathComponent("library-" + UUID().uuidString + ".sqlite")))
        let ui = FlayerSession(controller: c).ui
        // The options persist to the process's defaults: leave them as found.
        let savedOptions = ui.options
        defer { ui.options = savedOptions }
        #expect(!store.differsFromDefaults(builtInKeysOff: false), "a new install: the button has nothing to do")
        store.bind(FlayerKeyChord(key: "x"), to: command)
        store.useClassicLayout = true
        store.clear(other)
        ui.options.ignoreDefaultShortcuts = true
        ui.options.trackpadGestures = false
        #expect(store.differsFromDefaults(builtInKeysOff: ui.options.ignoreDefaultShortcuts))
        store.resetKeyboardSettings(ui: ui)
        #expect(store.customCount == 0 && store.unbound.isEmpty && !store.useClassicLayout && !ui.options.ignoreDefaultShortcuts)
        #expect(!ui.options.trackpadGestures, "the other switches are not part of the reset")
        #expect(!store.differsFromDefaults(builtInKeysOff: false))
        #expect(store.differsFromDefaults(builtInKeysOff: true), "only the built-in keys switched off still counts")
        await c.shutdown(); c.library.close()
    }

    @Test func theStoredBindingsAreNotWrittenBackWhenTheyAreLoaded() {
        let suite = TemporaryDefaults.make()
        let stored = #"{"custom":{"101_0_9_0":{"key":"x","command":false,"option":false,"control":false,"shift":true}},"unbound":[],"useClassicLayout":true}"#
        suite.set(Data(stored.utf8), forKey: "flayer.keybindings.v1")
        let store = FlayerKeyBindings(defaults: suite)
        #expect(store.revision == 0, "loading is not a change")
        #expect(suite.data(forKey: "flayer.keybindings.v1") == Data(stored.utf8), "the stored value is untouched")
        store.useClassicLayout = false
        #expect(store.revision == 1)
    }

    @Test func theBuiltInKeysOffLineExistsExactlyWhileTheSwitchIsOn() {
        var options = FlayerUIOptions()
        #expect(InputSettingsPane.builtInKeysOffLine(for: options) == nil)
        options.ignoreDefaultShortcuts = true
        let line = InputSettingsPane.builtInKeysOffLine(for: options)
        #expect(line != nil && !(line ?? "").contains("只有"), "it says what stops, not that only custom keys work")
    }

    @Test func bindingsAndOptionsStoredByTheLastVersionStillDecode() throws {
        let suite = TemporaryDefaults.make()
        let stored = #"{"custom":{"101_0_9_0":{"key":"x","command":false,"option":false,"control":false,"shift":true}},"unbound":["115_0_0"],"useClassicLayout":true}"#
        suite.set(Data(stored.utf8), forKey: "flayer.keybindings.v1")
        let store = FlayerKeyBindings(defaults: suite)
        #expect(store.chord(for: command)?.key == "x" && store.chord(for: command)?.shift == true)
        #expect(store.unbound == ["115_0_0"] && store.useClassicLayout)
        // The UI options blob of 0.6.2 has none of the newer keys.
        let options = try JSONDecoder().decode(FlayerUIOptions.self, from: Data(#"{"ignoreDefaultShortcuts":true,"trackpadGestures":false}"#.utf8))
        #expect(options.ignoreDefaultShortcuts && !options.trackpadGestures && options.osdMessages)
    }

    // MARK: The boss key as the second recording target

    /// Counts how often the registered boss key was paused and brought back.
    private final class HotKeyCounter {
        var suspended = 0, resumed = 0
        var keys: FlayerKeyRecorder.GlobalHotKeys { .init(suspend: { [self] in suspended += 1 }, resume: { [self] in resumed += 1 }) }
    }

    private func letterEvent(_ code: UInt16, _ characters: String, _ flags: NSEvent.ModifierFlags, repeating: Bool = false) throws -> NSEvent {
        try #require(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: flags, timestamp: 0, windowNumber: 0, context: nil,
                                      characters: characters, charactersIgnoringModifiers: characters, isARepeat: repeating, keyCode: code))
    }

    @Test func aRecorderThatGoesWhileArmedBringsTheBossKeyBack() {
        let counter = HotKeyCounter(), stub = Stub(), settings = window()
        var recorder: FlayerKeyRecorder? = FlayerKeyRecorder(bindings: bindings(), environment: stub.environment, globalHotKeys: counter.keys)
        recorder?.startBossKey(in: settings) { _ in }
        #expect(counter.suspended == 1 && counter.resumed == 0)
        recorder = nil
        #expect(counter.resumed == 1 && stub.removed == 1, "the monitor and the pause both end with the recorder")
    }

    @Test func bossKeyRecordingUsesTheOneMonitor() throws {
        let stub = Stub(), settings = window()
        let recorder = FlayerKeyRecorder(bindings: bindings(), environment: stub.environment)
        recorder.start(command, in: settings)
        #expect(recorder.recording == command && !recorder.isRecordingBossKey && recorder.installedMonitors == 1)
        recorder.startBossKey(in: settings) { _ in }
        #expect(recorder.recording == nil && recorder.isRecordingBossKey && recorder.installedMonitors == 1 && stub.handlers.count == 1, "the command's recording ended")
        recorder.start(other, in: settings)
        #expect(recorder.recording == other && !recorder.isRecordingBossKey && recorder.installedMonitors == 1 && stub.handlers.count == 1, "and the other way round")
        recorder.startBossKey(in: settings) { _ in }
        recorder.startBossKey(in: settings) { _ in }
        #expect(recorder.installedMonitors == 1 && stub.handlers.count == 1)
        recorder.stop()
        #expect(recorder.installedMonitors == 0 && !recorder.isRecordingBossKey && recorder.bossKeyRejection == nil && stub.handlers.isEmpty)
        #expect(stub.added == stub.removed)
    }

    @Test func invalidChordIsConsumedAndKeepsRecording() throws {
        let stub = Stub(), settings = window()
        let recorder = FlayerKeyRecorder(bindings: bindings(), environment: stub.environment)
        var committed: [VodBossShortcut] = [], monitorsDuringCommit: [Int] = []
        recorder.startBossKey(in: settings) { shortcut in committed.append(shortcut); monitorsDuringCommit.append(recorder.installedMonitors) }
        #expect(recorder.handle(try letterEvent(11, "b", .command), from: settings, keyWindow: settings) == nil)
        #expect(recorder.bossKeyRejection == BossKeyRejection(hint: .needsModifiers, pressed: "⌘B") && recorder.isRecordingBossKey && committed.isEmpty)
        // A key that is not a letter, a Tab, a Return and an arrow are swallowed too, whatever the modifiers.
        for (code, text) in [(UInt16(18), "1"), (49, " "), (48, "\t"), (36, "\r"), (123, "\u{f702}")] {
            #expect(recorder.handle(try letterEvent(code, text, [.control, .option]), from: settings, keyWindow: settings) == nil, "\(code)")
            #expect(recorder.bossKeyRejection?.hint == .letterOnly && recorder.isRecordingBossKey && committed.isEmpty, "\(code)")
        }
        // A key whose chord cannot be shown is refused without a name.
        #expect(recorder.handle(try keyEvent(41, flags: [.control, .option]), from: settings, keyWindow: settings) == nil)
        #expect(recorder.bossKeyRejection == BossKeyRejection(hint: .letterOnly, pressed: nil))
        // A good chord ends the recording: the monitor is gone when the commit runs, and the rejection is gone.
        #expect(recorder.handle(try letterEvent(11, "b", [.control, .option]), from: settings, keyWindow: settings) == nil)
        #expect(committed == [try VodBossShortcut(keyCode: 11, modifiers: 6)] && monitorsDuringCommit == [0])
        #expect(!recorder.isRecordingBossKey && recorder.bossKeyRejection == nil && recorder.installedMonitors == 0 && stub.handlers.isEmpty)
        // After it the recorder lets keys through again.
        let space = try keyEvent(49)
        #expect(recorder.handle(space, from: settings, keyWindow: settings) === space)
    }

    @Test func theChordComesFromTheKeyCodeWhateverTheCharacter() throws {
        let stub = Stub(), settings = window()
        let recorder = FlayerKeyRecorder(bindings: bindings(), environment: stub.environment)
        var committed: [VodBossShortcut] = []
        recorder.startBossKey(in: settings) { committed.append($0) }
        // The A key of an AZERTY keyboard is key code 12, the Q key of an ANSI one.
        #expect(recorder.handle(try letterEvent(12, "a", [.control, .option, .capsLock]), from: settings, keyWindow: settings) == nil)
        #expect(committed == [try VodBossShortcut(keyCode: 12, modifiers: 6)])
    }

    @Test func escapeAndRepeatOnTheBossKeyTarget() throws {
        let stub = Stub(), settings = window()
        let recorder = FlayerKeyRecorder(bindings: bindings(), environment: stub.environment)
        var committed = 0
        recorder.startBossKey(in: settings) { _ in committed += 1 }
        #expect(recorder.handle(try letterEvent(11, "b", [.control, .option], repeating: true), from: settings, keyWindow: settings) == nil)
        #expect(committed == 0 && recorder.isRecordingBossKey && recorder.bossKeyRejection == nil, "a repeat is swallowed and decides nothing")
        _ = recorder.handle(try letterEvent(11, "b", .command), from: settings, keyWindow: settings)
        #expect(recorder.bossKeyRejection != nil)
        #expect(recorder.handle(try keyEvent(53, flags: [.control, .option]), from: settings, keyWindow: settings) == nil)
        #expect(committed == 0 && !recorder.isRecordingBossKey && recorder.installedMonitors == 0 && recorder.bossKeyRejection == nil, "Escape ends it whatever the modifiers")
        // An event of another window is neither recorded nor swallowed, and it ends the recording.
        recorder.startBossKey(in: settings) { _ in committed += 1 }
        let elsewhere = window()
        let press = try letterEvent(11, "b", [.control, .option])
        #expect(recorder.handle(press, from: elsewhere, keyWindow: elsewhere) === press)
        #expect(committed == 0 && !recorder.isRecordingBossKey)
    }

    private final class SheetedWindow: NSWindow {
        override var attachedSheet: NSWindow? { NSWindow() }
    }

    @Test func globalHotKeysPairUp() throws {
        _ = NSApplication.shared
        enum Target: CaseIterable { case command, bossKey }
        enum Ending: CaseIterable { case escape, commit, resignKey, beginSheet, close, textEditing, controlTextEditing, stop }
        for target in Target.allCases {
            for ending in Ending.allCases {
                let counter = HotKeyCounter(), stub = Stub()
                let settings = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 100, height: 100), styleMask: [.titled], backing: .buffered, defer: false)
                let field = NSTextView(frame: NSRect(x: 0, y: 0, width: 80, height: 20))
                settings.contentView?.addSubview(field)
                let recorder = FlayerKeyRecorder(bindings: bindings(), environment: stub.environment, globalHotKeys: counter.keys)
                if target == .command { recorder.start(command, in: settings) } else { recorder.startBossKey(in: settings) { _ in } }
                let label = "\(target) / \(ending)"
                #expect(counter.suspended == 1 && counter.resumed == 0, "\(label): paused while recording")
                switch ending {
                case .escape: _ = recorder.handle(try keyEvent(53), from: settings, keyWindow: settings)
                case .commit:
                    let chord = target == .command ? try letterEvent(7, "x", []) : try letterEvent(11, "b", [.control, .option])
                    _ = recorder.handle(chord, from: settings, keyWindow: settings)
                case .resignKey: stub.center.post(name: NSWindow.didResignKeyNotification, object: settings)
                case .beginSheet: stub.center.post(name: NSWindow.willBeginSheetNotification, object: settings)
                case .close: stub.center.post(name: NSWindow.willCloseNotification, object: settings)
                case .textEditing: stub.center.post(name: NSText.didBeginEditingNotification, object: field)
                case .controlTextEditing: stub.center.post(name: NSControl.textDidBeginEditingNotification, object: field)
                case .stop: recorder.stop()
                }
                #expect(recorder.installedMonitors == 0 && recorder.recording == nil && !recorder.isRecordingBossKey, "\(label)")
                #expect(counter.suspended == 1 && counter.resumed == 1, "\(label): back once")
                recorder.stop()
                #expect(counter.suspended == 1 && counter.resumed == 1, "\(label): a second stop changes nothing")
            }
        }
        // Starting over a running recording ends it first: the pairs stay equal.
        let counter = HotKeyCounter(), stub = Stub(), settings = window()
        let recorder = FlayerKeyRecorder(bindings: bindings(), environment: stub.environment, globalHotKeys: counter.keys)
        recorder.start(command, in: settings)
        recorder.startBossKey(in: settings) { _ in }
        recorder.stop()
        #expect(counter.suspended == 2 && counter.resumed == 2)
    }

    @Test func bossKeyRecordingRefusesOverASheetAndMarkedText() throws {
        _ = NSApplication.shared
        let counter = HotKeyCounter(), stub = Stub()
        let recorder = FlayerKeyRecorder(bindings: bindings(), environment: stub.environment, globalHotKeys: counter.keys)
        // No window.
        recorder.startBossKey(in: nil) { _ in }
        #expect(!recorder.isRecordingBossKey && recorder.installedMonitors == 0)
        // A sheet.
        let sheeted = SheetedWindow(contentRect: NSRect(x: 0, y: 0, width: 100, height: 100), styleMask: [.titled], backing: .buffered, defer: false)
        recorder.startBossKey(in: sheeted) { _ in }
        recorder.start(command, in: sheeted)
        #expect(!recorder.isRecordingBossKey && recorder.recording == nil && recorder.installedMonitors == 0)
        // Input-method composition is never cancelled to start a recording.
        let settings = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 200, height: 100), styleMask: [.titled], backing: .buffered, defer: false)
        let editor = NSTextView(frame: NSRect(x: 0, y: 0, width: 100, height: 30))
        settings.contentView?.addSubview(editor)
        try #require(settings.makeFirstResponder(editor))
        editor.setMarkedText("nihao", selectedRange: NSRange(location: 5, length: 0), replacementRange: NSRange(location: NSNotFound, length: 0))
        try #require(editor.hasMarkedText())
        recorder.startBossKey(in: settings) { _ in }
        #expect(!recorder.isRecordingBossKey && recorder.installedMonitors == 0 && editor.hasMarkedText(), "the pinyin is not lost")
        #expect(counter.suspended == 0 && counter.resumed == 0, "nothing was paused for a recording that did not start")
        editor.insertText("你好", replacementRange: editor.markedRange())
        // A field without composition hands the keyboard over and the recording starts.
        recorder.startBossKey(in: settings) { _ in }
        #expect(recorder.isRecordingBossKey && settings.firstResponder !== editor && counter.suspended == 1)
        recorder.stop()
    }

    @Test func resettingKeyboardSettingsLeavesTheBossKey() throws {
        let dir = try ArtworkTestSupport.scratchFolder("boss-key-reset")
        let store = FlayerPreferencesStore(fileURL: dir.appendingPathComponent("prefs.json"))
        store.value.vodEnabled = true
        try store.setVodFeature(.bossKey, enabled: true)
        let saved = try VodBossShortcut(keyCode: 11, modifiers: 7)
        try store.setVodBossShortcut(saved)
        let keys = bindings()
        keys.bind(FlayerKeyChord(key: "x"), to: command)
        keys.useClassicLayout = true
        let ui = FlayerUIState()
        let savedOptions = ui.options
        defer { ui.options = savedOptions }
        ui.options.ignoreDefaultShortcuts = true
        keys.resetKeyboardSettings(ui: ui)
        #expect(keys.customCount == 0 && !ui.options.ignoreDefaultShortcuts)
        #expect(store.value.vodBossShortcut == saved && store.value.featureOptedIn(.bossKey), "the boss key is not one of the four things the reset clears")
    }

    @Test func theReplacedBuiltInStringsAreTranslated() {
        for language in FlayerL10n.Language.allCases where language != .zhHans {
            for key in ["重置键盘设置…", "重置键盘设置？", "内置单键快捷键已停用（设置 › 键盘与鼠标）", "内置单键快捷键已停用：空格、方向键、F、M 等不再起作用；菜单快捷键和自定义键位不受影响。", "%@ 不再是内置的“%@”",
                        "清除所有自定义键位和已移除的键位，关闭经典默认键位，并重新启用内置单键快捷键。", "%@ 是内置的“%@”。再按一次以改用，Esc 取消。"] {
                let translated = FlayerL10n.translation(of: key, in: language)
                #expect(translated != nil && translated != key, "\(language.rawValue): \(key)")
            }
        }
    }
}

// MARK: - Back pill

@Suite("Flayer detail back bar geometry")
struct HomeBackBarGeometryTests {
    private let pillMin: CGFloat = 80

    @Test func thePillAndTheSearchFieldNeverMeetAtAnyWidth() {
        assertNeverMeet(pillMin: pillMin)
    }

    @Test func thePillAndTheSearchFieldNeverMeetAtAnyWidthWithTheRealMinimum() {
        for scale in [CGFloat(1), 1.25] { assertNeverMeet(pillMin: HomeBackBarGeometry.pillMin(textScale: scale)) }
    }

    private func assertNeverMeet(pillMin: CGFloat) {
        for width in stride(from: CGFloat(120), through: 1600, by: 1) {
            let bar = HomeBackBarGeometry.wide(rowWidth: width, pillMin: pillMin, sticky: false)
            let cap = bar.pillCap ?? width
            if bar.showsSearch {
                let search = bar.searchWidth ?? FlayerMetrics.homeSearchWidth
                #expect(search >= FlayerMetrics.homeCompactSearchMin && search <= FlayerMetrics.homeSearchWidth, "width \(width)")
                let searchLeft = (width - search) / 2
                #expect(cap + HomeBackBarGeometry.gap <= searchLeft + 0.001, "width \(width): pill to \(cap), field from \(searchLeft)")
                #expect(cap >= pillMin)
            } else {
                #expect(cap <= width - HomeBackBarGeometry.gap - FlayerMetrics.homeCompactButton + 0.001 || cap == pillMin, "width \(width): the icon button keeps its place")
            }
        }
    }

    @Test func thePillShrinksBeforeTheSearchFieldAndRoomKeepsTheFieldAtFullWidth() {
        let roomy = HomeBackBarGeometry.wide(rowWidth: 1000, pillMin: pillMin, sticky: false)
        #expect(roomy.searchWidth == FlayerMetrics.homeSearchWidth && (roomy.pillCap ?? 0) > pillMin)
        // As the row narrows the cap falls to pillMin while the field still has its 420 pt…
        let tight = HomeBackBarGeometry.wide(rowWidth: FlayerMetrics.homeSearchWidth + 2 * (pillMin + HomeBackBarGeometry.gap), pillMin: pillMin, sticky: false)
        #expect(tight.searchWidth == FlayerMetrics.homeSearchWidth && tight.pillCap == pillMin)
        // …and only then does the field shrink, centred, down to its least width, then give way to the icon.
        let narrower = HomeBackBarGeometry.wide(rowWidth: 300, pillMin: pillMin, sticky: false)
        #expect(narrower.pillCap == pillMin && (narrower.searchWidth ?? 0) < FlayerMetrics.homeSearchWidth && narrower.showsSearch)
        #expect(!HomeBackBarGeometry.wide(rowWidth: 250, pillMin: pillMin, sticky: false).showsSearch)
    }

    @Test func aShortNameIsNotCutAtTheNarrowestWideRow() {
        // 最近播放 in a compact pill is about 100 pt; the wide row exists from a content width of 760 pt less the margins.
        let bar = HomeBackBarGeometry.wide(rowWidth: 696, pillMin: pillMin, sticky: false)
        #expect((bar.pillCap ?? 0) >= 120)
    }

    @Test func theTitleShownAfterThePillLeavesItsShareToTheTitle() {
        let bar = HomeBackBarGeometry.wide(rowWidth: 700, pillMin: pillMin, sticky: true)
        #expect(bar.pillCap == 280 && !bar.showsSearch)
        #expect(HomeBackBarGeometry.wide(rowWidth: 0, pillMin: pillMin, sticky: false).pillCap == nil, "before the first layout pass there is no cap")
        #expect(HomeBackBarGeometry.compactCap(rowWidth: 0, pillMin: pillMin) == nil)
        #expect((HomeBackBarGeometry.compactCap(rowWidth: 500, pillMin: pillMin) ?? 0) >= pillMin)
    }

    @MainActor @Test func theRealMinimumIsTheWidthOfARealPillHoldingFourGlyphsAndTheEllipsis() {
        // A pill with the sample label (what middle truncation leaves of a long name: four glyphs, the ellipsis) is as wide as pillMin,
        // so a regular-weight measurement or a missing ellipsis would no longer match.
        let sample = "雾港的回…"  // l10n-ignore: a measuring sample
        let pill = FlayerPillButton(title: sample, symbol: "chevron.left", style: .secondary, size: .compact, truncationMode: .middle, action: {})
        let width = NSHostingView(rootView: pill).fittingSize.width
        let min = HomeBackBarGeometry.pillMin(textScale: 1)
        #expect(min >= width && min - width <= 3, "pillMin \(min) holds the real pill (\(width)) with at most a point or two to spare")
        let regular = ceil(FlayerMetrics.chipPadding * 2 + FlayerMetrics.capsuleGlyph + FlayerMetrics.capsuleGap
                           + FlayerFit.textWidth(sample, font: FlayerFit.nsFont(.cardCaption)))
        let withoutEllipsis = ceil(FlayerMetrics.chipPadding * 2 + FlayerMetrics.capsuleGlyph + FlayerMetrics.capsuleGap
                                   + FlayerFit.textWidth("雾港的回", font: FlayerFit.nsFont(.cardCaption, emphasized: true)))
        #expect(min >= regular, "measured with the emphasised weight, never narrower than the regular one")
        #expect(min - withoutEllipsis >= 4, "the ellipsis is part of the minimum")
        #expect(HomeBackBarGeometry.pillMin(textScale: 1.25) > min)
    }

    @MainActor @Test func aWidthCapLimitsWithoutWideningOrCentring() {
        func fitting<V: View>(_ view: V) -> NSSize { NSHostingView(rootView: view).fittingSize }
        let short = fitting(FlayerWidthCap(cap: 200) { Color.clear.frame(width: 50, height: 20) })
        #expect(short.width == 50, "a child that fits keeps its own width (a flexible frame would be 200 wide)")
        let long = fitting(FlayerWidthCap(cap: 200) { Color.clear.frame(minWidth: 0, maxWidth: 400, minHeight: 20, maxHeight: 20) })
        #expect(long.width <= 200)
        // In a row, the capped child sits at the leading edge of what it is given.
        let host = NSHostingView(rootView: HStack(spacing: 0) { FlayerWidthCap(cap: 200) { Color.red.frame(width: 50, height: 20) }; Spacer(minLength: 0) }.frame(width: 400, height: 20))
        host.frame = NSRect(x: 0, y: 0, width: 400, height: 20)
        host.layoutSubtreeIfNeeded()
        let rep = host.bitmapImageRepForCachingDisplay(in: host.bounds)!
        host.cacheDisplay(in: host.bounds, to: rep)
        #expect(rep.colorAt(x: 10, y: 10)?.redComponent ?? 0 > 0.9, "painted at the leading edge")
        #expect(rep.colorAt(x: 120, y: 10)?.redComponent ?? 1 < 0.5, "not centred in the cap")
    }
}

@Suite("Flayer strip poster clicks")
@MainActor struct HomeStripPosterWiringTests {
    private func resolver(_ log: Log) -> HomePosterClickResolver {
        HomePosterClickResolver(openDetail: { log.events.append("open:\($0)") }, play: { log.events.append("play") })
    }
    private final class Log { var events: [String] = [] }

    @Test func clickReturnAndCommandReturnFollowTheWallTileRule() {
        let log = Log()
        let r = resolver(log)
        r.press(clickCount: 1)
        HomeStripPoster.pressReturn(command: false, on: r)
        HomeStripPoster.pressReturn(command: true, on: r)
        r.press(clickCount: 2)
        r.press(clickCount: 0)
        #expect(log.events == ["open:true", "open:false", "play", "play", "open:false"],
                "a click opens and arms the double-click, Return opens, ⌘Return plays, a second click plays, a key or VoiceOver press opens without arming")
    }
}
