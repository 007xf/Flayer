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
}

// MARK: - The mode control

/// The segments under the page header: 搜索, 分类, 追更, 关注, each present only while its switch is on. With 搜索 alone nothing is drawn,
/// so the page is the one it always was.
struct VodPageModePicker: View {
    let modes: [VodPageMode]
    let mode: VodPageMode
    let select: (VodPageMode) -> Void

    @Environment(\.flayerTextScale) private var textScale

    static func title(_ mode: VodPageMode) -> String { VodPageRules.modeTitle(mode) }

    var body: some View {
        if VodPageRules.showsModePicker(modes) {
            let items = modes.map { FlayerSegmentItem(value: $0, title: Self.title($0)) }
            let natural = FlayerFit.segmentedNaturalWidth(titles: items.map(\.title), symbols: items.map(\.symbol),
                                                          style: .caption, scale: textScale, compact: false)
            FlayerFittingSegmented(label: FL("影视页内容"), selection: Binding(get: { mode }, set: select),
                                   items: items, compact: false, menuForm: .compact, menuAlignment: .leading)
                .frame(maxWidth: natural, alignment: .leading)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.bottom, FlayerSpace.lg)
        }
    }
}

// MARK: - The live page

/// The 影视 page (UI spec 1.2): a page of the home column under its top row. It reads `session.vod` and draws `VodPageBody`; every rule it
/// applies is in `VodPageRules`.
struct VodPageView: View {
    let session: FlayerSession
    var actions: VodPageActions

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

    init(session: FlayerSession, actions: VodPageActions) {
        self.session = session
        self.actions = actions
    }

    private var fixture: VodPageFixture? { session.snapshotVodPage }

    private struct ClockKey: Hashable {
        var searching: Bool
        var serial: Int
    }

    @StateObject private var chartsOverResults = FlayerLocal(false)
    @StateObject private var presetFailed = FlayerLocal(false)
    @StateObject private var browseCounts = FlayerLocal<VodModeCounts?>(nil)
    @StateObject private var creatorCounts = FlayerLocal<VodModeCounts?>(nil)
    @StateObject private var creatorSerial = FlayerLocal(0)

