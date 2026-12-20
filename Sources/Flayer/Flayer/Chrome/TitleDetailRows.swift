import AppKit
import SwiftUI

// The sections under the header card: cast, episodes (a series) or files (a film), and the details. Each is built from the plain rows of
// `TitleDetailPageModel`; the views only draw them.

/// A key in the episode list or the cast row, and where it moves.
enum TitleDetailListKeys {
    enum Key: Equatable { case up, down, home, end, pageUp, pageDown }

    /// The index a key moves to from `index` in a list of `count` rows, `page` rows to a screen; nil when the key leaves the list in place.
    static func move(from index: Int, count: Int, key: Key, page: Int) -> Int? {
        guard count > 0, index >= 0, index < count else { return nil }
        let step = max(page, 1)
        let target: Int
        switch key {
        case .up: target = index - 1
        case .down: target = index + 1
        case .home: target = 0
        case .end: target = count - 1
        case .pageUp: target = index - step
        case .pageDown: target = index + step
        }
        let clamped = min(max(target, 0), count - 1)
        return clamped == index ? nil : clamped
    }
}

/// The sections below the card. Its body is a flat run of children (no modifiers on the whole), so that the episodes' pinned header
/// belongs to the page's lazy stack.
struct TitleDetailSections: View {
    @ObservedObject var model: TitleDetailModel
    let session: FlayerSession
    let innerWidth: CGFloat
    let compact: Bool
    var isOverlay = false

    @Environment(\.flayerTextScale) private var textScale

    private var width: CGFloat { TitleDetailLayout.sectionWidth(innerWidth: innerWidth) }
    private var local: TitleDetailLocal { model.local }

    private var activeGroupID: TitleDetailSeason.ID? {
        let id = model.selectedSeason ?? TitleDetailEpisodes.initialSeason(local)
        if id == .films, !model.sortedFilms.isEmpty { return .films }
        if let id, local.seasons.contains(where: { $0.id == id }) { return id }
        if let first = local.seasons.first?.id { return first }
        if !model.sortedFilms.isEmpty { return .films }
        return nil
    }

    private var showsSelectedFilmDetails: Bool {
        local.kind == .series && activeGroupID == .films
    }

    private var activeRelatedKey: String? {
        guard local.kind == .series, case .related(let key)? = activeGroupID else { return nil }
        return key
    }

    var body: some View {
        let cast: [TitleDetailCast.Item] = {
            if showsSelectedFilmDetails { return TitleDetailCast.items(model.selectedFilmDetails) }
            if let key = activeRelatedKey { return TitleDetailCast.items(model.relatedDetails[key]) }
            return TitleDetailCast.items(model.tmdb)
        }()
        let info: [(label: String, value: String)] = {
            if showsSelectedFilmDetails {
                let kind: TitleDetailKind = model.selectedFilm?.lockedTMDBTVSeriesID != nil ? .series : .film
                return TitleDetailInfo.rows(
                    kind: kind,
                    displayTitle: model.selectedFilm.map { model.displayTitle(for: $0) } ?? local.displayTitle,
                    tmdb: model.selectedFilmDetails
                )
            }
            if let key = activeRelatedKey {
                let relTitle = local.relatedGroup(for: key)?.displayTitle(
                    parentTitle: model.tmdb?.title ?? local.displayTitle,
                    tmdbTitle: model.relatedDetails[key]?.title
                ) ?? local.displayTitle
                return TitleDetailInfo.rows(kind: .series, displayTitle: relTitle, tmdb: model.relatedDetails[key])
            }
            return TitleDetailInfo.rows(local: local, tmdb: model.tmdb)
        }()
        let loading: Bool = {
            if showsSelectedFilmDetails { return false }
            if let key = activeRelatedKey { return model.relatedEnrichments[key] == .loading }
            return model.enrichment == .loading
        }()
        if local.kind == .series {
            episodes
            castSection(cast, loading: loading)
        } else {
            castSection(cast, loading: loading)
            files
        }
        if !info.isEmpty {
            VStack(alignment: .leading, spacing: FlayerSpace.md) {
                FlayerSectionHeader(title: FL("详细信息"), count: nil)
                TitleDetailInfoPanel(rows: info, innerWidth: width)
            }
            .frame(maxWidth: width, alignment: .leading)
            .id("detail-info")
        }
    }

    // MARK: Cast

    @ViewBuilder private func castSection(_ cast: [TitleDetailCast.Item], loading: Bool) -> some View {
        if !cast.isEmpty {
            VStack(alignment: .leading, spacing: FlayerSpace.md) {
                FlayerSectionHeader(title: FL("演职员"), count: TitleDetailCast.countText(cast.count))
                TitleDetailCastRow(items: cast, images: model.images, available: width)
            }
            .frame(maxWidth: width, alignment: .leading)
            .id("detail-cast")
        } else if loading {
            VStack(alignment: .leading, spacing: FlayerSpace.md) {
                FlayerSectionHeader(title: FL("演职员"), count: nil)
                TitleDetailCastSkeleton()
            }
            .frame(maxWidth: width, alignment: .leading)
        }
    }

    // MARK: Files

    @ViewBuilder private var files: some View {
        let rows = TitleDetailFiles.rows(local: local, tmdb: model.tmdb, missing: model.missing, drives: model.drives)
        if !rows.isEmpty {
            VStack(alignment: .leading, spacing: FlayerSpace.md) {
                FlayerSectionHeader(title: FL("文件"), count: TitleDetailFiles.countText(rows.count))
                if model.drive != nil {
                    LazyVStack(spacing: FlayerSpace.sm) {
                        ForEach(rows) { row in
                            TitleDetailFileRowView(row: row, model: model, play: { play(fileID: row.id, fromStart: $0) }, reveal: { reveal(fileID: row.id) })
                        }
                    }
                } else {
                    VStack(spacing: FlayerSpace.sm) {
                        ForEach(rows) { row in
                            TitleDetailFileRowView(row: row, model: model, play: { play(fileID: row.id, fromStart: $0) }, reveal: { reveal(fileID: row.id) })
                        }
                    }
                }
            }
            .frame(maxWidth: width, alignment: .leading)
        }
    }

    // MARK: Episodes & Films

    @ViewBuilder private var episodes: some View {
        if let activeID = activeGroupID {
            let options = TitleDetailEpisodes.options(local, relatedDetails: model.relatedDetails)
            let isDrive = model.drive != nil
            let isFilms = activeID == .films && !model.sortedFilms.isEmpty
            let sectionHeading = isFilms ? FL("电影") : (isDrive ? FL("剧集", context: "episodes") : FL("剧集"))
            let singleCount: String? = (!isDrive && options.isEmpty)
                ? (isFilms ? FL("\(model.sortedFilms.count) 部") : TitleDetailFormat.count(local.files.count))
                : nil
            let episodeGroup = isFilms ? nil : (local.seasons.first { $0.id == activeID } ?? local.seasons.first)
            let summary: String = {
                if isFilms {
                    return TitleDetailFilms.summary(films: model.sortedFilms)
                }
                guard let group = episodeGroup else { return "" }
                let tmdbSeason: TMDBTitleDetails.SeasonCount? = {
                    if let number = group.seasonNumber {
                        return model.tmdb?.seasonCount(number)
                    }
                    if case .related(let key) = group.id {
                        let rel = local.relatedGroup(for: key)
                        let relTMDB = model.relatedDetails[key]
                        let year = TitleDetailFormat.year(of: relTMDB?.releaseDate) ?? rel?.matchedYear
                        let regularSeasons = (relTMDB?.seasons ?? []).filter { $0.seasonNumber > 0 }
                        let epSum = regularSeasons.compactMap(\.episodeCount).reduce(0, +)
                        let loadedSum = (model.relatedSeasonData[key] ?? [:]).values.reduce(0) { $0 + $1.episodes.count }
                        let total = max(epSum, loadedSum)
                        if total > 0 || year != nil {
                            return TMDBTitleDetails.SeasonCount(episodes: total, year: year)
                        }
                    }
                    return nil
                }()
                return TitleDetailEpisodes.summary(
                    group: group,
                    local: local,
                    tmdbSeason: tmdbSeason,
                    showsSeasonName: !options.isEmpty,
                    relatedDetails: model.relatedDetails
                )
            }()
            Section {
                if isFilms {
                    let filmRows = TitleDetailFilms.rows(
                        films: model.sortedFilms,
                        matches: model.filmMatches,
                        movieDetails: model.filmDetails,
                        tvDetails: model.filmTVDetails,
                        selectedFilmKey: model.selectedFilm?.id,
                        missing: model.missing,
                        drives: model.drives
                    )
                    TitleDetailFilmList(
                        films: model.sortedFilms,
                        rows: filmRows,
                        compact: compact,
                        model: model,
                        session: session,
                        play: { play(fileID: $0, fromStart: $1) },
                        playPart: { play(fileID: $0, fromStart: true) },
                        reveal: { reveal(fileID: $0) },
                        revealFolder: { revealFolder(ofFileID: $0) }
                    )
                    .frame(maxWidth: width, alignment: .leading)
                    .padding(.top, -FlayerSpace.xl)
                } else if let group = episodeGroup {
                    let isRelatedMatched: String? = if case .related(let k) = group.id { k } else { nil }
                    let isRelatedUnmatched: Bool = if case .relatedUnmatched = group.id { true } else { false }
                    let number = group.seasonNumber
                    let relatedSeasons = isRelatedMatched.flatMap { model.relatedSeasonData[$0] } ?? [:]
                    let season: TMDBSeasonDetails? = {
                        if let number { return model.seasonData[number] }
                        if isRelatedMatched != nil {
                            let firstSeason = group.episodes.compactMap(\.season).filter { $0 > 0 }.min() ?? 1
                            return relatedSeasons[firstSeason] ?? relatedSeasons.values.first
                        }
                        return nil
                    }()
                    let tmdbReady: Bool = {
                        if let key = isRelatedMatched { return model.relatedDetails[key] != nil }
                        if isRelatedUnmatched { return false }
                        return model.tmdb != nil
                    }()
                    let joinsUnnumbered = !isDrive && group.id == .unnumbered
                    let joinsSpecials = !isDrive && group.id == .specials
                    let specialsGroup = (!isDrive && !group.id.isRelatedGroup) ? local.seasons.first(where: { $0.id == .specials }) : nil
                    let tmdbTitles = (joinsSpecials || specialsGroup != nil) ? [model.tmdb?.title, model.tmdb?.originalTitle].compactMap { $0 } : []
                    let resolvedSpecialMatches: [Int64: TMDBEpisodeDetails]? = {
                        if joinsSpecials { return model.specialMatches(for: group) }
                        if let specialsGroup, case .numbered = group.id, model.seasonData[0] != nil {
                            return model.specialMatches(for: specialsGroup)
                        }
                        return nil
                    }()
                    let items = TitleDetailEpisodes.listItems(
                        group: group,
                        local: local,
                        season: season,
                        tmdbReady: tmdbReady,
                        missing: model.missing,
                        unnumberedSeasons: joinsUnnumbered ? model.seasonData : [:],
                        tmdbSeasons: {
                            if let key = isRelatedMatched { return model.relatedDetails[key]?.seasons ?? [] }
                            return (joinsUnnumbered || joinsSpecials || specialsGroup != nil) ? (model.tmdb?.seasons ?? []) : []
                        }(),
                        tmdbTitles: tmdbTitles,
                        specialMatches: resolvedSpecialMatches,
                        season0Details: (!isDrive && !group.id.isRelatedGroup) ? model.seasonData[0] : nil,
                        relatedSeasonsByNumber: relatedSeasons,
                        driveFacts: { model.drive?.episodeFacts(for: $0) },
                        drives: model.drives
                    )
                    TitleDetailEpisodeList(
                        items: items,
                        compact: compact,
                        model: model,
                        session: session,
                        groupID: group.id,
                        play: { play(fileID: $0, fromStart: $1) },
                        playAlternate: { model.playAlternate(url: $1, fileID: $0, session: session) },
                        playInlineSpecial: { fileID, fromStart in
                            if let seasonNumber = group.seasonNumber {
                                model.playInlineSpecial(fileID: fileID, inSeason: seasonNumber, fromStart: fromStart, session: session)
                            } else {
                                play(fileID: fileID, fromStart: fromStart)
                            }
                        },
                        playInlineSpecialAlternate: { fileID, url in
                            if let seasonNumber = group.seasonNumber {
                                model.playInlineSpecialAlternate(url: url, fileID: fileID, inSeason: seasonNumber, session: session)
                            } else {
                                model.playAlternate(url: url, fileID: fileID, session: session)
                            }
                        },
                        reveal: { reveal(fileID: $0) }
                    )
                    .frame(maxWidth: width, alignment: .leading)
                    .padding(.top, -FlayerSpace.xl)
                }
            } header: {
                VStack(alignment: .leading, spacing: FlayerSpace.control) {
                    HStack(alignment: .center, spacing: FlayerSpace.lg) {
                        FlayerSectionHeader(title: sectionHeading, count: singleCount)
                            .fixedSize(horizontal: true, vertical: false)
                        if !options.isEmpty {
                            FlayerFittingSegmented(
                                label: sectionHeading,
                                selection: Binding(get: { activeID }, set: { model.select(season: $0) }),
                                items: options.map {
                                    FlayerSegmentItem(
                                        value: $0.id,
                                        title: $0.title,
                                        accessibilityLabel: $0.accessibilityLabel,
                                        startsSection: $0.startsSection
                                    )
                                },
                                menuForm: .compact,
                                menuAlignment: .trailing,
                                pulsingValue: model.pulsingSegment
                            )
                            .frame(maxWidth: FlayerMetrics.detailSeasonPickerMaxWidth)
                            .frame(maxWidth: .infinity, alignment: .trailing)
                        }
                    }
                    if !summary.isEmpty { Text(summary).flayerFont(.cardCaption).foregroundStyle(FlayerPalette.textSecondary).lineLimit(1) }
                }
                .padding(.vertical, FlayerSpace.sm)
                .frame(maxWidth: width, alignment: .leading)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background {
                    if isOverlay {
                        Color.clear
                    } else {
                        FlayerPalette.Surface.background.padding(.horizontal, -FlayerMetrics.homeMargin)
                    }
                }
            }
        }
    }

