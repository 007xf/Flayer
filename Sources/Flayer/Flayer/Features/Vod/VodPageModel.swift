import AppKit
import CoreGraphics
import Foundation

// The pure rules of the 影视 page (UI spec 1.1 and 1.2): whether the page can be reached, which of the page's states a store state
// maps to, the texts of the summary line and the notice, the content of one poster card, paging, and the wait timing of a search.
// No views, no clocks, no network: the views draw what these say, and the rules can be tested without a window.

/// Whether the 影视 page exists at all. With the section switched off there is no sidebar row and no route into the page.
enum VodAvailability {
    /// `page` itself when it can be shown, the home page when it is 影视 and the section is switched off.
    static func page(_ page: HomePage, vodEnabled: Bool) -> HomePage {
        page == .vod && !vodEnabled ? .home : page
    }
}

/// What the 影视 page shows under its top row: the search, the categories of a source, the followed series, the followed creators.
enum VodPageMode: String, CaseIterable, Equatable, Sendable { case search, browse, follow, creators }

/// Which of the page's optional parts exist, from the switches. The live page computes it from the preferences; a fixture gives it.
struct VodPageAvailability: Equatable {
    var browse = false              // allowsVod(.categoryBrowse)
    var follow = false              // allowsVod(.seriesSubscriptions)
    var creators = false            // allowsVod(.creatorSubscriptions)
    var charts = false              // allowsVod(.homeRankings)
    var streaming = false           // allowsVod(.streamSearch)
    var variants = false            // allowsVod(.variantSearch)
    var upcoming = false            // allowsVod(.upcomingSubscriptions)
    var followPreferences = false   // allowsVod(.subscriptionPreferences)
    var followUpgrades = false      // allowsVod(.subscriptionUpgrades)
    var importSources = false       // allowsVod(.sourceImport)
    var cinema = false              // allowsLocal(.cinema)
    var presetPrompt = false        // the offer of the recommended features is due

    /// The availability the preferences give now.
    init(_ preferences: FlayerPreferences) {
        browse = preferences.allowsVod(.categoryBrowse)
        follow = preferences.allowsVod(.seriesSubscriptions)
        creators = preferences.allowsVod(.creatorSubscriptions)
        charts = preferences.allowsVod(.homeRankings)
        streaming = preferences.allowsVod(.streamSearch)
        variants = preferences.allowsVod(.variantSearch)
        upcoming = preferences.allowsVod(.upcomingSubscriptions)
        followPreferences = preferences.allowsVod(.subscriptionPreferences)
        followUpgrades = preferences.allowsVod(.subscriptionUpgrades)
        importSources = preferences.allowsVod(.sourceImport)
        cinema = preferences.allowsLocal(.cinema)
    }

    init() {}
}

extension VodPageRules {
    /// The modes the page offers, in order: 搜索 is always there.
    static func modes(_ a: VodPageAvailability) -> [VodPageMode] {
        [.search] + (a.browse ? [.browse] : []) + (a.follow ? [.follow] : []) + (a.creators ? [.creators] : [])
    }

    /// The mode control exists only when there is a choice.
    static func showsModePicker(_ modes: [VodPageMode]) -> Bool { modes.count > 1 }

    /// The stored mode while its switch is on, 搜索 otherwise.
    static func effectiveMode(stored: VodPageMode, available: [VodPageMode]) -> VodPageMode { available.contains(stored) ? stored : .search }
}

