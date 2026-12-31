import AppKit
import SwiftUI

// The cinema's own controls, in line with the window's own buttons: the search field, the scan that is running, the filter and a menu
// with the rest (货架 and 海报墙, the sources, full browsing). Where the row is short the field is a magnifier until it is asked for.

/// Which form the controls take. The buttons keep their size; the field gives way first, then the words of the scan.
struct CinemaControlsForm: Equatable {
    /// 0 while the row has no field.
    var searchWidth: CGFloat = RoomMetrics.searchWidthCinema
    var compactScan = false
    /// The field is folded into a magnifier, or was opened from it.
    var isNarrow = false
    /// What the open field of a short row can push out: the filter comes back when it closes, 停止扫描 is then in the menu.
    var showsFilter = true
    var showsScan = true

    static let minimumSearch: CGFloat = 200
    /// The open field of a short row.
    static let minimumOpenSearch: CGFloat = 150

    /// `fixed`: the other controls and all gaps. `scan` and `scanIcon`: the scan capsule in its two forms, 0 without a scan. Nil: a field
    /// does not fit beside them.
    static func choose(available: CGFloat, fixed: CGFloat, scan: CGFloat, scanIcon: CGFloat) -> Self? {
        var form = Self()
        var room = available - fixed - scan
        if room < form.searchWidth, scan > 0 {
            form.compactScan = true
            room += scan - scanIcon
        }
        guard room >= minimumSearch else { return nil }
        form.searchWidth = min(form.searchWidth, floor(room))
        return form
    }

    /// `fixed`: what always stays (the back button, the magnifier or the button that closes the field, the menu). `filter` and `scan`: their
    /// widths with a gap, 0 for one the page does not have.
    static func narrow(available: CGFloat, fixed: CGFloat, filter: CGFloat, scan: CGFloat, isOpen: Bool) -> Self {
        var form = Self(searchWidth: 0, compactScan: true, isNarrow: true)
        var room = available - fixed - (isOpen ? minimumOpenSearch : 0)
        form.showsFilter = filter <= room
        if form.showsFilter { room -= filter }
        form.showsScan = scan <= room
        if form.showsScan { room -= scan }
        if isOpen { form.searchWidth = min(RoomMetrics.searchWidthCinema, minimumOpenSearch + max(floor(room), 0)) }
        return form
    }
}

/// Optional local layout probe. In the application neither a geometry reader nor a callback is installed.
typealias CinemaMeasurement = @MainActor (String, CGRect) -> Void

extension View {
    @MainActor @ViewBuilder func cinemaMeasure(_ key: String, report: CinemaMeasurement?) -> some View {
        if let report {
            background {
                GeometryReader { proxy in
                    let _ = report(key, proxy.frame(in: .global))
                    Color.clear.accessibilityHidden(true).allowsHitTesting(false)
                }
            }
        } else { self }
    }
}

@MainActor struct CinemaControls {
    let data: CinemaPageData
    @Binding var draft: String
    @Binding var searchExpanded: Bool
    let actions: CinemaPageActions
    let session: FlayerSession?
    let measurement: CinemaMeasurement?

    private var isLoading: Bool { data.phase == .loading }
    private var hasControls: Bool { data.showsControls || isLoading }
    /// On the wall the filter is the line of words under the title.
    private var hasFilterButton: Bool { hasControls && !data.showsGrid }
    private var scanText: String { FL("正在扫描 \(data.scanningCount) 个来源") }
    /// A short row shows the field once it was asked for, and as long as it holds a word.
    private var isFieldOpen: Bool { data.showsControls && (searchExpanded || !draft.isEmpty) }

    // MARK: Form

