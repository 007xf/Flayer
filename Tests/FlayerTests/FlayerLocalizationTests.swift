import AppKit
import Foundation
import Testing
@testable import Flayer

@Suite("Interface localization")
struct FlayerLocalizationTests {
    static let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()

    static func localizationFile() throws -> [String: Any] {
        let url = root.appendingPathComponent("Sources/Flayer/Resources/Localization/en.json")
        return try #require(try JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
    }

    @Test func plainAndInterpolatedTextIsLookedUpByItsSourceKey() {
        let table = ["播放": "Play", "已选 %@ 项": "%@ selected", "%@ 的 %@": "%2$@ of %1$@", "进度 100%%（%@）": "Progress 100%% (%@)",
                     "坏的 %@": "Broken %@ %@", "错误": "Error"]
        FlayerL10n.$tableOverride.withValue(table) {
            FlayerL10n.$override.withValue(.en) {
                #expect(FL("播放") == "Play")
                let count = 3
                #expect(FL("已选 \(count) 项") == "3 selected")
                #expect(FL("\("甲") 的 \("乙")") == "乙 of 甲", "Positional placeholders reorder arguments")
                #expect(FL("进度 100%（\("完成")）") == "Progress 100% (完成)")
                #expect(FL("坏的 \(1)") == "坏的 1", "A translation with the wrong placeholder count falls back to the source")
                #expect(FL("没有译文") == "没有译文")
                #expect(FlayerL10n.display("错误") == "Error")
                #expect(FlayerL10n.display("Error") == "Error" && FlayerL10n.display(FlayerL10n.display("错误")) == "Error")
                #expect(FlayerL10n.display("电影.mkv") == "电影.mkv")
                #expect(FL("失败：\("错误")") == "失败：Error", "Values are translated at interpolation time")
                #expect(FL("比例 \(1.5, specifier: "%.1f")") == "比例 1.5")
            }
            FlayerL10n.$override.withValue(.zhHans) {
                #expect(FL("播放") == "播放")
                #expect(FL("已选 \(2) 项") == "已选 2 项")
                #expect(FlayerL10n.display("错误") == "错误")
            }
        }
    }

    /// The Keychain-denied notice names the two buttons of the OpenAI-compatible section. Each name it quotes is the label that
    /// language gives the 保存 and the 测试连接 button, so the notice never points at a button that does not exist.
    @Test(arguments: FlayerL10n.Language.allCases.filter { $0 != .zhHans })
    func theKeychainDeniedNoticeNamesTheRealButtons(language: FlayerL10n.Language) {
        FlayerL10n.$override.withValue(language) {
            let notice = FL("钥匙串访问被拒绝，点保存或测试重试")
            let save = FL("保存"), test = FL("测试连接")
            #expect(notice != "钥匙串访问被拒绝，点保存或测试重试", "\(language.rawValue): the notice is translated")
            #expect(save != "保存" || language == .ja, "\(language.rawValue): the Save button is translated")
            #expect(notice.contains(save), "\(language.rawValue): the notice names the Save button \(save)")
            #expect(notice.contains(test), "\(language.rawValue): the notice names the Test Connection button \(test)")
        }
    }

    @Test func keysFollowTheScannerRule() {
        let plain: FlayerText = "100% 完成"
        #expect(plain.key == "100% 完成" && plain.arguments.isEmpty)
        let value = "x"
        let interpolated: FlayerText = "100% 完成 \(value)"
        #expect(interpolated.key == "100%% 完成 %@" && interpolated.arguments == ["x"])
        #expect(FlayerL10n.placeholderCount("%@ and %2$@ but not %% or %d") == 2)
    }

    @Test func sourceBuildsStayInTheSourceLanguage() {
        // swift test and swift run are not app bundles: never switch language there.
        #expect(FlayerL10n.resolved == .zhHans)
    }

    @Test func englishTableIsCleanAndFormatSafe() throws {
        let file = try Self.localizationFile()
        for section in ["strings", "infoPlist", "servicesMenu"] {
            let table = try #require(file[section] as? [String: String], "\(section) must be a string table")
            for (key, value) in table {
                #expect(!value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, "\(section): empty value for \(key)")
                #expect(!Self.hasCJK(value), "\(section): Chinese left in the English value for \(key)")
                if section == "strings" {
                    #expect(Self.hasCJK(key), "Only Chinese source strings are keys: \(key)")
                    #expect(Self.specifiers(key) == Self.specifiers(value), "Placeholder mismatch for \(key) -> \(value)")
                    if Self.isFormat(key) {
                        #expect(!Self.hasStrayPercent(value), "A format value must write a literal percent as %%: \(key) -> \(value)")
                    }
                }
            }
        }
    }

