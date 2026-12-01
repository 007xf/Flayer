import Foundation
import os

/// What ffprobe says about the first video stream, as far as picking frames needs it.
public struct PosterVideoInfo: Equatable, Sendable {
    public var width = 0
    public var height = 0
    public var duration: Double = 0
    public var colorTransfer = ""
    public var colorPrimaries = ""
    public var colorSpace = ""
    /// Dolby Vision profile from the stream's side data, when there is one.
    public var dolbyVisionProfile: Int?

    public var hdrTransfer: PosterHDRConversion.Transfer? {
        switch colorTransfer {
        case "smpte2084": return .pq
        case "arib-std-b67": return .hlg
        default: return nil
        }
    }

    /// Dolby Vision profile 5 stores its picture in a private colour space that ordinary conversion shows as
    /// green and purple; frames of such a file are not used.
    public var isUnrenderable: Bool { dolbyVisionProfile == 5 }
}

public enum PosterFrameHandling: Equatable, Sendable {
    case sdr
    case toneMapped(PosterHDRConversion.Transfer)
}

public struct PosterFrameCandidate: Equatable, Sendable {
    public var position: Double
    public var score: FrameScore?
}

public struct PosterFrameChoice: Sendable {
    public var frame: RGBFrame
    public var position: Double
    public var score: FrameScore
    public var handling: PosterFrameHandling
    public var candidates: [PosterFrameCandidate]
}

/// Typed failure/outcome classification for frame sampling (drive-browser spec 3.4, B5).
public enum PosterFrameFailure: String, Equatable, Sendable, Codable, CaseIterable {
    /// Response headers arrived expecting body bytes, but zero body bytes came before connection close or deadline.
    case noData
    case timedOut
    case metered
    case budgetExhausted
    case notVideo
    case unavailable
    /// Sampling was paused/cancelled because a network player registered for this origin (R2-B1 / F1).
    /// Never remembered as a failure; the service re-queues the tile and reads it once playback ends.
    case deferredForPlayback

    public static func from(reason: String) -> PosterFrameFailure {
        switch reason {
        case "drive sent no data":
            return .noData
        case "drive sample timed out", PosterFrameSampler.localStatTimedOutReason:
            return .timedOut
        case "network unavailable or metered":
            return .metered
        case "drive byte budget exhausted":
            return .budgetExhausted
        case "no video stream", "drive video probe failed", "not a video":
            return .notVideo
        case "remote sampling deferred during playback":
            return .deferredForPlayback
        default:
            return .unavailable
        }
    }
}

public enum PosterFrameOutcome: Sendable {
    case chosen(PosterFrameChoice)
    /// No frame could be used; the reason is for reports and tests.
    case none(reason: String, candidates: [PosterFrameCandidate])

    public var choice: PosterFrameChoice? { if case .chosen(let value) = self { return value }; return nil }

    /// Typed failure reason for `.none`, nil when a frame was chosen.
    public var failure: PosterFrameFailure? {
        switch self {
        case .chosen: return nil
        case .none(let reason, _): return PosterFrameFailure.from(reason: reason)
        }
    }
}

/// Detailed result of a remote drive frame read, carrying the typed failure and exact body bytes transferred.
public struct RemotePosterSampleResult: Sendable {
    public var outcome: PosterFrameOutcome
    public var failure: PosterFrameFailure?
    public var bytesRead: Int64
    /// True when the drive rejected credentials (e.g. expired token / HTTP 401 / 403), so callers can
    /// remember the failure in memory only instead of persisting a 24 h disk failure (pct:N3).
    public var isAuthFailure: Bool

    public init(outcome: PosterFrameOutcome, failure: PosterFrameFailure? = nil, bytesRead: Int64 = 0,
                isAuthFailure: Bool = false) {
        self.outcome = outcome
        self.failure = failure ?? outcome.failure
        self.bytesRead = max(0, bytesRead)
        self.isAuthFailure = isAuthFailure
    }

