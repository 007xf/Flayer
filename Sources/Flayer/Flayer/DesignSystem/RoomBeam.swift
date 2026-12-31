import SwiftUI

/// The one mark of "here": a band of light that runs out to the right. No box, no outline. It fills the frame it is given.
struct RoomBeam: View {
    /// 1 on the chosen row; `RoomPalette.hoverBeam` on the row under the pointer.
    var strength: Double = 1
    @Environment(\.flayerIncreaseContrast) private var increaseContrast

    var body: some View {
        LinearGradient(stops: RoomPalette.beamStops(strength: strength, increasedContrast: increaseContrast), startPoint: .leading, endPoint: .trailing)
            .overlay(alignment: .leading) {
                if increaseContrast { Rectangle().fill(RoomPalette.strongOutline.opacity(strength)).frame(width: FlayerMetrics.outlineWidth) }
            }
            .clipShape(UnevenRoundedRectangle(topLeadingRadius: RoomMetrics.beamRadius, bottomLeadingRadius: RoomMetrics.beamRadius, style: .continuous))
            .allowsHitTesting(false)
            .accessibilityHidden(true)
    }
}

/// Where the arrows go in a list or a line of words. Pure.
enum RoomKeys {
    /// The entry `step` places from `current`, stopping at the ends; nil when `current` is not in the list.
    static func next<ID: Equatable>(in order: [ID], from current: ID?, step: Int) -> ID? {
        guard let current, let index = order.firstIndex(of: current) else { return nil }
        return order[min(max(index + step, 0), order.count - 1)]
    }
}

/// Keeps the keyboard for a row that was scrolled out of sight and taken apart with it: a list that builds only what is in sight would
/// lose the place the arrows go on from. Stands inside whatever hears the arrows, and only while it is needed. Like the row it reports to
/// the window that a control has the keyboard: the arrows would go to the player otherwise. Its ring is never drawn.
struct RoomKeyHold<ID: Hashable>: View {
    let focus: FocusState<ID?>.Binding
    let id: ID
    /// Whether it has the keyboard; as a value, so that it is drawn again when that changes.
    let isFocused: Bool

    var body: some View {
        Color.clear.frame(width: 1, height: 1)
            .focusable().focused(focus, equals: id).focusEffectDisabled()
            .overlay { FlayerFocusRing(shape: .rounded(0), isFocused: isFocused).opacity(0) }
            .allowsHitTesting(false).accessibilityHidden(true)
            .task { focus.wrappedValue = id }
    }

    /// How long a list waits before it calls a row gone: the row and its focus go in no fixed order.
    static var delay: Duration { .milliseconds(50) }
}

/// What a list of rows tells its rows.
struct RoomBeamContext {
    var selection: AnyHashable?
    var hover = true
    var focus: FocusState<AnyHashable?>.Binding?
    /// The row that has the keyboard; here as a value, so that the rows are drawn again when it changes.
    var focused: AnyHashable?
    /// VoiceOver calls the lit row selected.
    var speaksSelection = true

    func speaksSelected(_ id: AnyHashable) -> Bool { speaksSelection && selection == id }
}

private struct RoomBeamContextKey: EnvironmentKey {
    static var defaultValue: RoomBeamContext? { nil }
}

extension EnvironmentValues {
    /// Set by `RoomBeamList`: a row inside it leaves the band of light to the list.
    var roomBeam: RoomBeamContext? {
        get { self[RoomBeamContextKey.self] }
        set { self[RoomBeamContextKey.self] = newValue }
    }
}

private struct RoomBeamPlace: Equatable {
    let id: AnyHashable
    let bounds: Anchor<CGRect>
}

private struct RoomBeamPlacesKey: PreferenceKey {
    static var defaultValue: [RoomBeamPlace] { [] }
    static func reduce(value: inout [RoomBeamPlace], nextValue: () -> [RoomBeamPlace]) { value += nextValue() }
}