/// Everything the page is drawn from, as plain values. The live page builds it from `VodStore`; render fixtures build it directly.
struct VodPageData: Equatable {
    var availability: VodPageAvailability
    var mode: VodPageMode
    var configuredSourceCount: Int
    var answeredSourceCount: Int?
    var hasVariantMatches: Bool
    var variantTitleIDs: Set<String>
    /// nil means that the cinema menu must not be offered, not that the list is empty.
    var cinemaTitleKeys: Set<String>?
    var showsChartsOverResults: Bool
    var modeCounts: VodModeCounts?
    var presetFailed = false
    /// Enabled sources in the preferences (what a search would ask).
    var enabledSourceCount = 0
    /// The query of the latest search (`VodStore.lastSubmittedQuery`).
    var query = ""
    var phase: VodStore.SearchPhase = .idle
    var results: [VodTitle] = []
    var failures: [VodSourceFailure] = []
    /// Enabled sources the latest search asked.
    var queriedSourceCount = 0
    /// Sources the running search is asking now: all of them for a search, only the failed ones for a retry (0: not known, the queried
    /// count stands).
    var searchingSourceCount = 0
    /// A source reported another page.
    var hasMore = false
    var isLoadingMore = false
    /// How long the running search has waited (`.idle` when none runs).
    var wait: DriveListingPhase = .idle

    init(enabledSourceCount: Int = 0, query: String = "", phase: VodStore.SearchPhase = .idle, results: [VodTitle] = [],
         failures: [VodSourceFailure] = [], queriedSourceCount: Int = 0, hasMore: Bool = false, isLoadingMore: Bool = false,
         wait: DriveListingPhase = .idle, searchingSourceCount: Int = 0,
         availability: VodPageAvailability = .init(), mode: VodPageMode = .search, configuredSourceCount: Int = 0,
         answeredSourceCount: Int? = nil, hasVariantMatches: Bool = false, variantTitleIDs: Set<String> = [],
         cinemaTitleKeys: Set<String>? = nil, showsChartsOverResults: Bool = false, modeCounts: VodModeCounts? = nil) {
        self.availability = availability
        self.mode = mode
        self.configuredSourceCount = configuredSourceCount
        self.answeredSourceCount = answeredSourceCount
        self.hasVariantMatches = hasVariantMatches
        self.variantTitleIDs = variantTitleIDs
        self.cinemaTitleKeys = cinemaTitleKeys
        self.showsChartsOverResults = showsChartsOverResults
        self.modeCounts = modeCounts
        self.searchingSourceCount = searchingSourceCount
        self.enabledSourceCount = enabledSourceCount
        self.query = query
        self.phase = phase
        self.results = results
        self.failures = failures
        self.queriedSourceCount = queriedSourceCount
        self.hasMore = hasMore
        self.isLoadingMore = isLoadingMore
        self.wait = wait
    }
}

/// What the area under the header shows.
enum VodPageContent: Equatable {
    /// No source is enabled: the empty state that leads to the source manager.
    case noSources
    case noUsableSources
    case charts
    /// Never searched: the invitation to type.
    case first
    /// A search runs and nothing came back yet, within its first 600 ms: nothing is drawn (no flash of skeleton).
    case blank
    /// The same, after 600 ms: twelve poster-shaped blocks.
    case skeleton
    /// The poster grid.
    case grid
    /// Every source answered and none had the title.
    case noResults
    /// Every asked source failed.
    case allFailed
}

/// The line under the page title.
enum VodSummary: Equatable {
    case none
    case searching(sourceCount: Int)
    /// A search has run for more than 10 s: what already returned is on screen.
    case slow
    case results(query: String, count: Int, sourceCount: Int)
}

/// The notice above the grid when some sources did not answer.
struct VodFailureNotice: Equatable {
    var failedCount: Int
    /// Names of the failed sources in configured order.
    var names: [String]
    /// 重试这些源 is offered (not while the search itself still runs: a retry would drop the sources that are still pending).
    var canRetry: Bool
}

/// One poster card of the grid.
struct VodCardModel: Equatable, Identifiable {
    var id: String
    var title: String
    /// `年份 · 备注`, or the one of them that exists.
    var caption: String?
    /// `n 个源`, only when two or more sources have the title.
    var chip: String?
    var progress: Double?
    var isFinished: Bool
    var help: String
    /// What a screen reader says after the title: caption, watch state, and the chip.
    var spokenValue: String
    var isVariantMatch = false
}

