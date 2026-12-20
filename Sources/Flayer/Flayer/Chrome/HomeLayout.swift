import CoreGraphics
import SwiftUI

/// The arithmetic of the home screen's layout, as plain functions: which of the narrow layouts a width gets, how many poster
/// columns fit and how wide a tile is, and which tile an arrow key moves to. The views only draw what this says.
enum HomeLayout {
    /// What a window width gives.
    struct Frame: Equatable {
        /// The sidebar is shown (the content beside it would be at least `homeContentBreakpoint` wide).
        var sidebarVisible: Bool
        /// The width of the content column.
        var contentWidth: CGFloat
        /// Width of the area the wall and the hero are drawn in (the content minus both side margins).
        var innerWidth: CGFloat
        var columns: Int
        /// The columns the wall would have beside the narrowest sidebar (208 pt). The "few titles" decision is taken from this and
        /// never from `columns`, so that a language with a wider sidebar does not lose the action cards (D1).
        var fewColumns: Int
        var tileWidth: CGFloat
        /// The hero carries the 接着看 strip.
        var showsContinueStrip: Bool
        /// How many posters the strip shows (0 when it is not shown): three from 860 pt of content, four from 1000, five from 1140.
        var stripCount: Int { HomeLayout.stripCount(contentWidth: contentWidth) }
        /// The hero puts its poster above its text.
        var heroStacked: Bool
        /// The hero and the wall sit under a top row that carries the mark and the four open actions.
        var compactTopRow: Bool { !sidebarVisible }
    }

    /// The layout for a window `windowWidth` wide. The sidebar hides when the content that would sit beside a sidebar of today's
    /// width is under 760 pt (so the window width at which it hides does not depend on the language); the 接着看 strip needs a
    /// content width of 860, and the hero stacks under 560. A language whose entries need a wider sidebar (`sidebarWidth`, up to
    /// 264 pt, G6) gives the content the width that is left. A sidebar the user hid (`sidebarHidden`) takes no width, whatever the
    /// window width: the top row then takes the narrow form and the content is as wide as the window.
    static func frame(windowWidth: CGFloat, sidebarWidth: CGFloat = FlayerMetrics.homeSidebarWidth, sidebarHidden: Bool = false) -> Frame {
        let sidebar = !sidebarHidden && windowWidth - FlayerMetrics.homeSidebarWidth >= FlayerMetrics.homeContentBreakpoint
        let content = sidebar ? windowWidth - max(sidebarWidth, FlayerMetrics.homeSidebarWidth) : windowWidth
        let inner = max(content - FlayerMetrics.homeMargin * 2, 1)
        let columns = columnCount(innerWidth: inner)
        let reference = sidebar ? windowWidth - FlayerMetrics.homeSidebarWidth : windowWidth
        let fewColumns = columnCount(innerWidth: max(reference - FlayerMetrics.homeMargin * 2, 1))
        return Frame(sidebarVisible: sidebar, contentWidth: content, innerWidth: inner, columns: columns, fewColumns: fewColumns,
                     tileWidth: tileWidth(innerWidth: inner, columns: columns),
                     showsContinueStrip: content >= FlayerMetrics.homeContinueStripBreakpoint,
                     heroStacked: content < FlayerMetrics.homeHeroStackBreakpoint)
    }

    /// The compact top row carries the button that shows the sidebar again: the user hid it, the window is wide enough for it, and
    /// nothing is playing. It is the menu item's condition (`FlayerMenuGate`: idle and the window fits the sidebar), seen from the
    /// row. A window too narrow for the sidebar has none to show, so the button is absent there.
    static func showsSidebarButton(windowWidth: CGFloat, sidebarWidth: CGFloat = FlayerMetrics.homeSidebarWidth, sidebarHidden: Bool, playing: Bool) -> Bool {
        sidebarHidden && !playing && frame(windowWidth: windowWidth, sidebarWidth: sidebarWidth, sidebarHidden: false).sidebarVisible
    }

