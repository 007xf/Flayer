import SwiftUI

/// Sizes of the dialogs (sheet windows), the in-window sheets and browsers, the command palette, quick search and the error and
/// progress cards (stage C4, lane B). Named once so that these files carry layout through tokens and not loose numbers.
extension FlayerMetrics {
    // MARK: Dialogs (sheet windows)

    /// The one width of a dialog sheet, and the wider one for dialogs whose rows carry several fields (a timeline segment, an
    /// A-B range, two timing points, a shader with its controls).
    static let dialogWidth: CGFloat = 480
    static let dialogWideWidth: CGFloat = 560
    /// The glyph in a dialog's icon square (the square itself is the action card's).
    static let dialogIconGlyph: CGFloat = 17
    /// A dialog's scrolling list: the merge timeline always shows this much, the other lists grow to this height.
    static let dialogListHeight: CGFloat = 280
    static let dialogListMaxHeight: CGFloat = 260
    static let dialogIndexWidth: CGFloat = 18
    static let shaderEmptyHeight: CGFloat = 56
    /// A popup in a dialog or sheet row: height, and the glyph of its chevrons.
    static let popupHeight: CGFloat = 30
    /// Lines a destination's folder path or file name may take before it is cut in the middle (D14).
    static let destinationNameLines = 2
    /// The chevron at the trailing end of a capsule that opens a menu.
    static let menuCapsuleChevron: CGFloat = 10
    static let popupChevron: CGFloat = 11

    // MARK: Palette, quick search and sheets

    /// The search text of the palette and of quick search is the ramp's `title` size, regular weight.
    static let overlaySearchText: CGFloat = 15
    static let overlaySearchGlyph: CGFloat = 15
    /// The trailing detail of a result row (a path, an alias) gives way to the title beyond this width.
    static let resultDetailMaxWidth: CGFloat = 280
    /// The palette's row has the room (it is 640 wide and its titles are short): its path and alias may take this much before they wrap,
    /// so that the longer words of other languages do not make some rows two lines high and others one.
    static let paletteDetailMaxWidth: CGFloat = 380
    static let previewPlateHeight: CGFloat = 120
    static let paletteEmptyHeight: CGFloat = 180
    /// The small "apply" label at the trailing end of a preset row.
    static let rowTagPaddingHorizontal: CGFloat = 10
    static let rowTagPaddingVertical: CGFloat = 3

    // MARK: Cards over video and the error notice

    /// Padding of a card over video (error, ended) and of the error notice on the home surface.
    static let cardPadding: CGFloat = 20
    static let noticePadding: CGFloat = 16
    /// The detail line of an error: the mono style at 12.
    static let errorDetailSize: CGFloat = 12
    static let errorGlyph: CGFloat = 16
    static let progressCardGap: CGFloat = 12
    static let spinnerSize: CGFloat = 18
    static let spinnerLine: CGFloat = 2.5
    static let spinnerArc: CGFloat = 0.3
    static let spinnerTrackOpacity: Double = 0.28
}

// MARK: - Popup

/// The label of a popup in a dialog or sheet row: the value and two chevrons, on the field fill, 30 high, radius 8. It stands in for
/// the system popup button, whose grey bezel does not belong to the family.
struct FlayerPopupLabel: View {
    let text: String
    var isEnabled = true

    var body: some View {
        HStack(spacing: FlayerSpace.sm) {
            Text(text).flayerFont(.rowLabel).foregroundStyle(isEnabled ? FlayerPalette.textPrimary : FlayerPalette.textTertiary)
                .lineLimit(1).truncationMode(.middle)
            Image(systemName: "chevron.up.chevron.down")
                .font(.flayerGlyph(FlayerMetrics.popupChevron, weight: .semibold))
                .foregroundStyle(FlayerPalette.textTertiary)
                .accessibilityHidden(true)
        }
        .padding(.horizontal, FlayerSpace.md)
        .frame(minHeight: FlayerMetrics.popupHeight)
        .background(RoundedRectangle(cornerRadius: FlayerRadius.control, style: .continuous).fill(FlayerPalette.field))
        .contentShape(Rectangle())
    }
}

/// What VoiceOver hears for a choice: the row's label and, as the value, the current choice. The visible text of the popup is the
/// choice, so a label alone would hide it.
struct FlayerChoiceAccessibility: Equatable {
    let label: String
    let value: String

    init(label: String, current: String) { self.label = label; self.value = current }
}

/// A choice among a few values as a menu with the Flayer popup label. With a single value it is not a control at all: the value is
/// plain text, not a plate, so a row whose choice is fixed does not look like a locked field.
struct FlayerChoiceMenu<Value: Hashable>: View {
    let label: String
    @Binding var selection: Value
    let items: [(Value, String)]

    private var current: String { items.first { $0.0 == selection }?.1 ?? "\(selection)" }
    var accessibility: FlayerChoiceAccessibility { FlayerChoiceAccessibility(label: label, current: current) }

    var body: some View {
        let spoken = accessibility
        if items.count < 2 {
            FlayerReadOnlyValue(text: current, tone: .secondary, lineLimit: 2, truncation: .tail)
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(spoken.label)
                .accessibilityValue(spoken.value)
        } else {
            Menu {
                ForEach(Array(items.enumerated()), id: \.offset) { _, item in
                    Button(item.1) { selection = item.0 }
                }
            } label: {
                FlayerPopupLabel(text: current)
            }
            // The button style, not the borderless one: that one flattens a custom label to an image and a title and drops the plate.
            .menuStyle(.button).menuIndicator(.hidden)
            .buttonStyle(FlayerPressStyle(focusShape: .rounded(FlayerRadius.control))).focusEffectDisabled()
            .fixedSize()
            .help(spoken.value)
            .accessibilityLabel(spoken.label)
            .accessibilityValue(spoken.value)
        }
    }
}