    var body: some View {
        if let fixture {
            VodPageBody(data: fixture.data, draft: .constant(fixture.draft), focusRequest: 0, restoreFocus: nil, visibleLimit: limit.value,
                        watch: { fixture.watch[$0.titleKey] ?? .empty }, posters: { fixture.posters[$0.id] }, actions: actions,
                        modes: VodPageRules.modes(fixture.data.availability), sections: { mode in
                            if mode == .browse, let browse = fixture.browse {
                                return AnyView(VodBrowseBody(data: browse, posters: { fixture.posters[$0.id] }))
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
        let page = VodPageBody(data: data, draft: Binding(get: { store.query }, set: { store.query = $0 }), focusRequest: focusRequest.value,
                               restoreFocus: restore.value, visibleLimit: limit.value, watch: { watch.value[$0.titleKey] ?? .empty },
                               posters: nil, actions: wired, modes: modes, sections: section, charts: {
                                   AnyView(VodChartsLive(session: session).onSearch(startedSearch))
                               })
            .onChange(of: modes, initial: true) { _, available in
                if !available.contains(session.ui.vodPageMode) { actions.selectMode(.search) }
            }
            .onChange(of: mode) { _, next in
                if next != .browse { browseCounts.value = nil }
                if next != .creators { creatorCounts.value = nil }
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
            .onChange(of: store.selectedTitle?.titleKey) { old, new in
                if let old, new == nil {
                    var updated = VodPageWatchCache.invalidating(watch.value, titleKey: old)
                    if let title = visible.first(where: { $0.titleKey == old }) {
                        updated[old] = store.watchSummary(for: title)
                    }
                    watch.value = updated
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

/// The page drawn from plain values: header (title, summary, search field, 源), the partial-failure notice, and the grid or one of the
/// empty states. The live page and the render fixtures both feed it.
struct VodPageBody: View {
    let data: VodPageData
    @Binding var draft: String
    var focusRequest = 0
    /// Puts the focus on a poster again (after the detail layer that the poster opened has closed).
    var restoreFocus: VodFocusRestore?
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

    private final class ScrollMemo: ObservableObject {
        var searchOffset: CGFloat = 0
    }
    @StateObject private var memo = ScrollMemo()
    @StateObject private var position = FlayerLocal(ScrollPosition())

    @Environment(\.flayerReduceMotion) private var reduceMotion
    @FocusState private var focusedPoster: String?

    var body: some View {
        GeometryReader { proxy in
            let narrow = VodPageRules.isNarrow(width: proxy.size.width)
            let margin = narrow ? FlayerSpace.lg : FlayerMetrics.homeMargin
            let content = VodPageRules.content(data)
            let height = max(proxy.size.height - FlayerMetrics.homeTopRowHeight - FlayerMetrics.vodEmptyAreaReserve, FlayerMetrics.vodEmptyAreaMinHeight)
            FlayerScrollView {
                VStack(alignment: .leading, spacing: 0) {
                    header(narrow: narrow)
                    modePicker(narrow: narrow)
                    if data.mode == .search || data.mode == .browse { recommendation }
                    region(content, height: height)
                        .environment(\.vodChartsNarrow, narrow)
                        .environment(\.vodPosterColumns, VodPosterRows.columnCount(width: proxy.size.width - 2 * margin))
                        .transition(FlayerMotion.transition(.fade, reduceMotion: reduceMotion))
                }
                .padding(.horizontal, margin)
                .padding(.top, FlayerMetrics.homeTopRowHeight + FlayerSpace.xs)
                .padding(.bottom, FlayerMetrics.homeBottomInset)
                .frame(maxWidth: .infinity, minHeight: proxy.size.height, alignment: .topLeading)
            }
            .scrollPosition(Binding(get: { position.value }, set: { position.value = $0 }))
            .onScrollGeometryChange(for: CGFloat.self, of: { $0.contentOffset.y + $0.contentInsets.top }, action: { _, offset in
                if data.mode == .search && content == .grid { memo.searchOffset = max(0, offset) }
            })
            .onChange(of: data.mode) { _, next in
                position.value.scrollTo(y: next == .search && content == .grid ? memo.searchOffset : 0)
            }
            .onChange(of: focusRequest) { _, _ in position.value.scrollTo(y: 0) }
            .onScrollGeometryChange(for: Bool.self, of: { geometry in
                HomeLayout.isScrolled(contentOffsetY: geometry.contentOffset.y, topInset: geometry.contentInsets.top)
            }, action: { _, isScrolled in actions.scrolled(isScrolled) })
            .animation(FlayerMotion.optional(FlayerMotion.standard, reduceMotion: reduceMotion), value: content)
            .animation(FlayerMotion.optional(FlayerMotion.standard, reduceMotion: reduceMotion), value: data.mode)
            .animation(FlayerMotion.optional(FlayerMotion.standard, reduceMotion: reduceMotion), value: data.availability.presetPrompt)
            .animation(FlayerMotion.optional(FlayerMotion.standard, reduceMotion: reduceMotion), value: VodPageRules.showsVariantNotice(data))
            .onChange(of: restoreFocus) { _, request in if let request { focusedPoster = request.id } }
        }
    }

    // MARK: Header

    private func header(narrow: Bool) -> some View {
        headerLayout(narrow: narrow, title: title, field: searchField, sources: sourceButton(narrow: narrow),
                     summary: summaryText, link: chartsLink)
    }

    @ViewBuilder func sourceButton(narrow: Bool) -> some View {
        if narrow {
            FlayerIconButton(symbol: "server.rack", label: FL("源"), size: FlayerMetrics.rowButton) { actions.manageSources(false) }
                .accessibilityHint(FL("管理影视源"))
        } else {
            FlayerPillButton(title: FL("源"), symbol: "server.rack", style: .secondary, size: .compact) { actions.manageSources(false) }
                .accessibilityHint(FL("管理影视源"))
        }
    }

    /// Independent stacks keep the summary directly under the heading even when the link is taller.
    @ViewBuilder func headerLayout(narrow: Bool, title: some View, field: some View, sources: some View,
                                   summary: some View, link: some View) -> some View {
        let hasSummary = VodPageRules.summaryText(mode: data.mode, data: data) != nil || VodPageRules.showsSpinner(data)
        let hasChartsLink = VodPageRules.offersCharts(data)
        if narrow {
            VStack(alignment: .leading, spacing: FlayerSpace.sm) {
                HStack(alignment: .center, spacing: FlayerSpace.md) {
                    title
                    Spacer(minLength: 0)
                    sources
                }
                field.frame(maxWidth: .infinity)
                if hasChartsLink {
                    ViewThatFits(in: .horizontal) {
                        HStack(spacing: FlayerSpace.sm) {
                            summary.fixedSize(horizontal: true, vertical: false)
                            Spacer(minLength: 0)
                            link.fixedSize(horizontal: true, vertical: false)
                                .environment(\.flayerGhostPillAlignsText, true)
                        }
                        VStack(alignment: .leading, spacing: FlayerSpace.xs) {
                            summary
                            link
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                } else if hasSummary {
                    summary
                }
            }
            .padding(.bottom, hasSummary || hasChartsLink ? FlayerSpace.md : FlayerSpace.lg)
        } else {
            HStack(alignment: .top, spacing: FlayerSpace.md) {
                VStack(alignment: .leading, spacing: FlayerSpace.xxs) {
                    title.fixedSize(horizontal: true, vertical: false)
                    if hasSummary { summary }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                VStack(alignment: .trailing, spacing: FlayerSpace.xxs) {
                    HStack(spacing: FlayerSpace.sm) {
                        field.frame(idealWidth: FlayerMetrics.vodSearchFieldWidth, maxWidth: FlayerMetrics.vodSearchFieldWidth)
                            .layoutPriority(1)
                        sources.fixedSize(horizontal: true, vertical: false)
                            .layoutPriority(2)
                    }
                    if hasChartsLink {
                        link.fixedSize(horizontal: true, vertical: false)
                            .environment(\.flayerGhostPillAlignsText, true)
                    }
                }
                .layoutPriority(1)
                .padding(.top, FlayerSpace.xxs)
            }
            .padding(.bottom, FlayerSpace.md)
        }
    }

    var title: some View {
        Text(FL("影视")).flayerFont(.sectionTitle).foregroundStyle(FlayerPalette.textPrimary)
            .lineLimit(1)
            .accessibilityAddTraits(.isHeader)
    }

    var searchField: some View {
        FlayerField(placeholder: FL("搜索片名"), text: $draft, style: .search, autofocus: VodPageRules.focusesSearchOnEntry(data),
                    minHeight: FlayerMetrics.compactFieldHeight, onSubmit: submit, focusRequest: focusRequest)
            .disabled(!VodPageRules.searchEnabled(data))
            .onKeyPress(.escape) {
                switch VodPageRules.escape(text: draft, composing: FlayerInputOwnership.composingForCurrentEvent, data: data) {
                case .clear: draft = ""; return .handled
                case .charts: actions.showCharts(); return .handled
                case .ignored: return .ignored
                }
            }
    }

    private func submit() {
        guard VodPageRules.searchEnabled(data), let text = VodPageRules.submission(from: draft) else { return }
        memo.searchOffset = 0
        position.value.scrollTo(y: 0)
        actions.submit(text)
    }

    @ViewBuilder private func modePicker(narrow: Bool) -> some View {
        if narrow && VodPageRules.showsModePicker(modes) {
            FlayerSegmentPopup(label: FL("影视页内容"), selection: Binding(get: { data.mode }, set: actions.selectMode),
                               items: modes.map { ($0, VodPageRules.modeTitle($0)) }, form: .compact)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.bottom, FlayerSpace.lg)
        } else {
            VodPageModePicker(modes: modes, mode: data.mode, select: actions.selectMode)
        }
    }

    var chartsLink: some View {
        FlayerPillButton(title: FL("今日放送与热门"), style: .ghost, size: .compact, action: actions.showCharts)
    }

    /// The line under the title: the summary and, while a search runs, a small spinner.
    var summaryText: some View {
        let summary = VodPageRules.summary(data)
        return HStack(spacing: FlayerSpace.gap) {
            if let text = VodPageRules.summaryText(mode: data.mode, data: data) {
                Text(text).flayerFont(.cardCaption).foregroundStyle(FlayerPalette.textSecondary)
                    .lineLimit(summary == .slow ? nil : 1).truncationMode(.tail)
                    .fixedSize(horizontal: false, vertical: summary == .slow)
                    .flayerFullText(VodPageRules.summaryText(mode: data.mode, data: data, full: true))
            }
            if VodPageRules.showsSpinner(data) {
                VodBusySpinner().accessibilityHidden(true)
            }
        }
        .frame(minHeight: FlayerMetrics.chipHeight - FlayerSpace.sm)
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(.updatesFrequently)
    }

    @ViewBuilder private var recommendation: some View {
        if data.availability.presetPrompt {
            FlayerInlineNotice(text: data.presetFailed ? VodRecommendedSet.failureText : VodRecommendedSet.promptText,
                               actions: [FlayerNoticeAction(title: FL("不用了"), action: actions.dismissPreset),
                                         FlayerNoticeAction(title: FL("开启推荐功能"), action: actions.applyPreset)])
                .help(VodRecommendedSet.promptHelp)
                .accessibilityHint(VodRecommendedSet.promptHelp)
                .padding(.bottom, FlayerSpace.md)
                .transition(FlayerMotion.transition(.fade, reduceMotion: reduceMotion))
        }
    }

    @ViewBuilder private func region(_ content: VodPageContent, height: CGFloat) -> some View {
        switch data.mode {
        case .search:
            notice
            if VodPageRules.showsVariantNotice(data) {
                HStack(spacing: FlayerSpace.gap) {
                    Image(systemName: "info.circle").font(.flayerGlyph(FlayerGlyph.sm)).accessibilityHidden(true)
                    Text(FL("部分结果来自简繁转换后的关键词")).flayerFont(.cardCaption)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .foregroundStyle(FlayerPalette.textSecondary)
                .padding(.bottom, FlayerSpace.md)
                .transition(FlayerMotion.transition(.fade, reduceMotion: reduceMotion))
            }
            area(content, height: height)
        case .browse:
            if data.enabledSourceCount == 0 { area(content, height: height) }
            else { sections(.browse) }
        case .follow, .creators:
            sections(data.mode)
        }
    }

    // MARK: Notice

    @ViewBuilder private var notice: some View {
        if let notice = VodPageRules.failureNotice(data) {
            FlayerInlineNotice(text: VodPageRules.noticeText(notice),
                               actions: (notice.canRetry ? [FlayerNoticeAction(title: FL("重试这些源"), action: actions.retryFailed)] : [])
                                   + [FlayerNoticeAction(title: FL("管理源")) { actions.manageSources(false) }])
                .padding(.bottom, FlayerSpace.md)
                .transition(FlayerMotion.transition(.fade, reduceMotion: reduceMotion))
        }
    }

    // MARK: Area

    @ViewBuilder private func area(_ content: VodPageContent, height: CGFloat) -> some View {
        switch content {
        case .noSources:
            FlayerEmptyState(symbol: "server.rack", title: FL("还没有影视源"), message: FL("影视源由你自己添加。Flayer 不带任何内置源。"),
                             actionTitle: FL("添加影视源…"), action: { actions.manageSources(true) }, minHeight: height,
                             actionStyle: .prominent, scale: .adaptive,
                             secondActionTitle: VodPageRules.offersImport(data) ? FL("导入 TVBox 配置…") : nil,
                             secondAction: actions.importSources, secondActionStyle: .secondary)
                .frame(maxWidth: .infinity).frame(height: height)
        case .noUsableSources:
            FlayerEmptyState(symbol: "server.rack", title: FL("没有可用的影视源"),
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
    }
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

/// Match the adaptive grid's fixed-width posters. A long title affects its row only.
enum VodPosterRows {
    static func columnCount(width: CGFloat) -> Int {
        let gap = FlayerSpace.md
        return max(1, Int((max(0, width) + gap) / (FlayerMetrics.posterWidth + gap)))
    }

    static func reservations(titles: [String], columns: Int, textScale: CGFloat) -> [Bool] {
        DriveGridMetrics.rowReservesSecondTitleLine(titles: titles, columns: columns, titleWidth: FlayerMetrics.posterWidth,
                                                     textScale: textScale)
    }

    static func shelfReservesTitleLines(titles: [String], textScale: CGFloat) -> Bool {
        DriveGridMetrics.needsTwoTitleLines(titles: titles, titleWidth: FlayerMetrics.posterWidth, textScale: textScale)
    }
}

private struct VodPosterColumnsKey: EnvironmentKey { static let defaultValue = 1 }

private extension EnvironmentValues {
    var vodPosterColumns: Int {
        get { self[VodPosterColumnsKey.self] }
        set { self[VodPosterColumnsKey.self] = newValue }
    }
}

struct VodPosterGrid<Cell: View>: View {
    let titles: [VodTitle]
    @ViewBuilder var cell: (VodTitle, Bool) -> Cell
    @Environment(\.flayerTextScale) private var textScale
    @Environment(\.vodPosterColumns) private var initialColumns
    @StateObject private var measuredColumns = FlayerLocal<Int?>(nil)

    var body: some View {
        let columns = measuredColumns.value ?? initialColumns
        let reserve = VodPosterRows.reservations(titles: titles.map(\.title), columns: columns, textScale: textScale)
        LazyVGrid(columns: [GridItem(.adaptive(minimum: FlayerMetrics.posterWidth, maximum: FlayerMetrics.posterWidth),
                                     spacing: FlayerSpace.md, alignment: .top)], alignment: .leading, spacing: FlayerSpace.xl) {
            ForEach(Array(titles.enumerated()), id: \.element.id) { index, title in
                cell(title, reserve[index / columns])
            }
        }
        // The page supplies the first layout. A non-overlay scroller can reduce the actual grid width.
        .onGeometryChange(for: Int.self, of: { VodPosterRows.columnCount(width: $0.size.width) },
                          action: { measuredColumns.value = $0 })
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

    @StateObject private var loaded = FlayerLocal<NSImage?>(nil)

    private var pictureChip: ((Bool) -> AnyView)? {
        if !card.isVariantMatch {
            return card.chip.map { text in { _ in AnyView(VodSourceChip(text: text)) } }
        }
        return { _ in AnyView(
            ViewThatFits(in: .horizontal) {
                HStack(spacing: FlayerSpace.xs) { chips }
                VStack(alignment: .leading, spacing: FlayerSpace.xs) { chips }
            }
            .padding(FlayerSpace.sm)
        ) }
    }

    @ViewBuilder private var chips: some View {
        VodSourceChip(text: FL("繁简"), inset: false)
        if let chip = card.chip { VodSourceChip(text: chip, inset: false) }
    }

    var body: some View {
        FlayerPosterTile(title: card.title, caption: card.caption, image: picture ?? loaded.value, progress: card.progress, isFinished: card.isFinished,
                         placeholderSymbol: "film", help: card.help, textAlignment: .leading, titleLineLimit: 2, reserveTitleLines: reserveTitleLines,
                         pictureChip: pictureChip,
                         spokenValueOverride: card.spokenValue, action: open)
            .task(id: title.posterURL) {
                loaded.value = nil
                guard loadsPicture, picture == nil, let url = title.posterURL else { return }
                let image = await VodPosterCache.shared.image(for: url)
                if !Task.isCancelled { loaded.value = image }
            }
    }
}

/// `3 个源` over a poster: the text style and the size of `FlayerBadge` (micro, 0.3 tracking, `gap` by `xxs` padding, the badge's height),
/// in white on the on-video HUD fill, which is readable on any picture.
struct VodSourceChip: View {
    let text: String
    var inset = true

    var body: some View {
        Text(text).flayerFont(.micro).tracking(0.3).lineLimit(1)
            .foregroundStyle(FlayerPalette.OnVideo.text)
            .padding(.horizontal, FlayerSpace.gap).padding(.vertical, FlayerSpace.xxs)
            .frame(minHeight: FlayerMetrics.badgeHeight)
            .background(Capsule().fill(FlayerPalette.OnVideo.hudFill))
            .padding(inset ? FlayerSpace.sm : 0)
            .fixedSize()
            .accessibilityHidden(true)
    }
}

// MARK: - Skeleton

/// Twelve poster-shaped blocks (2:3, the quiet fill) with two bars under each, in the grid's own columns. Static: nothing moves.
struct VodSkeletonGrid: View {
    var body: some View {
        LazyVGrid(columns: [GridItem(.adaptive(minimum: FlayerMetrics.posterWidth, maximum: FlayerMetrics.posterWidth), spacing: FlayerSpace.md, alignment: .top)],
                  alignment: .leading, spacing: FlayerSpace.xl) {
            ForEach(0..<FlayerMetrics.vodSkeletonCount, id: \.self) { _ in
                VStack(alignment: .leading, spacing: FlayerSpace.sm) {
                    RoundedRectangle(cornerRadius: FlayerRadius.sm, style: .continuous).fill(FlayerPalette.quietFill)
                        .aspectRatio(FlayerMetrics.posterAspect, contentMode: .fit)
                    bar(0.7)
                    bar(0.45)
                }
            }
        }
        .accessibilityHidden(true)
    }

    private func bar(_ fraction: CGFloat) -> some View {
        GeometryReader { proxy in
            RoundedRectangle(cornerRadius: FlayerRadius.xxs, style: .continuous).fill(FlayerPalette.quietFill)
                .frame(width: proxy.size.width * fraction)
        }
        .frame(height: FlayerMetrics.vodSkeletonBarHeight)
    }
}
