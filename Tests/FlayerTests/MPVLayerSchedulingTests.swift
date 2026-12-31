import AppKit
import CFlayerMPV
import OpenGL
import OpenGL.GL3
import os
import Testing
@testable import Flayer

struct LayerPixels: Sendable, Equatable {
    var width: Int
    var height: Int
}

final class ManualLayerAlarm: MPVDisplayAlarm, Sendable {
    let duration: Int64
    private let queue: DispatchQueue
    private let fire: @Sendable () -> Void
    private let stopped = OSAllocatedUnfairLock(initialState: false)
    init(_ queue: DispatchQueue, _ duration: Int64, _ fire: @escaping @Sendable () -> Void) {
        self.queue = queue; self.duration = duration; self.fire = fire
    }
    func cancel() { stopped.withLock { $0 = true } }
    var cancelled: Bool { stopped.withLock { $0 } }
    // Deliver even if cancelled: a dispatch source handler can already be enqueued.
    func deliver() { queue.async(execute: fire) }
}

private final class ManualCommitObserver: MPVCommitObserver, Sendable {
    private let fire: @Sendable () -> Void
    private let stopped = OSAllocatedUnfairLock(initialState: false)
    init(_ fire: @escaping @Sendable () -> Void) { self.fire = fire }
    func cancel() { stopped.withLock { $0 = true } }
    var cancelled: Bool { stopped.withLock { $0 } }
    // Deliver even if cancelled to verify retired layers ignore stale callbacks.
    func release() { fire() }
}

final class LayerTimeline: Sendable {
    private struct State: Sendable {
        var now: Int64 = 9_000_000_000
        var target: Int64?
        var alarms: [ManualLayerAlarm] = []
        var draws: [LayerPixels] = []
    }
    private let state = OSAllocatedUnfairLock(initialState: State())
    var now: Int64 { state.withLock { $0.now } }
    var alarms: [ManualLayerAlarm] { state.withLock { $0.alarms } }
    var draws: [LayerPixels] { state.withLock { $0.draws } }
    func advance(_ ns: Int64) { state.withLock { $0.now += ns } }
    func frame(rawTarget: Int64) {
        state.withLock { v in v.target = v.now + flayer_mpv_target_delay_ns(rawTarget, v.now) }
    }
    func consumed() { state.withLock { $0.target = nil } }
    func resetRecords() { state.withLock { $0.alarms.removeAll(); $0.draws.removeAll() } }

    func environment(_ present: @escaping @Sendable (MPVVideoLayer, Int, Int) -> Void = { _, _, _ in })
        -> MPVDisplayEnvironment {
        var e = MPVDisplayEnvironment()
        e.uptime = { UInt64(self.now) }
        e.timing = { _ in
            self.state.withLock { s in
                guard let target = s.target else { return (false, 0) }
                return (true, max(0, target - s.now))
            }
        }
        e.alarm = { queue, delay, fire in
            let alarm = ManualLayerAlarm(queue, delay, fire)
            self.state.withLock { $0.alarms.append(alarm) }
            return alarm
        }
        e.drawable = { layer, w, h in
            guard layer.canDrawDisplayFrame() else { return }
            self.state.withLock { $0.draws.append(LayerPixels(width: w, height: h)) }
            present(layer, w, h)
        }
        return e
    }
}

enum WindowlessLayer {
    // A dispatch marker is an order assertion, not a sleep. The second marker
    // includes work published by an already delivered alarm / corrective pass.
    static func drain(_ renderer: MPVRenderer) async {
        for _ in 0..<2 {
            await withCheckedContinuation { c in renderer.displayQueue.async { c.resume() } }
        }
    }

    // Replace only CA's window drawable with a real FBO. Goes through the real
    // CAOpenGLLayer canDraw -> draw decision and pass-completion code used onscreen.
    static func submit(_ layer: MPVVideoLayer, _ w: Int, _ h: Int) -> Bool {
        guard w > 0, h > 0, let ctx = layer.renderer.context, let pf = layer.renderer.pixelFormat else { return false }
        let caller = CGLGetCurrentContext()
        CGLLockContext(ctx)
        defer { CGLSetCurrentContext(caller); CGLUnlockContext(ctx) }
        guard CGLSetCurrentContext(ctx) == kCGLNoError else { return false }
        var oldDraw: GLint = 0, oldRead: GLint = 0, oldBuffer: GLint = 0
        var oldViewport = [GLint](repeating: 0, count: 4)
        glGetIntegerv(GLenum(GL_DRAW_FRAMEBUFFER_BINDING), &oldDraw)
        glGetIntegerv(GLenum(GL_READ_FRAMEBUFFER_BINDING), &oldRead)
        glGetIntegerv(GLenum(GL_RENDERBUFFER_BINDING), &oldBuffer)
        glGetIntegerv(GLenum(GL_VIEWPORT), &oldViewport)
        var fbo: GLuint = 0, colour: GLuint = 0
        glGenFramebuffers(1, &fbo); glGenRenderbuffers(1, &colour)
        defer {
            glBindFramebuffer(GLenum(GL_DRAW_FRAMEBUFFER), GLuint(bitPattern: oldDraw))
            glBindFramebuffer(GLenum(GL_READ_FRAMEBUFFER), GLuint(bitPattern: oldRead))
            glBindRenderbuffer(GLenum(GL_RENDERBUFFER), GLuint(bitPattern: oldBuffer))
            glViewport(oldViewport[0], oldViewport[1], oldViewport[2], oldViewport[3])
            glDeleteRenderbuffers(1, &colour); glDeleteFramebuffers(1, &fbo)
        }
        let fb = GLenum(GL_FRAMEBUFFER), rb = GLenum(GL_RENDERBUFFER)
        glBindFramebuffer(fb, fbo); glBindRenderbuffer(rb, colour)
        glRenderbufferStorage(rb, GLenum(GL_RGBA8), GLsizei(w), GLsizei(h))
        glFramebufferRenderbuffer(fb, GLenum(GL_COLOR_ATTACHMENT0), rb, colour)
        guard glCheckFramebufferStatus(fb) == GLenum(GL_FRAMEBUFFER_COMPLETE) else { return false }
        glViewport(0, 0, GLsizei(w), GLsizei(h))
        guard layer.canDraw(inCGLContext: ctx, pixelFormat: pf, forLayerTime: 0, displayTime: nil) else { return false }
        let before = layer.renderer.frameRevision()
        layer.draw(inCGLContext: ctx, pixelFormat: pf, forLayerTime: 0, displayTime: nil)
        return layer.renderer.frameRevision() != before
    }

