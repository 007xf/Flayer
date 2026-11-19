import Foundation

/// Which catalog commands the interface offers where a user chooses a command: the command palette, the menu
/// tab of quick search, the right-click menu and the 全部功能 menu. Only commands that work on macOS are
/// listed (implemented, or partially implemented but usable); commands that are planned or do not apply to
/// macOS stay in the catalog data and are simply not offered. The status of a partial command lives in the
/// documentation, not on screen.
enum FlayerCommandListing {
    static func isListed(_ availability: FlayerCommandAvailability) -> Bool { availability.isUsable }

    static func listed(_ entries: [FlayerCommandEntry]) -> [FlayerCommandEntry] {
        entries.filter { isListed($0.availability) }
    }

    /// `catalog` split into what is listed and what is hidden, for diagnostics and tests.
    static func counts(_ entries: [FlayerCommandEntry]) -> (listed: Int, hidden: Int) {
        let listed = entries.lazy.filter { isListed($0.availability) }.count
        return (listed, entries.count - listed)
    }
}
