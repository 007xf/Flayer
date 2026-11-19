import AppKit
import Testing
@testable import Flayer

@Suite("Advanced native media processing", .serialized)
@MainActor struct PlaybackAdvancedMediaTests {
    @Test(.enabled(if: ProcessInfo.processInfo.environment["FLAYER_RUN_ADVANCED_GPU"] == "1"))
    func cropScalePanColorAndAutomaticDeinterlaceReachActualGPU() async throws {
        _ = NSApplication.shared
        let folder = try directory(); defer { try? FileManager.default.removeItem(at: folder) }
        let movie = folder.appendingPathComponent("01 视频.mp4")
        let ffmpeg = try #require(BackendToolLocator.executable("ffmpeg"))
        #expect(try await BackendProcess.run(executable: ffmpeg, arguments: ["-hide_banner", "-loglevel", "error", "-f", "lavfi", "-i", "testsrc2=s=320x240:r=25:d=3", "-c:v", "libx264", movie.path]).status == 0)
        let library = MediaLibrary(databaseURL: folder.appendingPathComponent("library.sqlite"))
        let c = PlaybackCoordinator(configuration: .init(softwareRendering: false, audioEnabled: false, persistHistory: false), playlist: PlaylistStore(fileURL: folder.appendingPathComponent("playlist.json")), library: library)
        do {
            try await c.open(.init(source: .files([movie]), autoplay: false))
            let core = try #require(c.mpv)
            let first = try await frame(core)
            var geometry = AdvancedVideoGeometry()
            geometry.crop = .init(x: 40, y: 30, width: 240, height: 180); geometry.scaleX = 1.3; geometry.scaleY = 1.1; geometry.panX = 0.1; geometry.panY = -0.1
            try await c.advancedMedia.applyGeometry(geometry)
            try await Task.sleep(nanoseconds: 100_000_000)
            let second = try await frame(core)
            let differences = zip(first.rgba, second.rgba).filter { abs(Int($0) - Int($1)) > 10 }.count
            #expect(differences > first.rgba.count / 10)
            let state = try await c.advancedMedia.readNativeState()
            #expect(matches(state.geometry, geometry))
            c.perform(.init(rawValue: "flayer.menu.101_0_11_7_1"))
            for _ in 0..<100 { if try await core.propertyString("deinterlace") == "auto" { break }; try await Task.sleep(nanoseconds: 10_000_000) }
            #expect(try await core.propertyString("deinterlace") == "auto")
            var baseVideo = c.currentVideoAdjustments; baseVideo.brightness = 1
            c.setVideoAdjustments(baseVideo)
            for _ in 0..<100 { if c.currentVideoAdjustments.brightness == 1 { break }; try await Task.sleep(nanoseconds: 10_000_000) }
            #expect(try await core.propertyString("deinterlace") == "auto")
            let displaySnapshot = folder.appendingPathComponent("03 显示效果.png")
            _ = try await c.captureService.snapshot(.init(destination: displaySnapshot, renderedDisplay: true))
            #expect(NSImage(contentsOf: displaySnapshot) != nil)
            let profile = folder.appendingPathComponent("02 sRGB.icc")
            let bytes = try #require(CGColorSpace(name: CGColorSpace.sRGB)?.copyICCData())
            try (bytes as Data).write(to: profile)
            var color = AdvancedColorSettings(); color.iccProfile = profile; color.toneMapping = .reinhard; color.targetPrimaries = .bt709; color.targetTransfer = .srgb; color.targetPeakNits = 100
            try await c.advancedMedia.applyColor(color)
            let colorState = try await c.advancedMedia.readNativeState()
            #expect(colorState.iccProfileConfigured && colorState.toneMapping == "reinhard")
            var interpolation = AdvancedInterpolationSettings(); interpolation.enabled = true; interpolation.scaler = .linear; interpolation.displayFPSOverride = 60
            try await c.advancedMedia.applyInterpolation(interpolation)
            #expect(try await core.propertyString("video-sync") == "display-resample")
            #expect(try await core.propertyFlag("interpolation") == true)
            try await c.open(.init(source: .files([movie]), autoplay: false))
            #expect(matches(try await c.advancedMedia.readNativeState().geometry, geometry))
            #expect(try await core.propertyString("deinterlace") == "auto")
            var invalid = geometry; invalid.crop = .init(x: Int.max, y: 0, width: 100, height: 100)
            await #expect(throws: FlayerError.self) { try await c.advancedMedia.applyGeometry(invalid) }
            #expect(matches(try await c.advancedMedia.readNativeState().geometry, geometry))
            color.computeHDRPeak = true
            await #expect(throws: FlayerError.self) { try await c.advancedMedia.applyColor(color) }
            await c.shutdown(); library.close()
        } catch { await c.shutdown(); library.close(); throw error }
    }

