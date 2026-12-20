import Foundation
import Testing
@testable import Flayer

@Suite("Speed menu: the series' own speed")
struct SpeedMenuRulesTests {
    private func rows(current: Double, stored: Double?) -> (rememberTitle: String, remembered: Bool, canRestore: Bool) {
        SpeedMenuRules.memoryRows(VodRateMemoryState(current: current, stored: stored, titleKey: "k"))
    }

    @Test func theRememberRowNamesTheSpeedNow() {
        #expect(rows(current: 1.5, stored: nil).rememberTitle == FL("本剧记住 \(FlayerFormat.rate(1.5))"))
        #expect(rows(current: 2, stored: nil).rememberTitle == FL("本剧记住 \(FlayerFormat.rate(2))"))
    }

    @Test func rememberedAndRestorableInTheFourCombinations() {
        let neither = rows(current: 1, stored: nil)
        #expect(!neither.remembered && !neither.canRestore, "1× and nothing remembered: nothing to restore")
        let fasterNotRemembered = rows(current: 1.5, stored: nil)
        #expect(!fasterNotRemembered.remembered && fasterNotRemembered.canRestore)
        let rememberedSame = rows(current: 1.5, stored: 1.5)
        #expect(rememberedSame.remembered && rememberedSame.canRestore)
        let rememberedOther = rows(current: 1, stored: 1.5)
        #expect(!rememberedOther.remembered && rememberedOther.canRestore, "the series remembers another speed")
        let rememberedOne = rows(current: 1, stored: 1)
        #expect(rememberedOne.remembered && rememberedOne.canRestore, "a stored 1× is still something to forget")
    }

    @Test func speedsAreComparedWithATolerance() {
        #expect(rows(current: 1.5, stored: 1.5004).remembered)
        #expect(!rows(current: 1.5, stored: 1.502).remembered)
        #expect(!rows(current: 1.0004, stored: nil).canRestore)
    }

    @Test func theRowsExistOnlyForAnEpisodeOfAVodSeriesWithTheSwitchOn() {
        #expect(SpeedMenuRules.showsMemoryRows(allowsSeriesRate: true, isVodPlayback: true, episodeNumber: 5))
        #expect(!SpeedMenuRules.showsMemoryRows(allowsSeriesRate: true, isVodPlayback: true, episodeNumber: 0), "a film keeps no speed")
        #expect(!SpeedMenuRules.showsMemoryRows(allowsSeriesRate: false, isVodPlayback: true, episodeNumber: 5))
        #expect(!SpeedMenuRules.showsMemoryRows(allowsSeriesRate: true, isVodPlayback: false, episodeNumber: 5))
    }
}
