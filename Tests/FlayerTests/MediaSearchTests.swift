import Foundation
import Testing
@testable import Flayer

@Suite("Unified media search")
struct MediaSearchTests {
    @Test func parseQuerySeparatesEmptyMediaAndCommandModes() {
        #expect(MediaSearchRules.parseQuery("") == .empty)
        #expect(MediaSearchRules.parseQuery("   \t\n ") == .empty)
        #expect(MediaSearchRules.parseQuery("时轨之门") == .media("时轨之门"))
        #expect(MediaSearchRules.parseQuery("  星环战记 2024  ") == .media("星环战记 2024"))
        #expect(MediaSearchRules.parseQuery(">") == .command(""))
        #expect(MediaSearchRules.parseQuery("> 截图") == .command("截图"))
        #expect(MediaSearchRules.parseQuery("＞ 打开文件") == .command("打开文件"))
    }

    @Test func matchScoreSupportsDirectPinyinInitialsAndMetadataRanking() throws {
        let prefix = try #require(MediaSearchRules.matchScore(query: "时轨", title: "时轨之门", extraFields: ["2011", "动漫"]))
        let substring = try #require(MediaSearchRules.matchScore(query: "之门", title: "时轨之门", extraFields: ["2011", "动漫"]))
        let initials = try #require(MediaSearchRules.matchScore(query: "sgzm", title: "时轨之门", extraFields: ["2011", "动漫"]))
        let pinyin = try #require(MediaSearchRules.matchScore(query: "shigui", title: "时轨之门", extraFields: ["2011", "动漫"]))
        let metadata = try #require(MediaSearchRules.matchScore(query: "2011", title: "时轨之门", extraFields: ["2011", "动漫"]))

        #expect(prefix > substring)
        #expect(substring > initials)
        #expect(initials > metadata)
        #expect(pinyin > metadata)

        #expect(MediaSearchRules.matchScore(query: "时轨 2011", title: "时轨之门", extraFields: ["2011", "动漫"]) != nil)
        #expect(MediaSearchRules.matchScore(query: "时轨 2099", title: "时轨之门", extraFields: ["2011", "动漫"]) == nil)
        #expect(MediaSearchRules.matchScore(query: "雾港", title: "时轨之门", extraFields: ["2011"]) == nil)
    }

    @Test func returnActionRoutesOnlineSearchOnlyWhenOptedInAndUnnavigated() {
        // Opted-in VOD, fresh query, user has not arrow-navigated -> Return triggers online search.
        #expect(
            MediaSearchRules.returnAction(
                query: .media("时轨之门"), navigated: false, hasSelection: true,
                vodCanSearch: true, lastOnlineQuery: ""
            ) == .searchOnline("时轨之门")
        )
        // Once user arrow-navigates to a local row -> Return opens that selected row.
        #expect(
            MediaSearchRules.returnAction(
                query: .media("时轨之门"), navigated: true, hasSelection: true,
                vodCanSearch: true, lastOnlineQuery: ""
            ) == .activateSelected
        )
        // Once online search has already run for this exact query -> Return activates selected row.
        #expect(
            MediaSearchRules.returnAction(
                query: .media("时轨之门"), navigated: false, hasSelection: true,
                vodCanSearch: true, lastOnlineQuery: "时轨之门"
            ) == .activateSelected
        )
        // When VOD is off or has no enabled sources -> Return activates local selection directly.
        #expect(
            MediaSearchRules.returnAction(
                query: .media("时轨之门"), navigated: false, hasSelection: true,
                vodCanSearch: false, lastOnlineQuery: ""
            ) == .activateSelected
        )
        // In command mode or empty query -> never triggers online VOD search.
        #expect(
            MediaSearchRules.returnAction(
                query: .command("截图"), navigated: false, hasSelection: true,
                vodCanSearch: true, lastOnlineQuery: ""
            ) == .activateSelected
        )
        #expect(
            MediaSearchRules.returnAction(
                query: .empty, navigated: false, hasSelection: false,
                vodCanSearch: true, lastOnlineQuery: ""
            ) == .none
        )
    }

    @MainActor @Test func overlayNameIdentifiesMediaSearch() {
        #expect(FlayerUITestSupport.overlayName(.mediaSearch) == "mediaSearch")
    }
}
