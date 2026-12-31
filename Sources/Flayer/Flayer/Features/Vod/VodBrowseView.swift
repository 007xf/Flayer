import AppKit
import SwiftUI

/// What the 分类 mode has chosen: the source, its category, a year and a genre. It lives in the UI state, so leaving the page keeps it.
struct VodBrowseSelection: Equatable, Sendable {
    var sourceID: UUID?
    var categoryID: Int?
    var year: Int?
    var genre: String?
}

struct VodBrowseSource: Equatable, Identifiable {
    var id: UUID
    var name: String
}

enum VodBrowseCategories: Equatable {
    case loading, loaded([VodSourceCategory]), failed(String)
    var rows: [VodSourceCategory] {
        if case .loaded(let items) = self { return items }
        return []
    }
}

enum VodBrowsePhase: Equatable { case quiet, skeleton, ready, loadingMore }
enum VodBrowseFailure: Equatable {
    case cooldown(retryAt: Date?), network(String), moreFailed(String), sourceReplaced(String)
}
enum VodBrowseContent: Equatable { case blank, skeleton, grid, empty, cooldown, error }

struct VodBrowseData: Equatable {
    var sources: [VodBrowseSource] = []
    var selection = VodBrowseSelection()
    var categories: VodBrowseCategories = .loading
    var genres: [String] = []
    var titles: [VodTitle] = []
    var page = 0
    var pageCount = 0
    var total = 0
    var phase: VodBrowsePhase = .quiet
    var failure: VodBrowseFailure?
    var replacement: String?
    var availability = VodPageAvailability()
    var cinemaTitleKeys: Set<String>?
    var watch: [String: VodTitleWatchSummary] = [:]
    var cooldownDuration: String?
    var pausedName: String?
    var restore: VodFocusRestore?
}

enum VodBrowseChoice: Equatable {
    case source(UUID), category(Int?), year(Int?), customYear, genre(String?)
}

struct VodBrowseOption: Equatable {
    var title: String
    var value: VodBrowseChoice
    var checked: Bool
    var enabled = true
    var children: [VodBrowseOption] = []
}

struct VodBrowseButtons: Equatable {
    var source: String
    var category: String
    var year: String
    var genre: String
}

enum VodBrowseRules {
    static func shouldClearCategory(_ categoryID: Int?, categories: VodBrowseCategories) -> Bool {
        guard let id = categoryID, case .loaded(let rows) = categories else { return false }
        return !rows.contains(where: { $0.id == id })
    }

    static func sources(_ enabled: [VodSource]) -> [VodBrowseSource] {
        enabled.map { VodBrowseSource(id: $0.id, name: $0.name) }
    }

    /// Treat duplicate, orphaned and cyclic category ids as untrusted input. Use each id once and never recurse into a provider tree.
    static func categoryMenu(_ rows: [VodSourceCategory], selected: Int?) -> [[VodBrowseOption]] {
        var seen = Set<Int>()
        let unique = rows.filter { seen.insert($0.id).inserted }
        let byID = Dictionary(uniqueKeysWithValues: unique.map { ($0.id, $0) })
        var roots = [VodSourceCategory]()
        var children: [Int: [VodSourceCategory]] = [:]
        for item in unique {
            if let parent = item.parentID, parent != item.id, let ancestor = byID[parent],
               ancestor.parentID.flatMap({ byID[$0] }) == nil || ancestor.parentID == parent {
                children[parent, default: []].append(item)
            } else {
                roots.append(item)
            }
        }
        let all = VodBrowseOption(title: FL("全部分类"), value: .category(nil), checked: selected == nil)
        let list = roots.map { row -> VodBrowseOption in
            var top = VodBrowseOption(title: row.name, value: .category(row.id), checked: row.id == selected)
            if let leaves = children[row.id] {
                top.children = [VodBrowseOption(title: FL("全部“\(verbatim: row.name)”"), value: .category(row.id), checked: row.id == selected)]
                    + leaves.map { VodBrowseOption(title: $0.name, value: .category($0.id), checked: $0.id == selected) }
                top.checked = top.children.contains(where: \.checked)
            }
            return top
        }
        return list.isEmpty ? [[all]] : [[all], list]
    }

