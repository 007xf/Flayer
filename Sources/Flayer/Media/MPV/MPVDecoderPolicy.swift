import Foundation

/// The one place that turns the hardware-decoding preference into mpv's `hwdec`
/// value. Init, every open and every filter change ask here, so switching
/// hardware decoding off reaches the next open as "no" instead of being skipped.
public enum MPVDecoderPolicy {
    /// - Parameter needsSoftwareFrames: CPU video filters or deinterlacing are active,
    ///   so VideoToolbox copies frames back instead of handing IOSurfaces to the GL interop.
    public static func hwdec(enabled: Bool, renderMode: MPVRenderMode, needsSoftwareFrames: Bool) -> String {
        // The software display surface (tests, CLI) keeps CPU decoding as before.
        guard enabled, renderMode == .openGL else { return "no" }
        return needsSoftwareFrames ? "videotoolbox-copy" : "videotoolbox"
    }

    /// The decode half of the renderer string: the VideoToolbox path, or which
    /// software decoder runs (libdav1d, vvc, hevc…) when none is active.
    public static func decoderDescription(hwdec: String, decoder: String?) -> String {
        switch hwdec {
        case "videotoolbox": return "VideoToolbox"
        case "videotoolbox-copy": return "VideoToolbox (copy)"
        case "", "no":
            guard let decoder, !decoder.isEmpty else { return FL("软件解码") }
            return FL("软件解码 (\(decoder))")
        default: return hwdec
        }
    }
}

/// 画质预设: a budget ceiling for scaling work. Every tier sets explicit scaler options, the same at launch and
/// when switched while mpv runs; none uses mpv's `high-quality` profile. Lanczos scales luma and chroma,
/// hermite handles downscaling, `fruit` dithers and no ringing suppression is configured. Linear-light
/// downscaling and sigmoid upscaling are on except in `.fast`, which uses bilinear scalers and no dithering.
/// The tiers differ in the shader ceiling they allow (`shaderCeiling`), not in these options.
public enum MPVVideoQualityPreset: String, Codable, Sendable, CaseIterable {
    case high, balanced, fast

    /// The highest shader level the tier allows for automatic selection: 0 none, 2 lightweight shaders
    /// (RAVU, SSimSuperRes), 3 neural upscaling (FSRCNNX 8). Level 1 is plain Lanczos.
    public var shaderCeiling: Int {
        switch self { case .high: return 3; case .balanced: return 2; case .fast: return 0 }
    }

    /// The tier's options as mpv string values, in the order they are written.
    var options: [(String, String)] {
        let fast = self == .fast
        let yes = fast ? "no" : "yes"
        return [("scale", fast ? "bilinear" : "lanczos"), ("cscale", fast ? "bilinear" : "lanczos"),
                ("dscale", fast ? "bilinear" : "hermite"), ("dither", fast ? "no" : "fruit"),
                ("scale-antiring", "0"), ("cscale-antiring", "0"), ("dscale-antiring", "0"),
                ("correct-downscaling", yes), ("linear-downscaling", yes), ("sigmoid-upscaling", yes)]
            + hdrToneMappingOptions
    }

    /// The HDR tone-mapping tuning that mpv's `high-quality` and `fast` profiles carried and that no longer comes
    /// with them: high and balanced keep the high-quality values (peak percentile 99.995, contrast recovery 0.30),
    /// fast keeps mpv's defaults with delayed peak detection allowed, as its profile had. Whether peak detection runs
    /// at all stays with the colour settings (`hdr-compute-peak`).
    private var hdrToneMappingOptions: [(String, String)] {
        self == .fast
            ? [("hdr-peak-percentile", "100"), ("hdr-contrast-recovery", "0"), ("allow-delayed-peak-detect", "yes")]
            : [("hdr-peak-percentile", "99.995"), ("hdr-contrast-recovery", "0.3"), ("allow-delayed-peak-detect", "no")]
    }

    /// Options set before mpv initialises: the same values `mutations` writes at run time.
    var initOptions: [(String, String)] { options }

    /// The same options, written as one transaction when the tier changes while mpv runs. Peak detection
    /// stays with the colour settings.
    public var mutations: [MPVPropertyMutation] {
        options.map { key, value in
            switch key {
            case "correct-downscaling", "linear-downscaling", "sigmoid-upscaling": return .flag(key, value == "yes")
            case "scale-antiring", "cscale-antiring", "dscale-antiring": return .number(key, 0)
            case "allow-delayed-peak-detect": return .flag(key, value == "yes")
            case "hdr-peak-percentile", "hdr-contrast-recovery": return .number(key, Double(value) ?? 0)
            default: return .string(key, value)
            }
        }
    }
}
