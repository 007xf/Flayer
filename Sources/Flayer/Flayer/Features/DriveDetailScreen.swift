import AppKit
import SwiftUI

/// What the page host of the drive browser takes from the home column around it: the layout of the column, the page the sidebar shows selected
/// and the way to change it. A browser without a window around it draws its own top row from them.
struct DriveHomeChrome {
    var layout: HomeLayout.Frame
    var page: HomePage
    var selectPage: (HomePage) -> Void
}

/// The detail page of a drive item (drive-browser spec 5): `TitleDetailScreen`'s content - the words of the title, then the episodes or
/// files, the cast and the details - fed by the folder listing through `TitleDetailModel(drive:)`. It is a level of the browser's stack:
/// the back button returns to the folder. In the page host the words stand on the ground, which shows the title's own picture, and the back
/// button is in the window's top row; in the panel host the title has its card with the poster, and a 52 pt bar.
struct DriveDetailScreen: View {
    let session: FlayerSession
    @ObservedObject var state: NASBrowserState
    let level: DriveDetailLevel
    let host: DriveBrowserHost
    let home: DriveHomeChrome?
    let size: CGSize
    /// How clear the ground is, for the page underneath: both are asked, and they must not contradict each other.
    var focus: FlayerLocal<RoomFocus>?

    @StateObject private var model: TitleDetailModel
    @StateObject private var sticky = FlayerLocal(false)
    @StateObject private var scrolled = FlayerLocal(false)
    @StateObject private var soft = FlayerLocal(false)
    @StateObject private var scrollPosition = FlayerLocal(ScrollPosition())
    @StateObject private var choice = TitleDetailChoice()
    @StateObject private var barWidth = FlayerLocal<CGFloat>(0)
    @StateObject private var expanded: FlayerLocal<Bool>
    @Environment(\.flayerReduceMotion) private var reduceMotion
    @Environment(\.flayerSnapshot) private var snapshot
    @Bindable private var store = FlayerPreferencesStore.shared

    private static let scrollSpace = "driveDetailScroll"

    init(session: FlayerSession, state: NASBrowserState, level: DriveDetailLevel, host: DriveBrowserHost, home: DriveHomeChrome?, size: CGSize,
         focus: FlayerLocal<RoomFocus>? = nil) {
        self.session = session
        self.state = state
        self.level = level
        self.host = host
        self.home = home
        self.size = size
        self.focus = focus
        let fixture = state.snapshotDetailFixture
        _model = StateObject(wrappedValue: TitleDetailModel(drive: level.binding, fixture: fixture))
        _expanded = StateObject(wrappedValue: FlayerLocal(fixture?.overviewExpanded ?? false))
    }

    private var margin: CGFloat { FlayerSpace.lg }
    private var innerWidth: CGFloat { host == .page ? (home?.layout.innerWidth ?? max(size.width - FlayerMetrics.homeMargin * 2, 1)) : max(size.width - margin * 2, 1) }
    private var compact: Bool { TitleDetailLayout.isCompact(innerWidth: innerWidth) }
    struct HeaderState {
        var presentation: TitleDetailCard.GroupPresentation?
        var primary: TitleDetailCard.Primary
        var stickyTitle: String
        var continueRequest: FlayerOpenRequest?
        var playFromStartRequest: FlayerOpenRequest?
        var targetFile: TitleDetailFile?
    }

    static func headerState(for model: TitleDetailModel) -> HeaderState {
        let hasUnits = !model.local.relatedSeries.isEmpty || !model.local.films.isEmpty
        let targetsClickedFile = TitleDetailCard.driveActiveGroupContainsPlaybackFile(
            local: model.local,
            selectedGroup: model.selectedSeason,
            selectedFilm: model.selectedFilm
        )
        // S5: when the active group contains the clicked file (`local.playbackFile`), keep the drive header
        // and sticky bar identical to a drive page without units (title, play, from start, mark all target it).
        let presentation: TitleDetailCard.GroupPresentation? = (hasUnits && !targetsClickedFile)
            ? TitleDetailCard.presentation(
                local: model.local,
                tmdb: model.tmdb,
                enrichment: model.enrichment,
                seasonData: model.seasonData,
                selectedGroup: model.selectedSeason,
                selectedFilm: model.selectedFilm,
                filmMatch: model.selectedFilmMatch,
                filmDetails: model.selectedFilmDetails,
                relatedDetails: model.relatedDetails,
                relatedEnrichments: model.relatedEnrichments,
                relatedSeasonData: model.relatedSeasonData,
                missing: model.missing,
                drives: model.drives
            )
            : nil
        let primary = presentation?.primary ?? TitleDetailCard.drivePrimary(local: model.local)
        let stickyTitle = TitleDetailCard.stickyTitle(presentation: presentation, local: model.local)
        return HeaderState(
            presentation: presentation,
            primary: primary,
            stickyTitle: stickyTitle,
            continueRequest: presentation?.continueRequest ?? model.local.continueRequest,
            playFromStartRequest: presentation?.playFromStartRequest ?? model.local.playFromStartRequest,
            targetFile: presentation?.targetFile ?? model.local.playbackFile
        )
    }

