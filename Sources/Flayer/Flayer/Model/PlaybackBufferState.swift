import Foundation
import Observation

/// Live progress while "buffer ahead, then play" is paused waiting for the forward target or full horizon.
public struct FlayerBufferAheadProgress: Equatable, Sendable {
    public let targetSeconds: Double
    public let bufferedSeconds: Double
    public let targetBytes: Int64?
    public let bufferedBytes: Int64?
    public let readBytesPerSecond: Double?
    public let estimatedRemainingSeconds: Double?
    /// True once read rate stays at 0 B/s without forward progress for at least 15 s.
    public let isReadStalled: Bool

    public init(targetSeconds: Double,
                bufferedSeconds: Double,
                targetBytes: Int64? = nil,
                bufferedBytes: Int64? = nil,
                readBytesPerSecond: Double? = nil,
                estimatedRemainingSeconds: Double? = nil,
                isReadStalled: Bool = false) {
        self.targetSeconds = targetSeconds
        self.bufferedSeconds = bufferedSeconds
        self.targetBytes = targetBytes
        self.bufferedBytes = bufferedBytes
        self.readBytesPerSecond = readBytesPerSecond
        self.estimatedRemainingSeconds = estimatedRemainingSeconds
        self.isReadStalled = isReadStalled
    }

    public var fraction: Double {
        guard targetSeconds.isFinite, targetSeconds > 0, bufferedSeconds.isFinite else { return 0 }
        return min(1, max(0, bufferedSeconds / targetSeconds))
    }
}

public enum FlayerBufferAheadState: Equatable, Sendable {
    case idle
    case buffering(FlayerBufferAheadProgress)
    case completed
    case cancelled
}

/// Non-contract observable buffer telemetry and "buffer ahead, then play" state for the current playback item.
/// Kept beside `FlayerSession` so views can display read speed, bitrate, forward bytes, and buffer-ahead progress
/// without modifying the frozen `FlayerContract.swift`.
@MainActor @Observable
public final class PlaybackBufferState {
    private struct RateSample {
        let time: TimeInterval
        /// nil marks the end of a stall: the time after it is not counted until the next stall begins.
        let bytesPerSecond: Double?
    }

    static let readRateAverageWindow: TimeInterval = 10
    nonisolated static let stalledZeroRateThreshold: TimeInterval = 15
    /// A stall must have lasted this long before the slow-read card is offered: the first moments of a seek or a restart
    /// of the connection read slowly on any link, and a stall that ends by itself within a second or two needs no card.
    static let offerObservationSeconds: TimeInterval = 2
    /// The stalled time of the last this many seconds counts towards `offerObservationSeconds`: a link at 0.8x of the bitrate stalls for a second
    /// or so, many times over, and each of those stalls ends by itself before one of them has lasted two seconds.
    static let offerHistorySeconds: TimeInterval = 20
    /// The upstream speed of the byte-cache progress stream is published only when something changes; one that is older than this is not
    /// a current reading (the link may have stopped delivering).
    static let upstreamFreshSeconds: TimeInterval = 2
    /// An average bitrate below this (file size over duration) is not a media bitrate: a manifest's size says nothing about the stream.
    static let minimumPlausibleBitrate: Double = 64_000

    public private(set) var generation: UInt64?
    /// Forward bytes currently inside mpv's demuxer cache (`demuxer-cache-state/fw-bytes`).
    public private(set) var forwardBufferedBytes: Int64?
    /// Additional bytes held ahead of mpv's read cursor by Flayer's persistent byte cache.
    public private(set) var byteCacheAheadBytes: Int64?
    /// Forward buffered duration reported by mpv (`demuxer-cache-duration`).
    public private(set) var cacheSeconds: Double?
    /// Raw stream input rate reported by mpv (`demuxer-cache-state/raw-input-rate`).
    public private(set) var rawInputBytesPerSecond: Double?
    /// Upstream read rate reported by the byte-cache fetcher when active.
    public private(set) var upstreamReadBytesPerSecond: Double?
    /// mpv's own forward budget (`demuxer-max-bytes`, `cache-secs`), read from the player: the most that "buffer ahead, then play" can hold on a
    /// route where Flayer's byte cache does not extend the buffer.
    public private(set) var forwardBudgetBytes: Int64?
    public private(set) var forwardBudgetSeconds: Double?
    /// Active read rate in bytes per second for display (upstream fetcher when active, else mpv input/cache speed).
    public private(set) var readBytesPerSecond: Double?
    /// Time-weighted average of `readBytesPerSecond` over the last 10 seconds, taken only while the player is stalled for the
    /// cache: while mpv's buffer is full or the fetcher is paced, the read rate is the playback rate and says nothing about the link.
    /// The samples start over when a stall begins and when the user seeks.
    public private(set) var recentAverageReadBytesPerSecond: Double?
    /// Known file size in bytes (from drive version, cache identity, local file, or mpv `file-size`).
    public private(set) var fileSizeBytes: Int64?
    /// Known duration in seconds (from library or mpv `duration`).
    public private(set) var durationSeconds: Double?
    /// Estimated total media bitrate in bits per second (`fileSize ÷ duration`, else realtime `video + audio`).
    public private(set) var estimatedBitrateBitsPerSecond: Double?
    /// True when `estimatedBitrateBitsPerSecond` fell back to realtime decoder bitrates instead of `fileSize ÷ duration`.
    public private(set) var isBitrateFromRealtimeStreams = false
    /// True while the player is currently paused-for-cache buffering.
    public private(set) var isBuffering = false
    /// True once the current stall has lasted `offerObservationSeconds`.
    public private(set) var hasObservedStall = false
    /// True while the item is a live stream (no duration): it never gets the cache-first offer, which would pause it behind the live edge.
    public private(set) var isLiveStream = false
    /// True when the current item routes through Flayer's byte cache.
    public private(set) var usesRemoteCache = false
    /// True when the current item's byte cache route is persistent (history recording on).
    public private(set) var isPersistentCache = false
    /// State of the "buffer ahead, then play" workflow.
    public private(set) var bufferAheadState: FlayerBufferAheadState = .idle
    /// True once the user chose 继续等 on the slow-read card: it does not come back for this item until a seek re-arms it.
    public private(set) var isSlowOfferDismissed = false
    /// Called once when a "buffer ahead, then play" wait reaches its target (the session shows the OSD).
    @ObservationIgnored var onBufferAheadCompleted: (@MainActor () -> Void)?

