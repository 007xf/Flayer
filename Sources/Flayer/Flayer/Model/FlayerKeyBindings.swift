import AppKit

/// One key plus modifiers, independent of keyboard layout for special keys.
struct FlayerKeyChord: Codable, Hashable {
    /// Printable character (lowercased) or a special key name such as "left", "f5", "pageup", "keypad4".
    var key: String
    var command = false
    var option = false
    var control = false
    var shift = false

    init(key: String, command: Bool = false, option: Bool = false, control: Bool = false, shift: Bool = false) {
        self.key = key; self.command = command; self.option = option; self.control = control; self.shift = shift
    }

    init?(event: NSEvent) {
        let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        if let name = Self.specialKeys[event.keyCode] {
            key = name
        } else if let characters = event.charactersIgnoringModifiers?.lowercased(), let first = characters.first, !first.isWhitespace {
            key = String(first)
        } else {
            return nil
        }
        command = flags.contains(.command); option = flags.contains(.option)
        control = flags.contains(.control); shift = flags.contains(.shift)
    }

    /// Classic notation ("Ctrl+Alt+Left", "Shift+PgDn", "Numpad6"); Ctrl maps to ⌘ and Alt to ⌥ as in Mac ports.
    init?(classic raw: String) {
        let first = raw.components(separatedBy: "or").first ?? raw
        var parts = first.replacingOccurrences(of: " ", with: "").split(separator: "+").map(String.init)
        guard let last = parts.popLast(), !last.isEmpty else { return nil }
        for modifier in parts {
            switch modifier.lowercased() {
            case "ctrl": command = true
            case "alt": option = true
            case "shift": shift = true
            case "win": control = true
            default: return nil
            }
        }
        let lower = last.lowercased()
        let aliases = ["enter": "return", "del": "forwarddelete", "delete": "forwarddelete", "backspace": "delete", "pgup": "pageup",
                       "pgdn": "pagedown", "esc": "escape", "ins": "help", "insert": "help", "space": "space"]
        if let alias = aliases[lower] {
            key = alias
        } else if lower.hasPrefix("numpad") {
            key = "keypad" + lower.dropFirst(6)
        } else if Self.specialKeys.values.contains(lower) || lower.count == 1 {
            key = lower
        } else {
            return nil
        }
    }

    var display: String {
        var text = ""
        if control { text += "⌃" }
        if option { text += "⌥" }
        if shift { text += "⇧" }
        if command { text += "⌘" }
        let names = ["left": "←", "right": "→", "up": "↑", "down": "↓", "return": "↩", "space": FL("空格"), "tab": "⇥", "delete": "⌫",
                     "forwarddelete": "⌦", "escape": "⎋", "home": "↖", "end": "↘", "pageup": "⇞", "pagedown": "⇟", "help": "Insert",
                     "keypadenter": "⌤"]
        if let name = names[key] { return text + name }
        if key.hasPrefix("keypad") { return text + FL("小键盘") + key.dropFirst(6).uppercased() }
        return text + key.uppercased()
    }

    /// How a menu item's key equivalent reads, for example ⌥⌘P or ⌃⌘F.
    static func display(menuKey: String, modifiers: NSEvent.ModifierFlags) -> String {
        var text = ""
        if modifiers.contains(.control) { text += "⌃" }
        if modifiers.contains(.option) { text += "⌥" }
        if modifiers.contains(.shift) { text += "⇧" }
        if modifiers.contains(.command) { text += "⌘" }
        return text + (menuKey == " " ? FL("空格") : menuKey.uppercased())
    }

    static let specialKeys: [UInt16: String] = [
        36: "return", 48: "tab", 49: "space", 51: "delete", 53: "escape", 117: "forwarddelete", 115: "home", 119: "end",
        116: "pageup", 121: "pagedown", 123: "left", 124: "right", 125: "down", 126: "up", 114: "help",
        122: "f1", 120: "f2", 99: "f3", 118: "f4", 96: "f5", 97: "f6", 98: "f7", 100: "f8", 101: "f9", 109: "f10", 103: "f11", 111: "f12",
        82: "keypad0", 83: "keypad1", 84: "keypad2", 85: "keypad3", 86: "keypad4", 87: "keypad5", 88: "keypad6", 89: "keypad7",
        91: "keypad8", 92: "keypad9", 65: "keypad.", 67: "keypad*", 69: "keypad+", 78: "keypad-", 75: "keypad/", 76: "keypadenter",
    ]
}