    /// Every Chinese literal in the localized folders is created through FL(...)
    /// and has an English entry, or its line says `// l10n-ignore` (file names,
    /// strings matched against web pages, raw values translated at their sink).
    @Test func everyChineseLiteralIsLocalized() throws {
        let file = try Self.localizationFile()
        let table = try #require(file["strings"] as? [String: String])
        let sources = Self.root.appendingPathComponent("Sources/Flayer")
        let excluded = ["Contract/", "UI/", "UISwiftUI/", "Core/FlayerL10n.swift"]
        var unwrapped: [String] = [], untranslated: [String] = []
        let enumerator = try #require(FileManager.default.enumerator(at: sources, includingPropertiesForKeys: nil))
        for case let url as URL in enumerator where url.pathExtension == "swift" {
            let relative = String(url.path.dropFirst(sources.path.count + 1))
            guard !excluded.contains(where: { relative.hasPrefix($0) }) else { continue }
            let text = try String(contentsOf: url, encoding: .utf8)
            let lines = text.components(separatedBy: "\n")
            for literal in SwiftLiteralScanner.literals(in: text) where Self.hasCJK(literal.key) {
                let line = lines[literal.line - 1]
                let above = literal.line >= 2 ? lines[literal.line - 2].trimmingCharacters(in: .whitespaces) : ""
                if line.contains("l10n-ignore") || above == "// l10n-ignore" { continue }
                let site = "\(relative):\(literal.line) \(literal.key)" + (literal.nested ? " (inside an interpolation)" : "")
                guard literal.wrappedInFL else { unwrapped.append(site); continue }
                let key = literal.context.map { literal.key + "|" + $0 } ?? literal.key
                if table[key] == nil && table[literal.key] == nil { untranslated.append(site) }
            }
        }
        #expect(unwrapped.isEmpty, "Chinese literals not created through FL(...): \(unwrapped.prefix(20).joined(separator: "; "))")
        #expect(untranslated.isEmpty, "Chinese literals without an English entry: \(untranslated.prefix(20).joined(separator: "; "))")
    }

    /// Regression: "及其同名字幕" spliced into an FL value and "、" joins were skipped as nested literals.
    @Test func scannerReportsLiteralsInsideInterpolations() {
        let source = [
            "let a = FL(\"将 \\(n) 个文件\\(flag ? \"及其同名字幕\" : \"\")移到废纸篓？\")",
            "let b = FL(\"已加载：\\(names.joined(separator: FL(\"、\")))\")",
            "let c = \"\\(x ? \"引号\\\"内\" : \"\\(y ? \"深层\" : \"\")\")\"",
        ].joined(separator: "\n")
        let literals = SwiftLiteralScanner.literals(in: source)
        func find(_ key: String) -> SwiftLiteralScanner.Literal? { literals.first { $0.key == key } }
        let outer = find("将 %@ 个文件%@移到废纸篓？")
        #expect(outer?.wrappedInFL == true && outer?.nested == false && outer?.line == 1)
        let fragment = find("及其同名字幕")
        #expect(fragment?.nested == true && fragment?.wrappedInFL == false && fragment?.line == 1)
        let separator = find("、")
        #expect(separator?.nested == true && separator?.wrappedInFL == true && separator?.line == 2)
        #expect(find("已加载：%@")?.wrappedInFL == true)
        #expect(find("引号\"内")?.nested == true, "escaped quotes inside a nested literal")
        #expect(find("深层")?.nested == true && find("深层")?.line == 3, "literals nested two interpolations deep")
        #expect(literals.contains { $0.key == "%@" && $0.nested } && literals.contains { $0.key == "%@" && !$0.nested && $0.line == 3 })
    }