    /// Where the window's own row begins and ends on this page: the traffic lights and the mark at the left of a compact row, and the
    /// round buttons at its right (commands and, in a compact row, settings).
    static func edges(frame: RoomLayout.Frame, compact: Bool) -> (lead: CGFloat, trail: CGFloat) {
        let button = RoomMetrics.topButton + RoomMetrics.topBarGap
        return (compact ? FlayerMetrics.trafficLightClearance + button : frame.leadInContent, frame.margin + button * (compact ? 2 : 1))
    }

    func form(pageWidth: CGFloat, frame: RoomLayout.Frame, compact: Bool, textScale: CGFloat) -> CinemaControlsForm {
        let edges = Self.edges(frame: frame, compact: compact), gap = RoomMetrics.topBarGap, button = RoomMetrics.topButton + gap
        let available = pageWidth - edges.lead - edges.trail
        var fixed: CGFloat = 0
        if data.shelfPageTitle != nil { fixed += button }
        if !Self.menu(data, stopsScan: false, actions: actions).isEmpty { fixed += button }
        let filter = hasFilterButton ? button : 0
        let icon = data.showsScanIndicator ? 2 * RoomMetrics.searchPadding + 2 * FlayerSpace.lg + FlayerSpace.sm + gap : 0
        if !data.isNarrow {
            guard hasControls else { return CinemaControlsForm() }
            let words = FlayerFit.textWidth(Self.longestScanText(scanText), font: FlayerFit.nsFont(.roomCaption, scale: textScale))
            if let form = CinemaControlsForm.choose(available: available, fixed: fixed + filter + gap, scan: icon > 0 ? icon + ceil(words) + FlayerSpace.sm : 0,
                                                    scanIcon: icon) { return form }
        }
        return .narrow(available: available, fixed: fixed + (hasControls ? button : 0), filter: filter, scan: icon, isOpen: isFieldOpen)
    }

    /// The capsule counts up while it is on screen; it has room for large numbers from the start.
    private static func longestScanText(_ waiting: String) -> String {
        let counted = FL("已扫 \(88_888) 目录 · \(88_888) 影片")
        return counted.count > waiting.count ? counted : waiting
    }

    // MARK: The row

    /// In line with the window's buttons, in every width: the field is the same view through a page that changes under it, so what is
    /// being typed stays typed.
    func strip(_ form: CinemaControlsForm, frame: RoomLayout.Frame, compact: Bool) -> some View {
        let edges = Self.edges(frame: frame, compact: compact)
        return HStack(spacing: RoomMetrics.topBarGap) {
            back
            if form.isNarrow ? isFieldOpen : hasControls {
                field(form).frame(width: form.searchWidth)
                    .cinemaMeasure("field", report: measurement)
                    .flayerLayoutProbe("cinema.header.field")
                    .disabled(isLoading)
            }
            if form.isNarrow, isFieldOpen { closeSearch }
            Spacer(minLength: 0)
            if data.showsScanIndicator, form.showsScan { scan(compact: form.compactScan) }
            if form.isNarrow, hasControls, !isFieldOpen { magnifier }
            if hasFilterButton, form.showsFilter { filter.disabled(isLoading) }
            CinemaMoreButton(sections: Self.menu(data, stopsScan: !form.showsScan, actions: actions), summary: isLoading ? nil : data.summary.text)
                .cinemaMeasure("more", report: measurement)
        }
        .frame(height: RoomMetrics.topBarHeight)
        .cinemaMeasure("controls", report: measurement)
        .padding(.leading, edges.lead).padding(.trailing, edges.trail).padding(.top, RoomMetrics.topBarTop)
        .accessibilityElement(children: .contain)
        .focusSection()
    }

    // MARK: Pieces

