import Foundation
import Network
import os

/// Observes whether the current network path is metered (expensive or constrained).
/// Live uses `NWPathMonitor`; tests inject a deterministic stub.
protocol DriveMeteredPathMonitoring: AnyObject, Sendable {
    var isMetered: Bool { get }
    func start(_ onChange: @escaping @Sendable (Bool) -> Void)
    func stop()
}

final class SystemDriveMeteredPathMonitor: DriveMeteredPathMonitoring, @unchecked Sendable {
    private let lock = NSLock()
    private var monitor: NWPathMonitor?
    private var metered = false
    private let queue = DispatchQueue(label: "Flayer.DrivePicture.MeteredPath", qos: .utility)

    var isMetered: Bool { lock.withLock { metered } }

    func start(_ onChange: @escaping @Sendable (Bool) -> Void) {
        guard !ArtworkOnlineEnvironment.isIsolated else { return }
        lock.lock()
        guard monitor == nil else { lock.unlock(); return }
        let nw = NWPathMonitor()
        monitor = nw
        lock.unlock()
        nw.pathUpdateHandler = { [weak self] path in
            let next = path.status == .satisfied && (path.isExpensive || path.isConstrained)
            guard let self else { return }
            let changed = self.lock.withLock { () -> Bool in
                guard self.metered != next else { return false }
                self.metered = next
                return true
            }
            if changed { onChange(next) }
        }
        nw.start(queue: queue)
    }

    func stop() {
        let nw = lock.withLock { () -> NWPathMonitor? in
            let old = monitor
            monitor = nil
            return old
        }
        nw?.cancel()
    }

    deinit { stop() }
}

final class StaticDriveMeteredPathMonitor: DriveMeteredPathMonitoring, @unchecked Sendable {
    private let lock = NSLock()
    private var metered: Bool
    private var handler: (@Sendable (Bool) -> Void)?

    init(isMetered: Bool = false) { self.metered = isMetered }

    var isMetered: Bool { lock.withLock { metered } }

    func setMetered(_ value: Bool) {
        let callback = lock.withLock { () -> (@Sendable (Bool) -> Void)? in
            guard metered != value else { return nil }
            metered = value
            return handler
        }
        callback?(value)
    }

    func start(_ onChange: @escaping @Sendable (Bool) -> Void) {
        lock.withLock { handler = onChange }
    }

    func stop() {
        lock.withLock { handler = nil }
    }
}

extension DrivePictureFailure {
    init?(_ failure: PosterFrameFailure) {
        switch failure {
        case .noData: self = .noData
        case .timedOut: self = .timedOut
        case .metered: self = .metered
        case .budgetExhausted: self = .budgetExhausted
        case .notVideo: self = .notVideo
        case .unavailable: self = .unavailable
        case .deferredForPlayback: return nil
        }
    }
}

/// Byte-capped LRU for in-memory `.picture` states so browsing large folders never retains unbounded
/// JPEG bytes in RAM (core:B-2 / pct:B1). Must be accessed under `LiveDrivePictureService.lock`.
private final class DrivePictureMemoryLRU {
    final class Node {
        let key: String
        var picture: DrivePicture
        var sourceHash: String
        var driveID: String?
        var byteSize: Int
        var prev: Node?
        var next: Node?

        init(key: String, picture: DrivePicture, sourceHash: String, driveID: String?) {
            self.key = key
            self.picture = picture
            self.sourceHash = sourceHash
            self.driveID = driveID
            self.byteSize = picture.imageData.count
        }
    }

    let byteLimit: Int
    private var map: [String: Node] = [:]
    private var head: Node?
    private var tail: Node?
    private(set) var totalBytes: Int = 0

    init(byteLimit: Int) {
        self.byteLimit = max(0, byteLimit)
    }

    func get(_ key: String) -> DrivePicture? {
        guard let node = map[key] else { return nil }
        moveToHead(node)
        return node.picture
    }

    func set(_ key: String, picture: DrivePicture, sourceHash: String, driveID: String?) {
        if let existing = map[key] {
            removeNode(existing)
            map[key] = nil
            totalBytes -= existing.byteSize
        }
        let size = picture.imageData.count
        guard byteLimit > 0, size <= byteLimit else { return }
        let node = Node(key: key, picture: picture, sourceHash: sourceHash, driveID: driveID)
        map[key] = node
        insertAtHead(node)
        totalBytes += size
        while totalBytes > byteLimit, let victim = tail {
            removeNode(victim)
            map[victim.key] = nil
            totalBytes -= victim.byteSize
        }
    }

    func remove(_ key: String) {
        guard let node = map.removeValue(forKey: key) else { return }
        removeNode(node)
        totalBytes -= node.byteSize
    }

    func removeAll(where shouldRemove: (Node) -> Bool) {
        let victims = map.values.filter(shouldRemove)
        for node in victims {
            map[node.key] = nil
            removeNode(node)
            totalBytes -= node.byteSize
        }
    }

    func removeAll() {
        var cur = head
        while let node = cur {
            let next = node.next
            node.prev = nil
            node.next = nil
            cur = next
        }
        head = nil
        tail = nil
        map.removeAll()
        totalBytes = 0
    }

    deinit { removeAll() }

    private func insertAtHead(_ node: Node) {
        node.prev = nil
        node.next = head
        head?.prev = node
        head = node
        if tail == nil { tail = node }
    }

    private func removeNode(_ node: Node) {
        let prev = node.prev
        let next = node.next
        if let prev { prev.next = next } else { head = next }
        if let next { next.prev = prev } else { tail = prev }
        node.prev = nil
        node.next = nil
    }

    private func moveToHead(_ node: Node) {
        guard head !== node else { return }
        removeNode(node)
        insertAtHead(node)
    }
}

/// Process-wide per-drive remote slot and slow-drive backoff coordinator shared across all
/// `LiveDrivePictureService` instances in the app (page, overlay panel, and multiple windows — whole:F7).
///
/// Keyed by `driveID` (`DriveBrowserSource.remote(driveID:)`), so two configured accounts on the same host
/// (distinct provider IDs) are tracked as two separate drives (live:F5).
///
/// Lock order: always acquire `LiveDrivePictureService.lock` before `RemoteDrivePictureCoordinator.lock`.
/// This coordinator never invokes observer callbacks while holding its own lock.
final class RemoteDrivePictureCoordinator: @unchecked Sendable {
    static let shared = RemoteDrivePictureCoordinator()
    /// Escalating per-drive pause durations after consecutive remote `.timedOut` results (seconds).
    static let slowDriveBackoffSchedule: [TimeInterval] = [30, 60, 120, 240]
    /// Idle window after the last pause ended before an escalated backoff series ages out back to 30 s (live:F5).
    static let backoffResetIdleLifetime: TimeInterval = 600

    enum SlotOutcome: Sendable {
        case timeout
        case resetBackoff
        case neutral
    }

    struct TransitionResult {
        var cancelledTasks: [Task<Void, Never>] = []
        var observers: [@Sendable () -> Void] = []

        mutating func append(_ other: TransitionResult) {
            cancelledTasks.append(contentsOf: other.cancelledTasks)
            if !other.observers.isEmpty { observers = other.observers }
        }
    }

    private struct DriveBackoff {
        var consecutiveTimeouts = 0
        var pausedUntil: Date?
        var lastPauseEndedAt: Date?
        var generation: UInt64 = 0
        var pauseTask: Task<Void, Never>?
    }

    private let lock = NSLock()
    private let clock: @Sendable () -> Date
    private let sleep: LiveDrivePictureService.SleepFunction
    private var activeByDrive: [String: Int] = [:]
    private var driveBackoffs: [String: DriveBackoff] = [:]
    private var nextGeneration: UInt64 = 0
    private var observers: [UUID: @Sendable () -> Void] = [:]

    init(clock: @escaping @Sendable () -> Date = { Date() },
         sleep: @escaping LiveDrivePictureService.SleepFunction = { try await Task.sleep(for: $0) }) {
        self.clock = clock
        self.sleep = sleep
    }

    deinit {
        let tasks = lock.withLock { () -> [Task<Void, Never>] in
            let all = driveBackoffs.values.compactMap(\.pauseTask)
            driveBackoffs.removeAll()
            observers.removeAll()
            return all
        }
        for task in tasks { task.cancel() }
    }

    static func backoffDuration(forConsecutiveTimeouts count: Int) -> TimeInterval {
        guard count > 0 else { return 0 }
        return slowDriveBackoffSchedule[min(count - 1, slowDriveBackoffSchedule.count - 1)]
    }

    func observeChanges(_ observer: @escaping @Sendable () -> Void) -> UUID {
        let id = UUID()
        lock.withLock { observers[id] = observer }
        return id
    }

    func removeObserver(_ id: UUID) {
        lock.withLock { _ = observers.removeValue(forKey: id) }
    }

    /// Returns currently active per-drive pauses AND a `TransitionResult` whenever one or more expired pauses
    /// were cleared by the clock before their sleep task fired, so the caller cancels the stale timers and
    /// notifies sibling services outside both locks (live:F1).
    func activePauses(at now: Date, exceptObserverID: UUID?) -> (pauses: [String: Date], transition: TransitionResult) {
        lock.withLock {
            var active: [String: Date] = [:]
            var stale: [Task<Void, Never>] = []
            var expiredAny = false
            for driveID in Array(driveBackoffs.keys) {
                guard var backoff = driveBackoffs[driveID], let until = backoff.pausedUntil else { continue }
                if until > now {
                    active[driveID] = until
                } else {
                    backoff.pausedUntil = nil
                    backoff.lastPauseEndedAt = until
                    if let task = backoff.pauseTask { stale.append(task) }
                    backoff.pauseTask = nil
                    driveBackoffs[driveID] = backoff
                    expiredAny = true
                }
            }
            let transition = expiredAny
                ? TransitionResult(cancelledTasks: stale, observers: siblingObserversLocked(except: exceptObserverID))
                : TransitionResult()
            return (active, transition)
        }
    }

    /// Side-effect-free read of a drive's current active pause deadline (for tests and inspection).
    func pausedUntil(forDriveID driveID: String, at now: Date) -> Date? {
        lock.withLock {
            guard let until = driveBackoffs[driveID]?.pausedUntil, until > now else { return nil }
            return until
        }
    }

    /// Attempts to acquire one remote read slot for `driveID`. If an expired pause is cleared by the clock
    /// before its timer fired, returns its cancellation + sibling observers in `transition` so every waiting
    /// service is woken outside both locks (live:F1).
    func tryAcquireSlot(driveID: String, maxPerDrive: Int, at now: Date,
                        exceptObserverID: UUID?) -> (acquired: Bool, transition: TransitionResult) {
        lock.withLock {
            var transition = TransitionResult()
            if var backoff = driveBackoffs[driveID], let until = backoff.pausedUntil {
                if until > now {
                    return (false, transition)
                }
                backoff.pausedUntil = nil
                backoff.lastPauseEndedAt = until
                let stale = backoff.pauseTask.map { [$0] } ?? []
                backoff.pauseTask = nil
                driveBackoffs[driveID] = backoff
                transition = TransitionResult(cancelledTasks: stale, observers: siblingObserversLocked(except: exceptObserverID))
            }
            guard activeByDrive[driveID, default: 0] < maxPerDrive else { return (false, transition) }
            activeByDrive[driveID, default: 0] += 1
            return (true, transition)
        }
    }

    /// Atomically releases the drive's slot and applies the read's backoff outcome under one lock
    /// so no sibling window can acquire the drive between a timeout finishing and the pause starting.
    func finishSlot(driveID: String, outcome: SlotOutcome, at now: Date, exceptObserverID: UUID?) -> TransitionResult {
        lock.withLock {
            let remaining = (activeByDrive[driveID] ?? 1) - 1
            activeByDrive[driveID] = remaining > 0 ? remaining : nil
            var cancelled: [Task<Void, Never>] = []
            switch outcome {
            case .timeout:
                var backoff = driveBackoffs[driveID] ?? DriveBackoff()
                // live:F5: if the drive's last pause ended more than 10 minutes ago, age out the series to 30 s.
                if let lastEnded = backoff.lastPauseEndedAt,
                   now.timeIntervalSince(lastEnded) > Self.backoffResetIdleLifetime {
                    backoff.consecutiveTimeouts = 0
                    backoff.lastPauseEndedAt = nil
                }
                backoff.consecutiveTimeouts += 1
                let delay = Self.backoffDuration(forConsecutiveTimeouts: backoff.consecutiveTimeouts)
                nextGeneration &+= 1
                let generation = nextGeneration
                backoff.pausedUntil = now.addingTimeInterval(delay)
                backoff.generation = generation
                if let old = backoff.pauseTask { cancelled.append(old) }
                let sleeper = sleep
                backoff.pauseTask = Task.detached(priority: .utility) { [weak self] in
                    do { try await sleeper(.seconds(Int64(delay))) } catch { return }
                    guard !Task.isCancelled else { return }
                    self?.pauseTimerFired(driveID: driveID, generation: generation)
                }
                driveBackoffs[driveID] = backoff
            case .resetBackoff:
                if let removed = driveBackoffs.removeValue(forKey: driveID), let task = removed.pauseTask {
                    cancelled.append(task)
                }
            case .neutral:
                break
            }
            return TransitionResult(cancelledTasks: cancelled, observers: siblingObserversLocked(except: exceptObserverID))
        }
    }

    func resetDrive(_ driveID: String, exceptObserverID: UUID?) -> TransitionResult {
        lock.withLock {
            guard let removed = driveBackoffs.removeValue(forKey: driveID) else { return TransitionResult() }
            let tasks = removed.pauseTask.map { [$0] } ?? []
            return TransitionResult(cancelledTasks: tasks, observers: siblingObserversLocked(except: exceptObserverID))
        }
    }

    /// Resets one drive's pause and backoff series and notifies all registered services (callable from Settings
    /// even when no drive browser is currently open — live:F5).
    func resetDriveAndNotify(_ driveID: String) {
        let transition = resetDrive(driveID, exceptObserverID: nil)
        for task in transition.cancelledTasks { task.cancel() }
        for observer in transition.observers { observer() }
    }

    func resetDrives(matchingSourceHash sourceHash: String, exceptObserverID: UUID?) -> TransitionResult {
        lock.withLock {
            var tasks: [Task<Void, Never>] = []
            var changed = false
            for driveID in Array(driveBackoffs.keys)
            where DriveBrowserSource.remote(driveID: driveID).storageHash == sourceHash {
                if let removed = driveBackoffs.removeValue(forKey: driveID) {
                    changed = true
                    if let task = removed.pauseTask { tasks.append(task) }
                }
            }
            guard changed else { return TransitionResult() }
            return TransitionResult(cancelledTasks: tasks, observers: siblingObserversLocked(except: exceptObserverID))
        }
    }

