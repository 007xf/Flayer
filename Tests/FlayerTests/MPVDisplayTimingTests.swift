import CFlayerMPV
import Foundation
import OpenGL
import OpenGL.GL3
import Testing
@testable import Flayer

@Suite("Native display timing")
struct MPVDisplayTimingTests {
    private static func withRealFBO<T>(renderer: MPVRenderer, width: Int, height: Int,
                                       _ body: (GLint) -> T) throws -> T {
        let ctx = try #require(renderer.context)
        let caller = CGLGetCurrentContext()
        CGLLockContext(ctx)
        defer { CGLSetCurrentContext(caller); CGLUnlockContext(ctx) }
        try #require(CGLSetCurrentContext(ctx) == kCGLNoError)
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
        glRenderbufferStorage(rb, GLenum(GL_RGBA8), GLsizei(width), GLsizei(height))
        glFramebufferRenderbuffer(fb, GLenum(GL_COLOR_ATTACHMENT0), rb, colour)
        try #require(glCheckFramebufferStatus(fb) == GLenum(GL_FRAMEBUFFER_COMPLETE))
        glViewport(0, 0, GLsizei(width), GLsizei(height))
        return body(GLint(bitPattern: fbo))
    }

    @Test func mpvNanosecondsAndDocumentedMicrosecondsUseTheSameBoundedWait() {
        let now: Int64 = 10_000_000_000
        let cases: [(Int64, Int64)] = [
            (10_020_000_000, 20_000_000), (10_020_000, 20_000_000),
            (10_001_000_000, 1_000_000), (10_001_000, 1_000_000),
            (9_990_000_000, 0), (9_990_000, 0), (0, 0), (-1, 0),
            (10_500_000_000, 150_000_000), (10_500_000, 150_000_000),
            (.max, 150_000_000)
        ]
        for (raw, delay) in cases {
            #expect(flayer_mpv_target_delay_ns(raw, now) == delay)
        }
        #expect(flayer_mpv_target_delay_ns(.max, .max - 1) == 1)
    }