    private var clock: () -> TimeInterval
    private var rateSamples: [RateSample] = []
    private var lastCacheSpeed: Double?
    private var lastRealtimeBitrate: Double?
    private var lastCacheEOF = false
    private var stallStart: TimeInterval?
    private var completedStalls: [(start: TimeInterval, end: TimeInterval)] = []
    private var upstreamUpdatedAt: TimeInterval?
    /// True when the source is an HLS or DASH manifest: mpv's `file-size` is then the size of the playlist, not of the media.
    private var ignoresReportedFileSize = false

    public init(clock: @escaping () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }) {
        self.clock = clock
    }

    public var totalForwardBufferedBytes: Int64? {
        switch (forwardBufferedBytes, byteCacheAheadBytes) {
        case let (mpv?, cache?):
            return mpv > Int64.max - cache ? Int64.max : mpv + cache
        case let (mpv?, nil):
            return mpv
        case let (nil, cache?):
            return cache
        case (nil, nil):
            return nil
        }
    }

    public var estimatedBytesPerSecond: Double? {
        guard let bitrate = estimatedBitrateBitsPerSecond, bitrate.isFinite, bitrate > 0 else { return nil }
        return bitrate / 8.0
    }

    /// Total forward buffered media time in seconds (mpv demuxer + extra byte-cache lead when bitrate is known).
    public var totalBufferedSeconds: Double? {
        let mpvSeconds = cacheSeconds
        if let ahead = byteCacheAheadBytes, ahead > 0, let mediaRate = estimatedBytesPerSecond, mediaRate > 0 {
            let extra = Double(ahead) / mediaRate
            return (mpvSeconds ?? 0) + extra
        }
        return mpvSeconds
    }

    /// True while the forward buffer is at its budget (mpv's own, or the byte cache's horizon): the read rate is then the playback rate (mpv tops
    /// up a nearly full buffer, the fetcher is held at its horizon) and says nothing about the link.
    public var isForwardBufferFull: Bool {
        if let budget = forwardBudgetBytes, let held = forwardBufferedBytes, Double(held) >= Double(budget) * 0.9 { return true }
        if let budget = forwardBudgetSeconds, let held = cacheSeconds, held >= budget - 1 { return true }
        if usesRemoteCache, isPersistentCache, let ahead = byteCacheAheadBytes,
           let bitrate = estimatedBitrateBitsPerSecond,
           let horizon = RemotePlaybackReadAhead(bitrateBitsPerSecond: bitrate)?.targetBytes, horizon > 0,
           Double(ahead) >= Double(horizon) * 0.9 { return true }
        return false
    }

    /// True when both read rate and media bitrate are known and reading is slower than playback demand.
    public var isReadBelowBitrate: Bool {
        guard let mediaRate = estimatedBytesPerSecond, mediaRate > 0,
              let readRate = recentAverageReadBytesPerSecond ?? readBytesPerSecond,
              readRate.isFinite, readRate >= 0 else { return false }
        return readRate < mediaRate
    }

    /// True when the player has been stalled for a moment, the read average of that stall is strictly below the file bitrate
    /// (UI spec 3.2) and the item is a file of known length (never a live stream).
    public var shouldOfferBufferAhead: Bool {
        guard isBuffering, hasObservedStall, !isLiveStream, durationSeconds != nil,
              let mediaRate = estimatedBytesPerSecond, mediaRate > 0,
              let avgRead = recentAverageReadBytesPerSecond, avgRead.isFinite else { return false }
        return avgRead < mediaRate
    }

    public var bufferAheadProgress: FlayerBufferAheadProgress? {
        if case .buffering(let progress) = bufferAheadState { return progress }
        return nil
    }

    public var isBufferingAhead: Bool {
        if case .buffering = bufferAheadState { return true }
        return false
    }

    public var cacheReachedEOF: Bool { lastCacheEOF }

    /// What "buffer ahead, then play" can really hold of the `requested` seconds. On a route through the persistent byte cache the fetcher's
    /// horizon extends the buffer (up to its byte limit); everywhere else the wait ends when mpv's own budget is full, so a target above that
    /// budget (192 MiB or 120 s on a small machine) would be shown and never reached.
    public func achievableBufferAheadSeconds(requested: Double) -> Double {
        guard requested.isFinite, requested > 0 else { return requested }
        var achievable = requested
        let rate = estimatedBytesPerSecond
        if usesRemoteCache, isPersistentCache {
            if let rate, rate > 0 {
                achievable = min(achievable, Double(RemotePlaybackReadAhead.bufferAheadMaximumBytes) / rate)
            }
            return achievable
        }
        if let seconds = forwardBudgetSeconds, seconds.isFinite, seconds > 0 { achievable = min(achievable, seconds) }
        if let bytes = forwardBudgetBytes, bytes > 0, let rate, rate > 0 { achievable = min(achievable, Double(bytes) / rate) }
        return achievable
    }

    func setForwardBudget(bytes: Int64?, seconds: Double?) {
        let cleanBytes = bytes.flatMap { $0 > 0 ? $0 : nil }
        let cleanSeconds = seconds.flatMap { $0.isFinite && $0 > 0 ? $0 : nil }
        if forwardBudgetBytes != cleanBytes { forwardBudgetBytes = cleanBytes }
        if forwardBudgetSeconds != cleanSeconds { forwardBudgetSeconds = cleanSeconds }
    }

    func setPersistentCache(_ persistent: Bool) {
        let effective = usesRemoteCache && persistent
        if isPersistentCache != effective { isPersistentCache = effective }
    }

    nonisolated static func targetByteCount(rate: Double?, seconds: Double) -> Int64? {
        guard let rate, rate.isFinite, rate > 0, seconds.isFinite, seconds > 0 else { return nil }
        let bytes = (rate * seconds).rounded(.up)
        return bytes < Double(Int64.max) ? Int64(bytes) : Int64.max
    }

    /// Estimates seconds needed to buffer up to `targetSeconds` ahead at the current/recent read speed.
    public func estimatedWaitSeconds(forTargetSeconds targetSeconds: Double) -> Double? {
        guard targetSeconds.isFinite, targetSeconds > 0,
              let mediaRate = estimatedBytesPerSecond, mediaRate > 0 else { return nil }
        let readRate = recentAverageReadBytesPerSecond ?? readBytesPerSecond
        guard let readRate, readRate.isFinite, readRate > 0 else { return nil }
        let targetBytes = mediaRate * targetSeconds
        let currentBytes: Double
        if let total = totalForwardBufferedBytes {
            currentBytes = Double(total)
        } else if let secs = totalBufferedSeconds {
            currentBytes = secs * mediaRate
        } else {
            currentBytes = 0
        }
        return max(0, (targetBytes - currentBytes) / readRate)
    }

    func reset() {
        generation = nil
        forwardBufferedBytes = nil
        byteCacheAheadBytes = nil
        cacheSeconds = nil
        rawInputBytesPerSecond = nil
        upstreamReadBytesPerSecond = nil
        readBytesPerSecond = nil
        recentAverageReadBytesPerSecond = nil
        fileSizeBytes = nil
        durationSeconds = nil
        estimatedBitrateBitsPerSecond = nil
        isBitrateFromRealtimeStreams = false
        isBuffering = false
        hasObservedStall = false
        isLiveStream = false
        stallStart = nil
        completedStalls.removeAll()
        upstreamUpdatedAt = nil
        ignoresReportedFileSize = false
        forwardBudgetBytes = nil
        forwardBudgetSeconds = nil
        usesRemoteCache = false
        isPersistentCache = false
        bufferAheadState = .idle
        isSlowOfferDismissed = false
        rateSamples.removeAll()
        lastCacheSpeed = nil
        lastRealtimeBitrate = nil
        lastCacheEOF = false
    }

    func begin(generation: UInt64, fileSizeBytes: Int64?, durationSeconds: Double?,
               usesRemoteCache: Bool, isPersistentCache: Bool, isManifest: Bool = false) {
        reset()
        self.generation = generation
        ignoresReportedFileSize = isManifest
        self.fileSizeBytes = isManifest ? nil : fileSizeBytes.flatMap { $0 > 0 ? $0 : nil }
        self.durationSeconds = durationSeconds.flatMap { $0.isFinite && $0 > 0 ? $0 : nil }
        self.usesRemoteCache = usesRemoteCache
        self.isPersistentCache = usesRemoteCache && isPersistentCache
        recomputeBitrate()
    }

    func updateMPV(generation: UInt64,
                   forwardBytes: Int64?,
                   cacheSeconds: Double?,
                   rawInputBytesPerSecond: Double?,
                   cacheSpeedBytesPerSecond: Double?,
                   fileSizeBytes: Int64?,
                   durationSeconds: Double?,
                   videoBitrate: Double?,
                   audioBitrate: Double?,
                   isBuffering: Bool,
                   cacheEOF: Bool) {
        if self.generation == nil { self.generation = generation }
        guard self.generation == generation else { return }
        if self.forwardBufferedBytes != forwardBytes { self.forwardBufferedBytes = forwardBytes }
        let cleanCacheSeconds = cacheSeconds.flatMap { $0.isFinite && $0 >= 0 ? $0 : nil }
        if self.cacheSeconds != cleanCacheSeconds { self.cacheSeconds = cleanCacheSeconds }
        let cleanRaw = rawInputBytesPerSecond.flatMap { $0.isFinite && $0 >= 0 ? $0 : nil }
        if self.rawInputBytesPerSecond != cleanRaw { self.rawInputBytesPerSecond = cleanRaw }
        self.lastCacheSpeed = cacheSpeedBytesPerSecond.flatMap { $0.isFinite && $0 >= 0 ? $0 : nil }
        if !ignoresReportedFileSize, let fileSizeBytes, fileSizeBytes > 0, self.fileSizeBytes != fileSizeBytes {
            self.fileSizeBytes = fileSizeBytes
        }
        if let durationSeconds, durationSeconds.isFinite, durationSeconds > 0, self.durationSeconds != durationSeconds {
            self.durationSeconds = durationSeconds
        }
        let realtimeSum = (videoBitrate.flatMap { $0.isFinite && $0 > 0 ? $0 : nil } ?? 0)
            + (audioBitrate.flatMap { $0.isFinite && $0 > 0 ? $0 : nil } ?? 0)
        self.lastRealtimeBitrate = realtimeSum > 0 ? realtimeSum : nil
        if self.isBuffering != isBuffering {
            self.isBuffering = isBuffering
            // Only what is read during a stall is sampled (what was read while the cache was full is not the speed of the link); the samples
            // and the stalled time of the stalls before this one stay, so short stalls that repeat add up.
            let now = clock()
            if isBuffering {
                stallStart = now
            } else {
                endStall(at: now)
            }
        }
        self.lastCacheEOF = cacheEOF
        recomputeBitrate()
        recomputeReadRate(recordSample: isBuffering)
    }

    /// Whether the item is a live stream, which never gets the offer (set from every engine snapshot).
    func setLiveStream(_ live: Bool) {
        if isLiveStream != live { isLiveStream = live }
    }

    func updateRemoteCache(generation: UInt64, upstreamBytesPerSecond: Double, leadBytes: Int64? = nil) {
        guard self.generation == generation else { return }
        let cleanSpeed = upstreamBytesPerSecond.isFinite && upstreamBytesPerSecond >= 0 ? upstreamBytesPerSecond : 0
        if self.upstreamReadBytesPerSecond != cleanSpeed { self.upstreamReadBytesPerSecond = cleanSpeed }
        upstreamUpdatedAt = clock()
        if let leadBytes {
            let clamped = max(0, leadBytes)
            if self.byteCacheAheadBytes != clamped { self.byteCacheAheadBytes = clamped }
        }
        recomputeReadRate(recordSample: cleanSpeed > 0 && isBuffering)
    }

    func updateByteCacheAhead(generation: UInt64, leadBytes: Int64?) {
        guard self.generation == generation else { return }
        let clamped = leadBytes.map { max(0, $0) }
        if self.byteCacheAheadBytes != clamped { self.byteCacheAheadBytes = clamped }
    }

    func setBufferAheadState(_ state: FlayerBufferAheadState) {
        guard bufferAheadState != state else { return }
        bufferAheadState = state
        if state == .completed { onBufferAheadCompleted?() }
    }

    /// 继续等: the slow-read card is closed for the rest of this item (until `rearmSlowOffer`).
    func dismissSlowOffer() {
        if !isSlowOfferDismissed { isSlowOfferDismissed = true }
    }

    /// The user moved the playback position: the slow-read card may be offered again, and what was read before the move
    /// says nothing about the stall that may follow it.
    func noteSeek() {
        if isSlowOfferDismissed { isSlowOfferDismissed = false }
        restartStallObservation()
    }

    private func restartStallObservation() {
        rateSamples.removeAll()
        completedStalls.removeAll()
        if recentAverageReadBytesPerSecond != nil { recentAverageReadBytesPerSecond = nil }
        stallStart = isBuffering ? clock() : nil
        if hasObservedStall { hasObservedStall = false }
    }

    /// The stall that began at `stallStart` is over: its time is kept for the offer, and the rate samples get a marker so that the time
    /// until the next stall is not weighed with the last speed of this one.
    private func endStall(at now: TimeInterval) {
        if let start = stallStart { completedStalls.append((start, now)) }
        stallStart = nil
        rateSamples.append(RateSample(time: now, bytesPerSecond: nil))
        let cutoff = now - Self.offerHistorySeconds
        completedStalls.removeAll { $0.end < cutoff }
    }

    /// Seconds spent stalled in the last `offerHistorySeconds`, the stall that is running included.
    private func stalledSeconds(now: TimeInterval) -> TimeInterval {
        let cutoff = now - Self.offerHistorySeconds
        var total = completedStalls.reduce(0.0) { $0 + max(0, $1.end - max($1.start, cutoff)) }
        if let start = stallStart { total += max(0, now - max(start, cutoff)) }
        return total
    }

    /// Replaces the clock (the render surfaces and tests seed a stall that has lasted a while).
    func useClock(_ clock: @escaping () -> TimeInterval) { self.clock = clock }

    private func recomputeBitrate() {
        if let fromFile = MPVNetworkCachePolicy.estimatedBitrateBitsPerSecond(fileBytes: fileSizeBytes,
                                                                              durationSeconds: durationSeconds),
           fromFile >= Self.minimumPlausibleBitrate {
            if estimatedBitrateBitsPerSecond != fromFile { estimatedBitrateBitsPerSecond = fromFile }
            if isBitrateFromRealtimeStreams { isBitrateFromRealtimeStreams = false }
        } else if let realtime = lastRealtimeBitrate {
            if estimatedBitrateBitsPerSecond != realtime { estimatedBitrateBitsPerSecond = realtime }
            if !isBitrateFromRealtimeStreams { isBitrateFromRealtimeStreams = true }
        } else {
            if estimatedBitrateBitsPerSecond != nil { estimatedBitrateBitsPerSecond = nil }
            if isBitrateFromRealtimeStreams { isBitrateFromRealtimeStreams = false }
        }
    }

    private func recomputeReadRate(recordSample: Bool) {
        let now = clock()
        // The upstream speed is published only when something changes: when the link stops delivering nothing arrives, and the last speed
        // would stay for ever. One that is not fresh is not a reading.
        let freshUpstream: Double? = upstreamUpdatedAt.flatMap { now - $0 <= Self.upstreamFreshSeconds ? upstreamReadBytesPerSecond : nil }
        let chosen: Double?
        if usesRemoteCache, let upstream = freshUpstream, upstream > 0 {
            chosen = upstream
        } else if let raw = rawInputBytesPerSecond {
            chosen = raw
        } else if let cacheSpeed = lastCacheSpeed {
            chosen = cacheSpeed
        } else {
            chosen = freshUpstream
        }
        if readBytesPerSecond != chosen { readBytesPerSecond = chosen }
        if recordSample, let rate = chosen, rate.isFinite, rate >= 0 {
            rateSamples.append(RateSample(time: now, bytesPerSecond: rate))
        }
        let average = timeWeightedAverage(now: now)
        if recentAverageReadBytesPerSecond != average { recentAverageReadBytesPerSecond = average }
        let observed = isBuffering && stalledSeconds(now: now) >= Self.offerObservationSeconds
        if hasObservedStall != observed { hasObservedStall = observed }
    }

    /// Each sample counts for the time until the next one (the newest, which has not lasted yet, only when it stands alone), over the last
    /// `readRateAverageWindow` seconds; nil when nothing was sampled in that time.
    private func timeWeightedAverage(now: TimeInterval) -> Double? {
        let cutoff = now - Self.readRateAverageWindow
        while rateSamples.count > 1, rateSamples[1].time <= cutoff { rateSamples.removeFirst() }
        if let last = rateSamples.last, last.time < cutoff { rateSamples.removeAll() }
        guard !rateSamples.isEmpty else { return nil }
        var weighted = 0.0, total = 0.0
        for index in rateSamples.indices.dropLast() {
            guard let rate = rateSamples[index].bytesPerSecond else { continue }
            let start = max(rateSamples[index].time, cutoff)
            let duration = max(0, rateSamples[index + 1].time - start)
            weighted += rate * duration
            total += duration
        }
        if total > 0 { return weighted / total }
        let rates = rateSamples.compactMap(\.bytesPerSecond)
        return rates.isEmpty ? nil : rates.reduce(0.0, +) / Double(rates.count)
    }
}

