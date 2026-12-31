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

    /// The same number can stand in two charts.
    struct Place: Hashable { let kind: VodChartKind, id: Int }
    var place: Place { Place(kind: kind, id: id) }

    /// The film as the window's ground shows it: the poster of the tile, which the page already holds, and with `entry` the film's still
    /// once the stills service has it. The one place where a chart entry names its film.
    @MainActor func roomSubject(poster: NSImage?, entry: VodChartEntry? = nil) -> RoomSubject {
        RoomSubject(id: "vod.chart.\(kind).\(id)", source: entry.map { .chart($0, poster: poster) } ?? .pictures(still: nil, poster: poster))
    }
}

/// One shelf of the page.
struct VodChartRow: Identifiable, Equatable {
    let kind: VodChartKind
    let title: String
    let cards: [VodChartCard]
    var id: String { "\(kind)" }
}

enum VodChartsPhase: Equatable { case quiet, skeleton, ready, refreshing }
enum VodChartsFailure: Equatable { case unavailable, staleCache(fetchedAt: Date), entryExpired }
enum VodChartsTMDBConsent: Equatable {
    case allowed
    case awaitsHomeNotice
    case disabledInSettings

    var allowsTMDB: Bool { self == .allowed }
}

struct VodChartsData: Equatable {
    var weekday: Int
    var today: Int
    var calendar: [VodChartCard]?
    var popular: [VodChartCard]?
    var movies: [VodChartCard]? = nil
    var tvSeries: [VodChartCard]? = nil
    var variety: [VodChartCard]? = nil
    var animeOnly = false
    var tmdbConsent: VodChartsTMDBConsent = .allowed
    var phase: VodChartsPhase = .quiet
    var failure: VodChartsFailure?
    var hasMediaShelves: Bool {
        !(movies ?? []).isEmpty || !(tvSeries ?? []).isEmpty || !(variety ?? []).isEmpty
    }
    var hasAnimeShelves: Bool { calendar != nil || popular != nil }
    var hasPages: Bool { hasAnimeShelves || movies != nil || tvSeries != nil || variety != nil }
    var allowsUpcoming = false
    var narrow = false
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

    static func tmdbConsent(for preferences: FlayerPreferences) -> VodChartsTMDBConsent {
        if preferences.allowsOnlinePosterMatching { return .allowed }
        if preferences.awaitsOnlinePosterAnswer { return .awaitsHomeNotice }
        return .disabledInSettings
    }

    static func tmdbConsentCaption(for data: VodChartsData) -> String? {
        guard !data.animeOnly else { return nil }
        switch data.tmdbConsent {
        case .allowed:
            return nil
        case .awaitsHomeNotice:
            return FL("电影、剧集和综艺榜单来自 TMDB，在首页的“在线匹配海报”提示里点“知道了”后显示。")
        case .disabledInSettings:
            return FL("电影、剧集和综艺榜单来自 TMDB，在设置里开启“在线匹配海报”后显示。")
        }
    }

    /// Whether a picture from TMDB may be fetched for a chart: not in the anime-only mode, and only with the consent. The one rule for the
    /// posters of the tiles and for the picture on the ground.
    static func allowsTMDBPicture(animeOnly: Bool, consent: VodChartsTMDBConsent) -> Bool { !animeOnly && consent.allowsTMDB }

    /// The same as it stands at the moment it is asked, for whoever fetches a chart's picture.
    @MainActor static func allowsTMDBPicture(in session: FlayerSession) -> @MainActor () -> Bool {
        { [weak session] in
            guard let session else { return false }
            let preferences = (session.attachedPreferences ?? .shared).value
            return allowsTMDBPicture(animeOnly: preferences.vodSupply.options.animeOnlyCharts, consent: tmdbConsent(for: preferences))
        }
    }

    static func isTMDBPicture(_ card: VodChartCard) -> Bool {
        card.kind.usesTMDB || card.posterURL?.host?.lowercased() == ArtworkService.tmdb.imageHost
    }

    /// The shelves in the order they stand on the page. While the charts load every shelf that can come is there, empty.
    static func rows(for data: VodChartsData) -> [VodChartRow] {
        let loading = data.phase == .skeleton
        var rows = [VodChartRow]()
        if !data.animeOnly && data.tmdbConsent.allowsTMDB {
            for (kind, title, cards) in [(VodChartKind.movies, FL("热门电影"), data.movies), (.tvSeries, FL("热门剧集"), data.tvSeries),
                                         (.variety, FL("热门综艺"), data.variety)] where loading || !(cards ?? []).isEmpty {
                rows.append(VodChartRow(kind: kind, title: title, cards: cards ?? []))
            }
        }
        if loading || data.calendar != nil { rows.append(VodChartRow(kind: .calendar, title: FL("今日放送"), cards: data.calendar ?? [])) }
        if loading || data.popular != nil {
            let title = (!data.animeOnly && data.hasMediaShelves) ? FL("热门动漫") : FL("热门")
            rows.append(VodChartRow(kind: .popular, title: title, cards: data.popular ?? []))
        }
        return rows
    }

