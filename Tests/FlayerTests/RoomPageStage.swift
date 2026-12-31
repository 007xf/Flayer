import AppKit
import SwiftUI
import Testing
@testable import Flayer

/// While the system's pointer is hidden, by any program (a player over its film, an editor that is typed in), SwiftUI gives no view a hover.
/// A stage that moves a pointer of its own says that it is seen until `end`, whatever is done on the Mac meanwhile.
@MainActor
final class SeenPointer {
    private static var count = 0
    private static var original: IMP?
    private var isOver = false

    private static func method() -> Method? { class_getClassMethod(NSCursor.self, NSSelectorFromString("_isHidden")) }

    init() throws {
        let method = try #require(Self.method(), "AppKit is asked by another name whether the pointer is hidden")
        if Self.count == 0 {
            let answer: @convention(block) (AnyObject) -> Bool = { _ in false }
            Self.original = method_setImplementation(method, imp_implementationWithBlock(answer))
        }
        Self.count += 1
    }

    func end() {
        guard !isOver else { return }
        isOver = true
        Self.count -= 1
        guard Self.count == 0, let method = Self.method(), let original = Self.original else { return }
        imp_removeBlock(method_setImplementation(method, original))
    }
}

/// A page of the room in a real window off the screen: the places its probes report, real clicks and real keys.
@MainActor
final class RoomPageStage {
    private final class KeyableWindow: NSWindow {
        override var canBecomeKey: Bool { true }
        override var isKeyWindow: Bool { true }
    }

    let window: NSWindow
    let host: NSHostingView<AnyView>
    /// The window controller whose key monitor hears every key and click before the page does, as in the application.
    private let monitor: FlayerWindowController?
    /// The keys that monitor kept: the page never saw them.
    private(set) var takenByWindow: [UInt16] = []
    private(set) var frames: [String: CGRect] = [:]
    private var pointer: SeenPointer?

    init(_ view: some View, size: CGSize, textScale: CGFloat = 1, monitor: FlayerWindowController? = nil) async {
        _ = NSApplication.shared
        self.monitor = monitor
        host = NSHostingView(rootView: AnyView(EmptyView()))
        host.sizingOptions = []
        host.safeAreaRegions = []
        host.frame = CGRect(origin: .zero, size: size)
        window = KeyableWindow(contentRect: host.frame, styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        window.setFrameOrigin(NSPoint(x: -20_000, y: -20_000))
        window.orderBack(nil)
        host.rootView = AnyView(view
            .environment(\.flayerLayoutProbe) { [weak self] in self?.frames[$0] = $1 }
            .frame(width: size.width, height: size.height, alignment: .topLeading)
            .coordinateSpace(name: "flayerLayoutProbe")
            .environment(\.flayerTextScale, textScale)
            // Tinted system glass empties the whole picture of `cacheDisplay`; the stand-in does not.
            .environment(\.flayerSnapshot, FlayerSnapshotContext(standInGlass: true, launchProgress: 1))
            .environment(\.flayerAccessibility, FlayerAccessibilityOverride(reduceMotion: true))
            .flayerFamilyRoot(.room)
            .flayerHostedRoot(focus: monitor?.session.ui.keyboardFocus))
        monitor?.session.window = window
        await settle()
    }

    /// A window controller for `session` with nothing in its own window: the page under test is the only one that reports its focus.
    static func monitor(for session: FlayerSession, page: HomePage) -> FlayerWindowController {
        _ = NSApplication.shared
        let controller = FlayerWindowController(session: session)
        controller.window?.contentView = NSView()
        session.customBinding = { _ in nil }
        session.ui.navigation.select(page)
        return controller
    }

    func close() { pointer?.end(); pointer = nil; window.contentView = nil; window.close() }

    func settle(_ passes: Int = 8) async {
        for _ in 0..<passes {
            host.layoutSubtreeIfNeeded()
            await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in DispatchQueue.main.async { done.resume() } }
            _ = RunLoop.main.run(mode: .default, before: .distantPast)
        }
        host.layoutSubtreeIfNeeded()
    }

    /// Until the condition holds; false when it never does.
    func until(_ condition: () -> Bool) async -> Bool {
        for _ in 0..<400 {
            if condition() { await settle(); return true }
            try? await Task.sleep(for: .milliseconds(10))
            await settle(1)
        }
        return false
    }

    /// The places reported from here on: a page that is gone reports nothing more.
    func forget() { frames = [:] }

    func click(_ id: String, count: Int = 1) async throws {
        let frame = try #require(frames[id], "no \(id)")
        try await click(at: CGPoint(x: frame.midX, y: frame.midY), count: count)
    }