    // Drives the real CAOpenGLLayer canDraw -> draw pair against a real offscreen FBO.
    // Clears the FBO to a sentinel colour first so an untouched buffer is detected directly.
    static func driveCA(_ layer: MPVVideoLayer, _ w: Int, _ h: Int) -> (canDraw: Bool, drewPixels: Bool) {
        guard w > 0, h > 0, let ctx = layer.renderer.context, let pf = layer.renderer.pixelFormat else {
            return (false, false)
        }
        let caller = CGLGetCurrentContext()
        CGLLockContext(ctx)
        defer { CGLSetCurrentContext(caller); CGLUnlockContext(ctx) }
        guard CGLSetCurrentContext(ctx) == kCGLNoError else { return (false, false) }
        var oldDraw: GLint = 0, oldRead: GLint = 0, oldBuffer: GLint = 0
        var oldViewport = [GLint](repeating: 0, count: 4)
        glGetIntegerv(GLenum(GL_DRAW_FRAMEBUFFER_BINDING), &oldDraw)
        glGetIntegerv(GLenum(GL_READ_FRAMEBUFFER_BINDING), &oldRead)
        glGetIntegerv(GLenum(GL_RENDERBUFFER_BINDING), &oldBuffer)
        glGetIntegerv(GLenum(GL_VIEWPORT), &oldViewport)
        var fbo: GLuint = 0, colour: GLuint = 0
        glGenFramebuffers(1, &fbo); glGenRenderbuffers(1, &colour)
        defer {
            glBindFramebuffer(GLenum(GL_DRAW_FRAMEBUFFER), GLuint(bitPattern: oldDraw))
            glBindFramebuffer(GLenum(GL_READ_FRAMEBUFFER), GLuint(bitPattern: oldRead))
            glBindRenderbuffer(GLenum(GL_RENDERBUFFER), GLuint(bitPattern: oldBuffer))
            glViewport(oldViewport[0], oldViewport[1], oldViewport[2], oldViewport[3])
            glDeleteRenderbuffers(1, &colour); glDeleteFramebuffers(1, &fbo)
        }
        let fb = GLenum(GL_FRAMEBUFFER), rb = GLenum(GL_RENDERBUFFER)
        glBindFramebuffer(fb, fbo); glBindRenderbuffer(rb, colour)
        glRenderbufferStorage(rb, GLenum(GL_RGBA8), GLsizei(w), GLsizei(h))
        glFramebufferRenderbuffer(fb, GLenum(GL_COLOR_ATTACHMENT0), rb, colour)
        guard glCheckFramebufferStatus(fb) == GLenum(GL_FRAMEBUFFER_COMPLETE) else { return (false, false) }
        glViewport(0, 0, GLsizei(w), GLsizei(h))
        // Sentinel colour (255, 0, 255, 255); any rendered video overwrites it.
        glClearColor(1, 0, 1, 1)
        glClear(GLbitfield(GL_COLOR_BUFFER_BIT))
        let allowed = layer.canDraw(inCGLContext: ctx, pixelFormat: pf, forLayerTime: 0, displayTime: nil)
        guard allowed else { return (false, false) }
        layer.draw(inCGLContext: ctx, pixelFormat: pf, forLayerTime: 0, displayTime: nil)
        glBindFramebuffer(GLenum(GL_READ_FRAMEBUFFER), fbo)
        glReadBuffer(GLenum(GL_COLOR_ATTACHMENT0))
        var pixels = [UInt8](repeating: 0, count: w * h * 4)
        glPixelStorei(GLenum(GL_PACK_ALIGNMENT), 1)
        pixels.withUnsafeMutableBytes {
            glReadPixels(0, 0, GLsizei(w), GLsizei(h), GLenum(GL_RGBA), GLenum(GL_UNSIGNED_BYTE), $0.baseAddress)
        }
        glFinish()
        var overwrote = false
        for i in stride(from: 0, to: pixels.count, by: 4) {
            if pixels[i] != 255 || pixels[i + 1] != 0 || pixels[i + 2] != 255 {
                overwrote = true
                break
            }
        }
        return (true, overwrote)
    }
}

@Suite("MPV queue-owned display and presentation deadlines", .serialized)
struct MPVLayerSchedulingTests {
    @MainActor @Test func mainEntryPointsReturnBeforeHeldDrawingOpens() async throws {
        let backend = try MPVBackend(configuration: .init(audioEnabled: false, renderMode: .openGL))
        let entered = DispatchSemaphore(value: 0), release = DispatchSemaphore(value: 0)
        // The timeout is only a deadlock escape for the old blocking path;
        // the assertion is that all the main-thread calls return before release.
        let hold = OSAllocatedUnfairLock(initialState: false)
        let escaped = OSAllocatedUnfairLock(initialState: false)
        let timeline = LayerTimeline()
        let layer = MPVVideoLayer(renderer: backend.renderer, environment: timeline.environment { _, _, _ in
            let shouldHold = hold.withLock { value in let result = value; value = false; return result }
            if shouldHold {
                entered.signal()
                if release.wait(timeout: .now() + 5) == .timedOut { escaped.withLock { $0 = true } }
            }
        })
        backend.renderer.setUpdateHandler(nil)
        let view = MPVVideoView(videoLayer: layer)
        await WindowlessLayer.drain(backend.renderer)
        hold.withLock { $0 = true }
        layer.requestDisplay(force: true)
        do {
            try #require(entered.wait(timeout: .now() + 8) == .success, "headless drawable did not enter")
            view.setFrameSize(NSSize(width: 161, height: 91))
            view.layout()
            layer.bounds = CGRect(x: 0, y: 0, width: 163, height: 93)
            layer.contentsScale = 2
            layer.display()
            layer.requestDisplay(force: true)
            layer.apply(.pq)
            #expect(!escaped.withLock { $0 }, "main-thread resize/layout/display/request/apply waited for the held render gate")
            release.signal()
            await WindowlessLayer.drain(backend.renderer)
            #expect(!layer.needsDisplayOnBoundsChange)
            #expect(layer.contentsGravity == .resizeAspect)
            await backend.close()
        } catch { release.signal(); await backend.close(); throw error }
    }

    @MainActor @Test func armedPresentationLeavesCGLFreeForReadbackAndClosesCleanly() async throws {
        let movie = try await HEVCFixture.url()
        let backend = try MPVBackend(configuration: .init(audioEnabled: false, renderMode: .openGL))
        let renderer = backend.renderer, clock = LayerTimeline()
        let layer = MPVVideoLayer(renderer: renderer, environment: clock.environment())
        renderer.setUpdateHandler(nil)
        do {
            try await backend.load(url: movie, autoplay: false)
            try await backend.waitUntilReady()
            await WindowlessLayer.drain(renderer); clock.resetRecords()
            clock.frame(rawTarget: clock.now + 100_000_000)
            layer.requestDisplay(force: true)
            await WindowlessLayer.drain(renderer)
            let alarm = try #require(clock.alarms.last, "the display must finish its turn with an armed alarm")
            #expect(clock.draws.isEmpty, "waiting is not a drawing")
            let finished = DispatchSemaphore(value: 0)
            let didRead = OSAllocatedUnfairLock(initialState: false)
            DispatchQueue(label: "app.flayer.test.offscreen-reader").async {
                let before = CGLGetCurrentContext()
                let frame = try? renderer.readFrame(width: 80, height: 48)
                didRead.withLock { $0 = frame?.rgba.count == 80 * 48 * 4 && CGLGetCurrentContext() == before }
                finished.signal()
            }
            try #require(finished.wait(timeout: .now() + 8) == .success, "CGL read blocked behind an un-fired presentation alarm")
            #expect(didRead.withLock { $0 })
            #expect(!alarm.cancelled && clock.draws.isEmpty, "PiP/readback must not trigger an early visible draw")
            await backend.close()
            #expect(alarm.cancelled, "backend close must disarm before native retirement")
            alarm.deliver(); layer.display()
            await WindowlessLayer.drain(renderer)
            #expect(clock.draws.isEmpty, "queued callbacks must not draw after close")
        } catch { await backend.close(); throw error }
    }

