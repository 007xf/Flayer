import Darwin
import Foundation
import os

/// Owns a cache root. Use a single store for concurrent access to a given root.
actor RemoteByteStore {
    static let defaultCapacity: Int64 = 8 * 1024 * 1024 * 1024
    /// Only a full 1 MiB block (or the shorter final block) is committed.
    static let defaultBlockSize: Int64 = 1024 * 1024
    static let defaultMinimumFreeSpace: Int64 = 2 * 1024 * 1024 * 1024
    static var defaultRoot: URL { FlayerStorageLocations.caches.appendingPathComponent("RemoteBytes", isDirectory: true) }

    struct Lease: Sendable, Equatable {
        fileprivate let id = UUID()
        fileprivate let key: String
        fileprivate let sourceKey: String
    }

    private struct Index: Codable {
        var version = 1
        let key: String
        let sourceKey: String
        let validator: String
        let totalLength: Int64
        let blockSize: Int64
        let label: String?
        var lastUse: Date
        var bytesPresent: Int64 = 0
        // Sparse bitmap, keyed by word offset. Very large logical files use space
        // proportional to cached blocks, even when the first read is at the tail.
        var blocks: [Int64: UInt64] = [:]
        var mediaType: UInt8?
        /// Optional for backward compatibility with older `index.json` files: true when keyed by ETag.
        var isETagValidator: Bool? = nil

        func hasBlock(_ block: Int64) -> Bool {
            (blocks[block / 64, default: 0] & (1 << (block % 64))) != 0
        }

        mutating func markBlock(_ block: Int64) {
            blocks[block / 64, default: 0] |= 1 << (block % 64)
        }

        var contentType: String? {
            guard let mediaType, RemoteByteStore.mediaTypes.indices.contains(Int(mediaType)) else { return nil }
            return RemoteByteStore.mediaTypes[Int(mediaType)]
        }

        func coveredRanges() -> [Range<Int64>]? {
            RemoteByteStore.coveredRanges(blocks: blocks, totalLength: totalLength, blockSize: blockSize)
        }
    }

    private nonisolated static func coveredRanges(blocks: [Int64: UInt64], totalLength: Int64, blockSize: Int64) -> [Range<Int64>]? {
        guard totalLength > 0, blockSize > 0 else { return nil }
        let finalBlock = (totalLength - 1) / blockSize
        var ranges: [Range<Int64>] = []
        for word in blocks.keys.sorted() {
            guard word >= 0, word <= finalBlock / 64, var bits = blocks[word], bits != 0 else { return nil }
            let base = word * 64
            // Validate the highest bit once; all other block/byte arithmetic now fits.
            guard base + Int64(63 - bits.leadingZeroBitCount) <= finalBlock else { return nil }
            @inline(__always) func upperBound(_ last: Int64) -> Int64 {
                last == finalBlock ? totalLength : (last + 1) * blockSize
            }

            // Only a run starting at bit zero can ever join the previous word.
            if bits & 1 != 0, let previous = ranges.last, previous.upperBound == base * blockSize {
                let width = (~bits).trailingZeroBitCount
                ranges[ranges.count - 1] = previous.lowerBound..<upperBound(base + Int64(width - 1))
                bits &= UInt64.max << width // Swift's nonmasking shift by 64 yields zero.
            }

            var starts = bits & ~(bits << 1)
            if starts == bits { // Isolated blocks: avoid pairing identical start and end bits.
                while bits != 0 {
                    let block = base + Int64(bits.trailingZeroBitCount)
                    ranges.append(block * blockSize..<upperBound(block))
                    bits &= bits - 1
                }
            } else {
                var ends = bits & ~(bits >> 1)
                while starts != 0 {
                    let first = base + Int64(starts.trailingZeroBitCount)
                    let last = base + Int64(ends.trailingZeroBitCount)
                    ranges.append(first * blockSize..<upperBound(last))
                    starts &= starts - 1
                    ends &= ends - 1
                }
            }
        }
        return ranges
    }

    // Stable IDs on disk. Never serialize an arbitrary upstream header value.
    private static let mediaTypes = [
        "application/octet-stream", "video/mp4", "audio/mp4", "video/quicktime", "video/webm", "audio/webm",
        "video/x-matroska", "audio/x-matroska", "video/x-msvideo", "video/x-ms-wmv", "audio/x-ms-wma",
        "video/mpeg", "audio/mpeg", "video/mp2t", "audio/aac", "audio/flac", "audio/wav", "audio/x-wav",
        "audio/ogg", "video/ogg", "application/ogg", "video/x-flv", "video/3gpp", "audio/opus", "audio/x-m4a",
        "video/x-m4v", "audio/aiff", "audio/x-aiff", "audio/ac3", "audio/eac3"
    ]

    enum StretchLookup: Sendable, Equatable {
        case notLoaded
        case absent
        case present(Range<Int64>)
    }

    private struct EntrySnapshot: Sendable {
        let sourceKey: String
        let validator: String
        let totalLength: Int64
        let blocks: [Int64: UInt64]
        let contentType: String?
        let staged: Bool
        let bytesPresent: Int64
    }

    private struct ReadableSnapshot: Sendable {
        var enabled: Bool
        var capacity: Int64
        var loaded = false
        var entries: [String: EntrySnapshot] = [:]
        var activeLeases: [UUID: Lease] = [:]
    }

    private enum DiskFault: Error { case unavailable }

    nonisolated let blockSize: Int64
    private let root: URL
    private let minimumFreeSpace: Int64
    private let now: @Sendable () -> Date
    private let freeSpace: @Sendable (URL) -> Int64?
    private let diskRead: DiskReader?
    private let onWriteSync: (@Sendable (Int64) async -> Void)?
    /// Test hook: called synchronously on the store actor by each actor-isolated query (`contentType`, `hasBlock`,
    /// `presentStretch`), which the delivery path must not use once the snapshot is loaded (core:S2).
    private let onActorQuery: (@Sendable (String) -> Void)?
    private let fileManager = FileManager.default
    private let snapshot: OSAllocatedUnfairLock<ReadableSnapshot>
    private var enabled: Bool
    /// False while history recording is off: nothing new is written, existing entries stay readable.
    private var writable = true
    var acceptingWritesForTesting: Bool { writable }
    private var permissionGeneration: UInt64 = 0
    private var drainWaiters: [CheckedContinuation<Void, Never>] = []
    private var drainingWrites = false
    // Counts published and staged bytes. Sparse holes are never charged.
    private var storedBytes: Int64 = 0
    private var capacity: Int64
    private var loaded = false
    private var entries: [String: Index] = [:]
    private var leases: [UUID: Lease] = [:]
    private var stagingOwners: [String: Lease] = [:]
    private var pendingTouches: Set<String> = []
    private var writingKeys: Set<String> = []
    private var writeWaiters: [String: [CheckedContinuation<Void, Never>]] = [:]
    private var keyGenerations: [String: UInt64] = [:]

    init(root: URL = RemoteByteStore.defaultRoot, capacity: Int64 = RemoteByteStore.defaultCapacity,
         enabled: Bool = true,
         blockSize: Int64 = RemoteByteStore.defaultBlockSize, minimumFreeSpace: Int64 = RemoteByteStore.defaultMinimumFreeSpace,
         now: @escaping @Sendable () -> Date = { Date() },
         freeSpace: @escaping @Sendable (URL) -> Int64? = { RemoteByteStore.volumeFreeSpace(at: $0) },
         onWriteSync: (@Sendable (Int64) async -> Void)? = nil,
         onActorQuery: (@Sendable (String) -> Void)? = nil,
         diskRead: DiskReader? = nil) {
        let normalizedCapacity = max(0, capacity)
        self.root = root
        self.capacity = normalizedCapacity
        self.enabled = enabled
        self.blockSize = max(1, blockSize)
        self.minimumFreeSpace = max(0, minimumFreeSpace)
        self.now = now
        self.freeSpace = freeSpace
        self.onWriteSync = onWriteSync
        self.onActorQuery = onActorQuery
        self.diskRead = diskRead
        self.snapshot = OSAllocatedUnfairLock(initialState: ReadableSnapshot(enabled: enabled, capacity: normalizedCapacity))
    }

    func configure(enabled: Bool, capacity: Int64) {
        self.enabled = enabled
        self.capacity = max(0, capacity)
        if loaded { _ = trim() }
        publishSnapshot()
    }

    /// A disable is an asynchronous barrier: stop admission immediately and wait for writes whose
    /// data I/O was already authorized to publish (or fail) before confirming to the caller.
    /// A waiting caller or an unvalidated staged download must not be carried across this boundary.
    func setWritable(_ allowed: Bool) async {
        if !drainingWrites, writable == allowed { return }
        permissionGeneration &+= 1
        let request = permissionGeneration
        if !allowed {
            writable = false; drainingWrites = true; pendingTouches.removeAll()
        }
        if drainingWrites, !writingKeys.isEmpty {
            await withCheckedContinuation { drainWaiters.append($0) }
        }
        if drainingWrites {
            for key in Array(stagingOwners.keys) { discard(key) }
            drainingWrites = false
        }
        if request == permissionGeneration { writable = allowed }
    }

    @discardableResult
    func pin(_ identity: RemoteCacheIdentity) -> Lease {
        let lease = Lease(key: identity.key, sourceKey: identity.sourceKey)
        guard identity.isCacheable else { return lease }
        leases[lease.id] = lease
        if enabled, load() { retireOtherVersions(of: identity) }
        publishSnapshot()
        return lease
    }

    func unpin(_ lease: Lease) {
        guard leases.removeValue(forKey: lease.id) != nil else { return }
        if stagingOwners[lease.key] == lease {
            discard(lease.key)
        } else {
            flushTouch(lease.key)
        }
        if loaded { _ = trim() }
        publishSnapshot()
    }

    /// Reads the contiguous cached prefix of a bounded byte range. An empty result
    /// means the first byte is missing or the entry could not safely be read.
    func read(_ range: Range<Int64>, for identity: RemoteCacheIdentity, lease: Lease? = nil) async -> Data {
        guard range.lowerBound >= 0, !range.isEmpty, permits(lease, for: identity), let index = readable(identity),
              range.lowerBound < index.totalLength else { return Data() }
        let start = range.lowerBound, limit = min(range.upperBound, index.totalLength)
        var end = start
        while end < limit, index.hasBlock(end / blockSize) { end += min(blockSize - end % blockSize, limit - end) }
        guard end > start, let count = Int(exactly: end - start) else { return Data() }
        let generation = keyGenerations[identity.key, default: 0], expected = index.totalLength
        let file = dataURL(identity.key), read = diskRead
        let result = await Task.detached(priority: .userInitiated) {
            if let read { return await read(file, expected, start, count) }
            return Self.readDisk(file, expected, start, count)
        }.value
        // A purge/version change/unpin during disk I/O must not publish or resurrect retired bytes.
        guard !Task.isCancelled, keyGenerations[identity.key, default: 0] == generation,
              permits(lease, for: identity), var current = readable(identity) else { return Data() }
        switch result {
        case .invalid: discard(identity.key); return Data()
        case .unavailable: return Data()   // FD pressure or other transient I/O is not corruption.
        case .bytes(let data):
            guard data.count == count else { return Data() }
            if writable {
                current.lastUse = now()
                entries[identity.key] = current
                pendingTouches.insert(identity.key)
                if lease == nil { flushTouch(identity.key) }
            }
            return data
        }
    }

    enum DiskRead: Sendable { case bytes(Data), unavailable, invalid }
    typealias DiskReader = @Sendable (URL, Int64, Int64, Int) async -> DiskRead

    private nonisolated static func readDisk(_ file: URL, _ expected: Int64, _ start: Int64, _ count: Int) -> DiskRead {
        let fd = Darwin.open(file.path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK)
        guard fd >= 0 else {
            return [ENOENT, ENOTDIR, ELOOP].contains(errno) ? .invalid : .unavailable
        }
        defer { Darwin.close(fd) }
        var info = stat()
        guard fstat(fd, &info) == 0 else { return .unavailable }
        guard (info.st_mode & S_IFMT) == S_IFREG, info.st_size == expected else { return .invalid }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: false)
        do {
            try handle.seek(toOffset: UInt64(start))
            var result = Data()
            while result.count < count {
                let limit = min(count - result.count, 1024 * 1024)
                guard let part = try handle.read(upToCount: limit), !part.isEmpty else { return .unavailable }
                if result.isEmpty { result = part } else { result.append(part) }
            }
            return .bytes(result)
        } catch { return .unavailable }
    }

    /// The file is synchronized before publishing a bit. Staging is for a 200 response
    /// without ranges. Its bits remain private to the lease until validated full EOF.
    /// Disk writes and fsyncs run off the store actor so delivery, `pin`, and `read`
    /// never queue behind a slow disk write (core:S2).
    func write(_ data: Data, at offset: Int64, for identity: RemoteCacheIdentity, lease: Lease? = nil,
               contentType: String? = nil, staging: Bool = false) async -> Bool {
        let key = identity.key
        guard writable else { return false }
        let admittedGeneration = permissionGeneration
        while writingKeys.contains(key) {
            await withCheckedContinuation { continuation in
                writeWaiters[key, default: []].append(continuation)
            }
        }
        guard admittedGeneration == permissionGeneration, enabled, writable, capacity > 0, identity.isCacheable, let length = identity.totalLength,
              let validator = identity.validatorDigest, offset >= 0, offset < length, offset % blockSize == 0,
              Int64(data.count) == min(blockSize, length - offset), permits(lease, for: identity), load() else { return false }
        let old = entries[key]
        if staging {
            guard length <= capacity, let lease, old == nil || stagingOwners[key] == lease else { return false }
        } else if stagingOwners[key] != nil { return false }
        if lease == nil { retireOtherVersions(of: identity) }
        let block = offset / blockSize
        if old?.hasBlock(block) == true { return true }
        let count = Int64(data.count)
        guard count <= capacity, let free = freeSpace(root), free >= minimumFreeSpace,
              free - minimumFreeSpace >= count, trim(excluding: key, reserving: count) else { return false }

        writingKeys.insert(key)
        defer { finishWritingKey(key) }
        let generation = keyGenerations[key, default: 0]
        let isNew = old == nil
        let writeTime = now()
        var prepared = old ?? Index(key: key, sourceKey: identity.sourceKey, validator: validator, totalLength: length,
                                    blockSize: blockSize, label: identity.label, lastUse: writeTime,
                                    isETagValidator: identity.validator?.isETag)
        prepared.markBlock(block)
        prepared.bytesPresent += count
        prepared.lastUse = writeTime
        let mappedMediaType = contentType.flatMap { Self.mediaTypes.firstIndex(of: $0.lowercased()).map { UInt8($0) } }
        if let mappedMediaType { prepared.mediaType = mappedMediaType }
        let encodedIndex: Data?
        if staging {
            encodedIndex = nil
        } else {
            guard let encoded = try? JSONEncoder().encode(prepared) else { return false }
            encodedIndex = encoded
        }

        let rootURL = root
        let entryDir = entryDirectory(key)
        let dataFileURL = dataURL(key)
        // The off-actor write owns a temporary name unique to this write, so it can never
        // collide with save() (index.pending) on the actor (core:F1).
        let pendingURL = entryDir.appendingPathComponent("\(Self.writeTemporaryPrefix)\(UUID().uuidString)")
        let syncHook = onWriteSync

        // Admission covers one immutable sparse block. If completion is invalidated while the
        // descriptor is in flight, do not leave unindexed payload in a pre-existing file.
        defer {
            if !isNew, keyGenerations[key, default: 0] == generation, let retained = entries[key],
               !retained.hasBlock(block), !Self.restoreHole(file: dataFileURL, offset: offset, count: count) {
                // The operating system could neither deallocate nor zero that uncommitted extent.
                // Fail closed by evicting *this cache entry*, never the original media.
                discard(key)
            }
        }

        // Phase 2 (off-actor): perform data write + fsync + pending-index write + fsync without
        // blocking the RemoteByteStore actor.
        let diskOutcome: Result<Void, Error> = await Task.detached(priority: .utility) {
            do {
                try Self.writeBlockToDiskOffActor(
                    root: rootURL, entryDir: entryDir, dataURL: dataFileURL, pendingURL: pendingURL,
                    isNew: isNew, totalLength: length, offset: offset, data: data, encodedIndex: encodedIndex
                )
                if let syncHook { await syncHook(offset) }
                return .success(())
            } catch {
                return .failure(error)
            }
        }.value

        // Phase 3 (on-actor): verify entry/lease/writable/capacity were not invalidated while disk I/O ran,
        // atomically rename already-fsynced index.pending -> index.json, then publish bits.
        guard case .success = diskOutcome else {
            if isNew && entries[key] == nil {
                discard(key)
            } else {
                try? fileManager.removeItem(at: pendingURL)
            }
            return false
        }
        let alreadyPresent = entries[key]?.hasBlock(block) == true
        // A write already on disk is finalized while a disable drains it. This keeps
        // data and metadata atomic across restart; the disable cannot return before this point.
        guard enabled, (writable || drainingWrites), capacity > 0,
              keyGenerations[key, default: 0] == generation,
              permits(lease, for: identity),
              staging ? (lease != nil && (entries[key] == nil || stagingOwners[key] == lease)) : (stagingOwners[key] == nil),
              alreadyPresent || trim(excluding: key, reserving: count) else {
            try? fileManager.removeItem(at: pendingURL)
            if entries[key] == nil {
                try? fileManager.removeItem(at: entryDir)
            }
            return false
        }
        if !staging {
            let renamed = pendingURL.path.withCString { source in
                indexURL(key).path.withCString { destination in Darwin.rename(source, destination) }
            }
            guard renamed == 0 else {
                try? fileManager.removeItem(at: pendingURL)
                if isNew && entries[key] == nil { discard(key) }
                return false
            }
        }
        var committed = entries[key] ?? prepared
        if !committed.hasBlock(block) {
            committed.markBlock(block)
            committed.bytesPresent += count
        }
        if writeTime > committed.lastUse { committed.lastUse = writeTime }
        if let mappedMediaType { committed.mediaType = mappedMediaType }
        if staging { stagingOwners[key] = lease }
        storedBytes += committed.bytesPresent - (entries[key]?.bytesPresent ?? 0)
        entries[key] = committed
        pendingTouches.remove(key)
        publishSnapshot(key: key)
        return true
    }

    /// Atomically makes the staged blocks readable. Call only after verified full EOF.
    func commit(_ lease: Lease) -> Bool {
        guard enabled, writable, capacity > 0, leases[lease.id] == lease, stagingOwners[lease.key] == lease,
              let index = entries[lease.key], index.bytesPresent == index.totalLength else { return false }
        do {
            try save(index)
            stagingOwners.removeValue(forKey: lease.key)
            publishSnapshot(key: lease.key)
            return true
        } catch { return false }
    }

    func contentType(for identity: RemoteCacheIdentity) -> String? {
        onActorQuery?("contentType")
        return readable(identity)?.contentType
    }
    func coveredRanges(for identity: RemoteCacheIdentity) -> [Range<Int64>] { readable(identity)?.coveredRanges() ?? [] }
    func bytesPresent(for identity: RemoteCacheIdentity) -> Int64 { readable(identity)?.bytesPresent ?? 0 }

    // Outer nil = cold store (caller may load on the actor); inner nil = verified absence.
    private nonisolated func displayEntry(_ identity: RemoteCacheIdentity) -> EntrySnapshot?? {
        snapshot.withLock { state in
            guard state.enabled, state.capacity > 0, identity.isCacheable else { return .some(nil) }
            guard state.loaded else { return nil }
            guard let entry = state.entries[identity.key], !entry.staged, entry.sourceKey == identity.sourceKey,
                  entry.validator == identity.validatorDigest, entry.totalLength == identity.totalLength else { return .some(nil) }
            return .some(entry)
        }
    }

    /// Compute potentially large range arrays outside the snapshot lock; never wait for uncommitted writes.
    nonisolated func displayRangesIfLoaded(for identity: RemoteCacheIdentity) -> [Range<Int64>]? {
        guard let loaded = displayEntry(identity) else { return nil }
        guard let entry = loaded else { return [] }
        return Self.coveredRanges(blocks: entry.blocks, totalLength: entry.totalLength, blockSize: blockSize) ?? []
    }
    nonisolated func displayBytesIfLoaded(for identity: RemoteCacheIdentity) -> Int64? {
        guard let loaded = displayEntry(identity) else { return nil }
        return loaded?.bytesPresent ?? 0
    }

    /// Lock-protected nonisolated content-type lookup (core:S2); returns `nil` only before initial `load()`.
    nonisolated func contentTypeIfLoaded(for identity: RemoteCacheIdentity) -> String?? {
        snapshot.withLock { state in
            guard state.enabled, state.capacity > 0, identity.isCacheable else { return .some(nil) }
            guard state.loaded else { return nil }
            guard let entry = state.entries[identity.key], !entry.staged,
                  entry.sourceKey == identity.sourceKey,
                  entry.validator == identity.validatorDigest,
                  entry.totalLength == identity.totalLength else { return .some(nil) }
            return .some(entry.contentType)
        }
    }

    /// Lock-protected nonisolated per-block presence check (core:S2); never returns `true` for
    /// an uncommitted, staged, evicted, or unpinned block. Returns `nil` only before initial `load()`.
    nonisolated func hasBlockIfLoaded(at offset: Int64, for identity: RemoteCacheIdentity, lease: Lease? = nil) -> Bool? {
        snapshot.withLock { state in
            guard offset >= 0, state.enabled, state.capacity > 0, identity.isCacheable else { return false }
            if let lease, !(lease.key == identity.key && state.activeLeases[lease.id] == lease) { return false }
            guard state.loaded else { return nil }
            guard let entry = state.entries[identity.key], !entry.staged,
                  entry.sourceKey == identity.sourceKey,
                  entry.validator == identity.validatorDigest,
                  entry.totalLength == identity.totalLength,
                  entry.totalLength > 0, offset < entry.totalLength else { return false }
            let block = offset / blockSize
            return (entry.blocks[block / 64, default: 0] & (1 << (block % 64))) != 0
        }
    }

    /// Lock-protected nonisolated contiguous-stretch lookup (core:S2).
    nonisolated func presentStretchIfLoaded(atOrAfter offset: Int64, for identity: RemoteCacheIdentity,
                                            lease: Lease? = nil) -> StretchLookup {
        snapshot.withLock { state in
            guard offset >= 0, state.enabled, state.capacity > 0, identity.isCacheable else { return .absent }
            if let lease, !(lease.key == identity.key && state.activeLeases[lease.id] == lease) { return .absent }
            guard state.loaded else { return .notLoaded }
            guard let entry = state.entries[identity.key], !entry.staged,
                  entry.sourceKey == identity.sourceKey,
                  entry.validator == identity.validatorDigest,
                  entry.totalLength == identity.totalLength,
                  entry.totalLength > 0, offset < entry.totalLength else { return .absent }
            if let range = Self.presentStretch(atOrAfter: offset, blocks: entry.blocks,
                                               totalLength: entry.totalLength, blockSize: blockSize) {
                return .present(range)
            }
            return .absent
        }
    }

    /// Read-only check whether the block containing `offset` is already committed in the store.
    func hasBlock(at offset: Int64, for identity: RemoteCacheIdentity, lease: Lease? = nil) -> Bool {
        onActorQuery?("hasBlock")
        guard offset >= 0, permits(lease, for: identity), let index = readable(identity),
              index.totalLength > 0, offset < index.totalLength else { return false }
        return index.hasBlock(offset / blockSize)
    }

    /// Read-only query returning the first present block at or after the block containing `offset`,
    /// extended through the end of its contiguous stretch of present blocks. Operates directly on
    /// the sparse bitmap without rebuilding all covered ranges or touching access metadata.
    func presentStretch(atOrAfter offset: Int64, for identity: RemoteCacheIdentity,
                        lease: Lease? = nil) -> Range<Int64>? {
        onActorQuery?("presentStretch")
        guard offset >= 0, permits(lease, for: identity), let index = readable(identity),
              index.totalLength > 0, offset < index.totalLength else { return nil }
        return Self.presentStretch(atOrAfter: offset, blocks: index.blocks,
                                   totalLength: index.totalLength, blockSize: blockSize)
    }

    private nonisolated static func presentStretch(atOrAfter offset: Int64, blocks: [Int64: UInt64],
                                                   totalLength: Int64, blockSize: Int64) -> Range<Int64>? {
        let finalBlock = (totalLength - 1) / blockSize
        let startBlock = offset / blockSize
        var word = startBlock / 64
        let masked = blocks[word, default: 0] & (UInt64.max << Int(startBlock % 64))
        let firstBit: Int
        if masked != 0 {
            firstBit = masked.trailingZeroBitCount
        } else {
            guard word < finalBlock / 64 else { return nil }
            // Common case after seeking across a hole: probe the adjacent word once.
            // For distant islands select the lowest word in one pass, without a temporary array.
            if let adjacent = blocks[word + 1], adjacent != 0 {
                word += 1
                firstBit = adjacent.trailingZeroBitCount
            } else {
                var nextWord = Int64.max, nextBits: UInt64 = 0
                for (candidate, value) in blocks where candidate > word && candidate < nextWord && value != 0 {
                    nextWord = candidate
                    nextBits = value
                }
                guard nextBits != 0 else { return nil }
                word = nextWord
                firstBit = nextBits.trailingZeroBitCount
            }
        }
        let firstBlock = word * 64 + Int64(firstBit)
        guard firstBlock <= finalBlock else { return nil }
        let stretchStart = firstBlock * blockSize
        var bit = firstBit
        while true {
            let wordBits = blocks[word, default: 0]
            let missing = (~wordBits) & (UInt64.max << bit)
            if missing != 0 {
                let missingBlock = word * 64 + Int64(missing.trailingZeroBitCount)
                let stretchEnd = missingBlock > finalBlock ? totalLength : missingBlock * blockSize
                return stretchStart..<stretchEnd
            }
            let nextWordStart = (word + 1) * 64
            if nextWordStart > finalBlock {
                return stretchStart..<totalLength
            }
            word += 1
            bit = 0
        }
    }

    /// Logical bytes occupying cache space, including staged writes and excluding sparse holes.
    func usage() -> Int64 { load() ? storedBytes : 0 }

    /// Entries (one per file version) that hold at least one readable or staged block.
    func entryCount() -> Int { load() ? entries.count : 0 }

    func clear() {
        _ = load()
        for key in Array(entries.keys) { discard(key, publish: false) }
        for key in writingKeys { keyGenerations[key, default: 0] &+= 1 }
        leases.removeAll()
        publishSnapshot(replaceAll: true)
    }

    func remove(_ identity: RemoteCacheIdentity) {
        _ = load()
        invalidate(identity.key)
    }

    private func finishWritingKey(_ key: String) {
        writingKeys.remove(key)
        if writingKeys.isEmpty, !drainWaiters.isEmpty {
            let waiters = drainWaiters; drainWaiters.removeAll()
            for waiter in waiters { waiter.resume() }
        }
        if let waiters = writeWaiters.removeValue(forKey: key) {
            for waiter in waiters { waiter.resume() }
        }
    }

    /// The synchronous readers see one entry update, never an O(all cached versions) repack per block.
    private func publishSnapshot(key: String? = nil, replaceAll: Bool = false) {
        func view(_ index: Index) -> EntrySnapshot {
            EntrySnapshot(sourceKey: index.sourceKey, validator: index.validator, totalLength: index.totalLength,
                          blocks: index.blocks, contentType: index.contentType, staged: stagingOwners[index.key] != nil,
                          bytesPresent: index.bytesPresent)
        }
        let all = replaceAll ? entries.mapValues(view) : nil
        let one = key.flatMap { entries[$0].map(view) }
        let flags = (enabled, capacity, loaded), active = leases
        snapshot.withLock { state in
            state.enabled = flags.0; state.capacity = flags.1; state.loaded = flags.2
            state.activeLeases = active
            if let all { state.entries = all }
            else if let key { state.entries[key] = one }
        }
    }

    private nonisolated static func writeBlockToDiskOffActor(
        root: URL, entryDir: URL, dataURL: URL, pendingURL: URL,
        isNew: Bool, totalLength: Int64, offset: Int64, data: Data, encodedIndex: Data?
    ) throws {
        let fm = FileManager.default
        if isNew {
            let permissions: [FileAttributeKey: Any] = [.posixPermissions: 0o700]
            if !fm.fileExists(atPath: root.path) {
                try fm.createDirectory(at: root, withIntermediateDirectories: true, attributes: permissions)
            }
            guard (try? fm.attributesOfItem(atPath: root.path))?[.type] as? FileAttributeType == .typeDirectory else {
                throw DiskFault.unavailable
            }
            try fm.setAttributes(permissions, ofItemAtPath: root.path)
            try fm.createDirectory(at: entryDir, withIntermediateDirectories: false, attributes: permissions)
        }
        let flags = isNew ? O_WRONLY | O_CREAT | O_EXCL : O_RDWR
        let file = try openFileDescriptor(dataURL, flags: flags)
        defer { try? file.close() }
        if isNew {
            try file.truncate(atOffset: UInt64(totalLength))
        } else if try file.seekToEnd() != UInt64(totalLength) {
            throw DiskFault.unavailable
        }
        try file.seek(toOffset: UInt64(offset))
        try file.write(contentsOf: data)
        try file.synchronize()
        if let encodedIndex {
            let pending = try openFileDescriptor(pendingURL, flags: O_WRONLY | O_CREAT | O_EXCL)
            defer { try? pending.close() }
            do {
                try pending.write(contentsOf: encodedIndex)
                try pending.synchronize()
            } catch {
                try? fm.removeItem(at: pendingURL)
                throw error
            }
        }
    }

    private nonisolated static func restoreHole(file url: URL, offset: Int64, count: Int64) -> Bool {
        guard let file = try? openFileDescriptor(url, flags: O_RDWR) else { return false }
        defer { try? file.close() }
        do {
            var hole = fpunchhole_t()
            hole.fp_offset = offset; hole.fp_length = count
            if fcntl(file.fileDescriptor, F_PUNCHHOLE, &hole) != 0 {
                // Non-APFS volumes or a partial filesystem block: clear exactly the unindexed
                // bytes; never punch the neighbouring valid data just to obtain block alignment.
                try file.seek(toOffset: UInt64(offset))
                var remaining = count
                let zeros = Data(repeating: 0, count: Int(min(count, 65536)))
                while remaining > 0 {
                    let n = min(remaining, Int64(zeros.count))
                    try file.write(contentsOf: zeros.prefix(Int(n)))
                    remaining -= n
                }
            }
            try file.synchronize(); return true
        } catch { return false }
    }

    private nonisolated static func openFileDescriptor(_ url: URL, flags: Int32) throws -> FileHandle {
        let fd = url.path.withCString { Darwin.open($0, flags | O_NOFOLLOW | O_CLOEXEC, mode_t(0o600)) }
        guard fd >= 0 else { throw DiskFault.unavailable }
        return FileHandle(fileDescriptor: fd, closeOnDealloc: true)
    }

    private func permits(_ lease: Lease?, for identity: RemoteCacheIdentity) -> Bool {
        guard let lease else { return true }
        return lease.key == identity.key && leases[lease.id] == lease
    }

    private func readable(_ identity: RemoteCacheIdentity) -> Index? {
        guard enabled, capacity > 0, identity.isCacheable, load(), stagingOwners[identity.key] == nil,
              let index = entries[identity.key], index.sourceKey == identity.sourceKey,
              index.validator == identity.validatorDigest, index.totalLength == identity.totalLength else { return nil }
        return index
    }

    private func load() -> Bool {
        guard !loaded else { return true }
        var rootInfo = stat()
        if lstat(root.path, &rootInfo) != 0 {
            guard errno == ENOENT else { return false }
            loaded = true; publishSnapshot(); return true
        }
        guard (rootInfo.st_mode & S_IFMT) == S_IFDIR,
              let directories = try? fileManager.contentsOfDirectory(at: root, includingPropertiesForKeys: nil) else { return false }
        // Stage the complete cold scan. If any metadata cannot currently be read, keep the cache
        // untouched and retry on the next use. A partial scan must not enable fresh writes or evictions.
        var found: [String: Index] = [:], invalid: [String] = [], total: Int64 = 0
        for directory in directories where Self.isDigest(directory.lastPathComponent) {
            let key = directory.lastPathComponent
            switch loadEntry(key, directory) {
            case .unavailable: return false
            case .invalid: invalid.append(key)
            case .valid(let item):
                let sum = total.addingReportingOverflow(item.bytesPresent)
                guard !sum.overflow else { return false }
                found[key] = item; total = sum.partialValue
            }
        }
        entries = found; storedBytes = total
        for key in invalid { discard(key, publish: false) }
        for key in found.keys { removeTemporaries(in: entryDirectory(key)) }
        _ = trim()
        loaded = true
        publishSnapshot(replaceAll: true)
        return true
    }

    private enum LoadEntry { case valid(Index), invalid, unavailable }
    private func loadEntry(_ key: String, _ directory: URL) -> LoadEntry {
        func fault(_ code: Int32) -> LoadEntry {
            [ENOENT, ENOTDIR, ELOOP].contains(code) ? .invalid : .unavailable
        }
        var st = stat()
        guard lstat(directory.path, &st) == 0 else { return fault(errno) }
        guard (st.st_mode & S_IFMT) == S_IFDIR else { return .invalid }
        let fd = Darwin.open(indexURL(key).path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK)
        guard fd >= 0 else { return fault(errno) }
        defer { Darwin.close(fd) }
        guard fstat(fd, &st) == 0 else { return .unavailable }
        guard (st.st_mode & S_IFMT) == S_IFREG else { return .invalid }
        let bytes: Data
        do { bytes = try FileHandle(fileDescriptor: fd, closeOnDealloc: false).readToEnd() ?? Data() }
        catch { return .unavailable }
        guard let index = try? JSONDecoder().decode(Index.self, from: bytes), index.version == 1,
              index.key == key, Self.isDigest(index.validator), Self.isDigest(index.sourceKey),
              index.blockSize == blockSize, index.bytesPresent > 0 else { return .invalid }
        guard lstat(dataURL(key).path, &st) == 0 else { return fault(errno) }
        guard (st.st_mode & S_IFMT) == S_IFREG, st.st_size == index.totalLength,
              let ranges = index.coveredRanges(), ranges.reduce(0, { $0 + ($1.upperBound - $1.lowerBound) }) == index.bytesPresent else { return .invalid }
        return .valid(index)
    }

    @discardableResult
    private func trim(excluding writing: String? = nil, reserving count: Int64 = 0) -> Bool {
        let limit = capacity - count
        guard storedBytes > limit else { return true }
        let pinned = Set(leases.values.map(\.key))
        let oldestFirst = entries.values.filter { $0.key != writing && !pinned.contains($0.key) }.sorted {
            $0.lastUse == $1.lastUse ? $0.key < $1.key : $0.lastUse < $1.lastUse
        }
        for entry in oldestFirst {
            discard(entry.key)
            if storedBytes <= limit { return true }
        }
        return false
    }

    private func retireOtherVersions(of identity: RemoteCacheIdentity) {
        let previous = entries.values.filter { $0.sourceKey == identity.sourceKey }.map(\.key)
            + leases.values.filter { $0.sourceKey == identity.sourceKey }.map(\.key)
        for key in Set(previous) where key != identity.key { invalidate(key) }
    }

    private func invalidate(_ key: String) {
        keyGenerations[key, default: 0] &+= 1
        leases = leases.filter { $0.value.key != key }
        discard(key)
    }

    private func discard(_ key: String, publish: Bool = true) {
        keyGenerations[key, default: 0] &+= 1
        if let removed = entries.removeValue(forKey: key) { storedBytes -= removed.bytesPresent }
        stagingOwners.removeValue(forKey: key)
        pendingTouches.remove(key)
        if publish { publishSnapshot(key: key) }
        if attributes(root)?[.type] as? FileAttributeType == .typeDirectory {
            try? fileManager.removeItem(at: entryDirectory(key))
        }
    }

    private func flushTouch(_ key: String) {
        // Defence in depth: read(_:for:lease:) and setWritable(_:) already keep pendingTouches empty while !writable.
        guard writable, pendingTouches.remove(key) != nil, let index = entries[key] else { return }
        try? save(index)
    }

    private func attributes(_ url: URL) -> [FileAttributeKey: Any]? { try? fileManager.attributesOfItem(atPath: url.path) }
    /// Prefix of the per-write temporary index names; every file with it is a leftover of an
    /// abandoned write (or of save()'s own `index.pending`) and is deleted by load().
    private nonisolated static let writeTemporaryPrefix = "index.pending."

    private func removeTemporaries(in directory: URL) {
        try? fileManager.removeItem(at: directory.appendingPathComponent("index.pending"))
        let names = (try? fileManager.contentsOfDirectory(atPath: directory.path)) ?? []
        for name in names where name.hasPrefix(Self.writeTemporaryPrefix) {
            try? fileManager.removeItem(at: directory.appendingPathComponent(name))
        }
    }

    private func entryDirectory(_ key: String) -> URL { root.appendingPathComponent(key, isDirectory: true) }
    private func dataURL(_ key: String) -> URL { entryDirectory(key).appendingPathComponent("data") }
    private func indexURL(_ key: String) -> URL { entryDirectory(key).appendingPathComponent("index.json") }
    private func pendingIndexURL(_ key: String) -> URL { entryDirectory(key).appendingPathComponent("index.pending") }

    private func save(_ index: Index) throws {
        let pending = pendingIndexURL(index.key)
        try? fileManager.removeItem(at: pending)
        let file = try openFile(pending, flags: O_WRONLY | O_CREAT | O_EXCL)
        defer { try? file.close() }
        do {
            try file.write(contentsOf: JSONEncoder().encode(index))
            try file.synchronize()
            let result = pending.path.withCString { source in
                indexURL(index.key).path.withCString { destination in Darwin.rename(source, destination) }
            }
            guard result == 0 else { throw DiskFault.unavailable }
        } catch {
            try? fileManager.removeItem(at: pending)
            throw DiskFault.unavailable
        }
    }

    private func openFile(_ url: URL, flags: Int32) throws -> FileHandle {
        let fd = url.path.withCString { Darwin.open($0, flags | O_NOFOLLOW | O_CLOEXEC, mode_t(0o600)) }
        guard fd >= 0 else { throw DiskFault.unavailable }
        return FileHandle(fileDescriptor: fd, closeOnDealloc: true)
    }

    private static func isDigest(_ name: String) -> Bool {
        name.utf8.count == 64 && name.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
    }

    static func volumeFreeSpace(at root: URL) -> Int64? {
        var location = root
        let manager = FileManager.default
        while !manager.fileExists(atPath: location.path) {
            let parent = location.deletingLastPathComponent()
            guard parent != location else { return nil }
            location = parent
        }
        let attributes = try? manager.attributesOfFileSystem(forPath: location.path)
        return (attributes?[.systemFreeSize] as? NSNumber)?.int64Value
    }
}
