import AppKit
import SwiftUI

/// What the page asks of whoever hosts it.
struct VodPageActions {
    /// Return in the search field (the text is already trimmed and not empty).
    var submit: (String) -> Void = { _ in }
    /// 重试 / 重试这些源.
    var retryFailed: () -> Void = {}
    /// Opens the source manager; `true` puts the focus in its address field (the empty state's 添加源…).
    var manageSources: (_ focusAddress: Bool) -> Void = { _ in }
    /// A poster card was pressed: the entry point of the detail layer (`VodDetailEntry`).
    var open: (VodTitle) -> Void = { _ in }
    /// 显示更多 asked for the next page of results from the sources.
    var loadMore: () -> Void = {}
    /// The content has scrolled under the home top row (or back).
    var scrolled: (Bool) -> Void = { _ in }
    /// A segment of the mode control was chosen (the live page stores it in `FlayerUIState.vodPageMode`).
    var selectMode: (VodPageMode) -> Void = { _ in }
    var showCharts: () -> Void = {}
    var importSources: () -> Void = {}
    var upcoming: (String?) -> Void = { _ in }
    var toggleCinema: (VodTitle) -> Void = { _ in }
    /// The shared cinema menu owns membership, confirmation and notices. Fixtures have no live menu.
    var cinemaMenu: ((VodTitle) -> AnyView)?
    var applyPreset: () -> Void = {}
    var dismissPreset: () -> Void = {}
    /// A chart stands open as a wall, and how to close it; nil when it has closed. The window asks for it on Escape.
    var wallOpened: ((() -> Void)?) -> Void = { _ in }
}

// MARK: - The big words

/// The page's own sections as one line of big words: 热门, 分类, 追更, 创作者, each present only while its switch is on. With one of them
/// left its name stands there as a title and presses nothing.
struct VodModeWords: View {
    let modes: [VodPageMode]
    let mode: VodPageMode
    /// Without the charts the first section is only a search.
    var charts = true
    let select: (VodPageMode) -> Void

    static func title(_ mode: VodPageMode, charts: Bool) -> String {
        switch mode {
        case .search: charts ? FL("热门") : VodPageRules.modeTitle(.search)
        case .browse, .follow, .creators: VodPageRules.modeTitle(mode)
        }
    }

    var body: some View {
        if VodPageRules.showsModePicker(modes) {
            RoomWords(items: modes.map { RoomWord(id: $0, title: Self.title($0, charts: charts)) },
                      selection: Binding(get: { mode }, set: select), label: FL("影视页内容"))
        } else {
            Text(Self.title(mode, charts: charts)).flayerFont(.roomWord).foregroundStyle(FlayerPalette.textPrimary)
                .padding(.vertical, FlayerSpace.xs)
                .accessibilityAddTraits(.isHeader)
                .flayerLayoutProbe("vod.mode.title")
        }
    }
}

/// Which page of the section is on screen. What stands under the big words is made anew when this changes, and only then: the words
/// themselves stay, because the arrows choose in them and would lose the keyboard with every step.
enum VodRoomPlace: Hashable {
    case charts, wall, browse, follow, creators

    static func of(_ data: VodPageData) -> Self {
        switch data.mode {
        case .search: VodPageRules.content(data) == .charts ? .charts : .wall
        case .browse: .browse
        case .follow: .follow
        case .creators: .creators
        }
    }

    /// The ground is the chart's film, in focus until the page has scrolled; a list leaves it a wider shade; behind a wall it is soft.
    /// `detail`: how clear the detail layer over the page wants the ground, while there is one. The page asks for the same.
    func focus(soft: Bool, wallOpen: Bool, detail: RoomFocus?) -> RoomFocus {
        if let detail { return detail }
        switch self {
        case .charts: return soft || wallOpen ? .soft : .clear
        case .follow: return .list
        case .wall, .browse, .creators: return .soft
        }
    }

    /// These pages name a film of their own; the others stand on the ground they find.
    var namesFilm: Bool { self == .charts || self == .follow }
}

/// Set by a chart that shows all its films: the page then stands on a ground out of focus and starts at its head again.
struct VodChartWallKey: PreferenceKey {
    static let defaultValue = false
    static func reduce(value: inout Bool, nextValue: () -> Bool) { value = value || nextValue() }
}

private struct VodDetailFocusKey: EnvironmentKey { static let defaultValue: RoomFocus? = nil }
private struct VodHeadHeightKey: EnvironmentKey { static let defaultValue: CGFloat = 0 }
private struct VodWallClosingKey: EnvironmentKey { static let defaultValue = 0 }

extension EnvironmentValues {
    /// The detail layer lies over the page and wants the ground this clear; nil while there is none (`VodDetailLayer.focus`).
    var vodDetailFocus: RoomFocus? {
        get { self[VodDetailFocusKey.self] }
        set { self[VodDetailFocusKey.self] = newValue }
    }
    /// The page then names no film, and names it again when the layer has gone.
    var vodPageCovered: Bool { vodDetailFocus != nil }
    /// Raised by Escape in the empty search field while a chart stands open as a wall: the wall closes.
    var vodWallClosing: Int {
        get { self[VodWallClosingKey.self] }
        set { self[VodWallClosingKey.self] = newValue }
    }
    /// What the big words (and a notice under them) take of the first screen.
    var vodHeadHeight: CGFloat {
        get { self[VodHeadHeightKey.self] }
        set { self[VodHeadHeightKey.self] = newValue }
    }
}

/// The film the page stood on before the detail layer took the ground. It lives as long as the session: while something plays that was
/// started in the detail the whole page is taken down, and the detail is still open when it comes back.
@MainActor final class VodGroundFilm {
    var film: RoomSubject?
    /// The detail closed while the page had no ground to give back (the settings lay over it): it is given back when the page has one again.
    var isOwed = false
    static func current(_ session: FlayerSession) -> VodGroundFilm {
        session.slots.value(for: FlayerSessionSlotKey<VodGroundFilm>("vod.groundFilm"), orInsert: { VodGroundFilm() })
    }
}

/// Gives the ground back its film when the detail layer closes over a page that names none (`VodRoomPlace.namesFilm`).
private struct VodGroundKeeper: View {
    let isOn: Bool
    let film: VodGroundFilm?
    @Environment(\.vodPageCovered) private var covered
    @Environment(\.roomStage) private var stage

