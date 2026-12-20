import Foundation
import Testing
@testable import Flayer

@Suite("VOD 0.7: calendar and popular shelves")
@MainActor struct VodChartsRulesTests {
    private let now = Date(timeIntervalSince1970: 1_797_206_400)
    private var entry: VodChartEntry {
        VodChartEntry(id: 17, title: "星环战记", originalTitle: "星环战记", year: 2023, weekday: 3) // l10n-ignore
    }

    @Test func calendarStartsOnMondayAndWrapsSunday() {
        let short = ["Sun", "Mon", "Tue", "Wed", "Thu", "Fri", "Sat"]
        let full = ["Sunday", "Monday", "Tuesday", "Wednesday", "Thursday", "Friday", "Saturday"]
        let items = VodChartsRules.weekdayItems(today: 3, symbols: short, fullNames: full)
        #expect(items.map(\.value) == [1, 2, 3, 4, 5, 6, 7])
        #expect(items.map(\.title) == ["Mon", "Tue", FL("今天"), "Thu", "Fri", "Sat", "Sun"])
        #expect(items[2].accessibilityLabel?.contains("Wednesday") == true)
        #expect(items[6].accessibilityLabel == "Sunday")
        #expect(VodChartsRules.weekdayItems(today: 7, symbols: short)[6].title == FL("今天"))
    }

    @Test func originalNamesAreOnlyShownOnceAndRanksComeFromTheProvider() {
        var e = entry
        #expect(VodChartsRules.caption(entry: e) == "2023")
        #expect(VodChartsRules.card(from: e, kind: .popular).rankChip == nil)
        e.score = 8.25
        e.rank = 12
        let card = VodChartsRules.card(from: e, kind: .popular)
        #expect(card.caption?.contains("2023") == true)
        #expect(card.rankChip == FL("第 \(12) 名"))
        #expect(card.spokenValue.contains(FL("第 \(12) 名")))
        #expect(VodChartsRules.card(from: e, kind: .calendar).rankChip == nil)
        let different = VodChartEntry(id: 2, title: "晴空物语", originalTitle: "晴空物语 第二季", year: nil, weekday: nil) // l10n-ignore
        #expect(VodChartsRules.caption(entry: different) == different.originalTitle)
        let empty = VodChartEntry(id: 1, title: entry.title, originalTitle: "", year: nil, weekday: nil)
        #expect(VodChartsRules.caption(entry: empty) == nil)
    }

    @Test func noticesKeepFailureCacheAndExpiryDistinct() {
        let date = now.addingTimeInterval(-3600)
        let formatter = RelativeDateTimeFormatter()
        formatter.locale = FlayerL10n.locale
        let relative = formatter.localizedString(for: date, relativeTo: now)
        #expect(VodChartsRules.notice(.unavailable, now: now) == FL("无法载入今日放送与热门。Bangumi 暂时无法访问。"))
        #expect(VodChartsRules.notice(.entryExpired, now: now) == FL("榜单已更新，请重新选择。"))
        #expect(VodChartsRules.notice(.staleCache(fetchedAt: date), now: now) == FL("无法刷新，显示的是 \(verbatim: relative)的结果。"))
    }

