import SwiftUI

/// The part of a page that takes clicks: what has scrolled up under the top row is gone, for the pointer too.
private struct RoomPageRegion: Shape {
    func path(in rect: CGRect) -> Path {
        Path(CGRect(x: rect.minX, y: rect.minY + RoomMetrics.scrollFadeEnd, width: rect.width, height: max(rect.height - RoomMetrics.scrollFadeEnd, 0)))
    }
}

/// What a page wants to know about its own scrolling, and where it wants to be.
struct RoomPageScroll {
    var position: Binding<ScrollPosition>
    /// How far the content has moved from its place at rest.
    var moved: (CGFloat) -> Void
}

/// A page of the room. It has no ground of its own: it says which film the room shows and how clearly, and lays its content out in
/// the text column (`lead`, `margin`, `pageTop`). Content that scrolls fades out below the top row. When `page` changes the old
/// content sinks into the ground and the new one comes up out of it.
///
///     RoomPage(page: route, focus: .soft, subject: nil) { frame in … }
struct RoomPage<Page: Hashable, Content: View>: View {
    let page: Page
    var focus: RoomFocus
    var subject: RoomSubject?
    /// Off for a page that runs its own scrolling; it then gets the whole column, without `pageTop`.
    var scrolls: Bool
    var scroll: RoomPageScroll?
    /// Asked when another page comes: false leaves the keyboard where it is, for a page that changes under a word being typed beside it.
    var takesFocus: () -> Bool = { true }
    let content: (RoomLayout.Frame) -> Content

    @Namespace private var scope
    @Environment(\.roomFrame) private var windowFrame
    @Environment(\.roomCover) private var cover
    @Environment(\.resetFocus) private var resetFocus
    @Environment(\.flayerReduceMotion) private var reduceMotion
    @Environment(\.flayerSnapshot) private var snapshot

    init(page: Page, focus: RoomFocus = .clear, subject: RoomSubject? = nil, scrolls: Bool = true, scroll: RoomPageScroll? = nil, takesFocus: @escaping () -> Bool = { true },
         @ViewBuilder content: @escaping (RoomLayout.Frame) -> Content) {
        self.page = page
        self.focus = focus
        self.subject = subject
        self.scrolls = scrolls
        self.scroll = scroll
        self.takesFocus = takesFocus
        self.content = content
    }

    var body: some View {
        GeometryReader { proxy in
            // Without a window layout (a preview, a test) the page is as wide as the window.
            let frame = windowFrame ?? RoomLayout.frame(windowSize: proxy.size, sidebarHidden: true)
            ZStack(alignment: .topLeading) {
                Group {
                    if scrolls { scroller(frame) } else { column(frame, top: 0) }
                }
                .id(page)
                .transition(FlayerMotion.transition(.page, reduceMotion: reduceMotion))
            }
            .frame(width: proxy.size.width, height: proxy.size.height, alignment: .topLeading)
            .animation(FlayerMotion.adaptive(FlayerMotion.page, reduceMotion: reduceMotion), value: page)
            // Under the drawer, a list screen or a dialog only the ground is left.
            .opacity(isCovered ? 0 : 1)
            .allowsHitTesting(!isCovered)
            .accessibilityHidden(isCovered)
            .animation(FlayerMotion.adaptive(FlayerMotion.pageOut, reduceMotion: reduceMotion), value: isCovered)
            .environment(\.roomFrame, frame)
        }
        .focusScope(scope)
        .roomSubject(subject)
        .roomFocus(focus)
        .onChange(of: page) {
            // The keyboard and VoiceOver start again at the head of the new page.
            guard takesFocus() else { return }
            resetFocus(in: scope)
            if snapshot == nil { AccessibilityNotification.ScreenChanged().post() }
        }
    }

    private var isCovered: Bool { cover?.isCovered == true }

    private func scroller(_ frame: RoomLayout.Frame) -> some View {
        FlayerScrollView(.vertical) { column(frame, top: RoomMetrics.pageTop) }
            .modifier(RoomScrollReport(scroll: scroll))
            .mask { fade }
            .contentShape(.interaction, RoomPageRegion())
    }

    private func column(_ frame: RoomLayout.Frame, top: CGFloat) -> some View {
        content(frame)
            .frame(maxWidth: .infinity, alignment: .topLeading)
            .padding(.top, top)
            .padding(.leading, frame.leadInContent)
            .padding(.trailing, frame.margin)
    }

    private var fade: some View {
        VStack(spacing: 0) {
            Color.clear.frame(height: RoomMetrics.scrollFadeEnd)
            LinearGradient(colors: [.clear, .black], startPoint: .top, endPoint: .bottom).frame(height: RoomMetrics.scrollFadeStart - RoomMetrics.scrollFadeEnd)
            Rectangle()
        }
        .ignoresSafeArea()
    }
}

