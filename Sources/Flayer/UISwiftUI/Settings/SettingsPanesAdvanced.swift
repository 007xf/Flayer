import SwiftUI
import AppKit

// MARK: - Network pane

struct NetworkSettingsPane: View {
    @Environment(\.playerTheme) private var theme
    @ObservedObject var store: SettingsStore

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            SettingsPaneHeader(title: L("settings.network", "Network"),
                               subtitle: L("settings.networkSubtitle", "HTTP headers, proxy and streaming buffers for URL playback"))
            SettingsGroup(L("settings.http", "HTTP")) {
                SettingsTextFieldRow(label: L("settings.userAgent", "User agent"),
                                     text: settingsBinding(store, \.network.userAgent), width: 380)
                SettingsTextFieldRow(label: L("settings.referer", "Referer"),
                                     text: settingsBinding(store, \.network.referer),
                                     placeholder: "https://", width: 380)
                SettingsTextFieldRow(label: L("settings.headers", "Extra headers"),
                                     description: L("settings.headersHint", "One per line, e.g. X-Forwarded-For: 1.2.3.4"),
                                     text: settingsBinding(store, \.network.extraHeaders),
                                     placeholder: "Key: Value", width: 380)
                SettingsTextFieldRow(label: L("settings.proxy", "Proxy"),
                                     description: L("settings.proxyHint", "host:port or http://host:port"),
                                     text: settingsBinding(store, \.network.proxy), width: 260)
            }
            SettingsGroup(L("settings.streaming", "Streaming")) {
                SettingsSliderRow(label: L("settings.buffer", "Buffer"),
                                  value: settingsBinding(store, \.network.bufferSeconds),
                                  range: 1...60, step: 1, format: "%.0f", suffix: " s")
                SettingsSliderRow(label: L("settings.timeout", "Connection timeout"),
                                  value: settingsBinding(store, \.network.timeoutSeconds),
                                  range: 5...120, step: 1, format: "%.0f", suffix: " s")
                SettingsHint(text: L("settings.networkHint",
                                     "Streams are played with AVFoundation. BASS/FFmpeg network protocols that AVFoundation cannot open are reported as unsupported."))
            }
        }
    }
}

// MARK: - Library pane

struct LibrarySettingsPane: View {
    @Environment(\.playerTheme) private var theme
    @ObservedObject var store: SettingsStore

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            SettingsPaneHeader(title: L("settings.library", "Library"),
                               subtitle: L("settings.librarySubtitle", "Media library folders, thumbnail generation and recent history"))
            SettingsGroup(L("settings.library", "Media library")) {
                SettingsToggleRow(label: L("settings.libraryEnabled", "Enable media library"),
                                  store: store, keyPath: \.library.enabled)
                SettingsToggleRow(label: L("settings.autoScan", "Scan folders on launch"),
                                  store: store, keyPath: \.library.autoScanOnLaunch)
                SettingsToggleRow(label: L("settings.thumbnails", "Generate thumbnails"),
                                  store: store, keyPath: \.library.thumbnails)
                SettingsStepperRow(label: L("settings.recentLimit", "Recent items"),
                                   value: settingsBinding(store, \.library.recentLimit),
                                   range: 20...2000)
            }
            SettingsGroup(L("settings.libraryFolders", "Library folders")) {
                if store.settings.library.folders.isEmpty {
                    SettingsHint(text: L("settings.noLibraryFolders", "No folders added yet. Add a folder to let the library index media files."))
                } else {
                    ForEach(Array(store.settings.library.folders.enumerated()), id: \.offset) { index, folder in
                        SettingsRow(folder) {
                            Button(L("button.remove", "Remove"), role: .destructive) {
                                var folders = store.settings.library.folders
                                guard index < folders.count else { return }
                                folders.remove(at: index)
                                store.settings.library.folders = folders
                            }
                            .controlSize(.small)
                        }
                    }
                }
                SettingsRow(L("settings.addLibraryFolder", "Add folder")) {
                    Button(L("playlist.addFolder", "Add folder")) {
                        let panel = NSOpenPanel()
                        panel.canChooseDirectories = true
                        panel.canChooseFiles = false
                        if panel.runModal() == .OK, let url = panel.url {
                            var folders = store.settings.library.folders
                            let path = url.path
                            if !folders.contains(path) { folders.append(path) }
                            store.settings.library.folders = folders
                        }
                    }
                    .controlSize(.small)
                }
                SettingsHint(text: L("settings.libraryHint",
                                     "The library is backed by SQLite (Library/SQLiteDatabase.swift) and offers the classic media library features. Scanning runs in the background."))
            }
        }
    }
}

// MARK: - Extensions pane

