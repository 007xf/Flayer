import SwiftUI

// A form in the room: one setting to a line, a thin rule under it, a small heading over a group. No cards. The panes stay plain SwiftUI
// forms; `.formStyle(RoomFormStyle())` draws them this way, and the shared rows read `\.roomForm` to know that they stand in one.

/// What a row is to the row before it.
enum RoomFormRow: Sendable {
    case standard
    /// A sentence about the row above: it stands close under it, and the rule comes after it.
    case note
    /// Brings its own space and rules (a long list).
    case bare
}

private struct RoomFormRowKey: ContainerValueKey {
    static let defaultValue = RoomFormRow.standard
}

extension ContainerValues {
    var roomFormRow: RoomFormRow {
        get { self[RoomFormRowKey.self] }
        set { self[RoomFormRowKey.self] = newValue }
    }
}

private struct RoomFormKey: EnvironmentKey {
    static let defaultValue = false
}

extension EnvironmentValues {
    /// The view stands in a form of the room. False again in a sheet that a row opens (`roomFormSheet`).
    var roomForm: Bool {
        get { self[RoomFormKey.self] }
        set { self[RoomFormKey.self] = newValue }
    }
}

/// The arithmetic of the space around a row, so that a test can read it.
enum RoomFormMetrics {
    static let rowPadding: CGFloat = 14
    static let notePadding: CGFloat = 6
    static let rowMinimum: CGFloat = 52
    /// Narrower than this a title and its control do not stand side by side any more.
    static let minimumWidth: CGFloat = 430
    static let headingTop: CGFloat = 28
    static let headingBottom: CGFloat = 4
    static let headingSize: CGFloat = 13
    static let footerTop: CGFloat = 10
    /// Between the title of a row and its control.
    static let controlGap: CGFloat = 20
    static let titleGap: CGFloat = 3
    static let sliderWidth: CGFloat = 260
    static let fieldPadding: CGFloat = 10
    static let fieldHeight: CGFloat = 30
    static let bottom: CGFloat = 48

    static func top(of row: RoomFormRow, isFirst: Bool) -> CGFloat {
        switch row {
        case .standard: return rowPadding
        case .note: return isFirst ? rowPadding : 0
        case .bare: return 0
        }
    }

    static func bottom(of row: RoomFormRow, next: RoomFormRow?) -> CGFloat {
        if row == .bare { return 0 }
        return next == .note ? notePadding : rowPadding
    }

    /// The rule closes a setting together with what is said about it.
    static func hasRule(after row: RoomFormRow, next: RoomFormRow?) -> Bool { row != .bare && next != .note }
}

struct RoomFormStyle: FormStyle {
    /// Drawn above the first group and scrolls with it.
    var title: String? = nil
    var width: CGFloat = 600
    /// Where the content begins; it scrolls away under the top row of the window.
    var top: CGFloat = RoomMetrics.pageTop
    /// Where scrolled content is gone.
    var fadeEnd: CGFloat = RoomMetrics.scrollFadeEnd

    func makeBody(configuration: Configuration) -> some View {
        FlayerScrollView(.vertical) {
            VStack(alignment: .leading, spacing: 0) {
                if let title {
                    Text(title).flayerFont(.roomPage).foregroundStyle(FlayerPalette.textPrimary)
                        .fixedSize(horizontal: false, vertical: true)
                        .accessibilityAddTraits(.isHeader)
                        .flayerLayoutProbe("room.form.title")
                }
                Group(sections: configuration.content) { sections in
                    ForEach(sections) { RoomFormSection(section: $0, isFirst: $0.id == sections.first?.id) }
                }
            }
            .flayerFont(.roomMeta)
            .foregroundStyle(FlayerPalette.textPrimary)
            .frame(maxWidth: width, alignment: .leading)
            .frame(maxWidth: .infinity, alignment: .leading)
            .labeledContentStyle(RoomLabeledContentStyle())
            .toggleStyle(RoomSwitchRowStyle())
            .environment(\.roomForm, true)
        }
        .contentMargins(.top, top, for: .scrollContent)
        .contentMargins(.bottom, RoomFormMetrics.bottom, for: .scrollContent)
        .modifier(RoomScrollEdge(end: fadeEnd))
    }
}

