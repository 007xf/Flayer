import AppKit
import SwiftUI

// Tokens of the surface components (sidebar row, section header, action card, poster tile, capsule button, notice) and of
// the brand pieces. Views use these names; none of them carries a loose number.

extension FlayerRadius {
    /// The square behind an action card's icon.
    static let iconTile: CGFloat = 11
    /// Inline notices.
    static let notice: CGFloat = 12
    /// The hero banner on the home screen.
    static let hero: CGFloat = 18
    /// The square behind the large empty state's icon.
    static let emptyTileLarge: CGFloat = 16
}

extension FlayerMetrics {
    // MARK: Sidebar row

    static let sidebarRowHeight: CGFloat = 34
    /// The icon's frame; the symbol is set a little smaller inside it.
    static let sidebarRowGlyph: CGFloat = 17
    static let sidebarRowSymbolSize: CGFloat = 14

    // MARK: Action card

    static let actionIconTile: CGFloat = 38
    static let actionIconSymbolSize: CGFloat = 16
    /// Horizontal card: 16 above and below, 18 at the sides.
    static let actionCardPaddingVertical: CGFloat = 16
    static let actionCardPaddingHorizontal: CGFloat = 18
    /// Vertical card (the first-launch screen): the same padding on every side.
    static let actionCardPaddingStacked: CGFloat = 20
    static let actionCardGap: CGFloat = 14

    // MARK: Capsule button and notice chip

    static let capsuleHeight: CGFloat = 34
    static let capsulePadding: CGFloat = 16
    static let capsuleGlyph: CGFloat = 12
    static let chipHeight: CGFloat = 26
    static let chipPadding: CGFloat = 12
    /// Between a capsule's glyph and its title.
    static let capsuleGap: CGFloat = 7

    /// Vertical padding that lets a button grow past its minimum height at the larger text sizes.
    static let capsuleVerticalPadding: CGFloat = 6
    static let chipVerticalPadding: CGFloat = 4

    // MARK: Rows

    /// A row of a list: 34 high on one line, 44 with a second line; the icon's frame is 17.
    static let rowHeight: CGFloat = 34
    static let rowHeightTwoLines: CGFloat = 44
    static let rowGlyph: CGFloat = 17
    static let rowSymbolSize: CGFloat = 14
    static let rowCheckmarkSize: CGFloat = 11

    // MARK: Group label

    /// Above and below a group label (a compact section header).
    static let groupLabelTop: CGFloat = 16
    static let groupLabelBottom: CGFloat = 6

    // MARK: Fields

    /// A hairline stroke (badges, raised segments).
    static let hairlineWidth: CGFloat = 0.5

    /// The leading symbol and the clear button of a field.
    static let fieldSymbolSize: CGFloat = 12

    // MARK: Empty state

    /// Between the icon square, the title, the caption and the capsule of a composed empty state.
    static let emptyStateGap: CGFloat = 10
    static let emptyStateMinHeight: CGFloat = 220
    /// The large empty state (a container of at least `emptyStateLargeContainer`): icon square, its symbol, and the gap to the text.
    static let emptyTileLarge: CGFloat = 56
    static let emptyTileLargeSymbolSize: CGFloat = 24
    static let emptyStateLargeGap: CGFloat = 14
    static let emptyStateLargeContainer = CGSize(width: 480, height: 320)

    // MARK: Floating panels

    /// The window background at this opacity over a material: a floating panel over the home surface. Fully opaque: at 96 % the
    /// poster wall showed through rows and chips (the palette over home); a material blurs, a flat fill does not hide.
    static let panelSurfaceOpacity: Double = 1.0
    /// The dim behind a panel over the home surface: black at 20 % in light, 40 % in dark.
    static let panelDimLight: Double = 0.20
    static let panelDimDark: Double = 0.40

    // MARK: Small glyphs and marks

    /// No text on a surface or in the inspector is smaller than this (equaliser labels, chevrons, check glyphs).
    static let minimumTextSize: CGFloat = 11

    static let badgeHeight: CGFloat = 18
    static let badgeGlyph: CGFloat = 10
    static let liveDot: CGFloat = 7
    static let segmentedHeight: CGFloat = 26
    static let chipDot: CGFloat = 8
    static let sliderReset: CGFloat = 11

    // MARK: Poster tile

    /// Width over height of a poster.
    static let posterAspect: CGFloat = 2.0 / 3.0
    /// A prominent capsule button under the pointer.
    static let capsuleHoverOpacity: Double = 0.88
    static let posterProgressHeight: CGFloat = 3
    static let posterProgressInset: CGFloat = 8
    static let posterProgressGradientHeight: CGFloat = 28
    static let posterProgressControlClearance = posterProgressInset + posterProgressHeight + FlayerSpace.xs
    static let posterBadge: CGFloat = 18
    static let posterBadgeInset: CGFloat = 7
    static let posterBadgeGlyph: CGFloat = 10
    static let posterPlaceholderGlyph: CGFloat = 26
    /// The outline of a selected tile's picture (drive browser) and the white ring of the "never watched" dot.
    static let selectionOutlineWidth: CGFloat = 2
    static let unwatchedDotRing: CGFloat = 1.5
    /// Hover lifts a tile by 3 %.
    static let posterLiftScale: CGFloat = 1.03
    /// Between the poster and its title, and between the title and the caption.
    static let posterTextGap: CGFloat = 7
    static let posterCaptionGap: CGFloat = 2
    /// Width of the tiles in the design gallery (the home screen's wall uses 132 to 168).
    static let galleryTileWidth: CGFloat = 132

