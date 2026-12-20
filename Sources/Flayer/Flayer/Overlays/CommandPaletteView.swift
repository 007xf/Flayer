import SwiftUI

/// Searchable index over the backend command catalog: Chinese, pinyin initials and English as ever, plus the title and
/// path as the language in use shows them (rule L6), compared without regard to case, diacritics or character width.
@MainActor
final class CommandPaletteIndex {
    struct Item: Identifiable {
        let entry: FlayerCommandEntry
        let haystack: String
        let initials: String
        /// The path and title in the language in use, folded by `FlayerL10n.searchKey`. Empty in Chinese and English, whose
        /// text the haystack already holds.
        var localized = ""
        var localizedTitle = ""
        var id: FlayerCommandID { entry.id }
    }

    /// Everything the built items depend on: the listed entries, the interface language and the key bindings (their shortcuts are
    /// part of what is searched and shown). A change of any of them builds the index again.
    struct CacheKey: Equatable {
        let count: Int
        let language: FlayerL10n.Language
        let bindingsRevision: Int
    }

    static var cache: [Item]?
    static var cacheKey: CacheKey?
    /// How many times the index was built (tests check that a change is not served from the cache).
    private(set) static var buildCount = 0

    /// The searchable items: every listed command (implemented or partial, see `FlayerCommandListing`) that has
    /// a title. Commands that are planned or do not apply to macOS are not part of the index at all.
    static func items(for entries: [FlayerCommandEntry], actionKey: (FlayerCommandEntry) -> String? = { _ in nil }) -> [Item] {
        let listed = collapsingSameAction(FlayerCommandListing.listed(entries).filter { !FlayerCommandText.title($0.titleZH).trimmingCharacters(in: .whitespaces).isEmpty },
                                          actionKey: actionKey)
        let key = CacheKey(count: listed.count, language: FlayerL10n.current, bindingsRevision: FlayerKeyBindings.shared.revision)
        if let cache, cacheKey == key { return cache }
        let showsOtherLanguage = ![.zhHans, .en].contains(FlayerL10n.current)
        let built = listed.map { entry -> Item in
            let zh = (entry.path + [entry.titleZH]).joined(separator: " ")
            let pinyin = latin(zh)
            let syllables = pinyin.split(separator: " ")
            let initials = syllables.compactMap(\.first).map(String.init).joined()
            let haystack = [zh, entry.titleEN, pinyin.replacingOccurrences(of: " ", with: ""), entry.defaultShortcut ?? ""]
                .joined(separator: " ").lowercased()
            var item = Item(entry: entry, haystack: haystack, initials: initials.lowercased())
            if showsOtherLanguage {
                item.localizedTitle = FlayerL10n.searchKey(FlayerCommandText.title(entry))
                item.localized = FlayerL10n.searchKey((FlayerCommandText.path(entry) + [FlayerCommandText.title(entry)]).joined(separator: " "))
            }
            return item
        }
        cache = built
        cacheKey = key
        buildCount += 1
        return built
    }

    /// The catalogue repeats a menu entry where the classic player's menus did (打开文件… sits in the popup menu and in its
    /// 打开 submenu, both running the same action). The palette lists such an entry once, the first in catalogue order.
    static func collapsingSameAction(_ entries: [FlayerCommandEntry], actionKey: (FlayerCommandEntry) -> String?) -> [FlayerCommandEntry] {
        var seen = Set<String>()
        return entries.filter { entry in
            guard let key = actionKey(entry) else { return true }
            return seen.insert(entry.titleZH + "\u{1F}" + key).inserted
        }
    }

    private static func latin(_ text: String) -> String {
        let mutable = NSMutableString(string: text) as CFMutableString
        CFStringTransform(mutable, nil, kCFStringTransformToLatin, false)
        CFStringTransform(mutable, nil, kCFStringTransformStripDiacritics, false)
        return (mutable as String).lowercased()
    }

    static func search(_ query: String, in items: [Item], recent: [String]) -> [Item] {
        let q = query.trimmingCharacters(in: .whitespaces).lowercased()
        guard !q.isEmpty else {
            // Without a query nothing destructive is offered first: recents, then the other listed commands (implemented or partial, both usable).
            let recents = recent.compactMap { id in items.first { $0.id.rawValue == id } }
            let destructive = ["close", "exit", "quit", "stop", "delete", "shutdown", "remove", "clear"]
            let rest = items.filter { item in
                guard !recents.contains(where: { $0.id == item.id }) else { return false }
                let english = item.entry.titleEN.lowercased()
                return !destructive.contains { english.contains($0) }
            }
            return Array((recents + rest).prefix(40))
        }
        let terms = q.split(separator: " ").map(String.init)
        let folded = terms.map(FlayerL10n.searchKey)
        return items
            .filter { item in
                zip(terms, folded).allSatisfy { term, key in
                    item.haystack.contains(term) || item.initials.contains(term) || (!item.localized.isEmpty && item.localized.contains(key))
                }
            }
            .sorted { score($0, q) > score($1, q) }
            .prefix(60)
            .map { $0 }
    }

