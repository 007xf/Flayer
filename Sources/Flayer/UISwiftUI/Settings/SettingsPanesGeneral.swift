import SwiftUI
import AppKit

// MARK: - General pane (program info / startup options)

struct GeneralSettingsPane: View {
    @Environment(\.playerTheme) private var theme
    @EnvironmentObject private var app: AppState
    @ObservedObject var store: SettingsStore

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            SettingsPaneHeader(title: L("settings.general", "General"),
                               subtitle: L("settings.generalSubtitle", "Language, startup behavior, instance handling and configuration storage"))
            SettingsGroup(L("settings.language", "Language")) {
                SettingsRow(L("settings.language", "Language"),
                            description: L("settings.languageHint", "UI language. classic language tables are reused when available.")) {
                    Picker("", selection: Binding(
                        get: { store.settings.general.language },
                        set: { code in
                            store.settings.general.language = code
                            Localization.shared.setLocale(code)
                            app.osd(L("settings.languageChanged", "Language changed") + ": " + languageName(code))
                        }
                    )) {
                        ForEach(languageCodes, id: \.self) { code in
                            Text(languageName(code)).tag(code)
                        }
                    }
                    .labelsHidden()
                    .frame(width: 220)
                }
            }
            SettingsGroup(L("settings.startBehavior", "Startup behavior")) {
                StoreToggleRow(label: L("settings.singleInstance", "Allow only one instance"), store: store, keyPath: \.general.singleInstance)
                StoreToggleRow(label: L("settings.trayIcon", "Show tray icon"), store: store, keyPath: \.general.showTrayIcon)
                StoreToggleRow(label: L("settings.saveConfig", "Save configuration on exit"), store: store, keyPath: \.general.saveConfigOnExit)
                StoreToggleRow(label: L("settings.rememberFolder", "Remember last opened folder"), store: store, keyPath: \.general.rememberLastFolder)
                SettingsFolderRow(label: L("settings.lastFolder", "Last folder"),
                                  description: L("settings.lastFolderHint", "Default folder used by the Open dialog."),
                                  path: settingsBinding(store, \.general.lastFolder))
            }
            SettingsGroup(L("settings.config", "Configuration")) {
                SettingsHint(text: L("settings.configHint",
                                     "Preferences are stored in ~/Library/Application Support/Flayer/settings.json and saved automatically. Use Export/Import below to move them between machines."))
                SettingsRow(L("settings.configPath", "Configuration file")) {
                    Button(L("settings.revealConfig", "Reveal in Finder")) {
                        let url = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
                            .appendingPathComponent("Flayer/settings.json")
                        NSWorkspace.shared.activateFileViewerSelecting([url])
                    }
                    .controlSize(.small)
                }
            }
        }
    }

    private var languageCodes: [String] {
        var codes = Set(Localization.shared.availableLocales())
        codes.insert("en")
        codes.formUnion(["zh-Hans", "zh-Hant", "ja", "ko", "de", "fr", "es", "ru", "pt-BR", "it",
                         "pl", "tr", "uk", "cs", "hu", "th", "vi", "id", "ar", "fa", "he",
                         "nl", "sv", "fi", "da", "no", "ro", "bg", "el", "hi"])
        return codes.sorted()
    }

    private func languageName(_ code: String) -> String {
        Locale.current.localizedString(forIdentifier: code) ?? code
    }
}

// MARK: - Playback pane

