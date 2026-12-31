import AppKit
import SwiftUI
import Observation
import WebKit

final class FlayerWindow: NSWindow {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { true }

    /// Asked before the user or the system takes the window: on the way into a film and back it is larger than what shows of it, and has to be
    /// an ordinary one again first.
    var settles: (() -> Void)?
    /// Where a press goes on the way (`RoomFlight+Window`): to what is seen under the pointer.
    enum Press {
        case send(NSEvent), drag(NSEvent)
        /// For a window button; `back` is due when the button has been let go.
        case button(NSEvent, back: () -> Void)
        /// For something that can hardly be seen yet.
        case nothing
    }
    var routes: ((NSEvent) -> Press)?
    private var putsBack: (() -> Void)?

    /// The window stood somewhere else for a button's sake. Before the button does anything with the window it is where it belongs.
    func putBack() {
        let back = putsBack
        putsBack = nil
        back?()
    }

    override func sendEvent(_ event: NSEvent) {
        switch event.type {
        case .leftMouseDown, .leftMouseDragged, .leftMouseUp, .rightMouseDown, .rightMouseDragged, .rightMouseUp:
            switch routes?(event) ?? .send(event) {
            case .send(let event): super.sendEvent(event)
            case .drag(let event): super.performDrag(with: event)
            case .button(let event, let back):
                putBack()
                putsBack = back
                super.sendEvent(event)
                // A button that keeps the events to itself until it is let go has done so by now.
                if NSEvent.pressedMouseButtons & 1 == 0, NSApp.currentEvent?.type == .leftMouseUp { putBack() }
            case .nothing: break
            }
            if event.type == .leftMouseUp { putBack() }
        case .mouseMoved:
            FlayerPointer.moved()
            super.sendEvent(event)
        default: super.sendEvent(event)
        }
    }

    override func performDrag(with event: NSEvent) { settles?(); super.performDrag(with: event) }

    override func toggleFullScreen(_ sender: Any?) { settles?(); super.toggleFullScreen(sender) }

    /// The documented way to lift the shape a film gives the window.
    func liftAspectLock() { contentResizeIncrements = NSSize(width: 1, height: 1) }

    /// With the film's shape the window would only become as wide as the screen. It is no ordinary window then and the shape is lifted, and
    /// the system, for which it is not large yet, would enlarge it once more instead of bringing it back. So the shape goes first, whether
    /// the menu, the green button or the title bar asked.
    override func zoom(_ sender: Any?) {
        settles?()
        if contentAspectRatio != .zero { liftAspectLock() }
        super.zoom(sender)
    }
}

/// Hosting view for the chrome. Adds the native classic right-click menu and
/// trackpad/mouse-wheel gestures over the video area.
final class FlayerChromeHostingView: NSHostingView<AnyView> {
    var contextMenuProvider: (() -> NSMenu)?
    /// Whether the window's other host has the pointer and the keys now (the pages in the room, the player over a film). The views of a
    /// host that is not shown take no click that is meant for the other, no focus, no shortcut, and VoiceOver does not see them.
    var isAside: () -> Bool = { false }

    /// It is on its way but can hardly be seen yet: it takes no click, everything else is as `isAside` says.
    var isUnlit: () -> Bool = { false }

    override func hitTest(_ point: NSPoint) -> NSView? { isAside() || isUnlit() ? nil : super.hitTest(point) }

    override var acceptsFirstResponder: Bool { !isAside() && super.acceptsFirstResponder }
    override var canBecomeKeyView: Bool { !isAside() && super.canBecomeKeyView }
    override func isAccessibilityHidden() -> Bool { isAside() || super.isAccessibilityHidden() }
    /// Hiding the host itself does not hide what is in it from a program that walks the tree.
    override func accessibilityChildren() -> [Any]? { isAside() ? [] : super.accessibilityChildren() }
    override func accessibilityChildrenInNavigationOrder() -> [any NSAccessibilityElementProtocol]? { isAside() ? [] : super.accessibilityChildrenInNavigationOrder() }

    /// Shortcuts of a page that is not shown (⌘[ of the drive browser, say) are not this window's while a film plays.
    override func performKeyEquivalent(with event: NSEvent) -> Bool { !isAside() && super.performKeyEquivalent(with: event) }
    var scrollHandler: ((NSEvent) -> Bool)?
    var magnifyHandler: ((CGFloat, NSGestureRecognizer.State) -> Void)?

    required init(rootView: AnyView) {
        super.init(rootView: rootView)
        addGestureRecognizer(NSMagnificationGestureRecognizer(target: self, action: #selector(magnify(_:))))
    }

    @MainActor required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func rightMouseDown(with event: NSEvent) {
        guard let menu = contextMenuProvider?() else { return super.rightMouseDown(with: event) }
        NSMenu.popUpContextMenu(menu, with: event, for: self)
    }

    override func scrollWheel(with event: NSEvent) {
        if scrollHandler?(event) != true { super.scrollWheel(with: event) }
    }

    @objc private func magnify(_ recognizer: NSMagnificationGestureRecognizer) {
        magnifyHandler?(recognizer.magnification, recognizer.state)
    }
}

/// Isolated, media-disabled Douyin chat page needs a real (tiny, nearly invisible)
/// place in a visible window; WebKit throttles fully hidden views.
@MainActor
final class FlayerDouyinDanmakuHost: DouyinWebDanmakuPresentationHost {
    weak var container: NSView?

    func attachDanmakuWebView(_ view: WKWebView) {
        guard let container else { return }
        view.frame = NSRect(x: 0, y: 0, width: 2, height: 2)
        view.alphaValue = 0.01
        view.setAccessibilityElement(false)
        container.addSubview(view, positioned: .below, relativeTo: container.subviews.first)
    }

    func detachDanmakuWebView(_ view: WKWebView) {
        view.removeFromSuperview()
    }
}

/// Where the frame of a window is remembered: AppKit's own place, which is the global preferences. A test keeps them in memory.
@MainActor
struct FlayerWindowFrames {
    var save: (NSWindow, String) -> Void
    /// Gives the window the stored frame; without one it keeps its own.
    var recall: (NSWindow, String) -> Void
    /// From now on every change is remembered under this name; "" remembers nothing.
    var follow: (NSWindow, String) -> Void

    static let system = FlayerWindowFrames(save: { $0.saveFrame(usingName: $1) }, recall: { _ = $0.setFrameUsingName($1) }, follow: { _ = $0.setFrameAutosaveName($1) })
}

/// The new Flayer main window: engine video view at the bottom, danmaku in the
/// middle, SwiftUI chrome on top. Binds only to PlaybackCoordinator.
@MainActor
final class FlayerWindowController: NSWindowController, NSWindowDelegate {
    let session: FlayerSession
    private let menus: FlayerMenuBuilder
    private let danmakuView = FlayerDanmakuView(frame: .zero)
    private let douyinHost = FlayerDouyinDanmakuHost()
    private var keyMonitor: Any?
    private var clickMonitor: Any?
    private var historyMonitor: Any?
    /// Keyboard navigation (Tab) moved focus last, not a click. With 键盘导航 on AppKit also
    /// makes a clicked switch or pop-up menu first responder; that focus must not take the player keys.
    var focusMovedByKeyboard: Bool { session.ui.keyboardFocus.focusMovedByKeyboard }
    /// Tap versus hold on ← and →. Tests replace it with one that has a manual clock.
    var holdSeek: FlayerHoldSeekDriver
    private var appResignObserver: NSObjectProtocol?
    private var appBecomeObserver: NSObjectProtocol?
    private var menuTrackingObserver: NSObjectProtocol?
    private var lastPlaybackRunning = false
    private var lastOverlayOpen = false
    private var lastHasMedia = false
    private var lastHoldContext = HoldContext()

    /// What a running hold cannot survive a change of: another media, the mini player, full screen.
    private struct HoldContext: Equatable {
        var source: URL?
        var isMini = false
        var isFullscreen = false
    }
    private weak var chromeView: FlayerChromeHostingView?
    /// The pages of the room, in a host of their own under the player's.
    private weak var pagesView: FlayerChromeHostingView?
    /// The host that has the keyboard when no control has.
    private var keysView: FlayerChromeHostingView? { session.hasMedia || session.ui.overlay != .none ? chromeView : pagesView }
    private func isHost(_ responder: NSResponder?) -> Bool { responder != nil && (responder === chromeView || responder === pagesView) }
    private var observation: Task<Void, Never>?
    private var lastLiveRoom: String?
    private var lastDanmakuEpoch = 0
    /// Frame autosave name in use; audio-only media gets its own when 单独保存音频/视频界面位置 is on.
    private(set) var frameProfile = FlayerWindowController.videoFrameName
    /// The canvas is black while media is loaded and the colour of the room otherwise (`FlayerCanvasView`). Also applied to the offscreen
    /// snapshot stage.
    static func configureCanvas(of window: NSWindow, showsMedia: Bool) {
        window.backgroundColor = FlayerCanvasView.canvasColor(showsMedia: showsMedia)
    }

    /// The window background and the AppKit appearance the player window has for the given state: the rule the
    /// window applies at creation, also applied to the offscreen snapshot stage.
    static func configureWindow(_ window: NSWindow, showsMedia: Bool) {
        configureCanvas(of: window, showsMedia: showsMedia)
        window.appearance = windowAppearance
    }

    /// The AppKit appearance of the player window: dark, over a film and in the room alike, so that what AppKit draws in it (pop-up menus,
    /// switches, sliders) matches the white text on the film's ground. The system's light or dark appearance decides only how bright the
    /// ground is (`RoomStage.isDark`). Panels and alerts attached to the window follow the system (`windowWillBeginSheet`).
    static var windowAppearance: NSAppearance? { NSAppearance(named: .darkAqua) }
    private weak var canvasView: FlayerCanvasView?
    private let stageView: RoomStageView
    /// The way into the film and back. It holds the window's size meanwhile.
    private(set) var camera: RoomCamera?
    private var appearanceObservation: NSKeyValueObservation?
    private var readingObservation: (any NSObjectProtocol)?
    private let frames: FlayerWindowFrames
    static let videoFrameName = "FlayerMainWindow"
    static let audioFrameName = "FlayerMainWindowAudio"
    private var lastSubtitleLift: Double?
    private var horizontalScroll: CGFloat = 0
    private var magnifyBase: Double?
    private var stretchedFullscreen = false
    private var frameBeforeMini: NSRect?
    private var desktopRestore: (frame: NSRect, level: NSWindow.Level, behavior: NSWindow.CollectionBehavior)?
    /// 最大化并盖住菜单栏: where the window was, and where it came to lie. The system may keep it below the menu bar, so its size alone does
    /// not say that it is the large one; as soon as it lies elsewhere it no longer is.
    private var maximizedPlus: (before: NSRect, reached: NSRect)?
    private var isMaximizedPlus: Bool { window != nil && maximizedPlus?.reached == window?.frame }

    init(session: FlayerSession, frames: FlayerWindowFrames = .system) {
        self.session = session
        self.frames = frames
        self.menus = FlayerMenuBuilder(session: session)
        self.holdSeek = FlayerHoldSeekDriver(session: session)
        let stage = session.ui.stage
        stage.isDark = Self.systemIsDark
        stage.reading = .system
        // The very first frame already shows the last film's ground.
        stage.loadLastGround()
        self.stageView = RoomStageView(stage: stage)
        session.customBinding = { FlayerKeyBindings.shared.command(for: $0) }
        let window = FlayerWindow(
            contentRect: NSRect(x: 0, y: 0, width: 1180, height: 760),
            styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
            backing: .buffered, defer: false)
        window.title = "Flayer"
        // Closing only hides the player; the Dock icon, 窗口 › 播放器窗口 and external opens bring it back.
        window.isReleasedWhenClosed = false
        window.titlebarAppearsTransparent = true
        window.titleVisibility = .hidden
        // Empty: it only makes the title bar as tall as the room's top row, with the window buttons in its middle.
        window.toolbar = NSToolbar()
        window.toolbarStyle = .unified
        window.titlebarSeparatorStyle = .none
        window.isMovableByWindowBackground = true
        Self.configureCanvas(of: window, showsMedia: session.hasMedia)
        window.appearance = Self.windowAppearance
        Self.setMinimumSize(FlayerMetrics.minimumWindow, of: window)
        window.collectionBehavior = [.fullScreenPrimary]
        frames.follow(window, Self.videoFrameName)
        if window.frame.origin == .zero { window.center() }
        super.init(window: window)
        window.delegate = self
        session.window = window
        session.onToggleFullscreen = { [weak self] in self?.perform(.fullscreen(stretch: false)) }
        session.onWindowCommand = { [weak self] in self?.perform($0) }
        session.controller.douyinDanmakuPresentationHost = douyinHost
        buildContent()
        installCamera()
        installKeyMonitor()
        appResignObserver = NotificationCenter.default.addObserver(forName: NSApplication.didResignActiveNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.holdSeek.cancel(.focusLost); self?.preparation.putOff() }
        }
        appBecomeObserver = NotificationCenter.default.addObserver(forName: NSApplication.didBecomeActiveNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.preparation.consider() }
        }
        // A menu (the menu bar, a context menu) takes the key-up of a held arrow; the window stays key, so nothing else would end the hold.
        menuTrackingObserver = NotificationCenter.default.addObserver(forName: NSMenu.didBeginTrackingNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.holdSeek.cancel(.focusLost) }
        }
        observeState()
        NSApp.mainMenu = menus.mainMenu()
        window.alphaValue = session.ui.options.windowOpacity
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    deinit {
        observation?.cancel()
        if let keyMonitor { NSEvent.removeMonitor(keyMonitor) }
        if let clickMonitor { NSEvent.removeMonitor(clickMonitor) }
        if let appResignObserver { NotificationCenter.default.removeObserver(appResignObserver) }
        if let appBecomeObserver { NotificationCenter.default.removeObserver(appBecomeObserver) }
        if let menuTrackingObserver { NotificationCenter.default.removeObserver(menuTrackingObserver) }
        if let historyMonitor { NSEvent.removeMonitor(historyMonitor) }
        if let readingObservation { NSWorkspace.shared.notificationCenter.removeObserver(readingObservation) }
    }