    static func currentYear(now: Date) -> Int {
        Calendar(identifier: .gregorian).component(.year, from: now)
    }

    static func yearMenu(current: Int, selected: Int?) -> [[VodBrowseOption]] {
        let all = VodBrowseOption(title: FL("全部年份"), value: .year(nil), checked: selected == nil)
        let years = (0..<30).map { offset in
            VodBrowseOption(title: String(current - offset), value: .year(current - offset), checked: selected == current - offset)
        }
        var other = [VodBrowseOption]()
        if let selected, !years.contains(where: \.checked) {
            other.append(VodBrowseOption(title: String(selected), value: .year(selected), checked: true))
        }
        other.append(VodBrowseOption(title: FL("其他年份…"), value: .customYear, checked: false))
        return [[all], years, other]
    }

    static func year(_ input: String) -> Int? {
        let text = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard text.utf8.count == 4, let year = Int(text), (1900...2100).contains(year) else { return nil }
        return year
    }

    /// A title contributes at most one vote per tag even when both provider fields mention it.
    static func genres(from items: [VodCMSItem]) -> [String] {
        var counts = [String: Int]()
        var order = [String]()
        for item in items {
            var seen = Set<String>()
            let tags = VodContentClassification.tags(item.genres) + VodContentClassification.tags(item.typeName)
            for tag in tags where !tag.isEmpty && seen.insert(tag).inserted {
                if counts[tag] == nil { order.append(tag) }
                counts[tag, default: 0] += 1
            }
        }
        return Array(order.sorted { counts[$0, default: 0] > counts[$1, default: 0] }.prefix(20))
    }

    static func genreMenu(_ tags: [String], selected: String?) -> [[VodBrowseOption]] {
        guard !tags.isEmpty else {
            return [[VodBrowseOption(title: FL("这个源没有提供类型"), value: .genre(nil), checked: false, enabled: false)]]
        }
        return [[VodBrowseOption(title: FL("全部类型"), value: .genre(nil), checked: selected == nil)],
                tags.map { VodBrowseOption(title: $0, value: .genre($0), checked: $0 == selected) }]
    }

    static func isFiltered(_ s: VodBrowseSelection) -> Bool {
        s.categoryID != nil || s.year != nil || s.genre != nil
    }

    static func selecting(_ choice: VodBrowseChoice, in selection: VodBrowseSelection) -> VodBrowseSelection {
        var result = selection
        switch choice {
        case .source(let id):
            if result.sourceID != id { result = VodBrowseSelection(sourceID: id) }
        case .category(let id): result.categoryID = id
        case .year(let year): result.year = year
        case .genre(let genre): result.genre = genre
        case .customYear: break
        }
        return result
    }

    static func failure(for error: Error, retryAt: Date? = nil, replacement: String? = nil,
                        hasTitles: Bool = false) -> VodBrowseFailure? {
        if error is CancellationError { return nil }
        if let supply = error as? VodSupplyError {
            switch supply {
            case .disabled, .invalidOptions: return nil
            case .cooldown: return .cooldown(retryAt: retryAt)
            case .unknownSource:
                if let replacement { return .sourceReplaced(replacement) }
            case .invalidConfig, .invalidAddress, .tooLarge, .unknownFeed, .duplicateFeed,
                 .busy, .stale, .tooManySources, .storage: break
            }
        }
        let text = (error as? VodClientError)?.errorDescription ?? FL("影视源暂时无法访问")
        return hasTitles ? .moreFailed(text) : .network(text)
    }

    static func shouldRetry(_ error: Error) -> Bool {
        guard let supply = error as? VodSupplyError else { return false }
        return supply == .stale || supply == .busy
    }

    static func content(_ data: VodBrowseData) -> VodBrowseContent {
        if case .cooldown = data.failure { return .cooldown }
        if case .network = data.failure { return .error }
        if !data.titles.isEmpty { return .grid }
        switch data.phase {
        case .quiet: return .blank
        case .skeleton: return .skeleton
        case .ready, .loadingMore: return .empty
        }
    }