struct PlaybackSettingsPane: View {
    @Environment(\.playerTheme) private var theme
    @ObservedObject var store: SettingsStore

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            SettingsPaneHeader(title: L("settings.playback", "Playback"),
                               subtitle: L("settings.playbackSubtitle", "Startup behavior, seeking, speed, repeat and end-of-file handling"))
            SettingsGroup(L("settings.startBehavior", "Startup and resume")) {
                StoreToggleRow(label: L("settings.autoplay", "Auto play"), store: store, keyPath: \.playback.autoPlay)
                StoreToggleRow(label: L("settings.resume", "Resume playback position"), store: store, keyPath: \.playback.resumePlayback)
                StoreToggleRow(label: L("settings.startPaused", "Start paused"), store: store, keyPath: \.playback.startPaused)
                StoreToggleRow(label: L("settings.autoLoadNext", "Auto-load next file"), store: store, keyPath: \.playback.autoLoadNext)
                StoreToggleRow(label: L("settings.closeAfterPlayback", "Close player after playback ends"),
                                  store: store, keyPath: \.playback.closeAfterPlayback)
            }
            SettingsGroup(L("settings.seekSteps", "Seek steps")) {
                SettingsSliderRow(label: L("settings.seekStep", "Seek step"),
                                  description: L("settings.seekStepHint", "Arrow key / seek button step."),
                                  value: settingsBinding(store, \.playback.seekStepSeconds),
                                  range: 1...60, step: 1, format: "%.0f", suffix: " s")
                SettingsSliderRow(label: L("settings.smallSeekStep", "Small seek step"),
                                  value: settingsBinding(store, \.playback.smallSeekStepSeconds),
                                  range: 0.1...10, step: 0.1, format: "%.1f", suffix: " s")
                SettingsSliderRow(label: L("settings.skipForward", "Skip forward"),
                                  value: settingsBinding(store, \.playback.skipForwardSeconds),
                                  range: 5...300, step: 5, format: "%.0f", suffix: " s")
                SettingsSliderRow(label: L("settings.skipBackward", "Skip backward"),
                                  value: settingsBinding(store, \.playback.skipBackwardSeconds),
                                  range: 5...300, step: 5, format: "%.0f", suffix: " s")
            }
            SettingsGroup(L("settings.speed", "Playback speed")) {
                SettingsSliderRow(label: L("settings.speed", "Default speed"),
                                  value: Binding(
                                    get: { Double(store.settings.playback.defaultSpeed) },
                                    set: { store.settings.playback.defaultSpeed = Float($0) }
                                  ),
                                  range: 0.25...4, step: 0.05, format: "%.2f", suffix: "x")
                StoreToggleRow(label: L("settings.rememberSpeed", "Remember speed per file"),
                                  store: store, keyPath: \.playback.rememberSpeed)
            }
            SettingsGroup(L("settings.loopMode", "Repeat")) {
                SettingsRow(L("settings.loopMode", "Repeat mode"),
                            description: L("settings.loopModeHint", "Applies to the playlist as well as the current item.")) {
                    Picker("", selection: settingsBinding(store, \.playback.loopMode)) {
                        Text(L("loop.none", "Off")).tag(LoopMode.none)
                        Text(L("loop.one", "Repeat one")).tag(LoopMode.one)
                        Text(L("loop.all", "Repeat all")).tag(LoopMode.all)
                    }
                    .labelsHidden()
                    .frame(width: 180)
                    .onChange(of: store.settings.playback.loopMode) { _, mode in
                        switch mode {
                        case .none: store.settings.playback.loopMode = .none
                        case .one, .all: break
                        }
                    }
                }
            }
        }
    }
}

// MARK: - Interface pane (skins / OSD / window behavior)

