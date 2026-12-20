import SwiftUI

/// The button of the settings window, the accounts pane and the utility panels: the compact capsule of the button family.
/// It reads like the system `Button` at the call site (a title, an optional role, a trailing action) and follows
/// `.disabled(_:)` from the environment, so that a disabled one is drawn as the quiet disabled capsule.
struct SettingsButton: View {
    let title: String
    var role: ButtonRole? = nil
    var prominent = false
    var isDefault = false
    var isCancel = false
    /// See `FlayerPillButton.minWidth`.
    var minWidth: CGFloat? = nil
    let action: () -> Void
    @Environment(\.isEnabled) private var environmentEnabled

    init(_ title: String, role: ButtonRole? = nil, prominent: Bool = false, isDefault: Bool = false, isCancel: Bool = false,
         minWidth: CGFloat? = nil, action: @escaping () -> Void) {
        self.title = title; self.role = role; self.prominent = prominent; self.isDefault = isDefault; self.isCancel = isCancel
        self.minWidth = minWidth; self.action = action
    }

    /// The capsule style a role and prominence stand for.
    static func style(role: ButtonRole?, prominent: Bool) -> FlayerPillButton.Style {
        if role == .destructive { return .destructive }
        return prominent ? .prominent : .secondary
    }

    var body: some View {
        FlayerPillButton(title: title, style: Self.style(role: role, prominent: prominent), size: .compact,
                         isEnabled: environmentEnabled, isDefault: isDefault, isCancel: isCancel, minWidth: minWidth, action: action)
    }
}

private struct UtilityPanelBodyHeightKey: EnvironmentKey {
    static let defaultValue: CGFloat? = nil
}

extension EnvironmentValues {
    /// Available height of a utility panel below its title block (nil while measuring unconstrained fitting height).
    var utilityPanelBodyHeight: CGFloat? {
        get { self[UtilityPanelBodyHeightKey.self] }
        set { self[UtilityPanelBodyHeightKey.self] = newValue }
    }
}

/// The content of a utility window: the recipe of a settings pane. The title in `sectionTitle`, the grouped form, and the status
/// notice (with a spinner while something runs) as the last row of that form, so that it sits right under the last group, scrolls
/// with the content when the window is shorter, and never covers a form row or floats at the bottom of a tall window.
/// Panels that need progress and actions pinned at the bottom pass an optional `footer` outside the scrolling form.
struct UtilityPanelPage<Content: View, Footer: View>: View {
    let title: String
    var isBusy = false
    var status: String? = nil
    var titleInset: CGFloat = FlayerMetrics.settingsPaneInset
    @ViewBuilder let form: () -> Content
    @ViewBuilder let footer: () -> Footer

    @StateObject private var pageHeight = FlayerLocal<CGFloat>(0)
    @StateObject private var titleHeight = FlayerLocal<CGFloat>(0)

    init(title: String, isBusy: Bool = false, status: String? = nil, titleInset: CGFloat = FlayerMetrics.settingsPaneInset,
         @ViewBuilder form: @escaping () -> Content, @ViewBuilder footer: @escaping () -> Footer) {
        self.title = title
        self.isBusy = isBusy
        self.status = status
        self.titleInset = titleInset
        self.form = form
        self.footer = footer
    }

    private var hasFooter: Bool { Footer.self != EmptyView.self }

    /// Height below the title block once the page is laid out in a real window (at least 250 pt tall so `fittingHeight`'s 100-pt
    /// measurement host leaves the footer uncapped).
    private var bodyHeight: CGFloat? {
        guard hasFooter, pageHeight.value >= 250, titleHeight.value > 0 else { return nil }
        return max(pageHeight.value - titleHeight.value, 0)
    }

