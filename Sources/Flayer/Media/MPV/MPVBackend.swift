import Foundation
import CFlayerMPV
import MachO
import CoreGraphics
import ImageIO
import UniformTypeIdentifiers

public enum MPVRenderMode: String, Sendable { case software, openGL }

public enum PlaybackSeekPrecision: Equatable, Sendable {
    case exact
    case keyframe
}

public final class MPVPropertyTransactionFence: @unchecked Sendable {
    private let lock = NSLock()
    private var cancelled = false
    public init() {}
    public func cancel() { lock.lock(); cancelled = true; lock.unlock() }
    public var isCancelled: Bool { lock.lock(); defer { lock.unlock() }; return cancelled }
}

public enum MPVPropertyMutation: Sendable, Equatable {
    case string(String, String), number(String, Double), flag(String, Bool), strings(String, [String])
    public var name: String {
        switch self { case .string(let name, _), .number(let name, _), .flag(let name, _), .strings(let name, _): return name }
    }
}

public struct MPVNativePropertySnapshot: Sendable {
    public let generation: UInt64
    public let values: [String: MPVPropertyValue]
    public let strings: [String: String]
}

public struct MPVBackendConfiguration: Sendable {
    public var renderMode: MPVRenderMode
    public var hardwareDecoding: Bool
    public var libraryPath: String?
    public var audioEnabled: Bool
    public var frameWidth: Int
    public var frameHeight: Int
    /// Scaler options applied at initialisation (the same ones a run-time tier switch writes).
    public var videoQuality: MPVVideoQualityPreset
    /// Experimental: a float CGL framebuffer so mpv can write PQ/HLG for EDR output.
    /// Fixed for the backend's lifetime; off keeps the 8-bit RGBA path unchanged.
    public var floatFramebuffer: Bool
    /// Tests only: CGL "refuses" the float context, exercising the 8-bit fallback.
    var refusesFloatContext = false
    /// Where mpv writes its own verbose log. nil falls back to the FLAYER_MPV_LOG_FILE environment
    /// variable; an explicit path lets a test enable the log for one backend without changing the
    /// environment that every other test in the process reads.
    public var logFile: String?
    // Relative waits and position throttling must not observe changes to calendar time.
    var monotonicNow: @Sendable () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }
    var initialVolume = 100.0
    var initiallyMuted = false
    public init(libraryPath: String? = nil, audioEnabled: Bool = true,
                frameWidth: Int = 960, frameHeight: Int = 540,
                renderMode: MPVRenderMode = .software, hardwareDecoding: Bool = true,
                videoQuality: MPVVideoQualityPreset = .balanced, floatFramebuffer: Bool = false) {
        self.renderMode = renderMode; self.hardwareDecoding = hardwareDecoding
        self.libraryPath = libraryPath; self.audioEnabled = audioEnabled
        self.frameWidth = frameWidth; self.frameHeight = frameHeight
        self.videoQuality = videoQuality; self.floatFramebuffer = floatFramebuffer
    }
}

public enum MPVBackendError: LocalizedError, Sendable {
    case unavailable(String), operation(String), invalidInput(String), closed, superseded, timedOut
    public var errorDescription: String? {
        switch self {
        case .unavailable(let text): return FL("libmpv 不可用：\(text)")
        case .operation(let text): return FL("libmpv：\(text)")
        case .invalidInput(let text): return text
        case .closed: return FL("播放内核已关闭")
        case .superseded: return FL("播放请求已被后续操作替换")
        case .timedOut: return FL("等待播放内核响应超时")
        }
    }
}

public struct MPVTrack: Sendable, Equatable, Identifiable {
    public let id: Int
    public let kind: String
    public let title: String
    public let language: String
    public let codec: String
    public let selected: Bool
    public let external: Bool
    public let isDefault: Bool
    public let forced: Bool
    public let ffIndex: Int?
    public let externalFilename: String?
    public let width: Int?
    public let height: Int?
    public let channels: Int?
    /// Dolby Vision profile from the stream's configuration record (5, 7, 8…); nil when none.
    public var dolbyVisionProfile: Int? = nil
    var hearingImpaired = false
    var visualImpaired = false
}

public struct MPVChapter: Sendable, Equatable, Identifiable {
    public let id: Int
    public let title: String
    public let time: Double
}

/// Stored by the backend actor for the lifetime of one observed chapter-list value. Never
/// cache translated fallback titles: per-task language/catalog overrides can differ between reads.
struct MPVObservedChapters {
    private let base: [MPVChapter]
    private let untitled: [Int]

    init(_ value: MPVPropertyValue = .null) {
        var missing: [Int] = []
        base = (value.items ?? []).enumerated().map { index, item in
            let title = item["title"].text
            if title == nil { missing.append(index) }
            return MPVChapter(id: index, title: title ?? "", time: item["time"].double ?? 0)
        }
        untitled = missing
    }

    func snapshot() -> [MPVChapter] {
        guard !untitled.isEmpty else { return base }
        var result = base
        for index in untitled {
            result[index] = MPVChapter(id: index, title: FL("章节 \(index + 1)"), time: base[index].time)
        }
        return result
    }
}

public struct MPVPlaybackSnapshot: Sendable, Equatable {
    public enum State: String, Sendable { case idle, loading, playing, paused, ended, failed, closed }
    public let state: State
    public let generation: UInt64
    public let title: String
    public let position: Double
    public let duration: Double
    public let seekable: Bool
    public let buffering: Bool
    public let volume: Double
    public let rate: Double
    public let width: Int
    public let height: Int
    public let tracks: [MPVTrack]
    public let chapters: [MPVChapter]
    public let error: String?
    public let renderer: String
    public let nativeIdle: Bool
    public let muted: Bool
    public let cacheBufferingPercent: Double?
    public let cacheSeconds: Double?
    public let downloadBytesPerSecond: Double?
    public let bufferedRanges: [ClosedRange<Double>]
    public let hardwareDecoder: String
    public let videoCodec: String?
    public let videoProfile: String?
    public let bitDepth: Int?
    public let colorPrimaries: String?
    public let transferFunction: String?
    public let audioCodec: String?
    public let audioChannels: Int?
    public let audioSampleRate: Int?
    public let subtitleDelay: Double
    public let audioDelay: Double
    public let abLoopStart: Double?
    public let abLoopEnd: Double?
    public let chapterIndex: Int?
    public let secondarySubtitleID: Int?
    public let displayFPS: Double?
    public let droppedFrames: Int
    public let decoderDroppedFrames: Int
    public let avSyncSeconds: Double?
    public let videoBitrate: Double?
    public let audioBitrate: Double?
    public let forwardCacheBytes: Int64?
    public let rawInputBytesPerSecond: Double?
    public let fileSizeBytes: Int64?
    public let cacheEOF: Bool
    /// An absent chapter-list property is not evidence that a file contains zero chapters.
    var didReadChapters = false
}

public struct MPVSoftwareFrame: Sendable {
    public let width: Int
    public let height: Int
    public let revision: Int64
    public let rgba: Data
    /// What the pixels encode: PQ/HLG while mpv writes BT.2100 targets (the PNG is tagged so).
    public var encoding: MPVLayerOutput = .sdr

    public func writePNG(to url: URL) throws {
        guard url.isFileURL, let provider = CGDataProvider(data: rgba as CFData),
              let image = CGImage(width: width, height: height, bitsPerComponent: 8,
                                  bitsPerPixel: 32, bytesPerRow: width * 4,
                                  space: encoding.colorSpace ?? CGColorSpaceCreateDeviceRGB(),
                                  bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue),
                                  provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent),
              let destination = CGImageDestinationCreateWithURL(url as CFURL, UTType.png.identifier as CFString, 1, nil)
        else { throw MPVBackendError.operation(FL("无法创建 PNG 截图")) }
        CGImageDestinationAddImage(destination, image, nil)
        guard CGImageDestinationFinalize(destination) else { throw MPVBackendError.operation(FL("PNG 写入失败")) }
    }
}

