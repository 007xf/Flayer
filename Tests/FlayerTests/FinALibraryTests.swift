import Foundation
import Testing
@testable import Flayer

@MainActor
private final class FinALibraryNotifier: VodFollowNotifying {
    var onNotificationOpened: (@MainActor (VodFollowEvent.ID) -> Void)?
    func authorization() async -> VodFollowNotificationAuthorization { .authorized }
    func requestAuthorization() async throws -> VodFollowNotificationAuthorization { .authorized }
    func post(_ event: VodFollowEvent, title: String) async throws { Issue.record("unexpected notification") }
}

@MainActor
@Suite("Final A: library integration", .serialized, OfflineDiskIsolation())
struct FinALibraryTests {
    // The shipped organizer and session, including the live queue, beside isolated media and SQLite.
    // No UI or external application is opened; the cinema scheduler is not part of this test.
    private func withLibrary(_ body: @MainActor (OrganizerFixture, FlayerSession, FlayerPreferencesStore) async throws -> Void) async throws {
        let files = try OrganizerFixture()
        let root = try FlayerUITestEnvironment.prepareRoot(in: files.state)
        try await FlayerUITestEnvironment.$renderRoot.withValue(root) {
            let prefs = FlayerPreferencesStore(fileURL: files.state.appendingPathComponent("preferences.json"),
                                               mediaServerTokens: MemoryMediaServerTokenStore())
            let library = MediaLibrary(databaseURL: files.state.appendingPathComponent("library.sqlite"), drives: RemoteDriveRegistry())
            defer { library.close() }
            let queue = PlaylistStore(fileURL: files.state.appendingPathComponent("playlist.json"), preferences: nil, persistHistory: true)
            let coordinator = PlaybackCoordinator(configuration: .init(softwareRendering: true, audioEnabled: false, persistHistory: true,
                                                                         playbackRangeStorageURL: nil),
                                                  playlist: queue, library: library)
            let session = FlayerSession(controller: coordinator)
            session.followNotifier = FinALibraryNotifier()
            session.attachedPreferences = prefs
            let system = FakeHandoffSystem()
            session.handoff = session.makeHandoffCoordinator(HandoffCoordinator(system: system, preferences: prefs))
            try await body(files, session, prefs)
            #expect(system.actions.isEmpty)
        }
    }

    private func form(_ files: OrganizerFixture, _ session: FlayerSession) -> FileOrganizerModel {
        let source = CinemaSource(kind: .localFolder, name: "星环战记", path: files.root.path)
        var services = FileOrganizerServices.live(session: session, source: source)
        services.rescan = {}
        return FileOrganizerModel(source: source, services: services)
    }

    private func preview(_ model: FileOrganizerModel) async throws {
        await model.start()
        let row = try #require(model.rows.first { $0.name == "星环战记.mkv" })
        model.setChecked(row, true)
        model.setStem("晴空物语", for: row)
        await model.requestPreview()
        try #require(model.page == .preview)
    }

    @Test func l4ClosingOrDisablingAfterPreviewDoesNotClaimTheDirectory() async throws {
        try await withLibrary { files, session, _ in
            let library = session.controller.library
            let db = try #require(library.database)
            try files.put("星环战记.mkv")
            let first = form(files, session)
            await first.start()
            await first.close()
            #expect(library.folders.isEmpty)
            let second = form(files, session)
            try await preview(second)
            await second.switchedOff()
            #expect(try db.scalarInt("SELECT COUNT(*) FROM folders") == 0)
            #expect(try db.scalarInt("SELECT COUNT(*) FROM library_catalog_root") == 0)
            #expect(files.exists("星环战记.mkv"))
            let existing = try #require(library.addFolder(files.root, recursive: false))
            let third = form(files, session)
            try await preview(third)
            await third.close()
            #expect(library.folders.map(\.id) == [existing.id])
            #expect(library.folders.first?.recursive == false)
        }
    }

