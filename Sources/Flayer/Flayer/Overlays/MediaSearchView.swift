import AppKit
import SwiftUI

/// Parsed intent of the unified top-bar media search input.
enum MediaSearchQuery: Equatable, Sendable {
    case empty
    case media(String)
    /// Leading `>` or fullwidth `＞` switches the popup inline into command search.
    case command(String)
}

/// Pure parsing, matching, and keyboard-return routing rules for `MediaSearchView`.
enum MediaSearchRules {
    static let maxPerSection = 12
    static let maxEmptySection = 6

    enum ReturnAction: Equatable, Sendable {
        case searchOnline(String)
        case activateSelected
        case none
    }

    static func parseQuery(_ raw: String) -> MediaSearchQuery {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return .empty }
        if let first = trimmed.first, first == ">" || first.unicodeScalars.first?.value == 0xFF1E { // l10n-ignore: command prefix character
            return .command(String(trimmed.dropFirst()).trimmingCharacters(in: .whitespacesAndNewlines))
        }
        return .media(trimmed)
    }

    /// Scores a candidate title against `query` using case/width/diacritic folding plus Latin pinyin & initials.
    /// Returns `nil` when any whitespace-separated search term fails to match.
    static func matchScore(query: String, title: String, extraFields: [String] = []) -> Int? {
        let terms = terms(for: query)
        guard !terms.isEmpty else { return 0 }
        return score(terms: terms, keys: Keys(title: title, extras: extraFields))
    }

    struct Term {
        let key: String
        let lower: String
    }

    static func terms(for query: String) -> [Term] {
        query.trimmingCharacters(in: .whitespacesAndNewlines).split(whereSeparator: \.isWhitespace).map {
            Term(key: FlayerL10n.searchKey(String($0)), lower: $0.lowercased())
        }
    }

    struct Keys: Equatable {
        let foldedTitle: String
        let pinyin: String
        let initials: String
        let foldedExtras: String
        let extraPinyin: String

        init(title: String, extras: [String]) {
            foldedTitle = FlayerL10n.searchKey(title)
            let latin = MediaSearchRules.latin(title)
            pinyin = latin.replacingOccurrences(of: " ", with: "")
            initials = latin.split(separator: " ").compactMap(\.first).map(String.init).joined()
            let extra = extras.filter { !$0.isEmpty }.joined(separator: " ")
            foldedExtras = extra.isEmpty ? "" : FlayerL10n.searchKey(extra)
            extraPinyin = extra.isEmpty ? "" : MediaSearchRules.latin(extra).replacingOccurrences(of: " ", with: "")
        }
    }

    static func score(terms: [Term], keys: Keys) -> Int? {
        var score = 0
        for term in terms {
            if keys.foldedTitle.hasPrefix(term.key) { score += 30 }
            else if keys.foldedTitle.contains(term.key) { score += 20 }
            else if keys.initials.hasPrefix(term.lower) || keys.pinyin.hasPrefix(term.lower) { score += 15 }
            else if keys.pinyin.contains(term.lower) || keys.initials.contains(term.lower) { score += 12 }
            else if (!keys.foldedExtras.isEmpty && keys.foldedExtras.contains(term.key)) ||
                    (!keys.extraPinyin.isEmpty && keys.extraPinyin.contains(term.lower)) { score += 5 }
            else { return nil }
        }
        return score
    }

    /// A cancelled search retains its last text but its idle, empty results no longer answer it.
    static func searched(query: String, lastSubmitted: String, phase: VodStore.SearchPhase, resultsEmpty: Bool) -> Bool {
        query == lastSubmitted && !(phase == .idle && resultsEmpty)
    }

    static func firstRowIndices(_ ids: [String]) -> [String: Int] {
        Dictionary(ids.enumerated().map { ($0.element, $0.offset) }, uniquingKeysWith: { first, _ in first })
    }

    /// Decides what pressing Return does in Media Mode:
    /// - When the user typed a query, did not arrow-navigate to a specific row, and online VOD sources
    ///   are enabled and haven't been queried for this exact text yet, Return triggers online VOD search
    ///   in-place right inside the popup.
    /// - Otherwise Return activates the currently selected row (if any).
    static func returnAction(
        query: MediaSearchQuery,
        navigated: Bool,
        hasSelection: Bool,
        vodCanSearch: Bool,
        lastOnlineQuery: String,
        onlinePhase: VodStore.SearchPhase = .loaded,
        onlineResultsEmpty: Bool = true
    ) -> ReturnAction {
        switch query {
        case .command:
            return hasSelection ? .activateSelected : .none
        case .empty:
            return hasSelection ? .activateSelected : .none
        case .media(let text):
            if !navigated, vodCanSearch, !searched(query: text, lastSubmitted: lastOnlineQuery, phase: onlinePhase, resultsEmpty: onlineResultsEmpty) {
                return .searchOnline(text)
            }
            return hasSelection ? .activateSelected : .none
        }
    }

    static func cinemaCategoryLabel(_ category: CinemaMediaCategory) -> String {
        switch category {
        case .movie: return FL("电影")
        case .series: return FL("剧集")
        case .anime: return FL("动漫")
        case .collection: return FL("合集")
        case .documentary: return FL("纪录片")
        case .creatorVideo: return FL("创作者视频")
        case .other: return FL("其他")
        }
    }

    private static func latin(_ text: String) -> String {
        let mutable = NSMutableString(string: text) as CFMutableString
        CFStringTransform(mutable, nil, kCFStringTransformToLatin, false)
        CFStringTransform(mutable, nil, kCFStringTransformStripDiacritics, false)
        return (mutable as String).lowercased()
    }
}

