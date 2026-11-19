import AppKit
import Foundation
import Testing
@testable import Flayer

/// Real libmpv and AVFoundation acceptance for decoding, picture quality and HDR
/// routing. Opt-in with FLAYER_NATIVE_COMMAND_ACCEPTANCE=1; fixtures are generated
/// locally with ffmpeg, audio is off and nothing touches the network. Hardware
/// expectations come from FlayerDecoderCapabilities, never from the machine name.
///
/// Evidence mode (formerly the decode matrix probe): FLAYER_DECODE_MATRIX_DIR plays
/// every file in that folder and writes what mpv used to decode-matrix.json there.
/// FLAYER_VVC_FIXTURE / FLAYER_APV_FIXTURE add conformance streams that have no
/// local encoder; they must fall back to software decoding.
@Suite("Decode matrix and HDR routing acceptance", .serialized)
@MainActor struct DecoderMatrixAcceptanceTests {
    private nonisolated static let environment = ProcessInfo.processInfo.environment
    private nonisolated static let libmpv = MPVBackend.defaultLibraryCandidates.contains { FileManager.default.fileExists(atPath: $0) }
    private nonisolated static let enabled = environment["FLAYER_NATIVE_COMMAND_ACCEPTANCE"] == "1" && libmpv
    private nonisolated static let evidenceFolder = environment["FLAYER_DECODE_MATRIX_DIR"]

    private struct Fixture {
        let name: String, width: Int, height: Int
        /// true: VideoToolbox must decode it; false: software, with one of `decoders`; nil: recorded only.
        let hardware: Bool?
        var decoders: Set<String> = []
        let arguments: [String]
    }

    private static func source(_ size: String, fps: Int = 24, seconds: Int = 2) -> [String] {
        ["-f", "lavfi", "-i", "testsrc2=s=\(size):r=\(fps):d=\(seconds)"]
    }
    /// Tags frames and container as BT.2020 PQ; setparams also reaches encoders that ignore the -color_* flags (SVT-AV1, libvpx).
    private static let hdr10Colour = ["-vf", "setparams=color_primaries=bt2020:color_trc=smpte2084:colorspace=bt2020nc",
                                      "-color_primaries", "bt2020", "-color_trc", "smpte2084", "-colorspace", "bt2020nc"]
    private static let x265HDR10 = ["-x265-params", "log-level=error:colorprim=bt2020:transfer=smpte2084:colormatrix=bt2020nc:hdr10=1:max-cll=1000,400:master-display=G(13250,34500)B(7500,3000)R(34000,16000)WP(15635,16450)L(10000000,1)"]

    private static func matrix(_ caps: FlayerDecoderCapabilities) -> [Fixture] {
        [Fixture(name: "01 HEVC Main10 1080p.mkv", width: 1920, height: 1080, hardware: caps.hardware.contains(.hevc), decoders: ["hevc"],
                 arguments: source("1920x1080") + ["-pix_fmt", "yuv420p10le", "-c:v", "libx265", "-preset", "ultrafast", "-x265-params", "log-level=error"]),
         Fixture(name: "02 HEVC Main10 4K60.mkv", width: 3840, height: 2160, hardware: caps.hardware.contains(.hevc), decoders: ["hevc"],
                 arguments: source("3840x2160", fps: 60, seconds: 1) + ["-pix_fmt", "yuv420p10le", "-c:v", "libx265", "-preset", "ultrafast", "-x265-params", "log-level=error"]),
         Fixture(name: "03 H264 High 1080p.mp4", width: 1920, height: 1080, hardware: caps.hardware.contains(.avc), decoders: ["h264"],
                 arguments: source("1920x1080") + ["-pix_fmt", "yuv420p", "-c:v", "libx264", "-preset", "ultrafast"]),
         // H.264 4:4:4 support differs by chip generation (an M4 decodes it in VideoToolbox): recorded only.
         Fixture(name: "04 H264 High444.mkv", width: 640, height: 360, hardware: nil, decoders: ["h264"],
                 arguments: source("640x360") + ["-pix_fmt", "yuv444p", "-c:v", "libx264", "-preset", "ultrafast"]),
         Fixture(name: "05 VP9 Profile2 10bit.webm", width: 1280, height: 720, hardware: caps.hardware.contains(.vp9), decoders: ["vp9", "libvpx-vp9"],
                 arguments: source("1280x720") + ["-pix_fmt", "yuv420p10le", "-c:v", "libvpx-vp9", "-profile:v", "2", "-deadline", "realtime", "-cpu-used", "8", "-b:v", "2M"]),
         Fixture(name: "06 AV1 10bit.mkv", width: 1280, height: 720, hardware: caps.hardware.contains(.av1), decoders: ["libdav1d"],
                 arguments: source("1280x720") + ["-pix_fmt", "yuv420p10le", "-c:v", "libsvtav1", "-preset", "12"]),
         Fixture(name: "07 ProRes 422HQ.mov", width: 1280, height: 720, hardware: caps.hardware.contains(.prores) ? true : nil, decoders: ["prores"],
                 arguments: source("1280x720") + ["-pix_fmt", "yuv422p10le", "-c:v", "prores_ks", "-profile:v", "3"])]
    }