    static func summary(total: Int) -> String? {
        guard total > 0 else { return nil }
        return total == 1 ? FL("共 1 部") : FL("共 \(total) 部")
    }

    static func buttonTitles(_ data: VodBrowseData) -> VodBrowseButtons {
        let selection = data.selection
        let source = data.sources.first { $0.id == selection.sourceID }?.name ?? data.pausedName ?? FL("源")
        let rows = data.categories.rows
        let category: String
        if data.categories == .loading {
            category = FL("正在载入分类…")
        } else if let selected = rows.first(where: { $0.id == selection.categoryID }) {
            if let parent = rows.first(where: { $0.id == selected.parentID && $0.id != selected.id }) {
                category = parent.name + " › " + selected.name
            } else { category = selected.name }
        } else { category = FL("全部分类") }
        let year = selection.year.map { FL("\(verbatim: String($0)) 年") } ?? FL("全部年份")
        return VodBrowseButtons(source: source, category: category, year: year, genre: selection.genre ?? FL("全部类型"))
    }

    static func cinemaMenuKeys(_ data: VodBrowseData) -> Set<String>? {
        VodPageRules.showsCinemaAction(enabled: data.availability.browse && data.availability.cinema,
                                       titleKeys: data.cinemaTitleKeys) ? data.cinemaTitleKeys : nil
    }

    static func duration(until date: Date?, now: Date) -> String? {
        guard let date, date > now else { return nil }
        let total = max(1, Int(date.timeIntervalSince(now)))
        let components: DateComponents
        if total >= 86400 {
            components = DateComponents(day: total / 86400)
        } else if total >= 3600 {
            components = DateComponents(hour: total / 3600)
        } else if total >= 60 {
            components = DateComponents(minute: total / 60)
        } else {
            components = DateComponents(second: total)
        }
        let formatter = RelativeDateTimeFormatter()
        formatter.locale = FlayerL10n.locale
        formatter.unitsStyle = .full
        formatter.dateTimeStyle = .numeric
        return formatter.localizedString(from: components)
    }
}

struct VodBrowseActions {
    var select: (VodBrowseChoice) -> Void = { _ in }
    var clearFilters: () -> Void = {}
    var loadMore: () -> Void = {}
    var retry: () -> Void = {}
    var retryCategories: () -> Void = {}
    var open: (VodTitle) -> Void = { _ in }
    var toggleCinema: (VodTitle) -> Void = { _ in }
    var cinemaMenu: ((VodTitle) -> AnyView)?
    var manageSources: () -> Void = {}
}

struct VodBrowseTotalKey: PreferenceKey {
    static let defaultValue: Int? = nil
    static func reduce(value: inout Int?, nextValue: () -> Int?) { value = nextValue() ?? value }
}


struct VodBrowseBody: View {
    let data: VodBrowseData
    var posters: ((VodTitle) -> NSImage?)? = nil
    var actions = VodBrowseActions()
    var currentYear = 2026

    @FocusState private var focusedPoster: String?
    @Environment(\.flayerReduceMotion) private var reduceMotion
    @Environment(\.vodEmptyAreaHeight) private var emptyAreaHeight
    @Environment(\.roomFrame) private var frame
    @StateObject private var filterHeight = FlayerLocal(FlayerMetrics.chipHeight)

    var body: some View {
        let content = VodBrowseRules.content(data)
        return VStack(alignment: .leading, spacing: FlayerSpace.md) {
            if let name = data.replacement {
                FlayerInlineNotice(text: FL("之前选的源已不可用，已换成“\(verbatim: name)”。"))
            }
            filters
                .flayerLayoutProbe("vod.browse.filters")
                .onGeometryChange(for: CGFloat.self, of: { $0.size.height }, action: { filterHeight.value = $0 })
                .padding(.bottom, FlayerSpace.xs)
            if case .failed(let message) = data.categories {
                FlayerInlineNotice(text: FL("无法载入分类列表：\(verbatim: message)"),
                                   actions: [FlayerNoticeAction(title: FL("重试"), action: actions.retryCategories)])
            }
            results(content)
                .transition(FlayerMotion.transition(.fade, reduceMotion: reduceMotion))
        }
        .animation(FlayerMotion.optional(FlayerMotion.standard, reduceMotion: reduceMotion), value: content)
        .preference(key: VodBrowseTotalKey.self, value: content == .grid ? data.total : nil)
        .onChange(of: data.restore) { _, request in if let request { focusedPoster = request.id } }
    }

