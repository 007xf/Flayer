import AppKit
import Foundation
import Observation
import os
import Testing
@testable import Flayer

/// A real library under a unique temporary root, inert media, private notifications
/// and scripted providers. No helper, account, network fetch or player is needed.
@Suite("Cinema service integration")
@MainActor
struct CinemaServiceIntegrationTests {
    private let fm = FileManager.default
    private let marker = Data("cinema integration fixture".utf8)

    private func directory(_ parent: URL, _ name: String) throws -> URL {
        let url = parent.appendingPathComponent(name, isDirectory: true)
        try fm.createDirectory(at: url, withIntermediateDirectories: true)
        return url.resolvingSymlinksInPath()
    }

    private func scratch() throws -> URL {
        try directory(fm.temporaryDirectory, "FlayerCinema-" + UUID().uuidString)
    }

    @discardableResult
    private func video(_ folder: URL, _ name: String) throws -> URL {
        let file = folder.appendingPathComponent(name, isDirectory: false)
        try marker.write(to: file)
        return file
    }

    private final class Volumes: CinemaVolumeProbing, @unchecked Sendable {
        private let lock = NSLock()
        private var rows: [CinemaVolume] = []
        func mountedVolumes() -> [CinemaVolume] { lock.withLock { rows } }
        func set(_ volumes: [CinemaVolume]) { lock.withLock { rows = volumes } }
    }

