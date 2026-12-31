import SwiftUI

// What lies on the film while the pointer is over it: text and signs directly on the picture, which goes dark towards the edges they
// stand on. Every view here reads only what it draws, and none of them looks at the film while the camera is still on its way into it
// (`FlayerUIState.controlsWait`): they are laid out once, when it has arrived.

/// The controls as one: shown and hidden by the one decision (`FlayerSession.controlsShown`).
struct PlayerFade<Content: View>: View {
    let session: FlayerSession
    /// The pointer over these keeps them.
    var holdsPointer = false
    @ViewBuilder let content: Content
    @Environment(\.flayerReduceMotion) private var reduceMotion

    var body: some View {
        let shown = !session.ui.controlsWait() && session.controlsShown
        // Released on the way into the film, before it lights up: they are there at once and come up with the picture.
        let lights = session.ui.roomLights, isDark = lights.isDriven && lights.current.player == 0
        content
            // What they show has its newest state before they fade in; it does not slide there.
            .animation(nil, value: shown)
            .opacity(shown ? 1 : 0)
            .animation(isDark ? nil : FlayerMotion.adaptive(FlayerMotion.chrome, reduceMotion: reduceMotion), value: shown)
            .onHover { if holdsPointer { session.ui.pointerInsideChrome = $0 } }
    }
}

/// The picture going dark towards its lower and upper edge.
struct PlayerShades: View {
    var body: some View {
        // Laid over what the window gives, not stacked: in a low window the two overlap instead of making the player higher than it.
        Color.clear
            .overlay(alignment: .top) {
                LinearGradient(stops: RoomPalette.playerTopStops, startPoint: .top, endPoint: .bottom).frame(height: RoomMetrics.playerTopShade)
            }
            .overlay(alignment: .bottom) {
                LinearGradient(stops: RoomPalette.playerBottomStops, startPoint: .top, endPoint: .bottom).frame(height: RoomMetrics.playerBottomShade)
            }
            .clipped()
            .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
}

/// A sign directly on the picture: no ground, a little larger under the pointer.
struct PlayerSign: View {
    let symbol: String
    let label: String
    /// How much of the symbol is lit (the waves of the speaker).
    var variableValue: Double?
    var glyph: CGFloat = RoomMetrics.playerSeekGlyph
    var size: CGFloat = RoomMetrics.playerSign
    var isEnabled = true
    let action: () -> Void
    @StateObject private var hovering = FlayerLocal(false)
    @Environment(\.flayerReduceMotion) private var reduceMotion

    var body: some View {
        Button(action: action) {
            Image(systemName: symbol, variableValue: variableValue)
                .font(.flayerGlyph(glyph, weight: .semibold))
                .foregroundStyle(isEnabled ? FlayerPalette.OnVideo.text : FlayerPalette.OnVideo.textDisabled())
                .frame(width: size, height: size)
                .contentShape(Rectangle())
                .contentTransition(.symbolEffect(.replace))
                .opacity(!isEnabled || hovering.value ? 1 : RoomPalette.playerSignRest)
                .scaleEffect(hovering.value && isEnabled && !reduceMotion ? RoomMetrics.playerSignHover : 1)
                .animation(FlayerMotion.adaptive(FlayerMotion.quick, reduceMotion: reduceMotion), value: hovering.value)
        }
        .buttonStyle(FlayerPressStyle(focusShape: .circle)).focusEffectDisabled()
        .disabled(!isEnabled)
        .onHover { hovering.value = $0 }
        .help(label)
        .accessibilityLabel(label)
    }
}

/// Words on the picture that do something.
struct PlayerTextButton: View {
    let title: String
    var opacity: Double = 1
    var padding: CGFloat = RoomMetrics.playerWordPadding
    var isEnabled = true
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Text(title).flayerFont(.roomButton).foregroundStyle(FlayerPalette.OnVideo.text)
                .lineLimit(1).fixedSize()
                .opacity(isEnabled ? opacity : FlayerDisabledLook.controlOpacity)
                .padding(.horizontal, padding)
                .frame(minHeight: RoomMetrics.playerWordHeight)
                .contentShape(Rectangle())
        }
        .buttonStyle(FlayerPressStyle(focusShape: .rounded(RoomMetrics.fieldRadius))).focusEffectDisabled()
        .disabled(!isEnabled)
    }
}

