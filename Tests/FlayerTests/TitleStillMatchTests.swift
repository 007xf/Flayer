import AppKit
import Foundation
import os
import Testing
@testable import Flayer

/// By-ID details and collections use the actual client's parser/queue; no real service or name search.
private actor StillMatchWire: ArtworkTransport {
    private(set) var paths: [String] = []
    private let bitmap = ArtworkTestSupport.flatJPEG(width: 1280, height: 720)

    func send(_ request: ArtworkHTTPRequest) async throws -> ArtworkHTTPResponse {
        let path = request.url.path
        paths.append(path)
        if request.isImage {
            return .init(status: 200, body: bitmap)
        }
        switch path {
        case "/3/movie/71":
            return .init(status: 200, body: FakeArtworkTransport.json([
                "id": 71, "title": "时轨之门", "original_title": "时轨之门", "original_language": "zh",
                "overview": "星环战记", "backdrop_path": "/collection-still.jpg", "release_date": "2011-01-01",
                "belongs_to_collection": ["id": 90, "name": "时轨之门"],
                "credits": ["cast": [], "crew": []]
            ]))
        case "/3/movie/71/credits":
            return .init(status: 200, body: FakeArtworkTransport.json(["id": 71, "cast": [], "crew": []]))
        case "/3/collection/90":
            return .init(status: 200, body: FakeArtworkTransport.json([
                "id": 90, "name": "时轨之门", "parts": [
                    ["id": 71, "title": "时轨之门", "release_date": "2011-01-01"],
                    ["id": 72, "title": "星环战记", "release_date": "2015-01-01"]
                ]
            ]))
        default:
            return .init(status: 404)
        }
    }
}

@MainActor @Suite("Title still match decisions", .serialized)
struct TitleStillMatchTests {
    @MainActor private final class Rig {
        let library: HomeLibraryRig
        let store: ArtworkStore
        let wire = StillMatchWire()
        let online: OnlineArtworkService
        let prefs: FlayerPreferencesStore
        let controller: PlaybackCoordinator
        let session: FlayerSession

        init() throws {
            let lib = try HomeLibraryRig(label: "still-match")
            library = lib
            store = try #require(lib.library.artworkStore)
            online = OnlineArtworkService.fake(transport: wire, clock: FakeArtworkClock(),
                                                keys: .fake(saved: OnlineFixtures.key), isolated: false)
            prefs = FlayerPreferencesStore(fileURL: lib.root.appendingPathComponent("prefs.json"),
                                          mediaServerTokens: MemoryMediaServerTokenStore())
            prefs.value.persistHistory = true
            prefs.keepOnlinePosterMatching()
            controller = PlaybackCoordinator(configuration: .init(softwareRendering: true, audioEnabled: false, persistHistory: false),
                playlist: PlaylistStore(fileURL: lib.root.appendingPathComponent("queue.json")), library: lib.library,
                installsCommandRuntime: false)
            session = FlayerSession(controller: controller)
            session.attachedPreferences = prefs
            session.home = FlayerHomeService(library: lib.library, preferences: prefs, online: online, builder: HomeFixtures.builder,
                                             drives: RemoteDriveRegistry(), isPassive: false)
        }

        func finish() {
            session.home.model.reader.close()
            controller.close()
            library.finish()
        }

        var title: HomeTitle {
            HomeFixtures.model([HomeFixtures.row(1, "时轨之门.mkv", daysAgo: 1, folder: library.root.path)]).allTitles[0]
        }
    }

    @Test func stillFirstMovieDetailsRecordTheCollectionBeforeTheTitlePageReusesThem() async throws {
        let r = try Rig(); defer { r.finish() }
        await r.session.home.settled()
        try r.store.saveOnlineMatch(.init(titleKey: r.title.key, kind: "film", provider: "tmdb", providerID: "71",
                                          matchedTitle: "时轨之门", expiresAt: Date().addingTimeInterval(86_400)))
        #expect(r.store.filmCollectionMember(provider: "tmdb", media: "movie", memberID: "71") == nil)
        // Use shipped session.stills, not a replacement locator, request writer, or permission.
        var iterator = r.session.stills.updates(for: .home(r.title)).makeAsyncIterator()
        let first = try #require(await iterator.next() ?? nil)
        #expect(first.source == .tmdb)
        #expect(first.pixelWidth == 1280)
        await r.session.home.titleDetail.waitForFilmCollectionWriteThroughs()
        let member = r.store.filmCollectionMember(provider: "tmdb", media: "movie", memberID: "71")
        #expect(member?.collectionID == "90" && member?.collectionName == "时轨之门")
        #expect(r.store.filmCollectionMember(provider: "tmdb", media: "movie", memberID: "72")?.collectionID == "90")
        let language = TMDBDetailLanguage.interfaceCode(FlayerL10n.current.rawValue)
        let key = "movie/71/" + language
        #expect(r.store.detailCache.read(TMDBTitleDetails.self, key: key, generation: r.store.currentGeneration)?.value.collectionID == "90")
        let sent = await r.wire.paths
        #expect(sent.filter { $0 == "/3/movie/71" }.count == 1)
        #expect(sent.filter { $0 == "/3/collection/90" }.count == 1)
        #expect(!sent.contains { $0.hasPrefix("/3/search/") })
        var page: TMDBTitleDetails?
        for await state in r.session.home.titleDetail.movieDetails(movieID: "71", language: language) {
            if case .ready(let value, freshness: .fresh) = state { page = value }
        }
        #expect(page?.collectionID == "90")
        #expect(await r.wire.paths == sent, "the page reused the existing title detail, with membership preserved")
    }