    private var cardPresentation: TitleDetailCard.GroupPresentation? { Self.headerState(for: model).presentation }

    private var primary: TitleDetailCard.Primary { Self.headerState(for: model).primary }
    private var folderTitle: String { level.binding.folderTitle }

    /// What restarts the lookup: the language and the preferences that decide whether the online service is asked at all.
    private struct LoadKey: Equatable {
        var language: String
        var matching: Bool
        var history: Bool
        var awaitingAnswer: Bool
    }

    private var loadKey: LoadKey {
        LoadKey(language: FlayerL10n.current.rawValue, matching: store.value.allowsOnlinePosterMatching,
                history: store.value.persistHistory, awaitingAnswer: store.value.awaitsOnlinePosterAnswer)
    }

    var body: some View {
        // The page owns `choice`: a closure that holds the page would keep it, its model and all its pictures after it is closed.
        choice.made = { [scrollPosition, reduceMotion] in withAnimation(FlayerMotion.optional(FlayerMotion.standard, reduceMotion: reduceMotion)) { scrollPosition.value.scrollTo(edge: .top) } }
        return Group {
            switch host {
            case .page: roomPage
            case .overlay: ZStack(alignment: .top) { scroller; topBar }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .task(id: loadKey) { await model.run() }
        .onReceive(model.$local) { page in
            guard snapshot == nil, !model.isFixture else { return }
            session.rememberOfflineSeries(page)
        }
        .onChange(of: state.clearedNoDataRevision) { _, _ in
            if state.clearedNoDataEntryID == level.entry.id, model.driveNoData {
                model.readDriveFrameAgain()
            }
        }
        .onChange(of: state.onlineLookupAllowedRevision) { _, _ in
            model.resetDriveRowPicturesForOnlineLookup()
        }
        .onDisappear { model.stop() }
        .background { if browserIsActive { backShortcuts } }
    }

    private var browserIsActive: Bool {
        host == .page ? session.ui.overlay == .none : session.ui.overlay == .nasBrowser
    }

    // MARK: Pieces

    // MARK: The page

    private var isGrounded: Bool {
        TitleDetailLayout.groundsTopBar(scrolled: scrolled.value, sticky: sticky.value, fixtureScrolled: snapshot?.homeScrolled == true)
    }

    private var roomSubject: RoomSubject? {
        Self.subject(id: level.entry.id, query: model.isFixture ? nil : level.binding.query, chosen: model.groundPictures.chosen,
                     still: model.activeSharpBackdrop, poster: model.poster, holdsFrame: model.isFrame(model.activeSharpBackdrop),
                     withoutOnline: model.isOffline, lostPicture: model.lostOnlinePicture)
    }

    /// The title of the drive with the pictures the page has, and nothing before it has one: the film before it stays on the ground until
    /// then. A film or series chosen among the related ones is another title, which has only the page's own pictures.
    /// `lostPicture`: the page had one that may not be shown any more, so it says that it has none.
    static func subject(id: URL, query: DriveLookupQuery?, chosen: String?, still: NSImage?, poster: NSImage?, holdsFrame: Bool = false,
                        withoutOnline: Bool = false, lostPicture: Bool = false) -> RoomSubject? {
        guard still != nil || poster != nil || withoutOnline && lostPicture else { return nil }
        let id = "drive|" + id.absoluteString
        if let chosen { return RoomSubject(id: id + "|" + chosen, source: .pictures(still: still, poster: poster), holdsFrame: holdsFrame, withoutOnline: withoutOnline) }
        return RoomSubject(id: id, source: query.map { .drive($0, still: still, poster: poster) } ?? .pictures(still: still, poster: poster), holdsFrame: holdsFrame,
                           withoutOnline: withoutOnline)
    }

    private var roomFocus: RoomFocus { soft.value || state.snapshotDetailFixture?.scrolled == true ? .soft : .clear }

    private var roomPage: some View {
        ScrollViewReader { proxy in
            RoomPage(page: level.entry.id, focus: roomFocus, subject: roomSubject,
                     scroll: RoomPageScroll(position: Binding(get: { scrollPosition.value }, set: { scrollPosition.value = $0 }), moved: { offset in
                         let moved = HomeLayout.isScrolled(contentOffsetY: offset), out = HomeLayout.isSoft(offset: offset)
                         if scrolled.value != moved { scrolled.value = moved }
                         if soft.value != out { soft.value = out }
                     })) { frame in
                roomContent(frame).padding(.bottom, FlayerMetrics.homeBottomInset)
            }
            .coordinateSpace(.named(Self.scrollSpace))
            .task(id: state.snapshotDetailFixture?.scrolled) { await scrollForSnapshot(proxy, clear: RoomMetrics.pageTop / max(size.height, 1)) }
        }
        .onChange(of: roomFocus, initial: true) { _, new in focus?.value = new }
        .onKeyPress(keys: KeyEquivalent.backspaces, phases: .down) { press in backspace(press) }
        .roomBar(RoomBarItems(page: home?.page ?? .drives, detail: barDetail, scrolled: isGrounded)) {
            if let home {
                HomeTopRow(compact: home.layout.compactTopRow, scrolled: isGrounded, page: home.page, selectPage: home.selectPage,
                           openSearch: { session.ui.overlay = .mediaSearch }, openPalette: { session.ui.overlay = .palette },
                           openAction: { $0.run(session: session) }, detail: barDetail)
                    .animation(FlayerMotion.optional(FlayerMotion.quick, reduceMotion: reduceMotion), value: sticky.value)
            }
        }
    }

    private func roomContent(_ frame: RoomLayout.Frame) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            VStack(alignment: .leading, spacing: FlayerMetrics.detailSectionGap) {
                VStack(alignment: .leading, spacing: FlayerSpace.md) { notices }.frame(maxWidth: RoomMetrics.dialogWidth, alignment: .leading)
                TitleDetailCardView(model: model, compact: compact, expanded: expanded.value, toggleExpanded: toggleOverview,
                                    primary: primary, scrollSpace: Self.scrollSpace, sticky: sticky,
                                    play: { TitleDetailOfflinePlay.play($0, model: model, session: session) }, matchPoster: {},
                                    presentation: cardPresentation, toolsSession: session, style: .room)
            }
            .frame(minHeight: max(frame.heroBottom + RoomMetrics.titlePageDrop - RoomMetrics.pageTop, 0), alignment: .bottomLeading)
            LazyVStack(alignment: .leading, spacing: FlayerMetrics.detailSectionGap) {
                TitleDetailSections(model: model, session: session, innerWidth: frame.innerWidth, compact: compact, page: .room(choice))
            }
            .padding(.top, RoomMetrics.heroShelfGap)
        }
        .animation(FlayerMotion.adaptive(FlayerMotion.standard, reduceMotion: reduceMotion), value: openFailure != nil)
    }