    private var filters: some View {
        let titles = VodBrowseRules.buttonTitles(data)
        let selection = data.selection
        let filtered = VodBrowseRules.isFiltered(selection)
        return FlayerFlowLayout(spacing: FlayerSpace.xl, lineSpacing: FlayerSpace.xs) {
            VodBrowseMenu(title: titles.source, label: FL("源：\(verbatim: titles.source)"),
                          options: [data.sources.map { VodBrowseOption(title: $0.name, value: .source($0.id), checked: $0.id == selection.sourceID) }],
                          select: actions.select)
            VodBrowseMenu(title: titles.category, label: FL("分类：\(verbatim: titles.category)"),
                          chosen: selection.categoryID != nil,
                          options: VodBrowseRules.categoryMenu(data.categories.rows, selected: selection.categoryID),
                          enabled: data.categories != .loading, select: actions.select)
            VodBrowseMenu(title: titles.year, label: FL("年份：\(verbatim: titles.year)"),
                          chosen: selection.year != nil,
                          options: VodBrowseRules.yearMenu(current: currentYear, selected: selection.year), select: actions.select)
            VodBrowseMenu(title: titles.genre, label: FL("类型：\(verbatim: titles.genre)"),
                          chosen: selection.genre != nil,
                          options: VodBrowseRules.genreMenu(data.genres, selected: selection.genre), select: actions.select)
                .help(FL("类型", context: "genre"))
            if filtered {
                VodFilterWord(title: FL("清除筛选"), trailingSymbol: "xmark", isChosen: false, action: actions.clearFilters)
                    .transition(FlayerMotion.transition(.fade, reduceMotion: reduceMotion))
            }
        }
        .animation(FlayerMotion.optional(FlayerMotion.quick, reduceMotion: reduceMotion), value: filtered)
    }

    @ViewBuilder private func results(_ content: VodBrowseContent) -> some View {
        let height = max(FlayerMetrics.vodEmptyAreaMinHeight, emptyAreaHeight - filterHeight.value - FlayerSpace.lg)
        switch content {
        case .blank:
            Color.clear.frame(height: FlayerMetrics.vodBlankAreaHeight)
        case .skeleton:
            VodSkeletonGrid()
        case .grid:
            grid
        case .empty:
            FlayerEmptyState(symbol: "square.grid.2x2", title: FL("没有符合条件的影片"),
                             message: FL("换一个分类、年份或类型试试。"),
                             actionTitle: VodBrowseRules.isFiltered(data.selection) ? FL("清除筛选") : nil,
                             action: actions.clearFilters, scale: .adaptive)
                .frame(maxWidth: .infinity).frame(height: height)
        case .cooldown:
            FlayerEmptyState(symbol: "pause.circle", title: FL("这个源已自动停用"),
                             message: data.cooldownDuration.map { FL("它会在\(verbatim: $0)自动重试。可以换一个源，或打开“源”立即恢复。") },
                             actionTitle: FL("管理源"), action: actions.manageSources, scale: .adaptive)
                .frame(maxWidth: .infinity).frame(height: height)
        case .error:
            if case .network(let message) = data.failure {
                FlayerEmptyState(symbol: "wifi.exclamationmark", title: FL("无法载入分类"), message: message,
                                 actionTitle: FL("重试"), action: actions.retry, scale: .adaptive,
                                 secondActionTitle: FL("管理源"), secondAction: actions.manageSources)
                    .frame(maxWidth: .infinity).frame(height: height)
            }
        }
    }

