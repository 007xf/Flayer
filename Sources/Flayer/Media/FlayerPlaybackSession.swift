import Foundation

public struct FlayerSessionSnapshot: Sendable {
    /// Original file/page identity. CDN URLs and authentication headers stay in memory.
    public let originalURL: URL?
    public let title: String
    public let quality: String?
    public let provider: LiveProvider?
    public let resolving: Bool
    public let recoveryAttempts: Int
    public let warnings: [String]
    public let playback: MPVPlaybackSnapshot
}

/// Frontend-independent player coordinator. A webpage becomes a resolver result,
/// then a native libmpv task. Claude can bind this actor to a redesigned window.
/// No playlist/history persistence of expiring stream URLs occurs here.
public actor FlayerPlaybackSession {
    public let engine: MPVBackend
    public let resolver: LiveResolver
    private var generation: UInt64 = 0
    private var originalURL: URL?
    private var resolution: LiveResolution?
    private var selected: LiveVariant?
    private var title = ""
    private var resolving = false
    private var warnings: [String] = []
    private var recoveryAttempts = 0
    private var desiredPlaying = true
    private var activeNativeGeneration: UInt64?
    private var watchdog: Task<Void, Never>?
    private var qualityPolicy = LiveQualityPolicy(allowedTransports: [.hls, .http, .flv, .dash])

    public init(configuration: MPVBackendConfiguration = .init(), resolver: LiveResolver = .init()) throws {
        self.engine = try MPVBackend(configuration: configuration)
        self.resolver = resolver
    }
    deinit { watchdog?.cancel() }

    public func open(_ text: String, autoplay: Bool = true,
                     policy: LiveQualityPolicy = .init(allowedTransports: [.hls, .http, .flv, .dash])) async throws {
        generation &+= 1
        let token = generation
        do { try await openCurrent(text, autoplay: autoplay, policy: policy, token: token) }
        catch {
            if token == generation {
                resolving = false
                if let native = activeNativeGeneration { _ = await engine.stopIfGeneration(native) }
            }
            throw error
        }
    }

    private func openCurrent(_ text: String, autoplay: Bool, policy: LiveQualityPolicy, token: UInt64) async throws {
        watchdog?.cancel(); watchdog = nil
        activeNativeGeneration = nil
        recoveryAttempts = 0; warnings = []; selected = nil; resolution = nil
        desiredPlaying = autoplay
        resolving = true; qualityPolicy = policy
        defer { if token == generation { resolving = false } }
        // Stop old content before resolution, so a slow web request cannot keep it playing.
        try await engine.stop()
        try check(token)
        var trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        // A shared sentence gives its web address.
        switch LinkExtractor.target(of: trimmed) {
        case .address(let found): trimmed = found.absoluteString
        case .refused(let error): throw error
        case .other: break
        }
        let url: URL
        if trimmed.hasPrefix("/") || trimmed.hasPrefix("~") {
            url = URL(fileURLWithPath: (trimmed as NSString).expandingTildeInPath)
        } else if let parsed = URL(string: trimmed), parsed.scheme != nil { url = parsed }
        else { throw MPVBackendError.invalidInput(FL("请输入媒体文件路径或完整网址")) }
        originalURL = url; title = url.isFileURL ? url.lastPathComponent : (url.host ?? FL("在线媒体"))
        if url.isFileURL {
            guard FileManager.default.fileExists(atPath: url.path) else { throw MPVBackendError.invalidInput(FL("媒体文件不存在")) }
            let native = try await engine.load(url: url, autoplay: autoplay)
            try check(token)
            activeNativeGeneration = native
            try await engine.waitUntilReady()
            try check(token)
            return
        }
        if ["http", "https"].contains(url.scheme?.lowercased() ?? "") {
            let parsed: LiveInput
            do { parsed = try LiveURLPolicy.classify(trimmed) }
            catch LiveResolverError.unsupportedPlatform {
                warnings = [FL("此地址未识别为直播平台，按直接媒体地址尝试。")]
                let native = try await engine.load(url: url, autoplay: autoplay)
                try check(token); activeNativeGeneration = native
                try await engine.waitUntilReady(); try check(token)
                return
            }
            let result = try await resolver.resolve(input: trimmed, policy: policy)
            try check(token)
            resolution = result; warnings = result.warnings
            title = result.title
            let ordered = rankedVariants(result)
            try await loadFirstAvailable(ordered, autoplay: autoplay, token: token)
            if case .webpage = parsed { startWatchdog(token: token) }
        } else {
            let native = try await engine.load(url: url, autoplay: autoplay)
            try check(token)
            activeNativeGeneration = native
            try await engine.waitUntilReady()
            try check(token)
        }
    }

    public func play() async throws { try await engine.play(); desiredPlaying = true }
    public func pause() async throws { try await engine.pause(); desiredPlaying = false }
    public func seek(to seconds: Double) async throws { try await engine.seek(to: seconds) }
    public func stop() async throws {
        generation &+= 1; resolving = false
        watchdog?.cancel(); watchdog = nil
        selected = nil; resolution = nil; originalURL = nil; title = ""; warnings = []
        try await engine.stop()
    }
    public func close() async {
        generation &+= 1; watchdog?.cancel(); watchdog = nil
        resolution = nil; selected = nil; originalURL = nil; resolving = false
        await engine.close()
    }
    public func snapshot() async -> FlayerSessionSnapshot {
        while true {
            let token = generation
            let playback = await engine.playbackSnapshot()
            if token != generation { continue }
            return FlayerSessionSnapshot(originalURL: originalURL, title: title, quality: selected?.label,
                provider: resolution?.provider, resolving: resolving, recoveryAttempts: recoveryAttempts,
                warnings: warnings, playback: playback)
        }
    }
    public func frame() async throws -> MPVSoftwareFrame? { try await engine.softwareFrame() }

    /// A UI may subscribe once and cancel when its window closes. Track data and
    /// buffering state come from libmpv; no UI framework is required by this actor.
    public func snapshots(interval: TimeInterval = 0.25) -> AsyncStream<FlayerSessionSnapshot> {
        let delay = UInt64(max(0.05, min(5, interval.isFinite ? interval : 0.25)) * 1_000_000_000)
        return AsyncStream(bufferingPolicy: .bufferingNewest(1)) { continuation in
            let task = Task { [weak self] in
                while !Task.isCancelled {
                    guard let self else { break }
                    continuation.yield(await self.snapshot())
                    do { try await Task.sleep(nanoseconds: delay) } catch { break }
                }
                continuation.finish()
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    /// Retry a failed/expired signed URL by re-resolving the original page.
    /// Recovery is bounded to three page refreshes for this open operation.
    public func recover() async throws {
        guard !resolving else { throw MPVBackendError.operation(FL("直播解析仍在进行")) }
        guard let previous = resolution, case .webpage = previous.input else {
            throw MPVBackendError.invalidInput(FL("当前播放任务没有可重新解析的直播网页"))
        }
        guard recoveryAttempts < 3 else { throw MPVBackendError.operation(FL("直播自动恢复已达到三次上限，请重新打开直播间")) }
        let token = generation
        recoveryAttempts += 1; resolving = true
        defer { if token == generation { resolving = false } }
        let refreshed = try await resolver.refresh(previous, policy: qualityPolicy)
        try check(token)
        resolution = refreshed; warnings = refreshed.warnings; title = refreshed.title
        do { try await loadFirstAvailable(rankedVariants(refreshed), autoplay: desiredPlaying, token: token) }
        catch {
            if token == generation, let native = activeNativeGeneration {
                _ = await engine.stopIfGeneration(native)
                selected = nil
            }
            throw error
        }
    }

    private func rankedVariants(_ result: LiveResolution) -> [LiveVariant] {
        var pending = result.variants, ranked: [LiveVariant] = []
        while let next = try? qualityPolicy.select(from: pending) {
            ranked.append(next)
            pending.removeAll { $0.id == next.id && $0.url == next.url }
        }
        return Array(ranked.prefix(4))
    }
    private func loadFirstAvailable(_ variants: [LiveVariant], autoplay: Bool, token: UInt64) async throws {
        var last: Error = LiveResolverError.noPlayableVariants
        for variant in variants {
            try check(token)
            do {
                let native = try await engine.load(url: variant.url, headers: variant.headers, autoplay: autoplay)
                try check(token)
                activeNativeGeneration = native
                try await engine.waitUntilReady(timeout: 15)
                try check(token)
                selected = variant
                return
            } catch {
                try check(token)
                if error is CancellationError { throw error }
                last = error
                warnings.append(FL("一个候选线路无法开始播放，已尝试下一候选。"))
            }
        }
        throw last
    }
    private func check(_ token: UInt64) throws {
        try Task.checkCancellation()
        guard token == generation else { throw MPVBackendError.superseded }
    }
    private func startWatchdog(token: UInt64) {
        watchdog = Task { [weak self] in
            while !Task.isCancelled {
                do { try await Task.sleep(nanoseconds: 1_000_000_000) } catch { return }
                guard let self else { return }
                if !(await self.checkPlaybackHealth(token: token)) { return }
            }
        }
    }
    private func checkPlaybackHealth(token: UInt64) async -> Bool {
        guard token == generation else { return false }
        let current = await engine.playbackSnapshot()
        guard token == generation else { return false }
        guard !resolving, current.state == .failed else { return current.state != .closed }
        if recoveryAttempts >= 3 { warnings.append(FL("自动恢复次数已用完，请重新打开原直播网页。")); return false }
        do { try await recover(); return true }
        catch is CancellationError { return false }
        catch {
            guard token == generation else { return false }
            warnings.append(FL("重新解析暂未成功；将按恢复上限重试。"))
            return recoveryAttempts < 3
        }
    }
}
