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
        case .series: return FL("剧集", context: "series")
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
    @Published var query: String
    init(query: String = "") { self.query = query }
    @Published var selection = 0
    @Published var navigated = false
}

/// The search the top row's field opens: the field in the same place, the results as lines of words under it.
/// Instant local matching across Private Cinema and
/// Recently Played / Library, on-demand in-place online VOD source search (when opted in),
/// and inline `>` command search fallback.
struct MediaSearchView: View {
    let session: FlayerSession
    var bindings: FlayerKeyBindings
    @Environment(\.flayerReduceMotion) private var reduceMotion
    @StateObject private var state: MediaSearchState
    @ObservedObject private var homeStore: FlayerHomeModelStore
    @FocusState private var focused: Bool
    @AppStorage("flayer.palette.recent") private var recentRaw = ""

    /// `initialQuery`: what the field holds when the panel opens (snapshots and tests).
    init(session: FlayerSession, initialQuery: String = "", bindings: FlayerKeyBindings = .shared) {
        self.session = session
        self.bindings = bindings
        _state = StateObject(wrappedValue: MediaSearchState(query: initialQuery))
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
            return CommandPaletteIndex.search(cmdQuery, in: commandItems, recent: recentIDs)
        }()

        RoomListScreen(close: close) { frame in
            VStack(alignment: .leading, spacing: 0) {
                searchRow(frame: frame, parsed: parsed, sections: sections, commandResults: commandResults, commandTotal: commandItems.count)
                Group {
                    if case .command(let cmdQuery) = parsed {
                        PaletteList(session: session, all: commandItems, results: commandResults, query: cmdQuery, recent: recentIDs,
                                    selection: state.selection, bindings: bindings) { index in
                            state.selection = index
                            runCommand(commandResults)
                        }
                    } else {
                        mediaResultList(parsed: parsed, sections: sections)
                    }
                    footerRow(parsed: parsed, vodCanSearch: sections.vodCanSearch, vodNeedsSearch: vodNeedsSearch(parsed: parsed, sections: sections))
                }
                .roomRise()
            }
            .environment(\.roomFrame, frame)
        } aside: { width in
            if !parsed.isCommand, let row = sections.allRows[safe: state.selection] { picture(of: row, width: width) }
        }
        .flayerLayoutProbe("mediaSearch.panel")
        .takesKeys($focused)
        .onAppear {
            session.home.start()
            if cinemaEnabled { session.cinema.start() }
        }
    }

    private func close() { session.ui.overlay = .none }

    private var recentIDs: [String] { recentRaw.split(separator: "|").map(String.init) }

    private func vodNeedsSearch(parsed: MediaSearchQuery, sections: MediaSections) -> Bool {
        guard case .media(let text) = parsed else { return false }
        return sections.vodCanSearch && !MediaSearchRules.searched(query: text, lastSubmitted: sections.vodLastQuery,
                                                                 phase: sections.vodPhase, resultsEmpty: sections.vodResultsEmpty)
    }

    // MARK: - Search row

    private func searchRow(
        frame: RoomLayout.Frame,
        parsed: MediaSearchQuery,
        sections: MediaSections,
        commandResults: [CommandPaletteIndex.Item],
        commandTotal: Int
    ) -> some View {
        let isCommand = parsed.isCommand
        let rowCount = isCommand ? commandResults.count : sections.allRows.count
        return RoomSearchBox(frame: frame, symbol: isCommand ? "command" : "magnifyingglass", isEmpty: state.query.isEmpty,
                             clear: { state.query = ""; focused = true }, close: close) {
            TextField(FL("搜索影视，或输入 > 搜索命令"), text: $state.query)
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
        } extras: {
            if sections.vodSearching { ProgressView().controlSize(.small) }
            if case .command(let cmdQuery) = parsed {
                let shown = CommandPaletteView.shownCount(query: cmdQuery, resultCount: commandResults.count, total: commandTotal)
                Text(FL("\(shown) 项"))
            } else if sections.titleCount > 0 {
                Text(FL("\(sections.titleCount) 部"))
            }
        }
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
        let first = sections.cinema.isEmpty ? (sections.library.isEmpty ? 2 : 1) : 0
        return RoomFinderList(selection: allRows[safe: state.selection]?.id) {
            if !sections.cinema.isEmpty {
                RoomFinderHead(title: FL("私人影院"), isFirst: first == 0)
                lines(sections.cinema, indexByID)
            }
            if !sections.library.isEmpty {
                RoomFinderHead(title: FL("最近播放与媒体库"), isFirst: first == 1)
                lines(sections.library, indexByID)
            }
            if vodEnabled, case .media(let text) = parsed {
                RoomFinderHead(title: FL("在线影视"), isFirst: first == 2)
                if sections.vodSearching && sections.vod.isEmpty {
                    RoomFinderNote(title: FL("正在搜索 \(sections.vodSearchingCount) 个在线源…"), isBusy: true)
                } else if sections.vodLoadedEmpty {
                    RoomFinderNote(title: FL("在线影视未找到“\(text)”"))
                } else {
                    lines(sections.vod, indexByID)
                }
            }
            if allRows.isEmpty && !sections.vodSearching && !sections.vodLoadedEmpty {
                switch parsed {
                case .empty: RoomFinderNote(title: FL("输入片名搜索影视"))
                case .media(let text): RoomFinderNote(title: FL("没有找到“\(text)”"))
                case .command: EmptyView()
                }
            }
        }
        .padding(.top, RoomMetrics.finderListGap)
        .flayerLayoutProbe("mediaSearch.mediaList")
    }

    private func lines(_ rows: [MediaRow], _ indexByID: [String: Int]) -> some View {
        ForEach(rows) { row in
            line(row) {
                state.selection = indexByID[row.id] ?? 0
                activate(row)
            }
            .id(row.id)
            .roomBeamRow(row.id)
        }
    }

    private func line(_ row: MediaRow, action: @escaping () -> Void) -> RoomFinderRow {
        switch row.kind {
        case .cinema(let title):
            return RoomFinderRow(title: title.title, detail: cinemaSubtitle(title), trailing: FL("影院"), action: action)
        case .home(let title):
            return RoomFinderRow(title: title.displayTitle, detail: homeSubtitle(title), trailing: FL("媒体库"), action: action)
        case .vod(let title):
            return RoomFinderRow(title: title.title, detail: vodSubtitle(title), trailing: FL("影视"), action: action)
        case .triggerVodSearch(let query, let sourceCount):
            return RoomFinderRow(title: FL("按 ↩ 搜索在线影视“\(query)”"), trailing: FL("\(sourceCount) 个源"), symbol: "magnifyingglass", action: action)
        case .openVodResults(_, let total):
            return RoomFinderRow(title: FL("在影视页查看全部 \(total) 部结果"), trailing: FL("影视"), symbol: "arrow.up.right.square", action: action)
        case .openVodSources:
            return RoomFinderRow(title: FL("未启用在线影视源，前往影视页添加"), trailing: FL("影视"), symbol: "plus.circle", action: action)
        }
    }

    /// The poster or the still of the chosen line, in the empty right of the window.
    @ViewBuilder private func picture(of row: MediaRow, width: CGFloat) -> some View {
        Group {
            switch row.kind {
            case .cinema(let title): MediaSearchCinemaPicture(title: title, artwork: session.cinema.artwork, width: width, caption: cinemaSubtitle(title))
            case .home(let title): MediaSearchHomePicture(title: title, posters: session.home.posters, width: width, caption: homeSubtitle(title))
            case .vod(let title): MediaSearchVodPicture(url: title.posterURL, width: width, caption: vodSubtitle(title))
            case .triggerVodSearch, .openVodResults, .openVodSources: EmptyView()
            }
        }
        .id(row.id)
        .flayerLayoutProbe("mediaSearch.picture")
        .transition(.opacity)
        .animation(FlayerMotion.adaptive(FlayerMotion.standard, reduceMotion: reduceMotion), value: row.id)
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

    // MARK: - Footer

    private func footerRow(parsed: MediaSearchQuery, vodCanSearch: Bool, vodNeedsSearch: Bool) -> some View {
        RoomFinderFoot(hint: footerHint(parsed: parsed, vodCanSearch: vodCanSearch, vodNeedsSearch: vodNeedsSearch)) {
            if !parsed.isCommand {
                FlayerPillButton(title: FL("命令面板"), symbol: "command", style: .ghost, size: .compact) { session.ui.overlay = .palette }
                    .help(FL("切换到命令面板"))
            }
        }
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
        var recent = recentIDs.filter { $0 != item.id.rawValue }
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

private extension Array {
    subscript(safe index: Int) -> Element? { indices.contains(index) ? self[index] : nil }
}

// MARK: - The picture beside the lines

/// A poster 2:3, or a still 16:9, with one line of facts under it. Nothing is drawn while there is no picture.
private struct MediaSearchPicture: View {
    let image: NSImage?
    let width: CGFloat
    let caption: String
    @Environment(\.flayerIncreaseContrast) private var increaseContrast

    var body: some View {
        if let image {
            let isWide = image.size.width > image.size.height
            let shape = RoundedRectangle(cornerRadius: RoomMetrics.asideRadius, style: .continuous)
            VStack(alignment: .leading, spacing: FlayerSpace.md) {
                Color.clear
                    .overlay { Image(nsImage: image).resizable().interpolation(.high).aspectRatio(contentMode: .fill) }
                    .frame(width: width, height: isWide ? width * 9 / 16 : width / FlayerMetrics.posterAspect)
                    .clipShape(shape)
                    .overlay { if increaseContrast { shape.strokeBorder(RoomPalette.pictureOutline, lineWidth: FlayerMetrics.outlineWidth) } }
                    .flayerShadow(.roomStillCurrent)
                if !caption.isEmpty {
                    Text(caption).flayerFont(.roomCaption).foregroundStyle(FlayerPalette.textSecondary).lineLimit(2)
                }
            }
            .allowsHitTesting(false)
            .accessibilityHidden(true)
        }
    }
}

private struct MediaSearchHomePicture: View {
    let title: HomeTitle
    let posters: FlayerPosterStore
    let width: CGFloat
    let caption: String
    @StateObject private var image: FlayerLocal<NSImage?>

    init(title: HomeTitle, posters: FlayerPosterStore, width: CGFloat, caption: String) {
        self.title = title
        self.posters = posters
        self.width = width
        self.caption = caption
        _image = StateObject(wrappedValue: FlayerLocal(HomeArt.start(for: title, posters: posters).art.image))
    }

    var body: some View {
        // The container is there without a picture too: it is what waits for one.
        ZStack(alignment: .topLeading) { MediaSearchPicture(image: image.value, width: width, caption: caption) }
            .task(id: title.key) {
                for await update in posters.updates(for: title, pixelWidth: FlayerMetrics.posterPixelWidth) {
                    if Task.isCancelled { break }
                    image.value = update.image
                }
            }
    }
}

private struct MediaSearchCinemaPicture: View {
    let title: CinemaTitle
    let artwork: CinemaArtworkService
    let width: CGFloat
    let caption: String
    @StateObject private var image: FlayerLocal<NSImage?>

    init(title: CinemaTitle, artwork: CinemaArtworkService, width: CGFloat, caption: String) {
        self.title = title
        self.artwork = artwork
        self.width = width
        self.caption = caption
        _image = StateObject(wrappedValue: FlayerLocal(artwork.start(for: title).art.image))
    }

    var body: some View {
        ZStack(alignment: .topLeading) { MediaSearchPicture(image: image.value, width: width, caption: caption) }
            .task(id: title.id) {
                for await update in artwork.updates(for: title, includeBackdrop: false) {
                    if Task.isCancelled { break }
                    if let next = update.image { image.value = next }
                }
            }
    }
}

private struct MediaSearchVodPicture: View {
    let url: URL?
    let width: CGFloat
    let caption: String
    @StateObject private var image = FlayerLocal<NSImage?>(nil)

    var body: some View {
        ZStack(alignment: .topLeading) { MediaSearchPicture(image: image.value, width: width, caption: caption) }
            .task(id: url) {
                guard let url else { image.value = nil; return }
                let loaded = await VodPosterCache.shared.image(for: url)
                if !Task.isCancelled { image.value = loaded }
            }
    }
}
