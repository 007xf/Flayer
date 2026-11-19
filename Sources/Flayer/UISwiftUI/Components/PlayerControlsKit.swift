import SwiftUI
import AppKit
import AVFoundation

// MARK: - Reusable player controls
//
// Small, theme-aware building blocks shared by the main window, mini player,
// OSD and settings. Everything reads the Theme from the environment so an
// imported .dsf skin re-colors the whole player.

// MARK: Icon button

struct PlayerIconButton: View {
    @Environment(\.playerTheme) private var theme
    let icon: String
    let help: String
    var active: Bool = false
    var enabled: Bool = true
    var tint: Color? = nil
    var iconScale: CGFloat = 1.0
    var action: () -> Void

    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            Image(systemName: icon)
                .font(.system(size: CGFloat(theme.metrics.iconSize) * iconScale, weight: .medium))
                .foregroundStyle(tint ?? (active ? theme.colors.accentC : theme.colors.foregroundC))
                .frame(width: side, height: side)
                .background(
                    RoundedRectangle(cornerRadius: CGFloat(theme.metrics.cornerRadius))
                        .fill(hovering && enabled ? theme.colors.controlHoverC : Color.clear)
                )
                .contentShape(Rectangle())
                .opacity(enabled ? 1 : 0.35)
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 && enabled }
        .help(help)
        .disabled(!enabled)
    }

    private var side: CGFloat {
        max(22, CGFloat(theme.metrics.buttonSize))
    }
}

// MARK: Transport button

struct PlayerTransportButton: View {
    @Environment(\.playerTheme) private var theme
    let icon: String
    let help: String
    var primary: Bool = false
    var action: () -> Void

    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            Image(systemName: icon)
                .font(.system(size: CGFloat(theme.metrics.iconSize) * (primary ? 1.45 : 1.1), weight: primary ? .semibold : .medium))
                .foregroundStyle(primary ? theme.colors.accentC : theme.colors.foregroundC)
                .frame(width: primary ? primarySide : side, height: side)
                .background(
                    Circle()
                        .fill(hovering ? theme.colors.controlHoverC : Color.clear)
                )
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
        .help(help)
    }

    private var side: CGFloat {
        max(24, CGFloat(theme.metrics.buttonSize))
    }

    private var primarySide: CGFloat {
        side + 8
    }
}

// MARK: Generic slider

struct PlayerSlider: View {
    @Environment(\.playerTheme) private var theme
    @Binding var value: Double
    var range: ClosedRange<Double> = 0...1
    var showThumb: Bool = true
    var onEditingChanged: ((Bool) -> Void)? = nil

    @State private var hovering = false
    @State private var editing = false

    var body: some View {
        GeometryReader { geometry in
            let width = max(geometry.size.width, 1)
            let fraction = normalized(value)
            let barHeight = CGFloat(theme.metrics.sliderHeight)
            let thumbSize = CGFloat(theme.metrics.sliderThumbSize)
            ZStack(alignment: .leading) {
                Capsule()
                    .fill(theme.colors.sliderTrackC)
                    .frame(height: barHeight)
                Capsule()
                    .fill(theme.colors.accentC)
                    .frame(width: width * fraction, height: barHeight)
                if showThumb && (hovering || editing) {
                    Circle()
                        .fill(theme.colors.sliderThumbC)
                        .frame(width: thumbSize, height: thumbSize)
                        .shadow(color: theme.colors.shadowC, radius: 2, y: 0)
                        .offset(x: width * fraction - thumbSize / 2)
                }
            }
            .frame(maxHeight: .infinity)
            .contentShape(Rectangle())
            .gesture(
                DragGesture(minimumDistance: 0)
                    .onChanged { gesture in
                        editing = true
                        onEditingChanged?(true)
                        value = value(atX: gesture.location.x, width: width)
                    }
                    .onEnded { gesture in
                        value = value(atX: gesture.location.x, width: width)
                        editing = false
                        onEditingChanged?(false)
                    }
            )
        }
        .frame(height: max(CGFloat(theme.metrics.sliderThumbSize), CGFloat(theme.metrics.sliderHeight)))
        .onHover { hovering = $0 }
    }

