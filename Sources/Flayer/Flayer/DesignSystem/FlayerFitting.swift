import AppKit
import SwiftUI

// Pieces that let one layout hold text of any length. The interface was drawn in Simplified Chinese and runs in ten languages;
// these shared helpers adapt columns, single-line labels, segmented controls, sidebars, choice rows, paths, and titles to the
// language in use while taking the design tokens as they are and adding no visual style of its own.
//
//   FlayerLabelValueGrid / FlayerFit.labelColumnWidth           a label column as wide as its widest label, never a broken word
//   FlayerFitLabel                                              scale to 0.85, wrap onto up to maxLines lines, then truncate at tail
//   View.flayerSingleLine                                       scale to 0.85, then truncate the tail with the full text as tooltip
//   FlayerFlowLayout, FlayerAdaptiveRow, FlayerAdaptivePair     another arrangement chosen by the layout itself
//   FlayerFittingSegmented, FlayerFittingPicker                 a segmented control that becomes a pop-up menu
//   FlayerFit.sidebarWidth, FlayerSidebarEntryText              a sidebar as wide as its widest entry, an entry may take a second line
//   FlayerChoiceRow, FlayerFit.choiceStep                       label + choice: segmented on the row, pop-up on the row, stacked
//   FlayerSegmentPopup, FlayerFittingMenuForm                   the pop-up form has the frame and fill of the segmented form
//   FlayerArrangementGroup, FlayerArrangedRow, FlayerFit.groupArrangement   rows of one run decide together (carried via an object in
//       the environment, so it works across the rows of a Form or List; a row never measures its own inline width)
//   FlayerTitleHintRow, FlayerFit.hintColumnWidth               a hint gives way to its title
//   FlayerPathLabel, FlayerFit.middleTruncated                  a path on one or two lines, cut in the middle, full path as tooltip
//   FlayerBalancedTitle, FlayerFit.balancedTitleWidth           a title never ends with one word alone on its last line

// MARK: - Measuring (pure)

/// Measurement with the real font. Everything here is a pure function of its arguments, so a layout decision can be tested.
enum FlayerFit {
    /// The smallest scale a label may shrink to before it truncates or wraps (G2b).
    static let minimumScale: CGFloat = 0.85

    // MARK: Fonts

    /// The AppKit font of a type style at a text scale: the same family, size, weight and design that `.flayerFont(_:)` draws.
    static func nsFont(_ style: FlayerTextStyle, scale: CGFloat = 1, emphasized: Bool = false) -> NSFont {
        nsFont(spec: style.spec(emphasized: emphasized), scale: scale)
    }

    static func nsFont(spec: FlayerFontSpec, scale: CGFloat = 1) -> NSFont {
        let size = FlayerTextStyle.scaledSize(spec.size, scale: scale)
        let base = NSFont.systemFont(ofSize: size, weight: nsWeight(spec.weight))
        let design: NSFontDescriptor.SystemDesign?
        switch spec.design {
        case .some(.rounded): design = .rounded
        case .some(.monospaced): design = .monospaced
        case .some(.serif): design = .serif
        default: design = nil
        }
        if let design, let descriptor = base.fontDescriptor.withDesign(design), let font = NSFont(descriptor: descriptor, size: size) { return font }
        return base
    }

    private static func nsWeight(_ weight: Font.Weight?) -> NSFont.Weight {
        switch weight {
        case .some(.ultraLight): return .ultraLight
        case .some(.thin): return .thin
        case .some(.light): return .light
        case .some(.medium): return .medium
        case .some(.semibold): return .semibold
        case .some(.bold): return .bold
        case .some(.heavy): return .heavy
        case .some(.black): return .black
        default: return .regular
        }
    }

    // MARK: Text

    /// Width of the text on one line, rounded up to a whole point. Characters the font lacks (CJK in a Latin face) are measured
    /// with the system's fallback, which is what SwiftUI draws.
    static func textWidth(_ text: String, font: NSFont) -> CGFloat {
        guard !text.isEmpty else { return 0 }
        return ceil((text as NSString).size(withAttributes: [.font: font]).width)
    }

    /// The height of one line of the font, which is that of a text field in it, whatever is typed.
    static func lineHeight(_ font: NSFont) -> CGFloat { NSLayoutManager().defaultLineHeight(for: font) }

    /// Number of lines the text takes in a column of `width` points (word wrap, as `Text` does).
    static func lineCount(_ text: String, font: NSFont, width: CGFloat) -> Int {
        guard !text.isEmpty, width > 0 else { return text.isEmpty ? 0 : 1 }
        let bounds = (text as NSString).boundingRect(with: NSSize(width: width, height: .greatestFiniteMagnitude),
                                                     options: [.usesLineFragmentOrigin, .usesFontLeading], attributes: [.font: font])
        let lineHeight = ceil(font.ascender - font.descender + font.leading)
        return max(1, Int((bounds.height / max(lineHeight, 1)).rounded()))
    }

    /// The widest piece of the text that must not be broken (G1): the longest space-separated word; in CJK text, a single
    /// character, because CJK may wrap anywhere. With `breakingAfterHyphens`, a hyphen (U+002D or U+2010) that has a letter
    /// immediately before and after it is a break point: the piece before it keeps the hyphen, and nothing else changes. Used by
    /// the inspector chips only; every other caller keeps a hyphenated word as one unit.
    static func widestUnbreakable(in text: String, font: NSFont, breakingAfterHyphens: Bool = false) -> CGFloat {
        var widest: CGFloat = 0
        for word in text.split(whereSeparator: { $0.isWhitespace }) {
            var run = ""
            func flush() { if !run.isEmpty { widest = max(widest, textWidth(run, font: font)); run = "" } }
            let characters = Array(word)
            for (index, character) in characters.enumerated() {
                if isCJK(character) { flush(); widest = max(widest, textWidth(String(character), font: font)) } else { run.append(character) }
                if breakingAfterHyphens, isBreakingHyphen(characters, at: index) { flush() }
            }
            flush()
        }
        return widest
    }

    /// Whether `characters[index]` is a U+002D or U+2010 hyphen between two letters (a break opportunity that is already in the word).
    static func isBreakingHyphen(_ characters: [Character], at index: Int) -> Bool {
        guard index > 0, index + 1 < characters.count, characters[index] == "-" || characters[index] == "\u{2010}" else { return false }
        return characters[index - 1].isLetter && characters[index + 1].isLetter
    }

    /// Whether `character` is CJK for line-break measuring. The widened ranges (Hangul jamo, radicals, 々 〇 〻, supplementary-plane
    /// Han) apply outside Simplified Chinese only; Simplified Chinese keeps its original baseline range.
    static func isCJK(_ character: Character, language: FlayerL10n.Language = FlayerL10n.current) -> Bool {
        let widened = language != .zhHans
        return character.unicodeScalars.contains { scalar in
            switch scalar.value {
            case 0x3040...0x30FF, 0x3400...0x4DBF, 0x4E00...0x9FFF, 0xAC00...0xD7AF, 0xF900...0xFAFF, 0xFF00...0xFFEF:
                return true
            case 0x1100...0x11FF, 0x2E80...0x2FDF, 0x3005...0x3007, 0x303B,
                 0x20000...0x2EE5F, 0x2F800...0x2FA1F, 0x30000...0x323AF:
                return widened
            default:
                return false
            }
        }
    }

    // MARK: Label column (G1)

    /// Width of a label column: as wide as the widest label up to `cap`, never narrower than the widest unbreakable piece of any
    /// label (so a label wraps at word boundaries and no word is cut, even when that exceeds the cap).
    static func labelColumnWidth(labels: [String], font: NSFont, cap: CGFloat) -> CGFloat {
        let widest = labels.map { textWidth($0, font: font) }.max() ?? 0
        let floor = labels.map { widestUnbreakable(in: $0, font: font) }.max() ?? 0
        return max(min(widest, cap), floor)
    }

    // MARK: Sidebar (G6)

    /// Width of a sidebar: its widest entry plus `chrome` (the insets, the icon and the gaps around the text), within
    /// `minimum` (today's width) and `maximum`. An entry that is still wider than the maximum wraps onto a second line.
    static func sidebarWidth(labels: [String], font: NSFont, minimum: CGFloat, maximum: CGFloat, chrome: CGFloat) -> CGFloat {
        let widest = labels.map { textWidth($0, font: font) }.max() ?? 0
        let wanted = ceil(widest + chrome)
        return min(max(wanted, minimum), max(minimum, maximum))
    }

    /// The maxima of rule G6.
    enum SidebarMaximum {
        static let settings: CGFloat = 300
        static let home: CGFloat = 264
        static let drives: CGFloat = 280
        static let quickSearchCategories: CGFloat = 200
    }

    // MARK: Segmented controls (G3)

    /// Width of a `FlayerSegmented` laid out in one line. Its segments are of one width (each fills its share of the row), so the
    /// row needs the widest segment (its text and symbol with the control's horizontal padding) times the number of segments, plus
    /// the gaps and the plate's padding. Two points of slack keep a title from wrapping on a rounding difference.
    static func segmentedNaturalWidth(titles: [String], symbols: [String?] = [], style: FlayerTextStyle = .caption, scale: CGFloat = 1,
                                      compact: Bool = false) -> CGFloat {
        let font = nsFont(style, scale: scale)
        let symbolWidth = FlayerTextStyle.scaledSize(11, scale: scale) + FlayerSpace.gap
        var widest: CGFloat = 0
        for (index, title) in titles.enumerated() {
            let hasSymbol = index < symbols.count && symbols[index] != nil
            var width = (compact ? FlayerSpace.sm : FlayerSpace.control) * 2
            if hasSymbol { width += symbolWidth }
            if !compact || !hasSymbol { width += textWidth(title, font: font) }
            widest = max(widest, width)
        }
        return ceil(widest * CGFloat(titles.count) + FlayerSpace.xxs * CGFloat(max(titles.count - 1, 0)) + FlayerSpace.xxs * 2) + 2
    }

    /// Whether the segments fit in one line at `available` points. When they do not, the control becomes a pop-up menu.
    static func segmentsFit(titles: [String], symbols: [String?] = [], style: FlayerTextStyle = .caption, scale: CGFloat = 1,
                            compact: Bool = false, available: CGFloat) -> Bool {
        segmentedNaturalWidth(titles: titles, symbols: symbols, style: style, scale: scale, compact: compact) <= available
    }

