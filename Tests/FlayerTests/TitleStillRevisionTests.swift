import Foundation
import Observation
import os
import Testing
@testable import Flayer

extension DriveStubSerial {
@MainActor
@Suite("Title still availability revision", .serialized)
struct TitleStillRevisionTests {
    private struct Watch {
        let first: Int
        let changes: OSAllocatedUnfairLock<Int>
        var count: Int { changes.withLock { $0 } }

        @MainActor init(_ service: TitleStillService, _ subject: TitleStillSubject) {
            let changes = OSAllocatedUnfairLock(initialState: 0)
            self.changes = changes
            first = withObservationTracking { service.revision(of: subject) } onChange: {
                changes.withLock { $0 += 1 }
            }
        }
    }

    @MainActor private final class Rig {
        let library: HomeLibraryRig
        let store: ArtworkStore
        let wire = FakeArtworkTransport()
        let prefs: FlayerPreferencesStore
        let controller: PlaybackCoordinator
        let session: FlayerSession
        let lookup: LiveDriveOnlineLookup
        let browser: NASBrowserState
        let server: MediaServerAccount
        let jpeg = ArtworkTestSupport.flatJPEG(width: 1280, height: 720)
        let policy = DrivePicturePolicy(persistHistory: true, onlineMatching: true, onlineNoticeAcknowledged: true)

        init(cold: Bool = false) throws {
            let lib = try HomeLibraryRig(label: "still-signal")
            library = lib
            store = try #require(lib.library.artworkStore)
            let prefs = FlayerPreferencesStore(fileURL: lib.root.appendingPathComponent("prefs.json"),
                                               mediaServerTokens: MemoryMediaServerTokenStore())
            self.prefs = prefs
            prefs.value.persistHistory = true
            prefs.keepOnlinePosterMatching()
            let online = OnlineArtworkService.fake(transport: wire, clock: FakeArtworkClock(),
                                                    keys: .fake(saved: OnlineFixtures.key), isolated: false)
            controller = PlaybackCoordinator(
                configuration: .init(softwareRendering: true, audioEnabled: false, persistHistory: false),
                playlist: PlaylistStore(fileURL: lib.root.appendingPathComponent("queue.json")),
                library: lib.library, installsCommandRuntime: false
            )
            session = FlayerSession(controller: controller)
            session.attachedPreferences = prefs
            session.home = FlayerHomeService(library: lib.library, preferences: prefs, online: online,
                                              builder: HomeFixtures.builder, drives: RemoteDriveRegistry(), isPassive: false)
            let allowed = policy
            lookup = LiveDriveOnlineLookup(online: online, artworkStore: store, policyProvider: { allowed })
            let account = MediaServerAccount(kind: .jellyfin, name: "Fixture", baseURL: URL(string: "https://media.invalid")!,
                                             userName: "sample", userID: "user01", serverID: "server01")
            server = account
            let tokens = MemoryMediaServerTokenStore([account.keychainAccount: MockMediaServer.token])
            let client = MediaServerClient(account: account, tokens: tokens, deviceID: "sample", configuration: DriveStubProtocol.configuration)
            let environment = NASBrowserEnvironment(mounter: NetFSShareMounter(), playlist: controller.playlist, open: { _ in },
                openItem: { _, _ in }, loadSubtitle: { _ in }, makeClient: { _ in client }, probe: { _ in throw CancellationError() },
                dismiss: {}, mountedVolumes: { [] }, drives: { [] })
            browser = NASBrowserState(environment: environment, services: .init(
                listing: FakeDriveListing(), watch: FakeDriveWatchStore(), pictures: GeneratedOnlyDrivePictureService(), lookup: lookup))
            browser.recordsHistory = { [unowned prefs] in prefs.value.persistHistory }
            browser.lookupPolicy = { [unowned prefs] in DrivePicturePolicy(preferences: prefs.value, networkMediaOpen: false) }
            if !cold { session.driveBrowser = browser }
        }

        var imageRequestCount: Int { wire.requests.filter(\.isImage).count }
        func finish() { session.home.model.reader.close(); controller.close(); library.finish() }

