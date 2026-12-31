import Foundation
import AVFoundation
import Combine
import CoreGraphics
import CoreMedia

public enum PlaybackState: Equatable {
    case idle
    case loading
    case paused
    case playing
    case ended
    case failed(String)

    public var isPlaying: Bool { self == .playing }
    public var isActive: Bool {
        switch self { case .idle, .ended, .failed: return false; default: return true }
    }
}

public enum RepeatMode: String, Codable, CaseIterable { case none, one, all }

/// AVFoundation-backed playback engine: the macOS counterpart of the classic
/// core player. Handles loading, seeking, frame stepping, speed, A-B repeat,
/// track discovery and end-of-file behavior.
@MainActor
public final class PlaybackEngine: NSObject, ObservableObject {
    // MARK: Published state
    @Published public private(set) var state: PlaybackState = .idle
    @Published public private(set) var currentTime: Double = 0
    @Published public private(set) var duration: Double = 0
    @Published public private(set) var mediaTitle: String = ""
    @Published public private(set) var metadata: MediaMetadata = MediaMetadata()
    @Published public private(set) var bufferedTime: Double = 0
    /// A transport stall keeps the user's play intent; it is not an explicit pause.
    @Published private(set) var isWaitingForData = false
    @Published public private(set) var isSeekable: Bool = true
    @Published public private(set) var videoNaturalSize: CGSize = .zero
    @Published public private(set) var errorMessage: String?
    /// True while AirPlay video plays on a receiver; the local AVPlayerLayer then shows nothing.
    @Published public private(set) var isExternalPlaybackActive = false

    @Published public var volume: Float = 1.0 {
        didSet { player.volume = muted ? 0 : volume }
    }
    @Published public var muted: Bool = false {
        didSet { player.volume = muted ? 0 : volume }
    }
    @Published public var rate: Float = 1.0 {
        didSet { if state.isPlaying { player.rate = rate } }
    }
    @Published public var repeatMode: RepeatMode = .none
    @Published public var abRepeat: (start: Double, end: Double)? {
        didSet { applyABRepeat() }
    }
    @Published public private(set) var currentSource: MediaSource?
    @Published public private(set) var isVideo: Bool = false

    public let player = AVPlayer()

    /// 允许系统空间音频: whether the system may spatialise the sound of the items this engine creates (`SystemSpatialAudio`). The
    /// switch of the settings; changing it also updates the item that is loaded.
    public var allowSystemSpatialAudio = false {
        didSet {
            guard oldValue != allowSystemSpatialAudio, let item = player.currentItem else { return }
            SystemSpatialAudio.update(item, allowed: allowSystemSpatialAudio, hasVideo: isVideo)
        }
    }

    /// Called when the current item finishes and needs advancing (playlist).
    public var onEnded: (@MainActor () -> Void)?
    public var onItemPrepared: (@MainActor (AVPlayerItem, AVAsset) -> Void)?
    public var onItemReady: (@MainActor (MediaSource) -> Void)?
    public var userAgentOverride: String?
    public var onStateChanged: (@MainActor (PlaybackState) -> Void)?
    public var onMetadataLoaded: (@MainActor (MediaMetadata) -> Void)?

    // FFmpeg fallback configuration (host ffmpeg; stands in for the classic bundled FFmpeg).
    public var ffmpegFallbackEnabled: Bool = true
    public var ffmpegPath: String = BackendToolLocator.executable("ffmpeg")?.path ?? ""
    @Published public private(set) var transcodeStatus: String?
    private(set) var loadGeneration = 0
    private var loadOperation: Task<Void, Never>?
    private var deferredSeek: Double?
    private var initialSeekRevision: UInt64 = 0
    private var loopRevision: UInt64 = 0
    private var loopSeekPending = false
    // A jump owns this crossing even after its short display mask has expired.
    private var loopJump: (sample: Double, retried: Bool)?
    private var initialSeekPending = false
    private var pendingInitialSeek: CMTime?
    /// Test seam: replaces the AVPlayer seek used for the initial start position.
    var initialSeekPerformer: (@MainActor (CMTime, CMTime, @escaping @Sendable (Bool) -> Void) -> Void)?
    private var didReportReady = false
    private var wantsPlayback = false
    private var nativeReverseHold = false
    private var openingPlaybackIntent: PlaybackOpenIntent?

