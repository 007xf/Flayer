import SwiftUI

/// One word of a line of words.
struct RoomWord<ID: Hashable>: Identifiable {
    let id: ID
    let title: String
    /// A quiet number after the word.
    var count: String? = nil
    var symbol: String? = nil
    var isEnabled = true
    /// What VoiceOver says instead of the title and the number.
    var spoken: String? = nil

    var spokenTitle: String { spoken ?? [title, count].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: ", ") }
}

/// A choice among a few things as a line of words: the chosen one is bright, the others step back. No tray, no underline. The whole
/// line is one stop of the keyboard, and the left and right arrows choose; a line that is too long scrolls and fades out at its right.
struct RoomWords<ID: Hashable>: View {
    enum Style {
        /// Places (the sources of the drive page), a page's sections, and a choice inside a page.
        case source, tab, small

        var text: FlayerTextStyle {
            switch self {
            case .source: return .roomWord
            case .tab: return .roomCategory
            case .small: return .roomButton
            }
        }
        /// The words stand one letter-height apart.
        var gap: CGFloat { text.baseSize }
    }

    let items: [RoomWord<ID>]
    @Binding var selection: ID
    var style: Style = .source
    /// The name of the choice, for VoiceOver.
    var label: String? = nil
    /// Marked for a moment (a row was just moved into this group).
    var pulsing: ID? = nil
    /// After a click on a word. Beside a field that is typed into, the field takes the keyboard back here.
    var clicked: (() -> Void)? = nil

    @FocusState private var focused: Bool

    /// The words as they are, in one line.
    @MainActor static func naturalWidth(_ items: [RoomWord<ID>], style: Style, scale: CGFloat) -> CGFloat {
        let font = FlayerFit.nsFont(style.text, scale: scale), small = FlayerFit.nsFont(.roomCaption, scale: scale)
        let words = items.reduce(CGFloat(0)) { width, item in
            width + (item.symbol == nil ? 0 : style.text.pointSize(scale: scale) * 1.3 + FlayerSpace.gap) + FlayerFit.textWidth(item.title, font: font)
                + (item.count.map { FlayerFit.textWidth($0, font: small) + FlayerSpace.gap } ?? 0)
        }
        return ceil(words + style.gap * CGFloat(max(items.count - 1, 0))) + FlayerSpace.xs
    }

    var body: some View {
        ViewThatFits(in: .horizontal) {
            line.fixedSize(horizontal: true, vertical: false)
            FlayerScrollView(.horizontal, showsIndicators: false) {
                ScrollViewReader { proxy in
                    line.padding(.trailing, RoomMetrics.wordsFade)
                        .onChange(of: selection, initial: true) { _, id in proxy.scrollTo(id, anchor: nil) }
                }
            }
            .mask(alignment: .trailing) {
                HStack(spacing: 0) {
                    Rectangle()
                    LinearGradient(colors: [.black, .clear], startPoint: .leading, endPoint: .trailing).frame(width: RoomMetrics.wordsFade)
                }
            }
        }
        .focusable()
        .focused($focused)
        .focusEffectDisabled()
        .onKeyPress(keys: [.leftArrow, .rightArrow], phases: [.down, .repeat]) { press in move(press.key == .leftArrow ? -1 : 1) ? .handled : .ignored }
        .accessibilityElement(children: .contain)
        .accessibilityLabel(label ?? "")
    }

    /// The next word that can be chosen; false at the ends, so that the key goes on to the page.
    func move(_ step: Int) -> Bool {
        let order = items.filter { $0.isEnabled || $0.id == selection }.map(\.id)
        guard let next = RoomKeys.next(in: order, from: selection, step: step), next != selection else { return false }
        selection = next
        return true
    }

    private var line: some View {
        HStack(alignment: .firstTextBaseline, spacing: style.gap) {
            ForEach(items) { item in
                RoomWordButton(item: item, style: style.text, isSelected: item.id == selection, isPulsing: item.id == pulsing,
                               showsFocus: focused && item.id == selection) {
                                   selection = item.id
                                   clicked?()
                               }
                    .flayerLayoutProbe("roomWords.\(item.title)")
                    .id(item.id)
            }
        }
        .background {
            // Between two words too the field keeps the keyboard, and the click does not reach the page's own backdrop.
            if let clicked { Color.clear.contentShape(Rectangle()).onTapGesture(perform: clicked) }
        }
    }
}

private struct RoomWordButton<ID: Hashable>: View {
    let item: RoomWord<ID>
    let style: FlayerTextStyle
    let isSelected: Bool
    let isPulsing: Bool
    let showsFocus: Bool
    let action: () -> Void
    @StateObject private var hovering = FlayerLocal(false)
    @Environment(\.flayerHoverOverride) private var hoverOverride
    @Environment(\.flayerIncreaseContrast) private var increaseContrast
    @Environment(\.flayerReduceMotion) private var reduceMotion

    var body: some View {
        let hover = (hoverOverride ?? hovering.value) && item.isEnabled
        Button(action: action) {
            HStack(alignment: .firstTextBaseline, spacing: FlayerSpace.gap) {
                if let symbol = item.symbol { Image(systemName: symbol).flayerFont(style).accessibilityHidden(true) }
                if !item.title.isEmpty { Text(item.title).flayerFont(style) }
                if let count = item.count, !count.isEmpty { Text(count).flayerFont(.roomCaption).monospacedDigit() }
            }
            .lineLimit(1)
            .fixedSize()
            .foregroundStyle(item.isEnabled ? AnyShapeStyle(Color.white.opacity(RoomPalette.wordOpacity(selected: isSelected, hovering: hover, increasedContrast: increaseContrast)))
                             : AnyShapeStyle(FlayerPalette.color(.textDisabled, family: .room, increasedContrast: increaseContrast)))
            .padding(.vertical, FlayerSpace.xs)
            .contentShape(Rectangle())
        }
        .buttonStyle(FlayerPlainButtonStyle(focusShape: .rounded(RoomMetrics.fieldRadius))).focusEffectDisabled()
        .focusable(false)
        .disabled(!item.isEnabled)
        .background { if isPulsing { RoomBeam().padding(.horizontal, -FlayerSpace.gap) } }
        .overlay { FlayerFocusRing(shape: .rounded(RoomMetrics.fieldRadius), isFocused: showsFocus).padding(.horizontal, -FlayerSpace.xs) }
        .onHover { hovering.value = $0 }
        .animation(FlayerMotion.adaptive(FlayerMotion.quick, reduceMotion: reduceMotion), value: hover)
        .animation(FlayerMotion.adaptive(FlayerMotion.quick, reduceMotion: reduceMotion), value: isSelected)
        .help(item.title)
        .accessibilityLabel(item.spokenTitle)
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }
}