    /// The posters of the 接着看 strip that fit a content column `contentWidth` wide.
    static func stripCount(contentWidth: CGFloat) -> Int {
        if contentWidth >= FlayerMetrics.homeStripFiveBreakpoint { return 5 }
        if contentWidth >= FlayerMetrics.homeStripFourBreakpoint { return 4 }
        if contentWidth >= FlayerMetrics.homeContinueStripBreakpoint { return FlayerMetrics.homeHeroNextCount }
        return 0
    }

    /// As many columns as fit with tiles of at least 132 pt and a 20 pt gap, never fewer than two.
    static func columnCount(innerWidth: CGFloat) -> Int {
        let gap = FlayerMetrics.homeTileGap
        let fit = Int(((innerWidth + gap) / (FlayerMetrics.homeTileMin + gap)).rounded(.down))
        return max(fit, FlayerMetrics.homeMinimumColumns)
    }

    /// The tiles share the width; one is never wider than 168 pt (the row then ends short of the margin).
    static func tileWidth(innerWidth: CGFloat, columns: Int) -> CGFloat {
        let gap = FlayerMetrics.homeTileGap
        let share = (innerWidth - gap * CGFloat(max(columns - 1, 0))) / CGFloat(max(columns, 1))
        return min(max(share, 1), FlayerMetrics.homeTileMax)
    }

    /// The width a wall of `count` tiles takes in a row of tiles `tileWidth` wide.
    static func wallWidth(count: Int, tileWidth: CGFloat) -> CGFloat {
        guard count > 0 else { return 0 }
        return CGFloat(count) * tileWidth + CGFloat(count - 1) * FlayerMetrics.homeTileGap
    }

    /// Whether a wall of `wallCount` titles gets the few-titles layout (the wall with the three opening actions). Decided from the
    /// window width and the minimum sidebar width, so the same window shows the same content in every language.
    static func isFewTitles(wallCount: Int, frame: Frame) -> Bool {
        HomeRules.isFewTitles(wallCount: wallCount, columns: frame.fewColumns)
    }

    /// In the few-titles layout the action cards sit beside the wall when there is room for them, otherwise below it as one row of
    /// three equal cards (`cardsRowBelowWall`); they are never left out.
    static func cardsBesideWall(innerWidth: CGFloat, wallCount: Int, tileWidth: CGFloat) -> Bool {
        wallCount > 0 && innerWidth - wallWidth(count: wallCount, tileWidth: tileWidth) - FlayerMetrics.homeFewGap >= FlayerMetrics.homeFewCardsMin
    }

    /// Below the wall the three cards stand in one row when each gets at least `homeFewCardsMin` / 2 (their captions may take two
    /// lines); in a narrower column they stand one under the other.
    static func cardsRowBelowWall(innerWidth: CGFloat) -> Bool {
        innerWidth >= FlayerMetrics.homeFewCardsMin * 2
    }

    // MARK: Scrolling

    /// Whether the content has scrolled under the top row: the distance from the content's rest position (`contentOffset` plus the
    /// top inset of the scroll view, which is where the offset starts at rest) is more than `homeScrolledThreshold`.
    static func isScrolled(contentOffsetY: CGFloat, topInset: CGFloat = 0) -> Bool {
        contentOffsetY + topInset > FlayerMetrics.homeScrolledThreshold
    }

    // MARK: Arrow keys

    enum Direction { case left, right, up, down }

    /// The tile an arrow key moves to from `index` in a wall of `count` tiles in `columns` columns, or nil when the key leaves the
    /// wall (the first row's up, the last tile's right) and the focus stays where it is. Down from a short last row lands on the
    /// last tile.
    static func neighbor(of index: Int, count: Int, columns: Int, direction: Direction) -> Int? {
        guard count > 0, index >= 0, index < count, columns > 0 else { return nil }
        switch direction {
        case .left: return index > 0 ? index - 1 : nil
        case .right: return index + 1 < count ? index + 1 : nil
        case .up: return index - columns >= 0 ? index - columns : nil
        case .down:
            if index + columns < count { return index + columns }
            let lastRowStart = (count - 1) / columns * columns
            return index < lastRowStart ? count - 1 : nil
        }
    }