/// Optional, dynamically loaded native libmpv core. Client calls are actor
/// serialized; CFlayerMPV continuously services software rendering on a separate
/// pthread, as required by libmpv's render/client deadlock rules. This is a real
/// software display surface, not a Metal/HDR-output implementation.
public actor MPVBackend {
    public static let defaultLibraryCandidates = [
        Bundle.main.bundleURL.appendingPathComponent("Contents/Frameworks/libmpv.2.dylib").path,
        Bundle.main.bundleURL.appendingPathComponent("Contents/Frameworks/libmpv.dylib").path,
        "/opt/homebrew/lib/libmpv.2.dylib", "/opt/homebrew/lib/libmpv.dylib",
        "/usr/local/lib/libmpv.2.dylib", "/usr/local/lib/libmpv.dylib"
    ]
    static let defaultUserAgent = "Flayer/" + ((Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String) ?? AppInfo.version)

    // The project-bundled OpenSSL runtime can have a build-machine default CA directory.
    // Do not replace the trust source of third-party runtimes or an explicitly configured OpenSSL.
    static func bundledFallbackCA(library: URL, frameworks: URL?, hasTrustOverride: Bool,
                                  isReadable: (String) -> Bool) -> String? {
        let path = "/etc/ssl/cert.pem"
        guard !hasTrustOverride, let frameworks,
              library.resolvingSymlinksInPath().deletingLastPathComponent().standardizedFileURL.path == frameworks.resolvingSymlinksInPath().standardizedFileURL.path,
              isReadable(path) else { return nil }
        return path
    }

    public let libraryPath: String
    public let configuration: MPVBackendConfiguration
    private var handle: OpaquePointer?
    private var stagedSubtitles: [String: StagedSubtitleFile] = [:]
    public nonisolated let renderer: MPVRenderer
    private var eventSignal: MPVCallbackSignal?
    private var properties: [String: MPVPropertyValue] = [:]
    // Immutable value storage shared with snapshots; replaced only when the native list changes.
    private var observedTracks: [MPVTrack] = []
    private var observedChapters = MPVObservedChapters()
    private var eventContinuations: [UUID: AsyncStream<MPVBackendEvent>.Continuation] = [:]
    private var snapshotContinuations: [UUID: AsyncStream<MPVPlaybackSnapshot>.Continuation] = [:]
    private var lastPublishedSnapshot: MPVPlaybackSnapshot?
    private var lastPositionPublication: TimeInterval?
    private var deferredPublication: Task<Void, Never>?
    private var pumpStarted = false
    private var generation: UInt64 = 0
    private var propertyTransactionRevisions: [String: UInt64] = [:]
    private var readyGeneration: UInt64?
    private var commandID: UInt64 = 0
    private struct PendingCommand {
        let continuation: CheckedContinuation<Void, Error>
        let timeout: Task<Void, Never>
        func finish(_ result: Result<Void, Error>) {
            timeout.cancel()
            continuation.resume(with: result)
        }
    }
    private var pending: [UInt64: PendingCommand] = [:]
    var outstandingCommandDeadlines: Int { pending.count }
    // Deterministic seam for deadline lifetime. Production defaults to a cancellable 20s sleep.
    var commandDeadlineSleep: @Sendable () async throws -> Void = { try await Task.sleep(nanoseconds: 20_000_000_000) }
    func setCommandDeadlineSleep(_ sleep: @escaping @Sendable () async throws -> Void) { commandDeadlineSleep = sleep }
    private var pendingArtworkFrame: (id: UInt64, continuation: CheckedContinuation<RGBFrame?, Never>)?
    private var state: MPVPlaybackSnapshot.State = .idle
    private var sourceURL: URL?
    private var networkCacheAtOpen: (policy: MPVNetworkCachePolicy, directory: URL)?
    private var bitrateCacheAtOpen: MPVCacheBudgetRefinement?
    private var usesRemoteFileOptions = false
    private var commandObserver: (@Sendable ([String]) -> Void)?
    private var desiredAutoplay = true
    private var openingPlaybackIntent: PlaybackOpenIntent?
    private var playbackHold: (direction: FlayerHoldDirection, savedRate: Double)?
    private var activeEntry: Int64?
    /// Native path of the entry setPreload appended after the current file.
    private var preloadedAddress: String?
    /// mpv waits at this hook before every file start until the pump answers, so it is
    /// installed only once preload is used: then a file nobody asked for is stopped
    /// before it opens instead of being caught after it already plays.
    private var startHookInstalled = false
    private var failure: String?
    private var initialFrameRevision: Int64 = 0
    /// A fonts folder the last lookup skipped for exceeding the size cap; the owner reports it once.
    private var skippedFontsDirectory: URL?

    public init(configuration: MPVBackendConfiguration = .init()) throws {
        guard (16...4096).contains(configuration.frameWidth), (16...4096).contains(configuration.frameHeight) else {
            throw MPVBackendError.invalidInput(FL("软件帧尺寸必须在 16 到 4096 之间"))
        }
        self.configuration = configuration
        let candidates = configuration.libraryPath.map { [$0] } ?? Self.defaultLibraryCandidates
        var opened: OpaquePointer?
        var selected = ""
        var errors: [String] = []
        for candidate in candidates {
            var message = [CChar](repeating: 0, count: 2048)
            opened = candidate.withCString { flayer_mpv_open($0, &message, message.count) }
            if opened != nil { selected = candidate; break }
            errors.append("\(candidate): \(String(cString: message))")
        }
        guard let opened else { throw MPVBackendError.unavailable(errors.joined(separator: "\n")) }
        do {
            for (key, value) in [
                ("config", "no"), ("load-scripts", "no"), ("ytdl", "no"),
                ("terminal", "no"), ("input-default-bindings", "no"),
                ("input-vo-keyboard", "no"), ("osc", "no"), ("osd-level", "0"),
                ("vo", "libmpv"), ("hwdec", MPVDecoderPolicy.hwdec(enabled: configuration.hardwareDecoding, renderMode: configuration.renderMode, needsSoftwareFrames: false)), ("volume-max", "200"), ("idle", "yes"),
                ("volume", String(configuration.initialVolume)), ("mute", configuration.initiallyMuted ? "yes" : "no"),
                ("keep-open", "always"), ("pause", "yes"), ("network-timeout", "15"),
                ("tls-verify", "yes"), ("audio-client-name", "Flayer"), ("sub-auto", "no")
            ] {
                let status = flayer_mpv_option(opened, key, value)
                guard status >= 0 else { throw MPVBackendError.operation(FL("初始化选项 \(key): \(String(cString: flayer_mpv_error(opened, status)))")) }
            }
            let env = ProcessInfo.processInfo.environment
            let hasTrustOverride = ["SSL_CERT_FILE", "SSL_CERT_DIR", "OPENSSL_CONF"].contains { !(env[$0] ?? "").isEmpty }
            if let ca = Self.bundledFallbackCA(library: URL(fileURLWithPath: selected),
                                               frameworks: Bundle.main.privateFrameworksURL,
                                               hasTrustOverride: hasTrustOverride,
                                               isReadable: FileManager.default.isReadableFile(atPath:)) {
                let key = "tls-ca-file"
                let status = flayer_mpv_option(opened, key, ca)
                guard status >= 0 else { throw MPVBackendError.operation(FL("初始化选项 \(key): \(String(cString: flayer_mpv_error(opened, status)))")) }
            }
            if !configuration.audioEnabled { _ = flayer_mpv_option(opened, "ao", "null") }
            for (key, value) in configuration.videoQuality.initOptions {
                let status = flayer_mpv_option(opened, key, value)
                guard status >= 0 else { throw MPVBackendError.operation(FL("初始化选项 \(key): \(String(cString: flayer_mpv_error(opened, status)))")) }
            }
            // Opt-in diagnostics: FLAYER_MPV_LOG_FILE=/path/mpv.log writes mpv's own verbose log.
            if let log = configuration.logFile ?? ProcessInfo.processInfo.environment["FLAYER_MPV_LOG_FILE"], log.hasPrefix("/"), !log.contains("\0") {
                _ = flayer_mpv_option(opened, "log-file", log)
            }
            let glFlags = (configuration.floatFramebuffer ? FLAYER_MPV_GL_FLOAT : 0) | (configuration.refusesFloatContext ? FLAYER_MPV_GL_REFUSE_FLOAT_CONTEXT : 0)
            let result = configuration.renderMode == .openGL ? flayer_mpv_initialize_gl_ex(opened, glFlags) : flayer_mpv_initialize(opened, Int32(configuration.frameWidth), Int32(configuration.frameHeight))
            guard result >= 0 else { throw MPVBackendError.operation(String(cString: flayer_mpv_error(opened, result))) }
        } catch { flayer_mpv_close(opened); throw error }
        self.handle = opened; self.libraryPath = selected
        self.renderer = MPVRenderer(pointer: opened, mode: configuration.renderMode)
    }

    deinit { deferredPublication?.cancel(); if let handle { flayer_mpv_close(handle) } }

    /// `startPosition` opens the file at that time (a per-file option, so the next file starts
    /// from its own beginning): a stream is fetched from there instead of from its start.
    @discardableResult
    public func load(url: URL, headers: [String: String] = [:], autoplay: Bool = true, startPosition: Double? = nil) async throws -> UInt64 {
        try await load(url: url, headers: headers, autoplay: autoplay, startPosition: startPosition, openingPlaybackIntent: nil)
    }

    @discardableResult
    func load(url: URL, headers: [String: String], autoplay: Bool, startPosition: Double? = nil,
              networkCache: MPVNetworkCachePolicy.Source = .unchanged,
              confirmedDirectLive: Bool = false, estimatedBitrateBitsPerSecond: Double? = nil,
              openingPlaybackIntent intent: PlaybackOpenIntent?) async throws -> UInt64 {
        guard url.isFileURL || ["https", "http", "rtsp", "rtmp", "rtmps", "srt", "udp", "rtp", "ftp", "ftps", "sftp", "dav", "davs", "av", "bd", "bluray"].contains(url.scheme?.lowercased() ?? "") else {
            throw MPVBackendError.invalidInput(FL("不支持的媒体地址协议"))
        }
        // Device/disc URLs carry raw names and paths (av://avfoundation:FaceTime HD Camera, bd://longest//Volumes/X).
        let raw = ["av", "bd", "bluray"].contains(url.scheme?.lowercased() ?? "")
        var address = url.isFileURL ? url.path : (raw ? (url.absoluteString.removingPercentEncoding ?? url.absoluteString) : url.absoluteString)
        if ["ftp", "ftps"].contains(url.scheme?.lowercased() ?? "") { address = try Self.ftpMediaAddress(url) }
        let headerTokens = CharacterSet(charactersIn: "!#$%&'*+-.^_`|~0123456789abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ")
        let validHeaders = headers.allSatisfy { key, value in
            !key.isEmpty && key.unicodeScalars.allSatisfy(headerTokens.contains) &&
                value.unicodeScalars.allSatisfy { $0.value >= 32 && $0.value != 127 }
        }
        guard !address.contains("\0"), validHeaders,
              Set(headers.keys.map { $0.lowercased() }).count == headers.count else {
            throw MPVBackendError.invalidInput(FL("媒体地址或请求头包含无效字符"))
        }
        try requireOpen()
        let start = startPosition.flatMap { $0.isFinite && $0 > 0 ? $0 : nil }
        if start == nil, url.isFileURL, headers.isEmpty, preloadedAddress == address,
           let token = try await adoptPreloaded(url, address: address, autoplay: autoplay, openingPlaybackIntent: intent) {
            return token
        }
        advanceGeneration(); let token = generation
        openingPlaybackIntent = intent
        state = .loading; failure = nil; sourceURL = nil; activeEntry = nil; preloadedAddress = nil
        startPump()
        do {
            try Task.checkCancellation()
            try await command(["stop"])
            guard generation == token else { throw MPVBackendError.superseded }
            try setString("ab-loop-a", "no"); try setString("ab-loop-b", "no")
            let ordinary = headers.filter { !["user-agent", "referer"].contains($0.key.lowercased()) }
            try setStringList("http-header-fields", ordinary.sorted { $0.key < $1.key }.map { "\($0.key): \($0.value)" })
            try setString("user-agent", headers.first { $0.key.lowercased() == "user-agent" }?.value ?? Self.defaultUserAgent)
            try setString("referrer", headers.first { $0.key.lowercased() == "referer" }?.value ?? "")
            try setString("sub-fonts-dir", fontsDirectory(near: url.isFileURL ? [url] : [])?.path ?? "")
            initialFrameRevision = frameRevision()
            desiredAutoplay = intent?.wantsPlayback ?? autoplay
            try setFlag("pause", !desiredAutoplay)
            sourceURL = url
            var fileOptions: [String] = []
            let availableMemory = MPVNetworkCachePolicy.availableMemory()
            let isHTTP = MPVNetworkCachePolicy.isHTTP(url)
            if networkCache != .unchanged,
               let policy = MPVNetworkCachePolicy(source: networkCache, availableMemory: availableMemory,
                                                  isHTTP: isHTTP,
                                                  estimatedBitrateBitsPerSecond: estimatedBitrateBitsPerSecond) {
                fileOptions = policy.loadOptions
                if networkCache == .cachedRemoteFile {
                    bitrateCacheAtOpen = MPVCacheBudgetRefinement(generation: token, applied: policy,
                                                                  availableMemory: availableMemory, isHTTP: isHTTP)
                }
                if networkCache == .remoteFile, let directory = MPVNetworkCacheSession.app.directory {
                    networkCacheAtOpen = (policy, directory)
                    let path = directory.path
                    // mpv's fixed-length quote syntax protects a comma or percent in a user's path.
                    fileOptions += ["demuxer-cache-dir=%\(path.utf8.count)%\(path)", "demuxer-cache-unlink-files=immediate"]
                }
            }
            if MPVNetworkCachePolicy.usesExtendedNetworkTimeout(url: url, source: networkCache) {
                usesRemoteFileOptions = true
                fileOptions.append("network-timeout=\(Int(MPVNetworkCachePolicy.remoteFileNetworkTimeout))")
            }
            // Only a confirmed direct live GET may restart a non-seekable stream. A finite VOD
            // must never restart from byte zero, and a drive/cache proxy owns its own retries.
            if confirmedDirectLive, isHTTP, networkCache == .unchanged,
               !["m3u", "m3u8", "mpd"].contains(url.pathExtension.lowercased()),
               nativeValue("curl-enabled").bool != true {
                // 0.41 uses FFmpeg. 0.42+ can select curl instead, where lavf HTTP
                // options are ineffective. Keep the user's transport and its trust defaults.
                // FFmpeg lumps TLS failures together with initial TCP errors. Keep that retry off:
                // only match 5xx on open, honor Retry-After, never retry 4xx, never retry normal EOF.
                // -add keeps unrelated stream options; quote the nested comma-separated map.
                let retry = "reconnect=1,reconnect_streamed=1,reconnect_on_http_error=5xx,reconnect_max_retries=1,reconnect_delay_max=2,reconnect_delay_total_max=2"
                fileOptions.append("stream-lavf-o-add=%\(retry.utf8.count)%\(retry)")
            }
            if let start { fileOptions.append("start=" + String(format: "%.3f", start)) }
            // loadfile <url> <flags> <index> <options>; the index applies to insertions only.
            try await command(["loadfile", address, "replace"] + (fileOptions.isEmpty ? [] : ["-1", fileOptions.joined(separator: ",")]))
            guard generation == token else { throw MPVBackendError.superseded }
            try Task.checkCancellation()
        } catch {
            if generation == token {
                if error is CancellationError {
                    advanceGeneration(); sourceURL = nil; activeEntry = nil; state = .idle
                    submitUntracked(["stop"])
                }
                else { state = .failed; failure = error.localizedDescription }
            }
            throw error
        }
        return token
    }

    /// 无缝播放 › 预读. Keeps mpv's native playlist as [current, next] so
    /// prefetch-playlist opens `next` while the current file is ending. Only
    /// local files qualify: headers and proxy are per-open settings. mpv runs
    /// with keep-open=always, so it never advances on its own; the owner's next
    /// load(url:) of the same file adopts the entry instead of reopening it.
    @discardableResult
    public func setPreload(_ url: URL?) async throws -> Bool {
        try requireOpen()
        guard sourceURL != nil, state == .playing || state == .paused || state == .ended else { return false }
        let address = url.flatMap { $0.isFileURL && !$0.path.contains("\0") ? $0.path : nil }
        let count = Int(double("playlist-count"))
        if let address, preloadedAddress == address, count == 2, double("playlist-pos") == 0,
           string("playlist/1/filename") == address { return true }
        if address == nil, count <= 1 { preloadedAddress = nil; return false }
        let token = generation
        preloadedAddress = nil
        if count > 1 { try await command(["playlist-clear"]) }
        guard generation == token else { throw MPVBackendError.superseded }
        guard let address else { return false }
        if !startHookInstalled, let handle { _ = flayer_mpv_hook_add(handle, "on_before_start_file", 0); startHookInstalled = true }
        try await command(["loadfile", address, "append"])
        guard generation == token else { throw MPVBackendError.superseded }
        preloadedAddress = address
        return true
    }
    public func isPreloaded(_ url: URL) -> Bool { url.isFileURL && preloadedAddress != nil && preloadedAddress == url.path }

    /// Switches to the entry setPreload appended, so mpv reuses the demuxer it
    /// already prefetched. Returns nil when the native queue no longer holds that
    /// entry; load() then falls back to an ordinary stop + replace.
    private func adoptPreloaded(_ url: URL, address: String, autoplay: Bool, openingPlaybackIntent intent: PlaybackOpenIntent?) async throws -> UInt64? {
        preloadedAddress = nil
        guard sourceURL != nil, double("playlist-count") == 2, double("playlist-pos") == 0,
              string("playlist/1/filename") == address else { return nil }
        advanceGeneration(); let token = generation
        openingPlaybackIntent = intent
        state = .loading; failure = nil; sourceURL = nil; activeEntry = nil
        startPump()
        do {
            try Task.checkCancellation()
            try setString("ab-loop-a", "no"); try setString("ab-loop-b", "no")
            try setStringList("http-header-fields", [])
            try setString("user-agent", Self.defaultUserAgent); try setString("referrer", "")
            try setString("sub-fonts-dir", fontsDirectory(near: [url])?.path ?? "")
            initialFrameRevision = frameRevision()
            desiredAutoplay = intent?.wantsPlayback ?? autoplay
            sourceURL = url
            // play-index rather than next: if the finished file failed and mpv already
            // moved to this entry by itself, "next" would stop it; play-index replays it.
            try await command(["playlist-play-index", "1"])
            guard generation == token else { throw MPVBackendError.superseded }
            // Only now: while the finished file still sat at its keep-open end, mpv
            // would pause it again, and that global pause would carry into this entry.
            desiredAutoplay = intent?.wantsPlayback ?? autoplay
            try setFlag("pause", !desiredAutoplay)
            try Task.checkCancellation()
        } catch {
            if generation == token {
                if error is CancellationError {
                    advanceGeneration(); sourceURL = nil; activeEntry = nil; state = .idle
                    submitUntracked(["stop"])
                }
                else { state = .failed; failure = error.localizedDescription }
            }
            throw error
        }
        return token
    }

    /// The folder of fonts that fansub releases ship next to the video or the
    /// subtitle ("Fonts", "fonts", "字体" ...), searched beside each file and one
    /// level up, in the order given. libass only loads the folder's top level.
    nonisolated static func subtitleFontsDirectory(near files: [URL]) -> URL? {
        subtitleFontsLookup(near: files).directory
    }

    /// libass reads every font of the folder into memory for each subtitle decoder, so a
    /// folder above `byteLimit` is skipped (and returned as `skipped`). System font folders
    /// reached by the one-level-up search are never used: CoreText already provides them.
    nonisolated static func subtitleFontsLookup(near files: [URL], byteLimit: Int64 = MPVBackend.subtitleFontsByteLimit) -> (directory: URL?, skipped: URL?) {
        let names = ["Fonts", "fonts", "Font", "font", "FONTS", "字体", "附件字体", "Attachments", "attachments"]  // l10n-ignore
        let extensions: Set<String> = ["ttf", "otf", "ttc", "otc", "woff", "woff2", "pfb", "pfa"]
        let systemFolders = ["/System/Library/Fonts", "/Library/Fonts", NSHomeDirectory() + "/Library/Fonts"]
            .map { URL(fileURLWithPath: $0).resolvingSymlinksInPath().path }
        let manager = FileManager.default
        var skipped: URL?
        for file in files where file.isFileURL {
            let folder = file.deletingLastPathComponent()
            for base in [folder, folder.deletingLastPathComponent()] {
                for name in names {
                    let candidate = base.appendingPathComponent(name, isDirectory: true)
                    var isDirectory: ObjCBool = false
                    guard manager.fileExists(atPath: candidate.path, isDirectory: &isDirectory), isDirectory.boolValue,
                          !candidate.path.contains("\0"),
                          let entries = try? manager.contentsOfDirectory(atPath: candidate.path) else { continue }
                    let resolved = candidate.standardizedFileURL.resolvingSymlinksInPath().path
                    guard !systemFolders.contains(where: { resolved == $0 || resolved.hasPrefix($0 + "/") }) else { continue }
                    let fonts = entries.filter { extensions.contains(($0 as NSString).pathExtension.lowercased()) }
                    guard !fonts.isEmpty else { continue }
                    let bytes = fonts.reduce(Int64(0)) { total, entry in
                        let size = (try? manager.attributesOfItem(atPath: candidate.appendingPathComponent(entry).path)[.size] as? NSNumber)?.int64Value ?? 0
                        return total + size
                    }
                    guard bytes <= byteLimit else { if skipped == nil { skipped = candidate }; continue }
                    return (candidate, skipped)
                }
            }
        }
        return (nil, skipped)
    }
    nonisolated static let subtitleFontsByteLimit: Int64 = 512 * 1024 * 1024

    private func fontsDirectory(near files: [URL]) -> URL? {
        let lookup = Self.subtitleFontsLookup(near: files)
        if let skipped = lookup.skipped { skippedFontsDirectory = skipped }
        return lookup.directory
    }

    /// The fonts folder skipped for its size since the last call, if any.
    public func takeSkippedFontsDirectory() -> URL? {
        defer { skippedFontsDirectory = nil }
        return skippedFontsDirectory
    }

    /// Whether the libavfilter that libmpv loaded provides `name` (for example "subtitles",
    /// which needs an FFmpeg built with libass). nil when no libavfilter is loaded yet.
    nonisolated static func lavfiFilterAvailable(_ name: String) -> Bool? {
        typealias Lookup = @convention(c) (UnsafePointer<CChar>?) -> UnsafeRawPointer?
        var found: Bool?
        for index in 0..<_dyld_image_count() {
            guard let image = _dyld_get_image_name(index), String(cString: image).contains("/libavfilter."),
                  let library = dlopen(image, RTLD_LAZY | RTLD_NOLOAD) else { continue }
            defer { dlclose(library) }
            guard let symbol = dlsym(library, "avfilter_get_by_name") else { continue }
            let lookup = unsafeBitCast(symbol, to: Lookup.self)
            if name.withCString({ lookup($0) }) != nil { return true }
            found = false
        }
        return found
    }

    /// FFmpeg 9's FTP implementation decodes userinfo but sends the path
    /// verbatim in SIZE/RETR. Decode only that path, never the authority or
    /// query/fragment. HTTP (including signed URLs) is untouched.
    nonisolated static func ftpMediaAddress(_ url: URL) throws -> String {
        let address = url.absoluteString
        guard ["ftp", "ftps"].contains(url.scheme?.lowercased() ?? "") else { return address }
        guard let authority = address.range(of: "://")?.upperBound, url.host?.isEmpty == false else {
            throw MPVBackendError.invalidInput(FL("远程文件地址缺少有效主机"))
        }
        guard let start = address[authority...].firstIndex(where: { $0 == "/" || $0 == "?" || $0 == "#" }), address[start] == "/" else { return address }
        let end = address[start...].firstIndex(where: { $0 == "?" || $0 == "#" }) ?? address.endIndex
        guard let path = String(address[start..<end]).removingPercentEncoding,
              !path.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }) else {
            throw MPVBackendError.invalidInput(FL("FTP 路径包含无效转义或控制字符"))
        }
        return String(address[..<start]) + path + String(address[end...])
    }

    /// Returns once mpv has a loaded timeline; its separate render thread keeps
    /// running while this async function sleeps. A new load or stop invalidates it.
    public func waitUntilReady(timeout: TimeInterval = 15) async throws {
        let token = generation
        let start = configuration.monotonicNow()
        let budget = timeout.isFinite ? max(0.1, timeout) : 15
        while configuration.monotonicNow() - start < budget {
            try Task.checkCancellation()
            guard token == generation else { throw MPVBackendError.superseded }
            if state == .playing || state == .paused || (state == .ended && readyGeneration == token) { return }
            if state == .failed { throw MPVBackendError.operation(failure ?? FL("播放失败")) }
            if state == .closed { throw MPVBackendError.closed }
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        throw MPVBackendError.timedOut
    }

    public func play() throws { try requireMedia(); try setFlag("pause", false); state = .playing }
    public func pause() throws { try requireMedia(); try setFlag("pause", true); state = .paused }
    /// Apply an open's latest intent without marking its file as ready.
    func applyOpeningPlaybackIntent(_ intent: PlaybackOpenIntent) throws {
        guard openingPlaybackIntent === intent, sourceURL != nil,
              state == .loading || state == .playing || state == .paused else { return }
        let wantsPlayback = intent.wantsPlayback
        guard wantsPlayback != desiredAutoplay else { return }
        try setFlag("pause", !wantsPlayback)
        desiredAutoplay = wantsPlayback
        if state != .loading { state = wantsPlayback ? .playing : .paused }
    }
    /// Whether an open's intent is still held (tests: it must be gone once the open completed).
    var holdsOpeningPlaybackIntent: Bool { openingPlaybackIntent != nil }
    /// The open that owned `intent` is over: a later file-loaded event (a reload of the same file) must not re-apply it.
    func finishOpeningPlaybackIntent(_ intent: PlaybackOpenIntent) {
        if openingPlaybackIntent === intent { openingPlaybackIntent = nil }
    }
    public func stop() async throws {
        try requireOpen(); advanceGeneration(); let token = generation
        sourceURL = nil; activeEntry = nil; preloadedAddress = nil; state = .idle; failure = nil
        // Always enqueue the native stop before any cancellation point. Cleanup
        // commonly runs inside an already-cancelled Swift task.
        submitUntracked(["stop"])
        try await command(["stop"])
        guard token == generation else { throw MPVBackendError.superseded }
        try setString("ab-loop-a", "no"); try setString("ab-loop-b", "no")
    }
    /// Cancellation cleanup scoped to the generation returned by load(). This
    /// never suspends and cannot stop a newer user's media request.
    @discardableResult
    public func stopIfGeneration(_ expected: UInt64) -> Bool {
        guard handle != nil, generation == expected else { return false }
        advanceGeneration(); sourceURL = nil; activeEntry = nil; preloadedAddress = nil; state = .idle; failure = nil
        submitUntracked(["stop"])
        return true
    }
    public func seek(to seconds: Double) async throws {
        try await seek(to: seconds, precision: .exact)
    }
    public func seek(to seconds: Double, precision: PlaybackSeekPrecision) async throws {
        try requireMedia()
        guard seconds.isFinite, flag("seekable") else { throw MPVBackendError.invalidInput(FL("当前媒体不可定位或时间无效")) }
        let duration = double("duration")
        let target = max(0, duration > 0 ? min(seconds, duration) : seconds)
        initialFrameRevision = frameRevision()
        let flags = (precision == .keyframe && usesRemoteFileOptions) ? "absolute+keyframes" : "absolute+exact"
        try await command(["seek", String(target), flags])
    }
    /// Last decoded end on a *real seekable* demux interval, not 100% of a rolling
    /// duration. Scope the command to this loaded item and avoid rounding onto EOF.
    func seekToLatestLiveWindow(generation expected: UInt64) async throws -> Bool {
        consumeEvents()
        guard expected == generation, !Task.isCancelled else { throw CancellationError() }
        let snapshot = playbackSnapshot()
        guard snapshot.seekable, let window = snapshot.bufferedRanges.filter({
            $0.lowerBound.isFinite && $0.upperBound.isFinite && $0.upperBound > $0.lowerBound
        }).max(by: { $0.upperBound < $1.upperBound }) else { return false }
        let target = max(window.lowerBound, window.upperBound - 0.25)
        initialFrameRevision = frameRevision()
        try await command(["seek", String(target), "absolute+exact"])
        guard generation == expected, !Task.isCancelled else { throw CancellationError() }
        return true
    }

    /// Relative shortcuts can race a native seekability change after the model was published.
    func seekIfSeekable(to seconds: Double) async throws -> Bool {
        guard flag("seekable"), state != .loading else { return false }
        do {
            try await seek(to: seconds, precision: .exact)
            return true
        } catch MPVBackendError.invalidInput(_) where !flag("seekable") || state == .loading {
            return false
        }
    }
    /// On HTTP(S) drive and remote files, relative steps use `relative+keyframes` so a forward step
    /// never lands before the current position; local files and live/adaptive streams keep `absolute+exact`.
    func seekIfSeekable(by delta: Double, fallbackAbsolute seconds: Double) async throws -> Bool {
        guard flag("seekable"), state != .loading else { return false }
        guard usesRemoteFileOptions else { return try await seekIfSeekable(to: seconds) }
        do {
            try requireMedia()
            guard delta.isFinite else { throw MPVBackendError.invalidInput(FL("当前媒体不可定位或时间无效")) }
            initialFrameRevision = frameRevision()
            try await command(["seek", String(delta), "relative+keyframes"])
            return true
        } catch MPVBackendError.invalidInput(_) where !flag("seekable") || state == .loading {
            return false
        }
    }

    func beginPlaybackHold(_ direction: FlayerHoldDirection, generation expected: UInt64) throws {
        consumeEvents()
        guard generation == expected, state == .playing, !Task.isCancelled else { throw CancellationError() }
        let rate = double("speed")
        if direction == .forward { try setRate(FlayerScrubPlanner.rate) }
        else { try pause() }
        playbackHold = (direction, rate)
        publishSnapshot()
    }

    func seekDuringPlaybackHold(to seconds: Double, generation expected: UInt64) async throws {
        guard generation == expected, playbackHold?.direction == .backward, state == .paused else { throw CancellationError() }
        try await seek(to: seconds, precision: .keyframe)
    }

    func endPlaybackHold(generation expected: UInt64, resume: Bool) throws {
        guard generation == expected, let hold = playbackHold else { return }
        consumeEvents()
        defer { playbackHold = nil; publishSnapshot() }
        if hold.direction == .forward {
            try setRate(hold.savedRate)
            refreshProperty("speed")
        } else if resume, state == .paused {
            try play()
        }
    }
    public func stepFrame(backward: Bool = false) async throws { try requireMedia(); try await command([backward ? "frame-back-step" : "frame-step"]); state = .paused }
    public func setVolume(_ value: Double) throws {
        guard value.isFinite else { throw MPVBackendError.invalidInput(FL("音量无效")) }
        try setDouble("volume", min(200, max(0, value)))
    }
    public func setMuted(_ muted: Bool) throws { try setFlag("mute", muted) }
    public func setRate(_ rate: Double) throws {
        guard rate.isFinite, (0.0625...16).contains(rate) else { throw MPVBackendError.invalidInput(FL("速度应在 0.0625 到 16 之间")) }
        try setDouble("speed", rate)
    }
    public func setABLoop(start: Double?, end: Double?) throws {
        guard start.map({ $0.isFinite && $0 >= 0 }) ?? true,
              end.map({ $0.isFinite && $0 >= 0 }) ?? true,
              start.flatMap({ a in end.map { $0 > a } }) ?? true else { throw MPVBackendError.invalidInput(FL("A-B 循环区间无效")) }
        // mpv retains a single marked endpoint until the other is supplied.
        if let start { try setDouble("ab-loop-a", start) } else { try setString("ab-loop-a", "no") }
        if let end { try setDouble("ab-loop-b", end) } else { try setString("ab-loop-b", "no") }
    }
    public func selectTrack(kind: String, id: Int?) throws {
        guard let key = ["video": "vid", "audio": "aid", "sub": "sid", "secondary-sub": "secondary-sid"][kind] else {
            throw MPVBackendError.invalidInput(FL("未知轨道类型"))
        }
        try setString(key, id.map(String.init) ?? "no")
    }
    public func setChapter(_ index: Int) throws {
        guard index >= 0, index < Int(double("chapter-list/count")) else { throw MPVBackendError.invalidInput(FL("章节序号越界")) }
        try setDouble("chapter", Double(index))
    }
    /// `select` false adds the track without selecting it; `language` tags it (mpv does not
    /// guess a language for files added this way). Returns the file URL used by mpv.
    @discardableResult
    public func loadSubtitle(url: URL, secondary: Bool = false, select: Bool = true, language: String? = nil, expectedGeneration: UInt64? = nil,
                             expectedPrimarySubtitleID: Int? = nil, fence: MPVPropertyTransactionFence? = nil) async throws -> URL {
        try await loadSubtitle(url: url, secondary: secondary, select: select, language: language, expectedGeneration: expectedGeneration,
                               expectedPrimarySubtitleID: expectedPrimarySubtitleID, fence: fence, retaining: nil)
    }
    @discardableResult
    func loadSubtitle(url: URL, secondary: Bool = false, select: Bool = true, language: String? = nil, expectedGeneration: UInt64? = nil,
                      expectedPrimarySubtitleID: Int? = nil, fence: MPVPropertyTransactionFence? = nil,
                      retaining stagedFile: StagedSubtitleFile?) async throws -> URL {
        guard url.isFileURL, !url.path.contains("\0") else { throw MPVBackendError.invalidInput(FL("字幕必须是有效的本地文件")) }
        try Task.checkCancellation()
        guard fence?.isCancelled != true,
              expectedGeneration.map({ $0 == generation }) ?? true,
              expectedPrimarySubtitleID.map({ String($0) == string("sid") }) ?? true else { throw MPVBackendError.superseded }
        try requireMedia()
        let token = generation
        let staged: StagedSubtitleFile?
        if let stagedFile {
            staged = stagedFile
        } else if SubtitleLocator.urlWithSubtitleExtension(url) != url {
            let stagedURL = try await WebDAVClient.stageSubtitleForPlayback(for: url)
            staged = StagedSubtitleFile(url: stagedURL)
            try Task.checkCancellation()
            guard token == generation, fence?.isCancelled != true,
                  expectedPrimarySubtitleID.map({ String($0) == string("sid") }) ?? true else { throw MPVBackendError.superseded }
            try requireMedia()
        } else {
            staged = nil
        }
        let playbackURL = staged?.url ?? url
        let primary = string("sid") ?? "no"
        let beforeIDs: Set<Int> = secondary ? Set(currentTracks().filter { $0.kind == "sub" }.map(\.id)) : []
        // libass reads sub-fonts-dir when the new subtitle decoder starts.
        if let fonts = fontsDirectory(near: [url] + (sourceURL.map { $0.isFileURL ? [$0] : [] } ?? [])) {
            try setString("sub-fonts-dir", fonts.path)
        }
        initialFrameRevision = frameRevision()
        var arguments = ["sub-add", playbackURL.path, secondary || !select ? "auto" : "select"]
        // An empty title keeps mpv's own (the file name).
        if let language, !language.isEmpty { arguments += ["", language] }
        try await command(arguments)
        if staged != nil { try Task.checkCancellation() }
        guard token == generation, fence?.isCancelled != true else { throw MPVBackendError.superseded }
        if secondary {
            try setString("sid", primary)
            let candidates = currentTracks().filter { $0.kind == "sub" && $0.external && !beforeIDs.contains($0.id) }
            guard let added = candidates.last else { throw MPVBackendError.operation(FL("字幕加载后未发现新轨道")) }
            try selectTrack(kind: "secondary-sub", id: added.id)
        }
        if let staged {
            stagedSubtitles[playbackURL.path] = staged
            refreshProperty("track-list")
        }
        return playbackURL
    }
    func retainStagedSubtitles(for paths: Set<String>) -> [String: StagedSubtitleFile] {
        stagedSubtitles.filter { paths.contains($0.key) }
    }
    public func setSubtitleDelay(_ seconds: Double) throws {
        guard seconds.isFinite else { throw MPVBackendError.invalidInput(FL("字幕延迟无效")) }
        try setDouble("sub-delay", seconds)
    }
    public func snapshot(to url: URL, includeSubtitles: Bool = true) async throws {
        try requireMedia()
        guard url.isFileURL, !url.path.contains("\0") else { throw MPVBackendError.invalidInput(FL("截图目标必须是本地文件")) }
        try await command(["screenshot-to-file", url.path, includeSubtitles ? "subtitles" : "video"])
    }

    /// Read the current decoded video picture without opening the source again.
    func artworkFrame(expectedGeneration: UInt64, minimumPosition: Double) async -> RGBFrame? {
        guard let handle, generation == expectedGeneration, state == .playing || state == .paused || state == .ended,
              !flag("seeking"), double("time-pos") >= minimumPosition, pendingArtworkFrame == nil else { return nil }
        startPump(); commandID &+= 1
        let id = commandID
        return await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<RGBFrame?, Never>) in
                guard !Task.isCancelled else { continuation.resume(returning: nil); return }
                pendingArtworkFrame = (id, continuation)
                let words: [String] = ["screenshot-raw", "video", "bgr0"]
                let arguments = words.map { strdup($0) }
                defer { arguments.forEach { free($0) } }
                let pointers: [UnsafePointer<CChar>?] = arguments.map { UnsafePointer<CChar>($0) } + [nil]
                let status = pointers.withUnsafeBufferPointer { flayer_mpv_command(handle, id, $0.baseAddress) }
                if status < 0 { finishArtworkFrame(id: id); return }
                Task { [weak self] in
                    try? await Task.sleep(for: .seconds(2))
                    await self?.finishArtworkFrame(id: id)
                }
            }
        } onCancel: {
            Task { await self.finishArtworkFrame(id: id) }
        }
    }

    private func finishArtworkFrame(id: UInt64, reply: UnsafePointer<flayer_mpv_event>? = nil) {
        guard let request = pendingArtworkFrame, request.id == id else { return }
        pendingArtworkFrame = nil
        guard let reply else {
            if let handle { flayer_mpv_abort_command(handle, id) }
            request.continuation.resume(returning: nil)
            return
        }
        let edge = PlaybackArtworkCapture.maximumEdge
        var pixels = [UInt8](repeating: 0, count: edge * edge * 3)
        var width: Int32 = 0, height: Int32 = 0
        let success = pixels.withUnsafeMutableBufferPointer {
            flayer_mpv_poster_frame(reply, Int32(edge), $0.baseAddress, $0.count, &width, &height)
        }
        let count = Int(width) * Int(height) * 3
        request.continuation.resume(returning: success == 1
            ? RGBFrame(width: Int(width), height: Int(height), pixels: Array(pixels.prefix(count))) : nil)
    }

    public func playbackSnapshot() -> MPVPlaybackSnapshot {
        startPump()
        return buildSnapshot()
    }
    public func snapshots() -> AsyncStream<MPVPlaybackSnapshot> {
        startPump()
        let id = UUID()
        return AsyncStream(bufferingPolicy: .bufferingNewest(1)) { continuation in
            snapshotContinuations[id] = continuation
            continuation.yield(buildSnapshot())
            continuation.onTermination = { [weak self] _ in Task { await self?.removeSnapshotSubscriber(id) } }
        }
    }
    public func events() -> AsyncStream<MPVBackendEvent> {
        startPump()
        let id = UUID()
        return AsyncStream(bufferingPolicy: .bufferingNewest(128)) { continuation in
            eventContinuations[id] = continuation
            continuation.yield(.snapshot(buildSnapshot()))
            continuation.onTermination = { [weak self] _ in Task { await self?.removeEventSubscriber(id) } }
        }
    }
    private func removeSnapshotSubscriber(_ id: UUID) { snapshotContinuations.removeValue(forKey: id) }
    private func removeEventSubscriber(_ id: UUID) { eventContinuations.removeValue(forKey: id) }

    public func softwareFrame() throws -> MPVSoftwareFrame? {
        try requireOpen()
        guard state == .playing || state == .paused || state == .ended else { return nil }
        guard configuration.renderMode == .software else { return nil }
        let size = configuration.frameWidth * configuration.frameHeight * 4
        var pixels = Data(count: size)
        let revision = pixels.withUnsafeMutableBytes { flayer_mpv_copy_frame(handle, $0.bindMemory(to: UInt8.self).baseAddress, size) }
        guard revision > initialFrameRevision else { return nil }
        return MPVSoftwareFrame(width: configuration.frameWidth, height: configuration.frameHeight, revision: revision, rgba: pixels)
    }
    public func close() {
        advanceGeneration(); state = .closed; sourceURL = nil; preloadedAddress = nil
        deferredPublication?.cancel(); deferredPublication = nil
        if let handle { flayer_mpv_set_event_callback(handle, nil, nil) }
        eventSignal = nil
        let continuations = pending.values; pending.removeAll()
        for command in continuations { command.finish(.failure(MPVBackendError.closed)) }
        if let handle { self.handle = nil; flayer_mpv_close(handle) }
        stagedSubtitles.removeAll()
        for continuation in snapshotContinuations.values { continuation.yield(buildSnapshot()); continuation.finish() }
        for continuation in eventContinuations.values { continuation.yield(.snapshot(buildSnapshot())); continuation.finish() }
        snapshotContinuations.removeAll(); eventContinuations.removeAll()
    }

    private static let observedProperties = [
        "pause", "time-pos", "duration", "seekable", "paused-for-cache", "cache-buffering-state",
        "demuxer-cache-state", "demuxer-cache-duration", "cache-speed", "volume", "mute", "speed",
        "track-list", "chapter-list", "chapter", "video-params", "video-dec-params", "audio-params",
        "hwdec-current", "ab-loop-a", "ab-loop-b", "sub-delay", "audio-delay", "estimated-vf-fps",
        "frame-drop-count", "decoder-frame-drop-count", "avsync", "video-bitrate", "audio-bitrate",
        "media-title", "width", "height", "vid", "aid", "sid", "secondary-sid", "idle-active", "eof-reached",
        "video-codec", "audio-codec-name", "path", "current-tracks/video/decoder", "file-size"
    ]
    private func startPump() {
        guard !pumpStarted, let handle else { return }
        pumpStarted = true
        eventSignal = MPVCallbackSignal(coalescing: true) { [weak self] in Task { await self?.consumeEvents() } }
        for (index, key) in Self.observedProperties.enumerated() {
            _ = flayer_mpv_observe(handle, UInt64(index + 1), key)
            refreshProperty(key)
        }
        if let eventSignal {
            flayer_mpv_set_event_callback(handle, MPVCallbackSignal.callback, Unmanaged.passUnretained(eventSignal).toOpaque())
        }
        pollEvents()
    }
    private func consumeEvents() {
        // Clear before draining: wakeups arriving while we consume the queue
        // schedule one subsequent drain, so no last-moment event can be lost.
        eventSignal?.allowAnotherSchedule()
        guard handle != nil else { return }; pollEvents()
    }
    private func pollEvents() {
        guard let handle else { return }
        var changed = Set<String>()
        for _ in 0..<1024 {
            var event = flayer_mpv_poll(handle)
            defer { flayer_mpv_event_release(&event) }
            if event.event_id == 0 { break }
            switch event.event_id {
            case 5:
                if pendingArtworkFrame?.id == event.reply_id {
                    let id = event.reply_id
                    withUnsafePointer(to: &event) { finishArtworkFrame(id: id, reply: $0) }
                } else if let continuation = pending.removeValue(forKey: event.reply_id) {
                    if event.error < 0 { continuation.finish(.failure(MPVBackendError.operation(String(cString: flayer_mpv_error(handle, event.error))))) }
                    else { continuation.finish(.success(())) }
                }
            case 25:
                // load() and adoptPreloaded() clear activeEntry and set .loading before their command,
                // so any other start is mpv advancing by itself (after an error, or past a queued edit).
                let requested = sourceURL != nil && (activeEntry == nil || state == .loading)
                if !requested { preloadedAddress = nil; runNow(["stop"]) }
                _ = flayer_mpv_hook_continue(handle, event.hook_id)
            case 6:
                guard sourceURL != nil else { continue }
                if activeEntry == nil || activeEntry == event.playlist_entry_id || state == .loading { activeEntry = event.playlist_entry_id }
                else {
                    // An entry nobody asked for: mpv advanced by itself (after an error, or while a
                    // playlist edit was still queued). Stop it rather than let it play untracked.
                    preloadedAddress = nil; submitUntracked(["stop"])
                }
            case 8:
                if matchesCurrentPath() {
                    if let openingPlaybackIntent { try? applyOpeningPlaybackIntent(openingPlaybackIntent) }
                    readyGeneration = generation
                    state = desiredAutoplay ? .playing : .paused
                    failure = nil
                    Self.observedProperties.forEach(refreshProperty)
                    bitrateCacheAtOpen?.begin(generation: generation, now: ProcessInfo.processInfo.systemUptime)
                    refineNetworkCachePolicyIfUseful()
                    enableNetworkDiskCacheIfUseful()
                }
            case 7:
                guard sourceURL != nil, activeEntry == event.playlist_entry_id else { continue }
                if event.end_reason == 4 {
                    state = .failed; failure = String(cString: flayer_mpv_error(handle, event.error))
                    // keep-open does not cover errors: mpv would go on to a queued entry by itself.
                    // Ask mpv, not the Swift flag, which lags a pending append or clear.
                    if preloadedAddress != nil || double("playlist-count") > 1 { preloadedAddress = nil; submitUntracked(["stop"]) }
                }
                else if event.end_reason == 0 {
                    // Playing to the end implies the file loaded. A short file can reach its end before the
                    // file-loaded event is handled, and mpv has dropped `path` by then, so that event cannot
                    // match the source; without this the load would never count as ready.
                    readyGeneration = generation
                    state = .ended
                }
            case 22:
                if let name = event.property_name {
                    let key = String(cString: name)
                    refreshProperty(key); changed.insert(key)
                    if key == "eof-reached", properties[key]?.bool == false, state == .ended, sourceURL != nil {
                        state = properties["pause"]?.bool == true ? .paused : .playing
                    }
                    if key == "pause", sourceURL != nil, state != .loading, state != .failed, state != .ended {
                        state = properties[key]?.bool == true ? .paused : .playing
                    }
                }
            case 1: state = .closed; stagedSubtitles.removeAll()
            default: break
            }
        }
        if sourceURL != nil, (state == .playing || state == .paused), properties["eof-reached"]?.bool == true { state = .ended }
        // Property notifications are coalesced by mpv. Read the cached values once per batch, not once
        // per property or snapshot, and never reuse metadata from the generation we just stopped.
        if readyGeneration == generation, state == .paused || state == .playing,
           case .observing = bitrateCacheAtOpen?.state,
           !changed.isDisjoint(with: Self.bitrateMetadataProperties) {
            refineNetworkCachePolicyIfUseful()
        }
        publishSnapshot(changed: changed)
    }
    private static let bitrateMetadataProperties: Set<String> = ["file-size", "duration", "audio-bitrate", "video-bitrate"]
    private func matchesCurrentPath() -> Bool {
        guard let sourceURL, let path = string("path") else { return false }
        if ["ftp", "ftps"].contains(sourceURL.scheme?.lowercased() ?? "") { return (try? Self.ftpMediaAddress(sourceURL)) == path }
        return path == (sourceURL.isFileURL ? sourceURL.path : sourceURL.absoluteString)
    }
    private func refineNetworkCachePolicyIfUseful() {
        guard case .observing = bitrateCacheAtOpen?.state else { return }
        let size = properties["file-size"]?.double ?? 0
        let length = size.isFinite && size > 0 && size < Double(Int64.max) ? Int64(size.rounded()) : nil
        let fromSize = MPVNetworkCachePolicy.estimatedBitrateBitsPerSecond(fileBytes: length, durationSeconds: properties["duration"]?.double)
        let video = properties["video-bitrate"]?.double ?? 0, audio = properties["audio-bitrate"]?.double ?? 0
        // An audio bitrate alone isn't representative of a file with an active video track.
        let streams = (video > 0 || properties["vid"]?.double == nil) ? max(0, video) + max(0, audio) : 0
        guard let refined = bitrateCacheAtOpen?.observe(generation: generation, now: ProcessInfo.processInfo.systemUptime,
                                                        bitrate: fromSize ?? (streams > 0 ? streams : nil)) else { return }
        try? setString("file-local-options/demuxer-max-bytes", "\(refined.forwardMiB)MiB")
        try? setString("file-local-options/demuxer-max-back-bytes", "\(refined.backwardMiB)MiB")
        if let secs = refined.cacheSeconds {
            try? setString("file-local-options/cache-secs", "\(secs)")
        }
    }
    private func enableNetworkDiskCacheIfUseful() {
        guard let (policy, directory) = networkCacheAtOpen else { return }
        networkCacheAtOpen = nil
        guard let capacity = try? directory.resourceValues(forKeys: [.volumeAvailableCapacityKey]).volumeAvailableCapacity,
              capacity > 0, policy.usesDisk(format: string("file-format"), seekable: flag("seekable"),
                                            duration: double("duration"), sourceBytes: double("file-size"),
                                            availableDisk: UInt64(capacity)) else { return }
        // mpv opens its temporary packet file on this runtime change. The previous option is
        // restored on the next file, even if the next load is a preload adoption.
        try? setString("file-local-options/cache-on-disk", "yes")
    }
    func setCommandObserver(_ observer: (@Sendable ([String]) -> Void)?) {
        commandObserver = observer
    }
    private func command(_ arguments: [String]) async throws {
        try requireOpen(); startPump(); commandID &+= 1
        let id = commandID
        commandObserver?(arguments)
        try await withTaskCancellationHandler(operation: {
          try Task.checkCancellation()
          try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            let pointers = arguments.map { strdup($0) }
            defer { pointers.forEach { free($0) } }
            let list = pointers.map { UnsafePointer<CChar>($0) } + [nil]
            let result = list.withUnsafeBufferPointer { flayer_mpv_command(handle, id, $0.baseAddress) }
            if result < 0 {
                continuation.resume(throwing: MPVBackendError.operation(String(cString: flayer_mpv_error(handle, result))))
            } else {
                let sleep = commandDeadlineSleep
                let timeout = Task { [weak self] in
                    do { try Task.checkCancellation(); try await sleep(); try Task.checkCancellation() }
                    catch { return }
                    await self?.expireCommand(id)
                }
                pending[id] = PendingCommand(continuation: continuation, timeout: timeout)
            }
          }
        }, onCancel: { [weak self] in Task { await self?.cancelCommand(id) } })
    }
    private func expireCommand(_ id: UInt64) {
        guard let continuation = pending.removeValue(forKey: id) else { return }
        if let handle { flayer_mpv_abort_command(handle, id) }
        continuation.finish(.failure(MPVBackendError.timedOut))
    }
    private func cancelCommand(_ id: UInt64) {
        guard let continuation = pending.removeValue(forKey: id) else { return }
        if let handle { flayer_mpv_abort_command(handle, id) }
        continuation.finish(.failure(CancellationError()))
    }
    private func advanceGeneration() {
        // stop/reload may reach this actor before the coordinator's cleanup.
        if playbackHold?.direction == .forward, let rate = playbackHold?.savedRate {
            try? setRate(rate)
            refreshProperty("speed")
        }
        playbackHold = nil
        deferredPublication?.cancel(); deferredPublication = nil; lastPositionPublication = nil
        generation &+= 1; readyGeneration = nil; openingPlaybackIntent = nil; networkCacheAtOpen = nil; bitrateCacheAtOpen = nil; usesRemoteFileOptions = false
        if let request = pendingArtworkFrame { finishArtworkFrame(id: request.id) }
        propertyTransactionRevisions.removeAll()
        let old = pending; pending.removeAll()
        for (id, continuation) in old {
            if let handle { flayer_mpv_abort_command(handle, id) }
            continuation.finish(.failure(MPVBackendError.superseded))
        }
    }
    /// Synchronous, for a command that must land before a pending hook continues.
    private func runNow(_ arguments: [String]) {
        guard let handle else { return }
        let pointers = arguments.map { strdup($0) }; defer { pointers.forEach { free($0) } }
        let list = pointers.map { UnsafePointer<CChar>($0) } + [nil]
        _ = list.withUnsafeBufferPointer { flayer_mpv_command_now(handle, $0.baseAddress) }
    }
    private func submitUntracked(_ arguments: [String]) {
        guard let handle else { return }
        let pointers = arguments.map { strdup($0) }; defer { pointers.forEach { free($0) } }
        let list = pointers.map { UnsafePointer<CChar>($0) } + [nil]
        _ = list.withUnsafeBufferPointer { flayer_mpv_command(handle, 0, $0.baseAddress) }
    }
    private func requireOpen() throws { if handle == nil || state == .closed { throw MPVBackendError.closed } }
    private func requireMedia() throws {
        try requireOpen(); guard sourceURL != nil, state != .loading, state != .failed else { throw MPVBackendError.invalidInput(FL("没有可操作的已加载媒体")) }
    }
    private func check(_ code: Int32) throws { if code < 0 { throw MPVBackendError.operation(String(cString: flayer_mpv_error(handle, code))) } }
    private func setString(_ key: String, _ value: String) throws { try requireOpen(); if isShaderProperty(key), !value.isEmpty { throw MPVBackendError.invalidInput(FL("着色器请使用受校验的setStringListProperty接口")) }; try check(flayer_mpv_set_string(handle, key, value)) }
    private func setDouble(_ key: String, _ value: Double) throws { try requireOpen(); try check(flayer_mpv_set_double(handle, key, value)) }
    private func setFlag(_ key: String, _ value: Bool) throws { try requireOpen(); try check(flayer_mpv_set_flag(handle, key, value ? 1 : 0)) }
    private func setStringList(_ key: String, _ values: [String]) throws {
        if isShaderProperty(key) { try validateShaderFiles(values) }
        let pointers = values.map { strdup($0) }; defer { pointers.forEach { free($0) } }
        let list = pointers.map { UnsafePointer<CChar>($0) }
        try list.withUnsafeBufferPointer { try check(flayer_mpv_set_string_list(handle, key, $0.baseAddress, Int32(values.count))) }
    }
    private func string(_ key: String) -> String? {
        guard let handle, let result = flayer_mpv_get_string(handle, key) else { return nil }
        defer { flayer_mpv_free_string(handle, result) }; return String(cString: result)
    }
    private func double(_ key: String) -> Double {
        guard handle != nil else { return 0 }; var value = 0.0
        guard flayer_mpv_get_double(handle, key, &value) >= 0, value.isFinite else { return 0 }; return value
    }
    private func flag(_ key: String) -> Bool {
        guard handle != nil else { return false }; var value: Int32 = 0
        return flayer_mpv_get_flag(handle, key, &value) >= 0 && value != 0
    }
    private static func decodeTracks(_ value: MPVPropertyValue) -> [MPVTrack] {
        (value.items ?? []).compactMap { item in
            guard let id = item["id"].double else { return nil }
            return MPVTrack(id: Int(id), kind: item["type"].text ?? "", title: item["title"].text ?? "",
                language: item["lang"].text ?? "", codec: item["codec"].text ?? "",
                selected: item["selected"].bool ?? false, external: item["external"].bool ?? false,
                isDefault: item["default"].bool ?? false, forced: item["forced"].bool ?? false,
                ffIndex: item["ff-index"].double.map(Int.init), externalFilename: item["external-filename"].text,
                width: item["demux-w"].double.map(Int.init), height: item["demux-h"].double.map(Int.init),
                channels: item["audio-channels"].double.map(Int.init),
                dolbyVisionProfile: item["dolby-vision-profile"].double.map(Int.init),
                hearingImpaired: item["hearing-impaired"].bool ?? false, visualImpaired: item["visual-impaired"].bool ?? false)
        }
    }
    /// mpv's track list as it is now. The observed copy follows mpv's change notification,
    /// which mpv may deliver after the reply of the command that changed the list.
    private func currentTracks() -> [MPVTrack] { refreshProperty("track-list"); return observedTracks }
    /// The current track list, read from mpv rather than the observed copy.
    public func currentTrackList() throws -> [MPVTrack] { try requireOpen(); return currentTracks() }
    public func frameRevision() -> Int64 { renderer.frameRevision() }
    public func waitForFrame(after revision: Int64, timeout: TimeInterval = 3) async throws -> Int64 {
        let token = generation
        let start = configuration.monotonicNow()
        let budget = timeout.isFinite ? max(0.05, timeout) : 3
        while configuration.monotonicNow() - start < budget {
            try Task.checkCancellation()
            guard token == generation else { throw MPVBackendError.superseded }
            try requireOpen()
            let current = frameRevision()
            if current > revision { return current }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        throw MPVBackendError.timedOut
    }
    /// Additive low-level escape hatches. Names/arguments are validated and passed
    /// through libmpv typed APIs, never through a shell or command-string parser.
    /// FFmpeg's HTTP and TLS transports only recognize the literal http:// proxy scheme.
    /// Reject unsupported explicit routes before a native HTTP(S) media load; never echo the address.
    func configureAppMediaProxy(_ raw: String, for target: URL) throws {
        try requireOpen()
        var value = raw
        if !value.isEmpty, MPVNetworkCachePolicy.isHTTP(target) {
            guard value.prefix(7).lowercased() == "http://",
                  value.utf8.allSatisfy({ $0 >= 32 && $0 != 127 }),
                  let parts = URLComponents(string: value), let host = parts.host, !host.isEmpty else {
                throw FlayerError(category: .permissionDenied,
                                  message: FL("mpv 不支持此代理，未连接媒体。请在网络设置中使用 http:// 类型的代理。"))
            }
            value = "http://" + value.dropFirst(7)
        }
        if value.isEmpty, (string("http-proxy") ?? "").isEmpty { return }
        try setString("http-proxy", value)
    }
    public func setProperty(_ name: String, string value: String) throws { try validate(name, value); try guardSoftwareGeometry(name, value: value); try setString(name, value) }
    public func setProperty(_ name: String, double value: Double) throws {
        try validate(name, ""); guard value.isFinite else { throw MPVBackendError.invalidInput(FL("属性数值无效")) }; try guardSoftwareGeometry(name, value: String(value)); try setDouble(name, value)
    }
    public func setProperty(_ name: String, flag value: Bool) throws { try validate(name, ""); try guardSoftwareGeometry(name, value: value ? "yes" : "no"); try setFlag(name, value) }
    /// Runs without suspension on the native client actor. A load/stop, another
    /// transaction, or native rollback cannot interleave individual properties.
    public func propertySnapshot(_ names: [String], expectedGeneration: UInt64? = nil) throws -> MPVNativePropertySnapshot {
        try requireOpen()
        if let expectedGeneration, expectedGeneration != generation { throw MPVBackendError.superseded }
        var values: [String: MPVPropertyValue] = [:], strings: [String: String] = [:]
        for name in names {
            try Task.checkCancellation(); try validate(name, "")
            values[name] = nativeValue(name)
            if let text = string(name) { strings[name] = text }
        }
        return .init(generation: generation, values: values, strings: strings)
    }

    public func applyPropertyTransaction(_ mutations: [MPVPropertyMutation], expectedGeneration: UInt64,
                                         namespace: String, domain: String, revision: UInt64,
                                         fence: MPVPropertyTransactionFence,
                                         rollbackFallbacks: [String: MPVPropertyMutation] = [:]) throws -> MPVNativePropertySnapshot {
        try requireOpen()
        let allowed = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-.")
        guard !namespace.isEmpty, !domain.isEmpty, namespace.utf8.count <= 128, domain.utf8.count <= 64,
              (namespace + domain).unicodeScalars.allSatisfy(allowed.contains),
              Set(mutations.map(\.name)).count == mutations.count else {
            throw MPVBackendError.invalidInput(FL("属性事务标识或参数无效"))
        }
        let key = namespace + "." + domain
        guard expectedGeneration == generation else { throw MPVBackendError.superseded }
        // An attempted revision is consumed even if it fails or is cancelled.
        // Reusing it with a different payload must never replay stale settings.
        if let latest = propertyTransactionRevisions[key], revision <= latest { throw MPVBackendError.superseded }
        guard propertyTransactionRevisions[key] != nil || propertyTransactionRevisions.count < 256 else {
            throw MPVBackendError.invalidInput(FL("属性事务数量超过限制"))
        }
        propertyTransactionRevisions[key] = revision
        func checkTransaction() throws {
            try Task.checkCancellation()
            guard !fence.isCancelled else { throw CancellationError() }
            guard expectedGeneration == generation, propertyTransactionRevisions[key] == revision else { throw MPVBackendError.superseded }
        }
        try checkTransaction()
        var rollback: [MPVPropertyMutation] = []
        for mutation in mutations {
            try validate(mutation.name, "")
            let old = nativeValue(mutation.name)
            guard let restore = restoration(for: mutation, old: old) ?? rollbackFallbacks[mutation.name] else {
                throw MPVBackendError.operation(FL("无法保存属性事务的原始状态"))
            }
            rollback.append(restore)
        }
        do {
            for mutation in mutations { try checkTransaction(); try writePropertyMutation(mutation) }
            try checkTransaction()
            let result = try propertySnapshot(mutations.map(\.name), expectedGeneration: expectedGeneration)
            for mutation in mutations {
                guard verifies(mutation, snapshot: result) else { throw MPVBackendError.operation(FL("属性事务原生读回不一致")) }
                try checkTransaction()
            }
            return result
        } catch {
            // No await: even a cancelled caller must finish rollback before a
            // queued newer transaction/load can enter this actor.
            var rollbackFailed = false
            if expectedGeneration == generation {
                for restore in rollback.reversed() { do { try writePropertyMutation(restore) } catch { rollbackFailed = true } }
            }
            if rollbackFailed { throw MPVBackendError.operation(FL("属性事务失败且原始状态恢复不完整")) }
            throw error
        }
    }

    private func writePropertyMutation(_ mutation: MPVPropertyMutation) throws {
        switch mutation {
        case .string(let name, let value): try setProperty(name, string: value)
        case .number(let name, let value): try setProperty(name, double: value)
        case .flag(let name, let value): try setProperty(name, flag: value)
        case .strings(let name, let values): try setStringListProperty(name, values: values)
        }
    }
    private func restoration(for mutation: MPVPropertyMutation, old: MPVPropertyValue) -> MPVPropertyMutation? {
        let name = mutation.name
        switch old {
        case .string(let value): return .string(name, value)
        case .flag(let value): return .flag(name, value)
        case .number(let value):
            if case .string = mutation { return .string(name, value.rounded() == value && abs(value) < Double(Int64.max) ? String(Int64(value)) : String(value)) }
            return .number(name, value)
        case .array(let values):
            if name == "af" || name == "vf", let text = filterListString(values) { return .string(name, text) }
            let strings = values.compactMap(\.text)
            return strings.count == values.count ? .strings(name, strings) : nil
        default: return nil
        }
    }
    private func filterListString(_ values: [MPVPropertyValue]) -> String? {
        var filters: [String] = []
        let identifiers = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-_")
        func identifier(_ value: String) -> Bool { !value.isEmpty && value.unicodeScalars.allSatisfy(identifiers.contains) }
        for value in values {
            guard let name = value["name"].text, identifier(name), value["enabled"].bool != false else { return nil }
            var prefix = name
            if let label = value["label"].text, !label.isEmpty {
                guard identifier(label) else { return nil }; prefix = "@" + label + ":" + name
            }
            var parameters: [String] = []
            if case .object(let entries) = value["params"] {
                for key in entries.keys.sorted() {
                    guard identifier(key) else { return nil }
                    let text: String
                    switch entries[key]! {
                    case .string(let value): text = value
                    case .number(let value): text = String(value)
                    case .flag(let value): text = value ? "yes" : "no"
                    default: return nil
                    }
                    parameters.append(key + "=%" + String(text.utf8.count) + "%" + text)
                }
            }
            filters.append(prefix + (parameters.isEmpty ? "" : "=" + parameters.joined(separator: ":")))
        }
        return filters.joined(separator: ",")
    }
    private func verifies(_ mutation: MPVPropertyMutation, snapshot: MPVNativePropertySnapshot) -> Bool {
        let actual = snapshot.values[mutation.name] ?? .null
        let text = snapshot.strings[mutation.name]
        switch mutation {
        case .number(_, let number):
            let observed = actual.double ?? text.flatMap(Double.init)
            return observed.map { abs($0 - number) <= max(1, abs(number)) * 0.00001 } ?? false
        case .flag(_, let flag):
            return actual.bool == flag || text == (flag ? "yes" : "no")
        case .strings(_, let strings): return actual.items.compactMap(\.text) == strings
        case .string(let name, let wanted):
            if text == wanted || actual.text == wanted { return true }
            if let observed = actual.double ?? text.flatMap(Double.init), let number = Double(wanted) {
                return abs(observed - number) <= max(1, abs(number)) * 0.00001
            }
            if actual.bool == true && ["yes", "true"].contains(wanted) { return true }
            if actual.bool == false && ["no", "false"].contains(wanted) { return true }
            if name == "af" || name == "vf" {
                if wanted.isEmpty { return actual.items.isEmpty }
                // One or several entries, labelled (`@eq:`) or disabled (`!`), values in `[...]` or `%N%` quoting.
                return MPVFilterList.matches(wanted: wanted, actual: actual.items)
            }
            return false
        }
    }
    public func setStringListProperty(_ name: String, values: [String]) throws {
        try validate(name, ""); for value in values { try validate(name, value) }; try guardSoftwareGeometry(name, value: nil); try requireOpen(); try setStringList(name, values)
    }
    public func performCommand(_ arguments: [String]) async throws {
        guard !arguments.isEmpty, arguments.allSatisfy({ !$0.contains("\0") }) else { throw MPVBackendError.invalidInput(FL("命令参数无效")) }
        if arguments.contains(where: isShaderProperty) { throw MPVBackendError.invalidInput(FL("着色器请使用受校验的setStringListProperty接口")) }
        if configuration.renderMode == .software {
            let prefixes: Set<String> = ["no-osd", "osd-auto", "osd-bar", "osd-msg", "osd-msg-bar", "raw", "expand-properties", "repeatable", "async", "sync", "nonscalable"]
            let commandArguments = Array(arguments.drop(while: { prefixes.contains($0) }))
            if commandArguments.count >= 2 {
                // add/cycle/change-list cannot be evaluated safely without native
                // mutation. Only an explicit reset to a known default is allowed.
                let value = commandArguments[0] == "set" && commandArguments.count == 3 ? commandArguments[2] : nil
                try guardSoftwareGeometry(commandArguments[1], value: value)
            }
        }
        try await command(arguments)
    }
    private func isShaderProperty(_ property: String) -> Bool {
        let name = property.split(separator: "/").last.map(String.init) ?? property
        return name == "glsl-shaders" || name == "glsl-shader"
    }
    private func validateShaderFiles(_ paths: [String]) throws {
        guard paths.isEmpty || configuration.renderMode == .openGL else {
            throw MPVBackendError.operation(FL("GLSL 着色器需要 OpenGL 内核"))
        }
        for path in paths { try Self.validateShaderFile(at: URL(fileURLWithPath: path)) }
    }
    /// The checks every shader file passes before mpv sees it; the shader library applies the same
    /// ones to the tunable copies it writes.
    static func validateShaderFile(at url: URL) throws {
        let size = (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
        guard size > 0, size <= 16 * 1024 * 1024,
              let source = try? String(contentsOf: url, encoding: .utf8),
              source.contains("//!HOOK"), !source.contains("//!COMPUTE") else {
            throw MPVBackendError.operation(FL("仅支持 macOS OpenGL 的 fragment GLSL 着色器，不支持 compute 着色器"))
        }
        let passExpression = try NSRegularExpression(pattern: "(?ms)^//!HOOK [^\\r\\n]+\\r?\\n(.*?)(?=^//!HOOK |\\z)")
        for match in passExpression.matches(in: source, range: NSRange(source.startIndex..., in: source)) {
            guard let range = Range(match.range(at: 1), in: source) else { continue }
            let bindings = Set(source[range].components(separatedBy: .newlines).filter { $0.hasPrefix("//!BIND ") })
            guard bindings.count <= 15 else { throw MPVBackendError.operation(FL("着色器纹理输入超出 macOS OpenGL 顶点属性上限，请使用轻量版本")) }
        }
        // LUMA is one component in mpv's planar merge. An upstream shader
        // replacing it with RGBA can assert before the app can recover.
        let expression = try NSRegularExpression(pattern: "(?ms)^//!HOOK LUMA\\r?\\n(.*?)(?=^//!HOOK |\\z)")
        for match in expression.matches(in: source, range: NSRange(source.startIndex..., in: source)) {
            guard let range = Range(match.range(at: 1), in: source) else { continue }
            let block = String(source[range])
            let lines = block.components(separatedBy: .newlines)
            let saves = lines.filter { $0.hasPrefix("//!SAVE ") }
            let replacesLuma = saves.isEmpty || saves.contains("//!SAVE LUMA")
            if replacesLuma, lines.contains(where: { $0.hasPrefix("//!COMPONENTS ") && $0 != "//!COMPONENTS 1" }) {
                throw MPVBackendError.operation(FL("LUMA 着色器的最终输出必须为1分量"))
            }
        }
    }
    private func guardSoftwareGeometry(_ property: String, value: String?) throws {
        guard configuration.renderMode == .software else { return }
        let name = property.split(separator: "/").last.map(String.init) ?? property
        let zeroDefaults: Set<String> = ["video-rotate", "video-zoom", "video-pan-x", "video-pan-y", "video-align-x", "video-align-y", "panscan"]
        let oneDefaults: Set<String> = ["video-scale-x", "video-scale-y"]
        let isGeometry = zeroDefaults.contains(name) || oneDefaults.contains(name) || ["video-aspect-override", "video-unscaled", "video-crop"].contains(name)
        guard isGeometry else { return }
        if let value {
            if zeroDefaults.contains(name), Double(value) == 0 { return }
            if oneDefaults.contains(name), Double(value) == 1 { return }
            if name == "video-aspect-override", Double(value) == -1 { return }
            if name == "video-unscaled", value == "no" { return }
            if name == "video-crop", value.isEmpty { return }
        }
        throw MPVBackendError.operation(FL("软件渲染回退不支持画面几何变换，请切换到 OpenGL 内核"))
    }
    /// Opt-in native GPU compiler counters for functional tests. Raw mpv log messages
    /// are discarded in C, so signed URLs, headers and subtitle text never escape.
    public func startShaderDiagnostics(expectedPass: String?) throws {
        try requireOpen()
        if let expectedPass {
            let allowed = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789 _-.,:()+&/")
            guard !expectedPass.isEmpty, expectedPass.utf8.count < 160,
                  expectedPass.unicodeScalars.allSatisfy(allowed.contains) else {
                throw MPVBackendError.invalidInput(FL("着色器验证名称无效"))
            }
        }
        let status: Int32
        if let expectedPass { status = expectedPass.withCString { flayer_mpv_shader_diagnostics(handle, $0) } }
        else { status = flayer_mpv_shader_diagnostics(handle, nil) }
        guard status >= 0 else { throw MPVBackendError.operation(FL("无法启用着色器验证计数")) }
    }
    public func shaderDiagnostics() -> (compiledShaders: Int64, errors: Int64) {
        consumeEvents()
        guard let handle else { return (0, 0) }
        var passes: Int64 = 0, errors: Int64 = 0
        flayer_mpv_shader_diagnostic_counts(handle, &passes, &errors)
        return (passes, errors)
    }
    public func propertyString(_ name: String) throws -> String? { try validate(name, ""); try requireOpen(); return string(name) }
    public func propertyDouble(_ name: String) throws -> Double? { try validate(name, ""); try requireOpen(); return nativeValue(name).double }
    public func propertyFlag(_ name: String) throws -> Bool? { try validate(name, ""); try requireOpen(); return nativeValue(name).bool }
    public func propertyJSON(_ name: String) throws -> MPVPropertyValue { try validate(name, ""); try requireOpen(); return nativeValue(name) }
    private func validate(_ name: String, _ value: String) throws {
        guard !name.isEmpty, name.utf8.count < 256, !name.contains("\0"), !value.contains("\0") else { throw MPVBackendError.invalidInput(FL("属性名称或值无效")) }
    }
    private func nativeValue(_ key: String) -> MPVPropertyValue {
        guard let handle, let text = flayer_mpv_get_json(handle, key) else { return .null }
        defer { flayer_mpv_free_json(text) }
        let data = Data(String(cString: text).utf8)
        guard let value = try? JSONSerialization.jsonObject(with: data, options: [.fragmentsAllowed]) else { return .null }
        return MPVPropertyValue(value)
    }
    private func refreshProperty(_ key: String) {
        let value = nativeValue(key)
        let didChange = properties.updateValue(value, forKey: key) != value
        if didChange {
            if key == "track-list" { observedTracks = Self.decodeTracks(value) }
            else if key == "chapter-list" { observedChapters = MPVObservedChapters(value) }
        }
        if !stagedSubtitles.isEmpty {
            if key == "track-list", case .array = value {
                let activePaths = observedTracks.filter { $0.kind == "sub" && $0.external }.compactMap(\.externalFilename)
                StagedSubtitleFile.releaseMissing(from: &stagedSubtitles, activePaths: Set(activePaths))
            } else if key == "idle-active", value.bool == true {
                stagedSubtitles.removeAll()
            }
        }
        if didChange { for sink in eventContinuations.values { sink.yield(.propertyChanged(key, value)) } }
    }
    private func buildSnapshot(positionOverride: Double? = nil) -> MPVPlaybackSnapshot {
        func number(_ key: String) -> Double { properties[key]?.double ?? 0 }
        func optional(_ key: String) -> Double? { properties[key]?.double }
        func flag(_ key: String) -> Bool { properties[key]?.bool ?? false }
        func text(_ key: String) -> String { properties[key]?.text ?? "" }
        let video = properties["video-params"] ?? .null, audio = properties["audio-params"] ?? .null
        let decoder = text("hwdec-current")
        let didReadChapters: Bool
        if readyGeneration == generation, case .array? = properties["chapter-list"] {
            didReadChapters = true
        } else {
            didReadChapters = false
        }
        let hardware = MPVDecoderPolicy.decoderDescription(hwdec: decoder, decoder: properties["current-tracks/video/decoder"]?.text)
        let cacheState = properties["demuxer-cache-state"]
        let ranges = (cacheState?["seekable-ranges"].items ?? []).compactMap { item -> ClosedRange<Double>? in
            guard let start = item["start"].double, let end = item["end"].double, end >= start else { return nil }; return start...end
        }
        let forwardCacheBytes = cacheState?["fw-bytes"].double.flatMap {
            $0.isFinite && $0 >= 0 && $0 < Double(Int64.max) ? Int64($0.rounded()) : nil
        }
        let rawInputRate = cacheState?["raw-input-rate"].double.flatMap { $0.isFinite && $0 >= 0 ? $0 : nil }
        let fileSizeBytes = properties["file-size"]?.double.flatMap {
            $0.isFinite && $0 > 0 && $0 < Double(Int64.max) ? Int64($0.rounded()) : nil
        }
        let cacheEOF = cacheState?["eof"].bool ?? false
        let reportedState = playbackHold?.direction == .backward && state == .paused ? .playing : state
        return MPVPlaybackSnapshot(state: reportedState, generation: generation, title: text("media-title"),
            position: positionOverride ?? number("time-pos"), duration: number("duration"), seekable: flag("seekable"),
            buffering: flag("paused-for-cache"), volume: number("volume"), rate: playbackHold?.savedRate ?? number("speed"),
            width: Int(number("width")), height: Int(number("height")), tracks: observedTracks, chapters: observedChapters.snapshot(),
            error: failure, renderer: configuration.renderMode == .openGL ? "libmpv OpenGL / \(hardware)" : "libmpv software RGB0 / CPU decode",
            nativeIdle: handle == nil || flag("idle-active"), muted: flag("mute"),
            cacheBufferingPercent: optional("cache-buffering-state"), cacheSeconds: optional("demuxer-cache-duration"),
            downloadBytesPerSecond: optional("cache-speed"), bufferedRanges: ranges, hardwareDecoder: decoder,
            videoCodec: properties["video-codec"]?.text, videoProfile: properties["video-dec-params"]?["codec-profile"].text,
            bitDepth: bitDepth(video: video, decoded: properties["video-dec-params"] ?? .null), colorPrimaries: video["primaries"].text,
            transferFunction: video["gamma"].text, audioCodec: properties["audio-codec-name"]?.text,
            audioChannels: audio["channel-count"].double.map(Int.init), audioSampleRate: audio["samplerate"].double.map(Int.init),
            subtitleDelay: number("sub-delay"), audioDelay: number("audio-delay"),
            abLoopStart: optional("ab-loop-a"), abLoopEnd: optional("ab-loop-b"), chapterIndex: optional("chapter").map(Int.init),
            secondarySubtitleID: optional("secondary-sid").map(Int.init), displayFPS: optional("estimated-vf-fps"),
            droppedFrames: Int(number("frame-drop-count")), decoderDroppedFrames: Int(number("decoder-frame-drop-count")),
            avSyncSeconds: optional("avsync"), videoBitrate: optional("video-bitrate"), audioBitrate: optional("audio-bitrate"),
            forwardCacheBytes: forwardCacheBytes, rawInputBytesPerSecond: rawInputRate,
            fileSizeBytes: fileSizeBytes, cacheEOF: cacheEOF,
            didReadChapters: didReadChapters)
    }
    private func bitDepth(video: MPVPropertyValue, decoded: MPVPropertyValue) -> Int? {
        for parameters in [video, decoded] {
            if let depth = parameters["plane-depth"].double { return Int(depth) }
            let format = parameters["hw-pixelformat"].text ?? parameters["pixelformat"].text ?? ""
            if format.contains("p010") || format.contains("10le") || format.contains("10be") { return 10 }
            if format.contains("p016") || format.contains("16le") || format.contains("16be") { return 16 }
            if format.hasPrefix("yuv") || format.hasPrefix("nv12") || format.hasPrefix("rgb") { return 8 }
        }
        return nil
    }
    static func positionDelay(last: TimeInterval?, now: TimeInterval) -> TimeInterval? {
        guard let last else { return nil }
        let elapsed = max(0, now - last)
        return elapsed < 0.05 ? max(0.001, 0.05 - elapsed) : nil
    }
    private func publishSnapshot(changed: Set<String> = []) {
        let now = configuration.monotonicNow()
        let rawPosition = properties["time-pos"]?.double ?? 0
        var positionOverride: Double?
        if state == .playing, let previous = lastPublishedSnapshot, previous.state == .playing,
           rawPosition != previous.position, let delay = Self.positionDelay(last: lastPositionPublication, now: now) {
            // Other property changes may publish immediately, but they must not
            // smuggle an unthrottled position update into the frontend model.
            positionOverride = previous.position
            if deferredPublication == nil {
                let token = generation
                deferredPublication = Task { [weak self] in
                    try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
                    guard !Task.isCancelled else { return }
                    await self?.publishDeferred(generation: token)
                }
            }
        }
        let value = buildSnapshot(positionOverride: positionOverride)
        guard value != lastPublishedSnapshot else { return }
        if state == .playing, value.position != lastPublishedSnapshot?.position { lastPositionPublication = now }
        lastPublishedSnapshot = value
        for sink in snapshotContinuations.values { sink.yield(value) }
        for sink in eventContinuations.values { sink.yield(.snapshot(value)) }
    }
    private func publishDeferred(generation token: UInt64) {
        guard token == generation else { return }
        deferredPublication = nil; publishSnapshot()
    }
}

extension MPVBackend {
    /// Native-generation and user-intent check on the same actor immediately before a synchronous file-local write.
    /// Marking aid/sid file-local prevents track numbers (and "off") leaking into a different show on loadfile.
    func selectSeriesFileTrack(_ kind: FlayerTrackKind, id: FlayerTrackID?, expected: UInt64,
                               fence: MPVPropertyTransactionFence, restore: SeriesTrackChoice? = nil) throws -> SeriesTrackChoice? {
        guard generation == expected, !fence.isCancelled, !Task.isCancelled else { throw CancellationError() }
        guard kind == .audio || kind == .subtitle else { throw MPVBackendError.superseded }
        let list = try currentTrackList().compactMap(SeriesTrackCandidate.init)
        let signature: SeriesTrackSignature?
        if let id {
            guard let track=list.first(where:{ $0.id == id && $0.id.kind == kind }) else { throw MPVBackendError.superseded }
            signature=track.signature
            if case .match(let desired) = restore {
                guard desired == signature, SeriesTrackCandidate.uniqueMatch(desired,kind:kind,in:list) == id else { throw MPVBackendError.superseded }
            }
        } else { signature=nil }
        guard !fence.isCancelled, !Task.isCancelled else { throw CancellationError() }
        try setString("file-local-options/" + (kind == .audio ? "aid" : "sid"), id?.raw ?? "no")
        if id == nil { return .off }
        return signature.map(SeriesTrackChoice.match)
    }
}
