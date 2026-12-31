import AppKit
import SwiftUI

/// The detail page of one title, shown in the home column in place of the home page (the sidebar and the top row stay). The title's
/// picture is the window's ground; over it stand the title, the facts, the plot and the buttons, and below them where to play it from,
/// the episodes, the related films, the cast and the details. Local content is in the first frame; TMDB data arrives into it without
/// moving the buttons, whose lower edge is fixed.
struct TitleDetailScreen: View {
    let session: FlayerSession
    let title: HomeTitle
    let layout: HomeLayout.Frame
    let height: CGFloat
    let selectPage: (HomePage) -> Void

    @StateObject private var model: TitleDetailModel
    @StateObject private var sticky = FlayerLocal(false)
    @StateObject private var scrolled = FlayerLocal(false)
    @StateObject private var soft = FlayerLocal(false)
    @StateObject private var scrollPosition = FlayerLocal(ScrollPosition())
    @StateObject private var secondClick = TitleDetailSecondClick()
    @StateObject private var choice = TitleDetailChoice()
    @StateObject private var matched = TitleDetailMatchedPicture()
    @StateObject private var expanded: FlayerLocal<Bool>
    /// Observed only for `decisions`: a poster or match chosen for this title restarts the loading.
    @ObservedObject private var posters: FlayerPosterStore
    @Environment(\.flayerReduceMotion) private var reduceMotion
    @Environment(\.flayerSnapshot) private var snapshot
    @Environment(\.titleDetailFixture) private var fixture

    private static let scrollSpace = "titleDetailScroll"

    init(session: FlayerSession, title: HomeTitle, layout: HomeLayout.Frame, height: CGFloat, fixture: TitleDetailFixture?,
         selectPage: @escaping (HomePage) -> Void) {
        self.session = session
        self.title = title
        self.layout = layout
        self.height = height
        self.selectPage = selectPage
        _model = StateObject(wrappedValue: TitleDetailModel(title: title, home: session.home, fixture: fixture))
        _posters = ObservedObject(wrappedValue: session.home.posters)
        _expanded = StateObject(wrappedValue: FlayerLocal(fixture?.overviewExpanded ?? false))
    }

    private var home: FlayerHomeService { session.home }
    private var compact: Bool { TitleDetailLayout.isCompact(innerWidth: layout.innerWidth) }
    private var from: HomePage { session.ui.navigation.pageBehindSettings }

    /// What restarts the loading: the title, the language, the two preferences that decide whether TMDB is asked at all, and a
    /// poster or match chosen by hand for this title (the TMDB match may have changed with it).
    struct LoadKey: Equatable {
        var key: String
        var language: String
        var matching: Bool
        var awaitingAnswer: Bool
        var ownerAllowsLookup = true
        var history: Bool
        var decision: Int
    }

    static func loadKey(for title: HomeTitle, posters: FlayerPosterStore, preferences: FlayerPreferences, ownerAllowsLookup: Bool = true) -> LoadKey {
        LoadKey(key: title.key, language: FlayerL10n.current.rawValue, matching: preferences.allowsOnlinePosterMatching,
                awaitingAnswer: preferences.awaitsOnlinePosterAnswer, ownerAllowsLookup: ownerAllowsLookup,
                history: preferences.persistHistory, decision: posters.decisions[title.key] ?? 0)
    }

    /// The same keyed load for the open library and Cinema file pages.
    struct LoadTask: ViewModifier {
        let model: TitleDetailModel
        let title: HomeTitle
        @ObservedObject var posters: FlayerPosterStore
        let preferences: FlayerPreferences

        func body(content: Content) -> some View {
            content.task(id: TitleDetailScreen.loadKey(for: title, posters: posters, preferences: preferences, ownerAllowsLookup: model.ownerAllowsLookup())) { await model.run() }
        }
    }

    private var cardPresentation: TitleDetailCard.GroupPresentation? { Self.cardPresentation(of: model) }

    private static func cardPresentation(of model: TitleDetailModel) -> TitleDetailCard.GroupPresentation? {
        guard model.drive == nil else { return nil }
        return TitleDetailCard.presentation(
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
    }

    private var primary: TitleDetailCard.Primary {
        cardPresentation?.primary ?? TitleDetailCard.primary(local: model.local, missing: model.missing)
    }

    private var canAddToSeries: Bool {
        !model.isFixture && HomeTitleActions.canAddToSeries(title, home: home)
    }

    /// The tile is locked: a poster the user chose, or a hand match of the title or one of its units (0.7.0).
    private var tileLocked: Bool {
        title.isUserLocked || home.posters.cachedUpdate(for: title, pixelWidth: FlayerMetrics.posterPixelWidth)?.source == .user
    }

    var body: some View {
        // The page owns both objects: a closure that calls a method of the page would keep it, its model and all its pictures after it is closed.
        secondClick.play = { [model, session] in Self.playShown(model: model, session: session) }
        choice.made = { [secondClick, scrollPosition, reduceMotion] in
            // Another film was chosen among the related ones: its words and its picture are at the head of the page. A mouse click may be the
            // first half of a double-click, whose second half plays the film although its poster is no longer under the pointer.
            secondClick.arm(by: NSApp.currentEvent)
            withAnimation(FlayerMotion.optional(FlayerMotion.standard, reduceMotion: reduceMotion)) { scrollPosition.value.scrollTo(edge: .top) }
        }
        return scroller
        .overlay { TitleDetailSecondClickCatcher(click: secondClick).accessibilityHidden(true) }
        .roomBar(RoomBarItems(page: from, detail: barDetail, scrolled: isScrolled, titleKey: title.key)) { standaloneRow }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .modifier(LoadTask(model: model, title: title, posters: posters, preferences: home.preferences.value))
        .onReceive(model.$local) { page in
            guard snapshot == nil, !model.isFixture else { return }
            session.rememberOfflineSeries(page)
        }
        .onDisappear { model.stop() }
        // A merged-back unit's page was replaced by this one: the season it was is selected once the page has it. Read after the page
        // changed (not from the publisher, which fires before the new value is stored).
        .onChange(of: pendingSeasonID, initial: true) { _, id in applyPendingSeason(id) }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            Task { await model.refreshMissing() }
        }
    }

    // MARK: Pieces

    /// What the ground shows: the picture of the film, the related series or the part that is chosen, else that of the title. The ground
    /// stays as it is (nil) until the chosen one's own picture is there; one that has none shows the title it belongs to, under the
    /// title's name. Until the page has a picture of the title, and while it still has the one of another match, the one the wall has.
    private var roomSubject: RoomSubject? {
        let own = model.groundPictures, wall = RoomSubject(id: title.key, source: .title(title), withoutOnline: model.isOffline)
        let large = own.chosen == nil ? own.still : model.tmdbBackdrop ?? model.backdrop
        let isOld = matched.isOld(large, version: session.ui.stage.provider?.stillVersion(of: wall))
        guard own.isEmpty else {
            if own.chosen == nil, isOld { return wall }
            return RoomSubject(id: own.chosen.map { title.key + "|" + $0 } ?? title.key, source: .pictures(still: own.still, poster: own.poster),
                               holdsFrame: model.isFrame(own.still), withoutOnline: model.isOffline)
        }
        if own.chosen != nil, own.mayCome { return nil }
        guard own.chosen != nil, !isOld, let still = large ?? model.poster else { return wall }
        return RoomSubject(id: title.key, source: .pictures(still: still, poster: model.poster), holdsFrame: large == nil || model.isFrame(still),
                           withoutOnline: model.isOffline)
    }

    /// The ground is out of focus while the page is read further down, and clear again at its head.
    private var focus: RoomFocus { soft.value || fixture?.scrolled == true ? .soft : .clear }

    private var isScrolled: Bool {
        TitleDetailLayout.groundsTopBar(scrolled: scrolled.value, sticky: sticky.value, fixtureScrolled: snapshot?.homeScrolled == true)
    }

