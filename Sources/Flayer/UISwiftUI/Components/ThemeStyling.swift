import SwiftUI
import AppKit

// MARK: - Theme styling bridge
//
// SwiftUI/AppKit accessors for the semantic Theme model. Keeping hex parsing in
// one place means bundled JSON themes and imported .dsf skins are rendered by
// the exact same code paths.

public extension Color {
    /// Creates a color from "#RRGGBB" or "#RRGGBBAA" (also accepts without #).
    init(hex: String, fallback: Color = .gray) {
        let cleaned = hex.trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "#", with: "")
        var value: UInt64 = 0
        guard Scanner(string: cleaned).scanHexInt64(&value) else {
            self = fallback
            return
        }
        let r, g, b, a: Double
        switch cleaned.count {
        case 6:
            r = Double((value >> 16) & 0xFF) / 255
            g = Double((value >> 8) & 0xFF) / 255
            b = Double(value & 0xFF) / 255
            a = 1
        case 8:
            r = Double((value >> 24) & 0xFF) / 255
            g = Double((value >> 16) & 0xFF) / 255
            b = Double((value >> 8) & 0xFF) / 255
            a = Double(value & 0xFF) / 255
        default:
            self = fallback
            return
        }
        self.init(.sRGB, red: r, green: g, blue: b, opacity: a)
    }
}

public extension NSColor {
    /// NSColor equivalent used by AppKit subtitle rendering.
    convenience init(hexString: String, fallback: NSColor = .white) {
        let cleaned = hexString.trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "#", with: "")
        var value: UInt64 = 0
        guard Scanner(string: cleaned).scanHexInt64(&value) else {
            self.init(cgColor: fallback.cgColor) ?? NSColor.white
            return
        }
        let r, g, b, a: Double
        switch cleaned.count {
        case 6:
            r = Double((value >> 16) & 0xFF) / 255
            g = Double((value >> 8) & 0xFF) / 255
            b = Double(value & 0xFF) / 255
            a = 1
        case 8:
            r = Double((value >> 24) & 0xFF) / 255
            g = Double((value >> 16) & 0xFF) / 255
            b = Double((value >> 8) & 0xFF) / 255
            a = Double(value & 0xFF) / 255
        default:
            self.init(cgColor: fallback.cgColor) ?? NSColor.white
            return
        }
        self.init(srgbRed: r, green: g, blue: b, alpha: a)
    }
}

public extension ThemeColors {
    var backgroundC: Color { Color(hex: background) }
    var videoBackgroundC: Color { Color(hex: videoBackground) }
    var foregroundC: Color { Color(hex: foreground) }
    var secondaryTextC: Color { Color(hex: secondaryText) }
    var accentC: Color { Color(hex: accent) }
    var accentTextC: Color { Color(hex: accentText) }
    var controlC: Color { Color(hex: control) }
    var controlHoverC: Color { Color(hex: controlHover) }
    var controlPressedC: Color { Color(hex: controlPressed) }
    var controlBorderC: Color { Color(hex: controlBorder) }
    var titleBarC: Color { Color(hex: titleBar) }
    var titleBarTextC: Color { Color(hex: titleBarText) }
    var playlistBackgroundC: Color { Color(hex: playlistBackground) }
    var playlistHeaderC: Color { Color(hex: playlistHeader) }
    var playlistSelectionC: Color { Color(hex: playlistSelection) }
    var playlistTextC: Color { Color(hex: playlistText) }
    var playlistSecondaryTextC: Color { Color(hex: playlistSecondaryText) }
    var playlistBorderC: Color { Color(hex: playlistBorder) }
    var sliderTrackC: Color { Color(hex: sliderTrack) }
    var sliderBufferedC: Color { Color(hex: sliderBuffered) }
    var sliderThumbC: Color { Color(hex: sliderThumb) }
    var osdBackgroundC: Color { Color(hex: osdBackground) }
    var osdForegroundC: Color { Color(hex: osdForeground) }
    var osdAccentC: Color { Color(hex: osdAccent) }
    var menuBackgroundC: Color { Color(hex: menuBackground) }
    var menuTextC: Color { Color(hex: menuText) }
    var menuHoverC: Color { Color(hex: menuHover) }
    var subtitleTextC: Color { Color(hex: subtitleText) }
    var subtitleOutlineC: Color { Color(hex: subtitleOutline) }
    var errorC: Color { Color(hex: error) }
    var successC: Color { Color(hex: success) }
    var shadowC: Color { Color(hex: shadow) }
}

// MARK: - Environment

private struct PlayerThemeKey: EnvironmentKey {
    static let defaultValue: Theme = .fallback
}

public extension EnvironmentValues {
    var playerTheme: Theme {
        get { self[PlayerThemeKey.self] }
        set { self[PlayerThemeKey.self] = newValue }
    }
}

public extension View {
    func playerTheme(_ theme: Theme) -> some View {
        environment(\.playerTheme, theme)
    }
}

// MARK: - Fonts

enum PlayerFont {
    /// Resolves the theme/skin font against the macOS font catalog. Classic
    /// skins ask for Windows fonts (Tahoma, Segoe UI, ...) so we gracefully fall
    /// back to the system font when the family is missing.
    static func ui(_ size: Double, weight: Font.Weight = .regular, theme: Theme) -> Font {
        if theme.assets.fontName != "system" {
            let name = theme.assets.fontName
            if NSFont(name: name, size: CGFloat(size)) != nil {
                return .custom(name, size: CGFloat(size))
            }
        }
        return .system(size: CGFloat(size), weight: weight)
    }

    static func monospaced(_ size: Double, weight: Font.Weight = .regular, theme: Theme) -> Font {
        .system(size: CGFloat(size), weight: weight, design: .monospaced)
    }
}

// MARK: - Uptime formatting helpers

enum PlayerTimeFormat {
    /// Classic-style time text: mm:ss below one hour, h:mm:ss otherwise.
    static func short(_ seconds: Double) -> String {
        guard seconds.isFinite, seconds >= 0 else { return "00:00" }
        let total = Int(seconds.rounded())
        let h = total / 3600, m = (total % 3600) / 60, s = total % 60
        return h > 0 ? String(format: "%d:%02d:%02d", h, m, s) : String(format: "%02d:%02d", m, s)
    }

    static func long(_ seconds: Double) -> String {
        guard seconds.isFinite, seconds >= 0 else { return "00:00:00" }
        let total = Int(seconds.rounded())
        return String(format: "%02d:%02d:%02d", total / 3600, (total % 3600) / 60, total % 60)
    }
}