    // MARK: Actions

    private func findFile(fileID: Int64) -> TitleDetailFile? {
        local.file(forID: fileID)
    }

    private func play(fileID: Int64, fromStart: Bool) {
        guard let file = findFile(fileID: fileID), !model.missing.contains(fileID) else { return }
        TitleDetailOfflinePlay.play(fromStart ? file.playFromStartRequest : file.continueRequest, model: model, session: session)
    }

    private func reveal(fileID: Int64) {
        guard let file = findFile(fileID: fileID), file.url.isFileURL else { return }
        session.home.revealer([file.url])
    }

    private func revealFolder(ofFileID fileID: Int64) {
        guard let file = findFile(fileID: fileID), file.url.isFileURL else { return }
        session.home.revealer([file.url.deletingLastPathComponent()])
    }
}

// MARK: - Cast

struct TitleDetailCastRow: View {
    let items: [TitleDetailCast.Item]
    let images: [TMDBDetailImage: NSImage]
    let available: CGFloat

    @StateObject private var firstVisible = FlayerLocal(0)
    @Environment(\.flayerTextScale) private var textScale
    @Environment(\.flayerReduceMotion) private var reduceMotion

    private var itemWidth: CGFloat { FlayerMetrics.widened(FlayerMetrics.detailCastItemWidth, scale: textScale) }
    private var pitch: CGFloat { itemWidth + FlayerMetrics.detailCastGap }
    private var overflows: Bool { TitleDetailLayout.castOverflows(count: items.count, itemWidth: itemWidth, available: available) }
    private var visibleCount: Int { max(Int((available + FlayerMetrics.detailCastGap) / pitch), 1) }

    var body: some View {
        ScrollViewReader { proxy in
            ZStack {
                FlayerScrollView(.horizontal, showsIndicators: false) {
                    HStack(alignment: .top, spacing: FlayerMetrics.detailCastGap) {
                        ForEach(items) { item in
                            TitleDetailCastItem(item: item, image: item.profile.flatMap { images[$0] }, width: itemWidth).id(item.id)
                        }
                    }
                    .padding(.vertical, FlayerSpace.xxs)
                }
                .onScrollGeometryChange(for: Int.self, of: { Int(($0.contentOffset.x + pitch / 2) / max(pitch, 1)) }, action: { _, index in
                    if firstVisible.value != index { firstVisible.value = index }
                })
                .mask(fade)
                if overflows { chevrons { proxy.scrollTo($0, anchor: .leading) } }
            }
        }
        .accessibilityElement(children: .contain)
    }

    /// The trailing 60 pt of an overflowing row fade into the page.
    @ViewBuilder private var fade: some View {
        if overflows {
            HStack(spacing: 0) {
                Rectangle().fill(Color.black)
                LinearGradient(colors: [.black, .clear], startPoint: .leading, endPoint: .trailing).frame(width: FlayerMetrics.detailCastFade)
            }
        } else {
            Rectangle().fill(Color.black)
        }
    }

    private func chevrons(scrollTo: @escaping (Int) -> Void) -> some View {
        HStack {
            if firstVisible.value > 0 {
                FlayerIconButton(symbol: "chevron.left", label: FL("上一页演职员"), size: FlayerMetrics.iconButton) { page(by: -visibleCount, scrollTo: scrollTo) }
                    .background(Circle().fill(FlayerPalette.Surface.background))
            }
            Spacer(minLength: 0)
            FlayerIconButton(symbol: "chevron.right", label: FL("更多演职员"), size: FlayerMetrics.iconButton) { page(by: visibleCount, scrollTo: scrollTo) }
                .background(Circle().fill(FlayerPalette.Surface.background))
        }
        .frame(height: FlayerMetrics.detailCastAvatar, alignment: .center)
        .frame(maxHeight: .infinity, alignment: .top)
        .padding(.top, FlayerSpace.xxs)
    }

    private func page(by delta: Int, scrollTo: (Int) -> Void) {
        let target = min(max(firstVisible.value + delta, 0), items.count - 1)
        withAnimation(FlayerMotion.optional(FlayerMotion.standard, reduceMotion: reduceMotion)) { scrollTo(target) }
    }
}

struct TitleDetailCastItem: View {
    let item: TitleDetailCast.Item
    let image: NSImage?
    let width: CGFloat
    @Environment(\.flayerReduceMotion) private var reduceMotion

    var body: some View {
        VStack(spacing: FlayerSpace.gap) {
            ZStack {
                Circle().fill(FlayerPalette.selectedFill)
                Text(item.initial).flayerFont(size: FlayerMetrics.detailCastInitial, weight: .semibold).foregroundStyle(FlayerPalette.textTertiary)
                if let image {
                    Image(nsImage: image).resizable().aspectRatio(contentMode: .fill).transition(FlayerMotion.transition(.fade, reduceMotion: reduceMotion))
                }
            }
            .frame(width: FlayerMetrics.detailCastAvatar, height: FlayerMetrics.detailCastAvatar)
            .clipShape(Circle())
            .overlay(Circle().strokeBorder(FlayerPalette.hairline, lineWidth: FlayerMetrics.outlineWidth))
            .accessibilityHidden(true)
            VStack(spacing: FlayerSpace.xxs) {
                Text(item.name).flayerFont(.cardCaption, emphasized: true).foregroundStyle(FlayerPalette.textPrimary).lineLimit(1).truncationMode(.tail)
                if let role = item.role {
                    Text(role).flayerFont(.cardCaption).foregroundStyle(FlayerPalette.textSecondary).lineLimit(1).truncationMode(.tail)
                }
            }
            .multilineTextAlignment(.center)
            .frame(width: width)
        }
        .frame(width: width)
        .help(item.role.map { item.name + " " + $0 } ?? item.name)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(item.name)
        .accessibilityValue(item.role ?? "")
    }
}

/// Five avatars and two bars in the cast's place while TMDB data loads.
struct TitleDetailCastSkeleton: View {
    var body: some View {
        HStack(alignment: .top, spacing: FlayerMetrics.detailCastGap) {
            ForEach(0..<5, id: \.self) { _ in
                VStack(spacing: FlayerSpace.gap) {
                    Circle().fill(FlayerPalette.selectedFill).frame(width: FlayerMetrics.detailCastAvatar, height: FlayerMetrics.detailCastAvatar)
                    RoundedRectangle(cornerRadius: FlayerMetrics.detailSkeletonRadius, style: .continuous).fill(FlayerPalette.selectedFill)
                        .frame(width: FlayerMetrics.detailCastSkeletonWide, height: FlayerMetrics.detailSkeletonBar)
                    RoundedRectangle(cornerRadius: FlayerMetrics.detailSkeletonRadius, style: .continuous).fill(FlayerPalette.selectedFill)
                        .frame(width: FlayerMetrics.detailCastSkeletonNarrow, height: FlayerMetrics.detailSkeletonBar)
                }
                .frame(width: FlayerMetrics.detailCastItemWidth)
            }
            Spacer(minLength: 0)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(TitleDetailText.loading)
    }
}

// MARK: - Details

struct TitleDetailInfoPanel: View {
    let rows: [(label: String, value: String)]
    let innerWidth: CGFloat

