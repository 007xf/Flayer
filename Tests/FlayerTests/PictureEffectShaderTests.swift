import Foundation
import Testing
@testable import Flayer

/// Every distinct shader chain the picture-effect policy can emit, rendered through real libmpv OpenGL
/// (the offscreen harness path) at a ratio where it engages. Gated: FLAYER_RUN_SHADER_TEST=1.
@Suite("Picture effect shader chains", .serialized)
struct PictureEffectShaderTests {
    struct Variant: Hashable {
        var shaders: [String]
        var tunables: [String: [String: Double]]
        var options: [String]
        static func == (a: Variant, b: Variant) -> Bool { a.shaders == b.shaders && a.options == b.options && a.tunables == b.tunables }
        func hash(into h: inout Hasher) { h.combine(shaders); h.combine(options) }
    }

    /// The variants of a grid of inputs, each with the largest ratio at which it appeared (up to 3).
    static func variants() -> [(variant: Variant, ratio: Double)] {
        var found: [Variant: Double] = [:]
        let ratios: [Double] = [1.0, 1.2, 1.5, 2.0, 3.0]
        let others: [(inout PictureEffectInputs) -> Void] = [
            { _ in }, { $0.animeHint = .likely }, { $0.bitrate = 400_000; $0.isNetworkSource = true }, { $0.bitrate = 150_000 },
            { $0.frameRate = 60 }, { $0.onBattery = true }, { $0.lowPowerMode = true }, { $0.unavailableShaders = ["cflLite"] },
            { $0.bitrate = 400_000; $0.bitDepth = 10 },
        ]
        for mode in PictureEffectMode.allCases where mode != .custom {
            for chain in PictureEffectAnimeChain.allCases {
                for level in ShaderSharpenLevel.allCases {
                    for tier in [0, 2, 3] {
                        for ratio in ratios {
                            for edit in others {
                                var i = PictureEffectInputs(sourceWidth: 1000, sourceHeight: 1000, outputWidth: 1000 * ratio, outputHeight: 1000 * ratio, frameRate: 24)
                                i.mode = mode; i.animeChain = chain; i.sharpenLevel = level; i.tierCeiling = tier
                                edit(&i)
                                guard let plan = PictureEffectPolicy.plan(i), !plan.shaders.isEmpty else { continue }
                                let o = plan.options
                                var options = ["scale=\(o.scale)", "cscale=\(o.cscale)", "deband=\(o.deband ? "yes" : "no")"]
                                if let set = o.debandSet {
                                    options += ["deband-iterations=\(set.iterations)", "deband-threshold=\(set.threshold)",
                                                "deband-range=\(set.range)", "deband-grain=\(set.grain)"]
                                }
                                let key = Variant(shaders: plan.shaders, tunables: plan.tunables, options: options)
                                found[key] = max(found[key] ?? 0, ratio)
                            }
                        }
                    }
                }
            }
        }
        return found.map { ($0.key, $0.value) }.sorted { $0.variant.shaders.joined(separator: ",") + $0.variant.options.joined() < $1.variant.shaders.joined(separator: ",") + $1.variant.options.joined() }
    }

