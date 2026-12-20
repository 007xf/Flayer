import Foundation
import Network
import os

extension PosterFrameSampler {
    /// Overall drive-browser remote sampling cap: one read (probe plus frame attempts) may take up to 45 s
    /// as long as the drive keeps delivering bytes.
    public static let defaultRemoteDeadline: Duration = .seconds(45)
    /// Per-request silence rule for drive-browser remote reads (whole:F4): stop a request when no body byte
    /// arrives for 12 s (counted from headers when headers arrived, or from request start when no headers came).
    /// If the read never delivered a single body byte after headers -> `.noData`; otherwise -> `.timedOut`.
    public static let defaultRemoteStallTimeout: Duration = .seconds(12)
    /// Deadline for sampling frames from already-cached bytes in the local pool (`chooseFromCache`, whole:F5).
    public static let defaultCachedBytesDeadline: Duration = .seconds(10)

    /// Legacy poster-wall / library sampling parameters preserved for `chooseRemote` (core:S-4).
    static let legacyOverallDeadline: Duration = .seconds(8)
    static let legacyChunkTimeout: TimeInterval = 3.0
    static let legacyProbeTimeout: TimeInterval = 3.0
    static let legacyRWTimeout: TimeInterval = 3.0

    /// Resolves only registered drives for legacy poster-wall / library callers (`ArtworkResolver`).
    /// Preserves the 3 s per-chunk/ffprobe/`-rw_timeout` parameters, 8 s outer ceiling (covering resolve
    /// and relay start — R2-S3/F2), and `.network` (10 min retry) timeout mapping (core:S-4 / N-a),
    /// while deliberately taking `.background` permits from `RemoteMediaCache.shared.hostScheduler`
    /// so playback stays first on shared origins (F3).
    public static func chooseRemote(from source: MediaSource, drives: any RemoteDriveResolving = RemoteDriveRegistry.live,
                                    tools: EmbeddedCoverTools = .locate(),
                                    pathAllowsSampling: (@Sendable () async -> Bool)? = nil) async -> PosterFrameOutcome {
        await chooseRemoteLegacy(
            from: source, drives: drives, tools: tools,
            overallDeadline: legacyOverallDeadline,
            hostScheduler: legacyHostScheduler(isIsolated: ArtworkOnlineEnvironment.isIsolated),
            pathAllowsSampling: pathAllowsSampling
        )
    }

    /// Scheduler choice used by legacy `chooseRemote` (pinned by tests; pct:N-1).
    static func legacyHostScheduler(isIsolated: Bool) -> RemoteCacheHostScheduler? {
        isIsolated ? nil : RemoteMediaCache.shared.hostScheduler
    }

    /// Internal entry point for legacy `chooseRemote` with injectable scheduler & deadline for tests (F3 / R2-S3).
    static func chooseRemoteLegacy(from source: MediaSource,
                                   drives: any RemoteDriveResolving = RemoteDriveRegistry.live,
                                   tools: EmbeddedCoverTools = .locate(),
                                   overallDeadline: Duration = PosterFrameSampler.legacyOverallDeadline,
                                   hostScheduler: RemoteCacheHostScheduler?,
                                   pathAllowsSampling: (@Sendable () async -> Bool)? = nil) async -> PosterFrameOutcome {
        await sampleRemote(
            from: source, drives: drives, tools: tools,
            allowMetered: false,
            overallDeadline: overallDeadline,
            stallTimeout: nil,
            stopAfterTimeout: false,
            chunkTimeout: legacyChunkTimeout,
            fixedProbeTimeout: legacyProbeTimeout,
            fixedFrameTimeout: legacyProbeTimeout,
            fixedRWTimeout: legacyRWTimeout,
            budget: .standard,
            singleDecoderThread: false,
            retrySecondPositionOnlyAfterScoredRejection: false,
            hostScheduler: hostScheduler,
            pathAllowsSampling: pathAllowsSampling,
            clock: { Date() },
            sleep: { try await Task.sleep(for: $0) },
            onBytesReceived: nil
        ).outcome
    }

