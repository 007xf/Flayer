import Testing
@testable import Flayer

struct SeriesTrackForgetTests {
    @Test func onlyAnIdentifiableSeriesWithHistoryCanBeForgotten() {
        FlayerL10n.$override.withValue(.zhHans) {
            for active in [true, false] {
                let off = SeriesTrackForgetState(persistHistory: false, active: active)
                #expect(!off.enabled)
                #expect(off.note == "播放历史已关闭，不会记住音轨与字幕。")
            }
            let unrelated = SeriesTrackForgetState(persistHistory: true, active: false)
            #expect(!unrelated.enabled)
            #expect(unrelated.note == "当前播放的不是可识别的剧集。")
            let available = SeriesTrackForgetState(persistHistory: true, active: true)
            #expect(available.enabled && available.note == nil)
        }
    }
}