    @Test(.enabled(if: enabled))
    func decodeMatrixUsesHardwareWhereThisMacHasItAndKeepsSourceSize() async throws {
        let folder = try Self.folder(); defer { try? FileManager.default.removeItem(at: folder) }
        let caps = FlayerDecoderCapabilities.current
        var fixtures = Self.matrix(caps)
        var files: [String: URL] = [:]
        for fixture in fixtures { files[fixture.name] = try await Self.encode(fixture.arguments, to: folder.appendingPathComponent(fixture.name)) }
        for (key, decoder) in [("FLAYER_VVC_FIXTURE", "vvc"), ("FLAYER_APV_FIXTURE", "apv")] {
            guard let path = Self.environment[key], FileManager.default.fileExists(atPath: path) else { continue }
            let probe = try await Self.probeSize(URL(fileURLWithPath: path))
            fixtures.append(Fixture(name: path, width: probe.0, height: probe.1, hardware: false, decoders: [decoder], arguments: []))
            files[path] = URL(fileURLWithPath: path)
        }
        var rows: [[String: String]] = []
        for fixture in fixtures {
            let row = try await Self.play(try #require(files[fixture.name]))
            rows.append(row.merging(["fixture": fixture.name], uniquingKeysWith: { $1 }))
            #expect(row["error"] == nil, "\(fixture.name): \(row["error"] ?? "")")
            #expect(row["video-params/w"] == String(fixture.width) && row["video-params/h"] == String(fixture.height),
                    "\(fixture.name) decodes at source size, got \(row["video-params/w"] ?? "?")x\(row["video-params/h"] ?? "?")")
            #expect(row["coloured"] == "true", "\(fixture.name) renders real, non-black pixels")
            if fixture.hardware == true {
                #expect(row["hwdec-current"] == "videotoolbox", "\(fixture.name) must use VideoToolbox, got \(row["hwdec-current"] ?? "?")")
                #expect(row["renderer"]?.hasSuffix("/ VideoToolbox") == true)
            } else if fixture.hardware == false {
                #expect(row["hwdec-current"] == "no", "\(fixture.name) falls back to software")
                #expect(fixture.decoders.contains(row["current-tracks/video/decoder"] ?? ""), "\(fixture.name) decoder \(row["current-tracks/video/decoder"] ?? "?")")
                #expect(row["renderer"]?.contains("软件解码 (\(row["current-tracks/video/decoder"] ?? ""))") == true)
            }
        }
        try Self.writeEvidence(rows, name: "decode-matrix-acceptance.json")
    }

    /// An M1/M2 has no AV1 decoder: excluding av1 from hwdec-codecs reproduces its software path here.
    @Test(.enabled(if: enabled))
    func av1WithoutHardwareFallsBackToDav1d() async throws {
        let folder = try Self.folder(); defer { try? FileManager.default.removeItem(at: folder) }
        let av1 = try await Self.encode(Self.source("640x360") + ["-pix_fmt", "yuv420p10le", "-c:v", "libsvtav1", "-preset", "12"],
                                        to: folder.appendingPathComponent("01 AV1.mkv"))
        let row = try await Self.play(av1) { try await $0.setProperty("hwdec-codecs", string: "h264,hevc,vp9") }
        #expect(row["hwdec-current"] == "no")
        #expect(row["current-tracks/video/decoder"] == "libdav1d")
        #expect(row["renderer"] == "libmpv OpenGL / 软件解码 (libdav1d)")
        #expect(row["coloured"] == "true" && row["video-params/w"] == "640")
    }

    /// Settings › 硬件解码 reaches the next open without a relaunch.
    @Test(.enabled(if: enabled))
    func hardwareDecodingToggleAppliesOnTheNextOpen() async throws {
        let folder = try Self.folder(); defer { try? FileManager.default.removeItem(at: folder) }
        let movie = try await Self.encode(Self.source("640x360") + ["-pix_fmt", "yuv420p10le", "-c:v", "libx265", "-x265-params", "log-level=error"],
                                          to: folder.appendingPathComponent("01 HEVC.mkv"))
        let (c, library) = Self.coordinator(folder)
        let service = Self.service(c)
        defer { service.cancel() }
        do {
            try await c.open(.init(source: .files([movie]), autoplay: false, enginePreference: .mpv))
            let core = try #require(c.mpv)
            try await Self.until { (try? await core.propertyString("hwdec-current")) == "videotoolbox" }
            #expect(c.model.media?.hardwareDecoding == true)
            c.configuration.hardwareDecoding = false
            try await c.open(.init(source: .files([movie]), autoplay: false, enginePreference: .mpv))
            try await Self.until { (try? await core.propertyString("hwdec-current")) == "no" && c.model.media?.renderer.contains("软件解码 (hevc)") == true }
            #expect(c.mpv === core, "Same backend: the toggle no longer needs a relaunch")
            #expect(c.model.media?.hardwareDecoding == false)
            #expect(try await core.propertyString("hwdec") == "no")
            c.configuration.hardwareDecoding = true
            try await c.open(.init(source: .files([movie]), autoplay: false, enginePreference: .mpv))
            try await Self.until { (try? await core.propertyString("hwdec-current")) == "videotoolbox" }
            #expect(c.model.media?.renderer == "libmpv OpenGL / VideoToolbox")
            await c.shutdown(); library.close()
        } catch { await c.shutdown(); library.close(); throw error }
    }

    @Test(.enabled(if: enabled))
    func qualityPresetStartsAsHighAndSwitchesAtRuntime() async throws {
        let folder = try Self.folder(); defer { try? FileManager.default.removeItem(at: folder) }
        let movie = try await Self.encode(Self.source("640x360") + ["-c:v", "libx264", "-preset", "ultrafast"], to: folder.appendingPathComponent("01 clip.mkv"))
        let (c, library) = Self.coordinator(folder)
        do {
            #expect(c.configuration.videoQuality == .high, "画质优先 is the default")
            try await c.open(.init(source: .files([movie]), autoplay: false, enginePreference: .mpv))
            let core = try #require(c.mpv)
            #expect(try await core.propertyString("scale") == "lanczos", "The high tier starts with explicit Lanczos, not the high-quality profile")
            #expect(try await core.propertyString("cscale") == "lanczos")
            #expect(try await core.propertyString("dscale") == "hermite")
            #expect(try await core.propertyString("dither") == "fruit")
            c.setVideoQuality(.balanced)
            try await Self.until { (try? await core.propertyString("scale")) == "lanczos" }
            #expect(try await core.propertyString("dscale") == "hermite")
            #expect(try await core.propertyString("dither") == "fruit")
            c.setVideoQuality(.fast)
            try await Self.until { (try? await core.propertyString("scale")) == "bilinear" }
            #expect(try await core.propertyString("dither") == "no")
            #expect(try await core.propertyFlag("sigmoid-upscaling") == false)
            // Kept across files; a preset chosen while idle is written at the next open.
            try await c.open(.init(source: .files([movie]), autoplay: false, enginePreference: .mpv))
            #expect(try await core.propertyString("scale") == "bilinear")
            c.close(); c.setVideoQuality(.high)
            try await c.open(.init(source: .files([movie]), autoplay: false, enginePreference: .mpv))
            #expect(try await core.propertyString("scale") == "lanczos")
            await c.shutdown(); library.close()
        } catch { await c.shutdown(); library.close(); throw error }
        let (balanced, balancedLibrary) = Self.coordinator(folder) { $0.videoQuality = .balanced }
        do {
            try await balanced.open(.init(source: .files([movie]), autoplay: false, enginePreference: .mpv))
            #expect(try await balanced.mpv?.propertyString("scale") == "lanczos")
            await balanced.shutdown(); balancedLibrary.close()
        } catch { await balanced.shutdown(); balancedLibrary.close(); throw error }
    }