    private var scroller: some View {
        ScrollViewReader { proxy in
            RoomPage(page: title.key, focus: focus, subject: roomSubject, scroll: RoomPageScroll(
                position: Binding(get: { scrollPosition.value }, set: { scrollPosition.value = $0 }), moved: { offset in
                    let moved = HomeLayout.isScrolled(contentOffsetY: offset), out = HomeLayout.isSoft(offset: offset)
                    if scrolled.value != moved { scrolled.value = moved }
                    if soft.value != out { soft.value = out }
                })) { frame in
                pageContent(frame).padding(.bottom, FlayerMetrics.homeBottomInset)
            }
            .coordinateSpace(.named(Self.scrollSpace))
            .task(id: fixture?.scrolled) {
                guard fixture?.scrolled == true else { return }
                try? await Task.sleep(for: .milliseconds(500))
                // Snapshots only: the list is brought up under the top row, so that the sticky title and button show.
                if let target = model.local.nextUp?.id ?? model.local.files.first?.id { proxy.scrollTo(target, anchor: UnitPoint(x: 0.5, y: 0.2)) }
            }
        }
    }

    @ViewBuilder private func pageContent(_ frame: RoomLayout.Frame) -> some View {
        let pres = cardPresentation
        let standaloneFilmMenu = !model.isFixture && model.drive == nil && title.kind == .film
        let isLocked = tileLocked
        // The head is not lazy: its button row reports where it is, which decides the sticky title and button of the top row.
        VStack(alignment: .leading, spacing: 0) {
            VStack(alignment: .leading, spacing: FlayerMetrics.detailSectionGap) {
                RoomOpenFailure(session: session)
                TitleDetailCardView(model: model, compact: compact, expanded: expanded.value,
                                    toggleExpanded: { withAnimation(FlayerMotion.optional(FlayerMotion.standard, reduceMotion: reduceMotion)) { expanded.value.toggle() } },
                                    primary: primary, scrollSpace: Self.scrollSpace, sticky: sticky,
                                    play: { TitleDetailOfflinePlay.play($0, model: model, session: session) },
                                    matchPoster: { HomeTitleActions(session: session).perform(.matchPoster, on: title) },
                                    presentation: pres,
                                    matchFilm: {
                                        if let film = model.selectedFilm {
                                            TitleDetailFilmActions.presentMatch(for: film, model: model, session: session)
                                        }
                                    },
                                    matchRelated: { unitKey in
                                        presentRelatedSeriesMatch(for: unitKey)
                                    },
                                    openRelatedStandalone: { unitKey in
                                        openRelatedStandalonePage(for: unitKey)
                                    },
                                    addToSeries: canAddToSeries ? { HomeTitleActions(session: session).perform(.addToSeries, on: title) } : nil,
                                    tileLocked: tileLocked,
                                    posterAction: { performPosterAction($0) }, toolsSession: session, style: .room,
                                    titleMenu: standaloneFilmMenu ? HomeTitleAction.groups(for: title, isLocked: isLocked, canAddToSeries: canAddToSeries) : nil,
                                    titleAction: { HomeTitleActions(session: session).perform($0, on: title) })
            }
            .frame(minHeight: max(frame.heroBottom + RoomMetrics.titlePageDrop - RoomMetrics.pageTop, 0), alignment: .bottomLeading)
            LazyVStack(alignment: .leading, spacing: FlayerMetrics.detailSectionGap) {
                TitleDetailSections(model: model, session: session, innerWidth: frame.innerWidth, compact: compact, page: .room(choice))
            }
            .padding(.top, RoomMetrics.heroShelfGap)
        }
    }

    /// Plays what the page is about now, as its first button does.
    private static func playShown(model: TitleDetailModel, session: FlayerSession) {
        // Read when it is pressed: the caller keeps this closure while the page goes on loading.
        let shown = cardPresentation(of: model), primary = shown?.primary ?? TitleDetailCard.primary(local: model.local, missing: model.missing)
        guard primary.isEnabled, let request = shown?.continueRequest ?? model.local.continueRequest else { return }
        TitleDetailOfflinePlay.play(request, model: model, session: session)
    }

    /// The back button, and once the buttons of the page have scrolled away its title and a play button.
    private var barDetail: HomeTopRow.DetailBar {
        let showsSticky = sticky.value
        let pres = cardPresentation
        let primary = pres?.primary ?? self.primary
        let backLabels = TitleDetailBackLabel.labels(from: from)
        return HomeTopRow.DetailBar(
            backTitle: backLabels.title,
            backLabel: backLabels.label,
            back: { withAnimation(FlayerMotion.adaptive(FlayerMotion.page, reduceMotion: reduceMotion)) { _ = session.ui.navigation.back() } },
            stickyTitle: showsSticky ? TitleDetailCard.stickyTitle(presentation: pres, local: model.local) : nil,
            play: showsSticky ? HomeTopRow.DetailBar.Play(title: primary.title, isEnabled: primary.isEnabled) { Self.playShown(model: model, session: session) } : nil)
    }

    /// The page without a window around it.
    private var standaloneRow: some View {
        HomeTopRow(compact: layout.compactTopRow, scrolled: isScrolled, page: from, selectPage: selectPage,
                   openSearch: { session.ui.overlay = .mediaSearch }, openPalette: { session.ui.overlay = .palette },
                   openAction: { $0.run(session: session) }, detail: barDetail)
            .animation(FlayerMotion.optional(FlayerMotion.quick, reduceMotion: reduceMotion), value: sticky.value)
    }

    // MARK: Poster menu

    private func performPosterAction(_ action: TitleDetailPosterMenu.Action) {
        let onUnitPage = model.local.splitUnitScope != nil
        switch action {
        case .play, .playFromStart:
            break   // the card plays these itself
        case .matchPoster:
            if onUnitPage { presentUnitMatch(for: model) } else { HomeTitleActions(session: session).perform(.matchPoster, on: title) }
        case .matchSeason:
            presentUnitMatch(for: model)
        case .matchRelated:
            if let key = cardPresentation?.relatedUnitKey { presentRelatedSeriesMatch(for: key) }
        case .matchFilm:
            if let film = model.selectedFilm { TitleDetailFilmActions.presentMatch(for: film, model: model, session: session) }
        case .chooseImage:
            HomeTitleActions(session: session).perform(.chooseImage, on: title)
        case .restoreAutomatic:
            if onUnitPage { restoreUnit() } else { HomeTitleActions(session: session).perform(.restoreAutomatic, on: title) }
        case .restoreSeason:
            restoreUnit()
        case .addToSeries:
            HomeTitleActions(session: session).perform(.addToSeries, on: title)
        }
    }

    /// `匹配本季…` (a folder season N, a split unit's related group) and `匹配海报…` on a split unit's own page: the season-scoped dialog.
    @discardableResult
    func presentUnitMatch(for model: TitleDetailModel) -> Task<Void, Never>? {
        guard !model.isFixture, let context = model.unitMatchContext() else { return nil }
        let isUnitPage = model.local.splitUnitScope != nil
        let unitKey = title.key
        return Task { @MainActor in
            await HomeMatchDialog.presentForUnit(home: session.home, context: context, isUnitPage: isUnitPage,
                                                 window: NSApp.keyWindow ?? NSApp.mainWindow,
                                                 chooseImage: isUnitPage ? { performPosterAction(.chooseImage) } : nil,
                                                 openSettings: { session.onShowSettings?(.general) }) { candidate, isAnchor in
                guard session.home.preferences.value.persistHistory else { return .failure(.historyOff) }
                // The unit's page may vanish from the library while the choice is written: the home page must not take that for a stale page.
                if isUnitPage { session.ui.navigation.beginReplacingTitle() }
                let result = await model.matchSelectedUnit(candidate, isAnchorCandidate: isAnchor)
                switch result {
                case .failure(let error):
                    session.ui.navigation.endReplacingTitle()
                    return .failure(error)
                case .success(let outcome):
                    if isUnitPage { await leaveUnitPage(unitKey: unitKey, after: outcome) }
                    return .success(())
                }
            }
        }
    }

