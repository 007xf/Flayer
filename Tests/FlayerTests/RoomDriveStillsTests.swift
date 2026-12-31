import AppKit
import os
import SwiftUI
import Testing
@testable import Flayer

/// The pages of the drives ask for the still of their own film: a folder the light rests on, a title's page, an item of a media server.
@Suite("Stills on the drives' ground", .serialized)
@MainActor struct RoomDriveStillsTests {
    private static let size = CGSize(width: 1180, height: 760)
    private static var column: CGSize { CGSize(width: RoomLayout.frame(windowSize: size).contentWidth, height: size.height) }

    /// One film. Its picture is red at full size and blue in every smaller size a page fetches for itself; the poster is green.
    private final class OneFilm: ArtworkTransport, @unchecked Sendable {
        private let lock = NSLock(), large: Data, small: Data, poster: Data
        private var sent: [String] = [], holds = false, holdsSmall = false
        init() throws {
            large = ArtworkTestSupport.encode(try RoomDriveStillsTests.plain(.red, 1280, 720), type: .jpeg)
            small = ArtworkTestSupport.encode(try RoomDriveStillsTests.plain(.blue, 780, 439), type: .jpeg)
            poster = ArtworkTestSupport.encode(try RoomDriveStillsTests.plain(.green, 500, 750), type: .jpeg)
        }
        var paths: [String] { lock.withLock { sent } }
        func forget() { lock.withLock { sent = [] } }
        /// The full size is on its way until this is switched off again.
        func holdLarge(_ on: Bool) { lock.withLock { holds = on } }
        /// The same for the smaller sizes of the film's wide picture.
        func holdSmall(_ on: Bool) { lock.withLock { holdsSmall = on } }

        func send(_ request: ArtworkHTTPRequest) async throws -> ArtworkHTTPResponse {
            let path = request.url.path
            lock.withLock { sent.append(path) }
            while path.contains("/original/"), lock.withLock({ holds }) { try await Task.sleep(for: .milliseconds(5)) }
            while path.hasSuffix("/still.jpg"), !path.contains("/original/"), lock.withLock({ holdsSmall }) { try await Task.sleep(for: .milliseconds(5)) }
            func json(_ object: Any) -> ArtworkHTTPResponse { ArtworkHTTPResponse(status: 200, body: FakeArtworkTransport.json(object)) }
            if request.isImage {
                return ArtworkHTTPResponse(status: 200, body: path.hasSuffix("/poster.jpg") ? poster : path.contains("/original/") ? large : small)
            }
            switch path {
            case "/3/search/movie":
                return json(["page": 1, "results": [["id": 71, "title": "Harbor Lights", "original_title": "Harbor Lights", "release_date": "2021-05-01",
                                                     "poster_path": "/poster.jpg", "backdrop_path": "/still.jpg"]]])
            case "/3/trending/movie/week":
                return json(["results": [["id": 71, "title": "Harbor Lights", "original_title": "Harbor Lights", "release_date": "2021-05-01",
                                          "poster_path": "/poster.jpg", "backdrop_path": "/still.jpg"]]])
            case "/3/discover/tv": return json(["results": [Any]()])
            case "/calendar": return json([Any]())
            case "/3/movie/71":
                return json(["id": 71, "title": "Harbor Lights", "release_date": "2021-05-01", "poster_path": "/poster.jpg", "backdrop_path": "/still.jpg"])
            case "/3/search/tv": return json(["page": 1, "results": [Any]()])
            case "/3/configuration": return json(["images": ["secure_base_url": "https://image.tmdb.org/t/p/", "poster_sizes": ["w500", "original"]]])
            case "/v0/search/subjects": return json(["total": 0, "data": [Any]()])
            case "/search/shows": return json([Any]())
            default: return ArtworkHTTPResponse(status: 404)
            }
        }
    }

    nonisolated private static func plain(_ color: NSColor, _ width: Int, _ height: Int) throws -> CGImage {
        let context = try #require(CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                             bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        context.setFillColor(color.cgColor)
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        return try #require(context.makeImage())
    }