    var body: some View {
        let content = VStack(alignment: .leading, spacing: 0) {
            titleBlock
            Form {
                form()
                if isBusy || status != nil {
                    // A section without rows: only its footer, which the grouped form sets right under the last group.
                    Section {} footer: {
                        HStack(spacing: FlayerSpace.sm) {
                            if isBusy { ProgressView().controlSize(.small) }
                            if let status { FlayerInlineNotice(text: status) }
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                    }
                }
            }
            .formStyle(.grouped)
            .toggleStyle(SettingsSwitchToggleStyle())
            if hasFooter {
                footer()
                    .environment(\.utilityPanelBodyHeight, bodyHeight)
            }
        }
        if hasFooter {
            content
                .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { height in
                    if abs(pageHeight.value - height) > 0.5 { pageHeight.value = height }
                }
        } else {
            content
        }
    }

    @ViewBuilder private var titleBlock: some View {
        let block = Text(title)
            .flayerFont(.sectionTitle)
            .foregroundStyle(FlayerPalette.textPrimary)
            .accessibilityAddTraits(.isHeader)
            .flayerLayoutProbe("utility.title")
            .padding(.horizontal, titleInset)
            .padding(.top, FlayerMetrics.settingsPaneTitleTop)
            .padding(.bottom, FlayerMetrics.settingsPaneTitleBottom)
        if hasFooter {
            block
                .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { height in
                    if abs(titleHeight.value - height) > 0.5 { titleHeight.value = height }
                }
        } else {
            block
        }
    }
}

extension UtilityPanelPage where Footer == EmptyView {
    init(title: String, isBusy: Bool = false, status: String? = nil, titleInset: CGFloat = FlayerMetrics.settingsPaneInset,
         @ViewBuilder form: @escaping () -> Content) {
        self.init(title: title, isBusy: isBusy, status: status, titleInset: titleInset, form: form, footer: { EmptyView() })
    }
}

/// The switch row of every settings form: the native grouped-form switch row with a guaranteed distance between the end of the
/// label and the switch. The system row leaves about nine points there, and in a band of window widths a long label then ends so
/// close to the switch that the two read as one object. The label here carries `reserve` of trailing padding, so the label's
/// wrapping width ends `FlayerSpace.lg` before the switch (the native distance plus the reserve) and the label wraps one word
/// earlier instead. The row stays the native one: the same `Toggle` with `.switch`, one accessibility element labelled with
/// the label text, the switch the only click target and the only focus stop. Applied once on each settings form; the explicit
/// `.checkbox` style of the key-bindings filter and of the dialogs is unaffected.
struct SettingsSwitchToggleStyle: ToggleStyle {
    /// `FlayerSpace.lg` minus the native label-to-switch distance of the grouped form (about 9 pt, which `FlayerSpace.sm` tops up).
    static let reserve: CGFloat = FlayerSpace.sm

    func makeBody(configuration: Configuration) -> some View {
        Toggle(isOn: configuration.$isOn) {
            configuration.label.flayerDisabledLabel().padding(.trailing, Self.reserve)
        }
        .toggleStyle(.switch)
    }
}

/// A labelled field inside a grouped form row: the system label on the left, the shared compact field on the right, its
/// placeholder aligned to the left of the field.
struct UtilityFieldRow: View {
    let label: String
    let placeholder: String
    @Binding var text: String
    var isSecure = false
    /// Fixed field width (an episode number); nil lets the field take the row.
    var fieldWidth: CGFloat? = nil
    /// A button that sits right of the field (save, search).
    var trailing: AnyView? = nil

    var body: some View {
        HStack(spacing: FlayerSpace.md) {
            Text(label)
                .frame(width: FlayerMetrics.utilityLabelColumn, alignment: .leading)
            // Inside a form the field must not show its title as a second label, nor right-align its text.
            FlayerField(placeholder: placeholder, text: $text, isSecure: isSecure, minHeight: FlayerMetrics.compactFieldHeight)
                .labelsHidden()
                .multilineTextAlignment(.leading)
                .frame(width: fieldWidth)
                .frame(maxWidth: fieldWidth == nil ? .infinity : nil)
            if fieldWidth != nil { Spacer(minLength: 0) }
            if let trailing { trailing }
        }
    }
}

// MARK: - Rows that never squeeze their control (P12, G1, G5)

/// An explicit trailing cluster avoids the grouped form's own label/value split.
/// Only the readout may wrap (a saved key); an action or a native stepper never shrinks.
struct SettingsValueControlRow<Title: View, Readout: View, Control: View>: View {
    @ViewBuilder let title: () -> Title
    @ViewBuilder let readout: () -> Readout
    @ViewBuilder let control: () -> Control

