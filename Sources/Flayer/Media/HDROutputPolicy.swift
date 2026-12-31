import AppKit
import AVFoundation

/// What the screen showing the video can do with HDR. The coordinator reads the
/// window's screen; tests inject numbers.
public struct HDRDisplayCapability: Equatable, Sendable {
    /// Headroom above SDR white the screen can reach at all (1 = SDR panel).
    public var potentialHeadroom: Double
    /// Headroom available right now (brightness and power settings lower it).
    public var currentHeadroom: Double
    /// AVPlayer.eligibleForHDRPlayback: the system presents HDR on this Mac.
    public var systemEligible: Bool
    public init(potentialHeadroom: Double, currentHeadroom: Double, systemEligible: Bool) {
        self.potentialHeadroom = potentialHeadroom; self.currentHeadroom = currentHeadroom; self.systemEligible = systemEligible
    }
    public var supportsEDR: Bool { potentialHeadroom > 1.0 && systemEligible }
    public static let sdr = HDRDisplayCapability(potentialHeadroom: 1, currentHeadroom: 1, systemEligible: false)

    @MainActor public static func current(for screen: NSScreen?) -> HDRDisplayCapability {
        current(for: screen, readEligibility: { AVPlayer.eligibleForHDRPlayback })
    }

    @MainActor static func current(for screen: NSScreen?, readEligibility: @MainActor () -> Bool) -> HDRDisplayCapability {
        guard let screen = screen ?? NSScreen.main else { return .sdr }
        return .init(potentialHeadroom: Double(screen.maximumPotentialExtendedDynamicRangeColorComponentValue),
                     currentHeadroom: Double(screen.maximumExtendedDynamicRangeColorComponentValue),
                     systemEligible: readEligibility())
    }
}

public enum HDROutputMode: String, Sendable, CaseIterable {
    /// SDR content, shown as it is.
    case sdr
    /// AVPlayerLayer presents HDR natively on an EDR screen.
    case systemEDR
    /// AVPlayerLayer maps HDR to the SDR screen itself.
    case systemToneMapped
    /// mpv writes PQ/HLG into a float, BT.2100-tagged layer (experimental).
    case mpvEDR
    /// mpv tone-maps HDR into its 8-bit SDR output.
    case mpvToneMapped
    public var isEDR: Bool { self == .systemEDR || self == .mpvEDR }
    public var isToneMapped: Bool { self == .systemToneMapped || self == .mpvToneMapped }
}

/// Everything engine selection and the HDR output state depend on.
public struct PlaybackRoutingInput: Equatable {
    public var explicitEngine: FlayerEngineKind?
    public var isVirtual: Bool
    public var isLocalFile: Bool
    public var isLive: Bool
    public var containerExtension: String
    /// nil when the source was not probed (other containers, network sources, explicit engines).
    public var hdr: HDRMetadata?
    /// First video track's FourCC or codec name.
    public var videoCodec: String?
    /// AVAsset.isPlayable; nil when not probed.
    public var avPlayable: Bool?
    public var decoders: FlayerDecoderCapabilities
    public var display: HDRDisplayCapability
    /// HDR 原生显示 preference.
    public var nativeHDR: Bool
    /// The mpv backend runs on a float framebuffer (experimental EDR output).
    public var mpvEDRAllowed: Bool
    public init(explicitEngine: FlayerEngineKind? = nil, isVirtual: Bool = false, isLocalFile: Bool = true, isLive: Bool = false,
                containerExtension: String = "", hdr: HDRMetadata? = nil, videoCodec: String? = nil, avPlayable: Bool? = nil,
                decoders: FlayerDecoderCapabilities, display: HDRDisplayCapability, nativeHDR: Bool = true, mpvEDRAllowed: Bool = false) {
        self.explicitEngine = explicitEngine; self.isVirtual = isVirtual; self.isLocalFile = isLocalFile; self.isLive = isLive
        self.containerExtension = containerExtension; self.hdr = hdr; self.videoCodec = videoCodec; self.avPlayable = avPlayable
        self.decoders = decoders; self.display = display; self.nativeHDR = nativeHDR; self.mpvEDRAllowed = mpvEDRAllowed
    }
}

public struct PlaybackRoutingDecision: Equatable, Sendable {
    public let engine: FlayerEngineKind
    public let output: HDROutputMode
    /// Why HDR is shown this way (badge tooltip); nil for SDR.
    public let reason: String?
}

/// One pure decision for engine and HDR output. Automatic selection keeps mpv for
/// everything except HDR the system engine can present better: local MP4/MOV that
/// AVFoundation plays and this Mac decodes in hardware, and Dolby Vision, which
/// only AVFoundation reshapes. mpv shows a Dolby Vision base layer that is HDR10,
/// HLG or SDR correctly; only profile 5 (or an unknown profile) is kept from mpv EDR.
public enum PlaybackRoutingPolicy {
    public static let systemContainers: Set<String> = ["mp4", "mov", "m4v"]

