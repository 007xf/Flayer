import SwiftUI

// MARK: - Icon button

/// Circular chrome button with hover/press feedback, tooltip and optional "on" state.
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

    var body: some View {
        Button(action: action) {
            glyph
                .font(.flayerGlyph(symbolSize ?? size * 0.46, weight: .semibold))
                .foregroundStyle(foreground)
                .frame(width: size, height: size)
                .background(Circle().fill(background))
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
        return isOn ? AnyShapeStyle(FlayerPalette.accent) : AnyShapeStyle(FlayerPalette.textPrimary)
    }

    private var background: AnyShapeStyle {
        if isOn || (hovering.value && isEnabled) { return AnyShapeStyle(FlayerPalette.fillHover) }
        return AnyShapeStyle(Color.clear)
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

    var body: some View {
        configuration.label
            .scaleEffect(configuration.isPressed && !reduceMotion ? 0.92 : 1)
            .opacity(configuration.isPressed ? 0.85 : 1)
            .animation(FlayerMotion.adaptive(FlayerMotion.quick, reduceMotion: reduceMotion), value: configuration.isPressed)
            .overlay(FlayerFocusIndicator(shape: focusShape))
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
    @Environment(\.isFocused) private var isFocused

    var body: some View {
        FlayerFocusRing(shape: shape, isFocused: isFocused)
    }
}

struct FlayerFocusRing: View {
    let shape: FlayerFocusShape
    let isFocused: Bool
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
        case .circle: Circle().strokeBorder(FlayerPalette.focusRing, lineWidth: FlayerMetrics.focusRingWidth)
        case .capsule: Capsule().strokeBorder(FlayerPalette.focusRing, lineWidth: FlayerMetrics.focusRingWidth)
        case .rounded(let radius):
            RoundedRectangle(cornerRadius: radius + grow, style: .continuous).strokeBorder(FlayerPalette.focusRing, lineWidth: FlayerMetrics.focusRingWidth)
        }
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

/// The button family of every Flayer surface and card. Two sizes: regular (34 high, 14 semibold, 16 padding) and compact (26
/// high, 12 semibold, 12 padding) for dense places such as the inspector, rows, chips inside notices and controls inside
/// forms. Prominent is the accent (white over video); secondary is the label colour at 8 % (12 % under the pointer); ghost
/// has no fill (5 % under the pointer); destructive is the secondary fill with the destructive text colour, and
/// `destructiveConfirm` is the red fill of the confirming button of a destructive dialog. Disabled buttons have tertiary
/// text and the 8 % fill, except that a disabled ghost stays clear. The colours come from the family tokens, so over video
/// the same shapes are drawn in the on-video colours.
struct FlayerPillButton: View {
    enum Style { case prominent, secondary, ghost, destructive, destructiveConfirm }
    enum Size { case regular, compact }
    let title: String
    var symbol: String? = nil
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
    /// The capsule is at least this wide (its title centred): buttons of a column that must line up on both edges.
    var minWidth: CGFloat? = nil
    /// Where a title that does not fit is cut. A folder's name is cut in the middle so that its tail stays; every other pill keeps the tail.
    var truncationMode: Text.TruncationMode = .tail
    let action: () -> Void

    @StateObject private var hovering = FlayerLocal(false)
    @Environment(\.flayerHoverOverride) private var hoverOverride
    @Environment(\.flayerReduceMotion) private var reduceMotion
    @Environment(\.flayerGhostPillAlignsEdges) private var alignsEdges

    private var isHovering: Bool { (hoverOverride ?? hovering.value) && isEnabled }
    private var isCompact: Bool { size == .compact }

    @ViewBuilder private func label(_ text: String) -> some View {
        if isCompact {
            Text(text).flayerFont(.cardCaption, emphasized: true).lineLimit(1).truncationMode(truncationMode)
        } else {
            Text(text).flayerFont(.cardTitle).lineLimit(1).truncationMode(truncationMode)
        }
    }

    var body: some View {
        let edgeInset = style == .ghost ? (isCompact ? FlayerMetrics.chipPadding : FlayerMetrics.capsulePadding) : 0
        return Button(action: action) {
            HStack(spacing: FlayerMetrics.capsuleGap) {
                if let symbol {
                    Image(systemName: symbol).font(.flayerGlyph(FlayerMetrics.capsuleGlyph, weight: .semibold)).accessibilityHidden(true)
                }
                ZStack {
                    ForEach(Array(reservedTitles.enumerated()), id: \.offset) { _, reserved in
                        label(reserved).hidden().accessibilityHidden(true)
                    }
                    label(title).flayerLayoutProbe("flayer.pill.label.\(title)")
                }
            }
            .padding(.horizontal, isCompact ? FlayerMetrics.chipPadding : FlayerMetrics.capsulePadding)
            .padding(.vertical, isCompact ? FlayerMetrics.chipVerticalPadding : FlayerMetrics.capsuleVerticalPadding)
            .frame(minWidth: minWidth, minHeight: isCompact ? FlayerMetrics.chipHeight : FlayerMetrics.capsuleHeight)
            .foregroundStyle(foreground)
            .background(Capsule().fill(fill))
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

    private var foreground: AnyShapeStyle { shapeStyle(Self.textPaint(style: style, isEnabled: isEnabled, disabledRole: disabledTextRole)) }

    private var fill: AnyShapeStyle {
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

    var body: some View {
        HStack(spacing: FlayerSpace.xxs) {
            if let symbol { Image(systemName: symbol).flayerFont(size: FlayerMetrics.badgeGlyph, weight: .bold) }
            Text(text).flayerFont(.micro).tracking(0.3)
        }
        .padding(.horizontal, FlayerSpace.gap)
        .padding(.vertical, FlayerSpace.xxs)
        .frame(minHeight: FlayerMetrics.badgeHeight)
        .foregroundStyle(foreground)
        .background(Capsule().fill(fill))
        .overlay(Capsule().strokeBorder(stroke, lineWidth: FlayerMetrics.hairlineWidth).clipShape(Capsule()))
        .fixedSize()
    }

    private var foreground: AnyShapeStyle {
        switch tone {
        case .neutral: return AnyShapeStyle(FlayerPalette.textSecondary)
        case .accent: return AnyShapeStyle(FlayerPalette.accent)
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

/// Thin slider that thickens on hover. Value is reported continuously; `onCommit` fires on release.
struct FlayerSlider: View {
    @Binding var value: Double
    var range: ClosedRange<Double> = 0...1
    var step: Double? = nil
    var tint: AnyShapeStyle = AnyShapeStyle(FlayerPalette.played)
    var centerMark: Double? = nil
    var onCommit: ((Double) -> Void)? = nil
    /// VoiceOver: what the slider controls and how its value reads (not just "0.50").
    var accessibilityTitle: String = ""
    var accessibilityText: ((Double) -> String)? = nil

    @StateObject private var hovering = FlayerLocal(false)
    @StateObject private var dragging = FlayerLocal(false)
    @Environment(\.flayerReduceMotion) private var reduceMotion

    var body: some View {
        GeometryReader { proxy in
            let width = max(proxy.size.width, 1)
            let fraction = CGFloat((value - range.lowerBound) / max(range.upperBound - range.lowerBound, .ulpOfOne))
            let active = hovering.value || dragging.value
            let track: CGFloat = active ? 6 : 4
            ZStack(alignment: .leading) {
                Capsule().fill(FlayerPalette.trackBackground).frame(height: track)
                if let centerMark {
                    let c = CGFloat((centerMark - range.lowerBound) / (range.upperBound - range.lowerBound))
                    Rectangle().fill(FlayerPalette.textTertiary).frame(width: 1, height: 10).offset(x: c * width)
                }
                Capsule().fill(tint).frame(width: max(track, fraction * width), height: track)
                Circle()
                    .fill(Color.white)
                    .frame(width: active ? 12 : 0, height: active ? 12 : 0)
                    .flayerShadow(.thumb)
                    .offset(x: min(max(fraction * width - 6, -6), width - 6))
            }
            .frame(maxHeight: .infinity)
            .contentShape(Rectangle())
            .gesture(DragGesture(minimumDistance: 0)
                .onChanged { gesture in
                    dragging.value = true
                    value = quantize(Double(gesture.location.x / width))
                }
                .onEnded { gesture in
                    dragging.value = false
                    let final = quantize(Double(gesture.location.x / width))
                    value = final
                    onCommit?(final)
                })
            .animation(FlayerMotion.adaptive(FlayerMotion.quick, reduceMotion: reduceMotion), value: active)
        }
        .frame(height: 18)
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

    var body: some View {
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
    private var titleStyle: FlayerTextStyle = .sectionTitle
    private let isSurface: Bool

    init(title: String, trailing: AnyView? = nil) {
        self.title = title
        self.trailing = trailing
        self.isSurface = false
    }

    /// Section title with an optional count after it (for example 23 titles), baseline-aligned and 10 pt apart.
    init(title: String, count: String?, titleStyle: FlayerTextStyle = .sectionTitle) {
        self.title = title
        self.titleStyle = titleStyle
        self.count = count
        self.isSurface = true
    }

    var body: some View {
        if isSurface {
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
/// title `rowLabel`, second line `cardCaption`, icon 17. Selected or highlighted: the label colour at 8 % (white at 12 % over
/// video), a semibold title and an accent icon; no wash, no stroke and no checkmark. `showsCheckmark` adds a trailing check
/// for a row that means a chosen option (a choice dialog). `isPlaying` marks the playing item of a list by an accent icon
/// alone, without the selection fill.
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
        if isSelected || isPlaying { return AnyShapeStyle(FlayerPalette.accent) }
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
                        .flayerFont(.rowLabel, emphasized: isSelected)
                        .foregroundStyle(isDimmed ? FlayerPalette.textTertiary : FlayerPalette.textPrimary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                    if hasSubtitle, let subtitle {
                        (subtitleAttributed.map { Text($0) } ?? Text(subtitle))
                            .flayerFont(.cardCaption)
                            .foregroundStyle(subtitleIsSecondary ? FlayerPalette.textSecondary : FlayerPalette.textTertiary)
                            .lineLimit(1)
                    }
                }
                Spacer(minLength: FlayerSpace.xs)
                accessory
                if showsCheckmark && isSelected {
                    Image(systemName: "checkmark")
                        .flayerFont(size: FlayerMetrics.rowCheckmarkSize, weight: .bold)
                        .foregroundStyle(FlayerPalette.accent)
                }
            }
            .padding(.horizontal, FlayerSpace.control)
            .frame(maxWidth: .infinity, minHeight: hasSubtitle ? FlayerMetrics.rowHeightTwoLines : FlayerMetrics.rowHeight, alignment: .leading)
            .background(RoundedRectangle(cornerRadius: FlayerRadius.control, style: .continuous)
                .fill(isSelected ? AnyShapeStyle(FlayerPalette.selectedFill) : (isHovering ? AnyShapeStyle(FlayerPalette.quietFill) : AnyShapeStyle(Color.clear))))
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

/// Labeled slider row with value readout and reset, used by video/audio/subtitle adjustments.
struct FlayerSliderRow: View {
    let title: String
    @Binding var value: Double
    var range: ClosedRange<Double>
    var step: Double? = nil
    var defaultValue: Double? = nil
    var format: (Double) -> String = { FlayerL10n.decimal("%.0f", $0) }
    var onCommit: ((Double) -> Void)? = nil

    var body: some View {
        VStack(alignment: .leading, spacing: FlayerSpace.xs) {
            HStack {
                Text(title).flayerFont(.callout).foregroundStyle(FlayerPalette.textSecondary)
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
                         tint: AnyShapeStyle(FlayerPalette.played),
                         centerMark: defaultValue, onCommit: onCommit,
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
                .tint(FlayerPalette.accent)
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
    /// A second capsule next to the first (the drive browser's empty pane offers two ways to add a source).
    var secondActionTitle: String? = nil
    var secondAction: (() -> Void)? = nil
    /// The style of the second capsule; nil takes the style of the first.
    var secondActionStyle: FlayerPillButton.Style? = nil
    /// Limits the width of the title and message (long text wraps instead of running across a wide container).
    var textMaxWidth: CGFloat? = nil

    static func symbolColor(_ symbol: String) -> Color {
        symbol.hasPrefix("exclamationmark.triangle") ? FlayerPalette.warning : FlayerPalette.accent
    }

    /// Whether a container of this size gets the large block.
    static func isLarge(_ size: CGSize) -> Bool {
        size.width >= FlayerMetrics.emptyStateLargeContainer.width && size.height >= FlayerMetrics.emptyStateLargeContainer.height
    }

    var body: some View {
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
            Image(systemName: symbol)
                .font(.flayerGlyph(large ? FlayerMetrics.emptyTileLargeSymbolSize : FlayerMetrics.actionIconSymbolSize))
                .foregroundStyle(Self.symbolColor(symbol))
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

/// Single-line text input in the Flayer style: a field (rounded rectangle, radius 8) or a search field (radius 9, with a
/// magnifying glass and a clear button, never a capsule). One look: the label colour at 5 % (white at 10 % over video), no
/// border at rest and a 2 pt ring (the accent, white over video) while it is being edited. Regular is 34 high, the main input
/// of a dialog or sheet; compact is 30, for search fields and fields inside rows (`minHeight` overrides; a search field
/// defaults to compact).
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
    @Environment(\.flayerFocusOverride) private var focusOverride

    private var leadingSymbol: String? { symbol ?? (style == .search ? "magnifyingglass" : nil) }
    private var height: CGFloat { minHeight ?? (style == .search ? FlayerMetrics.compactFieldHeight : FlayerMetrics.fieldHeight) }
    private var isFocused: Bool { focusOverride ?? focused }
    private var radius: CGFloat { style == .search ? FlayerRadius.search : FlayerRadius.control }
    private var shape: RoundedRectangle { RoundedRectangle(cornerRadius: radius, style: .continuous) }

    var body: some View {
        HStack(spacing: FlayerSpace.sm) {
            if let leadingSymbol { leading(leadingSymbol) }
            input
                .textFieldStyle(.plain)
                .flayerFont(.body)
                .monospaced(monospacedDigits)
                .foregroundStyle(FlayerPalette.textPrimary)
                .focused($focused)
                .onSubmit { if !FlayerInputOwnership.composingForCurrentEvent { onSubmit?() } }
                .accessibilityLabel(placeholder)
            if style == .search, !text.isEmpty { clearButton }
        }
        .padding(.horizontal, FlayerSpace.md)
        .padding(.vertical, FlayerSpace.xs)
        .frame(minHeight: height)
        .background(shape.fill(FlayerPalette.field))
        .overlay { ring }
        .onAppear {
            guard autofocus, !isSecure else { return }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) { focused = true }
        }
        .onChange(of: focusRequest) { _, new in if new != 0 { focused = true } }
    }

    private func leading(_ name: String) -> some View {
        Image(systemName: name)
            .flayerFont(size: FlayerMetrics.fieldSymbolSize, weight: .medium)
            .foregroundStyle(FlayerPalette.textTertiary)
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
            shape.strokeBorder(FlayerPalette.warning, lineWidth: FlayerMetrics.focusRingWidth)
        } else if isFocused {
            shape.strokeBorder(FlayerPalette.focusRing, lineWidth: FlayerMetrics.focusRingWidth)
        }
    }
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
/// in both families.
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
            .padding(padding)
            .background {
                if family == .surface { shape.fill(FlayerPalette.quietFill) }
            }
            .flayerPanelGlass(family == .onVideo, shape: shape)
            .flayerShadow(elevated ? .panel : FlayerShadow(opacity: 0, radius: 0, y: 0))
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
