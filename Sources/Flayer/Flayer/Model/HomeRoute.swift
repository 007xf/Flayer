import AppKit

/// What the home column shows: the home page, the 最近播放 page, or the detail page of one title (opened from one of the two).
/// It lives in the session's UI state, so it survives the home screen being torn down while media plays.
enum HomeRoute: Equatable, Sendable {
    case home
    case recents
    /// The drive browser (NAS 与媒体库), a page of the column like 最近播放. Its own levels live in `NASBrowserState`.
    case drives
    case title(key: String, from: HomePage)

    /// The sidebar row that is selected: the title page belongs to the page it was opened from.
    var page: HomePage {
        switch self {
        case .home: return .home
        case .recents: return .recents
        case .drives: return .drives
        case .title(_, let from): return from
        }
    }

    /// The route of a page itself (not of a title opened from it).
    static func root(of page: HomePage) -> HomeRoute {
        switch page {
        case .home: return .home
        case .recents: return .recents
        case .drives: return .drives
        }
    }

    var titleKey: String? {
        if case .title(let key, _) = self { return key }
        return nil
    }
}

/// Where playback that is running came from. Only a detail page records one: when the media closes the app returns to that page.
struct PlaybackOrigin: Equatable, Sendable {
    /// The artwork key of the title whose page started playback.
    var key: String
    /// Every file of the title: opening any other source in between makes the origin stale.
    var urls: Set<URL>
}

/// The navigation state of the home column as a small state machine (no views, no clocks), so that the rules can be tested:
/// opening and leaving a title page, and where the app lands when playback that a page started ends.
struct HomeNavigation: Equatable, Sendable {
    private(set) var route: HomeRoute = .home
    private(set) var origin: PlaybackOrigin?
    /// The tile that opened the page.
    private(set) var focusKey: String?
    /// Set when the title page is left by going back: the home page puts its scroll offset and keyboard focus back (on the tile with
    /// this key) once, and takes it.
    private(set) var pendingRestore: String?
    /// Set only when a mouse click on a poster opened a title's page: the window plays this title if the very next left mouse-down is
    /// the second click of that same double-click (see `playForSecondClick`). Cleared by every other way the situation changes.
    private(set) var armedDoubleClick: HomeTitle?
    /// Transient `HomeTitle` used when opening a related series' standalone page (`打开单独页面`) whose episodes
    /// are discovered on disk/drive and may not yet be in `HomeModel.allTitles`. Cleared on leaving that title route.
    private(set) var transientTitle: HomeTitle?

    /// The sidebar's choice (a click on a sidebar row or the switch in the compact top row).
    mutating func select(_ page: HomePage) {
        route = HomeRoute.root(of: page)
        focusKey = nil
        pendingRestore = nil
        armedDoubleClick = nil
        transientTitle = nil
    }

    /// The home page has put its scroll offset and focus back.
    mutating func takeRestore() -> String? {
        defer { pendingRestore = nil }
        return pendingRestore
    }

    /// A tile or a hero poster opened the page of `key`. The page is a child of the page it was opened from.
    mutating func openTitle(key: String) {
        focusKey = key
        route = .title(key: key, from: route.page)
        armedDoubleClick = nil
        if transientTitle?.key != key { transientTitle = nil }
    }

    /// Opens the standalone detail page of a related series (`打开单独页面`, UI spec §1), supplying a synthesized
    /// fallback `HomeTitle` in case its episodes have not yet been played into `HomeModel.allTitles`.
    mutating func openStandaloneTitle(_ title: HomeTitle) {
        focusKey = title.key
        transientTitle = title
        route = .title(key: title.key, from: route.page)
        armedDoubleClick = nil
    }

    /// A mouse click on the poster of `title` opened its page at once. The click may be the first half of a double-click, whose second
    /// half the window turns into playback.
    mutating func openTitleByClick(_ title: HomeTitle) {
        openTitle(key: title.key)
        armedDoubleClick = title
    }

    /// Forgets a pending double-click (another click, a key, an overlay, playback).
    mutating func disarmDoubleClick() { armedDoubleClick = nil }

    /// The next left mouse-down of the window, `clickCount` being the system's count for it. Always disarms. When the click is the second
    /// of the double-click that opened the page (count 2 or more) and the page is still shown, the title to play is returned and the page
    /// counts as having started the playback, so that the app comes back to it afterwards.
    mutating func playForSecondClick(clickCount: Int, urls: Set<URL>? = nil) -> HomeTitle? {
        defer { armedDoubleClick = nil }
        guard clickCount >= 2, let title = armedDoubleClick, route.titleKey == title.key else { return nil }
        playbackStartedFromDetail(key: title.key, urls: urls ?? Set(title.items.map(\.url) + [title.resumeItem.url]))
        return title
    }
    /// Back button, Escape, ⌘[, swipe, mouse button 4: to the page the title page was opened from. Returns false outside a title page.
    @discardableResult
    mutating func back() -> Bool {
        guard case .title(_, let from) = route else { return false }
        route = HomeRoute.root(of: from)
        pendingRestore = focusKey
        armedDoubleClick = nil
        transientTitle = nil
        return true
    }

