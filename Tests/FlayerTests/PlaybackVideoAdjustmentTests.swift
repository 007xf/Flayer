import AppKit
import Foundation
import Testing
@testable import Flayer

@Suite("Flayer native video adjustment output", .serialized)
struct PlaybackVideoAdjustmentTests {
    @MainActor @Test(.enabled(if: ProcessInfo.processInfo.environment["FLAYER_RUN_ADJUSTMENT_TEST"] == "1"))
    func actualGPUFramesReflectEveryAdjustment() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("FlayerVideo-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let media = root.appendingPathComponent("01 synthetic.mkv")
        let ffmpeg = try #require(BackendToolLocator.executable("ffmpeg"))
        let generated = try await BackendProcess.run(executable: ffmpeg, arguments: ["-v","error","-f","lavfi","-i","testsrc2=s=320x180:r=24:d=4","-c:v","libx264",media.path])
        #expect(generated.status == 0)
        let controller = PlaybackCoordinator(configuration: .init(audioEnabled: false, persistHistory: false),
            playlist: PlaylistStore(fileURL: root.appendingPathComponent("playlist.json")),
            library: MediaLibrary(databaseURL: root.appendingPathComponent("library.sqlite")))
        let window = NSWindow(contentRect: .init(x: 0,y: 0,width: 640,height: 360), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false; window.contentView = controller.videoView; window.orderFront(nil)
        do {
            try await controller.open(.init(source: .url(media), autoplay: false, startTime: 1, enginePreference: .mpv))
            let core = try #require(controller.mpv)
            let output = ProcessInfo.processInfo.environment["FLAYER_MPV_ARTIFACT_DIR"].map { URL(fileURLWithPath: $0) }
            if let output { try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true) }
            var report: [[String: Any]] = []
            let adjustments: [(String, (inout FlayerVideoAdjustments) -> Void, Bool)] = [
                ("brightness", { $0.brightness = 25 }, true), ("contrast", { $0.contrast = 30 }, true),
                ("saturation", { $0.saturation = -100 }, true), ("hue", { $0.hue = 40 }, true),
                ("gamma", { $0.gamma = 30 }, true), ("sharpen", { $0.sharpen = 70 }, true),
                ("denoise", { $0.denoise = 70 }, false), ("deband", { $0.deband = true }, false),
                ("deinterlace", { $0.deinterlace = true }, false), ("rotate", { $0.rotationDegrees = 90 }, true),
                ("flipHorizontal", { $0.flipHorizontal = true }, true), ("flipVertical", { $0.flipVertical = true }, true),
                ("aspect", { $0.aspectRatio = 4.0/3 }, true), ("zoom", { $0.zoom = 1.25 }, true)
            ]
            for (name, change, mustChange) in adjustments {
                controller.setVideoAdjustments(.init())
                try await wait { controller.currentVideoAdjustments == FlayerVideoAdjustments() }
                try await core.seek(to: 1)
                let before = try await settledFrame(core)
                var settings = FlayerVideoAdjustments(); change(&settings)
                controller.setVideoAdjustments(settings)
                try await wait { controller.currentVideoAdjustments == settings }
                try await core.seek(to: 1)
                let after = try await settledFrame(core)
                let changed = zip(before.rgba, after.rgba).filter { abs(Int($0) - Int($1)) > 3 }.count
                if mustChange { #expect(changed > 100, "The \(name) setting must change actual rendered pixels") }
                if let output {
                    try before.writePNG(to: output.appendingPathComponent("B5 \(name) before.png"))
                    try after.writePNG(to: output.appendingPathComponent("B5 \(name) after.png"))
                }
                report.append(["setting": name, "changedBytes": changed, "expectedVisibleChange": mustChange,
                    "vf": (try? await core.propertyString("vf")) ?? "", "hwdec": (await core.playbackSnapshot()).hardwareDecoder,
                    "note": mustChange ? (changed > 100 ? "actual GPU output changed" : "FAILED: no visible change") : "content-dependent: progressive/clean source need not change"])
            }
            if let output { try JSONSerialization.data(withJSONObject: report, options: [.prettyPrinted,.sortedKeys]).write(to: output.appendingPathComponent("B5 原生画面调节记录.json")) }
            window.close(); await controller.shutdown()
        } catch { window.close(); await controller.shutdown(); throw error }
    }
    private func settledFrame(_ core: MPVBackend) async throws -> MPVSoftwareFrame {
        var frame = try core.renderer.readFrame(width: 640,height: 360)
        for _ in 0..<4 { try await Task.sleep(nanoseconds: 25_000_000); frame = try core.renderer.readFrame(width: 640,height: 360) }
        return frame
    }
    @MainActor private func wait(_ predicate: () -> Bool) async throws {
        for _ in 0..<100 { if predicate() { return }; try await Task.sleep(nanoseconds: 20_000_000) }
        throw MPVBackendError.timedOut
    }
}
