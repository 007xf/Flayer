import AppKit
import SwiftUI

/// What the page host of the drive browser takes from the home column around it: the layout of the column (the detail page is laid out like a
/// library title's), the page the sidebar shows selected and the way to change it. The top row of the column is drawn by the browser, so that
/// the detail level can replace it with its own (the back pill and the sticky play button).
struct DriveHomeChrome {
    var layout: HomeLayout.Frame
    var page: HomePage
    var selectPage: (HomePage) -> Void
}

/// The detail page of a drive item (drive-browser spec 5): `TitleDetailScreen`'s content - the dark card with poster, texts and buttons, then the
/// episodes or files, the cast and the details - fed by the folder listing through `TitleDetailModel(drive:)`. It is a level of the browser's
/// stack: the back pill returns to the folder. In the page host it sits under the home top row; in the panel host it has its own 52 pt bar.
struct DriveDetailScreen: View {
    let session: FlayerSession
    @ObservedObject var state: NASBrowserState
    let level: DriveDetailLevel
    let host: DriveBrowserHost
    let home: DriveHomeChrome?
    let size: CGSize

    @StateObject private var model: TitleDetailModel
    @StateObject private var sticky = FlayerLocal(false)
    @StateObject private var barWidth = FlayerLocal<CGFloat>(0)
    @StateObject private var expanded: FlayerLocal<Bool>
    @Environment(\.flayerReduceMotion) private var reduceMotion
    @Environment(\.flayerReduceTransparency) private var reduceTransparency
    @Environment(\.flayerSnapshot) private var snapshot
    @Bindable private var store = FlayerPreferencesStore.shared

    private static let scrollSpace = "driveDetailScroll"

    init(session: FlayerSession, state: NASBrowserState, level: DriveDetailLevel, host: DriveBrowserHost, home: DriveHomeChrome?, size: CGSize) {
        self.session = session
        self.state = state
        self.level = level
        self.host = host
        self.home = home
        self.size = size
        let fixture = state.snapshotDetailFixture
        _model = StateObject(wrappedValue: TitleDetailModel(drive: level.binding, fixture: fixture))
        _expanded = StateObject(wrappedValue: FlayerLocal(fixture?.overviewExpanded ?? false))
    }