    @MainActor @Test func bothClockUnitsUseMeasuredLeadAndFarFutureCanFinish() async throws {
        let movie = try await HEVCFixture.url()
        let backend = try MPVBackend(configuration: .init(audioEnabled: false, renderMode: .openGL))
        let renderer = backend.renderer, clock = LayerTimeline()
        // A completed real FBO draw takes exactly 12 ms of the injected clock.
        let successes = OSAllocatedUnfairLock(initialState: 0)
        let layer = MPVVideoLayer(renderer: renderer, environment: clock.environment { layer, w, h in
            if WindowlessLayer.submit(layer, w, h) {
                successes.withLock { $0 += 1 }
                clock.advance(12_000_000); clock.consumed()
            }
        })
        renderer.setUpdateHandler(nil)
        do {
            try await backend.load(url: movie, autoplay: false)
            try await backend.waitUntilReady()
            layer.bounds = CGRect(x: 0, y: 0, width: 80, height: 48)
            await WindowlessLayer.drain(renderer)
            // First pass compiles shaders and does not set the lead (E3); sample lead on the second drawing.
            layer.requestDisplay(force: true)
            await WindowlessLayer.drain(renderer)
            try #require(successes.withLock { $0 } >= 2, "native FBO must yield two attributable presentations")
            for divisor: Int64 in [1, 1_000] {
                clock.resetRecords()
                let target = clock.now + 80_000_000
                clock.frame(rawTarget: target / divisor)
                layer.requestDisplay(force: true)
                await WindowlessLayer.drain(renderer)
                let alarm = try #require(clock.alarms.last)
                #expect(alarm.duration == 68_000_000 && clock.draws.isEmpty)
                clock.advance(67_000_000)
                alarm.deliver()
                await WindowlessLayer.drain(renderer)
                let residual = try #require(clock.alarms.last)
                #expect(residual.duration == 1_000_000 && clock.draws.isEmpty, "an early timer must recheck the target")
                clock.advance(1_000_000); residual.deliver()
                await WindowlessLayer.drain(renderer)
                #expect(clock.draws.count == 1 && clock.now == target)
            }
            clock.resetRecords()
            clock.frame(rawTarget: clock.now + 9_000_000_000)
            layer.requestDisplay(force: true)
            await WindowlessLayer.drain(renderer)
            let capped = try #require(clock.alarms.last)
            #expect(capped.duration == 138_000_000 && clock.draws.isEmpty)
            clock.advance(capped.duration); capped.deliver()
            await WindowlessLayer.drain(renderer)
            #expect(clock.draws.count == 1, "a far target must not reschedule itself forever")
            await backend.close()
        } catch { await backend.close(); throw error }
    }

    @MainActor @Test func sixtySizesDuringPlaybackCoalesceAndTheLastSizeKeepsPlaying() async throws {
        let movie = try await HEVCFixture.url()
        let backend = try MPVBackend(configuration: .init(audioEnabled: false, renderMode: .openGL))
        struct Capture: Sendable {
            var arm = false, held = false, escape = false
            var beforeFinal = 0, finalFrames = 0
        }
        let capture = OSAllocatedUnfairLock(initialState: Capture())
        let entered = DispatchSemaphore(value: 0), open = DispatchSemaphore(value: 0)
        let twoFinalFrames = DispatchSemaphore(value: 0)
        var live = MPVDisplayEnvironment()
        // Keep the real clock, one-shot timer, native callbacks, actual decoding,
        // CGL renderer and swap reports. Only the window drawable is substituted.
        live.drawable = { layer, w, h in
            let hold = capture.withLock { s in
                guard s.arm && !s.held else { return false }
                s.held = true; return true
            }
            if hold {
                entered.signal()
                if open.wait(timeout: .now() + 5) != .success { capture.withLock { $0.escape = true } }
            }
            guard WindowlessLayer.submit(layer, w, h) else { return }
            let reached = capture.withLock { s in
                guard s.held else { return false }
                if w == 220 && h == 150 {
                    s.finalFrames += 1; return s.finalFrames == 2
                }
                if s.finalFrames == 0 { s.beforeFinal += 1 }
                return false
            }
            if reached { twoFinalFrames.signal() }
        }
        let layer = MPVVideoLayer(renderer: backend.renderer, environment: live)
        layer.contentsScale = 1
        layer.bounds = CGRect(x: 0, y: 0, width: 160, height: 90)
        do {
            try await backend.setProperty("loop-file", string: "inf")
            try await backend.load(url: movie, autoplay: true)
            try await backend.waitUntilReady()
            capture.withLock { $0.arm = true }
            layer.requestDisplay(force: true)
            try #require(entered.wait(timeout: .now() + 8) == .success, "a real playing native surface did not enter rendering")
            for step in 1...60 {
                layer.bounds = CGRect(x: 0, y: 0, width: 160 + step, height: 90 + step)
                layer.display() // the CA callback which arrives while bounds are changing
            }
            #expect(!capture.withLock { $0.escape }, "sixty resizes waited for the in-flight frame")
            open.signal()
            try #require(twoFinalFrames.wait(timeout: .now() + 12) == .success, "no continued native playback at the last size")
            #expect(capture.withLock { $0.beforeFinal } < 6, "intermediate sizes must not become sixty drawings")
            #expect(backend.renderer.lastDrawSize.width == 220 && backend.renderer.lastDrawSize.height == 150)
            await backend.close()
        } catch { open.signal(); await backend.close(); throw error }
    }

    @MainActor @Test func pausedGeometryDrawsImmediatelyButIdleAndCopiesDoNot() async throws {
        let movie = try await HEVCFixture.url()
        let backend = try MPVBackend(configuration: .init(audioEnabled: false, renderMode: .openGL))
        let renderer = backend.renderer, clock = LayerTimeline()
        let layer = MPVVideoLayer(renderer: renderer, environment: clock.environment { layer, w, h in
            _ = WindowlessLayer.submit(layer, w, h)
        })
        renderer.setUpdateHandler(nil)
        do {
            try await backend.load(url: movie, autoplay: false)
            try await backend.waitUntilReady()
            await WindowlessLayer.drain(renderer); clock.resetRecords()
            layer.contentsScale = 1
            layer.bounds = CGRect(x: 0, y: 0, width: 111, height: 71)
            await WindowlessLayer.drain(renderer)
            #expect(clock.draws == [LayerPixels(width: 111, height: 71)])
            #expect(renderer.lastDrawSize.width == 111 && renderer.lastDrawSize.height == 71)
            #expect(clock.alarms.isEmpty)
            let revision = renderer.frameRevision(), skipped = renderer.metrics().intentionallySkippedFrames
            let copy = MPVVideoLayer(layer: layer)
            let ctx = try #require(renderer.context), pf = try #require(renderer.pixelFormat)
            copy.bounds = CGRect(x: 0, y: 0, width: 99, height: 77)
            copy.display(); copy.requestDisplay(force: true)
            #expect(!copy.canDraw(inCGLContext: ctx, pixelFormat: pf, forLayerTime: 0, displayTime: nil))
            copy.draw(inCGLContext: ctx, pixelFormat: pf, forLayerTime: 0, displayTime: nil)
            #expect(!copy.finishDisplayPass())
            layer.requestDisplay() // an empty native wake is not a draw
            await WindowlessLayer.drain(renderer)
            #expect(clock.draws.count == 1 && clock.alarms.isEmpty)
            #expect(renderer.frameRevision() == revision && renderer.metrics().intentionallySkippedFrames == skipped)
            await backend.close()
        } catch { await backend.close(); throw error }
    }