    func resetAllBackoffs(exceptObserverID: UUID?) -> TransitionResult {
        lock.withLock {
            guard !driveBackoffs.isEmpty else { return TransitionResult() }
            let tasks = driveBackoffs.values.compactMap(\.pauseTask)
            driveBackoffs.removeAll()
            return TransitionResult(cancelledTasks: tasks, observers: siblingObserversLocked(except: exceptObserverID))
        }
    }

    /// Resets all drives' pause and backoff series and notifies all registered services (callable on history clear
    /// even when no drive browser is currently open — live:F5).
    func resetAllBackoffsAndNotify() {
        let transition = resetAllBackoffs(exceptObserverID: nil)
        for task in transition.cancelledTasks { task.cancel() }
        for observer in transition.observers { observer() }
    }

    private func siblingObserversLocked(except excludedID: UUID?) -> [@Sendable () -> Void] {
        observers.compactMap { id, callback in id == excludedID ? nil : callback }
    }

    private func pauseTimerFired(driveID: String, generation: UInt64) {
        let callbacks: [@Sendable () -> Void] = lock.withLock {
            guard var backoff = driveBackoffs[driveID], backoff.generation == generation else { return [] }
            backoff.lastPauseEndedAt = backoff.pausedUntil ?? clock()
            backoff.pausedUntil = nil
            backoff.pauseTask = nil
            driveBackoffs[driveID] = backoff
            return Array(observers.values)
        }
        for callback in callbacks { callback() }
    }
}

/// B7: live `DrivePictureService`.
///
/// - Calls return at once and are safe from the main actor; all disk and network work runs on detached utility tasks
///   and cache version checks read `DriveFrameCache.currentVersion` without touching disk I/O locks (core:B-1 / pct:B2).
/// - Source order per video (spec 3.1): online still / backdrop (B8) -> `drive-frames` disk cache (B9) ->
///   cached bytes in `RemoteMediaCache` (B6) -> drive frame / local share frame (B5) -> generated.
/// - Bounded visible-first queue (at most 60 entries, sorted by `request.order`); at most 1 concurrent remote read
///   per drive across the process (`RemoteDrivePictureCoordinator`), 3 overall remote reads, and 2 local/cached-bytes
///   ffmpeg reads (core:N-3); remote drive reads pause whenever `policy.networkMediaOpen` OR
///   `RemoteCacheHostScheduler.hasAnyActivePlayer` (core:S-1), while online stills and cached-bytes reads still proceed.
/// - When a remote read ends as `.timedOut`, that drive pauses picture reads with escalating per-drive backoff
///   (30 s, 60 s, 120 s, capped at 240 s), shared process-wide via `RemoteDrivePictureCoordinator`. The backoff series
///   ages out back to 30 s after 10 minutes idle (`backoffResetIdleLifetime`). Success, `.noData`, `.notVideo`,
///   `.budgetExhausted`, `readAgain`, toggling that drive's frame switch (even in Settings with no browser open),
///   removing the source, and clearing history reset the backoff; starting playback / `endSession()` does not reset it.
/// - `status.slowDrivePausedUntil` reports a drive's pause deadline ONLY while that drive is paused AND has at least
///   one foreground request waiting on it.
/// - In-memory `.picture` states live in a 48 MB byte-capped LRU that `endSession()` always empties regardless of
///   the history switch (core:B-2 / pct:B1); small states stay separate.
/// - One 30 s provisional rule (paused drive or not, queued or running its own read): any tile without a result after
///   `queueWaitLimit` (30 s) yields provisional `.generated(.waitedTooLong)` while staying subscribed and keeping
///   foreground priority; returning tiles past 30 s receive `.generated(.waitedTooLong)` directly without `.loading`.
///   When its read finishes later while still wanted, the real frame (or real failure) is delivered live. Only when the
///   tile scrolls away before its read starts does it move to the back of the queue to cache (or drop completely if it
///   left before 30 s and before starting).
/// - Local share reads run in an unstructured race against `localDeadline` (15 s) so a stale/hung SMB mount cannot
///   hold the 2 local permits indefinitely (core:S-6).
/// - Failures (except `.metered` and `.timedOut`) are remembered 24 h per `DriveFileIdentity.cacheKey` (memory
///   always; on disk only when `policy.persistHistory` is on and not a token/auth failure — pct:N3). Timed-out
///   remote and local reads are remembered in memory only for 10 minutes (never persisted to disk), and legacy 0.5.0
///   remote `.timedOut` disk rows are ignored and removed when encountered.
final class LiveDrivePictureService: DrivePictureService, @unchecked Sendable {
    typealias RemoteFrameReader = @Sendable (MediaSource, Bool, Duration) async -> RemotePosterSampleResult
    typealias SizedRemoteFrameReader = @Sendable (MediaSource, Int64?, Bool, Duration) async -> RemotePosterSampleResult
    typealias CachedBytesFrameReader = @Sendable (DriveFileIdentity, MediaSource) async -> PosterFrameOutcome?
    typealias CachedBytesSampler = @Sendable (RemoteCacheIdentity, URL, RemoteMediaCache, String, EmbeddedCoverTools, Duration) async -> PosterFrameOutcome
    typealias LocalFrameReader = @Sendable (URL) async -> PosterFrameOutcome
    typealias BlockingLocalFrameReader = @Sendable (URL) -> PosterFrameOutcome
    typealias SleepFunction = @Sendable (Duration) async throws -> Void

    static let defaultMaxQueueLength = 60
    static let defaultMaxPerDrive = 1
    static let defaultMaxRemote = 3
    static let defaultMaxLocal = 2
    /// Escalating per-drive pause durations after consecutive remote `.timedOut` results (seconds).
    static let slowDriveBackoffSchedule: [TimeInterval] = RemoteDrivePictureCoordinator.slowDriveBackoffSchedule
    /// Maximum abandoned (timed-out, still-blocked) local share/volume readers before further local
    /// requests fail fast as `.generated(.failed(.timedOut))` without spawning additional readers (R2-B2).
    static let defaultMaxAbandonedLocal = 2
    static let defaultMaxPreStage = 6
    static let defaultQueueWaitLimit: Duration = .seconds(30)
    static let defaultLocalDeadline: Duration = .seconds(15)
    static let defaultMemoryPictureByteLimit = 48 * 1024 * 1024
    /// Upper bound on in-memory 24 h failure entries so long sessions stay bounded (N-misc).
    static let maxMemoryFailures = 4_096

    static func slowDriveBackoffDuration(forConsecutiveTimeouts count: Int) -> TimeInterval {
        RemoteDrivePictureCoordinator.backoffDuration(forConsecutiveTimeouts: count)
    }

    /// Dedicated off-cooperative-pool dispatch queue for blocking local share/volume reads (R2-B2).
    private static let localBlockingQueue = DispatchQueue(label: "Flayer.DrivePicture.LocalBlocking", qos: .utility, attributes: .concurrent)

    private struct Subscriber {
        let id: UUID
        let continuation: AsyncStream<DrivePictureState>.Continuation
    }

    private enum Stage {
        case preStageQueued
        case preStageRunning
        case cachedBytesQueued
        case cachedBytesRunning
        case frameQueued
        case frameRunning
    }

    private final class Entry {
        let key: String
        var request: DrivePictureRequest
        let arrivalSeq: UInt64
        var stage: Stage
        var requeueGeneration: Int = 0
        var wasRequeued: Bool = false
        var didYieldWaitedTooLong: Bool = false
        var subscribers: [Subscriber] = []
        var waitTask: Task<Void, Never>?
        var workTask: Task<Void, Never>?
        var countedInBatch: Bool = false
        var deferredByPolicy: Bool = false
        var sessionEpoch: UInt64
        var folderBatchEpoch: UInt64
        var coveredCacheIdentity: RemoteCacheIdentity?

        init(key: String, request: DrivePictureRequest, arrivalSeq: UInt64, sessionEpoch: UInt64, folderBatchEpoch: UInt64) {
            self.key = key
            self.request = request
            self.arrivalSeq = arrivalSeq
            self.stage = .preStageQueued
            self.sessionEpoch = sessionEpoch
            self.folderBatchEpoch = folderBatchEpoch
        }

        var isQueued: Bool { stage == .preStageQueued || stage == .cachedBytesQueued || stage == .frameQueued }
        var hasStartedFrameRead: Bool { stage == .frameRunning }
        var isRemote: Bool { request.identity.source.isRemote }
        var driveID: String? { request.identity.source.driveID }
    }

    private struct MemoryFailure {
        let failure: DrivePictureFailure
        let sourceHash: String
        let expiresAt: Date
    }

    private struct MemoryState {
        let state: DrivePictureState
        let sourceHash: String
        let driveID: String?
    }

    private struct State {
        var policy = DrivePicturePolicy()
        var schedulerHasPlayer = false
        var status = DrivePictureSessionStatus()
        var statusListeners: [UUID: AsyncStream<DrivePictureSessionStatus>.Continuation] = [:]
        var entries: [String: Entry] = [:]
        var memoryPictures: DrivePictureMemoryLRU
        var memorySmallStates: [String: MemoryState] = [:]
        var memoryFailures: [String: MemoryFailure] = [:]
        var clearedFailureKeys: Set<String> = []
        var activePreStage = 0
        var activeRemote = 0
        var activeLocalShare = 0
        var activeCachedBytes = 0
        var abandonedLocal = 0
        var abandonedZeroWaiters: [CheckedContinuation<Void, Never>] = []
        var frameQueuedWaiters: [String: [CheckedContinuation<Void, Never>]] = [:]
        var nextArrivalSeq: UInt64 = 0
        var sessionEpoch: UInt64 = 0
        var folderBatchEpoch: UInt64 = 0
        var countedFailureKeys: [String: DrivePictureFailure] = [:]
        /// Remote file keys already counted into `status.driveReadsFinished` / `driveReadsTotal` in the active
        /// folder batch (whether via a live read or a remembered failure), so each file counts at most once
        /// (`merge:F3`, `merge:F4`).
        var countedFinishedKeys: Set<String> = []
        var seenCacheVersion = DriveFrameCacheVersion()
        var maxObservedQueueCount: Int = 0
        var backgroundDiskTasks: [UUID: Task<Void, Never>] = [:]

        var activeLocalPool: Int { activeLocalShare + activeCachedBytes }

        init(memoryPictureByteLimit: Int) {
            self.memoryPictures = DrivePictureMemoryLRU(byteLimit: memoryPictureByteLimit)
        }
    }

    private let lock = NSLock()
    private var state: State
    private let lookup: (any DriveOnlineLookup)?
    private let frameCache: DriveFrameCache
    private let remoteCache: RemoteMediaCache?
    private let drives: any RemoteDriveResolving
    private let hostScheduler: RemoteCacheHostScheduler?
    private let policyBox: DriveLivePolicyBox?
    private let driveCoordinator: RemoteDrivePictureCoordinator
    /// Dedicated atomic boolean reflecting the latest `persistHistory` switch so debounced `DriveFrameCache`
    /// flushes can check live policy without retaining `self` (F4).
    private let persistHistoryFlag: OSAllocatedUnfairLock<Bool>
    private let meteredMonitor: any DriveMeteredPathMonitoring
    private let allowAutomaticQuarkFSRemoteSampling: Bool
    private let remoteReader: SizedRemoteFrameReader
    private let customCachedBytesReader: CachedBytesFrameReader?
    private let cachedBytesSampler: CachedBytesSampler
    private let tools: EmbeddedCoverTools
    private let localReader: LocalFrameReader
    private let blockingLocalReader: BlockingLocalFrameReader?
    private let clock: @Sendable () -> Date
    private let sleep: SleepFunction
    private let remoteDeadline: Duration
    private let cachedBytesDeadline: Duration
    private let localDeadline: Duration
    private let queueWaitLimit: Duration
    private let maxQueueLength: Int
    private let maxPerDrive: Int
    private let maxRemote: Int
    private let maxLocal: Int
    private let maxAbandonedLocal: Int
    private let maxPreStage: Int
    private var schedulerObserverID: UUID?
    private var sourceRemovalObserverID: UUID?
    private var fullClearObserverID: UUID?
    private var coordinatorObserverID: UUID?

