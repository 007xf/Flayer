import SwiftUI

/// Layout decisions of the inspector and the playback-info card, as pure functions so a test can state them (rules G1, G2, G4).
enum InspectorFit {
    /// A label column never takes more than this share of the row (G1); past it the label wraps at word boundaries.
    static let labelShare: CGFloat = 0.5

    /// The room a tab's rows have: the inspector's width at this text scale less the tab's side padding.
    static func contentWidth(textScale: CGFloat) -> CGFloat {
        FlayerMetrics.inspectorWidth(scale: textScale) - FlayerSpace.md * 2
    }

    /// The width of one label column shared by every row of a card or tab (G1): the widest label in the language in use, at
    /// most `labelShare` of `containerWidth`, never narrower than its widest word, and never narrower than `minimum` (the width
    /// the Simplified Chinese layout has always used). Measured with the real font; two points of slack keep a label from
    /// wrapping on a rounding difference. `labels` is every label the card can show, so the column does not move when a row
    /// appears.
    static func labelColumn(labels: [String], style: FlayerTextStyle, scale: CGFloat, containerWidth: CGFloat, minimum: CGFloat) -> CGFloat {
        let font = FlayerFit.nsFont(style, scale: scale)
        let measured = FlayerFit.labelColumnWidth(labels: labels, font: font, cap: containerWidth * labelShare)
        return max(minimum, ceil(measured) + 2)
    }
}

/// A menu in the inspector: one look in every arrangement (D4) - the plate and trailing chevron of the engine pop-up
/// (`FlayerSegmentPopup`), with the row's glyph in front when it has one. `fills: false` is the content-sized form for a row
/// where the menu sits beside its label or other controls; `fills: true` is the form below them, at the full width of its
/// column, whose title takes a second line and is then cut at the tail (the tooltip carries the whole title),
/// so a menu can never make a panel wider than it is (P6, G4).
struct InspectorMenu<Items: View>: View {
    let title: String
    var symbol: String? = nil
    var fills = false
    @ViewBuilder var items: Items
    @Environment(\.isEnabled) private var isEnabled

    var body: some View {
        // The button style, not the borderless one: that one flattens a custom label to an image and a title and drops the plate.
        Menu { items } label: { InspectorMenuLabel(title: title, symbol: symbol, fills: fills) }
            .menuStyle(.button).menuIndicator(.hidden)
            .buttonStyle(FlayerPressStyle(focusShape: .rounded(FlayerRadius.control))).focusEffectDisabled()
            .fixedSize(horizontal: !fills, vertical: true)
            .frame(maxWidth: fills ? .infinity : nil)
            .opacity(isEnabled ? 1 : FlayerDisabledLook.controlOpacity)
            .help(title)
            .accessibilityLabel(title)
    }
}

/// A row of the inspector with a label and a menu (D4, D2 order): the menu at its natural width at the trailing edge of the label's
/// row when both fit; otherwise the label above and the menu below it at the full width, the same plate.
struct InspectorMenuRow<Items: View>: View {
    let label: String
    let title: String
    var symbol: String? = nil
    @ViewBuilder var items: Items
    @Environment(\.isEnabled) private var isEnabled

    var body: some View { adaptive }

    private var stacked: some View {
        VStack(alignment: .leading, spacing: FlayerSpace.xs) {
            labelText.fixedSize(horizontal: false, vertical: true)
            InspectorMenu(title: title, symbol: symbol, fills: true) { items }
        }
    }

    /// Rows of one kind that follow each other decide together: put them in a `FlayerArrangementGroup`.
    private var adaptive: some View {
        FlayerArrangedRow {
            sideBySide
        } narrowest: {
            sideBySide
        } stacked: {
            stacked
        }
        .padding(.vertical, FlayerSpace.xs)
        .accessibilityElement(children: .contain)
    }

    private var labelText: some View {
        Text(label).flayerFont(.body).foregroundStyle(isEnabled ? AnyShapeStyle(FlayerPalette.textPrimary) : AnyShapeStyle(FlayerPalette.textDisabled))
    }

