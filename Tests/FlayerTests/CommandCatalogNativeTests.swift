import Foundation
import AppKit
import CryptoKit
import Testing
@testable import Flayer

/// Optional acceptance run: these calls reach the actual libmpv instance owned
/// by PlaybackCoordinator, then read the native property rather than a mock trace.
@Suite("Native catalog command acceptance", .serialized)
@MainActor
struct CommandCatalogNativeTests {
    @Test(.enabled(if: ProcessInfo.processInfo.environment["FLAYER_NATIVE_COMMAND_ACCEPTANCE"] == "1"))
    func fiftySeededMenuCommandsReachRealMPVProperties() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("Flayer-command-acceptance-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let movie = directory.appendingPathComponent("01 native.mkv")
        guard let ffmpeg = BackendToolLocator.executable("ffmpeg") else { throw MPVBackendError.unavailable("FFmpeg missing") }
        let generated = try await BackendProcess.run(executable: ffmpeg, arguments: ["-hide_banner", "-loglevel", "error", "-f", "lavfi", "-i", "testsrc2=duration=4:size=160x120:rate=10", "-c:v", "libx264", movie.path])
        #expect(generated.status == 0)
        _ = NSApplication.shared
        let c = PlaybackCoordinator(configuration: .init(softwareRendering: false, audioEnabled: false, persistHistory: false),
            playlist: PlaylistStore(fileURL: directory.appendingPathComponent("playlist.json")),
            library: MediaLibrary(databaseURL: directory.appendingPathComponent("library.sqlite")))
        let window = NSWindow(contentRect: .init(x: 120, y: 120, width: 640, height: 360), styleMask: [.titled], backing: .buffered, defer: false)
        window.title = "Flayer 50条原生命令验收"
        window.contentView = c.videoView; window.orderFront(nil)
        defer { window.orderOut(nil) }
        var evidence: [[String: Any]] = []
        let diagnostics = NativeCommandErrors()
        let listener = Task { for await event in c.events { if case .error(let error) = event { diagnostics.values.append(error.message) } } }
        defer { listener.cancel() }
        do {
            try await c.open(.init(source: .url(movie), autoplay: false, enginePreference: .mpv))
            let core = try #require(c.mpv)
            let catalog = try CommandCatalog()
            let eligible: Set<String> = ["resetRate", "increaseRate", "decreaseRate", "setRate", "volumeUp", "volumeDown", "mute", "subtitleDelayPlus", "subtitleDelayMinus", "subtitleDelayReset", "audioDelayPlus", "audioDelayMinus", "audioDelayReset", "rotation", "rotateCycle", "videoDelta", "zoomIn", "zoomOut", "zoomReset", "zoom", "aspect", "aspectCycle", "deinterlace", "debandToggle", "subtitleLarger", "subtitleSmaller", "subtitleUp", "subtitleDown", "subtitlePositionReset", "preservePitch"]
            let candidates = catalog.records.filter { $0.action.map { eligible.contains($0.name) } == true }
                .sorted { seededHash($0.id) < seededHash($1.id) }
            #expect(candidates.count >= 50)
            for (index, record) in candidates.prefix(50).enumerated() {
                let action = try #require(record.action), number = action.number ?? 0
                var baseline = FlayerVideoAdjustments()
                baseline.brightness = 12; baseline.contrast = 13; baseline.saturation = 14; baseline.hue = 15
                baseline.gamma = Double(index + 1) / 100
                baseline.rotationDegrees = 90; baseline.zoom = 1.25; baseline.aspectRatio = 1.6
                if action.name == "rotation" && number == 90 { baseline.rotationDegrees = 0 }
                if action.name == "aspect" && number == 1.6 { baseline.aspectRatio = 1.4 }
                if action.name == "deinterlace" && number == 0 { baseline.deinterlace = true }
                c.setVideoAdjustments(baseline)
                let baselineRate = action.name == "setRate" && number == 1.25 ? 1.1 : 1.25
                c.setRate(baselineRate); c.setVolume(0.73); c.setMuted(false)
                c.setSubtitleDelay(0.75); c.setAudioDelay(-0.25)
                var style = FlayerSubtitleStyle(); style.fontSize = 36; style.bottomMarginPercent = 8
                c.setSubtitleStyle(style)
                var audio = FlayerAudioSettings(); audio.preservePitch = action.name == "preservePitch" && number == 0
                c.setAudioSettings(audio)
                do {
                    try await wait { c.currentVideoAdjustments == baseline && c.currentAudioSettings == audio && c.model.subtitleStyle == style && abs(c.model.volume - 0.73) < 0.001 && abs(c.model.rate - baselineRate) < 0.001 && c.model.subtitleDelay == 0.75 && c.model.audioDelay == -0.25 }
                } catch {
                    print("Native baseline state: video=\(c.currentVideoAdjustments == baseline) audio=\(c.currentAudioSettings == audio) style=\(c.model.subtitleStyle == style) volume=\(c.model.volume) rate=\(c.model.rate) subDelay=\(c.model.subtitleDelay) audioDelay=\(c.model.audioDelay) errors=\(diagnostics.values)")
                    throw error
                }
                let target: (String, Double)
                switch action.name {
                case "resetRate": target = ("speed", 1)
                case "increaseRate": target = ("speed", 1.35)
                case "decreaseRate": target = ("speed", 1.15)
                case "setRate": target = ("speed", number)
                case "volumeUp": target = ("volume", 78)
                case "volumeDown": target = ("volume", 68)
                case "mute": target = ("mute", 1)
                case "subtitleDelayPlus": target = ("sub-delay", 1.25)
                case "subtitleDelayMinus": target = ("sub-delay", 0.25)
                case "subtitleDelayReset": target = ("sub-delay", 0)
                case "audioDelayPlus": target = ("audio-delay", -0.2)
                case "audioDelayMinus": target = ("audio-delay", -0.3)
                case "audioDelayReset": target = ("audio-delay", 0)
                case "rotation": target = ("video-rotate", number)
                case "rotateCycle": target = ("video-rotate", 180)
                case "videoDelta":
                    let property = try #require(action.parameter)
                    let value = ["brightness": 12.0, "contrast": 13.0, "saturation": 14.0, "hue": 15.0][property]!
                    target = (property, value + number)
                case "zoomIn": target = ("video-zoom", log2(1.35))
                case "zoomOut": target = ("video-zoom", log2(1.15))
                case "zoomReset": target = ("video-zoom", 0)
                case "zoom": target = ("video-zoom", log2(number))
                case "aspect": target = ("video-aspect-override", action.number ?? -1)
                case "aspectCycle": target = ("video-aspect-override", 1.85)
                case "deinterlace": target = ("deinterlace", number == 0 ? 0 : 1)
                case "debandToggle": target = ("deband", 1)
                case "subtitleLarger": target = ("sub-font-size", 38 * 2 / 3)
                case "subtitleSmaller": target = ("sub-font-size", 34 * 2 / 3)
                case "subtitleUp": target = ("sub-margin-y", (9 * 7.2).rounded())
                case "subtitleDown": target = ("sub-margin-y", (7 * 7.2).rounded())
                case "subtitlePositionReset": target = ("sub-margin-y", (6 * 7.2).rounded())
                case "preservePitch": target = ("audio-pitch-correction", number)
                default: throw MPVBackendError.invalidInput("Unexpected acceptance action")
                }
                let id = FlayerCommandID(rawValue: record.id)
                #expect(c.state(of: id).isEnabled, "Command should be enabled: \(record.id)")
                c.perform(id)
                let booleans: Set<String> = ["mute", "deinterlace", "deband", "audio-pitch-correction"]
                var actual: Double?
                for _ in 0..<200 {
                    if booleans.contains(target.0) { actual = try await core.propertyFlag(target.0).map { $0 ? 1 : 0 } }
                    else { actual = try await core.propertyDouble(target.0) }
                    if let actual, abs(actual - target.1) < 0.001 { break }
                    try await Task.sleep(nanoseconds: 10_000_000)
                }
                let passed = actual.map { abs($0 - target.1) < 0.001 } ?? false
                evidence.append(["id": record.id, "title": record.titleZH, "action": action.name, "nativeProperty": target.0, "expected": target.1, "actual": actual.map { $0 as Any } ?? NSNull(), "passed": passed])
                #expect(passed, "Native property mismatch: \(record.id), \(target.0), expected \(target.1), actual \(String(describing: actual))")
            }
            #expect(evidence.count == 50)
            if let path = ProcessInfo.processInfo.environment["FLAYER_NATIVE_COMMAND_RESULT"] {
                let summary: [String: Any] = ["date": "2026-10-28", "seed": "Flayer-B6-native-20261028", "sample": "generated 160x120 H264 MKV, paused, real libmpv through PlaybackCoordinator", "renderer": "production OpenGL with actual NSWindow", "count": evidence.count, "passed": evidence.allSatisfy { $0["passed"] as? Bool == true }, "commands": evidence]
                try JSONSerialization.data(withJSONObject: summary, options: [.prettyPrinted, .sortedKeys]).write(to: URL(fileURLWithPath: path), options: .atomic)
            }
            await c.shutdown()
        } catch { await c.shutdown(); throw error }
    }
    private func seededHash(_ string: String) -> UInt64 {
        SHA256.hash(data: Data(("Flayer-B6-native-20261028" + string).utf8)).prefix(8).reduce(UInt64(0)) { ($0 << 8) | UInt64($1) }
    }
    private func wait(_ predicate: () -> Bool) async throws {
        for _ in 0..<200 { if predicate() { return }; try await Task.sleep(nanoseconds: 10_000_000) }
        throw MPVBackendError.timedOut
    }
}

@MainActor private final class NativeCommandErrors { var values: [String] = [] }