    private var barDetail: HomeTopRow.DetailBar {
        let showsSticky = sticky.value, header = Self.headerState(for: model)
        return HomeTopRow.DetailBar(
            backTitle: folderTitle, backLabel: FL("返回 \(verbatim: folderTitle)"),
            back: { withAnimation(FlayerMotion.adaptive(FlayerMotion.standard, reduceMotion: reduceMotion)) { state.closeDetail() } },
            stickyTitle: showsSticky ? header.stickyTitle : nil,
            play: showsSticky ? HomeTopRow.DetailBar.Play(title: header.primary.title, isEnabled: header.primary.isEnabled) { playPinned() } : nil)
    }

    private func toggleOverview() {
        withAnimation(FlayerMotion.optional(FlayerMotion.standard, reduceMotion: reduceMotion)) { expanded.value.toggle() }
    }

    private func backspace(_ press: KeyPress) -> KeyPress.Result {
        guard press.modifiers.isEmpty else { return .ignored }
        state.closeDetail()
        return .handled
    }

    /// Offscreen pictures only.
    private func scrollForSnapshot(_ proxy: FlayerScrollProxy, clear: CGFloat) async {
        guard state.snapshotDetailFixture?.scrolled == true else { return }
        try? await Task.sleep(for: .milliseconds(500))
        if let targetID = state.snapshotDetailFixture?.scrollTargetID {
            proxy.scrollTo(targetID, anchor: UnitPoint(x: 0.5, y: clear))
        } else if let target = model.local.playbackFile?.id {
            proxy.scrollTo(target, anchor: UnitPoint(x: 0.5, y: 0.2))
        }
    }

