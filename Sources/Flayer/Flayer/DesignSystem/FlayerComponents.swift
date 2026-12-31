import SwiftUI

// MARK: - Icon button

/// Circular chrome button with hover/press feedback, tooltip and optional "on" state. In the room it is a disc of glass from 32 pt on
/// (the top row, a hero, the ends of a shelf); a smaller one stands inside a row and only gets a plate under the pointer.
struct FlayerIconButton: View {
    let symbol: String
    let label: String
    var size: CGFloat = FlayerMetrics.iconButton
    var symbolSize: CGFloat? = nil
    var isOn: Bool = false
    var isEnabled: Bool = true
    var tint: Color? = nil
    /// 0...1 for a variable-value symbol (the volume speaker): the layers that are "on" are drawn at the full foreground and the
    /// others faint. Such a symbol is drawn monochrome, because the hierarchical mode would dim the lit layers too. nil: an
    /// ordinary hierarchical symbol, as every other button.
    var variableValue: Double? = nil
    /// Keep all layers at the label colour beside a single-layer glyph.
    var monochrome = false
    let action: () -> Void

    @StateObject private var hovering = FlayerLocal(false)
    @Environment(\.flayerFamily) private var family

    /// Glass in the room, by size.
    static func isGlass(family: FlayerFamily, size: CGFloat) -> Bool { family == .room && size >= RoomMetrics.glassButtonFrom }

    var body: some View {
        let glass = Self.isGlass(family: family, size: size)
        Button(action: action) {
            glyph
                .font(.flayerGlyph(symbolSize ?? size * (glass ? RoomMetrics.glyphShare : 0.46), weight: glass ? .medium : .semibold))
                .foregroundStyle(foreground)
                .frame(width: size, height: size)
                .background(Circle().fill(background))
                .modifier(FlayerRoomGlass(isOn: glass, shape: Circle(), tint: RoomGlassTint.control))
                .contentShape(Circle())
                .contentTransition(.symbolEffect(.replace))
        }
        .buttonStyle(FlayerPressStyle(focusShape: .circle)).focusEffectDisabled()
        .disabled(!isEnabled)
        .onHover { hovering.value = $0 }
        .help(label)
        .accessibilityLabel(label)
        .accessibilityAddTraits(isOn ? .isSelected : [])
    }

    @ViewBuilder private var glyph: some View {
        if let variableValue {
            Image(systemName: symbol, variableValue: min(max(variableValue, 0), 1)).symbolRenderingMode(.monochrome)
        } else {
            Image(systemName: symbol).symbolRenderingMode(monochrome ? .monochrome : .hierarchical)
        }
    }

    private var foreground: AnyShapeStyle {
        if !isEnabled { return AnyShapeStyle(FlayerPalette.textDisabled) }
        if let tint { return AnyShapeStyle(tint) }
        return isOn ? AnyShapeStyle(FlayerPalette.mark) : AnyShapeStyle(FlayerPalette.textPrimary)
    }

    private var background: AnyShapeStyle {
        if isOn || (hovering.value && isEnabled) { return AnyShapeStyle(FlayerPalette.fillHover) }
        return AnyShapeStyle(Color.clear)
    }
}

/// Room glass in the shape of a control, or nothing: one view either way, so that a control keeps its identity.
struct FlayerRoomGlass<S: InsettableShape>: ViewModifier {
    let isOn: Bool
    let shape: S
    let tint: Double

    @ViewBuilder func body(content: Content) -> some View {
        if isOn { content.roomGlass(in: shape, tint: tint) } else { content }
    }
}

/// The speaker glyph for a volume: one symbol with three waves whose lit count follows the volume, and the slashed speaker when
/// muted or silent. Shared by the transport bar and the volume OSD so that both draw the same picture.
enum FlayerVolumeGlyph {
    static let waves = "speaker.wave.3.fill"
    static let muted = "speaker.slash.fill"

    /// The symbol name: the slashed speaker when muted or at zero, otherwise the three-wave speaker.
    static func symbol(volume: Double, isMuted: Bool) -> String { isMuted || volume <= 0 ? muted : waves }

    /// The variable value of the symbol (0...1; volumes above 1 count as 1); nil for the slashed speaker, which has no waves.
    static func variableValue(volume: Double, isMuted: Bool) -> Double? {
        isMuted || volume <= 0 ? nil : min(max(volume, 0), 1)
    }
}

/// Scales slightly on press (dims only, under Reduce Motion) and draws the focus ring;
/// used by every custom chrome control.
struct FlayerPressStyle: ButtonStyle {
    var focusShape: FlayerFocusShape = .rounded(FlayerRadius.sm)

    func makeBody(configuration: Configuration) -> some View {
        FlayerPressBody(configuration: configuration, focusShape: focusShape)
    }
}

private struct FlayerPressBody: View {
    let configuration: ButtonStyleConfiguration
    let focusShape: FlayerFocusShape
    @Environment(\.flayerReduceMotion) private var reduceMotion
    @Environment(\.flayerFamily) private var family

    var body: some View {
        let isRoom = family == .room
        configuration.label
            .scaleEffect(configuration.isPressed && !reduceMotion ? (isRoom ? RoomMetrics.pressScale : 0.92) : 1)
            .opacity(configuration.isPressed ? (isRoom ? RoomPalette.pressedOpacity : 0.85) : 1)
            .animation(FlayerMotion.adaptive(FlayerMotion.quick, reduceMotion: reduceMotion), value: configuration.isPressed)
            .flayerFocusRing { FlayerFocusIndicator(shape: focusShape, onWhite: $0) }
    }
}

/// `.plain` plus the focus ring, for list rows and inline text buttons.
struct FlayerPlainButtonStyle: PrimitiveButtonStyle {
    var focusShape: FlayerFocusShape = .rounded(FlayerRadius.control)

    func makeBody(configuration: Configuration) -> some View {
        FlayerPlainBody(configuration: configuration, focusShape: focusShape)
    }
}

private struct FlayerPlainBody: View {
    let configuration: PrimitiveButtonStyleConfiguration
    let focusShape: FlayerFocusShape
    @FocusState private var focused: Bool

    var body: some View {
        PlainButtonStyle().makeBody(configuration: configuration)
            .focused($focused)
            .overlay(FlayerFocusRing(shape: focusShape, isFocused: focused))
    }
}

// MARK: - Keyboard focus

/// Outline of the focus ring, matching the control's own shape.
enum FlayerFocusShape: Equatable {
    case circle, capsule
    case rounded(CGFloat)
}

/// Focus ring (spec: 焦点可见) for keyboard navigation: the accent on surfaces, white over video. Reads the focus of the enclosing
/// Button and reports it to the window's keyboard-focus tracker.
private struct FlayerFocusIndicator: View {
    let shape: FlayerFocusShape
    var onWhite = false
    @Environment(\.isFocused) private var isFocused

    var body: some View {
        FlayerFocusRing(shape: shape, isFocused: isFocused, onWhite: onWhite)
    }
}

struct FlayerFocusRing: View {
    let shape: FlayerFocusShape
    let isFocused: Bool
    /// The control is filled with white, on which the room's white ring does not show: a dark line then runs along the inside of the ring.
    var onWhite = false
    @Environment(\.flayerKeyboardFocus) private var tracker
    @Environment(\.flayerFocusRingInside) private var inside
    @StateObject private var token = FlayerLocal(UUID())
    @StateObject private var rank = FlayerLocal<Int?>(nil)

    /// Keyboard focus alone does not draw the ring: a window that opens with a control focused, or a click that
    /// focuses one, stays clean. Without a tracker (not a hosted root) focus decides, as before.
    private var visible: Bool {
        guard let tracker else { return isFocused }
        if let simulated = tracker.simulatedFocusRank { return simulated == rank.value }
        return isFocused && tracker.isKeyboardNavigating
    }

    var body: some View {
        outline
            .padding(inside ? 0 : -FlayerMetrics.focusRingOutset)
            .opacity(visible ? 1 : 0)
            .allowsHitTesting(false)
            .accessibilityHidden(true)
            .onAppear { rank.value = tracker?.claimRank() }
            .onChange(of: isFocused, initial: true) { tracker?.set(token.value, focused: isFocused) }
            .onDisappear { tracker?.set(token.value, focused: false) }
    }

    @ViewBuilder private var outline: some View {
        let grow = inside ? 0 : FlayerMetrics.focusRingOutset
        switch shape {
        case .circle: lines(Circle())
        case .capsule: lines(Capsule())
        case .rounded(let radius): lines(RoundedRectangle(cornerRadius: radius + grow, style: .continuous))
        }
    }

    private func lines(_ shape: some InsettableShape) -> some View {
        shape.strokeBorder(FlayerPalette.focusRing, lineWidth: FlayerMetrics.focusRingWidth)
            .overlay {
                if onWhite { shape.inset(by: FlayerMetrics.focusRingWidth).strokeBorder(FlayerPalette.onProminent, lineWidth: FlayerMetrics.focusRingWidth) }
            }
    }
}

private struct FlayerWhiteFillKey: PreferenceKey {
    static let defaultValue = false
    static func reduce(value: inout Bool, nextValue: () -> Bool) { value = value || nextValue() }
}

extension View {
    /// Says that the control is filled with white, to every focus ring around it (`flayerFocusRing`).
    func flayerWhiteFill(_ isWhite: Bool) -> some View { preference(key: FlayerWhiteFillKey.self, value: isWhite) }

    /// Draws the focus ring of a control as its fill needs it.
    func flayerFocusRing<Ring: View>(@ViewBuilder _ ring: @escaping (_ onWhite: Bool) -> Ring) -> some View {
        overlayPreferenceValue(FlayerWhiteFillKey.self) { ring($0) }
    }
}

private struct FlayerFocusRingInsideKey: EnvironmentKey {
    static let defaultValue = false
}

extension EnvironmentValues {
    /// A container that clips its content: the rings inside are drawn within the control's own bounds.
    var flayerFocusRingInside: Bool {
        get { self[FlayerFocusRingInsideKey.self] }
        set { self[FlayerFocusRingInsideKey.self] = newValue }
    }
}

