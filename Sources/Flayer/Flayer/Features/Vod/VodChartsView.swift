import AppKit
import SwiftUI

// MARK: - Data and rules

struct VodChartCard: Identifiable, Equatable {
    let id: Int
    let kind: VodChartKind
    let title: String
    let caption: String?
    let rankChip: String?
    let posterURL: URL?
    let spokenValue: String
}

enum VodChartsPhase: Equatable { case quiet, skeleton, ready, refreshing }
enum VodChartsFailure: Equatable { case unavailable, staleCache(fetchedAt: Date), entryExpired }

struct VodChartsData: Equatable {
    var weekday: Int
    var today: Int
    var calendar: [VodChartCard]?
    var popular: [VodChartCard]?
    var movies: [VodChartCard]? = nil
    var tvSeries: [VodChartCard]? = nil
    var variety: [VodChartCard]? = nil
    var animeOnly = false
    var phase: VodChartsPhase = .quiet
    var failure: VodChartsFailure?
    var hasMediaShelves: Bool {
        !(movies ?? []).isEmpty || !(tvSeries ?? []).isEmpty || !(variety ?? []).isEmpty
    }
    var hasAnimeShelves: Bool { calendar != nil || popular != nil }
    var hasPages: Bool { (calendar != nil && popular != nil) || movies != nil || tvSeries != nil || variety != nil }
    var allowsUpcoming = false
    var narrow = false
    var enabledSources = 0
}

enum VodChartsRules {
    static func showsCharts(_ page: VodPageData) -> Bool {
        guard page.mode == .search, page.availability.charts, page.enabledSourceCount > 0 else { return false }
        return (page.phase == .idle && page.results.isEmpty) || (page.showsChartsOverResults && !page.results.isEmpty)
    }

    /// Calendar symbols are Sunday first; the provider numbers Monday 1 and Sunday 7.
    static func weekdayItems(today: Int, symbols: [String], fullNames: [String] = []) -> [FlayerSegmentItem<Int>] {
        (1...7).map { day in
            let index = day % 7
            let symbol = symbols.indices.contains(index) ? symbols[index] : String(day)
            let full = fullNames.indices.contains(index) ? fullNames[index] : symbol
            return FlayerSegmentItem(value: day, title: day == today ? FL("今天") : symbol,
                                     accessibilityLabel: day == today ? FL("今天") + ", " + full : full)
        }
    }

    static func weekdayItems(today: Int) -> [FlayerSegmentItem<Int>] {
        var calendar = Calendar(identifier: .gregorian)
        calendar.locale = FlayerL10n.locale
        return weekdayItems(today: today, symbols: calendar.shortWeekdaySymbols, fullNames: calendar.weekdaySymbols)
    }

    static func caption(entry: VodChartEntry) -> String? {
        var parts = [String]()
        if let year = entry.year { parts.append(String(year)) }
        let original = entry.originalTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        if !original.isEmpty && original != entry.title { parts.append(original) }
        if let score = entry.score, score.isFinite {
            let value = score.formatted(.number.precision(.fractionLength(1)).locale(FlayerL10n.locale))
            parts.append(FL("评分 \(verbatim: value)"))
        }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }

    static func card(from entry: VodChartEntry, kind: VodChartKind) -> VodChartCard {
        let caption = caption(entry: entry)
        let rank = kind == .popular ? entry.rank.flatMap { $0 > 0 ? FL("第 \($0) 名") : nil } : nil
        return VodChartCard(id: entry.id, kind: kind, title: entry.title, caption: caption, rankChip: rank, posterURL: entry.posterURL,
                            spokenValue: [caption, rank].compactMap { $0 }.joined(separator: ", "))
    }

    static func notice(_ error: VodChartsFailure, now: Date, animeOnly: Bool = true) -> String {
        switch error {
        case .unavailable:
            return animeOnly
                ? FL("无法载入今日放送与热门。Bangumi 暂时无法访问。")
                : FL("无法载入热门榜单，请稍后重试。")
        case .entryExpired: return FL("榜单已更新，请重新选择。")
        case .staleCache(let fetchedAt):
            let formatter = RelativeDateTimeFormatter()
            formatter.locale = FlayerL10n.locale
            let time = formatter.localizedString(for: fetchedAt, relativeTo: now)
            return FL("无法刷新，显示的是 \(verbatim: time)的结果。")
        }
    }

