import SwiftUI
import AppKit

// MARK: - Settings root
//
// Full preference window with the classic option groups as tabs:
// General, Playback, Video, Audio, Subtitles, Capture, Interface/Skin, Network,
// Library, Hotkeys, Extensions, About. Each pane follows the option dialog
// sections of the classic player.

struct SettingsView: View {
    @EnvironmentObject private var app: AppState

    var body: some View {
        SettingsRootView(store: app.settings, themes: app.themes)
            .environmentObject(app)
    }
}

enum SettingsTab: String, CaseIterable, Identifiable {
    case general, playback, video, audio, subtitles, capture
    case interface, network, library, hotkeys, extensions, about

    var id: String { rawValue }

    var titleKey: String { "settings." + rawValue }
    var fallback: String {
        switch self {
        case .general: return "General"
        case .playback: return "Playback"
        case .video: return "Video"
        case .audio: return "Audio"
        case .subtitles: return "Subtitles"
        case .capture: return "Capture"
        case .interface: return "Interface"
        case .network: return "Network"
        case .library: return "Library"
        case .hotkeys: return "Hotkeys"
        case .extensions: return "Extensions"
        case .about: return "About"
        }
    }

    var icon: String {
        switch self {
        case .general: return "gearshape"
        case .playback: return "play.circle"
        case .video: return "film"
        case .audio: return "waveform"
        case .subtitles: return "captions.bubble"
        case .capture: return "camera"
        case .interface: return "paintbrush"
        case .network: return "network"
        case .library: return "books.vertical"
        case .hotkeys: return "keyboard"
        case .extensions: return "puzzlepiece.extension"
        case .about: return "info.circle"
        }
    }
}

struct SettingsRootView: View {
    @EnvironmentObject private var app: AppState
    @Environment(\.playerTheme) private var theme
    @ObservedObject var store: SettingsStore
    @ObservedObject var themes: ThemeManager

    @State private var tab: SettingsTab = .general
    @State private var showResetConfirm = false
    @State private var message: String?

    var body: some View {
        HStack(spacing: 0) {
            sidebar
                .frame(width: 196)
            Divider()
            VStack(spacing: 0) {
                ScrollView {
                    detail
                        .padding(20)
                        .frame(maxWidth: 780, alignment: .leading)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                Divider()
                footer
            }
            .background(theme.colors.backgroundC)
        }
        .playerTheme(themes.current)
        .background(theme.colors.backgroundC)
        .frame(minWidth: 820, minHeight: 560)
        .alert(L("settings.resetTitle", "Restore default settings?"), isPresented: $showResetConfirm) {
            Button(L("settings.reset", "Restore defaults"), role: .destructive) {
                store.reset()
                Localization.shared.setLocale(store.settings.general.language)
                themes.apply(themeNamed: store.settings.ui.themeName)
                message = L("settings.resetDone", "Settings restored to defaults.")
            }
            Button(L("button.cancel", "Cancel"), role: .cancel) {}
        } message: {
            Text(L("settings.resetBody", "All preferences will be reset to their shipped defaults. This cannot be undone."))
        }
        .alert(L("settings.importFailed", "Settings import failed"),
               isPresented: Binding(get: { message != nil && !message!.isEmpty && message!.hasPrefix("!") },
                                    set: { if !$0 { message = nil } })) {
            Button(L("button.ok", "OK"), role: .cancel) { message = nil }
        } message: {
            Text(message?.dropFirst() ?? "")
        }
    }

    private var sidebar: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text(L("settings.title", "Preferences"))
                .font(PlayerFont.ui(theme.metrics.titleFontSize + 4, weight: .bold, theme: theme))
                .foregroundStyle(theme.colors.foregroundC)
                .padding(.horizontal, 16)
                .padding(.top, 16)
                .padding(.bottom, 10)
            List(selection: $tab) {
                ForEach(SettingsTab.allCases) { item in
                    Label {
                        Text(L(item.titleKey, item.fallback))
                            .font(PlayerFont.ui(theme.metrics.fontSize, theme: theme))
                    } icon: {
                        Image(systemName: item.icon)
                    }
                    .tag(item)
                }
            }
            .listStyle(.sidebar)
            .scrollContentBackground(.hidden)
            .background(theme.colors.backgroundC)
        }
        .background(theme.colors.backgroundC)
    }

    @ViewBuilder
    private var detail: some View {
        VStack(alignment: .leading, spacing: 16) {
            switch tab {
            case .general:
                GeneralSettingsPane(store: store)
            case .playback:
                PlaybackSettingsPane(store: store)
            case .video:
                VideoSettingsPane(store: store)
            case .audio:
                AudioSettingsPane(store: store)
            case .subtitles:
                SubtitleSettingsPane(store: store)
            case .capture:
                CaptureSettingsPane(store: store)
            case .interface:
                InterfaceSettingsPane(store: store, themes: themes)
            case .network:
                NetworkSettingsPane(store: store)
            case .library:
                LibrarySettingsPane(store: store)
            case .hotkeys:
                HotkeySettingsPane(store: store)
            case .extensions:
                ExtensionsSettingsPane(store: store)
            case .about:
                AboutPane()
            }
        }
    }

    private var footer: some View {
        HStack(spacing: 8) {
            Button(L("settings.reset", "Restore defaults")) { showResetConfirm = true }
            Button(L("settings.import", "Import…")) { importSettings() }
            Button(L("settings.export", "Export…")) { exportSettings() }
            Spacer()
            if let message, !message.isEmpty, !message.hasPrefix("!") {
                Text(message)
                    .font(PlayerFont.ui(theme.metrics.smallFontSize, theme: theme))
                    .foregroundStyle(theme.colors.successC)
                    .lineLimit(1)
            }
            Text("Flayer " + AppInfo.version)
                .font(PlayerFont.ui(theme.metrics.smallFontSize - 1, theme: theme))
                .foregroundStyle(theme.colors.secondaryTextC)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
        .background(theme.colors.titleBarC)
    }

    private func importSettings() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowedFileTypes = ["json"]
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            let data = try Data(contentsOf: url)
            let decoded = try JSONDecoder().decode(AppSettings.self, from: data)
            store.settings = decoded
            Localization.shared.setLocale(decoded.general.language)
            themes.apply(themeNamed: decoded.ui.themeName)
            message = L("settings.importDone", "Settings imported.")
        } catch {
            message = "!" + error.localizedDescription
        }
    }

    private func exportSettings() {
        let panel = NSSavePanel()
        panel.nameFieldStringValue = "Flayer-settings.json"
        panel.allowedFileTypes = ["json"]
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            let data = try JSONEncoder.pretty.encode(store.settings)
            try data.write(to: url, options: .atomic)
            message = L("settings.exportDone", "Settings exported.")
        } catch {
            message = "!" + error.localizedDescription
        }
    }
}
