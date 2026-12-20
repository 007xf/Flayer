import SwiftUI

/// Home screen (no media loaded). It follows the system appearance: a sidebar on a system material carries the navigation and
/// the opening actions; the content has a search field in its top row, a colour wash taken from the poster of the title being
/// watched, the 继续观看 banner, the poster wall and the recent live rooms. With few titles the wall is joined by the opening
/// actions as cards, and the first launch has a screen of its own. Every state is composed; none is an empty page.
///
/// Everything it shows comes from `session.home`: the prepared model (built off the main actor), the poster store (decoding off
/// the main actor) and the per-title actions. The page is composed as soon as the model is there; posters cross-fade in when they
/// arrive and never change a size.
struct HomeView: View {
    let session: FlayerSession
    /// A drag is over the window: the content area shows where it lands.
    var isDropTargeted = false

    @ObservedObject private var store: FlayerHomeModelStore
    @StateObject private var liveRooms = FlayerLocal<[(LibraryItem, FlayerLivePlatformInfo)]>([])
    @StateObject private var scrollPosition = FlayerLocal(ScrollPosition())
    @StateObject private var launch: FlayerLocal<LaunchRun>
    @StateObject private var heroArt: FlayerLocal<HomeArt>
    @StateObject private var scrolled = FlayerLocal(false)
    /// The last title the open detail page had: drawn in its place while the page is being replaced (the library may drop it first).
    @StateObject private var retainedDetail = FlayerLocal<HomeTitle?>(nil)
    @Environment(\.flayerReduceMotion) private var reduceMotion
    @Environment(\.flayerReduceTransparency) private var reduceTransparency
    @Environment(\.flayerSnapshot) private var snapshot
    @Environment(\.flayerTextScale) private var textScale
    @Environment(\.titleDetailFixture) private var detailFixture

    /// The live state of the launch moment on this screen.
    struct LaunchRun {
        var plays: Bool
        var frame: FlayerLaunchMoment.Frame
    }

    init(session: FlayerSession, isDropTargeted: Bool = false) {
        self.session = session
        self.isDropTargeted = isDropTargeted
        _store = ObservedObject(wrappedValue: session.home.model)
        // The decision is taken once, when this screen is first created; the moment itself runs in `.task`.
        // A hero whose art is in memory is in the very first frame (this view is rebuilt whenever media closes).
        _heroArt = StateObject(wrappedValue: FlayerLocal(HomeArt.cachedHero(session.home.model.model.hero, posters: session.home.posters) ?? HomeArt()))
        _launch = StateObject(wrappedValue: FlayerLocal(Self.initialRun(hasMedia: session.hasMedia)))
    }

    private static func initialRun(hasMedia: Bool) -> LaunchRun {
        let plays = FlayerLaunchState.takeDecision(hasMedia: hasMedia).plays
        return LaunchRun(plays: plays, frame: plays ? .start : .end)
    }

    /// What the moment shows now: a frozen frame in a snapshot, otherwise the live one.
    private var launchFrame: FlayerLaunchMoment.Frame {
        if let progress = snapshot?.launchProgress { return FlayerLaunchMoment.frame(atProgress: progress) }
        return launch.value.frame
    }

    private var home: FlayerHomeService { session.home }
    /// Which page the column shows lives in the session, not here: this view is torn down while media plays.
    private var route: HomeRoute { session.ui.navigation.route }
    private var page: HomePage { route.page }
    /// 影视 is switched on. Off: no sidebar row, no top-row button, and the page is not reachable (`VodAvailability`).
    private var vodEnabled: Bool { FlayerPreferencesStore.shared.value.vodEnabled }
    /// 影院 is switched on (and the 影视 master switch it hangs under). Off: no sidebar row, no top-row segment, and the page is not
    /// reachable (`CinemaPageAccess`). Reading it does not create the cinema service.
    private var cinemaEnabled: Bool { FlayerPreferencesStore.shared.value.allowsLocal(.cinema) }

    /// The 剧集更新 block can draw something (the follow switch and the master switch are on). While it cannot, the first-launch screen
    /// keeps the layout it had without the block.
    private var followUpdatesCanShow: Bool { FlayerPreferencesStore.shared.value.allowsVod(.seriesSubscriptions) }

