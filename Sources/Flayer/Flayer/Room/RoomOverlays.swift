import AppKit
import Observation
import SwiftUI

/// Escape for something that lies over the page. A button with the cancel key, so that it works wherever the keyboard focus is.
private struct RoomEscape: View {
    let action: () -> Void
    @StateObject private var window = FlayerDialogWindowHolder()

    var body: some View {
        Button("") { if !FlayerInputOwnership.cancelComposition(in: window.window) { action() } }.keyboardShortcut(.cancelAction)
            .opacity(0).frame(width: 0, height: 0).focusable(false).accessibilityHidden(true)
            .background { FlayerDialogWindowReader(holder: window) }
    }
}

/// Whether something lies over the page: then the page's words go and only the ground is left. One object for the window, put into the
/// environment at its root; without one nothing changes.
@MainActor @Observable final class RoomCover {
    private var holders: Set<UUID> = []
    var isCovered: Bool { !holders.isEmpty }

    func set(_ id: UUID, covers: Bool) {
        if covers { holders.insert(id) } else { holders.remove(id) }
    }

    /// The open drawer and the way to close it: Escape goes to the window's key monitor first, which has to know that there is one.
    @ObservationIgnored private var drawer: (id: UUID, close: () -> Void)?
    var isDrawerOpen: Bool { drawer != nil }

    func drawerAppeared(_ id: UUID, close: @escaping () -> Void) { drawer = (id, close) }
    func drawerDisappeared(_ id: UUID) { if drawer?.id == id { drawer = nil } }
    /// At once, not when the drawer has faded away: a second Escape is meant for the page.
    func closeDrawer() {
        let open = drawer
        drawer = nil
        open?.close()
    }

    /// The open popovers of the page. The page stays built behind the settings, so they would go on standing over them.
    @ObservationIgnored private var popovers: [UUID: () -> Void] = [:]

    func popoverAppeared(_ id: UUID, close: @escaping () -> Void) { popovers[id] = close }
    func popoverDisappeared(_ id: UUID) { popovers[id] = nil }
    func closePopovers() {
        let open = popovers
        popovers = [:]
        open.values.forEach { $0() }
    }
}

private struct RoomCoverKey: EnvironmentKey {
    static let defaultValue: RoomCover? = nil
}

extension EnvironmentValues {
    var roomCover: RoomCover? {
        get { self[RoomCoverKey.self] }
        set { self[RoomCoverKey.self] = newValue }
    }
}

private struct RoomCovering: ViewModifier {
    let isOn: Bool
    let softens: Bool
    @Environment(\.roomCover) private var cover
    @Environment(\.roomStage) private var stage
    @StateObject private var id = FlayerLocal(UUID())

    func body(content: Content) -> some View {
        content.onAppear { set(true) }.onDisappear { set(false) }
    }

    private func set(_ covers: Bool) {
        guard isOn else { return }
        cover?.set(id.value, covers: covers)
        if softens { stage?.setCovered(id.value, covers) }
    }
}

private struct RoomDrawerHolding: ViewModifier {
    let close: () -> Void
    @Environment(\.roomCover) private var cover
    @StateObject private var id = FlayerLocal(UUID())

    func body(content: Content) -> some View {
        content
            .onAppear { cover?.drawerAppeared(id.value, close: close) }
            .onDisappear { cover?.drawerDisappeared(id.value) }
    }
}

private struct RoomPopoverHolding: ViewModifier {
    @Binding var isPresented: Bool
    @Environment(\.roomCover) private var cover
    @StateObject private var id = FlayerLocal(UUID())

    func body(content: Content) -> some View {
        content
            .onChange(of: isPresented, initial: true) {
                if isPresented { cover?.popoverAppeared(id.value) { isPresented = false } } else { cover?.popoverDisappeared(id.value) }
            }
            .onDisappear { cover?.popoverDisappeared(id.value) }
    }
}

extension View {
    /// For a popover of a page: it is closed when the settings are opened. The binding is the page's own, so the focus is not taken back.
    func roomPopover(isPresented: Binding<Bool>) -> some View { modifier(RoomPopoverHolding(isPresented: isPresented)) }
}

