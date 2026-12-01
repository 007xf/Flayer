import AppKit
import Darwin
import Foundation
import Testing
@testable import Flayer

/// Hand-advanced monotonic clock for the idle watchdog.
private final class ManualClock: @unchecked Sendable {
    private let lock = NSLock()
    private var seconds: TimeInterval = 1_000
    func read() -> TimeInterval { lock.lock(); defer { lock.unlock() }; return seconds }
    func advance(_ delta: TimeInterval) { lock.lock(); seconds += delta; lock.unlock() }
}

private func privateFolder() throws -> URL {
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent("Flayer-safety-" + UUID().uuidString, isDirectory: true)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
    return folder
}

private func executableScript(_ body: String, in folder: URL, named name: String = "simulated-ffmpeg") throws -> URL {
    let url = folder.appendingPathComponent(name)
    try body.write(to: url, atomically: false, encoding: .utf8)
    try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: url.path)
    return url
}

@Suite("Extraction watchdog and secrets")
struct ExtractionSafetyTests {
    @Test func relayDeliveryKeepsTheProbeAliveBeforeAnyDecodedPosition() {
        let clock = ManualClock()
        let watchdog = AudioExtractor.IdleWatchdog(limit: AudioExtractor.idleLimit) { clock.read() }
        for _ in 0..<3 {
            clock.advance(45)
            #expect(!watchdog.isIdle)
            watchdog.receivedBytes(4096)
        }
        clock.advance(59)
        watchdog.receivedBytes(0)
        #expect(!watchdog.isIdle)
        clock.advance(2)
        #expect(watchdog.isIdle)
    }

    @Test func absoluteExtractionLimitIsThreeHours() {
        #expect(AudioExtractor.absoluteLimit == 10_800)
    }

    @Test func watchdogReportsThreeHourCeilingSeparatelyFromAStall() {
        let clock = ManualClock()
        let watchdog = AudioExtractor.IdleWatchdog(limit: AudioExtractor.idleLimit) { clock.read() }
        clock.advance(AudioExtractor.absoluteLimit - 1)
        watchdog.receivedBytes(4096)
        #expect(!watchdog.shouldStop)
        clock.advance(1)
        watchdog.receivedBytes(4096)
        #expect(watchdog.shouldStop)
        #expect(watchdog.timeoutError == .timeLimit)

        let stalled = AudioExtractor.IdleWatchdog(limit: AudioExtractor.idleLimit) { clock.read() }
        clock.advance(AudioExtractor.idleLimit + 1)
        #expect(stalled.shouldStop)
        #expect(stalled.timeoutError == .network)
    }

    @Test(arguments: ["127.1", "0x7f.1", "2130706433", "0177.0.0.1"])
    func numericLoopbackSpellingIsPrivate(host: String) {
        #expect(LoopbackAudioRelay.isPrivateHost(host))
    }

    @Test func watchdogFiresOnlyWhenThePositionStopsAdvancing() {
        let clock = ManualClock()
        let watchdog = AudioExtractor.IdleWatchdog(limit: 60) { clock.read() }
        clock.advance(59)
        #expect(!watchdog.isIdle)
        clock.advance(2)
        #expect(watchdog.isIdle)
        let decoder = AudioExtractor.ProgressDecoder(duration: nil, watchdog: watchdog, update: nil)
        decoder.receive(Data("out_time_us=1000000\nprogress=continue\n".utf8))
        #expect(!watchdog.isIdle, "A larger position is progress, with or without a known duration")
        clock.advance(61)
        decoder.receive(Data("out_time_us=1000000\nprogress=continue\n".utf8))
        #expect(watchdog.isIdle, "ffmpeg repeats the position while it waits for data; that is not progress")
        decoder.receive(Data("out_time_us=1500000\n".utf8))
        #expect(!watchdog.isIdle)
    }

