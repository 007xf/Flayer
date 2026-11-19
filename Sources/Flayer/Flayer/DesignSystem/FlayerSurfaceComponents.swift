import AppKit
import SwiftUI

// Components of the design language's surfaces: the sidebar row, the action card, the poster tile, the capsule button and the
// inline notice (the section header lives beside the other headers in FlayerComponents.swift). Each is one accessibility
// element with a label, keeps the keyboard focus ring of the existing focus indicator and takes colours, radii and spacing
// from the tokens. Hover can be forced through `flayerHoverOverride` for the snapshot gallery.

// MARK: - Sidebar row

/// A row of the home screen's sidebar: 34 pt high, radius 8, icon and label. Selected: the primary label colour at 8 %, a
/// semibold label and an accent icon. Hover: the label colour at 5 %.
struct FlayerSidebarRow: View {
    let symbol: String
    let title: String
    var isSelected = false
    let action: () -> Void

    @StateObject private var hovering = FlayerLocal(false)
    @Environment(\.flayerHoverOverride) private var hoverOverride
    @Environment(\.flayerReduceMotion) private var reduceMotion

    private var isHovering: Bool { hoverOverride ?? hovering.value }
    private var shape: RoundedRectangle { RoundedRectangle(cornerRadius: FlayerRadius.control, style: .continuous) }

    var body: some View {
        Button(action: action) {
            HStack(spacing: FlayerSpace.control) {
                Image(systemName: symbol)
                    .font(.flayerGlyph(FlayerMetrics.sidebarRowSymbolSize))
                    .foregroundStyle(isSelected ? AnyShapeStyle(FlayerPalette.accent) : AnyShapeStyle(FlayerPalette.textSecondary))
                    .frame(width: FlayerMetrics.sidebarRowGlyph, height: FlayerMetrics.sidebarRowGlyph)
                    .accessibilityHidden(true)
                Text(title)
                    .flayerFont(.rowLabel, emphasized: isSelected)
                    .foregroundStyle(FlayerPalette.textPrimary)
                    .lineLimit(1)
                Spacer(minLength: 0)
            }
            .padding(.horizontal, FlayerSpace.control)
            .frame(maxWidth: .infinity, minHeight: FlayerMetrics.sidebarRowHeight, alignment: .leading)
            .background(shape.fill(fill))
            .contentShape(shape)
        }
        .buttonStyle(FlayerPlainButtonStyle(focusShape: .rounded(FlayerRadius.control))).focusEffectDisabled()
        .onHover { hovering.value = $0 }
        .animation(FlayerMotion.adaptive(FlayerMotion.quick, reduceMotion: reduceMotion), value: isHovering)
        .accessibilityLabel(title)
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }

    private var fill: AnyShapeStyle {
        if isSelected { return AnyShapeStyle(FlayerPalette.selectedFill) }
        return isHovering ? AnyShapeStyle(FlayerPalette.quietFill) : AnyShapeStyle(Color.clear)
    }
}

// MARK: - Action card

/// An opening action as a card: an icon in a 38 pt rounded square, a title and a caption. Horizontal by default; the vertical
/// layout (more padding, the icon above the text) is for the first-launch screen.
struct FlayerActionCard: View {
    enum Layout: Equatable { case horizontal, vertical }

    let symbol: String
    let title: String
    let caption: String
    var layout: Layout = .horizontal
    /// The card takes the height it is offered (cards in one row share the tallest one's height, see `FlayerEqualHeightRow`)
    /// instead of its own content height. Off by default: stacked cards keep their own heights.
    var fillsHeight = false
    let action: () -> Void

    @StateObject private var hovering = FlayerLocal(false)
    @Environment(\.flayerHoverOverride) private var hoverOverride
    @Environment(\.flayerReduceMotion) private var reduceMotion

    private var isHovering: Bool { hoverOverride ?? hovering.value }
    private var shape: RoundedRectangle { RoundedRectangle(cornerRadius: FlayerRadius.md, style: .continuous) }

    var body: some View {
        Button(action: action) {
            content
                .frame(maxWidth: .infinity, maxHeight: fillsHeight ? .infinity : nil, alignment: layout == .vertical ? .topLeading : .leading)
                .background(shape.fill(isHovering ? FlayerPalette.selectedFill : FlayerPalette.quietFill))
                .contentShape(shape)
        }
        .buttonStyle(FlayerPressStyle(focusShape: .rounded(FlayerRadius.md))).focusEffectDisabled()
        .onHover { hovering.value = $0 }
        .animation(FlayerMotion.adaptive(FlayerMotion.quick, reduceMotion: reduceMotion), value: isHovering)
        .accessibilityLabel(title)
        .accessibilityHint(caption)
    }