    static func attribution(for data: VodChartsData) -> String {
        if !data.animeOnly && data.hasMediaShelves && data.hasAnimeShelves {
            return FL("数据来自 TMDB 与 Bangumi。")
        }
        if !data.animeOnly && data.hasMediaShelves {
            return FL("数据来自 TMDB。")
        }
        return FL("数据来自 Bangumi，只包含动画。")
    }
}

/// One task owns the active chart responses. A user changing weekday only asks for the calendar; the pair is published together.
struct VodChartsRequest: Equatable {
    enum Reason: Equatable { case initial, weekday, refresh, expired }
    var weekday: Int
    var reason: Reason = .initial
    var serial = 0
    var animeOnly = false

    func next(_ reason: Reason, day: Int? = nil, animeOnly: Bool? = nil) -> Self {
        Self(weekday: day ?? weekday, reason: reason, serial: serial &+ 1, animeOnly: animeOnly ?? self.animeOnly)
    }
}

struct VodChartsState {
    var data: VodChartsData
    private var calendarPage: VodChartPage?
    private var popularPage: VodChartPage?
    private var moviesPage: VodChartPage?
    private var tvSeriesPage: VodChartPage?
    private var varietyPage: VodChartPage?
    private var loadedWeekday: Int?

    init(today: Int, animeOnly: Bool = false) {
        data = VodChartsData(weekday: today, today: today, animeOnly: animeOnly)
    }

    var popular: VodChartPage? { popularPage }
    var movies: VodChartPage? { moviesPage }
    var tvSeries: VodChartPage? { tvSeriesPage }
    var variety: VodChartPage? { varietyPage }

    mutating func begin(_ request: VodChartsRequest) {
        data.weekday = request.weekday
        data.animeOnly = request.animeOnly
        data.failure = nil
        data.phase = data.hasPages ? .refreshing : .quiet
    }

    /// Keep the original entry from this exact shelf. Distinct shelves can contain matching numeric IDs.
    func entry(for card: VodChartCard) -> VodChartEntry? {
        let page: VodChartPage? = switch card.kind {
        case .calendar: calendarPage
        case .popular: popularPage
        case .movies: moviesPage
        case .tvSeries: tvSeriesPage
        case .variety: varietyPage
        }
        return page?.entries.first { $0.id == card.id && VodChartsRules.card(from: $0, kind: card.kind) == card }
    }

    mutating func publish(calendar: VodChartPage, popular: VodChartPage, for request: VodChartsRequest, current: VodChartsRequest) {
        publishAll(calendar: calendar, popular: popular, movies: nil, tvSeries: nil, variety: nil, for: request, current: current)
    }

    mutating func publishAll(
        calendar: VodChartPage?,
        popular: VodChartPage?,
        movies: VodChartPage?,
        tvSeries: VodChartPage?,
        variety: VodChartPage?,
        for request: VodChartsRequest,
        current: VodChartsRequest
    ) {
        guard request == current else { return }
        calendarPage = calendar
        popularPage = popular
        moviesPage = request.animeOnly ? nil : movies
        tvSeriesPage = request.animeOnly ? nil : tvSeries
        varietyPage = request.animeOnly ? nil : variety
        loadedWeekday = request.weekday
        data.weekday = request.weekday
        data.animeOnly = request.animeOnly
        data.calendar = calendar?.entries.map { VodChartsRules.card(from: $0, kind: .calendar) }
        data.popular = popular?.entries.map { VodChartsRules.card(from: $0, kind: .popular) }
        data.movies = moviesPage?.entries.map { VodChartsRules.card(from: $0, kind: .movies) }
        data.tvSeries = tvSeriesPage?.entries.map { VodChartsRules.card(from: $0, kind: .tvSeries) }
        data.variety = varietyPage?.entries.map { VodChartsRules.card(from: $0, kind: .variety) }
        data.failure = request.reason == .expired ? .entryExpired : nil
        data.phase = .ready
    }

    mutating func failed(_ request: VodChartsRequest, current: VodChartsRequest) {
        guard request == current else { return }
        let existingDates = [calendarPage, popularPage, moviesPage, tvSeriesPage, varietyPage].compactMap { $0?.fetchedAt }
        if let oldest = existingDates.min(), let loadedWeekday {
            data.weekday = loadedWeekday
            data.failure = .staleCache(fetchedAt: oldest)
        } else {
            data.failure = .unavailable
        }
        data.phase = .ready
    }
}

