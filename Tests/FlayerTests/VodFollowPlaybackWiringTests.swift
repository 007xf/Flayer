import Foundation
import Testing
@testable import Flayer

@MainActor @Suite("Follow updates use the selected line's labels", .serialized)
struct VodFollowPlaybackWiringTests {
    /// No yield: inspect the stable route synchronously, cancel the open before its task can run,
    /// and exercise the same callback as a confirmed open/EOF. No live source, engine or network.
    private func check(_ labels: [String], requested: Int, position: Int?) throws {
        let f = try HandoffCoordinatorTests.Fixture()
        defer { f.remove() }
        let provider = try VodSource(address: "https://fixture.invalid")
        f.store.value.vodEnabled = true
        f.store.value.persistHistory = true
        f.store.value.vodSources = [provider]
        let library = MediaLibrary(databaseURL: f.folder.appendingPathComponent("library.sqlite"), drives: RemoteDriveRegistry())
        defer { library.close() }
        let owner = PlaybackCoordinator(configuration: .init(softwareRendering: true, audioEnabled: false, persistHistory: false,
                                                             playbackRangeStorageURL: nil),
                                        playlist: PlaylistStore(fileURL: f.folder.appendingPathComponent("playlist.json")), library: library)
        let session = FlayerSession(controller: owner)
        session.attachedPreferences = f.store
        session.handoff = f.coordinator
        let store = session.vod
        try store.discovery.setEnabled(.subscriptions, true)
        defer { try? store.discovery.setEnabled(.subscriptions, false) }
        let name = "晴空物语"
        let record = try store.discovery.subscribe(title: name, year: 2026)
        let episodes = labels.enumerated().map { index, label in
            VodEpisode(number: index + 1, label: label, streamURL: URL(string: "https://fixture.invalid/\(index).m3u8")!)
        }
        let title = VodTitle(
            id: "fixture", titleKey: VodIdentity.titleKey(title: name, year: 2026), title: name, year: 2026,
            offers: [.init(source: provider, vodID: "a", title: name, year: 2026,
                           lines: [.init(index: 0, name: "main", episodes: episodes)], detailLoaded: true)])
        let played = VodFollowPlayback.Steps.live(session: session).play(title, requested)
        session.cancelOpen()
        #expect(played == (position != nil))
        for entry in episodes {
            let route = try #require(VodIdentity.stableSource(title: name, titleKey: title.titleKey, year: 2026,
                                                              episodeNumber: entry.number, isFilm: false))
            if entry.number != position {
                #expect(store.storedItem(for: route.url) == nil)
                continue
            }
            let row = try #require(store.storedItem(for: route.url))
            #expect(row.episodeLabel == entry.label)
            owner.onVodSubscriptionPlayback?(route.url, false, nil)
            #expect(try store.discovery.list().first?.hasWatched(requested) == false)
            owner.onVodSubscriptionPlayback?(route.url, true, nil)
            let watched = try #require(store.discovery.list().first { $0.id == record.id })
            #expect(watched.hasWatched(requested))
            if entry.number != requested { #expect(!watched.hasWatched(entry.number)) }
        }
    }

    @Test func trailerBeforeEpisodeOne() throws {
        try check(["Trailer", "E1", "E2"], requested: 1, position: 2)
    }

    @Test func seasonContinuingTheEarlierNumbering() throws {
        try check(["E13", "E14"], requested: 14, position: 2)
    }

    @Test func descendingList() throws {
        try check(["E3", "E2", "E1"], requested: 3, position: 1)
    }

    @Test func missingAndAmbiguousLabelsStayOnTheDetailPage() throws {
        try check(["Trailer", "E2"], requested: 1, position: nil)
        try check(["E1", "EP01"], requested: 1, position: nil)
    }
}