private extension View {
    /// While this view is on screen the page under it is gone; with `softens` the ground is out of focus too.
    func roomCovering(_ isOn: Bool = true, softens: Bool) -> some View { modifier(RoomCovering(isOn: isOn, softens: softens)) }
}

/// The area beside something that lies over the page: a press there closes it, or is only swallowed. Nothing is drawn.
private struct RoomBackdrop: View {
    var action: () -> Void = {}

    var body: some View {
        Button(action: action) { Color.clear.contentShape(Rectangle()) }
            .buttonStyle(FlayerPlainButtonStyle()).focusEffectDisabled()
            .focusable(false)
            .accessibilityHidden(true)
    }
}

private struct RoomCloseKey: EnvironmentKey {
    static let defaultValue: (() -> Void)? = nil
}

private struct RoomTitleStripKey: EnvironmentKey {
    static let defaultValue: CGFloat = 0
}

private struct RoomDialogRoomKey: EnvironmentKey {
    static let defaultValue: CGFloat? = nil
}

extension EnvironmentValues {
    /// What a click beside the lines of a list screen does.
    var roomClose: (() -> Void)? {
        get { self[RoomCloseKey.self] }
        set { self[RoomCloseKey.self] = newValue }
    }
    /// The height at the top of a dialog's window that moves the window: no control of the dialog stands in it.
    var roomTitleStrip: CGFloat {
        get { self[RoomTitleStripKey.self] }
        set { self[RoomTitleStripKey.self] = newValue }
    }
    /// The height a dialog has. Its buttons stay inside it and the rest scrolls. nil: the dialog is as high as it likes.
    var roomDialogRoom: CGFloat? {
        get { self[RoomDialogRoomKey.self] }
        set { self[RoomDialogRoomKey.self] = newValue }
    }
}

private struct RoomClosesBelow: ViewModifier {
    let height: CGFloat
    let margin: CGFloat
    @Environment(\.roomClose) private var close

    func body(content: Content) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            content
            RoomBackdrop { close?() }.frame(minHeight: margin, idealHeight: margin)
        }
        .frame(minHeight: height, alignment: .top)
    }
}

extension View {
    /// The content of a scroll view of this height on a list screen: the scroll view takes the clicks under the last line, and they close
    /// the screen like those beside the column. `margin` is the least space under the last line; given here and not as a padding of the
    /// content, it closes too.
    func roomClosesBelow(_ height: CGFloat, margin: CGFloat = 0) -> some View { modifier(RoomClosesBelow(height: height, margin: margin)) }
}

/// The sidebar of a narrow window. It has no panel: the left of the window grows dark, as the right does behind the lists of the
/// player, and the rows lie on it. A click beside it, or Escape, closes it. It fills the window it is put over.
struct RoomDrawer<Content: View>: View {
    var width: CGFloat
    let close: () -> Void
    let content: Content

    @Environment(\.roomInk) private var ink
    @Environment(\.flayerReduceTransparency) private var reduceTransparency
    @Environment(\.flayerIncreaseContrast) private var increaseContrast

    init(width: CGFloat, close: @escaping () -> Void, @ViewBuilder content: () -> Content) {
        self.width = width
        self.close = close
        self.content = content()
    }