    var body: some View {
        Color.clear
            .onChange(of: stage?.subject, initial: true) { _, now in
                guard !covered, let now, let film else { return }
                if film.isOwed {
                    film.isOwed = false
                    // Before anything is noted: what stands there is still the film of the detail.
                    if isOn, let own = film.film, own != now { stage?.show(own); return }
                }
                film.film = now
            }
            .onChange(of: covered) { _, isCovered in
                guard !isCovered, let film else { return }
                film.isOwed = stage == nil
                if isOn, let own = film.film { stage?.show(own) }
            }
            // A page that is left without a detail over it remembers nothing for the next visit.
            .onDisappear { if !covered { film?.film = nil; film?.isOwed = false } }
    }
}

// MARK: - The live page

/// The 影视 page (UI spec 1.2): a page of the home column under its top row. It reads `session.vod` and draws `VodPageBody`; every rule it
/// applies is in `VodPageRules`.
struct VodPageView: View {
    let session: FlayerSession
    var actions: VodPageActions
    /// The field in the window's top row.
    var search: VodSearchModel?

    @StateObject private var wait = FlayerLocal(DriveListingPhase.idle)
    /// Counts the searches and retries: the wait clock starts again with each.
    @StateObject private var serial = FlayerLocal(0)
    @StateObject private var limit = FlayerLocal(VodPaging.pageSize)
    @StateObject private var focusRequest = FlayerLocal(0)
    @StateObject private var watch = FlayerLocal<[String: VodTitleWatchSummary]>([:])
    /// The card that opened the detail layer, and the request to give it the focus again when the layer closes.
    @StateObject private var opened = FlayerLocal<String?>(nil)
    @StateObject private var restore = FlayerLocal<VodFocusRestore?>(nil)
    @Environment(\.flayerSnapshot) private var snapshot

    init(session: FlayerSession, actions: VodPageActions, search: VodSearchModel? = nil) {
        self.session = session
        self.actions = actions
        self.search = search
    }

    private var fixture: VodPageFixture? { session.snapshotVodPage }

    /// The title of the detail. Its `titleKey` is another one once the detail has brought the year; the `id` stays.
    private struct OpenDetail: Equatable {
        let id: String, titleKey: String
        init(_ title: VodTitle) { id = title.id; titleKey = title.titleKey }
    }

    private struct ClockKey: Hashable {
        var searching: Bool
        var serial: Int
    }

    @StateObject private var chartsOverResults = FlayerLocal(false)
    @StateObject private var presetFailed = FlayerLocal(false)
    @StateObject private var browseCounts = FlayerLocal<VodModeCounts?>(nil)
    @StateObject private var creatorCounts = FlayerLocal<VodModeCounts?>(nil)
    @StateObject private var creatorSerial = FlayerLocal(0)
    /// 追更 is on screen because the detail that one of its lines opened was closed.
    @StateObject private var returnsToFollow = FlayerLocal(false)

    var body: some View {
        if let fixture {
            VodPageBody(data: fixture.data, draft: .constant(fixture.draft), search: search, focusRequest: 0, restoreFocus: nil, visibleLimit: limit.value,
                        watch: { fixture.watch[$0.titleKey] ?? .empty }, posters: { fixture.posters[$0.id] }, actions: actions,
                        modes: VodPageRules.modes(fixture.data.availability), sections: { mode in
                            if mode == .browse, let browse = fixture.browse {
                                return AnyView(VodBrowseBody(data: browse, posters: { fixture.posters[$0.id] }))
                            }
                            if mode == .follow, let follow = fixture.follow {
                                var shown = VodFollowListActions()
                                shown.picture = { record in fixture.posters[record.title].map { VodFollowPicture(key: record.title, held: $0) } }
                                return AnyView(VodFollowListBody(data: follow, actions: shown))
                            }
                            return AnyView(EmptyView())
                        }, charts: {
                            if let charts = fixture.charts { return AnyView(charts.body) }
                            return AnyView(EmptyView())
                        })
        } else {
            live(session.vod, preferences: session.attachedPreferences ?? .shared)
        }
    }

    private func counts(for mode: VodPageMode, store: VodStore) -> VodModeCounts? {
        switch mode {
        case .search: return nil
        case .browse: return browseCounts.value
        case .creators: return creatorCounts.value
        case .follow:
            let discovery = store.discovery
            _ = discovery.revision
            guard let rows = try? discovery.list(), let events = try? discovery.pendingEvents() else { return nil }
            return .follow(series: rows.count, updated: Set(events.map(\.subscriptionID)).count)
        }
    }

