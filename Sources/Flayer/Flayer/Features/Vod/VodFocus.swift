import SwiftUI

// Keyboard movement inside the 影视 detail layer (UI spec 1.3): the arrow keys move between the line rows (up and down) and across the
// episode grid (all four). The page's poster grid remembers the poster that opened a title, and the focus goes back to it when the layer closes.

enum VodArrow: Equatable {
    case up, down, left, right
}

enum VodFocusMove {
    /// Where an arrow key moves the focus among `count` items laid out in rows of `columns` (one column is a list). Items the `isEnabled`
    /// test refuses are passed over. nil: there is nowhere to go (the key is not handled, the focus stays).
    static func target(from index: Int, arrow: VodArrow, count: Int, columns: Int, isEnabled: (Int) -> Bool = { _ in true }) -> Int? {
        let columns = max(columns, 1)
        guard count > 0, (0..<count).contains(index) else { return nil }
        let step: Int
        switch arrow {
        case .left: step = -1
        case .right: step = 1
        case .up: step = -columns
        case .down: step = columns
        }
        var next = index + step
        while (0..<count).contains(next) {
            if isEnabled(next) { return next }
            next += step
        }
        // Down from a row that has no item below it: the last item, when the last row is a later row than this one.
        if arrow == .down, columns > 1, index / columns < (count - 1) / columns, isEnabled(count - 1) { return count - 1 }
        return nil
    }

    /// The columns an adaptive grid of `minimum`-wide items with `spacing` between them has in `width` points.
    static func columns(width: CGFloat, minimum: CGFloat, spacing: CGFloat) -> Int {
        guard width > 0, minimum > 0 else { return 1 }
        return max(1, Int(((width + spacing) / (minimum + spacing)).rounded(.down)))
    }

    static func arrow(of key: KeyEquivalent) -> VodArrow? {
        switch key {
        case .upArrow: return .up
        case .downArrow: return .down
        case .leftArrow: return .left
        case .rightArrow: return .right
        default: return nil
        }
    }
}

/// A request to put the focus back on a poster of the page: the card that opened the layer that has just closed.
struct VodFocusRestore: Equatable {
    var id: String
    var serial: Int
}

enum VodFocusRules {
    /// The poster that gets the focus when the detail layer closes: the card that opened it, while the page still shows that card.
    static func posterToRestore(opened: String?, shown: [String]) -> String? {
        guard let opened, shown.contains(opened) else { return nil }
        return opened
    }
}