    private func buildContent() {
        guard let window else { return }
        let root = FlayerCanvasView(frame: .zero)
        root.showsMedia = session.hasMedia
        canvasView = root
        window.contentView = root
        douyinHost.container = root

        let video = session.controller.videoView
        let chrome = FlayerChromeHostingView(rootView: AnyView(PlayerChromeView(session: session, embedsPages: false)
            .environment(\.flayerKeyboardFocus, session.ui.keyboardFocus)
            .flayerTextScaleRoot()
            .flayerHostedRoot(focus: session.ui.keyboardFocus)))
        let pages = FlayerChromeHostingView(rootView: AnyView(RoomPagesView(session: session, isHosted: true)
            .environment(\.flayerKeyboardFocus, session.ui.keyboardFocus)
            .flayerTextScaleRoot()
            .flayerHostedRoot(focus: session.ui.keyboardFocus)))
        chromeView = chrome
        pagesView = pages
        for host in [chrome, pages] {
            host.contextMenuProvider = { [weak self] in self?.menus.contextMenu() ?? NSMenu() }
            host.scrollHandler = { [weak self, weak host] event in host.flatMap { self?.handleScroll(event, in: $0) } ?? false }
            host.magnifyHandler = { [weak self] magnification, state in self?.handleMagnify(magnification, state: state) }
            host.sizingOptions = []
            // Pages and player lay themselves out from the window's upper edge; the title bar is part of their top row.
            host.safeAreaRegions = []
        }
        chrome.isAside = { [weak self] in self.map { Self.pagesTakePointer(hasMedia: $0.session.hasMedia, move: $0.session.ui.roomMove, overlay: $0.session.ui.overlay) } ?? false }
        pages.isAside = { [weak self] in self.map { !Self.pagesTakePointer(hasMedia: $0.session.hasMedia, move: $0.session.ui.roomMove, overlay: $0.session.ui.overlay) } ?? false }
        pages.isUnlit = { [weak self] in self.map { $0.session.ui.roomMove == .leaving && $0.session.ui.roomLights.current.pages <= 0.5 } ?? false }
        chrome.nextKeyView = pages
        pages.nextKeyView = chrome
        canvasView?.ink = session.ui.stage.ink
        for view in [video, danmakuView, stageView, pages, chrome] as [NSView] {
            view.translatesAutoresizingMaskIntoConstraints = true
            view.autoresizingMask = []
            root.addSubview(view)
        }
        root.layers = .init(film: [video, danmakuView, chrome], stage: stageView, pages: pages)
        window.initialFirstResponder = session.hasMedia ? chrome : pages
    }

    /// Who gets the pointer: the pages while nothing plays and on the way back (a film can be started there and turns the camera round),
    /// unless an overlay lies over them. On the way in nobody needs it; the player has it then, whose controls are not lit yet.
    static func pagesTakePointer(hasMedia: Bool, move: RoomMove?, overlay: FlayerOverlay) -> Bool {
        guard overlay == .none else { return false }
        switch move {
        case .leaving: return true
        case .entering: return false
        case nil: return !hasMedia
        }
    }

    // MARK: - The room and the camera

    private static var systemIsDark: Bool { NSApplication.shared.effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua }

