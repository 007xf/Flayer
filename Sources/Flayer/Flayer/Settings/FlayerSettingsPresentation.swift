import AppKit
import SwiftUI

// Where the settings are shown. They have no window of their own: while nothing plays they are a page of the main window, and over a
// film they lie on the picture, which goes on underneath.

/// The one way to the settings, whoever asks: a menu, a page, an error card or a window of its own.
/// (The name is from the time when they were a window; callers outside this folder still use it.)
@MainActor
enum FlayerSettingsWindowController {
    private static var current: FlayerSettingsState?

    /// The state of the page. It outlives the page, so the category and the search are still there when the settings are opened again.
    static func state(for session: FlayerSession) -> FlayerSettingsState {
        if let current, current.session === session { return current }
        let state = FlayerSettingsState(session: session)
        current = state
        return state
    }

    /// Snapshots and tests: the page shows this state.
    static func use(_ state: FlayerSettingsState?) { current = state }

    static func show(pane: FlayerSettingsPane? = nil, session: FlayerSession) {
        show(page: pane.map(FlayerSettingsPage.pane), session: session)
    }

    /// `focus` names one control on the page that is scrolled into view and briefly marked. The window comes to the front: the request may
    /// come from a tool window or from the menu bar.
    static func show(page: FlayerSettingsPage?, focus: FlayerSettingsFocus? = nil, session: FlayerSession) {
        session.enterSettings(page: page, focus: focus)
        guard let window = session.window else { return }
        FlayerWindowRaise.raise(window)
        NSApp.activate(ignoringOtherApps: true)
    }
}

@MainActor
extension FlayerSession {
    /// The settings are what the main window shows and what its keys are for.
    var settingsOnScreen: Bool { ui.settingsOnScreen(hasMedia: filmIsHere) }

    /// Shows the settings in the window as it is, without raising it. nil keeps the category that was open last.
    func enterSettings(page: FlayerSettingsPage? = nil, focus: FlayerSettingsFocus? = nil) {
        let state = FlayerSettingsWindowController.state(for: self)
        if let page { state.selection = page }
        state.focus = focus
        // The mini player is too small for them, and a window on the desktop takes no clicks.
        if ui.isDesktopMode { onWindowCommand?(.toggleDesktopMode) }
        if ui.isMiniMode { onWindowCommand?(.toggleMini) }
        // An open drawer or popover belongs to the page that is about to go behind them.
        ui.roomCover.closeDrawer()
        ui.roomCover.closePopovers()
        // The film may have ended under them: the layer that is there stays the one that is used.
        if ui.overlay == .settings { return }
        if ui.settingsUnderPalette {
            ui.overlay = .settings
            return
        }
        // On the way back to the room the film is still loaded, but it is the page that will be there.
        if ui.roomMove == .entering || filmIsHere {
            state.behind = Self.returnsAfterSettings(ui.overlay) ? ui.overlay : .none
            ui.overlay = .settings
            ui.noteActivity()
        } else {
            ui.overlay = .none
            ui.navigation.openSettings()
        }
    }

    /// Back to where the settings were opened from: the page, or the film (and the panel over it that has a button to the settings). When the
    /// film has ended under them, the page behind it. `forGood`: the window is about to become too small, or to take no clicks, for a panel.
    func leaveSettings(forGood: Bool = false) {
        let lieOnTheFilm = ui.overlay == .settings || ui.settingsUnderPalette
        if lieOnTheFilm {
            let state = FlayerSettingsWindowController.state(for: self)
            let panel = filmIsHere && !forGood ? state.behind : .none
            state.behind = .none
            ui.settingsUnderPalette = false
            ui.overlay = panel
            if filmIsHere { return }
        }
        guard ui.navigation.closeSettings() || lieOnTheFilm else { return }
        // The page they were opened from may have been switched off in them.
        let preferences = (attachedPreferences ?? FlayerPreferencesStore.shared).value
        let page = CinemaPageAccess.page(VodAvailability.page(ui.navigation.route.page, vodEnabled: preferences.vodEnabled),
                                         cinemaEnabled: preferences.allowsLocal(.cinema))
        if page != ui.navigation.route.page { ui.navigation.select(page) }
    }

    /// The film ended or was closed under the settings. They stay as they are; only the panel that waited over that film is gone.
    func settingsLostTheFilm() {
        guard !hasMedia else { return }
        FlayerSettingsWindowController.state(for: self).behind = .none
    }

    /// ⌘F while the settings are on screen: the cursor goes into their own search field. Returns false when they are not.
    func focusSettingsSearch() -> Bool {
        guard settingsOnScreen || ui.settingsUnderPalette else { return false }
        if ui.settingsUnderPalette { ui.overlay = .none }
        FlayerSettingsWindowController.state(for: self).searchFocus += 1
        return true
    }

    /// Escape on the settings, one thing at a time: `giveUpField` ends the editing of a text field, then the search is cleared, then the
    /// settings are left.
    func escapeSettings(editing: Bool, giveUpField: () -> Void) {
        if editing { return giveUpField() }
        let state = FlayerSettingsWindowController.state(for: self)
        if !state.search.isEmpty { state.search = "" } else { leaveSettings() }
    }

    /// The panels over a film that have a button to the settings and are still wanted afterwards.
    private static func returnsAfterSettings(_ overlay: FlayerOverlay) -> Bool { overlay == .translate || overlay == .nasBrowser }
}
