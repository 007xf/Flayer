import Foundation

/// Routing identities, not a promise that a platform's current API is working.
public enum LivePlatform: String, Codable, Sendable, CaseIterable {
    case twitch, youtube, bilibili, douyu, huya, douyin, kick
}

public enum LiveProvider: String, Codable, Sendable { case direct, streamlink, ytDLP }
public enum LiveTransport: String, Codable, Sendable { case hls, http, dash, flv }

public enum LiveInput: Equatable, Sendable {
    case directMedia(URL)
    case webpage(URL, LivePlatform)
    public var url: URL {
        switch self { case .directMedia(let url), .webpage(let url, _): return url }
    }
}

public struct LiveVariant: Equatable, Sendable, Identifiable, CustomStringConvertible {
    public let id: String
    public let label: String
    public let url: URL
    public let audioURL: URL?
    public let headers: [String: String]
    public let transport: LiveTransport
    public let height: Int
    /// Picture width; 0 when not reported.
    public let width: Int
    public let framesPerSecond: Double
    public let bitrate: Double
    public let audioOnly: Bool
    /// Extractor's `best` alias is useful when dimensions are unknown.
    public let preferred: Bool
    /// Extractor codec string (for example "vp09.00.51.08"); nil when not reported.
    public let videoCodec: String?
    /// Extractor dynamic range label ("SDR", "HDR10", "HLG"); nil when not reported.
    public let dynamicRange: String?

    public init(id: String, label: String, url: URL, headers: [String: String] = [:],
                transport: LiveTransport, height: Int = 0, framesPerSecond: Double = 0,
                bitrate: Double = 0, audioOnly: Bool = false, preferred: Bool = false, audioURL: URL? = nil,
                videoCodec: String? = nil, dynamicRange: String? = nil, width: Int = 0) {
        self.id = id; self.label = label; self.url = url; self.headers = headers
        self.audioURL = audioURL; self.videoCodec = videoCodec; self.dynamicRange = dynamicRange
        self.transport = transport; self.height = max(0, height); self.width = max(0, width)
        self.framesPerSecond = framesPerSecond.isFinite ? max(0, framesPerSecond) : 0
        self.bitrate = bitrate.isFinite ? max(0, bitrate) : 0
        self.audioOnly = audioOnly; self.preferred = preferred
    }

    // URLs often contain signed playback tokens; accidental interpolation must not leak them.
    public var description: String { "LiveVariant(\(transport.rawValue), \(height)p, \(LiveRedaction.url(url)))" }
}

public struct LiveQualityPolicy: Sendable {
    public var maximumHeight: Int?
    public var allowAudioOnly: Bool
    public var allowedTransports: Set<LiveTransport>
    public init(maximumHeight: Int? = nil, allowAudioOnly: Bool = false,
                allowedTransports: Set<LiveTransport> = [.hls, .http]) {
        self.maximumHeight = maximumHeight
        self.allowAudioOnly = allowAudioOnly
        self.allowedTransports = allowedTransports
    }

    /// Stable metadata ranking only. This does not pretend to measure CDN latency.
    public func select(from variants: [LiveVariant]) throws -> LiveVariant {
        let eligible = variants.filter { candidate in
            allowedTransports.contains(candidate.transport) && (allowAudioOnly || !candidate.audioOnly)
                && (maximumHeight.map { limit in candidate.height > 0 && candidate.height <= max(0, limit) } ?? true)
        }
        guard let selected = eligible.sorted(by: { lhs, rhs in
            if lhs.audioOnly != rhs.audioOnly { return !lhs.audioOnly }
            let lhsOriginal = lhs.preferred && lhs.height == 0
            let rhsOriginal = rhs.preferred && rhs.height == 0
            if lhsOriginal != rhsOriginal { return lhsOriginal }
            if lhs.height != rhs.height { return lhs.height > rhs.height }
            if lhs.preferred != rhs.preferred { return lhs.preferred }
            if lhs.framesPerSecond != rhs.framesPerSecond { return lhs.framesPerSecond > rhs.framesPerSecond }
            if lhs.bitrate != rhs.bitrate { return lhs.bitrate > rhs.bitrate }
            if lhs.transport != rhs.transport {
                let rank: [LiveTransport: Int] = [.hls: 4, .http: 3, .dash: 2, .flv: 1]
                return rank[lhs.transport, default: 0] > rank[rhs.transport, default: 0]
            }
            return lhs.id < rhs.id
        }).first else { throw LiveResolverError.noPlayableVariants }
        return selected
    }
}