    var body: some View {
        let columns = Array(repeating: GridItem(.flexible(), spacing: FlayerSpace.xl, alignment: .topLeading), count: TitleDetailLayout.detailColumns(innerWidth: innerWidth))
        LazyVGrid(columns: columns, alignment: .leading, spacing: FlayerMetrics.detailInfoRowGap) {
            ForEach(Array(rows.enumerated()), id: \.offset) { _, row in
                VStack(alignment: .leading, spacing: FlayerSpace.xxs) {
                    Text(row.label).flayerFont(.cardCaption).foregroundStyle(FlayerPalette.textSecondary)
                    Text(row.value).flayerFont(.rowLabel).foregroundStyle(FlayerPalette.textPrimary).fixedSize(horizontal: false, vertical: true)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .accessibilityElement(children: .combine)
            }
        }
        .padding(.horizontal, FlayerMetrics.actionCardPaddingHorizontal).padding(.vertical, FlayerSpace.lg)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: FlayerRadius.md, style: .continuous).fill(FlayerPalette.quietFill))
    }
}

// MARK: - Files

struct TitleDetailFileRowView: View {
    let row: TitleDetailFiles.Row
    @ObservedObject var model: TitleDetailModel
    let play: (Bool) -> Void
    let reveal: () -> Void

    @StateObject private var hovering = FlayerLocal(false)
    @StateObject private var anchor = HomeMenuAnchor()
    @Bindable private var preferences = FlayerPreferencesStore.shared
    @FocusState private var focused: Bool

    private var shape: RoundedRectangle { RoundedRectangle(cornerRadius: FlayerRadius.md, style: .continuous) }
    private var menu: [TitleDetailRowMenu.Entry] {
        TitleDetailRowMenu.entries(
            isMissing: row.isMissing, offersFromStart: true, canReveal: row.canReveal,
            marking: .init(isWatched: row.isWatched, includesCopyName: row.isDrive),
            canRemoveFromRecent: row.canRemoveFromRecent
        )
    }
    private var markingOn: Bool {
        _ = preferences.value.persistHistory
        return model.historyOn
    }

    private func run(_ entry: TitleDetailRowMenu.Entry) {
        switch entry {
        case .play: play(false)
        case .playFromStart: play(true)
        case .playAlternate: break
        case .reveal: reveal()
        case .markWatched: model.markWatched(fileID: row.id, watched: true)
        case .markUnwatched: model.markWatched(fileID: row.id, watched: false)
        case .removeFromRecent: model.removeFromRecent(fileID: row.id)
        case .copyName: model.drive?.copyFileName(fileID: row.id)
        }
    }

    var body: some View {
        HStack(spacing: FlayerMetrics.actionCardGap) {
            RoundedRectangle(cornerRadius: FlayerRadius.iconTile, style: .continuous).fill(FlayerPalette.selectedFill)
                .frame(width: FlayerMetrics.actionIconTile, height: FlayerMetrics.actionIconTile)
                .overlay(Image(systemName: "film").font(.flayerGlyph(FlayerMetrics.actionIconSymbolSize)).foregroundStyle(FlayerPalette.textSecondary))
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: FlayerSpace.xs) {
                Text(row.name).flayerFont(.rowLabel).foregroundStyle(row.isMissing ? FlayerPalette.textDisabled : FlayerPalette.textPrimary)
                    .lineLimit(1).truncationMode(.middle)
                if row.isMissing {
                    HStack(spacing: FlayerSpace.gap) {
                        Image(systemName: "exclamationmark.triangle.fill").font(.flayerGlyph(11)).foregroundStyle(FlayerPalette.warning).accessibilityHidden(true)
                        Text(TitleDetailFiles.missingLine(folder: row.folder)).flayerFont(.cardCaption).foregroundStyle(FlayerPalette.textSecondary)
                            .lineLimit(1).truncationMode(.middle)
                    }
                } else {
                    if let folder = row.folder { FlayerPathLabel(path: folder, style: .cardCaption, maxLines: 1, tone: .secondary) }
                    FlayerFlowLayout(spacing: FlayerSpace.gap) {
                        ForEach(Array(row.badges.enumerated()), id: \.offset) { _, badge in FlayerBadge(text: badge) }
                    }
                }
            }
            Spacer(minLength: 0)
            if row.canReveal {
                FlayerIconButton(symbol: "folder", label: FL("在访达中显示"), size: FlayerMetrics.iconButton, action: reveal).focusable(false)
            }
        }
        .padding(.horizontal, FlayerMetrics.actionCardPaddingHorizontal).padding(.vertical, FlayerSpace.pill)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(shape.fill(hovering.value && !row.isMissing ? AnyShapeStyle(FlayerPalette.fillSubtle) : AnyShapeStyle(FlayerPalette.quietFill)))
        .contentShape(shape)
        .overlay(FlayerFocusRing(shape: .rounded(FlayerRadius.md), isFocused: focused))
        .overlay { if row.isPinned { shape.strokeBorder(FlayerPalette.accent, lineWidth: FlayerMetrics.selectionOutlineWidth).allowsHitTesting(false) } }
        .onHover { hovering.value = $0 }
        .onTapGesture { if !row.isMissing { play(false) } }
        .focusable(!row.isMissing)
        .focused($focused)
        .focusEffectDisabled()
        .onKeyPress(keys: [.return], phases: .down) { press in
            guard !row.isMissing else { return .handled }
            play(press.modifiers.contains(.command))
            return .handled
        }
        .background(HomeMenuAnchorView(anchor: anchor))
        .onKeyPress(keys: [KeyEquivalent(Character(UnicodeScalar(NSMenuFunctionKey)!))]) { _ in
            guard !menu.isEmpty else { return .handled }
            anchor.popUp(groups: [menu.filter { markingOn || !TitleDetailRowMenu.isMarking($0) }.map { entry in (title: TitleDetailRowMenu.title(of: entry), run: { run(entry) }) }])
            return .handled
        }
        .contextMenu {
            ForEach(menu, id: \.self) { entry in
                Button(TitleDetailRowMenu.title(of: entry)) { run(entry) }.disabled(TitleDetailRowMenu.isMarking(entry) && !markingOn)
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(row.name)
        .accessibilityValue(row.isMissing ? FL("找不到文件") : row.badges.joined(separator: ", "))
        .accessibilityAction(named: Text(FL("播放"))) { if !row.isMissing { play(false) } }
        .accessibilityAction(named: Text(TitleDetailText.playFromStart)) { if !row.isMissing { play(true) } }
        .accessibilityAction(named: Text(FL("在访达中显示"))) { if row.canReveal { reveal() } }
        .modifier(RowMarkAccessibilityAction(enabled: !row.isMissing && (row.isDrive || markingOn), isWatched: row.isWatched, markingOn: markingOn) {
            model.markWatched(fileID: row.id, watched: !row.isWatched)
        })
    }
}

/// Attaches the mark-watched VoiceOver action when a row supports watch-state marking.
private struct RowMarkAccessibilityAction: ViewModifier {
    let enabled: Bool
    let isWatched: Bool
    let markingOn: Bool
    let action: () -> Void

    func body(content: Content) -> some View {
        if enabled {
            content.accessibilityAction(named: Text(isWatched ? FL("标记为未看") : FL("标记为已看"))) {
                if markingOn { action() }
            }
        } else {
            content
        }
    }
}

// MARK: - Episodes

/// The rows of the selected season. The list is one stop of the Tab order (the focused row, or the first one); the arrow keys, Home,
/// End and the page keys move between rows. The list is lazy, so a key asks for a row by writing its id to `pending`: the row takes
/// focus when it has been built (and is the entry), the way the wall grid does for tiles.
struct TitleDetailEpisodeList: View {
    let items: [TitleDetailEpisodes.ListItem]
    let compact: Bool
    @ObservedObject var model: TitleDetailModel
    let session: FlayerSession
    let groupID: TitleDetailSeason.ID
    let play: (Int64, Bool) -> Void
    let playAlternate: (Int64, URL) -> Void
    let playInlineSpecial: (Int64, Bool) -> Void
    let playInlineSpecialAlternate: (Int64, URL) -> Void
    let reveal: (Int64) -> Void

    @FocusState private var focused: Int64?
    @StateObject private var pending = FlayerLocal<Int64?>(nil)
    @Environment(\.flayerReduceMotion) private var reduceMotion

    /// The row that stands for the list in the Tab order: the one a key asked for, else the one that has focus, else the next-up row,
    /// else the first. A row that is missing never takes focus.
    private var entry: Int64? {
        pending.value ?? focused ?? items.first(where: { $0.isPinned && !$0.isMissing })?.id ?? items.first(where: { $0.isNextUp && !$0.isMissing })?.id
            ?? items.first(where: { !$0.isMissing })?.id
    }

    var body: some View {
        ScrollViewReader { proxy in
            LazyVStack(spacing: FlayerMetrics.detailEpisodeRowGap) {
                ForEach(items) { item in
                    switch item {
                    case .episode(let row):
                        TitleDetailEpisodeRowView(row: row, compact: compact, model: model, session: session, groupID: groupID,
                                                  isEntry: row.id == entry, focus: $focused, pending: pending,
                                                  play: { play(row.id, $0) }, playAlternate: { playAlternate(row.id, $0) }, reveal: { reveal(row.id) })
                            .id(row.id)
                    case .specialPointer(let pointer):
                        TitleDetailSpecialPointerRowView(
                            pointer: pointer,
                            compact: compact,
                            model: model,
                            isEntry: pointer.id == entry,
                            focus: $focused,
                            pending: pending,
                            play: { playInlineSpecial(pointer.id, $0) },
                            playAlternate: { playInlineSpecialAlternate(pointer.id, $0) },
                            reveal: { reveal(pointer.id) }
                        )
                        .id(pointer.id)
                    }
                }
            }
            .id(groupID)
            .transition(FlayerMotion.transition(.fade, reduceMotion: reduceMotion))
            .onAppear { scrollToPinned { proxy.scrollTo($0, anchor: UnitPoint(x: 0.5, y: 0.35)) } }
            .focusSection()
            .onChange(of: groupID) { pending.value = nil }
            .onKeyPress(keys: [.upArrow, .downArrow, .home, .end, .pageUp, .pageDown]) { press in
                let playable = items.filter { !$0.isMissing }
                guard let current = pending.value ?? focused, let index = playable.firstIndex(where: { $0.id == current }) else { return .ignored }
                let key: TitleDetailListKeys.Key
                switch press.key {
                case .upArrow: key = .up
                case .downArrow: key = .down
                case .home: key = .home
                case .end: key = .end
                case .pageUp: key = .pageUp
                default: key = .pageDown
                }
                guard let next = TitleDetailListKeys.move(from: index, count: playable.count, key: key, page: 6) else { return .handled }
                let id = playable[next].id
                pending.value = id
                // The focused row is kept clear of the pinned header: it is brought in below it.
                withAnimation(FlayerMotion.optional(FlayerMotion.quick, reduceMotion: reduceMotion)) {
                    proxy.scrollTo(id, anchor: UnitPoint(x: 0.5, y: 0.35))
                }
                return .handled
            }
        }
    }
}

extension TitleDetailEpisodeList {
    /// A drive page opened on a file far down its folder brings that row into view (drive-browser spec 5.2); a row among the first ones is
    /// on screen already. A snapshot is photographed where it stands.
    fileprivate func scrollToPinned(_ scroll: @escaping (Int64) -> Void) {
        guard !FlayerSnapshotMode.isActive, let index = items.firstIndex(where: \.isPinned), DriveDetailText.scrollsToPinned(index: index) else { return }
        let id = items[index].id
        DispatchQueue.main.async { scroll(id) }
    }
}

struct TitleDetailEpisodeRowView: View {
    let row: TitleDetailEpisodes.Row
    let compact: Bool
    @ObservedObject var model: TitleDetailModel
    let session: FlayerSession
    let groupID: TitleDetailSeason.ID
    let isEntry: Bool
    let focus: FocusState<Int64?>.Binding
    let pending: FlayerLocal<Int64?>
    let play: (Bool) -> Void
    let playAlternate: (URL) -> Void
    let reveal: () -> Void

