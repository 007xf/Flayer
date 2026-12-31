import AppKit
import SwiftUI

// MARK: - What a press does

extension CinemaPosterRule {
    /// What a press on a poster does, from the click count of the mouse event behind it (0 for a key or VoiceOver). A second click
    /// of a double-click is the rule's double click; a press without a mouse click opens the detail without arming the double click.
    static func press(clickCount: Int, on surface: Surface) -> Outcome {
        if clickCount >= 2 { return outcome(.doubleClick, on: surface) }
        let outcome = outcome(.click, on: surface)
        if clickCount <= 0, case .openDetail = outcome { return .openDetail(armsDoubleClick: false) }
        return outcome
    }

    /// What Return does on a poster (⌘Return plays on both surfaces).
    static func pressReturn(command: Bool, on surface: Surface) -> Outcome { outcome(command ? .commandReturn : .returnKey, on: surface) }
}

/// Runs the actions of a poster's menu (`CinemaPageRules.tileMenu`) on the page's actions.
enum CinemaTileRunner {
    static func run(_ action: CinemaPageRules.TileAction, on title: CinemaTitle, with actions: CinemaPageActions) {
        switch action {
        case .play: actions.play(title, false)
        case .playFromStart: actions.play(title, true)
        case .openDetail: actions.openDetail(title, false)
        case .toggleMyList: actions.toggleMyList(title)
        case .markWatched(let watched): actions.markWatched(title, watched)
        case .remove: actions.remove(title)
        }
    }
}

/// One title of a shelf. The shelf is part of the identity of its focus (a title may sit in several shelves).
struct CinemaShelfItem: Identifiable, Equatable {
    let title: CinemaTitle
    let shelfID: String
    var id: String { title.id }
    var focusID: CinemaFocusID { .tile(title.id, shelf: shelfID) }
}

// MARK: - The tile

/// A poster of the shelves and of the wall (spec 1.2.6): the design system's tile with the cinema's caption, chips, menu and click
/// rule. The poster comes from `artwork`; the body never reads the session.
struct CinemaTile: View {
    let title: CinemaTitle
    let surface: CinemaPosterRule.Surface
    var isOpening = false
    var historyOn = true
    /// The tile has the keyboard focus (the info button shows then).
    var isFocused = false
    let artwork: CinemaArtwork
    let actions: CinemaPageActions
    /// The page's keyboard focus and what this poster is called in it.
    var focus: FocusState<CinemaFocusID?>.Binding?
    var focusID: CinemaFocusID?

    @StateObject private var art: FlayerLocal<HomeArt>
    @StateObject private var hovering = FlayerLocal(false)
    @StateObject private var clicks = HomePosterClicks()
    @Environment(\.flayerHoverOverride) private var hoverOverride
    @Environment(\.flayerReduceMotion) private var reduceMotion
    @Environment(\.flayerSnapshot) private var snapshot

    init(title: CinemaTitle, surface: CinemaPosterRule.Surface, isOpening: Bool = false, historyOn: Bool = true, isFocused: Bool = false,
         artwork: CinemaArtwork, actions: CinemaPageActions, focus: FocusState<CinemaFocusID?>.Binding? = nil, focusID: CinemaFocusID? = nil) {
        self.title = title
        self.surface = surface
        self.isOpening = isOpening
        self.historyOn = historyOn
        self.isFocused = isFocused
        self.artwork = artwork
        self.actions = actions
        self.focus = focus
        self.focusID = focusID
        _art = StateObject(wrappedValue: FlayerLocal(artwork.start(title).art))
    }

    private var isHovering: Bool { hoverOverride ?? hovering.value }
    private var showsInfoButton: Bool { CinemaPosterRule.hasInfoButton(on: surface) && (isHovering || isFocused) && !isOpening }

    private var spokenValue: String {
        let base = CinemaPageRules.spokenValue(title)
        return isOpening ? (base.isEmpty ? FL("正在打开…") : base + ", " + FL("正在打开…")) : base
    }

