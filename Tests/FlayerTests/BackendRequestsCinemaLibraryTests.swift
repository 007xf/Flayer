import Foundation
import Observation
import Testing
@testable import Flayer

@MainActor
@Suite("0.7.0 backend requests: technical facts and private cinema", .serialized)
struct BackendRequestsCinemaLibraryTests {
    private let fm = FileManager.default

    @Test func chapterFactsDistinguishUnknownConfirmedEmptyAndPresent() {
        let legacy: (String?, String?, String?, TitleDetailTechnicalFacts.Resolution?, Int?, Int?) -> TitleDetailTechnicalFacts
            = TitleDetailTechnicalFacts.init(container:videoCodec:audioCodec:resolution:audioTrackCount:subtitleTrackCount:)
        #expect(legacy("mkv", nil, nil, nil, 1, 0).chapterCount == nil)
        #expect(TitleDetailTechnicalFacts(chapterCount: -1).chapterCount == nil)
        #expect(TitleDetailTechnicalFacts(chapterCount: 0).chapterCount == 0)
        #expect(MediaLibrary.storedChapterCount(in: ["chapter_count": .real(1.5)]) == nil)
        #expect(MediaLibrary.storedChapterCount(in: ["chapter_count": .integer(-1)]) == nil)
        var metadata = MediaMetadata()
        #expect(metadata.probedChapterCount == nil)
        metadata.didReadChapters = true
        #expect(metadata.probedChapterCount == 0)
        metadata.chapters = [MediaChapter(id: 1, title: "Intro", start: 0, duration: 30)]
        #expect(metadata.probedChapterCount == 1)
    }

    @Test func legacyV3RemainsReadableAndAcceptsThreeColumnWritesWithoutBackfill() throws {
        let folder = try ArtworkTestSupport.scratchFolder("chapter-v3")
        defer { try? fm.removeItem(at: folder) }
        let url = folder.appendingPathComponent("library.sqlite")
        let old = try SQLiteDatabase(path: url.path)
        try old.execute(MediaLibrary.baseSchema)
        try old.execute(MediaLibrary.v2Schema)
        try old.execute(ArtworkSchema.statements)
        old.userVersion = 3
        try old.execute("CREATE TABLE media_track_counts (media_id INTEGER PRIMARY KEY REFERENCES media(id) ON DELETE CASCADE, audio_count INTEGER, subtitle_count INTEGER)")
        try old.run("INSERT INTO media (id,path,title,last_played) VALUES (1,'/fixture/Estuary.mkv','Estuary',1800000000)")
        try old.run("INSERT INTO media_track_counts VALUES (1,2,0)")
        let before = try old.query("SELECT * FROM media")
        old.close()
        let reader = TitleDetailLocalReader(databaseURL: url, fileExists: { _ in true }, acceptsRemote: { _ in false })
        let title = HomeFixtures.title("Estuary.mkv")
        let prior = try #require(reader.read(title: title, posterFile: nil).playbackFile)
        #expect(prior.technical.audioTrackCount == 2 && prior.technical.chapterCount == nil)
        let library = MediaLibrary(databaseURL: url, drives: RemoteDriveRegistry())
        defer { library.close() }
        let db = try #require(library.database)
        #expect(db.userVersion == 3 && MediaLibrary.schemaVersion == 3)
        #expect(try db.query("SELECT * FROM media") == before)
        #expect(try db.scalarInt("SELECT COUNT(*) FROM media_chapter_counts") == 0)
        try db.run("INSERT OR REPLACE INTO media_track_counts VALUES (1,4,1)")
        try db.run("INSERT INTO media_chapter_counts VALUES (1,0)")
        let revised = try #require(reader.read(title: title, posterFile: nil).playbackFile)
        #expect(revised.technical.audioTrackCount == 4 && revised.technical.chapterCount == 0)
        try db.run("DELETE FROM media WHERE id = 1")
        #expect(try db.scalarInt("SELECT COUNT(*) FROM media_chapter_counts") == 0)
    }

    @Test func chapterDetailsAndBatchWatchUseTheExistingProbeAndRespectEngineFacts() async throws {
        let root = try ArtworkTestSupport.scratchFolder("chapter-probe")
        defer { try? fm.removeItem(at: root) }
        let library = MediaLibrary(databaseURL: root.appendingPathComponent("library.sqlite"), drives: RemoteDriveRegistry())
        defer { library.close() }
        let url = root.appendingPathComponent("Harbor Echo (2021).mkv")
        try Data([1, 2, 3]).write(to: url)
        let source = MediaSource(url: url, kind: .file)
        var probes = 0
        library.metadataProbe = { _ in
            probes += 1
            var metadata = MediaMetadata()
            metadata.title = "Harbor Echo"
            metadata.duration = 1900
            metadata.chapters = [MediaChapter(id: 1, title: "One", start: 0, duration: 30),
                                 MediaChapter(id: 2, title: "Two", start: 30, duration: 1870)]
            return (metadata, 4, 3)
        }
        library.noteOpened(source: source)
        await library.waitForPendingPlaybackMetadataProbes()
        let reader = TitleDetailLocalReader(databaseURL: library.databaseURL, fileExists: { _ in true },
                                            acceptsRemote: { _ in false })
        let wall = HomeModelBuilder(fileExists: { _ in true }, acceptsRemote: { _ in false })
            .build(rows: HomeLibraryReader(databaseURL: library.databaseURL).rows())
        let title = try #require(wall.allTitles.first)
        #expect(reader.read(title: title, posterFile: nil).playbackFile?.technical.chapterCount == 2)
        let tracks: [FlayerTrack] = [.init(id: .init(kind: .audio, raw: "1"), title: "Original")]
        library.recordTrackCounts(for: source, tracks: tracks, chapterCount: 7)
        library.recordTrackCounts(for: source, tracks: tracks)
        library.noteOpened(source: source)
        await library.waitForPendingPlaybackMetadataProbes()
        let result = try #require(reader.read(title: title, posterFile: nil).playbackFile)
        #expect(result.technical.chapterCount == 7 && result.technical.audioTrackCount == 1)
        let path = url.standardizedFileURL.path
        let before = library.watchStateQueryCount
        let batch = await library.watchStates(for: [path, path])
        #expect(batch[path]?.chapterCount == 7)
        #expect(library.watchStateQueryCount == before + 1 && library.watchStateMainThreadQueryCount == 0)
        #expect(probes == 1)
    }

    @Test func lateProbeDoesNotReplacePlaybackChaptersOrInventUnknownZero() async throws {
        let root = try ArtworkTestSupport.scratchFolder("chapter-race")
        defer { try? fm.removeItem(at: root) }
        let library = MediaLibrary(databaseURL: root.appendingPathComponent("library.sqlite"), drives: RemoteDriveRegistry())
        defer { library.close() }
        library.metadataProbe = { source in
            var metadata = MediaMetadata()
            metadata.didReadChapters = source.url.lastPathComponent != "Unknown.mkv"
            metadata.duration = 1500
            return (metadata, 5, 3)
        }
        let files = ["Engine.mkv", "Empty.mkv", "Unknown.mkv", "ChaptersOnly.mkv"].map { MediaSource(url: root.appendingPathComponent($0), kind: .file) }
        for file in files { library.noteOpened(source: file) }
        library.recordTrackCounts(for: files[0], tracks: [.init(id: .init(kind: .audio, raw: "1"), title: "One")], chapterCount: 12)
        // It is possible for the engine to deliver chapters before any tracks.
        // The scheduled probe will fill in audio/subtitle facts, not erase these chapters.
        library.recordTrackCounts(for: files[3], tracks: [], chapterCount: 8)
        await library.waitForPendingPlaybackMetadataProbes()
        let paths = files.map { $0.url.standardizedFileURL.path }
        let batch = await library.watchStates(for: paths)
        #expect(batch[paths[0]]?.chapterCount == 12 && batch[paths[0]]?.audioTrackCount == 1)
        #expect(batch[paths[1]]?.chapterCount == 0)
        #expect(batch[paths[2]] != nil && batch[paths[2]]?.chapterCount == nil)
        #expect(batch[paths[3]]?.chapterCount == 8 && batch[paths[3]]?.audioTrackCount == 5)
    }