    var body: some View {
        HStack(spacing: FlayerSpace.sm) {
            title()
            Spacer(minLength: 0)
            readout()
            control().fixedSize()
        }
    }
}

/// The visible title and number are spoken by the native adjustable element, not again
/// as static text. The info button, when present, remains independently accessible.
struct SettingsStepperRow<Value: Strideable>: View {
    let title: String
    var help: String? = nil
    let value: Binding<Value>
    let range: ClosedRange<Value>
    let step: Value.Stride
    let displayValue: String

    var body: some View {
        SettingsValueControlRow {
            HStack(alignment: .firstTextBaseline, spacing: FlayerSpace.xs) {
                Text(title).flayerDisabledLabel().accessibilityHidden(true)
                if let help { SettingsHelpButton([help]).layoutPriority(1) }
            }
            .fixedSize(horizontal: false, vertical: true)
        } readout: {
            Text(verbatim: displayValue)
                .monospacedDigit()
                .foregroundStyle(FlayerPalette.textSecondary)
                .fixedSize()
                .accessibilityHidden(true)
        } control: {
            Stepper(title, value: value, in: range, step: step)
                .labelsHidden()
                .accessibilityLabel(title)
                .accessibilityValue(displayValue)
        }
    }
}

enum SettingsPickerMetrics {
    /// Default label-to-picker gap (`FlayerSpace.md`), preserving the stacking threshold of standard picker rows.
    static let defaultInlineGap: CGFloat = FlayerSpace.md
    /// Extra allowance for the Playback similar-files row, whose long values hit the native grouped form's trailing-column cap before `defaultInlineGap` (S-S3).
    static let wideValueInlineGap: CGFloat = 56
}

/// A pop-up choice inside a grouped form (D16). The label on the left and the system pop-up trailing on the same row, as before;
/// when the label and the widest value do not fit on one row, the label goes on its own line and the full-width pop-up capsule
/// (the pop-up form of D3) under it, so that the current value is never cut. Only the two forms of the order of D2 that apply to a
/// pop-up: the segmented step does not exist here, because these rows were pop-ups in the source language.
///
/// `title` is the accessibility label of the pop-up; a row with a richer label (an info button) passes it as `rowLabel`.
struct SettingsPickerRow<Value: Hashable, Label: View>: View {
    let label: String
    @Binding var selection: Value
    let items: [(Value, String)]
    var inlineGap: CGFloat = SettingsPickerMetrics.defaultInlineGap
    @ViewBuilder var rowLabel: Label

    init(label: String, selection: Binding<Value>, items: [(Value, String)],
         inlineGap: CGFloat = SettingsPickerMetrics.defaultInlineGap,
         @ViewBuilder rowLabel: () -> Label) {
        self.label = label
        self._selection = selection
        self.items = items
        self.inlineGap = inlineGap
        self.rowLabel = rowLabel()
    }

    private var styledLabel: some View { rowLabel.flayerDisabledLabel() }

    var body: some View {
        // On the row the native labelled pop-up of the form (the source language's row, pixel for pixel); `measured` is its width.
        FlayerArrangedRow(measuresInline: true) {
            Picker(selection: $selection) {
                ForEach(Array(items.enumerated()), id: \.offset) { _, item in Text(verbatim: item.1).tag(item.0) }
            } label: { styledLabel }
        } narrowest: {
            measured
        } stacked: {
            VStack(alignment: .leading, spacing: FlayerSpace.xs) {
                styledLabel.fixedSize(horizontal: false, vertical: true)
                FlayerSegmentPopup(label: label, selection: $selection, items: items, form: .fullWidth)
            }
        }
    }