    /// B5: typed remote frame read for the drive browser with 45 s total cap, unified 12 s per-request
    /// silence rule (whole-read 0 bytes after headers -> `.noData`, any prior bytes -> `.timedOut`),
    /// remaining-time tool timeouts, single-seek stop on timeout/stall/failure, `-threads 1` decode,
    /// 12/24 MiB size-tiered budget, `RemoteCacheHostScheduler` `.background` permits, and bytes-read reporting.
    static func chooseRemoteDetailed(from source: MediaSource,
                                     drives: any RemoteDriveResolving = RemoteDriveRegistry.live,
                                     tools: EmbeddedCoverTools = .locate(),
                                     allowMetered: Bool = false,
                                     deadline: Duration = PosterFrameSampler.defaultRemoteDeadline,
                                     stallTimeout: Duration = PosterFrameSampler.defaultRemoteStallTimeout,
                                     fileSize: Int64? = nil,
                                     singleDecoderThread: Bool = true,
                                     hostScheduler: RemoteCacheHostScheduler? = nil,
                                     pathAllowsSampling: (@Sendable () async -> Bool)? = nil,
                                     clock: @escaping @Sendable () -> Date = { Date() },
                                     sleep: @escaping @Sendable (Duration) async throws -> Void = { try await Task.sleep(for: $0) },
                                     onBytesReceived: (@Sendable (Int64) -> Void)? = nil) async -> RemotePosterSampleResult {
        let overallSeconds = max(0.05, Self.durationSeconds(deadline))
        let stallSeconds = max(0.05, Self.durationSeconds(stallTimeout))
        let budget = RemotePosterReadBudget.forFileSize(fileSize)
        return await sampleRemote(
            from: source, drives: drives, tools: tools,
            allowMetered: allowMetered,
            overallDeadline: deadline,
            stallTimeout: stallSeconds,
            stopAfterTimeout: true,
            chunkTimeout: overallSeconds,
            fixedProbeTimeout: nil,
            fixedFrameTimeout: nil,
            fixedRWTimeout: nil,
            budget: budget,
            singleDecoderThread: singleDecoderThread,
            retrySecondPositionOnlyAfterScoredRejection: true,
            hostScheduler: hostScheduler,
            pathAllowsSampling: pathAllowsSampling,
            clock: clock,
            sleep: sleep,
            onBytesReceived: onBytesReceived
        )
    }

