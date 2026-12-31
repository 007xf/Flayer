import SwiftUI

/// The pages of the home column: 首页, 最近播放 and (while the cinema is on) 影院 form the sidebar's page group; the drive browser,
/// 影视 and 直播 are pages too, reached through the opening actions; 设置 has the row at the foot of the sidebar.
enum HomePage: Hashable { case home, recents, drives, vod, cinema, live, settings }

extension HomePage {
    /// The pages of the page group in the sidebar and in the narrow top row, in display order. 影院 is there only while it is on.
    static func pageGroup(cinemaEnabled: Bool) -> [HomePage] { cinemaEnabled ? [.home, .recents, .cinema] : [.home, .recents] }

    var title: String {
        switch self {
        case .home: return FL("首页")
        case .recents: return FL("最近播放")
        case .cinema: return FL("影院")
        case .vod: return FL("影视")
        case .drives: return FL("NAS 与媒体库")
        case .live: return FL("直播")
        case .settings: return FL("设置")
        }
    }

    var symbol: String {
        switch self {
        case .home: return "house"
        case .recents: return "clock"
        case .cinema: return "popcorn"
        case .vod: return "film.stack"
        case .drives: return "server.rack"
        case .live: return "dot.radiowaves.left.and.right"
        case .settings: return "gearshape"
        }
    }

    /// The text of the back pill of a title page opened from this page, and its spoken label. Only the pages that push a title route
    /// have one.
    var backTitle: String? {
        switch self {
        case .home: return FL("首页")
        case .recents: return FL("最近播放")
        case .cinema: return FL("影院")
        case .vod, .drives, .live, .settings: return nil
        }
    }

    var backLabel: String? {
        switch self {
        case .home: return FL("返回首页")
        case .recents: return FL("返回最近播放")
        case .cinema: return FL("返回影院")
        case .vod, .drives, .live, .settings: return nil
        }
    }
}

/// The sidebar and compact toolbar group destinations (VOD when enabled, Live, NAS) before File and URL.
/// The three opening cards keep their separate order: File, URL, Live.
enum HomeOpenAction: String, CaseIterable {
    case open, url, live, vod, nas

    var symbol: String {
        switch self {
        case .open: return "folder"
        case .url: return "link"
        case .live: return "dot.radiowaves.left.and.right"
        case .vod: return "film.stack"
        case .nas: return "server.rack"
        }
    }

    /// The sidebar label: an ellipsis where the action opens a panel or a sheet.
    var title: String {
        switch self {
        case .open: return FL("文件或文件夹…")
        case .url: return FL("网址…")
        case .live: return FL("直播")
        case .vod: return FL("影视")
        case .nas: return FL("NAS 与媒体库")
        }
    }

    /// The card's title and caption (the cards exist for the first three actions).
    var card: (title: String, caption: String)? {
        switch self {
        case .open: return (FL("打开文件或文件夹"), FL("选中文件夹就播放整个文件夹"))
        case .url: return (FL("粘贴网址"), FL("视频页、直播间或分享文字都可以"))
        case .live: return (FL("看直播"), FL("看过的直播间和全部平台"))
        case .vod, .nas: return nil
        }
    }

    /// Display order is independent of the stable identifiers and of the three opening cards.
    static func browsing(in available: [HomeOpenAction]) -> [HomeOpenAction] {
        [.vod, .live, .nas].filter(available.contains)
    }

    static let opening: [HomeOpenAction] = [.open, .url]
    static func ordered(_ available: [HomeOpenAction]) -> [HomeOpenAction] {
        browsing(in: available) + opening.filter(available.contains)
    }

    static let cards: [HomeOpenAction] = [.open, .url, .live]

    @MainActor func run(session: FlayerSession) {
        switch self {
        case .open: session.presentOpenMediaPanel()
        case .url: session.presentURL()
        case .live: session.presentLive()
        case .vod: session.presentVod()
        case .nas: session.presentDriveBrowser()
        }
    }
}