    @Test func theGridYieldsDistinctChains() {
        let all = Self.variants()
        #expect(all.count >= 15)
        #expect(Set(all.map(\.variant.shaders)).count >= 10)
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["FLAYER_RUN_SHADER_TEST"] == "1"
                   && MPVBackend.defaultLibraryCandidates.contains { FileManager.default.fileExists(atPath: $0) }))
    func everyChainThePolicyCanEmitCompilesWithoutShaderErrors() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("FlayerEffects-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let movie = directory.appendingPathComponent("source.mkv")
        let generator = Process(); generator.executableURL = URL(fileURLWithPath: "/opt/homebrew/bin/ffmpeg")
        generator.arguments = ["-hide_banner", "-loglevel", "error", "-f", "lavfi", "-i", "testsrc2=s=320x180:r=24:d=2", "-c:v", "libx264",
                               "-pix_fmt", "yuv420p", movie.path]
        generator.standardOutput = FileHandle.nullDevice; generator.standardError = FileHandle.nullDevice
        try generator.run(); generator.waitUntilExit(); try #require(generator.terminationStatus == 0)
        let cache = directory.appendingPathComponent("cache")
        var rendered = 0
        for (variant, ratio) in Self.variants() {
            var request = ShadeCommand.Request()
            request.input = movie.path
            request.width = max(1, Int((320 * ratio).rounded())); request.height = max(1, Int((180 * ratio).rounded()))
            request.frames = 2
            request.shaders = try variant.shaders.map { id in
                try MPVShaderLibrary.resolve(id, tunables: MPVShaderLibrary.effectiveTunables(id, stored: variant.tunables[id]), cacheRoot: cache).path
            }
            request.options = try variant.options.map(ShadeCommand.parseOption)
            var reference = request
            reference.shaders = []
            let base = try await ShadeCommand.render(reference)
            let report = try await ShadeCommand.render(request)
            let label = "\(variant.shaders) \(variant.options.prefix(3)) at \(ratio)x"
            #expect(report.errors.isEmpty, Comment(rawValue: "shader errors for \(label): \(report.errors)"))
            // CfL Lite replaces an existing mpv pass (chroma upscaling), so its pass count does not rise.
            if variant.shaders != ["cflLite"] {
                #expect(report.passesCompiled > base.passesCompiled, Comment(rawValue: "chain did not engage: \(label)"))
            }
            rendered += 1
        }
        print("PICTURE-EFFECT-CHAINS rendered \(rendered) distinct chains without shader errors")
        #expect(rendered >= 15)
    }

    /// Three cases end to end with the clip named by FLAYER_EFFECT_CLIP: what the policy picks on this machine,
    /// rendered through libmpv OpenGL with its shaders, tunables and options. The numbers print as JSON lines.
    @MainActor
    @Test(.enabled(if: ProcessInfo.processInfo.environment["FLAYER_RUN_SHADER_TEST"] == "1"
                   && ProcessInfo.processInfo.environment["FLAYER_EFFECT_CLIP"] != nil
                   && MPVBackend.defaultLibraryCandidates.contains { FileManager.default.fileExists(atPath: $0) }))
    func threeCasesEndToEnd() async throws {
        let clip = try #require(ProcessInfo.processInfo.environment["FLAYER_EFFECT_CLIP"])
        let probe = Process(); probe.executableURL = URL(fileURLWithPath: "/opt/homebrew/bin/ffprobe")
        probe.arguments = ["-v", "error", "-select_streams", "v:0", "-show_entries", "stream=width,height,r_frame_rate,bit_rate,codec_name,pix_fmt",
                           "-show_entries", "format=bit_rate", "-of", "json", clip]
        let pipe = Pipe(); probe.standardOutput = pipe
        try probe.run(); let data = pipe.fileHandleForReading.readDataToEndOfFile(); probe.waitUntilExit()
        let json = try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        let stream = try #require((json["streams"] as? [[String: Any]])?.first)
        let rate = (stream["r_frame_rate"] as? String).map { $0.split(separator: "/").compactMap { Double($0) } } ?? [24]
        let fps = rate.count == 2 && rate[1] > 0 ? rate[0] / rate[1] : rate[0]
        let width = Double(stream["width"] as? Int ?? 0), height = Double(stream["height"] as? Int ?? 0)
        let bitrate = Double(stream["bit_rate"] as? String ?? "") ?? Double((json["format"] as? [String: Any])?["bit_rate"] as? String ?? "")
        let power = SystemPictureEffectPower()
        let cases: [(name: String, mode: PictureEffectMode, out: (Int, Int))] = [
            ("smart 1080p to 4K", .smart, (3840, 2160)), ("anime 1080p to 4K", .anime, (3840, 2160)), ("smart 1:1", .smart, (Int(width), Int(height))),
        ]
        let cache = FileManager.default.temporaryDirectory.appendingPathComponent("FlayerEffects-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: cache) }
        for c in cases {
            var inputs = PictureEffectInputs(sourceWidth: width, sourceHeight: height, outputWidth: Double(c.out.0), outputHeight: Double(c.out.1), frameRate: fps)
            inputs.codec = stream["codec_name"] as? String
            inputs.bitrate = bitrate
            inputs.bitDepth = (stream["pix_fmt"] as? String)?.contains("10") == true ? 10 : 8
            let state = power.state
            inputs.lowPowerMode = state.lowPowerMode; inputs.thermal = state.thermal; inputs.onBattery = state.onBattery
            inputs.gpuClass = power.gpuClass
            inputs.mode = c.mode
            let plan = try #require(PictureEffectPolicy.plan(inputs))
            var request = ShadeCommand.Request()
            request.input = clip; request.width = c.out.0; request.height = c.out.1; request.seek = 1; request.frames = 60
            request.shaders = try plan.shaders.map { id in
                try MPVShaderLibrary.resolve(id, tunables: MPVShaderLibrary.effectiveTunables(id, stored: plan.tunables[id]), cacheRoot: cache).path
            }
            let o = plan.options
            var options = ["scale=\(o.scale)", "cscale=\(o.cscale)", "deband=\(o.deband ? "yes" : "no")"]
            if let set = o.debandSet {
                options += ["deband-iterations=\(set.iterations)", "deband-threshold=\(set.threshold)", "deband-range=\(set.range)", "deband-grain=\(set.grain)"]
            }
            request.options = try options.map(ShadeCommand.parseOption)
            var baseline = request; baseline.shaders = []
            baseline.options = try ["scale=lanczos", "cscale=lanczos"].map(ShadeCommand.parseOption)
            let reference = try await ShadeCommand.render(baseline)
            let report = try await ShadeCommand.render(request)
            #expect(report.errors.isEmpty)
            let line: [String: Any] = [
                "case": c.name, "source": "\(Int(width))x\(Int(height))", "output": "\(c.out.0)x\(c.out.1)", "fps": fps, "bitrate": bitrate ?? -1,
                "power": "lowPower=\(state.lowPowerMode) thermal=\(state.thermal) battery=\(state.onBattery)",
                "plan": plan.shaders, "level": plan.level, "options": options, "reasons": plan.reasons.map(\.rawValue),
                "baselineMeanMs": reference.json["renderMillisecondsMean"] ?? 0, "baselineP95Ms": reference.json["renderMillisecondsP95"] ?? 0,
                "meanMs": report.json["renderMillisecondsMean"] ?? 0, "p95Ms": report.json["renderMillisecondsP95"] ?? 0,
                "firstFrameMs": report.firstFrameMilliseconds, "passes": report.passesCompiled, "baselinePasses": reference.passesCompiled,
            ]
            let text = try JSONSerialization.data(withJSONObject: line, options: [.sortedKeys])
            print("PICTURE-EFFECT-CASE " + String(decoding: text, as: UTF8.self))
        }
    }

    /// The mpv properties the controller reads on demand exist in libmpv and carry numbers for a playing file,
    /// (`video-bitrate` may stay unset for a while; the controller copes).
    @Test(.enabled(if: ProcessInfo.processInfo.environment["FLAYER_RUN_SHADER_TEST"] == "1"
                   && ProcessInfo.processInfo.environment["FLAYER_EFFECT_CLIP"] != nil
                   && MPVBackend.defaultLibraryCandidates.contains { FileManager.default.fileExists(atPath: $0) }))
    func theControllersMpvPropertiesExist() async throws {
        let clip = URL(fileURLWithPath: try #require(ProcessInfo.processInfo.environment["FLAYER_EFFECT_CLIP"]))
        let backend = try MPVBackend(configuration: .init(audioEnabled: false, renderMode: .openGL))
        let renderer = backend.renderer
        let servicing = Task.detached {
            while !Task.isCancelled {
                if renderer.needsFrame() { _ = try? renderer.readFrame(width: 640, height: 360) }
                try? await Task.sleep(nanoseconds: 10_000_000)
            }
        }
        defer { servicing.cancel() }
        try await backend.load(url: clip, autoplay: true); try await backend.waitUntilReady()
        try await Task.sleep(nanoseconds: 2_500_000_000)
        var report: [String: String] = [:]
        for name in ["dwidth", "dheight", "container-fps", "video-bitrate", "frame-drop-count", "vo-delayed-frame-count", "video-margin-ratio-left",
                     "osd-dimensions/w", "osd-dimensions/h"] {
            report[name] = (try await backend.propertyDouble(name)).map { String($0) } ?? "nil"
        }
        report["seeking"] = (try await backend.propertyString("seeking")) ?? "nil"
        print("PICTURE-EFFECT-PROPERTIES " + report.sorted { $0.key < $1.key }.map { "\($0.key)=\($0.value)" }.joined(separator: " "))
        #expect(report["dwidth"] != "nil" && report["dheight"] != "nil" && report["container-fps"] != "nil")
        #expect(report["frame-drop-count"] != "nil" && report["vo-delayed-frame-count"] != "nil")
        #expect(report["seeking"] == "no" || report["seeking"] == "yes")
    }
}
