import Foundation

// Smart picture-effect selection, the pure half: inputs describe the source, the output, the power state
// and the user's choices; the plan says which shaders, tunables and mpv options to use and why. No AppKit,
// no mpv, no clock: the same inputs always give the same plan. The applier lives in `PictureEffectController`.

/// How the picture effects are chosen. `custom` leaves the user's own shader chain in charge.
public enum PictureEffectMode: String, Codable, CaseIterable, Sendable {
    case smart, balanced, anime, sharp, off, custom

    public var title: String {
        switch self {
        case .smart: return FL("智能")
        case .balanced: return FL("轻量")
        case .anime: return FL("动画")
        case .sharp: return FL("锐利")
        case .off: return FL("关闭")
        case .custom: return FL("自定义")
        }
    }
}

/// The three Anime4K chains. Only `c` is ever chosen automatically; `a` and `b` sharpen and lower fidelity
/// on photographs, so they are an explicit choice in anime mode.
public enum PictureEffectAnimeChain: String, Codable, CaseIterable, Sendable {
    case c, a, b

    public var title: String {
        switch self {
        case .c: return FL("模式 C（降噪放大）")
        case .a: return FL("模式 A（修复锐化）")
        case .b: return FL("模式 B（柔和修复）")
        }
    }
}

public enum PictureEffectAnimeHint: String, Codable, Sendable { case none, likely, explicit }
public enum PictureEffectThermal: Int, Codable, Comparable, Sendable {
    case nominal = 0, fair, serious, critical
    public static func < (lhs: Self, rhs: Self) -> Bool { lhs.rawValue < rhs.rawValue }
}
public enum PictureEffectGPUClass: String, Codable, Sendable { case appleSilicon, other }

/// Everything the policy looks at. Sizes are pixels; `sourceWidth`/`sourceHeight` are the display size of
/// the picture (after rotation and pixel aspect).
public struct PictureEffectInputs: Equatable, Sendable {
    public var sourceWidth: Double
    public var sourceHeight: Double
    public var outputWidth: Double
    public var outputHeight: Double
    public var frameRate: Double?
    public var isHDR = false
    public var bitDepth: Int?
    public var codec: String?
    /// Video bitrate in bits per second.
    public var bitrate: Double?
    public var isLive = false
    public var isNetworkSource = false
    /// Coded (stored) size of the picture, for bits per pixel; the display size above differs for anamorphic sources.
    public var codedWidth: Double?
    public var codedHeight: Double?
    public var animeHint: PictureEffectAnimeHint = .none
    public var lowPowerMode = false
    public var onBattery = false
    public var limitOnBattery = true
    public var thermal: PictureEffectThermal = .nominal
    /// `MPVVideoQualityPreset.shaderCeiling`: 0, 2 or 3.
    public var tierCeiling = 3
    public var gpuClass: PictureEffectGPUClass = .appleSilicon
    /// The highest level a slow run on this kind of material taught the player to use.
    public var learnedCeiling: Int?
    public var mode: PictureEffectMode = .smart
    public var animeChain: PictureEffectAnimeChain = .c
    public var sharpenLevel: ShaderSharpenLevel = .standard
    /// Shaders that could not be loaded; the plan leaves them out and settles for what remains.
    public var unavailableShaders: Set<String> = []

    public init(sourceWidth: Double, sourceHeight: Double, outputWidth: Double, outputHeight: Double, frameRate: Double? = nil) {
        self.sourceWidth = sourceWidth; self.sourceHeight = sourceHeight
        self.outputWidth = outputWidth; self.outputHeight = outputHeight; self.frameRate = frameRate
    }
}

/// Why a plan looks the way it does; the explanation line is built from these, tests assert on them.
public enum PictureEffectReason: String, Sendable, CaseIterable {
    case modeOff, hdrSource, noUpscaleNeeded, neuralUpscale, lightUpscale, builtInScaling
    case compressedSource, assumedCompressed, veryLowBitrate, animeContent, animeMode, sharpened, debanded
    case powerSaving, thermal, battery, highFrameRate, gpuLimit, learnedLimit, downscaling
}

