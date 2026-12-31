import CryptoKit
import Foundation
import os
import Testing
@testable import Flayer

/// In-memory stand-in for the detail cache's file system seam.
private final class FakeDetailFiles: @unchecked Sendable {
    private let lock = NSLock()
    private var items: [URL: TitleDetailCacheFiles.Item] = [:]
    private var removedURLs: [URL] = []
    private var touched: [URL: Date] = [:]

    func add(_ url: URL, bytes: Int, modified: Date) {
        lock.lock(); defer { lock.unlock() }
        items[url] = .init(url: url, bytes: bytes, modified: modified)
    }

    var removed: Set<URL> { lock.lock(); defer { lock.unlock() }; return Set(removedURLs) }
    var remaining: Set<URL> { lock.lock(); defer { lock.unlock() }; return Set(items.keys) }

    var seam: TitleDetailCacheFiles {
        TitleDetailCacheFiles(
            list: { [self] _ in lock.lock(); defer { lock.unlock() }; return Array(items.values) },
            remove: { [self] url in lock.lock(); defer { lock.unlock() }; items[url] = nil; removedURLs.append(url) },
            touch: { [self] url, date in lock.lock(); defer { lock.unlock() }; touched[url] = date })
    }
}

@MainActor
@Suite("Title detail cache pruning")
struct TitleDetailCachePruneTests {
    private static let now = Date(timeIntervalSince1970: 1_800_000_000)
    private let folder = URL(fileURLWithPath: "/virtual/Artwork-cache-TitleDetails", isDirectory: true)

    private func name(_ seed: String, _ suffix: String = "jpg") -> String {
        SHA256.hash(data: Data(seed.utf8)).map { String(format: "%02x", $0) }.joined() + "." + suffix
    }

    private func cache(_ files: FakeDetailFiles, maxBytes: Int = 1_000, uniqueID: String = #function) -> TitleDetailCache {
        TitleDetailCache(directory: folder, clears: ClearCounter.shared(forPath: "prune-tests/" + uniqueID),
                         policy: .init(maxAge: 30 * 86_400, maxBytes: maxBytes), files: files.seam, clock: { Self.now })
    }

    private func age(_ days: Double) -> Date { Self.now.addingTimeInterval(-days * 86_400) }

    @Test func filesOlderThanTheMaximumAgeAreRemoved() {
        let files = FakeDetailFiles()
        let old = folder.appendingPathComponent(name("old"))
        let recent = folder.appendingPathComponent(name("recent", "json"))
        files.add(old, bytes: 10, modified: age(31))
        files.add(recent, bytes: 10, modified: age(29))
        #expect(cache(files).prune() == 1)
        #expect(files.removed == [old])
        #expect(files.remaining == [recent])
    }

    @Test func overTheByteCapTheOldestModifiedFilesGoFirstUntilItFits() {
        let files = FakeDetailFiles()
        let urls = (0..<4).map { folder.appendingPathComponent(name("file\($0)")) }
        for (index, url) in urls.enumerated() { files.add(url, bytes: 100, modified: age(Double(10 - index))) }
        // 400 bytes against a cap of 250: the two oldest (index 0 and 1) must go, the two newest stay.
        #expect(cache(files, maxBytes: 250).prune() == 2)
        #expect(files.removed == [urls[0], urls[1]])
        #expect(files.remaining == [urls[2], urls[3]])
    }

    @Test func anExactFitAndAnEmptyFolderRemoveNothing() {
        let files = FakeDetailFiles()
        #expect(cache(files, maxBytes: 100).prune() == 0)
        files.add(folder.appendingPathComponent(name("only")), bytes: 100, modified: age(1))
        #expect(cache(files, maxBytes: 100).prune() == 0)
        #expect(files.removed.isEmpty)
    }

    @Test func theFileJustWrittenSurvivesEvenWhenItAloneExceedsTheCap() {
        let files = FakeDetailFiles()
        let big = folder.appendingPathComponent(name("big"))
        let other = folder.appendingPathComponent(name("other"))
        files.add(big, bytes: 500, modified: age(40))
        files.add(other, bytes: 100, modified: age(1))
        #expect(cache(files, maxBytes: 200).prune(keeping: big) == 1)
        #expect(files.remaining == [big])
    }