    private func live(_ store: VodStore, preferences: FlayerPreferencesStore) -> some View {
        let prefs = preferences.value
        var availability = VodPageAvailability(prefs)
        availability.presetPrompt = VodPageRules.showsPresetPrompt(prefs, dismissed: session.ui.options.vodPresetPromptDismissed)
        let modes = VodPageRules.modes(availability)
        let mode = VodPageRules.effectiveMode(stored: session.ui.vodPageMode, available: modes)
        let search = mode == .search
        let results = search ? store.results : []
        let visible = Array(results.prefix(VodPaging.visibleCount(total: results.count, limit: limit.value)))
        let variantIDs: Set<String> = availability.variants ? Set(results.lazy.filter(\.hasVariantMatches).map(\.id)) : []
        var data = VodPageData(enabledSourceCount: store.enabledSources.count, query: store.lastSubmittedQuery, phase: store.searchPhase,
                               results: results, failures: store.searchFailures, queriedSourceCount: store.queriedSourceCount,
                               hasMore: store.hasMoreResults, isLoadingMore: store.isLoadingMore, wait: wait.value,
                               searchingSourceCount: store.searchingSourceCount, availability: availability, mode: mode,
                               configuredSourceCount: store.sources.count, answeredSourceCount: store.answeredSourceCount,
                               hasVariantMatches: !variantIDs.isEmpty, variantTitleIDs: variantIDs,
                               cinemaTitleKeys: VodPageCinema.keys(for: visible, enabled: availability.cinema && search, session: session),
                               showsChartsOverResults: chartsOverResults.value, modeCounts: counts(for: mode, store: store))
        data.presetFailed = presetFailed.value
        var wired = actions
        wired.showCharts = { chartsOverResults.value = true }
        wired.submit = { text in
            guard store.isEnabled, !store.enabledSources.isEmpty else { return }
            actions.selectMode(.search)
            startedSearch()
            store.search(text)
        }
        wired.open = { title in
            opened.value = title.id
            VodFollowFocusRequest.current(session).opened = nil
            actions.open(title)
        }
        wired.retryFailed = { serial.value += 1; store.retryFailedSources() }
        wired.loadMore = {
            let step = VodPaging.step(total: store.results.count, limit: limit.value, hasMore: store.hasMoreResults)
            limit.value = step.limit
            if step.loadsNextPage { store.loadMore() }
        }
        wired.dismissPreset = { session.ui.options.vodPresetPromptDismissed = true }
        wired.applyPreset = {
            guard VodPageRules.showsPresetPrompt(preferences.value, dismissed: session.ui.options.vodPresetPromptDismissed) else { return }
            do {
                try VodRecommendedSet.apply(to: preferences)
                AccessibilityNotification.Announcement(FL("已开启推荐的影视功能")).post()
            } catch { presetFailed.value = true }
        }
        let page = VodPageBody(data: data, draft: Binding(get: { store.query }, set: { store.query = $0 }), search: self.search, focusRequest: focusRequest.value,
                               restoreFocus: restore.value, returnsToFollow: returnsToFollow.value, groundFilm: .current(session), visibleLimit: limit.value, watch: { watch.value[$0.titleKey] ?? .empty },
                               posters: nil, actions: wired, modes: modes, sections: section, charts: {
                                   AnyView(VodChartsLive(session: session).onSearch(startedSearch))
                               })
            .onChange(of: modes, initial: true) { _, available in
                if !available.contains(session.ui.vodPageMode) { actions.selectMode(.search) }
            }
            .onChange(of: mode) { _, next in
                if next != .browse { browseCounts.value = nil }
                if next != .creators { creatorCounts.value = nil }
                if next != .follow { returnsToFollow.value = false }
            }
            .onChange(of: availability.charts && data.enabledSourceCount > 0) { _, enabled in
                if !enabled { chartsOverResults.value = false }
            }
            .onChange(of: availability.presetPrompt) { _, offered in
                if !offered { presetFailed.value = false }
            }
            .onPreferenceChange(VodBrowseTotalKey.self) { total in
                Task { @MainActor in
                    guard session.ui.vodPageMode == .browse else { return }
                    browseCounts.value = total.map { .browse(total: $0) }
                }
            }
            .task(id: mode) { if mode == .creators { await readCreators(preferences) } }
            .onReceive(NotificationCenter.default.publisher(for: Notification.Name("Flayer.VodCreators.SummaryChanged"))) { event in
                guard mode == .creators, preferences.creatorGrant != nil,
                      let next = VodPageRules.creatorCounts(event, owner: session) else { return }
                creatorSerial.value &+= 1
                creatorCounts.value = next
            }
        return page
            .onChange(of: session.ui.vodSearchFocus) { focusRequest.value += 1 }
            .task(id: ClockKey(searching: store.searchPhase == .searching, serial: serial.value)) { await runClock(searching: store.searchPhase == .searching) }
            .task(id: visible.map(\.titleKey)) { if search { await refreshWatch(visible, store: store) } }
            .onChange(of: store.selectedTitle.map(OpenDetail.init)) { old, new in
                if let old = old?.titleKey, new == nil {
                    var updated = VodPageWatchCache.invalidating(watch.value, titleKey: old)
                    if let title = visible.first(where: { $0.titleKey == old }) {
                        updated[old] = store.watchSummary(for: title)
                    }
                    watch.value = updated
                }
                // A line of 追更 opened it: back to that line. 搜索 in the detail closes it too, and then the results are the page.
                let row = VodFollowFocusRequest.current(session).takeOpened(closed: old?.id, shown: new?.id)
                if let row, search, store.searchPhase != .searching {
                    returnsToFollow.value = true
                    actions.selectMode(.follow)
                    // As below: the page is enabled again, and the layer that held the keyboard is gone, a moment after.
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) {
                        guard session.ui.vodPageMode == .follow, store.selectedTitle == nil else { return }
                        VodFollowFocusRequest.current(session).id = row
                    }
                    return
                }
                guard search, old != nil, new == nil, let id = VodFocusRules.posterToRestore(opened: opened.value, shown: visible.map(\.id)) else { return }
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) {
                    guard session.ui.vodPageMode == .search, store.selectedTitle == nil, store.results.contains(where: { $0.id == id }) else { return }
                    restore.value = VodFocusRestore(id: id, serial: (restore.value?.serial ?? 0) + 1)
                }
            }
            .onChange(of: store.searchPhase) { old, new in
                if new == .searching && store.results.isEmpty { chartsOverResults.value = false }
                if search, old == .searching, new == .loaded, !store.results.isEmpty, !chartsOverResults.value {
                    let text = VodPageRules.announcement(count: store.results.count, answered: store.answeredSourceCount,
                                                         streaming: prefs.allowsVod(.streamSearch))
                    AccessibilityNotification.Announcement(text).post()
                }
            }
            .onAppear { watch.value = [:] }
            .onDisappear { VodPosterCache.shared.removeAll() }
    }

    private func startedSearch() {
        chartsOverResults.value = false
        watch.value = [:]
        limit.value = VodPaging.pageSize
        serial.value &+= 1
    }

    private func section(_ mode: VodPageMode) -> AnyView {
        switch mode {
        case .browse: AnyView(VodBrowseLive(session: session).wired(actions))
        case .follow: AnyView(VodFollowListLive(session: session))
        case .creators: AnyView(CreatorFollowLive(session: session))
        case .search: AnyView(EmptyView())
        }
    }

    private func readCreators(_ preferences: FlayerPreferencesStore) async {
        guard let grant = preferences.creatorGrant else { return }
        let ticket = creatorSerial.value
        let shelf = session.creatorSubscriptions
        do {
            let creators = try await shelf.creators()
            let feeds = try await shelf.subscriptions()
            guard !Task.isCancelled, ticket == creatorSerial.value, grant == preferences.creatorGrant,
                  session.ui.vodPageMode == .creators else { return }
            creatorCounts.value = .creators(people: creators.count, feeds: feeds.count)
        } catch {
            if !Task.isCancelled && ticket == creatorSerial.value { creatorCounts.value = nil }
        }
    }

    /// The wait of a running search: quiet, then the skeleton, then the slow summary (`VodSearchClock`).
    private func runClock(searching: Bool) async {
        guard searching else { wait.value = .idle; return }
        for step in VodSearchClock.schedule {
            if step.delay > .zero {
                try? await Task.sleep(for: step.delay)
                if Task.isCancelled { return }
            }
            wait.value = step.phase
        }
    }

    /// The watch state of the cards in view, pruned to visible keys so the cache stays bounded across searches.
    private func refreshWatch(_ visible: [VodTitle], store: VodStore) async {
        var next = VodPageWatchCache.pruned(watch.value, keeping: visible.map(\.titleKey))
        var changed = next.count != watch.value.count
        for (index, title) in visible.enumerated() where next[title.titleKey] == nil {
            next[title.titleKey] = store.watchSummary(for: title)
            changed = true
            if index % 12 == 11 { await Task.yield() }
        }
        if changed, !Task.isCancelled { watch.value = next }
    }
}