/// A value that the person cannot edit here (a fixed format, the name a file will be saved under; the row's button changes it):
/// plain text with no plate, so it is not mistaken for a field. The name is primary, a fixed choice is secondary.
struct FlayerReadOnlyValue: View {
    enum Tone { case primary, secondary }
    let text: String
    var tone: Tone = .primary
    var fillsWidth = false
    var lineLimit = 1
    var truncation: Text.TruncationMode = .middle

    var body: some View {
        Text(text).flayerFont(.surfaceBody)
            .foregroundStyle(tone == .primary ? FlayerPalette.textPrimary : FlayerPalette.textSecondary)
            .lineLimit(lineLimit).truncationMode(truncation)
            .fixedSize(horizontal: false, vertical: lineLimit > 1)
            .frame(maxWidth: fillsWidth ? .infinity : nil, minHeight: FlayerMetrics.popupHeight, alignment: .leading)
            .help(text)
    }
}

// MARK: - Status plate

/// A status line inside a sheet (a language model is installed, a language pair is not supported): a glyph in its tone and the
/// text, on the notice plate (radius 12, 5 % fill).
struct FlayerStatusNotice: View {
    let symbol: String
    let tint: Color
    let text: String
    /// Opt-in balanced break for dialog warning banners (T-C13b / T7); defaults to plain `Text` so other callers stay unchanged.
    var balanced = false

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: FlayerSpace.sm) {
            Image(systemName: symbol).font(.flayerGlyph(FlayerMetrics.errorGlyph - 2, weight: .semibold)).foregroundStyle(tint)
                .accessibilityHidden(true)
            Group {
                if balanced {
                    FlayerBalancedTitle(text: text, style: .cardCaption, leading: true)
                } else {
                    Text(text).flayerFont(.cardCaption)
                }
            }
            .foregroundStyle(FlayerPalette.textSecondary)
            .frame(maxWidth: .infinity, alignment: .leading)
            .fixedSize(horizontal: false, vertical: true)
        }
        .padding(.vertical, FlayerMetrics.noticePaddingVertical)
        .padding(.horizontal, FlayerMetrics.noticePaddingHorizontal)
        .background(RoundedRectangle(cornerRadius: FlayerRadius.notice, style: .continuous).fill(FlayerPalette.quietFill))
        .accessibilityElement(children: .combine)
    }
}

// MARK: - Row tag

/// The small label at the trailing end of a row that is itself the button (the "apply" of a saved preset): drawn like a chip but
/// not a control of its own.
struct FlayerRowTag: View {
    let text: String

    var body: some View {
        Text(text).flayerFont(.cardCaption, emphasized: true).foregroundStyle(FlayerPalette.textSecondary)
            .padding(.horizontal, FlayerMetrics.rowTagPaddingHorizontal)
            .padding(.vertical, FlayerMetrics.rowTagPaddingVertical)
            .background(Capsule().fill(FlayerPalette.selectedFill))
    }
}

// MARK: - Empty block of a sheet

/// The composed empty state inside a sheet: the sheet is as tall as this block (220), not a tall panel with a small line in it.
struct FlayerSheetEmpty: View {
    let symbol: String
    let title: String
    var message: String? = nil

    var body: some View {
        FlayerEmptyState(symbol: symbol, title: title, message: message, minHeight: FlayerMetrics.emptyStateMinHeight)
            .frame(height: FlayerMetrics.emptyStateMinHeight)
    }
}

// MARK: - Menu capsule

/// The label of a capsule that opens a menu: the secondary capsule look (height, padding and type of the capsule button) and a
/// small trailing chevron, so it does not read as a plain button.
struct FlayerMenuCapsuleLabel: View {
    let title: String
    var symbol: String? = nil

    var body: some View {
        HStack(spacing: FlayerMetrics.capsuleGap) {
            if let symbol { Image(systemName: symbol).font(.flayerGlyph(FlayerMetrics.capsuleGlyph, weight: .semibold)).accessibilityHidden(true) }
            Text(title).flayerFont(.cardTitle).lineLimit(1)
            Image(systemName: "chevron.down").font(.flayerGlyph(FlayerMetrics.menuCapsuleChevron, weight: .semibold))
                .foregroundStyle(FlayerPalette.textSecondary).accessibilityHidden(true)
        }
        .foregroundStyle(FlayerPalette.textPrimary)
        .padding(.horizontal, FlayerMetrics.capsulePadding)
        .frame(minHeight: FlayerMetrics.capsuleHeight)
        .background(Capsule().fill(FlayerPalette.selectedFill))
        .contentShape(Capsule())
    }
}

// MARK: - Full text of a cut line

/// A row that cuts a path or an alias in the middle carries the whole text where it can be reached: as the tooltip, and as the
/// accessibility value (the row's visible label is the title).
enum FlayerFullText {
    /// The text to carry, or nil when there is none (empty or only spaces).
    static func help(_ text: String?) -> String? {
        guard let trimmed = text?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else { return nil }
        return trimmed
    }
}

extension View {
    /// Tooltip and accessibility value with the full text of a line the row shows cut.
    @ViewBuilder func flayerFullText(_ text: String?) -> some View {
        if let full = FlayerFullText.help(text) {
            self.help(full).accessibilityValue(full)
        } else {
            self
        }
    }
}
