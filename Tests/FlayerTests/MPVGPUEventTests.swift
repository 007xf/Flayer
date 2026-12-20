import Foundation
import AppKit
import OpenGL
import OpenGL.GL3
import os
import Testing
@testable import Flayer

@Suite("Flayer GPU renderer and observed state", .serialized)
struct MPVGPUEventTests {
    @Test func layerDrawSequencePresentsColouredPixelsWithoutAWindow() async throws {
        let movie = try await HEVCFixture.url()
        let backend = try MPVBackend(configuration: .init(audioEnabled: false, renderMode: .openGL))
        do {
            try await backend.load(url: movie, autoplay: false)
            let deadline = ContinuousClock.now.advanced(by: .seconds(15))
            var sawPicture = false
            while !sawPicture && ContinuousClock.now < deadline {
                try Task.checkCancellation()
                // mpv can signal redraws before the first decoded picture, even when starting paused.
                if backend.renderer.needsFrame() { sawPicture = try Self.drawLayerFrame(backend.renderer) }
                if !sawPicture { await Task.yield() }
            }
            #expect(sawPicture, "A counted draw alone is not evidence that the layer got a picture")
            await backend.close()
        } catch { await backend.close(); throw error }
    }


    @Test func be2PausedDisplayStillNeedsPictureAfterCaptureSkipAndMissingDrawable() async throws {
        let movie = try await HEVCFixture.url()
        let backend = try MPVBackend(configuration: .init(audioEnabled: false, renderMode: .openGL))
        let renderer = backend.renderer
        do {
            try await backend.load(url: movie, autoplay: false)
            let deadline = ContinuousClock.now.advanced(by: .seconds(15))
            var captured = false
            while !captured && ContinuousClock.now < deadline {
                try Task.checkCancellation()
                if renderer.needsFrame() {
                    let frame = try renderer.readFrame(width: 160, height: 90)
                    captured = frame.rgba.contains { $0 > 20 && $0 < 230 }
                }
                if !captured { await Task.yield() }
            }
            try #require(captured)
            #expect(renderer.needsDisplayFrame())
            renderer.skip()
            #expect(renderer.needsDisplayFrame())
            #expect(!renderer.render(fbo: 0, width: 160, height: 90, force: true))
            try #require(renderer.needsDisplayFrame())
            #expect(renderer.secondsSinceLastDraw.isInfinite)
            #expect(try Self.drawLayerFrame(renderer, afterReadback: true))
            await backend.close()
        } catch { await backend.close(); throw error }
    }

    @Test func be2LayerReportsSubmittedSwapEvenIfFrameCountIsConservative() async throws {
        let movie = try await HEVCFixture.url()
        let backend = try MPVBackend(configuration: .init(audioEnabled: false, renderMode: .openGL))
        do {
            try await backend.load(url: movie, autoplay: false)
            let deadline = ContinuousClock.now.advanced(by: .seconds(15))
            var sawPicture = false
            while !sawPicture && ContinuousClock.now < deadline {
                try Task.checkCancellation()
                if backend.renderer.needsFrame() { sawPicture = try Self.drawLayerFrame(backend.renderer, checkSwap: true) }
                if !sawPicture { await Task.yield() }
            }
            #expect(sawPicture)
            await backend.close()
        } catch { await backend.close(); throw error }
    }