    var body: some View {
        // The tile owns `clicks`, so the closures take what they need and not the tile: it would keep itself and its picture.
        clicks.openDetail = { [title, actions] in actions.openDetail(title, $0) }
        clicks.play = { [title, actions] in actions.play(title, false) }
        return FlayerPosterTile(
            title: title.title, caption: CinemaPageRules.caption(title), image: art.value.image,
            progress: CinemaPageRules.hasProgress(title) ? title.watchProgress : nil, isFinished: CinemaPageRules.isFinished(title),
            placeholderSymbol: CinemaArtwork.placeholderSymbol(for: title), help: title.title,
            playOnHover: CinemaPosterRule.hasHoverPlay(on: surface) ? {
                if HomePosterClickResolver.playsFromHoverButton(clickCount: HomePosterClickResolver.clickCount(of: NSApp.currentEvent)) { actions.play(title, false) }
            } : nil,
            pictureChip: chip, spokenValueOverride: spokenValue,
            extraActions: CinemaPageRules.tileSpokenActions(for: title, on: surface).map { item in
                FlayerTileAction(title: item.title) { CinemaTileRunner.run(item.action, on: title, with: actions) }
            },
            action: press)
            .accessibilityHint(CinemaPageRules.posterHint(on: surface))
            .overlay(alignment: CinemaPageRules.isFinished(title) ? .topLeading : .topTrailing) { infoButton }
            .disabled(isOpening)
            .overlay(alignment: .top) { openingMark }
            .onHover { hovering.value = $0 }
            // The menu and the keys go around the stop: a view hears only the keys of a focus that is its own or inside it.
            .cinemaStop(focus, focusID)
            .contextMenu { menu }
            .onKeyPress(keys: [.return], phases: .down) { press in
                guard !isOpening else { return .handled }
                perform(CinemaPosterRule.pressReturn(command: press.modifiers.contains(.command), on: surface))
                return .handled
            }
            .onKeyPress(keys: [.space], phases: .down) { _ in
                guard !isOpening else { return .handled }
                perform(CinemaPosterRule.outcome(.space, on: surface))
                return .handled
            }
            .task(id: title.id) {
                for await update in artwork.updates(title, false) {
                    if Task.isCancelled { break }
                    if art.value.image === update.image { art.value = update; continue }
                    withAnimation(FlayerMotion.optional(FlayerMotion.standard, reduceMotion: reduceMotion)) { art.value = update }
                }
            }
    }

    private func press() { perform(CinemaPosterRule.press(clickCount: HomePosterClickResolver.clickCount(of: NSApp.currentEvent), on: surface)) }

    private func perform(_ outcome: CinemaPosterRule.Outcome) {
        switch outcome {
        case .openDetail(let arm): actions.openDetail(title, arm)
        case .play: actions.play(title, false)
        case .nothing: break
        }
    }

    // MARK: Pieces

    private var chip: ((Bool) -> AnyView)? {
        switch CinemaPageRules.availability(title) {
        case .available: return nil
        case .offlineVolume:
            return posterChip(text: FL("离线磁盘", context: "poster"), tone: .neutral, symbol: "externaldrive.badge.xmark")
        case .unavailable:
            return posterChip(text: FL("暂时不可用", context: "poster"), tone: .warning)
        }
    }

    /// The chip over the poster: the badge with its text, or its symbol alone when the text is wider than the picture less the
    /// inset on both sides. A badge without a symbol of its own uses a warning triangle for the short form.
    private func posterChip(text: String, tone: FlayerBadge.Tone, symbol: String? = nil) -> (Bool) -> AnyView {
        { _ in AnyView(ViewThatFits(in: .horizontal) {
            FlayerBadge(text: text, tone: tone, symbol: symbol)
            CinemaChipSymbol(symbol: symbol ?? "exclamationmark.triangle.fill", isWarning: tone == .warning)
        }
        .background(Capsule().fill(FlayerPalette.OnVideo.solidPanel)).flayerFamilyRoot(.onVideo)
        .flayerLayoutProbe("cinema.tile.availability").flayerPosterCornerPadding(FlayerMetrics.posterBadgeInset)) }
    }

