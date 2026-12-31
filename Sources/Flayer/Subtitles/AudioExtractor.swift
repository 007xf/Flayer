import Foundation

public enum AudioExtractionError: Error, Equatable, LocalizedError {
    case noAudioTrack
    case network
    case expired
    case live
    case timeLimit
    case failed

    public var errorDescription: String? {
        switch self {
        case .noAudioTrack: return FL("当前媒体没有音轨")
        case .network: return FL("无法从网络读取音频。")
        case .expired: return FL("播放地址已过期，请重新打开视频。")
        case .live: return FL("直播不支持语音转写。")
        case .timeLimit: return FL("获取音频超过 3小时上限。")
        case .failed: return FL("无法提取音频。")
        }
    }
}

public struct TranscriptionProgressDetail: Equatable, Sendable {
    public enum Phase: Equatable, Sendable {
        case preparing, connecting, analysing, downloading, decoding

        public var label: String {
            switch self {
            case .preparing: return FL("准备音频")
            case .connecting: return FL("正在连接")
            case .analysing: return FL("正在分析文件")
            case .downloading: return FL("正在下载")
            case .decoding: return FL("正在解码音频")
            }
        }
    }

    public let phase: Phase
    public let bytesReceived: Int64
    public let totalBytes: Int64?
    public let bytesPerSecond: Double
    public let estimatedSecondsRemaining: TimeInterval?

    public init(phase: Phase, bytesReceived: Int64 = 0, totalBytes: Int64? = nil,
                bytesPerSecond: Double = 0, estimatedSecondsRemaining: TimeInterval? = nil) {
        self.phase = phase
        self.bytesReceived = bytesReceived
        self.totalBytes = totalBytes
        self.bytesPerSecond = bytesPerSecond
        self.estimatedSecondsRemaining = estimatedSecondsRemaining
    }

    public var estimatedTotalSeconds: TimeInterval? {
        guard let totalBytes, bytesPerSecond > 0 else { return nil }
        let seconds = Double(totalBytes) / bytesPerSecond
        return seconds.isFinite ? seconds : nil
    }

    public var overLimitWarning: String? {
        guard let seconds = estimatedTotalSeconds, seconds > AudioExtractor.absoluteLimit else { return nil }
        let time = Duration.seconds(min(seconds.rounded(.up), Double(Int64.max).nextDown)).formatted(
            .units(allowed: [.hours, .minutes], width: .abbreviated).locale(FlayerL10n.locale)
        )
        return FL("按当前速度约需 \(verbatim: time)，超过上限 3小时")
    }
}

/// Produces one mono, 16 kHz PCM WAV. Remote request details stay inside the relay.
public struct AudioExtractor: Sendable {
    /// Time since the decoded position advanced or the relay delivered media bytes.
    public static let idleLimit: TimeInterval = 60
    /// Hard stop even when extraction continues to make progress (3 hours).
    public static let absoluteLimit: TimeInterval = 10_800

    private let executableURL: URL?
    private let probeExecutableURL: URL?
    private let idleLimit: TimeInterval
    private let clock: @Sendable () -> TimeInterval