    /// `恢复本季自动识别`: gives the unit's hand match up. On a split unit's own page the unit goes back into its anchor.
    private func restoreUnit() {
        guard !model.isFixture, session.home.preferences.value.persistHistory else { return }
        let isUnitPage = model.local.splitUnitScope != nil
        let unitKey = title.key
        Task { @MainActor in
            if isUnitPage { session.ui.navigation.beginReplacingTitle() }
            switch await model.restoreSelectedUnit() {
            case .failure(let error):
                session.ui.navigation.endReplacingTitle()
                session.ui.showOSD(error.message, symbol: "exclamationmark.triangle")
            case .success(let outcome): if isUnitPage { await leaveUnitPage(unitKey: unitKey, after: outcome) }
            }
        }
    }

    /// A split unit's own page is gone once the unit is merged back: the anchor's page takes its place on the navigation stack with the
    /// unit's season selected (the back pill still returns to where the user came from). A unit that stays split keeps its page.
    private func leaveUnitPage(unitKey: String, after outcome: UnitMatchOutcome) async {
        guard case .mergedIntoAnchor(let anchorKey, let season) = outcome else {
            session.ui.navigation.endReplacingTitle()   // the unit stays split: its page stays
            return
        }
        if session.home.model.model.title(forKey: anchorKey) == nil { await session.home.model.refreshAndWait() }
        withAnimation(FlayerMotion.adaptive(FlayerMotion.standard, reduceMotion: reduceMotion)) {
            if session.home.model.model.title(forKey: anchorKey) != nil {
                session.ui.navigation.replaceTitle(ifShowing: unitKey, with: anchorKey, selectingSeason: season)
            } else {
                // The anchor is not there to open: back to where the unit's page was opened from, if that page is still the one shown.
                let showsUnit = session.ui.navigation.routeBehindSettings.titleKey == unitKey
                session.ui.navigation.endReplacingTitle()
                if showsUnit { _ = session.ui.navigation.back() }
            }
        }
    }

    /// The group the pending season request of this page names, once the page has it.
    private var pendingSeasonID: TitleDetailSeason.ID? {
        guard let pending = session.ui.navigation.pendingSeason, pending.key == title.key else { return nil }
        return TitleDetailModel.seasonID(forFolderSeason: pending.season, in: model.local)
    }

    private func applyPendingSeason(_ id: TitleDetailSeason.ID?) {
        guard let id else { return }
        _ = session.ui.navigation.takePendingSeason(for: title.key)
        model.select(season: id)
    }

    private func presentRelatedSeriesMatch(for unitKey: String) {
        guard !model.isFixture, let group = model.local.relatedGroup(for: unitKey) else { return }
        Task { @MainActor in
            await HomeMatchDialog.presentForSeries(
                home: session.home,
                initialTitle: group.folderName,
                year: nil,
                suggestedCandidates: group.suggestedCandidates,
                window: NSApp.keyWindow ?? NSApp.mainWindow,
                openSettings: { session.onShowSettings?(.general) }
            ) { candidate in
                guard session.home.preferences.value.persistHistory else { return .failure(.historyOff) }
                let ok = await model.chooseRelatedSeriesMatch(candidate, forUnitKey: unitKey)
                return ok ? .success(()) : .failure(.saveFailed)
            }
        }
    }

    private func openRelatedStandalonePage(for unitKey: String) {
        guard !model.isFixture, let group = model.local.relatedGroup(for: unitKey) else { return }
        if let existing = session.home.model.model.title(forKey: group.compositeKey) {
            withAnimation(FlayerMotion.adaptive(FlayerMotion.standard, reduceMotion: reduceMotion)) {
                session.ui.navigation.openTitle(key: existing.key)
            }
            return
        }
        guard !group.episodes.isEmpty else { return }
        let items: [HomeItem] = group.episodes.map { ep in
            HomeItem(
                id: ep.id,
                url: ep.url,
                title: ep.title,
                season: ep.season,
                episode: ep.episode,
                duration: ep.duration,
                resumePosition: ep.resumePosition,
                watched: ep.watched,
                lastPlayed: ep.lastPlayed ?? .distantPast
            )
        }
        let resume = items.first(where: \.isResumable) ?? items.first(where: { !$0.watched }) ?? items[0]
        let displayTitle = group.displayTitle(
            parentTitle: model.tmdb?.title ?? model.local.displayTitle,
            tmdbTitle: model.relatedDetails[unitKey]?.title
        )
        let year = TitleDetailFormat.year(of: model.relatedDetails[unitKey]?.releaseDate) ?? group.matchedYear
        let standalone = HomeTitle(
            key: group.compositeKey,
            memberKeys: [group.compositeKey],
            displayTitle: displayTitle,
            kind: .series,
            guess: .series,
            year: year,
            items: items,
            resumeItem: resume,
            lastPlayed: items.map(\.lastPlayed).max() ?? .distantPast,
            progress: (resume.isResumable && resume.duration > 0) ? min(resume.resumePosition / resume.duration, 1) : (items.allSatisfy(\.watched) ? 1 : 0),
            isFinished: !items.contains(where: \.isResumable) && items.allSatisfy(\.watched),
            isUnfinished: items.contains(where: \.isResumable),
            remainingSeconds: (resume.isResumable && resume.duration > 0) ? max(resume.duration - resume.resumePosition, 0) : nil,
            caption: .episodeCount(items.count),
            canReveal: items.first?.url.isFileURL == true
        )
        withAnimation(FlayerMotion.adaptive(FlayerMotion.standard, reduceMotion: reduceMotion)) {
            session.ui.navigation.openStandaloneTitle(standalone)
        }
    }
}

/// Shared helper to open the film match sheet (`匹配…`) for a film inside a series' `剧场版` group.
@MainActor
enum TitleDetailFilmActions {
    /// Initial query for `匹配…` on a member film: for a matched film, its matched TMDB title;
    /// for an unmatched folder film unit, the unit folder name (UI spec §3);
    /// for other unmatched films, only the series' TMDB title (never text parsed from a raw filename).
    static func initialMatchTitle(for film: TitleDetailMemberFilm, model: TitleDetailModel) -> String {
        if let match = model.filmMatches[film.id] {
            if let t = model.filmDetails[match.tmdbMovieID]?.title, !t.isEmpty { return t }
            if let t = match.candidate?.title, !t.isEmpty { return t }
        }
        if let tvID = film.lockedTMDBTVSeriesID {
            if let t = model.filmTVDetails[tvID]?.title, !t.isEmpty { return t }
            if let t = film.matchedTitle, !t.isEmpty { return t }
        }
        if let folder = film.unitFolderName?.trimmingCharacters(in: .whitespacesAndNewlines), !folder.isEmpty {
            return folder
        }
        return model.tmdb?.title?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty ?? ""
    }

    /// Initial year for `匹配…` on a member film: only a year from a stored TMDB match
    /// (loaded movie details, matched candidate, or stored `artwork.matched_year`), never a year parsed from a filename.
    static func initialMatchYear(for film: TitleDetailMemberFilm, model: TitleDetailModel) -> Int? {
        if let match = model.filmMatches[film.id] {
            if let year = TitleDetailFormat.year(of: model.filmDetails[match.tmdbMovieID]?.releaseDate) { return year }
            if let year = TitleDetailFormat.year(of: match.candidate?.releaseDate) { return year }
        }
        if film.lockedTMDBMovieID != nil {
            return film.matchedYear
        }
        return nil
    }

    static func presentMatch(for film: TitleDetailMemberFilm, model: TitleDetailModel, session: FlayerSession) {
        let initialTitle = initialMatchTitle(for: film, model: model)
        let year = initialMatchYear(for: film, model: model)
        Task { @MainActor in
            await HomeMatchDialog.presentForFilm(
                home: session.home,
                initialTitle: initialTitle,
                year: year,
                suggestedCandidates: film.suggestedCandidates,
                window: NSApp.keyWindow ?? NSApp.mainWindow,
                openSettings: { session.onShowSettings?(.general) }
            ) { candidate in
                guard session.home.preferences.value.persistHistory else { return .failure(.historyOff) }
                let ok = await model.chooseFilmMatch(candidate, for: film)
                return ok ? .success(()) : .failure(.saveFailed)
            }
        }
    }
}

private extension String {
    var nilIfEmpty: String? { isEmpty ? nil : self }
}

// MARK: - Header card

private struct TitleDetailMenuReceiptKey: EnvironmentKey {
    static let defaultValue: (@MainActor ([[HomeMenuAnchor.MenuItem]]) -> Void)? = nil
}

