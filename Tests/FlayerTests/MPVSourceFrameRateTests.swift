import Foundation
import Observation
import Testing
@testable import Flayer

/// A synchronous will-change counter. Re-arm the one-shot observation for the next
/// write, not on a timer or on a later turn which could merge two writes into one.
@MainActor private final class MediaMutationCount {
    private(set) var value = 0

    func watch(_ model: FlayerPlayerModel) {
        withObservationTracking { _ = model.media } onChange: { [weak self, weak model] in
            MainActor.assumeIsolated {
                guard let self, let model else { return }
                self.value += 1
                self.watch(model)
            }
        }
    }
}

@Suite("MPV source frame rate", .serialized, .timeLimit(.minutes(2)))
@MainActor struct MPVSourceFrameRateTests {
    private let filmRate = 24_000.0 / 1_001.0

    // E01
    @Test func e01ContainerAndHeldEstimateAreDifferentClocks() {
        var rule = MPVSourceFrameRate()
        let wandering = (0..<24).map { $0.isMultiple(of: 2) ? 23.4 : 24.6 }
        let stated = wandering.map { rule.value(container: filmRate, estimate: $0) }
        #expect(stated == Array(repeating: Optional(filmRate), count: wandering.count))
        let boundaries = [1.0, 480].map { rule.value(container: $0, estimate: 32) }
        #expect(boundaries == [1, 480])
        rule.reset()
        let interrupted = [24.0, nil, nil].map { rule.value(container: $0, estimate: 48) }
        #expect(interrupted == [24, 24, 24], "what the file stated is not replaced by the output of a filter")
        rule.reset()
        let rejected = [0.0, -1, .nan, .infinity, -.infinity, 0.999, 480.001, 1_000]
        let fallback = rejected.map { rule.value(container: $0, estimate: 20) }
        #expect(fallback == Array(repeating: Optional(20.0), count: rejected.count))
        let boundary = rule.value(container: nil, estimate: 21)
        #expect(boundary == 20, "an exact 5% change is not a new rate")
        let short = (0..<9).map { _ in rule.value(container: nil, estimate: 30) }
        #expect(short == Array(repeating: Optional(20.0), count: 9))
        let gap = rule.value(container: nil, estimate: nil)
        #expect(gap == 20, "unavailability holds the rate but breaks the streak")
        let nine = (0..<9).map { _ in rule.value(container: nil, estimate: 30) }
        #expect(nine == Array(repeating: Optional(20.0), count: 9))
        let tenth = rule.value(container: nil, estimate: 30.125)
        #expect(tenth == 30.125)
        let lost = [Double?.none, 0, -3, .infinity, .nan].map { rule.value(container: nil, estimate: $0) }
        #expect(lost == Array(repeating: Optional(30.125), count: lost.count))
        rule.reset()
        let empty = rule.value(container: nil, estimate: nil)
        #expect(empty == nil)
        let fresh = rule.value(container: nil, estimate: 12.34567)
        #expect(fresh == 12.34567, "a new native generation accepts its first estimate immediately")
    }

