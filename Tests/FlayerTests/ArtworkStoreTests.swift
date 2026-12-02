import Foundation
import Testing
@testable import Flayer

private final class TestClock: @unchecked Sendable {
    private let lock = NSLock()
    private var current: Date
    init(_ start: Date = Date(timeIntervalSince1970: 1_800_000_000)) { current = start }
    var now: Date { lock.lock(); defer { lock.unlock() }; return current }
    func advance(days: Double) { lock.lock(); current = current.addingTimeInterval(days * 86_400); lock.unlock() }
    func advance(seconds: Double) { lock.lock(); current = current.addingTimeInterval(seconds); lock.unlock() }
}

@MainActor
@Suite("Artwork store")
struct ArtworkStoreTests {
    private struct Fixture {
        let root: URL
        let library: MediaLibrary
        let store: ArtworkStore
        let clock: TestClock
        var cache: URL { store.directories.cache }
        var user: URL { store.directories.userImages }
    }

    private func fixture(cacheLimit: Int = ArtworkStore.defaultCacheLimit) throws -> Fixture {
        let root = try ArtworkTestSupport.scratchFolder("store")
        let library = MediaLibrary(databaseURL: root.appendingPathComponent("library.sqlite"))
        let clock = TestClock()
        let store = try ArtworkStore(databaseURL: library.databaseURL, directories: library.artworkDirectories, cacheLimit: cacheLimit, clock: { clock.now })
        return Fixture(root: root, library: library, store: store, clock: clock)
    }

    private func finish(_ f: Fixture) {
        f.store.close()
        f.library.close()
        try? FileManager.default.removeItem(at: f.root)
    }

    private func picture(seed: Int = 1, width: Int = 300, height: Int = 450) throws -> NormalizedArtwork {
        try ArtworkImageNormalizer.normalize(ArtworkTestSupport.jpeg(width: width, height: height, seed: seed))
    }

