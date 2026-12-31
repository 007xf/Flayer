import AppKit
import Observation
import SwiftUI

/// The window of a dialog. Over a window that has room it is as large as that window, transparent and without anything of its own to
/// see: the page under it sinks, and the dialog stands where the page was. It is a window and not a view because the player's keys,
/// the menus and the focus are decided by the window an event belongs to: with the dialog in its own window Space, the arrows, Escape
/// and Tab are the dialog's, as they are with a sheet, and every click on the window below lands here.
@MainActor
final class FlayerDialogPanel: NSPanel {
    /// The window this dialog lies over; nil for a sheet or a panel of its own.
    private(set) weak var host: NSWindow?
    private var surroundings: RoomSurroundings?
    private let coverID = UUID()
    private var observers: [NSObjectProtocol] = []
    /// Set while a new window style waits for the end of a composition.
    private var composition: [NSObjectProtocol] = []
    private var hostIsClosing = false
    private let strip = FlayerDialogStrip()

    override var canBecomeKey: Bool { true }

    /// A dialog that asks to grow with its page has nothing to ask for here: it has the whole window.
    override func setContentSize(_ size: NSSize) {
        if host == nil { super.setContentSize(size) }
    }

    // MARK: Over a window

    func lie(over host: NSWindow, content: some View, width: CGFloat) {
        let below = Self.top(over: host)
        self.host = host
        Self.open.removeAll { $0.panel == nil }
        Self.open.append(Open(panel: self))
        surroundings = RoomSurroundings.of(host)
        isOpaque = false
        backgroundColor = .clear
        hasShadow = false
        // The window below is what moves; see `sendEvent`.
        isMovable = false
        // It belongs to its window, which stays where it is when another application comes to the front.
        hidesOnDeactivate = false
        isExcludedFromWindowsMenu = true
        animationBehavior = .none
        level = host.level
        collectionBehavior = [.fullScreenAuxiliary, .ignoresCycle]
        // The same furniture as the window below, so that the system gives both the same corners.
        if host.toolbar != nil { toolbar = NSToolbar(); toolbarStyle = host.toolbarStyle }
        let hosting = NSHostingView(rootView: FlayerDialogOver(width: width, surroundings: surroundings, strip: strip, content: content)
            .flayerFamilyRoot(.room)
            .flayerTextScaleRoot()
            .flayerHostedRoot())
        hosting.sizingOptions = []
        hosting.safeAreaRegions = []
        contentView = hosting
        setAccessibilitySubrole(.dialog)
        setAccessibilityModal(true)
        follow()

        // A dialog over a dialog always has the keys: the one below cannot be seen any more. That holds in the background too, where no
        // window is the key window and the application gives the keys to the last one that asked when it comes back.
        let takesKeys = below != nil || host.isKeyWindow
        below?.stepsBack(true)
        surroundings?.set(coverID, covers: true)
        observe(NSWindow.didResizeNotification, of: host) { $0.follow() }
        observe(NSWindow.didMoveNotification, of: host) { $0.follow() }
        observe(NSWindow.didEnterFullScreenNotification, of: host) { $0.follow(); $0.claimKeys() }
        observe(NSWindow.didExitFullScreenNotification, of: host) { $0.follow(); $0.claimKeys() }
        observe(NSWindow.didDeminiaturizeNotification, of: host) { $0.comeBack() }
        observe(NSApplication.didBecomeActiveNotification, of: NSApp) { $0.claimKeys() }
        // The window below never keeps the keys while a dialog lies over it.
        observe(NSWindow.didBecomeKeyNotification, of: host) { $0.claimKeys() }
        alphaValue = 0
        host.addChildWindow(self, ordered: .above)
        if takesKeys { makeKey() }
        FlayerMotion.animate(FlayerMotion.toast) { animator().alphaValue = 1 }
    }

    /// One of the windows this dialog depends on is closing. The dialog hears it before it is taken away: from a window that closes it
    /// goes at once, and that window is not asked to take the keys.
    func hears(closing window: NSWindow) {
        if window === host { hostIsClosing = true }
    }