    @Test(.enabled(if: enabled))
    func automaticEngineFollowsContainerCodecAndDecoders() async throws {
        let folder = try Self.folder(); defer { try? FileManager.default.removeItem(at: folder) }
        let hevc = try await Self.encode(Self.source("640x360") + ["-pix_fmt", "yuv420p10le", "-c:v", "libx265"] + Self.x265HDR10 + Self.hdr10Colour + ["-tag:v", "hvc1"],
                                         to: folder.appendingPathComponent("01 HDR10.mp4"))
        let mkv = try await Self.encode(["-i", hevc.path, "-c", "copy"], to: folder.appendingPathComponent("02 HDR10.mkv"))
        let vp9 = try await Self.encode(Self.source("640x360") + ["-pix_fmt", "yuv420p10le", "-c:v", "libvpx-vp9", "-profile:v", "2", "-deadline", "realtime",
                                                                  "-cpu-used", "8"] + Self.hdr10Colour, to: folder.appendingPathComponent("03 HDR VP9.mp4"))
        let av1 = try await Self.encode(Self.source("640x360") + ["-pix_fmt", "yuv420p10le", "-c:v", "libsvtav1", "-preset", "12"] + Self.hdr10Colour,
                                        to: folder.appendingPathComponent("04 HDR AV1.mp4"))
        let probe = try await MediaProbe.metadata(for: MediaSource(url: hevc), network: NetworkSettings())
        #expect(probe.hdr.isPQ && probe.isPlayable == true && probe.videoTracks.first?.codec == "hvc1")
        let (c, library) = Self.coordinator(folder)
        let messages = MessageLog(c), service = Self.service(c)
        defer { service.cancel() }
        do {
            try await c.open(.init(source: .files([hevc]), autoplay: false))
            #expect(c.model.engine == .avfoundation)
            #expect(c.model.media?.hdr == .hdr10)
            let display = c.currentDisplayCapability()
            #expect(c.hdrPresentation.output == (display.supportsEDR ? .systemEDR : .systemToneMapped))
            #expect(c.model.capabilities.supportsHDROutput == display.supportsEDR)
            // Neutral adjustments must not install the SDR tone-map composition (EDR would be lost).
            c.setVideoAdjustments(FlayerVideoAdjustments())
            try await Self.until { !c.hasPendingLegacyAdjustments }
            #expect(c.avEngine.player.currentItem?.videoComposition == nil)
            var brighter = FlayerVideoAdjustments(); brighter.brightness = 10
            c.setVideoAdjustments(brighter)
            try await Self.until { !c.hasPendingLegacyAdjustments && c.avEngine.player.currentItem?.videoComposition != nil }
            c.setVideoAdjustments(FlayerVideoAdjustments())
            try await Self.until { !c.hasPendingLegacyAdjustments && c.avEngine.player.currentItem?.videoComposition == nil }

            try await c.open(.init(source: .files([mkv]), autoplay: false))
            #expect(c.model.engine == .mpv)
            try await Self.until { (await c.mpv?.playbackSnapshot())?.transferFunction?.contains("pq") == true && c.hdrPresentation.output == .mpvToneMapped }
            #expect(c.model.media?.hdr == .hdr10)
            #expect(c.hdrPresentation.reason == "此格式由 mpv 播放，HDR 映射到 SDR")

            try await c.open(.init(source: .files([vp9]), autoplay: false))
            #expect(c.model.engine == .mpv, "VP9 HDR stays on mpv")

            if FlayerDecoderCapabilities.current.hardware.contains(.av1) {
                try await c.open(.init(source: .files([av1]), autoplay: false))
                #expect(c.model.engine == .avfoundation, "AV1 HDR uses the system engine where VideoToolbox decodes AV1")
            }
            c.configuration.decoderCapabilities = FlayerDecoderCapabilities(hardware: [.avc, .hevc, .vp9, .prores])
            try await c.open(.init(source: .files([av1]), autoplay: false))
            #expect(c.model.engine == .mpv, "Without AV1 hardware the system engine is not chosen")
            try await Self.until { c.hdrPresentation.reason == "此 Mac 不能硬解该 HDR 编码，由 mpv 映射到 SDR" }

            // An automatic choice that fails falls back to mpv; an explicit one reports the failure.
            c.willStartAVFoundation = { throw FlayerError(category: .decoderFailure, message: "test failure") }
            try await c.open(.init(source: .files([hevc]), autoplay: false))
            #expect(c.model.engine == .mpv)
            #expect(c.model.media?.width == 640)
            try await Self.until { messages.values.contains("系统内核无法解码此 HDR 视频，已改用 mpv") }
            await #expect(throws: FlayerError.self) { try await c.open(.init(source: .files([hevc]), autoplay: false, enginePreference: .avfoundation)) }
            c.willStartAVFoundation = nil
            messages.stop(); await c.shutdown(); library.close()
        } catch { messages.stop(); await c.shutdown(); library.close(); throw error }
    }