    private func normalized(_ raw: Double) -> Double {
        let span = range.upperBound - range.lowerBound
        guard span > 0 else { return 0 }
        return min(max((raw - range.lowerBound) / span, 0), 1)
    }

    private func value(atX x: CGFloat, width: CGFloat) -> Double {
        let fraction = min(max(Double(x / width), 0), 1)
        return range.lowerBound + fraction * (range.upperBound - range.lowerBound)
    }
}

// MARK: Seek slider with buffered range + chapter markers

struct SeekSlider: View {
    @Environment(\.playerTheme) private var theme

    let currentTime: Double
    let duration: Double
    let bufferedTime: Double
    let chapters: [MediaChapter]
    let enabled: Bool
    let onScrub: (Double) -> Void
    let onCommit: (Double) -> Void

    @State private var hoverFraction: Double?
    @State private var dragFraction: Double?

    var body: some View {
        GeometryReader { geometry in
            let width = max(geometry.size.width, 1)
            let barHeight = max(3, CGFloat(theme.metrics.sliderHeight))
            let thumbSize = CGFloat(theme.metrics.sliderThumbSize)
            let fraction = dragFraction ?? playbackFraction
            let buffered = bufferedFraction
            ZStack(alignment: .leading) {
                Capsule().fill(theme.colors.sliderTrackC).frame(height: barHeight)
                Capsule().fill(theme.colors.sliderBufferedC)
                    .frame(width: width * buffered, height: barHeight)
                Capsule().fill(theme.colors.accentC)
                    .frame(width: width * fraction, height: barHeight)
                if duration > 0 {
                    ForEach(Array(chapters.enumerated()), id: \.offset) { _, chapter in
                        Rectangle()
                            .fill(theme.colors.foregroundC.opacity(0.45))
                            .frame(width: 1, height: barHeight + 4)
                            .offset(x: width * min(max(chapter.start / duration, 0), 1))
                    }
                }
                if dragFraction != nil || hoverFraction != nil {
                    Circle()
                        .fill(theme.colors.sliderThumbC)
                        .frame(width: thumbSize, height: thumbSize)
                        .shadow(color: theme.colors.shadowC, radius: 3)
                        .offset(x: width * fraction - thumbSize / 2)
                }
                if let hover = hoverFraction, duration > 0 {
                    timeBubble(seconds: hover * duration)
                        .offset(x: min(max(width * hover - 30, 0), max(width - 60, 0)))
                }
            }
            .frame(maxHeight: .infinity)
            .contentShape(Rectangle())
            .onContinuousHover { phase in
                switch phase {
                case .active(let location):
                    hoverFraction = min(max(Double(location.x / width), 0), 1)
                case .ended:
                    hoverFraction = nil
                }
            }
            .gesture(
                DragGesture(minimumDistance: 0)
                    .onChanged { gesture in
                        guard enabled, duration > 0 else { return }
                        let fraction = min(max(Double(gesture.location.x / width), 0), 1)
                        dragFraction = fraction
                        onScrub(fraction * duration)
                    }
                    .onEnded { gesture in
                        guard enabled, duration > 0 else { return }
                        let fraction = min(max(Double(gesture.location.x / width), 0), 1)
                        onCommit(fraction * duration)
                        dragFraction = nil
                    }
            )
        }
        .frame(height: max(14, CGFloat(theme.metrics.sliderThumbSize) + 6))
        .opacity(enabled ? 1 : 0.45)
    }

    private var playbackFraction: Double {
        guard duration > 0 else { return 0 }
        return min(max(currentTime / duration, 0), 1)
    }

