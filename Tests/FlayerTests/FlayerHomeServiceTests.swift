import AppKit
import Foundation
import Testing
@testable import Flayer

@MainActor
private final class Recorder<Value> {
    private(set) var values: [Value] = []
    func note(_ value: Value) { values.append(value) }
}

/// The reason an action failed, nil when it worked (`Result<Void, _>` is not Equatable).
private func failure(_ result: Result<Void, HomeActionError>) -> HomeActionError? {
    if case .failure(let error) = result { return error }
    return nil
}

private func catalog() -> FakeArtworkTransport.Router {
    var router = FakeArtworkTransport.Router()
    router.tmdbMovies = [
        OnlineFixtures.tmdbMovie(id: 501, title: "Quiet Salt", date: "2020-06-05", poster: "/qs.jpg"),
        OnlineFixtures.tmdbMovie(id: 502, title: "Quiet Salt Returns", date: "2023-01-01", poster: "/qs2.jpg"),
    ]
    return router
}

@MainActor
@Suite("Home service", .serialized)
struct FlayerHomeServiceTests {
    @MainActor private struct Rig {
        let library: HomeLibraryRig
        let preferencesFile: URL
        let preferences: FlayerPreferencesStore
        let transport: FakeArtworkTransport
        let service: FlayerHomeService
        let opened: Recorder<FlayerOpenRequest>
        let revealed: Recorder<[URL]>
        let thumbnailClears: Recorder<Void>

        var artwork: ArtworkStore { library.library.artworkStore! }
        var resolver: ArtworkResolver { library.library.artworkResolver! }
    }

    private func rig(router: FakeArtworkTransport.Router = catalog(), isolated: Bool = false, noOnline: Bool = false,
                     acceptsRemote: @escaping @Sendable (URL) -> Bool = { _ in false }) throws -> Rig {
        let library = try HomeLibraryRig(label: "homeservice")
        let file = library.root.appendingPathComponent("preferences.json")
        let preferences = FlayerPreferencesStore(fileURL: file)
        let transport = FakeArtworkTransport(router)
        let online: OnlineArtworkService? = noOnline ? nil : OnlineArtworkService.fake(transport: transport, clock: FakeArtworkClock(), keys: .fake(saved: OnlineFixtures.key), isolated: isolated)
        let opened = Recorder<FlayerOpenRequest>(), revealed = Recorder<[URL]>(), clears = Recorder<Void>()
        let service = FlayerHomeService(library: library.library, preferences: preferences, online: online,
                                        builder: HomeModelBuilder(fileExists: { _ in true }, acceptsRemote: acceptsRemote), isPassive: false,
                                        opener: { opened.note($0) }, revealer: { revealed.note($0) }, thumbnailCacheClearer: { clears.note(()) })
        return Rig(library: library, preferencesFile: file, preferences: preferences, transport: transport, service: service,
                   opened: opened, revealed: revealed, thumbnailClears: clears)
    }

    private func finish(_ r: Rig) {
        r.service.model.reader.close()
        r.library.finish()
    }

    /// Applies the preferences, reads the library and returns the titles by most recent play.
    private func titles(_ r: Rig) async -> [HomeTitle] {
        r.service.applyPreferences()
        await r.service.settled()
        await r.service.model.refreshAndWait()
        return r.service.model.model.allTitles
    }

    @Test func theDriveFrameSwitchesReachTheResolver() async throws {
        let r = try rig()
        defer { finish(r) }
        r.service.applyPreferences()
        await r.service.settled()
        #expect(await r.resolver.readsFrames(fromDrive: "drive-a"))
        r.preferences.value.setReadsDriveFrames(false, driveID: "drive-a")
        r.service.applyPreferences()
        await r.service.settled()
        #expect(await r.resolver.readsFrames(fromDrive: "drive-a") == false)
        #expect(await r.resolver.readsFrames(fromDrive: "drive-b"))
    }

    // MARK: 记录播放历史 and the online switch