/// Command → shortcut map (设置 › 键盘与鼠标). Custom bindings always apply; the classic
/// layout (catalog defaults, Ctrl→⌘, Alt→⌥) is opt-in because it overlaps Flayer's own keys.
/// In the player window, the local key monitor (FlayerWindowController.handleKey) runs an enabled binding before the menu sees the key.
@MainActor
@Observable
final class FlayerKeyBindings {
    static let shared = FlayerKeyBindings()

    private struct Stored: Codable {
        var custom: [String: FlayerKeyChord] = [:]
        var unbound: Set<String> = []
        var useClassicLayout = false
    }

    private(set) var custom: [String: FlayerKeyChord] = [:]
    /// Catalog defaults the user removed while the classic layout is on.
    private(set) var unbound: Set<String> = []
    var useClassicLayout = false { didSet { save() } }
    private var classicDefaults: [String: FlayerKeyChord] = [:]
    /// Counts every change of the bindings or of the classic defaults; caches that depend on them key on it.
    private(set) var revision = 0
    private static let defaultsKey = "flayer.keybindings.v1"

    @ObservationIgnored private let defaults: UserDefaults
    @ObservationIgnored private var ownerCache: (revision: Int, owners: [FlayerKeyChord: String])?

    private init() { defaults = FlayerUITestEnvironment.defaults ?? .standard; readStored() }

    /// Bindings stored in `defaults` (tests pass their own suite; the app uses `shared`).
    init(defaults: UserDefaults) { self.defaults = defaults; readStored() }

    /// True while the stored value is being read: assigning it must not write it back (nor count as a change).
    @ObservationIgnored private var isLoading = false

    private func readStored() {
        isLoading = true
        defer { isLoading = false }
        if let data = defaults.data(forKey: Self.defaultsKey),
           let stored = try? JSONDecoder().decode(Stored.self, from: data) {
            custom = stored.custom; unbound = stored.unbound; useClassicLayout = stored.useClassicLayout
        }
    }

    /// Reads classic default shortcuts from the command catalog.
    func load(entries: [FlayerCommandEntry]) {
        classicDefaults = Self.classicDefaults(for: entries)
        revision += 1
    }

    /// The classic default chord of every command the catalog gives a bindable shortcut (not applicable ones excluded).
    static func classicDefaults(for entries: [FlayerCommandEntry]) -> [String: FlayerKeyChord] {
        var defaults: [String: FlayerKeyChord] = [:]
        for entry in entries where !entry.availability.isNotApplicable {
            if let raw = entry.defaultShortcut, let chord = FlayerKeyChord(classic: raw) { defaults[entry.id.rawValue] = chord }
        }
        return defaults
    }

    /// Where several commands share a classic default chord, the one with the smallest id answers to it
    /// (see `command(for:)`); this is the table of chords that actually fire a command with the classic layout on.
    static func classicWinners(_ defaults: [String: FlayerKeyChord]) -> [String: FlayerKeyChord] {
        var owner: [FlayerKeyChord: String] = [:]
        for (id, chord) in defaults where owner[chord].map({ id < $0 }) ?? true { owner[chord] = id }
        return defaults.filter { owner[$0.value] == $0.key }
    }

    /// Configured binding, including a classic default shadowed by another command (as shown by settings).
    func chord(for id: FlayerCommandID) -> FlayerKeyChord? {
        if let chord = custom[id.rawValue] { return chord }
        guard useClassicLayout, !unbound.contains(id.rawValue) else { return nil }
        return classicDefaults[id.rawValue]
    }

    func classicDefault(for id: FlayerCommandID) -> FlayerKeyChord? { classicDefaults[id.rawValue] }

    /// A binding that reaches this command in the dispatcher; settings still show the configured chord separately.
    func effectiveChord(for id: FlayerCommandID) -> FlayerKeyChord? {
        guard let chord = chord(for: id), command(for: chord) == id else { return nil }
        return chord
    }

    func command(for event: NSEvent) -> FlayerCommandID? {
        guard let chord = FlayerKeyChord(event: event) else { return nil }
        return command(for: chord)
    }

