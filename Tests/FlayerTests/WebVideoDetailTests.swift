import Foundation
import Testing
@testable import Flayer

@Suite("Web-Video Detail Page (BE3 Part 3)")
struct WebVideoDetailTests {
    private static let epoch = Date(timeIntervalSince1970: 1_760_000_000)

    @Test @MainActor func webVideoDetailPageAcceptsAndPlaysItsOwnNetworkURLWithoutOnlineLookup() async throws {
        let root = try ArtworkTestSupport.scratchFolder("web-video-detail")
        defer { try? FileManager.default.removeItem(at: root) }

        let library = MediaLibrary(databaseURL: root.appendingPathComponent("library.sqlite"))
        let store = try #require(library.artworkStore)
        let db = try #require(library.database)

        let webURL = try #require(URL(string: "https://video.example.invalid/watch?v=10042"))
        let otherWebURL = try #require(URL(string: "https://video.example.invalid/watch?v=10099"))
        let stamp = Self.epoch.timeIntervalSince1970
        try db.run("""
            INSERT INTO media (path, title, kind, container, file_size, date_added, last_played, play_count, duration, resume_position, watched)
            VALUES (?, '晴空物语 PV', 'url', '', 0, ?, ?, 1, 1800, 420, 0)
            """, [.text(webURL.absoluteString), .real(stamp), .real(stamp)])
        let mediaID = db.lastInsertRowID
        try db.run("""
            INSERT INTO media (path, title, kind, container, file_size, date_added, last_played, play_count, duration, resume_position, watched)
            VALUES (?, '雾港的回声 PV', 'url', '', 0, ?, ?, 1, 1200, 180, 0)
            """, [.text(otherWebURL.absoluteString), .real(stamp - 10), .real(stamp - 10)])

        let transport = FakeArtworkTransport(FakeArtworkTransport.Router())
        let clock = FakeArtworkClock(Self.epoch)
        let online = OnlineArtworkService.fake(transport: transport, clock: clock, keys: .fake(saved: OnlineFixtures.key))
        let preferences = FlayerPreferencesStore(fileURL: root.appendingPathComponent("prefs.json"))
        preferences.value.persistHistory = true
        preferences.value.onlinePosterMatching = true

        var openedRequests: [FlayerOpenRequest] = []
        let home = FlayerHomeService(
            library: library,
            preferences: preferences,
            online: online,
            builder: HomeModelBuilder(fileExists: { _ in false }, acceptsRemote: { _ in false }),
            discoverer: TitleDetailFolderDiscoverer(cacheLifetime: 0),
            isPassive: false,
            opener: { openedRequests.append($0) }
        )
        defer {
            home.model.reader.close()
            store.close()
            library.close()
        }
        home.applyPreferences()
        await home.settled()
        await home.model.refreshAndWait()

        let webTitle = try #require(home.model.model.allTitles.first(where: { $0.key == "network-\(mediaID)" }))
        #expect(HomeModelBuilder.isNetworkKey(webTitle.key))
        #expect(webTitle.items.map(\.url) == [webURL])

        // Reader accepts the title's own network URL and ignores other network rows.
        let reader = TitleDetailLocalReader(
            databaseURL: root.appendingPathComponent("library.sqlite"),
            fileExists: { _ in false },
            acceptsRemote: { _ in false }
        )
        let local = reader.read(title: webTitle, posterFile: nil)
        #expect(local.isWebVideo)
        #expect(local.kind == .other)
        #expect(local.files.count == 1)
        #expect(local.files.first?.url == webURL)
        #expect(local.playbackFile?.url == webURL)
        let continueReq = try #require(local.continueRequest)
        if case .url(let u) = continueReq.source {
            #expect(u == webURL)
        } else {
            Issue.record("Expected .url source on continueRequest")
        }
        #expect(continueReq.startTime == 420)
        let startReq = try #require(local.playFromStartRequest)
        if case .url(let u) = startReq.source {
            #expect(u == webURL)
        } else {
            Issue.record("Expected .url source on playFromStartRequest")
        }
        #expect(startReq.startTime == 0)

        // Header Play button and file row both work.
        let primary = TitleDetailCard.primary(local: local, missing: [])
        #expect(primary.isEnabled == true)
        #expect(primary.showsFromStart == true)
        let rows = TitleDetailFiles.rows(local: local, missing: [])
        #expect(rows.count == 1)
        #expect(rows[0].id == mediaID)
        #expect(rows[0].isMissing == false)
        #expect(rows[0].canReveal == false)

        // Queue builder produces a playable `.url` MediaSource for the web video URL.
        let queue = TitleDetailQueueBuilder.sources(for: local, targetURL: webURL)
        #expect(queue.count == 1)
        #expect(queue[0].url == webURL)
        #expect(queue[0].kind == .url)

        // Model run loads the detail page without triggering any TMDB / online artwork request,
        // and leaves `enrichment == nil` so the card does not display a spurious "匹配海报…" hint.
        let model = TitleDetailModel(title: webTitle, home: home)
        await model.run()
        #expect(model.local.files.count == 1)
        #expect(model.local.playbackFile?.url == webURL)
        let modelContinueReq = try #require(model.local.continueRequest)
        if case .url(let u) = modelContinueReq.source {
            #expect(u == webURL)
        } else {
            Issue.record("Expected .url source on model continueRequest")
        }
        #expect(modelContinueReq.startTime == 420)
        #expect(model.enrichment == nil)
        var serviceStates: [TitleDetailEnrichment<TMDBTitleDetails>] = []
        for await state in home.titleDetail.titleDetails(for: webTitle) {
            serviceStates.append(state)
        }
        #expect(serviceStates == [.none(.noMatch)])
        #expect(transport.requests.isEmpty)
        #expect(store.identity(mediaID: mediaID) == nil)

        // Playing from the detail page passes the web video's own URL and resume time to the opener and loads a 1-item playlist.
        let defaults = TemporaryDefaults.make()
        let playlist = PlaylistStore(fileURL: root.appendingPathComponent("playlist.json"), defaults: defaults, persistHistory: false)
        let controller = PlaybackCoordinator(
            configuration: .init(softwareRendering: true, audioEnabled: false, persistHistory: false, playbackRangeStorageURL: nil),
            playlist: playlist, library: library, commandDefaults: defaults
        )
        let session = FlayerSession(controller: controller)
        session.home = home
        model.play(modelContinueReq, session: session)
        #expect(openedRequests.count == 1)
        if case .url(let openedURL)? = openedRequests.first?.source {
            #expect(openedURL == webURL)
        } else {
            Issue.record("Expected opener to receive .url(webURL)")
        }
        #expect(openedRequests.first?.startTime == 420)
        #expect(controller.playlist.items.map(\.url) == [webURL])
        #expect(controller.playlist.currentItem?.url == webURL)
        #expect(session.ui.navigation.origin?.key == webTitle.key)
        #expect(session.ui.navigation.origin?.urls.contains(webURL) == true)

        // Playing from start passes startTime == 0 for the same web video URL.
        let modelStartReq = try #require(model.local.playFromStartRequest)
        model.play(modelStartReq, session: session)
        #expect(openedRequests.count == 2)
        if case .url(let openedURL)? = openedRequests.last?.source {
            #expect(openedURL == webURL)
        } else {
            Issue.record("Expected opener to receive .url(webURL) for playFromStart")
        }
        #expect(openedRequests.last?.startTime == 0)

        // Poster match / image overrides are also refused for `network-` keys without writing an artwork row.
        let dummyCandidate = ArtworkSearchCandidate(
            service: .tmdb, providerID: "9001", title: "晴空物语", year: 2009,
            kind: .film, posterURL: FlayerHomeService.noPosterURL
        )
        let matchResult = await home.choose(dummyCandidate, for: webTitle)
        if case .success = matchResult {
            Issue.record("Expected choose(_:for:) to refuse network- key")
        }
        let imageResult = await home.chooseImage(for: webTitle, at: root.appendingPathComponent("missing.png"))
        if case .success = imageResult {
            Issue.record("Expected chooseImage(for:at:) to refuse network- key")
        }
        #expect(store.record(forKey: webTitle.key) == nil)
        #expect(transport.requests.isEmpty)
        await controller.shutdown()
    }