    @StateObject private var hovering = FlayerLocal(false)
    @StateObject private var anchor = HomeMenuAnchor()
    @Bindable private var preferences = FlayerPreferencesStore.shared
    @Environment(\.flayerTextScale) private var textScale
    @Environment(\.flayerReduceMotion) private var reduceMotion

    private var shape: RoundedRectangle { RoundedRectangle(cornerRadius: FlayerRadius.md, style: .continuous) }
    /// Drive episode rows without an overview tighten their still to 112 × 63 so rows do not leave empty space below the caption.
    private var tightDriveRow: Bool { row.isDrive && row.overview == .none }
    private var stillSize: CGSize { TitleDetailLayout.stillSize(compact: compact || tightDriveRow) }
    private var statusWidth: CGFloat { FlayerMetrics.widened(FlayerMetrics.detailEpisodeStatusWidth, scale: textScale) }
    private var playTitle: String { row.isResumable ? TitleDetailText.resume : FL("播放") }
    private var file: TitleDetailFile? { model.local.file(forID: row.id) }
    private var placementSection: TitleDetailRowMenu.PlacementSection? {
        TitleDetailRowMenu.PlacementSection.forEpisodeRow(groupID: groupID, hasManualPlacement: row.hasManualPlacement, isDrive: row.isDrive)
    }
    private var menu: [TitleDetailRowMenu.Entry] {
        TitleDetailRowMenu.entries(
            isMissing: row.isMissing, offersFromStart: row.isResumable, canReveal: row.canReveal,
            marking: .init(isWatched: row.isWatched, includesCopyName: row.isDrive),
            alternates: row.alternates, canRemoveFromRecent: row.canRemoveFromRecent
        )
    }
    private var markingOn: Bool {
        _ = preferences.value.persistHistory
        return model.historyOn
    }

    private func run(_ entry: TitleDetailRowMenu.Entry) {
        switch entry {
        case .play: play(false)
        case .playFromStart: play(true)
        case .playAlternate(let url, _): playAlternate(url)
        case .reveal: reveal()
        case .markWatched: model.markWatched(fileID: row.id, watched: true)
        case .markUnwatched: model.markWatched(fileID: row.id, watched: false)
        case .removeFromRecent: model.removeFromRecent(fileID: row.id)
        case .copyName: model.drive?.copyFileName(fileID: row.id)
        }
    }

    private func placeAs(_ role: MediaPlacementRole) {
        guard let file else { return }
        model.setPlacement(for: file, role: role)
    }

    private func matchSpecial() {
        guard let file else { return }
        Task { @MainActor in
            if let epNumber = await SpecialEpisodeMatchDialog.present(
                model: model,
                fileTitle: row.title,
                currentEpisodeNumber: row.matchedSpecialNumber,
                window: NSApp.keyWindow ?? NSApp.mainWindow
            ) {
                model.chooseSpecialEpisode(epNumber, for: file)
            }
        }
    }

    private func restoreAutomatic() {
        guard let file else { return }
        model.restoreAutomaticPlacement(for: file)
    }

    private func popUpMenu(atTrailingEdge: Bool) {
        let baseItems = menu.map { entry in
            HomeMenuAnchor.MenuItem(
                title: TitleDetailRowMenu.title(of: entry),
                isEnabled: markingOn || !TitleDetailRowMenu.isMarking(entry),
                run: { run(entry) }
            )
        }
        var sections: [[HomeMenuAnchor.MenuItem]] = []
        if !baseItems.isEmpty { sections.append(baseItems) }
        if let placement = placementSection {
            sections.append(TitleDetailRowPlacementMenu.appKitItems(
                section: placement,
                enabled: markingOn,
                placeAs: placeAs,
                match: matchSpecial,
                removeFromSeries: {},
                restoreAutomatic: restoreAutomatic
            ))
        }
        anchor.popUp(sections: sections, atTrailingEdge: atTrailingEdge)
    }

    /// A key asked for this row: it takes focus once it is built and has become the entry (a row that is already on screen sees `isEntry`
    /// change, a row that was not built yet is built with it set).
    private func claimFocusIfAsked() {
        guard pending.value == row.id, isEntry, !row.isMissing else { return }
        focus.wrappedValue = row.id
        pending.value = nil
    }

    private var fill: AnyShapeStyle {
        if row.isNextUp { return AnyShapeStyle(FlayerPalette.selectedFill) }
        return hovering.value && !row.isMissing ? AnyShapeStyle(FlayerPalette.fillHover) : AnyShapeStyle(Color.clear)
    }

    var body: some View {
        HStack(alignment: .top, spacing: FlayerSpace.lg) {
            still
            VStack(alignment: .leading, spacing: FlayerMetrics.detailEpisodeTextGap) {
                if row.isNextUp { nextUpEyebrow }
                Text(row.title).flayerFont(.cardTitle).foregroundStyle(row.isMissing ? FlayerPalette.textDisabled : FlayerPalette.textPrimary)
                    .lineLimit(1).truncationMode(.tail)
                caption
                if !row.badges.isEmpty && !row.isMissing {
                    FlayerFlowLayout(spacing: FlayerSpace.gap) { ForEach(Array(row.badges.enumerated()), id: \.offset) { _, badge in FlayerBadge(text: badge) } }
                        .padding(.top, 1)
                }
                overview
                if compact && row.isNextUp && !row.isMissing { nextUpButton.padding(.top, FlayerSpace.xs) }
            }
            .frame(maxWidth: FlayerMetrics.detailTextMaxWidth, alignment: .leading)
            Spacer(minLength: 0)
            if compact {
                if placementSection != nil || !menu.isEmpty {
                    FlayerIconButton(symbol: "ellipsis", label: FL("更多"), size: FlayerMetrics.iconButton) {
                        popUpMenu(atTrailingEdge: true)
                    }
                    .focusable(false)
                }
            } else {
                statusColumn
            }
        }
        .padding(FlayerMetrics.detailEpisodeRowPadding)
        .frame(maxWidth: .infinity, minHeight: (compact || tightDriveRow) ? stillSize.height + FlayerMetrics.detailEpisodeRowPadding * 2 : FlayerMetrics.detailEpisodeRowMinHeight, alignment: .topLeading)
        .background(shape.fill(fill))
        .contentShape(shape)
        .overlay(FlayerFocusRing(shape: .rounded(FlayerRadius.md), isFocused: focus.wrappedValue == row.id))
        .overlay { if row.isPinned { shape.strokeBorder(FlayerPalette.accent, lineWidth: FlayerMetrics.selectionOutlineWidth).allowsHitTesting(false) } }
        .opacity(model.fadingRowID == row.id ? 0 : 1)
        .onHover { hovering.value = $0 }
        .onTapGesture { if !row.isMissing { play(false) } }
        .focusable(isEntry && !row.isMissing)
        .focused(focus, equals: row.id)
        .focusEffectDisabled()
        .onKeyPress(keys: [.return], phases: .down) { press in
            guard !row.isMissing else { return .handled }
            play(press.modifiers.contains(.command))
            return .handled
        }
        .onAppear { claimFocusIfAsked() }
        .onChange(of: isEntry) { claimFocusIfAsked() }
        .background(HomeMenuAnchorView(anchor: anchor))
        .onKeyPress(keys: [KeyEquivalent(Character(UnicodeScalar(NSMenuFunctionKey)!))]) { _ in
            guard !menu.isEmpty || placementSection != nil else { return .handled }
            popUpMenu(atTrailingEdge: false)
            return .handled
        }
        .contextMenu {
            ForEach(menu, id: \.self) { entry in
                Button(TitleDetailRowMenu.title(of: entry)) { run(entry) }.disabled(TitleDetailRowMenu.isMarking(entry) && !markingOn)
            }
            if let placement = placementSection {
                if !menu.isEmpty { Divider() }
                TitleDetailRowPlacementMenu.swiftUIItems(
                    section: placement,
                    enabled: markingOn,
                    placeAs: placeAs,
                    match: matchSpecial,
                    removeFromSeries: {},
                    restoreAutomatic: restoreAutomatic
                )
            }
        }
        .task(id: row.localFrame) { if model.drive == nil, row.still == nil, let frame = row.localFrame { model.requestFrame(frame) } }
        .task(id: row.still) { if let still = row.still { model.request(still, width: FlayerMetrics.detailStillPixelWidth) } }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(row.accessibilityLabel)
        .accessibilityValue(row.accessibilityValue)
        .accessibilityAddTraits(.isButton)
        .accessibilityAction(named: Text(FL("播放"))) { if !row.isMissing { play(false) } }
        .accessibilityAction(named: Text(TitleDetailText.playFromStart)) { if !row.isMissing && row.isResumable { play(true) } }
        .accessibilityAction(named: Text(FL("在访达中显示"))) { if row.canReveal { reveal() } }
        .modifier(RowMarkAccessibilityAction(enabled: (!row.isMissing || !row.alternates.isEmpty) && (row.isDrive || markingOn), isWatched: row.isWatched, markingOn: markingOn) {
            model.markWatched(fileID: row.id, watched: !row.isWatched)
        })
        .modifier(RowPlacementAccessibilityActions(
            section: placementSection,
            enabled: markingOn,
            placeAs: placeAs,
            match: matchSpecial,
            removeFromSeries: {},
            restoreAutomatic: restoreAutomatic
        ))
    }

    // MARK: Parts

    private var stillImage: NSImage? {
        if let still = row.still, let image = model.images[still] { return image }
        return row.localFrame.flatMap { model.frames[$0] }
    }

    @ViewBuilder private var still: some View {
        if let drivePicture = model.drivePicture(for: row.id, order: row.order) {
            DriveDetailStillFace(picture: drivePicture, size: stillSize, progress: row.progress, isWatched: row.status == .watched, isMissing: row.isMissing)
                .id(ObjectIdentifier(drivePicture))
        } else {
            stillBox(image: stillImage)
        }
    }