extension HomeView {
    /// The sidebar's entries (kept under their old name for the tests that list them).
    typealias QuickActionKind = HomeOpenAction
}

// MARK: - Sidebar

/// The sidebar: window buttons, the brand row, the pages, the opening actions under their group labels, and the settings entry pinned
/// at the bottom. It has no ground and no edge: the rows lie on the film, and one band of light glides to the page that is open.
/// In a narrow window the same view stands in the drawer (`RoomDrawer`).
struct HomeSidebar: View {
    let page: HomePage
    let select: (HomePage) -> Void
    let openAction: (HomeOpenAction) -> Void
    let openSettings: () -> Void
    /// The width the language needs (`HomeSidebar.width(textScale:)`); the least one when every entry fits in it (G6).
    var width: CGFloat = FlayerMetrics.homeSidebarWidth
    /// 影院 has a row of the page group while it is on.
    var cinemaEnabled: Bool = FlayerPreferencesStore.shared.value.allowsLocal(.cinema)
    /// The first row takes the keyboard focus when the sidebar appears (the drawer).
    var focusesFirstRow = false

    /// Every entry's text, in the order they are listed.
    /// `cinemaEnabled` nil = what the preferences say now.
    @MainActor static func entryTitles(cinemaEnabled: Bool? = nil) -> [String] {
        HomePage.pageGroup(cinemaEnabled: cinemaEnabled ?? FlayerPreferencesStore.shared.value.allowsLocal(.cinema)).map(\.title) + HomeOpenAction.ordered(HomeOpenAction.shown).map(\.title) + [FL("设置")]
    }

    /// The row's own insets: the sidebar's padding, the row's padding, the icon and the gap after it.
    static let rowChrome = RoomMetrics.sidebarInset + RoomMetrics.sidebarTrailing + FlayerSpace.control * 2 + FlayerMetrics.sidebarRowGlyph + FlayerSpace.control
        + FlayerSpace.md  // slack: CJK text is drawn a little wider than it measures

    /// The sidebar is as wide as its widest entry (the selected, bold weight counts) in the language in use, between the least width
    /// and 264 pt (G6); a longer entry wraps onto a second line.
    @MainActor static func width(titles: [String]? = nil, textScale: CGFloat = 1) -> CGFloat {
        let titles = titles ?? entryTitles()
        return FlayerFit.sidebarWidth(labels: titles, font: FlayerFit.nsFont(.rowLabel, scale: textScale, emphasized: true),
                               minimum: FlayerMetrics.homeSidebarWidth, maximum: FlayerFit.SidebarMaximum.home, chrome: rowChrome)
    }

    /// A row's name in the list. 影视 and NAS 与媒体库 are pages as well as actions, so the light finds them by their page.
    enum Entry: Hashable { case page(HomePage), action(HomeOpenAction), settings }

    static func entry(of action: HomeOpenAction) -> Entry { action.page.map(Entry.page) ?? .action(action) }

    var body: some View {
        let chosen: Entry = page == .settings ? .settings : .page(page)
        RoomBeamList(selection: chosen, takesFocus: focusesFirstRow) {
            HomeBrandRow().fixedSize(horizontal: false, vertical: true).flayerLayoutProbe("home.side.brand")
            ViewThatFits(in: .vertical) {
                VStack(alignment: .leading, spacing: 0) {
                    groups.fixedSize(horizontal: false, vertical: true).flayerLayoutProbe("home.side.static")
                    Spacer(minLength: FlayerSpace.lg)
                }
                VStack(alignment: .leading, spacing: 0) {
                    FlayerScrollView(.vertical) {
                        // The part that scrolls carries its own light, so that it scrolls and is cut off with its row.
                        RoomBeamList(selection: chosen) { groups.fixedSize(horizontal: false, vertical: true) }
                    }
                    .flayerLayoutProbe("home.side.scroll")
                    Color.clear.frame(height: FlayerSpace.lg).accessibilityHidden(true)
                }
            }
            HomeSidebarRow(symbol: "gearshape", title: FL("设置"), isSelected: page == .settings, action: openSettings)
                .roomBeamRow(Entry.settings, perform: openSettings)
                .fixedSize(horizontal: false, vertical: true).flayerLayoutProbe("home.side.settings")
        }
        .padding(.leading, RoomMetrics.sidebarInset)
        .padding(.trailing, RoomMetrics.sidebarTrailing)
        .padding(.top, FlayerMetrics.homeSidebarTopInset)
        .padding(.bottom, FlayerMetrics.homeSidebarBottomInset)
        .frame(width: width)
        .frame(maxHeight: .infinity)
        .accessibilityElement(children: .contain)
    }