    @Test func collectionPartIDBeatsOlderArtworkAndNeverBorrowsItsBackdrop() async throws {
        let r = try Rig(); defer { r.finish() }
        await r.session.home.settled()
        let key = r.title.key
        let alias = MediaTitleParser.titleKey(title: "时轨之门", year: 2011)
        try #require(key != alias)
        // The store refuses automatic-cache writes against a locked artwork row.
        // Seed the old match before locking; a different folded member may still carry a current match.
        try r.store.saveOnlineMatch(.init(titleKey: key, kind: "film", provider: "tmdb", providerID: "71",
                                          matchedTitle: "时轨之门", backdropPath: "/wrong.jpg",
                                          expiresAt: Date().addingTimeInterval(86_400)))
        try r.store.lockMatch(key: key, provider: "tmdb", providerID: "71")
        try #require(r.store.onlineMatch(forKey: key, kind: "film")?.backdropPath == "/wrong.jpg")
        let page = r.session.home.titleDetail
        let old = page.storedStillMatch(key: key, members: [key], media: .movie, partID: nil)
        #expect(old?.1 == "71" && old?.2?.path == "/wrong.jpg")
        // The real collection-page local reader honours a file's placement TMDB reference.
        // That chosen part disagrees with the older artwork row for the same Home key.
        let first = try r.library.insert("时轨之门.mkv", daysAgo: 1, position: 600, folder: r.library.root.path)
        let second = try r.library.insert("星环战记.mkv", daysAgo: 2, folder: r.library.root.path)
        try Data([1]).write(to: first.url)
        try Data([2]).write(to: second.url)
        try r.store.setPlacement(path: first.url.path, role: .film, seriesKey: key, tmdbRef: "72")
        var lead = HomeFixtures.model([HomeFixtures.row(first.id, "时轨之门.mkv", daysAgo: 1, position: 600, folder: r.library.root.path)]).allTitles[0]
        lead.memberKeys.append(alias)
        let follower = HomeFixtures.model([HomeFixtures.row(second.id, "星环战记.mkv", daysAgo: 2, folder: r.library.root.path)]).allTitles[0]
        var collection = lead
        collection.isCollection = true
        collection.collectionID = "90"
        collection.collectionPartCount = 2
        collection.memberFilms = [
            .init(title: lead, releaseDate: "2011-01-01", tmdbMovieID: "71"),
            .init(title: follower, releaseDate: "2015-01-01", tmdbMovieID: "73")
        ]
        let part = try #require(await page.stillPart(for: collection))
        #expect(part.key == key && part.id == "72")
        let selected = page.storedStillMatch(key: part.key, members: part.members, media: part.media, partID: part.id)
        #expect(selected?.0 == .movie && selected?.1 == "72" && selected?.2 == nil)
        #expect(page.storedStillMatch(key: key, members: [key], media: .movie, partID: "../72") == nil)
        try r.store.saveOnlineMatch(.init(titleKey: alias, kind: "film", provider: "tmdb", providerID: "72",
                                          matchedTitle: "星环战记", backdropPath: "/correct.jpg",
                                          expiresAt: Date().addingTimeInterval(86_400)))
        try #require(r.store.onlineMatch(forKey: alias, kind: "film")?.backdropPath == "/correct.jpg")
        let current = page.storedStillMatch(key: part.key, members: part.members, media: part.media, partID: part.id)
        #expect(current?.1 == "72" && current?.2?.path == "/correct.jpg")
        #expect(await r.wire.paths.isEmpty)
        // The shipped stream uses the chosen part's id: its picture, no details request, no search by name.
        var values: [TitleStill?] = []
        for await value in r.session.stills.updates(for: .home(collection)) { values.append(value) }
        #expect(values.count == 1)
        let still = values.first ?? nil
        #expect(still?.source == .tmdb && still?.pixelWidth == 1280 && still?.pixelHeight == 720)
        #expect(await r.wire.paths == ["/t/p/original/correct.jpg"])
    }

    @Test func storedBackdropIsFoundInEitherBucketOnlyForTheResolvedMediaType() async throws {
        let r = try Rig(); defer { r.finish() }
        await r.session.home.settled()
        let page = r.session.home.titleDetail
        func save(_ key: String, _ kind: String, facts: TMDBMediaType?, backdrop: String?) throws {
            try r.store.saveOnlineMatch(.init(titleKey: key, kind: kind, provider: "tmdb", providerID: "71", matchedTitle: "时轨之门",
                                              contentFacts: facts.map { PosterContentFacts(media: $0, genreIDs: []) },
                                              backdropPath: backdrop, expiresAt: Date().addingTimeInterval(86_400)))
        }
        // A series stored in the film bucket, and a film stored in the series bucket.
        try save("晴空物语", "film", facts: .tv, backdrop: "/series.jpg")
        let series = page.storedStillMatch(key: "晴空物语", members: [], media: .movie, partID: nil)
        #expect(series?.0 == .tv && series?.2?.path == "/series.jpg")
        try save("星环战记", "series", facts: .movie, backdrop: "/film.jpg")
        let film = page.storedStillMatch(key: "星环战记", members: [], media: .tv, partID: nil)
        #expect(film?.0 == .movie && film?.2?.path == "/film.jpg")
        // The same number in the other kind is another work.
        try save("时轨之门", "series", facts: nil, backdrop: "/other-series.jpg")
        let part = page.storedStillMatch(key: "时轨之门", members: [], media: .movie, partID: "71")
        #expect(part?.0 == .movie && part != nil && part?.2 == nil)
        try save("雾港的回声", "series", facts: nil, backdrop: nil)
        try save("雾港的回声 别名", "film", facts: nil, backdrop: "/other-film.jpg")
        let own = page.storedStillMatch(key: "雾港的回声", members: ["雾港的回声 别名"], media: .tv, partID: nil)
        #expect(own?.0 == .tv && own != nil && own?.2 == nil)
    }

    @Test func posterRevisionOnlyIncludesRequestedKeysAndUnitAnchorOrClear() {
        let posters = FlayerPosterStore(artworkStore: nil, resolver: nil, isPassive: false)
        let anchor = "晴空物语|2009", unit = anchor + "#s2", alias = "晴空物语", unrelated = "时轨之门|2011"
        let scopes = [unit, alias]
        let initial = posters.lookupRevision(forKeys: scopes)
        posters.invalidate(key: unrelated)
        #expect(posters.lookupRevision(forKeys: scopes) == initial)
        #expect(posters.lookupRevision(forKeys: [unrelated]) > initial)
        posters.invalidate(key: alias)
        let aliasRevision = posters.lookupRevision(forKeys: scopes)
        #expect(aliasRevision > initial)
        posters.invalidate(key: anchor)
        let anchorRevision = posters.lookupRevision(forKeys: scopes)
        #expect(anchorRevision > aliasRevision)
        posters.noteUnitMembershipChanged(anchorKey: anchor)
        let memberRevision = posters.lookupRevision(forKeys: scopes)
        #expect(memberRevision > anchorRevision)
        posters.invalidate(key: unit)
        let unitRevision = posters.lookupRevision(forKeys: scopes)
        #expect(unitRevision > memberRevision)
        posters.invalidateAll()
        #expect(posters.lookupRevision(forKeys: scopes) > unitRevision)
        #expect(posters.lookupRevision(forKeys: [unrelated]) == posters.lookupRevision(forKeys: scopes))
    }

