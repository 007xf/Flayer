import Foundation
import os

/// Interface language for the Flayer frontend and the user-visible messages of
/// the backend. Source strings are Simplified Chinese and double as keys; every
/// other language has a table in Resources/Localization/<code>.json. The
/// language is fixed for the process (macOS apps switch language on relaunch).
///
/// Lookup order (rule L1): the table of the language in use, then the English
/// table, then the source text. A value whose placeholders do not fit the
/// arguments is skipped in the same order.
public enum FlayerL10n {
    public enum Language: String, Sendable, CaseIterable, Identifiable, Hashable {
        case zhHans = "zh-Hans", zhHant = "zh-Hant", en, ja, ko, es, fr, de, ptBR = "pt-BR", ru

        public var id: String { rawValue }

        /// The language's own name, as the picker lists it. Never translated.
        public var endonym: String {
            switch self {
            case .zhHans: return "简体中文"  // l10n-ignore
            case .zhHant: return "繁體中文"  // l10n-ignore
            case .en: return "English"
            case .ja: return "日本語"  // l10n-ignore
            case .ko: return "한국어"
            case .es: return "Español"
            case .fr: return "Français"
            case .de: return "Deutsch"
            case .ptBR: return "Português (Brasil)"
            case .ru: return "Русский"
            }
        }

        /// The source text is Simplified Chinese: nothing is looked up for it.
        public var usesSourceText: Bool { self == .zhHans }

        /// Maps a language identifier (an AppleLanguages entry such as "zh-Hant-HK", "pt-PT", "es-419")
        /// to the Flayer language that serves it; anything Flayer does not have is English.
        public static func matching(_ identifier: String) -> Language {
            let head = identifier.split(separator: "@", maxSplits: 1, omittingEmptySubsequences: false).first.map(String.init) ?? ""
            let normalized = head.replacingOccurrences(of: "_", with: "-").trimmingCharacters(in: .whitespacesAndNewlines)
            guard !normalized.isEmpty else { return .en }
            let parsed = Locale.Language(identifier: normalized)
            switch parsed.languageCode?.identifier.lowercased() {
            case "zh":
                if let script = parsed.script?.identifier.lowercased() { return script == "hant" ? .zhHant : .zhHans }
                switch parsed.region?.identifier.uppercased() {
                case "TW", "HK", "MO": return .zhHant
                default: return .zhHans
                }
            case "ja": return .ja
            case "ko": return .ko
            case "es": return .es
            case "fr": return .fr
            case "de": return .de
            case "pt": return .ptBR
            case "ru": return .ru
            default: return .en
            }
        }

        /// The language in use for a launch: the explicit choice (the application's own AppleLanguages) when there is
        /// one, otherwise the first language of the system's list; only the first entry of either counts.
        public static func decide(explicit: [String]?, system: [String]?) -> Language {
            func first(_ list: [String]?) -> String? {
                guard let entry = list?.first, !entry.trimmingCharacters(in: .whitespaces).isEmpty else { return nil }
                return entry
            }
            return matching(first(explicit) ?? first(system) ?? "en")
        }
    }

    /// Tests switch language per task without touching process state.
    @TaskLocal public static var override: Language?

    public static var current: Language { override ?? resolved }

    /// True when the text shown is the source text (Simplified Chinese) and nothing is looked up.
    public static var usesSourceText: Bool { current.usesSourceText }

    // MARK: Launch

    private struct LaunchState {
        var override: Language?
        var decided: Language?
        var frozen = false
    }
    private static let launchState = OSAllocatedUnfairLock(initialState: LaunchState())

    /// A language that takes the place of the bundle's own decision for the whole process (the snapshot mode sets
    /// one). It can be set once, before the language is first used; false when it is too late.
    @discardableResult
    public static func setLaunchOverride(_ language: Language) -> Bool {
        launchState.withLock { state in
            guard !state.frozen, state.override == nil else { return false }
            state.override = language
            return true
        }
    }

    /// The language a launch uses, or nil when the process was started with an `-AppleLanguages` argument (UI tests
    /// do this): the argument wins and nothing is touched.
    /// `preferred` (the process's `Locale.preferredLanguages`) is consulted only when there is no explicit choice and the global
    /// AppleLanguages value could not be read (nil, empty or blank); English follows when that is empty too.
    static func launchDecision(arguments: [String], explicit: [String]?, system: [String]?, preferred: [String] = []) -> Language? {
        guard !arguments.contains("-AppleLanguages") else { return nil }
        func usable(_ list: [String]?) -> Bool { !(list?.first?.trimmingCharacters(in: .whitespaces).isEmpty ?? true) }
        return Language.decide(explicit: explicit, system: usable(system) ? system : preferred)
    }