/// Attached to the scroll view itself: the rows of pictures inside a page scroll too, and must not answer for it.
private struct RoomScrollReport: ViewModifier {
    let scroll: RoomPageScroll?

    @ViewBuilder func body(content: Content) -> some View {
        if let scroll {
            content
                .scrollPosition(scroll.position)
                .onScrollGeometryChange(for: CGFloat.self, of: { $0.contentOffset.y + $0.contentInsets.top }, action: { _, y in scroll.moved(y) })
        } else {
            content
        }
    }
}

/// The film the room shows, in words: its title, one line of facts, on a title page a few lines of plot, how far it was watched, and
/// what can be done. When the film changes the old words go first.
struct RoomHero<Actions: View>: View {
    let title: String
    var meta: String? = nil
    var overview: String? = nil
    /// Watched fraction 0...1; nil or 0 leaves the line out.
    var progress: Double? = nil
    /// What is left, already in words ("剩余 47 分钟").
    var remaining: String? = nil
    /// A title page's larger type.
    var isLarge = false
    /// What a title page says between the facts and the progress line: the plot that opens, a hint, a notice. In place of `overview`.
    var detail: AnyView? = nil
    let actions: Actions

    @Environment(\.roomFrame) private var frame
    @Environment(\.roomInk) private var ink
    @Environment(\.flayerReduceMotion) private var reduceMotion

    init(title: String, meta: String? = nil, overview: String? = nil, progress: Double? = nil, remaining: String? = nil, isLarge: Bool = false,
         detail: AnyView? = nil, @ViewBuilder actions: () -> Actions) {
        self.title = title
        self.meta = meta
        self.overview = overview
        self.progress = progress
        self.remaining = remaining
        self.isLarge = isLarge
        self.detail = detail
        self.actions = actions()
    }

    private var fraction: Double? { progress.flatMap { $0 > 0 ? min($0, 1) : nil } }

    /// "看到 34%, 剩余 1 小时 52 分钟"
    static func spokenProgress(_ progress: Double, remaining: String?) -> String {
        [FL("看到 \(FlayerL10n.percent(min(max(progress, 0), 1)))"), remaining ?? ""].filter { !$0.isEmpty }.joined(separator: ", ")
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            // The old words and the new ones share the lower edge, so that the buttons below never move.
            ZStack(alignment: .bottomLeading) {
                words
                    .id(title)
                    .transition(FlayerMotion.transition(.words, reduceMotion: reduceMotion))
            }
            .animation(FlayerMotion.adaptive(FlayerMotion.wordsIn, reduceMotion: reduceMotion), value: title)
            FlayerFlowLayout(spacing: RoomMetrics.heroActionGap) { actions }
                .padding(.top, RoomMetrics.heroActionsTop)
        }
        .frame(maxWidth: RoomMetrics.textColumn, alignment: .leading)
        .accessibilityElement(children: .contain)
    }

    private var words: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text(FlayerDisplayText.sanitized(title))
                .flayerFont(isLarge ? .roomTitleLarge : .roomTitle, at: isLarge ? frame?.largeTitleSize : frame?.titleSize)
                .foregroundStyle(FlayerPalette.textPrimary)
                .lineLimit(2)
                .fixedSize(horizontal: false, vertical: true)
                .shadow(color: Color(nsColor: ink.color).opacity(RoomPalette.titleShadow), radius: RoomMetrics.titleShadowRadius, y: 2)
                .help(FlayerDisplayText.sanitized(title))
                .accessibilityAddTraits(.isHeader)
                .flayerLayoutProbe("room.hero.title")
            if let meta, !meta.isEmpty {
                Text(meta).flayerFont(.roomMeta).foregroundStyle(FlayerPalette.textSecondary).fixedSize(horizontal: false, vertical: true)
                    .flayerLayoutProbe("room.hero.meta")
                    .padding(.top, RoomMetrics.heroMetaTop)
            }
            if let overview, !overview.isEmpty {
                Text(overview).flayerFont(.roomBody).lineSpacing(RoomMetrics.overviewLineSpacing).foregroundStyle(FlayerPalette.textSecondary)
                    .lineLimit(FlayerMetrics.detailOverviewLines)
                    .frame(maxWidth: frame?.overviewWidth ?? RoomMetrics.overviewWidth, alignment: .leading)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.top, RoomMetrics.heroOverviewTop)
            }
            if let detail { detail }
            if let fraction {
                HStack(spacing: FlayerSpace.md) {
                    RoomProgressLine(fraction: fraction, width: RoomMetrics.progressWidth)
                    if let remaining, !remaining.isEmpty {
                        Text(remaining).flayerFont(.roomCaption).monospacedDigit().foregroundStyle(FlayerPalette.textSecondary).lineLimit(1)
                            .flayerLayoutProbe("room.hero.remaining." + remaining)
                    }
                }
                .padding(.top, RoomMetrics.heroProgressTop)
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(Self.spokenProgress(fraction, remaining: remaining))
            }
        }
    }
}

