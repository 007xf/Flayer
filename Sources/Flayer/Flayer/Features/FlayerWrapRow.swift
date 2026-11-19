import SwiftUI

/// A selectable list row whose title may take a second line before it is cut (G6): the row of a sidebar (the drive browser, the quick
/// search categories). It looks like `FlayerRow` and `FlayerSidebarRow` (34 high, radius 8, the same symbol, label and selection
/// fill) and differs in one thing: the title is never truncated in the middle. It wraps at word boundaries onto a second line, and
/// only a title that is longer still is cut at its end, with the whole title as the tooltip. The design-system rows keep their
/// one-line title (they are not changed by this stage); this row is the sidebar's answer to longer words.
struct FlayerWrapRow<Accessory: View>: View {
    let title: String
    var subtitle: String? = nil
    var symbol: String? = nil
    var isSelected = false
    let action: () -> Void
    let accessory: Accessory
    /// False for the accessory-free rows: nothing (not even a gap) follows the title, so it can use the whole row.
    var hasAccessory = true

    @StateObject private var hovering = FlayerLocal(false)
    @Environment(\.flayerHoverOverride) private var hoverOverride

    init(title: String, subtitle: String? = nil, symbol: String? = nil, isSelected: Bool = false,
         action: @escaping () -> Void, @ViewBuilder accessory: () -> Accessory) {
        self.title = title; self.subtitle = subtitle; self.symbol = symbol; self.isSelected = isSelected
        self.action = action; self.accessory = accessory()
    }

    private var hasSubtitle: Bool { !(subtitle ?? "").isEmpty }
    private var isHovering: Bool { hoverOverride ?? hovering.value }
    private var shape: RoundedRectangle { RoundedRectangle(cornerRadius: FlayerRadius.control, style: .continuous) }

    var body: some View {
        Button(action: action) {
            HStack(spacing: FlayerSpace.control) {
                if let symbol {
                    Image(systemName: symbol)
                        .font(.flayerGlyph(FlayerMetrics.rowSymbolSize))
                        .foregroundStyle(isSelected ? AnyShapeStyle(FlayerPalette.accent) : AnyShapeStyle(FlayerPalette.textSecondary))
                        .frame(width: FlayerMetrics.rowGlyph, height: FlayerMetrics.rowGlyph)
                        .accessibilityHidden(true)
                }
                VStack(alignment: .leading, spacing: FlayerSpace.xxs) {
                    FlayerSidebarEntryText(text: title, style: .rowLabel, emphasized: isSelected)
                        .foregroundStyle(FlayerPalette.textPrimary)
                    if hasSubtitle, let subtitle {
                        Text(subtitle).flayerFont(.cardCaption).foregroundStyle(FlayerPalette.textTertiary)
                            .lineLimit(1).truncationMode(.middle)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                if hasAccessory { accessory }
            }
            .padding(.horizontal, FlayerSpace.control)
            .padding(.vertical, FlayerSpace.xs)
            .frame(maxWidth: .infinity, minHeight: hasSubtitle ? FlayerMetrics.rowHeightTwoLines : FlayerMetrics.rowHeight, alignment: .leading)
            .background(shape.fill(isSelected ? AnyShapeStyle(FlayerPalette.selectedFill) : (isHovering ? AnyShapeStyle(FlayerPalette.quietFill) : AnyShapeStyle(Color.clear))))
            .contentShape(shape)
        }
        .buttonStyle(FlayerPlainButtonStyle(focusShape: .rounded(FlayerRadius.control))).focusEffectDisabled()
        .onHover { hovering.value = $0 }
        .accessibilityLabel(title)
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }
}

extension FlayerWrapRow where Accessory == EmptyView {
    init(title: String, subtitle: String? = nil, symbol: String? = nil, isSelected: Bool = false, action: @escaping () -> Void) {
        self.init(title: title, subtitle: subtitle, symbol: symbol, isSelected: isSelected, action: action) { EmptyView() }
        hasAccessory = false
    }
}

/// How wide the quick search categories and the drive browser's sidebar are in the language in use (G6): as wide as the widest
/// entry, never narrower than today's width and never wider than the rule's maximum.
enum FlayerSidebarSizing {
    /// What a row adds around its text: the sidebar's own padding on both sides, the row's padding, the symbol and the gap after it.
    static func chrome(outerPadding: CGFloat) -> CGFloat {
        outerPadding * 2 + FlayerSpace.control * 2 + FlayerMetrics.rowGlyph + FlayerSpace.control + 2
    }

    static func width(titles: [String], minimum: CGFloat, maximum: CGFloat, outerPadding: CGFloat, textScale: CGFloat) -> CGFloat {
        FlayerFit.sidebarWidth(labels: titles, font: FlayerFit.nsFont(.rowLabel, scale: textScale, emphasized: true),
                               minimum: minimum, maximum: maximum, chrome: chrome(outerPadding: outerPadding))
    }
}