    private func select(_ page: HomePage) {
        withAnimation(FlayerMotion.adaptive(FlayerMotion.standard, reduceMotion: reduceMotion)) { session.ui.navigation.select(page) }
    }

    /// A poster was clicked: the page of that title replaces the home page (the scroll offset of the page left is kept for the way back).
    /// `byClick`: a mouse click did it, so the window may turn the second click of a double-click into playback (see `HomeNavigation`).
    private func openDetail(_ title: HomeTitle, byClick: Bool) {
        withAnimation(FlayerMotion.adaptive(FlayerMotion.standard, reduceMotion: reduceMotion)) {
            if byClick { session.ui.navigation.openTitleByClick(title) } else { session.ui.navigation.openTitle(key: title.key) }
        }
    }
    private var titleActions: HomeTitleActions { HomeTitleActions(session: session) }

    /// The section was switched off while its page is the route (or a stale route was restored): back to the home page.
    private func leaveVodIfOff() {
        guard VodAvailability.page(route.page, vodEnabled: vodEnabled) != route.page else { return }
        select(.home)
    }

    /// The cinema was switched off while its page is the route (or a stale route was restored): back to the home page.
    private func leaveCinemaIfOff() {
        guard CinemaPageAccess.page(route.page, cinemaEnabled: cinemaEnabled) != route.page else { return }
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
                                                  sidebarHidden: session.ui.navigation.sidebarHidden, playing: session.hasMedia)
        guard shows else { return nil }
        return { [session] in session.toggleSidebar() }
    }

    // MARK: Body

    var body: some View {
        GeometryReader { proxy in
            let sidebarWidth = HomeSidebar.width(textScale: textScale)
            let layout = HomeLayout.frame(windowWidth: proxy.size.width, sidebarWidth: sidebarWidth, sidebarHidden: session.ui.navigation.sidebarHidden)
            let frame = launchFrame
            let showSidebar = sidebarButtonAction(windowWidth: proxy.size.width, sidebarWidth: sidebarWidth)
            ZStack {
                HStack(spacing: 0) {
                    if layout.sidebarVisible {
                        HomeSidebar(page: page, select: { select($0) }, openAction: { $0.run(session: session) },
                                    openSettings: { session.onShowSettings?(nil) }, width: sidebarWidth, cinemaEnabled: cinemaEnabled)
                            .transition(FlayerMotion.transition(.move(.leading), reduceMotion: reduceMotion))
                    }
                    content(layout: layout, height: proxy.size.height)
                        .environment(\.flayerShowSidebar, showSidebar)
                }
                .opacity(frame.content)
                if frame.cover > 0 { FlayerLaunchCover(frame: frame) }
            }
        }
        .task {
            if snapshot?.homeRecentsPage == true { session.ui.navigation.select(.recents) }
            home.start()
            store.refresh()
        }
        .task(id: vodEnabled) { leaveVodIfOff() }
        .task(id: cinemaEnabled) { leaveCinemaIfOff() }
        .task(id: store.model.hero?.key) { await followHero() }
        .task { await runLaunchMoment() }
        .task(id: FlayerUpdateChecker.shared.pendingAutomaticNotice?.version) { takeUpdateNotice() }
        .onReceive(session.controller.library.$recentItems) { items in
            liveRooms.value = Self.liveRooms(from: items, detector: session.liveDetector)
        }
    }

    // MARK: Update notice

    /// A weekly check found a newer release: the notice is taken from the checker (which then never offers it again) and kept on the
    /// session until one of its two buttons is pressed. The checker returns nothing in a UI test or a snapshot.
    private func takeUpdateNotice() {
        withAnimation(FlayerMotion.optional(FlayerMotion.standard, reduceMotion: reduceMotion)) { session.ui.adoptUpdateNotice() }
    }

    // MARK: Launch moment

    /// Brings the mark in, raises the wordmark, then lifts the cover. Pure view-layer work; nothing waits for it.
    private func runLaunchMoment() async {
        guard launch.value.plays, snapshot?.launchProgress == nil else { return }
        withAnimation(FlayerMotion.adaptive(FlayerMotion.launchDraw, reduceMotion: false)) { launch.value.frame.mark = 1 }
        try? await Task.sleep(for: .seconds(FlayerLaunchMoment.wordmarkStart))
        guard !Task.isCancelled else { return }
        withAnimation(FlayerMotion.adaptive(FlayerMotion.standard, reduceMotion: false)) { launch.value.frame.wordmark = 1 }
        try? await Task.sleep(for: .seconds(FlayerLaunchMoment.holdUntil - FlayerLaunchMoment.wordmarkStart))
        guard !Task.isCancelled else { return }
        withAnimation(FlayerMotion.adaptive(FlayerMotion.launchSettle, reduceMotion: false)) { launch.value.frame.cover = 0 }
        try? await Task.sleep(for: .seconds(FlayerLaunchMoment.settleDuration))
        launch.value.frame = .end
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
            if let detailTitle {
                TitleDetailScreen(session: session, title: detailTitle, layout: layout, height: height, fixture: detailFixture, selectPage: { select($0) })
                    .id(detailTitle.key)
                    .transition(FlayerMotion.transition(.move(.trailing), reduceMotion: reduceMotion))
            } else {
                homeColumn(model: model, layout: layout, height: height)
                    .transition(FlayerMotion.transition(.fade, reduceMotion: reduceMotion))
            }
        }
        .animation(FlayerMotion.adaptive(FlayerMotion.standard, reduceMotion: reduceMotion), value: detailTitle?.key)
        .onChange(of: liveDetail, initial: true) { _, title in if let title { retainedDetail.value = title } }
        .task(id: store.hasLoaded) { dropStaleTitle(missing: detailTitle == nil) }
        // The same check when the title disappears while its page is open (the history was cleared, say).
        .onChange(of: detailTitle == nil) { _, missing in dropStaleTitle(missing: missing) }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .overlay { if isDropTargeted || snapshot?.dropTargeted == true { dropOverlay } }
        .animation(FlayerMotion.optional(FlayerMotion.standard, reduceMotion: reduceMotion), value: isDropTargeted)
    }

    private func homeColumn(model: HomeModel, layout: HomeLayout.Frame, height: CGFloat) -> some View {
        ZStack(alignment: .top) {
            wash(model: model)
            if route == .vod, vodEnabled {
                // 影视 is a page of this column too; it lays its own scrolling out under the column's top row and hosts its detail layer.
                VodSectionView(session: session, layout: layout, page: page, selectPage: { select($0) })
            } else if route == .cinema, cinemaEnabled {
                // The private cinema is a page of this column too; it draws the column's top row itself and runs its own scrolling.
                CinemaPageView(session: session, layout: layout, page: page, selectPage: { select($0) })
            } else if route == .drives {
                // The drive browser is a page of this column: it has its own scrolling and its own levels (`NASBrowserState`). It draws the
                // column's top row itself, because its detail level replaces it with a title page's (back pill, sticky play button).
                DriveBrowserView(session: session, host: .page, home: DriveHomeChrome(layout: layout, page: page, selectPage: { select($0) }))
            } else {
                scroller(model: model, layout: layout, height: height)
                HomeTopRow(compact: layout.compactTopRow, scrolled: scrolled.value || snapshot?.homeScrolled == true, page: page,
                           selectPage: { select($0) }, openSearch: { session.ui.overlay = .mediaSearch },
                           openPalette: { session.ui.overlay = .palette },
                           openAction: { $0.run(session: session) })
                    .animation(FlayerMotion.optional(FlayerMotion.quick, reduceMotion: reduceMotion), value: scrolled.value)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    /// The colour wash: the hero's poster, blurred, at 16 % behind the top 360 pt and fading out downwards (the brand gradient at
    /// 8 % on the first-launch screen). Off under Reduce Transparency and when there is no hero.
    @ViewBuilder private func wash(model: HomeModel) -> some View {
        if !reduceTransparency, store.hasLoaded, route != .drives, route != .vod, route != .cinema {
            let fade = LinearGradient(colors: [.black, .clear], startPoint: .top, endPoint: .bottom)
            if route == .home, model.hero != nil, let backdrop = heroArt.value.backdrop {
                Image(nsImage: backdrop).resizable().interpolation(.high).aspectRatio(contentMode: .fill)
                    .frame(maxWidth: .infinity).frame(height: FlayerMetrics.homeWashHeight).clipped()
                    .opacity(FlayerMetrics.homeWashOpacity).mask(fade)
                    .ignoresSafeArea(.container, edges: .top)
                    .transition(FlayerMotion.transition(.fade, reduceMotion: reduceMotion))
                    .allowsHitTesting(false).accessibilityHidden(true)
            } else if model.isEmpty && liveRooms.value.isEmpty {
                FlayerPalette.flameGradient
                    .frame(maxWidth: .infinity).frame(height: FlayerMetrics.homeWashHeight)
                    .opacity(FlayerMetrics.homeWashFirstLaunchOpacity).mask(fade)
                    .ignoresSafeArea(.container, edges: .top)
                    .allowsHitTesting(false).accessibilityHidden(true)
            }
        }
    }

    private func scroller(model: HomeModel, layout: HomeLayout.Frame, height: CGFloat) -> some View {
        ScrollViewReader { proxy in
            HomePageScroll(page: page) {
                VStack(alignment: .leading, spacing: FlayerMetrics.homeBlockGap) {
                    if let failure = session.openFailure {
                        ErrorCard(error: failure, session: session)
                            .transition(FlayerMotion.transition(.fade, reduceMotion: reduceMotion))
                    }
                    if let notice = session.ui.updateNotice {
                        // Shown once, only here: the home screen never sits over a playing video or its controls.
                        FlayerInlineNotice(text: notice.text, actions: [
                            FlayerNoticeAction(title: notice.openTitle) {
                                FlayerUpdateStatusModel.shared.openReleasePage(notice.release)
                                session.ui.updateNotice = nil
                            },
                            FlayerNoticeAction(title: notice.laterTitle) { session.ui.updateNotice = nil },
                        ])
                        .transition(FlayerMotion.transition(.fade, reduceMotion: reduceMotion))
                    }
                    // A download the user handed to another application has finished (shown below the update notice).
                    HandoffArrivalsSection(session: session)
                    if store.hasLoaded { blocks(model: model, layout: layout, height: height) }
                }
                .padding(.horizontal, FlayerMetrics.homeMargin)
                .padding(.top, FlayerMetrics.homeTopRowHeight + FlayerSpace.xs)
                .padding(.bottom, FlayerMetrics.homeBottomInset)
                .frame(maxWidth: .infinity, minHeight: height, alignment: .topLeading)
            }
            .coordinateSpace(.named(HomeWallGeometry.space))
            .environment(\.homeWallScroll, HomeWallScroll(viewportHeight: height, scrollTo: { key, anchor in
                withAnimation(FlayerMotion.optional(FlayerMotion.quick, reduceMotion: reduceMotion)) { proxy.scrollTo(key, anchor: anchor) }
            }))
            .scrollPosition(Binding(get: { scrollPosition.value }, set: { scrollPosition.value = $0 }))
            .modifier(HomeScrollTracking(update: { isScrolled in
                if scrolled.value != isScrolled { scrolled.value = isScrolled }
            }, offset: { session.ui.homeScrollOffsets[page] = $0 }))
            .onChange(of: page) { scrolled.value = false }
            .task(id: store.hasLoaded) {
                // Back from a title page: the page is where it was left and the poster that opened the title has keyboard focus again.
                // The restore is taken once the wall is there, so a later rebuild of this column (after playback, say) does not run it again.
                guard store.hasLoaded, session.ui.navigation.pendingRestore != nil else { return }
                if let offset = session.ui.homeScrollOffsets[page], offset > 0 { scrollPosition.value.scrollTo(y: offset) }
                // The wall's and the hero's own tasks (they read the key in the same pass) have started by the time this one yields.
                await Task.yield()
                _ = session.ui.navigation.takeRestore()
            }
            .opacity(store.hasLoaded ? 1 : 0)
            .animation(FlayerMotion.optional(FlayerMotion.standard, reduceMotion: reduceMotion), value: store.hasLoaded)
            .animation(FlayerMotion.adaptive(FlayerMotion.standard, reduceMotion: reduceMotion), value: session.openFailure != nil)
            .animation(FlayerMotion.adaptive(FlayerMotion.standard, reduceMotion: reduceMotion), value: session.handoffArrivals.arrivals.isEmpty)
            .task(id: snapshot?.homeScrolled) {
                guard snapshot?.homeScrolled == true else { return }
                try? await Task.sleep(for: .milliseconds(400))
                proxy.scrollTo(Self.wallAnchor, anchor: UnitPoint(x: 0, y: 0.08))
            }
        }
    }

    private static let wallAnchor = "homeWall"

    // MARK: Blocks

    @ViewBuilder private func blocks(model: HomeModel, layout: HomeLayout.Frame, height: CGFloat) -> some View {
        let perform: (HomeTitleAction, HomeTitle) -> Void = { titleActions.perform($0, on: $1) }
        if model.isEmpty && liveRooms.value.isEmpty {
            let available = max(height - FlayerMetrics.homeTopRowHeight - FlayerMetrics.homeBottomInset - FlayerMetrics.homeFirstLaunchLift, 0)
            VStack(spacing: 0) {
                if home.showsOnlineNotice {
                    onlinePosterNotice
                        .padding(.bottom, FlayerMetrics.homeBlockGap)
                }
                HomeFollowUpdatesLive(session: session, layout: layout)
                    .padding(.bottom, followUpdatesCanShow ? FlayerMetrics.homeBlockGap : 0)
                Spacer(minLength: 0)
                HomeFirstLaunch(innerWidth: layout.innerWidth) { $0.run(session: session) }
                Spacer(minLength: 0)
            }
            .frame(minHeight: available)
        } else if route == .recents {
            HomeWallSection(titles: model.allTitles, layout: layout, home: home, perform: perform,
                            openAction: { $0.run(session: session) }, openDetail: { openDetail($0, byClick: $1) }, restoreFocusKey: session.ui.navigation.pendingRestore)
                .id(Self.wallAnchor)
        } else {
            if let hero = model.hero {
                HomeHero(title: hero, art: heroArt.value, continueWatching: model.continueWatching, showsStrip: layout.showsContinueStrip, stripCount: layout.stripCount,
                         stacked: layout.heroStacked, home: home, perform: perform, openDetail: { openDetail($0, byClick: $1) },
                         restoreFocusKey: session.ui.navigation.pendingRestore.flatMap { key in model.wall.contains { $0.key == key } ? nil : key })
            }
            if home.showsOnlineNotice { onlinePosterNotice }
            HomeFollowUpdatesLive(session: session, layout: layout)
            HomeWallSection(titles: model.wall, layout: layout, home: home, perform: perform,
                            openAction: { $0.run(session: session) }, openDetail: { openDetail($0, byClick: $1) }, restoreFocusKey: session.ui.navigation.pendingRestore)
                .id(Self.wallAnchor)
            if !liveRooms.value.isEmpty {
                HomeLiveRooms(rooms: liveRooms.value) { item in session.open(.init(source: .url(item.url))) }
            }
        }
    }

    private var onlinePosterNotice: some View {
        FlayerInlineNotice(text: FlayerOnlinePosterNotice.text, actions: [
            FlayerNoticeAction(title: FL("知道了")) { home.keepOnlineMatching() },
            FlayerNoticeAction(title: FL("关闭联网匹配")) { home.turnOffOnlineMatching() },
        ])
        .transition(FlayerMotion.transition(.fade, reduceMotion: reduceMotion))
    }

    // MARK: Drop target

    /// While something is dragged over the window: an inset dashed accent outline with a faint accent fill, and the line that says
    /// what happens. Never shown otherwise.
    private var dropOverlay: some View {
        let shape = RoundedRectangle(cornerRadius: FlayerMetrics.homeDropRadius, style: .continuous)
        // A veil of the window colour under the accent fill quiets whatever is beneath (a button edge must not peek out beside the label).
        return shape
            .fill(FlayerPalette.Surface.background.opacity(FlayerMetrics.homeDropVeil))
            .overlay(shape.fill(FlayerPalette.accent.opacity(FlayerMetrics.homeDropFill)))
            .overlay(shape.strokeBorder(FlayerPalette.accent, style: StrokeStyle(lineWidth: FlayerMetrics.dropHighlightWidth, dash: FlayerMetrics.dropDash)))
            // The line sits in the middle of the drop area on both axes (this overlay is outside the scroll view, so the scroll offset does
            // not move it), on a small opaque capsule so that it reads over posters.
            .overlay(alignment: .center) {
                Text(FL("松开即可播放")).flayerFont(.sectionTitle).foregroundStyle(FlayerPalette.accent)
                    .padding(.horizontal, FlayerSpace.xl).padding(.vertical, FlayerSpace.md)
                    // One shape for the fill and the hairline, clipped to the capsule: nothing is drawn outside its outline.
                    .background(Capsule().fill(FlayerPalette.Surface.background.opacity(FlayerMetrics.homeDropLabelOpacity))
                        .overlay(Capsule().strokeBorder(FlayerPalette.hairline, lineWidth: FlayerMetrics.outlineWidth)))
                    .clipShape(Capsule())
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .center)
            }
            .padding(FlayerMetrics.homeDropInset)
            .allowsHitTesting(false)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(FL("松开即可播放"))
            .transition(FlayerMotion.transition(.fade, reduceMotion: reduceMotion))
    }

    // MARK: Data

    /// The poster of the hero, for the banner and the colour wash. The previous title's art is cleared first (see `HomeHeroArtFollower`).
    private func followHero() async {
        let animation = FlayerMotion.optional(FlayerMotion.standard, reduceMotion: reduceMotion)
        await HomeHeroArtFollower.follow(hero: store.model.hero, updates: { home.posters.updates(for: $0, pixelWidth: FlayerMetrics.posterPixelWidth) },
                                         art: heroArt, cached: { title in
            HomeArt.cachedHero(title, posters: home.posters)
        }) { next in withAnimation(animation) { heroArt.value = next } }
    }

    /// Recognised live pages from the recent list, newest first, one row per room.
    static func liveRooms(from items: [LibraryItem], detector: LiveSiteRegistry) -> [(LibraryItem, FlayerLivePlatformInfo)] {
        var seen = Set<String>()
        return items.compactMap { item -> (LibraryItem, FlayerLivePlatformInfo)? in
            guard !item.url.isFileURL, let match = detector.detect(item.url), seen.insert(match.normalizedURL.absoluteString).inserted else { return nil }
            return (item, match.platform)
        }.prefix(8).map { $0 }
    }
}

/// The scroll view of one home page. Each page is its own scroll view (its identity is the page), so 首页 and 最近播放 never
/// share an offset: whichever page is opened starts at its own top, never at the place the other one was scrolled to.
struct HomePageScroll<Content: View>: View {
    let page: HomePage
    @ViewBuilder let content: () -> Content

    var body: some View {
        FlayerScrollView(.vertical, showsIndicators: true, content: content)
            .id(page)
    }
}

/// Tells the home screen whether its content has scrolled under the top row: the scroll view reports its own geometry and
/// `HomeLayout.isScrolled` decides from the offset.
private struct HomeScrollTracking: ViewModifier {
    let update: (Bool) -> Void
    /// The offset from the content's rest position, kept per page for the way back from a title page.
    var offset: (CGFloat) -> Void = { _ in }

    func body(content: Content) -> some View {
        content.onScrollGeometryChange(for: Bool.self, of: { geometry in
            HomeLayout.isScrolled(contentOffsetY: geometry.contentOffset.y, topInset: geometry.contentInsets.top)
        }, action: { _, isScrolled in update(isScrolled) })
        .onScrollGeometryChange(for: CGFloat.self, of: { $0.contentOffset.y + $0.contentInsets.top }, action: { _, y in offset(y) })
    }
}