    private var groups: some View {
        VStack(alignment: .leading, spacing: 0) {
            VStack(spacing: FlayerMetrics.homeSidebarRowGap) {
                ForEach(HomePage.pageGroup(cinemaEnabled: cinemaEnabled), id: \.self) { entry in
                    HomeSidebarRow(symbol: entry.symbol, title: entry.title, isSelected: page == entry) { select(entry) }
                        .roomBeamRow(Entry.page(entry)) { select(entry) }
                        .flayerLayoutProbe("home.side.page." + entry.symbol)
                }
            }
            actionGroup(FL("浏览", context: "sidebar-group"), id: "browse", actions: HomeOpenAction.browsing(in: HomeOpenAction.shown))
            actionGroup(FL("打开"), id: "open", actions: HomeOpenAction.opening)
        }
    }

    @ViewBuilder private func actionGroup(_ title: String, id: String, actions: [HomeOpenAction]) -> some View {
        Text(title)
            .flayerFont(size: FlayerMetrics.minimumTextSize, weight: .semibold).foregroundStyle(FlayerPalette.textTertiary)
            .padding(.horizontal, FlayerSpace.control)
            .padding(.top, FlayerMetrics.homeSidebarGroupTop).padding(.bottom, FlayerMetrics.homeSidebarGroupBottom)
            .accessibilityAddTraits(.isHeader)
            .flayerLayoutProbe("home.side.heading." + id)
        VStack(spacing: FlayerMetrics.homeSidebarRowGap) {
            ForEach(actions, id: \.rawValue) { action in
                HomeSidebarRow(symbol: action.symbol, title: action.title, isSelected: action.page == page) { openAction(action) }
                    .roomBeamRow(Self.entry(of: action)) { openAction(action) }
                    .flayerLayoutProbe("home.side.action." + action.rawValue)
            }
        }
    }
}

/// A sidebar row of the home screen: icon and text, 34 pt at least. The text may take a second line (tail truncation after that, the full
/// text as tooltip, G6). The light behind it, chosen or hovered, is the list's (`roomBeamRow`).
struct HomeSidebarRow: View {
    let symbol: String
    let title: String
    var isSelected = false
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: FlayerSpace.control) {
                Image(systemName: symbol)
                    .font(.flayerGlyph(FlayerMetrics.sidebarRowSymbolSize, weight: isSelected ? .semibold : .regular))
                    .frame(width: FlayerMetrics.sidebarRowGlyph, height: FlayerMetrics.sidebarRowGlyph)
                    .accessibilityHidden(true)
                FlayerSidebarEntryText(text: title, style: .rowLabel, emphasized: isSelected)
                Spacer(minLength: 0)
            }
            .foregroundStyle(isSelected ? FlayerPalette.textPrimary : FlayerPalette.textSecondary)
            .padding(.horizontal, FlayerSpace.control)
            .padding(.vertical, FlayerSpace.xs)
            .frame(maxWidth: .infinity, minHeight: RoomMetrics.sidebarRow, alignment: .leading)
            .contentShape(Rectangle())
        }
        .buttonStyle(FlayerPlainButtonStyle(focusShape: .rounded(RoomMetrics.beamRadius))).focusEffectDisabled()
        .accessibilityLabel(title)
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }
}