    private var timeObserver: Any?
    private var itemEndObserver: NSObjectProtocol?
    private var itemStallObserver: NSObjectProtocol?
    private var statusObservation: NSKeyValueObservation?
    private var seekRevision: UInt64 = 0
    private var seeking = false
    private var holding = false
    private var nativeStall = false
    private var seekDeadline: DispatchWorkItem?
    private var holdSeekReply: CheckedContinuation<Bool, Never>?
    var isHoldingPlayback: Bool { holding }
    /// As for the opening seek, tests may withhold or delay the AVPlayer completion.
    var transportSeekPerformer: (@MainActor (CMTime, CMTime?, @escaping @Sendable (Bool) -> Void) -> Void)?
    private var itemStatusObservation: NSKeyValueObservation?
    private var abEndObserver: Any?
    private var externalPlaybackObservation: NSKeyValueObservation?
    private var network = NetworkSettings()

    var hasPendingInitialSeek: Bool { initialSeekPending }
    var isReadyForPlayback: Bool { player.currentItem?.status == .readyToPlay && !initialSeekPending }
    // First-picture evidence uses advancing transport samples, never a target
    // position published by an outstanding seek (including a loop jump).
    var pictureClockRevision: UInt64 { seekRevision }
    var pictureClockCanMeasure: Bool {
        isReadyForPlayback && !seeking && !loopSeekPending && !holding && player.timeControlStatus == .playing
    }

    public override init() {
        super.init()
        player.actionAtItemEnd = .pause
        player.volume = volume
        player.allowsExternalPlayback = true
        installTimeObserver()
        externalPlaybackObservation = player.observe(\.isExternalPlaybackActive, options: [.initial, .new]) { [weak self] player, _ in
            let active = player.isExternalPlaybackActive
            Task { @MainActor in
                guard let self, self.isExternalPlaybackActive != active else { return }
                self.isExternalPlaybackActive = active
            }
        }
    }

    deinit {
        if let timeObserver { player.removeTimeObserver(timeObserver) }
        if let itemEndObserver { NotificationCenter.default.removeObserver(itemEndObserver) }
        if let itemStallObserver { NotificationCenter.default.removeObserver(itemStallObserver) }
        if let abEndObserver { player.removeTimeObserver(abEndObserver) }
    }

    // MARK: Loading

    public func configure(network: NetworkSettings) {
        self.network = network
    }

    public func configureFFmpeg(enabled: Bool, path: String) {
        ffmpegFallbackEnabled = enabled
        ffmpegPath = BackendToolLocator.executable("ffmpeg", configuredPath: path)?.path ?? path
    }

    public func load(_ source: MediaSource, autoplay: Bool = true) async {
        await load(source, autoplay: autoplay, openingPlaybackIntent: nil)
    }

    func load(_ source: MediaSource, autoplay: Bool, openingPlaybackIntent intent: PlaybackOpenIntent?) async {
        loadOperation?.cancel()
        nativeReverseHold = false
        loadGeneration += 1
        let generation = loadGeneration
        state = .loading
        currentSource = source
        mediaTitle = source.displayTitle
        errorMessage = nil
        deferredSeek = nil
        initialSeekPending = false
        pendingInitialSeek = nil
        didReportReady = false
        openingPlaybackIntent = intent
        wantsPlayback = intent?.wantsPlayback ?? autoplay
        player.pause()
        removeItemObservers()
        player.replaceCurrentItem(with: nil)
        abRepeat = nil
        bufferedTime = 0
        videoNaturalSize = .zero
        isSeekable = false
        isVideo = false
        let operation = Task { [weak self] in
            guard let self else { return }
            await self.performLoad(source, generation: generation)
        }
        loadOperation = operation
        await withTaskCancellationHandler(operation: { await operation.value }, onCancel: { operation.cancel() })
        if generation == loadGeneration {
            loadOperation = nil
            if operation.isCancelled { unload() }
        }
    }

