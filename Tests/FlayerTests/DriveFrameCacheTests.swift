import Foundation
import ImageIO
import Testing
import os
@testable import Flayer

/// Counting/blocking file system wrapper for testing debounced index writes (S-2/S3) and proving
/// main-actor queries (`cachedState`, `currentGeneration`) never block on slow disk I/O (B-1/B2).
private final class InstrumentedDriveFrameFileSystem: DriveFrameFileSystem, @unchecked Sendable {
    private let base = SystemDriveFrameFileSystem()
    private let lock = NSLock()
    private var indexWrites = 0
    private var blockIndexOrJPGWrite = false
    private var enteredWrite = DispatchSemaphore(value: 0)
    private var releaseWrite = DispatchSemaphore(value: 0)

    var indexWriteCount: Int { lock.withLock { indexWrites } }

    func resetCounts() { lock.withLock { indexWrites = 0 } }

    func armBlockingWrite() {
        lock.withLock { blockIndexOrJPGWrite = true }
    }

    func waitUntilWriteBlocked(timeout: DispatchTimeInterval = .seconds(5)) -> Bool {
        enteredWrite.wait(timeout: .now() + timeout) == .success
    }

    func unblockWrite() {
        lock.withLock { blockIndexOrJPGWrite = false }
        releaseWrite.signal()
    }

    func fileExists(atPath path: String) -> Bool { base.fileExists(atPath: path) }
    func contentsOfDirectory(at url: URL) throws -> [URL] { try base.contentsOfDirectory(at: url) }
    func createDirectory(at url: URL, attributes: [FileAttributeKey: Any]) throws {
        try base.createDirectory(at: url, attributes: attributes)
    }
    func readData(at url: URL) throws -> Data { try base.readData(at: url) }

    func writePrivate(_ data: Data, to destination: URL) throws {
        let shouldBlock: Bool = lock.withLock {
            if destination.lastPathComponent == "index.json" { indexWrites += 1 }
            return blockIndexOrJPGWrite
        }
        if shouldBlock {
            enteredWrite.signal()
            releaseWrite.wait()
        }
        try base.writePrivate(data, to: destination)
    }

    func removeItem(at url: URL) throws { try base.removeItem(at: url) }
    func moveItem(at src: URL, to dst: URL) throws { try base.moveItem(at: src, to: dst) }
}

@Suite("DriveFrameCache (B9)")
struct DriveFrameCacheTests {
    private func makeIdentity(driveID: String = "webdav-home",
                              host: String = "secret-nas.example",
                              user: String = "alice",
                              path: String = "/PrivateFolder/SecretShow S01E01.mkv",
                              size: Int64 = 4_000_000,
                              modified: Date = Date(timeIntervalSince1970: 1_750_000_000)) -> DriveFileIdentity {
        let url = URL(string: "https://\(user)@\(host)\(path.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? path)")!
        var source = MediaSource(url: url, kind: .url)
        source.driveID = driveID
        return DriveFileIdentity(source: .remote(driveID: driveID),
                                 libraryPath: DriveFileIdentity.libraryPath(for: source),
                                 size: size, modified: modified)
    }

    private func samplePicture(width: Int = 480, height: Int = 270, seed: Int = 1,
                               kind: DrivePictureKind = .driveFrame, key: String = "k") -> DrivePicture {
        let jpeg = ArtworkTestSupport.jpeg(width: width, height: height, seed: seed)
        return DrivePicture(kind: kind, imageData: jpeg, pixelWidth: width, pixelHeight: height, cacheKey: key)
    }

    private func makeRGBFrame(width: Int, height: Int) -> RGBFrame {
        var pixels = [UInt8](repeating: 0, count: width * height * 3)
        for y in 0..<height {
            for x in 0..<width {
                let i = (y * width + x) * 3
                pixels[i] = UInt8((x * 255) / max(1, width - 1))
                pixels[i + 1] = UInt8((y * 255) / max(1, height - 1))
                pixels[i + 2] = UInt8(((x + y) * 127) / max(1, width + height - 2))
            }
        }
        return RGBFrame(width: width, height: height, pixels: pixels)!
    }

    @Test func titleStillReadsExistingFrameAtItsRealPixelSizeWithoutRefreshingOrFetching() throws {
        let root = try ArtworkTestSupport.scratchFolder("drive-title-still")
        defer { try? FileManager.default.removeItem(at: root) }
        let clock = FakeArtworkClock(Date(timeIntervalSince1970: 1_800_000_000))
        let dir = root.appendingPathComponent("drive-frames", isDirectory: true)
        let fs = InstrumentedDriveFrameFileSystem()
        let cache = DriveFrameCache(directory: dir, clock: { clock.now() }, fileSystem: fs)
        let id = makeIdentity(host: "drive.invalid", user: "test", path: "/v/时轨之门.mkv")
        #expect(cache.storedStill(for: id) == nil)
        #expect(!FileManager.default.fileExists(atPath: dir.path))
        let jpeg = ArtworkTestSupport.jpeg(width: 320, height: 180)
        let pic = DrivePicture(kind: .driveFrame, imageData: jpeg, pixelWidth: 480, pixelHeight: 270, cacheKey: "old")
        #expect(cache.storeFrame(pic, for: id, persistHistory: true))
        cache.flush()
        let index = try Data(contentsOf: cache.indexURL)
        fs.resetCounts()
        clock.advance(seconds: 10)
        let found = try #require(cache.storedStill(for: id))
        #expect(found.picture.pixelWidth == 320 && found.picture.pixelHeight == 180)
        #expect(found.picture.imageData == jpeg && found.picture.kind == .driveFrame)
        #expect(found.file == dir.appendingPathComponent(id.cacheKey + ".jpg"))
        let changed = makeIdentity(host: "drive.invalid", user: "test", path: "/v/时轨之门.mkv", size: 4_000_001)
        #expect(cache.storedStill(for: changed) == nil)
        clock.advance(seconds: DriveFrameCache.defaultMaxAge)
        #expect(cache.storedStill(for: id) == nil)
        cache.flush()
        #expect(try Data(contentsOf: cache.indexURL) == index)
        #expect(try Data(contentsOf: found.file) == jpeg)
        #expect(fs.indexWriteCount == 0)
    }