    /// A feature-length file takes far longer than the old fixed five minutes, as long as the position keeps advancing.
    /// A source that stops delivering is cut off by the idle watchdog on the injected clock, not by the wall clock.
    /// The time limit is a bound for the run, not a wait: without the watchdog this test would never finish.
    @Test(.timeLimit(.minutes(1))) func stalledRelayExtractionFailsAsNetworkAndRemovesTheOutput() async throws {
        let folder = try privateFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let output = folder.appendingPathComponent("01 audio.wav")
        guard mkfifo(output.path + ".gate", 0o600) == 0 else { throw POSIXError(.EIO) }
        let executable = try executableScript("""
        #!/bin/sh
        for argument do last=$argument; done
        printf staged > "$last"
        printf 'out_time_us=1000000\\n'
        exec /bin/cat "$last.gate"
        """, in: folder)
        let fixture = try LoopbackHTTPServer { _ in .init(headers: ["Content-Type": "video/x-matroska"], body: Data("unused".utf8)) }
        defer { fixture.stop() }
        let base = try await fixture.start()
        let source = MediaSource(url: base.appendingPathComponent("film.mkv"), kind: .url)
        let clock = ManualClock()
        let progress = AsyncStream<Double>.makeStream()
        let task = Task {
            defer { progress.continuation.finish() }
            try await AudioExtractor(executableURL: executable, idleLimit: 60, clock: { clock.read() })
                .extract(from: source, to: output, duration: 2, progress: { progress.continuation.yield($0) })
        }
        defer { task.cancel() }
        var values = progress.stream.makeAsyncIterator()
        #expect(await values.next() == 0)
        #expect(await values.next() == 0.5)
        clock.advance(61)
        do { try await task.value; Issue.record("Expected the stalled extraction to fail") }
        catch AudioExtractionError.network { }
        #expect(!FileManager.default.fileExists(atPath: output.path))
    }