        func query(_ title: String = "时轨之门", unit: String? = nil) throws -> DriveLookupQuery {
            try #require(DriveLookupQuery(parsed: MediaTitleParser.parse(name: title + ".mkv", isFolder: false), kind: .film, unitKey: unit))
        }

        func storeMatch(_ q: DriveLookupQuery) async throws -> OnlineMatchCacheRecord {
            var row = OnlineFixtures.tmdbMovie(id: 71, title: q.title, date: "2020-01-01")
            row["backdrop_path"] = "/still.jpg"
            let jpeg = jpeg
            wire.update { $0.tmdbMovies = [row]; $0.imageData = jpeg }
            let outcome = await lookup.lookup(q, policy: policy, includeDetails: false)
            if case .matched(let match) = outcome { #expect(match.providerID == "71") }
            else { Issue.record("Expected the ordinary live drive lookup to match the synthetic film") }
            let record = try #require(store.onlineMatch(forKey: q.titleKey, kind: q.cacheKind))
            #expect(record.providerID == "71")
            #expect(record.backdropPath == "/still.jpg")
            return record
        }

        func read(_ s: TitleStillSubject) async -> [TitleStill?] {
            var values: [TitleStill?] = []
            for await value in session.stills.updates(for: s) { values.append(value) }
            return values
        }

        func storedFrameSubject() throws -> DriveLookupQuery {
            let folder = library.root.appendingPathComponent("frame-volume", isDirectory: true)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            let video = folder.appendingPathComponent("时轨之门.mkv")
            try Data([1]).write(to: video)
            let entry = NetworkShareEntry(url: video, name: video.lastPathComponent, kind: .media,
                                          size: 1, modified: Date(timeIntervalSince1970: 100))
            browser.seedForSnapshot(selection: .volume(folder), path: [.init(title: "Drive", target: .folder(folder))], files: [entry])
            let ref = DriveFolderRef(source: .volume(folder), url: folder)
            let stable = try #require(browser.services?.listing.stableSource(for: entry, in: ref))
            let identity = DriveFileIdentity(entry: entry, stable: stable, source: ref.source)
            let cache = DriveFrameCache(directories: library.library.artworkDirectories)
            let pic = DrivePicture(kind: .driveFrame, imageData: ArtworkTestSupport.flatJPEG(width: 480, height: 270),
                                   pixelWidth: 480, pixelHeight: 270, cacheKey: "drive-frame:" + identity.cacheKey)
            try #require(cache.storeFrame(pic, for: identity, persistHistory: true))
            cache.flush(isPersistAllowed: { true })
            return try #require(browser.detailOutput(for: entry)?.query)
        }

        func item(_ id: String, tag: Bool) throws -> MediaServerItem {
            var row: [String: Any] = ["Id": id, "Name": "晴空物语", "Type": "Movie"]
            if tag { row["BackdropImageTags"] = ["tag01"] }
            return try JSONDecoder().decode(MediaServerItem.self, from: JSONSerialization.data(withJSONObject: row))
        }
    }

    @Test func automaticWriteWakesOnlyItsUnknownDriveAndNextStreamProducesTheBackdrop() async throws {
        let r = try Rig(); defer { r.finish() }
        await r.session.home.settled()
        let q = try r.query(), subject = TitleStillSubject.drive(q)
        let unrelated = TitleStillSubject.drive(try r.query("星环战记"))
        let unknown = await r.read(subject)
        #expect(unknown.isEmpty)
        let oldRequests = r.wire.count
        let service = r.session.stills
        let watch = Watch(service, subject), other = Watch(service, unrelated)
        let oldPoster = r.session.home.posters.lookupRevision(forKeys: [q.titleKey])
        _ = service.revision(of: subject)
        #expect(r.wire.count == oldRequests)
        var record = try await r.storeMatch(q)
        #expect(watch.count == 1)
        #expect(service.revision(of: subject) == watch.first + 1)
        #expect(other.count == 0)
        #expect(service.revision(of: unrelated) == other.first)
        #expect(r.session.home.posters.lookupRevision(forKeys: [q.titleKey]) == oldPoster)
        #expect(r.imageRequestCount == 0)

        // A real second SQL write that retains identical image identity is not a second change.
        let duplicate = Watch(service, subject)
        record.unitRole = "film"
        let stored = await r.lookup.persistKnownUnitRoles([record], policy: r.policy)
        #expect(stored)
        #expect(r.store.onlineMatch(forKey: q.titleKey, kind: q.cacheKind)?.unitRole == "film")
        #expect(duplicate.count == 0)
        #expect(service.revision(of: subject) == duplicate.first)
        let received = await r.read(subject)
        let still = try #require(received.compactMap { $0 }.last)
        #expect(still.source == .tmdb)
        #expect(still.pixelWidth == 1280 && still.pixelHeight == 720)
        #expect(r.imageRequestCount == 1)
        #expect(service.revision(of: subject) == duplicate.first)
    }