    private static func score(_ item: Item, _ q: String) -> Int {
        var s = 0
        if item.entry.titleZH.lowercased().hasPrefix(q) || item.entry.titleEN.lowercased().hasPrefix(q) { s += 10 }
        if item.initials.hasPrefix(q) { s += 6 }
        if !item.localizedTitle.isEmpty, item.localizedTitle.hasPrefix(FlayerL10n.searchKey(q)) { s += 10 }
        return s
    }
}

private final class PaletteState: ObservableObject {
    @Published var query = ""
    @Published var selection = 0
    /// Return only runs a command after the user typed or moved the selection.
    @Published var navigated = false
}

struct CommandPaletteView: View {
    let session: FlayerSession
    @StateObject private var state = PaletteState()
    @FocusState private var focused: Bool
    @AppStorage("flayer.palette.recent") private var recentRaw = ""

    var body: some View {
        let items = CommandPaletteIndex.items(for: session.commandEntries, actionKey: session.commandActionKey)
        let results = CommandPaletteIndex.search(state.query, in: items, recent: recentRaw.split(separator: "|").map(String.init))
        VStack(spacing: 0) {
            searchRow(results: results, total: items.count)
            Divider().overlay(FlayerPalette.hairline)
            resultList(results)
        }
        .frame(minWidth: FlayerMetrics.paletteMinWidth, idealWidth: FlayerMetrics.paletteWidth, maxWidth: FlayerMetrics.paletteWidth)
        .flayerGlass(.chrome, cornerRadius: FlayerRadius.panel, reading: true)
        .flayerShadow(.popover)
        .padding(.horizontal, FlayerSpace.lg)
        // The search field takes focus with the first frame: no timed delay, which races a slow first layout.
        .defaultFocus($focused, true)
        .onAppear { focused = true }
    }

    /// The count beside the search field: the number of results while a query is typed, the total of commands when it is empty.
    static func shownCount(query: String, resultCount: Int, total: Int) -> Int {
        query.trimmingCharacters(in: .whitespaces).isEmpty ? total : resultCount
    }

    private func searchRow(results: [CommandPaletteIndex.Item], total: Int) -> some View {
        HStack(spacing: FlayerSpace.control) {
            Image(systemName: "magnifyingglass").flayerFont(size: FlayerMetrics.overlaySearchGlyph, weight: .medium).foregroundStyle(FlayerPalette.textTertiary)
            TextField(FL("搜索全部功能"), text: $state.query)
                .textFieldStyle(.plain)
                .flayerFont(size: FlayerMetrics.overlaySearchText, weight: .regular)
                .foregroundStyle(FlayerPalette.textPrimary)
                .focused($focused)
                .onSubmit {
                    guard !FlayerInputOwnership.composingForCurrentEvent else { return }
                    guard !state.query.trimmingCharacters(in: .whitespaces).isEmpty || state.navigated else { return }
                    run(results)
                }
                .onKeyPress(.downArrow) {
                    guard !FlayerInputOwnership.composingForCurrentEvent else { return .ignored }
                    state.selection = min(state.selection + 1, max(results.count - 1, 0)); state.navigated = true; return .handled
                }
                .onKeyPress(.upArrow) {
                    guard !FlayerInputOwnership.composingForCurrentEvent else { return .ignored }
                    state.selection = max(state.selection - 1, 0); state.navigated = true; return .handled
                }
                .onKeyPress(.escape) {
                    guard !FlayerInputOwnership.composingForCurrentEvent else { return .ignored }
                    session.ui.overlay = .none; return .handled
                }
                // ⌘↩ runs the command and keeps the palette open for the next one.
                .onKeyPress(.return, phases: .down) { press in
                    guard !FlayerInputOwnership.composingForCurrentEvent, press.modifiers.contains(.command) else { return .ignored }
                    run(results, keepOpen: true)
                    return .handled
                }
                .onChange(of: state.query) { state.selection = 0; state.navigated = false }
            let shown = Self.shownCount(query: state.query, resultCount: results.count, total: total)
            Text(FL("\(shown) 项")).flayerFont(.cardCaption).foregroundStyle(FlayerPalette.textTertiary)
        }
        .padding(.horizontal, FlayerSpace.lg)
        .frame(minHeight: FlayerMetrics.paletteSearchHeight)
    }

    private func resultList(_ results: [CommandPaletteIndex.Item]) -> some View {
        ScrollViewReader { proxy in
            FlayerScrollView {
                // Search is bounded to sixty rows. Keep their identity tied
                // to the command, never the changing rank in the results.
                VStack(spacing: FlayerSpace.xxs) {
                    ForEach(Array(results.enumerated()), id: \.element.id) { index, item in
                        PaletteRow(item: item.entry, state: paletteState(item.id),
                                   isSelected: index == state.selection) {
                            state.selection = index
                            run(results)
                        }
                        .id(item.id)
                    }
                    if results.isEmpty {
                        FlayerEmptyState(symbol: "magnifyingglass", title: FL("没有找到“\(state.query)”"), minHeight: FlayerMetrics.paletteEmptyHeight)
                    }
                }
                .padding(FlayerSpace.gap)
            }
            .frame(maxHeight: FlayerMetrics.paletteListMaxHeight)
            .onChange(of: state.selection) {
                guard results.indices.contains(state.selection) else { return }
                proxy.scrollTo(results[state.selection].id, anchor: .center)
            }
        }
    }