    private func performLoad(_ source: MediaSource, generation: Int) async {
        guard generation == loadGeneration, !Task.isCancelled else { return }
        var source = source
        if let ua = userAgentOverride, source.userAgent == nil { source.userAgent = ua }
        let originalTitle = source.displayTitle
        currentSource = source
        state = .loading
        errorMessage = nil
        mediaTitle = originalTitle
        currentTime = 0
        duration = 0
        metadata = MediaMetadata()
        transcodeStatus = nil

        // 1. Probe first: when AVFoundation cannot demux the container we fall back
        //    to a host FFmpeg transcode (classic players use a bundled FFmpeg for the
        //    same media).
        let reusesRemoteAsset = !source.url.isFileURL && !source.isLiveStream
        let remoteAsset = reusesRemoteAsset ? MediaProbe.makeAsset(source: source, network: network) : nil
        var probed: MediaMetadata?
        do {
            if let remoteAsset {
                probed = try await MediaProbe.metadata(for: source, asset: remoteAsset)
            } else {
                probed = try await MediaProbe.metadata(for: source, network: network)
            }
        } catch {
            Log.playback.error("Media probe failed")
        }
        guard generation == loadGeneration, !Task.isCancelled else { return }

        if ffmpegFallbackEnabled,
           FFmpegTranscoder.shouldTranscode(url: source.url, metadata: probed) {
            let audioOnly = FFmpegTranscoder.isAudioOnly(url: source.url, metadata: probed)
            transcodeStatus = audioOnly ? "Transcoding audio with FFmpeg…" : "Transcoding with FFmpeg…"
            do {
                let result = try await FFmpegTranscoder.transcode(source: source,
                                                                  ffmpegPath: ffmpegPath,
                                                                  audioOnly: audioOnly)
                guard generation == loadGeneration, !Task.isCancelled else { return }
                source.url = result.outputURL
                probed = try? await MediaProbe.metadata(for: source, network: network)
                transcodeStatus = nil
                Log.playback.info("FFmpeg fallback \(result.cached ? "cache hit" : "transcoded", privacy: .public): \(source.url.lastPathComponent, privacy: .public)")
            } catch {
                guard generation == loadGeneration, !Task.isCancelled else { return }
                transcodeStatus = nil
                let message = error.localizedDescription
                errorMessage = message
                state = .failed(message)
                onStateChanged?(state)
                return
            }
        }
        guard generation == loadGeneration, !Task.isCancelled else { return }

        let asset = (!source.url.isFileURL ? remoteAsset : nil) ?? MediaProbe.makeAsset(source: source, network: network)
        let item = AVPlayerItem(asset: asset)
        item.preferredForwardBufferDuration = network.bufferSeconds
        SystemSpatialAudio.configure(item, allowed: allowSystemSpatialAudio)
        player.replaceCurrentItem(with: item)
        if !source.isLiveStream, let position = source.startPosition {
            prepareInitialSeek(to: position, duration: probed?.duration)
        }
        installItemObservers(item: item, source: source)
        onItemPrepared?(item, asset)

        if let meta = probed {
            metadata = meta
            duration = meta.duration
            videoNaturalSize = meta.videoTracks.first.map { CGSize(width: $0.width, height: $0.height) } ?? .zero
            isVideo = !meta.videoTracks.isEmpty || meta.audioTracks.isEmpty
            isSeekable = duration > 0
            if mediaTitle.isEmpty { mediaTitle = meta.title }
            onMetadataLoaded?(meta)
        }

        if openingPlaybackIntent?.wantsPlayback ?? wantsPlayback { play() } else { pause() }
        if source.isLiveStream, let position = source.startPosition, position > 0 {
            seek(to: position)
        }
    }

    /// Same logical media, new AVPlayerItem. Keep history/subtitles and the media generation,
    /// but move readiness, EOF and A-B routing to the new item. Never seek an unready item.
    @discardableResult
    func replaceExternalAudioItem(_ replacement: AVPlayerItem, replacing original: AVPlayerItem) -> Bool {
        guard let source = currentSource, player.currentItem === original, isReadyForPlayback else { return false }
        let actual = original.currentTime().seconds
        let position = actual.isFinite ? actual : currentTime
        let resume = state.isPlaying || (state == .loading && wantsPlayback)
        player.pause()
        removeItemObservers()
        SystemSpatialAudio.configure(replacement, allowed: allowSystemSpatialAudio)
        replacement.preferredForwardBufferDuration = original.preferredForwardBufferDuration
        player.replaceCurrentItem(with: replacement)
        state = .loading
        if !source.isLiveStream { prepareInitialSeek(to: position, duration: duration) }
        installItemObservers(item: replacement, source: source)
        applyABRepeat()
        if resume { play() } else { pause() }
        return true
    }