    /// The film the first screen is about: the one the light last rested on, as long as a shelf still has it, else the first of all.
    static func current(_ chosen: VodChartCard.Place?, in rows: [VodChartRow]) -> VodChartCard? {
        let cards = rows.flatMap(\.cards)
        return cards.first { $0.place == chosen } ?? cards.first
    }

    /// A chart opens as a wall only when there is more of it than one row of the wall shows; nothing is fetched for it.
    static func offersWall(count: Int, columns: Int) -> Bool { count > columns }

    static func attribution(for data: VodChartsData) -> String {
        if !data.animeOnly && data.hasMediaShelves && data.hasAnimeShelves {
            return FL("数据来自 TMDB 与 Bangumi。")
        }
        if !data.animeOnly && data.hasMediaShelves {
            return FL("数据来自 TMDB。")
        }
        return FL("数据来自 Bangumi，只包含动画。")
    }

    /// When 今日放送 is not shown, place the refresh button on the first shelf that is shown instead.
    static func standaloneRefreshShelf(for data: VodChartsData) -> VodChartKind? {
        guard data.phase != .skeleton, data.calendar == nil else { return nil }
        if !data.animeOnly && data.tmdbConsent.allowsTMDB {
            if !(data.movies ?? []).isEmpty { return .movies }
            if !(data.tvSeries ?? []).isEmpty { return .tvSeries }
            if !(data.variety ?? []).isEmpty { return .variety }
        }
        return data.popular != nil ? .popular : nil
    }
}

/// One task owns the active chart responses. A user changing weekday only asks for the calendar; the pair is published together.
struct VodChartsRequest: Equatable {
    enum Reason: Equatable { case initial, weekday, refresh, expired }
    var weekday: Int
    var reason: Reason = .initial
    var serial = 0
    var animeOnly = false
    var allowsTMDB = true

