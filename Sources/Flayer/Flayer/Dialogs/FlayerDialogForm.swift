import AppKit
import CoreText
import SwiftUI

// The form of a dialog or a sheet, laid out for text of any length so every label shares one unbroken column.
//
// A dialog form is a column of rows. Most rows are a label with a control beside it; the labels of all rows share one column. That
// column is as wide as the widest label in the language in use (never narrower than the column the Simplified Chinese design has),
// capped at a share of the form's width; past the cap a label wraps at word boundaries, and a word is never cut. The column is
// decided inside one layout pass, so the dialog is sized once, correctly, when it opens.

// MARK: - What a subview is

/// The part a subview plays in a form: a whole row, the label of a row, or the control beside a label.
enum FlayerFormSlot: Equatable {
    case full
    /// `minWidth`: the widest unbreakable piece of the label (a word, or one CJK character), below which the column never goes.
    case label(minWidth: CGFloat)
    case control
}

private struct FlayerFormSlotKey: LayoutValueKey {
    static let defaultValue: FlayerFormSlot = .full
}

/// Whether the label of a row sits at the top of the row (beside the first line of a control that wraps) instead of centred on it.
private struct FlayerFormLabelTopKey: LayoutValueKey {
    static let defaultValue = false
}

extension View {
    /// Opt-in: put this label at the top of its row. Rows with a control of one line look the same either way.
    func flayerFormLabelTop(_ top: Bool) -> some View {
        layoutValue(key: FlayerFormLabelTopKey.self, value: top)
    }

    /// Marks this subview as the label or the control of a row of a `FlayerFormLayout`.
    func flayerFormSlot(_ slot: FlayerFormSlot) -> some View {
        layoutValue(key: FlayerFormSlotKey.self, value: slot)
    }
}

// MARK: - The layout

/// A column of rows. A `.label` subview followed by a `.control` subview forms one row (label column, then control, centred on one
/// line); every other subview is a row of its own over the full width.
struct FlayerFormLayout: Layout {
    /// Gap between rows.
    var spacing: CGFloat = FlayerSpace.sm
    /// Gap between the label column and the control.
    var columnSpacing: CGFloat = FlayerSpace.md
    /// Space above and below a label and control row (the form row's own padding).
    var rowPadding: CGFloat = FlayerSpace.xs
    /// The label column is never narrower than this: the width of the Chinese design.
    var minimumColumn: CGFloat = FlayerMetrics.formLabelColumn
    /// The label column takes at most this share of the width (unless a single word is wider).
    var maxLabelShare: CGFloat = 0.4

    enum Row: Equatable {
        case full(Int)
        case pair(label: Int, control: Int)
    }

    /// The rows of a list of slots: a label directly followed by a control is a pair; everything else stands alone.
    static func rows(of slots: [FlayerFormSlot]) -> [Row] {
        var rows: [Row] = []
        var index = 0
        while index < slots.count {
            if case .label = slots[index], index + 1 < slots.count, slots[index + 1] == .control {
                rows.append(.pair(label: index, control: index + 1)); index += 2
            } else {
                rows.append(.full(index)); index += 1
            }
        }
        return rows
    }

    /// The width of the label column: the widest label up to `share` of `total`, never less than `minimum` (today's column) and never
    /// less than `floor` (the widest word of any label).
    static func labelColumn(widest: CGFloat, floor: CGFloat, total: CGFloat, minimum: CGFloat, share: CGFloat) -> CGFloat {
        max(minimum, min(widest, total * share), floor)
    }

    private struct Measured {
        var rows: [Row]
        var column: CGFloat
        var total: CGFloat
    }

    private func slots(_ subviews: Subviews) -> [FlayerFormSlot] { subviews.map { $0[FlayerFormSlotKey.self] } }

    private func measure(_ subviews: Subviews, width: CGFloat?) -> Measured {
        let slots = slots(subviews)
        let rows = Self.rows(of: slots)
        var widest: CGFloat = 0, floor: CGFloat = 0, controlWidest: CGFloat = 0, fullWidest: CGFloat = 0
        for row in rows {
            switch row {
            case .pair(let label, let control):
                widest = max(widest, subviews[label].sizeThatFits(.unspecified).width)
                if case .label(let minWidth) = slots[label] { floor = max(floor, minWidth) }
                controlWidest = max(controlWidest, subviews[control].sizeThatFits(.unspecified).width)
            case .full(let index):
                fullWidest = max(fullWidest, subviews[index].sizeThatFits(.unspecified).width)
            }
        }
        let natural = max(fullWidest, max(minimumColumn, widest) + columnSpacing + controlWidest)
        let total = width ?? natural
        let column = Self.labelColumn(widest: widest, floor: floor, total: total, minimum: minimumColumn, share: maxLabelShare)
        return Measured(rows: rows, column: column, total: total)
    }

