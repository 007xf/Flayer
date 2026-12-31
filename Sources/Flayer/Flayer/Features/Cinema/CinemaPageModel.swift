import AppKit
import Foundation

// MARK: - Phases, notices and focus

/// What the cinema page shows (spec 1.3). The order of `CinemaPageRules.phase` is the order of the table.
enum CinemaPagePhase: Equatable {
    case loading
    case failed(String)
    case noSources
    case scanningEmpty(Int)
    case allOffline
    case noTitles
    case noMatch
    case content
}

/// A strip above the content (spec 1.2.3).
enum CinemaNotice: Equatable, Identifiable {
    case error(String)
    /// A source whose last scan did not reach everything; it is the only error on the page then.
    case scan(CinemaScanReport)
    case organizer(String)
    case offlineRemote(Int)
    case notice(String)

    var id: String {
        switch self {
        case .error: "error"
        case .scan(let report): "scan." + report.sourceID
        case .organizer: "organizer"
        case .offlineRemote: "offlineRemote"
        case .notice: "notice"
        }
    }
}

/// The keyboard focus of the page: a title in one place (the same title may sit in several shelves) or the hero's poster.
struct CinemaFocusID: Hashable {
    /// The shelf the tile belongs to; nil for the wall and the hero.
    var shelf: String?
    var title: String
    var isHero = false

    static func hero(_ title: String) -> Self { Self(shelf: nil, title: title, isHero: true) }
    static func tile(_ title: String, shelf: String? = nil) -> Self { Self(shelf: shelf, title: title) }
    /// No poster: the page keeps the keyboard for one that was scrolled away (`RoomKeyHold`).
    static let hold = Self(shelf: "hold", title: "")
}

/// What a click on a poster does (spec 1.4.2).
enum CinemaPosterRule {
    enum Surface: Equatable { case shelves, wall }
    enum Gesture: Equatable { case click, doubleClick, hoverPlayButton, infoButton, returnKey, space, commandReturn }
    enum Outcome: Equatable {
        /// The detail layer opens. `armsDoubleClick`: a second click right after plays the title.
        case openDetail(armsDoubleClick: Bool)
        case play
        case nothing
    }

    static func outcome(_ gesture: Gesture, on surface: Surface) -> Outcome {
        switch (surface, gesture) {
        case (.shelves, .click): .openDetail(armsDoubleClick: true)
        case (.shelves, .doubleClick): .play
        case (.shelves, .hoverPlayButton): .play
        case (.shelves, .infoButton): .nothing
        case (.shelves, .returnKey): .openDetail(armsDoubleClick: false)
        case (.wall, .click): .play
        case (.wall, .doubleClick): .nothing
        case (.wall, .hoverPlayButton): .nothing
        case (.wall, .infoButton): .openDetail(armsDoubleClick: false)
        case (.wall, .returnKey): .play
        case (_, .space): .openDetail(armsDoubleClick: false)
        case (_, .commandReturn): .play
        }
    }

    /// The poster tile's `playOnHover` exists only where a click opens the detail.
    static func hasHoverPlay(on surface: Surface) -> Bool { surface == .shelves }
    /// The info button exists only where a click plays.
    static func hasInfoButton(on surface: Surface) -> Bool { surface == .wall }
}

/// What "显示全部" on a shelf sets (spec 1.4.4).
enum CinemaShelfJump: Equatable {
    case myList, unwatched, recentlyAdded
    case scope(CinemaShelfScope)
    case category(CinemaMediaCategory)
    case genre(CinemaGenre, name: String)
    case source(String, name: String)

    /// An entered shelf can fall out of the catalogue; its heading belongs to the jump, not the current rows.
    var shelfTitle: String {
        switch self {
        case .myList: FL("我的片单")
        case .unwatched: FL("未观看")
        case .recentlyAdded: FL("最近添加")
        case .scope(let scope): CinemaPageRules.scopeTitle(scope)
        case .category(let category): category.shelfTitle
        case .genre(_, let name), .source(_, let name): name
        }
    }

