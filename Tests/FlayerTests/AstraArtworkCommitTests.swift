import Foundation
import Testing
@testable import Flayer

private actor DecodeGate {
    private var waiting: CheckedContinuation<Void, Never>?
    private var arrival: CheckedContinuation<Void, Never>?
    func decode(_ result: NormalizedArtwork) async -> NormalizedArtwork {
        await withCheckedContinuation { c in waiting = c; arrival?.resume(); arrival = nil }
        return result
    }
    func waitUntilDecoding() async {
        if waiting != nil { return }
        await withCheckedContinuation { arrival = $0 }
    }
    func release() { waiting?.resume(); waiting = nil }
}

@Suite("Astra artwork commit boundaries", .serialized)
@MainActor
struct AstraArtworkCommitTests {
    @MainActor
    private struct Rig {
        let root: URL
        let library: MediaLibrary
        let store: ArtworkStore
        let resolver: ArtworkResolver
        let art: NormalizedArtwork
        init() throws {
            root = try ArtworkTestSupport.scratchFolder("art-commit")
            library = MediaLibrary(databaseURL: root.appendingPathComponent("library.sqlite"))
            store = try ArtworkStore(databaseURL: library.databaseURL, directories: library.artworkDirectories,
                                     clock: { Date(timeIntervalSince1970: 1_800_000_000) })
            resolver = ArtworkResolver(store: store)
            art = try ArtworkImageNormalizer.normalize(ArtworkTestSupport.jpeg(width: 128, height: 160))
        }
        func finish() { store.close(); library.close(); try? FileManager.default.removeItem(at: root) }
    }

