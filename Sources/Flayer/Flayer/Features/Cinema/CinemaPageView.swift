import AppKit
import SwiftUI

/// The private cinema as the home column hosts it: the page, and the detail layer over it while a title is open. Both name the film on
/// the window's ground and say what the window's top row carries.
struct CinemaPageView: View {
    let session: FlayerSession
    let layout: HomeLayout.Frame
    let page: HomePage
    let selectPage: (HomePage) -> Void

    @StateObject private var scrolled = FlayerLocal(false)
    /// How clear the ground is behind the detail layer. The page under it asks for the same, so that the two never contradict each other.
    @StateObject private var detailFocus = FlayerLocal(RoomFocus.clear)
    @Environment(\.flayerReduceMotion) private var reduceMotion
    @Environment(\.flayerSnapshot) private var snapshot

    private var isFixture: Bool { session.snapshotCinema != nil }
    private var isDetailFixture: Bool { session.snapshotCinemaDetail != nil }

    var body: some View {
        // A fixture stands in for the service: it is never created for a snapshot.
        let showingDetail = isDetailFixture || (!isFixture && session.isCinemaDetailOpen)
        let moved = scrolled.value || snapshot?.homeScrolled == true
        ZStack(alignment: .top) {
            if !isDetailFixture {
                CinemaPageLive(session: session, layout: layout, scrolled: { if scrolled.value != $0 { scrolled.value = $0 } },
                               coveredFocus: showingDetail ? detailFocus.value : nil)
                    .roomBar(RoomBarItems(page: page, searchWidth: RoomMetrics.searchWidthCinema, scrolled: moved), covered: showingDetail) {
                        HomeTopRow(compact: layout.compactTopRow, scrolled: moved, page: page, selectPage: selectPage,
                                   openSearch: { session.ui.overlay = .mediaSearch }, openPalette: { session.ui.overlay = .palette }, openAction: { $0.run(session: session) })
                    }
                    .opacity(showingDetail ? 0 : 1)
                    // It sinks first, and comes back once the detail has sunk.
                    .animation(FlayerMotion.adaptive(showingDetail ? FlayerMotion.pageOut : FlayerMotion.page, reduceMotion: reduceMotion), value: showingDetail)
                    .allowsHitTesting(!showingDetail)
                    .disabled(showingDetail)
                    .accessibilityHidden(showingDetail)
            }

            if showingDetail {
                CinemaDetailLive(session: session, layout: layout, page: page, selectPage: selectPage, focus: detailFocus)
                    .transition(FlayerMotion.transition(.page, reduceMotion: reduceMotion))
            }
        }
        .animation(FlayerMotion.adaptive(FlayerMotion.page, reduceMotion: reduceMotion), value: showingDetail)
        .onChange(of: showingDetail) { detailFocus.value = .clear }
    }
}

/// A request to put the keyboard focus on a title again (the detail layer that it opened has closed, or playback ended).
struct CinemaFocusRestore: Equatable {
    var titleID: String
    var serial: Int
    /// The page was only covered and stands where it was left: the title gets the focus and nothing scrolls.
    var keepsPlace = false
}

// MARK: - The live page

/// The page for the service: reads `session.cinema`, keeps the search draft, and wires every action. A fixture of a render surface
/// takes the service's place.
struct CinemaPageLive: View {
    let session: FlayerSession
    let layout: HomeLayout.Frame
    let scrolled: (Bool) -> Void
    /// The detail layer lies over the page and the ground is as clear as it says.
    var coveredFocus: RoomFocus?

    @StateObject private var draft = FlayerLocal("")
    @StateObject private var skeletonShown = FlayerLocal(false)
    @StateObject private var restore = FlayerLocal<CinemaFocusRestore?>(nil)
    @Environment(\.flayerSnapshot) private var snapshot

    var body: some View {
        if let fixture = session.snapshotCinema {
            CinemaPageBody(data: fixture.data, layout: layout, draft: .constant(fixture.searchText), searchExpanded: .constant(!fixture.searchText.isEmpty),
                           skeletonShown: true, restore: nil, artwork: CinemaPageLive.artwork(of: fixture), hoveredTitleID: fixture.hoveredTitleID,
                           actions: CinemaPageActions(), scrolled: scrolled, coveredFocus: coveredFocus)
        } else {
            live
        }
    }

    /// The pictures of a fixture, as the body asks for them.
    static func artwork(of fixture: CinemaPageFixture) -> CinemaArtwork {
        CinemaArtwork(start: { title in
            let image = fixture.images[title.id]
            return HomeArt.Start(art: HomeArt(image: image, backdrop: image), showsPlaceholder: image == nil, transitions: false)
        }, updates: { _, _ in AsyncStream { $0.finish() } }, ground: { .pictures(still: nil, poster: fixture.images[$0.id]) })
    }