    private var sideBySide: some View {
        HStack(alignment: .center, spacing: FlayerSpace.md) {
            labelText.fixedSize(horizontal: true, vertical: false)
            Spacer(minLength: 0)
            InspectorMenu(title: title, symbol: symbol) { items }
        }
    }
}

/// A form row of the inspector: the label on the left and its control at the trailing edge when both fit side by side, otherwise
/// the label on its own line above the control (P6). For a menu use `InspectorMenuRow`.
struct InspectorFormRow<Control: View>: View {
    let label: String
    @ViewBuilder var control: Control

    var body: some View {
        FlayerAdaptiveRow {
            Text(label).flayerFont(.body).foregroundStyle(FlayerPalette.textPrimary)
        } control: {
            control
        }
        .padding(.vertical, FlayerSpace.xs)
        .accessibilityElement(children: .contain)
    }
}

/// Chips and small buttons of the inspector: each as wide as its text, as many rows as needed (P5).
struct InspectorChipFlow<Content: View>: View {
    @ViewBuilder var content: Content

    var body: some View {
        FlayerFlowLayout(spacing: FlayerSpace.sm, lineSpacing: FlayerSpace.xs) { content }
    }
}

/// One action chip of the subtitle tab, as data, so the same chips can be drawn as natural-width pills or as equal-width chips that
/// let their title take two lines (F3).
struct InspectorChip: Identifiable {
    var id: String { title }
    let title: String
    var symbol: String?
    var style: FlayerPillButton.Style = .secondary
    var isEnabled = true
    /// Why the chip is disabled, in the back end's words; shown as the tooltip and read as the VoiceOver hint while it is disabled.
    var disabledReason: String? = nil
    let action: () -> Void
}

extension View {
    /// The tooltip and the VoiceOver hint of an inspector chip: the reason when it is disabled and one is known, else its title.
    @ViewBuilder func inspectorChipHelp(_ chip: InspectorChip) -> some View {
        if !chip.isEnabled, let reason = chip.disabledReason {
            help(reason).accessibilityHint(reason)
        } else {
            help(chip.title)
        }
    }
}

extension InspectorFit {
    /// How the five action chips of the subtitle tab are arranged when the two Simplified Chinese rows do not fit (D12, F3).
    enum ChipArrangement: Equatable {
        /// All chips flow at their natural width: used while that already puts two chips on a row.
        case flow
        /// Equal-width chips in `columns` columns; a title may take two lines inside its chip.
        case grid(columns: Int)
    }

    /// The width a compact chip needs for its title on one line: plate padding on both sides, the glyph when there is one, the title.
    static func chipNaturalWidth(title: String, hasSymbol: Bool, scale: CGFloat) -> CGFloat {
        let font = FlayerFit.nsFont(.cardCaption, scale: scale, emphasized: true)
        let glyph = hasSymbol ? FlayerTextStyle.scaledSize(FlayerMetrics.capsuleGlyph, scale: scale) + FlayerMetrics.capsuleGap : 0
        return ceil(FlayerFit.textWidth(title, font: font) + glyph) + FlayerMetrics.chipPadding * 2 + 2
    }

    /// The room a chip's title has inside a chip of `chipWidth`.
    static func chipTitleWidth(chipWidth: CGFloat, hasSymbol: Bool, scale: CGFloat) -> CGFloat {
        let glyph = hasSymbol ? FlayerTextStyle.scaledSize(FlayerMetrics.capsuleGlyph, scale: scale) + FlayerMetrics.capsuleGap : 0
        return chipWidth - FlayerMetrics.chipPadding * 2 - glyph - 2
    }