    public var choice: PosterFrameChoice? { outcome.choice }
}

/// Picks the picture for a generated poster: about five positions across the file, each read as a small frame
/// with the bundled or discovered ffmpeg, scored, the best kept. Independent of where the user stopped watching.
/// HDR (PQ, HLG) frames are tone-mapped here, see `PosterHDRConversion`.
public enum PosterFrameSampler {
    public static let positionFractions: [Double] = [0.12, 0.28, 0.45, 0.62, 0.80]
    /// Used when the container gives no duration.
    public static let fallbackSeconds: [Double] = [4, 12, 25, 45, 70]
    public static let frameWidth = 640
    public static let frameTimeout: TimeInterval = 12
    static let concurrentReads = 3

    /// Size and modification date: what "this version of the file" means for caching.
    public static func fileStamp(of url: URL) -> String {
        // A fresh URL: a URL object keeps the resource values it read first, which go stale when a file is replaced.
        guard url.isFileURL, let values = try? URL(fileURLWithPath: url.path).resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey]) else { return "" }
        return "\(values.fileSize ?? 0)-\(Int(values.contentModificationDate?.timeIntervalSince1970 ?? 0))"
    }

    /// Separate bounded off-pool `stat` queues so stuck mounts in the drive browser cannot starve
    /// healthy-disk poster-wall stats (and vice versa), while capping stuck threads per caller (groups:S1).
    enum LocalStatPool: Sendable {
        case posterWall
        case driveBrowser
        /// Test-only isolated pool instance so concurrent tests never collide on process-wide static pools.
        case isolated(LocalStatSlotPool)
    }

    /// Maximum number of concurrent off-pool local file `stat` (`resourceValues`) calls per pool
    /// so a stale SMB/NFS share can park at most two worker threads per caller (core:N-3 / groups:S1).
    static let maxConcurrentLocalStats = 2
    /// Default deadline for an off-pool local file `stat` once it begins running, so callers without an
    /// outer deadline (the poster wall) never hang behind a dead share or slow-waking external disk.
    static let defaultLocalStatTimeout: Duration = .seconds(5)
    /// Distinct `.none` reason when an off-pool local `stat` misses its deadline (never conflated with
    /// `"not a local file"`, so poster wall retries after 10 min and drive browser remembers 10 min in memory).
    static let localStatTimedOutReason = "local stat timed out"
    typealias LocalStatSleep = @Sendable (Duration) async throws -> Void

    private enum LocalStatOutcome: Sendable {
        case regularFile
        case notRegularFile
        case timedOut
    }

    final class LocalStatSlotPool: @unchecked Sendable {
        struct PoolState {
            var running: Set<UUID> = []
            var activeStuck: Set<UUID> = []
            var queuedWaiters: [UUID: @Sendable () -> Void] = [:]
            var queuedCountObservers: [(target: Int, continuation: CheckedContinuation<Void, Never>)] = []
            var countObservers: [(maxRunning: Int, maxStuck: Int, continuation: CheckedContinuation<Void, Never>)] = []
            var stuckObservers: [(minStuck: Int, continuation: CheckedContinuation<Void, Never>)] = []
            var deadlinePassCount = 0
            var deadlinePassObservers: [(target: Int, continuation: CheckedContinuation<Void, Never>)] = []
        }

        let queue: OperationQueue
        let lock = OSAllocatedUnfairLock(initialState: PoolState())

        init(name: String, maxConcurrent: Int) {
            let queue = OperationQueue()
            queue.name = name
            queue.qualityOfService = .utility
            queue.maxConcurrentOperationCount = maxConcurrent
            self.queue = queue
        }
    }

    private static let posterWallStatPool = LocalStatSlotPool(
        name: "Flayer.PosterFrameSampler.LocalStat.PosterWall",
        maxConcurrent: maxConcurrentLocalStats
    )

    private static let driveBrowserStatPool = LocalStatSlotPool(
        name: "Flayer.PosterFrameSampler.LocalStat.DriveBrowser",
        maxConcurrent: maxConcurrentLocalStats
    )

    private static func localStatPool(for pool: LocalStatPool) -> LocalStatSlotPool {
        switch pool {
        case .posterWall: return posterWallStatPool
        case .driveBrowser: return driveBrowserStatPool
        case .isolated(let custom): return custom
        }
    }

    /// Test-only: creates a fresh 2-slot pool isolated from the process-wide static pools.
    static func makeIsolatedStatPoolForTesting(name: String) -> LocalStatPool {
        .isolated(LocalStatSlotPool(name: "Flayer.PosterFrameSampler.LocalStat.Test.\(name)", maxConcurrent: maxConcurrentLocalStats))
    }

    /// Test-only: returns true iff two `LocalStatPool` values resolve to the same underlying slot pool.
    static func sharesStatPoolForTesting(_ lhs: LocalStatPool, _ rhs: LocalStatPool) -> Bool {
        localStatPool(for: lhs) === localStatPool(for: rhs)
    }

    /// Test-only: current `(running, stuck, queued)` counts for a local stat pool.
    static func localStatPoolSnapshotForTesting(_ pool: LocalStatPool) -> (running: Int, stuck: Int, queued: Int) {
        localStatPool(for: pool).lock.withLock { ps in
            (running: ps.running.count, stuck: ps.activeStuck.count, queued: ps.queuedWaiters.count)
        }
    }

    /// Test-only: suspends until at least `count` callers are registered in `queuedWaiters` for `pool`.
    static func waitForLocalStatQueuedCountForTesting(_ count: Int, in pool: LocalStatPool) async {
        let slotPool = localStatPool(for: pool)
        await withCheckedContinuation { continuation in
            let alreadyReached: Bool = slotPool.lock.withLock { ps in
                if ps.queuedWaiters.count >= count { return true }
                ps.queuedCountObservers.append((target: count, continuation: continuation))
                return false
            }
            if alreadyReached { continuation.resume() }
        }
    }

    /// Test-only: suspends until `running <= maxRunning` and `stuck <= maxStuck` for `pool`.
    static func waitForLocalStatPoolCountsForTesting(maxRunning: Int, maxStuck: Int, in pool: LocalStatPool) async {
        let slotPool = localStatPool(for: pool)
        await withCheckedContinuation { continuation in
            let alreadyReached: Bool = slotPool.lock.withLock { ps in
                if ps.running.count <= maxRunning && ps.activeStuck.count <= maxStuck { return true }
                ps.countObservers.append((maxRunning: maxRunning, maxStuck: maxStuck, continuation: continuation))
                return false
            }
            if alreadyReached { continuation.resume() }
        }
    }

    /// Test-only: suspends until `activeStuck.count >= minStuck` for `pool`.
    static func waitForLocalStatStuckCountForTesting(_ minStuck: Int, in pool: LocalStatPool) async {
        let slotPool = localStatPool(for: pool)
        await withCheckedContinuation { continuation in
            let alreadyReached: Bool = slotPool.lock.withLock { ps in
                if ps.activeStuck.count >= minStuck { return true }
                ps.stuckObservers.append((minStuck: minStuck, continuation: continuation))
                return false
            }
            if alreadyReached { continuation.resume() }
        }
    }

    /// Test-only: suspends until at least `count` per-stat deadline firings have finished running in `pool`.
    static func waitForLocalStatDeadlinePassCountForTesting(_ count: Int, in pool: LocalStatPool) async {
        let slotPool = localStatPool(for: pool)
        await withCheckedContinuation { continuation in
            let alreadyReached: Bool = slotPool.lock.withLock { ps in
                if ps.deadlinePassCount >= count { return true }
                ps.deadlinePassObservers.append((target: count, continuation: continuation))
                return false
            }
            if alreadyReached { continuation.resume() }
        }
    }

    /// Test-only: invoked with the selected `LocalStatPool` when `checkRegularLocalFile` begins.
    @TaskLocal static var observedStatPoolForTesting: (@Sendable (LocalStatPool) -> Void)?

    private static func drainReadyCountObserversLocked(_ ps: inout LocalStatSlotPool.PoolState) -> [CheckedContinuation<Void, Never>] {
        var ready: [CheckedContinuation<Void, Never>] = []
        ps.countObservers.removeAll { obs in
            if ps.running.count <= obs.maxRunning && ps.activeStuck.count <= obs.maxStuck {
                ready.append(obs.continuation)
                return true
            }
            return false
        }
        return ready
    }

    private static func drainReadyStuckObserversLocked(_ ps: inout LocalStatSlotPool.PoolState) -> [CheckedContinuation<Void, Never>] {
        var ready: [CheckedContinuation<Void, Never>] = []
        ps.stuckObservers.removeAll { obs in
            if ps.activeStuck.count >= obs.minStuck {
                ready.append(obs.continuation)
                return true
            }
            return false
        }
        return ready
    }

    private struct LocalStatWaitState {
        var continuation: CheckedContinuation<LocalStatOutcome, Never>?
        var timeoutTask: Task<Void, Never>?
        var result: LocalStatOutcome = .notRegularFile
        var callerFinished = false
        var statCompleted = false
        var cancelled = false
        var deadlinePassed = false
    }

    private static func checkRegularLocalFile(
        _ url: URL,
        pool: LocalStatPool,
        statTimeout: Duration?,
        sleep: @escaping LocalStatSleep,
        stat: @escaping @Sendable (URL) -> Bool
    ) async -> LocalStatOutcome {
        guard url.isFileURL else { return .notRegularFile }
        Self.observedStatPoolForTesting?(pool)
        let slotPool = localStatPool(for: pool)
        let callID = UUID()
        let state = OSAllocatedUnfairLock(initialState: LocalStatWaitState())
        let operation = BlockOperation()

        /// Resumes the caller's continuation at most once. Does NOT cancel `timeoutTask` so an abandoned
        /// running `stat(url)` keeps its execution deadline and is marked stuck only if it outlives it.
        @Sendable func resumeCaller(_ value: LocalStatOutcome) {
            let cont: CheckedContinuation<LocalStatOutcome, Never>? = state.withLock { s in
                guard !s.callerFinished else { return nil }
                s.callerFinished = true
                s.result = value
                let c = s.continuation
                s.continuation = nil
                return c
            }
            cont?.resume(returning: value)
        }

        @Sendable func markStuckAndFailWaiters() {
            let (waitersToFail, stuckReady): ([@Sendable () -> Void], [CheckedContinuation<Void, Never>]) = slotPool.lock.withLock { ps in
                guard ps.running.contains(callID) else { return ([], []) }
                ps.activeStuck.insert(callID)
                let stuckReady = Self.drainReadyStuckObserversLocked(&ps)
                if ps.activeStuck.count >= maxConcurrentLocalStats {
                    let waiters = Array(ps.queuedWaiters.values)
                    ps.queuedWaiters.removeAll()
                    return (waiters, stuckReady)
                }
                return ([], stuckReady)
            }
            for fail in waitersToFail { fail() }
            for obs in stuckReady { obs.resume() }
        }

        operation.addExecutionBlock { [weak operation] in
            let shouldRun: Bool = state.withLock { s in
                !s.callerFinished && !s.cancelled && operation?.isCancelled == false
            }
            guard shouldRun else {
                let countReady: [CheckedContinuation<Void, Never>] = slotPool.lock.withLock { ps in
                    _ = ps.queuedWaiters.removeValue(forKey: callID)
                    return Self.drainReadyCountObserversLocked(&ps)
                }
                for obs in countReady { obs.resume() }
                resumeCaller(.notRegularFile)
                return
            }

            slotPool.lock.withLock { ps in
                _ = ps.queuedWaiters.removeValue(forKey: callID)
                ps.running.insert(callID)
            }

            // Re-check cancellation after registering in `running` so an `onCancel` that raced before
            // `running.insert` neither enters `stat` nor leaves `callID` unaccounted.
            let cancelledBeforeStat: Bool = state.withLock { s in
                if s.cancelled || s.callerFinished {
                    s.statCompleted = true
                    return true
                }
                return false
            }
            if cancelledBeforeStat {
                let countReady: [CheckedContinuation<Void, Never>] = slotPool.lock.withLock { ps in
                    ps.running.remove(callID)
                    ps.activeStuck.remove(callID)
                    return Self.drainReadyCountObserversLocked(&ps)
                }
                for obs in countReady { obs.resume() }
                resumeCaller(.notRegularFile)
                return
            }

            // Start the per-stat deadline only when `stat(url)` actually begins on a pool slot, so queue wait
            // behind a slow-but-finishing disk never counts against this caller's deadline. Uses the caller's
            // deadline when given or `defaultLocalStatTimeout` (5 s) to bound abandoned running stats.
            let effectiveDeadline = statTimeout ?? defaultLocalStatTimeout
            let timeoutTask = Task {
                try? await sleep(effectiveDeadline)
                guard !Task.isCancelled else { return }
                defer {
                    let ready: [CheckedContinuation<Void, Never>] = slotPool.lock.withLock { ps in
                        ps.deadlinePassCount += 1
                        var woke: [CheckedContinuation<Void, Never>] = []
                        ps.deadlinePassObservers.removeAll { obs in
                            if ps.deadlinePassCount >= obs.target {
                                woke.append(obs.continuation)
                                return true
                            }
                            return false
                        }
                        return woke
                    }
                    for obs in ready { obs.resume() }
                }
                let shouldMarkStuck: Bool = state.withLock { s in
                    guard !s.statCompleted else { return false }
                    s.deadlinePassed = true
                    return statTimeout != nil || s.cancelled
                }
                guard shouldMarkStuck else { return }
                markStuckAndFailWaiters()
                if statTimeout != nil {
                    resumeCaller(.timedOut)
                }
            }
            let cancelImmediately: Bool = state.withLock { s in
                if s.statCompleted { return true }
                s.timeoutTask = timeoutTask
                return false
            }
            if cancelImmediately {
                timeoutTask.cancel()
            }

            let isRegular = stat(url)
            let timerToCancel: Task<Void, Never>? = state.withLock { s in
                s.statCompleted = true
                let t = s.timeoutTask
                s.timeoutTask = nil
                return t
            }
            timerToCancel?.cancel()
            let observersToResume: [CheckedContinuation<Void, Never>] = slotPool.lock.withLock { ps in
                ps.running.remove(callID)
                ps.activeStuck.remove(callID)
                return Self.drainReadyCountObserversLocked(&ps)
            }
            for obs in observersToResume { obs.resume() }
            resumeCaller(isRegular ? .regularFile : .notRegularFile)
        }
        // If OperationQueue skips the execution block because the operation was cancelled while queued,
        // completionBlock still runs and guarantees queuedWaiters cleanup and continuation resumption.
        operation.completionBlock = {
            slotPool.lock.withLock { _ = $0.queuedWaiters.removeValue(forKey: callID) }
            resumeCaller(.notRegularFile)
        }

        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                let alreadyFinished: LocalStatOutcome? = state.withLock { s in
                    if s.callerFinished { return s.result }
                    s.continuation = continuation
                    return nil
                }
                if let alreadyFinished {
                    continuation.resume(returning: alreadyFinished)
                    return
                }
                if Task.isCancelled {
                    operation.cancel()
                    resumeCaller(.notRegularFile)
                    return
                }
                if statTimeout != nil {
                    let (fastFailed, observersToResume): (Bool, [CheckedContinuation<Void, Never>]) = slotPool.lock.withLock { ps in
                        if ps.activeStuck.count >= maxConcurrentLocalStats {
                            return (true, [])
                        }
                        ps.queuedWaiters[callID] = {
                            operation.cancel()
                            resumeCaller(.timedOut)
                        }
                        var ready: [CheckedContinuation<Void, Never>] = []
                        ps.queuedCountObservers.removeAll { obs in
                            if ps.queuedWaiters.count >= obs.target {
                                ready.append(obs.continuation)
                                return true
                            }
                            return false
                        }
                        return (false, ready)
                    }
                    for obs in observersToResume { obs.resume() }
                    if fastFailed {
                        resumeCaller(.timedOut)
                        return
                    }
                }
                slotPool.queue.addOperation(operation)
            }
        } onCancel: {
            operation.cancel()
            // Do NOT mark a running stat stuck immediately on cancel (a healthy disk scroll cancelling two
            // mid-flight stats must not fail live queued callers). Leave `timeoutTask` alive so the abandoned
            // stat enters `activeStuck` only if it outlives its execution deadline (or immediately if that
            // deadline already passed). When `statTimeout == nil` (drive browser outer deadline), wait for an
            // already-running thread to exit so abandoned-reader accounting stays accurate.
            let markStuckNow: Bool = state.withLock { s in
                s.cancelled = true
                return s.deadlinePassed && !s.statCompleted
            }
            let countReady: [CheckedContinuation<Void, Never>] = slotPool.lock.withLock { ps in
                _ = ps.queuedWaiters.removeValue(forKey: callID)
                return Self.drainReadyCountObserversLocked(&ps)
            }
            for obs in countReady { obs.resume() }
            if markStuckNow {
                markStuckAndFailWaiters()
            }
            if statTimeout != nil {
                resumeCaller(.notRegularFile)
            }
        }
    }

    /// Self-contained media container formats admitted for untrusted remote/drive-browser frame reads.
    /// Excludes playlist/indirect formats such as `hls`, `dash`, `concat`, `sdp` and `rtsp`.
    static let safeContainerFormatWhitelist = "matroska,webm,mov,mp4,m4a,3gp,3g2,mj2,avi,mpegts,mpeg,flv,asf,ogg"

    public static func choose(from url: URL, tools: EmbeddedCoverTools = .locate(), fractions: [Double] = positionFractions,
                              restrictFormats: Bool = false) async -> PosterFrameOutcome {
        await choose(from: url, tools: tools, fractions: fractions, pool: .posterWall,
                     statTimeout: defaultLocalStatTimeout, restrictFormats: restrictFormats)
    }

    static func choose(
        from url: URL,
        tools: EmbeddedCoverTools = .locate(),
        fractions: [Double] = positionFractions,
        pool: LocalStatPool,
        statTimeout: Duration? = defaultLocalStatTimeout,
        sleep: @escaping LocalStatSleep = { try await Task.sleep(for: $0) },
        stat: @escaping @Sendable (URL) -> Bool = {
            (try? $0.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true
        },
        restrictFormats: Bool = false
    ) async -> PosterFrameOutcome {
        switch await checkRegularLocalFile(url, pool: pool, statTimeout: statTimeout, sleep: sleep, stat: stat) {
        case .regularFile:
            break
        case .notRegularFile:
            return .none(reason: "not a local file", candidates: [])
        case .timedOut:
            return .none(reason: localStatTimedOutReason, candidates: [])
        }
        guard let ffprobe = tools.ffprobe, let ffmpeg = tools.ffmpeg else { return .none(reason: "ffmpeg tools unavailable", candidates: []) }
        guard let info = await probe(url, ffprobe: ffprobe, restrictFormats: restrictFormats) else { return .none(reason: "no video stream", candidates: []) }
        if info.isUnrenderable { return .none(reason: "dolby vision profile 5", candidates: []) }

        let positions: [Double]
        if info.duration > 0.5 { positions = fractions.map { ($0 * info.duration * 1000).rounded() / 1000 } }
        else { positions = fallbackSeconds }
        let handling: PosterFrameHandling = info.hdrTransfer.map { .toneMapped($0) } ?? .sdr

        var frames: [Int: RGBFrame] = [:]
        await withTaskGroup(of: (Int, RGBFrame?).self) { group in
            var next = 0, running = 0
            func launch() {
                let index = next
                next += 1
                running += 1
                group.addTask { (index, await readFrame(url, at: positions[index], info: info, ffmpeg: ffmpeg, restrictFormats: restrictFormats)) }
            }
            while next < positions.count, running < concurrentReads { launch() }
            while let (index, frame) = await group.next() {
                running -= 1
                if let frame { frames[index] = frame }
                if next < positions.count { launch() }
            }
        }

        return select(positions: positions, frames: frames, handling: handling)
    }

    static func select(positions: [Double], frames: [Int: RGBFrame], handling: PosterFrameHandling) -> PosterFrameOutcome {
        var candidates: [PosterFrameCandidate] = []
        var best: (index: Int, frame: RGBFrame, score: FrameScore)?
        for (index, position) in positions.enumerated() {
            guard let raw = frames[index] else { candidates.append(PosterFrameCandidate(position: position, score: nil)); continue }
            let frame = raw.croppingBlackBars()
            let score = PosterFrameScorer.score(frame)
            candidates.append(PosterFrameCandidate(position: position, score: score))
            guard score.isAcceptable, frame.width >= 64, frame.height >= 36 else { continue }
            if best == nil || score.value > best!.score.value { best = (index, frame, score) }
        }
        guard let best else {
            return .none(reason: frames.isEmpty ? "no frame could be read" : "every frame was black, white or flat", candidates: candidates)
        }
        return .chosen(PosterFrameChoice(frame: best.frame, position: positions[best.index], score: best.score, handling: handling, candidates: candidates))
    }

    // MARK: ffprobe

    static func localInputOptions(restrictFormats: Bool = false) -> [String] {
        if restrictFormats {
            return ["-protocol_whitelist", "file", "-format_whitelist", safeContainerFormatWhitelist]
        }
        return ["-protocol_whitelist", "file"]
    }

    static func localProbeArguments(input: String, restrictFormats: Bool = false) -> [String] {
        probeArguments(input: input, options: localInputOptions(restrictFormats: restrictFormats))
    }

    static func probe(_ url: URL, ffprobe: URL, restrictFormats: Bool = false) async -> PosterVideoInfo? {
        let arguments = localProbeArguments(input: url.path, restrictFormats: restrictFormats)
        guard let result = try? await BackendProcess.run(executable: ffprobe, arguments: arguments, timeout: 20, outputLimit: 256 * 1024),
              result.status == 0 else { return nil }
        return parseProbe(result.stdout)
    }

    static func probeArguments(input: String, options: [String] = [], logLevel: String = "error") -> [String] {
        ["-v", logLevel, "-select_streams", "v:0", "-print_format", "json",
                         "-show_entries", "stream=width,height,duration,color_transfer,color_primaries,color_space:stream_side_data=dv_profile:format=duration",
        ] + options + ["-i", input]
    }

    static func parseProbe(_ data: Data) -> PosterVideoInfo? {
        guard let root = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let stream = (root["streams"] as? [[String: Any]])?.first else { return nil }
        func number(_ value: Any?) -> Double? {
            if let n = value as? NSNumber { return n.doubleValue }
            if let s = value as? String { return Double(s) }
            return nil
        }
        var info = PosterVideoInfo()
        info.width = Int(number(stream["width"]) ?? 0)
        info.height = Int(number(stream["height"]) ?? 0)
        guard info.width > 0, info.height > 0 else { return nil }
        let format = root["format"] as? [String: Any]
        let duration = number(format?["duration"]) ?? number(stream["duration"]) ?? 0
        info.duration = duration.isFinite && duration > 0 ? duration : 0
        info.colorTransfer = (stream["color_transfer"] as? String) ?? ""
        info.colorPrimaries = (stream["color_primaries"] as? String) ?? ""
        info.colorSpace = (stream["color_space"] as? String) ?? ""
        for side in (stream["side_data_list"] as? [[String: Any]]) ?? [] {
            if let profile = number(side["dv_profile"]) { info.dolbyVisionProfile = Int(profile) }
        }
        return info
    }

    // MARK: Frames

    static func filter(for info: PosterVideoInfo) -> String {
        // Square pixels first (the display shape of anamorphic files), then at most 640 wide, then a matrix that
        // matches the tags; HD files with no tag are BT.709, which is not swscale's default.
        var scale = "scale='min(\(frameWidth),iw)':-2:flags=bicubic"
        let space = info.colorSpace.lowercased()
        if space.hasPrefix("bt2020") { scale += ":in_color_matrix=bt2020" }
        else if space.isEmpty || space == "unknown" || space == "reserved" { if info.height >= 720 { scale += ":in_color_matrix=bt709" } }
        return "scale=iw*sar:ih,setsar=1," + scale
    }

    static func localFrameArguments(input: String, seconds: Double, info: PosterVideoInfo, restrictFormats: Bool = false) -> [String] {
        frameArguments(input: input, seconds: seconds, info: info, options: localInputOptions(restrictFormats: restrictFormats))
    }

    static func readFrame(_ url: URL, at seconds: Double, info: PosterVideoInfo, ffmpeg: URL, restrictFormats: Bool = false) async -> RGBFrame? {
        let arguments = localFrameArguments(input: url.path, seconds: seconds, info: info, restrictFormats: restrictFormats)
        return await readFrame(arguments: arguments, info: info, ffmpeg: ffmpeg, timeout: frameTimeout)
    }

    static func frameArguments(input: String, seconds: Double, info: PosterVideoInfo, options: [String] = [], logLevel: String = "error") -> [String] {
        ["-hide_banner", "-loglevel", logLevel, "-nostdin", "-ss", String(format: "%.3f", seconds)] + options + ["-i", input,
         "-an", "-sn", "-dn", "-frames:v", "1", "-vf", filter(for: info),
         "-c:v", "ppm", "-pix_fmt", info.hdrTransfer == nil ? "rgb24" : "rgb48be", "-f", "image2pipe", "pipe:1"]
    }

    enum FrameReadResult: Sendable {
        case frame(RGBFrame)
        case timedOut
        case failed
    }

    static func readFrameDetailed(arguments: [String], info: PosterVideoInfo, ffmpeg: URL, timeout: TimeInterval) async -> FrameReadResult {
        let hdr = info.hdrTransfer
        let result: BackendProcess.Result
        do {
            result = try await BackendProcess.run(executable: ffmpeg, arguments: arguments, timeout: timeout, outputLimit: 8 * 1024 * 1024)
        } catch BackendProcess.Failure.timedOut {
            return .timedOut
        } catch {
            return .failed
        }
        guard result.status == 0, !result.stdout.isEmpty,
              let parsed = RGBFrame.parsePPM(result.stdout) else { return .failed }
        if let hdr {
            guard let wide = parsed.wide,
                  let mapped = PosterHDRConversion.toneMap(wide: wide, width: parsed.width, height: parsed.height, transfer: hdr) else {
                return .failed
            }
            return .frame(mapped)
        }
        guard let frame = parsed.frame else { return .failed }
        return .frame(frame)
    }

    static func readFrame(arguments: [String], info: PosterVideoInfo, ffmpeg: URL, timeout: TimeInterval) async -> RGBFrame? {
        if case .frame(let frame) = await readFrameDetailed(arguments: arguments, info: info, ffmpeg: ffmpeg, timeout: timeout) {
            return frame
        }
        return nil
    }
}
