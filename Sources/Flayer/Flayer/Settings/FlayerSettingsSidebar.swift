import AppKit
import SwiftUI

/// How the arrow keys move the selection of the settings sidebar. Pure: it works on the pages that the search currently
/// shows, in their order, and stops at the first and last row (the way the palette does) instead of wrapping.
enum FlayerSettingsSidebarNavigation {
    enum Move: Equatable { case previous, next, first, last }

    /// The page to select after `move`, or nil when no page is listed. A current page that is not listed (the search hid it)
    /// is treated as "before the first" for forward moves and "after the last" for backward moves.
    static func target(from current: FlayerSettingsPage?, in pages: [FlayerSettingsPage], move: Move) -> FlayerSettingsPage? {
        guard !pages.isEmpty else { return nil }
        let index = current.flatMap { pages.firstIndex(of: $0) }
        switch move {
        case .first: return pages.first
        case .last: return pages.last
        case .next: return index.map { pages[min($0 + 1, pages.count - 1)] } ?? pages.first
        case .previous: return index.map { pages[max($0 - 1, 0)] } ?? pages.last
        }
    }

    /// The move a key press stands for; nil for keys the sidebar does not use.
    static func move(for key: KeyEquivalent) -> Move? {
        switch key {
        case .upArrow: return .previous
        case .downArrow: return .next
        case .home: return .first
        case .end: return .last
        default: return nil
        }
    }
}

extension FlayerSettingsSidebarNavigation {
    /// The row the list must scroll into view for the current selection: the selected page when the search lists it, else nil
    /// (a selected page the search hides has no row to show). Asked whenever the selection (a click, an arrow key, a search
    /// result, `show(pane:)`) or the listed pages change, and once when the list appears.
    static func scrollTarget(selection: FlayerSettingsPage?, in pages: [FlayerSettingsPage]) -> FlayerSettingsPage? {
        guard let selection, pages.contains(selection) else { return nil }
        return selection
    }
}

/// The width of the settings sidebar in the language in use (rule G6): as wide as its widest entry, between today's width (220)
/// and 300 (D13). Pure, so a test can check it for every language.
enum FlayerSettingsSidebarMetrics {
    /// Everything around an entry's text: the list's side insets, the row's padding, the symbol and the gap after it, and a few
    /// points so that a title does not wrap on a rounding difference (CJK faces measure a little narrower than they are drawn).
    static var chrome: CGFloat {
        FlayerMetrics.settingsSidebarInset * 2 + FlayerSpace.control * 2 + FlayerMetrics.sidebarRowGlyph + FlayerSpace.control + 16
    }

    /// The font the selected (widest) entry is drawn in.
    static var font: NSFont { FlayerFit.nsFont(.rowLabel, emphasized: true) }

    /// The ideal width, and the smallest and largest the column may take. Narrow languages keep the old 200-220 and may grow to 300; a language
    /// whose longest entry needs more gets a column that wide and no narrower.
    static func columnWidths(titles: [String]) -> (min: CGFloat, ideal: CGFloat, max: CGFloat) {
        let ideal = FlayerFit.sidebarWidth(labels: titles, font: font, minimum: FlayerMetrics.settingsSidebarIdealWidth,
                                           maximum: FlayerFit.SidebarMaximum.settings, chrome: chrome)
        let minimum = ideal > FlayerMetrics.settingsSidebarIdealWidth ? ideal : FlayerMetrics.settingsSidebarMinWidth
        return (minimum, ideal, max(ideal, FlayerMetrics.settingsSidebarMaxWidth))
    }

    /// The widths for the pages of the sidebar in the language in use.
    static var current: (min: CGFloat, ideal: CGFloat, max: CGFloat) { columnWidths(titles: FlayerSettingsPage.all.map(\.title)) }
}

/// A sidebar entry of the settings window: the design system's sidebar row, with an entry that is still too long for the widest
/// column taking a second line before its tail is cut (G6), the full title as tooltip.
struct SettingsSidebarRow: View {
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
                FlayerSidebarEntryText(text: title, emphasized: isSelected)
                    .foregroundStyle(FlayerPalette.textPrimary)
                Spacer(minLength: 0)
            }
            .padding(.horizontal, FlayerSpace.control)
            .padding(.vertical, FlayerSpace.xs)
            .frame(maxWidth: .infinity, minHeight: FlayerMetrics.sidebarRowHeight, alignment: .leading)
            .background(shape.fill(fill))
            .contentShape(shape)
        }
        .buttonStyle(FlayerPlainButtonStyle(focusShape: .rounded(FlayerRadius.control))).focusEffectDisabled()
        .onHover { hovering.value = $0 }
        .animation(FlayerMotion.adaptive(FlayerMotion.quick, reduceMotion: reduceMotion), value: isHovering)
        .accessibilityLabel(title)
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }

    private var fill: AnyShapeStyle {
        if isSelected { return AnyShapeStyle(FlayerPalette.selectedFill) }
        return isHovering ? AnyShapeStyle(FlayerPalette.quietFill) : AnyShapeStyle(Color.clear)
    }
}

