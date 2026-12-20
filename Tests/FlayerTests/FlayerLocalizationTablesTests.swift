import Foundation
import Testing
@testable import Flayer

/// The shape of the nine tables. `FL(...)` reads only the "strings" section; the "catalog" section is read for command names only.
/// A text appended to the wrong section shows the Chinese source in that language and nothing else notices.
@Suite("Localization tables")
struct FlayerLocalizationTablesTests {
    typealias Language = FlayerL10n.Language

    private static func section(_ name: String, of code: String) throws -> [String: String] {
        let url = FlayerLocalizationTests.root.appendingPathComponent("Sources/Flayer/Resources/Localization/\(code).json")
        let root = try #require(try JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
        return (root[name] as? [String: String]) ?? [:]
    }

    /// The texts of the menu-bar item.
    static let menuBarKeys = [
        "没有正在播放的内容", "显示 Flayer 窗口", "已暂停", "直播 · %@", "已播放 %@", "正在播放（标题已隐藏）",
        "在菜单栏中显示 Flayer", "菜单栏", "菜单栏 状态栏 menu bar",
    ]

    /// The texts the 0.7.0 shell added to the menu bar (T0).
    static let shellMenuKeys = [
        "返回影院", "智能列表…", "跳过", "片头到这里", "片尾从这里", "片中段从这里开始", "片中段到这里结束", "清除本剧跳过点", "语音对齐字幕…",
        "隐藏侧栏", "显示侧栏", "以货架显示", "以海报墙显示", "全屏浏览影院", "撤销跳过片头", "撤销跳过片尾", "撤销跳过片中段",
    ]