    /// Height of the segmented control's track (the plate round the segments). The pop-up form takes the same height.
    static var segmentedTrackHeight: CGFloat { FlayerMetrics.segmentedHeight + FlayerSpace.xxs * 2 }

    // MARK: Pop-up form (D3)

    /// Width of a content-sized pop-up (`FlayerSegmentPopup` in its compact form): the widest title, the gap, the chevron and the
    /// plate's horizontal padding. Measured over every title, not the current one, so the width and with it the arrangement of
    /// the row do not change when another value is chosen.
    static func popupNaturalWidth(titles: [String], style: FlayerTextStyle = .rowLabel, scale: CGFloat = 1) -> CGFloat {
        let font = nsFont(style, scale: scale)
        let widest = titles.map { textWidth($0, font: font) }.max() ?? 0
        return ceil(widest + FlayerSpace.sm + FlayerTextStyle.scaledSize(FlayerMetrics.popupChevron, scale: scale) + FlayerSpace.md * 2) + 2
    }

    // MARK: Label and choice control (D2)

    /// The three forms of a "label + choice" row, in the order they are tried.
    enum ChoiceStep: Equatable {
        /// The segmented control at the trailing edge of the label's row.
        case segmented
        /// A content-sized pop-up menu at the trailing edge of the label's row.
        case popupOnRow
        /// The label above, the control below it at the full width of the row.
        case stacked
    }

    /// The step of rule D2 for a row `available` points wide whose label needs `labelWidth` on one line. A later step is taken only
    /// when the earlier one does not fit: never because the segmented form alone was too wide.
    static func choiceStep(labelWidth: CGFloat, segmentedWidth: CGFloat, popupWidth: CGFloat, spacing: CGFloat = FlayerSpace.md,
                           available: CGFloat) -> ChoiceStep {
        if labelWidth + spacing + segmentedWidth <= available { return .segmented }
        if labelWidth + spacing + popupWidth <= available { return .popupOnRow }
        return .stacked
    }

    /// The one form a run of choice rows takes when they must not mix control forms (audio-ui-design 1.4: rows of one card never mix
    /// forms): the lowest step any row needs, in the order segmented, pop-up on the row, stacked. Each row is `(label width, segmented
    /// width, pop-up width)`; an empty run is segmented.
    static func uniformChoiceStep(rows: [(label: CGFloat, segmented: CGFloat, popup: CGFloat)], spacing: CGFloat = FlayerSpace.md,
                                  available: CGFloat) -> ChoiceStep {
        var lowest = ChoiceStep.segmented
        for row in rows {
            let step = choiceStep(labelWidth: row.label, segmentedWidth: row.segmented, popupWidth: row.popup, spacing: spacing, available: available)
            if step == .stacked { return .stacked }
            if step == .popupOnRow { lowest = .popupOnRow }
        }
        return lowest
    }

    // MARK: Rows that decide together (D5)

    /// The arrangement a run of rows takes when `fits` says, per row, whether it fits in its inline form: inline only when every
    /// row of the run fits, otherwise all of them are stacked. An empty run has nothing to stack.
    static func groupArrangement(fits: [Bool]) -> FlayerRowArrangement {
        fits.allSatisfy { $0 } ? .inline : .stacked
    }

    // MARK: Title and hint (D6)

    /// Quick-search share of a row a hint may take at most.
    static let hintMaximumShare: CGFloat = 0.45
    /// The least width a hint is worth showing at.
    static let hintMinimumWidth: CGFloat = 120

    /// The width of the hint column in a row `available` points wide whose title needs `titleWidth` on one line and whose hint
    /// needs `hintWidth`: at most 45 % of the row, at least 120 pt, never more than is left beside the title. `nil` when the
    /// title would have to be cut to make room, which means the hint is not shown (the title has priority).
    static func hintColumnWidth(titleWidth: CGFloat, hintWidth: CGFloat, available: CGFloat, spacing: CGFloat = FlayerSpace.md) -> CGFloat? {
        guard hintWidth > 0 else { return nil }
        let left = available - titleWidth - spacing
        guard left >= hintMinimumWidth else { return nil }
        let cap = max(hintMinimumWidth, available * hintMaximumShare)
        return min(hintWidth, cap, left)
    }

    // MARK: Paths (D14)

    /// `text` shortened in the middle with an ellipsis so that it fits in `maxLines` lines of `width` points (word wrap as `Text`
    /// does), keeping as much of the start and, more, of the end (the folder or file name) as fits. Text that fits is returned
    /// unchanged.
    static func middleTruncated(_ text: String, font: NSFont, width: CGFloat, maxLines: Int) -> String {
        guard width > 0, maxLines > 0, lineCount(text, font: font, width: width) > maxLines else { return text }
        let characters = Array(text)
        let ellipsis = "\u{2026}"
        func candidate(_ kept: Int) -> String {
            // Two fifths from the start, three fifths from the end.
            let head = kept * 2 / 5, tail = kept - head
            return String(characters.prefix(head)) + ellipsis + String(characters.suffix(tail))
        }
        var low = 0, high = characters.count - 1
        while low < high {
            let middle = (low + high + 1) / 2
            if lineCount(candidate(middle), font: font, width: width) <= maxLines { low = middle } else { high = middle - 1 }
        }
        return candidate(low)
    }
}

/// How a row of a run is arranged: its inline form (label and control on one line) or stacked (label above the control).
enum FlayerRowArrangement: Equatable {
    case inline
    case stacked
}

// MARK: - Segmented control that becomes a pop-up menu (G3, D3)

/// The form the pop-up of a fitting control takes.
enum FlayerFittingMenuForm {
    /// The frame of the segmented form: the full width of its column, title leading, chevron trailing, the track's height and fill.
    /// What a control does when it replaces a full-width segmented bar (D3).
    case fullWidth
    /// A content-sized pop-up, for a row where the control sits trailing on the label's row (D2 step 2). For the picker variant it
    /// is the system's own menu picker, which is what the neighbouring rows of a settings form show.
    case compact
}

/// A pop-up menu that looks like the segmented control it stands in for (D3): the track's capsule fill (`fillSubtle`, control
/// radius) and height, the current title leading and the chevron trailing. Full width in its column, or content-sized (at least as
/// wide as the widest item, so the width does not depend on the selection). With fewer than two items it is plain text, as
/// `FlayerChoiceMenu` does.
struct FlayerSegmentPopup<Value: Hashable>: View {
    let label: String
    @Binding var selection: Value
    let items: [(Value, String)]
    var form: FlayerFittingMenuForm = .fullWidth
    /// Items that are shown but cannot be chosen now.
    var disabled: Set<Value> = []
    /// Items preceded by a `Divider()` in the pop-up menu (segmented form ignores it; UI spec §0).
    var sectionStarts: Set<Value> = []
    /// Highlights the pop-up capsule briefly when a row was moved to another group.
    var isPulsing: Bool = false
    @Environment(\.flayerTextScale) private var textScale

    private var current: String { items.first { $0.0 == selection }?.1 ?? "\(selection)" }
    private var fills: Bool { form == .fullWidth }

    var body: some View {
        if items.count < 2 {
            FlayerReadOnlyValue(text: current, tone: .secondary, fillsWidth: fills, lineLimit: 2, truncation: .tail)
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(label)
                .accessibilityValue(current)
        } else {
            Menu {
                ForEach(Array(items.enumerated()), id: \.offset) { index, item in
                    if index > 0 && sectionStarts.contains(item.0) { Divider() }
                    Button(item.1) { selection = item.0 }.disabled(disabled.contains(item.0))
                }
            } label: {
                FlayerSegmentPopupLabel(text: current, fillsWidth: fills,
                                        minimumWidth: 0,
                                        isPulsing: isPulsing)
            }
            // The button style, not the borderless one: that one flattens a custom label to an image and a title and drops the plate.
            .menuStyle(.button).menuIndicator(.hidden)
            .buttonStyle(FlayerPressStyle(focusShape: .rounded(FlayerRadius.control))).focusEffectDisabled()
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: fills ? .infinity : FlayerFit.popupNaturalWidth(titles: [current], scale: textScale), alignment: .leading)
            .help(current)
            .accessibilityLabel(label)
            .accessibilityValue(current)
        }
    }
}

private struct FlayerSegmentPopupLabel: View {
    let text: String
    let fillsWidth: Bool
    let minimumWidth: CGFloat
    var isPulsing: Bool = false

    var body: some View {
        HStack(spacing: FlayerSpace.sm) {
            Text(text).flayerFont(.rowLabel).foregroundStyle(FlayerPalette.textPrimary).lineLimit(1).truncationMode(.tail)
            if fillsWidth { Spacer(minLength: 0) }
            Image(systemName: "chevron.up.chevron.down")
                .font(.flayerGlyph(FlayerMetrics.popupChevron, weight: .semibold))
                .foregroundStyle(FlayerPalette.textTertiary)
                .accessibilityHidden(true)
        }
        .padding(.horizontal, FlayerSpace.md)
        .frame(minWidth: minimumWidth, maxWidth: fillsWidth ? .infinity : nil, minHeight: FlayerFit.segmentedTrackHeight, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: FlayerRadius.control, style: .continuous).fill(FlayerPalette.fillSubtle))
        .overlay {
            if isPulsing {
                RoundedRectangle(cornerRadius: FlayerRadius.control, style: .continuous)
                    .strokeBorder(FlayerPalette.accent, lineWidth: FlayerMetrics.selectionOutlineWidth)
                    .allowsHitTesting(false)
            }
        }
        .contentShape(Rectangle())
    }
}

/// `FlayerSegmented` when its segments fit in one line at the width the row gives it, otherwise the same choices as a pop-up menu
/// bound to the same selection. A segment title is never wrapped or cut. `label` is the accessibility label of the control in
/// both forms. The pop-up takes the frame of the segmented form (`menuForm: .fullWidth`, D3); `.compact` keeps it content-sized
/// for a caller that places it trailing on a label's row.
///
/// Use it where the app writes `FlayerSegmented(selection:items:)`: `FlayerFittingSegmented(label: FL("..."), selection: $x, items: [...])`.
/// Beside a label use `FlayerChoiceRow`, which also decides between the forms by the label's width.
struct FlayerFittingSegmented<Value: Hashable>: View {
    let label: String
    @Binding var selection: Value
    let items: [FlayerSegmentItem<Value>]
    var compact: Bool = false
    var menuForm: FlayerFittingMenuForm = .fullWidth
    var menuAlignment: Alignment? = nil
    var pulsingValue: Value? = nil
    @Environment(\.flayerTextScale) private var textScale
    @Environment(\.flayerFamily) private var family

