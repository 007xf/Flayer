import SwiftUI

// Sizes of the live browser, the drive browser and the inspector's restyled parts (design stage C4, lane for the browsers).
// Kept apart from the shared token files so that the lanes of the stage merge without touching each other.

extension FlayerMetrics {
    // MARK: Live browser

    /// The start page's column.
    static let liveStartColumnWidth: CGFloat = 920
    /// The paragraph under the start page's title.
    static let liveStartTextWidth: CGFloat = 640
    /// Smallest platform card; the grid adds columns as the window widens.
    static let livePlatformCardMinimum: CGFloat = 200
    static let livePlatformCardHeight: CGFloat = 52
    static let livePlatformCardGap: CGFloat = 12
    /// 常用: the large tiles of the platforms opened lately (smallest tile, height, brand dot above the name), at most `liveRecentLimit`.
    static let liveRecentTileMinimum: CGFloat = livePlatformCardMinimum
    static let liveRecentTileHeight: CGFloat = 84
    static let liveRecentDot: CGFloat = 34
    static let liveRecentLimit = 8
    /// 全部平台: the disclosure row that folds the full grid away while there are recent platforms.
    static let liveDisclosureRowHeight: CGFloat = 34
    /// The load-error view's text never runs wider than this.
    static let liveErrorTextWidth: CGFloat = 520

    // MARK: Drive browser

    /// The add forms and the empty state sit in a column of this width.
    static let driveFormColumnWidth: CGFloat = 420
    /// The sidebar of the drive browser.
    static let driveSidebarWidth: CGFloat = 220
    /// The panel itself (a layout, not a window minimum).
    static let driveBrowserWidth: CGFloat = 860
    static let driveBrowserHeight: CGFloat = 560
    /// Header glyph of the panel title.
    static let driveHeaderGlyph: CGFloat = 17

    // MARK: Inspector

    /// A thumbnail in the playlist's picture rows.
    static let inspectorThumbRadius: CGFloat = FlayerRadius.control
    static let inspectorStatusGlyph: CGFloat = 12
}