    @Test func channelSwapAndResamplingChangeActualNativePCM() async throws {
        let folder = try directory(); defer { try? FileManager.default.removeItem(at: folder) }
        let ffmpeg = try #require(BackendToolLocator.executable("ffmpeg")), probe = try #require(BackendToolLocator.executable("ffprobe"))
        let input = folder.appendingPathComponent("01 输入.wav"), output = folder.appendingPathComponent("02 输出.wav")
        #expect(try await BackendProcess.run(executable: ffmpeg, arguments: ["-hide_banner", "-loglevel", "error", "-f", "lavfi", "-i", "aevalsrc=0.1*sin(2*PI*440*t)|0.2*sin(2*PI*880*t):s=48000:d=1", "-c:a", "pcm_s16le", input.path]).status == 0)
        let core = try MPVBackend(configuration: .init(audioEnabled: false))
        do {
            try await core.setProperty("options/ao", string: "pcm")
            try await core.setProperty("ao-pcm-file", string: output.path)
            try await core.setProperty("ao-pcm-waveheader", flag: true)
            #expect(try await core.propertyString("options/ao")?.contains("pcm") == true)
            var settings = AdvancedAudioProcessingSettings(); settings.channels = .swapStereo; settings.sampleRate = 24000
            let filters = try PlaybackAdvancedMedia.audioFilters(settings, base: .init())
            try await core.setProperty("af", string: filters)
            try await core.setProperty("audio-samplerate", string: "24000")
            try await core.setProperty("audio-channels", string: "stereo")
            try await core.load(url: input, autoplay: true); try await core.waitUntilReady()
            for _ in 0..<250 { if await core.playbackSnapshot().state == .ended { break }; try await Task.sleep(nanoseconds: 10_000_000) }
            #expect(await core.playbackSnapshot().state == .ended)
            await core.close()
            let result = try await BackendProcess.run(executable: probe, arguments: ["-v", "error", "-show_entries", "stream=sample_rate,channels", "-of", "json", output.path])
            let json = try #require(try JSONSerialization.jsonObject(with: result.stdout) as? [String: Any])
            let stream = try #require((json["streams"] as? [[String: Any]])?.first)
            #expect(stream["sample_rate"] as? String == "24000" && stream["channels"] as? Int == 2)
            let pcm = try await BackendProcess.run(executable: ffmpeg, arguments: ["-v", "error", "-i", output.path, "-ss", "0.2", "-t", "0.6", "-f", "f32le", "-"])
            let samples = pcm.stdout.withUnsafeBytes { Array($0.bindMemory(to: Float.self)) }
            #expect(samples.count > 20000)
            var sums = [0.0, 0.0]
            for (index, sample) in samples.enumerated() { sums[index % 2] += Double(sample * sample) }
            let rms = sums.map { sqrt($0 / Double(samples.count / 2)) }
            #expect((0.135...0.148).contains(rms[0]) && (0.067...0.075).contains(rms[1]))
        } catch { await core.close(); throw error }
    }
    private func matches(_ a: AdvancedVideoGeometry, _ b: AdvancedVideoGeometry) -> Bool {
        a.crop == b.crop && zip([a.scaleX,a.scaleY,a.panX,a.panY], [b.scaleX,b.scaleY,b.panX,b.panY]).allSatisfy { abs($0-$1) < 0.00001 }
    }
    private func frame(_ core: MPVBackend) async throws -> MPVSoftwareFrame {
        for _ in 0..<100 {
            let frame = try core.renderer.readFrame(width: 320, height: 240)
            if frame.rgba.contains(where: { $0 > 30 && $0 < 200 }) { return frame }
            try await Task.sleep(nanoseconds: 20_000_000)
        }; throw MPVBackendError.timedOut
    }
    private func directory() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("Flayer-advanced-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true); return url
    }
}
