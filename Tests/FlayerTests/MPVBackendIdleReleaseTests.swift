import Foundation
import os
import OpenGL
import OpenGL.GL3
import Testing
@testable import Flayer

@Suite(.serialized, .timeLimit(.minutes(1)))
struct MPVBackendIdleReleaseTests {
    // A constant, bright first frame can be identified by its pixels even with playback paused.
    static func film(in folder: URL, name: String = "时轨之门", luma: UInt8 = 235, height: Int = 96) throws -> URL {
        let file = folder.appendingPathComponent(name + ".y4m")
        var data = Data("YUV4MPEG2 W160 H\(height) F24:1 Ip A1:1 C420jpeg\n".utf8)
        let frame = Data("FRAME\n".utf8) + Data(repeating: luma, count: 160*height) + Data(repeating: 128, count: 160*height/2)
        for _ in 0..<24 { data += frame }
        try data.write(to: file); return file
    }

    private func textureNames(_ renderer: MPVRenderer) throws -> Set<GLuint> {
        let ctx = try #require(renderer.context)
        let prev = CGLGetCurrentContext()
        CGLLockContext(ctx); CGLSetCurrentContext(ctx)
        defer { CGLSetCurrentContext(prev); CGLUnlockContext(ctx) }
        // Bounded census of low GL names, not MB and not a GL allocation.
        return Set((GLuint(1)...4096).filter { glIsTexture($0) != 0 })
    }
    private func flushDisplay(_ r: MPVRenderer) async {
        await withCheckedContinuation { done in r.displayQueue.async { done.resume() } }
    }
    private func white(_ r: MPVRenderer) throws -> Bool {
        let d = try r.readFrame(width: 160, height: 96).rgba
        return d[(48*160+80)*4] > 200
    }
    @Test func stopReleasesVideoTexturesWithoutDrawing() async throws {
        let folder = try ArtworkTestSupport.scratchFolder("idle-textures")
        defer { try? FileManager.default.removeItem(at: folder) }
        let film = try Self.film(in: folder)
        let core = try MPVBackend(configuration: .init(audioEnabled: false, renderMode: .openGL, hardwareDecoding: false))
        do {
            let r = core.renderer, before = try textureNames(r)
            try await core.load(url: film, autoplay: false)
            try await core.waitUntilReady()
            let until = ContinuousClock.now + .seconds(3)
            var painted = false
            repeat { painted = try white(r); if !painted { await Task.yield() } } while !painted && ContinuousClock.now < until
            try #require(painted)
            let playing = try textureNames(r), old = r.metrics(), oldRevision = r.frameRevision()
            try #require(playing.count > before.count + 2, "mpv must have real GL textures before stop")
            try await core.stop()
            // Wait on native teardown evidence, not a delay. No render/readback follows stop.
            let deadline = ContinuousClock.now + .seconds(3)
            var destroyed = false
            repeat {
                let vo = try await core.propertyString("current-vo")
                let idle = try await core.propertyFlag("idle-active")
                destroyed = vo == nil && idle == true
                if !destroyed { await Task.yield() }
            } while !destroyed && ContinuousClock.now < deadline
            try #require(destroyed)
            _ = await core.playbackSnapshot()
            await flushDisplay(r)
            let left = try textureNames(r), after = r.metrics()
            print("idle GL names cold=\(before.sorted()) film=\(playing.sorted()) stopped=\(left.sorted())")
            #expect(left.count <= before.count + 2, "only constant renderer resources may survive")
            #expect(after.renderedFrames == old.renderedFrames && after.intentionallySkippedFrames == old.intentionallySkippedFrames)
            #expect(after.frameWidth == old.frameWidth && after.frameHeight == old.frameHeight)
            #expect(r.frameRevision() == oldRevision)
        } catch { await core.close(); throw error }
        await core.close()
    }
}


