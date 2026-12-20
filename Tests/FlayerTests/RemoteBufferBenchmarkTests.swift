import Darwin
import Foundation
import Testing
@testable import Flayer

/// Opt-in timing run. Uses an isolated test home, the development libmpv, and only the in-process
/// loopback fixture. Run serially under the shared heavy-job lock from the buffer benchmark report.
@Suite(.serialized)
struct RemoteBufferBenchmarkTests {
    private static let environment = ProcessInfo.processInfo.environment
    private static let smoke = environment["FLAYER_BUFFER_SMOKE"] == "1"

    enum Profile: String, CaseIterable, Sendable {
        case under = "0.8x", matched = "1.0x", faster = "1.5x", fastest = "3.0x", burst

        func throttle(fileBytesPerSecond: Double) -> BufferBenchmarkDrive.Profile {
            if self == .burst {
                return .alternating(fastBytesPerSecond: 3 * fileBytesPerSecond, fastSeconds: 15,
                                    slowBytesPerSecond: 0.3 * fileBytesPerSecond, slowSeconds: 5)
            }
            let multiplier = Double(rawValue.dropLast())!
            return .steady(bytesPerSecond: fileBytesPerSecond * multiplier)
        }
    }

    struct Trial: Sendable, CustomTestStringConvertible {
        let profile: Profile
        let cached: Bool
        let pause: Bool

        var testDescription: String {
            "\(cached ? "cached" : "direct")-\(profile.rawValue)\(pause ? "-pause" : "")"
        }
    }

    static var trials: [Trial] {
        let selected = environment["FLAYER_BUFFER_CASES"].map { Set($0.split(separator: ",").map(String.init)) }
        let all = Profile.allCases.flatMap { profile in
            [false, true].flatMap { pause in
                [true, false].map { Trial(profile: profile, cached: $0, pause: pause) }
            }
        }
        guard let selected else { return all }
        return all.filter { selected.contains($0.testDescription) }
    }

    @Test(.enabled(if: environment["FLAYER_BUFFER_BENCH"] == "1"))
    func selectedTrialsAreValid() {
        guard let selected = Self.environment["FLAYER_BUFFER_CASES"] else { return }
        #expect(Set(selected.split(separator: ",").map(String.init)) == Set(Self.trials.map(\.testDescription)))
        #expect(!Self.trials.isEmpty)
    }

