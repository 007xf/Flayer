import Foundation
import AVFoundation
import Testing
@testable import Flayer

@Suite("Playback backend regression")
struct PlaybackBackendTests {
    @Test func seekBounds() {
        #expect(PlaybackEngine.clampedSeekTarget(200, duration: 10, isSeekable: true) == 10)
        #expect(PlaybackEngine.clampedSeekTarget(-3, duration: 10, isSeekable: true) == 0)
        #expect(PlaybackEngine.clampedSeekTarget(.nan, duration: 10, isSeekable: true) == nil)
        #expect(PlaybackEngine.clampedSeekTarget(3, duration: 0, isSeekable: false) == nil)
        #expect(PlaybackEngine.clampedSeekTarget(3, duration: 10, isSeekable: false) == nil)
    }

    @Test func processArgumentsAreLiteral() async throws {
        let literal = "$(touch SHOULD_NOT_EXIST); a path with spaces"
        let result = try await BackendProcess.run(executable: URL(fileURLWithPath: "/usr/bin/printf"),
                                                   arguments: ["%s", literal])
        #expect(result.status == 0)
        #expect(String(decoding: result.stdout, as: UTF8.self) == literal)
    }

    @Test func processTimeoutAndCancellation() async throws {
        let start = Date()
        do {
            _ = try await BackendProcess.run(executable: URL(fileURLWithPath: "/bin/sleep"), arguments: ["60"], timeout: 0.1)
            Issue.record("Expected timeout")
        } catch BackendProcess.Failure.timedOut { }
        // Not a latency bound: the run must not have waited for the child's natural end (60 s).
        #expect(Date().timeIntervalSince(start) < 30)
        let task = Task { try await BackendProcess.run(executable: URL(fileURLWithPath: "/bin/sleep"), arguments: ["60"]) }
        try await Task.sleep(nanoseconds: 100_000_000)
        task.cancel()
        do { _ = try await task.value; Issue.record("Expected cancellation") } catch is CancellationError { }
        #expect(Date().timeIntervalSince(start) < 30)
    }

    @Test func noisyProcessIsStoppedAtOutputLimit() async throws {
        let timeout: TimeInterval = 8
        let start = Date()
        do {
            _ = try await BackendProcess.run(executable: URL(fileURLWithPath: "/usr/bin/yes"),
                                               arguments: ["bounded"], timeout: timeout, outputLimit: 1024)
            Issue.record("Expected bounded-output error")
        } catch BackendProcess.Failure.outputLimit { }
        // Stopped by the output monitor, not by waiting out the timeout.
        #expect(Date().timeIntervalSince(start) < timeout)
    }

    @Test func outputOverLimitWinsOverExpiredDeadline() {
        #expect(BackendProcess.classify(outputExceedsLimit: true, stop: .deadline) == .outputLimit)
        #expect(BackendProcess.classify(outputExceedsLimit: true, stop: .outputMonitor) == .outputLimit)
        #expect(BackendProcess.classify(outputExceedsLimit: false, stop: .deadline) == .timedOut)
        #expect(BackendProcess.classify(outputExceedsLimit: false, stop: .cancellation) == .cancelled)
        #expect(BackendProcess.classify(outputExceedsLimit: false, stop: nil) == .success)
    }

    @Test func cancellationWinsOverOutputLimit() {
        #expect(BackendProcess.classify(outputExceedsLimit: true, stop: .cancellation) == .cancelled)
        #expect(BackendProcess.classify(outputExceedsLimit: false, stop: .cancellation) == .cancelled)
    }

    @Test func cancelledRunWithOversizedOutputThrowsCancellation() throws {
        let execution = BackendProcess.Execution()
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/perl")
        process.arguments = ["-e", "$SIG{TERM}=\"IGNORE\"; sleep 60"]
        try execution.start(process)
        execution.stop(.cancellation)
        process.waitUntilExit()   // SIGKILL follows one second after the ignored SIGTERM
        #expect(throws: CancellationError.self) { try execution.finish(outputExceedsLimit: true) }
    }

    @Test func deadlineAfterNormalExitIsNotATimeout() throws {
        let execution = BackendProcess.Execution()
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/true")
        try execution.start(process)
        process.waitUntilExit()
        execution.stop(.deadline)   // the deadline fires after the child already exited
        try execution.finish(outputExceedsLimit: false)
        #expect(process.terminationStatus == 0)
    }

    @Test func cacheIdentityIncludesFullPathAndMode() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let a = dir.appendingPathComponent("a/movie.mkv"), b = dir.appendingPathComponent("b/movie.mkv")
        for url in [a, b] {
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data("same bytes".utf8).write(to: url)
            try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: 100)], ofItemAtPath: url.path)
        }
        let ka = try FFmpegTranscoder.cacheKey(source: a, audioOnly: false, ffmpegPath: "/opt/homebrew/bin/ffmpeg")
        let kb = try FFmpegTranscoder.cacheKey(source: b, audioOnly: false, ffmpegPath: "/opt/homebrew/bin/ffmpeg")
        #expect(ka != kb)
        #expect(ka != (try FFmpegTranscoder.cacheKey(source: a, audioOnly: true, ffmpegPath: "/opt/homebrew/bin/ffmpeg")))
        try Data("changed bytes".utf8).write(to: a)
        #expect(ka != (try FFmpegTranscoder.cacheKey(source: a, audioOnly: false, ffmpegPath: "/opt/homebrew/bin/ffmpeg")))
    }

    @MainActor @Test func autoplayFalseAndUnloadDuringLoad() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let media = directory.appendingPathComponent("clip.mp4")
        let generated = try await BackendProcess.run(executable: URL(fileURLWithPath: "/opt/homebrew/bin/ffmpeg"),
            arguments: ["-hide_banner", "-loglevel", "error", "-f", "lavfi", "-i", "testsrc2=duration=2:size=160x120:rate=15", "-c:v", "libx264", media.path])
        #expect(generated.status == 0)
        let engine = PlaybackEngine()
        await engine.load(MediaSource(url: media), autoplay: false)
        #expect(engine.player.rate == 0)
        #expect(engine.state == .paused)
        let loading = Task { await engine.load(MediaSource(url: media), autoplay: true) }
        await Task.yield()
        engine.unload()
        await loading.value
        #expect(engine.currentSource == nil)
        #expect(engine.player.currentItem == nil)
        #expect(engine.state == .idle)
        #expect(engine.videoNaturalSize == .zero)
        #expect(engine.abRepeat == nil)
    }
}