/// The rows in reading order. Unlike the places it passes through a list inside a list, so that the arrows cross from one to the other.
private struct RoomBeamOrderKey: PreferenceKey {
    static var defaultValue: [AnyHashable] { [] }
    static func reduce(value: inout [AnyHashable], nextValue: () -> [AnyHashable]) { value += nextValue() }
}

/// A column of rows over one band of light, which glides to the chosen row. Each row is a button of its own with
/// `.roomBeamRow(id) { what a press does }`; the up and down arrows move the keyboard focus from row to row, Return and Space press.
///
///     RoomBeamList(selection: current) { ForEach(items) { item in RoomLine(…) { play(item) }.roomBeamRow(item.id) { play(item) } } }
///
/// A list may stand inside another one (a part that scrolls): it then draws its own band and shares the outer list's keyboard.
struct RoomBeamList<ID: Hashable, Content: View>: View {
    let selection: ID?
    var hover: Bool
    /// The first row takes the keyboard focus when the list appears (the drawer).
    var takesFocus: Bool
    /// For a long list on a page that scrolls: only the rows in sight are built.
    var isLazy: Bool
    /// Every row in reading order, for a lazy list: the arrows then also reach the rows that are not built. `reveal` scrolls to such a row,
    /// which takes the keyboard as soon as it is there.
    var rows: [ID]?
    var reveal: ((ID) -> Void)?
    /// Off where the band only shows what the ground belongs to: the rows then say themselves which of them are selected.
    var speaksSelection: Bool
    let content: Content

    @FocusState private var focused: AnyHashable?
    @StateObject private var order = FlayerLocal<[AnyHashable]>([])
    @StateObject private var tookFocus = FlayerLocal(false)
    @StateObject private var awaited = FlayerLocal<AnyHashable?>(nil)
    /// The row that had the keyboard when it was scrolled away.
    @StateObject private var held = FlayerLocal<AnyHashable?>(nil)
    @Environment(\.roomBeam) private var outer
    @Environment(\.flayerReduceMotion) private var reduceMotion

    init(selection: ID?, hover: Bool = true, takesFocus: Bool = false, isLazy: Bool = false, rows: [ID]? = nil, reveal: ((ID) -> Void)? = nil,
         speaksSelection: Bool = true, @ViewBuilder content: () -> Content) {
        self.selection = selection
        self.hover = hover
        self.takesFocus = takesFocus
        self.isLazy = isLazy
        self.rows = rows
        self.reveal = reveal
        self.speaksSelection = speaksSelection
        self.content = content()
    }

    var body: some View {
        let chosen = selection.map(AnyHashable.init)
        let stack = column
            .environment(\.roomBeam, RoomBeamContext(selection: chosen, hover: hover, focus: outer?.focus ?? $focused,
                                                       focused: outer == nil ? focused : outer?.focused, speaksSelection: speaksSelection))
            .backgroundPreferenceValue(RoomBeamPlacesKey.self) { places in
                GeometryReader { proxy in
                    if let place = places.last(where: { $0.id == chosen }) {
                        let frame = proxy[place.bounds]
                        RoomBeam()
                            .frame(width: frame.width, height: frame.height)
                            .offset(x: frame.minX, y: frame.minY)
                            .animation(FlayerMotion.optional(FlayerMotion.beam, reduceMotion: reduceMotion), value: chosen)
                    }
                }
                .allowsHitTesting(false)
            }
            .transformPreference(RoomBeamPlacesKey.self) { $0 = [] }
        if outer == nil {
            stack
                .background(alignment: .topLeading) { if held.value != nil { RoomKeyHold(focus: $focused, id: Self.hold, isFocused: focused == Self.hold) } }
                .onChange(of: focused) { old, new in
                    if new == Self.hold { return }
                    held.value = nil
                    if new == nil, let old { hold(old) }
                }
                .onPreferenceChange(RoomBeamOrderKey.self) { value in
                    if order.value != value { order.value = value }
                    if let id = awaited.value, value.contains(id) { awaited.value = nil; focused = id }
                    if takesFocus, !tookFocus.value, let first = value.first { tookFocus.value = true; focused = first }
                }
                .onKeyPress(keys: [.upArrow, .downArrow], phases: [.down, .repeat]) { press in
                    move(press.key == .upArrow ? -1 : 1) ? .handled : .ignored
                }
                .focusSection()
                .accessibilityElement(children: .contain)
        } else {
            stack
        }
    }