    init(lookup: (any DriveOnlineLookup)?,
         frameCache: DriveFrameCache,
         remoteCache: RemoteMediaCache? = nil,
         hostScheduler: RemoteCacheHostScheduler? = nil,
         drives: any RemoteDriveResolving = RemoteDriveRegistry.live,
         tools: EmbeddedCoverTools = .locate(),
         policyBox: DriveLivePolicyBox? = nil,
         driveCoordinator: RemoteDrivePictureCoordinator? = nil,
         meteredMonitor: any DriveMeteredPathMonitoring = SystemDriveMeteredPathMonitor(),
         allowAutomaticQuarkFSRemoteSampling: Bool = false,
         remoteReader: RemoteFrameReader? = nil,
         sizedRemoteReader: SizedRemoteFrameReader? = nil,
         cachedBytesReader: CachedBytesFrameReader? = nil,
         cachedBytesSampler: CachedBytesSampler? = nil,
         localReader: LocalFrameReader? = nil,
         blockingLocalReader: BlockingLocalFrameReader? = nil,
         clock: @escaping @Sendable () -> Date = { Date() },
         sleep: @escaping SleepFunction = { try await Task.sleep(for: $0) },
         remoteDeadline: Duration = PosterFrameSampler.defaultRemoteDeadline,
         cachedBytesDeadline: Duration = PosterFrameSampler.defaultCachedBytesDeadline,
         localDeadline: Duration = LiveDrivePictureService.defaultLocalDeadline,
         queueWaitLimit: Duration = LiveDrivePictureService.defaultQueueWaitLimit,
         memoryPictureByteLimit: Int = LiveDrivePictureService.defaultMemoryPictureByteLimit,
         maxQueueLength: Int = LiveDrivePictureService.defaultMaxQueueLength,
         maxPerDrive: Int = LiveDrivePictureService.defaultMaxPerDrive,
         maxRemote: Int = LiveDrivePictureService.defaultMaxRemote,
         maxLocal: Int = LiveDrivePictureService.defaultMaxLocal,
         maxAbandonedLocal: Int = LiveDrivePictureService.defaultMaxAbandonedLocal,
         maxPreStage: Int = LiveDrivePictureService.defaultMaxPreStage) {
        let resolvedScheduler = hostScheduler ?? remoteCache?.hostScheduler
        let initialPolicy = policyBox?.current ?? DrivePicturePolicy()
        self.state = State(memoryPictureByteLimit: memoryPictureByteLimit)
        self.lookup = lookup
        self.frameCache = frameCache
        self.remoteCache = remoteCache
        self.drives = drives
        self.hostScheduler = resolvedScheduler
        self.policyBox = policyBox
        self.driveCoordinator = driveCoordinator ?? RemoteDrivePictureCoordinator(clock: clock, sleep: sleep)
        self.persistHistoryFlag = OSAllocatedUnfairLock(initialState: initialPolicy.persistHistory)
        self.meteredMonitor = meteredMonitor
        self.allowAutomaticQuarkFSRemoteSampling = allowAutomaticQuarkFSRemoteSampling
        self.tools = tools
        if let sizedRemoteReader {
            self.remoteReader = sizedRemoteReader
        } else if let remoteReader {
            self.remoteReader = { source, _, allowMetered, deadline in
                await remoteReader(source, allowMetered, deadline)
            }
        } else {
            self.remoteReader = { source, fileSize, allowMetered, deadline in
                await PosterFrameSampler.chooseRemoteDetailed(
                    from: source, drives: drives, tools: tools,
                    allowMetered: allowMetered, deadline: deadline,
                    fileSize: fileSize,
                    hostScheduler: resolvedScheduler,
                    pathAllowsSampling: { !meteredMonitor.isMetered }
                )
            }
        }
        self.customCachedBytesReader = cachedBytesReader
        self.cachedBytesSampler = cachedBytesSampler ?? { identity, upstreamURL, cache, fileExtension, tools, deadline in
            await PosterFrameSampler.chooseFromCache(
                identity: identity, upstreamURL: upstreamURL, cache: cache,
                fileExtension: fileExtension, tools: tools, deadline: deadline
            )
        }
        self.blockingLocalReader = blockingLocalReader
        self.localReader = localReader ?? Self.defaultLocalReader(tools: tools)
        self.clock = clock
        self.sleep = sleep
        self.remoteDeadline = remoteDeadline
        self.cachedBytesDeadline = cachedBytesDeadline
        self.localDeadline = localDeadline
        self.queueWaitLimit = queueWaitLimit
        self.maxQueueLength = max(1, maxQueueLength)
        self.maxPerDrive = max(1, maxPerDrive)
        self.maxRemote = max(1, maxRemote)
        self.maxLocal = max(1, maxLocal)
        self.maxAbandonedLocal = max(1, maxAbandonedLocal)
        self.maxPreStage = max(1, maxPreStage)

        state.policy = initialPolicy
        state.seenCacheVersion = frameCache.currentVersion
        state.schedulerHasPlayer = resolvedScheduler?.hasAnyActivePlayer ?? false
        state.status.isMetered = meteredMonitor.isMetered
        state.status.pausedForNetworkPlayback = state.policy.networkMediaOpen || state.schedulerHasPlayer

        meteredMonitor.start { [weak self] isMetered in
            self?.meteredPathChanged(isMetered)
        }
        if let resolvedScheduler {
            schedulerObserverID = resolvedScheduler.observePlayerChanges { [weak self] _ in
                self?.schedulerPlaybackChanged()
            }
        }
        sourceRemovalObserverID = frameCache.observeSourceRemovals { [weak self] sourceHash in
            self?.sourceRemovedFromCache(sourceHash: sourceHash)
        }
        fullClearObserverID = frameCache.observeFullClears { [weak self] in
            self?.fullClearObserved()
        }
        coordinatorObserverID = self.driveCoordinator.observeChanges { [weak self] in
            self?.coordinatorStateChanged()
        }
        // Launch-time expiry purge runs off the caller's actor at most once per process for this directory.
        enqueueDiskTask { frameCache.purgeExpiredOnceAtLaunch() }
    }

    deinit {
        meteredMonitor.stop()
        if let id = schedulerObserverID { hostScheduler?.removePlayerObserver(id) }
        if let id = sourceRemovalObserverID { frameCache.removeSourceRemovalObserver(id) }
        if let id = fullClearObserverID { frameCache.removeFullClearObserver(id) }
        if let id = coordinatorObserverID { driveCoordinator.removeObserver(id) }
        let tasks: [Task<Void, Never>] = lock.withLock {
            let entryTasks = state.entries.values.flatMap { [$0.waitTask, $0.workTask].compactMap { $0 } }
            state.entries.removeAll()
            return entryTasks
        }
        for task in tasks { task.cancel() }
    }

    // MARK: DrivePictureService

    func pictureStates(for request: DrivePictureRequest) -> AsyncStream<DrivePictureState> {
        let (stream, continuation) = AsyncStream.makeStream(of: DrivePictureState.self)
        if request.isAudio {
            continuation.yield(.generated(.failed(.notVideo)))
            continuation.finish()
            return stream
        }

        let key = request.identity.cacheKey
        let subscriberID = UUID()
        var immediate: DrivePictureState?
        var evicted: [(Entry, [Subscriber])] = []
        var coordinatorTransition = RemoteDrivePictureCoordinator.TransitionResult()
        var statusBroadcast: (DrivePictureSessionStatus, [AsyncStream<DrivePictureSessionStatus>.Continuation])?

        lock.lock()
        let oldStatus = state.status
        syncCacheGenerationLocked()
        if let hit = validMemoryStateLocked(forKey: key, allowFileFrame: request.identity.mayReuseFileFrame) {
            immediate = hit
            if request.identity.source.isRemote, let failure = Self.countableFailure(in: hit) {
                recordBatchFailureLocked(failure, forKey: key, countAsFinishedRead: true)
            }
        } else if let existing = state.entries[key] {
            // core:S-3: yield initial state and install `onTermination` inside the lock BEFORE exposing the
            // subscriber to any worker, so `[final, .loading]` out-of-order delivery cannot happen.
            // live:F4: when the entry already passed the 30 s wait, yield `.generated(.waitedTooLong)` as
            // the first state so a returning tile never flickers back through `.loading`.
            continuation.onTermination = { [weak self] _ in
                self?.subscriberTerminated(key: key, subscriberID: subscriberID)
            }
            if existing.didYieldWaitedTooLong {
                continuation.yield(.generated(.waitedTooLong))
            } else {
                continuation.yield(.loading)
            }
            existing.subscribers.append(Subscriber(id: subscriberID, continuation: continuation))
            if existing.folderBatchEpoch != state.folderBatchEpoch {
                existing.folderBatchEpoch = state.folderBatchEpoch
                existing.countedInBatch = false
                if existing.isRemote && (existing.stage == .frameQueued || existing.stage == .frameRunning)
                    && !state.countedFinishedKeys.contains(key) {
                    existing.countedInBatch = true
                    state.status.driveReadsTotal += 1
                }
            }
            if existing.wasRequeued && !existing.hasStartedFrameRead {
                existing.wasRequeued = false
                existing.requeueGeneration = 0
                existing.request = request
                if existing.stage == .frameQueued && existing.isRemote && !existing.countedInBatch
                    && !state.countedFinishedKeys.contains(key) {
                    existing.countedInBatch = true
                    state.status.driveReadsTotal += 1
                }
                if !existing.didYieldWaitedTooLong {
                    scheduleWaitTimeoutLocked(for: existing)
                }
                coordinatorTransition.append(pumpLocked())
            } else if existing.stage == .frameQueued && existing.isRemote {
                coordinatorTransition.append(pumpLocked())
            }
        } else {
            // Enforce the queue bound synchronously so the queue never exceeds 60 even under burst load.
            let queued = queuedEntriesLocked()
            if queued.count >= maxQueueLength {
                if let worst = worstQueuedEntryLocked(in: queued),
                   (0, request.order) < (worst.requeueGeneration, worst.request.order) {
                    evicted.append(removeQueuedEntryLocked(worst))
                    continuation.onTermination = { [weak self] _ in
                        self?.subscriberTerminated(key: key, subscriberID: subscriberID)
                    }
                    continuation.yield(.loading)
                    insertNewEntryLocked(key: key, request: request, subscriberID: subscriberID, continuation: continuation)
                } else {
                    immediate = .generated(.waitedTooLong)
                }
            } else {
                continuation.onTermination = { [weak self] _ in
                    self?.subscriberTerminated(key: key, subscriberID: subscriberID)
                }
                continuation.yield(.loading)
                insertNewEntryLocked(key: key, request: request, subscriberID: subscriberID, continuation: continuation)
            }
            recordMaxQueueCountLocked()
            coordinatorTransition.append(pumpLocked())
        }
        statusBroadcast = statusBroadcastIfChangedLocked(since: oldStatus)
        lock.unlock()

        cancelAndNotify(coordinatorTransition)
        for (entry, subs) in evicted {
            entry.waitTask?.cancel()
            for sub in subs {
                sub.continuation.yield(.generated(.waitedTooLong))
                sub.continuation.finish()
            }
        }
        broadcast(statusBroadcast)

        if let immediate {
            if immediate == .generated(.waitedTooLong) { continuation.yield(.loading) }
            continuation.yield(immediate)
            continuation.finish()
        }
        return stream
    }

    func cachedState(for identity: DriveFileIdentity) -> DrivePictureState? {
        lock.withLock {
            syncCacheGenerationLocked()
            return validMemoryStateLocked(forKey: identity.cacheKey, allowFileFrame: identity.mayReuseFileFrame)
        }
    }

    var status: DrivePictureSessionStatus {
        lock.withLock { state.status }
    }

    func statusUpdates() -> AsyncStream<DrivePictureSessionStatus> {
        let (stream, continuation) = AsyncStream.makeStream(of: DrivePictureSessionStatus.self)
        let id = UUID()
        continuation.onTermination = { [weak self] _ in
            self?.lock.withLock { self?.state.statusListeners[id] = nil }
        }
        let current = lock.withLock { () -> DrivePictureSessionStatus in
            state.statusListeners[id] = continuation
            return state.status
        }
        continuation.yield(current)
        return stream
    }

    func apply(_ policy: DrivePicturePolicy) {
        var disabledDrives: [String] = []
        var completedOff: [(Entry, [Subscriber])] = []
        var cancelledRemoteTasks: [Task<Void, Never>] = []
        var coordinatorTransition = RemoteDrivePictureCoordinator.TransitionResult()
        var statusBroadcast: (DrivePictureSessionStatus, [AsyncStream<DrivePictureSessionStatus>.Continuation])?
        var discardDirtyIndex = false

        policyBox?.current = policy
        persistHistoryFlag.withLock { $0 = policy.persistHistory }

        lock.lock()
        let previous = state.policy
        state.policy = policy
        if previous.persistHistory && !policy.persistHistory {
            discardDirtyIndex = true
        }
        let oldStatus = state.status
        state.status.pausedForNetworkPlayback = policy.networkMediaOpen || state.schedulerHasPlayer
        // tog:S3: stop running remote reads as deferrals whenever network media opens, even when no player
        // registers with RemoteCacheHostScheduler (cache off, diagnostic log on, or uncacheable source).
        if policy.networkMediaOpen {
            for entry in state.entries.values where entry.stage == .frameRunning && entry.isRemote && !entry.deferredByPolicy {
                entry.deferredByPolicy = true
                if let task = entry.workTask { cancelledRemoteTasks.append(task) }
            }
        }

        // Detect drives whose frame reading switch is off.
        for (driveID, enabled) in policy.frameReading where !enabled {
            let wasEnabled = previous.frameReading[driveID] ?? true
            if wasEnabled { disabledDrives.append(driveID) }
            coordinatorTransition.append(driveCoordinator.resetDrive(driveID, exceptObserverID: coordinatorObserverID))
            let hash = DriveBrowserSource.remote(driveID: driveID).storageHash
            state.memoryPictures.removeAll { node in
                guard node.driveID == driveID else { return false }
                return !(node.picture.kind == .onlineStill || node.picture.kind == .onlineBackdrop || node.picture.kind == .cachedBytesFrame)
            }
            state.memorySmallStates = state.memorySmallStates.filter { _, entry in
                guard entry.driveID == driveID else { return true }
                return entry.state == .generated(.frameReadingOff)
            }
            state.memoryFailures = state.memoryFailures.filter { $0.value.sourceHash != hash }
            for entry in Array(state.entries.values) where entry.stage == .frameQueued && entry.driveID == driveID {
                completedOff.append(removeQueuedEntryLocked(entry))
            }
        }
        // Drives whose switch turned back on drop cached `.frameReadingOff` answers and reset slow-drive backoff.
        for (driveID, enabled) in policy.frameReading where enabled && (previous.frameReading[driveID] == false) {
            coordinatorTransition.append(driveCoordinator.resetDrive(driveID, exceptObserverID: coordinatorObserverID))
            state.memorySmallStates = state.memorySmallStates.filter { _, entry in
                !(entry.driveID == driveID && entry.state == .generated(.frameReadingOff))
            }
        }
        // Drives removed from `frameReading` default back to on and reset slow-drive backoff.
        for (driveID, wasEnabled) in previous.frameReading where !wasEnabled && policy.frameReading[driveID] == nil {
            coordinatorTransition.append(driveCoordinator.resetDrive(driveID, exceptObserverID: coordinatorObserverID))
            state.memorySmallStates = state.memorySmallStates.filter { _, entry in
                !(entry.driveID == driveID && entry.state == .generated(.frameReadingOff))
            }
        }
        // If online lookup turned on, drop cached generated/non-online states so tiles can retry online.
        if !previous.allowsOnlineLookup && policy.allowsOnlineLookup {
            state.memoryPictures.removeAll { node in
                !(node.picture.kind == .onlineStill || node.picture.kind == .onlineBackdrop)
            }
            state.memorySmallStates.removeAll()
        }
        coordinatorTransition.append(pumpLocked())
        statusBroadcast = statusBroadcastIfChangedLocked(since: oldStatus)
        lock.unlock()

        for task in cancelledRemoteTasks { task.cancel() }
        cancelAndNotify(coordinatorTransition)
        for (entry, subs) in completedOff {
            entry.waitTask?.cancel()
            for sub in subs {
                sub.continuation.yield(.generated(.frameReadingOff))
                sub.continuation.finish()
            }
        }
        if discardDirtyIndex {
            let cache = frameCache
            enqueueDiskTask { cache.discardPendingFlush() }
        }
        for driveID in disabledDrives {
            let cache = frameCache
            enqueueDiskTask { cache.removeSource(.remote(driveID: driveID)) }
        }
        broadcast(statusBroadcast)
    }

    func allowMeteredReadsForSession() {
        var coordinatorTransition = RemoteDrivePictureCoordinator.TransitionResult()
        let statusBroadcast: (DrivePictureSessionStatus, [AsyncStream<DrivePictureSessionStatus>.Continuation])? = lock.withLock {
            let oldStatus = state.status
            state.status.meteredReadsAllowed = true
            state.memorySmallStates = state.memorySmallStates.filter { $0.value.state != .generated(.metered) }
            coordinatorTransition.append(pumpLocked())
            return statusBroadcastIfChangedLocked(since: oldStatus)
        }
        cancelAndNotify(coordinatorTransition)
        broadcast(statusBroadcast)
    }

