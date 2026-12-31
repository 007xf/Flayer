import AppKit
import OpenGL
import OpenGL.GL3
import os
import Testing
@testable import Flayer

// An independent oracle for the white synthetic films. The rectangle is fixture geometry,
// not an mpv property or a rectangle inferred from the rendered pixels.
private enum BarsPicture: String, Sendable {
    case blank, wide, square, doubleWide, portrait, halfSquare, rightSquare, bottomSquare, zoomedBottom
    func area(_ w: Int, _ h: Int) -> CGRect {
        if self == .blank { return .zero }
        if self == .bottomSquare || self == .zoomedBottom {
            let bottom = h / 4, height = h - bottom
            let width = self == .bottomSquare ? height : w
            return CGRect(x: (w-width)/2, y: bottom, width: width, height: height)
        }
        let aspect: Double = self == .wide ? 16.0 / 9 : self == .portrait ? 9.0 / 16 : self == .doubleWide ? 2 : 1
        let divisor = self == .halfSquare ? 2 : 1
        let width = min(w, Int((Double(h) * aspect).rounded())) / divisor
        let height = min(h, Int((Double(w) / aspect).rounded())) / divisor
        return CGRect(x: self == .rightSquare ? w - width : (w-width)/2, y: (h-height)/2, width: width, height: height)
    }
}

private struct BarsReading {
    let picture: BarsPicture?
    let fault: String?
    init(_ pixels: [SIMD4<UInt8>], _ w: Int, _ h: Int, allowing candidates: [BarsPicture]) {
        // During file/geometry changes either the old or the new real frame may arrive.
        // All candidates still require literal 0,0,0,255 at every pixel outside the film.
        let black = SIMD4<UInt8>(0, 0, 0, 255)
        var nearest = Int.max, detail = ""
        for kind in candidates {
            let r = kind.area(w, h)
            let x0 = Int(r.minX), x1 = Int(r.maxX), y0 = Int(r.minY), y1 = Int(r.maxY)
            var misses = 0, wrongBorder = 0, firstOutside: String?, firstInside: String?
            for y in 0..<h { for x in 0..<w {
                let p = pixels[y*w+x]
                if x < x0 || x >= x1 || y < y0 || y >= y1 {
                    if p != black {
                        misses += 1; wrongBorder += 1
                        if firstOutside == nil { firstOutside = "bar (\(x),\(y)) RGBA=\(p.x),\(p.y),\(p.z),\(p.w)" }
                    }
                } else if p.x < 215 || p.y < 215 || p.z < 215 || p.w != 255 {
                    misses += 1
                    if firstInside == nil { firstInside = "film (\(x),\(y)) RGBA=\(p.x),\(p.y),\(p.z),\(p.w)" }
                }
            } }
            if misses == 0 { picture = kind; fault = nil; return }
            if misses < nearest {
                nearest = misses
                detail = "\(w)x\(h) nearest=\(kind.rawValue) mismatches=\(misses) [bars=\(wrongBorder) picture=\(misses-wrongBorder)], \(firstOutside ?? firstInside ?? "?")"
            }
        }
        var left = w, bottom = h, right = -1, top = -1
        for y in 0..<h { for x in 0..<w where pixels[y*w+x].x >= 215 {
            left = min(left, x); right = max(right, x); bottom = min(bottom, y); top = max(top, y)
        } }
        picture = nil; fault = "\(detail); white bbox=\(left),\(bottom)…\(right),\(top)"
    }
}