    private static func sampleRemote(from source: MediaSource,
                                     drives: any RemoteDriveResolving,
                                     tools: EmbeddedCoverTools,
                                     allowMetered: Bool,
                                     overallDeadline: Duration,
                                     stallTimeout: TimeInterval?,
                                     stopAfterTimeout: Bool,
                                     chunkTimeout: TimeInterval,
                                     fixedProbeTimeout: TimeInterval?,
                                     fixedFrameTimeout: TimeInterval?,
                                     fixedRWTimeout: TimeInterval?,
                                     budget: RemotePosterReadBudget,
                                     singleDecoderThread: Bool,
                                     retrySecondPositionOnlyAfterScoredRejection: Bool,
                                     hostScheduler: RemoteCacheHostScheduler?,
                                     pathAllowsSampling: (@Sendable () async -> Bool)?,
                                     clock: @escaping @Sendable () -> Date,
                                     sleep: @escaping @Sendable (Duration) async throws -> Void,
                                     onBytesReceived: (@Sendable (Int64) -> Void)?) async -> RemotePosterSampleResult {
        guard drives.owns(source.url), !source.isLiveStream else {
            return RemotePosterSampleResult(outcome: .none(reason: "not a registered drive file", candidates: []),
                                            failure: .unavailable, bytesRead: 0)
        }
        guard let ffprobe = tools.ffprobe, let ffmpeg = tools.ffmpeg else {
            return RemotePosterSampleResult(outcome: .none(reason: "ffmpeg tools unavailable", candidates: []),
                                            failure: .unavailable, bytesRead: 0)
        }

        let driveID = drives.driveID(of: source.url)
        let requiresRequestAuth = drives.requiresRequestAuthorization(for: source.url)
        let readState = RemotePosterReadState(stickyTimedOut: stopAfterTimeout, onBytesReceived: onBytesReceived)
        let cleanupState = OSAllocatedUnfairLock<(bytes: RemotePosterByteSource?, relay: RemotePosterRelay?)>(initialState: (nil, nil))

        // R2-S3 / F2: start the overall deadline BEFORE metered check, `drives.resolve`, and `relay.start()`
        // so a slow resolve or stalled listener cannot hold a permit or sampling slot past `overallDeadline`.
        let overallSeconds = max(0.05, Self.durationSeconds(overallDeadline))
        let deadlineAt = clock().addingTimeInterval(overallSeconds)
        let remainingSeconds: @Sendable () -> TimeInterval = {
            max(0.2, deadlineAt.timeIntervalSince(clock()))
        }

        enum RaceResult: Sendable {
            case timedOut
            case finished(PosterFrameOutcome, PosterFrameFailure?)
        }

        let race: RaceResult = await withTaskGroup(of: RaceResult.self) { group in
            group.addTask {
                do {
                    try await sleep(overallDeadline)
                    return .timedOut
                } catch {
                    return .finished(.none(reason: "drive sample cancelled", candidates: []), .unavailable)
                }
            }
            group.addTask {
                if !allowMetered {
                    let allowed: Bool
                    if let pathAllowsSampling { allowed = await pathAllowsSampling() } else { allowed = await unmeteredPath() }
                    guard allowed, !Task.isCancelled else {
                        return .finished(.none(reason: "network unavailable or metered", candidates: []), .metered)
                    }
                }
                let resolved: MediaSource?
                do { resolved = try await drives.resolveForPreviewIfReady(source) }
                catch {
                    if DriveFileBodyFailure.isBodyFailure(error) {
                        return .finished(.none(reason: "drive sent no data", candidates: []), .noData)
                    }
                    return .finished(.none(reason: "drive source unavailable", candidates: []), .unavailable)
                }
                guard let playable = resolved, !Task.isCancelled,
                      let bytes = RemotePosterByteSource(source: playable,
                                                         byteLimit: budget.byteLimit,
                                                         requestLimit: budget.requestLimit,
                                                         authorize: { candidate in
                                                             try drives.reauthorize(candidate, for: source, driveID: driveID, required: requiresRequestAuth)
                                                         },
                                                         allowMetered: allowMetered,
                                                         requestTimeout: chunkTimeout,
                                                         stallTimeout: stallTimeout,
                                                         stopAfterTimeout: stopAfterTimeout,
                                                         remainingTimeout: stallTimeout != nil ? remainingSeconds : nil,
                                                         firstByteNoDataTimeout: nil,
                                                         hostScheduler: hostScheduler,
                                                         clock: clock,
                                                         sleep: sleep,
                                                         readState: readState) else {
                    return .finished(.none(reason: "drive source unavailable", candidates: []), .unavailable)
                }
                cleanupState.withLock { $0.bytes = bytes }
                let relayRequestLimit = max(32, budget.requestLimit + 8)
                guard let relay = RemotePosterRelay(bytes: bytes, requestLimit: relayRequestLimit) else {
                    await bytes.close()
                    return .finished(.none(reason: "drive sample relay unavailable", candidates: []), .unavailable)
                }
                cleanupState.withLock { $0.relay = relay }
                guard let port = await relay.start(), !Task.isCancelled else {
                    await relay.stop()
                    return .finished(.none(reason: "drive sample relay unavailable", candidates: []), .unavailable)
                }
                let sample = await sampleRemoteAddress(
                    relay.address(port: port),
                    ffprobe: ffprobe, ffmpeg: ffmpeg,
                    fixedProbeTimeout: fixedProbeTimeout,
                    fixedFrameTimeout: fixedFrameTimeout,
                    fixedRWTimeout: fixedRWTimeout,
                    remainingSeconds: remainingSeconds,
                    singleDecoderThread: singleDecoderThread,
                    retrySecondPositionOnlyAfterScoredRejection: retrySecondPositionOnlyAfterScoredRejection
                )
                await relay.stop()
                let rangeFailure = await bytes.lastFailure
                let rangeFailureKind = await bytes.lastFailureKind
                if case .none(_, let candidates) = sample.outcome, let rangeFailure {
                    let typed = rangeFailureKind ?? PosterFrameFailure.from(reason: rangeFailure)
                    return .finished(.none(reason: rangeFailure, candidates: candidates), typed)
                }
                return .finished(sample.outcome, sample.failure)
            }
            let first = await group.next() ?? .finished(.none(reason: "drive sample cancelled", candidates: []), .unavailable)
            group.cancelAll()
            return first
        }
        // Always ensure relay + pending URLSession tasks have finished before reading `readState`
        // (covers the `.timedOut` race winner where the sampling task was cancelled mid-flight).
        let (bytesToClose, relayToStop) = cleanupState.withLock { ($0.bytes, $0.relay) }
        if let relayToStop {
            await relayToStop.stop()
        } else if let bytesToClose {
            await bytesToClose.close()
        }

        let snapshot = readState.snapshot()
        switch race {
        case .timedOut:
            if snapshot.lastFailureKind == .deferredForPlayback {
                return RemotePosterSampleResult(outcome: .none(reason: "remote sampling deferred during playback", candidates: []),
                                                failure: .deferredForPlayback, bytesRead: snapshot.bytesRead,
                                                isAuthFailure: false)
            }
            // Unified drive-browser silence rule (whole:F4):
            // - Immediate early-EOF with no usable body bytes -> `.noData`.
            // - Headers expecting body + 0 body bytes ever across the full `stallTimeout` (12 s) -> `.noData`.
            // - Overall deadline expiring before `stallTimeout` after headers, no headers, or any prior bytes -> `.timedOut`.
            // - Legacy `chooseRemote` passes `stallTimeout == nil` -> always `.timedOut`.
            if snapshot.lastFailureKind == .noData && snapshot.hasNoUsableBodyBytes {
                return RemotePosterSampleResult(outcome: .none(reason: "drive sent no data", candidates: []),
                                                failure: .noData, bytesRead: snapshot.bytesRead,
                                                isAuthFailure: snapshot.isAuthFailure)
            }
            if let stallTimeout,
               snapshot.bytesRead == 0,
               DriveFileBodyFailure.timedOutWithoutBody(
                   received: 0,
                   required: snapshot.requiredPrefix,
                   elapsedSinceHeaders: snapshot.elapsedSinceHeaders(at: clock()),
                   firstByteDeadline: stallTimeout
               ) {
                return RemotePosterSampleResult(outcome: .none(reason: "drive sent no data", candidates: []),
                                                failure: .noData, bytesRead: snapshot.bytesRead,
                                                isAuthFailure: snapshot.isAuthFailure)
            }
            if snapshot.lastFailureKind == .metered {
                return RemotePosterSampleResult(outcome: .none(reason: "network unavailable or metered", candidates: []),
                                                failure: .metered, bytesRead: snapshot.bytesRead,
                                                isAuthFailure: snapshot.isAuthFailure)
            }
            return RemotePosterSampleResult(outcome: .none(reason: "drive sample timed out", candidates: []),
                                            failure: .timedOut, bytesRead: snapshot.bytesRead,
                                            isAuthFailure: snapshot.isAuthFailure)
        case .finished(let outcome, let failure):
            if case .chosen = outcome {
                return RemotePosterSampleResult(outcome: outcome, failure: nil,
                                                bytesRead: snapshot.bytesRead,
                                                isAuthFailure: false)
            }
            if snapshot.lastFailureKind == .deferredForPlayback || failure == .deferredForPlayback {
                let candidates: [PosterFrameCandidate] = if case .none(_, let c) = outcome { c } else { [] }
                return RemotePosterSampleResult(outcome: .none(reason: "remote sampling deferred during playback", candidates: candidates),
                                                failure: .deferredForPlayback, bytesRead: snapshot.bytesRead,
                                                isAuthFailure: false)
            }
            let effectiveFailure = failure ?? outcome.failure
            if effectiveFailure == .timedOut, let stallTimeout, snapshot.bytesRead == 0,
               DriveFileBodyFailure.timedOutWithoutBody(
                   received: 0,
                   required: snapshot.requiredPrefix,
                   elapsedSinceHeaders: snapshot.elapsedSinceHeaders(at: clock()),
                   firstByteDeadline: stallTimeout
               ) {
                let candidates: [PosterFrameCandidate] = if case .none(_, let c) = outcome { c } else { [] }
                return RemotePosterSampleResult(outcome: .none(reason: "drive sent no data", candidates: candidates),
                                                failure: .noData, bytesRead: snapshot.bytesRead,
                                                isAuthFailure: snapshot.isAuthFailure)
            }
            // N-b: enforce the file-level rule that once earlier chunks delivered usable body bytes,
            // a later range EOF never classifies the whole file as `.noData`.
            if effectiveFailure == .noData && !snapshot.hasNoUsableBodyBytes {
                let candidates: [PosterFrameCandidate] = if case .none(_, let c) = outcome { c } else { [] }
                return RemotePosterSampleResult(outcome: .none(reason: "drive range request failed", candidates: candidates),
                                                failure: .unavailable, bytesRead: snapshot.bytesRead,
                                                isAuthFailure: snapshot.isAuthFailure)
            }
            return RemotePosterSampleResult(outcome: outcome, failure: effectiveFailure,
                                            bytesRead: snapshot.bytesRead,
                                            isAuthFailure: snapshot.isAuthFailure)
        }
    }