    func readAgain(_ identities: [DriveFileIdentity]) {
        guard !identities.isEmpty else { return }
        let keys = identities.map(\.cacheKey)
        let keySet = Set(keys)
        let driveIDs = Set(identities.compactMap { $0.source.driveID })
        var coordinatorTransition = RemoteDrivePictureCoordinator.TransitionResult()
        let statusBroadcast: (DrivePictureSessionStatus, [AsyncStream<DrivePictureSessionStatus>.Continuation])? = lock.withLock {
            let oldStatus = state.status
            let coveredAllCountedFailures = !state.countedFailureKeys.isEmpty
                && state.countedFailureKeys.keys.allSatisfy { keySet.contains($0) }
            for key in keySet {
                state.memoryPictures.remove(key)
                state.memorySmallStates[key] = nil
                state.memoryFailures[key] = nil
                state.clearedFailureKeys.insert(key)
                state.countedFailureKeys.removeValue(forKey: key)
                // merge:F4: re-reading a file that was already counted as finished in this folder batch
                // replaces its earlier count instead of adding to it (so a 30-file folder never ends at 31/31).
                if state.countedFinishedKeys.remove(key) != nil {
                    state.status.driveReadsFinished = max(0, state.status.driveReadsFinished - 1)
                    state.status.driveReadsTotal = max(state.status.driveReadsFinished, state.status.driveReadsTotal - 1)
                }
            }
            rebuildReadFailuresLocked()
            if !state.status.isReading && coveredAllCountedFailures {
                state.status.driveReadsFinished = 0
                state.status.driveReadsTotal = 0
                state.countedFinishedKeys.removeAll()
            }
            for driveID in driveIDs {
                coordinatorTransition.append(driveCoordinator.resetDrive(driveID, exceptObserverID: coordinatorObserverID))
            }
            coordinatorTransition.append(pumpLocked())
            return statusBroadcastIfChangedLocked(since: oldStatus)
        }
        cancelAndNotify(coordinatorTransition)
        broadcast(statusBroadcast)
        let cache = frameCache
        enqueueDiskTask { [weak self] in
            cache.clearFailures(for: keys, isPersistAllowed: { [weak self] in
                guard let self else { return false }
                return self.lock.withLock { self.state.policy.persistHistory }
            })
            self?.lock.withLock {
                for key in keys { self?.state.clearedFailureKeys.remove(key) }
            }
        }
    }

    var countedFailureCacheKeys: Set<String> {
        lock.withLock { Set(state.countedFailureKeys.keys) }
    }

    func retainFolderBatch(keeping keys: Set<String>) {
        let update: (DrivePictureSessionStatus, [AsyncStream<DrivePictureSessionStatus>.Continuation])? = lock.withLock {
            // A relist is not navigation. Keep surviving requests (including queued ones) in
            // the batch so they finish exactly once. Retired reads may still fill their own
            // cache or report session bytes, but must not affect the new folder summary.
            let previous = state.folderBatchEpoch
            guard !state.countedFinishedKeys.isSubset(of: keys) || state.entries.values.contains(where: {
                $0.folderBatchEpoch == previous && $0.isRemote && !keys.contains($0.key)
            }) else { return nil }
            let old = state.status
            state.folderBatchEpoch &+= 1
            state.countedFinishedKeys.formIntersection(keys)
            state.countedFailureKeys = state.countedFailureKeys.filter { keys.contains($0.key) }
            rebuildReadFailuresLocked()
            var pending = 0
            for entry in state.entries.values where entry.folderBatchEpoch == previous {
                guard !entry.isRemote || keys.contains(entry.key) else { continue }
                entry.folderBatchEpoch = state.folderBatchEpoch
                if entry.countedInBatch && !state.countedFinishedKeys.contains(entry.key) { pending += 1 }
            }
            state.status.driveReadsFinished = state.countedFinishedKeys.count
            state.status.driveReadsTotal = state.countedFinishedKeys.count + pending
            return statusBroadcastIfChangedLocked(since: old)
        }
        broadcast(update)
    }

    func resetFolderBatch() {
        let statusBroadcast: (DrivePictureSessionStatus, [AsyncStream<DrivePictureSessionStatus>.Continuation])? = lock.withLock {
            state.folderBatchEpoch &+= 1
            let oldStatus = state.status
            state.status.driveReadsFinished = 0
            state.status.driveReadsTotal = 0
            state.status.readFailures = DrivePictureFailureCounts()
            state.countedFailureKeys.removeAll()
            state.countedFinishedKeys.removeAll()
            return statusBroadcastIfChangedLocked(since: oldStatus)
        }
        broadcast(statusBroadcast)
    }

    func recordRememberedFailures(_ identities: [DriveFileIdentity], known: [DriveFileIdentity: DrivePictureFailure]) {
        guard !identities.isEmpty else { return }
        let now = clock()
        let statusBroadcast: (DrivePictureSessionStatus, [AsyncStream<DrivePictureSessionStatus>.Continuation])? = lock.withLock {
            syncCacheGenerationLocked()
            let oldStatus = state.status
            for identity in identities where identity.source.isRemote {
                let key = identity.cacheKey
                guard state.countedFailureKeys[key] == nil, state.entries[key] == nil else { continue }
                if let knownFailure = known[identity], knownFailure != .notVideo, knownFailure != .metered {
                    recordBatchFailureLocked(knownFailure, forKey: key, countAsFinishedRead: true)
                } else if let cached = validMemoryStateLocked(forKey: key), let failure = Self.countableFailure(in: cached) {
                    recordBatchFailureLocked(failure, forKey: key, countAsFinishedRead: true)
                } else if let mem = state.memoryFailures[key], mem.expiresAt > now, mem.failure != .notVideo, mem.failure != .metered {
                    recordBatchFailureLocked(mem.failure, forKey: key, countAsFinishedRead: true)
                }
            }
            return statusBroadcastIfChangedLocked(since: oldStatus)
        }
        broadcast(statusBroadcast)
    }

    func endSession() {
        var dropped: [(Entry, [Subscriber])] = []
        var statusBroadcast: (DrivePictureSessionStatus, [AsyncStream<DrivePictureSessionStatus>.Continuation])?

        lock.lock()
        state.sessionEpoch &+= 1
        state.folderBatchEpoch &+= 1
        // Drop queued entries AND any pre-stage / cached-bytes work that has not started a drive frame read
        // (core:S-5 / pct:S1); started frame reads finish on their own without retaining picture bytes in RAM.
        // whole:F7: do NOT reset `driveCoordinator`'s per-drive backoff here so starting playback or switching
        // between page and overlay panel preserves the slow-drive backoff series.
        for entry in Array(state.entries.values) where !entry.hasStartedFrameRead {
            dropped.append(removeQueuedEntryLocked(entry))
        }
        let oldStatus = state.status
        state.status.driveReadsFinished = 0
        state.status.driveReadsTotal = 0
        state.status.bytesRead = 0
        state.status.meteredReadsAllowed = false
        state.status.slowDrivePausedUntil = [:]
        state.status.readFailures = DrivePictureFailureCounts()
        state.countedFailureKeys.removeAll()
        state.countedFinishedKeys.removeAll()
        // core:B-2 / pct:B1: always release in-memory picture bytes on session end regardless of history switch.
        state.memoryPictures.removeAll()
        if !state.policy.persistHistory {
            // Spec 3.6 / B9: with history off, frames and small states read in the session live in memory
            // only and are dropped when the browser closes.
            state.memorySmallStates.removeAll()
        }
        if state.status != oldStatus {
            statusBroadcast = (state.status, Array(state.statusListeners.values))
        }
        lock.unlock()

        for (entry, subs) in dropped {
            entry.waitTask?.cancel()
            entry.workTask?.cancel()
            for sub in subs { sub.continuation.finish() }
        }
        // core:S-2 & F4: flush debounced `drive-frames` index updates when the browser closes,
        // checking live `persistHistory` so nothing writes if history was switched off.
        let cache = frameCache
        let allowFlush = makePersistHistoryCheck()
        enqueueDiskTask { cache.flush(isPersistAllowed: allowFlush) }
        broadcast(statusBroadcast)
    }

    // MARK: External change observers (metered path, playback scheduler, source removal, full clear, coordinator)

    private func meteredPathChanged(_ isMetered: Bool) {
        var rejectedMetered: [(Entry, [Subscriber])] = []
        var coordinatorTransition = RemoteDrivePictureCoordinator.TransitionResult()
        var statusBroadcast: (DrivePictureSessionStatus, [AsyncStream<DrivePictureSessionStatus>.Continuation])?

        lock.lock()
        let oldStatus = state.status
        state.status.isMetered = isMetered
        if isMetered && !state.status.meteredReadsAllowed {
            for entry in Array(state.entries.values) where entry.stage == .frameQueued && entry.isRemote {
                rejectedMetered.append(removeQueuedEntryLocked(entry))
            }
        } else if !isMetered {
            state.memorySmallStates = state.memorySmallStates.filter { $0.value.state != .generated(.metered) }
        }
        coordinatorTransition.append(pumpLocked())
        statusBroadcast = statusBroadcastIfChangedLocked(since: oldStatus)
        lock.unlock()

        cancelAndNotify(coordinatorTransition)
        for (entry, subs) in rejectedMetered {
            entry.waitTask?.cancel()
            for sub in subs {
                sub.continuation.yield(.generated(.metered))
                sub.continuation.finish()
            }
        }
        broadcast(statusBroadcast)
    }

    private func schedulerPlaybackChanged() {
        // R2-S1 & N-d: ignore callback argument order and re-read live `hostScheduler.hasAnyActivePlayer`
        // under the service lock (lock order: service -> scheduler; scheduler never calls out while locked).
        // Performs zero disk I/O on the playback open/close path.
        var coordinatorTransition = RemoteDrivePictureCoordinator.TransitionResult()
        let statusBroadcast: (DrivePictureSessionStatus, [AsyncStream<DrivePictureSessionStatus>.Continuation])? = lock.withLock {
            let oldStatus = state.status
            let hasPlayer = hostScheduler?.hasAnyActivePlayer ?? false
            state.schedulerHasPlayer = hasPlayer
            state.status.pausedForNetworkPlayback = state.policy.networkMediaOpen || hasPlayer
            coordinatorTransition.append(pumpLocked())
            return statusBroadcastIfChangedLocked(since: oldStatus)
        }
        cancelAndNotify(coordinatorTransition)
        broadcast(statusBroadcast)
    }

    private func sourceRemovedFromCache(sourceHash: String) {
        var dropped: [(Entry, [Subscriber], DrivePictureState)] = []
        var coordinatorTransition = RemoteDrivePictureCoordinator.TransitionResult()
        var statusBroadcast: (DrivePictureSessionStatus, [AsyncStream<DrivePictureSessionStatus>.Continuation])?

        lock.lock()
        let oldStatus = state.status
        // core:S-8 & core:N-4: remove ONLY entries belonging to `sourceHash`, keeping other drives'
        // 24 h failure memory and pictures untouched, and drop queued drive reads for the removed source.
        coordinatorTransition = driveCoordinator.resetDrives(matchingSourceHash: sourceHash, exceptObserverID: coordinatorObserverID)
        state.memoryPictures.removeAll { node in
            guard node.sourceHash == sourceHash else { return false }
            return !(node.picture.kind == .onlineStill || node.picture.kind == .onlineBackdrop)
        }
        state.memorySmallStates = state.memorySmallStates.filter { _, entry in
            guard entry.sourceHash == sourceHash else { return true }
            return entry.state == .generated(.frameReadingOff)
        }
        state.memoryFailures = state.memoryFailures.filter { $0.value.sourceHash != sourceHash }
        for entry in Array(state.entries.values)
        where entry.stage == .frameQueued && entry.request.identity.source.storageHash == sourceHash {
            let reason: DrivePictureState = state.policy.readsFrames(from: entry.request.identity.source)
                ? .generated(.failed(.unavailable))
                : .generated(.frameReadingOff)
            let (removed, subs) = removeQueuedEntryLocked(entry)
            dropped.append((removed, subs, reason))
        }
        coordinatorTransition.append(pumpLocked())
        statusBroadcast = statusBroadcastIfChangedLocked(since: oldStatus)
        lock.unlock()

        cancelAndNotify(coordinatorTransition)
        for (entry, subs, finalState) in dropped {
            entry.waitTask?.cancel()
            for sub in subs {
                sub.continuation.yield(finalState)
                sub.continuation.finish()
            }
        }
        broadcast(statusBroadcast)
    }

    private func fullClearObserved() {
        var coordinatorTransition = RemoteDrivePictureCoordinator.TransitionResult()
        let statusBroadcast: (DrivePictureSessionStatus, [AsyncStream<DrivePictureSessionStatus>.Continuation])? = lock.withLock {
            let oldStatus = state.status
            syncCacheGenerationLocked()
            coordinatorTransition = driveCoordinator.resetAllBackoffs(exceptObserverID: coordinatorObserverID)
            coordinatorTransition.append(pumpLocked())
            return statusBroadcastIfChangedLocked(since: oldStatus)
        }
        cancelAndNotify(coordinatorTransition)
        broadcast(statusBroadcast)
    }

    private func coordinatorStateChanged() {
        var coordinatorTransition = RemoteDrivePictureCoordinator.TransitionResult()
        let statusBroadcast: (DrivePictureSessionStatus, [AsyncStream<DrivePictureSessionStatus>.Continuation])? = lock.withLock {
            let oldStatus = state.status
            coordinatorTransition.append(pumpLocked())
            return statusBroadcastIfChangedLocked(since: oldStatus)
        }
        cancelAndNotify(coordinatorTransition)
        broadcast(statusBroadcast)
    }

    private func cancelAndNotify(_ transition: RemoteDrivePictureCoordinator.TransitionResult) {
        for task in transition.cancelledTasks { task.cancel() }
        for observer in transition.observers { observer() }
    }

    // MARK: Queue and scheduling (all `*Locked` methods require `lock`)

