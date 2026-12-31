import Foundation

enum RemoteCachePriority: Int, Sendable {
    case background, player
}

/// Bitrate-scaled disk read-ahead horizon for a persistent sequential player run.
struct RemotePlaybackReadAhead: Sendable, Equatable {
    /// Default read-ahead horizon in seconds of media beyond mpv's read cursor when a bitrate is known.
    static let defaultTargetSeconds: TimeInterval = 180
    /// Upper bound on automatic read-ahead horizon (1 GiB) so one file does not monopolise the cache.
    static let defaultMaximumBytes: Int64 = 1024 * 1024 * 1024
    /// Upper bound for an explicit user-triggered "buffer ahead, then play" request (2 GiB).
    static let bufferAheadMaximumBytes: Int64 = 2 * 1024 * 1024 * 1024

    let bitrateBitsPerSecond: Double
    let targetSeconds: TimeInterval
    let maximumBytes: Int64

    init?(bitrateBitsPerSecond: Double,
          targetSeconds: TimeInterval = RemotePlaybackReadAhead.defaultTargetSeconds,
          maximumBytes: Int64 = RemotePlaybackReadAhead.defaultMaximumBytes) {
        guard bitrateBitsPerSecond.isFinite, bitrateBitsPerSecond > 0,
              targetSeconds.isFinite, targetSeconds > 0,
              maximumBytes > 0 else { return nil }
        self.bitrateBitsPerSecond = bitrateBitsPerSecond
        self.targetSeconds = targetSeconds
        self.maximumBytes = maximumBytes
    }

    /// Set the existing sequential run's horizon, not a second speculative range request.
    static func initial(persistent: Bool, totalLength: Int64?, knownBitrate: Double?) -> Self? {
        guard persistent else { return nil }
        if let knownBitrate, let measured = Self(bitrateBitsPerSecond: knownBitrate) { return measured }
        guard let totalLength, totalLength >= 2 * 1024 * 1024 * 1024 else { return nil }
        return Self(bitrateBitsPerSecond: 40_000_000, targetSeconds: 30)
    }

    /// Once clamped, a changing decoder bitrate often describes the same horizon. For estimates
    /// taken from the live stream, tolerate 5% jitter around the last applied horizon; an actual
    /// size/duration estimate is exact and should not be throttled.
    func needsAutomaticUpdate(after old: Self?, approximate: Bool) -> Bool {
        guard let old else { return true }
        if targetSeconds != old.targetSeconds { return true } // Always replace a startup seed with a measurement.
        let bytes = targetBytes, previous = old.targetBytes
        if bytes == previous { return false }
        return !approximate || max(bytes, previous) - min(bytes, previous) > previous / 20
    }

    var targetBytes: Int64 {
        let raw = (bitrateBitsPerSecond / 8.0) * targetSeconds
        guard !raw.isNaN, raw > 0 else { return 0 }
        if raw >= Double(maximumBytes) { return maximumBytes }
        return Int64(raw.rounded(.up))
    }
}

/// Read-only snapshot of a player run's read-ahead progress ahead of downstream handoff.
struct RemoteReadAheadStatus: Sendable, Equatable {
    let leadBytes: Int64
    let horizonBytes: Int64
    let horizonReached: Bool
    let reachedEOF: Bool
    let diskPersistenceBlocked: Bool
    let failed: Bool
}