/// The mark at 32 pt in its own colours and the wordmark beside it in the text colour. The launch moment flies the same view to this place.
struct HomeBrandRow: View {
    var body: some View {
        FlayerBrandLockup()
            .flayerLaunchLanding()
            .padding(.horizontal, FlayerSpace.sm)
            .padding(.bottom, FlayerMetrics.sidebarBrandBottom)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("Flayer")
    }
}

// MARK: - Materials

/// The system material behind the top bar of the drive browser's panel and of the pages that still draw one (the opaque panel colour
/// under Reduce Transparency, a flat tint in offscreen snapshots, which cannot capture materials). In the room it draws nothing.
struct HomeMaterial: ViewModifier {
    enum Kind { case sidebar, topBar }
    let kind: Kind
    @Environment(\.flayerReduceTransparency) private var reduceTransparency
    @Environment(\.flayerSnapshot) private var snapshot
    @Environment(\.flayerFamily) private var family

    @ViewBuilder
    func body(content: Content) -> some View {
        if family == .room {
            content
        } else if reduceTransparency {
            content.background(kind == .sidebar ? FlayerPalette.Surface.panel : FlayerPalette.Surface.background)
        } else if snapshot?.standInGlass == true {
            content.background(kind == .sidebar ? FlayerSnapshotContext.sidebarTint : FlayerSnapshotContext.topBarTint)
        } else {
            content.background(kind == .sidebar ? Material.regularMaterial : Material.bar)
        }
    }
}

// MARK: - Top row

private struct FlayerOpenSettingsKey: EnvironmentKey {
    static let defaultValue: (@MainActor () -> Void)? = nil
}

/// Offscreen verification observes the control that the real Home row laid out, not a second copy.
private struct HomeSettingsControlKey: EnvironmentKey {
    static let defaultValue: (@MainActor (FlayerIconButton) -> Void)? = nil
}

private struct FlayerShowSidebarKey: EnvironmentKey {
    static let defaultValue: (@MainActor () -> Void)? = nil
}

extension EnvironmentValues {
    var homeInspectSettingsControl: (@MainActor (FlayerIconButton) -> Void)? {
        get { self[HomeSettingsControlKey.self] }
        set { self[HomeSettingsControlKey.self] = newValue }
    }

    var flayerOpenSettings: (@MainActor () -> Void)? {
        get { self[FlayerOpenSettingsKey.self] }
        set { self[FlayerOpenSettingsKey.self] = newValue }
    }

    /// Set by the home screen while the compact top row should carry the button that shows the sidebar again (`HomeLayout.showsSidebarButton`);
    /// nil everywhere else, so every page's top row follows without its caller passing anything.
    var flayerShowSidebar: (@MainActor () -> Void)? {
        get { self[FlayerShowSidebarKey.self] }
        set { self[FlayerShowSidebarKey.self] = newValue }
    }
}

