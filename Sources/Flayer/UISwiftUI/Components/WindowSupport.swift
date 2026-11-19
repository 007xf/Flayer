import SwiftUI
import AppKit

// MARK: - Window plumbing
//
// NSViewRepresentable helpers that give SwiftUI access to the hosting NSWindow:
// window access, background dragging, always-on-top/mini-player behavior and a
// local key monitor implementing classic-style hotkeys.

struct WindowAccessor: NSViewRepresentable {
    var onResolve: (NSWindow?) -> Void

    func makeNSView(context: Context) -> NSView {
        let view = NSView()
        view.translatesAutoresizingMaskIntoConstraints = true
        DispatchQueue.main.async { onResolve(view.window) }
        return view
    }

    func updateNSView(_ nsView: NSView, context: Context) {
        DispatchQueue.main.async { onResolve(nsView.window) }
    }
}

struct WindowDragArea: NSViewRepresentable {
    func makeNSView(context: Context) -> NSView {
        DraggingView()
    }

    func updateNSView(_ nsView: NSView, context: Context) {}

    final class DraggingView: NSView {
        override var mouseDownCanMoveWindow: Bool { true }

        override func mouseDown(with event: NSEvent) {
            if event.clickCount == 2 {
                window?.zoom(nil)
            } else {
                window?.performDrag(with: event)
            }
        }
    }
}

struct PlayerWindowConfigurator: ViewModifier {
    @ObservedObject var settingsStore: SettingsStore
    var miniPlayer: Bool = false

    func body(content: Content) -> some View {
        content.background(
            WindowAccessor { window in
                guard let window else { return }
                window.titlebarAppearsTransparent = true
                window.titleVisibility = .hidden
                window.isMovableByWindowBackground = true
                window.backgroundColor = .black
                window.level = (miniPlayer || settingsStore.settings.ui.alwaysOnTop) ? .floating : .normal
                if miniPlayer {
                    window.collectionBehavior.insert(.canJoinAllSpaces)
                } else {
                    window.collectionBehavior.remove(.canJoinAllSpaces)
                }
                if let contentView = window.contentView {
                    contentView.wantsLayer = true
                    contentView.layer?.backgroundColor = NSColor.black.cgColor
                }
            }
        )
    }
}

extension View {
    func playerWindowConfiguration(settingsStore: SettingsStore, miniPlayer: Bool = false) -> some View {
        modifier(PlayerWindowConfigurator(settingsStore: settingsStore, miniPlayer: miniPlayer))
    }
}

// MARK: - Hotkey parsing

enum HotkeyParser {
    private static let modifierAliases: [String: String] = [
        "cmd": "cmd", "command": "cmd", "super": "cmd", "meta": "cmd",
        "ctrl": "ctrl", "control": "ctrl",
        "alt": "alt", "option": "alt", "opt": "alt",
        "shift": "shift"
    ]

    private static let keyAliases: [String: String] = [
        " ": "space", "spacebar": "space", "space": "space",
        "return": "return", "enter": "return", "⏎": "return",
        "esc": "escape", "escape": "escape",
        "right": "right", "rightarrow": "right", "→": "right",
        "left": "left", "leftarrow": "left", "←": "left",
        "up": "up", "uparrow": "up", "↑": "up",
        "down": "down", "downarrow": "down", "↓": "down",
        "pgup": "pageup", "pageup": "pageup",
        "pgdn": "pagedown", "pagedown": "pagedown",
        "del": "delete", "delete": "delete", "backspace": "delete",
        "ins": "insert", "insert": "insert",
        "home": "home", "end": "end", "tab": "tab"
    ]

    /// Canonical ordering keeps settings comparisons stable.
    private static let modifierOrder = ["ctrl", "alt", "shift", "cmd"]