@MainActor private final class MediaSearchState: ObservableObject {
    let localIndex = MediaSearchIndex()
    @Published var query = ""
    @Published var selection = 0
    @Published var navigated = false
}

/// Unified top-bar media search overlay: instant local matching across Private Cinema and
/// Recently Played / Library, on-demand in-place online VOD source search (when opted in),
/// and inline `>` command search fallback.
struct MediaSearchView: View {
    let session: FlayerSession
    @StateObject private var state = MediaSearchState()
    @ObservedObject private var homeStore: FlayerHomeModelStore
    @FocusState private var focused: Bool
    @AppStorage("flayer.palette.recent") private var recentRaw = ""

    init(session: FlayerSession) {
        self.session = session
        _homeStore = ObservedObject(wrappedValue: session.home.model)
    }

    private var preferences: FlayerPreferences {
        (session.attachedPreferences ?? FlayerPreferencesStore.shared).value
    }

    private var cinemaEnabled: Bool { preferences.allowsLocal(.cinema) }
    private var vodEnabled: Bool { preferences.vodEnabled }

    private enum MediaRowKind {
        case cinema(CinemaTitle)
        case home(HomeTitle)
        case vod(VodTitle)
        case triggerVodSearch(query: String, sourceCount: Int)
        case openVodResults(query: String, total: Int)
        case openVodSources
    }

    private struct MediaRow: Identifiable {
        let id: String
        let kind: MediaRowKind
    }

    private struct MediaSections {
        var cinema: [MediaRow] = []
        var library: [MediaRow] = []
        var vod: [MediaRow] = []
        var vodSearching = false
        var vodSearchingCount = 0
        var vodLoadedEmpty = false
        var vodCanSearch = false
        var vodLastQuery = ""
        var vodPhase: VodStore.SearchPhase = .idle
        var vodResultsEmpty = true

        var allRows: [MediaRow] { cinema + library + vod }
        var titleCount: Int {
            allRows.reduce(0) { count, row in
                switch row.kind {
                case .cinema, .home, .vod: return count + 1
                case .triggerVodSearch, .openVodResults, .openVodSources: return count
                }
            }
        }
    }

    var body: some View {
        let parsed = MediaSearchRules.parseQuery(state.query)
        let sections = buildSections(for: parsed)
        let commandItems = parsed.isCommand
            ? CommandPaletteIndex.items(for: session.commandEntries, actionKey: session.commandActionKey)
            : []
        let commandResults: [CommandPaletteIndex.Item] = {
            guard case .command(let cmdQuery) = parsed else { return [] }
            return CommandPaletteIndex.search(cmdQuery, in: commandItems, recent: recentRaw.split(separator: "|").map(String.init))
        }()

        VStack(spacing: 0) {
            searchRow(parsed: parsed, sections: sections, commandResults: commandResults, commandTotal: commandItems.count)
            Divider().overlay(FlayerPalette.hairline)
            if case .command(let cmdQuery) = parsed {
                commandResultList(commandResults, query: cmdQuery)
            } else {
                mediaResultList(parsed: parsed, sections: sections)
            }
            Divider().overlay(FlayerPalette.hairline)
            footerRow(parsed: parsed, vodCanSearch: sections.vodCanSearch, vodNeedsSearch: vodNeedsSearch(parsed: parsed, sections: sections))
        }
        .frame(minWidth: FlayerMetrics.paletteMinWidth, idealWidth: FlayerMetrics.paletteWidth, maxWidth: FlayerMetrics.paletteWidth)
        .flayerGlass(.chrome, cornerRadius: FlayerRadius.panel, reading: true)
        .flayerShadow(.popover)
        .padding(.horizontal, FlayerSpace.lg)
        .defaultFocus($focused, true)
        .onAppear {
            focused = true
            session.home.start()
            if cinemaEnabled { session.cinema.start() }
        }
    }