struct VodChartsActions {
    var selectWeekday: (Int) -> Void = { _ in }
    var refresh: () -> Void = {}
    var retry: () -> Void = {}
    var open: (VodChartCard) -> Void = { _ in }
    var upcoming: (VodChartCard) -> Void = { _ in }
}

// MARK: - The live shelves

struct VodChartsLive: View {
    let session: FlayerSession
    private var startedSearch: () -> Void = {}
    @StateObject private var state: FlayerLocal<VodChartsState>
    @StateObject private var request: FlayerLocal<VodChartsRequest>

    init(session: FlayerSession) {
        self.session = session
        let today = VodDiscoveryCenter.bangumiWeekday(on: Date())
        let animeOnly = (session.attachedPreferences ?? .shared).value.vodSupply.options.animeOnlyCharts
        _state = StateObject(wrappedValue: FlayerLocal(VodChartsState(today: today, animeOnly: animeOnly)))
        _request = StateObject(wrappedValue: FlayerLocal(VodChartsRequest(weekday: today, animeOnly: animeOnly)))
    }

    func onSearch(_ started: @escaping () -> Void) -> Self {
        var copy = self
        copy.startedSearch = started
        return copy
    }

    /// Check the live grant again before handling a click from an already-open menu.
    private var preferences: FlayerPreferences { (session.attachedPreferences ?? .shared).value }
    private var animeOnly: Bool { preferences.vodSupply.options.animeOnlyCharts }
    private var active: Bool {
        preferences.allowsVod(.homeRankings) && session.ui.vodPageMode == .search && !session.vod.enabledSources.isEmpty
    }

    var body: some View {
        let key = request.value
        let data = displayed
        return VodChartsBody(data: data, now: Date(), actions: actions)
            .task(id: key) { await load(key) }
            .task(id: key) {
                guard !data.hasPages else { return }
                do { try await Task.sleep(for: DriveListingPhase.skeletonDelay) } catch { return }
                guard !Task.isCancelled, key == request.value, active, state.value.data.phase == .quiet else { return }
                state.value.data.phase = .skeleton
            }
            .onChange(of: animeOnly) { _, newValue in
                guard active, request.value.animeOnly != newValue else { return }
                request.value = request.value.next(.initial, day: state.value.data.weekday, animeOnly: newValue)
            }
    }

    private var displayed: VodChartsData {
        var data = state.value.data
        data.animeOnly = animeOnly
        data.allowsUpcoming = preferences.allowsVod(.upcomingSubscriptions)
        data.enabledSources = session.vod.enabledSources.count
        return data
    }

    private var actions: VodChartsActions {
        var a = VodChartsActions()
        a.selectWeekday = { day in
            guard active, (1...7).contains(day), day != state.value.data.weekday else { return }
            request.value = request.value.next(.weekday, day: day, animeOnly: animeOnly)
        }
        a.refresh = refresh
        a.retry = refresh
        a.open = { card in
            guard active, let entry = state.value.entry(for: card) else { return }
            do {
                try session.vod.searchChartEntry(entry, from: card.kind)
                startedSearch()
            } catch VodFollowError.disabled {
                return
            } catch {
                request.value = request.value.next(.expired, day: state.value.data.weekday, animeOnly: animeOnly)
            }
        }
        a.upcoming = { card in
            Task { @MainActor in
                guard active, preferences.allowsVod(.upcomingSubscriptions), let entry = state.value.entry(for: card) else { return }
                _ = await VodUpcomingDialog.present(session: session, title: entry.title, year: entry.year)
            }
        }
        return a
    }

    private func refresh() {
        guard active else { return }
        request.value = request.value.next(.refresh, day: state.value.data.weekday, animeOnly: animeOnly)
    }

