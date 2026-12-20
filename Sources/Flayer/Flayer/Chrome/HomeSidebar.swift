import SwiftUI

/// The pages of the home column: 首页, 最近播放 and (while the cinema is on) 影院 form the sidebar's page group; the drive browser and
/// 影视 are pages too, reached through the opening actions.
enum HomePage: Hashable { case home, recents, drives, vod, cinema }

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
        }
    }

    var symbol: String {
        switch self {
        case .home: return "house"
        case .recents: return "clock"
        case .cinema: return "popcorn"
        case .vod: return "film.stack"
        case .drives: return "server.rack"
        }
    }

    /// The text of the back pill of a title page opened from this page, and its spoken label. Only the pages that push a title route
    /// have one.
    var backTitle: String? {
        switch self {
        case .home: return FL("首页")
        case .recents: return FL("最近播放")
        case .cinema: return FL("影院")
        case .vod, .drives: return nil
        }
    }

    var backLabel: String? {
        switch self {
        case .home: return FL("返回首页")
        case .recents: return FL("返回最近播放")
        case .cinema: return FL("返回影院")
        case .vod, .drives: return nil
        }
    }
}

/// The opening actions of the home screen, in the order the sidebar lists them: the sidebar carries all four, the narrow top row
/// carries the same four as icon buttons, and the first three are also cards (see `HomeView.card(for:)`).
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
        case .live: return (FL("看直播"), FL("在直播浏览器里挑一个平台"))
        case .vod, .nas: return nil
        }
    }

    static let cards: [HomeOpenAction] = [.open, .url, .live]

    @MainActor func run(session: FlayerSession) {
        switch self {
        case .open: session.presentOpenMediaPanel()
        case .url: session.presentURL()
        case .live: LiveBrowserWindowController.show(session: session)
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

/// The sidebar: window buttons, the brand row, the two pages, the opening actions under their group label, and the settings
/// entry pinned at the bottom.
struct HomeSidebar: View {
    let page: HomePage
    let select: (HomePage) -> Void
    let openAction: (HomeOpenAction) -> Void
    let openSettings: () -> Void
    /// The width the language needs (`HomeSidebar.width(textScale:)`); today's 208 pt when every entry fits in it (G6).
    var width: CGFloat = FlayerMetrics.homeSidebarWidth
    /// 影院 has a row of the page group while it is on.
    var cinemaEnabled: Bool = FlayerPreferencesStore.shared.value.allowsLocal(.cinema)

    /// Every entry's text, in the order they are listed.
    /// `cinemaEnabled` nil = what the preferences say now.
    @MainActor static func entryTitles(cinemaEnabled: Bool? = nil) -> [String] {
        HomePage.pageGroup(cinemaEnabled: cinemaEnabled ?? FlayerPreferencesStore.shared.value.allowsLocal(.cinema)).map(\.title) + HomeOpenAction.shown.map(\.title) + [FL("设置")]
    }

    /// The row's own insets: the sidebar's padding, the row's padding, the icon and the gap after it.
    static let rowChrome = FlayerMetrics.homeSidebarPadding * 2 + FlayerSpace.control * 2 + FlayerMetrics.sidebarRowGlyph + FlayerSpace.control
        + FlayerSpace.md  // slack: CJK text is drawn a little wider than it measures

    /// The sidebar is as wide as its widest entry (the selected, bold weight counts) in the language in use, within today's width
    /// and 264 pt (G6); a longer entry wraps onto a second line.
    @MainActor static func width(titles: [String]? = nil, textScale: CGFloat = 1) -> CGFloat {
        let titles = titles ?? entryTitles()
        return FlayerFit.sidebarWidth(labels: titles, font: FlayerFit.nsFont(.rowLabel, scale: textScale, emphasized: true),
                               minimum: FlayerMetrics.homeSidebarWidth, maximum: FlayerFit.SidebarMaximum.home, chrome: rowChrome)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HomeBrandRow()
            VStack(spacing: FlayerMetrics.homeSidebarRowGap) {
                ForEach(HomePage.pageGroup(cinemaEnabled: cinemaEnabled), id: \.self) { entry in
                    HomeSidebarRow(symbol: entry.symbol, title: entry.title, isSelected: page == entry) { select(entry) }
                }
            }
            Text(FL("打开"))
                .flayerFont(.eyebrow).foregroundStyle(FlayerPalette.textTertiary)
                .padding(.horizontal, FlayerSpace.control)
                .padding(.top, FlayerMetrics.homeSidebarGroupTop).padding(.bottom, FlayerMetrics.homeSidebarGroupBottom)
                .accessibilityAddTraits(.isHeader)
            VStack(spacing: FlayerMetrics.homeSidebarRowGap) {
                ForEach(HomeOpenAction.shown, id: \.rawValue) { action in
                    HomeSidebarRow(symbol: action.symbol, title: action.title, isSelected: action.page == page) { openAction(action) }
                }
            }
            Spacer(minLength: FlayerSpace.lg)
            HomeSidebarRow(symbol: "gearshape", title: FL("设置"), action: openSettings)
        }
        .padding(.horizontal, FlayerMetrics.homeSidebarPadding)
        .padding(.top, FlayerMetrics.homeSidebarTopInset)
        .padding(.bottom, FlayerSpace.md)
        .frame(width: width)
        .frame(maxHeight: .infinity)
        .background(FlayerSidebarBackground())
        .overlay(alignment: .trailing) { Rectangle().fill(FlayerPalette.hairline).frame(width: FlayerMetrics.outlineWidth).ignoresSafeArea(.container, edges: .top) }
        .accessibilityElement(children: .contain)
    }
}

/// A sidebar row of the home screen: `FlayerSidebarRow` with the entry's text allowed a second line (tail truncation after that,
/// the full text as tooltip, G6) instead of being cut on one. The design system's row is not changed; this one draws the same row
/// (glyph, 10 pt gaps, 34 pt minimum height, 8 % selected fill, hover fill).
struct HomeSidebarRow: View {
    let symbol: String
    let title: String
    var isSelected = false
    let action: () -> Void

    @StateObject private var hovering = FlayerLocal(false)
    @Environment(\.flayerHoverOverride) private var hoverOverride
    @Environment(\.flayerReduceMotion) private var reduceMotion

    private var isHovering: Bool { hoverOverride ?? hovering.value }
    private var shape: RoundedRectangle { RoundedRectangle(cornerRadius: FlayerRadius.control, style: .continuous) }

    var body: some View {
        Button(action: action) {
            HStack(spacing: FlayerSpace.control) {
                Image(systemName: symbol)
                    .font(.flayerGlyph(FlayerMetrics.sidebarRowSymbolSize))
                    .foregroundStyle(isSelected ? AnyShapeStyle(FlayerPalette.accent) : AnyShapeStyle(FlayerPalette.textSecondary))
                    .frame(width: FlayerMetrics.sidebarRowGlyph, height: FlayerMetrics.sidebarRowGlyph)
                    .accessibilityHidden(true)
                FlayerSidebarEntryText(text: title, style: .rowLabel, emphasized: isSelected)
                    .foregroundStyle(FlayerPalette.textPrimary)
                Spacer(minLength: 0)
            }
            .padding(.horizontal, FlayerSpace.control)
            .padding(.vertical, FlayerSpace.xs)
            .frame(maxWidth: .infinity, minHeight: FlayerMetrics.sidebarRowHeight, alignment: .leading)
            .background(shape.fill(isSelected ? AnyShapeStyle(FlayerPalette.selectedFill) : (isHovering ? AnyShapeStyle(FlayerPalette.quietFill) : AnyShapeStyle(Color.clear))))
            .contentShape(shape)
        }
        .buttonStyle(FlayerPlainButtonStyle(focusShape: .rounded(FlayerRadius.control))).focusEffectDisabled()
        .onHover { hovering.value = $0 }
        .animation(FlayerMotion.adaptive(FlayerMotion.quick, reduceMotion: reduceMotion), value: isHovering)
        .accessibilityLabel(title)
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }
}

/// The mark at 40 pt and the wordmark at the height of 27 pt type, 6 pt apart; 20 pt above and 18 pt below.
struct HomeBrandRow: View {
    var body: some View {
        HStack(spacing: FlayerMetrics.sidebarBrandGap) {
            FlayerBrandImage(size: FlayerMetrics.sidebarBrandMark)
            FlayerWordmark(cut: .small, capHeight: FlayerWordmark.capHeight(typeSize: FlayerMetrics.sidebarWordmarkType, cut: .small))
        }
        .padding(.horizontal, FlayerSpace.gap)
        .padding(.top, FlayerMetrics.sidebarBrandTop)
        .padding(.bottom, FlayerMetrics.sidebarBrandBottom)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Flayer")
    }
}

// MARK: - Materials

/// The system material behind the sidebar and behind the top row once the content has scrolled under it (the opaque panel colour
/// under Reduce Transparency, a flat tint in offscreen snapshots, which cannot capture materials).
struct HomeMaterial: ViewModifier {
    enum Kind { case sidebar, topBar }
    let kind: Kind
    @Environment(\.flayerReduceTransparency) private var reduceTransparency
    @Environment(\.flayerSnapshot) private var snapshot

    @ViewBuilder
    func body(content: Content) -> some View {
        if reduceTransparency {
            content.background(kind == .sidebar ? FlayerPalette.Surface.panel : FlayerPalette.Surface.background)
        } else if snapshot?.standInGlass == true {
            content.background(kind == .sidebar ? FlayerSnapshotContext.sidebarTint : FlayerSnapshotContext.topBarTint)
        } else {
            content.background(kind == .sidebar ? Material.regularMaterial : Material.bar)
        }
    }
}

// MARK: - Top row

private struct FlayerShowSidebarKey: EnvironmentKey {
    static let defaultValue: (@MainActor () -> Void)? = nil
}

extension EnvironmentValues {
    /// Set by the home screen while the compact top row should carry the button that shows the sidebar again (`HomeLayout.showsSidebarButton`);
    /// nil everywhere else, so every page's top row follows without its caller passing anything.
    var flayerShowSidebar: (@MainActor () -> Void)? {
        get { self[FlayerShowSidebarKey.self] }
        set { self[FlayerShowSidebarKey.self] = newValue }
    }
}

/// The 52 pt row in line with the window buttons: the search field centred (it opens the command palette). In a narrow window
/// the row also carries the mark and the four opening actions as icon buttons. Once the content has scrolled under it the row
/// gains a hairline and the surface material.
struct HomeTopRow: View {
    let compact: Bool
    let scrolled: Bool
    /// The page shown and the way to change it: in the compact row (no sidebar) a two-segment switch carries what the sidebar does.
    let page: HomePage
    let selectPage: (HomePage) -> Void
    @Environment(\.flayerReduceMotion) private var reduceMotion
    @Environment(\.flayerIncreaseContrast) private var increaseContrast
    @Environment(\.flayerTextScale) private var textScale
    @Environment(\.flayerShowSidebar) private var showSidebar
    let openSearch: () -> Void
    let openPalette: () -> Void
    let openAction: (HomeOpenAction) -> Void
    /// On a title's page: the back pill, and once the card's buttons have scrolled away the title and a compact play button.
    var detail: DetailBar?
    /// The pages of the compact row's switch (or pop-up): the page group of the sidebar. The default is what the preferences say now, so
    /// that the callers of the row need not pass it.
    var pages: [HomePage] = HomePage.pageGroup(cinemaEnabled: FlayerPreferencesStore.shared.value.allowsLocal(.cinema))
    /// The row's content width, measured; 0 until the first layout pass, when no cap applies.
    @StateObject private var rowWidthBox = FlayerLocal<CGFloat>(0)
    private var rowWidth: CGFloat { rowWidthBox.value }

    struct DetailBar {
        struct Play {
            var title: String
            var isEnabled: Bool
            var action: () -> Void
        }

        /// The visible text of the back pill (the page the title page was opened from) and its spoken label.
        var backTitle: String
        var backLabel: String
        var back: () -> Void
        /// Set while the card's own buttons are scrolled away.
        var stickyTitle: String?
        var play: Play?
    }

    /// How the compact row is drawn: the search field gives way first (it becomes the search icon button, which opens the same
    /// command palette), then the 首页 / 最近播放 switch becomes a pop-up menu (P3). The icon buttons always stay.
    enum CompactForm: Equatable { case fieldAndSwitch, iconAndSwitch, iconAndMenu }

    var body: some View {
        Group {
            if compact {
                ViewThatFits(in: .horizontal) {
                    compactRow(.fieldAndSwitch)
                    compactRow(.iconAndSwitch)
                    compactRow(.iconAndMenu)
                }
            } else if let detail {
                detailRow(detail)
            } else {
                ZStack {
                    search
                    HStack(spacing: FlayerSpace.sm) {
                        Spacer(minLength: 0)
                        paletteIcon
                    }
                }
            }
        }
        .padding(.horizontal, compact ? FlayerSpace.md : FlayerMetrics.homeMargin)
        .frame(height: FlayerMetrics.homeTopRowHeight)
        .frame(maxWidth: .infinity)
        .onGeometryChange(for: CGFloat.self, of: { [inset = compact ? FlayerSpace.md : FlayerMetrics.homeMargin] in max($0.size.width - 2 * inset, 0) }, action: { rowWidthBox.value = $0 })
        .background {
            if scrolled {
                Color.clear.modifier(HomeMaterial(kind: .topBar))
                    .overlay(FlayerPalette.Surface.background.opacity(FlayerMetrics.homeTopRowScrimOpacity))
                    .transition(FlayerMotion.transition(.fade, reduceMotion: reduceMotion))
                    .ignoresSafeArea(.container, edges: .top)
            }
        }
        .overlay(alignment: .bottom) {
            if scrolled { Rectangle().fill(FlayerPalette.hairline).frame(height: FlayerMetrics.outlineWidth).transition(FlayerMotion.transition(.fade, reduceMotion: reduceMotion)) }
        }
    }

    /// The back pill, never wider than `cap`: a long name is cut in the middle (a folder's identifying tail, "… 4K", stays), the full
    /// name is in the tooltip and the spoken label.
    @ViewBuilder private func backPill(_ detail: DetailBar, cap: CGFloat?) -> some View {
        let pill = FlayerPillButton(title: detail.backTitle, symbol: "chevron.left", style: .secondary, size: .compact,
                                    truncationMode: .middle, action: detail.back)
        Group {
            if let cap { FlayerWidthCap(cap: cap) { pill } } else { pill }
        }
        .help(detail.backTitle)
        .accessibilityLabel(detail.backLabel)
    }

    private var pillMin: CGFloat { HomeBackBarGeometry.pillMin(textScale: textScale) }

    private func playPill(_ play: DetailBar.Play) -> some View {
        FlayerPillButton(title: play.title, symbol: "play.fill", style: .prominent, size: .compact, isEnabled: play.isEnabled, action: play.action)
    }

    /// The wide row of a title page: the back pill, the search field in the middle; scrolled, the title after the pill and the search
    /// field's icon and the play button at the trailing end.
    private func detailRow(_ detail: DetailBar) -> some View {
        let width = rowWidth
        let sticky = detail.stickyTitle != nil
        let bar = HomeBackBarGeometry.wide(rowWidth: width, pillMin: pillMin, sticky: sticky)
        return ZStack {
            if !sticky, bar.showsSearch { search.frame(maxWidth: bar.searchWidth ?? .infinity).frame(maxWidth: .infinity, alignment: .center) }
            HStack(spacing: FlayerSpace.md) {
                backPill(detail, cap: bar.pillCap)
                if let title = detail.stickyTitle {
                    Text(title).flayerFont(.cardTitle).foregroundStyle(FlayerPalette.textPrimary).lineLimit(1).truncationMode(.tail)
                        .transition(FlayerMotion.transition(.fade, reduceMotion: reduceMotion))
                }
                Spacer(minLength: 0)
                if let play = detail.play {
                    searchIcon
                    paletteIcon
                    playPill(play)
                } else if !sticky, !bar.showsSearch {
                    searchIcon
                    paletteIcon
                } else if !sticky {
                    paletteIcon
                }
            }
        }
    }

    /// When the sidebar was hidden by hand, let the slot (not the capped field) fill the space between the two groups.
    /// The compact row already has a horizontal inset of FlayerSpace.md. Keep that inset on the right in the narrow forms.
    static func compactLayout<Leading: View, Field: View, Trailing: View>(
        _ form: CompactForm, showsSidebarButton: Bool,
        @ViewBuilder leading: () -> Leading, @ViewBuilder field: () -> Field, @ViewBuilder trailing: () -> Trailing
    ) -> some View {
        let wide = showsSidebarButton && form == .fieldAndSwitch
        return HStack(spacing: form == .iconAndMenu ? FlayerSpace.sm : FlayerSpace.md) {
            leading()
            if wide { field().frame(maxWidth: .infinity) } else if form == .fieldAndSwitch { field() } else { Spacer(minLength: 0) }
            trailing()
        }
        .padding(.leading, FlayerMetrics.trafficLightClearance - FlayerSpace.md)
        .padding(.trailing, wide ? FlayerMetrics.homeMargin - FlayerSpace.md : 0)
    }

    private func compactRow(_ form: CompactForm) -> some View {
        Self.compactLayout(form, showsSidebarButton: showSidebar != nil) {
            if let showSidebar {
                FlayerIconButton(symbol: "sidebar.leading", label: FL("显示侧栏"), size: FlayerMetrics.homeCompactButton, action: showSidebar)
                    .help(FL("显示侧栏"))
            }
            if let detail {
                backPill(detail, cap: HomeBackBarGeometry.compactCap(rowWidth: rowWidth, pillMin: pillMin))
            } else {
                FlayerBrandImage(size: FlayerMetrics.homeCompactMark)
                    .accessibilityHidden(true)
            }
        } field: {
            search
        } trailing: {
            if form != .fieldAndSwitch { searchIcon }
            paletteIcon
            if let play = detail?.play { playPill(play) }
            if form == .iconAndMenu { pageMenu } else { switchSlot }
            HStack(spacing: FlayerSpace.xxs) {
                ForEach(HomeOpenAction.shown, id: \.rawValue) { action in
                    FlayerIconButton(symbol: action.symbol, label: action.title.replacingOccurrences(of: "…", with: ""),
                                     size: FlayerMetrics.homeCompactButton) { openAction(action) }
                }
            }
        }
    }

    /// 首页 / 最近播放 (and 影院 while it is on) as the design system's compact segmented control. Each segment is a button that Tab
    /// reaches and Space presses; VoiceOver hears its label and, on the chosen one, "selected".
    private var pageSwitch: some View {
        FlayerSegmented(selection: Binding(get: { page }, set: selectPage),
                        items: pages.map { FlayerSegmentItem(value: $0, title: $0.title) },
                        compact: true)
            .fixedSize(horizontal: true, vertical: false)
    }

    /// The least width of the compact switch: each segment's text with the control's padding, the gaps and the plate.
    static func switchWidth(titles: [String], textScale: CGFloat) -> CGFloat {
        let font = FlayerFit.nsFont(.caption, scale: textScale)
        let segments = titles.map { FlayerFit.textWidth($0, font: font) + FlayerSpace.sm * 2 }.reduce(0, +)
        return ceil(segments + FlayerSpace.xxs * CGFloat(max(titles.count - 1, 0)) + FlayerSpace.xxs * 2)
    }

    /// The switch with a floor under its width: what the two segments need side by side, so that the row's choice (switch or menu)
    /// is made on the width the switch really takes.
    private var switchSlot: some View {
        ZStack(alignment: .leading) {
            Color.clear.frame(width: Self.switchWidth(titles: pages.map(\.title), textScale: textScale), height: 1)
            pageSwitch
        }
    }

    /// The same pages as a pop-up menu (same binding, same label), when the switch does not fit.
    private var pageMenu: some View {
        FlayerChoiceMenu(label: FL("首页"), selection: Binding(get: { page }, set: selectPage), items: Self.pageMenuItems(page: page, pages: pages))
    }

    /// The pop-up's rows: the pages of the switch. On the drive page (NAS 与媒体库) and on the 影视 page the selected page has a row
    /// too, so that the menu names it (it showed the raw value `drives` or `vod` before). The 影视 row exists only while the 影视
    /// master switch is on, like its entry in the sidebar.
    @MainActor static func pageMenuItems(page: HomePage, vodEnabled: Bool? = nil, pages: [HomePage]? = nil) -> [(HomePage, String)] {
        let vodEnabled = vodEnabled ?? FlayerPreferencesStore.shared.value.vodEnabled
        let pages = pages ?? HomePage.pageGroup(cinemaEnabled: FlayerPreferencesStore.shared.value.allowsLocal(.cinema))
        var items = pages.map { ($0, $0.title) }
        if page == .drives { items.append((HomePage.drives, FL("NAS 与媒体库"))) }
        if page == .vod, vodEnabled { items.append((HomePage.vod, HomeOpenAction.vod.title)) }
        return items
    }

    /// The search field's collapsed form: the magnifier as an icon button that opens unified media search.
    private var searchIcon: some View {
        FlayerIconButton(symbol: "magnifyingglass", label: FL("搜索影视"), size: FlayerMetrics.homeCompactButton, action: openSearch)
            .help(FL("搜索影视"))
            .accessibilityHint(FL("打开影视搜索"))
    }

    /// Lightweight trailing trigger for the Command Palette (⌘K).
    private var paletteIcon: some View {
        FlayerIconButton(symbol: "command", label: FL("命令面板"), size: FlayerMetrics.homeCompactButton, action: openPalette)
            .help(FL("⌘K 命令面板"))
            .accessibilityHint(FL("打开命令面板"))
    }

    private var search: some View {
        Button(action: openSearch) {
            HStack(spacing: FlayerSpace.sm) {
                Image(systemName: "magnifyingglass").font(.flayerGlyph(FlayerGlyph.sm, weight: .medium))
                Text(FL("搜索影视")).flayerFont(.callout).lineLimit(1)
                Spacer(minLength: 0)
            }
            .foregroundStyle(FlayerPalette.textTertiary)
            .padding(.horizontal, FlayerSpace.control)
            .frame(height: FlayerMetrics.homeSearchHeight)
            .frame(maxWidth: FlayerMetrics.homeSearchWidth)
            .background(RoundedRectangle(cornerRadius: FlayerMetrics.homeSearchRadius, style: .continuous).fill(FlayerPalette.quietFill))
            // Under Increase Contrast the field is outlined: a 5 % fill alone is not an edge.
            .overlay { if increaseContrast { RoundedRectangle(cornerRadius: FlayerMetrics.homeSearchRadius, style: .continuous).strokeBorder(FlayerPalette.hairlineStrong, lineWidth: FlayerMetrics.outlineWidth) } }
            .contentShape(RoundedRectangle(cornerRadius: FlayerMetrics.homeSearchRadius, style: .continuous))
        }
        .buttonStyle(FlayerPressStyle(focusShape: .rounded(FlayerMetrics.homeSearchRadius))).focusEffectDisabled()
        .frame(minWidth: FlayerMetrics.homeCompactSearchMin)
        .help(FL("搜索影视"))
        .accessibilityLabel(FL("搜索影视"))
        .accessibilityHint(FL("打开影视搜索"))
    }
}

/// How wide the back pill may be in the top row of a title page, so that it never meets the search field (or the icon that replaces it).
/// The pill shrinks first, down to `pillMin` (the chevron, the padding and four glyphs); only then does the search field shrink from
/// its 420 pt, centred, down to `homeCompactSearchMin`; below that the field gives way to the search icon button. With the title
/// shown after the pill (the page scrolled) and in a bar without a search field, the pill takes at most 40 % of the row.
enum HomeBackBarGeometry {
    static let gap = FlayerSpace.md
    static let stickyShare: CGFloat = 0.4

    struct Wide: Equatable {
        /// nil: no cap (the row has not been measured).
        var pillCap: CGFloat?
        /// nil: the field keeps its own width (at most 420 pt).
        var searchWidth: CGFloat?
        var showsSearch: Bool
    }

    /// The least width of the pill: the chevron, the padding and four glyphs of the pill's text.
    static func pillMin(textScale: CGFloat) -> CGFloat {
        // The pill draws its label emphasised; the sample is four glyphs and the ellipsis the middle truncation puts in.
        let font = FlayerFit.nsFont(.cardCaption, scale: textScale, emphasized: true)
        let sample = "雾港的回…"  // l10n-ignore: a measuring sample, never shown
        return ceil(FlayerMetrics.chipPadding * 2 + FlayerMetrics.capsuleGlyph + FlayerMetrics.capsuleGap + FlayerFit.textWidth(sample, font: font))
    }

    static func wide(rowWidth: CGFloat, pillMin: CGFloat, sticky: Bool, searchWidth ideal: CGFloat = FlayerMetrics.homeSearchWidth) -> Wide {
        guard rowWidth > 0 else { return Wide(pillCap: nil, searchWidth: nil, showsSearch: !sticky) }
        if sticky { return Wide(pillCap: rowWidth * stickyShare, searchWidth: nil, showsSearch: false) }
        let search = min(ideal, rowWidth - 2 * (pillMin + gap))
        guard search >= FlayerMetrics.homeCompactSearchMin else {
            // No room for the field: the icon button takes its place at the trailing end.
            return Wide(pillCap: max(pillMin, rowWidth - gap - FlayerMetrics.homeCompactButton), searchWidth: nil, showsSearch: false)
        }
        return Wide(pillCap: max(pillMin, (rowWidth - search) / 2 - gap), searchWidth: search, showsSearch: true)
    }

    /// The cap in the compact row, against the field's least width.
    static func compactCap(rowWidth: CGFloat, pillMin: CGFloat) -> CGFloat? {
        guard rowWidth > 0 else { return nil }
        return max(pillMin, (rowWidth - FlayerMetrics.homeCompactSearchMin) / 2 - gap)
    }
}

/// Limits a view's width without widening it: the child is offered at most `cap`, reports its own size, and sits at the leading edge.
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