    /// Decides the interface language once, before the application object exists, and hands it to the system for
    /// this launch (the volatile argument domain) so that AppKit's own strings, standard panels and menus use it
    /// too. Nothing is stored: without an explicit choice a later change of the system language is followed at
    /// the next launch. Only a packaged application is touched; `swift test` and `swift run` are not.
    public static func prepareLaunchLanguage(arguments: [String] = ProcessInfo.processInfo.arguments) {
        guard Bundle.main.bundleURL.pathExtension == "app" else { return }
        let defaults = UserDefaults.standard
        let explicit = Bundle.main.bundleIdentifier.flatMap { defaults.persistentDomain(forName: $0)?["AppleLanguages"] as? [String] }
        // Not Locale.preferredLanguages: that list already contains the application's own value.
        let system = CFPreferencesCopyValue("AppleLanguages" as CFString, kCFPreferencesAnyApplication, kCFPreferencesCurrentUser,
                                            kCFPreferencesAnyHost) as? [String]
        guard let language = launchDecision(arguments: arguments, explicit: explicit, system: system, preferred: Locale.preferredLanguages) else { return }
        var domain = defaults.volatileDomain(forName: UserDefaults.argumentDomain)
        domain["AppleLanguages"] = [language.rawValue]
        defaults.setVolatileDomain(domain, forName: UserDefaults.argumentDomain)
        launchState.withLock { $0.decided = language }
    }

    /// The process's own language: a launch override; a packaged application's decision (or, when the system was
    /// handed an `-AppleLanguages` argument, the bundle's matching localization); the source language for anything
    /// that is not a packaged application, such as `swift test`.
    static func resolveLanguage(launchOverride: Language?, decided: Language?, isPackaged: Bool, localizations: [String],
                                preferred: () -> String?) -> Language {
        if let launchOverride { return launchOverride }
        guard isPackaged, localizations.contains("en") else { return .zhHans }
        if let decided { return decided }
        return Language.matching(preferred() ?? "en")
    }

    static let resolved: Language = {
        let state = launchState.withLock { state -> LaunchState in state.frozen = true; return state }
        let available = Bundle.main.localizations
        return resolveLanguage(launchOverride: state.override, decided: state.decided,
                               isPackaged: Bundle.main.bundleURL.pathExtension == "app", localizations: available,
                               preferred: { Bundle.preferredLocalizations(from: available, forPreferences: nil).first })
    }()

    // MARK: Formatting (rule L5)

    /// The locale display formatting (dates, sizes, numbers, lists) uses. In a packaged application that follows the
    /// system's language the launch decision has already handed the language to the system, so this is `Locale.current`
    /// (the language in use with the user's own region). Under an override (tests, the snapshot mode) and in a process
    /// that is not a packaged application the result must not depend on the machine: Simplified Chinese and English are
    /// fixed, and every other language takes the user's own locale when it is in that language and script, the bare
    /// language otherwise. Machine formats (file names, logs, protocols) keep en_US_POSIX and do not come here.
    public static var locale: Locale {
        let overridden = launchState.withLock { $0.override != nil }
        if override == nil, !overridden, Bundle.main.bundleURL.pathExtension == "app" { return .current }
        return locale(for: current, system: .current)
    }

    static func locale(for language: Language, system: Locale) -> Locale {
        switch language {
        case .zhHans: return Locale(identifier: "zh-Hans")
        case .en: return Locale(identifier: "en")
        default: break
        }
        /// The language and script a locale writes, filled in where the identifier leaves them out (zh_CN is Hans, zh_TW is Hant).
        func shape(_ language: Locale.Language) -> [String?] {
            let full = Locale.Language(identifier: language.maximalIdentifier)
            return [full.languageCode?.identifier, full.script?.identifier]
        }
        let wanted = Locale.Language(identifier: language.rawValue)
        return shape(system.language) == shape(wanted) ? system : Locale(identifier: language.rawValue)
    }

    /// A number readout in the decimal separator of the language in use ("1,5×" in German): `String(format:)` with the locale.
    public static func decimal(_ format: String, _ arguments: CVarArg...) -> String {
        String(format: format, locale: locale, arguments: arguments)
    }

    /// Items joined the way the language writes a list ("a, b and c"; "a、b、c").
    public static func list(_ items: [String]) -> String {
        let formatter = ListFormatter()
        formatter.locale = locale
        return formatter.string(from: items) ?? items.joined(separator: ", ")
    }

    /// A whole-number percentage of a 0...1 fraction ("50%", "50 %" where the language writes a space).
    public static func percent(_ fraction: Double) -> String {
        fraction.formatted(.percent.precision(.fractionLength(0)).locale(locale))
    }