    @Test func aPlayingFramesDeadlineSurvivesARealOffscreenReadAndForcedSubmission() async throws {
        let folder = try ArtworkTestSupport.scratchFolder("native-timed-frame")
        defer { try? FileManager.default.removeItem(at: folder) }
        let movie = try await ArtworkTestSupport.makeVideo(at: folder.appendingPathComponent("星环战记.mkv"), seconds: 4, size: "160x120")
        let backend = try MPVBackend(configuration: .init(audioEnabled: false, renderMode: .openGL, hardwareDecoding: false))
        let renderer = backend.renderer
        let updates = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
        let end = Task {
            for await snapshot in await backend.snapshots() where [.ended, .closed, .failed].contains(snapshot.state) {
                updates.continuation.finish(); return
            }
        }
        defer { end.cancel(); updates.continuation.finish() }
        renderer.setUpdateHandler { updates.continuation.yield(()) }
        do {
            // Supply a timed local film, not a mocked target. This option belongs to the isolated test core only.
            try await backend.setProperty("video-sync", string: "audio")
            try await backend.setProperty("video-timing-offset", double: 0.15)
            try await backend.setRate(0.5)
            try await backend.load(url: movie, autoplay: true)
            var witnessed = false
            for await _ in updates.stream {
                let t0 = renderer.clockNowNanoseconds()
                let before = renderer.displayTiming()
                if before.needsDisplay && before.wait > 0 {
                    // Use a real complete offscreen FBO (not FBO 0) so premature submission actually flips submitted to true.
                    let early = try Self.withRealFBO(renderer: renderer, width: 32, height: 24) { fbo in
                        renderer.submitDue(fbo: fbo, width: 32, height: 24, force: true, lead: 0)
                    }
                    let t1 = renderer.clockNowNanoseconds()
                    if t0 >= 0 && t1 >= t0 && t1 - t0 < before.wait {
                        #expect(!early.submitted && !early.attributed && early.retry > 0,
                                "a real FBO forced submitDue before the target must defer instead of setting submitted=1")
                    }
                    if early.retry > 0 {
                        #expect(!early.submitted && !early.attributed)
                        _ = try renderer.readFrame(width: 32, height: 24)
                        let t2 = renderer.clockNowNanoseconds()
                        let after = renderer.displayTiming()
                        #expect(after.needsDisplay)
                        let again = try Self.withRealFBO(renderer: renderer, width: 32, height: 24) { fbo in
                            renderer.submitDue(fbo: fbo, width: 32, height: 24, force: true, lead: 0)
                        }
                        let t3 = renderer.clockNowNanoseconds()
                        // If this read crossed its target it is not evidence either way. Inspect subsequent
                        // native frame events; the finite fixture's EOF, not a polling interval, ends the test.
                        if after.wait > 0 && t2 >= 0 && t3 >= t2 && t3 - t2 < after.wait {
                            #expect(again.retry > 0 && again.retry <= 150_000_000)
                            #expect(!again.submitted && !again.attributed)
                            witnessed = true; break
                        }
                    }
                }
                if renderer.needsFrame() { renderer.skip() }
            }
            #expect(witnessed, "At least one real timed frame remained pending after readback without a premature display submission.")
            renderer.setUpdateHandler(nil)
            await backend.close()
        } catch {
            renderer.setUpdateHandler(nil)
            await backend.close(); throw error
        }
    }

    @Test func unforcedSubmitReturnsBeforeMpvClockReachesFutureTarget() async throws {
        let folder = try ArtworkTestSupport.scratchFolder("native-nonblocking-submit")
        defer { try? FileManager.default.removeItem(at: folder) }
        let movie = try await ArtworkTestSupport.makeVideo(at: folder.appendingPathComponent("雾港的回声.mkv"), seconds: 4, size: "160x120")
        let backend = try MPVBackend(configuration: .init(audioEnabled: false, renderMode: .openGL, hardwareDecoding: false))
        let renderer = backend.renderer
        let updates = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
        let end = Task {
            for await snapshot in await backend.snapshots() where [.ended, .closed, .failed].contains(snapshot.state) {
                updates.continuation.finish(); return
            }
        }
        defer { end.cancel(); updates.continuation.finish() }
        renderer.setUpdateHandler { updates.continuation.yield(()) }
        do {
            // 0.5x on a 10 fps clip spaces frames 200 ms apart; a 150 ms offset queues frames far ahead of target.
            try await backend.setProperty("video-sync", string: "audio")
            try await backend.setProperty("video-timing-offset", double: 0.15)
            try await backend.setRate(0.5)
            try await backend.load(url: movie, autoplay: true)
            var warmedUp = false
            var checked = false
            for await _ in updates.stream {
                if !warmedUp {
                    // Warm up OpenGL shader compilation once so the measured submit does not include first-pass compile time.
                    if renderer.needsFrame() {
                        let warm = try Self.withRealFBO(renderer: renderer, width: 64, height: 48) { fbo in
                            renderer.submit(fbo: fbo, width: 64, height: 48, force: true)
                        }
                        if warm.submitted {
                            renderer.reportSwap(attributed: warm.attributed)
                            warmedUp = true
                        }
                    }
                    continue
                }
                let beforeClock = renderer.clockNowNanoseconds()
                let timing = renderer.displayTiming()
                if timing.needsDisplay && timing.wait >= 100_000_000 {
                    let target = beforeClock + timing.wait
                    // Submit WITHOUT force to a real FBO; with BLOCK_FOR_TARGET_TIME=0 this returns immediately,
                    // whereas the old block expression (had_frame && !force && w > 0 && h > 0) waits until target.
                    let result = try Self.withRealFBO(renderer: renderer, width: 64, height: 48) { fbo in
                        renderer.submit(fbo: fbo, width: 64, height: 48, force: false)
                    }
                    let afterClock = renderer.clockNowNanoseconds()
                    if result.submitted { renderer.reportSwap(attributed: result.attributed) }
                    #expect(result.submitted, "unforced submit to a real FBO must render the queued frame")
                    #expect(beforeClock >= 0 && afterClock >= beforeClock && afterClock < target,
                            "unforced submit must return before mpv's clock reaches the queued frame's target (elapsed=\(afterClock - beforeClock)ns, wait=\(timing.wait)ns)")
                    checked = true; break
                }
                if renderer.needsFrame() { renderer.skip() }
            }
            #expect(checked, "expected at least one queued frame with >= 100 ms remaining before its target")
            renderer.setUpdateHandler(nil)
            await backend.close()
        } catch {
            renderer.setUpdateHandler(nil)
            await backend.close(); throw error
        }
    }

    @Test func nativePeekAndConditionalSubmitRestoreCGLAndRejectAClosedCore() throws {
        let original = CGLGetCurrentContext()
        defer { CGLSetCurrentContext(original) }
        let file = try #require(MPVBackend.defaultLibraryCandidates.first { FileManager.default.fileExists(atPath: $0) })
        var error = [CChar](repeating: 0, count: 256)
        let handle = try #require(flayer_mpv_open(file, &error, error.count))
        var closed = false
        defer { if !closed { flayer_mpv_close(handle) } }
        for (name, value) in [("config", "no"), ("load-scripts", "no"), ("vo", "libmpv"), ("ao", "null"), ("audio", "no")] {
            try #require(flayer_mpv_option(handle, name, value) >= 0)
        }
        try #require(flayer_mpv_initialize_gl(handle) >= 0)
        let own = CGLContextObj(OpaquePointer(try #require(flayer_mpv_gl_context(handle))))
        let format = OpaquePointer(try #require(flayer_mpv_gl_pixel_format(handle)))
        var other: CGLContextObj?
        try #require(CGLCreateContext(format, nil, &other) == kCGLNoError)
        let foreign = try #require(other)
        defer { CGLSetCurrentContext(original); CGLReleaseContext(foreign) }
        for before in [own, foreign, nil] {
            CGLSetCurrentContext(before)
            var timing = flayer_mpv_display_timing(needs_display: -1, wait_ns: -1)
            try #require(flayer_mpv_gl_peek_display(handle, &timing) == 0)
            #expect(CGLGetCurrentContext() == before)
            #expect(timing.wait_ns == 0, "The idle core has no timed frame.")
            var again = flayer_mpv_display_timing()
            try #require(flayer_mpv_gl_peek_display(handle, &again) == 0)
            #expect(again.needs_display == timing.needs_display)
            var submitted: Int32 = -1, retry: Int64 = -1
            try #require(flayer_mpv_gl_submit_due(handle, 0, 32, 24, 1, 1, 0, &submitted, &retry) >= 0)
            #expect(CGLGetCurrentContext() == before)
            #expect(submitted == 0 && retry == 0, "A windowless default FBO submits nothing; there is no swap to report.")
        }
        CGLSetCurrentContext(foreign)
        flayer_mpv_retain(handle) // Model the external renderer's reference after its backend has closed.
        defer { flayer_mpv_release(handle) }
        flayer_mpv_close(handle)
        closed = true
        var timing = flayer_mpv_display_timing(needs_display: -1, wait_ns: -1)
        #expect(flayer_mpv_gl_peek_display(handle, &timing) < 0)
        #expect(timing.needs_display == 0 && timing.wait_ns == 0)
        var submitted: Int32 = -1, retry: Int64 = -1
        #expect(flayer_mpv_gl_submit_due(handle, 0, 32, 24, 1, 1, 0, &submitted, &retry) < 0)
        #expect(submitted == 0 && retry == 0)
        #expect(CGLGetCurrentContext() == foreign)
    }
}
