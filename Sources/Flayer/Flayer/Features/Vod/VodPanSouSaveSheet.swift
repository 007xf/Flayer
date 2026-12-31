import SwiftUI

/// The confirmation before a save.
enum VodPanSouSaveSheet {
    /// Nil when the user cancels or closes the window.
    @MainActor static func ask(_ review: VodPanSouSaveReview, window: NSWindow?) async -> VodPanSouSaveDecision? {
        await FlayerDialog.run(window: window, width: FlayerMetrics.handoffSheetWidth) { finish in
            VodPanSouSaveSheetView(review: review, finish: finish)
        }
    }

    static func cardLabel(title: String) -> String { FL("要转存的资源：\(verbatim: title)") }
    static var changeLabel: String { FL("更改保存位置") }
}

/// Saving writes to the user's drive, and the window opens after a wait, perhaps while the user is typing: 转存 is therefore not
/// the default button, and the focus starts on 取消.
struct VodPanSouSaveSheetView: View {
    let review: VodPanSouSaveReview
    let finish: (VodPanSouSaveDecision?) -> Void
    @FocusState private var cancelFocused: Bool
    @Environment(\.flayerTextScale) private var textScale

    var body: some View {
        RoomDialogColumn(title: FL("转存到夸克网盘")) {
            VStack(alignment: .leading, spacing: FlayerSpace.lg) {
                share
                VStack(alignment: .leading, spacing: FlayerSpace.md) {
                    row(FL("文件数")) { value(review.fileCount) }
                    row(FL("总大小")) { value(review.totalSize) }
                    row(FL("保存位置")) { location }
                    row(FL("剩余空间")) { value(review.freeSpace) }
                }
                if !review.warnings.isEmpty {
                    VStack(alignment: .leading, spacing: FlayerSpace.sm) { ForEach(review.warnings, id: \.self) { warning($0) } }
                }
                ForEach(review.notes, id: \.self) { note in
                    Text(verbatim: note).flayerFont(.roomNote).foregroundStyle(FlayerPalette.textSecondary).fixedSize(horizontal: false, vertical: true)
                }
            }
        } buttons: {
            FlayerPillButton(title: FL("取消"), style: .secondary, size: .hero, isCancel: true) { finish(nil) }.focused($cancelFocused)
            FlayerPillButton(title: FL("转存"), style: .prominent, size: .hero) { finish(.save) }
        }
        .defaultFocus($cancelFocused, true)
    }

    private var share: some View {
        HStack(alignment: .center, spacing: FlayerSpace.md) {
            Image(systemName: "link")
                .flayerFont(size: FlayerMetrics.handoffKindGlyphPointSize, weight: .regular)
                .foregroundStyle(FlayerPalette.textSecondary)
                .frame(width: FlayerMetrics.handoffKindGlyph, height: FlayerMetrics.handoffKindGlyph)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: FlayerSpace.xxs) {
                Text(verbatim: review.title).flayerFont(.roomButton).foregroundStyle(FlayerPalette.textPrimary)
                    .lineLimit(2).truncationMode(.middle).flayerFullText(review.title)
                Text(verbatim: review.subtitle).flayerFont(.roomCaption).foregroundStyle(FlayerPalette.textSecondary)
                    .lineLimit(1).truncationMode(.middle).flayerFullText(review.subtitle)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(VodPanSouSaveSheet.cardLabel(title: review.title))
        .accessibilityValue(review.subtitle)
    }

    /// As wide as the widest name of a fact in the language in use, so that the facts stand in one column; a very long name wraps.
    private var nameWidth: CGFloat {
        let font = FlayerFit.nsFont(.roomBody, scale: textScale)
        let widest = [FL("文件数"), FL("总大小"), FL("保存位置"), FL("剩余空间")].map { FlayerFit.textWidth($0, font: font) }.max() ?? 0
        return min(widest.rounded(.up) + 1, RoomMetrics.dialogWidth * FlayerDialogWidth.labelShare)
    }

    private func row(_ name: String, @ViewBuilder _ fact: () -> some View) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: FlayerSpace.lg) {
            Text(name).flayerFont(.roomBody).foregroundStyle(FlayerPalette.textSecondary).fixedSize(horizontal: false, vertical: true)
                .frame(width: nameWidth, alignment: .leading)
            fact().frame(maxWidth: .infinity, alignment: .leading)
        }
        .accessibilityElement(children: .contain)
    }

    private func value(_ text: String) -> some View {
        Text(verbatim: text).flayerFont(.roomButton).monospacedDigit().foregroundStyle(FlayerPalette.textPrimary)
            .lineLimit(1).truncationMode(.middle).flayerFullText(text)
    }

    /// The button drops under the path when a long path or large text leaves no room beside it.
    private var location: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: FlayerSpace.md) { value(review.location); change }.fixedSize(horizontal: true, vertical: false)
            VStack(alignment: .leading, spacing: FlayerSpace.sm) { value(review.location); change }
        }
    }

    private var change: some View {
        FlayerPillButton(title: FL("更改…"), style: .secondary, size: .compact) { finish(.changeFolder) }
            .accessibilityLabel(VodPanSouSaveSheet.changeLabel)
    }

    private func warning(_ text: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: FlayerSpace.sm) {
            Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(FlayerPalette.warning).accessibilityHidden(true)
            Text(verbatim: text).flayerFont(.roomBody).foregroundStyle(FlayerPalette.textPrimary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .accessibilityElement(children: .combine)
    }
}