    @Test func filesThatAreNotThisCachesOrNotInsideItsFolderAreNeverRemoved() {
        let files = FakeDetailFiles()
        let foreign = folder.appendingPathComponent("notes.txt")
        let shortName = folder.appendingPathComponent("abc.jpg")
        let upper = folder.appendingPathComponent(name("x").uppercased())
        let nested = folder.appendingPathComponent("sub/" + name("nested"))
        let sibling = folder.deletingLastPathComponent().appendingPathComponent(name("sibling"))
        let escaped = folder.appendingPathComponent("../" + name("escaped"))
        for url in [foreign, shortName, upper, nested, sibling, escaped] { files.add(url, bytes: 10_000, modified: age(400)) }
        #expect(cache(files, maxBytes: 1).prune() == 0)
        #expect(files.removed.isEmpty)
    }

    @Test func aClearThatHappenedSincePruningWasRequestedStopsIt() {
        let files = FakeDetailFiles()
        files.add(folder.appendingPathComponent(name("old")), bytes: 10, modified: age(90))
        let target = cache(files)
        let stale = target.clears.value
        target.clears.increment {}
        target.prune(generation: stale)
        #expect(files.removed.isEmpty)
        target.prune(generation: target.clears.value)
        #expect(files.removed.count == 1)
    }

    @Test func openingTheStorePrunesTheDetailFolderThroughTheSeam() throws {
        let root = try ArtworkTestSupport.scratchFolder("detail-prune")
        let library = MediaLibrary(databaseURL: root.appendingPathComponent("library.sqlite"))
        defer { library.close(); try? FileManager.default.removeItem(at: root) }
        let details = library.artworkDirectories.titleDetails
        let files = FakeDetailFiles()
        let old = details.appendingPathComponent(name("old", "json"))
        let fresh = details.appendingPathComponent(name("fresh"))
        files.add(old, bytes: 10, modified: age(60))
        files.add(fresh, bytes: 10, modified: age(1))
        let store = try ArtworkStore(databaseURL: library.databaseURL, directories: library.artworkDirectories,
                                     clock: { Self.now }, detailPolicy: .init(maxAge: 30 * 86_400, maxBytes: 1_000),
                                     detailFiles: files.seam)
        defer { store.close() }
        #expect(files.removed == [old])
        #expect(files.remaining == [fresh])
    }