    @Test func mediaLibraryInstallsCinemaBeforeOpeningAStoreOnFreshAndExistingV3Databases() throws {
        let root = try scratch()
        defer { try? fm.removeItem(at: root) }
        let file = try video(root, "Before.2020.mkv")
        let tables = ["cinema_source", "cinema_entry", "cinema_exclusion", "cinema_title_pref"]
        for legacy in [false, true] {
            let url = root.appendingPathComponent(legacy ? "old.sqlite" : "new.sqlite")
            if legacy {
                let db = try SQLiteDatabase(path: url.path)
                defer { db.close() }
                try db.execute(MediaLibrary.baseSchema)
                try db.execute(MediaLibrary.v2Schema)
                try db.execute(ArtworkSchema.statements)
                db.userVersion = 3
                try db.run("INSERT INTO media(path,title,resume_position) VALUES(?, 'Before', 37)", [.text(file.path)])
                try db.run("INSERT INTO favorites(media_id) VALUES(?)", [.integer(db.lastInsertRowID)])
                #expect(!db.tableExists("cinema_entry"))
            }
            for pass in 1...2 {
                let library = MediaLibrary(databaseURL: url, drives: RemoteDriveRegistry())
                defer { library.close() }
                let db = try #require(library.database)
                #expect(library.lastError == nil)
                #expect(db.userVersion == 3)
                for name in tables { #expect(db.tableExists(name)) }
                #expect(try db.scalarInt("SELECT count(*) FROM media") == (legacy ? 1 : 0))
                if legacy {
                    #expect(try db.scalarInt("SELECT resume_position FROM media JOIN favorites f ON media.id=f.media_id") == 37)
                }
                if pass == 1 {
                    try db.run("INSERT INTO cinema_exclusion(entry_id) VALUES('durable')")
                }
                #expect(try db.scalarInt("SELECT count(*) FROM cinema_exclusion WHERE entry_id='durable'") == 1)
                #expect(try db.query("PRAGMA foreign_key_check").isEmpty)
            }
        }
    }

    @Test func privateMonitorReplacesObserversRejectsInvalidEventsAndStops() throws {
        let root = try scratch()
        defer { try? fm.removeItem(at: root) }
        let center = NotificationCenter()
        let monitor = CinemaVolumeMonitor(notificationCenter: center)
        var oldEvents = 0
        var events: [CinemaVolumeMonitor.Event] = []
        monitor.start { _ in oldEvents += 1 }
        monitor.start { events.append($0) }
        center.post(name: NSWorkspace.didMountNotification, object: nil)
        center.post(name: NSWorkspace.didMountNotification, object: nil, userInfo: ["NSDevicePath": "relative"])
        let web = try #require(URL(string: "https://fixture.invalid/drive"))
        center.post(name: NSWorkspace.didMountNotification, object: nil, userInfo: [NSWorkspace.volumeURLUserInfoKey: web])
        center.post(name: NSWorkspace.didMountNotification, object: nil, userInfo: [NSWorkspace.volumeURLUserInfoKey: root])
        center.post(name: NSWorkspace.didUnmountNotification, object: nil, userInfo: ["NSDevicePath": root.path])
        monitor.stop()
        center.post(name: NSWorkspace.didMountNotification, object: nil, userInfo: [NSWorkspace.volumeURLUserInfoKey: root])
        #expect(oldEvents == 0)
        #expect(events == [.mounted(root.standardizedFileURL), .unmounted(root.standardizedFileURL)])
    }

    @Test func detailKeepsOnlyActiveEpisodeCopiesAndBridgesCollectionMembers() throws {
        let local = CinemaSource(id: "local", kind: .localFolder, name: "Local", path: "/fixture")
        let usb = CinemaSource(id: "usb", kind: .removableVolume, name: "Backup", path: "Films",
                               volumeUUID: "fictional", volumeName: "Drive", isOnline: false)
        let episode = CinemaEntry(id: "b", sourceID: local.id, title: "Harbor", season: 1, episode: 2,
                                  genres: ["28"], lastPlayedAt: Date(timeIntervalSince1970: 1_700_000_000),
                                  stableURL: URL(fileURLWithPath: "/fixture/two.mkv", isDirectory: false),
                                  duration: 120, resumePosition: 30, videoHeight: 1080, audioCodec: "aac")
        let backup = CinemaEntry(id: "a", sourceID: usb.id, title: "Harbor", season: 1, episode: 2, videoHeight: 720)
        let first = CinemaEntry(id: "c", sourceID: local.id, title: "Harbor", season: 1, episode: 1,
                                stableURL: URL(fileURLWithPath: "/fixture/one.mkv", isDirectory: false))
        let next = CinemaEntry(id: "d", sourceID: local.id, title: "Harbor", season: 2, episode: 1,
                               stableURL: URL(fileURLWithPath: "/fixture/three.mkv", isDirectory: false))
        let sources = [usb, local]
        let input = CinemaCatalogInput(sources: sources, entries: [next, backup, episode, first])
        let service = CinemaDetailService()
        let show = try #require(CinemaCatalogBuilder.build(input).continueWatching.first)
        let detail = service.detail(for: show, sources: sources)
        #expect(detail.episodes.map(\.id) == ["c", "b", "d"])
        #expect(detail.sourceCopies.map(\.id) == ["b", "a"])
        #expect(detail.sourceCopies.map(\.isPrimary) == [true, false])
        #expect(detail.sourceCopies.map(\.sourceName) == ["Local", "Backup"])
        let copiesAreLocal = detail.sourceCopies.allSatisfy { $0.isLocal }
        #expect(copiesAreLocal)
        #expect(detail.sourceCopies.first?.isAvailable == true)
        #expect(detail.sourceCopies.last?.availability == .offlineVolume(volumeName: "Drive"))
        #expect(detail.sourceCopies.first?.badges == ["1080p", "AAC"])
        #expect(detail.sourceCopies.last?.badges == ["720p"])
        #expect(detail.genreNames == [CinemaCategorizer.genreName("28")])
        #expect(detail.homeTitle?.resumeItem.url == episode.stableURL)
        #expect(detail.homeTitle?.resumeStartTime == 30)
        #expect(detail.vodDetail == nil && detail.creatorDetail == nil)

        let years: [Int] = [2017, 2010]
        let films = years.map { year in
            CinemaEntry(id: "p\(year)", sourceID: local.id, title: "Film \(year)", year: year, isFilm: true,
                        providerID: "tmdb:movie:\(year)", collectionIDs: ["5"], collectionNames: ["Saga"],
                        stableURL: URL(fileURLWithPath: "/fixture/\(year).mkv", isDirectory: false))
        }
        let grouped = CinemaCatalogBuilder.build(CinemaCatalogInput(sources: [local], entries: films))
        let saga = try #require(grouped.allTitles.first)
        let collection = service.detail(for: saga, sources: sources)
        #expect(collection.memberFilms.compactMap(\.year) == [2010, 2017])
        #expect(collection.homeTitle?.isCollection == true)
        #expect(collection.homeTitle?.memberFilms.map(\.title.displayTitle) == ["Film 2010", "Film 2017"])
        #expect(collection.sourceCopies.map(\.id) == ["p2010"])
    }

    // MARK: Poster streams and cancellation

    /// A non-cooperative fake lets the test deliver a cancelled result *after*
    /// its replacement started. Every early exit also releases outstanding calls.
    private final class Gate: @unchecked Sendable {
        private let lock = NSLock()
        private var count = 0
        private var ended = false
        private var pending: [Int: CheckedContinuation<Int, Never>] = [:]
        func wait() async -> Int {
            await withCheckedContinuation { continuation in
                let immediate = lock.withLock { () -> Int? in
                    count += 1
                    if ended { return count }
                    pending[count] = continuation
                    return nil
                }
                if let immediate { continuation.resume(returning: immediate) }
            }
        }
        func isWaiting(_ id: Int) -> Bool { lock.withLock { pending[id] != nil } }
        func release(_ id: Int) {
            let continuation = lock.withLock { pending.removeValue(forKey: id) }
            continuation?.resume(returning: id)
        }
        func finish() {
            let rest = lock.withLock {
                ended = true
                defer { pending.removeAll() }
                return pending
            }
            for (id, continuation) in rest { continuation.resume(returning: id) }
        }
    }

    private enum TestError: Error { case changeNotObserved }

    private func eventually(_ condition: @MainActor () -> Bool) async throws {
        try Task.checkCancellation()
        if await wait(until: condition) { return }
        try Task.checkCancellation()
        throw TestError.changeNotObserved
    }

    private func png() throws -> Data {
        let bitmap = try #require(NSBitmapImageRep(
            bitmapDataPlanes: nil, pixelsWide: 96, pixelsHigh: 144, bitsPerSample: 8, samplesPerPixel: 3,
            hasAlpha: false, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0
        ))
        let bytes = try #require(bitmap.bitmapData)
        for y in 0..<bitmap.pixelsHigh {
            for x in 0..<bitmap.pixelsWide {
                let start = y * bitmap.bytesPerRow + 3 * x
                bytes[start] = UInt8(2 * x)
                bytes[start + 1] = UInt8(y)
                bytes[start + 2] = 120
            }
        }
        return try #require(bitmap.representation(using: .png, properties: [:]))
    }

    private actor PosterBytes {
        private(set) var urls: [URL] = []
        private let image: Data
        init(_ image: Data) { self.image = image }
        func fetch(_ url: URL) -> Data {
            urls.append(url)
            if url.lastPathComponent == "large.png" { return image + Data(count: 8 * 1024 * 1024) }
            return image
        }
    }

    private func firstArt(_ service: CinemaArtworkService, _ title: CinemaTitle, backdrop: Bool = false) async -> HomeArt? {
        var iterator = service.updates(for: title, pixelWidth: 80, includeBackdrop: backdrop).makeAsyncIterator()
        return await iterator.next()
    }

    @Test func fakeRemoteArtIsGatedBoundedSizedCachedAndCleared() async throws {
        let root = try scratch()
        defer { try? fm.removeItem(at: root) }
        let dirs = ArtworkDirectories.beside(databaseURL: root.appendingPathComponent("art.sqlite"))
        let url = try #require(URL(string: "https://images.example.org/cover.png"))
        let source = PosterBytes(try png())
        let posters = FlayerPosterStore(artworkStore: nil, resolver: nil, isPassive: true)
        func art(passive: Bool, allowed: Bool) -> CinemaArtworkService {
            CinemaArtworkService(posters: posters, allowsOnlineEnrichment: { allowed }, isPassive: passive,
                                 artworkDirectories: dirs, remoteFetcher: { await source.fetch($0) })
        }
        let vod = CinemaVODSnapshot(titleKey: "art", title: "Harbor", isFilm: true, posterURL: url)
        let title = CinemaTitle(id: "art", title: vod.title, category: .movie, entries: [.vod(vod)], posterURL: url)
        let service = art(passive: false, allowed: true)
        #expect(service.start(for: title, pixelWidth: 80).showsPlaceholder)
        #expect(service.cachedHero(for: title, pixelWidth: 80) == nil)
        #expect(await firstArt(art(passive: true, allowed: true), title) == nil)
        #expect(await firstArt(art(passive: false, allowed: false), title) == nil)
        var unsafe = title
        for candidate in ["http://127.0.0.1/poster.png", "https://images.example.org/a.png?token=fixture"] {
            let unsafeURL: URL = try #require(URL(string: candidate))
            unsafe.posterURL = unsafeURL
            #expect(await firstArt(service, unsafe) == nil)
        }
        let denied = await source.urls
        #expect(denied.isEmpty)

        var oversized = title
        let large = url.deletingLastPathComponent().appendingPathComponent("large.png")
        oversized.posterURL = large
        #expect(await firstArt(service, oversized) == nil)
        #expect(service.start(for: oversized, pixelWidth: 80).showsPlaceholder)
        let initial = await firstArt(service, title, backdrop: true)
        let decoded = try #require(initial)
        #expect(decoded.source == .online && decoded.image != nil && decoded.backdrop != nil)
        let warm = service.start(for: title, pixelWidth: 80)
        #expect(!warm.showsPlaceholder && !warm.transitions)
        #expect(service.start(for: title, pixelWidth: 120).showsPlaceholder)
        #expect(service.cachedHero(for: title, pixelWidth: 80)?.backdrop != nil)
        let cached = await firstArt(service, title)
        #expect(cached?.image === decoded.image)
        let requests = await source.urls
        #expect(requests == [large, url])
        service.clearRemoteCache()
        #expect(service.start(for: title, pixelWidth: 80).showsPlaceholder)
        #expect(service.cachedHero(for: title, pixelWidth: 80) == nil)
    }

    @Test func cacheClearDiscardsInFlightImageEvenIfFetcherIgnoresCancellation() async throws {
        let root = try scratch()
        defer { try? fm.removeItem(at: root) }
        let dirs = ArtworkDirectories.beside(databaseURL: root.appendingPathComponent("art.sqlite"))
        let bytes = try png()
        let gate = Gate()
        defer { gate.finish() }
        let url = try #require(URL(string: "https://images.example.org/late.png"))
        let title = CinemaTitle(id: "late", title: "Late", category: .movie, entries: [], posterURL: url)
        let posters = FlayerPosterStore(artworkStore: nil, resolver: nil, isPassive: true)
        let service = CinemaArtworkService(posters: posters, allowsOnlineEnrichment: { true }, isPassive: false,
                                           artworkDirectories: dirs, remoteFetcher: { _ in _ = await gate.wait(); return bytes })
        let task = Task { await firstArt(service, title) }
        try await eventually { gate.isWaiting(1) }
        service.clearRemoteCache()
        gate.release(1)
        let cancelled = await task.value
        #expect(cancelled == nil)
        #expect(service.start(for: title, pixelWidth: 80).showsPlaceholder)
    }

    @Test func offlineVolumeReadsOnlyTheAlreadyCachedPosterAndHomeUsesSeededArt() async throws {
        let root = try scratch()
        defer { try? fm.removeItem(at: root) }
        let library = MediaLibrary(databaseURL: root.appendingPathComponent("art.sqlite"), drives: RemoteDriveRegistry())
        defer { library.close() }
        let folder = library.artworkDirectories.userImages
        try fm.createDirectory(at: folder, withIntermediateDirectories: true)
        let poster = folder.appendingPathComponent("cached.png")
        let bytes = try png()
        try bytes.write(to: poster)
        let source = PosterBytes(bytes)
        let posters = FlayerPosterStore(artworkStore: library.artworkStore, resolver: nil, isPassive: true)
        let service = CinemaArtworkService(posters: posters, allowsOnlineEnrichment: { false }, isPassive: true,
                                           artworkDirectories: library.artworkDirectories, remoteFetcher: { await source.fetch($0) })
        var entry = CinemaEntry(id: "usb", title: "Harbor", isFilm: true)
        entry.availability = .offlineVolume(volumeName: "Unplugged")
        var title = CinemaTitle(id: "usb", title: "Harbor", category: .movie, entries: [entry], posterURL: poster)
        #expect(title.asHomeTitle() == nil)
        let fromDisk = await firstArt(service, title, backdrop: true)
        let update = try #require(fromDisk)
        #expect(update.source == .user && update.backdrop != nil)
        #expect(!service.start(for: title, pixelWidth: 80).showsPlaceholder)
        #expect(service.cachedHero(for: title, pixelWidth: 80)?.backdrop != nil)
        let outside = root.appendingPathComponent("outside.png")
        try bytes.write(to: outside)
        let alias = folder.appendingPathComponent("alias.png")
        try fm.createSymbolicLink(at: alias, withDestinationURL: outside)
        for file in [outside, alias] {
            var denied = title
            denied.posterURL = file
            #expect(await firstArt(service, denied) == nil)
        }
        let fetched = await source.urls
        #expect(fetched.isEmpty)
        entry.isAvailable = true
        entry.stableURL = try video(root, "Harbor.mkv")
        title.entries = [entry]
        let home = try #require(title.asHomeTitle())
        let image = try #require(update.image)
        posters.seed(image, forKey: home.key)
        let warm = service.start(for: title, pixelWidth: 80)
        #expect(warm.art.image === image)
        let passive = await firstArt(service, title)
        #expect(passive?.source == .generated)
        let active = CinemaArtworkService(posters: posters, allowsOnlineEnrichment: { true }, isPassive: false,
                                          artworkDirectories: library.artworkDirectories, remoteFetcher: { _ in nil })
        let seeded = await firstArt(active, title, backdrop: true)
        #expect(seeded?.source == .generated && seeded?.backdrop != nil)
        #expect(service.cachedHero(for: title, pixelWidth: 80)?.image === image)
        #expect(posters.pipelinesStarted == 0)
    }

    @Test func placeholdersAreDeterministicForEveryCategoryWithoutArtwork() {
        let symbols: [CinemaMediaCategory: String] = [
            .movie: "film", .series: "tv", .anime: "sparkles.tv", .collection: "square.stack.3d.up",
            .documentary: "globe", .creatorVideo: "play.rectangle.on.rectangle", .other: "video"
        ]
        for kind in CinemaMediaCategory.allCases {
            let title = CinemaTitle(id: kind.rawValue, title: "  harbor", year: 2021, category: kind, entries: [])
            let first = CinemaArtworkService.placeholder(for: title)
            #expect(CinemaArtworkService.placeholder(for: title) == first)
            #expect(first.monogram == "H" && first.subtitle == "2021")
            #expect(first.symbolName == symbols[kind] && (0..<6).contains(first.paletteIndex))
        }
        let empty = CinemaTitle(id: "blank", title: " ", category: .other, entries: [])
        #expect(CinemaArtworkService.placeholder(for: empty).monogram == "F")
    }

    // MARK: Service, live library and user-facing state

    @MainActor private final class Actions {
        var opened: [FlayerOpenRequest] = []
        var vod: [(CinemaVODSnapshot, Int?, Bool)] = []
        var creator: [(CinemaCreatorSnapshot, Bool)] = []
        var urls: [URL] {
            opened.compactMap { request in
                if case .url(let url) = request.source { return url }
                return nil
            }
        }
    }

    @MainActor private struct Rig {
        let library: MediaLibrary
        let db: SQLiteDatabase
        let store: CinemaStore
        let preferences: FlayerPreferencesStore
        let queue: PlaylistStore
        let service: CinemaService
        let drives = RemoteDriveRegistry()
        let volumes = Volumes()
        let center = NotificationCenter()
        let actions = Actions()

        init(_ root: URL, mountedShares: [URL] = []) throws {
            let url = root.appendingPathComponent("test.sqlite")
            let library = MediaLibrary(databaseURL: url, drives: drives)
            self.library = library
            db = try #require(library.database)
            let resolver = CinemaVolumeResolver(probe: volumes)
            store = try CinemaStore(path: url.path, volumeResolver: resolver, artworkDirectories: library.artworkDirectories)
            preferences = FlayerPreferencesStore(fileURL: root.appendingPathComponent("prefs.json"),
                                                 mediaServerTokens: MemoryMediaServerTokenStore())
            preferences.value.onlinePosterMatching = false
            queue = PlaylistStore(fileURL: root.appendingPathComponent("queue.json"), preferences: nil, persistHistory: false)
            let posters = FlayerPosterStore(artworkStore: nil, resolver: nil, isPassive: true)
            let art = CinemaArtworkService(posters: posters, allowsOnlineEnrichment: { false }, isPassive: true,
                                           artworkDirectories: library.artworkDirectories, remoteFetcher: { _ in nil })
            service = CinemaService(
                library: library, store: store, volumeResolver: resolver,
                volumeMonitor: CinemaVolumeMonitor(notificationCenter: center), artwork: art,
                preferencesProvider: { [preferences] in preferences }, drivesProvider: { [drives] in drives },
                mountedSharesProvider: { mountedShares }, playlistProvider: { [queue] in queue },
                opener: { [actions] in actions.opened.append($0) },
                playVod: { [actions] in actions.vod.append(($0, $1, $2)); return true },
                playCreator: { [actions] in actions.creator.append(($0, $1)); return true }
            )
        }

        func home() -> FlayerHomeService {
            FlayerHomeService(library: library, preferences: preferences, online: nil,
                              builder: HomeModelBuilder(fileExists: { _ in false }, acceptsRemote: { _ in false }),
                              drives: drives, isPassive: true)
        }

        func close() {
            service.stop()
            library.close()
        }
    }

    @Test func localManualAndScannedEntriesHaveDistinctRemovalAndRestoreSemantics() async throws {
        let root = try scratch()
        defer { try? fm.removeItem(at: root) }
        let rig = try Rig(root)
        defer { rig.close() }
        let folder = try directory(root, "Local")
        let film = try video(folder, "Lagoon.2021.mkv")
        let other = try video(folder, "Valley.2018.mp4")
        // Register the synthetic local root explicitly: never consult the host's mount table.
        let local = CinemaSource(kind: .localFolder, name: "Local", path: folder.path)
        try rig.store.upsertSource(local)
        let service = rig.service
        await service.refresh().value
        let manual = try await service.addLocalFile(film)
        #expect(manual.sourceID == local.id)
        #expect(service.snapshot.allTitles.count == 1)
        #expect(try rig.db.scalarInt("SELECT manual FROM cinema_entry") == 1)
        try await service.removeEntry(id: manual.id)
        #expect(try rig.db.scalarInt("SELECT count(*) FROM cinema_entry") == 0)
        await service.scanAllSources()
        #expect(service.snapshot.allTitles.first?.primaryEntry?.stableURL == other)
        #expect(service.excludedEntries.map(\.id) == [manual.id])
        try await service.restoreExcluded(entryID: manual.id)
        #expect(service.snapshot.allTitles.count == 2)
        let original = try #require(service.snapshot.allTitles.first { $0.primaryEntryID == manual.id })
        service.openDetail(for: original)
        let detail = service.detailService.makeHomeDetailModel(for: original, homeService: rig.home())
        #expect(detail != nil)
        #expect(service.selectedDetail?.homeTitle?.resumeItem.url == film)
        try await service.toggleMyList(for: original)
        try await service.setCustomCategory(.documentary, for: original)
        try await service.setCustomTags(["Research"], for: original)
        let updated = try #require(service.selectedTitle)
        #expect(updated.isPinned && updated.category == .documentary && updated.tags == ["Research"])
        #expect(service.selectedDetail?.title == updated)
        #expect(service.shelves.first { $0.kind == .myList }?.titles.map(\.id) == [updated.id])
        #expect(!service.shelves.contains { $0.id == "source:" + local.id })
        rig.preferences.value.cinema.showSourceShelves = true
        await service.refresh().value
        #expect(service.shelves.first { $0.id == "source:" + local.id }?.titles.count == 2)
        service.filter = CinemaFilter(category: .documentary, query: "research", sortOrder: .title)
        service.myListOnly = true
        service.unwatchedOnly = true
        service.sourceFilterID = local.id
        #expect(service.filteredTitles.map(\.id) == [updated.id])
        service.sourceFilterID = "unrelated"
        #expect(service.filteredTitles.isEmpty)
        service.resetFilters()
        #expect(service.filteredTitles == service.snapshot.allTitles)
        service.displayMode = .posterWall
        #expect(rig.preferences.value.cinema.defaultDisplayMode == "posterWall")
        try await service.removeFromCinema(title: updated)
        #expect(service.selectedTitle == nil && service.selectedDetail == nil)
        await service.scanSource(id: local.id)
        #expect(service.snapshot.allTitles.count == 1 && service.excludedEntries.map(\.id) == [manual.id])
        try await service.restoreAllExcluded()
        #expect(service.snapshot.allTitles.first { $0.id == updated.id }?.isPinned == true)
        service.sourceFilterID = local.id
        try await service.removeSource(id: local.id)
        #expect(service.sourceFilterID == nil && service.isEmpty && service.excludedEntries.isEmpty)
        #expect(try Data(contentsOf: film) == marker)
        #expect(try Data(contentsOf: other) == marker)
    }

    @Test func notificationRemapsUSBByUUIDRetainsSelectionAndNeverOpensStalePath() async throws {
        let root = try scratch()
        defer { try? fm.removeItem(at: root) }
        let rig = try Rig(root)
        defer { rig.close() }
        let mounted = try directory(root, "Original")
        let folder = try directory(mounted, "Films")
        let file = try video(folder, "Harbor.2019.mkv")
        let uuid = UUID().uuidString
        rig.volumes.set([CinemaVolume(uuid: uuid, name: "Original", root: mounted)])
        let service = rig.service
        let source = try await service.addLocalOrUSBFolder(folder, customName: "Archive")
        #expect(source.kind == .removableVolume && source.path == "Films" && source.volumeUUID == uuid)
        #expect(source.name == "Archive")
        let title = try #require(service.snapshot.allTitles.first)
        try await service.setInMyList(true, for: title)
        service.openDetail(for: title)
        service.start()
        service.start()
        try await eventually { !service.isLoading && service.selectedTitle?.isPinned == true }
        rig.volumes.set([])
        rig.center.post(name: NSWorkspace.didUnmountNotification, object: nil,
                        userInfo: [NSWorkspace.volumeURLUserInfoKey: mounted])
        try await eventually { service.sources.first?.isOnline == false }
        let offline = try #require(service.selectedTitle)
        #expect(offline.availability == .offlineVolume(volumeName: "Original"))
        #expect(offline.isPinned && offline.id == title.id)
        #expect(service.selectedDetail?.homeTitle == nil && service.heroCandidates.isEmpty)
        #expect(service.detailService.makeHomeDetailModel(for: offline, homeService: rig.home()) == nil)
        let opened = await service.play(title)
        #expect(!opened && rig.actions.opened.isEmpty && service.lastError != nil)
        let renamed = root.appendingPathComponent("Renamed", isDirectory: true)
        try fm.moveItem(at: mounted, to: renamed)
        rig.volumes.set([CinemaVolume(uuid: uuid, name: "Renamed", root: renamed)])
        rig.center.post(name: NSWorkspace.didMountNotification, object: nil,
                        userInfo: [NSWorkspace.volumeURLUserInfoKey: renamed])
        let target = renamed.appendingPathComponent("Films").appendingPathComponent(file.lastPathComponent)
        try await eventually { service.selectedDetail?.homeTitle?.resumeItem.url == target }
        let live = try #require(service.selectedTitle)
        #expect(live.primaryEntryID == title.primaryEntryID && live.isPinned)
        let played = await service.play(live)
        #expect(played && rig.actions.urls == [target])
        service.stop()
        rig.volumes.set([])
        rig.center.post(name: NSWorkspace.didUnmountNotification, object: nil,
                        userInfo: [NSWorkspace.volumeURLUserInfoKey: renamed])
        #expect(!service.isLoading && service.sources.first?.isOnline == true)
        rig.preferences.value.cinema.showOfflineVolumeTitles = false
        await service.refresh().value
        #expect(service.sources.count == 1 && service.snapshot.allTitles.isEmpty)
        #expect(service.selectedTitle == nil && service.shelves.isEmpty && service.filteredTitles.isEmpty)
        #expect(try Data(contentsOf: target) == marker)
    }

    @Test func episodePlaybackQueueHistoryGateAndLiveClearShareOneLibrary() async throws {
        let root = try scratch()
        defer { try? fm.removeItem(at: root) }
        let rig = try Rig(root)
        defer { rig.close() }
        let folder = try directory(root, "Series")
        let first = try video(folder, "Harbor.S01E01.mkv")
        let second = try video(folder, "Harbor.S01E02.mkv")
        let service = rig.service
        let source = CinemaSource(kind: .localFolder, name: "Series", path: folder.path)
        try rig.store.upsertSource(source)
        try rig.db.run("""
            INSERT INTO media(path,title,duration,resume_position,last_played,play_count)
            VALUES(?, 'Harbor', 180, 45, 1700000000, 1)
            """, [.text(second.path)])
        await service.scanAllSources()
        let show = try #require(service.continueWatching.first)
        #expect(show.watchProgress == 0.25 && show.primaryEntry?.episode == 2)
        let resumed = await service.play(show)
        #expect(resumed && rig.actions.urls == [second])
        #expect(rig.actions.opened.last?.startTime == 45)
        #expect(rig.queue.items.map(\.url) == [first, second] && rig.queue.currentIndex == 1)
        let entry = try #require(show.entries.first { $0.episode == 1 })
        let restarted = await service.playEntry(entry, in: show, fromStart: true)
        #expect(restarted && rig.actions.urls.last == first && rig.queue.currentIndex == 0)
        #expect(rig.actions.opened.last?.startTime == 0)
        rig.preferences.value.resumePlayback = false
        let noResume = await service.play(show)
        #expect(noResume && rig.actions.opened.last?.startTime == 0)
        rig.preferences.value.resumePlayback = true
        rig.preferences.value.persistHistory = false
        await service.refresh().value
        #expect(service.continueWatching.isEmpty)
        #expect(service.snapshot.allTitles.first?.lastPlayedAt == nil)
        let privatePlay = await service.play(show)
        #expect(privatePlay && rig.actions.opened.last?.startTime == 0)
        let refused = await service.markWatched(show, watched: true)
        #expect(!refused && service.lastError != nil)
        #expect(try rig.db.scalarInt("SELECT resume_position FROM media") == 45)
        rig.preferences.value.persistHistory = true
        await service.refresh().value
        let marked = await service.markWatched(show, watched: true)
        #expect(marked)
        #expect(try rig.db.scalarInt("SELECT count(*) FROM media WHERE watched = 1 AND resume_position = 0") == 2)
        #expect(service.continueWatching.isEmpty && service.snapshot.allTitles.first?.watchProgress == 1)
        service.unwatchedOnly = true
        #expect(service.filteredTitles.isEmpty)
        try await service.setInMyList(true, for: show)
        service.start()
        try await eventually { !service.isLoading }
        #expect(rig.library.clearHistory().didCommit)
        // No explicit refresh: the library's watchStateChanges stream must drive this update.
        try await eventually { service.filteredTitles.first?.id == show.id }
        let cleared = try #require(service.filteredTitles.first)
        #expect(cleared.isPinned && cleared.watchProgress == nil && cleared.lastPlayedAt == nil)
        #expect(cleared.entries.allSatisfy { !$0.watched && $0.resumePosition == 0 })
    }

    // MARK: All drive adapters run against the same private registry

    private struct Drive: RemoteDriveProvider {
        let kind: CinemaSourceKind
        let id: String
        let rootFolder: RemoteDriveFolder
        let cloud: CloudDriveAddress?
        let gate: Gate?
        var displayName: String { kind.rawValue }

        init(_ kind: CinemaSourceKind, gate: Gate? = nil) throws {
            self.kind = kind
            self.gate = gate
            if kind == .googleDrive || kind == .oneDrive {
                let address = CloudDriveAddress(service: kind == .googleDrive ? .googleDrive : .oneDrive,
                                                accountKey: String(repeating: "a", count: 32))
                cloud = address
                id = address.driveID
                rootFolder = address.rootFolder
            } else {
                cloud = nil
                id = kind == .quarkFS ? "quarkfs" : "test-dav"
                let url = try #require(URL(string: "https://\(kind.rawValue.lowercased()).invalid/files/"))
                rootFolder = RemoteDriveFolder(url: url)
            }
        }

        func ownership(of url: URL) -> Int? {
            CinemaPath.contains(url, in: rootFolder.url, kind: kind) ? 1 : nil
        }

        func row(_ name: String) -> NetworkShareEntry {
            let url = cloud?.url(itemID: name, name: name) ?? rootFolder.url.appendingPathComponent(name)
            return NetworkShareEntry(url: url, name: name, kind: .media, size: nil, modified: nil, itemID: name)
        }

        func listIfReady(_ folder: RemoteDriveFolder) async -> [NetworkShareEntry]? {
            guard folder == rootFolder else { return nil }
            if let gate {
                let call = await gate.wait()
                return [row("Generation\(call).2020.mkv")]
            }
            return [row("Listed.2020.mkv")]
        }

        func list(_ folder: RemoteDriveFolder) async throws -> [NetworkShareEntry] {
            Issue.record("Cinema must only use passive listings")
            throw CinemaError.invalidSource
        }

        func playbackSource(for entry: NetworkShareEntry) async throws -> MediaSource {
            Issue.record("A cinema intent must hand the stable URL to the opener")
            throw CinemaError.invalidEntry
        }

        func downloadSubtitle(_ entry: NetworkShareEntry) async throws -> URL {
            Issue.record("Cinema must not download subtitles")
            throw CinemaError.invalidEntry
        }
    }

    @Test func allRemoteFamiliesUseStableIdentitiesAndRecheckOwnershipAtPlay() async throws {
        let root = try scratch()
        defer { try? fm.removeItem(at: root) }
        let rig = try Rig(root)
        defer { rig.close() }
        let service = rig.service
        let kinds: [CinemaSourceKind] = [.webDAV, .quarkFS, .oneDrive, .googleDrive]
        for kind in kinds {
            let drive = try Drive(kind)
            rig.drives.setProviders([drive], for: .webDAV)
            service.refreshConnectableDrives()
            #expect(service.connectableDrives.map(\.kind) == [kind])
            #expect(service.connectableDrives.first?.isAlreadyAdded == false)
            let source = try await service.addRemoteDriveSource(driveID: drive.id, kind: kind)
            #expect(source.shareID == drive.id && source.path == drive.rootFolder.url.absoluteString)
            #expect(service.connectableDrives.first?.isAlreadyAdded == true)
            #expect(service.lastError == nil && !service.isScanning)
            let title = try #require(service.snapshot.allTitles.first)
            let listed = drive.row("Listed.2020.mkv")
            #expect(title.primaryEntry?.stableURL == listed.url)
            let detail = service.detailService.detail(for: title, sources: service.sources)
            #expect(detail.sourceCopies.first?.sourceKind == kind && detail.sourceCopies.first?.isLocal == false)
            let manual = drive.row("Manual.2019.mp4")
            let added = try await service.addRemoteFile(driveID: drive.id, kind: kind, entry: manual)
            #expect(added.stableURL == manual.url && added.sourceID == source.id)
            await service.scanSource(id: source.id)
            #expect(service.snapshot.allTitles.count == 2)
            try await service.removeEntry(id: added.id)
            #expect(service.snapshot.allTitles.map(\.id) == [title.id])
            let opened = await service.play(title)
            #expect(opened && rig.actions.urls.last == listed.url)
            let count = rig.actions.opened.count
            rig.drives.removeProviders(for: .webDAV)
            let stale = await service.play(title)
            #expect(!stale && rig.actions.opened.count == count)
            await #expect(throws: CinemaError.sourceUnavailable) {
                _ = try await service.addRemoteFile(driveID: drive.id, kind: kind, entry: manual)
            }
            try await service.removeSource(id: source.id)
            #expect(service.isEmpty && service.connectableDrives.isEmpty)
        }
    }

    private struct DelayedListing: CinemaRemoteListing {
        let gate: Gate
        let drive: Drive
        let unavailable: Bool

        func listForScan(_ folder: RemoteDriveFolder, source: CinemaSource, options: RemoteDriveScanOptions) async throws -> RemoteDriveScanListing {
            _ = await gate.wait()
            if unavailable { throw CinemaError.sourceUnavailable }
            return RemoteDriveScanListing(entries: [drive.row("时轨之门.mkv")])
        }
    }

    @Test func lateScanSuccessAndFailureCannotOverwriteAnotherConnectionsListing() async throws {
        for unavailable in [false, true] {
            let root = try scratch()
            defer { try? fm.removeItem(at: root) }
            let rig = try Rig(root)
            defer { rig.close() }
            let gate = Gate()
            defer { gate.finish() }
            let drive = try Drive(.webDAV)
            rig.drives.setProviders([drive], for: .webDAV)
            let source = try await rig.service.addRemoteDriveSource(driveID: drive.id, kind: .webDAV, scanImmediately: false)
            let listing = DelayedListing(gate: gate, drive: drive, unavailable: unavailable)
            let service = CinemaService(
                library: rig.library, store: rig.store, scanner: CinemaScanner(remoteListing: listing),
                volumeMonitor: CinemaVolumeMonitor(notificationCenter: rig.center), artwork: rig.service.artwork,
                preferencesProvider: { rig.preferences }, drivesProvider: { rig.drives }, mountedSharesProvider: { [] }
            )
            defer { service.stop() }
            let late = Task { await service.scanSource(id: source.id) }
            try await eventually { gate.isWaiting(1) }
            let peer = try CinemaStore(database: rig.db, volumeResolver: CinemaVolumeResolver(probe: rig.volumes))
            let url = drive.row("星环战记.mkv").url
            let winner = CinemaEntry(id: "new", sourceID: source.id, relativePath: "星环战记.mkv",
                                     title: "星环战记", stableURL: url)
            try peer.commit(CinemaScanResult(entries: [winner], missedPaths: []), for: source)
            let committed = try peer.sources()
            gate.release(1)
            await late.value
            #expect(try rig.store.sources() == committed)
            #expect(try rig.store.loadCatalog(persistHistory: false).entries.map(\.id) == [winner.id])
            #expect(!service.isScanning)
        }
    }

    private func requireFirstRequest(_ gate: Gate) async throws {
        let deadline = ContinuousClock.now.advanced(by: .seconds(5))
        while !gate.isWaiting(1), ContinuousClock.now < deadline {
            try Task.checkCancellation()
            await Task.yield()
        }
        try #require(gate.isWaiting(1))
    }

    @Test func lateFirstScanCannotPublishIntoAReregisteredCinemaSource() async throws {
        for unavailable in [false, true] {
            let root = try scratch()
            defer { try? fm.removeItem(at: root) }
            let rig = try Rig(root)
            defer { rig.close() }
            let gate = Gate()
            defer { gate.finish() }
            let drive = try Drive(.webDAV)
            rig.drives.setProviders([drive], for: .webDAV)
            let source = try await rig.service.addRemoteDriveSource(driveID: drive.id, kind: .webDAV, scanImmediately: false)
            // The other writer has its own SQLite connection and cannot cancel this service's task.
            let peer = try CinemaStore(database: rig.db, volumeResolver: CinemaVolumeResolver(probe: rig.volumes))
            let listing = DelayedListing(gate: gate, drive: drive, unavailable: unavailable)
            let service = CinemaService(
                library: rig.library, store: peer, scanner: CinemaScanner(remoteListing: listing),
                volumeMonitor: CinemaVolumeMonitor(notificationCenter: rig.center), artwork: rig.service.artwork,
                preferencesProvider: { rig.preferences }, drivesProvider: { rig.drives }, mountedSharesProvider: { [] }
            )
            defer { service.stop() }
            let pending = Task { await service.scanSource(id: source.id) }
            try await requireFirstRequest(gate)
            try await rig.service.removeSource(id: source.id)
            let replacement = try await rig.service.addRemoteDriveSource(driveID: drive.id, kind: .webDAV, scanImmediately: false)
            try #require(replacement.id == source.id)
            let registered = try rig.store.sources()
            try #require(registered.count == 1 && registered.first?.lastScannedAt == nil && registered.first?.isOnline == true)
            gate.release(1)
            await pending.value
            #expect(try rig.store.sources() == registered)
            #expect(try peer.loadCatalog(persistHistory: false).entries.isEmpty)
            #expect(service.scanSummaries[replacement.id]?.lastError == nil)
            #expect(service.lastError == nil && !service.isScanning)
        }
    }

    @Test func cinemaMetadataEditKeepsTheCurrentFirstScan() async throws {
        let root = try scratch()
        defer { try? fm.removeItem(at: root) }
        let rig = try Rig(root)
        defer { rig.close() }
        let drive = try Drive(.webDAV)
        rig.drives.setProviders([drive], for: .webDAV)
        let source = try await rig.service.addRemoteDriveSource(driveID: drive.id, kind: .webDAV, scanImmediately: false)
        let peer = try CinemaStore(database: rig.db, volumeResolver: CinemaVolumeResolver(probe: rig.volumes))
        let snapshot = try peer.scanSnapshot(for: source)
        _ = try await rig.service.addRemoteDriveSource(driveID: drive.id, kind: .webDAV,
                                                        name: "晴空物语", scanImmediately: false)
        let file = drive.row("星环战记.mkv")
        let entry = CinemaEntry(id: "new", sourceID: source.id, relativePath: file.name, title: "星环战记", stableURL: file.url)
        try peer.commit(CinemaScanResult(entries: [entry], missedPaths: []), for: snapshot, requiringUnchangedScan: true)
        let stored = try #require(try rig.store.sources().first)
        #expect(stored.name == "晴空物语" && stored.lastScannedAt != nil)
        #expect(try rig.store.loadCatalog(persistHistory: false).entries.map(\.id) == [entry.id])
    }

    @Test func firstScanOfAnOlderCinemaPayloadStillCommitsWithoutMigration() async throws {
        let root = try scratch()
        defer { try? fm.removeItem(at: root) }
        let rig = try Rig(root)
        defer { rig.close() }
        let drive = try Drive(.webDAV)
        rig.drives.setProviders([drive], for: .webDAV)
        let first = try await rig.service.addRemoteDriveSource(driveID: drive.id, kind: .webDAV, scanImmediately: false)
        let legacy = try JSONSerialization.data(withJSONObject: [
            "id": first.id, "kind": first.kind.rawValue, "path": first.path, "name": "时轨之门",
            "shareID": drive.id, "isOnline": true
        ])
        try rig.db.run("UPDATE cinema_source SET payload=? WHERE id=?", [.blob(legacy), .text(first.id)])
        let source = try #require(try rig.store.sources().first)
        try #require(source.registrationID == nil && source.lastScannedAt == nil)
        _ = try await rig.service.addRemoteDriveSource(driveID: drive.id, kind: .webDAV,
                                                        name: "晴空物语", scanImmediately: false)
        await rig.service.scanSource(id: source.id)
        let scanned = try #require(try rig.store.sources().first)
        #expect(scanned.name == "晴空物语" && scanned.registrationID == nil && scanned.lastScannedAt != nil)
        #expect(try rig.store.loadCatalog(persistHistory: false).entries.count == 1)
    }

    @Test func cinemaDisplayAndAutoRefreshDoNotReloadTheOpenCatalog() async throws {
        let root = try scratch()
        defer { try? fm.removeItem(at: root) }
        let rig = try Rig(root)
        defer { rig.close() }
        let service = rig.service
        service.start()
        try await eventually { !service.isLoading }
        func insertMarker(_ name: String) throws -> CinemaSource {
            try rig.store.upsertSource(CinemaSource(kind: .localFolder, name: name, path: try directory(root, name).path))
        }
        let first = try insertMarker("first")
        // Bind to the actual refresh call's synchronous loading flag, not a sleep-based DB assertion.
        let refreshed = ChangeFlag()
        withObservationTracking { _ = service.isLoading } onChange: { refreshed.mark() }
        rig.preferences.value.cinema.autoRefreshOnOpen = true
        rig.preferences.value.cinema.defaultDisplayMode = "posterWall"
        try await eventually { service.displayMode == .posterWall }
        #expect(!refreshed.value && service.sources.isEmpty && !service.isScanning)
        service.displayMode = .shelves
        #expect(rig.preferences.value.cinema.defaultDisplayMode == "shelves")

        // Every snapshot-relevant setting must still fetch actual, previously invisible SQLite rows.
        rig.preferences.value.cinema.showSourceShelves.toggle()
        try await eventually { service.sources.contains { $0.id == first.id } }
        #expect(refreshed.value)
        for (index, mutate) in ([
            { rig.preferences.value.cinema.showOfflineVolumeTitles.toggle() },
            { rig.preferences.value.cinema.preferLocalSourceOverRemote.toggle() },
            { rig.preferences.value.persistHistory.toggle() }
        ] as [@MainActor () -> Void]).enumerated() {
            let source = try insertMarker("next-\(index)")
            mutate()
            try await eventually { service.sources.contains { $0.id == source.id } }
        }
    }

    private struct ChildGateListing: CinemaRemoteListing {
        let gate: Gate
        let drive: Drive

        func listForScan(_ folder: RemoteDriveFolder, source: CinemaSource, options: RemoteDriveScanOptions) async throws -> RemoteDriveScanListing {
            if folder == drive.rootFolder {
                let child = NetworkShareEntry(url: folder.url.appendingPathComponent("Sub", isDirectory: true),
                                              name: "Sub", kind: .folder, size: nil, modified: nil)
                let video = drive.row("Found.2020.mkv")
                return RemoteDriveScanListing(entries: [child, video, video]) // Only unique accepted videos count.
            }
            _ = await gate.wait()
            return RemoteDriveScanListing(entries: [])
        }
    }

    @Test func partialScanProgressIsVisibleAndCancelClearsItBeforeAProviderReturns() async throws {
        let root = try scratch()
        defer { try? fm.removeItem(at: root) }
        let rig = try Rig(root)
        defer { rig.close() }
        let gate = Gate()
        defer { gate.finish() }
        let drive = try Drive(.webDAV)
        rig.drives.setProviders([drive], for: .webDAV)
        let source = try await rig.service.addRemoteDriveSource(driveID: drive.id, kind: .webDAV, scanImmediately: false)
        let service = CinemaService(
            library: rig.library, store: rig.store,
            scanner: CinemaScanner(remoteListing: ChildGateListing(gate: gate, drive: drive)),
            volumeMonitor: CinemaVolumeMonitor(notificationCenter: rig.center), artwork: rig.service.artwork,
            preferencesProvider: { rig.preferences }, drivesProvider: { rig.drives }, mountedSharesProvider: { [] }
        )
        defer { service.stop() }
        for cancelCaller in [false, true] {
            let call = cancelCaller ? 2 : 1
            let task = Task { await service.scanSource(id: source.id) }
            try await eventually { gate.isWaiting(call) }
            #expect(service.scanProgress == [source.id: CinemaScanProgress(foldersScanned: 1, videosFound: 1)])
            if cancelCaller {
                task.cancel()
                try await eventually { !service.isScanning }
            } else {
                service.cancelScan()
            }
            #expect(!service.isScanning && service.scanProgress.isEmpty && gate.isWaiting(call))
            gate.release(call)
            await task.value
            #expect(service.scanProgress.isEmpty && service.lastError == nil)
        }
        #expect(try rig.db.scalarInt("SELECT count(*) FROM cinema_entry") == 0)
    }

    @Test func cancelledScanCannotCommitOrRetireTheReplacementScan() async throws {
        let root = try scratch()
        defer { try? fm.removeItem(at: root) }
        let rig = try Rig(root)
        defer { rig.close() }
        let gate = Gate()
        defer { gate.finish() }
        let drive = try Drive(.webDAV, gate: gate)
        rig.drives.setProviders([drive], for: .webDAV)
        let service = rig.service
        let source = try await service.addRemoteDriveSource(driveID: drive.id, kind: .webDAV, scanImmediately: false)
        let old = Task { await service.scanSource(id: source.id) }
        try await eventually { gate.isWaiting(1) }
        let new = Task { await service.scanSource(id: source.id) }
        try await eventually { gate.isWaiting(2) }
        gate.release(1)
        await old.value
        #expect(service.scanningSourceIDs == [source.id])
        #expect(service.scanProgress == [source.id: CinemaScanProgress()])
        #expect(try rig.db.scalarInt("SELECT count(*) FROM cinema_entry") == 0)
        gate.release(2)
        await new.value
        #expect(!service.isScanning && service.scanProgress.isEmpty && service.lastError == nil)
        let expected = drive.row("Generation2.2020.mkv").url
        #expect(service.snapshot.allTitles.first?.primaryEntry?.stableURL == expected)
        let cancelled = Task { await service.scanSource(id: source.id) }
        try await eventually { gate.isWaiting(3) }
        service.cancelScan(sourceID: source.id)
        #expect(service.scanProgress.isEmpty && !service.isScanning && gate.isWaiting(3))
        gate.release(3)
        await cancelled.value
        #expect(!service.isScanning && service.lastError == nil)
        let saved = try rig.store.loadCatalog(persistHistory: true)
        #expect(saved.entries.compactMap(\.stableURL) == [expected])
    }

    @Test func curatedDetailsRouteOnlySanitizedSnapshotsAndPersistNoPlaybackSecrets() async throws {
        let root = try scratch()
        defer { try? fm.removeItem(at: root) }
        let rig = try Rig(root)
        defer { rig.close() }
        let service = rig.service
        let endpoint = try #require(URL(string: "https://catalog.invalid/api?token=endpoint-secret"))
        let stream = try #require(URL(string: "https://stream.invalid/episode.m3u8?token=play-secret"))
        let image = try #require(URL(string: "https://images.invalid/poster.jpg?token=poster-secret#hidden"))
        let provider = VodSource(name: "Studio", baseURL: endpoint)
        let episode = VodEpisode(number: 1, label: "One", streamURL: stream)
        let offer = VodOffer(source: provider, vodID: "42", title: "Voyage", typeName: "Movie",
                             lines: [VodPlayLine(index: 0, name: "Local Fixture", episodes: [episode])], detailLoaded: true)
        let vod = VodTitle(id: "vod", titleKey: "vod-key", title: "Voyage", posterURL: image,
                           overview: "Bearer text-secret", offers: [offer])
        let feed = CreatorFeedListing(id: UUID(), name: "Channel", itemCount: 1)
        let item = CreatorItemListing(id: "clip", title: "Short", date: nil, hasMedia: true, canOpenOriginal: true)
        let picked = try await service.addVodTitle(vod, preferredOffer: offer)
        let clip = try await service.addCreatorItem(feed: feed, item: item)
        #expect(service.isVodTitleInCinema(vod.titleKey))
        #expect(service.isCreatorItemInCinema(feedID: feed.id, itemID: item.id))
        #expect(!service.isCreatorItemInCinema(feedID: UUID(), itemID: item.id))
        let film = try #require(service.snapshot.allTitles.first { $0.primaryEntryID == picked.id })
        let creator = try #require(service.snapshot.allTitles.first { $0.primaryEntryID == clip.id })
        let home = rig.home()
        for tile in [film, creator] {
            #expect(service.detailService.makeHomeDetailModel(for: tile, homeService: home) == nil)
        }
        service.openDetail(for: film)
        let detail = try #require(service.selectedDetail)
        let state = try #require(detail.vodDetail)
        #expect(detail.homeTitle == nil && detail.creatorDetail == nil && detail.overview == nil)
        #expect(!state.isVodEnabled && !state.isLoading && state.liveTitle == nil)
        #expect(state.snapshot.preferredSourceID == provider.id && state.snapshot.vodID == "42")
        #expect(state.snapshot.posterURL?.absoluteString == "https://images.invalid/poster.jpg")
        #expect(CinemaArtworkService.placeholder(for: film).subtitle == "Studio")
        let played = await service.play(film, fromStart: true)
        #expect(played && rig.actions.vod.count == 1)
        #expect(rig.actions.vod.first?.0 == state.snapshot && rig.actions.vod.first?.2 == true)
        service.openDetail(for: creator)
        let current = try #require(service.selectedDetail)
        #expect(current.vodDetail == nil && current.homeTitle == nil)
        #expect(current.creatorDetail?.snapshot == clip.creator)
        #expect(CinemaArtworkService.placeholder(for: creator).subtitle == "Channel")
        let other = CreatorFeedListing(id: UUID(), name: "Elsewhere", itemCount: 0)
        let missing = service.detailService.detail(for: creator, sources: [], creatorFeeds: [other])
        #expect(missing.creatorDetail?.isFeedAvailable == false)
        let available = service.detailService.detail(for: creator, sources: [], creatorFeeds: [feed])
        #expect(available.creatorDetail?.isFeedAvailable == true)
        let opened = await service.play(creator)
        #expect(opened && rig.actions.creator.count == 1 && rig.actions.opened.isEmpty)
        #expect(rig.actions.creator.first?.0 == clip.creator && rig.actions.creator.first?.1 == false)
        let rows = try rig.db.query("SELECT payload FROM cinema_entry")
        #expect(rows.count == 2)
        for row in rows {
            let data = try #require(row["payload"]?.dataValue)
            for forbidden in ["catalog.invalid", "stream.invalid", "-secret", "#hidden", "m3u8"] {
                #expect(data.range(of: Data(forbidden.utf8)) == nil)
            }
        }
        try await service.removeFromCinema(title: creator)
        #expect(service.selectedDetail == nil && !service.isCreatorItemInCinema(feedID: feed.id, itemID: item.id))
        try await service.removeEntry(id: picked.id)
        try await service.restoreAllExcluded()
        #expect(!service.isVodTitleInCinema(vod.titleKey) && service.isEmpty)
    }

    @Test func switchingOnlyTheVodMasterOffCancelsTheHeldCinemaPoster() async throws {
        let root = try scratch()
        defer { try? fm.removeItem(at: root) }
        let rig = try Rig(root)
        defer { rig.close() }
        let prefs = rig.preferences
        prefs.value.vodEnabled = true
        prefs.value.cinemaEnabled = true
        prefs.value.persistHistory = true
        OnlinePosterConsentFixture.accept(prefs)
        prefs.value.cinema.onlineEnrichment = true
        let url = try #require(URL(string: "https://images.invalid/held.png"))
        try rig.store.addManualEntry(.vod(.init(titleKey: "held", title: "晴空物语", isFilm: true, posterURL: url)))
        let bytes = try png()
        let gate = Gate()
        defer { gate.finish() }
        let cancelled = ChangeFlag()
        try await FlayerPreferencesStore.$scopedStore.withValue(prefs) {
            let controller = PlaybackCoordinator(
                configuration: .init(softwareRendering: true, audioEnabled: false, persistHistory: true),
                playlist: rig.queue, library: rig.library, commandDefaults: nil, installsCommandRuntime: false
            )
            let session = FlayerSession(controller: controller)
            session.home = rig.home()
            prefs.attach(to: session)
            // Keep the real session's switch propagation; only the image transport is held.
            let art = CinemaArtworkService(
                posters: session.home.posters, allowsOnlineEnrichment: {
                    prefs.value.persistHistory && prefs.value.onlinePosterMatching && prefs.value.cinema.onlineEnrichment
                }, isPassive: false, artworkDirectories: rig.library.artworkDirectories, remoteFetcher: { _ in
                    await withTaskCancellationHandler {
                        _ = await gate.wait()
                        return bytes
                    } onCancel: { cancelled.mark() }
                }
            )
            session.cinemaStorage = CinemaService(
                library: rig.library, store: rig.store, volumeResolver: CinemaVolumeResolver(probe: rig.volumes),
                volumeMonitor: CinemaVolumeMonitor(notificationCenter: rig.center), artwork: art,
                preferencesProvider: { prefs }, drivesProvider: { rig.drives }, mountedSharesProvider: { [] },
                vodStoreProvider: { [weak session] in prefs.value.vodEnabled ? session?.vod : nil },
                vodLookupEnabled: { [weak session] in session?.hasVodLoaded == true ? session?.vod.isEnabled == true : prefs.value.vodEnabled }
            )
            let cinema = session.cinema
            defer { cinema.stop() }
            cinema.start()
            await cinema.refresh().value
            let title = try #require(cinema.snapshot.allTitles.first)
            try #require(title.primaryEntry?.vod != nil && title.posterURL == url)
            let pending = Task { await firstArt(cinema.artwork, title) }
            try await requireFirstRequest(gate)
            try #require(!cancelled.value)
            prefs.value.vodEnabled = false
            // Prove cancellation while the response is held, not just suppression after it arrives.
            #expect(cancelled.value)
            #expect(prefs.value.cinemaEnabled && prefs.value.onlinePosterMatching && prefs.value.cinema.onlineEnrichment)
            gate.release(1)
            #expect(await pending.value == nil)
            #expect(cinema.artwork.start(for: title, pixelWidth: 80).showsPlaceholder)
            await controller.shutdown()
        }
    }

    @Test func sessionLazilyReusesCinemaWithoutStartingNASOrVOD() async throws {
        let root = try scratch()
        defer { try? fm.removeItem(at: root) }
        let rig = try Rig(root)
        defer { rig.close() }
        rig.preferences.value.cinema.defaultDisplayMode = "posterWall"
        await FlayerPreferencesStore.$scopedStore.withValue(rig.preferences) {
            let controller = PlaybackCoordinator(
                configuration: .init(softwareRendering: true, audioEnabled: false, persistHistory: false),
                playlist: rig.queue, library: rig.library, commandDefaults: nil, installsCommandRuntime: false
            )
            let session = FlayerSession(controller: controller)
            session.attachedPreferences = rig.preferences
            session.home = rig.home()
            #expect(!session.hasCinemaLoaded && !session.hasDriveBrowserLoaded && !session.hasVodLoaded)
            let cinema = session.cinema
            #expect(session.hasCinemaLoaded && cinema === session.cinema)
            #expect(cinema.artwork.posters === session.home.posters)
            #expect(cinema.displayMode == .posterWall && !cinema.isLoading && !cinema.isScanning)
            #expect(!session.hasDriveBrowserLoaded && !session.hasVodLoaded)
            cinema.stop()
            await controller.shutdown()
        }
    }

    // MARK: Headless commands

    @Test func readCommandsDoNotCreateOrMigrateAndRejectDamagedDatabases() async throws {
        let root = try scratch()
        defer { try? fm.removeItem(at: root) }
        let resolver = CinemaVolumeResolver(probe: Volumes())
        let unused = root.appendingPathComponent("missing", isDirectory: true)
        let fresh = unused.appendingPathComponent("cinema.sqlite")
        let old = root.appendingPathComponent("previous.sqlite")
        let db = try SQLiteDatabase(path: old.path)
        try db.execute("PRAGMA journal_mode=DELETE")
        try db.execute(MediaLibrary.baseSchema)
        db.userVersion = 2
        db.close()
        let before = try Data(contentsOf: old)
        let damaged = root.appendingPathComponent("damaged.sqlite")
        try marker.write(to: damaged)
        for (action, count) in [("sources", "count"), ("summary", "entryCount"), ("shelves", "titleCount")] {
            for url in [fresh, old] {
                let answer = try await CinemaCommand.run([action, "--db", url.path], resolver: resolver)
                #expect(answer[count] as? Int == 0)
            }
            #expect(!fm.fileExists(atPath: unused.path))
            #expect(try Data(contentsOf: old) == before)
            await #expect(throws: SQLiteError.self) {
                _ = try await CinemaCommand.run([action, "--db", damaged.path], resolver: resolver)
            }
        }
        let check = try SQLiteDatabase(path: old.path, readOnly: true)
        defer { check.close() }
        #expect(check.userVersion == 2 && !check.tableExists("cinema_source"))
        #expect(try check.scalarString("PRAGMA journal_mode") == "delete")
    }

    @Test func cinemaReadPreservesExistingJournalAndSeesLiveWAL() async throws {
        let root = try scratch()
        defer { try? fm.removeItem(at: root) }
        let resolver = CinemaVolumeResolver(probe: Volumes())
        let path = root.appendingPathComponent("current.sqlite").path
        let db = try SQLiteDatabase(path: path)
        defer { db.close() }
        try db.execute("PRAGMA journal_mode=DELETE")
        let store = try CinemaStore(database: db, volumeResolver: resolver)
        try store.upsertSource(CinemaSource(kind: .localFolder, name: "时轨之门", path: root.path))
        let first = try await CinemaCommand.run(["sources", "--db", path], resolver: resolver)
        #expect(first["count"] as? Int == 1)
        #expect(try db.scalarString("PRAGMA journal_mode") == "delete")
        try db.execute("PRAGMA journal_mode=WAL; PRAGMA wal_autocheckpoint=0")
        try store.upsertSource(CinemaSource(kind: .localFolder, name: "星环战记", path: try directory(root, "sub").path))
        let next = try await CinemaCommand.run(["summary", "--db", path], resolver: resolver)
        #expect(next["sourceCount"] as? Int == 2)
        #expect(try db.scalarString("PRAGMA journal_mode") == "wal")
    }

    @Test func commandRejectsInvalidArgumentsBeforeOpeningStorage() async throws {
        let root = try scratch()
        defer { try? fm.removeItem(at: root) }
        let folder = root.appendingPathComponent("never-created", isDirectory: true)
        let db = folder.appendingPathComponent("test.sqlite").path
        let resolver = CinemaVolumeResolver(probe: Volumes())
        let invalid = [
            [], ["summary"], ["other", "--db", db], ["sources", "--db", db, "--db", db],
            ["add-folder", "--db", db], ["scan", "--db", db, "--soruce", "typo"],
            ["summary", "--db", db, "--history", "typo"],
            ["shelves", "--db", db, "--category", "unknown"],
            ["restore", "--db", db, "--entry", "a", "--all", "yes"]
        ]
        for args in invalid {
            await #expect(throws: CinemaCommand.Error.self) {
                _ = try await CinemaCommand.run(args, resolver: resolver)
            }
            #expect(!fm.fileExists(atPath: folder.path))
        }
    }

    @Test func commandsRoundTripEntryIDsFiltersExclusionsAndHistoryWithoutPrintingPaths() async throws {
        let root = try scratch()
        defer { try? fm.removeItem(at: root) }
        let folder = try directory(root, "Selected")
        let file = try video(folder, "Lagoon.2021.mkv")
        let volumes = Volumes()
        let disk = CinemaVolume(uuid: UUID().uuidString, name: "TestDisk", root: root)
        volumes.set([disk])
        let resolver = CinemaVolumeResolver(probe: volumes)
        let url = root.appendingPathComponent("cli.sqlite")
        let library = MediaLibrary(databaseURL: url, drives: RemoteDriveRegistry())
        defer { library.close() }
        let db = try #require(library.database)
        try db.run("INSERT INTO media(path,title,duration,resume_position,last_played) VALUES(?, 'Lagoon', 120, 30, 33)",
                   [.text(file.path)])

        func run(_ args: String...) async throws -> [String: Any] {
            let result = try await CinemaCommand.run(args + ["--db", url.path], resolver: resolver)
            #expect(result["ok"] as? Bool == true)
            let encoded = try JSONSerialization.data(withJSONObject: result, options: [.withoutEscapingSlashes])
            #expect(encoded.range(of: Data(root.path.utf8)) == nil)
            #expect(encoded.range(of: Data(disk.uuid.utf8)) == nil)
            return result
        }
        let added = try await run("add-folder", "--path", folder.path, "--name", "Movies", "--scan", "no")
        #expect(added["scannedEntries"] as? Int == 0)
        let source = try #require(added["source"] as? [String: Any])
        let id = try #require(source["id"] as? String)
        #expect(source["kind"] as? String == CinemaSourceKind.removableVolume.rawValue)
        #expect(source["name"] as? String == "Movies")
        let sources = try await run("sources")
        #expect(sources["count"] as? Int == 1)
        let scan = try await run("scan", "--source", id)
        let rows = try #require(scan["scanned"] as? [[String: Any]])
        #expect(rows.first?["entries"] as? Int == 1)
        let shelves = try await run("shelves", "--query", "Lagoon", "--category", "movie", "--sort", "title")
        let titles = try #require(shelves["allTitles"] as? [[String: Any]])
        let title = try #require(titles.first)
        #expect(title["watchProgress"] as? Double == 0.25)
        #expect(shelves["continueWatchingCount"] as? Int == 1)
        let ids = try #require(title["entryIDs"] as? [String])
        let entry = try #require(ids.first)
        let privateView = try await run("shelves", "--history", "off")
        #expect(privateView["continueWatchingCount"] as? Int == 0)
        let hidden = try #require(privateView["allTitles"] as? [[String: Any]])
        #expect(hidden.count == 1 && hidden.first?["watchProgress"] == nil)
        let unmatched = try await run("shelves", "--query", "absent")
        #expect(unmatched["titleCount"] as? Int == 0)
        for all in [false, true] {
            _ = try await run("exclude", "--entry", entry)
            _ = try await run("scan")
            let excluded = try await run("summary")
            #expect(excluded["excludedCount"] as? Int == 1)
            #expect(excluded["titleCount"] as? Int == 0)
            if all { _ = try await run("restore", "--all", "yes") }
            else { _ = try await run("restore", "--entry", entry) }
            let restored = try await run("summary")
            #expect(restored["excludedCount"] as? Int == 0)
            #expect(restored["titleCount"] as? Int == 1)
        }
        _ = try await run("remove-source", "--source", id)
        let empty = try await run("summary")
        #expect(empty["sourceCount"] as? Int == 0)
        #expect(empty["entryCount"] as? Int == 0)
        #expect(try db.scalarInt("SELECT resume_position FROM media") == 30)
        #expect(try Data(contentsOf: file) == marker)
    }

    @Test func exclusionLimitCannotCommitAnUnreadableCatalog() throws {
        let db = try SQLiteDatabase(path: ":memory:")
        defer { db.close() }
        let store = try CinemaStore(database: db, volumeResolver: CinemaVolumeResolver(probe: Volumes()))
        try db.execute("""
            WITH RECURSIVE seq(n) AS (VALUES(1) UNION ALL SELECT n + 1 FROM seq WHERE n < 100000)
            INSERT INTO cinema_exclusion(entry_id) SELECT 'item-' || n FROM seq;
            """)
        #expect(throws: CinemaError.scanLimitExceeded) { try store.exclude(entryID: "over-limit") }
        #expect(try db.scalarInt("SELECT count(*) FROM cinema_exclusion") == 100_000)
        try store.restoreExcluded(entryID: "item-1")
        try store.exclude(entryID: "over-limit")
        #expect(try db.scalarInt("SELECT count(*) FROM cinema_exclusion WHERE entry_id='over-limit'") == 1)
    }

    @Test func preferLocalSourceOverRemoteTogglesPrimaryCopyDeterministically() throws {
        let local = CinemaSource(id: "loc", kind: .localFolder, name: "Local", path: "/synthetic/local")
        let dav = CinemaSource(id: "dav", kind: .webDAV, name: "DAV", path: "https://dav.invalid/movies/", shareID: "dav")
        let localEntry = CinemaEntry(
            id: "local-copy",
            sourceID: local.id,
            relativePath: "Orbit.2024.mkv",
            title: "Orbit",
            year: 2024,
            isFilm: true,
            stableURL: URL(fileURLWithPath: "/synthetic/local/Orbit.2024.mkv")
        )
        let remoteEntry = CinemaEntry(
            id: "remote-copy",
            sourceID: dav.id,
            relativePath: "Orbit.2024.mkv",
            title: "Orbit",
            year: 2024,
            isFilm: true,
            stableURL: URL(string: "https://dav.invalid/movies/Orbit.2024.mkv")
        )
        let input = CinemaCatalogInput(sources: [local, dav], entries: [localEntry, remoteEntry])
        let localFirst = CinemaCatalogBuilder.build(input, preferLocalSourceOverRemote: true)
        #expect(localFirst.allTitles.count == 1)
        #expect(localFirst.allTitles.first?.primaryEntryID == "local-copy")
        #expect(localFirst.allTitles.first?.alternateSources.map(\.id) == ["remote-copy"])

        let remoteFirst = CinemaCatalogBuilder.build(input, preferLocalSourceOverRemote: false)
        #expect(remoteFirst.allTitles.count == 1)
        #expect(remoteFirst.allTitles.first?.primaryEntryID == "remote-copy")
        #expect(remoteFirst.allTitles.first?.alternateSources.map(\.id) == ["local-copy"])
    }

    private final class ChangeFlag: @unchecked Sendable {
        private let lock = NSLock()
        private var marked = false
        func mark() { lock.withLock { marked = true } }
        var value: Bool { lock.withLock { marked } }
    }

    @Test func gapGScanSummaryIsPerSourceKeepsLastGoodMetadataAndDismissesBanners() async throws {
        let root = try scratch()
        defer { try? fm.removeItem(at: root) }
        let rig = try Rig(root)
        defer { rig.close() }
        let folder = try directory(root, UUID().uuidString)
        let renamed = root.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try video(folder, "时轨之门.S01E01.mkv")
        try video(folder, "时轨之门.S01E02.mkv")
        let local = CinemaSource(kind: .localFolder, name: "时轨之门", path: folder.path)
        let other = CinemaSource(kind: .localFolder, name: "晴空物语", path: try directory(root, UUID().uuidString).path)
        try rig.store.upsertSource(local)
        try rig.store.upsertSource(other)
        let service = rig.service
        await service.refresh().value
        #expect(service.scanSummaries[local.id] == CinemaSourceScanSummary(entryCount: 0, lastScannedAt: nil, lastError: nil))
        await service.scanSource(id: local.id)
        let first = try #require(service.scanSummaries[local.id])
        #expect(first.entryCount == 2 && first.lastScannedAt != nil && first.lastError == nil)
        #expect(service.scanSummaries[other.id]?.lastScannedAt == nil)
        try rig.store.upsertSource(local)
        let storedScan = try rig.store.sources().first { $0.id == local.id }?.lastScannedAt
        #expect(storedScan == first.lastScannedAt)
        let entry = try #require(service.snapshot.allTitles.first?.entries.first)
        try await service.removeEntry(id: entry.id)
        #expect(service.lastNotice != nil && service.scanSummaries[local.id]?.entryCount == 1)
        service.clearLastNotice()
        #expect(service.lastNotice == nil)
        try fm.moveItem(at: folder, to: renamed)
        await service.scanSource(id: local.id)
        let failed = try #require(service.scanSummaries[local.id])
        #expect(failed.lastError != nil && failed.lastScannedAt == first.lastScannedAt && failed.entryCount == 1)
        #expect(service.lastError == failed.lastError && service.scanSummaries[other.id]?.lastError == nil)
        service.clearLastError()
        #expect(service.lastError == nil && service.scanSummaries[local.id] == failed)
        try fm.moveItem(at: renamed, to: folder)
        await service.scanSource(id: local.id)
        #expect(service.scanSummaries[local.id]?.lastError == nil)
        try await service.removeSource(id: local.id)
        #expect(service.scanSummaries[local.id] == nil && service.scanSummaries.count == 1)
    }

    private struct FailedListing: CinemaRemoteListing {
        let incomplete: Bool
        func listForScan(_ folder: RemoteDriveFolder, source: CinemaSource, options: RemoteDriveScanOptions) async throws -> RemoteDriveScanListing {
            if incomplete { throw CinemaScanListingError(reason: .timedOut) }
            throw NSError(domain: "fixture", code: 1, userInfo: [
                NSLocalizedDescriptionKey: "/private/fixture https://fixture.invalid/?token=not-a-credential"
            ])
        }
    }

    @Test func failedScanDoesNotLeakProviderOrDatabaseErrorsOrPretendToBeIncomplete() async throws {
        let root = try scratch()
        defer { try? fm.removeItem(at: root) }
        let rig = try Rig(root)
        defer { rig.close() }
        let source = CinemaSource(kind: .webDAV, name: "Fixture", path: "https://fixture.invalid/files/", shareID: "test-dav")
        try rig.store.upsertSource(source)
        for incomplete in [true, false] {
            let service = CinemaService(
                library: rig.library, store: rig.store, scanner: CinemaScanner(remoteListing: FailedListing(incomplete: incomplete)),
                volumeMonitor: CinemaVolumeMonitor(notificationCenter: rig.center), artwork: rig.service.artwork,
                preferencesProvider: { rig.preferences }, drivesProvider: { rig.drives }, mountedSharesProvider: { [] }
            )
            defer { service.stop() }
            await service.refresh().value
            await service.scanSource(id: source.id)
            if incomplete {
                let report = try #require(service.scanReports[source.id])
                #expect(report.outcome == .failed && report.missedFolders == 0 && report.reasons == [.timedOut: 1])
                #expect(service.lastError == report.message)
                #expect(service.scanSummaries[source.id]?.lastError == report.shortMessage)
            } else {
                #expect(service.scanReports[source.id] == nil)
                #expect(service.lastError == FL("影院扫描失败"))
                #expect(service.scanSummaries[source.id]?.lastError == FL("影院扫描失败"))
            }
            #expect(service.scanProgress.isEmpty && !service.isScanning)
        }
        let folder = try directory(root, "Files")
        try video(folder, "Harbor.2020.mkv")
        let local = CinemaSource(kind: .localFolder, name: "Fixture", path: folder.path)
        try rig.store.upsertSource(local)
        try rig.db.execute("""
            CREATE TRIGGER fail_cinema_insert BEFORE INSERT ON cinema_entry BEGIN
                SELECT RAISE(ABORT, '/private/fixture?token=not-a-credential');
            END;
            """)
        await rig.service.scanSource(id: local.id)
        #expect(rig.service.lastError == FL("影院扫描失败"))
        #expect(rig.service.scanSummaries[local.id]?.lastError == FL("影院扫描失败"))
        #expect(rig.service.scanSummaries[local.id]?.lastScannedAt == nil)
    }

    @Test func gapGFirstCinemaOpenUsesVodSwitchNotPriorTabVisits() async throws {
        let root = try scratch()
        defer { try? fm.removeItem(at: root) }
        let rig = try Rig(root)
        defer { rig.close() }
        let entry = CinemaEntry.vod(.init(titleKey: "g2", title: "星环战记"))
        let title = try #require(CinemaCatalogBuilder.build(.init(entries: [entry])).allTitles.first)
        await FlayerPreferencesStore.$scopedStore.withValue(rig.preferences) {
            let controller = PlaybackCoordinator(
                configuration: .init(softwareRendering: true, audioEnabled: false, persistHistory: false),
                playlist: rig.queue, library: rig.library, commandDefaults: nil, installsCommandRuntime: false
            )
            let session = FlayerSession(controller: controller)
            session.attachedPreferences = rig.preferences
            session.home = rig.home()
            let cinema = session.cinema
            cinema.openDetail(for: title)
            #expect(!session.hasVodLoaded && cinema.selectedDetail?.vodDetail?.isVodEnabled == false)
            rig.preferences.value.vodEnabled = true
            #expect(!session.hasVodLoaded)
            cinema.openDetail(for: title)
            #expect(session.hasVodLoaded && cinema.selectedDetail?.vodDetail?.isVodEnabled == true)
            cinema.closeDetail()
            rig.preferences.value.vodEnabled = false
            cinema.openDetail(for: title)
            #expect(cinema.selectedDetail?.vodDetail?.isVodEnabled == false)
            cinema.stop()
            await controller.shutdown()
        }
    }

    @Test func gapGFavoriteCanLeaveCinemaListWithoutLosingFavoriteOrTags() async throws {
        let root = try scratch()
        defer { try? fm.removeItem(at: root) }
        let rig = try Rig(root)
        defer { rig.close() }
        let folder = try directory(root, UUID().uuidString)
        let file = try video(folder, "晴空物语.2024.mkv")
        let source = CinemaSource(kind: .localFolder, name: "晴空物语", path: folder.path)
        try rig.store.upsertSource(source)
        try rig.db.run("INSERT INTO media(path,title) VALUES(?,?)", [.text(file.path), .text("晴空物语")])
        let mediaID = rig.db.lastInsertRowID
        try rig.db.run("INSERT INTO favorites(media_id) VALUES(?)", [.integer(mediaID)])
        let service = rig.service
        await service.scanSource(id: source.id)
        let title = try #require(service.snapshot.allTitles.first)
        #expect(title.inMyList && title.isFavorite && !title.isPinned)
        try await service.setCustomTags(["g3"], for: title)
        service.myListOnly = true
        try await service.toggleMyList(for: title)
        let hidden = try #require(service.snapshot.allTitles.first)
        #expect(hidden.isFavorite && !hidden.inMyList && hidden.tags == ["g3"])
        #expect(service.filteredTitles.isEmpty)
        #expect(!service.shelves.contains { $0.kind == .myList })
        #expect(try rig.db.scalarInt("SELECT count(*) FROM favorites WHERE media_id=?", [.integer(mediaID)]) == 1)
        let persisted = try rig.store.loadCatalog(persistHistory: true)
        #expect(CinemaCatalogBuilder.build(persisted).allTitles.first?.inMyList == false)
        // A stale view can send the original value again; effective state must still win.
        try await service.toggleMyList(for: title)
        #expect(service.filteredTitles.first?.isPinned == true)
        #expect(service.filteredTitles.first?.excludesFavoriteFromMyList == nil)
        try await service.setInMyList(false, for: title)
        #expect(service.filteredTitles.isEmpty)
    }

    @Test func refavoritingRestoresMyListEvenWithoutAnIntermediateCinemaRefresh() async throws {
        let root = try scratch()
        defer { try? fm.removeItem(at: root) }
        let rig = try Rig(root)
        defer { rig.close() }
        let folder = try directory(root, "Files")
        let file = try video(folder, "Harbor.2024.mkv")
        let source = CinemaSource(kind: .localFolder, name: "Fixture", path: folder.path)
        try rig.store.upsertSource(source)
        let service = rig.service
        #expect(try rig.library.toggleFavoritePersisted(url: file))
        await service.scanSource(id: source.id)
        let title = try #require(service.snapshot.allTitles.first)
        try await service.setCustomTags(["keep"], for: title)
        try await service.setCustomCategory(.documentary, for: title)
        service.myListOnly = true
        for observeRemoval in [true, false] {
            try await service.setInMyList(false, for: title)
            #expect(service.filteredTitles.isEmpty)
            let saved = try #require(try rig.store.preference(forTitleID: title.id))
            let favoriteID = try #require(saved.excludedThroughFavoriteID)
            #expect(saved.excludesFavoriteFromMyList == true)
            let changes = rig.library.watchStateNotificationCount
            if observeRemoval {
                rig.library.removeFavorite(id: favoriteID)
                await service.refresh().value
                #expect(service.snapshot.allTitles.first?.isFavorite == false)
                #expect(service.snapshot.allTitles.first?.excludesFavoriteFromMyList == nil)
                #expect(try rig.store.preference(forTitleID: title.id)?.excludesFavoriteFromMyList == nil)
            } else {
                let removed = try rig.library.toggleFavoritePersisted(url: file)
                #expect(!removed)
            }
            #expect(rig.library.watchStateNotificationCount == changes + 1)
            #expect(try rig.library.toggleFavoritePersisted(url: file))
            await service.refresh().value
            let restored = try #require(service.filteredTitles.first)
            #expect(restored.id == title.id && restored.isFavorite && restored.inMyList && !restored.isPinned)
            #expect(restored.tags == ["keep"] && restored.customCategory == .documentary)
            #expect(service.shelves.first { $0.kind == .myList }?.titles.map(\.id) == [title.id])
            let pref = try #require(try rig.store.preference(forTitleID: title.id))
            #expect(pref.excludesFavoriteFromMyList == nil && pref.excludedThroughFavoriteID == nil)
        }
    }

    @Test func failedFavoriteCleanupStillPublishesCatalogAndRetriesOnNextRefresh() async throws {
        let root = try scratch()
        defer { try? fm.removeItem(at: root) }
        let rig = try Rig(root)
        defer { rig.close() }
        let folder = try directory(root, "Films")
        let file = try video(folder, "Harbor.2024.mkv")
        let source = CinemaSource(kind: .localFolder, name: "Fixture", path: folder.path)
        try rig.store.upsertSource(source)
        let service = rig.service
        #expect(try rig.library.toggleFavoritePersisted(url: file))
        await service.scanSource(id: source.id)
        let title = try #require(service.snapshot.allTitles.first)
        try await service.setInMyList(false, for: title)
        let pref = try #require(try rig.store.preference(forTitleID: title.id))
        let favorite = try #require(pref.excludedThroughFavoriteID)
        #expect(service.snapshot.allTitles.first?.isFavorite == true)
        try rig.db.execute("""
            CREATE TRIGGER block_exclusion_cleanup BEFORE UPDATE ON cinema_title_pref BEGIN
                SELECT RAISE(ABORT, 'cleanup fixture');
            END;
            """)
        rig.library.removeFavorite(id: favorite)
        await service.refresh().value
        #expect(service.lastError == nil && !service.isLoading)
        #expect(service.snapshot.allTitles.first?.isFavorite == false)
        #expect(service.snapshot.allTitles.first?.excludesFavoriteFromMyList == nil)
        #expect(try rig.store.preference(forTitleID: title.id) == pref)
        try rig.db.execute("DROP TRIGGER block_exclusion_cleanup")
        await service.refresh().value
        let cleared = try #require(try rig.store.preference(forTitleID: title.id))
        #expect(cleared.excludesFavoriteFromMyList == nil && cleared.excludedThroughFavoriteID == nil)
        #expect(service.lastError == nil && !service.isLoading)
    }

    @Test func legacyCollectionAndMemberExclusionsClearWithoutOverwritingNewerEdits() throws {
        let root = try scratch()
        defer { try? fm.removeItem(at: root) }
        let rig = try Rig(root)
        defer { rig.close() }
        var entries = [1, 2].map { n in
            CinemaEntry(id: String(n), title: "Film \(n)", isFilm: true, providerID: "tmdb:movie:\(n)", collectionIDs: ["5"])
        }
        entries[0].isFavorite = true
        entries[0].favoriteRowID = 3
        let tile = try #require(CinemaCatalogBuilder.build(.init(entries: entries)).allTitles.first)
        let member = try #require(tile.memberFilms.first { $0.isFavorite })
        var input = CinemaCatalogInput(entries: entries)
        for id in [tile.id, member.id] {
            let legacy = CinemaTitlePreference(titleID: id, tags: ["original"], excludesFavoriteFromMyList: true)
            try rig.store.setPreference(legacy)
            input.preferences[id] = legacy
        }
        #expect(CinemaCatalogBuilder.build(input).allTitles.first?.inMyList == false)
        input.entries[0].isFavorite = false
        input.entries[0].favoriteRowID = nil
        let snapshot = CinemaCatalogBuilder.build(input)
        #expect(snapshot.allTitles.first?.excludesFavoriteFromMyList == nil)
        let newer = CinemaTitlePreference(titleID: tile.id, isPinned: true, tags: ["new"])
        try rig.store.setPreference(newer)
        try rig.store.reconcileFavoriteExclusions(in: snapshot.allTitles, preferences: input.preferences)
        #expect(try rig.store.preference(forTitleID: tile.id) == newer)
        let cleared = try #require(try rig.store.preference(forTitleID: member.id))
        #expect(cleared.excludesFavoriteFromMyList == nil && cleared.tags == ["original"])
    }

    @Test func gapGCuratedBadgesAreCorrectBeforeStartAndObservableOnRemoval() async throws {
        let root = try scratch()
        defer { try? fm.removeItem(at: root) }
        let rig = try Rig(root)
        defer { rig.close() }
        let feed = UUID()
        let vod = CinemaEntry.vod(.init(titleKey: "g4", title: "星环战记"))
        let hidden = CinemaEntry.vod(.init(titleKey: "g4-hidden", title: "时轨之门"))
        let clip = CinemaEntry.creator(.init(feedID: feed, feedName: "晴空物语", itemID: "g4",
                                             title: "雾港的回声", hasMedia: true, canOpenOriginal: false))
        for entry in [vod, hidden, clip] { try rig.store.addManualEntry(entry) }
        try rig.store.exclude(entryID: hidden.id)
        let service = CinemaService(
            library: rig.library, store: rig.store, volumeResolver: CinemaVolumeResolver(probe: rig.volumes),
            artwork: rig.service.artwork, preferencesProvider: { rig.preferences },
            drivesProvider: { rig.drives }, mountedSharesProvider: { [] }
        )
        defer { service.stop() }
        #expect(service.snapshot.allTitles.isEmpty && !service.isLoading)
        #expect(service.isVodTitleInCinema("g4") && !service.isVodTitleInCinema("g4-hidden"))
        #expect(service.isCreatorItemInCinema(feedID: feed, itemID: "g4"))
        #expect(!service.isCreatorItemInCinema(feedID: UUID(), itemID: "g4"))
        let first = ChangeFlag(), second = ChangeFlag()
        _ = withObservationTracking { service.isVodTitleInCinema("g4") } onChange: { first.mark() }
        try await service.removeEntry(id: vod.id)
        #expect(first.value && !service.isVodTitleInCinema("g4"))
        _ = withObservationTracking { service.isCreatorItemInCinema(feedID: feed, itemID: "g4") } onChange: { second.mark() }
        try await service.removeEntry(id: clip.id)
        #expect(second.value && !service.isCreatorItemInCinema(feedID: feed, itemID: "g4"))
    }

    @Test func gapGPlayerIndicatorsFollowActualScopeAndLiveTokensWithoutPlayback() async throws {
        let root = try scratch()
        defer { try? fm.removeItem(at: root) }
        let rig = try Rig(root)
        defer { rig.close() }
        await FlayerPreferencesStore.$scopedStore.withValue(rig.preferences) {
            var config = PlaybackCoordinatorConfiguration(softwareRendering: true, audioEnabled: false, persistHistory: true)
            config.rememberSeriesTracks = true
            let c = PlaybackCoordinator(configuration: config, playlist: rig.queue, library: rig.library,
                                        commandDefaults: nil, installsCommandRuntime: false)
            #expect(!c.isSeriesTrackMemoryActive && !c.isReturningToLive && !c.isBehindLiveEdge)
            c.item.begin(generation: c.generation)
            c.item.known(title: "星环战记", kind: .localFile)
            c.item.setStage(.ready)
            let context = SeriesTrackContext(generation: c.generation, history: rig.library.historyRevision)
            context.key = SeriesTrackKey("g6", ["g6"])
            let started = ChangeFlag()
            _ = withObservationTracking { c.isSeriesTrackMemoryActive } onChange: { started.mark() }
            c.seriesContext = context
            #expect(started.value && c.isSeriesTrackMemoryActive)
            let cleared = ChangeFlag()
            _ = withObservationTracking { c.isSeriesTrackMemoryActive } onChange: { cleared.mark() }
            #expect(rig.library.clearHistory().didCommit)
            #expect(cleared.value && !c.isSeriesTrackMemoryActive)
            c.item.clear(generation: c.generation)
            c.model.seekableRange = 0...100
            c.model.position = 25
            #expect(!c.isBehindLiveEdge)
            c.model.live = .init(platform: .init(id: "g6", displayName: "时轨之门", brandColorHex: 0),
                                 roomID: "g6", roomTitle: "晴空物语")
            #expect(c.isBehindLiveEdge)
            let moved = ChangeFlag()
            _ = withObservationTracking { c.isBehindLiveEdge } onChange: { moved.mark() }
            c.model.position = 99.9
            #expect(moved.value && !c.isBehindLiveEdge)
            c.model.seekableRange = nil
            #expect(!c.isBehindLiveEdge)
            let returning = ChangeFlag()
            _ = withObservationTracking { c.isReturningToLive } onChange: { returning.mark() }
            c.returnToLive()
            #expect(returning.value && c.isReturningToLive && !c.isBehindLiveEdge)
            c.close()
            #expect(!c.isReturningToLive && !c.isBehindLiveEdge)
            await c.shutdown()
        }
    }

    enum ArtworkPermissionChange: String, CaseIterable, Sendable {
        case revokePersistHistory
        case revokeOnlinePosterMatching
        case revokeCinemaOnlineEnrichment
        case unrelatedSetting

        var clearsRemoteCache: Bool { self != .unrelatedSetting }
    }

    @MainActor private final class PreferenceReadCounter {
        var count = 0
    }

    @Test(arguments: ArtworkPermissionChange.allCases)
    func preferenceObservationClearsRemoteArtCacheOnlyWhenPermissionIsRevoked(_ change: ArtworkPermissionChange) async throws {
        let root = try scratch()
        defer { try? fm.removeItem(at: root) }
        let dbURL = root.appendingPathComponent("test.sqlite")
        let drives = RemoteDriveRegistry()
        let volumes = Volumes()
        let center = NotificationCenter()
        let library = MediaLibrary(databaseURL: dbURL, drives: drives)
        defer { library.close() }
        let resolver = CinemaVolumeResolver(probe: volumes)
        let store = try CinemaStore(path: dbURL.path, volumeResolver: resolver, artworkDirectories: library.artworkDirectories)
        let preferences = FlayerPreferencesStore(
            fileURL: root.appendingPathComponent("prefs.json"),
            mediaServerTokens: MemoryMediaServerTokenStore()
        )
        preferences.value.persistHistory = true
        preferences.value.onlinePosterMatching = true
        preferences.value.onlinePosterNoticeVersion = FlayerPreferences.currentOnlinePosterNoticeVersion
        preferences.value.cinema.onlineEnrichment = true
        preferences.value.cinema.autoRefreshOnOpen = false

        let imageBytes = try png()
        let posters = FlayerPosterStore(artworkStore: nil, resolver: nil, isPassive: true)
        let artwork = CinemaArtworkService(
            posters: posters,
            allowsOnlineEnrichment: {
                let current = preferences.value
                return current.persistHistory && current.allowsOnlinePosterMatching && current.cinema.onlineEnrichment
            },
            isPassive: false,
            artworkDirectories: library.artworkDirectories,
            remoteFetcher: { _ in imageBytes }
        )
        let preferenceReads = PreferenceReadCounter()
        let service = CinemaService(
            library: library,
            store: store,
            volumeResolver: resolver,
            volumeMonitor: CinemaVolumeMonitor(notificationCenter: center),
            artwork: artwork,
            preferencesProvider: {
                preferenceReads.count += 1
                return preferences
            },
            drivesProvider: { drives },
            mountedSharesProvider: { [] }
        )
        service.start()
        defer { service.stop() }
        try await eventually { !service.isLoading }

        let url = try #require(URL(string: "https://images.example.org/hero.png"))
        let title = CinemaTitle(id: "remote-hero", title: "星环战记", category: .movie, entries: [], posterURL: url)
        let loaded = await firstArt(service.artwork, title, backdrop: true)
        #expect(loaded?.source == .online && loaded?.image != nil && loaded?.backdrop != nil)
        #expect(service.artwork.cachedHero(for: title, pixelWidth: 80) != nil)

        let readsBeforeChange = preferenceReads.count
        switch change {
        case .revokePersistHistory:
            preferences.value.persistHistory = false
        case .revokeOnlinePosterMatching:
            preferences.value.onlinePosterMatching = false
        case .revokeCinemaOnlineEnrichment:
            preferences.value.cinema.onlineEnrichment = false
        case .unrelatedSetting:
            preferences.value.cinema.defaultDisplayMode = "posterWall"
        }

        try await eventually { preferenceReads.count > readsBeforeChange }

        if change.clearsRemoteCache {
            #expect(service.artwork.cachedHero(for: title, pixelWidth: 80) == nil)
        } else {
            #expect(service.displayMode == .posterWall)
            #expect(service.artwork.cachedHero(for: title, pixelWidth: 80) != nil)
        }
    }
}

