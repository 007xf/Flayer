import AppKit
import Observation

enum FlayerInspectorTab: String, CaseIterable, Identifiable {
    case playlist, chapters, subtitles, audio, video, live, info
    var id: String { rawValue }

    var title: String {
        switch self {
        case .playlist: return FL("播放列表")
        case .chapters: return FL("章节与书签")
        case .subtitles: return FL("字幕")
        case .audio: return FL("音频")
        case .video: return FL("画面")
        case .live: return FL("直播")
        case .info: return FL("信息")
        }
    }

    var symbol: String {
        switch self {
        case .playlist: return "list.bullet"
        case .chapters: return "bookmark"
        case .subtitles: return "captions.bubble"
        case .audio: return "waveform"
        case .video: return "slider.horizontal.3"
        case .live: return "dot.radiowaves.left.and.right"
        case .info: return "info.circle"
        }
    }
}

enum FlayerOverlay: Equatable {
    case none
    case palette
    case openURL
    case live
    case translate
    case quickSearch(FlayerQuickSearchScope)
    case subtitleBrowser
    case sceneBrowser(FlayerSceneSource)
    case favorites
    case properties(URL)
    case nasBrowser
}

struct FlayerOSDItem: Equatable, Identifiable {
    var id = UUID()
    var symbol: String?
    var text: String
    /// 0...1 level bar for volume/brightness style HUDs.
    var level: Double?
    /// 0...1 variable value of a speaker symbol (the lit waves); nil for any other symbol.
    var symbolValue: Double?
}

/// The persistent pill shown while a held arrow plays at 2x or rewinds. It stays until the key is released
/// (unlike `FlayerOSDItem`, which clears itself).
struct FlayerHoldIndicator: Equatable {
    var direction: FlayerHoldDirection
    var rate: Double

    var symbol: String { direction == .forward ? "forward.fill" : "backward.fill" }
    var text: String { FlayerFormat.rate(rate) }
    var accessibilityLabel: String {
        direction == .forward ? FL("正在以 \(FlayerFormat.rate(rate)) 快进") : FL("正在以 \(FlayerFormat.rate(rate)) 倒放")
    }
}

/// Frontend-only state. Playback state lives in FlayerPlayerModel (backend-owned).
@MainActor
@Observable
final class FlayerUIState {
    var chromeVisible = true
    var inspectorVisible = false
    var inspectorTab: FlayerInspectorTab = .playlist
    var overlay: FlayerOverlay = .none { didSet { if overlay != .none { disarmDoubleClick() } } }
    /// Pending or running Apple translation. The session it needs is bound to a view, so the host lives in the overlay
    /// host, which outlasts the translate sheet.
    var appleTranslation: AppleTranslationRequest?
    var appleTranslationMessage: String?
    var osd: FlayerOSDItem?
    /// A held arrow is playing at 2x or rewinding; nil otherwise. Set by `FlayerSession.beginHoldPlayback`.
    var holdIndicator: FlayerHoldIndicator?
    /// A newer Flayer release found by the weekly check, shown once on the home screen until it is answered.
    var updateNotice: FlayerUpdateNotice?
    var isFullscreen = false
    var pointerInsideChrome = false
    var showRemainingTime = false
    var danmakuEnabled = true
    var danmakuOpacity: Double = 0.85
    var danmakuSpeed: Double = 1
    var danmakuArea: Double = 0.5
    var danmakuFontScale: Double = 1
    var danmakuDensity: Double = 1
    var danmakuFilter = FlayerDanmakuFilter("")
    /// Bumped when the comments on screen no longer match the picture (a seek, stop): the view clears them.
    var danmakuEpoch = 0
    var lastError: FlayerError?
    /// The error whose 重试 is running: its card stays, the button reads 正在重试… and is disabled (FlayerSession.retryFromErrorCard).
    var retryingError: FlayerError?
    /// Which page the home column shows (home, 最近播放 or a title's page) and where playback that a title page started came from.
    /// Kept here, not in the home view, because the home view is torn down while media plays.
    var navigation = HomeNavigation()
    /// The drive browser is on screen: its page is the home column's page (nothing plays) or its panel is the open overlay.
    func driveBrowserOnScreen(hasMedia: Bool) -> Bool {
        overlay == .nasBrowser || (overlay == .none && !hasMedia && navigation.route == .drives)
    }
    /// Extra double-click disarm hook (wired by `FlayerSession` for the drive browser without lazily creating it).
    @ObservationIgnored var onDisarmDoubleClick: (() -> Void)?
    /// Forgets a pending poster or drive double-click; the navigation state is only written when one is pending.
    func disarmDoubleClick() {
        if navigation.armedDoubleClick != nil { navigation.disarmDoubleClick() }
        onDisarmDoubleClick?()
    }
    /// Each home page's scroll offset when it was left for a title page, so that going back puts it where it was.
    @ObservationIgnored var homeScrollOffsets: [HomePage: CGFloat] = [:]
    /// Text prefilled into the live / URL sheet (clipboard, drag).
    var pendingURLText = ""
    /// Persisted frontend options (stacking, OSD, playlist style, seek bar...).
    var options: FlayerUIOptions { didSet { if options != oldValue { options.save() } } }
    /// Playlist rows selected in the inspector (feeds the command runtime selection).
    var playlistSelection: Set<UUID> = []
    /// User-entered on-screen text (手动输入字幕); nil hides it.
    var manualSubtitle: String?
    /// Time-coded danmaku for the current on-demand media (弹弹play).
    var vodDanmaku: FlayerVODDanmaku?
    /// Snapshots only: the AI results of the subtitle tracks, in place of what the coordinator's cache would say.
    @ObservationIgnored var snapshotAIResults: [FlayerTrackID: AISubtitleTrackResult]?
    /// Snapshots only: the notice a failed delete leaves at the top of the subtitle list.
    @ObservationIgnored var snapshotSubtitleNotice: String?
    var isMiniMode = false
    var isDesktopMode = false
    /// The AirPlay route popover is open: the chrome must not auto-hide under it.
    var routePickerOpen = false
    /// Narrow windows keep the AirPlay button in the more menu until 更多 › AirPlay… asks for it.
    var routePickerRevealed = false

