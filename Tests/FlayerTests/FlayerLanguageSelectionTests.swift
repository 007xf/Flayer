import Foundation
import Testing
@testable import Flayer

/// The ten interface languages, how the one in use is decided at launch, and that a choice sticks (rules L1, L2, L3, L7 of
/// lab/design/l10n-spec.md).
@Suite("Interface language selection")
struct FlayerLanguageSelectionTests {
    typealias Language = FlayerL10n.Language

    /// A stand-in for the application's AppleLanguages preference.
    final class MemoryStore: FlayerLanguageStore, @unchecked Sendable {
        private(set) var storedLanguages: [String]?
        private(set) var writes: [[String]] = []
        init(_ initial: [String]? = nil) { storedLanguages = initial }
        func store(_ languages: [String]) { storedLanguages = languages; writes.append(languages) }
    }

    // MARK: The ten languages

    @Test func tenLanguagesWithTheirOwnNamesInPickerOrder() {
        #expect(Language.allCases.map(\.rawValue) == ["zh-Hans", "zh-Hant", "en", "ja", "ko", "es", "fr", "de", "pt-BR", "ru"])
        #expect(Language.allCases.map(\.endonym) == ["简体中文", "繁體中文", "English", "日本語", "한국어", "Español", "Français", "Deutsch", "Português (Brasil)", "Русский"])
        #expect(Set(Language.allCases.map(\.endonym)).count == 10, "no two entries read the same")
        #expect(FlayerLanguageChoice.allCases == Language.allCases, "the picker and the launch decision share one list")
        #expect(Language.allCases.filter(\.usesSourceText) == [.zhHans])
    }

    @Test func noSystemChoiceExists() throws {
        #expect(!Language.allCases.contains { $0.rawValue.lowercased().contains("system") })
        #expect(Language(rawValue: "system") == nil)
        // The picker never removes the stored value: no source line removes AppleLanguages.
        let sources = FlayerLocalizationTests.root.appendingPathComponent("Sources/Flayer")
        let enumerator = try #require(FileManager.default.enumerator(at: sources, includingPropertiesForKeys: nil))
        var offenders: [String] = []
        for case let url as URL in enumerator where url.pathExtension == "swift" {
            let text = try String(contentsOf: url, encoding: .utf8)
            for (index, line) in text.components(separatedBy: "\n").enumerated() where line.contains("AppleLanguages") {
                if line.trimmingCharacters(in: .whitespaces).hasPrefix("//") { continue }
                if line.contains("removeObject") || line.contains("removePersistentDomain") || line.contains("removeVolatileDomain") {
                    offenders.append("\(url.lastPathComponent):\(index + 1)")
                }
            }
        }
        #expect(offenders.isEmpty, "AppleLanguages is removed at \(offenders)")
        let choice = try String(contentsOf: sources.appendingPathComponent("Flayer/Model/FlayerLanguageChoice.swift"), encoding: .utf8)
        #expect(!choice.contains("removeObject"), "FlayerLanguageChoice never removes a stored language")
        let launch = try String(contentsOf: sources.appendingPathComponent("Core/FlayerL10n.swift"), encoding: .utf8)
        let launchCode = launch.components(separatedBy: "\n").filter { !$0.trimmingCharacters(in: .whitespaces).hasPrefix("//") }.joined(separator: "\n")
        // The system list is read from the global domain, not from the application's own value; Locale.preferredLanguages (which
        // contains that own value) is only handed to the launch decision as the fallback for an unreadable global value.
        let uses = launchCode.components(separatedBy: "\n").filter { $0.contains("Locale.preferredLanguages") }
        #expect(uses.count == 1 && uses[0].contains("preferred: Locale.preferredLanguages"), "only the fallback argument reads it: \(uses)")
        #expect(launchCode.contains("CFPreferencesCopyValue(\"AppleLanguages\" as CFString, kCFPreferencesAnyApplication"), "the global domain stays the primary source")
    }

    // MARK: Mapping (L2 b)

