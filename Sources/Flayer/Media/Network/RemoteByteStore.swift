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
            guard totalLength > 0, blockSize > 0 else { return nil }
            let finalBlock = (totalLength - 1) / blockSize
            var ranges: [Range<Int64>] = []
            for word in blocks.keys.sorted() {
                guard word >= 0, word <= finalBlock / 64, var bits = blocks[word], bits != 0 else { return nil }
                while bits != 0 {
                    let block = word * 64 + Int64(bits.trailingZeroBitCount)
                    guard block <= finalBlock else { return nil }
                    let start = block * blockSize
                    let end = start + min(blockSize, totalLength - start)
                    if let previous = ranges.last, previous.upperBound == start {
                        ranges[ranges.count - 1] = previous.lowerBound..<end
                    } else {
                        ranges.append(start..<end)
                    }
                    bits &= bits - 1
                }
            }
            return ranges
        }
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
    private let onWriteSync: (@Sendable (Int64) async -> Void)?
    /// Test hook: called synchronously on the store actor by each actor-isolated query (`contentType`, `hasBlock`,
    /// `presentStretch`), which the delivery path must not use once the snapshot is loaded (core:S2).
    private let onActorQuery: (@Sendable (String) -> Void)?
    private let fileManager = FileManager.default
    private let snapshot: OSAllocatedUnfairLock<ReadableSnapshot>
    private var enabled: Bool
    /// False while history recording is off: nothing new is written, existing entries stay readable.
    private var writable = true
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
         onActorQuery: (@Sendable (String) -> Void)? = nil) {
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
        self.snapshot = OSAllocatedUnfairLock(initialState: ReadableSnapshot(enabled: enabled, capacity: normalizedCapacity))
    }

    func configure(enabled: Bool, capacity: Int64) {
        self.enabled = enabled
        self.capacity = max(0, capacity)
        if loaded { _ = trim() }
        publishSnapshot()
    }

    func setWritable(_ allowed: Bool) {
        writable = allowed
        if !allowed { pendingTouches.removeAll() }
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
    func read(_ range: Range<Int64>, for identity: RemoteCacheIdentity, lease: Lease? = nil) -> Data {
        guard range.lowerBound >= 0, !range.isEmpty, permits(lease, for: identity), var index = readable(identity),
              range.lowerBound < index.totalLength else { return Data() }
        let start = range.lowerBound
        let limit = min(range.upperBound, index.totalLength)
        var end = start
        while end < limit, index.hasBlock(end / blockSize) {
            end += min(blockSize - end % blockSize, limit - end)
        }
        guard end > start else { return Data() }
        do {
            let file = try openFile(dataURL(identity.key), flags: O_RDONLY)
            defer { try? file.close() }
            guard try file.seekToEnd() == UInt64(index.totalLength) else { throw DiskFault.unavailable }
            try file.seek(toOffset: UInt64(start))
            guard let data = try file.read(upToCount: Int(end - start)), data.count == Int(end - start) else {
                throw DiskFault.unavailable
            }
            if writable {
                index.lastUse = now()
                entries[identity.key] = index
                pendingTouches.insert(identity.key)
                if lease == nil { flushTouch(identity.key) }
            }
            return data
        } catch {
            discard(identity.key)
            return Data()
        }
    }

    /// The file is synchronized before publishing a bit. Staging is for a 200 response
    /// without ranges. Its bits remain private to the lease until validated full EOF.
    /// Disk writes and fsyncs run off the store actor so delivery, `pin`, and `read`
    /// never queue behind a slow disk write (core:S2).
    func write(_ data: Data, at offset: Int64, for identity: RemoteCacheIdentity, lease: Lease? = nil,
               contentType: String? = nil, staging: Bool = false) async -> Bool {
        let key = identity.key
        while writingKeys.contains(key) {
            await withCheckedContinuation { continuation in
                writeWaiters[key, default: []].append(continuation)
            }
        }
        guard enabled, writable, capacity > 0, identity.isCacheable, let length = identity.totalLength,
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
        guard enabled, writable, capacity > 0,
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
        entries[key] = committed
        pendingTouches.remove(key)
        publishSnapshot()
        return true
    }

    /// Atomically makes the staged blocks readable. Call only after verified full EOF.
    func commit(_ lease: Lease) -> Bool {
        guard enabled, writable, capacity > 0, leases[lease.id] == lease, stagingOwners[lease.key] == lease,
              let index = entries[lease.key], index.bytesPresent == index.totalLength else { return false }
        do {
            try save(index)
            stagingOwners.removeValue(forKey: lease.key)
            publishSnapshot()
            return true
        } catch { return false }
    }

    func contentType(for identity: RemoteCacheIdentity) -> String? {
        onActorQuery?("contentType")
        return readable(identity)?.contentType
    }
    func coveredRanges(for identity: RemoteCacheIdentity) -> [Range<Int64>] { readable(identity)?.coveredRanges() ?? [] }
    func bytesPresent(for identity: RemoteCacheIdentity) -> Int64 { readable(identity)?.bytesPresent ?? 0 }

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
            guard let nextWord = blocks.compactMap({ $0.key > word && $0.value != 0 ? $0.key : nil }).min(),
                  let nextBits = blocks[nextWord], nextBits != 0 else { return nil }
            word = nextWord
            firstBit = nextBits.trailingZeroBitCount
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

    /// Finds an already-cached readable entry matching `sourceKey` and `totalLength` without mutating disk.
    /// When `requireETag` is true, only entries whose stored validator came from an ETag match so a file
    /// replaced with a different `modified` timestamp of the same size never reuses stale cached bytes (N-2).
    func cachedIdentity(forSourceKey sourceKey: String, totalLength: Int64, kind: RemoteCacheIdentity.Kind,
                        requireETag: Bool = true) -> RemoteCacheIdentity? {
        guard enabled, capacity > 0, totalLength > 0, load() else { return nil }
        guard let index = entries.values.first(where: {
            $0.sourceKey == sourceKey && $0.totalLength == totalLength && stagingOwners[$0.key] == nil
                && $0.bytesPresent > 0 && (!requireETag || $0.isETagValidator == true)
        }) else { return nil }
        return RemoteCacheIdentity.stored(kind: kind, key: index.key, sourceKey: index.sourceKey,
                                          totalLength: index.totalLength, validatorDigest: index.validator, label: index.label)
    }

    /// Logical bytes occupying cache space, including staged writes and excluding sparse holes.
    func usage() -> Int64 { load() ? storedBytes : 0 }

    /// Entries (one per file version) that hold at least one readable or staged block.
    func entryCount() -> Int { load() ? entries.count : 0 }

    func clear() {
        _ = load()
        for key in Array(entries.keys) { discard(key) }
        for key in writingKeys { keyGenerations[key, default: 0] &+= 1 }
        leases.removeAll()
        publishSnapshot()
    }

    func remove(_ identity: RemoteCacheIdentity) {
        _ = load()
        invalidate(identity.key)
    }

    private func finishWritingKey(_ key: String) {
        writingKeys.remove(key)
        if let waiters = writeWaiters.removeValue(forKey: key) {
            for waiter in waiters { waiter.resume() }
        }
    }

    private func publishSnapshot() {
        var mapped: [String: EntrySnapshot] = [:]
        mapped.reserveCapacity(entries.count)
        for (key, index) in entries {
            mapped[key] = EntrySnapshot(
                sourceKey: index.sourceKey,
                validator: index.validator,
                totalLength: index.totalLength,
                blocks: index.blocks,
                contentType: index.contentType,
                staged: stagingOwners[key] != nil
            )
        }
        let next = ReadableSnapshot(enabled: enabled, capacity: capacity, loaded: loaded,
                                    entries: mapped, activeLeases: leases)
        snapshot.withLock { $0 = next }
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
        guard fileManager.fileExists(atPath: root.path) else {
            loaded = true
            publishSnapshot()
            return true
        }
        guard attributes(root)?[.type] as? FileAttributeType == .typeDirectory,
              let directories = try? fileManager.contentsOfDirectory(at: root, includingPropertiesForKeys: nil) else { return false }
        loaded = true
        for directory in directories where Self.isDigest(directory.lastPathComponent) {
            let key = directory.lastPathComponent
            guard attributes(directory)?[.type] as? FileAttributeType == .typeDirectory,
                  attributes(indexURL(key))?[.type] as? FileAttributeType == .typeRegular,
                  let data = try? Data(contentsOf: indexURL(key)),
                  let index = try? JSONDecoder().decode(Index.self, from: data), index.version == 1,
                  index.key == key, Self.isDigest(index.validator), Self.isDigest(index.sourceKey),
                  index.blockSize == blockSize, index.bytesPresent > 0,
                  let file = attributes(dataURL(key)), file[.type] as? FileAttributeType == .typeRegular,
                  (file[.size] as? NSNumber)?.int64Value == index.totalLength,
                  let ranges = index.coveredRanges(), ranges.reduce(0, { $0 + ($1.upperBound - $1.lowerBound) }) == index.bytesPresent else {
                discard(key)
                continue
            }
            entries[key] = index
            removeTemporaries(in: directory)
        }
        _ = trim()
        publishSnapshot()
        return true
    }

    private var storedBytes: Int64 {
        entries.values.reduce(0) { total, entry in
            total + min(Int64.max - total, entry.bytesPresent)
        }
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

    private func discard(_ key: String) {
        keyGenerations[key, default: 0] &+= 1
        entries.removeValue(forKey: key)
        stagingOwners.removeValue(forKey: key)
        pendingTouches.remove(key)
        publishSnapshot()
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