// MARK: - The film's name

/// One fact of the line under the title; `help` says why where that is worth knowing (HDR shown as SDR).
struct PlayerFact: Equatable {
    /// What becomes of it in a narrow window: it stays, it is shortened, or it is the first to go.
    enum WhenNarrow { case stays, shortens, goes }
    var text: String
    var help: String?
    var room = WhenNarrow.stays
}

/// The title of what plays beside the back button, and behind it on the same line the few facts of the moment; everything else about the
/// file is in 媒体信息. Notices, lists and what is said in the middle all begin lower, so it gives way to none of them.
struct PlayerTitleBlock: View {
    let session: FlayerSession
    private var model: FlayerPlayerModel { session.model }

    var body: some View {
        if !session.ui.controlsWait() {
            let state = titleState
            PlayerTitleLine {
                if let title = state.title {
                    Text(title).flayerFont(.roomWord).foregroundStyle(FlayerPalette.OnVideo.text)
                        .lineLimit(1).truncationMode(.middle)
                        .flayerFullText(title)
                        .flayerLayoutProbe("player.top.title")
                }
                facts(state)
            }
            // The words lie on the picture: a press on them is one on the picture, and the pointer over them keeps them.
            .modifier(PlayerPicturePress(session: session))
            .onHover { session.ui.pointerInsideChrome = $0 }
            .frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)
        }
    }

    private var titleState: PlayerTitlePillState {
        let chapter = model.currentChapterIndex.flatMap { model.chapters.indices.contains($0) ? model.chapters[$0].title : nil }
        let mediaTitle = model.media?.title, roomTitle = model.live?.roomTitle
        let duplicatesBackdrop = AudioOnlyBackdrop.isShown(in: session) && (roomTitle == nil || roomTitle == mediaTitle)
        return PlayerTitlePillState(title: duplicatesBackdrop ? nil : (roomTitle ?? mediaTitle), chapter: chapter, live: model.live != nil,
                                    hasMedia: model.media != nil, externalPlayback: session.controller.route.externalPlaybackActive)
    }

    @ViewBuilder private func facts(_ state: PlayerTitlePillState) -> some View {
        let facts = MediaFacts.now(model: model, hdr: session.controller.hdrPresentation, route: session.controller.route)
        let names = facts.filter { $0.room != .goes }
        // First how many watch goes, then the names are shortened, then only that it is live is left beside the translation, and at last the
        // translation alone: that one does something.
        ViewThatFits(in: .horizontal) {
            line(state, facts, whole: true)
            line(state, names, whole: false)
            if state.live { line(PlayerTitlePillState(title: nil, chapter: nil, live: true, hasMedia: true, externalPlayback: false), [], whole: true) }
            // Without one this takes no room at all.
            HStack(spacing: 0) { TranslationNote(session: session, isWhole: false) }
        }
        .flayerFont(.roomCaption).monospacedDigit()
        .foregroundStyle(FlayerPalette.OnVideo.text.opacity(RoomPalette.playerMeta))
        .lineLimit(1)
    }

    /// `whole`: at its full width or not at all; otherwise the names take what is left.
    private func line(_ state: PlayerTitlePillState, _ facts: [PlayerFact], whole: Bool) -> some View {
        HStack(spacing: FlayerSpace.md) {
            if state.live || state.chapter != nil || !facts.isEmpty {
                words(state, facts, whole: whole).accessibilityElement(children: .combine)
            }
            TranslationNote(session: session)
        }
    }

    private func words(_ state: PlayerTitlePillState, _ facts: [PlayerFact], whole: Bool) -> some View {
        let least: CGFloat? = whole ? nil : RoomMetrics.playerNameLeast
        return HStack(spacing: 0) {
            if state.live { Text(FL("正在直播")).fixedSize().flayerLayoutProbe("player.top.live") }
            if let chapter = state.chapter {
                // Alone beside the back button its name would read as what the button leads to.
                if state.title == nil && !state.live { Text(FL("章节")).fixedSize().flayerLayoutProbe("player.top.chapterWord") }
                dot(state.live || state.title == nil)
                Text(chapter).truncationMode(.tail).fixedSize(horizontal: whole, vertical: true).frame(idealWidth: least).flayerLayoutProbe("player.top.chapter")
            }
            if !facts.isEmpty {
                HStack(spacing: 0) {
                    ForEach(Array(facts.enumerated()), id: \.offset) { index, fact in
                        dot(index > 0 || state.live || state.chapter != nil)
                        Text(fact.text).truncationMode(.tail).fixedSize(horizontal: whole || fact.room != .shortens, vertical: true)
                            .frame(idealWidth: fact.room == .shortens ? least : nil)
                            .help(fact.help ?? "").accessibilityHint(fact.help ?? "")
                            .flayerLayoutProbe("player.top.fact.\(fact.room)")
                    }
                }
                .flayerLayoutProbe("player.top.badges")
            }
        }
    }

    @ViewBuilder private func dot(_ shown: Bool) -> some View {
        if shown { Text(verbatim: "  ·  ").fixedSize().accessibilityHidden(true) }
    }
}