    /// B6: samples a frame from `RemoteMediaCache` through its loopback server ONLY when the needed
    /// byte ranges are already covered on disk. Registers a `cacheOnly` route and never triggers an
    /// upstream network fetch. Keeps a 10 s local-pool deadline (`defaultCachedBytesDeadline`, whole:F5).
    static func chooseFromCache(identity: RemoteCacheIdentity, upstreamURL: URL, cache: RemoteMediaCache,
                                fileExtension: String? = nil, tools: EmbeddedCoverTools = .locate(),
                                deadline: Duration = PosterFrameSampler.defaultCachedBytesDeadline) async -> PosterFrameOutcome {
        guard identity.isCacheable, let totalLength = identity.totalLength, totalLength > 0 else {
            return .none(reason: "cache entry unavailable", candidates: [])
        }
        guard let ffprobe = tools.ffprobe, let ffmpeg = tools.ffmpeg else {
            return .none(reason: "ffmpeg tools unavailable", candidates: [])
        }
        let covered = await cache.coveredRanges(for: identity)
        guard RemoteCacheCoverage.coversInitialRange(covered, totalLength: totalLength) else {
            return .none(reason: "cached bytes do not cover initial range", candidates: [])
        }
        let descriptor = RemoteCacheDescriptor(
            identity: identity,
            upstream: RemoteCacheUpstream(url: upstreamURL),
            options: RemoteCacheOptions(cacheOnly: true, priority: .background, persistent: true),
            fileExtension: fileExtension ?? upstreamURL.pathExtension
        )
        guard let localURL = await cache.localURL(for: descriptor) else {
            return .none(reason: "cache loopback unavailable", candidates: [])
        }
        let deadlineSeconds = max(0.05, Self.durationSeconds(deadline))
        let clock = ContinuousClock()
        let limit = clock.now.advanced(by: deadline)
        let outcome: PosterFrameOutcome = await withTaskGroup(of: PosterFrameOutcome.self) { group in
            group.addTask {
                try? await clock.sleep(until: limit)
                return .none(reason: "drive sample timed out", candidates: [])
            }
            group.addTask {
                await sampleCachedAddress(localURL.absoluteString, covered: covered, totalLength: totalLength,
                                          ffprobe: ffprobe, ffmpeg: ffmpeg, timeout: deadlineSeconds)
            }
            let first = await group.next() ?? .none(reason: "drive sample cancelled", candidates: [])
            group.cancelAll()
            return first
        }
        await cache.release(localURL)
        return outcome
    }