    private static func picture(_ color: NSColor, _ width: Int, _ height: Int) throws -> NSImage {
        NSImage(cgImage: try plain(color, width, height), size: NSSize(width: width, height: height))
    }

    private static func isRed(_ image: CGImage?) -> Bool {
        guard let image, let color = NSBitmapImageRep(cgImage: image).colorAt(x: image.width / 2, y: image.height / 2)?.usingColorSpace(.sRGB) else { return false }
        return color.redComponent > 0.6 && color.greenComponent < 0.3 && color.blueComponent < 0.3
    }

    private enum Shade { case red, green, blue }
    private static func shade(_ image: CGImage?) -> Shade? {
        guard let image, let color = NSBitmapImageRep(cgImage: image).colorAt(x: image.width / 2, y: image.height / 2)?.usingColorSpace(.sRGB) else { return nil }
        let parts = [(Shade.red, color.redComponent), (.green, color.greenComponent), (.blue, color.blueComponent)]
        return parts.max { $0.1 < $1.1 }.flatMap { $0.1 > 0.5 ? $0.0 : nil }
    }

    @MainActor private struct Rig {
        let library: HomeLibraryRig, films: OneFilm, prefs: FlayerPreferencesStore, session: FlayerSession, state: NASBrowserState
        let lookup: LiveDriveOnlineLookup
        var ground: RoomStage { session.ui.stage }
        var folder: NetworkShareEntry { entry("Harbor Lights (2021)", .folder) }
        var file: NetworkShareEntry { entry("Harbor Lights (2021).mkv", .media) }

        init(allowed: Bool, isPassive: Bool = false, client: MediaServerClient? = nil, pictures: any DrivePictureService = GeneratedOnlyDrivePictureService()) async throws {
            library = try HomeLibraryRig(label: "drive-stills")
            films = try OneFilm()
            let prefs = FlayerPreferencesStore(fileURL: library.root.appendingPathComponent("prefs.json"), mediaServerTokens: MemoryMediaServerTokenStore())
            self.prefs = prefs
            prefs.value.persistHistory = true
            if allowed { prefs.keepOnlinePosterMatching() } else { prefs.turnOffOnlinePosterMatching() }
            let defaults = FlayerInMemoryDefaults()
            let playlist = PlaylistStore(fileURL: library.root.appendingPathComponent("playlist.json"), defaults: defaults, persistHistory: false)
            session = FlayerSession(controller: PlaybackCoordinator(configuration: .init(softwareRendering: true, audioEnabled: false, persistHistory: false),
                                                                    playlist: playlist, library: library.library, commandDefaults: defaults))
            session.attachedPreferences = prefs
            let online = OnlineArtworkService.fake(transport: films, clock: FakeArtworkClock(), keys: .fake(saved: OnlineFixtures.key))
            session.home = FlayerHomeService(library: library.library, preferences: prefs, online: online, builder: HomeFixtures.builder,
                                             drives: RemoteDriveRegistry(), isPassive: isPassive)
            session.home.applyPreferences()
            await session.home.settled()
            let policy = OSAllocatedUnfairLock(initialState: DrivePicturePolicy(preferences: prefs.value, networkMediaOpen: false))
            self.policy = policy
            lookup = LiveDriveOnlineLookup(online: online, artworkStore: library.library.artworkStore, policyProvider: { policy.withLock { $0 } })
            state = NASBrowserState(environment: NASBrowserEnvironment(
                mounter: FakeShareMounter(mountPoint: library.root), playlist: playlist, open: { _ in }, openItem: { _, _ in }, loadSubtitle: { _ in },
                makeClient: { client ?? MediaServerClient(account: $0, tokens: MemoryMediaServerTokenStore(), deviceID: "fixture") },
                probe: { _ in throw CancellationError() }, dismiss: {}, mountedVolumes: { [] }, drives: { [] }),
                services: .init(listing: FakeDriveListing(), watch: FakeDriveWatchStore(), pictures: pictures, lookup: lookup))
            state.recordsHistory = { prefs.value.persistHistory }
            state.lookupPolicy = { DrivePicturePolicy(preferences: prefs.value, networkMediaOpen: false) }
            session.driveBrowser = state
            ground.setGeometry(RoomGeometry(size: CGSize(width: 118, height: 76), contentX: 21, scale: 1))
        }