    @Test(arguments: [FlayerL10n.Language.zhHans, .de, .ru])
    func weekdaysCacheAgeAndScoreFollowTheInterfaceLanguage(_ language: FlayerL10n.Language) {
        FlayerL10n.$override.withValue(language) {
            let locale = Locale(identifier: language.rawValue)
            var calendar = Calendar(identifier: .gregorian)
            calendar.locale = locale
            let items = VodChartsRules.weekdayItems(today: 3)
            #expect(items.map(\.value) == Array(1...7))
            for (offset, item) in items.enumerated() {
                let index = (offset + 1) % 7
                let full = calendar.weekdaySymbols[index]
                #expect(item.title == (index == 3 ? FL("今天") : calendar.shortWeekdaySymbols[index]))
                #expect(item.accessibilityLabel == (index == 3 ? FL("今天") + ", " + full : full))
            }

            let relative = RelativeDateTimeFormatter()
            relative.locale = locale
            let fetched = now.addingTimeInterval(-7_200)
            let expectedTime = relative.localizedString(for: fetched, relativeTo: now)
            #expect(VodChartsRules.notice(.staleCache(fetchedAt: fetched), now: now)
                    == FL("无法刷新，显示的是 \(verbatim: expectedTime)的结果。"))

            var scored = entry
            scored.score = 8.5
            let decimal = language == .zhHans ? "8.5" : "8,5"
            #expect(VodChartsRules.caption(entry: scored) == "2023 · " + FL("评分 \(verbatim: decimal)"))
        }
    }

    @Test func staleCacheNoticeFitsRelativeTimesInAllNineLanguages() {
        let intervals: [TimeInterval] = [-7_200, -86_400, -2_592_000]
        for language in FlayerL10n.Language.allCases {
            FlayerL10n.$override.withValue(language) {
                let relative = RelativeDateTimeFormatter()
                relative.locale = FlayerL10n.locale
                for interval in intervals {
                    let fetched = now.addingTimeInterval(interval)
                    let timeText = relative.localizedString(for: fetched, relativeTo: now)
                    let notice = VodChartsRules.notice(.staleCache(fetchedAt: fetched), now: now)
                    #expect(notice.contains(timeText), "\(language.rawValue): missing relative time '\(timeText)' in '\(notice)'")
                    if language == .de {
                        #expect(notice.contains("Stand der Ergebnisse: \(timeText)"), "de: \(notice)")
                        #expect(!notice.contains("von vor ") && !notice.contains("von gestern"), "de: \(notice)")
                    }
                    if language == .fr {
                        #expect(!notice.contains("de il y a ") && !notice.contains("de hier"), "fr: \(notice)")
                    }
                    if language == .ptBR {
                        #expect(!notice.contains("de há "), "pt-BR: \(notice)")
                    }
                    if language == .es {
                        #expect(!notice.contains("de el "), "es: \(notice)")
                    }
                }
            }
        }
    }

    @Test func chartsRequireSearchAndAUsableSourceAndRespectExistingResults() {
        var page = VodPageData(enabledSourceCount: 1)
        #expect(!VodChartsRules.showsCharts(page))
        page.availability.charts = true
        #expect(VodChartsRules.showsCharts(page))
        page.enabledSourceCount = 0
        #expect(!VodChartsRules.showsCharts(page))
        page.configuredSourceCount = 2
        #expect(!VodChartsRules.showsCharts(page))
        page.enabledSourceCount = 1
        page.phase = .searching
        #expect(!VodChartsRules.showsCharts(page))
        page.results = [VodTitle(id: "m", titleKey: "k", title: entry.title, year: 2023, offers: [])]
        page.phase = .loaded
        #expect(!VodChartsRules.showsCharts(page))
        page.showsChartsOverResults = true
        #expect(VodChartsRules.showsCharts(page))
        page.mode = .browse
        #expect(!VodChartsRules.showsCharts(page))
    }

    @Test func lateAndOutOfOrderRepliesNeverReplaceTheSelectedWeekday() {
        let first = VodChartsRequest(weekday: 3)
        let second = first.next(.weekday, day: 6)
        let newest = second.next(.weekday, day: 3)
        var state = VodChartsState(today: 3)
        let page = VodChartPage(entries: [entry], fetchedAt: now)
        state.begin(first)
        state.begin(second)
        state.begin(newest)
        state.publish(calendar: page, popular: page, for: first, current: newest)
        state.failed(second, current: newest)
        #expect(!state.data.hasPages && state.data.failure == nil && state.data.weekday == 3)
        state.publish(calendar: page, popular: page, for: newest, current: newest)
        #expect(state.data.hasPages && state.data.phase == .ready)
    }

    @Test func refreshingKeepsBothShelvesAndOpensTheRightEntryEvenWithMatchingIDs() throws {
        var state = VodChartsState(today: 3)
        let initial = VodChartsRequest(weekday: 3)
        state.begin(initial)
        state.failed(initial, current: initial)
        #expect(state.data.failure == .unavailable && !state.data.hasPages)
        let daily = VodChartPage(entries: [entry], fetchedAt: now)
        var popularEntry = entry
        popularEntry.rank = 4
        let timestamp = now.addingTimeInterval(-100)
        let hot = VodChartPage(entries: [popularEntry], fetchedAt: timestamp)
        state.publish(calendar: daily, popular: hot, for: initial, current: initial)
        let a = try #require(state.data.calendar?.first)
        let b = try #require(state.data.popular?.first)
        #expect(state.entry(for: a) == entry)
        #expect(state.entry(for: b) == popularEntry)
        let refresh = initial.next(.refresh)
        state.begin(refresh)
        #expect(state.data.hasPages && state.data.phase == .refreshing)
        state.failed(refresh, current: refresh)
        #expect(state.data.failure == .staleCache(fetchedAt: timestamp))
        #expect(state.data.calendar == [a] && state.data.popular == [b])
        let expired = refresh.next(.expired)
        state.begin(expired)
        let empty = VodChartPage(entries: [], fetchedAt: now)
        state.publish(calendar: empty, popular: empty, for: expired, current: expired)
        #expect(state.data.failure == .entryExpired && state.entry(for: b) == nil)
        #expect(state.data.hasPages && state.data.calendar == [] && state.data.popular == [])
    }
}