struct InterfaceSettingsPane: View {
    @Environment(\.playerTheme) private var theme
    @EnvironmentObject private var app: AppState
    @ObservedObject var store: SettingsStore
    @ObservedObject var themes: ThemeManager

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            SettingsPaneHeader(title: L("settings.ui", "Interface"),
                               subtitle: L("settings.uiSubtitle", "Skins and themes, OSD, window behavior and playlist layout"))
            SettingsGroup(L("settings.themeName", "Skin / theme")) {
                SettingsRow(L("settings.themeName", "Skin / theme"),
                            description: L("settings.themeHint", "Bundled native themes or imported classic .dsf skins.")) {
                    Picker("", selection: Binding(
                        get: { store.settings.ui.themeName },
                        set: { app.setTheme($0) }
                    )) {
                        ForEach(themes.availableThemes) { info in
                            Text(info.displayName).tag(info.name)
                        }
                    }
                    .labelsHidden()
                    .frame(width: 220)
                }
                SettingsRow(L("settings.skinActions", "Skins")) {
                    HStack(spacing: 6) {
                        Button(L("settings.importSkin", "Import .dsf skin…")) { PlayerContextMenu.importSkin(app) }
                            .controlSize(.small)
                        Button(L("settings.openSkinFolder", "Open skin folder")) {
                            NSWorkspace.shared.open(themes.themesDirectory)
                        }
                        .controlSize(.small)
                        if let info = themes.availableThemes.first(where: { $0.name == store.settings.ui.themeName }),
                           info.source == .dsf {
                            Button(L("button.remove", "Remove"), role: .destructive) {
                                themes.deleteImportedTheme(named: info.name)
                                app.setTheme("default")
                            }
                            .controlSize(.small)
                        }
                    }
                }
                if !themes.lastImportDiagnostics.isEmpty {
                    SettingsRow(L("settings.skinDiagnostics", "Skin import diagnostics")) {
                        ScrollView {
                            VStack(alignment: .leading, spacing: 2) {
                                ForEach(Array(themes.lastImportDiagnostics.enumerated()), id: \.offset) { _, line in
                                    Text("• " + line)
                                        .font(.system(size: 10))
                                        .foregroundStyle(.secondary)
                                        .frame(maxWidth: .infinity, alignment: .leading)
                                }
                            }
                        }
                        .frame(width: 300, height: 70)
                    }
                }
            }
            SettingsGroup(L("settings.osd", "On-screen display")) {
                StoreToggleRow(label: L("settings.osd", "Show OSD"), store: store, keyPath: \.ui.osdEnabled)
                SettingsSliderRow(label: L("settings.osdDuration", "OSD duration"),
                                  value: settingsBinding(store, \.ui.osdDurationSeconds),
                                  range: 0.5...6, step: 0.25, format: "%.2f", suffix: " s")
            }
            SettingsGroup(L("settings.window", "Window behavior")) {
                StoreToggleRow(label: L("settings.alwaysOnTop", "Always on top"), store: store, keyPath: \.ui.alwaysOnTop)
                StoreToggleRow(label: L("settings.borderless", "Borderless window"), store: store, keyPath: \.ui.borderless)
                StoreToggleRow(label: L("settings.darkMode", "Dark mode"), store: store, keyPath: \.ui.darkMode)
                StoreToggleRow(label: L("settings.doubleClickFullscreen", "Double-click for full screen"),
                                  store: store, keyPath: \.ui.fullscreenOnDoubleClick)
                StoreToggleRow(label: L("settings.rememberWindowPosition", "Remember window position"),
                                  store: store, keyPath: \.ui.rememberWindowPosition)
                StoreToggleRow(label: L("settings.statusBar", "Show status bar"), store: store, keyPath: \.ui.showStatusBar)
            }
            SettingsGroup(L("settings.playlistLayout", "Playlist")) {
                StoreToggleRow(label: L("settings.playlistVisible", "Playlist visible on launch"),
                                  store: store, keyPath: \.ui.playlistVisible)
                SettingsRow(L("settings.playlistPosition", "Playlist position"),
                            description: L("settings.playlistPositionHint", "The native macOS port docks the playlist on the right side of the video.")) {
                    Picker("", selection: settingsBinding(store, \.ui.playlistPosition)) {
                        Text(L("settings.positionRight", "Right")).tag("right")
                        Text(L("settings.positionBottom", "Bottom (docked right on macOS)")).tag("bottom")
                        Text(L("settings.positionLeft", "Left (docked right on macOS)")).tag("left")
                    }
                    .labelsHidden()
                    .frame(width: 220)
                }
                SettingsRow(L("settings.iconPack", "Icon pack")) {
                    Picker("", selection: settingsBinding(store, \.ui.iconPack)) {
                        Text(L("iconPack.new", "New")).tag("new")
                        Text(L("iconPack.old", "Classic")).tag("old")
                    }
                    .labelsHidden()
                    .frame(width: 220)
                }
            }
        }
    }
}

// MARK: - Toggle row with a settings store key path

struct StoreToggleRow: View {
    @ObservedObject var store: SettingsStore
    let label: String
    var description: String? = nil
    let keyPath: WritableKeyPath<AppSettings, Bool>

    init(label: String, description: String? = nil, store: SettingsStore, keyPath: WritableKeyPath<AppSettings, Bool>) {
        self.label = label
        self.description = description
        self.store = store
        self.keyPath = keyPath
    }

    var body: some View {
        SettingsRow(label, description: description) {
            Toggle("", isOn: settingsBinding(store, keyPath))
                .labelsHidden()
                .toggleStyle(.switch)
                .controlSize(.small)
        }
    }
}
