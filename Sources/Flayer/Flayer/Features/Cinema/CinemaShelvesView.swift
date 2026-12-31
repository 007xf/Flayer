import AppKit
import SwiftUI

// MARK: - The shelves

/// The shelf view of the page (spec 1.2.4): one row of posters per kind of title the service has built; the first of them stands at the
/// window's lower edge, under the hero. The tiles follow the shelves' click rule: a click opens the detail layer and a second one plays.
struct CinemaShelvesView: View {
    let data: CinemaPageData
    let focused: CinemaFocusID?
    let artwork: CinemaArtwork
    let actions: CinemaPageActions
    let focus: FocusState<CinemaFocusID?>.Binding
    /// The tile that shows its hover-only control as if the pointer were over it (the render fixture); the shelves have none.
    var forcedHoverTitleID: String?
    /// A tile has been built (the page gives it the focus it asked for).
    var tileAppeared: (CinemaFocusID) -> Void = { _ in }
    /// It has been taken away again (it scrolled far out of sight).
    var tileGone: (CinemaFocusID) -> Void = { _ in }
    @Environment(\.roomFrame) private var frame
    @Environment(\.flayerTextScale) private var textScale

    /// A poster with its two lines under it. The row is told its height, because it builds only the posters in sight and cannot ask the rest.
    static func rowHeight(posterWidth: CGFloat, textScale: CGFloat) -> CGFloat {
        func line(_ style: FlayerTextStyle, bold: Bool = false) -> CGFloat {
            let font = FlayerFit.nsFont(style, scale: textScale, emphasized: bold)
            return ceil(font.ascender - font.descender + font.leading)
        }
        return ceil(posterWidth / FlayerMetrics.posterAspect) + FlayerMetrics.posterTextGap + line(.roomCaption, bold: true)
            + FlayerMetrics.posterCaptionGap + line(.cardCaption)
    }

    var body: some View {
        LazyVStack(alignment: .leading, spacing: FlayerMetrics.detailSectionGap) {
            ForEach(data.shelves) { shelf in shelfView(shelf) }
        }
    }

    private func shelfView(_ shelf: CinemaShelf) -> some View {
        let items = shelf.titles.map { CinemaShelfItem(title: $0, shelfID: shelf.id) }
        let jump = CinemaPageRules.jump(for: shelf.kind)
        let width = frame?.posterWidth ?? FlayerMetrics.homeTileMin
        return RoomShelf(title: CinemaPageRules.shelfTitle(shelf), count: FL("\(data.shelfTotalCounts[shelf.id] ?? shelf.titles.count) 部"),
                         more: jump.map { jump in { actions.jump(jump) } }, items: items, itemWidth: width,
                         pictureAspect: FlayerMetrics.posterAspect, revealing: focused.flatMap { $0.shelf == shelf.id ? $0.title : nil },
                         lazyRowHeight: Self.rowHeight(posterWidth: width, textScale: textScale)) { item in
            CinemaTile(title: item.title, surface: .shelves, isOpening: data.openingTitleID == item.title.id, historyOn: data.historyOn,
                       isFocused: focused == item.focusID, artwork: artwork, actions: actions, focus: focus, focusID: item.focusID)
                .cinemaForcedHover(forcedHoverTitleID == item.title.id)
                .onAppear { tileAppeared(item.focusID) }
                .onDisappear { tileGone(item.focusID) }
                .flayerLayoutProbe("cinema.shelf.\(shelf.id).\(item.title.id)")
        }
    }
}

// MARK: - The hero

/// The title the page is at, in words over its own picture (spec 1.2.4): one of up to five, with its facts, what is left of it and what
/// can be done. It never turns by itself. The words are a stop of the keyboard: Return opens the detail, Return with ⌘ plays, the menu
/// key and a right click offer what a poster does, and the left and right arrows turn the page.
struct CinemaHero: View {
    let titles: [CinemaTitle]
    let index: Int
    var historyOn = true
    /// The detail layer lies over the page and names the film itself.
    var isCovered = false
    let artwork: CinemaArtwork
    let actions: CinemaPageActions
    let focus: FocusState<CinemaFocusID?>.Binding

    @StateObject private var anchor = HomeMenuAnchor()
    @Environment(\.flayerReduceMotion) private var reduceMotion

    private var title: CinemaTitle { titles[min(max(index, 0), titles.count - 1)] }
    private var hasProgress: Bool { CinemaPageRules.hasProgress(title) }
    private var groups: [[CinemaPageRules.TileMenuItem]] { CinemaPageRules.tileMenu(for: title, historyOn: historyOn) }

    /// The page the pager turns to: past the last title it goes round to the first.
    static func page(from index: Int, delta: Int, count: Int) -> Int {
        guard count > 0 else { return 0 }
        return ((index + delta) % count + count) % count
    }

