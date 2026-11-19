import Foundation

/// Display text for catalog commands: classic titles carry printf markers, the
/// Chinese interface uses the catalog's Chinese titles and paths, the English one
/// its English titles and paths, and every other language its own text (strings
/// table, then the table's catalog section) for the Chinese title or crumb where it has one, the catalog's English otherwise.
enum FlayerCommandText {
    static func title(_ raw: String) -> String {
        raw.replacingOccurrences(of: "%s", with: "")
            .replacingOccurrences(of: "%d", with: "")
            .replacingOccurrences(of: "  ", with: " ")
            .trimmingCharacters(in: .whitespaces)
    }

    static func path(_ raw: [String]) -> [String] {
        raw.filter { !roots.contains($0) }.map(title)
    }

    /// The command title in the interface language.
    static func title(_ entry: FlayerCommandEntry) -> String {
        switch FlayerL10n.current {
        case .zhHans: return title(entry.titleZH)
        case .en: return title(entry.titleEN)
        default: return FlayerL10n.commandName(of: title(entry.titleZH)) ?? title(entry.titleEN)
        }
    }

    /// A dynamic title from command state, written in the source language.
    static func stateTitle(_ raw: String) -> String { FlayerL10n.display(title(raw)) }

    /// The breadcrumb in the interface language: the catalog's English path, with the
    /// catalog's crumb names for Flayer's own commands (CommandCatalog.englishPath).
    static func path(_ entry: FlayerCommandEntry) -> [String] {
        switch FlayerL10n.current {
        case .zhHans:
            return path(entry.path)
        case .en:
            if let english = englishPaths[entry.id.rawValue], english.count == entry.path.count { return path(english).map(FlayerL10n.display) }
            return path(entry.path).map(FlayerL10n.display)
        default:
            let english = englishPaths[entry.id.rawValue].flatMap { $0.count == entry.path.count ? $0 : nil } ?? entry.path
            return zip(entry.path, english).filter { !isRoot($0.0) && !isRoot($0.1) }.map { crumb($0.0, english: $0.1) }
        }
    }

    private static let roots: Set<String> = ["Popup Menu", "弹出菜单", "右键菜单"]  // l10n-ignore
    private static func isRoot(_ crumb: String) -> Bool { roots.contains(crumb) }

    /// Contexts for bare breadcrumbs whose plain strings-table entry is the verb ("播放" is Play as an action, Playback as the
    /// menu name).
    private static let crumbContexts: [String: String] = ["播放": "playback"]  // l10n-ignore

    /// One breadcrumb in a language that is neither Chinese nor English: the language's own text for the Chinese crumb, else the
    /// English one (a crumb the catalog does not name in English is still Chinese and goes through the tables).
    static func crumb(_ chinese: String, english: String) -> String {
        let cleaned = title(chinese)
        if let context = crumbContexts[cleaned], let contextual = FlayerL10n.translation(of: cleaned + "|" + context) {
            return contextual
        }
        return FlayerL10n.commandName(of: cleaned) ?? FlayerL10n.display(title(english))
    }

    private static let englishPaths: [String: [String]] = {
        guard let catalog = try? CommandCatalog() else { return [:] }
        return Dictionary(uniqueKeysWithValues: catalog.records.map { ($0.id, catalog.englishPath(of: $0)) })
    }()
}