    // MARK: Live

    @ViewBuilder private var live: some View {
        if session.cinemaOn {
            liveBody(session.cinema)
        } else {
            Color.clear
        }
    }

    func input(_ cinema: CinemaService, page: CinemaPageState) -> CinemaPageInput {
        CinemaPageInput(
            hasLoadedOnce: page.hasLoadedOnce, lastError: cinema.pageError ?? page.removalFailure, scanReport: cinema.pageScanReport, lastNotice: cinema.lastNotice, sources: cinema.sources,
            allTitles: cinema.snapshot.allTitles, filteredTitles: cinema.filteredTitles, hero: cinema.heroCandidates, shelves: cinema.shelves,
            scanningCount: cinema.scanningSourceIDs.count,
            state: filterState(cinema),
            displayMode: cinema.displayMode, fullBrowse: page.fullBrowse != nil, isNarrow: layout.innerWidth < FlayerMetrics.cinemaNarrowBreakpoint,
            openingTitleID: page.openingTitleID, heroIndex: page.heroIndex, historyOn: session.historyOn, creatorOn: session.creatorOn,
            organizerOn: session.organizerOn, organizerText: session.organizerOn ? session.organizerRecovery.noticeText : nil,
            jumpedToGrid: page.showsGridForJump, openedShelf: page.openedShelf)
    }