    @Test @MainActor func posterResolverSkipsOnlineMatchingForNetworkKeyEvenWithMovieShapedURL() async throws {
        let root = try ArtworkTestSupport.scratchFolder("web-video-poster-skip")
        defer { try? FileManager.default.removeItem(at: root) }

        let library = MediaLibrary(databaseURL: root.appendingPathComponent("library.sqlite"))
        let store = try #require(library.artworkStore)
        defer {
            store.close()
            library.close()
        }

        let transport = FakeArtworkTransport(FakeArtworkTransport.Router())
        let clock = FakeArtworkClock(Self.epoch)
        let online = OnlineArtworkService.fake(transport: transport, clock: clock, keys: .fake(saved: OnlineFixtures.key))
        let resolver = ArtworkResolver(store: store, producer: ArtworkProducer(sampleFrames: false))
        await resolver.setProviders(online.providers())
        await resolver.setOnlineEnabled(true)

        let movieShapedURL = try #require(URL(string: "https://video.example.invalid/watch/Sky.Tale.2009.1080p.mp4"))
        _ = await resolver.resolve(
            seriesKey: "network-99",
            items: [ArtworkItem(mediaID: 99, url: movieShapedURL, libraryTitle: "晴空物语")],
            onlineAllowed: true
        )
        #expect(transport.requests.isEmpty)
        #expect(store.identity(mediaID: 99) == nil)
        #expect(store.onlineMatch(forKey: "network-99", kind: "film") == nil)
    }