    @Test(.enabled(if: environment["FLAYER_BUFFER_BENCH"] == "1"), .timeLimit(.minutes(5)), arguments: trials)
    @MainActor
    func measurePlayback(_ trial: Trial) async throws {
        let input = URL(fileURLWithPath: try #require(Self.environment["FLAYER_BUFFER_MEDIA"]))
        let output = URL(fileURLWithPath: try #require(Self.environment["FLAYER_BUFFER_OUTPUT"]))
        let duration = try await Self.fixtureDuration(input)
        let length = try #require(input.resourceValues(forKeys: [.fileSizeKey]).fileSize)
        let fileBytesPerSecond = Double(length) / duration
        if !Self.smoke {
            try #require((240...360).contains(duration), "Expected four to six minutes of synthetic media")
            try #require((34_000_000...40_000_000).contains(fileBytesPerSecond * 8), "Expected approximately 37 Mbit/s")
        }

        let drive = try BufferBenchmarkDrive(file: input, profile: trial.profile.throttle(fileBytesPerSecond: fileBytesPerSecond))
        let origin = try await drive.start()
        defer { drive.stop() }
        let workspace = try ArtworkTestSupport.scratchFolder("buffer-benchmark")
        defer { try? FileManager.default.removeItem(at: workspace) }
        let provider = WebDAVDriveProvider(id: "webdav:buffer-benchmark", displayName: "Buffer Benchmark",
                                          baseURL: origin, credentials: { nil }, downloadDirectory: { workspace })
        let registry = RemoteDriveRegistry()
        registry.setProviders([provider], for: .webDAV)
        let entry = try #require(try await provider.list(provider.rootFolder).first { $0.kind == .media })
        try #require(entry.url == drive.fileURL && entry.size == Int64(length) && entry.etag == drive.etag && entry.modified != nil,
                     "WebDAV fixture must provide usable size and version in its listing")
        let cache = RemoteMediaCache(root: workspace.appendingPathComponent("byte-cache", isDirectory: true), enabled: trial.cached)
        let library = MediaLibrary(databaseURL: workspace.appendingPathComponent("library.sqlite"), artworkDirectories: nil, drives: registry)
        defer { library.close() }
        let configuration = PlaybackCoordinatorConfiguration(defaultEngine: .mpv, softwareRendering: true,
            audioEnabled: false, hardwareDecoding: false, persistHistory: true, playbackRangeStorageURL: nil)
        let defaults = TemporaryDefaults.make()
        let coordinator = PlaybackCoordinator(configuration: configuration,
            playlist: PlaylistStore(fileURL: workspace.appendingPathComponent("playlist.json"), defaults: defaults),
            library: library, commandDefaults: defaults, installsCommandRuntime: false)
        coordinator.drives = registry
        coordinator.remoteCache = cache
        let evidence: Evidence
        do {
            evidence = try await Self.play(trial, entry: entry, drive: drive, coordinator: coordinator,
                                           duration: duration, length: Int64(length))
        } catch {
            await coordinator.shutdown()
            throw error
        }
        await coordinator.shutdown()
        drive.stop()
        var completed = evidence
        completed.requests = drive.snapshot().requests
        try Self.append(completed, to: output)
        print("BUFFER BENCH completed \(trial.testDescription) at \(evidence.samples.last?.position ?? 0) s")
    }

    @MainActor
    private static func play(_ trial: Trial, entry: NetworkShareEntry, drive: BufferBenchmarkDrive,
                             coordinator: PlaybackCoordinator, duration: Double, length: Int64) async throws -> Evidence {
        let started = uptime
        let startLoad = loadAverage()
        print("BUFFER BENCH starting \(trial.testDescription)")
        let firstFrame = Task { @MainActor in
            while uptime - started < 150 {
                try Task.checkCancellation()
                if let core = coordinator.mpv, core.renderer.frameRevision() > 0 { return uptime }
                try await Task.sleep(for: .milliseconds(10))
            }
            throw MPVBackendError.timedOut
        }
        defer { firstFrame.cancel() }
        try await coordinator.open(.init(source: .url(entry.url), enginePreference: .mpv))
        let core = try #require(coordinator.mpv)
        let route = coordinator.remoteCacheRoute
        let fetcher = coordinator.remoteCacheFetcher
        if trial.cached {
            let persistent = try #require(route)
            try #require(fetcher != nil, "Expected observation of the active cache fetcher")
            let writable = await persistent.cache.isWritable
            try #require(writable && persistent.persistent && persistent.identity.totalLength == length &&
                         persistent.source.url.port != entry.url.port,
                         "Expected the production byte-cache relay backed by a writable store")
        } else {
            try #require(route == nil, "Expected direct WebDAV playback")
        }
        let firstFrameAt = try await firstFrame.value
        let version = try await core.propertyString("mpv-version")
        let optionsAtStart = try await core.benchmarkOptions()
        let finishPosition = smoke ? (trial.pause ? 6.0 : 4.0) : (trial.pause ? 40.0 : 150.0)
        let pauseAtPosition = smoke ? 2.0 : 20.0
        let pauseDuration = smoke ? 2.0 : 60.0
        var samples: [Sample] = []
        var pauseStart: Sample?
        var pauseEnd: Sample?
        var persistedRanges: [Range<Int64>] = []
        var nextDiskSample = started
        var nextLog = started + 30
        var peakReadRate = 0.0
        var rateWindowStart = 0

        while uptime - started < 280 {
            let playback = try await core.benchmarkState()
            let now = uptime
            if let route, now >= nextDiskSample {
                // This snapshots the already-queued writes; it never waits for a future write.
                persistedRanges = await route.cache.coveredRanges(for: route.identity)
                nextDiskSample = now + 1
            }
            let ahead = playback.streamPosition.map { position in
                persistedRanges.first { $0.contains(position) }.map { $0.upperBound - position } ?? 0
            }
            // stream-pos is the last packet passed to the decoder, not the demuxer input cursor.
            // Subtract demuxer packet bytes as an estimate; both raw observations are kept as well.
            let lead = ahead.flatMap { ahead in playback.forwardBytes.map { max(0, ahead - $0) } }
            let fetcherState = await fetcher?.benchmarkState()
            let snapshot = drive.snapshot()
            let sample = Sample(at: uptime, position: playback.position, stalled: playback.stalled,
                nativePaused: playback.paused, cacheSeconds: playback.cacheSeconds, forwardBytes: playback.forwardBytes,
                rawInputBytesPerSecond: playback.rawInputBytesPerSecond, streamPosition: playback.streamPosition,
                persistedAheadOfDecoderBytes: route == nil ? nil : ahead, byteCacheLeadEstimate: route == nil ? nil : lead,
                sequentialByteCacheLead: fetcherState?.lead, queuedWriteBytes: fetcherState?.queued,
                bytesSentByStub: snapshot.bytesSent,
                activeGETCount: snapshot.activeGETCount)
            samples.append(sample)
            while rateWindowStart + 1 < samples.count && sample.at - samples[rateWindowStart + 1].at >= 1 {
                rateWindowStart += 1
            }
            let reference = samples[rateWindowStart]
            let ratePeriod = sample.at - reference.at
            if ratePeriod >= 1 { peakReadRate = max(peakReadRate, Double(sample.bytesSentByStub - reference.bytesSentByStub) / ratePeriod) }

            if trial.pause, pauseStart == nil, sample.position >= pauseAtPosition {
                try await core.pause()
                pauseStart = sample
            } else if let pauseStart, pauseEnd == nil, sample.at - pauseStart.at >= pauseDuration {
                try await core.play()
                pauseEnd = sample
            }
            if sample.position >= finishPosition && (!trial.pause || pauseEnd != nil) { break }
            let state = await core.playbackSnapshot()
            try #require(state.state != .failed && state.state != .ended, "Unexpected end of benchmark playback")
            if now >= nextLog {
                print("BUFFER BENCH \(trial.testDescription) media=\(sample.position) cache=\(sample.cacheSeconds ?? 0) seconds")
                nextLog = now + 30
            }
            try await Task.sleep(for: .milliseconds(100))
        }
        let end = try #require(samples.last)
        try #require(end.position >= finishPosition && (!trial.pause || pauseEnd != nil),
                     "Benchmark did not complete its requested playback interval")
        try #require(samples.contains { $0.cacheSeconds != nil && $0.forwardBytes != nil },
                     "The loaded libmpv must expose the demuxer cache observations")
        let diskBytes = route == nil ? nil : await route?.cache.usage()
        if trial.cached { try #require((diskBytes ?? 0) > 0, "Cache-backed trial wrote no media bytes") }
        let optionsAtEnd = try await core.benchmarkOptions()
        return Evidence(id: trial.testDescription, smoke: smoke, startedAt: started, firstFrameAt: firstFrameAt,
            measuredAt: Date(), libmpv: version, fixtureDuration: duration, fixtureBytes: length,
            loadAverageAtStart: startLoad, loadAverageAtEnd: loadAverage(),
            optionsAtStart: optionsAtStart, optionsAtEnd: optionsAtEnd,
            pauseStart: pauseStart, pauseEnd: pauseEnd, peakOneSecondReadBytesPerSecond: peakReadRate,
            diskBytes: diskBytes, samples: samples)
    }

    private static var uptime: Double { ProcessInfo.processInfo.systemUptime }

    private static func loadAverage() -> [Double] {
        var values = [Double](repeating: 0, count: 3)
        let count = getloadavg(&values, 3)
        return Array(values.prefix(max(0, Int(count))))
    }

    private static func fixtureDuration(_ input: URL) async throws -> Double {
        let ffprobe = try #require(ArtworkTestSupport.ffprobe)
        let result = try await BackendProcess.run(executable: ffprobe,
            arguments: ["-v", "error", "-show_entries", "format=duration", "-of", "csv=p=0", input.path], timeout: 10)
        try #require(result.status == 0, "Could not inspect the synthetic fixture duration")
        let text = String(decoding: result.stdout, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        let seconds = try #require(Double(text))
        try #require(seconds.isFinite && seconds > 0)
        return seconds
    }

    private static func append(_ evidence: Evidence, to output: URL) throws {
        if !FileManager.default.fileExists(atPath: output.path) { try Data().write(to: output) }
        let handle = try FileHandle(forWritingTo: output)
        defer { try? handle.close() }
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        var line = try encoder.encode(evidence)
        line.append(0x0A)
        try handle.seekToEnd()
        try handle.write(contentsOf: line)
    }

    private struct Evidence: Encodable {
        let id: String
        let smoke: Bool
        let startedAt: Double
        let firstFrameAt: Double
        let measuredAt: Date
        let libmpv: String?
        let fixtureDuration: Double
        let fixtureBytes: Int64
        let loadAverageAtStart: [Double]
        let loadAverageAtEnd: [Double]
        let optionsAtStart: [String: Double]
        let optionsAtEnd: [String: Double]
        let pauseStart: Sample?
        let pauseEnd: Sample?
        let peakOneSecondReadBytesPerSecond: Double
        let diskBytes: Int64?
        let samples: [Sample]
        var requests: [BufferBenchmarkDrive.Request] = []
    }

    private struct Sample: Encodable {
        let at: Double
        let position: Double
        let stalled: Bool
        let nativePaused: Bool
        let cacheSeconds: Double?
        let forwardBytes: Int64?
        let rawInputBytesPerSecond: Double?
        let streamPosition: Int64?
        let persistedAheadOfDecoderBytes: Int64?
        let byteCacheLeadEstimate: Int64?
        let sequentialByteCacheLead: Int64?
        let queuedWriteBytes: Int64?
        let bytesSentByStub: Int64
        let activeGETCount: Int
    }
}