    /// HDR SMPTE ST 2084 自动校正 off makes mpv write PQ; the layer is tagged so it is never shown as SDR.
    @Test(.enabled(if: enabled))
    func pqCorrectionOffTagsTheLayerInsteadOfWashingOut() async throws {
        let folder = try Self.folder(); defer { try? FileManager.default.removeItem(at: folder) }
        let movie = try await Self.encode(Self.source("640x360") + ["-pix_fmt", "yuv420p10le", "-c:v", "libx265"] + Self.x265HDR10 + Self.hdr10Colour,
                                          to: folder.appendingPathComponent("01 HDR10.mkv"))
        let (c, library) = Self.coordinator(folder)
        let service = Self.service(c)
        defer { service.cancel() }
        do {
            try await c.open(.init(source: .files([movie]), autoplay: false, enginePreference: .mpv))
            let core = try #require(c.mpv)
            let layer = try #require(c.videoView.subviews.compactMap { $0 as? MPVVideoView }.first?.videoLayer)
            #expect(layer.output == .sdr && layer.colorspace == nil, "The default 8-bit path stays untagged")
            c.perform(.init(rawValue: "flayer.menu.101_0_11_2_11"))
            try await Self.until { (try? await core.propertyString("target-trc")) == "pq" && layer.output == .pq }
            #expect(layer.colorspace?.name == CGColorSpace.itur_2100_PQ)
            #expect(!layer.wantsExtendedDynamicRangeContent, "EDR needs the float framebuffer")
            c.perform(.init(rawValue: "flayer.menu.101_0_11_2_11"))
            try await Self.until { (try? await core.propertyString("target-trc")) == "auto" && layer.output == .sdr }
            #expect(layer.colorspace == nil)
            await c.shutdown(); library.close()
        } catch { await c.shutdown(); library.close(); throw error }
    }

    /// Experimental mpv EDR: a float framebuffer, PQ written by mpv and a BT.2100-tagged EDR layer.
    @Test(.enabled(if: enabled))
    func floatFramebufferWritesPQForEDROutput() async throws {
        let folder = try Self.folder(); defer { try? FileManager.default.removeItem(at: folder) }
        let movie = try await Self.encode(Self.source("640x360") + ["-pix_fmt", "yuv420p10le", "-c:v", "libx265"] + Self.x265HDR10 + Self.hdr10Colour,
                                          to: folder.appendingPathComponent("01 HDR10.mkv"))
        let backend = try MPVBackend(configuration: .init(audioEnabled: false, renderMode: .openGL, floatFramebuffer: true))
        guard backend.renderer.isFloatFramebuffer else {
            print("CGL refused a half-float pixel format on this GPU; float EDR output is not covered here")
            await backend.close(); return
        }
        do {
            try await backend.load(url: movie, autoplay: false)
            try await backend.waitUntilReady()
            let sdr = try await Self.colouredFrame(backend.renderer)
            let native = try await backend.propertySnapshot([])
            _ = try await backend.applyPropertyTransaction(MPVHDROutputPlan.mutations(output: .mpvEDR, layer: .pq, user: AdvancedColorSettings()),
                expectedGeneration: native.generation, namespace: "edr-test", domain: "color", revision: 1, fence: MPVPropertyTransactionFence())
            let readback = try await backend.propertySnapshot(["target-trc", "target-prim", "target-peak"])
            #expect(readback.strings["target-trc"] == "pq" && readback.strings["target-prim"] == "bt.2020" && readback.strings["target-peak"] == "auto")
            var pq = try backend.renderer.readFrame(width: 320, height: 180), attempts = 0
            while Self.mean(pq) >= Self.mean(sdr) - 5, attempts < 100 {
                try await Task.sleep(nanoseconds: 20_000_000); pq = try backend.renderer.readFrame(width: 320, height: 180); attempts += 1
            }
            // SDR white sits near PQ code 0.58, so the PQ encoding of the same frame is clearly darker.
            #expect(Self.mean(pq) < Self.mean(sdr) - 5, "PQ mean \(Self.mean(pq)) vs SDR mean \(Self.mean(sdr))")
            let layer = MPVVideoLayer(renderer: backend.renderer)
            layer.apply(.pq)
            #expect(layer.colorspace?.name == CGColorSpace.itur_2100_PQ && layer.wantsExtendedDynamicRangeContent)
            #expect(layer.contentsFormat == .RGBA16Float)
            layer.apply(.hlg)
            #expect(layer.colorspace?.name == CGColorSpace.itur_2100_HLG)
            layer.apply(.sdr)
            #expect(layer.colorspace == nil && !layer.wantsExtendedDynamicRangeContent)
            await backend.close()
        } catch { await backend.close(); throw error }
    }

    /// The coordinator drives the experimental path end to end on an (injected) EDR screen.
    @Test(.enabled(if: enabled))
    func mpvEDROutputFollowsTheScreen() async throws {
        let folder = try Self.folder(); defer { try? FileManager.default.removeItem(at: folder) }
        let movie = try await Self.encode(Self.source("640x360") + ["-pix_fmt", "yuv420p10le", "-c:v", "libx265"] + Self.x265HDR10 + Self.hdr10Colour,
                                          to: folder.appendingPathComponent("01 HDR10.mkv"))
        let edr = HDRDisplayCapability(potentialHeadroom: 16, currentHeadroom: 4, systemEligible: true)
        let (c, library) = Self.coordinator(folder) { $0.mpvEDROutput = true; $0.displayCapabilityOverride = edr }
        let service = Self.service(c)
        defer { service.cancel() }
        do {
            try await c.open(.init(source: .files([movie]), autoplay: false))
            let core = try #require(c.mpv)
            guard core.renderer.isFloatFramebuffer else {
                print("CGL refused a half-float pixel format on this GPU; mpv EDR output is not covered here")
                await c.shutdown(); library.close(); return
            }
            let layer = try #require(c.videoView.subviews.compactMap { $0 as? MPVVideoView }.first?.videoLayer)
            try await Self.until { c.hdrPresentation.output == .mpvEDR && layer.output == .pq }
            try await Self.until { (try? await core.propertyString("target-trc")) == "pq" }
            #expect(try await core.propertyString("target-prim") == "bt.2020")
            #expect(c.model.capabilities.supportsHDROutput)
            // Moving to an SDR screen hands the colour targets back to the user's settings.
            c.configuration.displayCapabilityOverride = .sdr
            c.refreshHDRPresentation()
            try await Self.until { c.hdrPresentation.output == .mpvToneMapped && layer.output == .sdr }
            try await Self.until { (try? await core.propertyString("target-trc")) == "auto" }
            await c.shutdown(); library.close()
        } catch { await c.shutdown(); library.close(); throw error }
    }

