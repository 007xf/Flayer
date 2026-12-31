import AppKit
import SwiftUI

// Components of the design language's surfaces: the sidebar row, the action card, the poster tile, the capsule button and the
// inline notice (the section header lives beside the other headers in FlayerComponents.swift). Each is one accessibility
// element with a label, keeps the keyboard focus ring of the existing focus indicator and takes colours, radii and spacing
// from the tokens. Hover can be forced through `flayerHoverOverride` for the snapshot gallery.

// MARK: - Sidebar row

/// A row of the home screen's sidebar: 34 pt high, radius 8, icon and label. Selected: the primary label colour at 8 %, a
/// semibold label and an accent icon. Hover: the label colour at 5 %. In the room both are the band of light (`FlayerRowGround`).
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
                    .foregroundStyle(isSelected ? AnyShapeStyle(FlayerPalette.mark) : AnyShapeStyle(FlayerPalette.textSecondary))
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
            .background { FlayerRowGround(isSelected: isSelected, isHovering: isHovering) }
            .contentShape(shape)
        }
        .buttonStyle(FlayerPlainButtonStyle(focusShape: .rounded(FlayerRadius.control))).focusEffectDisabled()
        .onHover { hovering.value = $0 }
        .animation(FlayerMotion.adaptive(FlayerMotion.quick, reduceMotion: reduceMotion), value: isHovering)
        .accessibilityLabel(title)
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }
}

// MARK: - Action card

/// An opening action as a card: an icon in a 38 pt rounded square, a title and a caption. Horizontal by default; the vertical
/// layout (more padding, the icon above the text) is for the first-launch screen. In the room it is not a card but a line: the icon,
/// the title and the caption after it, or under it in a narrow column.
struct FlayerActionCard: View {
    enum Layout: Equatable { case horizontal, vertical }

    let symbol: String
    let title: String
    let caption: String
    var layout: Layout = .horizontal
    /// The card takes the height it is offered (cards in one row share the tallest one's height, see `FlayerEqualHeightRow`)
    /// instead of its own content height. Off by default: stacked cards keep their own heights.
    var fillsHeight = false
    var verticalPadding: CGFloat = FlayerMetrics.actionCardPaddingVertical
    let action: () -> Void

    @StateObject private var hovering = FlayerLocal(false)
    @Environment(\.flayerHoverOverride) private var hoverOverride
    @Environment(\.flayerReduceMotion) private var reduceMotion
    @Environment(\.flayerFamily) private var family

    private var isHovering: Bool { hoverOverride ?? hovering.value }
    private var shape: RoundedRectangle { RoundedRectangle(cornerRadius: FlayerRadius.md, style: .continuous) }

    var body: some View {
        if family == .room { line } else { card }
    }

    private var line: some View {
        Button(action: action) {
            HStack(spacing: 0) {
                Image(systemName: symbol).flayerFont(size: FlayerMetrics.actionIconSymbolSize, weight: .medium)
                    .frame(width: RoomMetrics.lineGlyphWidth, alignment: .leading)
                    .accessibilityHidden(true)
                ViewThatFits(in: .horizontal) {
                    HStack(alignment: .firstTextBaseline, spacing: FlayerSpace.lg) { lineTitle; lineCaption.lineLimit(1) }.fixedSize()
                    VStack(alignment: .leading, spacing: FlayerSpace.xxs) {
                        lineTitle
                        lineCaption.fixedSize(horizontal: false, vertical: true)
                    }
                    .padding(.vertical, FlayerSpace.xs)
                }
                Spacer(minLength: 0)
            }
            .foregroundStyle(FlayerPalette.textPrimary)
            .padding(.horizontal, RoomMetrics.beamLead)
            .frame(maxWidth: .infinity, minHeight: RoomMetrics.lineHeight, alignment: .leading)
            .background { FlayerRowGround(isSelected: false, isHovering: isHovering) }
            .contentShape(Rectangle())
        }
        .buttonStyle(FlayerPlainButtonStyle(focusShape: .rounded(RoomMetrics.beamRadius))).focusEffectDisabled()
        .onHover { hovering.value = $0 }
        .animation(FlayerMotion.adaptive(FlayerMotion.quick, reduceMotion: reduceMotion), value: isHovering)
        .accessibilityLabel(title)
        .accessibilityHint(caption)
    }

    private var lineTitle: some View { Text(title).flayerFont(.roomLine).lineLimit(1) }
    private var lineCaption: some View { Text(caption).flayerFont(.roomCaption).foregroundStyle(FlayerPalette.textSecondary) }