    private func files(in folder: URL) -> [String] {
        ((try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []).sorted()
    }

    // MARK: Directories

    @Test func standardDirectoriesFollowTheLibrarysOwnHelpers() {
        let standard = ArtworkDirectories.standard()
        #expect(standard.cache.path.hasSuffix("Library/Caches/Flayer/Artwork"))
        #expect(standard.userImages.path.hasSuffix("Library/Application Support/Flayer/Artwork"))
        let beside = ArtworkDirectories.beside(databaseURL: URL(fileURLWithPath: "/x/y/library.sqlite"))
        #expect(beside.cache.path == "/x/y/Artwork-cache" && beside.userImages.path == "/x/y/Artwork-user")
    }

    @Test func aLibraryWithAnExplicitDatabaseNeverTouchesTheStandardFolders() throws {
        let f = try fixture()
        defer { finish(f) }
        #expect(f.library.artworkDirectories == ArtworkDirectories.beside(databaseURL: f.library.databaseURL))
        #expect(f.library.artworkDirectories != ArtworkDirectories.standard())
    }

    // MARK: Identity rows

    @Test func identityRoundTripKeepsEveryField() throws {
        let f = try fixture()
        defer { finish(f) }
        try f.library.database!.run("INSERT INTO media (id, path, title, date_added) VALUES (7, '/a/b.mkv', 'b', 1)")
        var parsed = MediaTitleParser.parse(path: "[Group] Night Shift (2015) S02E05-06 {tmdb-4242}.mkv")
        parsed.alternateTitle = "Nacht"
        let modified = Date(timeIntervalSince1970: 1_700_000_123)
        var record = MediaIdentityRecord(mediaID: 7, parsed: parsed, source: .nfo, identifiedAt: f.clock.now, fileSize: 987, fileModified: modified)
        record.providerIDs["imdb"] = "tt1"
        try f.store.saveIdentity(record)
        let read = try #require(f.store.identity(mediaID: 7))
        #expect(read == record)
        #expect(read.title == "Night Shift" && read.year == 2015 && read.season == 2 && read.episode == 5 && read.episodeEnd == 6)
        #expect(read.kind == .episode && read.guess == .anime && read.seriesKey == "nightshift|2015")
        #expect(read.providerIDs == ["tmdb": "4242", "imdb": "tt1"] && read.alternateTitle == "Nacht" && read.source == .nfo)
        // Saving again replaces.
        record.title = "Night Shift Reloaded"
        record.season = nil
        try f.store.saveIdentity(record)
        #expect(f.store.identity(mediaID: 7)?.title == "Night Shift Reloaded" && f.store.identity(mediaID: 7)?.season == nil)
        #expect(f.store.identityCount == 1)
        try f.store.removeIdentity(mediaID: 7)
        #expect(f.store.identity(mediaID: 7) == nil)
    }

    @Test func identitiesAreReadInBatchesOfFiveHundred() throws {
        let f = try fixture()
        defer { finish(f) }
        let db = f.library.database!
        try db.transaction {
            for id in 1...1200 { try db.run("INSERT INTO media (id, path, title, date_added) VALUES (?, ?, 't', 1)", [.integer(Int64(id)), .text("/m/\(id).mkv")]) }
        }
        for id in 1...1200 {
            try f.store.saveIdentity(MediaIdentityRecord(mediaID: Int64(id), parsed: MediaTitleParser.parse(path: "Title \(id) (2001).mkv")))
        }
        let all = f.store.identities(mediaIDs: (1...1200).map(Int64.init) + [9999])
        #expect(all.count == 1200 && all[777]?.title == "Title 777")
    }

    // MARK: Artwork records

    @Test func storedPosterIsReadyAndLivesInTheCacheFolderOnly() throws {
        let f = try fixture()
        defer { finish(f) }
        let record = try f.store.store(try picture(), key: "nightshift|2015", source: .online, provider: "tmdb", providerID: "4242",
                                       expiresAt: f.clock.now.addingTimeInterval(ArtworkExpiry.tmdb))
        #expect(record.source == .online && record.provider == "tmdb" && record.attempts == 0 && !record.userLocked)
        guard case .ready(let read, let url) = f.store.lookup(key: "nightshift|2015") else { Issue.record("not ready"); return }
        #expect(read == record && url.deletingLastPathComponent() == f.cache && FileManager.default.fileExists(atPath: url.path))
        #expect(files(in: f.cache).count == 1 && files(in: f.user).isEmpty)
        #expect(f.store.cacheBytes == Int(record.fileSize) && record.width == 300 && record.height == 450)
    }

    @Test func expiryDatesAreHonoured() throws {
        let f = try fixture()
        defer { finish(f) }
        try f.store.store(try picture(), key: "tmdbtitle", source: .online, provider: "tmdb", providerID: "1", expiresAt: f.clock.now.addingTimeInterval(ArtworkExpiry.tmdb))
        try f.store.store(try picture(seed: 2), key: "forever", source: .embedded)
        f.clock.advance(days: 179)
        if case .ready = f.store.lookup(key: "tmdbtitle") {} else { Issue.record("179 days: still fresh") }
        f.clock.advance(days: 2)
        guard case .expired(let expired) = f.store.lookup(key: "tmdbtitle") else { Issue.record("181 days: must be expired"); return }
        #expect(expired.provider == "tmdb" && expired.providerID == "1", "the provider id stays so it can be fetched again")
        if case .ready = f.store.lookup(key: "forever") {} else { Issue.record("no expiry date: never expires") }
        // Expired records and their files go on purge; others stay.
        #expect(files(in: f.cache).count == 2)
        #expect(f.store.purgeExpired() == 1)
        #expect(files(in: f.cache).count == 1 && f.store.record(forKey: "tmdbtitle") == nil && f.store.record(forKey: "forever") != nil)
    }

    @Test func aMissIsRememberedForThirtyDaysAndCountsAttempts() throws {
        let f = try fixture()
        defer { finish(f) }
        try f.store.recordMiss(key: "nothingfound")
        guard case .knownMiss(let miss) = f.store.lookup(key: "nothingfound") else { Issue.record("expected a known miss"); return }
        #expect(miss.attempts == 1 && miss.source == .miss && miss.fileName.isEmpty)
        f.clock.advance(days: 29)
        if case .knownMiss = f.store.lookup(key: "nothingfound") {} else { Issue.record("29 days: do not retry yet") }
        f.clock.advance(days: 2)
        #expect(f.store.lookup(key: "nothingfound") == .missing, "after 30 days the title may be asked about again")
        try f.store.recordMiss(key: "nothingfound")
        #expect(f.store.record(forKey: "nothingfound")?.attempts == 2)
        // A miss never overwrites a picture that is still good.
        try f.store.store(try picture(), key: "has", source: .sidecar)
        #expect(throws: ArtworkStoreError.locked) { try f.store.recordMiss(key: "has") }
    }

    @Test func replacingAPosterRemovesTheOldFile() throws {
        let f = try fixture()
        defer { finish(f) }
        let first = try f.store.store(try picture(seed: 1), key: "k", source: .embedded)
        let second = try f.store.store(try picture(seed: 2), key: "k", source: .sidecar, sourceStamp: "5|10")
        #expect(first.fileName != second.fileName && files(in: f.cache) == [second.fileName])
        #expect(f.store.recordCount == 1 && f.store.record(forKey: "k")?.sourceStamp == "5|10")
    }

    @Test func userImageIsKeptInApplicationSupportAndBeatsAutomaticWork() throws {
        let f = try fixture()
        defer { finish(f) }
        try f.store.store(try picture(), key: "k", source: .online, provider: "bangumi", providerID: "9")
        let chosen = try f.store.setUserImage(try picture(seed: 5), key: "k")
        #expect(chosen.source == .user && chosen.userLocked && chosen.expiresAt == nil)
        #expect(files(in: f.user) == [chosen.fileName] && files(in: f.cache).isEmpty, "the automatic file was replaced")
        #expect(throws: ArtworkStoreError.locked) { try f.store.store(try picture(), key: "k", source: .online, provider: "tmdb", providerID: "1") }
        #expect(throws: ArtworkStoreError.locked) { try f.store.lockMatch(key: "k", provider: "tmdb", providerID: "1") }
        #expect(throws: ArtworkStoreError.locked) { try f.store.recordMiss(key: "k") }
        f.clock.advance(days: 4000)
        if case .ready(_, let url) = f.store.lookup(key: "k") { #expect(url.deletingLastPathComponent() == f.user) } else { Issue.record("a user image never expires") }
        #expect(f.store.purgeExpired() == 0)
        try f.store.revertUserChoice(key: "k")
        #expect(f.store.record(forKey: "k") == nil && files(in: f.user).isEmpty)
    }

    @Test func aChosenMatchStaysThatMatch() throws {
        let f = try fixture()
        defer { finish(f) }
        try f.store.lockMatch(key: "k", provider: "tmdb", providerID: "77")
        let locked = try #require(f.store.record(forKey: "k"))
        #expect(locked.userLocked && locked.provider == "tmdb" && locked.fileName.isEmpty)
        #expect(f.store.lookup(key: "k") == .expired(locked), "a lock without a picture asks to be fetched")
        #expect(throws: ArtworkStoreError.locked) { try f.store.store(try picture(), key: "k", source: .online, provider: "bangumi", providerID: "5") }
        let fetched = try f.store.store(try picture(), key: "k", source: .online, provider: "tmdb", providerID: "77", expiresAt: f.clock.now.addingTimeInterval(ArtworkExpiry.tmdb))
        #expect(fetched.userLocked, "the lock survives a refresh from the same provider id")
        // Letting it expire drops the picture, not the choice.
        f.clock.advance(days: 200)
        #expect(f.store.purgeExpired() == 1)
        let kept = try #require(f.store.record(forKey: "k"))
        #expect(kept.userLocked && kept.providerID == "77" && kept.fileName.isEmpty && files(in: f.cache).isEmpty)
    }

    @Test func aFileRemovedBehindOurBackIsForgotten() throws {
        let f = try fixture()
        defer { finish(f) }
        let record = try f.store.store(try picture(), key: "k", source: .embedded)
        try FileManager.default.removeItem(at: f.cache.appendingPathComponent(record.fileName))
        #expect(f.store.lookup(key: "k") == .missing)
        #expect(f.store.record(forKey: "k") == nil, "the stale record is dropped")
    }

    @Test func onlyJPEGAndPNGAreAcceptedFromTheNormaliserOutput() throws {
        let f = try fixture()
        defer { finish(f) }
        let bad = NormalizedArtwork(data: Data([1, 2, 3]), fileExtension: "svg", width: 10, height: 10)
        #expect(throws: ArtworkStoreError.unsupported) { try f.store.store(bad, key: "k", source: .embedded) }
        #expect(throws: ArtworkStoreError.unsupported) { try f.store.store(try picture(), key: "", source: .embedded) }
        #expect(throws: ArtworkStoreError.unsupported) { try f.store.store(try picture(), key: "k", source: .user) }
        #expect(f.store.recordCount == 0 && files(in: f.cache).isEmpty)
    }

    // MARK: Size limit and LRU

    @Test func cacheIsTrimmedLeastRecentlyUsedFirstDownToEightyPercent() throws {
        let one = try picture()
        let limit = Int(one.data.count) * 10
        let f = try fixture(cacheLimit: limit)
        defer { finish(f) }
        for index in 0..<14 {
            f.clock.advance(seconds: 60)
            try f.store.store(try picture(seed: index), key: "key\(index)", source: .online, provider: "tmdb", providerID: "\(index)")
        }
        // key0 is the oldest; use it now, so key1 becomes the least recently used.
        f.clock.advance(seconds: 60)
        f.store.markUsed(keys: ["key0"])
        #expect(f.store.cacheBytes > limit)
        f.store.trimCache()
        #expect(f.store.cacheBytes <= limit * 4 / 5)
        #expect(f.store.record(forKey: "key0") != nil, "recently used survives")
        #expect(f.store.record(forKey: "key1") == nil && f.store.record(forKey: "key2") == nil, "least recently used go first")
        #expect(f.store.record(forKey: "key13") != nil)
        #expect(files(in: f.cache).count == f.store.recordCount)
        let before = f.store.recordCount
        f.store.trimCache()
        #expect(f.store.recordCount == before, "under the limit nothing more is removed")
    }

    @Test func userImagesAreNeverTrimmedAndOrphanFilesAreSwept() throws {
        let one = try picture()
        let f = try fixture(cacheLimit: Int(one.data.count) * 2)
        defer { finish(f) }
        try f.store.setUserImage(one, key: "mine")
        for index in 0..<5 { f.clock.advance(seconds: 1); try f.store.store(try picture(seed: index), key: "k\(index)", source: .online) }
        try Data(repeating: 7, count: 100).write(to: f.cache.appendingPathComponent("stray.jpg"))
        f.store.trimCache()
        #expect(f.store.record(forKey: "mine") != nil && files(in: f.user).count == 1)
        #expect(!files(in: f.cache).contains("stray.jpg"))
    }

    // MARK: Clearing

    @Test func clearCacheKeepsUserImagesAndAUsersChosenMatch() throws {
        let f = try fixture()
        defer { finish(f) }
        try f.store.store(try picture(), key: "auto", source: .embedded)
        try f.store.setUserImage(try picture(seed: 3), key: "mine")
        try f.store.lockMatch(key: "chosen", provider: "bangumi", providerID: "12")
        try f.store.store(try picture(seed: 4), key: "chosen", source: .online, provider: "bangumi", providerID: "12")
        f.store.clearCache()
        #expect(f.store.record(forKey: "auto") == nil && files(in: f.cache).isEmpty)
        #expect(f.store.record(forKey: "mine") != nil && files(in: f.user).count == 1)
        let chosen = try #require(f.store.record(forKey: "chosen"))
        #expect(chosen.userLocked && chosen.providerID == "12" && chosen.fileName.isEmpty)
    }

    @Test func clearAutomaticRemovesIdentityRowsAndEveryNonUserRecordAndFile() throws {
        let f = try fixture()
        defer { finish(f) }
        try f.library.database!.run("INSERT INTO media (id, path, title, date_added) VALUES (1, '/a.mkv', 'a', 1)")
        try f.store.saveIdentity(MediaIdentityRecord(mediaID: 1, parsed: MediaTitleParser.parse(path: "a (2000).mkv")))
        try f.store.store(try picture(), key: "a", source: .sidecar)
        try f.store.store(try picture(seed: 2), key: "b", source: .generated)
        try f.store.lockMatch(key: "c", provider: "tmdb", providerID: "1")
        try f.store.recordMiss(key: "d")
        try f.store.setUserImage(try picture(seed: 3), key: "mine")
        try f.store.clearAutomatic()
        #expect(f.store.identityCount == 0 && f.store.recordCount == 1)
        #expect(f.store.record(forKey: "mine")?.source == .user && files(in: f.cache).isEmpty && files(in: f.user).count == 1)
    }

    @Test func everythingStaysInsideTheTwoFolders() throws {
        let f = try fixture()
        defer { finish(f) }
        try f.store.store(try picture(), key: "a", source: .online)
        try f.store.setUserImage(try picture(), key: "b")
        let resolve: (URL) -> String = { $0.resolvingSymlinksInPath().path }
        let allowed: Set<String> = [resolve(f.cache), resolve(f.user), resolve(f.library.databaseURL), resolve(f.library.databaseURL) + "-wal",
                                    resolve(f.library.databaseURL) + "-shm", resolve(f.library.thumbnailsDirectory)]
        let found = (FileManager.default.enumerator(at: f.root, includingPropertiesForKeys: nil)?.allObjects as? [URL]) ?? []
        #expect(!found.isEmpty)
        for url in found {
            let path = resolve(url)
            let ok = allowed.contains(path) || path.hasPrefix(resolve(f.cache) + "/") || path.hasPrefix(resolve(f.user) + "/") || path.hasPrefix(resolve(f.library.thumbnailsDirectory))
            #expect(ok, "unexpected file \(path)")
        }
    }

    // MARK: clearHistory on the library

    @Test func clearHistoryReallyEmptiesTheRecentList() throws {
        let f = try fixture()
        defer { finish(f) }
        let library = f.library
        var videos: [URL] = []
        for name in ["Film One (2001).mkv", "Night Shift S01E05.mkv", "Third.mp4"] {
            let url = f.root.appendingPathComponent(name)
            try Data([1, 2, 3]).write(to: url)
            videos.append(url)
            library.noteOpened(source: MediaSource(url: url))
        }
        library.saveResumePosition(url: videos[0], seconds: 100)
        library.toggleFavorite(url: videos[1])
        let bookmark = library.addBookmark(url: videos[0], time: 5, title: "scene")
        #expect(bookmark != nil)
        #expect(library.recent(limit: 50).count == 3 && library.recentItems.count == 3 && library.resumePosition(for: videos[0]) == 100)
        // Identification rows and artwork for them.
        for url in videos {
            let id = try #require(library.item(for: url)).id
            try f.store.saveIdentity(MediaIdentityRecord(mediaID: id, parsed: MediaTitleParser.parse(url: url)))
        }
        try f.store.store(try picture(), key: "filmone|2001", source: .online, provider: "tmdb", providerID: "1")
        try f.store.store(try picture(seed: 2), key: "third", source: .generated)
        try f.store.setUserImage(try picture(seed: 3), key: "nightshift")
        #expect(f.store.identityCount == 3 && files(in: f.cache).count == 2)

        library.clearHistory()

        #expect(library.recent(limit: 50).isEmpty, "the home list reads recent()")
        #expect(library.recentItems.isEmpty && library.items.isEmpty && library.history.isEmpty)
        #expect(library.resumePosition(for: videos[0]) == nil)
        for url in videos.prefix(2) { #expect(library.item(for: url)?.lastPlayed == nil && library.item(for: url)?.watched == false && library.item(for: url)?.playCount == 0) }
        #expect(library.item(for: videos[2]) == nil)
        #expect(library.statistics.totalPlayCount == 0)
        #expect(f.store.identityCount == 0)
        #expect(f.store.record(forKey: "filmone|2001") == nil && f.store.record(forKey: "third") == nil && files(in: f.cache).isEmpty)
        #expect(f.store.record(forKey: "nightshift")?.source == .user && files(in: f.user).count == 1, "the user's own image stays")
        // What the text promises stays: favorites and bookmarks (and the rows they hang on).
        #expect(library.favoriteItems.count == 1 && library.bookmarks(for: videos[0]).count == 1)
        // Playing again works as before.
        library.noteOpened(source: MediaSource(url: videos[2]))
        #expect(library.recent(limit: 50).map(\.url.lastPathComponent) == ["Third.mp4"])
    }

    @Test func clearHistoryWithNoArtworkStoreStillWorks() throws {
        let root = try ArtworkTestSupport.scratchFolder("store")
        defer { try? FileManager.default.removeItem(at: root) }
        let library = MediaLibrary(databaseURL: root.appendingPathComponent("library.sqlite"))
        defer { library.close() }
        let url = root.appendingPathComponent("x.mkv")
        try Data([1]).write(to: url)
        library.noteOpened(source: MediaSource(url: url))
        library.clearHistory()
        #expect(library.recent(limit: 10).isEmpty)
    }

    @Test func writesThatBeganBeforeAClearAreRefusedAfterIt() throws {
        let f = try fixture()
        defer { finish(f) }
        let generation = f.store.currentGeneration
        try f.store.store(try picture(), key: "one", source: .generated, ifGeneration: generation)
        try f.store.clearAutomatic()
        #expect(f.store.currentGeneration != generation)
        #expect(throws: ArtworkStoreError.cleared) { try f.store.store(try picture(), key: "two", source: .generated, ifGeneration: generation) }
        #expect(throws: ArtworkStoreError.cleared) { try f.store.saveIdentity(MediaIdentityRecord(mediaID: 1, parsed: ParsedMediaTitle()), ifGeneration: generation) }
        #expect(f.store.recordCount == 0 && f.store.identityCount == 0)
        // Without a generation (the user choosing a picture, tests) and with the current one, writing works.
        try f.store.store(try picture(), key: "three", source: .generated, ifGeneration: f.store.currentGeneration)
        #expect(f.store.recordCount == 1)
        f.store.clearCache()
        #expect(throws: ArtworkStoreError.cleared) { try f.store.store(try picture(), key: "four", source: .generated, ifGeneration: generation) }
    }

    @Test func clearingTakesTheCacheFolderOutOfUseAtOnceAndWritesMakeANewOne() throws {
        let f = try fixture()
        defer { finish(f) }
        for index in 0..<20 { try f.store.store(try picture(seed: index), key: "k\(index)", source: .generated) }
        #expect(files(in: f.cache).count == 20)
        try f.store.clearAutomatic()
        #expect(files(in: f.cache).isEmpty)
        try f.store.store(try picture(), key: "again", source: .generated)
        #expect(files(in: f.cache).count == 1)
        // A folder left by a quit in the middle of its deletion is removed by the next store that opens.
        let leftover = f.cache.deletingLastPathComponent().appendingPathComponent(f.cache.lastPathComponent + ".retired-test", isDirectory: true)
        try FileManager.default.createDirectory(at: leftover, withIntermediateDirectories: true)
        try Data([1]).write(to: leftover.appendingPathComponent("x.jpg"))
        let second = try ArtworkStore(databaseURL: f.library.databaseURL, directories: f.library.artworkDirectories)
        defer { second.close() }
        var waited = 0
        while FileManager.default.fileExists(atPath: leftover.path), waited < 100 { Thread.sleep(forTimeInterval: 0.02); waited += 1 }
        #expect(!FileManager.default.fileExists(atPath: leftover.path))
    }

    // MARK: Matched title/year & media_placement

    @Test func matchedTitleAndYearPersistAcrossRefreshAndCacheClears() throws {
        let f = try fixture()
        defer { finish(f) }
        try f.store.lockMatch(key: "untitled-abc123", provider: "tmdb", providerID: "9001",
                              contentFacts: PosterContentFacts(media: .movie, genreIDs: [16, 878]),
                              matchedTitle: "星环战记 Ⅰ 起源", matchedYear: 2017)
        let locked = try #require(f.store.record(forKey: "untitled-abc123"))
        #expect(locked.matchedTitle == "星环战记 Ⅰ 起源" && locked.matchedYear == 2017 && locked.userLocked)
        // Refreshing the same provider id without repeating matchedTitle/matchedYear preserves them.
        let stored = try f.store.store(try picture(), key: "untitled-abc123", source: .online, provider: "tmdb", providerID: "9001",
                                       expiresAt: f.clock.now.addingTimeInterval(ArtworkExpiry.tmdb))
        #expect(stored.matchedTitle == "星环战记 Ⅰ 起源" && stored.matchedYear == 2017 && stored.contentFacts?.media == .movie)
        // clearCache and clearOnlineArtwork drop cache files, keeping locked match metadata intact.
        f.store.clearCache()
        let afterCache = try #require(f.store.record(forKey: "untitled-abc123"))
        #expect(afterCache.matchedTitle == "星环战记 Ⅰ 起源" && afterCache.matchedYear == 2017 && afterCache.fileName.isEmpty)
        try f.store.store(try picture(seed: 2), key: "untitled-abc123", source: .online, provider: "tmdb", providerID: "9001")
        f.store.clearOnlineArtwork()
        let afterOnline = try #require(f.store.record(forKey: "untitled-abc123"))
        #expect(afterOnline.matchedTitle == "星环战记 Ⅰ 起源" && afterOnline.matchedYear == 2017 && afterOnline.fileName.isEmpty)
        // Automatic online match also stores matchedTitle / matchedYear.
        let auto = try f.store.store(try picture(seed: 3), key: "star-ring|2006", source: .online, provider: "tmdb", providerID: "700",
                                     matchedTitle: "星环战记", matchedYear: 2006)
        #expect(auto.matchedTitle == "星环战记" && auto.matchedYear == 2006 && !auto.userLocked)
        // clearAutomatic removes non-user artwork rows (including matched_title).
        try f.store.clearAutomatic()
        #expect(f.store.record(forKey: "untitled-abc123") == nil && f.store.record(forKey: "star-ring|2006") == nil)
    }

    @Test func mediaPlacementCRUDPrecedenceClearAndHistoryOff() throws {
        let f = try fixture()
        defer { finish(f) }
        let p1 = "/private/fixture/星环战记/剧场版合集/film1.mkv"
        let p2 = "/private/fixture/星环战记/S01/special.mkv"
        let p3 = "/private/fixture/standalone/film2.mkv"
        // Writes refused when persistHistory is false.
        #expect(throws: ArtworkStoreError.historyOff) {
            try f.store.setPlacement(path: p1, role: .film, seriesKey: "星环战记|2006", tmdbRef: "9001", persistHistory: false)
        }
        #expect(throws: ArtworkStoreError.historyOff) {
            try f.store.setPlacements(paths: [p1, p3], role: .film, seriesKey: "星环战记|2006", persistHistory: false)
        }
        #expect(f.store.placementCount == 0)

        // Normal writes & reads.
        try f.store.setPlacement(path: p1, role: .film, seriesKey: "星环战记|2006", tmdbRef: "9001")
        try f.store.setPlacement(path: p2, role: .special, seriesKey: "星环战记|2006", tmdbRef: "3")
        try f.store.setPlacement(path: p3, role: .standalone)
        #expect(f.store.placementCount == 3)
        #expect(f.store.placement(forPath: p1)?.role == .film)
        #expect(f.store.placement(forPath: p1)?.seriesKey == "星环战记|2006")
        #expect(f.store.placement(forPath: p1)?.tmdbRef == "9001")
        #expect(f.store.placement(forPath: p2)?.role == .special && f.store.placement(forPath: p2)?.tmdbRef == "3")
        #expect(f.store.placement(forPath: p3)?.role == .standalone && f.store.placement(forPath: p3)?.seriesKey == nil)
        #expect(f.store.placements(forSeriesKeys: ["星环战记|2006"]).count == 2)
        #expect(f.store.placements(forPaths: [p1, p3, "/private/fixture/missing.mkv"]).count == 2)

        // Multi-path update preserving tmdb_ref when switching to standalone ("从剧集中移出").
        try f.store.setPlacements(paths: [p1], role: .standalone, seriesKey: nil, preserveExistingTMDBRef: true)
        #expect(f.store.placement(forPath: p1)?.role == .standalone && f.store.placement(forPath: p1)?.tmdbRef == "9001")

        // Survives clearAutomatic (清除播放历史), clearCache, clearOnlineArtwork, and forget.
        try f.store.clearAutomatic()
        f.store.clearCache()
        f.store.clearOnlineArtwork()
        f.store.forget(mediaIDs: [1], titleKeys: ["星环战记|2006"])
        #expect(f.store.placementCount == 3)
        #expect(f.store.placement(forPath: p2)?.tmdbRef == "3")

        // Deletion succeeds even while persistHistory is false (clearing stored state never records new history),
        // while writes are still refused.
        try f.store.removePlacement(forPath: p1, persistHistory: false)
        #expect(f.store.placementCount == 2 && f.store.placement(forPath: p1) == nil)
        try f.store.removePlacements(forPaths: [p2], persistHistory: false)
        #expect(f.store.placementCount == 1 && f.store.placement(forPath: p3)?.role == .standalone)

        // clearAllPlacements removes every remaining row.
        let cleared = try f.store.clearAllPlacements()
        #expect(cleared == 1 && f.store.placementCount == 0)
    }
}
