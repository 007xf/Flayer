import CryptoKit
import Foundation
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
}
