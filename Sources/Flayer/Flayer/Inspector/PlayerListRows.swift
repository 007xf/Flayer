import SwiftUI

// The rows of the list that grows from a word at the player's lower right. Their text stands on one left edge with the headings and the
// sliders; only the band of light of a row reaches out to both sides.

/// The head of an open list: the four words while the row under it has only 选项, and what the open word holds besides its first list.
struct PlayerListWords: View {
    let session: FlayerSession
    /// The row is not there at all under a list in a low window.
    var hasAll = false

    var body: some View {
        let isLive = session.model.live != nil
        let tab = session.ui.inspectorTab, word = PlayerWord(tab: tab), tabs = word.tabs(isLive: isLive)
        VStack(alignment: .leading, spacing: 0) {
            if hasAll || session.ui.wordsFolded {
                line(PlayerWord.allCases.map { ($0.title(isLive: isLive), $0 == word, $0.tabs(isLive: isLive)[0]) })
            }
            if tabs.count > 1 { line(tabs.map { ($0.title, $0 == tab, $0) }) }
        }
    }

    private func line(_ items: [(title: String, isCurrent: Bool, tab: FlayerInspectorTab)]) -> some View {
        InspectorChipFlow(spacing: 0) {
            ForEach(items, id: \.tab) { item in
                PlayerTextButton(title: item.title,
                                 opacity: item.isCurrent ? 1 : RoomPalette.playerListWord) {
                    session.ui.inspectorTab = item.tab
                }
                .accessibilityAddTraits(item.isCurrent ? .isSelected : [])
                .flayerLayoutProbe("player.inspector.tab.\(item.tab.rawValue)")
            }
        }
        // The words have air around them; their text stands on the list's edge.
        .padding(.horizontal, -RoomMetrics.playerWordPadding)
    }
}

/// Gives its one child the height its content asks for, up to what there is.
struct PlayerListHeight: Layout {
    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        guard let child = subviews.first else { return .zero }
        let ideal = child.sizeThatFits(ProposedViewSize(width: proposal.width, height: nil))
        return CGSize(width: proposal.width ?? ideal.width, height: min(ideal.height, proposal.height ?? ideal.height))
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        subviews.first?.place(at: bounds.origin, proposal: ProposedViewSize(bounds.size))
    }
}

/// A heading of the list. Bare words at its right end where the values under them end; their hover plate reaches further out, like a row's.
struct PlayerListHead: View {
    let title: String
    var trailing: AnyView? = nil

    var body: some View {
        HStack(spacing: FlayerSpace.sm) {
            Text(title).flayerFont(.roomCaption, emphasized: true)
                .foregroundStyle(FlayerPalette.textSecondary)
                .accessibilityAddTraits(.isHeader)
            Spacer(minLength: 0)
            if let trailing { trailing.environment(\.flayerGhostPillAlignsText, true) }
        }
        .frame(maxWidth: .infinity, minHeight: RoomMetrics.playerListHead, alignment: .bottomLeading)
        .padding(.bottom, FlayerSpace.sm)
    }
}

/// The title of a row that sets something: the same size and ink in every list, whatever control stands beside it.
struct PlayerListTitle: View {
    /// Rows that measure their title before they are laid out measure this one.
    static let style = FlayerTextStyle.roomLine
    let text: String
    @Environment(\.isEnabled) private var isEnabled

    init(_ text: String) { self.text = text }

    var body: some View {
        Text(text).flayerFont(Self.style)
            .foregroundStyle(isEnabled ? AnyShapeStyle(FlayerPalette.textPrimary) : AnyShapeStyle(FlayerPalette.textDisabled))
            .flayerLayoutProbe("player.list.title." + text)
    }

    static func width(_ text: String, scale: CGFloat) -> CGFloat { ceil(FlayerFit.textWidth(text, font: FlayerFit.nsFont(style, scale: scale))) }
}