    private var cardActions: VodPageActions {
        var page = VodPageActions()
        page.open = actions.open
        page.toggleCinema = actions.toggleCinema
        page.cinemaMenu = actions.cinemaMenu
        return page
    }

    private var grid: some View {
        VStack(alignment: .leading, spacing: FlayerSpace.xl) {
            VodPosterGrid(titles: data.titles) { title, reserve in
                VodPosterCard(title: title, card: VodPageRules.card(for: title, watch: data.watch[title.titleKey] ?? .empty),
                              picture: posters?(title), loadsPicture: posters == nil, reserveTitleLines: reserve) { actions.open(title) }
                    .flayerLayoutProbe("vod.browse.poster.\(title.id)")
                    .focused($focusedPoster, equals: title.id)
                    .vodPageMenu(title: title, cinemaTitleKeys: VodBrowseRules.cinemaMenuKeys(data), actions: cardActions)
            }
            if case .moreFailed(let message) = data.failure {
                FlayerInlineNotice(text: FL("无法载入更多：\(verbatim: message)"),
                                   actions: [FlayerNoticeAction(title: FL("重试"), action: actions.loadMore)])
            } else if data.page < data.pageCount {
                let loading = data.phase == .loadingMore
                HStack {
                    Spacer(minLength: 0)
                    FlayerPillButton(title: loading ? FL("正在载入…") : FL("显示更多"), style: .secondary, size: .compact,
                                     isEnabled: !loading, action: actions.loadMore)
                    Spacer(minLength: 0)
                }
            }
        }
        .padding(.bottom, frame == nil ? 0 : FlayerMetrics.homeBottomInset)
    }
}

/// One word of the line of filters: bright once something is chosen. A long name yields before the small mark after it.
struct VodFilterWord: View {
    let title: String
    let trailingSymbol: String
    let isChosen: Bool
    var enabled = true
    let action: () -> Void
    @StateObject private var hovering = FlayerLocal(false)
    @Environment(\.flayerHoverOverride) private var hoverOverride
    @Environment(\.flayerIncreaseContrast) private var increaseContrast

    var body: some View {
        let hover = (hoverOverride ?? hovering.value) && enabled
        Button(action: action) {
            HStack(spacing: FlayerSpace.gap) {
                Text(FlayerDisplayText.sanitized(title)).flayerFont(.roomButton).lineLimit(1).truncationMode(.middle)
                    .flayerLayoutProbe("vod.browse.word.\(title)")
                Image(systemName: trailingSymbol).font(.flayerGlyph(FlayerGlyph.sm, weight: .bold)).accessibilityHidden(true)
            }
            .foregroundStyle(enabled ? AnyShapeStyle(Color.white.opacity(RoomPalette.wordOpacity(selected: isChosen, hovering: hover, increasedContrast: increaseContrast)))
                             : AnyShapeStyle(FlayerPalette.textDisabled))
            .padding(.vertical, FlayerSpace.xs)
            .contentShape(Rectangle())
        }
        .buttonStyle(FlayerPlainButtonStyle(focusShape: .rounded(RoomMetrics.fieldRadius))).focusEffectDisabled()
        .disabled(!enabled)
        .onHover { hovering.value = $0 }
        .help(title)
    }
}

private struct VodBrowseMenu: View {
    let title: String
    let label: String
    /// The source is always a choice of its own.
    var chosen = true
    let options: [[VodBrowseOption]]
    var enabled = true
    let select: (VodBrowseChoice) -> Void
    @StateObject private var anchor = HomeMenuAnchor()

    var body: some View {
        VodFilterWord(title: title, trailingSymbol: "chevron.down", isChosen: chosen, enabled: enabled) {
            anchor.popUp(sections: options.map { group in group.map(item) })
        }
        .flayerLayoutProbe("vod.browse.filter.\(label)")
        .accessibilityLabel(label)
        .accessibilityHint(FL("打开菜单以选择"))
        .background(HomeMenuAnchorView(anchor: anchor))
    }