/// The name and its facts on one baseline. Without room for both the facts give way first, down to their share of the line, and then the
/// name is shortened.
struct PlayerTitleLine: Layout {
    var gap = RoomMetrics.playerTitleGap

    /// The room for the name, what is offered to the facts, and what they take of it.
    static func split(_ room: CGFloat, gap: CGFloat, name: CGFloat, facts: CGFloat, taken: (CGFloat) -> CGFloat) -> (name: CGFloat, offered: CGFloat, taken: CGFloat) {
        if name + (facts > 0 ? gap : 0) + facts <= room { return (name, facts, facts) }
        let offered = max(min(facts, (room * RoomMetrics.playerFactsShare).rounded(.down)), room - gap - name, 0), taken = taken(offered)
        return (max(min(name, room - (taken > 0 ? taken + gap : 0)), 0), offered, taken)
    }

    private func width(_ part: LayoutSubview, in room: CGFloat?) -> CGFloat { part.sizeThatFits(.init(width: room, height: nil)).width.rounded(.up) }

    private func split(_ room: CGFloat, _ parts: Subviews) -> (name: CGFloat, offered: CGFloat, taken: CGFloat) {
        guard let facts = parts.last else { return (0, 0, 0) }
        guard parts.count > 1 else { return (0, room, width(facts, in: room)) }
        return Self.split(room, gap: gap, name: width(parts[0], in: nil), facts: width(facts, in: nil)) { width(facts, in: $0) }
    }

    /// Each part with its place in the line, and how far the baseline is from the top.
    private func line(_ room: CGFloat, _ parts: Subviews) -> (parts: [(part: LayoutSubview, x: CGFloat, offer: ProposedViewSize, base: CGFloat)], size: CGSize, base: CGFloat) {
        let split = split(room, parts)
        var placed: [(LayoutSubview, CGFloat, ProposedViewSize, CGFloat)] = [], base: CGFloat = 0, under: CGFloat = 0, end: CGFloat = 0
        for (index, part) in parts.enumerated() {
            let isName = index < parts.count - 1
            // Facts that take nothing are still placed: a part left out would be drawn in the middle of the line, at its own size.
            let isNothing = !isName && split.taken == 0
            let offer = ProposedViewSize(width: isName ? split.name : split.offered, height: nil), dimensions = part.dimensions(in: offer)
            let x = end > 0 && !isNothing ? end + gap : end
            placed.append((part, x, offer, dimensions[.firstTextBaseline]))
            base = max(base, dimensions[.firstTextBaseline]); under = max(under, dimensions.height - dimensions[.firstTextBaseline])
            // A shortened name is whole letters, so mostly a little less than its room: the facts follow what is there.
            end = x + min(width(part, in: offer.width), isName ? split.name : split.taken)
        }
        return (placed, CGSize(width: end, height: base + under), base)
    }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize { line(proposal.width ?? .infinity, subviews).size }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        let line = line(proposal.width ?? .infinity, subviews)
        for part in line.parts { part.part.place(at: CGPoint(x: bounds.minX + part.x, y: bounds.minY + line.base - part.base), proposal: part.offer) }
    }
}