/// What the "buffer ahead, then play" wait measures itself while it runs: how fast the bytes ahead of the player grow, and since when they do not.
/// The numbers of the upstream fetcher are published only while the proxy serves bytes to mpv, so with mpv paused they would stay at their last
/// value; the growth of the buffered bytes is the one measure that is the same on every route.
struct BufferAheadMeter {
    static let window: TimeInterval = 5
    static let minimumSpan: TimeInterval = 1

    private var samples: [(time: TimeInterval, bytes: Int64)] = []
    private var highest: Int64 = -1
    private var lastGrowth: TimeInterval?

    /// Notes the bytes buffered ahead at `now`.
    mutating func record(now: TimeInterval, totalBytes: Int64) {
        if totalBytes > highest {
            highest = totalBytes
            lastGrowth = now
        } else if lastGrowth == nil {
            lastGrowth = now
        }
        samples.append((now, totalBytes))
        let cutoff = now - Self.window
        while samples.count > 2, samples[1].time <= cutoff { samples.removeFirst() }
    }

    /// Bytes per second over the last few seconds; nil until there is a second of history.
    var bytesPerSecond: Double? {
        guard let first = samples.first, let last = samples.last, last.time - first.time >= Self.minimumSpan else { return nil }
        return Double(max(0, last.bytes - first.bytes)) / (last.time - first.time)
    }