    private func controlWidth(_ measured: Measured) -> CGFloat { max(measured.total - measured.column - columnSpacing, 0) }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let measured = measure(subviews, width: proposal.width)
        var height: CGFloat = 0
        for (offset, row) in measured.rows.enumerated() {
            if offset > 0 { height += spacing }
            switch row {
            case .full(let index):
                height += subviews[index].sizeThatFits(ProposedViewSize(width: measured.total, height: nil)).height
            case .pair(let label, let control):
                let labelHeight = subviews[label].sizeThatFits(ProposedViewSize(width: measured.column, height: nil)).height
                let controlHeight = subviews[control].sizeThatFits(ProposedViewSize(width: controlWidth(measured), height: nil)).height
                height += max(labelHeight, controlHeight) + rowPadding * 2
            }
        }
        return CGSize(width: measured.total, height: height)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        let measured = measure(subviews, width: bounds.width)
        var y = bounds.minY
        for (offset, row) in measured.rows.enumerated() {
            if offset > 0 { y += spacing }
            switch row {
            case .full(let index):
                let size = subviews[index].sizeThatFits(ProposedViewSize(width: measured.total, height: nil))
                subviews[index].place(at: CGPoint(x: bounds.minX, y: y), anchor: .topLeading,
                                      proposal: ProposedViewSize(width: measured.total, height: size.height))
                y += size.height
            case .pair(let label, let control):
                let controlProposal = ProposedViewSize(width: controlWidth(measured), height: nil)
                let labelSize = subviews[label].sizeThatFits(ProposedViewSize(width: measured.column, height: nil))
                let controlSize = subviews[control].sizeThatFits(controlProposal)
                let content = max(labelSize.height, controlSize.height)
                let centre = y + rowPadding + content / 2
                if subviews[label][FlayerFormLabelTopKey.self] {
                    subviews[label].place(at: CGPoint(x: bounds.minX, y: y + rowPadding), anchor: .topLeading,
                                          proposal: ProposedViewSize(width: measured.column, height: labelSize.height))
                } else {
                    subviews[label].place(at: CGPoint(x: bounds.minX, y: centre), anchor: .leading,
                                          proposal: ProposedViewSize(width: measured.column, height: labelSize.height))
                }
                subviews[control].place(at: CGPoint(x: bounds.minX + measured.column + columnSpacing, y: centre), anchor: .leading,
                                        proposal: ProposedViewSize(width: controlProposal.width, height: controlSize.height))
                y += content + rowPadding * 2
            }
        }
    }
}

/// `FlayerFormLayout` as a container view: `FlayerForm { FlayerDialogRow(label: ...) { ... }; ... }`.
struct FlayerForm<Content: View>: View {
    var spacing: CGFloat = FlayerSpace.sm
    var rowPadding: CGFloat = FlayerSpace.xs
    var minimumColumn: CGFloat = FlayerMetrics.formLabelColumn
    @ViewBuilder let content: Content

    var body: some View {
        FlayerFormLayout(spacing: spacing, rowPadding: rowPadding, minimumColumn: minimumColumn) { content }
    }
}

// MARK: - Rows

/// A label and the control(s) beside it in a `FlayerForm`. `style` is the label's type; `minimumColumn` only matters for the
/// layout, which reads it from the container.
struct FlayerFormLabelRow<Content: View>: View {
    let label: String
    var style: FlayerTextStyle = .callout
    /// The gap between the controls of the row.
    var controlSpacing: CGFloat = FlayerSpace.sm
    /// Put the label at the top of the row, beside the first line of a control that can wrap onto a second one.
    var labelAtTop = false
    @ViewBuilder let content: Content
    @Environment(\.flayerTextScale) private var textScale
    @Environment(\.flayerDialogWidthRequest) private var request