    @Test func realFilesWritesPruneOldestFirstAndACacheHitRefreshesRecency() throws {
        let root = try ArtworkTestSupport.scratchFolder("detail-prune-real")
        defer { try? FileManager.default.removeItem(at: root) }
        let directory = root.appendingPathComponent("details", isDirectory: true)
        let outsider = root.appendingPathComponent("outsider.jpg")
        try Data(count: 1_000).write(to: outsider)
        let counter = ClearCounter.shared(forPath: root.path)
        let generation = counter.value
        // The age limit is out of the way so only the byte cap acts; the injected clock stamps cache hits.
        let cache = TitleDetailCache(directory: directory, clears: counter, policy: .init(maxAge: 1e9, maxBytes: 250),
                                     files: .live, clock: { Self.now })
        let first = try #require(cache.write(Data(count: 100), key: "a", extension: "jpg", generation: generation))
        let second = try #require(cache.write(Data(count: 100), key: "b", extension: "jpg", generation: generation))
        func setModified(_ url: URL, _ seconds: TimeInterval) throws {
            try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: seconds)], ofItemAtPath: url.path)
        }
        try setModified(first, 1_000)
        try setModified(second, 2_000)
        // A hit on the older file makes the other one the least recently used.
        #expect(cache.imageFile(key: "a", generation: generation) == first)
        let touched = try #require(try FileManager.default.attributesOfItem(atPath: first.path)[.modificationDate] as? Date)
        #expect(touched == Self.now)
        let third = try #require(cache.write(Data(count: 100), key: "c", extension: "jpg", generation: generation))
        #expect(FileManager.default.fileExists(atPath: first.path))
        #expect(!FileManager.default.fileExists(atPath: second.path))
        #expect(FileManager.default.fileExists(atPath: third.path))
        #expect(FileManager.default.fileExists(atPath: outsider.path))
    }

    @Test func writtenCacheFilesUse0600PermissionsAndPrivateFolder() throws {
        // priv:N3: detail cache directory uses 0700 and written files use 0600.
        let root = try ArtworkTestSupport.scratchFolder("detail-cache-perms")
        defer { try? FileManager.default.removeItem(at: root) }
        let directory = root.appendingPathComponent("details-private", isDirectory: true)
        let counter = ClearCounter.shared(forPath: directory.path)
        let cache = TitleDetailCache(directory: directory, clears: counter)
        let file = try #require(cache.write(Data("{\"ok\":true}".utf8), key: "perm-test", extension: "json", generation: counter.value))
        let fileAttrs = try FileManager.default.attributesOfItem(atPath: file.path)
        let filePerms = try #require(fileAttrs[.posixPermissions] as? NSNumber).intValue & 0o777
        #expect(filePerms == 0o600, "expected 0600, got \(String(filePerms, radix: 8))")
        let dirAttrs = try FileManager.default.attributesOfItem(atPath: directory.path)
        let dirPerms = try #require(dirAttrs[.posixPermissions] as? NSNumber).intValue & 0o777
        #expect(dirPerms == 0o700, "expected 0700, got \(String(dirPerms, radix: 8))")
    }

    @Test func clearCounterIsNotHeldDuringDirectoryListingOrTouchInWritePruneAndImageFile() async throws {
        let root = try ArtworkTestSupport.scratchFolder("detail-cache-lock-free-io")
        defer { try? FileManager.default.removeItem(at: root) }
        let directory = root.appendingPathComponent("details", isDirectory: true)
        let counter = ClearCounter.shared(forPath: directory.path)
        let initialGen = counter.value

        func assertCounterReadableWhileHeld(_ action: @escaping @Sendable () -> Void,
                                            entered: DispatchSemaphore,
                                            release: DispatchSemaphore) async -> Bool {
            let workDone = DispatchSemaphore(value: 0)
            DispatchQueue.global(qos: .userInitiated).async {
                action()
                workDone.signal()
            }
            let didEnter = entered.wait(timeout: .now() + .seconds(5)) == .success
            #expect(didEnter)
            let readDone = DispatchSemaphore(value: 0)
            DispatchQueue.global(qos: .userInitiated).async {
                _ = counter.value
                readDone.signal()
            }
            let unblocked = readDone.wait(timeout: .now() + .milliseconds(250)) == .success
            release.signal()
            _ = workDone.wait(timeout: .now() + .seconds(5))
            // A successful first wait used up the signal; only a late read is still to come.
            if !unblocked { _ = readDone.wait(timeout: .now() + .seconds(5)) }
            return unblocked
        }

        // 1. Seed a file, then hold `files.list` during `prune(generation:)`: counter must stay readable,
        // and a clear occurring during `list` must stop subsequent removals.
        let seedCache = TitleDetailCache(directory: directory, clears: counter,
                                         policy: .init(maxAge: 30 * 86_400, maxBytes: 100), files: .live, clock: { Self.now })
        let staleFile = try #require(seedCache.write(Data(count: 64), key: "stale", extension: "jpg", generation: initialGen))
        try FileManager.default.setAttributes([.modificationDate: age(60)], ofItemAtPath: staleFile.path)

        let listEntered = DispatchSemaphore(value: 0)
        let listRelease = DispatchSemaphore(value: 0)
        var heldListFiles = TitleDetailCacheFiles.live
        heldListFiles.list = { dir in
            listEntered.signal()
            listRelease.wait()
            return TitleDetailCacheFiles.live.list(dir)
        }
        let pruneCache = TitleDetailCache(directory: directory, clears: counter,
                                          policy: .init(maxAge: 30 * 86_400, maxBytes: 100), files: heldListFiles, clock: { Self.now })
        let pruneUnblocked = await assertCounterReadableWhileHeld(
            { pruneCache.prune(generation: initialGen) },
            entered: listEntered, release: listRelease
        )
        #expect(pruneUnblocked, "ClearCounter must not be held while listing directory in prune(generation:)")

        // 2. Hold `files.list` during `write(..., generation:)`: ClearCounter must stay readable.
        let writeListEntered = DispatchSemaphore(value: 0)
        let writeListRelease = DispatchSemaphore(value: 0)
        var writeHeldFiles = TitleDetailCacheFiles.live
        writeHeldFiles.list = { dir in
            writeListEntered.signal()
            writeListRelease.wait()
            return TitleDetailCacheFiles.live.list(dir)
        }
        let gen2 = counter.value
        let writeCache = TitleDetailCache(directory: directory, clears: counter,
                                          policy: .init(maxAge: 30 * 86_400, maxBytes: 10_000), files: writeHeldFiles, clock: { Self.now })
        let writeUnblocked = await assertCounterReadableWhileHeld(
            { _ = writeCache.write(Data(count: 256), key: "g3-write", extension: "jpg", generation: gen2) },
            entered: writeListEntered, release: writeListRelease
        )
        #expect(writeUnblocked, "ClearCounter must not be held while listing directory during write()")

        // 3. Hold `files.touch` during `imageFile(key:generation:)`: ClearCounter must stay readable.
        let touchEntered = DispatchSemaphore(value: 0)
        let touchRelease = DispatchSemaphore(value: 0)
        var touchHeldFiles = TitleDetailCacheFiles.live
        touchHeldFiles.touch = { url, date in
            touchEntered.signal()
            touchRelease.wait()
            TitleDetailCacheFiles.live.touch(url, date)
        }
        let touchCache = TitleDetailCache(directory: directory, clears: counter,
                                          policy: .init(maxAge: 30 * 86_400, maxBytes: 10_000), files: touchHeldFiles, clock: { Self.now })
        let touchUnblocked = await assertCounterReadableWhileHeld(
            { _ = touchCache.imageFile(key: "g3-write", generation: gen2) },
            entered: touchEntered, release: touchRelease
        )
        #expect(touchUnblocked, "ClearCounter must not be held while touching file in imageFile()")
    }

    @Test func clearBetweenStagingWriteAndRenameLeavesNothingBehindAndClearDuringListStopsPrune() throws {
        let root = try ArtworkTestSupport.scratchFolder("detail-cache-clear-race")
        defer { try? FileManager.default.removeItem(at: root) }
        let directory = root.appendingPathComponent("details", isDirectory: true)
        let counter = ClearCounter.shared(forPath: directory.path)
        let gen = counter.value

        // 1. Pause after writing the staging file and before acquiring the lock for rename.
        let staged = DispatchSemaphore(value: 0)
        let resume = DispatchSemaphore(value: 0)
        let cache = TitleDetailCache(directory: directory, clears: counter,
                                     policy: .init(maxAge: 30 * 86_400, maxBytes: 10 * 1024 * 1024),
                                     files: .live, clock: { Self.now },
                                     beforeRename: {
                                         staged.signal()
                                         resume.wait()
                                     })
        let resultBox = OSAllocatedUnfairLock(initialState: Optional<URL>.none)
        let finished = DispatchSemaphore(value: 0)
        DispatchQueue.global(qos: .userInitiated).async {
            let written = cache.write(Data(repeating: 0xAB, count: 2 * 1024 * 1024), key: "big-still", extension: "jpg", generation: gen)
            resultBox.withLock { $0 = written }
            finished.signal()
        }
        #expect(staged.wait(timeout: .now() + .seconds(5)) == .success)

        // While paused after writing, `ClearCounter` is NOT held: clear runs immediately and retires any folder.
        counter.increment {
            try? FileManager.default.removeItem(at: directory)
        }
        #expect(!FileManager.default.fileExists(atPath: directory.path))
        resume.signal()
        #expect(finished.wait(timeout: .now() + .seconds(5)) == .success)

        // The stale write must return nil, leave `directory` absent, and leave zero staging temp files in `root`.
        #expect(resultBox.withLock { $0 } == nil)
        #expect(!FileManager.default.fileExists(atPath: directory.path))
        let parentEntries = try FileManager.default.contentsOfDirectory(atPath: root.path)
        #expect(!parentEntries.contains(where: { $0.contains(".tmp-") }), "staging temp file must be removed: \(parentEntries)")

        // 2. A clear occurring while `prune(generation:)` is listing must prevent any subsequent removals.
        let files = FakeDetailFiles()
        let old1 = directory.appendingPathComponent(name("old1"))
        let old2 = directory.appendingPathComponent(name("old2"))
        files.add(old1, bytes: 100, modified: age(60))
        files.add(old2, bytes: 100, modified: age(60))
        let listEntered = DispatchSemaphore(value: 0)
        let listResume = DispatchSemaphore(value: 0)
        var seam = files.seam
        let originalList = seam.list
        seam.list = { dir in
            listEntered.signal()
            listResume.wait()
            return originalList(dir)
        }
        let pruneGen = counter.value
        let pruneCache = TitleDetailCache(directory: directory, clears: counter,
                                          policy: .init(maxAge: 30 * 86_400, maxBytes: 50), files: seam, clock: { Self.now })
        let pruneDone = DispatchSemaphore(value: 0)
        DispatchQueue.global(qos: .userInitiated).async {
            pruneCache.prune(generation: pruneGen)
            pruneDone.signal()
        }
        #expect(listEntered.wait(timeout: .now() + .seconds(5)) == .success)
        counter.increment {}
        listResume.signal()
        #expect(pruneDone.wait(timeout: .now() + .seconds(5)) == .success)
        #expect(files.removed.isEmpty, "generation changed during list; no removal may run")
    }
}