/// One thing of the list that can be chosen or done: 44 high, 16 pt, the detail at its right or, when that is long, under it.
struct PlayerListRow<Accessory: View>: View {
    let title: String
    var subtitle: String?
    var symbol: String?
    var isSelected: Bool
    var isPlaying: Bool
    var showsCheckmark: Bool
    let accessory: Accessory
    let action: () -> Void
    @StateObject private var hovering = FlayerLocal(false)
    @Environment(\.flayerHoverOverride) private var hoverOverride

    init(title: String, subtitle: String? = nil, symbol: String? = nil, isSelected: Bool = false, isPlaying: Bool = false,
         showsCheckmark: Bool = false, action: @escaping () -> Void, @ViewBuilder accessory: () -> Accessory) {
        self.title = title
        self.subtitle = subtitle.flatMap { $0.isEmpty ? nil : $0 }
        self.symbol = symbol
        self.isSelected = isSelected
        self.isPlaying = isPlaying
        self.showsCheckmark = showsCheckmark
        self.action = action
        self.accessory = accessory()
    }

    var body: some View {
        let current = isSelected || isPlaying
        Button(action: action) {
            HStack(spacing: FlayerSpace.control) {
                if let symbol {
                    Image(systemName: symbol)
                        .font(.flayerGlyph(FlayerMetrics.rowSymbolSize))
                        .foregroundStyle(current ? AnyShapeStyle(FlayerPalette.mark) : AnyShapeStyle(FlayerPalette.textSecondary))
                        .frame(width: FlayerMetrics.rowGlyph, height: FlayerMetrics.rowGlyph)
                        .accessibilityHidden(true)
                }
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: FlayerSpace.md) {
                        name.fixedSize()
                        Spacer(minLength: 0)
                        detail.fixedSize()
                    }
                    VStack(alignment: .leading, spacing: FlayerSpace.xxs) { name; detail }
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                accessory
                if showsCheckmark && isSelected {
                    Image(systemName: "checkmark")
                        .flayerFont(size: FlayerMetrics.rowCheckmarkSize, weight: .bold)
                        .foregroundStyle(FlayerPalette.mark)
                }
            }
            .frame(maxWidth: .infinity, minHeight: RoomMetrics.playerListRow, alignment: .leading)
            .background {
                FlayerRowGround(isSelected: current, isHovering: hoverOverride ?? hovering.value)
                    .padding(.horizontal, -FlayerSpace.md)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(FlayerPlainButtonStyle(focusShape: .rounded(FlayerRadius.control))).focusEffectDisabled()
        .onHover { hovering.value = $0 }
        .accessibilityAddTraits(current ? .isSelected : [])
    }

    private var name: some View {
        Text(title).flayerFont(PlayerListTitle.style, emphasized: isSelected || isPlaying).foregroundStyle(FlayerPalette.textPrimary)
            .lineLimit(1).truncationMode(.middle)
            .flayerLayoutProbe("player.list.title." + title)
    }

    @ViewBuilder private var detail: some View {
        if let subtitle {
            Text(subtitle).flayerFont(.roomCaption).monospacedDigit().foregroundStyle(FlayerPalette.textSecondary)
                .lineLimit(1).truncationMode(.middle)
        }
    }
}

extension PlayerListRow where Accessory == EmptyView {
    init(title: String, subtitle: String? = nil, symbol: String? = nil, isSelected: Bool = false, isPlaying: Bool = false,
         showsCheckmark: Bool = false, action: @escaping () -> Void) {
        self.init(title: title, subtitle: subtitle, symbol: symbol, isSelected: isSelected, isPlaying: isPlaying,
                  showsCheckmark: showsCheckmark, action: action) { EmptyView() }
    }
}

/// A row that says what it sets and holds the control that sets it at its right.
struct PlayerListControl<Control: View>: View {
    let title: String
    @ViewBuilder let control: Control