/// A translation under way or one that failed, as words beside the facts; a press opens the sheet it was started from.
struct TranslationNote: View {
    let session: FlayerSession
    var isWhole = true

    var body: some View {
        if let job = TranslationPill.shownJob(in: session) {
            let note = Self.note(job)
            Button { session.ui.overlay = .translate } label: {
                Text(note.text).flayerFont(.roomCaption).monospacedDigit().lineLimit(1).fixedSize(horizontal: isWhole, vertical: true)
                    .foregroundStyle(note.failed ? AnyShapeStyle(FlayerPalette.warningText) : AnyShapeStyle(FlayerPalette.OnVideo.text.opacity(RoomPalette.playerMeta)))
                    .contentShape(Rectangle())
            }
            .buttonStyle(FlayerPlainButtonStyle(focusShape: .rounded(RoomMetrics.fieldRadius))).focusEffectDisabled()
            .help(note.help)
            .accessibilityLabel(note.text).accessibilityHint(note.help)
            .flayerLayoutProbe("player.top.translation")
        }
    }

    static func note(_ job: FlayerTranslationJob) -> (text: String, help: String, failed: Bool) {
        if case .failed(let error) = job.state { return (FL("翻译失败"), error.message, true) }
        let fraction = job.totalSegments > 0 ? Double(job.completedSegments) / Double(job.totalSegments) : 0
        return (job.state == .preparing ? FL("准备翻译…") : FL("翻译中 \(Int(fraction * 100))%"), "\(job.sourceName) → \(job.targetLanguage)", false)
    }
}

// MARK: - The four words

/// 章节 字幕 声音 画面, or in a narrow window the one word 选项. An open one keeps its light and the others step back.
struct PlayerWords: View {
    let session: FlayerSession
    /// The row has no room for the four (`TransportBarView.fit`).
    let isNarrow: Bool
    /// Not even for the one word: a sign stands for it.
    var isSign = false
    var spacing = RoomMetrics.playerRowGap

    var body: some View {
        let waits = session.ui.controlsWait()
        let isLive = !waits && session.model.live != nil
        if isNarrow {
            options
        } else {
            HStack(spacing: spacing) {
                ForEach(PlayerWord.allCases) { PlayerWordButton(session: session, word: $0, isLive: isLive) }
            }
        }
    }

    private var options: some View {
        Group {
            if isSign {
                PlayerSign(symbol: "slider.horizontal.3", label: FL("选项")) { session.ui.toggleInspector() }
            } else {
                PlayerTextButton(title: FL("选项")) { session.ui.toggleInspector() }
            }
        }
            .accessibilityAddTraits(session.ui.inspectorVisible ? .isSelected : [])
            .preference(key: PlayerWordsFoldedKey.self, value: true)
            .flayerLayoutProbe("player.transport.options")
    }
}

struct PlayerWordsFoldedKey: PreferenceKey {
    static let defaultValue = false
    static func reduce(value: inout Bool, nextValue: () -> Bool) { value = value || nextValue() }
}

private struct PlayerWordButton: View {
    let session: FlayerSession
    let word: PlayerWord
    let isLive: Bool
    @StateObject private var hovering = FlayerLocal(false)
    @Environment(\.flayerIncreaseContrast) private var increaseContrast