extension View {
    /// For toolbars, scroll views and cards that clip: the focus ring stays inside each control instead of being cut off.
    func flayerFocusRingInside() -> some View { environment(\.flayerFocusRingInside, true) }
}

/// The proxy a `ScrollViewReader` around a `FlayerScrollView` hands out (a name, so that no file but this one spells the plain scroll view).
typealias FlayerScrollProxy = ScrollViewProxy

/// `ScrollView` whose content keeps its focus rings inside the control bounds, where the scroll view's edge would clip them.
struct FlayerScrollView<Content: View>: View {
    var axes: Axis.Set = .vertical
    var showsIndicators = true
    @ViewBuilder let content: () -> Content

    init(_ axes: Axis.Set = .vertical, showsIndicators: Bool = true, @ViewBuilder content: @escaping () -> Content) {
        self.axes = axes
        self.showsIndicators = showsIndicators
        self.content = content
    }

    var body: some View {
        ScrollView(axes, showsIndicators: showsIndicators) { content().flayerFocusRingInside() }
    }
}

/// Keyboard operation for custom sliders and the scrubber. Focusable only through keyboard
/// navigation (a click never takes the arrow keys away from the player); the arrows adjust.
private struct FlayerKeyAdjustable: ViewModifier {
    let shape: FlayerFocusShape
    let adjust: (KeyPress) -> Bool
    @FocusState private var focused: Bool

    func body(content: Content) -> some View {
        content
            .focusable(interactions: .activate)
            .focused($focused)
            .focusEffectDisabled()
            .onKeyPress(keys: [.leftArrow, .rightArrow, .upArrow, .downArrow], phases: [.down, .repeat]) { press in
                adjust(press) ? .handled : .ignored
            }
            .overlay(FlayerFocusRing(shape: shape, isFocused: focused))
    }
}

extension View {
    /// `adjust` returns false for keys the control does not use.
    func flayerKeyAdjustable(shape: FlayerFocusShape = .capsule, adjust: @escaping (KeyPress) -> Bool) -> some View {
        modifier(FlayerKeyAdjustable(shape: shape, adjust: adjust))
    }
}

// MARK: - Pill button

private struct FlayerGhostPillAlignsEdgesKey: EnvironmentKey { static let defaultValue: Edge.Set = [] }

extension EnvironmentValues {
    /// Edges on which a ghost pill's own horizontal padding hangs outside the layout edge so its text lines up with that edge.
    /// The hover plate may extend beyond the edge.
    var flayerGhostPillAlignsEdges: Edge.Set {
        get { self[FlayerGhostPillAlignsEdgesKey.self] }
        set { self[FlayerGhostPillAlignsEdgesKey.self] = newValue }
    }

    /// Set by a header that puts a ghost pill at its trailing edge: the pill's own padding then hangs outside the edge, so that its
    /// text ends where the column ends (F5). The hover plate may extend beyond the edge.
    var flayerGhostPillAlignsText: Bool {
        get { flayerGhostPillAlignsEdges.contains(.trailing) }
        set {
            if newValue { flayerGhostPillAlignsEdges.insert(.trailing) }
            else { flayerGhostPillAlignsEdges.remove(.trailing) }
        }
    }

    /// Test-only layout geometry probe; nil in production so no geometry observers are attached.
    var flayerLayoutProbe: (@MainActor (String, CGRect) -> Void)? {
        get { self[FlayerLayoutProbeKey.self] }
        set { self[FlayerLayoutProbeKey.self] = newValue }
    }
}

private struct FlayerLayoutProbeKey: EnvironmentKey {
    static let defaultValue: (@MainActor (String, CGRect) -> Void)? = nil
}

private struct FlayerLayoutProbeModifier: ViewModifier {
    let id: String
    @Environment(\.flayerLayoutProbe) private var probe

    func body(content: Content) -> some View {
        if let probe {
            content.onGeometryChange(for: CGRect.self) { $0.frame(in: .named("flayerLayoutProbe")) } action: { probe(id, $0) }
        } else {
            content
        }
    }
}

extension View {
    func flayerLayoutProbe(_ id: String) -> some View {
        modifier(FlayerLayoutProbeModifier(id: id))
    }
}

extension FlayerMetrics {
    static let pillTrailingGlyph: CGFloat = 9
    static let sliderTrack: CGFloat = 4
    static let sliderActiveTrack: CGFloat = 6
    static let sliderThumb: CGFloat = 12
    static let sliderHitHeight: CGFloat = 18
    static let sliderMarkLine: CGFloat = 1
    static let sliderMarkHeight: CGFloat = 10
}

/// The button family of every Flayer surface and card. Two sizes: regular (34 high, 14 semibold, 16 padding) and compact (26
/// high, 12 semibold, 12 padding) for dense places such as the inspector, rows, chips inside notices and controls inside
/// forms. Prominent is the accent (white over video); secondary is the label colour at 8 % (12 % under the pointer); ghost
/// has no fill (5 % under the pointer); destructive is the secondary fill with the destructive text colour, and
/// `destructiveConfirm` is the red fill of the confirming button of a destructive dialog. Disabled buttons have tertiary
/// text and the 8 % fill, except that a disabled ghost stays clear. The colours come from the family tokens, so over video
/// the same shapes are drawn in the on-video colours. In the room the secondary and destructive fills are glass. The hero size (42
/// high, 15 semibold) is for the row under a film's title and for the dialogs of the room; its title is never cut.
struct FlayerPillButton: View {
    enum Style { case prominent, secondary, ghost, destructive, destructiveConfirm }
    enum Size { case regular, compact, hero }
    let title: String
    var symbol: String? = nil
    var trailingSymbol: String? = nil
    var style: Style = .secondary
    var size: Size = .regular
    var isEnabled: Bool = true
    /// Return activates it (in-window sheets; the field's own submit stays as is).
    var isDefault = false
    /// Escape activates it (the cancel button of a dialog).
    var isCancel = false
    /// The pill sits on a glass capsule of its own (over video): its secondary fill is then left out at rest, so the
    /// resting backing is the glass alone, as for a title capsule next to it; the hover fill stays.
    var onGlass = false
    /// The colour of the label while the button is disabled. A label that carries status (a retry that is running) names a
    /// stronger role than the dead-control default.
    var disabledTextRole: FlayerToken.Role = .textTertiary
    /// Other titles this button takes over time: the button is as wide as the widest of them, so its row does not reflow
    /// when the title changes.
    var reservedTitles: [String] = []
    /// Set for a button whose titles differ much in length: the symbol then stands next to the title, the pair centred, and the
    /// width always counts the symbol. `false` leaves it out of the drawing. Nil keeps the symbol at the leading edge.
    var centeredSymbol: Bool? = nil
    /// The capsule is at least this wide (its title centred): buttons of a column that must line up on both edges.
    var minWidth: CGFloat? = nil
    /// Where a title that does not fit is cut. A folder's name is cut in the middle so that its tail stays; every other pill keeps the tail.
    var truncationMode: Text.TruncationMode = .tail
    let action: () -> Void

    @StateObject private var hovering = FlayerLocal(false)
    @Environment(\.flayerHoverOverride) private var hoverOverride
    @Environment(\.flayerReduceMotion) private var reduceMotion
    @Environment(\.flayerGhostPillAlignsEdges) private var alignsEdges
    @Environment(\.flayerFamily) private var family

    private var isHovering: Bool { (hoverOverride ?? hovering.value) && isEnabled }
    private var isCompact: Bool { size == .compact }
    private var isGlass: Bool { Self.isGlass(family: family, style: style, isEnabled: isEnabled, onGlass: onGlass) }

    /// Which buttons are glass: in the room the ones that are neither white, red nor bare text.
    static func isGlass(family: FlayerFamily, style: Style, isEnabled: Bool, onGlass: Bool = false) -> Bool {
        family == .room && isEnabled && !onGlass && (style == .secondary || style == .destructive)
    }

    private var horizontalPadding: CGFloat {
        switch size {
        case .compact: return FlayerMetrics.chipPadding
        case .regular: return FlayerMetrics.capsulePadding
        case .hero: return style == .prominent ? RoomMetrics.heroPaddingPrimary : RoomMetrics.heroPadding
        }
    }
    private var verticalPadding: CGFloat { isCompact ? FlayerMetrics.chipVerticalPadding : FlayerMetrics.capsuleVerticalPadding }
    private var height: CGFloat {
        switch size {
        case .compact: return FlayerMetrics.chipHeight
        case .regular: return FlayerMetrics.capsuleHeight
        case .hero: return RoomMetrics.heroButton
        }
    }

    @ViewBuilder private func label(_ text: String) -> some View {
        if size == .hero {
            Text(text).flayerFont(.roomButton).lineLimit(1).fixedSize(horizontal: true, vertical: false)
        } else if isCompact {
            Text(text).flayerFont(.cardCaption, emphasized: true).lineLimit(1).truncationMode(truncationMode)
        } else {
            Text(text).flayerFont(.cardTitle).lineLimit(1).truncationMode(truncationMode)
        }
    }

    private func glyph(_ symbol: String) -> some View {
        Image(systemName: symbol).font(.flayerGlyph(size == .hero ? RoomMetrics.heroGlyph : FlayerMetrics.capsuleGlyph, weight: .semibold)).accessibilityHidden(true)
    }

    @ViewBuilder private var trailingGlyph: some View {
        if let trailingSymbol {
            Image(systemName: trailingSymbol)
                .font(.flayerGlyph(FlayerMetrics.pillTrailingGlyph, weight: .semibold))
                .foregroundStyle(FlayerPalette.textTertiary)
                .fixedSize()
                .accessibilityHidden(true)
        }
    }