extension CinemaServiceIntegrationTests {
    /// The store starts in the *opposite* state to the private registry/mount snapshot.
    @Suite @MainActor struct CinemaDriveReadinessTests {
        private let fixture = CinemaServiceIntegrationTests()

        private func observed(_ expected: @MainActor () -> Bool) async throws {
            let limit = ContinuousClock.now.advanced(by: .seconds(5))
            while !expected(), ContinuousClock.now < limit {
                try Task.checkCancellation(); await Task.yield()
            }
            try #require(expected())
        }

        @discardableResult
        private func seed(_ store: CinemaStore, kind: CinemaSourceKind, drive: Drive?,
                          mount: URL? = nil, stored: Bool) throws -> CinemaSource {
            let source = try store.upsertSource(CinemaSource(kind: kind, name: "时轨之门",
                path: drive?.rootFolder.url.absoluteString ?? mount!.path, shareID: drive?.id,
                itemID: drive?.rootFolder.itemID))
            let name = "时轨之门.mkv"
            let entry = CinemaEntry(id: UUID().uuidString, sourceID: source.id, relativePath: name,
                title: "时轨之门", stableURL: drive?.row(name).url ?? mount?.appendingPathComponent(name))
            try store.commit(CinemaScanResult(entries: [entry], missedPaths: []), for: source)
            try store.setOnline(stored, sourceID: source.id)
            return source
        }

