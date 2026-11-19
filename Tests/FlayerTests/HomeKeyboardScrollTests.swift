import SwiftUI
import Testing
@testable import Flayer

/// Keyboard movement through the wall must keep the focused tile in view, under the 52 pt top row. The view asks the scroll view
/// to scroll with the anchor `HomeLayout.keyStep` returns (the request that `ScrollViewReader.scrollTo` gets); these tests drive
/// that decision with a wall of 120 titles and a scroll offset that follows each request, the way the scroll view would.
/// Not covered here: the real focus engine and the lazy grid's own building of tiles (a screen check).
@Suite("Home wall keyboard scrolling")
struct HomeKeyboardScrollTests {
    private let columns = 6
    private let keys = (0..<120).map { "title-\($0)" }
    private let viewport: CGFloat = 700
    private let tileHeight: CGFloat = 250
    private var pitch: CGFloat { tileHeight + FlayerMetrics.homeTileGap }
    private var rows: Int { keys.count / columns }
    private var gridHeight: CGFloat { CGFloat(rows) * pitch - FlayerMetrics.homeTileGap }
    private let gridContentTop: CGFloat = 340

    private var topClear: CGFloat { FlayerMetrics.homeTopRowHeight + FlayerSpace.sm }
    private var bottomClear: CGFloat { FlayerSpace.lg }

    /// The scroll offset after the scroll view honours `anchor` for the tile at `index`: the anchor point of the tile meets the same
    /// fraction of the visible area.
    private func scrolled(by anchor: UnitPoint, index: Int) -> CGFloat {
        let tileTop = gridContentTop + CGFloat(index / columns) * pitch
        return tileTop + anchor.y * tileHeight - anchor.y * viewport
    }

    private func step(from key: String, _ direction: HomeLayout.Direction, offset: CGFloat) -> HomeLayout.KeyStep? {
        HomeLayout.keyStep(keys: keys, from: key, columns: columns, direction: direction, gridTop: gridContentTop - offset,
                           gridHeight: gridHeight, viewportHeight: viewport)
    }

    private func visibleTop(of key: String, offset: CGFloat) -> CGFloat {
        gridContentTop + CGFloat(keys.firstIndex(of: key)! / columns) * pitch - offset
    }

    @Test func movingDownPastTheBuiltRowsScrollsEachNewRowIntoViewAndReachesTheLastTile() {
        var offset: CGFloat = 0
        var key = keys[0]
        var requests = 0
        for _ in 0..<(rows - 1) {
            let next = step(from: key, .down, offset: offset)
            #expect(next != nil, "down moves from \(key)")
            guard let next else { return }
            if let anchor = next.anchor {
                requests += 1
                offset = scrolled(by: anchor, index: keys.firstIndex(of: next.key)!)
            }
            key = next.key
            let top = visibleTop(of: key, offset: offset)
            #expect(top >= topClear - 0.5 && top + tileHeight <= viewport - bottomClear + 0.5, "\(key) is in the clear area (top \(top))")
        }
        #expect(key == keys[114], "the first tile of the last row after 19 presses from the first row")
        #expect(requests > 10, "the rows below the fold each asked for a scroll (\(requests))")
        #expect(step(from: key, .down, offset: offset) == nil, "there is nothing below the last row")
    }

    @Test func movingUpScrollsTheTileUnderTheTopRowClearOfIt() {
        var offset = gridContentTop + CGFloat(rows - 1) * pitch - topClear   // the last row at the top edge of the clear area
        var key = keys[119]
        for _ in 0..<(rows - 1) {
            guard let next = step(from: key, .up, offset: offset) else { Issue.record("up from \(key)"); return }
            if let anchor = next.anchor { offset = scrolled(by: anchor, index: keys.firstIndex(of: next.key)!) }
            key = next.key
            #expect(visibleTop(of: key, offset: offset) >= topClear - 0.5, "\(key) is not under the 52 pt row")
        }
        #expect(key == keys[5])
    }

    @Test func aTileThatIsFullyVisibleDoesNotScroll() {
        let anchor = HomeLayout.revealAnchor(tileTop: 300, tileHeight: tileHeight, viewportHeight: viewport)
        #expect(anchor == nil)
        #expect(HomeLayout.revealAnchor(tileTop: topClear - 1, tileHeight: tileHeight, viewportHeight: viewport) != nil, "one point under the top row's clearance")
        #expect(HomeLayout.revealAnchor(tileTop: viewport - tileHeight, tileHeight: tileHeight, viewportHeight: viewport) != nil, "its bottom touches the edge")
    }

    @Test func sidewaysMovesInsideARowDoNotScrollWhenTheRowIsInView() {
        let next = step(from: keys[2], .right, offset: 0)
        #expect(next?.key == keys[3])
        #expect(next?.anchor == nil, "the first row sits at 340 in a 700 pt view")
    }

    @Test func theAnchorsAreFractionsAndTheSameCodeServesTheRecentPlayedPageAndTheHomePage() {
        // Both pages build their wall with `HomeWallSection` -> `HomeWallGrid`; the decision above depends only on the grid's frame.
        let anchor = HomeLayout.revealAnchor(tileTop: -80, tileHeight: tileHeight, viewportHeight: viewport)
        #expect(anchor != nil && (0...1).contains(anchor!.y))
        let tiny = HomeLayout.revealAnchor(tileTop: -80, tileHeight: tileHeight, viewportHeight: 200)
        #expect(tiny == .center, "a viewport too short for the tile and both margins centres it")
    }
}
