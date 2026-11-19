import CoreMedia
import Darwin
import Foundation
import VideoToolbox

/// What this Mac can decode in hardware, asked from VideoToolbox once.
/// Engine routing and live/web variant ranking read it so that "the most
/// advanced codec" never means a stream the machine can only decode in software.
public struct FlayerDecoderCapabilities: Sendable, Equatable {
    public enum Family: String, Sendable, CaseIterable, Comparable {
        case avc, hevc, vp9, av1, vvc, prores, apv, other
        public static func < (a: Family, b: Family) -> Bool { a.rawValue < b.rawValue }
    }

    public var hardware: Set<Family>
    public var performanceCores: Int

    public init(hardware: Set<Family>, performanceCores: Int = 4) {
        self.hardware = hardware; self.performanceCores = max(1, performanceCores)
    }

    public static let current = probe()

    public static func probe() -> FlayerDecoderCapabilities {
        // VP9 is a supplemental decoder: it has to be registered before VideoToolbox reports it.
        VTRegisterSupplementalVideoDecoderIfAvailable(kCMVideoCodecType_VP9)
        let probes: [(Family, CMVideoCodecType)] = [
            (.avc, kCMVideoCodecType_H264), (.hevc, kCMVideoCodecType_HEVC), (.vp9, kCMVideoCodecType_VP9),
            (.av1, fourCC("av01")), (.prores, kCMVideoCodecType_AppleProRes422),
        ]
        var hardware = Set<Family>()
        for (family, codec) in probes where VTIsHardwareDecodeSupported(codec) { hardware.insert(family) }
        var cores: Int32 = 0, size = MemoryLayout<Int32>.size
        if sysctlbyname("hw.perflevel0.physicalcpu", &cores, &size, nil, 0) != 0 || cores <= 0 {
            cores = Int32(ProcessInfo.processInfo.activeProcessorCount)
        }
        return FlayerDecoderCapabilities(hardware: hardware, performanceCores: Int(cores))
    }

    /// Normalizes container FourCCs, RFC 6381 codec strings, mpv/FFmpeg codec
    /// names and platform labels to one family.
    public static func family(_ raw: String?) -> Family {
        guard let raw = raw?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(), !raw.isEmpty else { return .other }
        let head = String(raw.split(separator: ".").first ?? Substring(raw))
        switch head {
        case "avc", "avc1", "avc3", "h264", "264", "h.264": return .avc
        case "hevc", "hvc1", "hev1", "h265", "265", "h.265", "bytevc1", "dvh1", "dvhe": return .hevc
        case "vp9", "vp09": return .vp9
        case "av1", "av01", "dav1", "libdav1d": return .av1
        case "vvc", "vvc1", "vvi1", "h266", "266", "h.266": return .vvc
        case "prores", "ap4h", "ap4x", "apch", "apcn", "apcs", "apco", "aprn", "aprh": return .prores
        case "apv", "apv1": return .apv
        default:
            if raw.contains("hevc") || raw.contains("h.265") { return .hevc }
            if raw.contains("av1") { return .av1 }
            if raw.contains("avc") || raw.contains("h.264") { return .avc }
            if raw.contains("vp9") { return .vp9 }
            return .other
        }
    }

    public func isHardware(_ codec: String?) -> Bool { hardware.contains(Self.family(codec)) }

    /// Codecs streamlink may request from Twitch: HEVC/AV1 renditions only when
    /// they can be decoded in hardware here.
    public var twitchSupportedCodecs: String {
        var codecs = ["h264"]
        if hardware.contains(.hevc) { codecs.append("h265") }
        if hardware.contains(.av1) { codecs.append("av1") }
        return codecs.joined(separator: ",")
    }

    private static func fourCC(_ text: String) -> CMVideoCodecType {
        text.utf8.prefix(4).reduce(0) { ($0 << 8) | CMVideoCodecType($1) }
    }
}