        @Test func quarkRecoveredBeforeScanCompletes() async throws {
            let root = try fixture.scratch()
            defer { try? FileManager.default.removeItem(at: root) }
            let rig = try Rig(root)
            defer { rig.close() }
            let gate = Gate()
            defer { gate.finish() }
            let drive = try Drive(.quarkFS, gate: gate)
            rig.drives.setProviders([drive], for: .webDAV)
            let source = try seed(rig.store, kind: .quarkFS, drive: drive, stored: false)
            await rig.service.refresh().value
            #expect(rig.service.sources.first?.isOnline == true)
            let scan = Task { await rig.service.scanSource(id: source.id) }
            try await fixture.requireFirstRequest(gate)
            await rig.service.refresh().value
            let title = try #require(rig.service.snapshot.allTitles.first)
            let entry = try #require(title.primaryEntry)
            #expect(entry.isAvailable)
            #expect(!rig.service.sources.contains { !$0.isOnline })
            let opened = await rig.service.playEntry(entry, in: title)
            #expect(opened && rig.actions.urls == [drive.row("时轨之门.mkv").url])
            #expect(try rig.store.sources().first?.isOnline == false)
            gate.finish()
            await scan.value
        }

        @Test(arguments: [CinemaSourceKind.webDAV, .oneDrive, .googleDrive, .mountedShare])
        func otherDriveFamiliesRecoverWithoutScan(_ kind: CinemaSourceKind) async throws {
            let root = try fixture.scratch()
            defer { try? FileManager.default.removeItem(at: root) }
            let mount = try fixture.directory(root, "share")
            let rig = try Rig(root, mountedShares: [mount])
            defer { rig.close() }
            let drive = kind.isRemote ? try Drive(kind) : nil
            if let drive { rig.drives.setProviders([drive], for: .webDAV) }
            _ = try fixture.video(mount, "时轨之门.mkv")
            try seed(rig.store, kind: kind, drive: drive, mount: mount, stored: false)
            await rig.service.refresh().value
            #expect(rig.service.sources.first?.isOnline == true)
            let title = try #require(rig.service.snapshot.allTitles.first)
            let entry = try #require(title.primaryEntry)
            #expect(entry.isAvailable)
            let opened = await rig.service.playEntry(entry, in: title)
            #expect(opened)
            #expect(try rig.store.loadCatalog(persistHistory: false).sources.first?.isOnline == false)
        }