    private func stillBox(image: NSImage?) -> some View {
        ZStack {
            Rectangle().fill(FlayerPalette.fillHover)
                .overlay(Image(systemName: "film").font(.flayerGlyph(FlayerMetrics.posterPlaceholderGlyph)).foregroundStyle(FlayerPalette.textTertiary))
            if let image {
                Image(nsImage: image).resizable().aspectRatio(contentMode: .fill).transition(FlayerMotion.transition(.fade, reduceMotion: reduceMotion))
            }
        }
        .frame(width: stillSize.width, height: stillSize.height)
        .clipShape(RoundedRectangle(cornerRadius: FlayerRadius.sm, style: .continuous))
        .overlay(alignment: .bottom) {
            if let progress = row.progress, progress > 0 {
                if image != nil {
                    HomeProgressBar(progress: progress, width: nil, track: FlayerPalette.OnVideo.posterProgressTrack, fill: FlayerPalette.OnVideo.played,
                                    height: FlayerMetrics.posterProgressHeight, rounded: false)
                } else {
                    HomeProgressBar(progress: progress, width: nil, track: FlayerPalette.Surface.textSecondary.opacity(0.35), fill: FlayerPalette.accent,
                                    height: FlayerMetrics.posterProgressHeight, rounded: false)
                }
            }
        }
        .overlay(alignment: .topTrailing) {
            if row.status == .watched {
                Image(systemName: "checkmark").font(.flayerGlyph(FlayerMetrics.posterBadgeGlyph, weight: .bold)).foregroundStyle(FlayerPalette.OnImage.badgeGlyph)
                    .frame(width: FlayerMetrics.posterBadge, height: FlayerMetrics.posterBadge).background(Circle().fill(FlayerPalette.OnImage.badgeFill))
                    .padding(FlayerMetrics.posterBadgeInset)
            }
        }
        .overlay(RoundedRectangle(cornerRadius: FlayerRadius.sm, style: .continuous).strokeBorder(FlayerPalette.hairline, lineWidth: FlayerMetrics.outlineWidth))
        .opacity(row.isMissing ? 0.5 : 1)
        .animation(FlayerMotion.optional(FlayerMotion.standard, reduceMotion: reduceMotion), value: image.map(ObjectIdentifier.init))
    }

    @ViewBuilder private var caption: some View {
        if row.isMissing {
            HStack(spacing: FlayerSpace.gap) {
                Image(systemName: "exclamationmark.triangle.fill").font(.flayerGlyph(11)).foregroundStyle(FlayerPalette.warning).accessibilityHidden(true)
                Text(TitleDetailFiles.missingLine(folder: row.folder)).flayerFont(.cardCaption).foregroundStyle(FlayerPalette.textSecondary)
                    .lineLimit(1).truncationMode(.middle)
            }
        } else {
            HStack(spacing: FlayerSpace.md) {
                if !row.caption.isEmpty {
                    Text(row.caption).flayerFont(.cardCaption).foregroundStyle(FlayerPalette.textSecondary).lineLimit(1).truncationMode(.middle)
                }
                if let note = row.placementNote {
                    TitleDetailPlacementNoteView(note: note)
                }
                if compact, let status = statusText {
                    Text(status).flayerFont(.cardCaption, emphasized: true).foregroundStyle(FlayerPalette.textSecondary).lineLimit(1)
                }
            }
        }
    }

    @ViewBuilder private var overview: some View {
        switch row.overview {
        case .text(let text):
            Text(text).flayerFont(.body).foregroundStyle(FlayerPalette.textSecondary).lineSpacing(3).lineLimit(compact ? 1 : 2).truncationMode(.tail)
                .frame(maxWidth: FlayerMetrics.detailTextMaxWidth, alignment: .leading)
        case .placeholder:
            Text(FL("暂无本集简介")).flayerFont(.body).foregroundStyle(FlayerPalette.textTertiary).lineLimit(1)
        case .none:
            EmptyView()
        }
    }

    private var statusText: String? {
        switch row.status {
        case .watched: return FL("已看完")
        case .remaining(let text): return text
        case .none: return nil
        }
    }

    /// 接着看 in the primary text colour (the accent colour is only 3:1 on the selected fill, and this is small text) with an accent dot.
    private var nextUpEyebrow: some View {
        HStack(spacing: FlayerSpace.gap) {
            Circle().fill(FlayerPalette.accent).frame(width: FlayerMetrics.detailNextUpMarker, height: FlayerMetrics.detailNextUpMarker).accessibilityHidden(true)
            Text(TitleDetailText.nextUp).flayerFont(.eyebrow).foregroundStyle(FlayerPalette.textPrimary)
        }
    }

    private var nextUpButton: some View {
        FlayerPillButton(title: playTitle, symbol: "play.fill", style: .prominent, size: .compact) { play(false) }.focusable(false)
    }

    private var statusColumn: some View {
        let shown = hovering.value
        return VStack(alignment: .trailing, spacing: FlayerSpace.gap) {
            HStack(spacing: FlayerSpace.gap) {
                if row.isNextUp && !row.isMissing {
                    nextUpButton.fixedSize(horizontal: true, vertical: false)
                } else if !row.isMissing {
                    // Always laid out, so that the status text under it does not jump when the pointer arrives.
                    FlayerIconButton(symbol: "play.fill", label: TitleDetailEpisodes.playLabel(for: row), size: FlayerMetrics.iconButton) { play(false) }.focusable(false)
                        .opacity(shown ? 1 : 0).allowsHitTesting(shown).accessibilityHidden(!shown)
                        .animation(FlayerMotion.adaptive(FlayerMotion.quick, reduceMotion: reduceMotion), value: shown)
                }
                if placementSection != nil || !menu.isEmpty {
                    FlayerIconButton(symbol: "ellipsis", label: FL("更多"), size: FlayerMetrics.iconButton) {
                        popUpMenu(atTrailingEdge: true)
                    }
                    .focusable(false)
                    .opacity(shown ? 1 : 0).allowsHitTesting(shown).accessibilityHidden(!shown)
                    .animation(FlayerMotion.adaptive(FlayerMotion.quick, reduceMotion: reduceMotion), value: shown)
                }
            }
            if let status = statusText {
                Text(status).flayerFont(.cardCaption).foregroundStyle(FlayerPalette.textSecondary).lineLimit(1)
            }
        }
        .frame(minWidth: statusWidth, alignment: .trailing)
    }
}

/// Slim inline pointer row inside a numbered season list pointing to a decimal special (`特别篇 8.5 · 面具之轨迹`).
/// Indented to the text column of regular episode rows so it reads as an aside; shares keyboard navigation and the special's own row menu.
struct TitleDetailSpecialPointerRowView: View {
    let pointer: TitleDetailEpisodes.PointerRow
    let compact: Bool
    @ObservedObject var model: TitleDetailModel
    let isEntry: Bool
    let focus: FocusState<Int64?>.Binding
    let pending: FlayerLocal<Int64?>
    let play: (Bool) -> Void
    let playAlternate: (URL) -> Void
    let reveal: () -> Void

    @StateObject private var hovering = FlayerLocal(false)
    @StateObject private var anchor = HomeMenuAnchor()
    @Bindable private var preferences = FlayerPreferencesStore.shared
    @Environment(\.flayerReduceMotion) private var reduceMotion

    private var shape: RoundedRectangle { RoundedRectangle(cornerRadius: FlayerRadius.sm, style: .continuous) }
    private var stillSize: CGSize { TitleDetailLayout.stillSize(compact: compact) }
    private var textColumnIndent: CGFloat { stillSize.width + FlayerSpace.lg }
    private var rowHeight: CGFloat { compact ? 32 : 36 }
    private var file: TitleDetailFile? { model.local.files.first(where: { $0.id == pointer.id }) }
    private var placementSection: TitleDetailRowMenu.PlacementSection? {
        TitleDetailRowMenu.PlacementSection.forEpisodeRow(
            groupID: .specials,
            hasManualPlacement: pointer.hasManualPlacement,
            isDrive: false
        )
    }
    private var menu: [TitleDetailRowMenu.Entry] {
        TitleDetailRowMenu.entries(
            isMissing: pointer.isMissing,
            offersFromStart: pointer.isResumable,
            canReveal: pointer.canReveal,
            marking: .init(isWatched: pointer.isWatched, includesCopyName: false),
            alternates: pointer.alternates,
            canRemoveFromRecent: pointer.canRemoveFromRecent
        )
    }
    private var markingOn: Bool {
        _ = preferences.value.persistHistory
        return model.historyOn
    }

    private var statusText: String? {
        switch pointer.status {
        case .watched: return FL("已看完")
        case .remaining(let text): return text
        case .none: return nil
        }
    }

    private func run(_ entry: TitleDetailRowMenu.Entry) {
        switch entry {
        case .play: play(false)
        case .playFromStart: play(true)
        case .playAlternate(let url, _): playAlternate(url)
        case .reveal: reveal()
        case .markWatched: model.markWatched(fileID: pointer.id, watched: true)
        case .markUnwatched: model.markWatched(fileID: pointer.id, watched: false)
        case .removeFromRecent: model.removeFromRecent(fileID: pointer.id)
        case .copyName: break
        }
    }

    private func placeAs(_ role: MediaPlacementRole) {
        guard let file else { return }
        model.setPlacement(for: file, role: role)
    }

    private func matchSpecial() {
        guard let file else { return }
        Task { @MainActor in
            if let epNumber = await SpecialEpisodeMatchDialog.present(
                model: model,
                fileTitle: pointer.label,
                currentEpisodeNumber: pointer.matchedSpecialNumber,
                window: NSApp.keyWindow ?? NSApp.mainWindow
            ) {
                model.chooseSpecialEpisode(epNumber, for: file)
            }
        }
    }

    private func restoreAutomatic() {
        guard let file else { return }
        model.restoreAutomaticPlacement(for: file)
    }

    private func popUpMenu(atTrailingEdge: Bool) {
        let baseItems = menu.map { entry in
            HomeMenuAnchor.MenuItem(
                title: TitleDetailRowMenu.title(of: entry),
                isEnabled: markingOn || !TitleDetailRowMenu.isMarking(entry),
                run: { run(entry) }
            )
        }
        var sections: [[HomeMenuAnchor.MenuItem]] = []
        if !baseItems.isEmpty { sections.append(baseItems) }
        if let placement = placementSection {
            sections.append(TitleDetailRowPlacementMenu.appKitItems(
                section: placement,
                enabled: markingOn,
                placeAs: placeAs,
                match: matchSpecial,
                removeFromSeries: {},
                restoreAutomatic: restoreAutomatic
            ))
        }
        anchor.popUp(sections: sections, atTrailingEdge: atTrailingEdge)
    }

    private func claimFocusIfAsked() {
        guard pending.value == pointer.id, isEntry, !pointer.isMissing else { return }
        focus.wrappedValue = pointer.id
        pending.value = nil
    }