    /// Shelf provenance is view-only; a later filter edit must not leave an unrelated shelf heading behind.
    func isCurrent(in state: CinemaFilterState, jumpedToGrid: Bool) -> Bool {
        switch self {
        case .myList: state.myListOnly
        case .unwatched: state.unwatchedOnly
        case .recentlyAdded: jumpedToGrid && state.filter.sortOrder == .recentlyAdded
        case .scope(let scope): state.shelfScope == scope
        case .category(let category): state.filter.category == category
        case .genre(let genre, _): state.filter.genre == genre
        case .source(let id, _): state.sourceFilterID == id
        }
    }
}

/// The filter the service holds, as one value (so that a jump and a reset can be tested without a service).
struct CinemaFilterState: Equatable {
    var filter = CinemaFilter()
    var sourceFilterID: String?
    var myListOnly = false
    var unwatchedOnly = false
    var shelfScope: CinemaShelfScope?

    /// Six filter controls, plus the optional scope entered from a shelf. Sort is not a filter.
    var activeCount: Int {
        var count = 0
        if !filter.query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { count += 1 }
        if filter.category != nil { count += 1 }
        if filter.genre != nil { count += 1 }
        if sourceFilterID != nil { count += 1 }
        if myListOnly { count += 1 }
        if unwatchedOnly { count += 1 }
        if shelfScope != nil { count += 1 }
        return count
    }

    var hasFilter: Bool { activeCount > 0 }
    /// A sort other than the default only shows in the grid, so it also asks for it and lets the reset button act.
    var hasChanges: Bool { hasFilter || filter.sortOrder != CinemaFilter().sortOrder }
}

// MARK: - Rules

/// The page's decisions, as pure functions (spec 1.2, 1.3, 1.4, 1.7).
enum CinemaPageRules {
    // MARK: Mode and grid

    /// Full browsing always shows the poster wall and never writes the preference.
    static func effectiveMode(displayMode: CinemaDisplayMode, fullBrowse: Bool) -> CinemaDisplayMode { fullBrowse ? .posterWall : displayMode }

    /// The grid shows in the poster wall, with any filter or search word, with a sort the shelves cannot show, and after a jump.
    static func showsGrid(mode: CinemaDisplayMode, fullBrowse: Bool, state: CinemaFilterState, jumped: Bool = false) -> Bool {
        effectiveMode(displayMode: mode, fullBrowse: fullBrowse) == .posterWall || state.hasChanges || jumped
    }

    /// The filter the page goes by: with creators switched off, their shelf's scope does not count.
    static func shownState(_ state: CinemaFilterState, creatorOn: Bool) -> CinemaFilterState {
        var state = state
        if !creatorOn, state.shelfScope == .creatorPicks { state.shelfScope = nil }
        return state
    }

    /// The mode on screen, which the header's control selects and the menu ticks: a grid is the wall whatever the preference says.
    static func selectedMode(showsGrid: Bool, displayMode: CinemaDisplayMode) -> CinemaDisplayMode { showsGrid ? .posterWall : displayMode }

    /// Full browsing ends when the window is not full screen any more (the system left it: the green button, Esc outside the page).
    static func leavesFullBrowse(isFullscreen: Bool, browsing: Bool) -> Bool { browsing && !isFullscreen }

    /// The click rule of the surface that is on screen.
    static func surface(showsGrid: Bool, mode: CinemaDisplayMode, fullBrowse: Bool) -> CinemaPosterRule.Surface {
        effectiveMode(displayMode: mode, fullBrowse: fullBrowse) == .posterWall ? .wall : .shelves
    }

    // MARK: Phase

    static func phase(hasLoadedOnce: Bool, lastError: String?, sourceCount: Int, titleCount: Int, scanningCount: Int, allSourcesOffline: Bool,
                      showsGrid: Bool, matchCount: Int) -> CinemaPagePhase {
        if !hasLoadedOnce { return lastError.map { .failed($0) } ?? .loading }
        if titleCount == 0 {
            if sourceCount == 0 { return .noSources }
            if scanningCount > 0 { return .scanningEmpty(scanningCount) }
            return allSourcesOffline ? .allOffline : .noTitles
        }
        if showsGrid && matchCount == 0 { return .noMatch }
        return .content
    }

    /// The first load is over once a refresh has ended without an error. A later refresh never takes the page back to the skeleton.
    static func isLoaded(hasLoadedOnce: Bool, isLoading: Bool, lastError: String?) -> Bool {
        hasLoadedOnce || (!isLoading && lastError == nil)
    }