extension EnvironmentValues {
    /// Takes the menu the menu key would open in place of AppKit, whose open menu runs a loop of its own that no test can leave.
    var titleDetailMenuReceipt: (@MainActor ([[HomeMenuAnchor.MenuItem]]) -> Void)? {
        get { self[TitleDetailMenuReceiptKey.self] }
        set { self[TitleDetailMenuReceiptKey.self] = newValue }
    }
}

/// The words and the buttons of a title: on the title page straight on the window's ground (`.room`), in the drive browser still as the
/// dark-locked card with the picture on the right and the poster on the left.
struct TitleDetailCardView: View {
    enum Style { case card, room }

    @ObservedObject var model: TitleDetailModel
    let compact: Bool
    let expanded: Bool
    let toggleExpanded: () -> Void
    let primary: TitleDetailCard.Primary
    let scrollSpace: String
    let sticky: FlayerLocal<Bool>
    let play: (FlayerOpenRequest) -> Void
    let matchPoster: () -> Void
    var presentation: TitleDetailCard.GroupPresentation? = nil
    var matchFilm: (() -> Void)? = nil
    var matchRelated: ((String) -> Void)? = nil
    var openRelatedStandalone: ((String) -> Void)? = nil
    var addToSeries: (() -> Void)? = nil
    /// The tile is locked by the user (an image or a hand match): the poster menu offers 恢复自动海报.
    var tileLocked = false
    /// Runs a poster menu item other than the two play ones (the card plays those itself). Nil on pages that have no such items.
    var posterAction: ((TitleDetailPosterMenu.Action) -> Void)? = nil
    /// The session the "…" menu works on (the offline prefetch popover and the episode patterns window). Nil: the card has no such menu.
    var toolsSession: FlayerSession? = nil
    var style: Style = .card
    /// The right-click menu of a standalone film (`.room`): what its tile on the wall offers. Nil: the poster menu of the page.
    var titleMenu: [[HomeTitleAction]]? = nil
    var titleAction: (HomeTitleAction) -> Void = { _ in }

    @FocusState private var focus: Focus?
    @Bindable private var preferences = FlayerPreferencesStore.shared
    @Environment(\.titleDetailMenuReceipt) private var menuReceipt
    @Environment(\.flayerTextScale) private var textScale
    @Environment(\.flayerReduceMotion) private var reduceMotion
    private enum Focus { case primary }
    @StateObject private var anchor = HomeMenuAnchor()

    private var local: TitleDetailLocal { model.local }
    private var tmdb: TMDBTitleDetails? { model.tmdb }

    private var posterImage: NSImage? {
        if let presentation {
            if presentation.usesFilmPlaceholderWhenNoPoster {
                return model.selectedFilm.flatMap { model.filmPosterImage(for: $0) }
            }
            if presentation.usesOwnPosterOnly {
                if let remote = presentation.posterTMDB, let image = model.images[remote] {
                    return image
                }
                if let key = presentation.relatedPosterKey, let localPoster = model.relatedLocalPosters[key] {
                    return localPoster
                }
                return nil
            }
            if let remote = presentation.posterTMDB, let image = model.images[remote] {
                return image
            }
        }
        return model.poster ?? model.backdrop
    }

    /// What the header's primary button, 从头播放 and the poster play: one function (UI spec 3).
    private var resumeTarget: TitleDetailCard.ResumeTarget {
        TitleDetailCard.resumeTarget(local: local, presentation: presentation, primary: primary, isDrive: model.drive != nil,
                                     selectedGroup: model.selectedSeason, selectedFilm: model.selectedFilm)
    }

    /// The one play function of the card: the header's buttons, the poster and the poster's menu all play through it.
    private func playTarget(_ kind: TitleDetailCard.ResumeTarget.Play) {
        if let request = resumeTarget.request(kind) { play(request) }
    }

    private var posterMenu: [[TitleDetailPosterMenu.Item]] {
        // Observe preferences so toggling persistHistory redraws the menu's artwork items at once.
        let _ = preferences.value.persistHistory
        return TitleDetailPosterMenu.groups(TitleDetailPosterMenu.facts(model: model, presentation: presentation, primary: primary, tileLocked: tileLocked,
                                                                        canAddToSeries: addToSeries != nil))
    }

    private func runPosterMenu(_ action: TitleDetailPosterMenu.Action) {
        switch action {
        case .play: playTarget(.resume)
        case .playFromStart: playTarget(.fromStart)
        default: posterAction?(action)
        }
    }

    /// The poster is a button with a menu (UI spec 3).
    private func poster(name: String) -> some View {
        TitleDetailPosterView(image: posterImage, width: TitleDetailLayout.posterWidth(compact: compact), target: resumeTarget,
                              pageTitle: name, groups: posterMenu, play: { playTarget($0) }) { runPosterMenu($0) }
    }

    private var eyebrow: String {
        presentation?.eyebrow
            ?? model.drive.map { TitleDetailCard.driveEyebrow(driveName: $0.driveName, local: local, tmdb: tmdb) }
            ?? TitleDetailCard.eyebrow(local: local, tmdb: tmdb)
    }

    private var name: String {
        presentation?.fullTitle ?? (tmdb?.title?.isEmpty == false ? tmdb?.title ?? local.displayTitle : local.displayTitle)
    }

    private var metaLine: String {
        presentation?.metaLine ?? model.drive?.metaLine ?? TitleDetailCard.metaLine(local: local, tmdb: tmdb, drives: model.drives)
    }

    private var overviewArea: TitleDetailCard.OverviewArea {
        presentation?.overviewArea ?? (model.enrichment.map(TitleDetailCard.overviewArea) ?? .none)
    }

    private var resume: TitleDetailCard.Resume? { presentation != nil ? presentation?.resume : TitleDetailCard.resume(local: local) }

    var body: some View {
        if style == .room { room } else { card }
    }

    // MARK: On the ground

    private var room: some View {
        let label = presentation?.accessibilityLabel ?? (eyebrow.isEmpty ? name : name + ", " + eyebrow)
        return RoomHero(title: name, meta: [eyebrow, metaLine].filter { !$0.isEmpty }.joined(separator: " · "), progress: resume?.fraction,
                        remaining: resume?.caption, isLarge: true, detail: AnyView(roomDetail)) { roomButtons }
            .contentShape(Rectangle())
            .background(HomeMenuAnchorView(anchor: anchor))
            // Whichever button of the group has the keyboard: ⌘Return starts again, the menu key opens what a right click opens.
            .onKeyPress(keys: [.return], phases: .down) { press in
                guard press.modifiers.contains(.command), resumeTarget.isEnabled else { return .ignored }
                playTarget(resumeTarget.commandReturn)
                return .handled
            }
            .onKeyPress(keys: [KeyEquivalent(Character(UnicodeScalar(NSMenuFunctionKey)!))]) { _ in
                popUpMenu(menuSections)
                return .handled
            }
            .contextMenu {
                if let titleMenu {
                    HomeTitleMenu(groups: titleMenu, perform: titleAction)
                } else {
                    ForEach(Array(posterMenu.enumerated()), id: \.offset) { index, group in
                        if index > 0 { Divider() }
                        ForEach(group, id: \.action) { item in Button(item.title) { runPosterMenu(item.action) }.disabled(!item.isEnabled) }
                    }
                }
            }
            .accessibilityLabel(label)
            .modifier(MatchRelatedAction(presentation: presentation, match: matchRelated))
            .task { if primary.isEnabled { focus = .primary } }
    }

    /// The menu key's copy of the right-click menu.
    private var menuSections: [[HomeMenuAnchor.MenuItem]] {
        if let titleMenu { return titleMenu.map { group in group.map { action in HomeMenuAnchor.MenuItem(title: action.title, run: { titleAction(action) }) } } }
        return posterMenu.map { group in group.map { item in HomeMenuAnchor.MenuItem(title: item.title, isEnabled: item.isEnabled, run: { runPosterMenu(item.action) }) } }
    }

    private func popUpMenu(_ sections: [[HomeMenuAnchor.MenuItem]]) {
        if let menuReceipt { menuReceipt(sections) } else { anchor.popUp(sections: sections) }
    }