    // MARK: Notice and section header

    static let noticePaddingVertical: CGFloat = 10
    static let noticePaddingHorizontal: CGFloat = 14
    static let noticeGap: CGFloat = 12
    static let sectionHeaderGap: CGFloat = 10

    // MARK: Brand

    /// The simplified cut of the mark is used up to this size (points), the full cut above it.
    static let brandSimplifiedMaxSize: CGFloat = 28
    static let sidebarBrandMark: CGFloat = 32
    static let sidebarBrandGap: CGFloat = 5
    static let sidebarBrandBottom: CGFloat = 16
    /// The sidebar wordmark is set at the height of 25 pt type.
    static let sidebarWordmarkType: CGFloat = 25
    static let firstLaunchMark: CGFloat = 104
    /// The large cut in the offscreen design picture is set at the height of this type size; the launch moment flies the small cut.
    static let launchWordmarkType: CGFloat = 52
}

extension FlayerShadow {
    /// A poster resting on a surface (y 6, radius 16, black 14 %).
    static let poster = FlayerShadow(opacity: 0.14, radius: 16, y: 6)
    /// The same poster lifted by the pointer.
    static let posterLifted = FlayerShadow(opacity: 0.26, radius: 22, y: 10)
    /// The poster inside the hero banner.
    static let heroPoster = FlayerShadow(opacity: 0.50, radius: 34, y: 14)
}

extension FlayerPalette {
    /// Fixed colours for controls and type that sit on imagery (the hero banner, a poster): independent of the appearance.
    enum OnImage {
        static let text = Color.white
        static let textSecondary = Color.white.opacity(0.72)
        static let primaryFill = Color.white
        static let primaryFillHover = Color.white.opacity(0.88)
        static let primaryText = Color(hex: 0x111111)
        static let secondaryFill = Color.white.opacity(0.16)
        static let secondaryFillHover = Color.white.opacity(0.24)
        static let secondaryStroke = Color.white.opacity(0.18)
        /// Text of a disabled button on imagery.
        static let disabledText = Color.white.opacity(0.45)
        /// Unfilled part of the hero's progress bar; the played part is white.
        static let progressTrack = Color.white.opacity(0.28)
        /// The finished mark on a poster.
        static let badgeFill = Color.black.opacity(0.45)
        static let badgeGlyph = Color.white

        /// The hero's scrim, left to right: black 72 % at the left edge, 52 % at 45 % of the width, 30 % at 72 %, 56 % at the right edge.
        /// The left part, where the text column is, is never lighter than 52 % black.
        static let heroScrimStops: [Gradient.Stop] = [
            .init(color: Color.black.opacity(0.72), location: 0),
            .init(color: Color.black.opacity(0.52), location: 0.45),
            .init(color: Color.black.opacity(0.30), location: 0.72),
            .init(color: Color.black.opacity(0.56), location: 1),
        ]
        static let heroScrim = LinearGradient(stops: heroScrimStops, startPoint: .leading, endPoint: .trailing)
        /// What the hero's blurred poster lies on. The poster is graded so that even a pure white or pure yellow one stays dark enough
        /// under the scrim for 4.5:1 text (checked by a test).
        static let heroBase = Color.black
        /// The finished-tile corner and the white of the hero's text, as plain values for the contrast check.
        static let heroTextSecondaryOpacity = 0.72
    }
}

private struct FlayerHoverOverrideKey: EnvironmentKey {
    static let defaultValue: Bool? = nil
}

extension EnvironmentValues {
    /// Forces the hover state of the surface components (rows, cards, tiles, chips). Only the design gallery sets it, so
    /// that the offscreen snapshot can show the hover look; the app never does.
    var flayerHoverOverride: Bool? {
        get { self[FlayerHoverOverrideKey.self] }
        set { self[FlayerHoverOverrideKey.self] = newValue }
    }
}

private struct FlayerCountdownNowKey: EnvironmentKey {
    static let defaultValue: Date? = nil
}

extension EnvironmentValues {
    /// Freezes the clock of the auto-advance countdown. Only the snapshot gallery sets it, so that the picture of the
    /// countdown always shows the same number; the app never does and the countdown follows the real time.
    var flayerCountdownNow: Date? {
        get { self[FlayerCountdownNowKey.self] }
        set { self[FlayerCountdownNowKey.self] = newValue }
    }
}

extension FlayerPalette {
    /// The dim behind a floating panel over the home surface (nothing playing), by appearance.
    static let panelDim = Color(nsColor: NSColor(name: nil) { appearance in
        let dark = appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
        return NSColor.black.withAlphaComponent(dark ? FlayerMetrics.panelDimDark : FlayerMetrics.panelDimLight)
    })
}