    /// Reads only the media duration (in seconds) of a local file or an already-ready drive file.
    /// Uses passive drive resolution (`resolveIfReady`) so it never launches helper processes (such as QuarkFS)
    /// and never prompts. Bounded to a small range budget and short timeout; returns `nil` on any failure or cancellation.
    static func probeDuration(
        for url: URL,
        drives: any RemoteDriveResolving = RemoteDriveRegistry.live,
        tools: EmbeddedCoverTools = .locate(),
        timeout: TimeInterval = 6.0,
        hostScheduler: RemoteCacheHostScheduler? = nil
    ) async -> Double? {
        guard !Task.isCancelled, let ffprobe = tools.ffprobe else { return nil }
        if url.isFileURL {
            guard FileManager.default.fileExists(atPath: url.path) else { return nil }
            let info = await probe(url, ffprobe: ffprobe)
            guard !Task.isCancelled, let duration = info?.duration, duration.isFinite, duration > 0 else { return nil }
            return duration
        }
        guard drives.owns(url) else { return nil }
        let source = MediaPersistence.source(forURL: url, drives: drives) ?? MediaSource(url: url, kind: .url)
        guard !source.isLiveStream, let playable = await drives.resolveIfReady(source), !Task.isCancelled else { return nil }
        let driveID = drives.driveID(of: url)
        let requiresRequestAuth = drives.requiresRequestAuthorization(for: url)
        let readState = RemotePosterReadState(stickyTimedOut: true, onBytesReceived: nil)
        guard let bytes = RemotePosterByteSource(
            source: playable,
            byteLimit: 2 * 1024 * 1024,
            requestLimit: 16,
            authorize: { candidate in
                try drives.reauthorize(candidate, for: source, driveID: driveID, required: requiresRequestAuth)
            },
            allowMetered: false,
            requestTimeout: timeout,
            stallTimeout: min(timeout, 4.0),
            stopAfterTimeout: true,
            remainingTimeout: nil,
            firstByteNoDataTimeout: nil,
            hostScheduler: hostScheduler ?? legacyHostScheduler(isIsolated: ArtworkOnlineEnvironment.isIsolated),
            clock: { Date() },
            sleep: { try await Task.sleep(for: $0) },
            readState: readState
        ) else { return nil }
        guard let relay = RemotePosterRelay(bytes: bytes, requestLimit: 24) else {
            await bytes.close()
            return nil
        }
        guard let port = await relay.start(), !Task.isCancelled else {
            await relay.stop()
            return nil
        }
        let rwMicros = Int(max(0.5, timeout) * 1_000_000)
        let arguments = remoteProbeArguments(address: relay.address(port: port), rwTimeoutMicroseconds: rwMicros)
        let result = try? await BackendProcess.run(executable: ffprobe, arguments: arguments, timeout: timeout, outputLimit: 256 * 1024)
        await relay.stop()
        guard !Task.isCancelled, let result, result.status == 0,
              let info = parseProbe(result.stdout), info.duration.isFinite, info.duration > 0 else { return nil }
        return info.duration
    }

