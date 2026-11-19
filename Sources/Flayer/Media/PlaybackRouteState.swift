import Foundation
import Observation

/// What the AirPlay control can do for the current media.
public enum AirPlayVideoOffer: Equatable, Sendable {
    /// AVPlayer owns the media: the system route picker can send it to a receiver.
    case ready
    /// mpv is playing media that AVFoundation can also play: switching engines enables AirPlay video.
    case switchToSystemEngine
    case unavailable(String)
}

/// The facts about the played source that decide AirPlay, captured once per open.
public struct AirPlaySourceFacts: Equatable, Sendable {
    public var isLocalFile: Bool
    public var containerExtension: String
    public var scheme: String
    public var requiresHeaders: Bool
    public var isLive: Bool
    public var isVirtual: Bool
    public var hasSeparateAudio: Bool

    public init(isLocalFile: Bool, containerExtension: String, scheme: String, requiresHeaders: Bool,
                isLive: Bool, isVirtual: Bool, hasSeparateAudio: Bool = false) {
        self.isLocalFile = isLocalFile; self.containerExtension = containerExtension.lowercased()
        self.scheme = scheme.lowercased(); self.requiresHeaders = requiresHeaders
        self.isLive = isLive; self.isVirtual = isVirtual; self.hasSeparateAudio = hasSeparateAudio
    }

    /// `playable` is the URL the engine actually loads (a resolved stream for web pages);
    /// `isLiveRoom` is true for anything the live resolver produced.
    public init(source playable: MediaSource, isLiveRoom: Bool) {
        self.init(isLocalFile: playable.isLocalFile, containerExtension: playable.url.pathExtension,
                  scheme: playable.url.scheme ?? "", requiresHeaders: AirPlayRoutingPolicy.requiresHeaders(playable),
                  isLive: isLiveRoom || playable.isLiveStream, isVirtual: playable.kind == .virtual,
                  hasSeparateAudio: playable.audioURL != nil)
    }
}

/// Pure AirPlay routing rules. A receiver fetches network URLs itself and only
/// AVPlayer can hand a video to it; mpv output never leaves the Mac.
public enum AirPlayRoutingPolicy {
    /// Containers AVFoundation opens without the (disabled) FFmpeg conversion.
    public static let systemPlayableExtensions: Set<String> = [
        "mp4", "m4v", "mov", "qt", "m4a", "m4b", "mp3", "aac", "adts", "wav", "aif", "aiff", "aifc", "caf",
        "3gp", "3g2", "m3u8",
    ]
    static let systemSchemes: Set<String> = ["file", "http", "https"]

    public static func offer(engine: FlayerEngineKind, isLocalFile: Bool, containerExtension: String, scheme: String,
                             requiresHeaders: Bool, isLive: Bool, isVirtual: Bool, avPlayable: Bool) -> AirPlayVideoOffer {
        // A virtual source is a merged timeline (a local EDL file) or a media-server stream whose token stays in mpv.
        if isVirtual {
            return .unavailable(scheme == "file" ? FL("合并时间线只能用 mpv 内核播放，无法投放到 AirPlay")
                                                 : FL("媒体服务器的流只能用 mpv 内核播放，无法投放到 AirPlay"))
        }
        if !isLocalFile && requiresHeaders { return .unavailable(FL("此流需要 Referer、Cookie 等请求头，AirPlay 接收端自行拉流时无法携带")) }
        if isLive { return .unavailable(FL("直播流由接收端自行拉取，签名地址与续期无法交给 AirPlay 接收端")) }
        if engine == .avfoundation { return .ready }
        if !avPlayable { return .unavailable(FL("系统内核无法播放此格式，AirPlay 视频需要系统内核")) }
        return .switchToSystemEngine
    }

