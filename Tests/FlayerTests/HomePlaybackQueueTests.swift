import Foundation
import Testing
@testable import Flayer

private final class QueueTestDrive: RemoteDriveProvider, @unchecked Sendable {
    let id: String
    let displayName: String
    let baseURL: URL
    private let lock = NSLock()
    private var entriesByPath: [String: [NetworkShareEntry]]
    private var resolveCalls = 0
    private var activeListCalls = 0
    private var holdNext = false
    private var gate: CheckedContinuation<Void, Never>?
    private var arrived: CheckedContinuation<Void, Never>?

    private static func normalize(_ path: String) -> String {
        path.count > 1 && path.hasSuffix("/") ? String(path.dropLast()) : path
    }

    init(id: String = "queue-drive", displayName: String = "队列测试网盘", baseURL: URL,
         entriesByPath: [String: [NetworkShareEntry]] = [:]) {
        self.id = id
        self.displayName = displayName
        self.baseURL = WebDAVClient.directoryURL(baseURL)
        self.entriesByPath = Dictionary(uniqueKeysWithValues: entriesByPath.map { (Self.normalize($0.key), $0.value) })
    }

    var rootFolder: RemoteDriveFolder { RemoteDriveFolder(url: baseURL) }
    var resolvedCount: Int { lock.withLock { resolveCalls } }
    var listCallCount: Int { lock.withLock { activeListCalls } }

    func setHoldNext(_ hold: Bool) { lock.withLock { holdNext = hold } }

    func waitForHold() async {
        if lock.withLock({ gate != nil }) { return }
        await withCheckedContinuation { continuation in
            lock.withLock {
                if gate != nil { continuation.resume() }
                else { arrived = continuation }
            }
        }
    }

    func releaseHold() {
        let pending: CheckedContinuation<Void, Never>? = lock.withLock {
            let current = gate
            gate = nil
            return current
        }
        pending?.resume()
    }

    func ownership(of url: URL) -> Int? {
        WebDAVClient.isInside(url, base: baseURL) ? WebDAVClient.pathComponents(baseURL).count : nil
    }

    func list(_ folder: RemoteDriveFolder) async throws -> [NetworkShareEntry] {
        lock.withLock { activeListCalls += 1 }
        return entriesByPath[Self.normalize(WebDAVClient.directoryURL(folder.url).path)] ?? []
    }

    func listIfReady(_ folder: RemoteDriveFolder) async -> [NetworkShareEntry]? {
        let shouldHold: Bool = lock.withLock {
            if holdNext { holdNext = false; return true }
            return false
        }
        if shouldHold {
            await withTaskCancellationHandler {
                await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                    let waiter: CheckedContinuation<Void, Never>? = lock.withLock {
                        gate = continuation
                        let w = arrived
                        arrived = nil
                        return w
                    }
                    waiter?.resume()
                }
            } onCancel: {
                self.releaseHold()
            }
        }
        guard !Task.isCancelled else { return nil }
        return lock.withLock { entriesByPath[Self.normalize(WebDAVClient.directoryURL(folder.url).path)] }
    }

    func playbackSource(for entry: NetworkShareEntry) async throws -> MediaSource {
        lock.withLock { resolveCalls += 1 }
        return stableSource(for: entry)
    }

    func resolve(_ source: MediaSource) async throws -> MediaSource {
        lock.withLock { resolveCalls += 1 }
        return source
    }

    func downloadSubtitle(_ entry: NetworkShareEntry) async throws -> URL {
        throw URLError(.resourceUnavailable)
    }
}

@MainActor
@Suite("Home playback queue and Next")
struct HomePlaybackQueueTests {
    private func makeSession(rig: HomeLibraryRig) -> (FlayerSession, PlaybackCoordinator) {
        let defaults = TemporaryDefaults.make()
        let playlist = PlaylistStore(fileURL: rig.root.appendingPathComponent("playlist.json"), defaults: defaults, persistHistory: false)
        let config = PlaybackCoordinatorConfiguration(softwareRendering: true, audioEnabled: false,
                                                      persistHistory: false, playbackRangeStorageURL: nil)
        let controller = PlaybackCoordinator(configuration: config, playlist: playlist, library: rig.library, commandDefaults: defaults)
        let session = FlayerSession(controller: controller)
        return (session, controller)
    }