private extension MPVBackend {
    func benchmarkOptions() throws -> [String: Double] {
        let names = ["demuxer-max-bytes", "demuxer-max-back-bytes", "cache-secs", "cache-pause-wait"]
        var options: [String: Double] = [:]
        for name in names { options[name] = try propertyDouble("options/\(name)") }
        return options
    }

    func benchmarkState() throws -> (position: Double, stalled: Bool, paused: Bool, cacheSeconds: Double?,
                                     forwardBytes: Int64?, rawInputBytesPerSecond: Double?, streamPosition: Int64?) {
        let cacheState = try propertyJSON("demuxer-cache-state")
        let position = try propertyDouble("time-pos") ?? 0
        let stalled = try propertyFlag("paused-for-cache") ?? false
        let paused = try propertyFlag("pause") ?? false
        let cacheSeconds = try propertyDouble("demuxer-cache-duration")
        let forwardBytes = cacheState["fw-bytes"].double.flatMap(Int64.init(exactly:))
        let rawInputBytesPerSecond = cacheState["raw-input-rate"].double
        let streamPosition = try propertyDouble("stream-pos").flatMap(Int64.init(exactly:))
        return (position, stalled, paused, cacheSeconds, forwardBytes, rawInputBytesPerSecond, streamPosition)
    }
}

private extension RemoteRangeFetcher {
    func benchmarkState() -> (lead: Int64?, queued: Int64) {
        (sequentialLeadBytes(), pendingWriteBytesCount())
    }
}
