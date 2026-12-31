import Foundation

/// Which settings a launch mode owns. The current interface shows the Flayer settings in the main
/// window; the legacy AppKit window belongs to the classic interface (`--classic-ui`) only.
enum SettingsWindowKind: Equatable {
    case flayer
    case classic

    static func forLaunch(arguments: [String]) -> SettingsWindowKind {
        arguments.contains("--classic-ui") ? .classic : .flayer
    }
}

/// Routes every "show settings" request (`AppState.openSettings()` posts `.flayerShowSettings`
/// for the Options command from hotkeys and extensions, and for legacy menus) to exactly one
/// settings window of the kind the launch mode owns. The Flayer route ends in the same call as
/// the menu item and Command-comma: `FlayerSession.onShowSettings`.
struct SettingsWindowRouter {
    let kind: SettingsWindowKind
    let showFlayer: @MainActor () -> Void
    let showClassic: @MainActor () -> Void

    @MainActor func handle() {
        switch kind {
        case .flayer: showFlayer()
        case .classic: showClassic()
        }
    }

    /// Observes `.flayerShowSettings`; the request is handled on the main actor.
    func install(center: NotificationCenter = .default) -> NSObjectProtocol {
        center.addObserver(forName: .flayerShowSettings, object: nil, queue: nil) { _ in
            if Thread.isMainThread {
                MainActor.assumeIsolated { self.handle() }
            } else {
                Task { @MainActor in self.handle() }
            }
        }
    }
}
