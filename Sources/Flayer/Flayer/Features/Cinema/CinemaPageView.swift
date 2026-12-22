import AppKit
import SwiftUI

/// The private cinema as the home column hosts it: the page under the column's top row, and the detail layer over it while a title is
/// open. `HomeView` embeds it where it embeds the 影视 section.
struct CinemaPageView: View {
    let session: FlayerSession
    let layout: HomeLayout.Frame
    let page: HomePage
    let selectPage: (HomePage) -> Void

    @StateObject private var scrolled = FlayerLocal(false)
    @Environment(\.flayerReduceMotion) private var reduceMotion
    @Environment(\.flayerSnapshot) private var snapshot

    private var isFixture: Bool { session.snapshotCinema != nil }
    private var isDetailFixture: Bool { session.snapshotCinemaDetail != nil }

    var body: some View {
        // A fixture stands in for the service: it is never created for a snapshot.
        let showingDetail = isDetailFixture || (!isFixture && session.isCinemaDetailOpen)
        ZStack(alignment: .top) {
            if !isDetailFixture {
                ZStack(alignment: .top) {
                    CinemaPageLive(session: session, layout: layout, scrolled: { if scrolled.value != $0 { scrolled.value = $0 } })
                    HomeTopRow(compact: layout.compactTopRow, scrolled: scrolled.value || snapshot?.homeScrolled == true, page: page, selectPage: selectPage,
                               openSearch: { session.ui.overlay = .mediaSearch }, openPalette: { session.ui.overlay = .palette }, openAction: { $0.run(session: session) })
                        .animation(FlayerMotion.optional(FlayerMotion.quick, reduceMotion: reduceMotion), value: scrolled.value)
                }
                .opacity(showingDetail ? 0 : 1)
                .allowsHitTesting(!showingDetail)
                .disabled(showingDetail)
                .accessibilityHidden(showingDetail)
            }

            if showingDetail {
                CinemaDetailLive(session: session, layout: layout, page: page, selectPage: selectPage)
                    .transition(FlayerMotion.transition(.move(.trailing), reduceMotion: reduceMotion))
            }
        }
        .animation(FlayerMotion.adaptive(FlayerMotion.standard, reduceMotion: reduceMotion), value: showingDetail)
    }
}

/// A request to put the keyboard focus on a title again (the detail layer that it opened has closed, or playback ended).
struct CinemaFocusRestore: Equatable {
    var titleID: String
    var serial: Int
}

// MARK: - The live page

/// The page for the service: reads `session.cinema`, keeps the search draft, and wires every action. A fixture of a render surface
/// takes the service's place.
struct CinemaPageLive: View {
    let session: FlayerSession
    let layout: HomeLayout.Frame
    let scrolled: (Bool) -> Void

    @StateObject private var draft = FlayerLocal("")
    @StateObject private var skeletonShown = FlayerLocal(false)
    @StateObject private var restore = FlayerLocal<CinemaFocusRestore?>(nil)
    @Environment(\.flayerSnapshot) private var snapshot

    var body: some View {
        if let fixture = session.snapshotCinema {
            CinemaPageBody(data: fixture.data, layout: layout, draft: .constant(fixture.searchText), searchExpanded: .constant(!fixture.searchText.isEmpty),
                           skeletonShown: true, restore: nil, artwork: CinemaPageLive.artwork(of: fixture), hoveredTitleID: fixture.hoveredTitleID,
                           actions: CinemaPageActions())
        } else {
            live
        }
    }

    /// The pictures of a fixture, as the body asks for them.
    static func artwork(of fixture: CinemaPageFixture) -> CinemaArtwork {
        CinemaArtwork(start: { title in
            let image = fixture.images[title.id]
            return HomeArt.Start(art: HomeArt(image: image, backdrop: image), showsPlaceholder: image == nil, transitions: false)
        }, updates: { _, _ in AsyncStream { $0.finish() } })
    }

    // MARK: Live

    @ViewBuilder private var live: some View {
        if session.cinemaOn {
            liveBody(session.cinema)
        } else {
            Color.clear
        }
    }

    private func input(_ cinema: CinemaService, page: CinemaPageState) -> CinemaPageInput {
        CinemaPageInput(
            hasLoadedOnce: page.hasLoadedOnce, lastError: cinema.lastError ?? page.removalFailure, lastNotice: cinema.lastNotice, sources: cinema.sources,
            allTitles: cinema.snapshot.allTitles, filteredTitles: cinema.filteredTitles, hero: cinema.heroCandidates, shelves: cinema.shelves,
            scanningCount: cinema.scanningSourceIDs.count,
            state: CinemaFilterState(filter: cinema.filter, sourceFilterID: cinema.sourceFilterID, myListOnly: cinema.myListOnly,
                                     unwatchedOnly: cinema.unwatchedOnly, shelfScope: cinema.shelfScope),
            displayMode: cinema.displayMode, fullBrowse: page.fullBrowse != nil, isNarrow: layout.innerWidth < FlayerMetrics.cinemaNarrowBreakpoint,
            openingTitleID: page.openingTitleID, heroIndex: page.heroIndex, historyOn: session.historyOn, creatorOn: session.creatorOn,
            organizerOn: session.organizerOn, organizerText: session.organizerOn ? session.organizerRecovery.noticeText : nil,
            jumpedToGrid: page.showsGridForJump)
    }