    /// Between the facts and the progress line: the link to a related series' own page, a file that is gone, the plot or what stands in
    /// its place, and where the shown facts come from.
    private var roomDetail: some View {
        VStack(alignment: .leading, spacing: FlayerSpace.sm) {
            if presentation?.openStandaloneTitle != nil { standaloneLink }
            if let sidecars = model.drive?.sidecarLine {
                Text(sidecars).flayerFont(.roomCaption).foregroundStyle(FlayerPalette.textSecondary).lineLimit(1).truncationMode(.middle)
            }
            if primary.fileIsMissing { TitleDetailMissingNote() }
            overviewArea(overviewArea)
            ForEach([presentation?.fallbackChip, model.enrichment.flatMap(TitleDetailCard.freshnessChip)].compactMap { $0 }, id: \.self) { line in
                Label { Text(line).fixedSize(horizontal: false, vertical: true) } icon: { Image(systemName: "info.circle").accessibilityHidden(true) }
                    .flayerFont(.roomCaption).foregroundStyle(FlayerPalette.textSecondary)
            }
        }
        // With nothing to say it takes no room; the gap above it is then the progress line's own.
        .padding(.top, hasRoomDetail ? RoomMetrics.heroOverviewTop : 0)
    }

    private var hasRoomDetail: Bool {
        presentation?.openStandaloneTitle != nil || model.drive?.sidecarLine != nil || primary.fileIsMissing || overviewArea != .none
            || presentation?.fallbackChip != nil || model.enrichment.flatMap(TitleDetailCard.freshnessChip) != nil
    }

    /// 继续播放, 从头播放, and 更多 with everything a right click on the title offers besides playing, and the tools of the title.
    @ViewBuilder private var roomButtons: some View {
        let target = resumeTarget
        FlayerPillButton(title: primary.title, symbol: primary.symbol, style: .prominent, size: .hero, isEnabled: primary.isEnabled) { playTarget(.resume) }
            .roomKeyStop(isEnabled: primary.isEnabled) { playTarget(.resume) }
            .focused($focus, equals: .primary)
            .accessibilityLabel(target.primaryLabel)
            .flayerLayoutProbe("detail.hero.play")
            .onGeometryChange(for: Bool.self, of: { TitleDetailLayout.showsStickyPlay(buttonsBottom: $0.frame(in: .named(scrollSpace)).maxY) },
                              action: { if sticky.value != $0 { sticky.value = $0 } })
        if primary.showsFromStart {
            FlayerPillButton(title: TitleDetailText.playFromStart, size: .hero, isEnabled: primary.isEnabled) { playTarget(.fromStart) }
                .roomKeyStop(isEnabled: primary.isEnabled) { playTarget(.fromStart) }
                .accessibilityLabel(target.fromStartLabel)
                .flayerLayoutProbe("detail.hero.fromStart")
        }
        if let drive = model.drive { driveMark(drive, file: target.targetFile) }
        let artwork = posterMenu.dropFirst().map { group in
            group.map { item in HomeMenuAnchor.MenuItem(title: item.title, isEnabled: item.isEnabled, run: { runPosterMenu(item.action) }) }
        }
        if let toolsSession, !artwork.isEmpty || !toolItems.isEmpty {
            TitleDetailMoreButton(session: toolsSession, items: toolItems, local: local, target: target.targetFile, group: model.selectedSeason,
                                  sections: Array(artwork), size: RoomMetrics.heroButton)
                .flayerLayoutProbe("detail.hero.more")
        }
    }

    /// 标记为已看 or 标记为未看 for the file the page is at: a drive item has no other place for it when it is a single film.
    private func driveMark(_ drive: DriveDetailBinding, file: TitleDetailFile?) -> some View {
        // Observe preferences so toggling persistHistory redraws the button at once.
        let _ = preferences.value.persistHistory
        let watched = TitleDetailCard.isHeaderWatched(file: file), mark = DriveDetailText.markButton(watched: watched), historyOn = drive.historyOn()
        return FlayerPillButton(title: mark.title, symbol: mark.symbol, size: .hero, isEnabled: historyOn && file != nil) {
            if let file { drive.setWatched(file, !watched) }
        }
        .help(historyOn ? "" : DriveDetailText.historyOffHelp)
        .flayerLayoutProbe("detail.hero.mark")
    }

    @ViewBuilder private var standaloneLink: some View {
        if let openTitle = presentation?.openStandaloneTitle, let unitKey = presentation?.relatedUnitKey, openRelatedStandalone != nil {
            Button(action: { openRelatedStandalone?(unitKey) }) {
                HStack(spacing: FlayerSpace.xxs) {
                    Text(openTitle).flayerFont(.body, emphasized: true).foregroundStyle(FlayerPalette.textPrimary).underline()
                    Image(systemName: "arrow.up.forward.square").font(.flayerGlyph(12)).foregroundStyle(FlayerPalette.textPrimary).accessibilityHidden(true)
                }
            }
            .buttonStyle(FlayerPlainButtonStyle(focusShape: .rounded(FlayerRadius.xxs))).focusEffectDisabled()
            .fixedSize(horizontal: true, vertical: false)
            .accessibilityLabel(presentation?.openStandaloneAccessibilityLabel ?? openTitle)
        }
    }

    // MARK: As a card

    private var card: some View {
        let pad = TitleDetailLayout.cardPadding(compact: compact)
        let transitionKey = presentation?.transitionKey ?? "default"
        let cardA11y = presentation?.accessibilityLabel ?? (eyebrow.isEmpty ? name : name + ", " + eyebrow)
        return ZStack(alignment: .leading) {
            HStack(alignment: compact ? .top : .center, spacing: TitleDetailLayout.cardGap(compact: compact)) {
                poster(name: name)
                texts(name: name, eyebrow: eyebrow)
            }
            .id(transitionKey)
            .transition(FlayerMotion.transition(.fade, reduceMotion: reduceMotion))
        }
        .animation(FlayerMotion.optional(FlayerMotion.standard, reduceMotion: reduceMotion), value: transitionKey)
        .padding(pad)
        .frame(maxWidth: .infinity, minHeight: FlayerMetrics.detailCardMinHeight * max(textScale, 1), alignment: .leading)
        .background(TitleDetailGround(model: model, compact: compact))
        .clipShape(RoundedRectangle(cornerRadius: FlayerRadius.hero, style: .continuous))
        .flayerFamilyRoot(.onVideo)
        .accessibilityElement(children: .contain)
        .accessibilityLabel(cardA11y)
        .modifier(MatchRelatedAction(presentation: presentation, match: matchRelated))
        .task { if primary.isEnabled { focus = .primary } }
    }