    public static func offer(engine: FlayerEngineKind, facts: AirPlaySourceFacts, videoCodec: String? = nil,
                             decoders: FlayerDecoderCapabilities = .current) -> AirPlayVideoOffer {
        offer(engine: engine, isLocalFile: facts.isLocalFile, containerExtension: facts.containerExtension,
              scheme: facts.scheme, requiresHeaders: facts.requiresHeaders, isLive: facts.isLive, isVirtual: facts.isVirtual,
              avPlayable: !facts.hasSeparateAudio && isSystemPlayable(containerExtension: facts.containerExtension, scheme: facts.scheme,
                                                                      videoCodec: videoCodec, decoders: decoders))
    }

    /// Whether AVPlayer (with FFmpeg conversion off, as the coordinator runs it) can open the media.
    /// AV1 and VP9 decode only where VideoToolbox has hardware for them.
    public static func isSystemPlayable(containerExtension: String, scheme: String, videoCodec: String?,
                                        decoders: FlayerDecoderCapabilities = .current) -> Bool {
        guard systemSchemes.contains(scheme.lowercased()),
              systemPlayableExtensions.contains(containerExtension.lowercased()) else { return false }
        guard let videoCodec, !videoCodec.isEmpty else { return true }
        switch FlayerDecoderCapabilities.family(videoCodec) {
        case .avc, .hevc, .prores, .other: return true
        case .av1, .vp9: return decoders.isHardware(videoCodec)
        case .vvc, .apv: return false
        }
    }

    /// Headers a receiver cannot send. A User-Agent alone does not count: resolvers
    /// set it for politeness and receivers use their own.
    public static func requiresHeaders(_ source: MediaSource) -> Bool {
        if source.url.isFileURL { return false }
        if let referer = source.referer, !referer.isEmpty { return true }
        return source.headers.contains { key, value in key.lowercased() != "user-agent" && !value.isEmpty }
    }

    /// OSD text when a new open lands on mpv while AirPlay video was active.
    public static func handoffNotice(wasExternal: Bool, engine: FlayerEngineKind) -> String? {
        wasExternal && engine == .mpv ? FL("已切换到 mpv 内核，AirPlay 投放已结束") : nil
    }
}

/// Route state for the AirPlay control, owned by the coordinator and updated
/// from open and from each engine's state application.
@MainActor @Observable
public final class PlaybackRouteState {
    /// nil while nothing is open (or still opening).
    public private(set) var offer: AirPlayVideoOffer?
    public private(set) var externalPlaybackActive = false
    @ObservationIgnored private var facts: AirPlaySourceFacts?
    @ObservationIgnored private var engine: FlayerEngineKind?
    @ObservationIgnored private var videoCodec: String?
    /// AirPlay video was playing and nothing has ended it yet. Unlike `externalPlaybackActive`
    /// it survives opens (AVPlayer reports external playback again only once the new item
    /// plays on the receiver); an open that lands on mpv, a deselected route, an item that keeps
    /// playing on this Mac (`localPlaybackGrace`) and close clear it.
    @ObservationIgnored private(set) var airPlayIntended = false
    /// When the current item, kept on the system engine for AirPlay, was first seen playing here.
    @ObservationIgnored private var playingLocallySince: TimeInterval?
    /// How long an item kept for AirPlay may play here before the route is taken to have ended
    /// between opens (deselected, or the receiver went away) without AVPlayer reporting it.
    static let localPlaybackGrace: TimeInterval = 10
    @ObservationIgnored let clock: () -> TimeInterval
    /// The current media has been seen on the receiver (stale reports from before its engine was chosen do not count).
    @ObservationIgnored private var playedExternally = false
    /// The system engine failed the current media and automatic routing fell back to mpv.
    @ObservationIgnored private var systemEngineFailed = false
    @ObservationIgnored let decoders: FlayerDecoderCapabilities

    public convenience init(decoders: FlayerDecoderCapabilities = .current) {
        self.init(decoders: decoders, clock: { ProcessInfo.processInfo.systemUptime })
    }

    init(decoders: FlayerDecoderCapabilities, clock: @escaping () -> TimeInterval) { self.decoders = decoders; self.clock = clock }

    /// Before the engines stop for a new open.
    func willOpen() {
        facts = nil; engine = nil; videoCodec = nil; systemEngineFailed = false; playedExternally = false; playingLocallySince = nil
        set(offer: nil)
        if externalPlaybackActive { externalPlaybackActive = false }
    }

