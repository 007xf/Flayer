import SwiftUI

/// Whether the poster's online lookup can be asked again, as the detail card shows it (spec 2.2).
enum CinemaLookupPhase: Equatable {
    case hidden
    /// The last lookup failed: the second line says so and the menu has 重新查找海报.
    case failed
    /// The request went out and the state has not changed yet: the item is disabled and the line says only that it was sent.
    case requested
}

/// The detail card's note under the poster: the origin line, and whether the failure line follows.
struct CinemaPosterNote: Equatable {
    var sourceLine: String?
    var showsLookupFailure: Bool
}

/// The request for a new lookup that is waiting for an answer. It lives in the detail view's own state and not across openings.
struct CinemaLookupRequest: Equatable {
    /// The failure the click answered.
    var failedAt: Date
    var requestedAt: Date
}

/// What the detail layer decides without a view (spec 2).
enum CinemaDetailRules {
    /// After this long without a change of state a requested lookup counts as skipped and the item is available again.
    static let lookupRetryWait: TimeInterval = 30

    // MARK: Versions, tags, sticky play

    /// 来源名 · 来源类型 [· 徽标] [（未连接）].
    static func copyLabel(_ copy: CinemaSourceCopy) -> String {
        var label = copy.sourceKind.map { "\(copy.sourceName) · \($0.displayName)" } ?? copy.sourceName
        if !copy.badges.isEmpty { label += " · " + copy.badges.joined(separator: " · ") }
        if !copy.isAvailable { label += FL("（未连接）") }
        return label
    }

    static let tagLimit = 20
    static let tagLength = 32

    /// Splits on Chinese and Western commas, 顿号 and white space; drops empty and repeated tags, cuts each to 32 characters, keeps 20.
    static func parseTags(_ text: String) -> [String] {
        let separators = CharacterSet(charactersIn: ",，、;；").union(.whitespacesAndNewlines) // l10n-ignore
        var seen = Set<String>()
        var tags: [String] = []
        for piece in text.components(separatedBy: separators) {
            let tag = String(piece.prefix(tagLength))
            guard !tag.isEmpty, seen.insert(tag).inserted else { continue }
            tags.append(tag)
            if tags.count == tagLimit { break }
        }
        return tags
    }

    /// The top row carries the title and a compact play button once the card's buttons have scrolled under it.
    static func showsStickyPlay(buttonsBottom: CGFloat) -> Bool { buttonsBottom < FlayerMetrics.homeTopRowHeight }

    // MARK: Body kind

    enum BodyKind: Equatable {
        case file, vod, creator
        /// A title whose files are not there (an offline disk): the episodes as a disabled list.
        case offline
    }

    static func bodyKind(_ detail: CinemaTitleDetail) -> BodyKind {
        if detail.homeTitle != nil { return .file }
        if detail.vodDetail != nil { return .vod }
        if detail.creatorDetail != nil { return .creator }
        return .offline
    }

    /// Why a title that is not there cannot play, in words; nil when it can.
    static func unavailableReason(_ title: CinemaTitle) -> String? {
        switch title.availability {
        case .available: nil
        case .offlineVolume(let name): FL("请连接磁盘“\(verbatim: name)”")
        case .unavailable: FL("此来源暂时不可用")
        }
    }

    // MARK: Poster note and lookup (backend R8)

    /// The poster's online lookup is possible: cinema (with its master switch), its online enrichment, the history and the online
    /// poster matching are all on.
    static func lookupAllowed(_ preferences: FlayerPreferences) -> Bool {
        preferences.allowsLocal(.cinema) && preferences.cinema.onlineEnrichment && preferences.persistHistory && preferences.allowsOnlinePosterMatching
    }

    static func sourceLine(_ origin: CinemaArtworkOrigin?) -> String? {
        switch origin {
        case .some(.localNFO): FL("海报来自本地资料")
        case .some(.localImage): FL("海报来自本地图片")
        case .some(.tmdb): FL("海报来自 TMDB")
        case .some(.none): FL("暂无海报")
        case nil: nil
        }
    }

    /// The origin is shown whenever it is known (nil is unknown, never "no picture" and never TMDB); the failure line only while the
    /// lookup is allowed and its state is `.failed`.
    static func posterNote(origin: CinemaArtworkOrigin?, lookup: CinemaOnlineLookupState, allowed: Bool = true) -> CinemaPosterNote? {
        var failed = false
        if allowed, case .failed = lookup { failed = true }
        let line = sourceLine(origin)
        return line == nil && !failed ? nil : CinemaPosterNote(sourceLine: line, showsLookupFailure: failed)
    }

    /// 隐藏、失败或已请求. `request` is the click that is waiting; it is over when the state is not that failure any more or the wait ended.
    static func lookupPhase(state: CinemaOnlineLookupState, allowed: Bool, request: CinemaLookupRequest?, now: Date) -> CinemaLookupPhase {
        guard allowed, case .failed(let failedAt) = state else { return .hidden }
        if let request, request.failedAt == failedAt, now.timeIntervalSince(request.requestedAt) < lookupRetryWait { return .requested }
        return .failed
    }

    /// The lines under the poster: origin first, then (only for a failure or a request) the lookup line.
    static func posterLines(note: CinemaPosterNote?, phase: CinemaLookupPhase) -> [String] {
        var lines: [String] = []
        if let line = note?.sourceLine { lines.append(line) }
        switch phase {
        case .hidden: break
        case .failed: lines.append(FL("在线查找海报没有成功。"))
        case .requested: lines.append(FL("已发出重新查找请求；如果一直没有变化，可能是这次查找被跳过了。"))
        }
        return lines
    }

    // MARK: The ⋯ menu (spec 2.4.2)