    // A CGL binding belongs to a thread. Never suspend between making it current and restoring it.
    private static func drawLayerFrame(_ renderer: MPVRenderer, checkSwap: Bool = false, afterReadback: Bool = false) throws -> Bool {
        let context = try #require(renderer.context)
        let caller = CGLGetCurrentContext()
        CGLSetCurrentContext(context)
        defer { CGLSetCurrentContext(caller) }
        try #require(CGLGetCurrentContext() == context)

        let width: GLsizei = 160, height: GLsizei = 90
        let target = GLenum(GL_FRAMEBUFFER), storage = GLenum(GL_RENDERBUFFER)
        var fbo: GLuint = 0, colour: GLuint = 0
        glGenFramebuffers(1, &fbo)
        glGenRenderbuffers(1, &colour)
        defer {
            CGLSetCurrentContext(context)
            glBindFramebuffer(target, 0)
            glDeleteRenderbuffers(1, &colour)
            glDeleteFramebuffers(1, &fbo)
        }
        glBindFramebuffer(target, fbo)
        glBindRenderbuffer(storage, colour)
        glRenderbufferStorage(storage, GLenum(GL_RGBA8), width, height)
        glFramebufferRenderbuffer(target, GLenum(GL_COLOR_ATTACHMENT0), storage, colour)
        try #require(glCheckFramebufferStatus(target) == GLenum(GL_FRAMEBUFFER_COMPLETE))
        glViewport(0, 0, width, height)
        glClearColor(0, 0, 0, 1)
        glClear(GLbitfield(GL_COLOR_BUFFER_BIT))

        // Match the layer's canDraw → draw → flush order, not the shim's offscreen readback API.
        let pending = afterReadback ? renderer.needsDisplayFrame() : renderer.needsFrame()
        try #require(CGLGetCurrentContext() == context)
        try #require(pending)
        var binding: GLint = 0
        glGetIntegerv(GLenum(GL_DRAW_FRAMEBUFFER_BINDING), &binding)
        try #require(binding == GLint(bitPattern: fbo) && binding != 0)
        try #require(glGetError() == GLenum(GL_NO_ERROR))
        let before = renderer.frameRevision()
        let drawn = renderer.render(fbo: binding, width: Int(width), height: Int(height), force: false)
        try #require(CGLGetCurrentContext() == context)
        glFlush()
        try #require(drawn && renderer.frameRevision() == before + 1)
        renderer.reportSwap()
        try #require(CGLGetCurrentContext() == context)
        glBindFramebuffer(GLenum(GL_READ_FRAMEBUFFER), fbo)
        glReadBuffer(GLenum(GL_COLOR_ATTACHMENT0))
        var pixels = [UInt8](repeating: 0, count: Int(width * height) * 4)
        pixels.withUnsafeMutableBytes {
            glReadPixels(0, 0, width, height, GLenum(GL_RGBA), GLenum(GL_UNSIGNED_BYTE), $0.baseAddress)
        }
        try #require(glGetError() == GLenum(GL_NO_ERROR))
        // Never count alpha (an opaque black frame has 255 in every fourth byte).
        let lit = stride(from: 0, to: pixels.count, by: 4).filter {
            pixels[$0] > 24 || pixels[$0 + 1] > 24 || pixels[$0 + 2] > 24
        }
        guard lit.count > Int(width * height) / 10 else { return false }

        if checkSwap {
            let layer = MPVVideoLayer(renderer: renderer)
            renderer.setUpdateHandler(nil) // drive exactly one display pass on this thread, not a second CA request
            glBindFramebuffer(target, fbo)
            glEnable(GLenum(GL_NONE))
            let cleanRevision = renderer.frameRevision()
            layer.submitDisplayFrame(framebuffer: binding, width: Int(width), height: Int(height))
            glFlush()
            #expect(layer.finishDisplayPass())
            #expect(!layer.finishDisplayPass()) // no double report from the same submission
            #expect(renderer.frameRevision() == cleanRevision)
        }

        // A pending GL error invalidates this attribution, not the next clean draw.
        glBindFramebuffer(target, fbo)
        glEnable(GLenum(GL_NONE)) // deterministic GL_INVALID_ENUM
        let revision = renderer.frameRevision()
        let dirty = renderer.render(fbo: binding, width: Int(width), height: Int(height), force: true)
        #expect(!dirty)
        #expect(renderer.metrics().renderedFrames == revision)
        try #require(CGLGetCurrentContext() == context)
        glBindFramebuffer(target, fbo)
        let clean = renderer.render(fbo: binding, width: Int(width), height: Int(height), force: true)
        #expect(clean)
        #expect(renderer.metrics().renderedFrames == revision + 1)
        return true
    }