    // MARK: Creators (spec 1.7)

    /// A title whose every entry is a creator's item.
    static func isCreatorOnly(_ title: CinemaTitle) -> Bool { !title.entries.isEmpty && title.entries.allSatisfy { $0.creator != nil } }

    static func visible(_ titles: [CinemaTitle], creatorOn: Bool) -> [CinemaTitle] {
        creatorOn ? titles : titles.filter { !isCreatorOnly($0) }
    }

    static func visibleShelves(_ shelves: [CinemaShelf], creatorOn: Bool) -> [CinemaShelf] {
        guard !creatorOn else { return shelves }
        return shelves.compactMap { shelf in
            if shelf.kind == .creatorPicks { return nil }
            let kept = visible(shelf.titles, creatorOn: false)
            return kept.isEmpty ? nil : CinemaShelf(id: shelf.id, title: shelf.title, titles: kept, kind: shelf.kind)
        }
    }

    static func visibleHero(_ hero: [CinemaHeroItem], creatorOn: Bool) -> [CinemaTitle] {
        visible(hero.map(\.title), creatorOn: creatorOn)
    }

    // MARK: Text

    static func heroEyebrow(_ title: CinemaTitle) -> String {
        if let progress = title.watchProgress, progress > 0, progress < 1 { return FL("继续观看") }
        return title.inMyList ? FL("我的片单") : FL("最近添加")
    }

    static func hasProgress(_ title: CinemaTitle) -> Bool {
        guard let progress = title.watchProgress else { return false }
        return progress > 0 && progress < 1
    }

    static func isFinished(_ title: CinemaTitle) -> Bool { title.watchProgress == 1 }

    /// 年份 · 分类名 · 集数 of the hero.
    static func heroMeta(_ title: CinemaTitle) -> String {
        var parts: [String] = []
        if let year = title.year { parts.append(String(year)) }
        parts.append(title.category.displayName)
        if (title.category == .series || title.category == .anime), title.episodeCount > 0 { parts.append(FL("\(title.episodeCount) 集")) }
        return parts.joined(separator: " · ")
    }

    /// The line under the hero's title: why it is there (the progress line says so for a film that was begun), the facts and the genres.
    static func heroFacts(_ title: CinemaTitle) -> String {
        let genres = title.genres.map(CinemaCategorizer.genreName).filter { !$0.isEmpty }
        return ((hasProgress(title) ? [] : [heroEyebrow(title)]) + [heroMeta(title)]
            + (genres.isEmpty ? [] : [genres.prefix(3).joined(separator: FL("、"))])).joined(separator: " · ")
    }

    /// 剩余 1 小时 52 分钟, for a file whose length is known; otherwise how much was watched.
    static func heroRemaining(_ title: CinemaTitle) -> String? {
        guard hasProgress(title), let entry = title.primaryEntry else { return nil }
        if entry.resumePosition > 0, entry.resumePosition < entry.duration,
           let text = HomeRules.remainingText(seconds: entry.duration - entry.resumePosition) { return text }
        return CinemaDetailRules.progressLine(title)
    }

    static func caption(_ title: CinemaTitle) -> String? {
        if title.category == .series || title.category == .anime, title.episodeCount > 0 {
            let lead = title.year.map(String.init) ?? title.category.displayName
            return FL("\(lead) · \(title.episodeCount) 集")
        }
        if title.category == .collection, let badge = title.badges.first { return badge }
        return title.year.map(String.init) ?? title.category.displayName
    }

    enum Availability: Equatable { case available, offlineVolume, unavailable }

    static func availability(_ title: CinemaTitle) -> Availability {
        switch title.availability {
        case .available: .available
        case .offlineVolume: .offlineVolume
        case .unavailable: .unavailable
        }
    }

    static func spokenValue(_ title: CinemaTitle) -> String {
        var parts: [String] = []
        let base = FlayerPosterTile.spokenValue(caption: caption(title), progress: title.watchProgress, isFinished: isFinished(title))
        if !base.isEmpty { parts.append(base) }
        switch availability(title) {
        case .available: break
        case .offlineVolume: parts.append(FL("离线磁盘"))
        case .unavailable: parts.append(FL("暂时不可用"))
        }
        if title.inMyList { parts.append(FL("在我的片单里")) }
        return parts.joined(separator: ", ")
    }