    @Test func credentialsNeverReachFFmpegArgumentsOrEnvironment() async throws {
        let folder = try privateFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let output = folder.appendingPathComponent("01 audio.wav")
        let executable = try executableScript("""
        #!/bin/sh
        for argument do last=$argument; done
        dir=$(dirname "$last")
        /usr/bin/printf '%s\\n' "$@" > "$dir/argv.txt"
        /usr/bin/env > "$dir/env.txt"
        /usr/bin/head -c 200 /dev/zero > "$last"
        exit 0
        """, in: folder)
        let fixture = try LoopbackHTTPServer { _ in .init(body: Data("unused".utf8)) }
        defer { fixture.stop() }
        let base = try await fixture.start()
        var components = try #require(URLComponents(url: base.appendingPathComponent("film.mkv"), resolvingAgainstBaseURL: false))
        components.user = "fake-user"
        components.password = "fake-password"
        components.queryItems = [URLQueryItem(name: "signature", value: "fake-signed-query-value")]
        var source = MediaSource(url: try #require(components.url), kind: .url)
        source.headers = ["Authorization": "Fake fixture-auth-value", "Cookie": "fixture-cookie=only-here"]
        source.userAgent = "Fake-Agent-Value/1"
        source.referer = "https://fake-referer-value.invalid/page"
        try await AudioExtractor(executableURL: executable).extract(from: source, to: output, duration: 1)
        let argv = try String(contentsOf: folder.appendingPathComponent("argv.txt"), encoding: .utf8)
        let environment = try String(contentsOf: folder.appendingPathComponent("env.txt"), encoding: .utf8)
        #expect(argv.contains("http://127.0.0.1:"), "ffmpeg receives only the relay endpoint")
        #expect(!argv.contains("-headers") && !argv.contains("-cookies"))
        for secret in ["fake-user", "fake-password", "fake-signed-query-value", "fixture-auth-value", "fixture-cookie",
                       "only-here", "Fake-Agent-Value", "fake-referer-value"] {
            #expect(!argv.contains(secret), "\(secret) must not be on the ffmpeg command line")
            #expect(!environment.contains(secret), "\(secret) must not be in the ffmpeg environment")
        }
        #expect(fixture.requests.isEmpty, "The fake ffmpeg never asked the relay for anything")
    }

    @Test func redirectToAnotherOriginGetsNoAuthorizationOrCookie() async throws {
        let second = try LoopbackHTTPServer { _ in
            .init(headers: ["Content-Type": "video/mp4"], body: Data("payload-bytes-for-the-fixture".utf8))
        }
        defer { second.stop() }
        let secondBase = try await second.start()
        let first = try LoopbackHTTPServer { _ in .redirect(secondBase.appendingPathComponent("media.mp4").absoluteString) }
        defer { first.stop() }
        let firstBase = try await first.start()
        let relay = try LoopbackAudioRelay(upstream: firstBase.appendingPathComponent("video.mp4"), headers: [
            "Authorization": "Fake fixture-auth-value", "Cookie": "fixture-cookie=only-here"
        ])
        defer { relay.close() }
        let endpoint = try await relay.start()
        let session = URLSession(configuration: BoundedHTTPTransfer.hardenedConfiguration(timeout: 5))
        defer { session.invalidateAndCancel() }
        let (data, response) = try await session.data(from: endpoint)
        #expect((response as? HTTPURLResponse)?.statusCode == 200)
        #expect(data == Data("payload-bytes-for-the-fixture".utf8))
        let origin = try #require(first.requests.first)
        #expect(origin.header("authorization") == "Fake fixture-auth-value")
        #expect(origin.header("cookie") == "fixture-cookie=only-here")
        let redirected = try #require(second.requests.first)
        #expect(second.requests.count == 1)
        #expect(redirected.header("authorization") == nil)
        #expect(redirected.header("cookie") == nil)
    }

    @Test func playlistSegmentsOnAnotherOriginGetNoAuthorizationOrCookie() async throws {
        let second = try LoopbackHTTPServer { _ in
            .init(headers: ["Content-Type": "video/mp2t"], body: Data("segment-bytes-for-the-fixture".utf8))
        }
        defer { second.stop() }
        let secondBase = try await second.start()
        let segment = secondBase.appendingPathComponent("clip.ts").absoluteString
        let first = try LoopbackHTTPServer { _ in
            .text("#EXTM3U\n#EXT-X-TARGETDURATION:3\n#EXTINF:3.0,\n\(segment)\n#EXT-X-ENDLIST\n", type: "application/vnd.apple.mpegurl")
        }
        defer { first.stop() }
        let firstBase = try await first.start()
        let relay = try LoopbackAudioRelay(upstream: firstBase.appendingPathComponent("vod.m3u8"), headers: [
            "Authorization": "Fake fixture-auth-value", "Cookie": "fixture-cookie=only-here"
        ])
        defer { relay.close() }
        let endpoint = try await relay.start()
        let session = URLSession(configuration: BoundedHTTPTransfer.hardenedConfiguration(timeout: 5))
        defer { session.invalidateAndCancel() }
        let (playlist, _) = try await session.data(from: endpoint)
        let line = try #require(String(decoding: playlist, as: UTF8.self).split(whereSeparator: \.isNewline).first { $0.hasPrefix("http:") })
        let (data, response) = try await session.data(from: try #require(URL(string: String(line))))
        #expect((response as? HTTPURLResponse)?.statusCode == 200)
        #expect(data == Data("segment-bytes-for-the-fixture".utf8))
        #expect(first.requests.first?.header("authorization") == "Fake fixture-auth-value")
        let fetched = try #require(second.requests.first)
        #expect(fetched.header("authorization") == nil && fetched.header("cookie") == nil)
    }

    @Test func relayRefusesPrivateTargetsUnlessTheOriginIsPrivate() throws {
        func url(_ text: String) throws -> URL { try #require(URL(string: text)) }
        let publicOrigin = try url("https://dav.example.invalid/film.mkv")
        for target in ["https://127.0.0.1/a.ts", "https://localhost/a.ts", "https://192.168.1.20/a.ts", "https://10.1.2.3/a.ts",
                       "https://172.20.0.1/a.ts", "https://169.254.169.254/latest", "https://[::1]/a.ts", "https://[fe80::1]/a.ts",
                       "https://[fd00::1]/a.ts", "https://[::ffff:192.168.0.1]/a.ts", "https://nas/a.ts", "https://printer.local/a.ts",
                       "http://cdn.example.invalid/a.ts"] {
            #expect(!LoopbackAudioRelay.admits(try url(target), origin: publicOrigin, current: publicOrigin), "\(target)")
        }
        for target in ["https://cdn.example.invalid/a.ts", "https://8.8.8.8/a.ts", "https://172.32.0.1/a.ts", "https://[2606:4700::1]/a.ts"] {
            #expect(LoopbackAudioRelay.admits(try url(target), origin: publicOrigin, current: publicOrigin), "\(target)")
        }
        #expect(LoopbackAudioRelay.admits(try url("http://dav.example.invalid/other.ts"), origin: publicOrigin,
                                          current: try url("http://dav.example.invalid/x")),
                "The same origin as the referencing document is always fine")
        let lan = try url("http://192.168.1.10:5005/film.mkv")
        #expect(LoopbackAudioRelay.admits(try url("http://192.168.1.11/a.ts"), origin: lan, current: lan))
        #expect(LoopbackAudioRelay.admits(try url("https://cdn.example.invalid/a.ts"), origin: lan, current: lan))
        #expect(!LoopbackAudioRelay.admits(try url("http://cdn.example.invalid/a.ts"), origin: lan, current: lan))
    }
}

@MainActor
@Suite("Transcript history guards") struct TranscriptHistoryGuardTests {
    private final class FakeSpeech: AITranscriber, @unchecked Sendable {
        let identifier = "fake", displayName = "Fake", isAvailable = true
        let beforeResult: @Sendable () async -> Void
        init(beforeResult: @escaping @Sendable () async -> Void = {}) { self.beforeResult = beforeResult }
        func transcribe(mediaURL: URL, language: String, progress: ((Double) -> Void)?) async throws -> [SubtitleCue] {
            try await transcribe(audioURL: mediaURL, language: language, progress: progress)
        }
        func transcribe(audioURL: URL, language: String, progress: ((Double) -> Void)?) async throws -> [SubtitleCue] {
            await beforeResult()
            return [SubtitleCue(start: 0, end: 1, text: "Hello")]
        }
        func cancel() {}
    }