    private var bufferedFraction: Double {
        guard duration > 0 else { return 0 }
        return min(max(bufferedTime / duration, 0), 1)
    }

    private func timeBubble(seconds: Double) -> some View {
        Text(PlayerTimeFormat.short(seconds))
            .font(PlayerFont.monospaced(theme.metrics.smallFontSize, theme: theme))
            .foregroundStyle(theme.colors.osdForegroundC)
            .padding(.horizontal, 6)
            .padding(.vertical, 3)
            .background(
                RoundedRectangle(cornerRadius: 4)
                    .fill(theme.colors.osdBackgroundC)
            )
            .offset(y: -22)
            .fixedSize()
    }
}

// MARK: Volume

struct VolumeControl: View {
    @Environment(\.playerTheme) private var theme
    @ObservedObject var playback: PlaybackEngine
    var compact: Bool = false

    var body: some View {
        HStack(spacing: 4) {
            PlayerIconButton(
                icon: volumeIcon,
                help: L("controls.mute", "Mute"),
                active: playback.muted,
                action: { playback.toggleMute() }
            )
            if !compact {
                PlayerSlider(value: Binding(
                    get: { Double(playback.volume) },
                    set: { playback.volume = Float(min(max($0, 0), 1)) }
                ))
                .frame(width: 74)
                Text(String(Int((playback.muted ? 0 : playback.volume) * 100)))
                    .font(PlayerFont.monospaced(theme.metrics.smallFontSize, theme: theme))
                    .foregroundStyle(theme.colors.secondaryTextC)
                    .frame(width: 26, alignment: .trailing)
            }
        }
    }

    private var volumeIcon: String {
        if playback.muted || playback.volume <= 0.001 { return "speaker.slash.fill" }
        if playback.volume < 0.34 { return "speaker.wave.1.fill" }
        if playback.volume < 0.67 { return "speaker.wave.2.fill" }
        return "speaker.wave.3.fill"
    }
}

// MARK: Speed menu

struct SpeedMenuButton: View {
    @Environment(\.playerTheme) private var theme
    @ObservedObject var playback: PlaybackEngine
    @ObservedObject var settingsStore: SettingsStore

    private let speeds: [Float] = [0.25, 0.5, 0.75, 1.0, 1.25, 1.5, 1.75, 2.0, 2.5, 3.0, 4.0]

    var body: some View {
        Menu {
            ForEach(speeds, id: \.self) { speed in
                Button(speedLabel(speed)) {
                    playback.setRate(speed)
                    if settingsStore.settings.playback.rememberSpeed {
                        settingsStore.settings.playback.defaultSpeed = speed
                    }
                }
            }
            Divider()
            Button(L("controls.speedReset", "Normal (1.00x)")) { playback.setRate(1.0) }
        } label: {
            Text(speedLabel(playback.rate))
                .font(PlayerFont.monospaced(theme.metrics.smallFontSize + 1, weight: .medium, theme: theme))
                .foregroundStyle(playback.rate == 1.0 ? theme.colors.secondaryTextC : theme.colors.accentC)
                .frame(minWidth: 38)
                .contentShape(Rectangle())
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .fixedSize()
        .help(L("controls.speed", "Speed"))
    }

    private func speedLabel(_ speed: Float) -> String {
        String(format: "%@%.2fx", speed == 1.0 ? "" : "", speed)
    }
}

// MARK: Repeat / shuffle

struct RepeatButton: View {
    @ObservedObject var playlist: PlaylistStore

    var body: some View {
        PlayerIconButton(
            icon: icon,
            help: help,
            active: playlist.repeatMode != .none,
            action: { playlist.cycleRepeatMode() }
        )
    }

    private var icon: String {
        switch playlist.repeatMode {
        case .none: return "repeat"
        case .all: return "repeat"
        case .one: return "repeat.1"
        }
    }

