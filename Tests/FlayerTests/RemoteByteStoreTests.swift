import Foundation
import Testing
@testable import Flayer

@Suite struct RemoteByteStoreTests {
    private static let seed: UInt64 = 0x59B3_DE12

    @Test func identityIgnoresDeliverySignaturesAndKeepsVersionAndSelectors() throws {
        let first = try #require(URL(string: "https://fixture-user:fixture-password@MEDIA.example.test:443/v.mp4?v=12&X-Amz-Signature=fake-one#local"))
        let refreshed = try #require(URL(string: "https://media.example.test/v.mp4?v=12&sig=fake-two&exp=600"))
        let otherItem = try #require(URL(string: "https://media.example.test/v.mp4?v=13"))
        let validator = RemoteCacheIdentity.Validator.etag("\"fixture-v1\"")
        let direct = RemoteCacheIdentity.directURL(first, totalLength: 51, validator: validator)

        #expect(direct.isCacheable)
        #expect(direct == .directURL(refreshed, totalLength: 51, validator: validator, label: "Display label"))
        #expect(direct != .directURL(otherItem, totalLength: 51, validator: validator))
        #expect(direct != .directURL(first, totalLength: 52, validator: validator))
        #expect(direct != .directURL(first, totalLength: 51, validator: .etag("\"fixture-v2\"")))
        #expect(!RemoteCacheIdentity.directURL(first, totalLength: nil, validator: validator).isCacheable)
        #expect(!RemoteCacheIdentity.directURL(first, totalLength: 51, validator: nil).isCacheable)
        #expect(!RemoteCacheIdentity.directURL(first, totalLength: 51, validator: .etag("W/\"fixture-v1\"")).isCacheable)

        let web = RemoteCacheIdentity.webRendition(pageURL: first, formatID: "low", totalLength: 51, validator: validator)
        #expect(web != direct)
        #expect(web == .webRendition(pageURL: refreshed, formatID: "low", totalLength: 51, validator: validator))
        #expect(web != .webRendition(pageURL: first, formatID: "high", totalLength: 51, validator: validator))
        #expect(RemoteCacheIdentity.drive(id: "ab", path: "c", totalLength: 51, validator: validator)
                != .drive(id: "a", path: "bc", totalLength: 51, validator: validator))