    @ViewBuilder private var content: some View {
        if let symbol, let showsSymbol = centeredSymbol {
            HStack(spacing: FlayerSpace.gap) {
                ZStack {
                    ForEach(Array(reservedTitles.enumerated()), id: \.offset) { _, reserved in
                        HStack(spacing: FlayerMetrics.capsuleGap) { glyph(symbol); label(reserved) }.hidden().accessibilityHidden(true)
                    }
                    HStack(spacing: FlayerMetrics.capsuleGap) {
                        if showsSymbol { glyph(symbol) }
                        label(title).flayerLayoutProbe("flayer.pill.label.\(title)")
                    }
                }
                trailingGlyph
            }
        } else {
            HStack(spacing: FlayerMetrics.capsuleGap) {
                if let symbol { glyph(symbol) }
                HStack(spacing: FlayerSpace.gap) {
                    ZStack {
                        ForEach(Array(reservedTitles.enumerated()), id: \.offset) { _, reserved in
                            label(reserved).hidden().accessibilityHidden(true)
                        }
                        label(title).flayerLayoutProbe("flayer.pill.label.\(title)")
                    }
                    trailingGlyph
                }
            }
        }
    }

    var body: some View {
        let edgeInset = style == .ghost ? horizontalPadding : 0
        return Button(action: action) {
            content
            .padding(.horizontal, horizontalPadding)
            .padding(.vertical, verticalPadding)
            .frame(minWidth: minWidth, minHeight: height)
            .foregroundStyle(foreground)
            .background(Capsule().fill(fill))
            .flayerWhiteFill(family == .room && isEnabled && style == .prominent)
            .modifier(FlayerRoomGlass(isOn: isGlass, shape: Capsule(), tint: size == .hero ? RoomGlassTint.secondaryAction : RoomGlassTint.control))
            .contentShape(Capsule())
        }
        .buttonStyle(FlayerPressStyle(focusShape: .capsule)).focusEffectDisabled()
        .padding(.leading, alignsEdges.contains(.leading) ? -edgeInset : 0)
        .padding(.trailing, alignsEdges.contains(.trailing) ? -edgeInset : 0)
        .keyboardShortcut(isDefault ? .defaultAction : (isCancel ? .cancelAction : nil))
        .disabled(!isEnabled)
        .onHover { hovering.value = $0 }
        .animation(FlayerMotion.adaptive(FlayerMotion.quick, reduceMotion: reduceMotion), value: isHovering)
    }

    /// What a button is painted with: a family token, the live (destructive) colour, white, or nothing.
    enum Paint: Equatable {
        case token(FlayerToken.Role), live, white, clear
    }

    /// Ghost has no fill at rest or while disabled, and 5 % under the pointer when enabled.
    static func fillPaint(style: Style, isEnabled: Bool, isHovering: Bool) -> Paint {
        guard isEnabled else { return style == .ghost ? .clear : .token(.selectedFill) }
        switch style {
        case .prominent: return .token(.prominentFill)
        case .destructiveConfirm: return .live
        case .secondary, .destructive: return .token(isHovering ? .controlHover : .selectedFill)
        case .ghost: return isHovering ? .token(.quietFill) : .clear
        }
    }

    /// The text of a button; a disabled button of any style has tertiary text.
    static func textPaint(style: Style, isEnabled: Bool, disabledRole: FlayerToken.Role = .textTertiary) -> Paint {
        guard isEnabled else { return .token(disabledRole) }
        switch style {
        case .prominent: return .token(.onProminent)
        case .destructiveConfirm: return .white
        case .destructive: return .live
        case .secondary, .ghost: return .token(.text)
        }
    }

    private func shapeStyle(_ paint: Paint, dimmed: Bool = false) -> AnyShapeStyle {
        switch paint {
        case .token(let role): return AnyShapeStyle(FlayerToken(role: role).opacityIf(dimmed ? FlayerMetrics.capsuleHoverOpacity : nil))
        case .live: return AnyShapeStyle(FlayerPalette.live.opacity(dimmed ? FlayerMetrics.capsuleHoverOpacity : 1))
        case .white: return AnyShapeStyle(Color.white)
        case .clear: return AnyShapeStyle(Color.clear)
        }
    }

    private var foreground: AnyShapeStyle {
        // Red text on glass needs a lighter red than on a surface or on a picture.
        if family == .room, style == .destructive, isEnabled { return AnyShapeStyle(RoomPalette.danger) }
        // Bare text in the room steps back a little until the pointer is over it.
        if family == .room, style == .ghost, isEnabled { return AnyShapeStyle(isHovering ? FlayerPalette.textPrimary : FlayerPalette.textSecondary) }
        // Beside glass a dead button has to step back further than on a surface; a label that names its own role keeps it.
        let role: FlayerToken.Role = family == .room && disabledTextRole == .textTertiary ? .textDisabled : disabledTextRole
        return shapeStyle(Self.textPaint(style: style, isEnabled: isEnabled, disabledRole: role))
    }

    private var fill: AnyShapeStyle {
        if family == .room, !isEnabled { return style == .ghost ? AnyShapeStyle(Color.clear) : AnyShapeStyle(FlayerPalette.fillSubtle) }
        if family == .room {
            if isGlass { return isHovering ? AnyShapeStyle(FlayerPalette.fillSubtle) : AnyShapeStyle(Color.clear) }
            if style == .ghost { return AnyShapeStyle(Color.clear) }
        }
        var paint = Self.fillPaint(style: style, isEnabled: isEnabled, isHovering: isHovering)
        if onGlass, style == .secondary, isEnabled, !isHovering { paint = .clear }
        let lifted = isHovering && (style == .prominent || style == .destructiveConfirm)
        return shapeStyle(paint, dimmed: lifted)
    }
}

private extension FlayerToken {
    /// The token at a lower opacity (a prominent button under the pointer); the token itself when `opacity` is nil.
    func opacityIf(_ opacity: Double?) -> AnyShapeStyle {
        guard let opacity else { return AnyShapeStyle(self) }
        return AnyShapeStyle(self.opacity(opacity))
    }
}

// MARK: - Badges

struct FlayerBadge: View {
    enum Tone { case neutral, accent, live, success, warning, info }
    let text: String
    var tone: Tone = .neutral
    var symbol: String? = nil
    @Environment(\.flayerFamily) private var family
    @Environment(\.flayerMarkOnPicture) private var onPicture

    /// What a badge lies on: its own capsule, nothing (in the room it is only a word), or dark where it lies on a picture there.
    enum Ground: Equatable { case capsule, bare, picture }

    static func ground(family: FlayerFamily, onPicture: Bool) -> Ground { family == .room ? (onPicture ? .picture : .bare) : .capsule }

    var body: some View {
        let ground = Self.ground(family: family, onPicture: onPicture)
        HStack(spacing: FlayerSpace.xxs) {
            if let symbol { Image(systemName: symbol).flayerFont(size: FlayerMetrics.badgeGlyph, weight: .bold) }
            Text(text).flayerFont(.micro).tracking(0.3)
        }
        .padding(.horizontal, ground == .bare ? 0 : FlayerSpace.gap)
        .padding(.vertical, FlayerSpace.xxs)
        .frame(minHeight: FlayerMetrics.badgeHeight)
        .foregroundStyle(ground == .bare && tone == .live ? AnyShapeStyle(FlayerPalette.live) : foreground)
        .background {
            switch ground {
            case .capsule: Capsule().fill(fill)
            case .picture: Capsule().fill(tone == .live ? fill : AnyShapeStyle(RoomPalette.markOnPicture))
            case .bare: EmptyView()
            }
        }
        .overlay { if ground == .capsule { Capsule().strokeBorder(stroke, lineWidth: FlayerMetrics.hairlineWidth).clipShape(Capsule()) } }
        .fixedSize()
    }

    private var foreground: AnyShapeStyle {
        switch tone {
        case .neutral: return AnyShapeStyle(FlayerPalette.textSecondary)
        case .accent: return AnyShapeStyle(FlayerPalette.mark)
        case .live: return AnyShapeStyle(Color.white)
        case .success: return AnyShapeStyle(FlayerPalette.successText)
        case .warning: return AnyShapeStyle(FlayerPalette.warningText)
        case .info: return AnyShapeStyle(FlayerPalette.info)
        }
    }

    private var fill: AnyShapeStyle {
        switch tone {
        case .live: return AnyShapeStyle(FlayerPalette.live)
        case .neutral: return AnyShapeStyle(FlayerPalette.fillSubtle)
        case .accent: return AnyShapeStyle(FlayerPalette.accent.opacity(Self.tintFillOpacity))
        case .success: return AnyShapeStyle(FlayerPalette.success.opacity(Self.tintFillOpacity))
        case .warning: return AnyShapeStyle(FlayerPalette.warning.opacity(Self.tintFillOpacity))
        case .info: return AnyShapeStyle(FlayerPalette.info.opacity(Self.tintFillOpacity))
        }
    }

    static let tintFillOpacity = 0.14

    private var stroke: AnyShapeStyle { tone == .live ? AnyShapeStyle(Color.clear) : AnyShapeStyle(FlayerPalette.hairline) }
}

private struct FlayerMarkOnPictureKey: EnvironmentKey { static let defaultValue = false }

extension EnvironmentValues {
    /// A badge that lies on a picture (the corner of a poster) keeps a dark ground in the room; elsewhere it is only a word there.
    var flayerMarkOnPicture: Bool {
        get { self[FlayerMarkOnPictureKey.self] }
        set { self[FlayerMarkOnPictureKey.self] = newValue }
    }
}

/// Pulsing "LIVE" marker for live streams.
struct FlayerLiveDot: View {
    @Environment(\.flayerReduceMotion) private var reduceMotion
    var body: some View {
        Circle()
            .fill(FlayerPalette.live)
            .frame(width: FlayerMetrics.liveDot, height: FlayerMetrics.liveDot)
            .phaseAnimator(reduceMotion ? [1.0] : [1.0, 0.35]) { view, phase in
                view.opacity(phase)
            } animation: { _ in .easeInOut(duration: 0.9) }
    }
}

// MARK: - Slider

