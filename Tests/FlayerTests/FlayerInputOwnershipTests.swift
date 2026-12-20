import AppKit
import Foundation
import Observation
import Testing
import WebKit
@testable import Flayer

@Suite("Input ownership between playback, auxiliary windows and shortcut recording", .serialized)
@MainActor struct FlayerInputOwnershipTests {
    private let rect = NSRect(x: 0, y: 0, width: 240, height: 90)
    private func key(_ code: UInt16, _ chars: String, _ window: NSWindow?, repeat repeated: Bool = false) throws -> NSEvent {
        try #require(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0,
                                     windowNumber: window?.windowNumber ?? 0, context: nil, characters: chars,
                                     charactersIgnoringModifiers: chars, isARepeat: repeated, keyCode: code))
    }

    @Test func auxiliaryAndInputCandidateWindowsNeverRunPlayerCommands() throws {
        _ = NSApplication.shared
        let player = PlayerWindow(contentRect: rect, styleMask: [.titled], backing: .buffered, defer: false)
        let auxiliary = NSWindow(contentRect: rect, styleMask: [.titled], backing: .buffered, defer: false)
        let panel = NSPanel(contentRect: rect, styleMask: [.titled], backing: .buffered, defer: false)
        var actions: [CommandID] = []
        let manager = HotkeyManager(hotkeys: .init()) { actions.append($0) }
        for target in [auxiliary, panel] {
            for (code, text) in [(UInt16(46), "m"), (49, " "), (36, "\r"), (123, "\u{f702}")] {
                #expect(!manager.handle(try key(code, text, target), keyWindow: target))
            }
        }
        #expect(!manager.handle(try key(46, "m", panel), keyWindow: player))
        #expect(!manager.handle(try key(46, "m", player), keyWindow: auxiliary))
        #expect(!manager.handle(try key(46, "m", nil), keyWindow: nil))
        #expect(actions.isEmpty)
        #expect(manager.handle(try key(46, "m", player), keyWindow: player))
        #expect(actions == [.mute])
    }

    @Test func auxiliaryWebEditorCommitsChineseWithoutMutingOrStartingPlayback() async throws {
        _ = NSApplication.shared
        let window = NSWindow(contentRect: rect, styleMask: [.titled], backing: .buffered, defer: false)
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .nonPersistent()
        let web = WKWebView(frame: rect, configuration: configuration)
        window.contentView?.addSubview(web)
        // Same native input chain as an OAuth login page, without opening any site or reading an account.
        web.loadHTMLString("<meta charset=utf-8><input id=q autocomplete=off>", baseURL: nil)
        var ready = false
        for _ in 0..<100 {
            ready = (try? await web.evaluateJavaScript("document.querySelector('#q')?.focus(); document.activeElement?.id === 'q'")) as? Bool == true
            if ready { break }
            try await Task.sleep(nanoseconds: 50_000_000)
        }
        try #require(ready)
        try #require(window.makeFirstResponder(web))
        let client = try #require(window.firstResponder as? NSTextInputClient)
        try #require(!(window.firstResponder is NSTextView))
        var actions: [CommandID] = []
        let manager = HotkeyManager(hotkeys: .init()) { actions.append($0) }
        let none = NSRange(location: NSNotFound, length: 0)
        client.setMarkedText("ming", selectedRange: NSRange(location: 4, length: 0), replacementRange: none)
        for (code,text) in [(UInt16(46),"m"),(49," "),(36,"\r"),(124,"\u{f703}")] {
            #expect(!manager.handle(try key(code, text, window), keyWindow: window))
        }
        client.insertText("明", replacementRange: none)
        var value = ""
        for _ in 0..<100 {
            value = (try? await web.evaluateJavaScript("document.getElementById('q').value")) as? String ?? ""
            if value == "明" { break }
            try await Task.sleep(nanoseconds: 50_000_000)
        }
        #expect(value == "明")
        #expect(actions.isEmpty)
    }

    @Test func modernSearchOverlayAndKeyboardFocusedControlsKeepTheirKeys() async throws {
        _ = NSApplication.shared
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let db = MediaLibrary(databaseURL: folder.appendingPathComponent("library.sqlite"))
        let c = PlaybackCoordinator(configuration: .init(softwareRendering: true, audioEnabled: false, persistHistory: false),
            playlist: PlaylistStore(fileURL: folder.appendingPathComponent("playlist.json")), library: db)
        let owner = FlayerWindowController(session: FlayerSession(controller: c))
        defer { db.close(); try? FileManager.default.removeItem(at: folder); withExtendedLifetime(owner) {} }
        let window = try #require(owner.window)
        var actions: [CommandID] = []
        let manager = HotkeyManager(hotkeys: .init()) { actions.append($0) }
        owner.session.ui.overlay = .palette
        #expect(!manager.handle(try key(46, "m", window), keyWindow: window))
        #expect(!manager.handle(try key(49, " ", window), keyWindow: window))
        owner.session.ui.overlay = .none
        owner.session.ui.keyboardFocus.setFocusMovedByKeyboard(true)
        owner.session.ui.keyboardFocus.set(UUID(), focused: true)
        #expect(!manager.handle(try key(49, " ", window), keyWindow: window))
        owner.session.ui.keyboardFocus.clear()
        #expect(manager.handle(try key(46, "m", window), keyWindow: window))
        #expect(actions == [.mute])
        await c.shutdown()
    }

    /// The recorder's monitor and notification centre are replaced, so no test touches the live event system.
    private final class RecorderStub {
        var handlers: [Int: (NSEvent) -> NSEvent?] = [:]
        var added = 0, removed = 0
        var nextToken = 0
        var center = NotificationCenter()
        var environment: FlayerKeyRecorder.Environment {
            .init(addMonitor: { [self] handler in added += 1; nextToken += 1; handlers[nextToken] = handler; return nextToken },
                  removeMonitor: { [self] token in removed += 1; handlers[token as! Int] = nil }, center: center)
        }
    }

    /// Was `recorderCapturesOneFreshKeyOnlyInItsWindow` on `FlayerShortcutCapture` (begin/consume with a delivery closure); the recorder
    /// binds the chord itself, so "delivered" is now the binding in the store. Every condition of the old test is kept: the window
    /// checks (event window and key window), the replaced arming, the swallowed repeat, one commit per fresh key, the built-in key
    /// asked once and taken on the second fresh press, Escape, and no window.
    @Test func recorderCapturesOneFreshKeyOnlyInItsWindow() throws {
        _ = NSApplication.shared
        let settings = NSWindow(contentRect: rect, styleMask: [.titled], backing: .buffered, defer: false)
        let player = PlayerWindow(contentRect: rect, styleMask: [.titled], backing: .buffered, defer: false)
        let store = FlayerKeyBindings(defaults: TemporaryDefaults.make())
        let stub = RecorderStub()
        let recorder = FlayerKeyRecorder(bindings: store, environment: stub.environment)
        defer { recorder.stop() }
        let a = FlayerCommandID(rawValue: "test.a"), b = FlayerCommandID(rawValue: "test.b")
        func arm(_ id: FlayerCommandID) { recorder.start(id, in: settings) }
        arm(a)
        let fromPlayer = try key(46, "m", player)
        #expect(recorder.handle(fromPlayer, from: player, keyWindow: player) === fromPlayer)
        #expect(recorder.recording == nil && store.chord(for: a) == nil && stub.handlers.isEmpty)
        arm(a)
        let spaceFromPlayer = try key(49, " ", player)
        #expect(recorder.handle(spaceFromPlayer, from: player, keyWindow: settings) === spaceFromPlayer)
        #expect(recorder.recording == nil)
        arm(a); arm(b)
        #expect(stub.handlers.count == 1 && recorder.installedMonitors == 1, "arming again replaces the monitor")
        // A repeat is consumed: it is neither a choice nor the second press.
        #expect(recorder.handle(try key(7, "x", settings, repeat: true), from: settings, keyWindow: settings) == nil)
        #expect(store.chord(for: b) == nil && recorder.recording == b)
        let intended = try key(7, "x", settings)
        #expect(recorder.handle(intended, from: settings, keyWindow: settings) == nil)
        #expect(store.chord(for: b)?.key == "x" && recorder.recording == nil && stub.handlers.isEmpty)
        #expect(recorder.handle(intended, from: settings, keyWindow: settings) === intended, "one key, one commit")
        #expect(store.chord(for: b)?.key == "x" && store.chord(for: a) == nil)
        // A built-in key is asked once, never confirmed by a repeat, and taken on the second fresh press.
        arm(a)
        let first = try key(46, "m", settings)
        #expect(recorder.handle(first, from: settings, keyWindow: settings) == nil)
        #expect(recorder.confirmation?.builtIn == .mute && store.chord(for: a) == nil && recorder.recording == a)
        #expect(recorder.handle(try key(46, "m", settings, repeat: true), from: settings, keyWindow: settings) == nil)
        #expect(store.chord(for: a) == nil && recorder.confirmation != nil, "a held key does not confirm")
        #expect(recorder.handle(try key(46, "m", settings), from: settings, keyWindow: settings) == nil)
        #expect(store.chord(for: a)?.key == "m" && recorder.recording == nil && recorder.result?.replacedBuiltIn == .mute)
        // Escape cancels and is consumed.
        arm(b)
        #expect(recorder.handle(try key(53, "\u{1b}", settings), from: settings, keyWindow: settings) == nil)
        #expect(recorder.recording == nil && stub.handlers.isEmpty && store.chord(for: b)?.key == "x")
        // No window at all: nothing is armed, and an event without a window never records.
        recorder.start(a, in: nil)
        #expect(recorder.recording == nil && recorder.installedMonitors == 0)
        arm(a)
        let orphan = try key(7, "x", nil)
        #expect(recorder.handle(orphan, from: nil, keyWindow: nil) === orphan)
        #expect(recorder.recording == nil && stub.added == stub.removed)
    }

    /// Was `recorderCancelsOnWindowLifecycleAndReturnsMarkedTextToNativeField` on `FlayerShortcutCapture`; the same conditions
    /// against the recorder, with its injected notification centre.
    @Test func recorderCancelsOnWindowLifecycleAndReturnsMarkedTextToNativeField() throws {
        _ = NSApplication.shared
        let window = NSWindow(contentRect: rect, styleMask: [.titled], backing: .buffered, defer: false)
        let other = NSWindow(contentRect: rect, styleMask: [.titled], backing: .buffered, defer: false)
        let stub = RecorderStub()
        let store = FlayerKeyBindings(defaults: TemporaryDefaults.make())
        let recorder = FlayerKeyRecorder(bindings: store, environment: stub.environment)
        defer { recorder.stop() }
        let command = FlayerCommandID(rawValue: "test.input")
        func arm() { recorder.start(command, in: window) }
        for note in [NSWindow.didResignKeyNotification, NSWindow.willBeginSheetNotification, NSWindow.willCloseNotification] {
            arm()
            stub.center.post(name: note, object: other)
            #expect(recorder.recording == command)
            stub.center.post(name: note, object: window)
            #expect(recorder.recording == nil && recorder.installedMonitors == 0, "\(note.rawValue)")
        }
        let editor = NSTextView(frame: rect)
        window.contentView?.addSubview(editor)
        arm()
        try #require(window.makeFirstResponder(editor))
        editor.setMarkedText("nihao", selectedRange: NSRange(location: 5, length: 0), replacementRange: NSRange(location: NSNotFound, length: 0))
        try #require(editor.hasMarkedText())
        let space = try key(49, " ", window)
        #expect(recorder.handle(space, from: window, keyWindow: window) === space, "the native field gets the key back")
        #expect(recorder.recording == nil && store.chord(for: command) == nil)
        arm()
        #expect(recorder.recording == nil, "don't cancel a native composition in order to start recording")
        editor.insertText("你好", replacementRange: editor.markedRange())
        #expect(editor.string == "你好" && !editor.hasMarkedText())
    }

    /// Was the behaviour of `FlayerShortcutCapture`: a key press that cannot form a chord (no special key, no character) is not the
    /// recorder's, so it goes on to the window; the recording stays armed and nothing is bound.
    @Test func recorderLetsAKeyThatCannotFormAChordThrough() throws {
        _ = NSApplication.shared
        let window = NSWindow(contentRect: rect, styleMask: [.titled], backing: .buffered, defer: false)
        let store = FlayerKeyBindings(defaults: TemporaryDefaults.make())
        let stub = RecorderStub()
        let recorder = FlayerKeyRecorder(bindings: store, environment: stub.environment)
        defer { recorder.stop() }
        let command = FlayerCommandID(rawValue: "test.nochord")
        recorder.start(command, in: window)
        let bare = try key(63, "", window)
        #expect(FlayerKeyChord(event: bare) == nil)
        #expect(recorder.handle(bare, from: window, keyWindow: window) === bare)
        #expect(recorder.recording == command && store.chord(for: command) == nil)
    }

    @Test func recorderEndsWhenTextEditingBeginsInItsWindowAndOnlyThere() throws {
        _ = NSApplication.shared
        let window = NSWindow(contentRect: rect, styleMask: [.titled], backing: .buffered, defer: false)
        let other = NSWindow(contentRect: rect, styleMask: [.titled], backing: .buffered, defer: false)
        let stub = RecorderStub()
        let recorder = FlayerKeyRecorder(bindings: FlayerKeyBindings(defaults: TemporaryDefaults.make()), environment: stub.environment)
        defer { recorder.stop() }
        let command = FlayerCommandID(rawValue: "test.edit")
        let inWindow = NSTextView(frame: rect), inOther = NSTextView(frame: rect)
        window.contentView?.addSubview(inWindow)
        other.contentView?.addSubview(inOther)
        for (name, name2) in [(NSText.didBeginEditingNotification, "NSText"), (NSControl.textDidBeginEditingNotification, "NSControl")] {
            recorder.start(command, in: window)
            stub.center.post(name: name, object: inOther)
            #expect(recorder.recording == command, "\(name2): another window's editing is not ours")
            stub.center.post(name: name, object: inWindow)
            #expect(recorder.recording == nil && recorder.installedMonitors == 0, "\(name2)")
        }
    }

    @Test func recorderResignsAnIdleFieldEditorToStartAndNeverEndsUpWithTwoMonitorsOrALeak() throws {
        _ = NSApplication.shared
        let window = NSWindow(contentRect: rect, styleMask: [.titled], backing: .buffered, defer: false)
        let stub = RecorderStub()
        let store = FlayerKeyBindings(defaults: TemporaryDefaults.make())
        let command = FlayerCommandID(rawValue: "test.resign")
        let editor = NSTextView(frame: rect)
        window.contentView?.addSubview(editor)
        try #require(window.makeFirstResponder(editor))
        var recorder: FlayerKeyRecorder? = FlayerKeyRecorder(bindings: store, environment: stub.environment)
        recorder?.start(command, in: window)
        #expect(recorder?.recording == command, "a field editor without composition resigns")
        #expect(window.firstResponder !== editor)
        // The monitor and the observers go before the binding changes.
        final class Probe: @unchecked Sendable { var monitors: Int?; var measure: (() -> Int)? }
        let probe = Probe()
        probe.measure = { [weak recorder] in recorder?.installedMonitors ?? -1 }
        withObservationTracking { _ = store.chord(for: command) } onChange: {
            MainActor.assumeIsolated { probe.monitors = probe.measure?() }
        }
        let x = try key(7, "x", window)
        #expect(recorder?.handle(x, from: window, keyWindow: window) == nil)
        #expect(store.chord(for: command)?.key == "x")
        #expect(probe.monitors == 0, "the monitor is removed before the binding is committed")
        // Dropping a recorder that is still armed removes its monitor and observers.
        recorder?.start(command, in: window)
        try #require(stub.handlers.count == 1)
        stub.center.post(name: NSWindow.didBecomeKeyNotification, object: window)
        recorder = nil
        #expect(stub.handlers.isEmpty && stub.added == stub.removed, "deinit removes what stop() has not")
    }

    @Test func theHostedRootObservesTheEventsOfItsWindowItsSheetsAndItsChildWindows() throws {
        _ = NSApplication.shared
        final class Sheet: NSWindow { weak var fakeParent: NSWindow?; override var sheetParent: NSWindow? { fakeParent } }
        final class Child: NSWindow { weak var fakeParent: NSWindow?; override var parent: NSWindow? { get { fakeParent } set { fakeParent = newValue } } }
        let host = NSWindow(contentRect: rect, styleMask: [.titled], backing: .buffered, defer: false)
        let stranger = NSWindow(contentRect: rect, styleMask: [.titled], backing: .buffered, defer: false)
        let sheet = Sheet(contentRect: rect, styleMask: [.titled], backing: .buffered, defer: false)
        let popover = Child(contentRect: rect, styleMask: [.titled], backing: .buffered, defer: false)
        sheet.fakeParent = host
        popover.fakeParent = host
        func should(_ window: NSWindow?, keyWindow: NSWindow? = nil) throws -> Bool {
            FlayerInputOwnership.shouldObserve(try key(36, "\r", window), keyWindow: keyWindow, forHost: host)
        }
        #expect(try should(host))
        #expect(try should(sheet), "the sheet's event belongs to the window it hangs from")
        #expect(try should(popover), "so does a child window")
        #expect(try should(nil, keyWindow: host), "an input-method candidate panel delivers while the host is key")
        #expect(try should(stranger, keyWindow: sheet))
        #expect(try !should(stranger))
        #expect(try !should(nil, keyWindow: stranger))
        #expect(try !should(nil))
        let up = try #require(NSEvent.keyEvent(with: .keyUp, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: host.windowNumber,
                                               context: nil, characters: "\r", charactersIgnoringModifiers: "\r", isARepeat: false, keyCode: 36))
        #expect(!FlayerInputOwnership.shouldObserve(up, keyWindow: host, forHost: host), "only a key press latches composition")
        // The passive monitor is the one that calls it, and its focus test is the shared one.
        let source = try String(contentsOf: FlayerLocalizationTests.root.appendingPathComponent("Sources/Flayer/Flayer/DesignSystem/FlayerHostedRoot.swift"), encoding: .utf8)
        #expect(source.contains("FlayerInputOwnership.shouldObserve(") && source.contains("FlayerInputOwnership.observe(event"))
        #expect(source.contains("FlayerInputOwnership.isEditing(in: window)") && !source.contains("as? NSTextView") && !source.contains("is NSTextView"))
    }

    @Test func thePlayerWindowLatchesCompositionAndKeepsEveryKeyFromThePlayerWhileAFieldIsEdited() async throws {
        _ = NSApplication.shared
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let db = MediaLibrary(databaseURL: folder.appendingPathComponent("library.sqlite"))
        let c = PlaybackCoordinator(configuration: .init(softwareRendering: true, audioEnabled: false, persistHistory: false),
            playlist: PlaylistStore(fileURL: folder.appendingPathComponent("playlist.json")), library: db)
        let owner = FlayerWindowController(session: FlayerSession(controller: c))
        defer { db.close(); try? FileManager.default.removeItem(at: folder); withExtendedLifetime(owner) {} }
        let window = try #require(owner.window)
        let editor = NSTextView(frame: rect)
        window.contentView?.addSubview(editor)
        try #require(window.makeFirstResponder(editor))
        // A Return that confirms a candidate: latched by the controller's monitor, no HotkeyManager anywhere.
        editor.setMarkedText("tian", selectedRange: NSRange(location: 4, length: 0), replacementRange: NSRange(location: NSNotFound, length: 0))
        let candidateReturn = try key(36, "\r", window)
        #expect(owner.handleMonitored(candidateReturn, in: window) === candidateReturn)
        editor.insertText("天", replacementRange: editor.markedRange())
        #expect(!editor.hasMarkedText())
        #expect(FlayerInputOwnership.isComposing(event: candidateReturn, keyWindow: window), "still the composing Return after the candidate is committed")
        let explicitReturn = try key(36, "\r", window)
        #expect(owner.handleMonitored(explicitReturn, in: window) === explicitReturn)
        #expect(!FlayerInputOwnership.isComposing(event: explicitReturn, keyWindow: window))
        // A text field (its field editor) and a web view keep Space, F7, the arrows and Return from the player.
        let field = NSTextField(frame: rect)
        window.contentView?.addSubview(field)
        try #require(window.makeFirstResponder(field))
        try #require(FlayerInputOwnership.isEditing(in: window))
        for code: UInt16 in [49, 98, 123, 124, 125, 126, 36] {
            let event = try key(code, " ", window)
            #expect(owner.handleMonitored(event, in: window) === event, "keyCode \(code) stays with the field")
        }
        let web = WKWebView(frame: rect, configuration: WKWebViewConfiguration())
        window.contentView?.addSubview(web)
        try #require(window.makeFirstResponder(web))
        try #require(FlayerInputOwnership.isEditing(in: window))
        for code: UInt16 in [49, 98, 123, 36] {
            let event = try key(code, " ", window)
            #expect(owner.handleMonitored(event, in: window) === event, "keyCode \(code) stays with the web view")
        }
        await c.shutdown()
    }

    @Test func committingCandidateDoesNotAlsoSubmitOrDismissForTheSameReturn() throws {
        _ = NSApplication.shared
        let window = PlayerWindow(contentRect: rect, styleMask: [.titled], backing: .buffered, defer: false)
        let editor = NSTextView(frame: rect)
        window.contentView?.addSubview(editor)
        try #require(window.makeFirstResponder(editor))
        editor.setMarkedText("tian", selectedRange: NSRange(location: 4, length: 0), replacementRange: NSRange(location: NSNotFound, length: 0))
        let candidateReturn = try key(36, "\r", window)
        let legacy = HotkeyManager(hotkeys: .init()) { _ in Issue.record("player should not act") }
        #expect(!legacy.handle(candidateReturn, keyWindow: window))
        editor.insertText("天", replacementRange: editor.markedRange())
        #expect(!editor.hasMarkedText() && editor.string == "天")
        #expect(FlayerInputOwnership.isComposing(event: candidateReturn, keyWindow: window))
        let explicitReturn = try key(36, "\r", window)
        #expect(!legacy.handle(explicitReturn, keyWindow: window))
        #expect(!FlayerInputOwnership.isComposing(event: explicitReturn, keyWindow: window))
    }

    @Test func deleteDialogDoesNotStealAnotherWindowsEscape() throws {
        _ = NSApplication.shared
        let yetToBePresented = VodSourceDialogs.deleteAlert(name: "Example").alert.window
        // NSAlert's deferred private panel has windowNumber == -1 until runModal orders it.
        // Do not raise a modal in the user's session. Exercise real, routable native panel events;
        // the existing VOD alert tests cover the actual button order and safe cancel action.
        let modal = NSPanel(contentRect: rect, styleMask: [.titled], backing: .buffered, defer: false)
        let other = NSWindow(contentRect: rect, styleMask: [.titled], backing: .buffered, defer: false)
        #expect(!VodSourceDialogs.cancelsDelete(try key(53, "\u{1b}", nil), in: yetToBePresented))
        #expect(!VodSourceDialogs.cancelsDelete(try key(53, "\u{1b}", other), in: modal))
        #expect(!VodSourceDialogs.cancelsDelete(try key(53, "\u{1b}", nil), in: modal))
        #expect(!VodSourceDialogs.cancelsDelete(try key(36, "\r", modal), in: modal))
        #expect(VodSourceDialogs.cancelsDelete(try key(53, "\u{1b}", modal), in: modal))
    }

    @Test func classicPlaybackMenuDoesNotInstallAnUnscopedSpaceShortcut() throws {
        _ = NSApplication.shared
        let play = try #require(MenuBuilder.playbackMenuItem().submenu?.items.first)
        #expect(play.action == #selector(MenuActions.playPause), "The menu item remains clickable")
        #expect(play.keyEquivalent.isEmpty, "Bare Space must be routed by the scoped player monitor, never a main-menu equivalent")
        let player = PlayerWindow(contentRect: rect, styleMask: [.titled], backing: .buffered, defer: false)
        var actions: [CommandID] = []
        let manager = HotkeyManager(hotkeys: .init()) { actions.append($0) }
        #expect(manager.handle(try key(49, " ", player), keyWindow: player))
        #expect(actions == [.playPause])
    }
}
