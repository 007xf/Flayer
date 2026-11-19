import CoreVideo
import Foundation
import ImageIO
import Testing
@testable import Flayer

/// Pure decisions behind decoding, picture quality and HDR output: no mpv, no media.
@Suite("Decoder policy, quality presets and HDR routing")
struct EngineRoutingPolicyTests {
    static let edr = HDRDisplayCapability(potentialHeadroom: 16, currentHeadroom: 8, systemEligible: true)
    static let sdr = HDRDisplayCapability.sdr
    static let withoutAV1 = FlayerDecoderCapabilities(hardware: [.avc, .hevc, .vp9, .prores])
    static let withAV1 = FlayerDecoderCapabilities(hardware: [.avc, .hevc, .vp9, .av1, .prores])

    static func hdr(_ transfer: String = "SMPTE_ST_2084_PQ", primaries: String = "ITU_R_2020", dolbyVision: Bool = false,
                    profile: Int? = nil) -> HDRMetadata {
        var value = HDRMetadata(); value.transferFunction = transfer; value.colorPrimaries = primaries; value.isDolbyVision = dolbyVision
        value.dolbyVisionProfile = profile
        return value
    }
    static func file(_ ext: String, codec: String, hdr: HDRMetadata?, playable: Bool? = true, display: HDRDisplayCapability = edr,
                     decoders: FlayerDecoderCapabilities = withoutAV1, engine: FlayerEngineKind? = nil,
                     nativeHDR: Bool = true, mpvEDR: Bool = false) -> PlaybackRoutingDecision {
        PlaybackRoutingPolicy.decide(.init(explicitEngine: engine, containerExtension: ext, hdr: hdr, videoCodec: codec, avPlayable: playable,
                                           decoders: decoders, display: display, nativeHDR: nativeHDR, mpvEDRAllowed: mpvEDR))
    }

