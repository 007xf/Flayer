import AppKit
import Foundation
import Combine

/// What the launch step needs from the legacy monitor (a test passes a spy).
@MainActor public protocol LegacyHotkeyMonitor: AnyObject { func install() }

/// Global (in-app) keyboard shortcut handling reproducing the classic hotkey system.
/// Bindings are stored in `HotkeySettings.mappings` as `CommandID.rawValue -> "ctrl+shift+s"`.
@MainActor
public final class HotkeyManager: ObservableObject, LegacyHotkeyMonitor {
    private let runCommand: (CommandID) -> Void
    private var monitor: Any?
    private var cancellables = Set<AnyCancellable>()
    private var bindings: [(key: String, modifiers: NSEvent.ModifierFlags, command: CommandID)] = []

    public convenience init(app: AppState) {
        self.init(hotkeys: app.settings.settings.hotkeys) { [weak app] in app?.handle($0) }
        app.settings.$settings
            .map { $0.hotkeys }
            .removeDuplicates()
            .sink { [weak self] hotkeys in
                self?.rebuild(hotkeys)
            }
            .store(in: &cancellables)
    }

    init(hotkeys: HotkeySettings, runCommand: @escaping (CommandID) -> Void) {
        self.runCommand = runCommand
        rebuild(hotkeys)
    }

    /// Whether the legacy monitor is installed at launch: only for the classic UI, and only while its hotkeys are enabled. The new UI
    /// routes every key itself (`FlayerKeyRouting`), so a second process-wide monitor would swallow what the router passes through.
    nonisolated public static func installsOnLaunch(classicUI: Bool, enabled: Bool) -> Bool { classicUI && enabled }

    /// The launch step: installs the monitor for the classic UI with its hotkeys enabled, and never even creates it otherwise (the
    /// monitor is an autoclosure, so the new UI never builds a `HotkeyManager`). Returns whether it was installed.
    @discardableResult
    public static func installAtLaunch(classicUI: Bool, enabled: Bool, monitor: @autoclosure () -> some LegacyHotkeyMonitor) -> Bool {
        guard installsOnLaunch(classicUI: classicUI, enabled: enabled) else { return false }
        monitor().install()
        return true
    }

    public func install() {
        guard monitor == nil else { return }
        monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self else { return event }
            return self.handle(event, keyWindow: NSApp.keyWindow) ? nil : event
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

    func handle(_ event: NSEvent, keyWindow: NSWindow?) -> Bool {
        FlayerInputOwnership.observe(event, keyWindow: keyWindow)
        guard FlayerInputOwnership.playerMayHandle(event, keyWindow: keyWindow) else { return false }
        let relevantModifiers: NSEvent.ModifierFlags = [.command, .control, .option, .shift]
        let pressed = event.modifierFlags.intersection(relevantModifiers)
        for binding in bindings where binding.modifiers == pressed {
            if let code = Self.keyCodes[binding.key] {
                if event.keyCode == code {
                    runCommand(binding.command)
                    return true
                }
            } else if let characters = event.charactersIgnoringModifiers?.lowercased(),
                      characters == binding.key {
                runCommand(binding.command)
                return true
            }
        }
        return false
    }

    public var registeredCommands: [CommandID] { bindings.map(\.command) }
}