    var body: some View {
        let open = session.ui.inspectorVisible
        let current = open && PlayerWord(tab: session.ui.inspectorTab) == word
        PlayerTextButton(title: word.title(isLive: isLive),
                         opacity: RoomPalette.playerWord(open: open, isCurrent: current, hovering: hovering.value, increasedContrast: increaseContrast)) {
            session.ui.press(word, isLive: session.model.live != nil)
        }
        .onHover { hovering.value = $0 }
        .accessibilityAddTraits(current ? .isSelected : [])
        .flayerLayoutProbe("player.transport.word.\(word.rawValue)")
    }
}

// MARK: - The open list

/// The right side of the picture with the list of a word: the list itself, and an area as high as the window that keeps
/// every click and every turn of the wheel from the film. A click beside the rows closes the list.
struct PlayerListLayer: View {
    let session: FlayerSession
    @Environment(\.flayerTextScale) private var textScale
    @Environment(\.flayerReduceMotion) private var reduceMotion

    /// How much of the window's right side belongs to the list.
    static func column(scale: CGFloat) -> CGFloat { FlayerMetrics.inspectorWidth(scale: scale) + trailing }
    /// The bands of light of the list end at the margin of the controls.
    static let trailing: CGFloat = RoomMetrics.playerMargin

    /// The same in a window of this width: a very small one is not as wide as the column.
    static func column(scale: CGFloat, window: CGFloat) -> CGFloat {
        let place = place(scale: scale, window: window)
        return place.width + place.trailing
    }

    static func place(scale: CGFloat, window: CGFloat) -> (width: CGFloat, trailing: CGFloat) {
        let whole = FlayerMetrics.inspectorWidth(scale: scale)
        if window >= whole + trailing + FlayerSpace.md { return (whole, trailing) }
        return (max(min(whole, window - FlayerSpace.lg * 2), 0), FlayerSpace.lg)
    }

    /// In a window this low the list has the whole height, and the title, the line and the row give way to it.
    static func isLow(_ height: CGFloat) -> Bool { height < RoomMetrics.playerListLow }

    /// The room above the list. In a low window it goes up beside the back button; where it is as wide as the window, under it.
    static func top(window: CGSize, scale: CGFloat) -> CGFloat {
        let backEnd = RoomMetrics.playerBack.x + RoomMetrics.playerBackButton + FlayerSpace.sm
        if isLow(window.height) {
            return window.width - column(scale: scale, window: window.width) >= backEnd ? FlayerSpace.md
                : RoomMetrics.playerBack.y + RoomMetrics.playerBackButton + FlayerSpace.xs
        }
        return window.width < RoomMetrics.playerNarrow ? RoomMetrics.playerListTopNarrow : RoomMetrics.playerListTop
    }

    var body: some View {
        let open = !session.ui.controlsWait() && session.listIsOpen, shown = open && session.listShown
        GeometryReader { proxy in layer(in: proxy.size, open: open, shown: shown) }
    }

    private func layer(in size: CGSize, open: Bool, shown: Bool) -> some View {
        let place = Self.place(scale: textScale, window: size.width), isLow = Self.isLow(size.height)
        return ZStack(alignment: .bottomTrailing) {
            if open {
                // A button and not a tap gesture, which on this clear ground did not answer a click that a button in its place did.
                Button { session.ui.closeListByClick() } label: {
                    Color.clear
                        .frame(width: place.width + place.trailing)
                        .frame(maxHeight: .infinity)
                        .contentShape(Rectangle())
                }
                    .buttonStyle(FlayerPlainButtonStyle()).focusEffectDisabled()
                    .focusable(false)
                    .padding(.bottom, isLow ? 0 : RoomMetrics.playerLineTop)
                    .accessibilityHidden(true)
                    .flayerLayoutProbe("player.inspector.ground")
                InspectorView(session: session, isLow: isLow)
                    .focusSection()
                    .frame(width: place.width)
                    .flayerLayoutProbe("player.inspector")
                    .padding(.trailing, place.trailing)
                    .padding(.bottom, isLow ? 0 : RoomMetrics.playerListBottom - RoomMetrics.playerListEnd)
                    .padding(.top, Self.top(window: size, scale: textScale))
                    .frame(width: size.width, height: size.height, alignment: .bottomTrailing)
                    .transition(reduceMotion ? .identity : .opacity.combined(with: .offset(x: RoomMetrics.drawerSlide)))
            }
        }
        .frame(width: size.width, height: size.height, alignment: .bottomTrailing)
        // Under a dialog it is only out of sight: what was searched, chosen and scrolled to is there again afterwards.
        .opacity(open && !shown ? 0 : 1).allowsHitTesting(shown)
        .animation(FlayerMotion.optional(FlayerMotion.emphasized, reduceMotion: reduceMotion), value: shown)
    }