    // MARK: The panel

    private var scroller: some View {
        ScrollViewReader { proxy in
            FlayerScrollView(.vertical, showsIndicators: true) {
                pageContent
                    .padding(.horizontal, margin)
                    .padding(.top, FlayerSpace.xs)
                    .padding(.bottom, FlayerSpace.lg)
                    .frame(maxWidth: .infinity, minHeight: max(size.height - FlayerMetrics.homeTopRowHeight, 0), alignment: .topLeading)
            }
            .coordinateSpace(.named(Self.scrollSpace))
            .onScrollGeometryChange(for: Bool.self, of: {
                HomeLayout.isScrolled(contentOffsetY: $0.contentOffset.y, topInset: $0.contentInsets.top)
            }, action: { _, moved in scrolled.value = moved })
            .padding(.top, FlayerMetrics.homeTopRowHeight)
            .clipped()
            .task(id: state.snapshotDetailFixture?.scrolled) { await scrollForSnapshot(proxy, clear: 0) }
        }
        .onKeyPress(keys: KeyEquivalent.backspaces, phases: .down) { press in backspace(press) }
    }

    private var openFailure: FlayerError? { DriveBrowserView.openFailure(session: session, host: host) }

    /// Hide the no-data notice while the open error card already reports a drive body failure (tog:N2).
    static func showsNoDataNotice(driveNoData: Bool, openFailure: FlayerError?) -> Bool {
        driveNoData && openFailure.map(DriveFileBodyFailure.isBodyFailure) != true
    }

    @ViewBuilder private var notices: some View {
        if let failure = openFailure { ErrorCard(error: failure, session: session).frame(maxWidth: host == .page ? RoomMetrics.lineWidth : nil, alignment: .leading) }
        if DriveFolderNotices.showsOnlineNotice(showsOnlinePosterNotice: store.showsOnlinePosterNotice, persistHistory: store.value.persistHistory) {
            onlinePosterNotice
        }
        if Self.showsNoDataNotice(driveNoData: model.driveNoData, openFailure: openFailure) { noDataNotice }
    }

    private var pageContent: some View {
        VStack(alignment: .leading, spacing: FlayerMetrics.detailSectionGap) {
            notices
            TitleDetailCardView(model: model, compact: compact, expanded: expanded.value,
                                toggleExpanded: toggleOverview,
                                primary: primary, scrollSpace: Self.scrollSpace, sticky: sticky,
                                play: { TitleDetailOfflinePlay.play($0, model: model, session: session) }, matchPoster: {},
                                presentation: cardPresentation, toolsSession: session)
            LazyVStack(alignment: .leading, spacing: FlayerMetrics.detailSectionGap, pinnedViews: [.sectionHeaders]) {
                TitleDetailSections(model: model, session: session, innerWidth: innerWidth, compact: compact,
                                    isOverlay: true, overlayScrollSpace: Self.scrollSpace)
            }
        }
        .animation(FlayerMotion.adaptive(FlayerMotion.standard, reduceMotion: reduceMotion), value: openFailure != nil)
    }

    private var onlinePosterNotice: some View {
        FlayerInlineNotice(text: FlayerOnlinePosterNotice.text, actions: [
            FlayerNoticeAction(title: FL("知道了")) {
                store.keepOnlinePosterMatching()
                session.syncDrivePicturePolicy()
            },
            FlayerNoticeAction(title: FL("关闭联网匹配")) {
                store.turnOffOnlinePosterMatching()
                session.syncDrivePicturePolicy()
            },
        ])
        .transition(FlayerMotion.transition(.fade, reduceMotion: reduceMotion))
    }