    private var card: some View {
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
            .padding(.vertical, verticalPadding)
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
    var minimumChildHeight: CGFloat? = nil

    /// The width of each of `count` children in `width` (the whole width in a column).
    static func childWidth(total width: CGFloat, count: Int, spacing: CGFloat, axis: Axis = .horizontal) -> CGFloat {
        guard count > 0 else { return 0 }
        if axis == .vertical { return max(width, 0) }
        return max((width - spacing * CGFloat(count - 1)) / CGFloat(count), 0)
    }

    /// The common height: the tallest of the heights the children need at their width.
    static func rowHeight(_ heights: [CGFloat]) -> CGFloat { heights.max() ?? 0 }

    private func height(_ subviews: Subviews, childWidth: CGFloat) -> CGFloat {
        max(minimumChildHeight ?? 0, Self.rowHeight(subviews.map { $0.sizeThatFits(ProposedViewSize(width: childWidth, height: nil)).height }))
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

/// One progress overlay for stills, thumbnails and posters. It takes the picture's size;
/// the owner clips picture and overlay together before stroking their shared outline.
struct FlayerPosterProgress: View {
    let progress: Double?
    /// The share of the width at the right that the bar stays off (a poster with its title at the foot).
    var keptFree: CGFloat = 0

    var fraction: Double? {
        guard let progress, progress > 0 else { return nil }
        return min(progress, 1)
    }

    var body: some View {
        if let fraction {
            GeometryReader { proxy in
                let height = FlayerMetrics.posterProgressHeight
                let inset = FlayerMetrics.posterProgressInset
                let width = max(0, proxy.size.width * (1 - keptFree) - 2 * inset)
                if width > 0, proxy.size.height >= inset + height {
                    ZStack(alignment: .bottom) {
                        LinearGradient(colors: [.clear, FlayerPalette.OnVideo.canvas.opacity(FlayerPalette.OnVideo.posterProgressGradientOpacity)],
                                       startPoint: .top, endPoint: .bottom)
                            .frame(height: min(FlayerMetrics.posterProgressGradientHeight, proxy.size.height / 2))
                        Capsule().fill(FlayerPalette.OnVideo.posterProgressTrack)
                            .frame(width: width, height: height)
                            .overlay(alignment: .leading) {
                                Capsule().fill(FlayerPalette.OnVideo.played)
                                    .frame(width: min(width, max(height, width * fraction)), height: height)
                            }
                            .padding([.leading, .bottom], inset)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .frame(width: proxy.size.width, height: proxy.size.height, alignment: .bottom)
                }
            }
            .allowsHitTesting(false)
            .accessibilityHidden(true)
        }
    }
}

/// Said by a picture of a tile: the share of its width at the right that the progress bar must not cross.
struct FlayerPosterBarFreeKey: PreferenceKey {
    static let defaultValue: CGFloat = 0
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) { value = max(value, nextValue()) }
}

// Existing corner decorations supply their normal insets. Only a poster with progress
// overrides the bottom: loose glyphs sit above the bar, chips are inset by their container.
private struct FlayerPosterCornerBottomKey: EnvironmentKey { static let defaultValue: CGFloat? = nil }

private extension EnvironmentValues {
    var flayerPosterCornerBottom: CGFloat? {
        get { self[FlayerPosterCornerBottomKey.self] }
        set { self[FlayerPosterCornerBottomKey.self] = newValue }
    }
}

private struct FlayerPosterCornerPadding: ViewModifier {
    let inset: CGFloat
    @Environment(\.flayerPosterCornerBottom) private var bottom
    func body(content: Content) -> some View {
        content.padding([.horizontal, .top], inset).padding(.bottom, bottom ?? inset)
            .environment(\.flayerMarkOnPicture, true)
    }
}

extension View {
    func flayerPosterCornerPadding(_ inset: CGFloat) -> some View {
        modifier(FlayerPosterCornerPadding(inset: inset))
    }
}

/// An extra VoiceOver action of a poster tile.
struct FlayerTileAction: Identifiable {
    let title: String
    let run: () -> Void
    var id: String { title }
}

/// How large a tile's words are.
enum FlayerPosterTileSize {
    /// A wall of posters and the drive's grid: title 13, caption 12.
    case wall
    /// A wall of wide pictures with few tiles in a row (recents, the sources, the live rooms): title 16, caption 13.
    case feature
}

/// A 2:3 poster with its title and caption below. The picture is already decoded (this view never loads one) and is cropped
/// to 2:3 whatever its own shape; without one a quiet placeholder is drawn. An inset progress bar sits near the bottom and a
/// finished mark in the top-right corner. Hover lifts the poster by 3 % over a deeper shadow and a poster that arrives
/// later fades in; Reduce Motion removes both. In the room the corners are tighter and the outline is gone (Increase Contrast brings
/// one back); under Reduce Motion the poster under the pointer brightens there instead.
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
    /// Optional bottom-leading fallback in place of the glyph when there is no picture.
    var placeholderText: String? = nil
    var help: String? = nil
    /// Width over height of the picture; the design language's posters are 2:3.
    var aspect: CGFloat = FlayerMetrics.posterAspect
    /// A play button shows on the poster while the pointer is over the tile or the tile has keyboard focus. The tile's own action is
    /// then something else (open the page); VoiceOver gets 播放 as an action of the tile, not as a separate element.
    var playOnHover: (() -> Void)? = nil
    /// Lines the title may take (the wall's one line; the drive browser's grid two).
    var titleLineLimit = 1
    /// When true and `titleLineLimit > 1`, reserves vertical space for `titleLineLimit` lines so captions in a grid row share a baseline.
    var reserveTitleLines = false
    /// An accent dot in the top-right corner where the finished mark would be: a video that was never watched (drive browser).
    var showsUnwatchedDot = false
    /// A 2 pt selection outline around the picture (drive browser).
    var isSelected = false
    /// What is drawn in place of the placeholder and the image (the drive browser's loading, generated and no-data pictures).
    var pictureContent: AnyView? = nil
    /// A chip over the picture's bottom-leading corner; it gets whether the pointer is over the tile (the hover play button takes the corner).
    var pictureChip: ((Bool) -> AnyView)? = nil
    /// The caption in the warning colour (the drive sent no data).
    var captionIsWarning = false
    /// What a screen reader says instead of the title / the spoken value (a folder tile; the unwatched state).
    var spokenTitle: String? = nil
    var spokenValueOverride: String? = nil
    /// More VoiceOver actions of the tile, after 播放.
    var extraActions: [FlayerTileAction] = []
    var size: FlayerPosterTileSize = .wall
    /// Lines the caption may take; more than one is reserved, so that what follows stands level in a row of tiles.
    var captionLineLimit = 1
    /// Without a caption its lines are kept free all the same: another tile of the row has one.
    var reservesCaption = false
    /// A third line, with a dot in a colour of its own before it (a live room's platform).
    var footnote: String? = nil
    var footnoteDot: UInt32? = nil
    let action: () -> Void

    @StateObject private var hovering = FlayerLocal(false)
    @Environment(\.flayerHoverOverride) private var hoverOverride
    @Environment(\.flayerReduceMotion) private var reduceMotion
    @Environment(\.flayerReportPosterFrames) private var reportPosterFrames
    @Environment(\.flayerFamily) private var family
    @Environment(\.flayerIncreaseContrast) private var increaseContrast

    private var isRoom: Bool { family == .room }

    private var captionStyle: AnyShapeStyle { captionIsWarning ? AnyShapeStyle(FlayerPalette.warningText) : AnyShapeStyle(FlayerPalette.textSecondary) }
    private var isLifted: Bool { (hoverOverride ?? hovering.value) && !reduceMotion }
    private var radius: CGFloat { isRoom ? RoomMetrics.posterRadius : FlayerRadius.sm }
    private var shape: RoundedRectangle { RoundedRectangle(cornerRadius: radius, style: .continuous) }
    private var shadow: FlayerShadow {
        if isRoom { return isLifted ? .roomPosterHover : .roomPoster }
        return isLifted ? .posterLifted : .poster
    }
    private var outline: Color {
        guard isRoom else { return FlayerPalette.color(.hairline, family: family, increasedContrast: increaseContrast) }
        return increaseContrast ? RoomPalette.pictureOutline : .clear
    }
    /// The title: 14 in a card's style, 13 in the room; 16 on a wall of wide pictures.
    private var titleFont: FlayerFontSpec {
        if size == .feature { return FlayerTextStyle.roomLine.spec }
        return isRoom ? FlayerFontSpec(size: FlayerTextStyle.roomCaption.baseSize, weight: .semibold) : FlayerTextStyle.cardTitle.spec
    }
    private var captionFont: FlayerFontSpec { (size == .feature ? FlayerTextStyle.roomCaption : .cardCaption).spec }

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

    private var displayTitle: String { FlayerDisplayText.sanitized(title) }
    private var displayCaption: String? { caption.map(FlayerDisplayText.sanitized) }
    private var displayFootnote: String? { footnote.map(FlayerDisplayText.sanitized).flatMap { $0.isEmpty ? nil : $0 } }
    private var displayHelp: String { FlayerDisplayText.sanitized(help ?? title) }
    private var displaySpokenTitle: String { FlayerDisplayText.sanitized(spokenTitle ?? title) }

    var body: some View {
        Button(action: action) {
            VStack(alignment: .center, spacing: FlayerMetrics.posterTextGap) {
                poster
                    .background {
                        if reportPosterFrames {
                            GeometryReader { proxy in
                                Color.clear.preference(key: FlayerPosterPictureFrameKey.self, value: [title: proxy.frame(in: .global)])
                            }
                        }
                    }
                VStack(alignment: .center, spacing: FlayerMetrics.posterCaptionGap) {
                    titleBlock
                    if let displayCaption, !displayCaption.isEmpty {
                        let line = Text(displayCaption).flayerFont(captionFont).foregroundStyle(captionStyle)
                            .lineLimit(captionLineLimit).truncationMode(.tail)
                            .fixedSize(horizontal: false, vertical: captionLineLimit > 1)
                        if captionLineLimit > 1 {
                            ZStack(alignment: .top) { reservedLines(captionLineLimit, captionFont); line }
                        } else {
                            line
                        }
                    } else if reservesCaption {
                        reservedLines(captionLineLimit, captionFont)
                    }
                    if let displayFootnote {
                        HStack(spacing: RoomMetrics.liveDotGap) {
                            if let footnoteDot { FlayerBrandDot(hex: footnoteDot, size: RoomMetrics.liveDot).accessibilityHidden(true) }
                            // The end (a day) stays when a long name before it does not fit.
                            Text(displayFootnote).flayerFont(captionFont).foregroundStyle(FlayerPalette.textSecondary).lineLimit(1).truncationMode(.middle)
                        }
                    }
                }
                .multilineTextAlignment(.center)
                .frame(maxWidth: .infinity, alignment: .center)
            }
            .background {
                if reportPosterFrames {
                    GeometryReader { proxy in
                        Color.clear.preference(key: FlayerPosterCellFrameKey.self, value: [title: proxy.frame(in: .global)])
                    }
                }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(FlayerPressStyle(focusShape: .rounded(radius))).focusEffectDisabled()
        .onHover { hovering.value = $0 }
        .help(displayHelp)
        .accessibilityLabel(displaySpokenTitle)
        .accessibilityValue(FlayerDisplayText.sanitized(spokenValueOverride ?? Self.spokenValue(caption: [spokenCaption ?? displayCaption, displayFootnote].compactMap { $0 }.joined(separator: ", "), progress: progress, isFinished: isFinished)))
        .accessibilityActions {
            if let playOnHover { Button(FL("播放"), action: playOnHover) }
            ForEach(extraActions) { extra in Button(extra.title, action: extra.run) }
        }
    }

    private var poster: some View {
        Color.clear
            .aspectRatio(aspect, contentMode: .fit)
            .overlay { picture.environment(\.flayerPosterCornerBottom, progressOverlay.fraction != nil ? FlayerMetrics.posterProgressControlClearance : nil) }
            .overlayPreferenceValue(FlayerPosterBarFreeKey.self) { FlayerPosterProgress(progress: progressOverlay.progress, keptFree: $0) }
            .overlay(alignment: .topTrailing) { finishedMark; unwatchedDot }
            .overlay(alignment: .bottomLeading) { bottomContent }
            .clipShape(shape)
            .overlay(shape.strokeBorder(outline, lineWidth: FlayerMetrics.outlineWidth))
            .overlay { if isSelected { shape.strokeBorder(FlayerPalette.mark, lineWidth: FlayerMetrics.selectionOutlineWidth) } }
            .brightness(isRoom && reduceMotion && (hoverOverride ?? hovering.value) ? RoomMetrics.hoverBrightness : 0)
            .flayerShadow(shadow)
            .scaleEffect(isLifted ? FlayerMetrics.posterLiftScale : 1)
            .animation(FlayerMotion.optional(FlayerMotion.quick, reduceMotion: reduceMotion), value: isLifted)
    }

    /// The picture, cropped to the poster's shape from its centre; the placeholder underneath it until it arrives.
    @ViewBuilder private var picture: some View {
        if let pictureContent {
            pictureContent.clipped()
        } else {
            posterPicture
        }
    }

    private var posterPicture: some View {
        ZStack {
            Rectangle().fill(FlayerPalette.fillHover)
                .overlay {
                    // Not under a picture: while a page fades it would be seen through it.
                    if image == nil, displayPlaceholder == nil {
                        Image(systemName: placeholderSymbol).font(.flayerGlyph(FlayerMetrics.posterPlaceholderGlyph)).foregroundStyle(FlayerPalette.textTertiary)
                    }
                }
            if let image {
                Image(nsImage: image).resizable().aspectRatio(contentMode: .fill)
                    .transition(FlayerMotion.transition(.fade, reduceMotion: reduceMotion))
            }
        }
        .clipped()
        .animation(FlayerMotion.optional(FlayerMotion.standard, reduceMotion: reduceMotion), value: image.map(ObjectIdentifier.init))
    }

    private var progressOverlay: FlayerPosterProgress {
        FlayerPosterProgress(progress: isFinished ? nil : progress)
    }

    private var displayPlaceholder: String? {
        guard image == nil, pictureContent == nil, let placeholderText else { return nil }
        let cleaned = FlayerDisplayText.sanitized(placeholderText).trimmingCharacters(in: .whitespacesAndNewlines)
        return cleaned.isEmpty ? nil : cleaned
    }

    /// Stack the fallback over the chip and reserve the play control’s space even while it is hidden.
    private var bottomContent: some View {
        let hovered = hoverOverride ?? hovering.value
        let hasBar = progressOverlay.fraction != nil
        let placeholder = displayPlaceholder
        return VStack(alignment: .leading, spacing: 0) {
            if let placeholder {
                Text(verbatim: placeholder)
                    .flayerFont(.cardTitle).foregroundStyle(FlayerPalette.textSecondary)
                    .lineLimit(3).multilineTextAlignment(.leading)
                    .padding([.horizontal, .bottom], FlayerSpace.md)
                    .allowsHitTesting(false).accessibilityHidden(true)
            }
            if pictureChip != nil || playOnHover != nil {
                ZStack(alignment: .bottomLeading) {
                    if let pictureChip { pictureChip(hovered) }
                    if let playOnHover {
                        PosterHoverPlay(isHovering: hovered, action: playOnHover, reservesSpace: placeholder != nil)
                    }
                }
            }
        }
        .padding(.bottom, hasBar ? FlayerMetrics.posterProgressControlClearance : 0)
        .environment(\.flayerPosterCornerBottom, hasBar ? 0 : nil)
    }

    /// An accent dot with a white ring: "never watched".
    @ViewBuilder private var unwatchedDot: some View {
        if showsUnwatchedDot, !isFinished {
            Circle().fill(FlayerPalette.mark)
                .frame(width: FlayerMetrics.chipDot, height: FlayerMetrics.chipDot)
                .overlay(Circle().strokeBorder(FlayerPalette.OnImage.badgeGlyph, lineWidth: FlayerMetrics.unwatchedDotRing))
                .padding(FlayerMetrics.posterBadgeInset + (FlayerMetrics.posterBadge - FlayerMetrics.chipDot) / 2)
                .accessibilityHidden(true)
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

    @ViewBuilder private var titleBlock: some View {
        let titleText = Text(displayTitle).flayerFont(titleFont).foregroundStyle(FlayerPalette.textPrimary).lineLimit(titleLineLimit).truncationMode(.tail)
            .fixedSize(horizontal: false, vertical: titleLineLimit > 1)
            .background {
                if reportPosterFrames {
                    GeometryReader { proxy in
                        Color.clear.preference(key: FlayerPosterTitleFrameKey.self, value: [title: proxy.frame(in: .global)])
                    }
                }
            }
        if reserveTitleLines && titleLineLimit > 1 {
            ZStack(alignment: .top) {
                reservedLines(titleLineLimit, titleFont)
                titleText
            }
        } else {
            titleText
        }
    }

    private func reservedLines(_ count: Int, _ font: FlayerFontSpec) -> some View {
        Text(verbatim: Array(repeating: "Ag\u{4E2D}", count: count).joined(separator: "\n")) // l10n-ignore: hidden height placeholder for consistent row baselines
            .flayerFont(font)
            .lineLimit(count)
            .fixedSize(horizontal: false, vertical: true)
            .hidden()
            .accessibilityHidden(true)
    }
}

/// The play button on a wall poster: a 32 pt white circle with a dark play glyph at the bottom-leading corner, above any bar.
/// Visible while the pointer is over the tile or the tile has keyboard focus. On the detail poster (`action` nil) it is
/// only a picture: the whole poster is the button.
struct PosterHoverPlay: View {
    let isHovering: Bool
    var action: (() -> Void)?
    /// Snapshots only: the circle is shown whatever the pointer and the focus do.
    var isForcedVisible = false
    /// The fallback title needs the same padded footprint before and after the glyph appears.
    var reservesSpace = false
    @Environment(\.isFocused) private var isFocused
    @Environment(\.flayerReduceMotion) private var reduceMotion

    var body: some View {
        let visible = isHovering || isFocused || isForcedVisible
        let circle = Image(systemName: "play.fill").font(.flayerGlyph(FlayerMetrics.detailHoverPlayGlyph, weight: .semibold))
            .foregroundStyle(FlayerPalette.OnImage.primaryText)
            .frame(width: FlayerMetrics.iconButton, height: FlayerMetrics.iconButton)
            .background(Circle().fill(FlayerPalette.OnImage.primaryFill))
        Group {
            if let action {
                // Above the tile's own button: a click on the circle plays and does not also run the tile's action (open the page).
                circle.contentShape(Circle()).highPriorityGesture(TapGesture().onEnded { action() })
            } else {
                circle
            }
        }
        .flayerPosterCornerPadding(FlayerMetrics.posterBadgeInset)
        .frame(height: visible || reservesSpace ? nil : 0, alignment: .bottom)
        .opacity(visible ? 1 : 0)
        .allowsHitTesting(visible && action != nil)
        .animation(FlayerMotion.adaptive(FlayerMotion.quick, reduceMotion: reduceMotion), value: visible)
        .accessibilityHidden(true)
    }
}

// MARK: - Capsule button

/// The button of the design language. On imagery (the hero banner): a white primary and a translucent secondary with a hairline.
/// On surfaces: an accent primary and a quiet secondary. 34 pt high; the chip size (26 pt) is for notices and the hero size (42 pt) for
/// the row under a film's title. In the room the primaries are white and the secondaries glass, whichever ground they were made for.
struct FlayerCapsuleButton: View {
    enum Style: Equatable, CaseIterable { case onImagePrimary, onImageSecondary, surfacePrimary, surfaceSecondary }
    enum Size: Equatable { case regular, chip, hero }

    let title: String
    var symbol: String? = nil
    var style: Style = .surfaceSecondary
    var size: Size = .regular
    var isEnabled = true
    let action: () -> Void

    @StateObject private var hovering = FlayerLocal(false)
    @Environment(\.flayerHoverOverride) private var hoverOverride
    @Environment(\.flayerReduceMotion) private var reduceMotion
    @Environment(\.flayerFamily) private var family

    private var isHovering: Bool { (hoverOverride ?? hovering.value) && isEnabled }
    private var isRoom: Bool { family == .room }
    private var isPrimary: Bool { style == .onImagePrimary || style == .surfacePrimary }
    private var isGlass: Bool { isRoom && isEnabled && !isPrimary }

    private var padding: CGFloat {
        switch size {
        case .chip: return FlayerMetrics.chipPadding
        case .regular: return FlayerMetrics.capsulePadding
        case .hero: return isPrimary ? RoomMetrics.heroPaddingPrimary : RoomMetrics.heroPadding
        }
    }
    private var height: CGFloat {
        switch size {
        case .chip: return FlayerMetrics.chipHeight
        case .regular: return FlayerMetrics.capsuleHeight
        case .hero: return RoomMetrics.heroButton
        }
    }

    var body: some View {
        Button(action: action) {
            HStack(spacing: FlayerMetrics.capsuleGap) {
                if let symbol {
                    Image(systemName: symbol).font(.flayerGlyph(size == .hero ? RoomMetrics.heroGlyph : FlayerMetrics.capsuleGlyph, weight: .semibold)).accessibilityHidden(true)
                }
                label
            }
            .padding(.horizontal, padding)
            .frame(minHeight: height)
            .foregroundStyle(foreground)
            .background(Capsule().fill(fill))
            .flayerWhiteFill(isRoom && isEnabled && isPrimary)
            .modifier(FlayerRoomGlass(isOn: isGlass, shape: Capsule(), tint: size == .hero ? RoomGlassTint.secondaryAction : RoomGlassTint.control))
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
        if size == .hero {
            Text(title).flayerFont(.roomButton).lineLimit(1).fixedSize(horizontal: true, vertical: false)
        } else if size == .chip {
            Text(title).flayerFont(.cardCaption, emphasized: true).lineLimit(1)
        } else {
            Text(title).flayerFont(.cardTitle).lineLimit(1)
        }
    }

    private var isOnImage: Bool { style == .onImagePrimary || style == .onImageSecondary }

    /// A disabled capsule of any style is the quiet 8 % fill with tertiary text, never a washed-out accent.
    private var foreground: AnyShapeStyle {
        if isRoom { return AnyShapeStyle(!isEnabled ? FlayerPalette.textDisabled : isPrimary ? FlayerPalette.onProminent : FlayerPalette.textPrimary) }
        if !isEnabled { return isOnImage ? AnyShapeStyle(FlayerPalette.OnImage.disabledText) : AnyShapeStyle(FlayerPalette.textTertiary) }
        switch style {
        case .onImagePrimary: return AnyShapeStyle(FlayerPalette.OnImage.primaryText)
        case .onImageSecondary: return AnyShapeStyle(FlayerPalette.OnImage.text)
        case .surfacePrimary: return AnyShapeStyle(FlayerPalette.onProminent)
        case .surfaceSecondary: return AnyShapeStyle(FlayerPalette.textPrimary)
        }
    }

    private var fill: AnyShapeStyle {
        if isRoom {
            if !isEnabled { return AnyShapeStyle(FlayerPalette.fillSubtle) }
            if isPrimary { return AnyShapeStyle(FlayerPalette.prominentFill.opacity(isHovering ? FlayerMetrics.capsuleHoverOpacity : 1)) }
            return isHovering ? AnyShapeStyle(FlayerPalette.fillSubtle) : AnyShapeStyle(Color.clear)
        }
        if !isEnabled { return isOnImage ? AnyShapeStyle(FlayerPalette.OnImage.secondaryFill) : AnyShapeStyle(FlayerPalette.selectedFill) }
        switch style {
        case .onImagePrimary: return AnyShapeStyle(isHovering ? FlayerPalette.OnImage.primaryFillHover : FlayerPalette.OnImage.primaryFill)
        case .onImageSecondary: return AnyShapeStyle(isHovering ? FlayerPalette.OnImage.secondaryFillHover : FlayerPalette.OnImage.secondaryFill)
        case .surfacePrimary: return AnyShapeStyle(FlayerPalette.prominentFill.opacity(isHovering ? FlayerMetrics.capsuleHoverOpacity : 1))
        case .surfaceSecondary: return AnyShapeStyle(isHovering ? FlayerPalette.fillPressed : FlayerPalette.selectedFill)
        }
    }

    private var stroke: AnyShapeStyle {
        style == .onImageSecondary && isEnabled && !isRoom ? AnyShapeStyle(FlayerPalette.OnImage.secondaryStroke) : AnyShapeStyle(Color.clear)
    }
}

// MARK: - Inline notice

/// One of the chip buttons of a notice.
struct FlayerNoticeAction: Identifiable {
    let title: String
    var isPrimary = false
    let action: () -> Void
    var id: String { title }
}

/// A quiet message on a surface: text in the secondary colour and up to two chip buttons, on the primary label colour at 5 %.
/// Places buttons beside the text when there is comfortable room and wraps them underneath on narrow widths. In the room it has no
/// plate: a line at its left, in the colour of its status, sets it off from the page.
struct FlayerInlineNotice: View {
    enum Status {
        case warning, error, success

        var symbol: String {
            switch self {
            case .warning: "exclamationmark.triangle.fill"
            case .error: "xmark.octagon.fill"
            case .success: "checkmark.circle.fill"
            }
        }

        var tint: Color {
            switch self {
            case .warning: FlayerPalette.warning
            case .error: FlayerPalette.live
            case .success: FlayerPalette.success
            }
        }
    }

    let text: String
    var actions: [FlayerNoticeAction] = []
    var status: Status? = nil
    var title: String? = nil
    var compact = false
    @Environment(\.flayerFamily) private var family

    /// The line at the left of a notice in the room.
    static func rule(_ status: Status?) -> Color { status?.tint ?? RoomPalette.noticeRule }

    var spokenLabel: String {
        [title, text].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: "\n")
    }

    private var textStyle: FlayerTextStyle { compact ? .cardCaption : .surfaceBody }
    private var inlineTextMinWidth: CGFloat { compact ? 140 : 400 }

    var body: some View {
        let buttons = Array(actions.prefix(2))
        Group {
            if buttons.isEmpty {
                noticeText
            } else {
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: FlayerMetrics.noticeGap) {
                        noticeText
                            // In the inspector, measure the whole sentence so a long translation moves the chips below it.
                            .frame(minWidth: inlineTextMinWidth, idealWidth: compact ? nil : inlineTextMinWidth,
                                   maxWidth: .infinity, alignment: .leading)
                        actionRow(buttons)
                    }
                    VStack(alignment: .leading, spacing: FlayerSpace.sm) {
                        noticeText
                        actionRow(buttons)
                    }
                }
            }
        }
        .padding(.vertical, family == .room ? FlayerSpace.xs : FlayerMetrics.noticePaddingVertical)
        .padding(.leading, FlayerMetrics.noticePaddingHorizontal)
        .padding(.trailing, family == .room ? 0 : FlayerMetrics.noticePaddingHorizontal)
        .background(alignment: .leading) {
            if family == .room {
                Rectangle().fill(Self.rule(status)).frame(width: RoomMetrics.noticeRule)
            } else {
                RoundedRectangle(cornerRadius: FlayerRadius.notice, style: .continuous).fill(FlayerPalette.quietFill)
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel(spokenLabel)
    }

    private var noticeText: some View {
        Group {
            if let status, family != .room {
                HStack(alignment: .firstTextBaseline, spacing: FlayerSpace.sm) {
                    Image(systemName: status.symbol)
                        .flayerFont(size: textStyle.baseSize, weight: .semibold)
                        .foregroundStyle(status.tint)
                        .accessibilityHidden(true)
                    message
                }
            } else {
                message
            }
        }
        .foregroundStyle(FlayerPalette.textSecondary)
        .frame(maxWidth: .infinity, alignment: .leading)
        .fixedSize(horizontal: false, vertical: true)
        .accessibilityHidden(true)
    }

    @ViewBuilder private var message: some View {
        if let title {
            VStack(alignment: .leading, spacing: FlayerSpace.xxs) {
                Text(verbatim: title)
                    .flayerFont(size: textStyle.baseSize, weight: .semibold)
                    .foregroundStyle(FlayerPalette.textPrimary)
                if !text.isEmpty { FlayerShortText(text: text, style: textStyle) }
            }
        } else {
            FlayerShortText(text: text, style: textStyle)
        }
    }

    private func actionRow(_ buttons: [FlayerNoticeAction]) -> some View {
        HStack(spacing: FlayerMetrics.noticeGap) {
            ForEach(buttons) { item in
                FlayerCapsuleButton(title: item.title, style: item.isPrimary ? .surfacePrimary : .surfaceSecondary, size: .chip, action: item.action)
                    .flayerLayoutProbe("flayer.notice.\(item.title)")
            }
        }
        .fixedSize(horizontal: true, vertical: false)
    }
}

// MARK: - Poster tile layout measurement (tests only)

private struct FlayerReportPosterFramesKey: EnvironmentKey {
    static let defaultValue = false
}

extension EnvironmentValues {
    /// Opt-in measurement hook for layout tests; false at runtime so poster grids carry no GeometryReader overhead.
    var flayerReportPosterFrames: Bool {
        get { self[FlayerReportPosterFramesKey.self] }
        set { self[FlayerReportPosterFramesKey.self] = newValue }
    }
}

/// The poster picture frame of each `FlayerPosterTile` in global window coordinates, keyed by `title` (read by layout tests).
struct FlayerPosterPictureFrameKey: PreferenceKey {
    static let defaultValue: [String: CGRect] = [:]
    static func reduce(value: inout [String: CGRect], nextValue: () -> [String: CGRect]) {
        value.merge(nextValue()) { _, new in new }
    }
}

/// The title text frame of each `FlayerPosterTile` in global window coordinates, keyed by `title` (read by layout tests).
struct FlayerPosterTitleFrameKey: PreferenceKey {
    static let defaultValue: [String: CGRect] = [:]
    static func reduce(value: inout [String: CGRect], nextValue: () -> [String: CGRect]) {
        value.merge(nextValue()) { _, new in new }
    }
}

/// The full cell frame of each `FlayerPosterTile` in global window coordinates, keyed by `title` (read by layout tests).
struct FlayerPosterCellFrameKey: PreferenceKey {
    static let defaultValue: [String: CGRect] = [:]
    static func reduce(value: inout [String: CGRect], nextValue: () -> [String: CGRect]) {
        value.merge(nextValue()) { _, new in new }
    }
}
