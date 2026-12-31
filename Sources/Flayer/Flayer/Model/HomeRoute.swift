import AppKit

/// What the home column shows: the home page, the 最近播放 page, or the detail page of one title (opened from one of the two).
/// It lives in the session's UI state, so it survives the home screen being torn down while media plays.
enum HomeRoute: Equatable, Sendable {
    case home
    case recents
    /// The drive browser (NAS 与媒体库), a page of the column like 最近播放. Its own levels live in `NASBrowserState`.
    case drives
    /// The 影视 section (a page of the column; its detail layer is the VOD store's own state, not a route).
    case vod
    /// The private cinema (影院), a page of the column like 最近播放. Its own state lives in the cinema service.
    case cinema
    /// The live rooms (直播): an address field, the rooms watched lately and the platforms.
    case live
    /// The settings, a page of the column. Where they were opened from is remembered (`HomeNavigation.closeSettings`).
    case settings
    case title(key: String, from: HomePage)

    /// The sidebar row that is selected: the title page belongs to the page it was opened from.
    var page: HomePage {
        switch self {
        case .home: return .home
        case .recents: return .recents
        case .drives: return .drives
        case .vod: return .vod
        case .cinema: return .cinema
        case .live: return .live
        case .settings: return .settings
        case .title(_, let from): return from
        }
    }

    /// The route of a page itself (not of a title opened from it).
    static func root(of page: HomePage) -> HomeRoute {
        switch page {
        case .home: return .home
        case .recents: return .recents
        case .drives: return .drives
        case .vod: return .vod
        case .cinema: return .cinema
        case .live: return .live
        case .settings: return .settings
        }
    }

    var titleKey: String? {
        if case .title(let key, _) = self { return key }
        return nil
    }
}

