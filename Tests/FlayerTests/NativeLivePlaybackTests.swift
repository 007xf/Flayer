import Foundation
import AppKit
import Testing
@testable import Flayer

/// Opt-in network acceptance. Public room URLs are allowed in the environment;
/// resolved addresses, request headers and viewer text are never printed/saved.
@Suite("Native live decoded video acceptance", .serialized)
struct NativeLivePlaybackTests {
    @MainActor @Test(.enabled(if: ProcessInfo.processInfo.environment["FLAYER_NATIVE_LIVE_FRAME"] != nil))
    func publicWebpageToActualGPUFrame() async throws {
        let text = try #require(ProcessInfo.processInfo.environment["FLAYER_NATIVE_LIVE_FRAME"])
        let url = try #require(URL(string: text))
        let rounds = min(5, max(1, Int(ProcessInfo.processInfo.environment["FLAYER_NATIVE_LIVE_FRAME_ROUNDS"] ?? "3") ?? 3))
        let targetSeconds = Double(ProcessInfo.processInfo.environment["FLAYER_NATIVE_LIVE_FRAME_TARGET_SECONDS"] ?? "5") ?? 5
        _ = NSApplication.shared
        var timings: [Double] = []
        for round in 1...rounds {
            let backend = try MPVBackend(configuration: .init(audioEnabled: false, renderMode: .openGL))
            let view = MPVVideoView(backend: backend)
            let window = NSWindow(contentRect: NSRect(x: 100, y: 100, width: 640, height: 360),
                                  styleMask: [.titled,.closable], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.title = "Flayer 原生直播实帧验证"
            window.contentView = view; window.orderFront(nil)
            let start = ProcessInfo.processInfo.systemUptime
            do {
                let resolver = NativeLiveResolver(session: LiveHTTPSession(store: LiveSessionStore(), timeout: 10), selector: LiveStreamSelector(probeTimeout: Double(ProcessInfo.processInfo.environment["FLAYER_PROBE_SECONDS"] ?? "0.6") ?? 0.6))
                let resolution = try await resolver.resolve(url: url)
                let resolved = ProcessInfo.processInfo.systemUptime
                let stream = resolution.selected
                print("LIVE_RESOLVED platform=\(resolution.room.platform.id) room=\(resolution.room.roomID) candidates=\(resolution.candidates.count) variant=\(stream.variantID) transport=\(stream.transport.rawValue) isLive=\(resolution.room.isLive.map(String.init) ?? "unknown")")
                let startup = MPVLiveStartupPolicy()
                try await startup.configure(live: resolution.room.isLive == true, core: backend)
                try await backend.load(url: stream.url, headers: stream.headers)
                if let audio = stream.audioURL { try await backend.performCommand(["audio-add", audio.absoluteString, "select"]) }
                try await backend.waitUntilReady(timeout: targetSeconds > 5 ? 30 : 12)
                let ready = ProcessInfo.processInfo.systemUptime
                let deadline = Date().addingTimeInterval(targetSeconds > 5 ? 15 : 5)
                var actual: MPVSoftwareFrame?
                while Date() < deadline {
                    let snapshot = await backend.playbackSnapshot()
                    let frame = try backend.renderer.readFrame(width: 640, height: 360)
                    // Alpha/black clear pixels cannot count as decoded content.
                    var nonBlack = 0
                    for index in stride(from: 0, to: frame.rgba.count, by: 4) {
                        if frame.rgba[index] > 12 || frame.rgba[index+1] > 12 || frame.rgba[index+2] > 12 { nonBlack += 1 }
                    }
                    if snapshot.width > 0 && snapshot.height > 0 && nonBlack > 640 * 360 / 100 {
                        actual = frame; break
                    }
                    try await Task.sleep(nanoseconds: 20_000_000)
                }
                if actual == nil {
                    let snapshot = await backend.playbackSnapshot()
                    print("LIVE_FRAME_MISSING phase=\(snapshot.state.rawValue) size=\(snapshot.width)x\(snapshot.height) videoTracks=\(snapshot.tracks.filter { $0.kind == "video" }.count) audioTracks=\(snapshot.tracks.filter { $0.kind == "audio" }.count)")
                }
                let frame = try #require(actual, "The actual GPU image must contain decoded color pixels")
                let elapsed = ProcessInfo.processInfo.systemUptime - start
                let snapshot = await backend.playbackSnapshot()
                if ProcessInfo.processInfo.environment["FLAYER_EXPECT_AUDIO"] == "1" {
                    #expect(snapshot.tracks.contains { $0.kind == "audio" }, "Low latency may not silently discard live audio")
                }
                print("LIVE_TRACKS video=\(snapshot.tracks.filter { $0.kind == "video" }.count) audio=\(snapshot.tracks.filter { $0.kind == "audio" }.count)")
                timings.append(elapsed)
                let t = resolution.timing
                print("LIVE_FRAME platform=\(resolution.room.platform.id) room=\(resolution.room.roomID) round=\(round) roomAPI=\(String(format:"%.3f",t.roomSeconds)) streamAPI=\(String(format:"%.3f",t.streamSeconds)) probe=\(String(format:"%.3f",t.probeSeconds)) resolve=\(String(format:"%.3f",resolved-start)) load=\(String(format:"%.3f",ready-resolved)) frame=\(String(format:"%.3f",ProcessInfo.processInfo.systemUptime-ready)) total=\(String(format:"%.3f",elapsed)) pixels=\(snapshot.width)x\(snapshot.height) hwdec=\(snapshot.hardwareDecoder) renderer=\(snapshot.renderer)")
                if round == 1, let directory = ProcessInfo.processInfo.environment["FLAYER_NATIVE_LIVE_FRAME_ARTIFACTS"] {
                    let destination = URL(fileURLWithPath: directory, isDirectory: true)
                    try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: true)
                    try frame.writePNG(to: destination.appendingPathComponent("B2 \(resolution.room.platform.id)实际GPU画面.png"))
                }
                await backend.close(); window.close()
            } catch {
                await backend.close(); window.close()
                // Platform/decoder errors are already typed and redact their URL.
                throw error
            }
        }
        let median = timings.sorted()[timings.count / 2]
        print("LIVE_FRAME_MEDIAN rounds=\(rounds) seconds=\(String(format:"%.3f",median)) target=\(String(format:"%.3f",targetSeconds))")
        #expect(median <= targetSeconds, "Public webpage to actual frame median exceeds the explicit target (default handoff target: five seconds)")
    }
}