public struct LiveResolution: Sendable, CustomStringConvertible {
    public let input: LiveInput
    public let provider: LiveProvider
    public let title: String
    public let variants: [LiveVariant]
    public let selected: LiveVariant
    /// nil means the helper did not establish live/vod status. A .m3u8 URL alone is not proof.
    public let isLive: Bool?
    public let warnings: [String]
    public let resolvedAt: Date
    public var platform: LivePlatform? {
        if case .webpage(_, let platform) = input { return platform }; return nil
    }
    public var description: String { "LiveResolution(\(provider.rawValue), \(variants.count) variants, \(selected))" }

    public func makeMediaSource() -> MediaSource {
        var source = MediaSource(url: selected.url, kind: .url, title: title)
        source.headers = selected.headers
        source.userAgent = selected.headers.first { $0.key.lowercased() == "user-agent" }?.value
        source.referer = selected.headers.first { $0.key.lowercased() == "referer" }?.value
        source.isLiveStream = isLive == true
        return source
    }
}

public enum LiveResolverError: Error, LocalizedError, Equatable, Sendable {
    case invalidURL, unsupportedScheme, credentialsNotAllowed, privateHostNotAllowed
    case unsupportedPlatform, missingDependencies, noPlayableVariants, drmProtected
    case invalidResponse(LiveProvider), helperFailed(LiveProvider, Int32)
    case launchFailed, timedOut, cancelled, outputTooLarge
    /// The text holds no http/https address.
    case noAddress
    /// A short link led outside its platform's own domains.
    case redirectNotAllowed
    /// A short link could not be resolved (no redirect, a bad answer, a network failure).
    case shortLinkFailed
    public var errorDescription: String? {
        switch self {
        case .invalidURL: return FL("网址无效，请输入完整的 HTTP 或 HTTPS 地址。")
        case .unsupportedScheme: return FL("网页解析仅接受 HTTP 或 HTTPS 地址。")
        case .credentialsNotAllowed: return FL("请不要在网址中嵌入账号或密码。")
        case .privateHostNotAllowed: return FL("网页解析不接受本机、内网或特殊用途地址。")
        case .unsupportedPlatform: return FL("暂不支持这个网站。可直接打开受支持的媒体链接。")
        case .missingDependencies: return FL("未找到 Streamlink 或 yt-dlp。请配置已安装的解析工具路径。")
        case .noPlayableVariants: return FL("未找到当前播放器可用的合并音视频流；页面可能没有可播放内容、需要登录，或只有分离轨道。")
        case .drmProtected: return FL("检测到受 DRM 保护的内容，无法作为普通媒体流播放。")
        case .invalidResponse(let provider): return FL("\(provider.rawValue) 返回的数据格式不受支持。")
        case .helperFailed(let provider, let code): return FL("\(provider.rawValue) 解析失败（退出码 \(code)）。平台可能限制访问或要求登录。")
        case .launchFailed: return FL("无法启动网页解析工具，请检查路径与执行权限。")
        case .timedOut: return FL("网页解析超时，请稍后重试。")
        case .cancelled: return FL("网页解析已取消。")
        case .outputTooLarge: return FL("解析工具输出超出大小限制。")
        case .noAddress: return FL("没有找到网址。请粘贴包含 http 或 https 网址的文字。")
        case .redirectNotAllowed: return FL("这个短链接指向了其他网站，已拒绝跟随。")
        case .shortLinkFailed: return FL("无法展开这个短链接，请检查网络后重试，或改用视频页面的完整网址。")
        }
    }
}

public enum LiveRedaction {
    /// Retain only origin: path, userinfo, query and fragment may all contain credentials.
    public static func url(_ url: URL) -> String {
        guard let scheme = url.scheme, let host = url.host else { return "[redacted URL]" }
        return "\(scheme)://\(host)" + (url.port.map { ":\($0)" } ?? "") + "/[redacted]"
    }
    public static func headers(_ headers: [String: String]) -> [String: String] {
        headers.mapValues { _ in "[redacted]" }
    }
}