enum VodPageRules {
    // MARK: Layout

    /// Under this content width the page takes its narrow form (source icon button in the title row, full-width search field).
    static func isNarrow(width: CGFloat) -> Bool { width < FlayerMetrics.vodNarrowBreakpoint }

    // MARK: State

    static func content(_ data: VodPageData) -> VodPageContent {
        guard data.enabledSourceCount > 0 else { return data.configuredSourceCount == 0 ? .noSources : .noUsableSources }
        if VodChartsRules.showsCharts(data) { return .charts }
        switch data.phase {
        case .searching:
            if !data.results.isEmpty { return .grid }
            return data.wait.showsSkeleton ? .skeleton : .blank
        case .loaded:
            if !data.results.isEmpty { return .grid }
            if data.queriedSourceCount > 0, data.failures.count >= data.queriedSourceCount { return .allFailed }
            return .noResults
        case .idle:
            return data.results.isEmpty ? .first : .grid
        }
    }

    /// The summary line: searching (or slow), or the result line; nothing in the empty states, which say it themselves.
    static func summary(_ data: VodPageData) -> VodSummary {
        guard data.mode == .search, data.enabledSourceCount > 0, content(data) != .charts else { return .none }
        switch data.phase {
        case .searching:
            if data.wait == .slow { return .slow }
            if data.searchingSourceCount > 0 { return .searching(sourceCount: data.searchingSourceCount) }
            return .searching(sourceCount: data.queriedSourceCount > 0 ? data.queriedSourceCount : data.enabledSourceCount)
        case .loaded:
            guard !data.results.isEmpty else { return .none }
            return .results(query: data.query, count: data.results.count, sourceCount: contributingSourceCount(data.results))
        case .idle:
            return .none
        }
    }

    /// The spinner beside the summary: while a search runs.
    static func showsSpinner(_ data: VodPageData) -> Bool { data.mode == .search && data.enabledSourceCount > 0 && data.phase == .searching && content(data) != .charts }

    /// Sources that have at least one of the cards.
    static func contributingSourceCount(_ results: [VodTitle]) -> Int {
        Set(results.flatMap { $0.offers.map(\.source.id) }).count
    }

    static func failureNotice(_ data: VodPageData) -> VodFailureNotice? {
        guard data.mode == .search, data.enabledSourceCount > 0, !data.failures.isEmpty, content(data) != .charts else { return nil }
        // The empty state of a search in which every source failed carries its own buttons: no second notice above it.
        if content(data) == .allFailed { return nil }
        return VodFailureNotice(failedCount: data.failures.count, names: data.failures.map(\.source.name), canRetry: data.phase != .searching)
    }

    /// The search field takes its focus when the page is entered with nothing to look at.
    static func focusesSearchOnEntry(_ data: VodPageData) -> Bool { data.mode == .search && data.enabledSourceCount > 0 && data.results.isEmpty }

    /// The search field is switched off while no source is enabled.
    static func searchEnabled(_ data: VodPageData) -> Bool { data.enabledSourceCount > 0 }

    // MARK: Texts

    /// At most three names; with more, the first two and the total (`示例源 A、示例源 B 等 5 个`).
    static func failedNames(_ names: [String], count: Int) -> String {
        if names.count <= 3 { return names.joined(separator: FL("、")) }
        return FL("\(verbatim: names[0])、\(verbatim: names[1]) 等 \(count) 个")
    }

    static func noticeText(_ notice: VodFailureNotice) -> String {
        let names = failedNames(notice.names, count: notice.failedCount)
        // A count of one has its own sentence: the count forms of many languages are not the plural of the word.
        return notice.failedCount == 1 ? FL("1 个源没有回应：\(verbatim: names)") : FL("\(notice.failedCount) 个源没有回应：\(verbatim: names)")
    }