/// Scrolled content fades out before it reaches the top row, and what is gone takes no clicks.
struct RoomScrollEdge: ViewModifier {
    var end: CGFloat = RoomMetrics.scrollFadeEnd

    private struct Region: Shape {
        let end: CGFloat
        func path(in rect: CGRect) -> Path {
            Path(CGRect(x: rect.minX, y: rect.minY + end, width: rect.width, height: max(rect.height - end, 0)))
        }
    }

    func body(content: Content) -> some View {
        content
            .mask {
                VStack(spacing: 0) {
                    Color.clear.frame(height: end)
                    LinearGradient(colors: [.clear, .black], startPoint: .top, endPoint: .bottom)
                        .frame(height: RoomMetrics.scrollFadeStart - RoomMetrics.scrollFadeEnd)
                    Rectangle()
                }
            }
            .contentShape(.interaction, Region(end: end))
    }
}

private struct RoomFormSection: View {
    let section: SectionConfiguration
    let isFirst: Bool

    var body: some View {
        let rows = Array(section.content)
        VStack(alignment: .leading, spacing: 0) {
            if !section.header.isEmpty {
                section.header
                    .flayerFont(size: RoomFormMetrics.headingSize, weight: .semibold)
                    .foregroundStyle(FlayerPalette.textTertiary)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityAddTraits(.isHeader)
                    .padding(.top, RoomFormMetrics.headingTop)
                    .padding(.bottom, RoomFormMetrics.headingBottom)
            } else if !isFirst, !rows.isEmpty {
                Color.clear.frame(height: RoomFormMetrics.rowPadding).accessibilityHidden(true)
            }
            ForEach(Array(rows.enumerated()), id: \.element.id) { index, row in
                let kind = row.containerValues.roomFormRow
                let next = index + 1 < rows.count ? rows[index + 1].containerValues.roomFormRow : nil
                row
                    .padding(.top, RoomFormMetrics.top(of: kind, isFirst: index == 0))
                    .padding(.bottom, RoomFormMetrics.bottom(of: kind, next: next))
                    .frame(maxWidth: .infinity, minHeight: kind == .standard && next != .note ? RoomFormMetrics.rowMinimum : nil, alignment: .leading)
                    .overlay(alignment: .bottom) { if RoomFormMetrics.hasRule(after: kind, next: next) { RoomFormRule() } }
            }
            if !section.footer.isEmpty { section.footer.padding(.top, RoomFormMetrics.footerTop) }
        }
    }
}

struct RoomFormRule: View {
    var body: some View {
        Rectangle().fill(FlayerPalette.hairline).frame(height: FlayerMetrics.hairlineWidth)
            .allowsHitTesting(false).accessibilityHidden(true)
    }
}

/// The title at the left, what it is set to at the right edge.
struct RoomLabeledContentStyle: LabeledContentStyle {
    func makeBody(configuration: Configuration) -> some View { Row(configuration: configuration) }

    private struct Row: View {
        let configuration: LabeledContentStyleConfiguration
        @Environment(\.roomForm) private var roomForm

        var body: some View {
            if roomForm {
                HStack(spacing: RoomFormMetrics.controlGap) {
                    RoomFormLabel { configuration.label }
                    configuration.content.multilineTextAlignment(.trailing)
                }
            } else {
                // A sheet that a row opens inherits the style, not the look.
                LabeledContent(configuration).labeledContentStyle(.automatic)
            }
        }
    }
}

/// The title of a row and the lines under it.
struct RoomFormLabel<Label: View>: View {
    @ViewBuilder var label: Label