    @Test func driveDetailUsesOnlySuppliedWatchState() throws {
        let url = try #require(URL(string: "https://drive.example/Harbor/S01/Harbor.S01E01.mkv"))
        let file = NetworkShareEntry(url: url, name: "Harbor.S01E01.mkv", kind: .media, size: 5000, modified: nil)
        for chapters in [nil, 0, 9] as [Int?] {
            let input = DriveTitleDetailSource.Input(driveName: "Test", folderNames: ["Harbor","S01"],
                entries: [file], clicked: file, stableURL: { $0.url },
                watch: { _ in DriveWatchState(audioTrackCount: 2, chapterCount: chapters) })
            let pinned = try #require(DriveTitleDetailSource.make(input)?.pinnedFile)
            #expect(pinned.technical.chapterCount == chapters && pinned.technical.audioTrackCount == 2)
        }
    }

    @Test func explicitCategoryIsNotInferredEvenWhenEqualAndSupportsCollections() throws {
        let rows = (1...2).map { part in
            CinemaEntry(id: "part\(part)", title: "Film \(part)", year: 2010 + part, isFilm: true,
                        providerID: "tmdb:movie:\(part)", collectionIDs: ["5"], collectionNames: ["Saga"])
        }
        var input = CinemaCatalogInput(entries: [rows[0]])
        let automatic = try #require(CinemaCatalogBuilder.build(input).allTitles.first)
        #expect(!automatic.hasCustomCategory && automatic.customCategory == nil)
        let old = try JSONEncoder().encode(automatic)
        #expect(try JSONDecoder().decode(CinemaTitle.self, from: old).customCategory == nil)
        input.preferences[automatic.id] = CinemaTitlePreference(titleID: automatic.id, category: automatic.category)
        let manual = try #require(CinemaCatalogBuilder.build(input).allTitles.first)
        #expect(manual.hasCustomCategory && manual.customCategory == automatic.category)
        input.entries = rows
        let grouped = try #require(CinemaCatalogBuilder.build(input).allTitles.first)
        #expect(grouped.memberFilms.count == 2 && !grouped.hasCustomCategory)
        input.preferences[grouped.id] = CinemaTitlePreference(titleID: grouped.id, category: .documentary)
        let pinned = try #require(CinemaCatalogBuilder.build(input).allTitles.first)
        #expect(pinned.category == .documentary && pinned.customCategory == .documentary && pinned.hasCustomCategory)
        input.preferences[grouped.id]?.customCategory = nil
        let restored = try #require(CinemaCatalogBuilder.build(input).allTitles.first)
        #expect(restored.category == .collection && !restored.hasCustomCategory)
    }

    @Test func originAndLookupNeverGuessTMDBOrMarkAnUntriedPlaceholderFailed() {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        #expect(PosterLookupFacts(source: .sidecar, provider: "", usedNFO: true).cinemaOrigin == .localNFO)
        #expect(PosterLookupFacts(source: .sidecar, provider: "").cinemaOrigin == .localImage)
        #expect(PosterLookupFacts(source: .embedded, provider: "", usedNFO: true).cinemaOrigin == .localImage)
        #expect(PosterLookupFacts(source: .user, provider: "tmdb").cinemaOrigin == .localImage)
        #expect(PosterLookupFacts(source: .online, provider: "TMDB").cinemaOrigin == .tmdb)
        let other = PosterLookupFacts(source: .online, provider: "tvmaze")
        #expect(other.cinemaOrigin == nil && other.cinemaOnlineState == .found)
        let empty = PosterLookupFacts(source: .generated, provider: "", stamp: "g4|abc|nt", fetchedAt: now)
        #expect(empty.cinemaOrigin == CinemaArtworkOrigin.none && empty.cinemaOnlineState == .notTried)
        for code in ["mt", "mf", "et", "ef", "pt", "pf"] {
            let tried = PosterLookupFacts(source: .generated, provider: "", stamp: "g4|abc|\(code)", fetchedAt: now)
            #expect(tried.cinemaOnlineState == .failed(now))
        }
    }

    private actor Provider: ArtworkProvider {
        nonisolated let identifier = "tmdb"
        private(set) var calls = 0
        func poster(for query: ArtworkQuery) async throws -> ProviderPoster? {
            calls += 1
            guard calls > 1 else { return nil }
            return ProviderPoster(data: ArtworkTestSupport.jpeg(), provider: identifier, providerID: "42", expiresAt: nil)
        }
    }

    private final class Change: @unchecked Sendable {
        private let lock = NSLock()
        private var changed = false
        func signal() { lock.withLock { changed = true } }
        var value: Bool { lock.withLock { changed } }
    }

    private func waitForPosters(_ posters: FlayerPosterStore) async throws {
        let deadline = ContinuousClock.now + .seconds(8)
        while !posters.isIdle && ContinuousClock.now < deadline { try await Task.sleep(nanoseconds: 5_000_000) }
        try #require(posters.isIdle)
    }

    @Test func storedMissRespectsHomeGateBeforeSubscriptionAndExpiresOnManualDecision() async throws {
        let root = try ArtworkTestSupport.scratchFolder("cinema-lookup-gate")
        defer { try? fm.removeItem(at: root) }
        let drives = RemoteDriveRegistry()
        let library = MediaLibrary(databaseURL: root.appendingPathComponent("library.sqlite"), drives: drives)
        defer { library.close() }
        let db = try #require(library.artworkStore)
        let provider = Provider()
        let producer = ArtworkProducer(tools: .init(ffprobe: nil, ffmpeg: nil), providers: [provider],
                                       onlineEnabled: true, sampleFrames: false)
        let resolver = ArtworkResolver(store: db, producer: producer, drives: drives)
        let posters = FlayerPosterStore(artworkStore: db, resolver: resolver, isPassive: false)
        defer { posters.discardHistory() }
        let art = CinemaArtworkService(posters: posters, allowsOnlineEnrichment: { true }, isPassive: false,
                                       artworkDirectories: library.artworkDirectories, remoteFetcher: { _ in nil })
        let date = Date(timeIntervalSince1970: 1_800_000_000)
        var film = CinemaEntry(id: "test", title: "Harbor", year: 2020, isFilm: true,
                               stableURL: root.appendingPathComponent("Harbor.2020.mkv"))
        film.storedPosterFacts = PosterLookupFacts(source: .miss, provider: "", fetchedAt: date)
        var title = CinemaTitle(id: "film", title: film.title, year: 2020, category: .movie, entries: [film])
        let key = try #require(title.asHomeTitle()?.key)
        art.register(title)
        let changed = Change()
        let disabled = withObservationTracking { art.onlineLookupState(for: title.id) } onChange: { changed.signal() }
        #expect(disabled == .disabled)
        art.retryOnlineLookup(for: title.id)
        posters.onlineActive = true
        #expect(changed.value && art.onlineLookupState(for: title.id) == .failed(date))
        title.entries[0].identityKey = HomeModelBuilder.networkKeyPrefix + "fixture"
        art.register(title)
        #expect(art.onlineLookupState(for: title.id) == .disabled)
        art.retryOnlineLookup(for: title.id)
        title.entries[0].identityKey = key
        art.register(title)
        let invalidated = Change()
        let miss = withObservationTracking { art.onlineLookupState(for: title.id) } onChange: { invalidated.signal() }
        #expect(miss == .failed(date))
        let chosen = try ArtworkImageNormalizer.normalize(ArtworkTestSupport.png(width: 300, height: 450, seed: 2))
        try db.setUserImage(chosen, key: key)
        posters.invalidate(key: key)
        #expect(invalidated.value && art.onlineLookupState(for: title.id) == .notTried)
        art.retryOnlineLookup(for: title.id)
        title.entries[0].storedPosterFacts = PosterLookupFacts(source: .user, provider: "")
        art.replaceCatalog([title])
        #expect(art.artworkOrigin(for: title.id) == .localImage)
        #expect(art.onlineLookupState(for: title.id) == .notTried)
        #expect(posters.pipelinesStarted == 0 && posters.decodes == 0)
        let calls = await provider.calls
        #expect(calls == 0)
    }