    private func vodNeedsSearch(parsed: MediaSearchQuery, sections: MediaSections) -> Bool {
        guard case .media(let text) = parsed else { return false }
        return sections.vodCanSearch && !MediaSearchRules.searched(query: text, lastSubmitted: sections.vodLastQuery,
                                                                 phase: sections.vodPhase, resultsEmpty: sections.vodResultsEmpty)
    }

    // MARK: - Search row

    private func searchRow(
        parsed: MediaSearchQuery,
        sections: MediaSections,
        commandResults: [CommandPaletteIndex.Item],
        commandTotal: Int
    ) -> some View {
        let isCommand = parsed.isCommand
        let rowCount = isCommand ? commandResults.count : sections.allRows.count
        return HStack(spacing: FlayerSpace.control) {
            Image(systemName: isCommand ? "command" : "magnifyingglass")
                .flayerFont(size: FlayerMetrics.overlaySearchGlyph, weight: .medium)
                .foregroundStyle(FlayerPalette.style(isCommand, FlayerPalette.accent, else: FlayerPalette.textTertiary))
            TextField(FL("搜索影视，或输入 > 搜索命令"), text: $state.query)
                .textFieldStyle(.plain)
                .flayerFont(size: FlayerMetrics.overlaySearchText, weight: .regular)
                .foregroundStyle(FlayerPalette.textPrimary)
                .focused($focused)
                .onSubmit {
                    guard !FlayerInputOwnership.composingForCurrentEvent else { return }
                    handleSubmit(parsed: parsed, sections: sections, commandResults: commandResults)
                }
                .onKeyPress(.downArrow) {
                    guard !FlayerInputOwnership.composingForCurrentEvent else { return .ignored }
                    state.selection = min(state.selection + 1, max(rowCount - 1, 0))
                    state.navigated = true
                    return .handled
                }
                .onKeyPress(.upArrow) {
                    guard !FlayerInputOwnership.composingForCurrentEvent else { return .ignored }
                    state.selection = max(state.selection - 1, 0)
                    state.navigated = true
                    return .handled
                }
                .onKeyPress(.escape) {
                    guard !FlayerInputOwnership.composingForCurrentEvent else { return .ignored }
                    session.ui.overlay = .none
                    return .handled
                }
                .onKeyPress(.return, phases: .down) { press in
                    guard !FlayerInputOwnership.composingForCurrentEvent, press.modifiers.contains(.command) else { return .ignored }
                    if isCommand {
                        runCommand(commandResults, keepOpen: true)
                    } else {
                        activateMediaRow(sections.allRows)
                    }
                    return .handled
                }
                .onChange(of: state.query) {
                    state.selection = 0
                    state.navigated = false
                }
            if sections.vodSearching {
                ProgressView().controlSize(.small)
            }
            if !state.query.isEmpty {
                Button {
                    state.query = ""
                    focused = true
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .font(.flayerGlyph(FlayerGlyph.sm, weight: .regular))
                        .foregroundStyle(FlayerPalette.textTertiary)
                }
                .buttonStyle(FlayerPlainButtonStyle(focusShape: .circle)).focusEffectDisabled()
                .help(FL("清空搜索"))
                .accessibilityLabel(FL("清空搜索"))
            }
            if case .command(let cmdQuery) = parsed {
                let shown = CommandPaletteView.shownCount(query: cmdQuery, resultCount: commandResults.count, total: commandTotal)
                Text(FL("\(shown) 项")).flayerFont(.cardCaption).foregroundStyle(FlayerPalette.textTertiary)
            } else if sections.titleCount > 0 {
                Text(FL("\(sections.titleCount) 部")).flayerFont(.cardCaption).foregroundStyle(FlayerPalette.textTertiary)
            }
        }
        .padding(.horizontal, FlayerSpace.lg)
        .frame(minHeight: FlayerMetrics.paletteSearchHeight)
    }

