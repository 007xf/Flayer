import SwiftUI
import AppKit

// MARK: - Transport controls
//
// The control bar mirrors the classic video skin control layout:
// [prev] [play/pause] [stop] [next] [seek -/+]  time  seekbar  volume  speed
// repeat/shuffle  subtitle/audio/video tracks  aspect  snapshot  fullscreen
// playlist  settings. Mini-player mode keeps only the essentials.

struct PlayerControlsView: View {
    @EnvironmentObject private var app: AppState
    @Environment(\.playerTheme) private var theme
    @ObservedObject var playback: PlaybackEngine
    @ObservedObject var playlist: PlaylistStore
    @ObservedObject var settingsStore: SettingsStore

    var compact: Bool = false

    @State private var showRemaining = false

    var body: some View {
        VStack(spacing: compact ? 4 : 8) {
            seekRow
            if !compact {
                mainRow
            } else {
                compactRow
            }
        }
        .padding(.horizontal, CGFloat(theme.metrics.horizontalMargin))
        .padding(.vertical, compact ? 6 : 10)
        .background(controlBackground)
    }

    // MARK: Seek row

    private var seekRow: some View {
        HStack(spacing: 10) {
            Text(PlayerTimeFormat.short(playback.currentTime))
                .font(PlayerFont.monospaced(theme.metrics.smallFontSize + (compact ? 0 : 1), theme: theme))
                .foregroundStyle(theme.colors.foregroundC)
                .frame(width: compact ? 42 : 54, alignment: .trailing)

            SeekSlider(
                currentTime: playback.currentTime,
                duration: playback.duration,
                bufferedTime: playback.bufferedTime,
                chapters: playback.metadata.chapters,
                enabled: playback.duration > 0,
                onScrub: { time in app.playback.currentTime = time },
                onCommit: { time in app.seek(to: time) }
            )
            .frame(maxWidth: .infinity)

            Button {
                showRemaining.toggle()
            } label: {
                Text(showRemaining
                     ? "-" + PlayerTimeFormat.short(max(playback.duration - playback.currentTime, 0))
                     : PlayerTimeFormat.short(playback.duration))
                    .font(PlayerFont.monospaced(theme.metrics.smallFontSize + (compact ? 0 : 1), theme: theme))
                    .foregroundStyle(theme.colors.secondaryTextC)
                    .frame(width: compact ? 42 : 54, alignment: .leading)
            }
            .buttonStyle(.plain)
            .help(showRemaining ? L("controls.duration", "Duration") : L("controls.remaining", "Remaining"))
        }
    }

    // MARK: Full control row

    private var mainRow: some View {
        HStack(spacing: CGFloat(theme.metrics.buttonSpacing) * 0.6) {
            PlayerTransportButton(icon: "backward.end.fill", help: L("controls.previous", "Previous")) {
                app.playPrevious()
            }
            PlayerTransportButton(icon: playback.state.isPlaying ? "pause.fill" : "play.fill",
                                  help: playback.state.isPlaying ? L("controls.pause", "Pause") : L("controls.play", "Play"),
                                  primary: true) {
                app.playPause()
            }
            PlayerTransportButton(icon: "stop.fill", help: L("controls.stop", "Stop")) {
                app.stop()
            }
            PlayerTransportButton(icon: "forward.end.fill", help: L("controls.next", "Next")) {
                app.playNext()
            }

            PlayerIconButton(icon: "gobackward.5", help: "-5s") { app.seek(by: -5) }
            PlayerIconButton(icon: "goforward.5", help: "+5s") { app.seek(by: 5) }

            Divider().frame(height: 18)

            SpeedMenuButton(playback: playback, settingsStore: settingsStore)
            VolumeControl(playback: playback)

            Spacer(minLength: 8)

            RepeatButton(playlist: playlist)
            ShuffleButton(playlist: playlist)
            TrackMenuButton(playback: playback, kind: .subtitle)
            TrackMenuButton(playback: playback, kind: .audio)
            TrackMenuButton(playback: playback, kind: .video)
            AspectMenuButton(aspect: aspectBinding)
            PlayerIconButton(icon: "camera", help: L("controls.snapshot", "Snapshot")) { app.snapshot() }
            PlayerIconButton(icon: app.isPlaylistVisible ? "sidebar.right" : "sidebar.left",
                             help: L("controls.playlist", "Playlist"),
                             active: app.isPlaylistVisible) { app.togglePlaylist() }
            PlayerIconButton(icon: "gearshape", help: L("controls.settings", "Settings")) { app.openSettings() }
            PlayerIconButton(icon: app.isFullscreen ? "arrow.down.right.and.arrow.up.left" : "arrow.up.left.and.arrow.down.right",
                             help: L("controls.fullscreen", "Full screen"),
                             active: app.isFullscreen) { app.toggleFullscreen() }
        }
    }

    // MARK: Compact row (mini player)

    private var compactRow: some View {
        HStack(spacing: 4) {
            PlayerTransportButton(icon: "backward.end.fill", help: L("controls.previous", "Previous")) { app.playPrevious() }
            PlayerTransportButton(icon: playback.state.isPlaying ? "pause.fill" : "play.fill",
                                  help: playback.state.isPlaying ? L("controls.pause", "Pause") : L("controls.play", "Play"),
                                  primary: true) { app.playPause() }
            PlayerTransportButton(icon: "forward.end.fill", help: L("controls.next", "Next")) { app.playNext() }
            SpeedMenuButton(playback: playback, settingsStore: settingsStore)
            VolumeControl(playback: playback, compact: true)
            Spacer(minLength: 2)
            PlayerIconButton(icon: app.isPlaylistVisible ? "sidebar.right" : "sidebar.left",
                             help: L("controls.playlist", "Playlist"),
                             active: app.isPlaylistVisible) { app.togglePlaylist() }
            PlayerIconButton(icon: "arrow.up.left.and.arrow.down.right",
                             help: L("menu.miniPlayer", "Mini Player")) { app.toggleMiniPlayer() }
            PlayerIconButton(icon: app.isFullscreen ? "arrow.down.right.and.arrow.up.left" : "arrow.up.left.and.arrow.down.right",
                             help: L("controls.fullscreen", "Full screen"),
                             active: app.isFullscreen) { app.toggleFullscreen() }
        }
    }

    private var aspectBinding: Binding<AspectRatioMode> {
        Binding(
            get: { settingsStore.settings.video.aspectRatio },
            set: { settingsStore.settings.video.aspectRatio = $0 }
        )
    }

    private var controlBackground: some View {
        LinearGradient(
            colors: [theme.colors.backgroundC.opacity(0.05), theme.colors.backgroundC.opacity(0.92)],
            startPoint: .top,
            endPoint: .bottom
        )
    }
}