    /// Records the opening position. AVFoundation raises when a completion-handler seek is issued
    /// on an item that is not yet `.readyToPlay`, so the seek itself runs from the readiness
    /// observation (`performInitialSeekIfNeeded`). Playback stays held until it completes.
    func prepareInitialSeek(to position: Double, duration: Double?) {
        guard position.isFinite, position > 0 else { return }
        let target = duration.map { $0 > 0 ? min($0, position) : position } ?? position
        let time = CMTime(seconds: target, preferredTimescale: 600)
        guard time.isNumeric else { return }
        initialSeekRevision &+= 1
        pendingInitialSeek = time
        initialSeekPending = true
    }

    /// Called when the current item reports `.readyToPlay`. Issues the queued initial seek once.
    func performInitialSeekIfNeeded(item: AVPlayerItem, generation: Int) {
        guard let time = pendingInitialSeek else { return }
        let revision = initialSeekRevision
        pendingInitialSeek = nil
        let tolerance = CMTime(seconds: 0.02, preferredTimescale: 600)
        let completion: @Sendable (Bool) -> Void = { [weak self] completed in
            Task { @MainActor in
                guard let self, generation == self.loadGeneration, self.player.currentItem === item,
                      self.initialSeekRevision == revision else { return }
                guard completed else {
                    // This open was interrupted without a replacement seek or a newer load. Never
                    // announce that the requested position was reached, or auto-play from zero.
                    self.pause()
                    self.pendingInitialSeek = time  // an explicit subsequent play/seek may retry
                    return
                }
                self.initialSeekPending = false
                guard item.status != .failed else { return }
                let actual = item.currentTime().seconds
                if completed, actual.isFinite { self.currentTime = actual }
                if self.openingPlaybackIntent?.wantsPlayback ?? self.wantsPlayback { self.play() }
                self.reportItemReady(item)
            }
        }
        if let initialSeekPerformer {
            initialSeekPerformer(time, tolerance, completion)
        } else {
            player.seek(to: time, toleranceBefore: tolerance, toleranceAfter: tolerance, completionHandler: completion)
        }
    }

    public func unload() {
        loadGeneration += 1
        loadOperation?.cancel()
        loadOperation = nil
        nativeReverseHold = false
        player.pause()
        player.replaceCurrentItem(with: nil)
        removeItemObservers()
        state = .idle
        currentTime = 0
        duration = 0
        metadata = MediaMetadata()
        mediaTitle = ""
        isVideo = false
        errorMessage = nil
        currentSource = nil
        deferredSeek = nil
        initialSeekPending = false
        pendingInitialSeek = nil
        didReportReady = false
        wantsPlayback = false
        openingPlaybackIntent = nil
        transcodeStatus = nil
        bufferedTime = 0
        videoNaturalSize = .zero
        isSeekable = false
        abRepeat = nil
    }

    // MARK: Transport

    public func play() {
        wantsPlayback = true
        guard let item = player.currentItem else { return }
        if initialSeekPending, item.status == .readyToPlay {
            performInitialSeekIfNeeded(item: item, generation: loadGeneration)
        }
        if !initialSeekPending { player.rate = rate }
        state = isReadyForPlayback ? .playing : .loading
        updateWaiting(for: item)
        onStateChanged?(state)
    }

    public func pause() {
        wantsPlayback = false
        resetTransportMasks()
        player.pause()
        if state != .idle && state != .ended { state = .paused; onStateChanged?(state) }
    }

    func applyOpeningPlaybackIntent(_ intent: PlaybackOpenIntent) {
        guard openingPlaybackIntent === intent, state != .ended else { return }
        if intent.wantsPlayback { play() } else { pause() }
    }