    var body: some View {
        ViewThatFits(in: .horizontal) {
            segmented
            FlayerSegmentPopup(label: label, selection: $selection, items: items.map { ($0.value, $0.title) }, form: menuForm,
                               disabled: Set(items.filter { !$0.isEnabled }.map(\.value)),
                               sectionStarts: Set(items.filter(\.startsSection).map(\.value)),
                               isPulsing: pulsingValue != nil)
                .frame(maxWidth: .infinity, alignment: menuAlignment ?? (menuForm == .fullWidth ? .center : .leading))
        }
    }

    /// The segmented form at no less than its natural width.
    var segmented: some View {
        FlayerSegmented(selection: $selection, items: items, compact: compact, pulsingValue: pulsingValue)
            .frame(minWidth: FlayerSegmented.naturalWidth(items, compact: compact, scale: textScale, family: family), alignment: .leading)
            .accessibilityElement(children: .contain)
            .accessibilityLabel(label)
    }
}

/// The same for a SwiftUI `Picker` in the segmented style: the segmented picker when it fits in one line, otherwise a pop-up. The
/// pop-up is the full-width capsule of D3 (`menuForm: .fullWidth`) or, for `.compact`, the system's menu picker.
/// Use it where the app writes `Picker(...).pickerStyle(.segmented)`.
struct FlayerFittingPicker<Value: Hashable>: View {
    let label: String
    @Binding var selection: Value
    let items: [(Value, String)]
    var menuForm: FlayerFittingMenuForm = .fullWidth

    var body: some View {
        ViewThatFits(in: .horizontal) {
            segmented
            menu
        }
    }

    var segmented: some View { picker.pickerStyle(.segmented).fixedSize(horizontal: true, vertical: false) }

    @ViewBuilder var menu: some View {
        switch menuForm {
        case .fullWidth: FlayerSegmentPopup(label: label, selection: $selection, items: items, form: .fullWidth).frame(maxWidth: .infinity)
        case .compact: picker.pickerStyle(.menu).fixedSize(horizontal: true, vertical: false).roomPopUpValue().frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private var picker: some View {
        Picker(label, selection: $selection) {
            ForEach(Array(items.enumerated()), id: \.offset) { _, item in Text(item.1).tag(item.0) }
        }
        .labelsHidden()
        .accessibilityLabel(label)
    }
}

// MARK: - Label and choice control (D2)

/// Which family of controls a `FlayerChoiceRow` draws.
enum FlayerChoiceControl {
    /// `FlayerSegmented` and the capsule pop-up: dialogs, the inspector, overlays.
    case flayer
    /// The system's segmented and menu pickers beside the capsule at full width: a settings form, whose other rows are system controls.
    case system
}

/// The one piece for "a label and a choice among a few values", for a settings row, a dialog row and an inspector row (rule D2).
/// It tries, in this order, and takes a later step only when the earlier one does not fit:
///
///   1. the segmented control trailing on the label's row;
///   2. a content-sized pop-up menu trailing on the label's row;
///   3. the label above, the control below it at the full width of the row (the full-width pop-up of D3).
///
/// Inside a `FlayerArrangementGroup` the row also reports whether its inline form (step 1 or 2) fits, and it is stacked when
/// the group decides so (D5).
///
///     FlayerChoiceRow(label: FL("界面文字大小"), selection: $size, items: sizes) {
///         SettingsHelpLabel(FL("界面文字大小"), help: ...)       // anything: the row's label view
///     }
///
/// `label` is the accessibility label of the control. `control: .system` draws the system's pickers (settings forms). The
/// label is never cut: it takes the row's width in the stacked form.
/// Dims a row label to `FlayerPalette.textTertiary` (at least 4.5:1) when the row is disabled in the environment,
/// leaving enabled labels completely untouched.
struct FlayerDisabledLabelStyle: ViewModifier {
    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.flayerFamily) private var family

    func body(content: Content) -> some View {
        // The third ink of the room is still a reading ink, a step below the second: a label that is off would look as if it were on.
        if isEnabled { content } else { content.foregroundStyle(family == .room ? FlayerPalette.textDisabled : FlayerPalette.textTertiary) }
    }
}

extension View {
    func flayerDisabledLabel() -> some View { modifier(FlayerDisabledLabelStyle()) }
}

struct FlayerChoiceRow<Value: Hashable, Label: View>: View {
    let label: String
    @Binding var selection: Value
    let items: [FlayerSegmentItem<Value>]
    var control: FlayerChoiceControl = .flayer
    var compact = false
    var spacing: CGFloat = FlayerSpace.md
    var stackedSpacing: CGFloat = FlayerSpace.xs
    /// The caller decided that this row (with its neighbours, `FlayerFit.uniformChoiceStep`) takes the pop-up form beside its label
    /// instead of the segmented one; it still stacks when the pop-up does not fit either.
    var preferPopup = false
    @ViewBuilder var rowLabel: Label
    @Environment(\.flayerTextScale) private var textScale
    @Environment(\.flayerFamily) private var family

    private var styledLabel: some View { rowLabel.flayerDisabledLabel() }

    var body: some View {
        FlayerArrangedRow {
            HStack(alignment: .center, spacing: spacing) {
                styledLabel.fixedSize(horizontal: true, vertical: false)
                Spacer(minLength: 0)
                if preferPopup { popup } else { segmented }
            }
        } narrowest: {
            HStack(alignment: .center, spacing: spacing) {
                styledLabel.fixedSize(horizontal: true, vertical: false)
                Spacer(minLength: 0)
                popup
            }
        } stacked: {
            VStack(alignment: .leading, spacing: stackedSpacing) {
                styledLabel.fixedSize(horizontal: false, vertical: true)
                FlayerSegmentPopup(label: label, selection: $selection, items: pairs, form: .fullWidth, disabled: disabledValues)
            }
        }
    }

    private var pairs: [(Value, String)] { items.map { ($0.value, $0.title) } }
    private var disabledValues: Set<Value> { Set(items.filter { !$0.isEnabled }.map(\.value)) }

    @ViewBuilder private var segmented: some View {
        switch control {
        case .flayer:
            FlayerSegmented(selection: $selection, items: items, compact: compact)
                .frame(minWidth: FlayerSegmented.naturalWidth(items, compact: compact, scale: textScale, family: family))
                .fixedSize(horizontal: true, vertical: false)
                .accessibilityElement(children: .contain)
                .accessibilityLabel(label)
        case .system:
            FlayerFittingPicker(label: label, selection: $selection, items: pairs).segmented
        }
    }

    @ViewBuilder private var popup: some View {
        switch control {
        case .flayer:
            FlayerSegmentPopup(label: label, selection: $selection, items: pairs, form: .compact, disabled: disabledValues)
        case .system:
            Picker(label, selection: $selection) {
                ForEach(Array(pairs.enumerated()), id: \.offset) { _, item in Text(item.1).tag(item.0) }
            }
            .labelsHidden().pickerStyle(.menu).fixedSize(horizontal: true, vertical: false).roomPopUpValue().accessibilityLabel(label)
        }
    }
}

extension FlayerChoiceRow where Label == Text {
    /// A row whose label is plain text in the body style.
    init(title: String, label: String? = nil, selection: Binding<Value>, items: [FlayerSegmentItem<Value>],
         control: FlayerChoiceControl = .flayer, compact: Bool = false, preferPopup: Bool = false) {
        self.init(label: label ?? title, selection: selection, items: items, control: control, compact: compact, preferPopup: preferPopup) { Text(title) }
    }
}

// MARK: - Rows that decide together (D5, F1)

/// What the rows of one group tell each other. A preference cannot do this job: it does not cross the rows of a grouped `Form` or a
/// `List` (every row is its own container), so the group never heard from them. This object is handed down through the environment,
/// which does cross those boundaries. The decision itself is the pure `FlayerFit.groupArrangement`.
@MainActor final class FlayerArrangementGroupModel: ObservableObject {
    @Published private(set) var arrangement: FlayerRowArrangement?
    private var fits: [UUID: Bool] = [:]

    /// A row says whether its inline form fits at the width its container offers; `nil` withdraws the row.
    func report(_ row: UUID, fits value: Bool?) {
        fits[row] = value
        let decided = fits.isEmpty ? nil : FlayerFit.groupArrangement(fits: Array(fits.values))
        if decided != arrangement { arrangement = decided }
    }
}

private struct FlayerArrangementGroupKey: EnvironmentKey { static let defaultValue: FlayerArrangementGroupModel? = nil }

extension EnvironmentValues {
    /// The group a row belongs to; `nil` for a row that decides alone.
    var flayerArrangementGroup: FlayerArrangementGroupModel? {
        get { self[FlayerArrangementGroupKey.self] }
        set { self[FlayerArrangementGroupKey.self] = newValue }
    }
}

private struct FlayerRowIdealWidthKey: PreferenceKey {
    static let defaultValue: CGFloat = 0
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) { value = max(value, nextValue()) }
}

private struct FlayerRowAvailableWidthKey: PreferenceKey {
    static let defaultValue: CGFloat = 0
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) { value = max(value, nextValue()) }
}

/// A run of consecutive rows that decide together (D5): when one of them must stack, all of them stack; they sit inline only when
/// every one of them fits. Put the rows (`FlayerAdaptiveRow`, `FlayerChoiceRow`, `FlayerArrangedRow`) of one card, or of one run
/// of one kind in a card, inside it. The rows may be separated by the row boundaries of a grouped `Form` or a `List`: the group is an
/// object in the environment, not a preference. It adds no view of its own; a row outside a group is unchanged.
///
///     FlayerArrangementGroup {
///         FlayerAdaptiveRow(minimumControlWidth: 160) { Text(address) } control: { field }
///         FlayerAdaptiveRow(minimumControlWidth: 160) { Text(token) } control: { field }
///     }
struct FlayerArrangementGroup<Content: View>: View {
    @ViewBuilder var content: Content
    @StateObject private var model = FlayerArrangementGroupModel()

    var body: some View { content.environment(\.flayerArrangementGroup, model) }
}