    /// What the round button at the end of the row holds: how the films stand, where they come from, the page without a window around it.
    static func menu(_ data: CinemaPageData, stopsScan: Bool, actions: CinemaPageActions) -> [[HomeMenuAnchor.MenuItem]] {
        let isLoading = data.phase == .loading
        var sections: [[HomeMenuAnchor.MenuItem]] = []
        if data.showsSegment || isLoading {
            sections.append([(CinemaDisplayMode.shelves, FL("货架")), (.posterWall, FL("海报墙"))].map { mode, title in
                HomeMenuAnchor.MenuItem(title: title, isEnabled: !isLoading, isChecked: data.selectedMode == mode) { actions.selectMode(mode) }
            })
        }
        if case .failed = data.phase {} else {
            var sources = [HomeMenuAnchor.MenuItem(title: FL("管理来源")) { actions.manageSources() }]
            if stopsScan, data.showsScanIndicator { sources.append(HomeMenuAnchor.MenuItem(title: FL("停止扫描")) { actions.stopScan() }) }
            sections.append(sources)
        }
        if data.showsControls {
            sections.append([HomeMenuAnchor.MenuItem(title: data.isFullBrowse ? FL("退出全屏浏览") : FL("全屏浏览")) { actions.toggleFullBrowse() }])
        }
        return sections
    }

    @ViewBuilder private var back: some View {
        if data.shelfPageTitle != nil {
            FlayerIconButton(symbol: "chevron.left", label: FL("返回影院"), size: RoomMetrics.topButton, monochrome: true, action: actions.resetFilters)
                .cinemaMeasure("backShelf", report: measurement)
                .flayerLayoutProbe("cinema.header.shelfBack")
        }
    }

    private var magnifier: some View {
        FlayerIconButton(symbol: "magnifyingglass", label: FL("搜索影院"), size: RoomMetrics.topButton, monochrome: true) { searchExpanded = true }
            .cinemaMeasure("searchIcon", report: measurement)
            .flayerLayoutProbe("cinema.header.searchIcon")
            .disabled(isLoading)
    }

    private var closeSearch: some View {
        FlayerIconButton(symbol: "xmark", label: FL("关闭", context: "close"), size: RoomMetrics.topButton, monochrome: true) {
            draft = ""
            searchExpanded = false
        }
        .cinemaMeasure("closeSearch", report: measurement)
        .flayerLayoutProbe("cinema.header.closeSearch")
    }

    /// In a short row a word keeps the field open, also after it was deleted: only the button beside it or Escape folds it again.
    private func field(_ form: CinemaControlsForm) -> some View {
        FlayerField(placeholder: FL("搜索影院"), text: Binding(get: { draft }, set: { word in
            if form.isNarrow, !searchExpanded { searchExpanded = true }
            draft = word
        }), style: .search, autofocus: form.isNarrow && draft.isEmpty)
            .onKeyPress(.escape) {
                guard !FlayerInputOwnership.composingForCurrentEvent else { return .ignored }
                if !draft.isEmpty {
                    if form.isNarrow { searchExpanded = true }
                    draft = ""
                    return .handled
                }
                NSApp.keyWindow?.makeFirstResponder(nil)
                searchExpanded = false
                return .handled
            }
    }

    /// The whole capsule stops the scan.
    private func scan(compact: Bool) -> some View {
        let cinema = session?.hasCinemaLoaded == true ? session?.cinema : nil
        return Button(action: actions.stopScan) {
            HStack(spacing: FlayerSpace.sm) {
                CinemaScanSpinner(cinema: cinema, fallbackLabel: scanText)
                if !compact { CinemaScanProgressText(cinema: cinema, waiting: scanText).cinemaMeasure("scanText", report: measurement) }
                Image(systemName: "stop.fill").font(.flayerGlyph(FlayerGlyph.sm, weight: .semibold)).foregroundStyle(FlayerPalette.textPrimary)
                    .frame(width: FlayerSpace.lg).accessibilityHidden(true)
            }
            .padding(.horizontal, RoomMetrics.searchPadding)
            .frame(height: RoomMetrics.topBarHeight)
            .contentShape(Capsule())
            .roomGlass(in: Capsule())
        }
        .buttonStyle(FlayerPressStyle(focusShape: .capsule)).focusEffectDisabled()
        .fixedSize()
        .help(FL("停止扫描"))
        .accessibilityLabel(FL("停止扫描"))
        .accessibilityValue(scanText)
        .cinemaMeasure("scan", report: measurement).cinemaMeasure("stop", report: measurement)
    }