    private func syncCacheGenerationLocked() {
        // Reads `generationLock` only — never waits on `ioLock` (core:B-1 / pct:B2).
        let delta = frameCache.changes(since: state.seenCacheVersion)
        guard delta.version != state.seenCacheVersion else { return }
        state.seenCacheVersion = delta.version
        if delta.fullClearOccurred {
            state.memoryPictures.removeAll()
            state.memorySmallStates.removeAll()
            state.memoryFailures.removeAll()
        } else if !delta.removedSourceHashes.isEmpty {
            let hashes = delta.removedSourceHashes
            state.memoryPictures.removeAll { node in
                guard hashes.contains(node.sourceHash) else { return false }
                return !(node.picture.kind == .onlineStill || node.picture.kind == .onlineBackdrop)
            }
            state.memorySmallStates = state.memorySmallStates.filter { _, entry in
                guard hashes.contains(entry.sourceHash) else { return true }
                return entry.state == .generated(.frameReadingOff)
            }
            state.memoryFailures = state.memoryFailures.filter { !hashes.contains($0.value.sourceHash) }
        }
    }

    private func storeMemoryStateLocked(_ finalState: DrivePictureState, forKey key: String,
                                        sourceHash: String, driveID: String?) {
        if case .picture(let picture) = finalState {
            state.memorySmallStates[key] = nil
            state.memoryPictures.set(key, picture: picture, sourceHash: sourceHash, driveID: driveID)
        } else {
            state.memoryPictures.remove(key)
            state.memorySmallStates[key] = MemoryState(state: finalState, sourceHash: sourceHash, driveID: driveID)
        }
    }

    private func recordMemoryFailureLocked(_ failure: DrivePictureFailure, forKey key: String,
                                           sourceHash: String, expiresAt: Date, now: Date) {
        // N-misc: sweep expired failure rows and cap memory failure entries so long sessions stay bounded.
        var expiredKeys: [String] = []
        for (existingKey, item) in state.memoryFailures where item.expiresAt <= now {
            expiredKeys.append(existingKey)
        }
        for expiredKey in expiredKeys {
            state.memoryFailures.removeValue(forKey: expiredKey)
            if let small = state.memorySmallStates[expiredKey] {
                if case .noData = small.state { state.memorySmallStates.removeValue(forKey: expiredKey) }
                else if case .generated(.failed) = small.state { state.memorySmallStates.removeValue(forKey: expiredKey) }
            }
        }
        state.memoryFailures[key] = MemoryFailure(failure: failure, sourceHash: sourceHash, expiresAt: expiresAt)
        if state.memoryFailures.count > Self.maxMemoryFailures {
            let overflow = state.memoryFailures.count - Self.maxMemoryFailures
            let victims = state.memoryFailures.sorted { $0.value.expiresAt < $1.value.expiresAt }.prefix(overflow)
            for (victimKey, _) in victims {
                state.memoryFailures.removeValue(forKey: victimKey)
                if let small = state.memorySmallStates[victimKey] {
                    if case .noData = small.state { state.memorySmallStates.removeValue(forKey: victimKey) }
                    else if case .generated(.failed) = small.state { state.memorySmallStates.removeValue(forKey: victimKey) }
                }
            }
        }
    }

    private func validMemoryStateLocked(forKey key: String, allowFileFrame: Bool = true) -> DrivePictureState? {
        if let pic = state.memoryPictures.get(key) {
            if !allowFileFrame, pic.kind == .cachedBytesFrame || pic.kind == .driveFrame || pic.kind == .shareFrame { return nil }
            return .picture(pic)
        }
        guard let cached = state.memorySmallStates[key] else { return nil }
        if case .generated(.waitedTooLong) = cached.state {
            state.memorySmallStates[key] = nil
            return nil
        }
        // Expire remembered failure states once their 24 h TTL passes.
        if case .noData = cached.state {
            if let failure = state.memoryFailures[key], failure.expiresAt <= clock() {
                state.memoryFailures[key] = nil
                state.memorySmallStates[key] = nil
                return nil
            }
        } else if case .generated(.failed) = cached.state {
            if let failure = state.memoryFailures[key], failure.expiresAt <= clock() {
                state.memoryFailures[key] = nil
                state.memorySmallStates[key] = nil
                return nil
            }
        }
        return cached.state
    }

    private func queuedEntriesLocked() -> [Entry] {
        state.entries.values.filter(\.isQueued)
    }

    private func worstQueuedEntryLocked(in queued: [Entry]) -> Entry? {
        queued.max { lhs, rhs in
            if lhs.requeueGeneration != rhs.requeueGeneration { return lhs.requeueGeneration < rhs.requeueGeneration }
            if lhs.request.order != rhs.request.order { return lhs.request.order < rhs.request.order }
            return lhs.arrivalSeq < rhs.arrivalSeq
        }
    }

    private static func countableFailure(in pictureState: DrivePictureState) -> DrivePictureFailure? {
        switch pictureState {
        case .noData: return .noData
        case .generated(.failed(let failure)):
            return (failure == .notVideo || failure == .metered) ? nil : failure
        default:
            return nil
        }
    }

    private func recordBatchFailureLocked(_ failure: DrivePictureFailure, forKey key: String,
                                          countAsFinishedRead: Bool) {
        guard failure != .notVideo && failure != .metered else { return }
        guard state.countedFailureKeys[key] == nil else { return }
        state.countedFailureKeys[key] = failure
        state.status.readFailures.record(failure)
        // merge:F3: a remembered failure counted in this folder batch also counts into finished and total
        // (at most once per file) so the footnote can never report more failures than reads.
        if countAsFinishedRead && state.countedFinishedKeys.insert(key).inserted {
            state.status.driveReadsFinished += 1
            state.status.driveReadsTotal += 1
        }
    }

    private func rebuildReadFailuresLocked() {
        var counts = DrivePictureFailureCounts()
        for failure in state.countedFailureKeys.values {
            counts.record(failure)
        }
        state.status.readFailures = counts
    }

    private func insertNewEntryLocked(key: String, request: DrivePictureRequest, subscriberID: UUID,
                                      continuation: AsyncStream<DrivePictureState>.Continuation) {
        let seq = state.nextArrivalSeq
        state.nextArrivalSeq &+= 1
        let entry = Entry(key: key, request: request, arrivalSeq: seq, sessionEpoch: state.sessionEpoch, folderBatchEpoch: state.folderBatchEpoch)
        entry.subscribers.append(Subscriber(id: subscriberID, continuation: continuation))
        state.entries[key] = entry
        scheduleWaitTimeoutLocked(for: entry)
    }

    private func scheduleWaitTimeoutLocked(for entry: Entry) {
        entry.waitTask?.cancel()
        entry.waitTask = nil
        guard !entry.didYieldWaitedTooLong else { return }
        let key = entry.key
        let epoch = entry.sessionEpoch
        let limit = queueWaitLimit
        let sleeper = sleep
        entry.waitTask = Task.detached(priority: .utility) { [weak self] in
            do { try await sleeper(limit) } catch { return }
            guard !Task.isCancelled else { return }
            self?.queueWaitExpired(key: key, epoch: epoch)
        }
    }

    private func refreshSlowDrivePauseStatusLocked(at now: Date) -> RemoteDrivePictureCoordinator.TransitionResult {
        // whole:F3 / scheduler:F4: report a drive's slow-drive pause ONLY when that drive is paused
        // AND still has at least one foreground request queued for it in this service.
        // live:F1: return any expired-pause transition so callers cancel stale timers and wake sibling services outside locks.
        let (pausedDrives, transition) = driveCoordinator.activePauses(at: now, exceptObserverID: coordinatorObserverID)
        var waitingStatus: [String: Date] = [:]
        for (driveID, until) in pausedDrives {
            let hasForegroundWaiter = state.entries.values.contains { entry in
                entry.driveID == driveID && entry.stage == .frameQueued && !entry.subscribers.isEmpty
            }
            if hasForegroundWaiter {
                waitingStatus[driveID] = until
            }
        }
        state.status.slowDrivePausedUntil = waitingStatus
        return transition
    }

    private func removeQueuedEntryLocked(_ entry: Entry) -> (Entry, [Subscriber]) {
        state.entries[entry.key] = nil
        if entry.countedInBatch {
            entry.countedInBatch = false
            if entry.folderBatchEpoch == state.folderBatchEpoch {
                state.status.driveReadsTotal = max(state.status.driveReadsFinished, state.status.driveReadsTotal - 1)
            }
        }
        let subs = entry.subscribers
        entry.subscribers.removeAll()
        return (entry, subs)
    }

    private func recordMaxQueueCountLocked() {
        let currentQueued = queuedEntriesLocked().count
        if currentQueued > state.maxObservedQueueCount { state.maxObservedQueueCount = currentQueued }
    }

    private func statusBroadcastIfChangedLocked(since oldStatus: DrivePictureSessionStatus)
        -> (DrivePictureSessionStatus, [AsyncStream<DrivePictureSessionStatus>.Continuation])? {
        guard state.status != oldStatus, !state.statusListeners.isEmpty else { return nil }
        return (state.status, Array(state.statusListeners.values))
    }

    private func subscriberTerminated(key: String, subscriberID: UUID) {
        var cancelledWait: Task<Void, Never>?
        var coordinatorTransition = RemoteDrivePictureCoordinator.TransitionResult()
        var statusBroadcast: (DrivePictureSessionStatus, [AsyncStream<DrivePictureSessionStatus>.Continuation])?

        lock.lock()
        let oldStatus = state.status
        if let entry = state.entries[key] {
            entry.subscribers.removeAll { $0.id == subscriberID }
            if entry.subscribers.isEmpty && !entry.hasStartedFrameRead {
                if entry.didYieldWaitedTooLong {
                    // whole:F2 / scheduler:F2: tile already showed provisional generated after 30 s and now
                    // scrolled away before its read started -> move to background behind visible items to cache.
                    if !entry.wasRequeued {
                        entry.wasRequeued = true
                        entry.requeueGeneration += 1
                    }
                    if entry.countedInBatch {
                        entry.countedInBatch = false
                        if entry.folderBatchEpoch == state.folderBatchEpoch {
                            state.status.driveReadsTotal = max(state.status.driveReadsFinished, state.status.driveReadsTotal - 1)
                        }
                    }
                    coordinatorTransition.append(pumpLocked())
                } else if !entry.wasRequeued {
                    // Tile left before 30 s and before its read started -> drop cleanly so it never reads.
                    if entry.isQueued {
                        let (removed, _) = removeQueuedEntryLocked(entry)
                        cancelledWait = removed.waitTask
                        coordinatorTransition.append(pumpLocked())
                    }
                    // If `.preStageRunning` or `.cachedBytesRunning`, completion checks `subscribers.isEmpty`
                    // and drops it without ever starting a drive read.
                }
            }
        }
        statusBroadcast = statusBroadcastIfChangedLocked(since: oldStatus)
        lock.unlock()

        cancelledWait?.cancel()
        cancelAndNotify(coordinatorTransition)
        broadcast(statusBroadcast)
    }

    private func queueWaitExpired(key: String, epoch: UInt64) {
        lock.lock()
        if let entry = state.entries[key], entry.sessionEpoch == epoch, entry.sessionEpoch == state.sessionEpoch,
           !entry.didYieldWaitedTooLong {
            entry.waitTask = nil
            entry.didYieldWaitedTooLong = true
            // whole:F2 / scheduler:F2 / live:F3: every tile obeys the 30 s provisional rule (whether queued
            // or currently running its own frame read). Yield provisional `.generated(.waitedTooLong)` inside
            // `lock` to guarantee strict FIFO order ahead of any later final state. Keep subscribers open,
            // keep foreground priority, and do not count as failed or decrement `driveReadsTotal`.
            for sub in entry.subscribers {
                sub.continuation.yield(.generated(.waitedTooLong))
            }
        }
        lock.unlock()
    }

    private func pumpLocked() -> RemoteDrivePictureCoordinator.TransitionResult {
        var coordinatorTransition = RemoteDrivePictureCoordinator.TransitionResult()
        // 1. Start pre-stage tasks (online lookup, drive-frames disk check, cached-bytes coverage probe).
        // Never blocked by `networkMediaOpen` or `schedulerHasPlayer` (spec 3.2: online stills still load).
        while state.activePreStage < maxPreStage {
            let candidates = state.entries.values
                .filter { $0.stage == .preStageQueued }
                .sorted(by: Self.higherPriority)
            guard let next = candidates.first else { break }
            next.stage = .preStageRunning
            state.activePreStage += 1
            let entryKey = next.key
            let request = next.request
            let epoch = next.sessionEpoch
            let cacheVersion = frameCache.currentVersion
            next.workTask = Task.detached(priority: .utility) { [weak self] in
                await self?.runPreStage(entryKey: entryKey, request: request,
                                        epoch: epoch, cacheVersion: cacheVersion)
            }
        }

        // 2. Start remote drive frame reads (at most 1 per drive process-wide via `driveCoordinator`,
        //    3 overall; paused while networkMediaOpen or any player is registered with `RemoteCacheHostScheduler`
        //    — core:S-1; per-drive slow-response backoff skips paused drives without blocking other drives).
        let now = clock()
        if !state.policy.networkMediaOpen && !state.schedulerHasPlayer {
            while state.activeRemote < maxRemote {
                let candidates = state.entries.values
                    .filter { $0.stage == .frameQueued && $0.isRemote }
                    .sorted(by: Self.higherPriority)
                var launched = false
                for candidate in candidates {
                    guard let driveID = candidate.driveID else { continue }
                    let attempt = driveCoordinator.tryAcquireSlot(
                        driveID: driveID, maxPerDrive: maxPerDrive, at: now, exceptObserverID: coordinatorObserverID
                    )
                    coordinatorTransition.append(attempt.transition)
                    guard attempt.acquired else { continue }
                    candidate.stage = .frameRunning
                    // live:F3: keep `candidate.waitTask` running across `.frameRunning` so a tile whose own read
                    // runs past 30 s still shows provisional `.generated(.waitedTooLong)` at 30 s.
                    state.activeRemote += 1
                    if !candidate.countedInBatch && candidate.folderBatchEpoch == state.folderBatchEpoch
                        && !state.countedFinishedKeys.contains(candidate.key) {
                        candidate.countedInBatch = true
                        state.status.driveReadsTotal += 1
                    }
                    let entryKey = candidate.key
                    let request = candidate.request
                    let allowMetered = state.status.meteredReadsAllowed
                    let epoch = candidate.sessionEpoch
                    let cacheVersion = frameCache.currentVersion
                    let coordinator = driveCoordinator
                    let observerID = coordinatorObserverID
                    let clockFn = clock
                    candidate.workTask = Task.detached(priority: .utility) { [weak self] in
                        guard let self else {
                            let transition = coordinator.finishSlot(driveID: driveID, outcome: .neutral,
                                                                    at: clockFn(), exceptObserverID: observerID)
                            for task in transition.cancelledTasks { task.cancel() }
                            for observer in transition.observers { observer() }
                            return
                        }
                        await self.runRemoteFrameRead(entryKey: entryKey, driveID: driveID, request: request,
                                                      allowMetered: allowMetered, epoch: epoch,
                                                      cacheVersion: cacheVersion)
                    }
                    launched = true
                    break
                }
                if !launched { break }
            }
        }
        coordinatorTransition.append(refreshSlowDrivePauseStatusLocked(at: now))

        // 3. Start local-pool ffmpeg reads (at most 2 overall): local share/volume frame reads AND
        //    B6 cached-bytes loopback sampling share this 2-permit local pool (core:N-3) so total
        //    local + cached-bytes ffmpeg processes never exceed `maxLocal`, while remaining unblocked
        //    by `networkMediaOpen`, metered paths, or drive frame-reading switches.
        //    R2-B2: local share/volume reads are ALSO bounded by `activeLocalShare + abandonedLocal < maxAbandonedLocal`,
        //    so a stale/hung SMB mount can never spawn more than `maxAbandonedLocal` (2) readers.
        while state.activeLocalPool < maxLocal {
            let canStartLocalShare = (state.activeLocalShare + state.abandonedLocal) < maxAbandonedLocal
            let candidates = state.entries.values
                .filter { entry in
                    if entry.stage == .cachedBytesQueued { return true }
                    return canStartLocalShare && entry.stage == .frameQueued && !entry.isRemote
                }
                .sorted(by: Self.higherPriority)
            guard let next = candidates.first else { break }
            let entryKey = next.key
            let request = next.request
            let epoch = next.sessionEpoch
            let cacheVersion = frameCache.currentVersion
            if next.stage == .cachedBytesQueued {
                next.stage = .cachedBytesRunning
                let coveredIdentity = next.coveredCacheIdentity
                state.activeCachedBytes += 1
                next.workTask = Task.detached(priority: .utility) { [weak self] in
                    await self?.runCachedBytesRead(entryKey: entryKey, request: request,
                                                   coveredIdentity: coveredIdentity,
                                                   epoch: epoch, cacheVersion: cacheVersion)
                }
            } else {
                next.stage = .frameRunning
                // live:F3: keep `next.waitTask` running across `.frameRunning`.
                state.activeLocalShare += 1
                next.workTask = Task.detached(priority: .utility) { [weak self] in
                    await self?.runLocalFrameRead(entryKey: entryKey, request: request,
                                                  epoch: epoch, cacheVersion: cacheVersion)
                }
            }
        }
        return coordinatorTransition
    }