    var body: some View {
        VStack(alignment: .leading, spacing: RoomFormMetrics.titleGap) { label.fixedSize(horizontal: false, vertical: true) }
            .flayerDisabledLabel()
            .flayerFont(.roomButton)
            .frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// Set by a control inside a row's label (the info button): VoiceOver must still reach the label then.
struct RoomFormLabelHasControl: PreferenceKey {
    static let defaultValue = false
    static func reduce(value: inout Bool, nextValue: () -> Bool) { value = value || nextValue() }
}

/// The switch of a row. Only the switch takes the click; it speaks the row's text.
struct RoomSwitchRowStyle: ToggleStyle {
    func makeBody(configuration: Configuration) -> some View { Row(configuration: configuration) }

    private struct Row: View {
        let configuration: ToggleStyleConfiguration
        @Environment(\.roomForm) private var roomForm
        @StateObject private var hasControl = FlayerLocal(false)

        var body: some View {
            let toggle = Toggle(isOn: configuration.$isOn) { configuration.label }.toggleStyle(.switch)
            if roomForm {
                HStack(spacing: RoomFormMetrics.controlGap) {
                    RoomFormLabel { configuration.label }
                        .onPreferenceChange(RoomFormLabelHasControl.self) { value in if hasControl.value != value { hasControl.value = value } }
                        .accessibilityHidden(!hasControl.value)
                    // The second copy of the label is only spoken: it reports no layout.
                    toggle.labelsHidden().environment(\.flayerLayoutProbe, nil)
                }
            } else {
                toggle
            }
        }
    }
}

private struct RoomFormTitle: ViewModifier {
    @Environment(\.roomForm) private var roomForm
    @ViewBuilder func body(content: Content) -> some View {
        if roomForm { content.flayerFont(.roomButton) } else { content }
    }
}

/// The system's pop-up writes its value in the tint, which is the film's colour here and too dark to read. Words are white in the room; the
/// tint stays with the switches and sliders. A popover in the system's colours inherits the film's tint from the page it hangs on: there the
/// value goes back to the colour the system gives it.
private struct RoomPopUpValue: ViewModifier {
    @Environment(\.flayerFamily) private var family
    func body(content: Content) -> some View { content.tint(family == .room ? Color.white : nil) }
}

/// A text field in a row: a plate a little lighter than the ground, without an outline, and a ring while it is edited. Elsewhere the
/// system's bordered field.
private struct RoomFormField: ViewModifier {
    @Environment(\.roomForm) private var roomForm
    @FocusState private var focused: Bool

    private var shape: RoundedRectangle { RoundedRectangle(cornerRadius: RoomMetrics.fieldRadius, style: .continuous) }

    @ViewBuilder func body(content: Content) -> some View {
        if roomForm {
            content
                .textFieldStyle(.plain)
                .focused($focused)
                .padding(.horizontal, RoomFormMetrics.fieldPadding)
                .padding(.vertical, FlayerSpace.xs)
                .frame(minHeight: RoomFormMetrics.fieldHeight)
                .background(shape.fill(FlayerPalette.field))
                .overlay { if focused { shape.strokeBorder(FlayerPalette.focusRing, lineWidth: RoomMetrics.fieldRing).allowsHitTesting(false) } }
        } else {
            content.textFieldStyle(.roundedBorder)
        }
    }
}

/// The content of a system sheet that a row opens. The sheet follows the system's appearance (`windowWillBeginSheet`), so the room's
/// white text, the type and colour of the heading or row it hangs on, and the row styles stop here.
private struct RoomFormSheet: ViewModifier {
    @Environment(\.flayerTextScale) private var textScale

    func body(content: Content) -> some View {
        let dark = NSApplication.shared.effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        content
            .environment(\.roomForm, false)
            .flayerFamilyRoot(.surface)
            .environment(\.colorScheme, dark ? .dark : .light)
            // `Color.primary`, not `.primary`: that one is a shade of the colour that is inherited.
            .foregroundStyle(Color.primary)
            // Its fields and switches still follow 界面文字大小.
            .environment(\.font, FlayerTextStyle.inherited(scale: textScale))
            .environment(\.multilineTextAlignment, .leading)
            .tint(FlayerPalette.accent)
    }
}

extension View {
    func roomFormRow(_ kind: RoomFormRow) -> some View { containerValue(\.roomFormRow, kind) }
    /// The type of a row's title, in a form of the room; nothing elsewhere.
    func roomFormTitle() -> some View { modifier(RoomFormTitle()) }
    /// A pop-up of the system (`.pickerStyle(.menu)`) writes its value in white in the room, in the system's own colour elsewhere.
    func roomPopUpValue() -> some View { modifier(RoomPopUpValue()) }
    func roomFormField() -> some View { modifier(RoomFormField()) }
    func roomFormSheet() -> some View { modifier(RoomFormSheet()) }
}