        private let policy: OSAllocatedUnfairLock<DrivePicturePolicy>
        func setMatching(_ on: Bool) async {
            let value = DrivePicturePolicy(persistHistory: true, onlineMatching: on, onlineNoticeAcknowledged: on)
            policy.withLock { $0 = value }
            if on { await session.home.turnOnOnlineMatching() } else { session.home.turnOffOnlineMatching() }
        }

        private func entry(_ name: String, _ kind: NetworkShareEntry.Kind) -> NetworkShareEntry {
            NetworkShareEntry(url: library.root.appendingPathComponent(name), name: name, kind: kind, size: kind == .folder ? nil : 1200, modified: nil)
        }
        func seed(_ files: [NetworkShareEntry]) {
            state.seedForSnapshot(selection: .volume(library.root), path: [.init(title: "volume", target: .folder(library.root))], files: files)
        }
        func identity() throws -> DriveFileIdentity {
            let folder = DriveFolderRef(source: .volume(library.root), url: library.root)
            return DriveFileIdentity(entry: file, stable: try #require(FakeDriveListing().stableSource(for: file, in: folder)), source: folder.source)
        }
        /// A green frame of the file, as the drives keep it.
        func storeFrame() throws {
            let identity = try identity(), cache = DriveFrameCache(directories: library.library.artworkDirectories)
            let data = ArtworkTestSupport.encode(try RoomDriveStillsTests.plain(.green, 480, 270), type: .jpeg)
            #expect(cache.storeFrame(DrivePicture(kind: .driveFrame, imageData: data, pixelWidth: 480, pixelHeight: 270, cacheKey: "drive-frame:" + identity.cacheKey),
                                     for: identity, persistHistory: true))
            cache.flush(isPersistAllowed: { true })
        }
        func page() async -> RoomPageStage {
            await RoomPageStage(DriveBrowserView(session: session, host: .page, state: state, preferences: prefs)
                .environment(\.roomFrame, RoomLayout.frame(windowSize: RoomDriveStillsTests.size)).environment(\.roomStage, ground), size: RoomDriveStillsTests.column)
        }
        func finish() async {
            ground.reset()
            session.home.model.reader.close()
            await session.controller.shutdown()
            library.finish()
        }
    }

    private func with(allowed: Bool, isPassive: Bool = false, client: MediaServerClient? = nil, pictures: any DrivePictureService = GeneratedOnlyDrivePictureService(),
                      _ run: (Rig) async throws -> Void) async throws {
        let rig = try await Rig(allowed: allowed, isPassive: isPassive, client: client, pictures: pictures)
        do { try await FlayerPreferencesStore.$scopedStore.withValue(rig.prefs) { try await run(rig) } } catch { await rig.finish(); throw error }
        await rig.finish()
    }

    private var large: (String) -> Bool { { $0.hasSuffix("/original/still.jpg") } }

    // MARK: A folder

    @Test func aFolderTheKeyboardRestsOnGetsTheStillOfItsFilm() async throws {
        try await with(allowed: true) { rig in
            rig.seed([rig.folder])
            let stage = await rig.page(); defer { stage.close() }
            rig.state.requestInitialItemFocus()
            #expect(await stage.until { rig.ground.subject.id == "drive|" + rig.folder.url.absoluteString }, "\(rig.films.paths)")
            #expect(await stage.until { Self.isRed(rig.ground.still) }, "\(rig.films.paths)")
            #expect(rig.films.paths.filter(large).count == 1, "\(rig.films.paths)")
        }
    }

    /// The match is known from before, so only the permission keeps the picture from being fetched.
    @Test func aFolderIsNotAskedForWithoutThePermissionAndIsOnceItIsGiven() async throws {
        try await with(allowed: true) { rig in
            let query = try #require(DriveFolderLookupRule.query(forFolderName: rig.folder.name, parents: []))
            let policy = DrivePicturePolicy(persistHistory: true, onlineMatching: true, onlineNoticeAcknowledged: true)
            guard case .matched = await rig.lookup.lookup(query, policy: policy, includeDetails: false) else { Issue.record("no match"); return }
            await rig.setMatching(false)
            rig.films.forget()
            let held = try Self.picture(.blue, 780, 439)
            rig.ground.show(DriveGround(id: rig.folder.url, image: held, query: query).subject)
            try await Task.sleep(for: .milliseconds(500))
            #expect(rig.films.paths.isEmpty && rig.ground.ground?.kind == .still && !Self.isRed(rig.ground.still), "\(rig.films.paths)")
            await rig.setMatching(true)
            for _ in 0..<500 where !Self.isRed(rig.ground.still) { try await Task.sleep(for: .milliseconds(10)) }
            #expect(Self.isRed(rig.ground.still), "\(rig.films.paths)")
        }
    }

    /// The pictures of the app are drawn from made-up folders, and never ask anybody.
    @Test func aPassiveLibraryAsksForNothing() async throws {
        try await with(allowed: true, isPassive: true) { rig in
            let query = try #require(DriveFolderLookupRule.query(forFolderName: rig.folder.name, parents: []))
            guard case .matched = await rig.lookup.lookup(query, policy: rig.state.lookupPolicy(), includeDetails: false) else { Issue.record("no match"); return }
            rig.films.forget()
            rig.ground.show(DriveGround(id: rig.folder.url, image: try Self.picture(.blue, 780, 439), query: query).subject)
            try await Task.sleep(for: .milliseconds(500))
            #expect(rig.films.paths.isEmpty && rig.ground.ground?.kind == .still, "\(rig.films.paths)")
        }
    }

    // MARK: The page of a title

    @Test func aTitleOfADriveGetsItsStillAndAsksForNothingWithoutThePermission() async throws {
        for allowed in [true, false] {
            try await with(allowed: true) { rig in
                rig.seed([rig.file])
                if !allowed {
                    // The match is known from before, so only the permission keeps the picture from being fetched.
                    let query = try #require(rig.state.detailOutput(for: rig.file)?.query)
                    guard case .matched = await rig.lookup.lookup(query, policy: rig.state.lookupPolicy(), includeDetails: false) else { Issue.record("no match"); return }
                    await rig.setMatching(false)
                    rig.films.forget()
                }
                let stage = await rig.page(); defer { stage.close() }
                rig.state.showDetail(rig.file)
                try #require(rig.state.detail != nil)
                #expect(await stage.until { rig.ground.subject.id == "drive|" + rig.file.url.absoluteString })
                if !allowed {
                    try await Task.sleep(for: .milliseconds(500))
                    await stage.settle()
                    #expect(rig.films.paths.isEmpty && rig.ground.still == nil, "\(rig.films.paths)")
                    await rig.setMatching(true)
                }
                #expect(await stage.until { Self.isRed(rig.ground.still) }, "\(allowed) \(rig.films.paths)")
                #expect(rig.films.paths.filter(large).count == 1, "\(allowed) \(rig.films.paths)")
            }
        }
    }

    /// The page's own pictures come while the large one is on its way: it is not fetched a second time.
    @Test func theLargePictureIsFetchedOnceWhileThePagesOwnOnesArrive() async throws {
        try await with(allowed: true) { rig in
            rig.films.holdLarge(true)
            rig.seed([rig.file])
            let stage = await rig.page(); defer { stage.close() }
            rig.state.showDetail(rig.file)
            #expect(await stage.until { if case .drive(_, let still?, _) = rig.ground.subject.source { still.size.width > still.size.height } else { false } }, "\(rig.films.paths)")
            #expect(await stage.until { rig.films.paths.contains(where: large) })
            // The smaller one of the page is another picture for the same film.
            rig.ground.show(RoomSubject(id: rig.ground.subject.id, source: .drive(try #require(rig.state.detail?.binding.query), still: try Self.picture(.blue, 640, 360), poster: nil)))
            try await Task.sleep(for: .milliseconds(1500))
            #expect(!Self.isRed(rig.ground.still) && rig.ground.still != nil)
            rig.films.holdLarge(false)
            #expect(await stage.until { Self.isRed(rig.ground.still) }, "\(rig.films.paths)")
            #expect(rig.films.paths.filter(large).count == 1, "\(rig.films.paths)")
        }
    }

    /// The blue picture of the title that the drives fetched for the file's tile.
    private static func onlinePicture() throws -> DrivePictureState {
        .picture(DrivePicture(kind: .onlineBackdrop, imageData: ArtworkTestSupport.encode(try plain(.blue, 780, 439), type: .jpeg), pixelWidth: 780, pixelHeight: 439,
                              cacheKey: "fixture:online"))
    }

    /// The picture of the file is one that was made for the title: a stored frame is not better than that.
    @Test func aStoredFrameDoesNotTakeThePlaceOfAnOnlinePictureOfTheFile() async throws {
        let pictures = FakeDrivePictureService()
        try await with(allowed: true, pictures: pictures) { rig in
            rig.films.holdLarge(true); rig.films.holdSmall(true)
            defer { rig.films.holdLarge(false); rig.films.holdSmall(false) }
            pictures.script(try Self.onlinePicture(), for: try rig.identity())
            try rig.storeFrame()
            rig.seed([rig.file])
            let stage = await rig.page(); defer { stage.close() }
            rig.state.showDetail(rig.file)
            #expect(await stage.until { Self.shade(rig.ground.still) == .blue }, "\(rig.films.paths)")
            #expect(await stage.until { rig.films.paths.contains(where: large) })
            for _ in 0..<100 {
                try await Task.sleep(for: .milliseconds(10))
                await stage.settle(1)
                guard Self.shade(rig.ground.still) == .blue else { Issue.record("the frame took its place"); break }
            }
        }
    }

    enum OnlineSource: CaseIterable { case lookup, file, still }

    /// 在线匹配 is switched off while the page is open: what came from the online services leaves the ground, whoever had fetched it.
    @Test(arguments: OnlineSource.allCases, [true, false]) func withoutThePermissionTheGroundIsTheFrameOrThePoster(_ from: OnlineSource, hasFrame: Bool) async throws {
        let pictures = FakeDrivePictureService()
        try await with(allowed: true, pictures: pictures) { rig in
            // The page is drawn outside of this task, and reads the settings of the process there.
            FlayerPreferencesStore.setProcessWideStore(rig.prefs)
            defer { FlayerPreferencesStore.setProcessWideStore(nil) }
            rig.films.holdLarge(from != .still); rig.films.holdSmall(from != .lookup)
            defer { rig.films.holdLarge(false); rig.films.holdSmall(false) }
            pictures.script(from == .file ? try Self.onlinePicture() : .generated(.notRead), for: try rig.identity())
            if hasFrame { try rig.storeFrame() }
            rig.seed([rig.file])
            let stage = await rig.page(); defer { stage.close() }
            rig.state.showDetail(rig.file)
            #expect(await stage.until { Self.shade(rig.ground.still) == (from == .still ? .red : .blue) }, "\(rig.films.paths)")
            #expect(await stage.until { if case .drive(_, _, .some) = rig.ground.subject.source { true } else { false } }, "the poster is there")
            await rig.setMatching(false)
            if hasFrame {
                #expect(await stage.until { Self.shade(rig.ground.still) == .green }, "the stored frame")
            } else {
                #expect(await stage.until { rig.ground.still == nil && rig.ground.ground?.kind == .poster }, "the poster")
            }
            try await Task.sleep(for: .milliseconds(300))
            await stage.settle()
            #expect(hasFrame ? Self.shade(rig.ground.still) == .green : rig.ground.still == nil, "and it stays so")
        }
    }

    /// A frame of the file is stored from an earlier visit. The page's own wide picture stays over it while the large one is on its way.
    @Test func aStoredFrameLeavesThePagesPictureWhereItIs() async throws {
        try await with(allowed: true) { rig in
            rig.films.holdLarge(true)
            try rig.storeFrame()
            rig.seed([rig.file])
            let stage = await rig.page(); defer { stage.close() }
            rig.state.showDetail(rig.file)
            #expect(await stage.until { Self.shade(rig.ground.still) == .blue }, "\(rig.films.paths)")
            #expect(await stage.until { rig.films.paths.contains(where: large) })
            for _ in 0..<100 {
                try await Task.sleep(for: .milliseconds(10))
                await stage.settle(1)
                guard Self.shade(rig.ground.still) == .blue else { Issue.record("the frame took its place"); break }
            }
            rig.films.holdLarge(false)
            #expect(await stage.until { Self.shade(rig.ground.still) == .red }, "\(rig.films.paths)")
        }
    }

    @Test func aPageWithoutAPictureNamesNoFilmAndARelatedOneIsAnotherTitle() throws {
        let id = URL(fileURLWithPath: "/fixture/a.mkv"), still = try Self.picture(.blue, 320, 180)
        let query = try #require(DriveFolderLookupRule.query(forFolderName: "Harbor Lights (2021)", parents: []))
        #expect(DriveDetailScreen.subject(id: id, query: query, chosen: nil, still: nil, poster: nil) == nil, "the film before it stays on the ground")
        let own = try #require(DriveDetailScreen.subject(id: id, query: query, chosen: nil, still: still, poster: nil))
        #expect(own.source == .drive(query, still: still, poster: nil))
        let other = try #require(DriveDetailScreen.subject(id: id, query: query, chosen: "b", still: still, poster: nil))
        #expect(other.id != own.id && other.source == .pictures(still: still, poster: nil))
        #expect(DriveDetailScreen.subject(id: id, query: nil, chosen: nil, still: still, poster: nil)?.source == .pictures(still: still, poster: nil))
    }

    // MARK: A film of a chart

    /// The charts as the page has them, the film of the first shelf on the ground: its poster, and in its place the still when that comes.
    @Test func aFilmOfAChartGetsItsStillInThePlaceOfItsPoster() async throws {
        try await with(allowed: true) { rig in
            let session = rig.session
            rig.prefs.value.vodEnabled = true
            rig.prefs.value.setVodOptIn(.homeRankings, to: true)
            rig.prefs.value.vodSources = [try VodSource(address: "https://fixture.invalid")]
            rig.prefs.value.vodSupply.options.animeOnlyCharts = false
            session.vod.chartQueue = ArtworkRequestQueue(transport: rig.films, clock: FakeArtworkClock(), minimumInterval: 0)
            session.vod.chartKeyLookup = .fake(saved: OnlineFixtures.key)
            session.ui.vodPageMode = .search
            rig.films.holdLarge(true)
            let poster = ArtworkTestSupport.encode(try Self.plain(.green, 500, 750), type: .jpeg)
            let stage = await RoomPageStage(VodChartsLive(session: session).environment(\.vodPosterCache, VodPosterCache { _ in poster })
                .environment(\.roomFrame, RoomLayout.frame(windowSize: Self.size)).environment(\.roomStage, rig.ground), size: Self.column)
            defer { stage.close(); session.vod.itemStore.close() }
            #expect(await stage.until { rig.ground.ground?.kind == .poster }, "\(rig.ground.subject.id) \(rig.films.paths)")
            #expect(await stage.until { rig.films.paths.contains(where: large) }, "\(rig.films.paths)")
            #expect(rig.ground.still == nil, "the poster stands there meanwhile")
            rig.films.holdLarge(false)
            #expect(await stage.until { Self.isRed(rig.ground.still) }, "\(rig.films.paths)")
            #expect(rig.films.paths.filter(large).count == 1, "\(rig.films.paths)")
        }
    }

    private enum Refusal: CaseIterable { case unanswered, matchingOff, animeOnly }

    @Test(arguments: Refusal.allCases) private func aChartsStillIsNotAskedForUntilItMayBe(_ refusal: Refusal) async throws {
        try await with(allowed: true) { rig in
            rig.prefs.value.vodEnabled = true
            rig.prefs.value.vodSupply.options.animeOnlyCharts = refusal == .animeOnly
            switch refusal {
            case .unanswered: rig.prefs.value.onlinePosterMatching = true; rig.prefs.value.onlinePosterNoticeVersion = 0
            case .matchingOff: rig.prefs.turnOffOnlinePosterMatching()
            case .animeOnly: break
            }
            var entry = VodChartEntry(id: 71, title: "Harbor Lights", originalTitle: "Harbor Lights", year: 2021, weekday: nil)
            entry.backdropPath = "/still.jpg"
            let card = VodChartsRules.card(from: entry, kind: .movies)
            rig.films.forget()
            rig.ground.show(card.roomSubject(poster: try Self.picture(.green, 200, 300), entry: entry))
            try await Task.sleep(for: .milliseconds(500))
            #expect(rig.films.paths.isEmpty && rig.ground.ground?.kind == .poster, "\(rig.films.paths)")
            rig.prefs.value.vodSupply.options.animeOnlyCharts = false
            rig.prefs.keepOnlinePosterMatching()
            for _ in 0..<500 where !Self.isRed(rig.ground.still) { try await Task.sleep(for: .milliseconds(10)) }
            #expect(Self.isRed(rig.ground.still), "\(rig.films.paths)")
        }
    }

    /// The page names the entry, by which the still is asked for, only while the film's picture may be had.
    @Test(arguments: [false, true]) func thePageNamesTheEntryOfAChartOnlyWithThePermission(allowed: Bool) async throws {
        try await with(allowed: true) { rig in
            let entry = VodChartEntry(id: 71, title: "Harbor Lights", originalTitle: "Harbor Lights", year: 2021, weekday: nil)
            var data = VodChartsData(weekday: 1, today: 1, calendar: nil, popular: nil)
            data.animeOnly = false; data.tmdbConsent = .allowed
            data.movies = [VodChartsRules.card(from: entry, kind: .movies)]
            let stage = await RoomPageStage(VodChartsBody(data: data, now: Date(), allowsTMDBPicture: { allowed }, entry: { _ in entry })
                .environment(\.roomFrame, RoomLayout.frame(windowSize: Self.size)).environment(\.roomStage, rig.ground), size: Self.column)
            defer { stage.close() }
            #expect(await stage.until { rig.ground.subject.id == "vod.chart.movies.71" })
            #expect(rig.ground.subject.source == (allowed ? .chart(entry, poster: nil) : .pictures(still: nil, poster: nil)))
        }
    }

    // MARK: A media server

    @Test func anItemOfAMediaServerGetsItsOwnStill() async throws {
        let mock = try MockMediaServer(kind: .jellyfin), base = try await mock.start()
        defer { mock.server.stop() }
        let (client, _) = mock.client(base: base), path = "/Items/s1/Images/Backdrop/0"
        let still = ArtworkTestSupport.encode(try Self.plain(.red, 1280, 720), type: .jpeg)
        mock.configure { $0.files[path] = still }
        let item = try JSONDecoder().decode(MediaServerItem.self, from: Data(#"{"Id":"s1","Name":"Harbor Lights","Type":"Movie","BackdropImageTags":["t1"]}"#.utf8))
        // The switch for online posters is about TMDB; the server is the person's own.
        try await with(allowed: false, client: client) { rig in
            rig.state.selectServer(client.account)
            for _ in 0..<300 where rig.state.loading { try await Task.sleep(for: .milliseconds(10)) }
            rig.state.seedForSnapshot(selection: .server(client.account.id), path: [.init(title: "server", target: .library(nil))], items: [item], totalItems: 1,
                                      posters: ["s1": try Self.picture(.green, 200, 300)])
            let stage = await rig.page(); defer { stage.close() }
            #expect(await stage.until { stage.frames["nas.library.poster.s1"] != nil })
            let card = try #require(stage.frames["nas.library.poster.s1"])
            #expect(rig.ground.subject == .empty)
            try await stage.hover(at: CGPoint(x: card.midX, y: card.minY + 40))
            #expect(await stage.until { if case .server(client.account.id, item, _) = rig.ground.subject.source { true } else { false } })
            #expect(await stage.until { Self.isRed(rig.ground.still) })
            #expect(rig.films.paths.isEmpty)
        }
    }
}