    struct VersionItem: Equatable {
        var entryID: String
        var title: String
        var isChecked: Bool
        var isEnabled: Bool
    }

    struct CategoryItem: Equatable {
        var category: CinemaMediaCategory
        var isChecked: Bool
    }

    struct Menu: Equatable {
        /// nil when the title has one copy only.
        var versions: [VersionItem]?
        var categories: [CategoryItem]
        /// 恢复自动分类 is always there and works only after the user chose a category (also one equal to the automatic one).
        var restoreAutomaticEnabled: Bool
        var showsRetryLookup: Bool
        var retryLookupEnabled: Bool
        var showsMarkWatched: Bool
        var markWatchedTitle: String
        /// What the item sets: true marks the title watched, false unwatched.
        var markWatchedValue: Bool
        var markWatchedEnabled: Bool
    }

    static func menu(title: CinemaTitle, copies: [CinemaSourceCopy], historyOn: Bool, lookup: CinemaLookupPhase) -> Menu {
        let watched = title.watchProgress == 1
        return Menu(
            versions: copies.count > 1
                ? copies.map { VersionItem(entryID: $0.entry.id, title: copyLabel($0), isChecked: $0.isPrimary, isEnabled: $0.isAvailable) } : nil,
            categories: CinemaMediaCategory.allCases.map { CategoryItem(category: $0, isChecked: $0 == title.category) },
            restoreAutomaticEnabled: title.hasCustomCategory,
            showsRetryLookup: lookup != .hidden,
            retryLookupEnabled: lookup == .failed,
            showsMarkWatched: CinemaPageRules.isFileTitle(title),
            markWatchedTitle: watched ? FL("标为未看") : FL("标为已看"), markWatchedValue: !watched,
            markWatchedEnabled: historyOn)
    }
}

// MARK: - Data and actions (spec 2.8)

/// What the layer draws, from plain values: the live layer and a render fixture both make it.
struct CinemaDetailData: Equatable {
    var title: CinemaTitle
    var detail: CinemaTitleDetail
    var historyOn = true
    var creatorOn = true
    /// The title is being opened: the main button says 正在打开… and waits.
    var isOpening = false
    /// The line above the card (the service's error, or a failed removal).
    var notice: String?
    var posterNote: CinemaPosterNote?
    var lookup: CinemaLookupPhase = .hidden
}

/// What the layer's controls do. Every closure does nothing until the live layer sets it, so that a fixture draws and a test builds the
/// layer without a service.
struct CinemaDetailActions {
    var back: () -> Void = {}
    var play: (_ fromStart: Bool) -> Void = { _ in }
    var playCopy: (CinemaSourceCopy) -> Void = { _ in }
    var playEpisode: (_ entry: CinemaEntry, _ number: Int) -> Void = { _, _ in }
    var toggleMyList: () -> Void = {}
    var setCategory: (CinemaMediaCategory?) -> Void = { _ in }
    var editTags: () -> Void = {}
    var markWatched: (Bool) -> Void = { _ in }
    var remove: () -> Void = {}
    var openOriginal: () -> Void = {}
    var openFullDetail: () -> Void = {}
    var sticky: (Bool) -> Void = { _ in }
    var dismissNotice: () -> Void = {}
    var retryHydrate: () -> Void = {}
    var retryPosterLookup: () -> Void = {}
}

/// What a render surface hands to the layer. `session.snapshotCinemaDetail` carries it; the live layer reads it before the service.
struct CinemaDetailFixture {
    var data: CinemaDetailData
    var art = HomeArt()
    /// The card's buttons have scrolled under the top row.
    var sticky = false
    /// The body of a file title (cast, episodes, details), as the title page's own fixture gives it.
    var titleFixture: TitleDetailFixture?
}

// MARK: - Rules of the card and the body

extension CinemaDetailRules {
    /// The card's buttons, as the kind of title and its state decide them.
    struct Buttons: Equatable {
        var primaryTitle: String
        var isPlayEnabled: Bool
        var showsFromStart: Bool
        var listTitle: String
        var listSymbol: String
        var showsOpenOriginal: Bool
        var isOpenOriginalEnabled: Bool
        var showsFullDetail: Bool
        /// Why the title cannot play, in words; shown under the buttons.
        var reason: String?
    }

    static func buttons(_ data: CinemaDetailData) -> Buttons {
        let title = data.title, detail = data.detail
        let inList = title.inMyList
        var result = Buttons(
            primaryTitle: CinemaPageRules.hasProgress(title) ? FL("继续播放") : FL("播放"),
            isPlayEnabled: true, showsFromStart: CinemaPageRules.hasProgress(title),
            listTitle: inList ? FL("移出我的片单") : FL("加入我的片单"), listSymbol: inList ? "checkmark" : "plus",
            showsOpenOriginal: false, isOpenOriginalEnabled: false, showsFullDetail: detail.homeTitle != nil, reason: nil)
        switch bodyKind(detail) {
        case .file:
            if let reason = unavailableReason(title) { result.isPlayEnabled = false; result.reason = reason }
        case .offline:
            result.isPlayEnabled = false
            result.reason = unavailableReason(title)
        case .vod:
            if detail.vodDetail?.isVodEnabled == false { result.isPlayEnabled = false; result.reason = FL("请先在设置中启用影视功能") }
        case .creator:
            if let creator = detail.creatorDetail {
                result.showsOpenOriginal = creator.snapshot.canOpenOriginal
                result.isPlayEnabled = creator.isFeedAvailable && creator.snapshot.hasMedia
                result.isOpenOriginalEnabled = creator.isFeedAvailable && creator.snapshot.canOpenOriginal
                if !creator.isFeedAvailable { result.reason = FL("这条订阅链接已经移除，只能查看保存的信息。") }
            }
        }
        if data.isOpening { result.primaryTitle = FL("正在打开…"); result.isPlayEnabled = false }
        return result
    }