    /// A query as long as a sentence is cut in its middle in the summary line (the full text is its tooltip).
    static func shortened(_ query: String, limit: Int = 24) -> String {
        let characters = Array(query)
        guard characters.count > limit, limit >= 3 else { return query }
        let head = (limit - 1) / 2 + (limit - 1) % 2
        let tail = limit - 1 - head
        return String(characters.prefix(head)) + "…" + String(characters.suffix(tail))
    }

    static func summaryText(_ summary: VodSummary) -> String? {
        switch summary {
        case .none: return nil
        case .searching(let count): return count == 1 ? FL("正在 1 个源里搜索…") : FL("正在 \(count) 个源里搜索…")
        case .slow: return FL("有的源响应较慢，先显示已经返回的结果")
        case .results(let query, let count, let sourceCount):
            return resultsText(query: shortened(query), count: count, sourceCount: sourceCount)
        }
    }

    /// `「时」· 10 部 · 来自 3 个源`; a count of one has its own sentence (see `noticeText`).
    private static func resultsText(query: String, count: Int, sourceCount: Int) -> String {
        switch (count == 1, sourceCount == 1) {
        case (true, true): return FL("“\(verbatim: query)”· 1 部 · 来自 1 个源")
        case (true, false): return FL("“\(verbatim: query)”· 1 部 · 来自 \(sourceCount) 个源")
        case (false, true): return FL("“\(verbatim: query)”· \(count) 部 · 来自 1 个源")
        case (false, false): return FL("“\(verbatim: query)”· \(count) 部 · 来自 \(sourceCount) 个源")
        }
    }

    /// The summary with the whole query (the tooltip of a cut line).
    static func fullSummaryText(_ summary: VodSummary) -> String? {
        if case .results(let query, let count, let sourceCount) = summary {
            return resultsText(query: query, count: count, sourceCount: sourceCount)
        }
        return summaryText(summary)
    }

    /// The message of the first state: how many sources a search will ask (a count of one has its own sentence, see `noticeText`).
    static func firstStateMessage(sourceCount: Int) -> String {
        sourceCount == 1 ? FL("在上面输入片名，按回车。会同时在已启用的 1 个源里找。") : FL("在上面输入片名，按回车。会同时在已启用的 \(sourceCount) 个源里找。")
    }

    /// What VoiceOver announces when a search that found something is done.
    static func announcement(count: Int) -> String { FL("找到 \(count) 部") }

    // MARK: Search field

    /// The text a press of Return submits: the field's text without its edges, nil when nothing is left (an empty field does not search).
    static func submission(from text: String) -> String? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    /// Esc clears the field only while it holds text (the results stay); with no text the key is not handled.
    static func escapeClearsField(text: String) -> Bool { !text.isEmpty }

    // MARK: Cards

    static func caption(year: Int?, remarks: String?) -> String? {
        var parts: [String] = []
        if let year { parts.append(String(year)) }
        if let remarks = remarks?.trimmingCharacters(in: .whitespacesAndNewlines), !remarks.isEmpty { parts.append(remarks) }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }

    static func chip(sourceCount: Int) -> String? { sourceCount >= 2 ? FL("\(sourceCount) 个源") : nil }

    /// `片名（年份）· 来自 示例源 A、示例源 B`.
    static func help(for title: VodTitle) -> String {
        var seen = Set<UUID>()
        let names = title.offers.compactMap { offer in seen.insert(offer.source.id).inserted ? offer.source.name : nil }
        let joined = names.joined(separator: FL("、"))
        if let year = title.year { return FL("\(verbatim: title.title)（\(year)）· 来自 \(verbatim: joined)") }
        return FL("\(verbatim: title.title) · 来自 \(verbatim: joined)")
    }