    private func liveBody(_ cinema: CinemaService) -> some View {
        let page = session.cinemaPage
        let current = input(cinema, page: page)
        let data = CinemaPageData.make(current)
        let searchBinding = Binding(get: { draft.value }, set: { draft.value = $0 })
        return CinemaPageBody(data: data, layout: layout, draft: searchBinding,
                              searchExpanded: Binding(get: { page.searchExpanded }, set: { page.searchExpanded = $0 }),
                              skeletonShown: skeletonShown.value, restore: restore.value,
                              artwork: CinemaArtwork(start: { cinema.artwork.start(for: $0) },
                                                     updates: { cinema.artwork.updates(for: $0, includeBackdrop: $1) }),
                              hoveredTitleID: nil, actions: actions(cinema, page: page), scrolled: scrolled, coveredFocus: coveredFocus,
                              openFailure: session.openFailure, session: session)
            .task {
                cinema.start()
                markLoaded(cinema, page: page)
                if let id = page.focusedTitleID { restore.value = CinemaFocusRestore(titleID: id, serial: 1) }
            }
            .onChange(of: session.creatorOn, initial: true) { _, on in
                if !on, cinema.shelfScope == .creatorPicks { cinema.setShelfScope(nil) }
            }
            .onChange(of: current.state, initial: true) { discardExitedShelf(cinema, page: page) }
            .onChange(of: page.showsGridForJump) { discardExitedShelf(cinema, page: page) }
            .onChange(of: cinema.displayMode) { _, mode in
                if mode == .shelves { page.openedShelf = nil }
            }
            .onChange(of: cinema.isLoading) { markLoaded(cinema, page: page) }
            .onChange(of: cinema.pageError) { markLoaded(cinema, page: page) }
            .task(id: draft.value) { await commitSearch(cinema) }
            .task(id: data.phase == .loading) {
                guard data.phase == .loading else { skeletonShown.value = false; return }
                try? await Task.sleep(for: DriveListingPhase.skeletonDelay)
                if !Task.isCancelled { skeletonShown.value = true }
            }
            .task(id: cinema.sources.map(\.id)) {
                if session.organizerOn { await session.organizerRecovery.check(sources: cinema.sources) }
            }
            .onAppear {
                session.cinemaSearchDraft.text = draft
                if CinemaPageRules.leavesFullBrowse(isFullscreen: session.ui.isFullscreen, browsing: page.fullBrowse != nil) { session.exitCinemaFullBrowse() }
                if draft.value.isEmpty { draft.value = cinema.filter.query }
            }
            .onDisappear { cinema.clearLastNotice(); page.removalFailure = nil }
            .onChange(of: session.ui.isFullscreen) { _, now in
                if CinemaPageRules.leavesFullBrowse(isFullscreen: now, browsing: page.fullBrowse != nil) { session.exitCinemaFullBrowse() }
            }
            .onChange(of: cinema.selectedTitle?.id) { old, new in
                // The detail layer closed: the poster that opened it takes the focus back (the page is enabled again a moment after).
                guard old != nil, new == nil, let id = page.focusedTitleID else { return }
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) { restore.value = CinemaFocusRestore(titleID: id, serial: (restore.value?.serial ?? 0) + 1, keepsPlace: true) }
            }
            .onChange(of: cinema.scanningSourceIDs.isEmpty) { wasEmpty, isEmpty in
                if !wasEmpty, isEmpty { AccessibilityNotification.Announcement(FL("扫描完成")).post() }
            }
            .onChange(of: cinema.filter.query) { _, query in
                // A reset (or a jump) cleared the filter: the field follows.
                if query.isEmpty, !draft.value.isEmpty { draft.value = "" }
            }
    }

    /// The first load is over once a refresh has ended without an error.
    private func markLoaded(_ cinema: CinemaService, page: CinemaPageState) {
        guard !page.hasLoadedOnce, CinemaPageRules.isLoaded(hasLoadedOnce: false, isLoading: cinema.isLoading, lastError: cinema.pageError) else { return }
        page.hasLoadedOnce = true
    }

    /// The draft reaches the filter 0.15 s after the last key, and never while the input method is composing.
    private func commitSearch(_ cinema: CinemaService) async {
        guard draft.value != cinema.filter.query else { return }
        while !Task.isCancelled {
            try? await Task.sleep(for: .milliseconds(Int(CinemaPageRules.searchDelay * 1000)))
            if Task.isCancelled { return }
            let marked = FlayerInputOwnership.hasMarkedText(in: session.window ?? NSApp.keyWindow)
            if CinemaPageRules.commitsSearchDraft(draft.value, current: cinema.filter.query, hasMarkedText: marked) {
                cinema.filter.query = draft.value
                return
            }
            if draft.value == cinema.filter.query { return }
        }
    }

    // MARK: Actions

    private func filterState(_ cinema: CinemaService) -> CinemaFilterState { CinemaFilterState(of: cinema) }

    private func discardExitedShelf(_ cinema: CinemaService, page: CinemaPageState) {
        if let shelf = page.openedShelf, !shelf.isCurrent(in: filterState(cinema), jumpedToGrid: page.showsGridForJump) {
            page.openedShelf = nil
        }
    }

    func actions(_ cinema: CinemaService, page: CinemaPageState) -> CinemaPageActions {
        var a = session.cinemaModeActions(cinema, page: page)
        a.play = { title, fromStart in Task { await session.cinemaPlay(title, fromStart: fromStart) } }
        a.openDetail = { title, arm in
            page.focusedTitleID = title.id
            page.armedTitleID = arm ? title.id : nil
            cinema.openDetail(for: title)
        }
        a.setQuery = { draft.value = $0; cinema.filter.query = $0 }
        a.setCategory = { cinema.filter.category = $0; discardExitedShelf(cinema, page: page) }
        a.setGenre = { cinema.filter.genre = $0; discardExitedShelf(cinema, page: page) }
        a.setSource = { cinema.sourceFilterID = $0; discardExitedShelf(cinema, page: page) }
        a.setMyListOnly = { cinema.myListOnly = $0; discardExitedShelf(cinema, page: page) }
        a.setUnwatchedOnly = { cinema.unwatchedOnly = $0; discardExitedShelf(cinema, page: page) }
        a.setSort = { cinema.filter.sortOrder = $0; discardExitedShelf(cinema, page: page) }
        a.jump = { jump in
            if jump == .scope(.creatorPicks), !session.creatorOn { return }
            let result = CinemaPageRules.apply(jump, to: filterState(cinema))
            let next = result.state
            cinema.setShelfScope(next.shelfScope)
            if next.filter != cinema.filter { cinema.filter = next.filter }
            if next.sourceFilterID != cinema.sourceFilterID { cinema.sourceFilterID = next.sourceFilterID }
            if next.myListOnly != cinema.myListOnly { cinema.myListOnly = next.myListOnly }
            if next.unwatchedOnly != cinema.unwatchedOnly { cinema.unwatchedOnly = next.unwatchedOnly }
            if result.opensGrid { page.showsGridForJump = true }
            page.openedShelf = jump
        }
        a.toggleMyList = { title in
            Task {
                do { try await cinema.toggleMyList(for: title) } catch { session.ui.showOSD(error.localizedDescription) }
            }
        }
        a.markWatched = { title, watched in Task { _ = await cinema.markWatched(title, watched: watched) } }
        a.remove = { title in
            Task {
                guard await session.cinemaConfirmRemoval(named: title.title, isSource: false) else { return }
                page.removalFailure = nil
                do { try await cinema.removeFromCinema(title: title) } catch {
                    page.removalFailure = CinemaAddRules.failureText(adding: false, error: error)
                }
            }
        }
        a.stopScan = { cinema.cancelScan(sourceID: nil) }
        a.scanAll = { Task { await cinema.scanAllSources() } }
        a.addFolder = { CinemaSourcesFlow.addFolder(session: session, window: session.window) }
        a.manageSources = { session.presentCinemaSources() }
        a.toggleFullBrowse = { session.toggleCinemaFullBrowse() }
        a.dismissNotice = { notice in
            switch notice {
            case .error: cinema.dismissPageError(); page.removalFailure = nil
            case .scan(let report): cinema.dismissScanReport(sourceID: report.sourceID)
            case .notice: cinema.clearLastNotice()
            case .organizer, .offlineRemote: break
            }
        }
        a.noticeAction = { notice in
            switch notice {
            case .error: cinema.dismissPageError(); page.removalFailure = nil
            case .scan(let report): cinema.dismissScanReport(sourceID: report.sourceID)
            case .notice: cinema.clearLastNotice()
            case .organizer: session.organizerRecovery.continueFirst(session: session)
            case .offlineRemote: session.presentCinemaSources()
            }
        }
        a.rescan = { id in Task { await cinema.scanSource(id: id) } }
        a.heroPage = { page.heroIndex = $0 }
        a.focusChanged = { if let id = $0 { page.focusedTitleID = id } }
        a.scrolled = scrolled
        a.retry = {
            cinema.dismissPageError()
            _ = cinema.refresh()
        }
        return a
    }
}