    /// The form text is compared in by every search (rule L6): case, diacritics and character width ignored
    /// ("reproduccion" finds "Reproducción", "воспр" finds "Воспроизведение", half-width kana finds full-width).
    public static func searchKey(_ text: String) -> String {
        text.folding(options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive], locale: nil)
    }

    // MARK: Tables

    /// One section of a table file as a text-to-text map; empty when the file or the section is missing.
    static func loadSection(_ section: String, named name: String) -> [String: String] {
        guard let url = FlayerResources.bundle.url(forResource: name, withExtension: "json", subdirectory: "Resources/Localization")
                ?? FlayerResources.bundle.url(forResource: name, withExtension: "json"),
              let data = try? Data(contentsOf: url),
              let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let strings = root[section] as? [String: String] else { return [:] }
        return strings
    }

    static func loadTable(named name: String) -> [String: String] { loadSection("strings", named: name) }

    private static let loadedTables = OSAllocatedUnfairLock(initialState: [Language: [String: String]]())

    /// Each language's table is read once, the first time it is needed.
    private static func loadedTable(_ language: Language) -> [String: String] {
        loadedTables.withLock { tables in
            if let table = tables[language] { return table }
            let table = loadTable(named: language.rawValue)
            tables[language] = table
            return table
        }
    }

    private static let loadedCatalogTables = OSAllocatedUnfairLock(initialState: [Language: [String: String]]())

    /// The optional "catalog" section of a language's table, read once on first use: the command names of the catalog
    /// (cleaned Chinese title or crumb -> text). English has none (it uses the catalog's own English names).
    private static func loadedCatalogTable(_ language: Language) -> [String: String] {
        loadedCatalogTables.withLock { tables in
            if let table = tables[language] { return table }
            let table = loadSection("catalog", named: language.rawValue)
            tables[language] = table
            return table
        }
    }

    /// Tests substitute the catalog section of any language.
    @TaskLocal static var catalogOverrides: [Language: [String: String]]?

    static func catalogTable(for language: Language) -> [String: String] {
        if language == .zhHans || language == .en { return [:] }
        if let substitute = catalogOverrides?[language] { return substitute }
        return loadedCatalogTable(language)
    }

    /// The language's name for a catalog command title or crumb (the cleaned Chinese text), nil when its "catalog" section has
    /// none. Never consulted for Chinese or English, and by nothing but `commandName`.
    public static func catalogTranslation(of text: String, in language: Language? = nil) -> String? {
        let language = language ?? current
        return catalogTable(for: language)[text]
    }

    /// Contexts for bare catalog command titles whose plain strings-table entry is a state ("关闭" is Off in controls, Close as
    /// a command).
    private static let commandTitleContexts: [String: String] = ["关闭": "close"]  // l10n-ignore

    /// A catalog command title or crumb in a language other than Chinese and English: the language's strings table (with the
    /// command context where the bare word is ambiguous), then its catalog section; nil when neither has it (the caller falls back
    /// to the catalog's English).
    public static func commandName(of cleanedChinese: String, in language: Language? = nil) -> String? {
        if let context = commandTitleContexts[cleanedChinese],
           let contextual = translation(of: cleanedChinese + "|" + context, in: language) {
            return contextual
        }
        return translation(of: cleanedChinese, in: language) ?? catalogTranslation(of: cleanedChinese, in: language)
    }

    /// Tests substitute the English table without loading resources.
    @TaskLocal static var tableOverride: [String: String]?
    /// Tests substitute the table of any language (a substitute for English wins over `tableOverride`).
    @TaskLocal static var tableOverrides: [Language: [String: String]]?

    static func table(for language: Language) -> [String: String] {
        if language == .zhHans { return [:] }
        if let substitute = tableOverrides?[language] { return substitute }
        if language == .en, let substitute = tableOverride { return substitute }
        return loadedTable(language)
    }

    /// The tables that serve `language`, best first.
    static func chain(_ language: Language) -> [Language] {
        switch language {
        case .zhHans: return []
        case .en: return [.en]
        default: return [language, .en]
        }
    }

    private static func lookup(_ key: String, language: Language) -> String? {
        for candidate in chain(language) { if let value = table(for: candidate)[key] { return value } }
        return nil
    }

    /// The text of the language's own table for a source string, nil when it has none (no fallback to English).
    /// For the source language, and for English where the table is the only English there is, use `display`.
    public static func translation(of text: String, in language: Language? = nil) -> String? {
        let language = language ?? current
        guard language != .zhHans else { return nil }
        return table(for: language)[text]
    }

    /// Translates a finished string at a display sink. Strings without Chinese
    /// (media titles, numbers, already translated text) pass through unchanged,
    /// so applying it twice is harmless.
    public static func display(_ text: String) -> String {
        let language = current
        guard language != .zhHans, containsChinese(text) else { return text }
        return lookup(text, language: language) ?? text
    }

    /// For labels assembled from known words and server data ("蓝光 1080p60",
    /// "线路 2 · 主线"): the whole label when a table has it, otherwise each
    /// space-separated word that it has.
    public static func displayWords(_ text: String) -> String {
        let language = current
        guard language != .zhHans, containsChinese(text) else { return text }
        if let whole = lookup(text, language: language) { return whole }
        return text.split(separator: " ", omittingEmptySubsequences: false).map { lookup(String($0), language: language) ?? String($0) }.joined(separator: " ")
    }

    public static func containsChinese(_ text: String) -> Bool {
        text.unicodeScalars.contains { (0x3400...0x9FFF).contains($0.value) || (0xF900...0xFAFF).contains($0.value) }
    }

    /// Renders a key with its arguments. A translation whose placeholders do not
    /// match the arguments is skipped: the next table in the chain is tried, and
    /// the source text is the last resort, instead of crashing.
    static func render(_ text: FlayerText, language: Language, context: String? = nil) -> String {
        for candidate in chain(language) {
            let table = table(for: candidate)
            for key in (context.map { [text.key + "|" + $0, text.key] } ?? [text.key]) {
                guard let value = table[key] else { continue }
                if text.arguments.isEmpty { return value }
                if placeholderCount(value) == text.arguments.count {
                    return String(format: value, arguments: text.arguments.map { $0 as NSString })
                }
            }
        }
        return text.sourceText
    }

    /// Counts object placeholders (%@ and positional %n$@), ignoring %%.
    static func placeholderCount(_ format: String) -> Int {
        var count = 0, index = format.startIndex
        while index < format.endIndex {
            guard format[index] == "%" else { index = format.index(after: index); continue }
            var next = format.index(after: index)
            guard next < format.endIndex else { break }
            if format[next] == "%" { index = format.index(after: next); continue }
            while next < format.endIndex, format[next].isNumber || format[next] == "$" { next = format.index(after: next) }
            if next < format.endIndex, format[next] == "@" { count += 1 }
            index = next < format.endIndex ? format.index(after: next) : next
        }
        return count
    }
}