    /// True once the buffered bytes have not grown for the stalled threshold (15 s).
    func isStalled(now: TimeInterval) -> Bool {
        lastGrowth.map { now - $0 >= PlaybackBufferState.stalledZeroRateThreshold } ?? false
    }

    /// Whether the buffered bytes have been flat for `seconds`.
    func hasBeenFlat(for seconds: TimeInterval, now: TimeInterval) -> Bool {
        lastGrowth.map { now - $0 >= seconds } ?? false
    }
}

// MARK: - Buffer ahead, then play

extension PlaybackCoordinator {
    /// True when the current item has both an active persistent byte-cache fetcher and history recording on,
    /// matching the exact condition under which `runBufferAhead` widens the disk horizon.
    var canExtendBufferAheadOnDisk: Bool {
        remoteCacheHistoryRecording && configuration.persistHistory
            && remoteCacheFetcherGeneration == generation && remoteCacheFetcher != nil
            && remoteCacheRoute?.persistent == true
    }

    /// Pauses playback, waits until `targetSeconds` of media are buffered ahead (across mpv's demuxer
    /// and the persistent byte cache) or the available cache horizon is full, then resumes playback.
    /// Returns true if playback resumed after reaching the target/horizon; false if cancelled or inapplicable.
    @discardableResult
    public func bufferAheadThenPlay(targetSeconds: Double) -> Task<Bool, Never> {
        // A second request replaces the wait that is running and keeps what the first one noted: whether playback is to continue afterwards.
        let continuing = bufferAheadTask != nil || bufferStatus.isBufferingAhead
        let wasPlaying = continuing ? bufferAheadResumesPlayback : userWantsPlayback
        let previousTask = bufferAheadTask
        let restoreTask = cancelBufferAhead(resetToIdle: true)
        guard targetSeconds.isFinite, targetSeconds > 0,
              originalSource != nil, !isLiveTransport,
              model.phase != .idle, model.phase != .ended else {
            return Task { false }
        }
        if case .failed = model.phase { return Task { false } }

        // The wait is marked and the player paused before anything is awaited: from this moment Space is 现在就播, an explicit pause
        // ends the wait, and the fetcher's horizon is not reset by the next engine snapshot while it is widened.
        bufferAheadResumesPlayback = wasPlaying
        bufferStatus.setPersistentCache(canExtendBufferAheadOnDisk)
        let mediaRate = bufferStatus.estimatedBytesPerSecond
        // The target shown (and waited for) is what the route can hold; the player's own budget is read again once the wait runs.
        let reachableSeconds = bufferStatus.achievableBufferAheadSeconds(requested: targetSeconds)
        bufferStatus.setBufferAheadState(.buffering(FlayerBufferAheadProgress(
            targetSeconds: reachableSeconds,
            bufferedSeconds: bufferStatus.totalBufferedSeconds ?? 0,
            targetBytes: PlaybackBufferState.targetByteCount(rate: mediaRate, seconds: reachableSeconds),
            bufferedBytes: bufferStatus.totalForwardBufferedBytes)))
        pauseTransport()

        let token = generation, waitID = UUID()
        bufferAheadRequestID = waitID
        let task = Task<Bool, Never> { @MainActor [weak self] in
            guard let self else { return false }
            return await self.runBufferAhead(requestedSeconds: targetSeconds, token: token, waitID: waitID,
                                             awaitingPrevious: previousTask, awaitingRestore: restoreTask)
        }
        bufferAheadTask = task
        return task
    }