    /// Flow while the natural-width chips pair up (at most half as many rows as chips, rounded up); otherwise two equal columns when every
    /// title fits in two lines at half the width without breaking a word (a title may break after a hyphen between two letters that is already in it); otherwise one column of full-width chips. Pure; the chips are
    /// `(title, hasSymbol)`.
    static func chipArrangement(_ chips: [(title: String, hasSymbol: Bool)], width: CGFloat, scale: CGFloat) -> ChipArrangement {
        let spacing = FlayerSpace.sm
        let naturals = chips.map { chipNaturalWidth(title: $0.title, hasSymbol: $0.hasSymbol, scale: scale) }
        let rows = FlayerFlowLayout.breakLines(widths: naturals, available: width, spacing: spacing)
        if rows.count <= (chips.count + 1) / 2 { return .flow }
        let half = (width - spacing) / 2
        let font = FlayerFit.nsFont(.cardCaption, scale: scale, emphasized: true)
        let fitsTwoLines = chips.allSatisfy {
            let room = chipTitleWidth(chipWidth: half, hasSymbol: $0.hasSymbol, scale: scale)
            return room > 0 && FlayerFit.widestUnbreakable(in: $0.title, font: font, breakingAfterHyphens: true) <= room && FlayerFit.lineCount($0.title, font: font, width: room) <= 2
        }
        return fitsTwoLines ? .grid(columns: 2) : .grid(columns: 1)
    }
}

/// The action chips of the subtitle tab. The first `firstGroup` chips on one row and the rest on another (the Simplified Chinese
/// layout) when both fit unwrapped; otherwise all of them in one `FlayerFlowLayout` while that pairs them up (D12); otherwise as
/// equal-width chips, two to a row where a title may take two lines inside its chip, one per row when even that does not fit (F3).
struct InspectorChipGroups: View {
    let first: [InspectorChip]
    let second: [InspectorChip]
    @Environment(\.flayerTextScale) private var textScale

    private var all: [InspectorChip] { first + second }

    var body: some View {
        ViewThatFits(in: .horizontal) {
            VStack(alignment: .leading, spacing: FlayerSpace.xxs) {
                row(first).padding(.vertical, FlayerSpace.gap)
                row(second).padding(.bottom, FlayerSpace.gap)
            }
            fallback.padding(.vertical, FlayerSpace.gap)
        }
    }