/// A row with an inline form and a stacked form. Outside a group it shows the first form that fits the width its container offers,
/// the stacked one last. Inside a group the same, except that a group that says "stacked" stacks every row: a group can only add
/// stacking, it can never take the stacked fallback away, so a row that was told "inline" and no longer fits falls back to stacked
/// and can never widen its container (F1). The row reports to its group whether its narrowest inline form fits, measured on a
/// hidden copy against the width the container offers, so that a row that is stacked still knows whether it would fit.
///
/// `inline` is the form tried first, `narrowest` the narrowest inline form (the same view when there is only one).
/// `measuresInline: false` (the default): the form is chosen by `ViewThatFits`, which needs an inline form that states its own
/// width (a field row, a segmented control). `measuresInline: true`: the inline form is a native control whose width is not its own
/// (the system's labelled pop-up of a grouped form); the row is inline while its measured `narrowest` copy fits and stacked as soon
/// as it does not.
struct FlayerArrangedRow<Inline: View, Narrowest: View, Stacked: View>: View {
    var measuresInline = false
    @ViewBuilder var inline: Inline
    @ViewBuilder var narrowest: Narrowest
    @ViewBuilder var stacked: Stacked
    @Environment(\.flayerArrangementGroup) private var group
    @StateObject private var identity = FlayerLocal(UUID())
    @StateObject private var ideal = FlayerLocal<CGFloat>(0)
    @StateObject private var available = FlayerLocal<CGFloat>(0)

    var body: some View {
        Group {
            if let group { Following(group: group, row: self) } else { form(nil) }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .background {
            // Only measured: its parts report no layout probes of their own.
            narrowest.fixedSize(horizontal: true, vertical: false).hidden().accessibilityHidden(true)
                .environment(\.flayerLayoutProbe, nil)
                .background(GeometryReader { proxy in Color.clear.preference(key: FlayerRowIdealWidthKey.self, value: proxy.size.width) })
                .frame(maxWidth: .infinity, alignment: .leading).frame(height: 0)
                .clipped()
        }
        .background(GeometryReader { proxy in Color.clear.preference(key: FlayerRowAvailableWidthKey.self, value: proxy.size.width) })
        .onPreferenceChange(FlayerRowIdealWidthKey.self) { value in if ideal.value != value { ideal.value = value; report() } }
        .onPreferenceChange(FlayerRowAvailableWidthKey.self) { value in if available.value != value { available.value = value; report() } }
        .onAppear { report() }
        .onDisappear { group?.report(identity.value, fits: nil) }
    }

    private func report() {
        guard let group, ideal.value > 0, available.value > 0 else { return }
        group.report(identity.value, fits: ideal.value <= available.value + 0.5)
    }

    private var measuredToFit: Bool { ideal.value <= 0 || available.value <= 0 || ideal.value <= available.value + 0.5 }

    @ViewBuilder fileprivate func form(_ arrangement: FlayerRowArrangement?) -> some View {
        if arrangement == .stacked {
            stacked
        } else if measuresInline {
            if measuredToFit { inline } else { stacked }
        } else {
            ViewThatFits(in: .horizontal) { inline; narrowest; stacked }
        }
    }

    /// Reads the group's decision, so that the row is laid out again when it changes.
    private struct Following: View {
        @ObservedObject var group: FlayerArrangementGroupModel
        let row: FlayerArrangedRow
        var body: some View { row.form(group.arrangement) }
    }
}

// MARK: - Wrapping flow (G2c)

/// Lays its subviews out left to right, each as wide as its own text (its ideal width, at most the container's), and starts a new
/// row when the next one does not fit: chips and small buttons that must not be squeezed or cut.
///
///     FlayerFlowLayout(spacing: FlayerSpace.sm) { ForEach(actions) { chip($0) } }
struct FlayerFlowLayout: Layout {
    var spacing: CGFloat = FlayerSpace.sm
    /// The gap between rows; the horizontal `spacing` when nil.
    var lineSpacing: CGFloat?

    private var rowGap: CGFloat { lineSpacing ?? spacing }

    /// The rows of items with the given widths in a container of `available` points: indices into `widths`, in order. An item
    /// wider than the container sits alone on its row.
    static func breakLines(widths: [CGFloat], available: CGFloat, spacing: CGFloat) -> [Range<Int>] {
        var rows: [Range<Int>] = []
        var start = 0, used: CGFloat = 0
        for (index, width) in widths.enumerated() {
            let needed = index == start ? width : used + spacing + width
            if index > start && needed > available {
                rows.append(start..<index)
                start = index; used = width
            } else {
                used = needed
            }
        }
        if start < widths.count { rows.append(start..<widths.count) }
        return rows
    }

    private func widths(_ subviews: Subviews, available: CGFloat) -> [CGFloat] {
        subviews.map { min($0.sizeThatFits(.unspecified).width, available) }
    }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let available = proposal.width ?? .infinity
        let itemWidths = widths(subviews, available: available)
        let rows = Self.breakLines(widths: itemWidths, available: available, spacing: spacing)
        var width: CGFloat = 0, height: CGFloat = 0
        for (rowIndex, row) in rows.enumerated() {
            var rowWidth: CGFloat = 0, rowHeight: CGFloat = 0
            for index in row {
                rowWidth += itemWidths[index] + (index == row.lowerBound ? 0 : spacing)
                rowHeight = max(rowHeight, subviews[index].sizeThatFits(ProposedViewSize(width: itemWidths[index], height: nil)).height)
            }
            width = max(width, rowWidth)
            height += rowHeight + (rowIndex == 0 ? 0 : rowGap)
        }
        return CGSize(width: width, height: height)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        let itemWidths = widths(subviews, available: bounds.width)
        var y = bounds.minY
        for row in Self.breakLines(widths: itemWidths, available: bounds.width, spacing: spacing) {
            var x = bounds.minX, rowHeight: CGFloat = 0
            for index in row {
                let size = subviews[index].sizeThatFits(ProposedViewSize(width: itemWidths[index], height: nil))
                subviews[index].place(at: CGPoint(x: x, y: y), anchor: .topLeading, proposal: ProposedViewSize(width: itemWidths[index], height: size.height))
                x += itemWidths[index] + spacing
                rowHeight = max(rowHeight, size.height)
            }
            y += rowHeight + rowGap
        }
    }
}

// MARK: - Label and value grid (G1)

/// A two-column grid of labels and values. Its subviews come in pairs, label then value. The label column is as wide as the widest
/// label (its ideal one-line width), at most `maxLabelShare` of the grid's width, but never narrower than `labelFloor`, which the
/// caller sets to the widest unbreakable word (`FlayerFit.widestUnbreakable`), so a label wraps at word boundaries and no word is
/// cut. The value column takes the rest and wraps. Labels and values on a row share a first baseline.
///
/// The labels should be plain `Text` (they wrap onto more lines when the column is narrower than they are). For rows of strings use
/// `FlayerLabelValueGrid(rows:)`.
struct FlayerLabelValueLayout: Layout {
    var labelFloor: CGFloat = 0
    var maxLabelShare: CGFloat = 0.5
    var columnSpacing: CGFloat = FlayerSpace.md
    var rowSpacing: CGFloat = FlayerSpace.xs

    /// The width of the label column for labels whose widest one-line width is `widest` in a grid of `total` points.
    static func labelColumn(widest: CGFloat, total: CGFloat, floor: CGFloat, share: CGFloat) -> CGFloat {
        max(min(widest, total * share), floor)
    }

    private struct Row { var label: LayoutSubview; var value: LayoutSubview? }
    private func rows(_ subviews: Subviews) -> [Row] {
        stride(from: 0, to: subviews.count, by: 2).map { Row(label: subviews[$0], value: $0 + 1 < subviews.count ? subviews[$0 + 1] : nil) }
    }

    private func metrics(_ rows: [Row], width: CGFloat?) -> (column: CGFloat, total: CGFloat) {
        let widest = rows.map { $0.label.sizeThatFits(.unspecified).width }.max() ?? 0
        let valueWidest = rows.compactMap { $0.value?.sizeThatFits(.unspecified).width }.max() ?? 0
        let total = width ?? (widest + columnSpacing + valueWidest)
        return (Self.labelColumn(widest: widest, total: total, floor: labelFloor, share: maxLabelShare), total)
    }

    private func placement(_ row: Row, column: CGFloat, total: CGFloat) -> (label: ViewDimensions, value: ViewDimensions?, valueWidth: CGFloat, height: CGFloat, labelY: CGFloat, valueY: CGFloat) {
        let valueWidth = max(total - column - columnSpacing, 0)
        let label = row.label.dimensions(in: ProposedViewSize(width: column, height: nil))
        let value = row.value?.dimensions(in: ProposedViewSize(width: valueWidth, height: nil))
        let labelBase = label[.firstTextBaseline], valueBase = value?[.firstTextBaseline] ?? 0
        let top = max(labelBase, valueBase)
        let labelY = top - labelBase, valueY = top - valueBase
        return (label, value, valueWidth, max(labelY + label.height, valueY + (value?.height ?? 0)), labelY, valueY)
    }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let rows = rows(subviews)
        guard !rows.isEmpty else { return .zero }
        let (column, total) = metrics(rows, width: proposal.width)
        var height: CGFloat = 0
        for row in rows { height += placement(row, column: column, total: total).height }
        height += rowSpacing * CGFloat(rows.count - 1)
        return CGSize(width: total, height: height)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        let rows = rows(subviews)
        let (column, total) = metrics(rows, width: bounds.width)
        var y = bounds.minY
        for row in rows {
            let item = placement(row, column: column, total: total)
            row.label.place(at: CGPoint(x: bounds.minX, y: y + item.labelY), anchor: .topLeading, proposal: ProposedViewSize(width: column, height: item.label.height))
            if let value = row.value, let dimensions = item.value {
                value.place(at: CGPoint(x: bounds.minX + column + columnSpacing, y: y + item.valueY), anchor: .topLeading,
                            proposal: ProposedViewSize(width: item.valueWidth, height: dimensions.height))
            }
            y += item.height + rowSpacing
        }
    }
}

/// `FlayerLabelValueLayout` as a view: `FlayerLabelValueGrid(labelFloor: floor) { Text(label); Text(value); ... }`.
struct FlayerLabelValueGrid<Content: View>: View {
    var labelFloor: CGFloat = 0
    var maxLabelShare: CGFloat = 0.5
    var columnSpacing: CGFloat = FlayerSpace.md
    var rowSpacing: CGFloat = FlayerSpace.xs
    @ViewBuilder var content: Content

    var body: some View {
        FlayerLabelValueLayout(labelFloor: labelFloor, maxLabelShare: maxLabelShare, columnSpacing: columnSpacing, rowSpacing: rowSpacing) { content }
    }
}