    @Test func titleStillRejectsCorruptIndexOversizeAndOnlineFramesWithoutDeletingFiles() throws {
        let root = try ArtworkTestSupport.scratchFolder("drive-title-still-reject")
        defer { try? FileManager.default.removeItem(at: root) }
        let id = makeIdentity(host: "drive.invalid", user: "test", path: "/v/晴空物语.mp4")
        let dir = root.appendingPathComponent("drive-frames", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false)
        let cache = DriveFrameCache(directory: dir)
        let index = Data("{".utf8), jpg = ArtworkTestSupport.jpeg(width: 96, height: 54)
        let frame = dir.appendingPathComponent(id.cacheKey + ".jpg")
        try jpg.write(to: frame)
        try index.write(to: cache.indexURL)
        #expect(cache.storedStill(for: id) == nil)
        #expect(try Data(contentsOf: cache.indexURL) == index)
        #expect(try Data(contentsOf: frame) == jpg)

        // This second cache received a real entry; only frames of the video belong to this source.
        let other = DriveFrameCache(directory: root.appendingPathComponent("other", isDirectory: true))
        for kind in [DrivePictureKind.onlineBackdrop, .onlineStill] {
            #expect(other.storeFrame(samplePicture(width: 96, height: 54, kind: kind), for: id, persistHistory: true))
            #expect(other.storedStill(for: id) == nil)
        }
        #expect(other.storeFrame(samplePicture(width: 640, height: 360), for: id, persistHistory: true))
        #expect(other.storedStill(for: id) == nil)
        other.flush()
    }

    @Test func encoderScalesDownTo480WithoutEnlargingAndStripsMetadata() throws {
        let large = makeRGBFrame(width: 1280, height: 720)
        let encodedLarge = try #require(DriveFrameEncoder.encodeJPEG(large))
        #expect(encodedLarge.width == 480)
        #expect(encodedLarge.height == 270)
        let dimsLarge = try #require(DriveFrameEncoder.dimensions(of: encodedLarge.data))
        #expect(dimsLarge.width == 480 && dimsLarge.height == 270)

        let source = try #require(CGImageSourceCreateWithData(encodedLarge.data as CFData, nil))
        let props = (CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any]) ?? [:]
        // ImageIO synthesizes basic ColorSpace / PixelXDimension / PixelYDimension keys for every JPEG,
        // so verify no camera, date, comment, GPS or IPTC metadata exists.
        if let exif = props[kCGImagePropertyExifDictionary] as? [CFString: Any] {
            let allowed: Set<String> = [
                kCGImagePropertyExifColorSpace as String,
                kCGImagePropertyExifPixelXDimension as String,
                kCGImagePropertyExifPixelYDimension as String,
            ]
            #expect(Set(exif.keys.map { $0 as String }).isSubset(of: allowed), "Unexpected EXIF keys: \(exif)")
        }
        #expect(props[kCGImagePropertyGPSDictionary] == nil)
        #expect(props[kCGImagePropertyIPTCDictionary] == nil)