    private var help: String {
        switch playlist.repeatMode {
        case .none: return L("playlist.repeatNone", "Repeat: off")
        case .all: return L("playlist.repeatAll", "Repeat: all")
        case .one: return L("playlist.repeatOne", "Repeat: one")
        }
    }
}

struct ShuffleButton: View {
    @ObservedObject var playlist: PlaylistStore

    var body: some View {
        PlayerIconButton(
            icon: "shuffle",
            help: L("playlist.shuffle", "Shuffle"),
            active: playlist.shuffleEnabled,
            action: { playlist.toggleShuffle() }
        )
    }
}

// MARK: Track menus

enum PlayerTrackKind {
    case video, audio, subtitle
}

struct TrackMenuButton: View {
    @EnvironmentObject private var app: AppState
    @Environment(\.playerTheme) private var theme
    @ObservedObject var playback: PlaybackEngine
    let kind: PlayerTrackKind

    var body: some View {
        Menu {
            content
        } label: {
            Image(systemName: icon)
                .font(.system(size: CGFloat(theme.metrics.iconSize), weight: .medium))
                .foregroundStyle(hasTracks ? theme.colors.foregroundC : theme.colors.secondaryTextC)
                .frame(width: CGFloat(theme.metrics.buttonSize), height: CGFloat(theme.metrics.buttonSize))
                .contentShape(Rectangle())
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .fixedSize()
        .help(title)
    }

    @ViewBuilder
    private var content: some View {
        Text(title)
        Divider()
        if kind == .subtitle || kind == .audio {
            Button(L("tracks.none", "None")) { select(nil, index: -1) }
        }
        ForEach(Array(tracks.enumerated()), id: \.offset) { index, track in
            Button(trackLabel(track, index: index)) {
                select(track, index: index)
            }
        }
        if kind == .subtitle {
            Divider()
            Button(L("tracks.openFile", "Open subtitle file…")) { openSubtitleFile() }
            if app.subtitles.externalURL != nil {
                Button(L("tracks.closeSubtitle", "Close subtitle")) {
                    app.subtitles.unload()
                    app.osd(L("osd.subtitleClosed", "Subtitle closed"))
                }
            }
        }
        if kind == .audio {
            Divider()
            Button(L("tracks.externalAudio", "Load external audio…")) { openExternalAudio() }
        }
    }

    private var tracks: [MediaTrack] {
        switch kind {
        case .video: return app.availableVideoTracks
        case .audio: return app.availableAudioTracks
        case .subtitle: return app.availableSubtitleTracks
        }
    }

    private var hasTracks: Bool { !tracks.isEmpty }

    private var icon: String {
        switch kind {
        case .video: return "rectangle.on.rectangle"
        case .audio: return "waveform"
        case .subtitle: return "captions.bubble"
        }
    }

    private var title: String {
        switch kind {
        case .video: return L("tracks.video", "Video tracks")
        case .audio: return L("tracks.audio", "Audio tracks")
        case .subtitle: return L("tracks.subtitle", "Subtitle tracks")
        }
    }

    private func trackLabel(_ track: MediaTrack, index: Int) -> String {
        var parts: [String] = [String(index + 1) + "."]
        if !track.title.isEmpty { parts.append(track.title) }
        if !track.language.isEmpty { parts.append("[" + track.language + "]") }
        if !track.codec.isEmpty { parts.append(track.codec) }
        if track.channels > 0 { parts.append(String(track.channels) + "ch") }
        return parts.joined(separator: " ")
    }

    private func select(_ track: MediaTrack?, index: Int) {
        switch kind {
        case .subtitle:
            app.selectSubtitleTrack(track)
            if let track {
                app.osd(L("osd.subtitleTrack", "Subtitle") + " " + String(index + 1) + ": " + trackLabel(track, index: index))
            }
        case .audio:
            if index < 0 {
                app.osd(L("tracks.audioDefault", "Default audio track"))
                return
            }
            if MediaTrackSelection.selectAudioTrack(index, in: playback) {
                app.osd(L("osd.audioTrack", "Audio") + " " + String(index + 1))
            } else {
                app.osd(L("osd.trackUnavailable", "Track switching is not available for this file"))
            }
        case .video:
            guard index >= 0 else { return }
            if MediaTrackSelection.selectVideoTrack(index, in: playback) {
                app.osd(L("osd.videoTrack", "Video") + " " + String(index + 1))
            } else {
                app.osd(L("osd.trackUnavailable", "Track switching is not available for this file"))
            }
        }
    }

    private func openSubtitleFile() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        panel.allowedContentTypes = [.plainText, .data]
        if panel.runModal() == .OK, let url = panel.url,
           let asset = playback.player.currentItem?.asset {
            app.subtitles.load(url: url, for: asset)
            app.osd(L("osd.subtitleLoaded", "Subtitle loaded") + ": " + url.lastPathComponent)
        }
    }