    @Test(.enabled(if: MPVBackend.defaultLibraryCandidates.contains { FileManager.default.fileExists(atPath: $0) }))
    func gpuCGLRendersHEVCWithHardwareDecodeAndDynamicPixels() async throws {
        let movie = try await HEVCFixture.url()
        let backend = try MPVBackend(configuration: .init(audioEnabled: false, renderMode: .openGL))
        let renderer = backend.renderer
        let servicing = Task.detached {
            while !Task.isCancelled {
                if renderer.needsFrame() { _ = try? renderer.readFrame(width: 640, height: 360) }
                try? await Task.sleep(nanoseconds: 10_000_000)
            }
        }
        do {
            // The waits below are not the property under test (a hardware-decoded frame of the right size and
            // content is), and the frame only appears once the servicing task gets a pool thread, so they
            // are generous; a real hang is still caught. A timeout names the phase that expired.
            try await Self.phase("load") { try await backend.load(url: movie, autoplay: false) }
            try await Self.phase("waitUntilReady") { try await backend.waitUntilReady(timeout: 60) }
            // The backend is fresh, so its first frame is revision 1 whenever it arrives. A clip loaded paused
            // renders exactly one frame; sampling the revision after waitUntilReady would race with the
            // servicing task drawing that frame and could wait for a second one that never comes.
            _ = try await Self.phase("waitForFrame") { try await backend.waitForFrame(after: 0, timeout: 30) }
            // hwdec-current, width, height and video-dec-params arrive as property-change events, not with the
            // frame, so wait on the backend's own snapshot stream until they have been applied.
            let snapshot = try await Self.phase("snapshot") { try await Self.firstSnapshot(of: backend, timeout: 30) { $0.isDecodedVideoKnown } }
            #expect(snapshot.hardwareDecoder == "videotoolbox", "Actual hwdec-current must prove VideoToolbox, not an option string")
            #expect(snapshot.bitDepth == 10)
            #expect(snapshot.width == 640 && snapshot.height == 360)
            let small = try renderer.readFrame(width: 320, height: 180)
            let imageDeadline = Date().addingTimeInterval(30)
            var retina = try renderer.readFrame(width: 1280, height: 720)
            while !retina.rgba.contains(where: { $0 > 20 && $0 < 230 }) && Date() < imageDeadline {
                try await Task.sleep(nanoseconds: 20_000_000)
                retina = try renderer.readFrame(width: 1280, height: 720)
            }
            #expect(small.rgba.count == 320 * 180 * 4)
            #expect(retina.rgba.count == 1280 * 720 * 4)
            #expect(retina.rgba.contains { $0 > 20 && $0 < 230 }, "GPU must render actual color content")
            if let evidence = ProcessInfo.processInfo.environment["FLAYER_MPV_ARTIFACT_DIR"] {
                let output = URL(fileURLWithPath: evidence)
                try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)
                try retina.writePNG(to: output.appendingPathComponent("B1.2 HEVC10 GPU实帧.png"))
            }
            servicing.cancel(); await servicing.value
            await backend.close()
            do { _ = try await backend.softwareFrame(); Issue.record("Closed backend accepted frame access") }
            catch MPVBackendError.closed { }
        } catch {
            servicing.cancel(); await servicing.value
            await backend.close(); throw error
        }
    }

    @Test(.enabled(if: MPVBackend.defaultLibraryCandidates.contains { FileManager.default.fileExists(atPath: $0) }))
    func observedStatePublishesNativeChangesAndDoesNotTickWhilePaused() async throws {
        let movie = try await HEVCFixture.url()
        let backend = try MPVBackend(configuration: .init(audioEnabled: false, frameWidth: 160, frameHeight: 90))
        let collector = MPVSnapshotCollector()
        let stream = await backend.snapshots()
        let consumer = Task { for await value in stream { await collector.append(value) } }
        do {
            try await backend.load(url: movie, autoplay: false)
            try await backend.waitUntilReady()
            try await backend.setVolume(150)
            try await backend.setMuted(true)
            try await backend.setRate(1.5)
            try await backend.setSubtitleDelay(0.75)
            try await backend.setProperty("audio-delay", double: -0.25)
            // Wait for every property the expectations below check: under load audio-delay's change
            // event can arrive after the others.
            try? await waitUntil { let s = await backend.playbackSnapshot()
                return s.volume == 150 && s.muted && s.rate == 1.5 && s.subtitleDelay == 0.75 && s.audioDelay == -0.25 }
            let changed = await backend.playbackSnapshot()
            #expect(changed.volume == 150 && changed.muted)
            #expect(changed.rate == 1.5 && changed.subtitleDelay == 0.75 && changed.audioDelay == -0.25)
            try await backend.play()
            try await Task.sleep(nanoseconds: 500_000_000)
            try await backend.pause()
            try await Task.sleep(nanoseconds: 100_000_000)
            let paused = await backend.playbackSnapshot()
            let before = await collector.positionUpdates()
            try await Task.sleep(nanoseconds: 250_000_000)
            let after = await collector.positionUpdates()
            #expect((await backend.playbackSnapshot()).position == paused.position)
            #expect(after == before, "Native observations must stop recurring position publication while paused")
            let fast = await collector.closestPlayingPositionSpacing()
            #expect(fast == nil || fast! >= 0.043, "Playing position updates are capped at20Hz with scheduler tolerance")
            await backend.close()
            await consumer.value
        } catch { consumer.cancel(); await backend.close(); throw error }
    }

    @MainActor @Test(.enabled(if: ProcessInfo.processInfo.environment["FLAYER_GPU_WINDOW_TEST"] == "1"))
    func actualCAOpenGLLayerFollowsRetinaWindowSize() async throws {
        _ = NSApplication.shared
        let file = try regressionFile(ProcessInfo.processInfo.environment["FLAYER_GPU_ENDURANCE_FILE"] ?? "09 4K60 HEVC10bit.mkv")
        let backend = try MPVBackend(configuration: .init(audioEnabled: false, renderMode: .openGL))
        let view = MPVVideoView(backend: backend)
        let window = NSWindow(contentRect: .init(x: 100, y: 100, width: 640, height: 360),
                              styleMask: [.titled, .closable, .resizable], backing: .buffered, defer: false)
        window.title = "Flayer B1 GPU验证"
        window.contentView = view; window.orderFront(nil)
        do {
            try await backend.load(url: file)
            try await backend.waitUntilReady()
            _ = try await backend.waitForFrame(after: 0)
            #expect(view.videoLayer.contentsScale == window.backingScaleFactor)
            #expect(view.videoLayer.renderer.mode == .openGL)
            window.setContentSize(.init(width: 960, height: 540))
            view.layoutSubtreeIfNeeded()
            let previous = await backend.frameRevision()
            view.videoLayer.requestDisplay(force: true)
            _ = try await backend.waitForFrame(after: previous)
            #expect(view.videoLayer.bounds.size == view.bounds.size)
            #expect((await backend.playbackSnapshot()).hardwareDecoder == "videotoolbox")
            await backend.close(); window.orderOut(nil)
        } catch { await backend.close(); window.orderOut(nil); throw error }
    }

    @MainActor @Test(.enabled(if: ProcessInfo.processInfo.environment["FLAYER_GPU_ENDURANCE_SECONDS"] != nil))
    func tenMinute4KHardwarePlaybackMeasuresDroppedFrames() async throws {
        _ = NSApplication.shared
        let seconds = Double(ProcessInfo.processInfo.environment["FLAYER_GPU_ENDURANCE_SECONDS"] ?? "600") ?? 600
        let file = try regressionFile(ProcessInfo.processInfo.environment["FLAYER_GPU_ENDURANCE_FILE"] ?? "09 4K60 HEVC10bit.mkv")
        let backend = try MPVBackend(configuration: .init(audioEnabled: false, renderMode: .openGL))
        let view = MPVVideoView(backend: backend)
        let window = NSWindow(contentRect: .init(x: 80, y: 80, width: 1280, height: 720),
                              styleMask: [.titled, .closable, .resizable], backing: .buffered, defer: false)
        window.title = "Flayer B1 4K60十分钟实测"
        window.contentView = view
        NSApp.setActivationPolicy(.regular)
        window.makeKeyAndOrderFront(nil); NSApp.activate(ignoringOtherApps: true)
        let activity = ProcessInfo.processInfo.beginActivity(options: [.userInitiated, .latencyCritical, .idleSystemSleepDisabled, .idleDisplaySleepDisabled],
                                                            reason: "Flayer 4K60 GPU performance verification")
        defer { ProcessInfo.processInfo.endActivity(activity) }
        do {
            try await backend.setProperty("loop-file", string: "inf")
            try await backend.load(url: file)
            try await backend.waitUntilReady()
            let started = Date()
            var dropped = 0, decoderDropped = 0, previousDropped = 0, previousDecoderDropped = 0
            var nextProgress = 60.0
            var samples: [[String: Any]] = []
            while Date().timeIntervalSince(started) < seconds {
                try await Task.sleep(nanoseconds: 1_000_000_000)
                let current = await backend.playbackSnapshot()
                #expect(current.state != .failed)
                // Counters may reset when a short regression fixture loops.
                dropped += current.droppedFrames >= previousDropped ? current.droppedFrames - previousDropped : current.droppedFrames
                decoderDropped += current.decoderDroppedFrames >= previousDecoderDropped ? current.decoderDroppedFrames - previousDecoderDropped : current.decoderDroppedFrames
                previousDropped = current.droppedFrames; previousDecoderDropped = current.decoderDroppedFrames
                let metrics = backend.renderer.metrics()
                samples.append(["seconds": Date().timeIntervalSince(started), "position": current.position,
                    "dropped": dropped, "decoderDropped": decoderDropped, "rendered": metrics.renderedFrames,
                    "skipped": metrics.intentionallySkippedFrames, "windowVisible": window.occlusionState.contains(.visible),
                    "applicationActive": NSApp.isActive])
                if Date().timeIntervalSince(started) >= nextProgress {
                    print("4K60 GPU progress", Int(nextProgress), "seconds; dropped", dropped, "decoder dropped", decoderDropped, "hwdec", current.hardwareDecoder)
                    nextProgress += 60
                }
            }
            let result = await backend.playbackSnapshot()
            let report: [String: Any] = ["seconds": Date().timeIntervalSince(started), "source": file.lastPathComponent,
                "width": result.width, "height": result.height, "hwdec": result.hardwareDecoder,
                "droppedFrames": dropped, "decoderDroppedFrames": decoderDropped,
                "fps": result.displayFPS as Any? ?? NSNull(), "renderer": result.renderer,
                "layerWidth": view.videoLayer.bounds.width * view.videoLayer.contentsScale,
                "layerHeight": view.videoLayer.bounds.height * view.videoLayer.contentsScale,
                "renderedFrames": backend.renderer.metrics().renderedFrames,
                "intentionallySkippedFrames": backend.renderer.metrics().intentionallySkippedFrames,
                "samples": samples]
            if let dir = ProcessInfo.processInfo.environment["FLAYER_MPV_ARTIFACT_DIR"] {
                let directory = URL(fileURLWithPath: dir)
                try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
                try JSONSerialization.data(withJSONObject: report, options: [.prettyPrinted, .sortedKeys])
                    .write(to: directory.appendingPathComponent("B1.2 4K60运行统计.json"), options: .atomic)
                try backend.renderer.readFrame(width: 1280, height: 720).writePNG(to: directory.appendingPathComponent("B1.2 4K60 GPU截图.png"))
            }
            #expect(result.hardwareDecoder == "videotoolbox")
            #expect(Double(dropped + decoderDropped) / (seconds * 60) < 0.001)
            await backend.close(); window.orderOut(nil)
        } catch { await backend.close(); window.orderOut(nil); throw error }
    }

    /// Runs one wait of the GPU test; a timeout is rethrown with the name of the phase that expired.
    @discardableResult private static func phase<T>(_ name: String, _ body: () async throws -> T) async throws -> T {
        do { return try await body() }
        catch MPVBackendError.timedOut { throw MPVBackendError.operation("GPU test phase '\(name)' timed out") }
    }
    /// The first snapshot from the backend's own stream (it starts with the current state and yields on every
    /// observed change) that satisfies `ready`. The timeout only guards against a hang.
    private static func firstSnapshot(of backend: MPVBackend, timeout: TimeInterval,
                                      where ready: @escaping @Sendable (MPVPlaybackSnapshot) -> Bool) async throws -> MPVPlaybackSnapshot {
        let stream = await backend.snapshots()
        let last = OSAllocatedUnfairLock<MPVPlaybackSnapshot?>(initialState: nil)
        func describeLast() -> String {
            guard let s = last.withLock({ $0 }) else { return "no snapshot was observed" }
            return "last snapshot: hardwareDecoder '\(s.hardwareDecoder)', width \(s.width), height \(s.height), bitDepth \(String(describing: s.bitDepth))"
        }
        return try await withThrowingTaskGroup(of: MPVPlaybackSnapshot?.self) { group in
            group.addTask {
                for await value in stream { last.withLock { $0 = value }; if ready(value) { return value } }
                return nil
            }
            group.addTask { try await Task.sleep(nanoseconds: UInt64(timeout * 1_000_000_000)); return nil }
            defer { group.cancelAll() }
            guard let first = try await group.next(), let value = first else {
                throw MPVBackendError.operation("GPU test phase 'snapshot' timed out; \(describeLast())")
            }
            return value
        }
    }
    private func waitUntil(_ predicate: () async -> Bool) async throws {
        let deadline = Date().addingTimeInterval(3)
        while Date() < deadline { if await predicate() { return }; try await Task.sleep(nanoseconds: 20_000_000) }
        throw MPVBackendError.timedOut
    }
    private func regressionFile(_ name: String) throws -> URL {
        guard let path = ProcessInfo.processInfo.environment["FLAYER_REGRESSION_DIR"] else { throw MPVBackendError.invalidInput("FLAYER_REGRESSION_DIR 未配置") }
        let file = URL(fileURLWithPath: path).appendingPathComponent(name)
        guard FileManager.default.fileExists(atPath: file.path) else { throw MPVBackendError.invalidInput("回归样本不存在") }; return file
    }
}

