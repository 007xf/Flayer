import SwiftUI

/// The two pages the sidebar switches between.
enum HomePage: Hashable { case home, recents, drives }

/// The opening actions of the home screen, in the order the sidebar lists them: the sidebar carries all four, the narrow top row
/// carries the same four as icon buttons, and the first three are also cards (see `HomeView.card(for:)`).
enum HomeOpenAction: String, CaseIterable {
    case open, url, live, nas

    var symbol: String {
        switch self {
        case .open: return "folder"
        case .url: return "link"
        case .live: return "dot.radiowaves.left.and.right"
        case .nas: return "server.rack"
        }
    }

    /// The sidebar label: an ellipsis where the action opens a panel or a sheet.
    var title: String {
        switch self {
        case .open: return FL("文件或文件夹…")
        case .url: return FL("网址…")
        case .live: return FL("直播")
        case .nas: return FL("NAS 与媒体库")
        }
    }

    /// The card's title and caption (the cards exist for the first three actions).
    var card: (title: String, caption: String)? {
        switch self {
        case .open: return (FL("打开文件或文件夹"), FL("选中文件夹就播放整个文件夹"))
        case .url: return (FL("粘贴网址"), FL("视频页、直播间或分享文字都可以"))
        case .live: return (FL("看直播"), FL("在直播浏览器里挑一个平台"))
        case .nas: return nil
        }
    }

    static let cards: [HomeOpenAction] = [.open, .url, .live]

