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

/// The four words at the player's lower right: a way of showing the tabs, which stay what every command, menu and key goes by.
enum PlayerWord: String, CaseIterable, Identifiable {
    case chapters, subtitles, sound, picture
    var id: String { rawValue }

    /// The tabs behind the word, the one it opens with first. A live room has its own first.
    func tabs(isLive: Bool) -> [FlayerInspectorTab] {
        switch self {
        case .chapters: return isLive ? [.live, .chapters, .playlist] : [.chapters, .playlist]
        case .subtitles: return [.subtitles]
        case .sound: return [.audio]
        case .picture: return [.video, .info]
        }
    }

    func title(isLive: Bool) -> String {
        switch self {
        case .chapters: return isLive ? FL("直播") : FL("章节")
        case .subtitles: return FL("字幕")
        case .sound: return FL("声音", context: "player")
        case .picture: return FL("画面")
        }
    }

    init(tab: FlayerInspectorTab) {
        switch tab {
        case .playlist, .chapters, .live: self = .chapters
        case .subtitles: self = .subtitles
        case .audio: self = .sound
        case .video, .info: self = .picture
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
    /// The settings over the film that plays. While nothing plays they are a page (`HomeRoute.settings`).
    case settings
}

extension FlayerUIState {
    /// A list screen or a dialog of the window lies over the film: the controls, the window's buttons and an open list go with the light
    /// and come back when it closes. The one place that says which overlays do so; a menu that hangs on a control is none of them.
    var overlayHidesControls: Bool { overlay != .none || settingsUnderPalette }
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
    /// A word at the lower right is open. The controls do not hide while it is; when it closes they get their time again. It would open
    /// unseen under the settings: a command that shows it leaves them.
    var inspectorVisible = false { didSet { if inspectorVisible { leaveSettingsOverFilm() } else if oldValue { scheduleHide() } } }
    private func leaveSettingsOverFilm() {
        settingsUnderPalette = false
        if overlay == .settings { overlay = .none }
    }
    var inspectorTab: FlayerInspectorTab = .playlist
    /// A click beside the rows closed the list. The second press of a double click then lies over the film, which must not get it: the
    /// window takes it (`FlayerWindowController.handleMouseDown`), by the count the system gave the press and not by a clock.
    @ObservationIgnored private var listWasClickedAway = false
    func closeListByClick() {
        listWasClickedAway = true
        inspectorVisible = false
    }
    /// The next press of the left button. Whether it only continues the click that closed the list.
    func takesPressAfterClosingList(clickCount: Int) -> Bool {
        if clickCount < 2 || inspectorVisible { listWasClickedAway = false }
        return listWasClickedAway
    }
    /// The film is left for the room (not: one follows another). What was open over it is not to be open over the next one.
    func filmWasLeft() {
        if inspectorVisible { inspectorVisible = false }
        pointerInsideChrome = false
    }
    var overlay: FlayerOverlay = .none {
        didSet {
            keepSettingsUnderPalette(from: oldValue)
            // What lies under the pointer is covered or gone and is not told that the pointer has left it.
            if overlay != .none { disarmDoubleClick(); pointerInsideChrome = false } else if oldValue != .none { scheduleHide() }
        }
    }
    /// The command palette was opened over the settings that lie on the film: they stay built under it and are back when it closes.
    var settingsUnderPalette = false
    private func keepSettingsUnderPalette(from old: FlayerOverlay) {
        switch overlay {
        case .palette:
            if old == .settings { settingsUnderPalette = true }
        case .none where settingsUnderPalette:
            settingsUnderPalette = false
            overlay = .settings
        default:
            // Something else was opened from the palette: the settings are left for good.
            if settingsUnderPalette { settingsUnderPalette = false }
        }
    }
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
            if oldValue.pageBehindSettings == .vod, navigation.pageBehindSettings != .vod { vodDepartureGeneration &+= 1 }
            let page = navigation.routeBehindSettings
            if page != .home, oldValue.routeBehindSettings != page { homeDepartures &+= 1 }
        }
    }
    @ObservationIgnored private(set) var vodDepartureGeneration: UInt64 = 0
    /// Counts the pages other than the home page that were gone to: what was asked of the home page before is no longer wanted after one.
    @ObservationIgnored private(set) var homeDepartures: UInt64 = 0
    /// Changes the navigation state and writes it only when something came of it. A change made in place tells every reader, also when it
    /// left everything as it was, and the reader is the whole page. For what the player reports again and again while media runs.
    func updateNavigation(_ change: (inout HomeNavigation) -> Void) {
        var next = navigation
        change(&next)
        if next != navigation { navigation = next }
    }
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
    /// The settings are what the window shows: their page (nothing plays), or their layer over the film.
    func settingsOnScreen(hasMedia: Bool) -> Bool {
        overlay == .settings || (overlay == .none && !hasMedia && navigation.route == .settings)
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
    /// The film of 继续观看 the user put on the ground; nil: the one played last.
    var homeSelection: HomeSelection?
    /// Text prefilled into the live / URL sheet (clipboard, drag).
    var pendingURLText = ""
    /// What stands in the address field of the 直播 page. Not `pendingURLText`: 打开网址 over that page has a text of its own.
    var liveAddress = ""
    /// The 直播 page was asked for: its field takes the keyboard once, and clears this.
    var liveFieldWantsFocus = false
    /// The list of the 直播 page that was chosen last; it is still there after a room was watched.
    var liveSection = LiveSection.recent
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
    /// What the line under 正在载入… and 正在缓冲… said last, and how slow the waits of this film have been.
    @ObservationIgnored let bufferMemory = PlayerBufferMemory()
    /// Set for snapshots and tests only: what is said under 正在缓冲… and 正在载入…, which is otherwise asked of the playback.
    @ObservationIgnored var snapshotBufferWord: PlayerBufferWord?
    /// Snapshots only: the drive has been slow for long enough.
    @ObservationIgnored var snapshotSlowDrive = false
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
    /// The part of it that is in the row of the player's controls and on the line over it.
    @ObservationIgnored private(set) lazy var rowFocus: FlayerKeyboardFocus = {
        let row = FlayerKeyboardFocus()
        row.parent = keyboardFocus
        return row
    }()
    /// The ground of the main window. It outlives every page and playback itself.
    @ObservationIgnored let stage = RoomStage()
    /// Whether something lies over the page (the drawer, a list, a dialog), so that its text steps back.
    @ObservationIgnored let roomCover = RoomCover()
    /// How bright the pages and the player are while the camera is between them.
    @ObservationIgnored let roomLights = RoomLights()
    /// The camera is on its way into the film or back; nil while the window rests, and then only what is loaded decides what it shows.
    var roomMove: RoomMove? {
        didSet {
            if roomMove != .leaving { controlsStayOut = false }
            if roomMove != oldValue { roomChanged?() }
        }
    }
    /// The film was left while its controls were hidden. It is paused for the way back, and a paused film shows its controls: not now.
    /// Not observed: it is raised where they are hidden already, and nobody sees them when it falls.
    @ObservationIgnored var controlsStayOut = false
    /// The size the pages keep while the window changes its own, so that they are not laid out again for every frame.
    var roomFrozenSize: CGSize?
    /// The pages are in the tree. They are taken down a moment after the film has the window, as they always were while media plays, and
    /// put up again before the way back begins.
    var pagesMounted = true { didSet { if pagesMounted != oldValue { roomChanged?() } } }
    /// `roomMove` or `pagesMounted` has another value (`FlayerSession.settlePages`).
    @ObservationIgnored var roomChanged: (() -> Void)?
    /// Told of every evaluation of the pages. For tests; nothing in the app sets it.
    @ObservationIgnored var pagesObserver: ((String) -> Void)?
    /// The player's controls are in the tree before a film: transparent, without clicks, focus or VoiceOver. Set when the window has been
    /// idle for a moment, and cleared shortly after a film was closed, so that no search or notice of its panels reaches the next one.
    var playerMounted = false
    /// Raised where a film starts before the controls of the last one were taken down: they are made anew.
    var playerNumber = 0
    /// Something is dragged over the window, whichever of its two hosts noticed.
    var dropTargeted = false
    /// While the camera is on its way into a film nobody sees the controls yet, so they read nothing of it: they are laid out once, when
    /// it has arrived. Not observed, so that raising it evaluates nothing; `controlsRelease` tells them that it is over.
    @ObservationIgnored private(set) var controlsHeld = false
    private var controlsRelease = 0

    /// For a view of the player: true while it should draw itself without looking at the film. It is evaluated again on arrival.
    func controlsWait() -> Bool { _ = controlsRelease; return controlsHeld }
    func holdControls() { controlsHeld = true }
    func releaseControls() {
        guard controlsHeld else { return }
        controlsHeld = false
        controlsRelease &+= 1
    }

    /// Where the film was when the controls were last seen (`FlayerSession.playhead`).
    @ObservationIgnored var lastPlayhead = PlayerPlayhead()
    /// The same for a broadcast: whether it was behind its newest picture (`FlayerSession.liveIsBehindAsSeen`).
    @ObservationIgnored var lastLiveIsBehind = false

    /// The four words are the one word 选项 at present (a narrow window, or a language whose words do not fit): the list then carries them.
    var wordsFolded = false

    /// Whether the controls are on screen: the one decision for them, the window's buttons and the lifted subtitles.
    nonisolated static func controlsShown(visible: Bool, running: Bool, covered: Bool, listOpen: Bool) -> Bool {
        !covered && (visible || !running || listOpen)
    }

    @ObservationIgnored private var hideTask: Task<Void, Never>?
    @ObservationIgnored private var osdTask: Task<Void, Never>?
    @ObservationIgnored var isPlaying: () -> Bool = { false }
    /// Whether the left button of the mouse is down.
    @ObservationIgnored var isPressed: () -> Bool = { false }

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
            // The line or the volume is being dragged, and the pointer may have left the controls with it: not before it is let go.
            if self.isPressed() { return self.scheduleHide() }
            guard Self.shouldAutoHide(autoHide: self.options.chromeAutoHide, playing: self.isPlaying(), pointerInside: self.pointerInsideChrome,
                                      overlay: self.overlay, keyboardFocused: self.keyboardFocus.holdsKeys, listOpen: self.inspectorVisible && !self.isMiniMode),
                  !self.routePickerOpen else { return }
            self.chromeVisible = false
            if self.options.hideCursorWhilePlaying { FlayerPointer.hideUntilMoved() }
        }
    }

    /// Playback began running (a source finished opening): the idle delay may have passed already, so the hide is scheduled again.
    nonisolated static func shouldRescheduleHide(wasRunning: Bool, isRunning: Bool) -> Bool { isRunning && !wasRunning }

    nonisolated static func shouldAutoHide(autoHide: Bool, playing: Bool, pointerInside: Bool, overlay: FlayerOverlay, keyboardFocused: Bool, listOpen: Bool = false) -> Bool {
        autoHide && playing && !pointerInside && overlay == .none && !keyboardFocused && !listOpen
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
        let changesTab = tab != nil && inspectorTab != tab
        if let tab { inspectorTab = tab }
        // Under the settings an open inspector is not seen: the command means to show it.
        if overlay == .settings || settingsUnderPalette {
            inspectorVisible = true
        } else if !(inspectorVisible && changesTab) {
            inspectorVisible.toggle()
        }
    }

    /// A word was pressed: opens its list, changes to it, or closes the one that is open.
    func press(_ word: PlayerWord, isLive: Bool) {
        let tabs = word.tabs(isLive: isLive)
        if inspectorVisible, tabs.contains(inspectorTab) { inspectorVisible = false; return }
        inspectorTab = tabs[0]
        inspectorVisible = true
    }
}

