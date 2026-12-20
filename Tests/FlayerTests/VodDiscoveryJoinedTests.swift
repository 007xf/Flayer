import Foundation
import Testing

@testable import Flayer

@MainActor @Suite("Subscription joins source policy and confirmed playback")
struct VodDiscoveryJoinedTests {
    @Test func nativeSelectionRespectsManualAndExcludedLinesAndOnlyUsesNextEpisode() throws {
        let d = try ArtworkTestSupport.scratchFolder("follow-join")
        defer { try? FileManager.default.removeItem(at: d) }
        let prefs = FlayerPreferencesStore(fileURL: d.appendingPathComponent("prefs.json"))
        let a = try VodSource(name: "A", address: "https://a.fixture.invalid")
        let b = try VodSource(name: "B", address: "https://b.fixture.invalid")
        prefs.value.vodEnabled = true
        prefs.value.vodSources = [a, b]
        let library = MediaLibrary(databaseURL: d.appendingPathComponent("lib.sqlite"))
        defer { library.close() }
        let c = VodStore(preferences: { prefs }, library: library)
        try c.discovery.setEnabled(.subscriptions, true)
        try c.discovery.setEnabled(.preferences, true)
        let row = try c.discovery.subscribe(
            title: "Joined Series", year: 2026, watchedThrough: 1, preferences: .init(preferredSourceID: b.id))
        let key = VodIdentity.titleKey(title: "Joined Series", year: 2026)
        let e1 = VodEpisode(number: 1, label: "E1", streamURL: URL(string: "https://media.fixture.invalid/never.m3u8")!)
        let e2 = VodEpisode(number: 2, label: "E2", streamURL: e1.streamURL)
        let t = VodTitle(
            id: key, titleKey: key, title: "Joined Series", year: 2026,
            offers: [a, b].map {
                .init(
                    source: $0, vodID: "join", title: "Joined Series", year: 2026,
                    lines: [.init(index: 0, name: "main", episodes: [e1, e2])], detailLoaded: true)
            })
        #expect(c.chosenLine(for: t, episode: 2)?.sourceID == b.id && c.chosenLine(for: t, episode: 1)?.sourceID == a.id)
        let picked = VodLineSelection(sourceID: a.id, vodID: "join", lineName: "main", lineIndex: 0)
        _ = c.switchLine(picked, for: t, reopenIfPlaying: false)
        #expect(c.chosenLine(for: t, episode: 2)?.sourceID == a.id)
        #expect(c.chosenLine(for: t, episode: 2, honorManual: false)?.sourceID == b.id)
        c.setSourceEnabled(false, id: b.id)
        #expect(c.chosenLine(for: t, episode: 2, honorManual: false)?.sourceID == a.id)
        let media = try #require(c.playbackSource(for: t, episode: 2, line: picked))
        let player = PlaybackCoordinator(library: library)
        player.onVodSubscriptionPlayback = { [weak c] url, finished, height in
            c?.recordSubscriptionPlayback(for: url, finished: finished, observedHeight: height)
        }
        player.noteSuccessfulOpen(media)
        #expect(try c.discovery.list()[0].previousEpisode == 2 && c.discovery.list()[0].watchedThrough == 1)
        try c.discovery.unsubscribe(row.id)
    }
    @Test func existingCrossScriptIdentityStillRequiresSeasonAndYear() {
        let r = VodFollowRecord(
            id: UUID(), title: "測試序列", year: 2026, season: nil, subscribedAt: Date(), watchedThrough: 0, preferences: .init(),
            nextCheck: Date())
        let t = VodTitle(id: "x", titleKey: "x", title: "测试序列", year: 2026, offers: [])
        #expect(VodFollowCatalog.matches(t, r))
        var remake = t
        remake.year = 2018
        #expect(!VodFollowCatalog.matches(remake, r))
        remake = t
        remake.season = 2
        #expect(!VodFollowCatalog.matches(remake, r))
    }
}