    /// The backend's own title for 点播精选 breaks the glossary; the page says 影视精选.
    static func scopeTitle(_ scope: CinemaShelfScope) -> String {
        switch scope {
        case .continueWatching: FL("继续观看")
        case .creatorPicks: FL("创作者精选")
        case .vodPicks: FL("影视精选")
        }
    }

    static func shelfTitle(_ shelf: CinemaShelf) -> String { shelf.kind == .vodPicks ? scopeTitle(.vodPicks) : shelf.title }

    /// The VoiceOver hint of a poster follows the click rule of the surface.
    static func posterHint(on surface: CinemaPosterRule.Surface) -> String {
        surface == .shelves ? FL("打开这部影片的详情") : FL("播放这部影片")
    }

    // MARK: Summary

    enum Summary: Equatable {
        case counts(titles: Int, sources: Int)
        case filtered(shown: Int, total: Int, scope: CinemaShelfScope? = nil)

        var text: String {
            switch self {
            case .counts(let titles, let sources):
                return sources > 0 ? FL("\(titles) 部影片 · \(sources) 个来源") : FL("\(titles) 部影片")
            case .filtered(let shown, let total, let scope):
                let count = FL("显示 \(shown) 部，共 \(total) 部")
                return [scope.map(CinemaPageRules.scopeTitle), count].compactMap { $0 }.joined(separator: " · ")
            }
        }
    }

    /// The "shown of total" line belongs to the six filters and the search word (spec 1.2.1); a sort alone leaves the counts.
    static func summary(total: Int, shown: Int, sourceCount: Int, state: CinemaFilterState) -> Summary {
        state.hasFilter ? .filtered(shown: shown, total: total, scope: state.shelfScope) : .counts(titles: total, sources: sourceCount)
    }

    // MARK: Jumps from a shelf

    static func jump(for kind: CinemaShelfKind, creatorOn: Bool = true) -> CinemaShelfJump? {
        switch kind {
        case .myList: .myList
        case .unwatched: .unwatched
        case .recentlyAdded: .recentlyAdded
        case .movies: .category(.movie)
        case .series: .category(.series)
        case .anime: .category(.anime)
        case .collections: .category(.collection)
        case .genre(let id, let name): .genre(CinemaGenre(id), name: name)
        case .source(let id, let name, _): .source(id, name: name)
        case .continueWatching: .scope(.continueWatching)
        case .creatorPicks: creatorOn ? .scope(.creatorPicks) : nil
        case .vodPicks: .scope(.vodPicks)
        case .other: nil
        }
    }

    /// Maximum tiles rendered inside one horizontal shelf carousel; 显示全部 jumps to the full filtered grid.
    static let shelfCarouselLimit = 40

    /// 显示全部 appears where the shelf maps to a filter and has more titles than the row shows.
    static func showsAll(_ shelf: CinemaShelf, totalCount: Int, visibleCount: Int) -> Bool {
        jump(for: shelf.kind) != nil && totalCount > visibleCount
    }

    /// 显示全部 appears where the shelf maps to a filter and has more titles than the row shows.
    static func showsAll(_ shelf: CinemaShelf, visibleCount: Int) -> Bool {
        showsAll(shelf, totalCount: shelf.titles.count, visibleCount: visibleCount)
    }

    /// The filter after a jump, and whether the grid has to be opened by hand (a jump to 最近添加 sets no filter).
    static func apply(_ jump: CinemaShelfJump, to state: CinemaFilterState) -> (state: CinemaFilterState, opensGrid: Bool) {
        var next = state
        var opensGrid = false
        switch jump {
        case .scope(let scope):
            next.shelfScope = scope
            if scope == .continueWatching { next.filter.sortOrder = .recentlyPlayed }
        case .myList: next.myListOnly = true
        case .unwatched: next.unwatchedOnly = true
        case .recentlyAdded: next.filter.sortOrder = .recentlyAdded; opensGrid = true
        case .category(let category): next.filter.category = category
        case .genre(let genre, _): next.filter.genre = genre
        case .source(let id, _): next.sourceFilterID = id
        }
        return (next, opensGrid)
    }

    // MARK: Filter menu (spec 1.4.4)

