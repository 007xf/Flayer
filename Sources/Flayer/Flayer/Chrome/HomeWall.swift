import SwiftUI

/// The closures a poster's clicks run, updated on every body pass, behind one `HomePosterClickResolver` that lives as long as the view.
@MainActor
final class HomePosterClicks: ObservableObject {
    var openDetail: (Bool) -> Void = { _ in }
    var play: () -> Void = {}
    private(set) lazy var resolver = HomePosterClickResolver(openDetail: { [unowned self] in self.openDetail($0) }, play: { [unowned self] in self.play() })
}

/// One poster of the wall: the tile of the design language with the title's poster, caption and progress. A click opens the title's
/// page (see `HomePosterRule`); a double-click, the play button that shows on the poster under the pointer and ⌘Return play; Return
/// opens the page; the context menu (and the menu key) lists the title's actions.
struct HomeTile: View {
    let title: HomeTitle
    /// The grid shows the short caption form (E1): decided once for the whole grid, so that tiles never mix "Temporada 1 ·
    /// Episodio 3" and "T1 · E9".
    var compactCaption = false
    let home: FlayerHomeService
    let perform: (HomeTitleAction, HomeTitle) -> Void
    var openDetail: (HomeTitle, _ byClick: Bool) -> Void = { _, _ in }

    @StateObject private var anchor = HomeMenuAnchor()
    @StateObject private var clicks = HomePosterClicks()

    /// The poster caption for this tile (E1): the long form, or the compact form when the grid is too narrow for the long ones, so
    /// that the episode number is never cut. Simplified Chinese always shows the long form.
    private var caption: String { compactCaption ? title.compactCaptionText : title.captionText }

    var body: some View {
        clicks.openDetail = { openDetail(title, $0) }
        clicks.play = { perform(.play, title) }
        return HomeArtLoader(title: title, home: home) { art in
            FlayerPosterTile(title: title.displayTitle, caption: caption.isEmpty ? nil : caption,
                             spokenCaption: caption.isEmpty ? nil : title.captionText, image: art.image,
                             progress: title.isFinished ? nil : title.progress, isFinished: title.isFinished, help: title.displayTitle,
                             playOnHover: { if HomePosterClickResolver.playsFromHoverButton(clickCount: HomePosterClickResolver.clickCount(of: NSApp.currentEvent)) { clicks.resolver.playNow() } }) {
                clicks.resolver.press(clickCount: HomePosterClickResolver.clickCount(of: NSApp.currentEvent))
            }
            .background(HomeMenuAnchorView(anchor: anchor))
            .contextMenu {
                HomeTitleMenu(title: title, hasUserPoster: art.hasUserPoster,
                              canAddToSeries: HomeTitleActions.canAddToSeries(title, home: home)) { perform($0, title) }
            }
            .onKeyPress(keys: [.return], phases: .down) { press in
                if HomePosterRule.outcome(on: .wallTile, press.modifiers.contains(.command) ? .commandReturn : .returnKey) == .play {
                    clicks.resolver.playNow()
                } else {
                    clicks.resolver.openNow()
                }
                return .handled
            }
            .onKeyPress(keys: [KeyEquivalent(Character(UnicodeScalar(NSMenuFunctionKey)!))]) { _ in
                anchor.popUp(title, hasUserPoster: art.hasUserPoster,
                             canAddToSeries: HomeTitleActions.canAddToSeries(title, home: home)) { perform($0, title) }
                return .handled
            }
        }
    }
}

/// The adaptive grid of tiles. The arrow keys move between tiles (left and right along a row, up and down by a row), Tab reaches
/// them in reading order.
struct HomeWallGrid: View {
    let titles: [HomeTitle]
    let columns: Int
    let tileWidth: CGFloat
    let home: FlayerHomeService
    let perform: (HomeTitleAction, HomeTitle) -> Void
    var openDetail: (HomeTitle, _ byClick: Bool) -> Void = { _, _ in }
    /// The tile of the title page that was just left: it takes keyboard focus once.
    var restoreFocusKey: String?

    @FocusState private var focused: String?
    /// The tile a key press asked for: focus is given again when the tile has been built, because a lazy grid has no view to take
    /// focus for a tile that scrolling has not reached yet.
    @StateObject private var pending = FlayerLocal<String?>(nil)
    /// The grid's frame in the scroll view's coordinates, kept outside the view state (it changes on every scroll step).
    @StateObject private var geometry = HomeWallGeometry()
    @Environment(\.homeWallScroll) private var scroll
    @Environment(\.flayerTextScale) private var textScale

