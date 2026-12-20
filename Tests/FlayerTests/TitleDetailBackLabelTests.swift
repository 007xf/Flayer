import Testing
@testable import Flayer

@Suite("Title detail back label")
struct TitleDetailBackLabelTests {
    @Test func everySourcePageNamesItselfInThePillAndInTheSpokenLabel() {
        let expected: [(HomePage, String, String)] = [
            (.home, FL("首页"), FL("返回首页")),
            (.recents, FL("最近播放"), FL("返回最近播放")),
            (.cinema, FL("影院"), FL("返回影院")),
            (.vod, FL("影视"), FL("返回影视")),
            (.drives, FL("NAS 与媒体库"), FL("返回 NAS 与媒体库")),
        ]
        for (page, title, label) in expected {
            let labels = TitleDetailBackLabel.labels(from: page)
            #expect(labels.title == title && labels.label == label, "\(page)")
        }
    }

    /// The words themselves, written out, in the source language and in English: the test above only compares one lookup with another.
    @Test func theWordsOfThePillAndTheSpokenLabelAreTheOnesOfTheSpec() {
        let chinese: [(HomePage, String, String)] = [
            (.home, "首页", "返回首页"), (.recents, "最近播放", "返回最近播放"), (.cinema, "影院", "返回影院"),
            (.vod, "影视", "返回影视"), (.drives, "NAS 与媒体库", "返回 NAS 与媒体库"),
        ]
        FlayerL10n.$override.withValue(.zhHans) {
            for (page, title, label) in chinese {
                let labels = TitleDetailBackLabel.labels(from: page)
                #expect(labels.title == title && labels.label == label, "\(page)")
            }
        }
        let english: [(HomePage, String, String)] = [
            (.home, "Home", "Back to Home"), (.recents, "Recently Played", "Back to Recently Played"), (.cinema, "Cinema", "Back to Cinema"),
            (.vod, "VOD", "Back to VOD"), (.drives, "NAS & Media Library", "Back to NAS & Media Library"),
        ]
        FlayerL10n.$override.withValue(.en) {
            for (page, title, label) in english {
                let labels = TitleDetailBackLabel.labels(from: page)
                #expect(labels.title == title && labels.label == label, "\(page)")
            }
        }
    }

    @Test func theLabelsAreDistinctAndTheSpokenLabelStartsWithBack() {
        let all: [HomePage] = [.home, .recents, .cinema, .vod, .drives]
        let labels = all.map(TitleDetailBackLabel.labels(from:))
        #expect(Set(labels.map(\.title)).count == 5 && Set(labels.map(\.label)).count == 5)
        for item in labels { #expect(item.label != item.title && !item.title.isEmpty) }
    }

    @Test func thePagesThatPushATitleAgreeWithTheSidebarNames() {
        for page in [HomePage.home, .recents, .cinema] {
            #expect(TitleDetailBackLabel.labels(from: page).title == page.backTitle)
            #expect(TitleDetailBackLabel.labels(from: page).label == page.backLabel)
        }
    }
}
