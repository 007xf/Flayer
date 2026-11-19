import AppKit
import Darwin
import Foundation
import Testing
@testable import Flayer

/// Only the mpv media connection uses a loopback proxy. Room resolution keeps
/// its ordinary URLSession. This opt-in test never changes the machine's network.
@Suite("Live media-only outage acceptance", .serialized)
struct LiveReconnectAcceptanceTests {
    @MainActor @Test(.enabled(if: ProcessInfo.processInfo.environment["FLAYER_MEDIA_OUTAGE_ACCEPTANCE"] == "1"),
                     .timeLimit(.minutes(2)))
    func mediaRecoversAfterTenSecondLocalOutage() async throws {
        _ = NSApplication.shared
        let publicURL = try LiveURLPolicy.validatedURL(ProcessInfo.processInfo.environment["FLAYER_MEDIA_OUTAGE_ROOM"] ?? "https://live.bilibili.com/6")
        let platformMatch = try #require(LiveSiteRegistry.standard.detect(publicURL))
        #expect(["bilibili", "douyu", "huya", "douyin"].contains(platformMatch.platform.id))
        var publicRoom = platformMatch.roomID ?? publicURL.lastPathComponent
        let started = ProcessInfo.processInfo.systemUptime
        let deadline = started + 95
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("FlayerMediaOutage-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: directory) }
        let proxy = PrivateMediaOutageProxy(directory: directory)
        let controller = PlaybackCoordinator(
            configuration: .init(softwareRendering: true, audioEnabled: false, persistHistory: false),
            playlist: PlaylistStore(fileURL: directory.appendingPathComponent("04 playlist.json")),
            library: MediaLibrary(databaseURL: directory.appendingPathComponent("05 library.sqlite")))
        let observations = ReconnectObservations(started: started)
        let stream = controller.events
        let eventTask = Task { @MainActor in
            for await event in stream {
                if case .liveReconnecting(let attempt) = event {
                    observations.events.append(["elapsed": ProcessInfo.processInfo.systemUptime - started,
                                                "event": "liveReconnecting", "attempt": attempt])
                }
            }
        }
        var stage = "proxy-start"
        var failure: String?
        var recovered = false
        var recoveryKind = "none"
        var initialNativeGeneration: UInt64 = 0
        var finalNativeGeneration: UInt64 = 0
        var liveGeneration: UInt64 = 0
        var mediaProxyAppliedAfterLiveOpen = false
        // 《72》: playback must resume within five seconds of the network coming back.
        var restoredAt: TimeInterval?
        var restoreToPlayingSeconds: Double?
        do {
            try proxy.start()
            try await wait(until: min(deadline, ProcessInfo.processInfo.systemUptime + 4)) {
                (try? proxy.state().phase) == "ready"
            }
            let ready = try proxy.state()
            guard ready.pid == proxy.processIdentifier, ready.proxyPort > 0 else { throw ReconnectProbeFailure.proxyState }
            let address = "http://127.0.0.1:\(ready.proxyPort)"
            controller.configuration.httpProxy = address
            stage = "local-paused-warmup"
            let ffmpeg = try #require(BackendToolLocator.executable("ffmpeg"))
            let local = directory.appendingPathComponent("06 local.mp4")
            let generated = try await BackendProcess.run(executable: ffmpeg, arguments: [
                "-hide_banner", "-loglevel", "error", "-nostdin", "-f", "lavfi", "-i",
                "color=c=blue:s=96x64:r=5:d=1", "-c:v", "libx264", local.path
            ], timeout: 6, outputLimit: 128 * 1024, discardStdout: true)
            guard generated.status == 0 else { throw ReconnectProbeFailure.fixture }
            try await open(controller, request: .init(source: .files([local]), autoplay: false, enginePreference: .mpv),
                           until: min(deadline, ProcessInfo.processInfo.systemUptime + 10))
            let core = try #require(controller.mpv)
            guard controller.model.phase == .paused else { throw ReconnectProbeFailure.warmup }
            stage = "public-room-open"
            try await open(controller, request: .init(source: .url(publicURL),
                                                       livePolicy: .dataSaver, enginePreference: .mpv),
                           until: min(deadline, ProcessInfo.processInfo.systemUptime + 35))
            // Check the production open path, rather than setting the native
            // option manually before open (which could overwrite it again).
            mediaProxyAppliedAfterLiveOpen = try await core.propertyString("http-proxy") == address
            guard mediaProxyAppliedAfterLiveOpen else { throw ReconnectProbeFailure.proxyNotApplied }
            liveGeneration = controller.generation
            publicRoom = controller.model.live?.roomID ?? publicRoom
            initialNativeGeneration = (await core.playbackSnapshot()).generation
            // Actual decoded video is checked in memory; no stream address,
            // subtitles, screenshot or media bytes are written to evidence.
            // A playing native state can precede the first render update. Keep
            // frame readiness inside the original eight-second media deadline.
            let mediaReadyDeadline = min(deadline, ProcessInfo.processInfo.systemUptime + 8)
            var firstFrame: MPVSoftwareFrame?
            while firstFrame == nil {
                try ensureDeadline(mediaReadyDeadline)
                let state = try proxy.state()
                if controller.model.phase == .playing, controller.model.live != nil,
                   state.connectedTunnels > 0, state.activeConnections > 0 {
                    firstFrame = try await core.softwareFrame()
                }
                if firstFrame == nil { try await Task.sleep(nanoseconds: 100_000_000) }
            }
            guard firstFrame != nil else { throw ReconnectProbeFailure.noFrame }
            await observations.sample(controller, core: core, proxy: proxy, stage: "before-outage")
            let before = try proxy.state()
            stage = "ten-second-outage"
            try proxy.command(id: 1, command: "outage", seconds: 10)
            try await wait(until: min(deadline, ProcessInfo.processInfo.systemUptime + 3)) {
                (try? proxy.state().outagesStarted) == 1
            }
            guard (try proxy.state()).closedForOutage > 0 else { throw ReconnectProbeFailure.noConnectionCut }
            var lastOutageSample = 0.0
            while (try proxy.state()).outagesCompleted == 0 {
                try ensureDeadline(deadline)
                if ProcessInfo.processInfo.systemUptime - lastOutageSample >= 1 {
                    await observations.sample(controller, core: core, proxy: proxy, stage: "outage")
                    lastOutageSample = ProcessInfo.processInfo.systemUptime
                }
                try await Task.sleep(nanoseconds: 100_000_000)
            }
            // The proxy publishes every 100 ms, so this lags the actual restore by at most that.
            restoredAt = ProcessInfo.processInfo.systemUptime
            let revisionAtRestore = core.renderer.frameRevision()
            let restored = try proxy.state()
            guard restored.lastOutageSeconds >= 9.9 else { throw ReconnectProbeFailure.shortOutage }

            stage = "media-recovery"
            let recoveryDeadline = min(deadline, ProcessInfo.processInfo.systemUptime + 40)
            var anchor: (position: Double, revision: Int64, nativeGeneration: UInt64)?
            var lastRecoverySample = 0.0
            while ProcessInfo.processInfo.systemUptime < recoveryDeadline {
                try Task.checkCancellation()
                let native = await core.playbackSnapshot()
                let state = try proxy.state()
                if ProcessInfo.processInfo.systemUptime - lastRecoverySample >= 0.5 {
                    await observations.sample(controller, core: core, proxy: proxy, stage: "recovery")
                    lastRecoverySample = ProcessInfo.processInfo.systemUptime
                }
                if restoreToPlayingSeconds == nil, let restoredAt, controller.model.phase == .playing,
                   state.successfulAfterRestore > 0, core.renderer.frameRevision() > revisionAtRestore,
                   (try await core.softwareFrame()) != nil {
                    restoreToPlayingSeconds = ProcessInfo.processInfo.systemUptime - restoredAt
                }
                if controller.model.phase == .playing, state.successfulAfterRestore > 0,
                   let frame = try await core.softwareFrame() {
                    if let anchor, anchor.nativeGeneration == native.generation,
                       controller.model.position > anchor.position + 0.5,
                       frame.revision > anchor.revision + 3 {
                        recovered = true
                        finalNativeGeneration = native.generation
                        break
                    }
                    if anchor == nil || anchor?.nativeGeneration != native.generation {
                        anchor = (controller.model.position, frame.revision, native.generation)
                    }
                } else {
                    anchor = nil
                }
                try await Task.sleep(nanoseconds: 100_000_000)
            }
            guard recovered else { throw ReconnectProbeFailure.notRecovered }
            guard controller.generation == liveGeneration else { throw ReconnectProbeFailure.unexpectedOpen }
            guard (try proxy.state()).connectedTunnels > before.connectedTunnels else { throw ReconnectProbeFailure.noNewMediaConnection }
            recoveryKind = observations.events.isEmpty && finalNativeGeneration == initialNativeGeneration
                ? "native-mpv" : "coordinator"
        } catch {
            // Never print an arbitrary error: native/helper diagnostics may
            // contain an ephemeral media URL. Only stable categories are saved.
            if let typed = error as? ReconnectProbeFailure { failure = typed.rawValue }
            else if let typed = error as? FlayerError { failure = typed.category.rawValue }
            else if error is CancellationError { failure = "cancelled" }
            else { failure = "operation-failed" }
        }

        controller.cancelOpen()
        await controller.shutdown()
        eventTask.cancel()
        await eventTask.value
        let proxyStopped = await proxy.stop()
        let finalProxy = try? proxy.state()
        let cleanupPassed = proxyStopped && finalProxy?.shutdownComplete == true
            && finalProxy?.allConnectionsClosed == true && finalProxy?.activeConnections == 0
            && controller.mpv == nil && controller.avEngine.player.currentItem == nil
            && controller.avEngine.player.rate == 0
        let elapsed = ProcessInfo.processInfo.systemUptime - started
        let report: [String: Any] = [
            "schemaVersion": 1, "status": recovered && failure == nil && cleanupPassed ? "passed" : "failed",
            "platform": platformMatch.platform.id, "publicRoom": publicRoom, "displayMode": "software",
            "scope": "mpv-media-only", "systemNetworkChanged": false, "requestLogging": false,
            "elapsed": elapsed, "outageSeconds": finalProxy?.lastOutageSeconds ?? 0,
            "recoveryKind": recoveryKind, "watchdogEventObserved": !observations.events.isEmpty,
            "initialNativeGeneration": initialNativeGeneration, "finalNativeGeneration": finalNativeGeneration,
            "controllerGeneration": liveGeneration, "failureStage": failure == nil ? "" : stage,
            "failureCategory": failure ?? "", "cleanupPassed": cleanupPassed,
            "proxyStopped": proxyStopped, "proxyActiveConnections": finalProxy?.activeConnections ?? -1,
            "mediaProxyAppliedAfterLiveOpen": mediaProxyAppliedAfterLiveOpen,
            "proxyConnectedTunnels": finalProxy?.connectedTunnels ?? 0,
            "rejectedConnections": finalProxy?.rejectedConnections ?? 0,
            "closedForOutage": finalProxy?.closedForOutage ?? 0,
            "successfulAfterRestore": finalProxy?.successfulAfterRestore ?? 0,
            "restoreToPlayingSeconds": restoreToPlayingSeconds ?? -1,
            "strict72FiveSecondRecovery": ["limitSeconds": 5, "accepted": (restoreToPlayingSeconds ?? .infinity) <= 5],
            "events": observations.events, "samples": observations.samples
        ]
        if let path = ProcessInfo.processInfo.environment["FLAYER_MEDIA_OUTAGE_ARTIFACT"] {
            try writePrivateJSON(report, to: URL(fileURLWithPath: path), overwrite: false)
        }
        print("MEDIA_OUTAGE recovered=\(recovered) kind=\(recoveryKind) events=\(observations.events.count) cleanup=\(cleanupPassed) elapsed=\(String(format: "%.2f", elapsed)) restoreToPlaying=\(String(format: "%.2f", restoreToPlayingSeconds ?? -1)) failure=\(failure ?? "none")")
        #expect(recovered, "Media did not recover after the controlled outage; only stable failure category is recorded")
        #expect(mediaProxyAppliedAfterLiveOpen)
        #expect(failure == nil)
        #expect(cleanupPassed, "Controller, media TCP connections and the private proxy must all stop")
        #expect((restoreToPlayingSeconds ?? .infinity) <= 5, "《72》: a new frame must play within five seconds of the network returning")
        #expect(elapsed < 120)
    }

    @MainActor private func open(_ controller: PlaybackCoordinator, request: FlayerOpenRequest, until deadline: TimeInterval) async throws {
        let attempt = ReconnectOpenAttempt()
        let task = Task { @MainActor in
            do { try await controller.open(request); attempt.result = .success(()) }
            catch { attempt.result = .failure(error) }
        }
        do {
            try await wait(until: deadline) { attempt.result != nil }
            if case .failure(let error)? = attempt.result { throw error }
        } catch {
            task.cancel()
            controller.cancelOpen()
            throw error
        }
    }

    @MainActor private func wait(until deadline: TimeInterval, _ predicate: () -> Bool) async throws {
        while !predicate() {
            try ensureDeadline(deadline)
            try await Task.sleep(nanoseconds: 100_000_000)
        }
    }
    private func ensureDeadline(_ deadline: TimeInterval) throws {
        try Task.checkCancellation()
        guard ProcessInfo.processInfo.systemUptime < deadline else { throw ReconnectProbeFailure.deadline }
    }
}

private enum ReconnectProbeFailure: String, Error {
    case deadline, proxyState, proxyNotApplied, fixture, warmup, noFrame
    case noConnectionCut, shortOutage, notRecovered, unexpectedOpen, noNewMediaConnection
}

@MainActor private final class ReconnectOpenAttempt {
    var result: Result<Void, Error>?
}

@MainActor private final class ReconnectObservations {
    let started: TimeInterval
    var samples: [[String: Any]] = []
    var events: [[String: Any]] = []
    init(started: TimeInterval) { self.started = started }
    func sample(_ controller: PlaybackCoordinator, core: MPVBackend, proxy: PrivateMediaOutageProxy, stage: String) async {
        let native = await core.playbackSnapshot()
        let state = try? proxy.state()
        let phase: String
        var errorCategory = ""
        switch controller.model.phase {
        case .idle: phase = "idle"
        case .opening: phase = "opening"
        case .loading: phase = "loading"
        case .playing: phase = "playing"
        case .paused: phase = "paused"
        case .buffering: phase = "buffering"
        case .ended: phase = "ended"
        case .failed(let error): phase = "failed"; errorCategory = error.category.rawValue
        }
        samples.append(["elapsed": ProcessInfo.processInfo.systemUptime - started, "stage": stage,
                        "phase": phase, "errorCategory": errorCategory, "position": controller.model.position,
                        "controllerGeneration": controller.generation, "nativeGeneration": native.generation,
                        "frameRevision": core.renderer.frameRevision(),
                        "proxyPhase": state?.phase ?? "unavailable",
                        "proxyActiveConnections": state?.activeConnections ?? -1,
                        "proxyConnectedTunnels": state?.connectedTunnels ?? 0,
                        "proxyRejectedConnections": state?.rejectedConnections ?? 0])
    }
}

private struct MediaProxyState: Decodable {
    let pid: Int32
    let proxyPort: Int
    let phase: String
    let activeConnections: Int
    let connectedTunnels: Int
    let rejectedConnections: Int
    let outagesStarted: Int
    let outagesCompleted: Int
    let closedForOutage: Int
    let successfulAfterRestore: Int
    let lastOutageSeconds: Double
    let shutdownComplete: Bool
    let allConnectionsClosed: Bool
}

@MainActor private final class PrivateMediaOutageProxy {
    let directory: URL
    let process = Process()
    var processIdentifier: Int32 { process.processIdentifier }
    init(directory: URL) { self.directory = directory }
    deinit { if process.isRunning { process.terminate() } }
    func start() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        guard let python = BackendToolLocator.executable("python3") else { throw ReconnectProbeFailure.proxyState }
        process.executableURL = python
        process.arguments = [root.appendingPathComponent("scripts/media-outage-proxy.py").path,
                             "--private-dir", directory.path, "--max-seconds", "105"]
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        try process.run()
    }
    func state() throws -> MediaProxyState {
        try JSONDecoder().decode(MediaProxyState.self, from: Data(contentsOf: directory.appendingPathComponent("01 代理状态.json")))
    }
    func command(id: Int, command: String, seconds: Double? = nil) throws {
        var object: [String: Any] = ["id": id, "command": command]
        if let seconds { object["seconds"] = seconds }
        try writePrivateJSON(object, to: directory.appendingPathComponent("02 代理控制.json"), overwrite: false)
    }
    func stop() async -> Bool {
        if !process.isRunning { return true }
        try? command(id: 2, command: "shutdown")
        var deadline = ProcessInfo.processInfo.systemUptime + 2
        while process.isRunning && ProcessInfo.processInfo.systemUptime < deadline {
            try? await Task.sleep(nanoseconds: 50_000_000)
        }
        if process.isRunning {
            process.terminate()
            deadline = ProcessInfo.processInfo.systemUptime + 2
            while process.isRunning && ProcessInfo.processInfo.systemUptime < deadline {
                try? await Task.sleep(nanoseconds: 50_000_000)
            }
        }
        if process.isRunning { kill(process.processIdentifier, SIGKILL) }
        return !process.isRunning
    }
}

private func writePrivateJSON(_ object: [String: Any], to destination: URL, overwrite: Bool) throws {
    let data = try JSONSerialization.data(withJSONObject: object, options: [.prettyPrinted, .sortedKeys])
    let temporary = destination.deletingLastPathComponent().appendingPathComponent(".pending-" + UUID().uuidString)
    guard FileManager.default.createFile(atPath: temporary.path, contents: data, attributes: [.posixPermissions: 0o600]) else {
        throw ReconnectProbeFailure.proxyState
    }
    defer { try? FileManager.default.removeItem(at: temporary) }
    if overwrite, FileManager.default.fileExists(atPath: destination.path) { try FileManager.default.removeItem(at: destination) }
    try FileManager.default.moveItem(at: temporary, to: destination)
}