        let modified = RemoteCacheIdentity.Validator.lastModified(Date(timeIntervalSince1970: 120.4))
        #expect(modified.matches(etag: nil, lastModified: Date(timeIntervalSince1970: 120)) == true)
        #expect(modified.matches(etag: nil, lastModified: Date(timeIntervalSince1970: 121)) == false)
        #expect(modified.matches(etag: "\"fixture-v1\"", lastModified: nil) == nil)
    }

    @Test func agyDisplaySnapshotDoesNotWaitForPublication() async throws {
        let folder = try scratch()
        defer { try? FileManager.default.removeItem(at: folder) }
        let gate = HeldWriteGate(offset: 0)
        defer { gate.release() }
        let store = RemoteByteStore(root: folder, capacity: 1024, blockSize: 16, minimumFreeSpace: 0,
            freeSpace: { _ in 2048 }, onWriteSync: { await gate.hold($0) })
        let id = fixture("display", length: 16), bytes = payload(16)
        #expect(store.displayRangesIfLoaded(for: id) == nil)
        let lease = await store.pin(id)
        let writing = Task { await store.write(bytes, at: 0, for: id, lease: lease) }
        let deadline = ContinuousClock.now.advanced(by: .seconds(3))
        while !gate.entered && .now < deadline { try await Task.sleep(for: .milliseconds(2)) }
        try #require(gate.entered)
        #expect(store.displayRangesIfLoaded(for: id) == [])
        #expect(store.displayBytesIfLoaded(for: id) == 0)
        gate.release()
        try #require(await writing.value)
        #expect(store.displayRangesIfLoaded(for: id) == [0..<16])
        #expect(store.displayBytesIfLoaded(for: id) == 16)
        await store.remove(id)
        #expect(store.displayRangesIfLoaded(for: id) == [])
    }

    @Test func agyTransientCacheReadDoesNotDiscardOrReviveBytes() async throws {
        let folder = try scratch()
        defer { try? FileManager.default.removeItem(at: folder) }
        let gate = HeldWriteGate(offset: 0)
        defer { gate.release() }
        actor Attempts { var value = 0; func next() -> Int { value += 1; return value } }
        let tries = Attempts(), bytes = payload(16)
        let store = RemoteByteStore(root: folder, capacity: 1024, blockSize: 16, minimumFreeSpace: 0,
            freeSpace: { _ in 2048 }, diskRead: { _,_,_,_ in
                switch await tries.next() {
                case 1: return .unavailable
                case 2: return .bytes(bytes)
                default: await gate.hold(0); return .bytes(bytes)
                }
            })
        let id = fixture("read-transient", length: 16)
        try #require(await store.write(bytes, at: 0, for: id))
        #expect(await store.read(0..<16, for: id).isEmpty)
        #expect(await store.bytesPresent(for: id) == 16)
        #expect(await store.read(0..<16, for: id) == bytes)
        let read = Task { await store.read(0..<16, for: id) }
        let deadline = ContinuousClock.now.advanced(by: .seconds(3))
        while !gate.entered && .now < deadline { try await Task.sleep(for: .milliseconds(2)) }
        try #require(gate.entered)
        await store.remove(id)
        gate.release()
        #expect(await read.value.isEmpty)
        #expect(await store.bytesPresent(for: id) == 0)
    }

    @Test func agyColdIndexWithoutReadPermissionSurvivesAndRetries() async throws {
        let folder = try scratch()
        defer { try? FileManager.default.removeItem(at: folder) }
        let id = fixture("cold-unreadable-index", length: 16), data = payload(16)
        let original = cache(folder)
        try #require(await original.write(data, at: 0, for: id))
        let index = folder.appendingPathComponent(id.key).appendingPathComponent("index.json")
        try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: index.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: index.path) }
        try #require(!FileManager.default.isReadableFile(atPath: index.path), "Run as a non-root macOS account")
        let fresh = cache(folder)
        #expect(await fresh.read(0..<16, for: id).isEmpty)
        try #require(FileManager.default.fileExists(atPath: index.path), "Unavailability must not erase otherwise-valid bytes")
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: index.path)
        #expect(await fresh.read(0..<16, for: id) == data)
        #expect(await fresh.bytesPresent(for: id) == 16)
    }

    @Test func sparseBlocksSurviveReopenWithExactPrefixesAndShortFinalBlock() async throws {
        let folder = try scratch()
        defer { try? FileManager.default.removeItem(at: folder) }
        let url = try #require(URL(string: "https://media.example.test/clip.mp4?token=fixture-signature"))
        let identity = RemoteCacheIdentity.directURL(url, totalLength: 51, validator: .etag("\"fixture-validator\""), label: "Local label")
        let bytes = payload(51)
        let store = cache(folder)
        #expect(await store.write(bytes.subdata(in: 32..<48), at: 32, for: identity, contentType: "video/mp4"))
        #expect(await store.write(bytes.subdata(in: 0..<16), at: 0, for: identity))
        #expect(await store.write(bytes.subdata(in: 48..<51), at: 48, for: identity))
        #expect(await store.write(bytes.subdata(in: 16..<31), at: 16, for: identity) == false)
        #expect(await store.coveredRanges(for: identity) == [0..<16, 32..<51])

        let reopened = cache(folder)
        #expect(await reopened.usage() == 35)
        #expect(await reopened.bytesPresent(for: identity) == 35)
        #expect(await reopened.contentType(for: identity) == "video/mp4")
        #expect(await reopened.read(5..<51, for: identity) == bytes.subdata(in: 5..<16))
        #expect(await reopened.read(16..<49, for: identity) == Data())
        #expect(await reopened.read(34..<80, for: identity) == bytes.subdata(in: 34..<51))
        #expect(await reopened.read(51..<52, for: identity) == Data())

        let names = try FileManager.default.contentsOfDirectory(atPath: folder.path)
        #expect(names == [identity.key])
        #expect(identity.key.count == 64)
        let entry = folder.appendingPathComponent(identity.key)
        let files = try FileManager.default.contentsOfDirectory(atPath: entry.path).sorted()
        #expect(files == ["data", "index.json"])
        let indexURL = entry.appendingPathComponent("index.json")
        let index = try String(contentsOf: indexURL, encoding: .utf8)
        #expect(index.contains("Local label"))
        for text in ["https:", "media.example.test", "clip.mp4", "fixture-signature", "fixture-validator", "video/mp4"] {
            #expect(!index.contains(text))
            #expect(!names.joined().contains(text))
        }
        #expect(try filePermission(entry) == 0o700)
        #expect(try filePermission(entry.appendingPathComponent("data")) == 0o600)
        #expect(try filePermission(indexURL) == 0o600)
    }

    @Test(arguments: [UInt64(0x159B), 0xC032, 0xAB11])
    func cachedPrefixMatchesUncachedReferenceWithScriptedHoles(fixedSeed: UInt64) async throws {
        let seed = ProcessInfo.processInfo.environment["FLAYER_REMOTE_CACHE_TEST_SEED"].flatMap(UInt64.init) ?? fixedSeed
        var random = Generator(state: seed)
        let folder = try scratch()
        defer { try? FileManager.default.removeItem(at: folder) }
        let bytes = payload(103, seed: seed)
        let identity = fixture("holes", length: bytes.count)
        let store = cache(folder)
        let lease = await store.pin(identity)
        var present = Array(repeating: false, count: bytes.count)

        for start in stride(from: 0, to: bytes.count, by: 16) where random.next().isMultiple(of: 3) {
            let end = min(start + 16, bytes.count)
            #expect(await store.write(bytes.subdata(in: start..<end), at: Int64(start), for: identity, lease: lease), "seed \(seed), block \(start)")
            for offset in start..<end { present[offset] = true }
        }
        for start in 0..<bytes.count {
            let end = start + Int(random.next() % UInt64(bytes.count - start + 1))
            let firstHole = (start..<end).first { !present[$0] } ?? end
            let cached = await store.read(Int64(start)..<Int64(end), for: identity, lease: lease)
            #expect(cached == bytes.subdata(in: start..<firstHole), "seed \(seed), range \(start)..<\(end)")
        }
        await store.unpin(lease)
        #expect(await store.bytesPresent(for: identity) == Int64(present.filter { $0 }.count), "seed \(seed)")
    }

    @Test func unindexedWritesStayMissingAndTruncationDiscardsTheEntireEntry() async throws {
        let folder = try scratch()
        defer { try? FileManager.default.removeItem(at: folder) }
        let identity = fixture("crash", length: 48)
        let bytes = payload(48)
        let first = cache(folder)
        #expect(await first.write(bytes.subdata(in: 0..<16), at: 0, for: identity))
        let entry = folder.appendingPathComponent(identity.key)
        let dataURL = entry.appendingPathComponent("data")
        let file = try FileHandle(forWritingTo: dataURL)
        try file.seek(toOffset: 16)
        try file.write(contentsOf: bytes.subdata(in: 16..<32))
        try file.synchronize()
        try file.close()

        let afterWrite = cache(folder)
        #expect(await afterWrite.read(0..<32, for: identity) == bytes.subdata(in: 0..<16))
        #expect(await afterWrite.read(16..<32, for: identity) == Data())
        #expect(await afterWrite.bytesPresent(for: identity) == 16)

        let truncated = try FileHandle(forWritingTo: dataURL)
        try truncated.truncate(atOffset: 31)
        try truncated.close()
        let afterTruncate = cache(folder)
        // Load alone discards the entry; no read has run yet.
        #expect(await afterTruncate.usage() == 0)
        #expect(await afterTruncate.coveredRanges(for: identity).isEmpty)
        #expect(!FileManager.default.fileExists(atPath: entry.path))
        #expect(await afterTruncate.read(0..<16, for: identity) == Data())
        #expect(await afterTruncate.usage() == 0)
        #expect(!FileManager.default.fileExists(atPath: entry.path))
    }

    @Test func changedValidatorDropsOldBytesAndRejectsStaleWrites() async throws {
        let folder = try scratch()
        defer { try? FileManager.default.removeItem(at: folder) }
        let firstVersion = fixture("unchanged-path", length: 32)
        let changedVersion = fixture("unchanged-path", length: 32, version: "next")
        let bytes = payload(32)
        let changedBytes = payload(32, seed: Self.seed + 1)
        let store = cache(folder)
        let stale = await store.pin(firstVersion)
        #expect(await store.write(bytes.subdata(in: 0..<16), at: 0, for: firstVersion, lease: stale))
        #expect(await store.read(0..<16, for: firstVersion, lease: stale) == bytes.subdata(in: 0..<16))
        let current = await store.pin(changedVersion)
        #expect(await store.usage() == 0)
        #expect(await store.read(0..<16, for: firstVersion, lease: stale) == Data())
        #expect(await store.write(bytes.subdata(in: 16..<32), at: 16, for: firstVersion, lease: stale) == false)
        #expect(await store.write(changedBytes.subdata(in: 0..<16), at: 0, for: changedVersion, lease: current))
        #expect(await store.read(0..<32, for: changedVersion, lease: current) == changedBytes.subdata(in: 0..<16))
        await store.unpin(stale)
        await store.unpin(current)
        #expect(try FileManager.default.contentsOfDirectory(atPath: folder.path) == [changedVersion.key])
    }

    @Test func lruKeepsPinnedReadsAndLargeFilesFillOnlyAvailableSpace() async throws {
        let folder = try scratch()
        defer { try? FileManager.default.removeItem(at: folder) }
        let clock = Clock()
        let store = cache(folder, capacity: 48, now: { clock.now() })
        let a = fixture("a", length: 16)
        let b = fixture("b", length: 16)
        let c = fixture("c", length: 16)
        let big = fixture("big", length: 85)
        let bytes = payload(85)
        let block = bytes.subdata(in: 0..<16)
        for identity in [a, b, c] {
            clock.advance()
            #expect(await store.write(block, at: 0, for: identity))
        }
        clock.advance()
        #expect(await store.read(0..<16, for: a) == block)
        let pin = await store.pin(b)
        let bigPin = await store.pin(big)
        clock.advance()
        #expect(await store.write(block, at: 0, for: big, lease: bigPin))
        #expect(await store.read(0..<16, for: c) == Data())
        #expect(await store.read(0..<16, for: a) == block)
        clock.advance()
        #expect(await store.write(bytes.subdata(in: 16..<32), at: 16, for: big, lease: bigPin))
        #expect(await store.read(0..<16, for: a) == Data())
        #expect(await store.write(bytes.subdata(in: 32..<48), at: 32, for: big, lease: bigPin) == false)
        #expect(await store.read(0..<16, for: b, lease: pin) == block)
        #expect(await store.read(0..<85, for: big, lease: bigPin) == bytes.subdata(in: 0..<32))
        #expect(await store.usage() == 48)
        await store.unpin(pin)
        #expect(await store.write(bytes.subdata(in: 32..<48), at: 32, for: big, lease: bigPin))
        #expect(await store.read(0..<16, for: b) == Data())
        #expect(await store.read(0..<85, for: big, lease: bigPin) == bytes.subdata(in: 0..<48))
        await store.unpin(bigPin)
    }

    @Test func lowDiskAndZeroCapacityLeaveTheCacheFolderEmpty() async throws {
        let folder = try scratch()
        defer { try? FileManager.default.removeItem(at: folder) }
        let identity = fixture("no-space", length: 16)
        let bytes = payload(16)
        let zero = cache(folder, capacity: 0)
        #expect(await zero.write(bytes, at: 0, for: identity) == false)
        #expect(await zero.read(0..<16, for: identity) == Data())
        #expect(await zero.usage() == 0)
        let low = RemoteByteStore(root: folder, blockSize: 16, minimumFreeSpace: 100,
                                  now: { Date(timeIntervalSince1970: 1) }, freeSpace: { _ in 115 })
        #expect(await low.write(bytes, at: 0, for: identity) == false)
        #expect(await low.read(0..<16, for: identity) == Data())
        #expect(await low.usage() == 0)
        #expect(try FileManager.default.contentsOfDirectory(atPath: folder.path).isEmpty)
    }

    @Test func disableRetainsBytesAndExplicitRemovalInvalidatesLeases() async throws {
        let folder = try scratch()
        defer { try? FileManager.default.removeItem(at: folder) }
        let a = fixture("first", length: 16)
        let b = fixture("second", length: 16)
        let bytes = payload(16)
        let store = cache(folder)
        let first = await store.pin(a)
        let second = await store.pin(b)
        #expect(await store.write(bytes, at: 0, for: a, lease: first))
        #expect(await store.write(bytes, at: 0, for: b, lease: second))
        await store.configure(enabled: false, capacity: 32)
        #expect(await store.usage() == 32)
        #expect(await store.read(0..<16, for: a, lease: first) == Data())
        #expect(await store.write(bytes, at: 0, for: a, lease: first) == false)
        await store.configure(enabled: true, capacity: 32)
        #expect(await store.read(0..<16, for: a, lease: first) == bytes)
        await store.remove(a)
        #expect(await store.read(0..<16, for: b, lease: second) == bytes)
        #expect(await store.write(bytes, at: 0, for: a, lease: first) == false)
        await store.clear()
        #expect(await store.write(bytes, at: 0, for: b, lease: second) == false)
        #expect(await store.read(0..<16, for: b, lease: second) == Data())
        #expect(await store.usage() == 0)
        #expect(try FileManager.default.contentsOfDirectory(atPath: folder.path).isEmpty)
    }

    @Test func readingThroughAPinnedLeaseWithHistoryOffDoesNotRewriteTheIndex() async throws {
        let folder = try scratch()
        defer { try? FileManager.default.removeItem(at: folder) }
        let identity = fixture("history-off", length: 16)
        let bytes = payload(16)
        let clock = CacheIndexTestClock()
        let store = cache(folder, now: { clock.next() })
        try #require(await store.write(bytes, at: 0, for: identity))
        let before = try CacheIndexSnapshot(root: folder, identity: identity)

        let lease = await store.pin(identity)
        let previousTouch = await store.pin(identity)
        #expect(await store.read(0..<16, for: identity, lease: previousTouch) == bytes)
        await store.setWritable(false)
        #expect(await store.read(0..<16, for: identity, lease: lease) == bytes)
        await store.unpin(lease)
        let whileOff = try CacheIndexSnapshot(root: folder, identity: identity)
        #expect(whileOff.bytes == before.bytes)
        #expect(whileOff.inode == before.inode)

        // A touch queued before the switch must not survive re-enabling persistence.
        await store.setWritable(true)
        await store.unpin(previousTouch)
        let after = try CacheIndexSnapshot(root: folder, identity: identity)
        #expect(after.bytes == before.bytes)
        #expect(after.inode == before.inode)
    }

    @Test func aWholeResponseStageIsInvisibleUntilCommitAndAbortedStagesAreRemoved() async throws {
        let folder = try scratch()
        defer { try? FileManager.default.removeItem(at: folder) }
        let identity = fixture("whole-response", length: 27)
        let bytes = payload(27)
        let store = cache(folder)
        let interrupted = await store.pin(identity)
        #expect(await store.write(bytes.subdata(in: 0..<16), at: 0, for: identity, lease: interrupted, staging: true))
        #expect(await store.read(0..<16, for: identity, lease: interrupted) == Data())
        #expect(await store.coveredRanges(for: identity).isEmpty)
        #expect(await store.usage() == 16)
        #expect(await store.commit(interrupted) == false)
        await store.unpin(interrupted)
        #expect(await store.usage() == 0)
        #expect(try FileManager.default.contentsOfDirectory(atPath: folder.path).isEmpty)

        let complete = await store.pin(identity)
        #expect(await store.write(bytes.subdata(in: 0..<16), at: 0, for: identity, lease: complete, staging: true))
        #expect(await store.write(bytes.subdata(in: 16..<27), at: 16, for: identity, lease: complete, staging: true))
        #expect(await store.read(0..<27, for: identity, lease: complete) == Data())
        #expect(await store.commit(complete))
        await store.unpin(complete)
        let reopened = cache(folder)
        #expect(await reopened.read(0..<27, for: identity) == bytes)
        #expect(await reopened.coveredRanges(for: identity) == [0..<27])
    }

    @Test func hasBlockAndPresentStretchQuerySparseMultiWordBitmapsWithoutMutatingIndex() async throws {
        let folder = try scratch()
        defer { try? FileManager.default.removeItem(at: folder) }
        // 131 blocks of 16 bytes + 5-byte tail = 2101 bytes (spans 3 bitmap words: 0, 1, 2).
        let total = 131 * 16 + 5
        let bytes = payload(total)
        let identity = fixture("stretches", length: total)
        let clock = CacheIndexTestClock()
        let store = cache(folder, capacity: 64 * 1024, now: { clock.next() })
        let lease = await store.pin(identity)

        // Write sparse stretches across word boundaries:
        // blocks 0..1 (0..<32), block 5 (80..<96), blocks 63..65 (1008..<1056, crosses word 0->1),
        // blocks 130..131 (2080..<2101, crosses word 2 and includes short tail).
        for block in [0, 1, 5, 63, 64, 65, 130, 131] {
            let start = block * 16
            let end = min(start + 16, total)
            #expect(await store.write(bytes.subdata(in: start..<end), at: Int64(start), for: identity, lease: lease))
        }
        let snapshotBefore = try CacheIndexSnapshot(root: folder, identity: identity)

        #expect(await store.hasBlock(at: 0, for: identity, lease: lease) == true)
        #expect(await store.hasBlock(at: 31, for: identity, lease: lease) == true)
        #expect(await store.hasBlock(at: 32, for: identity, lease: lease) == false)
        #expect(await store.hasBlock(at: 1008, for: identity, lease: lease) == true)
        #expect(await store.hasBlock(at: 1024, for: identity, lease: lease) == true)
        #expect(await store.hasBlock(at: 2100, for: identity, lease: lease) == true)
        #expect(await store.hasBlock(at: 2101, for: identity, lease: lease) == false)
        #expect(await store.hasBlock(at: -1, for: identity, lease: lease) == false)

        // Inside a stretch returns that full stretch starting at its containing block.
        #expect(await store.presentStretch(atOrAfter: 0, for: identity, lease: lease) == 0..<32)
        #expect(await store.presentStretch(atOrAfter: 17, for: identity, lease: lease) == 16..<32)
        // Inside a hole returns the next present stretch.
        #expect(await store.presentStretch(atOrAfter: 32, for: identity, lease: lease) == 80..<96)
        #expect(await store.presentStretch(atOrAfter: 96, for: identity, lease: lease) == 1008..<1056)
        // Word-boundary crossing stretch (block 63 -> 64 -> 65).
        #expect(await store.presentStretch(atOrAfter: 1008, for: identity, lease: lease) == 1008..<1056)
        #expect(await store.presentStretch(atOrAfter: 1025, for: identity, lease: lease) == 1024..<1056)
        // Hole to final stretch with short tail block.
        #expect(await store.presentStretch(atOrAfter: 1056, for: identity, lease: lease) == 2080..<Int64(total))
        #expect(await store.presentStretch(atOrAfter: 2096, for: identity, lease: lease) == 2096..<Int64(total))
        // Past EOF returns nil.
        #expect(await store.presentStretch(atOrAfter: Int64(total), for: identity, lease: lease) == nil)

        // Read-only queries must not touch index.json even after unpinning.
        await store.unpin(lease)
        let snapshotAfter = try CacheIndexSnapshot(root: folder, identity: identity)
        #expect(snapshotAfter.bytes == snapshotBefore.bytes)
        #expect(snapshotAfter.inode == snapshotBefore.inode)

        // Staged (uncommitted) entries are invisible to read-only queries.
        let stagedIdentity = fixture("staged-stretch", length: 32)
        let stagedLease = await store.pin(stagedIdentity)
        #expect(await store.write(bytes.subdata(in: 0..<16), at: 0, for: stagedIdentity, lease: stagedLease, staging: true))
        #expect(await store.hasBlock(at: 0, for: stagedIdentity, lease: stagedLease) == false)
        #expect(await store.presentStretch(atOrAfter: 0, for: stagedIdentity, lease: stagedLease) == nil)
        await store.unpin(stagedLease)
    }

    /// core:F1 - the off-actor index write has its own temporary name, so save() on the actor
    /// (unpin / a read with no lease) cannot remove or rename the file a write is committing.
    @Test func offActorIndexWriteSurvivesAnActorSaveMadeWhileTheWriteIsHeld() async throws {
        let folder = try scratch()
        defer { try? FileManager.default.removeItem(at: folder) }
        let identity = fixture("two-writers", length: 48)
        let bytes = payload(48)
        let gate = HeldWriteGate(offset: 16)
        defer { gate.release() }
        let store = RemoteByteStore(root: folder, capacity: 1024, blockSize: 16, minimumFreeSpace: 0,
                                    now: { Date(timeIntervalSince1970: 1) }, freeSpace: { _ in 4096 },
                                    onWriteSync: { offset in await gate.hold(offset) })
        try #require(await store.write(bytes.subdata(in: 0..<16), at: 0, for: identity))

        // Block 1 is held after its data and temporary index are on disk, before the commit rename.
        let held = Task { await store.write(bytes.subdata(in: 16..<32), at: 16, for: identity) }
        let deadline = Date().addingTimeInterval(10)
        while !gate.entered, Date() < deadline { try await Task.sleep(nanoseconds: 5_000_000) }
        try #require(gate.entered, "the write never reached the sync hook")

        // Meanwhile the actor saves the index twice: a lease-less read and an unpin with a pending touch.
        #expect(await store.read(0..<16, for: identity) == bytes.subdata(in: 0..<16))
        let lease = await store.pin(identity)
        #expect(await store.read(0..<16, for: identity, lease: lease) == bytes.subdata(in: 0..<16))
        await store.unpin(lease)

        gate.release()
        #expect(await held.value == true)
        #expect(store.hasBlockIfLoaded(at: 16, for: identity) == true)
        #expect(await store.read(0..<32, for: identity) == bytes.subdata(in: 0..<32))

        let entry = folder.appendingPathComponent(identity.key, isDirectory: true)
        #expect(try FileManager.default.contentsOfDirectory(atPath: entry.path).sorted() == ["data", "index.json"])
        let reopened = cache(folder)
        #expect(await reopened.coveredRanges(for: identity) == [0..<32])
    }

    @Test func loadDeletesLeftoverTemporaryIndexFilesOfAbandonedWrites() async throws {
        let folder = try scratch()
        defer { try? FileManager.default.removeItem(at: folder) }
        let identity = fixture("leftovers", length: 32)
        let bytes = payload(32)
        try #require(await cache(folder).write(bytes.subdata(in: 0..<16), at: 0, for: identity))
        let entry = folder.appendingPathComponent(identity.key, isDirectory: true)
        for name in ["index.pending", "index.pending.4E5A0C2B-0000-4000-8000-000000000001"] {
            try Data("torn".utf8).write(to: entry.appendingPathComponent(name))
        }

        let reopened = cache(folder)
        #expect(await reopened.coveredRanges(for: identity) == [0..<16])
        #expect(try FileManager.default.contentsOfDirectory(atPath: entry.path).sorted() == ["data", "index.json"])
    }

    /// timers:S-3 (store half of core:S2): while the store actor is busy inside an actor-isolated query, the lock-protected
    /// snapshot (`*IfLoaded`) still answers, so delivery never queues behind the actor once the snapshot is loaded.
    @Test func snapshotQueriesAnswerWhileTheStoreActorIsBusy() async throws {
        let folder = try scratch()
        defer { try? FileManager.default.removeItem(at: folder) }
        let identity = fixture("busy-actor", length: 48)
        let bytes = payload(48)
        let entered = DispatchSemaphore(value: 0)
        let release = DispatchSemaphore(value: 0)
        defer { release.signal() }
        let store = RemoteByteStore(root: folder, capacity: 1024, blockSize: 16, minimumFreeSpace: 0,
                                    now: { Date(timeIntervalSince1970: 1) }, freeSpace: { _ in 4096 },
                                    onActorQuery: { name in
                                        guard name == "hasBlock" else { return }
                                        entered.signal()
                                        release.wait()   // blocks the store actor's executor synchronously
                                    })
        let lease = await store.pin(identity)
        try #require(await store.write(bytes.subdata(in: 16..<32), at: 16, for: identity, lease: lease, contentType: "video/mp4"))

        let busy = Task { await store.hasBlock(at: 16, for: identity, lease: lease) }
        let reached = await Task.detached { entered.wait(timeout: .now() + 10) == .success }.value
        try #require(reached, "the actor-isolated query was never reached")

        // The actor is blocked now: these three answer from the snapshot without it.
        #expect(store.hasBlockIfLoaded(at: 16, for: identity, lease: lease) == true)
        #expect(store.hasBlockIfLoaded(at: 0, for: identity, lease: lease) == false)
        #expect(store.presentStretchIfLoaded(atOrAfter: 0, for: identity, lease: lease) == .present(16..<32))
        #expect(store.contentTypeIfLoaded(for: identity) == .some("video/mp4"))

        release.signal()
        #expect(await busy.value == true)
    }

    @Test func coreIOHistoryBarrierDrainsApprovedBytesAndRejectsLaterPhysicalWrites() async throws {
        let dir = try scratch(); defer { try? FileManager.default.removeItem(at: dir) }
        let id = fixture("barrier", length: 48), bytes = payload(48), gate = HeldWriteGate(offset: 16)
        defer { gate.release() }
        let store = RemoteByteStore(root: dir, capacity: 1024, blockSize: 16, minimumFreeSpace: 0,
            freeSpace: { _ in 2048 }, onWriteSync: { await gate.hold($0) })
        try #require(await store.write(bytes.subdata(in: 0..<16), at: 0, for: id))
        let writing = Task { await store.write(bytes.subdata(in: 16..<32), at: 16, for: id) }
        for _ in 0..<3_000 {
            if gate.entered { break }
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
        try #require(gate.entered)
        let done = GateFlag()
        let closing = Task { await store.setWritable(false); await done.mark() }
        // Check actor-visible admission, not a sleep or scheduling assumption.
        for _ in 0..<3_000 {
            if await !store.acceptingWritesForTesting { break }
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
        #expect(await !store.acceptingWritesForTesting)
        #expect(await !done.value)
        #expect(await !store.write(bytes.subdata(in: 32..<48), at: 32, for: id))
        gate.release()
        #expect(await writing.value)
        await closing.value
        let physical = try Data(contentsOf: dir.appendingPathComponent(id.key).appendingPathComponent("data"))
        #expect(physical == bytes.subdata(in: 0..<32) + Data(repeating: 0, count: 16))
        let reopened = cache(dir)
        #expect(await reopened.coveredRanges(for: id) == [0..<32])
    }
    @Test func coreIOAbortedUnpublishedBlockDoesNotRemainInAnExistingSparseFile() async throws {
        let dir = try scratch(); defer { try? FileManager.default.removeItem(at: dir) }
        let id = fixture("aborted-hole", length: 48), bytes = payload(48), gate = HeldWriteGate(offset: 16)
        defer { gate.release() }
        let store = RemoteByteStore(root: dir, capacity: 1024, blockSize: 16, minimumFreeSpace: 0,
            freeSpace: { _ in 2048 }, onWriteSync: { await gate.hold($0) })
        let lease = await store.pin(id)
        try #require(await store.write(bytes.subdata(in: 0..<16), at: 0, for: id, lease: lease))
        let w = Task { await store.write(bytes.subdata(in: 16..<32), at: 16, for: id, lease: lease) }
        for _ in 0..<3_000 {
            if gate.entered { break }
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
        try #require(gate.entered)
        await store.unpin(lease)
        gate.release()
        #expect(await !w.value)
        let physical = try Data(contentsOf: dir.appendingPathComponent(id.key).appendingPathComponent("data"))
        #expect(physical == bytes.subdata(in: 0..<16) + Data(repeating: 0, count: 32))
        let reopened = cache(dir)
        #expect(await reopened.coveredRanges(for: id) == [0..<16])
    }

    @Test func coreIOCachedFrameRequiresCurrentValidatorWithoutAnyTransport() async throws {
        let root = try scratch(); defer { try? FileManager.default.removeItem(at: root) }
        let url = URL(string: "https://fixture.invalid/dav/movie.mkv")!
        let stamp = Date(timeIntervalSince1970: 1000)
        let v = try #require(RemoteCacheRouting.driveIdentity(driveID: "fixture", stable: url,
              version: RemoteDriveVersion(size: 16, etag: "\"A\"", modified: stamp)))
        let seed = cache(root)
        try #require(await seed.write(payload(16), at: 0, for: v))
        let reader = RemoteMediaCache(root: root, capacity: 1024, blockSize: 16, minimumFreeSpace: 0,
            freeSpace: { _ in 2048 }, transport: RemoteCacheHTTPTransport { _ in
                Issue.record("cache-only lookup unexpectedly opened transport"); throw URLError(.unsupportedURL)
            })
        #expect(await reader.cachedDriveIdentity(driveID: "fixture", stable: url, size: 16, modified: stamp, etag: "\"A\"") == v)
        #expect(await reader.cachedDriveIdentity(driveID: "fixture", stable: url, size: 16, modified: stamp, etag: "\"B\"") == nil)
        #expect(await reader.cachedDriveIdentity(driveID: "fixture", stable: url, size: 16, modified: nil) == nil)
    }

    private actor GateFlag { var value = false; func mark() { value = true } }

    /// Holds the `onWriteSync` call of one block offset until released.
    private final class HeldWriteGate: @unchecked Sendable {
        private let offset: Int64
        private let lock = NSLock()
        private var isEntered = false
        private var isOpen = false
        private var waiter: CheckedContinuation<Void, Never>?
        init(offset: Int64) { self.offset = offset }
        var entered: Bool { lock.withLock { isEntered } }
        func hold(_ at: Int64) async {
            guard at == offset else { return }
            await withCheckedContinuation { continuation in
                let proceed = lock.withLock { () -> Bool in
                    isEntered = true
                    if isOpen { return true }
                    waiter = continuation
                    return false
                }
                if proceed { continuation.resume() }
            }
        }
        func release() {
            let pending = lock.withLock { () -> CheckedContinuation<Void, Never>? in
                isOpen = true
                defer { waiter = nil }
                return waiter
            }
            pending?.resume()
        }
    }

    private func cache(_ root: URL, capacity: Int64 = 1024,
                       now: @escaping @Sendable () -> Date = { Date(timeIntervalSince1970: 1) }) -> RemoteByteStore {
        RemoteByteStore(root: root, capacity: capacity, blockSize: 16, minimumFreeSpace: 0, now: now, freeSpace: { _ in 4096 })
    }

    private func fixture(_ path: String, length: Int, version: String = "initial") -> RemoteCacheIdentity {
        .drive(id: "fixture-drive", path: path, totalLength: Int64(length), validator: .etag("\"\(version)\""))
    }

    private func scratch() throws -> URL {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        return root
    }

    private func filePermission(_ url: URL) throws -> Int? {
        let attrs = try FileManager.default.attributesOfItem(atPath: url.path)
        return (attrs[.posixPermissions] as? NSNumber)?.intValue
    }

    private func payload(_ length: Int, seed: UInt64 = Self.seed) -> Data {
        var generator = Generator(state: seed)
        return Data((0..<length).map { _ in UInt8(truncatingIfNeeded: generator.next() >> 32) })
    }

    private struct Generator {
        var state: UInt64
        mutating func next() -> UInt64 {
            state = state &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
            return state
        }
    }

    private final class Clock: @unchecked Sendable {
        private let lock = NSLock()
        private var seconds: TimeInterval = 1

        func now() -> Date { lock.withLock { Date(timeIntervalSince1970: seconds) } }
        func advance() { lock.withLock { seconds += 1 } }
    }
}

struct CacheIndexSnapshot {
    let bytes: Data
    let inode: UInt64

    init(root: URL, identity: RemoteCacheIdentity) throws {
        let index = root.appendingPathComponent(identity.key, isDirectory: true).appendingPathComponent("index.json")
        bytes = try Data(contentsOf: index)
        let attributes = try FileManager.default.attributesOfItem(atPath: index.path)
        inode = try #require((attributes[.systemFileNumber] as? NSNumber)?.uint64Value)
    }
}

final class CacheIndexTestClock: @unchecked Sendable {
    private let lock = NSLock()
    private var tick: TimeInterval = 1_900_000_000

    func next() -> Date {
        lock.withLock {
            tick += 1
            return Date(timeIntervalSince1970: tick)
        }
    }
}