    @Test func completedUnknownStreamRegistersWithoutAnEarlierRevisionRead() async throws {
        let r = try Rig(); defer { r.finish() }
        await r.session.home.settled()
        let q = try r.query("雾港的回声"), subject = TitleStillSubject.drive(q)
        let unknown = await r.read(subject)
        #expect(unknown.isEmpty)
        _ = try await r.storeMatch(q)
        #expect(r.session.stills.revision(of: subject) == 1)
    }

    @Test func priorSidecarIsNotWokenByAnInferiorOnlineMatch() async throws {
        let r = try Rig(); defer { r.finish() }
        await r.session.home.settled()
        let folder = r.library.root.appendingPathComponent("volume", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let video = folder.appendingPathComponent("时轨之门.mkv")
        try Data([1]).write(to: video)
        try r.jpeg.write(to: folder.appendingPathComponent("时轨之门-fanart.jpg"))
        let entry = NetworkShareEntry(url: video, name: video.lastPathComponent, kind: .media, size: 1, modified: Date(timeIntervalSince1970: 100))
        r.browser.seedForSnapshot(selection: .volume(folder), path: [.init(title: "Drive", target: .folder(folder))], files: [entry])
        let q = try #require(r.browser.detailOutput(for: entry)?.query), subject = TitleStillSubject.drive(q)
        let before = await r.read(subject)
        #expect(before.compactMap { $0 }.last?.source == .sidecar)
        let watch = Watch(r.session.stills, subject)
        _ = try await r.storeMatch(q)
        #expect(watch.count == 0)
        #expect(r.session.stills.revision(of: subject) == watch.first)
        #expect(r.imageRequestCount == 0)
    }

    @Test func storedWhileViewPermissionIsOffDoesNotWakeOrGrantTheView() async throws {
        let r = try Rig(); defer { r.finish() }
        await r.session.home.settled()
        // Simulate distinct grants: an accepted writer stores a fact, but this page is not allowed to use it.
        r.prefs.value.onlinePosterMatching = false
        let q = try r.query(), subject = TitleStillSubject.drive(q)
        let watch = Watch(r.session.stills, subject)
        _ = try await r.storeMatch(q)
        #expect(watch.count == 0)
        #expect(r.session.stills.revision(of: subject) == watch.first)
        let unseen = await r.read(subject)
        #expect(unseen.compactMap { $0 }.isEmpty)
        #expect(r.imageRequestCount == 0)
    }

    @Test func ignoredLockedWriteAndNonSelectableUnitRowDoNotAnnounceAStill() async throws {
        let r = try Rig(); defer { r.finish() }
        await r.session.home.settled()
        let q = try r.query(), unit = try r.query("晴空物语", unit: SeriesUnitScope.unitKey(anchorKey: "晴空物语", season: 2))
        try r.store.lockMatch(key: q.titleKey, provider: "tmdb", providerID: "71")
        let locked = Watch(r.session.stills, .drive(q)), split = Watch(r.session.stills, .drive(unit))
        let records = [q, unit].map { query in
            OnlineMatchCacheRecord(titleKey: query.titleKey, kind: query.cacheKind, provider: "tmdb", providerID: "72",
                                   matchedTitle: query.title, backdropPath: "/unused.jpg", expiresAt: Date().addingTimeInterval(86400))
        }
        _ = await r.lookup.persistKnownUnitRoles(records, policy: r.policy)
        #expect(r.store.onlineMatch(forKey: q.titleKey, kind: q.cacheKind) == nil)
        #expect(r.store.onlineMatch(forKey: unit.titleKey, kind: unit.cacheKind)?.providerID == "72")
        let effectiveLock = await r.lookup.storedStillMatch(for: q, policy: r.policy)
        let effectiveUnit = await r.lookup.storedStillMatch(for: unit, policy: r.policy)
        #expect(effectiveLock?.1 == "71" && effectiveUnit == nil)
        #expect(locked.count == 0 && split.count == 0)
        #expect(r.session.stills.revision(of: .drive(q)) == locked.first)
        #expect(r.session.stills.revision(of: .drive(unit)) == split.first)
    }

    @Test func liveUnaskedSubjectWakesWhileAnEvictedReadIsNotResurrected() async throws {
        let r = try Rig(); defer { r.finish() }
        await r.session.home.settled()
        let service = r.session.stills
        let first = try r.query(), dropped = Watch(service, .drive(first))
        // Distinct split-folder keys exercise the production subject key and the 128-subject cap.
        for n in 1...129 { _ = service.revision(of: .drive(try r.query("星环战记", unit: SeriesUnitScope.unitKey(anchorKey: "星环战记", season: n)))) }
        let last = try r.query("晴空物语"), active = Watch(service, .drive(last))
        _ = try await r.storeMatch(first)
        #expect(dropped.count == 0)
        _ = try await r.storeMatch(last)
        #expect(active.count == 1)
        #expect(service.revision(of: .drive(last)) == active.first + 1)
        #expect(service.revision(of: .drive(first)) == dropped.first)
        #expect(r.imageRequestCount == 0)
    }

    @Test func storedDriveFrameWakesAndYieldsTheHigherRankedMatchStill() async throws {
        let r = try Rig(); defer { r.finish() }
        await r.session.home.settled()
        let q = try r.storedFrameSubject(), subject = TitleStillSubject.drive(q)
        let before = await r.read(subject)
        let old = try #require(before.compactMap { $0 }.last)
        #expect(old.source == .frame && old.pixelWidth == 480 && old.pixelHeight == 270)
        let watch = Watch(r.session.stills, subject)
        _ = try await r.storeMatch(q)
        #expect(watch.count == 1)
        #expect(r.session.stills.revision(of: subject) == watch.first + 1)
        let next = await r.read(subject)
        let still = try #require(next.compactMap { $0 }.last)
        #expect(still.source == .tmdb && still.pixelWidth == 1280 && still.pixelHeight == 720)
        #expect(r.imageRequestCount == 1)
    }

    @Test func frameWithUndecodableMatchPictureDoesNotWakeOnSameMatchAgain() async throws {
        let r = try Rig(); defer { r.finish() }
        await r.session.home.settled()
        let q = try r.storedFrameSubject(), subject = TitleStillSubject.drive(q)
        let before = await r.read(subject)
        #expect(before.compactMap { $0 }.last?.source == .frame)
        let service = r.session.stills
        let wake = Watch(service, subject)
        var record = try await r.storeMatch(q)
        #expect(wake.count == 1 && service.revision(of: subject) == wake.first + 1)
        // This is a real local decoder rejection of non-image bytes, not a fabricated status or exception.
        r.wire.update { $0.imageData = Data([0]) }
        let after = await r.read(subject)
        #expect(after.compactMap { $0 }.last?.source == .frame)
        #expect(r.imageRequestCount > 0)
        let duplicate = Watch(service, subject)
        record.unitRole = "film"
        let wrote = await r.lookup.persistKnownUnitRoles([record], policy: r.policy)
        #expect(wrote)
        #expect(r.store.onlineMatch(forKey: q.titleKey, kind: q.cacheKind)?.unitRole == "film")
        #expect(duplicate.count == 0 && service.revision(of: subject) == duplicate.first)
    }

    @Test func knownTMDBStillDoesNotWakeOnRepeatOrLossOfPathButAnotherMatchDoes() async throws {
        let r = try Rig(); defer { r.finish() }
        await r.session.home.settled()
        let q = try r.query(), subject = TitleStillSubject.drive(q)
        let service = r.session.stills
        var record = try await r.storeMatch(q)
        let before = await r.read(subject)
        #expect(before.compactMap { $0 }.last?.source == .tmdb)
        let prior = Watch(service, subject)
        record.unitRole = "film"
        let repeatWrite = await r.lookup.persistKnownUnitRoles([record], policy: r.policy)
        #expect(repeatWrite)
        #expect(prior.count == 0 && service.revision(of: subject) == prior.first)
        record.backdropPath = nil
        let poorerWrite = await r.lookup.persistKnownUnitRoles([record], policy: r.policy)
        #expect(poorerWrite)
        let poorer = await r.lookup.storedStillMatch(for: q, policy: r.policy)
        #expect(poorer?.1 == "71" && poorer?.2 == nil)
        #expect(prior.count == 0 && service.revision(of: subject) == prior.first)
        record.providerID = "72"; record.backdropPath = "/other-still.jpg"
        let newerWrite = await r.lookup.persistKnownUnitRoles([record], policy: r.policy)
        #expect(newerWrite)
        let current = await r.lookup.storedStillMatch(for: q, policy: r.policy)
        #expect(current?.1 == "72" && current?.2?.path == "/other-still.jpg")
        #expect(prior.count == 1 && service.revision(of: subject) == prior.first + 1)
        let next = await r.read(subject)
        #expect(next.compactMap { $0 }.last?.source == .tmdb)
        #expect(r.imageRequestCount == 2)
    }

    @Test func coldServerSelectionWakesOnlyItsTaggedItemAndDeliversByTheInstalledClient() async throws {
        let r = try Rig(cold: true); defer { r.finish() }
        await r.session.home.settled()
        let pic = r.jpeg
        DriveStubProtocol.install { req in
            if req.url?.path.hasSuffix("/Images/Backdrop/0") == true { return .init(body: pic, headers: ["Content-Type": "image/jpeg"]) }
            return .init(body: Data(#"{"Items":[],"TotalRecordCount":0,"StartIndex":0}"#.utf8), headers: ["Content-Type": "application/json"])
        }
        let service = r.session.stills
        let item = try r.item("movie01", tag: true), tagged = TitleStillSubject.server(r.server.id, item)
        let other = TitleStillSubject.server(UUID(), item)
        let bare = TitleStillSubject.server(r.server.id, try r.item("movie02", tag: false))
        let before = await r.read(tagged)
        #expect(before.isEmpty)
        let wanted = Watch(service, tagged), unrelated = Watch(service, other), tagless = Watch(service, bare)
        #expect(!r.session.hasDriveBrowserLoaded)
        #expect(DriveStubProtocol.requests.isEmpty)
        r.session.driveBrowser = r.browser
        r.browser.selectServer(r.server)
        #expect(wanted.count == 1)
        #expect(service.revision(of: tagged) == wanted.first + 1)
        #expect(unrelated.count == 0 && tagless.count == 0)
        #expect(service.revision(of: other) == unrelated.first && service.revision(of: bare) == tagless.first)
        #expect(!DriveStubProtocol.requests.contains { $0.url?.path.hasSuffix("/Images/Backdrop/0") == true })
        let received = await r.read(tagged)
        let still = try #require(received.compactMap { $0 }.last)
        #expect(still.source == .mediaServer && still.pixelWidth == 1280 && still.pixelHeight == 720)
        #expect(DriveStubProtocol.requests.filter { $0.url?.path.hasSuffix("/Images/Backdrop/0") == true }.count == 1)

        let known = Watch(service, tagged)
        r.browser.selectServer(r.server)
        #expect(known.count == 0 && service.revision(of: tagged) == known.first)
        r.browser.selection = nil
        let denied = await r.read(tagged)
        #expect(denied.compactMap { $0 }.isEmpty)
        #expect(known.count == 0 && service.revision(of: tagged) == known.first)
        #expect(DriveStubProtocol.requests.filter { $0.url?.path.hasSuffix("/Images/Backdrop/0") == true }.count == 1)

        // The last completed read is now unknown, unlike the redundant re-selection above.
        let rearmed = Watch(service, tagged)
        r.browser.selectServer(r.server)
        #expect(rearmed.count == 1)
        #expect(service.revision(of: tagged) == rearmed.first + 1)
        let back = await r.read(tagged)
        #expect(back.compactMap { $0 }.last?.source == .mediaServer)
    }
}
}