    static func card(for title: VodTitle, watch: VodTitleWatchSummary = .empty, variant: Bool = false) -> VodCardModel {
        let caption = caption(year: title.year, remarks: title.remarks)
        let chip = chip(sourceCount: title.sourceCount)
        let progress = watch.isFinished ? nil : watch.cardProgress
        var spoken = FlayerPosterTile.spokenValue(caption: caption, progress: progress, isFinished: watch.isFinished)
        if variant { spoken = [spoken, FL("经简繁转换找到")].filter { !$0.isEmpty }.joined(separator: ", ") }
        if let chip { spoken = spoken.isEmpty ? chip : spoken + ", " + chip }
        return VodCardModel(id: title.id, title: title.title, caption: caption, chip: chip, progress: progress, isFinished: watch.isFinished,
                            help: help(for: title), spokenValue: spoken, isVariantMatch: variant)
    }
}

// MARK: - Modes and entry points

/// A count belongs to its mode. While a request is pending, failing or has no rows, no counts are advertised.
enum VodModeCounts: Equatable {
    case browse(total: Int)
    case follow(series: Int, updated: Int)
    case creators(people: Int, feeds: Int)
}

enum VodPageEscape: Equatable { case ignored, clear, charts }

extension VodPageRules {
    static func modeTitle(_ mode: VodPageMode) -> String {
        switch mode {
        case .search: FL("搜索")
        case .browse: FL("分类")
        case .follow: FL("追更")
        case .creators: FL("创作者")
        }
    }

    static func summaryText(mode: VodPageMode, data: VodPageData, full: Bool = false) -> String? {
        switch (mode, data.modeCounts) {
        case (.search, _):
            let summary = summary(data)
            if case .searching = summary, data.availability.streaming, let answered = data.answeredSourceCount {
                // A retry can address fewer sources than the original query (D4).
                let fallback = data.queriedSourceCount > 0 ? data.queriedSourceCount : data.enabledSourceCount
                let total = data.searchingSourceCount > 0 ? answered + data.searchingSourceCount : fallback
                return streamingSummaryText(answered: answered, total: total)
            }
            return full ? fullSummaryText(summary) : summaryText(summary)
        case (.browse, .browse(let total)):
            return data.enabledSourceCount > 0 ? VodBrowseRules.summary(total: total) : nil
        case (.follow, .follow(let series, let updated)) where series > 0:
            let count = series == 1 ? FL("1 部在追更") : FL("\(series) 部在追更")
            let updates = updated == 1 ? FL("1 部有更新") : FL("\(updated) 部有更新")
            return count + " · " + updates
        case (.creators, .creators(let people, let feeds)) where people > 0 || feeds > 0:
            let creators = people == 1 ? FL("1 位创作者") : FL("\(people) 位创作者")
            let links = feeds == 1 ? FL("1 个订阅链接") : FL("\(feeds) 个订阅链接")
            return creators + " · " + links
        default: return nil
        }
    }

    /// The line beside the title of the results, which already says what was searched for; elsewhere the summary.
    static func caption(_ data: VodPageData) -> String? {
        guard data.mode == .search, case .results(_, let count, let sourceCount) = summary(data) else { return summaryText(mode: data.mode, data: data) }
        return [VodBrowseRules.summary(total: count), chip(sourceCount: sourceCount)].compactMap { $0 }.joined(separator: " · ")
    }

    /// The wall has its title from the first moment of a search on, so that nothing moves when the results come. A state has its own.
    static func showsResultsTitle(_ content: VodPageContent) -> Bool {
        switch content {
        case .blank, .skeleton, .grid: true
        default: false
        }
    }

    static func streamingSummaryText(answered: Int, total: Int) -> String {
        total == 1 ? FL("已收到 \(answered) / 1 个源的结果") : FL("已收到 \(answered) / \(total) 个源的结果")
    }

    static func announcement(count: Int, answered: Int?, streaming: Bool) -> String {
        guard streaming, let answered else { return announcement(count: count) }
        return answered == 1 ? FL("已收到 1 个源的结果") : FL("已收到 \(answered) 个源的结果")
    }

