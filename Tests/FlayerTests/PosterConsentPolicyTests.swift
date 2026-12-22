import Foundation
import os
import Testing
@testable import Flayer

@MainActor @Suite(.serialized) struct PosterConsentPolicyTests {

    @Test func settingsToggleRecordsAChoiceInEitherDirection() throws {
        let d = try ArtworkTestSupport.scratchFolder("poster-choice")
        defer { try? FileManager.default.removeItem(at: d) }
        for enabled in [true, false] {
            let url = d.appendingPathComponent(String(enabled) + ".json")
            let store = FlayerPreferencesStore(fileURL: url, mediaServerTokens: MemoryMediaServerTokenStore())
            store.value.onlinePosterMatching = !enabled
            #expect(!store.value.onlinePosterNoticeAcknowledged)
            let binding = OnlinePosterMatchingSection.matchingChoice(store)
            #expect(binding.wrappedValue == !enabled)
            binding.wrappedValue = enabled
            let reopened = FlayerPreferencesStore(fileURL: url, mediaServerTokens: MemoryMediaServerTokenStore())
            #expect(reopened.value.onlinePosterMatching == enabled && reopened.value.onlinePosterNoticeAcknowledged)
            #expect(FlayerPreferencesStore.storedOnlinePosterMatching(at: url) == enabled)
        }
    }

    @Test func applicationSwitchNeedsCurrentAnswerInReadablePreferences() throws {
        let root = try ArtworkTestSupport.scratchFolder("poster-policy")
        defer { try? FileManager.default.removeItem(at: root) }
        let url = root.appendingPathComponent("prefs.json")
        func gate() -> Bool { FlayerPreferencesStore.storedOnlinePosterMatching(at: url) }
        #expect(!gate())
        try Data("bad-json".utf8).write(to: url); #expect(!gate())
        var v = FlayerPreferences(); try JSONEncoder().encode(v).write(to: url)
        #expect(v.onlinePosterMatching && !gate())
        v.onlinePosterNoticeVersion = FlayerPreferences.currentOnlinePosterNoticeVersion - 1
        v.onlinePosterNoticeDismissed = true
        try JSONEncoder().encode(v).write(to: url); #expect(!gate())
        v.onlinePosterNoticeVersion = FlayerPreferences.currentOnlinePosterNoticeVersion
        try JSONEncoder().encode(v).write(to: url); #expect(gate())
        let stored = FlayerPreferencesStore(fileURL: url, mediaServerTokens: MemoryMediaServerTokenStore())
        #expect(!stored.showsOnlinePosterNotice)
        stored.turnOffOnlinePosterMatching(); #expect(!gate())
    }

    @Test func playedTitleAndTitleDetailsWaitForNoticeThenUseSameService() async throws {
        let lib = try HomeLibraryRig(label: "home")
        let store = FlayerPreferencesStore(fileURL: lib.root.appendingPathComponent("prefs.json"),
                                           mediaServerTokens: MemoryMediaServerTokenStore())
        let transport = FakeArtworkTransport(.init())
        let client = OnlineArtworkService.fake(transport: transport, clock: FakeArtworkClock(),
                                               keys: .fake(saved: OnlineFixtures.key), isolated: false)
        let home = FlayerHomeService(library: lib.library, preferences: store, online: client,
                                     builder: HomeModelBuilder(fileExists: { _ in true }), drives: RemoteDriveRegistry(), isPassive: false)
        defer { home.model.reader.close(); lib.finish() }
        try lib.insert("晴空物语 (2020).mkv", daysAgo: 1, position: 600) // l10n-ignore
        home.applyPreferences(); await home.settled()
        await home.model.refreshAndWait()
        let title = try #require(home.model.model.allTitles.first)
        _ = await home.searchCandidates(title: title.displayTitle, year: 2020, kind: .film)
        #expect(transport.count == 0)
        for await _ in home.titleDetail.movieDetails(movieID: "501", language: "en") {}
        #expect(transport.count == 0)
        home.keepOnlineMatching(); await home.settled()
        let before = transport.count
        _ = await home.searchCandidates(title: title.displayTitle, year: 2020, kind: .film)
        #expect(transport.count > before)
        let afterHome = transport.count
        for await _ in home.titleDetail.movieDetails(movieID: "501", language: "en") {}
        #expect(transport.count > afterHome)
    }

    @Test func cinemaEnrichmentDoesNotFetchUntilTheOwnerAccepts() async throws {
        let root = try ArtworkTestSupport.scratchFolder("cinema")
        defer { try? FileManager.default.removeItem(at: root) }
        let drives = RemoteDriveRegistry()
        let library = MediaLibrary(databaseURL: root.appendingPathComponent("library.sqlite"), drives: drives)
        defer { library.close() }
        let prefs = FlayerPreferencesStore(fileURL: root.appendingPathComponent("prefs.json"), mediaServerTokens: MemoryMediaServerTokenStore())
        prefs.value.cinema.onlineEnrichment = true; prefs.value.vodEnabled = true
        let posters = FlayerPosterStore(artworkStore: library.artworkStore, resolver: library.artworkResolver, isPassive: false)
        defer { posters.discardHistory() }; posters.onlineActive = true; posters.recordsHistory = true
        let n = OSAllocatedUnfairLock(initialState: 0)
        let art = CinemaArtworkService(posters: posters, allowsOnlineEnrichment: { true }, isPassive: false,
                                       artworkDirectories: library.artworkDirectories, remoteFetcher: { _ in
            n.withLock { $0 += 1 }; return ArtworkTestSupport.jpeg(width: 50, height: 75)
        })
        let vod = VodStore(preferences: { prefs }, library: library, automaticSourceMaintenance: false)
        let cinema = try CinemaStore(path: library.databaseURL.path, artworkDirectories: library.artworkDirectories)
        let service = CinemaService(library: library, store: cinema, volumeMonitor: CinemaVolumeMonitor(notificationCenter: NotificationCenter()), artwork: art, preferencesProvider: { prefs }, drivesProvider: { drives }, mountedSharesProvider: { [] }, vodStoreProvider: { vod }, vodLookupEnabled: { vod.isEnabled })
        let url = URL(string: "https://image.invalid/poster.jpg")!
        let entry = CinemaEntry.vod(.init(titleKey: "t", title: "晴空物语", isFilm: true, posterURL: url)) // l10n-ignore
        let title = CinemaTitle(id: "sample", title: entry.title, category: .movie, entries: [entry], posterURL: url)
        art.replaceCatalog([title])
        #expect(service.onlineLookupState(for: title.id) == .disabled)
        for await _ in art.updates(for: title) {}
        #expect(n.withLock { $0 } == 0)
        prefs.keepOnlinePosterMatching()
        for await _ in art.updates(for: title) {}
        #expect(n.withLock { $0 } == 1)
        withExtendedLifetime(service) {}
    }
}