enum VodPageWatchCache {
    static func pruned(_ cache: [String: VodTitleWatchSummary], keeping keys: [String]) -> [String: VodTitleWatchSummary] {
        let allowed = Set(keys)
        return cache.filter { allowed.contains($0.key) }
    }

    static func invalidating(_ cache: [String: VodTitleWatchSummary], titleKey: String) -> [String: VodTitleWatchSummary] {
        var next = cache
        next.removeValue(forKey: titleKey)
        return next
    }
}

extension VodPageRules {
    static func creatorCounts(_ event: Notification, owner: AnyObject) -> VodModeCounts? {
        guard event.object as AnyObject? === owner, let people = event.userInfo?["creators"] as? Int,
              let feeds = event.userInfo?["feeds"] as? Int, people >= 0 && feeds >= 0 else { return nil }
        return .creators(people: people, feeds: feeds)
    }
}

@MainActor enum VodPageCinema {
    static func keys(for titles: [VodTitle], enabled: Bool, session: FlayerSession) -> Set<String>? {
        guard enabled else { return nil }
        guard !titles.isEmpty else { return [] }
        let cinema = session.cinema
        return Set(titles.compactMap { cinema.isVodTitleInCinema($0.titleKey) ? $0.titleKey : nil })
    }
}

// MARK: - The body

/// The page drawn from plain values: the big words, the notices, and the charts, the wall, a section or one of the empty states. The live
/// page and the render fixtures both feed it. Its search field stands in the window's top row (`search`).
struct VodPageBody: View {
    let data: VodPageData
    @Binding var draft: String
    /// The field in the window's top row; nil without a window's row: the page then draws the field itself.
    var search: VodSearchModel?
    var focusRequest = 0
    /// Puts the focus on a poster again (after the detail layer that the poster opened has closed).
    var restoreFocus: VodFocusRestore?
    /// 追更 comes back as it was left, not at its head.
    var returnsToFollow = false
    /// Remembers the page's film behind the detail layer (`VodGroundFilm`).
    var groundFilm: VodGroundFilm?
    var visibleLimit = VodPaging.pageSize
    var watch: (VodTitle) -> VodTitleWatchSummary = { _ in .empty }
    /// Pictures that stand in for the poster addresses (render fixtures); nil: the cache loads them.
    var posters: ((VodTitle) -> NSImage?)?
    var actions: VodPageActions
    /// The modes the page offers; with 搜索 alone there is no mode control.
    var modes: [VodPageMode] = [.search]
    /// Only invoked for the selected, enabled area, never while another mode is on screen.
    var sections: (VodPageMode) -> AnyView = { _ in AnyView(EmptyView()) }
    var charts: () -> AnyView = { AnyView(EmptyView()) }

    /// What sends the page to another place. It is watched as one value on purpose: two scroll commands in one update write their positions
    /// back in turn, each undoes the other's, and the layout never comes to an end.
    private struct Moment: Equatable {
        var place: VodRoomPlace
        var submits: Int
        var focusRequest: Int
        var query: String
    }

    private final class ScrollMemo: ObservableObject {
        var searchOffset: CGFloat = 0
        var followOffset: CGFloat = 0
    }
    @StateObject private var ownSearch = FlayerLocal(VodSearchModel())
    @StateObject private var keys = VodSearchKeys()
    @StateObject private var memo = ScrollMemo()
    @StateObject private var position = FlayerLocal(ScrollPosition())
    @StateObject private var soft = FlayerLocal(false)
    @StateObject private var wallOpen = FlayerLocal(false)
    @StateObject private var wallClosing = FlayerLocal(0)
    @StateObject private var submits = FlayerLocal(0)
    @StateObject private var wordsHeight = FlayerLocal<CGFloat>(0)
    @StateObject private var headHeight = FlayerLocal<CGFloat>(0)

    @Environment(\.flayerReduceMotion) private var reduceMotion
    @Environment(\.flayerSnapshot) private var snapshot
    @Environment(\.roomFrame) private var windowFrame
    @Environment(\.vodDetailFocus) private var detailFocus
    @FocusState private var focusedPoster: String?

