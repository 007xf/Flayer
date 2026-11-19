import SwiftUI
import AppKit

@main
struct FlayerApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    @StateObject private var app = AppState.shared

    var body: some Scene {
        WindowGroup("Flayer") {
            PlayerRootView()
                .environmentObject(app)
                .frame(minWidth: 720, minHeight: 420)
                .onDisappear { app.settings.flush() }
        }
        .windowStyle(.hiddenTitleBar)
        .commands {
            PlayerCommands(app: app)
        }

        Settings {
            SettingsView()
                .environmentObject(app)
        }
    }
}

struct PlayerCommands: Commands {
    @ObservedObject var app: AppState

    var body: some Commands {
        CommandGroup(after: .newItem) {
            Button(Localization.shared.t("menu.openFile")) { app.openFilePanel() }
                .keyboardShortcut("o", modifiers: .command)
            Button(Localization.shared.t("menu.openURL")) { app.openURLPanel() }
                .keyboardShortcut("u", modifiers: .command)
        }
        CommandMenu(Localization.shared.t("menu.playback")) {
            Button(Localization.shared.t("menu.playPause")) { app.playPause() }
                .keyboardShortcut(.space, modifiers: [])
            Button(Localization.shared.t("menu.stop")) { app.stop() }
            Divider()
            Button(Localization.shared.t("menu.next")) { app.playNext() }
            Button(Localization.shared.t("menu.previous")) { app.playPrevious() }
            Divider()
            Button(Localization.shared.t("menu.snapshot")) { app.snapshot() }
                .keyboardShortcut("s", modifiers: [.command, .shift])
        }
        CommandMenu(Localization.shared.t("menu.view")) {
            Button(Localization.shared.t("menu.fullscreen")) { app.toggleFullscreen() }
                .keyboardShortcut("f", modifiers: [.command, .control])
            Button(Localization.shared.t("menu.playlist")) { app.togglePlaylist() }
                .keyboardShortcut("p", modifiers: [.command, .shift])
            Button(Localization.shared.t("menu.miniPlayer")) { app.toggleMiniPlayer() }
            Divider()
            Button(Localization.shared.t("menu.settings")) { app.openSettings() }
                .keyboardShortcut(",", modifiers: .command)
        }
    }
}

extension AppState {
    public func openFilePanel() {
        let panel = NSOpenPanel()
        panel.allowsMultipleSelection = true
        panel.canChooseDirectories = false
        panel.canChooseFiles = true
        panel.begin { [weak self] response in
            guard response == .OK else { return }
            Task { @MainActor in self?.openFiles(panel.urls) }
        }
    }

    public func openURLPanel() {
        let alert = NSAlert()
        alert.messageText = Localization.shared.t("dialog.openURL")
        let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 420, height: 24))
        field.placeholderString = "https://"
        alert.accessoryView = field
        alert.addButton(withTitle: Localization.shared.t("button.ok"))
        alert.addButton(withTitle: Localization.shared.t("button.cancel"))
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        openURL(field.stringValue)
    }
}