    struct FilterMenu: Equatable {
        var categories: [CinemaMediaCategory]
        var genres: [CinemaGenre]
        var showsSources: Bool
        var includesSort: Bool
        var activeCount: Int
        var canReset: Bool
        /// 筛选 or 筛选 · n.
        var buttonTitle: String { activeCount > 0 ? FL("筛选 · \(activeCount)") : FL("筛选") }
        /// The VoiceOver value of the button.
        var spokenValue: String? { activeCount > 0 ? FL("\(activeCount) 项筛选") : nil }
    }

    static func filterMenu(titles: [CinemaTitle], sources: [CinemaSource], state: CinemaFilterState, narrow: Bool) -> FilterMenu {
        let present = Set(titles.map(\.category))
        var seen = Set<String>()
        var genres: [CinemaGenre] = []
        for title in titles {
            for genre in title.genres where seen.insert(CinemaCategorizer.genreKey(genre)).inserted { genres.append(genre) }
        }
        genres.sort { CinemaCategorizer.genreName($0).localizedStandardCompare(CinemaCategorizer.genreName($1)) == .orderedAscending }
        return FilterMenu(categories: CinemaMediaCategory.allCases.filter(present.contains), genres: genres, showsSources: sources.count >= 2,
                          includesSort: narrow, activeCount: state.activeCount, canReset: state.hasChanges)
    }

    static func sortTitle(_ order: CinemaSortOrder) -> String {
        switch order {
        case .recentlyAdded: FL("最近添加")
        case .recentlyPlayed: FL("最近播放")
        case .title: FL("片名")
        case .year: FL("年份")
        }
    }

    // MARK: Notices (spec 1.2.3)

    static func notices(phase: CinemaPagePhase, lastError: String?, scanReport: CinemaScanReport? = nil, organizerOn: Bool, organizerText: String?, sources: [CinemaSource],
                        hasTitles: Bool, lastNotice: String?) -> [CinemaNotice] {
        var list: [CinemaNotice] = []
        if !isFailed(phase) {
            if let scanReport { list.append(.scan(scanReport)) } else if let lastError { list.append(.error(lastError)) }
        }
        if organizerOn, let organizerText { list.append(.organizer(organizerText)) }
        let offline = sources.filter { $0.kind.isRemote && !$0.isOnline }.count
        if offline > 0, hasTitles { list.append(.offlineRemote(offline)) }
        if let lastNotice { list.append(.notice(lastNotice)) }
        return list
    }

    private static func isFailed(_ phase: CinemaPagePhase) -> Bool {
        if case .failed = phase { return true }
        return false
    }

    static func noticeText(_ notice: CinemaNotice) -> String {
        switch notice {
        case .error(let text), .organizer(let text), .notice(let text): text
        case .scan(let report): report.message
        case .offlineRemote(let count): FL("有 \(count) 个网盘来源暂时无法连接，显示的是上次扫描的结果。")
        }
    }

    // MARK: Header visibility (spec 1.3, 1.7)

    static func showsControls(_ phase: CinemaPagePhase) -> Bool { phase == .content || phase == .noMatch }

    // MARK: Keyboard

    enum Arrow: Equatable { case up, down, left, right }

    /// Where an arrow key goes in the shelves: left and right inside a row (they stop at the ends), up and down to the same place in
    /// the next row (past the end it takes the last tile). `rows[0]` is the hero when there is one. Nil when nothing moves.
    static func shelfMove(from current: CinemaFocusID, arrow: Arrow, rows: [[CinemaFocusID]]) -> CinemaFocusID? {
        let rows = rows.filter { !$0.isEmpty }
        guard let r = rows.firstIndex(where: { $0.contains(current) }), let c = rows[r].firstIndex(of: current) else { return nil }
        switch arrow {
        case .left: return c > 0 ? rows[r][c - 1] : nil
        case .right: return c < rows[r].count - 1 ? rows[r][c + 1] : nil
        case .up: return r > 0 ? rows[r - 1][min(c, rows[r - 1].count - 1)] : nil
        case .down: return r < rows.count - 1 ? rows[r + 1][min(c, rows[r + 1].count - 1)] : nil
        }
    }

    /// The focus a bare arrow key gives when nothing has it: the title that had it last, else the first.
    static func initialFocus(remembered: String?, ids: [CinemaFocusID]) -> CinemaFocusID? {
        if let remembered, let match = ids.first(where: { $0.title == remembered }) { return match }
        return ids.first
    }