    private func load(_ key: VodChartsRequest) async {
        guard !Task.isCancelled, key == request.value, active else { return }
        state.value.begin(key)
        let discovery = session.vod.discovery
        let refresh = key.reason == .refresh
        if key.animeOnly {
            do {
                let calendar: VodChartPage
                let popular: VodChartPage
                if key.reason == .weekday, let old = state.value.popular {
                    calendar = try await discovery.chart(.calendar, weekday: key.weekday)
                    popular = old
                } else {
                    async let daily = discovery.chart(.calendar, weekday: key.weekday, refresh: refresh)
                    async let hot = discovery.chart(.popular, refresh: refresh)
                    (calendar, popular) = try await (daily, hot)
                }
                guard !Task.isCancelled, active else { return }
                state.value.publishAll(calendar: calendar, popular: popular, movies: nil, tvSeries: nil, variety: nil,
                                       for: key, current: request.value)
            } catch VodFollowError.disabled {
                return
            } catch {
                guard !Task.isCancelled, active else { return }
                state.value.failed(key, current: request.value)
            }
            return
        }

        // All-media mode: fetch TMDB (movies, TV dramas, variety) and Bangumi (anime calendar + popular) concurrently.
        // Either provider failing independently still shows the other provider's shelves cleanly.
        if key.reason == .weekday, let oldPopular = state.value.popular {
            do {
                let calendar = try await discovery.chart(.calendar, weekday: key.weekday)
                guard !Task.isCancelled, active else { return }
                state.value.publishAll(calendar: calendar, popular: oldPopular,
                                       movies: state.value.movies, tvSeries: state.value.tvSeries, variety: state.value.variety,
                                       for: key, current: request.value)
            } catch VodFollowError.disabled {
                return
            } catch {
                guard !Task.isCancelled, active else { return }
                state.value.failed(key, current: request.value)
            }
            return
        }

        async let dailyResult: Result<VodChartPage, Error> = {
            do { return .success(try await discovery.chart(.calendar, weekday: key.weekday, refresh: refresh)) }
            catch { return .failure(error) }
        }()
        async let hotResult: Result<VodChartPage, Error> = {
            do { return .success(try await discovery.chart(.popular, refresh: refresh)) }
            catch { return .failure(error) }
        }()
        async let moviesResult: Result<VodChartPage, Error> = {
            do { return .success(try await discovery.chart(.movies, refresh: refresh)) }
            catch { return .failure(error) }
        }()
        async let tvResult: Result<VodChartPage, Error> = {
            do { return .success(try await discovery.chart(.tvSeries, refresh: refresh)) }
            catch { return .failure(error) }
        }()
        async let varietyResult: Result<VodChartPage, Error> = {
            do { return .success(try await discovery.chart(.variety, refresh: refresh)) }
            catch { return .failure(error) }
        }()

        let (daily, hot, movies, tv, variety) = await (dailyResult, hotResult, moviesResult, tvResult, varietyResult)
        guard !Task.isCancelled, active else { return }
        for result in [daily, hot, movies, tv, variety] {
            if case .failure(VodFollowError.disabled) = result { return }
        }
        let calPage = try? daily.get()
        let popPage = try? hot.get()
        let movPage = try? movies.get()
        let tvPage = try? tv.get()
        let varPage = try? variety.get()
        if calPage != nil || popPage != nil || movPage != nil || tvPage != nil || varPage != nil {
            state.value.publishAll(calendar: calPage, popular: popPage, movies: movPage, tvSeries: tvPage, variety: varPage,
                                   for: key, current: request.value)
        } else {
            state.value.failed(key, current: request.value)
        }
    }
}

// MARK: - Presentation

struct VodChartsFixture {
    var data: VodChartsData
    var now: Date
    var posters: [Int: NSImage] = [:]

    @MainActor var body: some View {
        VodChartsBody(data: data, now: now, posters: { posters[$0.id] })
    }
}

private struct VodChartsNarrowKey: EnvironmentKey { static let defaultValue = false }

extension EnvironmentValues {
    var vodChartsNarrow: Bool {
        get { self[VodChartsNarrowKey.self] }
        set { self[VodChartsNarrowKey.self] = newValue }
    }
}

struct VodChartsBody: View {
    let data: VodChartsData
    let now: Date
    var posters: ((VodChartCard) -> NSImage?)?
    var actions = VodChartsActions()
    @Environment(\.flayerReduceMotion) private var reduceMotion
    @Environment(\.vodChartsNarrow) private var narrow
    @Environment(\.flayerTextScale) private var textScale
    @FocusState private var calendarFocus: Int?
    @FocusState private var popularFocus: Int?
    @FocusState private var moviesFocus: Int?
    @FocusState private var tvSeriesFocus: Int?
    @FocusState private var varietyFocus: Int?