    /// `point` is measured from the upper left, as the probes are.
    func click(at point: CGPoint, count: Int = 1) async throws {
        let at = NSPoint(x: point.x, y: host.bounds.height - point.y)
        for number in 1...count {
            for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
                let event = try #require(NSEvent.mouseEvent(with: type, location: at, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                                                            windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: number,
                                                            pressure: type == .leftMouseDown ? 1 : 0))
                if let monitor, type == .leftMouseDown {
                    monitor.session.ui.keyboardFocus.setKeyboardNavigating(false)
                    if monitor.handleMouseDown(event) { continue }
                }
                try Self.asCurrentEvent(event) { window.sendEvent(event) }
            }
        }
        await settle()
    }

    /// The pages tell a double-click by `NSApp.currentEvent`, which only the application's own loop sets. Taking the event through that
    /// loop is no way: `nextEvent` ends the test process without a word. So the property answers with the event while it is being sent.
    static func asCurrentEvent(_ event: NSEvent, _ body: () -> Void) throws {
        let method = try #require(class_getInstanceMethod(NSApplication.self, #selector(getter: NSApplication.currentEvent)))
        let answer: @convention(block) (AnyObject) -> NSEvent? = { _ in event }
        let original = method_setImplementation(method, imp_implementationWithBlock(answer))
        defer { imp_removeBlock(method_setImplementation(method, original)) }
        body()
    }

    /// Scrolls the page (or the first row that goes across) as the wheel does, past everything the keyboard knows of.
    func scroll(to offset: CGFloat, across: Bool = false) async throws {
        func all(_ view: NSView) -> [NSScrollView] { ((view as? NSScrollView).map { [$0] } ?? []) + view.subviews.flatMap(all) }
        let scroll = try #require(all(host).first { scroll in
            guard let document = scroll.documentView else { return false }
            return across ? document.frame.width > scroll.contentSize.width + 100 : document.frame.height > scroll.contentSize.height + 100
        }, "nothing scrolls")
        // In steps, so that what comes into sight is built and what has gone is taken away.
        for step in 1...8 {
            let at = offset * CGFloat(step) / 8
            scroll.contentView.scroll(to: across ? NSPoint(x: at, y: scroll.contentView.bounds.minY) : NSPoint(x: scroll.contentView.bounds.minX, y: at))
            scroll.reflectScrolledClipView(scroll.contentView)
            await settle()
        }
        let now = scroll.contentView.bounds.origin
        #expect((across ? now.x : now.y) > offset / 2, "it did scroll: \(now)")
    }

    /// Moves the pointer there, as the window tells its views; `point` is measured from the upper left.
    func hover(at point: CGPoint) async throws {
        if pointer == nil { pointer = try SeenPointer() }
        let at = NSPoint(x: point.x, y: host.bounds.height - point.y)
        // The event names the tracking area it belongs to; without one the hosting view takes no notice. Every tooltip has an area too.
        let area = try #require(host.trackingAreas.first { $0.owner === host && $0.options.contains([.mouseEnteredAndExited, .mouseMoved]) }), number = Int(bitPattern: Unmanaged.passUnretained(area).toOpaque())
        for type in [NSEvent.EventType.mouseExited, .mouseEntered] {
            let event = try #require(NSEvent.enterExitEvent(with: type, location: at, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                                                            windowNumber: window.windowNumber, context: nil, eventNumber: 0, trackingNumber: number, userData: nil))
            if type == .mouseExited { host.mouseExited(with: event) } else { host.mouseEntered(with: event) }
        }
        await settle(2)
    }

    /// `isRepeat`: the key is held down, and this is not its first event.
    func press(_ characters: String, code: UInt16, modifiers: NSEvent.ModifierFlags = [], isRepeat: Bool = false) async throws {
        for type in [NSEvent.EventType.keyDown, .keyUp] {
            let event = try #require(NSEvent.keyEvent(with: type, location: .zero, modifierFlags: modifiers, timestamp: ProcessInfo.processInfo.systemUptime,
                                                      windowNumber: window.windowNumber, context: nil, characters: characters,
                                                      charactersIgnoringModifiers: characters, isARepeat: isRepeat && type == .keyDown, keyCode: code))
            if let monitor {
                let editing = FlayerInputOwnership.isEditing(in: window)
                if let moves = FlayerKeyboardNavigation.effect(of: type, keyCode: code, textEditing: editing) {
                    monitor.session.ui.keyboardFocus.setKeyboardNavigating(moves)
                }
                guard monitor.handleMonitored(event, in: window) != nil else {
                    if type == .keyDown { takenByWindow.append(code) }
                    continue
                }
                if type == .keyDown, modifiers.contains(.command), window.performKeyEquivalent(with: event) { continue }
            }
            window.sendEvent(event)
        }
        await settle()
    }

    /// Tab (or Shift-Tab): the window notes it, and the next control has the keyboard.
    func tab(back: Bool = false) async throws {
        let event = try #require(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: back ? .shift : [], timestamp: ProcessInfo.processInfo.systemUptime,
                                                  windowNumber: window.windowNumber, context: nil, characters: "\t", charactersIgnoringModifiers: "\t", isARepeat: false, keyCode: 48))
        if let monitor {
            monitor.session.ui.keyboardFocus.setKeyboardNavigating(true)
            #expect(monitor.handleMonitored(event, in: window) === event)
        }
        // What came and went with a page is not in the loop yet.
        window.recalculateKeyViewLoop()
        if back { window.selectPreviousKeyView(nil) } else { window.selectNextKeyView(nil) }
        await settle()
    }

    /// What is drawn, and that something is: an empty picture proves nothing.
    func picture() throws -> NSBitmapImageRep {
        let bitmap = try #require(host.bitmapImageRepForCachingDisplay(in: host.bounds))
        host.cacheDisplay(in: host.bounds, to: bitmap)
        var seen = 0
        for x in stride(from: 0, to: bitmap.pixelsWide, by: 7) {
            for y in stride(from: 0, to: bitmap.pixelsHigh, by: 7) where (bitmap.colorAt(x: x, y: y)?.alphaComponent ?? 0) > 0.05 { seen += 1 }
        }
        #expect(seen > 0, "the picture is empty")
        return bitmap
    }
}

extension HomePage {
    /// The probe of the row that opens the page in the sidebar.
    var sidebarRow: String {
        HomeOpenAction.entries(vodEnabled: true).first { $0.page == self }.map { "home.side.action." + $0.rawValue } ?? "home.side.page." + symbol
    }
}

extension NSView {
    /// The scroll views of the pages in it, also of one that is on its way out; the sidebar's and the rows of pictures are smaller.
    var pageScrollers: [NSScrollView] {
        ((self as? NSScrollView).map { $0.frame.width > 600 && $0.frame.height > 500 ? [$0] : [] } ?? []) + subviews.flatMap(\.pageScrollers)
    }
}