    var body: some View {
        let content = VodPageRules.content(data), place = VodRoomPlace.of(data)
        let field = search ?? ownSearch.value
        let _ = wire(field)
        GeometryReader { proxy in
            let window = windowFrame ?? RoomLayout.frame(windowSize: proxy.size, sidebarHidden: true)
            ScrollViewReader { reader in
                RoomPage(page: 0, focus: place.focus(soft: soft.value || snapshot?.homeScrolled == true, wallOpen: wallOpen.value, detail: detailFocus),
                         scroll: RoomPageScroll(position: Binding(get: { position.value }, set: { position.value = $0 }),
                                                moved: { moved($0, content: content) })) { frame in
                    let above = wordsHeight.value + headHeight.value
                    // A state's container ends at the window's lower edge: its words then stand where a film's title does.
                    let rest = max(FlayerMetrics.vodEmptyAreaMinHeight, proxy.size.height - RoomMetrics.pageTop - above)
                    VStack(alignment: .leading, spacing: 0) {
                        words.onGeometryChange(for: CGFloat.self, of: { $0.size.height }, action: { wordsHeight.value = $0 })
                        ZStack(alignment: .topLeading) {
                            VStack(alignment: .leading, spacing: 0) {
                                head(place, content: content)
                                    .onGeometryChange(for: CGFloat.self, of: { $0.size.height }, action: { headHeight.value = $0 })
                                // 创作者 runs its own scrolling: it gets what is left of the window, and the page has nothing to scroll.
                                region(content).frame(height: place == .creators ? rest : nil, alignment: .top)
                                    .environment(\.vodChartsNarrow, VodPageRules.isNarrow(width: frame.contentWidth))
                                    .environment(\.vodGridInnerWidth, frame.innerWidth)
                                    .environment(\.vodHeadHeight, above)
                                    .environment(\.vodWallClosing, wallClosing.value)
                                    .environment(\.vodEmptyAreaHeight, rest)
                            }
                            // The stack around it would propose its own height, and the pictures would give way to the empty space above.
                            .fixedSize(horizontal: false, vertical: true)
                            .id(place)
                            .transition(FlayerMotion.transition(.page, reduceMotion: reduceMotion))
                        }
                        .animation(FlayerMotion.adaptive(FlayerMotion.page, reduceMotion: reduceMotion), value: place)
                    }
                }
                .coordinateSpace(.named(HomeWallGeometry.space))
                .environment(\.homeWallScroll, HomeWallScroll(viewportHeight: proxy.size.height, scrollTo: { key, anchor in
                    withAnimation(FlayerMotion.optional(FlayerMotion.quick, reduceMotion: reduceMotion)) { reader.scrollTo(key, anchor: anchor) }
                }))
            }
            .overlay(alignment: .top) {
                if search == nil {
                    RoomTopBar(searchWidth: RoomMetrics.searchWidthCinema, lead: window.leadInContent, margin: window.margin) { EmptyView() } search: {
                        VodSearchField(model: field)
                    } trailing: { EmptyView() }
                }
            }
            .background { VodGroundKeeper(isOn: !place.namesFilm, film: groundFilm) }
            .onChange(of: Moment(place: place, submits: submits.value, focusRequest: focusRequest, query: data.query)) { old, next in
                // Back at the results of a search they stand where they were left; every other page begins at its head.
                let moves = old.place != next.place
                let back = moves && old.query == next.query && old.submits == next.submits && old.place != .charts && next.place == .wall && content == .grid
                if !back, next.place == .wall || old.query != next.query { memo.searchOffset = 0 }
                if moves, next.place == .follow, !returnsToFollow { memo.followOffset = 0 }
                position.value.scrollTo(y: back ? memo.searchOffset : moves && next.place == .follow && returnsToFollow ? memo.followOffset : 0)
                guard moves else { return }
                soft.value = false; wallOpen.value = false; actions.scrolled(false)
                if snapshot == nil { AccessibilityNotification.LayoutChanged().post() }
            }
            .onPreferenceChange(VodChartWallKey.self) { open in
                Task { @MainActor in
                    guard wallOpen.value != open else { return }
                    wallOpen.value = open
                    position.value.scrollTo(y: 0)
                }
            }
            // Whatever closes the wall, another page too: a way to close it that stays behind would swallow every later Escape.
            .onChange(of: wallOpen.value) { _, open in actions.wallOpened(open ? { wallClosing.value += 1 } : nil) }
            .onChange(of: draft, initial: true) { _, text in if field.text != text { field.text = text } }
            .onChange(of: VodPageRules.searchEnabled(data), initial: true) { _, enabled in field.isEnabled = enabled }
            .onChange(of: focusRequest) { field.focusRequest += 1 }
            .onAppear { if detailFocus == nil, VodPageRules.focusesSearchOnEntry(data) { field.wantsFocus = true } }
            .animation(FlayerMotion.optional(FlayerMotion.standard, reduceMotion: reduceMotion), value: content)
            .animation(FlayerMotion.optional(FlayerMotion.standard, reduceMotion: reduceMotion), value: data.availability.presetPrompt)
            .animation(FlayerMotion.optional(FlayerMotion.standard, reduceMotion: reduceMotion), value: VodPageRules.showsVariantNotice(data))
            .onChange(of: restoreFocus) { _, request in if let request { focusedPoster = request.id } }
            .onDisappear { actions.wallOpened(nil) }
        }
    }

    private func moved(_ y: CGFloat, content: VodPageContent) {
        if data.mode == .search && content == .grid { memo.searchOffset = max(0, y) }
        if data.mode == .follow { memo.followOffset = max(0, y) }
        actions.scrolled(HomeLayout.isScrolled(contentOffsetY: y))
        let isSoft = HomeLayout.isSoft(offset: y)
        if soft.value != isSoft { soft.value = isSoft }
    }

    // MARK: The search field

    static let sourceSymbol = "square.stack.3d.up"

    /// The field runs these with the page as it is now: they are renewed with every evaluation. They take what they need and never the page itself,
    /// which owns `keys`.
    private func wire(_ field: VodSearchModel) {
        let draft = $draft
        keys.typed = { draft.wrappedValue = $0 }
        keys.submit = { [data, actions, submits] in
            guard VodPageRules.searchEnabled(data), let text = VodPageRules.submission(from: draft.wrappedValue) else { return }
            submits.value += 1
            actions.submit(text)
        }
        keys.escape = { [data, actions, wallOpen, wallClosing] composing in
            switch VodPageRules.escape(text: draft.wrappedValue, composing: composing, data: data) {
            case .clear: draft.wrappedValue = ""; return true
            case .charts: actions.showCharts(); return true
            case .ignored:
                guard wallOpen.value, !composing else { return false }
                wallClosing.value += 1
                return true
            }
        }
        field.keys = keys
    }

    // MARK: Head

    private var words: some View {
        VodModeWords(modes: modes, mode: data.mode, charts: data.availability.charts) { next in
            // 热门 pressed over the results of a search goes back to the charts.
            if next == .search, data.mode == .search, VodPageRules.offersCharts(data) { actions.showCharts() } else { actions.selectMode(next) }
        }
    }