    /// Takes the dialog away: at once for the keys and the pointer, in a short fade for the eye.
    func leaveHost() {
        guard let host else { return }
        (observers + composition).forEach(NotificationCenter.default.removeObserver)
        observers = []
        composition = []
        let hadKeys = isKeyWindow
        ignoresMouseEvents = true
        surroundings?.set(coverID, covers: false)
        self.host = nil
        Self.open.removeAll { $0.panel == nil || $0.panel === self }
        // Whichever is on top now; when a dialog from below went first, that is still the one that was.
        let top = Self.top(over: host)
        top?.stepsBack(false)
        if hadKeys, !hostIsClosing { (top ?? host).makeKey() }
        guard host.isVisible, isVisible, !hostIsClosing else { return remove(from: host) }
        NSAnimationContext.runAnimationGroup { context in
            context.duration = FlayerMotion.duration(FlayerMotion.pageOut)
            animator().alphaValue = 0
        } completionHandler: {
            MainActor.assumeIsolated { self.remove(from: host) }
        }
    }

    private func remove(from host: NSWindow) {
        host.removeChildWindow(self)
        orderOut(nil)
        contentView = nil
    }

    // MARK: One over the other

    private struct Open { weak var panel: FlayerDialogPanel? }

    /// The dialogs that lie over windows, oldest first. Not read from the child windows of the host, which the system takes apart while
    /// the host is in the Dock.
    private static var open: [Open] = []

    /// The newest dialog over a window.
    static func top(over host: NSWindow?) -> FlayerDialogPanel? {
        guard let host else { return nil }
        return open.last { $0.panel?.host === host }?.panel
    }

    /// Whether this dialog lies under another one: it cannot be seen then, and must not be answered.
    private var isBehind: Bool { host != nil && Self.top(over: host) !== self }

    /// Another dialog lies over this one: two columns of words never lie over each other.
    private func stepsBack(_ back: Bool) {
        contentView?.alphaValue = back ? 0 : 1
        contentView?.setAccessibilityHidden(back)
    }

    override func becomeKey() {
        super.becomeKey()
        if isBehind { Self.top(over: host)?.makeKey() }
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        isBehind ? false : super.performKeyEquivalent(with: event)
    }

    /// The newest dialog takes the keys from its window and from the dialogs under it, never from another window.
    private func claimKeys() {
        guard !isBehind, !isKeyWindow else { return }
        let key = NSApp.keyWindow
        if key == nil || key === host || (key as? FlayerDialogPanel)?.host === host { makeKey() }
    }

    /// The host is back from the Dock: the dialogs lie over it again, in their order, and the newest has the keys.
    private func comeBack() {
        guard let host, !isBehind else { return }
        for panel in Self.open.compactMap(\.panel) where panel.host === host {
            if panel.parent !== host || !panel.isVisible {
                panel.parent?.removeChildWindow(panel)
                host.addChildWindow(panel, ordered: .above)
            }
            panel.follow()
        }
        makeKey()
    }

    // MARK: The window's own controls

    override func sendEvent(_ event: NSEvent) {
        switch event.type {
        case _ where isBehind && [.keyDown, .leftMouseDown, .rightMouseDown, .otherMouseDown].contains(event.type):
            Self.top(over: host)?.makeKey()
        case .leftMouseDown where isOnTitleStrip(event.locationInWindow):
            if event.clickCount == 2 { act(FlayerDialogTitleAction.system) } else if event.clickCount == 1 { host?.performDrag(with: event) }
        default:
            super.sendEvent(event)
        }
    }

    /// The strip at the top by which the window below is moved. Its own two buttons lie on it.
    private func isOnTitleStrip(_ point: NSPoint) -> Bool {
        guard let host, host.isMovable, !host.styleMask.contains(.fullScreen), attachedSheet == nil, point.y >= frame.height - strip.height else { return false }
        return ![NSWindow.ButtonType.closeButton, .miniaturizeButton, .zoomButton].contains { kind in
            guard let button = standardWindowButton(kind), !button.isHidden else { return false }
            return button.convert(button.bounds, to: nil).insetBy(dx: -FlayerSpace.xs, dy: -FlayerSpace.xs).contains(point)
        }
    }