    /// Whether a turn of the wheel at `x` belongs to the list, whether that can scroll or not.
    static func keepsScroll(x: CGFloat, width: CGFloat, listShown: Bool, scale: CGFloat) -> Bool {
        listShown && x > width - column(scale: scale, window: width)
    }
}

/// The darkness of an open list, under the controls: the line and the words keep their light over it.
struct PlayerListDark: View {
    let session: FlayerSession
    @Environment(\.flayerReduceMotion) private var reduceMotion

    var body: some View {
        let shown = !session.ui.controlsWait() && session.listShown
        ZStack {
            if shown { PlayerListShade(tab: session.ui.inspectorTab).transition(.opacity) }
        }
        .animation(FlayerMotion.optional(FlayerMotion.emphasized, reduceMotion: reduceMotion), value: shown)
    }
}

/// The right side of the picture going dark behind an open list; the long lists of sliders have a second layer.
struct PlayerListShade: View {
    let tab: FlayerInspectorTab
    @Environment(\.flayerTextScale) private var textScale
    @Environment(\.flayerReduceTransparency) private var reduceTransparency
    @Environment(\.flayerIncreaseContrast) private var increaseContrast
    @Environment(\.roomInk) private var ink

    var body: some View {
        Group {
            if reduceTransparency {
                Rectangle().fill(Color(nsColor: ink.solid)).frame(width: PlayerListLayer.column(scale: textScale))
            } else {
                ZStack(alignment: .trailing) {
                    LinearGradient(stops: RoomPalette.playerSideStops(increasedContrast: increaseContrast), startPoint: .leading, endPoint: .trailing)
                        .frame(width: RoomMetrics.playerShadeWidth)
                    if [.sound, .picture].contains(PlayerWord(tab: tab)), !increaseContrast {
                        LinearGradient(stops: RoomPalette.playerExtraSideStops, startPoint: .leading, endPoint: .trailing)
                            .frame(width: RoomMetrics.playerExtraShadeWidth)
                    }
                }
            }
        }
        .frame(maxHeight: .infinity)
        // Wider than a narrow window, which it must not widen: only its right end counts.
        .frame(minWidth: 0, maxWidth: .infinity, alignment: .trailing)
        .clipped()
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
}

/// Places its one child in the middle of the window, or of what an open list leaves of it, moved only as far as it must to stay clear of the back button and the line.
struct PlayerMiddle: Layout {
    var top: CGFloat = RoomMetrics.playerListTopNarrow
    var bottom: CGFloat = RoomMetrics.playerLineTop + FlayerSpace.sm
    var trailing: CGFloat = 0

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize { proposal.replacingUnspecifiedDimensions() }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        guard let child = subviews.first else { return }
        let offer = ProposedViewSize(width: max(bounds.width - trailing - RoomMetrics.playerMargin * 2, 0), height: max(bounds.height - top - bottom, 0))
        let size = child.dimensions(in: offer), below = max(size[.playerReach] - size.height, 0)
        let highest = bounds.minY + top + size.height / 2, lowest = bounds.maxY - bottom - below - size.height / 2
        child.place(at: CGPoint(x: bounds.minX + (bounds.width - trailing) / 2, y: max(min(bounds.midY, lowest), highest)), anchor: .center, proposal: offer)
    }
}