/// The mpv options a plan writes, besides the shader list.
public struct PictureEffectOptions: Equatable, Sendable {
    public var scale: String
    public var cscale: String
    public var deband: Bool
    /// The values written with `deband`; nil when deband is off.
    public var debandSet: MPVDebandSet?
}

public struct PictureEffectPlan: Equatable, Sendable {
    /// Shader ids in order.
    public var shaders: [String]
    /// Adjusted `#define` values per shader id (the sharpener's level).
    public var tunables: [String: [String: Double]]
    public var options: PictureEffectOptions
    /// 0 bilinear, 1 Lanczos, 2 lightweight shader, 3 neural upscaling.
    public var level: Int
    public var reasons: [PictureEffectReason]
    /// One localized line: what is active, and why.
    public var explanation: String
}

public enum PictureEffectPolicy {
    // MARK: Thresholds
    // The numbers below are heuristics of this design, set from still-image measurements on one machine
    // (see docs/PICTURE_EFFECTS.md); none is a standard. Change them together with their tests.

    /// Upscaling ratio at which the CNN / RAVU ladder starts to pay off (the SSimSuperRes gain at 1.25x is within noise).
    static let upscaleRatioMinimum = 1.3
    /// From this ratio RAVU (level 2) replaces SSimSuperRes; below it RAVU loses against Lanczos.
    static let ravuRatioMinimum = 1.9
    /// Below this ratio the picture is shown smaller than the source; between it and the upscale minimum it is near 1:1.
    static let downscaleRatioMaximum = 0.95
    /// Anime4K needs at least this ratio (its own upscale stages engage from 1.2).
    static let animeRatioMinimum = 1.2
    /// Above this ratio the sharpener runs after scaling (OUTPUT hook), else on the source (MAIN hook).
    static let sharpenAfterScalingRatio = 1.05
    /// Frame rates above this count as "high" (one ladder step lower).
    static let highFrameRate = 31.0
    /// Bits per pixel (bitrate / (width * height * fps)) below which an H.264 source counts as compressed, and as very low.
    static let compressedBitsPerPixel = 0.07
    static let veryLowBitsPerPixel = 0.03
    /// Codec efficiency: HEVC, AV1 and VP9 reach the same quality at about half the bits of H.264.
    static let efficientCodecFactor = 0.5
    /// Frame rate assumed for bits per pixel when the rate is unknown.
    static let assumedFrameRate = 24.0
    /// Largest source (display pixels) that gets the neural upscaler. The timing report's fit rule (mean and p95 within
    /// the frame budget) passes FSRCNNX 8 for 720p sources up to 4K and for 1080p to 1440p, and rejects it for 1080p to
    /// 3024x1701 and to 4K on the machine measured; its cost follows the source pixels, so the limit sits between
    /// 900p (1.44 Mpx) and 1080p (2.07 Mpx). A heuristic of this design.
    static let neuralMaxSourcePixels = 1_500_000.0
    /// Largest source that still gets the lightweight RAVU upscaler above 31 fps (RAVU Lite fits 60 fps at 720p and
    /// below, 30 fps only at 1080p). Same limit and same status as above.
    static let lightHighFrameRateMaxSourcePixels = 1_500_000.0

    // MARK: Derived facts (also used by the learned-ceiling key)

    /// min(outW/srcW, outH/srcH); 1 when a dimension is not a positive finite number.
    public static func ratio(_ i: PictureEffectInputs) -> Double {
        let values = [i.sourceWidth, i.sourceHeight, i.outputWidth, i.outputHeight]
        guard values.allSatisfy({ $0.isFinite && $0 > 0 }) else { return 1 }
        return min(i.outputWidth / i.sourceWidth, i.outputHeight / i.sourceHeight)
    }

    public static func isHighFrameRate(_ fps: Double?) -> Bool {
        guard let fps, fps.isFinite else { return false }
        return fps > highFrameRate
    }

    public enum SourceQuality: Equatable, Sendable { case clean, compressed, veryLow }

    public static func codecFactor(_ codec: String?) -> Double {
        // mpv reports descriptions such as "H.265 / HEVC (...)" and "Google VP9"; the family normaliser knows them.
        switch FlayerDecoderCapabilities.family(codec) {
        case .hevc, .av1, .vp9: return efficientCodecFactor
        default: return 1
        }
    }