    @Test func withHistoryOffNothingIsIdentifiedOrFetchedAndWithItOnTheTitleIsIdentifiedAndAsked() async throws {
        let off = try rig()
        defer { finish(off) }
        OnlinePosterConsentFixture.accept(off.preferences)
        try off.library.insert("Quiet Salt (2020).mkv", daysAgo: 1, position: 600)
        off.preferences.value.persistHistory = false
        let hidden = await titles(off)
        #expect(hidden.count == 1 && !off.service.posters.recordsHistory)
        let collector = UpdateCollector(off.service.posters, hidden[0])
        try await Task.sleep(nanoseconds: 400_000_000)
        let stats = await off.resolver.statistics
        #expect(collector.updates.isEmpty && stats.runs == 0 && stats.networkRequests == 0 && off.transport.count == 0 && off.artwork.identityCount == 0)
        await collector.finish()

        let on = try rig()
        defer { finish(on) }
        OnlinePosterConsentFixture.accept(on.preferences)
        try on.library.insert("Quiet Salt (2020).mkv", daysAgo: 1, position: 600)
        let shown = await titles(on)
        let watching = UpdateCollector(on.service.posters, shown[0])
        #expect(await wait { watching.updates.contains { $0.source == .online } })
        #expect(on.artwork.identityCount == 1 && on.transport.count > 0)
        await watching.finish()
    }

    @Test func withTheOnlineSwitchOffNoRequestIsMadeAndTurningItOnAsksTheServicesForTheTitlesOnScreen() async throws {
        let r = try rig()
        defer { finish(r) }
        try r.library.insert("Quiet Salt (2020).mkv", daysAgo: 1, position: 600)
        r.preferences.setOnlinePosterMatching(false)
        let all = await titles(r)
        #expect(r.service.onlineMatchingIsOn == false && !r.service.posters.onlineActive)
        let collector = UpdateCollector(r.service.posters, all[0])
        #expect(await wait { collector.updates.count == 1 } && collector.updates[0].source == .generated)
        try await Task.sleep(nanoseconds: 300_000_000)
        #expect(r.transport.count == 0 && collector.updates.count == 1, "no request while the switch is off")
        await r.service.turnOnOnlineMatching()
        await r.service.settled()
        #expect(await wait { collector.updates.contains { $0.source == .online } }, "the poster on screen is asked about once matching is on")
        #expect(r.transport.count > 0)
        await collector.finish()
    }

