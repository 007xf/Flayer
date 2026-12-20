import Foundation
import Testing
@testable import Flayer

@MainActor
@Suite("Cloud remote rename and library identity", .serialized)
struct CloudRenameIdentityTests {
    private struct OfflineDrive: RemoteDriveResolving {
        let address: CloudDriveAddress
        func owns(_ url: URL) -> Bool { address.owns(url) }
        func driveID(of url: URL) -> String? { owns(url) ? address.driveID : nil }
        func resolve(_ source: MediaSource) async throws -> MediaSource { throw CancellationError() }
        func version(of source: MediaSource) async throws -> RemoteDriveVersion? { nil }
    }

    private func source(_ address: CloudDriveAddress, id: String, name: String) -> MediaSource {
        let url = address.url(itemID: id, name: name)
        return address.stableSource(for: .init(url: url, name: name, kind: .media, size: 2048, modified: nil, itemID: id))
    }

    @Test(arguments: [CloudService.googleDrive, .oneDrive])
    func preservesNamedLegacyRowAndItsAnnotationsAfterReopening(_ service: CloudService) async throws {
        let directory = try ArtworkTestSupport.scratchFolder("cloud-id")
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = directory.appendingPathComponent("library.sqlite")
        let address = CloudDriveAddress(service: service, accountKey: String(repeating: "a", count: 32))
        let original = source(address, id: "id%_42", name: "Episode #1.mp4")
        let renamed = source(address, id: "id%_42", name: "第一话（修订）.mkv")
        #expect(original.url != renamed.url)
        #expect(renamed.url.pathExtension == "mkv")
        // The pre-fix format used named URLs under a UNIQUE path and numeric media_id foreign keys.
        // Seed that SQL representation directly, not through a writer that already knows the new behavior.
        let id: Int64 = 41
        do {
            let library = MediaLibrary(databaseURL: store)
            defer { library.close() }
            let db = try #require(library.database)
            try db.transaction {
                try db.run("INSERT INTO media(id,path,title,duration,resume_position,rating,last_played,play_count) VALUES(?,?,'old',120,37,4,1,1)",
                           [.integer(id), .text(original.url.absoluteString)])
                try db.run("INSERT INTO favorites(media_id,note) VALUES(?,'preserve me')", [.integer(id)])
                try db.run("INSERT INTO history(media_id,path,title) VALUES(?,?,'old title')", [.integer(id), .text(original.url.absoluteString)])
                try db.run("INSERT INTO bookmarks(media_id,path,title,time) VALUES(?,?,'scene one',19)", [.integer(id), .text(original.url.absoluteString)])
                try db.run("INSERT INTO subtitles(media_id,path,language) VALUES(?,'/synthetic.srt','en')", [.integer(id)])
                try db.run("INSERT INTO media_track_counts(media_id,audio_count,subtitle_count) VALUES(?,2,3)", [.integer(id)])
            }
        }
        let library = MediaLibrary(databaseURL: store, drives: OfflineDrive(address: address))
        defer { library.close() }
        let db = try #require(library.database)
        let normalized = try #require(MediaPersistence.resumeSource(renamed))
        #expect(library.resumePosition(for: original) == 37)
        #expect(library.resumePosition(for: normalized) == 37)
        #expect(library.resumePosition(for: renamed.url) == 37)
        #expect(library.item(for: renamed.url)?.id == id)
        #expect(library.item(for: renamed.url)?.rating == 4)
        #expect(library.isFavorite(url: renamed.url))
        #expect(library.bookmarks(for: renamed.url).map(\.title) == ["scene one"])
        #expect(library.subtitles(for: renamed.url).map(\.language) == ["en"])
        let otherAccount = CloudDriveAddress(service: service, accountKey: String(repeating: "b", count: 32))
        let otherService = CloudDriveAddress(service: service == .googleDrive ? .oneDrive : .googleDrive, accountKey: address.accountKey)
        let decoys = [source(otherAccount, id: "id%_42", name: "Episode #1.mp4"),
                      source(otherService, id: "id%_42", name: "Episode #1.mp4"),
                      source(address, id: "id%_4", name: "Episode #1.mp4"),
                      source(address, id: "id%_420", name: "Episode #1.mp4"),
                      source(address, id: "idX_42", name: "Episode #1.mp4")]
        for decoy in decoys {
            #expect(library.resumePosition(for: decoy) == nil)
            #expect(!library.isFavorite(url: decoy.url))
        }
        var wrongClaim = renamed
        wrongClaim.driveID = otherAccount.driveID
        #expect(MediaPersistence.resumeSource(wrongClaim) == nil)
        #expect(library.resumePosition(for: wrongClaim) == nil)
        library.saveResumePosition(source: wrongClaim, seconds: 81, duration: 120)
        #expect(library.resumePosition(for: original) == 37)
        let request = [renamed.url.absoluteString, original.url.absoluteString] + decoys.map { $0.url.absoluteString }
        let before = library.watchStateQueryCount
        let states = await library.watchStates(for: request)
        #expect(library.watchStateQueryCount == before + 1)
        #expect(Set(states.keys) == Set(request.prefix(2)))
        #expect(states[renamed.url.absoluteString]?.position == 37)
        #expect(states[renamed.url.absoluteString]?.audioTrackCount == 2)
        #expect(states[renamed.url.absoluteString]?.subtitleTrackCount == 3)

        library.notePlaybackOpened(source: renamed, resumeSource: normalized)
        library.saveResumePosition(source: normalized, seconds: 73, duration: 120)
        #expect(library.resumePosition(for: original) == 73)
        #expect(try db.scalarInt("SELECT COUNT(*) FROM media") == 1)
        #expect(try db.scalarInt("SELECT COUNT(*) FROM history WHERE media_id = ?", [.integer(id)]) == 2)
        #expect(try db.query("SELECT path FROM history ORDER BY id DESC LIMIT 1").first?["path"]?.stringValue == renamed.url.absoluteString)
        #expect(try db.scalarInt("SELECT play_count FROM media WHERE id = ?", [.integer(id)]) == 2)
        // Literal 0.6.2 queries (baseline commit 4f69eff): the previous binary still finds the
        // named URL and its annotations after the new binary plays a renamed file.
        #expect(try db.query("SELECT resume_position FROM media WHERE path = ? LIMIT 1",
                             [.text(original.url.absoluteString)]).first?["resume_position"]?.doubleValue == 73)
        #expect(try db.query("SELECT * FROM bookmarks WHERE media_id = ? ORDER BY time ASC",
                             [.integer(id)]).first?["title"]?.stringValue == "scene one")
        #expect(db.userVersion == 3)
        #expect(try library.toggleFavoritePersisted(url: renamed.url) == false)
        #expect(!library.isFavorite(url: original.url))
        #expect(try library.toggleFavoritePersisted(url: renamed.url))
        #expect(library.isFavorite(url: original.url))
        let result = library.setWatched([renamed], watched: true, persistHistory: true)
        #expect(result.marked == [renamed.url.absoluteString])
        #expect(library.item(for: original.url)?.watched == true)
        #expect(try db.scalarInt("SELECT COUNT(*) FROM media") == 1)
        #expect(library.isFavorite(url: renamed.url))
    }

    @Test(arguments: [CloudService.googleDrive, .oneDrive])
    func cachesScopeByStableItemAndStrongVersion(_ service: CloudService) throws {
        let address = CloudDriveAddress(service: service, accountKey: String(repeating: "c", count: 32))
        let other = CloudDriveAddress(service: service, accountKey: String(repeating: "d", count: 32))
        let first = source(address, id: "movie", name: "old.m4v")
        let second = source(address, id: "movie", name: "renamed.mp4")
        let otherItem = source(address, id: "movie-next", name: "renamed.mp4")
        let otherAccount = source(other, id: "movie", name: "renamed.mp4")
        func bytes(_ input: MediaSource, _ size: Int64 = 2048, _ tag: String = "etag-v1") -> RemoteCacheIdentity? {
            RemoteCacheRouting.driveIdentity(driveID: input.driveID!, stable: input.url, version: .init(size: size, etag: tag))
        }
        func frame(_ input: MediaSource, _ size: Int64 = 2048, _ tag: String = "etag-v1") -> String {
            DriveFileIdentity(source: .remote(driveID: input.driveID!), libraryPath: input.url.absoluteString,
                              size: size, modified: nil, etag: tag).cacheKey
        }
        let previous = try #require(bytes(first))
        #expect(bytes(second) == previous)
        #expect(bytes(second, 2049) != previous)
        #expect(bytes(second, 2048, "etag-v2") != previous)
        #expect(bytes(second, 2048, "W/weak") == nil)
        #expect(bytes(otherItem) != previous && bytes(otherAccount) != previous)
        #expect(frame(first) == frame(second))
        #expect(frame(second) != frame(second, 2049) && frame(second) != frame(second, 2048, "etag-v2"))
        #expect(frame(second) != frame(otherItem) && frame(second) != frame(otherAccount))
        #expect(RemoteCacheRouting.driveIdentity(driveID: other.driveID, stable: second.url,
                                                  version: .init(size: 2048, etag: "etag-v1")) == nil)
        let malformed = try #require(URL(string: second.url.absoluteString + "?foo=bar"))
        #expect(RemoteCacheRouting.driveIdentity(driveID: address.driveID, stable: malformed,
                                                  version: .init(size: 2048, etag: "etag-v1")) == nil)
    }

    @Test(arguments: [CloudService.googleDrive, .oneDrive])
    func aRenamedItemReadsItsActualSparseBytesAfterStoreReopen(_ service: CloudService) async throws {
        let folder = try ArtworkTestSupport.scratchFolder("cloud-renamed-bytes")
        defer { try? FileManager.default.removeItem(at: folder) }
        let address = CloudDriveAddress(service: service, accountKey: String(repeating: "e", count: 32))
        let other = CloudDriveAddress(service: service, accountKey: String(repeating: "f", count: 32))
        func cache() -> RemoteByteStore {
            RemoteByteStore(root: folder, capacity: 1024, blockSize: 16, minimumFreeSpace: 0, freeSpace: { _ in 4096 })
        }
        func key(_ account: CloudDriveAddress, _ name: String, _ tag: String) throws -> RemoteCacheIdentity {
            try #require(RemoteCacheRouting.driveIdentity(driveID: account.driveID, stable: account.url(itemID: "asset", name: name),
                                                          version: .init(size: 32, etag: tag)))
        }
        let old = try key(address, "old.mkv", "etag-a")
        let renamed = try key(address, "new.mkv", "etag-a")
        let replaced = try key(address, "new.mkv", "etag-b")
        let foreign = try key(other, "new.mkv", "etag-a")
        let bytes = Data((0..<16).map(UInt8.init))
        do {
            let writer = cache()
            #expect(await writer.write(bytes, at: 16, for: old))
        }
        let reader = cache()
        #expect(await reader.coveredRanges(for: renamed) == [16..<32])
        #expect(await reader.read(16..<32, for: renamed) == bytes)
        #expect(await reader.bytesPresent(for: replaced) == 0)
        #expect(await reader.bytesPresent(for: foreign) == 0)
    }

    @Test func manualPlacementsSurviveACloudRenameWithoutAPlaybackRow() throws {
        let directory = try ArtworkTestSupport.scratchFolder("cloud-id-placement")
        defer { try? FileManager.default.removeItem(at: directory) }
        let dbURL = directory.appendingPathComponent("library.sqlite")
        let library = MediaLibrary(databaseURL: dbURL)
        defer { library.close() }
        let store = try #require(library.artworkStore)
        let address = CloudDriveAddress(service: .oneDrive, accountKey: String(repeating: "b", count: 32))
        let original = address.url(itemID: "opaque/entry", name: "first.mp4").absoluteString
        let renamed = address.url(itemID: "opaque/entry", name: "renamed.m4v").absoluteString
        let wrong = address.url(itemID: "opaque/entry2", name: "first.mp4").absoluteString
        try store.setPlacement(path: original, role: .special, seriesKey: "synthetic", tmdbRef: "17")
        #expect(store.placement(forPath: renamed)?.tmdbRef == "17")
        #expect(store.placement(forPath: wrong) == nil)
        let reader = TitleDetailLocalReader(databaseURL: dbURL)
        #expect(reader.readPlacements(paths: [renamed, wrong])[renamed]?.role == .special)
        try store.setPlacements(paths: [renamed], role: .film, seriesKey: "synthetic", preserveExistingTMDBRef: true)
        #expect(store.placementCount == 1)
        #expect(store.placement(forPath: original)?.role == .film)
        #expect(store.placement(forPath: renamed)?.tmdbRef == "17")
        try store.removePlacement(forPath: renamed)
        #expect(store.placementCount == 0)
    }

    @Test func googleSnapshotPreservesSessionOverridesAndBrowserTieOrder() throws {
        let directory = try ArtworkTestSupport.scratchFolder("google-picker-snapshot")
        defer { try? FileManager.default.removeItem(at: directory) }
        let library = MediaLibrary(databaseURL: directory.appendingPathComponent("library.sqlite"))
        defer { library.close() }
        var history = true
        let picks = CloudPickedItemsStore(library: library, recordsHistory: { history })
        let address = CloudDriveAddress(service: .googleDrive, accountKey: String(repeating: "a", count: 32))
        let names = ["z9", "同名.mp4", "z02", "同名.mp4", "Épisode 7", "同名.mp4", "Z2", "z10"]
        let values = names.enumerated().map { i, name in
            CloudPickedItem(accountKey: address.accountKey, fileID: "id-\(i)", name: name, mimeType: "video/mp4",
                            size: 2048, version: "one", addedAt: Date(timeIntervalSince1970: Double(5 - i % 3)))
        }
        try picks.save(values, accountKey: address.accountKey, context: picks.writeContext())
        history = false
        let changed = CloudPickedItem(accountKey: address.accountKey, fileID: "id-0", name: "B", mimeType: "video/mp4",
                                      size: 4096, version: "two", addedAt: Date(timeIntervalSince1970: 2))
        try picks.save([changed], accountKey: address.accountKey, context: picks.writeContext())
        let snapshot = try picks.snapshot(accountKey: address.accountKey)
        #expect(snapshot.count == values.count && snapshot.contains(changed))
        let old = NetworkShareBrowser.sorted(try picks.items(accountKey: address.accountKey).map {
            NetworkShareEntry(url: address.url(itemID: $0.fileID, name: $0.name), name: $0.name, kind: .media,
                              size: $0.size, modified: nil, itemID: $0.fileID)
        })
        let sorted = CloudPickedItem.inSelectionOrder(snapshot)
        #expect(sorted.map(\.fileID) == (try picks.items(accountKey: address.accountKey)).map(\.fileID))
        #expect(old.filter { $0.name == "同名.mp4" }.compactMap(\.itemID) == ["id-5", "id-1", "id-3"])
    }

    @Test func ambiguousExistingRowsPreferExactOtherwiseLatestWithoutDeletingEither() throws {
        let directory = try ArtworkTestSupport.scratchFolder("cloud-id-dups")
        defer { try? FileManager.default.removeItem(at: directory) }
        let library = MediaLibrary(databaseURL: directory.appendingPathComponent("library.sqlite"))
        defer { library.close() }
        let db = try #require(library.database)
        let address = CloudDriveAddress(service: .oneDrive, accountKey: String(repeating: "e", count: 32))
        let a = source(address, id: "film", name: "v1.mp4")
        let b = source(address, id: "film", name: "v2.mp4")
        let c = source(address, id: "film", name: "v3.mp4")
        for (index, path) in [a.url.absoluteString, b.url.absoluteString, b.url.absoluteString + "/nested",
                              b.url.absoluteString + "?foo=bar", b.url.absoluteString + "#fragment"].enumerated() {
            try db.run("INSERT INTO media(path,last_played,resume_position) VALUES(?, ?, ?)",
                       [.text(path), .integer(Int64(index)), .integer(Int64(10 + index))])
        }
        #expect(library.resumePosition(for: a) == 10)
        #expect(library.resumePosition(for: b) == 11)
        #expect(library.resumePosition(for: c) == 11)
        #expect(try db.scalarInt("SELECT COUNT(*) FROM media") == 5)
    }
}
