import Foundation

/// The application entry point. Construction does not open the cache folder or start the listener.
actor RemoteMediaCache {
    static let shared = RemoteMediaCache()

    private let store: RemoteByteStore
    private let proxy: RemoteCacheProxy
    nonisolated let hostScheduler: RemoteCacheHostScheduler?
    private let root: URL
    private let minimumFreeSpace: Int64
    private let freeSpace: @Sendable (URL) -> Int64?
    private var enabled: Bool
    private var persistenceAllowed = true
    private var capacity: Int64

    init(root: URL = RemoteByteStore.defaultRoot,
         enabled: Bool = true, capacity: Int64 = RemoteByteStore.defaultCapacity,
         blockSize: Int64 = RemoteByteStore.defaultBlockSize,
         minimumFreeSpace: Int64 = RemoteByteStore.defaultMinimumFreeSpace,
         now: @escaping @Sendable () -> Date = { Date() },
         freeSpace: @escaping @Sendable (URL) -> Int64? = { RemoteByteStore.volumeFreeSpace(at: $0) },
         clock: @escaping RemoteRangeFetcher.Clock = { ProcessInfo.processInfo.systemUptime },
         transport: RemoteCacheHTTPTransport = .live(),
         suspensionLimit: Duration = RemoteRangeFetcher.defaultSuspensionLimit,
         graceDuration: Duration = RemoteRangeFetcher.defaultGraceDuration,
         retryDelays: [Duration] = RemoteRangeFetcher.defaultRetryDelays,
         preHeaderRetryWindow: TimeInterval = RemoteRangeFetcher.defaultPreHeaderRetryWindow,
         playerStallAge: TimeInterval = RemoteRangeFetcher.defaultPlayerStallAge,
         timerSleep: @escaping RemoteRangeFetcher.Sleeper = { try await Task.sleep(for: $0) }) {
        let store = RemoteByteStore(root: root, capacity: capacity, enabled: enabled, blockSize: blockSize,
                                    minimumFreeSpace: minimumFreeSpace, now: now, freeSpace: freeSpace)
        self.store = store
        self.hostScheduler = transport.hostScheduler
        self.root = root
        self.minimumFreeSpace = max(0, minimumFreeSpace)
        self.freeSpace = freeSpace
        proxy = RemoteCacheProxy(store: store, clock: clock, transport: transport,
                                 suspensionLimit: suspensionLimit, graceDuration: graceDuration,
                                 retryDelays: retryDelays, preHeaderRetryWindow: preHeaderRetryWindow, playerStallAge: playerStallAge,
                                 timerSleep: timerSleep)
        self.enabled = enabled
        self.capacity = max(0, capacity)
    }

    /// A nil result tells the caller to use the original source, except for cache-only consumers.
    func localURL(for descriptor: RemoteCacheDescriptor) async -> URL? {
        guard enabled, !Task.isCancelled else { return nil }
        let url = await proxy.register(descriptor: descriptor)
        if (!enabled || Task.isCancelled), let url {
            await proxy.unregister(url)
            return nil
        }
        return url
    }

    func release(_ url: URL) async { await proxy.unregister(url) }

    func bodyEndedEarly(for url: URL) async -> Bool { await proxy.bodyEndedEarly(for: url) }

    func upstreamNetworkFailure(for url: URL) async -> RemoteCacheFetchError? {
        await proxy.upstreamNetworkFailure(for: url)
    }

    func stalledAwaitingFirstByte(for url: URL, age: TimeInterval? = nil) async -> Bool {
        await proxy.stalledAwaitingFirstByte(for: url, age: age)
    }

    func registrationCount() async -> Int { await proxy.registrationCount() }

    func configure(enabled: Bool, capacity: Int64) async {
        self.enabled = enabled
        self.capacity = max(0, capacity)
        await store.configure(enabled: enabled, capacity: capacity)
        await proxy.publishChanges()
    }

    func usage() async -> Int64 {
        await proxy.flushPendingWrites()
        return await store.usage()
    }

    func entryCount() async -> Int {
        await proxy.flushPendingWrites()
        return await store.entryCount()
    }

    /// Off while history recording is off: no new bytes reach the disk, also not for a reader
    /// that started while it was on. Reads of what is already cached are unaffected.
    func setPersistence(allowed: Bool) async {
        persistenceAllowed = allowed
        await store.setWritable(allowed)
    }

    var isEnabled: Bool { enabled }
    var isWritable: Bool {
        guard enabled, persistenceAllowed, capacity > 0,
              let free = freeSpace(root), free > minimumFreeSpace else { return false }
        return true
    }

    func clear() async {
        await store.clear()
        await proxy.publishChanges()
    }

    func remove(_ identity: RemoteCacheIdentity) async {
        await store.remove(identity)
        await proxy.publishChanges(for: identity)
    }

    func coveredRanges(for identity: RemoteCacheIdentity) async -> [Range<Int64>] {
        await proxy.flushPendingWrites(for: identity)
        return await store.coveredRanges(for: identity)
    }

    /// Resolves an already-cached drive entry from the listing's metadata alone (no network).
    /// Tries the exact `modified`-based identity first, then falls back to matching `(sourceKey, size)`
    /// for entries playback cached using an ETag validator.
    func cachedDriveIdentity(driveID: String, stable: URL, size: Int64?, modified: Date?) async -> RemoteCacheIdentity? {
        guard enabled, !driveID.isEmpty, let size, size > 0 else { return nil }
        if let modified,
           let exact = RemoteCacheRouting.driveIdentity(driveID: driveID, stable: stable,
                                                        version: RemoteDriveVersion(size: size, etag: nil, modified: modified)),
           !(await store.coveredRanges(for: exact)).isEmpty {
            return exact
        }
        var components = URLComponents(url: stable, resolvingAgainstBaseURL: true)
        components?.user = nil
        components?.password = nil
        components?.fragment = nil
        guard let path = components?.string else { return nil }
        let probe = RemoteCacheIdentity.drive(id: driveID, path: path, totalLength: size, validator: nil)
        return await store.cachedIdentity(forSourceKey: probe.sourceKey, totalLength: size, kind: .drive, requireETag: true)
    }

    func fractionCached(for identity: RemoteCacheIdentity) async -> Double {
        await proxy.flushPendingWrites(for: identity)
        let count = await store.bytesPresent(for: identity)
        return RemoteCacheProgress(bytesPresent: count, totalLength: identity.totalLength,
                                   bytesPerSecond: 0).fractionCached
    }

    func progress(for identity: RemoteCacheIdentity) async -> AsyncStream<RemoteCacheProgress> {
        await proxy.progress(for: identity)
    }

    /// True means the whole requested range is available on disk when the fill returns.
    func prefetch(_ range: Range<Int64>, for identity: RemoteCacheIdentity) async -> Bool {
        guard enabled else { return false }
        return await proxy.prefetch(range, for: identity)
    }

    nonisolated static func isManifest(_ url: URL, contentType: String? = nil) -> Bool {
        if isManifestExtension(url.pathExtension) { return true }
        let mime = contentType?.split(separator: ";", maxSplits: 1).first?
            .trimmingCharacters(in: .whitespaces).lowercased()
        return ["application/vnd.apple.mpegurl", "application/x-mpegurl", "application/mpegurl",
                "audio/mpegurl", "audio/x-mpegurl", "application/dash+xml"].contains(mime ?? "")
    }

    nonisolated static func isManifestExtension(_ value: String) -> Bool {
        ["m3u", "m3u8", "mpd"].contains(value.lowercased())
    }
}