/// Thin slider that thickens on hover, with its knob always there and the set part in the colour of the film. Value is reported continuously; `onCommit` fires on release.
struct FlayerSlider: View {
    @Binding var value: Double
    var range: ClosedRange<Double> = 0...1
    var step: Double? = nil
    /// nil: the colour of the film.
    var tint: AnyShapeStyle? = nil
    /// False only where the track under the knob is what is looked at.
    var showsKnob = true
    var centerMark: Double? = nil
    /// The mark is the value that changes nothing (a zoom of 100 %): the colour runs from it to the knob, and there is none on it.
    var fillsFromMark = false
    var onCommit: ((Double) -> Void)? = nil
    /// Told when a drag begins and ends: until then the pointer may be anywhere.
    var onDrag: ((Bool) -> Void)? = nil
    /// How far above and below its own height a press still takes it.
    var reach: CGFloat = 0
    /// VoiceOver: what the slider controls and how its value reads (not just "0.50").
    var accessibilityTitle: String = ""
    var accessibilityText: ((Double) -> String)? = nil

    @StateObject private var hovering = FlayerLocal(false)
    @StateObject private var dragging = FlayerLocal(false)
    @Environment(\.flayerReduceMotion) private var reduceMotion
    @Environment(\.flayerIncreaseContrast) private var increaseContrast
    @Environment(\.roomInk) private var ink

    var body: some View {
        GeometryReader { proxy in
            let width = max(proxy.size.width, 1)
            let active = hovering.value || dragging.value
            let track = active ? FlayerMetrics.sliderActiveTrack : FlayerMetrics.sliderTrack
            let geometry = Self.trackGeometry(value: value, range: range, centerMark: centerMark, fillsFromMark: fillsFromMark, width: width, trackHeight: track)
            ZStack(alignment: .leading) {
                Capsule().fill(FlayerPalette.trackBackground).frame(height: track)
                if geometry.fill.upperBound > geometry.fill.lowerBound {
                    Capsule().fill(tint ?? AnyShapeStyle(Color(nsColor: ink.tint))).frame(width: geometry.fill.upperBound - geometry.fill.lowerBound, height: track)
                        .offset(x: geometry.fill.lowerBound)
                }
                if let mark = geometry.markX, mark > 0, mark < width {
                    // Only the straight interior of the filled capsule covers the tick; its rounded ends do not.
                    let inset = track / 2
                    Rectangle().fill(FlayerPalette.OnVideo.textTertiary(increasedContrast: increaseContrast))
                        .frame(width: FlayerMetrics.sliderMarkLine, height: FlayerMetrics.sliderMarkHeight)
                        .overlay {
                            if mark - geometry.fill.lowerBound >= inset && geometry.fill.upperBound - mark >= inset {
                                Rectangle().fill(FlayerPalette.OnVideo.canvas)
                                    .frame(width: FlayerMetrics.sliderMarkLine, height: track)
                            }
                        }
                        .offset(x: mark - FlayerMetrics.sliderMarkLine / 2)
                }
                Circle()
                    .fill(FlayerPalette.OnVideo.played)
                    .frame(width: showsKnob ? FlayerMetrics.sliderThumb : 0, height: showsKnob ? FlayerMetrics.sliderThumb : 0)
                    .flayerShadow(.thumb)
                    .offset(x: geometry.valueX - FlayerMetrics.sliderThumb / 2)
            }
            .frame(maxHeight: .infinity)
            .contentShape(Path(CGRect(x: 0, y: -reach, width: width, height: proxy.size.height + reach * 2)))
            .gesture(DragGesture(minimumDistance: 0)
                .onChanged { gesture in
                    if !dragging.value { dragging.value = true; onDrag?(true) }
                    value = quantize(Double(gesture.location.x / width))
                }
                .onEnded { gesture in
                    dragging.value = false
                    onDrag?(false)
                    let final = quantize(Double(gesture.location.x / width))
                    value = final
                    onCommit?(final)
                })
            .animation(FlayerMotion.adaptive(FlayerMotion.quick, reduceMotion: reduceMotion), value: active)
        }
        .frame(height: FlayerMetrics.sliderHitHeight)
        .onHover { hovering.value = $0 }
        .flayerKeyAdjustable { press in
            let delta = step ?? (range.upperBound - range.lowerBound) / 20
            let up = press.key == .rightArrow || press.key == .upArrow
            value = min(max(value + (up ? delta : -delta), range.lowerBound), range.upperBound)
            onCommit?(value)
            return true
        }
        .accessibilityElement()
        .accessibilityLabel(Text(accessibilityTitle))
        .accessibilityValue(Text(accessibilityText?(value) ?? FlayerL10n.decimal("%.2f", value)))
        .accessibilityAdjustableAction { direction in
            let delta = step ?? (range.upperBound - range.lowerBound) / 20
            let next = direction == .increment ? value + delta : value - delta
            value = min(max(next, range.lowerBound), range.upperBound)
            onCommit?(value)
        }
    }

    struct TrackGeometry: Equatable {
        let valueX: CGFloat
        let markX: CGFloat?
        let fill: ClosedRange<CGFloat>
    }

    /// Bipolar controls fill outward from the reference value. A mark on a one-way control is only a tick, unless `fillsFromMark`.
    nonisolated static func trackGeometry(value: Double, range: ClosedRange<Double>, centerMark: Double?, fillsFromMark: Bool = false,
                                          width: CGFloat, trackHeight: CGFloat) -> TrackGeometry {
        let width = max(width, 0)
        let span = range.upperBound - range.lowerBound
        func x(_ value: Double) -> CGFloat {
            guard span > 0 else { return 0 }
            let bounded = min(max(value, range.lowerBound), range.upperBound)
            return CGFloat((bounded - range.lowerBound) / span) * width
        }
        let end = x(value)
        let mark = centerMark.map(x)
        if (range.lowerBound < 0 && range.upperBound > 0) || (fillsFromMark && mark != nil) {
            let start = mark ?? x(0)
            return TrackGeometry(valueX: end, markX: mark, fill: min(start, end)...max(start, end))
        }
        let extent = end > 0 ? min(width, max(trackHeight, end)) : 0
        return TrackGeometry(valueX: end, markX: mark, fill: 0...extent)
    }

    private func quantize(_ fraction: Double) -> Double {
        let clamped = min(max(fraction, 0), 1)
        var raw = range.lowerBound + clamped * (range.upperBound - range.lowerBound)
        if let step, step > 0 { raw = (raw / step).rounded() * step }
        return min(max(raw, range.lowerBound), range.upperBound)
    }
}

// MARK: - Segmented control

struct FlayerSegmentItem<Value: Hashable>: Identifiable {
    let value: Value
    let title: String
    var symbol: String? = nil
    /// A segment that cannot be chosen now: drawn dimmed, and disabled in the pop-up form too.
    var isEnabled = true
    /// Optional VoiceOver label overriding `title` (e.g. `剧场版，5 部`).
    var accessibilityLabel: String? = nil
    /// When true, `FlayerSegmentPopup` inserts a menu `Divider()` before this item (segmented form ignores it; UI spec §0).
    var startsSection: Bool = false
    var id: Value { value }
}

struct FlayerSegmented<Value: Hashable>: View {
    @Binding var selection: Value
    let items: [FlayerSegmentItem<Value>]
    var compact: Bool = false
    /// Segment briefly outlined in the accent colour (e.g. after moving a row into that group).
    var pulsingValue: Value? = nil
    @Namespace private var namespace
    @Environment(\.flayerReduceMotion) private var reduceMotion
    @Environment(\.flayerFamily) private var family

    /// The same choice as a line of words, which is what it is in the room.
    static func words(_ items: [FlayerSegmentItem<Value>], compact: Bool) -> [RoomWord<Value>] {
        items.map { item in
            RoomWord(id: item.value, title: compact && item.symbol != nil ? "" : item.title, symbol: item.symbol, isEnabled: item.isEnabled,
                     spoken: item.accessibilityLabel ?? item.title)
        }
    }

    /// The width the control needs in one line, in the family it is drawn in.
    @MainActor static func naturalWidth(_ items: [FlayerSegmentItem<Value>], compact: Bool, scale: CGFloat, family: FlayerFamily) -> CGFloat {
        if family == .room { return RoomWords<Value>.naturalWidth(words(items, compact: compact), style: .small, scale: scale) }
        return FlayerFit.segmentedNaturalWidth(titles: items.map(\.title), symbols: items.map(\.symbol), style: .caption, scale: scale, compact: compact)
    }

    var body: some View {
        if family == .room {
            RoomWords(items: Self.words(items, compact: compact), selection: $selection, style: .small, pulsing: pulsingValue)
        } else {
            tray
        }
    }

    private var tray: some View {
        HStack(spacing: FlayerSpace.xxs) {
            ForEach(items) { item in
                let selected = item.value == selection
                let pulsing = pulsingValue == item.value
                Button {
                    withAnimation(FlayerMotion.adaptive(FlayerMotion.standard, reduceMotion: reduceMotion)) { selection = item.value }
                } label: {
                    HStack(spacing: FlayerSpace.gap) {
                        if let symbol = item.symbol { Image(systemName: symbol).flayerFont(size: 11, weight: .semibold) }
                        if !compact || item.symbol == nil { Text(item.title).flayerFont(.caption) }
                    }
                    .foregroundStyle(selected ? FlayerPalette.textPrimary : FlayerPalette.textSecondary)
                    .padding(.horizontal, compact ? FlayerSpace.sm : FlayerSpace.control)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, FlayerSpace.xxs)
                    .frame(minHeight: FlayerMetrics.segmentedHeight)
                    .background {
                        if selected {
                            // Under Reduce Motion each segment keeps its own highlight, which crossfades instead of sliding.
                            RoundedRectangle(cornerRadius: FlayerRadius.segmentThumb, style: .continuous)
                                .fill(FlayerPalette.raised)
                                .overlay(RoundedRectangle(cornerRadius: FlayerRadius.segmentThumb, style: .continuous).stroke(FlayerPalette.hairline, lineWidth: FlayerMetrics.hairlineWidth))
                                .matchedGeometryEffect(id: reduceMotion ? AnyHashable(item.value) : AnyHashable("segment"), in: namespace)
                        }
                    }
                    .overlay {
                        if pulsing {
                            RoundedRectangle(cornerRadius: FlayerRadius.segmentThumb, style: .continuous)
                                .strokeBorder(FlayerPalette.accent, lineWidth: FlayerMetrics.selectionOutlineWidth)
                                .allowsHitTesting(false)
                        }
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(FlayerPlainButtonStyle(focusShape: .rounded(FlayerRadius.segmentThumb))).focusEffectDisabled()
                .disabled(!item.isEnabled)
                .opacity(item.isEnabled ? 1 : 0.4)
                .help(item.title)
                .accessibilityLabel(item.accessibilityLabel ?? item.title)
                .accessibilityAddTraits(selected ? .isSelected : [])
            }
        }
        .padding(FlayerSpace.xxs)
        .background(RoundedRectangle(cornerRadius: FlayerRadius.control, style: .continuous).fill(FlayerPalette.fillSubtle))
    }
}

// MARK: - Rows and headers

/// A heading. The compact form (title, optional trailing view) is the group label: 12 semibold in the secondary colour,
/// 16 above and 6 below, for the inspector, the drive browser's sidebar, sheets and palette groups. The surface form (title and
/// count) is the design language's section heading on the home screen.
struct FlayerSectionHeader: View {
    let title: String
    var trailing: AnyView? = nil
    var count: String? = nil
    /// Opens everything the section is a part of (the room): the whole title is then the button, with a small chevron after it.
    var more: (() -> Void)? = nil
    private var titleStyle: FlayerTextStyle = .sectionTitle
    private let isSurface: Bool
    @Environment(\.flayerFamily) private var family