    /// Made when it fades in and gone once it has faded out: a hidden one on every poster was a quarter of the work of a new row of the wall.
    @ViewBuilder private var infoButton: some View {
        if CinemaPosterRule.hasInfoButton(on: surface) {
            ZStack {
                if showsInfoButton {
                    FlayerIconButton(symbol: "info.circle", label: FL("查看详情"), size: FlayerMetrics.rowButton,
                                     tint: FlayerPalette.OnImage.text) { actions.openDetail(title, false) }
                        .background(Circle().fill(FlayerPalette.OnVideo.solidPanel))
                        .flayerFamilyRoot(.onVideo)
                        .padding(FlayerMetrics.posterBadgeInset)
                        .transition(.opacity)
                }
            }
            .animation(FlayerMotion.optional(FlayerMotion.quick, reduceMotion: reduceMotion), value: showsInfoButton)
            .accessibilityHidden(true)
        }
    }

    /// The spinner over the middle of the picture while the title opens.
    /// Drawn in `FlayerPalette.OnImage.text` over `FlayerPalette.OnVideo.solidPanel` so its contrast matches
    /// the surrounding on-image badges in both light and dark appearances (AppKit's `NSProgressIndicator`
    /// renders muted mid-grey spokes that fall below 3:1 on the dark disc).
    @ViewBuilder private var openingMark: some View {
        if isOpening {
            GeometryReader { proxy in
                CinemaOpeningSpinner(animate: !reduceMotion && snapshot == nil)
                    .frame(width: FlayerMetrics.rowButton, height: FlayerMetrics.rowButton)
                    .background(Circle().fill(FlayerPalette.OnVideo.solidPanel))
                    .flayerFamilyRoot(.onVideo)
                    .frame(width: proxy.size.width, height: proxy.size.width / FlayerMetrics.posterAspect)
            }
            .allowsHitTesting(false)
            .accessibilityHidden(true)
        }
    }