    /// Whether the long episode captions of this grid fit its tiles (with the trailing clearance); if one does not, every tile takes the short form. Only the
    /// captions that have a short form count.
    private var compactCaptions: Bool {
        HomeCaptionFit.needsCompact(longCaptions: titles.filter { $0.compactCaptionText != $0.captionText }.map(\.captionText), width: tileWidth, textScale: textScale)
    }

    var body: some View {
        let compact = compactCaptions
        return LazyVGrid(columns: Array(repeating: GridItem(.fixed(tileWidth), spacing: FlayerMetrics.homeTileGap, alignment: .top), count: max(columns, 1)),
                  alignment: .leading, spacing: FlayerMetrics.homeTileGap) {
            ForEach(titles) { title in
                HomeTile(title: title, compactCaption: compact, home: home, perform: perform, openDetail: openDetail)
                    .id(title.key)
                    .focused($focused, equals: title.key)
                    .onAppear { if pending.value == title.key { focused = title.key; pending.value = nil } }
            }
        }
        .onGeometryChange(for: CGRect.self, of: { $0.frame(in: .named(HomeWallGeometry.space)) }, action: { geometry.frame = $0 })
        .task {
            if let key = restoreFocusKey, titles.contains(where: { $0.key == key }) { pending.value = key; focused = key }
        }
        .focusSection()
        .onChange(of: focused) { _, key in
            // Tab (or a click) moved focus: bring the tile in, as an arrow key does.
            if key == pending.value { pending.value = nil; return }
            guard let key, let index = titles.firstIndex(where: { $0.key == key }), let scroll else { return }
            if let anchor = HomeLayout.revealAnchor(forIndex: index, count: titles.count, columns: columns, gridTop: geometry.frame.minY,
                                                   gridHeight: geometry.frame.height, viewportHeight: scroll.viewportHeight) {
                scroll.scrollTo(key, anchor)
            }
        }
        .onKeyPress(keys: [.leftArrow, .rightArrow, .upArrow, .downArrow]) { press in
            guard let key = focused else { return .ignored }
            let direction: HomeLayout.Direction
            switch press.key {
            case .leftArrow: direction = .left
            case .rightArrow: direction = .right
            case .upArrow: direction = .up
            default: direction = .down
            }
            guard let step = HomeLayout.keyStep(keys: titles.map(\.key), from: key, columns: columns, direction: direction, gridTop: geometry.frame.minY,
                                                gridHeight: geometry.frame.height, viewportHeight: scroll?.viewportHeight ?? 0) else {
                return titles.contains(where: { $0.key == key }) ? .handled : .ignored
            }
            pending.value = step.key
            if let anchor = step.anchor { scroll?.scrollTo(step.key, anchor) }
            focused = step.key
            return .handled
        }
    }
}

/// The wall grid's frame inside the scroll view, as a plain reference so that writing it does not redraw the grid.
final class HomeWallGeometry: ObservableObject {
    static let space = "homeViewport"
    var frame = CGRect.zero
}

/// 最近播放: the section header (its number is the number of tiles under it) and the wall; with few titles the wall keeps its tile size and the opening actions stand
/// beside it (or below it when the column is too narrow), so that the page never looks empty.
struct HomeWallSection: View {
    let titles: [HomeTitle]
    let layout: HomeLayout.Frame
    let home: FlayerHomeService
    let perform: (HomeTitleAction, HomeTitle) -> Void
    let openAction: (HomeOpenAction) -> Void
    var openDetail: (HomeTitle, _ byClick: Bool) -> Void = { _, _ in }
    var restoreFocusKey: String?

    /// The number beside 最近播放 is the number of tiles under the header: on the home page the hero's title is not counted (it is
    /// above, in the banner); on the 最近播放 page every title is a tile.
    nonisolated static func countText(shown: Int) -> String { FL("\(shown) 部") }

    var body: some View {
        VStack(alignment: .leading, spacing: FlayerMetrics.homeBlockGap) {
            if !titles.isEmpty {
                FlayerSectionHeader(title: FL("最近播放"), count: Self.countText(shown: titles.count))
            }
            if HomeLayout.isFewTitles(wallCount: titles.count, frame: layout) {
                few
            } else {
                HomeWallGrid(titles: titles, columns: layout.columns, tileWidth: layout.tileWidth, home: home, perform: perform, openDetail: openDetail, restoreFocusKey: restoreFocusKey)
            }
        }
    }