    /// What the row needs on one line: the label, the inline gap, and the pop-up at the width of its widest value.
    private var measured: some View {
        HStack(alignment: .center, spacing: inlineGap) {
            styledLabel.fixedSize(horizontal: true, vertical: false)
            Picker(label, selection: $selection) {
                ForEach(Array(items.enumerated()), id: \.offset) { _, item in Text(verbatim: item.1).tag(item.0) }
            }
            .labelsHidden().pickerStyle(.menu).fixedSize(horizontal: true, vertical: false)
        }
    }
}

/// A label and a choice among a few values in a grouped form, in the order of D2: the segmented control trailing on the label's
/// row; else a pop-up trailing on the row; else the label above and the full-width pop-up below. The first two are the system's
/// `LabeledContent` row (the row the source language has, pixel for pixel), the last one the capsule of D3.
///
/// `LabeledContent` puts its content under its label when the two do not fit, which is the form D2 rules out as a first choice, so
/// the step is decided here: hidden copies of the two on-the-row forms are measured against the width the row is given.
struct SettingsChoiceRow<Value: Hashable, Label: View>: View {
    let label: String
    @Binding var selection: Value
    let items: [(Value, String)]
    @ViewBuilder var rowLabel: Label
    @StateObject private var segmentedWidth = FlayerLocal<CGFloat>(0)
    @StateObject private var popupWidth = FlayerLocal<CGFloat>(0)

    /// The gap the form keeps between a label and its control.
    private static var gap: CGFloat { FlayerSpace.md }

    private var segmented: some View { FlayerFittingPicker(label: label, selection: $selection, items: items).segmented }

    private var popup: some View {
        Picker(label, selection: $selection) {
            ForEach(Array(items.enumerated()), id: \.offset) { _, item in Text(verbatim: item.1).tag(item.0) }
        }
        .labelsHidden().pickerStyle(.menu).fixedSize(horizontal: true, vertical: false)
    }

    private var styledLabel: some View { rowLabel.flayerDisabledLabel() }

    var body: some View {
        // `LabeledContent` takes any width and moves its content under its label when they do not fit, so `ViewThatFits` could not
        // tell the forms apart; each form therefore states the width it needs (the measured copy below) as its minimum.
        ViewThatFits(in: .horizontal) {
            LabeledContent { segmented } label: { styledLabel }.frame(minWidth: segmentedWidth.value)
            LabeledContent { popup } label: { styledLabel }.frame(minWidth: popupWidth.value)
            VStack(alignment: .leading, spacing: FlayerSpace.xs) {
                styledLabel.fixedSize(horizontal: false, vertical: true)
                FlayerSegmentPopup(label: label, selection: $selection, items: items, form: .fullWidth)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .background {
            VStack(spacing: 0) {
                copy(of: segmented, key: SettingsChoiceSegmentedWidthKey.self)
                copy(of: popup, key: SettingsChoicePopupWidthKey.self)
            }
            .frame(height: 0).clipped()
        }
        .onPreferenceChange(SettingsChoiceSegmentedWidthKey.self) { value in if segmentedWidth.value != value { segmentedWidth.value = value } }
        .onPreferenceChange(SettingsChoicePopupWidthKey.self) { value in if popupWidth.value != value { popupWidth.value = value } }
    }

    /// A hidden copy of the label and a control on one line, its width reported through `key`.
    private func copy<Control: View, K: PreferenceKey>(of control: Control, key: K.Type) -> some View where K.Value == CGFloat {
        HStack(spacing: Self.gap) { rowLabel.fixedSize(horizontal: true, vertical: false); control }
            .fixedSize(horizontal: true, vertical: false).hidden().accessibilityHidden(true)
            .background(GeometryReader { proxy in Color.clear.preference(key: key, value: proxy.size.width) })
            .frame(maxWidth: .infinity, alignment: .leading)
    }
}

private struct SettingsChoiceSegmentedWidthKey: PreferenceKey {
    static let defaultValue: CGFloat = 0
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) { value = max(value, nextValue()) }
}

private struct SettingsChoicePopupWidthKey: PreferenceKey {
    static let defaultValue: CGFloat = 0
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) { value = max(value, nextValue()) }
}

extension SettingsPickerRow where Label == Text {
    /// A row whose label is plain text.
    init(title: String, selection: Binding<Value>, items: [(Value, String)],
         inlineGap: CGFloat = SettingsPickerMetrics.defaultInlineGap) {
        self.init(label: title, selection: selection, items: items, inlineGap: inlineGap) { Text(title) }
    }
}

/// A text or secure field with its label inside a grouped form. Label and field sit side by side (the field at the trailing edge,
/// its text right-aligned like the system form row) when the field keeps at least the width it needs; otherwise the label goes on
/// its own line above a full-width field. The label therefore never squeezes the field out, and a long label wraps at word
/// boundaries on its own line.
struct SettingsFieldRow: View {
    let label: String
    @Binding var text: String
    var prompt: String? = nil
    var isSecure = false
    /// Lines of a multi-line field (the block list); nil is a single-line field.
    var lines: ClosedRange<Int>? = nil
    /// The other rows of the run that read as one column (this row included or not): they share one label column, so that their
    /// fields start at one x and have one width, and a placeholder longer than the minimum field makes the run's text leading.
    var column: [(label: String, prompt: String?)] = []
    /// Every field of the card is drawn with the outline of an input and its text at the leading edge, placeholder or not: a card of
    /// several inputs (the OpenAI-compatible service) where a placeholder read as a value beside a filled secure field was misleading.
    var outlined = false
    /// A control that belongs to the field and sits at its trailing edge (the model list's pop-up and refresh button).
    var accessory: AnyView? = nil
    /// The text is not a value the field accepts: the field is outlined in the warning colour (the source manager's address).
    var isInvalid = false