    private func texts(name: String, eyebrow: String) -> some View {
        let meta = metaLine, resume = resume
        return VStack(alignment: .leading, spacing: 0) {
            if !eyebrow.isEmpty { Text(eyebrow).flayerFont(.eyebrow).foregroundStyle(FlayerPalette.textSecondary).lineLimit(1) }
            titleText(fallbackName: name)
                .flayerFont(.heroTitle).lineLimit(2).truncationMode(.tail)
                .fixedSize(horizontal: false, vertical: true).help(name)
                .padding(.top, FlayerSpace.gap)
            if !meta.isEmpty || (presentation?.openStandaloneTitle != nil && openRelatedStandalone != nil) {
                HStack(alignment: .firstTextBaseline, spacing: FlayerSpace.md) {
                    if !meta.isEmpty {
                        Text(meta).flayerFont(.rowLabel).foregroundStyle(FlayerPalette.textSecondary).lineLimit(1).truncationMode(.tail)
                    }
                    standaloneLink
                }
                .padding(.top, FlayerSpace.gap)
            }
            if let sidecars = model.drive?.sidecarLine {
                Text(sidecars).flayerFont(.rowLabel).foregroundStyle(FlayerPalette.textSecondary).lineLimit(1).truncationMode(.middle)
                    .padding(.top, FlayerSpace.xs)
            }
            if primary.fileIsMissing {
                TitleDetailMissingNote().padding(.top, FlayerSpace.gap)
            }
            overviewArea(overviewArea).padding(.top, FlayerSpace.md)
            if let fallbackChip = presentation?.fallbackChip {
                let chipShape = RoundedRectangle(cornerRadius: FlayerMetrics.detailChipHeight / 2, style: .continuous)
                HStack(alignment: .firstTextBaseline, spacing: FlayerSpace.xs) {
                    Image(systemName: "info.circle").font(.flayerGlyph(11)).foregroundStyle(FlayerPalette.textSecondary).accessibilityHidden(true)
                    Text(fallbackChip).flayerFont(.caption).foregroundStyle(FlayerPalette.textSecondary)
                        .lineLimit(2).truncationMode(.tail)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .padding(.horizontal, FlayerSpace.control)
                .padding(.vertical, 4)
                .frame(minHeight: FlayerMetrics.detailChipHeight)
                .background(chipShape.fill(Color.black.opacity(FlayerMetrics.detailChipFill)))
                .overlay(chipShape.strokeBorder(FlayerPalette.OnImage.secondaryStroke, lineWidth: FlayerMetrics.outlineWidth))
                .help(fallbackChip)
                .padding(.top, FlayerSpace.md)
            }
            if let chip = model.enrichment.flatMap(TitleDetailCard.freshnessChip) {
                Text(chip).flayerFont(.caption).foregroundStyle(FlayerPalette.textSecondary).lineLimit(1)
                    .padding(.horizontal, FlayerSpace.control).frame(height: FlayerMetrics.detailChipHeight)
                    .background(Capsule().fill(Color.black.opacity(FlayerMetrics.detailChipFill)))
                    .overlay(Capsule().strokeBorder(FlayerPalette.OnImage.secondaryStroke, lineWidth: FlayerMetrics.outlineWidth))
                    .padding(.top, FlayerSpace.gap)
            }
            if let resume {
                HStack(spacing: FlayerSpace.control) {
                    HomeProgressBar(progress: resume.fraction, width: compact ? FlayerMetrics.detailCompactBarWidth : FlayerMetrics.homeHeroBarWidth)
                    if !resume.caption.isEmpty {
                        Text(resume.caption).flayerFont(.cardCaption).foregroundStyle(FlayerPalette.textSecondary).lineLimit(1)
                    }
                }
                .padding(.top, FlayerSpace.lg)
            }
            buttons.padding(.top, FlayerSpace.pill)
        }
        .frame(maxWidth: FlayerMetrics.detailHeroTextMaxWidth, alignment: .leading)
    }

    private func titleText(fallbackName: String) -> Text {
        if let presentation, let secondary = presentation.titleSecondary, !secondary.isEmpty {
            return Text(presentation.titlePrimary).foregroundStyle(FlayerPalette.textPrimary)
                + Text(" " + secondary).foregroundStyle(FlayerPalette.textSecondary)
        }
        return Text(presentation?.titlePrimary ?? fallbackName).foregroundStyle(FlayerPalette.textPrimary)
    }

    @ViewBuilder private func overviewArea(_ area: TitleDetailCard.OverviewArea) -> some View {
        switch area {
        case .skeleton:
            TitleDetailSkeletonBars().transition(FlayerMotion.transition(.fade, reduceMotion: reduceMotion))
        case .overview(let text):
            TitleDetailOverview(text: text, expanded: expanded, toggle: toggleExpanded).transition(FlayerMotion.transition(.fade, reduceMotion: reduceMotion))
        case .hint(let hint) where hint.offersKeepOn && model.drive == nil:
            if let toolsSession {
                FlayerInlineNotice(text: hint.text + " " + FlayerOnlinePosterNotice.text, actions: [
                    FlayerNoticeAction(title: FL("知道了")) { Task { await toolsSession.home.turnOnOnlineMatching() } },
                    FlayerNoticeAction(title: FL("关闭联网匹配")) { toolsSession.home.turnOffOnlineMatching() },
                ])
            } else {
                Text(hint.text).flayerFont(.callout)
            }
        case .hint(let hint):
            HStack(spacing: FlayerSpace.gap) {
                Image(systemName: "info.circle").font(.flayerGlyph(13)).foregroundStyle(FlayerPalette.textSecondary).accessibilityHidden(true)
                Text(hint.text).flayerFont(.callout).foregroundStyle(FlayerPalette.textSecondary).lineLimit(2)
                if hint.offersMatch, model.drive == nil {
                    Button(action: {
                        if presentation?.isUnmatchedFilm == true, let matchFilm {
                            matchFilm()
                        } else if presentation?.isUnmatchedRelated == true, let key = presentation?.relatedUnitKey, let matchRelated {
                            matchRelated(key)
                        } else {
                            matchPoster()
                        }
                    }) {
                        Text(hint.matchButtonTitle ?? FL("匹配海报…")).flayerFont(.callout, emphasized: true).foregroundStyle(FlayerPalette.textPrimary).underline()
                    }
                    .buttonStyle(FlayerPlainButtonStyle(focusShape: .rounded(FlayerRadius.xxs))).focusEffectDisabled()
                }
            }
            .transition(FlayerMotion.transition(.fade, reduceMotion: reduceMotion))
        case .none:
            EmptyView()
        }
    }

    private var buttons: some View {
        buttonRow
        .onGeometryChange(for: Bool.self, of: { TitleDetailLayout.showsStickyPlay(buttonsBottom: $0.frame(in: .named(scrollSpace)).maxY + FlayerMetrics.homeTopRowHeight) },
                          action: { if sticky.value != $0 { sticky.value = $0 } })
    }

    /// The items of the "…" menu (library-tools 7.1); none when the card has no session or no condition holds.
    private var toolItems: [TitleDetailToolsMenu.Item] {
        guard let toolsSession else { return [] }
        let preferences = (toolsSession.attachedPreferences ?? .shared).value
        return TitleDetailToolsMenu.items(facts: TitleDetailToolsMenu.facts(
            preferences: preferences, local: local, selected: model.selectedSeason, isDrive: model.drive != nil,
            episodeURL: resumeTarget.targetFile?.url))
    }

    @ViewBuilder private var moreButton: some View {
        let items = toolItems
        if let toolsSession, !items.isEmpty {
            TitleDetailMoreButton(session: toolsSession, items: items, local: local, target: resumeTarget.targetFile, group: model.selectedSeason)
        }
    }

    @ViewBuilder private var buttonRow: some View {
        let target = resumeTarget
        if let drive = model.drive {
            // A drive item (spec 5.2, S5): when the active group contains the clicked file, target the
            // clicked file (`local.playbackFile`); use `presentation.targetFile` only for another group.
            let targetFile = target.targetFile
            let watched = TitleDetailCard.isHeaderWatched(file: targetFile)
            let mark = DriveDetailText.markButton(watched: watched)
            // Observe preferences so toggling persistHistory redraws the marking button immediately.
            let _ = preferences.value.persistHistory
            let historyOn = drive.historyOn()
            DriveHeroButtons {
                FlayerCapsuleButton(title: primary.title, symbol: primary.symbol, style: .onImagePrimary, isEnabled: primary.isEnabled) {
                    playTarget(.resume)
                }
                .focused($focus, equals: .primary)
                .accessibilityLabel(target.primaryLabel)
            } second: {
                if primary.showsFromStart {
                    FlayerCapsuleButton(title: TitleDetailText.playFromStart, style: .onImageSecondary, isEnabled: primary.isEnabled) {
                        playTarget(.fromStart)
                    }
                    .accessibilityLabel(target.fromStartLabel)
                }
            } third: {
                HStack(spacing: FlayerSpace.control) {
                    FlayerCapsuleButton(title: mark.title, symbol: mark.symbol, style: .onImageSecondary, isEnabled: historyOn && targetFile != nil) {
                        if let file = targetFile { drive.setWatched(file, !watched) }
                    }
                    .help(historyOn ? "" : DriveDetailText.historyOffHelp)
                    moreButton
                }
            }
        } else if let addToSeries {
            DriveHeroButtons {
                FlayerCapsuleButton(title: primary.title, symbol: primary.symbol, style: .onImagePrimary, isEnabled: primary.isEnabled) {
                    playTarget(.resume)
                }
                .focused($focus, equals: .primary)
                .accessibilityLabel(target.primaryLabel)
            } second: {
                if primary.showsFromStart {
                    FlayerCapsuleButton(title: TitleDetailText.playFromStart, style: .onImageSecondary, isEnabled: primary.isEnabled) {
                        playTarget(.fromStart)
                    }
                    .accessibilityLabel(target.fromStartLabel)
                }
            } third: {
                HStack(spacing: FlayerSpace.control) {
                    FlayerCapsuleButton(title: FL("加入剧集…"), style: .onImageSecondary, action: addToSeries)
                    moreButton
                }
            }
        } else if !toolItems.isEmpty {
            // The "…" button follows the last button; it is the third slot of the row.
            DriveHeroButtons {
                FlayerCapsuleButton(title: primary.title, symbol: primary.symbol, style: .onImagePrimary, isEnabled: primary.isEnabled) {
                    playTarget(.resume)
                }
                .focused($focus, equals: .primary)
                .accessibilityLabel(target.primaryLabel)
            } second: {
                if primary.showsFromStart {
                    FlayerCapsuleButton(title: TitleDetailText.playFromStart, style: .onImageSecondary, isEnabled: primary.isEnabled) {
                        playTarget(.fromStart)
                    }
                    .accessibilityLabel(target.fromStartLabel)
                }
            } third: {
                moreButton
            }
        } else {
            HomeHeroButtons {
                FlayerCapsuleButton(title: primary.title, symbol: primary.symbol, style: .onImagePrimary, isEnabled: primary.isEnabled) {
                    playTarget(.resume)
                }
                .focused($focus, equals: .primary)
                .accessibilityLabel(target.primaryLabel)
            } second: {
                if primary.showsFromStart {
                    FlayerCapsuleButton(title: TitleDetailText.playFromStart, style: .onImageSecondary, isEnabled: primary.isEnabled) {
                        playTarget(.fromStart)
                    }
                    .accessibilityLabel(target.fromStartLabel)
                }
            }
        }
    }
}

/// `匹配…` as a VoiceOver action of the head of a related group that nothing was matched to.
private struct MatchRelatedAction: ViewModifier {
    let presentation: TitleDetailCard.GroupPresentation?
    let match: ((String) -> Void)?