extension FlayerSession {
    /// The controls are on screen (`FlayerUIState.controlsShown`).
    var controlsShown: Bool {
        !ui.controlsStayOut && FlayerUIState.controlsShown(visible: ui.chromeVisible, running: isPlaybackRunning, covered: ui.overlayHidesControls,
                                    listOpen: ui.inspectorVisible && !ui.isMiniMode)
    }
    /// The list of a word is on screen.
    var listShown: Bool { listIsOpen && !ui.overlayHidesControls }
    /// The list is open over the film, though something else may lie over both: it then waits unseen, with its search and its place.
    var listIsOpen: Bool { hasMedia && ui.inspectorVisible && !ui.isMiniMode }

    /// Where the film is, for the controls. While they are hidden they do not follow it: the player reports it some twenty times a second,
    /// and each time costs the main thread a few milliseconds for something nobody sees. The evaluation that shows them reads it anew.
    func playhead() -> PlayerPlayhead {
        guard controlsShown else { return ui.lastPlayhead }
        let now = PlayerPlayhead(position: model.position, buffered: ScrubberTimelineRanges.displayedBufferedRanges(
            buffered: model.bufferedRanges, cacheStatus: controller.remoteCacheStatus, itemIdentity: controller.item.identity, duration: model.duration))
        ui.lastPlayhead = now
        return now
    }

    /// Whether the broadcast is behind its newest picture, for the controls. It is reckoned from the position, so while they are hidden
    /// they do not follow it either.
    func liveIsBehindAsSeen() -> Bool {
        guard controlsShown else { return ui.lastLiveIsBehind }
        let now = liveIsBehind
        ui.lastLiveIsBehind = now
        return now
    }
}

/// What of the film changes all the time while it plays.
struct PlayerPlayhead: Equatable {
    var position: Double = 0
    var buffered: [ClosedRange<Double>] = []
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

/// Over a film that plays the pointer is hidden with the controls. AppKit shows it again when the mouse moves, but not when another program
/// moves the pointer (screen sharing, remote control, assistive tools), and while it is hidden SwiftUI gives no view a hover, in any window:
/// the controls would stay away and the pages would not answer. So the first movement the window hears of shows it.
@MainActor enum FlayerPointer {
    private(set) static var isHidden = false
    static var setHidden: (Bool) -> Void = { NSCursor.setHiddenUntilMouseMoves($0) }

    static func hideUntilMoved() { isHidden = true; setHidden(true) }

    static func moved() {
        guard isHidden else { return }
        isHidden = false
        setHidden(false)
    }
}