    private var filter: some View {
        let menu = data.filterMenu
        return Menu {
            CinemaFilterMenu(data: data, actions: actions)
        } label: {
            Image(systemName: "line.3.horizontal.decrease").font(.flayerGlyph(RoomMetrics.topButton * RoomMetrics.glyphShare, weight: .medium))
                .foregroundStyle(menu.activeCount > 0 ? AnyShapeStyle(FlayerPalette.mark) : AnyShapeStyle(FlayerPalette.textPrimary))
                .frame(width: RoomMetrics.topButton, height: RoomMetrics.topButton)
                .contentShape(Circle())
                .roomGlass(in: Circle())
        }
        .menuStyle(.button).menuIndicator(.hidden)
        .buttonStyle(FlayerPressStyle(focusShape: .circle)).focusEffectDisabled()
        .fixedSize()
        .help(menu.buttonTitle)
        .accessibilityLabel(FL("筛选"))
        .accessibilityValue(menu.spokenValue ?? "")
        .cinemaMeasure("filter", report: measurement)
    }
}

/// ⋯: the menu with what the row has no button for. The number of films is said here, because the shelves have no title of their own.
private struct CinemaMoreButton: View {
    let sections: [[HomeMenuAnchor.MenuItem]]
    let summary: String?
    @StateObject private var anchor = HomeMenuAnchor()

    var body: some View {
        if !sections.isEmpty {
            FlayerIconButton(symbol: "ellipsis", label: FL("更多选项"), size: RoomMetrics.topButton, monochrome: true) { anchor.popUp(sections: sections) }
                .background(HomeMenuAnchorView(anchor: anchor))
                .help(summary.map { FL("更多选项") + "\n" + $0 } ?? FL("更多选项"))
                .accessibilityValue(summary ?? "")
                .flayerLayoutProbe("cinema.header.more")
        }
    }
}

// MARK: - Filters

/// The pickers of the filter: together in the menu of the round button, one by one behind the words over the wall.
struct CinemaFilterPicker: View {
    enum Kind: CaseIterable { case category, genre, source, sort }

    let kind: Kind
    let data: CinemaPageData
    let actions: CinemaPageActions

    static func title(_ kind: Kind) -> String {
        switch kind {
        case .category: FL("分类")
        case .genre: FL("类型")
        case .source: FL("来源", context: "cinema")
        case .sort: FL("排序", context: "cinema")
        }
    }

    static func isOffered(_ kind: Kind, in menu: CinemaPageRules.FilterMenu) -> Bool {
        switch kind {
        case .category: !menu.categories.isEmpty
        case .genre: !menu.genres.isEmpty
        case .source: menu.showsSources
        case .sort: true
        }
    }

    /// What is chosen, in words; nil while nothing is.
    static func chosen(_ kind: Kind, in data: CinemaPageData) -> String? {
        switch kind {
        case .category: data.state.filter.category?.displayName
        case .genre: data.state.filter.genre.map(CinemaCategorizer.genreName)
        case .source: data.state.sourceFilterID.flatMap { id in data.sources.first { $0.id == id }?.name }
        case .sort: CinemaPageRules.sortTitle(data.state.filter.sortOrder)
        }
    }