    /// Local editable copies; committed to the controller on change.
    var video = FlayerVideoAdjustments()
    var audio = FlayerAudioSettings()

    /// Controls holding keyboard focus (键盘导航); the chrome stays up while one does.
    @ObservationIgnored let keyboardFocus = FlayerKeyboardFocus()
    @ObservationIgnored private var hideTask: Task<Void, Never>?
    @ObservationIgnored private var osdTask: Task<Void, Never>?
    @ObservationIgnored var isPlaying: () -> Bool = { false }

    init(options: FlayerUIOptions = .load()) { self.options = options }

    func noteActivity() {
        if !chromeVisible { chromeVisible = true }
        scheduleHide()
    }

    func scheduleHide() {
        hideTask?.cancel()
        hideTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(FlayerMotion.chromeIdleDelay))
            guard !Task.isCancelled, let self else { return }
            guard Self.shouldAutoHide(autoHide: self.options.chromeAutoHide, playing: self.isPlaying(), pointerInside: self.pointerInsideChrome,
                                      overlay: self.overlay, keyboardFocused: self.keyboardFocus.holdsKeys),
                  !self.routePickerOpen else { return }
            self.chromeVisible = false
            if self.options.hideCursorWhilePlaying { NSCursor.setHiddenUntilMouseMoves(true) }
        }
    }

    /// Playback began running (a source finished opening): the idle delay may have passed already, so the hide is scheduled again.
    nonisolated static func shouldRescheduleHide(wasRunning: Bool, isRunning: Bool) -> Bool { isRunning && !wasRunning }

    nonisolated static func shouldAutoHide(autoHide: Bool, playing: Bool, pointerInside: Bool, overlay: FlayerOverlay, keyboardFocused: Bool) -> Bool {
        autoHide && playing && !pointerInside && overlay == .none && !keyboardFocused
    }

    func showOSD(_ text: String, symbol: String? = nil, level: Double? = nil, symbolValue: Double? = nil) {
        guard options.osdMessages else { return }
        var item = FlayerOSDItem(symbol: symbol, text: FlayerL10n.display(text), level: level, symbolValue: symbolValue)
        // Repeated steps of one HUD (volume, seek, speed…) refresh in place instead of re-animating.
        if let current = osd, let symbol, current.symbol == symbol { item.id = current.id }
        osd = item
        osdTask?.cancel()
        osdTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(FlayerMotion.osdDuration))
            guard !Task.isCancelled else { return }
            self?.osd = nil
        }
    }

    /// Takes the weekly check's pending notice from the checker (which then never offers that release again) and keeps it for the home
    /// screen. Does nothing while a notice is already showing, and gets nothing in a UI test or a snapshot. True when one was taken.
    @discardableResult
    func adoptUpdateNotice(from checker: FlayerUpdateChecker? = nil) -> Bool {
        guard updateNotice == nil, let release = (checker ?? .shared).takeAutomaticNotice() else { return false }
        updateNotice = FlayerUpdateNotice(release: release)
        return true
    }

    func toggleInspector(_ tab: FlayerInspectorTab? = nil) {
        if let tab, inspectorVisible, inspectorTab != tab {
            inspectorTab = tab
            return
        }
        if let tab { inspectorTab = tab }
        inspectorVisible.toggle()
    }
}

/// What the translate sheet asks the long-lived Apple translation host to run.
struct AppleTranslationRequest: Equatable {
    let id = UUID()
    let source: String
    let target: String
    let trackRaw: String?
    let fileURL: URL?
    let mode: FlayerTranslationMode
}
