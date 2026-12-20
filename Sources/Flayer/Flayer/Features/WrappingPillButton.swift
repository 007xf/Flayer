import SwiftUI

/// A pill button whose title may take a second line (G2c, P14). `FlayerPillButton` keeps one line and cuts the title, which a long
/// translated title ("Open Settings › Accounts") must not suffer; this draws the same capsule from the same tokens
/// (`FlayerPillButton.fillPaint` / `textPaint`), with the title wrapping at word boundaries onto at most `maxLines` lines and the
/// capsule growing in height instead. A title that fits stays on one line and the button is then the size of `FlayerPillButton`.
struct FlayerWrappingPillButton: View {
    let title: String
    var symbol: String?
    var style: FlayerPillButton.Style = .secondary
    var size: FlayerPillButton.Size = .regular
    var isEnabled = true
    var maxLines = 2
    /// The capsule takes the width it is offered (the buttons of a column share one width).
    var fillsWidth = false
    let action: () -> Void

    @StateObject private var hovering = FlayerLocal(false)
    @Environment(\.flayerHoverOverride) private var hoverOverride
    @Environment(\.flayerReduceMotion) private var reduceMotion

    private var isHovering: Bool { (hoverOverride ?? hovering.value) && isEnabled }
    private var isCompact: Bool { size == .compact }

    var body: some View {
        Button(action: action) {
            HStack(spacing: FlayerMetrics.capsuleGap) {
                if let symbol {
                    Image(systemName: symbol).font(.flayerGlyph(FlayerMetrics.capsuleGlyph, weight: .semibold)).accessibilityHidden(true)
                }
                Text(title).flayerFont(isCompact ? .cardCaption : .cardTitle, emphasized: isCompact)
                    .lineLimit(maxLines).multilineTextAlignment(.center).fixedSize(horizontal: false, vertical: true)
            }
            .padding(.horizontal, isCompact ? FlayerMetrics.chipPadding : FlayerMetrics.capsulePadding)
            .frame(maxWidth: fillsWidth ? .infinity : nil)
            .padding(.vertical, isCompact ? FlayerMetrics.chipVerticalPadding : FlayerMetrics.capsuleVerticalPadding)
            .frame(minHeight: isCompact ? FlayerMetrics.chipHeight : FlayerMetrics.capsuleHeight)
            .foregroundStyle(Self.shapeStyle(FlayerPillButton.textPaint(style: style, isEnabled: isEnabled)))
            .background(Capsule().fill(Self.shapeStyle(FlayerPillButton.fillPaint(style: style, isEnabled: isEnabled, isHovering: isHovering),
                                                      dimmed: isHovering && (style == .prominent || style == .destructiveConfirm))))
            .contentShape(Capsule())
        }
        .buttonStyle(FlayerPressStyle(focusShape: .capsule)).focusEffectDisabled()
        .disabled(!isEnabled)
        .onHover { hovering.value = $0 }
        .animation(FlayerMotion.adaptive(FlayerMotion.quick, reduceMotion: reduceMotion), value: isHovering)
        .help(title)
        .accessibilityLabel(title)
    }

    private static func shapeStyle(_ paint: FlayerPillButton.Paint, dimmed: Bool = false) -> AnyShapeStyle {
        switch paint {
        case .token(let role): return dimmed ? AnyShapeStyle(FlayerToken(role: role).opacity(FlayerMetrics.capsuleHoverOpacity)) : AnyShapeStyle(FlayerToken(role: role))
        case .live: return AnyShapeStyle(FlayerPalette.live.opacity(dimmed ? FlayerMetrics.capsuleHoverOpacity : 1))
        case .white: return AnyShapeStyle(Color.white)
        case .clear: return AnyShapeStyle(Color.clear)
        }
    }
}