    func body(content: Content) -> some View {
        content.modifier(OptionalAccessibilityAction(
            enabled: presentation?.isUnmatchedRelated == true && presentation?.relatedUnitKey != nil && match != nil,
            title: FL("匹配…")
        ) {
            if let key = presentation?.relatedUnitKey { match?(key) }
        })
    }
}

/// The "…" button at the end of the card's button row (library-tools 7.1): a round menu button of the on-image secondary look with the
/// items of `TitleDetailToolsMenu`. 离线预取… opens the prefetch popover on the button; 检测片头片尾… opens the window of the patterns tool.
struct TitleDetailMoreButton: View {
    let session: FlayerSession
    let items: [TitleDetailToolsMenu.Item]
    let local: TitleDetailLocal
    /// The episode the card plays next: the one the prefetch popover is about.
    let target: TitleDetailFile?
    let group: TitleDetailSeason.ID?
    /// More groups of the menu, before the tools.
    var sections: [[HomeMenuAnchor.MenuItem]] = []
    var size: CGFloat = FlayerMetrics.capsuleHeight

    @StateObject private var popover = FlayerLocal(false)
    @StateObject private var hovering = FlayerLocal(false)
    @StateObject private var anchor = HomeMenuAnchor()
    @FocusState private var focused: Bool
    @Environment(\.flayerHoverOverride) private var hoverOverride
    @Environment(\.flayerReduceMotion) private var reduceMotion
    @Environment(\.flayerFamily) private var family

    private var isHovering: Bool { hoverOverride ?? hovering.value }

    var body: some View {
        // A SwiftUI Menu flattens its label to the glyph and cannot carry the circle, so the button pops an AppKit menu up at itself
        // (as the "…" button of the episode rows does).
        Button {
            anchor.popUp(sections: sections + [items.map { item in HomeMenuAnchor.MenuItem(title: item.title, run: { run(item) }) }],
                         onCancel: { focused = true })
        } label: {
            Image(systemName: "ellipsis").font(.flayerGlyph(FlayerGlyph.md, weight: .semibold))
                .foregroundStyle(FlayerPalette.OnImage.text)
                .frame(width: size, height: size)
                .modifier(TitleDetailMorePlate(isHovering: isHovering))
                .contentShape(Circle())
        }
        .buttonStyle(FlayerPressStyle(focusShape: .circle)).focusEffectDisabled()
        .focused($focused)
        .background(HomeMenuAnchorView(anchor: anchor))
        .onHover { hovering.value = $0 }
        .animation(FlayerMotion.adaptive(FlayerMotion.quick, reduceMotion: reduceMotion), value: isHovering)
        .help(FL("更多"))
        .accessibilityLabel(FL("更多"))
        .roomPopover(isPresented: $popover.value)
        .popover(isPresented: anchor.popoverPresentation(
            isPresented: $popover.value,
            restoreFocus: { focused = true }
        ), arrowEdge: .bottom) {
            if let target {
                OfflinePrefetchPopoverLive(session: session, title: local, target: target, close: { popover.value = false })
                    .flayerFamilyRoot(family == .room ? .room : .surface)
            }
        }
        .onChange(of: (session.attachedPreferences ?? .shared).value.allowsLocal(.offlinePrefetch)) { _, allowed in
            if !allowed { popover.value = false }
        }
    }

    private func run(_ item: TitleDetailToolsMenu.Item) {
        switch item {
        case .offlinePrefetch: if target != nil { popover.value = true }
        case .episodePatterns: EpisodePatternsPanel.present(session: session, title: local, group: group)
        }
    }
}

/// Glass on the window's ground, the on-image plate on a card.
private struct TitleDetailMorePlate: ViewModifier {
    let isHovering: Bool
    @Environment(\.flayerFamily) private var family

    func body(content: Content) -> some View {
        if family == .room {
            content.roomGlass(in: Circle())
        } else {
            content
                .background(Circle().fill(isHovering ? FlayerPalette.OnImage.secondaryFillHover : FlayerPalette.OnImage.secondaryFill))
                .overlay(Circle().strokeBorder(FlayerPalette.OnImage.secondaryStroke, lineWidth: FlayerMetrics.outlineWidth))
        }
    }
}

/// Playing from the title page when the episode has a copy on this Mac (library-tools 7.2): the copy opens in place of the address, which stays
/// the identity of the play record. Only a current request can fall back; superseded or cancelled opens stop.
@MainActor
enum TitleDetailOfflinePlay {
    /// The file of the page whose address (or alternate copy's address) the request names, with the id of its library row.
    static func mediaID(of url: URL, in local: TitleDetailLocal, library: MediaLibrary? = nil) -> Int64? {
        for file in local.files {
            if file.url == url { return file.id > 0 ? file.id : library?.existingOfflineMediaID(for: url) }
            if let alternate = file.alternateSources.first(where: { $0.url == url }) {
                return alternate.id > 0 ? alternate.id : library?.existingOfflineMediaID(for: url)
            }
        }
        return nil
    }

    /// Whether a stored copy is worth asking for: offline prefetch is on, and the address is inside a saved WebDAV server.
    static func mayHaveCopy(of url: URL, preferences: FlayerPreferences) -> Bool {
        preferences.allowsLocal(.offlinePrefetch) && OfflineGrantRules.server(containing: url, in: preferences.webDAVServers) != nil
    }

    @discardableResult
    static func play(_ request: FlayerOpenRequest, model: TitleDetailModel, session: FlayerSession) -> Task<Void, Never>? {
        guard case .url(let url) = request.source, !model.isFixture,
              mayHaveCopy(of: url, preferences: (session.attachedPreferences ?? .shared).value),
              let mediaID = mediaID(of: url, in: model.local, library: session.controller.library) else {
            model.play(request, session: session)
            return nil
        }
        return session.openTitleCopy(url, mediaID: mediaID, startTime: request.startTime) {
            model.play(request, session: session)
        }
    }
}

/// The three buttons of a drive item's card: all three on one row when they fit, else primary + second on one row and third below, else stacked leading.
struct DriveHeroButtons<First: View, Second: View, Third: View>: View {
    @ViewBuilder var first: First
    @ViewBuilder var second: Second
    @ViewBuilder var third: Third