    @Test func theFirstTimeNoticeIsShownUntilOneOfItsTwoActionsIsTaken() async throws {
        #expect(FlayerPreferences().onlinePosterMatching == true && FlayerPreferences().onlinePosterNoticeDismissed == false && !FlayerPreferences().onlinePosterNoticeAcknowledged, "on by default, notice pending")
        // 知道了
        var consentCatalog = FakeArtworkTransport.Router()
        consentCatalog.tmdbMovies = [OnlineFixtures.tmdbMovie(id: 502, title: "时轨之门", date: "2020-06-05", poster: "/consent.jpg")]
        let keep = try rig(router: consentCatalog)
        defer { finish(keep) }
        // Legacy dismissal is not a current answer. The visible switch stays on; no query may leave the service.
        keep.preferences.value.onlinePosterNoticeDismissed = true
        keep.preferences.value.onlinePosterNoticeVersion = 0
        keep.service.applyPreferences()
        await keep.service.settled()
        #expect(OnlinePosterMatchingSection.matchingChoice(keep.preferences).wrappedValue)
        #expect(keep.service.showsOnlineNotice && !keep.service.onlineMatchingIsOn && !keep.service.posters.onlineActive)
        let pending = await keep.service.searchCandidates(title: "时轨之门", year: 2020, kind: .film)
        #expect(pending.state == .matchingOff && pending.candidates.isEmpty && keep.transport.count == 0)
        keep.service.keepOnlineMatching()
        await keep.service.settled()
        #expect(!keep.service.showsOnlineNotice && keep.service.onlineMatchingIsOn && keep.service.posters.onlineActive)
        let accepted = await keep.service.searchCandidates(title: "时轨之门", year: 2020, kind: .film)
        #expect(accepted.state == .searched && accepted.candidates.contains { $0.providerID == "502" })
        #expect(keep.transport.count > 0)
        let keptStored = FlayerPreferencesStore(fileURL: keep.preferencesFile).value
        #expect(keptStored.onlinePosterNoticeDismissed && keptStored.onlinePosterNoticeAcknowledged, "the answer is stored")
        // 关闭联网匹配
        let off = try rig()
        defer { finish(off) }
        try off.library.insert("Quiet Salt (2020).mkv", daysAgo: 1, position: 600)
        _ = await titles(off)
        off.service.turnOffOnlineMatching()
        await off.service.settled()
        #expect(!off.service.showsOnlineNotice && !off.service.onlineMatchingIsOn && !off.service.posters.onlineActive)
        let offEnabled = await off.resolver.onlineEnabled
        #expect(offEnabled == false)
        let stored = FlayerPreferencesStore(fileURL: off.preferencesFile).value
        #expect(stored.onlinePosterMatching == false && stored.onlinePosterNoticeDismissed && stored.onlinePosterNoticeAcknowledged)
        let title = off.service.model.model.allTitles[0]
        let collector = UpdateCollector(off.service.posters, title)
        try #require(await wait { collector.updates.count == 1 })
        try await Task.sleep(nanoseconds: 300_000_000)
        #expect(off.transport.count == 0, "nothing is sent after the switch was turned off")
        await collector.finish()
    }

    @Test func aRunWithoutOnlineServicesInstallsNoProviderAndMakesNoRequest() async throws {
        let isolated = try rig(isolated: true)
        defer { finish(isolated) }
        OnlinePosterConsentFixture.accept(isolated.preferences)
        try isolated.library.insert("Quiet Salt (2020).mkv", daysAgo: 1, position: 600)
        let all = await titles(isolated)
        let isolatedCanAsk = await isolated.resolver.canAskOnline
        #expect(!isolated.service.posters.onlineActive && !isolatedCanAsk)
        let collector = UpdateCollector(isolated.service.posters, all[0])
        try #require(await wait { collector.updates.count == 1 })
        try await Task.sleep(nanoseconds: 300_000_000)
        #expect(isolated.transport.count == 0)
        await collector.finish()

        let none = try rig(noOnline: true)
        defer { finish(none) }
        OnlinePosterConsentFixture.accept(none.preferences)
        _ = await titles(none)
        let noneCanAsk = await none.resolver.canAskOnline, noneEnabled = await none.resolver.onlineEnabled
        #expect(!none.service.posters.onlineActive && !noneCanAsk && !noneEnabled)
        #expect(FlayerHomeService.defaultOnlineService(isolated: true) == nil, "a UI-test or snapshot run has no online service")
    }

    @Test func thePreferencesAreFollowedWhileTheServiceRuns() async throws {
        let r = try rig()
        defer { finish(r) }
        OnlinePosterConsentFixture.accept(r.preferences)
        r.service.start()
        #expect(r.service.posters.recordsHistory)
        r.preferences.value.persistHistory = false
        try #require(await wait { !r.service.posters.recordsHistory })
        r.preferences.value.persistHistory = true
        r.preferences.value.onlinePosterMatching = false
        try #require(await wait { r.service.posters.recordsHistory && !r.service.posters.onlineActive })
    }

    // MARK: 清除播放历史 and 清除缩略图缓存

