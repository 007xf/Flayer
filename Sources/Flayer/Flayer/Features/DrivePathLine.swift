import SwiftUI

/// The numbers of the path and of the listing under it.
extension RoomMetrics {
    /// The widest list of a drive's folders and files.
    static let fileListWidth: CGFloat = 760
    /// The `…` of a folded path, as something to press.
    static let pathFold: CGFloat = 24
    /// The sign between two levels.
    static let pathSign: CGFloat = 12
}

/// The way from the sources to the folder that is open. It has one line and always ends with that folder: what does not fit is folded into
/// `…`, a menu of the hidden levels, and only then are names shortened, in their middle (`DriveCrumbs.fit`).
struct DrivePathLine: View {
    let items: [DriveCrumbs.Item]
    let style: FlayerTextStyle
    let go: (_ level: Int) -> Void
    @Environment(\.flayerTextScale) private var textScale

    static let gap = FlayerSpace.xs

    /// The levels as they are drawn in `width`.
    static func fitted(_ items: [DriveCrumbs.Item], width: CGFloat, style: FlayerTextStyle, textScale: CGFloat) -> [DriveCrumbs.Fitted] {
        let font = FlayerFit.nsFont(style, scale: textScale)
        // One point more than measured: a width that is a hair too small would cut a name that fits.
        return DriveCrumbs.fit(items, width: width, separator: RoomMetrics.pathSign + 2 * gap, fold: RoomMetrics.pathFold) { FlayerFit.textWidth($0, font: font) + 1 }
    }

    var body: some View {
        // The line is as wide as it is let be, and as high as its letters.
        Text(verbatim: "…").flayerFont(style).lineLimit(1).hidden()
            .frame(maxWidth: .infinity, alignment: .leading)
            .overlay(alignment: .leading) { GeometryReader { proxy in line(width: proxy.size.width) } }
            .accessibilityElement(children: .contain)
    }

    private func line(width: CGFloat) -> some View {
        HStack(spacing: Self.gap) {
            ForEach(Array(Self.fitted(items, width: width, style: style, textScale: textScale).enumerated()), id: \.offset) { index, part in
                if index > 0 {
                    Image(systemName: "chevron.right").font(.flayerGlyph(FlayerMetrics.minimumTextSize, weight: .semibold))
                        .foregroundStyle(FlayerPalette.textTertiary).frame(width: RoomMetrics.pathSign).accessibilityHidden(true)
                }
                Group {
                    if part.hidden.isEmpty { level(part) } else { fold(part.hidden) }
                }
                .frame(width: part.width, alignment: .leading)
                .flayerLayoutProbe("drive.path.\(index)")
            }
        }
        .fixedSize()
    }

    @ViewBuilder private func level(_ part: DriveCrumbs.Fitted) -> some View {
        let title = part.item.title ?? "", colour = part.item.isCurrent ? FlayerPalette.textPrimary : FlayerPalette.textSecondary
        let text = Text(title).flayerFont(style).foregroundStyle(colour).lineLimit(1).truncationMode(.middle)
        if let level = part.item.level {
            Button { go(level) } label: { text.contentShape(Rectangle()) }
                .buttonStyle(FlayerPlainButtonStyle()).focusEffectDisabled()
                .help(part.isShortened ? title : "")
        } else {
            text.help(part.isShortened ? title : "")
        }
    }

    private func fold(_ hidden: [DriveCrumbs.Item]) -> some View {
        Menu {
            ForEach(Array(hidden.enumerated()), id: \.offset) { _, item in
                if let title = item.title, let level = item.level { Button(title) { go(level) } }
            }
        } label: {
            Text(verbatim: "…").flayerFont(style).foregroundStyle(FlayerPalette.textSecondary)
                .frame(width: RoomMetrics.pathFold).contentShape(Rectangle())
        }
        .menuStyle(.button).menuIndicator(.hidden)
        .buttonStyle(FlayerPressStyle(focusShape: .rounded(FlayerRadius.xs))).focusEffectDisabled()
        .fixedSize()
        .help(FL("上级文件夹"))
        .accessibilityLabel(FL("上级文件夹"))
    }
}