    func next(_ reason: Reason, day: Int? = nil, animeOnly: Bool? = nil, allowsTMDB: Bool? = nil) -> Self {
        Self(weekday: day ?? weekday, reason: reason, serial: serial &+ 1,
             animeOnly: animeOnly ?? self.animeOnly, allowsTMDB: allowsTMDB ?? self.allowsTMDB)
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
    private var loadedWithTMDB = false

    init(today: Int, animeOnly: Bool = false, tmdbConsent: VodChartsTMDBConsent = .allowed) {
        data = VodChartsData(weekday: today, today: today, animeOnly: animeOnly, tmdbConsent: tmdbConsent)
    }

    var popular: VodChartPage? { popularPage }
    var movies: VodChartPage? { moviesPage }
    var tvSeries: VodChartPage? { tvSeriesPage }
    var variety: VodChartPage? { varietyPage }
    var hasLoadedWithTMDB: Bool { loadedWithTMDB }

    mutating func clearTMDB(consent: VodChartsTMDBConsent) {
        moviesPage = nil
        tvSeriesPage = nil
        varietyPage = nil
        loadedWithTMDB = false
        data.movies = nil
        data.tvSeries = nil
        data.variety = nil
        data.tmdbConsent = consent
    }

    mutating func begin(_ request: VodChartsRequest) {
        data.weekday = request.weekday
        data.animeOnly = request.animeOnly
        if request.animeOnly || !request.allowsTMDB {
            moviesPage = nil
            tvSeriesPage = nil
            varietyPage = nil
            loadedWithTMDB = false
            data.movies = nil
            data.tvSeries = nil
            data.variety = nil
        }
        data.failure = nil
        data.phase = data.hasPages ? .refreshing : .quiet
    }

    /// Keep the original entry from this exact shelf. Distinct shelves can contain matching numeric IDs.
    func entry(for card: VodChartCard) -> VodChartEntry? {
        if card.kind.usesTMDB && (data.animeOnly || !data.tmdbConsent.allowsTMDB) { return nil }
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
        loadedWithTMDB: Bool = false,
        for request: VodChartsRequest,
        current: VodChartsRequest
    ) {
        guard request == current else { return }
        let keepsTMDB = !request.animeOnly && request.allowsTMDB
        // On anime-only reloads, a good sibling stays visible unless changing the weekday.
        let keepsPrevious = request.animeOnly && request.reason != .weekday
        let keptCalendar = calendar == nil && keepsPrevious && loadedWeekday == request.weekday ? calendarPage : nil
        let keptPopular = popular == nil && keepsPrevious ? popularPage : nil
        calendarPage = calendar ?? keptCalendar
        popularPage = popular ?? keptPopular
        moviesPage = keepsTMDB ? movies : nil
        tvSeriesPage = keepsTMDB ? tvSeries : nil
        varietyPage = keepsTMDB ? variety : nil
        self.loadedWithTMDB = keepsTMDB && loadedWithTMDB
        loadedWeekday = request.weekday
        data.weekday = request.weekday
        data.animeOnly = request.animeOnly
        data.calendar = calendarPage?.entries.map { VodChartsRules.card(from: $0, kind: .calendar) }
        data.popular = popularPage?.entries.map { VodChartsRules.card(from: $0, kind: .popular) }
        data.movies = moviesPage?.entries.map { VodChartsRules.card(from: $0, kind: .movies) }
        data.tvSeries = tvSeriesPage?.entries.map { VodChartsRules.card(from: $0, kind: .tvSeries) }
        data.variety = varietyPage?.entries.map { VodChartsRules.card(from: $0, kind: .variety) }
        if let oldestKept = [keptCalendar, keptPopular].compactMap({ $0?.fetchedAt }).min() {
            data.failure = .staleCache(fetchedAt: oldestKept)
        } else {
            data.failure = request.reason == .expired ? .entryExpired : nil
        }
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
    @Environment(\.vodPosterCache) private var posterCache
    @StateObject private var state: FlayerLocal<VodChartsState>
    @StateObject private var request: FlayerLocal<VodChartsRequest>

    init(session: FlayerSession) {
        self.session = session
        let today = VodDiscoveryCenter.bangumiWeekday(on: Date())
        let prefs = (session.attachedPreferences ?? .shared).value
        let animeOnly = prefs.vodSupply.options.animeOnlyCharts
        let tmdbConsent = VodChartsRules.tmdbConsent(for: prefs)
        _state = StateObject(wrappedValue: FlayerLocal(VodChartsState(today: today, animeOnly: animeOnly, tmdbConsent: tmdbConsent)))
        _request = StateObject(wrappedValue: FlayerLocal(VodChartsRequest(weekday: today, animeOnly: animeOnly, allowsTMDB: tmdbConsent.allowsTMDB)))
    }

    func onSearch(_ started: @escaping () -> Void) -> Self {
        var copy = self
        copy.startedSearch = started
        return copy
    }

    /// Check the live grant again before handling a click from an already-open menu.
    private var preferences: FlayerPreferences { (session.attachedPreferences ?? .shared).value }
    private var animeOnly: Bool { preferences.vodSupply.options.animeOnlyCharts }
    private var tmdbConsent: VodChartsTMDBConsent { VodChartsRules.tmdbConsent(for: preferences) }
    private var active: Bool {
        preferences.allowsVod(.homeRankings) && session.ui.vodPageMode == .search && !session.vod.enabledSources.isEmpty
    }

    var body: some View {
        let key = request.value
        let data = displayed
        return VodChartsBody(data: data, now: Date(), actions: actions, allowsTMDBPicture: VodChartsRules.allowsTMDBPicture(in: session),
                             entry: { [state] in state.value.entry(for: $0) })
            .task(id: key) { await load(key) }
            .task(id: key) {
                guard !data.hasPages else { return }
                do { try await Task.sleep(for: DriveListingPhase.skeletonDelay) } catch { return }
                guard !Task.isCancelled, key == request.value, active, state.value.data.phase == .quiet else { return }
                state.value.data.phase = .skeleton
            }
            .onChange(of: animeOnly) { _, newValue in
                guard active, request.value.animeOnly != newValue else { return }
                request.value = request.value.next(.initial, day: state.value.data.weekday,
                                                   animeOnly: newValue, allowsTMDB: tmdbConsent.allowsTMDB)
            }
            .onChange(of: tmdbConsent) { oldValue, newValue in
                if !newValue.allowsTMDB {
                    session.vod.clearTMDBChartsIfLoaded()
                    posterCache.remove { $0.host?.lowercased() == ArtworkService.tmdb.imageHost }
                    state.value.clearTMDB(consent: newValue)
                } else {
                    state.value.data.tmdbConsent = newValue
                }
                guard active else { return }
                if oldValue.allowsTMDB != newValue.allowsTMDB || request.value.allowsTMDB != newValue.allowsTMDB {
                    request.value = request.value.next(.initial, day: state.value.data.weekday,
                                                       animeOnly: animeOnly, allowsTMDB: newValue.allowsTMDB)
                }
            }
    }

    private var displayed: VodChartsData {
        var data = state.value.data
        data.animeOnly = animeOnly
        data.tmdbConsent = tmdbConsent
        if animeOnly || !tmdbConsent.allowsTMDB {
            data.movies = nil
            data.tvSeries = nil
            data.variety = nil
        }
        data.allowsUpcoming = preferences.allowsVod(.upcomingSubscriptions)
        return data
    }

    private var actions: VodChartsActions {
        var a = VodChartsActions()
        a.selectWeekday = { day in
            guard active, (1...7).contains(day), day != state.value.data.weekday else { return }
            request.value = request.value.next(.weekday, day: day, animeOnly: animeOnly, allowsTMDB: tmdbConsent.allowsTMDB)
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
            } catch VodChartConsentError.consentRequired {
                session.vod.clearTMDBChartsIfLoaded()
                posterCache.remove { $0.host?.lowercased() == ArtworkService.tmdb.imageHost }
                state.value.clearTMDB(consent: tmdbConsent)
                return
            } catch {
                request.value = request.value.next(.expired, day: state.value.data.weekday,
                                                   animeOnly: animeOnly, allowsTMDB: tmdbConsent.allowsTMDB)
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
        request.value = request.value.next(.refresh, day: state.value.data.weekday, animeOnly: animeOnly, allowsTMDB: tmdbConsent.allowsTMDB)
    }

    private func load(_ key: VodChartsRequest) async {
        guard !Task.isCancelled, key == request.value, active else { return }
        let allowsTMDBConsent = key.allowsTMDB && preferences.allowsOnlinePosterMatching
        if !allowsTMDBConsent {
            session.vod.clearTMDBChartsIfLoaded()
        }
        state.value.begin(key)
        let discovery = session.vod.discovery
        let refresh = key.reason == .refresh
        let allowsMediaCharts = !key.animeOnly && allowsTMDBConsent
        // A weekday change only reloads the calendar when its companion charts are already available.
        if key.reason == .weekday, let oldPopular = state.value.popular,
           !allowsMediaCharts || state.value.hasLoadedWithTMDB {
            do {
                let calendar = try await discovery.chart(.calendar, weekday: key.weekday)
                guard !Task.isCancelled, active else { return }
                let stillAllowsTMDB = allowsMediaCharts && preferences.allowsOnlinePosterMatching
                state.value.publishAll(calendar: calendar, popular: oldPopular,
                                       movies: stillAllowsTMDB ? state.value.movies : nil,
                                       tvSeries: stillAllowsTMDB ? state.value.tvSeries : nil,
                                       variety: stillAllowsTMDB ? state.value.variety : nil,
                                       loadedWithTMDB: stillAllowsTMDB && state.value.hasLoadedWithTMDB,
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
            guard allowsMediaCharts else { return .failure(VodChartConsentError.consentRequired) }
            do { return .success(try await discovery.chart(.movies, refresh: refresh)) }
            catch { return .failure(error) }
        }()
        async let tvResult: Result<VodChartPage, Error> = {
            guard allowsMediaCharts else { return .failure(VodChartConsentError.consentRequired) }
            do { return .success(try await discovery.chart(.tvSeries, refresh: refresh)) }
            catch { return .failure(error) }
        }()
        async let varietyResult: Result<VodChartPage, Error> = {
            guard allowsMediaCharts else { return .failure(VodChartConsentError.consentRequired) }
            do { return .success(try await discovery.chart(.variety, refresh: refresh)) }
            catch { return .failure(error) }
        }()

        let (daily, hot, movies, tv, variety) = await (dailyResult, hotResult, moviesResult, tvResult, varietyResult)
        guard !Task.isCancelled, active else { return }
        for result in [daily, hot, movies, tv, variety] {
            if case .failure(VodFollowError.disabled) = result { return }
        }
        let stillAllowsTMDB = allowsMediaCharts && preferences.allowsOnlinePosterMatching
        let calPage = try? daily.get()
        let popPage = try? hot.get()
        let movPage = stillAllowsTMDB ? (try? movies.get()) : nil
        let tvPage = stillAllowsTMDB ? (try? tv.get()) : nil
        let varPage = stillAllowsTMDB ? (try? variety.get()) : nil
        // A weekday change needs its calendar, not the unrelated popular chart.
        if key.animeOnly, key.reason == .weekday, calPage == nil {
            state.value.failed(key, current: request.value)
            return
        }
        if calPage != nil || popPage != nil || movPage != nil || tvPage != nil || varPage != nil {
            state.value.publishAll(calendar: calPage, popular: popPage, movies: movPage, tvSeries: tvPage, variety: varPage,
                                   loadedWithTMDB: stillAllowsTMDB,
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
    var wall: VodChartKind?

    @MainActor var body: some View {
        VodChartsBody(data: data, now: now, posters: { posters[$0.id] }, pinnedWall: wall)
    }
}

private struct VodChartsNarrowKey: EnvironmentKey { static let defaultValue = false }
private struct VodPosterCacheKey: EnvironmentKey {
    @MainActor static var defaultValue: VodPosterCache { VodPosterCache.shared }
}

extension EnvironmentValues {
    var vodChartsNarrow: Bool {
        get { self[VodChartsNarrowKey.self] }
        set { self[VodChartsNarrowKey.self] = newValue }
    }

    @MainActor var vodPosterCache: VodPosterCache {
        get { self[VodPosterCacheKey.self] }
        set { self[VodPosterCacheKey.self] = newValue }
    }
}

/// The posters the tiles have loaded, for the ground. Only a picture of the film on the ground draws the page again.
@MainActor private final class VodChartPictures: ObservableObject {
    private var known: [VodChartCard.Place: (url: URL?, image: NSImage?)] = [:]
    var current: VodChartCard.Place?

    func set(_ image: NSImage?, for card: VodChartCard) {
        known[card.place] = (card.posterURL, image)
        if card.place == current { objectWillChange.send() }
    }

    /// nil: the tile is still loading it.
    func answer(for card: VodChartCard) -> NSImage?? {
        guard let entry = known[card.place], entry.url == card.posterURL else { return nil }
        return .some(entry.image)
    }
}

/// The charts. In a room page the first screen is one film: its words above, the first chart at the window's lower edge, and the film the
/// light rests on goes onto the ground. The other charts follow below; a chart's title opens all of it as a wall. Outside a room page the
/// shelves stand alone.
struct VodChartsBody: View {
    let data: VodChartsData
    let now: Date
    var posters: ((VodChartCard) -> NSImage?)?
    var actions = VodChartsActions()
    var allowsTMDBPicture: (@MainActor () -> Bool)? = nil
    /// What the card was made from: it names the film's still.
    var entry: ((VodChartCard) -> VodChartEntry?)? = nil
    /// For a picture: this chart stands open as a wall.
    var pinnedWall: VodChartKind? = nil
    @Environment(\.flayerReduceMotion) private var reduceMotion
    @Environment(\.vodChartsNarrow) private var narrow
    @Environment(\.vodEmptyAreaHeight) private var emptyAreaHeight
    @Environment(\.vodHeadHeight) private var headHeight
    @Environment(\.vodPageCovered) private var covered
    @Environment(\.vodWallClosing) private var closing
    @Environment(\.roomFrame) private var frame
    @Environment(\.flayerTextScale) private var textScale
    @FocusState private var focused: VodChartCard.Place?
    @FocusState private var backFocused: Bool
    @StateObject private var chosen = FlayerLocal<VodChartCard.Place?>(nil)
    @StateObject private var opened = FlayerLocal<VodChartKind?>(nil)
    @StateObject private var pictures = VodChartPictures()
    @StateObject private var dwell = RoomDwell()

    var body: some View {
        let rows = VodChartsRules.rows(for: data)
        let current = frame == nil ? nil : VodChartsRules.current(chosen.value, in: rows)
        pictures.current = current?.place
        let wall = frame == nil || data.phase == .skeleton ? nil : rows.first { $0.kind == opened.value ?? pinnedWall }
        return Group {
            if let wall { self.wall(wall) } else { page(rows, current: current) }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .animation(FlayerMotion.optional(FlayerMotion.standard, reduceMotion: reduceMotion), value: data.phase)
        .animation(FlayerMotion.optional(FlayerMotion.standard, reduceMotion: reduceMotion), value: data.weekday)
        .animation(FlayerMotion.optional(FlayerMotion.standard, reduceMotion: reduceMotion), value: data.animeOnly)
        .animation(FlayerMotion.optional(FlayerMotion.standard, reduceMotion: reduceMotion), value: opened.value)
        .preference(key: VodChartWallKey.self, value: wall != nil)
        .roomSubject(covered ? nil : current.flatMap(subject))
        .onDisappear { dwell.cancel() }
    }

    // MARK: The film on the ground

    private func permits(_ card: VodChartCard) -> @MainActor () -> Bool {
        let animeOnly = data.animeOnly, consent = data.tmdbConsent, live = allowsTMDBPicture
        guard VodChartsRules.isTMDBPicture(card) else { return { true } }
        return { VodChartsRules.allowsTMDBPicture(animeOnly: animeOnly, consent: consent) && (live?() ?? true) }
    }

    /// nil while the tile is still loading its poster: the film before it stays on the ground until then.
    private func subject(_ card: VodChartCard) -> RoomSubject? {
        if let posters { return card.roomSubject(poster: posters(card)) }
        guard permits(card)() else { return card.roomSubject(poster: nil) }
        let entry = entry?(card)
        guard card.posterURL != nil else { return card.roomSubject(poster: nil, entry: entry) }
        return pictures.answer(for: card).map { card.roomSubject(poster: $0, entry: entry) }
    }

    private func rest(on card: VodChartCard) {
        guard frame != nil else { return }
        dwell.rest(on: card.place) { chosen.value = card.place }
    }

    // MARK: The page

    @ViewBuilder private func page(_ rows: [VodChartRow], current: VodChartCard?) -> some View {
        if data.failure == .unavailable {
            unavailableState
                .flayerFullText(unavailableAttribution)
                .frame(maxWidth: .infinity).frame(height: emptyAreaHeight)
        } else {
            VStack(alignment: .leading, spacing: 0) {
                if let frame {
                    VStack(alignment: .leading, spacing: FlayerSpace.md) {
                        failureNotice
                        Spacer(minLength: 0)
                        if let current { hero(current) } else if data.phase == .skeleton { VodHeroSkeleton() }
                    }
                    .frame(minHeight: max(frame.shelfTop(belowWords: true) - RoomMetrics.heroShelfGap - RoomMetrics.pageTop - headHeight, 0), alignment: .bottomLeading)
                    .padding(.bottom, RoomMetrics.heroShelfGap)
                } else {
                    failureNotice.padding(.bottom, FlayerSpace.md)
                }
                if data.phase != .quiet {
                    let refresh = VodChartsRules.standaloneRefreshShelf(for: data)
                    VStack(alignment: .leading, spacing: FlayerMetrics.detailSectionGap) {
                        ForEach(rows) { row in shelf(row, showsRefresh: refresh == row.kind) }
                    }
                    .transition(FlayerMotion.transition(.fade, reduceMotion: reduceMotion))
                    footer.padding(.top, FlayerSpace.lg)
                }
            }
            .padding(.bottom, frame == nil ? 0 : FlayerMetrics.homeBottomInset)
        }
    }

    @ViewBuilder private var failureNotice: some View {
        if let failure = data.failure, failure != .unavailable {
            FlayerInlineNotice(text: VodChartsRules.notice(failure, now: now, animeOnly: data.animeOnly),
                               actions: failure == .entryExpired ? [] : [FlayerNoticeAction(title: FL("重试"), action: actions.retry)])
                .frame(maxWidth: RoomMetrics.lineWidth, alignment: .leading)
                .flayerLayoutProbe("vod.chart.notice")
        }
    }

    private var footer: some View {
        VStack(alignment: .leading, spacing: FlayerSpace.xs) {
            if let consentCaption = VodChartsRules.tmdbConsentCaption(for: data) {
                Text(consentCaption).flayerFont(.caption).foregroundStyle(FlayerPalette.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .flayerLayoutProbe("vod.chart.tmdbConsent")
            }
            Text(VodChartsRules.attribution(for: data)).flayerFont(.caption).foregroundStyle(FlayerPalette.textTertiary)
        }
    }

    /// Anime-only failures keep the provider in the tooltip and accessible value without repeating the headline.
    var unavailableAttribution: String? { data.animeOnly ? VodChartsRules.attribution(for: data) : nil }

    var unavailableState: FlayerEmptyState {
        FlayerEmptyState(symbol: "wifi.exclamationmark", title: FL("无法载入热门榜单"),
                         message: FL("请稍后重试。"),
                         actionTitle: FL("重试"), action: actions.retry, actionStyle: .secondary, scale: .adaptive)
    }

    /// The charts give a name, a year, a score and a rank, and no plot: there is no line for one.
    private func hero(_ card: VodChartCard) -> some View {
        RoomHero(title: card.title, meta: [card.caption, card.rankChip].compactMap { $0 }.joined(separator: " · ")) {
            FlayerPillButton(title: FL("搜索这部影视"), symbol: "magnifyingglass", style: .prominent, size: .hero) { actions.open(card) }
                .roomKeyStop { actions.open(card) }
                .flayerLayoutProbe("vod.hero.search")
            if data.allowsUpcoming {
                FlayerPillButton(title: FL("提前追更…"), size: .hero) { actions.upcoming(card) }
                    .roomKeyStop { actions.upcoming(card) }
                    .flayerLayoutProbe("vod.hero.upcoming")
            }
        }
        .contentShape(Rectangle())
        .contextMenu { menu(card) }
    }

    @ViewBuilder private func menu(_ card: VodChartCard) -> some View {
        Button(FL("搜索“\(verbatim: card.title)”")) { actions.open(card) }
        if data.allowsUpcoming { Button(FL("提前追更…")) { actions.upcoming(card) } }
    }

    // MARK: Shelves

    private struct Block: Identifiable { let id: Int }

    @ViewBuilder private func shelf(_ row: VodChartRow, showsRefresh: Bool) -> some View {
        let kind = row.kind, cards = row.cards, width = frame?.posterWidth ?? FlayerMetrics.posterWidth
        if data.phase == .skeleton {
            RoomShelf(title: row.title, items: (0..<7).map { Block(id: $0) }, itemWidth: width, pictureAspect: FlayerMetrics.posterAspect) { block in
                VodPosterSkeleton(probeID: "vod.loading.\(kind).\(block.id)").accessibilityHidden(true)
            }
            .overlay(alignment: .topTrailing) { accessory(kind, showsRefresh: showsRefresh) }
            .flayerLayoutProbe("vod.chart.shelf.\(kind)")
        } else if cards.isEmpty {
            VStack(alignment: .leading, spacing: RoomMetrics.shelfHeadGap) {
                FlayerSectionHeader(title: row.title, count: nil, titleStyle: .roomShelf)
                    .overlay(alignment: .topTrailing) { accessory(kind, showsRefresh: showsRefresh) }
                VodPosterSkeleton(probeID: "vod.chart.empty").frame(width: width).hidden()
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .overlay(alignment: .topLeading) { emptyLine(kind) }
            }
        } else {
            let opensWall = frame.map { VodChartsRules.offersWall(count: cards.count, columns: $0.wall.columns) } ?? false
            let reserve = DriveGridMetrics.needsTwoTitleLines(titles: cards.map(\.title), titleWidth: width, textScale: textScale)
            RoomShelf(title: row.title, more: opensWall ? { opened.value = kind } : nil, items: cards, itemWidth: width,
                      pictureAspect: FlayerMetrics.posterAspect, revealing: focused?.kind == kind ? focused?.id : nil) { card in
                tile(card, in: cards, columns: 1, reserve: reserve)
            }
            .overlay(alignment: .topTrailing) { accessory(kind, showsRefresh: showsRefresh) }
            .flayerLayoutProbe("vod.chart.shelf.\(kind)")
            .transition(FlayerMotion.transition(.fade, reduceMotion: reduceMotion))
        }
    }

    private func emptyLine(_ kind: VodChartKind) -> some View {
        Text(kind == .calendar ? FL("这一天没有放送") : FL("暂时没有热门条目"))
            .flayerFont(.roomCaption).foregroundStyle(FlayerPalette.textSecondary)
    }

    /// The same tile stands on a shelf and on a wall. The arrows go along the row, on a wall from row to row too.
    private func tile(_ card: VodChartCard, in cards: [VodChartCard], columns: Int, reserve: Bool) -> some View {
        VodChartTile(card: card, picture: posters?(card), loadsPicture: posters == nil, allowsPicture: permits(card), reserveTitleLines: reserve,
                     loaded: { pictures.set($0, for: card) }) { actions.open(card) }
            .flayerLayoutProbe("vod.chart.card.\(card.kind).\(card.id)")
            .focused($focused, equals: card.place)
            .onHover { if $0 { rest(on: card) } else { dwell.leave(card.place) } }
            .onChange(of: focused == card.place) { _, isFocused in if isFocused { rest(on: card) } else { dwell.leave(card.place) } }
            .accessibilityHint(FL("搜索这部影视"))
            .contextMenu { menu(card) }
            .onKeyPress(keys: [.leftArrow, .rightArrow, .upArrow, .downArrow], phases: [.down, .repeat]) { key in
                guard key.modifiers.subtracting([.numericPad, .function]).isEmpty, let arrow = VodFocusMove.arrow(of: key.key),
                      columns > 1 || arrow == .left || arrow == .right, let index = cards.firstIndex(where: { $0.id == card.id }),
                      let next = VodFocusMove.target(from: index, arrow: arrow, count: cards.count, columns: columns) else { return .ignored }
                focused = cards[next].place
                return .handled
            }
    }

    // MARK: A chart as a wall

    private func wall(_ row: VodChartRow) -> some View {
        VStack(alignment: .leading, spacing: RoomMetrics.wordsBodyGap) {
            failureNotice
            HStack(spacing: FlayerSpace.md) {
                FlayerIconButton(symbol: "chevron.left", label: FL("返回影视"), size: RoomMetrics.topButton, monochrome: true, action: closeWall)
                    .roomKeyStop(.circle, perform: closeWall)
                    .focused($backFocused)
                    .flayerLayoutProbe("vod.chart.wall.back")
                HStack(alignment: .firstTextBaseline, spacing: FlayerSpace.md) {
                    Text(row.title).flayerFont(.roomPage).foregroundStyle(FlayerPalette.textPrimary).lineLimit(1)
                        .accessibilityAddTraits(.isHeader)
                        .flayerLayoutProbe("vod.chart.wall.title")
                    if let count = VodBrowseRules.summary(total: row.cards.count) {
                        Text(count).flayerFont(.roomCaption).monospacedDigit().foregroundStyle(FlayerPalette.textSecondary).lineLimit(1)
                    }
                }
                Spacer(minLength: 0)
                accessory(row.kind, showsRefresh: true)
            }
            if row.cards.isEmpty { emptyLine(row.kind) }
            VodPosterWall { columns, width in
                let reserve = DriveGridMetrics.rowReservesSecondTitleLine(titles: row.cards.map(\.title), columns: columns, titleWidth: width, textScale: textScale)
                ForEach(Array(row.cards.enumerated()), id: \.element.id) { index, card in
                    tile(card, in: row.cards, columns: columns, reserve: reserve[index / columns])
                }
            }
            footer
        }
        .padding(.bottom, FlayerMetrics.homeBottomInset)
        // The button can take the keyboard only once it stands in the window.
        .onAppear { DispatchQueue.main.async { backFocused = true } }
        .onKeyPress(.escape) { closeWall(); return .handled }
        .onChange(of: closing) { closeWall() }
    }

    private func closeWall() { opened.value = nil }

    // MARK: Pieces of a title row

    @ViewBuilder private func accessory(_ kind: VodChartKind, showsRefresh: Bool) -> some View {
        if kind == .calendar { controls } else if showsRefresh { refreshButton }
    }

    @ViewBuilder private var refreshButton: some View {
        let loading = data.phase == .skeleton || data.phase == .refreshing
        if data.phase == .refreshing {
            VodBusySpinner().frame(width: FlayerMetrics.rowButton, height: FlayerMetrics.rowButton)
                .accessibilityElement().accessibilityLabel(FL("刷新今日放送与热门"))
                .accessibilityAddTraits(.isButton).disabled(true)
                .flayerLayoutProbe("vod.chart.refresh")
        } else {
            FlayerIconButton(symbol: "arrow.clockwise", label: FL("刷新今日放送与热门"), size: FlayerMetrics.rowButton,
                             isEnabled: !loading, action: actions.refresh)
                .flayerLayoutProbe("vod.chart.refresh")
        }
    }

    private var controls: some View {
        let segments = VodChartsRules.weekdayItems(today: data.today)
        let selection = Binding(get: { data.weekday }, set: actions.selectWeekday)
        return HStack(spacing: FlayerSpace.sm) {
            Group {
                if let frame, narrow || data.narrow || RoomWords.naturalWidth(segments.map { RoomWord(id: $0.value, title: $0.title) }, style: .small, scale: textScale) > frame.innerWidth * 0.6 {
                    VodWeekdayMenu(items: segments.map { ($0.value, $0.title) }, selection: selection)
                        .accessibilityValue(segments.first(where: { $0.value == data.weekday })?.accessibilityLabel ?? "")
                } else if narrow || data.narrow {
                    FlayerSegmentPopup(label: FL("星期"), selection: selection, items: segments.map { ($0.value, $0.title) }, form: .compact)
                        .accessibilityValue(segments.first(where: { $0.value == data.weekday })?.accessibilityLabel ?? "")
                } else {
                    FlayerFittingSegmented(label: FL("星期"), selection: selection, items: segments, compact: true,
                                           menuForm: .compact, menuAlignment: .trailing)
                        .flayerLayoutProbe("vod.chart.weekdays")
                }
            }
            .disabled(data.phase == .skeleton)
            refreshButton
        }
    }
}

/// The day of 今日放送 where the seven words have no room: one word with an arrow, like the filters of 分类.
private struct VodWeekdayMenu: View {
    let items: [(Int, String)]
    @Binding var selection: Int
    @StateObject private var anchor = HomeMenuAnchor()

    var body: some View {
        VodFilterWord(title: items.first { $0.0 == selection }?.1 ?? "", trailingSymbol: "chevron.down", isChosen: true) {
            anchor.popUp(sections: [items.map { item in .init(title: item.1, isEnabled: true, isChecked: item.0 == selection, run: { selection = item.0 }) }])
        }
        .flayerLayoutProbe("vod.chart.weekday")
        .accessibilityLabel(FL("星期"))
        .accessibilityHint(FL("打开菜单以选择"))
        .background(HomeMenuAnchorView(anchor: anchor))
    }
}

struct VodChartTile: View {
    private struct PictureLoadKey: Equatable {
        let url: URL?
        let allowed: Bool
    }

    let card: VodChartCard
    let picture: NSImage?
    let loadsPicture: Bool
    var allowsPicture: @MainActor () -> Bool = { true }
    let reserveTitleLines: Bool
    /// The poster has arrived, or it is certain that none will.
    var loaded: (NSImage?) -> Void = { _ in }
    let open: () -> Void
    @Environment(\.vodPosterCache) private var posterCache
    @StateObject private var poster = FlayerLocal<NSImage?>(nil)
    /// A shelf builds all its tiles at once. Only those that have been in sight ask for their poster.
    @StateObject private var seen = FlayerLocal(false)

    func posterTile(image: NSImage?) -> FlayerPosterTile {
        FlayerPosterTile(title: card.title, caption: card.caption, image: image,
                         placeholderSymbol: "film", placeholderText: card.title, help: card.title,
                         titleLineLimit: 2, reserveTitleLines: reserveTitleLines,
                         pictureChip: card.rankChip.map { label in { _ in AnyView(VodSourceChip(text: label)) } },
                         spokenValueOverride: card.spokenValue, action: open)
    }

    var body: some View {
        let permitted = loadsPicture && seen.value && allowsPicture()
        posterTile(image: picture ?? (permitted ? poster.value : nil))
            .task(id: PictureLoadKey(url: card.posterURL, allowed: permitted)) {
                poster.value = nil
                guard permitted, let url = card.posterURL else { return }
                let image = await posterCache.image(for: url, permitted: allowsPicture)
                if !Task.isCancelled, allowsPicture() { poster.value = image; loaded(image) }
            }
            .onGeometryChange(for: Bool.self, of: { proxy in
                guard let sight = proxy.bounds(of: .scrollView(axis: .horizontal)) else { return true }
                return sight.minX < proxy.size.width && sight.maxX > 0
            }, action: { inSight in if inSight, !seen.value { seen.value = true } })
    }
}

/// Where a film's words will stand while the charts load.
private struct VodHeroSkeleton: View {
    var body: some View {
        VStack(alignment: .leading, spacing: FlayerSpace.md) {
            bar(width: 280, height: 34)
            bar(width: 160, height: FlayerMetrics.vodSkeletonBarHeight)
            Capsule().fill(FlayerPalette.quietFill).frame(width: 148, height: RoomMetrics.heroButton).padding(.top, FlayerSpace.xs)
        }
        .accessibilityHidden(true)
        .flayerLayoutProbe("vod.loading.hero")
    }

    private func bar(width: CGFloat, height: CGFloat) -> some View {
        RoundedRectangle(cornerRadius: FlayerRadius.xs, style: .continuous).fill(FlayerPalette.quietFill).frame(width: width, height: height)
    }
}
