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

/// The width of the column of categories in the language in use (rule G6): as wide as its widest name, between the two limits. The upper one
/// grows with the text, and no single word is ever broken for it. Pure, so a test can check it for every language.
enum FlayerSettingsSidebarMetrics {
    static func width(titles: [String] = FlayerSettingsPage.all.map(\.title), textScale: CGFloat = 1) -> CGFloat {
        let font = FlayerFit.nsFont(.roomCategory, scale: textScale), chrome = RoomMetrics.beamLead * 2
        let words = titles.flatMap { $0.split(whereSeparator: \.isWhitespace).map(String.init) }
        let longestWord = words.map { FlayerFit.textWidth($0, font: font) }.max() ?? 0
        return FlayerFit.sidebarWidth(labels: titles, font: font, minimum: FlayerMetrics.settingsColumnWidth,
                                      maximum: max(FlayerMetrics.settingsColumnMaxWidth * max(textScale, 1), ceil(longestWord + chrome)), chrome: chrome)
    }
}

/// One category: a word in the column. The band of light behind it is the list's (`roomBeamRow`).
struct SettingsSidebarRow: View {
    let title: String
    var isSelected = false
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Text(title)
                .flayerFont(.roomCategory)
                .foregroundStyle(isSelected ? FlayerPalette.textPrimary : FlayerPalette.textSecondary)
                .multilineTextAlignment(.leading)
                // As many lines as the name needs: at the normal size that is two at most, in large text it may be three.
                .fixedSize(horizontal: false, vertical: true)
                .padding(.horizontal, RoomMetrics.beamLead)
                .padding(.vertical, FlayerSpace.xs)
                .frame(maxWidth: .infinity, minHeight: FlayerMetrics.settingsCategoryRow, alignment: .leading)
                .contentShape(Rectangle())
        }
        .buttonStyle(FlayerPlainButtonStyle(focusShape: .rounded(RoomMetrics.beamRadius))).focusEffectDisabled()
        .help(title)
        .accessibilityLabel(title)
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }
}

/// The categories of the settings: a column of words, or in a narrow window one pop-up. The search keeps the matching of
/// `FlayerSettingsPage.matching`; the arrow keys, Home and End move the selection while the list has the keyboard focus; the list is one
/// accessibility group whose rows carry the selected state.
struct FlayerSettingsSidebar: View {
    @Bindable var state: FlayerSettingsState
    var isPopup = false
    var matchPages: (String, FlayerSettingsSearchScope) -> [FlayerSettingsPage] = FlayerSettingsPage.matching(_:scope:)
    @FocusState private var listFocused: Bool
    @StateObject private var scopeObserver: FlayerSettingsSearchScopeObserver
    @Environment(\.flayerReduceMotion) private var reduceMotion

    init(state: FlayerSettingsState,
         scopeObserver: FlayerSettingsSearchScopeObserver? = nil,
         isPopup: Bool = false,
         matchPages: @escaping (String, FlayerSettingsSearchScope) -> [FlayerSettingsPage] = FlayerSettingsPage.matching(_:scope:)) {
        self.state = state
        self.isPopup = isPopup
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
        Group {
            if isPopup {
                popup(pages: pages)
            } else if pages.isEmpty {
                nothing.padding(.top, FlayerMetrics.settingsColumnTop).padding(.leading, RoomMetrics.beamLead)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            } else {
                list(pages: pages)
            }
        }
        .onAppear { scopeObserver.attach(to: state.session.attachedPreferences ?? FlayerPreferencesStore.shared) }
        .onDisappear { scopeObserver.stop() }
    }

    private var nothing: some View {
        Text(FL("没有匹配的设置")).flayerFont(.roomCaption).foregroundStyle(FlayerPalette.textSecondary).fixedSize(horizontal: false, vertical: true)
    }

    private func popup(pages: [FlayerSettingsPage]) -> some View {
        HStack(spacing: FlayerSpace.md) {
            // A page that the search hides is still the one shown below, so it stays in the list.
            let listed = pages.contains(state.selection) ? pages : [state.selection] + pages
            FlayerSegmentPopup(label: FL("设置"), selection: $state.selection, items: listed.map { ($0, $0.title) }, form: .compact)
                .accessibilityAddTraits(.isHeader)
                .flayerLayoutProbe("settings.popup")
            if pages.isEmpty { nothing }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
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

    private func listContent(pages: [FlayerSettingsPage]) -> some View {
        FlayerScrollView {
            RoomBeamList(selection: state.selection) {
                ForEach(pages, id: \.self) { page in
                    SettingsSidebarRow(title: page.title, isSelected: page == state.selection) { state.selection = page }
                        .focusable(false)
                        .id(page)
                        // Without an action of its own: the arrows choose here, they do not only move the focus.
                        .roomBeamRow(page)
                        .overlay { FlayerFocusRing(shape: .rounded(RoomMetrics.beamRadius), isFocused: listFocused && page == state.selection) }
                }
            }
            .accessibilityElement(children: .contain)
            .accessibilityLabel(FL("设置"))
        }
        .contentMargins(.top, FlayerMetrics.settingsColumnTop, for: .scrollContent)
        .contentMargins(.bottom, FlayerSpace.lg, for: .scrollContent)
        .modifier(RoomScrollEdge())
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
