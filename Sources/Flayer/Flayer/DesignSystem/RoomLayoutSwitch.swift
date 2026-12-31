import SwiftUI

/// One half of `RoomLayoutSwitch`: a sign, and the name it is spoken by.
struct RoomLayoutChoice<Value: Hashable>: Identifiable {
    let value: Value
    let title: String
    let symbol: String
    /// The key that does the same, for the tooltip.
    var key: String? = nil

    var id: Value { value }
    var help: String { key.map { title + " " + $0 } ?? title }
}

/// The numbers of the switch.
extension RoomMetrics {
    static let switchHalf = CGSize(width: 34, height: 24)
    static let switchInset: CGFloat = 3
    static let switchGlyph: CGFloat = 13
}

/// Grid or list: a glass capsule with a sign in each half. The chosen half is solid white with a dark sign, which nobody can take for the
/// other one; the white glides over when the choice changes. Fixed in size, whatever the text's size. The whole switch is one stop of the
/// keyboard, and the left and right arrows choose.
///
///     RoomLayoutSwitch(selection: $layout, choices: [grid, list], label: FL("显示方式"))
struct RoomLayoutSwitch<Value: Hashable>: View {
    @Binding var selection: Value
    let choices: [RoomLayoutChoice<Value>]
    /// The name of the choice, for VoiceOver.
    let label: String

    @FocusState private var focused: Bool
    @Environment(\.flayerReduceMotion) private var reduceMotion

    private var chosen: Int { choices.firstIndex { $0.value == selection } ?? 0 }

    var body: some View {
        HStack(spacing: 0) {
            ForEach(Array(choices.enumerated()), id: \.element.id) { index, choice in
                Half(choice: choice, isChosen: index == chosen, isFirst: index == 0, isLast: index == choices.count - 1) { selection = choice.value }
                    .flayerLayoutProbe("room.switch.\(index)")
            }
        }
        .background(alignment: .leading) { white }
        .roomGlass(in: Capsule(), interactive: false)
        .overlay { FlayerFocusRing(shape: .capsule, isFocused: focused) }
        .focusable()
        .focused($focused)
        .focusEffectDisabled()
        .onKeyPress(keys: [.leftArrow, .rightArrow], phases: [.down, .repeat]) { press in
            guard let next = Self.next(from: selection, step: press.key == .leftArrow ? -1 : 1, in: choices.map(\.value)) else { return .ignored }
            selection = next
            return .handled
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel(label)
    }

    /// The choice beside `current`; nil at the ends, so that the key goes on to the page. Pure.
    static func next(from current: Value, step: Int, in values: [Value]) -> Value? {
        guard let next = RoomKeys.next(in: values, from: current, step: step), next != current else { return nil }
        return next
    }

    /// The white under the chosen sign. With Reduce Motion it does not travel: it fades out in one half and in in the other.
    @ViewBuilder private var white: some View {
        let half = RoomMetrics.switchHalf
        ZStack(alignment: .leading) {
            if reduceMotion {
                ForEach(choices.indices, id: \.self) { index in
                    capsule.offset(x: CGFloat(index) * half.width).opacity(index == chosen ? 1 : 0)
                }
            } else {
                capsule.offset(x: CGFloat(chosen) * half.width)
            }
        }
        .padding(.leading, RoomMetrics.switchInset)
        .animation(FlayerMotion.adaptive(FlayerMotion.beam, reduceMotion: reduceMotion), value: chosen)
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }

    private var capsule: some View {
        Capsule().fill(FlayerPalette.prominentFill).frame(width: RoomMetrics.switchHalf.width, height: RoomMetrics.switchHalf.height)
    }

    private struct Half: View {
        let choice: RoomLayoutChoice<Value>
        let isChosen: Bool
        let isFirst: Bool
        let isLast: Bool
        let action: () -> Void
        @StateObject private var hovering = FlayerLocal(false)
        @Environment(\.flayerReduceMotion) private var reduceMotion

        var body: some View {
            Button(action: action) {
                Image(systemName: choice.symbol).font(.flayerGlyph(RoomMetrics.switchGlyph, weight: .semibold))
                    .foregroundStyle(isChosen ? AnyShapeStyle(FlayerPalette.onProminent) : AnyShapeStyle(FlayerPalette.textPrimary))
                    .frame(width: RoomMetrics.switchHalf.width, height: RoomMetrics.switchHalf.height)
                    .background(Capsule().fill(FlayerPalette.fillHover).opacity(hovering.value && !isChosen ? 1 : 0))
                    // The rim of the glass takes the click as well: a half ends only where the other one begins.
                    .padding(.vertical, RoomMetrics.switchInset)
                    .padding(.leading, isFirst ? RoomMetrics.switchInset : 0)
                    .padding(.trailing, isLast ? RoomMetrics.switchInset : 0)
                    .contentShape(Rectangle())
            }
            .buttonStyle(FlayerPlainButtonStyle(focusShape: .capsule)).focusEffectDisabled()
            .focusable(false)
            .onHover { hovering.value = $0 }
            .animation(FlayerMotion.adaptive(FlayerMotion.quick, reduceMotion: reduceMotion), value: hovering.value)
            .animation(FlayerMotion.adaptive(FlayerMotion.quick, reduceMotion: reduceMotion), value: isChosen)
            .help(choice.help)
            .accessibilityLabel(choice.title)
            .accessibilityAddTraits(isChosen ? .isSelected : [])
        }
    }
}