    // 240 frames and 240 * 1001 ticks at 1/24000 s; the last two PTS (and the
    // final sample duration) are unchanged. A deterministic interior PTS wobble
    // moves the measured output cadence without changing the file's average rate.
    private func withFilm(wandering: Bool, _ run: (PlaybackCoordinator, MPVBackend) async throws -> Void) async throws {
        let dir = try ArtworkTestSupport.scratchFolder("source-frame-rate")
        defer { try? FileManager.default.removeItem(at: dir) }
        let movie = dir.appendingPathComponent("时轨之门.mp4")
        let ffmpeg = try #require(ArtworkTestSupport.ffmpeg)
        var args = ["-nostdin", "-loglevel", "error", "-f", "lavfi", "-i", "testsrc2=s=96x64:r=24000/1001",
                    "-frames:v", "240", "-an", "-c:v", "libx264", "-preset", "ultrafast", "-bf", "0", "-threads", "1"]
        if wandering {
            args += ["-vf", "settb=1/24000,setpts='1001*N+if(lt(N,232),round(400*sin(2*PI*N/47)),0)'"]
        }
        args += ["-fps_mode", "passthrough", "-enc_time_base", "1:24000", "-video_track_timescale", "24000", movie.path]
        let made = try await BackendProcess.run(executable: ffmpeg, arguments: args, timeout: 60)
        try #require(made.status == 0, "\(String(decoding: made.stderr, as: UTF8.self))")

        let library = MediaLibrary(databaseURL: dir.appendingPathComponent("library.sqlite"))
        let c = PlaybackCoordinator(configuration: .init(defaultEngine: .mpv, softwareRendering: true,
                                                         audioEnabled: false, hardwareDecoding: false, persistHistory: false),
                                    playlist: PlaylistStore(fileURL: dir.appendingPathComponent("playlist.json"), persistHistory: false),
                                    library: library)
        do {
            try await c.open(.init(source: .url(movie), autoplay: true, enginePreference: .mpv))
            let core = try #require(c.mpv)
            // Independent fixture check: a direct native read, not the new observation or the rule.
            let raw = try #require(try await core.propertyDouble("container-fps"))
            try #require(abs(raw - filmRate) < 0.001, "native file rate: \(raw)")
            try await run(c, core)
        } catch {
            await c.shutdown(); library.close(); throw error
        }
        await c.shutdown(); library.close()
    }

    // E02
    @Test func e02PlayingFractionalFilmDoesNotRewriteMediaAcrossThirtySnapshots() async throws {
        try await withFilm(wandering: true) { c, core in
            let count = MediaMutationCount()
            var first: Double?
            var outputRates = Set<Double>()
            var followed = 0
            for await snapshot in await core.snapshots() {
                if snapshot.state == .ended || snapshot.state == .failed || snapshot.state == .idle || snapshot.state == .closed { break }
                guard snapshot.state == .playing else { continue }
                if first == nil {
                    guard let rate = c.model.media?.framesPerSecond else { continue }
                    first = rate
                    count.watch(c.model)
                } else {
                    followed += 1
                }
                if let rate = c.model.stats?.displayFPS, rate.isFinite { outputRates.insert(rate) }
                if followed == 30 { break }
            }
            let reported = try #require(first)
            #expect(abs(reported - filmRate) < 0.001, "first media rate \(reported)")
            #expect(followed == 30)
            #expect(outputRates.count > 1, "the displayed estimate really changed during those snapshots")
            #expect(count.value == 0, "media mutations during 30 snapshots: \(count.value)")
        }
    }

    // E03
    @Test func e03ReapplyingTheActiveFrameDoublerCannotDoubleItsOwnOutput() async throws {
        try await withFilm(wandering: false) { c, core in
            let video = try #require(c.commandRuntime?.videoService)
            let native = try #require(c.commandRuntime?.mpvServices)
            for await snapshot in await core.snapshots() {
                if c.model.media?.framesPerSecond != nil || snapshot.state == .ended || snapshot.state == .failed { break }
            }
            _ = try #require(c.model.media?.framesPerSecond)
            video.update { $0.imageGate = .always; $0.imageFilters = ["frameDouble"] }
            try await video.applyImageFilters()
            let before = try #require(native.videoFilter("40-video-image"))
            let installed = try await core.propertyString("vf")
            try #require(installed?.contains("framerate") == true, "native vf: \(installed ?? "nil")")
            var doubled = false
            for await snapshot in await core.snapshots() {
                if snapshot.state == .ended || snapshot.state == .failed || snapshot.state == .idle || snapshot.state == .closed { break }
                if snapshot.state == .playing, let estimate = c.model.stats?.displayFPS, estimate > filmRate * 1.75 {
                    doubled = true; break
                }
            }
            try #require(doubled, "the native filter really ran: the displayed estimate reached the doubled rate")
            let source = try #require(c.model.media?.framesPerSecond)
            #expect(abs(source - filmRate) < 0.001, "source while doubling: \(source)")
            try await video.applyImageFilters()
            let after = native.videoFilter("40-video-image")
            #expect(before == "framerate=fps=47.952")
            #expect(after == before, "the second application must not feed its doubled output into itself")
        }
    }
}
