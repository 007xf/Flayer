import AppKit
import UniformTypeIdentifiers

// MARK: - Settings window (native AppKit)
//
// Preferences window with the classic option groups as tabs.
// Part of the pure-AppKit UI variant (the SwiftUI variant lives in
// Sources/Flayer/UISwiftUI and is excluded from the SwiftPM build).

@MainActor
final class SettingsWindowController: NSWindowController {
    private let app: AppState
    private let tabView = NSTabView()
    private var actions: SettingsActions!

    init(app: AppState) {
        self.app = app
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 900, height: 620),
            styleMask: [.titled, .closable, .miniaturizable, .resizable],
            backing: .buffered,
            defer: false
        )
        window.title = "Preferences"
        window.minSize = NSSize(width: 840, height: 540)
        window.isReleasedWhenClosed = false
        window.center()
        super.init(window: window)
        self.actions = SettingsActions(app: app)
        self.actions.controller = self
        buildUI()
        reloadTabs()
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    // MARK: Layout

    private func buildUI() {
        guard let window else { return }

        tabView.translatesAutoresizingMaskIntoConstraints = false
        tabView.tabViewType = .topTabsBezelBorder

        let resetButton = SettingsUI.button(L("settings.reset", "Restore defaults")) { [weak self] in
            self?.confirmReset()
        }
        let importButton = SettingsUI.button(L("settings.import", "Import…")) { [weak self] in
            self?.importSettings()
        }
        let exportButton = SettingsUI.button(L("settings.export", "Export…")) { [weak self] in
            self?.exportSettings()
        }
        let versionLabel = SettingsUI.label("Flayer " + AppInfo.version, size: 10, color: .secondaryLabelColor)
        let spacer = NSView()
        spacer.setContentHuggingPriority(.defaultLow, for: .horizontal)

        let footer = NSStackView(views: [resetButton, importButton, exportButton, spacer, versionLabel])
        footer.orientation = .horizontal
        footer.alignment = .centerY
        footer.spacing = 8
        footer.edgeInsets = NSEdgeInsets(top: 8, left: 14, bottom: 8, right: 14)
        footer.translatesAutoresizingMaskIntoConstraints = false

        let separator = NSBox()
        separator.boxType = .separator
        separator.translatesAutoresizingMaskIntoConstraints = false

        let contentView = NSView()
        contentView.addSubview(tabView)
        contentView.addSubview(separator)
        contentView.addSubview(footer)
        NSLayoutConstraint.activate([
            tabView.leadingAnchor.constraint(equalTo: contentView.leadingAnchor, constant: 10),
            tabView.trailingAnchor.constraint(equalTo: contentView.trailingAnchor, constant: -10),
            tabView.topAnchor.constraint(equalTo: contentView.topAnchor, constant: 10),
            tabView.bottomAnchor.constraint(equalTo: separator.topAnchor, constant: -8),
            separator.leadingAnchor.constraint(equalTo: contentView.leadingAnchor),
            separator.trailingAnchor.constraint(equalTo: contentView.trailingAnchor),
            separator.bottomAnchor.constraint(equalTo: footer.topAnchor),
            footer.leadingAnchor.constraint(equalTo: contentView.leadingAnchor),
            footer.trailingAnchor.constraint(equalTo: contentView.trailingAnchor),
            footer.bottomAnchor.constraint(equalTo: contentView.bottomAnchor)
        ])
        window.contentView = contentView

        NotificationCenter.default.addObserver(
            forName: NSWindow.willCloseNotification,
            object: window,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in self?.app.settings.flush() }
        }
    }

    // MARK: Tabs

    func reloadTabs() {
        let previousIndex: Int
        if let selected = tabView.selectedTabViewItem, tabView.numberOfTabViewItems > 0 {
            previousIndex = tabView.indexOfTabViewItem(selected)
        } else {
            previousIndex = 0
        }
        for item in tabView.tabViewItems {
            tabView.removeTabViewItem(item)
        }
        for definition in tabDefinitions() {
            let viewController = SettingsUI.pane(title: definition.title,
                                                 subtitle: definition.subtitle,
                                                 sections: definition.sections)
            let item = NSTabViewItem(viewController: viewController)
            item.label = definition.title
            tabView.addTabViewItem(item)
        }
        let target = min(max(previousIndex, 0), max(tabView.numberOfTabViewItems - 1, 0))
        tabView.selectTabViewItem(at: target)
    }

    private struct TabDefinition {
        let title: String
        let subtitle: String
        let sections: [NSView]
    }

    private func tabDefinitions() -> [TabDefinition] {
        [
            TabDefinition(title: L("settings.general", "General"),
                          subtitle: L("settings.generalSubtitle", "Language, startup behavior, instance handling and configuration storage"),
                          sections: SettingsPanes.general(app: app, actions: actions)),
            TabDefinition(title: L("settings.playback", "Playback"),
                          subtitle: L("settings.playbackSubtitle", "Startup behavior, seeking, speed and end-of-file handling"),
                          sections: SettingsPanes.playback(app: app, actions: actions)),
            TabDefinition(title: L("settings.video", "Video"),
                          subtitle: L("settings.videoSubtitle", "Rendering, geometry, color adjustment and shader processing"),
                          sections: SettingsPanes.video(app: app, actions: actions)),
            TabDefinition(title: L("settings.audio", "Audio"),
                          subtitle: L("settings.audioSubtitle", "Output volume, equalizer, normalization and channel handling"),
                          sections: SettingsPanes.audio(app: app, actions: actions)),
            TabDefinition(title: L("settings.subtitles", "Subtitles"),
                          subtitle: L("settings.subtitlesSubtitle", "Style, encoding, synchronization and AI transcription"),
                          sections: SettingsPanes.subtitles(app: app, actions: actions)),
            TabDefinition(title: L("settings.ui", "Interface"),
                          subtitle: L("settings.uiSubtitle", "Skins and themes, OSD, window behavior and playlist layout"),
                          sections: SettingsPanes.interface(app: app, actions: actions)),
            TabDefinition(title: L("settings.network", "Network"),
                          subtitle: L("settings.networkSubtitle", "HTTP headers, proxy and streaming buffers"),
                          sections: SettingsPanes.network(app: app, actions: actions)),
            TabDefinition(title: L("settings.library", "Library"),
                          subtitle: L("settings.librarySubtitle", "Media library folders, thumbnails and recent history"),
                          sections: SettingsPanes.library(app: app, actions: actions)),
            TabDefinition(title: L("settings.capture", "Capture"),
                          subtitle: L("settings.captureSubtitle", "Snapshots, video recording, screen capture"),
                          sections: SettingsPanes.capture(app: app, actions: actions)),
            TabDefinition(title: L("settings.codecs", "Codecs"),
                          subtitle: L("settings.codecsSubtitle", "Built-in decoding, FFmpeg fallback module and cache"),
                          sections: SettingsPanes.codecs(app: app, actions: actions)),
            TabDefinition(title: L("settings.hotkeys", "Hotkeys"),
                          subtitle: L("settings.hotkeysSubtitle", "Keyboard shortcuts for classic commands (ID_* identifiers)"),
                          sections: SettingsPanes.hotkeys(app: app, actions: actions)),
            TabDefinition(title: L("settings.about", "About"),
                          subtitle: L("settings.aboutSubtitle", "Version, recovery provenance and third-party notices"),
                          sections: SettingsPanes.about(app: app, actions: actions))
        ]
    }

    // MARK: Actions

    private func confirmReset() {
        let alert = NSAlert()
        alert.messageText = L("settings.resetTitle", "Restore default settings?")
        alert.informativeText = L("settings.resetBody", "All preferences will be reset to their shipped defaults. This cannot be undone.")
        alert.addButton(withTitle: L("settings.reset", "Restore defaults"))
        alert.addButton(withTitle: L("button.cancel", "Cancel"))
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        actions.reset()
    }

    private func importSettings() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowedContentTypes = [.json]
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            let data = try Data(contentsOf: url)
            let decoded = try JSONDecoder().decode(AppSettings.self, from: data)
            app.settings.settings = decoded
            Localization.shared.setLocale(decoded.general.language)
            app.themes.apply(themeNamed: decoded.ui.themeName)
            reloadTabs()
            app.osd(L("settings.importDone", "Settings imported"))
        } catch {
            presentError("Settings import failed", error.localizedDescription)
        }
    }

    private func exportSettings() {
        let panel = NSSavePanel()
        panel.nameFieldStringValue = "Flayer-settings.json"
        panel.allowedContentTypes = [.json]
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            let data = try JSONEncoder.pretty.encode(app.settings.settings)
            try data.write(to: url, options: .atomic)
            app.osd(L("settings.exportDone", "Settings exported"))
        } catch {
            presentError("Settings export failed", error.localizedDescription)
        }
    }

    private func presentError(_ message: String, _ detail: String) {
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = message
        alert.informativeText = detail
        alert.addButton(withTitle: L("button.ok", "OK"))
        alert.runModal()
    }
}