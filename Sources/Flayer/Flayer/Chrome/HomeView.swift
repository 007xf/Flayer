import SwiftUI

/// Home screen (no media loaded). It stands on the ground of the film being watched (`RoomStage`), which it only names: a sidebar carries
/// the navigation and the opening actions; the first screen has the film's title over the ground and the stills of 继续观看 at the window's
/// lower edge. Below it come the notices, the followed series, the poster wall and the recent live rooms, over a ground out of focus.
///
/// It also holds the one top row of the window (`RoomBar`): the pages of the column only say what the row carries.
///
/// Everything it shows comes from `session.home`: the prepared model (built off the main actor), the poster store (decoding off
/// the main actor) and the per-title actions. The page is composed as soon as the model is there; posters cross-fade in when they
/// arrive and never change a size.
struct HomeView: View {
    let session: FlayerSession
    /// In the host of the main window, which takes the pages out of the tree while a film has the window (`FlayerUIState.pagesMounted`).
    private let isHosted: Bool

    @ObservedObject private var store: FlayerHomeModelStore
    @StateObject private var liveRooms = FlayerLocal<[(LibraryItem, FlayerLivePlatformInfo)]>([])
    @StateObject private var scrollPosition = FlayerLocal(ScrollPosition())
    /// The launch moment on this screen. Held without being observed: only the small views of `FlayerLaunchLayer.swift` follow it.
    @StateObject private var launch: FlayerLocal<FlayerLaunchRun>
    @StateObject private var scrolled = FlayerLocal(false)
    /// Scrolled so far that the ground is out of focus.
    @StateObject private var soft = FlayerLocal(false)
    @StateObject private var bar = FlayerLocal(RoomBarModel())
    /// The film of 最近播放 the pointer or the keyboard came to rest on; until something else is played.
    @StateObject private var recentsSelection = FlayerLocal<HomeSelection?>(nil)
    /// The last title the open detail page had: drawn in its place while the page is being replaced (the library may drop it first).
    @StateObject private var retainedDetail = FlayerLocal<HomeTitle?>(nil)
    @Environment(\.flayerReduceMotion) private var reduceMotion
    @Environment(\.flayerSnapshot) private var snapshot
    @Environment(\.flayerTextScale) private var textScale
    @Environment(\.titleDetailFixture) private var detailFixture

    /// `launch`: a moment in a test's hand; otherwise the process decides whether there is one.
    init(session: FlayerSession, isHosted: Bool = false, launch: FlayerLaunchRun? = nil) {
        self.session = session
        self.isHosted = isHosted
        _store = ObservedObject(wrappedValue: session.home.model)
        // The decision is taken once, when this screen is first created; the moment itself runs in its own layer.
        _launch = StateObject(wrappedValue: FlayerLocal(launch ?? FlayerLaunchRun(plays: FlayerLaunchState.takeDecision(hasMedia: session.hasMedia).plays)))
    }

    private var home: FlayerHomeService { session.home }
    /// Which page the column shows lives in the session, not here: this view is torn down while media plays.
    /// The settings lie over the page: this is the page behind them, which stays built.
    private var route: HomeRoute { session.ui.navigation.routeBehindSettings }
    private var showsSettings: Bool { session.ui.navigation.route == .settings }
    private var page: HomePage { route.page }
    /// 影视 is switched on. Off: no sidebar row, no top-row button, and the page is not reachable (`VodAvailability`).
    private var vodEnabled: Bool { FlayerPreferencesStore.shared.value.vodEnabled }
    /// 影院 is switched on (and the 影视 master switch it hangs under). Off: no sidebar row, no top-row segment, and the page is not
    /// reachable (`CinemaPageAccess`). Reading it does not create the cinema service.
    private var cinemaEnabled: Bool { FlayerPreferencesStore.shared.value.allowsLocal(.cinema) }

    private func select(_ page: HomePage) {
        withAnimation(FlayerMotion.adaptive(FlayerMotion.page, reduceMotion: reduceMotion)) { session.ui.navigation.select(page) }
    }

