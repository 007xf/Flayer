import AppKit
import SwiftUI
import Observation
import WebKit

final class FlayerWindow: NSWindow {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { true }
}

/// Hosting view for the chrome. Adds the native classic right-click menu and
/// trackpad/mouse-wheel gestures over the video area.
final class FlayerChromeHostingView: NSHostingView<AnyView> {
    var contextMenuProvider: (() -> NSMenu)?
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
    private var observation: Task<Void, Never>?
    private var lastLiveRoom: String?
    private var lastDanmakuEpoch = 0
    /// Frame autosave name in use; audio-only media gets its own when 单独保存音频/视频界面位置 is on.
    private(set) var frameProfile = FlayerWindowController.videoFrameName
    /// The main window follows the system appearance; its canvas is black while media is loaded and the window
    /// background on the home screen (`FlayerCanvasView`). Also applied to the offscreen snapshot stage.
    static func configureCanvas(of window: NSWindow, showsMedia: Bool) {
        window.backgroundColor = FlayerCanvasView.canvasColor(showsMedia: showsMedia)
    }

    /// The window background and the AppKit appearance the player window has for the given state: the rule the
    /// window applies at creation, also applied to the offscreen snapshot stage.
    static func configureWindow(_ window: NSWindow, showsMedia: Bool) {
        configureCanvas(of: window, showsMedia: showsMedia)
        if let appearance = windowAppearance(showsMedia: showsMedia) { window.appearance = appearance }
    }

    /// The AppKit appearance of the player window. While media is loaded the window is dark so that what AppKit draws
    /// for it (pop-up menus opened from the transport, alerts and open panels that sheet onto it) matches the dark
    /// on-video chrome; the SwiftUI colour-scheme lock alone does not reach those. Without media it follows the system.
    static func windowAppearance(showsMedia: Bool) -> NSAppearance? {
        showsMedia ? NSAppearance(named: .darkAqua) : nil
    }
    private weak var canvasView: FlayerCanvasView?
    static let videoFrameName = "FlayerMainWindow"
    static let audioFrameName = "FlayerMainWindowAudio"
    private var lastSubtitleLift: Double?
    private var horizontalScroll: CGFloat = 0
    private var magnifyBase: Double?
    private var stretchedFullscreen = false
    private var frameBeforeMini: NSRect?
    private var desktopRestore: (frame: NSRect, level: NSWindow.Level, behavior: NSWindow.CollectionBehavior)?
    private var frameBeforeMaximizePlus: NSRect?

    init(session: FlayerSession) {
        self.session = session
        self.menus = FlayerMenuBuilder(session: session)
        self.holdSeek = FlayerHoldSeekDriver(session: session)
        session.customBinding = { FlayerKeyBindings.shared.command(for: $0) }
        let window = FlayerWindow(
            contentRect: NSRect(x: 0, y: 0, width: 1180, height: 720),
            styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
            backing: .buffered, defer: false)
        window.title = "Flayer"
        // Closing only hides the player; the Dock icon, 窗口 › 播放器窗口 and external opens bring it back.
        window.isReleasedWhenClosed = false
        window.titlebarAppearsTransparent = true
        window.titleVisibility = .hidden
        window.isMovableByWindowBackground = true
        Self.configureCanvas(of: window, showsMedia: session.hasMedia)
        window.appearance = Self.windowAppearance(showsMedia: session.hasMedia)
        window.minSize = FlayerMetrics.minimumWindow
        window.collectionBehavior = [.fullScreenPrimary]
        window.setFrameAutosaveName("FlayerMainWindow")
        if window.frame.origin == .zero { window.center() }
        super.init(window: window)
        window.delegate = self
        session.window = window
        session.onToggleFullscreen = { [weak self] in self?.perform(.fullscreen(stretch: false)) }
        session.onWindowCommand = { [weak self] in self?.perform($0) }
        session.controller.douyinDanmakuPresentationHost = douyinHost
        buildContent()
        installKeyMonitor()
        appResignObserver = NotificationCenter.default.addObserver(forName: NSApplication.didResignActiveNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.holdSeek.cancel(.focusLost) }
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
        if let menuTrackingObserver { NotificationCenter.default.removeObserver(menuTrackingObserver) }
        if let historyMonitor { NSEvent.removeMonitor(historyMonitor) }
    }