private actor MPVSnapshotCollector {
    private var values: [(Date, MPVPlaybackSnapshot)] = []
    func append(_ value: MPVPlaybackSnapshot) { values.append((Date(), value)) }
    func positionUpdates() -> Int {
        var last: Double?, count = 0
        for (_, value) in values { if value.position != last { count += 1; last = value.position } }
        return count
    }
    func closestPlayingPositionSpacing() -> Double? {
        var last: (Date, Double)?, minimum: Double?
        for (date, value) in values where value.state == .playing {
            guard last?.1 != value.position else { continue }
            if let previous = last { let spacing = date.timeIntervalSince(previous.0); minimum = min(minimum ?? spacing, spacing) }
            last = (date, value.position)
        }
        return minimum
    }
}

/// The 3 s 10-bit HEVC clip both tests of this file play, made once per process. ffmpeg runs through
/// BackendProcess (a dispatch queue), so no cooperative-pool thread is parked while it encodes.
private enum HEVCFixture {
    static let directory = FileManager.default.temporaryDirectory
        .appendingPathComponent("FlayerGPU-fixture-\(ProcessInfo.processInfo.processIdentifier)-" + UUID().uuidString)
    private static let cache = HEVCFixtureCache()
    static func url() async throws -> URL { try await cache.url() }
}

