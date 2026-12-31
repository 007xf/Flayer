import Foundation
import CryptoKit

public struct NativeLiveError: LocalizedError, Sendable {
    public let category: FlayerError.Category
    public let message: String
    /// Recovery actions that replace the ones the category implies.
    public let recoveries: [FlayerRecovery]?
    var browserCookieReadFailure: BrowserCookieReadFailure?
    /// Platform back-pressure is a terminal answer for this attempt, not a reason to fall back to a helper.
    var rateLimited = false
    public init(_ category: FlayerError.Category, _ message: String, recoveries: [FlayerRecovery]? = nil) {
        self.category = category; self.message = message; self.recoveries = recoveries
    }
    public var errorDescription: String? { message }
    public var flayerError: FlayerError {
        if let recoveries { return FlayerError(category: category, message: message, recoveries: recoveries) }
        let recoveries: [FlayerRecovery]
        switch category {
        case .liveDependencyMissing: recoveries = [.installDependency(FL("Streamlink 或 yt-dlp"))]
        case .liveLoginRequired: recoveries = [.openSettings(.live)]
        case .liveNoPlayableStream: recoveries = [.retry, .chooseLowerQuality]
        case .cancelled: recoveries = []
        default: recoveries = [.retry]
        }
        return FlayerError(category: category, message: message, recoveries: recoveries)
    }
}

public struct LiveRoomInfo: Sendable {
    public enum Status: String, Sendable { case live, offline, replay, unknown }
    public let platform: FlayerLivePlatformInfo
    public let roomID: String
    public let pageURL: URL
    public var title: String
    /// Presentation may have a localized placeholder; only source metadata belongs in history.
    var titleIsFallback: Bool
    var coverURL: URL?
    /// Public broadcaster identity only; not persisted or exposed to the player contract.
    var biliStreamerUID: UInt64?
    public var streamer: String?
    public var avatarURL: URL?
    public var viewerCount: Int?
    public var startedAt: Date?
    public var status: Status
    /// Adapter-private response held only in memory; never log or persist.
    public var sourceData: Data?
    /// nil means the extractor did not establish live/VOD state.
    public var isLive: Bool? {
        switch status { case .live: return true; case .offline, .replay: return false; case .unknown: return nil }
    }
    public init(platform: FlayerLivePlatformInfo, roomID: String, pageURL: URL, title: String,
                streamer: String? = nil, avatarURL: URL? = nil, viewerCount: Int? = nil,
                startedAt: Date? = nil, status: Status = .unknown, sourceData: Data? = nil, titleIsFallback: Bool = false) {
        self.platform = platform; self.roomID = roomID; self.pageURL = pageURL; self.title = title
        self.streamer = streamer; self.avatarURL = avatarURL; self.viewerCount = viewerCount
        self.startedAt = startedAt; self.status = status; self.sourceData = sourceData
        self.titleIsFallback = titleIsFallback
    }
}

/// Stream addresses and cookies are ephemeral. The UI receives only variant/line identities.
public struct LiveStreamCandidate: Sendable, Identifiable, CustomStringConvertible {
    public let id: String
    public var variantID: String
    public var label: String
    public var url: URL
    public var headers: [String: String]
    public var audioURL: URL?
    public var codec: String?
    public var transport: LiveTransport
    public var container: String
    public var lineID: String
    public var lineName: String
    public var backupURLs: [URL]
    public var expiresAt: Date?
    public var requestedQualityRank: Int?
    public var confirmedQualityRank: Int?
    public var height: Int?
    /// Picture width when the extractor reports it; a web video's quality class needs it
    /// for portrait and wider-than-16:9 pictures (see `WebVideoQualityCatalog.qualityClass`).
    public var width: Int?
    public var framesPerSecond: Double?
    public var bitrate: Double?
    public var requiresLogin: Bool
    public var isDRM: Bool
    public var audioVideoComplete: Bool
    /// "SDR", "HDR10", "HLG", ... when the platform or extractor reports it.
    public var dynamicRange: String?
    public init(id: String, variantID: String, label: String, url: URL, headers: [String: String] = [:],
                audioURL: URL? = nil, codec: String? = nil, transport: LiveTransport, container: String = "",
                lineID: String, lineName: String? = nil, backupURLs: [URL] = [], expiresAt: Date? = nil,
                requestedQualityRank: Int? = nil, confirmedQualityRank: Int? = nil, height: Int? = nil,
                framesPerSecond: Double? = nil, bitrate: Double? = nil, requiresLogin: Bool = false,
                isDRM: Bool = false, audioVideoComplete: Bool = true, dynamicRange: String? = nil, width: Int? = nil) {
        self.id = id; self.variantID = variantID; self.label = label; self.url = url; self.headers = headers
        self.audioURL = audioURL; self.codec = codec; self.transport = transport; self.container = container
        self.lineID = lineID; self.lineName = lineName ?? lineID; self.backupURLs = backupURLs; self.expiresAt = expiresAt
        self.requestedQualityRank = requestedQualityRank; self.confirmedQualityRank = confirmedQualityRank
        self.height = height; self.framesPerSecond = framesPerSecond; self.bitrate = bitrate
        self.requiresLogin = requiresLogin; self.isDRM = isDRM; self.audioVideoComplete = audioVideoComplete
        self.dynamicRange = dynamicRange; self.width = width
    }
    /// HDR only when reported; an unreported range is treated as SDR.
    public var isHDR: Bool { dynamicRange.map { !$0.isEmpty && $0.uppercased() != "SDR" } ?? false }
    public var description: String { "LiveStreamCandidate(\(variantID), \(lineID), \(LiveRedaction.url(url)))" }
    public var uiVariant: FlayerLiveVariant {
        .init(id: variantID, label: label, height: height, framesPerSecond: framesPerSecond,
              bitrate: bitrate, codec: codec, requiresLogin: requiresLogin)
    }
}