    /// The engine is chosen. Returns the OSD text when this open ends AirPlay video
    /// (also when a newer open superseded the one AirPlay was kept for).
    func didSelect(engine: FlayerEngineKind, facts: AirPlaySourceFacts) -> String? {
        self.facts = facts; self.engine = engine; videoCodec = nil
        let notice = AirPlayRoutingPolicy.handoffNotice(wasExternal: airPlayIntended, engine: engine)
        if engine == .mpv { airPlayIntended = false }
        recompute()
        return notice
    }

    /// `isPlaying`: the system engine is playing the current item (not loading, paused or ended).
    func update(engine: FlayerEngineKind, videoCodec: String?, externalPlaybackActive: Bool, isPlaying: Bool = false) {
        if externalPlaybackActive {
            airPlayIntended = true; playingLocallySince = nil
            if facts != nil { playedExternally = true }
        } else if playedExternally {
            // Seen on the receiver and now local again: the route picker chose this Mac.
            airPlayIntended = false; playedExternally = false
        } else if airPlayIntended, facts != nil, engine == .avfoundation, isPlaying {
            // Kept for AirPlay but playing here: the route ended before AVPlayer reported this item on it.
            let now = clock()
            if let since = playingLocallySince {
                if now - since >= Self.localPlaybackGrace { airPlayIntended = false; playingLocallySince = nil }
            } else { playingLocallySince = now }
        }
        if self.externalPlaybackActive != externalPlaybackActive { self.externalPlaybackActive = externalPlaybackActive }
        guard facts != nil, self.engine != engine || self.videoCodec != videoCodec else { return }
        self.engine = engine; self.videoCodec = videoCodec
        recompute()
    }

    /// Whether an automatically routed open stays on AVFoundation so AirPlay video continues
    /// (a playlist advance, a forwarded single file). Only a single item qualifies. `facts`
    /// describe the source as the engine loads it (launch headers, live resolution); `videoCodec`
    /// and `avPlayable` come from the routing probe when it ran. The caller has already let
    /// explicit and configured engines and attached subtitles choose.
    func keepsAirPlay(_ source: FlayerOpenRequest.Source, facts: AirPlaySourceFacts, videoCodec: String?, avPlayable: Bool?) -> Bool {
        guard airPlayIntended, avPlayable != false else { return false }
        switch source {
        case .url: break
        case .files(let urls) where urls.count == 1: break
        default: return false
        }
        return AirPlayRoutingPolicy.offer(engine: .mpv, facts: facts, videoCodec: videoCodec, decoders: decoders) == .switchToSystemEngine
    }

    /// Automatic routing gave up on the system engine for this media and plays it on mpv.
    /// Returns the OSD text when that ends AirPlay video.
    func systemEngineDidFail() -> String? {
        let wasExternal = airPlayIntended
        airPlayIntended = false; systemEngineFailed = true; playedExternally = false
        if facts != nil { engine = .mpv; recompute() }
        return wasExternal ? FL("系统内核无法播放此视频，已改用 mpv，AirPlay 投放已结束") : nil
    }

    func reset() {
        facts = nil; engine = nil; videoCodec = nil; airPlayIntended = false; systemEngineFailed = false; playedExternally = false
        playingLocallySince = nil
        set(offer: nil)
        if externalPlaybackActive { externalPlaybackActive = false }
    }

    private func recompute() {
        guard let facts, let engine else { set(offer: nil); return }
        let offer = AirPlayRoutingPolicy.offer(engine: engine, facts: facts, videoCodec: videoCodec, decoders: decoders)
        // Switching back would replay the failure (or a black picture) instead of reaching a receiver.
        set(offer: systemEngineFailed && offer == .switchToSystemEngine ? .unavailable(FL("系统内核无法解码此视频，AirPlay 视频需要系统内核")) : offer)
    }

    private func set(offer value: AirPlayVideoOffer?) { if offer != value { offer = value } }
}