    /// 分类名 · 年份; a creator's item has the name of its feed.
    static func eyebrow(_ detail: CinemaTitleDetail) -> String {
        if let creator = detail.creatorDetail { return creator.snapshot.feedName }
        guard let year = detail.title.year else { return detail.categoryDisplayName }
        return "\(detail.categoryDisplayName) · \(year)"
    }

    /// 类型 · 徽标 · 来自 来源名; a creator's item says when it was published.
    static func metaLine(_ detail: CinemaTitleDetail) -> String {
        if let creator = detail.creatorDetail {
            guard let date = creator.snapshot.date else { return "" }
            return FL("发布于 \(verbatim: date.formatted(Date.FormatStyle(date: .abbreviated, time: .omitted).locale(FlayerL10n.locale)))")
        }
        var parts = detail.genreNames + detail.badges
        if let source = detail.sourceCopies.first(where: \.isPrimary)?.sourceName, !source.isEmpty { parts.append(FL("来自 \(verbatim: source)")) }
        return parts.joined(separator: " · ")
    }

    /// 已看 40 %, for a title that is half watched.
    static func progressLine(_ title: CinemaTitle) -> String? {
        guard CinemaPageRules.hasProgress(title), let progress = title.watchProgress else { return nil }
        let percent = "\(Int((progress * 100).rounded()))%"
        return FL("已看 \(verbatim: percent)")
    }

    static func cardLabel(_ detail: CinemaTitleDetail) -> String {
        let meta = metaLine(detail)
        return meta.isEmpty ? detail.title.title : FL("\(verbatim: detail.title.title)，\(verbatim: meta)")
    }

    /// The spoken description of the card: the label, then the lines under the poster.
    static func cardDescription(detail: CinemaTitleDetail, posterLines: [String]) -> String {
        ([cardLabel(detail)] + posterLines).joined(separator: " ")
    }

    // MARK: Episodes and facts of a 影视 entry

    struct Fact: Equatable {
        var label: String
        var value: String
    }

    /// 年份、地区、导演、主演: the hydrated title first, the saved snapshot otherwise; an empty one is left out.
    static func vodFacts(_ vod: CinemaVodDetailState) -> [Fact] {
        let offers = vod.liveTitle?.offers ?? []
        func first(_ live: KeyPath<VodOffer, String?>, _ saved: String?) -> String? {
            let value = offers.lazy.compactMap { $0[keyPath: live] }.first { !$0.isEmpty } ?? saved
            return value.flatMap { $0.isEmpty ? nil : $0 }
        }
        var facts: [Fact] = []
        if let year = vod.liveTitle?.year ?? vod.snapshot.year { facts.append(Fact(label: FL("年份"), value: String(year))) }
        if let area = first(\.area, vod.snapshot.area) { facts.append(Fact(label: FL("地区"), value: area)) }
        if let director = first(\.director, vod.snapshot.director) { facts.append(Fact(label: FL("导演"), value: director)) }
        if let actors = first(\.actors, vod.snapshot.actors) { facts.append(Fact(label: FL("主演"), value: actors)) }
        return facts
    }

    enum VodEpisodes: Equatable {
        case hidden
        /// Twelve placeholders while the play lists load.
        case skeleton
        /// The play lists could not be read for a title that has several episodes.
        case failed
        case list(count: Int)
    }

    static func vodEpisodes(_ vod: CinemaVodDetailState) -> VodEpisodes {
        guard vod.isVodEnabled, !vod.snapshot.isFilm else { return .hidden }
        if vod.isLoading { return .skeleton }
        if vod.liveTitle == nil, vod.snapshot.episodeCount > 1 { return .failed }
        let count = max(vod.liveTitle?.maxEpisodeCount ?? 0, vod.snapshot.episodeCount)
        return count > 1 ? .list(count: count) : .hidden
    }

    /// The entry an episode button plays: the same entry with the episode number written in (spec 2.2.3).
    static func episodeEntry(_ entry: CinemaEntry, number: Int) -> CinemaEntry {
        var copy = entry
        copy.episode = number
        return copy
    }

    static let episodeButtonMinWidth: CGFloat = 52

    /// 第 N 集 and the entry's own name, for the list of an offline title.
    static func episodeRowTitle(_ entry: CinemaEntry) -> String {
        guard let number = entry.episode, number > 0 else { return entry.title }
        return episodeLabel(number) + " " + entry.title
    }

    static func offlineTag(_ entry: CinemaEntry) -> String { FL("离线磁盘") }

    static func episodeLabel(_ number: Int) -> String { FL("第 \(verbatim: String(number)) 集") }

    // MARK: The ⋯ menu as menu items