    private static func higherPriority(_ lhs: Entry, _ rhs: Entry) -> Bool {
        if lhs.requeueGeneration != rhs.requeueGeneration { return lhs.requeueGeneration < rhs.requeueGeneration }
        if lhs.request.order != rhs.request.order { return lhs.request.order < rhs.request.order }
        return lhs.arrivalSeq < rhs.arrivalSeq
    }

    // MARK: Worker pipelines (always run off main actor)

    private func runPreStage(entryKey: String, request: DrivePictureRequest,
                             epoch: UInt64, cacheVersion: DriveFrameCacheVersion) async {
        // Stage 1: online episode still or film backdrop (B8).
        let initialPolicy = lock.withLock { state.policy }
        if initialPolicy.allowsOnlineLookup, let title = request.title, let lookup {
            if let picture = await fetchOnlinePicture(query: title, request: request, policy: initialPolicy, lookup: lookup) {
                finishStage(entryKey: entryKey, result: .picture(picture), storeInMemory: true,
                            epoch: epoch, releasePreStage: true)
                return
            }
        }

        if shouldAbortBeforeFrameRead(entryKey: entryKey, epoch: epoch) {
            dropStage(entryKey: entryKey, epoch: epoch, releasePreStage: true)
            return
        }

        let currentPolicy = lock.withLock { state.policy }

        // Stage 1.5: already-cached 480 px JPEG in `drive-frames` (B9).
        if let cached = frameCache.loadFrame(for: request.identity, persistHistory: currentPolicy.persistHistory,
                                             isPersistAllowed: makePersistHistoryCheck()) {
            if cached.kind == .cachedBytesFrame || currentPolicy.readsFrames(from: request.identity.source) {
                finishStage(entryKey: entryKey, result: .picture(cached), storeInMemory: true,
                            epoch: epoch, releasePreStage: true)
                return
            }
        }

        if shouldAbortBeforeFrameRead(entryKey: entryKey, epoch: epoch) {
            dropStage(entryKey: entryKey, epoch: epoch, releasePreStage: true)
            return
        }

        // Stage 2: check if cached bytes in `RemoteMediaCache` (B6) cover the file (or custom test reader exists).
        // Coverage metadata check runs here (zero ffmpeg); the actual ffprobe/ffmpeg sampling runs under the
        // 2-permit local pool via `.cachedBytesQueued` (core:N-3).
        if request.identity.source.isRemote {
            var shouldEnqueueCachedBytes = false
            var coveredIdentity: RemoteCacheIdentity?
            if customCachedBytesReader != nil {
                shouldEnqueueCachedBytes = true
            } else if let remoteCache, let driveID = request.identity.source.driveID,
                      let cacheIdentity = await remoteCache.cachedDriveIdentity(
                          driveID: driveID, stable: request.source.url,
                          size: request.identity.size, modified: request.identity.modified, etag: request.identity.etag,
                          helperGeneration: driveID == "quarkfs" ? drives.cachedVersion(of: request.source)?.helperGeneration : nil
                      ),
                      let total = cacheIdentity.totalLength {
                let covered = await remoteCache.coveredRanges(for: cacheIdentity)
                if RemoteCacheCoverage.coversInitialRange(covered, totalLength: total) {
                    coveredIdentity = cacheIdentity
                    shouldEnqueueCachedBytes = true
                }
            }

            if shouldEnqueueCachedBytes {
                if shouldAbortBeforeFrameRead(entryKey: entryKey, epoch: epoch) {
                    dropStage(entryKey: entryKey, epoch: epoch, releasePreStage: true)
                    return
                }
                transitionPreStageToCachedBytesQueued(entryKey: entryKey, coveredIdentity: coveredIdentity, epoch: epoch)
                return
            }
        }

        await continueToFrameQueueOrFinish(entryKey: entryKey, request: request, epoch: epoch, releasePreStage: true)
    }

    private func runCachedBytesRead(entryKey: String, request: DrivePictureRequest,
                                    coveredIdentity: RemoteCacheIdentity?,
                                    epoch: UInt64, cacheVersion: DriveFrameCacheVersion) async {
        let cacheOutcome: PosterFrameOutcome?
        if let customCachedBytesReader {
            cacheOutcome = await customCachedBytesReader(request.identity, request.source)
        } else if let remoteCache, let coveredIdentity {
            cacheOutcome = await cachedBytesSampler(
                coveredIdentity, request.source.url, remoteCache,
                request.source.url.pathExtension, tools, cachedBytesDeadline
            )
        } else {
            cacheOutcome = nil
        }

        if let cacheOutcome, case .chosen(let choice) = cacheOutcome,
           let encoded = DriveFrameEncoder.encodeJPEG(choice.frame) {
            let picture = DrivePicture(kind: .cachedBytesFrame, imageData: encoded.data,
                                       pixelWidth: encoded.width, pixelHeight: encoded.height,
                                       cacheKey: "cached-bytes:" + (request.identity.hasUsableFrameScope ? entryKey : UUID().uuidString))
            let latestPolicy = lock.withLock { state.policy }
            if latestPolicy.persistHistory {
                frameCache.storeFrame(picture, for: request.identity, persistHistory: true,
                                      ifVersion: cacheVersion,
                                      isPersistAllowed: makePersistHistoryCheck(),
                                      isFlushAllowed: makePersistHistoryCheck())
            }
            finishStage(entryKey: entryKey, result: .picture(picture), storeInMemory: true,
                        epoch: epoch, releasePreStage: false)
            return
        }

        await continueToFrameQueueOrFinish(entryKey: entryKey, request: request, epoch: epoch, releasePreStage: false)
    }

    private func continueToFrameQueueOrFinish(entryKey: String, request: DrivePictureRequest,
                                              epoch: UInt64, releasePreStage: Bool) async {
        if shouldAbortBeforeFrameRead(entryKey: entryKey, epoch: epoch) {
            dropStage(entryKey: entryKey, epoch: epoch, releasePreStage: releasePreStage)
            return
        }

        // QuarkFS browsing may use artwork and bytes already cached, but opening the video just
        // for a tile competes with playback. Do not queue a read or remember the placeholder:
        // a later visit may find artwork or coverage that wasn't available on this visit.
        if request.identity.source.driveID == "quarkfs" && !allowAutomaticQuarkFSRemoteSampling {
            let enabled = lock.withLock { state.policy.readsFrames(from: request.identity.source) }
            finishStage(entryKey: entryKey, result: .generated(enabled ? .notRead : .frameReadingOff),
                        storeInMemory: false, epoch: epoch, releasePreStage: releasePreStage)
            return
        }

        // Check 24 h failure memory (in-memory first, then on-disk index).
        let rememberedFailure: DrivePictureFailure? = {
            let now = clock()
            let (mem, cleared) = lock.withLock { () -> (MemoryFailure?, Bool) in
                (state.memoryFailures[entryKey], state.clearedFailureKeys.contains(entryKey))
            }
            if let mem {
                if mem.expiresAt > now { return mem.failure }
                lock.withLock { state.memoryFailures[entryKey] = nil }
            }
            if !cleared, let diskEntry = frameCache.failureEntry(for: request.identity) {
                if request.identity.source.isRemote && diskEntry.failure == .timedOut {
                    // scheduler:F1: ignore and remove legacy 0.5.0 remote `.timedOut` disk rows when met
                    // (while preserving the zero-disk-write rule if history is off).
                    if livePersistHistory() {
                        frameCache.clearFailures(for: [entryKey], isPersistAllowed: makePersistHistoryCheck())
                    }
                    return nil
                }
                lock.withLock {
                    recordMemoryFailureLocked(diskEntry.failure, forKey: entryKey,
                                              sourceHash: request.identity.source.storageHash,
                                              expiresAt: diskEntry.expiresAt, now: now)
                }
                return diskEntry.failure
            }
            return nil
        }()

        if let rememberedFailure {
            let final: DrivePictureState = rememberedFailure == .noData ? .noData : .generated(.failed(rememberedFailure))
            finishStage(entryKey: entryKey, result: final, storeInMemory: true,
                        epoch: epoch, releasePreStage: releasePreStage,
                        rememberedFailure: request.identity.source.isRemote ? rememberedFailure : nil)
            return
        }

        // Stage 3 policy guards (remote sources only) and abandoned-local fast-fail (R2-B2).
        let (latestPolicy, meteredNow, meteredAllowed, localBudgetExhausted) = lock.withLock {
            (state.policy, state.status.isMetered, state.status.meteredReadsAllowed,
             state.abandonedLocal >= maxAbandonedLocal)
        }
        if request.identity.source.isRemote {
            guard latestPolicy.readsFrames(from: request.identity.source) else {
                finishStage(entryKey: entryKey, result: .generated(.frameReadingOff), storeInMemory: true,
                            epoch: epoch, releasePreStage: releasePreStage)
                return
            }
            guard !meteredNow || meteredAllowed else {
                finishStage(entryKey: entryKey, result: .generated(.metered), storeInMemory: true,
                            epoch: epoch, releasePreStage: releasePreStage)
                return
            }
        } else if localBudgetExhausted {
            // R2-B2: abandoned local reader budget is full -> answer `.timedOut` immediately without starting a reader.
            finishStage(entryKey: entryKey, result: .generated(.failed(.timedOut)), storeInMemory: false,
                        epoch: epoch, releasePreStage: releasePreStage)
            return
        }

        // Transition entry into the frame-read queue (bounded by concurrency limits and playback gate).
        var coordinatorTransition = RemoteDrivePictureCoordinator.TransitionResult()
        let (evicted, staleSubs, budgetTimedOutSubs, queuedWaiters, statusBroadcast): ([(Entry, [Subscriber])], [Subscriber], [Subscriber], [CheckedContinuation<Void, Never>], (DrivePictureSessionStatus, [AsyncStream<DrivePictureSessionStatus>.Continuation])?) = lock.withLock {
            var evicted: [(Entry, [Subscriber])] = []
            var staleSubs: [Subscriber] = []
            var budgetTimedOutSubs: [Subscriber] = []
            var queuedWaiters: [CheckedContinuation<Void, Never>] = []
            let oldStatus = state.status
            if releasePreStage {
                state.activePreStage = max(0, state.activePreStage - 1)
            } else {
                state.activeCachedBytes = max(0, state.activeCachedBytes - 1)
            }
            // core:S-5 / pct:S1: compare against BOTH `epoch` AND live `state.sessionEpoch` so an entry
            // from an ended session (even if re-queued) never enters `.frameQueued` and never reads.
            if let entry = state.entries[entryKey],
               entry.sessionEpoch == epoch,
               entry.sessionEpoch == state.sessionEpoch,
               (!entry.subscribers.isEmpty || entry.wasRequeued) {
                if !entry.isRemote && state.abandonedLocal >= maxAbandonedLocal {
                    // Re-check R2-B2 under lock so concurrent abandonments cannot sneak a local entry into the queue.
                    let (removed, subs) = removeQueuedEntryLocked(entry)
                    removed.waitTask?.cancel()
                    budgetTimedOutSubs = subs
                } else {
                    entry.stage = .frameQueued
                    if entry.isRemote && !entry.countedInBatch && !entry.wasRequeued
                        && entry.folderBatchEpoch == state.folderBatchEpoch
                        && !state.countedFinishedKeys.contains(entryKey) {
                        entry.countedInBatch = true
                        state.status.driveReadsTotal += 1
                    }
                    if let waiters = state.frameQueuedWaiters.removeValue(forKey: entryKey) {
                        queuedWaiters = waiters
                    }
                    // Keep total queued entries strictly bounded by `maxQueueLength` across stage transitions.
                    var queued = queuedEntriesLocked()
                    while queued.count > maxQueueLength, let worst = worstQueuedEntryLocked(in: queued) {
                        evicted.append(removeQueuedEntryLocked(worst))
                        queued = queuedEntriesLocked()
                    }
                    recordMaxQueueCountLocked()
                }
            } else if let entry = state.entries[entryKey], entry.sessionEpoch == epoch {
                entry.waitTask?.cancel()
                staleSubs = entry.subscribers
                entry.subscribers.removeAll()
                state.entries[entryKey] = nil
            }
            coordinatorTransition.append(pumpLocked())
            return (evicted, staleSubs, budgetTimedOutSubs, queuedWaiters, statusBroadcastIfChangedLocked(since: oldStatus))
        }

        cancelAndNotify(coordinatorTransition)
        for (entry, subs) in evicted {
            entry.waitTask?.cancel()
            for sub in subs {
                sub.continuation.yield(.generated(.waitedTooLong))
                sub.continuation.finish()
            }
        }
        for sub in budgetTimedOutSubs {
            sub.continuation.yield(.generated(.failed(.timedOut)))
            sub.continuation.finish()
        }
        for sub in staleSubs { sub.continuation.finish() }
        for waiter in queuedWaiters { waiter.resume() }
        broadcast(statusBroadcast)
    }

