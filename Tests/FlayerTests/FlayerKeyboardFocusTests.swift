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
        #expect(controller.keyContext(in: window).controlFocused, "the tracker alone marks a focused control")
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