    var body: some View {
        let shown = hovering.value
        HStack(spacing: FlayerSpace.sm) {
            Image(systemName: "sparkles.rectangle.stack")
                .font(.flayerGlyph(12))
                .foregroundStyle(pointer.isMissing ? FlayerPalette.textDisabled : FlayerPalette.textTertiary)
                .accessibilityHidden(true)
            Text(pointer.label)
                .flayerFont(.cardCaption)
                .foregroundStyle(pointer.isMissing ? FlayerPalette.textDisabled : FlayerPalette.textSecondary)
                .lineLimit(1)
                .truncationMode(.tail)
            Spacer(minLength: FlayerSpace.sm)
            if !compact {
                if !pointer.isMissing {
                    FlayerIconButton(symbol: "play.fill", label: pointer.playAccessibilityLabel, size: FlayerMetrics.iconButton) {
                        play(false)
                    }
                    .focusable(false)
                    .opacity(shown ? 1 : 0).allowsHitTesting(shown).accessibilityHidden(!shown)
                    .animation(FlayerMotion.adaptive(FlayerMotion.quick, reduceMotion: reduceMotion), value: shown)
                }
                if placementSection != nil || !menu.isEmpty {
                    FlayerIconButton(symbol: "ellipsis", label: FL("更多"), size: FlayerMetrics.iconButton) {
                        popUpMenu(atTrailingEdge: true)
                    }
                    .focusable(false)
                    .opacity(shown ? 1 : 0).allowsHitTesting(shown).accessibilityHidden(!shown)
                    .animation(FlayerMotion.adaptive(FlayerMotion.quick, reduceMotion: reduceMotion), value: shown)
                }
            }
            if pointer.isMissing {
                Text(FL("找不到文件"))
                    .flayerFont(.cardCaption)
                    .foregroundStyle(FlayerPalette.textDisabled)
                    .lineLimit(1)
            } else if let status = statusText {
                Text(status)
                    .flayerFont(.cardCaption)
                    .foregroundStyle(FlayerPalette.textSecondary)
                    .lineLimit(1)
            }
            if compact, placementSection != nil {
                FlayerIconButton(symbol: "ellipsis", label: FL("更多"), size: FlayerMetrics.iconButton) {
                    popUpMenu(atTrailingEdge: true)
                }
                .focusable(false)
            }
        }
        .padding(.horizontal, FlayerMetrics.detailEpisodeRowPadding)
        .frame(maxWidth: .infinity, minHeight: rowHeight, alignment: .leading)
        .background(shape.fill(hovering.value && !pointer.isMissing ? AnyShapeStyle(FlayerPalette.fillHover) : AnyShapeStyle(Color.clear)))
        .contentShape(shape)
        .overlay(FlayerFocusRing(shape: .rounded(FlayerRadius.sm), isFocused: focus.wrappedValue == pointer.id))
        .padding(.leading, textColumnIndent)
        .opacity(model.fadingRowID == pointer.id ? 0 : 1)
        .onHover { hovering.value = $0 }
        .onTapGesture { if !pointer.isMissing { play(false) } }
        .focusable(isEntry && !pointer.isMissing)
        .focused(focus, equals: pointer.id)
        .focusEffectDisabled()
        .onKeyPress(keys: [.return], phases: .down) { press in
            guard !pointer.isMissing else { return .handled }
            play(press.modifiers.contains(.command))
            return .handled
        }
        .onAppear { claimFocusIfAsked() }
        .onChange(of: isEntry) { claimFocusIfAsked() }
        .background(HomeMenuAnchorView(anchor: anchor))
        .onKeyPress(keys: [KeyEquivalent(Character(UnicodeScalar(NSMenuFunctionKey)!))]) { _ in
            guard !menu.isEmpty || placementSection != nil else { return .handled }
            popUpMenu(atTrailingEdge: false)
            return .handled
        }
        .contextMenu {
            ForEach(menu, id: \.self) { entry in
                Button(TitleDetailRowMenu.title(of: entry)) { run(entry) }.disabled(TitleDetailRowMenu.isMarking(entry) && !markingOn)
            }
            if let placement = placementSection {
                if !menu.isEmpty { Divider() }
                TitleDetailRowPlacementMenu.swiftUIItems(
                    section: placement,
                    enabled: markingOn,
                    placeAs: placeAs,
                    match: matchSpecial,
                    removeFromSeries: {},
                    restoreAutomatic: restoreAutomatic
                )
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(pointer.accessibilityLabel)
        .accessibilityAddTraits(.isButton)
        .accessibilityAction(named: Text(FL("播放"))) { if !pointer.isMissing { play(false) } }
        .accessibilityAction(named: Text(TitleDetailText.playFromStart)) { if !pointer.isMissing && pointer.isResumable { play(true) } }
        .accessibilityAction(named: Text(FL("在访达中显示"))) { if pointer.canReveal { reveal() } }
        .modifier(RowMarkAccessibilityAction(enabled: (!pointer.isMissing || !pointer.alternates.isEmpty) && markingOn, isWatched: pointer.isWatched, markingOn: markingOn) {
            model.markWatched(fileID: pointer.id, watched: !pointer.isWatched)
        })
        .modifier(RowPlacementAccessibilityActions(
            section: placementSection,
            enabled: markingOn,
            placeAs: placeAs,
            match: matchSpecial,
            removeFromSeries: {},
            restoreAutomatic: restoreAutomatic
        ))
    }
}

// MARK: - Placement note & menu helpers

private struct TitleDetailPlacementNoteView: View {
    let note: TitleDetailPlacementNote

    var body: some View {
        HStack(spacing: FlayerSpace.xxs) {
            Image(systemName: TitleDetailPlacementFormat.symbol(for: note))
                .font(.flayerGlyph(11))
                .accessibilityHidden(true)
            Text(TitleDetailPlacementFormat.label(for: note))
                .flayerFont(.cardCaption)
                .lineLimit(1)
        }
        .foregroundStyle(FlayerPalette.textSecondary)
        .fixedSize(horizontal: true, vertical: false)
        .help(TitleDetailPlacementFormat.tooltip(for: note))
    }
}

@MainActor
private enum TitleDetailRowPlacementMenu {
    static func appKitItems(
        section: TitleDetailRowMenu.PlacementSection,
        enabled: Bool,
        placeAs: @escaping (MediaPlacementRole) -> Void,
        match: @escaping () -> Void,
        removeFromSeries: @escaping () -> Void,
        restoreAutomatic: @escaping () -> Void
    ) -> [HomeMenuAnchor.MenuItem] {
        let submenu: [HomeMenuAnchor.MenuItem] = [
            HomeMenuAnchor.MenuItem(title: FL("正片"), isEnabled: enabled, isChecked: section.currentRole == .episode, run: { placeAs(.episode) }),
            HomeMenuAnchor.MenuItem(title: TitleDetailText.specials, isEnabled: enabled, isChecked: section.currentRole == .special, run: { placeAs(.special) }),
            HomeMenuAnchor.MenuItem(title: TitleDetailText.films, isEnabled: enabled, isChecked: section.currentRole == .film, run: { placeAs(.film) }),
        ]
        var items: [HomeMenuAnchor.MenuItem] = [
            HomeMenuAnchor.MenuItem(title: FL("归为"), isEnabled: enabled, submenu: submenu)
        ]
        if section.offersMatch {
            items.append(HomeMenuAnchor.MenuItem(title: FL("匹配…"), isEnabled: enabled, run: match))
        }
        if section.offersRemoveFromSeries {
            items.append(HomeMenuAnchor.MenuItem(title: FL("从剧集中移出"), isEnabled: enabled, run: removeFromSeries))
        }
        if section.offersRestoreAutomatic {
            // Deleting an existing manual placement is always allowed, even while play history is off.
            items.append(HomeMenuAnchor.MenuItem(title: FL("恢复自动判断"), isEnabled: true, run: restoreAutomatic))
        }
        return items
    }

    @ViewBuilder
    static func swiftUIItems(
        section: TitleDetailRowMenu.PlacementSection,
        enabled: Bool,
        placeAs: @escaping (MediaPlacementRole) -> Void,
        match: @escaping () -> Void,
        removeFromSeries: @escaping () -> Void,
        restoreAutomatic: @escaping () -> Void
    ) -> some View {
        Menu(FL("归为")) {
            roleButton(FL("正片"), checked: section.currentRole == .episode, enabled: enabled) { placeAs(.episode) }
            roleButton(TitleDetailText.specials, checked: section.currentRole == .special, enabled: enabled) { placeAs(.special) }
            roleButton(TitleDetailText.films, checked: section.currentRole == .film, enabled: enabled) { placeAs(.film) }
        }
        .disabled(!enabled)
        if section.offersMatch {
            Button(FL("匹配…"), action: match).disabled(!enabled)
        }
        if section.offersRemoveFromSeries {
            Button(FL("从剧集中移出"), action: removeFromSeries).disabled(!enabled)
        }
        if section.offersRestoreAutomatic {
            Button(FL("恢复自动判断"), action: restoreAutomatic)
        }
    }

    @ViewBuilder
    private static func roleButton(_ title: String, checked: Bool, enabled: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            if checked {
                Label(title, systemImage: "checkmark")
            } else {
                Text(title)
            }
        }
        .disabled(!enabled)
    }
}

private struct RowPlacementAccessibilityActions: ViewModifier {
    let section: TitleDetailRowMenu.PlacementSection?
    let enabled: Bool
    let placeAs: (MediaPlacementRole) -> Void
    let match: () -> Void
    let removeFromSeries: () -> Void
    let restoreAutomatic: () -> Void

    func body(content: Content) -> some View {
        if let section {
            content
                .modifier(OptionalAccessibilityAction(enabled: enabled, title: FL("归为正片")) { placeAs(.episode) })
                .modifier(OptionalAccessibilityAction(enabled: enabled, title: FL("归为特别篇")) { placeAs(.special) })
                .modifier(OptionalAccessibilityAction(enabled: enabled, title: FL("归为剧场版")) { placeAs(.film) })
                .modifier(OptionalAccessibilityAction(enabled: enabled && section.offersMatch, title: FL("匹配…"), action: match))
                .modifier(OptionalAccessibilityAction(enabled: enabled && section.offersRemoveFromSeries, title: FL("从剧集中移出"), action: removeFromSeries))
                .modifier(OptionalAccessibilityAction(enabled: section.offersRestoreAutomatic, title: FL("恢复自动判断"), action: restoreAutomatic))
        } else {
            content
        }
    }
}

struct OptionalAccessibilityAction: ViewModifier {
    let enabled: Bool
    let title: String
    let action: () -> Void

    func body(content: Content) -> some View {
        if enabled {
            content.accessibilityAction(named: Text(title), action)
        } else {
            content
        }
    }
}

// MARK: - Films

/// The rows of `剧场版`. Selection follows keyboard navigation (`TitleDetailListKeys`) so arrow keys update the header card
/// immediately (UI spec: Keyboard and VoiceOver). Single click selects; double-click, play button or Return plays; ⌘Return plays from start.
struct TitleDetailFilmList: View {
    let films: [TitleDetailMemberFilm]
    let rows: [TitleDetailFilms.Row]
    let compact: Bool
    @ObservedObject var model: TitleDetailModel
    let session: FlayerSession
    let play: (Int64, Bool) -> Void
    let playPart: (Int64) -> Void
    let reveal: (Int64) -> Void
    let revealFolder: (Int64) -> Void

