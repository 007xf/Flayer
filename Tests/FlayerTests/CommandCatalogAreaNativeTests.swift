import Foundation
import AppKit
import Testing
@testable import Flayer

/// Gated acceptance for the video / subtitle / audio command areas: each command runs
/// through the real CommandCatalogRuntime and the result is read back from libmpv.
@Suite("Native area command acceptance", .serialized)
@MainActor
struct CommandCatalogAreaNativeTests {
    private static let enabled = ProcessInfo.processInfo.environment["FLAYER_NATIVE_COMMAND_ACCEPTANCE"] == "1"

    @Test(.enabled(if: enabled))
    func areaCommandsReachNativeProperties() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("Flayer-area-acceptance-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let suite = "flayer.area.acceptance." + UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let subtitle = directory.appendingPathComponent("cue.srt")
        try "1\n00:00:00,000 --> 00:00:09,000\n验收字幕 Acceptance\n".write(to: subtitle, atomically: true, encoding: .utf8)
        let movie = directory.appendingPathComponent("area native.mkv")
        guard let ffmpeg = BackendToolLocator.executable("ffmpeg") else { throw MPVBackendError.unavailable("FFmpeg missing") }
        let generated = try await BackendProcess.run(executable: ffmpeg, arguments: [
            "-hide_banner", "-loglevel", "error", "-f", "lavfi", "-i", "testsrc2=duration=8:size=320x180:rate=10",
            "-f", "lavfi", "-i", "sine=frequency=330:duration=8", "-i", subtitle.path,
            "-map", "0", "-map", "1", "-map", "2", "-c:v", "libx264", "-c:a", "aac", "-c:s", "srt", movie.path])
        #expect(generated.status == 0)
        _ = NSApplication.shared
        let c = PlaybackCoordinator(configuration: .init(softwareRendering: false, audioEnabled: true, persistHistory: false),
            playlist: PlaylistStore(fileURL: directory.appendingPathComponent("playlist.json")),
            library: MediaLibrary(databaseURL: directory.appendingPathComponent("library.sqlite")))
        let runtime = try #require(c.commandRuntime)
        runtime.videoService = FlayerVideoCommandService(coordinator: c, defaults: defaults)
        runtime.mediaService = FlayerMediaCommandService(coordinator: c, defaults: defaults)
        let window = NSWindow(contentRect: .init(x: 140, y: 140, width: 640, height: 360), styleMask: [.titled], backing: .buffered, defer: false)
        window.title = "Flayer 区域命令原生验收"
        window.contentView = c.videoView; window.orderFront(nil)
        defer { window.orderOut(nil) }
        var errors: [String] = []
        let listener = Task { for await event in c.events { if case .error(let error) = event { errors.append(error.message) } } }
        defer { listener.cancel() }

        try await c.open(.init(source: .url(movie), autoplay: false, enginePreference: .mpv))
        let core = try #require(c.mpv)
        try await waitAsync { c.model.selectedTracks[.subtitle] != nil }

        func run(_ key: String) { runtime.perform(FlayerCommandID(rawValue: "flayer.menu." + key)) }
        func property(_ name: String) async -> String { (try? await core.propertyString(name)) ?? "" }
        func number(_ name: String) async -> Double { (try? await core.propertyDouble(name)) ?? .nan }
        func expectProperty(_ key: String, _ name: String, file: String = #fileID, line: Int = #line, _ check: @escaping (String) -> Bool) async throws {
            run(key)
            do { try await waitAsync { check(await property(name)) } }
            catch { Issue.record("\(key) → \(name) = \(await property(name)); errors: \(errors)"); throw error }
        }

        // 3D: always + Dubois red/cyan, then shift the right image (labelled sub-graph).
        try await expectProperty("101_0_11_3_12_9", "vf") { _ in true }
        try await expectProperty("101_0_11_3_1", "vf") { $0.contains("stereo3d=sbs2l:arcd") }
        try await expectProperty("101_0_11_3_19", "vf") { $0.contains("hstack") && $0.contains("stereo3d") }
        // Half side-by-side output with per-eye burned-in subtitles. Burn-in needs the lavfi
        // `subtitles` filter (FFmpeg with libass); without it the command reports that instead
        // of composing a graph that cannot be built, and subtitles stay visible normally.
        try await expectProperty("101_0_11_3_12_0", "vf") { !$0.contains("stereo3d=sbs2l:arcd") }
        if MPVBackend.lavfiFilterAvailable("subtitles") != false {
            try await expectProperty("101_0_11_3_13_1", "vf") { $0.contains("subtitles=") }
            #expect(await property("sub-visibility") == "no")
        } else {
            run("101_0_11_3_13_1")
            try await waitAsync { errors.contains { $0.contains("libass") } }
            errors.removeAll { $0.contains("libass") }
            #expect(!(await property("vf")).contains("subtitles="))
            #expect(await property("sub-visibility") == "yes")
        }
        try await expectProperty("101_0_11_3_13_0", "vf") { !$0.contains("subtitles=") }
        try await expectProperty("101_0_11_3_0", "vf") { !$0.contains("stereo3d") }
        #expect(await property("sub-visibility") == "yes")
        // Image processing and gate.
        try await expectProperty("101_0_11_10_3", "vf") { $0.contains("gblur") }
        try await expectProperty("101_0_11_10_7", "vf") { $0.contains("deblock") }
        try await expectProperty("101_0_11_4_3", "vf") { !$0.contains("gblur") }
        try await expectProperty("101_0_11_4_1", "vf") { $0.contains("gblur") }
        // Resize, margins, aspect, geometry.
        try await expectProperty("101_0_11_6_3", "vf") { $0.contains("scale=w=1920") }
        try await expectProperty("101_0_11_6_0", "vf") { !$0.contains("scale=w=1920") }
        try await expectProperty("101_0_11_9_3", "video-margin-ratio-bottom") { abs((Double($0) ?? 0) - 0.1) < 0.001 }
        try await expectProperty("101_0_17_17", "video-margin-ratio-top") { abs((Double($0) ?? 0) - 0.01) < 0.001 }
        try await expectProperty("101_0_18_2", "keepaspect") { $0 == "no" }
        try await expectProperty("101_0_18_1", "keepaspect") { $0 == "yes" }
        try await expectProperty("101_0_18_19_1", "monitoraspect") { (Double($0) ?? 0) > 1.33 && (Double($0) ?? 0) < 1.34 }
        try await expectProperty("101_0_11_8_5", "video-aspect-override") { abs((Double($0) ?? 0) - 2.35) < 0.01 }
        try await expectProperty("101_0_11_8_6", "video-crop") { $0.hasPrefix("240x180+40+0") }
        try await expectProperty("101_0_11_8_0", "video-crop") { $0.isEmpty || $0 == "0x0" || $0 == "no" }
        try await expectProperty("101_0_17_5", "video-scale-x") { abs((Double($0) ?? 0) - 1.01) < 0.0001 }
        // Subtitles.
        try await expectProperty("101_0_10_9_0", "sub-bold") { $0 == "yes" }
        try await expectProperty("101_0_10_20", "sub-border-style") { $0 == "opaque-box" }
        try await expectProperty("101_0_10_10_10", "sub-speed") { abs((Double($0) ?? 0) - 0.4) < 0.001 }
        try await expectProperty("101_0_10_17", "sub-use-margins") { $0 == "no" }
        try await expectProperty("101_0_10_19", "sub-ass-override") { $0 == "strip" }
        try await expectProperty("101_0_10_9_5", "sub-justify") { $0 == "left" }
        // Audio.
        try await expectProperty("101_0_12_18_1", "af") { $0.contains("crystalizer") }
        try await expectProperty("101_0_12_18_2", "af") { $0.contains("afftdn") }
        try await expectProperty("101_0_12_21", "af") { !$0.contains("crystalizer") }
        try await expectProperty("101_0_12_21", "af") { $0.contains("crystalizer") }
        try await expectProperty("101_0_12_8_9", "volume-gain") { abs((Double($0) ?? 0) - 1) < 0.001 }
        try await expectProperty("101_0_12_8_8", "audio-normalize-downmix") { $0 == "yes" }
        // System area: keyframe seeking and seamless preloading.
        runtime.systemService = FlayerSystemCommandService(coordinator: c, defaults: defaults)
        try await expectProperty("101_0_9_6_22", "hr-seek") { $0 == "no" }
        try await expectProperty("101_0_9_6_22", "hr-seek") { $0 == "default" }
        try await expectProperty("101_0_9_12_1", "prefetch-playlist") { $0 == "yes" }
        try await expectProperty("101_0_9_12_0", "prefetch-playlist") { $0 == "no" }
        // A source snapshot works with zero-copy VideoToolbox frames (GPU read-back fallback).
        let shot = directory.appendingPathComponent("shot.png")
        let saved = try await c.captureService.snapshot(.init(destination: shot))
        #expect(FileManager.default.fileExists(atPath: saved.path))
        _ = await number("volume-gain")
        #expect(errors.isEmpty, "native errors: \(errors)")
    }

    private func waitAsync(_ predicate: () async -> Bool) async throws {
        for _ in 0..<300 { if await predicate() { return }; try await Task.sleep(nanoseconds: 10_000_000) }
        throw MPVBackendError.timedOut
    }
}