    @Test func localTitlePagePlayReplacesOldQueueEnablesNextAndKeepsReturnOrigin() async throws {
        let rig = try HomeLibraryRig(label: "queue-local")
        defer { rig.finish() }
        let dir = rig.root.appendingPathComponent("Series", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)

        let ep1URL = dir.appendingPathComponent("Harbor Lights S01E01.mkv")
        let ep2URL = dir.appendingPathComponent("Harbor Lights S01E02.mkv")
        let ep3URL = dir.appendingPathComponent("Harbor Lights S01E03.mkv")
        let missingEp4URL = dir.appendingPathComponent("Harbor Lights S01E04.mkv")
        for url in [ep1URL, ep2URL, ep3URL] {
            try Data([0x00]).write(to: url)
        }

        let (session, controller) = makeSession(rig: rig)
        defer { Task { @MainActor in await controller.shutdown() } }

        // Seed an unrelated leftover queue.
        let old1 = MediaSource(url: rig.root.appendingPathComponent("Unrelated1.mkv"), kind: .file)
        let old2 = MediaSource(url: rig.root.appendingPathComponent("Unrelated2.mkv"), kind: .file)
        controller.playlist.load(sources: [old1, old2])
        controller.playlist.setCurrent(old2)

        var opened: [FlayerOpenRequest] = []
        session.home.opener = { opened.append($0) }

        let local = TitleDetailLocal(
            titleKey: "harbor lights",
            displayTitle: "Harbor Lights",
            kind: .series,
            files: [
                TitleDetailFile(id: 1, url: ep1URL, title: "Harbor Lights S01E01", season: 1, episode: 1, watched: true),
                TitleDetailFile(id: 2, url: ep2URL, title: "Harbor Lights S01E02", season: 1, episode: 2, duration: 1440, resumePosition: 300),
                TitleDetailFile(id: 3, url: ep3URL, title: "Harbor Lights S01E03", season: 1, episode: 3),
                TitleDetailFile(id: 4, url: missingEp4URL, title: "Harbor Lights S01E04", season: 1, episode: 4),
            ],
            fileExists: { FileManager.default.fileExists(atPath: $0.path) }
        )
        let homeTitle = HomeFixtures.title("Harbor Lights S01E02.mkv")
        let fixture = TitleDetailFixture(local: local, missing: [4])
        let model = TitleDetailModel(title: homeTitle, home: session.home, fixture: fixture)

        session.ui.navigation.openTitle(key: homeTitle.key)
        let ep2 = try #require(local.files.first { $0.episode == 2 })
        model.play(ep2.continueRequest, session: session)

        #expect(opened.count == 1)
        #expect(controller.playlist.items.map(\.url) == [ep1URL, ep2URL, ep3URL], "replaces old queue in episode order and skips missing local ep4")
        #expect(controller.playlist.items.allSatisfy { $0.kind == .file })
        #expect(controller.playlist.currentIndex == 1 && controller.playlist.currentItem?.url == ep2URL)
        #expect(controller.playlist.upcomingItem?.url == ep3URL, "Next is enabled and points to episode 3")

        // Advance to episode 3: return-to-title origin stays valid and closing returns to the title page.
        let next = controller.playlist.next()
        #expect(next?.url == ep3URL)
        session.ui.navigation.mediaChanged(url: ep2URL, hasMedia: true)
        session.ui.navigation.mediaChanged(url: ep3URL, hasMedia: true)
        #expect(session.ui.navigation.origin?.key == homeTitle.key)
        #expect(session.ui.navigation.route == .title(key: homeTitle.key, from: .home))
        session.ui.navigation.mediaChanged(url: nil, hasMedia: false)
        #expect(session.ui.navigation.route == .title(key: homeTitle.key, from: .home))
    }