    /// Cancels an active "buffer ahead, then play" wait and immediately resumes playback ("现在就播").
    public func playNowFromBufferAhead() {
        cancelBufferAhead(resetToIdle: true)
        play()
    }

    /// Cancels an active "buffer ahead, then play" wait ("取消"): playback goes on as it was before the wait, which paused it.
    public func cancelBufferAhead() {
        endBufferAheadRestoringPlayback()
    }

    /// Ends the wait and, when playback was running before it, resumes it (the wait paused the player, not the user).
    func endBufferAheadRestoringPlayback() {
        guard bufferStatus.isBufferingAhead else { return }
        let resume = bufferAheadResumesPlayback
        cancelBufferAhead(resetToIdle: false)
        if resume { play() }
    }

    @discardableResult
    func cancelBufferAhead(resetToIdle: Bool) -> Task<Void, Never>? {
        bufferAheadRequestID = nil
        guard let existing = bufferAheadTask else {
            if bufferStatus.isBufferingAhead {
                // The state was marked, but no task exists (the request was refused after it): nothing runs, nothing to restore.
                bufferStatus.setBufferAheadState(resetToIdle ? .idle : .cancelled)
            } else if resetToIdle && bufferStatus.bufferAheadState != .idle {
                bufferStatus.setBufferAheadState(.idle)
            }
            return nil
        }
        bufferAheadTask = nil
        existing.cancel()
        let restoreTask = restoreFetcherReadAheadAfterBufferAhead()
        bufferStatus.setBufferAheadState(resetToIdle ? .idle : .cancelled)
        return restoreTask
    }