    private func item(_ option: VodBrowseOption) -> HomeMenuAnchor.MenuItem {
        if !option.children.isEmpty {
            return .init(title: option.title, isEnabled: option.enabled, isChecked: option.checked, submenu: option.children.map(item))
        }
        return .init(title: option.title, isEnabled: option.enabled, isChecked: option.checked, run: { select(option.value) })
    }
}

// MARK: - Live, scoped to this visit to 分类

struct VodBrowseScope: Equatable {
    var selection: VodBrowseSelection
    var sources: [VodSource]
    var options: VodSupplyOptions
    var availability: VodPageAvailability
    var networkRevision: UInt64
    var pausedName: String?
    var retryAt: Date?

    var source: VodSource? { sources.first { $0.id == selection.sourceID } }

    func keepingFilters(from previous: Self?) -> Bool {
        guard var previous else { return false }
        previous.selection = selection
        return previous == self
    }
}

struct VodBrowseRequestKey: Equatable {
    var scope: VodBrowseScope
    var serial: Int
}

struct VodBrowseState {
    var key: VodBrowseRequestKey?
    var data = VodBrowseData()
    var pages: [VodCMSPage] = []
    var opened: String?
    var pendingReplacement: VodBrowseSource?

    /// Only filters may change without invalidating categories. Never keep rows across a source, policy or filter change.
    mutating func begin(_ request: VodBrowseRequestKey, more: Bool, reloadCategories: Bool, replacement: String?) {
        let scope = request.scope
        let nextPage = more && key?.scope == scope && !pages.isEmpty
        if nextPage {
            data.phase = .loadingMore
            data.failure = nil
        } else {
            let keep = !reloadCategories && scope.keepingFilters(from: key?.scope)
                && key?.scope.selection.sourceID == scope.selection.sourceID
            let categories = keep ? data.categories : .loading
            let genres = keep ? data.genres : []
            data = VodBrowseData(sources: VodBrowseRules.sources(scope.sources), selection: scope.selection,
                                 categories: categories, genres: genres, replacement: replacement,
                                 pausedName: scope.pausedName)
            pages = []
            opened = nil
        }
        key = request
    }

    @discardableResult
    mutating func publish(_ page: VodCMSPage, for request: VodBrowseRequestKey, current: VodBrowseRequestKey) -> Bool {
        guard request == key, request == current, let source = request.scope.source else { return false }
        pages.append(page)
        if pages.count == 1 { data.genres = VodBrowseRules.genres(from: page.items) }
        data.titles = VodCatalog.merge(pages: pages.map { (source, $0) }, sourceOrder: [source.id])
        data.page = pages.count
        data.pageCount = page.pageCount
        data.total = page.total
        data.phase = .ready
        data.failure = nil
        return true
    }
}

struct VodBrowseLive: View {
    let session: FlayerSession
    private var pageActions = VodPageActions()
    @StateObject private var state = FlayerLocal(VodBrowseState())
    private enum Intent { case reload, categories, more }
    @StateObject private var requested = FlayerLocal((serial: 0, intent: Intent.reload))

    init(session: FlayerSession) { self.session = session }

    func wired(_ actions: VodPageActions) -> Self {
        var live = self
        live.pageActions = actions
        return live
    }

    private var active: Bool {
        session.ui.vodPageMode == .browse && (session.attachedPreferences ?? .shared).value.allowsVod(.categoryBrowse)
    }

    private var key: VodBrowseRequestKey {
        let store = session.vod
        let prefs = session.attachedPreferences ?? .shared
        let sources = store.enabledSources
        var selection = session.ui.vodBrowseSelection
        var pausedName: String?
        var retryAt: Date?
        if !sources.contains(where: { $0.id == selection.sourceID }) {
            if let id = selection.sourceID, let date = store.sourceHealth[id]?.retryAt,
               let paused = store.sourceRowsForDisplay.first(where: { $0.id == id && $0.enabled }) {
                pausedName = paused.name
                retryAt = date
            } else {
                selection = VodBrowseSelection(sourceID: sources.first?.id)
            }
        }
        let scope = VodBrowseScope(selection: selection, sources: sources, options: store.supplyOptions,
                                   availability: VodPageAvailability(prefs.value), networkRevision: prefs.vodNetworkRevision,
                                   pausedName: pausedName, retryAt: retryAt)
        return VodBrowseRequestKey(scope: scope, serial: requested.value.serial)
    }