    var body: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: FlayerSpace.control) {
                first.fixedSize(horizontal: true, vertical: false)
                second.fixedSize(horizontal: true, vertical: false)
                third.fixedSize(horizontal: true, vertical: false)
            }
            VStack(alignment: .leading, spacing: FlayerSpace.sm) {
                HStack(spacing: FlayerSpace.control) {
                    first.fixedSize(horizontal: true, vertical: false)
                    second.fixedSize(horizontal: true, vertical: false)
                }
                third.fixedSize(horizontal: true, vertical: false)
            }
            VStack(alignment: .leading, spacing: FlayerSpace.sm) {
                first.fixedSize(horizontal: true, vertical: false)
                second.fixedSize(horizontal: true, vertical: false)
                third.fixedSize(horizontal: true, vertical: false)
            }
        }
    }
}

/// `找不到文件` under the title when the file the buttons would play is not on disk.
struct TitleDetailMissingNote: View {
    var body: some View {
        HStack(spacing: FlayerSpace.gap) {
            Image(systemName: "exclamationmark.triangle.fill").font(.flayerGlyph(13)).foregroundStyle(FlayerPalette.warning).accessibilityHidden(true)
            Text(FL("找不到文件")).flayerFont(.callout).foregroundStyle(FlayerPalette.textPrimary)
        }
    }
}

/// The overview: three lines, with 更多 / 收起 below it only when the text really is longer than three lines.
struct TitleDetailOverview: View {
    let text: String
    let expanded: Bool
    let toggle: () -> Void

    @StateObject private var heights = FlayerLocal(Heights())
    @Environment(\.flayerFamily) private var family
    @Environment(\.roomFrame) private var frame

    private var isRoom: Bool { family == .room }

    struct Heights: Equatable {
        var full: CGFloat = 0
        var limited: CGFloat = 0
    }

    private struct HeightKey: PreferenceKey {
        static let defaultValue = Heights()
        static func reduce(value: inout Heights, nextValue: () -> Heights) {
            let next = nextValue()
            if next.full > 0 { value.full = next.full }
            if next.limited > 0 { value.limited = next.limited }
        }
    }

    private func copy(lines: Int?) -> some View {
        Text(text).flayerFont(isRoom ? .roomBody : .surfaceBody)
            .lineSpacing(isRoom ? RoomMetrics.overviewLineSpacing : FlayerMetrics.detailOverviewLineSpacing).lineLimit(lines)
            .frame(maxWidth: isRoom ? frame?.overviewWidth ?? RoomMetrics.overviewWidth : FlayerMetrics.detailOverviewMaxWidth, alignment: .topLeading).fixedSize(horizontal: false, vertical: true)
    }

    private var truncates: Bool { heights.value.full > heights.value.limited + 1 }

    var body: some View {
        VStack(alignment: .leading, spacing: FlayerSpace.xs) {
            copy(lines: expanded ? nil : FlayerMetrics.detailOverviewLines).foregroundStyle(isRoom ? FlayerPalette.textSecondary : FlayerPalette.textPrimary)
                .background(alignment: .topLeading) {
                    ZStack {
                        copy(lines: nil).background(GeometryReader { Color.clear.preference(key: HeightKey.self, value: Heights(full: $0.size.height, limited: 0)) })
                        copy(lines: FlayerMetrics.detailOverviewLines).background(GeometryReader { Color.clear.preference(key: HeightKey.self, value: Heights(full: 0, limited: $0.size.height)) })
                    }
                    .hidden().accessibilityHidden(true)
                }
                .onPreferenceChange(HeightKey.self) { if heights.value != $0 { heights.value = $0 } }
            if truncates {
                Button(action: toggle) {
                    Text(expanded ? FL("收起") : FL("更多")).flayerFont(.rowLabel, emphasized: true).foregroundStyle(FlayerPalette.textPrimary).underline()
                }
                .buttonStyle(FlayerPlainButtonStyle(focusShape: .rounded(FlayerRadius.xxs))).focusEffectDisabled()
            }
        }
        .accessibilityElement(children: .contain)
    }
}

/// Two bars where the overview will be, spoken as one element (`正在加载 TMDB 资料…`).
struct TitleDetailSkeletonBars: View {
    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            ForEach(Array(FlayerMetrics.detailSkeletonShares.enumerated()), id: \.offset) { _, share in
                RoundedRectangle(cornerRadius: FlayerMetrics.detailSkeletonRadius, style: .continuous).fill(FlayerPalette.fillHover)
                    .frame(height: FlayerMetrics.detailSkeletonBar)
                    .frame(maxWidth: FlayerMetrics.detailOverviewMaxWidth * share, alignment: .leading)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .frame(height: FlayerMetrics.detailSkeletonBlockHeight, alignment: .center)
        .frame(maxWidth: FlayerMetrics.detailOverviewMaxWidth, alignment: .leading)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(TitleDetailText.loading)
    }
}

// MARK: - Ground

/// The card's ground, back to front: black; the graded blurred copy of the picture (as the home banner); the sharp backdrop, masked so
/// that it only shows right of the middle of the card (the scrim keeps the text readable where it overlaps); and the detail scrim, which keeps the text at 4.5:1 over any picture.
/// The pictures take no clicks, as in `HomeHeroGround`.
struct TitleDetailGround: View {
    @ObservedObject var model: TitleDetailModel
    let compact: Bool
    @Environment(\.flayerReduceMotion) private var reduceMotion

    var body: some View {
        GeometryReader { proxy in
            let width = proxy.size.width
            let sharp = model.activeSharpBackdrop
            ZStack(alignment: .topLeading) {
                FlayerPalette.OnImage.heroBase
                if let graded = model.graded {
                    Image(nsImage: graded.image).resizable().interpolation(.high).aspectRatio(contentMode: .fill).allowsHitTesting(false)
                        .frame(width: width, height: proxy.size.height).clipped()
                        .transition(FlayerMotion.transition(.fade, reduceMotion: reduceMotion))
                } else if model.poster == nil && sharp == nil {
                    FlayerPalette.OnVideo.solidPanel
                    FlayerPalette.flameGradient.opacity(FlayerMetrics.homeWashFirstLaunchOpacity)
                }
                if let sharp, TitleDetailLayout.showsSharpArt(compact: compact, cardWidth: width) {
                    let mask = TitleDetailLayout.artMaskStops(compact: compact, cardWidth: width)
                    Image(nsImage: sharp).resizable().interpolation(.high).aspectRatio(contentMode: .fill).allowsHitTesting(false)
                        .frame(width: width, height: proxy.size.height).clipped()
                        .colorMultiply(Color(white: HomeBackdrop.artExposure(forGain: model.graded?.gain ?? 1)))
                        .mask(LinearGradient(stops: [.init(color: .clear, location: 0), .init(color: .clear, location: mask.clearUntil),
                                                     .init(color: .black, location: max(mask.opaqueFrom, mask.clearUntil)), .init(color: .black, location: 1)],
                                             startPoint: .leading, endPoint: .trailing))
                        .transition(FlayerMotion.transition(.fade, reduceMotion: reduceMotion))
                }
                LinearGradient(stops: TitleDetailLayout.scrimStops(compact: compact, cardWidth: width).map { .init(color: Color.black.opacity($0.opacity), location: $0.location) },
                               startPoint: .leading, endPoint: .trailing)
            }
            .frame(width: width, height: proxy.size.height)
        }
        .clipped()
    }
}

/// Under which match the page got its large picture. After a correction the page keeps the old one until the new one is loaded; meanwhile
/// it is another film's.
@MainActor
final class TitleDetailMatchedPicture: ObservableObject {
    private weak var picture: NSImage?
    private var version: UInt64?

    func isOld(_ picture: NSImage?, version: UInt64?) -> Bool {
        guard let picture else { return false }
        if self.picture !== picture {
            self.picture = picture
            self.version = version
        }
        return self.version != version
    }
}