extension MPVBackendIdleReleaseTests {
    enum PreloadedPicture: CaseIterable, Sendable { case sound, film, cover, softwareSound }
    @Test func stoppingPicturelessPreloadWhileReleaseIsQueuedPreservesTheSameDebt() async throws {
        let dir = try ArtworkTestSupport.scratchFolder("end-preload-then-stop").resolvingSymlinksInPath()
        defer { try? FileManager.default.removeItem(at: dir) }
        let film = try Self.film(in: dir), sound = dir.appendingPathComponent("星环战记.wav")
        try Data(SurroundFixtures.wav(channels: 1, rate: 8000,
            data: Array(repeating: UInt8(0), count: 32_000))).write(to: sound)
        let core = try MPVBackend(configuration: .init(audioEnabled: false, renderMode: .openGL, hardwareDecoding: false))
        let r = core.renderer, witness = IdleReleaseWitness(hold: .beforeLock)
        do {
            let cold = try textureNames(r)
            try await core.load(url: film, autoplay: false); try await core.waitUntilReady()
            let until = ContinuousClock.now + .seconds(3)
            var painted = false
            repeat { painted = try white(r); if !painted { await Task.yield() } } while !painted && ContinuousClock.now < until
            try #require(painted)
            let filmNames = try textureNames(r)
            try #require(filmNames.count > cold.count + 2)
            r.idleVideoRelease.observe { witness.saw($0) }
            try #require(try await core.setPreload(sound))
            let generation = try await core.load(url: sound, autoplay: false)
            try await core.waitUntilReady()
            try #require(await core.waitForPicture(generation: generation) == .noVideo)
            try #require(await witness.awaitPoint(.beforeLock))
            // This is a real stop of the pictureless audio entry. It must not
            // retire the preceding video's still-unclaimed native cleanup.
            try await core.stop()
            witness.release()
            let deadline = ContinuousClock.now + .seconds(3)
            while try await core.propertyFlag("idle-active") != true && ContinuousClock.now < deadline { await Task.yield() }
            _ = await core.playbackSnapshot()
            await flushDisplay(r)
            print("preloaded-audio immediate stop: trace=\(witness.trace), remaining=\(try textureNames(r))")
            #expect(witness.trace.filter { $0 == .skipped }.count == 1)
            #expect(try textureNames(r).count <= cold.count + 2)
            #expect(!witness.timedOut)
        } catch { witness.release(); await core.close(); throw error }
        await core.close()
    }

