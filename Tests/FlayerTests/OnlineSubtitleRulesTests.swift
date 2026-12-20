import Foundation
import Testing
@testable import Flayer

/// The pure rules of the online subtitle panel: scripts, names, empty-result and network texts, the remembered script.
@Suite("Online subtitle rules")
@MainActor struct OnlineSubtitleRulesTests {
    private func inChinese<T>(_ body: () throws -> T) rethrows -> T { try FlayerL10n.$override.withValue(.zhHans, operation: body) }

    @Test func eachScriptAsksForItsOwnLanguageCodes() {
        #expect(OnlineSubtitleRules.codes(.simplified) == ["zh-Hans"])
        #expect(OnlineSubtitleRules.codes(.traditional) == ["zh-Hant"])
        #expect(OnlineSubtitleRules.codes(.both) == ["zh"])
        #expect(OnlineSubtitleRules.codes(.all).isEmpty)
        #expect(OnlineSubtitleScript.allCases.count == 4)
    }

    @Test func theScriptItemsAreTheFourChoicesInOrder() {
        inChinese {
            #expect(OnlineSubtitleRules.scriptItems.map(\.0) == [.simplified, .traditional, .both, .all])
            #expect(OnlineSubtitleRules.scriptItems.map(\.1) == ["简体", "繁体", "简繁", "全部语言"])
            #expect(OnlineSubtitleScript.allCases.map(OnlineSubtitleRules.spokenName) == ["简体中文", "繁体中文", "简体和繁体中文", "全部语言"])
        }
    }

    @Test func languageNamesNameTheScriptsAndFallBackToTheCode() {
        inChinese {
            let english = Locale(identifier: "en")
            #expect(OnlineSubtitleRules.languageName("zh-cn", locale: english) == "简体中文")
            #expect(OnlineSubtitleRules.languageName("zh-CN", locale: english) == "简体中文")
            #expect(OnlineSubtitleRules.languageName("zh-tw", locale: english) == "繁体中文")
            #expect(OnlineSubtitleRules.languageName("zh", locale: english) == "中文")
            #expect(OnlineSubtitleRules.languageName("en", locale: english) == "English")
            #expect(OnlineSubtitleRules.languageName("fr", locale: english) == "French")
            // A code the system does not know is shown as it is, never as an empty name.
            #expect(!OnlineSubtitleRules.languageName("!!", locale: english).isEmpty)
            #expect(OnlineSubtitleRules.languageName("", locale: english) == "")
        }
    }

    @Test func eachScriptHasItsOwnEmptyResultText() {
        inChinese {
            #expect(OnlineSubtitleRules.emptyMessage(.simplified) == "没有找到简体中文字幕。可以改选“简繁”或“全部语言”再搜索。")
            #expect(OnlineSubtitleRules.emptyMessage(.traditional) == "没有找到繁体中文字幕。可以改选“简繁”或“全部语言”再搜索。")
            #expect(OnlineSubtitleRules.emptyMessage(.both) == "没有找到中文字幕。可以改选“全部语言”再搜索。")
            #expect(OnlineSubtitleRules.emptyMessage(.all) == "没有找到匹配的字幕")
        }
    }

    @Test func networkErrorsGetPlainTextAndOthersKeepTheirOwn() {
        inChinese {
            for code in [URLError.Code.notConnectedToInternet, .networkConnectionLost, .cannotConnectToHost, .dataNotAllowed] {
                #expect(OnlineSubtitleRules.networkMessage(URLError(code)) == "当前无法连接网络。")
            }
            #expect(OnlineSubtitleRules.networkMessage(URLError(.timedOut)) == "连接 OpenSubtitles 超时，请稍后重试。")
            #expect(OnlineSubtitleRules.networkMessage(URLError(.badURL)) == nil)
            #expect(OnlineSubtitleRules.networkMessage(CocoaError(.fileNoSuchFile)) == nil)
            #expect(OnlineSubtitleRules.networkMessage(OpenSubtitlesRESTError.rateLimited) == nil)
            #expect(OnlineSubtitleRules.failureReason(URLError(.notConnectedToInternet)) == "当前无法连接网络。")
            #expect(OnlineSubtitleRules.failureReason(OpenSubtitlesRESTError.network) == OpenSubtitlesRESTError.network.localizedDescription)
        }
    }

    @Test func aNetworkFailureShowsThePlainTextAfterThePrefix() async {
        let state = OnlineSubtitleState(defaults: nil)
        let target = OnlineSubtitleState.Target(url: URL(fileURLWithPath: "/fixture/星环战记 第 12 集.mkv"), generation: 1, cacheGeneration: nil)  // l10n-ignore
        let task = state.search(for: target, current: { target }, using: { _, _ in throw URLError(.notConnectedToInternet) })
        await task.value
        #expect(state.message == FL("搜索失败：\(FL("当前无法连接网络。"))"))
        #expect(!(state.message ?? "").contains("NSURLError"))
    }

    @Test func theScriptDefaultsToSimplifiedAndTraditionalAndRoundTripsThroughTheDefaults() throws {
        let defaults = TemporaryDefaults.make()
        #expect(OnlineSubtitleRules.defaultScript == .both)
        let first = OnlineSubtitleState(defaults: defaults)
        #expect(first.script == .both)
        #expect(defaults.string(forKey: OnlineSubtitleRules.scriptDefaultsKey) == nil)
        first.script = .traditional
        #expect(defaults.string(forKey: OnlineSubtitleRules.scriptDefaultsKey) == "traditional")
        #expect(OnlineSubtitleState(defaults: defaults).script == .traditional)
        defaults.set("nonsense", forKey: OnlineSubtitleRules.scriptDefaultsKey)
        #expect(OnlineSubtitleState(defaults: defaults).script == .both)
    }

    @Test func aSnapshotNeverTouchesTheDefaults() throws {
        let defaults = TemporaryDefaults.make()
        let state = OnlineSubtitleState(snapshot: .init(hasKey: true, script: .all, hasToken: true), defaults: defaults)
        #expect(state.script == .all && state.hasToken && state.hasKey)
        state.script = .simplified
        #expect(defaults.string(forKey: OnlineSubtitleRules.scriptDefaultsKey) == nil)
    }

    @Test func theSameNameSubtitleSentenceIsInAllNineTables() throws {
        let key = "与视频同名、放在同一文件夹里的字幕文件总会自动载入。"
        for code in ["en", "zh-Hant", "ja", "ko", "es", "fr", "de", "pt-BR", "ru"] {
            let url = FlayerLocalizationTests.root.appendingPathComponent("Sources/Flayer/Resources/Localization/\(code).json")
            let root = try #require(try JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
            let strings = try #require(root["strings"] as? [String: String])
            #expect(strings[key] != nil, "\(code) lacks the same-name subtitle sentence")
        }
    }
}