    // MARK: Keeping the focused tile in view

    /// Where the scroll view must put a tile so that it is clear of the 52 pt top row (and the bottom edge), or nil when the tile is
    /// already fully inside the visible area. `tileTop` is the tile's top edge in the scroll view's own coordinates (0 at the top of
    /// what is visible), `tileHeight` its height with the caption, `viewportHeight` the visible height. The anchor is the one
    /// `ScrollViewReader.scrollTo` takes: the point of the tile that is put at the same fraction of the visible area; the value is
    /// chosen so that the tile's top edge lands just under the top row, or its bottom edge just above the bottom edge.
    static func revealAnchor(tileTop: CGFloat, tileHeight: CGFloat, viewportHeight: CGFloat) -> UnitPoint? {
        let topClear = FlayerMetrics.homeTopRowHeight + FlayerSpace.sm
        let bottomClear = FlayerSpace.lg
        let room = viewportHeight - tileHeight
        guard viewportHeight > 0, room > topClear + bottomClear else { return tileTop < topClear || tileTop + tileHeight > viewportHeight ? .center : nil }
        if tileTop < topClear { return UnitPoint(x: 0.5, y: topClear / room) }
        if tileTop + tileHeight > viewportHeight - bottomClear { return UnitPoint(x: 0.5, y: 1 - bottomClear / room) }
        return nil
    }

    /// One arrow key in the wall: the tile focus moves to and, when it is not fully visible, the scroll request that brings it in. The
    /// grid's geometry is what the view measured: its top edge in the scroll view's coordinates and its height; the row pitch follows
    /// from them (the grid's height with the gap that follows the last row, over the number of rows).
    struct KeyStep: Equatable {
        var key: String
        var anchor: UnitPoint?
    }

    static func keyStep(keys: [String], from current: String, columns: Int, direction: Direction,
                        gridTop: CGFloat, gridHeight: CGFloat, viewportHeight: CGFloat) -> KeyStep? {
        guard let index = keys.firstIndex(of: current), let next = neighbor(of: index, count: keys.count, columns: columns, direction: direction) else { return nil }
        return KeyStep(key: keys[next], anchor: revealAnchor(forIndex: next, count: keys.count, columns: columns, gridTop: gridTop, gridHeight: gridHeight, viewportHeight: viewportHeight))
    }

    /// `revealAnchor` for the tile at `index`, from the grid's geometry.
    static func revealAnchor(forIndex index: Int, count: Int, columns: Int, gridTop: CGFloat, gridHeight: CGFloat, viewportHeight: CGFloat) -> UnitPoint? {
        let rows = max((count + max(columns, 1) - 1) / max(columns, 1), 1)
        let gap = FlayerMetrics.homeTileGap
        let pitch = (gridHeight + gap) / CGFloat(rows)
        let tileHeight = max(pitch - gap, 1)
        let row = index / max(columns, 1)
        return revealAnchor(tileTop: gridTop + CGFloat(row) * pitch, tileHeight: tileHeight, viewportHeight: viewportHeight)
    }
}

/// What the wall needs of the scroll view around it: the visible height and a way to ask it to scroll a tile into view.
struct HomeWallScroll {
    var viewportHeight: CGFloat
    var scrollTo: (String, UnitPoint) -> Void
}

private struct HomeWallScrollKey: EnvironmentKey {
    static let defaultValue: HomeWallScroll? = nil
}

extension EnvironmentValues {
    var homeWallScroll: HomeWallScroll? {
        get { self[HomeWallScrollKey.self] }
        set { self[HomeWallScrollKey.self] = newValue }
    }
}