    var body: some View {
        Group {
            switch kind {
            case .category:
                Picker(Self.title(kind), selection: Binding(get: { data.state.filter.category }, set: { actions.setCategory($0) })) {
                    Text(FL("全部")).tag(CinemaMediaCategory?.none)
                    ForEach(data.filterMenu.categories, id: \.self) { Text($0.displayName).tag(CinemaMediaCategory?.some($0)) }
                }
            case .genre:
                Picker(Self.title(kind), selection: Binding(get: { data.state.filter.genre }, set: { actions.setGenre($0) })) {
                    Text(FL("全部")).tag(CinemaGenre?.none)
                    ForEach(data.filterMenu.genres, id: \.self) { Text(CinemaCategorizer.genreName($0)).tag(CinemaGenre?.some($0)) }
                }
            case .source:
                Picker(Self.title(kind), selection: Binding(get: { data.state.sourceFilterID }, set: { actions.setSource($0) })) {
                    Text(FL("全部")).tag(String?.none)
                    ForEach(data.sources) { Text($0.name).tag(String?.some($0.id)) }
                }
            case .sort:
                Picker(Self.title(kind), selection: Binding(get: { data.state.filter.sortOrder }, set: { actions.setSort($0) })) {
                    ForEach(CinemaSortOrder.allCases, id: \.self) { Text(CinemaPageRules.sortTitle($0)).tag($0) }
                }
            }
        }
        .pickerStyle(.inline).labelsHidden()
    }
}

/// Everything the filter has, as one menu.
private struct CinemaFilterMenu: View {
    let data: CinemaPageData
    let actions: CinemaPageActions

    var body: some View {
        let menu = data.filterMenu
        ForEach([CinemaFilterPicker.Kind.category, .genre, .source].filter { CinemaFilterPicker.isOffered($0, in: menu) }, id: \.self) { kind in
            Menu(CinemaFilterPicker.title(kind)) { CinemaFilterPicker(kind: kind, data: data, actions: actions) }
        }
        Divider()
        Toggle(FL("只看我的片单"), isOn: Binding(get: { data.state.myListOnly }, set: { actions.setMyListOnly($0) }))
        Toggle(FL("只看未看过的"), isOn: Binding(get: { data.state.unwatchedOnly }, set: { actions.setUnwatchedOnly($0) }))
        Divider()
        Menu(CinemaFilterPicker.title(.sort)) { CinemaFilterPicker(kind: .sort, data: data, actions: actions) }
        Button(FL("重置筛选")) { actions.resetFilters() }.disabled(!menu.canReset)
    }
}

/// The line under the wall's title: each word opens its menu and says what is chosen; the two switches are words too.
struct CinemaFilterWords: View {
    let data: CinemaPageData
    let actions: CinemaPageActions
    var measurement: CinemaMeasurement?
    @Environment(\.flayerIncreaseContrast) private var increaseContrast

    static let gap: CGFloat = 24