    @Test(arguments: PreloadedPicture.allCases)
    func preloadedPicturelessAudioReleasesOldFilmOnlyOnce(_ next: PreloadedPicture) async throws {
        let dir = try ArtworkTestSupport.scratchFolder("end-preload-surface").resolvingSymlinksInPath()
        defer { try? FileManager.default.removeItem(at: dir) }
        let film = try Self.film(in: dir)
        let replacement: URL
        switch next {
        case .sound, .softwareSound:
            replacement = dir.appendingPathComponent("星环战记.wav")
            try Data(SurroundFixtures.wav(channels: 1, rate: 8_000,
                data: Array(repeating: UInt8(0), count: 8_000 * 4))).write(to: replacement)
        case .film:
            replacement = try Self.film(in: dir, name: "星环战记", luma: 16)
        case .cover:
            replacement = dir.appendingPathComponent("星环战记.m4a")
            try await FirstPictureSamples.generate(["-f", "lavfi", "-i", "anullsrc=r=8000:cl=mono:d=2",
                "-f", "lavfi", "-i", "color=white:s=128x72:d=0.04:r=25", "-map", "0:a", "-map", "1:v",
                "-c:v", "png", "-frames:v", "1", "-disposition:v:0", "attached_pic", "-c:a", "aac", replacement.path])
        }
        let core = try MPVBackend(configuration: .init(audioEnabled: false,
            renderMode: next == .softwareSound ? .software : .openGL, hardwareDecoding: false))
        let r = core.renderer, witness = IdleReleaseWitness()
        let commands = OSAllocatedUnfairLock(initialState: [[String]]())
        do {
            let cold = next == .softwareSound ? Set<GLuint>() : try textureNames(r)
            let initial = try await core.load(url: film, autoplay: false); try await core.waitUntilReady()
            if next == .softwareSound {
                try #require(await core.waitForPicture(generation: initial) == .picture)
            } else {
                let until = ContinuousClock.now + .seconds(3)
                var painted = false
                repeat { painted = try white(r); if !painted { await Task.yield() } } while !painted && ContinuousClock.now < until
                try #require(painted)
            }
            let previous = next == .softwareSound ? Set<GLuint>() : try textureNames(r)
            if next != .softwareSound { try #require(previous.count > cold.count + 2) }
            let oldMetrics = r.metrics(), oldRevision = r.frameRevision()
            r.idleVideoRelease.observe { witness.saw($0) }
            try #require(try await core.setPreload(replacement))
            await core.setCommandObserver { args in commands.withLock { $0.append(args) } }
            let native = try await core.load(url: replacement, autoplay: false)
            await core.setCommandObserver(nil)
            try await core.waitUntilReady()
            let picture = await core.waitForPicture(generation: native)
            let sent = commands.withLock { $0 }
            #expect(sent.contains(["playlist-play-index", "1"]) && !sent.contains(["stop"]))
            let tracks = try await core.currentTrackList()
            if next == .sound || next == .softwareSound {
                try #require(picture == .noVideo && !tracks.contains { $0.kind == "video" } &&
                             tracks.contains { $0.kind == "audio" && $0.selected })
                #expect(try await core.propertyString("current-vo") == nil)
            } else {
                try #require(picture == .picture && tracks.contains { $0.kind == "video" && $0.selected })
            }
            if next == .sound {
                #expect(await witness.awaitPoint(.skipped), "confirmed pictureless preloaded entry owes the same native skip as stop")
            }
            _ = await core.playbackSnapshot()
            await flushDisplay(r)
            let remaining = next == .softwareSound ? Set<GLuint>() : try textureNames(r)
            print("preload \(next) cold=\(cold.sorted()) film=\(previous.sorted()) remaining=\(remaining.sorted()) trace=\(witness.trace)")
            if next == .sound {
                #expect(witness.trace.filter { $0 == .skipped }.count == 1)
                #expect(remaining.count <= cold.count + 2)
                let after = r.metrics()
                #expect(after.renderedFrames == oldMetrics.renderedFrames && after.intentionallySkippedFrames == oldMetrics.intentionallySkippedFrames)
                #expect(r.frameRevision() == oldRevision)
            } else {
                #expect(!witness.trace.contains(.skipped), "pictures including attached covers must never be cleaned as idle")
            }
        } catch { await core.close(); throw error }
        await core.close()
    }
}

private final class IdleReleaseWitness: Sendable {
    typealias Point = MPVIdleVideoRelease.Point
    private let signals: [Point: DispatchSemaphore] = Dictionary(uniqueKeysWithValues:
        [Point.queued, .beforeLock, .insideLock, .skipped, .discarded, .newFile, .retired, .forced].map { ($0, DispatchSemaphore(value: 0)) })
    private let hold: Point?
    private let gate = DispatchSemaphore(value: 0)
    private let observations = OSAllocatedUnfairLock(initialState: [Point]())
    private let escaped = OSAllocatedUnfairLock(initialState: false)
    init(hold: Point? = nil) { self.hold = hold }
    func saw(_ p: Point) {
        let first = observations.withLock { seen in let first = !seen.contains(p); seen.append(p); return first }; signals[p]?.signal()
        if first && p == hold && gate.wait(timeout: .now() + 8) == .timedOut { escaped.withLock { $0 = true } }
    }
    func release() { gate.signal() }
    var trace: [Point] { observations.withLock { $0 } }
    var timedOut: Bool { escaped.withLock { $0 } }
    func awaitPoint(_ p: Point) async -> Bool {
        guard let signal = signals[p] else { return false }
        return await Self.wait(signal)
    }
    static func wait(_ signal: DispatchSemaphore) async -> Bool {
        await withCheckedContinuation { done in DispatchQueue.global().async {
            done.resume(returning: signal.wait(timeout: .now() + 5) == .success)
        } }
    }
}