    /// A poster was clicked: the page of that title replaces the home page (the scroll offset of the page left is kept for the way back).
    /// `byClick`: a mouse click did it, so the window may turn the second click of a double-click into playback (see `HomeNavigation`).
    /// `fromHero`: the button beside the film's own words did it, which gets the keyboard focus back.
    private func openDetail(_ title: HomeTitle, byClick: Bool, fromHero: Bool = false) {
        withAnimation(FlayerMotion.adaptive(FlayerMotion.page, reduceMotion: reduceMotion)) {
            if byClick { session.ui.navigation.openTitleByClick(title) } else { session.ui.navigation.openTitle(key: title.key, fromHero: fromHero) }
        }
    }
    private var titleActions: HomeTitleActions { HomeTitleActions(session: session) }

    /// The section was switched off while its page is the route (or a stale route was restored): back to the home page.
    private func leaveVodIfOff() {
        guard !showsSettings, VodAvailability.page(route.page, vodEnabled: vodEnabled) != route.page else { return }
        select(.home)
    }

    /// The cinema was switched off while its page is the route (or a stale route was restored): back to the home page.
    private func leaveCinemaIfOff() {
        guard !showsSettings, CinemaPageAccess.page(route.page, cinemaEnabled: cinemaEnabled) != route.page else { return }
        select(.home)
    }

    /// A title that is no longer in the library has no page: back to where it was opened from, so that the route, the sidebar and the back
    /// keys agree with what the column shows.
    private func dropStaleTitle(missing: Bool) {
        guard missing, store.hasLoaded, route.titleKey != nil else { return }
        withAnimation(FlayerMotion.adaptive(FlayerMotion.standard, reduceMotion: reduceMotion)) { _ = session.ui.navigation.dropMissingTitle() }
    }

    /// The action of the top row's button that shows a sidebar the user hid; nil when the row has none (`HomeLayout.showsSidebarButton`).
    private func sidebarButtonAction(windowWidth: CGFloat, sidebarWidth: CGFloat) -> (@MainActor () -> Void)? {
        let shows = HomeLayout.showsSidebarButton(windowWidth: windowWidth, sidebarWidth: sidebarWidth,
                                                  sidebarHidden: session.ui.navigation.sidebarHidden, playing: false)
        guard shows else { return nil }
        return { [session] in session.toggleSidebar() }
    }

    // MARK: Body

    var body: some View {
        GeometryReader { proxy in
            // A page that is taken out of the tree is in it for one update more where something in it glides (`HomeSearchMorph`), and this
            // closure runs again for that. There is nothing left to build then: the film has the window.
            if !isHosted || session.ui.pagesMounted { room(proxy) }
        }
        .task {
            if snapshot?.homeRecentsPage == true { session.ui.navigation.select(.recents) }
            home.start()
            store.refresh()
        }
        .task(id: vodEnabled) { leaveVodIfOff() }
        .task(id: cinemaEnabled) { leaveCinemaIfOff() }
        .task(id: FlayerUpdateChecker.shared.pendingAutomaticNotice?.version) { takeUpdateNotice() }
        .onReceive(session.controller.library.$recentItems) { items in
            let rooms = Self.liveRooms(from: items, detector: session.liveDetector)
            if !Self.looksSame(rooms, liveRooms.value) { liveRooms.value = rooms }
        }
    }

    /// The sidebar and the page beside it.
    @ViewBuilder private func room(_ proxy: GeometryProxy) -> some View {
        let _ = session.ui.pagesObserver?("home")
        let sidebarWidth = HomeSidebar.width(textScale: textScale)
        let layout = HomeLayout.frame(windowWidth: proxy.size.width, sidebarWidth: sidebarWidth, sidebarHidden: session.ui.navigation.sidebarHidden)
        let run = launch.value
        let showSidebar = sidebarButtonAction(windowWidth: proxy.size.width, sidebarWidth: sidebarWidth)
        ZStack {
            if let progress = snapshot?.launchProgress, progress < 1 { FlayerLaunchFrozenGround(progress: progress) }
            HStack(spacing: 0) {
                if layout.sidebarVisible {
                    HomeSidebar(page: showsSettings ? .settings : page, select: { select($0) }, openAction: { $0.run(session: session) },
                                openSettings: { session.onShowSettings?(nil) }, width: sidebarWidth, cinemaEnabled: cinemaEnabled)
                        .modifier(FlayerLaunchReveal(run: run, part: .sidebar))
                        .environment(\.flayerLaunch, run)
                        .transition(FlayerMotion.transition(.move(.leading), reduceMotion: reduceMotion))
                }
                content(layout: layout, height: proxy.size.height)
                    .modifier(FlayerLaunchReveal(run: run, part: .content))
                    .environment(\.flayerShowSidebar, showSidebar)
                    .environment(\.flayerOpenSettings, { session.onShowSettings?(nil) })
            }
            RoomDropHint(session: session)
            FlayerLaunchLayer(run: run, session: session, size: proxy.size, sidebarVisible: layout.sidebarVisible)
        }
        .coordinateSpace(.named(FlayerLaunchRun.space))
    }

