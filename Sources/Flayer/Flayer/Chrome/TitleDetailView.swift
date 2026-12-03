import AppKit
import SwiftUI

/// The detail page of one title, shown in the home column in place of the home page (the sidebar and the top row stay). One scroll
/// view holds the whole page: the dark header card (the home banner grown into a page header), then cast, episodes or files, and
/// the details. Local content is in the first frame; TMDB data arrives into it without moving the buttons.
struct TitleDetailScreen: View {
    let session: FlayerSession
    let title: HomeTitle
    let layout: HomeLayout.Frame
    let height: CGFloat
    let selectPage: (HomePage) -> Void

    @StateObject private var model: TitleDetailModel
    @StateObject private var sticky = FlayerLocal(false)
    @StateObject private var expanded: FlayerLocal<Bool>
    /// Observed only for `decisions`: a poster or match chosen for this title restarts the loading.
    @ObservedObject private var posters: FlayerPosterStore
    @Environment(\.flayerReduceMotion) private var reduceMotion
    @Environment(\.flayerReduceTransparency) private var reduceTransparency
    @Environment(\.flayerSnapshot) private var snapshot
    @Environment(\.flayerTextScale) private var textScale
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
    private var from: HomePage { session.ui.navigation.route.page }

    /// What restarts the loading: the title, the language, the two preferences that decide whether TMDB is asked at all, and a
    /// poster or match chosen by hand for this title (the TMDB match may have changed with it).
    struct LoadKey: Equatable {
        var key: String
        var language: String
        var matching: Bool
        var history: Bool
        var decision: Int
    }

    static func loadKey(for title: HomeTitle, posters: FlayerPosterStore, preferences: FlayerPreferences) -> LoadKey {
        LoadKey(key: title.key, language: FlayerL10n.current.rawValue, matching: preferences.onlinePosterMatching,
                history: preferences.persistHistory, decision: posters.decisions[title.key] ?? 0)
    }

    private var loadKey: LoadKey { Self.loadKey(for: title, posters: posters, preferences: home.preferences.value) }

