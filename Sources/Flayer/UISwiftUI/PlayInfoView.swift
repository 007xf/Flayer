import SwiftUI
import AppKit

// MARK: - Play info window (ID_PLAYINFO_WINDOW)
//
// Recovered classic feature: a compact diagnostics window showing source,
// container, codec, tracks, chapters and playback state.

struct PlayInfoView: View {
    @EnvironmentObject private var app: AppState
    @Environment(\.playerTheme) private var theme
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Image(systemName: "info.circle.fill").foregroundStyle(theme.colors.accentC)
                Text(L("menu.playInfo", "Play Info"))
                    .font(PlayerFont.ui(theme.metrics.titleFontSize + 1, weight: .semibold, theme: theme))
                    .foregroundStyle(theme.colors.foregroundC)
                Spacer()
                Button(L("button.close", "Close")) { dismiss() }
                    .keyboardShortcut(.cancelAction)
            }
            .padding(12)
            .background(theme.colors.titleBarC)

            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    section(L("playInfo.general", "General")) {
                        row(L("playInfo.title", "Title"), displayTitle)
                        row(L("playInfo.source", "Source"), sourceText)
                        row(L("playInfo.duration", "Duration"), PlayerTimeFormat.long(app.playback.duration))
                        row(L("playInfo.container", "Container"), app.playback.metadata.container)
                        if app.playback.metadata.fileSize > 0 {
                            row(L("playInfo.fileSize", "File size"), ByteCountFormatter.string(fromByteCount: app.playback.metadata.fileSize, countStyle: .file))
                        }
                        if let date = app.playback.metadata.creationDate {
                            row(L("playInfo.creationDate", "Created"), date.formatted(date: .abbreviated, time: .shortened))
                        }
                    }
                    section(L("playInfo.playback", "Playback state")) {
                        row(L("playInfo.state", "State"), stateText)
                        row(L("playInfo.position", "Position"), PlayerTimeFormat.long(app.playback.currentTime))
                        row(L("playInfo.speed", "Speed"), String(format: "%.2fx", app.playback.rate))
                        row(L("playInfo.volume", "Volume"), String(Int(app.playback.volume * 100)) + "%" + (app.playback.muted ? " (muted)" : ""))
                        row(L("playInfo.repeatShuffle", "Repeat / shuffle"),
                            repeatText + " / " + (app.playlist.shuffleEnabled ? "on" : "off"))
                    }
                    trackSection(L("tracks.video", "Video tracks"), tracks: app.availableVideoTracks)
                    trackSection(L("tracks.audio", "Audio tracks"), tracks: app.availableAudioTracks)
                    trackSection(L("tracks.subtitle", "Subtitle tracks"), tracks: app.availableSubtitleTracks)
                    if !app.playback.metadata.chapters.isEmpty {
                        section(L("playInfo.chapters", "Chapters")) {
                            ForEach(app.playback.metadata.chapters) { chapter in
                                row(PlayerTimeFormat.short(chapter.start), chapter.title)
                            }
                        }
                    }
                    section(L("playInfo.app", "Application")) {
                        row(L("settings.about.version", "Version"), AppInfo.version)
                        row("Skin / theme", app.themes.current.displayName)
                        row(L("playInfo.videoOutput", "Video output"), app.settings.settings.video.renderer)
                    }
                }
                .padding(14)
            }
            .background(theme.colors.backgroundC)
        }
        .frame(width: 520, height: 560)
        .playerTheme(theme)
    }

    private var displayTitle: String {
        app.currentSourceTitle.isEmpty ? (app.playback.mediaTitle.isEmpty ? "-" : app.playback.mediaTitle) : app.currentSourceTitle
    }

    private var sourceText: String {
        guard let source = app.playback.currentSource else { return "-" }
        return source.isLocalFile ? source.url.path : source.url.absoluteString
    }

    private var stateText: String {
        switch app.playback.state {
        case .idle: return L("state.idle", "Idle")
        case .loading: return L("state.loading", "Loading")
        case .paused: return L("state.paused", "Paused")
        case .playing: return L("state.playing", "Playing")
        case .ended: return L("state.ended", "Ended")
        case .failed(let message): return L("state.failed", "Failed") + ": " + message
        }
    }

    private var repeatText: String {
        switch app.playlist.repeatMode {
        case .none: return L("playlist.repeatNone", "off")
        case .all: return L("playlist.repeatAll", "all")
        case .one: return L("playlist.repeatOne", "one")
        }
    }

    private func section<Content: View>(_ title: String, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(title.uppercased())
                .font(PlayerFont.ui(theme.metrics.smallFontSize, weight: .semibold, theme: theme))
                .foregroundStyle(theme.colors.secondaryTextC)
            VStack(alignment: .leading, spacing: 4) { content() }
                .padding(10)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(RoundedRectangle(cornerRadius: 6).fill(theme.colors.controlC))
        }
    }

    private func trackSection(_ title: String, tracks: [MediaTrack]) -> some View {
        section(title) {
            if tracks.isEmpty {
                Text(L("tracks.none", "None"))
                    .font(PlayerFont.ui(theme.metrics.smallFontSize, theme: theme))
                    .foregroundStyle(theme.colors.secondaryTextC)
            } else {
                ForEach(Array(tracks.enumerated()), id: \.offset) { index, track in
                    var parts: [String] = [String(index + 1) + "."]
                    if !track.codec.isEmpty { parts.append(track.codec) }
                    if !track.language.isEmpty { parts.append(track.language) }
                    if track.channels > 0 { parts.append(String(track.channels) + "ch") }
                    if track.width > 0 { parts.append(String(track.width) + "x" + String(track.height)) }
                    if track.sampleRate > 0 { parts.append(String(Int(track.sampleRate)) + "Hz") }
                    if track.bitRate > 0 { parts.append(String(Int(track.bitRate / 1000)) + "kbps") }
                    Text(parts.joined(separator: " "))
                        .font(PlayerFont.monospaced(theme.metrics.smallFontSize, theme: theme))
                        .foregroundStyle(theme.colors.foregroundC)
                }
            }
        }
    }

    private func row(_ label: String, _ value: String) -> some View {
        HStack(alignment: .top, spacing: 8) {
            Text(label)
                .font(PlayerFont.ui(theme.metrics.smallFontSize, theme: theme))
                .foregroundStyle(theme.colors.secondaryTextC)
                .frame(width: 110, alignment: .leading)
            Text(value.isEmpty ? "-" : value)
                .font(PlayerFont.ui(theme.metrics.smallFontSize + 1, theme: theme))
                .foregroundStyle(theme.colors.foregroundC)
                .textSelection(.enabled)
            Spacer(minLength: 0)
        }
    }
}
