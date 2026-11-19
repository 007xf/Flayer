import AppKit

extension NSColor {
    convenience init?(hex: String, fallback: NSColor = .black) {
        var text = hex.trimmingCharacters(in: .whitespacesAndNewlines)
        if text.hasPrefix("#") { text.removeFirst() }
        if text.count == 8 {
            guard let value = UInt32(text, radix: 16) else { return nil }
            self.init(srgbRed: CGFloat((value >> 24) & 0xFF) / 255,
                      green: CGFloat((value >> 16) & 0xFF) / 255,
                      blue: CGFloat((value >> 8) & 0xFF) / 255,
                      alpha: CGFloat(value & 0xFF) / 255)
            return
        }
        if text.count == 6 {
            guard let value = UInt32(text, radix: 16) else { return nil }
            self.init(srgbRed: CGFloat((value >> 16) & 0xFF) / 255,
                      green: CGFloat((value >> 8) & 0xFF) / 255,
                      blue: CGFloat(value & 0xFF) / 255,
                      alpha: 1)
            return
        }
        if text.count == 3 {
            text = text.map { "\($0)\($0)" }.joined()
            guard let value = UInt32(text, radix: 16) else { return nil }
            self.init(srgbRed: CGFloat((value >> 8) & 0xFF) / 255,
                      green: CGFloat((value >> 4) & 0xF0) / 255,
                      blue: CGFloat(value & 0xFF) / 255,
                      alpha: 1)
            return
        }
        return nil
    }

    static func themed(_ hex: String) -> NSColor { NSColor(hex: hex) ?? .black }
}

extension Theme {
    var backgroundColor: NSColor { NSColor.themed(colors.background) }
    var foregroundColor: NSColor { NSColor.themed(colors.foreground) }
    var accentColor: NSColor { NSColor.themed(colors.accent) }
    var controlColor: NSColor { NSColor.themed(colors.control) }
    var playlistBackgroundColor: NSColor { NSColor.themed(colors.playlistBackground) }
    var subtitleColor: NSColor { NSColor.themed(colors.subtitleText) }
    var subtitleOutlineColor: NSColor { NSColor.themed(colors.subtitleOutline) }
}

enum SFIcon {
    static func image(_ name: String, description: String? = nil) -> NSImage? {
        NSImage(systemSymbolName: name, accessibilityDescription: description)
    }
}