    @Test func invalidationFencesStoredOriginsAndMissesUntilFreshFactsArrive() throws {
        let root = try ArtworkTestSupport.scratchFolder("cinema-poster-fences")
        defer { try? fm.removeItem(at: root) }
        let drives = RemoteDriveRegistry()
        let library = MediaLibrary(databaseURL: root.appendingPathComponent("library.sqlite"), drives: drives)
        defer { library.close() }
        let db = try #require(library.artworkStore)
        let producer = ArtworkProducer(tools: .init(ffprobe: nil, ffmpeg: nil), providers: [],
                                       onlineEnabled: true, sampleFrames: false)
        let resolver = ArtworkResolver(store: db, producer: producer, drives: drives)
        let posters = FlayerPosterStore(artworkStore: db, resolver: resolver, isPassive: false)
        defer { posters.discardHistory() }
        posters.onlineActive = true
        let art = CinemaArtworkService(posters: posters, allowsOnlineEnrichment: { true }, isPassive: false,
                                       artworkDirectories: library.artworkDirectories, remoteFetcher: { _ in nil })
        let date = Date(timeIntervalSince1970: 1_800_000_001)
        let poster = root.appendingPathComponent("poster.jpg")
        func film(_ key: String, _ source: ArtworkSource) -> CinemaTitle {
            var entry = CinemaEntry(id: key, title: key, isFilm: true, posterURL: poster,
                                    identityKey: key, stableURL: root.appendingPathComponent(key + ".mkv"))
            entry.storedPosterFacts = PosterLookupFacts(source: source, provider: "tmdb", stamp: "g4|x|mt", fetchedAt: date)
            return CinemaTitle(id: key, title: key, category: .movie, entries: [entry], posterURL: poster)
        }
        var online = film("Harbor", .online)
        let generated = film("Plain", .generated)
        let miss = film("Sky", .miss)
        art.replaceCatalog([online, generated, miss])
        #expect(art.artworkOrigin(for: online.id) == .tmdb && art.onlineLookupState(for: online.id) == .found)
        #expect(art.artworkOrigin(for: generated.id) == CinemaArtworkOrigin.none)
        #expect(art.onlineLookupState(for: generated.id) == .failed(date))
        let beforeDecision = posters.lookupRevision
        posters.invalidate(key: online.id)
        #expect(art.artworkOrigin(for: online.id) == nil && art.onlineLookupState(for: online.id) == .notTried)
        #expect(art.onlineLookupState(for: generated.id) == .failed(date))
        posters.invalidate(key: generated.id)
        #expect(art.artworkOrigin(for: generated.id) == nil && art.onlineLookupState(for: generated.id) == .notTried)
        online.isPinned = true
        art.replaceCatalog([online, generated, miss])
        #expect(art.artworkOrigin(for: online.id) == nil)
        let stale = film(online.id, .generated)
        art.replaceCatalog([stale, generated, miss], readAt: beforeDecision)
        #expect(art.artworkOrigin(for: online.id) == nil)
        let manual = film(online.id, .user)
        art.replaceCatalog([manual, generated, miss])
        #expect(art.artworkOrigin(for: manual.id) == .localImage)
        let invalidated = Change()
        let state = withObservationTracking { art.onlineLookupState(for: miss.id) } onChange: { invalidated.signal() }
        #expect(state == .failed(date))
        posters.invalidateAll()
        #expect(invalidated.value && art.onlineLookupState(for: miss.id) == .notTried)
        #expect(art.artworkOrigin(for: manual.id) == nil)
        art.replaceCatalog([manual, generated, miss])
        #expect(art.onlineLookupState(for: miss.id) == .notTried)
        art.replaceCatalog([online, generated, miss])
        #expect(art.artworkOrigin(for: online.id) == .tmdb && art.onlineLookupState(for: online.id) == .found)
        #expect(posters.pipelinesStarted == 0 && posters.decodes == 0)
    }

    enum R8Route: CaseIterable, Sendable {
        case local, collection, offline, offlineCollection, matchingOff, historyOff, enrichmentOff, passive
    }
    enum R8Moment: CaseIterable, Sendable {
        case before, all, key, fresh, unchanged, unchangedAfterFresh
    }

