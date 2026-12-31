import SwiftUI

// The top row belongs to the window, not to a page: there is one, it stays while the pages change, and so there is one search field that
// glides to the width the next page asks for. A page only says what its row holds (`roomBar`). The window's root puts the model into the
// environment and draws the row; a page that stands without a root (a panel, a test) draws the same row itself.

/// What one page puts into the window's top row.
struct RoomBarItems: Equatable {
    /// The page these belong to, and the one the drawer marks.
    var page: HomePage
    /// The width of the search field while there is room for it (`RoomMetrics.searchWidth`, `searchWidthCinema`). A page with a back
    /// button has no field: it folds into its round button beside the commands.
    var searchWidth: CGFloat = RoomMetrics.searchWidth
    /// The back button and, once the page has scrolled past its own buttons, the title and a play button.
    var detail: HomeTopRow.DetailBar?
    /// The content has moved from its place at rest.
    var scrolled = false
    /// The page's own buttons before the commands (a filter, a scan that is running). They fade with the page.
    var trailing: AnyView?
    /// Says that `trailing` is another view now. A view that follows its own model needs no new value.
    var trailingID = AnyHashable(0)
    /// The page's own field in the place of the one that opens the search (the address of a live room, the search of 影视
    /// and of the settings). It follows its own model.
    var field: AnyView?
    /// The title whose page these belong to; nil for every other page.
    var titleKey: String?

    /// Closures and views are left out: they read their page's model when they run.
    static func == (a: Self, b: Self) -> Bool {
        a.page == b.page && a.searchWidth == b.searchWidth && a.scrolled == b.scrolled && a.trailingID == b.trailingID
            && a.titleKey == b.titleKey && (a.trailing == nil) == (b.trailing == nil) && (a.field == nil) == (b.field == nil) && a.detail?.look == b.detail?.look
    }
}

extension HomeTopRow.DetailBar {
    /// What of it can be seen.
    struct Look: Equatable {
        var backTitle: String, backLabel: String
        var stickyTitle: String?, playTitle: String?
        var playEnabled: Bool
    }

    var look: Look { Look(backTitle: backTitle, backLabel: backLabel, stickyTitle: stickyTitle, playTitle: play?.title, playEnabled: play?.isEnabled == true) }
}

/// The items of the pages on screen. While one page sinks and the next comes up both are there; the newer one has the row.
@MainActor @Observable final class RoomBarModel {
    private var entries: [(owner: UUID, items: RoomBarItems)] = []
    var items: RoomBarItems? { entries.last?.items }

    /// A page that comes back without having been made again puts itself in again; one that is there already keeps what it said last.
    func add(_ owner: UUID, _ items: RoomBarItems) {
        if !entries.contains(where: { $0.owner == owner }) { set(owner, items) }
    }

    /// The row while the page of `titleKey` (nil: none) is the one shown. A page that is opened again while it still sinks comes back as
    /// it was and does not report again, so the newest entry alone would be the other page's.
    /// The settings lie over a page that stays built and goes on reporting: `settings` tells which of the two has the row.
    func items(showing titleKey: String?, settings: Bool = false) -> RoomBarItems? {
        let shown = entries.filter { ($0.items.page == .settings) == settings }
        return (shown.last { settings || $0.items.titleKey == titleKey } ?? shown.last)?.items
    }

    func set(_ owner: UUID, _ items: RoomBarItems) {
        if let index = entries.firstIndex(where: { $0.owner == owner }) { entries[index].items = items } else { entries.append((owner, items)) }
    }

    func remove(_ owner: UUID) { entries.removeAll { $0.owner == owner } }
}

private struct RoomBarModelKey: EnvironmentKey {
    static let defaultValue: RoomBarModel? = nil
}

extension EnvironmentValues {
    /// The top row of the window; nil where there is none, and a page then draws its own.
    var roomBar: RoomBarModel? {
        get { self[RoomBarModelKey.self] }
        set { self[RoomBarModelKey.self] = newValue }
    }
}

private struct RoomBarReport<Row: View>: ViewModifier {
    let items: RoomBarItems
    let row: Row
    @Environment(\.roomBar) private var bar
    @StateObject private var owner = FlayerLocal(UUID())

    @ViewBuilder func body(content: Content) -> some View {
        if let bar {
            content
                .onChange(of: items, initial: true) { _, next in bar.set(owner.value, next) }
                .onAppear { bar.add(owner.value, items) }
                .onDisappear { bar.remove(owner.value) }
        } else {
            content.overlay(alignment: .top) { row }
        }
    }
}

extension View {
    /// Puts `items` into the window's top row while this page is on screen. `standalone` is the row of a page without a window around it.
    func roomBar<Row: View>(_ items: RoomBarItems, @ViewBuilder standalone: () -> Row) -> some View {
        modifier(RoomBarReport(items: items, row: standalone()))
    }
}
