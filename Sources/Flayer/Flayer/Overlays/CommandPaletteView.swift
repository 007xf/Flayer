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
        /// Entries with the same title and action that the list leaves out; a key may be bound to one of them.
        var mergedIDs: [FlayerCommandID] = []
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
    private static weak var cachedBindings: FlayerKeyBindings?
    /// How many times the index was built (tests check that a change is not served from the cache).
    private(set) static var buildCount = 0

    /// The searchable items: every listed command (implemented or partial, see `FlayerCommandListing`) that has
    /// a title. Commands that are planned or do not apply to macOS are not part of the index at all.
    static func items(for entries: [FlayerCommandEntry], bindings: FlayerKeyBindings = .shared,
                      actionKey: (FlayerCommandEntry) -> String? = { _ in nil }) -> [Item] {
        var merged: [FlayerCommandID: [FlayerCommandID]] = [:]
        let listed = collapsingSameAction(FlayerCommandListing.listed(entries).filter { !FlayerCommandText.title($0.titleZH).trimmingCharacters(in: .whitespaces).isEmpty },
                                          actionKey: actionKey) { kept, dropped in merged[kept, default: []].append(dropped) }
        let key = CacheKey(count: listed.count, language: FlayerL10n.current, bindingsRevision: bindings.revision)
        if let cache, cacheKey == key, cachedBindings === bindings { return cache }
        let showsOtherLanguage = ![.zhHans, .en].contains(FlayerL10n.current)
        let built = listed.map { entry -> Item in
            let zh = (entry.path + [entry.titleZH]).joined(separator: " ")
            let pinyin = latin(zh)
            let syllables = pinyin.split(separator: " ")
            let initials = syllables.compactMap(\.first).map(String.init).joined()
            let aliasIDs = merged[entry.id] ?? []
            let shortcuts = PaletteRow.shortcuts(of: [entry.id] + aliasIDs, bindings: bindings)
            let haystack = ([zh, entry.titleEN, pinyin.replacingOccurrences(of: " ", with: "")] + shortcuts)
                .joined(separator: " ").lowercased()
            var item = Item(entry: entry, haystack: haystack, initials: initials.lowercased())
            item.mergedIDs = aliasIDs
            if showsOtherLanguage {
                item.localizedTitle = FlayerL10n.searchKey(FlayerCommandText.title(entry))
                item.localized = FlayerL10n.searchKey((FlayerCommandText.path(entry) + [FlayerCommandText.title(entry)]).joined(separator: " "))
            }
            return item
        }
        cache = built
        cacheKey = key
        cachedBindings = bindings
        buildCount += 1
        return built
    }

    /// The catalogue repeats a menu entry where the classic player's menus did (打开文件… sits in the popup menu and in its
    /// 打开 submenu, both running the same action). The palette lists such an entry once, the first in catalogue order.
    static func collapsingSameAction(_ entries: [FlayerCommandEntry], actionKey: (FlayerCommandEntry) -> String?,
                                     merged: (_ kept: FlayerCommandID, _ dropped: FlayerCommandID) -> Void = { _, _ in }) -> [FlayerCommandEntry] {
        var seen: [String: FlayerCommandID] = [:]
        return entries.filter { entry in
            guard let key = actionKey(entry) else { return true }
            let same = entry.titleZH + "\u{1F}" + key
            if let kept = seen[same] { merged(kept, entry.id); return false }
            seen[same] = entry.id
            return true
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
    var bindings: FlayerKeyBindings = .shared
    @StateObject private var state = PaletteState()
    @FocusState private var focused: Bool
    @AppStorage("flayer.palette.recent") private var recentRaw = ""

    private var recentIDs: [String] { recentRaw.split(separator: "|").map(String.init) }

    var body: some View {
        let items = CommandPaletteIndex.items(for: session.commandEntries, bindings: bindings, actionKey: session.commandActionKey)
        let results = CommandPaletteIndex.search(state.query, in: items, recent: recentIDs)
        RoomListScreen(close: close) { frame in
            VStack(alignment: .leading, spacing: 0) {
                searchRow(frame: frame, results: results, total: items.count)
                PaletteList(session: session, all: items, results: results, query: state.query, recent: recentIDs, selection: state.selection,
                            bindings: bindings) { index in
                    state.selection = index
                    run(results)
                }
                .roomRise()
            }
            .environment(\.roomFrame, frame)
        }
        .takesKeys($focused)
    }

    private func close() { session.ui.overlay = .none }

    /// The count beside the search field: the number of results while a query is typed, the total of commands when it is empty.
    static func shownCount(query: String, resultCount: Int, total: Int) -> Int {
        query.trimmingCharacters(in: .whitespaces).isEmpty ? total : resultCount
    }

    private func searchRow(frame: RoomLayout.Frame, results: [CommandPaletteIndex.Item], total: Int) -> some View {
        RoomSearchBox(frame: frame, symbol: "command", isEmpty: state.query.isEmpty, clear: { state.query = ""; focused = true }, close: close) {
            TextField(FL("搜索全部功能"), text: $state.query)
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
        } extras: {
            let shown = Self.shownCount(query: state.query, resultCount: results.count, total: total)
            Text(FL("\(shown) 项"))
        }
    }

    private func run(_ results: [CommandPaletteIndex.Item], keepOpen: Bool = false) {
        guard results.indices.contains(state.selection) else { return }
        let item = results[state.selection]
        guard session.controller.state(of: item.id).isEnabled else { NSSound.beep(); return }
        var recent = recentIDs.filter { $0 != item.id.rawValue }
        recent.insert(item.id.rawValue, at: 0)
        recentRaw = recent.prefix(12).joined(separator: "|")
        if !keepOpen { session.ui.overlay = .none }
        session.perform(item.id)
    }
}

/// The commands as lines, for the palette and for the search with `>` in front. Without a query they stand in groups: the ones used last,
/// then the menus they belong to. The results of a query are ranked, so they are one list.
struct PaletteList: View {
    let session: FlayerSession
    /// Every command: the shortcut column is as wide for all of them, so that it does not move while a query is typed.
    let all: [CommandPaletteIndex.Item]
    let results: [CommandPaletteIndex.Item]
    let query: String
    let recent: [String]
    let selection: Int
    let bindings: FlayerKeyBindings
    let run: (Int) -> Void
    @Environment(\.flayerTextScale) private var textScale

    struct Group: Equatable {
        var title: String?
        /// The places of its rows in the results.
        var rows: Range<Int>
    }

    static func groups(_ results: [CommandPaletteIndex.Item], query: String, recent: [String]) -> [Group] {
        guard query.trimmingCharacters(in: .whitespaces).isEmpty else { return [Group(title: nil, rows: results.indices)] }
        let used = results.prefix { recent.contains($0.id.rawValue) }.count
        var groups = used > 0 ? [Group(title: FL("最近使用"), rows: 0..<used)] : []
        for index in used..<results.count {
            let title = FlayerCommandText.path(results[index].entry).first
            // A command without a menu belongs to the group it stands beside, and never opens one without a heading.
            if groups.count > (used > 0 ? 1 : 0), title == nil || groups[groups.count - 1].title == nil || groups[groups.count - 1].title == title {
                groups[groups.count - 1].title = groups[groups.count - 1].title ?? title
                groups[groups.count - 1].rows = groups[groups.count - 1].rows.lowerBound..<index + 1
            } else {
                groups.append(Group(title: title, rows: index..<index + 1))
            }
        }
        return groups
    }

    var body: some View {
        let shortcutWidth = PaletteRow.shortcutColumnWidth(for: all, bindings: bindings, textScale: textScale)
        let groups = Self.groups(results, query: query, recent: recent)
        RoomFinderList(selection: results.indices.contains(selection) ? results[selection].id : nil) {
            ForEach(groups, id: \.rows.lowerBound) { group in
                if let title = group.title { RoomFinderHead(title: title, isFirst: group.rows.lowerBound == 0) }
                // Their identity is the command, never the changing rank in the results.
                ForEach(results[group.rows], id: \.id) { item in
                    PaletteRow(item: item.entry, mergedIDs: item.mergedIDs, state: state(item.id), shortcutWidth: shortcutWidth, bindings: bindings) {
                        if let index = results.firstIndex(where: { $0.id == item.id }) { run(index) }
                    }
                    .id(item.id)
                    .roomBeamRow(item.id)
                }
            }
            if results.isEmpty { RoomFinderNote(title: FL("没有找到“\(query)”")) }
        }
        .padding(.top, RoomMetrics.finderListGap)
        .flayerLayoutProbe("palette.viewport")
    }

    private func state(_ id: FlayerCommandID) -> FlayerCommandState {
        var state = session.controller.state(of: id)
        if let checked = session.frontendChecked(id) { state.isChecked = checked }
        return state
    }
}

/// One command on a single line, 44 high: its title, a check mark when the command is on, its path, and at the trailing end the key bound to
/// it in a fixed column. The path gives way first. The English name is searched and shown in the tooltip only. Commands that cannot run
/// right now (no media, for instance) stay listed and are dimmed, with the reason beside the path.
struct PaletteRow: View {
    let item: FlayerCommandEntry
    var mergedIDs: [FlayerCommandID] = []
    let state: FlayerCommandState
    var shortcutWidth: CGFloat = FlayerMetrics.paletteShortcutMinWidth
    var bindings: FlayerKeyBindings = .shared
    let action: () -> Void
    @Environment(\.flayerTextScale) private var textScale
    @Environment(\.roomFrame) private var frame

    /// The displayed bindings in row order. All of them are searchable; the column shows the first.
    static func shortcuts(of ids: [FlayerCommandID], bindings: FlayerKeyBindings) -> [String] {
        ids.compactMap { bindings.effectiveChord(for: $0)?.display }
    }

    /// The width of the shortcut column: the longest binding the rows of `items` show, at least `paletteShortcutMinWidth`.
    static func shortcutColumnWidth(for items: [CommandPaletteIndex.Item], bindings: FlayerKeyBindings, textScale: CGFloat) -> CGFloat {
        let font = FlayerFit.nsFont(.roomCaption, scale: textScale)
        let widest = items.compactMap { shortcuts(of: [$0.id] + $0.mergedIDs, bindings: bindings).first }
            .map { FlayerFit.textWidth($0, font: font) }.max() ?? 0
        return max(FlayerMetrics.paletteShortcutMinWidth, ceil(widest))
    }

    var shortcut: String? {
        Self.shortcuts(of: [item.id] + mergedIDs, bindings: bindings).first
    }

    var body: some View {
        Button(action: action) {
            HStack(spacing: FlayerSpace.sm) {
                HStack(spacing: FlayerSpace.control) {
                    if let symbol = item.symbolName {
                        Image(systemName: symbol).font(.flayerGlyph(FlayerMetrics.rowSymbolSize)).foregroundStyle(FlayerPalette.textSecondary)
                            .accessibilityHidden(true)
                    }
                    Text(state.title.flatMap { $0.isEmpty ? nil : FlayerCommandText.stateTitle($0) } ?? FlayerCommandText.title(item))
                        .flayerFont(.roomLine)
                        .foregroundStyle(state.isEnabled ? FlayerPalette.textPrimary : FlayerPalette.textDisabled)
                        .lineLimit(1)
                        .flayerLayoutProbe("palette.title.\(item.id.rawValue)")
                    if state.isChecked { Image(systemName: "checkmark").flayerFont(size: FlayerMetrics.rowCheckmarkSize, weight: .bold).foregroundStyle(FlayerPalette.mark) }
                }
                .frame(minWidth: RoomFinderRow.titleWidth(frame, scale: textScale) - FlayerSpace.sm, alignment: .leading)
                .layoutPriority(1)
                hint
                Spacer(minLength: 0)
                Text(shortcut ?? "").flayerFont(.roomCaption).foregroundStyle(FlayerPalette.textSecondary)
                    .lineLimit(1)
                    .frame(width: shortcutWidth, alignment: .trailing)
                    .flayerLayoutProbe("palette.shortcut.\(item.id.rawValue)")
            }
            .padding(.leading, RoomMetrics.beamLead)
            .padding(.trailing, RoomMetrics.beamLead)
            .frame(maxWidth: .infinity, minHeight: RoomMetrics.lineHeight, alignment: .leading)
            .contentShape(Rectangle())
            .flayerLayoutProbe("palette.row.\(item.id.rawValue)")
        }
        .buttonStyle(FlayerPlainButtonStyle(focusShape: .rounded(RoomMetrics.beamRadius))).focusEffectDisabled()
        .flayerFullText(helpText)
    }

    /// One line, cut at the end, and the first thing to give way: the title keeps its priority and the row keeps its height, in
    /// every language and at every text size. The full text is in the help.
    private var hint: some View {
        Text(detail).flayerFont(.roomCaption).foregroundStyle(FlayerPalette.textSecondary)
            .lineLimit(1).truncationMode(.tail)
            .layoutPriority(-1)
    }

    /// The path, with the reason when the command cannot run.
    var detail: String {
        let path = FlayerCommandText.path(item).joined(separator: " › ")
        if !state.isEnabled, let reason = state.disabledReason.map(FlayerL10n.display) { return path.isEmpty ? reason : "\(path) · \(reason)" }
        return path
    }

    /// The English name, where it is not the title itself, over the full detail.
    var helpText: String {
        let title = FlayerCommandText.title(item)
        let english = FlayerCommandText.title(item.titleEN)
        let name = FlayerL10n.current == .en || english == title ? nil : english
        return [name, FlayerFullText.help(detail) ?? title].compactMap { $0 }.joined(separator: "\n")
    }
}
