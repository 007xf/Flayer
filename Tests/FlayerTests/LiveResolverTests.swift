import Foundation
import os
import Testing
@testable import Flayer

@Suite("Live webpage resolver")
struct LiveResolverTests {
    private func json(_ value: [String: Any]) throws -> Data { try JSONSerialization.data(withJSONObject: value) }
    private func variant(_ id: String, height: Int, fps: Double = 30, transport: LiveTransport = .hls) -> LiveVariant {
        LiveVariant(id: id, label: id, url: URL(string: "https://cdn.example.com/\(id).m3u8")!, transport: transport,
                    height: height, framesPerSecond: fps)
    }

    @Test func classifiesWebpagesAndDirectMediaSeparately() throws {
        let page = URL(string: "https://live.bilibili.com/12345")!
        #expect(try LiveURLPolicy.classify(page.absoluteString) == .webpage(page, .bilibili))
        let direct = URL(string: "https://cdn.example.com/live.M3U8?token=secret")!
        #expect(try LiveURLPolicy.classify(direct.absoluteString) == .directMedia(direct))
        #expect(try LiveURLPolicy.classify("https://www.youtube.com/watch?v=123") == .webpage(URL(string: "https://www.youtube.com/watch?v=123")!, .youtube))
    }

    @Test func rejectsSuffixImpersonationAndUnsafeInputs() {
        for text in ["https://twitch.tv.evil.example/room", "https://eviltwitch.tv/room", "https://youtube.com.evil.example/watch?v=1"] {
            #expect(throws: LiveResolverError.unsupportedPlatform) { try LiveURLPolicy.classify(text) }
        }
        for text in ["http://127.0.0.1/a.m3u8", "http://192.168.0.1/a.mp4", "http://169.254.169.254/a.mp4",
                     "http://2130706433/a.mp4", "http://0x7f000001/a.mp4", "http://127.1/a.mp4", "http://[::1]/a.mp4",
                     "http://[::ffff:127.0.0.1]/a.mp4", "https://localhost/a.mp4", "http://router.local/a.mp4"] {
            #expect(throws: LiveResolverError.privateHostNotAllowed) { try LiveURLPolicy.classify(text) }
        }
        #expect(throws: LiveResolverError.credentialsNotAllowed) { try LiveURLPolicy.classify("https://user:password@youtube.com/watch?v=1") }
        #expect(throws: LiveResolverError.invalidURL) { try LiveURLPolicy.classify("https://youtube.com/watch?v=1\n--exec=evil") }
        #expect(throws: LiveResolverError.invalidURL) { try LiveURLPolicy.classify("https://youtube.com/watch?v=%0d%0aCookie:evil") }
        #expect(throws: LiveResolverError.unsupportedScheme) { try LiveURLPolicy.classify("ftp://example.com/clip.mp4") }
    }

    @Test func deterministicQualityAndCapabilitySelection() throws {
        let a = variant("b", height: 1080, fps: 60), b = variant("a", height: 1080, fps: 60)
        let lower = variant("720", height: 720), dash = variant("2160-dash", height: 2160, transport: .dash)
        #expect(try LiveQualityPolicy().select(from: [a, lower, dash, b]).id == "a")
        #expect(try LiveQualityPolicy().select(from: [b, dash, a, lower]).id == "a")
        #expect(try LiveQualityPolicy(maximumHeight: 720).select(from: [a, lower]).id == "720")
        #expect(throws: LiveResolverError.noPlayableVariants) { try LiveQualityPolicy().select(from: [dash]) }
        #expect(try LiveQualityPolicy(allowedTransports: [.dash, .hls]).select(from: [dash, a]).id == "2160-dash")
        let http = variant("http", height: 720, transport: .http), flv = variant("flv", height: 720, transport: .flv)
        #expect(try LiveQualityPolicy(allowedTransports: [.flv, .http]).select(from: [flv, http]).id == "http")
        #expect(try LiveQualityPolicy(allowedTransports: [.flv, .http]).select(from: [http, flv]).id == "http")
        #expect(throws: LiveResolverError.noPlayableVariants) { try LiveQualityPolicy(maximumHeight: 720).select(from: [variant("unknown", height: 0)]) }
        let source = LiveVariant(id: "source", label: "source", url: URL(string: "https://cdn.example.com/source.m3u8")!, transport: .hls, preferred: true)
        #expect(try LiveQualityPolicy().select(from: [source, a]).id == "source")
    }