    @Test(arguments: Language.allCases.filter { $0 != .zhHans })
    func theShellMenuTextsAreTranslatedAndKeepTheirPlaceholders(language: Language) throws {
        let strings = try Self.section("strings", of: language.rawValue)
        for key in Self.shellMenuKeys {
            let value = try #require(strings[key], "\(language.rawValue): \(key) is not under \"strings\"")
            #expect(!value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, "\(language.rawValue): empty text for \(key)")
            #expect(FlayerLocalizationTests.specifiers(key) == FlayerLocalizationTests.specifiers(value), "\(language.rawValue): placeholders of \(key) -> \(value)")
            if ![.en, .zhHant].contains(language) { #expect(value != key, "\(language.rawValue): \(key) is not translated") }
        }
    }

    @Test(arguments: Language.allCases.filter { ![.zhHans, .en].contains($0) })
    func everyEnglishKeyIsInTheStringsSectionAndNoSuchKeyIsOnlyInTheCatalogSection(language: Language) throws {
        let english = try Self.section("strings", of: "en")
        let strings = try Self.section("strings", of: language.rawValue)
        let catalog = try Self.section("catalog", of: language.rawValue)
        let missing = english.keys.filter { strings[$0] == nil }.sorted()
        #expect(missing.isEmpty, "\(language.rawValue): \(missing.count) keys of en are not under \"strings\", e.g. \(missing.prefix(5))")
        let misplaced = english.keys.filter { catalog[$0] != nil }.sorted()
        #expect(misplaced.isEmpty, "\(language.rawValue): keys of en that are under \"catalog\": \(misplaced.prefix(5))")
        let orphans = strings.keys.filter { english[$0] == nil }.sorted()
        #expect(orphans.isEmpty, "\(language.rawValue): keys under \"strings\" that en does not have: \(orphans.prefix(5))")
    }

    @Test(arguments: Language.allCases.filter { $0 != .zhHans })
    func theMenuBarTextsAreTranslatedAndKeepTheirPlaceholders(language: Language) throws {
        let strings = try Self.section("strings", of: language.rawValue)
        for key in Self.menuBarKeys {
            let value = try #require(strings[key], "\(language.rawValue): \(key) is not under \"strings\"")
            #expect(!value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, "\(language.rawValue): empty text for \(key)")
            #expect(FlayerLocalizationTests.specifiers(key) == FlayerLocalizationTests.specifiers(value), "\(language.rawValue): placeholders of \(key) -> \(value)")
        }
        for key in ["直播 · %@", "已播放 %@"] {
            #expect(FlayerL10n.placeholderCount(strings[key] ?? "") == 1, "\(language.rawValue): \(key) keeps exactly one %@")
        }
        // The lookup itself, not only the file: FL(...) must not fall back to the Chinese source.
        FlayerL10n.$override.withValue(language) {
            #expect(FL("没有正在播放的内容") != "没有正在播放的内容", "\(language.rawValue)")
            #expect(FL("已暂停") != "已暂停", "\(language.rawValue)")
            #expect(FL("在菜单栏中显示 Flayer") != "在菜单栏中显示 Flayer", "\(language.rawValue)")
            #expect(FL("直播 · \("X")").contains("X") && FL("已播放 \("0:01:02")").contains("0:01:02"), "\(language.rawValue)")
        }
    }

    /// Scans raw JSON text (pair-preserving, unlike `JSONSerialization` which silently keeps only one value per key)
    /// and returns every duplicate object key as `"path -> key"`.
    private static func duplicateKeys(in jsonText: String) throws -> [String] {
        enum Container {
            case object(path: String, seen: Set<String>, expectingKey: Bool, pendingKey: String?)
            case array(path: String)
        }
        let bytes = Array(jsonText.utf8)
        var i = 0
        var stack: [Container] = []
        var duplicates: [String] = []

        func skipWhitespace() {
            while i < bytes.count {
                switch bytes[i] {
                case 0x20, 0x09, 0x0A, 0x0D: i += 1
                default: return
                }
            }
        }

        func readString() throws -> String {
            let start = i
            guard i < bytes.count, bytes[i] == 0x22 else { throw CocoaError(.propertyListReadCorrupt) }
            i += 1
            while i < bytes.count {
                let b = bytes[i]
                if b == 0x5C { // backslash
                    i += 2
                    continue
                }
                if b == 0x22 {
                    i += 1
                    let slice = Data(bytes[start..<i])
                    if let decoded = try JSONSerialization.jsonObject(with: slice, options: .fragmentsAllowed) as? String {
                        return decoded
                    }
                    throw CocoaError(.propertyListReadCorrupt)
                }
                i += 1
            }
            throw CocoaError(.propertyListReadCorrupt)
        }

        func currentChildPath() -> String {
            guard let top = stack.last else { return "$" }
            switch top {
            case .object(let path, _, _, let pendingKey):
                return pendingKey.map { "\(path).\($0)" } ?? path
            case .array(let path):
                return "\(path)[]"
            }
        }

        while true {
            skipWhitespace()
            guard i < bytes.count else { break }
            let b = bytes[i]
            switch b {
            case 0x7B: // {
                let path = currentChildPath()
                stack.append(.object(path: path, seen: [], expectingKey: true, pendingKey: nil))
                i += 1
            case 0x7D: // }
                guard !stack.isEmpty else { throw CocoaError(.propertyListReadCorrupt) }
                stack.removeLast()
                i += 1
            case 0x5B: // [
                let path = currentChildPath()
                stack.append(.array(path: path))
                i += 1
            case 0x5D: // ]
                guard !stack.isEmpty else { throw CocoaError(.propertyListReadCorrupt) }
                stack.removeLast()
                i += 1
            case 0x2C: // ,
                if case .object(let path, let seen, _, _) = stack.last {
                    stack[stack.count - 1] = .object(path: path, seen: seen, expectingKey: true, pendingKey: nil)
                }
                i += 1
            case 0x3A: // :
                if case .object(let path, let seen, _, let pending) = stack.last {
                    stack[stack.count - 1] = .object(path: path, seen: seen, expectingKey: false, pendingKey: pending)
                }
                i += 1
            case 0x22: // "
                let str = try readString()
                if case .object(let path, var seen, true, _) = stack.last {
                    if !seen.insert(str).inserted {
                        duplicates.append("\(path): \(str)")
                    }
                    stack[stack.count - 1] = .object(path: path, seen: seen, expectingKey: false, pendingKey: str)
                }
            default:
                // number, true, false, null
                while i < bytes.count {
                    let c = bytes[i]
                    if c == 0x2C || c == 0x7D || c == 0x5D || c == 0x20 || c == 0x09 || c == 0x0A || c == 0x0D { break }
                    i += 1
                }
            }
        }
        return duplicates
    }

    @Test(arguments: Language.allCases.filter { $0 != .zhHans })
    func localizationTableHasNoDuplicateKeysInAnySection(language: Language) throws {
        // tog:N1: raw pair-preserving JSON scan catches duplicate keys that JSONSerialization silently drops.
        let url = FlayerLocalizationTests.root.appendingPathComponent("Sources/Flayer/Resources/Localization/\(language.rawValue).json")
        let text = try String(contentsOf: url, encoding: .utf8)
        let duplicates = try Self.duplicateKeys(in: text)
        #expect(duplicates.isEmpty, "\(language.rawValue).json has duplicate keys: \(duplicates)")
    }

    @Test func duplicateKeyScannerDetectsDuplicatesThatJSONSerializationHides() throws {
        let sample = """
        {
          "strings": {
            "、": ", ",
            "a": "1",
            "\\u3001": ", "
          },
          "catalog": {
            "a": "ok"
          }
        }
        """
        #expect(try Self.duplicateKeys(in: sample) == ["$.strings: 、"])
    }
}