    @MainActor private struct Harness {
        let folder: URL
        let cacheRoot: URL
        let cache: FlayerTranscriptCache
        let coordinator: PlaybackCoordinator
        let input: TranscriptionInput

        init(history: Bool) throws {
            _ = NSApplication.shared
            folder = try privateFolder()
            cacheRoot = folder.appendingPathComponent("Cache", isDirectory: true)
            cache = FlayerTranscriptCache(directory: cacheRoot)
            let movie = folder.appendingPathComponent("movie.wav")
            try Self.silence().write(to: movie)
            // Never persists to the user's defaults: history is switched on only after the coordinator exists.
            let defaults = TemporaryDefaults.make()
            coordinator = PlaybackCoordinator(
                configuration: .init(softwareRendering: true, audioEnabled: false, persistHistory: false),
                playlist: PlaylistStore(fileURL: folder.appendingPathComponent("playlist.json")),
                library: MediaLibrary(databaseURL: folder.appendingPathComponent("library.sqlite")),
                commandDefaults: defaults)
            coordinator.transcriptCache = cache
            coordinator.configuration.persistHistory = history
            coordinator.adoptOpenedItemForTesting(MediaSource(url: movie, kind: .file))
            input = TranscriptionInput(kind: .localFile, displayName: "movie", playbackGeneration: coordinator.generation)
        }

        var hasIndex: Bool { FileManager.default.fileExists(atPath: cacheRoot.appendingPathComponent("v1").path) }

        func finish() async {
            await coordinator.shutdown()
            coordinator.library.close()
            try? FileManager.default.removeItem(at: folder)
        }

        /// One second of 16 kHz mono silence.
        private static func silence() -> Data {
            let audioBytes: UInt32 = 32_000
            var bytes = Data("RIFF".utf8)
            func append<T: FixedWidthInteger>(_ value: T) {
                var littleEndian = value.littleEndian
                withUnsafeBytes(of: &littleEndian) { bytes.append(contentsOf: $0) }
            }
            append(audioBytes + 36)
            bytes.append(contentsOf: "WAVEfmt ".utf8)
            append(UInt32(16)); append(UInt16(1)); append(UInt16(1)); append(UInt32(16_000)); append(UInt32(32_000))
            append(UInt16(2)); append(UInt16(16))
            bytes.append(contentsOf: "data".utf8)
            append(audioBytes)
            bytes.append(Data(count: Int(audioBytes)))
            return bytes
        }
    }