    private func liveBody(_ cinema: CinemaService) -> some View {
        let page = session.cinemaPage
        let data = CinemaPageData.make(input(cinema, page: page))
        let searchBinding = Binding(get: { draft.value }, set: { draft.value = $0 })
        return CinemaPageBody(data: data, layout: layout, draft: searchBinding,
                              searchExpanded: Binding(get: { page.searchExpanded }, set: { page.searchExpanded = $0 }),
                              skeletonShown: skeletonShown.value, restore: restore.value,
                              artwork: CinemaArtwork(start: { cinema.artwork.start(for: $0) },
                                                     updates: { cinema.artwork.updates(for: $0, includeBackdrop: $1) }),
                              hoveredTitleID: nil, actions: actions(cinema, page: page), scrolled: scrolled,
                              openFailure: session.openFailure, session: session)
            .task {
                cinema.start()
                markLoaded(cinema, page: page)
                if let id = page.focusedTitleID { restore.value = CinemaFocusRestore(titleID: id, serial: 1) }
            }
            .onChange(of: session.creatorOn, initial: true) { _, on in
                if !on, cinema.shelfScope == .creatorPicks { cinema.setShelfScope(nil) }
            }
            .onChange(of: cinema.isLoading) { markLoaded(cinema, page: page) }
            .onChange(of: cinema.lastError) { markLoaded(cinema, page: page) }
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
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) { restore.value = CinemaFocusRestore(titleID: id, serial: (restore.value?.serial ?? 0) + 1) }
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
        guard !page.hasLoadedOnce, CinemaPageRules.isLoaded(hasLoadedOnce: false, isLoading: cinema.isLoading, lastError: cinema.lastError) else { return }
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

    private func actions(_ cinema: CinemaService, page: CinemaPageState) -> CinemaPageActions {
        var a = CinemaPageActions()
        a.play = { title, fromStart in Task { await session.cinemaPlay(title, fromStart: fromStart) } }
        a.openDetail = { title, arm in
            page.focusedTitleID = title.id
            page.armedTitleID = arm ? title.id : nil
            cinema.openDetail(for: title)
        }
        a.setMode = { session.setCinemaDisplayMode($0) }
        a.setQuery = { draft.value = $0; cinema.filter.query = $0 }
        a.setCategory = { cinema.filter.category = $0 }
        a.setGenre = { cinema.filter.genre = $0 }
        a.setSource = { cinema.sourceFilterID = $0 }
        a.setMyListOnly = { cinema.myListOnly = $0 }
        a.setUnwatchedOnly = { cinema.unwatchedOnly = $0 }
        a.setSort = { cinema.filter.sortOrder = $0 }
        a.resetFilters = {
            cinema.resetFilters()
            draft.value = ""
            page.showsGridForJump = false
        }
        a.jump = { jump in
            if jump == .scope(.creatorPicks), !session.creatorOn { return }
            let current = CinemaFilterState(filter: cinema.filter, sourceFilterID: cinema.sourceFilterID, myListOnly: cinema.myListOnly,
                                            unwatchedOnly: cinema.unwatchedOnly, shelfScope: cinema.shelfScope)
            let result = CinemaPageRules.apply(jump, to: current)
            let next = result.state
            cinema.setShelfScope(next.shelfScope)
            if next.filter != cinema.filter { cinema.filter = next.filter }
            if next.sourceFilterID != cinema.sourceFilterID { cinema.sourceFilterID = next.sourceFilterID }
            if next.myListOnly != cinema.myListOnly { cinema.myListOnly = next.myListOnly }
            if next.unwatchedOnly != cinema.unwatchedOnly { cinema.unwatchedOnly = next.unwatchedOnly }
            if result.opensGrid { page.showsGridForJump = true }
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
            case .error: cinema.clearLastError(); page.removalFailure = nil
            case .notice: cinema.clearLastNotice()
            case .organizer, .offlineRemote: break
            }
        }
        a.noticeAction = { notice in
            switch notice {
            case .error: cinema.clearLastError(); page.removalFailure = nil
            case .notice: cinema.clearLastNotice()
            case .organizer: session.organizerRecovery.continueFirst(session: session)
            case .offlineRemote: session.presentCinemaSources()
            }
        }
        a.heroPage = { page.heroIndex = $0 }
        a.focusChanged = { if let id = $0 { page.focusedTitleID = id } }
        a.scrolled = scrolled
        a.retry = {
            cinema.clearLastError()
            _ = cinema.refresh()
        }
        return a
    }
}

/// The width budget is for the controls row only. Reserve the text at its natural width; do not give SwiftUI
/// a chance to "solve" overflow by truncating a button or wrapping the scan count.
struct CinemaHeaderFit: Equatable {
    var compactScan = false
    var compactSources = false
    var searchWidth: CGFloat = FlayerMetrics.cinemaSearchFieldWidth
    var isNarrow = false

    static let minimumSearch: CGFloat = 160
    static let narrow = CinemaHeaderFit(compactScan: true, compactSources: true, searchWidth: 0, isNarrow: true)

