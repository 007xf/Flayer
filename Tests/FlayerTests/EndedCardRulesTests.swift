import Foundation
import Testing
@testable import Flayer

@Suite("Countdown card: the title")
struct EndedCardRulesTests {
    @Test func anEpisodeOfASeriesSaysWhichOneComesNext() {
        #expect(EndedCardRules.title(left: 5, nextTitle: "时轨之门 第 6 集", vodEpisode: 6) == FL("\(5) 秒后播放下一集：第 \(6) 集")) // l10n-ignore
        #expect(EndedCardRules.title(left: 1, nextTitle: nil, vodEpisode: 12) == FL("\(1) 秒后播放下一集：第 \(12) 集"))
    }

    @Test func withoutAnEpisodeTheTitleIsTheOldOne() {
        #expect(EndedCardRules.title(left: 4, nextTitle: "星环战记", vodEpisode: nil) == FL("\(4) 秒后播放：\("星环战记")")) // l10n-ignore
        #expect(EndedCardRules.title(left: 4, nextTitle: nil, vodEpisode: nil) == FL("\(4) 秒后播放下一个"))
    }

    @Test func theTwoSentencesAreDifferent() {
        #expect(EndedCardRules.title(left: 5, nextTitle: "x", vodEpisode: 2) != EndedCardRules.title(left: 5, nextTitle: "x", vodEpisode: nil))
    }
}