/// One scheduler and keep-alive transport per representation. Sequential player demand is served
/// by streaming runs backed by per-run memory, committing complete 1 MiB blocks asynchronously to
/// `RemoteByteStore`. Origins that ignore `Range` (200) or non-cacheable sources use the raw path.
actor RemoteRangeFetcher {
    typealias Refresh = @Sendable () async throws -> RemoteCacheUpstream
    typealias Clock = @Sendable () -> TimeInterval
    typealias Sleeper = @Sendable (Duration) async throws -> Void

    static let defaultSuspensionLimit: Duration = .seconds(20)
    static let defaultGraceDuration: Duration = .seconds(2)
    static let preemptionCloseGrace: Duration = .milliseconds(100)
    static let defaultRetryDelays: [Duration] = [.milliseconds(500), .seconds(2)]
    static let defaultPreHeaderRetryWindow: TimeInterval = 50
    /// How long a player must have waited for the first upstream body byte before an engine failure counts
    /// as a silent-server stall (half of mpv's 60 s network-timeout): a quicker engine failure is some other
    /// problem and still falls back to the direct route.
    static let defaultPlayerStallAge: TimeInterval = 30
    static let defaultRetryRecoveryBytes: Int64 = 4 * 1024 * 1024
    static let speedWindowDuration: TimeInterval = 4
    static let pacingHighWater: Int64 = 16 * 1024 * 1024
    static let pacingLowWater: Int64 = 8 * 1024 * 1024
    static let defaultMaxQueuedWriteBytes: Int64 = 8 * 1024 * 1024
    static let alignLeadLimit: Int64 = 256 * 1024
    static let tailAlignWindow: Int64 = 4 * 1024 * 1024
    static let minTakeoverDistance: Int64 = 256 * 1024
    static let maxTakeoverDistance: Int64 = 4 * 1024 * 1024
    static let backgroundMaxSpan: Int64 = 4 * 1024 * 1024

    private enum AttemptFailure: Error {
        case prematureEOF
    }

    struct Response: Sendable {
        let status: Int
        let contentType: String?
        let contentLength: Int64?
        let contentRange: String?
        let acceptsRanges: Bool
    }

    /// Scheduler events used to synchronize scripted readers.
    enum BlockWait: Sendable {
        case headers(at: Int64)
        case bytes(at: Int64)
    }

    private struct Reader {
        let upstream: RemoteCacheUpstream
        let refresh: Refresh?
        let priority: RemoteCachePriority
        let cacheOnly: Bool
        let transcriptionScope: RemoteCacheHostScheduler.TranscriptionScope?
        let lease: RemoteByteStore.Lease?
        let contentTypeHint: String?
        let acknowledgeDelivery: Bool
        let registrationID: UUID?
        var range: Range<Int64>?
        var cursor: Int64 = 0
        var handed: Int64 = 0
        var ranged = false
        var headCommitted = false
        var awaitingFirstByte = false
        var waitingForBytes = false
        /// Only while a raw (non-range) GET is asking the transport for headers or body bytes.
        var rawRequestBeganAt: TimeInterval?
        var rawWaitSince: TimeInterval?
        /// Earliest time this reader (as opposed to an older reader sharing the run) could have waited.
        var meterJoinedAt: TimeInterval = 0
        var run: UUID?
        var raw: RawBody?
        var stretchEnd: Int64?
    }

    private struct RawBody {
        let exchange: RemoteCacheHTTPExchange
        let output: Range<Int64>?
        let stageLength: Int64?
        var remaining: Int64?
        var offset: Int64 = 0
        var staged = Data()
    }

    private struct PlayerGrace {
        let registrationID: UUID?
        let timer: Task<Void, Never>
    }

    private enum PacingStop { case horizon, memory }

    private final class Run {
        let id = UUID()
        let priority: RemoteCachePriority
        let transcriptionScope: RemoteCacheHostScheduler.TranscriptionScope?
        let persistent: Bool
        let start: Int64
        let total: Int64
        let requestedAt: TimeInterval
        /// Start of the current uninterrupted demand. Kept across retries; deliberately parked runs do not wait.
        var readWaitSince: TimeInterval?
        var limit: Int64
        let openEnded: Bool
        var registrationID: UUID?
        var upstream: RemoteCacheUpstream
        var refresh: Refresh?
        var lease: RemoteByteStore.Lease?
        var owners: Set<UUID>
        var primaryOwner: UUID
        var position: Int64
        var firstHeld: Int64
        var buffers: [Int64: Data] = [:]
        var headers: Response?
        var exchange: RemoteCacheHTTPExchange?
        var requestHandle: RemoteCacheRequestHandle?
        var task: Task<Void, Never>?
        var suspensionTimer: Task<Void, Never>?
        var suspensionTimerToken: UUID?
        var graceTimer: Task<Void, Never>?
        var graceTimerToken: UUID?
        var resumeParkedTimer: Task<Void, Never>?
        var resumeParkedTimerToken: UUID?
        var pacingStop: PacingStop?
        var pacingSuspended: Bool { pacingStop != nil }
        var writeQueuePaused = false
        var suspendedByGrace = false
        var preemptedBy: Set<UUID> = []
        var wasSuspended = false
        var awaitingPostResumeByte = false
        var suspendedTimedOut = false
        var awaitingFirstByte = false
        var finished = false
        var canStore = false
        var wholeBlockStorable = true
        var persistedBlocks: Set<Int64> = []
        var diskPersistenceBlocked = false
        var hasSeenResponse = false
        var seenETag: String?
        var seenLastModified: Int64?
        var failure: RemoteCacheFetchError?
        var fallback: RemoteCacheHTTPExchange?
        var fallbackOwner: UUID?
        var claimedBlock: Int64?
        var rateBytes: Int64 = 0
        var activeDuration: TimeInterval = 0
        var activeSegmentStart: TimeInterval?

        var isSuspended: Bool { pacingSuspended || writeQueuePaused || suspendedByGrace || !preemptedBy.isEmpty }

        var currentPreemptionKind: RemoteCacheHostScheduler.PreemptionKind {
            if priority == .background { return .background }
            if owners.isEmpty { return .suspendedOrphanRun }
            if isSuspended { return .suspendedOwnedRun }
            return .activePlayer
        }

        init(owner: UUID, reader: Reader, start: Int64, total: Int64, limit: Int64, openEnded: Bool, requestedAt: TimeInterval) {
            self.primaryOwner = owner
            self.owners = [owner]
            self.priority = reader.priority
            self.transcriptionScope = reader.transcriptionScope
            self.persistent = reader.lease != nil
            self.registrationID = reader.registrationID
            self.upstream = reader.upstream
            self.refresh = reader.refresh
            self.start = start
            self.position = start
            self.firstHeld = start
            self.total = total
            self.requestedAt = requestedAt
            self.limit = limit
            self.openEnded = openEnded
        }
    }

    private struct WriteJob {
        let id: UUID
        let seq: UInt64
        let offset: Int64
        let data: Data
        let contentType: String?
        let lease: RemoteByteStore.Lease
        let registrationID: UUID?
        let task: Task<Void, Never>
    }

    private struct SpeedWindow {
        let window: TimeInterval
        // Keep the first marked demand until this meter is reset. Once a
        // window of time is known, an empty sample array is a quiet interval,
        // not another fresh start with a fraction-of-a-second denominator.
        private var activeSince: TimeInterval?
        private(set) var lastByteAt: TimeInterval?
        private var samples: [(time: TimeInterval, bytes: Int64)] = []

        init(window: TimeInterval = RemoteRangeFetcher.speedWindowDuration) {
            self.window = window
        }

        mutating func reset() {
            activeSince = nil
            lastByteAt = nil
            samples.removeAll()
        }

        mutating func markStart(at now: TimeInterval) {
            prune(now: now)
            if activeSince == nil { activeSince = now }
        }

        mutating func record(_ count: Int, at now: TimeInterval) {
            guard count > 0 else { return }
            lastByteAt = now
            prune(now: now)
            if activeSince == nil { activeSince = now }
            let delta = Int64(count)
            if let last = samples.last, last.time == now {
                samples[samples.count - 1].bytes += delta
            } else {
                samples.append((now, delta))
            }
        }

        mutating func bytesPerSecond(at now: TimeInterval) -> Double {
            prune(now: now)
            guard !samples.isEmpty, let start = activeSince else { return 0 }
            let elapsed = now - start
            guard elapsed > 0 else { return 0 }
            let span = min(window, elapsed)
            let total = samples.reduce(Int64(0)) { $0 + $1.bytes }
            return Double(total) / span
        }

        private mutating func prune(now: TimeInterval) {
            let cutoff = now - window
            // Evict the same contiguous prefix in one shift when a burst ages out.
            var expired = 0
            while expired < samples.count, samples[expired].time <= cutoff {
                expired += 1
            }
            if expired > 0 { samples.removeFirst(expired) }
        }
    }

    private struct Renewal {
        let id: UUID
        let original: RemoteCacheUpstream
        let attempted: RemoteCacheUpstream
        let task: Task<Void, Never>
        var waiters: [UUID: CheckedContinuation<RemoteCacheUpstream, Error>] = [:]
        var result: RemoteCacheUpstream?
    }

    private let identity: RemoteCacheIdentity
    private let store: RemoteByteStore
    private let transport: RemoteCacheHTTPTransport
    private let clock: Clock
    private let onBlockWait: (@Sendable (BlockWait) -> Void)?
    private let onPacing: (@Sendable (Int64, Int64) -> Void)?
    private let onBeforeStoreWrite: (@Sendable (Int64) async -> Void)?
    private let suspensionLimit: Duration
    private let graceDuration: Duration
    private let retryDelays: [Duration]
    private let preHeaderRetryWindow: TimeInterval
    private let playerStallAge: TimeInterval
    private let retryRecoveryBytes: Int64
    private let sleep: Sleeper
    private let timerSleep: Sleeper
    struct Pacing: Equatable, Sendable {
        let highWater: Int64
        let lowWater: Int64
        let writeQueue: Int64
        static let quarkFS = Self(highWater: 64 << 20, lowWater: 32 << 20, writeQueue: 32 << 20)
    }
    private(set) var pacing: Pacing
    private var pacingHighWater: Int64 { pacing.highWater }
    private var pacingLowWater: Int64 { pacing.lowWater }
    private var maxQueuedWriteBytes: Int64 { pacing.writeQueue }

    // A cache-only registration may have created this shared fetcher before the player arrived.
    func useQuarkFSPlaybackPacing() { pacing = .quarkFS }
    private var readAhead: RemotePlaybackReadAhead?
    /// True from a refused store write (full, read-only, free-space floor, history off) until the next one that lands: while it holds, bytes
    /// that were not stored cannot be read back, so the look-ahead trigger stays at the legacy window.
    private var storeRefusedLastWrite = false
    private var readers: [UUID: Reader] = [:]
    private var runs: [UUID: Run] = [:]
    private var playerGraceTokens: [UUID: PlayerGrace] = [:]
    private var retiredRegistrations: Set<UUID> = []
    private var invalidated = false
    // A declared DAV version can differ from the HTTP ETag. Compare verified helper body tags
    // with one another across independent seeks, never with PROPFIND or a CDN's validator.
    private var quarkFSBodyTag: Data?
    private var renewals: [Renewal] = []
    private var writes: [Int64: WriteJob] = [:]
    private var queuedWriteBytes: Int64 = 0
    private var knownContentType: String?
    private var writeTail: (id: UUID, task: Task<Void, Never>)?
    private var writeSeq: UInt64 = 0
    private var endingReaders: [UUID: (registrationID: UUID?, task: Task<Void, Never>)] = [:]
    private var pendingLeaseReleases: [UUID: (registrationID: UUID?, task: Task<Void, Never>)] = [:]
    private var waiters: [UUID: CheckedContinuation<Void, Never>] = [:]
    private var revision: UInt64 = 0
    private var speedWindow = SpeedWindow()
    // A cached identity may serve overlapping playback registrations and background readers. Only
    // bytes received while that registration owns a read belong to its playback telemetry.
    private var meterIDs: [URL: UUID] = [:]
    private var playerWindows: [UUID: SpeedWindow] = [:]

    private var deliveredBytes: Int64 = 0
    private var deliveredPrefix = false
    private var fallbackEarlyBodyEnd = false
    private var earlyBodyEnds: Set<UUID> = []
    private var quarkFSReadRefusals: Set<UUID> = []
    private var playerUpstreamNetworkFailure: RemoteCacheFetchError?
    private var upstreamNetworkFailures: [UUID: RemoteCacheFetchError] = [:]
    /// Since when (fetcher clock) a player has been waiting for the first upstream body byte, per registration.
    private var playerAwaitingFirstByteSince: [UUID: TimeInterval] = [:]
    private var fallbackPlayerAwaitingFirstByteSince: TimeInterval?

    init(identity: RemoteCacheIdentity, store: RemoteByteStore,
         clock: @escaping Clock = { ProcessInfo.processInfo.systemUptime },
         transport: RemoteCacheHTTPTransport = .live(),
         onBlockWait: (@Sendable (BlockWait) -> Void)? = nil,
         onPacing: (@Sendable (Int64, Int64) -> Void)? = nil,
         onBeforeStoreWrite: (@Sendable (Int64) async -> Void)? = nil,
         suspensionLimit: Duration = RemoteRangeFetcher.defaultSuspensionLimit,
         graceDuration: Duration = RemoteRangeFetcher.defaultGraceDuration,
         retryDelays: [Duration] = RemoteRangeFetcher.defaultRetryDelays,
         preHeaderRetryWindow: TimeInterval = RemoteRangeFetcher.defaultPreHeaderRetryWindow,
         playerStallAge: TimeInterval = RemoteRangeFetcher.defaultPlayerStallAge,
         retryRecoveryBytes: Int64 = RemoteRangeFetcher.defaultRetryRecoveryBytes,
         sleep: @escaping Sleeper = { try await Task.sleep(for: $0) },
         timerSleep: @escaping Sleeper = { try await Task.sleep(for: $0) },
         pacingHighWater: Int64 = RemoteRangeFetcher.pacingHighWater,
         pacingLowWater: Int64 = RemoteRangeFetcher.pacingLowWater,
         maxQueuedWriteBytes: Int64 = RemoteRangeFetcher.defaultMaxQueuedWriteBytes,
         readAhead: RemotePlaybackReadAhead? = nil) {
        self.identity = identity
        self.store = store
        self.clock = clock
        self.transport = transport
        self.onBlockWait = onBlockWait
        self.onPacing = onPacing
        self.onBeforeStoreWrite = onBeforeStoreWrite
        self.suspensionLimit = suspensionLimit
        self.graceDuration = graceDuration
        self.retryDelays = retryDelays
        self.preHeaderRetryWindow = preHeaderRetryWindow
        self.playerStallAge = max(0, playerStallAge)
        self.retryRecoveryBytes = max(1, retryRecoveryBytes)
        self.sleep = sleep
        self.timerSleep = timerSleep
        self.pacing = Pacing(highWater: max(1, pacingHighWater),
                             lowWater: max(0, min(pacingLowWater, max(1, pacingHighWater))),
                             writeQueue: max(1, maxQueuedWriteBytes))
        self.readAhead = readAhead
    }

    deinit {
        for renewal in renewals { renewal.task.cancel() }
        for (id, entry) in playerGraceTokens {
            entry.timer.cancel()
            transport.unregisterPlayer(id)
        }
        for (id, reader) in readers where reader.priority == .player && !reader.cacheOnly {
            transport.unregisterPlayer(id)
        }
        for run in runs.values {
            run.graceTimer?.cancel()
            run.suspensionTimer?.cancel()
            run.resumeParkedTimer?.cancel()
            run.task?.cancel()
            run.requestHandle?.cancel()
            run.exchange?.cancel()
            run.fallback?.cancel()
            if run.awaitingFirstByte { transport.endPlayerFirstByteWait(run.id) }
        }
    }

    func beginReader(upstream: RemoteCacheUpstream, refresh: Refresh? = nil,
                     priority: RemoteCachePriority = .player, persistent: Bool = true,
                     cacheOnly: Bool = false, contentTypeHint: String? = nil,
                     acknowledgeDelivery: Bool = false, registrationID: UUID? = nil,
                     exclusivePlayer: Bool = false,
                     transcriptionScope: RemoteCacheHostScheduler.TranscriptionScope? = nil) async -> UUID {
        let id = UUID()
        let lease = identity.isCacheable && persistent && !invalidated ? await store.pin(identity) : nil
        readers[id] = Reader(upstream: upstream, refresh: refresh, priority: priority, cacheOnly: cacheOnly,
                             transcriptionScope: transcriptionScope, lease: lease, contentTypeHint: contentTypeHint,
                             acknowledgeDelivery: acknowledgeDelivery, registrationID: registrationID,
                             meterJoinedAt: clock())
        if priority == .player && !cacheOnly {
            let exclusive = exclusivePlayer || upstream.authorize?.quarkFSReadScope != nil
            transport.registerPlayer(id, at: upstream.url, exclusive: exclusive)
        }
        return id
    }

    func endReader(_ id: UUID) async {
        guard let reader = readers.removeValue(forKey: id) else {
            if let pending = endingReaders[id] { await pending.task.value }
            return
        }
        let retired = reader.registrationID.map { retiredRegistrations.contains($0) } ?? false
        reader.raw?.exchange.cancel()
        clearPreemption(by: id)
        if let runID = reader.run, let run = runs[runID] {
            detach(id, from: run, preserveGrace: !retired)
        }
        if let regID = reader.registrationID, retired,
           !readers.values.contains(where: { $0.registrationID == regID }) {
            retiredRegistrations.remove(regID)
        }
        if reader.priority == .player && !reader.cacheOnly {
            if !retired && graceDuration > .zero {
                schedulePlayerGrace(for: id, registrationID: reader.registrationID)
            } else {
                transport.unregisterPlayer(id)
            }
        }
        cleanupIdleRenewals()
        syncAllTimers()
        signal()
        if let lease = reader.lease {
            let regID = reader.registrationID
            let cleanup = Task {
                await self.flushEnqueuedWrites(for: regID, lease: lease)
                await self.store.unpin(lease)
                self.endingReaders[id] = nil
            }
            endingReaders[id] = (regID, cleanup)
            await cleanup.value
        }
    }

    /// Cancels grace runs and player-priority grace tokens for `registrationID` (or all when nil).
    /// Note (core:N2): cancelled orphan pumps are not awaited here because a transport may unwind
    /// asynchronously; an orphan already inside `store.pin` unpins immediately on return and cannot
    /// write, deliver, hold a permit, or record failure state for the retired registration.
    func unregister(_ registrationID: UUID? = nil) async {
        if let registrationID, readers.values.contains(where: { $0.registrationID == registrationID }) {
            retiredRegistrations.insert(registrationID)
        }
        let orphanRuns = runs.values.filter { run in
            run.owners.isEmpty && (registrationID == nil || run.registrationID == registrationID)
        }
        var leasesToUnpin: [RemoteByteStore.Lease] = []
        for run in orphanRuns {
            if let lease = remove(run, releaseLeaseImmediately: false) {
                leasesToUnpin.append(lease)
            }
        }
        let tokens = playerGraceTokens.compactMap { id, entry -> UUID? in
            (registrationID == nil || entry.registrationID == registrationID) ? id : nil
        }
        for token in tokens {
            if let entry = playerGraceTokens.removeValue(forKey: token) {
                entry.timer.cancel()
                transport.unregisterPlayer(token)
            }
        }
        if let registrationID {
            if let url = meterIDs.first(where: { $0.value == registrationID })?.key { meterIDs.removeValue(forKey: url) }
            playerWindows.removeValue(forKey: registrationID)
            earlyBodyEnds.remove(registrationID)
            quarkFSReadRefusals.remove(registrationID)
            upstreamNetworkFailures.removeValue(forKey: registrationID)
            playerAwaitingFirstByteSince.removeValue(forKey: registrationID)
        } else {
            meterIDs.removeAll()
            playerWindows.removeAll()
            quarkFSReadRefusals.removeAll()
            earlyBodyEnds.removeAll()
            fallbackEarlyBodyEnd = false
            upstreamNetworkFailures.removeAll()
            playerUpstreamNetworkFailure = nil
            playerAwaitingFirstByteSince.removeAll()
            fallbackPlayerAwaitingFirstByteSince = nil
        }
        cleanupIdleRenewals()
        signal()
        await flushEnqueuedWrites(for: registrationID)
        for lease in leasesToUnpin {
            await store.unpin(lease)
        }
        while true {
            let readerTasks = endingReaders.values.compactMap { entry -> Task<Void, Never>? in
                (registrationID == nil || entry.registrationID == registrationID) ? entry.task : nil
            }
            let leaseTasks = pendingLeaseReleases.values.compactMap { entry -> Task<Void, Never>? in
                (registrationID == nil || entry.registrationID == registrationID) ? entry.task : nil
            }
            let pending = readerTasks + leaseTasks
            if pending.isEmpty { break }
            for task in pending { await task.value }
        }
    }

    private func schedulePlayerGrace(for id: UUID, registrationID: UUID?) {
        let limit = graceDuration
        let sleepFn = timerSleep
        let timer = Task { [weak self] in
            do { try await sleepFn(limit) } catch { return }
            await self?.expirePlayerGrace(id)
        }
        playerGraceTokens[id] = PlayerGrace(registrationID: registrationID, timer: timer)
    }

    private func expirePlayerGrace(_ id: UUID) {
        guard playerGraceTokens.removeValue(forKey: id) != nil else { return }
        transport.unregisterPlayer(id)
    }

    private func cleanupIdleRenewals() {
        if readers.values.allSatisfy(\.cacheOnly) && runs.isEmpty {
            for renewal in renewals where renewal.result == nil {
                renewal.task.cancel()
                for waiter in renewal.waiters.values { waiter.resume(throwing: CancellationError()) }
            }
            renewals.removeAll { $0.result == nil }
            speedWindow.reset()
        }
    }

    func speed() -> Double { speedWindow.bytesPerSecond(at: clock()) }

    private var readObservationSequence: UInt64 = 0
    struct ReadMeasurement: Sendable {
        let sequence: UInt64
        let bytesPerSecond: Double
        let waitingSince: TimeInterval?
        var sampledAt: TimeInterval? = nil
    }

    func registerReadMeter(_ id: UUID, for url: URL) {
        meterIDs[url] = id
        playerWindows[id] = SpeedWindow()
    }

    /// Unscoped calls are for a standalone fetcher. Playback always identifies its own registration.
    /// One actor turn; no store/transport calls, no requests, and no updates to transport control.
    func readMeasurement(for url: URL? = nil) -> ReadMeasurement {
        readObservationSequence &+= 1
        let now = clock()
        let registration = url.flatMap { meterIDs[$0] }
        if url != nil && registration == nil {
            return ReadMeasurement(sequence: readObservationSequence, bytesPerSecond: 0, waitingSince: nil, sampledAt: now)
        }
        let rate: Double, lastByte: TimeInterval?
        if let registration {
            rate = playerWindows[registration]?.bytesPerSecond(at: now) ?? 0
            lastByte = playerWindows[registration]?.lastByteAt
        } else {
            rate = speedWindow.bytesPerSecond(at: now)
            lastByte = speedWindow.lastByteAt
        }
        var since: TimeInterval?
        for run in runs.values where run.priority == .player && !run.finished && !run.suspendedTimedOut
            && !run.isSuspended && run.failure == nil && run.fallback == nil && !run.owners.isEmpty && run.position < run.limit {
            guard let demand = run.readWaitSince else { continue }
            var start = demand
            if let registration {
                var joined: TimeInterval?
                for owner in run.owners {
                    guard let r = readers[owner], r.priority == .player, !r.cacheOnly, r.registrationID == registration else { continue }
                    joined = min(joined ?? r.meterJoinedAt, r.meterJoinedAt)
                }
                guard let joined else { continue }
                start = max(start, joined)
            }
            since = min(since ?? start, start)
        }
        for reader in readers.values where reader.priority == .player && !reader.cacheOnly
            && (registration == nil || reader.registrationID == registration) {
            if let start = reader.rawWaitSince { since = min(since ?? start, start) }
        }
        let start = since.map { max($0, lastByte ?? $0) }
        return ReadMeasurement(sequence: readObservationSequence, bytesPerSecond: rate, waitingSince: start, sampledAt: now)
    }

    /// Update only registered players which share this actual upstream transfer. The usual single-owner
    /// case allocates nothing. The independent transfer/scheduler estimator is left untouched.
    private func noteWindow(_ bytes: Int?, for reader: Reader?, at now: TimeInterval) {
        guard let reader, reader.priority == .player, !reader.cacheOnly, let id = reader.registrationID else { return }
        if let bytes { playerWindows[id]?.record(bytes, at: now) }
        else { playerWindows[id]?.markStart(at: now) }
    }

    private func noteWindow(_ bytes: Int?, for run: Run, at now: TimeInterval) {
        if run.owners.count == 1, let owner = run.owners.first {
            noteWindow(bytes, for: readers[owner], at: now)
        } else {
            var credited: Set<UUID> = []
            for owner in run.owners {
                guard let reader = readers[owner], reader.priority == .player, !reader.cacheOnly,
                      let id = reader.registrationID, credited.insert(id).inserted else { continue }
                noteWindow(bytes, for: reader, at: now)
            }
        }
    }

    func didEndBodyEarly(for registrationID: UUID? = nil) -> Bool {
        guard !deliveredPrefix else { return false }
        if let registrationID { return earlyBodyEnds.contains(registrationID) }
        return fallbackEarlyBodyEnd || !earlyBodyEnds.isEmpty
    }

    func didFailUpstreamNetwork(for registrationID: UUID? = nil) -> RemoteCacheFetchError? {
        if let registrationID, quarkFSReadRefusals.contains(registrationID) { return .quarkFSReadRefused }
        guard !deliveredPrefix else { return nil }
        if let registrationID { return upstreamNetworkFailures[registrationID] }
        return playerUpstreamNetworkFailure
    }

    /// True when a player of this registration has waited at least `playerStallAge` for the first upstream
    /// body byte and none has arrived (no HTTP error, no network failure, no HEAD/probe answer either).
    /// The flag is fetcher-wide in one respect: a body byte that any registration of this origin
    /// receives ends the wait of every registration.
    /// `age` overrides `playerStallAge` for one query (the coordinator asks sooner for an engine whose own
    /// open gives up before the default age).
    func didStallAwaitingFirstByte(for registrationID: UUID? = nil, age: TimeInterval? = nil) -> Bool {
        guard !deliveredPrefix else { return false }
        let since: TimeInterval?
        if let registrationID {
            since = playerAwaitingFirstByteSince[registrationID]
        } else {
            since = ([fallbackPlayerAwaitingFirstByteSince].compactMap { $0 } + Array(playerAwaitingFirstByteSince.values)).min()
        }
        guard let since else { return false }
        return clock() - since >= max(0, age ?? playerStallAge)
    }

    private func notePlayerAwaitingFirstByte(priority: RemoteCachePriority, registrationID: UUID?) {
        guard priority == .player, !deliveredPrefix, deliveredBytes == 0 else { return }
        if let registrationID, retiredRegistrations.contains(registrationID) { return }
        if let registrationID {
            if playerAwaitingFirstByteSince[registrationID] == nil { playerAwaitingFirstByteSince[registrationID] = clock() }
        } else if fallbackPlayerAwaitingFirstByteSince == nil {
            fallbackPlayerAwaitingFirstByteSince = clock()
        }
    }

    private func clearPlayerAwaitingFirstByte(registrationID: UUID?) {
        if let registrationID { playerAwaitingFirstByteSince.removeValue(forKey: registrationID) }
        else { fallbackPlayerAwaitingFirstByteSince = nil }
    }

    private func noteDeliveredBytes(_ count: Int, complete: Bool = false) {
        guard count > 0 || complete else { return }
        deliveredBytes = deliveredBytes > Int64.max - Int64(count) ? Int64.max : deliveredBytes + Int64(count)
        if deliveredBytes > 0 {
            playerAwaitingFirstByteSince.removeAll()
            fallbackPlayerAwaitingFirstByteSince = nil
        }
        if deliveredBytes >= 4 || (complete && deliveredBytes > 0) {
            deliveredPrefix = true
            fallbackEarlyBodyEnd = false
            earlyBodyEnds.removeAll()
            playerUpstreamNetworkFailure = nil
            upstreamNetworkFailures.removeAll()
        }
    }

    private func noteEarlyBodyEnd(registrationID: UUID?) {
        guard !Task.isCancelled, !deliveredPrefix else { return }
        if let registrationID, retiredRegistrations.contains(registrationID) { return }
        if let registrationID { earlyBodyEnds.insert(registrationID) }
        else { fallbackEarlyBodyEnd = true }
    }

    /// failures:F8: only `.player` priority requests may record an upstream network failure for
    /// playback; `.background` readers never suppress the player's direct fallback.
    private func noteUpstreamNetworkFailure(_ failure: RemoteCacheFetchError,
                                            priority: RemoteCachePriority,
                                            registrationID: UUID?) {
        guard !Task.isCancelled, priority == .player, !deliveredPrefix,
              failure == .timedOut || failure == .upstream else { return }
        if let registrationID, retiredRegistrations.contains(registrationID) { return }
        playerUpstreamNetworkFailure = failure
        if let registrationID { upstreamNetworkFailures[registrationID] = failure }
    }

    /// Active runs still awaiting upstream headers (for synchronized test inspection).
    func waitingBlockCount() -> Int { runs.values.filter { !$0.finished && $0.headers == nil }.count }

    /// Current bytes held in the in-memory store write queue (for test verification of M3 pacing).
    func pendingWriteBytesCount() -> Int64 { queuedWriteBytes }

    private var activePlayerRun: Run? {
        runs.values.lazy.filter { !$0.owners.isEmpty && $0.priority == .player }
            .max { $0.requestedAt < $1.requestedAt }
    }

    /// Bytes between the upstream body cursor and acknowledged downstream delivery.
    func sequentialLeadBytes() -> Int64? {
        let run = activePlayerRun
        guard let run, let anchor = pacingAnchor(for: run) else { return nil }
        return max(0, run.position - anchor)
    }

    /// The read-ahead horizon currently configured on this fetcher.
    func currentReadAhead() -> RemotePlaybackReadAhead? { readAhead }

    /// Bytes the active player run holds in memory (its unevicted blocks and the partial block): the resident-memory bound of a disk read-ahead.
    func heldBufferBytes() -> Int64? {
        let run = activePlayerRun
        return run.map { $0.buffers.values.reduce(Int64(0)) { $0 + Int64($1.count) } }
    }

    /// Updates the disk-backed read-ahead horizon for persistent player runs of this file.
    func setReadAhead(_ readAhead: RemotePlaybackReadAhead?) {
        self.readAhead = readAhead
        for run in runs.values where !run.finished {
            evictConsumedBlocks(of: run)
            if let stop = beginPacingStopIfNeeded(run) {
                syncSuspensionState(run)
                if stop.publish { onPacing?(run.position, stop.anchor) }
            } else {
                resumeIfBelowLowWater(run)
            }
        }
        signal()
    }

    /// Read-only status of the active player run's read-ahead progress and horizon completion.
    func readAheadStatus() -> RemoteReadAheadStatus? {
        let run = activePlayerRun
        guard let run, let anchor = pacingAnchor(for: run) else { return nil }
        let lead = max(0, run.position - anchor)
        let horizon = diskHorizonHighWater(for: run)
        let reachedEOF = run.position >= run.total
        // A run suspended for its memory (16 MiB waiting to be written) is not at its horizon: the lead must have reached it.
        let atHorizon = run.pacingSuspended && lead + extraQueuedWriteBytes(for: run) >= horizon
        let failed = run.failure != nil || run.fallback.map { !(200...299).contains($0.response.statusCode) } == true
        let horizonReached = !failed && (reachedEOF || atHorizon || run.diskPersistenceBlocked
            || (run.finished && run.fallback == nil))
        return RemoteReadAheadStatus(leadBytes: lead, horizonBytes: horizon,
                                     horizonReached: horizonReached, reachedEOF: reachedEOF,
                                     diskPersistenceBlocked: run.diskPersistenceBlocked, failed: failed)
    }

    /// Synchronized timer inspection helpers for deterministic virtual-clock tests (tests:T4).
    func hasPendingGraceTimer() -> Bool { runs.values.contains { !$0.finished && $0.graceTimer != nil } }
    func hasPendingSuspensionTimer() -> Bool { runs.values.contains { !$0.finished && $0.suspensionTimer != nil } }

    /// core:S2: read content-type / block / stretch state from the store's lock-protected snapshot
    /// without queuing behind store writes on the `RemoteByteStore` actor.
    private func fastContentType() async -> String? {
        if let loaded = store.contentTypeIfLoaded(for: identity) { return loaded }
        return await store.contentType(for: identity)
    }

    private func fastHasBlock(at offset: Int64, lease: RemoteByteStore.Lease) async -> Bool {
        if let present = store.hasBlockIfLoaded(at: offset, for: identity, lease: lease) { return present }
        return await store.hasBlock(at: offset, for: identity, lease: lease)
    }

    private func fastPresentStretch(atOrAfter offset: Int64, lease: RemoteByteStore.Lease) async -> Range<Int64>? {
        switch store.presentStretchIfLoaded(atOrAfter: offset, for: identity, lease: lease) {
        case .present(let range): return range
        case .absent: return nil
        case .notLoaded: return await store.presentStretch(atOrAfter: offset, for: identity, lease: lease)
        }
    }

    private func pendingWriteStretch(at offset: Int64, total: Int64) -> Range<Int64>? {
        guard !invalidated, offset >= 0, offset < total else { return nil }
        let first = alignedBlock(offset, total: total)
        guard writes[first.lowerBound] != nil else { return nil }
        var end = first.upperBound
        while end < total {
            let next = alignedBlock(end, total: total)
            guard writes[next.lowerBound] != nil else { break }
            end = next.upperBound
        }
        return first.lowerBound..<end
    }

    private func pendingWriteData(at offset: Int64, upperBound: Int64, total: Int64) -> Data? {
        guard !invalidated, offset >= 0, offset < upperBound, offset < total else { return nil }
        let block = alignedBlock(offset, total: total)
        guard let job = writes[block.lowerBound] else { return nil }
        let startIndex = Int(offset - block.lowerBound)
        guard startIndex >= 0, startIndex < job.data.count else { return nil }
        let count = min(job.data.count - startIndex, Int(upperBound - offset))
        guard count > 0 else { return nil }
        return job.data.subdata(in: startIndex..<(startIndex + count))
    }

    private func canAdoptInitialFallback(for run: Run) -> Bool {
        guard run.position == run.start,
              let reader = readers[run.primaryOwner],
              !reader.headCommitted,
              reader.handed == reader.range?.lowerBound,
              reader.cursor == reader.handed else { return false }
        return true
    }

    func open(_ id: UUID, method: String, rangeHeader: String?, range: Range<Int64>?) async throws -> Response {
        try Task.checkCancellation()
        guard let reader = readers[id] else { throw CancellationError() }
        if reader.cacheOnly {
            let contentType = reader.lease == nil ? nil : await fastContentType()
            guard readers[id] != nil, !Task.isCancelled else { throw CancellationError() }
            if let contentType { knownContentType = contentType }
            let requested = range ?? 0..<0
            readers[id]?.range = requested
            readers[id]?.cursor = requested.lowerBound
            readers[id]?.handed = requested.lowerBound
            readers[id]?.ranged = method == "GET"
            readers[id]?.headCommitted = true
            return Self.rangedResponse(requested, total: identity.totalLength ?? 0, partial: rangeHeader != nil,
                                       contentType: contentType ?? knownContentType ?? reader.contentTypeHint)
        }
        guard identity.isCacheable, !invalidated, let total = identity.totalLength, let range else {
            return try await openRaw(id, method: method, rangeHeader: rangeHeader, range: range)
        }
        if method == "HEAD" {
            let contentType = reader.lease == nil ? nil : await fastContentType()
            guard readers[id] != nil, !Task.isCancelled else { throw CancellationError() }
            if let contentType { knownContentType = contentType }
            let present = reader.lease == nil ? 0 : await store.bytesPresent(for: identity)
            if present > 0 || total == 0 {
                return Self.rangedResponse(range, total: total, partial: rangeHeader != nil,
                                           contentType: contentType ?? knownContentType ?? reader.contentTypeHint)
            }
            return try await probeHead(id, range: range, total: total, rangeHeader: rangeHeader)
        }
        readers[id]?.range = range
        readers[id]?.cursor = range.lowerBound
        readers[id]?.handed = range.lowerBound
        readers[id]?.ranged = true
        readers[id]?.headCommitted = false

        var type = knownContentType ?? reader.contentTypeHint
        if !range.isEmpty {
            let firstBlockStart = alignedBlock(range.lowerBound, total: total).lowerBound
            // M3: serve completed-but-unwritten blocks directly from memory without ever awaiting store.write.
            if reader.lease != nil, let memStretch = pendingWriteStretch(at: range.lowerBound, total: total) {
                let blockType = writes[firstBlockStart]?.contentType ?? type
                if let blockType { knownContentType = blockType }
                noteDeliveredBytes(1, complete: true)
                readers[id]?.headCommitted = true
                readers[id]?.stretchEnd = memStretch.upperBound
                startAfterStretch(memStretch.upperBound, for: id)
                return Self.rangedResponse(range, total: total, partial: rangeHeader != nil, contentType: blockType)
            }
            // M3: if an existing run already holds range.lowerBound in memory with headers ready,
            // attach immediately without waiting on the store actor.
            if let readyRun = bestMemoryRun(at: range.lowerBound, for: reader.priority, transcriptionScope: reader.transcriptionScope) {
                if reader.priority == .player {
                    preemptCompetingPlayerRuns(for: id, at: range.lowerBound, excluding: readyRun.id)
                }
                _ = attachToExistingRun(readyRun, readerID: id)
                type = readyRun.headers?.contentType ?? type
                if let ct = readyRun.headers?.contentType { knownContentType = ct }
                readers[id]?.headCommitted = true
                return Self.rangedResponse(range, total: total, partial: rangeHeader != nil, contentType: type)
            }
            if knownContentType == nil, reader.lease != nil {
                let storedType = await fastContentType()
                guard readers[id] != nil, !Task.isCancelled else { throw CancellationError() }
                if let storedType {
                    knownContentType = storedType
                    type = storedType
                }
            }
            let stretch: Range<Int64>?
            if let lease = reader.lease {
                stretch = await fastPresentStretch(atOrAfter: range.lowerBound, lease: lease)
            } else {
                stretch = nil
            }
            guard readers[id] != nil, !Task.isCancelled else { throw CancellationError() }
            if invalidated { return try await openRaw(id, method: method, rangeHeader: rangeHeader, range: range) }
            if let stretch, stretch.contains(range.lowerBound) {
                // handoff:N6: a reader opening inside a cached stretch that needs no upstream request
                // does not suspend any existing run (startAfterStretch preempts only if it starts a run).
                noteDeliveredBytes(1, complete: true)
                readers[id]?.headCommitted = true
                readers[id]?.stretchEnd = stretch.upperBound
                startAfterStretch(stretch.upperBound, for: id)
            } else if reader.lease != nil, let memStretch = pendingWriteStretch(at: range.lowerBound, total: total) {
                let blockType = writes[firstBlockStart]?.contentType ?? type
                if let blockType { knownContentType = blockType }
                noteDeliveredBytes(1, complete: true)
                readers[id]?.headCommitted = true
                readers[id]?.stretchEnd = memStretch.upperBound
                startAfterStretch(memStretch.upperBound, for: id)
                return Self.rangedResponse(range, total: total, partial: rangeHeader != nil, contentType: blockType)
            } else {
                while true {
                    let run = attachOrStartRun(for: id, at: range.lowerBound, total: total)
                    while run.headers == nil && !run.finished && run.fallback == nil {
                        guard readers[id] != nil else {
                            clearPreemption(by: id)
                            syncAllTimers()
                            throw CancellationError()
                        }
                        onBlockWait?(.headers(at: run.start))
                        do {
                            try await wait(after: revision)
                        } catch {
                            readers[id]?.awaitingFirstByte = false
                            clearPreemption(by: id)
                            syncAllTimers()
                            throw error
                        }
                    }
                    guard readers[id] != nil, !Task.isCancelled else {
                        readers[id]?.awaitingFirstByte = false
                        clearPreemption(by: id)
                        syncAllTimers()
                        throw CancellationError()
                    }
                    if let fallback = run.fallback, run.fallbackOwner == id {
                        run.fallback = nil
                        detach(id, from: run, preserveGrace: false)
                        readers[id]?.awaitingFirstByte = false
                        let adopted = try adoptFallback(fallback, reader: id, range: range, total: total, partial: rangeHeader != nil)
                        if (200...299).contains(adopted.status) {
                            readers[id]?.headCommitted = true
                        } else {
                            clearPreemption(by: id)
                        }
                        syncAllTimers()
                        return adopted
                    }
                    if let headers = run.headers {
                        type = headers.contentType ?? type
                        if let ct = headers.contentType { knownContentType = ct }
                        readers[id]?.headCommitted = true
                        if run.position > range.lowerBound {
                            readers[id]?.awaitingFirstByte = false
                            syncAllTimers()
                        }
                        break
                    }
                    if let error = run.failure {
                        detach(id, from: run, preserveGrace: false)
                        readers[id]?.awaitingFirstByte = false
                        clearPreemption(by: id)
                        syncAllTimers()
                        throw error
                    }
                    let wasSuspendedTimeout = run.suspendedTimedOut
                    detach(id, from: run, preserveGrace: false)
                    // The block may have completed into the in-memory write queue or store while starting.
                    if !invalidated, readers[id]?.lease != nil,
                       let memStretch = pendingWriteStretch(at: range.lowerBound, total: total) {
                        readers[id]?.awaitingFirstByte = false
                        noteDeliveredBytes(1, complete: true)
                        readers[id]?.headCommitted = true
                        readers[id]?.stretchEnd = memStretch.upperBound
                        startAfterStretch(memStretch.upperBound, for: id)
                        syncAllTimers()
                        return Self.rangedResponse(range, total: total, partial: rangeHeader != nil,
                                                   contentType: writes[firstBlockStart]?.contentType ?? type)
                    }
                    if !invalidated, let lease = readers[id]?.lease,
                       let updated = await fastPresentStretch(atOrAfter: range.lowerBound, lease: lease),
                       updated.contains(range.lowerBound) {
                        readers[id]?.awaitingFirstByte = false
                        noteDeliveredBytes(1, complete: true)
                        readers[id]?.headCommitted = true
                        readers[id]?.stretchEnd = updated.upperBound
                        startAfterStretch(updated.upperBound, for: id)
                        syncAllTimers()
                        return Self.rangedResponse(range, total: total, partial: rangeHeader != nil, contentType: type)
                    }
                    if wasSuspendedTimeout && !invalidated && readers[id] != nil && !Task.isCancelled {
                        // core:F7: run expired or was permit-preempted while suspended before headers; retry with a new run.
                        continue
                    }
                    readers[id]?.awaitingFirstByte = false
                    clearPreemption(by: id)
                    syncAllTimers()
                    throw invalidated ? RemoteCacheFetchError.changed : RemoteCacheFetchError.invalidResponse
                }
            }
        } else {
            readers[id]?.headCommitted = true
        }
        return Self.rangedResponse(range, total: total, partial: rangeHeader != nil, contentType: type)
    }

    func didHandOff(_ id: UUID, count: Int) {
        guard let reader = readers[id], count > 0, reader.ranged else { return }
        let handed = reader.handed + Int64(count)
        readers[id]?.handed = handed
        guard let runID = reader.run, let run = runs[runID] else { return }
        evictConsumedBlocks(of: run)
        resumeIfBelowLowWater(run)
    }

    func read(_ id: UUID) async throws -> Data? {
        while let reader = readers[id] {
            try Task.checkCancellation()
            if let raw = reader.raw { return try await readRaw(id, raw: raw, lease: reader.lease) }
            guard reader.ranged, let range = reader.range, let total = identity.totalLength else { return nil }
            let offset = reader.cursor
            // M3: delivery never waits for store.write or the write queue (even at EOF).
            guard offset < range.upperBound else { return nil }
            if invalidated {
                if reader.cacheOnly { return nil }
                throw RemoteCacheFetchError.changed
            }
            let block = alignedBlock(offset, total: total)
            if let runID = reader.run, let run = runs[runID] {
                if offset >= run.firstHeld {
                    if offset < run.position, let data = run.buffers[block.lowerBound] {
                        let bufferStart = max(block.lowerBound, run.start)
                        let startIndex = Int(offset - bufferStart)
                        if startIndex >= 0, startIndex < data.count {
                            let count = min(data.count - startIndex, Int(range.upperBound - offset))
                            return deliver(data.subdata(in: startIndex..<(startIndex + count)), to: id)
                        }
                    }
                    if let fallback = run.fallback, run.fallbackOwner == id {
                        run.fallback = nil
                        detach(id, from: run, preserveGrace: false)
                        let raw = Self.rawResponse(fallback.response)
                        // core:F1: mid-stream read may adopt only a 200 whose length equals total; never stream error bodies.
                        guard fallback.response.statusCode == 200,
                              raw.contentLength == total,
                              Self.identityEncoded(fallback.response) else {
                            fallback.cancel()
                            if [401, 403, 410].contains(fallback.response.statusCode) {
                                throw RemoteCacheFetchError.unauthorized
                            }
                            throw RemoteCacheFetchError.invalidResponse
                        }
                        _ = try adoptFallback(fallback, reader: id, range: offset..<range.upperBound, total: total, partial: true)
                        continue
                    }
                    if let failure = run.failure {
                        detach(id, from: run, preserveGrace: false)
                        throw failure
                    }
                    if !run.finished, offset < run.limit {
                        readers[id]?.waitingForBytes = true
                        syncAllTimers()
                        onBlockWait?(.bytes(at: block.lowerBound))
                        do {
                            try await wait(after: revision)
                        } catch {
                            readers[id]?.waitingForBytes = false
                            syncAllTimers()
                            throw error
                        }
                        readers[id]?.waitingForBytes = false
                        continue
                    }
                    // Run reached its limit, stopped at a cached/competing block, or was quietly
                    // replaced after suspension timeout. Detach and fall through to memory/disk or a new run.
                    detach(id, from: run, preserveGrace: false)
                } else if run.finished,
                          run.failure == nil,
                          run.fallback == nil,
                          run.suspendedTimedOut || run.position >= run.limit,
                          diskHorizonHighWater(for: run) > pacingHighWater,
                          run.position < range.upperBound,
                          !storeRefusedLastWrite,
                          run.firstHeld - reader.handed <= readerLookAheadLowWater(for: reader) {
                    // Only with a disk read-ahead and only for a run that stopped cleanly (without a failure
                    // or fallback; without read-ahead the reader stays attached, as on the baseline). A failed
                    // or fallback run stays attached so its outcome is delivered once when the reader reaches it.
                    // Cleanly finished runs stay attached while at EOF or still above the look-ahead trigger so
                    // an unpersisted partial tail block is not discarded before downstream handoff can commit new blocks.
                    detach(id, from: run, preserveGrace: false)
                }
            }

            // M3: serve completed-but-unwritten blocks straight from memory without awaiting store.write.
            if !reader.cacheOnly, reader.lease != nil,
               let mem = pendingWriteData(at: offset, upperBound: range.upperBound, total: total) {
                var stretchEnd = readers[id]?.stretchEnd
                if stretchEnd.map({ $0 <= offset }) ?? true {
                    stretchEnd = pendingWriteStretch(at: offset, total: total)?.upperBound
                    readers[id]?.stretchEnd = stretchEnd
                }
                if let stretchEnd { startAfterStretch(stretchEnd, for: id) }
                noteDeliveredBytes(mem.count, complete: true)
                return deliver(mem, to: id)
            }

            // M3: prefer another run's already-buffered memory before touching the store actor.
            if !reader.cacheOnly, let memoryRun = bestMemoryRun(at: offset, for: reader.priority, transcriptionScope: reader.transcriptionScope) {
                if let existingID = readers[id]?.run, existingID != memoryRun.id, let existing = runs[existingID] {
                    detach(id, from: existing, preserveGrace: false)
                }
                _ = attachToExistingRun(memoryRun, readerID: id)
                continue
            }

            if let lease = reader.lease {
                let observed = revision
                let cached = await store.read(offset..<min(block.upperBound, range.upperBound), for: identity, lease: lease)
                guard readers[id] != nil, !Task.isCancelled else { throw CancellationError() }
                if invalidated { continue }
                if !cached.isEmpty {
                    var stretchEnd = readers[id]?.stretchEnd
                    if stretchEnd.map({ $0 <= offset }) ?? true {
                        stretchEnd = await fastPresentStretch(atOrAfter: offset, lease: lease)?.upperBound
                        readers[id]?.stretchEnd = stretchEnd
                    }
                    if let stretchEnd, !reader.cacheOnly { startAfterStretch(stretchEnd, for: id) }
                    noteDeliveredBytes(cached.count, complete: true)
                    return deliver(cached, to: id)
                }
                if !reader.cacheOnly {
                    if writes[block.lowerBound] != nil { continue }
                    if runs.values.contains(where: { canTakeOver($0, at: offset, for: reader.priority,
                                                                   transcriptionScope: reader.transcriptionScope) }) {
                        if let existingID = readers[id]?.run, let existing = runs[existingID] {
                            detach(id, from: existing, preserveGrace: false)
                        }
                        _ = attachOrStartRun(for: id, at: offset, total: total)
                        continue
                    }
                    if competingRun(for: block, excludingRun: nil, priority: reader.priority,
                                    transcriptionScope: reader.transcriptionScope) {
                        try await wait(after: observed)
                        continue
                    }
                }
            }
            if reader.cacheOnly { return nil }
            guard readers[id] != nil else { throw CancellationError() }
            if let existingID = readers[id]?.run, let existing = runs[existingID] {
                detach(id, from: existing, preserveGrace: false)
            }
            _ = attachOrStartRun(for: id, at: offset, total: total)
        }
        throw CancellationError()
    }

    private func deliver(_ data: Data, to id: UUID) -> Data {
        if let reader = readers[id] {
            readers[id]?.cursor = reader.cursor + Int64(data.count)
            if reader.awaitingFirstByte && !data.isEmpty {
                readers[id]?.awaitingFirstByte = false
                syncAllTimers()
            }
            if !reader.acknowledgeDelivery { didHandOff(id, count: data.count) }
        }
        return data
    }

    private func startAfterStretch(_ end: Int64, for id: UUID) {
        guard let reader = readers[id], let range = reader.range, let total = identity.totalLength,
              !invalidated, !reader.cacheOnly, reader.run == nil else { return }
        let lowWater = readerLookAheadLowWater(for: reader)
        var stretchEnd = end
        if lowWater > pacingLowWater,
           stretchEnd - reader.cursor <= lowWater,
           let lease = reader.lease,
           case .present(let extra) = store.presentStretchIfLoaded(atOrAfter: stretchEnd, for: identity, lease: lease),
           extra.lowerBound <= stretchEnd {
            stretchEnd = extra.upperBound
            readers[id]?.stretchEnd = stretchEnd
        }
        guard stretchEnd < range.upperBound else { return }
        let anchor = lowWater > pacingLowWater ? reader.handed : reader.cursor
        guard stretchEnd - anchor <= lowWater else { return }
        let block = alignedBlock(stretchEnd, total: total)
        if writes[block.lowerBound] != nil || competingRun(for: block, excludingRun: nil, priority: reader.priority,
                                                           transcriptionScope: reader.transcriptionScope) {
            return
        }
        // Look-ahead run behind an already-delivering cached stretch: does not represent a cold
        // first-byte wait for this reader.
        _ = attachOrStartRun(for: id, at: stretchEnd, total: total, markAwaitingFirstByte: false)
    }

    private func pauseRateClock(of run: Run) {
        guard let started = run.activeSegmentStart else { return }
        run.activeDuration += max(0, clock() - started)
        run.activeSegmentStart = nil
    }

    private func resumeRateClock(of run: Run) {
        if run.activeSegmentStart == nil { run.activeSegmentStart = clock() }
    }

    private func measuredRate(of run: Run) -> Double {
        let elapsed = run.activeDuration + (run.activeSegmentStart.map { max(0, clock() - $0) } ?? 0)
        guard elapsed >= 0.05, run.rateBytes > 0 else { return 0 }
        return Double(run.rateBytes) / elapsed
    }

    /// S14 (Item 3a): max(256 KiB, min(4 MiB, 2 s at the run's measured rate)).
    private func takeoverLimit(for run: Run) -> Int64 {
        let rate = measuredRate(of: run)
        let twoSeconds = rate > 0 ? Int64(min(Double(Self.maxTakeoverDistance), rate * 2.0)) : 0
        return max(Self.minTakeoverDistance, min(Self.maxTakeoverDistance, twoSeconds))
    }

    private func canTakeOver(_ run: Run, at offset: Int64, for priority: RemoteCachePriority,
                             transcriptionScope: RemoteCacheHostScheduler.TranscriptionScope? = nil) -> Bool {
        guard run.priority == priority, run.transcriptionScope == transcriptionScope,
              run.fallback == nil,
              run.failure == nil,
              (!run.finished || offset < run.position),
              offset >= run.firstHeld,
              offset < run.limit else { return false }
        let ahead = offset - run.position
        return ahead <= takeoverLimit(for: run)
    }

    private func bestMemoryRun(at offset: Int64, for priority: RemoteCachePriority,
                               transcriptionScope: RemoteCacheHostScheduler.TranscriptionScope?) -> Run? {
        runs.values.filter { run in
            run.headers != nil && offset < run.position &&
                canTakeOver(run, at: offset, for: priority, transcriptionScope: transcriptionScope)
        }.min(by: { lhs, rhs in
            if lhs.finished != rhs.finished { return !lhs.finished }
            return abs(lhs.position - offset) < abs(rhs.position - offset)
        })
    }

    /// M1: when a player reader opens farther than the takeover distance from an existing player run
    /// of this file, suspend that existing run immediately so it stops reading upstream bytes and
    /// stops competing for blocks or host slots.
    private func preemptCompetingPlayerRuns(for readerID: UUID, at offset: Int64, excluding excludedRunID: UUID? = nil) {
        for run in runs.values {
            guard run.id != excludedRunID,
                  run.priority == .player,
                  !run.finished,
                  !run.owners.contains(readerID),
                  !run.owners.isEmpty,
                  !canTakeOver(run, at: offset, for: .player) else { continue }
            run.preemptedBy.insert(readerID)
            syncSuspensionState(run)
        }
    }

    private func clearPreemption(by readerID: UUID) {
        for run in runs.values where run.preemptedBy.remove(readerID) != nil {
            syncSuspensionState(run)
        }
    }

    private func beginFirstByteWait(for run: Run) {
        guard run.priority == .player, !run.awaitingFirstByte else { return }
        run.awaitingFirstByte = true
        transport.beginPlayerFirstByteWait(run.id, at: run.upstream.url)
    }

    private func endFirstByteWait(for run: Run) {
        guard run.awaitingFirstByte else { return }
        run.awaitingFirstByte = false
        transport.endPlayerFirstByteWait(run.id)
    }

    private var hasAnyPlayerReaderWaitingForFirstByte: Bool {
        readers.values.contains { $0.priority == .player && !$0.cacheOnly && $0.awaitingFirstByte }
    }

    private func hasPreemptorWaitingForFirstByte(_ run: Run) -> Bool {
        run.preemptedBy.contains { readers[$0]?.awaitingFirstByte == true }
    }

    private func cancelGraceTimer(for run: Run) {
        run.graceTimer?.cancel()
        run.graceTimer = nil
        run.graceTimerToken = nil
    }

    private func cancelSuspensionTimer(for run: Run) {
        run.suspensionTimer?.cancel()
        run.suspensionTimer = nil
        run.suspensionTimerToken = nil
    }

    private func cancelResumeParkedTimer(for run: Run) {
        run.resumeParkedTimer?.cancel()
        run.resumeParkedTimer = nil
        run.resumeParkedTimerToken = nil
    }

    private func startResumeParkedTimerIfNeeded(for run: Run) {
        guard run.resumeParkedTimer == nil, !run.finished else { return }
        let runID = run.id
        let token = UUID()
        let sleepFn = timerSleep
        let delay = Self.preemptionCloseGrace
        run.resumeParkedTimerToken = token
        run.resumeParkedTimer = Task { [weak self] in
            do { try await sleepFn(delay) } catch { return }
            await self?.resumeParkedPreemptedRun(runID, token: token)
        }
    }

    private func resumeParkedPreemptedRun(_ runID: UUID, token: UUID) {
        guard let run = runs[runID],
              !run.finished,
              run.resumeParkedTimerToken == token else { return }
        cancelResumeParkedTimer(for: run)
        guard !run.owners.isEmpty,
              !run.preemptedBy.isEmpty,
              run.owners.contains(where: { readers[$0]?.waitingForBytes == true }) else { return }
        // handoff:F5: remove only preemptors that are gone or already got their first byte;
        // if another preemptor is still waiting for its first byte, keep this run suspended.
        run.preemptedBy = run.preemptedBy.filter { readers[$0]?.awaitingFirstByte == true }
        syncSuspensionState(run)
    }

    private func startGraceTimerIfNeeded(for run: Run) {
        guard run.graceTimer == nil, !run.finished, graceDuration > .zero else { return }
        let limit = graceDuration
        let runID = run.id
        let token = UUID()
        let sleepFn = timerSleep
        run.graceTimerToken = token
        run.graceTimer = Task { [weak self] in
            do { try await sleepFn(limit) } catch { return }
            await self?.expireGraceRun(runID, token: token)
        }
    }

    /// Synchronizes 2 s grace timers (Rule 2b), 20 s suspension timers (Rule 2a), and parked-reader
    /// resume timers (Rule 2c) across all live runs whenever reader/suspension state changes.
    private func syncAllTimers() {
        let anyWaiting = hasAnyPlayerReaderWaitingForFirstByte
        for run in runs.values where !run.finished {
            if run.suspendedByGrace && run.owners.isEmpty {
                // Rule 2b: orphan grace run does not count down its 2 s grace (or a 20 s suspension
                // timer) while any reader of this file is still waiting for its first byte.
                cancelSuspensionTimer(for: run)
                cancelResumeParkedTimer(for: run)
                if anyWaiting {
                    cancelGraceTimer(for: run)
                } else {
                    startGraceTimerIfNeeded(for: run)
                }
                continue
            }
            cancelGraceTimer(for: run)
            if run.isSuspended {
                // Rule 2a: an M1-preempted run does not count its 20 s while its preempting reader
                // is still waiting for its first byte.
                if !run.preemptedBy.isEmpty && hasPreemptorWaitingForFirstByte(run) {
                    cancelSuspensionTimer(for: run)
                    cancelResumeParkedTimer(for: run)
                } else {
                    startSuspensionTimerIfNeeded(for: run)
                    // Rule 2c: if an owner is still alive and parked waiting for bytes after the
                    // preempting reader got its first byte (e.g., two live windows on one file),
                    // resume after a brief close-handshake grace so FFmpeg open-before-close seeks
                    // still close cleanly without waking the old run.
                    if !run.preemptedBy.isEmpty && run.owners.contains(where: { readers[$0]?.waitingForBytes == true }) {
                        startResumeParkedTimerIfNeeded(for: run)
                    } else {
                        cancelResumeParkedTimer(for: run)
                    }
                }
            } else {
                cancelSuspensionTimer(for: run)
                cancelResumeParkedTimer(for: run)
            }
        }
    }

    private func syncSuspensionState(_ run: Run) {
        guard !run.finished else { return }
        if run.isSuspended {
            run.wasSuspended = true
            if run.claimedBlock != nil {
                run.claimedBlock = nil
                signal() // A competing reader may now claim this block without waiting for the old owner.
            }
            pauseRateClock(of: run)
            endFirstByteWait(for: run)
            run.exchange?.setSuspended(true)
            run.requestHandle?.setPreemptionKind(run.currentPreemptionKind)
        } else {
            let resumingSuspended = run.wasSuspended
            run.wasSuspended = false
            if resumingSuspended && run.readWaitSince != nil { run.readWaitSince = clock() }
            if resumingSuspended && run.exchange != nil {
                run.awaitingPostResumeByte = true
            }
            if run.headers != nil {
                resumeRateClock(of: run)
                let now = clock()
                speedWindow.markStart(at: now)
                noteWindow(nil, for: run, at: now)
            }
            run.exchange?.setSuspended(false)
            run.requestHandle?.setPreemptionKind(run.currentPreemptionKind)
            if run.priority == .player && run.position == run.start {
                beginFirstByteWait(for: run)
            }
            signal()
        }
        syncAllTimers()
    }

    private func attachToExistingRun(_ existing: Run, readerID id: UUID) -> Run {
        guard let reader = readers[id] else { preconditionFailure("Reader missing when attaching run") }
        let wasOrphan = existing.owners.isEmpty
        existing.owners.insert(id)
        if wasOrphan || readers[existing.primaryOwner] == nil {
            existing.primaryOwner = id
            existing.registrationID = reader.registrationID
            existing.upstream = reader.upstream
            existing.refresh = reader.refresh
        }
        existing.suspendedByGrace = false
        // core:F8: remove only the joining reader's own preemption entry (preserve any third reader's preemption).
        existing.preemptedBy.remove(id)
        cancelGraceTimer(for: existing)
        readers[id]?.run = existing.id
        // A new registration can join an already active transfer during its
        // quiet spell. It gets the known measurement span, not the earlier
        // bytes. A parked run has no active segment; its existing resume path
        // below marks a fresh start when it really begins reading again.
        if !existing.finished, let start = existing.activeSegmentStart {
            noteWindow(nil, for: reader, at: start)
        }
        _ = resumePacingIfAllowed(existing)
        syncSuspensionState(existing)
        return existing
    }

    private func attachOrStartRun(for id: UUID, at offset: Int64, total: Int64,
                                  markAwaitingFirstByte: Bool = true) -> Run {
        guard let reader = readers[id] else { preconditionFailure("Reader missing when starting run") }
        let candidates = runs.values.filter {
            canTakeOver($0, at: offset, for: reader.priority, transcriptionScope: reader.transcriptionScope)
        }
        if let existing = candidates.min(by: { lhs, rhs in
            let lhsLive = !lhs.finished
            let rhsLive = !rhs.finished
            if lhsLive != rhsLive { return lhsLive }
            let lhsHasBytes = offset < lhs.position
            let rhsHasBytes = offset < rhs.position
            if lhsHasBytes != rhsHasBytes { return lhsHasBytes }
            return abs(lhs.position - offset) < abs(rhs.position - offset)
        }) {
            if markAwaitingFirstByte, reader.priority == .player, !reader.cacheOnly, existing.position <= offset {
                readers[id]?.awaitingFirstByte = true
            }
            if reader.priority == .player && !reader.cacheOnly {
                preemptCompetingPlayerRuns(for: id, at: offset, excluding: existing.id)
            }
            let attached = attachToExistingRun(existing, readerID: id)
            syncAllTimers()
            return attached
        }
        if reader.priority == .player && !reader.cacheOnly {
            if markAwaitingFirstByte { readers[id]?.awaitingFirstByte = true }
            preemptCompetingPlayerRuns(for: id, at: offset)
        }
        let started = startRun(for: id, at: offset, total: total)
        syncAllTimers()
        return started
    }

    private func startRun(for id: UUID, at offset: Int64, total: Int64) -> Run {
        let reader = readers[id]!
        let range = reader.range!
        let aligned = alignedBlock(offset, total: total).lowerBound
        // M4: start at exact offset unless <= 256 KiB past block start or in the last 4 MiB of the file.
        let start = (offset - aligned <= Self.alignLeadLimit || total - offset <= Self.tailAlignWindow) ? aligned : offset
        var limit = alignedEnd(range.upperBound, total: total)
        let openEnded: Bool
        if reader.priority == .background {
            // M6: background readers never stream open-ended; each request covers at most 4 MiB.
            openEnded = false
            let maxEnd = min(total, start + Self.backgroundMaxSpan)
            let capped: Int64
            if maxEnd < total {
                let alignedCap = maxEnd - (maxEnd % store.blockSize)
                capped = alignedCap > start ? alignedCap : maxEnd
            } else {
                capped = total
            }
            limit = min(limit, capped)
        } else {
            openEnded = range.upperBound == total
        }
        let run = Run(owner: id, reader: reader, start: start, total: total,
                      limit: max(start, limit), openEnded: openEnded, requestedAt: clock())
        runs[run.id] = run
        readers[id]?.run = run.id
        // Gate background requests on this origin synchronously before the pump task runs (M6).
        if reader.priority == .player { beginFirstByteWait(for: run) }
        run.task = Task { await self.pump(run) }
        return run
    }

    private func detach(_ id: UUID, from run: Run, preserveGrace: Bool) {
        if readers[id]?.run == run.id { readers[id]?.run = nil }
        run.owners.remove(id)
        if run.primaryOwner == id, let replacement = run.owners.first {
            run.primaryOwner = replacement
            if let reader = readers[replacement] {
                run.registrationID = reader.registrationID
                run.upstream = reader.upstream
                run.refresh = reader.refresh
            }
        }
        if run.owners.isEmpty {
            let canGrace = preserveGrace && graceDuration > .zero && run.priority == .player
                && run.headers != nil
                && !run.finished && run.failure == nil && run.fallback == nil
                && !invalidated && run.position < run.limit
            if canGrace {
                run.suspendedByGrace = true
                run.preemptedBy.removeAll()
                syncSuspensionState(run)
            } else {
                _ = remove(run, releaseLeaseImmediately: true)
            }
        } else {
            evictConsumedBlocks(of: run)
            resumeIfBelowLowWater(run)
        }
    }

    private func expireGraceRun(_ runID: UUID, token: UUID) {
        guard let run = runs[runID],
              run.graceTimerToken == token else { return }
        // handoff:F1: clear timer state before any early return so a later syncAllTimers can re-arm.
        cancelGraceTimer(for: run)
        guard run.owners.isEmpty,
              !hasAnyPlayerReaderWaitingForFirstByte else { return }
        _ = remove(run, releaseLeaseImmediately: true)
        cleanupIdleRenewals()
    }

    @discardableResult
    private func remove(_ run: Run, releaseLeaseImmediately: Bool) -> RemoteByteStore.Lease? {
        runs[run.id] = nil
        for owner in run.owners where readers[owner]?.run == run.id {
            readers[owner]?.run = nil
            readers[owner]?.awaitingFirstByte = false
        }
        run.owners.removeAll()
        run.finished = true
        run.claimedBlock = nil
        endFirstByteWait(for: run)
        pauseRateClock(of: run)
        cancelGraceTimer(for: run)
        cancelSuspensionTimer(for: run)
        cancelResumeParkedTimer(for: run)
        run.task?.cancel()
        run.task = nil
        run.requestHandle?.cancel()
        run.requestHandle = nil
        run.exchange?.cancel()
        run.exchange = nil
        run.fallback?.cancel()
        run.fallback = nil
        run.buffers.removeAll()
        let lease = run.lease
        run.lease = nil
        if releaseLeaseImmediately, let lease { scheduleLeaseRelease(lease, registrationID: run.registrationID) }
        syncAllTimers()
        signal()
        return lease
    }

    private func scheduleLeaseRelease(_ lease: RemoteByteStore.Lease, registrationID: UUID?) {
        let releaseID = UUID()
        let task = Task {
            await self.flushEnqueuedWrites(for: registrationID, lease: lease)
            await self.store.unpin(lease)
            self.pendingLeaseReleases[releaseID] = nil
        }
        pendingLeaseReleases[releaseID] = (registrationID, task)
    }

    private func alignedEnd(_ offset: Int64, total: Int64) -> Int64 {
        guard offset > 0 else { return 0 }
        return alignedBlock(min(offset, total) - 1, total: total).upperBound
    }

    private func runLease(for run: Run) -> RemoteByteStore.Lease? {
        if let lease = run.lease { return lease }
        if let lease = readers[run.primaryOwner]?.lease { return lease }
        return run.owners.compactMap { readers[$0]?.lease }.first
    }

    private func competingRun(for block: Range<Int64>, excludingRun runID: UUID?, priority: RemoteCachePriority,
                              transcriptionScope: RemoteCacheHostScheduler.TranscriptionScope?) -> Bool {
        runs.values.contains { other in
            guard other.id != runID, !other.finished, !other.isSuspended,
                  other.claimedBlock == block.lowerBound else { return false }
            if other.priority.rawValue < priority.rawValue { return false }
            // Parked ordinary background runs cannot make a playback-owned extraction wait forever.
            if other.priority == .background && other.transcriptionScope != transcriptionScope { return false }
            // Only wait for a run that will persist the block to the store.
            return other.canStore || (other.headers == nil && runLease(for: other) != nil)
        }
    }

    private func evictConsumedBlocks(of run: Run) {
        let handedValues = run.owners.compactMap { readers[$0]?.handed }
        guard let minHanded = handedValues.min(), let maxHanded = handedValues.max() else { return }
        // core:F8: pace by the furthest-ahead owner while retaining blocks for slower owners inside
        // the pacing window; evict anything further behind than `pacingHighWater` so memory stays bounded.
        let windowFloor = max(Int64(0), run.position - pacingHighWater)
        let anchor = min(maxHanded, max(minHanded, windowFloor))
        let keepFrom: Int64
        if anchor >= run.total {
            keepFrom = run.total
        } else {
            keepFrom = alignedBlock(anchor, total: run.total).lowerBound
        }
        var evictBefore: Int64
        if run.position >= run.total {
            evictBefore = keepFrom
        } else {
            let currentBlockStart = alignedBlock(run.position, total: run.total).lowerBound
            evictBefore = run.position == currentBlockStart ? keepFrom : min(keepFrom, currentBlockStart)
        }
        // When disk-backed read-ahead is active and the producer has pulled more than `pacingLowWater`
        // ahead of downstream delivery, release already-committed full blocks from RAM so `run.buffers`
        // stays bounded by `pacingHighWater` while the read-ahead horizon grows on disk.
        if diskHorizonHighWater(for: run) > pacingHighWater, run.position - maxHanded > pacingLowWater {
            var diskEvict = max(run.firstHeld, evictBefore)
            let currentBlockStart: Int64 = run.position >= run.total
                ? run.total
                : alignedBlock(run.position, total: run.total).lowerBound
            while diskEvict < currentBlockStart {
                let block = alignedBlock(diskEvict, total: run.total)
                guard diskEvict == block.lowerBound,
                      block.upperBound <= currentBlockStart,
                      run.persistedBlocks.contains(block.lowerBound) else { break }
                diskEvict = block.upperBound
            }
            evictBefore = max(evictBefore, diskEvict)
        }
        if evictBefore > run.firstHeld {
            run.buffers = run.buffers.filter { $0.key >= evictBefore }
            run.persistedBlocks = run.persistedBlocks.filter { $0 >= evictBefore }
            run.firstHeld = min(evictBefore, run.position)
        }
    }

    private func diskHorizonHighWater(for run: Run) -> Int64 {
        // Before its first response a run has not yet learned whether its bytes can be stored (`canStore`), but it also holds no bytes: it is
        // taken as storable, so that a look-ahead run started far behind the reader is not paused at the legacy window before it sends its request.
        guard run.priority == .player, run.canStore || run.headers == nil, !run.diskPersistenceBlocked,
              runLease(for: run) != nil, let readAhead else {
            return pacingHighWater
        }
        return max(pacingHighWater, readAhead.targetBytes)
    }

    private func diskHorizonLowWater(for run: Run) -> Int64 {
        let high = diskHorizonHighWater(for: run)
        guard high > pacingHighWater else { return pacingLowWater }
        let hysteresis = max(store.blockSize, pacingHighWater - pacingLowWater)
        return max(pacingLowWater, high - hysteresis)
    }

    private func readerLookAheadLowWater(for reader: Reader) -> Int64 {
        guard reader.priority == .player, reader.lease != nil, !storeRefusedLastWrite,
              let readAhead, readAhead.targetBytes > pacingHighWater else {
            return pacingLowWater
        }
        let high = max(pacingHighWater, readAhead.targetBytes)
        let hysteresis = max(store.blockSize, pacingHighWater - pacingLowWater)
        return max(pacingLowWater, high - hysteresis)
    }

    private func pacingAnchor(for run: Run) -> Int64? {
        run.owners.lazy.compactMap { self.readers[$0]?.handed }.max()
    }

    private func extraQueuedWriteBytes(for run: Run) -> Int64 {
        guard run.canStore else { return 0 }
        return writes.values.reduce(Int64(0)) { sum, job in
            job.offset < run.firstHeld ? sum + Int64(job.data.count) : sum
        }
    }

    /// Both limits use the same downstream handoff and pending writes. Take one actor-local
    /// measurement per decision instead of re-enumerating the reader and write lists twice per chunk.
    private func pacingMeasurements(for run: Run) -> (anchor: Int64, total: Int64, memory: Int64)? {
        guard let anchor = pacingAnchor(for: run) else { return nil }
        let queued = extraQueuedWriteBytes(for: run)
        return (anchor, max(0, run.position - anchor) + queued,
                max(0, run.position - max(anchor, run.firstHeld)) + queued)
    }

    private func beginPacingStopIfNeeded(_ run: Run) -> (anchor: Int64, publish: Bool)? {
        guard !run.pacingSuspended, let lead = pacingMeasurements(for: run) else { return nil }
        let high = diskHorizonHighWater(for: run)
        guard lead.total >= high || lead.memory >= pacingHighWater else { return nil }
        let horizon = lead.total >= high || high == pacingHighWater
        run.pacingStop = horizon ? .horizon : .memory
        return (lead.anchor, horizon)
    }

    /// Evaluate the resume threshold for a stop already classified at this measured lead.
    private func canResumeFromPacing(_ run: Run, totalLead: Int64, memoryLead: Int64) -> Bool {
        let memReady = pacingLowWater > 0 ? memoryLead < pacingLowWater : memoryLead == 0
        return memReady && (run.pacingStop == .memory || totalLead < diskHorizonLowWater(for: run))
    }

    /// Reclassify and, if allowed, clear the pacing stop in one actor-local decision.
    private func resumePacingIfAllowed(_ run: Run) -> Bool {
        guard run.pacingSuspended, let lead = pacingMeasurements(for: run) else { return false }
        if run.pacingStop == .memory {
            let high = diskHorizonHighWater(for: run)
            // A smaller target or refused store write can put an already parked run at its horizon.
            // Keep horizon hysteresis even if a later handoff moves just below high water.
            if high == pacingHighWater || lead.total >= high { run.pacingStop = .horizon }
        }
        guard canResumeFromPacing(run, totalLead: lead.total, memoryLead: lead.memory) else { return false }
        run.pacingStop = nil
        return true
    }

    private var writeQueueResumeThreshold: Int64 {
        maxQueuedWriteBytes >= 2 * store.blockSize ? maxQueuedWriteBytes / 2 : 0
    }

    private func resumeIfBelowLowWater(_ run: Run) {
        guard !run.finished, !run.suspendedTimedOut else { return }
        var changed = resumePacingIfAllowed(run)
        if run.writeQueuePaused && queuedWriteBytes <= writeQueueResumeThreshold {
            run.writeQueuePaused = false
            changed = true
        }
        if changed {
            syncSuspensionState(run)
        }
    }

    private func startSuspensionTimerIfNeeded(for run: Run) {
        guard run.suspensionTimer == nil, !run.finished else { return }
        let limit = suspensionLimit
        let runID = run.id
        let token = UUID()
        let sleepFn = timerSleep
        run.suspensionTimerToken = token
        run.suspensionTimer = Task { [weak self] in
            do { try await sleepFn(limit) } catch { return }
            await self?.expireSuspendedRun(runID, token: token)
        }
    }

    private func expireSuspendedRun(_ runID: UUID, token: UUID? = nil) {
        guard let run = runs[runID], !run.finished else { return }
        if let token {
            guard run.suspensionTimerToken == token else { return }
            // handoff:F1: clear timer state before any early return so a later syncAllTimers can re-arm.
            cancelSuspensionTimer(for: run)
            if !run.isSuspended || (!run.preemptedBy.isEmpty && hasPreemptorWaitingForFirstByte(run)) { return }
        } else {
            guard run.isSuspended else { return }
        }
        run.suspendedTimedOut = true
        run.pacingStop = nil
        run.writeQueuePaused = false
        run.suspendedByGrace = false
        run.preemptedBy.removeAll()
        cancelGraceTimer(for: run)
        cancelSuspensionTimer(for: run)
        cancelResumeParkedTimer(for: run)
        run.claimedBlock = nil
        run.finished = true
        run.failure = nil
        endFirstByteWait(for: run)
        pauseRateClock(of: run)
        run.requestHandle?.cancel()
        run.requestHandle = nil
        run.exchange?.cancel()
        run.exchange = nil
        run.task?.cancel()
        run.task = nil
        if let lease = run.lease {
            run.lease = nil
            scheduleLeaseRelease(lease, registrationID: run.registrationID)
        }
        // Keep `run.buffers` in memory for active owners; when they drain it a fresh run starts.
        if run.owners.isEmpty {
            runs[runID] = nil
            run.buffers.removeAll()
            cleanupIdleRenewals()
        }
        syncAllTimers()
        signal()
    }

    private func handlePermitPreemption(_ runID: UUID) {
        guard let run = runs[runID], !run.finished else { return }
        if run.priority == .background { return }
        if run.owners.isEmpty {
            _ = remove(run, releaseLeaseImmediately: true)
            cleanupIdleRenewals()
        } else if run.isSuspended {
            expireSuspendedRun(runID)
        }
    }

    private func waitWhileSuspended(_ run: Run) async throws {
        while !run.suspendedTimedOut && !Task.isCancelled && !invalidated {
            var newlySuspended = false
            var pacingAnchorToPublish: Int64?
            if let stop = beginPacingStopIfNeeded(run) {
                newlySuspended = true
                if stop.publish { pacingAnchorToPublish = stop.anchor }
            }
            if !run.writeQueuePaused, run.canStore, queuedWriteBytes > maxQueuedWriteBytes {
                run.writeQueuePaused = true
                newlySuspended = true
            }
            if newlySuspended {
                syncSuspensionState(run)
                if let anchor = pacingAnchorToPublish {
                    onPacing?(run.position, anchor)
                }
                signal()
            }
            guard run.isSuspended else { return }
            try await wait(after: revision)
        }
    }

    private func buffer(_ bytes: Data, at start: Int64, in run: Run, response: HTTPURLResponse) {
        let block = alignedBlock(start, total: run.total)
        run.wholeBlockStorable = run.wholeBlockStorable && Self.storable(response)
        run.buffers[block.lowerBound, default: Data()].append(bytes)
        run.position += Int64(bytes.count)
        run.rateBytes += Int64(bytes.count)
        let arrival = clock()
        speedWindow.record(bytes.count, at: arrival)
        noteWindow(bytes.count, for: run, at: arrival)
        noteDeliveredBytes(bytes.count)
        if run.position == block.upperBound {
            let bufferStart = max(block.lowerBound, run.start)
            if bufferStart == block.lowerBound,
               run.wholeBlockStorable,
               let lease = runLease(for: run),
               let data = run.buffers[block.lowerBound],
               Int64(data.count) == block.upperBound - block.lowerBound {
                enqueueWrite(data, at: block.lowerBound, lease: lease,
                             registrationID: run.registrationID, contentType: response.mimeType)
            }
            run.wholeBlockStorable = true
            run.claimedBlock = nil
        }
        evictConsumedBlocks(of: run)
        var clearedFirstByteWait = false
        for owner in run.owners where readers[owner]?.awaitingFirstByte == true {
            if let cursor = readers[owner]?.cursor, run.position > cursor {
                readers[owner]?.awaitingFirstByte = false
                clearedFirstByteWait = true
            }
        }
        if clearedFirstByteWait { syncAllTimers() }
        signal()
    }

    private func enqueueWrite(_ bytes: Data, at offset: Int64, lease: RemoteByteStore.Lease,
                              registrationID: UUID?, contentType: String?) {
        guard writes[offset] == nil else { return }
        let jobID = UUID()
        writeSeq &+= 1
        let seq = writeSeq
        let previous = writeTail?.task
        let beforeHook = onBeforeStoreWrite
        let task = Task { [store, identity] in
            await previous?.value
            if let beforeHook { await beforeHook(offset) }
            let persisted = await store.write(bytes, at: offset, for: identity, lease: lease, contentType: contentType)
            self.finishWrite(offset: offset, id: jobID, persisted: persisted)
        }
        writeTail = (jobID, task)
        queuedWriteBytes += Int64(bytes.count)
        writes[offset] = WriteJob(id: jobID, seq: seq, offset: offset, data: bytes, contentType: contentType,
                                  lease: lease, registrationID: registrationID, task: task)
    }

    private func finishWrite(offset: Int64, id: UUID, persisted: Bool) {
        if let job = writes[offset], job.id == id {
            writes[offset] = nil
            queuedWriteBytes = max(0, queuedWriteBytes - Int64(job.data.count))
        }
        if writeTail?.id == id { writeTail = nil }
        storeRefusedLastWrite = !persisted
        for run in runs.values where !run.finished {
            if run.priority == .player && run.canStore {
                if persisted {
                    if offset >= run.firstHeld && offset < run.position {
                        run.persistedBlocks.insert(offset)
                    }
                    run.diskPersistenceBlocked = false
                } else {
                    run.diskPersistenceBlocked = true
                }
                evictConsumedBlocks(of: run)
            }
            resumeIfBelowLowWater(run)
        }
        signal()
    }

    /// core:N3: snapshot the tail job at entry and await only writes already queued up to this call
    /// (scoped to `registrationID` when provided), so `endReader`, `unregister`, and usage/coverage
    /// queries do not wait indefinitely while another registration streams.
    func flushEnqueuedWrites(for registrationID: UUID? = nil, lease: RemoteByteStore.Lease? = nil) async {
        if let registrationID {
            let matching = writes.values.filter { job in
                job.registrationID == registrationID || (lease != nil && job.lease == lease)
            }
            guard let latest = matching.max(by: { $0.seq < $1.seq }) else { return }
            await latest.task.value
            return
        }
        guard let current = writeTail else { return }
        await current.task.value
    }

    private func pump(_ run: Run) async {
        // failures:F7: place defer at the very top so EVERY exit (including invalidation during store.pin)
        // marks the run finished, cleans up timers/handles/leases, and wakes all waiters.
        defer {
            endFirstByteWait(for: run)
            pauseRateClock(of: run)
            run.requestHandle?.cancel()
            run.requestHandle = nil
            run.exchange?.cancel()
            run.exchange = nil
            run.claimedBlock = nil
            cancelGraceTimer(for: run)
            cancelSuspensionTimer(for: run)
            cancelResumeParkedTimer(for: run)
            if invalidated && run.failure == nil && run.fallback == nil && !run.suspendedTimedOut {
                run.failure = .changed
            }
            run.finished = true
            for owner in run.owners where readers[owner]?.run == run.id && readers[owner]?.awaitingFirstByte == true {
                readers[owner]?.awaitingFirstByte = false
            }
            if let lease = run.lease {
                run.lease = nil
                scheduleLeaseRelease(lease, registrationID: run.registrationID)
            }
            if run.owners.isEmpty {
                runs[run.id] = nil
                run.buffers.removeAll()
                cleanupIdleRenewals()
            }
            syncAllTimers()
            signal()
        }
        if run.persistent && !invalidated {
            let lease = await store.pin(identity)
            if Task.isCancelled || run.finished || invalidated {
                await store.unpin(lease)
                return
            }
            run.lease = lease
        }
        do {
            if invalidated { throw RemoteCacheFetchError.changed }
            if let lease = runLease(for: run),
               let stretch = await fastPresentStretch(atOrAfter: run.start, lease: lease) {
                if invalidated { throw RemoteCacheFetchError.changed }
                if stretch.lowerBound <= run.start {
                    run.limit = run.start
                    return
                }
                run.limit = min(run.limit, stretch.lowerBound)
            }
            var consecutiveFailures = 0
            var failureBudgetAnchor: Int64?
            var lastBridgeTag: Data?
            var requiredResumeTag: Data?
            while run.position < run.limit {
                try Task.checkCancellation()
                try await waitWhileSuspended(run)
                if run.suspendedTimedOut { return }
                if invalidated { throw RemoteCacheFetchError.changed }
                let start = run.position
                let startBlock = alignedBlock(start, total: run.total)
                if start == startBlock.lowerBound {
                    if let lease = runLease(for: run),
                       await fastHasBlock(at: start, lease: lease) ||
                        writes[startBlock.lowerBound] != nil ||
                        competingRun(for: startBlock, excludingRun: run.id, priority: run.priority,
                                     transcriptionScope: run.transcriptionScope) {
                        if invalidated { throw RemoteCacheFetchError.changed }
                        run.limit = start
                        return
                    }
                    if invalidated { throw RemoteCacheFetchError.changed }
                    run.claimedBlock = startBlock.lowerBound
                }
                let header = run.openEnded && run.limit == run.total
                    ? "bytes=\(start)-"
                    : "bytes=\(start)-\(run.limit - 1)"
                let runID = run.id
                let handle = RemoteCacheRequestHandle(kind: run.currentPreemptionKind) { [weak self] in
                    Task { await self?.handlePermitPreemption(runID) }
                }
                run.requestHandle = handle
                if run.priority == .player && !run.isSuspended {
                    beginFirstByteWait(for: run)
                }
                if run.priority == .player && run.position == run.start {
                    notePlayerAwaitingFirstByte(priority: run.priority, registrationID: run.registrationID)
                }
                do {
                    let (exchange, activeUpstream) = try await upstream(for: run, method: "GET", range: header,
                                                                        requestHandle: handle)
                    run.exchange = exchange
                    if Task.isCancelled || run.suspendedTimedOut {
                        exchange.cancel()
                        return
                    }
                    if invalidated {
                        exchange.cancel()
                        throw RemoteCacheFetchError.changed
                    }
                    if handle.wasPreempted {
                        exchange.cancel()
                        run.exchange = nil
                        run.requestHandle = nil
                        if run.priority == .background, !run.owners.isEmpty, !invalidated {
                            run.claimedBlock = nil
                            continue
                        }
                        if !run.owners.isEmpty { run.suspendedTimedOut = true }
                        return
                    }
                    let http = exchange.response
                    let response = Self.rawResponse(http)
                    let observed = Self.observedLength(http, raw: response)
                    if observed.map({ $0 != run.total }) == true {
                        await invalidateRepresentation()
                        throw RemoteCacheFetchError.changed
                    }
                    if Self.validatorStatus(identity, http) == false {
                        await invalidateRepresentation()
                        if canAdoptInitialFallback(for: run),
                           let reader = readers[run.primaryOwner],
                           let requested = reader.range,
                           let content = Self.parseContentRange(http),
                           content.total == run.total,
                           content.range.lowerBound == start,
                           content.range.upperBound >= requested.upperBound,
                           Self.identityEncoded(http),
                           response.contentLength == nil || response.contentLength == Int64(content.range.count) {
                            run.fallback = exchange
                            run.fallbackOwner = run.primaryOwner
                            run.exchange = nil
                            run.requestHandle = nil
                            return
                        }
                        throw RemoteCacheFetchError.changed
                    }
                    if response.status == 503, exchange.quarkFSOriginRead,
                       run.position > run.start, let lastBridgeTag, !run.owners.isEmpty,
                       !run.isSuspended, !run.awaitingPostResumeByte,
                       (http.value(forHTTPHeaderField: "Retry-After")?.trimmingCharacters(in: .whitespaces) ?? "0") == "0" {
                        // The next request starts at run.position and shares the existing failure
                        // budget. Do not consume the error body or retry ahead of a server delay.
                        requiredResumeTag = lastBridgeTag
                        throw RemoteCacheFetchError.upstream
                    }
                    let bridgeTag = exchange.quarkFSOriginRead ? Self.bridgeBodyTag(http) : nil
                    if let requiredResumeTag, (200...299).contains(response.status),
                       response.status != 206 || bridgeTag != requiredResumeTag {
                        await invalidateRepresentation()
                        throw RemoteCacheFetchError.changed
                    }
                    if let bridgeTag, let previous = quarkFSBodyTag, bridgeTag != previous {
                        await invalidateRepresentation()
                        throw RemoteCacheFetchError.changed
                    }
                    if response.status == 200 {
                        // core:F1: adopt a 200 only when starting a fresh run and its length equals total (identity-encoded).
                        if run.position == run.start,
                           response.contentLength == run.total,
                           Self.identityEncoded(http),
                           readers[run.primaryOwner] != nil {
                            if let bridgeTag { quarkFSBodyTag = bridgeTag }
                            run.fallback = exchange
                            run.fallbackOwner = run.primaryOwner
                            run.exchange = nil
                            run.requestHandle = nil
                            return
                        }
                        throw RemoteCacheFetchError.invalidResponse
                    }
                    if !(200...299).contains(response.status) {
                        clearPlayerAwaitingFirstByte(registrationID: run.registrationID)
                        // core:F1: keep a non-2xx fallback ONLY when the primary owner has not yet received
                        // any byte or committed a 206 response head; mid-stream runs must fail so error bodies
                        // never stream into a loopback 206 media response.
                        if canAdoptInitialFallback(for: run) {
                            run.fallback = exchange
                            run.fallbackOwner = run.primaryOwner
                            run.exchange = nil
                            run.requestHandle = nil
                            return
                        }
                        if [401, 403, 410].contains(response.status) {
                            throw RemoteCacheFetchError.unauthorized
                        }
                        throw RemoteCacheFetchError.invalidResponse
                    }
                    guard http.statusCode == 206,
                          let content = Self.parseContentRange(http),
                          content.total == run.total,
                          content.range.lowerBound == start,
                          content.range.upperBound <= run.limit,
                          Self.identityEncoded(http),
                          response.contentLength == nil || response.contentLength == Int64(content.range.count) else {
                        throw RemoteCacheFetchError.invalidResponse
                    }
                    // core:F5 / failures:F4: compare server-sent validators (ETag, else Last-Modified)
                    // across answers of one run, even when the identity validator is `.declared`.
                    let responseETag = Self.strongETag(http)
                    let responseLastModified = Self.httpLastModifiedSeconds(http)
                    if !run.hasSeenResponse {
                        run.hasSeenResponse = true
                        run.seenETag = responseETag
                        run.seenLastModified = responseLastModified
                    } else {
                        let validated: Bool
                        if let prevETag = run.seenETag, let currETag = responseETag {
                            guard prevETag == currETag else {
                                await invalidateRepresentation()
                                throw RemoteCacheFetchError.changed
                            }
                            validated = true
                        } else if let prevLM = run.seenLastModified, let currLM = responseLastModified {
                            guard prevLM == currLM else {
                                await invalidateRepresentation()
                                throw RemoteCacheFetchError.changed
                            }
                            validated = true
                        } else {
                            validated = false
                        }
                        if run.seenETag == nil, let currETag = responseETag { run.seenETag = currETag }
                        if run.seenLastModified == nil, let currLM = responseLastModified { run.seenLastModified = currLM }
                        if !validated && start != startBlock.lowerBound {
                            run.wholeBlockStorable = false
                        }
                    }
                    if let bridgeTag { quarkFSBodyTag = bridgeTag }
                    // A later tagged chunk cannot retroactively validate an untagged prefix.
                    if start == run.start { lastBridgeTag = bridgeTag }
                    else if bridgeTag == nil { lastBridgeTag = nil }
                    run.headers = response
                    if let ct = response.contentType { knownContentType = ct }
                    run.canStore = Self.storable(http) && runLease(for: run) != nil
                    if run.isSuspended {
                        exchange.setSuspended(true)
                    } else {
                        resumeRateClock(of: run)
                        let now = clock()
                        speedWindow.markStart(at: now)
                        noteWindow(nil, for: run, at: now)
                    }
                    signal()
                    let stoppedEarly = try await consume(exchange, activeUpstream: activeUpstream,
                                                         through: content.range.upperBound,
                                                         requestStart: start, into: run)
                    if stoppedEarly || run.suspendedTimedOut {
                        exchange.cancel()
                        run.exchange = nil
                        run.requestHandle = nil
                        return
                    }
                    exchange.cancel()
                    run.exchange = nil
                    run.requestHandle = nil
                    endFirstByteWait(for: run)
                } catch is CancellationError {
                    run.exchange?.cancel()
                    run.exchange = nil
                    run.requestHandle = nil
                    if !Task.isCancelled, run.priority == .background, handle.wasPreempted, !run.owners.isEmpty, !invalidated {
                        run.claimedBlock = nil
                        continue
                    }
                    throw CancellationError()
                } catch {
                    run.exchange?.cancel()
                    run.exchange = nil
                    run.requestHandle?.cancel()
                    run.requestHandle = nil
                    run.claimedBlock = nil
                    if run.suspendedTimedOut { return }
                    let retryableFailure: RemoteCacheFetchError?
                    if let fetchError = error as? RemoteCacheFetchError {
                        switch fetchError {
                        case .upstream, .timedOut:
                            retryableFailure = fetchError
                        case .endedEarly:
                            // failures:F5: "ended early with < 4 bytes" means no-data ONLY when the
                            // run itself has not reached its 4-byte prefix; a retry reset before 4 bytes
                            // on a run that already delivered data is an ordinary network failure.
                            let requiredPrefix = min(Int64(4), run.total - run.start)
                            retryableFailure = (run.position - run.start >= requiredPrefix) ? .upstream : nil
                        case .unauthorized, .invalidResponse, .redirectRefused, .changed, .refreshFailed, .nonNetwork, .quarkFSReadRefused:
                            retryableFailure = nil
                        }
                    } else if error is AttemptFailure {
                        retryableFailure = .upstream
                    } else {
                        // core:F6 / failures:F3: classify raw transport URLErrors; unknown/non-network errors stay non-retryable.
                        let classified = RemoteCacheHTTPTransport.classifyTransportError(error)
                        retryableFailure = (classified == .upstream || classified == .timedOut) ? classified : nil
                    }
                    // M2: a suspended task whose transport idle timeout or server drop fires while
                    // suspended (or right upon resume before a fresh byte) is replaced quietly.
                    if retryableFailure != nil, run.isSuspended || run.awaitingPostResumeByte {
                        run.suspendedTimedOut = true
                        run.failure = nil
                        return
                    }
                    // M7 + failures:F1 (lead ruling): retry up to two consecutive failures per 4 MiB
                    // progress window anchored at the FIRST failure of the streak; once >= 4 MiB have
                    // arrived since that first failure, the streak resets (a drive dropping every 2 MiB
                    // keeps playing with ~1 retry per 2 MiB; intended). Before the first body byte
                    // arrives, respect the 50 s pre-first-byte retry window.
                    if let retryableFailure {
                        if let anchor = failureBudgetAnchor, run.position - anchor >= retryRecoveryBytes {
                            consecutiveFailures = 0
                            failureBudgetAnchor = nil
                        }
                        if consecutiveFailures < retryDelays.count {
                            let delay = retryDelays[consecutiveFailures]
                            let delaySeconds = Double(delay.components.seconds) + Double(delay.components.attoseconds) / 1e18
                            let withinBudget = run.position > run.start || (clock() - run.requestedAt) + delaySeconds <= preHeaderRetryWindow
                            if withinBudget {
                                if failureBudgetAnchor == nil { failureBudgetAnchor = run.position }
                                consecutiveFailures += 1
                                try await sleep(delay)
                                if Task.isCancelled || run.suspendedTimedOut { return }
                                if invalidated { throw RemoteCacheFetchError.changed }
                                continue
                            }
                            throw retryableFailure
                        }
                        throw retryableFailure
                    }
                    throw error
                }
            }
            noteDeliveredBytes(0, complete: true)
        } catch is CancellationError {
            return
        } catch {
            // core:N2: an orphan/cancelled pump unwinding after unregister or removal must never
            // record early-body-end or upstream-network failures for a retired registration.
            if Task.isCancelled || run.suspendedTimedOut || run.finished || runs[run.id] !== run { return }
            let failure: RemoteCacheFetchError
            if let fetchError = error as? RemoteCacheFetchError { failure = fetchError }
            else { failure = RemoteCacheHTTPTransport.classifyTransportError(error) }
            if failure == .endedEarly { noteEarlyBodyEnd(registrationID: run.registrationID) }
            if failure == .timedOut || failure == .upstream {
                noteUpstreamNetworkFailure(failure, priority: run.priority, registrationID: run.registrationID)
            } else {
                clearPlayerAwaitingFirstByte(registrationID: run.registrationID)
            }
            run.failure = failure
        }
    }

    /// Consumes bytes from `exchange` up to `end` (the Content-Range upper bound).
    /// Returns true if the run stopped cleanly at a block boundary because the next block
    /// is already present in the store or being fetched by another active run.
    private func consume(_ exchange: RemoteCacheHTTPExchange, activeUpstream: RemoteCacheUpstream,
                         through end: Int64, requestStart: Int64, into run: Run) async throws -> Bool {
        var chunk = Data()
        var consumed = 0
        while run.position < end {
            try await waitWhileSuspended(run)
            if run.suspendedTimedOut { return true }
            if invalidated { throw RemoteCacheFetchError.changed }
            try Task.checkCancellation()
            let block = alignedBlock(run.position, total: run.total)
            if run.position == block.lowerBound, run.claimedBlock != block.lowerBound {
                // M7 + failures:F1: re-verify the upstream authorizer off the fetcher actor (and off
                // the main thread) at every new block boundary inside a run, at most one at a time.
                if run.position > requestStart, activeUpstream.authorize != nil {
                    try await RemoteCacheHTTPTransport.verifyAuthorizerOffActor(activeUpstream)
                    try Task.checkCancellation()
                    if run.suspendedTimedOut || run.finished { return true }
                    if invalidated { throw RemoteCacheFetchError.changed }
                }
                if let lease = runLease(for: run) {
                    if await fastHasBlock(at: run.position, lease: lease) ||
                        writes[block.lowerBound] != nil ||
                        competingRun(for: block, excludingRun: run.id, priority: run.priority,
                                     transcriptionScope: run.transcriptionScope) {
                        if invalidated { throw RemoteCacheFetchError.changed }
                        run.limit = run.position
                        return true
                    }
                    if invalidated { throw RemoteCacheFetchError.changed }
                }
                try Task.checkCancellation()
                run.claimedBlock = block.lowerBound
            }
            if consumed == chunk.count {
                guard let bytes = try await exchange.next() else {
                    // failures:F5: no-data is a property of the whole run, not a single retry response.
                    let requiredPrefix = min(Int64(4), run.total - run.start)
                    if run.position - run.start < requiredPrefix {
                        throw RemoteCacheFetchError.endedEarly
                    }
                    throw AttemptFailure.prematureEOF
                }
                try Task.checkCancellation()
                if invalidated { throw RemoteCacheFetchError.changed }
                if bytes.isEmpty { continue }
                run.awaitingPostResumeByte = false
                endFirstByteWait(for: run)
                guard Int64(bytes.count) <= end - run.position else {
                    throw RemoteCacheFetchError.invalidResponse
                }
                chunk = bytes
                consumed = 0
            }
            let width = min(chunk.count - consumed, Int(block.upperBound - run.position))
            let first = chunk.startIndex + consumed
            let startOffset = run.position
            buffer(chunk.subdata(in: first..<(first + width)), at: startOffset, in: run, response: exchange.response)
            consumed += width
        }
        if run.position == end {
            if let extra = try await exchange.next(), !extra.isEmpty {
                throw RemoteCacheFetchError.invalidResponse
            }
        }
        return false
    }

    private func adoptFallback(_ exchange: RemoteCacheHTTPExchange, reader id: UUID,
                               range: Range<Int64>, total: Int64, partial: Bool) throws -> Response {
        let http = exchange.response
        let response = Self.rawResponse(http)
        readers[id]?.ranged = false
        if invalidated, let content = Self.parseContentRange(http), content.range.contains(range.lowerBound) {
            readers[id]?.raw = RawBody(exchange: exchange, output: range, stageLength: nil,
                                      remaining: Int64(content.range.count), offset: content.range.lowerBound)
            return Self.rangedResponse(range, total: total, partial: partial, contentType: response.contentType)
        }
        guard response.status == 200 else {
            return try adoptRaw(exchange, id: id, method: "GET")
        }
        if identity.requiresRealSeek && range.lowerBound > 0 {
            exchange.cancel()
            throw RemoteCacheFetchError.invalidResponse
        }
        guard response.contentLength == total, Self.identityEncoded(http) else {
            exchange.cancel()
            throw RemoteCacheFetchError.invalidResponse
        }
        let mayStage = readers[id]?.lease != nil && range.lowerBound == 0 && range.upperBound == total && Self.storable(http)
        readers[id]?.raw = RawBody(exchange: exchange, output: range, stageLength: mayStage ? total : nil, remaining: total)
        let now = clock()
        speedWindow.markStart(at: now)
        noteWindow(nil, for: readers[id], at: now)
        return Self.rangedResponse(range, total: total, partial: partial,
                                   contentType: response.contentType ?? readers[id]?.contentTypeHint)
    }

    private func probeHead(_ id: UUID, range: Range<Int64>, total: Int64, rangeHeader: String?) async throws -> Response {
        let exchange = try await upstream(id, method: "GET", range: "bytes=0-0")
        defer { exchange.cancel() }
        clearPlayerAwaitingFirstByte(registrationID: readers[id]?.registrationID)
        let http = exchange.response
        let raw = Self.rawResponse(http)
        let code = http.statusCode
        guard [200, 206, 405, 416, 501].contains(code) else { return raw }
        if identity.requiresRealSeek && range.lowerBound > 0 && code == 200 {
            throw RemoteCacheFetchError.invalidResponse
        }
        let observed = Self.observedLength(http, raw: raw)
        if (observed != nil && observed != total) || Self.validatorStatus(identity, http) == false {
            await invalidateRepresentation()
        } else if observed == total, Self.identityEncoded(http), code == 200 || code == 206 {
            return Self.rangedResponse(range, total: total, partial: rangeHeader != nil,
                                       contentType: raw.contentType ?? readers[id]?.contentTypeHint)
        }
        exchange.cancel()
        let original = try await upstream(id, method: "HEAD", range: rangeHeader)
        defer { original.cancel() }
        clearPlayerAwaitingFirstByte(registrationID: readers[id]?.registrationID)
        return Self.rawResponse(original.response)
    }

    private func openRaw(_ id: UUID, method: String, rangeHeader: String?, range: Range<Int64>?) async throws -> Response {
        let exchange = try await upstream(id, method: method, range: rangeHeader)
        if identity.requiresRealSeek, rangeHeader != nil, (range?.lowerBound ?? 1) > 0,
           exchange.response.statusCode == 200 {
            exchange.cancel()
            throw RemoteCacheFetchError.invalidResponse
        }
        return try adoptRaw(exchange, id: id, method: method)
    }

    private func adoptRaw(_ exchange: RemoteCacheHTTPExchange, id: UUID, method: String) throws -> Response {
        let response = Self.rawResponse(exchange.response)
        if !(200...299).contains(response.status) || method == "HEAD" {
            clearPlayerAwaitingFirstByte(registrationID: readers[id]?.registrationID)
        }
        readers[id]?.ranged = false
        // A 206 without Content-Range is passed through like the origin sent it; only a partial
        // response whose bytes are content-encoded cannot be described faithfully and is refused.
        if method == "GET", response.status == 206, !Self.identityEncoded(exchange.response) {
            exchange.cancel()
            throw RemoteCacheFetchError.invalidResponse
        }
        if method == "HEAD" || readers[id] == nil {
            exchange.cancel()
        } else {
            readers[id]?.raw = RawBody(exchange: exchange, output: nil, stageLength: nil, remaining: response.contentLength)
            let now = clock()
            speedWindow.markStart(at: now)
            noteWindow(nil, for: readers[id], at: now)
        }
        return response
    }

    private func readRaw(_ id: UUID, raw initial: RawBody, lease: RemoteByteStore.Lease?) async throws -> Data? {
        var raw = initial
        defer { readers[id]?.rawWaitSince = nil }
        let readerPriority = readers[id]?.priority ?? .background
        let readerRegistrationID = readers[id]?.registrationID
        do {
            while (raw.output.map { raw.offset < $0.upperBound } ?? true) || raw.stageLength != nil {
                if raw.remaining != 0 { let start = readers[id]?.rawRequestBeganAt ?? clock(); readers[id]?.rawWaitSince = start }
                let next = try await raw.exchange.next()
                readers[id]?.rawWaitSince = nil
                readers[id]?.rawRequestBeganAt = nil
                guard let body = next else {
                    guard raw.remaining == nil || raw.remaining == 0 else { throw RemoteCacheFetchError.invalidResponse }
                    noteDeliveredBytes(0, complete: true)
                    break
                }
                try Task.checkCancellation()
                guard readers[id] != nil else { throw CancellationError() }
                let size = Int64(body.count)
                guard size <= Int64.max - raw.offset, raw.remaining.map({ size <= $0 }) ?? true else {
                    throw RemoteCacheFetchError.invalidResponse
                }
                noteDeliveredBytes(body.count)
                let now = clock()
                speedWindow.record(body.count, at: now)
                noteWindow(body.count, for: readers[id], at: now)
                if let remaining = raw.remaining { raw.remaining = remaining - size }
                let start = raw.offset
                raw.offset += size
                if raw.stageLength != nil, let lease {
                    raw.staged.append(body)
                    var blockStart = raw.offset - Int64(raw.staged.count)
                    while Int64(raw.staged.count) >= store.blockSize {
                        let width = Int(store.blockSize)
                        let block = Data(raw.staged.prefix(width))
                        raw.staged.removeFirst(width)
                        _ = await store.write(block, at: blockStart, for: identity, lease: lease,
                                              contentType: raw.exchange.response.mimeType, staging: true)
                        blockStart += store.blockSize
                    }
                }
                let startOfOutput = max(start, raw.output?.lowerBound ?? start)
                let endOfOutput = min(raw.offset, raw.output?.upperBound ?? raw.offset)
                if startOfOutput < endOfOutput {
                    if let lease, raw.offset == raw.stageLength {
                        // Publish before the last promised byte, after confirming clean upstream EOF.
                        guard try await raw.exchange.next() == nil else { throw RemoteCacheFetchError.invalidResponse }
                        noteDeliveredBytes(0, complete: true)
                        try Task.checkCancellation()
                        if !raw.staged.isEmpty {
                            _ = await store.write(raw.staged, at: raw.offset - Int64(raw.staged.count), for: identity,
                                                  lease: lease, contentType: raw.exchange.response.mimeType, staging: true)
                        }
                        _ = await store.commit(lease)
                        finishRaw(id, raw: raw)
                    } else {
                        readers[id]?.raw = raw
                    }
                    let first = body.startIndex + Int(startOfOutput - start)
                    let last = body.startIndex + Int(endOfOutput - start)
                    return body.subdata(in: first..<last)
                }
            }
            finishRaw(id, raw: raw)
            return nil
        } catch {
            if !Task.isCancelled, readers[id] != nil, let fetchError = error as? RemoteCacheFetchError {
                if fetchError == .endedEarly { noteEarlyBodyEnd(registrationID: readerRegistrationID) }
                if fetchError == .timedOut || fetchError == .upstream {
                    noteUpstreamNetworkFailure(fetchError, priority: readerPriority, registrationID: readerRegistrationID)
                } else {
                    clearPlayerAwaitingFirstByte(registrationID: readerRegistrationID)
                }
            }
            finishRaw(id, raw: raw)
            throw error
        }
    }

    private func finishRaw(_ id: UUID, raw: RawBody) {
        raw.exchange.cancel()
        readers[id]?.raw = nil
    }

    private func upstream(for run: Run, method: String, range: String?,
                          requestHandle: RemoteCacheRequestHandle) async throws -> (RemoteCacheHTTPExchange, RemoteCacheUpstream) {
        let original = readers[run.primaryOwner]?.upstream ?? run.upstream
        let refresh = readers[run.primaryOwner]?.refresh ?? run.refresh
        let playerReader = run.priority == .player ? run.primaryOwner : nil
        let firstByteToken = run.priority == .player ? run.id : nil
        return try await openWithRefresh(original: original, refresh: refresh, method: method, range: range,
                                         priority: run.priority, registrationID: run.registrationID,
                                         playerReader: playerReader, firstByteToken: firstByteToken,
                                         requestHandle: requestHandle, runID: run.id, transcriptionScope: run.transcriptionScope)
    }

    private func upstream(_ id: UUID, method: String, range: String?) async throws -> RemoteCacheHTTPExchange {
        guard let reader = readers[id] else { throw CancellationError() }
        let playerReader = reader.priority == .player ? id : nil
        let handle = reader.transcriptionScope.map { _ in RemoteCacheRequestHandle(kind: .background) }
        defer { readers[id]?.rawWaitSince = nil }
        notePlayerAwaitingFirstByte(priority: reader.priority, registrationID: reader.registrationID)
        do {
            return try await openWithRefresh(original: reader.upstream, refresh: reader.refresh, method: method, range: range,
                                             priority: reader.priority, registrationID: reader.registrationID,
                                             playerReader: playerReader, firstByteToken: nil,
                                             requestHandle: handle, runID: nil, transcriptionScope: reader.transcriptionScope).0
        } catch let error as RemoteCacheFetchError {
            if !Task.isCancelled, readers[id] != nil {
                if error == .endedEarly {
                    noteEarlyBodyEnd(registrationID: reader.registrationID)
                }
                if error == .timedOut || error == .upstream {
                    noteUpstreamNetworkFailure(error, priority: reader.priority, registrationID: reader.registrationID)
                } else {
                    clearPlayerAwaitingFirstByte(registrationID: reader.registrationID)
                }
            }
            throw error
        }
    }

    private func openWithRefresh(original: RemoteCacheUpstream, refresh: Refresh?, method: String, range: String?,
                                 priority: RemoteCachePriority, registrationID: UUID?, playerReader: UUID?,
                                 firstByteToken: UUID?,
                                 requestHandle: RemoteCacheRequestHandle?,
                                 runID: UUID?, transcriptionScope: RemoteCacheHostScheduler.TranscriptionScope?) async throws -> (RemoteCacheHTTPExchange, RemoteCacheUpstream) {
        // Only the active player registration can retain a verified refusal. Never retain
        // requests or credentials; a later open of the same file has a different registration.
        let readRegistration = priority == .player && method == "GET" ? registrationID : nil
        func checkRegistration() throws {
            if let readRegistration, quarkFSReadRefusals.contains(readRegistration) {
                throw RemoteCacheFetchError.quarkFSReadRefused
            }
        }
        func refuse(_ registrationID: UUID) throws -> Never {
            guard !Task.isCancelled, requestHandle?.wasPreempted != true,
                  !retiredRegistrations.contains(registrationID), let playerReader,
                  readers[playerReader]?.registrationID == registrationID else { throw CancellationError() }
            if let runID {
                guard let run = runs[runID], !run.finished, run.registrationID == registrationID,
                      run.primaryOwner == playerReader else { throw CancellationError() }
            }
            quarkFSReadRefusals.insert(registrationID)
            throw RemoteCacheFetchError.quarkFSReadRefused
        }
        func checkRead(_ exchange: RemoteCacheHTTPExchange) throws {
            guard exchange.quarkFSReadRefused, let readRegistration else { return }
            exchange.cancel()
            requestHandle?.detachHop()
            try refuse(readRegistration)
        }
        try checkRegistration()
        let previous = renewals.last(where: { $0.original == original && $0.result != nil })
        let attempted = previous?.result ?? original
        // Mark when the fetcher submits the request, not when a reader opens or a cache hit is served.
        if method == "GET", let runID, let run = runs[runID], run.readWaitSince == nil {
            run.readWaitSince = clock()
        }
        if method == "GET", let playerReader {
            let now = clock()
            if let runID { readers[playerReader]?.rawRequestBeganAt = runs[runID]?.readWaitSince }
            else {
                readers[playerReader]?.rawRequestBeganAt = now
                readers[playerReader]?.rawWaitSince = now
            }
        }
        let exchange = try await transport.open(attempted, method: method, range: range,
                                                priority: priority, playerReader: playerReader,
                                                firstByteToken: firstByteToken, requestHandle: requestHandle,
                                                transcriptionScope: transcriptionScope)
        try checkRead(exchange)
        guard [401, 403, 410].contains(exchange.response.statusCode), let refresh else {
            return (exchange, attempted)
        }
        exchange.cancel()
        requestHandle?.detachHop()
        try checkRegistration()
        if let recover = exchange.recoverUnauthorizedRequest {
            do { try await recover() }
            catch is CancellationError { throw CancellationError() }
            catch { throw RemoteCacheFetchError.refreshFailed }
        }
        try checkRegistration()
        // A slow 403 from an older generation may arrive after another reader has already renewed.
        // Reuse only that newer result, never an already-finished task for a URL that rotated A→B→A.
        let fresh: RemoteCacheUpstream
        if let newest = renewals.last(where: { $0.original == original && $0.result != nil }),
           newest.id != previous?.id, let result = newest.result {
            fresh = result
        } else {
            do {
                fresh = try await renew(original: original, attempted: attempted, refresh: refresh)
            } catch RemoteCacheFetchError.quarkFSReadRefused {
                // The shared renewal's own tiny GET was refused. Each waiter independently
                // checks its current owner and registration before recording that result.
                guard let readRegistration, original.authorize?.quarkFSReadScope?(original.url) == true else {
                    throw RemoteCacheFetchError.refreshFailed
                }
                try refuse(readRegistration)
            }
        }
        try Task.checkCancellation()
        try checkRegistration()
        do {
            let refreshedExchange = try await transport.open(fresh, method: method, range: range,
                                                             priority: priority, playerReader: playerReader,
                                                             firstByteToken: firstByteToken, requestHandle: requestHandle,
                                                             transcriptionScope: transcriptionScope)
            try checkRead(refreshedExchange)
            return (refreshedExchange, fresh)
        } catch is CancellationError {
            throw CancellationError()
        } catch let error as RemoteCacheFetchError {
            if runID == nil && error == .endedEarly { noteEarlyBodyEnd(registrationID: registrationID) }
            throw error
        } catch {
            if DriveFileBodyFailure.isBodyFailure(error) {
                if runID == nil { noteEarlyBodyEnd(registrationID: registrationID) }
                throw RemoteCacheFetchError.endedEarly
            }
            throw RemoteCacheHTTPTransport.classifyTransportError(error)
        }
    }

    /// Share only active renewals. An individual reader must be able to leave even if the provider
    /// is still resolving another reader's URL. Orphaned/late completions never repopulate the cache.
    private func renew(original: RemoteCacheUpstream, attempted: RemoteCacheUpstream,
                       refresh: @escaping Refresh) async throws -> RemoteCacheUpstream {
        let waiterID = UUID()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                guard !Task.isCancelled else { continuation.resume(throwing: CancellationError()); return }
                if let index = renewals.lastIndex(where: {
                    $0.original == original && $0.attempted == attempted && $0.result == nil
                }) {
                    renewals[index].waiters[waiterID] = continuation
                    return
                }
                let id = UUID()
                let task = Task { [weak self] in
                    let outcome: Result<RemoteCacheUpstream, Error>
                    do { outcome = .success(try await refresh()) }
                    catch is CancellationError { outcome = .failure(CancellationError()) }
                    catch let error as FlayerError where QuarkFSBridge.isReadRefusal(error) {
                        outcome = .failure(RemoteCacheFetchError.quarkFSReadRefused)
                    }
                    catch { outcome = .failure(RemoteCacheFetchError.refreshFailed) }
                    await self?.finishRenewal(id, outcome: outcome)
                }
                renewals.append(Renewal(id: id, original: original, attempted: attempted, task: task,
                                        waiters: [waiterID: continuation]))
            }
        } onCancel: {
            Task { await self.cancelRenewalWaiter(waiterID) }
        }
    }

    #if DEBUG
    var renewalWaiterCountForTesting: Int { renewals.reduce(0) { $0 + $1.waiters.count } }
    #endif

    private func cancelRenewalWaiter(_ waiterID: UUID) {
        guard let index = renewals.firstIndex(where: { $0.waiters[waiterID] != nil }),
              let waiter = renewals[index].waiters.removeValue(forKey: waiterID) else { return }
        if renewals[index].waiters.isEmpty { renewals.remove(at: index).task.cancel() }
        waiter.resume(throwing: CancellationError())
    }

    private func finishRenewal(_ id: UUID, outcome: Result<RemoteCacheUpstream, Error>) {
        guard let index = renewals.firstIndex(where: { $0.id == id }) else { return }
        var done = renewals.remove(at: index)
        let waiters = done.waiters
        if case .success(let value) = outcome {
            done.waiters.removeAll()
            done.result = value
            renewals.removeAll { $0.original == done.original && $0.result != nil }
            renewals.append(done)
            if renewals.lazy.filter({ $0.result != nil }).count > 8,
               let oldest = renewals.firstIndex(where: { $0.result != nil }) { renewals.remove(at: oldest) }
        }
        for waiter in waiters.values { waiter.resume(with: outcome) }
    }

    private func alignedBlock(_ offset: Int64, total: Int64) -> Range<Int64> {
        let start = offset - offset % store.blockSize
        return start..<(start + min(store.blockSize, total - start))
    }

    private func invalidateRepresentation() async {
        invalidated = true
        signal()
        if readers.values.contains(where: { $0.lease != nil }) { await store.remove(identity) }
        signal()
    }

    private func signal() {
        revision &+= 1
        let active = waiters
        waiters.removeAll()
        for waiter in active.values { waiter.resume() }
    }

    private func wait(after observed: UInt64) async throws {
        let id = UUID()
        await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                if Task.isCancelled || revision != observed { continuation.resume() }
                else { waiters[id] = continuation }
            }
        } onCancel: {
            Task { await self.cancelWait(id) }
        }
        try Task.checkCancellation()
    }

    private func cancelWait(_ id: UUID) {
        waiters.removeValue(forKey: id)?.resume()
    }

    private static func rangedResponse(_ range: Range<Int64>, total: Int64, partial: Bool, contentType: String?) -> Response {
        Response(status: partial ? 206 : 200, contentType: contentType, contentLength: range.upperBound - range.lowerBound,
                 contentRange: partial && !range.isEmpty ? "bytes \(range.lowerBound)-\(range.upperBound - 1)/\(total)" : nil,
                 acceptsRanges: true)
    }

    private static func rawResponse(_ http: HTTPURLResponse) -> Response {
        let content = parseContentRange(http)
        let unsatisfied = http.value(forHTTPHeaderField: "Content-Range").flatMap { value -> String? in
            guard http.statusCode == 416, value.hasPrefix("bytes */"), let total = integer(value.dropFirst(8)) else { return nil }
            return "bytes */\(total)"
        }
        let satisfied = content.map { "bytes \($0.range.lowerBound)-\($0.range.upperBound - 1)/\($0.total.map(String.init) ?? "*")" }
        let length = identityEncoded(http) ? http.value(forHTTPHeaderField: "Content-Length").flatMap { integer($0[...]) } : nil
        let type = http.value(forHTTPHeaderField: "Content-Type").flatMap { value in
            value.utf8.count <= 256 && value.utf8.allSatisfy { (32...126).contains($0) } ? value : nil
        }
        return Response(status: http.statusCode, contentType: type, contentLength: length,
                        contentRange: satisfied ?? unsatisfied,
                        acceptsRanges: http.value(forHTTPHeaderField: "Accept-Ranges")?.lowercased() == "bytes" || satisfied != nil)
    }

    private static func observedLength(_ response: HTTPURLResponse, raw: Response) -> Int64? {
        switch raw.status {
        case 200: return raw.contentLength
        case 206: return parseContentRange(response)?.total
        case 416: return raw.contentRange.flatMap { integer($0.dropFirst(8)) }
        default: return nil
        }
    }

    /// Shared by range reads, the first-byte metadata probe and full-file WebDAV sidecar validation.
    static func parseContentRange(_ http: HTTPURLResponse) -> (range: Range<Int64>, total: Int64?)? {
        guard http.statusCode == 206, let value = http.value(forHTTPHeaderField: "Content-Range"),
              value.lowercased().hasPrefix("bytes ") else { return nil }
        let sides = value.dropFirst(6).split(separator: "/", omittingEmptySubsequences: false)
        guard sides.count == 2 else { return nil }
        let edges = sides[0].split(separator: "-", omittingEmptySubsequences: false)
        guard edges.count == 2, let start = integer(edges[0]), let end = integer(edges[1]), end >= start,
              end < Int64.max else { return nil }
        let total = integer(sides[1])
        guard sides[1] == "*" || total.map({ end < $0 }) == true else { return nil }
        return (start..<(end + 1), total)
    }

    private static func integer(_ value: Substring) -> Int64? {
        guard !value.isEmpty, value.utf8.allSatisfy({ (48...57).contains($0) }) else { return nil }
        return Int64(value)
    }

    private static func identityEncoded(_ response: HTTPURLResponse) -> Bool {
        let coding = response.value(forHTTPHeaderField: "Content-Encoding")?.lowercased()
        return coding == nil || coding == "identity"
    }

    private static func storable(_ response: HTTPURLResponse) -> Bool {
        let cacheControl = response.value(forHTTPHeaderField: "Cache-Control") ?? ""
        return !cacheControl.split(separator: ",").contains { $0.trimmingCharacters(in: .whitespaces).lowercased() == "no-store" }
    }

    /// Opaque ETags compare byte-for-byte. Never authorize a retry with a weak, unquoted
    /// or combined header. Very long tags can still play but cannot opt into this recovery.
    private static func bridgeBodyTag(_ response: HTTPURLResponse) -> Data? {
        guard response.statusCode == 200 || response.statusCode == 206,
              let tag = strongETag(response), (2...1024).contains(tag.utf8.count),
              tag.utf8.first == 34, tag.utf8.last == 34,
              tag.utf8.dropFirst().dropLast().allSatisfy({ $0 == 33 || (35...126).contains($0) || $0 >= 128 }) else {
            return nil
        }
        return Data(tag.utf8)
    }

    private static func strongETag(_ response: HTTPURLResponse) -> String? {
        guard let raw = response.value(forHTTPHeaderField: "ETag")?
            .trimmingCharacters(in: .whitespacesAndNewlines),
              !raw.isEmpty,
              !raw.lowercased().hasPrefix("w/") else { return nil }
        return raw
    }

    private static func httpLastModifiedDate(_ response: HTTPURLResponse) -> Date? {
        response.value(forHTTPHeaderField: "Last-Modified").flatMap { value in
            let formatter = DateFormatter()
            formatter.locale = Locale(identifier: "en_US_POSIX")
            formatter.timeZone = TimeZone(secondsFromGMT: 0)
            formatter.dateFormat = "EEE',' dd MMM yyyy HH':'mm':'ss z"
            return formatter.date(from: value)
        }
    }

    private static func httpLastModifiedSeconds(_ response: HTTPURLResponse) -> Int64? {
        guard let date = httpLastModifiedDate(response), date.timeIntervalSince1970.isFinite else { return nil }
        return Int64(floor(date.timeIntervalSince1970))
    }

    private static func validatorStatus(_ identity: RemoteCacheIdentity, _ response: HTTPURLResponse) -> Bool? {
        guard response.statusCode == 200 || response.statusCode == 206 else { return nil }
        return identity.validator?.matches(etag: response.value(forHTTPHeaderField: "ETag"),
                                           lastModified: httpLastModifiedDate(response))
    }
}