    @ViewBuilder private var fallback: some View {
        switch InspectorFit.chipArrangement(all.map { ($0.title, $0.symbol != nil) }, width: InspectorFit.contentWidth(textScale: textScale), scale: textScale) {
        case .flow:
            InspectorChipFlow { ForEach(all) { pill($0) } }
        case .grid(let columns):
            VStack(spacing: FlayerSpace.xs) {
                ForEach(Array(stride(from: 0, to: all.count, by: columns)), id: \.self) { start in
                    HStack(spacing: FlayerSpace.sm) {
                        ForEach(0..<columns, id: \.self) { offset in
                            if start + offset < all.count {
                                InspectorWrappingChip(chip: all[start + offset])
                            } else {
                                Color.clear.frame(maxWidth: .infinity)
                            }
                        }
                    }
                    .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
    }

    private func pill(_ chip: InspectorChip) -> some View {
        FlayerPillButton(title: chip.title, symbol: chip.symbol, style: chip.style, size: .compact, isEnabled: chip.isEnabled, action: chip.action)
            .inspectorChipHelp(chip)
    }

    private func row(_ chips: [InspectorChip]) -> some View {
        HStack(spacing: FlayerSpace.sm) { ForEach(chips) { pill($0) } }
            .fixedSize(horizontal: true, vertical: false)
            .frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// The compact pill of the design system drawn at the width its column gives it, its title taking up to two lines (F3). The same
/// fills, text colours, fonts and paddings as `FlayerPillButton(size: .compact)`; the chip is as tall as its row.
struct InspectorWrappingChip: View {
    let chip: InspectorChip
    @StateObject private var hovering = FlayerLocal(false)
    @Environment(\.flayerHoverOverride) private var hoverOverride
    @Environment(\.flayerReduceMotion) private var reduceMotion

    private var isHovering: Bool { (hoverOverride ?? hovering.value) && chip.isEnabled }

    var body: some View {
        Button(action: chip.action) {
            HStack(spacing: FlayerMetrics.capsuleGap) {
                if let symbol = chip.symbol {
                    Image(systemName: symbol).font(.flayerGlyph(FlayerMetrics.capsuleGlyph, weight: .semibold)).accessibilityHidden(true)
                }
                Text(chip.title).flayerFont(.cardCaption, emphasized: true)
                    .lineLimit(2).multilineTextAlignment(.center).fixedSize(horizontal: false, vertical: true)
            }
            .padding(.horizontal, FlayerMetrics.chipPadding)
            .padding(.vertical, FlayerMetrics.chipVerticalPadding)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .frame(minHeight: FlayerMetrics.chipHeight)
            .foregroundStyle(Self.shapeStyle(FlayerPillButton.textPaint(style: chip.style, isEnabled: chip.isEnabled)))
            .background(Capsule().fill(Self.shapeStyle(FlayerPillButton.fillPaint(style: chip.style, isEnabled: chip.isEnabled, isHovering: isHovering),
                                                      dimmed: isHovering && chip.style == .prominent)))
            .contentShape(Capsule())
        }
        .buttonStyle(FlayerPressStyle(focusShape: .capsule)).focusEffectDisabled()
        .disabled(!chip.isEnabled)
        .onHover { hovering.value = $0 }
        .animation(FlayerMotion.adaptive(FlayerMotion.quick, reduceMotion: reduceMotion), value: isHovering)
        .inspectorChipHelp(chip)
        .accessibilityLabel(chip.title)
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

extension InspectorFit {
    /// The share of the row the label column of the shader summary may take: half (G1), or up to `shaderLabelWiderShare` when that lets the
    /// widest label stay on one line, so one label does not wrap beside a twin that fits (pt-BR "Antes do / redimensionamento" next to
    /// "Após o redimensionamento", D18).
    static let shaderLabelWiderShare: CGFloat = 0.6

    static func shaderLabelShare(labels: [String], scale: CGFloat) -> CGFloat {
        let font = FlayerFit.nsFont(.cardCaption, scale: scale)
        let widest = labels.map { FlayerFit.textWidth($0, font: font) }.max() ?? 0
        let total = contentWidth(textScale: scale)
        return widest > total * labelShare && widest + 2 <= total * shaderLabelWiderShare ? shaderLabelWiderShare : labelShare
    }
}

/// The current stacks of the custom shader chain, as two rows of label and value: the label column is as wide as its widest
/// label (in Simplified Chinese the 44 pt the settings pane uses), a label wraps at word boundaries, and the value wraps next to
/// it instead of being squeezed into a few characters (G1, P6).
struct InspectorShaderChainSummary: View {
    let video: FlayerVideoCommandService
    @Environment(\.flayerTextScale) private var textScale

    var body: some View {
        let _ = video.changes.count
        let p = video.preferences
        let rows = [(FL("缩放前"), ShaderChainSummary.describe(p.preShaders, enabled: p.preShadersEnabled), !p.preShaders.isEmpty && p.preShadersEnabled),
                    (FL("缩放后"), ShaderChainSummary.describe(p.postShaders, enabled: p.postShadersEnabled), !p.postShaders.isEmpty && p.postShadersEnabled)]
        let floor = max(FlayerMetrics.settingsShaderLabelColumn,
                        rows.map { FlayerFit.widestUnbreakable(in: $0.0, font: FlayerFit.nsFont(.cardCaption, scale: textScale)) }.max() ?? 0)
        let share = InspectorFit.shaderLabelShare(labels: rows.map { $0.0 }, scale: textScale)
        VStack(alignment: .leading, spacing: FlayerSpace.xs) {
            // The gap between the widest label and the value and the pitch of the rows are those of the panel's other rows (D18).
            FlayerLabelValueGrid(labelFloor: ceil(floor) + 2, maxLabelShare: share, columnSpacing: FlayerSpace.md, rowSpacing: FlayerSpace.sm) {
                ForEach(Array(rows.enumerated()), id: \.offset) { _, row in
                    Text(row.0).flayerFont(.cardCaption).foregroundStyle(FlayerPalette.textSecondary)
                    Text(row.1).flayerFont(.cardCaption)
                        .foregroundStyle(row.2 ? FlayerPalette.textPrimary : FlayerPalette.textTertiary)
                        .lineLimit(3).truncationMode(.tail).help(row.1)
                }
            }
            ForEach(video.shaderFailures, id: \.id) { failure in
                Text(FL("已跳过 \(MPVShaderLibrary.displayName(failure.id))：\(failure.reason)"))
                    .flayerFont(.cardCaption).foregroundStyle(FlayerPalette.warning).lineLimit(3)
            }
        }
    }
}
