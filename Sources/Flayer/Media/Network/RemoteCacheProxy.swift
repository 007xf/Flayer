import Foundation
import Network

struct RemoteCacheOptions: Sendable {
    var cacheOnly = false
    var priority: RemoteCachePriority = .player
    var persistent = true
}

struct RemoteCacheDescriptor: Sendable {
    let identity: RemoteCacheIdentity
    let upstream: RemoteCacheUpstream
    var refresh: RemoteRangeFetcher.Refresh? = nil
    var options = RemoteCacheOptions()
    var contentType: String? = nil
    /// The resolver sets this for a manifest whose URL or MIME type is ambiguous.
    var isManifest = false
    /// The original media extension, without a dot, for a delivery URL with an opaque path.
    var fileExtension: String? = nil
    /// Set only by drive resolution, never by inspecting a URL or a header.
    var isQuarkFSDrive = false
    var transcriptionScope: RemoteCacheHostScheduler.TranscriptionScope? = nil

    var isExclusivePlayer: Bool {
        options.priority == .player && !options.cacheOnly && (isQuarkFSDrive || upstream.authorize?.quarkFSReadScope != nil)
    }
}

struct RemoteCacheProgress: Sendable, Equatable {
    let bytesPresent: Int64
    let totalLength: Int64?
    let bytesPerSecond: Double

    var fractionCached: Double {
        guard let totalLength, totalLength > 0 else { return 0 }
        return min(1, Double(bytesPresent) / Double(totalLength))
    }
}

/// Routes local HTTP requests to a shared upstream fetcher for each identity.
private final class WeakProxy: @unchecked Sendable {
    // The reference is set once at init and only read afterwards; weak loads are thread-safe.
    private(set) weak var proxy: RemoteCacheProxy?
    init(_ proxy: RemoteCacheProxy) { self.proxy = proxy }
}