    private func buildContent() {
        guard let window else { return }
        let root = FlayerCanvasView(frame: .zero)
        root.showsMedia = session.hasMedia
        canvasView = root
        window.contentView = root
        douyinHost.container = root

        let video = session.controller.videoView
        let chrome = FlayerChromeHostingView(rootView: AnyView(PlayerChromeView(session: session)
            .environment(\.flayerKeyboardFocus, session.ui.keyboardFocus)
            .flayerTextScaleRoot()
            .flayerHostedRoot(focus: session.ui.keyboardFocus)))
        chromeView = chrome
        chrome.contextMenuProvider = { [weak self] in self?.menus.contextMenu() ?? NSMenu() }
        chrome.scrollHandler = { [weak self] event in self?.handleScroll(event, in: chrome) ?? false }
        chrome.magnifyHandler = { [weak self] magnification, state in self?.handleMagnify(magnification, state: state) }
        if #available(macOS 13.3, *) { chrome.sizingOptions = [] }
        for view in [video, danmakuView, chrome] as [NSView] {
            view.translatesAutoresizingMaskIntoConstraints = false
            root.addSubview(view)
            NSLayoutConstraint.activate([
                view.leadingAnchor.constraint(equalTo: root.leadingAnchor),
                view.trailingAnchor.constraint(equalTo: root.trailingAnchor),
                view.topAnchor.constraint(equalTo: root.topAnchor),
                view.bottomAnchor.constraint(equalTo: root.bottomAnchor),
            ])
        }
        window.initialFirstResponder = chrome
    }

    // MARK: - State observation (traffic lights, danmaku, stacking)