    static func normalize(_ shortcut: String) -> String {
        let parts = shortcut
            .lowercased()
            .split(separator: "+", omittingEmptySubsequences: false)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
        var modifiers = Set<String>()
        var key = ""
        for part in parts {
            if let modifier = modifierAliases[part] {
                modifiers.insert(modifier)
            } else {
                key = keyAliases[part] ?? part
            }
        }
        var ordered: [String] = []
        for modifier in modifierOrder where modifiers.contains(modifier) {
            ordered.append(modifier)
        }
        if !key.isEmpty { ordered.append(key) }
        return ordered.joined(separator: "+")
    }

    static func keyToken(for event: NSEvent) -> String? {
        switch event.keyCode {
        case 49: return "space"
        case 36: return "return"
        case 53: return "escape"
        case 48: return "tab"
        case 51: return "delete"
        case 117: return "forwarddelete"
        case 123: return "left"
        case 124: return "right"
        case 125: return "down"
        case 126: return "up"
        case 115: return "home"
        case 119: return "end"
        case 116: return "pageup"
        case 121: return "pagedown"
        case 122: return "f1"
        case 120: return "f2"
        case 99: return "f3"
        case 118: return "f4"
        case 96: return "f5"
        case 97: return "f6"
        case 98: return "f7"
        case 100: return "f8"
        case 101: return "f9"
        case 109: return "f10"
        case 103: return "f11"
        case 111: return "f12"
        default:
            guard let characters = event.charactersIgnoringModifiers?.lowercased(), !characters.isEmpty else { return nil }
            return String(characters.prefix(1))
        }
    }

    static func describe(event: NSEvent) -> String {
        guard let key = keyToken(for: event) else { return "" }
        var parts: [String] = []
        let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        if flags.contains(.control) { parts.append("ctrl") }
        if flags.contains(.option) { parts.append("alt") }
        if flags.contains(.shift) { parts.append("shift") }
        if flags.contains(.command) { parts.append("cmd") }
        parts.append(key)
        return parts.joined(separator: "+")
    }

    /// Pretty macOS style key caps for table display ("ctrl+shift+s" -> "⌃⇧S").
    static func display(_ shortcut: String) -> String {
        let normalized = normalize(shortcut)
        guard !normalized.isEmpty else { return "" }
        let parts = normalized.split(separator: "+").map(String.init)
        var glyphs = ""
        for part in parts {
            switch part {
            case "cmd": glyphs += "⌘"
            case "ctrl": glyphs += "⌃"
            case "alt": glyphs += "⌥"
            case "shift": glyphs += "⇧"
            case "space": glyphs += "Space"
            case "return": glyphs += "↩"
            case "escape": glyphs += "Esc"
            case "tab": glyphs += "Tab"
            case "delete": glyphs += "⌫"
            case "left": glyphs += "←"
            case "right": glyphs += "→"
            case "up": glyphs += "↑"
            case "down": glyphs += "↓"
            default: glyphs += part.uppercased()
            }
        }
        return glyphs
    }
}

// MARK: - Key monitor

@MainActor
final class PlayerKeyMonitor {
    static let shared = PlayerKeyMonitor()

    private var monitor: Any?
    private weak var app: AppState?
    private weak var playerWindow: NSWindow?

    private init() {}

    func install(app: AppState, window: NSWindow?) {
        self.app = app
        if let window { self.playerWindow = window }
        guard monitor == nil else { return }
        monitor = NSEvent.addLocalMonitorForEvents(matching: [.keyDown]) { [weak self] event in
            guard let self else { return event }
            return self.handle(event)
        }
    }

    func uninstall() {
        if let monitor {
            NSEvent.removeMonitor(monitor)
            self.monitor = nil
        }
    }