/// The row in line with the window buttons, of glass buttons that float on the film: no ground, no line under it (scrolled content fades
/// out before it reaches the row).
///
/// Beside the sidebar it carries the search field (it opens the search) and the command button; on a title's page the back button at the
/// left and, once the hero has scrolled away, the title and a play button. Without the sidebar it begins with the mark, which opens the
/// sidebar as a drawer over the page (or, in a window wide enough for it, brings back the one the user hid), and ends with the settings.
struct HomeTopRow: View {
    let compact: Bool
    let scrolled: Bool
    /// The page shown and the way to change it: the drawer carries what the sidebar does.
    let page: HomePage
    let selectPage: (HomePage) -> Void
    @Environment(\.flayerReduceMotion) private var reduceMotion
    @Environment(\.flayerTextScale) private var textScale
    @Environment(\.flayerShowSidebar) private var showSidebar
    @Environment(\.flayerOpenSettings) private var openSettings
    @Environment(\.homeInspectSettingsControl) private var inspectSettingsControl
    @Environment(\.roomFrame) private var roomFrame
    let openSearch: () -> Void
    let openPalette: () -> Void
    let openAction: (HomeOpenAction) -> Void
    /// On a title's page: the back button, and once the hero's buttons have scrolled away the title and a play button.
    var detail: DetailBar?
    /// The width of the search field, and a page's own buttons before the commands (`RoomBarItems`).
    var searchWidth: CGFloat = RoomMetrics.searchWidth
    var trailing: AnyView? = nil
    /// A page's own field, in the place of the one that opens the search (`RoomBarItems.field`).
    var field: AnyView? = nil
    /// The pages of the drawer: the page group of the sidebar. The default is what the preferences say now, so that the callers of the row
    /// need not pass it.
    var pages: [HomePage] = HomePage.pageGroup(cinemaEnabled: FlayerPreferencesStore.shared.value.allowsLocal(.cinema))
    /// The row's width, measured; 0 until the first layout pass.
    @StateObject private var rowWidth = FlayerLocal<CGFloat>(0)
    @StateObject private var drawer = FlayerLocal(false)
    /// Where the row stands in its window: the drawer is laid over the whole window from here.
    @StateObject private var place = FlayerLocal(RoomWindowPlace())
    /// The field and the round button it folds into are one thing.
    @Namespace private var searchSpace

    struct DetailBar {
        struct Play {
            var title: String
            var isEnabled: Bool
            var action: () -> Void
        }

        /// The page the title page was opened from, and the spoken label of the back button.
        var backTitle: String
        var backLabel: String
        var back: () -> Void
        /// Set while the hero's own buttons are scrolled away.
        var stickyTitle: String?
        var play: Play?
    }

    /// 影院 has a search field of its own beside this row, and 影视 brings one for it (`field`).
    var usesSearchIconOnly: Bool { detail == nil && (page == .vod || page == .cinema) }

    private var sideMargin: CGFloat {
        if let roomFrame { return roomFrame.margin }
        return compact && rowWidth.value > 0 && rowWidth.value <= RoomLayout.tightUpTo ? FlayerSpace.xl : FlayerMetrics.homeMargin
    }

    var body: some View {
        Group {
            // A field that is typed into is there once, in every width: the forms of the narrow row would each hold one of their own.
            if compact, field == nil {
                ViewThatFits(in: .horizontal) {
                    if detail == nil, !usesSearchIconOnly { bar(showsField: true) }
                    bar(showsField: false)
                    bar(showsField: false, playIsIcon: true)
                }
            } else {
                bar(showsField: field != nil || (detail == nil && !usesSearchIconOnly))
            }
        }
        // The row goes with the page's text while the drawer is open: two layers of words never lie over each other.
        .opacity(drawer.value ? 0 : 1)
        .frame(maxWidth: .infinity)
        .frame(height: FlayerMetrics.homeTopRowHeight, alignment: .top)
        .onGeometryChange(for: CGFloat.self, of: { $0.size.width }, action: { rowWidth.value = $0 })
        .animation(FlayerMotion.adaptive(FlayerMotion.standard, reduceMotion: reduceMotion), value: detail != nil)
        // Nothing is drawn here. The name marks that the content has scrolled under the row.
        .background { if scrolled { Color.clear.flayerLayoutProbe("home.top.ground").allowsHitTesting(false) } }
        // The same as a height, 1 or 0: a mark that goes away reports nothing.
        .background(alignment: .top) { Color.clear.frame(height: scrolled ? 1 : 0).flayerLayoutProbe("home.top.over").allowsHitTesting(false) }
        .overlay(alignment: .topLeading) {
            if compact {
                RoomWindowReader { place.value = $0 }.allowsHitTesting(false).accessibilityHidden(true)
                sidebarDrawer
            }
        }
        .animation(FlayerMotion.adaptive(FlayerMotion.standard, reduceMotion: reduceMotion), value: drawer.value)
        // The pages draw this row last, but not all of them do: the open drawer lies over everything beside it.
        .zIndex(drawer.value ? 1 : 0)
    }