    var body: some View {
        let title = title
        RoomHero(title: title.title, meta: CinemaPageRules.heroFacts(title), progress: hasProgress ? title.watchProgress : nil,
                 remaining: CinemaPageRules.heroRemaining(title)) {
            FlayerPillButton(title: hasProgress ? FL("继续播放") : FL("播放"), symbol: "play.fill", style: .prominent, size: .hero) { actions.play(title, false) }
                .flayerLayoutProbe("cinema.hero.play")
            if hasProgress {
                FlayerPillButton(title: FL("从头播放"), size: .hero) { actions.play(title, true) }
            }
            FlayerIconButton(symbol: "info", label: FL("查看详情"), size: RoomMetrics.heroButton) { actions.openDetail(title, false) }
                .flayerLayoutProbe("cinema.hero.detail")
            pager
        }
        .contentShape(Rectangle())
        .focusable()
        .focused(focus, equals: .hero(title.id))
        .focusEffectDisabled()
        .overlay {
            FlayerFocusRing(shape: .rounded(RoomMetrics.fieldRadius), isFocused: focus.wrappedValue == .hero(title.id)).padding(-FlayerSpace.sm)
        }
        .onKeyPress(keys: [.return], phases: .down) { press in
            guard focus.wrappedValue == .hero(title.id) else { return .ignored }
            if CinemaPosterRule.pressReturn(command: press.modifiers.contains(.command), on: .shelves) == .play { actions.play(title, false) } else { actions.openDetail(title, false) }
            return .handled
        }
        .onKeyPress(keys: [KeyEquivalent(Character(UnicodeScalar(NSMenuFunctionKey)!))]) { _ in
            anchor.popUp(sections: groups.map { group in
                group.map { item in HomeMenuAnchor.MenuItem(title: item.title, isEnabled: item.isEnabled) { CinemaTileRunner.run(item.action, on: title, with: actions) } }
            })
            return .handled
        }
        .background(HomeMenuAnchorView(anchor: anchor))
        .contextMenu {
            ForEach(Array(groups.enumerated()), id: \.offset) { index, group in
                if index > 0 { Divider() }
                ForEach(Array(group.enumerated()), id: \.offset) { _, item in
                    Button(item.title) { CinemaTileRunner.run(item.action, on: title, with: actions) }
                        .disabled(!item.isEnabled)
                        .help(item.help ?? "")
                }
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel(FL("\(verbatim: CinemaPageRules.heroEyebrow(title))，\(verbatim: title.title)"))
        .roomSubject(isCovered ? nil : RoomSubject(id: title.id, source: artwork.ground(title)))
        .task(id: title.id) {
            // The window's ground shows the film. Nothing is drawn here; asking for the poster looks it up once online posters are allowed.
            _ = artwork.start(title)
            for await _ in artwork.updates(title, false) where Task.isCancelled { break }
        }
    }

    /// 上一部, 2 / 5, 下一部: only with more than one title.
    @ViewBuilder private var pager: some View {
        if titles.count > 1 {
            HStack(spacing: FlayerSpace.xs) {
                FlayerIconButton(symbol: "chevron.left", label: FL("上一部"), size: RoomMetrics.rowButton) {
                    actions.heroPage(Self.page(from: index, delta: -1, count: titles.count))
                }
                Text(verbatim: "\(index + 1) / \(titles.count)").flayerFont(.roomCaption).monospacedDigit().foregroundStyle(FlayerPalette.textSecondary)
                FlayerIconButton(symbol: "chevron.right", label: FL("下一部"), size: RoomMetrics.rowButton) {
                    actions.heroPage(Self.page(from: index, delta: 1, count: titles.count))
                }
            }
            .frame(height: RoomMetrics.heroButton)
            .accessibilityElement(children: .contain)
            .accessibilityValue(FL("第 \(index + 1) 部，共 \(titles.count) 部"))
            .flayerLayoutProbe("cinema.hero.pager")
        }
    }
}

// MARK: - The skeleton

/// The still blocks the page shows while it loads for the first time (spec 1.2.8): the words of a title and a row of posters, where they
/// will stand, or two rows of the wall.
struct CinemaSkeleton: View {
    let frame: RoomLayout.Frame
    let wall: Bool
    /// The height down to the lower edge of the hero's buttons.
    let first: CGFloat

    var body: some View {
        Group {
            if wall {
                VStack(alignment: .leading, spacing: frame.pictureGap) {
                    row(count: frame.wall.columns, width: frame.wall.posterWidth)
                    row(count: frame.wall.columns, width: frame.wall.posterWidth)
                }
            } else {
                VStack(alignment: .leading, spacing: RoomMetrics.shelfHeadGap) {
                    VStack(alignment: .leading, spacing: FlayerSpace.md) {
                        bar(width: 260, height: frame.titleSize)
                        bar(width: 180, height: FlayerSpace.md)
                        HStack(spacing: RoomMetrics.heroActionGap) {
                            Capsule().fill(FlayerPalette.quietFill).frame(width: 126, height: RoomMetrics.heroButton)
                            Capsule().fill(FlayerPalette.quietFill).frame(width: 100, height: RoomMetrics.heroButton)
                        }
                        .padding(.top, FlayerSpace.sm)
                    }
                    .frame(minHeight: first, alignment: .bottomLeading)
                    .padding(.bottom, RoomMetrics.heroShelfGap - RoomMetrics.shelfHeadGap)
                    bar(width: 120, height: FlayerSpace.lg)
                    row(count: min(FlayerMetrics.cinemaSkeletonTileCount, frame.posterColumns), width: frame.posterWidth)
                }
            }
        }
        .accessibilityHidden(true)
    }

    private func row(count: Int, width: CGFloat) -> some View {
        HStack(alignment: .top, spacing: frame.pictureGap) {
            ForEach(0..<count, id: \.self) { _ in
                VStack(spacing: FlayerSpace.sm) {
                    RoundedRectangle(cornerRadius: RoomMetrics.posterRadius, style: .continuous).fill(FlayerPalette.quietFill)
                        .frame(width: width, height: width / FlayerMetrics.posterAspect)
                    bar(width: width * 0.7, height: FlayerSpace.md)
                    bar(width: width * 0.45, height: FlayerSpace.md)
                }
            }
        }
    }

    private func bar(width: CGFloat, height: CGFloat) -> some View {
        RoundedRectangle(cornerRadius: FlayerRadius.xxs, style: .continuous).fill(FlayerPalette.quietFill).frame(width: width, height: height)
    }
}
