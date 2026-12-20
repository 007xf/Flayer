import AppKit
import SwiftUI

// MARK: - The shelves

/// The shelf view of the page (spec 1.2.4): the hero, then one shelf per kind of title the service has built. The tiles follow the
/// shelves' click rule: a click opens the detail layer and a second one plays.
struct CinemaShelvesView: View {
    let data: CinemaPageData
    let layout: HomeLayout.Frame
    let focused: CinemaFocusID?
    let artwork: CinemaArtwork
    let actions: CinemaPageActions
    let focus: FocusState<CinemaFocusID?>.Binding
    /// The tile that shows its hover-only control as if the pointer were over it (the render fixture); the shelves have none.
    var forcedHoverTitleID: String?
    /// A tile has been built (the page gives it the focus it asked for).
    var tileAppeared: (CinemaFocusID) -> Void = { _ in }

    static func scrollID(_ shelfID: String) -> String { "cinema-shelf-\(shelfID)" }
    static let heroScrollID = "cinema-hero"

    /// How many tiles one row shows at this width: 显示全部 appears only for a shelf that has more.
    static func visibleCount(layout: HomeLayout.Frame) -> Int {
        FlayerShelfRules.visibleCount(itemWidth: layout.tileWidth, spacing: FlayerMetrics.homeTileGap, available: layout.innerWidth)
    }

    var body: some View {
        LazyVStack(alignment: .leading, spacing: FlayerMetrics.homeBlockGap) {
            if !data.hero.isEmpty {
                CinemaHero(titles: data.hero, index: data.heroIndex, stacked: layout.heroStacked, historyOn: data.historyOn, artwork: artwork,
                           actions: actions, focus: focus)
                    .id(Self.heroScrollID)
            }
            ForEach(data.shelves) { shelf in
                shelfView(shelf).id(Self.scrollID(shelf.id))
            }
        }
    }

    private func shelfView(_ shelf: CinemaShelf) -> some View {
        let totalCount = data.shelfTotalCounts[shelf.id] ?? shelf.titles.count
        let items = shelf.titles.map { CinemaShelfItem(title: $0, shelfID: shelf.id) }
        let jump = CinemaPageRules.jump(for: shelf.kind)
        let shows = CinemaPageRules.showsAll(shelf, totalCount: totalCount, visibleCount: Self.visibleCount(layout: layout))
        return FlayerShelf(title: CinemaPageRules.shelfTitle(shelf), titleStyle: .title, count: FL("\(totalCount) 部"),
                           trailing: shows && jump != nil ? FlayerShelfTrailing(title: FL("显示全部")) { if let jump { actions.jump(jump) } } : nil,
                           items: items, itemWidth: layout.tileWidth,
                           focusedID: focused.flatMap { $0.shelf == shelf.id ? $0.title : nil }) { item in
            CinemaTile(title: item.title, surface: .shelves, isOpening: data.openingTitleID == item.title.id, historyOn: data.historyOn,
                       isFocused: focused == item.focusID, artwork: artwork, actions: actions)
                .cinemaForcedHover(forcedHoverTitleID == item.title.id)
                .focused(focus, equals: item.focusID)
                .onAppear { tileAppeared(item.focusID) }
        }
    }
}

// MARK: - The hero

/// The banner above the shelves (spec 1.2.4): one of up to five titles, with its poster, a line of facts and its play buttons. It is
/// dark whatever the appearance, like the banner of the home page, and has no automatic page turn.
struct CinemaHero: View {
    let titles: [CinemaTitle]
    let index: Int
    let stacked: Bool
    var historyOn = true
    let artwork: CinemaArtwork
    let actions: CinemaPageActions
    let focus: FocusState<CinemaFocusID?>.Binding

    @StateObject private var art = FlayerLocal(HomeArt())
    @StateObject private var clicks = HomePosterClicks()
    @Environment(\.flayerReduceMotion) private var reduceMotion

    private var title: CinemaTitle { titles[min(max(index, 0), titles.count - 1)] }
    private var hasProgress: Bool { CinemaPageRules.hasProgress(title) }