// MARK: - The body

/// The page drawn from plain values. At rest it is the home page's first screen: the title the hero is at in words over its own picture,
/// the first shelf at the window's lower edge, and the other shelves below. A filter, a search word or an opened shelf make it a wall of
/// posters over a ground out of focus. The live page and the render fixtures both feed it.
struct CinemaPageBody: View {
    let data: CinemaPageData
    let layout: HomeLayout.Frame
    @Binding var draft: String
    @Binding var searchExpanded: Bool
    var skeletonShown = true
    var restore: CinemaFocusRestore?
    let artwork: CinemaArtwork
    var hoveredTitleID: String?
    var actions: CinemaPageActions
    var scrolled: (Bool) -> Void = { _ in }
    var coveredFocus: RoomFocus?
    /// A failed open (spec 1.2: the card is the first thing in the scroll area). Absent for a fixture.
    var openFailure: FlayerError?
    var session: FlayerSession?
    var headerMeasurement: CinemaMeasurement?

    @FocusState private var focus: CinemaFocusID?
    /// The tile that was asked for and has not been built yet: it takes the focus when it is.
    @StateObject private var pending = FlayerLocal<CinemaFocusID?>(nil)
    /// The tile that had the keyboard when it was scrolled away.
    @StateObject private var held = FlayerLocal<CinemaFocusID?>(nil)
    /// The place that had the keyboard last (a title may sit in several shelves).
    @StateObject private var last = FlayerLocal<CinemaFocusID?>(nil)
    @StateObject private var tiles = CinemaBuiltTiles()
    @StateObject private var geometry = HomeWallGeometry()
    @StateObject private var position = FlayerLocal(ScrollPosition())
    @StateObject private var soft = FlayerLocal(false)
    @Environment(\.roomFrame) private var windowFrame
    @Environment(\.roomCover) private var cover
    @Environment(\.flayerTextScale) private var textScale
    @Environment(\.flayerReduceMotion) private var reduceMotion
    @Environment(\.flayerSnapshot) private var snapshot

    /// Which arrangement is on screen: each has its own place to scroll to.
    private enum Arrangement: Hashable { case shelves, wall }

    private var roomFocus: RoomFocus {
        coveredFocus ?? (data.showsGrid || soft.value || snapshot?.homeScrolled == true ? .soft : .clear)
    }