    private static func unmeteredPath() async -> Bool {
        let monitor = NWPathMonitor()
        let (stream, continuation) = AsyncStream.makeStream(of: Bool.self, bufferingPolicy: .bufferingNewest(1))
        monitor.pathUpdateHandler = { path in
            continuation.yield(path.status == .satisfied && !path.isExpensive && !path.isConstrained)
            continuation.finish()
        }
        monitor.start(queue: DispatchQueue.global(qos: .utility))
        defer { monitor.cancel() }
        for await available in stream { return available }
        return false
    }

    private static func durationSeconds(_ duration: Duration) -> TimeInterval {
        let c = duration.components
        return TimeInterval(c.seconds) + TimeInterval(c.attoseconds) / 1e18
    }

    private static func sampleRemoteAddress(_ address: String, ffprobe: URL, ffmpeg: URL,
                                            fixedProbeTimeout: TimeInterval?,
                                            fixedFrameTimeout: TimeInterval?,
                                            fixedRWTimeout: TimeInterval?,
                                            remainingSeconds: @Sendable () -> TimeInterval,
                                            singleDecoderThread: Bool,
                                            retrySecondPositionOnlyAfterScoredRejection: Bool) async -> (outcome: PosterFrameOutcome, failure: PosterFrameFailure?) {
        let probeTimeout = max(0.2, fixedProbeTimeout ?? remainingSeconds())
        let probeRWTimeout = max(0.2, fixedRWTimeout ?? remainingSeconds())
        let probeRWMicros = Int(probeRWTimeout * 1_000_000)
        let result: BackendProcess.Result
        do {
            result = try await BackendProcess.run(executable: ffprobe,
                                                  arguments: remoteProbeArguments(address: address, rwTimeoutMicroseconds: probeRWMicros),
                                                  timeout: probeTimeout, outputLimit: 256 * 1024)
        } catch BackendProcess.Failure.timedOut {
            return (.none(reason: "drive sample timed out", candidates: []), .timedOut)
        } catch {
            return (.none(reason: "drive video probe failed", candidates: []), .notVideo)
        }
        guard result.status == 0, let info = parseProbe(result.stdout) else {
            return (.none(reason: "drive video probe failed", candidates: []), .notVideo)
        }
        guard !info.isUnrenderable else {
            return (.none(reason: "dolby vision profile 5", candidates: []), .unavailable)
        }
        let positions = info.duration > 0.5 ? [0.12, 0.45].map { $0 * info.duration } : [4, 12]
        let handling: PosterFrameHandling = info.hdrTransfer.map { .toneMapped($0) } ?? .sdr
        var frames: [Int: RGBFrame] = [:]
        for (index, seconds) in positions.enumerated() {
            if Task.isCancelled { break }
            let frameTimeout = max(0.2, fixedFrameTimeout ?? remainingSeconds())
            let frameRWTimeout = max(0.2, fixedRWTimeout ?? remainingSeconds())
            let frameRWMicros = Int(frameRWTimeout * 1_000_000)
            let arguments = remoteFrameArguments(address: address, seconds: seconds, info: info,
                                                 rwTimeoutMicroseconds: frameRWMicros,
                                                 singleDecoderThread: singleDecoderThread)
            switch await readFrameDetailed(arguments: arguments, info: info, ffmpeg: ffmpeg, timeout: frameTimeout) {
            case .frame(let frame):
                frames[index] = frame
                // A good drive frame is enough. Avoid a second seek and its transfer altogether.
                let outcome = select(positions: positions, frames: frames, handling: handling)
                if outcome.choice != nil { return (outcome, nil) }
            case .timedOut:
                if retrySecondPositionOnlyAfterScoredRejection {
                    return (.none(reason: "drive sample timed out", candidates: []), .timedOut)
                }
            case .failed:
                // Only try the second position when the first position produced a decoded frame that
                // the scorer rejected (black, white, flat); never issue a second far seek after a stall
                // or read failure.
                if retrySecondPositionOnlyAfterScoredRejection {
                    let partial = select(positions: positions, frames: frames, handling: handling)
                    return (partial, partial.choice == nil ? .unavailable : nil)
                }
            }
        }
        let final = select(positions: positions, frames: frames, handling: handling)
        return (final, final.choice == nil ? .unavailable : nil)
    }