    var body: some View {
        FlayerFlowLayout(spacing: Self.gap, lineSpacing: FlayerSpace.xs) {
            ForEach(CinemaFilterPicker.Kind.allCases.filter { CinemaFilterPicker.isOffered($0, in: data.filterMenu) }, id: \.self) { kind in
                let name = CinemaFilterPicker.title(kind), chosen = CinemaFilterPicker.chosen(kind, in: data)
                Menu {
                    CinemaFilterPicker(kind: kind, data: data, actions: actions)
                } label: {
                    word(chosen ?? name, isOn: kind == .sort ? data.state.filter.sortOrder != CinemaFilter().sortOrder : chosen != nil, opensMenu: true)
                }
                // Not the plain style of the switches beside it: under a menu that one is drawn with the system's plate.
                .menuStyle(.button).menuIndicator(.hidden)
                .buttonStyle(FlayerPressStyle(focusShape: .rounded(RoomMetrics.fieldRadius))).focusEffectDisabled()
                .fixedSize()
                .help(name)
                .accessibilityLabel(name)
                .accessibilityValue(chosen ?? FL("全部"))
            }
            toggle(FL("只看我的片单"), isOn: data.state.myListOnly, set: actions.setMyListOnly)
            toggle(FL("只看未看过的"), isOn: data.state.unwatchedOnly, set: actions.setUnwatchedOnly)
            // On the page of a shelf the round button in the top row already does this.
            if data.filterMenu.canReset, data.shelfPageTitle == nil {
                Button(action: actions.resetFilters) { word(FL("重置筛选"), isOn: true, opensMenu: false).underline() }
                    .buttonStyle(FlayerPlainButtonStyle(focusShape: .rounded(RoomMetrics.fieldRadius))).focusEffectDisabled()
                    .cinemaMeasure("reset", report: measurement)
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel(FL("筛选"))
        .accessibilityValue(data.filterMenu.spokenValue ?? "")
        .cinemaMeasure("words", report: measurement)
    }

    private func toggle(_ title: String, isOn: Bool, set: @escaping (Bool) -> Void) -> some View {
        Button { set(!isOn) } label: { word(title, isOn: isOn, opensMenu: false) }
            .buttonStyle(FlayerPlainButtonStyle(focusShape: .rounded(RoomMetrics.fieldRadius))).focusEffectDisabled()
            .accessibilityAddTraits(isOn ? .isSelected : [])
    }

    private func word(_ title: String, isOn: Bool, opensMenu: Bool) -> some View {
        HStack(spacing: FlayerSpace.gap) {
            Text(title).flayerFont(.roomButton).lineLimit(1)
            if opensMenu { Image(systemName: "chevron.down").font(.flayerGlyph(FlayerGlyph.sm, weight: .bold)).accessibilityHidden(true) }
        }
        .foregroundStyle(Color.white.opacity(RoomPalette.wordOpacity(selected: isOn, hovering: false, increasedContrast: increaseContrast)))
        .padding(.vertical, FlayerSpace.xs)
        .contentShape(Rectangle())
    }
}


// MARK: - Scan progress indicators

/// CoreAnimation-rotated ring replacing AppKit's `NSProgressIndicator` (`ProgressView`), which triggers continuous
/// 60 Hz `NSHostingView.layout()` invalidation inside `ScrollView` on macOS. Observes `cinema.scanProgress` in
/// isolation so progress ticks never re-evaluate `CinemaPageBody` or diff the catalog.
struct CinemaScanSpinner: View {
    let cinema: CinemaService?
    let fallbackLabel: String

    @Environment(\.flayerReduceMotion) private var reduceMotion
    @Environment(\.flayerSnapshot) private var snapshot
    @StateObject private var rotating = FlayerLocal(false)

    private var animates: Bool { !reduceMotion && snapshot == nil }

    private var label: String {
        guard let cinema else { return fallbackLabel }
        let totals = cinema.scanProgress.values.reduce(into: (folders: 0, videos: 0)) { acc, item in
            acc.folders += item.foldersScanned
            acc.videos += item.videosFound
        }
        guard totals.folders > 0 || totals.videos > 0 else { return fallbackLabel }
        return FL("正在扫描（已查 \(totals.folders) 目录 · \(totals.videos) 影片）")
    }

    var body: some View {
        let spoken = label
        ZStack {
            Circle()
                .stroke(FlayerPalette.textSecondary.opacity(0.24), lineWidth: FlayerMetrics.vodBusySpinnerLine)
            Circle()
                .trim(from: 0, to: FlayerMetrics.vodBusySpinnerArc)
                .stroke(FlayerPalette.textSecondary, style: StrokeStyle(lineWidth: FlayerMetrics.vodBusySpinnerLine, lineCap: .round))
                .rotationEffect(.degrees(rotating.value ? 270 : -90))
        }
        .frame(width: FlayerMetrics.vodBusySpinnerSize, height: FlayerMetrics.vodBusySpinnerSize)
        .frame(width: FlayerSpace.lg, height: FlayerSpace.lg)
        .help(spoken)
        .accessibilityLabel(spoken)
        .accessibilityAddTraits(.updatesFrequently)
        .onAppear {
            guard animates, !rotating.value else { return }
            withAnimation(.linear(duration: 0.9).repeatForever(autoreverses: false)) {
                rotating.value = true
            }
        }
        .onChange(of: animates) { _, now in
            if now {
                rotating.value = false
                withAnimation(.linear(duration: 0.9).repeatForever(autoreverses: false)) {
                    rotating.value = true
                }
            } else {
                var tx = Transaction()
                tx.disablesAnimations = true
                withTransaction(tx) { rotating.value = false }
            }
        }
    }
}

/// What the scan has seen so far, in its capsule. It follows the service by itself, so that a count never redraws the page.
struct CinemaScanProgressText: View {
    let cinema: CinemaService?
    /// Before the first folder is through.
    let waiting: String

    private var text: String {
        let totals = (cinema?.scanProgress ?? [:]).values.reduce(into: (folders: 0, videos: 0)) { acc, item in
            acc.folders += item.foldersScanned
            acc.videos += item.videosFound
        }
        guard totals.folders > 0 || totals.videos > 0 else { return waiting }
        return FL("已扫 \(totals.folders) 目录 · \(totals.videos) 影片")
    }

    var body: some View {
        Text(text).flayerFont(.roomCaption).monospacedDigit().foregroundStyle(FlayerPalette.textPrimary).lineLimit(1).fixedSize()
            .accessibilityHidden(true)
    }
}

// MARK: - A menu in the form of a pill

/// A capsule that opens a menu: the drive browser's 添加… in the cinema's header. The label is what a screen reader says; `value` is
/// what it adds (the number of filters, the sort order).
struct CinemaMenuPill<Content: View>: View {
    let title: String
    let symbol: String
    let label: String
    var value: String?
    /// The size of a dialog's buttons instead of the compact one of a header.
    var isRegular = false
    @ViewBuilder let content: () -> Content
    @Environment(\.flayerFamily) private var family

    /// On the ground a dialog's buttons are glass and as tall as those of a page.
    private var isHero: Bool { isRegular && family == .room }

    var body: some View {
        Menu {
            content()
        } label: {
            HStack(spacing: FlayerMetrics.capsuleGap) {
                Image(systemName: symbol).font(.flayerGlyph(FlayerMetrics.capsuleGlyph, weight: .semibold)).accessibilityHidden(true)
                if isRegular { Text(title).flayerFont(.cardTitle).lineLimit(1) } else { Text(title).flayerFont(.cardCaption, emphasized: true).lineLimit(1) }
                if isRegular {
                    Image(systemName: "chevron.up.chevron.down")
                        .font(.flayerGlyph(FlayerMetrics.popupChevron, weight: .semibold))
                        .foregroundStyle(FlayerPalette.textTertiary)
                        .accessibilityHidden(true)
                }
            }
            .foregroundStyle(FlayerPalette.textPrimary)
            .padding(.horizontal, isHero ? RoomMetrics.heroPadding : isRegular ? FlayerMetrics.capsulePadding : FlayerMetrics.chipPadding)
            .frame(minHeight: isHero ? RoomMetrics.heroButton : isRegular ? FlayerMetrics.capsuleHeight : FlayerMetrics.chipHeight)
            .modifier(CinemaMenuPillSurface(isGlass: isHero))
            .contentShape(Capsule())
        }
        .menuStyle(.button).menuIndicator(.hidden)
        .buttonStyle(FlayerPressStyle(focusShape: .capsule)).focusEffectDisabled()
        .fixedSize()
        .help(label)
        .accessibilityLabel(label)
        .accessibilityValue(value ?? "")
    }
}

private struct CinemaMenuPillSurface: ViewModifier {
    let isGlass: Bool

    @ViewBuilder func body(content: Content) -> some View {
        if isGlass { content.roomGlass(in: Capsule()) } else { content.background(Capsule().fill(FlayerPalette.selectedFill)) }
    }
}