    /// The search draft goes to the filter after 0.15 s and never while the input method is composing.
    static let searchDelay: TimeInterval = 0.15
    static func commitsSearchDraft(_ draft: String, current: String, hasMarkedText: Bool) -> Bool { !hasMarkedText && draft != current }

    // MARK: Tile

    enum TileAction: Equatable {
        case play(resume: Bool)
        case playFromStart
        case openDetail
        case toggleMyList(inList: Bool)
        case markWatched(Bool)
        case remove
    }

    struct TileMenuItem: Equatable {
        var action: TileAction
        var title: String
        var isEnabled = true
        var help: String?
    }

    /// A title with at least one real file behind it (not only a 影视 or creator entry).
    static func isFileTitle(_ title: CinemaTitle) -> Bool { title.entries.contains { $0.vod == nil && $0.creator == nil } }

    /// The context menu of a poster, in groups (a separator between groups).
    static func tileMenu(for title: CinemaTitle, historyOn: Bool) -> [[TileMenuItem]] {
        let resume = hasProgress(title)
        var first = [TileMenuItem(action: .play(resume: resume), title: resume ? FL("继续播放") : FL("播放"))]
        if resume { first.append(TileMenuItem(action: .playFromStart, title: FL("从头播放"))) }
        first.append(TileMenuItem(action: .openDetail, title: FL("查看详情")))
        var second = [TileMenuItem(action: .toggleMyList(inList: title.inMyList), title: title.inMyList ? FL("移出我的片单") : FL("加入我的片单"))]
        if isFileTitle(title) {
            let watched = !isFinished(title)
            second.append(TileMenuItem(action: .markWatched(watched), title: watched ? FL("标为已看") : FL("标为未看"), isEnabled: historyOn,
                                       help: historyOn ? nil : FL("记录播放历史已关闭")))
        }
        return [first, second, [TileMenuItem(action: .remove, title: FL("从影院移除…"))]]
    }

    /// The VoiceOver actions of a poster: the one the click does not do, and the list toggle.
    static func tileSpokenActions(for title: CinemaTitle, on surface: CinemaPosterRule.Surface) -> [TileMenuItem] {
        let opposite = surface == .shelves
            ? TileMenuItem(action: .play(resume: hasProgress(title)), title: hasProgress(title) ? FL("继续播放") : FL("播放"))
            : TileMenuItem(action: .openDetail, title: FL("查看详情"))
        return [opposite, TileMenuItem(action: .toggleMyList(inList: title.inMyList), title: title.inMyList ? FL("移出我的片单") : FL("加入我的片单"))]
    }
}

// MARK: - Errors of the service

extension CinemaService {
    /// The scan the page has something to say about.
    var pageScanReport: CinemaScanReport? {
        if case .scan(let report) = currentError { return report }
        return nil
    }

    /// An error that is not a scan's report. A report never stands for a library that could not be read.
    var pageError: String? {
        switch currentError {
        case .action(let text), .other(let text): text
        case .scan, nil: lastError == nil ? nil : undismissedLoadError
        }
    }

    /// The answer to `pageError`. It takes nothing else with it: a report behind it has not been seen yet.
    func dismissPageError() {
        if actionError != nil { clearActionErrorIfNeeded() } else { dismissCurrentOrdinaryError() }
    }

    /// The error of something done to a title: the detail layer shows no other.
    var actionError: String? {
        if case .action(let text) = currentError { return text }
        return nil
    }
}

// MARK: - Data

/// What the page reads of the service, as plain values.
struct CinemaPageInput {
    var hasLoadedOnce = false
    var lastError: String?
    var scanReport: CinemaScanReport?
    var lastNotice: String?
    var sources: [CinemaSource] = []
    var allTitles: [CinemaTitle] = []
    var filteredTitles: [CinemaTitle] = []
    var hero: [CinemaHeroItem] = []
    var shelves: [CinemaShelf] = []
    var scanningCount = 0
    var state = CinemaFilterState()
    var displayMode: CinemaDisplayMode = .shelves
    var fullBrowse = false
    var isNarrow = false
    var openingTitleID: String?
    var heroIndex = 0
    var historyOn = true
    var creatorOn = true
    var organizerOn = false
    var organizerText: String?
    var jumpedToGrid = false
    var openedShelf: CinemaShelfJump?
}