/// The settings window's own sidebar: the shared compact search field above a scrolling list of `FlayerSidebarRow`s. The
/// search keeps the matching of `FlayerSettingsPage.matching`; the arrow keys, Home and End move the selection while the list
/// has the keyboard focus; the list is one accessibility group whose rows carry the selected state.
struct FlayerSettingsSidebar: View {
    @Bindable var state: FlayerSettingsState
    var matchPages: (String, FlayerSettingsSearchScope) -> [FlayerSettingsPage] = FlayerSettingsPage.matching(_:scope:)
    @FocusState private var listFocused: Bool
    /// True while the list is scrolled away from its top: the rows then fade out under the search field instead of being cut.
    @StateObject private var scrolled = FlayerLocal(false)
    @StateObject private var scopeObserver: FlayerSettingsSearchScopeObserver
    private var scrolledFromTop: Bool { scrolled.value }
    @Environment(\.flayerReduceMotion) private var reduceMotion

    init(state: FlayerSettingsState,
         scopeObserver: FlayerSettingsSearchScopeObserver? = nil,
         matchPages: @escaping (String, FlayerSettingsSearchScope) -> [FlayerSettingsPage] = FlayerSettingsPage.matching(_:scope:)) {
        self.state = state
        self.matchPages = matchPages
        if let scopeObserver {
            _scopeObserver = StateObject(wrappedValue: scopeObserver)
        } else {
            let store = state.session.attachedPreferences ?? FlayerPreferencesStore.shared
            // Compute initial scope here (outside SwiftUI `body` observation tracking) so `body` never registers a dependency on `store.value`.
            let initial = FlayerSettingsSearchScope(store.value)
            _scopeObserver = StateObject(wrappedValue: FlayerSettingsSearchScopeObserver(store: store, initialScope: initial))
        }
    }

    var body: some View {
        let pages = matchPages(state.search, scopeObserver.scope)
        VStack(spacing: 0) {
            FlayerField(placeholder: FL("搜索设置"), text: $state.search, style: .search)
                .padding(.horizontal, FlayerMetrics.settingsSidebarInset)
                .padding(.vertical, FlayerSpace.sm)
            if pages.isEmpty {
                FlayerEmptyState(symbol: "magnifyingglass", title: FL("没有匹配的设置"))
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                list(pages: pages)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .onAppear { scopeObserver.attach(to: state.session.attachedPreferences ?? FlayerPreferencesStore.shared) }
        .onDisappear { scopeObserver.stop() }
    }

    private func list(pages: [FlayerSettingsPage]) -> some View {
        ScrollViewReader { proxy in
            listContent(pages: pages)
                .onAppear { reveal(pages: pages, animated: false) { proxy.scrollTo($0) } }
                .onChange(of: state.selection) { reveal(pages: pages, animated: true) { proxy.scrollTo($0) } }
                .onChange(of: pages) { reveal(pages: pages, animated: false) { proxy.scrollTo($0) } }
        }
    }

    /// Scrolls the selected row into view (the least movement: it stays where it is when it is already visible).
    private func reveal(pages: [FlayerSettingsPage], animated: Bool, scrollTo: @escaping (FlayerSettingsPage) -> Void) {
        guard let target = FlayerSettingsSidebarNavigation.scrollTarget(selection: state.selection, in: pages) else { return }
        // After the layout of this change, so that a row that has just appeared can be found.
        DispatchQueue.main.async {
            if animated { withAnimation(FlayerMotion.adaptive(FlayerMotion.quick, reduceMotion: reduceMotion)) { scrollTo(target) } } else { scrollTo(target) }
        }
    }

    /// Opaque everywhere; once the list is scrolled, the top edge fades over a few points so a row passing under the search field
    /// is not cut off in the middle of its text.
    private var topFade: some View {
        VStack(spacing: 0) {
            LinearGradient(colors: [.black.opacity(scrolledFromTop ? 0 : 1), .black], startPoint: .top, endPoint: .bottom)
                .frame(height: FlayerMetrics.settingsSidebarFadeHeight)
            Color.black
        }
        .animation(FlayerMotion.adaptive(FlayerMotion.quick, reduceMotion: reduceMotion), value: scrolledFromTop)
    }

    private func listContent(pages: [FlayerSettingsPage]) -> some View {
        FlayerScrollView {
            VStack(spacing: FlayerMetrics.settingsSidebarRowGap) {
                ForEach(pages, id: \.self) { page in
                    SettingsSidebarRow(symbol: page.symbol, title: page.title, isSelected: page == state.selection) { state.selection = page }
                        .focusable(false)
                        .id(page)
                        .overlay { FlayerFocusRing(shape: .rounded(FlayerRadius.control), isFocused: listFocused && page == state.selection) }
                }
            }
            .padding(.horizontal, FlayerMetrics.settingsSidebarInset)
            .padding(.bottom, FlayerSpace.md)
            .accessibilityElement(children: .contain)
            .accessibilityLabel(FL("设置"))
        }
        .onScrollGeometryChange(for: Bool.self) { $0.contentOffset.y > FlayerMetrics.settingsSidebarFadeHeight / 2 } action: { _, new in
            if scrolled.value != new { scrolled.value = new }
        }
        .mask(alignment: .top) { topFade }
        .focusable()
        .focused($listFocused)
        .focusEffectDisabled()
        .onKeyPress(keys: [.upArrow, .downArrow, .home, .end], phases: [.down, .repeat]) { press in
            guard let move = FlayerSettingsSidebarNavigation.move(for: press.key),
                  let target = FlayerSettingsSidebarNavigation.target(from: state.selection, in: pages, move: move) else { return .ignored }
            state.selection = target
            return .handled
        }
    }
}
