import Foundation
import Testing
@testable import Flayer

/// The pure picture-effect policy: every rule and each threshold on both sides, the ceiling sources, the
/// modes, determinism and the shader catalog check.
@Suite("Picture effect policy")
struct PictureEffectPolicyTests {
    /// 1000x1000 source scaled to `out`x`out`: the ratio is exactly out/1000.
    static func scaled(_ out: Double, _ edit: (inout PictureEffectInputs) -> Void = { _ in }) -> PictureEffectInputs {
        var i = PictureEffectInputs(sourceWidth: 1000, sourceHeight: 1000, outputWidth: out, outputHeight: out, frameRate: 24)
        edit(&i)
        return i
    }

    /// A 720p source on a 4K output (ratio 3): small enough for the neural rung (FSRCNNX 8 fits the frame budget there).
    static func uhd(_ edit: (inout PictureEffectInputs) -> Void = { _ in }) -> PictureEffectInputs {
        var i = PictureEffectInputs(sourceWidth: 1280, sourceHeight: 720, outputWidth: 3840, outputHeight: 2160, frameRate: 24)
        edit(&i)
        return i
    }

    /// A 1080p source on a 4K output (ratio 2): the most common case, where FSRCNNX 8 does not fit the frame budget.
    static func fhd(_ edit: (inout PictureEffectInputs) -> Void = { _ in }) -> PictureEffectInputs {
        var i = PictureEffectInputs(sourceWidth: 1920, sourceHeight: 1080, outputWidth: 3840, outputHeight: 2160, frameRate: 24)
        edit(&i)
        return i
    }

    /// The bitrate that gives `bpp` bits per pixel for a 1280x720 source at 24 fps (the `uhd` helper).
    static func bitrate(bpp: Double) -> Double { bpp * 1280 * 720 * 24 }

    struct Case {
        let name: String
        let inputs: PictureEffectInputs
        let shaders: [String]
        let level: Int
        var scale: String?
        var cscale: String?
        var deband: MPVDebandSet?? = nil     // nil: not checked; .some(nil): off
        var reasons: [PictureEffectReason] = []
    }

    static let c3 = MPVShaderLibrary.animeChainIDs(.c)

