import AppKit
import Foundation
import os
import Testing
@testable import Flayer

private actor NoBackdropDetailWire: ArtworkTransport {
    let images: FakeArtworkTransport
    var movieBackdrop: String? = nil
    var tvBackdrop: String? = nil
    private(set) var paths: [String] = []

    init(images: FakeArtworkTransport) { self.images = images }
    func setBackdrops(movie: String?, tv: String?) { movieBackdrop = movie; tvBackdrop = tv }

    func send(_ request: ArtworkHTTPRequest) async throws -> ArtworkHTTPResponse {
        if request.isImage { return try await images.send(request) }
        let path = request.url.path
        paths.append(path)
        if path.hasPrefix("/3/movie/"), !path.hasSuffix("/credits") {
            var payload: [String: Any] = [
                "id": 71, "title": "时轨之门", "original_title": "时轨之门",
                "original_language": "zh", "overview": "星环战记",
                "credits": ["cast": [], "crew": []]
            ]
            if let movieBackdrop { payload["backdrop_path"] = movieBackdrop }
            return .init(status: 200, body: FakeArtworkTransport.json(payload))
        }
        if path.hasPrefix("/3/tv/"), !path.hasSuffix("/credits") {
            var payload: [String: Any] = [
                "id": 81, "name": "晴空物语", "original_name": "晴空物语",
                "original_language": "zh", "overview": "雾港的回声",
                "credits": ["cast": [], "crew": []]
            ]
            if let tvBackdrop { payload["backdrop_path"] = tvBackdrop }
            return .init(status: 200, body: FakeArtworkTransport.json(payload))
        }
        if path.hasSuffix("/credits") {
            return .init(status: 200, body: FakeArtworkTransport.json(["id": 71, "cast": [], "crew": []]))
        }
        return .init(status: 404)
    }
}

@MainActor
@Suite("Title still G1 case table and location certainty", .serialized)
struct TitleStillCasesTests {
    @MainActor private final class ShippedRig {
        let library: HomeLibraryRig
        let store: ArtworkStore
        let imageWire = FakeArtworkTransport()
        let wire: NoBackdropDetailWire
        let clock = FakeArtworkClock()
        let online: OnlineArtworkService
        let prefs: FlayerPreferencesStore
        let controller: PlaybackCoordinator
        let session: FlayerSession
        let picture = ArtworkTestSupport.flatJPEG(width: 1280, height: 720)
        let driveFrameJPEG = ArtworkTestSupport.flatJPEG(width: 480, height: 270)
        let listing = FakeDriveListing()
        let drivePolicy = OSAllocatedUnfairLock(initialState: DrivePicturePolicy(persistHistory: true, onlineMatching: true, onlineNoticeAcknowledged: true))
        let browser: NASBrowserState

        init(label: String = "g1-cases", isPassive: Bool = false) throws {
            let lib = try HomeLibraryRig(label: label)
            library = lib
            store = try #require(lib.library.artworkStore)
            let pic = picture
            imageWire.update { $0.imageData = pic }
            wire = NoBackdropDetailWire(images: imageWire)
            online = OnlineArtworkService.fake(transport: wire, clock: clock,
                                                keys: .fake(saved: OnlineFixtures.key), isolated: false)
            let p = FlayerPreferencesStore(fileURL: lib.root.appendingPathComponent("prefs.json"),
                                           mediaServerTokens: MemoryMediaServerTokenStore())
            prefs = p
            p.value.persistHistory = true
            p.keepOnlinePosterMatching()
            p.value.vodEnabled = true
            p.value.cinemaEnabled = true
            p.value.cinema.onlineEnrichment = true
            controller = PlaybackCoordinator(
                configuration: .init(softwareRendering: true, audioEnabled: false, persistHistory: false),
                playlist: PlaylistStore(fileURL: lib.root.appendingPathComponent("queue.json")),
                library: lib.library,
                installsCommandRuntime: false
            )
            session = FlayerSession(controller: controller)
            session.attachedPreferences = p
            session.home = FlayerHomeService(
                library: lib.library, preferences: p, online: online,
                builder: HomeFixtures.builder, drives: RemoteDriveRegistry(), isPassive: isPassive
            )
            let policyLock = drivePolicy
            let lookup = LiveDriveOnlineLookup(online: online, artworkStore: store, policyProvider: {
                policyLock.withLock { $0 }
            })
            let env = NASBrowserEnvironment(
                mounter: NetFSShareMounter(), playlist: controller.playlist, open: { _ in },
                openItem: { _, _ in }, loadSubtitle: { _ in },
                makeClient: { MediaServerClient(account: $0, tokens: MemoryMediaServerTokenStore(), deviceID: "g1") },
                probe: { _ in throw CancellationError() }, dismiss: {}, mountedVolumes: { [] }, drives: { [] }
            )
            browser = NASBrowserState(environment: env, services: .init(
                listing: listing, watch: FakeDriveWatchStore(),
                pictures: GeneratedOnlyDrivePictureService(), lookup: lookup
            ))
            browser.recordsHistory = { [unowned p] in p.value.persistHistory }
            browser.lookupPolicy = { [unowned p] in DrivePicturePolicy(preferences: p.value, networkMediaOpen: false) }
            session.driveBrowser = browser
            session.stills.chartAllowsTMDBPicture = { true }
        }

        func setMatching(_ on: Bool) {
            if on { prefs.keepOnlinePosterMatching() } else { prefs.value.onlinePosterMatching = false }
            drivePolicy.withLock { $0.onlineMatching = on; $0.onlineNoticeAcknowledged = on }
        }

        func finish() {
            session.home.model.reader.close()
            controller.close()
            library.finish()
        }

        /// The stored stills. Only a folder that was never made counts as empty; another error is thrown.
        func stillFiles() throws -> [String] {
            do { return try FileManager.default.contentsOfDirectory(atPath: store.stillCache.directory.path) }
            catch CocoaError.fileReadNoSuchFile { return [] }
        }

        func read(_ subject: TitleStillSubject) async -> [TitleStill?] {
            var out: [TitleStill?] = []
            for await value in session.stills.updates(for: subject) { out.append(value) }
            return out
        }

        func seedVolumeFolder(_ folder: URL, entries: [NetworkShareEntry]) -> DriveFolderRef {
            let crumbs: [NASBrowserState.Crumb] = [
                .init(title: "Drive", target: .folder(folder))
            ]
            browser.closeDetail()
            browser.seedForSnapshot(selection: .volume(folder), path: crumbs, files: entries)
            return DriveFolderRef(source: .volume(folder), url: folder)
        }

        func seedRemoteFolder(_ folderURL: URL, entries: [NetworkShareEntry], driveID: String = "g1-drive") -> DriveFolderRef {
            let crumbs: [NASBrowserState.Crumb] = [
                .init(title: "Drive", target: .remote(RemoteDriveFolder(url: folderURL)))
            ]
            browser.closeDetail()
            browser.seedForSnapshot(selection: .drive(driveID), path: crumbs, files: entries)
            return DriveFolderRef(source: .remote(driveID: driveID), url: folderURL)
        }