    public static func sourceQuality(_ i: PictureEffectInputs) -> SourceQuality {
        // Bits per pixel count the stored pixels; the display size only decides the ratio.
        let coded = [i.codedWidth, i.codedHeight].compactMap { $0 }
        let sizes = coded.count == 2 && coded.allSatisfy({ $0.isFinite && $0 > 0 }) ? coded : [i.sourceWidth, i.sourceHeight]
        guard let bitrate = i.bitrate, bitrate.isFinite, bitrate > 0, sizes.allSatisfy({ $0.isFinite && $0 > 0 }) else {
            return (i.isLive || i.isNetworkSource) ? .compressed : .clean
        }
        let fps = (i.frameRate.map { $0.isFinite && $0 > 0 } ?? false) ? i.frameRate! : assumedFrameRate
        let bpp = bitrate / (sizes[0] * sizes[1] * fps)
        let factor = codecFactor(i.codec)
        if bpp < veryLowBitsPerPixel * factor { return .veryLow }
        if bpp < compressedBitsPerPixel * factor { return .compressed }
        return .clean
    }

    // MARK: Plan

    /// The plan for the inputs, or nil in custom mode (the user's own chain applies).
    public static func plan(_ i: PictureEffectInputs) -> PictureEffectPlan? {
        guard i.mode != .custom else { return nil }
        let tierScaler = i.tierCeiling <= 0 ? "bilinear" : "lanczos"
        func options(level: Int, cscale: String? = nil, deband: MPVDebandSet? = nil) -> PictureEffectOptions {
            PictureEffectOptions(scale: level >= 1 ? "lanczos" : "bilinear", cscale: cscale ?? tierScaler,
                                 deband: deband != nil, debandSet: deband)
        }
        if i.mode == .off {
            let level = i.tierCeiling <= 0 ? 0 : 1
            return finish(shaders: [], tunables: [:], options: options(level: level), level: level, reasons: [.modeOff], inputs: i)
        }

        // Ceiling: what the machine, the tier and the situation allow.
        var reasons: [PictureEffectReason] = []
        var ceiling = min(max(i.tierCeiling, 0), 3)
        if i.gpuClass == .other, ceiling > 2 { ceiling = 2; reasons.append(.gpuLimit) }
        if let learned = i.learnedCeiling, learned < ceiling { ceiling = max(learned, 0); reasons.append(.learnedLimit) }
        if i.mode == .balanced { ceiling = min(ceiling, 2) }
        if i.lowPowerMode || i.thermal >= .serious, ceiling > 1 {
            ceiling = 1; reasons.append(i.lowPowerMode ? .powerSaving : .thermal)
        }
        if i.onBattery, i.limitOnBattery, ceiling > 2 { ceiling = 2; reasons.append(.battery) }
        if isHighFrameRate(i.frameRate) {
            let lowered = max(ceiling - 1, min(ceiling, 1))
            if lowered < ceiling { ceiling = lowered; reasons.append(.highFrameRate) }
        }

        if i.isHDR {
            let level = min(ceiling, 1)
            return finish(shaders: [], tunables: [:], options: options(level: level), level: level, reasons: [.hdrSource], inputs: i)
        }

        let r = ratio(i)
        let quality = sourceQuality(i)
        let compressed = quality != .clean
        var base = livePlan(ceiling: compressed ? min(ceiling, 1) : ceiling, ratio: r, inputs: i)
        var ladder = true
        if compressed {
            let measured = (i.bitrate.map { $0.isFinite && $0 > 0 } ?? false)
            reasons.append(quality == .veryLow ? .veryLowBitrate : (measured ? .compressedSource : .assumedCompressed))
        }

        // Anime: an explicit mode always, a detected one for smart and sharp, never for balanced.
        let animeAllowed = i.mode == .anime || (i.mode != .balanced && i.animeHint != .none)
        var deband = debandSet(quality: quality, bitDepth: i.bitDepth)
        var cscale = tierScaler
        if i.mode == .anime || (animeAllowed && r >= animeRatioMinimum && ceiling >= 2) {
            let wantedChain = i.mode == .anime ? i.animeChain : PictureEffectAnimeChain.c
            let ids = MPVShaderLibrary.animeChainIDs(wantedChain)
            let chainUsable = ceiling >= 2 && ids.allSatisfy { !i.unavailableShaders.contains($0) }
            let cfl = !i.unavailableShaders.contains("cflLite")
            if i.mode == .anime {
                let shaders = (chainUsable ? ids : []) + (cfl ? ["cflLite"] : [])
                let level = chainUsable ? 3 : min(ceiling, 1)
                if !cfl { cscale = "bilinear" }
                base = (shaders, level, [:])
                deband = MPVDebandSet.standard
                reasons.append(.animeMode); ladder = false
            } else if chainUsable, !isHighFrameRate(i.frameRate) {
                // The chain costs about as much as FSRCNNX 8 (30 fps at best on the machine measured): not for 60 fps.
                base = (ids, 3, [:])
                reasons.append(.animeContent); ladder = false
            }
        }
        if ladder { reasons.append(contentsOf: ladderReasons(base.0, ratio: r, level: base.1)) }

        var shaders = base.0, tunables = base.2
        // Sharp mode adds the limited sharpener after the ladder (never on HDR, never without any budget).
        if i.mode == .sharp, ceiling >= 1 {
            let id = r > sharpenAfterScalingRatio ? "sharpenComplexOutput" : "sharpenComplex"
            if !i.unavailableShaders.contains(id) {
                shaders.append(id); tunables[id] = i.sharpenLevel.tunables; reasons.append(.sharpened)
            }
        }
        if deband != nil { reasons.append(.debanded) }
        return finish(shaders: shaders, tunables: tunables, options: options(level: base.1, cscale: cscale, deband: deband),
                      level: base.1, reasons: reasons, inputs: i)
    }

