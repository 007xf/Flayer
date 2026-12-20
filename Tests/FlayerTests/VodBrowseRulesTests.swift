import Foundation
import Testing
@testable import Flayer

@Suite("VOD 0.7: browse selection, page identity and recovery")
@MainActor struct VodBrowseRulesTests {
    private func source(_ name: String) -> VodSource {
        VodSource(name: name, baseURL: URL(string: "https://\(name).example.invalid")!)
    }

    @Test func categoriesHaveTwoLevelsOneCheckedPathAndReachableOrphans() throws {
        let categories: [VodSourceCategory] = [
            .init(id: 2, parentID: 1, name: "B"), .init(id: 1, parentID: nil, name: "A"),
            .init(id: 4, parentID: 9, name: "D"), .init(id: 3, parentID: 1, name: "C"),
            .init(id: 2, parentID: 4, name: "duplicate"),
        ]
        let menu = VodBrowseRules.categoryMenu(categories, selected: 3)
        #expect(menu.count == 2 && menu.first?.first?.value == .category(nil))
        let rows = try #require(menu.last)
        #expect(rows.map(\.title) == ["A", "D"])
        let first = try #require(rows.first)
        #expect(first.checked && first.children.map(\.value) == [.category(1), .category(2), .category(3)])
        #expect(first.children.map(\.checked) == [false, false, true])
        #expect(first.children.first?.title == FL("全部“\(verbatim: first.title)”"))
        #expect(VodBrowseRules.categoryMenu(categories, selected: 1).last?.first?.children.first?.checked == true)
        #expect(VodBrowseRules.categoryMenu([], selected: nil).first?.first?.checked == true)
        let cycle: [VodSourceCategory] = [.init(id: 1, parentID: 2, name: "A"), .init(id: 2, parentID: 1, name: "B")]
        #expect(VodBrowseRules.categoryMenu(cycle, selected: nil).last?.count == 2)
    }