        func storeDriveFrame(for entry: NetworkShareEntry, in folder: DriveFolderRef) throws -> DriveFileIdentity {
            let stable = try #require(listing.stableSource(for: entry, in: folder))
            let identity = DriveFileIdentity(entry: entry, stable: stable, source: folder.source)
            let cache = DriveFrameCache(directories: library.library.artworkDirectories)
            let pic = DrivePicture(kind: .driveFrame, imageData: driveFrameJPEG, pixelWidth: 480, pixelHeight: 270,
                                   cacheKey: "drive-frame:" + identity.cacheKey)
            #expect(cache.storeFrame(pic, for: identity, persistHistory: true))
            cache.flush(isPersistAllowed: { true })
            return identity
        }
    }

    private func isNilOutcome(_ values: [TitleStill?]) -> Bool {
        values.count == 1 && values[0] == nil
    }

    private func isEmptyOutcome(_ values: [TitleStill?]) -> Bool {
        values.isEmpty
    }

    private func isValueOutcome(_ values: [TitleStill?]) -> Bool {
        // `values.last` is doubly optional: compare the last event itself, so that a closing nil fails.
        guard let last = values.last else { return false }
        return last != nil
    }

    private func chartSubject(_ id: Int, path: String?) -> TitleStillSubject {
        var entry = VodChartEntry(id: id, title: "晴空物语", originalTitle: "", year: nil, weekday: nil)
        entry.backdropPath = path
        return .chart(entry)
    }

    // MARK: - Targeted G1 defects against round 2