extension FlayerLabelValueGrid where Content == AnyView {
    /// Rows of two strings (the info card, the properties overlay): labels in the secondary colour, values in the primary one,
    /// both in `style`. The floor is measured from the labels with the real font.
    init(rows: [(label: String, value: String)], style: FlayerTextStyle = .cardCaption, scale: CGFloat = 1, maxLabelShare: CGFloat = 0.5,
         columnSpacing: CGFloat = FlayerSpace.md, rowSpacing: CGFloat = FlayerSpace.xs) {
        let floor = rows.map { FlayerFit.widestUnbreakable(in: $0.label, font: FlayerFit.nsFont(style, scale: scale)) }.max() ?? 0
        self.init(labelFloor: floor, maxLabelShare: maxLabelShare, columnSpacing: columnSpacing, rowSpacing: rowSpacing) {
            AnyView(ForEach(Array(rows.enumerated()), id: \.offset) { _, row in
                Text(row.label).flayerFont(style).foregroundStyle(FlayerPalette.textSecondary)
                Text(row.value).flayerFont(style).foregroundStyle(FlayerPalette.textPrimary)
            })
        }
    }
}

// MARK: - Side by side when it fits, else stacked (G2c, P12)

/// A label and its control: side by side (label at its one-line width, control at its trailing edge) when both fit, otherwise the
/// label on its own line above the control. `minimumControlWidth` is the width a field or stepper needs to stay usable: a row on
/// which the control would get less than that is stacked, so the label never squeezes the control out. In a
/// `FlayerArrangementGroup` the row stacks when any row of the run must (D5). For a choice among a few values use `FlayerChoiceRow`.
struct FlayerAdaptiveRow<Label: View, Control: View>: View {
    var spacing: CGFloat = FlayerSpace.md
    var stackedSpacing: CGFloat = FlayerSpace.xs
    var minimumControlWidth: CGFloat = 0
    @ViewBuilder var label: Label
    @ViewBuilder var control: Control

    private var styledLabel: some View { label.flayerDisabledLabel() }

    var body: some View {
        FlayerArrangedRow {
            sideBySide
        } narrowest: {
            sideBySide
        } stacked: {
            VStack(alignment: .leading, spacing: stackedSpacing) {
                styledLabel.fixedSize(horizontal: false, vertical: true)
                control.frame(maxWidth: .infinity, alignment: .leading)
            }
        }
    }

    private var sideBySide: some View {
        HStack(alignment: .center, spacing: spacing) {
            styledLabel.fixedSize(horizontal: true, vertical: false)
            Spacer(minLength: 0)
            control.frame(minWidth: minimumControlWidth)
        }
    }
}

/// Two buttons: side by side, each at its natural width, when both fit unscaled; otherwise stacked, first on top, both the same
/// width.
struct FlayerAdaptivePair<First: View, Second: View>: View {
    var spacing: CGFloat = FlayerSpace.sm
    @ViewBuilder var first: First
    @ViewBuilder var second: Second

    var body: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: spacing) {
                first.fixedSize(horizontal: true, vertical: false)
                second.fixedSize(horizontal: true, vertical: false)
            }
            VStack(spacing: spacing) {
                first.frame(maxWidth: .infinity)
                second.frame(maxWidth: .infinity)
            }
        }
    }
}

// MARK: - Single-line labels (G2b, G2d, G5)

extension View {
    /// A label that stays on one line: it shrinks to 0.85 first, then truncates at the tail, and the full text is the tooltip and
    /// the accessibility label. For buttons, chips, hints and placeholders; middle truncation stays for file names.
    func flayerSingleLine(_ fullText: String) -> some View {
        lineLimit(1)
            .minimumScaleFactor(FlayerFit.minimumScale)
            .truncationMode(.tail)
            .help(fullText)
            .accessibilityLabel(fullText)
    }

    /// A sidebar entry whose text may take a second line before it is cut (G6); a longer one is truncated at the tail, never in the
    /// middle. The full text is the tooltip.
    func flayerSidebarEntryWraps(_ fullText: String) -> some View {
        lineLimit(2)
            .multilineTextAlignment(.leading)
            .truncationMode(.tail)
            .fixedSize(horizontal: false, vertical: true)
            .help(fullText)
    }
}

/// A sidebar entry's text in a surface style: one line when it fits, a second line when it does not.
struct FlayerSidebarEntryText: View {
    let text: String
    var style: FlayerTextStyle = .rowLabel
    var emphasized = false

    var body: some View {
        Text(text).flayerFont(style, emphasized: emphasized).flayerSidebarEntryWraps(text)
    }
}

/// A label that tries, in this order: its natural size on one line, the type at 0.85 on one line, then wrapping at word
/// boundaries onto up to `maxLines` lines (a section header in a narrow sidebar, G6). The order is that of the rule: scale first,
/// wrap after. The text is never cut below `maxLines`.
struct FlayerFitLabel: View {
    let text: String
    var style: FlayerTextStyle = .groupLabel
    var emphasized = false
    var maxLines = 2
    @Environment(\.flayerTextScale) private var textScale

    var body: some View {
        let spec = style.spec(emphasized: emphasized)
        ViewThatFits(in: .horizontal) {
            Text(text).font(spec.font(scale: textScale)).lineLimit(1).fixedSize(horizontal: true, vertical: false)
            Text(text).font(spec.font(scale: textScale * FlayerFit.minimumScale)).lineLimit(1).fixedSize(horizontal: true, vertical: false)
            Text(text).font(spec.font(scale: textScale * FlayerFit.minimumScale)).lineLimit(maxLines).truncationMode(.tail)
                .multilineTextAlignment(.leading).fixedSize(horizontal: false, vertical: true)
        }
        .help(text)
    }
}

// MARK: - Title and hint with priority (D6)

/// The layout of `FlayerTitleHintRow`: the title at its one-line width, the hint in the column that is left, at most 45 % of the
/// row and at least 120 pt (`FlayerFit.hintColumnWidth`). Its ideal width is the title plus the least hint column, which is what
/// lets `ViewThatFits` drop the hint when it does not fit.
struct FlayerTitleHintLayout: Layout {
    var spacing: CGFloat = FlayerSpace.md

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let title = subviews[0].sizeThatFits(.unspecified), hint = subviews[1].sizeThatFits(.unspecified)
        guard let width = proposal.width else {
            return CGSize(width: title.width + spacing + FlayerFit.hintMinimumWidth, height: max(title.height, hint.height))
        }
        return CGSize(width: width, height: max(title.height, hint.height))
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        let title = subviews[0].sizeThatFits(.unspecified), hint = subviews[1].sizeThatFits(.unspecified)
        let column = FlayerFit.hintColumnWidth(titleWidth: title.width, hintWidth: hint.width, available: bounds.width, spacing: spacing)
            ?? FlayerFit.hintMinimumWidth
        let titleWidth = max(min(title.width, bounds.width - spacing - column), 0)
        subviews[0].place(at: CGPoint(x: bounds.minX, y: bounds.midY), anchor: .leading, proposal: ProposedViewSize(width: titleWidth, height: nil))
        let hintWidth = min(column, hint.width)
        subviews[1].place(at: CGPoint(x: bounds.maxX, y: bounds.midY), anchor: .trailing, proposal: ProposedViewSize(width: hintWidth, height: nil))
    }
}

/// A row with a title and a hint at its trailing edge, where the title has priority (D6): the hint takes at most 45 % of the row
/// and at least 120 pt, and when the title would have to be cut to leave it that room the hint is not shown on that row (the
/// caller keeps it in the tooltip and in the preview). Give the title and the hint their own line limits and tooltips:
///
///     FlayerTitleHintRow { Text(title).lineLimit(1) } hint: { Text(hint).lineLimit(1).truncationMode(.tail) }
struct FlayerTitleHintRow<Title: View, Hint: View>: View {
    var spacing: CGFloat = FlayerSpace.md
    @ViewBuilder var title: Title
    @ViewBuilder var hint: Hint

    var body: some View {
        ViewThatFits(in: .horizontal) {
            FlayerTitleHintLayout(spacing: spacing) { title; hint }
            title.frame(maxWidth: .infinity, alignment: .leading)
        }
    }
}

// MARK: - Path label (D14)

private struct FlayerPathWidthKey: PreferenceKey {
    static let defaultValue: CGFloat = 0
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) { value = max(value, nextValue()) }
}

/// A path on one or two lines, cut in the middle where it does not fit, the folder or file name at the end kept, and the full
/// path as the tooltip (and the accessibility value). The cut is made with the real font at the width the row gives it.
///
///     FlayerPathLabel(path: url.path)
struct FlayerPathLabel: View {
    let path: String
    var style: FlayerTextStyle = .surfaceBody
    var maxLines = 2
    var tone: FlayerReadOnlyValue.Tone = .primary
    @Environment(\.flayerTextScale) private var textScale
    @StateObject private var width = FlayerLocal<CGFloat>(0)

    var body: some View {
        Text(shown)
            .flayerFont(style)
            .foregroundStyle(tone == .primary ? FlayerPalette.textPrimary : FlayerPalette.textSecondary)
            .lineLimit(maxLines)
            .multilineTextAlignment(.leading)
            .frame(maxWidth: .infinity, alignment: .leading)
            .fixedSize(horizontal: false, vertical: true)
            .background(GeometryReader { proxy in Color.clear.preference(key: FlayerPathWidthKey.self, value: proxy.size.width) })
            .onPreferenceChange(FlayerPathWidthKey.self) { value in if width.value != value { width.value = value } }
            .help(path)
            .accessibilityValue(path)
    }

    private var shown: String {
        guard width.value > 0 else { return path }
        return FlayerFit.middleTruncated(path, font: FlayerFit.nsFont(style, scale: textScale), width: width.value, maxLines: maxLines)
    }
}

// MARK: - Titles without a lone last word (E4) and CJK word joiners (T-S7, T-C17, T3, T4, T5)

extension FlayerFit {
    /// Zero-width word joiner inserted at display time in Japanese short texts and before attached Korean particles.
    static let wordJoiner: Character = "\u{2060}"

