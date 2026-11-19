import AppKit
import Foundation
import Combine

/// Global (in-app) keyboard shortcut handling reproducing the classic hotkey system.
/// Bindings are stored in `HotkeySettings.mappings` as `CommandID.rawValue -> "ctrl+shift+s"`.
@MainActor
public final class HotkeyManager: ObservableObject {
    private weak var app: AppState?
    private var monitor: Any?
    private var cancellables = Set<AnyCancellable>()
    private var bindings: [(key: String, modifiers: NSEvent.ModifierFlags, command: CommandID)] = []

    public init(app: AppState) {
        self.app = app
        app.settings.$settings
            .map { $0.hotkeys }
            .removeDuplicates()
            .sink { [weak self] hotkeys in
                self?.rebuild(hotkeys)
            }
            .store(in: &cancellables)
        rebuild(app.settings.settings.hotkeys)
    }

    public func install() {
        guard monitor == nil else { return }
        monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self else { return event }
            return self.handle(event) ? nil : event
        }
    }

    public func uninstall() {
        if let monitor { NSEvent.removeMonitor(monitor) }
        monitor = nil
    }

    /// Rebuilds the binding table from settings.
    public func rebuild(_ hotkeys: HotkeySettings) {
        bindings.removeAll()
        guard hotkeys.enabled else { return }
        for (commandID, shortcut) in hotkeys.mappings {
            guard let command = CommandID(rawValue: commandID) else { continue }
            if let parsed = Self.parse(shortcut) {
                bindings.append((parsed.key, parsed.modifiers, command))
            }
        }
    }

    public static func parse(_ shortcut: String) -> (key: String, modifiers: NSEvent.ModifierFlags)? {
        let parts = shortcut.lowercased().split(separator: "+").map { $0.trimmingCharacters(in: .whitespaces) }
        guard let key = parts.last, !key.isEmpty else { return nil }
        var modifiers: NSEvent.ModifierFlags = []
        for modifier in parts.dropLast() {
            switch modifier {
            case "cmd", "command", "meta": modifiers.insert(.command)
            case "ctrl", "control": modifiers.insert(.control)
            case "alt", "option", "opt": modifiers.insert(.option)
            case "shift": modifiers.insert(.shift)
            default: break
            }
        }
        return (key, modifiers)
    }

    /// Maps named keys to macOS virtual key codes (layout independent).
    private static let keyCodes: [String: UInt16] = [
        "space": 49, "return": 36, "enter": 36, "escape": 53, "esc": 53, "tab": 48,
        "delete": 51, "backspace": 51, "forwarddelete": 117, "home": 115, "end": 119,
        "pageup": 116, "pagedown": 121, "left": 123, "right": 124, "down": 125, "up": 126,
        "f1": 122, "f2": 120, "f3": 99, "f4": 118, "f5": 96, "f6": 97, "f7": 98,
        "f8": 100, "f9": 101, "f10": 109, "f11": 103, "f12": 111
    ]

    private func handle(_ event: NSEvent) -> Bool {
        // Ignore shortcuts while typing into a text field.
        if let responder = NSApp.keyWindow?.firstResponder,
           responder is NSTextView || responder is NSTextField {
            return false
        }
        let relevantModifiers: NSEvent.ModifierFlags = [.command, .control, .option, .shift]
        let pressed = event.modifierFlags.intersection(relevantModifiers)
        for binding in bindings where binding.modifiers == pressed {
            if let code = Self.keyCodes[binding.key] {
                if event.keyCode == code {
                    app?.handle(binding.command)
                    return true
                }
            } else if let characters = event.charactersIgnoringModifiers?.lowercased(),
                      characters == binding.key {
                app?.handle(binding.command)
                return true
            }
        }
        return false
    }

    public var registeredCommands: [CommandID] { bindings.map(\.command) }
}