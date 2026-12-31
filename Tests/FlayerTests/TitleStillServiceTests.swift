import AppKit
import Testing
import Observation
import os
@testable import Flayer

/// A barrier in the existing fake image transport. Cancellation opens the barrier and is counted
/// independently of the view task, so cancelling the view alone cannot make the assertion pass.
actor StillWireHold {
    private var pending: [UUID: CheckedContinuation<Void, Never>] = [:]
    private var released = false
    private(set) var cancelled = 0
    private(set) var peak = 0
    func hold() async throws {
        let id = UUID()
        await withTaskCancellationHandler {
            await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in
                if released || Task.isCancelled { c.resume() }
                else { pending[id] = c; peak = max(peak, pending.count) }
            }
        } onCancel: { Task { await self.cancel(id) } }
        try Task.checkCancellation()
    }
    private func cancel(_ id: UUID) { cancelled += 1; pending.removeValue(forKey: id)?.resume() }
    func open() { released = true; let saved = pending; pending.removeAll(); for c in saved.values { c.resume() } }
}

/// The asynchronous form of `wait(_:until:)`, for conditions that have to ask an actor. The wall clock is the failure boundary.
@MainActor
func waitForStillCondition(_ condition: @MainActor () async -> Bool) async -> Bool {
    let clock = ContinuousClock()
    let deadline = clock.now.advanced(by: .seconds(30))
    while !Task.isCancelled && clock.now < deadline {
        if await condition() { return true }
        await Task.yield()
    }
    return await condition()
}