    @FocusState private var focused: String?
    @StateObject private var pending = FlayerLocal<String?>(nil)
    @Environment(\.flayerReduceMotion) private var reduceMotion

    private var entry: String? {
        pending.value ?? focused ?? rows.first(where: \.isSelected)?.id ?? rows.first?.id
    }

    var body: some View {
        ScrollViewReader { proxy in
            LazyVStack(spacing: FlayerMetrics.detailEpisodeRowGap) {
                ForEach(rows) { row in
                    let film = films.first(where: { $0.id == row.id })
                    TitleDetailFilmRowView(
                        row: row,
                        film: film,
                        compact: compact,
                        model: model,
                        session: session,
                        isEntry: row.id == entry,
                        focus: $focused,
                        pending: pending,
                        play: { fromStart in
                            let targetID = fromStart ? (film?.files.first?.id ?? row.fileID) : row.fileID
                            play(targetID, fromStart)
                        },
                        playPart: playPart,
                        reveal: {
                            if row.revealsFolder {
                                revealFolder(row.fileID)
                            } else {
                                reveal(row.fileID)
                            }
                        }
                    )
                    .id(row.id)
                }
            }
            .id(TitleDetailSeason.ID.films)
            .transition(FlayerMotion.transition(.fade, reduceMotion: reduceMotion))
            .focusSection()
            .onChange(of: focused) { _, newFocus in
                if let newFocus { model.select(filmKey: newFocus) }
            }
            .onKeyPress(keys: [.upArrow, .downArrow, .home, .end, .pageUp, .pageDown]) { press in
                guard !rows.isEmpty else { return .ignored }
                let current = pending.value ?? focused ?? rows.first(where: \.isSelected)?.id
                guard let current, let index = rows.firstIndex(where: { $0.id == current }) else { return .ignored }
                let key: TitleDetailListKeys.Key
                switch press.key {
                case .upArrow: key = .up
                case .downArrow: key = .down
                case .home: key = .home
                case .end: key = .end
                case .pageUp: key = .pageUp
                default: key = .pageDown
                }
                guard let next = TitleDetailListKeys.move(from: index, count: rows.count, key: key, page: 6) else { return .handled }
                let id = rows[next].id
                pending.value = id
                model.select(filmKey: id)
                withAnimation(FlayerMotion.optional(FlayerMotion.quick, reduceMotion: reduceMotion)) {
                    proxy.scrollTo(id, anchor: UnitPoint(x: 0.5, y: 0.35))
                }
                return .handled
            }
        }
    }
}

struct TitleDetailFilmRowView: View {
    let row: TitleDetailFilms.Row
    let film: TitleDetailMemberFilm?
    let compact: Bool
    @ObservedObject var model: TitleDetailModel
    let session: FlayerSession
    let isEntry: Bool
    let focus: FocusState<String?>.Binding
    let pending: FlayerLocal<String?>
    let play: (Bool) -> Void
    let playPart: (Int64) -> Void
    let reveal: () -> Void

    @StateObject private var hovering = FlayerLocal(false)
    @StateObject private var anchor = HomeMenuAnchor()
    @Bindable private var preferences = FlayerPreferencesStore.shared
    @Environment(\.flayerTextScale) private var textScale
    @Environment(\.flayerReduceMotion) private var reduceMotion

    private var shape: RoundedRectangle { RoundedRectangle(cornerRadius: FlayerRadius.md, style: .continuous) }
    private var posterSize: CGSize { compact ? FlayerMetrics.detailFilmPosterCompact : FlayerMetrics.detailFilmPoster }
    private var statusWidth: CGFloat { FlayerMetrics.widened(FlayerMetrics.detailEpisodeStatusWidth, scale: textScale) }
    private var playTitle: String { row.isResumable ? TitleDetailText.resume : FL("播放") }
    private var placementSection: TitleDetailRowMenu.PlacementSection {
        TitleDetailRowMenu.PlacementSection.forFilmRow(hasManualPlacement: row.hasManualPlacement)
    }
    private var menu: [TitleDetailRowMenu.Entry] {
        TitleDetailRowMenu.entries(
            isMissing: row.isMissing,
            offersFromStart: row.isResumable,
            canReveal: row.canReveal,
            marking: .init(isWatched: row.isWatched, includesCopyName: false),
            canRemoveFromRecent: row.canRemoveFromRecent
        )
    }
    private var markingOn: Bool {
        _ = preferences.value.persistHistory
        return model.historyOn
    }

    private func run(_ entry: TitleDetailRowMenu.Entry) {
        switch entry {
        case .play: play(false)
        case .playFromStart: play(true)
        case .playAlternate: break
        case .reveal: reveal()
        case .markWatched: model.markWatched(fileID: row.fileID, watched: true)
        case .markUnwatched: model.markWatched(fileID: row.fileID, watched: false)
        case .removeFromRecent: model.removeFromRecent(fileID: row.fileID)
        case .copyName: break
        }
    }

    private func placeAs(_ role: MediaPlacementRole) {
        guard let film else { return }
        model.setPlacement(for: film.file, role: role)
    }

    private func matchFilm() {
        guard let film else { return }
        TitleDetailFilmActions.presentMatch(for: film, model: model, session: session)
    }

    private func removeFromSeries() {
        guard let film else { return }
        model.removeFilmFromSeries(film)
    }

    private func restoreAutomatic() {
        guard let film else { return }
        model.restoreAutomaticPlacement(for: film.file)
    }

    private func popUpMenu(atTrailingEdge: Bool) {
        var baseItems: [HomeMenuAnchor.MenuItem] = []
        let partSubmenuItem: HomeMenuAnchor.MenuItem? = row.parts.isEmpty ? nil : HomeMenuAnchor.MenuItem(
            title: FL("播放部分"),
            isEnabled: row.parts.contains(where: { !$0.isMissing }),
            submenu: row.parts.map { part in
                HomeMenuAnchor.MenuItem(title: part.title, isEnabled: !part.isMissing) {
                    playPart(part.id)
                }
            }
        )
        var insertedParts = false
        let insertAfter: TitleDetailRowMenu.Entry = menu.contains(.playFromStart) ? .playFromStart : .play
        for entry in menu {
            baseItems.append(HomeMenuAnchor.MenuItem(
                title: TitleDetailRowMenu.title(of: entry),
                isEnabled: markingOn || !TitleDetailRowMenu.isMarking(entry),
                run: { run(entry) }
            ))
            if !insertedParts, entry == insertAfter, let partSubmenuItem {
                baseItems.append(partSubmenuItem)
                insertedParts = true
            }
        }
        if !insertedParts, let partSubmenuItem {
            baseItems.insert(partSubmenuItem, at: 0)
        }
        var sections: [[HomeMenuAnchor.MenuItem]] = []
        if !baseItems.isEmpty { sections.append(baseItems) }
        sections.append(TitleDetailRowPlacementMenu.appKitItems(
            section: placementSection,
            enabled: markingOn,
            placeAs: placeAs,
            match: matchFilm,
            removeFromSeries: removeFromSeries,
            restoreAutomatic: restoreAutomatic
        ))
        anchor.popUp(sections: sections, atTrailingEdge: atTrailingEdge)
    }

    private func claimFocusIfAsked() {
        guard pending.value == row.id, isEntry else { return }
        focus.wrappedValue = row.id
        pending.value = nil
    }

    private var fill: AnyShapeStyle {
        if row.isSelected { return AnyShapeStyle(FlayerPalette.selectedFill) }
        return hovering.value && !row.isMissing ? AnyShapeStyle(FlayerPalette.fillHover) : AnyShapeStyle(Color.clear)
    }

    private var posterImage: NSImage? {
        if let film { return model.filmPosterImage(for: film) }
        return row.poster.flatMap { model.images[$0] }
    }

    var body: some View {
        HStack(alignment: .top, spacing: FlayerSpace.lg) {
            posterBox
            VStack(alignment: .leading, spacing: FlayerMetrics.detailEpisodeTextGap) {
                Text(row.title).flayerFont(.cardTitle).foregroundStyle(row.isMissing ? FlayerPalette.textDisabled : FlayerPalette.textPrimary)
                    .lineLimit(1).truncationMode(.tail)
                caption
                overview
                if compact && row.isSelected && !row.isMissing {
                    FlayerPillButton(title: playTitle, symbol: "play.fill", style: .prominent, size: .compact) { play(false) }
                        .focusable(false)
                        .padding(.top, FlayerSpace.xs)
                }
            }
            .frame(maxWidth: FlayerMetrics.detailTextMaxWidth, alignment: .leading)
            Spacer(minLength: 0)
            if compact {
                FlayerIconButton(symbol: "ellipsis", label: FL("更多"), size: FlayerMetrics.iconButton) {
                    popUpMenu(atTrailingEdge: true)
                }
                .focusable(false)
            } else {
                statusColumn
            }
        }
        .padding(FlayerMetrics.detailEpisodeRowPadding)
        .frame(maxWidth: .infinity, minHeight: compact ? posterSize.height + FlayerMetrics.detailEpisodeRowPadding * 2 : FlayerMetrics.detailEpisodeRowMinHeight, alignment: .topLeading)
        .background(shape.fill(fill))
        .contentShape(shape)
        .overlay(FlayerFocusRing(shape: .rounded(FlayerRadius.md), isFocused: focus.wrappedValue == row.id && !row.isSelected))
        .overlay {
            if row.isSelected {
                shape.strokeBorder(FlayerPalette.accent, lineWidth: FlayerMetrics.selectionOutlineWidth).allowsHitTesting(false)
            }
        }
        .opacity(model.fadingRowID == row.fileID ? 0 : 1)
        .onHover { hovering.value = $0 }
        .onTapGesture {
            let clicks = HomePosterClickResolver.clickCount(of: NSApp.currentEvent)
            model.select(filmKey: row.id)
            if clicks >= 2, !row.isMissing {
                play(false)
            }
        }
        .focusable(isEntry)
        .focused(focus, equals: row.id)
        .focusEffectDisabled()
        .onKeyPress(keys: [.return], phases: .down) { press in
            guard !row.isMissing else { return .handled }
            play(press.modifiers.contains(.command))
            return .handled
        }
        .onAppear { claimFocusIfAsked() }
        .onChange(of: isEntry) { claimFocusIfAsked() }
        .background(HomeMenuAnchorView(anchor: anchor))
        .onKeyPress(keys: [KeyEquivalent(Character(UnicodeScalar(NSMenuFunctionKey)!))]) { _ in
            popUpMenu(atTrailingEdge: false)
            return .handled
        }
        .contextMenu {
            let insertAfter: TitleDetailRowMenu.Entry = menu.contains(.playFromStart) ? .playFromStart : .play
            ForEach(menu, id: \.self) { entry in
                Button(TitleDetailRowMenu.title(of: entry)) { run(entry) }.disabled(TitleDetailRowMenu.isMarking(entry) && !markingOn)
                if !row.parts.isEmpty, entry == insertAfter {
                    Menu {
                        ForEach(row.parts) { part in
                            Button(part.title) { playPart(part.id) }.disabled(part.isMissing)
                        }
                    } label: {
                        Label(FL("播放部分"), systemImage: "list.number")
                    }
                    .disabled(!row.parts.contains(where: { !$0.isMissing }))
                }
            }
            if !row.parts.isEmpty, !menu.contains(insertAfter) {
                Menu {
                    ForEach(row.parts) { part in
                        Button(part.title) { playPart(part.id) }.disabled(part.isMissing)
                    }
                } label: {
                    Label(FL("播放部分"), systemImage: "list.number")
                }
                .disabled(!row.parts.contains(where: { !$0.isMissing }))
            }
            if !menu.isEmpty || !row.parts.isEmpty { Divider() }
            TitleDetailRowPlacementMenu.swiftUIItems(
                section: placementSection,
                enabled: markingOn,
                placeAs: placeAs,
                match: matchFilm,
                removeFromSeries: removeFromSeries,
                restoreAutomatic: restoreAutomatic
            )
        }
        .task(id: row.poster) { if let poster = row.poster { model.request(poster, width: FlayerMetrics.posterPixelWidth) } }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(row.accessibilityLabel)
        .accessibilityValue(row.accessibilityValue)
        .accessibilityAddTraits(row.isSelected ? [.isButton, .isSelected] : .isButton)
        .accessibilityAction(named: Text(FL("播放"))) { if !row.isMissing { play(false) } }
        .accessibilityAction(named: Text(TitleDetailText.playFromStart)) { if !row.isMissing && row.isResumable { play(true) } }
        .accessibilityAction(named: Text(FL("在访达中显示"))) { if row.canReveal { reveal() } }
        .modifier(RowMarkAccessibilityAction(enabled: !row.isMissing && markingOn, isWatched: row.isWatched, markingOn: markingOn) {
            model.markWatched(fileID: row.fileID, watched: !row.isWatched)
        })
        .modifier(RowPlacementAccessibilityActions(
            section: placementSection,
            enabled: markingOn,
            placeAs: placeAs,
            match: matchFilm,
            removeFromSeries: removeFromSeries,
            restoreAutomatic: restoreAutomatic
        ))
    }