    /// The plan one ladder step cheaper than `current`: the plan for a learned ceiling of `level - 1`. Where
    /// that gives the same level again (the anime chain stays eligible at ceiling 2) the ceiling keeps going
    /// down until the plan is cheaper. nil at level 1 or 0, the cheapest rung the guard steps to.
    public static func stepDown(from inputs: PictureEffectInputs, currentLevel level: Int) -> PictureEffectPlan? {
        stepDownStep(from: inputs, currentLevel: level)?.plan
    }

    /// `stepDown` with the learned ceiling that produced the plan, which is what gets remembered.
    public static func stepDownStep(from inputs: PictureEffectInputs, currentLevel level: Int) -> (plan: PictureEffectPlan, learnedCeiling: Int)? {
        guard level > 1, inputs.mode != .custom, inputs.mode != .off else { return nil }
        var ceiling = level - 1
        while ceiling >= 1 {
            var lowered = inputs
            lowered.learnedCeiling = min(inputs.learnedCeiling ?? 3, ceiling)
            if let plan = plan(lowered), plan.level < level { return (plan, lowered.learnedCeiling!) }
            ceiling -= 1
        }
        return nil
    }

    // MARK: Pieces

    /// The live-action ladder for a clean SDR source (the ceiling is already capped for compressed ones).
    private static func livePlan(ceiling: Int, ratio r: Double, inputs i: PictureEffectInputs) -> ([String], Int, [String: [String: Double]]) {
        func usable(_ id: String) -> Bool { !i.unavailableShaders.contains(id) }
        // Rungs must pass the timing report's fit rule for the frame-rate class; the cost follows the source pixels.
        let sourcePixels = i.sourceWidth.isFinite && i.sourceHeight.isFinite ? i.sourceWidth * i.sourceHeight : 0
        let highRate = isHighFrameRate(i.frameRate)
        var c = ceiling
        while true {
            if r < upscaleRatioMinimum || c <= 1 { return ([], min(c, 1), [:]) }
            if c >= 3 {
                if usable("fsrcnnx8"), !highRate, sourcePixels <= neuralMaxSourcePixels { return (["fsrcnnx8"], 3, [:]) }
                c = 2; continue
            }
            let id = r >= ravuRatioMinimum ? "ravuLiteR3" : "ssimSuperRes"
            // Above 31 fps only RAVU Lite on a small source fits; SSimSuperRes does not fit 60 fps even at 720p.
            let fitsRate = !highRate || (id == "ravuLiteR3" && sourcePixels <= lightHighFrameRateMaxSourcePixels)
            if usable(id), fitsRate { return ([id], 2, [:]) }
            c = 1
        }
    }