    @Test func thirtyYearsAndASelectedCustomYear() throws {
        let menu = VodBrowseRules.yearMenu(current: 2026, selected: 1996)
        #expect(menu.count == 3 && menu.first?.first?.value == .year(nil))
        let years = try #require(menu.first { $0.count == 30 })
        #expect(years.map(\.value) == (0..<30).map { VodBrowseChoice.year(2026 - $0) })
        #expect(menu.last?.first?.value == .year(1996) && menu.last?.first?.checked == true)
        #expect(menu.last?.last?.value == .customYear)
        let recent = VodBrowseRules.yearMenu(current: 2026, selected: 2020).flatMap { $0 }
        #expect(recent.filter(\.checked).map(\.value) == [.year(2020)])
        for invalid in ["1899", "2101", "abcd", "02000", "+199", ""] { #expect(VodBrowseRules.year(invalid) == nil) }
        #expect(VodBrowseRules.year(" 1900 ") == 1900 && VodBrowseRules.year("2100") == 2100)
    }

    @Test func yearMenuUsesGregorianYearsRatherThanTheBuddhistOrJapaneseYear() throws {
        let now = Date(timeIntervalSince1970: 1_797_206_400)
        let year = VodBrowseRules.currentYear(now: now)
        #expect(year == 2026)
        #expect(Calendar(identifier: .buddhist).component(.year, from: now) != year)
        #expect(Calendar(identifier: .japanese).component(.year, from: now) != year)
        let years = try #require(VodBrowseRules.yearMenu(current: year, selected: nil).first { $0.count == 30 })
        #expect(years.first?.value == .year(2026) && years.last?.value == .year(1997))
    }

    @Test(arguments: [FlayerL10n.Language.zhHans, .de, .ru])
    func cooldownUsesTheInterfaceLanguage(_ language: FlayerL10n.Language) throws {
        try FlayerL10n.$override.withValue(language) {
            let now = Date(timeIntervalSince1970: 1_797_206_400)
            let formatter = RelativeDateTimeFormatter()
            formatter.locale = Locale(identifier: language.rawValue)
            formatter.unitsStyle = .full
            formatter.dateTimeStyle = .numeric
            let expected = formatter.localizedString(from: DateComponents(hour: 3))
            #expect(VodBrowseRules.duration(until: now.addingTimeInterval(10_800), now: now) == expected)
        }
    }

    @Test func genresAreDeduplicatedPerTitleRankedAndBounded() {
        var items = (0..<26).map { VodCMSItem(vodID: String($0), name: "晴空物语", typeName: "tag-\($0)") } // l10n-ignore
        items[0].genres = "tag-0|tag-0|tag-0|tag-0"
        items[1].genres = "tag-25/tag-24"
        items[2].genres = "tag-25"
        let tags = VodBrowseRules.genres(from: items)
        #expect(tags.count == 20 && Set(tags).count == 20)
        #expect(Array(tags.prefix(3)) == ["tag-25", "tag-24", "tag-0"])
        let menu = VodBrowseRules.genreMenu(tags, selected: "tag-24").flatMap { $0 }
        #expect(menu.filter(\.checked).map(\.value) == [.genre("tag-24")])
        let empty = VodBrowseRules.genreMenu([], selected: nil).flatMap { $0 }
        #expect(empty.count == 1 && empty.first?.enabled == false)
    }

    @Test func filterTitlesAndResetKeepTheSourceOnly() {
        let a = source("a")
        let bare = VodBrowseSelection(sourceID: a.id)
        #expect(!VodBrowseRules.isFiltered(bare))
        var selection = bare
        for change in [VodBrowseChoice.category(12), .genre("A"), .year(2024)] {
            #expect(VodBrowseRules.isFiltered(VodBrowseRules.selecting(change, in: bare)))
            selection = VodBrowseRules.selecting(change, in: selection)
        }
        let rows: [VodSourceCategory] = [.init(id: 1, parentID: nil, name: "X"), .init(id: 12, parentID: 1, name: "Y")]
        var d = VodBrowseData(sources: VodBrowseRules.sources([a]), selection: selection)
        #expect(VodBrowseRules.buttonTitles(d).category == FL("正在载入分类…"))
        d.categories = .loaded(rows)
        let titles = VodBrowseRules.buttonTitles(d)
        #expect(titles.source == a.name && titles.category == "X › Y" && titles.genre == "A")
        #expect(titles.year.contains("2024"))
        #expect(VodBrowseRules.selecting(.source(a.id), in: selection) == selection)
        let b = source("b")
        #expect(VodBrowseRules.selecting(.source(b.id), in: selection) == VodBrowseSelection(sourceID: b.id))
        #expect(VodBrowseRules.summary(total: 0) == nil)
        #expect(VodBrowseRules.summary(total: 1) == FL("共 1 部"))
        #expect(VodBrowseRules.summary(total: 6) == FL("共 \(6) 部"))
    }

    @Test func theMenuReadsOnlyTheStoresEligibleSourcesInPriorityOrder() throws {
        let folder = try ArtworkTestSupport.scratchFolder("vod-source-list")
        defer { try? FileManager.default.removeItem(at: folder) }
        let prefs = FlayerPreferencesStore(fileURL: folder.appendingPathComponent("prefs.json"))
        var p = FlayerPreferences()
        p.vodEnabled = true
        p.setVodOptIn(.categoryBrowse, to: true)
        p.setVodOptIn(.sourceHealth, to: true)
        let a = source("a"), b = source("b"), paused = source("pause")
        var disabled = source("off"), hidden = source("hidden")
        disabled.enabled = false
        hidden.adult = true
        p.vodSources = [b, disabled, hidden, paused, a]
        var health = VodSourceHealth()
        let now = Date()
        for _ in 0..<3 { health.record(.timeout, at: now) }
        #expect(health.retryAt != nil)
        p.vodSupply.health[paused.id] = health
        prefs.value = p
        let store = VodStore(preferences: { prefs }, library: MediaLibrary(databaseURL: folder.appendingPathComponent("library.sqlite")),
                             automaticSourceMaintenance: false)
        let visible = VodBrowseRules.sources(store.enabledSources)
        #expect(visible.map(\.id) == [b.id, a.id])
    }

    @Test func failureMappingCoversAllSupplyAndClientErrors() {
        let all: [VodSupplyError] = [.disabled, .invalidConfig, .invalidAddress, .tooLarge, .invalidOptions, .unknownSource,
                                     .unknownFeed, .duplicateFeed, .busy, .stale, .tooManySources, .cooldown, .storage]
        #expect(all.count == 13)
        let retry = Date(timeIntervalSince1970: 3600)
        for error in all {
            let result = VodBrowseRules.failure(for: error, retryAt: retry, replacement: "B")
            switch error {
            case .disabled, .invalidOptions: #expect(result == nil)
            case .cooldown: #expect(result == .cooldown(retryAt: retry))
            case .unknownSource: #expect(result == .sourceReplaced("B"))
            case .invalidConfig, .invalidAddress, .tooLarge, .unknownFeed, .duplicateFeed,
                 .busy, .stale, .tooManySources, .storage:
                #expect(result == .network(FL("影视源暂时无法访问")))
            }
            #expect(VodBrowseRules.shouldRetry(error) == (error == .stale || error == .busy))
        }
        let clients: [VodClientError] = [.timeout, .unreachable, .redirectRefused, .tooLarge, .httpStatus(502),
                                         .unsupportedXML, .unsupportedEndpoint, .invalidJSON]
        #expect(clients.count == 8)
        for error in clients {
            let message = error.errorDescription ?? ""
            #expect(!message.isEmpty)
            #expect(VodBrowseRules.failure(for: error) == .network(message))
            #expect(VodBrowseRules.failure(for: error, hasTitles: true) == .moreFailed(message))
            #expect(!VodBrowseRules.shouldRetry(error))
        }
        #expect(VodBrowseRules.failure(for: CancellationError()) == nil)
        #expect(VodBrowseRules.duration(until: nil, now: retry) == nil)
        #expect(VodBrowseRules.duration(until: retry.addingTimeInterval(3600), now: retry) != nil)
    }

    @Test func staleResponsesCannotPublishAndMorePreservesRowsOnlyWithinTheSameScope() {
        let a = source("a")
        let scope = VodBrowseScope(selection: .init(sourceID: a.id), sources: [a], options: .init(), availability: .init(), networkRevision: 0)
        let first = VodBrowseRequestKey(scope: scope, serial: 1)
        let next = VodBrowseRequestKey(scope: scope, serial: 2)
        var state = VodBrowseState()
        state.begin(first, more: false, reloadCategories: false, replacement: nil)
        let page = VodCMSPage(page: 1, pageCount: 2, limit: 1, total: 2,
                              items: [VodCMSItem(vodID: "a", name: "雾港的回声")]) // l10n-ignore
        let late = state.publish(page, for: first, current: next)
        #expect(!late && state.data.titles.isEmpty)
        let accepted = state.publish(page, for: first, current: first)
        #expect(accepted && state.data.titles.count == 1 && state.data.page == 1)
        state.begin(next, more: true, reloadCategories: false, replacement: nil)
        #expect(state.data.phase == .loadingMore && state.data.titles.count == 1)
        #expect(VodBrowseRules.content(state.data) == .grid)
        state.data.failure = .moreFailed("offline")
        #expect(VodBrowseRules.content(state.data) == .grid)
        var changed = next
        changed.scope.options.hideAdult.toggle()
        state.begin(changed, more: true, reloadCategories: false, replacement: nil)
        #expect(state.data.titles.isEmpty && state.pages.isEmpty && state.data.categories == .loading)
        let stale = state.publish(page, for: next, current: changed)
        #expect(!stale && state.data.titles.isEmpty)
        state.data.phase = .skeleton
        #expect(VodBrowseRules.content(state.data) == .skeleton)
        state.data.phase = .ready
        #expect(VodBrowseRules.content(state.data) == .empty)
        state.data.failure = .network("offline")
        #expect(VodBrowseRules.content(state.data) == .error)
        state.data.failure = .cooldown(retryAt: nil)
        #expect(VodBrowseRules.content(state.data) == .cooldown)
    }

    @Test func failedOrLoadingCategoriesNeverClearSelectedCategory() {
        #expect(!VodBrowseRules.shouldClearCategory(7, categories: .loading))
        #expect(!VodBrowseRules.shouldClearCategory(7, categories: .failed("offline")))
        #expect(!VodBrowseRules.shouldClearCategory(nil, categories: .loaded([])))
        let other = VodSourceCategory(id: 3, parentID: nil, name: "剧集") // l10n-ignore
        let match = VodSourceCategory(id: 7, parentID: nil, name: "动画") // l10n-ignore
        #expect(VodBrowseRules.shouldClearCategory(7, categories: .loaded([other])))
        #expect(!VodBrowseRules.shouldClearCategory(7, categories: .loaded([other, match])))
    }
}