    var body: some View {
        GeometryReader { proxy in
            let frame = windowFrame ?? RoomLayout.frame(windowSize: proxy.size, sidebarHidden: true)
            let controls = CinemaControls(data: data, draft: $draft, searchExpanded: $searchExpanded, actions: actions, session: session,
                                          measurement: headerMeasurement)
            let form = controls.form(pageWidth: proxy.size.width, frame: frame, compact: layout.compactTopRow, textScale: textScale)
            ScrollViewReader { scroll in
                RoomPage(page: data.showsGrid ? Arrangement.wall : .shelves, focus: roomFocus,
                         scroll: RoomPageScroll(position: Binding(get: { position.value }, set: { position.value = $0 }), moved: moved),
                         // The first letter turns the shelves into a wall: the field above them keeps the keyboard for the second.
                         takesFocus: { !NSApp.windows.contains { $0.isKeyWindow && FlayerInputOwnership.isEditing(in: $0) } }) { frame in
                    content(frame: frame, height: proxy.size.height)
                        .padding(.bottom, FlayerMetrics.homeBottomInset)
                }
                .coordinateSpace(.named(HomeWallGeometry.space))
                .background(alignment: .topLeading) { if held.value != nil { RoomKeyHold(focus: $focus, id: .hold, isFocused: focus == .hold) } }
                .onKeyPress(keys: [.upArrow, .downArrow, .leftArrow, .rightArrow]) { press in
                    arrow(press.key, scroll: scroll, viewport: proxy.size.height, columns: frame.wall.columns, gap: frame.pictureGap)
                }
                .onChange(of: restore) { _, request in if let request { focusTitle(request, scroll: scroll) } }
                .task(id: restore) { if let request = restore { focusTitle(request, scroll: scroll) } }
            }
            // Beside the window's own buttons, and like them it stays while the page scrolls and while shelves become a wall. Under the
            // drawer, a list screen or a dialog it goes with the page.
            .overlay(alignment: .top) {
                let isCovered = cover?.isCovered == true
                controls.strip(form, frame: frame, compact: layout.compactTopRow)
                    .opacity(isCovered ? 0 : 1)
                    .allowsHitTesting(!isCovered)
                    .accessibilityHidden(isCovered)
                    .animation(FlayerMotion.adaptive(FlayerMotion.pageOut, reduceMotion: reduceMotion), value: isCovered)
            }
        }
        .onChange(of: focus) { old, new in
            if new == .hold { return }
            held.value = nil
            if let new { pending.value = nil; last.value = new } else if let old, old != .hold { hold(old) }
            actions.focusChanged(new?.title)
        }
        .onChange(of: data.showsGrid) { _, wall in
            // A wall begins at its head; the shelves stand again where they were left. By then the new shelves have reported their own head.
            if wall { tiles.shelvesLeftAt = tiles.shelvesPlace }
            let place = wall ? 0 : tiles.shelvesLeftAt
            position.value = wall ? ScrollPosition(edge: .top) : ScrollPosition(y: place)
            moved(place)
        }
        .animation(FlayerMotion.optional(FlayerMotion.standard, reduceMotion: reduceMotion), value: data.notices)
        .animation(FlayerMotion.adaptive(FlayerMotion.standard, reduceMotion: reduceMotion), value: openFailure != nil)
    }

    private func moved(_ offset: CGFloat) {
        if !data.showsGrid { tiles.shelvesPlace = offset }
        scrolled(HomeLayout.isScrolled(contentOffsetY: offset))
        let out = HomeLayout.isSoft(offset: offset)
        if soft.value != out { soft.value = out }
    }

    // MARK: Content

    @ViewBuilder private func content(frame: RoomLayout.Frame, height: CGFloat) -> some View {
        let first = max(frame.heroBottom - RoomMetrics.pageTop, 0)
        VStack(alignment: .leading, spacing: 0) {
            if case .content = data.phase, !data.showsGrid, !data.hero.isEmpty {
                VStack(alignment: .leading, spacing: 0) {
                    head(frame)
                    Spacer(minLength: 0)
                    CinemaHero(titles: data.hero, index: data.heroIndex, historyOn: data.historyOn, isCovered: coveredFocus != nil,
                               artwork: artwork, actions: actions, focus: $focus)
                }
                .frame(minHeight: first, alignment: .bottomLeading)
                .padding(.bottom, RoomMetrics.heroShelfGap)
            } else {
                head(frame)
            }
            area(frame: frame, height: max(height - RoomMetrics.pageTop, FlayerMetrics.cinemaEmptyAreaMinHeight), first: first)
        }
        .frame(maxWidth: .infinity, alignment: .topLeading)
    }