    @Test func streamlinkDeduplicatesAliasesPreservesHeadersAndRejectsUnsafeResults() throws {
        let high: [String: Any] = ["type": "hls", "url": "https://cdn.example.com/high.m3u8?token=123", "headers": ["Referer": "https://www.twitch.tv/room", "Cookie": "session=secret"]]
        let low: [String: Any] = ["type": "hls", "url": "https://cdn.example.com/low.m3u8", "headers": [:]]
        let body = try json(["metadata": ["title": "My stream"], "streams": [
            "1080p60": high, "best": high, "worst": low, "720p": low,
            "unsafe": ["type": "hls", "url": "http://127.0.0.1/secret.m3u8"],
            "post": ["type": "http", "url": "https://cdn.example.com/stream", "method": "POST"],
            "badheaders": ["type": "hls", "url": "https://cdn.example.com/stream.m3u8", "headers": ["Referer": "valid\r\nInjected: value"]]
        ]])
        let decoded = try LiveJSONDecoder.decode(body, provider: .streamlink)
        #expect(decoded.variants.count == 2)
        #expect(decoded.skipped == 3)
        #expect(decoded.isLive == nil)
        let selected = try LiveQualityPolicy().select(from: decoded.variants)
        #expect(selected.height == 1080)
        #expect(selected.framesPerSecond == 60)
        #expect(selected.headers["Cookie"] == "session=secret")
        #expect(selected.preferred)
    }

    @Test func ytDLPFiltersVideoOnlyDRMAndSplitDash() throws {
        let body = try json(["title": "直播", "is_live": true, "formats": [
            ["format_id": "video", "url": "https://cdn.example.com/video.mp4", "height": 2160, "vcodec": "av01", "acodec": "none"],
            ["format_id": "muxed", "url": "https://cdn.example.com/live.m3u8", "height": 1080, "fps": 60, "vcodec": "avc1", "acodec": "aac", "protocol": "m3u8_native", "http_headers": ["User-Agent": "Example"]],
            ["format_id": "audio", "url": "https://cdn.example.com/audio.m4a", "vcodec": "none", "acodec": "aac"],
            ["format_id": "drm", "url": "https://cdn.example.com/drm.m3u8", "has_drm": true],
            ["format_id": "dash", "url": "https://cdn.example.com/part", "protocol": "http_dash_segments", "fragments": [["path": "1"]]]
        ]])
        let decoded = try LiveJSONDecoder.decode(body, provider: .ytDLP)
        #expect(decoded.isLive == true)
        #expect(decoded.variants.count == 2)
        #expect(decoded.skipped == 3)
        #expect(try LiveQualityPolicy().select(from: decoded.variants).id == "muxed")
        #expect(throws: LiveResolverError.drmProtected) { try LiveJSONDecoder.decode(try json(["has_drm": true]), provider: .ytDLP) }
        #expect(throws: LiveResolverError.invalidResponse(.ytDLP)) { try LiveJSONDecoder.decode(Data("not JSON".utf8), provider: .ytDLP) }
    }