/// Whether the cinema page can be reached. With the cinema switched off (or the 影视 master switch, which it hangs under) there is no
/// sidebar row and no route into the page.
enum CinemaPageAccess {
    /// `page` itself when it can be shown, the home page when it is the cinema and the cinema is switched off.
    static func page(_ page: HomePage, cinemaEnabled: Bool) -> HomePage {
        page == .cinema && !cinemaEnabled ? .home : page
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
    /// It was the first screen's own button that opened the page, not a tile: going back, the button gets the focus.
    private(set) var openedFromHero = false
    /// Set when the title page is left by going back: the home page puts its scroll offset and keyboard focus back (on the tile with
    /// this key) once, and takes it.
    private(set) var pendingRestore: String?
    /// Set only when a mouse click on a poster opened a title's page: the window plays this title if the very next left mouse-down is
    /// the second click of that same double-click (see `playForSecondClick`). Cleared by every other way the situation changes.
    private(set) var armedDoubleClick: HomeTitle?
    /// Transient `HomeTitle` used when opening a related series' standalone page (`打开单独页面`) whose episodes
    /// are discovered on disk/drive and may not yet be in `HomeModel.allTitles`. Cleared on leaving that title route.
    private(set) var transientTitle: HomeTitle?
    /// Set by `replaceTitle(key:selectingSeason:)`: the page of `key` opens on the group of this folder season once it has loaded.
    private(set) var pendingSeason: PendingSeason?
    /// Set while a split unit's own page is about to be replaced by its anchor's page (a merge back is being written): the home page must
    /// not read the unit's disappearance from the library as a stale page and go back before the replacement happens.
    private(set) var isReplacingTitle = false
    /// The user hid the sidebar (显示 › 隐藏侧栏, and the cinema's full browse). Lives only as long as the session and is never written
    /// to the preferences; `select`, `back` and `mediaChanged` leave it alone.
    private(set) var sidebarHidden = false
    /// What the column showed when the settings were opened, a title's page included.
    private(set) var settingsOrigin: HomeRoute?

    /// A season (a folder season of a series) the page of `key` selects when it opens.
    struct PendingSeason: Equatable, Sendable {
        var key: String
        var season: Int
    }

    /// The sidebar's choice (a click on a sidebar row or the switch in the compact top row).
    mutating func select(_ page: HomePage) {
        route = HomeRoute.root(of: page)
        focusKey = nil
        pendingRestore = nil
        armedDoubleClick = nil
        transientTitle = nil
        pendingSeason = nil
        isReplacingTitle = false
        settingsOrigin = nil
    }

    /// The settings take the place of the page, which is kept for the way back. Asking again while they are open changes nothing.
    mutating func openSettings() {
        guard route != .settings else { return }
        settingsOrigin = route
        route = .settings
        armedDoubleClick = nil
    }

    /// Back to the page the settings were opened from. Returns false when they are not open.
    @discardableResult
    mutating func closeSettings() -> Bool {
        guard route == .settings else { return false }
        route = settingsOrigin ?? .home
        settingsOrigin = nil
        return true
    }

    /// What the column shows under the settings; without them the route itself. The settings only lie over it: it stays built, with its
    /// scroll offsets, its search results and a sign-in in progress.
    var routeBehindSettings: HomeRoute { route == .settings ? settingsOrigin ?? .home : route }

    /// The page shown, or while the settings are open the one behind them. A title found from the settings belongs to that page.
    var pageBehindSettings: HomePage { routeBehindSettings.page }

    /// The column goes elsewhere on its own (a title vanished, a merge was written): the settings over it stay open.
    private mutating func moveColumn(to next: HomeRoute) {
        if route == .settings { settingsOrigin = next } else { route = next }
    }

    mutating func setSidebarHidden(_ hidden: Bool) { sidebarHidden = hidden }

    /// The home page has put its scroll offset and focus back.
    mutating func takeRestore() -> String? {
        defer { pendingRestore = nil }
        return pendingRestore
    }

    /// A tile or a hero poster opened the page of `key`. The page is a child of the page it was opened from.
    mutating func openTitle(key: String, fromHero: Bool = false) {
        focusKey = key
        openedFromHero = fromHero
        route = .title(key: key, from: pageBehindSettings)
        armedDoubleClick = nil
        pendingSeason = nil
        isReplacingTitle = false
        if transientTitle?.key != key { transientTitle = nil }
    }

    /// A split unit's own page is gone (the unit was merged back into its anchor): the anchor's page takes the top of the stack, with
    /// `season` selected once it has loaded. The page it was opened from does not change, so the back pill still returns to where the
    /// user came from. Outside a title page this just opens the page.
    mutating func replaceTitle(key: String, selectingSeason season: Int?) {
        isReplacingTitle = false
        guard case .title(_, let from) = routeBehindSettings else {
            // The page was already left (a stale-page drop got there first): open it from the home page, leaving no restore behind.
            pendingRestore = nil
            openTitle(key: key)
            pendingSeason = season.map { PendingSeason(key: key, season: $0) }
            return
        }
        moveColumn(to: .title(key: key, from: from))
        focusKey = key
        openedFromHero = false
        pendingRestore = nil
        armedDoubleClick = nil
        pendingSeason = season.map { PendingSeason(key: key, season: $0) }
        if transientTitle?.key != key { transientTitle = nil }
    }

    /// A merge back is being written on a split unit's own page: the page is about to be replaced (see `isReplacingTitle`).
    mutating func beginReplacingTitle() { if routeBehindSettings.titleKey != nil { isReplacingTitle = true } }

    /// The merge is written: if the page of `unitKey` is still the one shown, `key`'s page replaces it (see `replaceTitle`). If the user
    /// went elsewhere meanwhile, nothing is replaced and nothing is opened unasked; the replacement only ends. Returns whether it replaced.
    @discardableResult
    mutating func replaceTitle(ifShowing unitKey: String, with key: String, selectingSeason season: Int?) -> Bool {
        guard routeBehindSettings.titleKey == unitKey else {
            isReplacingTitle = false
            return false
        }
        replaceTitle(key: key, selectingSeason: season)
        return true
    }

    /// The merge did not replace the page (the unit stayed split, or it failed): the page is judged stale again as usual.
    mutating func endReplacingTitle() { isReplacingTitle = false }

    /// The home page found the title page's title missing from the library. Goes back to the page it was opened from, except while the
    /// page is being replaced by another one. Returns whether it went back.
    @discardableResult
    mutating func dropMissingTitle() -> Bool {
        guard !isReplacingTitle else { return false }
        return back()
    }

    /// The season the page of `key` was asked to open on, once (the request is spent).
    mutating func takePendingSeason(for key: String) -> Int? {
        guard let pending = pendingSeason, pending.key == key else { return nil }
        pendingSeason = nil
        return pending.season
    }

    /// Opens the standalone detail page of a related series (`打开单独页面`, UI spec §1), supplying a synthesized
    /// fallback `HomeTitle` in case its episodes have not yet been played into `HomeModel.allTitles`.
    mutating func openStandaloneTitle(_ title: HomeTitle) {
        focusKey = title.key
        openedFromHero = false
        transientTitle = title
        route = .title(key: title.key, from: pageBehindSettings)
        armedDoubleClick = nil
        pendingSeason = nil
        isReplacingTitle = false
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
        guard case .title(_, let from) = routeBehindSettings else { return false }
        moveColumn(to: HomeRoute.root(of: from))
        pendingRestore = focusKey
        armedDoubleClick = nil
        transientTitle = nil
        pendingSeason = nil
        isReplacingTitle = false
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
        closeSettings()   // the film was not started from them: the way back leads to the page they were opened from
        armedDoubleClick = nil   // media is starting (or running): a later click is not the second half of anything
        guard let url else { return }   // still opening: nothing to judge yet
        if let origin, origin.urls.contains(url), route.titleKey == origin.key { return }
        origin = nil
        if case .title(_, let from) = route {
            route = HomeRoute.root(of: from)
            pendingSeason = nil
            isReplacingTitle = false
        }
    }
}

// MARK: - Click rule

/// What a click on a poster does. On the wall a plain click opens the title's page (the poster is the object); a double-click, the play
/// button that shows on the poster under the pointer and ⌘Return play.
///
/// The stills of 继续观看 choose the film the whole window is about: a click (or Return) on another one puts that film on the ground and
/// in the hero, on the current one it plays. A double-click and ⌘Return play any of them at once. Their page is reached by Space, by the
/// context menu and by the hero's 查看详情 button.
enum HomePosterRule {
    enum Surface: Equatable { case wallTile, still(isCurrent: Bool) }
    enum Gesture: Equatable { case click, doubleClick, hoverPlayButton, returnKey, spaceKey, commandReturn }
    enum Outcome: Equatable { case openDetail, play, choose }