    @MainActor @Test func viewportMismatchCorrectsOnceAndReplacingALayerRetiresItsAlarm() async throws {
        let movie = try await HEVCFixture.url()
        let backend = try MPVBackend(configuration: .init(audioEnabled: false, renderMode: .openGL))
        let renderer = backend.renderer, clock = LayerTimeline()
        let committedSize = OSAllocatedUnfairLock(initialState: LayerPixels(width: 100, height: 70))
        let firstPassDone = DispatchSemaphore(value: 0)
        let signalOnPass = OSAllocatedUnfairLock(initialState: false)
        let old = MPVVideoLayer(renderer: renderer, environment: clock.environment { layer, _, _ in
            let size = committedSize.withLock { $0 }
            _ = WindowlessLayer.submit(layer, size.width, size.height)
            let shouldSignal = signalOnPass.withLock { flag -> Bool in
                let value = flag; flag = false; return value
            }
            if shouldSignal { firstPassDone.signal() }
        })
        renderer.setUpdateHandler(nil)
        func commitOnMainRunLoop(to nextSize: LayerPixels) {
            let activities = CFRunLoopActivity.beforeWaiting.rawValue | CFRunLoopActivity.exit.rawValue
            // Model Core Animation's own order-2_000_000 main-run-loop transaction commit.
            let caProbe = CFRunLoopObserverCreateWithHandler(kCFAllocatorDefault, activities, false, 2_000_000) { _, _ in
                committedSize.withLock { $0 = nextSize }
            }
            if let caProbe {
                CFRunLoopAddObserver(CFRunLoopGetMain(), caProbe, .commonModes)
                CFRunLoopRunInMode(.defaultMode, 0, false)
                CFRunLoopObserverInvalidate(caProbe)
            }
        }
        do {
            try await backend.load(url: movie, autoplay: false)
            try await backend.waitUntilReady()
            await WindowlessLayer.drain(renderer)
            clock.resetRecords()

            // Resize while the transaction carrying (101, 70) has NOT yet committed:
            // displayQueue sees the stale (100, 70) drawable on the initial pass.
            signalOnPass.withLock { $0 = true }
            old.bounds = CGRect(x: 0, y: 0, width: 101, height: 70)
            try #require(firstPassDone.wait(timeout: .now() + 8) == .success)
            // Drain any immediate displayQueue work synchronously before committing the transaction.
            let preCommitDrain = DispatchSemaphore(value: 0)
            renderer.displayQueue.async {
                renderer.displayQueue.async { preCommitDrain.signal() }
            }
            try #require(preCommitDrain.wait(timeout: .now() + 8) == .success)
            #expect(clock.draws.count == 1, "no follow-up may start before the transaction with (101, 70) commits")
            #expect(renderer.lastDrawSize.width == 100 && renderer.lastDrawSize.height == 70)

            // Commit the transaction at CA's order (2_000_000); follow-up must run after it and draw (101, 70).
            commitOnMainRunLoop(to: LayerPixels(width: 101, height: 70))
            await WindowlessLayer.drain(renderer)
            #expect(clock.draws.count == 2, "exactly one post-commit follow-up draws the new size")
            #expect(renderer.lastDrawSize.width == 101 && renderer.lastDrawSize.height == 70,
                    "while paused the last drawing must have the last size (101x70)")

            // Second geometry: (103, 71), initially meeting stale (101, 70) before commit.
            signalOnPass.withLock { $0 = true }
            old.bounds = CGRect(x: 0, y: 0, width: 103, height: 71)
            try #require(firstPassDone.wait(timeout: .now() + 8) == .success)
            let preCommitDrain2 = DispatchSemaphore(value: 0)
            renderer.displayQueue.async {
                renderer.displayQueue.async { preCommitDrain2.signal() }
            }
            try #require(preCommitDrain2.wait(timeout: .now() + 8) == .success)
            #expect(clock.draws.count == 3, "no premature follow-up for the second geometry before commit")
            commitOnMainRunLoop(to: LayerPixels(width: 103, height: 71))
            await WindowlessLayer.drain(renderer)
            #expect(clock.draws.count == 4, "a new geometry is entitled to its own post-commit follow-up")
            #expect(renderer.lastDrawSize.width == 103 && renderer.lastDrawSize.height == 71)

            // No extra drawing when the size was already right before commit.
            committedSize.withLock { $0 = LayerPixels(width: 107, height: 73) }
            old.bounds = CGRect(x: 0, y: 0, width: 107, height: 73)
            await WindowlessLayer.drain(renderer)
            commitOnMainRunLoop(to: LayerPixels(width: 107, height: 73))
            await WindowlessLayer.drain(renderer)
            #expect(clock.draws.count == 5, "no follow-up draw when the drawable already had the right size")
            #expect(renderer.lastDrawSize.width == 107 && renderer.lastDrawSize.height == 73)

            // Replacing a layer retires its armed presentation alarm.
            clock.frame(rawTarget: clock.now + 90_000_000)
            old.requestDisplay()
            await WindowlessLayer.drain(renderer)
            let stale = try #require(clock.alarms.last)
            let currentClock = LayerTimeline()
            let current = MPVVideoLayer(renderer: renderer, environment: currentClock.environment())
            renderer.setUpdateHandler(nil)
            await WindowlessLayer.drain(renderer)
            #expect(stale.cancelled)
            stale.deliver(); old.display()
            current.requestDisplay(force: true)
            await WindowlessLayer.drain(renderer)
            #expect(clock.draws.count == 5 && currentClock.draws.count == 1)
            await backend.close()
        } catch { await backend.close(); throw error }
    }

    @MainActor @Test func canDrawDecidesDueAndDrawAlwaysRenders() async throws {
        // Part 1: deterministic gap between the look in serviceDisplayRequest and real canDraw/draw.
        let movie = try await HEVCFixture.url()
        let backend = try MPVBackend(configuration: .init(audioEnabled: false, renderMode: .openGL))
        let renderer = backend.renderer, clock = LayerTimeline()
        struct PassRecord: Sendable {
            var canDraw: Bool
            var drewPixels: Bool
            var width: Int
            var height: Int
        }
        struct Control: Sendable {
            var injectFutureBeforeCanDraw = false
            var passes: [PassRecord] = []
        }
        let control = OSAllocatedUnfairLock(initialState: Control())
        var env = clock.environment()
        env.drawable = { layer, w, h in
            let shouldInject = control.withLock { s -> Bool in
                let value = s.injectFutureBeforeCanDraw
                s.injectFutureBeforeCanDraw = false
                return value
            }
            if shouldInject {
                // Simulate mpv queueing a not-yet-due frame after the pre-pass look and before canDraw.
                clock.frame(rawTarget: clock.now + 80_000_000)
            }
            let outcome = WindowlessLayer.driveCA(layer, w, h)
            control.withLock {
                $0.passes.append(PassRecord(canDraw: outcome.canDraw, drewPixels: outcome.drewPixels, width: w, height: h))
            }
        }
        let layer = MPVVideoLayer(renderer: renderer, environment: env)
        renderer.setUpdateHandler(nil)
        do {
            try await backend.load(url: movie, autoplay: false)
            try await backend.waitUntilReady()
            await WindowlessLayer.drain(renderer)
            clock.resetRecords()
            control.withLock { $0.passes.removeAll(); $0.injectFutureBeforeCanDraw = true }
            layer.contentsScale = 1
            layer.bounds = CGRect(x: 0, y: 0, width: 120, height: 80)
            await WindowlessLayer.drain(renderer)
            let firstPasses = control.withLock { $0.passes }
            #expect(firstPasses.count == 1 && !firstPasses[0].canDraw && !firstPasses[0].drewPixels,
                    "a frame queued between the look and canDraw must cause canDraw to return false with no drawing")
            let keptAlarm = try #require(clock.alarms.last, "declining in canDraw must arm the presentation alarm")
            #expect(keptAlarm.duration == 80_000_000)

            // Prove the forced request was retained even if no queued frame remains when the alarm fires.
            clock.advance(80_000_000)
            clock.consumed()
            keptAlarm.deliver()
            await WindowlessLayer.drain(renderer)
            let afterKept = control.withLock { $0.passes }
            #expect(afterKept.count == 2 && afterKept[1].canDraw && afterKept[1].drewPixels,
                    "the force must be preserved across a canDraw deferral")
            #expect(afterKept[1].width == 120 && afterKept[1].height == 80)
            #expect(renderer.lastDrawSize.width == 120 && renderer.lastDrawSize.height == 80)

            // Repeat with a newer size published while the alarm is armed: afterwards exactly one draw with newest size.
            clock.resetRecords()
            control.withLock { $0.passes.removeAll(); $0.injectFutureBeforeCanDraw = true }
            layer.bounds = CGRect(x: 0, y: 0, width: 140, height: 90)
            await WindowlessLayer.drain(renderer)
            let resizeAlarm = try #require(clock.alarms.last)
            #expect(control.withLock { $0.passes.filter(\.canDraw).isEmpty })
            layer.bounds = CGRect(x: 0, y: 0, width: 180, height: 110)
            await WindowlessLayer.drain(renderer)
            #expect(control.withLock { $0.passes.filter(\.canDraw).isEmpty }, "no early drawing before the armed target")
            clock.advance(80_000_000)
            clock.consumed()
            resizeAlarm.deliver()
            await WindowlessLayer.drain(renderer)
            let drawn = control.withLock { $0.passes.filter(\.canDraw) }
            #expect(drawn.count == 1, "afterwards there must be exactly one drawing")
            if let only = drawn.first {
                #expect(only.drewPixels && only.width == 180 && only.height == 110)
            }
            #expect(renderer.lastDrawSize.width == 180 && renderer.lastDrawSize.height == 110)
            await backend.close()
        } catch { await backend.close(); throw error }

        // Part 2: real playing libmpv frame with wait > 0 proves both real-timing canDraw deferral
        // and that once canDraw returns true, draw always renders into the FBO (never an untouched buffer).
        let folder = try ArtworkTestSupport.scratchFolder("e1-real-playing")
        defer { try? FileManager.default.removeItem(at: folder) }
        let playingClip = try await ArtworkTestSupport.makeVideo(at: folder.appendingPathComponent("星环战记.mkv"), seconds: 4, size: "160x120")
        let liveBackend = try MPVBackend(configuration: .init(audioEnabled: false, renderMode: .openGL, hardwareDecoding: false))
        let liveRenderer = liveBackend.renderer
        let updates = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
        let endTask = Task {
            for await snapshot in await liveBackend.snapshots() where [.ended, .closed, .failed].contains(snapshot.state) {
                updates.continuation.finish(); return
            }
        }
        defer { endTask.cancel(); updates.continuation.finish() }
        liveRenderer.setUpdateHandler { updates.continuation.yield(()) }
        do {
            try await liveBackend.setProperty("video-sync", string: "audio")
            try await liveBackend.setProperty("video-timing-offset", double: 0.15)
            try await liveBackend.load(url: playingClip, autoplay: true)
            var foundTimedFrame = false
            for await _ in updates.stream {
                let t = liveRenderer.displayTiming()
                if t.needsDisplay && t.wait > 30_000_000 {
                    foundTimedFrame = true; break
                }
                if liveRenderer.needsFrame() { liveRenderer.skip() }
            }
            try #require(foundTimedFrame, "expected a real playing libmpv frame with future target time")

            // 2a: Pre-pass look sees no wait, then real displayTiming inside canDraw sees the live wait > 0.
            let lookCount = OSAllocatedUnfairLock(initialState: 0)
            let livePasses = OSAllocatedUnfairLock(initialState: [PassRecord]())
            let liveAlarms = OSAllocatedUnfairLock(initialState: [ManualLayerAlarm]())
            var liveEnv = MPVDisplayEnvironment()
            liveEnv.timing = { r in
                let call = lookCount.withLock { c -> Int in c += 1; return c }
                return call == 1 ? (false, 0) : r.displayTiming()
            }
            liveEnv.alarm = { queue, delay, fire in
                let alarm = ManualLayerAlarm(queue, delay, fire)
                liveAlarms.withLock { $0.append(alarm) }
                return alarm
            }
            liveEnv.drawable = { l, w, h in
                let outcome = WindowlessLayer.driveCA(l, w, h)
                livePasses.withLock { $0.append(PassRecord(canDraw: outcome.canDraw, drewPixels: outcome.drewPixels, width: w, height: h)) }
            }
            let liveLayer = MPVVideoLayer(renderer: liveRenderer, environment: liveEnv)
            liveRenderer.setUpdateHandler(nil)
            liveLayer.contentsScale = 1
            liveLayer.bounds = CGRect(x: 0, y: 0, width: 128, height: 72)
            await WindowlessLayer.drain(liveRenderer)
            let realDefer = livePasses.withLock { $0 }
            #expect(realDefer.count == 1 && !realDefer[0].canDraw && !realDefer[0].drewPixels,
                    "real canDraw must reject a not-yet-due live libmpv frame instead of entering draw with an untouched FBO")
            #expect(!liveAlarms.withLock { $0 }.isEmpty, "declining in canDraw must arm an alarm")

            // 2b: If canDraw already said yes (0 wait) while a live future frame is queued in libmpv,
            // draw must still render pixels into the FBO rather than returning an untouched sentinel buffer.
            try #require(liveRenderer.displayTiming().wait > 0)
            do {
                var renderEnv = MPVDisplayEnvironment()
                let renderPasses = OSAllocatedUnfairLock(initialState: [PassRecord]())
                renderEnv.timing = { _ in
                    renderPasses.withLock { $0.isEmpty ? (true, 0) : (false, 0) }
                }
                renderEnv.alarm = { queue, delay, fire in ManualLayerAlarm(queue, delay, fire) }
                renderEnv.drawable = { l, w, h in
                    let outcome = WindowlessLayer.driveCA(l, w, h)
                    renderPasses.withLock { $0.append(PassRecord(canDraw: outcome.canDraw, drewPixels: outcome.drewPixels, width: w, height: h)) }
                }
                let renderLayer = MPVVideoLayer(renderer: liveRenderer, environment: renderEnv)
                liveRenderer.setUpdateHandler(nil)
                renderLayer.contentsScale = 1
                renderLayer.bounds = CGRect(x: 0, y: 0, width: 128, height: 72)
                await WindowlessLayer.drain(liveRenderer)
                let afterYes = renderPasses.withLock { $0 }
                #expect(afterYes.count == 1 && afterYes[0].canDraw && afterYes[0].drewPixels,
                        "once canDraw returns true, draw must always render into the FBO and never leave it untouched")
            }
            liveRenderer.setUpdateHandler(nil)
            await liveBackend.close()
        } catch {
            liveRenderer.setUpdateHandler(nil)
            await liveBackend.close(); throw error
        }
    }

    @MainActor @Test func postCommitFollowUpWaitsForReleasedCommitAndRetiresCleanly() async throws {
        let movie = try await HEVCFixture.url()
        let backend = try MPVBackend(configuration: .init(audioEnabled: false, renderMode: .openGL))
        let renderer = backend.renderer, clock = LayerTimeline()
        let committedSize = OSAllocatedUnfairLock(initialState: LayerPixels(width: 100, height: 70))
        let observers = OSAllocatedUnfairLock(initialState: [ManualCommitObserver]())
        var env = clock.environment { layer, _, _ in
            let size = committedSize.withLock { $0 }
            _ = WindowlessLayer.submit(layer, size.width, size.height)
        }
        env.afterCommit = { fire in
            let observer = ManualCommitObserver(fire)
            observers.withLock { $0.append(observer) }
            return observer
        }
        let layer = MPVVideoLayer(renderer: renderer, environment: env)
        renderer.setUpdateHandler(nil)
        do {
            try await backend.load(url: movie, autoplay: false)
            try await backend.waitUntilReady()
            await WindowlessLayer.drain(renderer)
            clock.resetRecords()
            observers.withLock { $0.removeAll() }

            // Multiple resizes before commit keep at most one commit observer outstanding
            // and never start a follow-up before the test releases the commit.
            layer.contentsScale = 1
            layer.bounds = CGRect(x: 0, y: 0, width: 101, height: 70)
            await WindowlessLayer.drain(renderer)
            #expect(clock.draws.count == 1 && renderer.lastDrawSize == (100, 70))
            layer.bounds = CGRect(x: 0, y: 0, width: 105, height: 72)
            await WindowlessLayer.drain(renderer)
            #expect(clock.draws.count == 2 && renderer.lastDrawSize == (100, 70))
            layer.requestDisplay() // non-forced wake before commit must not spend the follow-up
            await WindowlessLayer.drain(renderer)
            #expect(clock.draws.count == 2)
            let pending1 = observers.withLock { $0 }
            #expect(pending1.count == 1 && !pending1[0].cancelled, "at most one commit observer outstanding")

            // Release the commit with the latest committed size (105, 72): follow-up draws it once.
            committedSize.withLock { $0 = LayerPixels(width: 105, height: 72) }
            pending1[0].release()
            await WindowlessLayer.drain(renderer)
            #expect(clock.draws.count == 3)
            #expect(renderer.lastDrawSize == (105, 72), "paused last drawing must have the last size")

            // No drawing when the size was already right before the commit is released.
            committedSize.withLock { $0 = LayerPixels(width: 112, height: 76) }
            layer.bounds = CGRect(x: 0, y: 0, width: 112, height: 76)
            await WindowlessLayer.drain(renderer)
            #expect(clock.draws.count == 4 && renderer.lastDrawSize == (112, 76))
            let pending2 = try #require(observers.withLock { $0.last })
            pending2.release()
            await WindowlessLayer.drain(renderer)
            #expect(clock.draws.count == 4, "no follow-up draw when the last drawing already had that size")

            // At most one follow-up per geometry even if the drawable stays stale after commit.
            layer.bounds = CGRect(x: 0, y: 0, width: 116, height: 78)
            await WindowlessLayer.drain(renderer)
            #expect(clock.draws.count == 5 && renderer.lastDrawSize == (112, 76))
            let pending3 = try #require(observers.withLock { $0.last })
            pending3.release()
            await WindowlessLayer.drain(renderer)
            #expect(clock.draws.count == 6, "one follow-up after commit")
            layer.requestDisplay()
            await WindowlessLayer.drain(renderer)
            #expect(clock.draws.count == 6, "at most one follow-up per geometry after commit")

            // Retiring the layer with a follow-up outstanding removes the observer and ignores stale delivery.
            layer.bounds = CGRect(x: 0, y: 0, width: 120, height: 80)
            await WindowlessLayer.drain(renderer)
            #expect(clock.draws.count == 7)
            let outstanding = try #require(observers.withLock { $0.last })
            #expect(!outstanding.cancelled)
            await backend.close()
            #expect(outstanding.cancelled, "retiring the layer must cancel an outstanding post-commit observer")
            committedSize.withLock { $0 = LayerPixels(width: 120, height: 80) }
            outstanding.release()
            await WindowlessLayer.drain(renderer)
            #expect(clock.draws.count == 7, "a retired layer must not draw after an outstanding commit fires")
        } catch { await backend.close(); throw error }
    }

    @MainActor @Test func firstPassDoesNotSetLeadAndLeadCapsAndDecays() async throws {
        let movie = try await HEVCFixture.url()
        let backend = try MPVBackend(configuration: .init(audioEnabled: false, renderMode: .openGL))
        let renderer = backend.renderer, clock = LayerTimeline()
        let drawDuration = OSAllocatedUnfairLock(initialState: Int64(60_000_000))
        var env = clock.environment { layer, w, h in
            if WindowlessLayer.submit(layer, w, h) {
                clock.advance(drawDuration.withLock { $0 })
                clock.consumed()
            }
        }
        env.afterCommit = { ManualCommitObserver($0) }
        let layer = MPVVideoLayer(renderer: renderer, environment: env)
        renderer.setUpdateHandler(nil)
        do {
            try await backend.load(url: movie, autoplay: false)
            try await backend.waitUntilReady()
            await WindowlessLayer.drain(renderer)
            clock.resetRecords()

            // First pass (60 ms shader compile / buffer creation): must NOT set lead.
            layer.contentsScale = 1
            layer.bounds = CGRect(x: 0, y: 0, width: 80, height: 48)
            await WindowlessLayer.drain(renderer)
            try #require(clock.draws.count == 1)

            clock.frame(rawTarget: clock.now + 80_000_000)
            layer.requestDisplay(force: true)
            await WindowlessLayer.drain(renderer)
            let alarm1 = try #require(clock.alarms.last)
            #expect(alarm1.duration == 80_000_000, "first drawing must not set lead (lead must stay 0)")

            // Second pass (50 ms slow draw): first lead sample is taken here and capped at 25 ms.
            drawDuration.withLock { $0 = 50_000_000 }
            clock.advance(alarm1.duration)
            alarm1.deliver()
            await WindowlessLayer.drain(renderer)
            try #require(clock.draws.count == 2)

            clock.frame(rawTarget: clock.now + 80_000_000)
            layer.requestDisplay(force: true)
            await WindowlessLayer.drain(renderer)
            let alarm2 = try #require(clock.alarms.last)
            #expect(alarm2.duration == 55_000_000, "second drawing sets lead, capped at 25 ms")

            // Third pass (5 ms fast draw): lead smooths down (3*25 + 5)/4 = 20 ms.
            drawDuration.withLock { $0 = 5_000_000 }
            clock.advance(alarm2.duration)
            alarm2.deliver()
            await WindowlessLayer.drain(renderer)
            try #require(clock.draws.count == 3)

            clock.frame(rawTarget: clock.now + 80_000_000)
            layer.requestDisplay(force: true)
            await WindowlessLayer.drain(renderer)
            let alarm3 = try #require(clock.alarms.last)
            #expect(alarm3.duration == 60_000_000, "fast drawing must decay lead from 25 ms to 20 ms")

            // Fourth pass (4 ms fast draw): lead smooths down (3*20 + 4)/4 = 16 ms.
            drawDuration.withLock { $0 = 4_000_000 }
            clock.advance(alarm3.duration)
            alarm3.deliver()
            await WindowlessLayer.drain(renderer)
            try #require(clock.draws.count == 4)

            clock.frame(rawTarget: clock.now + 80_000_000)
            layer.requestDisplay(force: true)
            await WindowlessLayer.drain(renderer)
            let alarm4 = try #require(clock.alarms.last)
            #expect(alarm4.duration == 64_000_000, "subsequent fast drawing must decay lead from 20 ms to 16 ms")

            await backend.close()
        } catch { await backend.close(); throw error }
    }

    @MainActor @Test func pausedWithLiveTimingDrawsOnceWithoutArmingAnAlarm() async throws {
        let movie = try await HEVCFixture.url()
        let backend = try MPVBackend(configuration: .init(audioEnabled: false, renderMode: .openGL))
        let renderer = backend.renderer
        let alarms = OSAllocatedUnfairLock(initialState: [ManualLayerAlarm]())
        let commits = OSAllocatedUnfairLock(initialState: [ManualCommitObserver]())
        let draws = OSAllocatedUnfairLock(initialState: 0)
        // Keep the live displayTiming() (not replaced by LayerTimeline).
        var live = MPVDisplayEnvironment()
        live.alarm = { queue, delay, fire in
            let alarm = ManualLayerAlarm(queue, delay, fire)
            alarms.withLock { $0.append(alarm) }
            return alarm
        }
        live.afterCommit = { fire in
            let observer = ManualCommitObserver(fire)
            commits.withLock { $0.append(observer) }
            return observer
        }
        live.drawable = { layer, w, h in
            if WindowlessLayer.submit(layer, w, h) {
                draws.withLock { $0 += 1 }
            }
        }
        let layer = MPVVideoLayer(renderer: renderer, environment: live)
        renderer.setUpdateHandler(nil)
        do {
            try await backend.load(url: movie, autoplay: false)
            try await backend.waitUntilReady()
            await WindowlessLayer.drain(renderer)
            alarms.withLock { $0.removeAll() }
            commits.withLock { $0.removeAll() }
            draws.withLock { $0 = 0 }

            layer.contentsScale = 1
            layer.bounds = CGRect(x: 0, y: 0, width: 124, height: 74)
            await WindowlessLayer.drain(renderer)
            if let commit = commits.withLock({ $0.last }) {
                commit.release()
                await WindowlessLayer.drain(renderer)
            }
            #expect(alarms.withLock { $0 }.isEmpty, "paused live timing must not arm a presentation alarm")
            #expect(draws.withLock { $0 } == 1, "paused resize with matching size must produce exactly one drawing")
            #expect(renderer.lastDrawSize == (124, 74))

            layer.requestDisplay()
            await WindowlessLayer.drain(renderer)
            #expect(alarms.withLock { $0 }.isEmpty)
            #expect(draws.withLock { $0 } == 1)
            await backend.close()
        } catch { await backend.close(); throw error }
    }

    @MainActor @Test func displayResampleReportsZeroWaitAndDrawsWithoutArmingAnAlarm() async throws {
        let folder = try ArtworkTestSupport.scratchFolder("display-resample-live")
        defer { try? FileManager.default.removeItem(at: folder) }
        let movie = try await ArtworkTestSupport.makeVideo(at: folder.appendingPathComponent("晴空物语.mkv"), seconds: 4, size: "160x120")
        let backend = try MPVBackend(configuration: .init(audioEnabled: false, renderMode: .openGL, hardwareDecoding: false))
        let renderer = backend.renderer
        struct State: Sendable {
            var maxWait: Int64 = 0
            var drawn = 0
            var signaled = false
        }
        let state = OSAllocatedUnfairLock(initialState: State())
        let alarms = OSAllocatedUnfairLock(initialState: [ManualLayerAlarm]())
        let enoughDraws = DispatchSemaphore(value: 0)
        var live = MPVDisplayEnvironment()
        live.timing = { r in
            let timing = r.displayTiming()
            state.withLock { if timing.wait > $0.maxWait { $0.maxWait = timing.wait } }
            return timing
        }
        live.alarm = { queue, delay, fire in
            let alarm = ManualLayerAlarm(queue, delay, fire)
            alarms.withLock { $0.append(alarm) }
            return alarm
        }
        live.drawable = { layer, w, h in
            guard WindowlessLayer.submit(layer, w, h) else { return }
            let hit = state.withLock { s -> Bool in
                s.drawn += 1
                guard !s.signaled && s.drawn >= 4 else { return false }
                s.signaled = true; return true
            }
            if hit { enoughDraws.signal() }
        }
        let layer = MPVVideoLayer(renderer: renderer, environment: live)
        layer.contentsScale = 1
        layer.bounds = CGRect(x: 0, y: 0, width: 120, height: 72)
        do {
            // vo=libmpv has no window display link, so display-fps-override activates display-resample
            // (matching PlaybackAdvancedMedia.applyInterpolation) instead of silently falling back to audio sync.
            try await backend.setProperty("display-fps-override", double: 60)
            try await backend.setProperty("video-sync", string: "display-resample")
            try await backend.setProperty("video-timing-offset", double: 0.15)
            try await backend.setProperty("loop-file", string: "inf")
            try await backend.load(url: movie, autoplay: true)
            try #require(enoughDraws.wait(timeout: .now() + 12) == .success, "display-resample did not render four live frames")
            let displaySyncActive = try await backend.propertyFlag("display-sync-active")
            #expect(displaySyncActive == true, "mpv must actually have display-resample active")
            let recorded = state.withLock { $0 }
            #expect(recorded.drawn >= 4)
            #expect(recorded.maxWait == 0, "display-resample must report zero wait")
            #expect(alarms.withLock { $0 }.isEmpty, "display-resample must not arm a presentation wait alarm")
            await backend.close()
        } catch { await backend.close(); throw error }
    }

    @MainActor @Test func repeatedOffscreenReadsBesideAPlayingLayerDoNotStopLayerFrames() async throws {
        let movie = try await HEVCFixture.url()
        let backend = try MPVBackend(configuration: .init(audioEnabled: false, renderMode: .openGL))
        let renderer = backend.renderer
        struct Progress: Sendable {
            var initialDraws = 0
            var initialSignaled = false
            var readsStarted = false
            var readsFinished = false
            var drawsDuringReads = 0
            var drawsAfterReads = 0
            var afterSignaled = false
            var stop = false
        }
        let progress = OSAllocatedUnfairLock(initialState: Progress())
        let initialReady = DispatchSemaphore(value: 0)
        let frameTick = DispatchSemaphore(value: 0)
        let readsDone = DispatchSemaphore(value: 0)
        let postReadReady = DispatchSemaphore(value: 0)
        var live = MPVDisplayEnvironment()
        live.drawable = { layer, w, h in
            guard WindowlessLayer.submit(layer, w, h) else { return }
            var fireInitial = false, fireTick = false, firePost = false
            progress.withLock { p in
                p.initialDraws += 1
                if !p.initialSignaled && p.initialDraws >= 2 {
                    p.initialSignaled = true; fireInitial = true
                }
                if p.readsStarted && !p.readsFinished {
                    p.drawsDuringReads += 1; fireTick = true
                }
                if p.readsFinished {
                    p.drawsAfterReads += 1
                    if !p.afterSignaled && p.drawsAfterReads >= 3 {
                        p.afterSignaled = true; firePost = true
                    }
                }
            }
            if fireInitial { initialReady.signal() }
            if fireTick { frameTick.signal() }
            if firePost { postReadReady.signal() }
        }
        let layer = MPVVideoLayer(renderer: renderer, environment: live)
        layer.contentsScale = 1
        layer.bounds = CGRect(x: 0, y: 0, width: 160, height: 90)
        do {
            try await backend.setProperty("loop-file", string: "inf")
            try await backend.load(url: movie, autoplay: true)
            try await backend.waitUntilReady()
            try #require(initialReady.wait(timeout: .now() + 12) == .success, "playing layer did not deliver initial frames")

            struct ReadSummary: Sendable {
                var count = 0
                var allValid = true
                var allRestoredCGL = true
            }
            let summary = OSAllocatedUnfairLock(initialState: ReadSummary())
            progress.withLock { $0.readsStarted = true }
            DispatchQueue(label: "app.flayer.test.pip-repeated-reads").async {
                func performOneRead() {
                    let caller = CGLGetCurrentContext()
                    let frame = try? renderer.readFrame(width: 160, height: 90)
                    let restored = CGLGetCurrentContext() == caller
                    let valid = frame.map { f in
                        f.rgba.count == 160 * 90 * 4 && f.rgba.contains { $0 > 20 && $0 < 230 }
                    } ?? false
                    summary.withLock { s in
                        s.count += 1
                        s.allValid = s.allValid && valid
                        s.allRestoredCGL = s.allRestoredCGL && restored
                    }
                }
                // Four burst reads overlapping active playback, then eight reads interleaved with layer frames.
                for _ in 0..<4 {
                    if progress.withLock({ $0.stop }) { break }
                    performOneRead()
                }
                for _ in 0..<8 {
                    if progress.withLock({ $0.stop }) { break }
                    guard frameTick.wait(timeout: .now() + 12) == .success else { break }
                    if progress.withLock({ $0.stop }) { break }
                    performOneRead()
                }
                progress.withLock { $0.readsFinished = true }
                readsDone.signal()
            }

            try #require(readsDone.wait(timeout: .now() + 15) == .success, "repeated PiP offscreen reads stalled")
            try #require(postReadReady.wait(timeout: .now() + 12) == .success, "playing layer stopped getting frames after offscreen reads")
            let reads = summary.withLock { $0 }
            let layerProgress = progress.withLock { $0 }
            #expect(reads.count == 12 && reads.allValid && reads.allRestoredCGL,
                    "all 12 offscreen reads must return valid coloured frames and restore CGL")
            #expect(layerProgress.drawsDuringReads >= 8, "the playing layer must keep getting frames beside repeated reads")
            #expect(layerProgress.drawsAfterReads >= 3, "the playing layer must keep getting frames after reads complete")
            await backend.close()
        } catch {
            progress.withLock { $0.stop = true }
            for _ in 0..<12 { frameTick.signal() }
            await backend.close(); throw error
        }
    }

    @MainActor @Test func resizeInsideMainRunLoopCommitObserverWakesFollowUpBeforeLateTimer() async throws {
        let movie = try await HEVCFixture.url()
        let backend = try MPVBackend(configuration: .init(audioEnabled: false, renderMode: .openGL))
        let renderer = backend.renderer
        let committedSize = OSAllocatedUnfairLock(initialState: LayerPixels(width: 100, height: 70))
        struct EventLog: Sendable {
            var sawInitial = false
            var loopActive = false
            var log: [String] = []
        }
        let events = OSAllocatedUnfairLock(initialState: EventLog())
        let initialDrawDone = DispatchSemaphore(value: 0)
        // Use the shipped MPVMainRunLoopCommitObserver (default afterCommit) with live paused timing.
        var env = MPVDisplayEnvironment()
        env.drawable = { layer, _, _ in
            let size = committedSize.withLock { $0 }
            guard WindowlessLayer.submit(layer, size.width, size.height) else { return }
            var signalInitial = false
            var stopLoop = false
            events.withLock { s in
                s.log.append("draw-\(size.width)x\(size.height)")
                if !s.sawInitial && size == LayerPixels(width: 100, height: 70) {
                    s.sawInitial = true
                    signalInitial = true
                }
                if size == LayerPixels(width: 101, height: 70), s.loopActive {
                    s.loopActive = false
                    stopLoop = true
                }
            }
            if signalInitial { initialDrawDone.signal() }
            if stopLoop { CFRunLoopStop(CFRunLoopGetMain()) }
        }
        let layer = MPVVideoLayer(renderer: renderer, environment: env)
        renderer.setUpdateHandler(nil)
        do {
            try await backend.load(url: movie, autoplay: false)
            try await backend.waitUntilReady()
            layer.contentsScale = 1
            await WindowlessLayer.drain(renderer)
            CATransaction.flush()
            while CFRunLoopRunInMode(.defaultMode, 0, true) == .handledSource {}
            CFRunLoopRunInMode(.defaultMode, 0, false)
            events.withLock { $0 = EventLog() }

            let mainLoop = CFRunLoopGetMain()
            // The only other source on the main run loop during this bounded run is a late fallback timer.
            let lateTimer = try #require(
                CFRunLoopTimerCreateWithHandler(kCFAllocatorDefault, CFAbsoluteTimeGetCurrent() + 3.0, 0, 0, 0) { _ in
                    let shouldStop = events.withLock { s -> Bool in
                        s.log.append("timer")
                        guard s.loopActive else { return false }
                        s.loopActive = false
                        return true
                    }
                    if shouldStop { CFRunLoopStop(CFRunLoopGetMain()) }
                }
            )
            // Model AppKit/CA running layout inside the order-2_000_000 beforeWaiting commit callout.
            let caCommitObserver = try #require(
                CFRunLoopObserverCreateWithHandler(
                    kCFAllocatorDefault, CFRunLoopActivity.beforeWaiting.rawValue, false, 2_000_000
                ) { observer, _ in
                    events.withLock { $0.log.append("commit-2000000") }
                    layer.bounds = CGRect(x: 0, y: 0, width: 101, height: 70)
                    _ = initialDrawDone.wait(timeout: .now() + 5)
                    committedSize.withLock { $0 = LayerPixels(width: 101, height: 70) }
                    if let observer { CFRunLoopObserverInvalidate(observer) }
                }
            )
            defer {
                events.withLock { $0.loopActive = false }
                CFRunLoopTimerInvalidate(lateTimer)
                CFRunLoopObserverInvalidate(caCommitObserver)
            }
            CFRunLoopAddTimer(mainLoop, lateTimer, .defaultMode)
            CFRunLoopAddObserver(mainLoop, caCommitObserver, .defaultMode)
            events.withLock { $0.loopActive = true }
            CFRunLoopRunInMode(.defaultMode, 5.0, false)
            events.withLock { $0.loopActive = false }
            CFRunLoopTimerInvalidate(lateTimer)
            CFRunLoopObserverInvalidate(caCommitObserver)

            let log = events.withLock { $0.log }
            let commitIndex = log.firstIndex(of: "commit-2000000")
            let staleIndex = log.firstIndex(of: "draw-100x70")
            let followUpIndex = log.firstIndex(of: "draw-101x70")
            let timerIndex = log.firstIndex(of: "timer")
            #expect(commitIndex != nil && staleIndex != nil,
                    "expected initial stale draw during the order-2_000_000 commit callout, events=\(log)")
            #expect(followUpIndex != nil,
                    "follow-up draw must run without waiting for an unrelated main-run-loop wake-up, events=\(log)")
            #expect(timerIndex == nil || (followUpIndex != nil && followUpIndex! < timerIndex!),
                    "follow-up for an in-commit size change must occur before the late timer, events=\(log)")
            #expect(renderer.lastDrawSize == (101, 70))
            await backend.close()
        } catch { await backend.close(); throw error }
    }
}