    private func paletteState(_ id: FlayerCommandID) -> FlayerCommandState {
        var state = session.controller.state(of: id)
        if let checked = session.frontendChecked(id) { state.isChecked = checked }
        return state
    }

    private func run(_ results: [CommandPaletteIndex.Item], keepOpen: Bool = false) {
        guard results.indices.contains(state.selection) else { return }
        let item = results[state.selection]
        guard session.controller.state(of: item.id).isEnabled else { NSSound.beep(); return }
        var recent = recentRaw.split(separator: "|").map(String.init).filter { $0 != item.id.rawValue }
        recent.insert(item.id.rawValue, at: 0)
        recentRaw = recent.prefix(12).joined(separator: "|")
        if !keepOpen { session.ui.overlay = .none }
        session.perform(item.id)
    }
}

/// One command on a single line, 34 high: its symbol, its title and a check mark when the command is on, and at the trailing end its
/// path and alias in the caption style (one line, cut at the end). Commands that cannot run right now (no media, for instance) stay
/// listed and are dimmed, with the reason in that detail.
struct PaletteRow: View {
    let item: FlayerCommandEntry
    let state: FlayerCommandState
    let isSelected: Bool
    let action: () -> Void
    @StateObject private var hovering = FlayerLocal(false)

    var body: some View {
        Button(action: action) {
            HStack(spacing: FlayerSpace.control) {
                Image(systemName: item.symbolName ?? "command")
                    .font(.flayerGlyph(FlayerMetrics.rowSymbolSize))
                    .foregroundStyle(FlayerPalette.style(isSelected, FlayerPalette.accent, else: FlayerPalette.textSecondary))
                    .frame(width: FlayerMetrics.rowGlyph, height: FlayerMetrics.rowGlyph)
                Text(state.title.flatMap { $0.isEmpty ? nil : FlayerCommandText.stateTitle($0) } ?? FlayerCommandText.title(item))
                    .flayerFont(.rowLabel, emphasized: isSelected)
                    .foregroundStyle(state.isEnabled ? FlayerPalette.textPrimary : FlayerPalette.textDisabled)
                    .lineLimit(1)
                    .layoutPriority(1)
                if state.isChecked { Image(systemName: "checkmark").flayerFont(size: FlayerMetrics.rowCheckmarkSize, weight: .bold).foregroundStyle(FlayerPalette.accent) }
                Spacer(minLength: FlayerSpace.sm)
                hint
            }
            .padding(.horizontal, FlayerSpace.control)
            .frame(minHeight: FlayerMetrics.paletteRowHeightSingleLine)
            .background(RoundedRectangle(cornerRadius: FlayerRadius.control, style: .continuous)
                .fill(isSelected ? AnyShapeStyle(FlayerPalette.selectedFill) : (hovering.value ? AnyShapeStyle(FlayerPalette.quietFill) : AnyShapeStyle(Color.clear))))
            .contentShape(Rectangle())
        }
        .buttonStyle(FlayerPlainButtonStyle(focusShape: .rounded(FlayerRadius.control))).focusEffectDisabled()
        .onHover { hovering.value = $0 }
        .help(FlayerFullText.help(subtitle) ?? (state.isEnabled ? FlayerCommandText.title(item) : (state.disabledReason.map(FlayerL10n.display) ?? FlayerCommandText.title(item))))
        .flayerFullText(subtitle)
    }

    /// One line, cut at the end, and the last thing to get room (D19): the title keeps its priority and the row keeps its height, in
    /// every language and at every text size. The full text is the help.
    private var hint: some View {
        Text(subtitle).flayerFont(.cardCaption).foregroundStyle(FlayerPalette.textSecondary)
            .lineLimit(1).truncationMode(.tail).multilineTextAlignment(.trailing)
            .frame(maxWidth: FlayerMetrics.paletteDetailMaxWidth, alignment: .trailing)
            .layoutPriority(-1)
    }

    private var subtitle: String {
        let path = FlayerCommandText.path(item).joined(separator: " › ")
        if !state.isEnabled, let reason = state.disabledReason.map(FlayerL10n.display) { return path.isEmpty ? reason : "\(path) · \(reason)" }
        // The title is already shown in the interface language; the English one is added unless it is the same text.
        let english = FlayerCommandText.title(item.titleEN)
        if FlayerL10n.current == .en || english == FlayerCommandText.title(item) { return path }
        return path.isEmpty ? english : "\(path) · \(english)"
    }
}