    /// Under the big words: what the section holds in numbers, over a wall of results its title, and the notices.
    private func head(_ place: VodRoomPlace, content: VodPageContent) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            if data.mode != .search { summaryText.padding(.top, RoomMetrics.pageTitleGap) }
            if place == .wall, VodPageRules.showsResultsTitle(content) { resultsTitle.padding(.top, RoomMetrics.wordsBodyGap) }
            Group {
                if data.mode == .search || data.mode == .browse { recommendation }
                if data.mode == .search, content != .charts { notice; variantNotice }
            }
            .padding(.top, FlayerSpace.md)
        }
        .padding(.bottom, RoomMetrics.wordsBodyGap)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    /// The wall of a search is named after what was searched for; how much was found, or how far the search is, stands beside it.
    var resultsTitle: some View {
        let name = Text(data.query).flayerFont(.roomPage).foregroundStyle(FlayerPalette.textPrimary).lineLimit(1).truncationMode(.middle)
            .help(data.query).accessibilityAddTraits(.isHeader).flayerLayoutProbe("vod.results.title")
        return ViewThatFits(in: .horizontal) {
            HStack(alignment: .firstTextBaseline, spacing: FlayerSpace.md) {
                name
                summaryText.fixedSize(horizontal: true, vertical: false)
                Spacer(minLength: 0)
                if VodPageRules.offersCharts(data) { chartsLink }
            }
            VStack(alignment: .leading, spacing: FlayerSpace.xs) {
                name
                summaryText
                if VodPageRules.offersCharts(data) { chartsLink }
            }
        }
    }

    var chartsLink: some View {
        FlayerPillButton(title: FL("今日放送与热门"), style: .ghost, size: .compact, action: actions.showCharts)
            .environment(\.flayerGhostPillAlignsText, true)
            .fixedSize()
            .flayerLayoutProbe("vod.results.charts")
    }

    /// One quiet line: the numbers and, while a search runs, a small spinner. Its height is kept while there is nothing to say yet.
    var summaryText: some View {
        let summary = VodPageRules.summary(data)
        return HStack(spacing: FlayerSpace.gap) {
            Text(VodPageRules.caption(data) ?? " ").flayerFont(.roomCaption).monospacedDigit().foregroundStyle(FlayerPalette.textSecondary)
                .lineLimit(summary == .slow ? nil : 1).truncationMode(.tail)
                .fixedSize(horizontal: false, vertical: summary == .slow)
                .flayerFullText(VodPageRules.summaryText(mode: data.mode, data: data, full: true))
            if VodPageRules.showsSpinner(data) {
                VodBusySpinner().accessibilityHidden(true)
            }
        }
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(.updatesFrequently)
        .accessibilityHidden(VodPageRules.caption(data) == nil)
        .flayerLayoutProbe("vod.summary")
    }

    var recommendationNotice: FlayerInlineNotice {
        FlayerInlineNotice(text: data.presetFailed ? VodRecommendedSet.failureText : VodRecommendedSet.promptText,
                           actions: [FlayerNoticeAction(title: FL("开启推荐功能"), isPrimary: true, action: actions.applyPreset),
                                     FlayerNoticeAction(title: FL("不用了"), action: actions.dismissPreset)])
    }

    @ViewBuilder private var recommendation: some View {
        if data.availability.presetPrompt {
            recommendationNotice
                .help(VodRecommendedSet.promptHelp)
                .accessibilityHint(VodRecommendedSet.promptHelp)
                .frame(maxWidth: RoomMetrics.lineWidth, alignment: .leading)
                .transition(FlayerMotion.transition(.fade, reduceMotion: reduceMotion))
        }
    }

    @ViewBuilder private func region(_ content: VodPageContent) -> some View {
        switch data.mode {
        case .search: VodStateArea { height in area(content, height: height) }
        case .browse:
            if data.enabledSourceCount == 0 { VodStateArea { height in area(content, height: height) } }
            else { sections(.browse) }
        case .follow, .creators:
            sections(data.mode)
        }
    }

    @ViewBuilder private var variantNotice: some View {
        if VodPageRules.showsVariantNotice(data) {
            HStack(spacing: FlayerSpace.gap) {
                Image(systemName: "info.circle").font(.flayerGlyph(FlayerGlyph.sm)).accessibilityHidden(true)
                Text(FL("部分结果来自简繁转换后的关键词")).flayerFont(.roomCaption)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .foregroundStyle(FlayerPalette.textSecondary)
            .transition(FlayerMotion.transition(.fade, reduceMotion: reduceMotion))
        }
    }

    // MARK: Notice

    @ViewBuilder private var notice: some View {
        if let notice = VodPageRules.failureNotice(data) {
            FlayerInlineNotice(text: VodPageRules.noticeText(notice),
                               actions: (notice.canRetry ? [FlayerNoticeAction(title: FL("重试这些源"), action: actions.retryFailed)] : [])
                                   + [FlayerNoticeAction(title: FL("管理源")) { actions.manageSources(false) }])
                .frame(maxWidth: RoomMetrics.lineWidth, alignment: .leading)
                .transition(FlayerMotion.transition(.fade, reduceMotion: reduceMotion))
        }
    }

    // MARK: Area

    @ViewBuilder private func area(_ content: VodPageContent, height: CGFloat) -> some View {
        switch content {
        case .noSources:
            FlayerEmptyState(symbol: Self.sourceSymbol, title: FL("还没有影视源"), message: FL("影视源由你自己添加。Flayer 不带任何内置源。"),
                             actionTitle: FL("添加影视源…"), action: { actions.manageSources(true) }, minHeight: height,
                             actionStyle: .prominent, scale: .adaptive,
                             secondActionTitle: VodPageRules.offersImport(data) ? FL("导入 TVBox 配置…") : nil,
                             secondAction: actions.importSources, secondActionStyle: .secondary)
                .frame(maxWidth: .infinity).frame(height: height)
        case .noUsableSources:
            FlayerEmptyState(symbol: Self.sourceSymbol, title: FL("没有可用的影视源"),
                             message: FL("已添加的源都已停用、被隐藏或已自动停用。打开“源”查看。"),
                             actionTitle: FL("管理源"), action: { actions.manageSources(false) }, scale: .adaptive)
                .frame(maxWidth: .infinity).frame(height: height)
        case .charts:
            charts()
        case .first:
            FlayerEmptyState(symbol: "magnifyingglass", title: FL("搜索想看的片子"),
                             message: VodPageRules.firstStateMessage(sourceCount: data.enabledSourceCount), scale: .adaptive)
                .frame(maxWidth: .infinity).frame(height: height)
        case .blank:
            Color.clear.frame(height: FlayerMetrics.vodBlankAreaHeight)
        case .skeleton:
            VodSkeletonGrid()
        case .grid:
            resultsGrid
        case .noResults:
            FlayerEmptyState(symbol: "film", title: FL("没有找到“\(verbatim: data.query)”"),
                             message: FL("换个说法试试，比如只搜片名的前几个字，或去掉季数。"),
                             actionTitle: VodPageRules.showsUpcomingAction(data) ? FL("提前追更…") : nil,
                             action: { actions.upcoming(data.query) }, actionStyle: .secondary, scale: .adaptive)
                .frame(maxWidth: .infinity).frame(height: height)
        case .allFailed:
            FlayerEmptyState(symbol: "wifi.exclamationmark", title: FL("所有源都连不上"), message: FL("检查网络，或在“源”里测试一下每个源。"),
                             actionTitle: FL("重试"), action: actions.retryFailed, scale: .adaptive,
                             secondActionTitle: FL("管理源"), secondAction: { actions.manageSources(false) })
                .frame(maxWidth: .infinity).frame(height: height)
        }
    }

    private var resultsGrid: some View {
        let total = data.results.count
        let shown = data.results.prefix(VodPaging.visibleCount(total: total, limit: visibleLimit))
        return VStack(alignment: .leading, spacing: FlayerSpace.xl) {
            VodPosterGrid(titles: Array(shown)) { title, reserve in
                let variant = data.availability.variants && data.variantTitleIDs.contains(title.id)
                VodPosterCard(title: title, card: VodPageRules.card(for: title, watch: watch(title), variant: variant), picture: posters?(title),
                              loadsPicture: posters == nil, reserveTitleLines: reserve) { actions.open(title) }
                    .focused($focusedPoster, equals: title.id)
                    .vodPageMenu(title: title, cinemaTitleKeys: VodPageRules.showsCinemaAction(data) ? data.cinemaTitleKeys : nil,
                                 actions: actions)
            }
            if VodPaging.showsMore(total: total, limit: visibleLimit, hasMore: data.hasMore) {
                HStack {
                    Spacer(minLength: 0)
                    FlayerPillButton(title: FL("显示更多"), style: .secondary, size: .compact, isEnabled: !data.isLoadingMore) { actions.loadMore() }
                    Spacer(minLength: 0)
                }
            }
        }
        .padding(.bottom, FlayerMetrics.homeBottomInset)
    }
}

