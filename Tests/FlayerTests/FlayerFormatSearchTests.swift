import Foundation
import Testing
@testable import Flayer

/// Rules L5 and L6 of the interface-language work: display formatting follows the language in use, and search matches the
/// text of the language in use while the Chinese source, pinyin initials and English keep working.
@Suite("Formatting and search follow the interface language")
struct FlayerFormatSearchTests {
    typealias Language = FlayerL10n.Language

    // MARK: L5 formatting

    @Test func theFormattingLocaleIsFixedForChineseAndEnglishAndFollowsTheOtherLanguages() {
        func identifier(_ language: Language) -> String { FlayerL10n.$override.withValue(language) { FlayerL10n.locale.language.languageCode?.identifier ?? "" } }
        for language in Language.allCases {
            #expect(identifier(language) == Locale(identifier: language.rawValue).language.languageCode?.identifier, "\(language)")
        }
        FlayerL10n.$override.withValue(.zhHant) { #expect(FlayerL10n.locale.language.script?.identifier == "Hant" || FlayerL10n.locale.identifier.contains("Hant")) }
        FlayerL10n.$override.withValue(.en) { #expect(FlayerL10n.locale.identifier == "en") }
        FlayerL10n.$override.withValue(.zhHans) { #expect(FlayerL10n.locale.identifier == Locale(identifier: "zh-Hans").identifier) }
    }

    @Test func numbersUseTheDecimalSeparatorOfTheLanguageInUse() {
        func value(_ language: Language) -> String { FlayerL10n.$override.withValue(language) { FlayerL10n.decimal("%.1f×", 1.5) } }
        #expect(value(.en) == "1.5×" && value(.zhHans) == "1.5×" && value(.ja) == "1.5×" && value(.ko) == "1.5×")
        for language in [Language.de, .fr, .es, .ptBR, .ru] { #expect(value(language) == "1,5×", "\(language)") }
        // A table text carries the format: the separator still follows the language.
        FlayerL10n.$override.withValue(.de) { #expect(FlayerL10n.decimal("%+.1f dB", 2.5) == "+2,5 dB") }
        FlayerL10n.$override.withValue(.de) { #expect(FlayerFormat.rate(1.25) == "1,25×" && FlayerFormat.rate(2) == "2×" && FlayerFormat.rate(1.5) == "1,5×") }
        FlayerL10n.$override.withValue(.en) { #expect(FlayerFormat.rate(1.25) == "1.25×") }
    }

    @Test func percentagesAndListsFollowTheLanguageInUse() {
        func percent(_ language: Language) -> String { FlayerL10n.$override.withValue(language) { FlayerL10n.percent(0.5) } }
        #expect(percent(.en) == "50%" && percent(.zhHans) == "50%" && percent(.ja) == "50%")
        #expect(percent(.de).contains("50") && percent(.de).contains("%") && percent(.de) != "50%", "German writes a space before the sign")
        let items = ["A", "B", "C"]
        FlayerL10n.$override.withValue(.en) { #expect(FlayerL10n.list(items) == "A, B, and C") }
        FlayerL10n.$override.withValue(.de) { #expect(FlayerL10n.list(items) == "A, B und C") }
        FlayerL10n.$override.withValue(.fr) { #expect(FlayerL10n.list(items) == "A, B et C") }
        FlayerL10n.$override.withValue(.zhHans) { #expect(FlayerL10n.list(items) == "A、B和C") }
    }

    @Test func sizesDatesAndClocksFollowTheLanguageInUse() {
        let date = Date(timeIntervalSince1970: 1_700_000_000)
        func size(_ language: Language) -> String { FlayerL10n.$override.withValue(language) { FlayerFileFacts.size(1_500_000) } }
        #expect(size(.en) == "1.5 MB")
        #expect(size(.de).contains("1,5"), "German: \(size(.de))")
        #expect(size(.fr).contains("1,5") && size(.ru).contains("1,5"))
        func day(_ language: Language) -> String { FlayerL10n.$override.withValue(language) { FlayerFileFacts.date(date) } }
        #expect(day(.zhHans).contains("年") && day(.ja).contains("年") && day(.zhHant).contains("年"))
        #expect(!day(.de).contains("年") && day(.de).contains("2023"))
        #expect(day(.ru).contains("2023") && !day(.ru).contains("Nov"), "Russian month names: \(day(.ru))")
        func clock(_ language: Language) -> String { FlayerL10n.$override.withValue(language) { FlayerFileFacts.clock(date) } }
        #expect(clock(.en).contains("M"), "English 12-hour clock: \(clock(.en))")
        #expect(!clock(.de).contains("M"), "German 24-hour clock: \(clock(.de))")
        FlayerL10n.$override.withValue(.de) { #expect(FlayerFileFacts.speed(2_500_000) == FlayerFileFacts.size(2_500_000) + "/s") }
    }

    // MARK: L6 search

    @Test func foldingIgnoresCaseDiacriticsAndWidth() {
        let key = FlayerL10n.searchKey
        #expect(key("Reproducción") == key("reproduccion") && key("Reproducción").contains("reproduccion"))
        #expect(key("Воспроизведение").hasPrefix(key("воспр")))
        #expect(key("Ёлка") == key("елка"))
        #expect(key("Straße").contains("strasse") || key("Straße").contains("straße"))
        #expect(key("ｶﾀｶﾅ") == key("ｶﾀｶﾅ") && key("ＡＢＣ") == key("abc"), "full-width Latin folds to half-width")
        #expect(key("播放信息") == "播放信息")
    }

    /// For each language: a query written in that language finds the command and the settings pane, and the Chinese title, its
    /// pinyin initials and the English title keep finding them. The palette index is main-actor state, so the work stays on the
    /// main actor; it is cut into pieces of at most one index build, with a turn for other main-actor work between them (the
    /// whole loop is more than a second in a debug build, several seconds in a loaded run).
    @MainActor @Test func aQueryInTheLanguageInUseFindsTheCommandAndThePane() async throws {
        let catalog = try CommandCatalog()
        let entry = try #require(catalog.entries.first { $0.titleZH == "播放信息" && FlayerCommandListing.isListed($0.availability) })
        let cases: [(Language, String, String)] = [
            (.de, "wiedergabeinfo", "allgemein"), (.ru, "воспр информ", "основные"), (.ja, "再生情報", "一般"), (.zhHant, "播放資訊", "一般"),
            (.es, "informacion de reproduccion", "general"), (.fr, "", "général"), (.ko, "재생", "일반"), (.ptBR, "", "geral"),
        ]
        for (language, commandQuery, paneQuery) in cases {
            await FlayerL10n.$override.withValue(language) {
                CommandPaletteIndex.cache = nil
                let items = CommandPaletteIndex.items(for: catalog.entries)
                await Task.yield()
                let shown = FlayerCommandText.title(entry)
                #expect(shown != entry.titleZH || language == .zhHant, "\(language) shows a translated title: \(shown)")
                // An empty command query stands for the title without its accents, typed on a keyboard that has none.
                let query0 = commandQuery.isEmpty ? shown.folding(options: .diacriticInsensitive, locale: nil) : commandQuery
                for query in [query0, shown, shown.uppercased(), entry.titleZH, "bfxx", entry.titleEN, entry.titleEN.uppercased()] {
                    let hits = CommandPaletteIndex.search(query, in: items, recent: []).map(\.id)
                    #expect(hits.contains(entry.id), "\(language): \"\(query)\" finds \(entry.titleZH)")
                    await Task.yield()
                }
                #expect(FlayerSettingsPane.matching(paneQuery).contains(.general), "\(language): \"\(paneQuery)\" finds the General pane")
                for query in ["通用", "界面语言", "language", "General"] {
                    #expect(FlayerSettingsPane.matching(query).contains(.general), "\(language): \"\(query)\" finds the General pane")
                    #expect(FlayerSettingsPage.matching(query).contains(.pane(.general)), "\(language): \"\(query)\" finds the General page")
                }
                #expect(!FlayerSettingsPane.matching("zzzqqq").contains(.general))
            }
        }
        CommandPaletteIndex.cache = nil
    }

    @MainActor @Test func aLocalisedQueryRanksTheCommandWhoseTitleStartsWithIt() throws {
        let catalog = try CommandCatalog()
        FlayerL10n.$override.withValue(.de) {
            CommandPaletteIndex.cache = nil
            let items = CommandPaletteIndex.items(for: catalog.entries)
            let hits = CommandPaletteIndex.search("wiedergabeinfo", in: items, recent: [])
            #expect(hits.first?.entry.titleZH == "播放信息")
            let accented = CommandPaletteIndex.search("WIEDERGABEINFO", in: items, recent: [])
            #expect(accented.first?.entry.titleZH == "播放信息")
        }
        CommandPaletteIndex.cache = nil
    }

    @MainActor @Test func theIndexIsRebuiltForAnotherLanguageAndChineseAndEnglishKeepTheirHaystack() throws {
        let catalog = try CommandCatalog()
        CommandPaletteIndex.cache = nil
        let zh = CommandPaletteIndex.items(for: catalog.entries)
        #expect(zh.allSatisfy { $0.localized.isEmpty && $0.localizedTitle.isEmpty }, "nothing extra is indexed in the source language")
        let de = FlayerL10n.$override.withValue(.de) { CommandPaletteIndex.items(for: catalog.entries) }
        #expect(de.contains { !$0.localized.isEmpty })
        #expect(zip(zh, de).allSatisfy { $0.haystack == $1.haystack && $0.initials == $1.initials }, "Chinese, pinyin and English text is the same in every language")
        let en = FlayerL10n.$override.withValue(.en) { CommandPaletteIndex.items(for: catalog.entries) }
        #expect(en.allSatisfy { $0.localized.isEmpty })
        CommandPaletteIndex.cache = nil
    }

    // MARK: Snapshot option

    @Test func theRenderOptionAcceptsEveryLanguageAndRejectsOthersWithTheList() throws {
        let names = FlayerRenderSurfaces.all.map(\.name)
        for language in Language.allCases {
            let options = try FlayerRenderOptions.parse(["--render-ui", "--out", "/tmp/x", "--language", language.rawValue], knownSurfaces: names)
            #expect(options.language == language)
        }
        #expect(try FlayerRenderOptions.parse(["--render-ui", "--out", "/tmp/x", "--language", "PT-br"], knownSurfaces: names).language == .ptBR)
        #expect(try FlayerRenderOptions.parse(["--render-ui", "--out", "/tmp/x"], knownSurfaces: names).language == nil)
        for bad in [["--language", "it"], ["--language"], ["--language", "--list"]] {
            #expect(throws: FlayerRenderOptions.ParseError.self) { try FlayerRenderOptions.parse(["--render-ui", "--out", "/tmp/x"] + bad, knownSurfaces: names) }
        }
        do { _ = try FlayerRenderOptions.parse(["--render-ui", "--out", "/tmp/x", "--language", "it"], knownSurfaces: names) }
        catch let error as FlayerRenderOptions.ParseError {
            for language in Language.allCases { #expect(error.description.contains(language.rawValue), "the error lists \(language.rawValue)") }
        }
        #expect(FlayerRenderOptions.usage.contains("--language"))
    }
}