    var body: some View {
        let floor = FlayerFit.widestUnbreakable(in: label, font: FlayerFit.nsFont(style, scale: textScale))
        let _ = request?.noteLabel(ceil(FlayerFit.textWidth(label, font: FlayerFit.nsFont(style, scale: textScale))))
        Text(label).flayerFont(style).foregroundStyle(FlayerPalette.textSecondary)
            .fixedSize(horizontal: false, vertical: true)
            .flayerFormSlot(.label(minWidth: floor))
            .flayerFormLabelTop(labelAtTop)
        HStack(spacing: controlSpacing) { content }
            .flayerFormSlot(.control)
    }
}

// MARK: - Orphans

/// The line breaks of a text in a column, measured the way the system typesetter breaks them. Pure, so the choice below is testable.
enum FlayerLineBreaks {
    struct Result: Equatable {
        var lines: Int
        /// Visible characters on the last line.
        var lastLineCharacters: Int
    }

    static func measure(_ text: String, font: NSFont, width: CGFloat) -> Result {
        let visibleCount = { (s: String) in s.filter(FlayerFit.isVisibleCharacter).count }
        guard !text.isEmpty, width > 0 else { return Result(lines: text.isEmpty ? 0 : 1, lastLineCharacters: visibleCount(text)) }
        let attributed = NSAttributedString(string: text, attributes: [.font: font])
        let typesetter = CTTypesetterCreateWithAttributedString(attributed)
        let length = attributed.length
        var start = 0, lines = 0, lastRange = 0..<0
        while start < length {
            let count = max(CTTypesetterSuggestLineBreak(typesetter, start, Double(width)), 1)
            lastRange = start..<min(start + count, length)
            start += count
            lines += 1
        }
        let last = (attributed.string as NSString).substring(with: NSRange(location: lastRange.lowerBound, length: lastRange.count))
        return Result(lines: lines, lastLineCharacters: visibleCount(last))
    }

    /// A last line this short (a single CJK character with its full stop, one short word) is an orphan.
    static let orphanLimit = 3

    /// The scale to draw a text at to avoid leaving a short orphan final line: 1, or `orphanScale` when the text at 1 ends with
    /// an orphan line and the smaller scale takes fewer lines.
    static func scale(for text: String, style: FlayerTextStyle, textScale: CGFloat, width: CGFloat) -> CGFloat {
        let font = FlayerFit.nsFont(style, scale: textScale)
        let displayed = FlayerFit.displayText(text, font: font, width: width)
        let normal = measure(displayed, font: font, width: width)
        guard normal.lines > 1, normal.lastLineCharacters <= orphanLimit else { return 1 }
        let smallerFont = FlayerFit.nsFont(style, scale: textScale * orphanScale)
        let smallerDisplayed = FlayerFit.displayText(text, font: smallerFont, width: width)
        let smaller = measure(smallerDisplayed, font: smallerFont, width: width)
        return smaller.lines < normal.lines ? orphanScale : 1
    }

    static let orphanScale: CGFloat = 0.9
}

private struct FlayerDialogTextWidthKey: EnvironmentKey {
    static let defaultValue: CGFloat? = nil
}

extension EnvironmentValues {
    /// The width the text of a dialog's header may use, set by the dialog host (its width less the padding, the icon square and the gap).
    var flayerDialogTextWidth: CGFloat? {
        get { self[FlayerDialogTextWidthKey.self] }
        set { self[FlayerDialogTextWidthKey.self] = newValue }
    }
}

/// A description under a dialog title: wraps at word boundaries and, when the last line would be an orphan, is set at 0.9 if that
/// avoids it.
struct FlayerDialogMessage: View {
    let text: String
    @Environment(\.flayerTextScale) private var textScale
    @Environment(\.flayerDialogTextWidth) private var width

    var body: some View {
        // The Simplified Chinese interface is the design baseline and keeps its original line breaks; every other
        // language uses the orphan-line scale rule.
        let scale = FlayerL10n.current == .zhHans ? 1 : (width.map { FlayerLineBreaks.scale(for: text, style: .surfaceBody, textScale: textScale, width: $0) } ?? 1)
        FlayerShortText(text: text, style: .surfaceBody, relativeScale: scale)
            .foregroundStyle(FlayerPalette.textSecondary)
            .fixedSize(horizontal: false, vertical: true)
    }
}