    @Test func preservesArgumentBoundaryAndRedactsSecrets() throws {
        let url = URL(string: "https://www.youtube.com/watch?v=123&token=secret&cmd=$(touch%20/tmp/never)")!
        for provider in [LiveProvider.streamlink, .ytDLP] {
            let invocation = try LivePrivateToolInput(provider: provider, url: url)
            defer { invocation.cleanup() }
            let args = invocation.arguments
            #expect(!args.contains(url.absoluteString))
            #expect(!args.contains("--exec"))
        }
        let secret = URL(string: "https://cdn.example.com/private-signature/clip.m3u8?token=secret#secret")!
        #expect(LiveRedaction.url(secret) == "https://cdn.example.com/[redacted]")
        let selected = LiveVariant(id: "x", label: "x", url: secret, headers: ["Cookie": "secret"], transport: .hls)
        #expect(!String(describing: selected).contains("secret"))
        #expect(LiveRedaction.headers(["Cookie": "secret"])["Cookie"] == "[redacted]")
    }
    @Test func coordinatorMayPairValidatedSeparateAudioWithoutChangingLegacyBehavior() throws {
        let body = try json(["title":"YouTube", "is_live":false, "formats":[
            ["format_id":"v4k", "url":"https://cdn.example.com/video.mp4", "height":2160, "vcodec":"av01", "acodec":"none"],
            ["format_id":"audio", "url":"https://cdn.example.com/audio.m4a", "vcodec":"none", "acodec":"aac", "abr":128]
        ]])
        let native = try LiveJSONDecoder.decode(body, provider:.ytDLP, allowSeparatedAudio:true)
        let selected = try #require(native.variants.first { !$0.audioOnly })
        #expect(selected.height == 2160)
        #expect(selected.audioURL?.pathExtension == "m4a")
        #expect(native.isLive == false)
        let legacy = try LiveJSONDecoder.decode(body, provider:.ytDLP)
        #expect(legacy.variants.allSatisfy { $0.audioOnly })
        let missing = try json(["formats":[["url":"https://cdn.example.com/video.mp4", "vcodec":"avc1", "acodec":"none"]]])
        #expect(throws: LiveResolverError.noPlayableVariants) { try LiveJSONDecoder.decode(missing,provider:.ytDLP,allowSeparatedAudio:true) }
    }

    @Test func directDoesNotInvokeAHelperAndIsNotAssumedLive() async throws {
        let runner = FixtureLiveRunner(outputs: [])
        let resolver = LiveResolver(capabilities: LiveToolCapabilities(), runner: runner)
        let result = try await resolver.resolve(input: "https://cdn.example.com/movie.m3u8")
        #expect(result.provider == .direct)
        #expect(result.isLive == nil)
        #expect(!result.makeMediaSource().isLiveStream)
        #expect(await runner.calls.isEmpty)
        await #expect(throws: LiveResolverError.missingDependencies) { try await resolver.resolve(input: "https://www.twitch.tv/example") }
    }

    @Test func adapterFallbackAndRefreshUseOriginalPage() async throws {
        let body = try json(["title": "Example", "is_live": true, "formats": [["format_id": "720", "url": "https://cdn.example.com/live.m3u8", "height": 720, "acodec": "aac", "vcodec": "h264", "http_headers": ["Referer": "https://www.twitch.tv/example"]]]])
        let runner = FixtureLiveRunner(outputs: [LiveToolOutput(stdout: Data(), exitCode: 1), .init(stdout: body, exitCode: 0), .init(stdout: Data(), exitCode: 1), .init(stdout: body, exitCode: 0)])
        let resolver = LiveResolver(capabilities: .init(streamlink: URL(fileURLWithPath: "/tool/streamlink"), ytDLP: URL(fileURLWithPath: "/tool/yt-dlp")), runner: runner)
        let first = try await resolver.resolve(input: "https://www.twitch.tv/example")
        #expect(first.provider == .ytDLP)
        #expect(first.makeMediaSource().referer == "https://www.twitch.tv/example")
        _ = try await resolver.refresh(first)
        let calls = await runner.calls
        #expect(calls.count == 4)
        #expect(calls.allSatisfy { !$0.joined().contains("https://www.twitch.tv/example") })
        #expect(await runner.requestURLs.allSatisfy { $0 == "https://www.twitch.tv/example" })
    }

    @Test func processRunnerExecutesArgumentsWithoutShell() async throws {
        let result = try await LiveProcessRunner().run(executable: URL(fileURLWithPath: "/usr/bin/printf"), arguments: ["%s", "$(not-a-command); & |"], timeout: 2)
        #expect(result.exitCode == 0)
        #expect(String(decoding: result.stdout, as: UTF8.self) == "$(not-a-command); & |")
    }