    static func outcome(on surface: Surface, _ gesture: Gesture) -> Outcome {
        switch gesture {
        case .doubleClick, .hoverPlayButton, .commandReturn: return .play
        case .spaceKey: return .openDetail
        case .click, .returnKey:
            guard case .still(let isCurrent) = surface else { return .openDetail }
            return isCurrent ? .play : .choose
        }
    }
}

/// The film 继续观看 has on the ground: the one the user chose, for as long as nothing else has been played since. Then the first still, the
/// film played last, is the current one again. It lives in the session, so coming back from playback finds the same film.
struct HomeSelection: Equatable, Sendable {
    var key: String
    /// The first film of the row when the choice was made.
    var newest: String?

    /// The current one of `keys` (the row, newest first).
    static func current(_ selection: HomeSelection?, in keys: [String]) -> String? {
        guard let selection, keys.contains(selection.key), selection.newest == keys.first || selection.key == keys.first else { return keys.first }
        return selection.key
    }

    /// What is left of a choice once something plays: the film that plays, however it was started. One the library does not know yet is
    /// the newest as soon as it is recorded, so it needs no choice.
    static func playing(_ url: URL, in model: HomeModel) -> HomeSelection? {
        guard let title = model.allTitles.first(where: { $0.resumeItem.url == url || $0.items.contains { $0.url == url } }) else { return nil }
        return HomeSelection(key: title.key, newest: (model.hero ?? model.continueWatching.first)?.key)
    }
}

/// Runs `HomePosterRule` for one still. The first click of a double-click has already done its part when the second arrives: a film that
/// it started is not started twice.
@MainActor
final class HomeStillClickResolver {
    private let perform: (HomePosterRule.Outcome) -> Void
    private var played = false

    init(perform: @escaping (HomePosterRule.Outcome) -> Void) { self.perform = perform }

    /// `clickCount` is 0 for a press that is not a mouse click (VoiceOver, the keyboard).
    func press(clickCount: Int, isCurrent: Bool) {
        if clickCount < 2 { played = false }
        let outcome = HomePosterRule.outcome(on: .still(isCurrent: isCurrent), clickCount >= 2 ? .doubleClick : .click)
        guard outcome == .play else { return perform(outcome) }
        guard !played else { return }
        played = clickCount > 0
        perform(.play)
    }

    func key(_ gesture: HomePosterRule.Gesture, isCurrent: Bool) { perform(HomePosterRule.outcome(on: .still(isCurrent: isCurrent), gesture)) }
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
