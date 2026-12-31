import SwiftUI

/// The tallest title among the action cards of one row (E4). Each card reports the height its title needs at its own width; every
/// card then reserves the tallest, so the captions of the three cards start at one y even when one title wraps to two balanced lines
/// and its neighbours stay on one. A title that is one line in every card reserves nothing extra (Simplified Chinese: unchanged).
@MainActor
final class HomeTitleHeights: ObservableObject {
    @Published private(set) var tallest: CGFloat = 0
    private var heights: [String: CGFloat] = [:]

    func report(_ id: String, height: CGFloat) {
        heights[id] = height
        refresh()
    }

    func withdraw(_ id: String) {
        heights[id] = nil
        refresh()
    }

    private func refresh() {
        let tallest = heights.values.max() ?? 0
        if abs(tallest - self.tallest) > 0.01 { self.tallest = tallest }
    }
}

/// A title that reserves the height of the tallest title of its group.
private struct HomeGroupedCardTitle: View {
    let id: String
    let text: String
    @ObservedObject var group: HomeTitleHeights

    var body: some View {
        FlayerBalancedTitle(text: text, style: .cardTitle, leading: true).foregroundStyle(FlayerPalette.textPrimary)
            .fixedSize(horizontal: false, vertical: true)
            .onGeometryChange(for: CGFloat.self, of: { $0.size.height }, action: { group.report(id, height: $0) })
            .onDisappear { group.withdraw(id) }
            .frame(minHeight: group.tallest, alignment: .topLeading)
    }
}

/// `FlayerActionCard` for a row of cards that share their title height (the design system's card has no such option; this copy
/// differs from it only in the title). Same tokens, same look; without a group it is the design system's card.
struct HomeActionCard: View {
    let id: String
    let symbol: String
    let title: String
    let caption: String
    var layout: FlayerActionCard.Layout = .horizontal
    var fillsHeight = false
    var group: HomeTitleHeights? = nil
    var verticalPadding: CGFloat = FlayerMetrics.actionCardPaddingVertical
    let action: () -> Void

    @StateObject private var hovering = FlayerLocal(false)
    @Environment(\.flayerHoverOverride) private var hoverOverride
    @Environment(\.flayerReduceMotion) private var reduceMotion

    private var isHovering: Bool { hoverOverride ?? hovering.value }
    private var shape: RoundedRectangle { RoundedRectangle(cornerRadius: FlayerRadius.md, style: .continuous) }

    var body: some View {
        if let group = group, FlayerL10n.current != .zhHans {
            Button(action: action) { card(group: group) }
                .buttonStyle(FlayerPressStyle(focusShape: .rounded(FlayerRadius.md))).focusEffectDisabled()
                .onHover { hovering.value = $0 }
                .animation(FlayerMotion.adaptive(FlayerMotion.quick, reduceMotion: reduceMotion), value: isHovering)
                .accessibilityLabel(title)
                .accessibilityHint(caption)
        } else {
            FlayerActionCard(symbol: symbol, title: title, caption: caption, layout: layout, fillsHeight: fillsHeight, verticalPadding: verticalPadding, action: action)
        }
    }

    private func card(group: HomeTitleHeights) -> some View {
        content(group: group)
            .frame(maxWidth: .infinity, maxHeight: fillsHeight ? .infinity : nil, alignment: layout == .vertical ? .topLeading : .leading)
            .background(shape.fill(isHovering ? FlayerPalette.selectedFill : FlayerPalette.quietFill))
            .contentShape(shape)
    }

    @ViewBuilder private func content(group: HomeTitleHeights) -> some View {
        switch layout {
        case .horizontal:
            HStack(spacing: FlayerMetrics.actionCardGap) {
                iconTile
                texts(group: group)
                Spacer(minLength: 0)
            }
            .padding(.vertical, verticalPadding)
            .padding(.horizontal, FlayerMetrics.actionCardPaddingHorizontal)
        case .vertical:
            VStack(alignment: .leading, spacing: FlayerMetrics.actionCardGap) {
                iconTile
                texts(group: group)
            }
            .padding(FlayerMetrics.actionCardPaddingStacked)
        }
    }

    private var iconTile: some View {
        Image(systemName: symbol)
            .font(.flayerGlyph(FlayerMetrics.actionIconSymbolSize))
            .foregroundStyle(FlayerPalette.accent)
            .frame(width: FlayerMetrics.actionIconTile, height: FlayerMetrics.actionIconTile)
            .background(RoundedRectangle(cornerRadius: FlayerRadius.iconTile, style: .continuous).fill(FlayerPalette.selectedFill))
            .accessibilityHidden(true)
    }

    private func texts(group: HomeTitleHeights) -> some View {
        VStack(alignment: .leading, spacing: FlayerSpace.xxs) {
            HomeGroupedCardTitle(id: id, text: title, group: group)
            FlayerShortText(text: caption, style: .cardCaption).foregroundStyle(FlayerPalette.textSecondary)
        }
        .multilineTextAlignment(.leading)
        .fixedSize(horizontal: false, vertical: true)
    }
}
