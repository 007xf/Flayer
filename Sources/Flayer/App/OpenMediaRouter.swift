import Foundation

/// The window a command asks for. `CommandID.open` ("open a file") asks for the dialog for
/// choosing media; `CommandID.options` asks for the settings window. Hotkeys and script
/// extensions reach both through `AppState.handle`.
enum CommandWindowRequest: Equatable {
    case openMedia
    case settings

    /// The window request a command makes, or nil when the command is not a window request.
    static func forCommand(_ command: CommandID) -> CommandWindowRequest? {
        switch command {
        case .open: return .openMedia
        case .options: return .settings
        default: return nil
        }
    }

    var notificationName: Notification.Name {
        switch self {
        case .openMedia: return .flayerShowOpenPanel
        case .settings: return .flayerShowSettings
        }
    }

    func post(center: NotificationCenter = .default) {
        center.post(name: notificationName, object: nil)
    }
}

/// Which open dialog a launch mode owns: the classic interface keeps the legacy panel
/// (`AppState.openFilePanel`, what its Open menu item calls), the current interface the
/// session's panel (what Command-O calls).
enum OpenMediaDialogKind: Equatable {
    case flayer
    case classic

    static func forLaunch(arguments: [String]) -> OpenMediaDialogKind {
        SettingsWindowKind.forLaunch(arguments: arguments) == .classic ? .classic : .flayer
    }
}

/// Routes every "open media" request (`CommandID.open` from hotkeys and extensions) to exactly
/// one dialog of the kind the launch mode owns, in the same way `SettingsWindowRouter` routes
/// settings requests.
struct OpenMediaRouter {
    let kind: OpenMediaDialogKind
    let showFlayer: @MainActor () -> Void
    let showClassic: @MainActor () -> Void

    @MainActor func handle() {
        switch kind {
        case .flayer: showFlayer()
        case .classic: showClassic()
        }
    }

    /// Observes `.flayerShowOpenPanel`; the request is handled on the main actor.
    func install(center: NotificationCenter = .default) -> NSObjectProtocol {
        center.addObserver(forName: .flayerShowOpenPanel, object: nil, queue: nil) { _ in
            if Thread.isMainThread {
                MainActor.assumeIsolated { self.handle() }
            } else {
                Task { @MainActor in self.handle() }
            }
        }
    }
}