    @ViewBuilder private var column: some View {
        if isLazy { LazyVStack(alignment: .leading, spacing: 0) { content } } else { VStack(alignment: .leading, spacing: 0) { content } }
    }

    private struct Hold: Hashable {}
    private static var hold: AnyHashable { AnyHashable(Hold()) }

    /// A row lost the keyboard. When it was taken apart and is still in the list, the list keeps the keyboard for it; otherwise the person
    /// went somewhere else.
    private func hold(_ row: AnyHashable) {
        guard isLazy, let rows, let id = row.base as? ID else { return }
        Task {
            try? await Task.sleep(for: RoomKeyHold<ID>.delay)
            if focused == nil, awaited.value == nil, !order.value.contains(row), rows.contains(id) { held.value = row }
        }
    }

    private func move(_ step: Int) -> Bool {
        guard let rows, let reveal else {
            guard let next = RoomKeys.next(in: order.value, from: focused, step: step) else { return false }
            focused = next
            return true
        }
        // A row that was asked for and is gone from the list is not a place to go on from.
        let from = (awaited.value ?? held.value ?? focused)?.base as? ID
        guard let next = RoomKeys.next(in: rows, from: from, step: step) ?? RoomKeys.next(in: rows, from: focused?.base as? ID, step: step) else { return false }
        if order.value.contains(AnyHashable(next)) {
            awaited.value = nil
            focused = AnyHashable(next)
        } else {
            awaited.value = AnyHashable(next)
            reveal(next)
        }
        return true
    }
}

private struct RoomBeamRow: ViewModifier {
    let id: AnyHashable
    let perform: (() -> Void)?
    @StateObject private var hovering = FlayerLocal(false)
    @Environment(\.roomBeam) private var list
    @Environment(\.flayerHoverOverride) private var hoverOverride
    @Environment(\.flayerReduceMotion) private var reduceMotion

    func body(content: Content) -> some View {
        let selected = list?.selection == id
        let lit = list?.hover != false && !selected && (hoverOverride ?? hovering.value)
        focusable(content)
            .background {
                RoomBeam(strength: RoomPalette.hoverBeam).opacity(lit ? 1 : 0)
                    .animation(FlayerMotion.optional(FlayerMotion.quick, reduceMotion: reduceMotion), value: lit)
            }
            .onHover { hovering.value = $0 }
            .anchorPreference(key: RoomBeamPlacesKey.self, value: .bounds) { [RoomBeamPlace(id: id, bounds: $0)] }
            .preference(key: RoomBeamOrderKey.self, value: perform == nil ? [] : [id])
            .accessibilityAddTraits(list?.speaksSelected(id) == true ? .isSelected : [])
    }

    /// The row is one stop of the keyboard whether or not the system's keyboard navigation reaches buttons: the arrows of a list always
    /// work. The button inside is then not a second stop.
    @ViewBuilder private func focusable(_ content: Content) -> some View {
        if let focus = list?.focus, let perform {
            content
                .focusable(false)
                .focusable()
                .focused(focus, equals: id)
                .focusEffectDisabled()
                .onKeyPress(keys: [.return, .space], phases: .down) { _ in
                    guard !FlayerInputOwnership.composingForCurrentEvent else { return .ignored }
                    perform()
                    return .handled
                }
                .overlay { FlayerFocusRing(shape: .rounded(RoomMetrics.beamRadius), isFocused: list?.focused == id) }
        } else {
            content
        }
    }
}

extension View {
    /// A row of a `RoomBeamList`. `perform` is what a press does, for the keyboard; a row without it is left out of the arrows.
    func roomBeamRow<ID: Hashable>(_ id: ID, perform: (() -> Void)? = nil) -> some View {
        modifier(RoomBeamRow(id: AnyHashable(id), perform: perform))
    }
}
