import Foundation

/// ⌘F on the 影视 page (UI spec 1.2): it focuses the page's search field instead of opening 简索. ⌘F is the main menu's key for 简索…, and
/// whether a hidden button's shortcut or the menu's key equivalent wins is a matter of the responder chain that a test cannot show. So the
/// page registers no shortcut of its own: the menu action asks `FlayerSession.presentQuickSearch()`, which decides here, and the page
/// reacts to `FlayerUIState.vodSearchFocus`.
enum VodSearchShortcut {
    /// One shared search field stays mounted above every segment. Focusing it never selects another segment.
    @MainActor static func focusField(_ ui: FlayerUIState) { ui.vodSearchFocus += 1 }

    /// The page's field takes ⌘F while the page is the one on screen: the section is on, its page is the home column's page, nothing plays,
    /// no overlay is open and no detail layer covers the page.
    static func focusesPageField(route: HomeRoute, vodEnabled: Bool, hasMedia: Bool, detailOpen: Bool, overlayActive: Bool) -> Bool {
        route == .vod && vodEnabled && !hasMedia && !detailOpen && !overlayActive
    }
}

extension FlayerSession {
    /// ⌘F (and the menu's 简索…): the search field of the settings or of the 影视 page when they are on screen, 简索 otherwise.
    func presentQuickSearch() {
        if focusSettingsSearch() { return }
        let enabled = (attachedPreferences ?? FlayerPreferencesStore.shared).value.vodEnabled
        if VodSearchShortcut.focusesPageField(route: ui.navigation.route, vodEnabled: enabled, hasMedia: filmIsHere,
                                              detailOpen: hasVodLoaded && vod.selectedTitle != nil, overlayActive: ui.overlay != .none) {
            VodSearchShortcut.focusField(ui)
        } else {
            ui.overlay = .quickSearch(.files)
        }
    }
}