struct ExtensionsSettingsPane: View {
    @Environment(\.playerTheme) private var theme
    @EnvironmentObject private var app: AppState
    @ObservedObject var store: SettingsStore

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            SettingsPaneHeader(title: L("settings.extensions", "Extensions"),
                               subtitle: L("settings.extensionsSubtitle", "JavaScript extension host compatible with the classic extension API"))
            SettingsGroup(L("settings.extensions", "Script extensions")) {
                SettingsToggleRow(label: L("settings.extensionsEnabled", "Enable extensions"),
                                  store: store, keyPath: \.extensions.enabled)
                SettingsToggleRow(label: L("settings.allowNetwork", "Allow network access"),
                                  store: store, keyPath: \.extensions.allowNetwork)
                SettingsToggleRow(label: L("settings.allowFileSystem", "Allow file system access"),
                                  store: store, keyPath: \.extensions.allowFileSystem)
            }
            SettingsGroup(L("settings.disabledScripts", "Disabled scripts")) {
                if store.settings.extensions.disabledScripts.isEmpty {
                    SettingsHint(text: L("settings.noDisabledScripts", "All installed scripts are enabled."))
                } else {
                    ForEach(Array(store.settings.extensions.disabledScripts.enumerated()), id: \.offset) { index, script in
                        SettingsRow((script as NSString).lastPathComponent) {
                            Button(L("button.remove", "Remove"), role: .destructive) {
                                var scripts = store.settings.extensions.disabledScripts
                                guard index < scripts.count else { return }
                                scripts.remove(at: index)
                                store.settings.extensions.disabledScripts = scripts
                            }
                            .controlSize(.small)
                        }
                    }
                }
                SettingsRow(L("settings.extensionAdd", "Disable a script")) {
                    Button(L("button.add", "Add")) {
                        let panel = NSOpenPanel()
                        panel.canChooseFiles = true
                        panel.canChooseDirectories = false
                        panel.allowedFileTypes = ["js", "txt"]
                        if panel.runModal() == .OK, let url = panel.url {
                            var scripts = store.settings.extensions.disabledScripts
                            if !scripts.contains(url.path) { scripts.append(url.path) }
                            store.settings.extensions.disabledScripts = scripts
                        }
                    }
                    .controlSize(.small)
                }
                SettingsHint(text: L("settings.extensionsHint",
                                     "The extension host implements the Host* API subset (playback, playlist, subtitles, OSD) and dispatches On* events. Calls to unsupported APIs are accepted and ignored."))
            }
        }
    }
}

// MARK: - About pane

struct AboutPane: View {
    @Environment(\.playerTheme) private var theme
    @EnvironmentObject private var app: AppState

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack(spacing: 14) {
                Image(systemName: "play.rectangle.fill")
                    .font(.system(size: 44, weight: .semibold))
                    .foregroundStyle(theme.colors.accentC)
                VStack(alignment: .leading, spacing: 3) {
                    Text(AppInfo.name)
                        .font(PlayerFont.ui(theme.metrics.titleFontSize + 10, weight: .bold, theme: theme))
                        .foregroundStyle(theme.colors.foregroundC)
                    Text(L("settings.about.build", "Build") + " " + AppInfo.build + " · " + AppInfo.version)
                        .font(PlayerFont.ui(theme.metrics.smallFontSize, theme: theme))
                        .foregroundStyle(theme.colors.secondaryTextC)
                    Text(L("settings.about.disclaimer",
                           "Independent project; not affiliated with, endorsed by or sponsored by any media-player project, streaming service, platform or company."))
                        .font(PlayerFont.ui(theme.metrics.smallFontSize, theme: theme))
                        .foregroundStyle(theme.colors.secondaryTextC)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            SettingsGroup(L("settings.about.title", "About")) {
                SettingsRow(L("settings.about.version", "Version")) { Text(AppInfo.version).foregroundStyle(.secondary) }
                SettingsRow(L("settings.about.build", "Build")) { Text(AppInfo.build).foregroundStyle(.secondary) }
                SettingsRow(L("settings.about.license", "License")) {
                    Text(L("settings.about.licenseValue", "Original code, GPL-3.0-or-later")).foregroundStyle(.secondary)
                }
                SettingsRow("Commands") {
                    Text(String(CommandID.allCases.count) + " CmdIDs").foregroundStyle(.secondary)
                }
                SettingsRow("Themes") {
                    Text(String(app.themes.availableThemes.count) + " " + L("settings.about.themes", "available")).foregroundStyle(.secondary)
                }
                SettingsRow(L("settings.language", "Languages")) {
                    Text(String(Localization.shared.availableLocales().count) + " " + L("settings.about.languages", "language tables")).foregroundStyle(.secondary)
                }
            }
            SettingsGroup(L("settings.about.links", "Links")) {
                SettingsRow(L("settings.about.reportIssues", "Report issues")) {
                    Link("GitHub", destination: URL(string: "https://github.com")!)
                        .controlSize(.small)
                }
                SettingsRow(L("settings.about.revealSettings", "Configuration")) {
                    Button(L("settings.revealConfig", "Reveal in Finder")) {
                        let url = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
                            .appendingPathComponent("Flayer")
                        NSWorkspace.shared.open(url)
                    }
                    .controlSize(.small)
                }
            }
            SettingsHint(text: L("settings.about.coverage",
                                 "TV tuner hardware, DVD/Blu-ray navigation and system-wide hooks are not available."),
                         systemImage: "exclamationmark.triangle")
        }
    }
}