    /// What stands above the film's title or the wall: a failed open, the notices.
    /// The notices are no wider than a dialog, and in a narrow window end before the film's poster: on it their words could not be read.
    private func head(_ frame: RoomLayout.Frame) -> some View {
        let width = min(RoomMetrics.dialogWidth, RoomGroundMaker.widthBesidePoster(frame) ?? RoomMetrics.dialogWidth)
        return VStack(alignment: .leading, spacing: FlayerSpace.lg) {
            if let failure = openFailure, let session {
                ErrorCard(error: failure, session: session).frame(maxWidth: width, alignment: .leading)
                    .transition(FlayerMotion.transition(.fade, reduceMotion: reduceMotion))
            }
            ForEach(data.notices) { notice in
                FlayerInlineNotice(text: CinemaPageRules.noticeText(notice), actions: noticeActions(notice), status: Self.noticeStatus(notice))
                    .frame(maxWidth: width, alignment: .leading)
                    .transition(FlayerMotion.transition(.fade, reduceMotion: reduceMotion))
            }
            if data.showsControls, data.showsGrid { wallHead }
        }
        .padding(.bottom, FlayerSpace.lg)
    }

    private var wallHead: some View {
        VStack(alignment: .leading, spacing: FlayerSpace.lg) {
            let title = data.shelfPageTitle ?? FL("影院")
            HStack(alignment: .firstTextBaseline, spacing: FlayerSpace.md) {
                Text(title).flayerFont(.roomPage).foregroundStyle(FlayerPalette.textPrimary).lineLimit(2)
                    .accessibilityAddTraits(.isHeader)
                    .cinemaMeasure("title", report: headerMeasurement)
                    .flayerLayoutProbe(data.shelfPageTitle == nil ? "cinema.header.title" : "cinema.header.shelfTitle")
                    .flayerLayoutProbe("cinema.header.shelfTitle." + title)
                Text(data.shelfPageTitle == nil ? data.summary.text : FL("\(data.gridTitles.count) 部影片"))
                    .flayerFont(.roomCaption).monospacedDigit().foregroundStyle(FlayerPalette.textSecondary)
                    .accessibilityAddTraits(.updatesFrequently)
                    .cinemaMeasure("summary", report: headerMeasurement)
            }
            CinemaFilterWords(data: data, actions: actions, measurement: headerMeasurement)
        }
    }

    // MARK: Notices

    static func noticeStatus(_ notice: CinemaNotice) -> FlayerInlineNotice.Status {
        switch notice {
        case .error, .scan: .error
        case .organizer, .offlineRemote: .warning
        case .notice: .success
        }
    }

    static func noticeSymbol(_ notice: CinemaNotice) -> String { noticeStatus(notice).symbol }

    /// The button of a notice: 知道了 for what only informs, 继续处理 for an organizer that was left half done (it cannot be ignored),
    /// 管理来源 for the drives that are not connected.
    static func noticeButton(_ notice: CinemaNotice) -> String {
        switch notice {
        case .error, .scan, .notice: FL("知道了")
        case .organizer: FL("继续处理")
        case .offlineRemote: FL("管理来源")
        }
    }

    private func noticeActions(_ notice: CinemaNotice) -> [FlayerNoticeAction] {
        let answer = FlayerNoticeAction(title: Self.noticeButton(notice)) { actions.noticeAction(notice) }
        guard case .scan(let report) = notice else { return [answer] }
        return [FlayerNoticeAction(title: FL("重新扫描")) { actions.rescan(report.sourceID) }, answer]
    }

    // MARK: Area

    @ViewBuilder private func area(frame: RoomLayout.Frame, height: CGFloat, first: CGFloat) -> some View {
        switch data.phase {
        case .loading:
            if skeletonShown { CinemaSkeleton(frame: frame, wall: data.showsGridMode, first: first) } else { Color.clear.frame(height: first) }
        case .failed(let message):
            empty("exclamationmark.triangle", FL("无法读取影院"), Self.failureDetail(message), FL("重试"), actions.retry, height: height)
        case .noSources:
            FlayerEmptyState(symbol: "popcorn", title: FL("还没有添加来源"),
                             message: FL("把本地文件夹、外接磁盘或已连接的网盘加进来，影院会把里面的影片整理成海报墙。扫描只读取文件，不会改动它们。"),
                             actionTitle: FL("添加文件夹…"), action: actions.addFolder, actionStyle: .prominent, scale: .adaptive,
                             secondActionTitle: FL("管理来源…"), secondAction: actions.manageSources, secondActionStyle: .secondary)
                .frame(maxWidth: .infinity).frame(height: height)
        case .scanningEmpty(let count):
            scanningEmptyState(count: count).frame(maxWidth: .infinity).frame(height: height)
        case .allOffline:
            empty("externaldrive.badge.xmark", FL("来源都没有连接"), FL("连接外接磁盘或网盘后，里面的影片会回到影院。"), FL("管理来源…"),
                  actions.manageSources, height: height)
        case .noTitles:
            FlayerEmptyState(symbol: "film", title: FL("来源里没有找到影片"), message: FL("影院只识别常见的视频文件。请确认来源里有影片，或者重新扫描。"),
                             actionTitle: FL("全部扫描"), action: actions.scanAll, scale: .adaptive,
                             secondActionTitle: FL("管理来源…"), secondAction: actions.manageSources)
                .frame(maxWidth: .infinity).frame(height: height)
        case .noMatch:
            FlayerEmptyState(symbol: "line.3.horizontal.decrease.circle", title: FL("没有符合条件的影片"), message: FL("换个关键词，或者重置筛选。"),
                             actionTitle: FL("重置筛选"), action: actions.resetFilters)
        case .content:
            if data.showsGrid {
                CinemaWallGrid(titles: data.gridTitles, layout: layout, surface: data.clickRule, openingTitleID: data.openingTitleID,
                               historyOn: data.historyOn, focused: pending.value ?? focus, artwork: artwork, actions: actions, focus: $focus,
                               forcedHoverTitleID: hoveredTitleID, tileAppeared: tileAppeared, tileGone: tileGone)
                    .onGeometryChange(for: CGRect.self, of: { $0.frame(in: .named(HomeWallGeometry.space)) }, action: { geometry.frame = $0 })
            } else {
                CinemaShelvesView(data: data, focused: pending.value ?? focus, artwork: artwork, actions: actions, focus: $focus,
                                  forcedHoverTitleID: hoveredTitleID, tileAppeared: tileAppeared, tileGone: tileGone)
            }
        }
    }