    // MARK: Update notice

    /// A weekly check found a newer release: the notice is taken from the checker (which then never offers it again) and kept on the
    /// session until one of its two buttons is pressed. The checker returns nothing in a UI test or a snapshot.
    private func takeUpdateNotice() {
        withAnimation(FlayerMotion.optional(FlayerMotion.standard, reduceMotion: reduceMotion)) { session.ui.adoptUpdateNotice() }
    }

    // MARK: Content

    @ViewBuilder private func content(layout: HomeLayout.Frame, height: CGFloat) -> some View {
        let model = store.model
        let liveDetail = route.titleKey.flatMap { key in
            model.title(forKey: key) ?? (session.ui.navigation.transientTitle?.key == key ? session.ui.navigation.transientTitle : nil)
        }
        // While a split unit's page is being replaced by its anchor's, the unit leaves the library first: keep drawing its page, not Home.
        let retained = session.ui.navigation.isReplacingTitle ? retainedDetail.value.flatMap { $0.key == route.titleKey ? $0 : nil } : nil
        let detailTitle = liveDetail ?? retained
        ZStack(alignment: .top) {
            Group {
                if let detailTitle {
                    TitleDetailScreen(session: session, title: detailTitle, layout: layout, height: height, fixture: detailFixture, selectPage: { select($0) })
                        .modifier(PageBehindSettings(isBehind: showsSettings)).modifier(PageOfRoute(route: route, ui: session.ui))
                        .id(detailTitle.key)
                        .transition(FlayerMotion.transition(.page, reduceMotion: reduceMotion))
                } else {
                    homeColumn(model: model, layout: layout, height: height)
                        .modifier(FlayerLaunchRise(run: launch.value))
                        .transition(FlayerMotion.transition(.page, reduceMotion: reduceMotion))
                }
            }
            if showsSettings {
                FlayerSettingsPageView(session: session, layout: layout, selectPage: { select($0) })
                    .transition(FlayerMotion.transition(.page, reduceMotion: reduceMotion))
            }
            topRow(layout: layout, titleKey: detailTitle?.key)
        }
        .environment(\.roomBar, bar.value)
        .animation(FlayerMotion.adaptive(FlayerMotion.page, reduceMotion: reduceMotion), value: detailTitle?.key)
        .animation(FlayerMotion.adaptive(FlayerMotion.page, reduceMotion: reduceMotion), value: showsSettings)
        .onChange(of: liveDetail, initial: true) { _, title in if let title { retainedDetail.value = title } }
        .task(id: store.hasLoaded) { dropStaleTitle(missing: detailTitle == nil) }
        .onChange(of: page) { scrolled.value = false; soft.value = false }
        // The same check when the title disappears while its page is open (the history was cleared, say).
        .onChange(of: detailTitle == nil) { _, missing in dropStaleTitle(missing: missing) }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .modifier(RoomDropFade(session: session))
    }

    /// The one top row of the window. It stays while the pages under it change, and while the settings come and go.
    private func topRow(layout: HomeLayout.Frame, titleKey: String?) -> some View {
        let items = bar.value.items(showing: titleKey, settings: showsSettings) ?? RoomBarItems(page: showsSettings ? .settings : page)
        return HomeTopRow(compact: layout.compactTopRow, scrolled: items.scrolled, page: items.page, selectPage: { select($0) },
                          openSearch: { session.ui.overlay = .mediaSearch }, openPalette: { session.ui.overlay = .palette },
                          openAction: { $0.run(session: session) }, detail: items.detail, searchWidth: items.searchWidth, trailing: items.trailing, field: items.field)
            .animation(FlayerMotion.optional(FlayerMotion.quick, reduceMotion: reduceMotion), value: items.detail?.look)
    }

