import Testing
@testable import Flayer

/// Independent of the older frozen detail surface expectations.
@Suite("VOD 073: regression surface registration and fixtures")
@MainActor struct Vod073SurfaceTests {
    @Test func bothRegisteredSurfacesCarryTheDistinctRealStates() throws {
        let expected = ["vod-073-browse-long-filters", "vod-073-busy-feed", "vod-073-detail-light-poster-progress-health", "vod-073-sources-two-badges"]
        #expect(FlayerRenderSurfaces.vod073.map(\.name) == expected)
        for name in expected { #expect(FlayerRenderSurfaces.all.filter { $0.name == name }.count == 1) }
        let browse = try #require(FlayerRenderSurfaces.vod073LongFilterFixture().browse)
        let filters = VodBrowseRules.buttonTitles(browse)
        #expect(filters.source.count > 80 && filters.category.contains(" › ") && filters.category.count > filters.source.count)
        let busy = FlayerRenderSurfaces.vod073BusyFeedFixture()
        #expect(busy.subpage == .addFeed && busy.feedDraft.isBusy)
        let title = FlayerRenderSurfaces.vod073DetailFixture()
        let manual = try #require(title.data.manual)
        #expect(title.data.probes[manual]?.playable == false)
        #expect(title.poster != nil && title.backdrop != nil)
        #expect(title.data.watch.resumeEpisode == 5 && title.data.watch.progressByEpisode[5] == 0.4 && title.data.watch.progressByEpisode[6] == 0.65)
        let id = try #require(title.data.title.offers.first?.source.id)
        let record = try #require(title.data.sourceHealth[id])
        #expect(record.successRate == 0.75 && record.consecutiveFailures == 1 && record.playback?.cause == .openFailure)
        let panel = FlayerRenderSurfaces.vod073SourceFixture()
        #expect(VodSourceManagerRules.canAdd(panel.draft))
        let source = try #require(panel.sources.dropFirst().first)
        #expect(panel.states[source.id] == .finished(.timeout))
        let model = try #require(panel.healthModels[source.id])
        #expect(model.state == .record(percent: 75, consecutiveFailures: 0, lastFailure: nil, lastFailureAt: nil) && model.playback == .openFailure)
    }
}