    @Test func driveTitlePagePlayBuildsStableDriveSourcesWithoutPerItemNetworkCalls() async throws {
        let rig = try HomeLibraryRig(label: "queue-drive")
        defer { rig.finish() }
        let base = try #require(URL(string: "http://127.0.0.1:18691/"))
        let ep1URL = try #require(URL(string: "http://127.0.0.1:18691/Show/Lantern%20S01E01.mkv"))
        let ep2URL = try #require(URL(string: "http://127.0.0.1:18691/Show/Lantern%20S01E02.mkv"))
        let ep3URL = try #require(URL(string: "http://127.0.0.1:18691/Show/Lantern%20S01E03.mkv"))

        let drive = QueueTestDrive(id: "drive-alpha", displayName: "测试云盘", baseURL: base)
        let registry = RemoteDriveRegistry()
        registry.setProviders([drive], for: RemoteDriveGroup("queue-test"))

        let (session, controller) = makeSession(rig: rig)
        defer { Task { @MainActor in await controller.shutdown() } }

        let oldItem = MediaSource(url: rig.root.appendingPathComponent("OldMovie.mkv"), kind: .file)
        controller.playlist.load(sources: [oldItem])
        controller.playlist.setCurrent(oldItem)

        var opened: [FlayerOpenRequest] = []
        session.home.opener = { opened.append($0) }

        let local = TitleDetailLocal(
            titleKey: "lantern",
            displayTitle: "Lantern",
            kind: .series,
            files: [
                TitleDetailFile(id: 11, url: ep1URL, title: "Lantern S01E01", season: 1, episode: 1, watched: true),
                TitleDetailFile(id: 12, url: ep2URL, title: "Lantern S01E02", season: 1, episode: 2),
                TitleDetailFile(id: 13, url: ep3URL, title: "Lantern S01E03", season: 1, episode: 3),
            ]
        )
        let homeTitle = HomeFixtures.title("Lantern S01E02.mkv")
        let model = TitleDetailModel(title: homeTitle, home: session.home, fixture: TitleDetailFixture(local: local))

        session.ui.navigation.openTitle(key: homeTitle.key)
        model.play(local.files[1].continueRequest, session: session, drives: registry)

        #expect(opened.count == 1)
        #expect(controller.playlist.items.map(\.url) == [ep1URL, ep2URL, ep3URL])
        #expect(controller.playlist.items.allSatisfy { $0.driveID == "drive-alpha" }, "every drive item carries its drive id")
        #expect(controller.playlist.currentIndex == 1 && controller.playlist.currentItem?.url == ep2URL)
        #expect(controller.playlist.upcomingItem?.url == ep3URL)
        #expect(drive.resolvedCount == 0 && drive.listCallCount == 0, "no network call per queued drive item")

        // Next preserves return origin for drive titles too.
        let next = controller.playlist.next()
        #expect(next?.url == ep3URL)
        session.ui.navigation.mediaChanged(url: ep2URL, hasMedia: true)
        session.ui.navigation.mediaChanged(url: ep3URL, hasMedia: true)
        #expect(session.ui.navigation.origin?.key == homeTitle.key)
        session.ui.navigation.mediaChanged(url: nil, hasMedia: false)
        #expect(session.ui.navigation.route == .title(key: homeTitle.key, from: .home))
    }