    init(title: String, trailing: AnyView? = nil) {
        self.title = title
        self.trailing = trailing
        self.isSurface = false
    }

    /// Section title with an optional count after it (for example 23 titles), baseline-aligned and 10 pt apart.
    init(title: String, count: String?, titleStyle: FlayerTextStyle = .sectionTitle, more: (() -> Void)? = nil) {
        self.title = title
        self.titleStyle = titleStyle
        self.count = count
        self.more = more
        self.isSurface = true
    }

    /// In the room every section heading has the shelf's size.
    private var room: some View {
        let label = HStack(alignment: .firstTextBaseline, spacing: FlayerSpace.sm) {
            Text(title).flayerFont(.roomShelf).foregroundStyle(FlayerPalette.textPrimary)
            if let count, !count.isEmpty { Text(count).flayerFont(.roomCaption).monospacedDigit().foregroundStyle(FlayerPalette.textTertiary) }
            if more != nil {
                Image(systemName: "chevron.right").flayerFont(size: FlayerGlyph.sm, weight: .bold).foregroundStyle(FlayerPalette.textTertiary).accessibilityHidden(true)
            }
        }
        let spoken = count.map { "\(title), \($0)" } ?? title
        return HStack(spacing: 0) {
            if let more {
                Button(action: more) { label.contentShape(Rectangle()) }
                    .buttonStyle(FlayerPlainButtonStyle(focusShape: .rounded(RoomMetrics.fieldRadius))).focusEffectDisabled()
                    .accessibilityLabel(spoken)
                    .accessibilityAddTraits(.isHeader)
            } else {
                label
                    .accessibilityElement(children: .ignore)
                    .accessibilityLabel(spoken)
                    .accessibilityAddTraits(.isHeader)
            }
            Spacer(minLength: 0)
        }
    }

    var body: some View {
        if isSurface, family == .room {
            room
        } else if isSurface {
            HStack(alignment: .firstTextBaseline, spacing: FlayerMetrics.sectionHeaderGap) {
                Text(title).flayerFont(titleStyle).foregroundStyle(FlayerPalette.textPrimary)
                if let count, !count.isEmpty { Text(count).flayerFont(.cardCaption).foregroundStyle(FlayerPalette.textTertiary) }
                Spacer(minLength: 0)
            }
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(count.map { "\(title), \($0)" } ?? title)
            .accessibilityAddTraits(.isHeader)
        } else {
            HStack {
                // One style for every group label: no upper-casing or tracking, which only Latin words would pick up.
                Text(title)
                    .flayerFont(.groupLabel)
                    .foregroundStyle(FlayerPalette.textSecondary)
                    .accessibilityAddTraits(.isHeader)
                    .padding(.top, FlayerMetrics.groupLabelTop)
                    .padding(.bottom, FlayerMetrics.groupLabelBottom)
                Spacer()
                if let trailing {
                    // Centre the unscaled control on the label, using the label's insets for its hit area.
                    trailing.environment(\.flayerGhostPillAlignsText, true)
                        .offset(y: (FlayerMetrics.groupLabelTop - FlayerMetrics.groupLabelBottom) / 2)
                }
            }
        }
    }
}

/// Selectable list row (inspector tabs, quick search, the drive browser): 34 high on one line, 44 with a second line, radius 8,
/// title `rowLabel`, second line `cardCaption`, icon 17. A selected row has the label colour at 8 % (white at 12 % over video),
/// a semibold title, secondary subtitle and accent icon. `showsCheckmark` adds a trailing check only for a chosen option.
/// A playing row that is not selected keeps the semibold title and accent icon, without the selection fill. In the room a selected row
/// lies on the band of light (drawn by the `RoomBeamList` around it when there is one) and a hovered one on a fainter band.
struct FlayerRow<Accessory: View>: View {
    let title: String
    var subtitle: String? = nil
    var symbol: String? = nil
    var isSelected: Bool = false
    var isDimmed: Bool = false
    var isPlaying: Bool = false
    var showsCheckmark: Bool = false
    /// Draws the subtitle in the secondary text token instead of the tertiary one (a subtitle that carries information, such as a size).
    var subtitleIsSecondary = false
    var symbolTint: Color? = nil
    /// The subtitle with some of its words in a colour of their own (the 影视 line status: the words that warn); runs without a colour
    /// take the subtitle's token. `subtitle` must hold the same text: it decides whether the row has a second line.
    var subtitleAttributed: AttributedString? = nil
    let accessory: Accessory
    let action: () -> Void

    @StateObject private var hovering = FlayerLocal(false)
    @Environment(\.flayerHoverOverride) private var hoverOverride

    init(title: String, subtitle: String? = nil, symbol: String? = nil, isSelected: Bool = false,
         isDimmed: Bool = false, isPlaying: Bool = false, showsCheckmark: Bool = false,
         action: @escaping () -> Void, @ViewBuilder accessory: () -> Accessory) {
        self.title = title
        self.subtitle = subtitle
        self.symbol = symbol
        self.isSelected = isSelected
        self.isDimmed = isDimmed
        self.isPlaying = isPlaying
        self.showsCheckmark = showsCheckmark
        self.action = action
        self.accessory = accessory()
    }

    /// A status symbol can keep its own tint without occupying a second column.
    func symbolTint(_ color: Color?) -> Self { var copy = self; copy.symbolTint = color; return copy }

    private var symbolForeground: AnyShapeStyle {
        if isSelected || isPlaying { return AnyShapeStyle(FlayerPalette.mark) }
        if let symbolTint { return AnyShapeStyle(symbolTint) }
        return AnyShapeStyle(FlayerPalette.textSecondary)
    }

    /// This row with its subtitle in the secondary text token.
    func secondarySubtitle() -> Self { var copy = self; copy.subtitleIsSecondary = true; return copy }

    /// This row with its subtitle drawn from `text`, whose runs may carry a colour.
    func attributedSubtitle(_ text: AttributedString?) -> Self { var copy = self; copy.subtitleAttributed = text; return copy }

    private var hasSubtitle: Bool { !(subtitle ?? "").isEmpty }
    private var isHovering: Bool { hoverOverride ?? hovering.value }

    var body: some View {
        Button(action: action) {
            HStack(spacing: FlayerSpace.control) {
                if let symbol {
                    Image(systemName: symbol)
                        .font(.flayerGlyph(FlayerMetrics.rowSymbolSize))
                        .foregroundStyle(symbolForeground)
                        .frame(width: FlayerMetrics.rowGlyph, height: FlayerMetrics.rowGlyph)
                        .accessibilityHidden(true)
                }
                VStack(alignment: .leading, spacing: FlayerSpace.xxs) {
                    Text(title)
                        .flayerFont(.rowLabel, emphasized: isSelected || isPlaying)
                        .foregroundStyle(isDimmed ? FlayerPalette.textTertiary : FlayerPalette.textPrimary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                    if hasSubtitle, let subtitle {
                        (subtitleAttributed.map { Text($0) } ?? Text(subtitle))
                            .flayerFont(.cardCaption)
                            .foregroundStyle(isSelected || subtitleIsSecondary ? FlayerPalette.textSecondary : FlayerPalette.textTertiary)
                            .lineLimit(1)
                    }
                }
                Spacer(minLength: FlayerSpace.xs)
                accessory
                if showsCheckmark && isSelected {
                    Image(systemName: "checkmark")
                        .flayerFont(size: FlayerMetrics.rowCheckmarkSize, weight: .bold)
                        .foregroundStyle(FlayerPalette.mark)
                }
            }
            .padding(.horizontal, FlayerSpace.control)
            .frame(maxWidth: .infinity, minHeight: hasSubtitle ? FlayerMetrics.rowHeightTwoLines : FlayerMetrics.rowHeight, alignment: .leading)
            .background { FlayerRowGround(isSelected: isSelected, isHovering: isHovering) }
            .contentShape(Rectangle())
        }
        .buttonStyle(FlayerPlainButtonStyle(focusShape: .rounded(FlayerRadius.control))).focusEffectDisabled()
        .onHover { hovering.value = $0 }
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }
}

extension FlayerRow where Accessory == EmptyView {
    init(title: String, subtitle: String? = nil, symbol: String? = nil, isSelected: Bool = false,
         isDimmed: Bool = false, isPlaying: Bool = false, showsCheckmark: Bool = false, action: @escaping () -> Void) {
        self.init(title: title, subtitle: subtitle, symbol: symbol, isSelected: isSelected,
                  isDimmed: isDimmed, isPlaying: isPlaying, showsCheckmark: showsCheckmark, action: action) { EmptyView() }
    }
}

/// What a row of a list lies on: the selected or hovered fill, or in the room the band of light. A row inside a `RoomBeamList` leaves
/// the band to the list, which slides it.
struct FlayerRowGround: View {
    let isSelected: Bool
    let isHovering: Bool
    @Environment(\.flayerFamily) private var family
    @Environment(\.roomBeam) private var list

