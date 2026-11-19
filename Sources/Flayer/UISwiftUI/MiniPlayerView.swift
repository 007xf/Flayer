import SwiftUI
import AppKit

// MARK: - Mini player
//
// Compact always-on-top content shown when AppState.isMiniPlayer is true.
// Mirrors the classic mini skin: title strip, small video surface (or audio
// artwork), and a one-line transport bar.

struct MiniPlayerView: View {
    @EnvironmentObject private var app: AppState
    @Environment(\.playerTheme) private var theme
    @ObservedObject var playback: PlaybackEngine
    @ObservedObject var playlist: PlaylistStore
    @ObservedObject var settingsStore: SettingsStore

    var body: some View {
        VStack(spacing: 0) {
            header
            stage
            PlayerControlsView(playback: playback, playlist: playlist,
                               settingsStore: settingsStore, compact: true)
                .background(theme.colors.controlC)
        }
        .background(theme.colors.backgroundC)
        .clipShape(RoundedRectangle(cornerRadius: 10))
        .overlay(
            RoundedRectangle(cornerRadius: 10).strokeBorder(theme.colors.controlBorderC, lineWidth: 1)
        )
    }

    private var header: some View {
        HStack(spacing: 8) {
            Image(systemName: playback.state.isPlaying ? "waveform" : "play.rectangle.fill")
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(theme.colors.accentC)
            Text(title)
                .font(PlayerFont.ui(theme.metrics.smallFontSize + 1, weight: .medium, theme: theme))
                .foregroundStyle(theme.colors.titleBarTextC)
                .lineLimit(1)
            Spacer(minLength: 4)
            PlayerIconButton(icon: "arrow.up.left.and.arrow.down.right",
                             help: L("menu.miniPlayer", "Mini Player")) { app.toggleMiniPlayer() }
            PlayerIconButton(icon: "xmark", help: L("button.close", "Close")) {
                NSApp.keyWindow?.performClose(nil)
            }
        }
        .padding(.horizontal, 10)
        .frame(height: CGFloat(max(24, theme.metrics.titleBarHeight - 6)))
        .background(
            ZStack {
                theme.colors.titleBarC
                WindowDragArea()
            }
        )
    }

    private var stage: some View {
        ZStack {
            theme.colors.videoBackgroundC
            if playback.isVideo || playback.videoNaturalSize != .zero {
                PlayerSurfaceView(
                    player: playback.player,
                    naturalSize: playback.videoNaturalSize,
                    aspectMode: settingsStore.settings.video.aspectRatio,
                    customAspect: settingsStore.settings.video.customAspect,
                    rotation: settingsStore.settings.video.rotate,
                    flipHorizontal: settingsStore.settings.video.flipHorizontal,
                    flipVertical: settingsStore.settings.video.flipVertical,
                    onSingleClick: { app.playPause() },
                    onDoubleClick: { app.toggleMiniPlayer() },
                    onContextMenu: { event in presentMenu(event) },
                    onScrollVolume: { delta in app.changeVolume(by: Float(delta)) },
                    onScrollSeek: { delta in app.seek(by: delta) },
                    onMouseMoved: {}
                )
            } else {
                VStack(spacing: 6) {
                    Image(systemName: "waveform.circle.fill")
                        .font(.system(size: 40, weight: .ultraLight))
                        .foregroundStyle(theme.colors.accentC.opacity(0.8))
                    Text(playback.metadata.artist.isEmpty ? title : playback.metadata.artist)
                        .font(PlayerFont.ui(theme.metrics.fontSize, theme: theme))
                        .foregroundStyle(theme.colors.secondaryTextC)
                        .lineLimit(1)
                }
            }
            if let message = app.osdMessage, settingsStore.settings.ui.osdEnabled {
                VStack {
                    HStack {
                        OSDView(message: message, osdEnabled: true)
                        Spacer()
                    }
                    Spacer()
                }
                .padding(8)
                .animation(.easeInOut(duration: 0.18), value: message)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var title: String {
        if !app.currentSourceTitle.isEmpty { return app.currentSourceTitle }
        if !playback.mediaTitle.isEmpty { return playback.mediaTitle }
        return AppInfo.name
    }

    private func presentMenu(_ event: NSEvent) {
        let menu = PlayerContextMenu.makeMenu(for: app)
        let point = event.window?.convertPoint(toScreen: event.locationInWindow) ?? .zero
        menu.popUp(positioning: nil, at: point, in: nil)
    }
}