    /// Reads mpv's own forward budget for the offer's estimate (what the wait can reach on a route without the persistent byte cache).
    func probeForwardBudget(isBuffering: Bool) {
        guard model.engine == .mpv, let core = mpv else { return }
        if let probe = forwardBudgetProbe, probe.generation == generation {
            guard probe.buffering != isBuffering else { return }
            if !isBuffering { forwardBudgetProbe = (generation, false); return }
        }
        forwardBudgetProbe = (generation, isBuffering)
        let token = generation
        Task { @MainActor [weak self] in
            let bytes = (try? await core.propertyDouble("options/demuxer-max-bytes")).flatMap {
                $0.isFinite && $0 > 0 && $0 < Double(Int64.max) ? Int64($0.rounded()) : nil
            }
            let seconds = (try? await core.propertyDouble("options/cache-secs")).flatMap { $0.isFinite && $0 > 0 ? $0 : nil }
            guard let self, self.generation == token else { return }
            self.bufferStatus.setForwardBudget(bytes: bytes, seconds: seconds)
        }
    }

    @discardableResult
    func enqueueReadAhead(_ next: RemotePlaybackReadAhead?, for fetcher: RemoteRangeFetcher) -> Task<Void, Never> {
        let previous = remoteReadAheadControlTask
        let update = Task {
            await previous?.value
            await fetcher.setReadAhead(next)
        }
        remoteReadAheadControlTask = update
        return update
    }