    @ViewBuilder private var few: some View {
        if titles.isEmpty {
            HomeActionCards(openAction: openAction, axis: layout.innerWidth >= FlayerMetrics.homeFewCardsMin * 2 ? .horizontal : .vertical)
        } else if HomeLayout.cardsBesideWall(innerWidth: layout.innerWidth, wallCount: titles.count, tileWidth: layout.tileWidth) {
            HStack(alignment: .top, spacing: FlayerMetrics.homeFewGap) {
                HomeWallGrid(titles: titles, columns: titles.count, tileWidth: layout.tileWidth, home: home, perform: perform, openDetail: openDetail, restoreFocusKey: restoreFocusKey)
                    .fixedSize()
                HomeActionCards(openAction: openAction, axis: .vertical)
            }
        } else {
            VStack(alignment: .leading, spacing: FlayerMetrics.homeBlockGap) {
                HomeWallGrid(titles: titles, columns: min(titles.count, layout.columns), tileWidth: layout.tileWidth, home: home, perform: perform, openDetail: openDetail, restoreFocusKey: restoreFocusKey)
                HomeActionCards(openAction: openAction, axis: HomeLayout.cardsRowBelowWall(innerWidth: layout.innerWidth) ? .horizontal : .vertical)
            }
        }
    }
}

/// The three opening actions as cards: stacked beside a short wall, or in a row below it.
struct HomeActionCards: View {
    let openAction: (HomeOpenAction) -> Void
    let axis: Axis

    /// The cards of a row share their title height (E4); in a column each card has its own row and needs no sharing.
    @StateObject private var titleHeights = HomeTitleHeights()

    var body: some View {
        Group {
            if axis == .vertical {
                FlayerEqualHeightRow(spacing: FlayerMetrics.homeCardGap, axis: .vertical) { cardViews(fillsHeight: true) }
            } else {
                FlayerEqualHeightRow(spacing: FlayerMetrics.homeCardRowGap) { cardViews(fillsHeight: true) }
            }
        }
        .focusSection()
    }

    @ViewBuilder private func cardViews(fillsHeight: Bool) -> some View {
        ForEach(HomeOpenAction.cards, id: \.rawValue) { action in
            if let card = action.card {
                HomeActionCard(id: action.rawValue, symbol: action.symbol, title: card.title, caption: card.caption, layout: .horizontal,
                               fillsHeight: fillsHeight, group: axis == .horizontal ? titleHeights : nil) { openAction(action) }
            }
        }
    }
}

// MARK: - First launch

/// The first-launch screen: no hero and no wall; the mark, a headline, one line of help and the three actions as vertical cards.
/// Nothing is drawn as a drop box: the whole content area takes a drop, and shows it only while something is over the window.
struct HomeFirstLaunch: View {
    let innerWidth: CGFloat
    let openAction: (HomeOpenAction) -> Void

    @StateObject private var titleHeights = HomeTitleHeights()

    var body: some View {
        VStack(spacing: FlayerMetrics.homeFirstLaunchMarkGap) {
            FlayerBrandImage(size: FlayerMetrics.firstLaunchMark).accessibilityHidden(true)
            Text(FL("今天看点什么？")).flayerFont(.emptyTitle).foregroundStyle(FlayerPalette.textPrimary)
                .padding(.top, FlayerMetrics.homeFirstLaunchTitleTop).multilineTextAlignment(.center)
            Text(FL("把视频、文件夹或网址拖进窗口，或者从下面开始。")).flayerFont(.surfaceBody).foregroundStyle(FlayerPalette.textSecondary)
                .multilineTextAlignment(.center)
            cards
                .frame(maxWidth: FlayerMetrics.homeFirstLaunchCardsWidth)
                .padding(.top, FlayerMetrics.homeFirstLaunchCardsTop)
            Text(FL("看过的视频会以海报的样子留在这里。")).flayerFont(.cardCaption).foregroundStyle(FlayerPalette.textTertiary)
                .padding(.top, FlayerMetrics.homeFirstLaunchHintTop).multilineTextAlignment(.center)
        }
        .frame(maxWidth: .infinity)
    }

    @ViewBuilder private var cards: some View {
        if innerWidth >= FlayerMetrics.homeFirstLaunchCardsWidth * 0.75 {
            FlayerEqualHeightRow(spacing: FlayerMetrics.homeCardRowGap) {
                ForEach(HomeOpenAction.cards, id: \.rawValue) { action in
                    if let card = action.card {
                        HomeActionCard(id: action.rawValue, symbol: action.symbol, title: card.title, caption: card.caption, layout: .vertical,
                                       fillsHeight: true, group: titleHeights) { openAction(action) }
                    }
                }
            }
        } else {
            HomeActionCards(openAction: openAction, axis: .vertical)
        }
    }
}

// MARK: - Live rooms