    private static let options = TranscriptionPipelineOptions(spokenLanguage: "en")

    private func run(_ harness: Harness, speech: FakeSpeech = FakeSpeech()) async -> TranscriptionPipelineState {
        let job = PlaybackTranscriptionJob(coordinator: harness.coordinator, input: harness.input, speech: speech,
                                           engine: .whisper, model: nil, options: Self.options)
        await job.start(options: Self.options).value
        return job.pipeline.state
    }

    @Test func aJobPublishesWhenHistoryIsOnThroughout() async throws {
        let harness = try Harness(history: true)
        let state = await run(harness)
        #expect(state.outcome == .finished)
        let identity = try #require(await harness.coordinator.transcriptionIdentity(for: harness.input))
        let entry = try #require(await harness.cache.lookup(identity))
        #expect(entry.manifest.lineCount == 1)
        await harness.finish()
    }

    @Test func aJobStartedWithHistoryOffNeverCreatesAnEntry() async throws {
        let harness = try Harness(history: false)
        let state = await run(harness)
        #expect(state.outcome == .finished)
        #expect(!FileManager.default.fileExists(atPath: harness.cacheRoot.path), "Nothing is written while history is off")
        await harness.finish()
    }

    @Test func turningHistoryOffDuringAJobPreventsPublication() async throws {
        let harness = try Harness(history: true)
        let coordinator = harness.coordinator
        let state = await run(harness, speech: FakeSpeech { await MainActor.run { coordinator.configuration.persistHistory = false } })
        #expect(state.outcome == .finished)
        #expect(!harness.hasIndex)
        await harness.finish()
    }

    @Test func clearingTheCacheDuringAJobPreventsPublication() async throws {
        let harness = try Harness(history: true)
        let cache = harness.cache
        let state = await run(harness, speech: FakeSpeech { await MainActor.run { cache.clear() } })
        #expect(state.outcome == .finished)
        #expect(!harness.hasIndex)
        await harness.finish()
    }

    @Test func automaticReuseAndLookupNeedHistory() async throws {
        let harness = try Harness(history: true)
        _ = await run(harness)
        let variant = TranscriptVariant(engine: .whisper, model: nil, options: Self.options)
        let coordinator = harness.coordinator
        let input = harness.input
        #expect(await coordinator.automaticTranscript(for: input, history: true, preference: true) != nil)
        #expect(await coordinator.automaticTranscript(for: input, history: false, preference: true) == nil)
        #expect(await coordinator.automaticTranscript(for: input, history: true, preference: false) == nil)
        let entry = try #require(await coordinator.cachedTranscript(for: input, variant: variant))
        #expect(try await coordinator.useCachedTranscript(entry, for: input))
        coordinator.configuration.persistHistory = false
        #expect(await coordinator.cachedTranscript(for: input, variant: variant) == nil)
        await #expect(throws: CancellationError.self) { try await coordinator.useCachedTranscript(entry, for: input) }
        await harness.finish()
    }