    /// The colour transactions behind mpv EDR follow what mpv writes: the ICC profile is left out
    /// while mpv encodes PQ, readbacks carry the encoding, a screen change keeps a colour change in
    /// flight, and a refused EDR start leaves the badge and the layer on what mpv still writes.
    @Test(.enabled(if: enabled))
    func mpvEDRColourTransactionsFollowWhatMPVWrites() async throws {
        let folder = try Self.folder(); defer { try? FileManager.default.removeItem(at: folder) }
        let movie = try await Self.encode(Self.source("640x360") + ["-pix_fmt", "yuv420p10le", "-c:v", "libx265"] + Self.x265HDR10 + Self.hdr10Colour,
                                          to: folder.appendingPathComponent("01 HDR10.mkv"))
        let profile = folder.appendingPathComponent("display.icc")
        try FileManager.default.copyItem(at: URL(fileURLWithPath: "/System/Library/ColorSync/Profiles/Display P3.icc"), to: profile)
        let edr = HDRDisplayCapability(potentialHeadroom: 16, currentHeadroom: 4, systemEligible: true)
        let (c, library) = Self.coordinator(folder) { $0.mpvEDROutput = true; $0.displayCapabilityOverride = edr }
        let service = Self.service(c)
        defer { service.cancel() }
        do {
            try await c.open(.init(source: .files([movie]), autoplay: false))
            let core = try #require(c.mpv)
            guard core.renderer.isFloatFramebuffer else {
                print("CGL refused a half-float pixel format on this GPU; mpv EDR output is not covered here")
                await c.shutdown(); library.close(); return
            }
            let layer = try #require(c.videoView.subviews.compactMap { $0 as? MPVVideoView }.first?.videoLayer)
            try await Self.until { c.hdrPresentation.output == .mpvEDR && layer.output == .pq }
            var settings = AdvancedColorSettings(); settings.iccProfile = profile
            try await c.advancedMedia.applyColor(settings)
            #expect(try await core.propertyString("icc-profile") == "", "mpv's ICC path would turn the PQ output into display-referred SDR")
            #expect(try await core.propertyString("target-trc") == "pq" && layer.output == .pq)
            #expect(try core.renderer.readFrame(width: 64, height: 36).encoding == .pq, "Snapshots and PiP decode the PQ readback")

            // The screen changes while a colour change is in flight: the EDR rewrite applies the new settings.
            var reinhard = settings; reinhard.toneMapping = .reinhard
            let change = Task { try await c.advancedMedia.applyColor(reinhard) }
            c.configuration.displayCapabilityOverride = .sdr
            c.refreshHDRPresentation()
            _ = await change.result
            try await Self.until { c.hdrPresentation.output == .mpvToneMapped && layer.output == .sdr && c.advancedMedia.color == reinhard }
            #expect(try await core.propertyString("tone-mapping") == "reinhard")
            #expect(try await core.propertyString("icc-profile") == profile.path, "Tone-mapped output uses the profile again")
            #expect(try core.renderer.readFrame(width: 64, height: 36).encoding == .sdr)

            // The profile disappears, so the next EDR start is refused: mpv keeps SDR targets and nothing claims PQ.
            try FileManager.default.removeItem(at: profile)
            c.configuration.displayCapabilityOverride = edr
            c.refreshHDRPresentation()
            try await Self.until { c.hdrPresentation.reason == "无法切换到 mpv EDR 输出，HDR 映射到 SDR" }
            #expect(c.hdrPresentation.output == .mpvToneMapped && !c.model.capabilities.supportsHDROutput)
            #expect(layer.output == .sdr && layer.colorspace == nil)
            #expect(try await core.propertyString("target-trc") != "pq")
            await c.shutdown(); library.close()
        } catch { await c.shutdown(); library.close(); throw error }
    }

    /// A float pixel format CGL accepts but whose context it then refuses falls back to the 8-bit framebuffer.
    @Test(.enabled(if: enabled))
    func refusedFloatContextFallsBackToEightBit() async throws {
        let folder = try Self.folder(); defer { try? FileManager.default.removeItem(at: folder) }
        let movie = try await Self.encode(Self.source("320x180") + ["-pix_fmt", "yuv420p", "-c:v", "libx264", "-preset", "ultrafast"],
                                          to: folder.appendingPathComponent("01 SDR.mkv"))
        var configuration = MPVBackendConfiguration(audioEnabled: false, renderMode: .openGL, floatFramebuffer: true)
        configuration.refusesFloatContext = true
        let backend = try MPVBackend(configuration: configuration)
        do {
            #expect(!backend.renderer.isFloatFramebuffer)
            try await backend.load(url: movie, autoplay: false)
            try await backend.waitUntilReady()
            let frame = try await Self.colouredFrame(backend.renderer)
            #expect(frame.width == 320 && frame.encoding == .sdr)
            await backend.close()
        } catch { await backend.close(); throw error }
    }