/// Everything the page body draws (spec 1.6).
struct CinemaPageData: Equatable {
    var phase: CinemaPagePhase
    var showsGrid: Bool
    var clickRule: CinemaPosterRule.Surface
    var hero: [CinemaTitle]
    var heroIndex: Int
    var shelves: [CinemaShelf]
    var shelfTotalCounts: [String: Int] = [:]
    var gridTitles: [CinemaTitle]
    var totalCount: Int
    var sourceCount: Int
    var summary: CinemaPageRules.Summary
    var state: CinemaFilterState
    var filterMenu: CinemaPageRules.FilterMenu
    var sources: [CinemaSource]
    var scanningCount: Int
    var notices: [CinemaNotice]
    var isFullBrowse: Bool
    var isNarrow: Bool
    var openingTitleID: String?
    var historyOn: Bool
    var displayMode: CinemaDisplayMode
    var openedShelfTitle: String?

    var selectedMode: CinemaDisplayMode { CinemaPageRules.selectedMode(showsGrid: showsGrid, displayMode: displayMode) }
    var shelfPageTitle: String? { openedShelfTitle ?? state.shelfScope.map(CinemaPageRules.scopeTitle) }

    var showsControls: Bool { CinemaPageRules.showsControls(phase) }
    var showsSegment: Bool { showsControls && !isFullBrowse }
    var showsScanIndicator: Bool {
        if case .scanningEmpty = phase { return false } // The empty state owns the sole Stop action.
        return scanningCount > 0
    }
    var showsGridMode: Bool { displayMode == .posterWall }

    static func make(_ input: CinemaPageInput) -> CinemaPageData {
        let state = CinemaPageRules.shownState(input.state, creatorOn: input.creatorOn)
        let all = CinemaPageRules.visible(input.allTitles, creatorOn: input.creatorOn)
        let matches = CinemaPageRules.visible(input.filteredTitles, creatorOn: input.creatorOn)
        let grid = CinemaPageRules.showsGrid(mode: input.displayMode, fullBrowse: input.fullBrowse, state: state, jumped: input.jumpedToGrid)
        let phase = CinemaPageRules.phase(
            hasLoadedOnce: input.hasLoadedOnce, lastError: input.lastError, sourceCount: input.sources.count, titleCount: all.count,
            scanningCount: input.scanningCount, allSourcesOffline: !input.sources.isEmpty && input.sources.allSatisfy { !$0.isOnline },
            showsGrid: grid, matchCount: matches.count)
        let hero = CinemaPageRules.visibleHero(input.hero, creatorOn: input.creatorOn)
        let enteredShelf = input.openedShelf.flatMap { jump -> String? in
            guard grid, jump.isCurrent(in: state, jumpedToGrid: input.jumpedToGrid) else { return nil }
            return jump.shelfTitle
        }
        var seenShelves = Set<String>()
        let rawShelves = grid ? [] : CinemaPageRules.visibleShelves(input.shelves, creatorOn: input.creatorOn)
            .filter { shelf in
                guard seenShelves.insert(shelf.id).inserted else { return false }
                return !(shelf.kind == .continueWatching && shelf.titles.count == 1 && shelf.titles.first?.id == hero.first?.id)
            }
        let shelfTotalCounts = Dictionary(rawShelves.map { ($0.id, $0.titles.count) }, uniquingKeysWith: { first, _ in first })
        let shelves = rawShelves.map { shelf in
            shelf.titles.count > CinemaPageRules.shelfCarouselLimit
                ? CinemaShelf(id: shelf.id, title: shelf.title, titles: Array(shelf.titles.prefix(CinemaPageRules.shelfCarouselLimit)), kind: shelf.kind)
                : shelf
        }
        return CinemaPageData(
            phase: phase, showsGrid: grid,
            clickRule: CinemaPageRules.surface(showsGrid: grid, mode: input.displayMode, fullBrowse: input.fullBrowse),
            hero: hero, heroIndex: hero.isEmpty ? 0 : min(max(input.heroIndex, 0), hero.count - 1),
            shelves: shelves, shelfTotalCounts: shelfTotalCounts,
            gridTitles: grid ? matches : [], totalCount: all.count, sourceCount: input.sources.count,
            summary: CinemaPageRules.summary(total: all.count, shown: matches.count, sourceCount: input.sources.count, state: state),
            state: state,
            filterMenu: CinemaPageRules.filterMenu(titles: all, sources: input.sources, state: state, narrow: input.isNarrow),
            sources: input.sources, scanningCount: input.scanningCount,
            notices: CinemaPageRules.notices(phase: phase, lastError: input.lastError, scanReport: input.scanReport, organizerOn: input.organizerOn,
                                             organizerText: input.organizerText, sources: input.sources, hasTitles: !all.isEmpty,
                                             lastNotice: input.lastNotice),
            isFullBrowse: input.fullBrowse, isNarrow: input.isNarrow, openingTitleID: input.openingTitleID, historyOn: input.historyOn,
            displayMode: input.displayMode, openedShelfTitle: enteredShelf)
    }
}

