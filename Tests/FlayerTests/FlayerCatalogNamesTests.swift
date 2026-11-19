import Foundation
import Testing
@testable import Flayer

/// The command names of the catalog in the eight languages that have a "catalog" section in their table: the order of the
/// lookup (strings, then catalog section, then the catalog's English), who consults the section, and that the real tables
/// name every command title and crumb.
@Suite("Catalog command names")
struct FlayerCatalogNamesTests {
    typealias Language = FlayerL10n.Language

    private static let entry = FlayerCommandEntry(id: .init(rawValue: "test.command"), titleZH: "播放 %s", titleEN: "Play %s",
                                                  path: ["Popup Menu", "播放", "速度"], availability: .implemented)
    private static let englishPath = ["Popup Menu", "Play", "Speed"]

    @Test func stringsBeatTheCatalogSectionWhichBeatsEnglish() {
        FlayerL10n.$tableOverrides.withValue([.de: ["播放": "Abspielen"]]) {
            FlayerL10n.$catalogOverrides.withValue([.de: ["播放": "Wiedergabe", "速度": "Tempo"]]) {
                FlayerL10n.$override.withValue(.de) {
                    #expect(FlayerCommandText.title(Self.entry) == "Abspielen", "the strings section first")
                    #expect(FlayerCommandText.crumb("速度", english: "Speed") == "Tempo", "the catalog section when the strings have nothing")
                    #expect(FlayerCommandText.crumb("字幕", english: "Subtitle") == "Subtitle", "the catalog's English last")
                    #expect(FlayerL10n.commandName(of: "播放") == "Abspielen")
                    #expect(FlayerL10n.catalogTranslation(of: "播放") == "Wiedergabe")
                }
            }
            FlayerL10n.$catalogOverrides.withValue([.de: ["播放": "Wiedergabe"]]) {
                FlayerL10n.$tableOverrides.withValue([.de: [:]]) {
                    FlayerL10n.$override.withValue(.de) {
                        #expect(FlayerCommandText.title(Self.entry) == "Wiedergabe")
                    }
                }
            }
        }
        FlayerL10n.$tableOverrides.withValue([.de: [:]]) {
            FlayerL10n.$catalogOverrides.withValue([.de: [:]]) {
                FlayerL10n.$override.withValue(.de) { #expect(FlayerCommandText.title(Self.entry) == "Play", "English from the catalog") }
            }
        }
    }

    @Test func chineseAndEnglishNeverConsultTheCatalogSection() {
        let section: [Language: [String: String]] = [.zhHans: ["播放": "X"], .en: ["播放": "X"]]
        FlayerL10n.$catalogOverrides.withValue(section) {
            FlayerL10n.$override.withValue(.zhHans) {
                #expect(FlayerCommandText.title(Self.entry) == "播放")
                #expect(FlayerL10n.catalogTranslation(of: "播放") == nil)
            }
            FlayerL10n.$override.withValue(.en) {
                #expect(FlayerCommandText.title(Self.entry) == "Play")
                #expect(FlayerL10n.catalogTranslation(of: "播放") == nil)
            }
        }
    }

    @Test func ordinaryTextDoesNotUseTheCatalogSection() {
        FlayerL10n.$tableOverrides.withValue([.de: [:], .en: [:]]) {
            FlayerL10n.$catalogOverrides.withValue([.de: ["仅目录": "nur Katalog"]]) {
                FlayerL10n.$override.withValue(.de) {
                    #expect(FL("仅目录") == "仅目录")
                    #expect(FlayerL10n.display("仅目录") == "仅目录")
                    #expect(FlayerL10n.translation(of: "仅目录") == nil)
                    #expect(FlayerCommandText.stateTitle("仅目录") == "仅目录")
                }
            }
        }
    }

    @Test func theCatalogMenuTreeUsesTheSameFunction() throws {
        let catalog = try CommandCatalog()
        let record = try #require(catalog.records.first { $0.resource != nil && !FlayerCommandText.title($0.titleZH).isEmpty })
        let title = FlayerCommandText.title(record.titleZH)
        FlayerL10n.$tableOverrides.withValue([.fr: [:]]) {
            FlayerL10n.$catalogOverrides.withValue([.fr: [title: "Nom français"]]) {
                let tree = catalog.menuTree(resource: record.resource ?? 0, interface: .fr)
                func titles(_ nodes: [CommandMenuNode]) -> [String] { nodes.flatMap { [$0.title] + titles($0.children) } }
                #expect(titles(tree).contains("Nom français"))
            }
        }
    }

    // MARK: The real tables

    private static func catalogRoots() -> Set<String> { ["Popup Menu", "弹出菜单", "右键菜单"] }  // l10n-ignore

    private static func section(_ name: String, of code: String) throws -> [String: String] {
        let url = FlayerLocalizationTests.root.appendingPathComponent("Sources/Flayer/Resources/Localization/\(code).json")
        let root = try #require(try JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
        return (root[name] as? [String: String]) ?? [:]
    }

    /// Every cleaned Chinese title and crumb of the catalog (the texts the menus and the palette show).
    private static func namedTexts() throws -> Set<String> {
        var texts = Set<String>()
        for record in try CommandCatalog().records {
            texts.insert(FlayerCommandText.title(record.titleZH))
            for crumb in record.path where !catalogRoots().contains(crumb) { texts.insert(FlayerCommandText.title(crumb)) }
        }
        return texts.filter { FlayerL10n.containsChinese($0) }
    }

    @Test(arguments: Language.allCases.filter { ![.zhHans, .en].contains($0) })
    func everyCatalogTitleAndCrumbHasATextInEveryNewLanguage(language: Language) throws {
        let strings = try Self.section("strings", of: language.rawValue)
        let catalog = try Self.section("catalog", of: language.rawValue)
        let missing = try Self.namedTexts().filter { strings[$0] == nil && catalog[$0] == nil }.sorted()
        #expect(missing.isEmpty, "\(language.rawValue): \(missing.count) catalog titles or crumbs have no text, e.g. \(missing.prefix(5))")
        #expect(catalog.filter { $0.value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }.isEmpty, "\(language.rawValue): empty catalog values")
        let both = Set(catalog.keys).intersection(strings.keys)
        #expect(both.isEmpty, "\(language.rawValue): catalog keys the strings section also has: \(both.sorted().prefix(5))")
    }

    @Test func englishHasNoCatalogSection() throws {
        #expect(try Self.section("catalog", of: "en").isEmpty)
    }

    @Test func noCloseCommandRendersAsTheLanguagesOffWord() throws {
        let catalog = try CommandCatalog()
        let closeCommands = catalog.records.filter {
            FlayerCommandListing.isListed($0.entry.availability)
                && FlayerCommandText.title($0.titleEN).hasPrefix("Close")
        }
        let ids = Set(closeCommands.map(\.id))
        #expect(ids.contains("flayer.menu.101_0_4") && ids.contains("flayer.menu.111_0_17"))

        for language in Language.allCases {
            FlayerL10n.$override.withValue(language) {
                let closeWord = FL("关闭", context: "close")
                let offWords = Set([FL("关闭"), FL("关", context: "off, short"), FL("不使用")]).subtracting([closeWord])
                for record in closeCommands {
                    let rendered = FlayerCommandText.title(record.entry)
                    #expect(!offWords.contains(rendered), "\(language.rawValue) \(record.id) (\(record.titleEN)) rendered as Off: \(rendered)")
                }
                for id in ["flayer.menu.101_0_4", "flayer.menu.111_0_17"] {
                    guard let record = catalog.record(for: .init(rawValue: id)) else { continue }
                    let rendered = FlayerCommandText.title(record.entry)
                    switch language {
                    case .zhHans: #expect(rendered == "关闭")  // l10n-ignore
                    case .en: #expect(rendered == FlayerCommandText.title(record.titleEN))
                    default: #expect(rendered == closeWord, "\(language.rawValue) \(id): \(rendered) != \(closeWord)")
                    }
                }
            }
        }

        // The All Features menu tree and Playback breadcrumbs follow the same context rules.
        for language in [Language.fr, .de, .ja, .ru, .es, .ptBR, .ko] {
            let tree = catalog.menuTree(resource: 101, interface: language, listedOnly: true)
            func find(_ id: String, in nodes: [CommandMenuNode]) -> String? {
                for node in nodes {
                    if node.id == id { return node.title }
                    if let hit = find(id, in: node.children) { return hit }
                }
                return nil
            }
            let expectedClose = FlayerL10n.$override.withValue(language) { FL("关闭", context: "close") }
            #expect(find("flayer.menu.101_0_4", in: tree) == expectedClose, "\(language.rawValue) menu tree Close Playback")
        }
        for language in [Language.fr, .es, .ptBR, .ru] {
            FlayerL10n.$override.withValue(language) {
                #expect(FlayerCommandText.crumb("播放", english: "Playback") == FL("播放", context: "playback"))  // l10n-ignore
                if let play = catalog.record(for: .init(rawValue: "flayer.play.start")) {
                    #expect(FlayerCommandText.title(play.entry) == FL("播放"))
                }
            }
        }
    }
}