extension MPVBackendIdleReleaseTests {
    @MainActor @Test func openingPausedBeforeDuringAndAfterCleanupPaintsTheActualFirstFrame() async throws {
        let root = try ArtworkTestSupport.scratchFolder("idle-first"); defer { try? FileManager.default.removeItem(at: root) }
        let dark = try Self.film(in: root, name: "晴空物语", luma: 16, height: 90)
        let light = try Self.film(in: root, name: "星环战记", height: 90)
        for hold: MPVIdleVideoRelease.Point? in [.beforeLock, .insideLock, nil] {
            let c = try MPVBackend(configuration: .init(audioEnabled: false, renderMode: .openGL, hardwareDecoding: false))
            let r = c.renderer, probe = Self.idleWidePictureProbe()
            let layer = MPVVideoLayer(renderer: r, environment: probe.environment)
            layer.contentsScale = 1; layer.bounds = CGRect(x: 0, y: 0, width: 64, height: 64)
            let witness = IdleReleaseWitness(hold: hold)
            do {
                try await c.load(url: dark, autoplay: false); try await c.waitUntilReady()
                await WindowlessLayer.drain(r)
                r.idleVideoRelease.observe { witness.saw($0) }
                try await c.stop()
                try #require(await witness.awaitPoint(hold ?? .skipped))
                let nativeWake = DispatchSemaphore(value: 0)
                if hold == .beforeLock {
                    // A command argument spelled "loadfile" is not itself an open.
                    let changes = witness.trace.filter { $0 == .newFile }.count
                    try await c.performCommand(["expand-text", "loadfile"])
                    #expect(witness.trace.filter { $0 == .newFile }.count == changes)
                }
                if hold == .insideLock {
                    // Model libmpv's one-shot update: this notification reports availability
                    // but is not re-delivered as a drawable turn after a skipped next_frame.
                    r.setUpdateHandler { nativeWake.signal() }
                }
                try await c.load(url: light, autoplay: false)
                if hold == .insideLock {
                    try await c.waitUntilReady()
                    try #require(await IdleReleaseWitness.wait(nativeWake), "new paused VO posted its native update")
                }
                witness.release()
                try await c.waitUntilReady()
                if hold == .beforeLock { #expect(await witness.awaitPoint(.discarded)) }
                let until = ContinuousClock.now + .seconds(3)
                while probe.frames() == 0 && ContinuousClock.now < until { await Task.yield() }
                #expect(probe.frames() > 0, "no actual white paused first frame at \(String(describing: hold))")
                if hold == .insideLock { #expect(witness.trace.contains(.forced), "the overlap must publish a forced layer turn") }
                #expect(try await c.propertyFlag("pause") == true)
                #expect(!witness.timedOut)
                print("idle paused first: hold=\(String(describing: hold)) white-draws=\(probe.frames()) trace=\(witness.trace)")
                withExtendedLifetime(layer) {}
            } catch { witness.release(); await c.close(); throw error }
            await c.close()
        }
    }

    @Test func closeWhileQueuedAndWhileInsideTheCGLTurnDrainsWithoutDrawingAfterClose() async throws {
        let root = try ArtworkTestSupport.scratchFolder("idle-close"); defer { try? FileManager.default.removeItem(at: root) }
        let film = try Self.film(in: root)
        for hold: MPVIdleVideoRelease.Point in [.beforeLock, .insideLock] {
            let c = try MPVBackend(configuration: .init(audioEnabled: false, renderMode: .openGL, hardwareDecoding: false))
            let r = c.renderer, w = IdleReleaseWitness(hold: hold)
            do {
                try await c.load(url: film, autoplay: false); try await c.waitUntilReady()
                r.idleVideoRelease.observe { w.saw($0) }
                try await c.stop(); try #require(await w.awaitPoint(hold))
                let closing = Task { await c.close() }
                try #require(await w.awaitPoint(.retired)); w.release()
                await closing.value; await WindowlessLayer.drain(r)
                let before = w.trace
                r.releaseIdleVideo()
                await WindowlessLayer.drain(r)
                #expect(w.trace == before && !w.timedOut)
                #expect(before.filter { $0 == .skipped }.count == (hold == .insideLock ? 1 : 0))
                #expect(!before.contains(.forced))
                print("idle close: \(hold) trace=\(before)")
            } catch { w.release(); await c.close(); throw error }
        }
    }

    @Test func rejectedOrEmptyForwardedOpenDoesNotLoseOrDuplicateOwedIdleCleanup() async throws {
        let root = try ArtworkTestSupport.scratchFolder("idle-owed"); defer { try? FileManager.default.removeItem(at: root) }
        let film = try Self.film(in: root)
        let c = try MPVBackend(configuration: .init(audioEnabled: false, renderMode: .openGL, hardwareDecoding: false))
        let r = c.renderer, w = IdleReleaseWitness(hold: .beforeLock)
        do {
            try await c.load(url: film, autoplay: false); try await c.waitUntilReady()
            r.idleVideoRelease.observe { w.saw($0) }
            try await c.stop(); try #require(await w.awaitPoint(.beforeLock))
            // This command really reaches libmpv and is rejected, rather than
            // simulating an error. Moving next on an empty stopped list is a no-op.
            do { try await c.performCommand(["loadfile"]); Issue.record("libmpv must reject missing file") } catch {}
            try? await c.performCommand(["playlist-next", "weak"])
            let isIdle = try await c.propertyFlag("idle-active"), vo = try await c.propertyString("current-vo")
            #expect(isIdle == true && vo == nil)
            w.release(); try #require(await w.awaitPoint(.skipped), "the original stop still owes its native release")
            _ = try? await c.performCommand(["loadfile"])
            await WindowlessLayer.drain(r)
            #expect(w.trace.filter { $0 == .skipped }.count == 1 && !w.timedOut)
            print("idle rejected/no-op: one actual native skip; trace=\(w.trace)")
        } catch { w.release(); await c.close(); throw error }
        await c.close()
    }

    @Test(arguments: [false, true]) func abandonedOpenBeforeAReplacementStartsKeepsThePreviousStopDebt(cancelInSubmit: Bool) async throws {
        let root = try ArtworkTestSupport.scratchFolder("idle-cancel"); defer { try? FileManager.default.removeItem(at: root) }
        let old = try Self.film(in: root), new = try Self.film(in: root, name: "星环战记")
        let c = try MPVBackend(configuration: .init(audioEnabled: false, renderMode: .openGL, hardwareDecoding: false))
        let r = c.renderer, w = IdleReleaseWitness(hold: .beforeLock)
        do {
            try await c.load(url: old, autoplay: false); try await c.waitUntilReady()
            r.idleVideoRelease.observe { w.saw($0) }
            try await c.stop(); try #require(await w.awaitPoint(.beforeLock))
            if cancelInSubmit {
                // Existing observer runs inside command(), immediately before native submission.
                await c.setCommandObserver { args in
                    if args == ["stop"] { withUnsafeCurrentTask { $0?.cancel() } }
                }
            }
            let replacement = Task {
                if !cancelInSubmit { withUnsafeCurrentTask { $0?.cancel() } }
                return try await c.load(url: new, autoplay: false)
            }
            do { _ = try await replacement.value; Issue.record("expected cancellation before any new native entry") }
            catch is CancellationError {}
            await c.setCommandObserver(nil)
            let stillIdle = try await c.propertyFlag("idle-active"), noVO = try await c.propertyString("current-vo")
            #expect(stillIdle == true && noVO == nil)
            w.release(); try #require(await w.awaitPoint(.skipped), "the stop debt must survive a canceled open")
            await WindowlessLayer.drain(r)
            #expect(w.trace.filter { $0 == .skipped }.count == 1 && !w.trace.contains(.forced) && !w.timedOut)
        } catch { w.release(); await c.close(); throw error }
        await c.close()
    }

    @Test func failedReplacementBeforeFileLoadedPreservesTheOldReleaseThroughCoordinatorCleanup() async throws {
        let root = try ArtworkTestSupport.scratchFolder("idle-missing"); defer { try? FileManager.default.removeItem(at: root) }
        let old = try Self.film(in: root), missing = root.appendingPathComponent("晴空物语.y4m")
        let c = try MPVBackend(configuration: .init(audioEnabled: false, renderMode: .openGL, hardwareDecoding: false))
        let r = c.renderer, w = IdleReleaseWitness(hold: .beforeLock)
        do {
            try await c.load(url: old, autoplay: false); try await c.waitUntilReady()
            r.idleVideoRelease.observe { w.saw($0) }
            try await c.stop(); try #require(await w.awaitPoint(.beforeLock))
            // Same order as the coordinator: saved generation from load, native
            // END_FILE(error) for a nonexistent local file, then resetFailedStart.
            let token = try await c.load(url: missing, autoplay: false)
            var rejected = false
            do { try await c.waitUntilReady() } catch { rejected = true }
            let failedState = await c.playbackSnapshot().state
            try #require(rejected && failedState == .failed)
            #expect(await c.stopIfGeneration(token))
            w.release()
            let released = await w.awaitPoint(.skipped)
            if !released {
                let idle = try await c.propertyFlag("idle-active"), count = try await c.propertyDouble("playlist-count")
                let pos = try await c.propertyDouble("playlist-pos"), hasPath = try await c.propertyString("path") != nil
                print("idle failed-open, release missing: idle=\(String(describing: idle)) entries=\(String(describing: count)) selected=\(String(describing: pos)) hasPath=\(hasPath) trace=\(w.trace)")
            }
            try #require(released, "the failed replacement never owned a video output")
            await WindowlessLayer.drain(r)
            #expect(w.trace.filter { $0 == .skipped }.count == 1 && !w.trace.contains(.forced) && !w.timedOut)
        } catch { w.release(); await c.close(); throw error }
        await c.close()
    }

    @MainActor @Test func stoppedReplacementDoesNotForceADrawAfterBothMoviesHaveGone() async throws {
        let root = try ArtworkTestSupport.scratchFolder("idle-stopped-again"); defer { try? FileManager.default.removeItem(at: root) }
        let old = try Self.film(in: root), new = try Self.film(in: root, name: "星环战记")
        let c = try MPVBackend(configuration: .init(audioEnabled: false, renderMode: .openGL, hardwareDecoding: false))
        let r = c.renderer, w = IdleReleaseWitness(hold: .insideLock)
        let layer = MPVVideoLayer(renderer: r, environment: Self.idleWidePictureProbe().environment)
        do {
            try await c.load(url: old, autoplay: false); try await c.waitUntilReady()
            r.idleVideoRelease.observe { w.saw($0) }
            try await c.stop(); try #require(await w.awaitPoint(.insideLock))
            let token = try await c.load(url: new, autoplay: false); try await c.waitUntilReady()
            #expect(await c.stopIfGeneration(token))
            w.release()
            try #require(await w.awaitPoint(.skipped)); try #require(await w.awaitPoint(.skipped))
            await WindowlessLayer.drain(r)
            #expect(!w.trace.contains(.forced) && !w.timedOut, "a stopped replacement no longer needs a first picture")
            withExtendedLifetime(layer) {}
        } catch { w.release(); await c.close(); throw error }
        await c.close()
    }

    @Test func replacementAndSoftwareDoNotTriggerAndOneStoppedMovieCleansOnce() async throws {
        let root = try ArtworkTestSupport.scratchFolder("idle-once"); defer { try? FileManager.default.removeItem(at: root) }
        let a = try Self.film(in: root), b = try Self.film(in: root, name: "雾港的回声")
        for mode: MPVRenderMode in [.software, .openGL] {
            let c = try MPVBackend(configuration: .init(audioEnabled: false, renderMode: mode, hardwareDecoding: false))
            let r = c.renderer, initialContext = c.renderer.context, w = IdleReleaseWitness()
            r.idleVideoRelease.observe { w.saw($0) }
            do {
                try await c.load(url: a, autoplay: false); try await c.waitUntilReady()
                try await c.load(url: b, autoplay: false); try await c.waitUntilReady()
                #expect(try await c.setPreload(a))
                try await c.load(url: a, autoplay: false); try await c.waitUntilReady()
                #expect(!w.trace.contains(.queued), "replace and preload adoption never schedule idle cleanup")
                try await c.stop(); try await c.stop()
                if mode == .openGL { try #require(await w.awaitPoint(.skipped)) }
                await WindowlessLayer.drain(r)
                #expect(w.trace.filter { $0 == .queued }.count == (mode == .openGL ? 1 : 0))
                #expect(w.trace.filter { $0 == .skipped }.count == (mode == .openGL ? 1 : 0))
                #expect(r.context == initialContext)
                await c.close()
                let after = w.trace; r.releaseIdleVideo(); await WindowlessLayer.drain(r)
                #expect(w.trace == after)
                print("idle once: \(mode) trace=\(after)")
            } catch { await c.close(); throw error }
        }
    }
}