    /// The items of the menu: versions, category and the rest in the first block, 从影院移除… alone in the second.
    static func menuSections(_ menu: Menu, copies: [CinemaSourceCopy], actions: CinemaDetailActions) -> [[HomeMenuAnchor.MenuItem]] {
        var first: [HomeMenuAnchor.MenuItem] = []
        if let versions = menu.versions {
            first.append(HomeMenuAnchor.MenuItem(title: FL("版本与来源"), submenu: versions.map { item in
                HomeMenuAnchor.MenuItem(title: item.title, isEnabled: item.isEnabled, isChecked: item.isChecked) {
                    if let copy = copies.first(where: { $0.entry.id == item.entryID }) { actions.playCopy(copy) }
                }
            }))
        }
        var categories = menu.categories.map { item in
            HomeMenuAnchor.MenuItem(title: item.category.displayName, isChecked: item.isChecked) { actions.setCategory(item.category) }
        }
        categories.append(HomeMenuAnchor.MenuItem(title: FL("恢复自动分类"), isEnabled: menu.restoreAutomaticEnabled) { actions.setCategory(nil) })
        first.append(HomeMenuAnchor.MenuItem(title: FL("分类"), submenu: categories))
        if menu.showsRetryLookup {
            first.append(HomeMenuAnchor.MenuItem(title: FL("重新查找海报"), isEnabled: menu.retryLookupEnabled) { actions.retryPosterLookup() })
        }
        first.append(HomeMenuAnchor.MenuItem(title: FL("编辑标签…")) { actions.editTags() })
        if menu.showsMarkWatched {
            first.append(HomeMenuAnchor.MenuItem(title: menu.markWatchedTitle, isEnabled: menu.markWatchedEnabled) {
                actions.markWatched(menu.markWatchedValue)
            })
        }
        return [first, [HomeMenuAnchor.MenuItem(title: FL("从影院移除…")) { actions.remove() }]]
    }
}

extension CinemaArtwork {
    @MainActor static func live(_ service: CinemaArtworkService) -> Self {
        Self(start: { service.start(for: $0) }, updates: { service.updates(for: $0, includeBackdrop: $1) })
    }
}

/// The mounted detail keeps these controls across an artwork refresh. A new title starts a fresh detail session.
struct CinemaDetailUpdates: ViewModifier {
    let title: CinemaTitle
    let artwork: CinemaArtwork
    let art: FlayerLocal<HomeArt>
    let sticky: FlayerLocal<Bool>
    let request: FlayerLocal<CinemaLookupRequest?>
    let failure: FlayerLocal<String?>
    @Environment(\.flayerReduceMotion) private var reduceMotion

    func body(content: Content) -> some View {
        content
            .onChange(of: title.id, initial: true) { _, _ in
                sticky.value = false
                request.value = nil
                failure.value = nil
            }
            .task(id: title.id) {
                art.value = artwork.start(title).art
                for await frame in artwork.updates(title, true) {
                    if Task.isCancelled { break }
                    withAnimation(FlayerMotion.optional(FlayerMotion.standard, reduceMotion: reduceMotion)) { art.value = frame }
                }
            }
    }
}

// MARK: - The live layer

/// The detail layer of the cinema (spec 2): over the page while `cinema.selectedTitle` is set. It draws the column's top row itself (back
/// pill; once the card's buttons have scrolled away, the title and a compact play button), as the 影视 detail layer does.
struct CinemaDetailLive: View {
    let session: FlayerSession
    let layout: HomeLayout.Frame
    let page: HomePage
    let selectPage: (HomePage) -> Void

    @StateObject private var sticky = FlayerLocal(false)
    @StateObject private var art = FlayerLocal(HomeArt())
    @StateObject private var request = FlayerLocal<CinemaLookupRequest?>(nil)
    @StateObject private var clock = FlayerLocal(Date())
    @StateObject private var tick = FlayerLocal(0)
    @StateObject private var failure = FlayerLocal<String?>(nil)
    @StateObject private var focusMoreRequest = FlayerLocal(0)
    @Environment(\.flayerReduceMotion) private var reduceMotion

    var body: some View {
        if let fixture = session.snapshotCinemaDetail {
            frame(data: fixture.data, art: fixture.art, showsSticky: fixture.sticky, titleFixture: fixture.titleFixture, actions: CinemaDetailActions())
        } else if session.cinemaOn {
            live(session.cinema)
        }
    }

    @ViewBuilder private func live(_ cinema: CinemaService) -> some View {
        if let title = cinema.selectedTitle, let detail = cinema.selectedDetail {
            let data = makeData(cinema, title: title, detail: detail)
            frame(data: data, art: art.value, showsSticky: sticky.value, titleFixture: nil, actions: actions(cinema, title: title, detail: detail))
                .modifier(CinemaDetailUpdates(title: title, artwork: .live(cinema.artwork), art: art,
                                              sticky: sticky, request: request, failure: failure))
                .task(id: request.value) { await followRequest(cinema, title: title) }
                .onChange(of: session.creatorOn) { _, on in
                    // The creator switch went off under an open creator item: the layer has nothing to show.
                    if !on, CinemaPageRules.isCreatorOnly(title) { cinema.closeDetail() }
                }
        }
    }

    private func makeData(_ cinema: CinemaService, title: CinemaTitle, detail: CinemaTitleDetail) -> CinemaDetailData {
        _ = tick.value
        let allowed = CinemaDetailRules.lookupAllowed(session.cinemaPreferences)
        let state = allowed ? cinema.onlineLookupState(for: title.id) : .disabled
        let phase = CinemaDetailRules.lookupPhase(state: state, allowed: allowed, request: request.value, now: clock.value)
        return CinemaDetailData(title: title, detail: detail, historyOn: session.historyOn, creatorOn: session.creatorOn,
                                isOpening: session.cinemaPage.openingTitleID == title.id, notice: failure.value ?? cinema.lastError,
                                posterNote: CinemaDetailRules.posterNote(origin: cinema.artworkOrigin(for: title.id), lookup: state, allowed: allowed),
                                lookup: phase)
    }

    /// A requested lookup waits for the state to change, at most `lookupRetryWait`; the backend does not say that it started.
    private func followRequest(_ cinema: CinemaService, title: CinemaTitle) async {
        guard let asked = request.value else { return }
        let deadline = asked.requestedAt.addingTimeInterval(CinemaDetailRules.lookupRetryWait)
        while !Task.isCancelled, Date() < deadline {
            try? await Task.sleep(for: .milliseconds(500))
            if cinema.onlineLookupState(for: title.id) != .failed(asked.failedAt) { tick.value += 1; return }
        }
        guard !Task.isCancelled else { return }
        clock.value = Date()
        tick.value += 1
    }