    private func act(_ action: FlayerDialogTitleAction) {
        switch action {
        case .zoom: performZoom(nil)
        case .miniaturize: performMiniaturize(nil)
        case .none: break
        }
    }

    // The menu sends these to the key window, which is the dialog; they are meant for the window it lies over.
    override func performMiniaturize(_ sender: Any?) { if let host { host.performMiniaturize(sender) } else { super.performMiniaturize(sender) } }
    override func performZoom(_ sender: Any?) { if let host { host.performZoom(sender) } else { super.performZoom(sender) } }
    override func toggleFullScreen(_ sender: Any?) { if let host { host.toggleFullScreen(sender) } else { super.toggleFullScreen(sender) } }

    override func validateMenuItem(_ item: NSMenuItem) -> Bool {
        let forwarded = [#selector(performMiniaturize(_:)), #selector(performZoom(_:)), #selector(toggleFullScreen(_:))]
        if let host, let action = item.action, forwarded.contains(action) { return host.validateMenuItem(item) }
        return super.validateMenuItem(item)
    }

    /// The green button: full screen where the window has it, else (and with Option) the zoom.
    @objc private func pressZoom(_ sender: Any?) {
        guard let host else { return }
        let option = NSApp.currentEvent?.modifierFlags.contains(.option) == true
        if !option, host.collectionBehavior.contains(.fullScreenPrimary) { host.toggleFullScreen(sender) } else { host.performZoom(sender) }
    }

    /// The buttons of the window below lie under this one, and over a film they are not even seen. The dialog shows its own in the same
    /// place: yellow and green act on the window, red is off, as it is under a sheet.
    private func showWindowButtons() {
        guard let host else { return }
        for kind in [NSWindow.ButtonType.closeButton, .miniaturizeButton, .zoomButton] {
            guard let button = standardWindowButton(kind) else { continue }
            guard let its = host.standardWindowButton(kind), !its.isHidden else { button.isHidden = true; continue }
            button.isHidden = false
            button.isEnabled = kind != .closeButton && its.isEnabled
            guard kind != .closeButton else { continue }
            button.target = self
            button.action = kind == .zoomButton ? #selector(pressZoom(_:)) : #selector(performMiniaturize(_:))
        }
    }

    // MARK: Following the window

    private func follow() {
        guard let host else { return }
        // A window that fills the screen has no round corners and no buttons of its own.
        let isPlain = host.styleMask.contains(.fullScreen) || !host.styleMask.contains(.titled)
        let style: NSWindow.StyleMask = isPlain ? [.borderless] : [.titled, .fullSizeContentView, .miniaturizable, .resizable]
        if styleMask != style, !waitsForComposition() {
            // A new style takes the keyboard focus from the field that has it, and a field that gets it back selects its whole text: the
            // next letter would replace everything that was typed.
            let editor = firstResponder as? NSTextView
            let selection = editor?.selectedRanges
            let responder = editor?.isFieldEditor == true ? editor?.delegate as? NSResponder : firstResponder
            styleMask = style
            if let responder, responder !== self, firstResponder !== responder { makeFirstResponder(responder) }
            if let selection, let now = firstResponder as? NSTextView, now.selectedRanges != selection,
               selection.allSatisfy({ NSMaxRange($0.rangeValue) <= (now.string as NSString).length }) { now.selectedRanges = selection }
        }
        // Resizable, or the system turns the green button off; of one size, so that it cannot be pulled away from the window's edges.
        maxSize = host.frame.size
        minSize = host.frame.size
        if frame != host.frame { setFrame(host.frame, display: true) }
        showWindowButtons()
        let height = isPlain ? 0 : max(host.frame.height - host.contentLayoutRect.maxY, 0)
        if strip.height != height { strip.height = height }
    }

    /// A new style would end what is being composed in the middle of a word: it waits until the word is done.
    private func waitsForComposition() -> Bool {
        composition.forEach(NotificationCenter.default.removeObserver)
        composition = []
        guard let editor = firstResponder as? NSTextView, editor.hasMarkedText() else { return false }
        composition = [NSText.didChangeNotification, NSText.didEndEditingNotification, NSTextView.didChangeSelectionNotification].map { name in
            NotificationCenter.default.addObserver(forName: name, object: editor, queue: .main) { [weak self] _ in
                // After the change: the text is not in order before it.
                Task { @MainActor [weak self] in self?.follow() }
            }
        }
        return true
    }

    private func observe(_ name: Notification.Name, of host: AnyObject?, _ act: @escaping @MainActor (FlayerDialogPanel) -> Void) {
        observers.append(NotificationCenter.default.addObserver(forName: name, object: host, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { if let self { act(self) } }
        })
    }
}

/// How high the strip is by which the window is moved: the dialog keeps its controls out of it.
@MainActor
@Observable
final class FlayerDialogStrip {
    var height: CGFloat = 0
}

/// What a double click on the title bar does, as set in the system settings.
enum FlayerDialogTitleAction: Equatable {
    case zoom, miniaturize, none

