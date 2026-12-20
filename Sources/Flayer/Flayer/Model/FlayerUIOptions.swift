import AppKit

/// Window stacking policy (置顶方式).
enum FlayerTopmostMode: String, Codable, CaseIterable {
    case off, always, playing, fullscreen
}

/// Default action of the generic "open" entry (首选打开方式).
enum FlayerPreferredOpen: String, Codable, CaseIterable {
    case file, url, folder, search
}

/// Scopes of the quick-search navigator (简索).
enum FlayerQuickSearchScope: String, Codable, CaseIterable, Identifiable {
    case files, subtitles, albums, addresses, remote, bookmarks, menus, live, playing
    var id: String { rawValue }

    var title: String {
        switch self {
        case .files: return FL("文件")
        case .subtitles: return FL("字幕")
        case .albums: return FL("专辑")
        case .addresses: return FL("地址")
        case .remote: return FL("远程")
        case .bookmarks: return FL("书签")
        case .menus: return FL("菜单")
        case .live: return FL("直播")
        case .playing: return FL("播放中")
        }
    }

    var symbol: String {
        switch self {
        case .files: return "doc"
        case .subtitles: return "captions.bubble"
        case .albums: return "square.stack"
        case .addresses: return "link"
        case .remote: return "server.rack"
        case .bookmarks: return "bookmark"
        case .menus: return "command"
        case .live: return "dot.radiowaves.left.and.right"
        case .playing: return "list.bullet"
        }
    }
}

/// Scene browser sources (时间/章节书签/字幕场景浏览).
enum FlayerSceneSource: String, Equatable {
    case time, chapters, subtitles
    var title: String {
        switch self {
        case .time: return FL("时间场景浏览")
        case .chapters: return FL("章节/书签场景浏览")
        case .subtitles: return FL("字幕场景浏览")
        }
    }
}

/// Persisted frontend options. Stored as one JSON blob so new fields default safely.
struct FlayerUIOptions: Codable, Equatable {
    var topmost: FlayerTopmostMode = .off
    var preferredOpen: FlayerPreferredOpen = .file
    var hideCursorWhilePlaying = true
    var ignoreDefaultShortcuts = false
    var favoritesShowResume = true
    var trackpadGestures = true
    var osdMessages = true
    var playbackInfoOverlay = false
    var briefInfo = true
    var seekbarShowsTime = true
    var seekbarShowsThumbnail = true
    var seekbarShowsMarkers = true
    /// 0 = default compact rows; 2...7 = thumbnail + N info lines.
    var playlistStyle = 0
    var playlistWideThumbnails = true
    var chromeAutoHide = true
    var fullscreenKeepsVideoClear = false
    var keepVideoInterfaceForAudio = false
    var separateWindowFramesForAudio = false
    var windowOpacity = 1.0
    var customWindowSize: CGSize? = nil
    var quickSearchLeftPane = true
    var quickSearchRightPane = true
    var quickSearchPreview = true
    var quickSearchLargeItems = false
    /// The user dismissed the 影视 page's offer of the recommended features (the notice does not come back).
    var vodPresetPromptDismissed = false

    init() {}

    /// Field by field: a key missing from an older blob (or one that no longer decodes)
    /// keeps its default instead of discarding every saved option.
    init(from decoder: Decoder) throws {
        let d = FlayerUIOptions()
        let c = try decoder.container(keyedBy: CodingKeys.self)
        func v<T: Decodable>(_ key: CodingKeys, _ fallback: T) -> T { (try? c.decodeIfPresent(T.self, forKey: key)) ?? fallback }
        topmost = v(.topmost, d.topmost); preferredOpen = v(.preferredOpen, d.preferredOpen)
        hideCursorWhilePlaying = v(.hideCursorWhilePlaying, d.hideCursorWhilePlaying)
        ignoreDefaultShortcuts = v(.ignoreDefaultShortcuts, d.ignoreDefaultShortcuts)
        favoritesShowResume = v(.favoritesShowResume, d.favoritesShowResume); trackpadGestures = v(.trackpadGestures, d.trackpadGestures)
        osdMessages = v(.osdMessages, d.osdMessages); playbackInfoOverlay = v(.playbackInfoOverlay, d.playbackInfoOverlay)
        briefInfo = v(.briefInfo, d.briefInfo); seekbarShowsTime = v(.seekbarShowsTime, d.seekbarShowsTime)
        seekbarShowsThumbnail = v(.seekbarShowsThumbnail, d.seekbarShowsThumbnail); seekbarShowsMarkers = v(.seekbarShowsMarkers, d.seekbarShowsMarkers)
        playlistStyle = v(.playlistStyle, d.playlistStyle); playlistWideThumbnails = v(.playlistWideThumbnails, d.playlistWideThumbnails)
        chromeAutoHide = v(.chromeAutoHide, d.chromeAutoHide); fullscreenKeepsVideoClear = v(.fullscreenKeepsVideoClear, d.fullscreenKeepsVideoClear)
        keepVideoInterfaceForAudio = v(.keepVideoInterfaceForAudio, d.keepVideoInterfaceForAudio)
        separateWindowFramesForAudio = v(.separateWindowFramesForAudio, d.separateWindowFramesForAudio)
        windowOpacity = v(.windowOpacity, d.windowOpacity); customWindowSize = v(.customWindowSize, d.customWindowSize)
        quickSearchLeftPane = v(.quickSearchLeftPane, d.quickSearchLeftPane); quickSearchRightPane = v(.quickSearchRightPane, d.quickSearchRightPane)
        quickSearchPreview = v(.quickSearchPreview, d.quickSearchPreview); quickSearchLargeItems = v(.quickSearchLargeItems, d.quickSearchLargeItems)
        vodPresetPromptDismissed = v(.vodPresetPromptDismissed, d.vodPresetPromptDismissed)
    }

    private static let key = "flayer.ui.options.v1"

    static func load() -> FlayerUIOptions {
        guard let data = (FlayerUITestEnvironment.defaults ?? .standard).data(forKey: key),
              let options = try? JSONDecoder().decode(FlayerUIOptions.self, from: data) else { return .init() }
        return options
    }

    func save() {
        guard let data = try? JSONEncoder().encode(self) else { return }
        (FlayerUITestEnvironment.defaults ?? .standard).set(data, forKey: Self.key)
    }
}