    public static func decide(_ input: PlaybackRoutingInput) -> PlaybackRoutingDecision {
        let hdr = input.hdr?.isHDR == true, dolbyVision = input.hdr?.isDolbyVision == true
        let reshaping = input.hdr?.dolbyVisionNeedsReshaping == true
        func system() -> PlaybackRoutingDecision {
            guard hdr else { return .init(engine: .avfoundation, output: .sdr, reason: nil) }
            if input.display.supportsEDR { return .init(engine: .avfoundation, output: .systemEDR, reason: FL("系统内核输出 HDR（EDR）")) }
            return .init(engine: .avfoundation, output: .systemToneMapped, reason: FL("当前屏幕不支持 EDR，系统内核将 HDR 映射到 SDR"))
        }
        func mpv(_ reason: String) -> PlaybackRoutingDecision {
            guard hdr else { return .init(engine: .mpv, output: .sdr, reason: nil) }
            if input.mpvEDRAllowed, input.nativeHDR, input.display.supportsEDR, !reshaping {
                return .init(engine: .mpv, output: .mpvEDR, reason: FL("mpv 内核 EDR 输出（实验）"))
            }
            return .init(engine: .mpv, output: .mpvToneMapped, reason: reason)
        }
        let dolbyVisionOnMPV = FL("杜比视界需系统内核播放 MP4/MOV；mpv 无法还原其颜色")
        if let engine = input.explicitEngine {
            return engine == .avfoundation ? system() : mpv(reshaping ? dolbyVisionOnMPV : FL("mpv 将 HDR 映射到 SDR"))
        }
        if input.isVirtual || !hdr { return .init(engine: .mpv, output: .sdr, reason: nil) }
        let container = input.isLocalFile && !input.isLive && input.avPlayable == true
            && systemContainers.contains(input.containerExtension.lowercased())
        let decodable = systemDecodable(input.videoCodec, decoders: input.decoders)
        if container, decodable, dolbyVision || input.nativeHDR { return system() }
        if reshaping { return mpv(container ? FL("此 Mac 不能硬解该杜比视界编码；mpv 无法还原其颜色") : dolbyVisionOnMPV) }
        if !input.nativeHDR { return mpv(FL("已关闭 HDR 原生显示，由 mpv 映射到 SDR")) }
        if container { return mpv(FL("此 Mac 不能硬解该 HDR 编码，由 mpv 映射到 SDR")) }
        return mpv(FL("此格式由 mpv 播放，HDR 映射到 SDR"))
    }

    /// Subtitles added to the system engine or attached to an open need mpv, which renders
    /// styled subtitles. Dolby Vision the system engine reshapes stays there instead: mpv
    /// would show it in the wrong colours, so switching is left to the user.
    public static func keepsSystemEngineForSubtitles(_ input: PlaybackRoutingInput) -> Bool {
        input.hdr?.dolbyVisionNeedsReshaping == true && decide(input).engine == .avfoundation
    }

    /// Codecs AVFoundation presents for HDR here: HEVC, AV1 and H.264 only with
    /// VideoToolbox hardware (AV1 needs M3 or later); ProRes always ships with macOS.
    public static func systemDecodable(_ codec: String?, decoders: FlayerDecoderCapabilities) -> Bool {
        switch FlayerDecoderCapabilities.family(codec) {
        case .hevc, .av1, .avc: return decoders.isHardware(codec)
        case .prores: return true
        default: return false
        }
    }
}

/// mpv's colour targets for an output mode. EDR output writes the source's own
/// BT.2100 transfer at full peak and lets Core Animation map it to the screen's
/// headroom, without the ICC profile (mpv's ICC path replaces the BT.2100 targets
/// with display-referred SDR); every other mode writes the user's colour settings unchanged.
public enum MPVHDROutputPlan {
    /// The tag the mpv layer needs: EDR follows the source transfer; otherwise the
    /// user's target transfer, so PQ written by mpv is never shown as SDR.
    public static func layerOutput(output: HDROutputMode, sourceTransfer: String?, user: AdvancedColorSettings) -> MPVLayerOutput {
        if output == .mpvEDR {
            let transfer = sourceTransfer?.lowercased() ?? ""
            return transfer.contains("hlg") || transfer.contains("b67") ? .hlg : .pq
        }
        return user.targetTransfer == .pq ? .pq : .sdr
    }

    public static func mutations(output: HDROutputMode, layer: MPVLayerOutput, user: AdvancedColorSettings) -> [MPVPropertyMutation] {
        let edr = output == .mpvEDR
        return [
            .flag("icc-profile-auto", false), .string("icc-profile", edr ? "" : user.iccProfile?.path ?? ""),
            .string("tone-mapping", user.toneMapping.rawValue),
            .string("target-prim", edr ? "bt.2020" : user.targetPrimaries.rawValue),
            .string("target-trc", edr ? (layer == .hlg ? "hlg" : "pq") : user.targetTransfer.rawValue),
            .string("target-peak", edr ? "auto" : (user.targetPeakNits.map(decimal) ?? "auto")),
            .string("hdr-compute-peak", !edr && user.computeHDRPeak ? "yes" : "no")
        ]
    }

    private static func decimal(_ value: Double) -> String { String(format: "%.9g", locale: Locale(identifier: "en_US_POSIX"), value) }
}

/// HDR output state for the badge and the settings window (outside the frozen contract).
@MainActor @Observable
public final class FlayerHDRPresentation {
    public internal(set) var output: HDROutputMode = .sdr
    public internal(set) var reason: String?
    public internal(set) var display: HDRDisplayCapability = .sdr
    public init() {}
}