    /// The page the pager turns to: past the last title it goes round to the first.
    static func page(from index: Int, delta: Int, count: Int) -> Int {
        guard count > 0 else { return 0 }
        return ((index + delta) % count + count) % count
    }

    var body: some View {
        clicks.openDetail = { actions.openDetail(title, $0) }
        clicks.play = { actions.play(title, false) }
        return Group {
            if stacked {
                VStack(alignment: .leading, spacing: FlayerSpace.lg) {
                    poster(width: FlayerMetrics.homeHeroPosterStacked)
                    texts
                }
                .padding(FlayerMetrics.homeHeroPadding - FlayerSpace.sm)
                .frame(maxWidth: .infinity, minHeight: FlayerMetrics.homeHeroHeight, alignment: .leading)
            } else {
                HStack(spacing: FlayerMetrics.homeHeroGap) {
                    poster(width: FlayerMetrics.homeHeroPoster)
                    texts
                }
                .padding(.horizontal, FlayerMetrics.homeHeroPadding)
                .frame(maxWidth: .infinity)
                .frame(height: FlayerMetrics.homeHeroHeight)
            }
        }
        .overlay(alignment: .bottomTrailing) { pager }
        .background(HomeHeroGround(art: art.value, stripShown: false, stacked: stacked))
        .clipShape(RoundedRectangle(cornerRadius: FlayerRadius.hero, style: .continuous))
        .flayerFamilyRoot(.onVideo)
        .accessibilityElement(children: .contain)
        .accessibilityLabel(FL("\(verbatim: CinemaPageRules.heroEyebrow(title))，\(verbatim: title.title)"))
        .task(id: title.id) {
            art.value = artwork.start(title).art
            for await update in artwork.updates(title, true) {
                if Task.isCancelled { break }
                withAnimation(FlayerMotion.optional(FlayerMotion.standard, reduceMotion: reduceMotion)) { art.value = update }
            }
        }
        .animation(FlayerMotion.adaptive(FlayerMotion.standard, reduceMotion: reduceMotion), value: title.id)
    }

    // MARK: Pieces

    private func poster(width: CGFloat) -> some View {
        Button { press() } label: {
            HomePosterFace(image: art.value.image, width: width, progress: nil, finished: false, shadow: .heroPoster)
        }
        .buttonStyle(FlayerPressStyle(focusShape: .rounded(FlayerRadius.sm))).focusEffectDisabled()
        .focused(focus, equals: .hero(title.id))
        .onKeyPress(keys: [.return], phases: .down) { press in
            switch CinemaPosterRule.pressReturn(command: press.modifiers.contains(.command), on: .shelves) {
            case .play: clicks.resolver.playNow()
            default: clicks.resolver.openNow()
            }
            return .handled
        }
        .accessibilityLabel(title.title)
        .accessibilityHint(CinemaPageRules.posterHint(on: .shelves))
        .accessibilityActions {
            Button(hasProgress ? FL("继续播放") : FL("播放")) { clicks.resolver.playNow() }
        }
        .contextMenu {
            let groups = CinemaPageRules.tileMenu(for: title, historyOn: historyOn)
            ForEach(Array(groups.enumerated()), id: \.offset) { index, group in
                if index > 0 { Divider() }
                ForEach(Array(group.enumerated()), id: \.offset) { _, item in
                    Button(item.title) { CinemaTileRunner.run(item.action, on: title, with: actions) }
                        .disabled(!item.isEnabled)
                        .help(item.help ?? "")
                }
            }
        }
    }

    private func press() { clicks.resolver.press(clickCount: HomePosterClickResolver.clickCount(of: NSApp.currentEvent)) }

