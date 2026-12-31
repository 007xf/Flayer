import AppKit
import SwiftUI
@testable import Flayer

/// Widths at which the tests lay out the rows of the settings.
@MainActor
enum SettingsPaneTestWidths {
    /// The rows of the page in a window this wide, in the language in use: the page's own arithmetic, with the sidebar of the window and
    /// the column of categories beside the rows, or the pop-up above them.
    static func page(window: CGFloat, textScale: CGFloat = 1, overFilm: Bool = false) -> CGFloat {
        let frame = RoomLayout.frame(windowSize: CGSize(width: window, height: 760), sidebarWidth: HomeSidebar.width(textScale: textScale),
                                     sidebarHidden: overFilm)
        let column = FlayerSettingsSidebarMetrics.width(textScale: textScale)
        let beside = FlayerSettingsLayout.showsColumn(contentWidth: frame.contentWidth, innerWidth: frame.innerWidth, columnWidth: column)
        return min(frame.settingsWidth, beside ? frame.innerWidth - FlayerSettingsLayout.formLead(columnWidth: column) : frame.innerWidth)
    }

    /// The least the rows get in any window, as a page and over a film.
    static func narrowestPage(textScale: CGFloat = 1) -> CGFloat {
        stride(from: CGFloat(640), through: 1400, by: 4)
            .flatMap { [page(window: $0, textScale: textScale), page(window: $0, textScale: textScale, overFilm: true)] }.min() ?? 0
    }

    /// The two widths every row is measured at.
    static var pages: [CGFloat] { [narrowestPage(), page(window: 1180)] }
}

extension View {
    /// The form of the settings page, drawn as the page draws it.
    func settingsPageForm(width: CGFloat) -> some View { formStyle(RoomFormStyle(width: width)).flayerFamilyRoot(.room) }
}

extension NSView {
    /// The height of what the form in this host scrolls: its rows, without the empty space of a host that is higher.
    @MainActor var settingsFormHeight: CGFloat {
        func scrolls(_ view: NSView) -> [NSScrollView] { ((view as? NSScrollView).map { [$0] } ?? []) + view.subviews.flatMap(scrolls) }
        return scrolls(self).max { $0.frame.width < $1.frame.width }?.documentView?.frame.height ?? 0
    }
}