    @Test func aCachedTranscriptIsHeldForMPVWithOneNoticeAndNoEngineSwitch() async throws {
        let harness = try Harness(history: true)
        let coordinator = harness.coordinator
        coordinator.model.engine = .avfoundation
        let token = coordinator.generation
        let first = harness.folder.appendingPathComponent("first.srt"), second = harness.folder.appendingPathComponent("second.srt")
        try Data("1\n00:00:00,000 --> 00:00:01,000\nHello\n".utf8).write(to: first)
        try Data("1\n00:00:00,000 --> 00:00:01,000\nHallo\n".utf8).write(to: second)
        var events = coordinator.events.makeAsyncIterator()
        func notices() async -> [String] {
            coordinator.announceMessage("sentinel", symbol: nil)
            var found: [String] = []
            while let event = await events.next() {
                guard case .message(let text, _) = event else { continue }
                if text == "sentinel" { break }
                found.append(text)
            }
            return found
        }
        let notice = FL("已有识别好的字幕，切换到 mpv 内核后显示。")
        let attached = await coordinator.attachDiscoveredSubtitles([.init(url: first, language: nil)], token: token, selection: nil, cached: true)
        #expect(!attached)
        #expect(coordinator.subtitlesHeldForMPV == [first])
        #expect(await notices() == [notice])
        _ = await coordinator.attachDiscoveredSubtitles([.init(url: second, language: nil)], token: token, selection: nil, cached: true)
        #expect(coordinator.subtitlesHeldForMPV == [first, second])
        #expect(await notices().isEmpty, "One notice per opened item")
        #expect(coordinator.model.engine == .avfoundation, "No automatic switch to mpv after playback started")
        // History off: a cached transcript is not attached at all, and says nothing.
        coordinator.configuration.persistHistory = false
        let third = harness.folder.appendingPathComponent("third.srt")
        try Data().write(to: third)
        _ = await coordinator.attachDiscoveredSubtitles([.init(url: third, language: nil)], token: token, selection: nil, cached: true)
        #expect(coordinator.subtitlesHeldForMPV == [first, second])
        #expect(await notices().isEmpty)
        await harness.finish()
    }
}

@Suite("Failed translation keeps the recognition")
@MainActor struct RecognitionPublicationTests {
    private struct Published { let state: TranscriptionPipelineState; let options: TranscriptionPipelineOptions; let translated: Int? }

    private func run(spoken: String, translate: @escaping @MainActor (TranscriptionTranslationRequest, @escaping @MainActor (Double) -> Void) async throws -> TranscriptionTranslationOutput) async throws -> (TranscriptionPipeline, [Published], URL) {
        let files = TranscriptionScratchFiles()
        try files.prepare()
        let raw = files.folder.appendingPathComponent("transcript.srt")
        let options = TranscriptionPipelineOptions(translates: true, targetLanguage: "fr", spokenLanguage: spoken)
        let pipeline = TranscriptionPipeline(options: options)
        var published: [Published] = []
        let dependencies = TranscriptionPipelineDependencies(
            transcribe: { _ in .init(cues: [.init(start: 0, end: 1, text: "Hello")], detectedLanguage: nil, note: nil) },
            cancelTranscription: {},
            writeTranscript: { _ in try Data("staged".utf8).write(to: raw); return raw },
            loadTranscript: { _, _ in },
            translate: translate,
            publish: { state, options, translated in published.append(.init(state: state, options: options, translated: translated)) },
            discardStaging: { files.discard() })
        await pipeline.start(options: options, dependencies: dependencies).value
        defer { files.discard() }
        return (pipeline, published, raw)
    }

    @Test func aTranslationFailurePublishesTheRawTranscriptAsItsOwnVariant() async throws {
        let (pipeline, published, raw) = try await run(spoken: "en") { _, _ in throw URLError(.timedOut) }
        guard case .failed(.translate, _)? = pipeline.state.outcome else { Issue.record("Expected a failed translation"); return }
        let only = try #require(published.first)
        #expect(published.count == 1)
        #expect(!only.options.translates)
        #expect(only.translated == nil)
        #expect(only.state.transcriptFile == raw && only.state.translatedFile == nil)
        let variant = TranscriptVariant(engine: .whisper, options: only.options)
        #expect(variant.targetLanguage == nil && variant != TranscriptVariant(engine: .whisper, options: .init(translates: true, targetLanguage: "fr", spokenLanguage: "en")))
    }

    @Test func aMissingSourceLanguagePublishesTheRawTranscriptToo() async throws {
        let (pipeline, published, _) = try await run(spoken: "auto") { _, _ in throw URLError(.timedOut) }
        guard case .failed(.translate, _)? = pipeline.state.outcome else { Issue.record("Expected a failed translation"); return }
        #expect(published.count == 1 && !(published.first?.options.translates ?? true))
    }

    @Test func aCancelledTranslationPublishesNothing() async throws {
        let (pipeline, published, _) = try await run(spoken: "en") { _, _ in throw CancellationError() }
        #expect(pipeline.state.outcome == .cancelled(.translate))
        #expect(published.isEmpty)
    }
}