private final class BarsProbe: Sendable {
    private struct State: Sendable {
        var draws = 0, faults = 0
        var firstFault: String?
        var seen: [String: Int] = [:]
        var expected: [BarsPicture] = [.blank, .wide]
    }
    private let state = OSAllocatedUnfairLock(initialState: State())
    var firstFault: String? { state.withLock { $0.firstFault } }
    var draws: Int { state.withLock { $0.draws } }
    var faults: Int { state.withLock { $0.faults } }
    func count(_ picture: BarsPicture, _ w: Int, _ h: Int) -> Int {
        state.withLock { $0.seen["\(w)x\(h):\(picture.rawValue)", default: 0] }
    }
    func changing(to picture: BarsPicture, newFile: Bool = false) {
        state.withLock { s in
            if newFile && !s.expected.contains(.blank) { s.expected.append(.blank) }
            if !s.expected.contains(picture) { s.expected.append(picture) }
        }
    }
    func settled(_ picture: BarsPicture) { state.withLock { $0.expected = [picture] } }
    var environment: MPVDisplayEnvironment {
        var e = MPVDisplayEnvironment()
        e.drawable = { [self] layer, w, h in draw(layer, w, h) }
        return e
    }
    private func record(_ fault: String) {
        state.withLock { s in s.faults += 1; if s.firstFault == nil { s.firstFault = fault } }
    }
    private func draw(_ layer: MPVVideoLayer, _ w: Int, _ h: Int) {
        dispatchPrecondition(condition: .onQueue(layer.renderer.displayQueue))
        guard w > 0, h > 0, layer.canDrawDisplayFrame(), let ctx = layer.renderer.context else { return }
        // The only swapped component is the drawable. Never hold the GL lock across mpv's submit.
        func withGL<T>(_ body: () -> T) -> T {
            let previous = CGLGetCurrentContext()
            CGLLockContext(ctx); CGLSetCurrentContext(ctx)
            defer { CGLSetCurrentContext(previous); CGLUnlockContext(ctx) }
            return body()
        }
        var tex: GLuint = 0, fb: GLuint = 0
        let complete = withGL {
            var oldDraw: GLint = 0, oldRead: GLint = 0, oldTexture: GLint = 0
            glGetIntegerv(GLenum(GL_DRAW_FRAMEBUFFER_BINDING), &oldDraw)
            glGetIntegerv(GLenum(GL_READ_FRAMEBUFFER_BINDING), &oldRead)
            glGetIntegerv(GLenum(GL_TEXTURE_BINDING_2D), &oldTexture)
            defer {
                glBindTexture(GLenum(GL_TEXTURE_2D), GLuint(bitPattern: oldTexture))
                glBindFramebuffer(GLenum(GL_DRAW_FRAMEBUFFER), GLuint(bitPattern: oldDraw))
                glBindFramebuffer(GLenum(GL_READ_FRAMEBUFFER), GLuint(bitPattern: oldRead))
            }
            glGenTextures(1, &tex); glBindTexture(GLenum(GL_TEXTURE_2D), tex)
            glTexImage2D(GLenum(GL_TEXTURE_2D), 0, GL_RGBA8, GLsizei(w), GLsizei(h), 0,
                         GLenum(GL_RGBA), GLenum(GL_UNSIGNED_BYTE), nil)
            glBindTexture(GLenum(GL_TEXTURE_2D), 0)
            glGenFramebuffers(1, &fb); glBindFramebuffer(GLenum(GL_FRAMEBUFFER), fb)
            glFramebufferTexture2D(GLenum(GL_FRAMEBUFFER), GLenum(GL_COLOR_ATTACHMENT0), GLenum(GL_TEXTURE_2D), tex, 0)
            let valid = glCheckFramebufferStatus(GLenum(GL_FRAMEBUFFER)) == GLenum(GL_FRAMEBUFFER_COMPLETE)
            var oldClear = [GLfloat](repeating: 0, count: 4), oldMask = [GLboolean](repeating: 1, count: 4)
            glGetFloatv(GLenum(GL_COLOR_CLEAR_VALUE), &oldClear); glGetBooleanv(GLenum(GL_COLOR_WRITEMASK), &oldMask)
            let clipped = glIsEnabled(GLenum(GL_SCISSOR_TEST)) != 0
            glDisable(GLenum(GL_SCISSOR_TEST)); glColorMask(1, 1, 1, 1)
            glClearColor(1, 0, 1, 0); glClear(GLbitfield(GL_COLOR_BUFFER_BIT)) // stale drawable canary
            glClearColor(oldClear[0], oldClear[1], oldClear[2], oldClear[3]); glColorMask(oldMask[0], oldMask[1], oldMask[2], oldMask[3])
            if clipped { glEnable(GLenum(GL_SCISSOR_TEST)) }
            return valid
        }
        defer { withGL { glDeleteFramebuffers(1, &fb); glDeleteTextures(1, &tex) } }
        guard complete else { record("incomplete framebuffer"); return }
        let expected = state.withLock { $0.expected }
        let before = layer.renderer.frameRevision()
        guard layer.submitDisplayFrame(framebuffer: GLint(fb), width: w, height: h) else { return }
        if layer.renderer.frameRevision() != before + 1 { record("one submitted draw did not count exactly once") }
        var pixels = [SIMD4<UInt8>](repeating: .zero, count: w*h)
        withGL {
            var oldRead: GLint = 0, pack: GLint = 0
            glGetIntegerv(GLenum(GL_READ_FRAMEBUFFER_BINDING), &oldRead); glGetIntegerv(GLenum(GL_PACK_ALIGNMENT), &pack)
            defer { glBindFramebuffer(GLenum(GL_READ_FRAMEBUFFER), GLuint(bitPattern: oldRead)); glPixelStorei(GLenum(GL_PACK_ALIGNMENT), pack) }
            glBindFramebuffer(GLenum(GL_READ_FRAMEBUFFER), fb)
            glReadBuffer(GLenum(GL_COLOR_ATTACHMENT0)); glPixelStorei(GLenum(GL_PACK_ALIGNMENT), 1)
            pixels.withUnsafeMutableBytes {
                glReadPixels(0, 0, GLsizei(w), GLsizei(h), GLenum(GL_RGBA), GLenum(GL_UNSIGNED_BYTE), $0.baseAddress)
            }
        }
        // A requested change can race this native submission. No unrelated geometry is legal.
        let candidates = state.withLock { expected + $0.expected.filter { !expected.contains($0) } }
        let reading = BarsReading(pixels, w, h, allowing: candidates)
        state.withLock { s in
            s.draws += 1
            if let picture = reading.picture { s.seen["\(w)x\(h):\(picture.rawValue)", default: 0] += 1 }
            if let f = reading.fault {
                s.faults += 1
                if s.firstFault == nil { s.firstFault = "draw \(s.draws): \(f)" }
            }
        }
    }
}

