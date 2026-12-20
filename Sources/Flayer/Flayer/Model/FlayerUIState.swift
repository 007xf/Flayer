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
    case mediaSearch
    case openURL
    case live
    case translate
    case quickSearch(FlayerQuickSearchScope)
    case subtitleBrowser
    case sceneBrowser(FlayerSceneSource)
    case favorites
    case properties(URL)
    case nasBrowser
    /// The lines and episodes of the 影视 item that plays, in a panel over the video (the player's 在详情页里选…).
    case vodDetail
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

/// What the interface layer itself noted while a 影视 item plays. The backend objects are not observable, so the views read this.
struct FlayerVodPlaybackUIState: Equatable {
    var itemIdentity: UInt64?
    var titleKey: String?
    /// 0 = a film.
    var episodeNumber = 0
    /// nil = not loaded, not a 影视 item, or the skip switch is off.
    var markers: VodSkipPoints?
    /// `markers(for:)` threw.
    var markersUnreadable = false
    /// Whether the history is written: `vodPlayback.profiles.isPersistent` (B3). The default holds until the player task reads it.
    var isPersistent = true
    /// Where a mid-roll segment starts, in source seconds, while its end is awaited.
    var midrollDraftStart: Double?
    /// What the ad rules did to this episode.
    var adStatus: VodAdStatus?
    var profileError: VodPlayerError?
    /// The episode the end card offers next.
    var nextEpisodeNumber: Int?
    /// Opening the line panel unfolds the reasons for the choice.
    var linePanelShowsReasons = false
    var didAnnounceRate = false
    /// The line promotion (`VodPlaybackBackend.currentLinePromotion`, R5) already announced for this item: the backend's signal can be read
    /// many times in one playback and the notice is shown once. It belongs to the per-item facts that a new item clears.
    var announcedPromotion: VodLinePromotion?
    /// Something the backend cannot observe (the Anime4K choice, the series' speed) may have changed.
    var revision = 0
}

enum VodAdStatus: Equatable { case skipped(Int), notApplied(VodHLSDisposition) }

/// The one actionable notice over the video (a button next to the text), such as 撤销 after a skip.
struct FlayerActionNoticeItem: Equatable, Identifiable {
    enum Action: Equatable {
        /// `VodSkipUndo.id`.
        case undoSkip(UUID)
        /// Puts the markers back after a clear or a removal.
        case restoreMarkers(titleKey: String, VodSkipPoints)
        case openLinePanel
    }
    var id = UUID()
    var symbol: String
    var text: String
    var actionTitle: String
    var action: Action
    /// When the notice goes away.
    var deadline: Date
    /// Hovering the notice holds the timer. False for 撤销跳过: the backend's window does not stretch with the pointer.
    var pausesOnHover: Bool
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
    var navigation = HomeNavigation() {
        didSet {
            if oldValue.route.page == .vod, navigation.route.page != .vod { vodDepartureGeneration &+= 1 }
        }
    }
    @ObservationIgnored private(set) var vodDepartureGeneration: UInt64 = 0
    /// What the interface noted about the 影视 item that plays.
    var vodPlayback = FlayerVodPlaybackUIState()
    /// The one actionable notice over the video; at most one at a time (a new one replaces the old).
    var actionNotice: FlayerActionNoticeItem?
    @ObservationIgnored private var actionNoticeTask: Task<Void, Never>?
    /// What is left of the notice's time while the pointer holds it.
    @ObservationIgnored private var actionNoticeHeldRemaining: TimeInterval?
    /// The mode of the 影视 page (搜索, 分类, 追更, 关注); a mode whose switch is off falls back to 搜索 where it is read.
    var vodPageMode: VodPageMode = .search {
        didSet { if oldValue != vodPageMode { vodDepartureGeneration &+= 1 } }
    }
    /// The choices of the 分类 mode, kept across leaving the page.
    var vodBrowseSelection = VodBrowseSelection()
    /// A one-time request for the inspector's chapter page to scroll to a section; the page takes it.
    var inspectorScrollTarget: FlayerInspectorAnchor?
    /// Bumped by ⌘F while the 影视 page is on screen: the page puts the focus in its search field (`FlayerSession.presentQuickSearch`).
    var vodSearchFocus = 0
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

    /// `ignoringSetting`: the message is shown even with 显示操作提示（OSD） off. Only for a notice the user must not miss
    /// (a state that silently disables keys), never for the feedback of an ordinary action.
    func showOSD(_ text: String, symbol: String? = nil, level: Double? = nil, symbolValue: Double? = nil, ignoringSetting: Bool = false) {
        guard options.osdMessages || ignoringSetting else { return }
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

    // MARK: Action notice

    /// Shows `item` in place of the one on screen (a notice is never queued) and starts its timer. Shown whatever 显示操作提示 says.
    func showActionNotice(_ item: FlayerActionNoticeItem, now: Date = Date()) {
        actionNoticeHeldRemaining = nil
        actionNotice = item
        startActionNoticeTimer(for: item, now: now)
    }

    func dismissActionNotice() {
        actionNoticeTask?.cancel()
        actionNoticeTask = nil
        actionNoticeHeldRemaining = nil
        actionNotice = nil
    }

    /// The pointer entered (`held`) or left the notice. Entering stops the timer of a notice that `pausesOnHover`; leaving starts it
    /// again with what was left, but at least `FlayerMotion.actionNoticeResume` seconds.
    func holdActionNotice(_ held: Bool, now: Date = Date()) {
        guard var item = actionNotice, item.pausesOnHover else { return }
        if held {
            guard actionNoticeHeldRemaining == nil else { return }
            actionNoticeHeldRemaining = max(item.deadline.timeIntervalSince(now), 0)
            actionNoticeTask?.cancel()
            actionNoticeTask = nil
        } else if let remaining = actionNoticeHeldRemaining {
            actionNoticeHeldRemaining = nil
            item.deadline = now.addingTimeInterval(max(remaining, FlayerMotion.actionNoticeResume))
            actionNotice = item
            startActionNoticeTimer(for: item, now: now)
        }
    }

    /// Removes the notice when its time has come at `now` and nothing holds it. The timer calls this when it wakes; it is also the one
    /// place the expiry is decided, so it can be exercised without waiting.
    @discardableResult
    func expireActionNotice(at now: Date = Date(), id: UUID? = nil) -> Bool {
        guard let item = actionNotice, id == nil || item.id == id, actionNoticeHeldRemaining == nil, item.deadline <= now else { return false }
        dismissActionNotice()
        return true
    }

    private func startActionNoticeTimer(for item: FlayerActionNoticeItem, now: Date) {
        actionNoticeTask?.cancel()
        let delay = max(item.deadline.timeIntervalSince(now), 0)
        actionNoticeTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(delay))
            guard !Task.isCancelled else { return }
            self?.expireActionNotice(id: item.id)
        }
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


/// The places of the inspector that another window can ask to scroll to.
enum FlayerInspectorAnchor: Hashable {
    /// 本剧跳过点 on the chapters page.
    case vodSkipPoints
}

extension FlayerMotion {
    /// How long an actionable notice stays, and how long a 线路改用 notice does; what is left of a held notice is at least `actionNoticeResume`.
    static let actionNoticeDuration: TimeInterval = 5
    static let actionNoticeUpgradeDuration: TimeInterval = 6
    static let actionNoticeResume: TimeInterval = 2
}