    @Test func tableOfRules() throws {
        let cases: [Case] = [
            // Ratio thresholds, tier 3 (neural) and tier 2 (lightweight).
            .init(name: "r 1.29 tier3", inputs: Self.scaled(1290), shaders: [], level: 1, scale: "lanczos", reasons: [.noUpscaleNeeded]),
            .init(name: "r 1.30 tier3", inputs: Self.scaled(1300), shaders: ["fsrcnnx8"], level: 3, scale: "lanczos", reasons: [.neuralUpscale]),
            .init(name: "r 1.89 tier3", inputs: Self.scaled(1890), shaders: ["fsrcnnx8"], level: 3),
            .init(name: "r 1.90 tier3", inputs: Self.scaled(1900), shaders: ["fsrcnnx8"], level: 3),
            .init(name: "r 2.0 tier3", inputs: Self.scaled(2000), shaders: ["fsrcnnx8"], level: 3),
            .init(name: "r 1.29 tier2", inputs: Self.scaled(1290) { $0.tierCeiling = 2 }, shaders: [], level: 1),
            .init(name: "r 1.30 tier2", inputs: Self.scaled(1300) { $0.tierCeiling = 2 }, shaders: ["ssimSuperRes"], level: 2, scale: "lanczos", reasons: [.lightUpscale]),
            .init(name: "r 1.89 tier2", inputs: Self.scaled(1890) { $0.tierCeiling = 2 }, shaders: ["ssimSuperRes"], level: 2),
            .init(name: "r 1.90 tier2", inputs: Self.scaled(1900) { $0.tierCeiling = 2 }, shaders: ["ravuLiteR3"], level: 2),
            .init(name: "r 2.0 tier2", inputs: Self.scaled(2000) { $0.tierCeiling = 2 }, shaders: ["ravuLiteR3"], level: 2),
            .init(name: "r 1.0 tier3", inputs: Self.scaled(1000), shaders: [], level: 1, scale: "lanczos"),
            .init(name: "downscale r 0.5", inputs: Self.scaled(500), shaders: [], level: 1),
            .init(name: "tier fast 2x", inputs: Self.scaled(2000) { $0.tierCeiling = 0 }, shaders: [], level: 0, scale: "bilinear", cscale: "bilinear"),
            .init(name: "tier fast 1x", inputs: Self.scaled(1000) { $0.tierCeiling = 0 }, shaders: [], level: 0, scale: "bilinear"),
            // Frame-rate class: 30 / 31 are not high, 31.01 and 60 are.
            .init(name: "fps 30", inputs: Self.scaled(2000) { $0.frameRate = 30 }, shaders: ["fsrcnnx8"], level: 3),
            .init(name: "fps 31", inputs: Self.scaled(2000) { $0.frameRate = 31 }, shaders: ["fsrcnnx8"], level: 3),
            .init(name: "fps 31.01", inputs: Self.scaled(2000) { $0.frameRate = 31.01 }, shaders: ["ravuLiteR3"], level: 2, reasons: [.highFrameRate, .lightUpscale]),
            .init(name: "fps 60", inputs: Self.scaled(2000) { $0.frameRate = 60 }, shaders: ["ravuLiteR3"], level: 2),
            .init(name: "fps 60 tier2 1.5x", inputs: Self.scaled(1500) { $0.frameRate = 60; $0.tierCeiling = 2 }, shaders: [], level: 1),
            .init(name: "fps unknown is not high", inputs: Self.scaled(2000) { $0.frameRate = nil }, shaders: ["fsrcnnx8"], level: 3),
            .init(name: "fps nan is not high", inputs: Self.scaled(2000) { $0.frameRate = .nan }, shaders: ["fsrcnnx8"], level: 3),
            .init(name: "fps 60 never below 1 by itself", inputs: Self.scaled(2000) { $0.frameRate = 60; $0.lowPowerMode = true }, shaders: [], level: 1),
            // Source quality, H.264 (factor 1): thresholds 0.07 and 0.03.
            .init(name: "h264 bpp 0.0701 clean", inputs: Self.uhd { $0.bitrate = Self.bitrate(bpp: 0.0701); $0.codec = "h264" }, shaders: ["fsrcnnx8"], level: 3, deband: .some(nil)),
            .init(name: "h264 bpp 0.0699 compressed", inputs: Self.uhd { $0.bitrate = Self.bitrate(bpp: 0.0699); $0.codec = "h264" }, shaders: [], level: 1, deband: .some(.standard), reasons: [.compressedSource]),
            .init(name: "h264 bpp 0.0301 not very low", inputs: Self.uhd { $0.bitrate = Self.bitrate(bpp: 0.0301); $0.codec = "h264" }, shaders: [], level: 1, deband: .some(.standard)),
            .init(name: "h264 bpp 0.0299 very low", inputs: Self.uhd { $0.bitrate = Self.bitrate(bpp: 0.0299); $0.codec = "h264" }, shaders: [], level: 1, deband: .some(.strong), reasons: [.veryLowBitrate]),
            .init(name: "unknown codec uses factor 1", inputs: Self.uhd { $0.bitrate = Self.bitrate(bpp: 0.0699); $0.codec = "mpeg2video" }, shaders: [], level: 1, deband: .some(.standard)),
            .init(name: "nil codec uses factor 1", inputs: Self.uhd { $0.bitrate = Self.bitrate(bpp: 0.0699) }, shaders: [], level: 1),
            // HEVC / AV1 / VP9 (factor 0.5): thresholds 0.035 and 0.015.
            .init(name: "hevc bpp 0.0351 clean", inputs: Self.uhd { $0.bitrate = Self.bitrate(bpp: 0.0351); $0.codec = "hevc" }, shaders: ["fsrcnnx8"], level: 3),
            .init(name: "hevc bpp 0.0349 compressed", inputs: Self.uhd { $0.bitrate = Self.bitrate(bpp: 0.0349); $0.codec = "hevc" }, shaders: [], level: 1, deband: .some(.standard)),
            .init(name: "hevc bpp 0.0151 not very low", inputs: Self.uhd { $0.bitrate = Self.bitrate(bpp: 0.0151); $0.codec = "hevc" }, shaders: [], level: 1, deband: .some(.standard)),
            .init(name: "hevc bpp 0.0149 very low", inputs: Self.uhd { $0.bitrate = Self.bitrate(bpp: 0.0149); $0.codec = "hevc" }, shaders: [], level: 1, deband: .some(.strong)),
            .init(name: "av1 bpp 0.0349 compressed", inputs: Self.uhd { $0.bitrate = Self.bitrate(bpp: 0.0349); $0.codec = "av1" }, shaders: [], level: 1),
            .init(name: "av1 bpp 0.0351 clean", inputs: Self.uhd { $0.bitrate = Self.bitrate(bpp: 0.0351); $0.codec = "av1" }, shaders: ["fsrcnnx8"], level: 3),
            .init(name: "vp9 bpp 0.0149 very low", inputs: Self.uhd { $0.bitrate = Self.bitrate(bpp: 0.0149); $0.codec = "VP9" }, shaders: [], level: 1, deband: .some(.strong)),
            .init(name: "vp9 bpp 0.0151 compressed", inputs: Self.uhd { $0.bitrate = Self.bitrate(bpp: 0.0151); $0.codec = "vp9" }, shaders: [], level: 1, deband: .some(.standard)),
            // Deband and bit depth.
            .init(name: "10-bit compressed: no deband", inputs: Self.uhd { $0.bitrate = Self.bitrate(bpp: 0.05); $0.bitDepth = 10 }, shaders: [], level: 1, deband: .some(nil)),
            .init(name: "10-bit very low: strong", inputs: Self.uhd { $0.bitrate = Self.bitrate(bpp: 0.02); $0.bitDepth = 10 }, shaders: [], level: 1, deband: .some(.strong)),
            .init(name: "8-bit compressed: standard", inputs: Self.uhd { $0.bitrate = Self.bitrate(bpp: 0.05); $0.bitDepth = 8 }, shaders: [], level: 1, deband: .some(.standard)),
            .init(name: "clean 8-bit: no deband", inputs: Self.uhd { $0.bitrate = Self.bitrate(bpp: 0.2); $0.bitDepth = 8 }, shaders: ["fsrcnnx8"], level: 3, deband: .some(nil)),
            // Unknown bitrate.
            .init(name: "unknown bitrate, local file: clean", inputs: Self.uhd(), shaders: ["fsrcnnx8"], level: 3),
            .init(name: "unknown bitrate, live: compressed", inputs: Self.uhd { $0.isLive = true }, shaders: [], level: 1, deband: .some(.standard)),
            .init(name: "unknown bitrate, network: compressed", inputs: Self.uhd { $0.isNetworkSource = true }, shaders: [], level: 1),
            .init(name: "known clean bitrate overrides live", inputs: Self.uhd { $0.isLive = true; $0.bitrate = Self.bitrate(bpp: 0.2) }, shaders: ["fsrcnnx8"], level: 3),
            .init(name: "nonpositive bitrate counts as unknown", inputs: Self.uhd { $0.bitrate = 0; $0.isNetworkSource = true }, shaders: [], level: 1),
            .init(name: "bitrate without frame rate assumes 24", inputs: Self.uhd { $0.frameRate = nil; $0.bitrate = Self.bitrate(bpp: 0.0699) }, shaders: [], level: 1),
            // Power and thermal.
            .init(name: "low power mode", inputs: Self.uhd { $0.lowPowerMode = true }, shaders: [], level: 1, reasons: [.powerSaving]),
            .init(name: "thermal fair", inputs: Self.uhd { $0.thermal = .fair }, shaders: ["fsrcnnx8"], level: 3),
            .init(name: "thermal serious", inputs: Self.uhd { $0.thermal = .serious }, shaders: [], level: 1, reasons: [.thermal]),
            .init(name: "thermal critical", inputs: Self.uhd { $0.thermal = .critical }, shaders: [], level: 1),
            .init(name: "battery with the limit", inputs: Self.uhd { $0.onBattery = true }, shaders: ["ravuLiteR3"], level: 2, reasons: [.battery, .lightUpscale]),
            .init(name: "battery without the limit", inputs: Self.uhd { $0.onBattery = true; $0.limitOnBattery = false }, shaders: ["fsrcnnx8"], level: 3),
            .init(name: "mains with the limit", inputs: Self.uhd { $0.onBattery = false; $0.limitOnBattery = true }, shaders: ["fsrcnnx8"], level: 3),
            // Ceiling sources.
            .init(name: "gpu other caps at 2", inputs: Self.uhd { $0.gpuClass = .other }, shaders: ["ravuLiteR3"], level: 2, reasons: [.gpuLimit, .lightUpscale]),
            .init(name: "learned 2", inputs: Self.uhd { $0.learnedCeiling = 2 }, shaders: ["ravuLiteR3"], level: 2, reasons: [.learnedLimit, .lightUpscale]),
            .init(name: "learned 1", inputs: Self.uhd { $0.learnedCeiling = 1 }, shaders: [], level: 1),
            .init(name: "learned above the tier is ignored", inputs: Self.uhd { $0.tierCeiling = 2; $0.learnedCeiling = 3 }, shaders: ["ravuLiteR3"], level: 2),
            .init(name: "learned 0", inputs: Self.uhd { $0.learnedCeiling = 0 }, shaders: [], level: 0, scale: "bilinear"),
            .init(name: "tier 2 and battery", inputs: Self.uhd { $0.tierCeiling = 2; $0.onBattery = true }, shaders: ["ravuLiteR3"], level: 2),
            .init(name: "all limits at once", inputs: Self.uhd { $0.gpuClass = .other; $0.onBattery = true; $0.frameRate = 60 }, shaders: [], level: 1),
            // HDR: no shaders in every mode.
            .init(name: "hdr smart", inputs: Self.uhd { $0.isHDR = true }, shaders: [], level: 1, deband: .some(nil), reasons: [.hdrSource]),
            .init(name: "hdr anime", inputs: Self.uhd { $0.isHDR = true; $0.mode = .anime }, shaders: [], level: 1, reasons: [.hdrSource]),
            .init(name: "hdr sharp", inputs: Self.uhd { $0.isHDR = true; $0.mode = .sharp }, shaders: [], level: 1),
            .init(name: "hdr balanced", inputs: Self.uhd { $0.isHDR = true; $0.mode = .balanced }, shaders: [], level: 1),
            .init(name: "hdr with anime hint", inputs: Self.uhd { $0.isHDR = true; $0.animeHint = .likely }, shaders: [], level: 1),
            .init(name: "hdr with tier fast", inputs: Self.uhd { $0.isHDR = true; $0.tierCeiling = 0 }, shaders: [], level: 0, scale: "bilinear"),
            // Off.
            .init(name: "off", inputs: Self.uhd { $0.mode = .off }, shaders: [], level: 1, scale: "lanczos", cscale: "lanczos", deband: .some(nil), reasons: [.modeOff]),
            .init(name: "off with tier fast", inputs: Self.uhd { $0.mode = .off; $0.tierCeiling = 0 }, shaders: [], level: 0, scale: "bilinear", cscale: "bilinear"),
            .init(name: "off ignores compressed", inputs: Self.uhd { $0.mode = .off; $0.isLive = true }, shaders: [], level: 1, deband: .some(nil)),
            // Balanced: never above 2, ignores the anime hint.
            .init(name: "balanced 2x", inputs: Self.uhd { $0.mode = .balanced }, shaders: ["ravuLiteR3"], level: 2),
            .init(name: "balanced 1.5x", inputs: Self.scaled(1500) { $0.mode = .balanced }, shaders: ["ssimSuperRes"], level: 2),
            .init(name: "balanced ignores the anime hint", inputs: Self.uhd { $0.mode = .balanced; $0.animeHint = .explicit }, shaders: ["ravuLiteR3"], level: 2),
            // Calibration against the timing report's fit rule: the cost follows the source pixels and the frame rate.
            .init(name: "1080p on 4K at 24: RAVU, not FSRCNNX", inputs: Self.fhd(), shaders: ["ravuLiteR3"], level: 2, scale: "lanczos", reasons: [.lightUpscale]),
            .init(name: "1080p on 4K at 30: RAVU", inputs: Self.fhd { $0.frameRate = 30 }, shaders: ["ravuLiteR3"], level: 2),
            .init(name: "1080p on 4K at 60: Lanczos only", inputs: Self.fhd { $0.frameRate = 60 }, shaders: [], level: 1, reasons: [.highFrameRate]),
            .init(name: "1080p on 1.5x at 30: SSimSuperRes", inputs: Self.scaled(1500) { $0.sourceWidth = 1920; $0.sourceHeight = 1080; $0.outputWidth = 2880; $0.outputHeight = 1620 }, shaders: ["ssimSuperRes"], level: 2),
            .init(name: "900p source still gets FSRCNNX 8", inputs: Self.fhd { $0.sourceWidth = 1600; $0.sourceHeight = 900 }, shaders: ["fsrcnnx8"], level: 3),
            .init(name: "1080p, 1.45 Mpx boundary: 1500x1000 gets FSRCNNX 8", inputs: Self.fhd { $0.sourceWidth = 1500; $0.sourceHeight = 1000 }, shaders: ["fsrcnnx8"], level: 3),
            .init(name: "1500x1001 is over the limit", inputs: Self.fhd { $0.sourceWidth = 1500; $0.sourceHeight = 1001 }, shaders: ["ravuLiteR3"], level: 2),
            .init(name: "720p60 on 4K: RAVU fits 60 fps", inputs: Self.uhd { $0.frameRate = 60 }, shaders: ["ravuLiteR3"], level: 2),
            .init(name: "720p60 at 1.5x: SSimSuperRes does not fit 60 fps", inputs: Self.scaled(1500) { $0.frameRate = 60; $0.tierCeiling = 3 }, shaders: [], level: 1),
            .init(name: "assumed compression is its own reason", inputs: Self.uhd { $0.isLive = true }, shaders: [], level: 1, reasons: [.assumedCompressed]),
            .init(name: "measured compression keeps its reason", inputs: Self.uhd { $0.bitrate = Self.bitrate(bpp: 0.05) }, shaders: [], level: 1, reasons: [.compressedSource]),
            // Anime hint in smart mode.
            .init(name: "anime likely 2x", inputs: Self.uhd { $0.animeHint = .likely }, shaders: Self.c3, level: 3, cscale: "lanczos", reasons: [.animeContent]),
            .init(name: "anime explicit hint 2x", inputs: Self.uhd { $0.animeHint = .explicit }, shaders: Self.c3, level: 3),
            .init(name: "anime hint, r 1.2", inputs: Self.scaled(1200) { $0.animeHint = .likely }, shaders: Self.c3, level: 3),
            .init(name: "anime hint, r 1.19", inputs: Self.scaled(1190) { $0.animeHint = .likely }, shaders: [], level: 1),
            .init(name: "anime hint, ceiling 2", inputs: Self.uhd { $0.animeHint = .likely; $0.tierCeiling = 2 }, shaders: Self.c3, level: 3),
            .init(name: "anime hint, ceiling 1", inputs: Self.uhd { $0.animeHint = .likely; $0.lowPowerMode = true }, shaders: [], level: 1),
            .init(name: "anime hint, tier fast", inputs: Self.uhd { $0.animeHint = .likely; $0.tierCeiling = 0 }, shaders: [], level: 0),
            .init(name: "anime hint never picks chain A", inputs: Self.uhd { $0.animeHint = .likely; $0.animeChain = .a }, shaders: Self.c3, level: 3),
            .init(name: "anime hint, compressed source keeps the chain", inputs: Self.uhd { $0.animeHint = .likely; $0.isNetworkSource = true }, shaders: Self.c3, level: 3, deband: .some(.standard)),
            .init(name: "anime hint at 60 fps: the chain does not fit, ladder instead", inputs: Self.uhd { $0.animeHint = .likely; $0.frameRate = 60 }, shaders: ["ravuLiteR3"], level: 2),
            .init(name: "anime mode at 60 fps stays the user's choice", inputs: Self.uhd { $0.mode = .anime; $0.frameRate = 60 }, shaders: Self.c3 + ["cflLite"], level: 3),
            // Anime mode.
            .init(name: "anime mode chain C", inputs: Self.uhd { $0.mode = .anime }, shaders: Self.c3 + ["cflLite"], level: 3, cscale: "lanczos", deband: .some(.standard), reasons: [.animeMode]),
            .init(name: "anime mode chain A", inputs: Self.uhd { $0.mode = .anime; $0.animeChain = .a }, shaders: MPVShaderLibrary.animeChainIDs(.a) + ["cflLite"], level: 3),
            .init(name: "anime mode chain B", inputs: Self.uhd { $0.mode = .anime; $0.animeChain = .b }, shaders: MPVShaderLibrary.animeChainIDs(.b) + ["cflLite"], level: 3),
            .init(name: "anime mode ceiling 1: CfL only", inputs: Self.uhd { $0.mode = .anime; $0.lowPowerMode = true }, shaders: ["cflLite"], level: 1, deband: .some(.standard)),
            .init(name: "anime mode tier fast: CfL only", inputs: Self.uhd { $0.mode = .anime; $0.tierCeiling = 0 }, shaders: ["cflLite"], level: 0),
            .init(name: "anime mode 1:1", inputs: Self.scaled(1000) { $0.mode = .anime }, shaders: Self.c3 + ["cflLite"], level: 3),
            .init(name: "anime mode without CfL: bilinear chroma", inputs: Self.uhd { $0.mode = .anime; $0.unavailableShaders = ["cflLite"] }, shaders: Self.c3, level: 3, cscale: "bilinear"),
            .init(name: "anime mode, chain unavailable", inputs: Self.uhd { $0.mode = .anime; $0.unavailableShaders = ["anime4kClamp"] }, shaders: ["cflLite"], level: 1),
            .init(name: "anime mode, neither available", inputs: Self.uhd { $0.mode = .anime; $0.unavailableShaders = ["anime4kClamp", "cflLite"] }, shaders: [], level: 1, cscale: "bilinear"),
            // Sharp: the smart plan plus the limited sharpener.
            .init(name: "sharp 2x", inputs: Self.uhd { $0.mode = .sharp }, shaders: ["fsrcnnx8", "sharpenComplexOutput"], level: 3, reasons: [.sharpened]),
            .init(name: "sharp 1:1 uses the source hook", inputs: Self.scaled(1000) { $0.mode = .sharp }, shaders: ["sharpenComplex"], level: 1),
            .init(name: "sharp r 1.05 uses the source hook", inputs: Self.scaled(1050) { $0.mode = .sharp }, shaders: ["sharpenComplex"], level: 1),
            .init(name: "sharp r 1.06 uses the output hook", inputs: Self.scaled(1060) { $0.mode = .sharp }, shaders: ["sharpenComplexOutput"], level: 1),
            .init(name: "sharp tier fast: none", inputs: Self.uhd { $0.mode = .sharp; $0.tierCeiling = 0 }, shaders: [], level: 0),
            .init(name: "sharp with anime hint", inputs: Self.uhd { $0.mode = .sharp; $0.animeHint = .likely }, shaders: Self.c3 + ["sharpenComplexOutput"], level: 3),
            .init(name: "sharp unavailable sharpener", inputs: Self.uhd { $0.mode = .sharp; $0.unavailableShaders = ["sharpenComplexOutput"] }, shaders: ["fsrcnnx8"], level: 3),
            // Sizes that are not usable: no shader.
            .init(name: "zero source width", inputs: Self.uhd { $0.sourceWidth = 0 }, shaders: [], level: 1),
            .init(name: "zero source height", inputs: Self.uhd { $0.sourceHeight = 0 }, shaders: [], level: 1),
            .init(name: "zero output width", inputs: Self.uhd { $0.outputWidth = 0 }, shaders: [], level: 1),
            .init(name: "negative output", inputs: Self.uhd { $0.outputHeight = -10 }, shaders: [], level: 1),
            .init(name: "nan source", inputs: Self.uhd { $0.sourceWidth = .nan }, shaders: [], level: 1),
            .init(name: "infinite output", inputs: Self.uhd { $0.outputWidth = .infinity }, shaders: [], level: 1),
            .init(name: "nan with anime mode still runs the anime chain", inputs: Self.uhd { $0.sourceWidth = .nan; $0.mode = .anime }, shaders: Self.c3 + ["cflLite"], level: 3),
            // Unavailable upscalers fall to the next rung.
            .init(name: "fsrcnnx8 unavailable", inputs: Self.uhd { $0.unavailableShaders = ["fsrcnnx8"] }, shaders: ["ravuLiteR3"], level: 2),
            .init(name: "fsrcnnx8 and ravu unavailable", inputs: Self.uhd { $0.unavailableShaders = ["fsrcnnx8", "ravuLiteR3"] }, shaders: [], level: 1),
        ]
        #expect(cases.count >= 50)
        for c in cases {
            let plan = try #require(PictureEffectPolicy.plan(c.inputs), Comment(rawValue: c.name))
            #expect(plan.shaders == c.shaders, Comment(rawValue: "\(c.name): shaders \(plan.shaders)"))
            #expect(plan.level == c.level, Comment(rawValue: "\(c.name): level \(plan.level)"))
            if let scale = c.scale { #expect(plan.options.scale == scale, Comment(rawValue: "\(c.name): scale")) }
            if let cscale = c.cscale { #expect(plan.options.cscale == cscale, Comment(rawValue: "\(c.name): cscale")) }
            if let deband = c.deband {
                #expect(plan.options.debandSet == deband, Comment(rawValue: "\(c.name): deband set"))
                #expect(plan.options.deband == (deband != nil), Comment(rawValue: "\(c.name): deband flag"))
            }
            for reason in c.reasons { #expect(plan.reasons.contains(reason), Comment(rawValue: "\(c.name): reason \(reason)")) }
            #expect(!plan.explanation.isEmpty, Comment(rawValue: c.name))
        }
    }

    // MARK: Pieces

    @Test func ratioIsTheTighterAxisAndOneForUnusableSizes() {
        #expect(PictureEffectPolicy.ratio(.init(sourceWidth: 1920, sourceHeight: 800, outputWidth: 3840, outputHeight: 2160)) == 2)
        #expect(PictureEffectPolicy.ratio(.init(sourceWidth: 1920, sourceHeight: 1080, outputWidth: 960, outputHeight: 2160)) == 0.5)
        for bad in [0, -1, Double.nan, .infinity] {
            #expect(PictureEffectPolicy.ratio(.init(sourceWidth: bad, sourceHeight: 1, outputWidth: 1, outputHeight: 1)) == 1)
            #expect(PictureEffectPolicy.ratio(.init(sourceWidth: 1, sourceHeight: 1, outputWidth: 1, outputHeight: bad)) == 1)
        }
    }

    @Test func sharpenerTunablesFollowTheLevel() throws {
        for level in ShaderSharpenLevel.allCases {
            let plan = try #require(PictureEffectPolicy.plan(Self.uhd { $0.mode = .sharp; $0.sharpenLevel = level }))
            #expect(plan.tunables["sharpenComplexOutput"] == level.tunables)
            #expect(plan.tunables.count == 1)
        }
        #expect(try #require(PictureEffectPolicy.plan(Self.uhd())).tunables.isEmpty)
    }

    @Test func customModeHasNoPlan() {
        #expect(PictureEffectPolicy.plan(Self.uhd { $0.mode = .custom }) == nil)
        #expect(PictureEffectPolicy.stepDown(from: Self.uhd { $0.mode = .custom }, currentLevel: 3) == nil)
    }

    @Test func ceilingsOnlyEverLowerTheLevel() throws {
        var previous = 4
        for ceiling in [3, 2, 1, 0] {
            let plan = try #require(PictureEffectPolicy.plan(Self.uhd { $0.learnedCeiling = ceiling }))
            #expect(plan.level <= min(previous, ceiling == 0 ? 0 : ceiling))
            previous = plan.level
        }
    }

    // MARK: Determinism and equality

    @Test func samePlanForSameInputsAndEquatableTellsInputsApart() throws {
        let a = Self.uhd { $0.animeHint = .likely; $0.bitrate = 4_000_000; $0.codec = "hevc" }
        let first = PictureEffectPolicy.plan(a), second = PictureEffectPolicy.plan(a)
        #expect(first == second && first != nil)
        #expect(a == a)
        var b = a; b.frameRate = 60
        #expect(a != b)
        #expect(PictureEffectPolicy.plan(b) != first)
        // Plans compare by value, including the explanation and the tunables.
        var edited = try #require(first)
        edited.explanation += "!"
        #expect(edited != first)
        edited = try #require(first); edited.tunables["x"] = ["A": 1]
        #expect(edited != first)
    }

    // MARK: Step-down

    @Test func stepDownGivesTheNextCheaperRung() throws {
        let top = Self.uhd()
        let l3 = try #require(PictureEffectPolicy.plan(top))
        #expect(l3.level == 3)
        let l2 = try #require(PictureEffectPolicy.stepDown(from: top, currentLevel: l3.level))
        #expect(l2.level == 2 && l2.shaders == ["ravuLiteR3"])
        var learned = top; learned.learnedCeiling = 2
        let l1 = try #require(PictureEffectPolicy.stepDown(from: learned, currentLevel: l2.level))
        #expect(l1.level == 1 && l1.shaders.isEmpty)
        #expect(PictureEffectPolicy.stepDown(from: learned, currentLevel: 1) == nil)
        #expect(PictureEffectPolicy.stepDown(from: learned, currentLevel: 0) == nil)
    }

    @Test func stepDownFromHighFrameRateAndAnimeAlwaysGetsCheaper() throws {
        var fast = Self.uhd { $0.frameRate = 60 }
        let plan = try #require(PictureEffectPolicy.plan(fast))
        #expect(plan.level == 2)
        let down = try #require(PictureEffectPolicy.stepDown(from: fast, currentLevel: plan.level))
        #expect(down.level == 1)
        fast.animeHint = .likely; fast.frameRate = 30        // the automatic chain is not chosen above 31 fps
        let anime = try #require(PictureEffectPolicy.plan(fast))
        #expect(anime.level == 3)
        let cheaper = try #require(PictureEffectPolicy.stepDown(from: fast, currentLevel: anime.level))
        #expect(cheaper.level < 3 && !cheaper.shaders.contains("anime4kClamp"))
    }

    @Test func stepDownKeepsAnEarlierLearnedCeilingAndNeverRaisesIt() throws {
        var inputs = Self.uhd { $0.learnedCeiling = 1 }
        inputs.tierCeiling = 3
        #expect(PictureEffectPolicy.stepDown(from: inputs, currentLevel: 1) == nil)
        inputs.learnedCeiling = 2
        let down = try #require(PictureEffectPolicy.stepDown(from: inputs, currentLevel: 2))
        #expect(down.level == 1)
    }

    // MARK: Catalog

    /// Every shader id any plan can contain exists in the catalogs of the edition the tests run in.
    @Test func everyShaderAPlanCanContainIsInTheCatalog() throws {
        let catalog = Set(MPVShaderLibrary.entries.map(\.id))
        #expect(!catalog.isEmpty)
        var seen = Set<String>()
        var chains = Set<[String]>()
        let sizes: [Double] = [0, 900, 1000, 1190, 1200, 1290, 1300, 1890, 1900, 2000, 3000]
        let others: [(inout PictureEffectInputs) -> Void] = [
            { _ in }, { $0.animeHint = .likely }, { $0.isHDR = true }, { $0.bitrate = 500_000; $0.isNetworkSource = true },
            { $0.frameRate = 60 }, { $0.onBattery = true }, { $0.lowPowerMode = true }, { $0.gpuClass = .other },
            { $0.unavailableShaders = ["cflLite"] },
        ]
        for mode in PictureEffectMode.allCases {
            for chain in PictureEffectAnimeChain.allCases {
                for tier in [0, 2, 3] {
                    for out in sizes {
                        for edit in others {
                            var i = Self.scaled(out) { $0.mode = mode; $0.animeChain = chain; $0.tierCeiling = tier }
                            edit(&i)
                            guard let plan = PictureEffectPolicy.plan(i) else { continue }
                            seen.formUnion(plan.shaders)
                            chains.insert(plan.shaders)
                            #expect(Set(plan.tunables.keys).isSubset(of: Set(plan.shaders)))
                        }
                    }
                }
            }
        }
        #expect(seen.contains("fsrcnnx8") && seen.contains("cflLite") && seen.contains("sharpenComplexOutput") && seen.contains("anime4kClamp"))
        let missing = seen.subtracting(catalog)
        #expect(missing.isEmpty, Comment(rawValue: "ids missing from the catalog: \(missing.sorted())"))
        // Each of them resolves (hash check included) in this edition.
        for id in seen.sorted() { _ = try MPVShaderLibrary.resolve(id) }
        #expect(chains.count >= 10)
    }

    @Test func theAnimePresetsAreTheChainsPlusChromaPrediction() {
        for (id, chain) in [("flayer.shaders.animeC", PictureEffectAnimeChain.c), ("flayer.shaders.animeA", .a), ("flayer.shaders.animeB", .b)] {
            #expect(MPVShaderLibrary.presets.first { $0.id == id }?.shaderIDs == MPVShaderLibrary.animeChainIDs(chain) + ["cflLite"])
        }
        #expect(MPVShaderLibrary.animeChainIDs(.c).first == "anime4kClamp")
    }

    @Test func titlesAndExplanationsAreLocalizedLines() throws {
        #expect(PictureEffectMode.allCases.map(\.title) == ["智能", "轻量", "动画", "锐利", "关闭", "自定义"])
        let plan = try #require(PictureEffectPolicy.plan(Self.uhd { $0.mode = .anime }))
        #expect(!plan.explanation.contains("\n"))
        #expect(plan.explanation.contains("Anime4K"))
        let en = FlayerL10n.$override.withValue(.en) { PictureEffectMode.allCases.map(\.title) }
        #expect(en == ["Smart", "Light", "Anime", "Sharp", "Off", "Custom"])
    }
}