    @Test func splitMessagesAndListsReadAsEnglish() {
        FlayerL10n.$override.withValue(.en) {
            let count = 3, delay = "+0.25"
            #expect(FL("将 \(count) 个文件及其同名字幕移到废纸篓？") == "Move 3 files and their subtitles to the Trash?")
            #expect(FL("将 \(count) 个文件移到废纸篓？") == "Move 3 files to the Trash?")
            #expect(FL("字幕延迟 \(delay) 秒") == "Subtitle delay +0.25 s")
            #expect(FL("音频延迟 \(delay) 秒") == "Audio delay +0.25 s")
            #expect(FL("已加载字幕：\(["a.srt", "b.ass"].joined(separator: FL("、")))") == "Subtitles loaded: a.srt, b.ass")
        }
        FlayerL10n.$override.withValue(.zhHans) {
            #expect(FL("已加载字幕：\(["a.srt", "b.ass"].joined(separator: FL("、")))") == "已加载字幕：a.srt、b.ass")
        }
    }

    @Test func shortOffAndFrenchDroppedFramesAreTranslated() throws {
        FlayerL10n.$override.withValue(.fr) {
            #expect(FL("关", context: "off, short") == "Désact.")
            #expect(FL("丢帧 \(2) / 解码丢帧 \(0)") == "Images perdues 2 / perdues au décodage 0")
        }
        for language in FlayerL10n.Language.allCases where language != .en && language != .zhHans {
            FlayerL10n.$override.withValue(language) {
                #expect(FL("关", context: "off, short") != "Off", "\(language.rawValue) short Off left in English")
            }
        }
        let frURL = Self.root.appendingPathComponent("Sources/Flayer/Resources/Localization/fr.json")
        let fr = try #require(try JSONSerialization.jsonObject(with: Data(contentsOf: frURL)) as? [String: Any])
        for section in ["strings", "catalog", "infoPlist", "servicesMenu"] {
            for (key, value) in (fr[section] as? [String: String]) ?? [:] {
                #expect(value.range(of: "decod", options: .caseInsensitive) == nil, "fr \(section) unaccented decod in \(key): \(value)")
            }
        }
    }

    @Test func displayFPSNounAndDriveBrowserFooterCountAreTranslated() {
        FlayerL10n.$override.withValue(.ptBR) {
            #expect(FL("显示帧率") == "FPS da tela")
            #expect(FlayerRenderFixture.itemCountFootnote(4) == "4 itens")
        }
        FlayerL10n.$override.withValue(.ko) {
            #expect(FL("显示帧率") == "디스플레이 FPS")
        }
        FlayerL10n.$override.withValue(.zhHans) {
            #expect(FL("显示帧率") == "显示帧率")
            #expect(FlayerRenderFixture.itemCountFootnote(4) == "4 项")
        }
        FlayerL10n.$override.withValue(.en) {
            #expect(FL("显示帧率") == "Display FPS")
            #expect(FlayerRenderFixture.itemCountFootnote(4) == "4 items")
        }
        let showVerbs = ["Mostrar", "표시", "Afficher", "Anzeigen", "einblenden", "Показать", "を表示"]
        for language in FlayerL10n.Language.allCases where language != .zhHans {
            FlayerL10n.$override.withValue(language) {
                let displayFPS = FL("显示帧率")
                for verb in showVerbs {
                    #expect(displayFPS.range(of: verb, options: .caseInsensitive) == nil,
                            "\(language.rawValue) 显示帧率 uses verb '\(verb)': \(displayFPS)")
                }
                let footnote = FlayerRenderFixture.itemCountFootnote(4)
                #expect(footnote == FL("\(4) 项"), "\(language.rawValue): \(footnote)")
                if language != .en {
                    #expect(footnote != "4 items", "\(language.rawValue) drive footer left in English: \(footnote)")
                }
            }
        }
    }

    static func hasCJK(_ text: String) -> Bool {
        text.unicodeScalars.contains { s in
            [0x3400...0x9FFF, 0xF900...0xFAFF, 0x3000...0x303F, 0xFF00...0xFFEF].contains { $0.contains(s.value) }
        }
    }

    static let specifierPattern = "%(?:[0-9]+\\$)?([-+ #0]*[0-9]*(?:\\.[0-9]+)?(?:ll|l|h|hh|q|z|t|j|L)?[@dDiuUxXoOfeEgGcCsSpaAF%])"

    /// Keys that reach String(format:): interpolated keys and keys that already carry specifiers.
    static func isFormat(_ key: String) -> Bool { key.contains("%@") || !specifiers(key).isEmpty || key.contains("%%") }

    static func hasStrayPercent(_ value: String) -> Bool {
        let stripped = (try! NSRegularExpression(pattern: specifierPattern))
            .stringByReplacingMatches(in: value, range: NSRange(value.startIndex..., in: value), withTemplate: "")
        return stripped.contains("%")
    }

    /// Format specifiers as a sorted multiset; positional %1$@ counts as %@.
    static func specifiers(_ format: String) -> [String] {
        let pattern = try! NSRegularExpression(pattern: specifierPattern)
        let range = NSRange(format.startIndex..., in: format)
        return pattern.matches(in: format, range: range).compactMap { match -> String? in
            guard let r = Range(match.range(at: 1), in: format) else { return nil }
            let spec = String(format[r])
            return spec == "%" ? nil : spec
        }.sorted()
    }
}