    @Test func l5RunAndUndoRefreshTheListingAndQueueWithoutRestartingPlayback() async throws {
        try await withLibrary { files, session, _ in
            try files.put("星环战记.mkv")
            try files.put("星环战记.srt")
            let model = form(files, session)
            let queue = session.controller.playlist
            var current = MediaSource(url: files.url("星环战记.mkv"), title: "时轨之门")
            current.subtitleURL = files.url("星环战记.srt")
            let other = MediaSource(url: files.url("雾港的回声.mkv"))
            queue.load(sources: [other, current, MediaSource(url: current.url)])
            queue.setCurrent(current)
            session.controller.adoptOpenedItemForTesting(current)
            queue.setKnownDuration(90, for: current)
            queue.saveNow()
            var starts = 0
            queue.onRequestPlay = { _ in starts += 1 }
            let generation = session.controller.generation
            try await preview(model)
            await model.execute()
            try #require(model.outcome?.kind == .success)
            #expect(session.controller.library.folders.count == 1)
            #expect(model.rows.map(\.name) == ["晴空物语.mkv"])
            #expect(queue.items.map(\.url.lastPathComponent) == ["雾港的回声.mkv", "晴空物语.mkv", "晴空物语.mkv"])
            #expect(queue.currentItem?.subtitleURL?.lastPathComponent == "晴空物语.srt")
            #expect(session.controller.originalSource?.url == queue.currentItem?.url)
            #expect(queue.currentItem?.title == current.title && queue.currentItem?.id == current.id)
            #expect(queue.duration(for: current) == 90)
            let saved = PlaylistStore(fileURL: queue.storageURL, preferences: nil, persistHistory: true)
            #expect(saved.currentItem?.url.lastPathComponent == "晴空物语.mkv")
            await model.undoResult()
            #expect(model.outcome?.kind == .success)
            #expect(model.rows.map(\.name) == ["星环战记.mkv"])
            #expect(queue.items.map(\.url.lastPathComponent) == ["雾港的回声.mkv", "星环战记.mkv", "星环战记.mkv"])
            #expect(queue.currentItem?.subtitleURL?.lastPathComponent == "星环战记.srt")
            #expect(session.controller.originalSource == current)
            saved.reloadFromDisk()
            #expect(saved.currentItem?.url.lastPathComponent == "星环战记.mkv")
            #expect(starts == 0 && session.controller.generation == generation)
            await model.close()
        }
    }