    private var cardPresentation: TitleDetailCard.GroupPresentation? {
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

    var body: some View {
        ZStack(alignment: .top) {
            wash.animation(FlayerMotion.optional(FlayerMotion.quick, reduceMotion: reduceMotion), value: sticky.value)
            scroller
            topRow
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .task(id: loadKey) { await model.run() }
        .onDisappear { model.stop() }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            Task { await model.refreshMissing() }
        }
    }

    // MARK: Pieces

    /// The same wash as the home page: the backdrop's graded blurred copy at 16 %, fading out downwards. Off under Reduce Transparency, when
    /// there is no picture at all, and once the card has scrolled away (the pinned episode header is opaque and must not stand on a wash).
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
                    .padding(.horizontal, FlayerMetrics.homeMargin)
                    .padding(.top, FlayerSpace.xs)
                    .padding(.bottom, FlayerMetrics.homeBottomInset)
                    .frame(maxWidth: .infinity, minHeight: max(height - FlayerMetrics.homeTopRowHeight, 0), alignment: .topLeading)
            }
            // The scroll view starts under the top row, so nothing that has scrolled above the pinned header shows through the row's scrim.
            .coordinateSpace(.named(Self.scrollSpace))
            .padding(.top, FlayerMetrics.homeTopRowHeight)
            .clipped()
            .task(id: fixture?.scrolled) {
                guard fixture?.scrolled == true else { return }
                try? await Task.sleep(for: .milliseconds(500))
                // Snapshots only: the list is brought up under the top row, so that the sticky title and button show.
                if let target = model.local.nextUp?.id ?? model.local.files.first?.id { proxy.scrollTo(target, anchor: UnitPoint(x: 0.5, y: 0.2)) }
            }
        }
    }

    @ViewBuilder private var pageContent: some View {
        let inner = layout.innerWidth
        let pres = cardPresentation
        let standaloneFilmMenu = !model.isFixture && model.drive == nil && title.kind == .film
        let hasUserPoster = home.posters.cachedUpdate(for: title, pixelWidth: FlayerMetrics.posterPixelWidth)?.source == .user
        // The card is not lazy: its button row reports where it is, which decides the sticky title and button of the top row.
        VStack(alignment: .leading, spacing: FlayerMetrics.detailSectionGap) {
            if let failure = session.openFailure { ErrorCard(error: failure, session: session) }
            TitleDetailCardView(model: model, compact: compact, expanded: expanded.value,
                                toggleExpanded: { withAnimation(FlayerMotion.optional(FlayerMotion.standard, reduceMotion: reduceMotion)) { expanded.value.toggle() } },
                                primary: primary, scrollSpace: Self.scrollSpace, sticky: sticky,
                                play: { model.play($0, session: session) },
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
                                addToSeries: canAddToSeries ? { HomeTitleActions(session: session).perform(.addToSeries, on: title) } : nil)
                .contextMenu {
                    if standaloneFilmMenu {
                        HomeTitleMenu(title: title, hasUserPoster: hasUserPoster, canAddToSeries: canAddToSeries) {
                            HomeTitleActions(session: session).perform($0, on: title)
                        }
                    }
                }
            LazyVStack(alignment: .leading, spacing: FlayerMetrics.detailSectionGap, pinnedViews: [.sectionHeaders]) {
                TitleDetailSections(model: model, session: session, innerWidth: inner, compact: compact)
            }
        }
    }

    private var topRow: some View {
        let page = from
        let showsSticky = sticky.value
        let pres = cardPresentation
        let primary = pres?.primary ?? self.primary
        let stickyTitle = TitleDetailCard.stickyTitle(presentation: pres, local: model.local)
        let continueReq = pres?.continueRequest ?? model.local.continueRequest
        let bar = HomeTopRow.DetailBar(
            backTitle: page == .home ? FL("首页") : FL("最近播放"),
            backLabel: page == .home ? FL("返回首页") : FL("返回最近播放"),
            back: { withAnimation(FlayerMotion.adaptive(FlayerMotion.standard, reduceMotion: reduceMotion)) { _ = session.ui.navigation.back() } },
            stickyTitle: showsSticky ? stickyTitle : nil,
            play: showsSticky ? HomeTopRow.DetailBar.Play(title: primary.title, isEnabled: primary.isEnabled) {
                if let request = continueReq { model.play(request, session: session) }
            } : nil)
        return HomeTopRow(compact: layout.compactTopRow, scrolled: showsSticky || snapshot?.homeScrolled == true, page: page, selectPage: selectPage,
                          openPalette: { session.ui.overlay = .palette }, openAction: { $0.run(session: session) }, detail: bar)
            .animation(FlayerMotion.optional(FlayerMotion.quick, reduceMotion: reduceMotion), value: showsSticky)
    }

    private func presentRelatedSeriesMatch(for unitKey: String) {
        guard !model.isFixture, let group = model.local.relatedGroup(for: unitKey) else { return }
        Task { @MainActor in
            await HomeMatchDialog.presentForSeries(
                home: session.home,
                initialTitle: group.folderName,
                year: nil,
                suggestedCandidates: group.suggestedCandidates,
                window: NSApp.keyWindow ?? NSApp.mainWindow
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
                window: NSApp.keyWindow ?? NSApp.mainWindow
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

/// The dark-locked header card: the picture of the title on the right, its poster, text and buttons on the left.
struct TitleDetailCardView: View {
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

    @FocusState private var focus: Focus?
    @Bindable private var preferences = FlayerPreferencesStore.shared
    @Environment(\.flayerTextScale) private var textScale
    @Environment(\.flayerReduceMotion) private var reduceMotion
    private enum Focus { case primary }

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

    var body: some View {
        let pad = TitleDetailLayout.cardPadding(compact: compact)
        let eyebrow = presentation?.eyebrow
            ?? model.drive.map { TitleDetailCard.driveEyebrow(driveName: $0.driveName, local: local, tmdb: tmdb) }
            ?? TitleDetailCard.eyebrow(local: local, tmdb: tmdb)
        let name = presentation?.fullTitle ?? (tmdb?.title?.isEmpty == false ? tmdb?.title ?? local.displayTitle : local.displayTitle)
        let transitionKey = presentation?.transitionKey ?? "default"
        let cardA11y = presentation?.accessibilityLabel ?? (eyebrow.isEmpty ? name : name + ", " + eyebrow)
        ZStack(alignment: .leading) {
            HStack(alignment: compact ? .top : .center, spacing: TitleDetailLayout.cardGap(compact: compact)) {
                HomePosterFace(image: posterImage, width: TitleDetailLayout.posterWidth(compact: compact), progress: nil, finished: false, shadow: .heroPoster)
                    .accessibilityHidden(true)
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
        .modifier(OptionalAccessibilityAction(
            enabled: presentation?.isUnmatchedRelated == true && presentation?.relatedUnitKey != nil && matchRelated != nil,
            title: FL("匹配…")
        ) {
            if let key = presentation?.relatedUnitKey { matchRelated?(key) }
        })
        .task { if primary.isEnabled { focus = .primary } }
    }

    private func texts(name: String, eyebrow: String) -> some View {
        let meta = presentation?.metaLine ?? model.drive?.metaLine ?? TitleDetailCard.metaLine(local: local, tmdb: tmdb, drives: model.drives)
        let area = presentation?.overviewArea ?? (model.enrichment.map(TitleDetailCard.overviewArea) ?? .none)
        let resume = presentation != nil ? presentation?.resume : TitleDetailCard.resume(local: local)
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
                .padding(.top, FlayerSpace.gap)
            }
            if let sidecars = model.drive?.sidecarLine {
                Text(sidecars).flayerFont(.rowLabel).foregroundStyle(FlayerPalette.textSecondary).lineLimit(1).truncationMode(.middle)
                    .padding(.top, FlayerSpace.xs)
            }
            if primary.fileIsMissing {
                TitleDetailMissingNote().padding(.top, FlayerSpace.gap)
            }
            overviewArea(area).padding(.top, FlayerSpace.md)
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
        .frame(maxWidth: FlayerMetrics.detailTextMaxWidth, alignment: .leading)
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

    @ViewBuilder private var buttonRow: some View {
        if let drive = model.drive {
            // A drive item (spec 5.2, S5): when the active group contains the clicked file, target the
            // clicked file (`local.playbackFile`); use `presentation.targetFile` only for another group.
            let target = TitleDetailCard.driveButtonTarget(
                local: local,
                presentation: presentation,
                selectedGroup: model.selectedSeason,
                selectedFilm: model.selectedFilm
            )
            let continueReq = target.continueRequest
            let startReq = target.playFromStartRequest
            let targetFile = target.targetFile
            let watched = targetFile?.watched == true
            let mark = DriveDetailText.markButton(watched: watched)
            // Observe preferences so toggling persistHistory redraws the marking button immediately.
            let _ = preferences.value.persistHistory
            let historyOn = drive.historyOn()
            DriveHeroButtons {
                FlayerCapsuleButton(title: primary.title, symbol: primary.symbol, style: .onImagePrimary, isEnabled: primary.isEnabled) {
                    if let request = continueReq { play(request) }
                }
                .focused($focus, equals: .primary)
                .accessibilityLabel((target.usesGroupTarget ? presentation?.primaryAccessibilityLabel : nil) ?? primary.title)
            } second: {
                if primary.showsFromStart {
                    FlayerCapsuleButton(title: TitleDetailText.playFromStart, style: .onImageSecondary, isEnabled: primary.isEnabled) {
                        if let request = startReq { play(request) }
                    }
                    .accessibilityLabel((target.usesGroupTarget ? presentation?.fromStartAccessibilityLabel : nil) ?? TitleDetailText.playFromStart)
                }
            } third: {
                FlayerCapsuleButton(title: mark.title, symbol: mark.symbol, style: .onImageSecondary, isEnabled: historyOn && targetFile != nil) {
                    if let file = targetFile { drive.setWatched(file, !watched) }
                }
                .help(historyOn ? "" : DriveDetailText.historyOffHelp)
            }
        } else if let addToSeries {
            let continueReq = presentation?.continueRequest ?? local.continueRequest
            let startReq = presentation?.playFromStartRequest ?? local.playFromStartRequest
            DriveHeroButtons {
                FlayerCapsuleButton(title: primary.title, symbol: primary.symbol, style: .onImagePrimary, isEnabled: primary.isEnabled) {
                    if let request = continueReq { play(request) }
                }
                .focused($focus, equals: .primary)
                .accessibilityLabel(presentation?.primaryAccessibilityLabel ?? primary.title)
            } second: {
                if primary.showsFromStart {
                    FlayerCapsuleButton(title: TitleDetailText.playFromStart, style: .onImageSecondary, isEnabled: primary.isEnabled) {
                        if let request = startReq { play(request) }
                    }
                    .accessibilityLabel(presentation?.fromStartAccessibilityLabel ?? TitleDetailText.playFromStart)
                }
            } third: {
                FlayerCapsuleButton(title: FL("加入剧集…"), style: .onImageSecondary, action: addToSeries)
            }
        } else {
            let continueReq = presentation?.continueRequest ?? local.continueRequest
            let startReq = presentation?.playFromStartRequest ?? local.playFromStartRequest
            HomeHeroButtons {
                FlayerCapsuleButton(title: primary.title, symbol: primary.symbol, style: .onImagePrimary, isEnabled: primary.isEnabled) {
                    if let request = continueReq { play(request) }
                }
                .focused($focus, equals: .primary)
                .accessibilityLabel(presentation?.primaryAccessibilityLabel ?? primary.title)
            } second: {
                if primary.showsFromStart {
                    FlayerCapsuleButton(title: TitleDetailText.playFromStart, style: .onImageSecondary, isEnabled: primary.isEnabled) {
                        if let request = startReq { play(request) }
                    }
                    .accessibilityLabel(presentation?.fromStartAccessibilityLabel ?? TitleDetailText.playFromStart)
                }
            }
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
        Text(text).flayerFont(.surfaceBody).lineSpacing(FlayerMetrics.detailOverviewLineSpacing).lineLimit(lines)
            .frame(maxWidth: FlayerMetrics.detailOverviewMaxWidth, alignment: .topLeading).fixedSize(horizontal: false, vertical: true)
    }

    private var truncates: Bool { heights.value.full > heights.value.limited + 1 }

    var body: some View {
        VStack(alignment: .leading, spacing: FlayerSpace.xs) {
            copy(lines: expanded ? nil : FlayerMetrics.detailOverviewLines).foregroundStyle(FlayerPalette.textPrimary)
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
                RoundedRectangle(cornerRadius: FlayerMetrics.detailSkeletonRadius, style: .continuous).fill(FlayerPalette.OnVideo.fillHover)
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
                    Image(nsImage: graded.image).resizable().interpolation(.high).aspectRatio(contentMode: .fill)
                        .frame(width: width, height: proxy.size.height).clipped()
                        .transition(FlayerMotion.transition(.fade, reduceMotion: reduceMotion))
                } else if model.poster == nil && sharp == nil {
                    FlayerPalette.OnVideo.solidPanel
                    FlayerPalette.flameGradient.opacity(FlayerMetrics.homeWashFirstLaunchOpacity)
                }
                if let sharp, TitleDetailLayout.showsSharpArt(compact: compact, cardWidth: width) {
                    let mask = TitleDetailLayout.artMaskStops(compact: compact, cardWidth: width)
                    Image(nsImage: sharp).resizable().interpolation(.high).aspectRatio(contentMode: .fill)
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