/// Minimal Swift string-literal scanner for the localization tests. It skips
/// comments, understands "...", """...""" and #"..."# literals with \(...)
/// interpolation, and computes the FlayerText key of each literal. Literals
/// written inside an interpolation are reported too (`nested`), so a Chinese
/// fragment spliced into an FL(...) value cannot hide from the checks.
enum SwiftLiteralScanner {
    struct Literal { let line: Int; let key: String; let wrappedInFL: Bool; let context: String?; var nested = false }

    static func literals(in text: String) -> [Literal] {
        let chars = Array(text.unicodeScalars)
        var result: [Literal] = []
        var i = 0, line = 1
        func starts(_ s: String, at index: Int) -> Bool {
            let pattern = Array(s.unicodeScalars)
            guard index + pattern.count <= chars.count else { return false }
            return Array(chars[index..<(index + pattern.count)]) == pattern
        }
        /// The number of raw-string '#' when a literal opens at `index`; nil for anything else (#if, #selector).
        func literalOpening(at index: Int) -> Int? {
            var hashes = 0
            while index + hashes < chars.count, chars[index + hashes] == "#" { hashes += 1 }
            guard index + hashes < chars.count, chars[index + hashes] == "\"" else { return nil }
            return hashes
        }
        func scanLiteral(hashes: Int, nested: Bool) {
            let start = i, startLine = line
            i += hashes
            let multi = starts("\"\"\"", at: i)
            i += multi ? 3 : 1
            let close = (multi ? "\"\"\"" : "\"") + String(repeating: "#", count: hashes)
            let escape = "\\" + String(repeating: "#", count: hashes)
            var parts: [String] = [""], interpolations = 0
            while i < chars.count {
                if starts(close, at: i) { i += close.unicodeScalars.count; break }
                if starts(escape + "(", at: i) {
                    interpolations += 1; parts.append("")
                    i += escape.unicodeScalars.count + 1
                    var depth = 1
                    while i < chars.count, depth > 0 {
                        if let inner = literalOpening(at: i) { scanLiteral(hashes: inner, nested: true); continue }
                        if chars[i] == "(" { depth += 1 } else if chars[i] == ")" { depth -= 1 } else if chars[i] == "\n" { line += 1 }
                        i += 1
                    }
                    continue
                }
                if starts(escape, at: i), i + escape.unicodeScalars.count < chars.count {
                    let next = chars[i + escape.unicodeScalars.count]
                    switch next {
                    case "n": parts[parts.count - 1] += "\n"
                    case "t": parts[parts.count - 1] += "\t"
                    case "r": parts[parts.count - 1] += "\r"
                    case "0": parts[parts.count - 1] += "\0"
                    case "u":
                        let open = i + escape.unicodeScalars.count + 1
                        var end = open
                        while end < chars.count, chars[end] != "}" { end += 1 }
                        let hex = String(String.UnicodeScalarView(chars[(open + 1)..<end]))
                        if let value = UInt32(hex, radix: 16), let scalar = Unicode.Scalar(value) { parts[parts.count - 1].unicodeScalars.append(scalar) }
                        i = end + 1; continue
                    default: parts[parts.count - 1].unicodeScalars.append(next)
                    }
                    i += escape.unicodeScalars.count + 1; continue
                }
                if chars[i] == "\n" { line += 1 }
                parts[parts.count - 1].unicodeScalars.append(chars[i]); i += 1
            }
            if multi { parts = parts.map { $0.hasPrefix("\n") ? String($0.dropFirst()) : $0 } }
            let key = interpolations == 0 ? parts[0] : parts.map { $0.replacingOccurrences(of: "%", with: "%%") }.joined(separator: "%@")
            var before = start - 1
            while before >= 0, chars[before] == " " { before -= 1 }
            let wrapped = before >= 2 && String(String.UnicodeScalarView(chars[(before - 2)...before])) == "FL("
            var context: String?
            if wrapped {
                var j = i
                while j < chars.count, chars[j] == " " { j += 1 }
                if starts(", context: \"", at: j) {
                    j += ", context: \"".unicodeScalars.count
                    var value = ""
                    while j < chars.count, chars[j] != "\"" { value.unicodeScalars.append(chars[j]); j += 1 }
                    context = value
                }
            }
            result.append(Literal(line: startLine, key: key, wrappedInFL: wrapped, context: context, nested: nested))
        }
        while i < chars.count {
            if starts("//", at: i) { while i < chars.count, chars[i] != "\n" { i += 1 }; continue }
            if starts("/*", at: i) {
                var depth = 1; i += 2
                while i < chars.count, depth > 0 {
                    if starts("/*", at: i) { depth += 1; i += 2 } else if starts("*/", at: i) { depth -= 1; i += 2 }
                    else { if chars[i] == "\n" { line += 1 }; i += 1 }
                }
                continue
            }
            if chars[i] == "\n" { line += 1; i += 1; continue }
            if let hashes = literalOpening(at: i) { scanLiteral(hashes: hashes, nested: false); continue }
            i += 1
        }
        return result
    }
}