    static func failureDetail(_ message: String) -> String? {
        let detail = message.trimmingCharacters(in: .whitespacesAndNewlines)
        let generic = [FL("无法读取影院"), CinemaError.invalidRecord.localizedDescription]
        return detail.isEmpty || generic.contains(detail) ? nil : message
    }

    func scanningEmptyState(count: Int) -> FlayerEmptyState {
        FlayerEmptyState(symbol: "arrow.clockwise", title: FL("正在扫描 \(count) 个来源"), message: FL("找到的影片会陆续出现在这里。"),
                         actionTitle: FL("停止扫描"), action: actions.stopScan, scale: .adaptive, isBusy: true)
    }

    private func empty(_ symbol: String, _ title: String, _ message: String?, _ action: String, _ run: @escaping () -> Void, height: CGFloat) -> some View {
        FlayerEmptyState(symbol: symbol, title: title, message: message, actionTitle: action, action: run, scale: .adaptive)
            .frame(maxWidth: .infinity).frame(height: height)
    }

    /// What the mode control selects now (the menu ticks the same).
    var modeSelection: Binding<CinemaDisplayMode> { Binding(get: { data.selectedMode }, set: actions.selectMode) }

    // MARK: Keyboard focus

    /// A tile that was asked for has been built: it takes the focus.
    private func tileAppeared(_ id: CinemaFocusID) {
        tiles.count[id, default: 0] += 1
        guard pending.value == id else { return }
        focus = id
        pending.value = nil
    }

    private func tileGone(_ id: CinemaFocusID) {
        let left = (tiles.count[id] ?? 0) - 1
        tiles.count[id] = left > 0 ? left : nil
    }

    /// The focus goes to a tile at once, or as soon as scrolling has built it. A focus asked for a tile that is not there would be lost, and
    /// with it the place the next arrow key goes on from.
    private func ask(_ id: CinemaFocusID) {
        guard id.isHero || tiles.count[id] != nil else { pending.value = id; return }
        pending.value = nil
        focus = id
    }

    /// A tile lost the keyboard. When it was scrolled away and taken apart the page keeps the keyboard for it; otherwise the person went
    /// somewhere else.
    private func hold(_ id: CinemaFocusID) {
        Task {
            try? await Task.sleep(for: RoomKeyHold<CinemaFocusID>.delay)
            guard focus == nil, pending.value == nil, !id.isHero, tiles.count[id] == nil, allFocusIDs.contains(id) else { return }
            held.value = id
            actions.focusChanged(id.title)
        }
    }

    private var allFocusIDs: [CinemaFocusID] {
        if data.phase == .content, data.showsGrid { return data.gridTitles.map { .tile($0.id) } }
        guard data.phase == .content else { return [] }
        return data.shelves.flatMap { shelf in shelf.titles.map { CinemaFocusID.tile($0.id, shelf: shelf.id) } }
    }