    public func togglePlay() {
        switch state {
        case .playing: pause()
        default: play()
        }
    }

    public func stop() {
        PlayerLog.debug("stop")
        if state == .loading { unload(); return }
        wantsPlayback = false
        resetTransportMasks()
        player.pause()
        seek(to: 0)
        state = .paused
        onStateChanged?(state)
    }

    public func seek(to time: Double) {
        if initialSeekPending, time.isFinite, let item = player.currentItem,
           currentSource?.isLiveStream != true {
            let target = max(0, duration > 0 ? min(duration, time) : time)
            initialSeekRevision &+= 1
            pendingInitialSeek = CMTime(seconds: target, preferredTimescale: 600)
            if item.status == .readyToPlay { performInitialSeekIfNeeded(item: item, generation: loadGeneration) }
            return
        }
        if time.isFinite, player.currentItem != nil, duration <= 0,
           currentSource?.isLiveStream != true, state.isActive {
            deferredSeek = max(0, time)
            return
        }
        guard let item = player.currentItem else { return }
        let target: Double
        if currentSource?.isLiveStream == true, time.isFinite, let window = liveSeekableWindow {
            target = max(window.lowerBound, min(window.upperBound, time))
        } else {
            guard let clamped = Self.clampedSeekTarget(time, duration: duration, isSeekable: isSeekable) else { return }
            target = clamped
        }
        let tolerance = CMTime(seconds: 0.02, preferredTimescale: 600)
        seek(item: item, to: CMTime(seconds: target, preferredTimescale: 600), tolerance: tolerance)
    }

    /// AVPlayer has one current seek. Invalidate the old reply before waking its
    /// waiter so cancellation, replacement and a late completion cannot settle it twice.
    private func settleSeek(completed: Bool = false, resample: Bool = true) {
        seekRevision &+= 1
        seekDeadline?.cancel()
        seekDeadline = nil
        seeking = false
        loopSeekPending = false
        let reply = holdSeekReply
        holdSeekReply = nil
        reply?.resume(returning: completed)
        if resample, let item = player.currentItem { updateWaiting(for: item) }
    }

    private func resetTransportMasks() {
        if holdSeekReply != nil { player.currentItem?.cancelPendingSeeks() }
        settleSeek(resample: false)
        loopJump = nil
        nativeReverseHold = false
        holding = false
        nativeStall = false
        isWaitingForData = false
    }

    func cancelPendingHoldSeek() {
        guard holdSeekReply != nil else { return }
        settleSeek()
        player.currentItem?.cancelPendingSeeks()
    }

    /// A nil tolerance is the existing default-tolerance A–B jump. The watchdog
    /// only bounds the transient mask, never treats a timeout as a successful seek.
    private func seek(item: AVPlayerItem, to time: CMTime, tolerance: CMTime?,
                      holdReply: CheckedContinuation<Bool, Never>? = nil) {
        settleSeek(resample: false)
        let revision = seekRevision, generation = loadGeneration
        let loop = tolerance == nil
        loopSeekPending = loop
        seeking = !loop
        holdSeekReply = holdReply
        isWaitingForData = false
        let expiry = DispatchWorkItem { [weak self] in
            MainActor.assumeIsolated {
                guard let self, self.seekRevision == revision else { return }
                if self.holdSeekReply != nil { self.cancelPendingHoldSeek() }
                else if loop {
                    // Only unmask starvation. A late native answer still belongs to this
                    // revision until a newer seek, range or item replaces it.
                    self.loopSeekPending = false
                    self.seekDeadline = nil
                    if let current = self.player.currentItem { self.updateWaiting(for: current) }
                } else { self.settleSeek() }
            }
        }
        seekDeadline = expiry
        DispatchQueue.main.asyncAfter(deadline: .now() + 2, execute: expiry)
        let completion: @Sendable (Bool) -> Void = { [weak self, weak item] completed in
            Task { @MainActor in
                guard let self, let item, generation == self.loadGeneration,
                      self.player.currentItem === item, self.seekRevision == revision else { return }
                self.loopJump = nil
                if completed, !loop, self.holdSeekReply == nil, time.isNumeric { self.currentTime = time.seconds }
                self.settleSeek(completed: completed)
            }
        }
        if let transportSeekPerformer { transportSeekPerformer(time, tolerance, completion) }
        else if let tolerance { player.seek(to: time, toleranceBefore: tolerance, toleranceAfter: tolerance, completionHandler: completion) }
        else { player.seek(to: time, completionHandler: completion) }
    }

