import SwiftUI

/// Sizes of the 影视 section (UI spec 1). They are named here, in the section's own file, and `FlayerTokens.swift` is left alone.
extension FlayerMetrics {
    /// The search field of the 影视 page in the wide layout: it holds the German placeholder and eight Chinese characters of input.
    static let vodSearchFieldWidth: CGFloat = 260
    /// Under this width of the page's column the page takes its narrow layout (the source button becomes an icon, the field a row of its own).
    static let vodNarrowBreakpoint: CGFloat = 720
    /// Poster blocks the skeleton draws while a search waits.
    static let vodSkeletonCount = 12
    /// Height of one bar under a skeleton poster (the drive browser's skeleton bar is this high).
    static let vodSkeletonBarHeight: CGFloat = 10
    /// What the empty states leave out of the window's height: the header, the summary and the margins above and below them.
    static let vodEmptyAreaReserve: CGFloat = 150
    /// The least height an empty state's area has, in a short window.
    static let vodEmptyAreaMinHeight: CGFloat = 260
    /// The height of the area while nothing is drawn in it (a search within its first 600 ms): a placeholder that keeps the page's frame.
    static let vodBlankAreaHeight: CGFloat = 1
}

// Sizes of the detail layer and the player's line menu (UI spec 1.3, 1.4).
extension FlayerMetrics {
    /// The poster of the detail card: `posterWidth * 1.4`, which keeps the card's proportions without taking the text's room.
    static let vodDetailPosterWidth: CGFloat = 184
    /// Under this inner width of the column the card puts its poster above the title (the poster takes `posterWidth`).
    static let vodDetailCompactBreakpoint: CGFloat = 560
    /// An episode button holds three digits and the watch mark; 36 pt high is easy to hit and does not make the grid heavy.
    static let vodEpisodeButtonMinWidth: CGFloat = 52
    static let vodEpisodeButtonHeight: CGFloat = 36
    /// The longest an episode button with a name (not a number) grows; the name is cut at its end beyond it.
    static let vodEpisodeNamedMaxWidth: CGFloat = 160
    /// The watched mark's glyph size on an episode button.
    static let vodEpisodeMarkSize: CGFloat = 9
    /// The thickness of the progress line along the bottom edge of an episode button.
    static let vodEpisodeProgressHeight: CGFloat = 2
    /// The width of the panel that holds the lines and the episodes over the video.
    static let vodLinePanelWidth: CGFloat = 560
}

extension FlayerMetrics {
    /// The poster behind the detail card: scaled up this much and blurred this far, under the panel fill.
    static let vodDetailBackdropScale: CGFloat = 1.4
    static let vodDetailBackdropBlur: CGFloat = 36
    /// The most the panel over the video grows before its lines and episodes scroll.
    static let vodLinePanelMaxHeight: CGFloat = 520
    /// The skeleton of the overview: two bars, the second shorter.
    static let vodOverviewSkeletonBar: CGFloat = 12
}

extension FlayerMetrics {
    /// An episode button the line does not carry.
    static let vodEpisodeDisabledOpacity: Double = 0.4
}

// Sizes of the source manager sheet (UI spec 1.5).
extension FlayerMetrics {
    /// The sheet is as wide as the other utility panels.
    static let vodSourceSheetWidth: CGFloat = 520
    /// It grows with the list up to this height; the form scrolls beyond it.
    static let vodSourceSheetMaxHeight: CGFloat = 560
    static let vodSourceSheetMinHeight: CGFloat = 400
    /// The title, the add section and the footer, without any source row.
    static let vodSourceSheetBase: CGFloat = 330
    /// One source row (two lines of text).
    static let vodSourceSheetRow: CGFloat = 52
    /// The room the test result of a row may take before its text is cut (the longest reason in German).
    static let vodSourceResultMaxWidth: CGFloat = 180
}

// The test spinner of a source row in a picture.
extension FlayerMetrics {
    static let vodBusySpinnerSize: CGFloat = 12
    static let vodBusySpinnerLine: CGFloat = 1.5
    static let vodBusySpinnerArc: CGFloat = 0.75
    /// The right inset of the sheet's footer: the buttons inside the grouped form's cards end this far from the sheet's edge, and 完成 ends there too.
    static let vodSourceSheetFooterInset: CGFloat = 30
}