    // MARK: - Section builder

    private func buildSections(for parsed: MediaSearchQuery) -> MediaSections {
        var result = MediaSections()
        guard !parsed.isCommand else { return result }

        let homeTitles = homeStore.model.allTitles
        let cinemaTitles: [CinemaTitle] = cinemaEnabled ? session.cinema.snapshot.allTitles : []

        switch parsed {
        case .empty:
            result.library = homeTitles.prefix(MediaSearchRules.maxEmptySection).map {
                MediaRow(id: "home:\($0.key)", kind: .home($0))
            }
            result.cinema = cinemaTitles.prefix(MediaSearchRules.maxEmptySection).map {
                MediaRow(id: "cinema:\($0.id)", kind: .cinema($0))
            }
            if vodEnabled {
                result.vodCanSearch = !session.vod.enabledSources.isEmpty
                result.vodLastQuery = session.vod.lastSubmittedQuery
            }
            return result

        case .media(let query):
            let ranked = state.localIndex.results(for: query, cinema: cinemaTitles, home: homeTitles, language: FlayerL10n.current)
            result.cinema = ranked.cinema.map {
                let title = cinemaTitles[$0]
                return MediaRow(id: "cinema:\(title.id)", kind: .cinema(title))
            }
            result.library = ranked.home.map {
                let title = homeTitles[$0]
                return MediaRow(id: "home:\(title.key)", kind: .home(title))
            }

            if vodEnabled {
                let store = session.vod
                let enabledCount = store.enabledSources.count
                result.vodCanSearch = enabledCount > 0
                result.vodLastQuery = store.lastSubmittedQuery
                result.vodPhase = store.searchPhase
                result.vodResultsEmpty = store.results.isEmpty
                if enabledCount == 0 {
                    result.vod = [MediaRow(id: "vod:sources", kind: .openVodSources)]
                } else if MediaSearchRules.searched(query: query, lastSubmitted: result.vodLastQuery,
                                                   phase: result.vodPhase, resultsEmpty: result.vodResultsEmpty) {
                    result.vodSearching = store.searchPhase == .searching
                    result.vodSearchingCount = store.searchingSourceCount
                    let hits = Array(store.results.prefix(MediaSearchRules.maxPerSection))
                    result.vod = hits.map { MediaRow(id: "vod:\($0.id)", kind: .vod($0)) }
                    if !store.results.isEmpty {
                        result.vod.append(MediaRow(id: "vod:all:\(query)", kind: .openVodResults(query: query, total: store.results.count)))
                    } else if store.searchPhase == .loaded {
                        result.vodLoadedEmpty = true
                    }
                } else {
                    result.vod = [MediaRow(id: "vod:search:\(query)", kind: .triggerVodSearch(query: query, sourceCount: enabledCount))]
                }
            }
            return result

        case .command:
            return result
        }
    }

    // MARK: - Media results UI