        @Test func absentDriveCannotUseStoredOnlineOrLaunch() async throws {
            let root = try fixture.scratch()
            defer { try? FileManager.default.removeItem(at: root) }
            let rig = try Rig(root)
            defer { rig.close() }
            let drive = try Drive(.quarkFS)
            try seed(rig.store, kind: .quarkFS, drive: drive, stored: true)
            await rig.service.refresh().value
            #expect(rig.service.sources.first?.isOnline == false)
            let title = try #require(rig.service.snapshot.allTitles.first)
            let entry = try #require(title.primaryEntry)
            #expect(!entry.isAvailable)
            let opened = await rig.service.playEntry(entry, in: title)
            #expect(!opened && rig.actions.opened.isEmpty)
            #expect(try rig.store.sources().first?.isOnline == true)
        }

        @Test(arguments: [false, true])
        func installedConfiguredClosedHelperStaysUsable(stored: Bool) async throws {
            let root = try fixture.scratch()
            defer { try? FileManager.default.removeItem(at: root) }
            let rig = try Rig(root)
            defer { rig.close() }
            let bundle = root.appendingPathComponent("Fixture.app")
            let bridge = QuarkFSBridge(credentialsURL: root.appendingPathComponent("absent.json"),
                installedApplication: { bundle }, installedVersion: { "1.0" }, applicationRunning: { false },
                processFacts: { _ in nil }, loopbackListeners: { _ in [] },
                readSettings: { Data(#"{"infusePort":54321}"#.utf8) })
            let counter = OSAllocatedUnfairLock(initialState: 0)
            let provider = bridge.provider(starter: QuarkFSStarter(bridge: bridge,
                launch: { counter.withLock { $0 += 1 } }, timeout: 0, interval: 0))
            rig.drives.setProviders([provider], for: .webDAV)
            let source = try rig.store.upsertSource(.init(kind: .quarkFS, name: "时轨之门",
                path: provider.rootFolder.url.absoluteString, shareID: provider.id))
            let file = provider.rootFolder.url.appendingPathComponent("时轨之门.mkv")
            let entry = CinemaEntry(id: UUID().uuidString, sourceID: source.id, relativePath: "时轨之门.mkv",
                title: "时轨之门", stableURL: file)
            try rig.store.commit(.init(entries: [entry], missedPaths: []), for: source)
            try rig.store.setOnline(stored, sourceID: source.id)
            await rig.service.refresh().value
            #expect(rig.service.sources.first?.isOnline == true)
            await rig.service.scanSource(id: source.id)
            #expect(rig.service.scanReports[source.id]?.reasons[.notRunning] == 1)
            #expect(rig.service.sources.first?.isOnline == true)
            let title = try #require(rig.service.snapshot.allTitles.first)
            #expect(title.primaryEntry?.isAvailable == true)
            let opened = await rig.service.playEntry(entry, in: title)
            #expect(opened && rig.actions.urls == [file])
            #expect(counter.withLock { $0 } == 0) // This fixture's opener only captures the handoff.
        }

        private enum Plan: Sendable, Equatable { case ready, refused, delayedRoot, delayedChild, lostChild }

        /// Only a typed, passive listing; no implementation here can open a network connection.
        private struct ScriptDrive: RemoteDriveProvider {
            let drive: Drive
            let gate: Gate
            let mode = OSAllocatedUnfairLock(initialState: Plan.ready)
            let online = OSAllocatedUnfairLock(initialState: true)
            let measured: @Sendable () -> Void
            init(_ drive: Drive, gate: Gate, measured: @escaping @Sendable () -> Void = {}) {
                self.drive = drive; self.gate = gate; self.measured = measured
            }
            var id: String { drive.id }
            var displayName: String { drive.displayName }
            var rootFolder: RemoteDriveFolder { drive.rootFolder }
            var availability: RemoteDriveAvailability {
                let availableNow = online.withLock { $0 }
                measured()
                return availableNow ? .ready : .needsAttention(.init(message: "offline"))
            }
            func ownership(of url: URL) -> Int? { drive.ownership(of: url) }
            func listForScan(_ folder: RemoteDriveFolder, options: RemoteDriveScanOptions) async throws -> RemoteDriveScanListing {
                let plan = mode.withLock { $0 }
                if plan == .refused { throw RemoteDriveScanError(reason: .signInNeeded, httpStatus: 401) }
                if plan == .delayedRoot || ((plan == .delayedChild || plan == .lostChild) && folder != rootFolder) {
                    _ = await gate.wait() // Deliberately returns a provider error even after caller cancellation.
                    if plan == .lostChild { throw RemoteDriveScanError(reason: .notRunning) }
                    throw RemoteDriveScanError(reason: .signInNeeded, httpStatus: 401)
                }
                var entries = [drive.row("时轨之门.mkv")]
                if plan == .delayedChild || plan == .lostChild {
                    let url = drive.cloud?.url(itemID: "subfolder", name: "子目录") ?? rootFolder.url.appendingPathComponent("子目录")
                    entries.append(.init(url: url, name: "子目录", kind: .folder, size: nil,
                                         modified: nil, itemID: "subfolder"))
                }
                return .init(entries: entries)
            }
            func list(_ folder: RemoteDriveFolder) async throws -> [NetworkShareEntry] { throw CinemaError.invalidSource }
            func playbackSource(for entry: NetworkShareEntry) async throws -> MediaSource { throw CinemaError.invalidEntry }
            func downloadSubtitle(_ entry: NetworkShareEntry) async throws -> URL { throw CinemaError.invalidEntry }
        }


        // Hold one or two production availability observations, never the main actor or a listing.
        private struct HeldMeasurements: Sendable {
            private struct State {
                var remaining = 0
                var next = 0
                var gates: [Int: DispatchSemaphore] = [:]
                var departed = Set<Int>()
            }
            private let state = OSAllocatedUnfairLock(initialState: State())
            func arm(_ count: Int) { state.withLock { $0.remaining = count } }
            func entered(_ id: Int) -> Bool { state.withLock { $0.gates[id] != nil } }
            func departed(_ id: Int) -> Bool { state.withLock { $0.departed.contains(id) } }
            func hold() {
                let ticket = state.withLock { state -> (Int, DispatchSemaphore)? in
                    guard state.remaining > 0 else { return nil }
                    state.remaining -= 1; state.next += 1
                    let gate = DispatchSemaphore(value: 0); state.gates[state.next] = gate
                    return (state.next, gate)
                }
                guard let (id, gate) = ticket else { return }
                #expect(!Thread.isMainThread)
                #expect(gate.wait(timeout: .now() + 5) == .success)
                state.withLock { _ = $0.departed.insert(id) }
            }
            func release(_ id: Int) { state.withLock { $0.gates.removeValue(forKey: id) }?.signal() }
            func finish() {
                let gates = state.withLock { state in
                    defer { state.remaining = 0; state.gates.removeAll() }
                    return Array(state.gates.values)
                }
                for gate in gates { gate.signal() }
            }
        }

        @Test(arguments: ["markClose", "markOther", "markSame", "playClose", "playOpenDetail",
                          "playMark", "markPlay", "playNext", "stopMark", "stopPlay"])
        func return1ActionsKeepTheirOwnMeaning(_ scenario: String) async throws {
            let root = try fixture.scratch()
            defer { try? FileManager.default.removeItem(at: root) }
            let rig = try Rig(root); defer { rig.close() }
            let gate = Gate(); defer { gate.finish() }
            let held = HeldMeasurements(); defer { held.finish() }
            let drive = try Drive(.webDAV)
            let provider = ScriptDrive(drive, gate: gate, measured: { held.hold() })
            rig.drives.setProviders([provider], for: .webDAV)
            let source = try rig.store.upsertSource(.init(kind: .webDAV, name: "时轨之门",
                path: drive.rootFolder.url.absoluteString, shareID: drive.id))
            let first = "时轨之门", second = "星环战记"
            let entries = [first, second].map { name in
                CinemaEntry(id: UUID().uuidString, sourceID: source.id, relativePath: name + ".mkv",
                    title: name, isFilm: true, stableURL: drive.row(name + ".mkv").url)
            }
            try rig.store.commit(.init(entries: entries, missedPaths: []), for: source)
            let service = rig.service
            await service.refresh().value
            let a = try #require(service.snapshot.allTitles.first { $0.title == first })
            let b = try #require(service.snapshot.allTitles.first { $0.title == second })
            let aURL = try #require(a.primaryEntry?.stableURL), bURL = try #require(b.primaryEntry?.stableURL)
            func watched(_ url: URL) throws -> Int64? {
                try rig.db.scalarInt("SELECT watched FROM media WHERE path=?", [.text(url.absoluteString)])
            }
            service.openDetail(for: a)
            let marksFirst = scenario.hasPrefix("mark") || scenario == "stopMark"
            let twice = ["markOther", "markSame", "playMark", "markPlay", "playNext"].contains(scenario)
            held.arm(twice ? 2 : 1)
            let action = Task { marksFirst ? await service.markWatched(a, watched: true) : await service.play(a) }
            try await observed { held.entered(1) }
            var later: Task<Bool, Never>?
            switch scenario {
            case "markClose", "playClose": service.closeDetail()
            case "playOpenDetail": service.openDetail(for: b)
            case "markOther": later = Task { await service.markWatched(b, watched: true) }
            case "markSame": later = Task { await service.markWatched(a, watched: false) }
            case "playMark": later = Task { await service.markWatched(b, watched: true) }
            case "markPlay", "playNext": later = Task { await service.play(b) }
            case "stopMark", "stopPlay": service.stop()
            default: Issue.record("unexpected fixture")
            }
            if twice {
                try await observed { held.entered(2) }
                // The later measurement can finish first; writes must still respect the owner's order.
                held.release(2)
                try await observed { held.departed(2) }
            }
            held.release(1)
            let firstResult = await action.value
            let laterResult = await later?.value
            if scenario == "playNext" || scenario.hasPrefix("stop") {
                #expect(!firstResult)
            } else {
                #expect(firstResult, "a separate intent must not discard this action")
            }
            if twice { #expect(laterResult == true) }
            switch scenario {
            case "markClose": #expect(try watched(aURL) == 1)
            case "markOther": #expect(try watched(aURL) == 1 && watched(bURL) == 1)
            case "markSame": #expect(try watched(aURL) == 0)
            case "playClose", "playOpenDetail": #expect(rig.actions.urls == [aURL])
            case "playMark": #expect(rig.actions.urls == [aURL]); #expect(try watched(bURL) == 1)
            case "markPlay": #expect(rig.actions.urls == [bURL]); #expect(try watched(aURL) == 1)
            case "playNext": #expect(rig.actions.urls == [bURL])
            case "stopMark": #expect(try watched(aURL) == nil)
            case "stopPlay": #expect(rig.actions.urls.isEmpty)
            default: break
            }
        }

        @Test func return1FailedMarkMeasurementReportsTheActionError() async throws {
            let root = try fixture.scratch()
            defer { try? FileManager.default.removeItem(at: root) }
            let rig = try Rig(root); defer { rig.close() }
            let drive = try Drive(.webDAV)
            rig.drives.setProviders([drive], for: .webDAV)
            try seed(rig.store, kind: .webDAV, drive: drive, stored: true)
            await rig.service.refresh().value
            let title = try #require(rig.service.snapshot.allTitles.first)
            // The real store read now fails, not the provider.
            try rig.db.execute("ALTER TABLE cinema_source RENAME TO cinema_source_fixture")
            defer { try? rig.db.execute("ALTER TABLE cinema_source_fixture RENAME TO cinema_source") }
            #expect(!(await rig.service.markWatched(title, watched: true)))
            #expect(rig.service.lastError == FL("无法更新观看状态"))
            #expect(try rig.db.scalarInt("SELECT COUNT(*) FROM media WHERE watched=1") == 0)
        }

        @Test(arguments: [false, true])
        func cancelledRefusalDoesNotChangeStoreOrForgetEarlierRefusal(afterFirst: Bool) async throws {
            let root = try fixture.scratch()
            defer { try? FileManager.default.removeItem(at: root) }
            let rig = try Rig(root)
            defer { rig.close() }
            let gate = Gate(); defer { gate.finish() }
            let drive = try Drive(.webDAV)
            let provider = ScriptDrive(drive, gate: gate)
            rig.drives.setProviders([provider], for: .webDAV)
            let source = try seed(rig.store, kind: .webDAV, drive: drive, stored: true)
            await rig.service.refresh().value
            provider.mode.withLock { $0 = .refused }
            await rig.service.scanSource(id: source.id)
            #expect(rig.service.sources.first?.isOnline == false)
            let original = try rig.store.sources()
            await rig.service.refresh().value
            #expect(rig.service.sources.first?.isOnline == false)
            provider.mode.withLock { $0 = afterFirst ? .delayedChild : .delayedRoot }
            let late = Task { await rig.service.scanSource(id: source.id) }
            try await fixture.requireFirstRequest(gate)
            if afterFirst { try await observed { rig.service.sources.first?.isOnline == true } }
            rig.service.cancelScan(sourceID: source.id)
            gate.finish()
            await late.value
            await rig.service.refresh().value
            #expect(rig.service.sources.first?.isOnline == false)
            #expect(try rig.store.sources() == original)
            provider.mode.withLock { $0 = .ready }
            await rig.service.scanSource(id: source.id)
            #expect(rig.service.sources.first?.isOnline == true)
        }

        @Test func refusalExpiresOnRegistryRegistrationSourceRegistrationAndRestart() async throws {
            let root = try fixture.scratch()
            defer { try? FileManager.default.removeItem(at: root) }
            let rig = try Rig(root)
            defer { rig.close() }
            let drive = try Drive(.webDAV), gate = Gate(); defer { gate.finish() }
            let provider = ScriptDrive(drive, gate: gate)
            rig.drives.setProviders([provider], for: .webDAV)
            let source = try seed(rig.store, kind: .webDAV, drive: drive, stored: true)
            provider.mode.withLock { $0 = .refused }
            for phase in 0...2 {
                await rig.service.scanSource(id: source.id)
                #expect(rig.service.scanReports[source.id]?.reasons[.signInNeeded] == 1)
                #expect(rig.service.sources.first?.isOnline == false)
                if phase == 0 {
                    rig.drives.setProviders([provider], for: .webDAV)
                } else if phase == 1 {
                    try rig.store.removeSource(id: source.id)
                    _ = try rig.store.upsertSource(source)
                } else {
                    let reopened = CinemaService(library: rig.library, store: rig.store,
                        volumeMonitor: .init(notificationCenter: rig.center), artwork: rig.service.artwork,
                        preferencesProvider: { rig.preferences }, drivesProvider: { rig.drives }, mountedSharesProvider: { [] })
                    await reopened.refresh().value
                    #expect(reopened.sources.first?.isOnline == true)
                    reopened.stop()
                    return
                }
                await rig.service.refresh().value
                #expect(rig.service.sources.first?.isOnline == true)
            }
        }

        @Test func triggersReadCurrentStateWithoutListingOrScanning() async throws {
            let root = try fixture.scratch()
            defer { try? FileManager.default.removeItem(at: root) }
            let rig = try Rig(root); defer { rig.close() }
            let drive = try Drive(.webDAV), gate = Gate(); defer { gate.finish() }
            let provider = ScriptDrive(drive, gate: gate)
            let source = try seed(rig.store, kind: .webDAV, drive: drive, stored: true)
            rig.service.start()
            try await observed { !rig.service.isLoading && rig.service.sources.first?.isOnline == false }
            let saved = try rig.store.sources()
            rig.drives.setProviders([provider], for: .webDAV)
            try await observed { rig.service.sources.first?.isOnline == true }
            let version = rig.drives.resolutionCacheRevision
            provider.online.withLock { $0 = false }
            rig.drives.notifyReadinessChanged()
            try await observed { rig.service.sources.first?.isOnline == false }
            #expect(rig.drives.resolutionCacheRevision == version)
            provider.online.withLock { $0 = true }
            rig.center.post(name: NSApplication.didBecomeActiveNotification, object: nil)
            try await observed { rig.service.sources.first?.isOnline == true }
            provider.online.withLock { $0 = false }
            rig.service.start()
            try await observed { rig.service.sources.first?.isOnline == false }
            provider.online.withLock { $0 = true }
            rig.center.post(name: NSWorkspace.didMountNotification, object: nil,
                            userInfo: [NSWorkspace.volumeURLUserInfoKey: root])
            try await observed { rig.service.sources.first?.isOnline == true }
            provider.online.withLock { $0 = false }
            rig.center.post(name: NSWorkspace.didUnmountNotification, object: nil,
                            userInfo: [NSWorkspace.volumeURLUserInfoKey: root])
            try await observed { rig.service.sources.first?.isOnline == false }
            #expect(try rig.store.sources() == saved)
            // A scan intersects cloud-provider removal. Re-registration must recover from its saved 0.
            rig.drives.removeProviders(for: .webDAV)
            await rig.service.scanSource(id: source.id)
            #expect(try rig.store.sources().first?.isOnline == false)
            provider.online.withLock { $0 = true }
            rig.drives.setProviders([provider], for: .webDAV)
            try await observed { rig.service.sources.first?.isOnline == true }
            #expect(try rig.store.sources().first?.isOnline == false)
            rig.service.stop()
            rig.drives.removeProviders(for: .webDAV)
            #expect(rig.service.sources.first?.isOnline == true)
        }

        @Test func realCloudConfigurationGapRecoversFromAnOfflineScan() async throws {
            let root = try fixture.scratch(); defer { try? FileManager.default.removeItem(at: root) }
            let rig = try Rig(root); defer { rig.close() }
            let key = String(repeating: "a", count: 32), drive = try Drive(.oneDrive)
            let vault = CloudTokenVault(store: InMemoryCloudCredentials()), browser = FakeCloudBrowser()
            try vault.save(.init(refreshToken: "fixture", accessToken: "fixture", accessTokenExpiry: .distantFuture),
                           service: .oneDrive, accountKey: key)
            try rig.preferences.setCloudAccounts([.init(service: .oneDrive, key: key)])
            rig.preferences.value.cloudDeveloper.oneDriveClientID = "fixture"
            let noService = try #require(URL(string: "http://127.0.0.1:0"))
            let oauth = CloudOAuthEndpoints(authorize: noService, token: noService)
            let cloud = CloudAccountsStore(preferences: rig.preferences, library: rig.library, registry: rig.drives,
                vault: vault, browser: browser, endpoints: .init(oneDriveOAuth: oauth, googleOAuth: oauth,
                oneDriveAPI: noService, googleAPI: noService), readConfiguration: { .init(infoDictionary: nil, developer: $0) })
            let source = try seed(rig.store, kind: .oneDrive, drive: drive, stored: true)
            rig.service.start()
            try await observed { rig.service.sources.first?.isOnline == true }
            rig.preferences.value.cloudDeveloper.oneDriveClientID = ""
            cloud.configurationDidChange()
            // Keep the gap open deterministically. The scan cannot issue a cloud request without a provider.
            try await observed { rig.drives.provider(id: drive.id) == nil && rig.service.sources.first?.isOnline == false }
            await rig.service.scanSource(id: source.id)
            #expect(try rig.store.sources().first?.isOnline == false)
            rig.preferences.value.cloudDeveloper.oneDriveClientID = "fixture-new"
            cloud.configurationDidChange()
            try await observed { rig.service.sources.first?.isOnline == true }
            #expect(rig.service.snapshot.allTitles.first?.primaryEntry?.isAvailable == true)
            #expect(try rig.store.sources().first?.isOnline == false)
            #expect(cloud.accounts.first?.state == .connected && browser.opened.isEmpty)
        }

        @Test func oneObservationPerDriveOffMainAndOutsideSQLiteLock() async throws {
            let root = try fixture.scratch()
            defer { try? FileManager.default.removeItem(at: root) }
            let rig = try Rig(root); defer { rig.close() }
            let store = try CinemaStore(database: rig.db, volumeResolver: .init(probe: rig.volumes))
            let drive = try Drive(.webDAV), gate = Gate(); defer { gate.finish() }
            let measurements = OSAllocatedUnfairLock(initialState: [(main: Bool, locked: Bool, ms: Double)]())
            let provider = ScriptDrive(drive, gate: gate) {
                let started = ProcessInfo.processInfo.systemUptime
                let main = Thread.isMainThread
                let done = DispatchSemaphore(value: 0)
                DispatchQueue.global().async { _ = try? store.sources(); done.signal() }
                let locked = done.wait(timeout: .now() + 3) != .success
                let ms = (ProcessInfo.processInfo.systemUptime - started) * 1000
                measurements.withLock { $0.append((main, locked, ms)) }
            }
            rig.drives.setProviders([provider], for: .webDAV)
            for _ in 0..<3 { _ = try seed(store, kind: .webDAV, drive: drive, stored: false) }
            let service = CinemaService(library: rig.library, store: store, volumeMonitor: .init(notificationCenter: rig.center),
                artwork: rig.service.artwork, preferencesProvider: { rig.preferences }, drivesProvider: { rig.drives },
                mountedSharesProvider: { [] })
            defer { service.stop() }
            await service.refresh().value
            let measured = measurements.withLock { $0 }
            #expect(measured.count == 1)
            #expect(measured.allSatisfy { !$0.main && !$0.locked })
            #expect(service.sources.count == 3 && service.sources.allSatisfy(\.isOnline))
            if let sample = measured.first { print("CinemaDriveReadinessTests observation_ms=\(sample.ms)") }
        }

        @Test func aSlowRefreshCannotPermanentlyUndoANewerLoginSignal() async throws {
            let root = try fixture.scratch(); defer { try? FileManager.default.removeItem(at: root) }
            let marker = try fixture.directory(root, "marker")
            let rig = try Rig(root); defer { rig.close() }
            let drive = try Drive(.webDAV), gate = Gate(); defer { gate.finish() }
            let showMarker = OSAllocatedUnfairLock(initialState: false)
            let arm = OSAllocatedUnfairLock(initialState: false), captured = OSAllocatedUnfairLock(initialState: false)
            let permit = DispatchSemaphore(value: 0); defer { permit.signal() }
            let provider = ScriptDrive(drive, gate: gate) {
                let first = arm.withLock { value in let first = value; value = false; return first }
                if first {
                    captured.withLock { $0 = true }
                    _ = permit.wait(timeout: .now() + 5)
                }
            }
            provider.online.withLock { $0 = false }
            rig.drives.setProviders([provider], for: .webDAV)
            try seed(rig.store, kind: .webDAV, drive: drive, stored: true)
            let service = CinemaService(library: rig.library, store: rig.store,
                volumeMonitor: .init(notificationCenter: rig.center), artwork: rig.service.artwork,
                preferencesProvider: { rig.preferences }, drivesProvider: { rig.drives },
                mountedSharesProvider: { showMarker.withLock { $0 } ? [marker] : [] })
            defer { service.stop() }
            service.start(); await service.refresh().value
            #expect(service.sources.first?.isOnline == false)
            provider.online.withLock { $0 = true }
            arm.withLock { $0 = true }
            let old = service.refresh()
            try await observed { captured.withLock { $0 } }
            provider.online.withLock { $0 = false }
            showMarker.withLock { $0 = true }
            rig.drives.notifyReadinessChanged()
            // The comparison has returned: the menu includes the new signal's marker while the
            // published source is still offline. The pre-signal result remains held off-main.
            try await observed { service.connectableDrives.contains { $0.rootURL == marker } }
            permit.signal(); await old.value
            try await observed { !service.isLoading && service.sources.first?.isOnline == false &&
                service.connectableDrives.contains { $0.rootURL == marker } }
        }

        private struct InterruptedTraversal: CinemaRemoteListing {
            let live: CinemaLiveRemoteListing
            let gate: Gate
            let drive: Drive?
            let lost: OSAllocatedUnfairLock<Bool>
            let googleRootBlocked = OSAllocatedUnfairLock(initialState: false)
            var revision: UInt64 { live.revision }
            func root(for s: CinemaSource) throws -> RemoteDriveFolder { try live.root(for: s) }
            func configuredRoot(for s: CinemaSource) throws -> RemoteDriveFolder { try live.configuredRoot(for: s) }
            func isReady(for s: CinemaSource) -> Bool { live.isReady(for: s) }
            func readings(for sources: [CinemaSource], mounts: [URL]) -> CinemaDriveReadings { live.readings(for: sources, mounts: mounts) }
            func stableURL(for e: NetworkShareEntry, source: CinemaSource) throws -> URL { try live.stableURL(for: e, source: source) }
            func listForScan(_ folder: RemoteDriveFolder, source: CinemaSource, options: RemoteDriveScanOptions) async throws -> RemoteDriveScanListing {
                let first = try root(for: source)
                if first.url == folder.url {
                    // Google drive.file enumerates only picked items; it has no child folder to gate.
                    if source.kind == .googleDrive, googleRootBlocked.withLock({ $0 }) {
                        _ = await gate.wait()
                        if lost.withLock({ $0 }) { throw CinemaScanListingError(reason: .vanished) }
                    }
                    let child = drive?.cloud?.url(itemID: "subfolder", name: "Sub") ?? folder.url.appendingPathComponent("Sub", isDirectory: true)
                    let item = drive?.row("雾港的回声.mkv") ?? .init(url: folder.url.appendingPathComponent("雾港的回声.mkv"), name: "雾港的回声.mkv",
                                                               kind: .media, size: nil, modified: nil)
                    return .init(entries: [item, .init(url: child, name: "Sub", kind: .folder, size: nil, modified: nil, itemID: "subfolder")])
                }
                _ = await gate.wait()
                if lost.withLock({ $0 }) {
                    throw CinemaScanListingError(reason: source.kind == .quarkFS ? .notRunning : .vanished)
                }
                return .init(entries: [])
            }
        }

        @Test(arguments: [CinemaSourceKind.webDAV, .quarkFS, .oneDrive, .googleDrive, .mountedShare])
        func interruptionPerFamilyKeepsAcceptedEntriesAndRecoversWithoutRescan(_ kind: CinemaSourceKind) async throws {
            let root = try fixture.scratch(); defer { try? FileManager.default.removeItem(at: root) }
            let mount = try fixture.directory(root, "share")
            _ = try fixture.directory(mount, "Sub")
            _ = try fixture.video(mount, "雾港的回声.mkv")
            let lost = OSAllocatedUnfairLock(initialState: false), launches = OSAllocatedUnfairLock(initialState: 0)
            let mounts: @Sendable () -> [URL] = { lost.withLock { $0 } ? [] : [mount] }
            let gate = Gate(); defer { gate.finish() }
            let rig = try Rig(root); defer { rig.close() }
            let drive = kind.isRemote ? try Drive(kind) : nil
            if let drive {
                if kind == .quarkFS {
                    var q = WebDAVDriveProvider(id: drive.id, displayName: "Quark fixture", baseURL: { drive.rootFolder.url },
                        prepare: { _ in launches.withLock { $0 += 1 } }, isQuarkFS: true,
                        isReadyPassively: { !lost.withLock { $0 } }, passiveScanReadiness: { lost.withLock { $0 } ? .notRunning : nil })
                    q.passiveQuarkSnapshot = { (lost.withLock { $0 } ? .notRunning : .availableLegacy(drive.rootFolder.url), "test-1") }
                    rig.drives.setProviders([q], for: .quarkFS)
                } else {
                    let provider = ScriptDrive(drive, gate: gate)
                    rig.drives.setProviders([provider], for: .webDAV)
                }
            }
            let live = CinemaLiveRemoteListing(registry: rig.drives, mountedShares: mounts)
            let listing = InterruptedTraversal(live: live, gate: gate, drive: drive, lost: lost)
            let service = CinemaService(library: rig.library, store: rig.store, scanner: CinemaScanner(remoteListing: listing),
                volumeMonitor: .init(notificationCenter: rig.center), artwork: rig.service.artwork,
                preferencesProvider: { rig.preferences }, drivesProvider: { rig.drives }, mountedSharesProvider: mounts)
            defer { service.stop() }
            let source = try seed(rig.store, kind: kind, drive: drive, mount: mount, stored: true)
            service.start(); await service.refresh().value
            if kind == .googleDrive {
                // Save a genuine, completed flat listing first; a refused in-flight replacement
                // listing must preserve that exact picked item, not invent a traversable folder.
                await service.scanSource(id: source.id)
                #expect(service.scanReports[source.id] == nil)
                #expect(try rig.store.loadCatalog(persistHistory: false).entries.contains { $0.sourceID == source.id && $0.relativePath == "雾港的回声.mkv" })
                listing.googleRootBlocked.withLock { $0 = true }
            }
            let running = Task { await service.scanSource(id: source.id) }
            try await fixture.requireFirstRequest(gate)
            lost.withLock { $0 = true }
            if kind != .quarkFS, let p = rig.drives.provider(id: drive?.id ?? "") as? ScriptDrive {
                p.online.withLock { $0 = false }
            }
            gate.finish(); await running.value
            #expect(service.sources.first?.isOnline == (kind == .quarkFS))
            #expect((service.scanReports[source.id]?.reasons.values.reduce(0, +) ?? 0) > 0)
            if kind == .quarkFS { #expect(service.scanReports[source.id]?.reasons[.notRunning] == 1) }
            #expect(try rig.store.visibleScannedEntryCount(for: source.id) > 0)
            #expect(try rig.store.loadCatalog(persistHistory: false).entries.contains { $0.sourceID == source.id && $0.relativePath == "雾港的回声.mkv" })
            lost.withLock { $0 = false }
            if let p = rig.drives.provider(id: drive?.id ?? "") as? ScriptDrive { p.online.withLock { $0 = true } }
            await service.refresh().value
            #expect(service.sources.first?.isOnline == true && launches.withLock { $0 } == 0)
        }

        @Test func disappearingMountCannotPublishRowsFromAReplacedPhysicalRoot() async throws {
            let root = try fixture.scratch(); defer { try? FileManager.default.removeItem(at: root) }
            let mount = try fixture.directory(root, "share")
            _ = try fixture.directory(mount, "Sub")
            _ = try fixture.video(mount, "雾港的回声.mkv")
            let lost = OSAllocatedUnfairLock(initialState: false)
            let mounts: @Sendable () -> [URL] = { lost.withLock { $0 } ? [] : [mount] }
            let rig = try Rig(root); defer { rig.close() }
            let gate = Gate(); defer { gate.finish() }
            let listing = InterruptedTraversal(live: .init(registry: rig.drives, mountedShares: mounts),
                                               gate: gate, drive: nil, lost: lost)
            let service = CinemaService(library: rig.library, store: rig.store, scanner: CinemaScanner(remoteListing: listing),
                volumeMonitor: .init(notificationCenter: rig.center), artwork: rig.service.artwork,
                preferencesProvider: { rig.preferences }, drivesProvider: { rig.drives }, mountedSharesProvider: mounts)
            defer { service.stop() }
            let source = try seed(rig.store, kind: .mountedShare, drive: nil, mount: mount, stored: true)
            await service.refresh().value
            let before = try rig.store.loadCatalog(persistHistory: false).entries.map(\.id)
            let running = Task { await service.scanSource(id: source.id) }
            try await fixture.requireFirstRequest(gate)
            try FileManager.default.moveItem(at: mount, to: root.appendingPathComponent("old"))
            _ = try fixture.directory(root, "share")
            lost.withLock { $0 = true }
            gate.finish(); await running.value
            #expect(service.sources.first?.isOnline == false)
            #expect(service.scanReports[source.id]?.reasons[.vanished] == 1)
            #expect(try rig.store.loadCatalog(persistHistory: false).entries.map(\.id) == before)
        }

        private struct RefusedRoot: CinemaRemoteListing {
            let live: CinemaLiveRemoteListing
            var revision: UInt64 { live.revision }
            func root(for s: CinemaSource) throws -> RemoteDriveFolder { try live.root(for: s) }
            func configuredRoot(for s: CinemaSource) throws -> RemoteDriveFolder { try live.configuredRoot(for: s) }
            func isReady(for s: CinemaSource) -> Bool { live.isReady(for: s) }
            func readings(for s: [CinemaSource], mounts: [URL]) -> CinemaDriveReadings { live.readings(for: s, mounts: mounts) }
            func listForScan(_ folder: RemoteDriveFolder, source: CinemaSource, options: RemoteDriveScanOptions) async throws -> RemoteDriveScanListing {
                throw CinemaScanListingError(reason: .signInNeeded, httpStatus: 401)
            }
        }

        @Test func quarkGenerationInvalidatesOnlyTheRefusalForThatGeneration() async throws {
            let root = try fixture.scratch(); defer { try? FileManager.default.removeItem(at: root) }
            let rig = try Rig(root); defer { rig.close() }
            let drive = try Drive(.quarkFS), epoch = OSAllocatedUnfairLock(initialState: "engine-1")
            var q = WebDAVDriveProvider(id: drive.id, displayName: "Fake Quark", baseURL: { drive.rootFolder.url },
                                        isQuarkFS: true)
            q.passiveQuarkSnapshot = { (.availableLegacy(drive.rootFolder.url), epoch.withLock { $0 }) }
            rig.drives.setProviders([q], for: .quarkFS)
            let source = try seed(rig.store, kind: .quarkFS, drive: drive, stored: true)
            let service = CinemaService(library: rig.library, store: rig.store,
                scanner: CinemaScanner(remoteListing: RefusedRoot(live: .init(registry: rig.drives, mountedShares: { [] }))),
                volumeMonitor: .init(notificationCenter: rig.center), artwork: rig.service.artwork,
                preferencesProvider: { rig.preferences }, drivesProvider: { rig.drives }, mountedSharesProvider: { [] })
            defer { service.stop() }
            await service.refresh().value; await service.scanSource(id: source.id)
            #expect(service.scanReports[source.id]?.reasons[.signInNeeded] == 1)
            await service.refresh().value
            #expect(service.sources.first?.isOnline == false)
            let original = rig.drives.resolutionCacheRevision
            epoch.withLock { $0 = "engine-2" }
            await service.refresh().value
            #expect(service.sources.first?.isOnline == true)
            #expect(rig.drives.resolutionCacheRevision == original)
        }

        @Test func aRefusedReadyDriveDoesNotHideAStartableHelperWithNoGeneration() {
            let stamp = CinemaReadinessStamp(registration: UUID(), revision: 1, generation: nil)
            var readings = CinemaDriveReadings()
            readings.sources["test"] = .init(state: .usable, stamp: stamp)
            #expect(readings.applying(["test": stamp])["test"]?.state == .unavailable)
            readings.sources["test"]?.state = .startable
            #expect(readings.applying(["test": stamp])["test"]?.state == .startable)
        }

        @Test func refusesUnstartableReasonsAndWrongOwnershipDespiteStoredOnline() async throws {
            let root = try fixture.scratch(); defer { try? FileManager.default.removeItem(at: root) }
            let rig = try Rig(root); defer { rig.close() }
            let drive = try Drive(.quarkFS), launches = OSAllocatedUnfairLock(initialState: 0)
            let origin = drive.rootFolder.url
            let sample = OSAllocatedUnfairLock(initialState: QuarkFSBridge.Status.notInstalled)
            let owns = OSAllocatedUnfairLock(initialState: true)
            var q = WebDAVDriveProvider(id: drive.id, displayName: "Fake Quark", baseURL: { origin },
                prepare: { _ in launches.withLock { $0 += 1 } }, owning: { owns.withLock { $0 } }, isQuarkFS: true)
            q.passiveQuarkSnapshot = { (sample.withLock { $0 }, "epoch") }
            rig.drives.setProviders([q], for: .quarkFS)
            try seed(rig.store, kind: .quarkFS, drive: drive, stored: true)
            for condition in [QuarkFSBridge.Status.notInstalled, .needsSetup, .portTaken, .availableLegacy(origin)] {
                sample.withLock { $0 = condition }
                owns.withLock { $0 = condition != .availableLegacy(origin) }
                await rig.service.refresh().value
                let title = try #require(rig.service.snapshot.allTitles.first), entry = try #require(title.primaryEntry)
                #expect(!entry.isAvailable && rig.service.sources.first?.isOnline == false)
                #expect(await rig.service.playEntry(entry, in: title) == false)
            }
            #expect(launches.withLock { $0 } == 0 && rig.actions.opened.isEmpty)
            owns.withLock { $0 = true }
            await rig.service.refresh().value
            #expect(rig.service.sources.first?.isOnline == true)
        }
    }
}