/// A source string with its interpolated values, keyed the way the
/// localization table and its completeness test expect: verbatim without
/// interpolation; otherwise '%' doubled in the literal parts and each value as %@.
public struct FlayerText: ExpressibleByStringInterpolation, Sendable {
    public let key: String
    public let arguments: [String]
    let sourceText: String

    public init(stringLiteral value: String) {
        key = value; arguments = []; sourceText = value
    }

    public init(stringInterpolation: Interpolation) {
        let parts = stringInterpolation.parts
        arguments = stringInterpolation.values
        if arguments.isEmpty {
            key = parts.joined(); sourceText = key
        } else {
            key = parts.map { $0.replacingOccurrences(of: "%", with: "%%") }.joined(separator: "%@")
            var text = ""
            for (index, part) in parts.enumerated() {
                text += part
                if index < arguments.count { text += arguments[index] }
            }
            sourceText = text
        }
    }

    public struct Interpolation: StringInterpolationProtocol, Sendable {
        var parts: [String] = [""]
        var values: [String] = []
        public init(literalCapacity: Int, interpolationCount: Int) {}
        public mutating func appendLiteral(_ literal: String) { parts[parts.count - 1] += literal }
        private mutating func append(_ value: String) { values.append(FlayerL10n.display(value)); parts.append("") }
        public mutating func appendInterpolation<T>(_ value: T) { append(String(describing: value)) }
        public mutating func appendInterpolation(_ value: String) { append(value) }
        /// User text (a device name, a file name) that must reach the sentence exactly as it is: it is never looked up in a table, so a
        /// name that happens to equal a key is not translated.
        public mutating func appendInterpolation(verbatim value: String) { values.append(value); parts.append("") }
        /// Mirrors SwiftUI's `\(value, specifier: "%.1f")`.
        public mutating func appendInterpolation<T: CVarArg>(_ value: T, specifier: String) { append(String(format: specifier, value)) }
        public mutating func appendInterpolation(_ value: Double, format: String) { append(String(format: format, value)) }
        public mutating func appendInterpolation<F: FormatStyle>(_ value: F.FormatInput, format: F) where F.FormatOutput == String {
            append(format.format(value))
        }
    }
}

/// Localized form of a source string, e.g. `FL("已复制 \(count) 项")`.
public func FL(_ text: FlayerText) -> String { FlayerL10n.render(text, language: FlayerL10n.current) }

/// For a source string whose meaning depends on where it appears ("关闭" as
/// Off or Close): the table key is "<key>|<context>", falling back to the plain key.
public func FL(_ text: FlayerText, context: String) -> String {
    FlayerL10n.render(text, language: FlayerL10n.current, context: context)
}