    var body: some View {
        if family == .room {
            if list == nil, isSelected || isHovering { RoomBeam(strength: isSelected ? 1 : RoomPalette.hoverBeam) }
        } else {
            RoundedRectangle(cornerRadius: FlayerRadius.control, style: .continuous)
                .fill(isSelected ? AnyShapeStyle(FlayerPalette.selectedFill) : (isHovering ? AnyShapeStyle(FlayerPalette.quietFill) : AnyShapeStyle(Color.clear)))
        }
    }
}

/// Labeled slider row with value readout and reset: a `PlayerSliderRow` whose words do not fit beside its slider.
struct FlayerSliderRow: View {
    let title: String
    @Binding var value: Double
    var range: ClosedRange<Double>
    var step: Double? = nil
    var defaultValue: Double? = nil
    var fillsFromDefault = false
    var format: (Double) -> String = { FlayerL10n.decimal("%.0f", $0) }
    var onCommit: ((Double) -> Void)? = nil

    var body: some View {
        VStack(alignment: .leading, spacing: FlayerSpace.xs) {
            HStack {
                PlayerListTitle(title)
                Spacer()
                Text(format(value))
                    .flayerFont(.time)
                    .foregroundStyle(FlayerPalette.textPrimary)
                    .contentTransition(.numericText(value: value))
                if let defaultValue, abs(value - defaultValue) > .ulpOfOne {
                    Button {
                        value = defaultValue
                        onCommit?(defaultValue)
                    } label: {
                        Image(systemName: "arrow.counterclockwise")
                            .flayerFont(size: FlayerMetrics.sliderReset, weight: .bold)
                            .foregroundStyle(FlayerPalette.textTertiary)
                    }
                    .buttonStyle(FlayerPlainButtonStyle(focusShape: .circle)).focusEffectDisabled()
                    .help(FL("重置"))
                    .accessibilityLabel(FL("重置\(title)"))
                }
            }
            FlayerSlider(value: $value, range: range, step: step,
                         centerMark: defaultValue, fillsFromMark: fillsFromDefault, onCommit: onCommit,
                         accessibilityTitle: title, accessibilityText: format)
        }
        .padding(.vertical, FlayerSpace.xs)
    }
}

/// A switch with a title and an optional caption under it. In every language but Simplified Chinese a one-line caption that would
/// leave a single short word on its last line is set at `FlayerLineBreaks.orphanScale` when that removes the orphan (D15).
struct FlayerToggleRow: View {
    let title: String
    var subtitle: String? = nil
    @Binding var isOn: Bool
    /// `true`: the caption is set by the balanced break of `FlayerBalancedTitle` (no lone last word in any language but Simplified
    /// Chinese) instead of the 0.9 orphan scale.
    var balancedCaption = false
    @Environment(\.flayerTextScale) private var textScale
    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.flayerFamily) private var family
    @Environment(\.roomInk) private var ink
    @StateObject private var captionWidth = FlayerLocal<CGFloat>(0)

    private var titleStyle: AnyShapeStyle { isEnabled ? AnyShapeStyle(FlayerPalette.textPrimary) : AnyShapeStyle(FlayerPalette.textDisabled) }
    private var captionStyle: AnyShapeStyle { isEnabled ? AnyShapeStyle(FlayerPalette.textSecondary) : AnyShapeStyle(FlayerPalette.textDisabled) }

    @ViewBuilder private func caption(_ text: String, scale: CGFloat) -> some View {
        if balancedCaption {
            FlayerBalancedTitle(text: text, style: .caption, leading: true).foregroundStyle(captionStyle).fixedSize(horizontal: false, vertical: true)
        } else {
            FlayerShortText(text: text, style: .caption, relativeScale: scale)
                .foregroundStyle(captionStyle)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    var body: some View {
        let scale: CGFloat = FlayerL10n.current == .zhHans || captionWidth.value <= 0 || subtitle == nil ? 1
            : FlayerLineBreaks.scale(for: subtitle ?? "", style: .caption, textScale: textScale, width: captionWidth.value)
        HStack(alignment: .center, spacing: FlayerSpace.md) {
            VStack(alignment: .leading, spacing: FlayerSpace.xxs) {
                FlayerShortText(text: title, style: .body).foregroundStyle(titleStyle)
                if let subtitle { caption(subtitle, scale: scale) }
            }
            // The column takes all the room the switch leaves (not only the width of its longest line), so that the rule below
            // measures the width the caption is really wrapped at.
            .frame(maxWidth: .infinity, alignment: .leading)
            .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { width in
                if abs(captionWidth.value - width) > 0.5 { captionWidth.value = width }
            }
            Spacer(minLength: FlayerSpace.sm)
            Toggle(title, isOn: $isOn)
                .labelsHidden()
                .toggleStyle(.switch)
                .controlSize(.small)
                .tint(family == .room ? Color(nsColor: ink.tint) : FlayerPalette.accent)
                .opacity(isEnabled ? 1 : FlayerDisabledLook.controlOpacity)
        }
        .padding(.vertical, FlayerSpace.xs)
        .accessibilityElement(children: .combine)
    }
}

/// How a control that is switched off looks beside its enabled neighbours: the control at this opacity (the 45 % the old dimmed equalizer
/// used) and its label in `FlayerPalette.textDisabled`.
enum FlayerDisabledLook {
    static let controlOpacity: Double = 0.45
}

/// An empty state as one composed block, centred in its container: an icon square, a title, an optional caption and an
/// optional capsule. The small block (38 pt square, `cardTitle`, `cardCaption`) belongs in sheets and panes; the large one
/// (56 pt square with radius 16, `sectionTitle`, `surfaceBody` in secondary, a regular capsule) is for a container of at least
/// 480 × 320, such as a browser's right pane or a full-window error. `scale` is `.small` by default; `.adaptive` measures
/// its container and picks the large block from `emptyStateLargeContainer`. `minHeight` keeps a container that holds nothing
/// else (a sheet) from collapsing; the default fills the container.
///
/// In the room it is text on the ground, like the words about a film: no icon square, at the left edge of its container, a large one
/// with its lower edge where a hero's buttons end.
struct FlayerEmptyState: View {
    enum Scale: Equatable { case small, large, adaptive }

    let symbol: String
    let title: String
    var message: String? = nil
    var actionTitle: String? = nil
    var action: (() -> Void)? = nil
    var minHeight: CGFloat? = nil
    var actionStyle: FlayerPillButton.Style = .secondary
    var scale: Scale = .small
    var isBusy = false
    /// A second capsule next to the first (the drive browser's empty pane offers two ways to add a source).
    var secondActionTitle: String? = nil
    var secondAction: (() -> Void)? = nil
    /// The style of the second capsule; nil takes the style of the first.
    var secondActionStyle: FlayerPillButton.Style? = nil
    /// Limits the width of the title and message (long text wraps instead of running across a wide container).
    var textMaxWidth: CGFloat? = nil
    @Environment(\.flayerFamily) private var family
    @Environment(\.roomFrame) private var roomFrame

    static func symbolColor(_ symbol: String) -> Color {
        symbol.hasPrefix("exclamationmark.triangle") ? FlayerPalette.warning : FlayerPalette.accent
    }

    /// Whether a container of this size gets the large block.
    static func isLarge(_ size: CGSize) -> Bool {
        size.width >= FlayerMetrics.emptyStateLargeContainer.width && size.height >= FlayerMetrics.emptyStateLargeContainer.height
    }

    var body: some View {
        if family == .room { room } else { composed }
    }

    /// The room under the block: where a hero's lower edge is in a container that ends at the window's; none in a container too low for that.
    static func roomBottom(containerHeight: CGFloat, shelfBand: CGFloat = RoomMetrics.shelfBand) -> CGFloat? {
        let below = shelfBand + RoomMetrics.heroShelfGap
        return containerHeight >= below + RoomMetrics.emptyStateMinimum ? below : nil
    }

    @ViewBuilder private var room: some View {
        if scale == .small {
            roomBlock(large: false)
                .padding(.vertical, FlayerSpace.xl)
                .frame(maxWidth: .infinity, minHeight: minHeight, maxHeight: .infinity, alignment: .leading)
                .accessibilityElement(children: .contain)
        } else {
            GeometryReader { proxy in
                let bottom = Self.roomBottom(containerHeight: proxy.size.height, shelfBand: roomFrame?.shelfBand ?? RoomMetrics.shelfBand)
                ViewThatFits(in: .vertical) {
                    roomBlock(large: true)
                    roomBlock(large: false)
                    FlayerScrollView { roomBlock(large: false) }
                }
                .padding(.bottom, bottom ?? 0)
                .frame(width: proxy.size.width, height: proxy.size.height, alignment: bottom == nil ? .leading : .bottomLeading)
                .accessibilityElement(children: .contain)
            }
            .frame(minHeight: minHeight)
        }
    }

    private func roomBlock(large: Bool) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(alignment: .firstTextBaseline, spacing: FlayerSpace.control) {
                if isBusy { ProgressView().progressViewStyle(.circular).controlSize(.small) }
                FlayerBalancedTitle(text: title, style: large ? .roomPage : .roomShelf, leading: true).foregroundStyle(FlayerPalette.textPrimary)
                    .accessibilityAddTraits(.isHeader)
            }
            if let message, !message.isEmpty {
                Text(message).flayerFont(.roomBody).lineSpacing(RoomMetrics.overviewLineSpacing).foregroundStyle(FlayerPalette.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.top, FlayerSpace.sm)
            }
            if let actionTitle, let action {
                FlayerFlowLayout(spacing: RoomMetrics.heroActionGap) {
                    FlayerPillButton(title: actionTitle, style: actionStyle, size: large ? .hero : .regular, action: action)
                    if let secondActionTitle, let secondAction {
                        FlayerPillButton(title: secondActionTitle, style: secondActionStyle ?? actionStyle, size: large ? .hero : .regular, action: secondAction)
                    }
                }
                .padding(.top, RoomMetrics.heroActionsTop)
            }
        }
        .frame(maxWidth: textMaxWidth ?? RoomMetrics.textColumn, alignment: .leading)
        .fixedSize(horizontal: false, vertical: true)
        .flayerLayoutProbe("emptyState.block")
    }