    @Test func playbackFrameReceiverHonorsHistoryAcrossPreferenceChangesAndClear() async throws {
        let r = try rig(noOnline: true)
        defer { finish(r) }
        await r.service.settled()
        let url = try r.library.insert("Quiet Salt (2020).mkv", daysAgo: 1).url
        let frame = try #require(RGBFrame(width: 96, height: 54, pixels: (0..<(96 * 54)).flatMap { index -> [UInt8] in
            index % 96 < 48 ? [45, 100, 180] : [210, 155, 55]
        }))
        let generation = r.artwork.currentGeneration
        let queued = try #require(r.service.artworkPlaybackFrame(frame, for: url, generation: generation))

        r.preferences.value.persistHistory = false
        r.service.applyPreferences()
        #expect(r.service.artworkPlaybackFrame(frame, for: url, generation: generation) == nil)
        r.preferences.value.persistHistory = true
        r.service.applyPreferences()
        await queued.value
        await r.service.settled()
        let token = try #require(r.artwork.frameWorkToken)
        #expect(r.artwork.playbackFrame(for: url, generation: generation, frameToken: token) == nil)

        let current = try #require(r.service.artworkPlaybackFrame(frame, for: url, generation: generation))
        await current.value
        #expect(r.artwork.playbackFrame(for: url, generation: generation, frameToken: token) == frame)

        r.service.clearPlayHistory()
        await r.service.model.refreshAndWait()
        #expect(r.service.artworkPlaybackFrame(frame, for: url, generation: generation) == nil)
        #expect(r.artwork.playbackFrame(for: url, generation: r.artwork.currentGeneration, frameToken: token) == nil)
    }

    @Test func clearingThePlayHistoryEmptiesTheHomeScreenAndEverythingTheWallDerivedFromIt() async throws {
        let r = try rig()
        defer { finish(r) }
        let film = try r.library.insert("Quiet Salt (2020).mkv", daysAgo: 1, position: 600)
        let other = try r.library.insert("Paper Lanterns (2019).mkv", daysAgo: 2, position: 600)
        r.library.library.toggleFavorite(url: film.url)
        _ = r.library.library.addBookmark(url: film.url, time: 42, title: "kept")
        let all = await titles(r)
        #expect(all.count == 2)
        let collectors = all.map { UpdateCollector(r.service.posters, $0) }
        #expect(await wait { collectors.allSatisfy { $0.updates.contains { $0.source == .online || $0.source == .generated } } })
        let mine = try ArtworkImageNormalizer.normalize(ArtworkTestSupport.png(width: 300, height: 450, seed: 2))
        let ownKey = try #require(all.first { $0.items.first?.id == other.id }).key
        try r.artwork.setUserImage(mine, key: ownKey)
        #expect(r.artwork.identityCount == 2 && r.artwork.recordCount >= 2)
        for collector in collectors { await collector.finish() }

        r.service.clearPlayHistory()
        await r.service.model.refreshAndWait()
        #expect(r.service.model.model.isEmpty && r.service.model.model.hero == nil, "the home screen is empty")
        #expect(r.library.library.recentItems.isEmpty && r.library.library.history.isEmpty)
        #expect(r.artwork.identityCount == 0 && r.artwork.recordCount == 1 && r.artwork.record(forKey: ownKey)?.source == .user, "only the user's image is left")
        let cacheFiles = (try? FileManager.default.contentsOfDirectory(atPath: r.library.library.artworkDirectories.cache.path)) ?? []
        #expect(cacheFiles.isEmpty, "no poster file is left in the cache folder")
        #expect(r.library.library.favoriteItems.count == 1 && r.library.library.bookmarks(for: film.url).count == 1, "favorites and bookmarks stay")
        #expect(r.service.posters.cache.count == 0)
    }

    @Test func clearingTheThumbnailCacheAlsoClearsThePosterCacheButNotTheHistoryOrTheUsersImages() async throws {
        let r = try rig()
        defer { finish(r) }
        let film = try r.library.insert("Quiet Salt (2020).mkv", daysAgo: 1, position: 600)
        let other = try r.library.insert("Paper Lanterns (2019).mkv", daysAgo: 2, position: 600)
        _ = film
        let all = await titles(r)
        let collectors = all.map { UpdateCollector(r.service.posters, $0) }
        #expect(await wait { collectors.allSatisfy { $0.updates.count >= 1 } })
        let ownKey = try #require(all.first { $0.items.first?.id == other.id }).key
        let otherKey = try #require(all.first { $0.items.first?.id != other.id }).key
        try r.artwork.setUserImage(try ArtworkImageNormalizer.normalize(ArtworkTestSupport.png(width: 300, height: 450, seed: 2)), key: ownKey)
        let before = r.artwork.cacheBytes
        #expect(before > 0 && r.artwork.record(forKey: otherKey) != nil)
        for collector in collectors { await collector.finish() }

        r.service.clearThumbnailCaches()
        #expect(r.thumbnailClears.values.count == 1, "the playlist thumbnail cache is cleared too")
        #expect(r.artwork.cacheBytes == 0 && r.artwork.record(forKey: otherKey) == nil && r.artwork.record(forKey: ownKey)?.source == .user)
        #expect(r.service.posters.cache.count == 0)
        await r.service.model.refreshAndWait()
        #expect(r.service.model.model.allTitles.count == 2, "the history stays")
        // The next appearance makes the poster again.
        let again = UpdateCollector(r.service.posters, try #require(r.service.model.model.allTitles.first { $0.key == otherKey }))
        try #require(await wait { again.updates.count >= 1 })
        await again.finish()
    }

    @Test func failedThumbnailCacheClearDoesNotReportSuccessOrDropPriorPicture() async throws {
        let r = try rig(noOnline: true)
        defer { finish(r) }
        let loaded = try ArtworkImageNormalizer.normalize(ArtworkTestSupport.jpeg(width: 128, height: 160))
        try r.artwork.store(loaded, key: "fixture", source: .sidecar)
        let previous = try #require(r.artwork.record(forKey: "fixture"))
        let file = try #require(r.artwork.fileURL(for: previous))
        let db = try #require(r.library.library.database)
        try db.execute("CREATE TRIGGER prevent_thumbnail_clear BEFORE DELETE ON artwork BEGIN SELECT RAISE(ABORT, 'fixture failure'); END;")
        if case .success = r.service.clearThumbnailCaches() { Issue.record("reported success after database rejection") }
        #expect(r.thumbnailClears.values.isEmpty)
        #expect(r.artwork.record(forKey: "fixture") == previous)
        #expect(FileManager.default.fileExists(atPath: file.path))
    }

    @Test func theCatalogCommandThatClearsTheThumbnailCacheGoesThroughTheService() async throws {
        let r = try rig(noOnline: true)
        defer { finish(r) }
        try r.library.insert("Quiet Salt (2020).mkv", daysAgo: 1, position: 600)
        let coordinator = PlaybackCoordinator(configuration: .init(softwareRendering: true, audioEnabled: false, persistHistory: false),
                                              playlist: PlaylistStore(fileURL: r.library.root.appendingPathComponent("playlist.json")), library: r.library.library)
        let session = FlayerSession(controller: coordinator)
        session.home = r.service
        let catalog = try CommandCatalog()
        let record = try #require(catalog.records.first { ["101_0_9_9_7_8", "111_0_10_8"].contains($0.sourceKey ?? "") })
        let title = try #require(await titles(r).first)
        let collector = UpdateCollector(r.service.posters, title)
        try #require(await wait { collector.updates.count == 1 })
        await collector.finish()
        #expect(r.artwork.cacheBytes > 0)
        #expect(session.handleCatalogPresentation(FlayerCommandID(rawValue: record.id)))
        #expect(r.thumbnailClears.values.count == 1 && r.artwork.cacheBytes == 0 && r.service.posters.cache.count == 0)
    }

    // MARK: Actions on a title

    @Test func playResumesFromTheSavedPositionAndPlayFromTheStartStartsAtZero() async throws {
        let r = try rig()
        defer { finish(r) }
        let episode = try r.library.insert("Harbour Lights S01E02.mkv", daysAgo: 1, duration: 1_400, position: 600)
        try r.library.insert("Harbour Lights S01E01.mkv", daysAgo: 3, duration: 1_400, watched: true)
        let done = try r.library.insert("Paper Lanterns (2019).mkv", daysAgo: 5, watched: true)
        let all = await titles(r)
        let series = try #require(all.first { $0.kind == .series }), film = try #require(all.first { $0.kind == .film })
        r.service.play(series)
        r.service.playFromStart(series)
        r.service.play(film)
        let requests = r.opened.values
        #expect(requests.count == 3)
        func url(_ request: FlayerOpenRequest) -> URL? { if case .url(let url) = request.source { return url }; return nil }
        #expect(url(requests[0]) == episode.url && requests[0].startTime == 600, "resume the episode it will resume, from its position")
        #expect(url(requests[1]) == episode.url && requests[1].startTime == 0)
        #expect(url(requests[2]) == done.url && requests[2].startTime == nil, "a finished file starts from the beginning")
    }

    @Test func removingATitleFromTheRecentListKeepsFavoritesBookmarksAndTheUsersImage() async throws {
        let r = try rig()
        defer { finish(r) }
        let first = try r.library.insert("Harbour Lights S01E01.mkv", daysAgo: 1, duration: 1_400, position: 300)
        let second = try r.library.insert("Harbour Lights S01E02.mkv", daysAgo: 2, duration: 1_400, watched: true)
        try r.library.insert("Quiet Salt (2020).mkv", daysAgo: 3, position: 600)
        r.library.library.toggleFavorite(url: first.url)
        _ = r.library.library.addBookmark(url: second.url, time: 12, title: "kept")
        let all = await titles(r)
        let series = try #require(all.first { $0.kind == .series })
        try r.artwork.setUserImage(try ArtworkImageNormalizer.normalize(ArtworkTestSupport.png(width: 300, height: 450, seed: 2)), key: series.key)
        var parsed = ParsedMediaTitle(); parsed.title = "Harbour Lights"
        try r.artwork.saveIdentity(MediaIdentityRecord(mediaID: first.id, parsed: parsed))
        try r.artwork.saveIdentity(MediaIdentityRecord(mediaID: second.id, parsed: parsed))

        r.service.removeFromRecent(series)
        await r.service.model.refreshAndWait()
        #expect(r.service.model.model.allTitles.map(\.displayTitle) == ["Quiet Salt"], "every file of the title left the recent list")
        #expect(r.library.library.recentItems.map(\.id) == [try #require(r.library.library.recentItems.first).id] && r.library.library.recentItems.count == 1)
        let item = try #require(r.library.library.item(for: first.url))
        #expect(item.lastPlayed == nil && item.resumePosition == 0 && !item.watched, "the media row stays, as if it had never been played")
        #expect(r.library.library.favoriteItems.count == 1 && r.library.library.bookmarks(for: second.url).count == 1)
        #expect(r.artwork.identity(mediaID: first.id) == nil && r.artwork.identity(mediaID: second.id) == nil)
        #expect(r.artwork.record(forKey: series.key)?.source == .user, "an image the user chose is kept")
    }

    @Test func revealingShowsLocalFilesOnly() async throws {
        let r = try rig(acceptsRemote: { $0.scheme == "drive" })
        defer { finish(r) }
        let local = try r.library.insert("Quiet Salt (2020).mkv", daysAgo: 1, position: 600)
        let database = try #require(r.library.library.database)
        try database.run("""
            INSERT INTO media (path, title, kind, container, file_size, date_added, last_played, duration, resume_position)
            VALUES ('drive://shelf/Drive Film (2011).mkv', 'Drive Film (2011)', 'url', 'mkv', 1, ?, ?, 3000, 900)
            """, [.real(HomeFixtures.epoch.timeIntervalSince1970 - 5_000), .real(HomeFixtures.epoch.timeIntervalSince1970 - 5_000)])
        let all = await titles(r)
        #expect(all.count == 2)
        let film = try #require(all.first { $0.displayTitle == "Quiet Salt" }), remote = try #require(all.first { $0.displayTitle == "Drive Film" })
        #expect(r.service.reveal(film) && r.revealed.values == [[local.url]])
        #expect(!r.service.reveal(remote) && r.revealed.values.count == 1, "nothing is shown for a file that is not on this Mac")
    }

    @Test func chosenImagesAreValidatedStoredLockTheTitleAndCanBeRestored() async throws {
        let r = try rig()
        defer { finish(r) }
        OnlinePosterConsentFixture.accept(r.preferences)
        try r.library.insert("Quiet Salt (2020).mkv", daysAgo: 1, position: 600)
        let title = try #require(await titles(r).first)
        let collector = UpdateCollector(r.service.posters, title)
        #expect(await wait { collector.updates.contains { $0.source == .online } })

        let bad = r.library.root.appendingPathComponent("not-a-picture.png")
        try Data("plain text".utf8).write(to: bad)
        let refused = await r.service.chooseImage(for: title, at: bad)
        #expect(failure(refused) == .unusableImage && r.artwork.record(forKey: title.key)?.source != .user)
        #expect(HomeActionError.unusableImage.message.contains("JPEG"))

        let good = r.library.root.appendingPathComponent("mine.png")
        try ArtworkTestSupport.png(width: 300, height: 450, seed: 9).write(to: good)
        let accepted = await r.service.chooseImage(for: title, at: good)
        #expect(failure(accepted) == nil)
        let record = try #require(r.artwork.record(forKey: title.key))
        #expect(record.source == .user && record.userLocked)
        #expect(await wait { collector.updates.last?.source == .user }, "the tile shows the chosen image")

        let restored = await r.service.restoreAutomaticPoster(for: title)
        #expect(failure(restored) == nil && r.artwork.record(forKey: title.key)?.source != .user)
        #expect(await wait { collector.updates.last?.source != .user }, "the tile follows the source order again")
        await collector.finish()
    }

    // MARK: The match dialog

    /// Regression: a match chosen from the title page left the page on "no TMDB match" until it was opened again, because the page
    /// reloaded only on a change of title, language, matching or history. A chosen match now changes the page's load key.
    @Test func aChosenMatchChangesTheTitlePageLoadKeyAndAFailedChoiceDoesNot() async throws {
        let r = try rig()
        defer { finish(r) }
        OnlinePosterConsentFixture.accept(r.preferences)
        try r.library.insert("Quiet Salt (2020).mkv", daysAgo: 1, position: 600)
        let title = try #require(await titles(r).first)
        let preferences = r.service.preferences.value
        let before = TitleDetailScreen.loadKey(for: title, posters: r.service.posters, preferences: preferences)

        let found = await r.service.searchCandidates(title: "Quiet Salt", year: 2020, kind: .film)
        let candidate = try #require(found.candidates.first { $0.providerID == "502" })
        #expect(failure(await r.service.choose(candidate, for: title)) == nil)
        let after = TitleDetailScreen.loadKey(for: title, posters: r.service.posters, preferences: preferences)
        #expect(after != before && after.decision == before.decision + 1, "the open title page restarts and asks TMDB for the new match")

        r.service.turnOffOnlineMatching()
        await r.service.settled()
        #expect(failure(await r.service.choose(candidate, for: title)) == .matchingOff)
        #expect(r.service.posters.decisions[title.key] == after.decision, "a refused choice stores nothing and restarts nothing")
    }

    @Test func theMatchDialogSearchesChoosesAndLocksAndSaysSoWhenMatchingIsOff() async throws {
        let r = try rig()
        defer { finish(r) }
        OnlinePosterConsentFixture.accept(r.preferences)
        try r.library.insert("Quiet Salt (2020).mkv", daysAgo: 1, position: 600)
        let title = try #require(await titles(r).first)

        let found = await r.service.searchCandidates(title: " Quiet Salt ", year: 2020, kind: .film)
        #expect(found.state == .searched && found.candidates.map(\.providerID).contains("502"))
        let candidate = try #require(found.candidates.first { $0.providerID == "502" })
        let picture = await r.service.candidatePoster(candidate, pixelWidth: 120)
        #expect(picture != nil && (picture?.size.height ?? 0) <= 181)
        #expect(failure(await r.service.choose(candidate, for: title)) == nil)
        let record = try #require(r.artwork.record(forKey: title.key))
        #expect(record.provider == "tmdb" && record.providerID == "502" && record.userLocked)
        #expect((await r.service.searchCandidates(title: "   ", year: nil, kind: .film)).candidates.isEmpty)

        r.service.turnOffOnlineMatching()
        await r.service.settled()
        let requests = r.transport.count
        let off = await r.service.searchCandidates(title: "Quiet Salt", year: 2020, kind: .film)
        #expect(off.state == .matchingOff && off.candidates.isEmpty && r.transport.count == requests, "the dialog says matching is off; nothing is asked")
        #expect(failure(await r.service.choose(candidate, for: title)) == .matchingOff && !r.service.onlineMatchingIsOn)
        #expect(HomeActionError.matchingOff.message.isEmpty == false)

        await r.service.turnOnOnlineMatching()   // the switch the dialog offers
        await r.service.settled()
        #expect(r.service.onlineMatchingIsOn && !r.service.showsOnlineNotice)
        let again = await r.service.searchCandidates(title: "Quiet Salt", year: 2020, kind: .film)
        #expect(again.state == .searched && !again.candidates.isEmpty)
    }

    @Test func theDialogsTurnOnButtonFindsMatchingOnForTheSearchRightAfterIt() async throws {
        let r = try rig()
        defer { finish(r) }
        try r.library.insert("Quiet Salt (2020).mkv", daysAgo: 1, position: 600)
        let title = try #require(await titles(r).first)
        r.service.turnOffOnlineMatching()
        await r.service.settled()
        // The dialog's own model, wired as the application wires it, with no settled() between the switch and the search.
        let model = HomeMatchModel(title: title, backend: .live(home: r.service, title: title))
        await model.search()
        #expect(model.phase == .matchingOff)
        await model.turnOnMatching()
        #expect(model.phase == .results && !model.candidates.isEmpty, "the search that follows the switch is not answered with matching off")
    }

    @Test func withHistoryOffTheMatchDialogAsksNothingAndStoresNothing() async throws {
        let r = try rig()
        defer { finish(r) }
        OnlinePosterConsentFixture.accept(r.preferences)
        try r.library.insert("Quiet Salt (2020).mkv", daysAgo: 1, position: 600)
        let title = try #require(await titles(r).first)
        let found = await r.service.searchCandidates(title: "Quiet Salt", year: 2020, kind: .film)
        let candidate = try #require(found.candidates.first { $0.providerID == "502" })
        r.preferences.value.persistHistory = false
        r.service.applyPreferences()
        await r.service.settled()
        let requests = r.transport.count
        let off = await r.service.searchCandidates(title: "Quiet Salt", year: 2020, kind: .film)
        #expect(off.state == .historyOff && off.candidates.isEmpty)
        #expect(await r.service.candidatePoster(candidate, pixelWidth: 120) == nil)
        #expect(failure(await r.service.choose(candidate, for: title)) == .historyOff)
        #expect(r.transport.count == requests, "no request with the history off")
        let model = HomeMatchModel(title: title, backend: .live(home: r.service, title: title))
        await model.search()
        #expect(model.phase == .historyOff)
    }

    @Test func actionMessagesAreLocalized() {
        FlayerL10n.$override.withValue(.en) {
            #expect(HomeActionError.unusableImage.message == "This file is not a usable image (JPEG, PNG or WebP, up to 8 MB).")
            #expect(HomeActionError.matchingOff.message == "Online matching is off")
            #expect(HomeActionError.noPicture.message == "This poster could not be fetched")
            #expect(HomeActionError.saveFailed.message == "This poster could not be saved")
        }
    }
}