@Suite("MPV opaque black film bars", .serialized)
struct MPVBlackBarsTests {
    // A self-contained BT.601 studio-white Y4M file, no network, ffmpeg executable or real media.
    private func film(_ directory: URL, _ w: Int, _ h: Int) throws -> URL {
        let url = directory.appendingPathComponent("\(w)x\(h).y4m")
        var bytes = Data("YUV4MPEG2 W\(w) H\(h) F24:1 Ip A1:1 C420jpeg\n".utf8)
        let frame = Data("FRAME\n".utf8) + Data(repeating: 235, count: w*h) + Data(repeating: 128, count: w*h/2)
        for _ in 0..<120 { bytes += frame }
        try bytes.write(to: url); return url
    }
    private func changingFilm(_ dir: URL) throws -> URL {
        var stream = Data()
        for size in ["128x72", "96x96"] {
            let file = dir.appendingPathComponent(size + ".h264")
            let encoder = try FixtureFFmpeg.makeProcess()
            encoder.arguments = ["-nostdin", "-hide_banner", "-loglevel", "error", "-f", "lavfi", "-i",
                                 "color=white:s=\(size):r=24:d=1", "-c:v", "libx264", "-preset", "ultrafast",
                                 "-bf", "0", "-pix_fmt", "yuv420p", "-f", "h264", file.path]
            encoder.standardOutput = FileHandle.nullDevice
            try encoder.run(); encoder.waitUntilExit(); try #require(encoder.terminationStatus == 0)
            stream += try Data(contentsOf: file)
        }
        let file = dir.appendingPathComponent("changing.h264")
        try stream.write(to: file); return file
    }
    private func audio(_ dir: URL, cover: Bool) throws -> URL {
        let file = dir.appendingPathComponent(cover ? "cover.m4a" : "sound.m4a")
        let process = try FixtureFFmpeg.makeProcess()
        var args = ["-nostdin", "-hide_banner", "-loglevel", "error", "-f", "lavfi", "-i", "sine=d=2"]
        if cover {
            args += ["-f", "lavfi", "-i", "color=white:s=128x72:d=0.04:r=25", "-map", "0:a", "-map", "1:v",
                     "-c:v", "png", "-frames:v", "1", "-disposition:v:0", "attached_pic"]
        }
        process.arguments = args + ["-c:a", "aac", file.path]
        process.standardOutput = FileHandle.nullDevice
        try process.run(); process.waitUntilExit(); try #require(process.terminationStatus == 0)
        return file
    }
    private func directory() throws -> URL {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("FlayerBars-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }
    private func inspect(_ frame: MPVSoftwareFrame, expect picture: BarsPicture) -> BarsReading {
        let p = frame.rgba.withUnsafeBytes { Array($0.bindMemory(to: SIMD4<UInt8>.self)) }
        return BarsReading(p, frame.width, frame.height, allowing: [picture])
    }

    @MainActor @Test func everyDisplayedFrameThroughSizeFileAspectAndPauseChanges() async throws {
        let dir = try directory(); defer { try? FileManager.default.removeItem(at: dir) }
        let wide = try film(dir, 128, 72), square = try film(dir, 96, 96)
        let changing = try changingFilm(dir), sound = try audio(dir, cover: false), cover = try audio(dir, cover: true)
        let backend = try MPVBackend(configuration: .init(audioEnabled: false, renderMode: .openGL, hardwareDecoding: false))
        let probe = BarsProbe(), layer = MPVVideoLayer(renderer: backend.renderer, environment: probe.environment)
        let view = MPVVideoView(videoLayer: layer)
        let window = NSWindow(contentRect: .init(x: 0, y: 0, width: 64, height: 64),
                              styleMask: [.borderless], backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        window.isOpaque = true; window.contentView = view
        func size(_ w: Int, _ h: Int) {
            let scale = layer.contentsScale
            window.setContentSize(.init(width: CGFloat(w)/scale, height: CGFloat(h)/scale))
            view.layout()
        }
        // Await a distinct result from the real display callback. Do not sample only a settled frame.
        func shown(_ kind: BarsPicture, _ w: Int, _ h: Int, since: Int) async throws {
            layer.requestDisplay(force: true)
            let end = ContinuousClock.now + .seconds(3)
            while probe.count(kind, w, h) <= since && probe.firstFault == nil && ContinuousClock.now < end {
                await Task.yield()
            }
            if let fault = probe.firstFault { throw MPVBackendError.operation(fault) }
            try #require(probe.count(kind, w, h) > since, "no new \(kind.rawValue) frame at \(w)x\(h)")
            probe.settled(kind)
        }
        func change(_ kind: BarsPicture, _ w: Int = 160, _ h: Int = 120, newFile: Bool = false,
                    _ action: () async throws -> Void) async throws {
            let previous = probe.count(kind, w, h)
            probe.changing(to: kind, newFile: newFile)
            try await action()
            try await shown(kind, w, h, since: previous)
        }

        do {
            let native = try await backend.propertySnapshot(["mpv-version", "background", "background-color", "border-background"])
            print("BlackBars runtime: \(native.strings.sorted { $0.key < $1.key })")
            #expect(layer.isOpaque && layer.backgroundColor == NSColor.black.cgColor)
            size(128, 128)
            try await backend.load(url: wide, autoplay: false); try await backend.waitUntilReady()
            try await shown(.wide, 128, 128, since: 0)
            let pausedRead = inspect(try backend.renderer.displayQueue.sync { try backend.renderer.readFrame(width: 128, height: 128) }, expect: .wide)
            #expect(pausedRead.picture == .wide, "\(pausedRead.fault ?? "incorrect paused readback")")
            let n = probe.count(.wide, 128, 128)
            try await backend.play(); try await shown(.wide, 128, 128, since: n + 12) // require a real run of submitted frames
            try await change(.portrait, 128, 128) { try await backend.setProperty("video-rotate", string: "90") }
            try await change(.wide, 128, 128) { try await backend.setProperty("video-rotate", string: "0") }
            try await change(.square, 128, 128) { try await backend.setProperty("vf", string: "lavfi=[crop=72:72:0:0]") }
            try await change(.wide, 128, 128) { try await backend.setProperty("vf", string: "") }
            NotificationCenter.default.post(name: NSWindow.willEnterFullScreenNotification, object: window)
            size(160, 120); try await shown(.wide, 160, 120, since: 0)
            NotificationCenter.default.post(name: NSWindow.didEnterFullScreenNotification, object: window)
            let m = probe.count(.wide, 160, 120)
            try await backend.pause(); try await shown(.wide, 160, 120, since: m)
            try await change(.square, newFile: true) {
                try await backend.load(url: square, autoplay: false); try await backend.waitUntilReady()
            }
            try await change(.halfSquare) { try await backend.setProperty("video-zoom", double: -1) }
            try await change(.square) { try await backend.setProperty("video-zoom", double: 0) }
            try await change(.rightSquare) { try await backend.setProperty("video-align-x", double: 1) }
            try await change(.square) { try await backend.setProperty("video-align-x", double: 0) }
            try await change(.doubleWide) { try await backend.setProperty("video-aspect-override", string: "2:1") }
            try await change(.square) { try await backend.setProperty("video-aspect-override", string: "-1") }
            try await change(.bottomSquare) { try await backend.setProperty("video-margin-ratio-bottom", double: 0.25) }
            try await change(.zoomedBottom) { try await backend.setProperty("video-zoom", double: 1) }
            try await change(.zoomedBottom, 128, 128) { size(128, 128) }
            try await change(.zoomedBottom) { size(160, 120) }
            try await change(.bottomSquare) { try await backend.setProperty("video-zoom", double: 0) }
            try await change(.square) { try await backend.setProperty("video-margin-ratio-bottom", double: 0) }
            NotificationCenter.default.post(name: NSWindow.willExitFullScreenNotification, object: window)
            let home = probe.count(.square, 128, 128)
            size(128, 128); try await shown(.square, 128, 128, since: home)
            NotificationCenter.default.post(name: NSWindow.didExitFullScreenNotification, object: window)
            let o = probe.count(.square, 128, 128)
            try await backend.play(); try await shown(.square, 128, 128, since: o)
            let snapshot = inspect(try backend.renderer.displayQueue.sync { try backend.renderer.readFrame(width: 160, height: 120) }, expect: .square)
            #expect(snapshot.picture == .square, "\(snapshot.fault ?? "wrong snapshot geometry")")
            let afterSnapshot = probe.count(.square, 128, 128)
            try await shown(.square, 128, 128, since: afterSnapshot)
            try await change(.wide, 128, 128, newFile: true) {
                try await backend.load(url: changing, autoplay: true); try await backend.waitUntilReady()
            }
            try await change(.square, 128, 128) {} // the same H.264 stream changes resolution
            try await change(.blank, 128, 128, newFile: true) {
                try await backend.load(url: sound, autoplay: false); try await backend.waitUntilReady()
            }
            try await change(.wide, 128, 128, newFile: true) {
                try await backend.load(url: cover, autoplay: false); try await backend.waitUntilReady()
            }
            print("BlackBars GL: \(probe.draws) submitted frames sampled, \(probe.faults) faults; native resize, shape change, rotation, crop, zoom and alignment")
        } catch { window.contentView = nil; await backend.close(); throw error }
        window.contentView = nil; await backend.close()
        let closed = probe.draws
        layer.requestDisplay(force: true); backend.renderer.displayQueue.sync {}
        #expect(probe.draws == closed && closed >= 8)
        #expect(probe.faults == 0, "\(probe.firstFault ?? "")")
    }

    @Test func softwareOutputRetainsBlackBarsAndWhitePicture() async throws {
        let dir = try directory(); defer { try? FileManager.default.removeItem(at: dir) }
        let url = try film(dir, 128, 72)
        let backend = try MPVBackend(configuration: .init(audioEnabled: false, frameWidth: 128, frameHeight: 128,
                                                          renderMode: .software, hardwareDecoding: false))
        do {
            let previous = await backend.frameRevision()
            try await backend.load(url: url, autoplay: false); try await backend.waitUntilReady()
            _ = try await backend.waitForFrame(after: previous)
            let frame = try #require(try await backend.softwareFrame())
            let measured = inspect(frame, expect: .wide)
            #expect(measured.picture == .wide, "\(measured.fault ?? "wrong software geometry")")
        } catch { await backend.close(); throw error }
        await backend.close()
    }
}

// A single real, windowless display oracle shared with the idle-replacement tests.
// The only substitution is CA's drawable. No test-triggered readback requests an mpv frame.
extension MPVBackendIdleReleaseTests {
    static func idleWidePictureProbe() -> (environment: MPVDisplayEnvironment, frames: @Sendable () -> Int) {
        let probe = BarsProbe()
        return (probe.environment, { probe.count(.wide, 64, 64) })
    }
}