    private var posterBox: some View {
        let posterShape = RoundedRectangle(cornerRadius: FlayerRadius.xs, style: .continuous)
        let image = posterImage
        return ZStack {
            Rectangle().fill(FlayerPalette.fillHover)
                .overlay(Image(systemName: "film").font(.flayerGlyph(compact ? 14 : 18)).foregroundStyle(FlayerPalette.textTertiary))
            if let image {
                Image(nsImage: image).resizable().aspectRatio(contentMode: .fill)
                    .transition(FlayerMotion.transition(.fade, reduceMotion: reduceMotion))
            }
        }
        .frame(width: posterSize.width, height: posterSize.height)
        .clipShape(posterShape)
        .overlay(alignment: .bottom) {
            if let progress = row.progress, progress > 0 {
                if image != nil {
                    HomeProgressBar(progress: progress, width: nil, track: FlayerPalette.OnVideo.posterProgressTrack, fill: FlayerPalette.OnVideo.played,
                                    height: FlayerMetrics.posterProgressHeight, rounded: false)
                } else {
                    HomeProgressBar(progress: progress, width: nil, track: FlayerPalette.Surface.textSecondary.opacity(0.35), fill: FlayerPalette.accent,
                                    height: FlayerMetrics.posterProgressHeight, rounded: false)
                }
            }
        }
        .overlay(alignment: .topTrailing) {
            if row.status == .watched {
                Image(systemName: "checkmark")
                    .font(.flayerGlyph(FlayerMetrics.detailFilmPosterBadgeGlyph, weight: .bold))
                    .foregroundStyle(FlayerPalette.OnImage.badgeGlyph)
                    .frame(width: FlayerMetrics.detailFilmPosterBadge, height: FlayerMetrics.detailFilmPosterBadge)
                    .background(Circle().fill(FlayerPalette.OnImage.badgeFill))
                    .padding(FlayerMetrics.detailFilmPosterBadgeInset)
            }
        }
        .overlay(posterShape.strokeBorder(FlayerPalette.hairline, lineWidth: FlayerMetrics.outlineWidth))
        .opacity(row.isMissing ? 0.5 : 1)
        .animation(FlayerMotion.optional(FlayerMotion.standard, reduceMotion: reduceMotion), value: image.map(ObjectIdentifier.init))
    }

    @ViewBuilder private var caption: some View {
        if row.isMissing {
            HStack(spacing: FlayerSpace.gap) {
                Image(systemName: "exclamationmark.triangle.fill").font(.flayerGlyph(11)).foregroundStyle(FlayerPalette.warning).accessibilityHidden(true)
                Text(TitleDetailFiles.missingLine(folder: row.folder)).flayerFont(.cardCaption).foregroundStyle(FlayerPalette.textSecondary)
                    .lineLimit(1).truncationMode(.middle)
            }
        } else {
            HStack(spacing: FlayerSpace.md) {
                if !row.caption.isEmpty {
                    Text(row.caption).flayerFont(.cardCaption).foregroundStyle(FlayerPalette.textSecondary).lineLimit(1).truncationMode(.middle)
                }
                if let note = row.placementNote {
                    TitleDetailPlacementNoteView(note: note)
                }
                if compact, let status = statusText {
                    Text(status).flayerFont(.cardCaption, emphasized: true).foregroundStyle(FlayerPalette.textSecondary).lineLimit(1)
                }
            }
        }
    }

    @ViewBuilder private var overview: some View {
        if let text = row.overview, !text.isEmpty {
            Text(text).flayerFont(.body).foregroundStyle(FlayerPalette.textSecondary).lineSpacing(3).lineLimit(compact ? 1 : 2).truncationMode(.tail)
                .frame(maxWidth: FlayerMetrics.detailTextMaxWidth, alignment: .leading)
        } else if row.isUnmatched {
            HStack(spacing: FlayerSpace.gap) {
                Image(systemName: "info.circle").font(.flayerGlyph(12)).foregroundStyle(FlayerPalette.textTertiary).accessibilityHidden(true)
                Text(FL("还没有这部电影的资料。")).flayerFont(.body).foregroundStyle(FlayerPalette.textTertiary).lineLimit(1)
                Button(action: matchFilm) {
                    Text(FL("匹配…")).flayerFont(.body, emphasized: true).foregroundStyle(FlayerPalette.textPrimary).underline()
                }
                .buttonStyle(FlayerPlainButtonStyle(focusShape: .rounded(FlayerRadius.xxs))).focusEffectDisabled()
                .disabled(!markingOn)
            }
        }
    }

    private var statusText: String? {
        switch row.status {
        case .watched: return FL("已看完")
        case .remaining(let text): return text
        case .none: return nil
        }
    }

    private var statusColumn: some View {
        let shown = hovering.value
        return VStack(alignment: .trailing, spacing: FlayerSpace.gap) {
            HStack(spacing: FlayerSpace.gap) {
                if row.isSelected && !row.isMissing {
                    FlayerPillButton(title: playTitle, symbol: "play.fill", style: .prominent, size: .compact) { play(false) }
                        .focusable(false)
                        .fixedSize(horizontal: true, vertical: false)
                } else if !row.isMissing {
                    FlayerIconButton(symbol: "play.fill", label: TitleDetailFilms.playLabel(for: row), size: FlayerMetrics.iconButton) { play(false) }
                        .focusable(false)
                        .opacity(shown ? 1 : 0).allowsHitTesting(shown).accessibilityHidden(!shown)
                        .animation(FlayerMotion.adaptive(FlayerMotion.quick, reduceMotion: reduceMotion), value: shown)
                }
                FlayerIconButton(symbol: "ellipsis", label: FL("更多"), size: FlayerMetrics.iconButton) {
                    popUpMenu(atTrailingEdge: true)
                }
                .focusable(false)
                .opacity(shown || row.isSelected ? 1 : 0).allowsHitTesting(shown || row.isSelected).accessibilityHidden(!(shown || row.isSelected))
                .animation(FlayerMotion.adaptive(FlayerMotion.quick, reduceMotion: reduceMotion), value: shown || row.isSelected)
            }
            if let status = statusText {
                Text(status).flayerFont(.cardCaption).foregroundStyle(FlayerPalette.textSecondary).lineLimit(1)
            }
        }
        .frame(minWidth: statusWidth, alignment: .trailing)
    }
}

/// Observes a per-row `DriveTilePicture` so drive detail rows follow the 250 ms rule, shared 60-request gate,
/// cancel on disappear, and drop decoded images when scrolled off screen.
private struct DriveDetailStillFace: View {
    @ObservedObject var picture: DriveTilePicture
    let size: CGSize
    let progress: Double?
    let isWatched: Bool
    let isMissing: Bool
    @Environment(\.flayerReduceMotion) private var reduceMotion

    var body: some View {
        ZStack {
            Rectangle().fill(FlayerPalette.fillHover)
                .overlay(Image(systemName: "film").font(.flayerGlyph(FlayerMetrics.posterPlaceholderGlyph)).foregroundStyle(FlayerPalette.textTertiary))
            if let image = picture.image {
                Image(nsImage: image).resizable().aspectRatio(contentMode: .fill).transition(FlayerMotion.transition(.fade, reduceMotion: reduceMotion))
            }
        }
        .frame(width: size.width, height: size.height)
        .clipShape(RoundedRectangle(cornerRadius: FlayerRadius.sm, style: .continuous))
        .overlay(alignment: .bottom) {
            if let progress, progress > 0 {
                HomeProgressBar(progress: progress, width: nil, track: FlayerPalette.OnVideo.posterProgressTrack, fill: FlayerPalette.OnVideo.played,
                                height: FlayerMetrics.posterProgressHeight, rounded: false)
            }
        }
        .overlay(alignment: .topTrailing) {
            if isWatched {
                Image(systemName: "checkmark").font(.flayerGlyph(FlayerMetrics.posterBadgeGlyph, weight: .bold)).foregroundStyle(FlayerPalette.OnImage.badgeGlyph)
                    .frame(width: FlayerMetrics.posterBadge, height: FlayerMetrics.posterBadge).background(Circle().fill(FlayerPalette.OnImage.badgeFill))
                    .padding(FlayerMetrics.posterBadgeInset)
            }
        }
        .overlay(RoundedRectangle(cornerRadius: FlayerRadius.sm, style: .continuous).strokeBorder(FlayerPalette.hairline, lineWidth: FlayerMetrics.outlineWidth))
        .opacity(isMissing ? 0.5 : 1)
        .animation(FlayerMotion.optional(FlayerMotion.standard, reduceMotion: reduceMotion), value: picture.image.map(ObjectIdentifier.init))
        .onAppear { picture.appear() }
        .onDisappear { picture.disappear() }
    }
}