/// How equal-tier live/web candidates are ordered. Tier, height and frame rate
/// always come first; these options only break ties between renditions.
/// PlaybackCoordinator derives the options it resolves with from its configuration.
public struct LiveRankingOptions: Sendable, Equatable {
    /// Hardware decoders in use; empty while hardware decoding is off.
    public var decoders: FlayerDecoderCapabilities
    /// Among hardware-decodable renditions prefer HEVC > AV1 > VP9 > AVC;
    /// false keeps the earlier AVC > HEVC > AV1 order.
    public var preferModernCodec: Bool
    /// HDR is tone-mapped to SDR (mpv without EDR output, or a screen without EDR),
    /// so an SDR master beats an HDR one.
    public var sdrOutput: Bool
    /// ISO 639 codes in preference order for a web video's separate audio track,
    /// consulted after the original and default tracks.
    public var preferredAudioLanguages: [String]
    /// The user's own browser whose Google sign-in the page helper reads for YouTube addresses; nil = off (the default).
    /// Set only from a confirmed 设置 › 账号 option (`GoogleBrowserLoginSetting.browser`).
    public var googleCookieBrowser: YtDlpBrowser?
    public init(decoders: FlayerDecoderCapabilities = .current, preferModernCodec: Bool = true, sdrOutput: Bool = true,
                preferredAudioLanguages: [String] = [], googleCookieBrowser: YtDlpBrowser? = nil) {
        self.decoders = decoders; self.preferModernCodec = preferModernCodec; self.sdrOutput = sdrOutput
        self.preferredAudioLanguages = preferredAudioLanguages; self.googleCookieBrowser = googleCookieBrowser
    }
}

public struct LiveResolutionTiming: Sendable {
    public let roomSeconds: TimeInterval
    public let streamSeconds: TimeInterval
    public let probeSeconds: TimeInterval
}

public struct LiveRoomResolution: Sendable {
    enum WebCacheScope: Sendable, Equatable {
        case publicPlayback, memoryOnly, resolveAgain
    }

    public internal(set) var room: LiveRoomInfo
    public let candidates: [LiveStreamCandidate]
    public let selected: LiveStreamCandidate
    public let warnings: [String]
    public let resolvedAt: Date
    /// Durations contain no URL, session identifier or platform payload.
    public let timing: LiveResolutionTiming
    var browserCookieReadFailure: BrowserCookieReadFailure? = nil
    let webCacheScope: WebCacheScope

    init(room: LiveRoomInfo, candidates: [LiveStreamCandidate], selected: LiveStreamCandidate, warnings: [String],
         resolvedAt: Date, timing: LiveResolutionTiming, browserCookieReadFailure: BrowserCookieReadFailure? = nil,
         webCacheScope: WebCacheScope = .memoryOnly) {
        self.room = room; self.candidates = candidates; self.selected = selected; self.warnings = warnings
        self.resolvedAt = resolvedAt; self.timing = timing
        self.browserCookieReadFailure = browserCookieReadFailure; self.webCacheScope = webCacheScope
    }