    @Test func identifiersMapToFlayerLanguages() {
        let table: [(String, Language)] = [
            ("zh", .zhHans), ("zh-CN", .zhHans), ("zh-SG", .zhHans), ("zh-Hans", .zhHans), ("zh-Hans-CN", .zhHans), ("zh-Hans-SG", .zhHans),
            ("zh_CN", .zhHans), ("ZH-cn", .zhHans), ("zh-Hans-HK", .zhHans),
            ("zh-Hant", .zhHant), ("zh-TW", .zhHant), ("zh-HK", .zhHant), ("zh-MO", .zhHant), ("zh-Hant-HK", .zhHant), ("zh-Hant-TW", .zhHant),
            ("zh-Hant-CN", .zhHant), ("zh_TW", .zhHant),
            ("en", .en), ("en-US", .en), ("en-GB", .en), ("en-AU", .en), ("en-Latn-US", .en),
            ("ja", .ja), ("ja-JP", .ja), ("ko", .ko), ("ko-KR", .ko),
            ("es", .es), ("es-ES", .es), ("es-MX", .es), ("es-419", .es),
            ("fr", .fr), ("fr-CA", .fr), ("fr-FR", .fr), ("de", .de), ("de-AT", .de), ("de-CH", .de),
            ("pt", .ptBR), ("pt-BR", .ptBR), ("pt-PT", .ptBR),
            ("ru", .ru), ("ru-RU", .ru),
            ("it", .en), ("it-IT", .en), ("ar", .en), ("hi-IN", .en), ("nl", .en), ("tr", .en), ("pl-PL", .en), ("yue-Hant-HK", .en),
            ("", .en), ("   ", .en), ("xx-YY", .en), ("zh@calendar=chinese", .zhHans),
        ]
        for (identifier, expected) in table {
            #expect(Language.matching(identifier) == expected, "\(identifier)")
        }
        for language in Language.allCases { #expect(Language.matching(language.rawValue) == language, "\(language.rawValue) maps to itself") }
    }

    @Test func decideUsesTheFirstEntryOfTheChosenList() {
        #expect(Language.decide(explicit: nil, system: ["zh-Hans-CN"]) == .zhHans)
        #expect(Language.decide(explicit: nil, system: ["it-IT", "zh-Hans-CN"]) == .en, "only the first system language counts")
        #expect(Language.decide(explicit: nil, system: ["de-DE", "en-US"]) == .de)
        #expect(Language.decide(explicit: nil, system: []) == .en)
        #expect(Language.decide(explicit: nil, system: nil) == .en)
        #expect(Language.decide(explicit: [], system: ["ja-JP"]) == .ja, "an empty stored list is no choice")
        #expect(Language.decide(explicit: [""], system: ["ja-JP"]) == .ja)
        #expect(Language.decide(explicit: nil, system: [""]) == .en)
    }

    @Test func anExplicitChoiceBeatsTheSystem() {
        #expect(Language.decide(explicit: ["en"], system: ["zh-Hans-CN"]) == .en)
        #expect(Language.decide(explicit: ["zh-Hans"], system: ["en-US"]) == .zhHans)
        #expect(Language.decide(explicit: ["ru", "de"], system: ["fr-FR"]) == .ru, "only the first stored entry counts")
        #expect(Language.decide(explicit: ["it-IT"], system: ["zh-Hans-CN"]) == .en, "a stored value Flayer does not know is mapped like a system language")
        #expect(Language.decide(explicit: ["pt-PT"], system: ["zh-Hans-CN"]) == .ptBR)
        #expect(Language.decide(explicit: ["zh-Hant-HK"], system: ["en-US"]) == .zhHant)
    }

    @Test func anAppleLanguagesArgumentLeavesTheLaunchAlone() {
        #expect(FlayerL10n.launchDecision(arguments: ["Flayer", "-AppleLanguages", "(de)"], explicit: ["ja"], system: ["zh-Hans-CN"]) == nil)
        #expect(FlayerL10n.launchDecision(arguments: ["Flayer", "/new"], explicit: nil, system: ["zh-Hans-CN"]) == .zhHans)
        #expect(FlayerL10n.launchDecision(arguments: ["Flayer"], explicit: ["ko"], system: ["zh-Hans-CN"]) == .ko)
    }

    // MARK: A choice sticks

    @Test(arguments: ["zh-Hans-CN", "en-US", "it-IT", "ja-JP", "pt-PT"], Language.allCases)
    func choosingThenLaunchingAgainGivesTheSameLanguageAndPickerSelection(system: String, choice: Language) {
        let store = MemoryStore()
        let needsRelaunch = FlayerLanguageChoice.select(choice, in: store, running: .zhHans)
        #expect(needsRelaunch == (choice != .zhHans))
        #expect(store.storedLanguages == [choice.rawValue], "the choice is stored as the application's own AppleLanguages")
        // The next launch reads what the store now holds and the system's list.
        let relaunched = Language.decide(explicit: store.storedLanguages, system: [system])
        #expect(relaunched == choice, "\(choice.rawValue) on a \(system) system")
        // What the picker shows is the language in use in that launch.
        let inUse = FlayerL10n.resolveLanguage(launchOverride: nil, decided: relaunched, isPackaged: true, localizations: ["en"], preferred: { nil })
        #expect(inUse == choice)
        // ...and again after every later launch.
        #expect(Language.decide(explicit: store.storedLanguages, system: ["fr-FR"]) == choice)
    }

    @Test func englishOnAChineseSystemAndChineseOnAnEnglishSystemStick() {
        let english = MemoryStore()
        #expect(FlayerLanguageChoice.select(.en, in: english, running: .zhHans))
        #expect(Language.decide(explicit: english.storedLanguages, system: ["zh-Hans-CN"]) == .en)
        let chinese = MemoryStore()
        #expect(FlayerLanguageChoice.select(.zhHans, in: chinese, running: .en))
        #expect(Language.decide(explicit: chinese.storedLanguages, system: ["en-US"]) == .zhHans)
    }

    @Test func pickingTheLanguageAlreadyInUseIsStoredToo() {
        let store = MemoryStore()
        #expect(!FlayerLanguageChoice.select(.zhHans, in: store, running: .zhHans), "no relaunch is needed")
        #expect(store.writes == [["zh-Hans"]], "but the choice is stored, so a later system change cannot move it")
        // A previous choice is replaced, never removed.
        let earlier = MemoryStore(["de"])
        _ = FlayerLanguageChoice.select(.en, in: earlier, running: .en)
        #expect(earlier.storedLanguages == ["en"] && earlier.writes.count == 1)
    }

    @Test func anUnreadableSystemListFallsBackToThePreferredLanguagesBeforeEnglish() {
        let launch = ["Flayer"]
        #expect(FlayerL10n.launchDecision(arguments: launch, explicit: nil, system: nil, preferred: ["de-DE", "en-US"]) == .de)
        #expect(FlayerL10n.launchDecision(arguments: launch, explicit: nil, system: [], preferred: ["ja-JP"]) == .ja)
        #expect(FlayerL10n.launchDecision(arguments: launch, explicit: nil, system: [" "], preferred: ["ko-KR"]) == .ko)
        #expect(FlayerL10n.launchDecision(arguments: launch, explicit: nil, system: nil, preferred: []) == .en, "English when nothing can be read")
        #expect(FlayerL10n.launchDecision(arguments: launch, explicit: nil, system: nil, preferred: ["it-IT", "de-DE"]) == .en, "only the first entry counts")
        #expect(FlayerL10n.launchDecision(arguments: launch, explicit: nil, system: ["fr-FR"], preferred: ["de-DE"]) == .fr, "a readable system list wins")
        #expect(FlayerL10n.launchDecision(arguments: launch, explicit: ["ru"], system: nil, preferred: ["de-DE"]) == .ru, "an explicit choice wins")
        #expect(FlayerL10n.launchDecision(arguments: ["Flayer", "-AppleLanguages", "(de)"], explicit: nil, system: nil, preferred: ["ja"]) == nil)
    }

    // MARK: The picker shows the language the next launch will use

    @Test func theSelectionIsTheStoredChoiceOtherwiseTheLanguageInUse() {
        #expect(FlayerLanguageChoice.pendingSelection(stored: nil, inUse: .zhHans) == .zhHans)
        #expect(FlayerLanguageChoice.pendingSelection(stored: [], inUse: .de) == .de)
        #expect(FlayerLanguageChoice.pendingSelection(stored: [" "], inUse: .de) == .de)
        #expect(FlayerLanguageChoice.pendingSelection(stored: ["en"], inUse: .zhHans) == .en, "a declined relaunch still shows the stored choice")
        #expect(FlayerLanguageChoice.pendingSelection(stored: ["ja", "de"], inUse: .en) == .ja, "only the first stored entry counts")
        #expect(FlayerLanguageChoice.pendingSelection(stored: ["it-IT"], inUse: .zhHans) == .en, "an unknown stored value maps by the launch rule")
        #expect(FlayerLanguageChoice.pendingSelection(stored: ["pt-PT"], inUse: .en) == .ptBR)
        for language in Language.allCases {
            #expect(FlayerLanguageChoice.pendingSelection(stored: [language.rawValue], inUse: language) == language, "after a relaunch both agree")
        }
    }

    @Test func pickingTheLanguageInUseWhileAnotherIsPendingStoresItWithoutARelaunch() {
        let store = MemoryStore()
        #expect(FlayerLanguageChoice.select(.en, in: store, running: .zhHans), "English is pending")
        #expect(FlayerLanguageChoice.pendingSelection(stored: store.storedLanguages, inUse: .zhHans) == .en)
        #expect(!FlayerLanguageChoice.select(.zhHans, in: store, running: .zhHans), "back to the language in use: no relaunch alert")
        #expect(store.storedLanguages == ["zh-Hans"])
        #expect(FlayerLanguageChoice.pendingSelection(stored: store.storedLanguages, inUse: .zhHans) == .zhHans)
    }

    @Test func theLanguageInUseComesFromTheLaunchDecisionOnlyForAPackagedApp() {
        func resolve(override: Language? = nil, decided: Language?, packaged: Bool, localizations: [String] = ["en", "zh-Hans"], preferred: String? = nil) -> Language {
            FlayerL10n.resolveLanguage(launchOverride: override, decided: decided, isPackaged: packaged, localizations: localizations, preferred: { preferred })
        }
        #expect(resolve(decided: .de, packaged: true) == .de)
        #expect(resolve(decided: .de, packaged: false) == .zhHans, "swift test and swift run stay in the source language")
        #expect(resolve(decided: nil, packaged: false, preferred: "ja") == .zhHans)
        #expect(resolve(decided: .de, packaged: true, localizations: []) == .zhHans, "a bundle without localizations is not a packaged app")
        #expect(resolve(decided: nil, packaged: true, preferred: "zh-Hant") == .zhHant, "an -AppleLanguages argument: the bundle's match")
        #expect(resolve(decided: nil, packaged: true, preferred: nil) == .en)
        #expect(resolve(override: .ko, decided: .de, packaged: true) == .ko)
        #expect(resolve(override: .ko, decided: nil, packaged: false) == .ko, "the launch override also serves non-bundle runs such as the snapshot mode")
    }

    @Test func theLaunchOverrideCanOnlyBeSetBeforeTheLanguageIsFirstUsed() {
        _ = FlayerL10n.resolved
        #expect(!FlayerL10n.setLaunchOverride(.de), "too late: the language was already read")
        #expect(FlayerL10n.resolved == .zhHans)
    }

    // MARK: Tables

    private static let codes = Language.allCases.filter { $0 != .zhHans }.map(\.rawValue)
    private static let sections = ["infoPlist", "servicesMenu", "strings"]

    static func file(_ code: String) throws -> [String: [String: String]] {
        let url = FlayerLocalizationTests.root.appendingPathComponent("Sources/Flayer/Resources/Localization/\(code).json")
        let root = try #require(try JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
        return try sections.reduce(into: [:]) { $0[$1] = try #require(root[$1] as? [String: String], "\(code): section \($1)") }
    }

    /// Placeholders as a sorted multiset: %@, %d, %.1f ... (a positional %1$@ counts as %@) and every literal %%.
    static func placeholders(_ format: String) -> [String] {
        let pattern = try! NSRegularExpression(pattern: FlayerLocalizationTests.specifierPattern)
        return pattern.matches(in: format, range: NSRange(format.startIndex..., in: format)).compactMap { match in
            Range(match.range(at: 1), in: format).map { String(format[$0]) }
        }.sorted()
    }

    @Test(arguments: codes) func everyTableHasExactlyTheKeysOfEnglishAndTheSamePlaceholders(code: String) throws {
        let english = try Self.file("en")
        let table = try Self.file(code)
        for section in Self.sections {
            let reference = try #require(english[section]), values = try #require(table[section])
            let missing = Set(reference.keys).subtracting(values.keys), extra = Set(values.keys).subtracting(reference.keys)
            #expect(missing.isEmpty, "\(code) \(section) lacks \(missing.sorted().prefix(5))")
            #expect(extra.isEmpty, "\(code) \(section) has keys English does not: \(extra.sorted().prefix(5))")
            var broken: [String] = []
            for (key, value) in values {
                guard let reference = reference[key] else { continue }
                if value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { broken.append("empty: \(key)") }
                else if Self.placeholders(value) != Self.placeholders(reference) { broken.append("\(key) -> \(value) (English: \(reference))") }
            }
            #expect(broken.isEmpty, "\(code) \(section) placeholders differ from English: \(broken.prefix(5))")
        }
    }

    @Test func theNewPickerHelpAndThePaletteTextAreInEveryTable() throws {
        for code in ["en"] + Self.codes {
            let strings = try #require(try Self.file(code)["strings"])
            for key in ["首次启动按系统语言选择（没有对应语言时使用英文）。在这里选择后会一直保持，重新打开 Flayer 后生效。也可以在系统设置 › 通用 › 语言与地区 › 应用程序中为 Flayer 单独设置。",
                        "Flayer 的界面语言在“设置 › 通用”中选择。", "搜索全部功能"] {
                #expect(strings[key] != nil, "\(code): \(key)")
            }
            for key in ["重新打开 Flayer 后生效。也可以在系统设置 › 通用 › 语言与地区 › 应用程序中为 Flayer 单独设置。", "Flayer 界面内置简体中文与英文。",
                        "搜索全部功能：中文、拼音首字母或英文", "界面语言跟随系统（简体中文 / English）"] {
                #expect(strings[key] == nil, "\(code): \(key) was replaced")
            }
            #expect(strings["跟随系统"] != nil, "the audio output picker still uses it")
        }
    }

    /// Applying `display` twice must not change the text: a translation that is itself the key of another entry would be
    /// translated again.
    @Test(arguments: codes) func aTranslationIsNeverTheKeyOfADifferentTranslation(code: String) throws {
        let strings = try #require(try Self.file(code)["strings"])
        let collisions = strings.filter { key, value in value != key && strings[value].map { $0 != value } == true }
        #expect(collisions.isEmpty, "\(code): \(collisions.map { "\($0.key) -> \($0.value) -> \(strings[$0.value] ?? "")" }.sorted())")
    }

    @Test func displayAppliedTwiceChangesNothingInAnyLanguage() throws {
        for language in Language.allCases {
            let strings = language == .zhHans ? [:] : try #require(try Self.file(language.rawValue)["strings"])
            FlayerL10n.$override.withValue(language) {
                for key in strings.keys {
                    let once = FlayerL10n.display(key)
                    #expect(FlayerL10n.display(once) == once, "\(language.rawValue): \(key)")
                }
            }
        }
    }

    @Test func theRealTablesLoadAndServeEveryLanguage() {
        for language in Language.allCases where language != .zhHans {
            #expect(FlayerL10n.table(for: language).count > 2000, "\(language.rawValue)")
        }
        #expect(FlayerL10n.table(for: .zhHans).isEmpty, "nothing is looked up for the source language")
        #expect(FlayerL10n.table(for: .ja)["播放"] != nil)
    }

    // MARK: Lookup chain (L1)

    @Test func theLookupFollowsLanguageThenEnglishThenSource() {
        let german = ["播放": "Abspielen", "已选 %@ 项": "%@ %@ gewählt", "只有德语": "nur deutsch", "进度 %@%%": "%@%% fertig", "错误": "Fehler"]
        let english = ["播放": "Play", "已选 %@ 项": "%@ selected", "只有英语": "only English", "进度 %@%%": "%@%% done", "错误": "Error", "成功": "Success"]
        FlayerL10n.$tableOverrides.withValue([.de: german, .en: english, .fr: [:]]) {
            FlayerL10n.$override.withValue(.de) {
                #expect(FL("播放") == "Abspielen", "the language's own table first")
                #expect(FL("只有德语") == "nur deutsch")
                #expect(FL("只有英语") == "only English", "a key the language lacks falls back to English")
                #expect(FL("两边都没有") == "两边都没有", "and then to the source text")
                #expect(FL("已选 \(3) 项") == "3 selected", "a value whose placeholders do not fit is skipped: next in the chain")
                #expect(FL("进度 \(50)%") == "50% fertig", "a fitting value is used, %% stays literal")
                #expect(FL("坏的 \(1)") == "坏的 1", "no table has it: the source text")
                #expect(FlayerL10n.display("错误") == "Fehler")
                #expect(FlayerL10n.display("成功") == "Success", "display falls back to English as well")
                #expect(FlayerL10n.display("没有") == "没有")
                #expect(FlayerL10n.displayWords("成功 错误 没有") == "Success Fehler 没有")
                #expect(FlayerL10n.translation(of: "成功") == nil, "the language's own table only")
                #expect(FlayerL10n.translation(of: "错误") == "Fehler")
            }
            FlayerL10n.$override.withValue(.en) {
                #expect(FL("已选 \(3) 项") == "3 selected")
                #expect(FL("播放") == "Play")
                #expect(FlayerL10n.translation(of: "播放") == "Play")
            }
            FlayerL10n.$override.withValue(.zhHans) {
                #expect(FL("播放") == "播放" && FL("已选 \(3) 项") == "已选 3 项", "nothing is looked up for the source language")
                #expect(FlayerL10n.translation(of: "播放") == nil)
            }
            FlayerL10n.$override.withValue(.fr) {
                #expect(FL("播放") == "Play", "a language whose table has nothing reads English")
            }
        }
        // Context keys follow the same chain.
        FlayerL10n.$tableOverrides.withValue([.ja: ["关闭|开关": "オフ", "关闭": "閉じる"], .en: ["关闭|开关": "Off", "关闭": "Close"]]) {
            FlayerL10n.$override.withValue(.ja) {
                #expect(FL("关闭", context: "开关") == "オフ" && FL("关闭") == "閉じる")
                #expect(FL("关闭", context: "窗口") == "閉じる", "without that context entry the plain key serves")
            }
        }
    }

    // MARK: Sites that assumed "not Chinese means English"

    @Test func fileFactsLocaleFollowsTheLanguageInUse() {
        func locale(_ language: Language, _ system: String) -> String { FlayerFileFacts.locale(for: language, system: Locale(identifier: system)).identifier }
        #expect(locale(.ja, "ja_JP") == "ja_JP", "the user's own locale when it is in that language")
        #expect(locale(.ja, "en_US") == Locale(identifier: "ja").identifier, "the bare language otherwise")
        #expect(locale(.de, "de_CH") == "de_CH")
        #expect(locale(.zhHant, "zh_Hant_TW") == Locale(identifier: "zh_Hant_TW").identifier)
        #expect(locale(.zhHant, "zh_CN") == Locale(identifier: "zh-Hant").identifier, "Simplified Chinese formatting is not Traditional")
        #expect(locale(.ptBR, "pt_PT") == "pt_PT")
        FlayerL10n.$override.withValue(.zhHans) { #expect(FlayerFileFacts.locale.identifier == Locale(identifier: "zh-Hans").identifier) }
        FlayerL10n.$override.withValue(.en) { #expect(FlayerFileFacts.locale.identifier == "en") }
    }

    @Test func classicCodepageDistinguishesTraditionalFromSimplifiedChinese() {
        #expect(ClassicText.languageCodepage(for: "zh-Hant") == "950" && ClassicText.languageCodepage(for: "zh-Hant-HK") == "950")
        #expect(ClassicText.languageCodepage(for: "zh-TW") == "950" && ClassicText.languageCodepage(for: "zh-HK") == "950")
        #expect(ClassicText.languageCodepage(for: "zh-Hans") == "936" && ClassicText.languageCodepage(for: "zh") == "936")
        #expect(ClassicText.languageCodepage(for: "zh-Hans-HK") == "936")
        #expect(ClassicText.languageCodepage(for: "ja") == "932" && ClassicText.languageCodepage(for: "ko-KR") == "949")
        #expect(ClassicText.languageCodepage(for: "de") == "0")
    }

    @Test func commandTitlesAndCrumbsUseTheLanguagesOwnTextWhereItHasOneAndEnglishOtherwise() throws {
        let catalog = try CommandCatalog()
        let ja = FlayerL10n.table(for: .ja)
        let speed = try #require(catalog.record(for: .init(rawValue: "flayer.speed.2")))
        let playback = try #require(ja["播放"]), speedName = try #require(ja["速度"])
        FlayerL10n.$override.withValue(.ja) {
            #expect(FlayerCommandText.path(speed.entry) == [playback, speedName], "crumbs come from the Japanese table, not from English")
        }
        var translated = 0
        for record in catalog.records {
            let zh = FlayerCommandText.title(record.titleZH)
            for language in [Language.zhHant, .ja, .ru] {
                // The strings section (with the close context for the bare 关闭 command), then the catalog section, then English.
                let key = zh == "关闭" ? "关闭|close" : zh  // l10n-ignore
                let expected = FlayerL10n.table(for: language)[key] ?? FlayerL10n.table(for: language)[zh]
                    ?? FlayerL10n.catalogTranslation(of: zh, in: language) ?? FlayerCommandText.title(record.titleEN)
                FlayerL10n.$override.withValue(language) {
                    #expect(FlayerCommandText.title(record.entry) == expected, "\(language.rawValue) \(record.id)")
                }
                if language == .zhHant, FlayerL10n.commandName(of: zh, in: .zhHant) != nil { translated += 1 }
            }
        }
        #expect(translated > 0, "some catalog titles have a Traditional Chinese text")
        FlayerL10n.$override.withValue(.en) { #expect(FlayerCommandText.title(speed.entry) == FlayerCommandText.title(speed.titleEN)) }
        FlayerL10n.$override.withValue(.zhHans) { #expect(FlayerCommandText.title(speed.entry) == FlayerCommandText.title(speed.titleZH)) }
    }

    @Test func theCatalogMenuTreeHasTheSameLeavesInEveryLanguage() throws {
        let catalog = try CommandCatalog()
        func leaves(_ nodes: [CommandMenuNode]) -> [String] { nodes.flatMap { $0.children.isEmpty ? [$0.id] : leaves($0.children) } }
        let source = leaves(catalog.menuTree(resource: 101, interface: .zhHans, listedOnly: true))
        #expect(!source.isEmpty)
        #expect(source == leaves(catalog.menuTree(resource: 101, language: "zh", listedOnly: true)), "Chinese is unchanged")
        #expect(leaves(catalog.menuTree(resource: 101, interface: .en, listedOnly: true)) == leaves(catalog.menuTree(resource: 101, language: "en", listedOnly: true)))
        for language in [Language.zhHant, .ja, .de] {
            let tree = catalog.menuTree(resource: 101, interface: language, listedOnly: true)
            #expect(Set(leaves(tree)) == Set(source), "\(language.rawValue) lists the same commands")
        }
    }
}