    func syncRemoteCacheReadAheadForCurrentItem() {
        guard !bufferStatus.isBufferingAhead, bufferAheadRestore == nil,
              remoteCacheHistoryRecording, configuration.persistHistory,
              remoteCacheFetcherGeneration == generation,
              let fetcher = remoteCacheFetcher,
              let route = remoteCacheRoute, route.persistent,
              let bitrate = bufferStatus.estimatedBitrateBitsPerSecond,
              let next = RemotePlaybackReadAhead(bitrateBitsPerSecond: bitrate) else { return }
        guard next.needsAutomaticUpdate(after: lastAppliedReadAhead, approximate: bufferStatus.isBitrateFromRealtimeStreams) else { return }
        lastAppliedReadAhead = next
        enqueueReadAhead(next, for: fetcher)
    }

    @discardableResult
    private func restoreFetcherReadAheadAfterBufferAhead(for waitID: UUID? = nil) -> Task<Void, Never>? {
        guard let restore = bufferAheadRestore else { return nil }
        if let waitID, restore.waitID != waitID { return nil }
        bufferAheadRestore = nil
        let fetcher = restore.fetcher
        // With history recording off (it may have been turned off while the wait ran) the fetcher keeps no horizon at all.
        let previous = (remoteCacheHistoryRecording && configuration.persistHistory) ? restore.previous : nil
        if remoteCacheFetcher === fetcher {
            lastAppliedReadAhead = previous
        }
        return enqueueReadAhead(previous, for: fetcher)
    }