    public nonisolated static func clampedSeekTarget(_ time: Double, duration: Double, isSeekable: Bool) -> Double? {
        guard time.isFinite, duration.isFinite, duration > 0, isSeekable else { return nil }
        return max(0, min(time, duration))
    }

    public func seek(by delta: Double) {
        seek(to: currentTime + delta)
    }

    public func seek(toBeginningOfChapter next: Bool) {
        guard !metadata.chapters.isEmpty else { seek(to: next ? duration : 0); return }
        let chapters = metadata.chapters
        if next {
            if let chapter = chapters.first(where: { $0.start > currentTime + 0.25 }) { seek(to: chapter.start) } else { seek(to: duration) }
        } else {
            if let chapter = chapters.last(where: { $0.start < currentTime - 0.75 }) { seek(to: chapter.start) } else { seek(to: 0) }
        }
    }

    public func stepFrame(_ direction: Int) {
        guard let item = player.currentItem else { return }
        pause()
        item.step(byCount: direction)
    }

    public func setRate(_ value: Float) {
        rate = max(0.0625, min(value, 16.0))
        if state.isPlaying { player.rate = rate }
    }

    /// AVPlayer resolves positive infinity against the *current* live head, rather
    /// than the old seekable range containing the paused cursor.
    func seekToLatestLiveWindow() -> Bool {
        guard let item = player.currentItem, item.status == .readyToPlay,
              !playbackWindows(item.seekableTimeRanges).isEmpty else { return false }
        seek(item: item, to: .positiveInfinity, tolerance: .positiveInfinity)
        return true
    }

    var liveSeekableWindow: ClosedRange<Double>? {
        let ranges = playbackWindows(player.currentItem?.seekableTimeRanges ?? [])
        return ranges.first { $0.contains(currentTime) } ?? ranges.last
    }

    var liveBufferedWindow: ClosedRange<Double>? {
        playbackWindows(player.currentItem?.loadedTimeRanges ?? []).first { $0.contains(currentTime) }
    }

    private func playbackWindows(_ ranges: [NSValue]) -> [ClosedRange<Double>] {
        ranges.compactMap { value in
            let start = value.timeRangeValue.start.seconds, end = value.timeRangeValue.end.seconds
            return start.isFinite && end.isFinite && end > start ? start...end : nil
        }
    }

    func beginPlaybackHold(_ direction: FlayerHoldDirection, nativeReverse: Bool) -> Bool {
        guard state.isPlaying, player.currentItem?.status == .readyToPlay else { return false }
        nativeReverseHold = nativeReverse
        holding = true
        isWaitingForData = false
        if direction == .forward { player.rate = Float(FlayerScrubPlanner.rate) }
        else if nativeReverse { player.rate = -Float(FlayerScrubPlanner.rate) }
        else { player.pause() }
        return true
    }

    func seekDuringPlaybackHold(to seconds: Double) async -> Bool {
        guard !Task.isCancelled, holding, let item = player.currentItem, item.status == .readyToPlay,
              let target = Self.clampedSeekTarget(seconds, duration: duration, isSeekable: isSeekable) else { return false }
        let generation = loadGeneration, revision = seekRevision &+ 1
        let tolerance = CMTime(seconds: 0.25, preferredTimescale: 600)
        let completed = await withTaskCancellationHandler {
            await withCheckedContinuation { reply in
                seek(item: item, to: CMTime(seconds: target, preferredTimescale: 600), tolerance: tolerance, holdReply: reply)
            }
        } onCancel: { [weak self] in
            Task { @MainActor in
                guard let self, self.seekRevision == revision else { return }
                self.cancelPendingHoldSeek()
            }
        }
        guard completed, !Task.isCancelled, holding, generation == loadGeneration, player.currentItem === item,
              seekRevision == revision &+ 1 else { return false }
        currentTime = target
        return true
    }