    init(setting: String?) {
        switch setting {
        case "Minimize": self = .miniaturize
        case "None": self = .none
        // "Maximize", "Fill", or never set.
        default: self = .zoom
        }
    }

    static var system: Self { Self(setting: UserDefaults.standard.string(forKey: "AppleActionOnDoubleClick")) }
}

/// A dialog over a window. The main window lends its ground, its layout and the film that plays; a small window has none of that and
/// gets the ground drawn over its own page.
struct FlayerDialogOver<Content: View>: View {
    let width: CGFloat
    let surroundings: RoomSurroundings?
    var strip = FlayerDialogStrip()
    let content: Content
    @Environment(\.flayerTextScale) private var textScale

    static func width(_ asked: CGFloat, scale: CGFloat) -> CGFloat { FlayerMetrics.widened(max(asked, FlayerMetrics.dialogWideWidth), scale: scale) }

    var body: some View {
        let lent = surroundings ?? .any
        // The room's one width, unless the dialog asks for more.
        let shown = Self.width(width, scale: textScale)
        GeometryReader { proxy in
            RoomDialogStage(covers: false) {
                content
                    .environment(\.flayerDialogTextWidth, FlayerDialog.textWidth(shown))
                    .frame(width: min(shown, proxy.size.width))
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .environment(\.roomTitleStrip, strip.height)
        .background { if surroundings == nil { RoomLentGround(surroundings: lent) } }
        .environment(\.roomStage, surroundings?.stage)
        .environment(\.roomFrame, surroundings?.frame)
        .environment(\.roomFilm, surroundings?.film)
        .modifier(FlayerDialogInk(surroundings: lent))
    }
}

/// The film's colour for glass, switches and sliders.
private struct FlayerDialogInk: ViewModifier {
    let surroundings: RoomSurroundings?

    func body(content: Content) -> some View {
        let ink = surroundings?.stage.ink ?? .empty(dark: true)
        content.environment(\.roomInk, ink).tint(Color(nsColor: ink.tint))
    }
}

/// The current film's ground out of focus, or the empty one, for a window that has no ground of its own.
private struct RoomLentGround: View {
    let surroundings: RoomSurroundings?

    var body: some View {
        if let surroundings { RoomSoftGround(stage: surroundings.stage) } else { Color(nsColor: RoomInk.empty(dark: true).color) }
    }
}

/// The ground and the colour of a dialog that is a window of its own.
struct FlayerDialogGround: ViewModifier {
    let surroundings: RoomSurroundings?

    func body(content: Content) -> some View {
        content.background { RoomLentGround(surroundings: surroundings) }.modifier(FlayerDialogInk(surroundings: surroundings))
    }
}
