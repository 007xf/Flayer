import SwiftUI

// MARK: - On-screen display
//
// AppState publishes OSD strings (AppState.osd). Classic players show transient
// overlays for volume, speed, seek, snapshot, track changes, etc. We classify
// the message to pick an icon and, where possible, a progress bar value.

struct OSDEvent {
    enum Kind {
        case volume, mute, speed, seek, snapshot, capture, subtitle, audio, video
        case fullscreen, aspect, playlist, opening, fitScreen, info, error, success
    }

    var kind: Kind
    var icon: String
    var title: String?
    var value: String?
    var progress: Double?
}

enum OSDClassifier {
    static func classify(_ message: String) -> OSDEvent {
        let lower = message.lowercased()

        if let percent = percentage(in: message) {
            let muted = lower.contains("mute")
            return OSDEvent(kind: muted ? .mute : .volume,
                            icon: iconForVolume(percent / 100),
                            title: nil,
                            value: message,
                            progress: percent / 100)
        }
        if lower.contains("muted") || lower.contains("unmuted") {
            return OSDEvent(kind: .mute,
                            icon: lower.contains("unmuted") ? "speaker.wave.2.fill" : "speaker.slash.fill",
                            title: nil, value: message, progress: nil)
        }
        if let speed = speedValue(in: message) {
            return OSDEvent(kind: .speed, icon: "gauge.with.dots.needle.67percent",
                            title: "Speed", value: String(format: "%.2fx", speed), progress: nil)
        }
        if isTimeText(message) {
            return OSDEvent(kind: .seek, icon: "clock.arrow.circlepath",
                            title: "Seek", value: message, progress: nil)
        }
        if lower.contains("snapshot") || lower.contains("saved") {
            if lower.contains("fail") {
                return OSDEvent(kind: .error, icon: "exclamationmark.triangle.fill",
                                title: "Snapshot failed", value: message, progress: nil)
            }
            return OSDEvent(kind: .snapshot, icon: "camera.fill", title: nil, value: message, progress: nil)
        }
        if lower.contains("subtitle") {
            return OSDEvent(kind: .subtitle, icon: "captions.bubble.fill", title: nil, value: message, progress: nil)
        }
        if lower.contains("audio") {
            return OSDEvent(kind: .audio, icon: "waveform", title: nil, value: message, progress: nil)
        }
        if lower.contains("video") || lower.contains("track") {
            return OSDEvent(kind: .video, icon: "rectangle.on.rectangle", title: nil, value: message, progress: nil)
        }
        if lower.contains("opening") || lower.contains("loading") {
            return OSDEvent(kind: .opening, icon: "play.rectangle.fill", title: nil, value: message, progress: nil)
        }
        if lower.contains("full screen") || lower.contains("fullscreen") {
            return OSDEvent(kind: .fullscreen, icon: "arrow.up.left.and.arrow.down.right",
                            title: nil, value: message, progress: nil)
        }
        if lower.contains("fit screen") || lower.contains("aspect") {
            return OSDEvent(kind: .aspect, icon: "aspectratio", title: nil, value: message, progress: nil)
        }
        if lower.contains("fail") || lower.contains("error") {
            return OSDEvent(kind: .error, icon: "exclamationmark.triangle.fill", title: nil, value: message, progress: nil)
        }
        return OSDEvent(kind: .info, icon: "info.circle.fill", title: nil, value: message, progress: nil)
    }

    private static func percentage(in message: String) -> Double? {
        guard message.contains("%") else { return nil }
        let digits = message.filter { $0.isNumber }
        guard !digits.isEmpty, digits.count <= 3, let value = Double(digits) else { return nil }
        return min(max(value, 0), 100)
    }

    private static func speedValue(in message: String) -> Double? {
        guard message.hasSuffix("x"), message.contains(".") else { return nil }
        let digits = message.dropLast().filter { $0.isNumber || $0 == "." }
        return Double(digits)
    }

    private static func isTimeText(_ message: String) -> Bool {
        let pattern = "^[0-9]{1,2}:[0-9]{2}(:[0-9]{2})?$"
        return message.range(of: pattern, options: .regularExpression) != nil
    }

    static func iconForVolume(_ value: Double) -> String {
        if value <= 0.001 { return "speaker.slash.fill" }
        if value < 0.34 { return "speaker.wave.1.fill" }
        if value < 0.67 { return "speaker.wave.2.fill" }
        return "speaker.wave.3.fill"
    }
}

struct OSDView: View {
    @Environment(\.playerTheme) private var theme
    let message: String
    let osdEnabled: Bool

    var body: some View {
        if osdEnabled, !message.isEmpty {
            let event = OSDClassifier.classify(message)
            HStack(spacing: 10) {
                Image(systemName: event.icon)
                    .font(.system(size: CGFloat(theme.metrics.osdFontSize) + 3, weight: .semibold))
                    .foregroundStyle(theme.colors.osdAccentC)
                    .frame(width: 24)
                VStack(alignment: .leading, spacing: 4) {
                    if let title = event.title {
                        Text(title)
                            .font(PlayerFont.ui(theme.metrics.smallFontSize, weight: .medium, theme: theme))
                            .foregroundStyle(theme.colors.osdForegroundC.opacity(0.7))
                    }
                    Text(event.value ?? message)
                        .font(PlayerFont.ui(theme.metrics.osdFontSize, weight: .semibold, theme: theme))
                        .foregroundStyle(theme.colors.osdForegroundC)
                        .lineLimit(2)
                    if let progress = event.progress {
                        OSDProgressBar(value: progress)
                            .frame(width: 120, height: 3)
                    }
                }
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 10)
            .background(
                RoundedRectangle(cornerRadius: CGFloat(theme.metrics.cornerRadius) + 4)
                    .fill(theme.colors.osdBackgroundC)
                    .shadow(color: theme.colors.shadowC, radius: 8, y: 2)
            )
            .transition(.opacity.combined(with: .scale(scale: 0.96)))
        }
    }
}

struct OSDProgressBar: View {
    @Environment(\.playerTheme) private var theme
    let value: Double

    var body: some View {
        GeometryReader { geometry in
            ZStack(alignment: .leading) {
                Capsule().fill(theme.colors.osdForegroundC.opacity(0.25))
                Capsule()
                    .fill(theme.colors.osdAccentC)
                    .frame(width: max(2, geometry.size.width * min(max(value, 0), 1)))
            }
        }
    }
}