    private func mediaResultList(parsed: MediaSearchQuery, sections: MediaSections) -> some View {
        let allRows = sections.allRows
        let indexByID = MediaSearchRules.firstRowIndices(allRows.map(\.id))
        return ScrollViewReader { proxy in
            FlayerScrollView {
                VStack(alignment: .leading, spacing: FlayerSpace.sm) {
                    if !sections.cinema.isEmpty {
                        sectionHeader(title: FL("私人影院"), symbol: "popcorn")
                        ForEach(sections.cinema) { row in
                            let idx = indexByID[row.id] ?? 0
                            mediaRowView(row, isSelected: idx == state.selection) {
                                state.selection = idx
                                activate(row)
                            }
                            .id(row.id)
                        }
                    }

                    if !sections.library.isEmpty {
                        sectionHeader(title: FL("最近播放与媒体库"), symbol: "clock")
                        ForEach(sections.library) { row in
                            let idx = indexByID[row.id] ?? 0
                            mediaRowView(row, isSelected: idx == state.selection) {
                                state.selection = idx
                                activate(row)
                            }
                            .id(row.id)
                        }
                    }

                    if vodEnabled, case .media(let text) = parsed {
                        sectionHeader(title: FL("在线影视"), symbol: "film.stack")
                        if sections.vodSearching && sections.vod.isEmpty {
                            HStack(spacing: FlayerSpace.sm) {
                                ProgressView().controlSize(.small)
                                Text(FL("正在搜索 \(sections.vodSearchingCount) 个在线源…"))
                                    .flayerFont(.cardCaption)
                                    .foregroundStyle(FlayerPalette.textSecondary)
                                Spacer(minLength: 0)
                            }
                            .padding(.horizontal, FlayerSpace.control)
                            .padding(.vertical, FlayerSpace.sm)
                        } else if sections.vodLoadedEmpty {
                            Text(FL("在线影视未找到“\(text)”"))
                                .flayerFont(.cardCaption)
                                .foregroundStyle(FlayerPalette.textTertiary)
                                .padding(.horizontal, FlayerSpace.control)
                                .padding(.vertical, FlayerSpace.sm)
                        } else {
                            ForEach(sections.vod) { row in
                                let idx = indexByID[row.id] ?? 0
                                mediaRowView(row, isSelected: idx == state.selection) {
                                    state.selection = idx
                                    activate(row)
                                }
                                .id(row.id)
                            }
                        }
                    }

                    if allRows.isEmpty && !sections.vodSearching && !sections.vodLoadedEmpty {
                        switch parsed {
                        case .empty:
                            FlayerEmptyState(symbol: "film", title: FL("输入片名搜索影视"), minHeight: FlayerMetrics.paletteEmptyHeight)
                        case .media(let text):
                            FlayerEmptyState(symbol: "magnifyingglass", title: FL("没有找到“\(text)”"), minHeight: FlayerMetrics.paletteEmptyHeight)
                        case .command:
                            EmptyView()
                        }
                    }
                }
                .padding(FlayerSpace.gap)
            }
            .frame(maxHeight: FlayerMetrics.paletteListMaxHeight)
            .onChange(of: state.selection) {
                guard allRows.indices.contains(state.selection) else { return }
                proxy.scrollTo(allRows[state.selection].id, anchor: .center)
            }
        }
    }

    private func sectionHeader(title: String, symbol: String) -> some View {
        HStack(spacing: FlayerSpace.xs) {
            Image(systemName: symbol)
                .font(.flayerGlyph(FlayerGlyph.xs, weight: .semibold))
                .foregroundStyle(FlayerPalette.textTertiary)
            Text(title)
                .flayerFont(.cardCaption, emphasized: true)
                .foregroundStyle(FlayerPalette.textTertiary)
            Spacer(minLength: 0)
        }
        .padding(.horizontal, FlayerSpace.control)
        .padding(.top, FlayerSpace.xs)
    }

    @ViewBuilder
    private func mediaRowView(_ row: MediaRow, isSelected: Bool, action: @escaping () -> Void) -> some View {
        switch row.kind {
        case .cinema(let title):
            MediaSearchTitleRow(
                title: title.title,
                subtitle: cinemaSubtitle(title),
                badge: FL("影院"),
                isSelected: isSelected,
                action: action
            ) {
                MediaSearchCinemaThumb(title: title, artwork: session.cinema.artwork)
            }
        case .home(let title):
            MediaSearchTitleRow(
                title: title.displayTitle,
                subtitle: homeSubtitle(title),
                badge: FL("媒体库"),
                isSelected: isSelected,
                action: action
            ) {
                MediaSearchHomeThumb(title: title, posters: session.home.posters)
            }
        case .vod(let title):
            MediaSearchTitleRow(
                title: title.title,
                subtitle: vodSubtitle(title),
                badge: FL("影视"),
                isSelected: isSelected,
                action: action
            ) {
                MediaSearchVodThumb(url: title.posterURL)
            }
        case .triggerVodSearch(let query, let sourceCount):
            MediaSearchActionRow(
                symbol: "magnifyingglass",
                title: FL("按 ↩ 搜索在线影视“\(query)”"),
                trailing: FL("\(sourceCount) 个源"),
                accent: true,
                isSelected: isSelected,
                action: action
            )
        case .openVodResults(_, let total):
            MediaSearchActionRow(
                symbol: "arrow.up.right.square",
                title: FL("在影视页查看全部 \(total) 部结果"),
                trailing: FL("影视"),
                accent: false,
                isSelected: isSelected,
                action: action
            )
        case .openVodSources:
            MediaSearchActionRow(
                symbol: "plus.circle",
                title: FL("未启用在线影视源，前往影视页添加"),
                trailing: FL("影视"),
                accent: false,
                isSelected: isSelected,
                action: action
            )
        }
    }

