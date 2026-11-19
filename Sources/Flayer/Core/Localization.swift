import Foundation
import Combine

/// Localization engine.
///
/// The macOS port uses its own semantic keys (stable across versions) in
/// `Resources/Language/<locale>.json`. As a compatibility bridge we also parse
/// classic `.ini` tables (numeric dialog IDs) when they are present, so their
/// labels can be re-used verbatim.
@MainActor
public final class Localization: ObservableObject {
    public static let shared = Localization()

    @Published public private(set) var locale: String
    private var tables: [String: [String: String]] = [:]
    private var legacyTables: [String: [String: String]] = [:]

    public init(locale: String? = nil) {
        let resolved = locale ?? Self.systemDefaultLocale()
        self.locale = resolved
        load(locale: resolved)
    }

    /// Recovered "Auto select (recommended)" language setting: follows the system
    /// preferred language when a matching table is available.
    public static func systemDefaultLocale() -> String {
        for tag in Locale.preferredLanguages {
            let lower = tag.lowercased()
            if lower.hasPrefix("zh") { return "zh-Hans" }
            if lower.hasPrefix("en") { return "en" }
        }
        return "en"
    }

    public func setLocale(_ code: String) {
        guard code != locale else { return }
        locale = code
        load(locale: code)
    }

    public func tr(_ key: String, _ args: CVarArg...) -> String {
        let format = t(key)
        return args.isEmpty ? format : String(format: format, arguments: args)
    }

    public func t(_ key: String) -> String {
        if let value = tables[locale]?[key] { return value }
        if let value = tables["en"]?[key] { return value }
        // Legacy numeric lookup: tr("312:1")
        let parts = key.split(separator: ":", maxSplits: 1).map(String.init)
        if parts.count == 2, let value = legacyTables[locale]?[parts[0] + ":" + parts[1]] {
            return value
        }
        return key
    }

    public func availableLocales() -> [String] {
        Array(tables.keys).sorted()
    }

    private func load(locale: String) {
        if tables[locale] == nil, let url = Self.resourceURL(locale: locale) {
            tables[locale] = Self.parseJSONTable(url)
        }
        if locale != "en" && tables["en"] == nil, let url = Self.resourceURL(locale: "en") {
            tables["en"] = Self.parseJSONTable(url)
        }
        if legacyTables[locale] == nil {
            legacyTables[locale] = Self.parseLegacyINI(locale: locale)
        }
    }

    private static func resourceURL(locale: String) -> URL? {
        FlayerResources.bundle.url(forResource: locale, withExtension: "json", subdirectory: "Resources/Language")
            ?? FlayerResources.bundle.url(forResource: locale, withExtension: "json")
    }

    private static func parseJSONTable(_ url: URL) -> [String: String] {
        guard let data = try? Data(contentsOf: url),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: String] else {
            return [:]
        }
        return object
    }

    /// Parses a classic `Language/<Locale>.ini`: `[Dialog(N)]` sections with `id=text` pairs.
    private static func parseLegacyINI(locale: String) -> [String: String] {
        let candidates = [
            FlayerResources.bundle.url(forResource: locale, withExtension: "ini", subdirectory: "Resources/Language"),
            FlayerResources.bundle.url(forResource: locale, withExtension: "ini")
        ].compactMap { $0 }
        guard let url = candidates.first,
              let raw = try? Data(contentsOf: url) else { return [:] }
        let text = String(decoding: raw, as: UTF8.self)
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
        var table: [String: String] = [:]
        var section = ""
        for line in text.components(separatedBy: "\n") {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.isEmpty || trimmed.hasPrefix(";") { continue }
            if trimmed.hasPrefix("[") && trimmed.hasSuffix("]") {
                section = String(trimmed.dropFirst().dropLast())
                continue
            }
            guard let eq = trimmed.firstIndex(of: "=") else { continue }
            let key = String(trimmed[trimmed.startIndex..<eq]).trimmingCharacters(in: .whitespaces)
            let value = String(trimmed[trimmed.index(after: eq)...])
            table["\(section):\(key)"] = value
        }
        return table
    }
}