    private func frame(data: CinemaDetailData, art: HomeArt, showsSticky: Bool, titleFixture: TitleDetailFixture?, actions: CinemaDetailActions) -> some View {
        let buttons = CinemaDetailRules.buttons(data)
        let bar = HomeTopRow.DetailBar(
            backTitle: FL("影院"), backLabel: FL("返回影院"), back: actions.back,
            stickyTitle: showsSticky ? data.title.title : nil,
            play: showsSticky ? HomeTopRow.DetailBar.Play(title: buttons.primaryTitle, isEnabled: buttons.isPlayEnabled) { actions.play(false) } : nil)
        return ZStack(alignment: .top) {
            CinemaDetailBody(session: session, data: data, art: art, titleFixture: titleFixture, focusMoreRequest: focusMoreRequest.value, actions: actions)
                .id(data.title.id)
            HomeTopRow(compact: layout.compactTopRow, scrolled: showsSticky, page: page, selectPage: selectPage,
                       openSearch: { session.ui.overlay = .mediaSearch }, openPalette: { session.ui.overlay = .palette }, openAction: { $0.run(session: session) }, detail: bar)
                .animation(FlayerMotion.optional(FlayerMotion.quick, reduceMotion: reduceMotion), value: showsSticky)
        }
    }

    // MARK: Actions

    private func actions(_ cinema: CinemaService, title: CinemaTitle, detail: CinemaTitleDetail) -> CinemaDetailActions {
        var a = CinemaDetailActions()
        a.back = { cinema.closeDetail() }
        a.play = { fromStart in Task { await session.cinemaPlay(title, fromStart: fromStart) } }
        a.playCopy = { copy in Task { await session.cinemaPlayEntry(copy.entry, in: title) } }
        a.playEpisode = { entry, number in Task { await session.cinemaPlayEntry(CinemaDetailRules.episodeEntry(entry, number: number), in: title) } }
        a.toggleMyList = { run { try await cinema.setInMyList(!title.inMyList, for: title) } }
        a.setCategory = { category in run { try await cinema.setCustomCategory(category, for: title) } }
        a.editTags = {
            Task {
                defer { focusMoreRequest.value &+= 1 }
                guard let tags = await CinemaTagsDialog.run(window: session.window, current: title.tags) else { return }
                run { try await cinema.setCustomTags(tags, for: title) }
            }
        }
        a.markWatched = { watched in Task { _ = await cinema.markWatched(title, watched: watched) } }
        a.remove = {
            Task {
                guard await session.cinemaConfirmRemoval(named: title.title, isSource: false) else {
                    focusMoreRequest.value &+= 1
                    return
                }
                do { try await cinema.removeFromCinema(title: title) } catch {
                    failure.value = CinemaAddRules.failureText(adding: false, error: error)
                }
            }
        }
        a.openOriginal = {
            guard let creator = detail.creatorDetail?.snapshot else { return }
            Task {
                do { _ = try await session.openSubscriptionItem(feed: creator.feedID, item: creator.itemID, originalOnly: true) } catch {
                    session.ui.showOSD(error.localizedDescription)
                }
            }
        }
        a.openFullDetail = {
            guard let home = detail.homeTitle else { return }
            cinema.closeDetail()
            session.ui.navigation.openStandaloneTitle(home)
        }
        a.sticky = { if sticky.value != $0 { sticky.value = $0 } }
        a.dismissNotice = { failure.value = nil; cinema.clearLastError() }
        a.retryHydrate = { cinema.openDetail(for: title) }
        a.retryPosterLookup = {
            guard case .failed(let failedAt) = cinema.onlineLookupState(for: title.id) else { return }
            let now = Date()
            request.value = CinemaLookupRequest(failedAt: failedAt, requestedAt: now)
            clock.value = now
            cinema.retryOnlineLookup(for: title.id)
        }
        return a
    }

    /// Runs a write of the service; a failure goes to the line above the card.
    private func run(_ work: @escaping () async throws -> Void) {
        Task {
            do { try await work() } catch { failure.value = error.localizedDescription }
        }
    }
}

// MARK: - The body

/// The layer's content under the top row, drawn from plain values: the card and the body of its kind.
struct CinemaDetailBody: View {
    let session: FlayerSession
    let data: CinemaDetailData
    var art = HomeArt()
    var titleFixture: TitleDetailFixture?
    var focusMoreRequest = 0
    var actions: CinemaDetailActions

    @StateObject private var overviewExpanded = FlayerLocal(false)
    @Environment(\.flayerReduceMotion) private var reduceMotion

    private static let scrollSpace = "cinemaDetailScroll"