    var body: some View {
        VStack(alignment: .leading, spacing: FlayerSpace.md) {
            if let failure = data.failure {
                FlayerInlineNotice(text: VodChartsRules.notice(failure, now: now, animeOnly: data.animeOnly),
                                   actions: failure == .entryExpired ? [] : [FlayerNoticeAction(title: FL("重试"), action: actions.retry)])
            }
            if data.failure == .unavailable {
                FlayerEmptyState(symbol: "magnifyingglass", title: FL("搜索想看的片子"),
                                 message: VodPageRules.firstStateMessage(sourceCount: data.enabledSources), scale: .adaptive)
                    .frame(maxWidth: .infinity).frame(height: FlayerMetrics.vodEmptyAreaMinHeight)
            } else if data.phase != .quiet {
                VStack(alignment: .leading, spacing: FlayerSpace.xl) {
                    if !data.animeOnly {
                        if data.phase == .skeleton || !(data.movies ?? []).isEmpty {
                            shelf(.movies, title: FL("热门电影"), cards: data.movies ?? [], focus: $moviesFocus,
                                  showsStandaloneRefresh: data.calendar == nil)
                        }
                        if data.phase == .skeleton || !(data.tvSeries ?? []).isEmpty {
                            shelf(.tvSeries, title: FL("热门剧集"), cards: data.tvSeries ?? [], focus: $tvSeriesFocus)
                        }
                        if data.phase == .skeleton || !(data.variety ?? []).isEmpty {
                            shelf(.variety, title: FL("热门综艺"), cards: data.variety ?? [], focus: $varietyFocus)
                        }
                    }
                    if data.phase == .skeleton || data.animeOnly || data.calendar != nil {
                        shelf(.calendar, title: FL("今日放送"), cards: data.calendar ?? [], focus: $calendarFocus)
                    }
                    if data.phase == .skeleton || data.animeOnly || data.popular != nil {
                        let animeHotTitle = (!data.animeOnly && data.hasMediaShelves) ? FL("热门动漫") : FL("热门")
                        shelf(.popular, title: animeHotTitle, cards: data.popular ?? [], focus: $popularFocus)
                    }
                }
                .transition(FlayerMotion.transition(.fade, reduceMotion: reduceMotion))
                Text(VodChartsRules.attribution(for: data)).flayerFont(.caption).foregroundStyle(FlayerPalette.textTertiary)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .animation(FlayerMotion.optional(FlayerMotion.standard, reduceMotion: reduceMotion), value: data.phase)
        .animation(FlayerMotion.optional(FlayerMotion.standard, reduceMotion: reduceMotion), value: data.weekday)
        .animation(FlayerMotion.optional(FlayerMotion.standard, reduceMotion: reduceMotion), value: data.animeOnly)
    }

    private struct Block: Identifiable { let id: Int }

    @ViewBuilder private func shelf(_ kind: VodChartKind, title: String, cards: [VodChartCard],
                                    focus: FocusState<Int?>.Binding, showsStandaloneRefresh: Bool = false) -> some View {
        if data.phase == .skeleton {
            FlayerShelf(title: title, titleStyle: .title, items: (0..<7).map { Block(id: $0) }, itemWidth: FlayerMetrics.posterWidth,
                        spacing: FlayerSpace.md) { _ in
                VodChartSkeleton().accessibilityHidden(true)
            } accessory: {
                if kind == .calendar { controls }
                else if showsStandaloneRefresh { refreshButton }
            }
        } else if cards.isEmpty {
            VStack(alignment: .leading, spacing: FlayerMetrics.sectionHeaderGap) {
                HStack(alignment: .firstTextBaseline) {
                    FlayerSectionHeader(title: title, count: nil, titleStyle: .title)
                    if kind == .calendar { controls }
                    else if showsStandaloneRefresh { refreshButton }
                }
                VodChartSkeleton().frame(width: FlayerMetrics.posterWidth).hidden()
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .overlay(alignment: .leading) {
                        Text(kind == .calendar ? FL("这一天没有放送") : FL("暂时没有热门条目"))
                            .flayerFont(.cardCaption).foregroundStyle(FlayerPalette.textSecondary)
                    }
            }
        } else {
            let reserve = VodPosterRows.shelfReservesTitleLines(titles: cards.map(\.title), textScale: textScale)
            FlayerShelf(title: title, titleStyle: .title, items: cards, itemWidth: FlayerMetrics.posterWidth,
                        spacing: FlayerSpace.md, focusedID: focus.wrappedValue) { card in
                VodChartTile(card: card, picture: posters?(card), loadsPicture: posters == nil, reserveTitleLines: reserve) { actions.open(card) }
                    .focused(focus, equals: card.id)
                    .accessibilityHint(FL("搜索这部影视"))
                    .contextMenu {
                        Button(FL("搜索“\(verbatim: card.title)”")) { actions.open(card) }
                        if data.allowsUpcoming { Button(FL("提前追更…")) { actions.upcoming(card) } }
                    }
                    .onKeyPress(keys: [.leftArrow, .rightArrow]) { key in
                        guard key.modifiers.isEmpty, let index = cards.firstIndex(where: { $0.id == card.id }) else { return .ignored }
                        let next = key.key == .leftArrow ? index - 1 : index + 1
                        guard cards.indices.contains(next) else { return .ignored }
                        focus.wrappedValue = cards[next].id
                        return .handled
                    }
            } accessory: {
                if kind == .calendar { controls }
                else if showsStandaloneRefresh { refreshButton }
            }
            .transition(FlayerMotion.transition(.fade, reduceMotion: reduceMotion))
        }
    }

    @ViewBuilder private var refreshButton: some View {
        let loading = data.phase == .skeleton || data.phase == .refreshing
        if data.phase == .refreshing {
            VodBusySpinner().frame(width: FlayerMetrics.rowButton, height: FlayerMetrics.rowButton)
                .accessibilityElement().accessibilityLabel(FL("刷新今日放送与热门"))
                .accessibilityAddTraits(.isButton).disabled(true)
        } else {
            FlayerIconButton(symbol: "arrow.clockwise", label: FL("刷新今日放送与热门"), size: FlayerMetrics.rowButton,
                             isEnabled: !loading, action: actions.refresh)
        }
    }

    private var controls: some View {
        let segments = VodChartsRules.weekdayItems(today: data.today)
        let selection = Binding(get: { data.weekday }, set: actions.selectWeekday)
        return HStack(spacing: FlayerSpace.sm) {
            Group {
                if narrow || data.narrow {
                    FlayerSegmentPopup(label: FL("星期"), selection: selection, items: segments.map { ($0.value, $0.title) }, form: .compact)
                        .accessibilityValue(segments.first(where: { $0.value == data.weekday })?.accessibilityLabel ?? "")
                } else {
                    FlayerFittingSegmented(label: FL("星期"), selection: selection, items: segments, compact: true,
                                           menuForm: .compact, menuAlignment: .trailing)
                }
            }
            .disabled(data.phase == .skeleton)
            refreshButton
        }
    }
}

private struct VodChartTile: View {
    let card: VodChartCard
    let picture: NSImage?
    let loadsPicture: Bool
    let reserveTitleLines: Bool
    let open: () -> Void
    @StateObject private var poster = FlayerLocal<NSImage?>(nil)

    private var placeholderSymbol: String {
        switch card.kind {
        case .calendar: return "calendar"
        case .popular: return "chart.bar"
        case .movies: return "film"
        case .tvSeries: return "tv"
        case .variety: return "sparkles.tv"
        }
    }

    var body: some View {
        FlayerPosterTile(title: card.title, caption: card.caption, image: picture ?? poster.value,
                         placeholderSymbol: placeholderSymbol, help: card.title,
                         textAlignment: .leading, titleLineLimit: 2, reserveTitleLines: reserveTitleLines,
                         pictureChip: card.rankChip.map { label in { _ in AnyView(VodSourceChip(text: label)) } },
                         spokenValueOverride: card.spokenValue, action: open)
            .task(id: card.posterURL) {
                poster.value = nil
                guard loadsPicture, let url = card.posterURL else { return }
                let image = await VodPosterCache.shared.image(for: url)
                if !Task.isCancelled { poster.value = image }
            }
    }
}

private struct VodChartSkeleton: View {
    var body: some View {
        VStack(alignment: .leading, spacing: FlayerSpace.sm) {
            RoundedRectangle(cornerRadius: FlayerRadius.sm, style: .continuous).fill(FlayerPalette.quietFill)
                .aspectRatio(FlayerMetrics.posterAspect, contentMode: .fit)
            bar(0.7)
            bar(0.45)
        }
    }

    private func bar(_ fraction: CGFloat) -> some View {
        RoundedRectangle(cornerRadius: FlayerRadius.xxs, style: .continuous).fill(FlayerPalette.quietFill)
            .frame(width: FlayerMetrics.posterWidth * fraction, height: FlayerMetrics.vodSkeletonBarHeight)
    }
}