    private func installCamera() {
        guard let window else { return }
        let camera = RoomCamera(window: window, view: stageView, ui: session.ui, around: .init(
            hasMedia: { [weak self] in self?.session.hasMedia ?? false },
            isSeen: { [weak self] in self?.isSeen() ?? false },
            isFree: { [weak self] in self?.windowIsOrdinary ?? false },
            firstFrame: { [weak self] in self?.session.controller.firstFramePresented ?? true },
            pause: { [weak self] in self?.session.controller.pause() },
            close: { [weak self] in self?.session.closeOnArrival() },
            choosesFrame: { [weak self] in
                self?.applyPlayerMounted(used: true)
                self?.chooseFrame(for: $0)
            },
            contentX: { [weak self] size in
                RoomLayout.frame(windowSize: size, sidebarWidth: HomeSidebar.width(textScale: FlayerTextSize.effectiveScale(FlayerPreferencesStore.shared.value.interfaceTextSize)),
                                 sidebarHidden: self?.session.ui.navigation.sidebarHidden ?? false).contentX
            },
            frozen: { [weak self] in await self?.session.controller.pictureOnScreenAsync() },
            holdsWindow: { [weak self] in self?.holdWindow($0) },
            standsAside: { [weak self] in self?.windowStandsAside($0) },
            changed: { [weak self] in self?.applyMove() },
            hosts: { [weak self] in self?.roomHosts ?? RoomHosts() },
            whileFilmRests: { [weak self] in self?.whileFilmRests($0) ?? $0({}) }))
        self.camera = camera
        session.roomCamera = camera
        (window as? FlayerWindow)?.settles = { [weak self] in self?.settleWindow() }
        (window as? FlayerWindow)?.routes = { [weak camera, weak window] event in window.flatMap { camera?.route(event, in: $0) } ?? .send(event) }
        if !session.hasMedia { session.ui.holdControls() }
        session.ui.roomLights.applies = { [weak self] in self?.lightPages($0) }
        lightPages(session.ui.roomLights.current)
        appearanceObservation = NSApp.observe(\.effectiveAppearance) { [weak self] _, _ in
            MainActor.assumeIsolated { self?.session.ui.stage.isDark = Self.systemIsDark }
        }
        readingObservation = NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.accessibilityDisplayOptionsDidChangeNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.session.ui.stage.reading = .system }
        }
    }

    /// What follows the camera besides the window's frame. Each part does nothing when nothing changed.
    private func applyMove() {
        canvasView?.filmSize = camera?.filmSizeOnTheWay
        canvasView?.pagesSize = session.ui.roomMove == nil ? nil : session.ui.roomFrozenSize
        applyPagesMounted()
        applyPlayerMounted(used: session.hasMedia || session.ui.roomMove != nil)
        applyWindowButtons()
        applyAspectLock()
    }

    private func lightPages(_ light: RoomLight) {
        guard let pagesView else { return }
        pagesView.alphaValue = light.pages
        // On the way back they are made ready while still transparent, not when they are first seen.
        pagesView.isHidden = light.pages <= 0 && session.ui.roomMove != .leaving
    }

    private var pagesTask: Task<Void, Never>?
    private var pagesAreWanted = true

    /// The pages leave the tree a moment after the film has the window (nothing moves then), and come back before the first step of the way
    /// back, so that they are read anew as after every film.
    private func applyPagesMounted() {
        let wanted = !session.hasMedia || session.ui.roomMove != nil
        guard wanted != pagesAreWanted else { return }
        pagesAreWanted = wanted
        pagesTask?.cancel()
        if wanted { session.ui.pagesMounted = true; return }
        pagesTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(1))
            guard !Task.isCancelled, let self, !self.pagesAreWanted else { return }
            self.session.ui.pagesMounted = false
        }
    }

    private var playerTask: Task<Void, Never>?
    private var playerIsUsed = false
    /// Something was played in the controls that are up now.
    private var playerIsStale = false
    static let playerRest: Duration = .milliseconds(500)

    /// Every film finds the controls new. They are taken down when the window has rested in the room for a moment and put up again when it
    /// has been idle (`preparation`); a film that comes before that has them made in the turn of its click, before the camera starts.
    private func applyPlayerMounted(used: Bool) {
        let ui = session.ui
        guard used != playerIsUsed else { return }
        playerIsUsed = used
        playerTask?.cancel()
        if used {
            if playerIsStale { ui.playerNumber += 1 }
            ui.playerMounted = true
            playerIsStale = true
            return
        }
        playerTask = Task { [weak self] in
            try? await Task.sleep(for: Self.playerRest)
            guard !Task.isCancelled, let self, !self.playerIsUsed else { return }
            self.session.ui.playerMounted = false
            self.playerIsStale = false
            self.preparation.renew()
        }
    }

    /// Tests answer for a window that is not on a screen, and for an application that is not the active one.
    lazy var isSeen: () -> Bool = { [weak self] in
        guard let window = self?.window else { return false }
        return window.isVisible && !window.isMiniaturized && window.occlusionState.contains(.visible)
    }
    var isActive: () -> Bool = { NSApp.isActive }

    /// The player's controls are put up unseen and the engine is made ready before the film, which then does not pay for them. Full screen
    /// and the mini player count as well: the next film starts in them too, and nothing of this is seen.
    private(set) lazy var preparation = RoomPreparation(state: { [weak self] in
        guard let self else { return .init() }
        let last = NSApp.currentEvent?.timestamp ?? 0
        return .init(isUsed: self.isSeen() && self.isActive(), hasMedia: self.session.hasMedia,
                     isMoving: self.session.ui.roomMove != nil, quiet: ProcessInfo.processInfo.systemUptime - last)
    }, launchBringsFilm: { FlayerLaunchState.launchCarriesItems }, prepare: { [weak self] in
        guard let self else { return }
        self.session.ui.playerMounted = true
        // Also after a film: closing gives up an engine that it did not use. Where there is one, this does nothing.
        self.session.controller.prepareEngine()
    })

    /// Not full screen, not the mini player, not on the desktop, and not filling the screen: only such a window takes the film's shape.
    private var windowIsOrdinary: Bool {
        guard let window else { return false }
        let ui = session.ui
        guard !window.styleMask.contains(.fullScreen), !ui.isFullscreen, !ui.isMiniMode, !ui.isDesktopMode, desktopRestore == nil, !isMaximizedPlus else { return false }
        return Self.isOrdinary(frame: window.frame, screen: window.screen?.frame, isZoomed: window.isZoomed, placed: camera?.placedFrame)
    }

    /// The part of it that is read from the frame, so that no flag can be left over: a window over the menu bar is one as long as it lies
    /// there. A window the camera has just shaped may look zoomed to the system by its size alone.
    static func isOrdinary(frame: NSRect, screen: NSRect?, isZoomed: Bool, placed: NSRect?) -> Bool {
        if let screen, frame.width >= screen.width - 1, frame.height >= screen.height - 1 { return false }
        guard isZoomed else { return true }
        return placed.map { abs($0.minX - frame.minX) < 1 && abs($0.minY - frame.minY) < 1 && abs($0.width - frame.width) < 1 && abs($0.height - frame.height) < 1 } ?? false
    }

    /// The camera takes the window's size or has given it back. In between nothing is remembered, and a film may make the window lower
    /// than the room can be.
    private func holdWindow(_ held: Bool) {
        guard let window else { return }
        Self.suspendFrameSaving(held, of: window, profile: frameProfile, in: frames)
        windowIsHeld = held
        applyMinimumSize()
        // Music after a film: the room's size went under the film's own name, and now the other frame may come.
        if !held { applyFrameProfile() }
    }

    private var windowIsHeld = false

    /// The window is moved for a moment (`FlayerWindow.putBack`): nothing of that is remembered. A held window's frame is not anyway.
    private func windowStandsAside(_ aside: Bool) {
        guard let window, !windowIsHeld else { return }
        Self.suspendFrameSaving(aside, of: window, profile: frameProfile, in: frames)
    }

    private func applyMinimumSize() {
        guard let window else { return }
        Self.setMinimumSize(session.ui.isMiniMode ? FlayerMetrics.minimumMiniWindow : windowIsHeld ? FlayerMetrics.minimumFilmWindow : FlayerMetrics.minimumWindow, of: window)
    }

    /// AppKit adds the height of a toolbar to the smallest height it is given, although the content runs under the toolbar here.
    static func setMinimumSize(_ size: NSSize, of window: NSWindow) {
        window.minSize = size
        let added = window.minSize.height - size.height
        if added > 0 { window.minSize = NSSize(width: size.width, height: size.height - added) }
    }

    /// Zooming has no event of its own that says it is over, so the window is looked at when it has stood still for a moment.
    private var formCheck: Task<Void, Never>?
    func windowDidResize(_ notification: Notification) {
        guard session.ui.roomMove == nil, session.hasMedia || camera?.holdsWindow == true else { return }
        formCheck?.cancel()
        formCheck = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(300))
            guard !Task.isCancelled, let self, self.window?.inLiveResize == false else { return }
            self.camera?.windowFormChanged()
        }
    }

    func windowDidEndLiveResize(_ notification: Notification) { windowDidResize(notification) }

    /// While the window has the film's size its frame is not remembered: what is saved is the size in the room.
    static func suspendFrameSaving(_ suspended: Bool, of window: NSWindow, profile: String, in frames: FlayerWindowFrames) {
        // Either way the size in the room is what is stored now: before the window leaves it, and when it is back in it.
        frames.save(window, profile)
        frames.follow(window, suspended ? "" : profile)
    }

    /// While a film plays in an ordinary window the window keeps its shape, so there are no bars.
    private func applyAspectLock() {
        guard let window else { return }
        let wanted = camera?.lockedAspect.map { NSSize(width: $0, height: 1) }
        if let wanted {
            if abs(window.contentAspectRatio.width - wanted.width) > 0.001 || window.contentAspectRatio.height != 1 { window.contentAspectRatio = wanted }
        } else if window.contentAspectRatio != .zero {
            liftAspectLock()
        }
    }

    private func liftAspectLock() { (window as? FlayerWindow)?.liftAspectLock() }

    private var windowButtonsAlpha: CGFloat?

    /// The one place that sets how visible the window buttons are: on the way they go with the pages and come with the player's controls;
    /// otherwise they follow the controls.
    private func applyWindowButtons() {
        let ui = session.ui
        // The mini window has a cross of its own in that corner, also while the next film is being opened.
        let isMini = ui.isMiniMode && session.hasMedia
        let shown = (session.controlsShown && !ui.controlsHeld || session.model.media == nil) && !ui.isDesktopMode && !isMini
        let light = ui.roomLights.current
        let moving = ui.roomMove != nil
        let alpha: CGFloat = moving ? max(light.pages, shown ? light.player : 0) : shown ? 1 : 0
        // The three share one container; the title bar draws nothing else.
        guard let container = window?.standardWindowButton(.closeButton)?.superview else { return }
        // Transparent alone they would still take the clicks.
        if container.isHidden != isMini { container.isHidden = isMini }
        guard alpha != windowButtonsAlpha else { return }
        windowButtonsAlpha = alpha
        if moving { container.alphaValue = alpha } else { FlayerMotion.animate(FlayerMotion.chrome) { container.animator().alphaValue = alpha } }
    }

    // MARK: - State observation (traffic lights, danmaku, stacking)

    private func observeState() {
        observation = Task { [weak self] in
            while !Task.isCancelled {
                guard let self else { return }
                await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                    withObservationTracking {
                        roomPaced("applyState") { self.applyState() }
                    } onChange: {
                        continuation.resume()
                    }
                }
            }
        }
    }

    private func applyState() {
        let ui = session.ui
        let model = session.model
        // Playback started running (a slow open finished): the idle delay may have passed while the source was opening.
        let running = session.isPlaybackRunning
        if FlayerUIState.shouldRescheduleHide(wasRunning: lastPlaybackRunning, isRunning: running) { ui.scheduleHide() }
        lastPlaybackRunning = running
        canvasView?.showsMedia = session.hasMedia
        canvasView?.ink = ui.stage.ink
        _ = (session.controlsShown, ui.isDesktopMode, ui.isFullscreen, ui.isMiniMode, ui.roomMove, session.controller.firstFrame.generation)
        // The frame of what is loaded (music, video) before the camera takes the window from it.
        applyFrameProfile()
        let shape = playsMusic ? nil : videoSize().map { Double($0.width / $0.height) }
        if let shape { session.noteAspect(shape) }
        camera?.mediaChanged(aspect: shape, keepsWindow: model.media.map { playsMusic || $0.isStillImage }, isMusic: playsMusic, file: model.media?.sourceURL)
        applyMove()
        applyKeyOwnership()
        // The rest has nothing to do with the way and waits until it is over; the end of it brings this method again.
        guard ui.roomMove == nil else { return }
        window?.title = model.media?.title ?? "Flayer"
        danmakuView.opacity = ui.danmakuOpacity
        danmakuView.speed = ui.danmakuSpeed
        danmakuView.area = ui.danmakuArea
        danmakuView.fontScale = ui.danmakuFontScale
        danmakuView.density = ui.danmakuDensity
        danmakuView.filter = ui.danmakuFilter
        danmakuView.paused = model.media != nil && !session.isPlaybackRunning
        danmakuView.rate = model.live == nil ? model.rate : 1
        let room = (ui.danmakuEnabled && model.live?.danmakuAvailable == true) ? model.live?.roomID : nil
        let vod = (ui.danmakuEnabled && model.live == nil) ? ui.vodDanmaku.flatMap { $0.belongs(to: model.media?.sourceURL) ? $0 : nil } : nil
        if ui.danmakuEpoch != lastDanmakuEpoch { lastDanmakuEpoch = ui.danmakuEpoch; danmakuView.clear() }
        let source = room.flatMap { id in model.live.map { LiveDanmakuSources.subscriptionKey(platformID: $0.platform.id, roomID: id, generation: session.controller.generation) } } ?? vod.map { "vod:" + $0.id.uuidString }
        if source != lastLiveRoom {
            lastLiveRoom = source
            if room != nil {
                danmakuView.attach(session.controller.danmakuStream())
            } else if let vod {
                danmakuView.attach(vod.stream(model: model))
            } else {
                danmakuView.attach(nil)
            }
        }
        _ = ui.options.topmost
        _ = model.phase
        applyTopmost()
        applySubtitleLift()
    }

    /// An overlay opening, another media, the mini player and full screen end a running hold; an overlay closing gives
    /// the keys back to the player (the sheet's field editor may still be first responder).
    func applyKeyOwnership() {
        let ui = session.ui
        let overlayOpen = ui.overlay != .none
        // Playback begins: the player has the keys again. A control reached by Tab or the arrows (the drive browser, Home) and its
        // Return that started the file would otherwise keep Space, Return and the arrows for the whole playback. A text field is left
        // alone only while an overlay is open (its search or rename field); a field editor left over from a page is not editing.
        let hasMedia = session.hasMedia
        if hasMedia != lastHasMedia {
            lastHasMedia = hasMedia
            if hasMedia { restoreKeysAtPlaybackStart(overlayOpen: overlayOpen) }
        }
        defer { giveKeysToTheShownHost() }
        // 长按 → / ← 变速播放 switched off while an arrow is pending or held: nothing may stay running.
        holdSeek.preferencesChanged()
        let context = HoldContext(source: session.model.media?.sourceURL, isMini: ui.isMiniMode, isFullscreen: ui.isFullscreen)
        if overlayOpen != lastOverlayOpen {
            lastOverlayOpen = overlayOpen
            if overlayOpen { holdSeek.cancel(.interrupted) } else { restoreKeysToPlayer() }
        }
        if context != lastHoldContext {
            lastHoldContext = context
            holdSeek.cancel(.interrupted)
        }
    }

    private weak var lastKeysView: FlayerChromeHostingView?

    /// The window rests, or an overlay came or went: keys that are still with the host nobody sees now, or with a control in it, go to the
    /// other one. The room would otherwise answer to no key after a film.
    private func giveKeysToTheShownHost() {
        guard session.ui.roomMove == nil, let window, let shown = keysView else { return }
        let changed = lastKeysView != nil && lastKeysView !== shown
        lastKeysView = shown
        guard let aside = shown === chromeView ? pagesView : chromeView, let holder = window.firstResponder as? NSView, holder.isDescendant(of: aside),
              !FlayerInputOwnership.hasMarkedText(in: window) else { return }
        // A control of the player that had the focus ring is not one of the page.
        if changed { session.ui.keyboardFocus.clear(); session.ui.keyboardFocus.setFocusMovedByKeyboard(false) }
        window.makeFirstResponder(shown)
    }

    /// Whether something other than the player holds the keys: the first responder is not the chrome view, or the focus tracker reports a
    /// control, or focus was moved by the keyboard (even if the control that had it is already gone). One test for playback start and
    /// for an overlay closing.
    private func playerKeysNeedReturning() -> Bool {
        guard window != nil else { return false }
        return window?.firstResponder !== keysView || session.ui.keyboardFocus.isActive || focusMovedByKeyboard
    }

    /// Playback begins: the keyboard-moved flag is always cleared; the keys go back to the player unless an overlay is open (its field may
    /// be editing; closing the overlay runs the same test, `restoreKeysToPlayer`).
    private func restoreKeysAtPlaybackStart(overlayOpen: Bool) {
        let needed = playerKeysNeedReturning()
        session.ui.keyboardFocus.setFocusMovedByKeyboard(false)
        guard FlayerKeyOwnership.returnsKeysToPlayerAtPlaybackStart(overlayOpen: overlayOpen), needed else { return }
        // Taking first responder from a field with marked text would cancel the input-method composition.
        guard !FlayerInputOwnership.hasMarkedText(in: window) else { return }
        resignControlFocus()
    }

    /// After a sheet or overlay closes: Space and the arrows control playback again, not a leftover field editor or control.
    func restoreKeysToPlayer() {
        guard playerKeysNeedReturning(), !FlayerInputOwnership.hasMarkedText(in: window) else { return }
        resignControlFocus()
    }

    /// Audio-only and video media remember separate window frames. Mini mode and full
    /// screen manage their own geometry, so the profile only switches in the normal window.
    private func applyFrameProfile() {
        let ui = session.ui
        if ui.options.separateWindowFramesForAudio, session.model.media != nil {
            applyFrameProfile(playsMusic ? Self.audioFrameName : Self.videoFrameName)
        } else if !ui.options.separateWindowFramesForAudio {
            applyFrameProfile(Self.videoFrameName)
        }   // no media: keep whichever profile was last in use
    }

    /// The camera is about to leave the room: the size it comes back to is that of the frame this kind of file has.
    func chooseFrame(for cue: RoomCue) {
        guard cue.kindIsKnown, session.ui.options.separateWindowFramesForAudio else { return }
        applyFrameProfile(cue.isMusic ? Self.audioFrameName : Self.videoFrameName, onTheWay: true)
    }

    /// `onTheWay`: the camera itself asks for it and goes on from the new frame.
    private func applyFrameProfile(_ wanted: String, onTheWay: Bool = false) {
        let ui = session.ui
        guard wanted != frameProfile, let window, !ui.isMiniMode, !ui.isFullscreen, !ui.isDesktopMode,
              !window.styleMask.contains(.fullScreen), onTheWay || ui.roomMove == nil else { return }
        // While a film gives the window its size, that size belongs to neither profile; the change waits until it is given back.
        guard camera?.holdsWindow != true else { return }
        frames.save(window, frameProfile)
        frames.follow(window, "")
        frames.recall(window, wanted)   // first use keeps the current frame
        frames.follow(window, wanted)
        frameProfile = wanted
    }

    /// How far subtitles go up for the controls, in percent of the window's height. They stand above the line in every window that is high enough
    /// to have a place there; at most four tenths, so that they stay in the lower half.
    static func subtitleLift(width: CGFloat, height: CGFloat) -> CGFloat {
        height > 200 ? min(40, FlayerMetrics.transportClearance(windowWidth: width) / height * 100) : 0
    }

    /// Moves mpv-rendered subtitles above the floating transport while it is visible.
    private func applySubtitleLift() {
        let ui = session.ui
        // The window is still changing its height; this runs again when it rests.
        guard ui.roomMove == nil else { return }
        let visible = session.hasMedia && !ui.isMiniMode && session.controlsShown
        let height = window?.contentView?.bounds.height ?? 0
        let atBottom = session.controller.commandRuntime?.videoService?.preferences.subtitlesAtBottom == true
        let lift = visible && !atBottom ? Self.subtitleLift(width: window?.contentView?.bounds.width ?? 0, height: height) : 0
        guard lift != lastSubtitleLift, let services = session.controller.commandRuntime?.mpvServices, services.isAvailable else { return }
        lastSubtitleLift = lift
        Task { try? await services.set("sub-pos", number: 100 - lift) }
    }

    private func applyTopmost() {
        guard let window, !session.ui.isDesktopMode else { return }
        let ui = session.ui
        let floating: Bool
        switch ui.options.topmost {
        case .off: floating = ui.isMiniMode
        case .always: floating = true
        case .playing: floating = session.isPlaybackRunning || ui.isMiniMode
        case .fullscreen: floating = ui.isFullscreen || ui.isMiniMode
        }
        let level: NSWindow.Level = floating ? .floating : .normal
        if window.level != level { window.level = level }
    }

    // MARK: - Window commands

    func perform(_ command: FlayerWindowCommand) {
        guard let window else { return }
        let ui = session.ui
        switch command {
        case .applyTopmost, .applyOpacity, .newInstance, .resignControlFocus: break
        // The command sets the window itself: the camera first goes to the end of its way.
        default: camera?.finish()
        }
        switch command {
        case .minimize:
            window.miniaturize(nil)
        case .toggleMini:
            toggleMini()
        case .videoScale(let scale):
            guard let size = videoSize() else { ui.showOSD(FL("当前没有视频画面"), symbol: "rectangle"); return }
            setContentSize(CGSize(width: size.width * scale, height: size.height * scale))
            ui.showOSD(FL("窗口 \(FlayerL10n.decimal("%g", scale)) 倍视频尺寸"), symbol: "rectangle.expand.vertical")
        case .maximize:
            if !window.isZoomed { window.zoom(nil) }
        case .toggleMaximize:
            window.zoom(nil)
        case .maximizeCoveringMenuBar:
            // Moved or resized by hand meanwhile, it is not the large one any more: then it is made so again.
            if let restore = maximizedPlus?.before, isMaximizedPlus {
                maximizedPlus = nil
                window.setFrame(restore, display: true, animate: true)
                camera?.windowFormChanged()
            } else if let screen = window.screen {
                let before = window.frame
                // The film's shape would keep it from filling the screen.
                liftAspectLock()
                window.setFrame(screen.frame, display: true, animate: true)
                maximizedPlus = (before, window.frame)
            }
        case .borderlessFit:
            guard let size = videoSize() else { return }
            let width = window.contentLayoutRect.width
            setContentSize(CGSize(width: width, height: width * size.height / max(size.width, 1)))
        case .customSize:
            if let size = ui.options.customWindowSize { setContentSize(size) } else { perform(.promptCustomSize) }
        case .promptCustomSize:
            promptCustomSize()
        case .fullscreen(let stretch):
            toggleFullscreen(stretch: stretch)
        case .resizeStep(let factor):
            var frame = window.frame
            let newSize = NSSize(width: frame.width * factor, height: frame.height * factor)
            frame.origin.x -= (newSize.width - frame.width) / 2
            frame.origin.y -= (newSize.height - frame.height) / 2
            frame.size = newSize
            window.setFrame(constrained(frame), display: true, animate: true)
        case .move(let dx, let dy):
            window.setFrameOrigin(NSPoint(x: window.frame.origin.x + dx, y: window.frame.origin.y + dy))
        case .center:
            window.center()
        case .corner(let corner):
            guard let visible = window.screen?.visibleFrame else { return }
            var origin = NSPoint(x: visible.minX, y: visible.minY)
            if corner == 1 || corner == 3 { origin.x = visible.maxX - window.frame.width }
            if corner == 0 || corner == 1 { origin.y = visible.maxY - window.frame.height }
            window.setFrameOrigin(origin)
        case .contentSize(let size):
            setContentSize(size)
        case .toggleDesktopMode:
            toggleDesktopMode()
        case .applyTopmost:
            applyTopmost()
        case .applyOpacity:
            FlayerMotion.animate(FlayerMotion.standard) { window.animator().alphaValue = ui.options.windowOpacity }
        case .newInstance(let urls):
            launchNewInstance(urls)
        case .resignControlFocus:
            resignControlFocus()
        }
    }

    private var playsMusic: Bool { session.model.media.map { FlayerSession.isMusic($0, tracks: session.model.tracks) } ?? false }

    /// The size the picture is shown at, which gives the window its shape: rotation, pixel shape, aspect override and crop are in it. nil
    /// while a file or another stream of it is being opened; the window stays as it is then. It is never that of the file before.
    private func videoSize() -> CGSize? { session.controller.displaySize }

    private func setContentSize(_ size: CGSize) {
        guard let window else { return }
        if window.styleMask.contains(.fullScreen) { window.toggleFullScreen(nil) }
        var frame = window.frameRect(forContentRect: NSRect(origin: .zero, size: size))
        frame.origin = NSPoint(x: window.frame.midX - frame.width / 2, y: window.frame.midY - frame.height / 2)
        window.setFrame(constrained(frame), display: true, animate: true)
    }

    private func constrained(_ frame: NSRect) -> NSRect {
        guard let visible = window?.screen?.visibleFrame ?? NSScreen.main?.visibleFrame else { return frame }
        var result = frame
        result.size.width = min(max(result.width, 320), visible.width)
        result.size.height = min(max(result.height, 200), visible.height)
        result.origin.x = min(max(result.origin.x, visible.minX), visible.maxX - result.width)
        result.origin.y = min(max(result.origin.y, visible.minY), visible.maxY - result.height)
        return result
    }

    /// Internal test hook overriding `window.toggleFullScreen(nil)` so headless tests can assert fullscreen exits without opening a Space.
    internal var fullscreenToggler: ((Bool) -> Void)?

    private func toggleFullscreen(stretch: Bool) {
        if let fullscreenToggler { fullscreenToggler(stretch); return }
        guard let window else { return }
        let entering = !window.styleMask.contains(.fullScreen)
        if entering, stretch, let services = session.controller.commandRuntime?.mpvServices, services.isAvailable {
            stretchedFullscreen = true
            Task { try? await services.set("keepaspect", flag: false) }
        }
        window.toggleFullScreen(nil)
    }

    private func toggleMini() {
        guard let window else { return }
        let ui = session.ui
        if ui.isMiniMode {
            ui.isMiniMode = false
            // A command may have opened it unseen.
            ui.inspectorVisible = false
            applyMinimumSize()
            if let frame = frameBeforeMini { window.setFrame(frame, display: true, animate: true) }
            frameBeforeMini = nil
            camera?.windowFormChanged()
        } else {
            session.leaveSettings(forGood: true)   // the mini player is too small for them
            if window.styleMask.contains(.fullScreen) { window.toggleFullScreen(nil) }
            frameBeforeMini = window.frame
            ui.isMiniMode = true
            ui.inspectorVisible = false
            applyMinimumSize()
            let aspect = videoSize().map { $0.height / max($0.width, 1) } ?? 9.0 / 16
            let width: CGFloat = 400
            var frame = window.frameRect(forContentRect: NSRect(x: 0, y: 0, width: width, height: max(140, width * aspect)))
            if let visible = window.screen?.visibleFrame {
                frame.origin = NSPoint(x: visible.maxX - frame.width - 24, y: visible.minY + 24)
            }
            window.setFrame(frame, display: true, animate: true)
        }
        applyTopmost()
    }

    private func toggleDesktopMode() {
        guard let window else { return }
        let ui = session.ui
        if let restore = desktopRestore {
            window.ignoresMouseEvents = false
            window.level = restore.level
            window.collectionBehavior = restore.behavior
            window.setFrame(restore.frame, display: true)
            desktopRestore = nil
            ui.isDesktopMode = false
            camera?.windowFormChanged()
            ui.showOSD(FL("已退出桌面播放"), symbol: "desktopcomputer")
            applyTopmost()
            return
        }
        guard let screen = window.screen ?? NSScreen.main else { return }
        if window.styleMask.contains(.fullScreen) { window.toggleFullScreen(nil) }
        // The window will stop receiving events; explain how to leave before entering.
        let alert = NSAlert()
        alert.messageText = FL("开启桌面播放？")
        alert.informativeText = FL("视频将作为桌面背景播放，窗口不再响应鼠标。再次选择“全部功能 › 屏幕 › 桌面播放”，或在命令面板（⌘K）搜索“桌面播放”即可退出。")
        alert.addButton(withTitle: FL("开启"))
        alert.addButton(withTitle: FL("取消"))
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        session.leaveSettings(forGood: true)   // the window will take no clicks
        desktopRestore = (window.frame, window.level, window.collectionBehavior)
        ui.isDesktopMode = true
        ui.inspectorVisible = false
        ui.overlay = .none
        window.level = NSWindow.Level(rawValue: Int(CGWindowLevelForKey(.desktopWindow)))
        window.collectionBehavior = [.canJoinAllSpaces, .stationary, .ignoresCycle]
        window.setFrame(screen.frame, display: true)
        window.ignoresMouseEvents = true
    }

    private func promptCustomSize() {
        let alert = NSAlert()
        alert.messageText = FL("自定义窗口尺寸")
        alert.informativeText = FL("输入画面区域的宽 × 高（像素）")
        let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 220, height: 24))
        let current = window?.contentLayoutRect.size ?? .zero
        let saved = session.ui.options.customWindowSize ?? current
        field.stringValue = "\(Int(saved.width))x\(Int(saved.height))"
        alert.accessoryView = field
        alert.addButton(withTitle: FL("应用"))
        alert.addButton(withTitle: FL("取消"))
        alert.window.initialFirstResponder = field
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        let parts = field.stringValue.lowercased().replacingOccurrences(of: "×", with: "x").split(separator: "x")
            .compactMap { Double($0.trimmingCharacters(in: .whitespaces)) }
        guard parts.count == 2, parts.allSatisfy({ $0 >= 160 && $0 <= 16384 }) else { NSSound.beep(); return }
        let size = CGSize(width: parts[0], height: parts[1])
        session.ui.options.customWindowSize = size
        setContentSize(size)
    }

    private func launchNewInstance(_ urls: [URL]) {
        let arguments = ["--new"] + urls.map { $0.isFileURL ? $0.path : $0.absoluteString }
        let bundle = Bundle.main.bundleURL
        if bundle.pathExtension == "app" {
            let configuration = NSWorkspace.OpenConfiguration()
            configuration.createsNewApplicationInstance = true
            configuration.arguments = arguments
            NSWorkspace.shared.openApplication(at: bundle, configuration: configuration) { _, error in
                guard let error else { return }
                Task { @MainActor in self.session.ui.showOSD(FL("无法启动新实例：\(error.localizedDescription)"), symbol: "exclamationmark.triangle") }
            }
        } else if let executable = Bundle.main.executableURL {
            let process = Process()
            process.executableURL = executable
            process.arguments = arguments
            try? process.run()
        }
    }

    // MARK: - Gestures

    private func handleScroll(_ event: NSEvent, in view: NSView) -> Bool {
        let ui = session.ui
        guard ui.overlay == .none, session.model.media != nil, session.filmIsHere else { return false }
        let point = view.convert(event.locationInWindow, from: nil)
        let scale = FlayerTextSize.effectiveScale(FlayerPreferencesStore.shared.value.interfaceTextSize)
        if PlayerListLayer.keepsScroll(x: point.x, width: view.bounds.width, listShown: session.listShown, scale: scale) { return false }
        let horizontal = abs(event.scrollingDeltaX) > abs(event.scrollingDeltaY)
        if horizontal {
            guard ui.options.trackpadGestures, event.hasPreciseScrollingDeltas, session.model.capabilities.canSeek else { return false }
            horizontalScroll += event.scrollingDeltaX
            if event.phase == .ended || event.momentumPhase == .ended { horizontalScroll = 0; return true }
            if abs(horizontalScroll) > 60 {
                session.seekRelative(horizontalScroll < 0 ? 5 : -5)
                horizontalScroll = 0
            }
            return true
        }
        guard abs(event.scrollingDeltaY) > (event.hasPreciseScrollingDeltas ? 2 : 0.1) else { return true }
        let step = event.hasPreciseScrollingDeltas ? 0.01 : 0.05
        session.changeVolume(by: event.scrollingDeltaY > 0 ? step : -step)
        return true
    }

    private func handleMagnify(_ magnification: CGFloat, state: NSGestureRecognizer.State) {
        guard session.filmIsHere else { magnifyBase = nil; return }
        guard session.ui.options.trackpadGestures, session.model.capabilities.supportsVideoFilters else { return }
        switch state {
        case .began:
            magnifyBase = session.ui.video.zoom
        case .changed:
            guard let base = magnifyBase else { return }
            session.ui.video.zoom = min(4, max(0.5, base * (1 + Double(magnification))))
            session.commitVideo()
        default:
            if magnifyBase != nil { session.ui.showOSD(FL("缩放 \(Int(session.ui.video.zoom * 100))%"), symbol: "plus.magnifyingglass") }
            magnifyBase = nil
        }
    }

    // MARK: - Keyboard

    private func installKeyMonitor() {
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: [.keyDown, .keyUp]) { [weak self] event in
            // The one consuming owner of the player window's keys; a window with a sheet attached is the sheet's.
            guard let self, let window = self.window, event.window === window, window.attachedSheet == nil else { return event }
            return self.handleMonitored(event, in: window)
        }
        // Two-finger history swipe and mouse button 4 go back from a title page.
        historyMonitor = NSEvent.addLocalMonitorForEvents(matching: [.swipe, .otherMouseDown]) { [weak self] event in
            guard let self, event.window === self.window, !self.session.filmIsHere, self.session.ui.overlay == .none else { return event }
            // A title page, or the cinema page with its detail layer open (a layer of the page, not a route of its own).
            let route = self.session.ui.navigation.route
            let cinemaDetail = route == .cinema && self.session.isCinemaDetailOpen
            guard route.titleKey != nil || cinemaDetail else { return event }
            let back = event.type == .swipe
                ? FlayerKeyRouting.goesBackFromPointer(swipeDeltaX: event.deltaX, otherButton: nil)
                : FlayerKeyRouting.goesBackFromPointer(swipeDeltaX: nil, otherButton: event.buttonNumber)
            guard back else { return event }
            if cinemaDetail { self.session.closeCinemaDetail() } else { self.session.ui.navigation.back() }
            return nil
        }
        clickMonitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) { [weak self] event in
            guard let self, let window = self.window, event.window === window else { return event }
            return self.handleMonitored(event, in: window)
        }
    }

    /// The window's monitor of keys and clicks: nil consumes the event.
    func handleMonitored(_ event: NSEvent, in window: NSWindow) -> NSEvent? {
        if event.type == .leftMouseDown || event.type == .rightMouseDown { return handleMouseDown(event) ? nil : event }
        // Idempotent with the passive monitor of the hosted root: latches input-method composition for this very event, so that
        // a Return that confirms a candidate is not read again by the field's own submit action.
        FlayerInputOwnership.observe(event, keyWindow: NSApp?.keyWindow ?? window)
        if event.type == .keyUp { return holdSeek.keyUp(event) ? nil : event }
        // The settings are recording a shortcut: the key is the recorder's.
        if FlayerKeyRecorder.isWaiting(in: window) { return event }
        session.ui.disarmDoubleClick()   // a key press ends the chance of a double-click that opened a title page
        // The field editor owns normal typing and a focused control owns Space, Return and
        // the arrows, but an overlay's Escape dismissal must also work while its search field has focus.
        let context = keyContext(in: window)
        // On the way into the film Esc turns round; on the way back the player has no keys any more.
        if let move = cameraMove(context), event.keyCode == FlayerKeyRouting.escape || move == .leaving, Self.isPlayerKey(FlayerKeyRouting.chordModifiers(event.modifierFlags)) {
            if move == .entering { session.leavePlayback() }
            return nil
        }
        let route = FlayerKeyRouting.route(keyCode: event.keyCode, flags: event.modifierFlags, context)
        // Before the pages' own ways back: the drawer lies over the page.
        if route == .closeDrawer {
            session.ui.roomCover.closeDrawer()
            return nil
        }
        // A title page goes back on Escape and ⌘[ even while one of its buttons has keyboard focus (the primary button has it on arrival).
        if FlayerKeyRouting.goesBackFromTitlePage(keyCode: event.keyCode, flags: event.modifierFlags, route: session.ui.navigation.route,
                                                  hasMedia: session.filmIsHere, context: context) {
            session.ui.navigation.back()
            return nil
        }
        // The 影视 detail layer goes back the same way (it is a layer of the page, not a route of its own).
        if FlayerKeyRouting.goesBackFromVodDetail(keyCode: event.keyCode, flags: event.modifierFlags, route: session.ui.navigation.route,
                                                  detailOpen: session.hasVodLoaded && session.vod.selectedTitle != nil,
                                                  hasMedia: session.filmIsHere, context: context) {
            session.vod.closeDetail()
            return nil
        }
        // A chart that stands open as a wall is a layer of the same page, under the detail.
        if let close = session.closeVodWall,
           FlayerKeyRouting.goesBackFromVodDetail(keyCode: event.keyCode, flags: event.modifierFlags, route: session.ui.navigation.route,
                                                  detailOpen: true, hasMedia: session.filmIsHere, context: context) {
            close()
            return nil
        }
        // The cinema's detail layer goes back the same way; Esc then ends the full-screen browsing (the layer closes first).
        if FlayerKeyRouting.goesBackFromCinemaDetail(keyCode: event.keyCode, flags: event.modifierFlags, route: session.ui.navigation.route,
                                                     detailOpen: session.isCinemaDetailOpen, hasMedia: session.filmIsHere, context: context) {
            session.closeCinemaDetail()
            return nil
        }
        if FlayerKeyRouting.exitsCinemaFullBrowse(keyCode: event.keyCode, flags: event.modifierFlags, route: session.ui.navigation.route,
                                                  detailOpen: session.isCinemaDetailOpen, fullBrowse: session.isCinemaFullBrowse,
                                                  hasMedia: session.filmIsHere, context: context) {
            session.exitCinemaFullBrowse()
            return nil
        }
        // A shelf that stands open as a wall is a layer of the same page, under the detail.
        if !context.popoverOpen, FlayerKeyRouting.goesBackFromCinemaDetail(keyCode: event.keyCode, flags: event.modifierFlags, route: session.ui.navigation.route,
                                                                           detailOpen: session.isCinemaShelfOpen, hasMedia: session.filmIsHere, context: context) {
            session.closeCinemaShelf()
            return nil
        }
        // ← and → tell a tap from a hold first; only the player's bare arrows enter it, a focused control or an overlay never.
        if holdSeek.keyDown(event, routedToPlayer: route == .player) { return nil }
        switch route {
        case .passThrough:
            if closesListFromField(event, context) { return nil }
            logRoutedAway(event, route: "passThrough", in: window, context: context)
            // F7 reached the classic key table behind an open overlay too (not behind a text field), unless the user bound the key.
            if !context.textEditing, !hasEnabledCustomBinding(for: event),
               let key = FlayerLegacyKey(keyCode: event.keyCode, modifiers: FlayerKeyRouting.chordModifiers(event.modifierFlags)) {
                perform(key)
                return nil
            }
            if context.driveBrowserOnScreen && !context.textEditing {
                let modifiers = FlayerKeyRouting.chordModifiers(event.modifierFlags)
                if !context.overlayActive, event.keyCode == FlayerKeyRouting.escape {
                    if session.hasDriveBrowserLoaded, session.driveBrowser.handleEscape(host: .page) {
                        return nil
                    }
                    if context.controlFocused {
                        resignControlFocus()
                        return nil
                    }
                    if handleKey(event) { return nil }
                }
                if (!context.overlayActive || session.ui.overlay == .nasBrowser),
                   !context.controlFocused, modifiers.isEmpty, session.hasDriveBrowserLoaded {
                    let browser = session.driveBrowser
                    if (123...126).contains(event.keyCode), browser.detail == nil, !browser.isRoot, browser.form == nil,
                       !browser.hasKeyboardItemFocus {
                        session.ui.keyboardFocus.setKeyboardNavigating(true)
                        session.ui.keyboardFocus.setFocusMovedByKeyboard(true)
                        browser.requestInitialItemFocus()
                        return nil
                    }
                    if event.keyCode == FlayerKeyRouting.backspace, !browser.isRoot, browser.form == nil,
                       !browser.hasKeyboardItemFocus {
                        browser.goUp()
                        return nil
                    }
                }
            }
            if context.cinemaOnScreen, !context.textEditing, !context.overlayActive, handleCinemaPageKey(event, context: context) == true {
                return nil
            }
            noteFocusMove(event)
            if !context.overlayActive && (event.keyCode == FlayerKeyRouting.tab || context.controlFocused || context.textEditing) {
                session.ui.noteActivity()
            }
            return event
        case .closeDrawer:   // done above
            return nil
        case .escapeSettings:
            session.escapeSettings(editing: context.textEditing) { resignControlFocus() }
            return nil
        case .closeOverlay:
            // Escape clears the drive browser's filter, else selection, else closes the panel (spec 1.2).
            if session.ui.overlay == .nasBrowser, session.driveBrowser.handleEscape(host: .overlay) { return nil }
            session.ui.overlay = .none
            return nil
        case .resignControlFocus:
            resignControlFocus()
            return nil
        case .player:
            if handleKey(event) { return nil }
            logRoutedAway(event, route: "playerUnhandled", in: window, context: context)
            noteFocusMove(event)
            return event
        }
    }

    /// The player's built-in keys are bare ones, some of them with Shift.
    private static func isPlayerKey(_ modifiers: NSEvent.ModifierFlags) -> Bool { modifiers.isEmpty || modifiers == .shift }

    /// Where the camera is going, unless an overlay or a text field has the keys.
    private func cameraMove(_ context: FlayerKeyContext) -> RoomMove? {
        context.overlayActive || context.textEditing || context.markedText ? nil : session.ui.roomMove
    }

    /// The cinema page's own keys, reached through `.passThrough` while it is on screen: Esc lets a focused poster give up its focus
    /// (else a focused control resigns it), and a bare arrow with nothing focused sends the focus into the page. nil = not a key of
    /// the page, true = taken (the event is consumed), false = left to SwiftUI.
    private func handleCinemaPageKey(_ event: NSEvent, context: FlayerKeyContext) -> Bool? {
        let modifiers = FlayerKeyRouting.chordModifiers(event.modifierFlags)
        if event.keyCode == FlayerKeyRouting.escape, modifiers.isEmpty {
            if session.cinemaPageKeys?(.escape) == true { return true }
            if context.controlFocused { resignControlFocus(); return true }
            return false
        }
        if (123...126).contains(event.keyCode), modifiers.isEmpty, !context.controlFocused {
            session.ui.keyboardFocus.setKeyboardNavigating(true)
            session.ui.keyboardFocus.setFocusMovedByKeyboard(true)
            return session.cinemaPageKeys?(.moveFocusIn(arrowKeyCode: event.keyCode)) == true
        }
        return nil
    }

    /// What the last Space or arrow that did not reach the player was, so that the next time the keys die the log says where they went.
    private var routeDiagnostic = FlayerKeyRouteDiagnostic()
    /// Where the diagnostic line goes; nil is the unified log. A test reads the line here.
    var routeLogSink: ((String) -> Void)?

    /// One log line (key name, route, type name of the focus owner; no file names, no paths) when Space or an arrow goes anywhere
    /// but the player's built-in keys while media is loaded.
    private func logRoutedAway(_ event: NSEvent, route: String, in window: NSWindow, context: FlayerKeyContext) {
        guard session.model.media != nil,
              let line = routeDiagnostic.line(keyCode: event.keyCode, flags: event.modifierFlags, isRepeat: event.isARepeat, route: route,
                                              owner: focusOwnerTypeName(in: window, context: context), now: ProcessInfo.processInfo.systemUptime)
        else { return }
        if let routeLogSink { routeLogSink(line) } else { Log.app.notice("\(line, privacy: .public)") }
    }

    /// The type that holds keyboard focus: the field editor or control that is first responder, or the focus tracker when a SwiftUI control
    /// (which leaves the hosting view first responder) holds the keys.
    func focusOwnerTypeName(in window: NSWindow, context: FlayerKeyContext) -> String {
        let responder = window.firstResponder
        if context.controlFocused, responder == nil || isHost(responder) { return String(describing: FlayerKeyboardFocus.self) }
        return responder.map { String(describing: type(of: $0)) } ?? "none"
    }

    /// What F7 does (see `FlayerLegacyKey`).
    func perform(_ key: FlayerLegacyKey) {
        switch key {
        case .settings: session.onShowSettings?(nil)
        }
    }

    /// A click or right-click in the window: it can open a menu or a sheet that takes the arrow's key-up, so a running hold
    /// ends; a left click also hands the keys back to the player (see `noteFocusMove`).
    ///
    /// A click that opened a title's page leaves the double-click rule armed (`HomeNavigation.armedDoubleClick`). The page has replaced
    /// the poster by the time the second click arrives, so it is handled here: a left mouse-down with a click count of 2 or more plays
    /// the title and is consumed (the result is true), so that it cannot press a control of the page under the pointer. Any other
    /// mouse-down disarms. The result is whether the event is consumed.
    @discardableResult
    func handleMouseDown(_ event: NSEvent) -> Bool {
        holdSeek.cancel(.interrupted)
        noteFocusMove(event)
        let ui = session.ui
        // The first click of a double click closed the list: the second is not for the film that lay under it.
        if event.type == .leftMouseDown, ui.takesPressAfterClosingList(clickCount: event.clickCount) { return true }
        if session.hasDriveBrowserLoaded, session.driveBrowser.armedDoubleClick != nil {
            guard event.type == .leftMouseDown, ui.driveBrowserOnScreen(hasMedia: session.filmIsHere) else {
                session.disarmDriveDoubleClick()
                ui.disarmDoubleClick()
                return false
            }
            if let target = session.driveBrowser.takeDoubleClickPlay(clickCount: event.clickCount) {
                session.driveBrowser.playQueue(target.entry, queue: target.ordered, fromStart: false)
                return true
            }
            return false
        }
        guard event.type == .leftMouseDown, ui.overlay == .none, !session.filmIsHere else {
            ui.disarmDoubleClick()
            return false
        }
        // The cinema page: the poster click that opened the detail layer may be the first of a double-click that plays the title.
        if ui.cinemaOnScreen(hasMedia: false, cinemaEnabled: cinemaEnabled) {
            return session.cinemaPlayForSecondClick(clickCount: event.clickCount)
        }
        guard ui.navigation.armedDoubleClick != nil else { return false }
        guard let title = ui.navigation.playForSecondClick(clickCount: event.clickCount) else { return false }
        HomeTitleActions(session: session).perform(.play, on: title)
        widenOrigin(for: title)
        return true
    }

    /// The files of a title as its page lists them (read from the library). Replaceable so that a test needs no library.
    var titleFilesOverride: ((HomeTitle) async -> Set<URL>)?
    /// The running widening of the return origin (kept so that a test can wait for it).
    private(set) var originWidening: Task<Void, Never>?

    /// A page's own play button records every file of the title; the second click plays before the page has read them, so the origin
    /// starts with the files the wall knows and is widened here once the full list is read.
    private func widenOrigin(for title: HomeTitle) {
        originWidening?.cancel()
        originWidening = Task { [weak self] in
            guard let self else { return }
            let urls: Set<URL>
            if let override = self.titleFilesOverride { urls = await override(title) }
            else { urls = TitleDetailQueueBuilder.originURLs(for: await self.session.home.titleDetail.localDetailsWithDiscovery(for: title)) }
            guard !Task.isCancelled else { return }
            self.session.ui.updateNavigation { $0.widenOrigin(key: title.key, urls: urls) }
        }
    }

    /// A Tab that reaches AppKit moves keyboard focus; a click puts focus wherever it landed.
    func noteFocusMove(_ event: NSEvent) {
        switch event.type {
        case .keyDown: if event.keyCode == FlayerKeyRouting.tab { session.ui.keyboardFocus.setFocusMovedByKeyboard(true) }
        case .leftMouseDown: session.ui.keyboardFocus.setFocusMovedByKeyboard(false)
        default: break
        }
    }

    /// `fullKeyboardAccess` overrides the system setting (系统设置 › 键盘 › 键盘导航) for tests.
    func keyContext(in window: NSWindow, fullKeyboardAccess: Bool? = nil) -> FlayerKeyContext {
        let fullKeyboardAccess = fullKeyboardAccess ?? NSApp.isFullKeyboardAccessEnabled
        let responder = window.firstResponder
        // AppKit-backed SwiftUI controls (switches, pop-up menus) become first responder themselves,
        // which only happens with keyboard navigation on, by Tab or by a click; only Tab focus keeps
        // Space, Return and the arrows. SwiftUI buttons and sliders keep the hosting view and report
        // through the focus tracker.
        let appKitControl = fullKeyboardAccess && focusMovedByKeyboard && responder is NSControl && !isHost(responder)
        return FlayerKeyContext(overlayActive: session.ui.overlay != .none,
                                textEditing: FlayerInputOwnership.isEditing(in: window),
                                markedText: FlayerInputOwnership.hasMarkedText(in: window),
                                // A control the mouse focused (a click on a button or a slider) does not keep the keys:
                                // only focus the user moved with Tab does.
                                controlFocused: session.ui.keyboardFocus.holdsKeys || appKitControl,
                                fullKeyboardAccess: fullKeyboardAccess,
                                driveBrowserOnScreen: session.ui.driveBrowserOnScreen(hasMedia: session.filmIsHere),
                                cinemaOnScreen: session.ui.cinemaOnScreen(hasMedia: session.filmIsHere, cinemaEnabled: cinemaEnabled),
                                skipUndoPending: session.pendingPlayerUndoTitle != nil,
                                drawerOpen: session.ui.overlay == .none && !session.filmIsHere && session.ui.roomCover.isDrawerOpen,
                                settingsOnScreen: session.settingsOnScreen,
                                popoverOpen: Self.hasPopover(window))
    }

    /// A popover is a child window of AppKit's own class; the keys still arrive in the window it belongs to.
    static func hasPopover(_ window: NSWindow) -> Bool {
        window.childWindows?.contains { $0.isVisible && NSStringFromClass(type(of: $0)).contains("Popover") } ?? false
    }

    /// The cinema switch and the 影视 master switch it hangs under are both on.
    private var cinemaEnabled: Bool { FlayerMenuBuilder.preferences(of: session).allowsLocal(.cinema) }

    /// Escape on a focused control, or a click on the picture: the player keys apply again.
    func resignControlFocus() {
        session.ui.keyboardFocus.clear()
        session.ui.keyboardFocus.setFocusMovedByKeyboard(false)
        guard let window else { return }
        window.makeFirstResponder(nil)
        if let keysView { window.makeFirstResponder(keysView) }
        session.ui.scheduleHide()
    }

    /// The user's own binding of this chord, when its command can run now (the same test on every route).
    private func hasEnabledCustomBinding(for event: NSEvent) -> Bool {
        guard let binding = session.customBinding?(event) else { return false }
        return session.controller.state(of: binding).isEnabled
    }

    /// Esc in the search field of an open list: the first one empties the field, the next closes the list. While an input method still
    /// composes, the key is its own.
    private func closesListFromField(_ event: NSEvent, _ context: FlayerKeyContext) -> Bool {
        guard event.keyCode == FlayerKeyRouting.escape, FlayerKeyRouting.chordModifiers(event.modifierFlags).isEmpty,
              context.textEditing, !context.markedText, session.listShown else { return false }
        if let editor = window?.firstResponder as? NSTextView, !editor.string.isEmpty {
            editor.insertText("", replacementRange: NSRange(location: 0, length: (editor.string as NSString).length))
        } else {
            session.ui.inspectorVisible = false
            resignControlFocus()
        }
        return true
    }

    func handleKey(_ event: NSEvent) -> Bool {
        let modifiers = FlayerKeyRouting.chordModifiers(event.modifierFlags)
        let ui = session.ui
        if ui.overlay != .none {
            if event.keyCode == 53 { ui.overlay = .none; return true }
            return false
        }
        // An open list goes first, before full screen or the film.
        if event.keyCode == 53, modifiers.isEmpty, session.listShown { ui.inspectorVisible = false; return true }
        if hasEnabledCustomBinding(for: event), let binding = session.customBinding?(event) {
            ui.noteActivity()
            // A held Space repeats; a repeat that reached the toggle through a binding would undo the press.
            if event.isARepeat, session.isPlayPauseToggle(binding) { return true }
            session.perform(binding)
            return true
        }
        // The classic key table carried these out whatever the switch for the built-in keys said.
        if let legacy = FlayerLegacyKey(keyCode: event.keyCode, modifiers: modifiers) { perform(legacy); return true }
        if modifiers.isEmpty, FlayerLegacyKey.silentBareKeys.contains(event.keyCode) { return true }
        if ui.options.ignoreDefaultShortcuts {
            if FlayerLegacyKey.keepsFullscreenWithBuiltInKeysOff(keyCode: event.keyCode, modifiers: modifiers) {
                perform(.fullscreen(stretch: false))
                return true
            }
            // Never silent: the first Space, arrow, F or M of an opened file says why nothing happened.
            if !event.isARepeat, modifiers.isEmpty || modifiers == .shift { session.noteBuiltInKeyIgnored(keyCode: event.keyCode) }
            // The classic table swallowed these silently; consumed here they cannot beep either.
            return modifiers.isEmpty && FlayerLegacyKey.swallowedWithBuiltInKeysOff.contains(event.keyCode)
        }
        guard Self.isPlayerKey(modifiers) else { return false }
        let shift = modifiers.contains(.shift)
        let prefs = FlayerPreferencesStore.shared.value
        ui.noteActivity()
        guard let key = FlayerBuiltInKey(keyCode: event.keyCode) else { return false }
        switch key {
        case .playPause:
            // A held Space repeats; each repeat would toggle again and undo the press.
            if event.isARepeat { return true }
            session.togglePlay()
        case .seekBack: session.seekRelative(-(shift ? prefs.seekStepLong : prefs.seekStepShort))
        case .seekForward: session.seekRelative(shift ? prefs.seekStepLong : prefs.seekStepShort)
        case .volumeUp: session.changeVolume(by: prefs.volumeStep)
        case .volumeDown: session.changeVolume(by: -prefs.volumeStep)
        case .fullscreen: perform(.fullscreen(stretch: false))
        case .escape:
            if ui.isFullscreen { perform(.fullscreen(stretch: false)) }
            else if ui.isMiniMode { perform(.toggleMini) }
            else if session.canLeavePlayback { session.leavePlayback() }
            else { return false }
        case .mute: session.toggleMute()
        case .slower: session.stepRate(-0.1)
        case .faster: session.stepRate(0.1)
        case .normalSpeed: session.setRate(1)
        case .abLoop: session.toggleABLoop()
        case .bookmark: session.controller.addBookmark(title: nil); ui.showOSD(FL("已添加书签"), symbol: "bookmark")
        case .frameForward: session.controller.seek(.frames(1))
        case .frameBack: session.controller.seek(.frames(-1))
        case .inspector: if session.inspectorCanShow { ui.toggleInspector() }
        case .playlist: if session.inspectorCanShow { ui.toggleInspector(.playlist) }
        case .snapshot: session.snapshot()
        case .subtitleBrowser: ui.overlay = .subtitleBrowser
        }
        return true
    }

    // MARK: - NSWindowDelegate

    func windowWillEnterFullScreen(_ notification: Notification) {
        camera?.finish()
        // In full screen an empty toolbar would come down with the menu bar, and a locked shape would keep the window from filling it.
        window?.toolbar?.isVisible = false
        window?.contentResizeIncrements = NSSize(width: 1, height: 1)
    }

    func windowDidFailToEnterFullScreen(_ window: NSWindow) {
        window.toolbar?.isVisible = true
        applyAspectLock()
    }

    func windowDidEnterFullScreen(_ notification: Notification) {
        session.ui.isFullscreen = true
        let clear = session.ui.options.fullscreenKeepsVideoClear ? 0.14 : 0
        if let video = session.controller.commandRuntime?.videoService { Task { await video.setFullscreen(true, clearBottom: clear) } }
    }

    func windowDidExitFullScreen(_ notification: Notification) {
        session.ui.isFullscreen = false
        window?.toolbar?.isVisible = true
        // What happened in full screen comes to the window now: another film's shape, or the size in the room.
        camera?.windowFormChanged()
        applyAspectLock()
        // The system leaving full screen ends the cinema's full-screen browsing (after the rest of this method, whatever returns early).
        defer { session.exitCinemaFullBrowse() }
        guard let services = session.controller.commandRuntime?.mpvServices, services.isAvailable else { return }
        if stretchedFullscreen {
            stretchedFullscreen = false
            let keep = session.controller.commandRuntime?.videoService?.preferences.keepAspect ?? true
            Task { try? await services.set("keepaspect", flag: keep) }
        }
        if let video = session.controller.commandRuntime?.videoService { Task { await video.setFullscreen(false, clearBottom: 0) } }
    }

    func windowDidResignKey(_ notification: Notification) {
        holdSeek.cancel(.focusLost)
    }

    func windowDidChangeOcclusionState(_ notification: Notification) {
        if window?.occlusionState.contains(.visible) == true { camera?.wake(); preparation.consider() } else { camera?.finish(); preparation.putOff() }
    }

    /// Open and save panels and system alerts attached to the window are the system's: they follow its appearance, not the room's.
    func windowWillBeginSheet(_ notification: Notification) {
        Task { @MainActor [weak self] in
            for sheet in self?.window?.sheets ?? [] where sheet.appearance == nil { sheet.appearanceSource = NSApp }
        }
    }

    func windowWillClose(_ notification: Notification) {
        holdSeek.cancel(.focusLost)
        preparation.putOff()
        camera?.finish()
        session.controller.stop()
    }
}