    var body: some View {
        ZStack(alignment: .topLeading) {
            RoomBackdrop(action: close)
            content
                .frame(width: width)
                .frame(maxHeight: .infinity, alignment: .topLeading)
                // Between two rows the click belongs to the drawer, not to the page or to "beside it".
                .background { RoomBackdrop() }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        // Behind, where it takes no part in the layout: it reaches further than a small window is wide.
        .background(alignment: .topLeading) { shade }
        .background { RoomEscape(action: close) }
        // The shade is dark whatever lies under it.
        .flayerFamilyRoot(.room)
        .roomCovering(softens: false)
        .modifier(RoomDrawerHolding(close: close))
        .accessibilityElement(children: .contain)
        .accessibilityAddTraits(.isModal)
        .accessibilityAction(.escape, close)
    }

    @ViewBuilder private var shade: some View {
        Group {
            if reduceTransparency {
                Rectangle().fill(Color(nsColor: ink.solid)).frame(width: width)
            } else {
                LinearGradient(stops: RoomPalette.sideShadeStops(increasedContrast: increaseContrast), startPoint: .leading, endPoint: .trailing)
                    .frame(width: width * RoomMetrics.drawerShadeSpread)
            }
        }
        .frame(maxHeight: .infinity)
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
}

/// One sentence that comes and goes at the foot of the window.
struct RoomToast: View {
    let text: String
    var symbol: String? = nil

    var body: some View {
        HStack(spacing: FlayerSpace.sm) {
            if let symbol { Image(systemName: symbol).flayerFont(.roomCaption).accessibilityHidden(true) }
            Text(text).flayerFont(.roomCaption).lineLimit(1).truncationMode(.middle)
        }
        .foregroundStyle(FlayerPalette.textPrimary)
        .padding(.horizontal, RoomMetrics.searchPadding)
        .frame(minHeight: RoomMetrics.toastHeight)
        .roomGlass(in: Capsule(), tint: RoomGlassTint.toast, interactive: false)
        .allowsHitTesting(false)
        .accessibilityElement(children: .combine)
    }
}

/// What a toast says. A new `id` shows it again, even with the same words.
struct RoomToastMessage: Equatable {
    var id = UUID()
    var text: String
    var symbol: String? = nil
}

private struct RoomToastHost: ViewModifier {
    @Binding var message: RoomToastMessage?
    @Environment(\.flayerReduceMotion) private var reduceMotion
    @Environment(\.flayerSnapshot) private var snapshot

    func body(content: Content) -> some View {
        content
            .overlay(alignment: .bottom) {
                if let message {
                    RoomToast(text: message.text, symbol: message.symbol)
                        .padding(.horizontal, FlayerSpace.xl)
                        .padding(.bottom, RoomMetrics.toastBottom)
                        .transition(.opacity)
                }
            }
            .animation(FlayerMotion.adaptive(FlayerMotion.toast, reduceMotion: reduceMotion), value: message)
            .task(id: message?.id) {
                guard let message, snapshot == nil else { return }
                AccessibilityNotification.Announcement(message.text).post()
                try? await Task.sleep(for: .seconds(RoomMetrics.toastSeconds))
                if !Task.isCancelled { self.message = nil }
            }
    }
}

extension View {
    /// Shows `message` over this view for a moment and then clears it.
    func roomToast(_ message: Binding<RoomToastMessage?>) -> some View { modifier(RoomToastHost(message: message)) }
}

// MARK: - What lies between the page and something over it

/// The film that plays under a list screen or a dialog. `still` is a picture of it that the app has already: the video itself is never
/// sampled for this.
struct RoomFilm: Equatable {
    var still: CGImage?

    static func == (a: RoomFilm, b: RoomFilm) -> Bool { a.still === b.still }
}

private struct RoomFilmKey: EnvironmentKey {
    static let defaultValue: RoomFilm? = nil
}

private struct RoomRisesKey: EnvironmentKey {
    static let defaultValue = false
}

extension EnvironmentValues {
    /// Set while a film plays behind what is drawn here; nil over the pages.
    var roomFilm: RoomFilm? {
        get { self[RoomFilmKey.self] }
        set { self[RoomFilmKey.self] = newValue }
    }

    /// Set by a host that draws the shade itself and lets the words come up out of it.
    var roomRises: Bool {
        get { self[RoomRisesKey.self] }
        set { self[RoomRisesKey.self] = newValue }
    }
}

/// Over the pages: the ground out of focus where the page was, and everything a little darker. Over a film: its still, far out of
/// focus, in the film's own dark colour; without a still only the dark.
struct RoomOverlayShade: View {
    @Environment(\.roomStage) private var stage
    @Environment(\.roomFrame) private var frame
    @Environment(\.roomFilm) private var film
    @Environment(\.roomInk) private var ink
    @Environment(\.flayerIncreaseContrast) private var increaseContrast
    @Environment(\.flayerReduceTransparency) private var reduceTransparency

    var body: some View {
        Group {
            if let film { over(film) } else { overPage }
        }
        .ignoresSafeArea()
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }

    private var overPage: some View {
        ZStack {
            if let stage { RoomSoftGround(stage: stage).mask { pageRegion } }
            RoomPalette.overlayDim(increasedContrast: increaseContrast)
        }
    }

    /// The page's column. The sidebar stays, darker; so does the mark in the top row of a window without one.
    private var pageRegion: some View {
        let mark = CGSize(width: FlayerMetrics.trafficLightClearance + RoomMetrics.topButton, height: RoomMetrics.scrollFadeEnd)
        return HStack(spacing: 0) {
            if let frame, frame.sidebarVisible {
                Color.clear.frame(width: frame.contentX)
                Rectangle()
            } else {
                VStack(spacing: 0) {
                    HStack(spacing: 0) { Color.clear.frame(width: mark.width); Rectangle() }.frame(height: mark.height)
                    Rectangle()
                }
            }
        }
    }

    @ViewBuilder private func over(_ film: RoomFilm) -> some View {
        let colour = Color(nsColor: ink.color)
        if reduceTransparency {
            colour.opacity(RoomPalette.filmSolid)
        } else if let still = film.still {
            ZStack {
                Color.black
                    .overlay {
                        Image(decorative: still, scale: 1).resizable().aspectRatio(contentMode: .fill)
                            .blur(radius: RoomMetrics.filmBlur, opaque: true)
                    }
                    .clipped()
                colour.opacity(RoomPalette.filmInk)
                Color.black.opacity(increaseContrast ? RoomPalette.filmDimContrast : RoomPalette.filmDim)
            }
        } else {
            Color.black.opacity(increaseContrast ? RoomPalette.filmSolid : RoomPalette.filmWithoutStill)
        }
    }
}

/// The ground out of focus, whatever the stage shows at the moment.
struct RoomSoftGround: View {
    let stage: RoomStage

    var body: some View {
        ZStack {
            Color(nsColor: stage.ink.color)
            if let ground = stage.ground { Image(decorative: ground.soft, scale: 1).resizable().interpolation(.high) }
        }
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
}

/// The words of something over the page come up out of the ground after the page has sunk into it.
private struct RoomRise: ViewModifier {
    @StateObject private var isUp = FlayerLocal(false)
    @Environment(\.roomRises) private var rises
    @Environment(\.flayerReduceMotion) private var reduceMotion
    @Environment(\.flayerSnapshot) private var snapshot

    func body(content: Content) -> some View {
        let up = !rises || snapshot != nil || isUp.value
        content
            .opacity(up ? 1 : 0)
            .offset(y: up || reduceMotion ? 0 : RoomMetrics.rise)
            .animation(FlayerMotion.adaptive(FlayerMotion.page, reduceMotion: reduceMotion), value: up)
            .onAppear { isUp.value = true }
    }
}

extension View {
    func roomRise() -> some View { modifier(RoomRise()) }
}

/// Search, the command palette, a list of bookmarks: the ground goes out of focus and darker, and a column of text stands where the
/// page did. There is no panel. `aside` is what stands in the empty right of a window that is wide enough (the picture of the row that
/// is chosen). Escape closes it, and so does a click beside the column.
struct RoomListScreen<Content: View, Aside: View>: View {
    let close: () -> Void
    let content: (RoomLayout.Frame) -> Content
    let aside: (CGFloat) -> Aside
    @Environment(\.roomFrame) private var windowFrame
    @Environment(\.roomFilm) private var film
    @Environment(\.roomRises) private var rises

    init(close: @escaping () -> Void, @ViewBuilder content: @escaping (RoomLayout.Frame) -> Content, @ViewBuilder aside: @escaping (CGFloat) -> Aside) {
        self.close = close
        self.content = content
        self.aside = aside
    }

    var body: some View {
        GeometryReader { proxy in
            let frame = layout(proxy.size)
            ZStack(alignment: .topLeading) {
                if !rises { RoomOverlayShade() }
                RoomBackdrop(action: close)
                content(frame)
                    .frame(maxWidth: RoomMetrics.textColumn, maxHeight: .infinity, alignment: .topLeading)
                    .environment(\.roomClose, close)
                    .padding(.top, RoomMetrics.topBarTop)
                    .padding(.leading, frame.lead)
                    .padding(.trailing, frame.margin)
                if let width = frame.asideWidth {
                    aside(width)
                        .frame(width: width, alignment: .topLeading)
                        .offset(x: frame.size.width - frame.margin - width, y: RoomMetrics.finderFirstRow)
                        .roomRise()
                }
            }
        }
        .flayerFamilyRoot(.room)
        .background { RoomEscape(action: close) }
        .roomCovering(softens: true)
        .accessibilityElement(children: .contain)
        .accessibilityAddTraits(.isModal)
        .accessibilityAction(.escape, close)
    }

    /// While a film plays the window has the film's size, not the one the pages were laid out for: the column stays where it is over
    /// the pages (with the sidebar or without it), and what depends on the size follows the window.
    private func layout(_ size: CGSize) -> RoomLayout.Frame {
        guard let windowFrame else { return RoomLayout.frame(windowSize: size, sidebarHidden: true) }
        guard film != nil else { return windowFrame }
        return RoomLayout.frame(windowSize: size, sidebarWidth: windowFrame.contentX, sidebarHidden: windowFrame.contentX == 0)
    }
}

extension RoomListScreen where Aside == EmptyView {
    init(close: @escaping () -> Void, @ViewBuilder content: @escaping (RoomLayout.Frame) -> Content) {
        self.init(close: close, content: content) { _ in EmptyView() }
    }
}

/// Puts a dialog in a window: the ground out of focus and darker, the dialog in the middle of the content column (of the whole window
/// over a film). A dialog taller than the window scrolls. The buttons of the dialog answer Return and Escape themselves; with `close`,
/// Escape and a click beside the dialog close it too.
struct RoomDialogStage<Content: View>: View {
    var close: (() -> Void)?
    /// Off where the one who shows the stage tells the page itself (`FlayerDialog`).
    var covers: Bool
    /// Off for content that places itself in the room it is given.
    var places: Bool
    let content: Content
    @Environment(\.roomFrame) private var windowFrame
    @Environment(\.roomFilm) private var film
    @Environment(\.roomRises) private var rises
    @Environment(\.roomTitleStrip) private var strip

    init(close: (() -> Void)? = nil, covers: Bool = true, places: Bool = true, @ViewBuilder content: () -> Content) {
        self.close = close
        self.covers = covers
        self.places = places
        self.content = content()
    }

    private var leading: CGFloat { film == nil ? windowFrame?.contentX ?? 0 : 0 }

    var body: some View {
        ZStack {
            if !rises { RoomOverlayShade() }
            // Takes the clicks meant for the page behind the dialog.
            RoomBackdrop { close?() }
            if places { placed } else { content.padding(.leading, leading).roomRise() }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .flayerFamilyRoot(.room)
        .background { if let close { RoomEscape(action: close) } }
        .roomCovering(covers, softens: true)
        .accessibilityElement(children: .contain)
        .accessibilityAddTraits(.isModal)
    }

    private var placed: some View {
        GeometryReader { proxy in
            let room = max(proxy.size.height - strip, 1)
            FlayerScrollView {
                RoomDialogPlace(window: proxy.size.height, strip: strip) {
                    content
                        .environment(\.roomDialogRoom, room)
                        .padding(.leading, leading)
                        .frame(maxWidth: .infinity)
                }
                // The scroll view keeps the clicks beside the dialog from the backdrop under it.
                .background { RoomBackdrop { close?() } }
            }
            .scrollBounceBehavior(.basedOnSize)
            .padding(.top, strip)
        }
        .roomRise()
    }
}

/// Puts a dialog in the middle of the window, below the strip that moves the window.
private struct RoomDialogPlace: Layout {
    let window: CGFloat
    let strip: CGFloat

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let size = subviews[0].sizeThatFits(ProposedViewSize(width: proposal.width, height: nil))
        return CGSize(width: proposal.width ?? size.width, height: max(size.height, window - strip))
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        let size = subviews[0].sizeThatFits(ProposedViewSize(width: bounds.width, height: nil))
        let middle = (window - size.height) / 2 - strip
        subviews[0].place(at: CGPoint(x: bounds.minX, y: bounds.minY + max(min(middle, bounds.height - size.height), 0)), anchor: .topLeading,
                          proposal: ProposedViewSize(width: bounds.width, height: size.height))
    }
}

/// The words of a dialog over its buttons. Where the height is not enough for both the words get what the buttons leave.
private struct RoomDialogFit: Layout {
    let room: CGFloat?

    private func heights(_ width: CGFloat?, _ subviews: Subviews) -> (words: CGFloat, buttons: CGFloat, width: CGFloat) {
        let proposal = ProposedViewSize(width: width, height: nil)
        let words = subviews[0].sizeThatFits(proposal), buttons = subviews[1].sizeThatFits(proposal)
        let left = room.map { max($0 - buttons.height, RoomMetrics.dialogLeastWords) } ?? .infinity
        return (min(words.height, left), buttons.height, max(words.width, buttons.width))
    }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let all = heights(proposal.width, subviews)
        return CGSize(width: proposal.width.map { $0.isFinite ? $0 : all.width } ?? all.width, height: all.words + all.buttons)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        let all = heights(bounds.width, subviews)
        subviews[0].place(at: bounds.origin, anchor: .topLeading, proposal: ProposedViewSize(width: bounds.width, height: all.words))
        subviews[1].place(at: CGPoint(x: bounds.minX, y: bounds.minY + all.words), anchor: .topLeading, proposal: ProposedViewSize(width: bounds.width, height: all.buttons))
    }
}

/// The two parts of a dialog that must work in a low window: the content scrolls, the buttons stay in sight.
///
/// For a dialog with a layout of its own; `RoomDialogColumn` is made of it. Use it for every dialog whose content can be higher than the
/// lowest window (640 × 400 with the largest text), and above all for one whose content grows after it has opened (a list that is loaded,
/// a second page): `FlayerDialog` looks at the height only once, when the dialog opens. The dialog may grow and shrink as it likes; when
/// the window has no more room the content scrolls, and what was typed into it stays.
///
///     RoomDialogKeepingButtons {
///         form.padding([.horizontal, .top], FlayerSpace.xl)
///     } buttons: {
///         HStack { status; Spacer(); done }.padding([.horizontal, .bottom], FlayerSpace.xl)
///     }
///
/// Both parts bring their own margins and may hold anything, any number of buttons in any arrangement. The content ends with a fade of
/// `RoomMetrics.dialogListFade`, for which the space is added here. It must not be put into another scroll view, nor get a fixed or a least
/// height from outside except through `roomDialogHeight`. A list inside it that scrolls by itself needs a height of its own.
struct RoomDialogKeepingButtons<Content: View, ButtonRow: View>: View {
    let content: Content
    let buttons: ButtonRow
    @Environment(\.roomDialogRoom) private var room

    init(@ViewBuilder content: () -> Content, @ViewBuilder buttons: () -> ButtonRow) {
        self.content = content()
        self.buttons = buttons()
    }

    var body: some View {
        RoomDialogFit(room: room) {
            // Always a scroll view, also where nothing scrolls: a dialog keeps what was typed into it when its window gets lower.
            FlayerScrollView {
                VStack(alignment: .leading, spacing: 0) { content }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    // Only for this dialog: what lies inside it is not one.
                    .environment(\.roomDialogRoom, nil)
                    // As much as the fade at the end: at rest it touches no word.
                    .padding(.bottom, RoomMetrics.dialogListFade)
            }
            .scrollBounceBehavior(.basedOnSize)
            .roomListEnd()
            VStack(spacing: 0) { buttons }.frame(maxWidth: .infinity)
        }
    }
}

private struct RoomDialogHeight: ViewModifier {
    let height: CGFloat
    let isExact: Bool
    @Environment(\.roomDialogRoom) private var room

    func body(content: Content) -> some View {
        let given = min(height, room ?? height)
        content.frame(minHeight: isExact ? nil : given, alignment: .top).frame(height: isExact ? given : nil)
    }
}

extension View {
    /// The height a dialog was measured at before it opened: at least so high, or exactly. It was measured against the screen; over a
    /// window it is never more than the window has, so that the buttons stay in it.
    func roomDialogHeight(least height: CGFloat) -> some View { modifier(RoomDialogHeight(height: height, isExact: false)) }
    func roomDialogHeight(exactly height: CGFloat) -> some View { modifier(RoomDialogHeight(height: height, isExact: true)) }
}

/// The column of a dialog: a title, what it is about, the content, and one row of buttons at the lower right. In a window that is too
/// low for it the buttons stay in sight and what is above them scrolls.
struct RoomDialogColumn<Content: View, ButtonRow: View>: View {
    let title: String
    var message: String? = nil
    let content: Content
    let buttons: ButtonRow
    @Environment(\.flayerTextScale) private var textScale

    init(title: String, message: String? = nil, @ViewBuilder content: () -> Content, @ViewBuilder buttons: () -> ButtonRow) {
        self.title = title
        self.message = message
        self.content = content()
        self.buttons = buttons()
    }

    var body: some View {
        RoomDialogKeepingButtons {
            words.padding([.horizontal, .top], FlayerSpace.xl)
        } buttons: {
            // One row when the buttons fit, else one under the other with the main one on top.
            ViewThatFits(in: .horizontal) {
                HStack(spacing: RoomMetrics.heroActionGap) { buttons }
                RoomStackedButtons { buttons }
            }
            .frame(maxWidth: .infinity, alignment: .trailing)
            .flayerLayoutProbe("dialog.buttons")
            .padding(.top, FlayerSpace.xxl - RoomMetrics.dialogListFade)
            .padding([.horizontal, .bottom], FlayerSpace.xl)
        }
        // Larger text gets a wider column, as in the other dialogs: a message keeps to the lines that are kept for it.
        .frame(maxWidth: FlayerMetrics.widened(RoomMetrics.dialogWidth, scale: textScale) + FlayerSpace.xl * 2, alignment: .leading)
    }

    private var words: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text(title).flayerFont(.roomDialogTitle).foregroundStyle(FlayerPalette.textPrimary)
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityAddTraits(.isHeader)
                .flayerLayoutProbe("dialog.title")
            if let message, !message.isEmpty {
                Text(message).flayerFont(.roomBody).lineSpacing(RoomMetrics.overviewLineSpacing).foregroundStyle(FlayerPalette.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.top, FlayerSpace.sm)
            }
            content.padding(.top, FlayerSpace.xl)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// The buttons of a dialog one above the other, the last one (the main one) on top.
private struct RoomStackedButtons: Layout {
    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let sizes = subviews.map { $0.sizeThatFits(.unspecified) }
        return CGSize(width: sizes.map(\.width).max() ?? 0, height: sizes.map(\.height).reduce(0, +) + RoomMetrics.heroActionGap * CGFloat(max(sizes.count - 1, 0)))
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        var y = bounds.minY
        for subview in subviews.reversed() {
            let size = subview.sizeThatFits(.unspecified)
            subview.place(at: CGPoint(x: bounds.maxX, y: y), anchor: .topTrailing, proposal: ProposedViewSize(size))
            y += size.height + RoomMetrics.heroActionGap
        }
    }
}

/// The dialog of a question or a form. Return answers with the main button and Escape cancels; a dialog that deletes something answers
/// Return with its visible cancel button.
struct RoomDialogFrame<Content: View>: View {
    let title: String
    var message: String? = nil
    var confirmTitle: String
    var canConfirm: Bool
    var isDestructive: Bool
    let onCancel: () -> Void
    let onConfirm: () -> Void
    let content: Content

    init(title: String, message: String? = nil, confirmTitle: String = FL("确定"), canConfirm: Bool = true, isDestructive: Bool = false,
         onCancel: @escaping () -> Void, onConfirm: @escaping () -> Void, @ViewBuilder content: () -> Content) {
        self.title = title
        self.message = message
        self.confirmTitle = confirmTitle
        self.canConfirm = canConfirm
        self.isDestructive = isDestructive
        self.onCancel = onCancel
        self.onConfirm = onConfirm
        self.content = content()
    }

    var body: some View {
        RoomDialogColumn(title: title, message: message) { content } buttons: {
            FlayerPillButton(title: FL("取消"), style: .secondary, size: .hero, isDefault: isDestructive, isCancel: !isDestructive, action: onCancel)
            FlayerPillButton(title: confirmTitle, style: isDestructive ? .destructive : .prominent, size: .hero, isEnabled: canConfirm,
                             isDefault: !isDestructive, action: onConfirm)
        }
        .background {
            // Return belongs to the visible cancel button of a destructive dialog; Escape is this one, which is not drawn.
            if isDestructive { RoomEscape(action: onCancel) }
        }
    }
}