    /// The rows of the shelves for the arrow keys: the hero's poster (when there is a hero), then each shelf.
    private var shelfRows: [[CinemaFocusID]] {
        var rows: [[CinemaFocusID]] = []
        if let hero = data.hero[safe: data.heroIndex] { rows.append([.hero(hero.id)]) }
        rows += data.shelves.map { shelf in shelf.titles.map { .tile($0.id, shelf: shelf.id) } }
        return rows
    }

    private func focusTitle(_ request: CinemaFocusRestore, scroll: FlayerScrollProxy) {
        let titleID = request.titleID
        if request.keepsPlace, let place = last.value, place.title == titleID, allFocusIDs.contains(place) || shelfRows.first?.first == place { return ask(place) }
        let target: CinemaFocusID?
        if data.showsGrid { target = data.gridTitles.contains { $0.id == titleID } ? .tile(titleID) : nil }
        else if let shelf = data.shelves.first(where: { $0.titles.contains { $0.id == titleID } }) { target = .tile(titleID, shelf: shelf.id) }
        else if data.hero[safe: data.heroIndex]?.id == titleID { target = .hero(titleID) }
        else { target = nil }
        guard let target else { return }
        if request.keepsPlace { ask(target) } else { set(target, scroll: scroll) }
    }

    private func set(_ id: CinemaFocusID, scroll: FlayerScrollProxy, anchor: UnitPoint? = nil) {
        ask(id)
        // By the identity of the `ForEach`: an id put on the row itself is not found while the row is not built.
        if data.showsGrid {
            scroll.scrollTo(id.title, anchor: anchor ?? .center)
        } else if let shelf = id.shelf {
            withAnimation(FlayerMotion.optional(FlayerMotion.quick, reduceMotion: reduceMotion)) { scroll.scrollTo(shelf, anchor: anchor ?? .center) }
        } else if id.isHero {
            // The first screen as it was, not the hero at the window's upper edge: its title would be under the top row there.
            withAnimation(FlayerMotion.optional(FlayerMotion.quick, reduceMotion: reduceMotion)) { position.value.scrollTo(edge: .top) }
        }
    }

    private func arrow(_ key: KeyEquivalent, scroll: FlayerScrollProxy, viewport: CGFloat, columns: Int, gap: CGFloat) -> KeyPress.Result {
        let direction: CinemaPageRules.Arrow = key == .upArrow ? .up : key == .downArrow ? .down : key == .leftArrow ? .left : .right
        guard data.phase == .content else { return .ignored }
        if let waiting = pending.value, !(waiting.isHero || allFocusIDs.contains(waiting)) { pending.value = nil }
        if let waiting = held.value, !allFocusIDs.contains(waiting) { held.value = nil }
        guard let current = pending.value ?? held.value ?? (focus == .hold ? nil : focus) else {
            // A text field that is being edited keeps its arrow keys.
            if let window = NSApp.keyWindow, FlayerInputOwnership.isEditing(in: window) { return .ignored }
            guard let first = CinemaPageRules.initialFocus(remembered: restore?.titleID, ids: allFocusIDs) else { return .ignored }
            set(first, scroll: scroll)
            return .handled
        }
        if data.showsGrid {
            let hl: HomeLayout.Direction = direction == .up ? .up : direction == .down ? .down : direction == .left ? .left : .right
            let ids = data.gridTitles.map(\.id)
            guard let step = HomeLayout.keyStep(keys: ids, from: current.title, columns: columns, direction: hl, gridTop: geometry.frame.minY,
                                                gridHeight: geometry.frame.height, viewportHeight: viewport, gap: gap) else { return .handled }
            ask(.tile(step.key))
            if let anchor = step.anchor { scroll.scrollTo(step.key, anchor: anchor) }
            return .handled
        }
        if current.isHero, direction == .left || direction == .right, data.hero.count > 1 {
            actions.heroPage(CinemaHero.page(from: data.heroIndex, delta: direction == .left ? -1 : 1, count: data.hero.count))
            return .handled
        }
        guard let next = CinemaPageRules.shelfMove(from: current, arrow: direction, rows: shelfRows) else { return .handled }
        set(next, scroll: scroll)
        return .handled
    }
}

/// Which tiles are on screen or near it; the rows and the wall build only those. Read when a key is pressed, so it never redraws the page.
private final class CinemaBuiltTiles: ObservableObject {
    /// A title can stand in one place twice for a moment while the page changes.
    var count: [CinemaFocusID: Int] = [:]
    /// How far the shelves are scrolled, and how far they were when a wall took their place.
    var shelvesPlace: CGFloat = 0
    var shelvesLeftAt: CGFloat = 0
}

private extension Array {
    subscript(safe index: Int) -> Element? { indices.contains(index) ? self[index] : nil }
}
