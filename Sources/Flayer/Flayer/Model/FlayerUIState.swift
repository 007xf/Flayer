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
}

/// Frontend-only state. Playback state lives in FlayerPlayerModel (backend-owned).
@MainActor
@Observable
final class FlayerUIState {
    var chromeVisible = true
    var inspectorVisible = false
    var inspectorTab: FlayerInspectorTab = .playlist
    var overlay: FlayerOverlay = .none
    /// Pending or running Apple translation. The session it needs is bound to a view, so the host lives in the overlay
    /// host, which outlasts the translate sheet.
    var appleTranslation: AppleTranslationRequest?
    var appleTranslationMessage: String?
    var osd: FlayerOSDItem?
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
    /// Text prefilled into the live / URL sheet (clipboard, drag).
    var pendingURLText = ""
    /// Persisted frontend options (stacking, OSD, playlist style, seek bar...).
    var options = FlayerUIOptions.load() { didSet { if options != oldValue { options.save() } } }
    /// Playlist rows selected in the inspector (feeds the command runtime selection).
    var playlistSelection: Set<UUID> = []
    /// User-entered on-screen text (手动输入字幕); nil hides it.
    var manualSubtitle: String?
    /// Time-coded danmaku for the current on-demand media (弹弹play).
    var vodDanmaku: FlayerVODDanmaku?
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
                                      overlay: self.overlay, keyboardFocused: self.keyboardFocus.isActive),
                  !self.routePickerOpen else { return }
            self.chromeVisible = false
            if self.options.hideCursorWhilePlaying { NSCursor.setHiddenUntilMouseMoves(true) }
        }
    }

    nonisolated static func shouldAutoHide(autoHide: Bool, playing: Bool, pointerInside: Bool, overlay: FlayerOverlay, keyboardFocused: Bool) -> Bool {
        autoHide && playing && !pointerInside && overlay == .none && !keyboardFocused
    }

    func showOSD(_ text: String, symbol: String? = nil, level: Double? = nil) {
        guard options.osdMessages else { return }
        var item = FlayerOSDItem(symbol: symbol, text: FlayerL10n.display(text), level: level)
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