    /// Returns the grapheme base scalar of `character` when all trailing scalars are combining/extending marks, variation
    /// selectors, voicing marks or decomposed Hangul jamo; nil for multi-base sequences (such as keycaps or ZWJ sequences).
    static func graphemeBase(_ character: Character) -> UnicodeScalar? {
        let scalars = character.unicodeScalars
        guard let base = scalars.first else { return nil }
        for trailing in scalars.dropFirst() {
            let allowed = trailing.properties.isGraphemeExtend
                || trailing.properties.isVariationSelector
                || trailing.value == 0x3099 || trailing.value == 0x309A
                || trailing.value == 0xFF9E || trailing.value == 0xFF9F
                || (0x1160...0x11FF).contains(trailing.value)
                || (0xD7B0...0xD7FB).contains(trailing.value)
                || trailing.properties.generalCategory == .nonspacingMark
                || trailing.properties.generalCategory == .spacingMark
                || trailing.properties.generalCategory == .enclosingMark
            if !allowed { return nil }
        }
        return base
    }

    /// Whether `scalar` is a Japanese hiragana base (including iteration marks ゝ ゞ).
    static func isHiragana(_ scalar: UnicodeScalar) -> Bool {
        switch scalar.value {
        case 0x3041...0x3096, 0x309D...0x309F,
             0x1B001, 0x1B11F, 0x1B132, 0x1B150...0x1B152:
            return true
        default:
            return false
        }
    }

    /// Whether `scalar` belongs to a Japanese katakana word (including half-width katakana, prolonged sound marks ー ｰ and
    /// iteration marks ヽ ヾ, excluding middle-dot separators ・ ･).
    static func isKatakana(_ scalar: UnicodeScalar) -> Bool {
        switch scalar.value {
        case 0x30A1...0x30FA, 0x30FC...0x30FF, 0x31F0...0x31FF,
             0xFF66...0xFF9D,
             0x1B000, 0x1B120...0x1B122, 0x1B164...0x1B167:
            return true
        default:
            return false
        }
    }

    /// Prolonged sound marks (ー U+30FC, ｰ U+FF70) and vertical kana repeat marks (〱..〵) continue either hiragana or katakana.
    private static func isProlongedOrRepeatKana(_ scalar: UnicodeScalar) -> Bool {
        switch scalar.value {
        case 0x30FC, 0xFF70, 0x3031...0x3035: return true
        default: return false
        }
    }

    /// Whether `scalar` is a Han ideograph (including supplementary-plane Han such as 𠮷) or ideographic iteration mark (々 〻).
    static func isKanji(_ scalar: UnicodeScalar) -> Bool {
        switch scalar.value {
        case 0x2E80...0x2FDF, 0x3005...0x3007, 0x303B,
             0x3400...0x4DBF, 0x4E00...0x9FFF, 0xF900...0xFAFF,
             0x20000...0x2EE5F, 0x2F800...0x2FA1F, 0x30000...0x323AF:
            return true
        default:
            return false
        }
    }

    /// Whether `scalar` is a precomposed Hangul syllable or leading Choseong jamo.
    static func isHangulSyllable(_ scalar: UnicodeScalar) -> Bool {
        (0xAC00...0xD7A3).contains(scalar.value) || (0x1100...0x115F).contains(scalar.value) || (0xA960...0xA97C).contains(scalar.value)
    }

    /// Whether `character` is a Hangul syllable grapheme (precomposed NFC or decomposed NFD).
    static func isHangulGrapheme(_ character: Character) -> Bool {
        guard let base = graphemeBase(character) else { return false }
        return isHangulSyllable(base)
    }

    /// Whether a Korean particle attached without a space to `previous` must stay with it (Latin letter including decomposed
    /// accents, digit, or ASCII / full-width / CJK closing quotation mark or bracket).
    static func isKoreanParticleStem(_ previous: Character, beforePrevious: Character?) -> Bool {
        guard let base = graphemeBase(previous) else { return false }
        if (0x0030...0x0039).contains(base.value) || (0xFF10...0xFF19).contains(base.value) || base.properties.numericType == .decimal {
            return true
        }
        let isLatinBase = (0x0041...0x005A).contains(base.value)
            || (0x0061...0x007A).contains(base.value)
            || (0x00C0...0x02AF).contains(base.value)
            || (0x1D00...0x1EFF).contains(base.value)
            || (0x2C60...0x2C7F).contains(base.value)
            || (0xA720...0xA7FF).contains(base.value)
            || (0xAB30...0xAB6F).contains(base.value)
            || (0xFF21...0xFF3A).contains(base.value)
            || (0xFF41...0xFF5A).contains(base.value)
        if isLatinBase && base.properties.isAlphabetic {
            return true
        }
        let category = base.properties.generalCategory
        if category == .closePunctuation || category == .finalPunctuation {
            return true
        }
        if base.value == 0x301E || base.value == 0x301F {
            return true
        }
        if base.value == 0x0022 || base.value == 0x0027 || base.value == 0xFF02 || base.value == 0xFF07 {
            if let beforePrevious, !beforePrevious.isWhitespace, !beforePrevious.isNewline { return true }
            return false
        }
        return false
    }

    /// Display-time text for `language` at a measured finite `width` (T-S7, T-C17, T3, T4, T5):
    /// - Unmeasured width (`nil`, non-finite, or `<= 0`): plain `text` unchanged.
    /// - `ja`: joins hiragana runs, katakana runs (including ー ｰ and voiced half-width kana) and kanji runs (including
    ///   supplementary-plane Han and 々) with U+2060 WORD JOINER in short texts (under four lines at `width`), so breaks fall
    ///   only after 、 。 or at a change of script; falls back to system breaking for 4+ line paragraphs and runs wider than `width`.
    /// - `ko`: joins a Latin letter, digit, or closing quote / bracket to a directly following Hangul syllable with U+2060 when
    ///   the protected unbreakable segment (such as "Mac에") fits in `width`.
    /// - Every other language: `text` unchanged.
    static func displayText(_ text: String, font: NSFont, width: CGFloat? = nil, language: FlayerL10n.Language = FlayerL10n.current) -> String {
        guard !text.isEmpty, let width, width.isFinite, width > 0 else { return text }
        switch language {
        case .ja:
            let plain = titleBreak(text, font: font, width: width, language: language)
            if plain.lines >= 4 { return text }
            // The joined variant may not add a line: full joining, then only katakana and kanji runs, then the plain text.
            for mode in [JapaneseJoinMode.full, .katakanaAndKanji] {
                let joined = japaneseJoined(text, font: font, width: width, mode: mode)
                if joined == text { return text }
                if titleBreak(joined, font: font, width: width, language: language).lines <= plain.lines { return joined }
            }
            return text
        case .ko:
            return koreanJoined(text, font: font, width: width)
        default:
            return text
        }
    }

    /// All distinct display strings `displayText(text, font: font, width: w, language: language)` can produce across all widths,
    /// starting with plain `text` at index 0 (used for unmeasured widths and paragraph fallback).
    static func displayVariants(_ text: String, font: NSFont, language: FlayerL10n.Language) -> [String] {
        guard text.count > 1 else { return [text] }
        let thresholds: [CGFloat]
        switch language {
        case .ja:
            thresholds = japaneseRunThresholds(text, font: font)
        case .ko:
            thresholds = koreanSegmentThresholds(text, font: font)
        default:
            return [text]
        }
        guard !thresholds.isEmpty else { return [text] }
        var variants: [String] = [text]
        for threshold in thresholds {
            let candidate: String
            switch language {
            case .ja:
                for mode in [JapaneseJoinMode.full, .katakanaAndKanji] {
                    let joined = japaneseJoined(text, font: font, width: threshold, mode: mode)
                    if !variants.contains(joined) { variants.append(joined) }
                }
                continue
            case .ko: candidate = koreanJoined(text, font: font, width: threshold)
            default: candidate = text
            }
            if !variants.contains(candidate) {
                variants.append(candidate)
            }
        }
        return variants
    }

    /// Accessibility label override when display-time word joiners changed `original`; nil when `shown == original`.
    static func accessibleLabel(shown: String, original: String) -> String? {
        shown == original ? nil : original
    }

    private enum JapaneseRunKind: Equatable { case other, hiragana, katakana, kanji, prolonged }

    private static func rawJapaneseKind(_ character: Character) -> JapaneseRunKind {
        guard let base = graphemeBase(character) else { return .other }
        if isProlongedOrRepeatKana(base) { return .prolonged }
        if isHiragana(base) { return .hiragana }
        if isKatakana(base) { return .katakana }
        if isKanji(base) { return .kanji }
        return .other
    }

    private static func resolvedJapaneseKinds(_ characters: [Character]) -> [JapaneseRunKind] {
        let raw = characters.map(rawJapaneseKind)
        var resolved = raw
        for i in characters.indices where raw[i] == .prolonged {
            if i > 0, (resolved[i - 1] == .hiragana || resolved[i - 1] == .katakana) {
                resolved[i] = resolved[i - 1]
            } else {
                var nextKana: JapaneseRunKind = .katakana
                for j in (i + 1)..<characters.count {
                    if raw[j] == .prolonged { continue }
                    if raw[j] == .hiragana { nextKana = .hiragana }
                    break
                }
                resolved[i] = nextKana
            }
        }
        return resolved
    }

    /// Which runs `japaneseJoined` protects: every run with its okurigana and attached script boundaries (`full`), or only the
    /// katakana runs and the kanji runs, hiragana breakable (`katakanaAndKanji`, the retry when `full` adds a line).
    enum JapaneseJoinMode { case full, katakanaAndKanji }

    /// Whether any line break between consecutive `lines` falls inside a kanji run or a katakana run (次 | 回, ダウン | ロード).
    static func japaneseBreaksInsideRun(_ lines: [String]) -> Bool {
        guard lines.count > 1 else { return false }
        var characters: [Character] = []
        var boundaries: [Int] = []
        for line in lines {
            characters.append(contentsOf: line)
            boundaries.append(characters.count)
        }
        let kinds = resolvedJapaneseKinds(characters)
        for boundary in boundaries.dropLast() where boundary > 0 && boundary < characters.count {
            let kind = kinds[boundary]
            if (kind == .kanji || kind == .katakana) && kinds[boundary - 1] == kind { return true }
        }
        return false
    }

    private static func isLatinWordCharacter(_ character: Character) -> Bool {
        guard let base = graphemeBase(character), base.isASCII || base.value >= 0xC0 else { return false }
        return character.isLetter || character.isNumber
    }