    @Test(arguments: ["clear", "historyCycle", "cancel", "close"])
    func suspendedLocalChoiceDoesNotWriteAfterInvalidation(_ mode: String) async throws {
        let r = try Rig(); defer { r.finish() }
        let gate = DecodeGate()
        let image = r.art
        let resolver = ArtworkResolver(store: r.store, chosenImageLoader: { _ in await gate.decode(image) })
        let work = Task { try await resolver.chooseImage(at: r.root.appendingPathComponent("not-read"), forKeys: ["a", "b"]) }
        await gate.waitUntilDecoding()
        switch mode {
        case "clear": try r.store.clearAutomatic()
        case "historyCycle": await resolver.setRecordsHistory(false); await resolver.setRecordsHistory(true)
        case "cancel": work.cancel()
        default: r.store.close()
        }
        await gate.release()
        do { try await work.value; Issue.record("late choice committed") }
        catch ArtworkStoreError.cleared { #expect(mode == "clear" || mode == "close") }
        catch ArtworkChoiceError.historyOff { #expect(mode == "historyCycle") }
        catch is CancellationError { #expect(mode == "cancel") }
        let db = try #require(r.library.database)
        #expect(try db.scalarInt("SELECT COUNT(*) FROM artwork") == 0)
        #expect(((try? FileManager.default.contentsOfDirectory(atPath: r.store.directories.userImages.path)) ?? []).isEmpty)
    }

    @Test func aLocalUserImageTicketCannotCrossStoreHandles() throws {
        let r = try Rig(); defer { r.finish() }
        r.store.setFrameWorkEnabled(false)
        let ticket = try r.store.manualLocalImagePermit(recording: false)
        let other = try ArtworkStore(databaseURL: r.library.databaseURL, directories: r.store.directories)
        defer { other.close() }
        other.setFrameWorkEnabled(false)
        #expect(throws: ArtworkStoreError.cleared) {
            _ = try other.commitExplicitLocalImage(r.art, keys: ["another"], permit: ticket)
        }
        #expect(other.recordCount == 0)
    }

    @Test(arguments: ["steadyOff", "cycle", "clear", "close", "cancel"])
    func aNewExplicitPrivateImageIsLocalOnlyAndNeverCrossesAHistoryOrClearEpoch(_ mode: String) async throws {
        let r = try Rig(); defer { r.finish() }
        let gate = DecodeGate(), image = r.art
        let resolver = ArtworkResolver(store: r.store, chosenImageLoader: { _ in await gate.decode(image) })
        r.store.setFrameWorkEnabled(false); await resolver.setRecordsHistory(false)
        let database = try #require(r.library.database)
        let onlineBefore = try database.query("SELECT * FROM online_match_cache")
        let identitiesBefore = try database.query("SELECT * FROM media_identity")
        let decisionsBefore = try database.query("SELECT * FROM series_unit_decision")
        let work = Task { try await resolver.chooseImage(at: r.root.appendingPathComponent("local-fixture"), forKey: "private") }
        await gate.waitUntilDecoding()
        switch mode {
        case "cycle":
            r.store.setFrameWorkEnabled(true); await resolver.setRecordsHistory(true)
            r.store.setFrameWorkEnabled(false); await resolver.setRecordsHistory(false)
        case "clear": try r.store.clearAutomatic()
        case "close": r.store.close()
        case "cancel": work.cancel()
        default: break
        }
        await gate.release()
        if mode == "steadyOff" {
            let saved = try await work.value
            #expect(saved.source == .user && saved.userLocked)
            #expect(try database.scalarInt("SELECT COUNT(*) FROM artwork WHERE source='user'") == 1)
        } else {
            do { _ = try await work.value; Issue.record("stale or cancelled private image committed") }
            catch is CancellationError { #expect(mode == "cancel") }
            catch ArtworkStoreError.cleared { #expect(mode == "close" || mode == "clear") }
            catch ArtworkChoiceError.historyOff { #expect(mode == "cycle") }
            #expect(try database.scalarInt("SELECT COUNT(*) FROM artwork") == 0)
            #expect(((try? FileManager.default.contentsOfDirectory(atPath: r.store.directories.userImages.path)) ?? []).isEmpty)
        }
        #expect(try database.query("SELECT * FROM online_match_cache") == onlineBefore)
        #expect(try database.query("SELECT * FROM media_identity") == identitiesBefore)
        #expect(try database.query("SELECT * FROM series_unit_decision") == decisionsBefore)
    }

    @Test func foldedTileFailureKeepsEveryOldImageAndRestoresAllFiles() throws {
        let r = try Rig(); defer { r.finish() }
        let a = try r.store.setUserImage(r.art, key: "a")
        let b = try r.store.setUserImage(r.art, key: "b")
        let oldA = try #require(r.store.fileURL(for: a)), oldB = try #require(r.store.fileURL(for: b))
        let oldBytes = [try Data(contentsOf: oldA), try Data(contentsOf: oldB)]
        let matches = ArtworkStore.ManualMatch(provider: "tmdb", id: "fixture", expires: nil, facts: nil, title: "fixture", year: nil)
        try r.library.database?.execute("CREATE TRIGGER fail_second BEFORE UPDATE ON artwork WHEN NEW.title_key='b' BEGIN SELECT RAISE(ABORT, 'fixture write failure'); END;")
        #expect(throws: (any Error).self) { _ = try r.store.commitManualImage(r.art, keys: ["a","b"], match: matches, permit: r.store.choicePermit()) }
        #expect(r.store.record(forKey: "a") == a && r.store.record(forKey: "b") == b)
        #expect(try [Data(contentsOf: oldA), Data(contentsOf: oldB)] == oldBytes)
        #expect(((try? FileManager.default.contentsOfDirectory(atPath: r.store.directories.cache.path)) ?? []).isEmpty)
    }

    @Test func metadataFailureDoesNotUnlinkReferencedCachedImage() throws {
        let r = try Rig(); defer { r.finish() }
        let old = try r.store.store(r.art, key: "old", source: .online, provider: "tmdb", providerID: "1",
                                    expiresAt: Date(timeIntervalSince1970: 1))
        let file = try #require(r.store.fileURL(for: old))
        let data = try Data(contentsOf: file)
        let db = try #require(r.library.database)
        try db.execute("CREATE TRIGGER i BEFORE UPDATE ON artwork BEGIN SELECT RAISE(ABORT, 'fixture write failure'); END;")
        try db.execute("CREATE TRIGGER d BEFORE DELETE ON artwork BEGIN SELECT RAISE(ABORT, 'fixture write failure'); END;")
        #expect(throws: (any Error).self) { try r.store.lockMatch(key: "old", provider: "tmdb", providerID: "2") }
        #expect(throws: (any Error).self) { try r.store.recordMiss(key: "old") }
        #expect(throws: (any Error).self) { try r.store.clearCacheChecked() }
        #expect(r.store.clearOnlineArtwork() == 0)
        #expect(r.store.purgeExpired() == 0)
        #expect(r.store.record(forKey: "old") == old)
        #expect(try Data(contentsOf: file) == data)
    }

    @Test func crossHandleClearAndRestartedHistoryRejectPriorChoicePermit() throws {
        let r = try Rig(); defer { r.finish() }
        let other = try ArtworkStore(databaseURL: r.library.databaseURL, directories: r.store.directories)
        defer { other.close() }
        let stale = try r.store.choicePermit()
        try other.clearAutomatic()
        #expect(throws: ArtworkStoreError.cleared) {
            try r.store.lockMatch(key: "old", provider: "local", providerID: "2", ifGeneration: stale.generation, ifFrameToken: stale.epoch)
        }
        let offOn = try r.store.choicePermit()
        r.store.setFrameWorkEnabled(false)
        #expect(throws: ArtworkStoreError.historyOff) { try r.store.setUserImage(r.art, key: "off") }
        r.store.setFrameWorkEnabled(true)
        #expect(throws: ArtworkStoreError.cleared) { _ = try r.store.commitManualImage(r.art, keys: ["old"], match: nil, permit: offOn) }
        #expect(r.store.recordCount == 0)
    }

    @Test func lateMigrationFailureRetainsBothReferencedFilesAndReturnsZeroCommitted() throws {
        let r = try Rig(); defer { r.finish() }
        let db = try #require(r.library.database)
        let path = "/fixture/动漫/（2011）时轨之门/ 0/【01】【零点的回响】【HEVC 3840×2160 FLAC】.mkv"
        let parsed = MediaTitleParser.parse(url: URL(fileURLWithPath: path))
        #expect(parsed.titleKey == "时轨之门0")
        try db.run("INSERT INTO media(id,path,title,date_added) VALUES(17,?,'fixture',1)", [.text(path)])
        var identity = MediaIdentityRecord(mediaID: 17, parsed: parsed)
        identity.seriesKey = "零点的回响"
        try r.store.saveIdentity(identity)
        try r.store.lockMatch(key: identity.seriesKey, provider: "tmdb", providerID: "fixture", matchedTitle: "时轨之门 0")
        try r.store.store(r.art, key: identity.seriesKey, source: .online, provider: "tmdb", providerID: "fixture")
        try r.store.store(r.art, key: parsed.titleKey, source: .generated)
        // Compare the durable rows before and after rollback, not the pre-serialization Date representations.
        let priorSource = try #require(r.store.record(forKey: identity.seriesKey))
        let priorTarget = try #require(r.store.record(forKey: parsed.titleKey))
        let files = try FileManager.default.contentsOfDirectory(atPath: r.store.directories.cache.path).sorted()
        try db.execute("CREATE TRIGGER block_identity BEFORE UPDATE ON media_identity BEGIN SELECT RAISE(ABORT, 'fixture migration'); END;")
        let result = r.store.migrate061Identities()
        #expect(result.migratedLockedEpisodeKeys == 0 && result.copiedLockedArtwork == 0)
        #expect(r.store.record(forKey: parsed.titleKey) == priorTarget)
        #expect(r.store.record(forKey: identity.seriesKey) == priorSource)
        #expect(try FileManager.default.contentsOfDirectory(atPath: r.store.directories.cache.path).sorted() == files)
        try db.execute("DROP TRIGGER block_identity")
        #expect(r.store.migrate061Identities().copiedLockedArtwork == 1)
        #expect(r.store.record(forKey: parsed.titleKey)?.userLocked == true)
    }

    @Test func historyClearClearsOnlyOwnedThumbnailFilesAndKeepsFavorite() throws {
        let r = try Rig(); defer { r.finish() }
        let media = r.root.appendingPathComponent("my-film.mkv")
        let external = r.root.appendingPathComponent("my-thumbnail.png")
        let bytes = Data([7, 9, 15])
        try bytes.write(to: external)
        let thumbnail = r.library.suggestedThumbnailURL(for: media)
        try bytes.write(to: thumbnail)
        let db = try #require(r.library.database)
        try db.run("INSERT INTO media(id,path,title,date_added,thumbnail_path) VALUES(8,?,'mine',1,?)", [.text(media.path),.text(external.path)])
        try db.run("INSERT INTO favorites(media_id,date_added) VALUES(8,1)")
        #expect(r.library.clearHistory() == .committed)
        #expect(try db.scalarInt("SELECT COUNT(*) FROM media WHERE id=8 AND thumbnail_path IS NULL") == 1)
        #expect(FileManager.default.fileExists(atPath: thumbnail.path) == false)
        #expect(try Data(contentsOf: external) == bytes)
        #expect(try db.scalarInt("SELECT COUNT(*) FROM favorites") == 1)
    }
}