    var body: some View {
        GeometryReader { proxy in
            let inner = max(proxy.size.width - FlayerMetrics.homeMargin * 2, 0)
            let compact = TitleDetailLayout.isCompact(innerWidth: inner)
            FlayerScrollView {
                VStack(alignment: .leading, spacing: FlayerMetrics.detailSectionGap) {
                    if let notice = data.notice {
                        FlayerInlineNotice(text: notice, actions: [FlayerNoticeAction(title: FL("知道了"), action: actions.dismissNotice)])
                    }
                    CinemaDetailCard(data: data, art: art, compact: compact, scrollSpace: Self.scrollSpace, expanded: overviewExpanded.value,
                                     toggleExpanded: { withAnimation(FlayerMotion.optional(FlayerMotion.standard, reduceMotion: reduceMotion)) { overviewExpanded.value.toggle() } },
                                     focusMoreRequest: focusMoreRequest, actions: actions)
                    kindBody(inner: inner, compact: compact)
                }
                .padding(.horizontal, FlayerMetrics.homeMargin)
                .padding(.top, FlayerSpace.xs)
                .padding(.bottom, FlayerMetrics.homeBottomInset)
                .frame(maxWidth: .infinity, minHeight: max(proxy.size.height - FlayerMetrics.homeTopRowHeight, 0), alignment: .topLeading)
            }
            // The scroll view starts under the top row, so nothing that has scrolled above it shows through the row's scrim.
            .coordinateSpace(.named(Self.scrollSpace))
            .padding(.top, FlayerMetrics.homeTopRowHeight)
            .clipped()
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    @ViewBuilder private func kindBody(inner: CGFloat, compact: Bool) -> some View {
        switch CinemaDetailRules.bodyKind(data.detail) {
        case .file:
            if let home = data.detail.homeTitle {
                CinemaFileSections(session: session, cinemaTitle: data.title, home: home, fixture: titleFixture, innerWidth: inner, compact: compact)
            }
        case .offline:
            CinemaOfflineEpisodes(detail: data.detail)
                .frame(maxWidth: FlayerMetrics.detailContentMaxWidth, alignment: .leading)
        case .vod:
            if let vod = data.detail.vodDetail {
                CinemaVodSections(data: data, vod: vod, actions: actions)
                    .frame(maxWidth: FlayerMetrics.detailContentMaxWidth, alignment: .leading)
            }
        case .creator:
            EmptyView()
        }
    }
}

// MARK: - The card

/// The dark card (spec 2.2): poster with the note under it, eyebrow, title, facts, tags, progress, overview, buttons, and 「⋯」. The
/// poster, blurred, is its ground.
struct CinemaDetailCard: View {
    let data: CinemaDetailData
    var art = HomeArt()
    let compact: Bool
    let scrollSpace: String
    let expanded: Bool
    let toggleExpanded: () -> Void
    var focusMoreRequest = 0
    var actions: CinemaDetailActions

    @StateObject private var anchor = HomeMenuAnchor()
    @FocusState private var focus: Focus?
    @Environment(\.flayerReduceMotion) private var reduceMotion
    enum Focus: Hashable { case primary, more }

    var body: some View {
        let title = data.title
        let width = compact ? FlayerMetrics.posterWidth : FlayerMetrics.cinemaDetailPosterWidth
        let lines = CinemaDetailRules.posterLines(note: data.posterNote, phase: data.lookup)
        let poster = VStack(alignment: .leading, spacing: FlayerSpace.xs) {
            HomePosterFace(image: art.image, width: width, progress: nil, finished: false, shadow: .heroPoster).accessibilityHidden(true)
            ForEach(Array(lines.enumerated()), id: \.offset) { index, line in
                Text(line).flayerFont(.cardCaption)
                    .foregroundStyle(data.lookup != .hidden && index == lines.count - 1 ? AnyShapeStyle(FlayerPalette.warningText) : AnyShapeStyle(FlayerPalette.OnImage.textSecondary))
                    .fixedSize(horizontal: false, vertical: true).accessibilityHidden(true)
            }
        }
        .frame(width: width, alignment: .leading)
        Group {
            if compact {
                VStack(alignment: .leading, spacing: FlayerSpace.lg) {
                    poster
                    texts(title)
                }
            } else {
                HStack(alignment: .center, spacing: FlayerMetrics.detailCardGap) {
                    poster
                    texts(title)
                }
            }
        }
        .padding(FlayerSpace.xl)
        .frame(maxWidth: .infinity, alignment: .leading)
        .overlay(alignment: .topTrailing) { moreButton.padding(FlayerSpace.md) }
        .background(HomeHeroGround(art: art, stripShown: false, stacked: compact))
        .clipShape(RoundedRectangle(cornerRadius: FlayerRadius.hero, style: .continuous))
        .flayerFamilyRoot(.onVideo)
        .accessibilityElement(children: .contain)
        .accessibilityLabel(CinemaDetailRules.cardDescription(detail: data.detail, posterLines: lines))
        .onKeyPress(keys: [.return]) { press in
            guard press.modifiers == .command, CinemaDetailRules.buttons(data).isPlayEnabled else { return .ignored }
            actions.play(false)
            return .handled
        }
    }

    private var moreButton: some View {
        FlayerIconButton(symbol: "ellipsis", label: FL("更多")) {
            let menu = CinemaDetailRules.menu(title: data.title, copies: data.detail.sourceCopies, historyOn: data.historyOn, lookup: data.lookup)
            anchor.popUp(sections: CinemaDetailRules.menuSections(menu, copies: data.detail.sourceCopies, actions: actions), atTrailingEdge: true,
                         onCancel: { focus = .more })
        }
        .focused($focus, equals: .more)
        .background(HomeMenuAnchorView(anchor: anchor))
        .onChange(of: focusMoreRequest) { _, _ in DispatchQueue.main.async { focus = .more } }
    }

    private func texts(_ title: CinemaTitle) -> some View {
        let buttons = CinemaDetailRules.buttons(data)
        let meta = CinemaDetailRules.metaLine(data.detail)
        return VStack(alignment: .leading, spacing: 0) {
            Text(CinemaDetailRules.eyebrow(data.detail)).flayerFont(.eyebrow).foregroundStyle(FlayerPalette.textSecondary).lineLimit(1).truncationMode(.tail)
            Text(title.title).flayerFont(.heroTitle).foregroundStyle(FlayerPalette.textPrimary).lineLimit(2).truncationMode(.tail)
                .fixedSize(horizontal: false, vertical: true).help(title.title)
                .padding(.top, FlayerSpace.gap)
            if !meta.isEmpty {
                Text(meta).flayerFont(.rowLabel).foregroundStyle(FlayerPalette.textSecondary).lineLimit(2).truncationMode(.tail)
                    .padding(.top, FlayerSpace.xs)
            }
            if let overview = data.detail.overview, !overview.isEmpty {
                TitleDetailOverview(text: overview, expanded: expanded, toggle: toggleExpanded).padding(.top, FlayerSpace.md)
            }
            if !title.tags.isEmpty {
                FlayerFlowLayout(spacing: FlayerSpace.gap) {
                    ForEach(title.tags, id: \.self) { FlayerBadge(text: $0, tone: .neutral) }
                }
                .padding(.top, FlayerSpace.md)
            }
            if let progress = title.watchProgress, let line = CinemaDetailRules.progressLine(title) {
                VStack(alignment: .leading, spacing: FlayerSpace.xxs) {
                    HomeProgressBar(progress: progress, width: nil)
                    Text(line).flayerFont(.cardCaption).foregroundStyle(FlayerPalette.textSecondary)
                }
                .frame(maxWidth: 280, alignment: .leading)
                .padding(.top, FlayerSpace.md)
            }
            buttonRow(buttons)
                .padding(.top, FlayerSpace.pill)
                .onGeometryChange(for: Bool.self, of: { CinemaDetailRules.showsStickyPlay(buttonsBottom: $0.frame(in: .named(scrollSpace)).maxY + FlayerMetrics.homeTopRowHeight) },
                                  action: { actions.sticky($0) })
            if buttons.showsFullDetail {
                FlayerPillButton(title: FL("查看完整详情"), style: .ghost, size: .compact, action: actions.openFullDetail)
                    .padding(.top, FlayerSpace.sm).padding(.leading, -FlayerSpace.md)
            }
            if let reason = buttons.reason {
                Text(reason).flayerFont(.cardCaption).foregroundStyle(FlayerPalette.warningText)
                    .fixedSize(horizontal: false, vertical: true).padding(.top, FlayerSpace.md)
            }
        }
        .frame(maxWidth: FlayerMetrics.detailTextMaxWidth, alignment: .leading)
    }

    private func buttonRow(_ buttons: CinemaDetailRules.Buttons) -> some View {
        DriveHeroButtons {
            HStack(spacing: FlayerSpace.control) {
                FlayerCapsuleButton(title: buttons.primaryTitle, symbol: "play.fill", style: .onImagePrimary, isEnabled: buttons.isPlayEnabled) { actions.play(false) }
                    .focused($focus, equals: .primary)
                    .task(id: buttons.isPlayEnabled) { if buttons.isPlayEnabled { focus = .primary } }
                if buttons.showsOpenOriginal {
                    FlayerCapsuleButton(title: FL("打开原页"), symbol: "safari", style: .onImageSecondary, isEnabled: buttons.isOpenOriginalEnabled, action: actions.openOriginal)
                }
            }
        } second: {
            if buttons.showsFromStart {
                FlayerCapsuleButton(title: FL("从头播放"), style: .onImageSecondary, isEnabled: buttons.isPlayEnabled) { actions.play(true) }
            }
        } third: {
            FlayerCapsuleButton(title: buttons.listTitle, symbol: buttons.listSymbol, style: .onImageSecondary, action: actions.toggleMyList)
                .accessibilityValue(data.title.inMyList ? FL("在我的片单里") : "")
        }
    }
}

// MARK: - Bodies of the four kinds

/// A file title's cast, episodes or files and details: the title page's own sections under the card.
struct CinemaFileSections: View {
    let session: FlayerSession
    let home: HomeTitle
    let innerWidth: CGFloat
    let compact: Bool

    @StateObject private var model: TitleDetailModel
    @ObservedObject private var posters: FlayerPosterStore

    init(session: FlayerSession, cinemaTitle: CinemaTitle, home: HomeTitle, fixture: TitleDetailFixture?, innerWidth: CGFloat, compact: Bool) {
        self.session = session
        self.home = home
        self.innerWidth = innerWidth
        self.compact = compact
        let service = session.home
        let made = fixture == nil ? session.cinema.detailService.makeHomeDetailModel(for: cinemaTitle, homeService: service) : nil
        _model = StateObject(wrappedValue: made ?? TitleDetailModel(title: home, home: service, fixture: fixture))
        _posters = ObservedObject(wrappedValue: service.posters)
    }

    var body: some View {
        LazyVStack(alignment: .leading, spacing: FlayerMetrics.detailSectionGap, pinnedViews: [.sectionHeaders]) {
            TitleDetailSections(model: model, session: session, innerWidth: innerWidth, compact: compact)
        }
        .modifier(TitleDetailScreen.LoadTask(model: model, title: home, posters: posters, preferences: session.cinemaPreferences))
        .onDisappear { model.stop() }
    }
}

/// The episodes of a title whose files are not there: a disabled list.
struct CinemaOfflineEpisodes: View {
    let detail: CinemaTitleDetail

    var body: some View {
        if detail.episodes.count > 1 {
            VStack(alignment: .leading, spacing: 0) {
                CinemaDetailSectionTitle(title: FL("选集"))
                ForEach(detail.episodes) { entry in
                    FlayerRow(title: CinemaDetailRules.episodeRowTitle(entry), subtitle: nil, symbol: "film", action: {}) {
                        Text(CinemaDetailRules.offlineTag(entry)).flayerFont(.cardCaption).foregroundStyle(FlayerPalette.textSecondary)
                    }
                    .disabled(true)
                    .frame(minHeight: FlayerMetrics.rowHeight)
                }
            }
            .accessibilityElement(children: .contain)
        }
    }
}

/// 资料 and 选集 of a 影视 entry.
struct CinemaVodSections: View {
    let data: CinemaDetailData
    let vod: CinemaVodDetailState
    var actions: CinemaDetailActions

    /// The episode button that has the keyboard focus (the arrow keys move it).
    @FocusState private var episodeFocus: Int?

    var body: some View {
        VStack(alignment: .leading, spacing: FlayerMetrics.detailSectionGap) {
            let facts = CinemaDetailRules.vodFacts(vod)
            if !facts.isEmpty {
                VStack(alignment: .leading, spacing: FlayerSpace.sm) {
                    CinemaDetailSectionTitle(title: FL("资料"))
                    FlayerLabelValueGrid(rows: facts.map { (label: $0.label, value: $0.value) })
                }
            }
            episodes
        }
    }

    @ViewBuilder private var episodes: some View {
        switch CinemaDetailRules.vodEpisodes(vod) {
        case .hidden:
            EmptyView()
        case .skeleton:
            VStack(alignment: .leading, spacing: FlayerSpace.md) {
                HStack(alignment: .firstTextBaseline, spacing: FlayerMetrics.sectionHeaderGap) {
                    Text(FL("选集")).flayerFont(.sectionTitle).foregroundStyle(FlayerPalette.textPrimary).accessibilityAddTraits(.isHeader)
                    Text(FL("正在读取选集…")).flayerFont(.cardCaption).foregroundStyle(FlayerPalette.textSecondary)
                }
                LazyVGrid(columns: [GridItem(.adaptive(minimum: CinemaDetailRules.episodeButtonMinWidth), spacing: FlayerSpace.sm)], alignment: .leading, spacing: FlayerSpace.sm) {
                    ForEach(0..<12, id: \.self) { _ in
                        RoundedRectangle(cornerRadius: FlayerRadius.control, style: .continuous).fill(FlayerPalette.quietFill).frame(height: FlayerMetrics.chipHeight)
                    }
                }
                .accessibilityHidden(true)
            }
        case .failed:
            VStack(alignment: .leading, spacing: FlayerSpace.md) {
                CinemaDetailSectionTitle(title: FL("选集"))
                FlayerInlineNotice(text: FL("暂时取不到这部影视的选集。播放时会按保存的信息再试一次。"),
                                   actions: [FlayerNoticeAction(title: FL("重试"), action: actions.retryHydrate)])
            }
        case .list(let count):
            VStack(alignment: .leading, spacing: FlayerSpace.md) {
                CinemaDetailSectionTitle(title: FL("选集"))
                FlayerFlowLayout(spacing: FlayerSpace.sm, lineSpacing: FlayerSpace.sm) {
                    ForEach(1...count, id: \.self) { number in
                        FlayerPillButton(title: String(number), style: .secondary, size: .compact, minWidth: CinemaDetailRules.episodeButtonMinWidth) { play(number) }
                            .accessibilityLabel(CinemaDetailRules.episodeLabel(number))
                            .accessibilityValue(isCurrent(number) ? FL("正在看") : "")
                            .focused($episodeFocus, equals: number)
                    }
                }
                .onKeyPress(keys: [.leftArrow, .rightArrow]) { press in
                    // The buttons wrap in a flow, so only the sideways keys are ours; the rows are left to the system.
                    guard let current = episodeFocus,
                          let next = HomeLayout.neighbor(of: current - 1, count: count, columns: count, direction: press.key == .leftArrow ? .left : .right)
                    else { return .ignored }
                    episodeFocus = next + 1
                    return .handled
                }
            }
            .focusSection()
        }
    }

    private func isCurrent(_ number: Int) -> Bool {
        CinemaPageRules.hasProgress(data.title) && data.title.primaryEntry?.episode == number
    }

    private func play(_ number: Int) {
        guard let entry = data.title.primaryEntry ?? data.title.entries.first(where: { $0.vod != nil }) else { return }
        actions.playEpisode(entry, number)
    }
}

// MARK: - The tag form

/// 编辑标签: a field with the tags as one line; 保存 returns the parsed tags.
struct CinemaTagsForm: View {
    let onCancel: () -> Void
    let onSave: ([String]) -> Void

    @StateObject private var text: FlayerLocal<String>

    init(current: [String], onCancel: @escaping () -> Void, onSave: @escaping ([String]) -> Void) {
        self.onCancel = onCancel
        self.onSave = onSave
        _text = StateObject(wrappedValue: FlayerLocal(current.joined(separator: "，"))) // l10n-ignore
    }

    var body: some View {
        FlayerDialogFrame(title: FL("编辑标签"), symbol: "tag", message: FL("用逗号或空格分隔多个标签。标签只保存在影院里。"), confirmTitle: FL("保存"),
                          onCancel: onCancel, onConfirm: save) {
            FlayerFormRow(FL("标签"), layout: .stacked) {
                FlayerField(placeholder: FL("例如：周末重温"), text: Binding(get: { text.value }, set: { text.value = $0 }), autofocus: true, onSubmit: save)
            }
        }
    }

    private func save() { onSave(CinemaDetailRules.parseTags(text.value)) }
}

@MainActor enum CinemaTagsDialog {
    /// The tags the user saved; nil when the form was cancelled.
    static func run(window: NSWindow?, current: [String]) async -> [String]? {
        await FlayerDialog.run(window: window ?? NSApp.keyWindow ?? NSApp.mainWindow) { finish in
            CinemaTagsForm(current: current, onCancel: { finish(nil) }, onSave: { finish($0) })
        }
    }
}

/// The section heading of the detail layer's own bodies; the size of the file-class sections (`.sectionTitle`), not the small settings heading.
struct CinemaDetailSectionTitle: View {
    let title: String
    var body: some View {
        Text(title).flayerFont(.sectionTitle).foregroundStyle(FlayerPalette.textPrimary).accessibilityAddTraits(.isHeader)
    }
}
