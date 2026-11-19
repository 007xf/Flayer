import Foundation

// MARK: - Localization convenience
//
// UI code calls L("semantic.key", "English fallback") so the interface is always
// readable even before the language table has a translation, while still using
// the Lead-owned Localization.shared tables as the source of truth.

@MainActor
func L(_ key: String, _ fallback: String? = nil) -> String {
    let value = Localization.shared.t(key)
    if value != key { return value }
    return fallback ?? key
}

@MainActor
func LF(_ key: String, _ fallback: String, _ arguments: CVarArg...) -> String {
    String(format: L(key, fallback), arguments: arguments)
}

/// Command title through the classic localisation keys (cmd.ID_...).
@MainActor
func commandTitle(_ command: CommandID) -> String {
    let key = "cmd." + command.rawValue
    let value = Localization.shared.t(key)
    if value != key { return value }
    return command.rawTitle
}

extension CommandID {
    /// Human readable fallback derived from the classic command identifier
    /// (e.g. ID_PLAY_PAUSE -> "Play Pause") used until localisation is shipped.
    var rawTitle: String {
        var text = rawValue
        for prefix in ["ID_", "CMD_POPUPMENU_"] where text.hasPrefix(prefix) {
            text.removeFirst(prefix.count)
        }
        let words = text.split(separator: "_").map { $0.lowercased() }
        guard let first = words.first else { return rawValue }
        return ([first.prefix(1).uppercased() + first.dropFirst()] + words.dropFirst()).joined(separator: " ")
    }
}