    func endPlaybackHold(resume: Bool) {
        cancelPendingHoldSeek()
        nativeReverseHold = false
        holding = false
        if resume && state.isPlaying { player.rate = rate }
        else { nativeStall = false; player.pause() }
        if let item = player.currentItem { updateWaiting(for: item) }
    }

    public func toggleMute() { muted.toggle() }

    public func setVolumeDelta(_ delta: Float) {
        volume = max(0, min(1, volume + delta))
    }

    // MARK: A-B repeat

    public func setABRepeat(start: Double, end: Double) {
        guard start.isFinite, end.isFinite, start >= 0, end > start else { return }
        abRepeat = (start, end)
    }

    public func clearABRepeat() { abRepeat = nil }

    private func applyABRepeat() {
        if let abEndObserver { player.removeTimeObserver(abEndObserver); self.abEndObserver = nil }
        loopRevision &+= 1
        if loopSeekPending { settleSeek() }
        loopJump = nil
        guard let tick = makeLoopBoundaryTick() else { return }
        abEndObserver = player.addPeriodicTimeObserver(forInterval: CMTime(seconds: 0.1, preferredTimescale: 600),
                                                       queue: .main) { time in
            MainActor.assumeIsolated { _ = tick(time.seconds) }
        }
    }

    /// AVPlayer's observer runs on the requested main queue; no second unscoped Task.
    /// A tick captured by an old observer can never seek a different item/range.
    func makeLoopBoundaryTick() -> (@MainActor (Double) -> Bool)? {
        guard let ab = abRepeat, let item = player.currentItem else { return nil }
        let revision = loopRevision, generation = loadGeneration
        return { [weak self, weak item] time in
            guard let self, let item, self.player.currentItem === item,
                  self.loadGeneration == generation, self.loopRevision == revision,
                  item.status == .readyToPlay, time.isFinite else { return false }
            guard time >= ab.end else { self.loopJump = nil; return false }
            guard !self.loopSeekPending, !self.seeking, !self.holding, !self.initialSeekPending else { return false }
            // One retry only, after the mask timed out AND the clock carried on past B.
            if let jump = self.loopJump, jump.retried || time <= jump.sample { return false }
            self.loopJump = (time, self.loopJump != nil)
            self.seek(item: item, to: CMTime(seconds: ab.start, preferredTimescale: 600), tolerance: nil)
            return true
        }
    }

    // MARK: Item observation

    private func updateWaiting(for item: AVPlayerItem, stalled: Bool = false) {
        guard player.currentItem === item else { return }
        // Keep native starvation evidence independent of the short-lived display mask.
        if !wantsPlayback || !state.isPlaying || player.timeControlStatus == .playing { nativeStall = false }
        else if stalled { nativeStall = true }
        let waiting: Bool
        if !wantsPlayback || !state.isPlaying || !isReadyForPlayback || seeking || holding || loopSeekPending {
            waiting = false
        } else if player.timeControlStatus == .waitingToPlayAtSpecifiedRate {
            let reason = player.reasonForWaitingToPlay
            waiting = reason == .toMinimizeStalls || reason == .evaluatingBufferingRate || item.isPlaybackBufferEmpty
        } else {
            // AVPlayer can become paused at starvation with automaticallyWaitsToMinimizeStalling off.
            // A pause by itself is not a stall. A native stall survives until the clock advances.
            waiting = player.timeControlStatus != .playing && (nativeStall || isWaitingForData)
        }
        if waiting != isWaitingForData { isWaitingForData = waiting }
    }