    @Test func processRunnerTimeoutAndOutputLimit() async throws {
        let runner = LiveProcessRunner(maximumOutputBytes: 1024)
        await #expect(throws: LiveResolverError.timedOut) {
            try await runner.run(executable: URL(fileURLWithPath: "/bin/sleep"), arguments: ["5"], timeout: 0.1)
        }
        await #expect(throws: LiveResolverError.outputTooLarge) {
            try await runner.run(executable: URL(fileURLWithPath: "/usr/bin/yes"), arguments: [], timeout: 3)
        }
    }

    @Test(arguments: [false, true])
    func processRunnerVerdictAfterTimeoutWasRecorded(cancel: Bool) async throws {
        var configured = LiveProcessRunner(maximumOutputBytes: 1024)
        configured.usesTimeoutTimer = false
        // What the hook read, checked after run() returned: the hook runs on a GCD thread outside the test's context.
        let readiness = OSAllocatedUnfairLock<Data?>(initialState: nil)
        configured.afterChildStart = { job, stderr in
            // The child signals after writing over the limit and keeps running until stopped.
            // poll() bounds the blocking read: the parent still holds the pipe's write end until the child has exited,
            // so EOF is no guarantee. A child that never signals ends this wait after 10 s and fails the check below
            // instead of hanging the run.
            var pending = pollfd(fd: stderr.fileDescriptor, events: Int16(POLLIN), revents: 0)
            if poll(&pending, 1, 10_000) > 0 { readiness.withLock { $0 = try? stderr.read(upToCount: 1) } }
            job.stop(.timedOut)
            if cancel { job.stop(.cancelled) }
        }
        let runner = configured
        let script = "printf '%s' \"$1\" && printf r >&2 && exec /usr/bin/yes"
        let expected: LiveResolverError = cancel ? .cancelled : .outputTooLarge
        await #expect(throws: expected) {
            try await runner.run(executable: URL(fileURLWithPath: "/bin/sh"),
                                 arguments: ["-c", script, "sh", String(repeating: "x", count: 2048)], timeout: 3)
        }
        #expect(readiness.withLock { $0 } == Data("r".utf8), "The child signalled that it had written over the limit")
    }

    /// With the GCD timer disabled only the drain loop's own deadline can stop the child.
    @Test func processRunnerTimeoutDoesNotDependOnTimer() async throws {
        var configured = LiveProcessRunner()
        configured.usesTimeoutTimer = false
        let runner = configured
        let started = Date()
        await #expect(throws: LiveResolverError.timedOut) {
            try await runner.run(executable: URL(fileURLWithPath: "/bin/sleep"), arguments: ["5"], timeout: 0.1)
        }
        #expect(Date().timeIntervalSince(started) < 4.5)
    }

    @Test func processRunnerCancellationStopsPromptly() async throws {
        // The child sleeps 60 s under a 120 s timeout: only cancellation can end the run early (an uncancelled child gives
        // exit 0 after 60 s or timedOut after 120 s), so the bound is half the child's life, not a scheduler-latency guess.
        let pidFile = FileManager.default.temporaryDirectory.appendingPathComponent("flayer-cancel-\(UUID().uuidString).pid")
        defer { try? FileManager.default.removeItem(at: pidFile) }
        let started = Date()
        let task = Task {
            try await LiveProcessRunner().run(executable: URL(fileURLWithPath: "/bin/sh"),
                                              arguments: ["-c", "echo $$ > '\(pidFile.path)'; exec sleep 60"], timeout: 120)
        }
        // Cancelled on every exit path, so a failed #require cannot leave the 60 s child running.
        defer { task.cancel() }
        let pid = await Self.waitForPid(in: pidFile, deadline: 20)
        let child = try #require(pid)
        #expect(kill(child, 0) == 0)
        task.cancel()
        await #expect(throws: LiveResolverError.cancelled) { try await task.value }
        #expect(Date().timeIntervalSince(started) < 30)
        // The job reaps the child before it returns, so the pid must be gone.
        #expect(kill(child, 0) == -1 && errno == ESRCH)
    }

    /// A child that exited on its own and then receives a late timeout request is a success: stop() ignores a timeout
    /// for a child that is no longer running.
    @Test func processRunnerLateTimeoutForExitedChildIsSuccess() async throws {
        var configured = LiveProcessRunner()
        configured.afterChildExit = { job in job.stop(.timedOut) }
        let runner = configured
        let result = try await runner.run(executable: URL(fileURLWithPath: "/usr/bin/printf"), arguments: ["done"], timeout: 30)
        #expect(result.exitCode == 0)
        #expect(String(decoding: result.stdout, as: UTF8.self) == "done")
    }

    /// With the timer off and a child that ignores SIGTERM, only the job's own loop can end the child (SIGKILL).
    @Test func processRunnerForceKillsChildThatIgnoresTerminate() async throws {
        let pidFile = FileManager.default.temporaryDirectory.appendingPathComponent("flayer-kill-\(UUID().uuidString).pid")
        defer { try? FileManager.default.removeItem(at: pidFile) }
        var configured = LiveProcessRunner()
        configured.usesTimeoutTimer = false
        let runner = configured
        let childLife: TimeInterval = 60
        let script = "$SIG{TERM}='IGNORE'; open(F, '>', $ARGV[0]); print F \"$$\\n\"; close(F); sleep \(Int(childLife))"
        let task = Task {
            try await runner.run(executable: URL(fileURLWithPath: "/usr/bin/perl"), arguments: ["-e", script, pidFile.path], timeout: 300)
        }
        defer { task.cancel() }
        // The child writes its pid only after SIGTERM is ignored, so once the file exists the handler is
        // installed and the stop below cannot arrive before it. Cancellation and timeout share the same
        // SIGTERM then SIGKILL path in the drain loop, so cancelling after the file appeared leaves no timing
        // assumption (a short timeout would race the child's start).
        let child = try #require(await Self.waitForPid(in: pidFile, deadline: 30))
        let stopRequested = Date()
        task.cancel()
        await #expect(throws: LiveResolverError.cancelled) { try await task.value }
        // Bound derived from the child's lifetime: a child left to itself would run 60 s.
        #expect(Date().timeIntervalSince(stopRequested) < childLife / 2)
        #expect(kill(child, 0) == -1 && errno == ESRCH)
    }

    /// Polls for a complete pid file, pausing about 10 ms between checks, until the deadline (seconds).
    private static func waitForPid(in file: URL, deadline: TimeInterval) async -> pid_t? {
        let started = Date()
        while Date().timeIntervalSince(started) < deadline {
            if let text = try? String(contentsOf: file, encoding: .utf8), text.hasSuffix("\n"),
               let value = pid_t(text.trimmingCharacters(in: .whitespacesAndNewlines)) { return value }
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
        return nil
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["FLAYER_LIVE_SMOKE_URL"] != nil))
    func realPublicPageExtraction() async throws {
        let page = try #require(ProcessInfo.processInfo.environment["FLAYER_LIVE_SMOKE_URL"])
        let discovered = LiveToolCapabilities.discover()
        let tools = ProcessInfo.processInfo.environment["FLAYER_LIVE_SMOKE_HELPER"] == "yt-dlp"
            ? LiveToolCapabilities(streamlink: nil, ytDLP: discovered.ytDLP) : discovered
        let result = try await LiveResolver(capabilities: tools, timeout: 35).resolve(input: page)
        #expect(result.provider != .direct)
        #expect(!result.variants.isEmpty)
        #expect(result.selected.url.scheme == "https" || result.selected.url.scheme == "http")
        print("LIVE_SMOKE provider=\(result.provider.rawValue) variants=\(result.variants.count) height=\(result.selected.height) transport=\(result.selected.transport.rawValue)")
    }
}

private actor FixtureLiveRunner: LiveToolRunning {
    var outputs: [LiveToolOutput]
    var calls: [[String]] = []
    var requestURLs: [String] = []
    init(outputs: [LiveToolOutput]) { self.outputs = outputs }
    func run(executable: URL, arguments: [String], timeout: TimeInterval, privateDirectory: URL?) async throws -> LiveToolOutput {
        calls.append(arguments)
        if let last = arguments.last {
            let file = last.hasPrefix("@") ? String(last.dropFirst()) : last
            if let content = try? String(contentsOfFile: file) {
                requestURLs.append(content.trimmingCharacters(in: .whitespacesAndNewlines).replacingOccurrences(of: "url=", with: ""))
            }
        }
        guard !outputs.isEmpty else { throw LiveResolverError.launchFailed }
        return outputs.removeFirst()
    }
}
