import Foundation
import Testing
@testable import Flayer

/// No native codec, private library or network in this test: a counting local converter returns
/// known bytes only after a test-controlled gate. The normal key/staging/publisher path is used.
@MainActor @Suite("Duplicate AV fallback conversion", .serialized)
struct CommonAVConversionTests {
    private func wait(_ body: () -> Bool) async throws {
        for _ in 0..<500 { if body() { return }; try await Task.sleep(nanoseconds: 10_000_000) }
        throw MPVBackendError.timedOut
    }
    @Test func identicalPendingRequestsShareOneConversionAndCancellationIsPerWaiter() async throws {
        let dir = try AudioTestSupport.makeFolder(); defer { try? FileManager.default.removeItem(at: dir) }
        let input = dir.appendingPathComponent("fixture.wav"), helper = dir.appendingPathComponent("fixture-converter")
        let log = dir.appendingPathComponent("starts"), gate = dir.appendingPathComponent("release")
        try Data("input".utf8).write(to: input)
        let mock = """
        #!/bin/sh
        set -eu
        printf 'start\\n' >> 'STARTS'
        while test ! -f 'GATE'; do /bin/sleep 0.02; done
        for last do :; done
        printf 'synthetic result' > "$last"
        """.replacingOccurrences(of:"STARTS",with:log.path).replacingOccurrences(of:"GATE",with:gate.path)
        try Data(mock.utf8).write(to: helper); try FileManager.default.setAttributes([.posixPermissions:0o700],ofItemAtPath:helper.path)
        let cache = dir.appendingPathComponent("cache"), source = MediaSource(url:input, kind:.file)
        func run() async throws -> FFmpegTranscoder.Result {
            try await FFmpegTranscoder.transcode(source:source,ffmpegPath:helper.path,audioOnly:true,cacheDirectory:cache,timeout:5)
        }
        func count() -> Int { ((try? String(contentsOf:log,encoding:.utf8)) ?? "").split(separator:"\n").count }
        let a = Task { try await run() }, b = Task { try await run() }
        defer { a.cancel(); b.cancel(); try? Data().write(to:gate) }
        try await wait { count() >= 1 }
        let fingerprint = try FFmpegTranscoder.cacheKey(source: input, audioOnly:true, ffmpegPath:helper.path)
        let out = cache.appendingPathComponent(fingerprint + ".m4a")
        func waitForSubscribers(_ expected: Int, output: URL) async throws {
            for _ in 0..<500 {
                if await FFmpegTranscoder.subscriberCount(output:output,timeout:5) == expected { return }
                try await Task.sleep(nanoseconds:10_000_000)
            }
            throw MPVBackendError.timedOut
        }
        try await waitForSubscribers(2, output:out)
        a.cancel()
        await #expect(throws: CancellationError.self) { _ = try await a.value }
        try Data().write(to:gate)
        let result = try await b.value
        #expect(try Data(contentsOf:result.outputURL) == Data("synthetic result".utf8))
        #expect(count() == 1)
        let cached = try await run()
        #expect(cached.cached && cached.outputURL == result.outputURL && count() == 1)

        // Last waiter cancels its converter, and a later job with the same key cannot be
        // removed or completed by the cancelled generation. Separate destination is not a cache hit.
        try FileManager.default.removeItem(at:gate)
        let fresh = dir.appendingPathComponent("second-cache"), freshOut = fresh.appendingPathComponent(fingerprint + ".m4a")
        func nextRun() async throws -> FFmpegTranscoder.Result {
            try await FFmpegTranscoder.transcode(source:source,ffmpegPath:helper.path,audioOnly:true,cacheDirectory:fresh,timeout:5)
        }
        let x=Task { try await nextRun() }, y=Task { try await nextRun() }
        defer { x.cancel(); y.cancel() }
        try await waitForSubscribers(2,output:freshOut); try await wait { count() == 2 }
        x.cancel(); y.cancel()
        await #expect(throws: CancellationError.self) { _ = try await x.value }
        await #expect(throws: CancellationError.self) { _ = try await y.value }
        try await waitForSubscribers(0,output:freshOut)
        let replacement=Task { try await nextRun() }; defer { replacement.cancel() }
        try await wait { count() == 3 }
        try Data().write(to:gate)
        let final = try await replacement.value
        #expect(try Data(contentsOf:final.outputURL) == Data("synthetic result".utf8))
        #expect(final.outputURL == freshOut && count() == 3)
        try await wait { ((try? FileManager.default.contentsOfDirectory(atPath:fresh.path)) ?? []).allSatisfy { !$0.hasPrefix(".partial-") } }

    }
}