    private var texts: some View {
        VStack(alignment: .leading, spacing: FlayerSpace.gap) {
            Text(CinemaPageRules.heroEyebrow(title)).flayerFont(.eyebrow).foregroundStyle(FlayerPalette.OnImage.textSecondary)
            Text(title.title).flayerFont(.heroTitle).foregroundStyle(FlayerPalette.OnImage.text).lineLimit(stacked ? 2 : 1)
                .help(title.title)
            Text(CinemaPageRules.heroMeta(title)).flayerFont(.rowLabel).foregroundStyle(FlayerPalette.OnImage.textSecondary).lineLimit(1)
            if hasProgress, let progress = title.watchProgress {
                HomeProgressBar(progress: progress, width: stacked ? nil : FlayerMetrics.homeHeroBarWidth)
                    .padding(.top, FlayerSpace.gap).padding(.bottom, FlayerSpace.control)
            } else {
                Spacer().frame(height: FlayerSpace.control)
            }
            HomeHeroButtons {
                FlayerCapsuleButton(title: hasProgress ? FL("继续播放") : FL("播放"), symbol: "play.fill", style: .onImagePrimary) {
                    actions.play(title, false)
                }
            } second: {
                if hasProgress {
                    FlayerCapsuleButton(title: FL("从头播放"), style: .onImageSecondary) { actions.play(title, true) }
                } else {
                    FlayerCapsuleButton(title: FL("查看详情"), style: .onImageSecondary) { actions.openDetail(title, false) }
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    /// 上一部, 2 / 5, 下一部: only with more than one title.
    @ViewBuilder private var pager: some View {
        if titles.count > 1 {
            HStack(spacing: FlayerSpace.xs) {
                FlayerIconButton(symbol: "chevron.left", label: FL("上一部"), size: FlayerMetrics.rowButton) {
                    actions.heroPage(Self.page(from: index, delta: -1, count: titles.count))
                }
                Text(verbatim: "\(index + 1) / \(titles.count)").flayerFont(.cardCaption).foregroundStyle(FlayerPalette.OnImage.textSecondary)
                    .monospacedDigit()
                FlayerIconButton(symbol: "chevron.right", label: FL("下一部"), size: FlayerMetrics.rowButton) {
                    actions.heroPage(Self.page(from: index, delta: 1, count: titles.count))
                }
            }
            .padding(FlayerSpace.md)
            .accessibilityElement(children: .contain)
            .accessibilityValue(FL("第 \(index + 1) 部，共 \(titles.count) 部"))
            .focusable(false)
        }
    }
}

// MARK: - The skeleton

/// The still blocks the page shows while it loads for the first time: a banner and two shelves, or two rows of the wall (spec 1.2.8).
struct CinemaSkeleton: View {
    let layout: HomeLayout.Frame
    let wall: Bool

    var body: some View {
        Group {
            if wall {
                LazyVGrid(columns: CinemaWallGrid.columns(layout), alignment: .leading, spacing: FlayerSpace.xl) {
                    ForEach(0..<(layout.columns * 2), id: \.self) { _ in tile }
                }
            } else {
                VStack(alignment: .leading, spacing: FlayerMetrics.homeBlockGap) {
                    RoundedRectangle(cornerRadius: FlayerRadius.hero, style: .continuous).fill(FlayerPalette.quietFill)
                        .frame(height: FlayerMetrics.homeHeroHeight)
                    ForEach(0..<FlayerMetrics.cinemaSkeletonShelfCount, id: \.self) { _ in
                        VStack(alignment: .leading, spacing: FlayerMetrics.sectionHeaderGap) {
                            bar(width: 120, height: FlayerSpace.lg)
                            HStack(alignment: .top, spacing: FlayerMetrics.homeTileGap) {
                                ForEach(0..<min(FlayerMetrics.cinemaSkeletonTileCount, max(layout.columns, 1)), id: \.self) { _ in tile }
                            }
                        }
                    }
                }
            }
        }
        .accessibilityHidden(true)
    }

    private var tile: some View {
        VStack(alignment: .leading, spacing: FlayerSpace.sm) {
            RoundedRectangle(cornerRadius: FlayerRadius.sm, style: .continuous).fill(FlayerPalette.quietFill)
                .aspectRatio(FlayerMetrics.posterAspect, contentMode: .fit)
            bar(width: layout.tileWidth * 0.7, height: FlayerSpace.md)
            bar(width: layout.tileWidth * 0.45, height: FlayerSpace.md)
        }
        .frame(width: layout.tileWidth)
    }

    private func bar(width: CGFloat, height: CGFloat) -> some View {
        RoundedRectangle(cornerRadius: FlayerRadius.xxs, style: .continuous).fill(FlayerPalette.quietFill).frame(width: width, height: height)
    }
}