// MARK: - Hotkeys pane

struct HotkeySettingsPane: View {
    @Environment(\.playerTheme) private var theme
    @EnvironmentObject private var app: AppState
    @ObservedObject var store: SettingsStore

    @State private var filter = ""
    @State private var newCommand: CommandID = .playPause
    @State private var recordedShortcut = ""
    @State private var statusMessage: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            SettingsPaneHeader(title: L("settings.hotkeys", "Hotkeys"),
                               subtitle: L("settings.hotkeysSubtitle", "Keyboard shortcuts for classic commands (ID_* / CMD_* identifiers)"))
            SettingsGroup(L("settings.hotkeys", "Keyboard shortcuts")) {
                StoreToggleRow(label: L("settings.hotkeysEnabled", "Enable global hotkeys"),
                               description: L("settings.hotkeysHint", "Local key monitor; Windows global hook (RegisterHotKey) is replaced by an app-level monitor."),
                               store: store, keyPath: \.hotkeys.enabled)
                SettingsRow(L("settings.hotkeyFilter", "Filter commands")) {
                    TextField(L("settings.search", "Search"), text: $filter)
                        .textFieldStyle(.roundedBorder)
                        .frame(width: 220)
                }
                if filteredMappings.isEmpty {
                    SettingsHint(text: L("settings.noHotkeys", "No shortcuts match the filter."))
                } else {
                    ForEach(filteredMappings, id: \.command.rawValue) { mapping in
                        SettingsRow(commandTitle(mapping.command),
                                    description: mapping.command.rawValue) {
                            HStack(spacing: 6) {
                                HotkeyRecorderField(shortcut: mapping.shortcut) { shortcut in
                                    assign(shortcut, to: mapping.command)
                                }
                                Button {
                                    store.settings.hotkeys.mappings.removeValue(forKey: mapping.command.rawValue)
                                } label: {
                                    Image(systemName: "trash")
                                }
                                .buttonStyle(.borderless)
                                .help(L("button.remove", "Remove"))
                            }
                        }
                    }
                }
                SettingsRow(L("settings.addHotkey", "Add shortcut")) {
                    HStack(spacing: 6) {
                        Picker("", selection: $newCommand) {
                            ForEach(CommandID.allCases, id: \.rawValue) { command in
                                Text(commandTitle(command)).tag(command)
                            }
                        }
                        .labelsHidden()
                        .frame(width: 210)
                        HotkeyRecorderField(shortcut: recordedShortcut) { shortcut in
                            recordedShortcut = shortcut
                        }
                        Button(L("button.add", "Add")) {
                            guard !recordedShortcut.isEmpty else { return }
                            assign(recordedShortcut, to: newCommand)
                            recordedShortcut = ""
                        }
                        .controlSize(.small)
                        .disabled(recordedShortcut.isEmpty)
                    }
                }
                SettingsRow("") {
                    HStack(spacing: 8) {
                        Button(L("settings.restoreDefaultsHotkeys", "Restore default shortcuts")) {
                            store.settings.hotkeys.mappings = HotkeySettings().mappings
                            statusMessage = L("settings.hotkeysReset", "Default shortcuts restored.")
                        }
                        .controlSize(.small)
                        if let statusMessage {
                            Text(statusMessage)
                                .font(.system(size: 10))
                                .foregroundStyle(theme.colors.secondaryTextC)
                        }
                    }
                }
            }
            SettingsHint(text: L("settings.hotkeyConflictHint",
                                 "Shortcuts are stored as ID_* command identifiers. Conflicts are rejected with an OSD warning. Special keys (space, arrows, F-keys) are handled by the player key monitor fallback."),
                         systemImage: "keyboard")
        }
    }

    private var filteredMappings: [(command: CommandID, shortcut: String)] {
        store.settings.hotkeys.mappings.compactMap { raw, shortcut -> (CommandID, String)? in
            guard let command = CommandID(rawValue: raw) else { return nil }
            return (command, shortcut)
        }
        .filter { entry in
            filter.isEmpty
                || entry.0.rawValue.localizedCaseInsensitiveContains(filter)
                || commandTitle(entry.0).localizedCaseInsensitiveContains(filter)
        }
        .sorted { $0.0.rawValue < $1.0.rawValue }
    }

    private func assign(_ shortcut: String, to command: CommandID) {
        let normalized = HotkeyParser.normalize(shortcut)
        guard !normalized.isEmpty else { return }
        if let conflict = store.settings.hotkeys.mappings.first(where: {
            $0.key != command.rawValue && HotkeyParser.normalize($0.value) == normalized
        }) {
            let name = CommandID(rawValue: conflict.key).map { commandTitle($0) } ?? conflict.key
            statusMessage = L("settings.hotkeyConflict", "Shortcut already used by") + " " + name
            app.osd(statusMessage ?? "")
            return
        }
        store.settings.hotkeys.mappings[command.rawValue] = normalized
        statusMessage = commandTitle(command) + " → " + HotkeyParser.display(normalized)
    }
}