    var body: some View {
        HStack(spacing: FlayerSpace.md) {
            Text(title).flayerFont(PlayerListTitle.style).foregroundStyle(FlayerPalette.textPrimary)
            Spacer(minLength: 0)
            control
        }
        .frame(minHeight: RoomMetrics.playerListRow)
        .accessibilityElement(children: .contain)
    }
}

/// A row of the list with a few words to choose from at its right, or under its title where they do not fit.
struct PlayerChoiceRow<Value: Hashable>: View {
    let title: String
    @Binding var selection: Value
    let items: [FlayerSegmentItem<Value>]

    var body: some View {
        FlayerChoiceRow(label: title, selection: $selection, items: items) { PlayerListTitle(title) }
            .padding(.vertical, FlayerSpace.xs)
    }
}

/// A slider of the list on one line: what it sets, the slider, the value; a press on a changed value puts it back. Where the words do
/// not fit beside a slider that can still be used, they stand over it.
struct PlayerSliderRow: View {
    let title: String
    @Binding var value: Double
    var range: ClosedRange<Double>
    var step: Double? = nil
    var defaultValue: Double? = nil
    /// The default is the value that changes nothing: the colour starts there, not at the least value.
    var fillsFromDefault = false
    var format: (Double) -> String = { FlayerL10n.decimal("%.0f", $0) }
    var onCommit: ((Double) -> Void)? = nil

    var body: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: FlayerSpace.md) {
                Text(title).flayerFont(PlayerListTitle.style).foregroundStyle(FlayerPalette.textPrimary)
                    .lineLimit(1)
                    // Fixed outside: a frame with a least width alone may be made narrower than its words, and the slider then lies on them.
                    .frame(minWidth: RoomMetrics.playerListLabel, alignment: .leading).fixedSize()
                    .flayerLayoutProbe("player.list.title." + title)
                slider.frame(minWidth: RoomMetrics.playerListSlider)
                reading.frame(minWidth: RoomMetrics.playerListValue, alignment: .trailing)
            }
            .frame(minHeight: RoomMetrics.playerListRow)
            FlayerSliderRow(title: title, value: $value, range: range, step: step, defaultValue: defaultValue,
                            fillsFromDefault: fillsFromDefault, format: format, onCommit: onCommit)
        }
    }

    private var slider: some View {
        FlayerSlider(value: $value, range: range, step: step, centerMark: defaultValue, fillsFromMark: fillsFromDefault,
                     onCommit: onCommit, accessibilityTitle: title, accessibilityText: format)
    }

    @ViewBuilder private var reading: some View {
        let text = Text(format(value)).flayerFont(.roomCaption).monospacedDigit().lineLimit(1).fixedSize()
            .foregroundStyle(FlayerPalette.textPrimary)
            .contentTransition(.numericText(value: value))
        if let defaultValue, abs(value - defaultValue) > .ulpOfOne {
            Button {
                value = defaultValue
                onCommit?(defaultValue)
            } label: { text.contentShape(Rectangle()) }
                .buttonStyle(FlayerPlainButtonStyle()).focusEffectDisabled()
                .help(FL("重置"))
                .accessibilityLabel(FL("重置\(title)"))
        } else {
            text.accessibilityHidden(true)
        }
    }
}

/// A switch of the list, with what it is for under its name where that needs saying.
struct PlayerListToggle: View {
    let title: String
    var subtitle: String?
    @Binding var isOn: Bool
    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.roomInk) private var ink

    var body: some View {
        HStack(spacing: FlayerSpace.md) {
            VStack(alignment: .leading, spacing: FlayerSpace.xxs) {
                PlayerListTitle(title)
                if let subtitle {
                    Text(subtitle).flayerFont(.roomCaption)
                        .foregroundStyle(isEnabled ? AnyShapeStyle(FlayerPalette.textSecondary) : AnyShapeStyle(FlayerPalette.textDisabled))
                }
            }
            .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
            Toggle(title, isOn: $isOn)
                .labelsHidden().toggleStyle(.switch).controlSize(.small)
                .tint(Color(nsColor: ink.tint))
                .opacity(isEnabled ? 1 : FlayerDisabledLook.controlOpacity)
        }
        .frame(minHeight: RoomMetrics.playerListRow)
        .accessibilityElement(children: .combine)
    }
}