    private var margin: CGFloat { host == .page ? FlayerMetrics.homeMargin : FlayerSpace.lg }
    private var innerWidth: CGFloat { host == .page ? (home?.layout.innerWidth ?? max(size.width - margin * 2, 1)) : max(size.width - margin * 2, 1) }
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
        var noticeAcknowledged: Bool
    }

    private var loadKey: LoadKey {
        LoadKey(language: FlayerL10n.current.rawValue, matching: store.value.onlinePosterMatching,
                history: store.value.persistHistory, noticeAcknowledged: store.value.onlinePosterNoticeAcknowledged)
    }

    var body: some View {
        ZStack(alignment: .top) {
            if host == .page { wash.animation(FlayerMotion.optional(FlayerMotion.quick, reduceMotion: reduceMotion), value: sticky.value) }
            scroller
            topBar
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

    /// The home page's wash: the backdrop's graded blurred copy at 16 %, fading out downwards (the page host only; the panel has its glass).
    @ViewBuilder private var wash: some View {
        if !reduceTransparency, !sticky.value, let graded = model.graded {
            let fade = LinearGradient(colors: [.black, .clear], startPoint: .top, endPoint: .bottom)
            Image(nsImage: graded.image).resizable().interpolation(.high).aspectRatio(contentMode: .fill)
                .frame(maxWidth: .infinity).frame(height: FlayerMetrics.homeWashHeight).clipped()
                .opacity(FlayerMetrics.homeWashOpacity).mask(fade)
                .ignoresSafeArea(.container, edges: .top)
                .transition(FlayerMotion.transition(.fade, reduceMotion: reduceMotion))
                .allowsHitTesting(false).accessibilityHidden(true)
        }
    }

    private var scroller: some View {
        ScrollViewReader { proxy in
            FlayerScrollView(.vertical, showsIndicators: true) {
                pageContent
                    .padding(.horizontal, margin)
                    .padding(.top, FlayerSpace.xs)
                    .padding(.bottom, host == .page ? FlayerMetrics.homeBottomInset : FlayerSpace.lg)
                    .frame(maxWidth: .infinity, minHeight: max(size.height - FlayerMetrics.homeTopRowHeight, 0), alignment: .topLeading)
            }
            .coordinateSpace(.named(Self.scrollSpace))
            .padding(.top, FlayerMetrics.homeTopRowHeight)
            .clipped()
            .task(id: state.snapshotDetailFixture?.scrolled) {
                guard state.snapshotDetailFixture?.scrolled == true else { return }
                try? await Task.sleep(for: .milliseconds(500))
                if let targetID = state.snapshotDetailFixture?.scrollTargetID {
                    proxy.scrollTo(targetID, anchor: .top)
                } else if let target = model.local.playbackFile?.id {
                    proxy.scrollTo(target, anchor: UnitPoint(x: 0.5, y: 0.2))
                }
            }
        }
        .onKeyPress(keys: [.delete], phases: .down) { press in
            guard press.modifiers.isEmpty else { return .ignored }
            state.closeDetail()
            return .handled
        }
    }

    private var openFailure: FlayerError? { DriveBrowserView.openFailure(session: session, host: host) }

    /// Hide the no-data notice while the open error card already reports a drive body failure (tog:N2).
    static func showsNoDataNotice(driveNoData: Bool, openFailure: FlayerError?) -> Bool {
        driveNoData && openFailure.map(DriveFileBodyFailure.isBodyFailure) != true
    }

    @ViewBuilder private var pageContent: some View {
        VStack(alignment: .leading, spacing: FlayerMetrics.detailSectionGap) {
            if let failure = openFailure { ErrorCard(error: failure, session: session) }
            if DriveFolderNotices.showsOnlineNotice(showsOnlinePosterNotice: store.showsOnlinePosterNotice, persistHistory: store.value.persistHistory) {
                onlinePosterNotice
            }
            if Self.showsNoDataNotice(driveNoData: model.driveNoData, openFailure: openFailure) { noDataNotice }
            TitleDetailCardView(model: model, compact: compact, expanded: expanded.value,
                                toggleExpanded: { withAnimation(FlayerMotion.optional(FlayerMotion.standard, reduceMotion: reduceMotion)) { expanded.value.toggle() } },
                                primary: primary, scrollSpace: Self.scrollSpace, sticky: sticky,
                                play: { TitleDetailOfflinePlay.play($0, model: model, session: session) }, matchPoster: {},
                                presentation: cardPresentation, toolsSession: session)
            LazyVStack(alignment: .leading, spacing: FlayerMetrics.detailSectionGap, pinnedViews: [.sectionHeaders]) {
                TitleDetailSections(model: model, session: session, innerWidth: innerWidth, compact: compact, isOverlay: host == .overlay)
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
                           actions: [FlayerNoticeAction(title: FL("重新读取")) { model.readDriveFrameAgain() },
                                     FlayerNoticeAction(title: FL("仍然播放")) {
                                         if let request = model.local.continueRequest { TitleDetailOfflinePlay.play(request, model: model, session: session) }
                                     }])
    }

    // MARK: Top bar

    @ViewBuilder private var topBar: some View {
        let showsSticky = sticky.value
        let header = Self.headerState(for: model)
        let primary = header.primary
        let stickyTitle = header.stickyTitle
        switch host {
        case .page:
            if let home {
                let bar = HomeTopRow.DetailBar(
                    backTitle: folderTitle, backLabel: FL("返回 \(verbatim: folderTitle)"),
                    back: { withAnimation(FlayerMotion.adaptive(FlayerMotion.standard, reduceMotion: reduceMotion)) { state.closeDetail() } },
                    stickyTitle: showsSticky ? stickyTitle : nil,
                    play: showsSticky ? HomeTopRow.DetailBar.Play(title: primary.title, isEnabled: primary.isEnabled) { playPinned() } : nil)
                HomeTopRow(compact: home.layout.compactTopRow, scrolled: showsSticky || snapshot?.homeScrolled == true, page: home.page, selectPage: home.selectPage,
                           openSearch: { session.ui.overlay = .mediaSearch }, openPalette: { session.ui.overlay = .palette }, openAction: { $0.run(session: session) }, detail: bar)
                    .animation(FlayerMotion.optional(FlayerMotion.quick, reduceMotion: reduceMotion), value: showsSticky)
            }
        case .overlay:
            HStack(spacing: FlayerSpace.md) {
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
                }
                FlayerIconButton(symbol: "xmark", label: FL("关闭", context: "close"), size: FlayerMetrics.rowButton) { session.ui.overlay = .none }
            }
            .padding(.horizontal, margin)
            .frame(height: FlayerMetrics.topBarHeight)
            .frame(maxWidth: .infinity)
            .onGeometryChange(for: CGFloat.self, of: { max($0.size.width - 2 * margin, 0) }, action: { barWidth.value = $0 })
            .background(alignment: .bottom) { if showsSticky { Rectangle().fill(FlayerPalette.hairline).frame(height: FlayerMetrics.outlineWidth) } }
        }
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