    /// The page started playback: remember the page so that the app comes back to it.
    mutating func playbackStartedFromDetail(key: String, urls: Set<URL>) {
        origin = PlaybackOrigin(key: key, urls: urls)
    }

    /// The full file list of the title whose page started the running playback (read after a second-click start, which cannot wait for
    /// the page's own reading): replaces the provisional list, like the list the page's play button records. Only for the same key.
    mutating func widenOrigin(key: String, urls: Set<URL>) {
        guard var current = origin, current.key == key else { return }
        current.urls.formUnion(urls)
        origin = current
    }

    /// The session's media changed. `hasMedia` is the session's own flag (a file is opening or loaded); `url` is what is loaded.
    ///
    /// - A source the page did not start (another file, a URL, a drop) makes the origin stale; the route falls back to its home page
    ///   at once, so that when that media closes the app is on the home page.
    /// - When the media closes and the page that started it is still the origin, the page stays (the view re-reads progress when it
    ///   is shown again) and the origin is spent.
    mutating func mediaChanged(url: URL?, hasMedia: Bool) {
        guard hasMedia else {
            origin = nil
            return
        }
        armedDoubleClick = nil   // media is starting (or running): a later click is not the second half of anything
        guard let url else { return }   // still opening: nothing to judge yet
        if let origin, origin.urls.contains(url), route.titleKey == origin.key { return }
        origin = nil
        if case .title(_, let from) = route { route = HomeRoute.root(of: from) }
    }
}

// MARK: - Click rule

/// What a click on a poster does. A plain click opens the title's page (the poster is the object); a double-click, the play button
/// that shows on a wall poster under the pointer and ⌘Return play. The small posters of the hero's 接着看 strip are a "continue"
/// control and play on a click.
enum HomePosterRule {
    enum Surface: Equatable { case wallTile, heroPoster, stripPoster }
    enum Gesture: Equatable { case click, doubleClick, hoverPlayButton, returnKey, spaceKey, commandReturn }
    enum Outcome: Equatable { case openDetail, play }

    static func outcome(on surface: Surface, _ gesture: Gesture) -> Outcome {
        if surface == .stripPoster { return .play }
        switch gesture {
        case .click, .returnKey, .spaceKey: return .openDetail
        case .doubleClick, .hoverPlayButton, .commandReturn: return .play
        }
    }
}

/// What a press on a poster does, with the click count of the mouse event behind it. A single click opens the page at once and arms
/// the window's double-click rule (the second click arrives when the page has already replaced the wall, so the tile cannot handle
/// it: see `HomeNavigation.playForSecondClick`). There is no wait and no clock. A press that is not a mouse click (Space, VoiceOver)
/// opens the page without arming.
@MainActor
final class HomePosterClickResolver {
    private let openDetail: (_ armsDoubleClick: Bool) -> Void
    private let play: () -> Void

    init(openDetail: @escaping (_ armsDoubleClick: Bool) -> Void, play: @escaping () -> Void) {
        self.openDetail = openDetail
        self.play = play
    }

    /// A press on the tile. `clickCount` is the mouse click count (1, 2, ...), or 0 for anything that is not a mouse click.
    func press(clickCount: Int) {
        switch clickCount {
        case ...0: openDetail(false)
        case 1: openDetail(true)
        default: play()
        }
    }

    /// The click count of the mouse event that caused the press in progress: 0 for a key or an accessibility press.
    static func clickCount(of event: NSEvent?) -> Int {
        guard let event, event.type == .leftMouseUp || event.type == .leftMouseDown else { return 0 }
        return event.clickCount
    }

    /// The hover button plays on a single click; the second click of a double-click on it (count 2 or more) is ignored, so that playback is
    /// not started twice. A press that is not a mouse click (VoiceOver's 播放 action, count 0) plays.
    static func playsFromHoverButton(clickCount: Int) -> Bool { clickCount < 2 }

    /// Play from the hover button, ⌘Return, or the context menu.
    func playNow() { play() }

    /// Return opens at once, whatever the pointer did, and arms nothing.
    func openNow() { openDetail(false) }
}

// MARK: - Back keys

extension FlayerKeyRouting {
    static let leftBracket: UInt16 = 33

    /// Whether a key press goes back from a title page: Escape (when no text is being edited and no overlay is open) and ⌘[. Both only
    /// while the home column shows a title page and no media is loaded (during playback ⌘[ keeps its meaning, 减速).
    static func goesBackFromTitlePage(keyCode: UInt16, flags: NSEvent.ModifierFlags, route: HomeRoute, hasMedia: Bool, context: FlayerKeyContext) -> Bool {
        guard route.titleKey != nil, !hasMedia, !context.overlayActive, !context.textEditing, !context.markedText else { return false }
        if keyCode == escape { return chordModifiers(flags).isEmpty }
        if keyCode == leftBracket { return chordModifiers(flags) == .command }
        return false
    }

    /// A trackpad history swipe (`NSEvent.deltaX`: 1 is a swipe to the left, -1 to the right) or mouse button 4 (button number 3).
    static func goesBackFromPointer(swipeDeltaX: CGFloat?, otherButton: Int?) -> Bool {
        if let swipeDeltaX { return swipeDeltaX < 0 }
        return otherButton == 3
    }
}