    private func transitionPreStageToCachedBytesQueued(entryKey: String, coveredIdentity: RemoteCacheIdentity?,
                                                       epoch: UInt64) {
        var coordinatorTransition = RemoteDrivePictureCoordinator.TransitionResult()
        let (evicted, staleSubs, statusBroadcast): ([(Entry, [Subscriber])], [Subscriber], (DrivePictureSessionStatus, [AsyncStream<DrivePictureSessionStatus>.Continuation])?) = lock.withLock {
            var evicted: [(Entry, [Subscriber])] = []
            var staleSubs: [Subscriber] = []
            let oldStatus = state.status
            state.activePreStage = max(0, state.activePreStage - 1)
            if let entry = state.entries[entryKey],
               entry.sessionEpoch == epoch,
               entry.sessionEpoch == state.sessionEpoch,
               (!entry.subscribers.isEmpty || entry.wasRequeued) {
                entry.coveredCacheIdentity = coveredIdentity
                entry.stage = .cachedBytesQueued
                var queued = queuedEntriesLocked()
                while queued.count > maxQueueLength, let worst = worstQueuedEntryLocked(in: queued) {
                    evicted.append(removeQueuedEntryLocked(worst))
                    queued = queuedEntriesLocked()
                }
                recordMaxQueueCountLocked()
            } else if let entry = state.entries[entryKey], entry.sessionEpoch == epoch {
                entry.waitTask?.cancel()
                staleSubs = entry.subscribers
                entry.subscribers.removeAll()
                state.entries[entryKey] = nil
            }
            coordinatorTransition.append(pumpLocked())
            return (evicted, staleSubs, statusBroadcastIfChangedLocked(since: oldStatus))
        }

        cancelAndNotify(coordinatorTransition)
        for (entry, subs) in evicted {
            entry.waitTask?.cancel()
            for sub in subs {
                sub.continuation.yield(.generated(.waitedTooLong))
                sub.continuation.finish()
            }
        }
        for sub in staleSubs { sub.continuation.finish() }
        broadcast(statusBroadcast)
    }

    private func shouldAbortBeforeFrameRead(entryKey: String, epoch: UInt64) -> Bool {
        lock.withLock {
            guard let entry = state.entries[entryKey],
                  entry.sessionEpoch == epoch,
                  entry.sessionEpoch == state.sessionEpoch else { return true }
            return entry.subscribers.isEmpty && !entry.wasRequeued
        }
    }

    private func dropStage(entryKey: String, epoch: UInt64, releasePreStage: Bool) {
        var subs: [Subscriber] = []
        var waitTask: Task<Void, Never>?
        var coordinatorTransition = RemoteDrivePictureCoordinator.TransitionResult()
        var statusBroadcast: (DrivePictureSessionStatus, [AsyncStream<DrivePictureSessionStatus>.Continuation])?
        lock.lock()
        let oldStatus = state.status
        if releasePreStage {
            state.activePreStage = max(0, state.activePreStage - 1)
        } else {
            state.activeCachedBytes = max(0, state.activeCachedBytes - 1)
        }
        if let entry = state.entries[entryKey], entry.sessionEpoch == epoch,
           (entry.sessionEpoch != state.sessionEpoch || (entry.subscribers.isEmpty && !entry.wasRequeued)) {
            waitTask = entry.waitTask
            subs = entry.subscribers
            entry.subscribers.removeAll()
            state.entries[entryKey] = nil
        }
        coordinatorTransition.append(pumpLocked())
        statusBroadcast = statusBroadcastIfChangedLocked(since: oldStatus)
        lock.unlock()
        waitTask?.cancel()
        cancelAndNotify(coordinatorTransition)
        for sub in subs { sub.continuation.finish() }
        broadcast(statusBroadcast)
    }

    private func finishStage(entryKey: String, result: DrivePictureState, storeInMemory: Bool,
                             epoch: UInt64, releasePreStage: Bool,
                             rememberedFailure: DrivePictureFailure? = nil) {
        var subs: [Subscriber] = []
        var waitTask: Task<Void, Never>?
        var coordinatorTransition = RemoteDrivePictureCoordinator.TransitionResult()
        var statusBroadcast: (DrivePictureSessionStatus, [AsyncStream<DrivePictureSessionStatus>.Continuation])?

        lock.lock()
        let oldStatus = state.status
        if releasePreStage {
            state.activePreStage = max(0, state.activePreStage - 1)
        } else {
            state.activeCachedBytes = max(0, state.activeCachedBytes - 1)
        }
        if let entry = state.entries[entryKey], entry.sessionEpoch == epoch {
            state.entries[entryKey] = nil
            waitTask = entry.waitTask
            subs = entry.subscribers
            let stillSameSession = entry.sessionEpoch == state.sessionEpoch
            if stillSameSession, entry.folderBatchEpoch == state.folderBatchEpoch, let rememberedFailure {
                recordBatchFailureLocked(rememberedFailure, forKey: entryKey, countAsFinishedRead: true)
            }
            if storeInMemory && entry.request.identity.hasUsableFrameScope {
                // core:S-5 / pct:S1 & core:B-2: compare against live `state.sessionEpoch`; never retain
                // `.picture` bytes in memory after `endSession()`, and never retain small states after
                // `endSession()` when `persistHistory == false`.
                if case .picture = result {
                    if stillSameSession {
                        storeMemoryStateLocked(result, forKey: entryKey,
                                               sourceHash: entry.request.identity.source.storageHash,
                                               driveID: entry.driveID)
                    }
                } else if stillSameSession || state.policy.persistHistory {
                    storeMemoryStateLocked(result, forKey: entryKey,
                                           sourceHash: entry.request.identity.source.storageHash,
                                           driveID: entry.driveID)
                }
            }
        }
        coordinatorTransition.append(pumpLocked())
        statusBroadcast = statusBroadcastIfChangedLocked(since: oldStatus)
        lock.unlock()

        waitTask?.cancel()
        cancelAndNotify(coordinatorTransition)
        for sub in subs {
            sub.continuation.yield(result)
            sub.continuation.finish()
        }
        broadcast(statusBroadcast)
    }

    private func fetchOnlinePicture(query: DriveLookupQuery, request: DrivePictureRequest,
                                    policy: DrivePicturePolicy, lookup: any DriveOnlineLookup) async -> DrivePicture? {
        guard case .matched(let match) = await lookup.lookup(query, policy: policy, includeDetails: false) else { return nil }
        let ref: DriveArtworkRef?
        let kind: DrivePictureKind
        switch query.kind {
        case .series:
            guard match.hasEpisodeStills, let episode = request.episode else { return nil }
            let season = request.season ?? 1
            let episodes = await lookup.seasonEpisodes(of: match, season: season, policy: policy)
            ref = episodes.first(where: { $0.episode == episode })?.still
            kind = .onlineStill
        case .film:
            ref = match.backdrop
            kind = .onlineBackdrop
        }
        guard let ref, let data = await lookup.imageData(ref, policy: policy), !data.isEmpty else { return nil }
        let dims = DriveFrameEncoder.dimensions(of: data) ?? (480, 270)
        return DrivePicture(kind: kind, imageData: data, pixelWidth: dims.width, pixelHeight: dims.height,
                            cacheKey: "online:" + ref.provider + ":" + ref.id)
    }

    private func runRemoteFrameRead(entryKey: String, driveID: String, request: DrivePictureRequest,
                                    allowMetered: Bool, epoch: UInt64, cacheVersion: DriveFrameCacheVersion) async {
        let sample = await remoteReader(request.source, request.identity.size, allowMetered, remoteDeadline)
        let source = request.identity.source
        let wasDeferredByPolicy: Bool = lock.withLock {
            guard let entry = state.entries[entryKey], entry.sessionEpoch == epoch else { return false }
            return entry.deferredByPolicy
        }

        // R2-B1 / F1 / tog:S3: playback deferral (whether from the host scheduler or from policy.networkMediaOpen)
        // is NOT a failure — never remember it in memory or on disk. Re-queue the entry into `.frameQueued` while
        // subscribers stay open (pausedForNetworkPlayback shows the paused state), with the normal 30 s wait timer
        // (core:N-4), so it reads cleanly once playback finishes (or yields `.waitedTooLong` if playback runs past the wait limit).
        if sample.failure == .deferredForPlayback || wasDeferredByPolicy {
            var cancelledWait: Task<Void, Never>?
            let (droppedSubs, queuedWaiters, coordinatorTransition, statusBroadcast): ([Subscriber], [CheckedContinuation<Void, Never>], RemoteDrivePictureCoordinator.TransitionResult, (DrivePictureSessionStatus, [AsyncStream<DrivePictureSessionStatus>.Continuation])?) = lock.withLock {
                var droppedSubs: [Subscriber] = []
                var queuedWaiters: [CheckedContinuation<Void, Never>] = []
                let oldStatus = state.status
                state.activeRemote = max(0, state.activeRemote - 1)
                var transition = driveCoordinator.finishSlot(driveID: driveID, outcome: .neutral,
                                                             at: clock(), exceptObserverID: coordinatorObserverID)
                if let entry = state.entries[entryKey], entry.sessionEpoch == epoch {
                    entry.deferredByPolicy = false
                    let stillSameSession = entry.sessionEpoch == state.sessionEpoch
                    if stillSameSession {
                        state.status.bytesRead += sample.bytesRead
                    }
                    if stillSameSession && (!entry.subscribers.isEmpty || entry.wasRequeued) {
                        entry.stage = .frameQueued
                        entry.workTask = nil
                        if !entry.subscribers.isEmpty && !entry.didYieldWaitedTooLong && entry.waitTask == nil {
                            scheduleWaitTimeoutLocked(for: entry)
                        }
                        if let waiters = state.frameQueuedWaiters.removeValue(forKey: entryKey) {
                            queuedWaiters = waiters
                        }
                    } else {
                        let (removed, subs) = removeQueuedEntryLocked(entry)
                        cancelledWait = removed.waitTask
                        removed.waitTask = nil
                        droppedSubs = subs
                    }
                }
                transition.append(pumpLocked())
                return (droppedSubs, queuedWaiters, transition, statusBroadcastIfChangedLocked(since: oldStatus))
            }
            cancelledWait?.cancel()
            cancelAndNotify(coordinatorTransition)
            for sub in droppedSubs { sub.continuation.finish() }
            for waiter in queuedWaiters { waiter.resume() }
            broadcast(statusBroadcast)
            return
        }

        let finalState: DrivePictureState
        var recordedFailure: DrivePictureFailure?

        if case .chosen(let choice) = sample.outcome,
           let encoded = DriveFrameEncoder.encodeJPEG(choice.frame) {
            let picture = DrivePicture(kind: .driveFrame, imageData: encoded.data,
                                       pixelWidth: encoded.width, pixelHeight: encoded.height,
                                       cacheKey: "drive-frame:" + (request.identity.hasUsableFrameScope ? entryKey : UUID().uuidString))
            if liveCanPersistFrame(for: source) {
                frameCache.storeFrame(picture, for: request.identity, persistHistory: true,
                                      ifVersion: cacheVersion,
                                      isPersistAllowed: { [weak self] in self?.liveCanPersistFrame(for: source) ?? false },
                                      isFlushAllowed: makePersistHistoryCheck())
            }
            finalState = .picture(picture)
        } else {
            let failure = DrivePictureFailure(sample.failure ?? .unavailable) ?? .unavailable
            if failure == .metered {
                finalState = .generated(.metered)
            } else {
                recordedFailure = failure
                finalState = failure == .noData ? .noData : .generated(.failed(failure))
                // pct:N3 & T26: token/auth failures and remote `.timedOut` are remembered in memory only
                // (never persisted 24 h on disk); `.noData`, `.notVideo`, `.budgetExhausted` keep 24 h disk memory.
                if failure != .timedOut && !sample.isAuthFailure && liveCanPersistFrame(for: source) {
                    frameCache.recordFailure(failure, for: request.identity, persistHistory: true,
                                             ifVersion: cacheVersion,
                                             isPersistAllowed: { [weak self] in self?.liveCanPersistFrame(for: source) ?? false },
                                             isFlushAllowed: makePersistHistoryCheck())
                }
            }
        }

        var cancelledWait: Task<Void, Never>?
        let (subs, coordinatorTransition, statusBroadcast): ([Subscriber], RemoteDrivePictureCoordinator.TransitionResult, (DrivePictureSessionStatus, [AsyncStream<DrivePictureSessionStatus>.Continuation])?) = lock.withLock {
            var subs: [Subscriber] = []
            var slotOutcome: RemoteDrivePictureCoordinator.SlotOutcome = .neutral
            let oldStatus = state.status
            let now = clock()
            state.activeRemote = max(0, state.activeRemote - 1)
            if let entry = state.entries.removeValue(forKey: entryKey) {
                cancelledWait = entry.waitTask
                entry.waitTask = nil
                subs = entry.subscribers
                let stillSameSession = entry.sessionEpoch == state.sessionEpoch
                let readsFrames = state.policy.readsFrames(from: source)
                let stillSameBatch = stillSameSession && entry.folderBatchEpoch == state.folderBatchEpoch
                if stillSameSession {
                    state.status.bytesRead += sample.bytesRead
                }
                if stillSameBatch {
                    if state.countedFinishedKeys.insert(entryKey).inserted {
                        state.status.driveReadsFinished += 1
                        if !entry.countedInBatch {
                            state.status.driveReadsTotal += 1
                        }
                        if state.status.driveReadsTotal < state.status.driveReadsFinished {
                            state.status.driveReadsTotal = state.status.driveReadsFinished
                        }
                    }
                    entry.countedInBatch = false
                    if let recordedFailure {
                        recordBatchFailureLocked(recordedFailure, forKey: entryKey, countAsFinishedRead: false)
                    }
                }
                if readsFrames && request.identity.hasUsableFrameScope {
                    if case .picture = finalState {
                        if stillSameSession {
                            storeMemoryStateLocked(finalState, forKey: entryKey,
                                                   sourceHash: source.storageHash, driveID: driveID)
                        }
                    } else if stillSameSession || state.policy.persistHistory {
                        storeMemoryStateLocked(finalState, forKey: entryKey,
                                               sourceHash: source.storageHash, driveID: driveID)
                    }
                }
                if let recordedFailure, request.identity.hasUsableFrameScope {
                    let lifetime = recordedFailure == .timedOut
                        ? Self.timeoutMemoryLifetime
                        : DriveFrameCache.failureLifetime
                    recordMemoryFailureLocked(recordedFailure, forKey: entryKey,
                                              sourceHash: source.storageHash,
                                              expiresAt: now.addingTimeInterval(lifetime),
                                              now: now)
                    state.clearedFailureKeys.remove(entryKey)
                }
                if stillSameSession && readsFrames {
                    if case .picture = finalState {
                        slotOutcome = .resetBackoff
                    } else if let recordedFailure {
                        switch recordedFailure {
                        case .timedOut:
                            slotOutcome = .timeout
                        case .noData, .notVideo, .budgetExhausted:
                            slotOutcome = .resetBackoff
                        case .metered, .unavailable:
                            slotOutcome = .neutral
                        }
                    }
                }
            }
            var transition = driveCoordinator.finishSlot(driveID: driveID, outcome: slotOutcome,
                                                         at: now, exceptObserverID: coordinatorObserverID)
            transition.append(pumpLocked())
            return (subs, transition, statusBroadcastIfChangedLocked(since: oldStatus))
        }

        cancelledWait?.cancel()
        cancelAndNotify(coordinatorTransition)
        broadcast(statusBroadcast)
        for sub in subs {
            sub.continuation.yield(finalState)
            sub.continuation.finish()
        }
    }