    private func command(for chord: FlayerKeyChord) -> FlayerCommandID? {
        // The palette looks up the whole catalogue: build this once per revision, not once per row.
        if ownerCache?.revision != revision {
            var owners = Dictionary(custom.map { ($0.value, $0.key) }, uniquingKeysWith: { first, _ in first })
            if useClassicLayout {
                let eligible = classicDefaults.filter { !unbound.contains($0.key) && custom[$0.key] == nil && owners[$0.value] == nil }
                for (id, key) in Self.classicWinners(eligible) { owners[key] = id }
            }
            ownerCache = (revision, owners)
        }
        guard let id = ownerCache?.owners[chord] else { return nil }
        return FlayerCommandID(rawValue: id)
    }

    /// Other commands already using `chord`.
    func conflicts(for chord: FlayerKeyChord, excluding id: FlayerCommandID) -> [FlayerCommandID] {
        var ids = Set(custom.filter { $0.value == chord }.map(\.key))
        if useClassicLayout {
            ids.formUnion(classicDefaults.filter { $0.value == chord && custom[$0.key] == nil && !unbound.contains($0.key) }.map(\.key))
        }
        ids.remove(id.rawValue)
        return ids.sorted().map(FlayerCommandID.init(rawValue:))
    }

    /// The built-in key (Space, an arrow, F, M …) `chord` would take over, or nil. Reported apart from `conflicts(for:excluding:)`:
    /// `bind` removes whatever that returns, and a built-in key is not a command that can be unbound.
    func builtInConflict(for chord: FlayerKeyChord) -> FlayerBuiltInKey? {
        guard !chord.command, !chord.option, !chord.control else { return nil }
        return FlayerBuiltInKey.allCases.first { $0.chordKeys.contains(chord.key) }
    }

    /// No custom or unbound keys and the classic layout off: what a new install has (停用内置单键快捷键 is interface state, see `resetKeyboardSettings`).
    var isDefaultLayout: Bool { custom.isEmpty && unbound.isEmpty && !useClassicLayout }

    /// The bindings back to the defaults: no custom or unbound keys, the catalog's classic layout off.
    func restoreDefaultLayout() {
        custom = [:]; unbound = []
        useClassicLayout = false
        save()
    }

    /// True when the key settings differ from a new install's: any binding change, the classic layout, or the built-in keys switched off.
    func differsFromDefaults(builtInKeysOff: Bool) -> Bool { !isDefaultLayout || builtInKeysOff }

    /// 重置键盘设置: custom and unbound keys cleared, classic layout off, 停用内置单键快捷键 off. The hold-arrow and trackpad switches stay as they are.
    func resetKeyboardSettings(ui: FlayerUIState) {
        restoreDefaultLayout()
        ui.options.ignoreDefaultShortcuts = false
    }

    /// Assigns `chord`, removing it from any other command so one key never triggers two commands.
    func bind(_ chord: FlayerKeyChord, to id: FlayerCommandID) {
        for other in conflicts(for: chord, excluding: id) {
            custom[other.rawValue] = nil
            if classicDefaults[other.rawValue] == chord { unbound.insert(other.rawValue) }
        }
        custom[id.rawValue] = chord
        unbound.remove(id.rawValue)
        save()
    }

    func clear(_ id: FlayerCommandID) {
        custom[id.rawValue] = nil
        if classicDefaults[id.rawValue] != nil { unbound.insert(id.rawValue) }
        save()
    }

    func restoreDefault(_ id: FlayerCommandID) {
        custom[id.rawValue] = nil
        unbound.remove(id.rawValue)
        save()
    }

    func restoreAll() {
        custom = [:]; unbound = []
        save()
    }

    var customCount: Int { custom.count }

    func exportData() throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        return try encoder.encode(Stored(custom: custom, unbound: unbound, useClassicLayout: useClassicLayout))
    }

    func importData(_ data: Data) throws {
        let stored = try JSONDecoder().decode(Stored.self, from: data)
        custom = stored.custom; unbound = stored.unbound; useClassicLayout = stored.useClassicLayout
        save()
    }

    private func save() {
        guard !isLoading else { return }
        revision += 1
        let stored = Stored(custom: custom, unbound: unbound, useClassicLayout: useClassicLayout)
        if let data = try? JSONEncoder().encode(stored) { defaults.set(data, forKey: Self.defaultsKey) }
    }
}

extension FlayerCommandAvailability {
    var isNotApplicable: Bool { if case .notApplicable = self { return true }; return false }
    var isPlanned: Bool { if case .planned = self { return true }; return false }
    var isUsable: Bool {
        switch self {
        case .implemented, .partial: return true
        default: return false
        }
    }
}