    private func bar(showsField: Bool, playIsIcon: Bool = false) -> some View {
        RoomTopBar(searchWidth: searchWidth, lead: compact ? FlayerMetrics.trafficLightClearance : sideMargin, margin: sideMargin) {
            if compact { markButton }
            if let detail {
                backButton(detail)
                if let title = detail.stickyTitle {
                    Text(title).flayerFont(.roomButton).foregroundStyle(FlayerPalette.textPrimary).lineLimit(1).truncationMode(.tail)
                        .frame(minWidth: 0, idealWidth: FlayerMetrics.homeStickyTitleMin, maxWidth: .infinity, alignment: .leading)
                        .flayerLayoutProbe("home.top.stickyTitle")
                        .transition(FlayerMotion.transition(.fade, reduceMotion: reduceMotion))
                }
            }
        } search: {
            if let field {
                // The one field of the window: it glides here from where the page before had it.
                field.frame(minWidth: FlayerMetrics.homeCompactSearchMin, maxWidth: .infinity).modifier(morph("own"))
            } else if showsField { searchField.modifier(morph("field")) }
        } trailing: {
            if let play = detail?.play { playButton(play, icon: playIsIcon).transition(FlayerMotion.transition(.fade, reduceMotion: reduceMotion)) }
            if let trailing { trailing.transition(FlayerMotion.transition(.fade, reduceMotion: reduceMotion)) }
            // 影院 and 影视 search in a field of their own; two magnifiers side by side would say the same.
            if !showsField, detail != nil || (page != .cinema && page != .vod) { searchIcon.modifier(morph(playIsIcon ? "icon.narrow" : "icon")) }
            paletteIcon
            if compact { settingsControl.flayerLayoutProbe("home.top.settings") }
        }
    }

    /// `form`: which of the things that may stand there at once this is.
    private func morph(_ form: String) -> HomeSearchMorph {
        HomeSearchMorph(space: searchSpace, form: compact || reduceMotion ? form : nil)
    }

    // MARK: Leading

    private func backButton(_ detail: DetailBar) -> some View {
        FlayerIconButton(symbol: "chevron.left", label: detail.backLabel, size: FlayerMetrics.homeCompactButton, monochrome: true, action: detail.back)
            .modifier(HomeTopGlass())
            .help(detail.backTitle)
            .flayerLayoutProbe("home.top.back")
    }

    /// The mark stands for the sidebar: it opens the drawer, or brings back the sidebar the user hid. VoiceOver also hears the page shown.
    private var markButton: some View {
        Button {
            if let showSidebar { showSidebar() } else { drawer.value = true }
        } label: {
            FlayerBrandImage(size: RoomMetrics.drawerMark)
                .frame(width: FlayerMetrics.homeCompactButton, height: FlayerMetrics.homeCompactButton)
                .roomGlass(in: Circle())
                .contentShape(Circle())
        }
        .buttonStyle(FlayerPressStyle(focusShape: .circle)).focusEffectDisabled()
        .help(FL("显示侧栏"))
        .accessibilityLabel(FL("显示侧栏"))
        .accessibilityValue(Self.pageMenuItems(page: page, pages: pages).first { $0.0 == page }?.1 ?? page.title)
        .flayerLayoutProbe("home.top.selector")
    }

    // MARK: Trailing

    @ViewBuilder private func playButton(_ play: DetailBar.Play, icon: Bool) -> some View {
        if icon {
            FlayerIconButton(symbol: "play.fill", label: play.title, size: FlayerMetrics.homeCompactButton,
                             isEnabled: play.isEnabled, monochrome: true, action: play.action)
                .modifier(HomeTopGlass())
                .flayerLayoutProbe("home.top.playIcon").flayerLayoutProbe("home.top.play")
        } else {
            FlayerPillButton(title: play.title, symbol: "play.fill", style: .prominent, size: .hero, isEnabled: play.isEnabled, action: play.action)
                .flayerLayoutProbe("home.top.playPill").flayerLayoutProbe("home.top.play")
        }
    }