    /// Fixed includes the other buttons, all spaces and the spacer's minimum. Zero scan width means no scan.
    static func choose(available: CGFloat, fixed: CGFloat, scan: CGFloat, scanIcon: CGFloat,
                       sources: CGFloat, sourcesIcon: CGFloat) -> Self {
        var form = Self()
        var room = available - fixed - scan - sources
        if room < form.searchWidth, scan > 0 {
            form.compactScan = true
            room += scan - scanIcon
        }
        if room < form.searchWidth {
            form.compactSources = true
            room += sources - sourcesIcon
        }
        guard room >= minimumSearch else { return .narrow }
        form.searchWidth = min(form.searchWidth, floor(room))
        return form
    }
}

/// Optional local layout probe. In the application neither a geometry reader nor a callback is installed.
typealias CinemaMeasurement = @MainActor (String, CGRect) -> Void

extension View {
    @MainActor @ViewBuilder func cinemaMeasure(_ key: String, report: CinemaMeasurement?) -> some View {
        if let report {
            background {
                GeometryReader { proxy in
                    let _ = report(key, proxy.frame(in: .global))
                    Color.clear.accessibilityHidden(true).allowsHitTesting(false)
                }
            }
        } else { self }
    }
}

// MARK: - The body

/// The page drawn from plain values: header, notices and the area (skeleton, an empty state, the shelves or the wall). The live page
/// and the render fixtures both feed it.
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
    /// A failed open (spec 1.2: the card is the first thing in the scroll area). Absent for a fixture.
    var openFailure: FlayerError?
    var session: FlayerSession?
    var headerMeasurement: CinemaMeasurement?
    @Environment(\.flayerTextScale) private var textScale

    @FocusState private var focus: CinemaFocusID?
    @StateObject private var pending = FlayerLocal<CinemaFocusID?>(nil)
    @StateObject private var geometry = HomeWallGeometry()
    @Environment(\.flayerReduceMotion) private var reduceMotion

    private var narrow: Bool { data.isNarrow }

    var body: some View {
        GeometryReader { proxy in
            ScrollViewReader { scroll in
                FlayerScrollView {
                    VStack(alignment: .leading, spacing: 0) {
                        if let failure = openFailure, let session {
                            ErrorCard(error: failure, session: session)
                                .padding(.bottom, FlayerSpace.md)
                                .transition(FlayerMotion.transition(.fade, reduceMotion: reduceMotion))
                        }
                        header(available: max(0, proxy.size.width - 2 * (narrow ? FlayerSpace.lg : FlayerMetrics.homeMargin)))
                        notices
                        area(height: max(proxy.size.height - FlayerMetrics.homeTopRowHeight - 180, FlayerMetrics.cinemaEmptyAreaMinHeight))
                    }
                    .padding(.horizontal, narrow ? FlayerSpace.lg : FlayerMetrics.homeMargin)
                    .padding(.top, FlayerMetrics.homeTopRowHeight + FlayerSpace.xs)
                    .padding(.bottom, FlayerMetrics.homeBottomInset)
                    .frame(maxWidth: .infinity, minHeight: proxy.size.height, alignment: .topLeading)
                }
                .coordinateSpace(.named(HomeWallGeometry.space))
                .onScrollGeometryChange(for: Bool.self, of: { geometry in
                    HomeLayout.isScrolled(contentOffsetY: geometry.contentOffset.y, topInset: geometry.contentInsets.top)
                }, action: { _, isScrolled in scrolled(isScrolled) })
                .onKeyPress(keys: [.upArrow, .downArrow, .leftArrow, .rightArrow]) { press in
                    arrow(press.key, scroll: scroll, viewport: proxy.size.height)
                }
                .onChange(of: restore) { _, request in if let request { focusTitle(request.titleID, scroll: scroll) } }
                .task(id: restore) { if let request = restore { focusTitle(request.titleID, scroll: scroll) } }
            }
        }
        .onChange(of: focus) { _, new in actions.focusChanged(new?.title) }
        .animation(FlayerMotion.optional(FlayerMotion.standard, reduceMotion: reduceMotion), value: data.showsGrid)
        .animation(FlayerMotion.optional(FlayerMotion.standard, reduceMotion: reduceMotion), value: data.notices)
        .animation(FlayerMotion.adaptive(FlayerMotion.standard, reduceMotion: reduceMotion), value: openFailure != nil)
    }

    // MARK: Header

    private var showsDisabledControls: Bool { data.phase == .loading }
    private var showsSummary: Bool {
        switch data.phase {
        case .content, .noMatch, .scanningEmpty, .allOffline, .noTitles, .noSources: true
        case .loading, .failed: false
        }
    }
    private var showsSourcesButton: Bool {
        if case .failed = data.phase { return false }
        return true
    }

    private var scanTitle: String { FL("正在扫描 \(data.scanningCount) 个来源") }
    private var sourcesTitle: String { FL("来源", context: "cinema") }
    private var sortTitle: String { FL("排序", context: "cinema") }

    private var segmentWidth: CGFloat {
        FlayerFit.segmentedNaturalWidth(titles: [FL("货架"), FL("海报墙")], scale: textScale, compact: true)
    }

    private func headerFit(available: CGFloat) -> CinemaHeaderFit {
        guard !narrow else { return .narrow }
        guard data.showsControls || showsDisabledControls else { return CinemaHeaderFit() }
        let caption = FlayerFit.nsFont(.cardCaption, scale: textScale)
        let button = FlayerFit.nsFont(.cardCaption, scale: textScale, emphasized: true)
        func chip(_ title: String, symbol: Bool = true) -> CGFloat {
            let glyph = symbol ? FlayerMetrics.rowGlyph + FlayerMetrics.capsuleGap : 0
            return ceil(FlayerFit.textWidth(title, font: button)) + 2 * FlayerMetrics.chipPadding + glyph
        }

        // Search, two menu labels, and the flexible space are always present in this form.
        let hasSegment = data.showsSegment || showsDisabledControls
        let gaps = 4 + (hasSegment ? 1 : 0) + (data.showsControls ? 1 : 0) + (data.showsScanIndicator ? 1 : 0)
        let menus = chip(data.filterMenu.buttonTitle) + chip(sortTitle)
        let fixed = menus + FlayerSpace.md + CGFloat(gaps) * FlayerSpace.sm
            + (hasSegment ? segmentWidth : 0) + (data.showsControls ? FlayerMetrics.iconButton : 0)
        let scan = FlayerSpace.lg + ceil(FlayerFit.textWidth(scanTitle, font: caption))
            + 2 * FlayerSpace.sm + chip(FL("停止扫描"), symbol: false)
        return .choose(available: available, fixed: fixed, scan: data.showsScanIndicator ? scan : 0,
                       scanIcon: FlayerSpace.lg + FlayerSpace.xs + FlayerMetrics.rowButton,
                       sources: chip(sourcesTitle), sourcesIcon: FlayerMetrics.rowButton)
    }

    @ViewBuilder private func header(available: CGFloat) -> some View {
        let fit = headerFit(available: available)
        VStack(alignment: .leading, spacing: FlayerSpace.md) {
            if fit.isNarrow { narrowHeader } else { wideHeader(fit) }
            if fit.isNarrow, data.showsControls, searchExpanded || !draft.isEmpty {
                searchField(autofocus: draft.isEmpty).frame(maxWidth: .infinity)
            }
        }
        .cinemaMeasure("header", report: headerMeasurement)
        .padding(.bottom, FlayerMetrics.homeBlockGap)
    }

    private var title: some View {
        Text(FL("影院")).flayerFont(.sectionTitle).foregroundStyle(FlayerPalette.textPrimary).lineLimit(1)
            .accessibilityAddTraits(.isHeader)
    }

    private var summary: some View {
        ZStack(alignment: .leading) {
            // Match the reset chip at every text scale without installing a hidden action.
            Text(FL("重置筛选")).flayerFont(.cardCaption, emphasized: true).fixedSize()
                .padding(.vertical, FlayerMetrics.chipVerticalPadding)
                .frame(width: 0).hidden().accessibilityHidden(true)
            HStack(spacing: FlayerSpace.sm) {
                if showsSummary {
                    Text(data.summary.text).flayerFont(.cardCaption).foregroundStyle(FlayerPalette.textSecondary).lineLimit(1)
                    if data.showsScanIndicator, let session, session.hasCinemaLoaded {
                        CinemaScanProgressText(cinema: session.cinema)
                    }
                    if case .filtered = data.summary {
                        FlayerPillButton(title: FL("重置筛选"), style: .ghost, size: .compact) { actions.resetFilters() }
                            .fixedSize().cinemaMeasure("reset", report: headerMeasurement)
                    }
                } else if data.phase == .loading {
                    RoundedRectangle(cornerRadius: FlayerRadius.xxs, style: .continuous).fill(FlayerPalette.quietFill)
                        .frame(width: 140, height: FlayerSpace.md).accessibilityHidden(true)
                }
            }
        }
        .frame(minHeight: FlayerMetrics.chipHeight, alignment: .leading)
        .cinemaMeasure("summary", report: headerMeasurement)
        .accessibilityElement(children: .contain)
        .accessibilityAddTraits(.updatesFrequently)
    }

    private func wideHeader(_ fit: CinemaHeaderFit) -> some View {
        VStack(alignment: .leading, spacing: FlayerSpace.md) {
            VStack(alignment: .leading, spacing: FlayerSpace.xxs) {
                title
                summary
            }
            HStack(spacing: FlayerSpace.sm) {
                // While the first load runs the controls wait; the sources form stays open to the user (spec 1.3, row 2).
                Group {
                    if data.showsControls || showsDisabledControls {
                        searchField(autofocus: false).frame(width: fit.searchWidth)
                            .cinemaMeasure("field", report: headerMeasurement)
                        if data.showsSegment || showsDisabledControls { modeSegment.fixedSize() }
                        filterMenu(narrowForm: false)
                        sortMenu
                    }
                }
                .disabled(showsDisabledControls)
                Spacer(minLength: FlayerSpace.md)
                Group {
                    scanIndicator(compact: fit.compactScan)
                    if data.showsControls { fullBrowseButton }
                }
                .disabled(showsDisabledControls)
                if showsSourcesButton {
                    if fit.compactSources { sourcesIcon } else { sourcesPill }
                }
            }
            .cinemaMeasure("controls", report: headerMeasurement)
        }
    }

    private var narrowHeader: some View {
        VStack(alignment: .leading, spacing: FlayerSpace.sm) {
            HStack(alignment: .center, spacing: FlayerSpace.md) {
                title
                Spacer(minLength: 0)
                if showsSourcesButton { sourcesIcon }
            }
            summary
            HStack(spacing: FlayerSpace.sm) {
                if data.showsControls || showsDisabledControls {
                    FlayerIconButton(symbol: "magnifyingglass", label: FL("搜索影院"), size: FlayerMetrics.rowButton, isOn: searchExpanded) {
                        searchExpanded.toggle()
                    }
                    .cinemaMeasure("searchIcon", report: headerMeasurement)
                    if data.showsSegment || showsDisabledControls { modeSegment.frame(maxWidth: segmentWidth) }
                    filterMenu(narrowForm: true)
                }
                Spacer(minLength: FlayerSpace.sm)
                scanIndicator(compact: true)
                if data.showsControls { fullBrowseButton }
            }
            .disabled(showsDisabledControls)
            .cinemaMeasure("controls", report: headerMeasurement)
        }
    }

    private func searchField(autofocus: Bool) -> some View {
        FlayerField(placeholder: FL("搜索影院"), text: $draft, style: .search, symbol: "magnifyingglass", autofocus: autofocus,
                    minHeight: FlayerMetrics.compactFieldHeight)
            .onKeyPress(.escape) {
                guard !FlayerInputOwnership.composingForCurrentEvent else { return .ignored }
                if !draft.isEmpty { draft = ""; return .handled }
                NSApp.keyWindow?.makeFirstResponder(nil)
                searchExpanded = false
                return .handled
            }
    }

    private var modeSegment: some View {
        FlayerFittingSegmented(label: FL("显示方式"), selection: Binding(get: { data.displayMode }, set: { actions.setMode($0) }),
                               items: [FlayerSegmentItem(value: CinemaDisplayMode.shelves, title: FL("货架")),
                                       FlayerSegmentItem(value: CinemaDisplayMode.posterWall, title: FL("海报墙"))],
                               compact: true, menuForm: .compact)
            .cinemaMeasure("segment", report: headerMeasurement)
    }

    private func scanIndicator(compact: Bool) -> some View {
        Group {
            if data.showsScanIndicator {
                HStack(spacing: compact ? FlayerSpace.xs : FlayerSpace.sm) {
                    CinemaScanSpinner(cinema: session?.hasCinemaLoaded == true ? session?.cinema : nil, fallbackLabel: scanTitle)
                    if compact {
                        FlayerIconButton(symbol: "stop.circle", label: FL("停止扫描"), size: FlayerMetrics.rowButton) { actions.stopScan() }
                    } else {
                        Text(scanTitle).flayerFont(.cardCaption).foregroundStyle(FlayerPalette.textSecondary)
                            .lineLimit(1).fixedSize().accessibilityHidden(true)
                            .cinemaMeasure("scanText", report: headerMeasurement)
                        FlayerPillButton(title: FL("停止扫描"), style: .ghost, size: .compact) { actions.stopScan() }
                            .fixedSize().cinemaMeasure("stop", report: headerMeasurement)
                    }
                }
                .fixedSize()
                .cinemaMeasure("scan", report: headerMeasurement)
            }
        }
        .transition(FlayerMotion.transition(.fade, reduceMotion: reduceMotion))
    }

    @ViewBuilder private var fullBrowseButton: some View {
        FlayerIconButton(symbol: data.isFullBrowse ? "arrow.down.right.and.arrow.up.left" : "arrow.up.left.and.arrow.down.right",
                         label: data.isFullBrowse ? FL("退出全屏浏览") : FL("全屏浏览"), size: FlayerMetrics.iconButton) { actions.toggleFullBrowse() }
            .cinemaMeasure("browse", report: headerMeasurement)
    }

    private var sourcesIcon: some View {
        FlayerIconButton(symbol: "folder", label: FL("管理来源"), size: FlayerMetrics.rowButton) { actions.manageSources() }
            .cinemaMeasure("folder", report: headerMeasurement)
    }

    private var sourcesPill: some View {
        FlayerPillButton(title: sourcesTitle, symbol: "folder", style: .secondary, size: .compact) { actions.manageSources() }
            .fixedSize()
            .help(FL("管理来源"))
            .accessibilityHint(FL("管理来源"))
            .cinemaMeasure("sources", report: headerMeasurement)
    }

    // MARK: Menus

    private func filterMenu(narrowForm: Bool) -> some View {
        let menu = data.filterMenu
        return CinemaMenuPill(title: menu.buttonTitle, symbol: "line.3.horizontal.decrease.circle", label: FL("筛选"), value: menu.spokenValue) {
            if !menu.categories.isEmpty {
                Menu(FL("分类")) {
                    Picker(FL("分类"), selection: Binding(get: { data.state.filter.category }, set: { actions.setCategory($0) })) {
                        Text(FL("全部")).tag(CinemaMediaCategory?.none)
                        ForEach(menu.categories, id: \.self) { Text($0.displayName).tag(CinemaMediaCategory?.some($0)) }
                    }
                    .pickerStyle(.inline).labelsHidden()
                }
            }
            if !menu.genres.isEmpty {
                Menu(FL("类型")) {
                    Picker(FL("类型"), selection: Binding(get: { data.state.filter.genre }, set: { actions.setGenre($0) })) {
                        Text(FL("全部")).tag(CinemaGenre?.none)
                        ForEach(menu.genres, id: \.self) { Text(CinemaCategorizer.genreName($0)).tag(CinemaGenre?.some($0)) }
                    }
                    .pickerStyle(.inline).labelsHidden()
                }
            }
            if menu.showsSources {
                Menu(FL("来源", context: "cinema")) {
                    Picker(FL("来源", context: "cinema"), selection: Binding(get: { data.state.sourceFilterID }, set: { actions.setSource($0) })) {
                        Text(FL("全部")).tag(String?.none)
                        ForEach(data.sources) { Text($0.name).tag(String?.some($0.id)) }
                    }
                    .pickerStyle(.inline).labelsHidden()
                }
            }
            Divider()
            Toggle(FL("只看我的片单"), isOn: Binding(get: { data.state.myListOnly }, set: { actions.setMyListOnly($0) }))
            Toggle(FL("只看未看过的"), isOn: Binding(get: { data.state.unwatchedOnly }, set: { actions.setUnwatchedOnly($0) }))
            Divider()
            if narrowForm || menu.includesSort {
                Menu(FL("排序", context: "cinema")) { sortPicker }
            }
            Button(FL("重置筛选")) { actions.resetFilters() }.disabled(!menu.canReset)
        }
        .cinemaMeasure("filter", report: headerMeasurement)
    }

    private var sortMenu: some View {
        CinemaMenuPill(title: sortTitle, symbol: "arrow.up.arrow.down", label: sortTitle, value: CinemaPageRules.sortTitle(data.state.filter.sortOrder)) {
            sortPicker
        }
        .cinemaMeasure("sort", report: headerMeasurement)
    }

    private var sortPicker: some View {
        Picker(FL("排序", context: "cinema"), selection: Binding(get: { data.state.filter.sortOrder }, set: { actions.setSort($0) })) {
            ForEach(CinemaSortOrder.allCases, id: \.self) { Text(CinemaPageRules.sortTitle($0)).tag($0) }
        }
        .pickerStyle(.inline).labelsHidden()
    }

    // MARK: Notices

    @ViewBuilder private var notices: some View {
        if !data.notices.isEmpty {
            VStack(spacing: FlayerSpace.sm) {
                ForEach(data.notices) { notice in
                    FlayerInlineNotice(text: CinemaPageRules.noticeText(notice), actions: noticeActions(notice),
                                       status: Self.noticeStatus(notice))
                        .transition(FlayerMotion.transition(.fade, reduceMotion: reduceMotion))
                }
            }
            .padding(.bottom, FlayerMetrics.homeBlockGap)
        }
    }

    static func noticeStatus(_ notice: CinemaNotice) -> FlayerInlineNotice.Status {
        switch notice {
        case .error: .error
        case .organizer, .offlineRemote: .warning
        case .notice: .success
        }
    }

    static func noticeSymbol(_ notice: CinemaNotice) -> String { noticeStatus(notice).symbol }

    /// The button of a notice: 知道了 for what only informs, 继续处理 for an organizer that was left half done (it cannot be ignored),
    /// 管理来源 for the drives that are not connected.
    static func noticeButton(_ notice: CinemaNotice) -> String {
        switch notice {
        case .error, .notice: FL("知道了")
        case .organizer: FL("继续处理")
        case .offlineRemote: FL("管理来源")
        }
    }

    private func noticeActions(_ notice: CinemaNotice) -> [FlayerNoticeAction] {
        [FlayerNoticeAction(title: Self.noticeButton(notice)) { actions.noticeAction(notice) }]
    }

    // MARK: Area

    @ViewBuilder private func area(height: CGFloat) -> some View {
        switch data.phase {
        case .loading:
            if skeletonShown { CinemaSkeleton(layout: layout, wall: data.showsGridMode) } else { Color.clear.frame(height: FlayerMetrics.homeHeroHeight) }
        case .failed(let message):
            empty("exclamationmark.triangle", FL("无法读取影院"), message, FL("重试"), actions.retry, height: height)
        case .noSources:
            FlayerEmptyState(symbol: "popcorn", title: FL("还没有添加来源"),
                             message: FL("把本地文件夹、外接磁盘或已连接的网盘加进来，影院会把里面的影片整理成海报墙。扫描只读取文件，不会改动它们。"),
                             actionTitle: FL("添加文件夹…"), action: actions.addFolder, actionStyle: .prominent, scale: .adaptive,
                             secondActionTitle: FL("管理来源…"), secondAction: actions.manageSources, secondActionStyle: .secondary)
                .frame(maxWidth: .infinity).frame(height: height)
        case .scanningEmpty(let count):
            empty("arrow.clockwise", FL("正在扫描 \(count) 个来源"), FL("找到的影片会陆续出现在这里。"), FL("停止扫描"), actions.stopScan, height: height)
        case .allOffline:
            empty("externaldrive.badge.xmark", FL("来源都没有连接"), FL("连接外接磁盘或网盘后，里面的影片会回到影院。"), FL("管理来源…"),
                  actions.manageSources, height: height)
        case .noTitles:
            FlayerEmptyState(symbol: "film", title: FL("来源里没有找到影片"), message: FL("影院只识别常见的视频文件。请确认来源里有影片，或者重新扫描。"),
                             actionTitle: FL("全部扫描"), action: actions.scanAll, scale: .adaptive,
                             secondActionTitle: FL("管理来源…"), secondAction: actions.manageSources)
                .frame(maxWidth: .infinity).frame(height: height)
        case .noMatch:
            empty("line.3.horizontal.decrease.circle", FL("没有符合条件的影片"), FL("换个关键词，或者重置筛选。"), FL("重置筛选"), actions.resetFilters, height: height)
        case .content:
            if data.showsGrid {
                CinemaWallGrid(titles: data.gridTitles, layout: layout, surface: data.clickRule, openingTitleID: data.openingTitleID,
                               historyOn: data.historyOn, focused: pending.value ?? focus, artwork: artwork, actions: actions, focus: $focus,
                               forcedHoverTitleID: hoveredTitleID, tileAppeared: tileAppeared)
                    .onGeometryChange(for: CGRect.self, of: { $0.frame(in: .named(HomeWallGeometry.space)) }, action: { geometry.frame = $0 })
            } else {
                CinemaShelvesView(data: data, layout: layout, focused: pending.value ?? focus, artwork: artwork, actions: actions, focus: $focus,
                                  forcedHoverTitleID: hoveredTitleID, tileAppeared: tileAppeared)
            }
        }
    }

    private func empty(_ symbol: String, _ title: String, _ message: String?, _ action: String, _ run: @escaping () -> Void, height: CGFloat) -> some View {
        FlayerEmptyState(symbol: symbol, title: title, message: message, actionTitle: action, action: run, scale: .adaptive)
            .frame(maxWidth: .infinity).frame(height: height)
    }

    // MARK: Keyboard focus

    /// A tile that was asked for has been built: it takes the focus.
    private func tileAppeared(_ id: CinemaFocusID) {
        guard pending.value == id else { return }
        focus = id
        pending.value = nil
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

    private func focusTitle(_ titleID: String, scroll: FlayerScrollProxy) {
        let target: CinemaFocusID?
        if data.showsGrid { target = data.gridTitles.contains { $0.id == titleID } ? .tile(titleID) : nil }
        else if let shelf = data.shelves.first(where: { $0.titles.contains { $0.id == titleID } }) { target = .tile(titleID, shelf: shelf.id) }
        else if data.hero[safe: data.heroIndex]?.id == titleID { target = .hero(titleID) }
        else { target = nil }
        guard let target else { return }
        set(target, scroll: scroll)
    }

    private func set(_ id: CinemaFocusID, scroll: FlayerScrollProxy, anchor: UnitPoint? = nil) {
        pending.value = id
        focus = id
        if data.showsGrid {
            scroll.scrollTo(CinemaWallGrid.scrollID(id.title), anchor: anchor ?? .center)
        } else if let shelf = id.shelf {
            withAnimation(FlayerMotion.optional(FlayerMotion.quick, reduceMotion: reduceMotion)) { scroll.scrollTo(CinemaShelvesView.scrollID(shelf), anchor: anchor ?? .center) }
        } else if id.isHero {
            scroll.scrollTo(CinemaShelvesView.heroScrollID, anchor: .top)
        }
    }

    private func arrow(_ key: KeyEquivalent, scroll: FlayerScrollProxy, viewport: CGFloat) -> KeyPress.Result {
        let direction: CinemaPageRules.Arrow = key == .upArrow ? .up : key == .downArrow ? .down : key == .leftArrow ? .left : .right
        guard data.phase == .content else { return .ignored }
        guard let current = focus else {
            // A text field that is being edited keeps its arrow keys.
            if let window = NSApp.keyWindow, FlayerInputOwnership.isEditing(in: window) { return .ignored }
            guard let first = CinemaPageRules.initialFocus(remembered: restore?.titleID, ids: allFocusIDs) else { return .ignored }
            set(first, scroll: scroll)
            return .handled
        }
        if data.showsGrid {
            let hl: HomeLayout.Direction = direction == .up ? .up : direction == .down ? .down : direction == .left ? .left : .right
            let ids = data.gridTitles.map(\.id)
            guard let step = HomeLayout.keyStep(keys: ids, from: current.title, columns: layout.columns, direction: hl, gridTop: geometry.frame.minY,
                                                gridHeight: geometry.frame.height, viewportHeight: viewport) else { return .handled }
            pending.value = .tile(step.key)
            focus = .tile(step.key)
            if let anchor = step.anchor { scroll.scrollTo(CinemaWallGrid.scrollID(step.key), anchor: anchor) }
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

// MARK: - Scan progress indicators

/// CoreAnimation-rotated ring replacing AppKit's `NSProgressIndicator` (`ProgressView`), which triggers continuous
/// 60 Hz `NSHostingView.layout()` invalidation inside `ScrollView` on macOS. Observes `cinema.scanProgress` in
/// isolation so progress ticks never re-evaluate `CinemaPageBody` or diff the catalog.
private struct CinemaScanSpinner: View {
    let cinema: CinemaService?
    let fallbackLabel: String

    @Environment(\.flayerReduceMotion) private var reduceMotion
    @Environment(\.flayerSnapshot) private var snapshot
    @StateObject private var rotating = FlayerLocal(false)

    private var animates: Bool { !reduceMotion && snapshot == nil }

    private var label: String {
        guard let cinema else { return fallbackLabel }
        let totals = cinema.scanProgress.values.reduce(into: (folders: 0, videos: 0)) { acc, item in
            acc.folders += item.foldersScanned
            acc.videos += item.videosFound
        }
        guard totals.folders > 0 || totals.videos > 0 else { return fallbackLabel }
        return FL("正在扫描（已查 \(totals.folders) 目录 · \(totals.videos) 影片）")
    }

    var body: some View {
        let spoken = label
        ZStack {
            Circle()
                .stroke(FlayerPalette.textSecondary.opacity(0.24), lineWidth: FlayerMetrics.vodBusySpinnerLine)
            Circle()
                .trim(from: 0, to: FlayerMetrics.vodBusySpinnerArc)
                .stroke(FlayerPalette.textSecondary, style: StrokeStyle(lineWidth: FlayerMetrics.vodBusySpinnerLine, lineCap: .round))
                .rotationEffect(.degrees(rotating.value ? 270 : -90))
        }
        .frame(width: FlayerMetrics.vodBusySpinnerSize, height: FlayerMetrics.vodBusySpinnerSize)
        .frame(width: FlayerSpace.lg, height: FlayerSpace.lg)
        .help(spoken)
        .accessibilityLabel(spoken)
        .accessibilityAddTraits(.updatesFrequently)
        .onAppear {
            guard animates, !rotating.value else { return }
            withAnimation(.linear(duration: 0.9).repeatForever(autoreverses: false)) {
                rotating.value = true
            }
        }
        .onChange(of: animates) { _, now in
            if now {
                rotating.value = false
                withAnimation(.linear(duration: 0.9).repeatForever(autoreverses: false)) {
                    rotating.value = true
                }
            } else {
                var tx = Transaction()
                tx.disablesAnimations = true
                withTransaction(tx) { rotating.value = false }
            }
        }
    }
}

/// Isolated summary suffix showing live folder/video counts during an active Cinema scan without invalidating the
/// parent page body or shelf views.
private struct CinemaScanProgressText: View {
    let cinema: CinemaService

    var body: some View {
        let totals = cinema.scanProgress.values.reduce(into: (folders: 0, videos: 0)) { acc, item in
            acc.folders += item.foldersScanned
            acc.videos += item.videosFound
        }
        if totals.folders > 0 || totals.videos > 0 {
            Text(FL("已扫 \(totals.folders) 目录 · \(totals.videos) 影片"))
                .flayerFont(.cardCaption)
                .foregroundStyle(FlayerPalette.textTertiary)
                .lineLimit(1)
                .monospacedDigit()
        }
    }
}

// MARK: - A menu in the form of a pill

/// A capsule that opens a menu: the drive browser's 添加… in the cinema's header. The label is what a screen reader says; `value` is
/// what it adds (the number of filters, the sort order).
struct CinemaMenuPill<Content: View>: View {
    let title: String
    let symbol: String
    let label: String
    var value: String?
    /// The size of a dialog's buttons instead of the compact one of a header.
    var isRegular = false
    @ViewBuilder let content: () -> Content

    var body: some View {
        Menu {
            content()
        } label: {
            HStack(spacing: FlayerMetrics.capsuleGap) {
                Image(systemName: symbol).font(.flayerGlyph(FlayerMetrics.capsuleGlyph, weight: .semibold)).accessibilityHidden(true)
                if isRegular { Text(title).flayerFont(.cardTitle).lineLimit(1) } else { Text(title).flayerFont(.cardCaption, emphasized: true).lineLimit(1) }
                if isRegular {
                    Image(systemName: "chevron.up.chevron.down")
                        .font(.flayerGlyph(FlayerMetrics.popupChevron, weight: .semibold))
                        .foregroundStyle(FlayerPalette.textTertiary)
                        .accessibilityHidden(true)
                }
            }
            .foregroundStyle(FlayerPalette.textPrimary)
            .padding(.horizontal, isRegular ? FlayerMetrics.capsulePadding : FlayerMetrics.chipPadding)
            .frame(minHeight: isRegular ? FlayerMetrics.capsuleHeight : FlayerMetrics.chipHeight)
            .background(Capsule().fill(FlayerPalette.selectedFill))
            .contentShape(Capsule())
        }
        .menuStyle(.button).menuIndicator(.hidden)
        .buttonStyle(FlayerPressStyle(focusShape: .capsule)).focusEffectDisabled()
        .fixedSize()
        .help(label)
        .accessibilityLabel(label)
        .accessibilityValue(value ?? "")
    }
}

private extension Array {
    subscript(safe index: Int) -> Element? { indices.contains(index) ? self[index] : nil }
}