    /// Every page says for itself that it lies behind the settings. One that is left for another page from there keeps that until it has gone:
    /// said around all of them, it would have the ground again on its way out and put its film there over the new page's.
    @ViewBuilder private func homeColumn(model: HomeModel, layout: HomeLayout.Frame, height: CGFloat) -> some View {
        if route == .vod, vodEnabled {
            // 影视 names its own film, says what the top row holds, and hosts its detail layer.
            VodSectionView(session: session, layout: layout, page: page, selectPage: { select($0) })
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .modifier(PageBehindSettings(isBehind: showsSettings)).modifier(PageOfRoute(route: route, ui: session.ui))
        } else if route == .cinema, cinemaEnabled {
            // The private cinema: it names the film on the ground itself and runs its own scrolling.
            CinemaPageView(session: session, layout: layout, page: page, selectPage: { select($0) })
                .modifier(PageBehindSettings(isBehind: showsSettings)).modifier(PageOfRoute(route: route, ui: session.ui))
        } else if route == .drives {
            // The drives: a folder's picture is the film on the ground, and the levels (`NASBrowserState`) are pages of their own.
            DriveBrowserView(session: session, host: .page, home: DriveHomeChrome(layout: layout, page: page, selectPage: { select($0) }))
                .modifier(PageBehindSettings(isBehind: showsSettings)).modifier(PageOfRoute(route: route, ui: session.ui))
        } else if route == .live {
            LivePage(session: session, height: height)
                .modifier(PageBehindSettings(isBehind: showsSettings)).modifier(PageOfRoute(route: route, ui: session.ui))
        } else {
            scroller(of: route, model: model, layout: layout, height: height)
                .roomBar(RoomBarItems(page: page, scrolled: scrolled.value || snapshot?.homeScrolled == true)) { EmptyView() }
                .modifier(PageBehindSettings(isBehind: showsSettings)).modifier(PageOfRoute(route: route, ui: session.ui))
        }
    }

    /// The stills of 继续观看: the film played last, then the other unfinished ones.
    static func stills(_ model: HomeModel) -> [HomeTitle] { (model.hero.map { [$0] } ?? []) + model.continueWatching }

    /// The film the first screen is about: the current still, or with nothing left to finish the one watched last.
    static func current(_ model: HomeModel, selection: HomeSelection?) -> HomeTitle? {
        let stills = stills(model)
        let key = HomeSelection.current(selection, in: stills.map(\.key))
        return stills.first { $0.key == key } ?? model.allTitles.first
    }

    /// The film 最近播放 is at: the row rested on last, otherwise the newest.
    private static func recentsCurrent(_ model: HomeModel, row: HomeSelection?) -> HomeTitle? {
        let key = HomeSelection.current(row, in: model.allTitles.map(\.key))
        return model.allTitles.first { $0.key == key }
    }

    /// The film the ground shows on this page: the current one on the home page, the row rested on (at first the newest) on 最近播放. The film stays while the
    /// library is still being read and on the pages that say nothing or say it themselves (影院, 影视, the drives).
    private func roomSubject(of route: HomeRoute) -> RoomSubject? {
        guard store.hasLoaded else { return nil }
        return Self.ground(store.model, route: route, selection: session.ui.homeSelection, row: recentsSelection.value)
    }

    /// `row`: the one rested on in 最近播放; a page that has just been built has none.
    static func ground(_ model: HomeModel, route: HomeRoute, selection: HomeSelection?, row: HomeSelection? = nil) -> RoomSubject? {
        guard route == .home || route == .recents else { return nil }
        let title = route == .recents ? recentsCurrent(model, row: row) : current(model, selection: selection)
        return title.map { RoomSubject(id: $0.key, source: .title($0)) } ?? .empty
    }

    /// How much of the film the page can bear behind its text. A wall of films has it out of focus behind it; the home page's ground goes out of
    /// focus below its first screen.
    private func roomFocus(of route: HomeRoute) -> RoomFocus {
        switch route {
        case .recents: return .soft
        default: return soft.value || snapshot?.homeScrolled == true ? .soft : .clear
        }
    }