    /// Standard set for compressed 8-bit sources, the strong set for very low bitrates, nothing otherwise.
    static func debandSet(quality: SourceQuality, bitDepth: Int?) -> MPVDebandSet? {
        switch quality {
        case .veryLow: return .strong
        case .compressed: return (bitDepth ?? 8) <= 8 ? .standard : nil
        case .clean: return nil
        }
    }

    private static func ladderReasons(_ shaders: [String], ratio r: Double, level: Int) -> [PictureEffectReason] {
        if level == 3, shaders.contains("fsrcnnx8") { return [.neuralUpscale] }
        if level == 2 { return [.lightUpscale] }
        if r < downscaleRatioMaximum { return [.downscaling] }
        if r < upscaleRatioMinimum { return [.noUpscaleNeeded] }
        return shaders.isEmpty ? [.builtInScaling] : []
    }

    private static func finish(shaders: [String], tunables: [String: [String: Double]], options: PictureEffectOptions, level: Int,
                               reasons: [PictureEffectReason], inputs: PictureEffectInputs) -> PictureEffectPlan {
        PictureEffectPlan(shaders: shaders, tunables: tunables, options: options, level: level, reasons: reasons,
                          explanation: explanation(shaders: shaders, reasons: reasons, ratio: ratio(inputs)))
    }

    // MARK: Explanation

    static func name(of shader: String) -> String {
        switch shader {
        case "fsrcnnx8": return FL("FSRCNNX 神经网络放大")
        case "ravuLiteR3": return FL("RAVU 轻量放大")
        case "ssimSuperRes": return FL("SSimSuperRes 放大细化")
        case "cflLite": return FL("动画色度预测")
        case "sharpenComplex", "sharpenComplexOutput": return FL("防过冲锐化")
        default: return MPVShaderLibrary.displayName(shader)
        }
    }

    static func phrase(_ reason: PictureEffectReason, ratio r: Double) -> String? {
        switch reason {
        case .modeOff: return FL("效果已关闭")
        case .hdrSource: return FL("HDR 片源不使用着色器")
        case .noUpscaleNeeded: return FL("画面接近原始大小")
        case .downscaling: return FL("画面被缩小显示")
        case .neuralUpscale, .lightUpscale: return FL("放大约 \(r, specifier: "%.1f") 倍")
        case .builtInScaling: return nil
        case .compressedSource: return FL("片源压缩较重，不使用重型放大")
        case .assumedCompressed: return FL("片源码率未知，按压缩较重处理")
        case .veryLowBitrate: return FL("片源码率很低，加强去色带")
        case .animeContent: return FL("识别为动画")
        case .animeMode: return FL("动画模式")
        case .sharpened: return FL("锐利模式")
        case .debanded: return nil
        case .powerSaving: return FL("低电量模式")
        case .thermal: return FL("机器较热")
        case .battery: return FL("使用电池")
        case .highFrameRate: return FL("高帧率")
        case .gpuLimit: return FL("显卡能力有限")
        case .learnedLimit: return FL("此前渲染跟不上")
        }
    }

    static func explanation(shaders: [String], reasons: [PictureEffectReason], ratio r: Double) -> String {
        var names: [String] = []
        if let chain = [PictureEffectAnimeChain.c, .a, .b].first(where: { shaders.starts(with: MPVShaderLibrary.animeChainIDs($0)) }) {
            names.append("Anime4K " + chain.title)
            names.append(contentsOf: shaders.dropFirst(MPVShaderLibrary.animeChainIDs(chain).count).map(name(of:)))
        } else {
            names = shaders.map(name(of:))
        }
        if reasons.contains(.debanded) { names.append(FL("去色带")) }
        let active = names.isEmpty ? FL("内置缩放") : names.joined(separator: " + ")
        let why = reasons.compactMap { phrase($0, ratio: r) }
        guard !why.isEmpty else { return active }
        return FL("\(active)（\(why.joined(separator: FL("、")))）")
    }
}