    // Each argument pair is an independent cell of the R8 table. A live Home
    // result is exercised separately below; here "fresh" is a new catalogue row.
    @Test(arguments: R8Route.allCases, R8Moment.allCases)
    func r8CatalogueCells(route: R8Route, moment: R8Moment) async throws {
        let root = try ArtworkTestSupport.scratchFolder("cinema-r8-table")
        defer { try? fm.removeItem(at: root) }
        let drives = RemoteDriveRegistry()
        let library = MediaLibrary(databaseURL: root.appendingPathComponent("library.sqlite"), drives: drives)
        defer { library.close() }
        let db = try #require(library.artworkStore)
        let provider = Provider()
        let producer = ArtworkProducer(tools: .init(ffprobe: nil, ffmpeg: nil), providers: [provider],
                                       onlineEnabled: true, sampleFrames: false)
        let resolver = ArtworkResolver(store: db, producer: producer, drives: drives)
        let posters = FlayerPosterStore(artworkStore: db, resolver: resolver, isPassive: false)
        defer { posters.discardHistory() }
        posters.onlineActive = route != .matchingOff
        posters.recordsHistory = route != .historyOff
        let art = CinemaArtworkService(posters: posters, allowsOnlineEnrichment: { route != .enrichmentOff },
                                       isPassive: route == .passive, artworkDirectories: library.artworkDirectories,
                                       remoteFetcher: { _ in Issue.record("Unexpected remote artwork request"); return nil })
        let collection = route == .collection || route == .offlineCollection
        let offline = route == .offline || route == .offlineCollection
        let runnable = route == .local || route == .collection
        let fenced = runnable && (moment == .all || moment == .key || moment == .unchanged)
        let fresh = moment == .fresh || moment == .unchangedAfterFresh
        let key = "Harbor"
        let date = Date(timeIntervalSince1970: 1_800_000_003)
        let fixtures: [(PosterLookupFacts, CinemaArtworkOrigin, CinemaOnlineLookupState)] = [
            (.init(source: .sidecar, provider: "", usedNFO: true), .localNFO, .notTried),
            (.init(source: .embedded, provider: ""), .localImage, .notTried),
            (.init(source: .online, provider: "tmdb"), .tmdb, .found),
            (.init(source: .generated, provider: "", stamp: "g4|x|mt", fetchedAt: date), .none, .failed(date))
        ]
        func title(_ facts: PosterLookupFacts) -> CinemaTitle {
            let url = root.appendingPathComponent("poster.jpg")
            var entry = CinemaEntry(id: "file", sourceID: "disk", title: key, isFilm: true, posterURL: url,
                                    identityKey: key, stableURL: root.appendingPathComponent("Harbor.mkv"))
            entry.storedPosterFacts = facts
            if offline { entry.availability = collection ? .unavailable : .offlineVolume(volumeName: "Drive") }
            let film = CinemaTitle(id: "film", title: key, category: .movie, entries: [entry], posterURL: url)
            guard collection else { return film }
            var other = CinemaEntry(id: "other", sourceID: "otherDisk", title: "Other", isFilm: true,
                                    identityKey: "Other", stableURL: root.appendingPathComponent("Other.mkv"))
            other.availability = .offlineVolume(volumeName: "Other")
            let child = CinemaTitle(id: "otherFilm", title: "Other", category: .movie, entries: [other])
            return CinemaTitle(id: "set", title: "Saga", category: .collection, entries: [other, entry],
                               primaryEntryID: other.id, posterURL: url, memberFilms: [child, film])
        }
        for (facts, origin, state) in fixtures {
            var item = title(facts)
            if offline { #expect(item.asHomeTitle() == nil) }
            else { #expect(item.asHomeTitle()?.key == key) }
            art.replaceCatalog([item])
            let before = posters.lookupRevision
            switch moment {
            case .before: break
            case .all: posters.invalidateAll()
            case .key, .unchanged, .fresh, .unchangedAfterFresh: posters.invalidate(key: key)
            }
            if fresh {
                item = title(.init(source: .user, provider: ""))
                art.replaceCatalog([item], readAt: before)
            }
            if moment == .unchanged || moment == .unchangedAfterFresh {
                item.isPinned = true
                art.register(item)
                art.replaceCatalog([item])
            }
            let expectedOrigin: CinemaArtworkOrigin? = fenced ? nil : (fresh ? .localImage : origin)
            let expectedState: CinemaOnlineLookupState
            if !runnable && !offline { expectedState = .disabled }
            else if fenced || fresh { expectedState = .notTried }
            else if offline && state == .failed(date) { expectedState = .disabled }
            else { expectedState = state }
            #expect(art.artworkOrigin(for: item.id) == expectedOrigin)
            #expect(art.onlineLookupState(for: item.id) == expectedState)
            #expect(posters.pipelinesStarted == 0 && posters.decodes == 0)
            art.retryOnlineLookup(for: item.id)
            if expectedState == .failed(date) {
                // Last fixture only: an explicitly retried, eligible stored miss.
                #expect(posters.pipelinesStarted == 1)
                try await waitForPosters(posters)
            } else {
                #expect(posters.pipelinesStarted == 0 && posters.decodes == 0)
            }
        }
        let calls = await provider.calls
        if !runnable || moment != .before { #expect(calls == 0) }
    }

    @Test(arguments: [false, true], [false, true])
    func r8LiveHomeFactReleasesFenceAndSurvivesRefresh(collection: Bool, all: Bool) async throws {
        let root = try ArtworkTestSupport.scratchFolder("cinema-r8-live")
        defer { try? fm.removeItem(at: root) }
        let drives = RemoteDriveRegistry()
        let library = MediaLibrary(databaseURL: root.appendingPathComponent("library.sqlite"), drives: drives)
        defer { library.close() }
        let db = try #require(library.artworkStore)
        let producer = ArtworkProducer(tools: .init(ffprobe: nil, ffmpeg: nil), providers: [],
                                       onlineEnabled: true, sampleFrames: false)
        let resolver = ArtworkResolver(store: db, producer: producer, drives: drives)
        let posters = FlayerPosterStore(artworkStore: db, resolver: resolver, isPassive: false)
        posters.onlineActive = true
        defer { posters.discardHistory() }
        let art = CinemaArtworkService(posters: posters, allowsOnlineEnrichment: { true }, isPassive: false,
                                       artworkDirectories: library.artworkDirectories, remoteFetcher: { _ in nil })
        let url = root.appendingPathComponent("poster.jpg")
        let key = "Harbor"
        var entry = CinemaEntry(id: "entry", sourceID: "disk", title: key, isFilm: true, posterURL: url,
                                identityKey: key, stableURL: root.appendingPathComponent("Harbor.mkv"))
        entry.storedPosterFacts = .init(source: .online, provider: "tmdb")
        let film = CinemaTitle(id: "film", title: key, category: .movie, entries: [entry], posterURL: url)
        var title = collection ? CinemaTitle(id: "set", title: "Saga", category: .collection,
                                             entries: [entry], posterURL: url, memberFilms: [film]) : film
        art.replaceCatalog([title])
        let start = posters.lookupRevision
        if all { posters.invalidateAll() } else { posters.invalidate(key: key) }
        #expect(art.artworkOrigin(for: title.id) == nil)
        #expect(art.onlineLookupState(for: title.id) == .notTried)
        let observed = Change()
        withObservationTracking { _ = art.artworkOrigin(for: title.id) } onChange: { observed.signal() }
        posters.isPassive = true
        #expect(observed.value && art.artworkOrigin(for: title.id) == .tmdb)
        #expect(art.onlineLookupState(for: title.id) == .disabled)
        posters.isPassive = false
        #expect(art.artworkOrigin(for: title.id) == nil)
        #expect(posters.pipelinesStarted == 0 && posters.decodes == 0)
        let image = try ArtworkImageNormalizer.normalize(ArtworkTestSupport.png(width: 300, height: 450, seed: 2))
        try db.setUserImage(image, key: key)
        let stream = art.updates(for: title, pixelWidth: 80)
        let collector = Task { for await _ in stream { if Task.isCancelled { break } } }
        defer { collector.cancel() }
        try await waitForPosters(posters)
        #expect(art.artworkOrigin(for: title.id) == .localImage)
        #expect(art.onlineLookupState(for: title.id) == .notTried)
        title.isPinned = true
        art.replaceCatalog([title], readAt: start)
        #expect(art.artworkOrigin(for: title.id) == .localImage)
        #expect(art.onlineLookupState(for: title.id) == .notTried)
        art.retryOnlineLookup(for: title.id)
        #expect(posters.pipelinesStarted == 1)

        // An unrelated curated title may have the very same identity key.
        let vod = CinemaEntry.vod(.init(titleKey: key, title: "Sky", isFilm: true, posterURL: nil))
        let creator = CinemaEntry.creator(.init(feedID: UUID(), feedName: "Feed", itemID: "item",
                                                title: "Sky", hasMedia: true, canOpenOriginal: false))
        let curated = [CinemaTitle(id: "vod", title: vod.title, category: .movie, entries: [vod]),
                       CinemaTitle(id: "creator", title: creator.title, category: .creatorVideo, entries: [creator])]
        art.replaceCatalog(curated)
        for item in curated {
            #expect(art.artworkOrigin(for: item.id) == CinemaArtworkOrigin.none)
            #expect(art.onlineLookupState(for: item.id) == .notTried)
            art.retryOnlineLookup(for: item.id)
        }
        #expect(posters.pipelinesStarted == 1)
    }

    @Test func r8RegisterUsesCurrentRevisionAndLateLockedMatchWins() throws {
        let root = try ArtworkTestSupport.scratchFolder("cinema-r8-register")
        defer { try? fm.removeItem(at: root) }
        let drives = RemoteDriveRegistry()
        let library = MediaLibrary(databaseURL: root.appendingPathComponent("library.sqlite"), drives: drives)
        defer { library.close() }
        let db = try #require(library.artworkStore)
        let producer = ArtworkProducer(tools: .init(ffprobe: nil, ffmpeg: nil), providers: [],
                                       onlineEnabled: true, sampleFrames: false)
        let resolver = ArtworkResolver(store: db, producer: producer, drives: drives)
        let posters = FlayerPosterStore(artworkStore: db, resolver: resolver, isPassive: false)
        defer { posters.discardHistory() }
        posters.onlineActive = true
        let art = CinemaArtworkService(posters: posters, allowsOnlineEnrichment: { true }, isPassive: false,
                                       artworkDirectories: library.artworkDirectories, remoteFetcher: { _ in nil })
        let key = "Harbor"
        let url = root.appendingPathComponent("poster.jpg")
        var entry = CinemaEntry(id: "film", sourceID: "disk", title: key, isFilm: true, posterURL: url,
                                identityKey: key, stableURL: root.appendingPathComponent("Harbor.mkv"))
        entry.storedPosterFacts = .init(source: .sidecar, provider: "", usedNFO: true)
        var title = CinemaTitle(id: "film", title: key, category: .movie, entries: [entry], posterURL: url)
        posters.invalidateAll()
        art.register(title)
        #expect(art.artworkOrigin(for: title.id) == .localNFO)
        posters.invalidate(key: key)
        title.isPinned = true
        art.register(title)
        #expect(art.artworkOrigin(for: title.id) == nil)
        title.entries[0].storedPosterFacts = .init(source: .embedded, provider: "")
        art.register(title)
        #expect(art.artworkOrigin(for: title.id) == .localImage)
        let start = posters.lookupRevision
        posters.invalidate(key: key)
        title.entries[0].storedPosterFacts = .init(source: .online, provider: "tmdb", userLocked: true)
        art.replaceCatalog([title], readAt: start)
        #expect(art.artworkOrigin(for: title.id) == .tmdb)
        #expect(art.onlineLookupState(for: title.id) == .found)
        art.retryOnlineLookup(for: title.id)
        #expect(posters.pipelinesStarted == 0 && posters.decodes == 0)
    }

    @Test func retryUsesTheBoundedExistingPipelineAndOnlyRepeatsARealFailureOnce() async throws {
        let root = try ArtworkTestSupport.scratchFolder("cinema-retry")
        defer { try? fm.removeItem(at: root) }
        let drives = RemoteDriveRegistry()
        let library = MediaLibrary(databaseURL: root.appendingPathComponent("library.sqlite"), drives: drives)
        defer { library.close() }
        let db = try #require(library.artworkStore)
        let provider = Provider()
        var producer = ArtworkProducer(tools: .init(ffprobe: nil, ffmpeg: nil), providers: [provider],
                                       onlineEnabled: true, sampleFrames: false)
        producer.embeddedCover = { _, _ in nil }
        let resolver = ArtworkResolver(store: db, producer: producer, drives: drives)
        let posters = FlayerPosterStore(artworkStore: db, resolver: resolver, maximumConcurrentPipelines: 1, isPassive: false)
        posters.onlineActive = true
        let art = CinemaArtworkService(posters: posters, allowsOnlineEnrichment: { true }, isPassive: false,
                                       artworkDirectories: library.artworkDirectories, remoteFetcher: { _ in nil })
        let film = CinemaEntry(id: "test", title: "Quiet Salt", year: 2020, isFilm: true,
                               stableURL: root.appendingPathComponent("Quiet Salt (2020).mkv"))
        let title = CinemaTitle(id: "film", title: film.title, year: 2020, category: .movie, entries: [film])
        let stream = art.updates(for: title, pixelWidth: 80)
        let collector = Task { for await _ in stream { if Task.isCancelled { break } } }
        defer { collector.cancel(); posters.discardHistory() }
        try await waitForPosters(posters)
        guard case .failed = art.onlineLookupState(for: title.id) else { Issue.record("Expected a real miss"); return }
        let first = await provider.calls
        #expect(first == 1)
        posters.onlineActive = false
        #expect(art.onlineLookupState(for: title.id) == .disabled)
        art.retryOnlineLookup(for: title.id)
        posters.onlineActive = true
        posters.recordsHistory = false
        art.retryOnlineLookup(for: title.id)
        posters.recordsHistory = true
        #expect(posters.pipelinesStarted == 1)
        let changed = Change()
        withObservationTracking {
            _ = art.onlineLookupState(for: title.id)
            _ = art.artworkOrigin(for: title.id)
        } onChange: { changed.signal() }
        art.retryOnlineLookup(for: title.id)
        art.retryOnlineLookup(for: title.id)
        try await waitForPosters(posters)
        let second = await provider.calls
        #expect(second == 2 && changed.value)
        #expect(art.onlineLookupState(for: title.id) == .found && art.artworkOrigin(for: title.id) == .tmdb)
        art.retryOnlineLookup(for: title.id)
        #expect(posters.pipelinesStarted == 2)
    }

    private actor Remote {
        private(set) var calls = 0
        func data() -> Data? {
            calls += 1
            return calls == 1 ? nil : ArtworkTestSupport.jpeg(width: 100, height: 150)
        }
    }

    @Test func directFetchRetryIsCoalescedAndNeverInventsAnOrigin() async throws {
        let root = try ArtworkTestSupport.scratchFolder("cinema-direct-retry")
        defer { try? fm.removeItem(at: root) }
        let remote = Remote()
        let posters = FlayerPosterStore(artworkStore: nil, resolver: nil, isPassive: false)
        let art = CinemaArtworkService(posters: posters, allowsOnlineEnrichment: { true }, isPassive: false,
                                       artworkDirectories: .beside(databaseURL: root.appendingPathComponent("empty.db")),
                                       remoteFetcher: { _ in await remote.data() })
        let url = try #require(URL(string: "https://images.example.org/film.jpg"))
        let vod = CinemaVODSnapshot(titleKey: "film", title: "Harbor", isFilm: true, posterURL: url)
        let title = CinemaTitle(id: "v", title: vod.title, category: .movie, entries: [.vod(vod)], posterURL: url)
        for await _ in art.updates(for: title) { Issue.record("Miss must not deliver an image") }
        let failure = art.onlineLookupState(for: title.id)
        guard case .failed = failure else { Issue.record("Missing failure date"); return }
        var refreshed = title
        refreshed.watchProgress = 0.7
        refreshed.isPinned = true
        art.replaceCatalog([refreshed])
        #expect(art.onlineLookupState(for: title.id) == failure)
        art.retryOnlineLookup(for: title.id)
        art.retryOnlineLookup(for: title.id)
        await art.waitForRemoteRetries()
        let calls = await remote.calls
        #expect(calls == 2)
        #expect(art.onlineLookupState(for: title.id) == .found && art.artworkOrigin(for: title.id) == nil)
        #expect(!art.start(for: title).showsPlaceholder)
        art.clearRemoteCache()
        #expect(art.onlineLookupState(for: title.id) == .notTried)
        #expect(art.artworkOrigin(for: title.id) == nil && art.start(for: title).showsPlaceholder)
    }

    @Test func ownerAndVODGatesDoNotStartStoreOrNetworkOnStatusReads() async throws {
        let root = try ArtworkTestSupport.scratchFolder("cinema-gates")
        defer { try? fm.removeItem(at: root) }
        let remote = Remote()
        let drives = RemoteDriveRegistry()
        let library = MediaLibrary(databaseURL: root.appendingPathComponent("library.sqlite"), drives: drives)
        defer { library.close() }
        let cinema = try CinemaStore(path: library.databaseURL.path, artworkDirectories: library.artworkDirectories)
        let prefs = FlayerPreferencesStore(fileURL: root.appendingPathComponent("prefs.json"),
                                           mediaServerTokens: MemoryMediaServerTokenStore())
        let posters = FlayerPosterStore(artworkStore: nil, resolver: nil, isPassive: false)
        let art = CinemaArtworkService(posters: posters, allowsOnlineEnrichment: { true }, isPassive: false,
                                       artworkDirectories: library.artworkDirectories, remoteFetcher: { _ in await remote.data() })
        var opens = 0
        let service = CinemaService(library: library, store: cinema,
                                    volumeMonitor: CinemaVolumeMonitor(notificationCenter: NotificationCenter()),
                                    artwork: art, preferencesProvider: { prefs }, drivesProvider: { drives },
                                    mountedSharesProvider: { [] }, vodStoreProvider: { opens += 1; return nil })
        let url = try #require(URL(string: "https://images.example.org/example.jpg"))
        let vod = CinemaVODSnapshot(titleKey: "v", title: "Cinema", isFilm: true, posterURL: url)
        let title = CinemaTitle(id: "test", title: vod.title, category: .movie, entries: [.vod(vod)], posterURL: url)
        art.register(title)
        prefs.value.persistHistory = true
        OnlinePosterConsentFixture.accept(prefs)
        prefs.value.cinema.onlineEnrichment = true
        prefs.value.vodEnabled = false
        #expect(service.onlineLookupState(for: title.id) == .disabled)
        prefs.value.vodEnabled = true
        for index in 0..<3 {
            prefs.value.persistHistory = index != 0
            prefs.value.onlinePosterMatching = index != 1
            prefs.value.cinema.onlineEnrichment = index != 2
            #expect(service.onlineLookupState(for: title.id) == .disabled)
            service.retryOnlineLookup(for: title.id)
            for await _ in art.updates(for: title) { Issue.record("Disabled gate returned artwork") }
        }
        prefs.value.cinema.onlineEnrichment = true
        // The owner has no VOD store. An enabled preference alone is insufficient.
        #expect(service.onlineLookupState(for: title.id) == .disabled)
        #expect(service.artworkOrigin(for: title.id) == nil && opens == 0)
        var rotated = title
        rotated.posterURL = try #require(URL(string: "https://images.example.org/replacement.jpg"))
        for await _ in art.updates(for: rotated) { Issue.record("A changed URL must not bypass the VOD store") }
        let calls = await remote.calls
        #expect(opens > 0 && calls == 0)
        #expect(service.onlineLookupState(for: title.id) == .disabled)
    }

    @Test func disabledVODStoreRefusesPassiveLookupAndRetryWithoutOpeningProvider() async throws {
        let root = try ArtworkTestSupport.scratchFolder("cinema-vod-passive")
        defer { try? fm.removeItem(at: root) }
        let remote = Remote()
        let drives = RemoteDriveRegistry()
        let library = MediaLibrary(databaseURL: root.appendingPathComponent("library.sqlite"), drives: drives)
        defer { library.close() }
        let cinema = try CinemaStore(path: library.databaseURL.path, artworkDirectories: library.artworkDirectories)
        let prefs = FlayerPreferencesStore(fileURL: root.appendingPathComponent("prefs.json"),
                                           mediaServerTokens: MemoryMediaServerTokenStore())
        prefs.value.persistHistory = true
        OnlinePosterConsentFixture.accept(prefs)
        prefs.value.cinema.onlineEnrichment = true
        prefs.value.vodEnabled = true
        let owner = FlayerPreferencesStore(fileURL: root.appendingPathComponent("vod.json"),
                                           mediaServerTokens: MemoryMediaServerTokenStore())
        owner.value.vodEnabled = false
        let vod = VodStore(preferences: { owner }, library: library, automaticSourceMaintenance: false)
        let posters = FlayerPosterStore(artworkStore: nil, resolver: nil, isPassive: false)
        let art = CinemaArtworkService(posters: posters, allowsOnlineEnrichment: { true }, isPassive: false,
                                       artworkDirectories: library.artworkDirectories, remoteFetcher: { _ in await remote.data() })
        var opens = 0
        let service = CinemaService(library: library, store: cinema,
                                    volumeMonitor: CinemaVolumeMonitor(notificationCenter: NotificationCenter()),
                                    artwork: art, preferencesProvider: { prefs }, drivesProvider: { drives },
                                    mountedSharesProvider: { [] }, vodStoreProvider: { opens += 1; return vod },
                                    vodLookupEnabled: { vod.isEnabled })
        let url = try #require(URL(string: "https://images.example.org/title.jpg"))
        let entry = CinemaEntry.vod(.init(titleKey: "v", title: "Sky", isFilm: true, posterURL: url))
        let title = CinemaTitle(id: "test", title: entry.title, category: .movie, entries: [entry], posterURL: url)
        art.register(title)
        let changed = Change()
        let state = withObservationTracking { service.onlineLookupState(for: title.id) } onChange: { changed.signal() }
        #expect(state == .disabled)
        service.retryOnlineLookup(for: title.id)
        owner.value.vodEnabled = true
        #expect(changed.value && service.onlineLookupState(for: title.id) == .notTried)
        let initialCalls = await remote.calls
        #expect(opens == 0 && initialCalls == 0 && posters.pipelinesStarted == 0)
        // Only a real direct fetch can establish a failure for a curated VOD.
        for await _ in art.updates(for: title) { Issue.record("Miss returned artwork") }
        let failure = service.onlineLookupState(for: title.id)
        guard case .failed = failure else { Issue.record("Expected direct miss"); return }
        let opensAfterRequest = opens
        #expect(opensAfterRequest > 0)
        posters.invalidateAll()
        #expect(service.onlineLookupState(for: title.id) == failure)
        posters.invalidate(key: "v")
        #expect(service.onlineLookupState(for: title.id) == failure)
        #expect(service.artworkOrigin(for: title.id) == CinemaArtworkOrigin.none)
        owner.value.vodEnabled = false
        #expect(service.onlineLookupState(for: title.id) == .disabled)
        service.retryOnlineLookup(for: title.id)
        await art.waitForRemoteRetries()
        let calls = await remote.calls
        #expect(opens == opensAfterRequest && calls == 1 && posters.pipelinesStarted == 0)
    }

    enum R8CollectionGate: CaseIterable, Sendable {
        case matchingOff, historyOff, enrichmentOff, passive, postersPassive, networkKey
    }

    @Test(arguments: R8CollectionGate.allCases, R8Moment.allCases)
    func r8CollectionStateDRespectsEveryOnlineGate(gate: R8CollectionGate, moment: R8Moment) async throws {
        let root = try ArtworkTestSupport.scratchFolder("cinema-r8-collection-d")
        defer { try? fm.removeItem(at: root) }
        let drives = RemoteDriveRegistry()
        let library = MediaLibrary(databaseURL: root.appendingPathComponent("library.sqlite"), drives: drives)
        defer { library.close() }
        let db = try #require(library.artworkStore)
        let provider = Provider()
        let producer = ArtworkProducer(tools: .init(ffprobe: nil, ffmpeg: nil), providers: [provider],
                                       onlineEnabled: true, sampleFrames: false)
        let resolver = ArtworkResolver(store: db, producer: producer, drives: drives)
        let posters = FlayerPosterStore(artworkStore: db, resolver: resolver, isPassive: gate == .postersPassive)
        defer { posters.discardHistory() }
        posters.onlineActive = gate != .matchingOff
        posters.recordsHistory = gate != .historyOff
        let art = CinemaArtworkService(posters: posters, allowsOnlineEnrichment: { gate != .enrichmentOff },
                                       isPassive: gate == .passive, artworkDirectories: library.artworkDirectories,
                                       remoteFetcher: { _ in Issue.record("Unexpected remote artwork request"); return nil })
        let key = gate == .networkKey ? HomeModelBuilder.networkKeyPrefix + "时轨之门" : "时轨之门"
        let date = Date(timeIntervalSince1970: 1_800_000_004)
        let fixtures: [(PosterLookupFacts, CinemaArtworkOrigin)] = [
            (.init(source: .sidecar, provider: "", usedNFO: true), .localNFO),
            (.init(source: .embedded, provider: ""), .localImage),
            (.init(source: .online, provider: "tmdb"), .tmdb),
            (.init(source: .generated, provider: "", stamp: "g4|x|mt", fetchedAt: date), .none)
        ]
        let fresh = moment == .fresh || moment == .unchangedAfterFresh
        func makeCollection(_ facts: PosterLookupFacts) -> CinemaTitle {
            let url = root.appendingPathComponent("poster.jpg")
            var member = CinemaEntry(id: "member", sourceID: "disk", title: "时轨之门", isFilm: true, posterURL: url,
                                     identityKey: key, stableURL: root.appendingPathComponent("时轨之门.mkv"))
            member.storedPosterFacts = facts
            let mappableFilm = CinemaTitle(id: "film", title: "时轨之门", category: .movie, entries: [member], posterURL: url)
            var offlineEntry = CinemaEntry(id: "offline", sourceID: "otherDisk", title: "雾港的回声", isFilm: true,
                                           identityKey: "雾港的回声", stableURL: root.appendingPathComponent("雾港的回声.mkv"))
            offlineEntry.availability = .offlineVolume(volumeName: "Drive")
            let offlineFilm = CinemaTitle(id: "offlineFilm", title: "雾港的回声", category: .movie, entries: [offlineEntry])
            return CinemaTitle(id: "collection", title: "星环战记", category: .collection,
                               entries: [offlineEntry, member], primaryEntryID: offlineEntry.id,
                               posterURL: url, memberFilms: [offlineFilm, mappableFilm])
        }
        for (facts, origin) in fixtures {
            var item = makeCollection(facts)
            #expect(item.asHomeTitle()?.key == key)
            art.replaceCatalog([item])
            let before = posters.lookupRevision
            switch moment {
            case .before: break
            case .all: posters.invalidateAll()
            case .key, .unchanged, .fresh, .unchangedAfterFresh: posters.invalidate(key: key)
            }
            if fresh {
                item = makeCollection(.init(source: .user, provider: ""))
                art.replaceCatalog([item], readAt: before)
            }
            if moment == .unchanged || moment == .unchangedAfterFresh {
                item.isPinned = true
                art.register(item)
                art.replaceCatalog([item])
            }
            #expect(art.artworkOrigin(for: item.id) == (fresh ? .localImage : origin))
            #expect(art.onlineLookupState(for: item.id) == .disabled)
            art.retryOnlineLookup(for: item.id)
            #expect(posters.pipelinesStarted == 0 && posters.decodes == 0)
        }
        let calls = await provider.calls
        #expect(calls == 0)
    }

    private actor FixedTMDBProvider: ArtworkProvider {
        nonisolated let identifier = "tmdb"
        private(set) var calls = 0
        func poster(for query: ArtworkQuery) async throws -> ProviderPoster? {
            calls += 1
            return ProviderPoster(data: ArtworkTestSupport.jpeg(), provider: identifier, providerID: "77", expiresAt: nil)
        }
    }

    private actor SucceedingRemote {
        private(set) var calls = 0
        func data() -> Data? {
            calls += 1
            return ArtworkTestSupport.jpeg(width: 100, height: 150)
        }
    }

    @Test func r8VodUnfetchedAndFetchedSurviveHomeInvalidations() async throws {
        let root = try ArtworkTestSupport.scratchFolder("cinema-r8-vod")
        defer { try? fm.removeItem(at: root) }
        let remote = SucceedingRemote()
        let drives = RemoteDriveRegistry()
        let library = MediaLibrary(databaseURL: root.appendingPathComponent("library.sqlite"), drives: drives)
        defer { library.close() }
        let db = try #require(library.artworkStore)
        let provider = FixedTMDBProvider()
        var producer = ArtworkProducer(tools: .init(ffprobe: nil, ffmpeg: nil), providers: [provider],
                                       onlineEnabled: true, sampleFrames: false)
        producer.embeddedCover = { _, _ in nil }
        let resolver = ArtworkResolver(store: db, producer: producer, drives: drives)
        let posters = FlayerPosterStore(artworkStore: db, resolver: resolver, isPassive: false)
        defer { posters.discardHistory() }
        posters.onlineActive = true
        let cinema = try CinemaStore(path: library.databaseURL.path, artworkDirectories: library.artworkDirectories)
        let prefs = FlayerPreferencesStore(fileURL: root.appendingPathComponent("prefs.json"),
                                           mediaServerTokens: MemoryMediaServerTokenStore())
        prefs.value.persistHistory = true
        OnlinePosterConsentFixture.accept(prefs)
        prefs.value.cinema.onlineEnrichment = true
        prefs.value.vodEnabled = true
        let vod = VodStore(preferences: { prefs }, library: library, automaticSourceMaintenance: false)
        let art = CinemaArtworkService(posters: posters, allowsOnlineEnrichment: { true }, isPassive: false,
                                       artworkDirectories: library.artworkDirectories,
                                       remoteFetcher: { _ in await remote.data() })
        let service = CinemaService(library: library, store: cinema,
                                    volumeMonitor: CinemaVolumeMonitor(notificationCenter: NotificationCenter()),
                                    artwork: art, preferencesProvider: { prefs }, drivesProvider: { drives },
                                    mountedSharesProvider: { [] }, vodStoreProvider: { vod },
                                    vodLookupEnabled: { vod.isEnabled })
        // Keep a live Home subscription under the same key for the whole test so each
        // invalidation deterministically re-creates the live fact and no unsubscribe job races.
        let localEntry = CinemaEntry(id: "local", sourceID: "disk", title: "时轨之门", isFilm: true,
                                     identityKey: "时轨之门", stableURL: root.appendingPathComponent("时轨之门.mkv"))
        let localTitle = CinemaTitle(id: "local", title: "时轨之门", category: .movie, entries: [localEntry])
        let localTask: Task<Void, Never> = {
            let stream = art.updates(for: localTitle, pixelWidth: 80)
            return Task { for await _ in stream {} }
        }()
        defer { localTask.cancel() }
        try await waitForPosters(posters)
        #expect(service.artworkOrigin(for: localTitle.id) == .tmdb)

        let posterURL = try #require(URL(string: "https://images.example.org/shiguizhimen.jpg"))
        let unfetchedEntry = CinemaEntry.vod(.init(titleKey: "晴空物语", title: "晴空物语", isFilm: true, posterURL: nil))
        let unfetched = CinemaTitle(id: "vod-empty", title: unfetchedEntry.title, category: .movie, entries: [unfetchedEntry])
        let remoteEntry = CinemaEntry.vod(.init(titleKey: "时轨之门", title: "时轨之门", isFilm: true, posterURL: posterURL))
        let withRemote = CinemaTitle(id: "vod-remote", title: remoteEntry.title, category: .movie,
                                     entries: [remoteEntry], posterURL: posterURL)
        art.replaceCatalog([unfetched, withRemote])

        // Unfetched VOD titles: before and after both Home invalidations.
        for step in 0..<3 {
            if step == 1 { posters.invalidateAll() }
            if step == 2 { posters.invalidate(key: "时轨之门") }
            if step > 0 {
                #expect(service.artworkOrigin(for: unfetched.id) == CinemaArtworkOrigin.none)
                #expect(service.onlineLookupState(for: unfetched.id) == .notTried)
                #expect(service.artworkOrigin(for: withRemote.id) == nil)
                #expect(service.onlineLookupState(for: withRemote.id) == .notTried)
                try await waitForPosters(posters)
            }
            #expect(posters.lookupFacts(forKey: "时轨之门")?.cinemaOrigin == .tmdb)
            let pipelinesBefore = posters.pipelinesStarted
            #expect(service.artworkOrigin(for: unfetched.id) == CinemaArtworkOrigin.none)
            #expect(service.onlineLookupState(for: unfetched.id) == .notTried)
            #expect(service.artworkOrigin(for: withRemote.id) == nil)
            #expect(service.onlineLookupState(for: withRemote.id) == .notTried)
            service.retryOnlineLookup(for: unfetched.id)
            service.retryOnlineLookup(for: withRemote.id)
            await art.waitForRemoteRetries()
            let calls = await remote.calls
            #expect(calls == 0 && posters.pipelinesStarted == pipelinesBefore)
        }
        // Passive poster store alone does not disable unfetched VOD lookup state.
        posters.isPassive = true
        #expect(service.onlineLookupState(for: unfetched.id) == .notTried)
        #expect(service.onlineLookupState(for: withRemote.id) == .notTried)
        posters.isPassive = false

        // Successful remote fetch: origin stays nil (not .tmdb) and state stays .found across both invalidations.
        let pipelinesBeforeFetch = posters.pipelinesStarted
        var delivered = 0
        for await _ in art.updates(for: withRemote) { delivered += 1 }
        #expect(delivered == 1 && posters.pipelinesStarted == pipelinesBeforeFetch)
        #expect(!art.start(for: withRemote).showsPlaceholder)
        for step in 0..<3 {
            if step == 1 { posters.invalidateAll() }
            if step == 2 { posters.invalidate(key: "时轨之门") }
            if step > 0 {
                #expect(service.artworkOrigin(for: withRemote.id) == nil)
                #expect(service.onlineLookupState(for: withRemote.id) == .found)
                try await waitForPosters(posters)
            }
            #expect(posters.lookupFacts(forKey: "时轨之门")?.cinemaOrigin == .tmdb)
            let pipelinesBefore = posters.pipelinesStarted
            #expect(service.artworkOrigin(for: withRemote.id) == nil)
            #expect(service.onlineLookupState(for: withRemote.id) == .found)
            service.retryOnlineLookup(for: withRemote.id)
            await art.waitForRemoteRetries()
            let calls = await remote.calls
            #expect(calls == 1 && posters.pipelinesStarted == pipelinesBefore)
        }
        // Passive poster store alone does not disable a fetched VOD title's .found state.
        posters.isPassive = true
        #expect(service.artworkOrigin(for: withRemote.id) == nil)
        #expect(service.onlineLookupState(for: withRemote.id) == .found)
        posters.isPassive = false

        let pipelinesBeforeRefresh = posters.pipelinesStarted
        var refreshed = withRemote
        refreshed.isPinned = true
        art.replaceCatalog([unfetched, refreshed])
        #expect(service.artworkOrigin(for: withRemote.id) == nil)
        #expect(service.onlineLookupState(for: withRemote.id) == .found)
        #expect(posters.pipelinesStarted == pipelinesBeforeRefresh)
        prefs.value.vodEnabled = false
        #expect(service.artworkOrigin(for: withRemote.id) == nil)
        #expect(service.onlineLookupState(for: withRemote.id) == .disabled)
        localTask.cancel()
        await localTask.value
    }

    @Test func r8CreatorTitleWithoutPosterSurvivesHomeInvalidationsAndStoredArtwork() async throws {
        let root = try ArtworkTestSupport.scratchFolder("cinema-r8-creator")
        defer { try? fm.removeItem(at: root) }
        let drives = RemoteDriveRegistry()
        let library = MediaLibrary(databaseURL: root.appendingPathComponent("library.sqlite"), drives: drives)
        defer { library.close() }
        let db = try #require(library.artworkStore)
        let provider = FixedTMDBProvider()
        var producer = ArtworkProducer(tools: .init(ffprobe: nil, ffmpeg: nil), providers: [provider],
                                       onlineEnabled: true, sampleFrames: false)
        producer.embeddedCover = { _, _ in nil }
        let resolver = ArtworkResolver(store: db, producer: producer, drives: drives)
        let posters = FlayerPosterStore(artworkStore: db, resolver: resolver, isPassive: false)
        defer { posters.discardHistory() }
        posters.onlineActive = true
        let cinema = try CinemaStore(path: library.databaseURL.path, artworkDirectories: library.artworkDirectories)
        let prefs = FlayerPreferencesStore(fileURL: root.appendingPathComponent("prefs.json"),
                                           mediaServerTokens: MemoryMediaServerTokenStore())
        prefs.value.persistHistory = true
        OnlinePosterConsentFixture.accept(prefs)
        prefs.value.cinema.onlineEnrichment = true
        // Creator lookup state must not depend on the VOD master switch.
        prefs.value.vodEnabled = false
        let art = CinemaArtworkService(posters: posters, allowsOnlineEnrichment: { true }, isPassive: false,
                                       artworkDirectories: library.artworkDirectories,
                                       remoteFetcher: { _ in Issue.record("Creator title must not fetch remote artwork"); return nil })
        let service = CinemaService(library: library, store: cinema,
                                    volumeMonitor: CinemaVolumeMonitor(notificationCenter: NotificationCenter()),
                                    artwork: art, preferencesProvider: { prefs }, drivesProvider: { drives },
                                    mountedSharesProvider: { [] })

        // Persist a real creator entry and keep a live Home subscription under the same title
        // so each invalidation deterministically re-creates the live fact and no unsubscribe job races.
        let creatorEntry = CinemaEntry.creator(.init(feedID: UUID(), feedName: "雾港的回声", itemID: "item-1",
                                                     title: "晴空物语", hasMedia: true, canOpenOriginal: false))
        try cinema.addManualEntry(creatorEntry)
        let localEntry = CinemaEntry(id: "local", sourceID: "disk", title: "晴空物语", isFilm: true,
                                     identityKey: "晴空物语", stableURL: root.appendingPathComponent("晴空物语.mkv"))
        let localTitle = CinemaTitle(id: "local", title: "晴空物语", category: .movie, entries: [localEntry])
        let localTask: Task<Void, Never> = {
            let stream = art.updates(for: localTitle, pixelWidth: 80)
            return Task { for await _ in stream {} }
        }()
        defer { localTask.cancel() }
        try await waitForPosters(posters)
        #expect(service.artworkOrigin(for: localTitle.id) == .tmdb)

        let normalized = try ArtworkImageNormalizer.normalize(ArtworkTestSupport.jpeg(width: 200, height: 300))
        _ = try db.setUserImage(normalized, key: "晴空物语")

        // Load through CinemaStore and CinemaCatalogBuilder: creator entries always have sourceID == nil,
        // so stored artwork rows (including user-chosen local images) never attach to a creator title.
        let built = CinemaCatalogBuilder.build(try cinema.loadCatalog(persistHistory: true))
        let creator = try #require(built.allTitles.first { $0.entries.contains { $0.id == creatorEntry.id } })
        #expect(creator.posterURL == nil)
        #expect(creator.asHomeTitle() == nil)
        #expect(creator.entries.allSatisfy { $0.sourceID == nil && $0.identityKey == nil && $0.storedPosterFacts == nil })

        art.replaceCatalog([creator])

        // Before and after both Home invalidations: always origin .none, state .notTried, no retry.
        for step in 0..<3 {
            if step == 1 { posters.invalidateAll() }
            if step == 2 { posters.invalidate(key: "晴空物语") }
            if step > 0 {
                #expect(service.artworkOrigin(for: creator.id) == CinemaArtworkOrigin.none)
                #expect(service.onlineLookupState(for: creator.id) == .notTried)
                try await waitForPosters(posters)
            }
            #expect(posters.lookupFacts(forKey: "晴空物语")?.cinemaOrigin == (step == 0 ? .tmdb : .localImage))
            let pipelinesBefore = posters.pipelinesStarted
            #expect(service.artworkOrigin(for: creator.id) == CinemaArtworkOrigin.none)
            #expect(service.onlineLookupState(for: creator.id) == .notTried)
            service.retryOnlineLookup(for: creator.id)
            await art.waitForRemoteRetries()
            #expect(posters.pipelinesStarted == pipelinesBefore)
        }

        // updates(for:) delivers no artwork and keeps the title in the unfetched no-poster state.
        let pipelinesBeforeUpdates = posters.pipelinesStarted
        for await _ in art.updates(for: creator) { Issue.record("Creator title must not yield artwork") }
        #expect(art.start(for: creator).showsPlaceholder && posters.pipelinesStarted == pipelinesBeforeUpdates)
        for step in 0..<3 {
            if step == 1 { posters.invalidateAll() }
            if step == 2 { posters.invalidate(key: "晴空物语") }
            if step > 0 {
                #expect(service.artworkOrigin(for: creator.id) == CinemaArtworkOrigin.none)
                #expect(service.onlineLookupState(for: creator.id) == .notTried)
                try await waitForPosters(posters)
            }
            #expect(posters.lookupFacts(forKey: "晴空物语")?.cinemaOrigin == .localImage)
            let pipelinesBefore = posters.pipelinesStarted
            #expect(service.artworkOrigin(for: creator.id) == CinemaArtworkOrigin.none)
            #expect(service.onlineLookupState(for: creator.id) == .notTried)
            service.retryOnlineLookup(for: creator.id)
            await art.waitForRemoteRetries()
            #expect(posters.pipelinesStarted == pipelinesBefore)
        }

        // Catalog refresh preserves the same state.
        let pipelinesBeforeRefresh = posters.pipelinesStarted
        var refreshed = creator
        refreshed.isPinned = true
        art.replaceCatalog([refreshed])
        #expect(service.artworkOrigin(for: creator.id) == CinemaArtworkOrigin.none)
        #expect(service.onlineLookupState(for: creator.id) == .notTried)
        #expect(posters.pipelinesStarted == pipelinesBeforeRefresh)

        // Passive poster store alone does not disable an unfetched creator title,
        // whereas cinema-level permission or CinemaArtworkService passive mode returns .disabled.
        posters.isPassive = true
        #expect(service.artworkOrigin(for: creator.id) == CinemaArtworkOrigin.none)
        #expect(service.onlineLookupState(for: creator.id) == .notTried)
        posters.isPassive = false

        prefs.value.cinema.onlineEnrichment = false
        #expect(service.artworkOrigin(for: creator.id) == CinemaArtworkOrigin.none)
        #expect(service.onlineLookupState(for: creator.id) == .disabled)
        prefs.value.cinema.onlineEnrichment = true

        let passiveArt = CinemaArtworkService(posters: posters, allowsOnlineEnrichment: { true }, isPassive: true,
                                              artworkDirectories: library.artworkDirectories,
                                              remoteFetcher: { _ in Issue.record("Passive creator must not fetch"); return nil })
        passiveArt.replaceCatalog([creator])
        #expect(passiveArt.artworkOrigin(for: creator.id) == CinemaArtworkOrigin.none)
        #expect(passiveArt.onlineLookupState(for: creator.id) == .disabled)
        localTask.cancel()
        await localTask.value
    }
}