    @ViewBuilder private var composed: some View {
        switch scale {
        case .small:
            smallBlock
        case .large:
            ViewThatFits(in: .vertical) {
                blockContent(large: true, fullMessage: true, showsHelp: false)
                blockContent(large: false, fullMessage: true, showsHelp: false)
                blockContent(large: false, fullMessage: false, showsHelp: true)
            }
            .frame(maxWidth: .infinity, minHeight: minHeight, maxHeight: .infinity)
            .accessibilityElement(children: .contain)
        case .adaptive:
            GeometryReader { proxy in
                Group {
                    if Self.isLarge(proxy.size) {
                        ViewThatFits(in: .vertical) {
                            blockContent(large: true, fullMessage: true, showsHelp: false)
                            blockContent(large: false, fullMessage: true, showsHelp: false)
                            blockContent(large: false, fullMessage: false, showsHelp: true)
                        }
                    } else {
                        ViewThatFits(in: .vertical) {
                            blockContent(large: false, fullMessage: true, showsHelp: false)
                            blockContent(large: false, fullMessage: false, showsHelp: true)
                        }
                    }
                }
                .frame(width: proxy.size.width, height: proxy.size.height)
                .accessibilityElement(children: .contain)
            }
            .frame(minHeight: minHeight)
        }
    }

    private var smallBlock: some View {
        blockStack(large: false, fullMessage: false, showsHelp: false)
            .flayerLayoutProbe("emptyState.block")
            .frame(maxWidth: .infinity, minHeight: minHeight)
            .frame(maxHeight: .infinity)
            .padding(.vertical, FlayerSpace.xl)
            .padding(.horizontal, FlayerSpace.lg)
            .accessibilityElement(children: .contain)
    }

    private func blockContent(large: Bool, fullMessage: Bool, showsHelp: Bool) -> some View {
        blockStack(large: large, fullMessage: fullMessage, showsHelp: showsHelp)
            .padding(.vertical, FlayerSpace.xl)
            .padding(.horizontal, FlayerSpace.lg)
            .frame(maxWidth: .infinity)
            .flayerLayoutProbe("emptyState.block")
    }

    private func blockStack(large: Bool, fullMessage: Bool, showsHelp: Bool) -> some View {
        let tile = large ? FlayerMetrics.emptyTileLarge : FlayerMetrics.actionIconTile
        let radius = large ? FlayerRadius.emptyTileLarge : FlayerRadius.iconTile
        return VStack(spacing: large ? FlayerMetrics.emptyStateLargeGap : FlayerMetrics.emptyStateGap) {
            Group {
                if isBusy {
                    ProgressView().progressViewStyle(.circular).controlSize(.small)
                } else {
                    Image(systemName: symbol)
                        .font(.flayerGlyph(large ? FlayerMetrics.emptyTileLargeSymbolSize : FlayerMetrics.actionIconSymbolSize))
                        .foregroundStyle(Self.symbolColor(symbol))
                }
            }
            .frame(width: tile, height: tile)
            .background(RoundedRectangle(cornerRadius: radius, style: .continuous).fill(FlayerPalette.selectedFill))
            .flayerLayoutProbe("emptyState.tile")
            .accessibilityHidden(true)
            VStack(spacing: FlayerSpace.xxs) {
                FlayerBalancedTitle(text: title, style: large ? .sectionTitle : .cardTitle).foregroundStyle(FlayerPalette.textPrimary)
                    .layoutPriority(1)
                if let message {
                    messageView(message, large: large, fullMessage: fullMessage, showsHelp: showsHelp)
                }
            }
            .multilineTextAlignment(.center)
            .frame(maxWidth: textMaxWidth)
            if let actionTitle, let action {
                HStack(spacing: FlayerSpace.sm) {
                    FlayerPillButton(title: actionTitle, style: actionStyle, action: action)
                    if let secondActionTitle, let secondAction { FlayerPillButton(title: secondActionTitle, style: secondActionStyle ?? actionStyle, action: secondAction) }
                }
                .padding(.top, FlayerSpace.xs)
            }
        }
    }

    @ViewBuilder private func messageView(_ text: String, large: Bool, fullMessage: Bool, showsHelp: Bool) -> some View {
        let base = FlayerShortText(text: text, style: large ? .surfaceBody : .cardCaption)
            .foregroundStyle(FlayerPalette.textSecondary)
            .truncationMode(.tail)
            .fixedSize(horizontal: false, vertical: fullMessage)
            .frame(maxWidth: large ? FlayerMetrics.emptyStateLargeContainer.width : nil)
        if showsHelp {
            base.help(text)
        } else {
            base
        }
    }
}

// MARK: - Field

extension View {
    /// The control behind `focus` gets the keys when this view appears. Not in the same turn: SwiftUI puts off a request that is made while a
    /// button comes up beside the control until it draws the window once more, and over a page at rest it never does. No timed delay either,
    /// which races a slow first layout.
    func takesKeys(_ focus: FocusState<Bool>.Binding) -> some View {
        onAppear { DispatchQueue.main.async { focus.wrappedValue = true } }
    }
}

/// Single-line text input in the Flayer style: a field (rounded rectangle, radius 8) or a search field (radius 9, with a
/// magnifying glass and a clear button, never a capsule). One look: the label colour at 5 % (white at 10 % over video), no
/// border at rest and a 2 pt ring (the accent, white over video) while it is being edited. Regular is 34 high, the main input
/// of a dialog or sheet; compact is 30, for search fields and fields inside rows (`minHeight` overrides; a search field
/// defaults to compact). In the room a search field is a capsule of glass, 44 high, and the ring of any field is 1.5 pt.
struct FlayerField: View {
    enum Style { case field, search }

    let placeholder: String
    @Binding var text: String
    var style: Style = .field
    /// Leading SF Symbol; the search style defaults to a magnifying glass.
    var symbol: String? = nil
    var isSecure = false
    /// Focuses the field when it appears (sheets and overlays whose first action is typing).
    var autofocus = false
    var minHeight: CGFloat? = nil
    /// Tabular digits, for timecodes and numbers.
    var monospacedDigits = false
    /// Draws the ring in the warning colour (a value that does not parse).
    var isInvalid = false
    var onSubmit: (() -> Void)? = nil
    /// Focuses the field again each time the value changes (a shortcut that jumps to it); 0, the default, never does.
    var focusRequest = 0

    @FocusState private var focused: Bool
    @StateObject private var remake = FlayerFieldRemake()
    @Environment(\.flayerFocusOverride) private var focusOverride
    @Environment(\.flayerFamily) private var family
    @Environment(\.flayerTextScale) private var textScale

    private var isGlass: Bool { family == .room && style == .search }

    private var leadingSymbol: String? { symbol ?? (style == .search ? "magnifyingglass" : nil) }
    private var height: CGFloat {
        minHeight ?? (isGlass ? RoomMetrics.topBarHeight : style == .search ? FlayerMetrics.compactFieldHeight : FlayerMetrics.fieldHeight)
    }
    /// The full-size search field of the room has the type of the button it grows out of (`RoomSearchButton`).
    private var isLarge: Bool { isGlass && height >= RoomMetrics.topBarHeight }
    private var fontSize: CGFloat { isLarge ? FlayerTextStyle.roomButton.baseSize : FlayerTextStyle.body.baseSize }
    /// What the field is given whatever the system's field says of itself (`FlayerFieldRemake`): a dialog is sized once.
    private var lineHeight: CGFloat {
        FlayerFit.lineHeight(FlayerFit.nsFont(spec: FlayerFontSpec(size: fontSize, design: monospacedDigits ? .monospaced : nil), scale: textScale))
    }
    private var ringWidth: CGFloat { family == .room ? RoomMetrics.fieldRing : FlayerMetrics.focusRingWidth }
    private var isFocused: Bool { focusOverride ?? focused }
    private var radius: CGFloat { isGlass ? height / 2 : style == .search ? FlayerRadius.search : FlayerRadius.control }
    private var shape: RoundedRectangle { RoundedRectangle(cornerRadius: radius, style: .continuous) }

    var body: some View {
        HStack(spacing: isLarge ? FlayerSpace.control : FlayerSpace.sm) {
            if let leadingSymbol { leading(leadingSymbol) }
            input
                .textFieldStyle(.plain)
                .flayerFont(FlayerFontSpec(size: fontSize, nudge: remake.nudge))
                .monospaced(monospacedDigits)
                .foregroundStyle(FlayerPalette.textPrimary)
                .focused($focused)
                .onSubmit { if !FlayerInputOwnership.composingForCurrentEvent { onSubmit?() } }
                .accessibilityLabel(placeholder)
                .id(remake.count)
                .onGeometryChange(for: FlayerFieldRemake.Fit.self) { [line = lineHeight, isEditing = focused, count = remake.count] in
                    .init(height: $0.size.height, line: line, isEditing: isEditing, count: count)
                } action: { if !isSecure { remake.see($0) } }
                .frame(height: lineHeight)
            if style == .search, !text.isEmpty { clearButton }
        }
        .padding(.horizontal, isLarge ? RoomMetrics.searchPadding : FlayerSpace.md)
        .padding(.vertical, FlayerSpace.xs)
        .frame(minHeight: height)
        .background { if !isGlass { shape.fill(FlayerPalette.field) } }
        .modifier(FlayerRoomGlass(isOn: isGlass, shape: shape, tint: RoomGlassTint.control))
        .overlay { ring }
        .onAppear {
            guard autofocus, !isSecure else { return }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) { takeKeyboard() }
        }
        .onChange(of: focusRequest) { _, new in if new != 0 { takeKeyboard() } }
        .onChange(of: focused) { _, new in if new { remake.keyboardArrived() } }
        // A field that is replaced just as the keyboard comes takes it along, and nobody asks for it again.
        .onChange(of: remake.count) {
            if focused { remake.keyboardAsked() }
            guard remake.awaitsKeyboard() else { return }
            DispatchQueue.main.async { if remake.awaitsKeyboard() { focused = true } }
        }
    }