    static func showsPresetPrompt(_ preferences: FlayerPreferences, dismissed: Bool) -> Bool {
        preferences.vodEnabled && !dismissed && VodRecommendedSet.isUntouched(preferences)
    }

    static func showsVariantNotice(_ data: VodPageData) -> Bool {
        data.mode == .search && data.availability.variants && data.hasVariantMatches && !data.variantTitleIDs.isEmpty
            && content(data) == .grid
    }

    static func showsUpcomingAction(_ data: VodPageData) -> Bool {
        data.mode == .search && data.availability.follow && data.availability.upcoming && content(data) == .noResults
    }

    static func offersImport(_ data: VodPageData) -> Bool {
        (data.mode == .search || data.mode == .browse) && data.availability.importSources && content(data) == .noSources
    }

    static func showsCinemaAction(_ data: VodPageData) -> Bool {
        showsCinemaAction(enabled: data.availability.cinema, titleKeys: data.cinemaTitleKeys)
    }

    static func showsCinemaAction(enabled: Bool, titleKeys: Set<String>?) -> Bool {
        enabled && titleKeys != nil
    }

    static func offersCharts(_ data: VodPageData) -> Bool {
        data.mode == .search && data.availability.charts && content(data) == .grid
    }

    static func escape(text: String, composing: Bool, data: VodPageData) -> VodPageEscape {
        guard !composing, searchEnabled(data) else { return .ignored }
        if escapeClearsField(text: text) { return .clear }
        return offersCharts(data) ? .charts : .ignored
    }
}

// MARK: - Paging

/// The grid shows the first 60 cards; 显示更多 raises that by 60 and, when the raise reaches past what is loaded and a source has another
/// page, asks the store for it (`pg + 1`).
enum VodPaging {
    static let pageSize = 60

    /// How many of `total` cards the grid draws.
    static func visibleCount(total: Int, limit: Int) -> Int { max(0, min(total, limit)) }

    /// 显示更多 is shown while cards are held back or a source has another page.
    static func showsMore(total: Int, limit: Int, hasMore: Bool) -> Bool { total > limit || hasMore }

    /// A press of 显示更多: the new limit, and whether the next page must be fetched.
    static func step(total: Int, limit: Int, hasMore: Bool) -> (limit: Int, loadsNextPage: Bool) {
        let raised = limit + pageSize
        return (raised, hasMore && raised > total)
    }
}

// MARK: - Search wait timing

/// The rhythm of a search's wait (the drive browser's): quiet for 600 ms, then the skeleton, and after 10 s in all the slow summary.
enum VodSearchClock {
    /// Each step's delay counts from the step before it.
    static let schedule: [(delay: Duration, phase: DriveListingPhase)] = [
        (.zero, .quiet),
        (DriveListingPhase.skeletonDelay, .skeleton),
        (DriveListingPhase.slowDelay, .slow),
    ]

    /// The phase after `elapsed` of waiting.
    static func phase(after elapsed: Duration) -> DriveListingPhase {
        var passed: Duration = .zero
        var current = DriveListingPhase.quiet
        for step in schedule {
            passed += step.delay
            if elapsed >= passed { current = step.phase }
        }
        return current
    }
}

// MARK: - Poster fixture (snapshots)

/// Snapshots only: the page as `FlayerSession.snapshotVodPage` fixes it, in place of the store.
struct VodPageFixture {
    var data: VodPageData
    /// The text in the search field.
    var draft = ""
    /// Posters by card id (generated pictures).
    var posters: [String: NSImage] = [:]
    /// Watch state by `titleKey`.
    var watch: [String: VodTitleWatchSummary] = [:]
    var charts: VodChartsFixture?
    var browse: VodBrowseData?
    /// 追更; the poster of a series is in `posters` under its title.
    var follow: VodFollowListData?
}