    /// Dolby Vision on the system engine keeps its colours when subtitles come: attached and added
    /// subtitles wait for an explicit switch to mpv, which then loads them.
    @Test(.enabled(if: enabled))
    func dolbyVisionSubtitlesWaitForAnExplicitSwitchToMPV() async throws {
        guard FlayerDecoderCapabilities.current.hardware.contains(.hevc) else { return }
        let folder = try Self.folder(); defer { try? FileManager.default.removeItem(at: folder) }
        // The dvh1 sample entry is what the probe reads as Dolby Vision (profile unknown).
        let movie = try await Self.encode(Self.source("640x360") + ["-pix_fmt", "yuv420p10le", "-c:v", "libx265"] + Self.x265HDR10 + Self.hdr10Colour + ["-tag:v", "dvh1"],
                                          to: folder.appendingPathComponent("01 DV.mp4"))
        let attached = folder.appendingPathComponent("attached.srt"), added = folder.appendingPathComponent("added.srt")
        for url in [attached, added] { try Data("1\n00:00:00,000 --> 00:00:05,000\nText\n".utf8).write(to: url) }
        let (c, library) = Self.coordinator(folder)
        let messages = MessageLog(c)
        do {
            try await c.open(.init(source: .files([movie]), autoplay: false), attachingSubtitles: [attached])
            #expect(c.model.engine == .avfoundation && c.model.media?.hdr == .dolbyVision)
            try await Self.until { messages.values.contains("杜比视界视频由系统内核播放以保持颜色正确；外挂字幕需要 mpv 内核，改用 mpv 内核即可加载（颜色将不正确）") }
            do {
                try await c.addExternalTrack(added, kind: .subtitle)
                Issue.record("Adding a subtitle must not reopen Dolby Vision in mpv by itself")
            } catch let error as FlayerError {
                #expect(error.recoveries == [.switchEngine(.mpv)])
                #expect(error.message == "杜比视界视频由系统内核播放；外挂字幕需要 mpv 内核，但 mpv 无法还原杜比视界的颜色")
            }
            #expect(c.model.engine == .avfoundation)
            try await c.switchEngine(.mpv)
            #expect(c.model.engine == .mpv)
            let core = try #require(c.mpv)
            try await Self.until {
                Set(await core.playbackSnapshot().tracks.filter { $0.kind == "sub" && $0.external }.compactMap(\.externalFilename)) == [attached.path, added.path]
            }
            messages.stop(); await c.shutdown(); library.close()
        } catch { messages.stop(); await c.shutdown(); library.close(); throw error }
    }

    /// An automatic system-engine choice is made again when the queue advances, so the next item's
    /// batch subtitles choose mpv; an explicitly chosen system engine holds them and says so.
    @Test(.enabled(if: enabled))
    func anAdvanceFromAnAutomaticSystemEngineLetsTheNextItemsSubtitlesChooseMPV() async throws {
        guard FlayerDecoderCapabilities.current.hardware.contains(.hevc) else { return }
        let folder = try Self.folder(); defer { try? FileManager.default.removeItem(at: folder) }
        let hdr = try await Self.encode(Self.source("640x360", seconds: 1) + ["-pix_fmt", "yuv420p10le", "-c:v", "libx265"] + Self.x265HDR10 + Self.hdr10Colour
                                        + ["-tag:v", "hvc1"], to: folder.appendingPathComponent("Show 01.mp4"))
        let sdr = try await Self.encode(Self.source("320x180") + ["-pix_fmt", "yuv420p", "-c:v", "libx264", "-preset", "ultrafast"],
                                        to: folder.appendingPathComponent("Show 02.mp4"))
        let subtitle = folder.appendingPathComponent("Show 02.srt")
        try Data("1\n00:00:00,000 --> 00:00:02,000\nEpisode 2\n".utf8).write(to: subtitle)
        let notice = "系统内核不显示外挂字幕；改用 mpv 内核即可加载"
        let (c, library) = Self.coordinator(folder)
        let messages = MessageLog(c), service = Self.service(c)
        defer { service.cancel() }
        do {
            c.setBatchSubtitles([sdr: [subtitle]])
            try await c.open(.init(source: .files([hdr, sdr]), autoplay: true))
            #expect(c.model.engine == .avfoundation, "HDR10 HEVC plays on the system engine automatically")
            try await Self.until(seconds: 20) { c.model.media?.sourceURL == sdr }
            #expect(c.model.engine == .mpv, "The next item's subtitles choose mpv")
            let core = try #require(c.mpv)
            try await Self.until {
                await core.playbackSnapshot().tracks.contains { $0.kind == "sub" && $0.external && $0.externalFilename == subtitle.path }
            }
            #expect(!messages.values.contains(notice))

            try await c.switchEngine(.avfoundation)
            #expect(c.model.engine == .avfoundation)
            try await Self.until { messages.values.contains(notice) }
            messages.stop(); await c.shutdown(); library.close()
        } catch { messages.stop(); await c.shutdown(); library.close(); throw error }
    }

    /// mpv configured as the default engine renders the subtitles attached to Dolby Vision, as it
    /// does without them: the subtitles do not move the file to the system engine and hold them.
    @Test(.enabled(if: enabled))
    func aConfiguredMPVEngineLoadsSubtitlesAttachedToDolbyVision() async throws {
        guard FlayerDecoderCapabilities.current.hardware.contains(.hevc) else { return }
        let folder = try Self.folder(); defer { try? FileManager.default.removeItem(at: folder) }
        let movie = try await Self.dolbyVisionMovie(in: folder)
        let attached = folder.appendingPathComponent("attached.srt")
        try Data("1\n00:00:00,000 --> 00:00:05,000\nText\n".utf8).write(to: attached)
        let (c, library) = Self.coordinator(folder) { $0.defaultEngine = .mpv }
        let messages = MessageLog(c)
        do {
            try await c.open(.init(source: .files([movie]), autoplay: false), attachingSubtitles: [attached])
            #expect(c.model.engine == .mpv)
            let core = try #require(c.mpv)
            try await Self.until { await core.playbackSnapshot().tracks.contains { $0.kind == "sub" && $0.external && $0.externalFilename == attached.path } }
            #expect(!messages.values.contains { $0.contains("外挂字幕需要 mpv 内核") }, "\(messages.values)")
            messages.stop(); await c.shutdown(); library.close()
        } catch { messages.stop(); await c.shutdown(); library.close(); throw error }
    }