    @Test @MainActor func liveRoomNeverGetsAHomeTitleOrDetailPage() async throws {
        let root = try ArtworkTestSupport.scratchFolder("live-room-no-detail")
        defer { try? FileManager.default.removeItem(at: root) }

        let library = MediaLibrary(databaseURL: root.appendingPathComponent("library.sqlite"))
        let db = try #require(library.database)
        defer {
            library.artworkStore?.close()
            library.close()
        }

        let liveURL = try #require(URL(string: "https://live.douyin.com/987654321"))
        let stamp = Self.epoch.timeIntervalSince1970
        try db.run("""
            INSERT INTO media (path, title, kind, container, file_size, date_added, last_played, play_count, duration, resume_position, watched)
            VALUES (?, '雾港直播间', 'url', '', 0, ?, ?, 1, 3600, 300, 0)
            """, [.text(liveURL.absoluteString), .real(stamp), .real(stamp)])
        let liveID = db.lastInsertRowID

        let reader = HomeLibraryReader(databaseURL: root.appendingPathComponent("library.sqlite"))
        defer { reader.close() }
        let rows = reader.rows()
        let builder = HomeModelBuilder(fileExists: { _ in false }, acceptsRemote: { _ in false })
        let homeModel = builder.build(rows: rows)
        #expect(homeModel.allTitles.isEmpty)
        #expect(homeModel.hero == nil)
        #expect(homeModel.continueWatching.isEmpty)

        // Even if constructed directly, TitleDetailLocalReader refuses a live room URL.
        let syntheticItem = HomeItem(
            id: liveID, url: liveURL, title: "雾港直播间", season: nil, episode: nil,
            duration: 3600, resumePosition: 300, watched: false, lastPlayed: Self.epoch
        )
        let syntheticTitle = HomeTitle(
            key: "network-\(liveID)", memberKeys: ["network-\(liveID)"], displayTitle: "雾港直播间",
            kind: .film, guess: .unknown, year: nil, items: [syntheticItem], resumeItem: syntheticItem,
            lastPlayed: Self.epoch, progress: 0.1, isFinished: false, isUnfinished: true,
            remainingSeconds: 3300, caption: .none, canReveal: false
        )
        let detailReader = TitleDetailLocalReader(
            databaseURL: root.appendingPathComponent("library.sqlite"),
            fileExists: { _ in false },
            acceptsRemote: { _ in false }
        )
        let local = detailReader.read(title: syntheticTitle, posterFile: nil)
        #expect(local.files.isEmpty)
        #expect(local.playbackFile == nil)
        #expect(local.continueRequest == nil)
        #expect(TitleDetailCard.primary(local: local, missing: []).isEnabled == false)

        // Another live platform room (e.g. live.bilibili.com) is also refused.
        let liveBiliURL = try #require(URL(string: "https://live.bilibili.com/12345678"))
        let liveBiliItem = HomeItem(
            id: liveID + 1, url: liveBiliURL, title: "灯塔直播间", season: nil, episode: nil,
            duration: 3600, resumePosition: 300, watched: false, lastPlayed: Self.epoch
        )
        let liveBiliTitle = HomeTitle(
            key: "network-\(liveID + 1)", memberKeys: ["network-\(liveID + 1)"], displayTitle: "灯塔直播间",
            kind: .film, guess: .unknown, year: nil, items: [liveBiliItem], resumeItem: liveBiliItem,
            lastPlayed: Self.epoch, progress: 0.1, isFinished: false, isUnfinished: true,
            remainingSeconds: 3300, caption: .none, canReveal: false
        )
        let localBili = detailReader.read(title: liveBiliTitle, posterFile: nil)
        #expect(localBili.files.isEmpty)
        #expect(localBili.playbackFile == nil)
    }
}