    /// Whether no break is allowed between `characters[index]` and `characters[index + 1]` in `full` mode, both being script
    /// characters of different kinds (or a Latin letter / digit next to one). Allowed breaks: after a hiragana run (before a
    /// kanji, katakana or Latin run), and between a katakana run and a kanji run; so a kanji is never cut from the hiragana
    /// that follows it (控/えめ, 開/く, 入/れる), and neither is a katakana or Latin run from a following hiragana.
    private static func joinsAcrossScriptBoundary(_ left: JapaneseRunKind, _ leftLatin: Bool, _ right: JapaneseRunKind, _ rightLatin: Bool) -> Bool {
        let leftScript = left != .other || leftLatin
        let rightScript = right != .other || rightLatin
        guard leftScript, rightScript, left != right || (left == .other) else { return false }
        if left == .hiragana { return false }
        if left == .katakana && right == .kanji { return false }
        return true
    }

    /// The groups of consecutive characters (as index ranges) kept together in `mode`, and the plain script runs inside them.
    private static func japaneseUnits(_ characters: [Character], mode: JapaneseJoinMode) -> (units: [Range<Int>], runs: [Range<Int>]) {
        let kinds = resolvedJapaneseKinds(characters)
        var runs: [Range<Int>] = []
        var index = 0
        while index < characters.count {
            let kind = kinds[index]
            guard kind != .other else { index += 1; continue }
            var end = index + 1
            while end < characters.count, kinds[end] == kind { end += 1 }
            runs.append(index..<end)
            index = end
        }
        guard mode == .full else {
            return (runs.filter { kinds[$0.lowerBound] == .katakana || kinds[$0.lowerBound] == .kanji }, runs)
        }
        var units: [Range<Int>] = []
        index = 0
        while index < characters.count {
            let latin = kinds[index] == .other && isLatinWordCharacter(characters[index])
            guard kinds[index] != .other || latin else { index += 1; continue }
            var end = index + 1
            while end < characters.count {
                let nextLatin = kinds[end] == .other && isLatinWordCharacter(characters[end])
                let prevLatin = kinds[end - 1] == .other && isLatinWordCharacter(characters[end - 1])
                if kinds[end] == kinds[end - 1] && (kinds[end] != .other || (prevLatin && nextLatin)) { end += 1; continue }
                if joinsAcrossScriptBoundary(kinds[end - 1], prevLatin, kinds[end], nextLatin) { end += 1; continue }
                break
            }
            if end - index >= 2 { units.append(index..<end) }
            index = end
        }
        return (units, runs)
    }

    private static func japaneseRunThresholds(_ text: String, font: NSFont) -> [CGFloat] {
        let characters = Array(text)
        guard characters.count > 1 else { return [] }
        var widths = Set<CGFloat>()
        let full = japaneseUnits(characters, mode: .full)
        for range in full.units + full.runs where range.count >= 2 {
            widths.insert(textWidth(String(characters[range]), font: font))
        }
        return widths.sorted()
    }

    private static func japaneseJoined(_ text: String, font: NSFont, width: CGFloat, mode: JapaneseJoinMode = .full) -> String {
        let characters = Array(text)
        guard characters.count > 1 else { return text }
        let parts = japaneseUnits(characters, mode: mode)
        var joinedRanges: [Range<Int>] = []
        for unit in parts.units where unit.count >= 2 {
            if textWidth(String(characters[unit]), font: font) <= width {
                joinedRanges.append(unit)
            } else {
                // A unit that cannot fit on a line falls back to its own script runs (okurigana then break like plain text).
                for run in parts.runs where run.count >= 2 && unit.contains(run.lowerBound) && run.upperBound <= unit.upperBound
                    && textWidth(String(characters[run]), font: font) <= width {
                    joinedRanges.append(run)
                }
            }
        }
        var joinAfter = Set<Int>()
        for range in joinedRanges { for i in range.lowerBound..<(range.upperBound - 1) { joinAfter.insert(i) } }
        var result = ""
        result.reserveCapacity(text.count * 2)
        for (i, ch) in characters.enumerated() {
            result.append(ch)
            if joinAfter.contains(i) { result.append(wordJoiner) }
        }
        return result
    }

    private static func isOpeningNoBreakAfter(_ character: Character) -> Bool {
        guard let base = graphemeBase(character) else { return false }
        let cat = base.properties.generalCategory
        return cat == .openPunctuation || cat == .initialPunctuation
    }

    private static func isClosingNoBreakBefore(_ character: Character) -> Bool {
        guard let base = graphemeBase(character) else { return false }
        let cat = base.properties.generalCategory
        if cat == .closePunctuation || cat == .finalPunctuation { return true }
        switch base.value {
        case 0x0021, 0x0022, 0x0027, 0x002C, 0x002E, 0x003A, 0x003B, 0x003F,
             0x3001, 0x3002, 0x301E, 0x301F,
             0xFF01, 0xFF02, 0xFF07, 0xFF0C, 0xFF0E, 0xFF1A, 0xFF1B, 0xFF1F:
            return true
        default:
            return false
        }
    }

    /// The unbreakable segment created when joining `characters[index - 1]` to `characters[index]` (for example `"Mac에"` in
    /// `"Mac에서."`, `"Models에"` in `"Support/Flayer/Models에"`, `"기”로"` in `"“프리셋 불러오기”로"`).
    static func koreanProtectedSegment(_ characters: [Character], joinBefore index: Int) -> String {
        var start = index - 1
        while start > 0 {
            let left = characters[start - 1]
            let right = characters[start]
            if left.isWhitespace || left.isNewline { break }
            if left == "/" || left == "\\" { break }
            if isBreakingHyphen(characters, at: start - 1) { break }
            if isOpeningNoBreakAfter(left) { start -= 1; continue }
            if isClosingNoBreakBefore(right) { start -= 1; continue }
            if isCJK(left) || isHangulGrapheme(left) { break }
            start -= 1
        }
        var end = index + 1
        while end < characters.count, isClosingNoBreakBefore(characters[end]) {
            end += 1
        }
        return String(characters[start..<end])
    }

    private static func koreanSegmentThresholds(_ text: String, font: NSFont) -> [CGFloat] {
        let characters = Array(text)
        guard characters.count > 1 else { return [] }
        var widths = Set<CGFloat>()
        for i in 1..<characters.count {
            let beforePrev = i >= 2 ? characters[i - 2] : nil
            if isKoreanParticleStem(characters[i - 1], beforePrevious: beforePrev),
               isHangulGrapheme(characters[i]) {
                let segment = koreanProtectedSegment(characters, joinBefore: i)
                widths.insert(textWidth(segment, font: font))
            }
        }
        return widths.sorted()
    }

    private static func koreanJoined(_ text: String, font: NSFont, width: CGFloat) -> String {
        let characters = Array(text)
        guard characters.count > 1 else { return text }
        var result = String(characters[0])
        result.reserveCapacity(text.count + 8)
        for i in 1..<characters.count {
            let beforePrev = i >= 2 ? characters[i - 2] : nil
            if isKoreanParticleStem(characters[i - 1], beforePrevious: beforePrev),
               isHangulGrapheme(characters[i]) {
                let segment = koreanProtectedSegment(characters, joinBefore: i)
                if textWidth(segment, font: font) <= width {
                    result.append(wordJoiner)
                }
            }
            result.append(characters[i])
        }
        return result
    }

    /// Widest piece of `text` that must not be broken, keeping runs explicitly joined with U+2060 together.
    static func widestJoinedPiece(in text: String, font: NSFont) -> CGFloat {
        guard text.contains(wordJoiner) else { return widestUnbreakable(in: text, font: font) }
        var widest: CGFloat = 0
        for word in text.split(whereSeparator: { $0.isWhitespace }) {
            let chars = Array(word)
            var run = ""
            func flush() {
                if !run.isEmpty {
                    widest = max(widest, textWidth(run, font: font))
                    run = ""
                }
            }
            var i = 0
            while i < chars.count {
                let ch = chars[i]
                if ch == wordJoiner { i += 1; continue }
                let joinedPrev = i > 0 && chars[i - 1] == wordJoiner
                let joinedNext = i + 1 < chars.count && chars[i + 1] == wordJoiner
                if isCJK(ch) && !joinedPrev && !joinedNext {
                    flush()
                    widest = max(widest, textWidth(String(ch), font: font))
                } else {
                    if isCJK(ch) && !joinedPrev { flush() }
                    run.append(ch)
                    if isCJK(ch) && !joinedNext { flush() }
                }
                i += 1
            }
            flush()
        }
        return widest
    }

    /// How a text breaks into lines at a width: the number of lines and what the last one holds.
    struct TitleBreak: Equatable {
        var lines: Int
        /// Whitespace-separated words on the last line.
        var lastLineWords: Int
        /// Visible characters on the last line.
        var lastLineCharacters: Int
        /// True when the previous line ends with a number whose unit fell onto the start of a two-word last line ("… 120 / MB disponibles.").
        var detachedUnit: Bool = false
    }

    /// Whether `character` counts as a visible glyph (not whitespace, newline or a zero-width joiner).
    static func isVisibleCharacter(_ character: Character) -> Bool {
        !character.isWhitespace && !character.isNewline && character != wordJoiner && character != "\u{FEFF}"
    }

    /// The line breaks of `text` in a column `width` wide, measured the way the system typesetter breaks them.
    static func titleBreak(_ text: String, font: NSFont, width: CGFloat, language: FlayerL10n.Language = FlayerL10n.current) -> TitleBreak {
        let visibleCount = { (s: String) in s.filter(isVisibleCharacter).count }
        guard !text.isEmpty, width > 0 else {
            return TitleBreak(lines: text.isEmpty ? 0 : 1, lastLineWords: text.isEmpty ? 0 : 1, lastLineCharacters: visibleCount(text))
        }
        let attributed = NSAttributedString(string: text, attributes: [.font: font])
        let typesetter = CTTypesetterCreateWithAttributedString(attributed)
        let length = attributed.length, string = attributed.string as NSString
        var start = 0, lines = 0, previous = NSRange(location: 0, length: 0), last = NSRange(location: 0, length: 0)
        while start < length {
            let count = max(CTTypesetterSuggestLineBreak(typesetter, start, Double(width)), 1)
            previous = last
            last = NSRange(location: start, length: min(count, length - start))
            start += count
            lines += 1
        }
        let line = string.substring(with: last)
        let parts = line.split(whereSeparator: { $0.isWhitespace || $0.isNewline })
        let words = parts.count
        var detached = false
        if language != .zhHans, lines > 1, words == 2, let firstWord = parts.first {
            let unitChars = firstWord.filter(isVisibleCharacter)
            let prevLine = string.substring(with: previous).trimmingCharacters(in: .whitespacesAndNewlines)
            if (1...4).contains(unitChars.count),
               unitChars.allSatisfy({ $0.isASCII && $0.isLetter }),
               let tail = prevLine.filter(isVisibleCharacter).last, tail.isNumber {
                detached = true
            }
        }
        return TitleBreak(lines: lines, lastLineWords: words, lastLineCharacters: visibleCount(line), detachedUnit: detached)
    }