    /// `clock` returns monotonic seconds. Tests inject a clock they advance by hand.
    public init(executableURL: URL? = nil, idleLimit: TimeInterval = AudioExtractor.idleLimit,
         probeExecutableURL: URL? = nil,
         clock: @escaping @Sendable () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }) {
        self.executableURL = executableURL ?? BackendToolLocator.executable("ffmpeg")
        self.probeExecutableURL = probeExecutableURL
        self.idleLimit = idleLimit
        self.clock = clock
    }

    /// `wav` is a new file in a caller-owned private scratch directory. The caller
    /// owns the successful output. A failed or cancelled extraction unlinks it.
    public func extract(from source: MediaSource, to wav: URL, duration: Double? = nil, quality: TranscriptionQuality? = nil,
                        refresh: (@Sendable () async throws -> MediaSource)? = nil,
                        authorize: (@Sendable (MediaSource) throws -> MediaSource)? = nil,
                        detailProgress: (@Sendable (Double?, TranscriptionProgressDetail) -> Void)? = nil,
                        progress: (@Sendable (Double) -> Void)? = nil) async throws {
        try await extract(from: source, to: wav, duration: duration, quality: quality, refresh: refresh,
                          authorize: authorize, cacheRoute: nil, detailProgress: detailProgress, progress: progress)
    }

    private struct RelayEarlyBodyEnd: Error {
        let original: Error
    }

    /// Mirrors PlaybackCoordinator.confirmDriveBodyIfEmpty (F1a): confirms once against the direct
    /// drive/delivery address before failing transcription as an empty drive body. Throws
    /// `bodyFailure.flayerError` only when confirmed empty (or `CancellationError` if cancelled).
    private static func confirmDriveBodyIfEmpty(
        source: MediaSource,
        bodyFailure: DriveFileBodyFailure,
        authorize: (@Sendable (MediaSource) throws -> MediaSource)?,
        proxy: URL?
    ) async throws {
        try Task.checkCancellation()
        let targetURL = source.audioURL ?? source.url
        guard !targetURL.isFileURL, !RemoteCacheRouting.isCacheAddress(targetURL) else { return }
        var probeSource = source
        probeSource.url = targetURL
        let hopAuthorize: (@Sendable (URL) throws -> String?)?
        if let authorize {
            hopAuthorize = { @Sendable hopURL in
                var candidate = probeSource
                candidate.url = hopURL
                let updated = try authorize(candidate)
                return updated.headers.first { $0.key.lowercased() == "authorization" }?.value
            }
        } else {
            hopAuthorize = nil
        }
        try await DriveFileBodyFailure.confirmBody(
            for: probeSource,
            isQuarkFS: bodyFailure.isQuarkFS,
            quarkFSVersion: bodyFailure.quarkFSVersion,
            proxy: proxy ?? WebDAVClient.proxyURL,
            authorize: hopAuthorize
        )
    }

    /// cacheRoute: the byte cache's registration of the same file version the player uses. The relay then reads
    /// through the cache, so ranges already on disk are not fetched again. A network failure through the cache
    /// is retried once directly; an expired address is refreshed and read directly.
    func extract(from source: MediaSource, to wav: URL, duration: Double? = nil, quality: TranscriptionQuality? = nil,
                 refresh: (@Sendable () async throws -> MediaSource)? = nil,
                 authorize: (@Sendable (MediaSource) throws -> MediaSource)? = nil,
                 cacheRoute: RemoteCacheRelayRoute?,
                 driveBodyFailure: DriveFileBodyFailure? = nil,
                 providerVersion: @escaping @Sendable (URL, String) -> String? = { RemoteDriveRegistry.live.providerVersion(for: $0, driveID: $1) },
                 confirmProxy: URL? = nil,
                 detailProgress: (@Sendable (Double?, TranscriptionProgressDetail) -> Void)? = nil,
                 progress: (@Sendable (Double) -> Void)? = nil) async throws {
        let bodyFailure = driveBodyFailure ?? source.driveID.map { driveID in
            DriveFileBodyFailure(isQuarkFS: driveID == "quarkfs",
                                 quarkFSVersion: driveID == "quarkfs" ? providerVersion(source.url, driveID) : nil)
        }
        var confirmedDirectURL: URL?
        if let cacheRoute, !source.isLiveStream, !(source.audioURL ?? source.url).isFileURL,
           let local = await cacheRoute.cache.localURL(for: cacheRoute.descriptor) {
            var cached = MediaSource(url: local, kind: .url, title: source.title)
            cached.headers = [:]
            do {
                try await extractOnce(from: cached, to: wav, duration: duration, quality: quality,
                                      authorize: nil, detectEarlyBodyEnd: false, detailProgress: detailProgress, progress: progress)
                await cacheRoute.cache.release(local)
                return
            } catch AudioExtractionError.network {
                let endedEarly = await cacheRoute.cache.bodyEndedEarly(for: local)
                await cacheRoute.cache.release(local)
                try Task.checkCancellation()
                if endedEarly, let bodyFailure {
                    try await Self.confirmDriveBodyIfEmpty(source: source, bodyFailure: bodyFailure,
                                                           authorize: authorize, proxy: confirmProxy)
                    confirmedDirectURL = source.audioURL ?? source.url
                }
            } catch AudioExtractionError.expired {
                let endedEarly = await cacheRoute.cache.bodyEndedEarly(for: local)
                await cacheRoute.cache.release(local)
                try Task.checkCancellation()
                if endedEarly, let bodyFailure {
                    try await Self.confirmDriveBodyIfEmpty(source: source, bodyFailure: bodyFailure,
                                                           authorize: authorize, proxy: confirmProxy)
                    confirmedDirectURL = source.audioURL ?? source.url
                }
            } catch {
                let endedEarly = await cacheRoute.cache.bodyEndedEarly(for: local)
                await cacheRoute.cache.release(local)
                if !(error is CancellationError), endedEarly, let bodyFailure {
                    try await Self.confirmDriveBodyIfEmpty(source: source, bodyFailure: bodyFailure,
                                                           authorize: authorize, proxy: confirmProxy)
                    confirmedDirectURL = source.audioURL ?? source.url
                } else {
                    throw error
                }
            }
        }
        try await Self.withFreshAddress(source, refresh: refresh) { playable in
            do {
                try await extractOnce(from: playable, to: wav, duration: duration, quality: quality,
                                      authorize: authorize, detectEarlyBodyEnd: bodyFailure != nil,
                                      detailProgress: detailProgress, progress: progress)
            } catch let early as RelayEarlyBodyEnd {
                guard let bodyFailure else { throw early.original }
                let playableURL = playable.audioURL ?? playable.url
                guard confirmedDirectURL != playableURL else { throw early.original }
                try await Self.confirmDriveBodyIfEmpty(source: playable, bodyFailure: bodyFailure,
                                                       authorize: authorize, proxy: confirmProxy)
                confirmedDirectURL = playableURL
                // Confirmation saw bytes (single transient reset on the direct relay): retry direct extract once.
                try await extractOnce(from: playable, to: wav, duration: duration, quality: quality,
                                      authorize: authorize, detectEarlyBodyEnd: false,
                                      detailProgress: detailProgress, progress: progress)
            }
        }
    }

    static func withFreshAddress(_ source: MediaSource, refresh: (@Sendable () async throws -> MediaSource)?,
                                 extract: (MediaSource) async throws -> Void) async throws {
        do { return try await extract(source) }
        catch AudioExtractionError.expired {
            try Task.checkCancellation()
            guard let refresh else { throw AudioExtractionError.expired }
            let updated = try await refresh()
            try Task.checkCancellation()
            return try await extract(updated)
        }
    }

    private func extractOnce(from source: MediaSource, to wav: URL, duration: Double?, quality: TranscriptionQuality?,
                             authorize: (@Sendable (MediaSource) throws -> MediaSource)?,
                             detectEarlyBodyEnd: Bool,
                             detailProgress: (@Sendable (Double?, TranscriptionProgressDetail) -> Void)?,
                             progress: (@Sendable (Double) -> Void)?) async throws {
        try Task.checkCancellation()
        guard !source.isLiveStream else { throw AudioExtractionError.live }
        guard let executableURL, wav.isFileURL else { throw AudioExtractionError.failed }
        let watchdog = IdleWatchdog(limit: idleLimit, clock: clock)
        let media = source.audioURL ?? source.url
        let reporter = ProgressReporter(remote: !media.isFileURL, duration: duration, detail: detailProgress, update: progress)
        reporter.start()
        let relay: LoopbackAudioRelay?
        if media.isFileURL {
            relay = nil
        } else {
            var headers = source.headers
            if let userAgent = source.userAgent, !headers.keys.contains(where: { $0.lowercased() == "user-agent" }) {
                headers["User-Agent"] = userAgent
            }
            if let referer = source.referer, !headers.keys.contains(where: { $0.lowercased() == "referer" }) {
                headers["Referer"] = referer
            }
            let hasKnownDuration = duration.map { $0.isFinite && $0 > 0 } ?? false
            relay = try LoopbackAudioRelay(upstream: media, headers: headers, requireFiniteLength: !hasKnownDuration,
                                           clock: clock, authorize: authorize,
                                           onBodyDelivered: { watchdog.receivedBytes($0) },
                                           onProgress: { reporter.received($0) })
        }
        defer { relay?.close() }
        let input = try await relay?.start()
        let endpoint = input ?? media
        let environment = ProcessInfo.processInfo.environment.filter {
            !["http_proxy", "https_proxy", "all_proxy", "ffreport"].contains($0.key.lowercased())
        }
        let decoder = ProgressDecoder(duration: duration, watchdog: watchdog, didAdvance: { reporter.decoded($0) }, update: nil)
        var keepOutput = false
        defer { if !keepOutput { try? FileManager.default.removeItem(at: wav) } }
        do {
            let result = try await withTaskCancellationHandler {
                let audio = try await probeAudio(input: endpoint, quality: quality, environment: environment)
                if relay?.bodyEndedEarly == true, detectEarlyBodyEnd {
                    throw RelayEarlyBodyEnd(original: relay?.failure ?? AudioExtractionError.network)
                }
                if let failure = relay?.failure { throw failure }
                let arguments = Self.arguments(input: endpoint, output: wav, quality: quality, audio: audio)
                return try await BackendProcess.run(executable: executableURL, arguments: arguments, timeout: Self.absoluteLimit,
                                             killProcessGroup: true, environment: environment,
                                             stdoutUpdates: { decoder.receive($0) }, stalled: { watchdog.shouldStop })
            } onCancel: { relay?.cancel() }
            try Task.checkCancellation()
            if relay?.bodyEndedEarly == true, detectEarlyBodyEnd {
                throw RelayEarlyBodyEnd(original: relay?.failure ?? AudioExtractionError.network)
            }
            if let failure = relay?.failure { throw failure }
            guard result.status == 0 else {
                throw Self.classify(stderr: result.stderr)
            }
            guard let bytes = try wav.resourceValues(forKeys: [.fileSizeKey]).fileSize, bytes > 44 else {
                throw AudioExtractionError.noAudioTrack
            }
            reporter.finish()
            try Task.checkCancellation()
            keepOutput = true
        } catch is CancellationError {
            throw CancellationError()
        } catch let early as RelayEarlyBodyEnd {
            throw early
        } catch let error as AudioExtractionError {
            throw error
        } catch where DriveFileBodyFailure.isBodyFailure(error) {
            throw error
        } catch {
            try Task.checkCancellation()
            if relay?.bodyEndedEarly == true, detectEarlyBodyEnd {
                throw RelayEarlyBodyEnd(original: relay?.failure ?? AudioExtractionError.failed)
            }
            if let failure = relay?.failure { throw failure }
            if let failure = error as? BackendProcess.Failure, case .timedOut = failure, relay != nil {
                throw watchdog.timeoutError
            }
            // Never surface process, URLSession, URL or stderr details to the caller.
            throw AudioExtractionError.failed
        }
    }

    struct ProbedAudio: Decodable, Equatable {
        let index: Int
        let channelLayout: String?
        let channels: Int?
        let disposition: Disposition?

        struct Disposition: Decodable, Equatable {
            let `default`: Int?
        }

        enum CodingKeys: String, CodingKey {
            case index, channels, disposition
            case channelLayout = "channel_layout"
        }
    }

    static func selectedAudio(in probe: Data) -> ProbedAudio? {
        struct Probe: Decodable { let streams: [ProbedAudio] }
        // In a single input FFmpeg normally favors the default audio stream,
        // then the most channels and finally the lowest stream index.
        return (try? JSONDecoder().decode(Probe.self, from: probe))?.streams.sorted { lhs, rhs in
            let leftDefault = lhs.disposition?.default == 1, rightDefault = rhs.disposition?.default == 1
            if leftDefault != rightDefault { return leftDefault }
            if lhs.channels != rhs.channels { return (lhs.channels ?? 0) > (rhs.channels ?? 0) }
            return lhs.index < rhs.index
        }.first
    }

    private func probeAudio(input: URL, quality: TranscriptionQuality?, environment: [String: String]) async throws -> ProbedAudio? {
        // A remote input would make the probe read through the relay before extraction starts: up to its 20 second
        // limit and an extra pass over a slow source. Remote sources are therefore extracted without the surround mix.
        guard let quality, quality != .fast, input.isFileURL,
              let probe = probeExecutableURL ?? BackendToolLocator.executable("ffprobe") else { return nil }
        let arguments = ["-v", "error", "-select_streams", "a", "-show_entries",
                         "stream=index,channels,channel_layout:stream_disposition=default", "-of", "json"]
            + Self.inputRestrictions(input) + ["-i", input.isFileURL ? input.path : input.absoluteString]
        let result = try? await BackendProcess.run(executable: probe, arguments: arguments, timeout: 20,
                                                   outputLimit: 64 * 1024, killProcessGroup: true, environment: environment)
        try Task.checkCancellation()
        guard let result, result.status == 0 else { return nil }
        return Self.selectedAudio(in: result.stdout)
    }

    /// Remote callers supply only the locally generated relay endpoint here.
    static func arguments(input: URL, output: URL, quality: TranscriptionQuality? = nil, audio: ProbedAudio? = nil) -> [String] {
        var arguments = ["-hide_banner", "-nostdin", "-loglevel", "error", "-nostats", "-progress", "pipe:1", "-y"]
        arguments += inputRestrictions(input, failOnDemuxError: true)
            + ["-i", input.isFileURL ? input.path : input.absoluteString, "-vn", "-sn", "-dn"]
        let layouts = ["5.1", "5.1(side)", "7.1", "7.1(wide)", "7.1(wide-side)"]
        if let quality, quality != .fast, let audio, audio.index >= 0,
           let layout = audio.channelLayout, layouts.contains(layout) {
            arguments += ["-map", "0:\(audio.index)", "-af", "pan=mono|c0=FC+0.3*FL+0.3*FR"]
        }
        return arguments + ["-ac", "1", "-ar", "16000", "-c:a", "pcm_s16le",
                            "-map_metadata", "-1", "-f", "wav", output.path]
    }

    private static func inputRestrictions(_ input: URL, failOnDemuxError: Bool = false) -> [String] {
        var arguments = ["-protocol_whitelist", input.isFileURL ? "file" : "http,tcp,crypto"]
        if !input.isFileURL {
            // Demuxers like DASH and concat can interpret an external document as a
            // request for new URLs. HLS is handled through relay-owned rewriting.
            if failOnDemuxError { arguments.append("-xerror") }
            arguments += ["-format_whitelist",
                          "mov,matroska,webm,avi,asf,flv,ogg,mp3,wav,flac,aac,ac3,mpeg,mpegts,hls,aiff,ac4,ape,eac3,au,w64,wmv,amr,tta,rm,dsf,mpc,mpc8,spdif"]
        }
        return arguments
    }

    static func classify(stderr: Data) -> AudioExtractionError {
        let diagnostic = String(decoding: stderr, as: UTF8.self).lowercased()
        if diagnostic.contains("matches no streams") || diagnostic.contains("does not contain any stream") {
            return .noAudioTrack
        }
        return .failed
    }

    /// The extractor receives relay events and decoded positions on different queues.
    /// The lock gives both observers the same ordering of phase and fraction updates.
    final class ProgressReporter: @unchecked Sendable {
        private let lock = NSLock()
        private let remote: Bool
        private let duration: Double?
        private let detail: (@Sendable (Double?, TranscriptionProgressDetail) -> Void)?
        private let update: (@Sendable (Double) -> Void)?
        private var phase: TranscriptionProgressDetail.Phase
        private var relay = LoopbackAudioRelay.Progress()
        private var fraction: Double?
        private var legacyFraction = 0.0
        private var finished = false

        init(remote: Bool, duration: Double?, detail: (@Sendable (Double?, TranscriptionProgressDetail) -> Void)?,
             update: (@Sendable (Double) -> Void)? = nil) {
            self.duration = duration.flatMap { $0.isFinite && $0 > 0 ? $0 : nil }
            self.remote = remote
            phase = remote ? .connecting : .analysing
            self.detail = detail
            self.update = update
        }

        func start() {
            lock.lock(); defer { lock.unlock() }
            update?(0)
            emit()
        }

        func received(_ progress: LoopbackAudioRelay.Progress) {
            lock.lock(); defer { lock.unlock() }
            guard !finished else { return }
            relay = progress
            if phase == .connecting { phase = .analysing }
            if duration == nil, let totalBytes = progress.totalBytes, totalBytes > 0 {
                fraction = min(1, max(0, Double(progress.contiguousBytes) / Double(totalBytes)))
            }
            emit()
        }

        func decoded(_ seconds: Double) {
            lock.lock(); defer { lock.unlock() }
            guard !finished else { return }
            phase = remote ? .downloading : .decoding
            if let duration { fraction = min(0.999, max(0, seconds / duration)) }
            emit()
        }

        func finish() {
            lock.lock(); defer { lock.unlock() }
            finished = true
            fraction = 1
            emit()
        }

        private func emit() {
            if let fraction, fraction > legacyFraction {
                legacyFraction = fraction
                update?(fraction)
            }
            let remaining: Double?
            if let total = relay.totalBytes, relay.bytesPerSecond > 0 {
                let estimate = Double(max(0, total - relay.bytesReceived)) / relay.bytesPerSecond
                remaining = estimate.isFinite ? estimate : nil
            } else { remaining = nil }
            detail?(fraction, .init(phase: phase, bytesReceived: relay.bytesReceived, totalBytes: relay.totalBytes,
                                    bytesPerSecond: relay.bytesPerSecond, estimatedSecondsRemaining: remaining))
        }
    }

    /// Tracks both decoding and relay delivery on the injected monotonic clock.
    final class IdleWatchdog: @unchecked Sendable {
        private let limit: TimeInterval
        private let clock: @Sendable () -> TimeInterval
        private let lock = NSLock()
        private let started: TimeInterval
        private var lastAdvance: TimeInterval
        private var stop: Stop?

        private enum Stop { case idle, absolute }

        init(limit: TimeInterval, clock: @escaping @Sendable () -> TimeInterval) {
            self.limit = limit
            self.clock = clock
            started = clock()
            lastAdvance = started
        }

        func advanced() { lock.lock(); lastAdvance = clock(); lock.unlock() }

        func receivedBytes(_ count: Int) { if count > 0 { advanced() } }

        var isIdle: Bool { lock.lock(); defer { lock.unlock() }; return clock() - lastAdvance > limit }

        var shouldStop: Bool {
            lock.lock(); defer { lock.unlock() }
            if stop == nil {
                let now = clock()
                if now - started >= AudioExtractor.absoluteLimit { stop = .absolute }
                else if now - lastAdvance > limit { stop = .idle }
            }
            return stop != nil
        }

        var timeoutError: AudioExtractionError {
            lock.lock(); defer { lock.unlock() }
            return stop == .idle ? .network : .timeLimit
        }
    }

    final class ProgressDecoder: @unchecked Sendable {
        private let duration: Double?
        private let watchdog: IdleWatchdog?
        private let didAdvance: (@Sendable (Double) -> Void)?
        private let update: (@Sendable (Double) -> Void)?
        private var pending: [UInt8] = []
        private var last = 0.0
        private var position = 0.0

        init(duration: Double?, watchdog: IdleWatchdog? = nil, didAdvance: (@Sendable (Double) -> Void)? = nil,
             update: (@Sendable (Double) -> Void)?) {
            self.duration = duration.flatMap { $0.isFinite && $0 > 0 ? $0 : nil }
            self.watchdog = watchdog
            self.didAdvance = didAdvance
            self.update = update
        }

        // BackendProcess serializes stdout updates, including the final update.
        func receive(_ data: Data) {
            guard duration != nil || watchdog != nil || didAdvance != nil else { return }
            pending.append(contentsOf: data)
            var next = 0
            while let end = pending[next...].firstIndex(of: 10) {
                let line = String(decoding: pending[next..<end], as: UTF8.self)
                next = end + 1
                let prefix = "out_time_us="
                if line.hasPrefix(prefix), let us = Double(line.dropFirst(prefix.count)), us.isFinite {
                    // ffmpeg repeats the same position while it waits for data; only a larger one is progress.
                    if us > position {
                        position = us
                        watchdog?.advanced()
                        didAdvance?(us / 1_000_000)
                    }
                    if let duration, let update {
                        let fraction = min(0.999, us / 1_000_000 / duration)
                        if fraction > last {
                            last = fraction
                            update(fraction)
                        }
                    }
                }
            }
            pending.removeFirst(next)
            if pending.count > 4 * 1024 { pending.removeAll() }
        }
    }
}