    /// Memory-only lifetime for timed-out remote and local reads (10 minutes, never persisted 24 h on disk).
    static let timeoutMemoryLifetime: TimeInterval = 600
    /// Memory-only lifetime for timed-out local share / external-disk reads (10 minutes, never persisted 24 h on disk).
    static let localTimeoutMemoryLifetime: TimeInterval = timeoutMemoryLifetime

    private func runLocalFrameRead(entryKey: String, request: DrivePictureRequest,
                                   epoch: UInt64, cacheVersion: DriveFrameCacheVersion) async {
        let (outcome, timedOut) = await runLocalWithDeadline(url: request.source.url)
        let finalState: DrivePictureState
        var recordedFailure: DrivePictureFailure?
        let source = request.identity.source

        if !timedOut, case .chosen(let choice) = outcome,
           let encoded = DriveFrameEncoder.encodeJPEG(choice.frame) {
            let picture = DrivePicture(kind: .shareFrame, imageData: encoded.data,
                                       pixelWidth: encoded.width, pixelHeight: encoded.height,
                                       cacheKey: "drive-frame:" + entryKey)
            if livePersistHistory() {
                frameCache.storeFrame(picture, for: request.identity, persistHistory: true,
                                      ifVersion: cacheVersion,
                                      isPersistAllowed: makePersistHistoryCheck(),
                                      isFlushAllowed: makePersistHistoryCheck())
            }
            finalState = .picture(picture)
        } else {
            let failure: DrivePictureFailure = timedOut ? .timedOut : (DrivePictureFailure(outcome.failure ?? .unavailable) ?? .unavailable)
            recordedFailure = failure
            finalState = failure == .noData ? .noData : .generated(.failed(failure))
            // Timed-out local reads (e.g. external disk waking up or slow share) are remembered in memory
            // only for 10 minutes — never persisted to disk for 24 h.
            if failure != .timedOut && livePersistHistory() {
                frameCache.recordFailure(failure, for: request.identity, persistHistory: true,
                                         ifVersion: cacheVersion,
                                         isPersistAllowed: makePersistHistoryCheck(),
                                         isFlushAllowed: makePersistHistoryCheck())
            }
        }

        var cancelledWait: Task<Void, Never>?
        var coordinatorTransition = RemoteDrivePictureCoordinator.TransitionResult()
        let (subs, fastFailedLocal, statusBroadcast): ([Subscriber], [(Entry, [Subscriber])], (DrivePictureSessionStatus, [AsyncStream<DrivePictureSessionStatus>.Continuation])?) = lock.withLock {
            var subs: [Subscriber] = []
            var fastFailedLocal: [(Entry, [Subscriber])] = []
            let oldStatus = state.status
            state.activeLocalShare = max(0, state.activeLocalShare - 1)
            // Note: when `timedOut == true`, `state.abandonedLocal` was already incremented synchronously
            // inside `runLocalWithDeadline` under `self.lock` so a fast-unblocking reader can never decrement
            // before the charge is recorded.
            if let entry = state.entries.removeValue(forKey: entryKey) {
                cancelledWait = entry.waitTask
                entry.waitTask = nil
                subs = entry.subscribers
                let stillSameSession = entry.sessionEpoch == state.sessionEpoch
                if case .picture = finalState {
                    if stillSameSession {
                        storeMemoryStateLocked(finalState, forKey: entryKey,
                                               sourceHash: source.storageHash, driveID: nil)
                    }
                } else if stillSameSession || state.policy.persistHistory {
                    storeMemoryStateLocked(finalState, forKey: entryKey,
                                           sourceHash: source.storageHash, driveID: nil)
                }
                if let recordedFailure {
                    let now = clock()
                    let lifetime = recordedFailure == .timedOut
                        ? Self.localTimeoutMemoryLifetime
                        : DriveFrameCache.failureLifetime
                    recordMemoryFailureLocked(recordedFailure, forKey: entryKey,
                                              sourceHash: source.storageHash,
                                              expiresAt: now.addingTimeInterval(lifetime),
                                              now: now)
                    state.clearedFailureKeys.remove(entryKey)
                }
            }
            if state.abandonedLocal >= maxAbandonedLocal {
                // R2-B2: while the abandoned-reader budget is full, immediately fail queued local share
                // requests as `.timedOut` without starting more readers.
                for queuedEntry in Array(state.entries.values) where queuedEntry.stage == .frameQueued && !queuedEntry.isRemote {
                    fastFailedLocal.append(removeQueuedEntryLocked(queuedEntry))
                }
            }
            coordinatorTransition.append(pumpLocked())
            return (subs, fastFailedLocal, statusBroadcastIfChangedLocked(since: oldStatus))
        }

        cancelledWait?.cancel()
        cancelAndNotify(coordinatorTransition)
        broadcast(statusBroadcast)
        for sub in subs {
            sub.continuation.yield(finalState)
            sub.continuation.finish()
        }
        for (entry, droppedSubs) in fastFailedLocal {
            entry.waitTask?.cancel()
            for sub in droppedSubs {
                sub.continuation.yield(.generated(.failed(.timedOut)))
                sub.continuation.finish()
            }
        }
    }

    private final class LocalDeadlineCallState: @unchecked Sendable {
        var done = false
        var timedOut = false
        var timer: Task<Void, Never>?
    }

    private func runLocalWithDeadline(url: URL) async -> (outcome: PosterFrameOutcome, timedOut: Bool) {
        let blocking = blockingLocalReader
        let asyncReader = localReader
        let limit = localDeadline
        let sleeper = sleep
        let call = LocalDeadlineCallState()
        return await withCheckedContinuation { continuation in
            let finish: @Sendable (PosterFrameOutcome, Bool) -> Void = { [weak self] outcome, timedOut in
                guard let self else { return }
                var coordinatorTransition = RemoteDrivePictureCoordinator.TransitionResult()
                let (shouldResume, timerToCancel, fastFailedLocal, waiters, statusBroadcast): (
                    Bool,
                    Task<Void, Never>?,
                    [(Entry, [Subscriber])],
                    [CheckedContinuation<Void, Never>],
                    (DrivePictureSessionStatus, [AsyncStream<DrivePictureSessionStatus>.Continuation])?
                ) = self.lock.withLock {
                    let oldStatus = self.state.status
                    if call.done {
                        if !timedOut && call.timedOut {
                            // R2-B2: a previously abandoned local reader finally unblocked -> reclaim its
                            // budget slot atomically under the same lock that charged it on timeout.
                            self.state.abandonedLocal = max(0, self.state.abandonedLocal - 1)
                            let ready: [CheckedContinuation<Void, Never>]
                            if self.state.abandonedLocal == 0 {
                                ready = self.state.abandonedZeroWaiters
                                self.state.abandonedZeroWaiters.removeAll()
                            } else {
                                ready = []
                            }
                            coordinatorTransition.append(self.pumpLocked())
                            return (false, nil, [], ready, self.statusBroadcastIfChangedLocked(since: oldStatus))
                        }
                        return (false, nil, [], [], nil)
                    }
                    call.done = true
                    call.timedOut = timedOut
                    let timer = call.timer
                    call.timer = nil
                    var fastFailed: [(Entry, [Subscriber])] = []
                    if timedOut {
                        // R2-B2: charge abandoned budget synchronously under `self.lock` BEFORE resuming
                        // so a late reader returning immediately after timeout can never race ahead of `+1`.
                        self.state.abandonedLocal += 1
                        if self.state.abandonedLocal >= self.maxAbandonedLocal {
                            for queuedEntry in Array(self.state.entries.values)
                            where queuedEntry.stage == .frameQueued && !queuedEntry.isRemote {
                                fastFailed.append(self.removeQueuedEntryLocked(queuedEntry))
                            }
                        }
                    }
                    return (true, timer, fastFailed, [], self.statusBroadcastIfChangedLocked(since: oldStatus))
                }
                timerToCancel?.cancel()
                self.cancelAndNotify(coordinatorTransition)
                if shouldResume {
                    continuation.resume(returning: (outcome, timedOut))
                }
                for (entry, droppedSubs) in fastFailedLocal {
                    entry.waitTask?.cancel()
                    for sub in droppedSubs {
                        sub.continuation.yield(.generated(.failed(.timedOut)))
                        sub.continuation.finish()
                    }
                }
                for waiter in waiters { waiter.resume() }
                self.broadcast(statusBroadcast)
            }
            // R2-B2 / core:S-6: unstructured race (never a task group) so a hung SMB mount cannot pin
            // the continuation past `localDeadline`. Synchronous blocking readers dispatch onto
            // `localBlockingQueue` (off Swift's cooperative pool), and `PosterFrameSampler.choose`
            // dispatches its `resourceValues` stat onto `PosterFrameSampler`'s bounded local stat pool.
            let workerTask: Task<Void, Never>?
            if let blocking {
                workerTask = nil
                Self.localBlockingQueue.async {
                    let outcome = blocking(url)
                    finish(outcome, false)
                }
            } else {
                workerTask = Task.detached(priority: .utility) {
                    let outcome = await asyncReader(url)
                    finish(outcome, false)
                }
            }
            let timerTask = Task.detached(priority: .utility) {
                do { try await sleeper(limit) } catch { return }
                workerTask?.cancel()
                finish(.none(reason: "local share sample timed out", candidates: []), true)
            }
            let alreadyDone = self.lock.withLock { () -> Bool in
                if call.done { return true }
                call.timer = timerTask
                return false
            }
            if alreadyDone { timerTask.cancel() }
        }
    }

    static func defaultLocalReader(tools: EmbeddedCoverTools) -> LocalFrameReader {
        { url in
            await PosterFrameSampler.choose(from: url, tools: tools, pool: .driveBrowser, statTimeout: nil, restrictFormats: true)
        }
    }

    private func makePersistHistoryCheck() -> @Sendable () -> Bool {
        let flag = persistHistoryFlag
        return { flag.withLock { $0 } }
    }

    private func livePersistHistory() -> Bool {
        lock.withLock { state.policy.persistHistory }
    }

    private func liveCanPersistFrame(for source: DriveBrowserSource) -> Bool {
        lock.withLock { state.policy.persistHistory && state.policy.readsFrames(from: source) }
    }

    private func broadcast(_ update: (DrivePictureSessionStatus, [AsyncStream<DrivePictureSessionStatus>.Continuation])?) {
        guard let (status, listeners) = update else { return }
        for listener in listeners { listener.yield(status) }
    }

    private func enqueueDiskTask(_ work: @escaping @Sendable () -> Void) {
        let id = UUID()
        // R2-S4: register under `lock` before the detached task can remove `id`, so a fast task
        // can never leave a stale entry behind and hang `drainBackgroundDiskWorkForTesting`.
        lock.withLock {
            let task = Task.detached(priority: .utility) { [weak self] in
                work()
                self?.lock.withLock { self?.state.backgroundDiskTasks[id] = nil }
            }
            state.backgroundDiskTasks[id] = task
        }
    }
}

// MARK: - Testing Hooks

extension LiveDrivePictureService {
    /// Test-only: current number of queued requests across pre-stage, cached-bytes, and frame queues.
    var queuedCountForTesting: Int { lock.withLock { queuedEntriesLocked().count } }
    /// Test-only: high-water mark of queued entries observed by this service instance.
    var maxObservedQueueCountForTesting: Int { lock.withLock { state.maxObservedQueueCount } }
    /// Test-only: total JPEG bytes currently retained in the bounded in-memory picture LRU.
    var memoryPictureBytesForTesting: Int { lock.withLock { state.memoryPictures.totalBytes } }
    /// Test-only: number of timed-out local readers currently occupying the abandoned-reader budget.
    var abandonedLocalCountForTesting: Int { lock.withLock { state.abandonedLocal } }
    /// Test-only: the underlying coordinator's active pause deadline for `driveID` (even if no foreground tile is waiting).
    func pausedUntilForTesting(driveID: String) -> Date? {
        driveCoordinator.pausedUntil(forDriveID: driveID, at: clock())
    }

    /// Test-only: deterministically awaits all abandoned local readers returning (zero sleeps or polling).
    func waitForAbandonedLocalDrainForTesting() async {
        await withCheckedContinuation { continuation in
            let alreadyZero = lock.withLock { () -> Bool in
                if state.abandonedLocal == 0 { return true }
                state.abandonedZeroWaiters.append(continuation)
                return false
            }
            if alreadyZero { continuation.resume() }
        }
    }

    /// Test-only: deterministically awaits an entry entering `.frameQueued` (e.g. after playback deferral).
    func waitForFrameQueuedForTesting(identity: DriveFileIdentity) async {
        let key = identity.cacheKey
        await withCheckedContinuation { continuation in
            let alreadyQueued = lock.withLock { () -> Bool in
                if state.entries[key]?.stage == .frameQueued { return true }
                state.frameQueuedWaiters[key, default: []].append(continuation)
                return false
            }
            if alreadyQueued { continuation.resume() }
        }
    }

    /// Test-only: awaits all pending background disk tasks (launch purge, source removal, failure clear, flush).
    func drainBackgroundDiskWorkForTesting() async {
        while true {
            let tasks = lock.withLock { Array(state.backgroundDiskTasks.values) }
            guard !tasks.isEmpty else { return }
            for task in tasks { await task.value }
        }
    }
}