    private func cinemaSubtitle(_ title: CinemaTitle) -> String {
        var parts: [String] = []
        if let year = title.year { parts.append(String(year)) }
        parts.append(MediaSearchRules.cinemaCategoryLabel(title.customCategory ?? title.category))
        if title.episodeCount > 1 {
            parts.append(FL("\(title.episodeCount) 项"))
        }
        return parts.joined(separator: " · ")
    }

    private func homeSubtitle(_ title: HomeTitle) -> String {
        var parts: [String] = []
        if let year = title.year { parts.append(String(year)) }
        let meta = title.metaLine
        if !meta.isEmpty { parts.append(meta) }
        return parts.joined(separator: " · ")
    }

    private func vodSubtitle(_ title: VodTitle) -> String {
        var parts: [String] = []
        if let year = title.year { parts.append(String(year)) }
        if let remarks = title.remarks?.trimmingCharacters(in: .whitespacesAndNewlines), !remarks.isEmpty {
            parts.append(remarks)
        }
        if title.sourceCount > 0 {
            parts.append(FL("\(title.sourceCount) 个源"))
        }
        return parts.joined(separator: " · ")
    }

    // MARK: - Inline Command Mode (`>`)

    private func commandResultList(_ results: [CommandPaletteIndex.Item], query: String) -> some View {
        ScrollViewReader { proxy in
            FlayerScrollView {
                VStack(spacing: FlayerSpace.xxs) {
                    ForEach(Array(results.enumerated()), id: \.element.id) { index, item in
                        PaletteRow(item: item.entry, state: paletteState(item.id), isSelected: index == state.selection) {
                            state.selection = index
                            runCommand(results)
                        }
                        .id(item.id)
                    }
                    if results.isEmpty {
                        FlayerEmptyState(symbol: "magnifyingglass", title: FL("没有找到“\(query)”"), minHeight: FlayerMetrics.paletteEmptyHeight)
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
        var s = session.controller.state(of: id)
        if let checked = session.frontendChecked(id) { s.isChecked = checked }
        return s
    }

    // MARK: - Footer

    private func footerRow(parsed: MediaSearchQuery, vodCanSearch: Bool, vodNeedsSearch: Bool) -> some View {
        HStack(spacing: FlayerSpace.sm) {
            Text(footerHint(parsed: parsed, vodCanSearch: vodCanSearch, vodNeedsSearch: vodNeedsSearch))
                .flayerFont(.cardCaption)
                .foregroundStyle(FlayerPalette.textTertiary)
                .lineLimit(1)
            Spacer(minLength: FlayerSpace.sm)
            if !parsed.isCommand {
                Button {
                    session.ui.overlay = .palette
                } label: {
                    HStack(spacing: FlayerSpace.xxs) {
                        Image(systemName: "command").font(.flayerGlyph(FlayerGlyph.xs, weight: .medium))
                        Text(FL("命令面板")).flayerFont(.cardCaption)
                    }
                    .foregroundStyle(FlayerPalette.textSecondary)
                }
                .buttonStyle(FlayerPlainButtonStyle(focusShape: .rounded(FlayerRadius.control))).focusEffectDisabled()
                .help(FL("切换到命令面板"))
            }
        }
        .padding(.horizontal, FlayerSpace.lg)
        .frame(height: 30)
    }

    private func footerHint(parsed: MediaSearchQuery, vodCanSearch: Bool, vodNeedsSearch: Bool) -> String {
        if parsed.isCommand {
            return FL("↩ 执行命令 · ⌘↩ 执行并保持打开 · 退格返回搜片")
        }
        if vodCanSearch && vodNeedsSearch {
            return FL("↩ 搜在线影视 · ↑↓ 选择 · 输入 > 搜命令")
        }
        return FL("↩ 打开详情 · ↑↓ 选择 · 输入 > 搜命令")
    }

    // MARK: - Actions

    private func handleSubmit(
        parsed: MediaSearchQuery,
        sections: MediaSections,
        commandResults: [CommandPaletteIndex.Item]
    ) {
        if parsed.isCommand {
            guard !commandResults.isEmpty else { return }
            if case .command(let q) = parsed, !q.isEmpty || state.navigated {
                runCommand(commandResults)
            }
            return
        }
        let allRows = sections.allRows
        let action = MediaSearchRules.returnAction(
            query: parsed,
            navigated: state.navigated,
            hasSelection: allRows.indices.contains(state.selection),
            vodCanSearch: sections.vodCanSearch,
            lastOnlineQuery: sections.vodLastQuery,
            onlinePhase: sections.vodPhase, onlineResultsEmpty: sections.vodResultsEmpty
        )
        switch action {
        case .searchOnline(let text):
            triggerOnlineVodSearch(text)
        case .activateSelected:
            activateMediaRow(allRows)
        case .none:
            break
        }
    }

    private func triggerOnlineVodSearch(_ text: String) {
        guard vodEnabled else { return }
        let store = session.vod
        guard store.isEnabled, !store.enabledSources.isEmpty else { return }
        _ = store.search(text)
    }

    private func activateMediaRow(_ rows: [MediaRow]) {
        guard rows.indices.contains(state.selection) else { return }
        activate(rows[state.selection])
    }

    private func activate(_ row: MediaRow) {
        switch row.kind {
        case .cinema(let title):
            session.ui.overlay = .none
            if cinemaEnabled {
                session.presentCinema()
                session.cinema.openDetail(for: title)
            }
        case .home(let title):
            session.ui.overlay = .none
            session.ui.navigation.openTitle(key: title.key)
        case .vod(let title):
            session.ui.overlay = .none
            if vodEnabled {
                session.presentVod()
                VodDetailEntry.open(title, in: session)
            }
        case .triggerVodSearch(let query, _):
            triggerOnlineVodSearch(query)
        case .openVodResults:
            session.ui.overlay = .none
            if vodEnabled {
                session.ui.vodPageMode = .search
                session.presentVod()
            }
        case .openVodSources:
            session.ui.overlay = .none
            if vodEnabled {
                session.presentVod()
            }
        }
    }

    private func runCommand(_ results: [CommandPaletteIndex.Item], keepOpen: Bool = false) {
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

private extension MediaSearchQuery {
    var isCommand: Bool {
        if case .command = self { return true }
        return false
    }
}

// MARK: - Row & Thumbnail Views

private struct MediaSearchTitleRow<Thumb: View>: View {
    let title: String
    let subtitle: String
    let badge: String
    let isSelected: Bool
    let action: () -> Void
    @ViewBuilder let thumb: () -> Thumb
    @StateObject private var hovering = FlayerLocal(false)

    var body: some View {
        Button(action: action) {
            HStack(spacing: FlayerSpace.control) {
                thumb()
                    .frame(width: 28, height: 40)
                    .clipShape(RoundedRectangle(cornerRadius: 5, style: .continuous))
                    .overlay(RoundedRectangle(cornerRadius: 5, style: .continuous).strokeBorder(FlayerPalette.hairline, lineWidth: 0.5))
                VStack(alignment: .leading, spacing: 2) {
                    Text(title)
                        .flayerFont(.rowLabel, emphasized: isSelected)
                        .foregroundStyle(FlayerPalette.textPrimary)
                        .lineLimit(1)
                        .truncationMode(.tail)
                    if !subtitle.isEmpty {
                        Text(subtitle)
                            .flayerFont(.cardCaption)
                            .foregroundStyle(FlayerPalette.textSecondary)
                            .lineLimit(1)
                            .truncationMode(.tail)
                    }
                }
                Spacer(minLength: FlayerSpace.sm)
                Text(badge)
                    .flayerFont(.cardCaption)
                    .foregroundStyle(FlayerPalette.style(isSelected, FlayerPalette.accent, else: FlayerPalette.textTertiary))
                    .padding(.horizontal, FlayerSpace.sm)
                    .padding(.vertical, 2)
                    .background(Capsule().fill(FlayerPalette.quietFill))
            }
            .padding(.horizontal, FlayerSpace.control)
            .padding(.vertical, FlayerSpace.xs)
            .background(
                RoundedRectangle(cornerRadius: FlayerRadius.control, style: .continuous)
                    .fill(isSelected ? AnyShapeStyle(FlayerPalette.selectedFill) : (hovering.value ? AnyShapeStyle(FlayerPalette.quietFill) : AnyShapeStyle(Color.clear)))
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(FlayerPlainButtonStyle(focusShape: .rounded(FlayerRadius.control))).focusEffectDisabled()
        .onHover { hovering.value = $0 }
    }
}

private struct MediaSearchActionRow: View {
    let symbol: String
    let title: String
    let trailing: String
    let accent: Bool
    let isSelected: Bool
    let action: () -> Void
    @StateObject private var hovering = FlayerLocal(false)

    var body: some View {
        Button(action: action) {
            HStack(spacing: FlayerSpace.control) {
                Image(systemName: symbol)
                    .font(.flayerGlyph(FlayerMetrics.rowSymbolSize, weight: .medium))
                    .foregroundStyle(FlayerPalette.style(isSelected || accent, FlayerPalette.accent, else: FlayerPalette.textSecondary))
                    .frame(width: 28, height: 28)
                Text(title)
                    .flayerFont(.rowLabel, emphasized: isSelected || accent)
                    .foregroundStyle(FlayerPalette.style(accent, FlayerPalette.accent, else: FlayerPalette.textPrimary))
                    .lineLimit(1)
                Spacer(minLength: FlayerSpace.sm)
                if !trailing.isEmpty {
                    Text(trailing).flayerFont(.cardCaption).foregroundStyle(FlayerPalette.textSecondary)
                }
            }
            .padding(.horizontal, FlayerSpace.control)
            .frame(minHeight: FlayerMetrics.paletteRowHeightSingleLine)
            .background(
                RoundedRectangle(cornerRadius: FlayerRadius.control, style: .continuous)
                    .fill(isSelected ? AnyShapeStyle(FlayerPalette.selectedFill) : (hovering.value ? AnyShapeStyle(FlayerPalette.quietFill) : AnyShapeStyle(Color.clear)))
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(FlayerPlainButtonStyle(focusShape: .rounded(FlayerRadius.control))).focusEffectDisabled()
        .onHover { hovering.value = $0 }
    }
}

private struct MediaSearchThumbPlaceholder: View {
    var body: some View {
        ZStack {
            Rectangle().fill(FlayerPalette.quietFill)
            Image(systemName: "film")
                .font(.flayerGlyph(FlayerGlyph.xs, weight: .regular))
                .foregroundStyle(FlayerPalette.textTertiary)
        }
    }
}

private struct MediaSearchHomeThumb: View {
    let title: HomeTitle
    let posters: FlayerPosterStore
    @StateObject private var image: FlayerLocal<NSImage?>

    init(title: HomeTitle, posters: FlayerPosterStore) {
        self.title = title
        self.posters = posters
        _image = StateObject(wrappedValue: FlayerLocal(HomeArt.start(for: title, posters: posters).art.image))
    }

    var body: some View {
        Group {
            if let nsImage = image.value {
                Image(nsImage: nsImage).resizable().interpolation(.high).aspectRatio(contentMode: .fill)
            } else {
                MediaSearchThumbPlaceholder()
            }
        }
        .task(id: title.key) {
            if image.value == nil, let cached = HomeArt.start(for: title, posters: posters).art.image {
                image.value = cached
            }
            for await update in posters.updates(for: title, pixelWidth: FlayerMetrics.posterPixelWidth) {
                if Task.isCancelled { break }
                image.value = update.image
            }
        }
    }
}

private struct MediaSearchCinemaThumb: View {
    let title: CinemaTitle
    let artwork: CinemaArtworkService
    @StateObject private var image: FlayerLocal<NSImage?>

    init(title: CinemaTitle, artwork: CinemaArtworkService) {
        self.title = title
        self.artwork = artwork
        _image = StateObject(wrappedValue: FlayerLocal(artwork.start(for: title).art.image))
    }

    var body: some View {
        Group {
            if let nsImage = image.value {
                Image(nsImage: nsImage).resizable().interpolation(.high).aspectRatio(contentMode: .fill)
            } else {
                MediaSearchThumbPlaceholder()
            }
        }
        .task(id: title.id) {
            if image.value == nil, let cached = artwork.start(for: title).art.image {
                image.value = cached
            }
            for await update in artwork.updates(for: title, includeBackdrop: false) {
                if Task.isCancelled { break }
                image.value = update.image
            }
        }
    }
}

private struct MediaSearchVodThumb: View {
    let url: URL?
    @StateObject private var image = FlayerLocal<NSImage?>(nil)

    var body: some View {
        Group {
            if let nsImage = image.value {
                Image(nsImage: nsImage).resizable().interpolation(.high).aspectRatio(contentMode: .fill)
            } else {
                MediaSearchThumbPlaceholder()
            }
        }
        .task(id: url) {
            guard let url else { image.value = nil; return }
            let loaded = await VodPosterCache.shared.image(for: url)
            if !Task.isCancelled { image.value = loaded }
        }
    }
}