    /// The narrowest a field may get beside its label.
    static let minimumFieldWidth: CGFloat = 180
    /// The widest minimum: a longer placeholder moves the row to the stacked form instead of asking for more.
    static let maximumFieldWidth: CGFloat = 280

    /// The width the field needs beside its label: enough for a single-line placeholder up to a cap, else the default minimum.
    static func fieldMinimum(prompt: String?, multiline: Bool = false, font: NSFont = .systemFont(ofSize: NSFont.systemFontSize)) -> CGFloat {
        guard let prompt, !prompt.isEmpty, !multiline else { return minimumFieldWidth }
        let needed = ceil(FlayerFit.textWidth(prompt, font: font)) + FlayerSpace.lg
        return min(max(needed, minimumFieldWidth), maximumFieldWidth)
    }

    /// True when label and field fit side by side in `available` points (the decision the layout makes, for tests).
    static func fitsSideBySide(label: String, prompt: String?, multiline: Bool = false, available: CGFloat,
                               labelFont: NSFont = .systemFont(ofSize: NSFont.systemFontSize)) -> Bool {
        ceil(FlayerFit.textWidth(label, font: labelFont)) + FlayerSpace.md + fieldMinimum(prompt: prompt, multiline: multiline) <= available
    }

    /// The width of the shared label column of a run: the widest label of the run (this row's own when it stands alone). Not rounded
    /// up: the widest label then keeps its natural width and a run of equally wide labels (Chinese) does not move by a fraction of a point.
    static func labelColumnWidth(label: String, column: [(label: String, prompt: String?)],
                                 font: NSFont = .systemFont(ofSize: NSFont.systemFontSize)) -> CGFloat {
        ([label] + column.map(\.label)).map { FlayerFit.textWidth($0, font: font) }.max() ?? 0
    }

    /// True when a placeholder of the run needs more than the minimum field: the placeholders read as hints, so the fields of the
    /// run keep their text at the leading edge, where the hints of the rows start at one x.
    static func runTextIsLeading(prompts: [String?]) -> Bool {
        prompts.contains { prompt in fieldMinimum(prompt: prompt) > minimumFieldWidth }
    }

    /// Whether the side-by-side field is drawn with the outline of an empty field (for tests).
    /// An empty multi-line field is outlined beside its label in the eight languages that changed in round 2b; Simplified and
    /// Traditional Chinese keep the design form (no outline, the placeholder trailing-aligned on the label's row).
    static func isOutlinedSideBySide(prompt: String?, multiline: Bool, language: FlayerL10n.Language = FlayerL10n.current) -> Bool {
        prompt == nil || (multiline && language != .zhHans && language != .zhHant)
    }

    var body: some View {
        // Inside a `FlayerArrangementGroup` (the field rows of one card) the group decides (D5): one row that must stack stacks
        // them all, and they sit side by side only when every one of them fits. A row outside a group decides for itself.
        FlayerArrangedRow {
            sideBySide
        } narrowest: {
            sideBySide
        } stacked: {
            VStack(alignment: .leading, spacing: FlayerSpace.xs) {
                Text(label).flayerDisabledLabel().fixedSize(horizontal: false, vertical: true)
                // On its own line the field is drawn with an outline: an empty system form field has no visible extent.
                HStack(spacing: FlayerSpace.sm) {
                    field(alignment: .leading, outlined: true).frame(maxWidth: .infinity, alignment: .leading)
                    accessory
                }
            }
        }
    }