    @Test func tilePlayOpensImmediatelyThenWidensQueueAroundPlayingItemWithoutInterruptingPlayback() async throws {
        let rig = try HomeLibraryRig(label: "queue-tile")
        defer { rig.finish() }
        let base = try #require(URL(string: "http://127.0.0.1:18692/"))
        let ep1URL = try #require(URL(string: "http://127.0.0.1:18692/Show/Compass%20S01E01.mkv"))
        let ep2URL = try #require(URL(string: "http://127.0.0.1:18692/Show/Compass%20S01E02.mkv"))
        let ep3URL = try #require(URL(string: "http://127.0.0.1:18692/Show/Compass%20S01E03.mkv"))

        // Only episode 2 is in the database; episodes 1 and 3 arrive via folder discovery.
        let db = try #require(rig.library.database)
        let playedAt = HomeFixtures.epoch.addingTimeInterval(-3_600).timeIntervalSince1970
        try db.run("""
            INSERT INTO media (path, title, kind, container, file_size, date_added, last_played, play_count, duration, resume_position)
            VALUES (?, 'Compass S01E02', 'url', 'mkv', 1, ?, ?, 1, 1440, 420)
            """, [.text(ep2URL.absoluteString), .real(playedAt), .real(playedAt)])

        let drive = QueueTestDrive(id: "drive-tile", displayName: "云盘", baseURL: base, entriesByPath: [
            "/Show": [
                NetworkShareEntry(url: ep1URL, name: "Compass S01E01.mkv", kind: .media, size: nil, modified: nil),
                NetworkShareEntry(url: ep2URL, name: "Compass S01E02.mkv", kind: .media, size: nil, modified: nil),
                NetworkShareEntry(url: ep3URL, name: "Compass S01E03.mkv", kind: .media, size: nil, modified: nil),
            ]
        ])
        let registry = RemoteDriveRegistry()
        registry.setProviders([drive], for: RemoteDriveGroup("tile-test"))
        let discoverer = TitleDetailFolderDiscoverer(drives: registry, acceptsRemote: { registry.owns($0) }, cacheLifetime: 0)

        let defaults = TemporaryDefaults.make()
        let playlist = PlaylistStore(fileURL: rig.root.appendingPathComponent("playlist.json"), defaults: defaults, persistHistory: false)
        var playCallbacks = 0
        playlist.onRequestPlay = { _ in playCallbacks += 1 }
        let oldLeftover = MediaSource(url: rig.root.appendingPathComponent("Leftover.mkv"), kind: .file)
        playlist.load(sources: [oldLeftover])
        playlist.setCurrent(oldLeftover)

        var opened: [FlayerOpenRequest] = []
        var activePlayingURL: URL?
        var nav = HomeNavigation()

        let prefs = FlayerPreferencesStore(fileURL: rig.root.appendingPathComponent("prefs.json"))
        let home = FlayerHomeService(
            library: rig.library,
            preferences: prefs,
            online: nil,
            builder: HomeModelBuilder(fileExists: { _ in false }, acceptsRemote: { registry.owns($0) }),
            discoverer: discoverer,
            drives: registry,
            isPassive: false,
            opener: { request in
                opened.append(request)
                if case .url(let url) = request.source {
                    // Simulate performOpen appending single URL to the leftover queue.
                    let source = MediaPersistence.source(forURL: url, drives: registry) ?? MediaSource(url: url, kind: .url)
                    playlist.add(contentsOf: [source])
                    playlist.setCurrent(source)
                    activePlayingURL = url
                }
            },
            queueWidener: { title, detail, playingURL, queue in
                if FlayerHomeService.applyWidenedQueue(queue, playingURL: playingURL, to: playlist, activeURL: activePlayingURL) {
                    nav.widenOrigin(key: title.key, urls: TitleDetailQueueBuilder.originURLs(for: detail))
                }
            }
        )
        await home.model.refreshAndWait()
        let title = try #require(home.model.model.allTitles.first)
        nav.openTitle(key: title.key)
        nav.playbackStartedFromDetail(key: title.key, urls: [ep2URL])

        drive.setHoldNext(true)
        home.play(title)

        // Opens immediately before discovery finishes.
        #expect(opened.count == 1)
        #expect(playlist.items.map(\.url) == [oldLeftover.url, ep2URL], "before widening, leftover item is still there")

        await drive.waitForHold()
        drive.releaseHold()
        await home.queueWideningTask?.value

        // Once discovery completes, episodes surround the playing item, leftover is gone, playback uninterrupted.
        #expect(playlist.items.map(\.url) == [ep1URL, ep2URL, ep3URL])
        #expect(playlist.items.allSatisfy { $0.driveID == "drive-tile" })
        #expect(playlist.currentIndex == 1 && playlist.currentItem?.url == ep2URL)
        #expect(playlist.upcomingItem?.url == ep3URL, "Next is now enabled")
        #expect(playCallbacks == 0, "widening the queue must not interrupt or re-trigger playback")
        #expect(nav.origin?.urls == Set([ep1URL, ep2URL, ep3URL]), "return origin is widened with discovered episodes")

        // Guard: if the user switched to an unrelated video before discovery finishes, widening leaves the new queue alone.
        let otherURL = rig.root.appendingPathComponent("OtherFilm.mkv")
        let otherSource = MediaSource(url: otherURL, kind: .file)
        playlist.load(sources: [otherSource])
        playlist.setCurrent(otherSource)
        activePlayingURL = otherURL
        let applied = FlayerHomeService.applyWidenedQueue(
            TitleDetailQueueBuilder.sources(for: await home.titleDetail.localDetailsWithDiscovery(for: title), drives: registry),
            playingURL: ep2URL, to: playlist, activeURL: activePlayingURL
        )
        #expect(!applied)
        #expect(playlist.items.map(\.url) == [otherURL])
    }