/// What the page's controls do. Every closure does nothing until the Live wrapper sets it, so that a fixture draws and a test builds
/// the page without a service.
struct CinemaPageActions {
    var play: (CinemaTitle, _ fromStart: Bool) -> Void = { _, _ in }
    var openDetail: (CinemaTitle, _ arm: Bool) -> Void = { _, _ in }
    var setMode: (CinemaDisplayMode) -> Void = { _ in }
    var setQuery: (String) -> Void = { _ in }
    var setCategory: (CinemaMediaCategory?) -> Void = { _ in }
    var setGenre: (CinemaGenre?) -> Void = { _ in }
    var setSource: (String?) -> Void = { _ in }
    var setMyListOnly: (Bool) -> Void = { _ in }
    var setUnwatchedOnly: (Bool) -> Void = { _ in }
    var setSort: (CinemaSortOrder) -> Void = { _ in }
    var resetFilters: () -> Void = {}

    func selectMode(_ mode: CinemaDisplayMode) {
        if mode == .shelves { resetFilters() }
        setMode(mode)
    }

    var jump: (CinemaShelfJump) -> Void = { _ in }
    var toggleMyList: (CinemaTitle) -> Void = { _ in }
    var markWatched: (CinemaTitle, Bool) -> Void = { _, _ in }
    var remove: (CinemaTitle) -> Void = { _ in }
    var stopScan: () -> Void = {}
    var scanAll: () -> Void = {}
    var addFolder: () -> Void = {}
    var manageSources: () -> Void = {}
    var toggleFullBrowse: () -> Void = {}
    var dismissNotice: (CinemaNotice) -> Void = { _ in }
    var noticeAction: (CinemaNotice) -> Void = { _ in }
    /// Scans one source again (the notice about its last scan).
    var rescan: (_ sourceID: String) -> Void = { _ in }
    var heroPage: (Int) -> Void = { _ in }
    var focusChanged: (String?) -> Void = { _ in }
    var scrolled: (Bool) -> Void = { _ in }
    var retry: () -> Void = {}
}

/// Fetches the picture of a title. The body never touches the session: the Live wrapper hands the service's artwork in, a fixture hands
/// generated pictures (spec 0.4).
struct CinemaArtwork {
    var start: (CinemaTitle) -> HomeArt.Start = { _ in .init(art: HomeArt(), showsPlaceholder: true, transitions: false) }
    var updates: (CinemaTitle, _ backdrop: Bool) -> AsyncStream<HomeArt> = { _, _ in AsyncStream { $0.finish() } }
    /// Where the window's ground takes the title's picture from: the service when there is one, a fixture's own picture otherwise.
    var ground: (CinemaTitle) -> RoomSubject.Source = { .cinema($0) }

    /// The symbol of the still placeholder of a title without a picture.
    static func placeholderSymbol(for title: CinemaTitle) -> String { CinemaArtworkService.placeholder(for: title).symbolName }
}

/// What a render surface hands to the page. `session.snapshotCinema` carries it; the Live wrapper reads it before the service.
struct CinemaPageFixture {
    var data: CinemaPageData
    var images: [String: NSImage] = [:]
    /// The search word shown in the field (the data's filter holds the same text).
    var searchText = ""
    /// The title that shows a hover-only control (the info button) as if the pointer were over it.
    var hoveredTitleID: String?
}