    @ViewBuilder private var settingsControl: some View {
        let button = Self.settingsButton(openSettings)
        if let inspectSettingsControl {
            button.modifier(HomeTopGlass()).onGeometryChange(for: Bool.self, of: { $0.size.width > 0 && $0.size.height > 0 }) { visible in
                if visible { inspectSettingsControl(button) }
            }
        } else {
            button.modifier(HomeTopGlass())
        }
    }

    static func settingsButton(_ open: (@MainActor () -> Void)?) -> FlayerIconButton {
        FlayerIconButton(symbol: "gearshape", label: FL("设置"), size: FlayerMetrics.homeCompactButton, monochrome: true) { open?() }
    }

    /// The pages this row can name: those of the drawer, and on the drive page (NAS 与媒体库) and the 影视 page that page itself. 影视 is there
    /// only while its master switch is on, like its entry in the sidebar.
    @MainActor static func pageMenuItems(page: HomePage, vodEnabled: Bool? = nil, pages: [HomePage]? = nil) -> [(HomePage, String)] {
        let vodEnabled = vodEnabled ?? FlayerPreferencesStore.shared.value.vodEnabled
        let pages = pages ?? HomePage.pageGroup(cinemaEnabled: FlayerPreferencesStore.shared.value.allowsLocal(.cinema))
        var items = pages.map { ($0, $0.title) }
        for entry in HomeOpenAction.browsing(in: HomeOpenAction.entries(vodEnabled: vodEnabled)) where entry.page == page {
            items.append((page, entry.title))
        }
        return items
    }

    /// The search field's collapsed form: the magnifier as an icon button that opens unified media search.
    private var searchIcon: some View {
        FlayerIconButton(symbol: "magnifyingglass", label: FL("搜索影视"), size: FlayerMetrics.homeCompactButton, monochrome: true, action: openSearch)
            .modifier(HomeTopGlass())
            .flayerLayoutProbe("home.top.searchIcon")
            .help(FL("搜索影视"))
            .accessibilityHint(FL("打开影视搜索"))
    }

    /// Lightweight trailing trigger for the Command Palette (⌘K).
    private var paletteIcon: some View {
        FlayerIconButton(symbol: "command", label: FL("命令面板"), size: FlayerMetrics.homeCompactButton, monochrome: true, action: openPalette)
            .modifier(HomeTopGlass())
            .flayerLayoutProbe("home.top.commands")
            .help(FL("⌘K 命令面板"))
            .accessibilityHint(FL("打开命令面板"))
    }

    private var searchField: some View {
        RoomSearchButton(title: FL("搜索影视"), hint: FL("打开影视搜索"), action: openSearch)
            // The same wish in every language, so that the length of the label does not decide which form of the row is used.
            .frame(minWidth: FlayerMetrics.homeCompactSearchMin, idealWidth: FlayerMetrics.homeCompactSearchMin, maxWidth: .infinity)
            .flayerLayoutProbe("home.top.field")
    }

    // MARK: Drawer

    /// The sidebar over the page, laid from the window's own corner over the whole window.
    @ViewBuilder private var sidebarDrawer: some View {
        if drawer.value, place.value.size.height > 0 {
            let width = HomeSidebar.width(textScale: textScale)
            RoomDrawer(width: width, close: { drawer.value = false }) {
                HomeSidebar(page: page, select: { close(then: selectPage, $0) }, openAction: { close(then: openAction, $0) },
                            openSettings: { close(then: { openSettings?() }, ()) }, width: width, cinemaEnabled: pages.contains(.cinema),
                            focusesFirstRow: true)
            }
            .frame(width: place.value.size.width, height: place.value.size.height)
            .offset(x: -place.value.origin.x, y: -place.value.origin.y)
            .flayerLayoutProbe("home.top.drawer")
            .transition(FlayerMotion.transition(.slide(-RoomMetrics.drawerSlide), reduceMotion: reduceMotion))
        }
    }