/// Hands on the height an empty state may take (the page knows it, and it changes with the head above).
private struct VodStateArea<Content: View>: View {
    @ViewBuilder let content: (CGFloat) -> Content
    @Environment(\.vodEmptyAreaHeight) private var height
    var body: some View { content(height) }
}

extension View {
    func vodPageMenu(title: VodTitle, cinemaTitleKeys: Set<String>?, actions: VodPageActions) -> some View {
        contextMenu {
            Button(FL("查看详情")) { actions.open(title) }
            if let cinemaTitleKeys {
                Divider()
                if let menu = actions.cinemaMenu { menu(title) }
                else {
                    Button(CinemaMenuItems.title(isInCinema: cinemaTitleKeys.contains(title.titleKey))) { actions.toggleCinema(title) }
                }
            }
        }
    }
}

// MARK: - Poster grid

/// Outside a room page the wall shares the old home wall's count and tile width; a room page has its own (`RoomLayout.Frame.wall`).
enum VodPosterRows {
    static func columnCount(width: CGFloat) -> Int { HomeLayout.columnCount(innerWidth: width) }

    static func reservations(titles: [String], columns: Int, titleWidth: CGFloat, textScale: CGFloat) -> [Bool] {
        DriveGridMetrics.rowReservesSecondTitleLine(titles: titles, columns: columns, titleWidth: titleWidth, textScale: textScale)
    }

    static func shelfReservesTitleLines(titles: [String], textScale: CGFloat) -> Bool {
        DriveGridMetrics.needsTwoTitleLines(titles: titles, titleWidth: FlayerMetrics.posterWidth, textScale: textScale)
    }
}

private struct VodGridInnerWidthKey: EnvironmentKey {
    static let defaultValue = 2 * FlayerMetrics.homeTileMin + FlayerMetrics.homeTileGap
}
private struct VodEmptyAreaHeightKey: EnvironmentKey { static let defaultValue = FlayerMetrics.vodEmptyAreaMinHeight }

extension EnvironmentValues {
    var vodGridInnerWidth: CGFloat {
        get { self[VodGridInnerWidthKey.self] }
        set { self[VodGridInnerWidthKey.self] = newValue }
    }
    var vodEmptyAreaHeight: CGFloat {
        get { self[VodEmptyAreaHeightKey.self] }
        set { self[VodEmptyAreaHeightKey.self] = newValue }
    }
}

/// The page supplies the first width. A non-overlay scroller can reduce the width ultimately proposed to the grid.
struct VodPosterWall<Cells: View>: View {
    @ViewBuilder var cells: (Int, CGFloat) -> Cells
    @Environment(\.vodGridInnerWidth) private var initialWidth
    @Environment(\.roomFrame) private var frame
    @StateObject private var measuredWidth = FlayerLocal<CGFloat?>(nil)

    var body: some View {
        let width = measuredWidth.value ?? initialWidth
        let columns = frame?.wall.columns ?? VodPosterRows.columnCount(width: width)
        let tileWidth = frame?.wall.posterWidth ?? HomeLayout.tileWidth(innerWidth: width, columns: columns)
        let item = GridItem(.fixed(tileWidth), spacing: frame?.pictureGap ?? FlayerMetrics.homeTileGap, alignment: .top)
        LazyVGrid(columns: Array(repeating: item, count: columns), alignment: .leading, spacing: FlayerSpace.xl) {
            cells(columns, tileWidth)
        }
        .frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)
        .onGeometryChange(for: CGFloat.self, of: { $0.size.width }, action: { measuredWidth.value = $0 })
    }
}

/// Width-independent measurements belong to the grid's lifetime, not a body evaluation.
@MainActor final class VodPosterTitleWidthCache: ObservableObject {
    private var cached: (titles: [String], textScale: CGFloat, widths: [CGFloat])?
    private(set) var measurementCount = 0