    private func runBufferAhead(requestedSeconds: Double, token: UInt64, waitID: UUID,
                                awaitingPrevious previousTask: Task<Bool, Never>? = nil,
                                awaitingRestore restoreTask: Task<Void, Never>? = nil) async -> Bool {
        func isCurrent() -> Bool { !Task.isCancelled && generation == token && bufferAheadRequestID == waitID }
        // Settle even when the caller cancels the returned Task before it first runs. Only the
        // owner can clear the visible wait or its handle, never a previous item or a replacement.
        defer {
            restoreFetcherReadAheadAfterBufferAhead(for: waitID)
            if bufferAheadRequestID == waitID {
                bufferAheadRequestID = nil
                bufferAheadTask = nil
                if bufferStatus.isBufferingAhead { bufferStatus.setBufferAheadState(.cancelled) }
            }
        }
        if let previousTask { _ = await previousTask.value }
        if let restoreTask { await restoreTask.value }
        guard isCurrent() else { return false }

        // Expand the persistent byte-cache horizon when needed so multi-minute buffer-ahead
        // targets can fill onto disk beyond mpv's in-memory demuxer budget.
        let activeFetcher: RemoteRangeFetcher? = (remoteCacheFetcherGeneration == token && remoteCacheRoute?.persistent == true)
            ? remoteCacheFetcher : nil
        if let fetcher = activeFetcher, remoteCacheHistoryRecording, configuration.persistHistory,
           let bitrate = bufferStatus.estimatedBitrateBitsPerSecond {
            let neededSeconds = max(RemotePlaybackReadAhead.defaultTargetSeconds, requestedSeconds)
            if let expanded = RemotePlaybackReadAhead(bitrateBitsPerSecond: bitrate,
                                                      targetSeconds: neededSeconds,
                                                      maximumBytes: RemotePlaybackReadAhead.bufferAheadMaximumBytes) {
                let previous = lastAppliedReadAhead ?? RemotePlaybackReadAhead(bitrateBitsPerSecond: bitrate)
                bufferAheadRestore = (waitID, fetcher, previous)
                lastAppliedReadAhead = expanded
                await enqueueReadAhead(expanded, for: fetcher).value
                guard isCurrent(), bufferAheadRestore?.waitID == waitID else { return false }
            }
        }

        let mpvMaxBytes: Int64? = await {
            guard model.engine == .mpv, let core = mpv else { return nil }
            return (try? await core.propertyDouble("options/demuxer-max-bytes")).flatMap {
                $0.isFinite && $0 > 0 && $0 < Double(Int64.max) ? Int64($0.rounded()) : nil
            }
        }()
        let mpvCacheSecs: Double? = await {
            guard model.engine == .mpv, let core = mpv else { return nil }
            return (try? await core.propertyDouble("options/cache-secs")).flatMap {
                $0.isFinite && $0 > 0 ? $0 : nil
            }
        }()
        guard !Task.isCancelled, generation == token else { return false }

        bufferStatus.setForwardBudget(bytes: mpvMaxBytes, seconds: mpvCacheSecs)
        bufferStatus.setPersistentCache(canExtendBufferAheadOnDisk)

        var meter = BufferAheadMeter()

        while !Task.isCancelled && generation == token {
            let now = playbackClock()
            // The permission may change after the sheet was opened. A revoked disk horizon cannot
            // advertise a target greater than the current device's in-memory budget.
            let targetSeconds = bufferStatus.achievableBufferAheadSeconds(requested: requestedSeconds)
            var fetcherStatus: RemoteReadAheadStatus?
            if let fetcher = activeFetcher {
                fetcherStatus = await fetcher.readAheadStatus()
                guard !Task.isCancelled && generation == token else { return false }
                if fetcherStatus?.failed == true {
                    await restoreFetcherReadAheadAfterBufferAhead(for: waitID)?.value
                    return false
                }
                bufferStatus.updateByteCacheAhead(generation: token, leadBytes: fetcherStatus?.leadBytes)
            }
            if model.engine == .mpv, let core = mpv {
                let snap = await core.playbackSnapshot()
                guard !Task.isCancelled && generation == token else { return false }
                applyMPV(snap)
                if snap.state == .failed || snap.state == .ended || snap.state == .closed {
                    await restoreFetcherReadAheadAfterBufferAhead(for: waitID)?.value
                    return false
                }
            }

            let mpvSeconds = bufferStatus.cacheSeconds ?? 0
            let mpvBytes = bufferStatus.forwardBufferedBytes ?? 0
            let cacheExtraBytes = fetcherStatus?.leadBytes ?? 0
            let totalBytes = mpvBytes > Int64.max - cacheExtraBytes ? Int64.max : mpvBytes + cacheExtraBytes
            let mediaRate = bufferStatus.estimatedBytesPerSecond
            let extraSeconds = mediaRate.map { $0 > 0 ? Double(cacheExtraBytes) / $0 : 0 } ?? 0
            let bufferedSeconds = mpvSeconds + extraSeconds
            // The rate is the growth of what is buffered, measured here: with mpv paused the figures of the proxy and of mpv's own input
            // rate describe what was last served to mpv, not what the link delivers now. Without a byte cache mpv's own rate stands in
            // for the first second.
            meter.record(now: now, totalBytes: totalBytes)
            let readRate: Double? = meter.bytesPerSecond ?? (activeFetcher == nil ? bufferStatus.readBytesPerSecond : nil)
            let targetBytes = PlaybackBufferState.targetByteCount(rate: mediaRate, seconds: targetSeconds)
            let stalledAtZero = meter.isStalled(now: now)
            let remainingSeconds: Double? = {
                if bufferedSeconds >= targetSeconds { return 0 }
                guard let readRate, readRate > 0 else { return nil }
                if let targetBytes {
                    return max(0, Double(targetBytes - totalBytes) / readRate)
                }
                return nil
            }()

            let progress = FlayerBufferAheadProgress(
                targetSeconds: targetSeconds,
                bufferedSeconds: bufferedSeconds,
                targetBytes: targetBytes,
                bufferedBytes: bufferStatus.totalForwardBufferedBytes,
                readBytesPerSecond: readRate,
                estimatedRemainingSeconds: remainingSeconds,
                isReadStalled: stalledAtZero
            )
            bufferStatus.setBufferAheadState(.buffering(progress))

            let reachedTarget = bufferedSeconds >= targetSeconds
            let reachedEOF = bufferStatus.cacheReachedEOF
                || (fetcherStatus?.reachedEOF == true)
                || (model.duration.map { $0 > 0 && model.position + bufferedSeconds >= $0 - 0.5 } ?? false)
            let mpvNearFull = mpvMaxBytes.map { mpvBytes >= Int64(Double($0) * 0.95) } ?? false
            let mpvSecsFull = mpvCacheSecs.map { mpvSeconds >= $0 - 0.5 } ?? false
            let horizonFull: Bool
            if bufferStatus.isPersistentCache, let fetcherStatus {
                // On a cached route the horizon is full once the fetcher stopped at its horizon/capacity
                // and mpv's own demuxer buffer is also full or stopped growing.
                horizonFull = fetcherStatus.horizonReached
                    && (mpvNearFull || mpvSecsFull || meter.hasBeenFlat(for: 1.5, now: now))
            } else {
                horizonFull = mpvNearFull || mpvSecsFull
            }

            if reachedTarget || reachedEOF || horizonFull {
                guard !Task.isCancelled && generation == token else { return false }
                await restoreFetcherReadAheadAfterBufferAhead(for: waitID)?.value
                guard isCurrent() else { return false }
                bufferAheadRequestID = nil
                bufferAheadTask = nil
                bufferStatus.setBufferAheadState(.completed)
                play()
                return true
            }

            do {
                try await Task.sleep(for: .milliseconds(100))
            } catch {
                return false
            }
        }
        return false
    }
}