/// 最近直播间: a compact list of the rooms played recently, one row each (platform dot, room name, platform name).
struct HomeLiveRooms: View {
    let rooms: [(LibraryItem, FlayerLivePlatformInfo)]
    let open: (LibraryItem) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: FlayerSpace.sm) {
            FlayerSectionHeader(title: FL("最近直播间"), count: nil)
            VStack(spacing: FlayerMetrics.homeSidebarRowGap) {
                ForEach(rooms, id: \.0.id) { item, platform in
                    HomeLiveRoomRow(item: item, platform: platform) { open(item) }
                }
            }
        }
    }
}

private struct HomeLiveRoomRow: View {
    let item: LibraryItem
    let platform: FlayerLivePlatformInfo
    let action: () -> Void
    @StateObject private var hovering = FlayerLocal(false)

    private var shape: RoundedRectangle { RoundedRectangle(cornerRadius: FlayerRadius.control, style: .continuous) }

    var body: some View {
        Button(action: action) {
            HStack(spacing: FlayerSpace.md) {
                FlayerBrandDot(hex: platform.brandColorHex, size: FlayerMetrics.homeLiveDot)
                Text(item.title.isEmpty ? item.url.host ?? item.url.absoluteString : item.title)
                    .flayerFont(.rowLabel).foregroundStyle(FlayerPalette.textPrimary).lineLimit(1)
                Spacer(minLength: FlayerSpace.md)
                Text(platform.displayName).flayerFont(.cardCaption).foregroundStyle(FlayerPalette.textSecondary).lineLimit(1)
            }
            .padding(.horizontal, FlayerMetrics.homeLiveRowPadding)
            .frame(maxWidth: .infinity, minHeight: FlayerMetrics.sidebarRowHeight, alignment: .leading)
            .background(shape.fill(hovering.value ? AnyShapeStyle(FlayerPalette.quietFill) : AnyShapeStyle(Color.clear)))
            .contentShape(shape)
        }
        .buttonStyle(FlayerPressStyle(focusShape: .rounded(FlayerRadius.control))).focusEffectDisabled()
        .onHover { hovering.value = $0 }
        .help(item.url.absoluteString)
        .accessibilityLabel(FL("\(platform.displayName)：\(item.title)"))
    }
}

/// Which form of a poster caption a grid shows (E1, round 2c decision D). Pure, so that the choice can be tested.
enum HomeCaptionFit {
    /// The room a caption has inside a tile `width` wide: the caption sits flush with the poster edge (the title does too) and keeps
    /// `FlayerSpace.sm` of clearance on the trailing side, so a caption never touches the tile edge.
    static func room(forTileWidth width: CGFloat) -> CGFloat { width - FlayerSpace.sm }

    /// `long` when it fits the room of a tile `width` wide on one line in the tile caption's font, else `compact`. Simplified Chinese,
    /// a tile of unknown width (0) and a caption without a short form (compact == long) always keep `long`.
    static func text(long: String, compact: String, width: CGFloat, textScale: CGFloat = 1) -> String {
        guard compact != long, width > 0, FlayerL10n.current != .zhHans else { return long }
        let font = FlayerFit.nsFont(.cardCaption, scale: textScale)
        return FlayerFit.textWidth(long, font: font) <= room(forTileWidth: width) ? long : compact
    }

    /// Whether a grid of tiles `width` wide takes the short form: when any of its long captions (only those that have a short form
    /// are passed in, from every title of the grid, scrolled out of view or not) does not fit the room of a tile on one line. One
    /// decision for the grid, so the form changes only with the window width or the set of titles, never while scrolling or playing.
    /// Simplified Chinese and a width of 0 never do.
    static func needsCompact(longCaptions: [String], width: CGFloat, textScale: CGFloat = 1) -> Bool {
        guard width > 0, FlayerL10n.current != .zhHans else { return false }
        let font = FlayerFit.nsFont(.cardCaption, scale: textScale)
        let room = room(forTileWidth: width)
        return Set(longCaptions).contains { !$0.isEmpty && FlayerFit.textWidth($0, font: font) > room }
    }
}

extension HomeCaption {
    /// The short form for a tile too narrow for `text` ("S1 · E4"): only a caption with both a season and an episode has one; every
    /// other caption is as short as it gets and returns `text`.
    var compactText: String {
        if case .episode(let season?, let episode?) = self, season > 0 { return FL("第 \(season) 季 · 第 \(episode) 集", context: "compact") }
        if case .seriesFilm = self { return FL("剧场版") }
        return text
    }
}

extension HomeTitle {
    /// The caption for a narrow tile (see `HomeCaption.compactText`).
    var compactCaptionText: String { caption.compactText }
}