    func reservations(titles: [String], columns: Int, titleWidth: CGFloat, textScale: CGFloat) -> [Bool] {
        let widths: [CGFloat]
        if let cached, cached.titles == titles, cached.textScale == textScale {
            widths = cached.widths
        } else {
            widths = DriveGridMetrics.titleWidths(titles: titles, textScale: textScale)
            cached = (titles, textScale, widths)
            measurementCount &+= 1
        }
        return DriveGridMetrics.rowReservesSecondTitleLine(titleWidths: widths, columns: columns, titleWidth: titleWidth)
    }
}

struct VodPosterGrid<Cell: View>: View {
    let titles: [VodTitle]
    @ViewBuilder var cell: (VodTitle, Bool) -> Cell
    @Environment(\.flayerTextScale) private var textScale
    @StateObject private var titleWidthCache = VodPosterTitleWidthCache()

    var body: some View {
        let names = titles.map(\.title)
        VodPosterWall { columns, tileWidth in
            let reserve = titleWidthCache.reservations(titles: names, columns: columns, titleWidth: tileWidth, textScale: textScale)
            ForEach(Array(titles.enumerated()), id: \.element.id) { index, title in
                cell(title, reserve[index / columns])
            }
        }
    }
}

// MARK: - Poster card

/// One card of the grid: the design system's poster tile with the source-count chip over its bottom-leading corner.
struct VodPosterCard: View {
    let title: VodTitle
    let card: VodCardModel
    var picture: NSImage?
    /// The picture comes from the poster cache (false: only `picture` is shown).
    var loadsPicture = true
    var reserveTitleLines = false
    let open: () -> Void

    @Environment(\.vodPosterCache) private var cache
    @StateObject private var loaded = FlayerLocal<(url: URL, image: NSImage)?>(nil)

    /// A card far out of sight is thrown away and made anew on the way back. What is here already stands on it at once and does not fade in again.
    private var poster: NSImage? {
        guard loadsPicture, let url = title.posterURL else { return nil }
        if let loaded = loaded.value, loaded.url == url { return loaded.image }
        return cache.held(url)
    }

    private var pictureChip: ((Bool) -> AnyView)? {
        if !card.isVariantMatch {
            return card.chip.map { text in { _ in AnyView(VodSourceChip(text: text)) } }
        }
        return { _ in AnyView(
            ViewThatFits(in: .horizontal) {
                HStack(spacing: FlayerSpace.xs) { chips }
                VStack(alignment: .leading, spacing: FlayerSpace.xs) { chips }
            }
            .flayerPosterCornerPadding(FlayerSpace.sm)
        ) }
    }

    @ViewBuilder private var chips: some View {
        VodSourceChip(text: FL("繁简"), inset: false)
        if let chip = card.chip { VodSourceChip(text: chip, inset: false) }
    }

    func posterTile(image: NSImage?) -> FlayerPosterTile {
        FlayerPosterTile(title: card.title, caption: card.caption, image: image, progress: card.progress, isFinished: card.isFinished,
                         placeholderSymbol: "film", placeholderText: card.title, help: card.help, titleLineLimit: 2, reserveTitleLines: reserveTitleLines,
                         pictureChip: pictureChip,
                         spokenValueOverride: card.spokenValue, action: open)
    }

    var body: some View {
        posterTile(image: picture ?? poster)
            .task(id: title.posterURL) {
                // It runs each time the card comes into sight, also with the poster on it.
                guard loadsPicture, picture == nil, let url = title.posterURL, loaded.value?.url != url,
                      let image = await cache.image(for: url), !Task.isCancelled else { return }
                loaded.value = (url, image)
            }
    }
}

/// `3 个源` over a poster: the text style and the size of `FlayerBadge` (micro, 0.3 tracking, `gap` by `xxs` padding, the badge's height),
/// in white on the on-video HUD fill, which is readable on any picture.
struct VodSourceChip: View {
    let text: String
    var inset = true

    var body: some View {
        Text(text).flayerFont(.micro).tracking(0.3).lineLimit(1).minimumScaleFactor(0.8)
            .foregroundStyle(FlayerPalette.OnVideo.text)
            .padding(.horizontal, FlayerSpace.gap).padding(.vertical, FlayerSpace.xxs)
            .frame(minHeight: FlayerMetrics.badgeHeight)
            .background(Capsule().fill(FlayerPalette.OnVideo.hudFill))
            .flayerLayoutProbe("vod.poster.chip." + text)
            .flayerPosterCornerPadding(inset ? FlayerSpace.sm : 0)
            .fixedSize(horizontal: false, vertical: true)
            .accessibilityHidden(true)
    }
}

// MARK: - Skeleton

/// Twelve poster-shaped blocks (2:3, the quiet fill) with two bars under each, in the grid's own columns. Static: nothing moves.
struct VodSkeletonGrid: View {
    var body: some View {
        VodPosterWall { _, _ in
            ForEach(0..<FlayerMetrics.vodSkeletonCount, id: \.self) { index in
                VodPosterSkeleton(probeID: "vod.loading.grid.\(index)")
            }
        }
        .accessibilityHidden(true)
    }
}

/// One skeleton for wall cells and shelves. Centre the painted bar inside the geometry reader, not just its container.
struct VodPosterSkeleton: View {
    let probeID: String

    var body: some View {
        VStack(spacing: FlayerSpace.sm) {
            RoundedRectangle(cornerRadius: FlayerRadius.sm, style: .continuous).fill(FlayerPalette.quietFill)
                .aspectRatio(FlayerMetrics.posterAspect, contentMode: .fit)
                .flayerLayoutProbe("\(probeID).picture")
            bar(0.7, id: "title")
            bar(0.45, id: "caption")
        }
    }

    private func bar(_ fraction: CGFloat, id: String) -> some View {
        GeometryReader { proxy in
            RoundedRectangle(cornerRadius: FlayerRadius.xxs, style: .continuous).fill(FlayerPalette.quietFill)
                .frame(width: proxy.size.width * fraction)
                .flayerLayoutProbe("\(probeID).\(id)")
                .frame(maxWidth: .infinity, alignment: .center)
        }
        .frame(height: FlayerMetrics.vodSkeletonBarHeight)
    }
}