    private static func sampleCachedAddress(_ address: String, covered: [Range<Int64>], totalLength: Int64,
                                            ffprobe: URL, ffmpeg: URL, timeout: TimeInterval) async -> PosterFrameOutcome {
        let rwMicros = Int(min(8.0, max(0.2, timeout)) * 1_000_000)
        let probeTimeout = min(8.0, max(0.2, timeout))
        let frameTimeout = min(3.0, max(0.2, timeout))
        guard let result = try? await BackendProcess.run(executable: ffprobe,
                                                         arguments: remoteProbeArguments(address: address, rwTimeoutMicroseconds: rwMicros),
                                                         timeout: probeTimeout, outputLimit: 256 * 1024),
              result.status == 0, let info = parseProbe(result.stdout) else {
            return .none(reason: "cached video probe failed", candidates: [])
        }
        guard !info.isUnrenderable else { return .none(reason: "dolby vision profile 5", candidates: []) }
        let positions = RemoteCacheCoverage.candidatePositions(duration: info.duration, covered: covered, totalLength: totalLength)
        guard !positions.isEmpty else {
            return .none(reason: "cached bytes do not cover a sample position", candidates: [])
        }
        let handling: PosterFrameHandling = info.hdrTransfer.map { .toneMapped($0) } ?? .sdr
        var frames: [Int: RGBFrame] = [:]
        for (index, seconds) in positions.enumerated() {
            if Task.isCancelled { break }
            let arguments = remoteFrameArguments(address: address, seconds: seconds, info: info, rwTimeoutMicroseconds: rwMicros)
            if let frame = await readFrame(arguments: arguments, info: info, ffmpeg: ffmpeg, timeout: frameTimeout) {
                frames[index] = frame
                let outcome = select(positions: positions, frames: frames, handling: handling)
                if outcome.choice != nil { return outcome }
            }
        }
        return select(positions: positions, frames: frames, handling: handling)
    }