    /// A last line that holds a single word of a text that has more (a text without spaces, CJK, is judged by its characters: at
    /// most `FlayerLineBreaks.orphanLimit`).
    static func isLoneLastWord(_ text: String, _ result: TitleBreak) -> Bool {
        if result.lines > 1 && result.detachedUnit { return true }
        guard result.lines > 1, result.lastLineWords <= 1 else { return false }
        let hasSeveralWords = text.split(whereSeparator: { $0.isWhitespace || $0.isNewline }).count > 1
        return hasSeveralWords || result.lastLineCharacters <= FlayerLineBreaks.orphanLimit
    }

    /// The width to set a title in, or `nil` when the title needs no help: at `available` points it ends with a single word on its
    /// last line, and a slightly narrower column with the same number of lines moves a second word down to it (a balanced break).
    /// The widest such column is taken, so the title changes as little as possible. `nil` too when no narrower column avoids the
    /// lone word without adding a line or breaking a word (two words that each need a line).
    static func balancedTitleWidth(_ text: String, font: NSFont, available: CGFloat) -> CGFloat? {
        guard available.isFinite, available > 0 else { return nil }
        let natural = titleBreak(text, font: font, width: available)
        guard isLoneLastWord(text, natural) else { return nil }
        var width = available
        // Never narrower than half the offer and never so narrow that a word has to be broken inside itself.
        let floor = max(available * 0.5, ceil(widestJoinedPiece(in: text, font: font)))
        while width - 2 >= floor {
            width -= 2
            let result = titleBreak(text, font: font, width: width)
            if result.lines > natural.lines { return nil }
            if !isLoneLastWord(text, result) { return width }
        }
        return nil
    }
}

/// Lays out the display variant matching the current proposal in the balanced column of `FlayerFit.balancedTitleWidth` when its
/// last line would be a lone word, and at the width it is offered otherwise. Pure `Sendable` layout with no stored callbacks or
/// main-queue hops; unmeasured widths use the plain-text variant (T3).
struct FlayerBalancedTextLayout: Layout, Sendable {
    let text: String
    let variants: [String]
    let style: FlayerTextStyle
    let scale: CGFloat
    let language: FlayerL10n.Language
    var leading = false

    private func chosenVariant(for proposal: ProposedViewSize, font: NSFont) -> (index: Int, text: String) {
        guard variants.count > 1,
              let width = proposal.width, width.isFinite, width > 0 else {
            return (0, text)
        }
        let shown = FlayerFit.displayText(text, font: font, width: width, language: language)
        let index = variants.firstIndex(of: shown) ?? 0
        return (index, variants[index])
    }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        guard !subviews.isEmpty else { return .zero }
        let font = FlayerFit.nsFont(style, scale: scale)
        let chosen = chosenVariant(for: proposal, font: font)
        let subview = subviews[min(chosen.index, subviews.count - 1)]
        guard let offered = proposal.width, offered.isFinite, offered > 0,
              let width = FlayerFit.balancedTitleWidth(chosen.text, font: font, available: offered) else {
            return subview.sizeThatFits(proposal)
        }
        return CGSize(width: width, height: subview.sizeThatFits(ProposedViewSize(width: width, height: proposal.height)).height)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        guard !subviews.isEmpty else { return }
        let font = FlayerFit.nsFont(style, scale: scale)
        let chosen = chosenVariant(for: proposal, font: font)
        let activeIndex = min(chosen.index, subviews.count - 1)
        let width: CGFloat
        if let offered = proposal.width, offered.isFinite, offered > 0,
           let balanced = FlayerFit.balancedTitleWidth(chosen.text, font: font, available: offered) {
            width = balanced
        } else {
            width = bounds.width
        }
        let placed = ProposedViewSize(width: width, height: bounds.height)
        for (index, subview) in subviews.enumerated() {
            if index == activeIndex {
                if leading {
                    subview.place(at: CGPoint(x: bounds.minX, y: bounds.minY), anchor: .topLeading, proposal: placed)
                } else {
                    subview.place(at: CGPoint(x: bounds.midX, y: bounds.minY), anchor: .top, proposal: placed)
                }
            } else {
                subview.place(at: bounds.origin, anchor: .topLeading, proposal: .zero)
            }
        }
    }
}

/// Chooses the Japanese / Korean display-text variant matching the current proposal in sizing and placement, falling back to plain
/// text for unmeasured widths. Pure `Sendable` layout with no stored callbacks or main-queue hops (T3).
struct FlayerShortTextLayout: Layout, Sendable {
    let text: String
    let variants: [String]
    let style: FlayerTextStyle
    let scale: CGFloat
    let language: FlayerL10n.Language

    private func chosenIndex(for proposal: ProposedViewSize) -> Int {
        guard variants.count > 1,
              let width = proposal.width, width.isFinite, width > 0 else {
            return 0
        }
        let font = FlayerFit.nsFont(style, scale: scale)
        let shown = FlayerFit.displayText(text, font: font, width: width, language: language)
        return variants.firstIndex(of: shown) ?? 0
    }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        guard !subviews.isEmpty else { return .zero }
        let active = min(chosenIndex(for: proposal), subviews.count - 1)
        return subviews[active].sizeThatFits(proposal)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        guard !subviews.isEmpty else { return }
        let active = min(chosenIndex(for: proposal), subviews.count - 1)
        let placed = ProposedViewSize(bounds.size)
        for (index, subview) in subviews.enumerated() {
            if index == active {
                subview.place(at: bounds.origin, anchor: .topLeading, proposal: placed)
            } else {
                subview.place(at: bounds.origin, anchor: .topLeading, proposal: .zero)
            }
        }
    }
}

/// Bounded main-actor cache of the display variants of a text per (text, style, text scale, language), so body evaluations do
/// not measure every script run again (the same idea as `PlaybackInfoHUD.HUDLayoutMemo`). Oldest entries leave first.
@MainActor final class FlayerDisplayVariantCache {
    static let shared = FlayerDisplayVariantCache()
    static let capacity = 128
    private struct Key: Hashable {
        let text: String
        let style: FlayerTextStyle
        let scaleBits: UInt64
        let language: FlayerL10n.Language
    }
    private var storage: [Key: [String]] = [:]
    private var order: [Key] = []
    private(set) var measurements = 0

    func variants(_ text: String, style: FlayerTextStyle, scale: CGFloat, language: FlayerL10n.Language) -> [String] {
        let key = Key(text: text, style: style, scaleBits: Double(scale).bitPattern, language: language)
        if let hit = storage[key] { return hit }
        measurements += 1
        let result = FlayerFit.displayVariants(text, font: FlayerFit.nsFont(style, scale: scale), language: language)
        storage[key] = result
        order.append(key)
        if order.count > Self.capacity { storage[order.removeFirst()] = nil }
        return result
    }

    var count: Int { storage.count }
}

private struct FlayerDisplayAccessibility: ViewModifier {
    let active: Bool
    let label: String

    func body(content: Content) -> some View {
        if active {
            content
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(label)
        } else {
            content
        }
    }
}

/// A title (a card title, an empty state's heading) that never ends with a single word alone on its last line when a balanced break
/// avoids it (E4, as D15 does for descriptions), and in Japanese and Korean applies the word and particle joiners of T-S7 / T-C17
/// while keeping the original text as the accessibility label. Simplified Chinese keeps its line breaks (G8). Colour and alignment
/// are the caller's, as for `Text`:
///
///     FlayerBalancedTitle(text: title, style: .cardTitle, leading: true).foregroundStyle(FlayerPalette.textPrimary)
struct FlayerBalancedTitle: View {
    let text: String
    var style: FlayerTextStyle = .cardTitle
    var leading = false
    @Environment(\.flayerTextScale) private var textScale

    var body: some View {
        let language = FlayerL10n.current
        if language == .zhHans {
            Text(text).flayerFont(style)
        } else {
            let font = FlayerFit.nsFont(style, scale: textScale)
            let variants = FlayerDisplayVariantCache.shared.variants(text, style: style, scale: textScale, language: language)
            FlayerBalancedTextLayout(text: text, variants: variants, style: style, scale: textScale,
                                     language: language, leading: leading) {
                if variants.count == 1 {
                    Text(text).flayerFont(style)
                } else {
                    ForEach(Array(variants.enumerated()), id: \.offset) { _, variant in
                        Text(variant).flayerFont(style).accessibilityHidden(true)
                    }
                }
            }
            .modifier(FlayerDisplayAccessibility(active: variants.count > 1, label: text))
        }
    }
}

/// Short multi-line text (dialog titles, toggle titles and captions, card captions, notices, empty-list prompts) that protects
/// Japanese script runs up to three lines (T-S7, T4) and keeps Korean particles attached to a preceding Latin word, number or
/// closing mark (T-C17, T5), while acting as a strict no-op outside `ja` and `ko` and keeping the original accessibility label.
struct FlayerShortText: View {
    let text: String
    var style: FlayerTextStyle
    var relativeScale: CGFloat = 1
    @Environment(\.flayerTextScale) private var textScale

    var body: some View {
        let language = FlayerL10n.current
        if language == .ja || language == .ko {
            let effectiveScale = textScale * relativeScale
            let font = FlayerFit.nsFont(style, scale: effectiveScale)
            let variants = FlayerDisplayVariantCache.shared.variants(text, style: style, scale: effectiveScale, language: language)
            FlayerShortTextLayout(text: text, variants: variants, style: style, scale: effectiveScale, language: language) {
                if variants.count == 1 {
                    styledText(text)
                } else {
                    ForEach(Array(variants.enumerated()), id: \.offset) { _, variant in
                        styledText(variant).accessibilityHidden(true)
                    }
                }
            }
            .modifier(FlayerDisplayAccessibility(active: variants.count > 1, label: text))
        } else {
            styledText(text)
        }
    }

    @ViewBuilder
    private func styledText(_ value: String) -> some View {
        if relativeScale == 1 {
            Text(value).flayerFont(style)
        } else {
            Text(value).font(style.spec.font(scale: textScale * relativeScale))
        }
    }
}