    var body: some View {
        let request = key
        let data = displayed(request)
        return VodBrowseBody(data: data, actions: actions(for: request),
                             currentYear: VodBrowseRules.currentYear(now: Date()))
            .task(id: request) { await load(request) }
            .task(id: request) {
                do { try await Task.sleep(for: DriveListingPhase.skeletonDelay) } catch { return }
                guard current(request), state.value.data.phase == .quiet else { return }
                state.value.data.phase = .skeleton
            }
            .onChange(of: session.vod.selectedTitle?.titleKey) { old, new in
                guard old != nil, new == nil,
                      let id = VodFocusRules.posterToRestore(opened: state.value.opened, shown: data.titles.map(\.id)) else { return }
                state.value.opened = nil
                Task { @MainActor in
                    await Task.yield()
                    guard current(request), session.vod.selectedTitle == nil else { return }
                    state.value.data.restore = VodFocusRestore(id: id, serial: (state.value.data.restore?.serial ?? 0) + 1)
                }
            }
    }

    private func displayed(_ request: VodBrowseRequestKey) -> VodBrowseData {
        let scope = request.scope
        guard state.value.key?.scope == scope else {
            return VodBrowseData(sources: VodBrowseRules.sources(scope.sources), selection: scope.selection, pausedName: scope.pausedName)
        }
        var data = state.value.data
        data.availability = scope.availability
        data.cinemaTitleKeys = VodPageCinema.keys(for: data.titles, enabled: scope.availability.browse && scope.availability.cinema, session: session)
        return data
    }

    private func actions(for request: VodBrowseRequestKey) -> VodBrowseActions {
        var a = VodBrowseActions()
        a.select = { choice in
            guard active, key == request else { return }
            if choice == .customYear {
                Task { @MainActor in await chooseYear(request) }
            } else {
                choose(VodBrowseRules.selecting(choice, in: request.scope.selection))
            }
        }
        a.clearFilters = {
            guard active, key == request else { return }
            choose(VodBrowseSelection(sourceID: request.scope.selection.sourceID))
        }
        a.loadMore = {
            guard current(request), state.value.data.phase == .ready,
                  state.value.data.page < state.value.data.pageCount else { return }
            schedule(.more)
        }
        a.retry = { if current(request) { schedule(.reload) } }
        a.retryCategories = { if current(request) { schedule(.categories) } }
        a.open = { title in
            guard current(request), state.value.data.titles.contains(where: { $0.id == title.id }) else { return }
            state.value.opened = title.id
            pageActions.open(title)
        }
        a.manageSources = { if active { pageActions.manageSources(false) } }
        a.cinemaMenu = pageActions.cinemaMenu
        a.toggleCinema = pageActions.toggleCinema
        return a
    }

    private func schedule(_ intent: Intent) {
        requested.value = (requested.value.serial &+ 1, intent)
    }

    private func choose(_ next: VodBrowseSelection) {
        guard active, next != key.scope.selection else { return }
        session.ui.vodBrowseSelection = next
        schedule(.reload)
    }

    private func chooseYear(_ request: VodBrowseRequestKey) async {
        guard active, key == request else { return }
        let result: String? = await FlayerDialog.run(window: session.window) { finish in
            FlayerTextDialog(title: FL("其他年份"), message: FL("输入 1900 到 2100 之间的年份。"), placeholder: FL("例如：1998"),
                             initial: request.scope.selection.year.map { String($0) } ?? "",
                             validate: { VodBrowseRules.year($0) == nil ? FL("年份要在 1900 到 2100 之间。") : nil }, finish: finish)
        }
        guard let result, let year = VodBrowseRules.year(result), current(request) else { return }
        choose(VodBrowseRules.selecting(.year(year), in: request.scope.selection))
    }