    private func installItemObservers(item: AVPlayerItem, source: MediaSource) {
        removeItemObservers()
        let generation = loadGeneration
        let isLocal = source.url.isFileURL
        statusObservation = player.observe(\.timeControlStatus, options: [.new]) { [weak self, weak item] _, _ in
            Task { @MainActor in
                guard let self, let item, self.loadGeneration == generation else { return }
                self.updateWaiting(for: item)
            }
        }
        itemStallObserver = NotificationCenter.default.addObserver(
            forName: .AVPlayerItemPlaybackStalled, object: item, queue: .main
        ) { [weak self, weak item] _ in
            MainActor.assumeIsolated {
                guard let self, let item, self.loadGeneration == generation else { return }
                self.updateWaiting(for: item, stalled: true)
            }
        }
        itemEndObserver = NotificationCenter.default.addObserver(
            forName: .AVPlayerItemDidPlayToEndTime,
            object: item,
            queue: .main
        ) { [weak self] _ in
            // The observer runs on the main queue. Sample this before the asynchronous forward EOF
            // handler so release cannot turn a previously delivered reverse boundary into an EOF.
            guard !MainActor.assumeIsolated({ self?.nativeReverseHold == true }) else { return }
            Task { @MainActor in
                guard let self, generation == self.loadGeneration, self.player.currentItem === item else { return }
                self.resetTransportMasks()
                self.state = .ended
                self.onStateChanged?(self.state)
                switch self.repeatMode {
                case .one: self.seek(to: 0); self.play()
                case .all, .none: self.onEnded?()
                }
            }
        }

        itemStatusObservation = item.observe(\.status, options: [.new, .initial]) { [weak self] item, _ in
            Task { @MainActor in
                guard let self, generation == self.loadGeneration, self.player.currentItem === item else { return }
                switch item.status {
                case .readyToPlay:
                    if self.duration <= 0 {
                        let actual = item.duration.seconds
                        if actual.isFinite, actual > 0 {
                            self.duration = actual; self.isSeekable = true
                            self.metadata.duration = actual
                            self.onMetadataLoaded?(self.metadata)
                        }
                    }
                    if let pending = self.deferredSeek, self.isSeekable {
                        self.deferredSeek = nil
                        self.seek(to: pending)
                    }
                    self.performInitialSeekIfNeeded(item: item, generation: generation)
                    self.reportItemReady(item)
                case .failed:
                    self.reportItemFailure(item, isLocal: isLocal)
                default: break
                }
            }
        }
    }

    /// The KVO failure edge is synchronous; the coordinator observes its publication on the next run loop.
    func reportItemFailure(_ item: AVPlayerItem, isLocal: Bool) {
        let message = isLocal ? (item.error?.localizedDescription ?? "Unknown playback error") : FL("AVFoundation 无法打开此媒体")
        resetTransportMasks()
        state = .failed(message)
        errorMessage = message
        onStateChanged?(state)
    }

    private func reportItemReady(_ item: AVPlayerItem) {
        guard item.status == .readyToPlay, !initialSeekPending else { return }
        if state == .loading { state = wantsPlayback ? .playing : .paused }
        updateWaiting(for: item)
        if !didReportReady, let original = currentSource {
            didReportReady = true
            onItemReady?(original)
        }
    }

    private func removeItemObservers() {
        resetTransportMasks()
        statusObservation?.invalidate(); statusObservation = nil
        if let itemStallObserver { NotificationCenter.default.removeObserver(itemStallObserver) }
        itemStallObserver = nil
        itemStatusObservation?.invalidate()
        itemStatusObservation = nil
        if let itemEndObserver { NotificationCenter.default.removeObserver(itemEndObserver) }
        itemEndObserver = nil
    }

    private func installTimeObserver() {
        timeObserver = player.addPeriodicTimeObserver(
            forInterval: CMTime(seconds: 0.25, preferredTimescale: 600),
            queue: .main
        ) { [weak self] time in
            Task { @MainActor in
                guard let self else { return }
                let seconds = CMTimeGetSeconds(self.player.currentTime())
                if seconds.isFinite { self.currentTime = seconds }
                if let items = self.player.currentItem?.loadedTimeRanges, let first = items.first {
                    self.bufferedTime = CMTimeGetSeconds(first.timeRangeValue.end)
                }
            }
        }
    }

    // MARK: Helpers

    public func applyVideoComposition(_ composition: AVVideoComposition?) {
        player.currentItem?.videoComposition = composition
    }

    public func setAudioMix(_ mix: AVAudioMix?) {
        player.currentItem?.audioMix = mix
    }

    public var videoLayer: AVPlayerLayer {
        let layer = AVPlayerLayer(player: player)
        layer.videoGravity = .resizeAspect
        return layer
    }
}

private enum PlayerLog {
    static func debug(_ message: String) { Log.playback.debug("\(message, privacy: .public)") }
}