    /// The label, padded to the run's label column only when it is narrower than the column (a run of equally wide labels, as in
    /// Chinese, is laid out exactly as a row on its own).
    @ViewBuilder private var sharedColumnLabel: some View {
        let own = Text(label).flayerDisabledLabel().fixedSize(horizontal: true, vertical: false)
        let width = Self.labelColumnWidth(label: label, column: column)
        if width > FlayerFit.textWidth(label, font: .systemFont(ofSize: NSFont.systemFontSize)) + 0.5 {
            own.frame(minWidth: width, alignment: .leading)
        } else {
            own
        }
    }

    private var sideBySide: some View {
        HStack(alignment: .firstTextBaseline, spacing: FlayerSpace.md) {
            sharedColumnLabel
            // A field without a placeholder is empty and, in a grouped form, has no visible extent: it gets an outline. So does
            // a multi-line field (the block list): its placeholder reads as a hint beside the label, not as a field (D11).
            let multilineOutlined = Self.isOutlinedSideBySide(prompt: prompt, multiline: lines != nil)
            field(alignment: outlined || (lines != nil && multilineOutlined) || Self.runTextIsLeading(prompts: column.map(\.prompt)) ? .leading : .trailing,
                  outlined: outlined || multilineOutlined)
                .frame(minWidth: Self.fieldMinimum(prompt: prompt, multiline: lines != nil))
            accessory
        }
    }

    @ViewBuilder private func field(alignment: TextAlignment, outlined: Bool) -> some View {
        let promptText = prompt.map { Text(verbatim: $0) }
        Group {
            if isSecure {
                SecureField(label, text: $text, prompt: promptText)
            } else if let lines {
                TextField(label, text: $text, prompt: promptText, axis: .vertical).lineLimit(lines)
            } else {
                TextField(label, text: $text, prompt: promptText)
            }
        }
        .labelsHidden()
        .multilineTextAlignment(alignment)
        .modifier(OutlinedFieldStyle(outlined: outlined || isInvalid))
        .overlay {
            if isInvalid { RoundedRectangle(cornerRadius: FlayerRadius.control, style: .continuous).stroke(FlayerPalette.warning, lineWidth: 1.5).allowsHitTesting(false) }
        }
    }
}

private struct OutlinedFieldStyle: ViewModifier {
    let outlined: Bool
    @ViewBuilder func body(content: Content) -> some View {
        if outlined { content.textFieldStyle(.roundedBorder) } else { content }
    }
}

/// The glossary's add row: two fields (their titles as placeholders) and the add button in one line when each field has room for
/// its placeholder, otherwise the fields on their own lines with the button under them at the trailing edge.
struct SettingsGlossaryAddRow: View {
    @Binding var source: String
    @Binding var target: String
    let add: () -> Void

    var body: some View {
        let sourceTitle = FL("原文术语"), targetTitle = FL("固定译法")
        ViewThatFits(in: .horizontal) {
            HStack(spacing: FlayerSpace.sm) {
                field(sourceTitle, $source).frame(minWidth: SettingsFieldRow.fieldMinimum(prompt: sourceTitle) - FlayerSpace.lg * 2)
                field(targetTitle, $target).frame(minWidth: SettingsFieldRow.fieldMinimum(prompt: targetTitle) - FlayerSpace.lg * 2)
                SettingsButton(FL("添加"), action: add).fixedSize()
            }
            VStack(alignment: .leading, spacing: FlayerSpace.xs) {
                field(sourceTitle, $source)
                field(targetTitle, $target)
                SettingsButton(FL("添加"), action: add).fixedSize().frame(maxWidth: .infinity, alignment: .trailing)
            }
        }
    }

    private func field(_ title: String, _ text: Binding<String>) -> some View {
        // D11: an empty field in a grouped form has no visible extent, so it is outlined like the other empty fields of the
        // settings, with the standard placeholder colour.
        TextField(title, text: text, prompt: Text(verbatim: title).foregroundStyle(FlayerPalette.textTertiary))
            .labelsHidden().textFieldStyle(.roundedBorder)
    }
}