        let small = makeRGBFrame(width: 320, height: 180)
        let encodedSmall = try #require(DriveFrameEncoder.encodeJPEG(small))
        #expect(encodedSmall.width == 320)
        #expect(encodedSmall.height == 180)
    }

    @Test func diskLayoutAndIndexContainOnlyHashesAndNoHostUserOrPath() throws {
        let root = try ArtworkTestSupport.scratchFolder("drive-frames-privacy")
        defer { try? FileManager.default.removeItem(at: root) }
        let dirs = ArtworkDirectories(cache: root.appendingPathComponent("Artwork", isDirectory: true),
                                      userImages: root.appendingPathComponent("UserImages", isDirectory: true))
        let cache = DriveFrameCache(directories: dirs)
        let id = makeIdentity(driveID: "webdav-secret",
                              host: "secret-nas.example",
                              user: "alice",
                              path: "/PrivateVault/MyHiddenShow.mkv")
        let pic = samplePicture(seed: 3, key: id.cacheKey)
        #expect(cache.storeFrame(pic, for: id, persistHistory: true))
        cache.recordFailure(.noData, for: makeIdentity(path: "/PrivateVault/NoDataClip.mkv"), persistHistory: true)
        cache.flush()

        let entries = try FileManager.default.contentsOfDirectory(at: dirs.driveFrames, includingPropertiesForKeys: nil)
        let names = entries.map(\.lastPathComponent).sorted()
        #expect(names == [id.cacheKey + ".jpg", "index.json"])
        #expect(DriveFrameCache.isDigest(id.cacheKey))

        let indexText = String(decoding: try Data(contentsOf: cache.indexURL), as: UTF8.self)
        for forbidden in ["secret-nas.example", "alice", "PrivateVault", "MyHiddenShow", "NoDataClip", "webdav-secret"] {
            #expect(!indexText.contains(forbidden), "index.json leaked \(forbidden)")
            #expect(names.allSatisfy { !$0.contains(forbidden) })
        }
    }

    @Test func lruEvictionDropsLeastRecentlyShownAndRefreshesOnLoad() throws {
        let root = try ArtworkTestSupport.scratchFolder("drive-frames-lru")
        defer { try? FileManager.default.removeItem(at: root) }
        let clock = FakeArtworkClock(Date(timeIntervalSince1970: 1_800_000_000))
        let pA = samplePicture(width: 480, height: 270, seed: 1, key: "a")
        let pB = samplePicture(width: 480, height: 270, seed: 2, key: "b")
        let pC = samplePicture(width: 480, height: 270, seed: 3, key: "c")
        let pD = samplePicture(width: 480, height: 270, seed: 4, key: "d")

        // Cap fits 3 pictures but not 4.
        let largest = max(pA.imageData.count, max(pB.imageData.count, max(pC.imageData.count, pD.imageData.count)))
        let smallest = min(pA.imageData.count, min(pB.imageData.count, min(pC.imageData.count, pD.imageData.count)))
        let limit = Int64(largest * 3 + smallest / 2)
        let cache = DriveFrameCache(directory: root.appendingPathComponent("drive-frames", isDirectory: true),
                                    byteLimit: limit,
                                    clock: { clock.now() })

        let idA = makeIdentity(path: "/v/a.mkv")
        let idB = makeIdentity(path: "/v/b.mkv")
        let idC = makeIdentity(path: "/v/c.mkv")
        let idD = makeIdentity(path: "/v/d.mkv")

        #expect(cache.storeFrame(pA, for: idA, persistHistory: true))
        clock.advance(seconds: 10)
        #expect(cache.storeFrame(pB, for: idB, persistHistory: true))
        clock.advance(seconds: 10)
        #expect(cache.storeFrame(pC, for: idC, persistHistory: true))
        clock.advance(seconds: 10)

        // Show A so B becomes the least-recently-shown entry.
        #expect(cache.loadFrame(for: idA, persistHistory: true)?.imageData == pA.imageData)
        clock.advance(seconds: 10)

        // Storing D pushes total over limit -> B must be evicted, while A, C and D stay.
        #expect(cache.storeFrame(pD, for: idD, persistHistory: true))
        #expect(cache.totalBytes <= limit)
        #expect(cache.loadFrame(for: idB, persistHistory: true) == nil)
        let urlB = try #require(cache.frameURL(for: idB.cacheKey))
        #expect(!FileManager.default.fileExists(atPath: urlB.path))
        #expect(cache.loadFrame(for: idA, persistHistory: true) != nil)
        #expect(cache.loadFrame(for: idC, persistHistory: true) != nil)
        #expect(cache.loadFrame(for: idD, persistHistory: true) != nil)
    }

    @Test func defaultsAre200MBAnd30DaysAndPurgePins29DayKeptVs31DayDeletedOnDisk() throws {
        #expect(DriveFrameCache.defaultByteLimit == 200 * 1024 * 1024)
        #expect(DriveFrameCache.defaultMaxAge == 30 * 86_400)

        let root = try ArtworkTestSupport.scratchFolder("drive-frames-expiry")
        defer { try? FileManager.default.removeItem(at: root) }
        let clock = FakeArtworkClock(Date(timeIntervalSince1970: 1_800_000_000))
        let dir = root.appendingPathComponent("drive-frames", isDirectory: true)
        let cache = DriveFrameCache(directory: dir, clock: { clock.now() })

        let oldID = makeIdentity(path: "/v/old-31d.mkv")
        let boundaryID = makeIdentity(path: "/v/kept-29d.mkv")
        let failedID = makeIdentity(path: "/v/failed.mkv")
        #expect(cache.storeFrame(samplePicture(seed: 10, key: "old"), for: oldID, persistHistory: true))
        cache.recordFailure(.noData, for: failedID, persistHistory: true)

        clock.advance(days: 2)
        #expect(cache.storeFrame(samplePicture(seed: 11, key: "kept"), for: boundaryID, persistHistory: true))
        cache.flush()

        let oldURL = try #require(cache.frameURL(for: oldID.cacheKey))
        let keptURL = try #require(cache.frameURL(for: boundaryID.cacheKey))
        #expect(FileManager.default.fileExists(atPath: oldURL.path))
        #expect(FileManager.default.fileExists(atPath: keptURL.path))

        // Drop an orphan .jpg and a stray .tmp- file inside drive-frames.
        let orphan = dir.appendingPathComponent(String(repeating: "a", count: 64) + ".jpg")
        let strayTmp = dir.appendingPathComponent(".index.json.tmp-stale")
        try Data([0xFF, 0xD8]).write(to: orphan)
        try Data([0x01]).write(to: strayTmp)

        // Advance 29 more days: oldID is 31 d old (> 30 d), boundaryID is 29 d old (< 30 d).
        clock.advance(days: 29)
        let removed = cache.purgeExpired()
        #expect(removed >= 2)
        // Assert directly on disk BEFORE calling loadFrame so purgeExpired itself is proven.
        #expect(!FileManager.default.fileExists(atPath: oldURL.path))
        #expect(FileManager.default.fileExists(atPath: keptURL.path))
        #expect(!FileManager.default.fileExists(atPath: orphan.path))
        #expect(!FileManager.default.fileExists(atPath: strayTmp.path))
        #expect(cache.frameCount == 1)
        #expect(cache.loadFrame(for: boundaryID, persistHistory: true) != nil)
        #expect(cache.failure(for: failedID) == nil)
    }

    @Test func indexWritesAreDebouncedNotPerHitAndExpiredFailuresArePrunedOnRecord() throws {
        let root = try ArtworkTestSupport.scratchFolder("drive-frames-debounce")
        defer { try? FileManager.default.removeItem(at: root) }
        let clock = FakeArtworkClock(Date(timeIntervalSince1970: 1_800_000_000))
        let fs = InstrumentedDriveFrameFileSystem()
        let cache = DriveFrameCache(directory: root.appendingPathComponent("drive-frames", isDirectory: true),
                                    flushDelay: .seconds(60),
                                    clock: { clock.now() },
                                    fileSystem: fs)

        let id = makeIdentity(path: "/v/hot.mkv")
        #expect(cache.storeFrame(samplePicture(seed: 1, key: "hot"), for: id, persistHistory: true))
        // Store marks index dirty without synchronous full-index rewrite.
        #expect(fs.indexWriteCount == 0)

        // 25 cache hits refresh `lastShownAt` in memory with ZERO synchronous index.json rewrites (S-2/S3).
        for _ in 0..<25 {
            clock.advance(seconds: 1)
            #expect(cache.loadFrame(for: id, persistHistory: true) != nil)
        }
        #expect(fs.indexWriteCount == 0)

        // Explicit flush writes index.json once; a second flush is a no-op.
        cache.flush()
        #expect(fs.indexWriteCount == 1)
        cache.flush()
        #expect(fs.indexWriteCount == 1)

        // Recording a new failure prunes already-expired failure rows (pct:S3).
        let staleFail = makeIdentity(path: "/v/stale-fail.mkv")
        let freshFail = makeIdentity(path: "/v/fresh-fail.mkv")
        cache.recordFailure(.noData, for: staleFail, persistHistory: true)
        #expect(cache.failureCount == 1)
        clock.advance(seconds: DriveFrameCache.failureLifetime + 10)
        cache.recordFailure(.timedOut, for: freshFail, persistHistory: true)
        #expect(cache.failureCount == 1)
        #expect(cache.failure(for: staleFail) == nil)
        #expect(cache.failure(for: freshFail) == .timedOut)
    }

    @Test func corruptIndexDeletesUntrackedJPEGsAndTempFilesAndRecovers() throws {
        let root = try ArtworkTestSupport.scratchFolder("drive-frames-corrupt")
        defer { try? FileManager.default.removeItem(at: root) }
        let dir = root.appendingPathComponent("drive-frames", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)

        let staleJPEG = dir.appendingPathComponent(String(repeating: "b", count: 64) + ".jpg")
        let strayTmp = dir.appendingPathComponent(".index.json.tmp-crash")
        let indexFile = dir.appendingPathComponent("index.json")
        try Data([0xFF, 0xD8, 0xFF, 0xD9]).write(to: staleJPEG)
        try Data("partial".utf8).write(to: strayTmp)
        try Data("{not valid json!!!".utf8).write(to: indexFile)

        let cache = DriveFrameCache(directory: dir)
        let id = makeIdentity(path: "/v/recovered.mkv")
        #expect(cache.loadFrame(for: id, persistHistory: true) == nil)
        #expect(!FileManager.default.fileExists(atPath: staleJPEG.path))
        #expect(!FileManager.default.fileExists(atPath: strayTmp.path))
        #expect(!FileManager.default.fileExists(atPath: indexFile.path))

        #expect(cache.storeFrame(samplePicture(seed: 2, key: "r"), for: id, persistHistory: true))
        cache.flush()
        #expect(cache.loadFrame(for: id, persistHistory: true) != nil)
    }

    @Test func removeSourceClearsOnlyThatDriveOrShareAndBumpsVersionOnlyWhenRemoving() throws {
        let root = try ArtworkTestSupport.scratchFolder("drive-frames-source")
        defer { try? FileManager.default.removeItem(at: root) }
        let cache = DriveFrameCache(directory: root.appendingPathComponent("drive-frames", isDirectory: true))

        // Removing an absent drive/share when empty must NOT bump generation or removal version (S-8).
        let versionEmpty = cache.currentVersion
        #expect(!cache.removeSource(.remote(driveID: "nonexistent")))
        #expect(cache.currentVersion == versionEmpty)

        let driveA = makeIdentity(driveID: "drive-a", path: "/a/1.mkv")
        let driveAFail = makeIdentity(driveID: "drive-a", path: "/a/2.mkv")
        let driveB = makeIdentity(driveID: "drive-b", path: "/b/1.mkv")
        let shareUUID = UUID()
        let shareID = DriveFileIdentity(source: .share(shareUUID),
                                        libraryPath: "/Volumes/nas/s1.mkv", size: 1000, modified: nil)
        let volumeURL = root.appendingPathComponent("Vol", isDirectory: true)
        let volumeID = DriveFileIdentity(source: .volume(volumeURL),
                                         libraryPath: volumeURL.appendingPathComponent("v1.mkv").path, size: 1000, modified: nil)

        #expect(cache.storeFrame(samplePicture(seed: 1, key: "a"), for: driveA, persistHistory: true))
        cache.recordFailure(.noData, for: driveAFail, persistHistory: true)
        #expect(cache.storeFrame(samplePicture(seed: 2, key: "b"), for: driveB, persistHistory: true))
        #expect(cache.storeFrame(samplePicture(seed: 3, kind: .shareFrame, key: "s"), for: shareID, persistHistory: true))
        #expect(cache.storeFrame(samplePicture(seed: 4, kind: .shareFrame, key: "v"), for: volumeID, persistHistory: true))

        let versionBeforeRemove = cache.currentVersion
        // Removing an unrelated drive does NOT bump version.
        #expect(!cache.removeSource(.remote(driveID: "drive-unused")))
        #expect(cache.currentVersion == versionBeforeRemove)

        // Removing drive-a removes ONLY drive-a and bumps sourceRemovalVersion (NOT fullClearGeneration).
        #expect(cache.removeSource(.remote(driveID: "drive-a")))
        let deltaA = cache.changes(since: versionBeforeRemove)
        #expect(!deltaA.fullClearOccurred)
        #expect(deltaA.removedSourceHashes == [DriveBrowserSource.remote(driveID: "drive-a").storageHash])
        #expect(cache.loadFrame(for: driveA, persistHistory: true) == nil)
        #expect(cache.failure(for: driveAFail) == nil)
        #expect(cache.loadFrame(for: driveB, persistHistory: true) != nil)
        #expect(cache.loadFrame(for: shareID, persistHistory: true) != nil)
        #expect(cache.loadFrame(for: volumeID, persistHistory: true) != nil)

        #expect(cache.removeSource(.share(shareUUID)))
        #expect(cache.loadFrame(for: shareID, persistHistory: true) == nil)
        #expect(cache.loadFrame(for: driveB, persistHistory: true) != nil)
        #expect(cache.loadFrame(for: volumeID, persistHistory: true) != nil)
    }

    @Test(.timeLimit(.minutes(1)))
    func blockedDiskIOInCacheDoesNotDelayCachedStateOrGenerationRead() async throws {
        // B-1 / pct:B2 & N-tests: main-actor queries (`cachedState`, `currentGeneration`) must NEVER
        // wait on `ioLock`, and a regression fails via bounded wait rather than hanging the suite.
        let root = try ArtworkTestSupport.scratchFolder("drive-frames-nonblocking")
        defer { try? FileManager.default.removeItem(at: root) }
        let fs = InstrumentedDriveFrameFileSystem()
        let cache = DriveFrameCache(directory: root.appendingPathComponent("drive-frames", isDirectory: true),
                                    fileSystem: fs)
        let service = LiveDrivePictureService(
            lookup: nil, frameCache: cache, meteredMonitor: StaticDriveMeteredPathMonitor(),
            remoteReader: { _, _, _ in RemotePosterSampleResult(outcome: .none(reason: "unused", candidates: []), failure: .unavailable, bytesRead: 0) },
            cachedBytesReader: { _, _ in nil },
            localReader: { _ in .none(reason: "unused", candidates: []) }
        )

        fs.armBlockingWrite()
        let id = makeIdentity(path: "/v/slow-write.mkv")
        let pic = samplePicture(seed: 9, key: "slow")
        let writer = Task.detached(priority: .utility) {
            _ = cache.storeFrame(pic, for: id, persistHistory: true)
        }
        defer { fs.unblockWrite() }
        // Wait with a bounded timeout until the background writer is blocked inside `ioLock`.
        #expect(fs.waitUntilWriteBlocked(timeout: .seconds(5)), "Background writer did not enter blocked I/O")

        // Run the non-blocking queries on a separate dispatch thread with a bounded 5 s wait so a
        // regression fails cleanly instead of hanging indefinitely.
        let probeDone = DispatchSemaphore(value: 0)
        let cachedResult = OSAllocatedUnfairLock<DrivePictureState?>(initialState: .loading)
        DispatchQueue.global(qos: .userInitiated).async {
            _ = cache.currentGeneration
            _ = cache.currentVersion
            let state = service.cachedState(for: id)
            _ = service.status
            cachedResult.withLock { $0 = state }
            probeDone.signal()
        }
        let completedInTime = probeDone.wait(timeout: .now() + .seconds(5)) == .success
        fs.unblockWrite()
        await writer.value

        #expect(completedInTime, "currentGeneration/cachedState/status blocked on ioLock during slow disk write")
        #expect(cachedResult.withLock { $0 } == nil)
    }

    @Test(.timeLimit(.minutes(1)))
    func debouncedIndexFlushWritesNothingAfterPersistHistoryTurnsOff() async throws {
        // F4: if history turns off while a debounced index flush is pending (or before endSession flush),
        // dirty state is dropped and index.json is NOT written after the switch (deterministic, zero sleeps).
        let root = try ArtworkTestSupport.scratchFolder("drive-frames-flush-policy")
        defer { try? FileManager.default.removeItem(at: root) }
        let fs = InstrumentedDriveFrameFileSystem()
        let allowPersist = OSAllocatedUnfairLock(initialState: true)
        let sleepReady = DispatchSemaphore(value: 0)
        let sleepGate = OSAllocatedUnfairLock<CheckedContinuation<Void, Error>?>(initialState: nil)
        // pct:N-3: keep completed flag and waiter continuation under ONE lock so hand-off cannot race.
        let flushState = OSAllocatedUnfairLock<(completed: Bool, waiter: CheckedContinuation<Void, Never>?)>(initialState: (false, nil))

        let cache = DriveFrameCache(
            directory: root.appendingPathComponent("drive-frames", isDirectory: true),
            flushDelay: .seconds(5),
            fileSystem: fs,
            isPersistAllowed: { allowPersist.withLock { $0 } },
            flushSleep: { _ in
                try await withTaskCancellationHandler {
                    try await withCheckedThrowingContinuation { cont in
                        sleepGate.withLock { $0 = cont }
                        sleepReady.signal()
                    }
                } onCancel: {
                    let cont = sleepGate.withLock { let c = $0; $0 = nil; return c }
                    cont?.resume(throwing: CancellationError())
                }
            },
            onFlushFinished: {
                let waiter = flushState.withLock { state -> CheckedContinuation<Void, Never>? in
                    state.completed = true
                    let c = state.waiter
                    state.waiter = nil
                    return c
                }
                waiter?.resume()
            }
        )

        let id = makeIdentity(path: "/v/flush-check.mkv")
        #expect(cache.storeFrame(samplePicture(seed: 4, key: "f"), for: id, persistHistory: true))
        #expect(fs.indexWriteCount == 0)
        #expect(sleepReady.wait(timeout: .now() + .seconds(5)) == .success)

        // Flip history OFF while the debounced flush task is waiting, then release the debounce timer:
        // the background debounced flush must write 0 times and drop dirty state!
        allowPersist.withLock { $0 = false }
        let gateCont = sleepGate.withLock { let c = $0; $0 = nil; return c }
        gateCont?.resume()
        await withCheckedContinuation { cont in
            let already = flushState.withLock { state -> Bool in
                if state.completed { return true }
                state.waiter = cont
                return false
            }
            if already { cont.resume() }
        }
        #expect(fs.indexWriteCount == 0)
        #expect(!FileManager.default.fileExists(atPath: cache.indexURL.path))

        // Explicit flush while history is off also writes nothing; re-enabling history does not resurrect dropped dirty state.
        cache.flush()
        #expect(fs.indexWriteCount == 0)
        allowPersist.withLock { $0 = true }
        cache.flush()
        #expect(fs.indexWriteCount == 0)
    }

    @Test(.timeLimit(.minutes(1)))
    func readAgainFailureRemovalPersistsAcrossRelaunchEvenWhenHistoryIsOff() async throws {
        // core:S-1: a failure recorded while history was on and later cleared by "read again" after
        // history is switched off must be persisted immediately to index.json so it never returns
        // after a relaunch.
        let root = try ArtworkTestSupport.scratchFolder("drive-frames-read-again-history-off")
        defer { try? FileManager.default.removeItem(at: root) }
        let dir = root.appendingPathComponent("drive-frames", isDirectory: true)
        let cache = DriveFrameCache(directory: dir, flushDelay: .seconds(60))
        let service = LiveDrivePictureService(
            lookup: nil, frameCache: cache, meteredMonitor: StaticDriveMeteredPathMonitor(),
            remoteReader: { _, _, _ in
                RemotePosterSampleResult(outcome: .none(reason: "drive sent no data", candidates: []),
                                         failure: .noData, bytesRead: 0)
            },
            cachedBytesReader: { _, _ in nil }
        )
        service.apply(DrivePicturePolicy(persistHistory: true, onlineMatching: false))

        let url = try #require(URL(string: "https://drive.example/drive-a/stale-failure.mkv"))
        var source = MediaSource(url: url, kind: .url)
        source.driveID = "drive-a"
        let id = DriveFileIdentity(source: .remote(driveID: "drive-a"),
                                   libraryPath: DriveFileIdentity.libraryPath(for: source),
                                   size: 4_000_000, modified: nil)
        let req = DrivePictureRequest(identity: id, source: source, order: 0)

        // 1. With history ON, record the 24 h failure and persist it to index.json.
        for await _ in service.pictureStates(for: req) {}
        cache.flush()
        #expect(cache.failure(for: id) == .noData)
        let indexBeforeData = try Data(contentsOf: cache.indexURL)
        #expect(String(data: indexBeforeData, encoding: .utf8)?.contains(id.cacheKey) == true)

        // 2. Switch history OFF, trigger "read again", then close the browser session.
        service.apply(DrivePicturePolicy(persistHistory: false, onlineMatching: false))
        service.readAgain([id])
        await service.drainBackgroundDiskWorkForTesting()
        service.endSession()
        await service.drainBackgroundDiskWorkForTesting()

        // 3. Verify BOTH the raw index.json on disk (simulating a cold process relaunch) and a
        //    fresh DriveFrameCache instance on the same directory report no failure.
        let indexAfterData = try Data(contentsOf: cache.indexURL)
        #expect(String(data: indexAfterData, encoding: .utf8)?.contains(id.cacheKey) == false,
                "Cleared failure must be removed from index.json even when persistHistory is off")
        let relaunchedCache = DriveFrameCache(directory: dir)
        #expect(relaunchedCache.failure(for: id) == nil)
    }

    @Test(.timeLimit(.minutes(1)))
    func readAgainWithHistoryOffWritesRemovalOnlyIndexWithoutLeakingPendingAdditions() async throws {
        // F-1 (be-b-review-4): if failure A is recorded with history on (pending inside the debounce window,
        // not yet flushed to disk), then history turns off (`discardPendingFlush`) and "read again" clears an
        // already-persisted failure B, index.json must remove B without writing pending failure A to disk.
        let root = try ArtworkTestSupport.scratchFolder("drive-frames-removal-only-history-off")
        defer { try? FileManager.default.removeItem(at: root) }
        let dir = root.appendingPathComponent("drive-frames", isDirectory: true)
        let cache = DriveFrameCache(directory: dir, flushDelay: .seconds(60))
        let service = LiveDrivePictureService(
            lookup: nil, frameCache: cache, meteredMonitor: StaticDriveMeteredPathMonitor(),
            remoteReader: { _, _, _ in
                RemotePosterSampleResult(outcome: .none(reason: "drive sent no data", candidates: []),
                                         failure: .noData, bytesRead: 0)
            },
            cachedBytesReader: { _, _ in nil }
        )
        service.apply(DrivePicturePolicy(persistHistory: true, onlineMatching: false))

        let urlB = try #require(URL(string: "https://drive.example/drive-a/persisted-b.mkv"))
        var sourceB = MediaSource(url: urlB, kind: .url); sourceB.driveID = "drive-a"
        let idB = DriveFileIdentity(source: .remote(driveID: "drive-a"),
                                    libraryPath: DriveFileIdentity.libraryPath(for: sourceB),
                                    size: 4_000_000, modified: nil)
        let reqB = DrivePictureRequest(identity: idB, source: sourceB, order: 0)

        let urlA = try #require(URL(string: "https://drive.example/drive-a/pending-a.mkv"))
        var sourceA = MediaSource(url: urlA, kind: .url); sourceA.driveID = "drive-a"
        let idA = DriveFileIdentity(source: .remote(driveID: "drive-a"),
                                    libraryPath: DriveFileIdentity.libraryPath(for: sourceA),
                                    size: 5_000_000, modified: nil)
        let reqA = DrivePictureRequest(identity: idA, source: sourceA, order: 1)

        // 1. Record B with history ON and flush it to disk.
        for await _ in service.pictureStates(for: reqB) {}
        cache.flush()
        let beforeText = try String(decoding: Data(contentsOf: cache.indexURL), as: UTF8.self)
        #expect(beforeText.contains(idB.cacheKey))

        // 2. Record A with history ON (60 s debounce keeps A pending in memory, NOT on disk).
        for await _ in service.pictureStates(for: reqA) {}
        await service.drainBackgroundDiskWorkForTesting()
        let midText = try String(decoding: Data(contentsOf: cache.indexURL), as: UTF8.self)
        #expect(!midText.contains(idA.cacheKey), "Pending failure A must not have flushed yet")

        // 3. Switch history OFF, then call readAgain on B.
        service.apply(DrivePicturePolicy(persistHistory: false, onlineMatching: false))
        await service.drainBackgroundDiskWorkForTesting()
        service.readAgain([idB])
        await service.drainBackgroundDiskWorkForTesting()
        service.endSession()
        await service.drainBackgroundDiskWorkForTesting()

        // 4. Verify index.json removed B and did NOT leak pending addition A onto disk.
        let afterText = try String(decoding: Data(contentsOf: cache.indexURL), as: UTF8.self)
        #expect(!afterText.contains(idB.cacheKey), "Cleared failure B must be removed from index.json")
        #expect(!afterText.contains(idA.cacheKey), "Pending failure A from before history turned off must never reach index.json")
        let relaunched = DriveFrameCache(directory: dir)
        #expect(relaunched.failure(for: idB) == nil)
        #expect(relaunched.failure(for: idA) == nil)
    }

    @Test func historyOffWritesNothingAndNeverCreatesDirectory() throws {
        let root = try ArtworkTestSupport.scratchFolder("drive-frames-no-history")
        defer { try? FileManager.default.removeItem(at: root) }
        let dir = root.appendingPathComponent("drive-frames", isDirectory: true)
        let cache = DriveFrameCache(directory: dir)
        let id = makeIdentity(path: "/v/private.mkv")

        #expect(!cache.storeFrame(samplePicture(seed: 5, key: "p"), for: id, persistHistory: false))
        cache.recordFailure(.noData, for: id, persistHistory: false)
        #expect(cache.loadFrame(for: id, persistHistory: false) == nil)
        #expect(cache.failure(for: id) == nil)
        #expect(!FileManager.default.fileExists(atPath: dir.path))
    }

    @MainActor
    @Test func clearHistoryClearOnlineArtworkClearAutomaticAndClearCacheEmptyDriveFramesWhileTrimKeepsIt() throws {
        let root = try ArtworkTestSupport.scratchFolder("drive-frames-clears")
        defer { try? FileManager.default.removeItem(at: root) }
        let library = MediaLibrary(databaseURL: root.appendingPathComponent("library.sqlite"))
        defer { library.close() }
        let cache = DriveFrameCache(directories: library.artworkDirectories)
        let id = makeIdentity(path: "/v/kept.mkv")

        #expect(cache.storeFrame(samplePicture(seed: 6, key: "k1"), for: id, persistHistory: true))
        cache.flush()
        #expect(cache.frameCount == 1)

        // trimCache() must not treat `drive-frames` as an orphan folder inside ArtworkDirectories.
        library.artworkStore?.trimCache()
        #expect(cache.loadFrame(for: id, persistHistory: true) != nil)

        // MediaLibrary.clearHistory empties drive-frames.
        library.clearHistory()
        #expect(cache.frameCount == 0)
        #expect(cache.loadFrame(for: id, persistHistory: true) == nil)
        #expect(!FileManager.default.fileExists(atPath: library.artworkDirectories.driveFrames.path))

        // Re-populate, then clear via "清除已下载的海报" (ArtworkStore.clearOnlineArtwork).
        #expect(cache.storeFrame(samplePicture(seed: 7, key: "k2"), for: id, persistHistory: true))
        #expect(cache.frameCount == 1)
        _ = library.artworkStore?.clearOnlineArtwork()
        #expect(cache.frameCount == 0)
        #expect(cache.loadFrame(for: id, persistHistory: true) == nil)

        // Re-populate, then clear via ArtworkStore.clearAutomatic() (pct:S5).
        #expect(cache.storeFrame(samplePicture(seed: 8, key: "k3"), for: id, persistHistory: true))
        #expect(cache.frameCount == 1)
        try library.artworkStore?.clearAutomatic()
        #expect(cache.frameCount == 0)
        #expect(cache.loadFrame(for: id, persistHistory: true) == nil)

        // Re-populate, then clear via ArtworkStore.clearCache().
        #expect(cache.storeFrame(samplePicture(seed: 9, key: "k4"), for: id, persistHistory: true))
        library.artworkStore?.clearCache()
        #expect(cache.frameCount == 0)
    }

    @MainActor
    @Test(.timeLimit(.minutes(1)))
    func preferenceHooksRemoveFramesOnWebDAVRemovalSMBRemovalAndFrameSwitchOff() async throws {
        // pct:S5: exercises the real `FlayerPreferencesStore.changed(from:)` hooks in an isolated store.
        let root = try ArtworkTestSupport.scratchFolder("drive-frames-prefs-hooks")
        defer { try? FileManager.default.removeItem(at: root) }
        let library = MediaLibrary(databaseURL: root.appendingPathComponent("library.sqlite"))
        defer { library.close() }
        let config = PlaybackCoordinatorConfiguration(softwareRendering: true, audioEnabled: false,
                                                      persistHistory: true, playbackRangeStorageURL: nil)
        let coordinator = PlaybackCoordinator(
            configuration: config,
            playlist: PlaylistStore(fileURL: root.appendingPathComponent("playlist.json"), persistHistory: false),
            library: library, installsCommandRuntime: false
        )
        let session = FlayerSession(controller: coordinator)
        let prefsStore = FlayerPreferencesStore(fileURL: root.appendingPathComponent("preferences.json"))

        let serverA = FlayerWebDAVServer(name: "Server A", baseURL: URL(string: "https://dav-a.example/dav/")!, userName: "alice")
        let serverB = FlayerWebDAVServer(name: "Server B", baseURL: URL(string: "https://dav-b.example/dav/")!, userName: "bob")
        let share1 = FlayerSMBShare(name: "NAS Share", url: URL(string: "smb://nas.example/media")!)
        prefsStore.value.webDAVServers = [serverA, serverB]
        prefsStore.value.smbShares = [share1]
        prefsStore.attach(to: session)

        let cache = DriveFrameCache(directories: library.artworkDirectories)
        let idA = makeIdentity(driveID: serverA.driveID, path: "/a/clip.mkv")
        let idB = makeIdentity(driveID: serverB.driveID, path: "/b/clip.mkv")
        let idShare = DriveFileIdentity(source: .share(share1.id),
                                        libraryPath: "/Volumes/nas/clip.mkv", size: 1024, modified: nil)
        #expect(cache.storeFrame(samplePicture(seed: 1, key: "a"), for: idA, persistHistory: true))
        #expect(cache.storeFrame(samplePicture(seed: 2, key: "b"), for: idB, persistHistory: true))
        #expect(cache.storeFrame(samplePicture(seed: 3, kind: .shareFrame, key: "s"), for: idShare, persistHistory: true))

        // 1. Removing WebDAV server A clears ONLY server A's entries.
        prefsStore.value.webDAVServers = [serverB]
        await prefsStore.drainDriveFrameCleanupForTesting()
        #expect(cache.loadFrame(for: idA, persistHistory: true) == nil)
        #expect(cache.loadFrame(for: idB, persistHistory: true) != nil)
        #expect(cache.loadFrame(for: idShare, persistHistory: true) != nil)

        // 2. Removing SMB share clears ONLY that share's entries.
        prefsStore.value.smbShares = []
        await prefsStore.drainDriveFrameCleanupForTesting()
        #expect(cache.loadFrame(for: idShare, persistHistory: true) == nil)
        #expect(cache.loadFrame(for: idB, persistHistory: true) != nil)

        // 3. Flipping `driveFrameReading` off for server B clears server B's entries.
        prefsStore.value.setReadsDriveFrames(false, driveID: serverB.driveID)
        await prefsStore.drainDriveFrameCleanupForTesting()
        #expect(cache.loadFrame(for: idB, persistHistory: true) == nil)

        withExtendedLifetime(session) {}
        await coordinator.shutdown()
    }

    @MainActor
    @Test(.timeLimit(.minutes(1)))
    func launchAttachPurgesExpiredFramesOnUtilityQueueWithoutOpeningDriveBrowser() async throws {
        // tog:N5: expiry purge runs once after launch on a utility queue even when the drive browser is never opened.
        let root = try ArtworkTestSupport.scratchFolder("drive-frames-launch-purge")
        defer { try? FileManager.default.removeItem(at: root) }
        let library = MediaLibrary(databaseURL: root.appendingPathComponent("library.sqlite"))
        defer { library.close() }

        // Seed an expired frame (35 days old) on disk before launching/attaching preferences.
        let pastDate = Date().addingTimeInterval(-(35 * 86_400))
        let seedCache = DriveFrameCache(directories: library.artworkDirectories, clock: { pastDate })
        let expiredID = makeIdentity(path: "/v/expired-at-launch.mkv")
        #expect(seedCache.storeFrame(samplePicture(seed: 4, key: "exp"), for: expiredID, persistHistory: true))
        seedCache.flush()
        let expiredURL = try #require(seedCache.frameURL(for: expiredID.cacheKey))
        #expect(FileManager.default.fileExists(atPath: expiredURL.path))

        let config = PlaybackCoordinatorConfiguration(softwareRendering: true, audioEnabled: false,
                                                      persistHistory: true, playbackRangeStorageURL: nil)
        let coordinator = PlaybackCoordinator(
            configuration: config,
            playlist: PlaylistStore(fileURL: root.appendingPathComponent("playlist.json"), persistHistory: false),
            library: library, installsCommandRuntime: false
        )
        let session = FlayerSession(controller: coordinator)
        let prefsStore = FlayerPreferencesStore(fileURL: root.appendingPathComponent("preferences.json"))
        prefsStore.attach(to: session)
        await prefsStore.drainDriveFrameCleanupForTesting()

        #expect(!session.hasDriveBrowserLoaded, "launch purge must not instantiate the drive browser")
        #expect(!FileManager.default.fileExists(atPath: expiredURL.path), "expired frame must be purged after launch")
        await coordinator.shutdown()
    }

    @Test(.timeLimit(.minutes(1)))
    func clearAsyncNeverWaitsOnBlockedDiskLockAndRetiresFolderOnceUnblocked() async throws {
        // tog:N6: clearing history bumps generation synchronously and retires the folder on the utility queue
        // without blocking the caller while another thread holds ioLock.
        let root = try ArtworkTestSupport.scratchFolder("drive-frames-nonblocking-clear")
        defer { try? FileManager.default.removeItem(at: root) }
        let dirs = ArtworkDirectories(cache: root.appendingPathComponent("Artwork", isDirectory: true),
                                      userImages: root.appendingPathComponent("UserImages", isDirectory: true))
        let fs = InstrumentedDriveFrameFileSystem()
        let cache = DriveFrameCache(directory: dirs.driveFrames, fileSystem: fs)

        let existingID = makeIdentity(path: "/v/before-clear.mkv")
        #expect(cache.storeFrame(samplePicture(seed: 1, key: "b"), for: existingID, persistHistory: true))
        cache.flush()

        fs.armBlockingWrite()
        let slowID = makeIdentity(path: "/v/slow-writer.mkv")
        let writer = Task.detached(priority: .utility) {
            _ = cache.storeFrame(self.samplePicture(seed: 2, key: "s"), for: slowID, persistHistory: true)
        }
        defer { fs.unblockWrite() }
        #expect(fs.waitUntilWriteBlocked(timeout: .seconds(5)))

        let genBefore = cache.currentGeneration
        let clearDone = DispatchSemaphore(value: 0)
        DispatchQueue.global(qos: .userInitiated).async {
            DriveFrameCache.clear(in: dirs)
            clearDone.signal()
        }
        let returnedImmediately = clearDone.wait(timeout: .now() + .seconds(5)) == .success
        #expect(returnedImmediately, "DriveFrameCache.clear(in:) must not block on ioLock")
        #expect(cache.currentGeneration == genBefore + 1, "generation must bump synchronously before clear returns")

        fs.unblockWrite()
        await writer.value
        cache.drainClearQueueForTesting()
        #expect(cache.frameCount == 0)
        #expect(!FileManager.default.fileExists(atPath: dirs.driveFrames.path))
    }

    @Test(.timeLimit(.minutes(1)))
    func flushAllCoordinatorsCompletesPendingAsyncClearOnQuitWithoutDrainingClearQueue() throws {
        // behaviour:F1 + P1-S3 + Q2: clearing history then quitting immediately deletes both the live
        // `drive-frames` folder and any `drive-frames.retired-*` folder synchronously on the terminate
        // path even while asynchronous background deletion is held back and clearQueue has not drained.
        let root = try ArtworkTestSupport.scratchFolder("drive-frames-clear-then-quit")
        defer { try? FileManager.default.removeItem(at: root) }
        let dirs = ArtworkDirectories(cache: root.appendingPathComponent("Artwork", isDirectory: true),
                                      userImages: root.appendingPathComponent("UserImages", isDirectory: true))
        let cache = DriveFrameCache(directories: dirs)
        let heldAsyncRemovals = OSAllocatedUnfairLock(initialState: [URL]())
        cache.setAsyncRemoveRetiredForTesting { url in
            heldAsyncRemovals.withLock { $0.append(url) }
        }
        defer { cache.setAsyncRemoveRetiredForTesting(nil) }

        let parentPath = dirs.driveFrames.deletingLastPathComponent().path
        let id = makeIdentity(path: "/v/quit-after-clear.mkv")
        #expect(cache.storeFrame(samplePicture(seed: 3, key: "q"), for: id, persistHistory: true))
        cache.flush()
        #expect(FileManager.default.fileExists(atPath: dirs.driveFrames.path))

        // 1. Block clearQueue so clearAsync()'s retirement cannot run before quit flush.
        let started = DispatchSemaphore(value: 0)
        let release = DispatchSemaphore(value: 0)
        cache.enqueueOnClearQueueForTesting {
            started.signal()
            release.wait()
        }
        defer {
            release.signal()
            cache.drainClearQueueForTesting()
        }
        #expect(started.wait(timeout: .now() + .seconds(5)) == .success)

        // Clear history (non-blocking) then trigger willTerminate flush without draining clearQueue.
        cache.clearAsync()
        #expect(FileManager.default.fileExists(atPath: dirs.driveFrames.path), "clearQueue is still blocked")
        DriveFrameCache.flushAllForTesting()
        #expect(!FileManager.default.fileExists(atPath: dirs.driveFrames.path),
                "flushAllForTesting must retire pending async clear synchronously before app exit")
        let leftovers1 = ((try? FileManager.default.contentsOfDirectory(atPath: parentPath)) ?? [])
            .filter { $0.hasPrefix(DriveFrameCache.folderName) }
        #expect(leftovers1.isEmpty, "terminate flush must delete retired folder synchronously while async delete is held, found: \(leftovers1)")
        #expect(heldAsyncRemovals.withLock { $0.isEmpty }, "synchronous quit path must delete directly instead of deferring to async hook")

        // 2. Now let clearAsync() rename to `drive-frames.retired-*` while async delete is still held back,
        //    then verify terminate flush sweeps the retired folder synchronously.
        release.signal()
        cache.drainClearQueueForTesting()
        let id2 = makeIdentity(path: "/v/quit-after-rename.mkv")
        #expect(cache.storeFrame(samplePicture(seed: 4, key: "q2"), for: id2, persistHistory: true))
        cache.flush()
        cache.clearAsync()
        cache.drainClearQueueForTesting()
        let retiredBeforeQuit = ((try? FileManager.default.contentsOfDirectory(atPath: parentPath)) ?? [])
            .filter { $0.hasPrefix(DriveFrameCache.folderName + ".retired-") }
        #expect(retiredBeforeQuit.count == 1, "async delete hook must hold the retired folder on disk before quit")
        #expect(heldAsyncRemovals.withLock { $0.count == 1 })

        DriveFrameCache.flushAllForTesting()
        let leftovers2 = ((try? FileManager.default.contentsOfDirectory(atPath: parentPath)) ?? [])
            .filter { $0.hasPrefix(DriveFrameCache.folderName) }
        #expect(leftovers2.isEmpty, "terminate flush must synchronously sweep previously retired folders while async delete is held, found: \(leftovers2)")
    }
}