    @ViewBuilder private var content: some View {
        switch layout {
        case .horizontal:
            HStack(spacing: FlayerMetrics.actionCardGap) {
                iconTile
                texts
                Spacer(minLength: 0)
            }
            .padding(.vertical, FlayerMetrics.actionCardPaddingVertical)
            .padding(.horizontal, FlayerMetrics.actionCardPaddingHorizontal)
        case .vertical:
            VStack(alignment: .leading, spacing: FlayerMetrics.actionCardGap) {
                iconTile
                texts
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

    private var texts: some View {
        VStack(alignment: .leading, spacing: FlayerSpace.xxs) {
            FlayerBalancedTitle(text: title, style: .cardTitle, leading: true).foregroundStyle(FlayerPalette.textPrimary)
            FlayerShortText(text: caption, style: .cardCaption).foregroundStyle(FlayerPalette.textSecondary)
        }
        .multilineTextAlignment(.leading)
        .fixedSize(horizontal: false, vertical: true)
    }
}

// MARK: - Equal-height cards

/// Equal-size children in a row or a column that all take the height of the tallest. A caption that wraps to a second line in one
/// card makes its neighbours as tall, so the cards read as one band. Children that should fill the height ask for it
/// (`fillsHeight`). In a row the children share the width; in a column each has the full width.
struct FlayerEqualHeightRow: Layout {
    var spacing: CGFloat
    var axis: Axis = .horizontal

    /// The width of each of `count` children in `width` (the whole width in a column).
    static func childWidth(total width: CGFloat, count: Int, spacing: CGFloat, axis: Axis = .horizontal) -> CGFloat {
        guard count > 0 else { return 0 }
        if axis == .vertical { return max(width, 0) }
        return max((width - spacing * CGFloat(count - 1)) / CGFloat(count), 0)
    }

    /// The common height: the tallest of the heights the children need at their width.
    static func rowHeight(_ heights: [CGFloat]) -> CGFloat { heights.max() ?? 0 }

    private func height(_ subviews: Subviews, childWidth: CGFloat) -> CGFloat {
        Self.rowHeight(subviews.map { $0.sizeThatFits(ProposedViewSize(width: childWidth, height: nil)).height })
    }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        guard !subviews.isEmpty else { return .zero }
        let gaps = spacing * CGFloat(subviews.count - 1)
        let ideals = subviews.map { $0.sizeThatFits(.unspecified).width }
        let total = proposal.width ?? (axis == .vertical ? (ideals.max() ?? 0) : ideals.reduce(0, +) + gaps)
        let each = Self.childWidth(total: total, count: subviews.count, spacing: spacing, axis: axis)
        let one = height(subviews, childWidth: each)
        return CGSize(width: total, height: axis == .vertical ? one * CGFloat(subviews.count) + gaps : one)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        guard !subviews.isEmpty else { return }
        let each = Self.childWidth(total: bounds.width, count: subviews.count, spacing: spacing, axis: axis)
        let one = height(subviews, childWidth: each)
        for (index, subview) in subviews.enumerated() {
            let point = axis == .vertical
                ? CGPoint(x: bounds.minX, y: bounds.minY + CGFloat(index) * (one + spacing))
                : CGPoint(x: bounds.minX + CGFloat(index) * (each + spacing), y: bounds.minY)
            subview.place(at: point, anchor: .topLeading, proposal: ProposedViewSize(width: each, height: one))
        }
    }
}

// MARK: - Poster tile

/// A 2:3 poster with its title and caption below. The picture is already decoded (this view never loads one) and is cropped
/// to 2:3 whatever its own shape; without one a quiet placeholder is drawn. A progress bar sits on the bottom edge and a
/// finished mark in the top-right corner. Hover lifts the poster by 3 % over a deeper shadow and a poster that arrives
/// later fades in; Reduce Motion removes both.
struct FlayerPosterTile: View {
    let title: String
    var caption: String? = nil
    /// What a screen reader says for the caption when the drawn one is a shortened form ("T1 · E3"); nil: the drawn caption.
    var spokenCaption: String? = nil
    var image: NSImage? = nil
    /// Watched fraction 0...1; nil or 0 draws no bar.
    var progress: Double? = nil
    var isFinished = false
    var placeholderSymbol = "film"
    var help: String? = nil
    /// Width over height of the picture; the design language's posters are 2:3.
    var aspect: CGFloat = FlayerMetrics.posterAspect
    let action: () -> Void

    @StateObject private var hovering = FlayerLocal(false)
    @Environment(\.flayerHoverOverride) private var hoverOverride
    @Environment(\.flayerReduceMotion) private var reduceMotion

    private var isLifted: Bool { (hoverOverride ?? hovering.value) && !reduceMotion }
    private var shape: RoundedRectangle { RoundedRectangle(cornerRadius: FlayerRadius.sm, style: .continuous) }

    /// What a screen reader says after the title: the caption and how much was watched.
    static func spokenValue(caption: String?, progress: Double?, isFinished: Bool) -> String {
        var parts: [String] = []
        if let caption, !caption.isEmpty { parts.append(caption) }
        if isFinished {
            parts.append(FL("已看完"))
        } else if let progress, progress > 0 {
            let percent = FlayerL10n.percent(min(progress, 1))
            parts.append(FL("已看 \(percent)"))
        }
        return parts.joined(separator: ", ")
    }

    var body: some View {
        Button(action: action) {
            VStack(alignment: .leading, spacing: FlayerMetrics.posterTextGap) {
                poster
                VStack(alignment: .leading, spacing: FlayerMetrics.posterCaptionGap) {
                    Text(title).flayerFont(.cardTitle).foregroundStyle(FlayerPalette.textPrimary).lineLimit(1).truncationMode(.tail)
                    if let caption, !caption.isEmpty {
                        Text(caption).flayerFont(.cardCaption).foregroundStyle(FlayerPalette.textSecondary).lineLimit(1).truncationMode(.tail)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(FlayerPressStyle(focusShape: .rounded(FlayerRadius.sm))).focusEffectDisabled()
        .onHover { hovering.value = $0 }
        .help(help ?? title)
        .accessibilityLabel(title)
        .accessibilityValue(Self.spokenValue(caption: spokenCaption ?? caption, progress: progress, isFinished: isFinished))
    }

    private var poster: some View {
        Color.clear
            .aspectRatio(aspect, contentMode: .fit)
            .overlay { picture }
            .overlay(alignment: .bottom) { progressBar }
            .overlay(alignment: .topTrailing) { finishedMark }
            .clipShape(shape)
            .overlay(shape.strokeBorder(FlayerPalette.hairline, lineWidth: FlayerMetrics.outlineWidth))
            .flayerShadow(isLifted ? .posterLifted : .poster)
            .scaleEffect(isLifted ? FlayerMetrics.posterLiftScale : 1)
            .animation(FlayerMotion.optional(FlayerMotion.quick, reduceMotion: reduceMotion), value: isLifted)
    }

    /// The picture, cropped to the poster's shape from its centre; the placeholder underneath it until it arrives.
    private var picture: some View {
        ZStack {
            Rectangle().fill(FlayerPalette.fillHover)
                .overlay(Image(systemName: placeholderSymbol).font(.flayerGlyph(FlayerMetrics.posterPlaceholderGlyph)).foregroundStyle(FlayerPalette.textTertiary))
            if let image {
                Image(nsImage: image).resizable().aspectRatio(contentMode: .fill)
                    .transition(FlayerMotion.transition(.fade, reduceMotion: reduceMotion))
            }
        }
        .clipped()
        .animation(FlayerMotion.optional(FlayerMotion.standard, reduceMotion: reduceMotion), value: image.map(ObjectIdentifier.init))
    }

    @ViewBuilder private var progressBar: some View {
        if !isFinished, let progress, progress > 0 {
            GeometryReader { proxy in
                ZStack(alignment: .leading) {
                    Rectangle().fill(FlayerPalette.OnVideo.posterProgressTrack)
                    Rectangle().fill(FlayerPalette.OnVideo.played).frame(width: proxy.size.width * min(max(progress, 0), 1))
                }
            }
            .frame(height: FlayerMetrics.posterProgressHeight)
        }
    }

    @ViewBuilder private var finishedMark: some View {
        if isFinished {
            Image(systemName: "checkmark")
                .font(.flayerGlyph(FlayerMetrics.posterBadgeGlyph, weight: .bold))
                .foregroundStyle(FlayerPalette.OnImage.badgeGlyph)
                .frame(width: FlayerMetrics.posterBadge, height: FlayerMetrics.posterBadge)
                .background(Circle().fill(FlayerPalette.OnImage.badgeFill))
                .padding(FlayerMetrics.posterBadgeInset)
                .accessibilityHidden(true)
        }
    }
}

// MARK: - Capsule button

/// The button of the design language. On imagery (the hero banner): a white primary and a translucent secondary with a hairline.
/// On surfaces: an accent primary and a quiet secondary. 34 pt high; the chip size (26 pt) is for notices.
struct FlayerCapsuleButton: View {
    enum Style: Equatable, CaseIterable { case onImagePrimary, onImageSecondary, surfacePrimary, surfaceSecondary }
    enum Size: Equatable { case regular, chip }

    let title: String
    var symbol: String? = nil
    var style: Style = .surfaceSecondary
    var size: Size = .regular
    var isEnabled = true
    let action: () -> Void

    @StateObject private var hovering = FlayerLocal(false)
    @Environment(\.flayerHoverOverride) private var hoverOverride
    @Environment(\.flayerReduceMotion) private var reduceMotion

    private var isHovering: Bool { (hoverOverride ?? hovering.value) && isEnabled }

    var body: some View {
        Button(action: action) {
            HStack(spacing: FlayerMetrics.capsuleGap) {
                if let symbol {
                    Image(systemName: symbol).font(.flayerGlyph(FlayerMetrics.capsuleGlyph, weight: .semibold)).accessibilityHidden(true)
                }
                label
            }
            .padding(.horizontal, size == .chip ? FlayerMetrics.chipPadding : FlayerMetrics.capsulePadding)
            .frame(minHeight: size == .chip ? FlayerMetrics.chipHeight : FlayerMetrics.capsuleHeight)
            .foregroundStyle(foreground)
            .background(Capsule().fill(fill))
            .overlay(Capsule().strokeBorder(stroke, lineWidth: FlayerMetrics.outlineWidth).clipShape(Capsule()))
            .contentShape(Capsule())
        }
        .buttonStyle(FlayerPressStyle(focusShape: .capsule)).focusEffectDisabled()
        .disabled(!isEnabled)
        .onHover { hovering.value = $0 }
        .animation(FlayerMotion.adaptive(FlayerMotion.quick, reduceMotion: reduceMotion), value: isHovering)
        .accessibilityLabel(title)
    }

    @ViewBuilder private var label: some View {
        if size == .chip {
            Text(title).flayerFont(.cardCaption, emphasized: true).lineLimit(1)
        } else {
            Text(title).flayerFont(.cardTitle).lineLimit(1)
        }
    }

    private var isOnImage: Bool { style == .onImagePrimary || style == .onImageSecondary }

    /// A disabled capsule of any style is the quiet 8 % fill with tertiary text, never a washed-out accent.
    private var foreground: AnyShapeStyle {
        if !isEnabled { return isOnImage ? AnyShapeStyle(FlayerPalette.OnImage.disabledText) : AnyShapeStyle(FlayerPalette.textTertiary) }
        switch style {
        case .onImagePrimary: return AnyShapeStyle(FlayerPalette.OnImage.primaryText)
        case .onImageSecondary: return AnyShapeStyle(FlayerPalette.OnImage.text)
        case .surfacePrimary: return AnyShapeStyle(FlayerPalette.onProminent)
        case .surfaceSecondary: return AnyShapeStyle(FlayerPalette.textPrimary)
        }
    }

    private var fill: AnyShapeStyle {
        if !isEnabled { return isOnImage ? AnyShapeStyle(FlayerPalette.OnImage.secondaryFill) : AnyShapeStyle(FlayerPalette.selectedFill) }
        switch style {
        case .onImagePrimary: return AnyShapeStyle(isHovering ? FlayerPalette.OnImage.primaryFillHover : FlayerPalette.OnImage.primaryFill)
        case .onImageSecondary: return AnyShapeStyle(isHovering ? FlayerPalette.OnImage.secondaryFillHover : FlayerPalette.OnImage.secondaryFill)
        case .surfacePrimary: return AnyShapeStyle(FlayerPalette.prominentFill.opacity(isHovering ? FlayerMetrics.capsuleHoverOpacity : 1))
        case .surfaceSecondary: return AnyShapeStyle(isHovering ? FlayerPalette.fillPressed : FlayerPalette.selectedFill)
        }
    }

    private var stroke: AnyShapeStyle {
        style == .onImageSecondary && isEnabled ? AnyShapeStyle(FlayerPalette.OnImage.secondaryStroke) : AnyShapeStyle(Color.clear)
    }
}

// MARK: - Inline notice

/// One of the chip buttons of a notice.
struct FlayerNoticeAction: Identifiable {
    let title: String
    let action: () -> Void
    var id: String { title }
}

/// A quiet message on a surface: text in the secondary colour and up to two chip buttons, on the primary label colour at 5 %.
struct FlayerInlineNotice: View {
    let text: String
    var actions: [FlayerNoticeAction] = []

    var body: some View {
        HStack(spacing: FlayerMetrics.noticeGap) {
            FlayerShortText(text: text, style: .surfaceBody)
                .foregroundStyle(FlayerPalette.textSecondary)
                .frame(maxWidth: .infinity, alignment: .leading)
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityHidden(true)
            ForEach(Array(actions.prefix(2))) { item in
                FlayerCapsuleButton(title: item.title, style: .surfaceSecondary, size: .chip, action: item.action)
            }
        }
        .padding(.vertical, FlayerMetrics.noticePaddingVertical)
        .padding(.horizontal, FlayerMetrics.noticePaddingHorizontal)
        .background(RoundedRectangle(cornerRadius: FlayerRadius.notice, style: .continuous).fill(FlayerPalette.quietFill))
        .accessibilityElement(children: .contain)
        .accessibilityLabel(text)
    }
}