/// The row in line with the window buttons: what leads (a back button, the mark), the search field, what trails. It has no ground and
/// no line under it. The search field keeps its width while there is room and gives way first; when a page asks for another width in the
/// same row it glides there.
struct RoomTopBar<Leading: View, Search: View, Trailing: View>: View {
    var searchWidth: CGFloat
    /// The two outer edges; nil takes them from the window's layout.
    var lead: CGFloat?
    var margin: CGFloat?
    let leading: Leading
    let search: Search
    let trailing: Trailing
    @Environment(\.roomFrame) private var frame
    @Environment(\.flayerReduceMotion) private var reduceMotion

    init(searchWidth: CGFloat = RoomMetrics.searchWidth, lead: CGFloat? = nil, margin: CGFloat? = nil,
         @ViewBuilder leading: () -> Leading, @ViewBuilder search: () -> Search, @ViewBuilder trailing: () -> Trailing) {
        self.searchWidth = searchWidth
        self.lead = lead
        self.margin = margin
        self.leading = leading()
        self.search = search()
        self.trailing = trailing()
    }

    var body: some View {
        HStack(spacing: RoomMetrics.topBarGap) {
            leading
            search.frame(maxWidth: searchWidth)
            Spacer(minLength: 0)
            trailing
        }
        .frame(height: RoomMetrics.topBarHeight)
        // Each piece of glass by itself has the window server read the picture under it once more, in every picture of the way back to the
        // pages; the row of a narrow window has four. Together they read it once. Without a distance none of them flows into the next.
        .flayerGlassGroup(spacing: 0)
        .padding(.leading, lead ?? frame?.leadInContent ?? RoomMetrics.margin)
        .padding(.trailing, margin ?? frame?.margin ?? RoomMetrics.margin)
        .padding(.top, RoomMetrics.topBarTop)
        .animation(FlayerMotion.adaptive(FlayerMotion.standard, reduceMotion: reduceMotion), value: searchWidth)
        .accessibilityElement(children: .contain)
        .focusSection()
    }
}

/// The search field of a top row while it is not being typed in: a button of glass that opens the search.
struct RoomSearchButton: View {
    let title: String
    var hint: String? = nil
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: FlayerSpace.control) {
                Image(systemName: "magnifyingglass").font(.flayerGlyph(RoomMetrics.searchGlyph, weight: .medium)).accessibilityHidden(true)
                Text(title).flayerFont(size: FlayerTextStyle.roomButton.baseSize).lineLimit(1).truncationMode(.tail)
                Spacer(minLength: 0)
            }
            .foregroundStyle(FlayerPalette.textSecondary)
            .padding(.horizontal, RoomMetrics.searchPadding)
            .frame(maxWidth: .infinity)
            .frame(height: RoomMetrics.topBarHeight)
            .contentShape(Capsule())
            .roomGlass(in: Capsule())
        }
        .buttonStyle(FlayerPressStyle(focusShape: .capsule)).focusEffectDisabled()
        .help(title)
        .accessibilityLabel(title)
        .accessibilityHint(hint ?? "")
    }
}

// MARK: - Keyboard

/// See `roomKeyStop`.
private struct RoomKeyStop: ViewModifier {
    let isEnabled: Bool
    let shape: FlayerFocusShape
    let perform: () -> Void
    @FocusState private var isFocused: Bool

    func body(content: Content) -> some View {
        content
            .focusable(false)
            .focusable()
            .focused($isFocused)
            .focusEffectDisabled()
            .onKeyPress(keys: [.return, .space], phases: .down) { press in
                guard !press.modifiers.contains(.command), !FlayerInputOwnership.composingForCurrentEvent else { return .ignored }
                if isEnabled { perform() }
                return .handled
            }
            // The button's own ring looks at the button's own focus, which it never has. The ring also tells the window that a control has the
            // keyboard: without it Space goes to the player.
            .flayerFocusRing { FlayerFocusRing(shape: shape, isFocused: isFocused, onWhite: $0) }
    }
}

extension View {
    /// Makes a button one stop of the keyboard whether or not the system's keyboard navigation reaches buttons, as the rows of a list and
    /// the stills are: Tab and a focus that is put back find it, Return and Space press it.
    func roomKeyStop(_ shape: FlayerFocusShape = .capsule, isEnabled: Bool = true, perform: @escaping () -> Void) -> some View {
        modifier(RoomKeyStop(isEnabled: isEnabled, shape: shape, perform: perform))
    }
}