    /// `route`: the one this column is made for. What is in here is evaluated again while the column fades out under another page; asked for the
    /// route of the window then, 最近播放 became the home page on its way out.
    private func scroller(of route: HomeRoute, model: HomeModel, layout: HomeLayout.Frame, height: CGFloat) -> some View {
        let page = route.page, roomFocus = self.roomFocus(of: route)
        return ScrollViewReader { proxy in
            RoomPage(page: page, focus: roomFocus, subject: roomSubject(of: route), scroll: RoomPageScroll(
                position: Binding(get: { scrollPosition.value }, set: { scrollPosition.value = $0 }), moved: { contentMoved($0, on: page) })) { frame in
                VStack(alignment: .leading, spacing: FlayerMetrics.detailSectionGap) {
                    if store.hasLoaded { blocks(of: route, model: model, layout: layout, height: height, frame: frame) }
                }
                .padding(.bottom, FlayerMetrics.homeBottomInset)
            }
            .coordinateSpace(.named(HomeWallGeometry.space))
            .environment(\.homeWallScroll, HomeWallScroll(viewportHeight: height, scrollTo: { key, anchor in
                withAnimation(FlayerMotion.optional(FlayerMotion.quick, reduceMotion: reduceMotion)) { proxy.scrollTo(key, anchor: anchor) }
            }))
            .task(id: store.hasLoaded) {
                // Back from a title page: the page is where it was left and the poster that opened the title has keyboard focus again.
                // The restore is taken once the wall is there, so a later rebuild of this column (after playback, say) does not run it again.
                guard store.hasLoaded, session.ui.navigation.pendingRestore != nil else { return }
                if let offset = session.ui.homeScrollOffsets[page], offset > 0 { scrollPosition.value.scrollTo(y: offset) }
                // The wall's and the stills' own tasks (they read the key in the same pass) have started by the time this one yields.
                await Task.yield()
                _ = session.ui.navigation.takeRestore()
            }
            .opacity(store.hasLoaded ? 1 : 0)
            .animation(FlayerMotion.optional(FlayerMotion.standard, reduceMotion: reduceMotion), value: store.hasLoaded)
            .animation(FlayerMotion.adaptive(FlayerMotion.standard, reduceMotion: reduceMotion), value: session.handoffArrivals.arrivals.isEmpty)
            .task(id: snapshot?.homeScrolled) {
                guard snapshot?.homeScrolled == true else { return }
                try? await Task.sleep(for: .milliseconds(400))
                proxy.scrollTo(Self.wallAnchor, anchor: UnitPoint(x: 0, y: 0.2))
            }
        }
    }

    private func contentMoved(_ offset: CGFloat, on page: HomePage) {
        session.ui.homeScrollOffsets[page] = offset
        // A page that still glides while it fades out says nothing about the one that is there now.
        guard page == self.page else { return }
        let moved = HomeLayout.isScrolled(contentOffsetY: offset), out = HomeLayout.isSoft(offset: offset)
        if scrolled.value != moved { scrolled.value = moved }
        if soft.value != out { soft.value = out }
    }

    private static let wallAnchor = "homeWall"

    // MARK: Blocks