    @MainActor func run(session: FlayerSession) {
        switch self {
        case .open: session.presentOpenMediaPanel()
        case .url: session.presentURL()
        case .live: LiveBrowserWindowController.show(session: session)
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

    /// Every entry's text, in the order they are listed.
    static func entryTitles() -> [String] {
        [FL("首页"), FL("最近播放")] + HomeOpenAction.allCases.map(\.title) + [FL("设置")]
    }

    /// The row's own insets: the sidebar's padding, the row's padding, the icon and the gap after it.
    static let rowChrome = FlayerMetrics.homeSidebarPadding * 2 + FlayerSpace.control * 2 + FlayerMetrics.sidebarRowGlyph + FlayerSpace.control
        + FlayerSpace.md  // slack: CJK text is drawn a little wider than it measures

    /// The sidebar is as wide as its widest entry (the selected, bold weight counts) in the language in use, within today's width
    /// and 264 pt (G6); a longer entry wraps onto a second line.
    static func width(titles: [String] = entryTitles(), textScale: CGFloat = 1) -> CGFloat {
        FlayerFit.sidebarWidth(labels: titles, font: FlayerFit.nsFont(.rowLabel, scale: textScale, emphasized: true),
                               minimum: FlayerMetrics.homeSidebarWidth, maximum: FlayerFit.SidebarMaximum.home, chrome: rowChrome)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HomeBrandRow()
            VStack(spacing: FlayerMetrics.homeSidebarRowGap) {
                HomeSidebarRow(symbol: "house", title: FL("首页"), isSelected: page == .home) { select(.home) }
                HomeSidebarRow(symbol: "clock", title: FL("最近播放"), isSelected: page == .recents) { select(.recents) }
            }
            Text(FL("打开"))
                .flayerFont(.eyebrow).foregroundStyle(FlayerPalette.textTertiary)
                .padding(.horizontal, FlayerSpace.control)
                .padding(.top, FlayerMetrics.homeSidebarGroupTop).padding(.bottom, FlayerMetrics.homeSidebarGroupBottom)
                .accessibilityAddTraits(.isHeader)
            VStack(spacing: FlayerMetrics.homeSidebarRowGap) {
                ForEach(HomeOpenAction.allCases, id: \.rawValue) { action in
                    HomeSidebarRow(symbol: action.symbol, title: action.title, isSelected: action == .nas && page == .drives) { openAction(action) }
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
    let openPalette: () -> Void
    let openAction: (HomeOpenAction) -> Void
    /// On a title's page: the back pill, and once the card's buttons have scrolled away the title and a compact play button.
    var detail: DetailBar?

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
                HStack(spacing: FlayerSpace.md) { search }
            }
        }
        .padding(.horizontal, compact ? FlayerSpace.md : FlayerMetrics.homeMargin)
        .frame(height: FlayerMetrics.homeTopRowHeight)
        .frame(maxWidth: .infinity)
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

    private func backPill(_ detail: DetailBar) -> some View {
        FlayerPillButton(title: detail.backTitle, symbol: "chevron.left", style: .secondary, size: .compact, action: detail.back)
            .accessibilityLabel(detail.backLabel)
    }

    private func playPill(_ play: DetailBar.Play) -> some View {
        FlayerPillButton(title: play.title, symbol: "play.fill", style: .prominent, size: .compact, isEnabled: play.isEnabled, action: play.action)
    }

    /// The wide row of a title page: the back pill, the search field in the middle; scrolled, the title after the pill and the search
    /// field's icon and the play button at the trailing end.
    private func detailRow(_ detail: DetailBar) -> some View {
        ZStack {
            if detail.stickyTitle == nil { search.frame(maxWidth: .infinity, alignment: .center) }
            HStack(spacing: FlayerSpace.md) {
                backPill(detail)
                if let title = detail.stickyTitle {
                    Text(title).flayerFont(.cardTitle).foregroundStyle(FlayerPalette.textPrimary).lineLimit(1).truncationMode(.tail)
                        .transition(FlayerMotion.transition(.fade, reduceMotion: reduceMotion))
                }
                Spacer(minLength: 0)
                if let play = detail.play {
                    searchIcon
                    playPill(play)
                }
            }
        }
    }

    private func compactRow(_ form: CompactForm) -> some View {
        // The last form, with the pop-up for the pages, also takes tighter gaps: it is the one that has to fit whatever the language.
        HStack(spacing: form == .iconAndMenu ? FlayerSpace.sm : FlayerSpace.md) {
            if let detail {
                backPill(detail).padding(.leading, FlayerMetrics.trafficLightClearance - FlayerSpace.md)
            } else {
                FlayerBrandImage(size: FlayerMetrics.homeCompactMark)
                    .accessibilityHidden(true)
                    .padding(.leading, FlayerMetrics.trafficLightClearance - FlayerSpace.md)
            }
            if form == .fieldAndSwitch { search } else { Spacer(minLength: 0); searchIcon }
            if let play = detail?.play { playPill(play) }
            if form == .iconAndMenu { pageMenu } else { switchSlot }
            HStack(spacing: FlayerSpace.xxs) {
                ForEach(HomeOpenAction.allCases, id: \.rawValue) { action in
                    FlayerIconButton(symbol: action.symbol, label: action.title.replacingOccurrences(of: "…", with: ""),
                                     size: FlayerMetrics.homeCompactButton) { openAction(action) }
                }
            }
        }
    }

    /// 首页 / 最近播放 as the design system's compact segmented control. Each segment is a button that Tab reaches and Space presses;
    /// VoiceOver hears its label and, on the chosen one, "selected".
    private var pageSwitch: some View {
        FlayerSegmented(selection: Binding(get: { page }, set: selectPage),
                        items: [FlayerSegmentItem(value: HomePage.home, title: FL("首页")), FlayerSegmentItem(value: HomePage.recents, title: FL("最近播放"))],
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
            Color.clear.frame(width: Self.switchWidth(titles: [FL("首页"), FL("最近播放")], textScale: textScale), height: 1)
            pageSwitch
        }
    }

    /// The same two pages as a pop-up menu (same binding, same label), when the switch does not fit.
    private var pageMenu: some View {
        FlayerChoiceMenu(label: FL("首页"), selection: Binding(get: { page }, set: selectPage),
                         items: [(HomePage.home, FL("首页")), (HomePage.recents, FL("最近播放"))])
    }

    /// The search field's collapsed form: the magnifier as an icon button that opens the command palette.
    private var searchIcon: some View {
        FlayerIconButton(symbol: "magnifyingglass", label: FL("搜索或输入命令"), size: FlayerMetrics.homeCompactButton, action: openPalette)
            .help(FL("命令面板"))
            .accessibilityHint(FL("打开命令面板"))
    }

    private var search: some View {
        Button(action: openPalette) {
            HStack(spacing: FlayerSpace.sm) {
                Image(systemName: "magnifyingglass").font(.flayerGlyph(FlayerGlyph.sm, weight: .medium))
                Text(FL("搜索或输入命令")).flayerFont(.callout).lineLimit(1)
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
        .help(FL("命令面板"))
        .accessibilityLabel(FL("搜索或输入命令"))
        .accessibilityHint(FL("打开命令面板"))
    }
}