    // Only self-contained formats are admitted, so an input playlist cannot open a second address.
    // Disable the inherited HTTP proxy for the loopback client and keep tool diagnostics quiet.
    private static func remoteInputOptions(rwTimeoutMicroseconds: Int = 3_000_000) -> [String] {
        [
            "-protocol_whitelist", "http,tcp",
            "-format_whitelist", safeContainerFormatWhitelist,
            "-http_proxy", "", "-icy", "0", "-rw_timeout", String(rwTimeoutMicroseconds), "-request_size", "524288",
            "-probesize", "524288", "-analyzeduration", "1000000",
        ]
    }

    static func remoteProbeArguments(address: String, rwTimeoutMicroseconds: Int = 3_000_000) -> [String] {
        probeArguments(input: address, options: remoteInputOptions(rwTimeoutMicroseconds: rwTimeoutMicroseconds), logLevel: "quiet")
    }

    static func remoteFrameArguments(address: String, seconds: Double, info: PosterVideoInfo,
                                     rwTimeoutMicroseconds: Int = 3_000_000,
                                     singleDecoderThread: Bool = false) -> [String] {
        var options = ["-noaccurate_seek"]
        if singleDecoderThread { options += ["-threads", "1"] }
        options += remoteInputOptions(rwTimeoutMicroseconds: rwTimeoutMicroseconds)
        return frameArguments(input: address, seconds: seconds, info: info,
                              options: options,
                              logLevel: "quiet")
    }
}

/// Pure range-coverage helpers for B6 (cached-bytes frame sampling).
enum RemoteCacheCoverage {
    /// Minimum leading bytes needed so ffprobe can read container headers without triggering a fetch.
    static let minimumProbeBytes: Int64 = 64 * 1024

    static func coversInitialRange(_ ranges: [Range<Int64>], totalLength: Int64) -> Bool {
        guard totalLength > 0, let first = ranges.first, first.lowerBound == 0 else { return false }
        return first.upperBound >= min(totalLength, minimumProbeBytes)
    }

    static func covers(offset: Int64, in ranges: [Range<Int64>]) -> Bool {
        ranges.contains { $0.lowerBound <= offset && offset < $0.upperBound }
    }

    /// Candidate timestamps (seconds) whose estimated byte offsets lie inside `covered`.
    static func candidatePositions(duration: Double, covered: [Range<Int64>], totalLength: Int64) -> [Double] {
        guard totalLength > 0, !covered.isEmpty else { return [] }
        guard duration > 0.5 else {
            return coversInitialRange(covered, totalLength: totalLength) ? [0.5] : []
        }
        var chosen: [Double] = []
        for fraction in [0.12, 0.45] {
            let offset = Int64(Double(totalLength) * fraction)
            if covers(offset: offset, in: covered) {
                chosen.append(duration * fraction)
            }
        }
        if !chosen.isEmpty { return chosen }
        // Fallback: if the user cached a contiguous prefix (e.g. first 5-10% of a long film) or a
        // middle range, pick the midpoint of the largest covered range that is at least 1 block wide.
        if let best = covered.max(by: { ($0.upperBound - $0.lowerBound) < ($1.upperBound - $1.lowerBound) }),
           best.upperBound - best.lowerBound >= min(totalLength, minimumProbeBytes) {
            let midpoint = Double(best.lowerBound + (best.upperBound - best.lowerBound) / 2) / Double(totalLength)
            let seconds = max(0.25, min(duration - 0.1, duration * midpoint))
            if seconds.isFinite && seconds >= 0 { chosen.append(seconds) }
        }
        return chosen
    }
}