/// Names the interface shows in English but stores or groups by a fixed source name.
@Suite("Localized names that stay stable", .serialized)
@MainActor struct FlayerLocalizedNameTests {
    @Test func flayerCommandCrumbsUseTheCatalogEnglish() throws {
        let catalog = try CommandCatalog()
        let stop = try #require(catalog.record(for: .init(rawValue: "flayer.play.stop")))
        #expect(stop.pathEN.count != stop.path.count, "Flayer's own command has no classic English path")
        #expect(catalog.englishPath(of: stop) == ["Playback"], "播放 reads Playback as in the classic menus, not Play")
        let speed = try #require(catalog.record(for: .init(rawValue: "flayer.speed.2")))
        FlayerL10n.$override.withValue(.en) {
            #expect(FlayerCommandText.path(speed.entry) == ["Playback", "Speed"], "crumbs the catalog does not name go through the table")
        }
        FlayerL10n.$override.withValue(.zhHans) { #expect(FlayerCommandText.path(speed.entry) == ["播放", "速度"]) }
        var named: [String: Set<String>] = [:]
        for record in catalog.records where record.pathEN.count == record.path.count {
            for (zh, en) in zip(record.path, record.pathEN) { named[zh, default: []].insert(en) }
        }
        for record in catalog.records where record.pathEN.count != record.path.count {
            for (zh, en) in zip(record.path, catalog.englishPath(of: record)) {
                if let names = named[zh] { #expect(names.contains(en), "\(record.id): \(zh) -> \(en)") } else { #expect(en == zh) }
            }
        }
    }

    @Test func theDefaultEqualizerPresetIsStoredUnderOneName() async throws {
        _ = NSApplication.shared
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("Flayer-eq-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let defaults = TemporaryDefaults.make()
        let c = PlaybackCoordinator(configuration: .init(softwareRendering: true, audioEnabled: false, persistHistory: false),
            playlist: PlaylistStore(fileURL: folder.appendingPathComponent("playlist.json")),
            library: MediaLibrary(databaseURL: folder.appendingPathComponent("library.sqlite")), commandDefaults: defaults)
        let media = FlayerMediaCommandService(coordinator: c, defaults: defaults)
        media.update { $0.activeEqualizer = "rock" }
        // Regression: saving from a built-in preset stored the English UI's preset as "Custom".
        FlayerL10n.$override.withValue(.en) {
            #expect(media.equalizerSaveTarget == FlayerMediaCommandService.defaultCustomEqualizer)
            media.saveEqualizer(named: media.equalizerSaveTarget)
            #expect(FlayerMediaCommandService.equalizerTitle(media.equalizerSaveTarget) == "Custom")
        }
        media.update { $0.activeEqualizer = "jazz" }
        FlayerL10n.$override.withValue(.zhHans) {
            media.saveEqualizer(named: media.equalizerSaveTarget)
            #expect(FlayerMediaCommandService.equalizerTitle(media.equalizerSaveTarget) == "自定义")
        }
        #expect(Array(media.preferences.customEqualizers.keys) == [FlayerMediaCommandService.defaultCustomEqualizer])
        #expect(media.equalizerPresetNames.filter { !AudioEqualizerPresets.names.contains($0) } == [FlayerMediaCommandService.defaultCustomEqualizer])
        #expect(media.equalizerSaveTarget == FlayerMediaCommandService.defaultCustomEqualizer, "the active custom preset is saved in place")

        // Regression: the English UI accepted a new preset "Custom" beside the default one, also shown as "Custom".
        media.saveEqualizer(named: "Bass")
        let names = media.equalizerPresetNames
        FlayerL10n.$override.withValue(.en) {
            for taken in ["Custom", "Flat", "jazz", "Bass", FlayerMediaCommandService.defaultCustomEqualizer] {
                #expect(FlayerMediaCommandService.equalizerNameConflict(taken, existing: names) != nil, "\(taken)")
            }
            #expect(FlayerMediaCommandService.equalizerNameConflict("Custom", existing: AudioEqualizerPresets.names) != nil,
                    "保存 may create the default custom preset later")
            #expect(FlayerMediaCommandService.equalizerNameConflict("Late Night", existing: names) == nil)
        }
        FlayerL10n.$override.withValue(.zhHans) {
            #expect(FlayerMediaCommandService.equalizerNameConflict("平直", existing: names) == "已有同名预置")
            #expect(FlayerMediaCommandService.equalizerNameConflict("Late Night", existing: names) == nil)
        }
        // Regression: only the current language's titles were compared, so "Custom" or "Rock" saved in the
        // Chinese UI (and 平直 in the English one) showed twice after switching the interface language.
        for language in FlayerL10n.Language.allCases {
            FlayerL10n.$override.withValue(language) {
                for taken in ["Custom", "Rock", " flat ", "CLASSICAL", "平直", "自定义", "bass", "Jazz"] {
                    #expect(FlayerMediaCommandService.equalizerNameConflict(taken, existing: names) != nil, "\(language): \(taken)")
                }
                #expect(FlayerMediaCommandService.equalizerNameConflict("Rock Night", existing: names) == nil)
            }
        }
        await c.shutdown(); c.library.close()
    }
}

@Suite("Interface language relaunch", .serialized)
@MainActor struct FlayerLanguageRelaunchTests {
    /// Waits for a process without holding the main actor: `waitUntilExit()` spins the main run
    /// loop, which stalls every other main-actor test for as long as the process runs.
    private func waitForExit(_ process: Process) async throws {
        while process.isRunning { try await Task.sleep(nanoseconds: 10_000_000) }
        process.waitUntilExit()
    }

    /// Runs the helper shell with a stand-in for /usr/bin/open that records its arguments.
    private func runHelper(pid: Int32, reopenLast: Bool, attempts: Int) async throws -> [String]? {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("Flayer-relaunch-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let output = folder.appendingPathComponent("opened.txt"), opener = folder.appendingPathComponent("open.sh")
        try "#!/bin/sh\nprintf '%s\\n' \"$@\" > '\(output.path)'\n".write(to: opener, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: opener.path)
        let helper = Process()
        helper.executableURL = URL(fileURLWithPath: "/bin/sh")
        helper.arguments = FlayerLanguageChoice.relaunchArguments(pid: pid, bundlePath: "/Applications/Flayer Test.app", reopenLast: reopenLast,
                                                                  opener: opener.path, attempts: attempts)
        let gate = Pipe()
        helper.standardInput = gate
        try helper.run()
        try gate.fileHandleForWriting.write(contentsOf: Data("go\n".utf8))
        try gate.fileHandleForWriting.close()
        try await waitForExit(helper)
        #expect(helper.terminationStatus == 0)
        guard let text = try? String(contentsOf: output, encoding: .utf8) else { return nil }
        return text.split(separator: "\n").map(String.init)
    }

    private func exitedPID() async throws -> Int32 {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/true")
        try process.run()
        try await waitForExit(process)
        return process.processIdentifier
    }

    /// `open -n` with /new: another running instance (/new, or single-instance off) must not take the
    /// open and drop its arguments, and the relaunched app must not forward itself to the lock owner.
    @Test func opensTheBundleOnceTheOldProcessHasExited() async throws {
        #expect(try await runHelper(pid: try await exitedPID(), reopenLast: false, attempts: 5) == ["-n", "/Applications/Flayer Test.app", "--args", "/new"])
        #expect(try await runHelper(pid: try await exitedPID(), reopenLast: true, attempts: 5)
                == ["-n", "/Applications/Flayer Test.app", "--args", "/new", "/autoplay"])
        let options = CLIParser.parse(arguments: ["/new", "/autoplay"])
        #expect(options.autoplayRequested, "the relaunched app reads /autoplay as play-last")
        #expect(options.newInstance && options.files.isEmpty)
    }

    /// Regression: the helper started before 正在播放，确定退出？, so a slow 退出 never reopened the app and
    /// a later quit after 取消 did. Started from applicationWillTerminate instead, a helper that failed to start
    /// still quit without reopening. It now starts before the quit and holds until the quit is final.
    @Test func theHelperReopensOnlyOnceTheQuitIsFinal() async throws {
        defer { FlayerLanguageChoice.cancelPendingRelaunch() }
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("Flayer-relaunch-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let output = folder.appendingPathComponent("opened.txt"), opener = folder.appendingPathComponent("open.sh")
        try "#!/bin/sh\nprintf '%s\\n' \"$@\" > '\(output.path)'\n".write(to: opener, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: opener.path)
        #expect(FlayerLanguageChoice.confirmPendingRelaunch() == nil, "nothing was asked for")

        // 取消: the helper exits without opening anything, and a later quit does not reopen the app.
        let cancelled = try #require(FlayerLanguageChoice.prepareRelaunch(reopenLast: true, pid: try await exitedPID(), opener: opener.path, attempts: 1))
        #expect(cancelled.isRunning, "it holds until the quit is final")
        FlayerLanguageChoice.cancelPendingRelaunch()
        try await waitForExit(cancelled)
        #expect(cancelled.terminationStatus == 0)
        #expect(FlayerLanguageChoice.confirmPendingRelaunch() == nil, "the quit was cancelled")
        #expect(!FileManager.default.fileExists(atPath: output.path))

        // A second request replaces the first helper, which then opens nothing.
        let replaced = try #require(FlayerLanguageChoice.prepareRelaunch(reopenLast: false, pid: try await exitedPID(), opener: opener.path, attempts: 1))
        let held = try #require(FlayerLanguageChoice.prepareRelaunch(reopenLast: true, pid: try await exitedPID(), opener: opener.path, attempts: 1))
        try await waitForExit(replaced)
        // A slow 退出 (longer than the helper's wait for the exit) still reopens the app once the quit is final.
        try await Task.sleep(nanoseconds: 600_000_000)
        #expect(held.isRunning && !FileManager.default.fileExists(atPath: output.path))
        #expect(FlayerLanguageChoice.confirmPendingRelaunch() === held)
        try await waitForExit(held)
        let opened = try String(contentsOf: output, encoding: .utf8).split(separator: "\n").map(String.init)
        #expect(opened.first == "-n" && Array(opened.suffix(3)) == ["--args", "/new", "/autoplay"])
        #expect(FlayerLanguageChoice.pendingRelaunch == nil)
        #expect(FlayerLanguageChoice.confirmPendingRelaunch() == nil, "one quit reopens once")

        // The real pid: the helper waits for this process to exit.
        try FileManager.default.removeItem(at: output)
        let waiting = try #require(FlayerLanguageChoice.prepareRelaunch(reopenLast: false, opener: opener.path))
        defer { waiting.terminate(); waiting.waitUntilExit() }
        #expect(waiting.arguments?.contains(String(ProcessInfo.processInfo.processIdentifier)) == true)
        #expect(FlayerLanguageChoice.confirmPendingRelaunch() === waiting)
        try await Task.sleep(nanoseconds: 400_000_000)
        #expect(waiting.isRunning, "it waits for this process to exit")
        #expect(!FileManager.default.fileExists(atPath: output.path))
    }

    /// A helper that cannot start leaves the app running, so the settings pane can ask for a manual reopen.
    @Test func aRelaunchWhoseHelperCannotStartDoesNotQuit() {
        #expect(!FlayerLanguageChoice.relaunch(reopenLast: false, shell: "/nonexistent/flayer-sh"))
        #expect(FlayerLanguageChoice.pendingRelaunch == nil)
    }

    /// Regression: the alert promised a page would continue from the current position; only local files resume.
    @Test func theRelaunchNoteOnlyPromisesResumeForLocalFiles() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("Flayer-relaunch-note-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let library = MediaLibrary(databaseURL: folder.appendingPathComponent("library.sqlite"))
        defer { library.close() }
        let page = MediaSource(url: try #require(URL(string: "https://www.youtube.com/watch?v=dQw4w9WgXcQ&t=42")), kind: .url)
        library.noteOpened(source: page)
        #expect(FlayerLanguageChoice.reopensAfterRelaunch(page, lastPlayed: library.recent(limit: 1).first?.url, persistHistory: true))

        let movie = MediaSource(url: folder.appendingPathComponent("01 Movie.mkv"))
        FlayerL10n.$override.withValue(.zhHans) {
            #expect(FlayerLanguageChoice.relaunchNote(hasMedia: false, reopening: nil) == nil)
            #expect(FlayerLanguageChoice.relaunchNote(hasMedia: true, reopening: nil) == "重新打开后不会自动继续正在播放的内容。")
            #expect(FlayerLanguageChoice.relaunchNote(hasMedia: true, reopening: movie)
                    == "正在播放的内容会在重新打开后从当前位置继续（需开启“记忆播放位置”）。")
            #expect(FlayerLanguageChoice.relaunchNote(hasMedia: true, reopening: page) == "正在播放的内容会在重新打开后重新载入，但不会从当前位置继续。")
        }
        FlayerL10n.$override.withValue(.en) {
            let note = FlayerLanguageChoice.relaunchNote(hasMedia: true, reopening: page) ?? ""
            #expect(note.contains("not from the current position"), "\(note)")
        }
    }

    /// Regression: a cancelled quit (正在播放，确定退出？ › 取消) still ran open after 30 s.
    @Test func opensNothingWhileTheOldProcessIsStillRunning() async throws {
        #expect(try await runHelper(pid: ProcessInfo.processInfo.processIdentifier, reopenLast: true, attempts: 2) == nil)
    }

    @Test func onlyHistoryThatRecordedTheCurrentItemReopensIt() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("Flayer-relaunch-library-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let movie = folder.appendingPathComponent("01 Movie.mkv"), other = folder.appendingPathComponent("02 Other.mkv")
        let library = MediaLibrary(databaseURL: folder.appendingPathComponent("library.sqlite"))
        defer { library.close() }
        library.noteOpened(source: MediaSource(url: movie))
        let last = library.recent(limit: 1).first?.url
        #expect(FlayerLanguageChoice.reopensAfterRelaunch(MediaSource(url: movie), lastPlayed: last, persistHistory: true))
        let unnormalized = URL(fileURLWithPath: folder.path + "/./01 Movie.mkv")
        #expect(FlayerLanguageChoice.reopensAfterRelaunch(MediaSource(url: unnormalized), lastPlayed: last, persistHistory: true))
        #expect(!FlayerLanguageChoice.reopensAfterRelaunch(MediaSource(url: movie), lastPlayed: last, persistHistory: false),
                "history off: the library's last item is an older one")
        #expect(!FlayerLanguageChoice.reopensAfterRelaunch(MediaSource(url: other), lastPlayed: last, persistHistory: true))
        #expect(!FlayerLanguageChoice.reopensAfterRelaunch(MediaSource(url: movie), lastPlayed: nil, persistHistory: true))
        // Links history never records (they may carry credentials) cannot come back through it.
        let link = try #require(URL(string: "https://media.example.invalid/stream.m3u8?token=x"))
        #expect(!FlayerLanguageChoice.reopensAfterRelaunch(MediaSource(url: link, kind: .url), lastPlayed: link, persistHistory: true))
    }
}