    @Test func sessionWidenerHandlesPreOpeningGapOldMediaStillLoadedAndClosedPlayer() async throws {
        let rig = try HomeLibraryRig(label: "session-widener")
        defer { rig.finish() }
        let dir = rig.root.appendingPathComponent("Series", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let ep1URL = dir.appendingPathComponent("Compass S01E01.mkv")
        let ep2URL = dir.appendingPathComponent("Compass S01E02.mkv")
        let ep3URL = dir.appendingPathComponent("Compass S01E03.mkv")
        let oldURL = dir.appendingPathComponent("OldMovie.mkv")
        for url in [ep1URL, ep2URL, ep3URL, oldURL] { try Data([0x00]).write(to: url) }

        let detail = TitleDetailLocal(
            titleKey: "compass",
            displayTitle: "Compass",
            kind: .series,
            files: [
                TitleDetailFile(id: 1, url: ep1URL, title: "Compass S01E01", season: 1, episode: 1),
                TitleDetailFile(id: 2, url: ep2URL, title: "Compass S01E02", season: 1, episode: 2),
                TitleDetailFile(id: 3, url: ep3URL, title: "Compass S01E03", season: 1, episode: 3),
            ],
            fileExists: { _ in true }
        )
        let queue = TitleDetailQueueBuilder.sources(for: detail, targetURL: ep2URL)
        let homeTitle = HomeFixtures.title("Compass S01E02.mkv")

        // 1. Widening finishes while player is still idle (before phase becomes .opening).
        do {
            let (session, controller) = makeSession(rig: rig)
            let leftover = MediaSource(url: oldURL, kind: .file)
            controller.playlist.load(sources: [leftover])
            controller.playlist.setCurrent(leftover)
            session.ui.navigation.openTitle(key: homeTitle.key)
            session.ui.navigation.playbackStartedFromDetail(key: homeTitle.key, urls: [ep2URL])

            let openTask = Task { try? await controller.open(FlayerOpenRequest(source: .url(ep2URL))) }
            await Task.yield()
            // In the gap: lastOpenRequest is set and item is resolving, yet phase has not reached .opening.
            #expect(controller.model.phase == .idle && controller.model.media == nil)
            session.home.queueWidener(homeTitle, detail, ep2URL, queue)

            #expect(controller.playlist.items.map(\.url) == [ep1URL, ep2URL, ep3URL])
            #expect(controller.playlist.currentIndex == 1 && controller.playlist.upcomingItem?.url == ep3URL)
            #expect(session.ui.navigation.origin?.urls == Set([ep1URL, ep2URL, ep3URL]))
            openTask.cancel()
            await controller.shutdown()
        }

        // 2. Widening finishes in the pre-.opening gap while an earlier file is still loaded in model.media.
        do {
            let (session, controller) = makeSession(rig: rig)
            let oldSource = MediaSource(url: oldURL, kind: .file)
            controller.playlist.load(sources: [oldSource])
            controller.playlist.setCurrent(oldSource)
            controller.model.media = FlayerMediaInfo(title: "OldMovie", sourceURL: oldURL, engine: .avfoundation, renderer: "CALayer")
            controller.model.phase = .playing

            let openTask = Task { try? await controller.open(FlayerOpenRequest(source: .url(ep2URL))) }
            await Task.yield()
            // Still before performOpen clears model.media = nil and sets .opening.
            #expect(controller.model.media?.sourceURL == oldURL)
            session.home.queueWidener(homeTitle, detail, ep2URL, queue)

            #expect(controller.playlist.items.map(\.url) == [ep1URL, ep2URL, ep3URL])
            #expect(controller.playlist.currentIndex == 1 && controller.playlist.upcomingItem?.url == ep3URL)
            openTask.cancel()
            await controller.shutdown()
        }

        // 3. Player was closed before widening: nothing is replaced.
        do {
            let (session, controller) = makeSession(rig: rig)
            let oldSource = MediaSource(url: oldURL, kind: .file)
            controller.playlist.load(sources: [oldSource])
            controller.playlist.setCurrent(oldSource)

            let openTask = Task { try? await controller.open(FlayerOpenRequest(source: .url(ep2URL))) }
            await Task.yield()
            controller.close()
            openTask.cancel()

            session.home.queueWidener(homeTitle, detail, ep2URL, queue)
            #expect(controller.playlist.items.map(\.url) == [oldURL], "closed player must not have its playlist replaced")
            await controller.shutdown()
        }

        // 4. Another file became the active open request before widening: nothing is replaced.
        do {
            let (session, controller) = makeSession(rig: rig)
            let otherSource = MediaSource(url: oldURL, kind: .file)
            controller.playlist.load(sources: [otherSource])
            controller.playlist.setCurrent(otherSource)

            let openTask = Task { try? await controller.open(FlayerOpenRequest(source: .url(oldURL))) }
            await Task.yield()
            session.home.queueWidener(homeTitle, detail, ep2URL, queue)
            #expect(controller.playlist.items.map(\.url) == [oldURL], "superseded request must not be replaced")
            openTask.cancel()
            await controller.shutdown()
        }
    }

    @Test func filmWithLocalAndDriveCopyQueuesOnlyThePlayedEntry() async throws {
        let rig = try HomeLibraryRig(label: "queue-film")
        defer { rig.finish() }
        let localURL = rig.root.appendingPathComponent("Silent Harbor (2019).mkv")
        try Data([0x00]).write(to: localURL)
        let base = try #require(URL(string: "http://127.0.0.1:18693/"))
        let driveURL = try #require(URL(string: "http://127.0.0.1:18693/Films/Silent%20Harbor%20(2019).mkv"))

        let drive = QueueTestDrive(id: "film-drive", displayName: "云盘", baseURL: base)
        let registry = RemoteDriveRegistry()
        registry.setProviders([drive], for: RemoteDriveGroup("film-test"))

        let filmLocal = TitleDetailLocal(
            titleKey: "silentharbor|2019",
            displayTitle: "Silent Harbor",
            year: 2019,
            kind: .film,
            files: [
                TitleDetailFile(id: 1, url: localURL, title: "Silent Harbor (2019)", duration: 5_400),
                TitleDetailFile(id: 2, url: driveURL, title: "Silent Harbor (2019)", duration: 5_400),
            ],
            preferredFileID: 1
        )
        #expect(filmLocal.files.count == 2, "film copies are never merged")

        let localQueue = TitleDetailQueueBuilder.sources(for: filmLocal, targetURL: localURL, drives: registry)
        #expect(localQueue.map(\.url) == [localURL], "playing local film queues only that one item")
        #expect(localQueue[0].kind == .file)

        let driveQueue = TitleDetailQueueBuilder.sources(for: filmLocal, targetURL: driveURL, drives: registry)
        #expect(driveQueue.map(\.url) == [driveURL], "playing drive film queues only that one item")
        #expect(driveQueue[0].driveID == "film-drive")

        let defaultQueue = TitleDetailQueueBuilder.sources(for: filmLocal, targetURL: nil, drives: registry)
        #expect(defaultQueue.map(\.url) == [localURL], "without targetURL, queues only the primary copy")

        let (session, controller) = makeSession(rig: rig)
        defer { Task { @MainActor in await controller.shutdown() } }
        var opened: [FlayerOpenRequest] = []
        session.home.opener = { opened.append($0) }
        let title = HomeFixtures.title("Silent Harbor (2019).mkv")
        let model = TitleDetailModel(title: title, home: session.home, fixture: TitleDetailFixture(local: filmLocal))
        model.play(filmLocal.files[0].continueRequest, session: session, drives: registry)
        #expect(opened.count == 1)
        #expect(controller.playlist.items.map(\.url) == [localURL])
        #expect(controller.playlist.upcomingItem == nil, "Next is disabled so a film never replays its other copy")
    }
}