    /// The drive sent no data for the clicked file (spec 5.3): the notice above the card, both actions at hand, the primary button stays on.
    private var noDataNotice: some View {
        FlayerInlineNotice(text: DriveDetailText.noDataNotice(driveName: level.binding.driveName),
                           actions: [FlayerNoticeAction(title: FL("重新读取"), isPrimary: true) { model.readDriveFrameAgain() },
                                     FlayerNoticeAction(title: FL("仍然播放")) {
                                         if let request = model.local.continueRequest { TitleDetailOfflinePlay.play(request, model: model, session: session) }
                                     }])
    }

    // MARK: Top bar

    private var topBar: some View {
        let showsSticky = sticky.value
        let grounded = isGrounded
        let header = Self.headerState(for: model)
        let primary = header.primary
        let stickyTitle = header.stickyTitle
        return HStack(spacing: FlayerSpace.md) {
            // At most 40 % of the bar: the sticky title and the play button keep the rest. A long folder name is cut in the middle.
            let backPill = FlayerPillButton(title: folderTitle, symbol: "chevron.left", style: .secondary, size: .compact, truncationMode: .middle) { state.closeDetail() }
            Group {
                if barWidth.value > 0 { FlayerWidthCap(cap: barWidth.value * HomeBackBarGeometry.stickyShare) { backPill } } else { backPill }
            }
            .help(folderTitle)
            .accessibilityLabel(FL("返回 \(verbatim: folderTitle)"))
            if showsSticky {
                Text(stickyTitle).flayerFont(.cardTitle).foregroundStyle(FlayerPalette.textPrimary).lineLimit(1).truncationMode(.tail)
            }
            Spacer(minLength: 0)
            if showsSticky {
                FlayerPillButton(title: primary.title, symbol: "play.fill", style: .prominent, size: .compact, isEnabled: primary.isEnabled) { playPinned() }
                    .flayerLayoutProbe("drive.detail.top.play")
            }
            FlayerIconButton(symbol: "xmark", label: FL("关闭", context: "close"), size: FlayerMetrics.rowButton) { session.ui.overlay = .none }
        }
        .padding(.horizontal, margin)
        .frame(height: FlayerMetrics.topBarHeight)
        .frame(maxWidth: .infinity)
        .onGeometryChange(for: CGFloat.self, of: { max($0.size.width - 2 * margin, 0) }, action: { barWidth.value = $0 })
        .background {
            if grounded {
                Color.clear.modifier(HomeMaterial(kind: .topBar))
                    .overlay(FlayerPalette.Surface.background.opacity(FlayerMetrics.homeTopRowScrimOpacity))
                    .clipShape(UnevenRoundedRectangle(topLeadingRadius: FlayerRadius.panel, topTrailingRadius: FlayerRadius.panel,
                                                     style: .continuous))
                    .flayerLayoutProbe("drive.detail.top.ground")
                    .transition(FlayerMotion.transition(.fade, reduceMotion: reduceMotion))
            }
        }
        .overlay(alignment: .bottom) {
            if grounded {
                Rectangle().fill(FlayerPalette.hairline).frame(height: FlayerMetrics.outlineWidth)
                    .transition(FlayerMotion.transition(.fade, reduceMotion: reduceMotion))
            }
        }
        .animation(FlayerMotion.optional(FlayerMotion.quick, reduceMotion: reduceMotion), value: grounded)
    }

    private func playPinned() {
        if let request = Self.headerState(for: model).continueRequest { TitleDetailOfflinePlay.play(request, model: model, session: session) }
    }

    /// ⌘[ and ⌘↑ go up one level, to the folder (spec 1.2). Backspace is handled on the focusable detail content so it never steals from a text field.
    private var backShortcuts: some View {
        Group {
            Button("") { state.closeDetail() }.keyboardShortcut("[", modifiers: .command)
            Button("") { state.closeDetail() }.keyboardShortcut(.upArrow, modifiers: .command)
        }
        .frame(width: 0, height: 0).opacity(0).accessibilityHidden(true)
    }
}