private actor HEVCFixtureCache {
    private var task: Task<URL, any Error>?
    func url() async throws -> URL {
        if let task { return try await task.value }
        let created = Task { () throws -> URL in
            let directory = HEVCFixture.directory
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            atexit { try? FileManager.default.removeItem(at: HEVCFixture.directory) }
            let movie = directory.appendingPathComponent("01 HEVC10.mkv")
            let result = try await BackendProcess.run(
                executable: URL(fileURLWithPath: "/opt/homebrew/bin/ffmpeg"),
                arguments: ["-hide_banner", "-loglevel", "error", "-nostdin", "-f", "lavfi", "-i", "testsrc2=s=640x360:r=24:d=3",
                            "-pix_fmt", "yuv420p10le", "-c:v", "libx265", "-x265-params", "log-level=error:pools=1", movie.path],
                timeout: 120, discardStdout: true)
            guard result.status == 0 else { throw MPVBackendError.operation("HEVC fixture generation failed with status \(result.status)") }
            return movie
        }
        task = created
        return try await created.value
    }
}

private extension MPVPlaybackSnapshot {
    /// The decoder and the decoded video's geometry and depth have been reported by mpv.
    var isDecodedVideoKnown: Bool { !hardwareDecoder.isEmpty && width > 0 && height > 0 && bitDepth != nil }
}