    /// `frame`: the window's layout; without it (a test) one is made from the column.
    @ViewBuilder func blocks(of route: HomeRoute, model: HomeModel, layout: HomeLayout.Frame, height: CGFloat, frame: RoomLayout.Frame? = nil) -> some View {
        let frame = frame ?? RoomLayout.frame(windowSize: CGSize(width: layout.contentWidth, height: height), sidebarHidden: true)
        let perform: (HomeTitleAction, HomeTitle) -> Void = { titleActions.perform($0, on: $1) }
        let restored = session.ui.navigation.pendingRestore, toHero = session.ui.navigation.openedFromHero
        if route == .recents {
            let titles = Self.wallTitles(model: model, page: .recents)
            if titles.isEmpty {
                // No film was ever played (live rooms have a list of their own): the same first screen as the home page's.
                VStack(alignment: .leading, spacing: FlayerMetrics.detailSectionGap) {
                    notices(isHome: route == .home)
                    HomeFirstLaunch { $0.run(session: session) }
                }
                .frame(minHeight: max(frame.heroBottom - RoomMetrics.pageTop, 0), alignment: .bottomLeading)
                HomeNotices(session: session, isHome: false, isFirst: false)
            } else {
                notices(isHome: false)
                HomeNotices(session: session, isHome: false, isFirst: false)
                VStack(alignment: .leading, spacing: FlayerMetrics.detailSectionGap) {
                    RecentsPage(titles: titles, home: home, art: session.recentsArt,
                                choose: { recentsSelection.value = HomeSelection(key: $0.key, newest: model.allTitles.first?.key) },
                                perform: perform, openDetail: { openDetail($0, byClick: $1) }, restoreFocusKey: restored)
                        .environment(\.roomFrame, frame)
                    // A short list is followed by the ways to open something, as a short wall is.
                    if HomeLayout.isFewTitles(wallCount: titles.count, frame: layout) { HomeActionLines { $0.run(session: session) } }
                }
                .id(Self.wallAnchor)
            }
        } else {
            let stills = Self.stills(model), current = Self.current(model, selection: session.ui.homeSelection)
            let shownWall = Self.wallTitles(model: model)
            VStack(alignment: .leading, spacing: 0) {
                VStack(alignment: .leading, spacing: FlayerMetrics.detailSectionGap) {
                    // One thing to say may stand above the title. It pushes the first screen down rather than cover the buttons.
                    notices(isHome: route == .home)
                    if let current {
                        HomeHero(title: current, home: home, perform: perform, openDetail: { openDetail($0, byClick: false, fromHero: true) },
                                 restoresFocus: toHero && restored == current.key)
                    } else {
                        HomeFirstLaunch { $0.run(session: session) }
                    }
                }
                .frame(minHeight: max(frame.heroBottom - RoomMetrics.pageTop, 0), alignment: .bottomLeading)
                if !stills.isEmpty {
                    HomeStills(titles: stills, currentKey: current?.key, home: home, pictures: session.ui.stage.provider,
                               choose: { session.ui.homeSelection = HomeSelection(key: $0.key, newest: stills.first?.key) },
                               perform: perform, openDetail: { openDetail($0, byClick: false) },
                               restoreFocusKey: (toHero ? nil : restored).flatMap { key in shownWall.contains { $0.key == key } ? nil : key })
                        .padding(.top, RoomMetrics.heroShelfGap)
                }
            }
            // What follows begins below the window's edge: the first screen is the film and the stills, nothing else.
            .frame(minHeight: stills.isEmpty ? nil : frame.size.height - RoomMetrics.pageTop, alignment: .topLeading)
            .padding(.bottom, stills.isEmpty ? RoomMetrics.heroShelfGap - FlayerMetrics.detailSectionGap : 0)
            HomeNotices(session: session, isHome: route == .home, isFirst: false)
            HomeFollowUpdatesLive(session: session)
            if !model.isEmpty {
                HomeWallSection(titles: shownWall, layout: layout, home: home, perform: perform,
                                openAction: { $0.run(session: session) }, openDetail: { openDetail($0, byClick: $1) }, restoreFocusKey: toHero ? nil : restored)
                    .id(Self.wallAnchor)
            }
            if !liveRooms.value.isEmpty {
                HomeLiveRooms(rooms: liveRooms.value) { item in session.open(.init(source: .url(item.url))) }
            }
        }
    }

    /// The films of 继续观看 leave the home wall. Recents remains unfiltered.
    static func wallTitles(model: HomeModel, page: HomePage = .home) -> [HomeTitle] {
        if page == .recents { return model.allTitles }
        let shown = Set(stills(model).map(\.key))
        return model.wall.filter { !shown.contains($0.key) }
    }

    // MARK: Notices

    /// The one that stands above the film's title, and a download the user handed to another application that has just finished.
    @ViewBuilder private func notices(isHome: Bool) -> some View {
        HomeNotices(session: session, isHome: isHome, isFirst: true)
        HandoffArrivalsSection(session: session)
    }

    static func updateNotice(_ notice: FlayerUpdateNotice, open: @escaping () -> Void, later: @escaping () -> Void) -> FlayerInlineNotice {
        FlayerInlineNotice(text: notice.text, actions: [
            FlayerNoticeAction(title: notice.openTitle, isPrimary: true, action: open),
            FlayerNoticeAction(title: notice.laterTitle, action: later),
        ])
    }

    static func consentNotice(keep: @escaping () -> Void, turnOff: @escaping () -> Void) -> FlayerInlineNotice {
        FlayerInlineNotice(text: FlayerOnlinePosterNotice.text, actions: [
            FlayerNoticeAction(title: FL("知道了"), action: keep),
            FlayerNoticeAction(title: FL("关闭联网匹配"), action: turnOff),
        ])
    }

    // MARK: Drop target