    /// A Dolby Vision open superseded while its routing probe returns neither holds its subtitles
    /// for the newer open nor shows its message over it.
    @Test(.enabled(if: enabled))
    func aSupersededDolbyVisionOpenHoldsNothingForTheNextOpen() async throws {
        guard FlayerDecoderCapabilities.current.hardware.contains(.hevc) else { return }
        let folder = try Self.folder(); defer { try? FileManager.default.removeItem(at: folder) }
        let movie = try await Self.dolbyVisionMovie(in: folder)
        let plain = try await Self.encode(Self.source("320x180") + ["-pix_fmt", "yuv420p", "-c:v", "libx264", "-preset", "ultrafast"],
                                          to: folder.appendingPathComponent("02 SDR.mp4"))
        let attached = folder.appendingPathComponent("attached.srt")
        try Data("1\n00:00:00,000 --> 00:00:05,000\nText\n".utf8).write(to: attached)
        let (c, library) = Self.coordinator(folder)
        let messages = MessageLog(c)
        do {
            let first = c.generation &+ 1
            var next: Task<Void, Error>?
            c.didProbeRouting = { [weak c] in
                guard let c else { return }
                c.didProbeRouting = nil
                next = Task { try await c.open(.init(source: .files([plain]), autoplay: false, enginePreference: .avfoundation)) }
                while c.generation == first { await Task.yield() }
            }
            do {
                try await c.open(.init(source: .files([movie]), autoplay: false), attachingSubtitles: [attached])
                Issue.record("The Dolby Vision open was superseded")
            } catch is CancellationError {}
            try await #require(next).value
            #expect(c.model.engine == .avfoundation && c.model.media?.sourceURL == plain)
            #expect(!messages.values.contains { $0.contains("外挂字幕需要 mpv 内核") }, "\(messages.values)")
            try await c.switchEngine(.mpv)
            let core = try #require(c.mpv)
            try await Task.sleep(nanoseconds: 300_000_000)
            let external = await core.playbackSnapshot().tracks.filter { $0.kind == "sub" && $0.external }
            #expect(external.isEmpty, "The superseded open's subtitle is not loaded into the next file: \(external.map { $0.externalFilename ?? "-" })")
            messages.stop(); await c.shutdown(); library.close()
        } catch { messages.stop(); await c.shutdown(); library.close(); throw error }
    }

    /// The dvh1 sample entry is what the probe reads as Dolby Vision (profile unknown).
    private static func dolbyVisionMovie(in folder: URL) async throws -> URL {
        try await encode(source("640x360") + ["-pix_fmt", "yuv420p10le", "-c:v", "libx265"] + x265HDR10 + hdr10Colour + ["-tag:v", "dvh1"],
                         to: folder.appendingPathComponent("01 DV.mp4"))
    }