    private func openExternalAudio() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        if panel.runModal() == .OK, let url = panel.url {
            app.osd(L("osd.externalAudioUnsupported",
                       "External audio tracks cannot be attached to AVPlayer items; remux first") + ": " + url.lastPathComponent)
        }
    }
}

// MARK: Aspect / rotation quick menus

struct AspectMenuButton: View {
    @EnvironmentObject private var app: AppState
    @Environment(\.playerTheme) private var theme
    @Binding var aspect: AspectRatioMode

    var body: some View {
        Menu {
            ForEach(AspectRatioMode.allCases, id: \.self) { mode in
                Button(label(for: mode)) { aspect = mode }
            }
            Divider()
            Button(L("menu.rotate", "Rotate") + ": 90°") { rotate(by: 90) }
            Button(L("menu.rotate", "Rotate") + ": 180°") { rotate(by: 180) }
            Button(L("menu.rotate", "Rotate") + ": 270°") { rotate(by: 270) }
            Divider()
            Button(L("menu.flipHorizontal", "Flip horizontally")) {
                app.settings.settings.video.flipHorizontal.toggle()
            }
            Button(L("menu.flipVertical", "Flip vertically")) {
                app.settings.settings.video.flipVertical.toggle()
            }
        } label: {
            Image(systemName: "aspectratio")
                .font(.system(size: CGFloat(theme.metrics.iconSize), weight: .medium))
                .foregroundStyle(theme.colors.secondaryTextC)
                .frame(width: CGFloat(theme.metrics.buttonSize), height: CGFloat(theme.metrics.buttonSize))
                .contentShape(Rectangle())
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .fixedSize()
        .help(L("menu.aspect", "Aspect Ratio"))
    }

    private func label(for mode: AspectRatioMode) -> String {
        switch mode {
        case .original: return L("aspect.original", "Original")
        case .ratio16x9: return "16:9"
        case .ratio4x3: return "4:3"
        case .fillScreen: return L("aspect.fill", "Fill screen")
        case .custom: return L("aspect.custom", "Custom…")
        }
    }

    private func rotate(by degrees: Int) {
        let current = app.settings.settings.video.rotate
        app.settings.settings.video.rotate = (current + degrees) % 360
    }
}

// MARK: AVFoundation track selection

@MainActor
enum MediaTrackSelection {
    static func selectAudioTrack(_ index: Int, in engine: PlaybackEngine) -> Bool {
        select(index, characteristic: .audible, in: engine)
    }

    static func selectVideoTrack(_ index: Int, in engine: PlaybackEngine) -> Bool {
        select(index, characteristic: .visual, in: engine)
    }

    private static func select(_ index: Int, characteristic: AVMediaCharacteristic, in engine: PlaybackEngine) -> Bool {
        guard let item = engine.player.currentItem,
              let group = item.asset.mediaSelectionGroup(forMediaCharacteristic: characteristic),
              index >= 0, index < group.options.count else { return false }
        item.select(group.options[index], in: group)
        return true
    }
}