    /// While something is dragged over the window: it goes dark, and one line in its middle says what a drop does. Never shown otherwise.
    static func dropOverlay(reduceMotion: Bool) -> some View {
        Rectangle()
            .fill(Color.black.opacity(RoomPalette.dropDim)).flayerLayoutProbe("home.drop.tint")
            .ignoresSafeArea()
            .overlay {
                Text(FL("松开即可播放")).flayerFont(.roomPage).foregroundStyle(FlayerPalette.textPrimary)
                    .multilineTextAlignment(.center).padding(.horizontal, FlayerSpace.xl)
                    .flayerLayoutProbe("home.drop.line")
            }
            .allowsHitTesting(false)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(FL("松开即可播放"))
            .transition(FlayerMotion.transition(.fade, reduceMotion: reduceMotion))
    }

    // MARK: Data

    /// Recognised live pages from the recent list, newest first, one row per room.
    static func liveRooms(from items: [LibraryItem], detector: LiveSiteRegistry, limit: Int = 8) -> [(LibraryItem, FlayerLivePlatformInfo)] {
        var seen = Set<String>()
        return items.compactMap { item -> (LibraryItem, FlayerLivePlatformInfo)? in
            guard !item.url.isFileURL, let match = detector.detect(item.url), seen.insert(match.normalizedURL.absoluteString).inserted else { return nil }
            return (item, match.platform)
        }.prefix(limit).map { $0 }
    }

    /// Whether two lists draw the same lines (`HomeLiveRooms`). When a room was last played or how often is not among them.
    static func looksSame(_ a: [(LibraryItem, FlayerLivePlatformInfo)], _ b: [(LibraryItem, FlayerLivePlatformInfo)]) -> Bool {
        a.elementsEqual(b) { $0.0.id == $1.0.id && $0.0.url == $1.0.url && $0.0.title == $1.0.title && $0.1 == $1.1 }
    }
}

/// What the home page can have to say, the most pressing first: that one stands above the film's title, the others below the stills. A
/// view of its own, so that the steps of an open that goes well do not evaluate the page again (see `RoomOpenFailure`).
private struct HomeNotices: View {
    enum Notice: CaseIterable { case failure, matching, update }

    let session: FlayerSession
    /// Whether posters may be matched online is asked on the home page only.
    let isHome: Bool
    let isFirst: Bool
    @Environment(\.flayerReduceMotion) private var reduceMotion

    private var home: FlayerHomeService { session.home }

    private var pending: [Notice] {
        Notice.allCases.filter { notice in
            switch notice {
            case .failure: return session.openFailure != nil
            case .matching: return home.showsOnlineNotice && isHome
            case .update: return session.ui.updateNotice != nil
            }
        }
    }

    var body: some View {
        let pending = pending
        ForEach(isFirst ? Array(pending.prefix(1)) : Array(pending.dropFirst()), id: \.self) { kind in
            Group {
                switch kind {
                case .failure:
                    RoomOpenFailure(session: session)
                case .matching:
                    HomeView.consentNotice(keep: { home.keepOnlineMatching() }, turnOff: { home.turnOffOnlineMatching() })
                case .update:
                    if let notice = session.ui.updateNotice {
                        // Shown once, only here: the home screen never sits over a playing video or its controls.
                        HomeView.updateNotice(notice, open: {
                            FlayerUpdateStatusModel.shared.openReleasePage(notice.release)
                            session.ui.updateNotice = nil
                        }, later: { session.ui.updateNotice = nil })
                    }
                }
            }
            .frame(maxWidth: RoomMetrics.lineWidth, alignment: .leading)
            .transition(FlayerMotion.transition(.fade, reduceMotion: reduceMotion))
        }
    }
}

extension FlayerSession {
    /// The film that plays becomes the current one of the home page with the first position that is kept of it. The library is read again only
    /// until then.
    func nameWatchedFilm() async {
        if let url = model.media?.sourceURL, let played = HomeSelection.playing(url, in: home.model.model),
           HomeView.current(home.model.model, selection: ui.homeSelection)?.key != played.key { await home.model.refreshAndWait() }
        guard !Task.isCancelled, !ui.pagesMounted, home.model.hasLoaded,
              let subject = HomeView.ground(home.model.model, route: ui.navigation.routeBehindSettings, selection: ui.homeSelection) else { return }
        ui.stage.show(subject)
    }
}