    @Test func driveInListingOnlyFindsSidecarAndStoredFrameWithoutOpenPage() async throws {
        let r = try ShippedRig(label: "g1-drive-listing"); defer { r.finish() }
        await r.session.home.settled()

        // 1. Local volume folder in current listing, no detail page open: side-car must be found.
        let folder = r.library.root.appendingPathComponent("vol-listing", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let video = folder.appendingPathComponent("时轨之门.mkv")
        try Data([1]).write(to: video)
        let sidecar = folder.appendingPathComponent("时轨之门-fanart.jpg")
        try r.picture.write(to: sidecar)
        let entry = NetworkShareEntry(url: video, name: video.lastPathComponent, kind: .media, size: 1, modified: Date(timeIntervalSince1970: 100))
        _ = r.seedVolumeFolder(folder, entries: [entry])
        #expect(r.browser.detail == nil)
        let query = try #require(r.browser.detailOutput(for: entry)?.query)
        let sidecarResult = await r.read(.drive(query))
        #expect(isValueOutcome(sidecarResult))
        #expect(sidecarResult.compactMap { $0 }.first?.source == .sidecar)
        #expect(sidecarResult.compactMap { $0 }.first?.file?.path == sidecar.path)

        // 2. Remove side-car, store a drive frame: listing-only drive title must still yield stored drive frame.
        try FileManager.default.removeItem(at: sidecar)
        let ref = r.seedVolumeFolder(folder, entries: [entry])
        _ = try r.storeDriveFrame(for: entry, in: ref)
        #expect(r.browser.detail == nil)
        let frameResult = await r.read(.drive(query))
        #expect(frameResult.compactMap { $0 }.last?.source == .frame)
        #expect(frameResult.compactMap { $0 }.last?.pixelWidth == 480)
    }

    @Test func driveInNeitherNeverCertifiesNilAndPreservesNewestRememberedPicture() async throws {
        let r = try ShippedRig(label: "g1-drive-neither"); defer { r.finish() }
        await r.session.home.settled()

        let folder = r.library.root.appendingPathComponent("vol-a", isDirectory: true)
        let other = r.library.root.appendingPathComponent("vol-b", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: other, withIntermediateDirectories: true)
        let video = folder.appendingPathComponent("星环战记.mkv")
        try Data([1]).write(to: video)
        let sidecar = folder.appendingPathComponent("星环战记-fanart.jpg")
        try r.picture.write(to: sidecar)
        let entry = NetworkShareEntry(url: video, name: video.lastPathComponent, kind: .media, size: 1, modified: Date(timeIntervalSince1970: 100))
        let folderRef = r.seedVolumeFolder(folder, entries: [entry])
        let query = try #require(r.browser.detailOutput(for: entry)?.query)

        // newest(in:) finds and remembers the sidecar.
        let hit = try #require(await r.session.stills.newest(in: folderRef))
        #expect(hit.subject == .drive(query))
        #expect(hit.still.source == .sidecar)

        // Navigate browser away so `query` is in neither open page nor current listing.
        _ = r.seedVolumeFolder(other, entries: [])
        #expect(r.browser.detail == nil)

        // A stream that cannot look must NOT take away the remembered picture or yield nil.
        let preserved = await r.read(.drive(query))
        #expect(!preserved.contains(where: { $0 == nil }))
        #expect(preserved.compactMap { $0 }.first?.source == .sidecar)
        #expect(r.session.stills.cached(.drive(query))?.source == .sidecar)

        // For an uncached drive query in neither open page nor listing: never nil, always ends without a value.
        let unknownQuery = try #require(DriveLookupQuery(parsed: MediaTitleParser.parse(name: "雾港的回声.mkv", isFolder: false), kind: .film))
        // matching on without match
        #expect(isEmptyOutcome(await r.read(.drive(unknownQuery))))
        // match without a picture
        try r.store.saveOnlineMatch(.init(titleKey: unknownQuery.titleKey, kind: "film", provider: "tmdb", providerID: "71",
                                          matchedTitle: "雾港的回声", expiresAt: Date().addingTimeInterval(86_400)))
        #expect(isEmptyOutcome(await r.read(.drive(unknownQuery))))
        // matching off
        r.setMatching(false)
        #expect(isEmptyOutcome(await r.read(.drive(unknownQuery))))
    }

    @Test func homeCollectionWithNoPartNeverCertifiesNil() async throws {
        let r = try ShippedRig(label: "g1-collection-nopart"); defer { r.finish() }
        // Use real fileExists so missing member files genuinely produce stillPart == nil.
        let realBuilder = HomeModelBuilder(fileExists: { FileManager.default.fileExists(atPath: $0.path) })
        r.session.home.model.reader.close()
        r.session.home = FlayerHomeService(
            library: r.library.library, preferences: r.prefs, online: r.online,
            builder: realBuilder, drives: RemoteDriveRegistry(), isPassive: false
        )
        await r.session.home.settled()

        // Collection whose member files do not exist on disk -> stillPart returns nil.
        let missingRow = HomeFixtures.row(10, "时轨之门.mkv", daysAgo: 1, folder: r.library.root.path)
        let memberTitle = HomeFixtures.model([missingRow]).allTitles[0]
        var collection = memberTitle
        collection.isCollection = true
        collection.collectionID = "90"
        collection.collectionPartCount = 1
        collection.memberFilms = [.init(title: memberTitle, releaseDate: "2020-01-01", tmdbMovieID: "71")]
        #expect(await r.session.home.titleDetail.stillPart(for: collection) == nil)

        // Matching on without a picture -> must end without a value, NEVER nil.
        #expect(isEmptyOutcome(await r.read(.home(collection))))
        // Matching off -> ends without a value.
        r.setMatching(false)
        #expect(isEmptyOutcome(await r.read(.home(collection))))
    }

    @Test func cinemaWithoutHomeTitleDistinguishesCuratedFromOfflineFile() async throws {
        let r = try ShippedRig(label: "g1-cinema-nohome"); defer { r.finish() }
        await r.session.home.settled()

        // 5a. Curated VOD and creator cinema titles have no file and no TMDB still route -> nil in all states.
        let vod = CinemaVODSnapshot(titleKey: "晴空物语", title: "晴空物语", year: 2024, season: nil, isFilm: true,
                                    posterURL: nil, overview: nil, remarks: nil, typeName: nil, area: nil,
                                    actors: nil, director: nil, preferredSourceID: nil, preferredSourceName: nil, vodID: "v1")
        let vodTitle = CinemaTitle(id: "vod-1", title: "晴空物语", year: 2024, category: .movie, entries: [.vod(vod)])
        #expect(vodTitle.asHomeTitle() == nil)
        #expect(isNilOutcome(await r.read(.cinema(vodTitle))))
        r.setMatching(false)
        #expect(isNilOutcome(await r.read(.cinema(vodTitle))))
        r.setMatching(true)

        // 5b. Offline/unavailable file-backed cinema title -> cannot determine sources -> ends without a value, NEVER nil.
        let offlineEntry = CinemaEntry(id: "usb-offline", sourceID: "usb1", relativePath: "时轨之门.mkv",
                                       title: "时轨之门", isAvailable: false, stableURL: nil)
        let offlineTitle = CinemaTitle(id: "offline-1", title: "时轨之门", category: .movie, entries: [offlineEntry], primaryEntryID: offlineEntry.id)
        #expect(offlineTitle.asHomeTitle() == nil)
        #expect(isEmptyOutcome(await r.read(.cinema(offlineTitle))))
        r.setMatching(false)
        #expect(isEmptyOutcome(await r.read(.cinema(offlineTitle))))
    }

    // MARK: - G7 through the shipped session

    @Test func shippedNewestContinuesAfterMissingFileOnHealthyVolume() async throws {
        let r = try ShippedRig(label: "g7-shipped-missing"); defer { r.finish() }
        await r.session.home.settled()
        let folder = r.library.root.appendingPathComponent("vol-missing", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let video = folder.appendingPathComponent("时轨之门.mkv")
        let art = folder.appendingPathComponent("时轨之门-fanart.jpg")
        try Data([1]).write(to: video)
        try r.picture.write(to: art)
        let gone = folder.appendingPathComponent("星环战记.mkv")
        let older = NetworkShareEntry(url: video, name: video.lastPathComponent, kind: .media, size: 1, modified: Date(timeIntervalSince1970: 100))
        let newer = NetworkShareEntry(url: gone, name: gone.lastPathComponent, kind: .media, size: 1, modified: Date(timeIntervalSince1970: 200))
        let ref = r.seedVolumeFolder(folder, entries: [newer, older])
        r.setMatching(false)
        let query = try #require(r.browser.detailOutput(for: older)?.query)
        let hit = try #require(await r.session.stills.newest(in: ref))
        #expect(hit.subject == .drive(query))
        #expect(hit.still.source == .sidecar && hit.still.file?.path == art.path)
        #expect(r.listing.listed.isEmpty)
        #expect(r.imageWire.count == 0)
        #expect(await r.wire.paths.isEmpty)
    }

    // MARK: - G8: the permission goes away before anything is shown

    @Test func shippedRevocationBeforeFirstStillFindsLateSidecar() async throws {
        let r = try ShippedRig(label: "g8-late-sidecar"); defer { r.finish() }
        await r.session.home.settled()
        let video = r.library.root.appendingPathComponent("时轨之门.mkv")
        try Data([1]).write(to: video)
        let title = HomeFixtures.model([HomeFixtures.row(1, "时轨之门.mkv", daysAgo: 1, folder: r.library.root.path)]).allTitles[0]
        try r.store.saveOnlineMatch(.init(titleKey: title.key, kind: "film", provider: "tmdb", providerID: "71",
                                          matchedTitle: "时轨之门", backdropPath: "/g8-sidecar.jpg",
                                          expiresAt: Date().addingTimeInterval(86_400)))
        let hold = StillWireHold()
        r.imageWire.onSend = { _ in try await hold.hold() }
        let stills = r.session.stills
        let reading = Task { await r.read(.home(title)) }
        let began = await wait { stills.pendingReaders == 1 }
        let held = await waitForStillCondition { await hold.peak == 1 }
        #expect(began && held)
        guard began, held else { await hold.open(); reading.cancel(); _ = await reading.value; return }
        let art = r.library.root.appendingPathComponent("时轨之门-fanart.jpg")
        try r.picture.write(to: art)
        r.prefs.value.onlinePosterMatching = false
        let cancelled = await waitForStillCondition { await hold.cancelled > 0 }; #expect(cancelled)
        await hold.open()
        let values = await reading.value
        #expect(values.count == 1)
        let still = values.first ?? nil
        #expect(still?.source == .sidecar && still?.file?.path == art.path)
        #expect(still?.pixelWidth == 1280 && still?.pixelHeight == 720)
        #expect(r.imageWire.count == 1)
        let drained = await wait { stills.downloadsIdleForTesting }; #expect(drained)
        #expect(try r.stillFiles().isEmpty)
    }

    @Test func shippedLateDriveRevocationReadsNewlyStoredFrame() async throws {
        let r = try ShippedRig(label: "g8-late-frame"); defer { r.finish() }
        await r.session.home.settled()
        let folderURL = URL(string: "https://drive.invalid/g8/")!
        let entry = NetworkShareEntry(url: folderURL.appendingPathComponent("时轨之门.mkv"), name: "时轨之门.mkv",
                                      kind: .media, size: 100, modified: Date(timeIntervalSince1970: 100))
        let ref = r.seedRemoteFolder(folderURL, entries: [entry])
        _ = r.browser.showDetailForSnapshot(entry)
        let query = try #require(r.browser.detailOutput(for: entry)?.query)
        try r.store.saveOnlineMatch(.init(titleKey: query.titleKey, kind: "film", provider: "tmdb", providerID: "71",
                                          matchedTitle: "时轨之门", backdropPath: "/g8-drive.jpg",
                                          expiresAt: Date().addingTimeInterval(86_400)))
        let hold = StillWireHold()
        r.imageWire.onSend = { _ in try await hold.hold() }
        let stills = r.session.stills
        let reading = Task { await r.read(.drive(query)) }
        let began = await wait { stills.pendingReaders == 1 }
        let held = await waitForStillCondition { await hold.peak == 1 }
        #expect(began && held)
        guard began, held else { await hold.open(); reading.cancel(); _ = await reading.value; return }
        _ = try r.storeDriveFrame(for: entry, in: ref)
        // Only the policy behind the lookup: no observation tells the stream, the check after the await must.
        r.drivePolicy.withLock { $0.onlineMatching = false }
        await hold.open()
        let values = await reading.value
        #expect(values.count == 1)
        let still = values.first ?? nil
        #expect(still?.source == .frame && still?.pixelWidth == 480 && still?.pixelHeight == 270)
        #expect(r.imageWire.count == 1 && r.listing.listed.isEmpty)
        let drained = await wait { stills.downloadsIdleForTesting }; #expect(drained)
        #expect(try r.stillFiles().isEmpty)
    }

    // MARK: - Shipped session: history off and passive sessions

    @Test(.enabled(if: ArtworkTestSupport.ffmpeg != nil)) func shippedHistoryOffLocalFrameKeepsPixelsWithoutAFile() async throws {
        let r = try ShippedRig(label: "history-off-frame"); defer { r.finish() }
        await r.session.home.settled()
        let video = r.library.root.appendingPathComponent("时轨之门.mp4")
        try await ArtworkTestSupport.makeVideo(at: video, seconds: 1, size: "96x54", extra: ["-threads", "1"])
        let row = try r.library.insert("时轨之门.mp4", daysAgo: 1, folder: r.library.root.path)
        let title = HomeFixtures.model([HomeFixtures.row(row.id, "时轨之门.mp4", daysAgo: 1, folder: r.library.root.path)]).allTitles[0]
        r.prefs.value.persistHistory = false
        r.session.home.applyPreferences()
        await r.session.home.settled()
        let values = await r.read(.home(title))
        #expect(values.count == 1)
        let still = values.first ?? nil
        #expect(still?.source == .frame && still?.pixelWidth == 96 && still?.pixelHeight == 54 && still?.file == nil)
        let cached = r.session.stills.cached(.home(title))
        #expect(cached?.pixelWidth == 96 && cached?.pixelHeight == 54 && cached?.file == nil)
        #expect(try r.stillFiles().isEmpty)
        #expect(r.imageWire.count == 0 && r.listing.listed.isEmpty)
        #expect(await r.wire.paths.isEmpty)
    }

    @Test func shippedHistoryOffOpenDriveFrameKeepsPixelsWithoutAFile() async throws {
        let r = try ShippedRig(label: "history-off-drive"); defer { r.finish() }
        await r.session.home.settled()
        let folderURL = URL(string: "https://drive.invalid/series/")!
        let older = NetworkShareEntry(url: folderURL.appendingPathComponent("晴空物语 S01E01.mkv"), name: "晴空物语 S01E01.mkv",
                                      kind: .media, size: 100, modified: Date(timeIntervalSince1970: 100))
        let newer = NetworkShareEntry(url: folderURL.appendingPathComponent("晴空物语 S01E02.mkv"), name: "晴空物语 S01E02.mkv",
                                      kind: .media, size: 200, modified: Date(timeIntervalSince1970: 200))
        let ref = r.seedRemoteFolder(folderURL, entries: [newer, older])
        let query = try #require(r.browser.detailOutput(for: older)?.query)
        #expect(r.browser.detailOutput(for: newer)?.query == query)
        let identity = try r.storeDriveFrame(for: older, in: ref)
        let frames = DriveFrameCache(directories: r.library.library.artworkDirectories)
        let frameFile = try #require(frames.frameURL(for: identity.cacheKey))
        let frameBytes = try Data(contentsOf: frameFile)
        let indexBytes = try Data(contentsOf: frames.indexURL)
        _ = r.browser.showDetailForSnapshot(older)
        #expect(r.browser.detail?.entry == older)
        r.prefs.value.persistHistory = false
        r.session.home.applyPreferences()
        await r.session.home.settled()
        #expect(r.browser.detail?.entry == older)
        let values = await r.read(.drive(query))
        #expect(values.count == 1)
        let still = values.first ?? nil
        #expect(still?.source == .frame && still?.pixelWidth == 480 && still?.pixelHeight == 270 && still?.file == nil)
        let cached = r.session.stills.cached(.drive(query))
        #expect(cached?.pixelWidth == 480 && cached?.file == nil)
        #expect(try r.stillFiles().isEmpty)
        #expect(try Data(contentsOf: frameFile) == frameBytes)
        #expect(try Data(contentsOf: frames.indexURL) == indexBytes)
        #expect(r.imageWire.count == 0 && r.listing.listed.isEmpty)
        #expect(await r.wire.paths.isEmpty)
    }

    @Test func shippedPassiveAndSnapshotSessionsNeverExtractLocalFrames() async throws {
        for (passive, snapshot, expected) in [(false, false, 1), (true, false, 0), (false, true, 0)] {
            let r = try ShippedRig(label: "passive-frame", isPassive: passive); defer { r.finish() }
            await r.session.home.settled()
            let extractions = OSAllocatedUnfairLock(initialState: 0)
            let frame = ArtworkTestSupport.flatJPEG(width: 320, height: 180)
            let cache = FlayerThumbnailCache(directory: r.library.root.appendingPathComponent("rows", isDirectory: true),
                                            persistsThumbnails: { false }, extractFrame: { _, _, _ in
                extractions.withLock { $0 += 1 }
                return NSImage(data: frame).map { .init(image: $0) }
            })
            r.session.slots.set(cache, for: FlayerSession.stillThumbnailsSlot)
            let video = r.library.root.appendingPathComponent("时轨之门.mkv")
            try Data([1]).write(to: video)
            let title = HomeFixtures.model([HomeFixtures.row(1, "时轨之门.mkv", daysAgo: 1, folder: r.library.root.path)]).allTitles[0]
            r.setMatching(false)
            r.prefs.value.persistHistory = false
            r.session.home.applyPreferences()
            await r.session.home.settled()
            let values: [TitleStill?]
            do {
                let prior = FlayerSnapshotMode.isActive
                FlayerSnapshotMode.isActive = snapshot
                defer { FlayerSnapshotMode.isActive = prior }
                values = await r.read(.home(title))
            }
            #expect(extractions.withLock { $0 } == expected, "passive \(passive), snapshot \(snapshot)")
            if expected == 1 { #expect(values.count == 1 && values.first??.source == .frame) }
            else { #expect(values.isEmpty, "passive \(passive), snapshot \(snapshot)") }
            #expect(r.imageWire.count == 0)
            #expect(await r.wire.paths.isEmpty)
            #expect(try r.stillFiles().isEmpty)
        }
    }

    // MARK: - Complete G1 matrix coverage (rows 1..11 x columns 1..7)

    @Test func driveOpenPageAndListingOnlyCoverAllSevenColumns() async throws {
        let r = try ShippedRig(label: "g1-drive-matrix"); defer { r.finish() }
        await r.session.home.settled()

        let remoteFolder = URL(string: "https://drive.invalid/films/")!
        let remoteFile = remoteFolder.appendingPathComponent("时轨之门.mkv")
        let remoteEntry = NetworkShareEntry(url: remoteFile, name: "时轨之门.mkv", kind: .media, size: 100, modified: Date(timeIntervalSince1970: 100))

        for openPage in [true, false] {
            let ref = r.seedRemoteFolder(remoteFolder, entries: [remoteEntry])
            if openPage { _ = r.browser.showDetailForSnapshot(remoteEntry) }
            let query = try #require(r.browser.detailOutput(for: remoteEntry)?.query)

            // Col 1: matching off (no stored drive frame) -> ends without a value
            r.setMatching(false)
            #expect(isEmptyOutcome(await r.read(.drive(query))))

            // Col 2: matching on without a match (no stored drive frame) -> nil
            r.setMatching(true)
            #expect(isNilOutcome(await r.read(.drive(query))))

            // Col 3: match without a picture (details backdrop == nil) -> nil
            try r.store.saveOnlineMatch(.init(titleKey: query.titleKey, kind: "film", provider: "tmdb", providerID: "71",
                                              matchedTitle: "时轨之门", expiresAt: Date().addingTimeInterval(86_400)))
            await r.wire.setBackdrops(movie: nil, tv: nil)
            #expect(isNilOutcome(await r.read(.drive(query))))

            // Col 4: download failed -> ends without a value
            try r.store.saveOnlineMatch(.init(titleKey: query.titleKey, kind: "film", provider: "tmdb", providerID: "71",
                                              matchedTitle: "时轨之门", backdropPath: "/fail-\(openPage).jpg",
                                              expiresAt: Date().addingTimeInterval(86_400)))
            r.imageWire.update { $0.imageStatus = 404 }
            #expect(isEmptyOutcome(await r.read(.drive(query))))
            r.imageWire.update { $0.imageStatus = 200; $0.imageData = r.picture }

            // Col 6: frame failed (corrupt stored drive frame + no TMDB picture) -> ends without a value
            try r.store.clearCacheChecked()
            let stable = try #require(r.listing.stableSource(for: remoteEntry, in: ref))
            let id = DriveFileIdentity(entry: remoteEntry, stable: stable, source: ref.source)
            let frameCache = DriveFrameCache(directories: r.library.library.artworkDirectories)
            let badPic = DrivePicture(kind: .driveFrame, imageData: r.driveFrameJPEG, pixelWidth: 480, pixelHeight: 270,
                                      cacheKey: "drive-frame:" + id.cacheKey)
            #expect(frameCache.storeFrame(badPic, for: id, persistHistory: true))
            frameCache.flush(isPersistAllowed: { true })
            let frameFile = try #require(frameCache.frameURL(for: id.cacheKey))
            try Data("corrupt-jpeg".utf8).write(to: frameFile)
            #expect(isEmptyOutcome(await r.read(.drive(query))))

            // Col 7: everything answered with nothing -> nil
            frameCache.clear()
            #expect(isNilOutcome(await r.read(.drive(query))))

            // Row 6b / 7b: with a valid stored drive frame -> value in Col 1, 2, 3, 4
            _ = try r.storeDriveFrame(for: remoteEntry, in: ref)
            r.setMatching(false)
            #expect(isValueOutcome(await r.read(.drive(query))))
            r.setMatching(true)
            // A new cache generation drops the remembered picture (and the stored frame), so this column reads it again.
            try r.store.clearCacheChecked()
            #expect(r.session.stills.cached(.drive(query)) == nil)
            _ = try r.storeDriveFrame(for: remoteEntry, in: ref)
            #expect(isValueOutcome(await r.read(.drive(query))))
            frameCache.clear()
        }

        // Col 5: side-car folder unreachable on a local volume drive entry (open page & listing only)
        let missingDir = r.library.root.appendingPathComponent("missing-vol", isDirectory: true)
        let missingFile = missingDir.appendingPathComponent("星环战记.mkv")
        let missingEntry = NetworkShareEntry(url: missingFile, name: "星环战记.mkv", kind: .media, size: 1, modified: Date(timeIntervalSince1970: 50))
        for openPage in [true, false] {
            _ = r.seedVolumeFolder(missingDir, entries: [missingEntry])
            if openPage { _ = r.browser.showDetailForSnapshot(missingEntry) }
            let query = try #require(r.browser.detailOutput(for: missingEntry)?.query)
            r.setMatching(true)
            #expect(isEmptyOutcome(await r.read(.drive(query))))
        }
    }

    @Test func chartsAndServerRowsCoverAllSevenColumns() async throws {
        let r = try ShippedRig(label: "g1-chart-server"); defer { r.finish() }
        await r.session.home.settled()

        // Row 10: chart entry without a path -> nil in all columns (matching on & matching off)
        let noPath = chartSubject(10, path: nil)
        #expect(isNilOutcome(await r.read(noPath)))
        r.setMatching(false)
        #expect(isNilOutcome(await r.read(noPath)))
        r.setMatching(true)

        // Row 9: chart entry with a path
        let withPath = chartSubject(11, path: "/chart-g1.jpg")
        // Col 1: matching off -> ends without a value
        r.setMatching(false)
        #expect(isEmptyOutcome(await r.read(withPath)))
        // Col 2/3/5/6: matching on, image ok -> value
        r.setMatching(true)
        #expect(isValueOutcome(await r.read(withPath)))
        // Col 4/7: download failed -> ends without a value
        r.imageWire.update { $0.imageStatus = 404 }
        #expect(isEmptyOutcome(await r.read(chartSubject(12, path: "/chart-404.jpg"))))
        r.imageWire.update { $0.imageStatus = 200; $0.imageData = r.picture }

        // Row 11: server item (11a tagged signed-in, 11b tagless signed-in, 11c signed out)
        let mock = try MockMediaServer(kind: .jellyfin)
        let base = try await mock.start()
        defer { mock.server.stop() }
        let (first, _) = mock.client(base: base)
        let (second, _) = mock.client(base: base)
        let env = NASBrowserEnvironment(
            mounter: NetFSShareMounter(), playlist: r.controller.playlist, open: { _ in },
            openItem: { _, _ in }, loadSubtitle: { _ in },
            makeClient: { $0.id == first.account.id ? first : second },
            probe: { _ in throw CancellationError() }, dismiss: {}, mountedVolumes: { [] }, drives: { [] }
        )
        let srvBrowser = NASBrowserState(environment: env)
        r.session.driveBrowser = srvBrowser
        srvBrowser.selectServer(first.account)
        let goodPath = "/Items/s1/Images/Backdrop/0"
        mock.configure { $0.files[goodPath] = r.picture }
        let tagged = try JSONDecoder().decode(MediaServerItem.self, from: Data(#"{"Id":"s1","Name":"时轨之门","Type":"Movie","BackdropImageTags":["t1"]}"#.utf8))
        let failed = try JSONDecoder().decode(MediaServerItem.self, from: Data(#"{"Id":"s2","Name":"星环战记","Type":"Movie","BackdropImageTags":["t2"]}"#.utf8))
        let tagless = try JSONDecoder().decode(MediaServerItem.self, from: Data(#"{"Id":"s3","Name":"晴空物语","Type":"Movie"}"#.utf8))

        // 11a: TMDB matching off still allows signed-in media server -> value
        r.prefs.value.onlinePosterMatching = false
        #expect(isValueOutcome(await r.read(.server(first.account.id, tagged))))
        // 11a: download failed (404 from mock) -> ends without a value
        #expect(isEmptyOutcome(await r.read(.server(first.account.id, failed))))
        // 11b: signed-in tagless -> nil (even with TMDB matching off)
        #expect(isNilOutcome(await r.read(.server(first.account.id, tagless))))
        // 11c: wrong server selected -> ends without a value (for both tagged and tagless)
        srvBrowser.selection = .server(second.account.id)
        #expect(isEmptyOutcome(await r.read(.server(first.account.id, tagged))))
        #expect(isEmptyOutcome(await r.read(.server(first.account.id, tagless))))
    }

    @Test func homeFilmSeriesCollectionAndCinemaWithHomeCoverAllSevenColumns() async throws {
        let r = try ShippedRig(label: "g1-home-cinema-matrix"); defer { r.finish() }
        await r.session.home.settled()

        // Create reachable local media files for film, series, collection, cinema-with-home.
        let filmRow = try r.library.insert("时轨之门.mkv", daysAgo: 1, folder: r.library.root.path)
        let epRow = try r.library.insert("晴空物语 S01E01.mkv", daysAgo: 1, folder: r.library.root.path)
        let colRow = try r.library.insert("星环战记.mkv", daysAgo: 1, folder: r.library.root.path)
        for u in [filmRow.url, epRow.url, colRow.url] { try Data([1]).write(to: u) }

        let filmTitle = HomeFixtures.model([HomeFixtures.row(filmRow.id, "时轨之门.mkv", daysAgo: 1, folder: r.library.root.path)]).allTitles[0]
        let seriesTitle = HomeFixtures.model([HomeFixtures.row(epRow.id, "晴空物语 S01E01.mkv", daysAgo: 1, folder: r.library.root.path)]).allTitles[0]
        let colMember = HomeFixtures.model([HomeFixtures.row(colRow.id, "星环战记.mkv", daysAgo: 1, folder: r.library.root.path)]).allTitles[0]
        var colTitle = colMember
        colTitle.isCollection = true
        colTitle.collectionID = "90"
        colTitle.collectionPartCount = 1
        colTitle.memberFilms = [.init(title: colMember, releaseDate: "2020-01-01", tmdbMovieID: "71")]

        let cinemaEntry = CinemaEntry(id: "c-film", sourceID: "local", relativePath: "时轨之门.mkv",
                                      mediaID: filmRow.id, title: "时轨之门", isAvailable: true,
                                      identityKey: filmTitle.key, stableURL: filmRow.url)
        let cinemaWithHome = CinemaTitle(id: filmTitle.key, title: "时轨之门", category: .movie,
                                         entries: [cinemaEntry], primaryEntryID: cinemaEntry.id)
        try #require(cinemaWithHome.asHomeTitle() != nil)

        // With dummy (undecodable) local video bytes, shipped localFrame fails (.unavailable) -> Col 6 (frame failed).
        let localSubjects: [TitleStillSubject] = [.home(filmTitle), .home(seriesTitle), .home(colTitle), .cinema(cinemaWithHome)]
        for subject in localSubjects {
            // Col 6: frame failed (no sidecar, no match, dummy bytes fail ffmpeg) -> ends without a value
            r.prefs.keepOnlinePosterMatching()
            #expect(isEmptyOutcome(await r.read(subject)))
            // Col 1: matching off + undecodable file -> ends without a value
            r.prefs.value.onlinePosterMatching = false
            #expect(isEmptyOutcome(await r.read(subject)))
        }
        r.prefs.keepOnlinePosterMatching()

        // Col 5: side-car folder unreachable (non-existent directory) -> ends without a value for all 4 rows
        let goneFolder = r.library.root.appendingPathComponent("gone", isDirectory: true)
        let goneFilm = HomeFixtures.model([HomeFixtures.row(91, "时轨之门.mkv", daysAgo: 1, folder: goneFolder.path)]).allTitles[0]
        let goneSeries = HomeFixtures.model([HomeFixtures.row(92, "晴空物语 S01E01.mkv", daysAgo: 1, folder: goneFolder.path)]).allTitles[0]
        var goneCol = goneFilm
        goneCol.isCollection = true; goneCol.collectionID = "91"; goneCol.collectionPartCount = 1
        goneCol.memberFilms = [.init(title: goneFilm, releaseDate: "2020-01-01", tmdbMovieID: "71")]
        let goneCinemaEntry = CinemaEntry(id: "c-gone", sourceID: "local", relativePath: "时轨之门.mkv",
                                          title: "时轨之门", isAvailable: true, identityKey: goneFilm.key,
                                          stableURL: goneFilm.resumeItem.url)
        let goneCinema = CinemaTitle(id: goneFilm.key, title: "时轨之门", category: .movie,
                                     entries: [goneCinemaEntry], primaryEntryID: goneCinemaEntry.id)
        for subject in [TitleStillSubject.home(goneFilm), .home(goneSeries), .home(goneCol), .cinema(goneCinema)] {
            #expect(isEmptyOutcome(await r.read(subject)))
        }

        // Frame-absent rows (1b, 2b, 3b, 4b): use TitleStillService with frame = .absent to cover Col 1, 2, 3, 4, 5, 6, 7 cleanly.
        var allowMatch = true
        var sidecarState: CatalogArtwork.BackdropResult = .absent
        var frameState: FlayerThumbnailCache.StillFrameResult = .absent
        var matchMode: String = "none" // none, noPicture, failed
        func makeRigService() -> TitleStillService {
            TitleStillService(.init(
                store: r.store,
                client: { r.online.tmdbClient() },
                history: { true },
                allows: { _ in allowMatch },
                server: { _ in nil },
                locate: { subject, online in
                    let part: (video: URL, key: String, members: [String], media: TMDBMediaType, id: String?)?
                    switch subject {
                    case .home(let t): part = await r.session.home.titleDetail.stillPart(for: t)
                    case .cinema(let c):
                        if let h = c.asHomeTitle() { part = await r.session.home.titleDetail.stillPart(for: h) } else { part = nil }
                    default: part = nil
                    }
                    guard let part else {
                        return .init(sidecar: .unknown, match: .unknown, localFrame: .unknown, driveFrame: .absent)
                    }
                    let match: TitleStillService.SourceLocation<TitleStillService.Match>
                    if !online {
                        match = .unknown
                    } else if matchMode == "none" {
                        match = .absent
                    } else if matchMode == "noPicture" {
                        match = .known((part.media, part.media == .tv ? "81" : "71", nil))
                    } else {
                        match = .known((part.media, part.media == .tv ? "81" : "71", TMDBDetailImage(kind: .backdrop, path: "/fail-rig.jpg")))
                    }
                    return .init(sidecar: .known(part.video), match: match, localFrame: .known(part.video), driveFrame: .absent)
                },
                localFrame: { _ in frameState },
                driveFrame: { _ in .absent },
                candidates: { _ in [] },
                sidecar: { _ in sidecarState },
                details: { media, id, lang, gen, client, check, collectionCheck in
                    try await r.session.home.titleDetail.fetchDetailsByID(media: media, providerID: id, language: lang,
                                                                         generation: gen, client: client, isAllowed: check,
                                                                         collectionAllowed: collectionCheck)
                }
            ))
        }

        func readRig(_ service: TitleStillService, _ subject: TitleStillSubject) async -> [TitleStill?] {
            var out: [TitleStill?] = []
            for await v in service.updates(for: subject) { out.append(v) }
            return out
        }

        let frameImage = try #require(NSImage(data: r.picture))
        for subject in localSubjects {
            let rigService = makeRigService()
            // Rows 1b/2b/3b/4b (frame absent):
            frameState = .absent; sidecarState = .absent
            // Col 1: matching off -> ends without a value
            allowMatch = false; matchMode = "none"
            #expect(isEmptyOutcome(await readRig(rigService, subject)))
            // Col 2: matching on without a match -> nil
            allowMatch = true; matchMode = "none"
            #expect(isNilOutcome(await readRig(rigService, subject)))
            // Col 3: match without a picture -> nil
            matchMode = "noPicture"; await r.wire.setBackdrops(movie: nil, tv: nil)
            #expect(isNilOutcome(await readRig(rigService, subject)))
            // Col 4: download failed -> ends without a value
            matchMode = "failed"; r.imageWire.update { $0.imageStatus = 404 }
            #expect(isEmptyOutcome(await readRig(rigService, subject)))
            r.imageWire.update { $0.imageStatus = 200; $0.imageData = r.picture }
            // Col 5: side-car folder unreachable -> ends without a value
            matchMode = "none"; sidecarState = .unavailable
            #expect(isEmptyOutcome(await readRig(rigService, subject)))
            // Col 6: frame failed -> ends without a value
            sidecarState = .absent; frameState = .unavailable
            #expect(isEmptyOutcome(await readRig(rigService, subject)))
            // Col 7: everything answered with nothing -> nil
            frameState = .absent
            #expect(isNilOutcome(await readRig(rigService, subject)))

            // Rows 1a/2a/3a/4a (frame available). A new service per column: a remembered frame would answer for the fallback.
            frameState = .found(image: frameImage, file: nil); sidecarState = .absent
            // Col 1: matching off -> value (local frame)
            allowMatch = false; matchMode = "none"
            #expect(isValueOutcome(await readRig(makeRigService(), subject)))
            // Col 2: matching on without a match -> value
            allowMatch = true; matchMode = "none"
            #expect(isValueOutcome(await readRig(makeRigService(), subject)))
            // Col 3: match without a picture -> value
            matchMode = "noPicture"
            #expect(isValueOutcome(await readRig(makeRigService(), subject)))
            // Col 4: download failed -> value (falls through to local frame)
            matchMode = "failed"; r.imageWire.update { $0.imageStatus = 404 }
            #expect(isValueOutcome(await readRig(makeRigService(), subject)))
            r.imageWire.update { $0.imageStatus = 200; $0.imageData = r.picture }
            // Col 5 (cold service): sidecar unreachable & file unreachable (frame unavailable) -> ends without a value
            matchMode = "none"; sidecarState = .unavailable; frameState = .unavailable
            #expect(isEmptyOutcome(await readRig(makeRigService(), subject)))
        }
    }
}

// MARK: - Corrections after the review

extension TitleStillCasesTests {
    @Test func rememberedDriveFrameIsComparedWithTheFileThatIsThereNow() async throws {
        let r = try ShippedRig(label: "r4-frame-other-file"); defer { r.finish() }
        await r.session.home.settled()
        let folderURL = URL(string: "https://drive.invalid/r4/")!
        func entry(_ size: Int64) -> NetworkShareEntry {
            .init(url: folderURL.appendingPathComponent("时轨之门.mkv"), name: "时轨之门.mkv", kind: .media,
                  size: size, modified: Date(timeIntervalSince1970: Double(size)))
        }
        let first = entry(100), replaced = entry(200), bare = entry(300)
        let ref = r.seedRemoteFolder(folderURL, entries: [first])
        let query = try #require(r.browser.detailOutput(for: first)?.query)
        _ = try r.storeDriveFrame(for: first, in: ref)
        #expect(await r.read(.drive(query)).compactMap { $0?.pixelWidth } == [480])
        // The same file again: one value and nothing new.
        #expect(await r.read(.drive(query)).compactMap { $0?.pixelWidth } == [480])

        // Another file of the same title with its own stored frame: the old one first, then the new one.
        _ = r.seedRemoteFolder(folderURL, entries: [replaced])
        #expect(r.browser.detailOutput(for: replaced)?.query == query)
        let stable = try #require(r.listing.stableSource(for: replaced, in: ref))
        let identity = DriveFileIdentity(entry: replaced, stable: stable, source: ref.source)
        let cache = DriveFrameCache(directories: r.library.library.artworkDirectories)
        let other = DrivePicture(kind: .driveFrame, imageData: ArtworkTestSupport.flatJPEG(width: 320, height: 180),
                                 pixelWidth: 320, pixelHeight: 180, cacheKey: "drive-frame:" + identity.cacheKey)
        #expect(cache.storeFrame(other, for: identity, persistHistory: true))
        cache.flush(isPersistAllowed: { true })
        let changed = await r.read(.drive(query))
        #expect(changed.compactMap { $0?.pixelWidth } == [480, 320] && changed.count == 2)
        #expect(r.session.stills.cached(.drive(query))?.pixelWidth == 320)

        // A third file without a stored frame: the remembered frame belongs to something else.
        _ = r.seedRemoteFolder(folderURL, entries: [bare])
        let gone = await r.read(.drive(query))
        #expect(gone.count == 2 && gone.first??.pixelWidth == 320 && gone.last! == nil)
        #expect(r.session.stills.cached(.drive(query)) == nil)
        #expect(r.listing.listed.isEmpty && r.imageWire.count == 0)
    }

    @Test func musicInTheListingDoesNotUseUpTheSixtyPlaces() async throws {
        let r = try ShippedRig(label: "r4-listing-music"); defer { r.finish() }
        await r.session.home.settled()
        let folder = r.library.root.appendingPathComponent("listing-music", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let video = folder.appendingPathComponent("时轨之门.mkv")
        let art = folder.appendingPathComponent("时轨之门-fanart.jpg")
        try Data([1]).write(to: video)
        try r.picture.write(to: art)
        var entries = (0..<60).map { n -> NetworkShareEntry in
            let name = "雾港的回声 \(n).mp3"
            return .init(url: folder.appendingPathComponent(name), name: name, kind: .media, size: 1,
                         modified: Date(timeIntervalSince1970: Double(1000 + n)))
        }
        entries.append(.init(url: video, name: video.lastPathComponent, kind: .media, size: 1, modified: Date(timeIntervalSince1970: 100)))
        let ref = r.seedVolumeFolder(folder, entries: entries)
        let hit = await r.session.stills.newest(in: ref)
        #expect(hit?.still.source == .sidecar && hit?.still.file?.path == art.path)
    }

    @Test func musicInTheLibraryDoesNotUseUpTheSixtyPlaces() async throws {
        let r = try ShippedRig(label: "r4-library-music"); defer { r.finish() }
        await r.session.home.settled()
        let folder = r.library.root.appendingPathComponent("library-music", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let video = folder.appendingPathComponent("时轨之门.mkv")
        let art = folder.appendingPathComponent("时轨之门-fanart.jpg")
        try Data([1]).write(to: video)
        try r.picture.write(to: art)
        _ = try r.library.insert("时轨之门.mkv", daysAgo: 10, folder: folder.path)
        for n in 0..<60 {
            _ = try r.library.insert("雾港的回声 \(n).\(n.isMultiple(of: 2) ? "mp3" : "FLAC")", daysAgo: 1, folder: folder.path)
        }
        #expect(r.library.library.newestStillItems(in: folder).map(\.url.lastPathComponent) == ["时轨之门.mkv"])
        let hit = await r.session.stills.newest(in: DriveFolderRef(source: .volume(folder), url: folder))
        #expect(hit?.still.source == .sidecar && hit?.still.file?.path == art.path)
    }

    @Test func shippedLocalFrameTimeFollowsTheLibraryDuration() async throws {
        let r = try ShippedRig(label: "r4-frame-time"); defer { r.finish() }
        await r.session.home.settled()
        let times = OSAllocatedUnfairLock(initialState: [Double]())
        let frame = ArtworkTestSupport.flatJPEG(width: 320, height: 180)
        let cache = FlayerThumbnailCache(directory: r.library.root.appendingPathComponent("rows", isDirectory: true),
                                        persistsThumbnails: { false }, extractFrame: { _, time, _ in
            times.withLock { $0.append(time) }
            return NSImage(data: frame).map { .init(image: $0) }
        })
        r.session.slots.set(cache, for: FlayerSession.stillThumbnailsSlot)
        let row = try r.library.insert("时轨之门.mkv", daysAgo: 1, duration: 90, folder: r.library.root.path)
        try Data([1]).write(to: row.url)
        let title = HomeFixtures.model([HomeFixtures.row(row.id, "时轨之门.mkv", daysAgo: 1, folder: r.library.root.path)]).allTitles[0]
        r.setMatching(false)
        #expect(await r.read(.home(title)).compactMap { $0 }.map(\.source) == [.frame])
        #expect(times.withLock { $0 } == [30])
    }
}

// MARK: - A film that lies in a series folder

extension TitleStillCasesTests {
    /// A volume folder in the current listing with no detail page open. The number is the file's date.
    private func seedSeriesFolder(_ r: ShippedRig, files: [(String, Int)]) throws -> (folder: DriveFolderRef, entries: [NetworkShareEntry]) {
        let folder = r.library.root.appendingPathComponent("晴空物语", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let entries = try files.map { name, date -> NetworkShareEntry in
            let video = folder.appendingPathComponent(name)
            try Data([1]).write(to: video)
            return .init(url: video, name: name, kind: .media, size: 1, modified: Date(timeIntervalSince1970: Double(date)))
        }
        r.browser.closeDetail()
        r.browser.seedForSnapshot(selection: .volume(folder), path: [
            .init(title: "Drive", target: .folder(folder)), .init(title: "晴空物语", target: .folder(folder))
        ], files: entries)
        return (DriveFolderRef(source: .volume(folder), url: folder), entries)
    }

    private func sidecar(_ r: ShippedRig, _ entry: NetworkShareEntry) throws -> URL {
        let art = entry.url.deletingLastPathComponent()
            .appendingPathComponent(entry.url.deletingPathExtension().lastPathComponent + "-fanart.jpg")
        try r.picture.write(to: art)
        return art
    }

    private func storeFrame(_ r: ShippedRig, _ entry: NetworkShareEntry, in folder: DriveFolderRef, width: Int, height: Int) throws {
        let stable = try #require(r.listing.stableSource(for: entry, in: folder))
        let identity = DriveFileIdentity(entry: entry, stable: stable, source: folder.source)
        let cache = DriveFrameCache(directories: r.library.library.artworkDirectories)
        let picture = DrivePicture(kind: .driveFrame, imageData: ArtworkTestSupport.flatJPEG(width: width, height: height),
                                   pixelWidth: width, pixelHeight: height, cacheKey: "drive-frame:" + identity.cacheKey)
        #expect(cache.storeFrame(picture, for: identity, persistHistory: true))
        cache.flush(isPersistAllowed: { true })
    }

    @Test(arguments: [
        // Newest last. The widths are the stored frames; nil is a file without one.
        [("晴空物语 S01E01.mkv", 320), ("晴空物语 S01E02.mkv", 400), ("时轨之门.mkv", nil)],
        // Another series' newer episode carries the same query.
        [("晴空物语 S01E01.mkv", 320), ("晴空物语 S01E02.mkv", 400), ("星环战记 S01E01.mkv", 432), ("时轨之门.mkv", nil)],
        // No episode names the series itself: still an episode.
        [("S01E01.mkv", 320), ("S01E02.mkv", 400), ("时轨之门.mkv", nil)]
    ] as [[(String, Int?)]])
    func filmInASeriesFolderDoesNotStandForTheSeries(files: [(String, Int?)]) async throws {
        let r = try ShippedRig(label: "r4-series-folder"); defer { r.finish() }
        await r.session.home.settled()
        let (folder, entries) = try seedSeriesFolder(r, files: files.enumerated().map { ($1.0, 100 * ($0 + 1)) })
        let film = entries[entries.count - 1]
        _ = try sidecar(r, film)
        for (entry, file) in zip(entries, files) {
            if let width = file.1 { try storeFrame(r, entry, in: folder, width: width, height: width * 9 / 16) }
        }
        let query = try #require(r.browser.detailOutput(for: entries[0])?.query)
        for entry in entries { #expect(r.browser.detailOutput(for: entry)?.query == query) }
        let values = await r.read(.drive(query))
        #expect(values.compactMap { $0 }.map(\.source) == [.frame])
        #expect(values.compactMap { $0 }.map(\.pixelWidth) == [400])
    }

    @Test(arguments: [["时轨之门 (2011).mkv"], ["时轨之门 (2011).mkv", "时轨之门 (2011) 1080p.mkv"]])
    func folderOfFilmsStillShowsItsNewestEntry(names: [String]) async throws {
        let r = try ShippedRig(label: "r4-films-only"); defer { r.finish() }
        await r.session.home.settled()
        let (_, entries) = try seedSeriesFolder(r, files: names.enumerated().map { ($1, 100 * ($0 + 1)) })
        let art = try entries.map { try sidecar(r, $0) }
        let query = try #require(r.browser.detailOutput(for: entries[0])?.query)
        for entry in entries { #expect(r.browser.detailOutput(for: entry)?.query == query) }
        let values = await r.read(.drive(query))
        #expect(values.compactMap { $0 }.map(\.file?.path) == [art.last?.path])
    }

    @Test func newestShowsTheFilmInASeriesFolderWithoutRememberingItForTheSeries() async throws {
        let r = try ShippedRig(label: "r4-newest-film"); defer { r.finish() }
        await r.session.home.settled()
        let (folder, entries) = try seedSeriesFolder(r, files: [("晴空物语 S01E01.mkv", 100), ("晴空物语 S01E02.mkv", 200), ("时轨之门.mkv", 900)])
        let art = try sidecar(r, entries[2])
        let query = try #require(r.browser.detailOutput(for: entries[0])?.query)
        #expect(r.browser.detailOutput(for: entries[2])?.query == query)
        let hit = try #require(await r.session.stills.newest(in: folder))
        #expect(hit.subject == .drive(query) && hit.still.source == .sidecar && hit.still.file?.path == art.path)
        #expect(r.session.stills.cached(.drive(query)) == nil)
    }
}