    @Test func newestUsesTheSplitDrivePageQueryAndDoesNotListOrSearch() async throws {
        let r = try Rig(); defer { r.finish() }
        await r.session.home.settled()
        let policy = DrivePicturePolicy(persistHistory: true, onlineMatching: true, onlineNoticeAcknowledged: true)
        let listing = FakeDriveListing()
        let lookup = LiveDriveOnlineLookup(online: r.online, artworkStore: r.store, policyProvider: { policy })
        let env = NASBrowserEnvironment(
            mounter: NetFSShareMounter(), playlist: r.controller.playlist, open: { _ in },
            openItem: { _, _ in }, loadSubtitle: { _ in },
            makeClient: { MediaServerClient(account: $0, tokens: MemoryMediaServerTokenStore(), deviceID: "test") },
            probe: { _ in throw CancellationError() }, dismiss: {}, mountedVolumes: { [] }, drives: { [] })
        let browser = NASBrowserState(environment: env, services: .init(
            listing: listing, watch: FakeDriveWatchStore(), pictures: GeneratedOnlyDrivePictureService(), lookup: lookup))
        browser.recordsHistory = { true }
        browser.lookupPolicy = { policy }
        r.session.driveBrowser = browser
        let folders = ["（2009）晴空物语", "第二季"]
        var folderURL = URL(string: "https://drive.invalid/")!
        var crumbs: [NASBrowserState.Crumb] = [.init(title: "Drive", target: .remote(RemoteDriveFolder(url: folderURL)))]
        for name in folders {
            folderURL = folderURL.appendingPathComponent(name, isDirectory: true)
            crumbs.append(.init(title: name, target: .remote(RemoteDriveFolder(url: folderURL))))
        }
        let entries = (1...3).map { n -> NetworkShareEntry in
            let name = String(format: "晴空物语 S02E%02d.mkv", n)
            return .init(url: folderURL.appendingPathComponent(name), name: name, kind: .media, size: 1_000_000,
                         modified: Date(timeIntervalSince1970: Double(n)))
        }
        browser.seedForSnapshot(selection: .drive("fixture"), path: crumbs, files: entries)
        let plain = try #require(browser.detailOutput(for: entries[0]))
        let anchor = plain.local.titleKey
        #expect(plain.local.kind == .series && plain.query?.unitKey == nil)
        let unit = try #require(SeriesUnitScope(anchorKey: anchor, season: 2))
        try r.store.saveUnitDecision(.init(anchorKey: anchor, season: 2, decision: .split, provider: "tmdb",
                                           providerID: "200", media: .tv, matchedTitle: "星环战记",
                                           matchedYear: 2013, userLocked: true), persistHistory: true)
        let page = try #require(browser.detailOutput(for: entries[2]))
        let query = try #require(page.query)
        #expect(query.unitKey == unit.unitKey && query.title == "星环战记" && query.year == 2013)
        let backdrop = try #require(TMDBDetailImage(kind: .backdrop, path: "/split.jpg"))
        let lang = TMDBDetailLanguage.interfaceCode(FlayerL10n.current.rawValue)
        let details = TitleDetailCache.Entry(value: TMDBTitleDetails(title: "星环战记", backdrop: backdrop),
                                             expiresAt: Date().addingTimeInterval(86_400))
        let generation = r.store.currentGeneration
        #expect(r.store.detailCache.write(try JSONEncoder().encode(details), key: "tv/200/" + lang, extension: "json", generation: generation) != nil)
        let large = try #require(backdrop.originalStillURL)
        let artwork = try ArtworkImageNormalizer.normalize(ArtworkTestSupport.jpeg(width: 1280, height: 720),
                                                           boxWidth: 2400, boxHeight: 2400)
        let file = try #require(r.store.stillCache.write(artwork.data, key: LiveDriveOnlineLookup.sharedImageCacheKey(service: .tmdb, url: large),
                                                         extension: artwork.fileExtension, generation: generation))
        let folder = try #require(browser.currentFolderRef)
        let found = try #require(await r.session.stills.newest(in: folder))
        #expect(found.subject == .drive(query))
        #expect(found.still.file == file && found.still.pixelWidth == 1280)
        #expect(listing.listed.isEmpty)
        #expect(await r.wire.paths.isEmpty)
        // Query-only reading and the actual detail page also agree for non-episodic unrecognised items.
        let audio = NetworkShareEntry(url: folderURL.appendingPathComponent("雾港的回声.mp3"), name: "雾港的回声.mp3",
                                      kind: .media, size: 100, modified: nil)
        let other = try #require(DriveTitleDetailSource.make(.init(driveName: "Drive", folderNames: folders, entries: [audio],
                                                                  clicked: audio, stableURL: { $0.url }, watch: { _ in nil })))
        let otherQuery = DriveTitleDetailSource.query(.init(driveName: "Drive", folderNames: folders, entries: [audio], clicked: audio,
                                                            stableURL: { $0.url }, watch: { _ in nil }))
        #expect(other.local.kind == .other && other.query == nil && otherQuery == nil)
    }

    @Test func collectionStillPartReturnsPromptlyOnCancellationWhenVolumeDoesNotAnswer() async throws {
        let r = try Rig(); defer { r.finish() }
        let deadDir = r.library.root.appendingPathComponent("dead-share", isDirectory: true)
        let entered = DispatchSemaphore(value: 0)
        let release = DispatchSemaphore(value: 0)
        let released = OSAllocatedUnfairLock(initialState: false)
        defer {
            if !released.withLock({ $0 }) { release.signal() }
        }
        let blockingBuilder = HomeModelBuilder(fileExists: { url in
            if url.path.hasPrefix(deadDir.path) {
                entered.signal()
                release.wait()
                return false
            }
            return FileManager.default.fileExists(atPath: url.path)
        })
        r.session.home.model.reader.close()
        r.session.home = FlayerHomeService(
            library: r.library.library, preferences: r.prefs, online: r.online,
            builder: blockingBuilder, drives: RemoteDriveRegistry(), isPassive: false
        )
        await r.session.home.settled()

        let memberRow = HomeFixtures.row(501, "时轨之门.mkv", daysAgo: 1, folder: deadDir.path)
        let memberTitle = HomeFixtures.model([memberRow]).allTitles[0]
        var collection = memberTitle
        collection.isCollection = true
        collection.collectionID = "90"
        collection.collectionPartCount = 1
        collection.memberFilms = [.init(title: memberTitle, releaseDate: "2011-01-01", tmdbMovieID: "71")]

        let done = DispatchSemaphore(value: 0)
        let detail = r.session.home.titleDetail
        let task = Task { @MainActor in
            let part = await detail.stillPart(for: collection)
            done.signal()
            return part
        }
        let enteredOK = await withCheckedContinuation { (c: CheckedContinuation<Bool, Never>) in
            DispatchQueue.global(qos: .userInitiated).async {
                c.resume(returning: entered.wait(timeout: .now() + .seconds(5)) == .success)
            }
        }
        #expect(enteredOK)
        task.cancel()
        let returnedWhileBlocked = await withCheckedContinuation { (c: CheckedContinuation<Bool, Never>) in
            DispatchQueue.global(qos: .userInitiated).async {
                c.resume(returning: done.wait(timeout: .now() + .milliseconds(300)) == .success)
            }
        }
        released.withLock { $0 = true }
        release.signal()
        let part = await task.value
        #expect(returnedWhileBlocked, "stillPart must return promptly on cancellation without waiting for an unresponsive share")
        #expect(part == nil)
    }

    private actor G4Deadlines {
        var sleepers: [CheckedContinuation<Void, Never>] = []
        var count = 0
        var observers: [(Int, CheckedContinuation<Void, Never>)] = []
        var open = false

        func wait() async {
            count += 1
            let ready = observers.filter { $0.0 <= count }
            observers.removeAll { $0.0 <= count }
            ready.forEach { $0.1.resume() }
            guard !open else { return }
            await withCheckedContinuation { sleepers.append($0) }
        }
        func registered(_ n: Int) async {
            if count < n { await withCheckedContinuation { observers.append((n, $0)) } }
        }
        func expire() {
            open = true
            let held = sleepers; sleepers.removeAll()
            held.forEach { $0.resume() }
        }
    }

    @Test func collectionOnUnresponsiveVolumeFallsBackToStoredRowsAndStoredPictureWhileLiveVolumeWorks() async throws {
        let r = try Rig(); defer { r.finish() }
        let deadDir = r.library.root.appendingPathComponent("dead-col", isDirectory: true)
        let liveDir = r.library.root.appendingPathComponent("live-col", isDirectory: true)
        try FileManager.default.createDirectory(at: liveDir, withIntermediateDirectories: true)
        let liveVideo = liveDir.appendingPathComponent("晴空物语.mkv")
        try Data([1]).write(to: liveVideo)

        let deadCalls = OSAllocatedUnfairLock(initialState: 0)
        let (starts, started) = AsyncStream<Int>.makeStream()
        let unblockDead = DispatchSemaphore(value: 0)
        let releasedCount = OSAllocatedUnfairLock(initialState: 0)
        let timer = G4Deadlines()
        let pool = StillLocalIOPool(
            mounts: {
                [.init(mountPoint: deadDir, fileSystemType: "smbfs", mountSource: "dead-col"),
                 .init(mountPoint: liveDir, fileSystemType: "apfs", mountSource: "live-col")]
            },
            sleep: { _ in await timer.wait() }
        )
        defer {
            let count = deadCalls.withLock { $0 }
            let already = releasedCount.withLock { $0 }
            for _ in already..<count { unblockDead.signal() }
            started.finish()
            Task { await timer.expire() }
        }

        let builder = HomeModelBuilder(fileExists: { url in
            if url.path.hasPrefix(deadDir.path) {
                let n = deadCalls.withLock { $0 += 1; return $0 }
                started.yield(n)
                unblockDead.wait()
                return false
            }
            return FileManager.default.fileExists(atPath: url.path)
        })
        r.session.home.model.reader.close()
        r.session.home = FlayerHomeService(
            library: r.library.library, preferences: r.prefs, online: r.online,
            builder: builder, drives: RemoteDriveRegistry(), isPassive: false
        )
        r.session.home.titleDetail.stillIOPool = pool
        await r.session.home.settled()

        // Collection 1 on dead volume: 2 parts; Part 1 has stored TMDB match + backdrop.
        let m1 = HomeFixtures.model([HomeFixtures.row(601, "时轨之门.mkv", daysAgo: 1, folder: deadDir.path)]).allTitles[0]
        let m2 = HomeFixtures.model([HomeFixtures.row(602, "星环战记.mkv", daysAgo: 2, folder: deadDir.path)]).allTitles[0]
        var deadCol = m1
        deadCol.isCollection = true; deadCol.collectionID = "90"; deadCol.collectionPartCount = 2
        deadCol.memberFilms = [
            .init(title: m1, releaseDate: "2011-01-01", tmdbMovieID: "71"),
            .init(title: m2, releaseDate: "2015-01-01", tmdbMovieID: "72")
        ]
        try r.store.saveOnlineMatch(.init(titleKey: m1.key, kind: "film", provider: "tmdb", providerID: "71",
                                          matchedTitle: "时轨之门", backdropPath: "/collection-still.jpg",
                                          expiresAt: Date().addingTimeInterval(86_400)))
        // Pre-populate the still cache so stored picture is used directly without any sidecar wait.
        let img = try #require(TMDBDetailImage(kind: .backdrop, path: "/collection-still.jpg"))
        let url = try #require(img.originalStillURL)
        let norm = try ArtworkImageNormalizer.normalize(ArtworkTestSupport.flatJPEG(width: 1280, height: 720), boxWidth: 2400, boxHeight: 2400)
        _ = try #require(r.store.stillCache.write(norm.data, key: LiveDriveOnlineLookup.sharedImageCacheKey(service: .tmdb, url: url),
                                                  extension: norm.fileExtension, generation: r.store.currentGeneration))

        // Collection 2 on live volume.
        let liveMember = HomeFixtures.model([HomeFixtures.row(603, "晴空物语.mkv", daysAgo: 1, folder: liveDir.path)]).allTitles[0]
        var liveCol = liveMember
        liveCol.isCollection = true; liveCol.collectionID = "91"; liveCol.collectionPartCount = 1
        liveCol.memberFilms = [.init(title: liveMember, releaseDate: "2020-01-01", tmdbMovieID: "73")]

        // Start 2 requests on dead volume to occupy its 2 pool slots.
        let stillStreamTask = Task { @MainActor () -> [TitleStill?] in
            var out: [TitleStill?] = []
            for await v in r.session.stills.updates(for: .home(deadCol)) { out.append(v) }
            return out
        }
        let secondDeadTask = Task { @MainActor in
            await r.session.home.titleDetail.stillPartResult(for: deadCol)
        }
        var entering = starts.makeAsyncIterator()
        let first = await entering.next(), second = await entering.next()
        #expect(Set([first, second].compactMap { $0 }) == Set([1, 2]))

        // While dead volume occupies both of its slots, live volume still resolves its part immediately!
        let livePart = try #require(await r.session.home.titleDetail.stillPartResult(for: liveCol))
        #expect(livePart.id == "73" && !livePart.uncertain && !livePart.videoUnreachable)
        // Title page localDetails on live volume keeps its behaviour.
        let liveLocal = await r.session.home.titleDetail.localDetails(for: liveCol)
        #expect(liveLocal.films.count == 1 && liveLocal.films.first?.lockedTMDBMovieID == "73")

        // Now expire the pool deadline: dead volume falls back to stored rows without starting a 3rd blocked thread.
        await timer.registered(2)
        await timer.expire()

        let deadPart = try #require(await secondDeadTask.value)
        #expect(deadPart.id == "71" && deadPart.uncertain && deadPart.videoUnreachable)
        #expect(deadCalls.withLock { $0 } == 2, "second member on same dead volume must not start extra blocked fileExists calls")

        let streamValues = await stillStreamTask.value
        #expect(streamValues.compactMap { $0 }.first?.source == .tmdb)
        #expect(streamValues.compactMap { $0 }.first?.pixelWidth == 1280)
        #expect(await r.wire.paths.isEmpty, "stored picture was used directly without network fetch")

        // When no TMDB match exists on the dead volume, result counts as uncertain (ends without a value, NEVER nil).
        var deadNoMatchCol = m2
        deadNoMatchCol.isCollection = true; deadNoMatchCol.collectionID = "92"; deadNoMatchCol.collectionPartCount = 1
        deadNoMatchCol.memberFilms = [.init(title: m2, releaseDate: "2015-01-01", tmdbMovieID: nil)]
        var emptyOut: [TitleStill?] = []
        for await v in r.session.stills.updates(for: .home(deadNoMatchCol)) { emptyOut.append(v) }
        #expect(emptyOut.isEmpty, "unresponsive volume fallback counts as uncertain, never nil")

        // Release the 2 held worker threads cleanly.
        let total = deadCalls.withLock { $0 }
        releasedCount.withLock { $0 = total }
        for _ in 0..<total { unblockDead.signal() }
    }

    private final class CountingDriveLookup: DriveOnlineLookup, @unchecked Sendable {
        let decisions: [String: [Int: SeriesUnitDecision]]
        let log = OSAllocatedUnfairLock(initialState: [(key: String, isMain: Bool)]())
        init(decisions: [String: [Int: SeriesUnitDecision]] = [:]) { self.decisions = decisions }
        func lookup(_ query: DriveLookupQuery, policy: DrivePicturePolicy) async -> DriveLookupOutcome { .noMatch }
        func seasonEpisodes(of match: DriveLookupMatch, season: Int, policy: DrivePicturePolicy) async -> [DriveEpisodeStill] { [] }
        func imageData(_ ref: DriveArtworkRef, policy: DrivePicturePolicy) async -> Data? { nil }
        func unitDecisions(forAnchorKey anchorKey: String) -> [Int: SeriesUnitDecision] {
            let main = Thread.isMainThread
            log.withLock { $0.append((anchorKey, main)) }
            return decisions[anchorKey] ?? [:]
        }
    }

    @Test func newestReadsUnitDecisionsOncePerKeyOffMainAndMatchesDrivePageQueries() async throws {
        let r = try Rig(); defer { r.finish() }
        await r.session.home.settled()
        let listing = FakeDriveListing()
        let folders = ["（2009）晴空物语", "第二季"]
        var folderURL = URL(string: "https://drive.invalid/")!
        var crumbs: [NASBrowserState.Crumb] = [.init(title: "Drive", target: .remote(RemoteDriveFolder(url: folderURL)))]
        for name in folders {
            folderURL = folderURL.appendingPathComponent(name, isDirectory: true)
            crumbs.append(.init(title: name, target: .remote(RemoteDriveFolder(url: folderURL))))
        }
        let entries = (1...20).map { n -> NetworkShareEntry in
            let name = String(format: "晴空物语 S02E%02d.mkv", n)
            return .init(url: folderURL.appendingPathComponent(name), name: name, kind: .media, size: 1_000,
                         modified: Date(timeIntervalSince1970: Double(n)))
        }
        let anchor = MediaTitleParser.titleKey(title: "晴空物语", year: 2009)
        let split = SeriesUnitDecision(anchorKey: anchor, season: 2, decision: .split, provider: "tmdb",
                                       providerID: "200", media: .tv, matchedTitle: "星环战记",
                                       matchedYear: 2013, userLocked: true)
        let counting = CountingDriveLookup(decisions: [anchor: [2: split]])
        let env = NASBrowserEnvironment(
            mounter: NetFSShareMounter(), playlist: r.controller.playlist, open: { _ in },
            openItem: { _, _ in }, loadSubtitle: { _ in },
            makeClient: { MediaServerClient(account: $0, tokens: MemoryMediaServerTokenStore(), deviceID: "g5") },
            probe: { _ in throw CancellationError() }, dismiss: {}, mountedVolumes: { [] }, drives: { [] }
        )
        let browser = NASBrowserState(environment: env, services: .init(
            listing: listing, watch: FakeDriveWatchStore(),
            pictures: GeneratedOnlyDrivePictureService(), lookup: counting
        ))
        r.session.driveBrowser = browser
        browser.seedForSnapshot(selection: .drive("g5-drive"), path: crumbs, files: entries)
        let ref = try #require(browser.currentFolderRef)

        _ = await r.session.stills.newest(in: ref)

        let calls = counting.log.withLock { $0 }
        #expect(!calls.isEmpty)
        #expect(calls.allSatisfy { !$0.isMain }, "unitDecisions must be read off the main actor, got: \(calls)")
        #expect(calls.count == 1, "unitDecisions must be read once per anchor key, got \(calls.count) calls")
    }

    /// Counts how often a listed file is located. The snapshot of a folder reads each file once (cached by the browser);
    /// every further call is one more location of one file, which first parses the whole folder again.
    private final class CountingListing: DriveBrowserListing, @unchecked Sendable {
        let inner = FakeDriveListing()
        let located = OSAllocatedUnfairLock(initialState: 0)
        func list(_ folder: DriveFolderRef) async throws -> [NetworkShareEntry] { try await inner.list(folder) }
        func listIfReady(_ folder: DriveFolderRef) async -> [NetworkShareEntry]? { try? await inner.list(folder) }
        func stableSource(for entry: NetworkShareEntry, in folder: DriveFolderRef) -> MediaSource? {
            located.withLock { $0 += 1 }
            return inner.stableSource(for: entry, in: folder)
        }
    }

    @Test func shippedNewestReachesTheOldestStoredDrivePictureWithoutLocatingEveryFile() async throws {
        let r = try Rig(); defer { r.finish() }
        await r.session.home.settled()
        let listing = CountingListing()
        let policy = DrivePicturePolicy(persistHistory: true, onlineMatching: true, onlineNoticeAcknowledged: true)
        let lookup = LiveDriveOnlineLookup(online: r.online, artworkStore: r.store, policyProvider: { policy })
        let env = NASBrowserEnvironment(
            mounter: NetFSShareMounter(), playlist: r.controller.playlist, open: { _ in },
            openItem: { _, _ in }, loadSubtitle: { _ in },
            makeClient: { MediaServerClient(account: $0, tokens: MemoryMediaServerTokenStore(), deviceID: "g5") },
            probe: { _ in throw CancellationError() }, dismiss: {}, mountedVolumes: { [] }, drives: { [] })
        let browser = NASBrowserState(environment: env, services: .init(
            listing: listing, watch: FakeDriveWatchStore(), pictures: GeneratedOnlyDrivePictureService(), lookup: lookup))
        browser.recordsHistory = { true }
        browser.lookupPolicy = { policy }
        r.session.driveBrowser = browser
        let folderURL = URL(string: "https://drive.invalid/films/")!
        let entries = (1...20).map { n -> NetworkShareEntry in
            let name = "时轨之门 \(2000 + n).mkv"
            return .init(url: folderURL.appendingPathComponent(name), name: name, kind: .media, size: 1_000,
                         modified: Date(timeIntervalSince1970: Double(n)))
        }
        browser.seedForSnapshot(selection: .drive("g5-drive"),
                                path: [.init(title: "Drive", target: .remote(RemoteDriveFolder(url: folderURL)))], files: entries)
        let oldest = try #require(browser.detailOutput(for: entries[0])?.query)
        #expect(Set(entries.compactMap { browser.detailOutput(for: $0)?.query }).count == 20)
        try r.store.saveOnlineMatch(.init(titleKey: oldest.titleKey, kind: "film", provider: "tmdb", providerID: "71",
                                          matchedTitle: "时轨之门", backdropPath: "/oldest.jpg",
                                          expiresAt: Date().addingTimeInterval(86_400)))
        let image = try #require(TMDBDetailImage(kind: .backdrop, path: "/oldest.jpg"))
        let url = try #require(image.originalStillURL)
        let normalized = try ArtworkImageNormalizer.normalize(ArtworkTestSupport.flatJPEG(width: 1280, height: 720),
                                                              boxWidth: 2400, boxHeight: 2400)
        let file = try #require(r.store.stillCache.write(normalized.data, key: LiveDriveOnlineLookup.sharedImageCacheKey(service: .tmdb, url: url),
                                                         extension: normalized.fileExtension, generation: r.store.currentGeneration))
        let folder = try #require(browser.currentFolderRef)
        // The queries above located each file already; drop the browser's cached values so that the count is of `newest`.
        browser.seedForSnapshot(selection: .drive("g5-drive"),
                                path: [.init(title: "Drive", target: .remote(RemoteDriveFolder(url: folderURL)))], files: entries)
        listing.located.withLock { $0 = 0 }
        let found = try #require(await r.session.stills.newest(in: folder))
        #expect(found.subject == .drive(oldest))
        #expect(found.still.source == .tmdb && found.still.file == file)
        let count = listing.located.withLock { $0 }
        #expect(count <= 20, "newest must take one snapshot of the folder, not locate each candidate again: \(count) calls")
        #expect(listing.inner.listed.isEmpty)
        #expect(await r.wire.paths.isEmpty)
    }

    @Test func batchFolderQueriesParseOnceAndMatchDriveTitlePageForMixedFolders() throws {
        func entry(_ base: URL, _ name: String, kind: NetworkShareEntry.Kind = .media, ts: Double = 1) -> NetworkShareEntry {
            .init(url: base.appendingPathComponent(name), name: name, kind: kind, size: 1_000,
                  modified: Date(timeIntervalSince1970: ts))
        }
        func verifyFolder(
            folderNames: [String],
            entries: [NetworkShareEntry],
            decisions: [String: [Int: SeriesUnitDecision]] = [:]
        ) {
            let stableURLs = Dictionary(uniqueKeysWithValues: entries.filter { $0.kind == .media }.map { ($0.id, $0.url) })
            let decisionCalls = OSAllocatedUnfairLock(initialState: [String: Int]())
            let decisionsFor: @Sendable (String) -> [Int: SeriesUnitDecision] = { key in
                decisionCalls.withLock { $0[key, default: 0] += 1 }
                return decisions[key] ?? [:]
            }
            var parseCount = 0
            let snapshot = DriveTitleDetailSource.FolderSnapshot(
                folderNames: folderNames,
                entries: entries,
                stableURLs: stableURLs,
                unitDecisionsFor: decisionsFor
            )
            let batch = DriveTitleDetailSource.queries(in: snapshot, for: entries) { name, isFolder, parents in
                parseCount += 1
                return MediaTitleParser.parse(name: name, isFolder: isFolder, parents: parents)
            }
            let videoCount = entries.filter { $0.kind == .media && DriveItemKind($0) == .video }.count
            // Folder parsed once + each video entry parsed once, regardless of candidate count.
            #expect(parseCount == (videoCount == 0 ? 0 : videoCount + 1))
            // Unit decisions read at most once per unique anchor key.
            let perKey = decisionCalls.withLock { $0 }
            #expect(perKey.values.allSatisfy { $0 == 1 }, "expected <= 1 decision read per key, got \(perKey)")
            // Exact C8 equivalence against the drive title page for every single entry.
            for item in entries {
                let pageQuery = DriveTitleDetailSource.make(.init(
                    driveName: "Drive",
                    folderNames: folderNames,
                    entries: entries,
                    clicked: item,
                    stableURL: { stableURLs[$0.id] },
                    watch: { _ in nil },
                    unitDecisionsFor: { decisions[$0] ?? [:] }
                ))?.query
                #expect(batch[item.id] == pageQuery, "mismatch for \(item.name)")
            }
        }

        let base = URL(string: "https://drive.invalid/mixed/")!
        // 1. Mixed folder with two series, films, extras, audio and subtitles.
        let mixedEntries: [NetworkShareEntry] = [
            entry(base, "晴空物语 S01E01.mkv", ts: 1),
            entry(base, "晴空物语 S01E02.mkv", ts: 2),
            entry(base, "星环战记 S01E01.mkv", ts: 3),
            entry(base, "星环战记 S01E02.mkv", ts: 4),
            entry(base, "时轨之门 2020.mkv", ts: 5),
            entry(base, "雾港的回声 Trailer.mkv", ts: 6),
            entry(base, "雾港的回声.mp3", ts: 7),
            entry(base, "晴空物语 S01E01.zh.srt", kind: .subtitle, ts: 8)
        ]
        verifyFolder(folderNames: ["Mixed"], entries: mixedEntries)

        // 2. Split season folder with unit decision, plus film & extra in the same folder.
        let splitAnchor = MediaTitleParser.titleKey(title: "晴空物语", year: 2009)
        let splitDecision = SeriesUnitDecision(anchorKey: splitAnchor, season: 2, decision: .split, provider: "tmdb",
                                               providerID: "200", media: .tv, matchedTitle: "星环战记",
                                               matchedYear: 2013, userLocked: true)
        let splitEntries: [NetworkShareEntry] = [
            entry(base, "晴空物语 S02E01.mkv", ts: 1),
            entry(base, "晴空物语 S02E02.mkv", ts: 2),
            entry(base, "时轨之门 2020.mkv", ts: 3),
            entry(base, "雾港的回声 Bonus.mkv", ts: 4)
        ]
        verifyFolder(folderNames: ["（2009）晴空物语", "第二季"], entries: splitEntries,
                     decisions: [splitAnchor: [2: splitDecision]])

        // 3. Films + extras folder (no numbered series).
        let filmEntries: [NetworkShareEntry] = [
            entry(base, "时轨之门 2020.mkv", ts: 1),
            entry(base, "星环战记 2022.mkv", ts: 2),
            entry(base, "雾港的回声 Trailer.mkv", ts: 3),
            entry(base, "晴空物语 S01E01.mkv", ts: 4),
            entry(base, "雾港的回声.mp3", ts: 5)
        ]
        verifyFolder(folderNames: ["Films"], entries: filmEntries)

        // 4. 1000-file folder with 60 newest targets: parses 1001 names once (not 60 000) and reads decisions once.
        let manyEntries = (1...1000).map { n in
            entry(base, String(format: "晴空物语 S02E%04d.mkv", n), ts: Double(n))
        }
        let top60 = Array(manyEntries.suffix(60))
        let manyStable = Dictionary(uniqueKeysWithValues: top60.map { ($0.id, $0.url) })
        let manyDecisionCalls = OSAllocatedUnfairLock(initialState: 0)
        var manyParses = 0
        let manySnap = DriveTitleDetailSource.FolderSnapshot(
            folderNames: ["（2009）晴空物语", "第二季"],
            entries: manyEntries,
            stableURLs: manyStable,
            unitDecisionsFor: { _ in
                manyDecisionCalls.withLock { $0 += 1 }
                return [2: splitDecision]
            }
        )
        let manyQueries = DriveTitleDetailSource.queries(in: manySnap, for: top60) { name, isFolder, parents in
            manyParses += 1
            return MediaTitleParser.parse(name: name, isFolder: isFolder, parents: parents)
        }
        #expect(manyQueries.count == 60)
        #expect(manyParses == 1001, "expected 1 folder + 1000 file parses, got \(manyParses)")
        #expect(manyDecisionCalls.withLock { $0 } == 1)
    }

    private actor HeldCollectionWire: ArtworkTransport {
        private let inner = StillMatchWire()
        private var waiters: [CheckedContinuation<Void, Never>] = []
        private var enteredWaiters: [CheckedContinuation<Void, Never>] = []
        private var entered = false
        private var released = false
        private(set) var collectionRequests = 0

        func waitUntilCollectionEntered() async {
            if entered { return }
            await withCheckedContinuation { enteredWaiters.append($0) }
        }

        func releaseCollection() {
            released = true
            let list = waiters; waiters.removeAll()
            list.forEach { $0.resume() }
        }

        func paths() async -> [String] { await inner.paths }

        func send(_ request: ArtworkHTTPRequest) async throws -> ArtworkHTTPResponse {
            if request.url.path == "/3/collection/90" {
                collectionRequests += 1
                entered = true
                let ready = enteredWaiters; enteredWaiters.removeAll()
                ready.forEach { $0.resume() }
                if !released {
                    await withCheckedContinuation { waiters.append($0) }
                }
            }
            return try await inner.send(request)
        }
    }

    @Test func filmStillReturnsImmediatelyWhileCollectionFetchIsHeldAndSharesOneCollectionTask() async throws {
        let lib = try HomeLibraryRig(label: "g6-collection-nonblocking")
        defer { lib.finish() }
        let store = try #require(lib.library.artworkStore)
        let wire = HeldCollectionWire()
        defer { Task { await wire.releaseCollection() } }
        let online = OnlineArtworkService.fake(transport: wire, clock: FakeArtworkClock(),
                                               keys: .fake(saved: OnlineFixtures.key), isolated: false)
        let prefs = FlayerPreferencesStore(fileURL: lib.root.appendingPathComponent("prefs.json"),
                                           mediaServerTokens: MemoryMediaServerTokenStore())
        prefs.value.persistHistory = true
        prefs.keepOnlinePosterMatching()
        let controller = PlaybackCoordinator(
            configuration: .init(softwareRendering: true, audioEnabled: false, persistHistory: false),
            playlist: PlaylistStore(fileURL: lib.root.appendingPathComponent("queue.json")),
            library: lib.library,
            installsCommandRuntime: false
        )
        defer { controller.close() }
        let session = FlayerSession(controller: controller)
        session.attachedPreferences = prefs
        session.home = FlayerHomeService(library: lib.library, preferences: prefs, online: online,
                                         builder: HomeFixtures.builder, drives: RemoteDriveRegistry(), isPassive: false)
        await session.home.settled()
        defer { session.home.model.reader.close() }

        let title = HomeFixtures.model([HomeFixtures.row(1, "时轨之门.mkv", daysAgo: 1, folder: lib.root.path)]).allTitles[0]
        try store.saveOnlineMatch(.init(titleKey: title.key, kind: "film", provider: "tmdb", providerID: "71",
                                        matchedTitle: "时轨之门", expiresAt: Date().addingTimeInterval(86_400)))

        let stillDone = DispatchSemaphore(value: 0)
        let stillTask = Task { @MainActor () -> [TitleStill?] in
            var out: [TitleStill?] = []
            for await v in session.stills.updates(for: .home(title)) { out.append(v) }
            stillDone.signal()
            return out
        }

        // Wait until `/3/collection/90` has been started and held.
        await wire.waitUntilCollectionEntered()

        // The film still MUST finish and deliver its picture WHILE `/3/collection/90` is still held,
        // without blocking the still's two-download lane or delaying detail caching.
        let deliveredWhileHeld = await withCheckedContinuation { (c: CheckedContinuation<Bool, Never>) in
            DispatchQueue.global(qos: .userInitiated).async {
                c.resume(returning: stillDone.wait(timeout: .now() + .milliseconds(400)) == .success)
            }
        }
        #expect(deliveredWhileHeld, "film still must not wait for /3/collection/90")

        let language = TMDBDetailLanguage.interfaceCode(FlayerL10n.current.rawValue)
        if deliveredWhileHeld {
            let values = await stillTask.value.compactMap { $0 }
            #expect(values.first?.source == .tmdb && values.first?.pixelWidth == 1280)
            #expect(session.stills.pendingReaders == 0, "still download lane must be freed while collection runs")
            #expect(store.detailCache.read(TMDBTitleDetails.self, key: "movie/71/" + language,
                                           generation: store.currentGeneration)?.value.collectionID == "90")
            // Opening the title page while the collection task is still held reuses the cached details
            // and never starts a second `/3/collection/90` request.
            var page: TMDBTitleDetails?
            for await state in session.home.titleDetail.movieDetails(movieID: "71", language: language) {
                if case .ready(let v, freshness: .fresh) = state { page = v }
            }
            #expect(page?.collectionID == "90")
        }

        // Now release `/3/collection/90`: even though the still's own flight has ended, the subject's
        // permission is still on so the registered task finishes recording the collection once.
        await wire.releaseCollection()
        _ = await stillTask.value
        await session.home.titleDetail.waitForFilmCollectionWriteThroughs()
        #expect(await wire.collectionRequests == 1)
        #expect(store.filmCollectionMember(provider: "tmdb", media: "movie", memberID: "71")?.collectionID == "90")
        #expect(store.filmCollectionMember(provider: "tmdb", media: "movie", memberID: "72")?.collectionID == "90")
    }

    @Test func collectionWriteThroughRespectsSubjectSwitchRevocationAfterStillFinishes() async throws {
        let lib = try HomeLibraryRig(label: "g6-collection-revoke")
        defer { lib.finish() }
        let store = try #require(lib.library.artworkStore)
        let wire = HeldCollectionWire()
        defer { Task { await wire.releaseCollection() } }
        let online = OnlineArtworkService.fake(transport: wire, clock: FakeArtworkClock(),
                                               keys: .fake(saved: OnlineFixtures.key), isolated: false)
        let prefs = FlayerPreferencesStore(fileURL: lib.root.appendingPathComponent("prefs.json"),
                                           mediaServerTokens: MemoryMediaServerTokenStore())
        prefs.value.persistHistory = true
        prefs.keepOnlinePosterMatching()
        prefs.value.vodEnabled = true
        prefs.value.cinemaEnabled = true
        prefs.value.cinema.onlineEnrichment = true
        let controller = PlaybackCoordinator(
            configuration: .init(softwareRendering: true, audioEnabled: false, persistHistory: false),
            playlist: PlaylistStore(fileURL: lib.root.appendingPathComponent("queue.json")),
            library: lib.library,
            installsCommandRuntime: false
        )
        defer { controller.close() }
        let session = FlayerSession(controller: controller)
        session.attachedPreferences = prefs
        session.home = FlayerHomeService(library: lib.library, preferences: prefs, online: online,
                                         builder: HomeFixtures.builder, drives: RemoteDriveRegistry(), isPassive: false)
        await session.home.settled()
        defer { session.home.model.reader.close() }

        let row = try lib.insert("时轨之门.mkv", daysAgo: 1, folder: lib.root.path)
        try Data([1]).write(to: row.url)
        let homeTitle = HomeFixtures.model([HomeFixtures.row(row.id, "时轨之门.mkv", daysAgo: 1, folder: lib.root.path)]).allTitles[0]
        try store.saveOnlineMatch(.init(titleKey: homeTitle.key, kind: "film", provider: "tmdb", providerID: "71",
                                        matchedTitle: "时轨之门", expiresAt: Date().addingTimeInterval(86_400)))
        let entry = CinemaEntry(id: "c1", sourceID: "local", relativePath: "时轨之门.mkv", mediaID: row.id,
                                title: "时轨之门", isAvailable: true, identityKey: homeTitle.key, stableURL: row.url)
        let cinemaTitle = CinemaTitle(id: homeTitle.key, title: "时轨之门", category: .movie, entries: [entry], primaryEntryID: entry.id)

        // Still finishes immediately while `/3/collection/90` is held.
        var values: [TitleStill?] = []
        for await v in session.stills.updates(for: .cinema(cinemaTitle)) { values.append(v) }
        #expect(values.compactMap { $0 }.first?.source == .tmdb)
        await wire.waitUntilCollectionEntered()

        // Revoke ONLY Cinema's own switch (Home matching stays on!) before `/3/collection/90` returns.
        prefs.value.cinema.onlineEnrichment = false
        await wire.releaseCollection()
        await session.home.titleDetail.waitForFilmCollectionWriteThroughs()
        #expect(store.filmCollectionMember(provider: "tmdb", media: "movie", memberID: "71") == nil,
                "revoking the originating subject's switch must prevent recording collection members")
    }
}