    @Test func l6UnchangedLocalSeriesGetsOnlyMissingChapterFacts() async throws {
        try await withLibrary { files, session, _ in
            let library = session.controller.library
            let db = try #require(library.database)
            let folder = try #require(library.addFolder(files.root))
            // One second of mono PCM. No encoder, player, external helper or real media required.
            let wave = Data([82,73,70,70,100,31,0,0,87,65,86,69,102,109,116,32,16,0,0,0,1,0,1,0,
                             64,31,0,0,64,31,0,0,1,0,8,0,100,97,116,97,64,31,0,0]) + Data(repeating: 128, count: 8000)
            let filesInSeries = (1...4).map { files.url("时轨之门 S01E0\($0).wav") }
            for url in filesInSeries {
                try wave.write(to: url)
                try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: 1_700_000_000)], ofItemAtPath: url.path)
            }
            var probes = 0
            library.metadataProbe = { _ in
                probes += 1
                var metadata = MediaMetadata()
                metadata.fileSize = Int64(wave.count)
                metadata.duration = 1440
                return (metadata, 2, 3)
            }
            await library.scanFolder(folder)
            let retained = try #require(library.item(for: filesInSeries[3]))
            try db.run("INSERT INTO media_chapter_counts(media_id,chapter_count) VALUES(?,7)", [.integer(retained.id)])
            let paths = filesInSeries.map { $0.standardizedFileURL.path }
            let before = await library.watchStates(for: paths)
            #expect(before[paths[0]]?.chapterCount == nil)
            #expect(probes == 4)
            await library.scanFolder(folder)
            await library.waitForPendingPlaybackMetadataProbes()
            let after = await library.watchStates(for: paths)
            #expect(paths.prefix(3).compactMap { after[$0]?.chapterCount } == [0, 0, 0])
            #expect(after[paths[3]]?.chapterCount == 7)
            #expect(probes == 4, "the general metadata probe must not run again")
            #expect(library.item(for: filesInSeries[0])?.duration == 1440)
            #expect(after[paths[0]]?.audioTrackCount == 2)
            #expect(library.history.isEmpty)
            // The same upgrade may be reached through a successful open without another scan.
            let first = try #require(library.item(for: filesInSeries[0]))
            try db.run("DELETE FROM media_chapter_counts WHERE media_id=?", [.integer(first.id)])
            session.controller.noteSuccessfulOpen(MediaSource(url: filesInSeries[0]))
            await library.waitForPendingPlaybackMetadataProbes()
            let reopened = await library.watchStates(for: paths)
            #expect(reopened[paths[0]]?.chapterCount == 0)
            #expect(probes == 4)
        }
    }

    @Test func l7AFileCanDisableButCannotEnableVOD() async throws {
        try await withLibrary { files, _, local in
            let exported = files.state.appendingPathComponent("profile.json")
            let donor = FlayerPreferencesStore(fileURL: files.state.appendingPathComponent("donor.json"),
                                                mediaServerTokens: MemoryMediaServerTokenStore())
            donor.value.vodEnabled = true
            donor.value.resumePlayback = !local.value.resumePlayback
            try donor.export(to: exported)
            try local.importFile(exported)
            #expect(!local.value.vodEnabled)
            #expect(local.value.resumePlayback == donor.value.resumePlayback)
            local.value.vodEnabled = true
            try local.importFile(exported)
            #expect(local.value.vodEnabled)
            donor.value.vodEnabled = false
            try donor.export(to: exported)
            try local.importFile(exported)
            #expect(!local.value.vodEnabled)
        }
    }

    @Test func l8RemovingAnAmbiguityCannotCreateASoleSpecial() {
        let url = URL(fileURLWithPath: "/fixture/星环战记/晴空物语.mkv")
        let file = TitleDetailFile(id: 1, url: url, title: "晴空物语", season: 0, isSpecial: true)
        let normal = TMDBEpisodeDetails(number: 1, name: "时轨之门", runtimeMinutes: 48)
        let duplicate = TMDBEpisodeDetails(number: 1, name: "雾港的回声", runtimeMinutes: nil)
        let remaining = TMDBEpisodeDetails(number: 2, name: "星环战记", runtimeMinutes: 55)
        func match(_ episodes: [TMDBEpisodeDetails]) -> Int? {
            TitleDetailSpecialMatcher.match(files: [file], episodes: episodes, expectedSeasonCount: nil,
                                             seriesTitles: [])[file.id]?.number
        }
        #expect(match([remaining]) == 2)
        #expect(match([normal, duplicate, remaining]) == nil)
        #expect(match([remaining, duplicate, normal]) == nil)
    }

    @Test func l8AmbiguityIsDeterminedBeforeFilteringByRuntime() {
        let url = URL(fileURLWithPath: "/fixture/星环战记/S01/晴空物语.mkv")
        let file = TitleDetailFile(id: 1, url: url, title: "晴空物语", season: 1, duration: 48 * 60)
        let normal = TMDBEpisodeDetails(number: 1, name: "晴空物语", runtimeMinutes: 48)
        let alsoFirst = TMDBEpisodeDetails(number: 1, name: "雾港的回声", runtimeMinutes: nil)
        let other = TMDBEpisodeDetails(number: 2, name: "时轨之门", runtimeMinutes: 55)
        func match(_ episodes: [TMDBEpisodeDetails]) -> Int? {
            SeriesFilmMatcher.classifyByLength(episodeFiles: [file], existingFilmMatches: [:],
                movieCandidates: [], movieDetails: [:], season0Episodes: episodes, claimedSpecialNumbers: [],
                medianEpisodeSeconds: 24 * 60, seriesTitles: ["星环战记"]).promotedSpecialMatches[file.id]?.number
        }
        #expect(match([normal, other]) == 1)
        #expect(match([normal, alsoFirst, other]) == nil)
        #expect(match([other, alsoFirst, normal]) == nil)
        #expect(match([other, TMDBEpisodeDetails(number: 2, name: "时轨之门", runtimeMinutes: nil), normal]) == 1)
    }
}