    @ViewBuilder private var menu: some View {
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

/// The symbol of a poster chip alone, in the capsule of a neutral or warning `FlayerBadge`.
private struct CinemaChipSymbol: View {
    let symbol: String
    let isWarning: Bool

    var body: some View {
        Image(systemName: symbol).flayerFont(size: FlayerMetrics.badgeGlyph, weight: .bold)
            .padding(.horizontal, FlayerSpace.gap).padding(.vertical, FlayerSpace.xxs)
            .frame(minHeight: FlayerMetrics.badgeHeight)
            .foregroundStyle(isWarning ? AnyShapeStyle(FlayerPalette.warningText) : AnyShapeStyle(FlayerPalette.textSecondary))
            .background(Capsule().fill(isWarning ? AnyShapeStyle(FlayerPalette.warning.opacity(FlayerBadge.tintFillOpacity))
                                                 : AnyShapeStyle(FlayerPalette.fillSubtle)))
            .overlay(Capsule().strokeBorder(FlayerPalette.hairline, lineWidth: FlayerMetrics.hairlineWidth))
            .fixedSize()
    }
}

/// High-contrast white spinner over a dark poster disc (`FlayerPalette.OnImage.text` on `FlayerPalette.OnVideo.solidPanel`).
private struct CinemaOpeningSpinner: View {
    let animate: Bool

    var body: some View {
        if animate {
            TimelineView(.animation) { context in
                ring(degrees: context.date.timeIntervalSinceReferenceDate.truncatingRemainder(dividingBy: 0.9) / 0.9 * 360 - 90)
            }
        } else {
            ring(degrees: -90)
        }
    }

    private func ring(degrees: Double) -> some View {
        ZStack {
            Circle()
                .stroke(FlayerPalette.OnImage.text.opacity(0.24), lineWidth: FlayerMetrics.vodBusySpinnerLine)
            Circle()
                .trim(from: 0, to: FlayerMetrics.vodBusySpinnerArc)
                .stroke(FlayerPalette.OnImage.text, style: StrokeStyle(lineWidth: FlayerMetrics.vodBusySpinnerLine, lineCap: .round))
                .rotationEffect(.degrees(degrees))
        }
        .frame(width: FlayerMetrics.vodBusySpinnerSize, height: FlayerMetrics.vodBusySpinnerSize)
    }
}

// MARK: - The wall

/// The poster wall and the grid of a filter or search: tiles of a fixed width in as many columns as the layout gives (spec 1.2.5).
struct CinemaWallGrid: View {
    let titles: [CinemaTitle]
    let layout: HomeLayout.Frame
    let surface: CinemaPosterRule.Surface
    let openingTitleID: String?
    let historyOn: Bool
    let focused: CinemaFocusID?
    let artwork: CinemaArtwork
    let actions: CinemaPageActions
    let focus: FocusState<CinemaFocusID?>.Binding
    /// A tile that shows its hover-only control as if the pointer were over it (the render fixture).
    var forcedHoverTitleID: String?
    /// A tile has been built (the page gives it the focus it asked for).
    var tileAppeared: (CinemaFocusID) -> Void = { _ in }
    /// It has been taken away again (it scrolled far out of sight).
    var tileGone: (CinemaFocusID) -> Void = { _ in }

    static func columns(_ layout: HomeLayout.Frame) -> [GridItem] {
        Array(repeating: GridItem(.fixed(layout.tileWidth), spacing: FlayerMetrics.homeTileGap, alignment: .top), count: max(layout.columns, 1))
    }

    @Environment(\.roomFrame) private var frame

    /// The posters of the window's layout; without one (a panel, a test) those of the column.
    private var items: [GridItem] {
        guard let frame else { return Self.columns(layout) }
        return Array(repeating: GridItem(.fixed(frame.wall.posterWidth), spacing: frame.pictureGap, alignment: .top), count: frame.wall.columns)
    }

    var body: some View {
        LazyVGrid(columns: items, alignment: .leading, spacing: frame?.pictureGap ?? FlayerSpace.xl) {
            ForEach(titles) { title in
                CinemaTile(title: title, surface: surface, isOpening: openingTitleID == title.id, historyOn: historyOn,
                           isFocused: focused == .tile(title.id), artwork: artwork, actions: actions, focus: focus, focusID: .tile(title.id))
                    .cinemaForcedHover(forcedHoverTitleID == title.id)
                    .onAppear { tileAppeared(.tile(title.id)) }
                    .onDisappear { tileGone(.tile(title.id)) }
            }
        }
        .focusSection()
    }
}

extension View {
    /// A poster is a stop of the arrow keys whether or not the system's keyboard navigation reaches buttons, like every picture of the
    /// room. The ring is drawn here, because the button inside no longer has the focus itself. What answers a key goes after this.
    @ViewBuilder fileprivate func cinemaStop(_ focus: FocusState<CinemaFocusID?>.Binding?, _ id: CinemaFocusID?) -> some View {
        if let focus, let id {
            focusable(false)
                .focusable()
                .focused(focus, equals: id)
                .focusEffectDisabled()
                .overlay(alignment: .top) {
                    Color.clear.aspectRatio(FlayerMetrics.posterAspect, contentMode: .fit)
                        .overlay { FlayerFocusRing(shape: .rounded(RoomMetrics.posterRadius), isFocused: focus.wrappedValue == id) }
                        .allowsHitTesting(false)
                }
        } else {
            self
        }
    }

    /// Draws the hover-only controls as if the pointer were over this view (the render fixtures); no change when `on` is false.
    @ViewBuilder func cinemaForcedHover(_ on: Bool) -> some View {
        if on { environment(\.flayerHoverOverride, true) } else { self }
    }
}