actor RemoteCacheProxy {
    private struct Registration: Sendable {
        let id = UUID()
        let descriptor: RemoteCacheDescriptor
        let fetcher: RemoteRangeFetcher
    }

    private let store: RemoteByteStore
    private let clock: RemoteRangeFetcher.Clock
    private let transport: RemoteCacheHTTPTransport
    private let suspensionLimit: Duration
    private let graceDuration: Duration
    private let retryDelays: [Duration]
    private let preHeaderRetryWindow: TimeInterval
    private let playerStallAge: TimeInterval
    private let timerSleep: RemoteRangeFetcher.Sleeper
    private let server = RemoteCacheHTTPServer.shared
    private var registrations: [URL: Registration] = [:]
    private var retiring: Set<URL> = []
    private var inUse: [String: Int] = [:]
    private var fetchers: [String: RemoteRangeFetcher] = [:]
    private struct ProgressObservers {
        let identity: RemoteCacheIdentity
        var continuations: [UUID: AsyncStream<RemoteCacheProgress>.Continuation] = [:]
        var last: RemoteCacheProgress?
    }
    private var observers: [String: ProgressObservers] = [:]

    init(store: RemoteByteStore,
         clock: @escaping RemoteRangeFetcher.Clock = { ProcessInfo.processInfo.systemUptime },
         transport: RemoteCacheHTTPTransport = .live(),
         suspensionLimit: Duration = RemoteRangeFetcher.defaultSuspensionLimit,
         graceDuration: Duration = RemoteRangeFetcher.defaultGraceDuration,
         retryDelays: [Duration] = RemoteRangeFetcher.defaultRetryDelays,
         preHeaderRetryWindow: TimeInterval = RemoteRangeFetcher.defaultPreHeaderRetryWindow,
         playerStallAge: TimeInterval = RemoteRangeFetcher.defaultPlayerStallAge,
         timerSleep: @escaping RemoteRangeFetcher.Sleeper = { try await Task.sleep(for: $0) }) {
        self.store = store
        self.clock = clock
        self.transport = transport
        self.suspensionLimit = suspensionLimit
        self.graceDuration = graceDuration
        self.retryDelays = retryDelays
        self.preHeaderRetryWindow = preHeaderRetryWindow
        self.playerStallAge = playerStallAge
        self.timerSleep = timerSleep
    }

    deinit {
        server.unregisterOnDeinit(Array(registrations.keys))
        for entry in registrations.values where entry.descriptor.isExclusivePlayer { transport.unregisterPlayer(entry.id) }
        for group in observers.values {
            for continuation in group.continuations.values { continuation.finish() }
        }
    }

    func register(descriptor: RemoteCacheDescriptor) async -> URL? {
        guard !Task.isCancelled else { return nil }
        let upstream = descriptor.upstream.url
        guard let scheme = upstream.scheme?.lowercased(), ["http", "https"].contains(scheme),
              upstream.host?.isEmpty == false, !descriptor.isManifest,
              !RemoteMediaCache.isManifestExtension(descriptor.fileExtension ?? ""),
              !RemoteMediaCache.isManifest(upstream, contentType: descriptor.contentType) else { return nil }
        let key = descriptor.identity.key
        let fetcher = fetchers[key] ?? RemoteRangeFetcher(identity: descriptor.identity, store: store, clock: clock,
                                                          transport: transport, suspensionLimit: suspensionLimit,
                                                          graceDuration: graceDuration, retryDelays: retryDelays,
                                                          preHeaderRetryWindow: preHeaderRetryWindow,
                                                          playerStallAge: playerStallAge,
                                                          timerSleep: timerSleep)
        fetchers[key] = fetcher
        inUse[key, default: 0] += 1
        defer { finishUsingFetcher(key) }
        let entry = Registration(descriptor: descriptor, fetcher: fetcher)
        let ext = descriptor.fileExtension ?? upstream.pathExtension
        // Opaque path components sometimes carry credentials. Only recognised media extensions
        // can cross into the local URL used by playback processes.
        let mediaExtensions: Set<String> = [
            "3g2", "3gp", "aac", "ac3", "aif", "aiff", "alac", "ape", "asf", "avi", "caf", "divx",
            "dts", "eac3", "flac", "flv", "m2ts", "m4a", "m4v", "mka", "mkv", "mov", "mp2", "mp3",
            "mp4", "mpe", "mpeg", "mpg", "mts", "oga", "ogg", "ogv", "opus", "rm", "rmvb", "ts",
            "vob", "wav", "webm", "wma", "wmv"
        ]
        let safeExtension = mediaExtensions.contains(ext.lowercased()) ? ext : ""
        // The handler is @Sendable: capture the proxy through a Sendable weak reference, not a weak var.
        let owner = WeakProxy(self)
        let clock = self.clock
        let url = await server.registerFramed(fileExtension: safeExtension) { request, connection in
            await Self.serve(request, on: connection, entry: entry, clock: clock) { finished in
                if finished { await owner.proxy?.publishChanges() }
                else { await owner.proxy?.publish(for: descriptor.identity, fetcher: fetcher) }
            }
        }
        guard let url else { return nil }
        registrations[url] = entry
        if descriptor.options.priority == .player && !descriptor.options.cacheOnly {
            await fetcher.registerReadMeter(entry.id, for: url)
        }
        if descriptor.isExclusivePlayer {
            // Hold the origin between HTTP reads, including while paused on already-buffered data.
            transport.registerPlayer(entry.id, at: upstream, exclusive: true)
            await fetcher.useQuarkFSPlaybackPacing()
        }
        if Task.isCancelled {
            await unregister(url)
            return nil
        }
        return url
    }

    func unregister(_ url: URL) async {
        guard let registration = registrations[url], retiring.insert(url).inserted else { return }
        await server.unregister(url)
        await registration.fetcher.unregister(registration.id)
        if registration.descriptor.isExclusivePlayer { transport.unregisterPlayer(registration.id) }
        registrations[url] = nil
        retiring.remove(url)
        discardUnusedFetcher(registration.descriptor.identity.key)
    }

    func registrationCount() -> Int { registrations.count }

    /// Returns the exact fetcher serving an active loopback registration URL, if still registered.
    func fetcher(for url: URL) -> RemoteRangeFetcher? { registrations[url]?.fetcher }

    func transcriptionScope(for url: URL) -> RemoteCacheHostScheduler.TranscriptionScope? {
        guard let entry = registrations[url], !retiring.contains(url), entry.descriptor.isExclusivePlayer,
              let scheduler = transport.hostScheduler,
              let origin = RemoteCacheHostScheduler.originKey(for: entry.descriptor.upstream.url) else { return nil }
        return .init(scheduler: scheduler, origin: origin, parentReader: entry.id)
    }

    func bodyEndedEarly(for url: URL) async -> Bool {
        guard let registration = registrations[url] else { return false }
        return await registration.fetcher.didEndBodyEarly(for: registration.id)
    }

    func upstreamNetworkFailure(for url: URL) async -> RemoteCacheFetchError? {
        guard let registration = registrations[url] else { return nil }
        return await registration.fetcher.didFailUpstreamNetwork(for: registration.id)
    }

    func stalledAwaitingFirstByte(for url: URL, age: TimeInterval? = nil) async -> Bool {
        guard let registration = registrations[url] else { return false }
        return await registration.fetcher.didStallAwaitingFirstByte(for: registration.id, age: age)
    }

    func flushPendingWrites(for identity: RemoteCacheIdentity? = nil) async {
        if let identity {
            await fetchers[identity.key]?.flushEnqueuedWrites()
            return
        }
        for fetcher in fetchers.values {
            await fetcher.flushEnqueuedWrites()
        }
    }

    private func discardUnusedFetcher(_ key: String) {
        guard inUse[key] == nil,
              !registrations.values.contains(where: { $0.descriptor.identity.key == key }) else { return }
        fetchers[key] = nil
    }

    private func finishUsingFetcher(_ key: String) {
        if let count = inUse[key], count > 1 { inUse[key] = count - 1 }
        else { inUse[key] = nil }
        discardUnusedFetcher(key)
    }

    func progress(for identity: RemoteCacheIdentity) async -> AsyncStream<RemoteCacheProgress> {
        let key = identity.key
        let id = UUID()
        let (stream, continuation) = AsyncStream.makeStream(of: RemoteCacheProgress.self,
                                                            bufferingPolicy: .bufferingNewest(1))
        continuation.onTermination = { [weak self] _ in
            Task { await self?.removeObserver(id, for: key) }
        }
        observers[key, default: ProgressObservers(identity: identity)].continuations[id] = continuation
        await publish(for: identity, fetcher: fetchers[key], always: true)
        return stream
    }

    func publishChanges(for identity: RemoteCacheIdentity? = nil) async {
        if let identity {
            await publish(for: identity, fetcher: fetchers[identity.key])
            return
        }
        // A purge or cap change may affect registrations and entries whose local URLs were released.
        for identity in observers.values.map(\.identity) {
            await publish(for: identity, fetcher: fetchers[identity.key])
        }
    }

    private func publish(for identity: RemoteCacheIdentity, fetcher: RemoteRangeFetcher?, always: Bool = false) async {
        guard observers[identity.key] != nil else { return }
        let count: Int64
        if let snapshot = store.displayBytesIfLoaded(for: identity) { count = snapshot }
        else { count = await store.bytesPresent(for: identity) }
        let speed = await fetcher?.speed() ?? 0
        let value = RemoteCacheProgress(bytesPresent: count, totalLength: identity.totalLength, bytesPerSecond: speed)
        deliver(value, for: identity.key, always: always)
    }

    private func deliver(_ value: RemoteCacheProgress, for key: String, always: Bool = false) {
        guard let group = observers[key], always || group.last != value else { return }
        observers[key]?.last = value
        for continuation in group.continuations.values { continuation.yield(value) }
    }

    private func removeObserver(_ id: UUID, for key: String) {
        observers[key]?.continuations[id] = nil
        if observers[key]?.continuations.isEmpty == true { observers[key] = nil }
    }

    /// Prefetch uses a registered persistent source and the same in-flight block map as playback.
    func prefetch(_ range: Range<Int64>, for identity: RemoteCacheIdentity) async -> Bool {
        guard let entry = registrations.first(where: { url, entry in
            !retiring.contains(url) && entry.descriptor.identity.key == identity.key &&
                entry.descriptor.options.persistent && !entry.descriptor.options.cacheOnly
        })?.value, identity.isCacheable, let length = identity.totalLength,
              range.lowerBound >= 0, range.upperBound <= length, !range.isEmpty else { return false }
        inUse[identity.key, default: 0] += 1
        defer { finishUsingFetcher(identity.key) }
        let reader = await Self.begin(entry, priority: .background)
        let succeeded = await withTaskCancellationHandler {
            do {
                let response = try await entry.fetcher.open(reader, method: "GET",
                    rangeHeader: "bytes=\(range.lowerBound)-\(range.upperBound - 1)", range: range)
                guard response.status == 206 else { return false }
                while !Task.isCancelled, try await entry.fetcher.read(reader) != nil {
                    await publish(for: identity, fetcher: entry.fetcher)
                }
                return !Task.isCancelled
            } catch {
                return false
            }
        } onCancel: {
            Task { await entry.fetcher.endReader(reader) }
        }
        await entry.fetcher.endReader(reader)
        await publishChanges()
        guard succeeded else { return false }
        return await store.coveredRanges(for: identity).contains {
            $0.lowerBound <= range.lowerBound && $0.upperBound >= range.upperBound
        }
    }

    private static func begin(_ entry: Registration, priority: RemoteCachePriority,
                              acknowledgeDelivery: Bool = false,
                              transcriptionScope: RemoteCacheHostScheduler.TranscriptionScope? = nil) async -> UUID {
        let descriptor = entry.descriptor
        return await entry.fetcher.beginReader(upstream: descriptor.upstream, refresh: descriptor.refresh,
            priority: priority, persistent: descriptor.options.persistent, cacheOnly: descriptor.options.cacheOnly,
            contentTypeHint: descriptor.contentType, acknowledgeDelivery: acknowledgeDelivery,
            registrationID: entry.id, exclusivePlayer: descriptor.isExclusivePlayer,
            transcriptionScope: !descriptor.options.cacheOnly && priority == .background ? transcriptionScope : nil)
    }

    private static func serve(_ request: RemoteCacheHTTPServer.Request, on connection: NWConnection,
                              entry: Registration, clock: @escaping RemoteRangeFetcher.Clock,
                              progress: @escaping @Sendable (Bool) async -> Void) async -> Bool {
        typealias HTTP = RemoteCacheHTTPServer
        let identity = entry.descriptor.identity
        let length = identity.isCacheable ? identity.totalLength : nil
        let parsed = request.range.flatMap(HTTP.ByteRange.init)
        var range: Range<Int64>?
        if let length {
            range = request.range == nil ? 0..<length : parsed?.resolve(length: length)
        }
        if request.hasMultipleRanges || (request.range != nil && (parsed == nil || (length != nil && range == nil))) {
            let contentRange = length.map { "bytes */\($0)" }
            _ = await HTTP.send(HTTP.head(status: 416, length: 0, contentRange: contentRange,
                                          acceptsRanges: length != nil), on: connection, final: true)
            return false
        }

        let fetcher = entry.fetcher
        let reader = await begin(entry, priority: entry.descriptor.options.priority, acknowledgeDelivery: true,
                                 transcriptionScope: entry.descriptor.transcriptionScope)
        // Publish only the newest observation, asynchronously, never in the byte delivery critical path.
        let pulses = AsyncStream.makeStream(of: Void.self, bufferingPolicy: .bufferingNewest(1))
        var sampler: Task<Void, Never>?
        let reusable = await withTaskCancellationHandler {
            var wroteHead = false
            do {
                try Task.checkCancellation()
                let response = try await fetcher.open(reader, method: request.method, rangeHeader: request.range, range: range)
                try Task.checkCancellation()
                let keep = request.allowsReuse && (response.status == 200 || response.status == 206) &&
                    response.contentLength.map { $0 >= 0 } == true
                let head = HTTP.head(status: response.status, length: response.contentLength,
                    contentRange: response.contentRange, contentType: response.contentType ?? entry.descriptor.contentType,
                    acceptsRanges: response.acceptsRanges, keepAlive: keep)
                let headOnly = request.method == "HEAD" || response.contentLength == 0
                wroteHead = true
                guard await HTTP.send(head, on: connection, final: headOnly && !keep) else { return false }
                if headOnly { return keep }
                var sent: Int64 = 0
                var gate = DeliveryProgressGate()
                while !Task.isCancelled, let bytes = try await fetcher.read(reader) {
                    guard !bytes.isEmpty else { continue }
                    // Never write the beginning of a second HTTP message into the first response body.
                    let (after, overflow) = sent.addingReportingOverflow(Int64(bytes.count))
                    guard !overflow, response.contentLength.map({ after <= $0 }) ?? true else { return false }
                    guard await HTTP.send(bytes, on: connection) else { return false }
                    sent = after
                    await fetcher.didHandOff(reader, count: bytes.count)
                    if gate.admit(clock()) {
                        if sampler == nil { sampler = Task { for await _ in pulses.stream { await progress(false) } } }
                        pulses.continuation.yield(())
                    }
                }
                guard !Task.isCancelled else { return false }
                if keep { return response.contentLength == sent }
                _ = await HTTP.send(nil, on: connection, final: true)
                return false
            } catch {
                if !Task.isCancelled {
                    _ = await HTTP.send(wroteHead ? nil : HTTP.head(status: 502, length: 0), on: connection, final: true)
                }
                return false
            }
        } onCancel: {
            Task { await fetcher.endReader(reader) }
        }
        pulses.continuation.finish()
        await sampler?.value
        await fetcher.endReader(reader)
        await progress(true)
        return reusable
    }

    struct DeliveryProgressGate {
        private var last: TimeInterval?
        mutating func admit(_ time: TimeInterval) -> Bool {
            if let last, time >= last, time - last < 0.25 { return false }
            last = time
            return true
        }
    }
}