    private func current(_ request: VodBrowseRequestKey) -> Bool {
        !Task.isCancelled && active && key == request && state.value.key == request
    }

    private func read<T: Sendable>(_ request: VodBrowseRequestKey, _ operation: @MainActor () async throws -> T) async throws -> T {
        do { return try await operation() }
        catch {
            guard current(request), VodBrowseRules.shouldRetry(error) else { throw error }
            return try await operation()
        }
    }

    private func load(_ request: VodBrowseRequestKey) async {
        guard !Task.isCancelled, active, key == request else { return }
        let scope = request.scope
        let old = session.ui.vodBrowseSelection
        let replaced = old.sourceID != nil && old.sourceID != scope.selection.sourceID
        if old != scope.selection { session.ui.vodBrowseSelection = scope.selection }
        let nextSource = state.value.pendingReplacement
        state.value.pendingReplacement = nil
        let notice = replaced || (nextSource != nil && nextSource?.id == scope.selection.sourceID)
        state.value.begin(request, more: requested.value.intent == .more, reloadCategories: requested.value.intent == .categories,
                          replacement: notice ? scope.source?.name : nil)
        guard let source = scope.source else {
            state.value.data.phase = .ready
            state.value.data.categories = .loaded([])
            state.value.data.failure = .cooldown(retryAt: scope.retryAt)
            state.value.data.cooldownDuration = VodBrowseRules.duration(until: scope.retryAt, now: Date())
            return
        }
        let store = session.vod
        let s = scope.selection
        if state.value.data.categories == .loading {
            do {
                let categories = try await read(request) { try await store.browseCategories(sourceID: source.id) }
                guard current(request) else { return }
                state.value.data.categories = .loaded(categories)
            } catch {
                guard current(request), !(error is CancellationError) else { return }
                if let e = error as? VodSupplyError, [.disabled, .cooldown, .unknownSource].contains(e) {
                    fail(error, request)
                    return
                }
                state.value.data.categories = .failed((error as? VodClientError)?.errorDescription ?? FL("影视源暂时无法访问"))
            }
            if VodBrowseRules.shouldClearCategory(s.categoryID, categories: state.value.data.categories) {
                choose(VodBrowseRules.selecting(.category(nil), in: s))
                return
            }
        }
        guard current(request) else { return }
        let filter = VodBrowseFilter(categoryID: s.categoryID, year: s.year, genre: s.genre)
        let next = state.value.pages.count + 1
        do {
            let page = try await read(request) { try await store.browseTitles(sourceID: source.id, filter: filter, page: next) }
            guard current(request), state.value.publish(page, for: request, current: key) else { return }
            var watch = state.value.data.watch
            for (index, title) in state.value.data.titles.enumerated() where watch[title.titleKey] == nil {
                watch[title.titleKey] = store.watchSummary(for: title)
                if index % 12 == 11 { await Task.yield(); guard current(request) else { return } }
            }
            state.value.data.watch = watch
        } catch {
            guard current(request), !(error is CancellationError) else { return }
            fail(error, request)
        }
    }

    private func fail(_ error: Error, _ request: VodBrowseRequestKey) {
        if let supply = error as? VodSupplyError {
            switch supply {
            case .invalidOptions: state.value.data.pageCount = state.value.data.page
            case .unknownSource:
                if let replacement = session.vod.enabledSources.first(where: { $0.id != request.scope.selection.sourceID }) {
                    state.value.pendingReplacement = VodBrowseSource(id: replacement.id, name: replacement.name)
                    session.ui.vodBrowseSelection = VodBrowseSelection(sourceID: replacement.id)
                    schedule(.reload)
                    return
                }
            case .disabled: pageActions.selectMode(.search); return
            default: break
            }
        }
        let date = request.scope.selection.sourceID.flatMap { session.vod.sourceHealth[$0]?.retryAt }
        state.value.data.phase = .ready
        state.value.data.failure = VodBrowseRules.failure(for: error, retryAt: date, hasTitles: !state.value.data.titles.isEmpty)
        state.value.data.cooldownDuration = VodBrowseRules.duration(until: date, now: Date())
    }
}