    private func observeState() {
        observation = Task { [weak self] in
            while !Task.isCancelled {
                guard let self else { return }
                await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                    withObservationTracking {
                        self.applyState()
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
        let visible = (ui.chromeVisible || model.media == nil) && !ui.isDesktopMode
        // Playback started running (a slow open finished): the idle delay may have passed while the source was opening.
        let running = session.isPlaybackRunning
        if FlayerUIState.shouldRescheduleHide(wasRunning: lastPlaybackRunning, isRunning: running) { ui.scheduleHide() }
        lastPlaybackRunning = running
        canvasView?.showsMedia = session.hasMedia
        let appearance = Self.windowAppearance(showsMedia: session.hasMedia)
        if window?.appearance?.name != appearance?.name { window?.appearance = appearance }
        FlayerMotion.animate(FlayerMotion.chrome) {
            for button in [NSWindow.ButtonType.closeButton, .miniaturizeButton, .zoomButton] {
                window?.standardWindowButton(button)?.superview?.animator().alphaValue = visible ? 1 : 0
            }
        }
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
        applyFrameProfile()
        applyKeyOwnership()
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

    /// Whether something other than the player holds the keys: the first responder is not the chrome view, or the focus tracker reports a
    /// control, or focus was moved by the keyboard (even if the control that had it is already gone). One test for playback start and
    /// for an overlay closing.
    private func playerKeysNeedReturning() -> Bool {
        guard window != nil else { return false }
        return window?.firstResponder !== chromeView || session.ui.keyboardFocus.isActive || focusMovedByKeyboard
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
        let wanted: String
        if ui.options.separateWindowFramesForAudio, let media = session.model.media {
            wanted = media.isAudioOnly ? Self.audioFrameName : Self.videoFrameName
        } else if !ui.options.separateWindowFramesForAudio {
            wanted = Self.videoFrameName
        } else { return }   // no media: keep whichever profile was last in use
        guard wanted != frameProfile, let window, !ui.isMiniMode, !ui.isFullscreen, !ui.isDesktopMode,
              !window.styleMask.contains(.fullScreen) else { return }
        window.saveFrame(usingName: frameProfile)
        window.setFrameAutosaveName("")
        _ = window.setFrameUsingName(wanted)   // first use keeps the current frame
        window.setFrameAutosaveName(wanted)
        frameProfile = wanted
    }

    /// Moves mpv-rendered subtitles above the floating transport while it is visible.
    private func applySubtitleLift() {
        let ui = session.ui
        let visible = session.hasMedia && !ui.isMiniMode && (ui.chromeVisible || !session.isPlaybackRunning) && ui.overlay == .none
        let height = window?.contentView?.bounds.height ?? 0
        let atBottom = session.controller.commandRuntime?.videoService?.preferences.subtitlesAtBottom == true
        let lift = visible && height > 200 && !atBottom ? min(30, FlayerMetrics.transportClearance(windowWidth: window?.contentView?.bounds.width ?? 0) / height * 100) : 0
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
            if let restore = frameBeforeMaximizePlus {
                window.setFrame(restore, display: true, animate: true); frameBeforeMaximizePlus = nil
            } else if let screen = window.screen {
                frameBeforeMaximizePlus = window.frame
                window.setFrame(screen.frame, display: true, animate: true)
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

    private func videoSize() -> CGSize? {
        guard let w = session.model.media?.width, let h = session.model.media?.height, w > 0, h > 0 else { return nil }
        return CGSize(width: w, height: h)
    }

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
            window.minSize = FlayerMetrics.minimumWindow
            if let frame = frameBeforeMini { window.setFrame(frame, display: true, animate: true) }
            frameBeforeMini = nil
        } else {
            if window.styleMask.contains(.fullScreen) { window.toggleFullScreen(nil) }
            frameBeforeMini = window.frame
            ui.isMiniMode = true
            ui.inspectorVisible = false
            window.minSize = FlayerMetrics.minimumMiniWindow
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
        guard ui.overlay == .none, session.model.media != nil else { return false }
        let point = view.convert(event.locationInWindow, from: nil)
        let inspectorWidth = FlayerMetrics.inspectorWidth(scale: FlayerTextSize.effectiveScale(FlayerPreferencesStore.shared.value.interfaceTextSize))
        if ui.inspectorVisible, point.x > view.bounds.width - inspectorWidth - 32 { return false }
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
            guard let self, event.window === self.window, !self.session.hasMedia, self.session.ui.overlay == .none else { return event }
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
            if let self, event.window === self.window, self.handleMouseDown(event) { return nil }
            return event
        }
    }

    /// The window's key monitor: nil consumes the event.
    func handleMonitored(_ event: NSEvent, in window: NSWindow) -> NSEvent? {
        // Idempotent with the passive monitor of the hosted root: latches input-method composition for this very event, so that
        // a Return that confirms a candidate is not read again by the field's own submit action.
        FlayerInputOwnership.observe(event, keyWindow: NSApp?.keyWindow ?? window)
        if event.type == .keyUp { return holdSeek.keyUp(event) ? nil : event }
        session.ui.disarmDoubleClick()   // a key press ends the chance of a double-click that opened a title page
        // The field editor owns normal typing and a focused control owns Space, Return and
        // the arrows, but an overlay's Escape dismissal must also work while its search field has focus.
        let context = keyContext(in: window)
        // A title page goes back on Escape and ⌘[ even while one of its buttons has keyboard focus (the primary button has it on arrival).
        if FlayerKeyRouting.goesBackFromTitlePage(keyCode: event.keyCode, flags: event.modifierFlags, route: session.ui.navigation.route,
                                                  hasMedia: session.hasMedia, context: context) {
            session.ui.navigation.back()
            return nil
        }
        // The 影视 detail layer goes back the same way (it is a layer of the page, not a route of its own).
        if FlayerKeyRouting.goesBackFromVodDetail(keyCode: event.keyCode, flags: event.modifierFlags, route: session.ui.navigation.route,
                                                  detailOpen: session.hasVodLoaded && session.vod.selectedTitle != nil,
                                                  hasMedia: session.hasMedia, context: context) {
            session.vod.closeDetail()
            return nil
        }
        // The cinema's detail layer goes back the same way; Esc then ends the full-screen browsing (the layer closes first).
        if FlayerKeyRouting.goesBackFromCinemaDetail(keyCode: event.keyCode, flags: event.modifierFlags, route: session.ui.navigation.route,
                                                     detailOpen: session.isCinemaDetailOpen, hasMedia: session.hasMedia, context: context) {
            session.closeCinemaDetail()
            return nil
        }
        if FlayerKeyRouting.exitsCinemaFullBrowse(keyCode: event.keyCode, flags: event.modifierFlags, route: session.ui.navigation.route,
                                                  detailOpen: session.isCinemaDetailOpen, fullBrowse: session.isCinemaFullBrowse,
                                                  hasMedia: session.hasMedia, context: context) {
            session.exitCinemaFullBrowse()
            return nil
        }
        let route = FlayerKeyRouting.route(keyCode: event.keyCode, flags: event.modifierFlags, context)
        // ← and → tell a tap from a hold first; only the player's bare arrows enter it, a focused control or an overlay never.
        if holdSeek.keyDown(event, routedToPlayer: route == .player) { return nil }
        switch route {
        case .passThrough:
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
        if context.controlFocused, responder == nil || responder === chromeView { return String(describing: FlayerKeyboardFocus.self) }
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
        if session.hasDriveBrowserLoaded, session.driveBrowser.armedDoubleClick != nil {
            guard event.type == .leftMouseDown, ui.driveBrowserOnScreen(hasMedia: session.hasMedia) else {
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
        guard event.type == .leftMouseDown, ui.overlay == .none, !session.hasMedia else {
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
            self.session.ui.navigation.widenOrigin(key: title.key, urls: urls)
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
        let appKitControl = fullKeyboardAccess && focusMovedByKeyboard && responder is NSControl && responder !== chromeView
        return FlayerKeyContext(overlayActive: session.ui.overlay != .none,
                                textEditing: FlayerInputOwnership.isEditing(in: window),
                                markedText: FlayerInputOwnership.hasMarkedText(in: window),
                                // A control the mouse focused (a click on a button or a slider) does not keep the keys:
                                // only focus the user moved with Tab does.
                                controlFocused: session.ui.keyboardFocus.holdsKeys || appKitControl,
                                fullKeyboardAccess: fullKeyboardAccess,
                                driveBrowserOnScreen: session.ui.driveBrowserOnScreen(hasMedia: session.hasMedia),
                                cinemaOnScreen: session.ui.cinemaOnScreen(hasMedia: session.hasMedia, cinemaEnabled: cinemaEnabled),
                                skipUndoPending: session.pendingPlayerUndoTitle != nil)
    }

    /// The cinema switch and the 影视 master switch it hangs under are both on.
    private var cinemaEnabled: Bool { FlayerMenuBuilder.preferences(of: session).allowsLocal(.cinema) }

    /// Escape on a focused control, or a click on the picture: the player keys apply again.
    func resignControlFocus() {
        session.ui.keyboardFocus.clear()
        session.ui.keyboardFocus.setFocusMovedByKeyboard(false)
        guard let window else { return }
        window.makeFirstResponder(nil)
        if let chromeView { window.makeFirstResponder(chromeView) }
        session.ui.scheduleHide()
    }

    /// The user's own binding of this chord, when its command can run now (the same test on every route).
    private func hasEnabledCustomBinding(for event: NSEvent) -> Bool {
        guard let binding = session.customBinding?(event) else { return false }
        return session.controller.state(of: binding).isEnabled
    }

    func handleKey(_ event: NSEvent) -> Bool {
        let modifiers = FlayerKeyRouting.chordModifiers(event.modifierFlags)
        let ui = session.ui
        if ui.overlay != .none {
            if event.keyCode == 53 { ui.overlay = .none; return true }
            return false
        }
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
        guard modifiers.isEmpty || modifiers == .shift else { return false }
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

    func windowDidEnterFullScreen(_ notification: Notification) {
        session.ui.isFullscreen = true
        let clear = session.ui.options.fullscreenKeepsVideoClear ? 0.14 : 0
        if let video = session.controller.commandRuntime?.videoService { Task { await video.setFullscreen(true, clearBottom: clear) } }
    }

    func windowDidExitFullScreen(_ notification: Notification) {
        session.ui.isFullscreen = false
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

    func windowWillClose(_ notification: Notification) {
        holdSeek.cancel(.focusLost)
        session.controller.stop()
    }
}