@MainActor @Suite("Title still service")
struct TitleStillServiceTests {
    @MainActor @Observable fileprivate final class Rig {
        let library: HomeLibraryRig, store: ArtworkStore, title: HomeTitle, video: URL
        let ownsStore: Bool
        let wire = FakeArtworkTransport(), clock = FakeArtworkClock()
        let picture = ArtworkTestSupport.flatJPEG(width: 1280, height: 720)
        let drivePolicy = OSAllocatedUnfairLock(initialState: DrivePicturePolicy())
        var matching = true
        var history = true
        var cinemaOn = true
        var chartOn = true
        var provideFrame = false
        var driveAllowed = true
        var server: MediaServerClient?
        var locationCalls = 0
        var localCalls = 0
        var driveCalls = 0
        var candidateCalls = 0
        var candidates: [TitleStillService.Candidate] = []
        var frameIdentity: DriveFileIdentity?
        var drivePicture: (DrivePicture, URL)?
        var frameHold: StillWireHold?
        var sidecarHold: StillWireHold?
        var sidecarOverride: CatalogArtwork.BackdropResult?
        var frameUnavailable = false
        var frameFile: URL?
        var storedMatch: (@MainActor (TitleStillSubject) async -> TitleStillService.SourceLocation<TitleStillService.Match>)?
        @ObservationIgnored lazy var online = OnlineArtworkService.fake(transport: wire, clock: clock, keys: .fake(saved: OnlineFixtures.key), isolated: false)
        @ObservationIgnored lazy var posters = FlayerPosterStore(artworkStore: store, resolver: nil, isPassive: false)
        @ObservationIgnored lazy var detail = FlayerTitleDetailService(reader: .init(databaseURL: library.library.databaseURL, fileExists: { _ in true }),
            store: store, posters: posters, online: online, allowsMatching: { [unowned self] in matching },
            recordsHistory: { [unowned self] in history }, isPassive: false)
        @ObservationIgnored lazy var cinema = CinemaArtworkService(posters: posters, allowsOnlineEnrichment: { [unowned self] in cinemaOn },
                                                isPassive: false, artworkDirectories: library.library.artworkDirectories)
        @ObservationIgnored lazy var drive = LiveDriveOnlineLookup(online: online, artworkStore: store, policyProvider: { [drivePolicy] in drivePolicy.withLock { $0 } })
        let cinemaTitle = CinemaTitle(id: "film", title: "时轨之门", category: .movie, entries: [])
        init(detailFiles: TitleDetailCacheFiles? = nil) throws {
            let l = try HomeLibraryRig(label: "title-still-service")
            library = l; ownsStore = detailFiles != nil
            if let detailFiles {
                store = try ArtworkStore(databaseURL: l.library.databaseURL, directories: l.library.artworkDirectories,
                                         detailPolicy: .standard, detailFiles: detailFiles)
            } else { store = try #require(l.library.artworkStore) }
            let row = HomeFixtures.row(1, "时轨之门.mkv", daysAgo: 1, folder: l.root.path)
            title = HomeFixtures.model([row]).allTitles[0]
            video = title.resumeItem.url
            wire.update { $0.imageData = picture }
        }
        var query: DriveLookupQuery { DriveLookupQuery(parsed: MediaTitleParser.parse(url: video), kind: .film)! }
        func saveMatch(_ path: String = "/still1.jpg", id: String = "71") throws {
            try store.saveOnlineMatch(.init(titleKey: title.key, kind: "film", provider: "tmdb", providerID: id,
                                            matchedTitle: "时轨之门", backdropPath: path, expiresAt: Date().addingTimeInterval(86_400)))
        }
        func service() -> TitleStillService {
            let s = TitleStillService(.init(store: store, client: { [unowned self] in online.tmdbClient() },
                history: { [unowned self] in history }, allows: { [unowned self] subject in
                    switch subject {
                    case .home: return detail.allowsStillLookup
                    case .cinema(let t): return cinema.allowsLookup(for: t, startingRequest: true)
                    case .drive: return driveAllowed && drive.allowsStillLookup(.init())
                    case .chart: return chartOn
                    case .server(let id, _): return server?.account.id == id
                    }
                }, server: { [unowned self] id in server?.account.id == id ? server : nil },
                locate: { [unowned self] subject, onlineAllowed in
                    locationCalls += 1
                    switch subject {
                    case .home, .cinema:
                        let part = await detail.stillPart(for: title)!
                        let match: TitleStillService.SourceLocation<TitleStillService.Match>
                        if !onlineAllowed {
                            match = .unknown
                        } else if let m = detail.storedStillMatch(key: part.key, members: part.members, media: part.media, partID: part.id) {
                            match = .known(m)
                        } else {
                            match = .absent
                        }
                        return .init(sidecar: .known(video), match: match, localFrame: .known(video), driveFrame: .absent)
                    case .drive(let q):
                        let match: TitleStillService.SourceLocation<TitleStillService.Match>
                        if !onlineAllowed {
                            match = .unknown
                        } else if let m = await drive.storedStillMatch(for: q, policy: .init()) {
                            match = .known(m)
                        } else {
                            match = .absent
                        }
                        let frame: TitleStillService.SourceLocation<DriveFileIdentity> = frameIdentity.map { .known($0) } ?? .absent
                        return .init(sidecar: .absent, match: match, localFrame: .absent, driveFrame: frame)
                    case .chart(let entry):
                        guard let path = entry.backdropPath, let image = TMDBDetailImage(kind: .backdrop, path: path) else {
                            return .init(sidecar: .absent, match: .absent, localFrame: .absent, driveFrame: .absent)
                        }
                        return .init(sidecar: .absent, match: onlineAllowed ? .known((.movie, String(entry.id), image)) : .unknown,
                                     localFrame: .absent, driveFrame: .absent)
                    case .server: return .init(sidecar: .absent, match: .absent, localFrame: .absent, driveFrame: .absent)
                    }
                }, localFrame: { [unowned self] _ in
                    localCalls += 1
                    if let frameHold {
                        do { try await frameHold.hold() } catch { return .unavailable }
                    }
                    if frameUnavailable { return .unavailable }
                    guard provideFrame, let image = NSImage(data: picture) else { return .absent }
                    return .found(image: image, file: frameFile)
                }, driveFrame: { [unowned self] _ in
                    driveCalls += 1
                    if let (p, u) = drivePicture { return .found(picture: p, file: u) }
                    return .absent
                },
                candidates: { [unowned self] _ in candidateCalls += 1; return candidates },
                variant: { [unowned self] subject in
                    if case .server = subject, let server { return AnyHashable(ObjectIdentifier(server)) }
                    switch subject {
                    case .home, .cinema, .drive: return AnyHashable(posters.lookupRevision(forKeys: [title.key]))
                    default: return nil
                    }
                }, storedMatch: storedMatch, sidecar: { [unowned self] url in
                    if let sidecarHold {
                        do { try await sidecarHold.hold() } catch { return .unavailable }
                    }
                    if let sidecarOverride { return sidecarOverride }
                    return await CatalogArtwork.backdropResult(for: url, parsed: MediaTitleParser.parse(url: url))
                }, details: { [unowned self] media, id, language, gen, client, gate, collectionGate in
                    try await detail.fetchDetailsByID(media: media, providerID: id, language: language, generation: gen,
                        client: client, isAllowed: gate, collectionAllowed: collectionGate)
                }, now: { [clock] in clock.now() }))
            s.chartAllowsTMDBPicture = { true }
            return s
        }
        func finish() { if ownsStore { store.close() }; library.finish() }
    }

    private func chart(_ id: Int, path: String? = nil) -> TitleStillSubject {
        var e = VodChartEntry(id: id, title: "晴空物语", originalTitle: "", year: nil, weekday: nil)
        e.backdropPath = path; return .chart(e)
    }
    private func read(_ service: TitleStillService, _ subject: TitleStillSubject) async -> [TitleStill?] {
        var results: [TitleStill?] = []
        for await value in service.updates(for: subject) { results.append(value) }
        return results
    }
    /// Waits on the shared wall-clock bounded helper; the work under test runs on other queues.
    private func until(_ yes: () -> Bool) async -> Bool { await wait(until: yes) }

    @Test func localStillWinsThenKnownTMDBThenFrameThenCertainAbsence() async throws {
        let r = try Rig(); defer { r.finish() }
        let u = r.library.root.appendingPathComponent("时轨之门-fanart.jpg")
        try Data([0]).write(to: r.video); try r.picture.write(to: u)
        try r.saveMatch(); r.provideFrame = true
        r.history = false
        let local = await read(r.service(), .home(r.title))
        #expect(local.compactMap { $0 }.map(\.source) == [.sidecar])
        #expect(local.compactMap { $0 }.allSatisfy { $0.file == nil })
        #expect(r.wire.count == 0 && r.localCalls == 0)
        try FileManager.default.removeItem(at: u); r.history = true
        let svc = r.service(), remote = await read(svc, .home(r.title)).compactMap { $0 }
        #expect(remote.map(\.source) == [.tmdb] && remote.first?.pixelWidth == 1280 && remote.first?.file != nil)
        #expect(r.wire.count == 1 && r.wire.requests.first?.url.path.hasSuffix("/original/still1.jpg") == true)
        r.matching = false
        #expect(svc.cached(.home(r.title)) == nil)
        let f = await read(svc, .home(r.title)).compactMap { $0 }
        #expect(f.map(\.source) == [.frame] && r.wire.count == 1 && r.localCalls == 1)
        let other = try Rig(); defer { other.finish() }
        // C5: prove the fixture's folder and media file are reachable before asserting absence.
        try Data([0]).write(to: other.video)
        let none = await read(other.service(), .home(other.title))
        #expect(none.count == 1 && none[0] == nil && other.wire.count == 0)
    }

    @Test func storedImageObeysHomeCinemaDriveAndChartGatesAndNoLookupByName() async throws {
        let r = try Rig(); defer { r.finish() }
        try r.saveMatch()
        let svc = r.service(), c = chart(71, path: "/still1.jpg")
        let open = await read(svc, .home(r.title)).compactMap { $0 }
        #expect(open.first?.source == .tmdb)
        let drive = await read(svc, .drive(r.query)).compactMap { $0 }
        #expect(drive.first?.source == .tmdb && r.wire.count == 1)
        r.matching = false; r.cinemaOn = false; r.chartOn = false
        r.drivePolicy.withLock { $0.onlineNoticeAcknowledged = false }
        for s in [TitleStillSubject.home(r.title), .cinema(r.cinemaTitle), .drive(r.query), c] {
            #expect(svc.cached(s) == nil)
            #expect(await read(svc, s).isEmpty)
        }
        #expect(r.wire.count == 1)
        r.chartOn = true; svc.chartAllowsTMDBPicture = { false }
        #expect(await read(svc, c).isEmpty)
        let noBackdrop = await read(svc, chart(7))
        #expect(noBackdrop.count == 1 && noBackdrop[0] == nil && r.wire.count == 1)
    }

    @Test func revokedOwnerAndClearedGenerationCannotWriteOrYield() async throws {
        for clear in [false, true] {
            let r = try Rig(); defer { r.finish() }
            try r.saveMatch()
            let s = r.service(), gate = StillWireHold()
            r.wire.onSend = { _ in try await gate.hold() }
            let t = Task { await read(s, .home(r.title)) }
            let began = await until { r.wire.count == 1 }; #expect(began)
            if clear { try r.store.clearCacheChecked() } else { r.matching = false }
            await gate.open()
            let result = await t.value
            #expect(result.isEmpty && s.cached(.home(r.title)) == nil)
            // A cleared generation must not start another pass.
            if clear { #expect(r.localCalls == 0) }
            let contents = (try? FileManager.default.contentsOfDirectory(atPath: r.store.stillCache.directory.path)) ?? []
            #expect(contents.isEmpty)
        }
    }

    @Test func revocationBeforeFirstPictureRetriesLocalFrameExactlyOnce() async throws {
        for provides in [true, false] {
            let r = try Rig(); defer { r.finish() }
            try r.saveMatch()
            r.sidecarOverride = .absent; r.provideFrame = provides
            let s = r.service(), gate = StillWireHold()
            r.wire.onSend = { _ in try await gate.hold() }
            let t = Task { await read(s, .home(r.title)) }
            let began = await until { r.wire.count == 1 && s.pendingReaders == 1 }; #expect(began)
            let held = await waitForStillCondition { await gate.peak == 1 }; #expect(held)
            guard began, held else { await gate.open(); t.cancel(); _ = await t.value; return }
            r.matching = false
            await gate.open()
            let result = await t.value
            #expect(r.locationCalls == 2 && r.localCalls == 1 && r.wire.count == 1,
                    "one pass without permission: locate \(r.locationCalls), frame \(r.localCalls), requests \(r.wire.count)")
            if provides { #expect(result.count == 1 && result.first??.source == .frame) }
            else { #expect(result.isEmpty) }
        }
    }

    @Test func oneFlightSurvivesOneCancellationButNotTheLast() async throws {
        for both in [false, true] {
            let r = try Rig(); defer { r.finish() }
            let s = r.service(), subj = chart(71, path: "/joined.jpg"), gate = StillWireHold()
            r.wire.onSend = { _ in try await gate.hold() }
            let a = Task { await read(s, subj) }, b = Task { await read(s, subj) }
            let joined = await until { s.pendingReaders == 2 && r.wire.count == 1 }; #expect(joined)
            let held = await waitForStillCondition { await gate.peak == 1 }; #expect(held)
            guard joined, held else { await gate.open(); a.cancel(); b.cancel(); _ = await a.value; _ = await b.value; return }
            a.cancel(); _ = await a.value
            let left = await until { s.pendingReaders == 1 }; #expect(left)
            #expect(await gate.cancelled == 0)
            if both {
                b.cancel(); _ = await b.value
                let gone = await until { s.pendingReaders == 0 }; #expect(gone)
                // Wait for transport-level cancellation, not just for the views to be gone.
                let cancelled = await waitForStillCondition { await gate.cancelled > 0 }; #expect(cancelled)
                #expect(await gate.cancelled == 1)
                await gate.open()
                let again = await read(s, subj).compactMap { $0 }
                #expect(again.map(\.source) == [.tmdb] && r.wire.count == 2)
            } else {
                await gate.open()
                let result = await b.value.compactMap { $0 }
                #expect(result.map(\.source) == [.tmdb] && r.wire.count == 1)
            }
        }
    }

    @Test func threeDifferentPicturesNeverRunThreeLargeDownloadsTogether() async throws {
        let r = try Rig(); defer { r.finish() }
        let s = r.service(), gate = StillWireHold()
        r.wire.onSend = { _ in try await gate.hold() }
        let a = Task { await read(s, chart(1, path: "/a.jpg")) }
        let b = Task { await read(s, chart(2, path: "/b.jpg")) }
        let c = Task { await read(s, chart(3, path: "/c.jpg")) }
        let busy = await until { s.pendingReaders == 3 && r.wire.count == 2 }; #expect(busy)
        let held = await waitForStillCondition { await gate.peak == 2 }; #expect(held)
        guard busy, held else {
            await gate.open(); a.cancel(); b.cancel(); c.cancel()
            _ = await a.value; _ = await b.value; _ = await c.value; return
        }
        #expect(r.wire.count == 2 && s.pendingReaders == 3) // third is unsent while both wires are held
        await gate.open()
        let ra = await a.value, rb = await b.value, rc = await c.value
        #expect(ra.compactMap { $0 }.count == 1 && rb.compactMap { $0 }.count == 1 && rc.compactMap { $0 }.count == 1)
        let peak = await gate.peak
        #expect(r.wire.count == 3 && peak == 2)
    }

    @Test func errorIsNotAbsenceAndFailureMemoryExpires() async throws {
        let r = try Rig(); defer { r.finish() }
        let s = r.service(), subj = chart(17, path: "/retry.jpg")
        // A real non-image response is rejected by ImageIO. Other tests measure the normalizer's named error.
        r.wire.update { $0.imageData = Data("not-an-image".utf8) }
        #expect(await read(s, subj).isEmpty)
        #expect(await read(s, subj).isEmpty)
        #expect(r.wire.count == 1)
        r.clock.advance(seconds: LiveDriveOnlineLookup.failureCacheLifetime + 1)
        r.wire.update { $0.imageData = r.picture }
        let again = await read(s, subj).compactMap { $0 }
        #expect(again.map(\.source) == [.tmdb] && r.wire.count == 2)
    }

    @Test func currentSignedInServerOnlyReadsItsTaggedBackdropAndNeverWrites() async throws {
        let r = try Rig(); defer { r.finish() }
        let mock = try MockMediaServer(kind: .jellyfin), base = try await mock.start()
        defer { mock.server.stop() }
        let (client, _) = mock.client(base: base); r.server = client; r.history = false
        let path = "/Items/item01/Images/Backdrop/0"
        mock.configure { $0.files[path] = r.picture }
        let item = try JSONDecoder().decode(MediaServerItem.self, from: Data(#"{"Id":"item01","Name":"时轨之门","Type":"Movie","BackdropImageTags":["tag01"]}"#.utf8))
        let subject = TitleStillSubject.server(client.account.id, item), s = r.service()
        let result = await read(s, subject).compactMap { $0 }
        #expect(result.map(\.source) == [.mediaServer] && result.first?.file == nil && r.wire.count == 0)
        #expect(mock.requests.filter { $0.path == path }.count == 1)
        #expect(s.cached(subject)?.source == .mediaServer)
        r.server = nil
        #expect(s.cached(subject) == nil)
        #expect(await read(s, subject).isEmpty)
        let contents = (try? FileManager.default.contentsOfDirectory(atPath: r.store.stillCache.directory.path)) ?? []
        #expect(contents.isEmpty)
    }

    @Test func newestUsesStoredDatesAndExactlySixtyDistinctFilesAndNeverFrames() async throws {
        let r = try Rig(); defer { r.finish() }
        let s = r.service(), base = r.library.root, folder = DriveFolderRef(source: .volume(base), url: base)
        r.matching = false; r.provideFrame = true
        for i in 0...60 {
            let dir = base.appendingPathComponent(String(i), isDirectory: true)
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            let u = dir.appendingPathComponent("晴空物语.mkv")
            try Data([0]).write(to: u)
            if i == 0 { try r.picture.write(to: dir.appendingPathComponent("晴空物语-fanart.jpg")) }
            r.candidates.append(.init(subject: .home(r.title), url: u, date: Date(timeIntervalSince1970: Double(i))))
        }
        #expect(await s.newest(in: folder) == nil)
        for i in [1, 50] { try r.picture.write(to: base.appendingPathComponent("\(i)/晴空物语-fanart.jpg")) }
        let hit = try #require(await s.newest(in: folder))
        #expect(hit.still.source == .sidecar)
        #expect(hit.still.file?.deletingLastPathComponent().lastPathComponent == "50")
        #expect(r.locationCalls == 0 && r.localCalls == 0 && r.driveCalls == 0 && r.wire.count == 0 && r.candidateCalls == 2)
    }

    @Test func knownIDUsesDetailsNotSearchAndStaleBitmapPrecedesLargerFreshOne() async throws {
        let r = try Rig(); defer { r.finish() }
        let details = DetailWire(images: r.wire)
        r.online = OnlineArtworkService.fake(transport: details, clock: r.clock, keys: .fake(saved: OnlineFixtures.key))
        try r.saveMatch("/wrong.jpg")
        // The earlier shared match still exists. The user's subsequent lock wins.
        try r.store.lockMatch(key: r.title.key, provider: "tmdb", providerID: "72")
        let service = r.service()
        let first = await read(service, .home(r.title)).compactMap { $0 }
        #expect(first.map(\.pixelWidth) == [1280])
        #expect(await details.paths.allSatisfy { $0 == "/3/movie/72" || $0 == "/3/movie/72/credits" })
        #expect(r.wire.requests.map(\.url.lastPathComponent) == ["version1.jpg"])
        let key = "movie/72/" + TMDBDetailLanguage.interfaceCode(FlayerL10n.current.rawValue), g = r.store.currentGeneration
        let cache = r.store.detailCache
        let stored = try #require(cache.read(TMDBTitleDetails.self, key: key, generation: g))
        let stale = TitleDetailCache.Entry(value: stored.value, expiresAt: Date.distantPast)
        _ = cache.write(try JSONEncoder().encode(stale), key: key, extension: "json", generation: g)
        await details.setPath("/version2.jpg")
        r.wire.update { $0.imageData = ArtworkTestSupport.flatJPEG(width: 1600, height: 900) }
        let next = await read(service, .home(r.title)).compactMap { $0 }
        #expect(next.map(\.source) == [.tmdb, .tmdb])
        #expect(next.map(\.pixelWidth) == [1280, 1600])
        #expect(r.wire.requests.map(\.url.lastPathComponent) == ["version1.jpg", "version2.jpg"])
        let before = await details.paths.count
        let hit = await read(service, .home(r.title)).compactMap { $0 }
        #expect(hit.map(\.pixelWidth) == [1600])
        #expect(await details.paths.count == before)
    }

    @Test func previouslyStoredDriveFrameIsShownBeforeItsTMDBUpgradeAndIsNeverRedownloaded() async throws {
        let r = try Rig(); defer { r.finish() }
        try r.saveMatch()
        let u = r.library.root.appendingPathComponent("saved.jpg")
        let pic = ArtworkTestSupport.flatJPEG(width: 480, height: 270)
        try pic.write(to: u)
        r.drivePicture = (.init(kind: .driveFrame, imageData: pic, pixelWidth: 480, pixelHeight: 270, cacheKey: "fixture"), u)
        r.frameIdentity = .init(source: .remote(driveID: "own"), libraryPath: "file1", size: 7, modified: Date())
        let got = await read(r.service(), .drive(r.query)).compactMap { $0 }
        #expect(got.map(\.source) == [.frame, .tmdb])
        #expect(got.map(\.pixelWidth) == [480, 1280])
        #expect(r.driveCalls == 1 && r.localCalls == 0 && r.wire.count == 1)
    }

    @Test func consentIsPerWaiterEvenWhenAnotherSurfaceKeepsTheSharedRequestAllowed() async throws {
        let r = try Rig(); defer { r.finish() }
        try r.saveMatch()
        let s = r.service(), gate = StillWireHold()
        r.wire.onSend = { _ in try await gate.hold() }
        let home = Task { await read(s, .home(r.title)) }
        let cinema = Task { await read(s, .cinema(r.cinemaTitle)) }
        let joined = await until { s.pendingReaders == 2 && r.wire.count == 1 }; #expect(joined)
        r.cinemaOn = false
        await gate.open()
        let ok = await home.value.compactMap { $0 }, denied = await cinema.value
        #expect(ok.map(\.source) == [.tmdb] && denied.isEmpty)
        #expect(s.cached(.cinema(r.cinemaTitle)) == nil && r.wire.count == 1)
    }

    @Test func shippedSessionProvidesLazyServiceAndFindsStoredFileWithoutLoadingBrowsers() async throws {
        let r = try Rig(); defer { r.finish() }
        let prefs = FlayerPreferencesStore(fileURL: r.library.root.appendingPathComponent("prefs.json"),
                                            mediaServerTokens: MemoryMediaServerTokenStore())
        prefs.value.persistHistory = true; prefs.keepOnlinePosterMatching()
        let controller = PlaybackCoordinator(configuration: .init(softwareRendering: true, audioEnabled: false, persistHistory: false),
            playlist: PlaylistStore(fileURL: r.library.root.appendingPathComponent("queue.json")), library: r.library.library)
        defer { controller.close() }
        let session = FlayerSession(controller: controller)
        session.attachedPreferences = prefs
        session.home = FlayerHomeService(library: r.library.library, preferences: prefs, online: r.online, builder: HomeFixtures.builder,
                                         drives: RemoteDriveRegistry(), isPassive: false)
        await session.home.settled()
        defer { session.home.model.reader.close() }
        _ = try r.library.insert("时轨之门.mkv", daysAgo: 1, folder: r.library.root.path)
        try r.saveMatch()
        let service = session.stills
        #expect(service === session.stills && !session.hasDriveBrowserLoaded && !session.hasCinemaLoaded)
        let online = await read(service, .home(r.title)).compactMap { $0 }
        #expect(online.map(\.source) == [.tmdb] && r.wire.count == 1)
        let folder = DriveFolderRef(source: .volume(r.library.root), url: r.library.root)
        let stored = try #require(await service.newest(in: folder))
        #expect(stored.still.source == .tmdb && stored.still.file == online.first?.file)
        #expect(!session.hasDriveBrowserLoaded && !session.hasCinemaLoaded && r.wire.count == 1)
        // Cinema-only folder, not present in the Home database or the current browser listing.
        let cinemaOnly = r.library.root.appendingPathComponent("cinema", isDirectory: true)
        try FileManager.default.createDirectory(at: cinemaOnly, withIntermediateDirectories: true)
        let db = try #require(r.library.library.database)
        let store = try CinemaStore(database: db)
        let source = try store.upsertSource(.init(id: "cinema-only", kind: .localFolder, name: "时轨之门", path: cinemaOnly.path))
        try store.commit(CinemaScanResult(entries: [.init(id: "owned-file", sourceID: source.id, relativePath: "时轨之门.mkv", title: "时轨之门", identityKey: r.title.key)], missedPaths: []), for: source)
        let cinemaFolder = DriveFolderRef(source: .volume(cinemaOnly), url: cinemaOnly)
        prefs.value.vodEnabled = true; prefs.value.cinemaEnabled = true; prefs.value.cinema.onlineEnrichment = true
        #expect(prefs.value.allowsLocal(.cinema) && prefs.value.cinema.onlineEnrichment && prefs.value.allowsOnlinePosterMatching)
        #expect(session.home.posters.observedRecordsHistory && !FlayerSnapshotMode.isActive)
        #expect(online.first?.file.map { FileManager.default.fileExists(atPath: $0.path) } == true)
        // Independent witness from the same read-only mode the rest of the title reader
        // uses: the configured path really has a committed, eligible row.
        let readDB = try SQLiteDatabase(path: r.library.library.databaseURL.path, readOnly: true)
        let readStore = try CinemaStore(database: readDB, artworkDirectories: r.library.library.artworkDirectories)
        let verifiedPath = try OrganizerFS.systemSpelling(r.library.library.databaseURL.path)
        let noFollow = try SQLiteDatabase(path: verifiedPath, readOnly: true, createIfMissing: false)
        #expect(noFollow.openedForReading)
        let readRows = try readStore.newestStillEntries(in: cinemaFolder.url, limit: 60, sourceID: cinemaFolder.source.driveID)
        #expect(readRows.map(\.id) == ["owned-file"])
        #expect(readRows.first?.isAvailable == true && readRows.first?.identityKey == r.title.key)
        let fromCinema = try #require(await service.newest(in: cinemaFolder))
        if case .cinema = fromCinema.subject {} else { Issue.record("Expected the cinema row") }
        #expect(fromCinema.still.file == online.first?.file && !session.hasCinemaLoaded && r.wire.count == 1)
        prefs.value.cinema.onlineEnrichment = false
        #expect(await service.newest(in: cinemaFolder) == nil)
        #expect(!session.hasCinemaLoaded && !session.hasDriveBrowserLoaded && r.wire.count == 1)
        let different = r.library.root.appendingPathComponent("other")
        #expect(await service.newest(in: .init(source: .volume(different), url: different)) == nil)
        prefs.value.onlinePosterMatching = false
        #expect(service.cached(.home(r.title)) == nil)
    }

    @Test func highResolutionDecodedImagesHaveTheirOwnBoundedLRU() async throws {
        let r = try Rig(); defer { r.finish() }
        let s = r.service(), subjects = (1...7).map { chart($0, path: "/frame\($0).jpg") }
        r.wire.update { $0.imageData = ArtworkTestSupport.flatJPEG(width: 2400, height: 1350) }
        for subject in subjects {
            let result = await read(s, subject).compactMap { $0 }
            #expect(result.first?.pixelWidth == 2400)
        }
        // 7 fully decoded bitmaps total over 86 MiB. A poster-sized LRU or an entry count
        // alone would keep the oldest; this service's 64 MiB budget cannot.
        #expect(s.cached(subjects.first!) == nil)
        #expect(s.cached(subjects.last!)?.pixelHeight == 1350)
        #expect(r.wire.count == 7)
    }
    @Test func shippedChartDriveAndLoadedCinemaConsentAndHistoryAreEnforced() async throws {
        let r = try Rig(); defer { r.finish() }
        let prefs = FlayerPreferencesStore(fileURL: r.library.root.appendingPathComponent("prefs-gates.json"),
                                            mediaServerTokens: MemoryMediaServerTokenStore())
        prefs.value.persistHistory = true; prefs.keepOnlinePosterMatching()
        prefs.value.vodEnabled = true; prefs.value.cinemaEnabled = true; prefs.value.cinema.onlineEnrichment = true
        let controller = PlaybackCoordinator(configuration: .init(softwareRendering: true, audioEnabled: false, persistHistory: false),
            playlist: PlaylistStore(fileURL: r.library.root.appendingPathComponent("queue-gates.json")), library: r.library.library,
            installsCommandRuntime: false)
        defer { controller.close() }
        let session = FlayerSession(controller: controller); session.attachedPreferences = prefs
        session.home = FlayerHomeService(library: r.library.library, preferences: prefs, online: r.online, builder: HomeFixtures.builder,
                                         drives: RemoteDriveRegistry(), isPassive: false)
        await session.home.settled()
        defer { session.home.model.reader.close() }
        let stills = session.stills
        stills.chartAllowsTMDBPicture = { true }
        let subject = chart(71, path: "/shipped-gate.jpg")
        let open = await read(stills, subject).compactMap { $0 }
        #expect(open.count == 1 && open.first?.file != nil && r.wire.count == 1)
        prefs.value.vodEnabled = false
        #expect(stills.cached(subject) == nil)
        #expect((await read(stills, subject)).isEmpty)
        prefs.value.vodEnabled = true; prefs.value.onlinePosterMatching = false
        #expect(stills.cached(subject) == nil)
        #expect((await read(stills, subject)).isEmpty)
        prefs.keepOnlinePosterMatching(); stills.chartAllowsTMDBPicture = { false }
        #expect(stills.cached(subject) == nil)
        #expect((await read(stills, subject)).isEmpty)
        stills.chartAllowsTMDBPicture = { true }
        #expect(r.wire.count == 1)

        let listing = FakeDriveListing(), actualLookup = r.drive
        let env = NASBrowserEnvironment(mounter: NetFSShareMounter(), playlist: controller.playlist, open: { _ in },
            openItem: { _, _ in }, loadSubtitle: { _ in },
            makeClient: { MediaServerClient(account: $0, tokens: MemoryMediaServerTokenStore(), deviceID: "test") },
            probe: { _ in throw CancellationError() }, dismiss: {}, mountedVolumes: { [] }, drives: { [] })
        let browser = NASBrowserState(environment: env, services: .init(listing: listing, watch: FakeDriveWatchStore(),
            pictures: GeneratedOnlyDrivePictureService(), lookup: actualLookup))
        session.driveBrowser = browser
        try r.saveMatch("/shipped-gate.jpg")
        let driveSubject = TitleStillSubject.drive(r.query)
        #expect((await read(stills, driveSubject)).compactMap { $0 }.count == 1 && r.wire.count == 1)
        prefs.value.onlinePosterMatching = false
        #expect(stills.cached(driveSubject) == nil)
        #expect((await read(stills, driveSubject)).isEmpty)
        prefs.keepOnlinePosterMatching()

        // Register a real file-shaped cinema entry with the same stored match.
        let db = try #require(r.library.library.database), store = try CinemaStore(database: db)
        let source = try store.upsertSource(.init(id: "cinema-gates", kind: .localFolder, name: "时轨之门", path: r.library.root.path))
        try store.commit(CinemaScanResult(entries: [.init(id: "owned-file", sourceID: source.id, relativePath: r.video.lastPathComponent,
                               title: "时轨之门", identityKey: r.title.key)], missedPaths: []), for: source)
        let entry = try #require(store.newestStillEntries(in: r.library.root, limit: 1).first)
        let ct = CinemaTitle(id: r.title.key, title: "时轨之门", category: .movie, entries: [entry], primaryEntryID: entry.id)
        let artwork = CinemaArtworkService(posters: session.home.posters,
            allowsOnlineEnrichment: { prefs.value.cinema.onlineEnrichment }, isPassive: false,
            artworkDirectories: r.library.library.artworkDirectories, remoteFetcher: { _ in nil })
        let cinema = CinemaService(library: r.library.library, store: store,
            volumeMonitor: CinemaVolumeMonitor(notificationCenter: NotificationCenter()), artwork: artwork,
            preferencesProvider: { prefs }, drivesProvider: { RemoteDriveRegistry() }, mountedSharesProvider: { [] })
        session.cinemaStorage = cinema; defer { cinema.stop() }
        let cinemaSubject = TitleStillSubject.cinema(ct)
        #expect((await read(stills, cinemaSubject)).compactMap { $0 }.count == 1)
        prefs.value.cinema.onlineEnrichment = false
        #expect(stills.cached(cinemaSubject) == nil)
        #expect((await read(stills, cinemaSubject)).isEmpty)
        #expect(r.wire.count == 1)

        // The real passed drive policy can close while a known-ID request is pending.
        try r.saveMatch("/drive-pending.jpg")
        let driveHold = StillWireHold(); r.wire.onSend = { _ in try await driveHold.hold() }
        let pendingDrive = Task { await read(stills, driveSubject) }
        let driveSent = await until { r.wire.count == 2 }; #expect(driveSent)
        prefs.value.onlinePosterMatching = false; await driveHold.open()
        #expect((await pendingDrive.value).isEmpty)
        prefs.keepOnlinePosterMatching(); r.wire.onSend = nil

        // Chart permission is independent of the history bit. Actual folder must stay empty.
        try r.store.clearCacheChecked()
        prefs.value.persistHistory = false
        let fileless = await read(stills, chart(73, path: "/history-off.jpg")).compactMap { $0 }
        #expect(fileless.count == 1 && fileless.first?.file == nil && r.wire.count == 3)
        let files = (try? FileManager.default.contentsOfDirectory(atPath: r.store.stillCache.directory.path)) ?? []
        #expect(files.isEmpty)
        // With the history on again, so that an empty folder proves the withdrawal and not the history switch.
        prefs.value.persistHistory = true
        #expect(prefs.value.vodEnabled && prefs.value.allowsOnlinePosterMatching && stills.chartAllowsTMDBPicture())
        let hold = StillWireHold()
        r.wire.onSend = { _ in try await hold.hold() }
        let pending = chart(74, path: "/chart-pending.jpg")
        let pendingChart = Task { await read(stills, pending) }
        let sent = await until { r.wire.count == 4 && stills.pendingReaders == 1 }; #expect(sent)
        let held = await waitForStillCondition { await hold.peak == 1 }; #expect(held)
        guard sent, held else { await hold.open(); pendingChart.cancel(); _ = await pendingChart.value; return }
        prefs.value.vodEnabled = false; await hold.open()
        #expect((await pendingChart.value).isEmpty)
        let drained = await until { stills.downloadsIdleForTesting }; #expect(drained)
        func stored() throws -> [String] {
            do { return try FileManager.default.contentsOfDirectory(atPath: r.store.stillCache.directory.path) }
            catch CocoaError.fileReadNoSuchFile { return [] }
        }
        #expect(try stored().isEmpty)
        prefs.value.vodEnabled = true
        #expect(stills.cached(pending) == nil)
        // Positive control: the same request does persist while the permission stays.
        r.wire.onSend = nil
        let allowed = await read(stills, pending).compactMap { $0 }
        #expect(allowed.map(\.source) == [.tmdb] && r.wire.count == 5)
        let file = try #require(allowed.first?.file)
        #expect(FileManager.default.fileExists(atPath: file.path))
    }

    @Test func shippedServerGateTaglessAndWithdrawalDuringResponse() async throws {
        let r = try Rig(); defer { r.finish() }
        let prefs = FlayerPreferencesStore(fileURL: r.library.root.appendingPathComponent("prefs-server.json"), mediaServerTokens: MemoryMediaServerTokenStore())
        prefs.value.persistHistory = false
        let controller = PlaybackCoordinator(configuration: .init(softwareRendering: true, audioEnabled: false, persistHistory: false),
            playlist: PlaylistStore(fileURL: r.library.root.appendingPathComponent("queue-server.json")), library: r.library.library,
            installsCommandRuntime: false)
        defer { controller.close() }
        let session = FlayerSession(controller: controller); session.attachedPreferences = prefs
        session.home = FlayerHomeService(library: r.library.library, preferences: prefs, online: r.online, builder: HomeFixtures.builder,
                                         drives: RemoteDriveRegistry(), isPassive: false)
        await session.home.settled()
        defer { session.home.model.reader.close() }
        let mock = try MockMediaServer(kind: .jellyfin), base = try await mock.start()
        defer { mock.server.stop() }
        let (first, _) = mock.client(base: base), (second, _) = mock.client(base: base)
        #expect(first.account.id != second.account.id)
        let env = NASBrowserEnvironment(mounter: NetFSShareMounter(), playlist: controller.playlist, open: { _ in },
            openItem: { _, _ in }, loadSubtitle: { _ in }, makeClient: { $0.id == first.account.id ? first : second },
            probe: { _ in throw CancellationError() }, dismiss: {}, mountedVolumes: { [] }, drives: { [] })
        let browser = NASBrowserState(environment: env); session.driveBrowser = browser
        let path = "/Items/item01/Images/Backdrop/0", pending = "/Items/item02/Images/Backdrop/0"
        mock.configure { $0.files[path] = r.picture; $0.files[pending] = r.picture }
        func item(_ json: String) throws -> MediaServerItem { try JSONDecoder().decode(MediaServerItem.self, from: Data(json.utf8)) }
        let movie = try item(#"{"Id":"item01","Name":"时轨之门","Type":"Movie","BackdropImageTags":["tag01"]}"#)
        let subject = TitleStillSubject.server(first.account.id, movie), s = session.stills
        browser.selectServer(first.account)
        let warm = await read(s, subject).compactMap { $0 }
        #expect(warm.count == 1 && warm.first?.file == nil)
        #expect(mock.requests.filter { $0.path == path }.count == 1)
        browser.selection = .server(second.account.id)
        #expect(s.cached(subject) == nil)
        #expect((await read(s, subject)).isEmpty)
        browser.selectServer(second.account); browser.selection = .server(first.account.id)
        #expect(s.cached(subject) == nil)
        #expect((await read(s, subject)).isEmpty)
        #expect(mock.requests.filter { $0.path == path }.count == 1)
        browser.selection = .server(second.account.id)
        let tagless = try item(#"{"Id":"untagged","Name":"晴空物语","Type":"Movie"}"#)
        let none = await read(s, .server(second.account.id, tagless))
        #expect(none.count == 1 && none[0] == nil)
        #expect(!mock.requests.contains { $0.path.contains("/untagged/Images/") })
        let held = FileGate(); mock.configure { $0.fileGate = held }
        defer { held.open() }
        let another = try item(#"{"Id":"item02","Name":"星环战记","Type":"Movie","BackdropImageTags":["tag02"]}"#)
        let task = Task { await read(s, .server(second.account.id, another)) }
        let started = await until { mock.requests.contains { $0.path == pending } }; #expect(started)
        browser.selection = .server(first.account.id)
        held.open()
        #expect((await task.value).isEmpty)
        #expect(((try? FileManager.default.contentsOfDirectory(atPath: r.store.stillCache.directory.path)) ?? []).isEmpty)
    }

    @Test func rematchedSmallerStillNeverYieldsTheRememberedFormerFilm() async throws {
        let r = try Rig(); defer { r.finish() }
        try r.saveMatch("/first.jpg", id: "71")
        let s = r.service(), subject = TitleStillSubject.drive(r.query)
        r.wire.update { $0.imageData = ArtworkTestSupport.flatJPEG(width: 2400, height: 1350) }
        let old = await read(s, subject).compactMap { $0 }
        #expect(old.map(\.pixelWidth) == [2400])
        // A shared-store writer may change a record while the displayed listing is unchanged.
        try r.saveMatch("/second.jpg", id: "72")
        #expect(s.cached(subject) == nil)
        r.wire.update { $0.imageData = r.picture }
        let corrected = await read(s, subject).compactMap { $0 }
        #expect(corrected.map(\.pixelWidth) == [1280])
        #expect(r.wire.requests.map(\.url.lastPathComponent) == ["first.jpg", "second.jpg"])
    }

    @Test func shippedRevisionIgnoresAnotherTitleAndResumesOwnChangedMatch() async throws {
        let r = try Rig(); defer { r.finish() }
        let prefs = FlayerPreferencesStore(fileURL: r.library.root.appendingPathComponent("prefs-r2.json"),
                                            mediaServerTokens: MemoryMediaServerTokenStore())
        prefs.value.persistHistory = true; prefs.keepOnlinePosterMatching()
        let controller = PlaybackCoordinator(configuration: .init(softwareRendering: true, audioEnabled: false, persistHistory: false),
            playlist: PlaylistStore(fileURL: r.library.root.appendingPathComponent("queue-r2.json")), library: r.library.library)
        defer { controller.close() }
        let session = FlayerSession(controller: controller)
        session.attachedPreferences = prefs
        session.home = FlayerHomeService(library: r.library.library, preferences: prefs, online: r.online, builder: HomeFixtures.builder,
                                         drives: RemoteDriveRegistry(), isPassive: false)
        await session.home.settled()
        defer { session.home.model.reader.close() }
        try r.saveMatch("/unrelated-proof.jpg")
        let service = session.stills, subject = TitleStillSubject.home(r.title), hold = StillWireHold()
        r.wire.onSend = { _ in try await hold.hold() }
        let read1 = Task { await read(service, subject) }
        let began = await until { r.wire.count == 1 }; #expect(began)
        let held = await waitForStillCondition { await hold.peak == 1 }; #expect(held)
        guard began, held else { await hold.open(); read1.cancel(); _ = await read1.value; return }
        let ownKeys = [r.title.key] + r.title.memberKeys
        let ownRevision = session.home.posters.lookupRevision(forKeys: ownKeys)
        session.home.posters.invalidate(key: "unrelated-fixture")
        #expect(session.home.posters.lookupRevision(forKeys: ownKeys) == ownRevision)
        #expect(r.wire.count == 1 && service.pendingReaders == 1)
        #expect(await hold.cancelled == 0)
        await hold.open()
        let first = await read1.value.compactMap { $0 }
        // The stream's completion is the later event: the original request survived and delivered.
        #expect(first.map(\.pixelWidth) == [1280] && r.wire.count == 1)
        #expect(await hold.cancelled == 0)
        // Own revision: an in-flight old identity must be cancelled or discarded.
        try r.saveMatch("/own-old.jpg", id: "72")
        session.home.posters.invalidate(key: r.title.key)
        let hold2 = StillWireHold()
        r.wire.onSend = { _ in try await hold2.hold() }
        let read2 = Task { await read(service, subject) }
        let oldPending = await until { r.wire.count == 2 }; #expect(oldPending)
        try r.saveMatch("/own-new.jpg", id: "73")
        session.home.posters.invalidate(key: r.title.key)
        await hold2.open()
        let changed = await read2.value.compactMap { $0 }
        #expect(changed.map(\.pixelWidth) == [1280])
        #expect(r.wire.requests.last?.url.lastPathComponent == "own-new.jpg")
        #expect(r.wire.count == 3)
    }

    @Test func sidecarIsRevalidatedAndHistoryRestoresItsOriginalURL() async throws {
        let r = try Rig(); defer { r.finish() }
        try Data([0]).write(to: r.video)
        let side = r.library.root.appendingPathComponent("时轨之门-fanart.jpg")
        try ArtworkTestSupport.flatJPEG(width: 1920, height: 1080).write(to: side)
        let service = r.service(), subject = TitleStillSubject.home(r.title)
        r.history = false
        let before = await read(service, subject).compactMap { $0 }
        #expect(before.map(\.pixelWidth) == [1920] && before.first?.file == nil)
        r.history = true
        #expect(service.cached(subject)?.file == side)
        try r.picture.write(to: side)
        let changed = await read(service, subject).compactMap { $0 }
        #expect(changed.map(\.pixelWidth) == [1920, 1280])
        try FileManager.default.removeItem(at: side)
        let removed = await read(service, subject)
        #expect(removed.count == 2 && removed.compactMap { $0 }.map(\.source) == [.sidecar] && removed.last! == nil)
        #expect(service.cached(subject) == nil)
    }

    @Test func inaccessibleSourcesAndInitiallyDeniedStreamAreNotCertainAbsence() async throws {
        let r = try Rig(); defer { r.finish() }
        let subject = TitleStillSubject.home(r.title)
        r.sidecarOverride = .unavailable
        #expect(await read(r.service(), subject).isEmpty)
        // Distinguish local extraction failure from a source that definitely has no image.
        let fresh = try Rig(); defer { fresh.finish() }
        fresh.sidecarOverride = .absent; fresh.frameUnavailable = true
        #expect(await read(fresh.service(), .home(fresh.title)).isEmpty)
        #expect(fresh.localCalls == 1)
        // An initially closed matching gate that opens during a suspended local probe
        // must not turn a denied source into certain absence.
        r.sidecarOverride = .absent; r.matching = false
        let barrier = StillWireHold(); r.sidecarHold = barrier
        let s = r.service(), wait = Task { await read(s, subject) }
        let reached = await until { r.locationCalls >= 2 }; #expect(reached)
        r.matching = true; await barrier.open()
        #expect(await wait.value.isEmpty)
    }

    @Test func twoLocalFrameSubscribersShareOneExtractionAndCancelIndependently() async throws {
        let r = try Rig(); defer { r.finish() }
        r.provideFrame = true; r.sidecarOverride = .absent
        let hold = StillWireHold(); r.frameHold = hold
        let s = r.service(), subject = TitleStillSubject.home(r.title)
        let a = Task { await read(s, subject) }, b = Task { await read(s, subject) }
        // Both subscriptions can register before the extraction Task is actually scheduled.
        // Witness its real invocation as well as both readers before testing cancellation.
        let joined = await until { s.pendingFrameReaders == 2 && r.localCalls > 0 }
        #expect(joined && r.localCalls == 1)
        let held = await waitForStillCondition { await hold.peak == 1 }; #expect(held)
        guard joined, held else { await hold.open(); a.cancel(); b.cancel(); _ = await a.value; _ = await b.value; return }
        a.cancel(); _ = await a.value
        let left = await until { s.pendingFrameReaders == 1 }; #expect(left)
        #expect(s.pendingFrameReaders == 1 && r.localCalls == 1)
        #expect(await hold.cancelled == 0)
        await hold.open()
        let result = await b.value.compactMap { $0 }
        #expect(result.map(\.source) == [.frame] && r.localCalls == 1)
    }

    @Test func rememberedPictureOfAFormerMatchIsForgottenWhenItsSuccessorCannotBeLoaded() async throws {
        for absent in [false, true] {
            let r = try Rig(); defer { r.finish() }
            try r.saveMatch("/former.jpg", id: "71")
            let s = r.service(), subject = TitleStillSubject.home(r.title)
            #expect(await read(s, subject).compactMap { $0 }.map(\.source) == [.tmdb])
            #expect(s.cached(subject)?.source == .tmdb)
            // The stored match changes without a new poster revision.
            if absent {
                try r.store.saveOnlineMatch(.init(titleKey: r.title.key, kind: "film", provider: "tmdb", providerID: "",
                                                  matchedTitle: "", isMiss: true, expiresAt: Date().addingTimeInterval(86_400)))
            } else {
                try r.saveMatch("/successor.jpg", id: "72")
                r.wire.update { $0.imageStatus = 404 }
            }
            _ = await read(s, subject)
            #expect(s.cached(subject) == nil, "absent \(absent)")
        }
    }

    @Test func aFrameThatArrivesLateDoesNotReplaceARememberedSidecar() async throws {
        let r = try Rig(); defer { r.finish() }
        try Data([0]).write(to: r.video)
        r.provideFrame = true
        let hold = StillWireHold(); r.frameHold = hold
        let s = r.service(), subject = TitleStillSubject.home(r.title)
        let first = Task { await read(s, subject) }
        let held = await waitForStillCondition { await hold.peak == 1 }; #expect(held)
        guard held else { await hold.open(); first.cancel(); _ = await first.value; return }
        try r.picture.write(to: r.library.root.appendingPathComponent("时轨之门-fanart.jpg"))
        #expect(await read(s, subject).compactMap { $0 }.map(\.source) == [.sidecar])
        await hold.open()
        // The first reader still receives its own value.
        #expect(await first.value.compactMap { $0 }.map(\.source) == [.frame])
        #expect(s.cached(subject)?.source == .sidecar)
    }

    @Test func revocationWithVisibleDriveFrameWaitsAndResumes() async throws {
        let r = try Rig(); defer { r.finish() }
        try r.saveMatch("/before-revocation.jpg")
        let file = r.library.root.appendingPathComponent("frame-owned.jpg")
        let pic = ArtworkTestSupport.flatJPEG(width: 480, height: 270)
        try pic.write(to: file)
        r.drivePicture = (.init(kind: .driveFrame, imageData: pic, pixelWidth: 480, pixelHeight: 270, cacheKey: "r2"), file)
        r.frameIdentity = .init(source: .remote(driveID: "own"), libraryPath: "r2-file", size: 7, modified: Date())
        let s = r.service(), gate = StillWireHold()
        r.wire.onSend = { _ in try await gate.hold() }
        // The rig's actual drive policy is its owner gate; read it on the main actor
        // through an observed mirror for this test's controlled change.
        var values: [TitleStill?] = []; var ended = false
        let t = Task { @MainActor in
            for await v in s.updates(for: .drive(r.query)) { values.append(v) }
            ended = true
        }
        let showing = await until { values.count == 1 && r.wire.count == 1 }; #expect(showing)
        r.driveAllowed = false
        let drained = await until { s.pendingReaders == 0 }; #expect(drained)
        #expect(!ended && values.count == 1 && values.compactMap { $0 }.first?.source == .frame)
        try r.saveMatch("/after-revocation.jpg")
        r.driveAllowed = true
        await gate.open()
        let resumed = await until { ended }
        #expect(resumed)
        if !resumed { t.cancel() }; await t.value
        #expect(values.compactMap { $0 }.map(\.source) == [.frame, .tmdb])
        #expect(r.wire.requests.last?.url.lastPathComponent == "after-revocation.jpg")
    }

    @Test func corruptPersistedStillIsActuallyReplacedByValidBytes() async throws {
        let r = try Rig(); defer { r.finish() }
        let image = try #require(TMDBDetailImage(kind: .backdrop, path: "/broken.jpg"))
        let url = try #require(image.originalStillURL), cache = r.store.stillCache, gen = r.store.currentGeneration
        let key = LiveDriveOnlineLookup.sharedImageCacheKey(service: .tmdb, url: url)
        let file = try #require(cache.write(Data([0,1,2]), key: key, extension: "jpg", generation: gen))
        let first = await read(r.service(), chart(71, path: "/broken.jpg")).compactMap { $0 }
        #expect(first.count == 1 && r.wire.count == 1)
        #expect(try Data(contentsOf: file) != Data([0,1,2]))
        let second = await read(r.service(), chart(71, path: "/broken.jpg")).compactMap { $0 }
        #expect(second.map(\.pixelWidth) == [1280] && r.wire.count == 1)
    }

    @Test func historyOffKeepsLocalAndStoredDrivePixelsButHidesBackingFiles() async throws {
        let r = try Rig(); defer { r.finish() }
        r.history = false; r.matching = false; r.provideFrame = true; r.sidecarOverride = .absent
        let frame = r.library.root.appendingPathComponent("already-owned.jpg")
        try r.picture.write(to: frame); r.frameFile = frame
        let local = await read(r.service(), .home(r.title)).compactMap { $0 }
        #expect(local.map(\.source) == [.frame] && local.first?.file == nil)
        r.driveAllowed = false
        let data = ArtworkTestSupport.flatJPEG(width: 480, height: 270)
        r.drivePicture = (.init(kind: .driveFrame, imageData: data, pixelWidth: 480, pixelHeight: 270, cacheKey: "fixture"), frame)
        r.frameIdentity = .init(source: .remote(driveID: "own"), libraryPath: "local-frame", size: 5, modified: Date())
        let drive = await read(r.service(), .drive(r.query)).compactMap { $0 }
        #expect(drive.map(\.source) == [.frame] && drive.first?.file == nil && drive.first?.pixelWidth == 480)
        #expect(r.wire.count == 0)
        #expect(((try? FileManager.default.contentsOfDirectory(atPath: r.store.stillCache.directory.path)) ?? []).isEmpty)
    }

    @Test func stillWriteAndPruneAreOffMainAndWithdrawalRemovesTheActualFile() async throws {
        let witness = OSAllocatedUnfairLock(initialState: (folder: Optional<String>.none, threads: [Bool]()))
        let gate = FileGate(); defer { gate.open() }
        var files = TitleDetailCacheFiles.live
        files.list = { directory in
            let main = Thread.isMainThread
            let armed = witness.withLock { state in
                guard state.folder == directory.path else { return false }
                state.threads.append(main); return true
            }
            // If the old code runs on MainActor, record the defect rather than
            // deliberately blocking the test UI thread waiting for itself.
            if armed && !main { gate.wait() }
            return TitleDetailCacheFiles.live.list(directory)
        }
        let r = try Rig(detailFiles: files); defer { r.finish() }
        witness.withLock { $0.folder = r.store.stillCache.directory.path }
        let service = r.service(), t = Task { await read(service, chart(99, path: "/held-write.jpg")) }
        let writing = await until { witness.withLock { !$0.threads.isEmpty } }
        #expect(writing)
        #expect(witness.withLock { $0.threads } == [false])
        // Atomic write has happened, but cache prune remains in the same held I/O operation.
        r.history = false; gate.open()
        let got = await t.value.compactMap { $0 }
        #expect(got.count == 1 && got.first?.file == nil)
        let survivors = (try? FileManager.default.contentsOfDirectory(atPath: r.store.stillCache.directory.path)) ?? []
        #expect(survivors.isEmpty)
    }

    @Test func chartHookReplacementWakesAParkedVisibleStill() async throws {
        let r = try Rig(); defer { r.finish() }
        let s = r.service(), subject = chart(33, path: "/visible-chart.jpg")
        let initial = try #require((await read(s, subject)).compactMap { $0 }.first)
        try FileManager.default.removeItem(at: try #require(initial.file))
        let hold = StillWireHold(); r.wire.onSend = { _ in try await hold.hold() }
        var values: [TitleStill?] = []; var ended = false
        let task = Task { @MainActor in
            for await v in s.updates(for: subject) { values.append(v) }
            ended = true
        }
        let visible = await until { values.count == 1 && r.wire.count == 2 }; #expect(visible)
        s.chartAllowsTMDBPicture = { false }
        let drained = await until { s.pendingReaders == 0 }; #expect(drained)
        #expect(!ended && values.compactMap { $0 }.map(\.pixelWidth) == [1280])
        r.wire.update { $0.imageData = ArtworkTestSupport.flatJPEG(width: 1600, height: 900) }
        s.chartAllowsTMDBPicture = { true }; await hold.open()
        let finished = await until { ended }; #expect(finished)
        if !finished { task.cancel() }; await task.value
        #expect(values.compactMap { $0 }.map(\.pixelWidth) == [1280, 1600])
    }

    @Test func inMemoryStillIsNotRedownloadedWhenHistoryOffOrAcrossRepeatedMissingFileSubscriptions() async throws {
        let r = try Rig(); defer { r.finish() }
        let s = r.service()
        let firstChart = chart(41, path: "/g2-reuse.jpg")
        let secondChart = chart(42, path: "/g2-other.jpg")

        // 1. With history off, moving to and fro in charts reuses the in-memory full-size picture with zero extra requests.
        r.history = false
        let a1 = await read(s, firstChart).compactMap { $0 }
        #expect(a1.map(\.pixelWidth) == [1280] && a1.first?.file == nil && r.wire.count == 1)
        _ = await read(s, secondChart)
        #expect(r.wire.count == 2)
        let a2 = await read(s, firstChart).compactMap { $0 }
        let a3 = await read(s, firstChart).compactMap { $0 }
        #expect(a2.map(\.pixelWidth) == [1280] && a3.map(\.pixelWidth) == [1280])
        #expect(r.wire.count == 2, "must not re-download an unchanged in-memory picture with history off")

        // 2. Turning history on allows rewriting the missing file once per launch and picture, not per subscription.
        r.history = true
        let repaired = await read(s, firstChart).compactMap { $0 }
        #expect(repaired.map(\.pixelWidth) == [1280] && r.wire.count == 3)
        let writtenFile = try #require(s.cached(firstChart)?.file)
        #expect(FileManager.default.fileExists(atPath: writtenFile.path))

        // Deleting the file a second time must NOT trigger another download in this launch.
        try FileManager.default.removeItem(at: writtenFile)
        let afterSecondDelete1 = await read(s, firstChart).compactMap { $0 }
        let afterSecondDelete2 = await read(s, firstChart).compactMap { $0 }
        #expect(afterSecondDelete1.map(\.pixelWidth) == [1280] && afterSecondDelete2.map(\.pixelWidth) == [1280])
        #expect(r.wire.count == 3, "missing-file rewrite is allowed at most once per launch and picture")

        // 3. A changed path or changed match still loads.
        let changedPath = chart(41, path: "/g2-reuse-v2.jpg")
        let loaded = await read(s, changedPath).compactMap { $0 }
        #expect(loaded.map(\.pixelWidth) == [1280] && r.wire.count == 4)

        try r.saveMatch("/g2-home-1.jpg", id: "71")
        let h1 = await read(s, .home(r.title)).compactMap { $0 }
        #expect(h1.map(\.pixelWidth) == [1280] && r.wire.count == 5)
        let h1File = try #require(s.cached(.home(r.title))?.file)
        try FileManager.default.removeItem(at: h1File)
        // Missing file with history on rewrites once...
        let h2 = await read(s, .home(r.title)).compactMap { $0 }
        #expect(h2.map(\.pixelWidth) == [1280] && r.wire.count == 6)
        // ...not a second time if deleted again...
        try FileManager.default.removeItem(at: try #require(s.cached(.home(r.title))?.file))
        let h3 = await read(s, .home(r.title)).compactMap { $0 }
        #expect(h3.map(\.pixelWidth) == [1280] && r.wire.count == 6)
        // ...but a changed match ID or path still loads.
        try r.saveMatch("/g2-home-2.jpg", id: "72")
        let h4 = await read(s, .home(r.title)).compactMap { $0 }
        #expect(h4.map(\.pixelWidth) == [1280] && r.wire.count == 7)
    }

    @Test func newestDefaultProbeKeepsHealthyVolumeAfterMissingFile() async throws {
        let r = try Rig(); defer { r.finish() }
        r.matching = false
        let dir = r.library.root.appendingPathComponent("healthy-newest", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let older = dir.appendingPathComponent("晴空物语.mkv")
        let art = dir.appendingPathComponent("晴空物语-fanart.jpg")
        try Data([1]).write(to: older)
        try r.picture.write(to: art)
        let deleted = dir.appendingPathComponent("星环战记.mkv")
        r.candidates = [.init(subject: .home(r.title), url: deleted, date: Date(timeIntervalSince1970: 2)),
                        .init(subject: .home(r.title), url: older, date: Date(timeIntervalSince1970: 1))]
        let service = r.service()
        let pool = StillLocalIOPool.shared
        let volumes = (await pool.volumeKey(for: deleted), await pool.volumeKey(for: older))
        #expect(volumes.0 == volumes.1)
        let hit = await service.newest(in: .init(source: .volume(dir), url: dir))
        #expect(hit?.still.source == .sidecar && hit?.still.file?.path == art.path,
                "a missing file must not mark its healthy volume unresponsive")
        #expect(r.localCalls == 0 && r.driveCalls == 0 && r.wire.count == 0)
    }

    @Test func newestSkipsOnlySidecarsAndRetriesVolumeOnNextCall() async throws {
        let r = try Rig(); defer { r.finish() }
        let first = r.library.root.appendingPathComponent("alias-a", isDirectory: true)
        let second = r.library.root.appendingPathComponent("alias-b", isDirectory: true)
        try FileManager.default.createDirectory(at: first, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: second, withIntermediateDirectories: true)
        let held = first.appendingPathComponent("时轨之门.mkv")
        let art = first.appendingPathComponent("时轨之门-fanart.jpg")
        let other = second.appendingPathComponent("星环战记.mkv")
        try Data([1]).write(to: held)
        try Data([1]).write(to: other)

        let image = try #require(TMDBDetailImage(kind: .backdrop, path: "/alias.jpg"))
        let url = try #require(image.originalStillURL)
        let normalized = try ArtworkImageNormalizer.normalize(r.picture, boxWidth: 2400, boxHeight: 2400)
        let file = try #require(r.store.stillCache.write(normalized.data, key: LiveDriveOnlineLookup.sharedImageCacheKey(service: .tmdb, url: url),
                                                         extension: normalized.fileExtension, generation: r.store.currentGeneration))

        let blocked = OSAllocatedUnfairLock(initialState: true)
        let signalled = OSAllocatedUnfairLock(initialState: false)
        let unblock = DispatchSemaphore(value: 0)
        let probes = OSAllocatedUnfairLock(initialState: 0)
        let deadline = G7Deadline()
        let pool = StillLocalIOPool(
            mounts: {
                [.init(mountPoint: first, fileSystemType: "smbfs", mountSource: "shared-volume"),
                 .init(mountPoint: second, fileSystemType: "smbfs", mountSource: "shared-volume")]
            },
            sleep: { _ in await deadline.wait() }
        )
        let release: @Sendable () -> Void = {
            blocked.withLock { $0 = false }
            if !signalled.withLock({ let old = $0; $0 = true; return old }) { unblock.signal() }
        }
        defer { release(); Task { await deadline.close() } }

        var downloads = 0, frames = 0, listings = 0
        let remote = TitleStillSubject.drive(r.query)
        let rows: [TitleStillService.Candidate] = [
            .init(subject: .home(r.title), url: held, date: Date(timeIntervalSince1970: 2)),
            .init(subject: remote, url: other, date: Date(timeIntervalSince1970: 1))
        ]
        let service = TitleStillService(.init(
            store: r.store,
            client: { downloads += 1; return r.online.tmdbClient() },
            history: { true },
            allows: { _ in true },
            server: { _ in nil },
            locate: { subject, _ in
                if case .drive = subject {
                    return .init(sidecar: .absent, match: .known((.movie, "71", image)), localFrame: .absent, driveFrame: .absent)
                }
                return .init(sidecar: .absent, match: .absent, localFrame: .absent, driveFrame: .absent)
            },
            localFrame: { _ in frames += 1; return .absent },
            driveFrame: { _ in frames += 1; return .absent },
            candidates: { _ in listings += 1; return rows },
            sidecarProbe: { target in
                probes.withLock { $0 += 1 }
                return await CatalogArtwork.backdropProbe(for: target, parsed: MediaTitleParser.parse(url: target), pool: pool) { video, parsed in
                    if blocked.withLock({ $0 }) {
                        Task { await deadline.expireOne() }
                        unblock.wait()
                        return .absent
                    }
                    return CatalogArtwork.readBackdrop(video, parsed)
                }
            },
            sidecarVolume: { await pool.volumeKey(for: $0) }
        ))
        let folder = DriveFolderRef(source: .volume(r.library.root), url: r.library.root)
        let stored = try #require(await service.newest(in: folder))
        #expect(probes.withLock { $0 } == 1, "one side-car probe on the volume that did not answer")
        #expect(stored.subject == remote && stored.still.source == .tmdb && stored.still.file == file)
        #expect(downloads == 0 && frames == 0 && listings == 1 && r.wire.count == 0)

        release()
        try r.picture.write(to: art)
        let again = try #require(await service.newest(in: folder))
        #expect(probes.withLock { $0 } == 2, "the next call probes that volume again")
        #expect(again.subject == .home(r.title) && again.still.source == .sidecar && again.still.file?.path == art.path)
    }

    @Test func newestAsksForTheStoredMatchWithoutLocatingTheSubject() async throws {
        let r = try Rig(); defer { r.finish() }
        try r.saveMatch("/stored-only.jpg")
        try Data([1]).write(to: r.video)
        let image = try #require(TMDBDetailImage(kind: .backdrop, path: "/stored-only.jpg"))
        let url = try #require(image.originalStillURL)
        let normalized = try ArtworkImageNormalizer.normalize(r.picture, boxWidth: 2400, boxHeight: 2400)
        let file = try #require(r.store.stillCache.write(normalized.data, key: LiveDriveOnlineLookup.sharedImageCacheKey(service: .tmdb, url: url),
                                                         extension: normalized.fileExtension, generation: r.store.currentGeneration))
        r.storedMatch = { _ in .known((.movie, "71", image)) }
        r.candidates = [.init(subject: .home(r.title), url: r.video, date: Date())]
        let folder = DriveFolderRef(source: .volume(r.library.root), url: r.library.root)
        let hit = try #require(await r.service().newest(in: folder))
        #expect(hit.still.source == .tmdb && hit.still.file == file)
        #expect(r.locationCalls == 0, "newest must not locate the subject's files to read its stored match")
        #expect(r.wire.count == 0)
    }

    private actor G7Deadline {
        private var pending: [CheckedContinuation<Void, Never>] = []
        private var tokens = 0
        private var closed = false

        func wait() async {
            if closed { return }
            if tokens > 0 { tokens -= 1; return }
            await withCheckedContinuation { pending.append($0) }
        }

        func expireOne() {
            if let next = pending.first {
                pending.removeFirst()
                next.resume()
            } else {
                tokens += 1
            }
        }

        func close() {
            closed = true
            let all = pending; pending.removeAll()
            all.forEach { $0.resume() }
        }
    }

    @Test func newestSkipsRemainingSidecarsOnUnresponsiveVolumeWhileCheckingOtherVolumes() async throws {
        let r = try Rig(); defer { r.finish() }
        let deadDir = r.library.root.appendingPathComponent("dead-newest", isDirectory: true)
        let liveDir = r.library.root.appendingPathComponent("live-newest", isDirectory: true)
        try FileManager.default.createDirectory(at: liveDir, withIntermediateDirectories: true)
        let liveVideo = liveDir.appendingPathComponent("晴空物语.mkv")
        let liveSidecar = liveDir.appendingPathComponent("晴空物语-fanart.jpg")
        try Data([1]).write(to: liveVideo)
        try r.picture.write(to: liveSidecar)

        let deadSidecarCalls = OSAllocatedUnfairLock(initialState: 0)
        let deadWorkerStarts = OSAllocatedUnfairLock(initialState: 0)
        let liveSidecarProbes = OSAllocatedUnfairLock(initialState: 0)
        let unblockDead = DispatchSemaphore(value: 0)
        let released = OSAllocatedUnfairLock(initialState: 0)
        let deadline = G7Deadline()
        let pool = StillLocalIOPool(
            mounts: {
                [.init(mountPoint: deadDir, fileSystemType: "smbfs", mountSource: "dead-newest"),
                 .init(mountPoint: liveDir, fileSystemType: "apfs", mountSource: "live-newest")]
            },
            sleep: { _ in await deadline.wait() }
        )
        defer {
            let count = deadWorkerStarts.withLock { $0 }
            let already = released.withLock { $0 }
            for _ in already..<count { unblockDead.signal() }
            Task { await deadline.close() }
        }

        var cands: [TitleStillService.Candidate] = []
        for i in 0..<5 {
            let u = deadDir.appendingPathComponent("时轨之门-\(i).mkv")
            cands.append(.init(subject: .home(r.title), url: u, date: Date(timeIntervalSince1970: Double(100 - i))))
        }
        // A deleted file on the healthy `live` volume must NOT mark `live` unresponsive and skip `liveVideo`.
        let missingOnLive = liveDir.appendingPathComponent("星环战记.mkv")
        cands.append(.init(subject: .home(r.title), url: missingOnLive, date: Date(timeIntervalSince1970: 60)))
        cands.append(.init(subject: .home(r.title), url: liveVideo, date: Date(timeIntervalSince1970: 50)))

        let service = TitleStillService(.init(
            store: r.store,
            client: { r.online.tmdbClient() },
            history: { true },
            allows: { _ in false },
            server: { _ in nil },
            locate: { _, _ in .init(sidecar: .absent, match: .absent, localFrame: .absent, driveFrame: .absent) },
            localFrame: { _ in .absent },
            driveFrame: { _ in .absent },
            candidates: { _ in cands },
            sidecarProbe: { url in
                if url.path.hasPrefix(deadDir.path) {
                    let callNumber = deadSidecarCalls.withLock { $0 += 1; return $0 }
                    if callNumber > 2 {
                        Task { await deadline.expireOne() }
                    }
                }
                return await CatalogArtwork.backdropProbe(for: url, parsed: MediaTitleParser.parse(url: url), pool: pool) { target, parsed in
                    if target.path.hasPrefix(deadDir.path) {
                        deadWorkerStarts.withLock { $0 += 1 }
                        Task { await deadline.expireOne() }
                        unblockDead.wait()
                        return .absent
                    }
                    liveSidecarProbes.withLock { $0 += 1 }
                    return CatalogArtwork.readBackdrop(target, parsed)
                }
            },
            sidecarVolume: { await pool.volumeKey(for: $0) }
        ))

        let folder = DriveFolderRef(source: .volume(r.library.root), url: r.library.root)
        let hit = try #require(await service.newest(in: folder))
        #expect(hit.still.source == .sidecar && hit.still.file?.path == liveSidecar.path)
        #expect(liveSidecarProbes.withLock { $0 } == 2, "both missing file and healthy file on live volume are checked")
        // Must skip candidates 2..5 on the unresponsive volume after candidate 1 did not answer.
        #expect(deadSidecarCalls.withLock { $0 } == 1,
                "expected 1 side-car attempt on unresponsive volume, got \(deadSidecarCalls.withLock { $0 })")
        #expect(deadWorkerStarts.withLock { $0 } == 1)

        let total = deadWorkerStarts.withLock { $0 }
        released.withLock { $0 = total }
        for _ in 0..<total { unblockDead.signal() }
    }

}

private actor DetailWire: ArtworkTransport {
    let images: FakeArtworkTransport
    private(set) var paths: [String] = []
    var backdrop = "/version1.jpg"
    init(images: FakeArtworkTransport) { self.images = images }
    func setPath(_ p: String) { backdrop = p }
    func send(_ request: ArtworkHTTPRequest) async throws -> ArtworkHTTPResponse {
        if request.isImage { return try await images.send(request) }
        let path = request.url.path; paths.append(path)
        if path == "/3/movie/72" {
            return .init(status: 200, body: FakeArtworkTransport.json(["id":72, "title":"时轨之门", "original_title":"时轨之门",
                "original_language":"zh", "overview":"晴空物语", "tagline":"星环战记", "backdrop_path": backdrop,
                "credits":["cast":[], "crew":[]]]))
        }
        if path == "/3/movie/72/credits" { return .init(status: 200, body: FakeArtworkTransport.json(["id":72, "cast":[], "crew":[]])) }
        return .init(status: 404)
    }
}