    private func handle(_ event: NSEvent) -> NSEvent? {
        guard let app else { return event }
        if let playerWindow, let eventWindow = event.window, eventWindow !== playerWindow {
            return event
        }
        if NSApp.keyWindow?.firstResponder is NSTextView {
            return event
        }

        let hotkeys = app.settings.settings.hotkeys
        if hotkeys.enabled {
            let shortcut = HotkeyParser.describe(event: event)
            if !shortcut.isEmpty {
                for (rawCommand, binding) in hotkeys.mappings {
                    guard HotkeyParser.normalize(binding) == shortcut else { continue }
                    if let command = CommandID(rawValue: rawCommand) {
                        app.handle(command)
                        return nil
                    }
                }
            }
        }

        // Built-in fallbacks (classic defaults) when a mapping is absent.
        if event.modifierFlags.intersection(.deviceIndependentFlagsMask).isEmpty {
            switch event.keyCode {
            case 49: app.playPause(); return nil
            case 123: app.seek(by: -app.settings.settings.playback.seekStepSeconds); return nil
            case 124: app.seek(by: app.settings.settings.playback.seekStepSeconds); return nil
            case 126: app.changeVolume(by: 0.05); return nil
            case 125: app.changeVolume(by: -0.05); return nil
            case 36: app.toggleFullscreen(); return nil
            default:
                if let characters = event.charactersIgnoringModifiers?.lowercased() {
                    switch characters {
                    case "f": app.toggleFullscreen(); return nil
                    case "m": app.toggleMute(); return nil
                    case "s": app.snapshot(); return nil
                    case "p": app.togglePlaylist(); return nil
                    default: break
                    }
                }
            }
        } else if event.modifierFlags.contains(.command) {
            return event
        }
        return event
    }
}

// MARK: - Hotkey recorder

struct HotkeyRecorderField: NSViewRepresentable {
    let shortcut: String
    var onChange: (String) -> Void

    func makeNSView(context: Context) -> RecorderView {
        let view = RecorderView()
        view.currentShortcut = shortcut
        view.onChange = onChange
        return view
    }

    func updateNSView(_ nsView: RecorderView, context: Context) {
        nsView.currentShortcut = shortcut
        nsView.onChange = onChange
        nsView.needsDisplay = true
    }

    final class RecorderView: NSView {
        var currentShortcut: String = ""
        var onChange: ((String) -> Void)?
        private var recording = false

        override var acceptsFirstResponder: Bool { true }
        override var intrinsicContentSize: NSSize { NSSize(width: 130, height: 22) }

        override func mouseDown(with event: NSEvent) {
            recording = true
            needsDisplay = true
            window?.makeFirstResponder(self)
        }

        override func keyDown(with event: NSEvent) {
            if event.keyCode == 53 {
                recording = false
                needsDisplay = true
                return
            }
            let shortcut = HotkeyParser.describe(event: event)
            guard !shortcut.isEmpty else { return }
            currentShortcut = shortcut
            onChange?(shortcut)
            recording = false
            needsDisplay = true
        }

        override func draw(_ dirtyRect: NSRect) {
            let rect = bounds.insetBy(dx: 1, dy: 1)
            let path = NSBezierPath(roundedRect: rect, xRadius: 5, yRadius: 5)
            (recording ? NSColor.controlAccentColor.withAlphaComponent(0.18) : NSColor.controlBackgroundColor).setFill()
            path.fill()
            (recording ? NSColor.controlAccentColor : NSColor.separatorColor).setStroke()
            path.lineWidth = 1
            path.stroke()

            let text: String
            if recording {
                text = "Press shortcut… (Esc cancels)"
            } else if currentShortcut.isEmpty {
                text = "Click to record"
            } else {
                text = HotkeyParser.display(currentShortcut)
            }
            let attributes: [NSAttributedString.Key: Any] = [
                .font: NSFont.systemFont(ofSize: 11),
                .foregroundColor: recording ? NSColor.controlAccentColor : NSColor.labelColor
            ]
            let size = text.size(withAttributes: attributes)
            let point = NSPoint(x: 8, y: (bounds.height - size.height) / 2)
            text.draw(at: point, withAttributes: attributes)
        }
    }
}
