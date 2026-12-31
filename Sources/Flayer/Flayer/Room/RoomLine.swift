import SwiftUI

/// One source, one track, one choice as a line of text: what it is, then a few facts in columns. It lies on a `RoomBeamList`
/// (`.roomBeamRow(id)`), which draws where "here" is. A narrow column keeps the title and as many facts as fit, never smaller type.
struct RoomLine: View {
    let title: String
    var columns: [String] = []
    /// Stands before the title. nil: a small play mark, on the current line only.
    var symbol: String? = nil
    /// A dot of this colour (hex) stands there instead: the platform of a live room.
    var brandHex: UInt32? = nil
    var isCurrent = false
    let action: () -> Void

    @Environment(\.flayerTextScale) private var textScale

    /// The line read as one sentence.
    var spokenLabel: String { ([title] + columns).filter { !$0.isEmpty }.joined(separator: ", ") }

    var body: some View {
        Button(action: action) {
            HStack(spacing: 0) {
                Group {
                    if let brandHex {
                        FlayerBrandDot(hex: brandHex, size: RoomMetrics.lineDot)
                    } else {
                        Image(systemName: symbol ?? "play.fill")
                            .flayerFont(size: symbol == nil ? RoomMetrics.linePlayGlyph : FlayerMetrics.rowSymbolSize, weight: .medium)
                            .opacity(symbol != nil || isCurrent ? 1 : 0)
                    }
                }
                .frame(width: RoomMetrics.lineGlyphWidth, alignment: .leading)
                .accessibilityHidden(true)
                if columns.isEmpty {
                    titleText.frame(maxWidth: .infinity, alignment: .leading)
                } else {
                    ViewThatFits(in: .horizontal) {
                        ForEach(Array((1...columns.count).reversed()), id: \.self) { facts(Array(columns.prefix($0))) }
                        titleText.frame(maxWidth: .infinity, alignment: .leading)
                    }
                }
            }
            .foregroundStyle(FlayerPalette.textPrimary)
            .padding(.leading, RoomMetrics.beamLead)
            .padding(.trailing, FlayerSpace.md)
            .frame(maxWidth: RoomMetrics.lineWidth, minHeight: RoomMetrics.lineHeight, alignment: .leading)
            .contentShape(Rectangle())
        }
        .buttonStyle(FlayerPlainButtonStyle(focusShape: .rounded(RoomMetrics.beamRadius))).focusEffectDisabled()
        .help(spokenLabel)
        .accessibilityLabel(spokenLabel)
    }

    private var titleText: some View {
        Text(title).flayerFont(.roomLine).lineLimit(1).truncationMode(.middle)
    }

    private func facts(_ values: [String]) -> some View {
        let scale = max(textScale, 1)
        return HStack(spacing: 0) {
            titleText.frame(width: RoomMetrics.lineTitleWidth * scale, alignment: .leading)
            ForEach(Array(values.enumerated()), id: \.offset) { _, value in
                Text(value).flayerFont(.roomCaption).monospacedDigit().foregroundStyle(FlayerPalette.textSecondary)
                    .lineLimit(1).truncationMode(.tail)
                    .padding(.trailing, FlayerSpace.sm)
                    .frame(width: RoomMetrics.lineColumnWidth * scale, alignment: .leading)
            }
        }
    }
}