    /// A second click while the drawer fades away does nothing.
    private func close<Value>(then run: (Value) -> Void, _ value: Value) {
        guard drawer.value else { return }
        drawer.value = false
        run(value)
    }
}

/// The search field folding into its button and out again. Not in the compact row, which tries several forms of itself at once, and not with
/// Reduce Motion: each form then goes by its own name. Only the name changes: another branch here would build the field again when the
/// sidebar comes or goes, and whoever types in it would lose the caret and what an input method is composing.
private struct HomeSearchMorph: ViewModifier {
    let space: Namespace.ID
    let form: String?

    func body(content: Content) -> some View {
        content.matchedGeometryEffect(id: form ?? "search", in: space).transition(.opacity)
    }
}

/// The glass of the top row's round buttons. In the room `FlayerIconButton` draws it itself.
private struct HomeTopGlass: ViewModifier {
    @Environment(\.flayerFamily) private var family

    func body(content: Content) -> some View {
        if family == .room { content } else { content.roomGlass(in: Circle()) }
    }
}

/// Where a view stands in its window.
struct RoomWindowPlace: Equatable {
    /// The view's top left corner, from the window content's.
    var origin = CGPoint.zero
    var size = CGSize.zero
}

/// Reports where it stands in its window and how large the window's content is, now and whenever the window changes size.
struct RoomWindowReader: NSViewRepresentable {
    let changed: (RoomWindowPlace) -> Void

    func makeNSView(context: Context) -> ReaderView { ReaderView(changed: changed) }
    func updateNSView(_ view: ReaderView, context: Context) { view.changed = changed }

    final class ReaderView: NSView {
        var changed: (RoomWindowPlace) -> Void
        private var last = RoomWindowPlace()

        init(changed: @escaping (RoomWindowPlace) -> Void) {
            self.changed = changed
            super.init(frame: .zero)
        }

        required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

        override func hitTest(_ point: NSPoint) -> NSView? { nil }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            NotificationCenter.default.removeObserver(self)
            guard let window else { return }
            NotificationCenter.default.addObserver(self, selector: #selector(windowChanged), name: NSWindow.didResizeNotification, object: window)
            report()
        }

        override func layout() {
            super.layout()
            report()
        }

        @objc private func windowChanged(_ note: Notification) { report() }

        private func report() {
            guard let content = window?.contentView, content.bounds.height > 0 else { return }
            let corner = convert(NSPoint(x: bounds.minX, y: isFlipped ? bounds.minY : bounds.maxY), to: content)
            let place = RoomWindowPlace(origin: CGPoint(x: corner.x, y: content.isFlipped ? corner.y : content.bounds.height - corner.y), size: content.bounds.size)
            guard place != last else { return }
            last = place
            // Not inside the layout pass that asked.
            DispatchQueue.main.async { [weak self] in self?.changed(place) }
        }
    }
}

/// The share of the top bar the back pill of the drive browser's panel may take: its sticky title and play button keep the rest.
enum HomeBackBarGeometry {
    static let stickyShare: CGFloat = 0.4
}

/// (`frame(maxWidth:)` would make a flexible frame that takes the whole cap and centres a narrower child.)
struct FlayerWidthCap<Content: View>: View {
    let cap: CGFloat
    @ViewBuilder let content: Content

    var body: some View { CapLayout(cap: cap) { content } }

    private struct CapLayout: Layout {
        var cap: CGFloat

        private func offered(_ proposal: ProposedViewSize) -> ProposedViewSize {
            ProposedViewSize(width: proposal.width.map { min($0, cap) } ?? cap, height: proposal.height)
        }

        func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
            guard let child = subviews.first else { return .zero }
            let size = child.sizeThatFits(offered(proposal))
            return CGSize(width: min(size.width, cap), height: size.height)
        }

        func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
            guard let child = subviews.first else { return }
            child.place(at: CGPoint(x: bounds.minX, y: bounds.midY), anchor: .leading,
                        proposal: ProposedViewSize(width: min(bounds.width, cap), height: bounds.height))
        }
    }
}