    @Test func hwdecComesFromOnePolicy() {
        #expect(MPVDecoderPolicy.hwdec(enabled: false, renderMode: .openGL, needsSoftwareFrames: false) == "no")
        #expect(MPVDecoderPolicy.hwdec(enabled: false, renderMode: .openGL, needsSoftwareFrames: true) == "no")
        #expect(MPVDecoderPolicy.hwdec(enabled: true, renderMode: .openGL, needsSoftwareFrames: true) == "videotoolbox-copy")
        #expect(MPVDecoderPolicy.hwdec(enabled: true, renderMode: .openGL, needsSoftwareFrames: false) == "videotoolbox")
        #expect(MPVDecoderPolicy.hwdec(enabled: true, renderMode: .software, needsSoftwareFrames: false) == "no",
                "The software display surface keeps CPU decoding")
    }

    @Test func rendererNamesTheDecoderThatRuns() {
        #expect(MPVDecoderPolicy.decoderDescription(hwdec: "videotoolbox", decoder: "hevc") == "VideoToolbox")
        #expect(MPVDecoderPolicy.decoderDescription(hwdec: "videotoolbox-copy", decoder: "hevc") == "VideoToolbox (copy)")
        #expect(MPVDecoderPolicy.decoderDescription(hwdec: "no", decoder: "libdav1d") == "软件解码 (libdav1d)")
        #expect(MPVDecoderPolicy.decoderDescription(hwdec: "", decoder: nil) == "软件解码")
    }

    @Test func qualityTiersSetExplicitOptionsAndLaunchMatchesRuntime() {
        func launch(_ preset: MPVVideoQualityPreset) -> [String: String] { Dictionary(uniqueKeysWithValues: preset.initOptions) }
        // No tier relies on mpv's profiles or defaults.
        for preset in MPVVideoQualityPreset.allCases {
            #expect(!preset.initOptions.contains { $0.0 == "profile" }, "No profile=high-quality or profile=fast")
            #expect(launch(preset)["scale-antiring"] == "0" && launch(preset)["cscale-antiring"] == "0" && launch(preset)["dscale-antiring"] == "0")
        }
        #expect(launch(.high) == launch(.balanced), "The tiers differ in their shader ceiling, not in the scaler options")
        let standard = ["scale": "lanczos", "cscale": "lanczos", "dscale": "hermite", "dither": "fruit",
                        "correct-downscaling": "yes", "linear-downscaling": "yes", "sigmoid-upscaling": "yes",
                        "scale-antiring": "0", "cscale-antiring": "0", "dscale-antiring": "0",
                        "hdr-peak-percentile": "99.995", "hdr-contrast-recovery": "0.3", "allow-delayed-peak-detect": "no"]
        #expect(launch(.high) == standard)
        #expect(launch(.fast) == ["scale": "bilinear", "cscale": "bilinear", "dscale": "bilinear", "dither": "no",
                                  "correct-downscaling": "no", "linear-downscaling": "no", "sigmoid-upscaling": "no",
                                  "scale-antiring": "0", "cscale-antiring": "0", "dscale-antiring": "0",
                                  "hdr-peak-percentile": "100", "hdr-contrast-recovery": "0", "allow-delayed-peak-detect": "yes"])
        func value(_ preset: MPVVideoQualityPreset, _ key: String) -> MPVPropertyMutation? { preset.mutations.first { $0.name == key } }
        #expect(value(.high, "scale") == .string("scale", "lanczos"), "High no longer uses ewa_lanczossharp")
        #expect(value(.balanced, "scale") == .string("scale", "lanczos") && value(.balanced, "dscale") == .string("dscale", "hermite"))
        #expect(value(.fast, "scale") == .string("scale", "bilinear"))
        #expect(value(.fast, "dither") == .string("dither", "no") && value(.high, "dither") == .string("dither", "fruit"))
        #expect(value(.high, "sigmoid-upscaling") == .flag("sigmoid-upscaling", true) && value(.fast, "sigmoid-upscaling") == .flag("sigmoid-upscaling", false))
        #expect(Set(MPVVideoQualityPreset.allCases.map { $0.mutations.map(\.name) }).count == 1, "Every preset restores the same keys")
        #expect(!MPVVideoQualityPreset.high.mutations.contains { $0.name == "hdr-compute-peak" }, "Whether peak detection runs belongs to the colour settings")
        // The HDR tone-mapping keys that mpv's high-quality and fast profiles used to carry are pinned per tier.
        #expect(value(.high, "hdr-peak-percentile") == .number("hdr-peak-percentile", 99.995) && value(.balanced, "hdr-peak-percentile") == .number("hdr-peak-percentile", 99.995))
        #expect(value(.high, "hdr-contrast-recovery") == .number("hdr-contrast-recovery", 0.3) && value(.balanced, "hdr-contrast-recovery") == .number("hdr-contrast-recovery", 0.3))
        #expect(value(.fast, "hdr-peak-percentile") == .number("hdr-peak-percentile", 100) && value(.fast, "allow-delayed-peak-detect") == .flag("allow-delayed-peak-detect", true))
        // The run-time transaction and the launch options say the same thing for every tier.
        for preset in MPVVideoQualityPreset.allCases {
            let runtime = preset.mutations.map { mutation -> String in
                switch mutation {
                case .string(let key, let value): return "\(key)=\(value)"
                case .flag(let key, let on): return "\(key)=\(on ? "yes" : "no")"
                case .number(let key, let number): return "\(key)=\(number == number.rounded() ? String(Int(number)) : String(number))"
                case .strings: return "?"
                }
            }
            #expect(runtime == preset.initOptions.map { "\($0.0)=\($0.1)" }, "\(preset): launch and run time agree")
        }
        #expect(MPVVideoQualityPreset.fast.shaderCeiling == 0 && MPVVideoQualityPreset.balanced.shaderCeiling == 2 && MPVVideoQualityPreset.high.shaderCeiling == 3)
    }

    @Test func hdrRoutingTable() {
        let pq = Self.hdr()
        #expect(Self.file("mp4", codec: "hvc1", hdr: pq) == .init(engine: .avfoundation, output: .systemEDR, reason: "系统内核输出 HDR（EDR）"))
        #expect(Self.file("mp4", codec: "hvc1", hdr: pq, display: Self.sdr).output == .systemToneMapped)
        #expect(Self.file("mp4", codec: "hvc1", hdr: pq, display: Self.sdr).engine == .avfoundation)
        // MKV is never AVFoundation-playable; EDR on mpv only with the experimental float framebuffer.
        #expect(Self.file("mkv", codec: "hevc", hdr: pq, playable: nil, mpvEDR: true) == .init(engine: .mpv, output: .mpvEDR, reason: "mpv 内核 EDR 输出（实验）"))
        #expect(Self.file("mkv", codec: "hevc", hdr: pq, playable: nil).output == .mpvToneMapped)
        #expect(Self.file("mkv", codec: "hevc", hdr: pq, playable: nil, display: Self.sdr, mpvEDR: true).output == .mpvToneMapped)
        // Dolby Vision: only AVFoundation reshapes it, even on an SDR screen.
        let dv = Self.hdr(dolbyVision: true)
        #expect(Self.file("mp4", codec: "dvh1", hdr: dv, display: Self.sdr) == .init(engine: .avfoundation, output: .systemToneMapped, reason: "当前屏幕不支持 EDR，系统内核将 HDR 映射到 SDR"))
        let dvMKV = Self.file("mkv", codec: "dvhe", hdr: dv, playable: nil, mpvEDR: true)
        #expect(dvMKV.engine == .mpv && dvMKV.output == .mpvToneMapped && dvMKV.reason?.contains("杜比视界") == true)
        #expect(Self.file("mp4", codec: "dvh1", hdr: dv, nativeHDR: false).engine == .avfoundation)
        // AV1 needs VideoToolbox AV1 (M3 or later); DV-AV1 likewise.
        #expect(Self.file("mp4", codec: "av01", hdr: pq).engine == .mpv)
        #expect(Self.file("mp4", codec: "av01", hdr: pq, decoders: Self.withAV1).engine == .avfoundation)
        let dav1 = Self.file("mp4", codec: "dav1", hdr: dv)
        #expect(dav1.engine == .mpv && dav1.reason?.contains("杜比视界") == true)
        #expect(Self.file("mp4", codec: "vp09", hdr: pq).engine == .mpv)
        #expect(Self.file("mp4", codec: "hvc1", hdr: pq, playable: false).engine == .mpv)
        #expect(Self.file("mov", codec: "apch", hdr: pq).engine == .avfoundation)
        // Preferences and explicit choices.
        let off = Self.file("mp4", codec: "hvc1", hdr: pq, nativeHDR: false)
        #expect(off.engine == .mpv && off.output == .mpvToneMapped && off.reason == "已关闭 HDR 原生显示，由 mpv 映射到 SDR")
        #expect(Self.file("mp4", codec: "hvc1", hdr: pq, engine: .mpv).engine == .mpv)
        #expect(Self.file("mkv", codec: "hevc", hdr: pq, playable: nil, engine: .avfoundation).engine == .avfoundation)
        // SDR, wide-gamut SDR, virtual timelines and network sources stay on mpv.
        #expect(Self.file("mp4", codec: "hvc1", hdr: HDRMetadata()) == .init(engine: .mpv, output: .sdr, reason: nil))
        #expect(Self.file("mp4", codec: "hvc1", hdr: Self.hdr("ITU_R_709_2")) == .init(engine: .mpv, output: .sdr, reason: nil))
        var virtual = PlaybackRoutingInput(isVirtual: true, containerExtension: "mp4", hdr: pq, videoCodec: "hvc1", avPlayable: true,
                                           decoders: Self.withAV1, display: Self.edr)
        #expect(PlaybackRoutingPolicy.decide(virtual) == .init(engine: .mpv, output: .sdr, reason: nil))
        virtual.isVirtual = false; virtual.isLocalFile = false
        #expect(PlaybackRoutingPolicy.decide(virtual).engine == .mpv)
    }

    /// Only Dolby Vision without a base layer mpv can show (profile 5, or an unknown profile) is kept from mpv EDR.
    @Test func dolbyVisionWithACompatibleBaseLayerIsNotTreatedAsUnshowable() {
        #expect(Self.hdr(dolbyVision: true).dolbyVisionNeedsReshaping, "A FourCC-only probe does not know the base layer")
        #expect(Self.hdr(dolbyVision: true, profile: 5).dolbyVisionNeedsReshaping)
        #expect(Self.hdr(dolbyVision: true, profile: 10).dolbyVisionNeedsReshaping, "Profile 10.0 cannot be told from 10.1/10.4")
        for profile in [4, 7, 8, 9] { #expect(!Self.hdr(dolbyVision: true, profile: profile).dolbyVisionNeedsReshaping) }
        #expect(!Self.hdr(profile: 5).dolbyVisionNeedsReshaping, "A profile without the Dolby Vision flag is not Dolby Vision")

        let p8 = Self.hdr(dolbyVision: true, profile: 8), p5 = Self.hdr(dolbyVision: true, profile: 5)
        #expect(Self.file("mkv", codec: "hevc", hdr: p8, playable: nil, mpvEDR: true) == .init(engine: .mpv, output: .mpvEDR, reason: "mpv 内核 EDR 输出（实验）"))
        #expect(Self.file("mkv", codec: "hevc", hdr: p8, playable: nil) == .init(engine: .mpv, output: .mpvToneMapped, reason: "此格式由 mpv 播放，HDR 映射到 SDR"))
        #expect(Self.file("mp4", codec: "hvc1", hdr: p8, engine: .mpv).reason == "mpv 将 HDR 映射到 SDR")
        let p5MKV = Self.file("mkv", codec: "hevc", hdr: p5, playable: nil, mpvEDR: true)
        #expect(p5MKV.output == .mpvToneMapped && p5MKV.reason == "杜比视界需系统内核播放 MP4/MOV；mpv 无法还原其颜色")
        #expect(Self.file("mp4", codec: "dvh1", hdr: p5, engine: .mpv, mpvEDR: true).output == .mpvToneMapped)
        // Every profile still prefers the system engine, which reshapes Dolby Vision.
        #expect(Self.file("mp4", codec: "dvh1", hdr: p8, nativeHDR: false).engine == .avfoundation)
        #expect(Self.file("mp4", codec: "dvh1", hdr: p5).engine == .avfoundation)
    }

    /// Subtitles choose mpv, except for Dolby Vision the system engine would reshape and mpv cannot.
    @Test func subtitlesKeepUnshowableDolbyVisionOnTheSystemEngine() {
        func input(_ ext: String, codec: String, hdr: HDRMetadata, playable: Bool? = true) -> PlaybackRoutingInput {
            .init(containerExtension: ext, hdr: hdr, videoCodec: codec, avPlayable: playable, decoders: Self.withoutAV1, display: Self.edr)
        }
        #expect(PlaybackRoutingPolicy.keepsSystemEngineForSubtitles(input("mp4", codec: "dvh1", hdr: Self.hdr(dolbyVision: true))))
        #expect(PlaybackRoutingPolicy.keepsSystemEngineForSubtitles(input("mov", codec: "dvh1", hdr: Self.hdr(dolbyVision: true, profile: 5))))
        #expect(!PlaybackRoutingPolicy.keepsSystemEngineForSubtitles(input("mp4", codec: "dvh1", hdr: Self.hdr(dolbyVision: true, profile: 8))),
                "mpv shows the HDR10 base layer")
        #expect(!PlaybackRoutingPolicy.keepsSystemEngineForSubtitles(input("mp4", codec: "hvc1", hdr: Self.hdr())), "HDR10 goes to mpv for libass")
        #expect(!PlaybackRoutingPolicy.keepsSystemEngineForSubtitles(input("mkv", codec: "dvhe", hdr: Self.hdr(dolbyVision: true), playable: nil)),
                "The system engine cannot play it, so there is no better choice than mpv")
        #expect(!PlaybackRoutingPolicy.keepsSystemEngineForSubtitles(input("mp4", codec: "dav1", hdr: Self.hdr(dolbyVision: true))),
                "Without AV1 hardware the system engine is not an option")
    }

    /// mpv asked for or configured as the default engine renders attached subtitles itself, so the
    /// Dolby Vision hold (routing with `subtitlesChoose`) only applies when nothing chose mpv.
    @Test func aConfiguredMPVEngineIsKeptWhenSubtitlesComeWithTheOpen() {
        func requested(_ preference: FlayerEngineKind?, _ configured: FlayerEngineKind?, subtitles: Bool) -> String {
            let value = PlaybackCoordinator.requestedEngine(preference: preference, configured: configured, hasSubtitles: subtitles)
            return "\(value.engine.map { "\($0)" } ?? "auto") \(value.subtitlesChoose)"
        }
        #expect(requested(nil, .mpv, subtitles: true) == "mpv false", "The configured mpv engine wins over the Dolby Vision hold")
        #expect(requested(nil, .avfoundation, subtitles: true) == "auto true", "Subtitles still move a configured system engine to routing")
        #expect(requested(nil, nil, subtitles: true) == "auto true")
        #expect(requested(.avfoundation, .mpv, subtitles: true) == "avfoundation false", "An explicit preference always wins")
        #expect(requested(.mpv, nil, subtitles: true) == "mpv false")
        #expect(requested(nil, .avfoundation, subtitles: false) == "avfoundation false")
        #expect(requested(nil, nil, subtitles: false) == "auto false")
    }

    /// GPU readbacks carry mpv's output encoding: PQ/HLG frames are tagged BT.2100, SDR stays untagged.
    @Test func gpuReadbacksAreTaggedWithWhatMPVEncodes() throws {
        #expect(MPVLayerOutput.sdr.colorSpace == nil)
        #expect(MPVLayerOutput.pq.colorSpace?.name == CGColorSpace.itur_2100_PQ)
        #expect(MPVLayerOutput.hlg.colorSpace?.name == CGColorSpace.itur_2100_HLG)
        func pixelBuffer(_ encoding: MPVLayerOutput) throws -> CVPixelBuffer {
            var pixel: CVPixelBuffer?
            #expect(CVPixelBufferCreate(kCFAllocatorDefault, 16, 16, kCVPixelFormatType_32BGRA, nil, &pixel) == kCVReturnSuccess)
            let buffer = try #require(pixel)
            encoding.tag(buffer)
            return buffer
        }
        func attachment(_ buffer: CVPixelBuffer, _ key: CFString) -> String? {
            CVBufferCopyAttachment(buffer, key, nil).flatMap { $0 as? String }
        }
        let pq = try pixelBuffer(.pq), hlg = try pixelBuffer(.hlg), sdr = try pixelBuffer(.sdr)
        #expect(attachment(pq, kCVImageBufferTransferFunctionKey) == kCVImageBufferTransferFunction_SMPTE_ST_2084_PQ as String)
        #expect(attachment(pq, kCVImageBufferColorPrimariesKey) == kCVImageBufferColorPrimaries_ITU_R_2020 as String)
        #expect(attachment(hlg, kCVImageBufferTransferFunctionKey) == kCVImageBufferTransferFunction_ITU_R_2100_HLG as String)
        #expect(attachment(sdr, kCVImageBufferTransferFunctionKey) == nil && attachment(sdr, kCVImageBufferColorPrimariesKey) == nil)

        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("Flayer-readback-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        func written(_ encoding: MPVLayerOutput) throws -> CGColorSpace {
            let url = folder.appendingPathComponent(encoding.rawValue + ".png")
            try MPVSoftwareFrame(width: 4, height: 4, revision: 0, rgba: Data(repeating: 128, count: 64), encoding: encoding).writePNG(to: url)
            let source = try #require(CGImageSourceCreateWithURL(url as CFURL, nil))
            return try #require(CGImageSourceCreateImageAtIndex(source, 0, nil)?.colorSpace)
        }
        #expect(CGColorSpaceUsesITUR_2100TF(try written(.pq)), "A PQ readback is saved as PQ, not as device RGB")
        #expect(CGColorSpaceUsesITUR_2100TF(try written(.hlg)))
        #expect(!CGColorSpaceUsesITUR_2100TF(try written(.sdr)))
        #expect(MPVSoftwareFrame(width: 1, height: 1, revision: 0, rgba: Data(count: 4)).encoding == .sdr, "Software frames stay SDR")
    }

    @Test func wideGamutSDRIsNotHDR() {
        #expect(!Self.hdr("ITU_R_709_2").isHDR)
        #expect(Self.hdr("ITU_R_709_2").isWideGamut)
        #expect(Self.hdr("SMPTE_ST_2084_PQ").isHDR && Self.hdr("ITU_R_2100_HLG").isHDR)
        #expect(Self.hdr("", primaries: "", dolbyVision: true).isHDR)
    }

    @Test func mpvOutputPlanKeepsUserColourOutsideEDR() {
        let edr = MPVHDROutputPlan.mutations(output: .mpvEDR, layer: .pq, user: AdvancedColorSettings())
        for expected in [MPVPropertyMutation.string("target-trc", "pq"), .string("target-prim", "bt.2020"),
                         .string("target-peak", "auto"), .string("hdr-compute-peak", "no")] {
            #expect(edr.contains(expected))
        }
        #expect(MPVHDROutputPlan.mutations(output: .mpvEDR, layer: .hlg, user: AdvancedColorSettings()).contains(.string("target-trc", "hlg")))
        var user = AdvancedColorSettings()
        user.iccProfile = URL(fileURLWithPath: "/tmp/display.icc"); user.toneMapping = .reinhard
        // mpv's ICC path replaces the BT.2100 targets with display-referred SDR, so EDR output leaves it out.
        let edrWithProfile = MPVHDROutputPlan.mutations(output: .mpvEDR, layer: .pq, user: user)
        #expect(edrWithProfile.contains(.string("icc-profile", "")) && edrWithProfile.contains(.flag("icc-profile-auto", false)))
        #expect(edrWithProfile.contains(.string("target-trc", "pq")) && edrWithProfile.contains(.string("target-prim", "bt.2020")))
        user.targetPrimaries = .bt709; user.targetTransfer = .srgb; user.targetPeakNits = 100
        // Exactly what applyColor wrote before the plan existed.
        #expect(MPVHDROutputPlan.mutations(output: .mpvToneMapped, layer: .sdr, user: user) == [
            .flag("icc-profile-auto", false), .string("icc-profile", "/tmp/display.icc"), .string("tone-mapping", "reinhard"),
            .string("target-prim", "bt.709"), .string("target-trc", "srgb"), .string("target-peak", "100"), .string("hdr-compute-peak", "no")])
        #expect(MPVHDROutputPlan.layerOutput(output: .mpvEDR, sourceTransfer: "hlg", user: user) == .hlg)
        #expect(MPVHDROutputPlan.layerOutput(output: .mpvEDR, sourceTransfer: "pq", user: user) == .pq)
        #expect(MPVHDROutputPlan.layerOutput(output: .mpvToneMapped, sourceTransfer: "pq", user: user) == .sdr)
        var correctionOff = AdvancedColorSettings(); correctionOff.targetTransfer = .pq; correctionOff.targetPrimaries = .bt2020
        #expect(MPVHDROutputPlan.layerOutput(output: .sdr, sourceTransfer: "bt.1886", user: correctionOff) == .pq,
                "PQ written by mpv is tagged, never shown as SDR")
    }

    @Test func toneMappingChoicesAreThoseVoGPUSupports() {
        let supported: Set<String> = ["auto", "clip", "mobius", "reinhard", "hable", "gamma", "linear", "bt.2390"]
        #expect(Set(AdvancedToneMapping.allCases.map(\.rawValue)).isSubset(of: supported))
    }

    @Test func neutralAdjustmentsKeepHDRFreeOfAComposition() {
        let settings = PlaybackCoordinator.avVideoSettings(FlayerVideoAdjustments())
        #expect(settings.hdrMode == .passthrough)
        #expect(VideoEffectPipeline.isNeutral(settings: settings, hdr: Self.hdr()))
        #expect(!VideoEffectPipeline.isNeutral(settings: VideoSettings(), hdr: Self.hdr()), "The old default tone-mapped every HDR item")
        var brighter = FlayerVideoAdjustments(); brighter.brightness = 10
        #expect(!VideoEffectPipeline.isNeutral(settings: PlaybackCoordinator.avVideoSettings(brighter), hdr: Self.hdr()))
    }

    @Test func preferencesDecodeOldFilesWithNewDefaults() throws {
        let old = try JSONDecoder().decode(FlayerPreferences.self, from: Data(#"{"version":1,"defaultEngine":"mpv","hardwareDecoding":false}"#.utf8))
        #expect(old.videoQuality == "high" && old.qualityPreset == .high)
        #expect(old.hdrNativeDisplay && !old.mpvEDROutput)
        #expect(old.engine == .mpv && !old.hardwareDecoding)
        var changed = FlayerPreferences(); changed.videoQuality = "fast"; changed.hdrNativeDisplay = false; changed.mpvEDROutput = true
        let decoded = try JSONDecoder().decode(FlayerPreferences.self, from: try JSONEncoder().encode(changed))
        #expect(decoded == changed && decoded.qualityPreset == .fast)
        var unknown = FlayerPreferences(); unknown.videoQuality = "ultra"
        #expect(unknown.qualityPreset == .high)
    }
}
