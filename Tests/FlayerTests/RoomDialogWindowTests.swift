import AppKit
import SwiftUI
import Testing
@testable import Flayer

/// No test leaves a dialog on the screen. One that is left is `FlayerDialog.frontDialogWindow` for the tests after it, which then close
/// the wrong one and wait for their own for ever.
struct LeavesNoDialog: TestTrait, SuiteTrait, TestScoping {
    var isRecursive: Bool { true }

    func provideScope(for test: Test, testCase: Test.Case?, performing function: @Sendable () async throws -> Void) async throws {
        try await function()
        await MainActor.run {
            #expect(FlayerDialog.frontDialogWindow == nil, "\(test.name) leaves a dialog open")
            // So that only this test fails for it.
            while let left = FlayerDialog.frontDialogWindow { left.close() }
        }
    }
}

/// Dialogs and lists over the main window: they lie exactly over it, keep the keys and the clicks to themselves, answer every way of
/// ending once, and give everything back.
@Suite("Dialogs over a window", .serialized, LeavesNoDialog())
@MainActor struct RoomDialogWindowTests {
    private func window(_ size: CGSize) -> NSWindow {
        _ = NSApplication.shared
        let window = NSWindow(contentRect: NSRect(origin: NSPoint(x: 40, y: 40), size: size), styleMask: [.titled, .closable, .resizable, .fullSizeContentView],
                              backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.animationBehavior = .none
        window.orderFront(nil)
        return window
    }

    private func settle(_ seconds: Double = 0.1) async { try? await Task.sleep(for: .seconds(seconds)) }

    private final class Result<Value> { var value: Value??  }

    /// What the dialog answered. A dialog that never answers fails the test instead of holding it for ever.
    private func ended<Value: Sendable>(_ task: Task<Value?, Never>, within seconds: Double = 5, line: Int = #line) async -> Value? {
        let result = Result<Value>()
        Task { @MainActor in result.value = .some(await task.value) }
        let end = ContinuousClock.now + .seconds(seconds)
        while result.value == nil, ContinuousClock.now < end { await settle(0.01) }
        if result.value == nil { Issue.record("no answer after \(seconds) s (line \(line))") }
        return result.value ?? nil
    }

    private func key(_ code: UInt16, _ characters: String, in window: NSWindow) throws -> NSEvent {
        try #require(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: window.windowNumber, context: nil,
                                      characters: characters, charactersIgnoringModifiers: characters, isARepeat: false, keyCode: code))
    }

    private func ask(_ host: NSWindow?, destructive: Bool = false, shown: @escaping (NSPanel) -> Void) -> Task<Bool?, Never> {
        Task { @MainActor in
            await FlayerDialog.run(window: host, presented: shown) { finish in
                FlayerDialogFrame(title: "Title", message: "Message", isDestructive: destructive, onCancel: { finish(false) }, onConfirm: { finish(true) }) { Text("form") }
            }
        }
    }

    @Test func aDialogLiesExactlyOverAWindowThatHasRoomAndFollowsIt() async throws {
        let host = window(CGSize(width: 900, height: 700)); defer { host.close() }
        var panel: NSPanel?
        let answer = ask(host) { panel = $0 }
        await settle()
        let dialog = try #require(panel as? FlayerDialogPanel)
        #expect(dialog.parent === host && dialog.sheetParent == nil && dialog.frame == host.frame)
        #expect(!dialog.isOpaque && !dialog.hasShadow, "nothing of its own to see")
        #expect(dialog.canBecomeKey && !dialog.canBecomeMain)
        host.setFrame(NSRect(x: 60, y: 30, width: 1000, height: 640), display: false)
        await settle()
        #expect(dialog.frame == host.frame, "\(dialog.frame) \(host.frame)")
        // A dialog that wants to grow with its page (`setContentSize`) leaves the cover as it is.
        dialog.setContentSize(NSSize(width: 100, height: 100))
        #expect(dialog.frame == host.frame)
        #expect(FlayerDialog.frontDialogWindow === dialog)
        dialog.close()
        #expect(await ended(answer) == nil)
        #expect(FlayerDialog.frontDialogWindow == nil)
    }

    @Test func returnAndEscapeAnswerAndTheDialogIsGoneAfterIt() async throws {
        let host = window(CGSize(width: 900, height: 700)); defer { host.close() }
        for (destructive, code, characters, wanted) in [(false, UInt16(36), "\r", true), (false, 53, "\u{1b}", false), (true, 36, "\r", false), (true, 53, "\u{1b}", false)] {
            var panel: NSPanel?
            let answer = ask(host, destructive: destructive) { panel = $0 }
            await settle()
            let dialog = try #require(panel)
            #expect(dialog.performKeyEquivalent(with: try key(code, characters, in: dialog)))
            #expect(await ended(answer) == wanted, "destructive \(destructive), key \(code)")
            await settle(0.4)
            #expect(!dialog.isVisible && host.childWindows?.isEmpty != false)
        }
    }

    @Test func theWindowClosingCancelsTheDialogOnce() async throws {
        let host = window(CGSize(width: 900, height: 700))
        var panel: NSPanel?
        let answer = ask(host) { panel = $0 }
        await settle()
        try #require(panel?.parent === host)
        host.close()
        host.close()
        #expect(await ended(answer) == nil)
        await settle()
        #expect(panel?.isVisible == false)
    }

    @Test func aDialogOverADialogTakesItsPlaceAndGivesItBack() async throws {
        let host = window(CGSize(width: 900, height: 700)); defer { host.close() }
        var first: NSPanel?, second: NSPanel?
        let one = ask(host) { first = $0 }
        await settle()
        let lower = try #require(first)
        // Opened with the first dialog's own window, as a form does.
        let two = ask(lower) { second = $0 }
        await settle()
        let upper = try #require(second)
        #expect(upper.parent === host && upper.frame == host.frame)
        #expect(lower.contentView?.alphaValue == 0, "two dialogs never lie over each other")
        #expect(upper.performKeyEquivalent(with: try key(36, "\r", in: upper)))
        #expect(await ended(two) == true)
        await settle()
        #expect(lower.contentView?.alphaValue == 1 && lower.isVisible)
        #expect(lower.performKeyEquivalent(with: try key(53, "\u{1b}", in: lower)))
        #expect(await ended(one) == false)
    }

    @Test func aWindowTooSmallForADialogGetsASheet() {
        let small = window(CGSize(width: 400, height: 260)); defer { small.close() }
        let large = window(CGSize(width: 900, height: 700)); defer { large.close() }
        #expect(FlayerDialog.place(for: small) == .sheet(small))
        #expect(FlayerDialog.place(for: large) == .over(large))
        #expect(FlayerDialog.place(for: nil) == .panel)
        large.orderOut(nil)
        #expect(FlayerDialog.place(for: large) == .panel)
    }

    @Test func theDialogHidesThePageAndSoftensTheGroundOnlyWhileItIsThere() async throws {
        let host = window(CGSize(width: 900, height: 700)); defer { host.close() }
        let stage = RoomStage(), cover = RoomCover()
        stage.setFocus(.list)
        let surroundings = RoomSurroundings(stage: stage, cover: cover)
        host.contentView = NSHostingView(rootView: Color.clear.background(RoomSurroundingsAnchor(surroundings: surroundings)))
        await settle()
        #expect(RoomSurroundings.of(host) === surroundings)
        var panel: NSPanel?
        let answer = ask(host) { panel = $0 }
        await settle()
        #expect(cover.isCovered && stage.focus == .soft)
        panel?.close()
        _ = await ended(answer)
        #expect(!cover.isCovered && stage.focus == .list)
    }

    @Test func aPageThatChangesUnderACoverIsShownItsOwnWayAfterwards() {
        let stage = RoomStage(), id = UUID()
        stage.setCovered(id, true)
        #expect(stage.focus == .soft)
        stage.setFocus(.list)
        #expect(stage.focus == .soft)
        stage.setCovered(id, false)
        #expect(stage.focus == .list)
    }

    /// The tests run in a process that is never the active application, where no window is ever the key window. This stands in for the
    /// system's answer to `makeKey`, with the calls and notifications a real change has, and is taken back at the end.
    @MainActor private final class Keys {
        private(set) weak var window: NSWindow?
        private var kept: [(Method, IMP)] = []

        init() {
            let make: @convention(block) (NSWindow) -> Void = { [weak self] window in MainActor.assumeIsolated { self?.give(window) } }
            let front: @convention(block) (NSWindow, AnyObject?) -> Void = { [weak self] window, _ in MainActor.assumeIsolated { window.orderFront(nil); self?.give(window) } }
            let isKey: @convention(block) (NSWindow) -> Bool = { [weak self] window in MainActor.assumeIsolated { self?.window === window } }
            let current: @convention(block) (NSApplication) -> NSWindow? = { [weak self] _ in MainActor.assumeIsolated { self?.window } }
            replace(NSWindow.self, #selector(NSWindow.makeKey), make)
            replace(NSWindow.self, #selector(NSWindow.makeKeyAndOrderFront(_:)), front)
            replace(NSWindow.self, #selector(getter: NSWindow.isKeyWindow), isKey)
            replace(NSApplication.self, #selector(getter: NSApplication.keyWindow), current)
        }

        private func replace(_ type: AnyClass, _ selector: Selector, _ block: Any) {
            guard let method = class_getInstanceMethod(type, selector) else { return }
            kept.append((method, method_setImplementation(method, imp_implementationWithBlock(block))))
        }

        /// nil: another application comes to the front.
        func give(_ next: NSWindow?) {
            guard next !== window else { return }
            let last = window
            window = next
            last?.resignKey()
            next?.becomeKey()
        }

        func end() { for (method, implementation) in kept { method_setImplementation(method, implementation) }; kept = [] }
    }

    // MARK: The window's own controls

    /// A window that notes what it is asked to do instead of doing it.
    private final class Recorder: NSWindow {
        var asked: [String] = []
        override var canBecomeKey: Bool { true }
        override func performDrag(with event: NSEvent) { asked.append("drag") }
        override func performMiniaturize(_ sender: Any?) { asked.append("miniaturize") }
        override func performZoom(_ sender: Any?) { asked.append("zoom") }
        override func toggleFullScreen(_ sender: Any?) { asked.append("fullscreen") }
        override func performClose(_ sender: Any?) { asked.append("close") }
    }

    private func recorder(_ size: CGSize = CGSize(width: 900, height: 700)) -> Recorder {
        _ = NSApplication.shared
        let window = Recorder(contentRect: NSRect(origin: NSPoint(x: 40, y: 40), size: size),
                              styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.animationBehavior = .none
        window.collectionBehavior = [.fullScreenPrimary]
        window.toolbar = NSToolbar()
        window.toolbarStyle = .unified
        window.orderFront(nil)
        return window
    }

    private func press(_ window: NSWindow, at point: NSPoint, clicks: Int = 1) throws {
        window.sendEvent(try #require(NSEvent.mouseEvent(with: .leftMouseDown, location: point, modifierFlags: [], timestamp: 0, windowNumber: window.windowNumber,
                                                         context: nil, eventNumber: 0, clickCount: clicks, pressure: 1)))
    }

    @Test func theTopOfTheDialogMovesTheWindowAndItsButtonsAndMenuItemsActOnIt() async throws {
        let host = recorder(); defer { host.close() }
        var panel: NSPanel?
        let answer = ask(host) { panel = $0 }
        await settle()
        let dialog = try #require(panel as? FlayerDialogPanel)
        let strip = host.frame.height - host.contentLayoutRect.maxY
        #expect(strip >= 28)
        try press(dialog, at: NSPoint(x: 450, y: 700 - strip / 2))
        #expect(host.asked == ["drag"])
        try press(dialog, at: NSPoint(x: 450, y: 700 - strip / 2), clicks: 2)
        #expect(host.asked.count == (FlayerDialogTitleAction.system == .none ? 1 : 2), "\(host.asked)")
        host.asked = []
        // The yellow and the green one are there and work; the red one is off, as under a sheet.
        let buttons = try [NSWindow.ButtonType.closeButton, .miniaturizeButton, .zoomButton].map { try #require(dialog.standardWindowButton($0)) }
        #expect(buttons.map(\.isHidden) == [false, false, false] && buttons.map(\.isEnabled) == [false, true, true], "\(buttons.map(\.isHidden)) \(buttons.map(\.isEnabled))")
        let theirs = try #require(host.standardWindowButton(.zoomButton))
        #expect(buttons[2].convert(buttons[2].bounds, to: nil) == theirs.convert(theirs.bounds, to: nil), "over the window's own")
        for button in buttons[1...] { NSApp.sendAction(try #require(button.action), to: button.target, from: button) }
        #expect(host.asked == ["miniaturize", "fullscreen"])
        host.asked = []
        // The menu sends these to the key window.
        dialog.performMiniaturize(nil); dialog.performZoom(nil); dialog.toggleFullScreen(nil)
        #expect(host.asked == ["miniaturize", "zoom", "fullscreen"])
        for action in [#selector(NSWindow.performMiniaturize(_:)), #selector(NSWindow.performZoom(_:)), #selector(NSWindow.toggleFullScreen(_:))] {
            let item = NSMenuItem(title: "", action: action, keyEquivalent: "")
            #expect(dialog.validateMenuItem(item) == host.validateMenuItem(item), "\(action)")
        }
        host.asked = []
        dialog.performClose(nil)
        #expect(host.asked.isEmpty && dialog.isVisible, "closing the window waits for the answer")
        dialog.close()
        _ = await ended(answer)
    }

    @Test func aDoubleClickOnTheTitleBarDoesWhatTheSystemIsSetTo() {
        #expect(FlayerDialogTitleAction(setting: "Minimize") == .miniaturize && FlayerDialogTitleAction(setting: "None") == .none)
        for setting in ["Maximize", "Fill", nil] { #expect(FlayerDialogTitleAction(setting: setting) == .zoom) }
    }

    @Test func aDialogComesBackWithItsWindowFromTheDockAndFromFullScreen() async throws {
        let keys = Keys(); defer { keys.end() }
        let host = recorder(); defer { host.close() }
        var first: NSPanel?, second: NSPanel?
        let one = ask(host) { first = $0 }, two = ask(host) { second = $0 }
        await settle()
        let lower = try #require(first as? FlayerDialogPanel), upper = try #require(second as? FlayerDialogPanel)
        let content = upper.contentView
        // What the system does to the windows over one that goes into the Dock.
        for panel in [upper, lower] { host.removeChildWindow(panel); panel.orderOut(nil) }
        #expect(FlayerDialogPanel.top(over: host) === upper, "still the newest")
        NotificationCenter.default.post(name: NSWindow.didDeminiaturizeNotification, object: host)
        #expect(lower.parent === host && upper.parent === host && upper.isVisible)
        #expect(host.childWindows?.last === upper, "on top of the other one again")
        #expect(upper.frame == host.frame && upper.contentView === content && upper.isKeyWindow)
        lower.makeKey()
        host.setFrame(NSRect(x: 0, y: 0, width: 1000, height: 720), display: false)
        NotificationCenter.default.post(name: NSWindow.didEnterFullScreenNotification, object: host)
        #expect(upper.frame == host.frame && upper.contentView === content && upper.isKeyWindow)
        upper.close(); lower.close()
        _ = await ended(one)
        _ = await ended(two)
    }

    // MARK: Two dialogs

    @Test func theKeysAreAlwaysWithTheDialogThatIsSeen() async throws {
        let keys = Keys(); defer { keys.end() }
        let host = recorder(); defer { host.close() }
        var first: NSPanel?, second: NSPanel?
        let one = ask(host) { first = $0 }
        await settle()
        let lower = try #require(first)
        var lowerAnswered = false
        let watch = Task { @MainActor in let value = await one.value; lowerAnswered = true; return value }
        // Nothing of the application has the keys: it is in the background.
        keys.give(nil)
        let two = ask(host) { second = $0 }
        await settle()
        let upper = try #require(second)
        #expect(upper.isKeyWindow, "a dialog over a dialog takes the keys")
        for hidden in [lower, host] {
            hidden.makeKey()
            #expect(upper.isKeyWindow && !lower.isKeyWindow, "handed on at once")
        }
        // A key press that was already on its way to the hidden one.
        for (code, characters) in [(UInt16(36), "\r"), (53, "\u{1b}")] {
            #expect(!lower.performKeyEquivalent(with: try key(code, characters, in: lower)))
            lower.sendEvent(try key(code, characters, in: lower))
        }
        await settle()
        #expect(!lowerAnswered && upper.isVisible)
        // The system may give the keys to no window when the application comes back.
        keys.give(nil)
        NotificationCenter.default.post(name: NSApplication.didBecomeActiveNotification, object: NSApp)
        #expect(upper.isKeyWindow)
        upper.close()
        #expect(await ended(two) == nil)
        #expect(lower.isKeyWindow && !lowerAnswered)
        lower.close()
        #expect(await ended(watch) == nil)
    }

    @Test func theLowerDialogMayEndFirst() async throws {
        let keys = Keys(); defer { keys.end() }
        let host = recorder(); defer { host.close() }
        let stage = RoomStage(), cover = RoomCover()
        stage.setFocus(.list)
        let surroundings = RoomSurroundings(stage: stage, cover: cover)
        host.contentView = NSHostingView(rootView: Color.clear.background(RoomSurroundingsAnchor(surroundings: surroundings)))
        host.makeKey()
        await settle()
        var first: NSPanel?, second: NSPanel?
        let one = ask(host) { first = $0 }
        await settle()
        let two = ask(host) { second = $0 }
        await settle()
        let lower = try #require(first), upper = try #require(second)
        lower.close()
        #expect(await ended(one) == nil)
        await settle(0.4)
        #expect(cover.isCovered && stage.focus == .soft, "the upper one still lies there")
        #expect(upper.isKeyWindow && upper.contentView?.alphaValue == 1 && FlayerDialogPanel.top(over: host) === upper)
        upper.close()
        #expect(await ended(two) == nil)
        await settle(0.4)
        #expect(!cover.isCovered && stage.focus == .list && host.isKeyWindow && host.childWindows?.isEmpty != false)
    }

    @Test func aDialogBesideASystemPanelIsAWindowOfItsOwn() async throws {
        let keys = Keys(); defer { keys.end() }
        let host = recorder(); defer { host.close() }
        var first: NSPanel?, second: NSPanel?
        let one = ask(host) { first = $0 }
        await settle()
        let lower = try #require(first)
        let system = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 300, height: 200), styleMask: [.titled], backing: .buffered, defer: false)
        system.isReleasedWhenClosed = false
        lower.beginSheet(system, completionHandler: nil)
        #expect(FlayerDialog.place(for: host) == .panel && FlayerDialog.place(for: lower) == .panel)
        let two = ask(host) { second = $0 }
        await settle()
        let own = try #require(second)
        #expect(own.parent == nil && own.sheetParent == nil && own.isVisible && own.isKeyWindow)
        #expect(lower.contentView?.alphaValue == 1)
        own.close()
        #expect(await ended(two) == nil)
        lower.endSheet(system)
        system.close()
        #expect(FlayerDialog.place(for: host) == .over(host))
        lower.close()
        #expect(await ended(one) == nil)
    }

    @Test func aWindowThatClosesTakesItsDialogAlongAtOnceAndIsNotAskedForTheKeys() async throws {
        let keys = Keys(); defer { keys.end() }
        let host = window(CGSize(width: 900, height: 700))
        host.makeKey()
        var panel: NSPanel?
        let answer = ask(host) { panel = $0 }
        await settle()
        let dialog = try #require(panel)
        try #require(dialog.isKeyWindow)
        host.close()
        #expect(!dialog.isVisible && dialog.contentView == nil, "no fade over a window that is gone")
        #expect(keys.window !== host)
        #expect(await ended(answer) == nil)
    }

    // MARK: The other two ways

    @Test func aSheetAndAWindowOfItsOwnEndOnceAndLeaveNothing() async throws {
        let small = window(CGSize(width: 400, height: 260)); defer { small.close() }
        for host in [small, nil] {
            for closes in [true, false] {
                var panel: NSPanel?
                let answer = ask(host) { panel = $0 }
                await settle(0.4)
                let dialog = try #require(panel as? FlayerDialogPanel)
                #expect(dialog.host == nil && dialog.parent == nil && dialog.sheetParent === host && dialog.isVisible)
                if host == nil { #expect(dialog.hidesOnDeactivate, "like any panel: not over other applications") }
                if closes { dialog.close() } else { #expect(dialog.performKeyEquivalent(with: try key(36, "\r", in: dialog))) }
                #expect(await ended(answer) == (closes ? nil : true))
                await settle(0.5)
                #expect(!dialog.isVisible && small.attachedSheet == nil && FlayerDialog.frontDialogWindow == nil && FlayerDialogPanel.top(over: small) == nil,
                        "\(String(describing: host?.frame)) \(closes): \(dialog.isVisible) \(String(describing: small.attachedSheet)) \(String(describing: FlayerDialog.frontDialogWindow))")
            }
        }
        let large = window(CGSize(width: 900, height: 700)); defer { large.close() }
        var panel: NSPanel?
        let answer = ask(large) { panel = $0 }
        await settle()
        #expect(panel?.hidesOnDeactivate == false, "the one over a window stays with it")
        panel?.close()
        _ = await ended(answer)
    }

    /// The content here never keeps its `finish`; whoever takes the window away, the task goes on, once and with nil.
    @Test func howeverADialogIsTakenAwayItsTaskGoesOn() async throws {
        let sizes: [(String, CGSize?)] = [("over", CGSize(width: 900, height: 700)), ("sheet", CGSize(width: 640, height: 400)), ("small", CGSize(width: 400, height: 260)), ("panel", nil)]
        for (name, size) in sizes {
            for way in ["close", "host closes", "endSheet"] where !(size == nil && way == "host closes") && !(way == "endSheet" && name != "sheet" && name != "small") {
                let host = size.map { window($0) }
                var panel: NSPanel?
                let answer = Task { @MainActor in
                    await FlayerDialog.run(window: host, presented: { panel = $0 }) { (_: @escaping (Bool?) -> Void) in Color.gray.frame(height: 400) }
                }
                await settle(0.4)
                let dialog = try #require(panel, "\(name): nothing was shown")
                #expect((dialog.sheetParent != nil) == (name == "sheet" || name == "small"), "\(name)")
                switch way {
                case "close": dialog.close()
                case "host closes": host?.close()
                default: host?.endSheet(dialog)
                }
                #expect(await ended(answer) == nil, "\(name), \(way)")
                await settle(0.4)
                #expect(!dialog.isVisible && FlayerDialog.frontDialogWindow == nil, "\(name), \(way)")
                host?.close()
            }
        }
    }

    // MARK: Quitting

    @Test func theApplicationDoesNotQuitUnderADialog() async throws {
        let kept = FlayerDialog.bringsForward
        defer { FlayerDialog.bringsForward = kept }
        var forward: [NSWindow] = []
        FlayerDialog.bringsForward = { forward.append($0) }
        let delegate = AppDelegate()
        #expect(delegate.applicationShouldTerminate(NSApplication.shared) == .terminateNow)
        let large = window(CGSize(width: 900, height: 700)), small = window(CGSize(width: 400, height: 260))
        defer { large.close(); small.close() }
        for host in [large, small] {
            var panel: NSPanel?
            let answer = ask(host) { panel = $0 }
            await settle(0.3)
            #expect(delegate.applicationShouldTerminate(NSApp) == .terminateCancel)
            #expect(forward.last === host && panel?.isVisible == true)
            panel?.close()
            _ = await ended(answer)
            #expect(delegate.applicationShouldTerminate(NSApp) == .terminateNow)
        }
        #expect(forward.count == 2)
        // A dialog in a window of its own never held a quit.
        var panel: NSPanel?
        let answer = ask(nil) { panel = $0 }
        await settle()
        #expect(delegate.applicationShouldTerminate(NSApp) == .terminateNow)
        panel?.close()
        _ = await ended(answer)
    }

    // MARK: The lowest window

    private final class Probed { var all: [String: CGRect] = [:] }

    private func shown<V: View>(_ dialog: V, width: CGFloat, size: CGSize, scale: CGFloat) async -> (window: NSWindow, frames: Probed) {
        let frames = Probed(), strip = FlayerDialogStrip()
        strip.height = 52
        let root = FlayerDialogOver(width: width, surroundings: nil, strip: strip, content: dialog)
            .frame(width: size.width, height: size.height)
            .coordinateSpace(name: "flayerLayoutProbe")
            .environment(\.flayerLayoutProbe) { frames.all[$0] = $1 }
            .environment(\.flayerTextScale, scale)
            .environment(\.flayerSnapshot, FlayerSnapshotContext(standInGlass: true))
            .flayerFamilyRoot(.room)
        let host = NSHostingView(rootView: root)
        host.sizingOptions = []
        host.safeAreaRegions = []
        host.frame = CGRect(origin: .zero, size: size)
        let window = NSWindow(contentRect: host.frame, styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        await layOut(window)
        return (window, frames)
    }

    private func layOut(_ window: NSWindow) async {
        for _ in 0..<6 { window.contentView?.layoutSubtreeIfNeeded(); await settle(0.02) }
    }

    private func buttons<V: View>(_ dialog: V, width: CGFloat, size: CGSize, scale: CGFloat) async -> (buttons: CGRect?, title: CGRect?) {
        let (window, frames) = await shown(dialog, width: width, size: size, scale: scale)
        defer { window.contentView = nil; window.close() }
        return (frames.all["dialog.buttons"], frames.all["dialog.title"])
    }

    /// The two entries that give their sheet a height of their own, written as they are shown and measured against a high screen.
    @Test func theSheetsWithAHeightOfTheirOwnGiveWayToTheWindow() async throws {
        let size = CGSize(width: FlayerMetrics.minimumWindow.width, height: FlayerMetrics.minimumWindow.height)
        let low = recorder(size); defer { low.close() }
        let folder = try ArtworkTestSupport.scratchFolder("dialog-heights")
        defer { try? FileManager.default.removeItem(at: folder) }
        let store = FlayerPreferencesStore(fileURL: folder.appendingPathComponent("preferences.json"))
        store.value.interfaceTextSize = .largest
        let width = FlayerMetrics.handoffSheetWidth, screen: CGFloat = 1400
        try await FlayerPreferencesStore.$scopedStore.withValue(store) {
            try await FlayerL10n.$override.withValue(.de) {
                let target = HandoffTarget(bundleIdentifier: "example.invalid.cloud", displayName: "Fixture", applicationURL: URL(fileURLWithPath: "/Fixture/Fixture.app"),
                                           kind: .cloudDrive, method: .copyAndOpen)
                let share = FlayerRenderSurfaces.shellHomeShare(hasCode: true)
                let info = PanSouSheetInfo(title: "星环战记", hasExtractionCode: true, watch: .noFolder) // l10n-ignore
                let services = HandoffSheetServices()
                let review = VodPanSouSaveReview(title: "晴空物语", subtitle: "Fixture", fileCount: "12", totalSize: "8 GB", location: "Fixture", freeSpace: "100 GB", // l10n-ignore
                                                 warnings: [VodPanSouSaveText.wasUncertain, VodPanSouSaveText.tookTooLong, VodPanSouSaveText.connectionIsOff, VodPanSouSaveText.spaceIsUnknown],
                                                 notes: [VodPanSouSaveText.savesAllWithoutPlaying])
                var dialogs: [(String, CGFloat, AnyView)] = []
                for panSou in [nil, info] {
                    let height = HandoffSheetPresenter.openingHeight(items: [share], candidates: [target], preselected: target, services: services,
                                                                     designed: HandoffSheetPresenter.confirmHeight, screenHeight: screen, panSou: panSou)
                    dialogs.append(("handoff", height, AnyView(HandoffSheetPresenter.sheet(
                        HandoffConfirmSheet(items: [share], candidates: [target], preselected: target, services: services, panSou: panSou, finish: { _ in }), height: height))))
                }
                // The save dialog has no height of its own any more: what it needs is what its column needs.
                let save = VodPanSouSaveSheetView(review: review, finish: { _ in })
                dialogs.append(("save", FlayerDialog.hostingView(width: width, content: save).fittingSize.height, AnyView(save)))
                for (name, height, dialog) in dialogs {
                    let row = try #require(await buttons(dialog, width: width, size: size, scale: FlayerTextSize.largest.scale).buttons, "\(name)")
                    print("height of its own \(name) \(height): \(row)")
                    #expect(row.minY >= 52 && row.maxY <= size.height, "\(name), measured \(height): \(row)")
                    #expect(FlayerDialog.fits(dialog, over: low, width: width), "\(name) lies over the lowest window")
                }
                #expect(dialogs.contains { $0.1 > size.height }, "at least one is higher than the window by itself")
            }
        }
    }

    @MainActor private final class Page: ObservableObject { @Published var rows = 1 }

    /// A dialog with a layout of its own: a field, a list that grows, and three buttons in an arrangement of its own.
    private struct GrowingDialog: View {
        @ObservedObject var page: Page
        @StateObject private var name = FlayerLocal("")

        var body: some View {
            RoomDialogKeepingButtons {
                VStack(alignment: .leading, spacing: 0) {
                    TextField("", text: $name.value)
                    ForEach(0..<page.rows, id: \.self) { _ in Color.gray.frame(height: 40) }
                }
                .flayerLayoutProbe("growing.content")
                .padding([.horizontal, .top], FlayerSpace.xl)
            } buttons: {
                VStack(alignment: .leading) {
                    FlayerPillButton(title: FL("取消")) {}
                    HStack { FlayerPillButton(title: FL("取消")) {}; Spacer(); FlayerPillButton(title: FL("完成"), style: .prominent) {} }
                }
                .flayerLayoutProbe("growing.buttons")
                .padding(FlayerSpace.xl)
            }
        }
    }

    private func field(in view: NSView?) -> NSTextField? {
        guard let view else { return nil }
        if let field = view as? NSTextField, field.isEditable { return field }
        return view.subviews.lazy.compactMap { self.field(in: $0) }.first
    }

    @Test func aDialogThatGrowsKeepsItsButtonsInTheWindowAndWhatWasTyped() async throws {
        let size = CGSize(width: FlayerMetrics.minimumWindow.width, height: FlayerMetrics.minimumWindow.height)
        try await FlayerL10n.$override.withValue(.de) {
            let page = Page()
            let (window, frames) = await shown(GrowingDialog(page: page), width: FlayerMetrics.dialogWidth, size: size, scale: 1.5)
            defer { window.contentView = nil; window.close() }
            let low = try #require(frames.all["growing.buttons"])
            #expect(low.minY >= 52 && low.maxY <= size.height)
            let name = try #require(field(in: window.contentView))
            #expect(window.makeFirstResponder(name))
            let editor = try #require(window.firstResponder as? NSTextView)
            editor.insertText("abc", replacementRange: NSRange(location: NSNotFound, length: 0))
            page.rows = 30
            await layOut(window)
            let high = try #require(frames.all["growing.buttons"])
            #expect(try #require(frames.all["growing.content"]).height > size.height, "it did grow")
            #expect(high.minY >= 52 && high.maxY <= size.height, "\(high)")
            #expect(high.minY > low.minY, "lower than before, and no further than the window")
            #expect(field(in: window.contentView) === name && name.stringValue == "abc" && window.firstResponder === editor)
        }
    }

    // MARK: Measuring

    @MainActor private final class Counts { var appeared = 0, started = 0 }

    private struct Counting: View {
        let counts: Counts
        var body: some View {
            RoomDialogKeepingButtons {
                VStack { Text("content"); LazyVStack { Text("lazy").onAppear { counts.appeared += 1 }.task { counts.started += 1 } } }
                    .onAppear { counts.appeared += 1 }.task { counts.started += 1 }
            } buttons: {
                Text("buttons").onAppear { counts.appeared += 1 }.task { counts.started += 1 }
            }
        }
    }

    /// A dialog that fetches when it appears must not fetch twice because it was measured before.
    @Test func measuringADialogDoesNotLetItAppear() async throws {
        let host = window(CGSize(width: 900, height: 700)); defer { host.close() }
        let measured = Counts()
        #expect(FlayerDialog.fits(Counting(counts: measured), over: host, width: FlayerMetrics.dialogWidth))
        await settle(0.3)
        #expect(measured.appeared == 0 && measured.started == 0, "\(measured.appeared) \(measured.started)")
        // Shown for good, each of the three appears and starts, and only once.
        let counts = Counts()
        var panel: NSPanel?
        let answer = Task { @MainActor in
            await FlayerDialog.run(window: host, presented: { panel = $0 }) { (_: @escaping (Bool?) -> Void) in Counting(counts: counts) }
        }
        await settle(0.4)
        #expect(counts.appeared == 3 && counts.started == 3, "\(counts.appeared) \(counts.started)")
        panel?.close()
        _ = await ended(answer)
    }

    @Test func theButtonsAreInSightInTheLowestWindow() async throws {
        let size = CGSize(width: FlayerMetrics.minimumWindow.width, height: FlayerMetrics.minimumWindow.height)
        for language in [FlayerL10n.Language.de, .zhHans] {
            for scale in [CGFloat(1), 1.5] {
                try await FlayerL10n.$override.withValue(language) {
                    let target = HandoffTarget(bundleIdentifier: "example.invalid.cloud", displayName: "Fixture", applicationURL: URL(fileURLWithPath: "/Fixture/Fixture.app"),
                                               kind: .cloudDrive, method: .copyAndOpen)
                    let share = FlayerRenderSurfaces.shellHomeShare(hasCode: true)
                    let info = PanSouSheetInfo(title: "星环战记", hasExtractionCode: true, watch: .noFolder) // l10n-ignore
                    let match = HomeMatchModel(title: "晴空物语", year: nil, kind: .film, phase: .idle, // l10n-ignore
                                               backend: .init(search: { _, _, _ in .init(state: .searched, candidates: [], failedServices: []) }, poster: { _ in nil },
                                                              choose: { _ in .success(()) }, turnOnMatching: {}, awaitsPosterAnswer: { false }))
                    let dialogs: [(String, CGFloat, AnyView)] = [
                        ("handoff", FlayerMetrics.handoffSheetWidth, AnyView(HandoffConfirmSheet(items: [share], candidates: [target], preselected: target, finish: { _ in }))),
                        ("handoff of a result", FlayerMetrics.handoffSheetWidth, AnyView(HandoffConfirmSheet(items: [share], candidates: [target], preselected: target, panSou: info, finish: { _ in }))),
                        ("handoff without an application", FlayerMetrics.handoffSheetWidth, AnyView(HandoffConfirmSheet(items: [share], candidates: [], preselected: nil, finish: { _ in }))),
                        ("match", HomeMatchDialog.width, AnyView(HomeMatchDialog(model: match, autoSearch: false, finish: { _ in }))),
                        ("text", FlayerMetrics.dialogWidth, AnyView(FlayerTextDialog(title: FL("跳转到时间"), message: FL("格式：时:分:秒，或直接输入秒数"), symbol: "clock", initial: "0:18:42", finish: { _ in }))),
                        ("tall form", FlayerMetrics.dialogWideWidth, AnyView(FlayerDialogFrame(title: FL("批量导出画面"), message: FL("修改磁盘上的文件名（扩展名请保留）"), onCancel: {}, onConfirm: {}) { Color.gray.frame(height: 700) })),
                    ]
                    for (name, width, dialog) in dialogs {
                        let found = await buttons(dialog, width: width, size: size, scale: scale)
                        let row = try #require(found.buttons, "\(name)"), title = try #require(found.title)
                        print("lowest window \(name) \(language) \(scale): \(row)")
                        #expect(row.minY >= 52 && row.maxY <= size.height && row.minX >= 0 && row.maxX <= size.width, "\(name), \(language), \(scale): \(row)")
                        #expect(title.minY >= 52, "nothing of the dialog lies on the strip that moves the window: \(title)")
                    }
                }
            }
        }
    }

    /// The list of folders opens with fewer rows over a low window than the screen would have room for.
    @Test func theFolderDialogCountsItsRowsByTheWindowItLiesOver() async throws {
        var listing = VodPanSouFolderListing(location: "Fixture", reading: .done)
        listing.folders = (0..<20).map { .init(id: "\($0)", name: "Fixture \($0)") }
        let low = recorder(FlayerMetrics.minimumWindow); defer { low.close() }
        let room = VodPanSouFolderForm.room(in: low), screen = VodPanSouFolderForm.room(in: nil)
        try #require(screen > FlayerMetrics.minimumWindow.height + 200, "the screen of this machine shows the difference")
        #expect(room <= FlayerMetrics.minimumWindow.height, "\(room)")
        let rows = VodPanSouFolderForm.listRows(for: listing, screenHeight: room)
        #expect(rows < VodPanSouFolderForm.listRows && VodPanSouFolderForm.listRows(for: listing, screenHeight: screen) == VodPanSouFolderForm.listRows)
        let form = FlayerDialog.hostingView(width: FlayerMetrics.dialogWidth, content: VodPanSouFolderForm(listing: listing, actions: .init(), rows: rows))
        #expect(form.fittingSize.height <= room || rows == VodPanSouFolderForm.fewestRows, "\(rows) rows are \(form.fittingSize.height) high in \(room)")
    }

    /// The same from the door the save uses: the dialog that opens over a low window has the rows that window has room for.
    @Test func choosingAFolderOverALowWindowOpensWithTheRowsItHasRoomFor() async throws {
        let service = PanSaveServiceFake(), names = (0..<60).map { "Fixture \($0)" }
        service.onFolders = { .panFixture(parent: $0, page: $1, names: names) }
        let root = try VodPanSouDestination.root(accountID: "account-1")
        let screen = VodPanSouFolderForm.room(in: nil), scale = max(1, FlayerTextSize.effectiveScale(FlayerPreferencesStore.shared.value.interfaceTextSize))
        try #require(screen > FlayerMetrics.minimumWindow.height + 200, "the screen of this machine shows the difference")
        /// The height of the part that scrolls and holds all the folders.
        func listHeight(over size: CGSize) async throws -> CGFloat {
            let host = window(size); defer { host.close() }
            var panel: NSPanel?
            let answer = Task { @MainActor () -> VodPanSouFolderChoice? in
                await VodPanSouFolderSheet.choose(root: root, remembered: nil, service: service, window: host) { panel = $0 }
            }
            await settle(0.4)
            let dialog = try #require(panel)
            #expect(dialog.parent === host || dialog.sheetParent === host, "\(size)")
            func all(_ view: NSView) -> [NSScrollView] { ((view as? NSScrollView).map { [$0] } ?? []) + view.subviews.flatMap(all) }
            let lists = dialog.contentView.map(all)?.filter { ($0.documentView?.frame.height ?? 0) > FlayerMetrics.rowHeight * 50 } ?? []
            let height = lists.map(\.frame.height).min()
            #expect(dialog.performKeyEquivalent(with: try key(53, "\u{1b}", in: dialog)))
            #expect(await ended(answer) == .cancelled)
            await settle(0.4)
            #expect(FlayerDialog.frontDialogWindow == nil)
            return try #require(height, "no list of folders in the dialog")
        }
        func height(of rows: Int) -> CGFloat { VodPanSouFolderForm.listHeight(rows: rows, scale: scale) + FlayerSpace.sm }
        let low = try await listHeight(over: FlayerMetrics.minimumWindow), high = try await listHeight(over: CGSize(width: 900, height: min(screen - 60, 900)))
        #expect(abs(high - height(of: VodPanSouFolderForm.listRows)) < 1, "\(high)")
        #expect(low < high - FlayerMetrics.rowHeight && low >= height(of: VodPanSouFolderForm.fewestRows) - 1, "\(low) over the low window, \(high) over the high one")
    }

    private func managerFixture() throws -> VodSourceManagerFixture {
        let url = try #require(URL(string: "https://a.example.invalid"))
        return VodSourceManagerFixture(sources: (0..<12).map { VodSource(name: "Fixture \($0)", baseURL: url, enabled: true) },
                                       features: .init(vodEnabled: true, importing: true, feeds: true))
    }

    /// The source manager and its pages scroll above their buttons in the lowest window with the longest words.
    @Test func theSourceManagerKeepsItsButtonsInTheLowestWindow() async throws {
        let size = CGSize(width: FlayerMetrics.minimumWindow.width, height: FlayerMetrics.minimumWindow.height)
        let f = try PlayerChromeFixture()
        try await FlayerL10n.$override.withValue(.de) {
            for page in [nil, VodSourceSubpage.importConfig, .addFeed] {
                var fixture = try managerFixture()
                fixture.subpage = page
                let sheet = VodSourceManagerSheet(session: f.session, focusAddress: false, fixture: fixture, isDialog: true, close: {})
                let (window, frames) = await shown(sheet, width: FlayerMetrics.vodSourceSheetWidth, size: size, scale: FlayerTextSize.largest.scale)
                defer { window.contentView = nil; window.close() }
                let name = page?.id ?? "list"
                let row = try #require(frames.all["vod.source.footer.buttons"], "\(name)"), title = try #require(frames.all["utility.title"], "\(name)")
                #expect(row.maxY <= size.height && row.minY > title.maxY && row.minX >= 0 && row.maxX <= size.width, "\(name): \(row)")
                #expect(title.minY >= 52, "\(name): nothing of it lies on the strip that moves the window: \(title)")
            }
        }
    }

    @Test func theSourceManagerLiesOverTheMainWindowAndEscapeClosesIt() async throws {
        let f = try PlayerChromeFixture()
        for size in [CGSize(width: 1180, height: 760), FlayerMetrics.minimumWindow] {
            let host = window(size); defer { host.close() }
            var panel: NSPanel?
            let fixture = try managerFixture()
            let answer = Task { @MainActor () -> Bool? in
                await VodSourceManagerSheet.open(session: f.session, focusAddress: false, fixture: fixture, window: host) { panel = $0 }
                return true
            }
            await settle(0.4)
            let dialog = try #require(panel)
            #expect(dialog.parent === host && dialog.sheetParent == nil && dialog.frame == host.frame, "\(size)")
            #expect(dialog.performKeyEquivalent(with: try key(53, "\u{1b}", in: dialog)))
            #expect(await ended(answer) == true)
            await settle(0.4)
            #expect(!dialog.isVisible)
        }
    }

    /// A dialog with a layout of its own cannot give way: where it does not fit it hangs from the window, whole.
    @Test func aDialogThatCannotGiveWayIsASheetInALowWindow() async throws {
        let low = window(CGSize(width: 640, height: 400)), high = window(CGSize(width: 900, height: 900))
        defer { low.close(); high.close() }
        for (host, hangs) in [(low, true), (high, false)] {
            var panel: NSPanel?
            let answer = Task { @MainActor in
                await FlayerDialog.run(window: host, presented: { panel = $0 }) { (_: @escaping (Bool?) -> Void) in Color.gray.frame(height: 600) }
            }
            await settle(0.4)
            #expect((panel?.sheetParent === host) == hangs && (panel?.parent === host) == !hangs)
            panel?.close()
            _ = await ended(answer)
            await settle(0.4)
        }
    }

    /// Unless a dialog lies there already: a sheet beside it would leave both answering.
    @Test func inALowWindowADialogOverADialogIsNeverASheet() async throws {
        let keys = Keys(); defer { keys.end() }
        let host = recorder(CGSize(width: 640, height: 400)); defer { host.close() }
        keys.give(host)
        var first: NSPanel?, second: NSPanel?, clicks = 0
        let one = Task { @MainActor in
            await FlayerDialog.run(window: host, presented: { first = $0 }) { (finish: @escaping (Bool?) -> Void) in
                VStack {
                    Button { clicks += 1 } label: { Color.gray.frame(height: 200) }.buttonStyle(FlayerPlainButtonStyle()).focusEffectDisabled()
                    Button("OK") { finish(true) }.keyboardShortcut(.defaultAction)
                }
            }
        }
        await settle(0.4)
        let lower = try #require(first as? FlayerDialogPanel)
        try #require(lower.parent === host)
        func click() async throws {
            let at = NSPoint(x: 320, y: 200)
            for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
                lower.sendEvent(try #require(NSEvent.mouseEvent(with: type, location: at, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                                                                windowNumber: lower.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: type == .leftMouseDown ? 1 : 0)))
            }
            await settle()
        }
        try await click()
        #expect(clicks == 1, "the click reaches the button while the dialog is the only one")
        let two = Task { @MainActor in
            await FlayerDialog.run(window: host, presented: { second = $0 }) { (_: @escaping (Bool?) -> Void) in Color.gray.frame(height: 600) }
        }
        await settle(0.4)
        let upper = try #require(second as? FlayerDialogPanel)
        #expect(upper.parent === host && upper.sheetParent == nil && host.attachedSheet == nil && upper.frame == host.frame)
        #expect(lower.contentView?.alphaValue == 0 && upper.isKeyWindow)
        #expect(!lower.performKeyEquivalent(with: try key(36, "\r", in: lower)))
        try await click()
        #expect(clicks == 1, "the one that stepped back takes no clicks")
        keys.give(nil)
        NotificationCenter.default.post(name: NSApplication.didBecomeActiveNotification, object: NSApp)
        #expect(upper.isKeyWindow, "nor the keys when the application comes back")
        upper.close()
        _ = await ended(two)
        await settle(0.4)
        #expect(lower.contentView?.alphaValue == 1 && lower.isKeyWindow)
        try await click()
        #expect(clicks == 2)
        #expect(lower.performKeyEquivalent(with: try key(36, "\r", in: lower)))
        #expect(await ended(one) == true)
    }

    // MARK: Into full screen and back while something is typed

    @Test func aNewWindowStyleKeepsTheSelectionAndWaitsForAComposition() async throws {
        final class Typed { var text = "" }
        let keys = Keys(); defer { keys.end() }
        let host = recorder(); defer { host.close() }
        let typed = Typed()
        struct Form: View {
            @StateObject var text = FlayerLocal("")
            let log: (String) -> Void
            var body: some View { TextField("", text: $text.value).onChange(of: text.value) { log($1) } }
        }
        var panel: NSPanel?
        let answer = Task { @MainActor in
            await FlayerDialog.run(window: host, presented: { panel = $0 }) { (finish: @escaping (Bool?) -> Void) in
                FlayerDialogFrame(title: "Title", message: "Message", onCancel: { finish(false) }, onConfirm: { finish(true) }) { Form { typed.text = $0 } }
            }
        }
        await settle(0.3)
        let dialog = try #require(panel as? FlayerDialogPanel)
        let name = try #require(field(in: dialog.contentView))
        let nowhere = NSRange(location: NSNotFound, length: 0)
        #expect(dialog.makeFirstResponder(name))
        func editor() throws -> NSTextView { try #require(dialog.firstResponder as? NSTextView) }
        try editor().insertText("abcdef", replacementRange: nowhere)
        try editor().setSelectedRange(NSRange(location: 2, length: 1))
        let titled = host.styleMask
        host.styleMask = [.borderless]
        NotificationCenter.default.post(name: NSWindow.didEnterFullScreenNotification, object: host)
        await settle()
        #expect(!dialog.styleMask.contains(.titled), "the style did change")
        #expect(try editor().delegate === name && editor().selectedRange() == NSRange(location: 2, length: 1))
        try editor().insertText("X", replacementRange: nowhere)
        await settle()
        #expect(try editor().string == "abXdef")
        #expect(typed.text == "abXdef", "\(typed.text)")
        // Back again in the middle of a word.
        try editor().setMarkedText("ni", selectedRange: NSRange(location: 2, length: 0), replacementRange: nowhere)
        let composing = try editor()
        host.styleMask = titled
        NotificationCenter.default.post(name: NSWindow.didExitFullScreenNotification, object: host)
        await settle()
        #expect(dialog.firstResponder === composing && composing.hasMarkedText() && composing.string == "abXnidef", "\(composing.string)")
        #expect(dialog.frame == host.frame)
        composing.insertText("N", replacementRange: nowhere)
        await settle()
        #expect(dialog.styleMask.contains(.titled), "as soon as the word is done")
        #expect(try editor().string == "abXNdef" && !editor().hasMarkedText() && editor().selectedRange() == NSRange(location: 4, length: 0))
        dialog.close()
        _ = await ended(answer)
    }

    // MARK: Search

    /// The field of the search is drawn where the top row has its button, so that one seems to turn into the other.
    @Test func theSearchFieldStandsWhereTheTopRowHasItsOwn() async throws {
        final class Frames { var all: [String: CGRect] = [:] }
        for width in [CGFloat(640), 700, 900, 1180, 1600] {
            let frame = RoomLayout.frame(windowSize: CGSize(width: width, height: 760))
            let compact = !frame.sidebarVisible
            let frames = Frames()
            let row = HomeTopRow(compact: compact, scrolled: false, page: .home, selectPage: { _ in }, openSearch: {}, openPalette: {}, openAction: { _ in })
                .frame(width: frame.contentWidth)
                .padding(.leading, frame.contentX)
            let box = RoomSearchBox(frame: frame, isEmpty: true, clear: {}, close: {}) { TextField("", text: .constant("")) } extras: { EmptyView() }
                .padding(.leading, frame.lead).padding(.top, RoomMetrics.topBarTop)
            let root = ZStack(alignment: .topLeading) { row; box }
                .frame(width: width, height: 200, alignment: .topLeading)
                .coordinateSpace(name: "flayerLayoutProbe")
                .environment(\.flayerLayoutProbe) { frames.all[$0] = $1 }
                .environment(\.flayerTextScale, 1)
                .environment(\.roomFrame, frame)
                .environment(\.flayerSnapshot, FlayerSnapshotContext(standInGlass: true))
                .flayerFamilyRoot(.room)
            let host = NSHostingView(rootView: root)
            host.sizingOptions = []
            host.safeAreaRegions = []
            host.frame = CGRect(x: 0, y: 0, width: width, height: 200)
            let window = NSWindow(contentRect: host.frame, styleMask: [.borderless], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.contentView = host
            for _ in 0..<5 { host.layoutSubtreeIfNeeded(); await settle(0.02) }
            let button = try #require(frames.all["home.top.field"], "no field at \(width)"), field = try #require(frames.all["finder.field"])
            #expect(abs(button.minX - field.minX) <= 1 && abs(button.maxX - field.maxX) <= 1 && abs(button.midY - field.midY) <= 1, "\(width): \(button) \(field)")
            window.contentView = nil
            window.close()
        }
    }

    @Test func theSearchFieldDoesNotMoveWhenAFilmPlays() async throws {
        final class Frames { var all: [String: CGRect] = [:] }
        for width in [CGFloat(700), 1180] {
            for hidden in [false, true] {
                let frame = RoomLayout.frame(windowSize: CGSize(width: width, height: 760), sidebarHidden: hidden)
                var found: [CGRect] = []
                for film in [nil, RoomFilm()] {
                    let frames = Frames()
                    let screen = RoomListScreen(close: {}) { frame in
                        RoomSearchBox(frame: frame, isEmpty: true, clear: {}, close: {}) { TextField("", text: .constant("")) } extras: { EmptyView() }
                    }
                    let host = NSHostingView(rootView: screen
                        .frame(width: width, height: 760)
                        .coordinateSpace(name: "flayerLayoutProbe")
                        .environment(\.flayerLayoutProbe) { frames.all[$0] = $1 }
                        .environment(\.roomFrame, frame).environment(\.roomFilm, film)
                        .environment(\.flayerSnapshot, FlayerSnapshotContext(standInGlass: true)))
                    host.sizingOptions = []
                    host.safeAreaRegions = []
                    host.frame = CGRect(x: 0, y: 0, width: width, height: 760)
                    let window = NSWindow(contentRect: host.frame, styleMask: [.borderless], backing: .buffered, defer: false)
                    window.isReleasedWhenClosed = false
                    window.contentView = host
                    for _ in 0..<5 { host.layoutSubtreeIfNeeded(); await settle(0.02) }
                    found.append(try #require(frames.all["finder.field"]))
                    window.contentView = nil
                    window.close()
                }
                #expect(found[0] == found[1], "width \(width), sidebar hidden \(hidden): \(found)")
            }
        }
    }

    @Test func thePictureBesideTheListNeedsRoomForIt() {
        #expect(RoomLayout.frame(windowSize: CGSize(width: 1180, height: 760)).asideWidth == 220)
        #expect(RoomLayout.frame(windowSize: CGSize(width: 1600, height: 900)).asideWidth == 300)
        #expect(RoomLayout.frame(windowSize: CGSize(width: 700, height: 600)).asideWidth == nil)
    }

    @Test func thePaletteGroupsItsCommandsByMenuAndARankedResultNotAtAll() throws {
        let catalog = try CommandCatalog()
        let items = Array(CommandPaletteIndex.items(for: catalog.entries).prefix(30))
        let recent = items.prefix(2).map(\.id.rawValue)
        let groups = PaletteList.groups(items, query: " ", recent: recent)
        #expect(groups.first == PaletteList.Group(title: FL("最近使用"), rows: 0..<2))
        #expect(groups.flatMap { Array($0.rows) } == Array(items.indices), "every command once, in the order of the keys")
        for group in groups.dropFirst() {
            #expect(group.title != nil)
            #expect(Set(items[group.rows].compactMap { FlayerCommandText.path($0.entry).first }) == [group.title], "a command without a menu stands with its neighbours")
        }
        #expect(PaletteList.groups(items, query: "", recent: []).first?.rows.lowerBound == 0)
        #expect(PaletteList.groups(items, query: "", recent: []).first?.title != nil, "the list never begins without a heading")
        #expect(PaletteList.groups(items, query: "a", recent: recent) == [PaletteList.Group(title: nil, rows: 0..<30)])
    }
}