    public func toFlayerState(selected candidate: LiveStreamCandidate? = nil, hasDouyinPresentationHost: Bool = false) -> FlayerLiveState {
        let active = candidate ?? selected
        var variants: [FlayerLiveVariant] = [], lines: [FlayerLiveLine] = []
        var variantIDs = Set<String>(), lineIDs = Set<String>()
        for item in candidates {
            if variantIDs.insert(item.variantID).inserted { variants.append(item.uiVariant) }
            if lineIDs.insert(item.lineID).inserted { lines.append(.init(id: item.lineID, label: item.lineName)) }
        }
        return FlayerLiveState(platform: room.platform, roomID: room.roomID, roomTitle: room.title,
            streamer: room.streamer, avatarURL: room.avatarURL, viewerCount: room.viewerCount,
            startedAt: room.startedAt, variants: variants, selectedVariantID: active.variantID,
            lines: lines, selectedLineID: active.lineID, danmakuAvailable: LiveDanmakuSources.isAvailable(platformID: room.platform.id, hasDouyinPresentationHost: hasDouyinPresentationHost))
    }
}

public protocol LiveSiteAdapter: Sendable {
    var platform: FlayerLivePlatformInfo { get }
    func match(_ url: URL) -> FlayerLivePlatformMatch?
    func resolveRoom(_ match: FlayerLivePlatformMatch, session: LiveHTTPSession) async throws -> LiveRoomInfo
    func fetchStreams(_ room: LiveRoomInfo, session: LiveHTTPSession) async throws -> [LiveStreamCandidate]
}

public enum LiveNativeUtilities {
    public static let browserUserAgent = "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/145.0.0.0 Safari/537.36"
    public static func digest(_ value: String) -> String {
        SHA256.hash(data: Data(value.utf8)).map { String(format: "%02x", $0) }.joined()
    }
    public static func expiry(_ url: URL) -> Date? {
        let query = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
        for key in ["expires", "expire", "expires_at", "txTime", "wsTime", "deadline"] {
            if let raw = query.first(where: { $0.name.caseInsensitiveCompare(key) == .orderedSame })?.value {
                let seconds = ["wsTime", "txTime"].contains(key) ? UInt64(raw, radix: 16).map(Double.init) : Double(raw)
                if let lease = lease(seconds) { return lease }
            }
        }
        // A lease in the path, as YouTube's HLS manifests carry it: …/hls_playlist/expire/<epoch>/itag/…
        let path = url.pathComponents
        for index in path.indices.dropLast() where ["expire", "expires"].contains(path[index].lowercased()) {
            if let lease = lease(Double(path[index + 1])) { return lease }
        }
        return nil
    }
    /// An expiry time in seconds or milliseconds since 1970.
    static func lease(_ seconds: Double?) -> Date? {
        guard let seconds, seconds.isFinite else { return nil }
        let epoch = seconds > 10_000_000_000 ? seconds / 1000 : seconds
        // Huya also returns non-epoch sentinel values (e.g. 1).
        // They do not describe a lease and must not expire every line.
        return epoch >= 946_684_800 ? Date(timeIntervalSince1970: epoch) : nil
    }
    public static func url(_ base: String, _ items: [String: String]) throws -> URL {
        guard var components = URLComponents(string: base) else { throw NativeLiveError(.internalError, FL("直播接口地址配置错误")) }
        components.queryItems = items.keys.sorted().map { URLQueryItem(name: $0, value: items[$0]) }
        guard let url = components.url else { throw NativeLiveError(.internalError, FL("直播接口参数无效")) }
        return url
    }
    public static func object(_ data: Data) throws -> [String: Any] {
        guard let value = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw NativeLiveError(.livePlatformChanged, FL("直播平台返回格式已变化，请更新解析组件或重试"))
        }
        return value
    }
    public static func integer(_ value: Any?) -> Int? {
        if let n = value as? NSNumber { return n.intValue }; if let s = value as? String { return Int(s) }; return nil
    }
    /// Codec family name ("avc", "hevc", "vp9", "av1", ...) for a platform or
    /// extractor codec string; an unrecognised value is kept as reported.
    public static func codecName(_ raw: String?) -> String? {
        guard let raw, !raw.isEmpty else { return nil }
        let family = FlayerDecoderCapabilities.family(raw)
        return family == .other ? raw : family.rawValue
    }
    public static func clean(_ value: Any?, fallback: String = "") -> String {
        guard let value = value as? String else { return fallback }
        return String(value.unicodeScalars.filter { !CharacterSet.controlCharacters.contains($0) }.map(String.init).joined().prefix(500))
    }
}