    /// 10 s headless samples under 画质优先: 4K60 HEVC downscaled and 1080p60 upscaled to a Retina-sized target.
    /// Drop counts are reported, not judged; offscreen rendering is not the foreground window path.
    @Test(.enabled(if: enabled))
    func highQualityPresetSamplesAt4K60And1080p60() async throws {
        let folder = try Self.folder(); defer { try? FileManager.default.removeItem(at: folder) }
        let uhd = try await Self.encode(Self.source("3840x2160", fps: 60, seconds: 12) + ["-pix_fmt", "yuv420p10le", "-c:v", "libx265", "-preset", "ultrafast",
                                                                                         "-x265-params", "log-level=error"], to: folder.appendingPathComponent("01 4K60 HEVC10.mkv"))
        let fhd = try await Self.encode(Self.source("1920x1080", fps: 60, seconds: 12) + ["-pix_fmt", "yuv420p", "-c:v", "libx264", "-preset", "ultrafast"],
                                        to: folder.appendingPathComponent("02 1080p60 H264.mp4"))
        var reports: [[String: Any]] = []
        for (file, target) in [(uhd, (2560, 1440)), (fhd, (2560, 1600))] {
            let backend = try MPVBackend(configuration: .init(audioEnabled: false, renderMode: .openGL, videoQuality: .high))
            let renderer = backend.renderer
            let servicing = Task.detached {
                while !Task.isCancelled {
                    if renderer.needsFrame() { try? renderer.renderOffscreen(width: target.0, height: target.1) }
                    try? await Task.sleep(nanoseconds: 1_000_000)
                }
            }
            do {
                try await backend.load(url: file, autoplay: true)
                try await backend.waitUntilReady()
                let startFrames = renderer.metrics().renderedFrames
                try await Task.sleep(nanoseconds: 10_000_000_000)
                let snapshot = await backend.playbackSnapshot()
                let report: [String: Any] = ["file": file.lastPathComponent, "target": "\(target.0)x\(target.1)",
                    "scale": (try await backend.propertyString("scale")) ?? "", "cscale": (try await backend.propertyString("cscale")) ?? "",
                    "hwdec": snapshot.hardwareDecoder,
                    "renderedFrames": renderer.metrics().renderedFrames - startFrames,
                    "droppedFrames": snapshot.droppedFrames, "decoderDroppedFrames": snapshot.decoderDroppedFrames,
                    "position": snapshot.position]
                print("QUALITY_SAMPLE", report.sorted { $0.key < $1.key }.map { "\($0.key)=\($0.value)" }.joined(separator: " "))
                reports.append(report)
                #expect(snapshot.state != .failed)
                #expect(report["scale"] as? String == "lanczos", "The high tier sets explicit Lanczos, not the high-quality profile")
                if FlayerDecoderCapabilities.current.hardware.contains(.hevc), file == uhd { #expect(snapshot.hardwareDecoder == "videotoolbox") }
                servicing.cancel(); await servicing.value; await backend.close()
            } catch { servicing.cancel(); await servicing.value; await backend.close(); throw error }
        }
        if let directory = Self.environment["FLAYER_MPV_ARTIFACT_DIR"] {
            let url = URL(fileURLWithPath: directory)
            try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
            try JSONSerialization.data(withJSONObject: reports, options: [.prettyPrinted, .sortedKeys])
                .write(to: url.appendingPathComponent("high-quality-10s-samples.json"), options: .atomic)
        }
    }

    /// Evidence mode: every media file in FLAYER_DECODE_MATRIX_DIR, recorded as decoded.
    @Test(.enabled(if: evidenceFolder != nil && libmpv))
    func recordWhatEachFileDecodesWith() async throws {
        let folder = URL(fileURLWithPath: try #require(Self.evidenceFolder))
        let files = try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)
            .filter { ["mp4", "mkv", "webm", "mov", "ts", "m2ts", "vvc", "266", "apv"].contains($0.pathExtension.lowercased()) }
            .sorted { $0.lastPathComponent < $1.lastPathComponent }
        var rows: [[String: String]] = []
        for file in files { rows.append(try await Self.play(file).merging(["file": file.lastPathComponent], uniquingKeysWith: { $1 })) }
        let data = try JSONSerialization.data(withJSONObject: rows, options: [.prettyPrinted, .sortedKeys])
        try data.write(to: folder.appendingPathComponent("decode-matrix.json"))
        #expect(!rows.isEmpty)
    }

    // MARK: Helpers

    /// Plays one file on an OpenGL backend under 画质优先 and records what mpv actually used.
    private static func play(_ file: URL, configure: ((MPVBackend) async throws -> Void)? = nil) async throws -> [String: String] {
        let backend = try MPVBackend(configuration: .init(audioEnabled: false, renderMode: .openGL, videoQuality: .high))
        let renderer = backend.renderer
        let servicing = Task.detached {
            while !Task.isCancelled {
                if renderer.needsFrame() { _ = try? renderer.readFrame(width: 320, height: 180) }
                try? await Task.sleep(nanoseconds: 4_000_000)
            }
        }
        var row: [String: String] = [:]
        do {
            try await configure?(backend)
            try await backend.load(url: file, autoplay: true)
            try await backend.waitUntilReady()
            try? await until(seconds: 5) {
                let snapshot = await backend.playbackSnapshot()
                let decoder = try? await backend.propertyString("current-tracks/video/decoder")
                return snapshot.width > 0 && !snapshot.hardwareDecoder.isEmpty && decoder != nil
            }
            row["coloured"] = String((try? await colouredFrame(renderer)) != nil)
            for name in ["video-codec", "hwdec-current", "current-tracks/video/decoder", "video-params/w", "video-params/h",
                         "video-params/pixelformat", "video-params/hw-pixelformat", "video-params/gamma", "video-params/primaries",
                         "container-fps", "estimated-vf-fps", "decoder-frame-drop-count", "frame-drop-count", "time-pos", "scale"] {
                row[name] = (try? await backend.propertyString(name)) ?? "nil"
            }
            let snapshot = await backend.playbackSnapshot()
            row["renderer"] = snapshot.renderer
            if snapshot.state == .failed { row["error"] = snapshot.error ?? "failed" }
        } catch { row["error"] = String(describing: error) }
        servicing.cancel(); await servicing.value
        await backend.close()
        return row
    }

    private static func colouredFrame(_ renderer: MPVRenderer) async throws -> MPVSoftwareFrame {
        for _ in 0..<150 {
            let frame = try renderer.readFrame(width: 320, height: 180)
            if frame.rgba.contains(where: { $0 > 20 && $0 < 230 }) { return frame }
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        throw MPVBackendError.timedOut
    }

    private static func mean(_ frame: MPVSoftwareFrame) -> Double {
        var sum = 0, count = 0
        for (index, value) in frame.rgba.enumerated() where index % 4 != 3 { sum += Int(value); count += 1 }
        return count > 0 ? Double(sum) / Double(count) : 0
    }

    private static func coordinator(_ folder: URL, configure: (inout PlaybackCoordinatorConfiguration) -> Void = { _ in }) -> (PlaybackCoordinator, MediaLibrary) {
        _ = NSApplication.shared
        var configuration = PlaybackCoordinatorConfiguration(softwareRendering: false, audioEnabled: false, persistHistory: false)
        configuration.similarFiles = .selected
        configure(&configuration)
        let library = MediaLibrary(databaseURL: folder.appendingPathComponent(UUID().uuidString + ".sqlite"))
        let c = PlaybackCoordinator(configuration: configuration, playlist: PlaylistStore(fileURL: folder.appendingPathComponent(UUID().uuidString + ".json")),
                                    library: library)
        return (c, library)
    }

    /// Renders the coordinator's mpv frames as a window would, so state and pixels advance headlessly.
    private static func service(_ c: PlaybackCoordinator) -> Task<Void, Never> {
        Task.detached {
            while !Task.isCancelled {
                if let renderer = await MainActor.run(body: { c.mpv?.renderer }), renderer.needsFrame() {
                    _ = try? renderer.readFrame(width: 320, height: 180)
                }
                try? await Task.sleep(nanoseconds: 4_000_000)
            }
        }
    }

    private static func encode(_ arguments: [String], to output: URL) async throws -> URL {
        let ffmpeg = URL(fileURLWithPath: "/opt/homebrew/bin/ffmpeg")
        let result = try await BackendProcess.run(executable: ffmpeg, arguments: ["-hide_banner", "-loglevel", "error", "-y"] + arguments + [output.path], timeout: 300)
        #expect(result.status == 0, "ffmpeg could not write \(output.lastPathComponent)")
        return output
    }

    private static func probeSize(_ file: URL) async throws -> (Int, Int) {
        let ffprobe = URL(fileURLWithPath: "/opt/homebrew/bin/ffprobe")
        let result = try await BackendProcess.run(executable: ffprobe, arguments: ["-v", "error", "-select_streams", "v:0", "-show_entries",
                                                                                   "stream=width,height", "-of", "csv=p=0", file.path])
        let parts = String(decoding: result.stdout, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines).split(separator: ",").compactMap { Int($0) }
        return parts.count == 2 ? (parts[0], parts[1]) : (0, 0)
    }

    private static func writeEvidence(_ rows: [[String: String]], name: String) throws {
        guard let directory = environment["FLAYER_MPV_ARTIFACT_DIR"] else { return }
        let url = URL(fileURLWithPath: directory)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        try JSONSerialization.data(withJSONObject: rows, options: [.prettyPrinted, .sortedKeys]).write(to: url.appendingPathComponent(name), options: .atomic)
    }

    private static func folder() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("Flayer-decode-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    private static func until(seconds: Double = 8, _ predicate: () async -> Bool) async throws {
        let deadline = Date().addingTimeInterval(seconds)
        while Date() < deadline { if await predicate() { return }; try await Task.sleep(nanoseconds: 20_000_000) }
        throw MPVBackendError.timedOut
    }
}

/// Collects coordinator messages for assertions.
@MainActor private final class MessageLog {
    private(set) var values: [String] = []
    private var task: Task<Void, Never>?
    init(_ c: PlaybackCoordinator) {
        let events = c.events
        task = Task { @MainActor [weak self] in
            for await event in events { if case .message(let text, _) = event { self?.values.append(text) } }
        }
    }
    func stop() { task?.cancel() }
}