    private func takeKeyboard() {
        if !focused { remake.keyboardAsked() }
        focused = true
    }

    private func leading(_ name: String) -> some View {
        Image(systemName: name)
            .flayerFont(size: isLarge ? RoomMetrics.searchGlyph : FlayerMetrics.fieldSymbolSize, weight: .medium)
            .foregroundStyle(family == .room ? FlayerPalette.textSecondary : FlayerPalette.textTertiary)
            // One width for every leading symbol, so placeholders line up across fields.
            .frame(width: FlayerMetrics.fieldSymbolWidth)
            .accessibilityHidden(true)
    }

    private var clearButton: some View {
        Button { text = "" } label: {
            Image(systemName: "xmark.circle.fill")
                .flayerFont(size: FlayerMetrics.fieldSymbolSize)
                .foregroundStyle(FlayerPalette.textTertiary)
        }
        .buttonStyle(FlayerPlainButtonStyle(focusShape: .circle)).focusEffectDisabled()
        .accessibilityLabel(FL("清除"))
    }

    @ViewBuilder private var input: some View {
        // The prompt carries the placeholder explicitly: inside a grouped form (labels hidden) a title alone would draw nothing.
        if isSecure { SecureField(placeholder, text: $text, prompt: Text(placeholder)) } else { TextField(placeholder, text: $text, prompt: Text(placeholder)) }
    }

    /// Nothing at rest; the 2 pt ring while editing (kept for accessibility), in the warning colour for a value that does not parse.
    @ViewBuilder private var ring: some View {
        if isInvalid {
            shape.strokeBorder(FlayerPalette.warning, lineWidth: ringWidth).clipShape(shape)
        } else if isFocused {
            shape.strokeBorder(FlayerPalette.focusRing, lineWidth: ringWidth).clipShape(shape)
        }
    }
}

/// Makes the system's field anew when it is not one line high. SwiftUI now and then lays a field out with the line height of another
/// size of text, which cuts the letters off or sets them too high; changing its font does not make it measure again, a new field does.
/// The wrong height can also stay with the font, for every field that has it: so a new field has a font of its own, a hair larger.
/// One being edited is left alone until the editing ends: a new one would lose the insertion point and what an input method composes.
/// Not for a password field, which the system measures in another way and which is a point higher at some sizes.
@MainActor final class FlayerFieldRemake: ObservableObject {
    struct Fit: Equatable, Sendable {
        var height: CGFloat, line: CGFloat, isEditing = false
        /// The field that was measured, so that a new one of the same wrong height is seen too.
        var count = 0
    }

    /// The fault passes with the first new field, seldom with a later one; one that is always of another height is left as it is.
    static let limit = 3
    @Published private(set) var count = 0
    /// A thousandth of a point for each new field, and never the same twice running.
    var nudge: CGFloat { CGFloat(count % 10) * 0.001 }
    private var tries = 0
    private var line: CGFloat = 0
    private var asked: Date?

    func see(_ fit: Fit) {
        if fit.line != line { line = fit.line; tries = 0 }
        guard abs(fit.height - fit.line) > 0.5 else { tries = 0; return }
        guard !fit.isEditing, tries < Self.limit else { return }
        tries += 1
        count += 1
    }

    /// How long a request counts for a new field. One is only kept while the keyboard is not in the field: it comes within a few passes
    /// or, in a field that is off, not at all, and a field made again long after must not take it from where it is.
    static let keyboardWait: TimeInterval = 1
    func keyboardAsked(at now: Date = Date()) { asked = now }
    func keyboardArrived() { asked = nil }
    func awaitsKeyboard(at now: Date = Date()) -> Bool { asked.map { now.timeIntervalSince($0) < Self.keyboardWait } ?? false }
}

private struct FlayerFocusOverrideKey: EnvironmentKey {
    static let defaultValue: Bool? = nil
}

extension EnvironmentValues {
    /// Forces the focused look of a `FlayerField`. Only the design gallery sets it, to show the ring in a snapshot.
    var flayerFocusOverride: Bool? {
        get { self[FlayerFocusOverrideKey.self] }
        set { self[FlayerFocusOverrideKey.self] = newValue }
    }
}

// MARK: - Form row

/// A label with an optional note and one control: the row of a dialog form or a settings-like list.
/// `.inline` puts the control at the trailing edge; `.stacked` puts a wide control (a field, a slider) under the label.
struct FlayerFormRow<Control: View>: View {
    enum Layout { case inline, stacked, column, switchRow }

    let label: String
    var note: String? = nil
    var layout: Layout = .inline
    let control: Control
    @Environment(\.flayerTextScale) private var textScale

    init(_ label: String, note: String? = nil, layout: Layout = .inline, @ViewBuilder control: () -> Control) {
        self.label = label
        self.note = note
        self.layout = layout
        self.control = control()
    }

    var body: some View {
        Group {
            switch layout {
            case .inline:
                HStack(alignment: .center, spacing: FlayerSpace.md) {
                    labels
                    Spacer(minLength: FlayerSpace.md)
                    control
                }
            case .stacked:
                VStack(alignment: .leading, spacing: FlayerSpace.sm) {
                    labels
                    control
                }
            case .switchRow:
                // A switch: the label in the form-label style (as in `.column`) over the full width, the switch at the edge.
                HStack(alignment: .center, spacing: FlayerSpace.md) {
                    Text(label).flayerFont(.callout).foregroundStyle(FlayerPalette.textSecondary)
                    Spacer(minLength: FlayerSpace.md)
                    control
                }
            case .column:
                // A label column of one width in every row of a form; the control takes the rest.
                HStack(alignment: .center, spacing: FlayerSpace.md) {
                    Text(label).flayerFont(.callout).foregroundStyle(FlayerPalette.textSecondary)
                        .frame(width: FlayerMetrics.formLabelColumn * max(textScale, 1), alignment: .leading)
                    control.frame(maxWidth: .infinity, alignment: .leading)
                }
            }
        }
        .padding(.vertical, FlayerSpace.xs)
        .accessibilityElement(children: .contain)
    }

    private var labels: some View {
        VStack(alignment: .leading, spacing: FlayerSpace.xxs) {
            Text(label).flayerFont(.body).foregroundStyle(FlayerPalette.textPrimary)
            if let note, !note.isEmpty {
                Text(note).flayerFont(.caption).foregroundStyle(FlayerPalette.textSecondary).fixedSize(horizontal: false, vertical: true)
            }
        }
    }
}

// MARK: - Panel

/// A card: the label colour at 5 %, no stroke, radius 14. Over video it is glass instead, so a panel carries the same shape
/// in both families. In the room there are no cards: the content lies on the ground, without padding, so that its left edge is the page's.
struct FlayerPanel<Content: View>: View {
    var radius: CGFloat = FlayerRadius.md
    var padding: CGFloat = FlayerSpace.lg
    /// Floating panels get a shadow; panels that sit in the page do not.
    var elevated = false
    @ViewBuilder let content: Content

    @Environment(\.flayerFamily) private var family

    private var shape: RoundedRectangle { RoundedRectangle(cornerRadius: radius, style: .continuous) }

    var body: some View {
        content
            .padding(family == .room ? 0 : padding)
            .background {
                if family == .surface { shape.fill(FlayerPalette.quietFill) }
            }
            .flayerPanelGlass(family == .onVideo, shape: shape)
            .flayerShadow(elevated && family != .room ? .panel : FlayerShadow(opacity: 0, radius: 0, y: 0))
    }
}

private extension View {
    @ViewBuilder
    func flayerPanelGlass(_ active: Bool, shape: RoundedRectangle) -> some View {
        if active { flayerGlass(.clear, in: shape) } else { self }
    }
}


// MARK: - Platform dot

/// A platform's brand colour as a small dot. Third-party identity, not interface chrome. A dot whose colour is close to its
/// ground (the near-black Niconico on a dark tile or chip, a near-white colour on a light one) gets a 1 pt ring: white at
/// 24 % in the dark appearance, black at 12 % in the light one. Every other dot has no ring.
struct FlayerBrandDot: View {
    let hex: UInt32
    var size: CGFloat = FlayerSpace.sm
    @Environment(\.colorScheme) private var colorScheme

    /// Relative luminance (sRGB) below which a brand colour disappears on a dark ground, and above which it does on a light one.
    static let darkBrandLuminance = 0.08
    static let lightBrandLuminance = 0.8

    static func luminance(of hex: UInt32) -> Double {
        func channel(_ shift: UInt32) -> Double {
            let value = Double((hex >> shift) & 0xFF) / 255
            return value <= 0.03928 ? value / 12.92 : pow((value + 0.055) / 1.055, 2.4)
        }
        return 0.2126 * channel(16) + 0.7152 * channel(8) + 0.0722 * channel(0)
    }

    static func isDarkBrand(_ hex: UInt32) -> Bool { luminance(of: hex) < darkBrandLuminance }
    static func isLightBrand(_ hex: UInt32) -> Bool { luminance(of: hex) > lightBrandLuminance }

    /// The letter drawn on a dot: black or white, whichever contrasts more with the dot's colour.
    static func glyphColor(on hex: UInt32) -> Color {
        let ground = luminance(of: hex)
        return (ground + 0.05) / 0.05 > 1.05 / (ground + 0.05) ? FlayerPalette.Surface.brandDotInk : FlayerPalette.OnVideo.text
    }

    /// Whether the dot is close to the ground it is drawn on in this appearance, so that it needs the ring.
    static func needsRing(_ hex: UInt32, dark: Bool) -> Bool { dark ? isDarkBrand(hex) : isLightBrand(hex) }

    var body: some View {
        Circle()
            .fill(Color(hex: hex))
            .overlay {
                if Self.needsRing(hex, dark: colorScheme == .dark) {
                    Circle().strokeBorder(FlayerPalette.Surface.brandDotRing, lineWidth: FlayerMetrics.outlineWidth)
                }
            }
            .frame(width: size, height: size)
    }
}
