import AVFoundation
import Darwin
import Dispatch
import Foundation
import Network
import os
import Testing
@testable import Flayer

@Suite("Audio extraction")
struct AudioExtractorTests {
    @Test func extractsMonoPCMFromSignedLoopbackURL() async throws {
        let ffmpeg = try #require(BackendToolLocator.executable("ffmpeg"))
        let samples = Self.stereoWAV()
        let fixture = try LoopbackHTTPServer { request in
            guard request.query["signature"] == "fake-loopback", request.header("authorization") == "Fake fixture" else {
                return .unauthorized
            }
            return .init(headers: ["Content-Type": "audio/wav"], body: samples)
        }
        defer { fixture.stop() }
        let base = try await fixture.start()
        var url = try #require(URLComponents(url: base.appendingPathComponent("source.wav"), resolvingAgainstBaseURL: false))
        url.queryItems = [.init(name: "signature", value: "fake-loopback")]
        var source = MediaSource(url: try #require(url.url), kind: .url)
        source.headers["Authorization"] = "Fake fixture"
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: folder) }
        let output = folder.appendingPathComponent("01 audio.wav")
        let progress = AsyncStream<Double>.makeStream()
        try await AudioExtractor(executableURL: ffmpeg).extract(from: source, to: output, duration: 1) {
            progress.continuation.yield($0)
        }
        progress.continuation.finish()
        let audio = try AVAudioFile(forReading: output)
        #expect(audio.fileFormat.channelCount == 1)
        #expect(audio.fileFormat.sampleRate == 16_000)
        #expect(audio.fileFormat.commonFormat == .pcmFormatInt16)
        #expect(audio.length == 16_000)
        var fractions: [Double] = []
        for await fraction in progress.stream { fractions.append(fraction) }
        #expect(fractions.first == 0)
        #expect(fractions.contains { $0 > 0 && $0 < 1 })
        #expect(fractions.last == 1)
    }

    private static func stereoWAV() -> Data {
        let audioBytes: UInt32 = 8_000 * 2 * 2
        var bytes = Data("RIFF".utf8)
        func append<T: FixedWidthInteger>(_ value: T) {
            var littleEndian = value.littleEndian
            withUnsafeBytes(of: &littleEndian) { bytes.append(contentsOf: $0) }
        }
        append(audioBytes + 36)
        bytes.append(contentsOf: "WAVEfmt ".utf8)
        append(UInt32(16))
        append(UInt16(1))
        append(UInt16(2))
        append(UInt32(8_000))
        append(UInt32(32_000))
        append(UInt16(4))
        append(UInt16(16))
        bytes.append(contentsOf: "data".utf8)
        append(audioBytes)
        bytes.append(Data(count: Int(audioBytes)))
        return bytes
    }

    @Test func relayForwardsRangeAndCredentialsWithoutPuttingThemOnArguments() async throws {
        let fixture = try LoopbackHTTPServer { _ in
            .init(headers: ["Content-Type": "video/mp4"], body: Data("abcdef".utf8))
        }
        defer { fixture.stop() }
        let base = try await fixture.start()
        var upstream = try #require(URLComponents(url: base.appendingPathComponent("video.mp4"), resolvingAgainstBaseURL: false))
        upstream.user = "fake-user"
        upstream.password = "fake-password"
        upstream.queryItems = [URLQueryItem(name: "signature", value: "fake-query-value")]
        let relay = try LoopbackAudioRelay(upstream: try #require(upstream.url), headers: [
            "Authorization": "Fake fixture-auth", "Cookie": "fixture=only"
        ])
        defer { relay.close() }
        let endpoint = try await relay.start()
        let output = URL(fileURLWithPath: "/unused/01 audio.wav")
        let argv = AudioExtractor.arguments(input: endpoint, output: output)
        let inputIndex = try #require(argv.firstIndex(of: "-i"))
        #expect(argv[inputIndex + 1] == endpoint.absoluteString)
        #expect(argv.suffix(3) == ["-f", "wav", output.path])
        #expect(argv.contains("16000"))
        #expect(!argv.joined(separator: " ").contains("fake-"))
        #expect(!argv.joined(separator: " ").contains("fixture"))
        #expect(endpoint.host == "127.0.0.1")
        #expect(endpoint.query == nil)
        let session = URLSession(configuration: BoundedHTTPTransfer.hardenedConfiguration(timeout: 5))
        defer { session.invalidateAndCancel() }
        var request = URLRequest(url: endpoint)
        request.setValue("bytes=2-4", forHTTPHeaderField: "Range")
        let (data, response) = try await session.data(for: request)
        #expect((response as? HTTPURLResponse)?.statusCode == 206)
        #expect((response as? HTTPURLResponse)?.value(forHTTPHeaderField: "Content-Range") == "bytes 2-4/6")
        #expect(data == Data("cde".utf8))
        let recorded = try #require(fixture.requests.first)
        #expect(recorded.path == "/video.mp4")
        #expect(recorded.query["signature"] == "fake-query-value")
        #expect(recorded.header("authorization") == "Fake fixture-auth")
        #expect(recorded.header("cookie") == "fixture=only")
        #expect(recorded.header("range") == "bytes=2-4")
        let (_, denied) = try await session.data(from: endpoint.deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("guessed").appendingPathComponent("0.mp4"))
        #expect((denied as? HTTPURLResponse)?.statusCode == 404)
        #expect(fixture.requests.count == 1)
    }

    @Test func relayMapsHTTPExpiryAndRewritesVODPlaylistURLs() async throws {
        let fixture = try LoopbackHTTPServer { request in
            switch request.path {
            case "/vod.m3u8":
                return .text("#EXTM3U\n#EXT-X-TARGETDURATION:3\n#EXTINF:3.0,\nclip.ts?signature=fake-segment\n#EXT-X-ENDLIST\n",
                             type: "application/vnd.apple.mpegurl")
            case "/clip.ts": return .init(status: 410)
            default: return .notFound
            }
        }
        defer { fixture.stop() }
        let base = try await fixture.start()
        let relay = try LoopbackAudioRelay(upstream: base.appendingPathComponent("vod.m3u8"), headers: [:])
        defer { relay.close() }
        let endpoint = try await relay.start()
        let session = URLSession(configuration: BoundedHTTPTransfer.hardenedConfiguration(timeout: 5))
        defer { session.invalidateAndCancel() }
        let (contents, response) = try await session.data(from: endpoint)
        #expect((response as? HTTPURLResponse)?.statusCode == 200)
        let manifest = String(decoding: contents, as: UTF8.self)
        #expect(!manifest.contains("fake-segment"))
        let segment = try #require(manifest.split(whereSeparator: \.isNewline).first(where: { $0.hasPrefix("http:") }))
        let segmentURL = try #require(URL(string: String(segment)))
        #expect(segmentURL.host == "127.0.0.1")
        #expect(segmentURL.port == endpoint.port)
        let (_, gone) = try await session.data(from: segmentURL)
        #expect((gone as? HTTPURLResponse)?.statusCode == 410)
        #expect(relay.failure == .expired)
        #expect(fixture.requests.map(\.path) == ["/vod.m3u8", "/clip.ts"])
    }

    @Test func liveStreamIsRejectedBeforeExecutingAndRelayRejectsLiveHLS() async throws {
        var source = MediaSource(url: URL(fileURLWithPath: "/unused"), kind: .file)
        source.isLiveStream = true
        let output = URL(fileURLWithPath: "/unused/01 audio.wav")
        do {
            try await AudioExtractor(executableURL: URL(fileURLWithPath: "/usr/bin/true")).extract(from: source, to: output)
            Issue.record("Expected refusal")
        } catch AudioExtractionError.live { }
        let fixture = try LoopbackHTTPServer { _ in
            .text("#EXTM3U\n#EXT-X-TARGETDURATION:3\n#EXTINF:3.0,\nclip.ts\n", type: "application/vnd.apple.mpegurl")
        }
        defer { fixture.stop() }
        let base = try await fixture.start()
        let relay = try LoopbackAudioRelay(upstream: base.appendingPathComponent("live.m3u8"), headers: [:])
        defer { relay.close() }
        let endpoint = try await relay.start()
        let session = URLSession(configuration: BoundedHTTPTransfer.hardenedConfiguration(timeout: 5))
        defer { session.invalidateAndCancel() }
        _ = try await session.data(from: endpoint)
        #expect(relay.failure == .live)
        #expect(fixture.requests.count == 1)
    }

    @Test func unknownLengthRejectsRawStreamButAllowsExtensionlessVODPlaylist() async throws {
        let fixture = try LoopbackHTTPServer { request in
            let body: String
            if request.path == "/vod" {
                body = "#EXTM3U\n#EXT-X-TARGETDURATION:3\n#EXTINF:3.0,\nclip.ts\n#EXT-X-ENDLIST\n"
            } else {
                body = "raw FLV fixture bytes"
            }
            return .init(headers: ["Content-Type": "application/octet-stream"], body: Data(body.utf8), chunked: true)
        }
        defer { fixture.stop() }
        let base = try await fixture.start()
        let session = URLSession(configuration: BoundedHTTPTransfer.hardenedConfiguration(timeout: 5))
        defer { session.invalidateAndCancel() }
        let raw = try LoopbackAudioRelay(upstream: base.appendingPathComponent("live.flv"), headers: [:], requireFiniteLength: true)
        defer { raw.close() }
        let (_, refused) = try await session.data(from: raw.start())
        #expect((refused as? HTTPURLResponse)?.statusCode == 502)
        #expect(raw.failure == .live)
        let vod = try LoopbackAudioRelay(upstream: base.appendingPathComponent("vod"), headers: [:], requireFiniteLength: true)
        defer { vod.close() }
        let (playlist, passed) = try await session.data(from: vod.start())
        #expect((passed as? HTTPURLResponse)?.statusCode == 200)
        #expect(String(decoding: playlist, as: UTF8.self).contains("#EXT-X-ENDLIST"))
        #expect(vod.failure == nil)
    }

    @Test func expiryRefreshesOnceAndNeverRefreshesOtherFailures() async throws {
        actor Refreshes {
            var count = 0
            func record() { count += 1 }
        }
        let refreshes = Refreshes()
        let old = MediaSource(url: URL(fileURLWithPath: "/old"))
        let fresh = MediaSource(url: URL(fileURLWithPath: "/new"))
        var paths: [String] = []
        let refresh: @Sendable () async throws -> MediaSource = { await refreshes.record(); return fresh }
        do {
            try await AudioExtractor.withFreshAddress(old, refresh: refresh) { source in
                paths.append(source.url.path)
                throw AudioExtractionError.expired
            }
            Issue.record("Expected the second expiry to be returned")
        } catch AudioExtractionError.expired { }
        #expect(paths == ["/old", "/new"])
        do {
            try await AudioExtractor.withFreshAddress(old, refresh: refresh) { _ in
                throw AudioExtractionError.network
            }
            Issue.record("Expected network failure")
        } catch AudioExtractionError.network { }
        #expect(await refreshes.count == 1)
    }

    @Test func progressDecodesIncrementalOutput() async {
        let stream = AsyncStream<Double>.makeStream()
        let decoder = AudioExtractor.ProgressDecoder(duration: 10) { stream.continuation.yield($0) }
        decoder.receive(Data("frame=1\nout_time_".utf8))
        decoder.receive(Data("us=2500000\nprogress=continue\nout_time_us=2000000\n".utf8))
        decoder.receive(Data("out_time_us=5000000\nprogress=continue\n".utf8))
        stream.continuation.finish()
        var progress: [Double] = []
        for await value in stream.stream { progress.append(value) }
        #expect(progress == [0.25, 0.5])
    }

    @Test(arguments: [
        ("5.1", TranscriptionQuality.balanced, true), ("5.1(side)", .precise, true),
        ("7.1", .precise, true), ("5.1", .fast, false), ("stereo", .balanced, false),
        ("unknown", .precise, false), ("6.1", .balanced, false)
    ])
    func dialoguePanRequiresProbedSurroundAndHigherQuality(layout: String, quality: TranscriptionQuality, mixes: Bool) throws {
        let probe = Data(#"{"streams":[{"index":4,"channels":6,"channel_layout":"\#(layout)"}]}"#.utf8)
        let audio = try #require(AudioExtractor.selectedAudio(in: probe))
        let input = URL(fileURLWithPath: "/unused/input.mkv"), output = URL(fileURLWithPath: "/unused/audio.wav")
        let plain = AudioExtractor.arguments(input: input, output: output)
        var expected = plain
        if mixes {
            let downmix = try #require(expected.firstIndex(of: "-ac"))
            expected.insert(contentsOf: ["-map", "0:4", "-af", "pan=mono|c0=FC+0.3*FL+0.3*FR"], at: downmix)
        }
        #expect(AudioExtractor.arguments(input: input, output: output, quality: quality, audio: audio) == expected)
        #expect(AudioExtractor.arguments(input: input, output: output, quality: quality) == plain)
    }

    @Test func probeKeepsTheDefaultAudioStreamWhenAnotherHasMoreChannels() {
        let probe = Data("""
        {"streams":[{"index":1,"channels":6,"channel_layout":"5.1","disposition":{"default":0}},
                    {"index":2,"channels":2,"channel_layout":"stereo","disposition":{"default":1}}]}
        """.utf8)
        #expect(AudioExtractor.selectedAudio(in: probe)?.channelLayout == "stereo")
    }

    @Test func relayResumesOneMidBodyFailureAtTheDeliveredOffset() async throws {
        let bytes = Data((0..<64).map(UInt8.init))
        let fixture = try LoopbackHTTPServer { request in
            .init(headers: ["Content-Type": "video/mp4", "ETag": "\"fixture-v1\""], body: bytes,
                  truncatedAfter: request.header("range") == "bytes=8-39" ? 16 : nil)
        }
        defer { fixture.stop() }
        let origin = try await fixture.start()
        let relay = try LoopbackAudioRelay(upstream: origin.appendingPathComponent("video.mp4"), headers: [:])
        defer { relay.close() }
        let endpoint = try await relay.start()
        let session = URLSession(configuration: BoundedHTTPTransfer.hardenedConfiguration(timeout: 5))
        defer { session.invalidateAndCancel() }
        var request = URLRequest(url: endpoint)
        request.setValue("bytes=8-39", forHTTPHeaderField: "Range")
        let (stream, response) = try await session.bytes(for: request)
        var data = Data()
        for try await byte in stream {
            data.append(byte)
            // The partial body has reached the client, so the early end can now be shown to the relay.
            if data.count % 16 == 0 { fixture.releaseTruncated() }
        }
        #expect((response as? HTTPURLResponse)?.statusCode == 206)
        #expect((response as? HTTPURLResponse)?.value(forHTTPHeaderField: "Content-Range") == "bytes 8-39/64")
        #expect(data == bytes.subdata(in: 8..<40))
        #expect(fixture.requests.map { $0.header("Range") } == ["bytes=8-39", "bytes=24-39"])
        #expect(fixture.requests.last?.header("If-Range") == "\"fixture-v1\"")
        #expect(relay.failure == nil)
    }

    @Test(arguments: [false, true])
    func relayFailsOnTruncatedBodyWithoutRangesOrAfterTheSingleResume(supportsRanges: Bool) async throws {
        let bytes = Data((0..<64).map(UInt8.init))
        let fixture = try LoopbackHTTPServer { _ in
            .init(headers: ["Content-Type": "video/mp4"], body: bytes, truncatedAfter: 16, advertisesRanges: supportsRanges)
        }
        defer { fixture.stop() }
        let origin = try await fixture.start()
        let relay = try LoopbackAudioRelay(upstream: origin.appendingPathComponent("video.mp4"), headers: [:])
        defer { relay.close() }
        let endpoint = try await relay.start()
        let session = URLSession(configuration: BoundedHTTPTransfer.hardenedConfiguration(timeout: 5))
        defer { session.invalidateAndCancel() }
        let (stream, _) = try await session.bytes(from: endpoint)
        var received = 0
        await #expect(throws: URLError.self) {
            for try await _ in stream {
                received += 1
                if received % 16 == 0 { fixture.releaseTruncated() }
            }
        }
        #expect(fixture.requests.map { $0.header("Range") } == (supportsRanges ? [nil, "bytes=16-63"] : [nil]))
        #expect(relay.failure == .network)
    }

    @Test func localExtractionReportsDecodingInsteadOfDownloading() {
        let log = OSAllocatedUnfairLock(initialState: [TranscriptionProgressDetail.Phase]())
        let reporter = AudioExtractor.ProgressReporter(remote: false, duration: 10, detail: { _, detail in
            log.withLock { $0.append(detail.phase) }
        })
        reporter.start()
        reporter.decoded(2.5)
        #expect(log.withLock { $0 } == [.analysing, .decoding])
        #expect(!TranscriptionProgressDetail.Phase.decoding.label.isEmpty)
    }

    @Test func scriptedRelayReportsAnalysisAndDecodingWithAWindowedRateAndETA() throws {
        let clock = OSAllocatedUnfairLock(initialState: 0.0)
        let log = OSAllocatedUnfairLock(initialState: [(Double?, TranscriptionProgressDetail)]())
        let reporter = AudioExtractor.ProgressReporter(remote: true, duration: 10, detail: { fraction, detail in
            log.withLock { $0.append((fraction, detail)) }
        })
        var meter = LoopbackAudioRelay.ProgressMeter(clock: { clock.withLock { $0 } })
        reporter.start()
        let update = meter.receiving(totalBytes: 64_000)
        reporter.received(try #require(update))
        clock.withLock { $0 = 2 }
        let secondUpdate = meter.received(offset: 0, count: 8)
        reporter.received(try #require(secondUpdate))
        reporter.decoded(2.5)
        let details = log.withLock { $0 }
        #expect(details.map { $0.1.phase } == [.connecting, .analysing, .analysing, .downloading])
        #expect(details.map { $0.0 } == [nil, nil, nil, 0.25])
        #expect(details[2].1.bytesReceived == 8)
        #expect(details[2].1.totalBytes == 64_000)
        #expect(details[2].1.bytesPerSecond == 4)
        #expect(details[2].1.estimatedSecondsRemaining == 15_998)
        #expect(details[2].1.estimatedTotalSeconds == 16_000)
        #expect(FlayerL10n.$override.withValue(.zhHans) { details[2].1.overLimitWarning }?.contains("超过上限 3小时") == true)
        clock.withLock { $0 = 10 }
        _ = meter.received(offset: 8, count: 80)
        clock.withLock { $0 = 12 }
        _ = meter.received(offset: 88, count: 2)
        clock.withLock { $0 = 17 }
        let laterUpdate = meter.received(offset: 90, count: 5)
        let later = try #require(laterUpdate)
        #expect(later.bytesPerSecond == 1, "Older bursts leave the five-second measurement window")
    }

    @Test func rereadsAndSparseSeeksNeverInflateUnknownDurationFraction() throws {
        let clock = OSAllocatedUnfairLock(initialState: 0.0)
        let log = OSAllocatedUnfairLock(initialState: [(Double?, TranscriptionProgressDetail)]())
        let reporter = AudioExtractor.ProgressReporter(remote: true, duration: nil, detail: { fraction, detail in
            log.withLock { $0.append((fraction, detail)) }
        })
        var meter = LoopbackAudioRelay.ProgressMeter(clock: { clock.withLock { $0 } })
        reporter.start()
        let update = meter.receiving(totalBytes: 32)
        reporter.received(try #require(update))
        for (offset, count) in [(16, 16), (0, 8), (0, 16), (0, 32)] {
            clock.withLock { $0 += 1 }
            if let event = meter.received(offset: Int64(offset), count: count) { reporter.received(event) }
        }
        let details = log.withLock { $0 }
        #expect(details.map { $0.0 } == [nil, 0, 0, 0.25, 1, 1])
        #expect(details.map { $0.1.bytesReceived } == [0, 0, 16, 24, 32, 32])
        #expect(details.last?.1.bytesPerSecond == 18)
        reporter.received(.init(bytesReceived: 33, contiguousBytes: 33, totalBytes: 32))
        #expect(log.withLock { $0.last?.0 } == 1, "A total inconsistent with the offsets is clamped")
    }

    @Test func cancelledExtractionRemovesIncompleteWAV() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: folder) }
        let output = folder.appendingPathComponent("01 audio.wav")
        guard mkfifo(output.path + ".gate", 0o600) == 0 else { throw POSIXError(.EIO) }
        let executable = folder.appendingPathComponent("simulated-ffmpeg")
        try """
        #!/bin/sh
        for argument do last=$argument; done
        HOME=$(dirname "$last")
        export HOME
        printf staged > "$last"
        printf 'out_time_us=1000000\\n'
        exec /bin/cat "$last.gate"
        """.write(to: executable, atomically: false, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: executable.path)
        let progress = AsyncStream<Double>.makeStream()
        let task = Task {
            defer { progress.continuation.finish() }
            try await AudioExtractor(executableURL: executable).extract(
                from: MediaSource(url: folder.appendingPathComponent("input.mp4")), to: output, duration: 2,
                progress: { progress.continuation.yield($0) }
            )
        }
        defer { task.cancel() }
        var values = progress.stream.makeAsyncIterator()
        #expect(await values.next() == 0)
        #expect(await values.next() == 0.5)
        #expect(FileManager.default.fileExists(atPath: output.path))
        task.cancel()
        do { try await task.value; Issue.record("Expected cancellation") } catch is CancellationError { }
        #expect(!FileManager.default.fileExists(atPath: output.path))
    }

    @Test(.timeLimit(.minutes(1)))
    func anUnreadLocalConnectionNeverBlocksAnotherConnectionsResponse() async throws {
        let size = 64 << 20
        let initialChunk = 1024
        let tail = 1 << 20
        // Bound Client A's first body write to 1 KiB (< 4 KiB SO_RCVBUF, >= 10 B sniff prefix) so
        // `onBodyDelivered` always fires deterministically before the remaining ~64 MiB floods
        // Client A's unread socket, while Client B's ranged GET is served concurrently.
        let fixture = StagedBodyLoopbackServer(totalSize: size, initialChunkSize: initialChunk)
        defer { fixture.stop() }
        let origin = try await fixture.start()
        let firstChunk = AsyncStream<Void>.makeStream()
        let counted = OSAllocatedUnfairLock(initialState: 0)
        let relay = try LoopbackAudioRelay(upstream: origin.appendingPathComponent("video.mp4"), headers: [:],
                                           onBodyDelivered: { count in
            let total = counted.withLock { $0 += count; return $0 }
            if total > 0 { firstChunk.continuation.yield(()) }
        })
        defer { relay.close() }
        let endpoint = try await relay.start()
        // Client A asks for the whole file and never reads, as a demuxer does with the connection it abandons
        // when it opens a seek's connection first. Its small receive buffer fills as soon as the remainder flows.
        let stalled = try Self.unreadClient(port: try #require(endpoint.port), path: endpoint.path)
        defer { close(stalled) }
        var chunks = firstChunk.stream.makeAsyncIterator()
        _ = await chunks.next()
        await fixture.releaseRemainder()
        let session = URLSession(configuration: BoundedHTTPTransfer.hardenedConfiguration(timeout: 10))
        defer { session.invalidateAndCancel() }
        var request = URLRequest(url: endpoint)
        request.setValue("bytes=\(size - tail)-", forHTTPHeaderField: "Range")
        let (stream, response) = try await session.bytes(for: request)
        #expect((response as? HTTPURLResponse)?.statusCode == 206)
        var received = 0
        for try await _ in stream { received += 1 }
        #expect(received == tail)
        #expect(counted.withLock { $0 } < size, "Client A's unread transfer should remain stalled while Client B completes")
        #expect(relay.failure == nil)
    }

    private static func unreadClient(port: Int, path: String) throws -> Int32 {
        let descriptor = socket(AF_INET, SOCK_STREAM, 0)
        guard descriptor >= 0 else { throw POSIXError(.EIO) }
        var window: Int32 = 4096
        setsockopt(descriptor, SOL_SOCKET, SO_RCVBUF, &window, socklen_t(MemoryLayout<Int32>.size))
        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = in_port_t(port).bigEndian
        address.sin_addr = in_addr(s_addr: inet_addr("127.0.0.1"))
        let connected = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(descriptor, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
        }
        guard connected == 0 else { close(descriptor); throw POSIXError(.ECONNREFUSED) }
        let request = Array("GET \(path) HTTP/1.1\r\nHost: 127.0.0.1\r\nConnection: close\r\n\r\n".utf8)
        guard send(descriptor, request, request.count, 0) == request.count else { close(descriptor); throw POSIXError(.EIO) }
        return descriptor
    }

    @Test func closingRelayDisconnectsInFlightClient() async throws {
        let arrived = AsyncStream<Void>.makeStream()
        let answer = DispatchSemaphore(value: 0)
        let fixture = try LoopbackHTTPServer { _ in
            arrived.continuation.yield(())
            answer.wait()
            return .text("late result")
        }
        defer { fixture.stop() }
        let base = try await fixture.start()
        let relay = try LoopbackAudioRelay(upstream: base.appendingPathComponent("video.mp4"), headers: [:])
        defer { relay.close(); answer.signal() }
        let endpoint = try await relay.start()
        let session = URLSession(configuration: BoundedHTTPTransfer.hardenedConfiguration(timeout: 5))
        defer { session.invalidateAndCancel() }
        let client = Task { try await session.data(from: endpoint) }
        var requests = arrived.stream.makeAsyncIterator()
        _ = await requests.next()
        relay.close()
        do { _ = try await client.value; Issue.record("Expected client disconnect") }
        catch is URLError { }
    }
}

@Suite struct LoopbackAudioRelayCancellationTests {
    private enum StartOutcome: Sendable, Equatable {
        case completed, cancelled, failed
    }

    private struct Lifecycle: Sendable {
        var reachedReady = false
        var cancelStarted = false
        var cancelReturned = false
        var startOutcome: StartOutcome?
        var closeReturned = false
    }

    private static func startOutcome(_ relay: LoopbackAudioRelay) async -> StartOutcome {
        do {
            _ = try await relay.start()
            return .completed
        } catch is CancellationError {
            return .cancelled
        } catch {
            return .failed
        }
    }

    private static func poll(until deadline: ContinuousClock.Instant,
                             finished: @Sendable () -> Bool) async throws {
        while !finished(), ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
    }

    @Test func readyCancellationReturnsWithinDeadline() async throws {
        // Startup alone: no request is sent to the upstream fixture address.
        let ready = DispatchSemaphore(value: 0)
        let cancelling = DispatchSemaphore(value: 0)
        let lifecycle = OSAllocatedUnfairLock(initialState: Lifecycle())
        let deadline = ContinuousClock.now + .seconds(5)
        let upstream = try #require(URL(string: "https://example.invalid/source.wav"))
        let relay = try LoopbackAudioRelay.$beforeReadyResumeForTesting.withValue({
            lifecycle.withLock { $0.reachedReady = true }
            ready.signal()
            if cancelling.wait(timeout: .now() + .seconds(5)) == .success {
                // The sheet explicitly calls for a short overlap window; this callback must
                // remain on the real relay queue until cancellation has had a chance to enter.
                Thread.sleep(forTimeInterval: 0.05)
            }
        }) {
            try LoopbackAudioRelay(upstream: upstream, headers: [:])
        }
        let starter = Task {
            let outcome = await Self.startOutcome(relay)
            lifecycle.withLock { $0.startOutcome = outcome }
            relay.close()
            lifecycle.withLock { $0.closeReturned = true }
        }
        Thread.detachNewThread {
            guard ready.wait(timeout: .now() + .seconds(5)) == .success else { return }
            lifecycle.withLock { $0.cancelStarted = true }
            cancelling.signal()
            starter.cancel()
            lifecycle.withLock { $0.cancelReturned = true }
        }
        // An old-handler failure must not strand this test waiting for task.value or close().
        // Cleanup belongs to the starter; the observer never takes the relay queue's lock.
        try await Self.poll(until: deadline) {
            lifecycle.withLock { $0.cancelReturned && $0.startOutcome != nil && $0.closeReturned }
        }
        let state = lifecycle.withLock { $0 }
        #expect(state.reachedReady, "Listener never reached the ready branch")
        #expect(state.cancelStarted, "Cancellation thread never entered")
        #expect(state.cancelReturned, "cancel() did not return within 5 seconds")
        #expect(state.startOutcome == .completed || state.startOutcome == .cancelled,
                "start() did not complete or acknowledge cancellation within 5 seconds")
        #expect(state.closeReturned, "Synchronous cleanup did not return within 5 seconds")
    }

    @Test func cancelledBeforeStartReturnsCancellationError() async throws {
        let upstream = try #require(URL(string: "https://example.invalid/source.wav"))
        let relay = try LoopbackAudioRelay(upstream: upstream, headers: [:])
        let outcome = OSAllocatedUnfairLock(initialState: Optional<StartOutcome>.none)
        let deadline = ContinuousClock.now + .seconds(5)
        Task {
            // Self-cancel BEFORE start installs its cancellation handler or continuation.
            withUnsafeCurrentTask { $0?.cancel() }
            let result = await Self.startOutcome(relay)
            relay.close()
            outcome.withLock { $0 = result }
        }
        try await Self.poll(until: deadline) { outcome.withLock { $0 != nil } }
        #expect(outcome.withLock { $0 } == .cancelled)
    }
}

@Suite("Owned subprocess cancellation")
struct OwnedBackendProcessTests {
    @Test func cancellationKillsAnAlreadyRunningDescendant() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: folder) }
        let fifo = folder.appendingPathComponent("blocked-input")
        guard mkfifo(fifo.path, 0o600) == 0 else { throw POSIXError(.EIO) }
        let marker = folder.appendingPathComponent("continued")
        let writer = open(fifo.path, O_RDWR | O_CLOEXEC)
        guard writer >= 0 else { throw POSIXError(.EIO) }
        var writerOpen = true
        defer { if writerOpen { close(writer) } }
        let ready = AsyncStream<String>.makeStream()
        let task = Task {
            defer { ready.continuation.finish() }
            return try await BackendProcess.run(executable: URL(fileURLWithPath: "/bin/sh"), arguments: [
                "-c",
                #"(exec 3<"$1"; printf 'armed\n'; read -r unused <&3; printf done > "$2") & child=$!; printf '%s\n' "$child"; wait "$child""#,
                "fixture", fifo.path, marker.path
            ], killProcessGroup: true, environment: ["HOME": folder.path], stdoutUpdates: { bytes in
                for line in String(decoding: bytes, as: UTF8.self).split(whereSeparator: \.isNewline) {
                    ready.continuation.yield(String(line))
                }
            })
        }
        defer { task.cancel() }
        var output = ready.stream.makeAsyncIterator()
        let lines = [try #require(await output.next()), try #require(await output.next())]
        #expect(lines.contains("armed"))
        let child = try #require(lines.compactMap { pid_t($0) }.first)
        let group = getpgid(child)
        #expect(group > 0)
        #expect(group != getpgrp())
        let armed = AsyncStream<Void>.makeStream()
        let exited = AsyncStream<Void>.makeStream()
        let observer = DispatchSource.makeProcessSource(identifier: child, eventMask: .exit, queue: .global())
        defer { observer.cancel() }
        observer.setRegistrationHandler { armed.continuation.finish() }
        observer.setEventHandler { exited.continuation.yield(()); exited.continuation.finish() }
        observer.resume()
        var registration = armed.stream.makeAsyncIterator()
        _ = await registration.next()
        task.cancel()
        do { _ = try await task.value; Issue.record("Expected cancellation") } catch is CancellationError { }
        // EOF allows a surviving child to write the marker and exit, so a regression fails
        // this assertion instead of stranding the test on the exit event.
        close(writer)
        writerOpen = false
        var events = exited.stream.makeAsyncIterator()
        #expect(await events.next() != nil)
        #expect(!FileManager.default.fileExists(atPath: marker.path))
    }
}

/// Loopback HTTP/1.1 fixture server that stages full-file responses: writes headers plus a bounded
/// initial chunk first, then holds the remainder until `releaseRemainder()` is called, while serving
/// ranged requests concurrently on independent connections.
private final class StagedBodyLoopbackServer: @unchecked Sendable {
    private let queue = DispatchQueue(label: "flayer.tests.staged-body-loopback")
    private let lock = NSLock()
    private let totalSize: Int
    private let initialChunkSize: Int
    private let remainderStream = AsyncStream<Void>.makeStream()
    private var listener: NWListener?
    private var connections: [ObjectIdentifier: NWConnection] = [:]
    private var stagedConnection: NWConnection?
    private var remainderReleased = false
    private var stopped = false

    init(totalSize: Int, initialChunkSize: Int) {
        self.totalSize = totalSize
        self.initialChunkSize = initialChunkSize
    }

    deinit { stop() }

    func start() async throws -> URL {
        let (created, port) = try await RemoteCacheWiringTests.startNonEphemeralListener(on: queue) { [weak self] connection in
            self?.accept(connection)
        }
        let abort = lock.withLock { () -> Bool in
            if stopped { return true }
            listener = created
            return false
        }
        if abort { created.cancel(); throw CancellationError() }
        return URL(string: "http://127.0.0.1:\(port)")!
    }

    func releaseRemainder() async {
        let conn: NWConnection? = lock.withLock {
            remainderReleased = true
            let pending = stagedConnection
            stagedConnection = nil
            return stopped ? nil : pending
        }
        if let conn {
            enqueueRemainder(on: conn)
            return
        }
        var it = remainderStream.stream.makeAsyncIterator()
        _ = await it.next()
    }

    func stop() {
        let (active, open) = lock.withLock { () -> (NWListener?, [NWConnection]) in
            stopped = true
            stagedConnection = nil
            let active = listener; listener = nil
            let open = Array(connections.values)
            connections.removeAll()
            return (active, open)
        }
        remainderStream.continuation.finish()
        active?.cancel()
        open.forEach { $0.cancel() }
    }

    private func accept(_ connection: NWConnection) {
        lock.withLock { connections[ObjectIdentifier(connection)] = connection }
        connection.stateUpdateHandler = { [weak self, weak connection] state in
            guard let self, let connection else { return }
            if case .failed = state { self.remove(connection) }
            if case .cancelled = state { self.remove(connection) }
        }
        connection.start(queue: queue)
        receive(connection, buffer: Data())
    }

    private func remove(_ connection: NWConnection) {
        lock.withLock {
            _ = connections.removeValue(forKey: ObjectIdentifier(connection))
            if stagedConnection === connection { stagedConnection = nil }
        }
    }

    private func receive(_ connection: NWConnection, buffer: Data) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 64 * 1024) { [weak self] chunk, _, complete, error in
            guard let self else { connection.cancel(); return }
            var data = buffer
            if let chunk { data.append(chunk) }
            if let (request, _) = LoopbackHTTPServer.parseWithRemainder(data) {
                self.handle(request, on: connection)
            } else if error != nil || complete || data.count > 1024 * 1024 {
                connection.cancel()
            } else {
                self.receive(connection, buffer: data)
            }
        }
    }

    private func handle(_ request: LoopbackHTTPServer.Request, on connection: NWConnection) {
        if let range = request.header("range"),
           let slice = LoopbackHTTPServer.byteRange(range, length: totalSize) {
            let length = slice.upperBound - slice.lowerBound
            let head = [
                "HTTP/1.1 206 Partial Content",
                "Content-Type: video/mp4",
                "Accept-Ranges: bytes",
                "Content-Range: bytes \(slice.lowerBound)-\(slice.upperBound - 1)/\(totalSize)",
                "Content-Length: \(length)",
                "Connection: close",
                "", ""
            ].joined(separator: "\r\n")
            var payload = Data(head.utf8)
            payload.append(Data(count: length))
            connection.send(content: payload, contentContext: .finalMessage, isComplete: true, completion: .contentProcessed { _ in
                connection.cancel()
            })
            return
        }

        let head = [
            "HTTP/1.1 200 OK",
            "Content-Type: video/mp4",
            "Accept-Ranges: bytes",
            "Content-Length: \(totalSize)",
            "Connection: close",
            "", ""
        ].joined(separator: "\r\n")
        var firstPacket = Data(head.utf8)
        firstPacket.append(Data(count: initialChunkSize))
        connection.send(content: firstPacket, completion: .contentProcessed { [weak self] error in
            guard let self, error == nil else {
                self?.remainderStream.continuation.finish()
                connection.cancel()
                return
            }
            let sendNow: Bool = self.lock.withLock {
                if self.stopped { return false }
                if self.remainderReleased { return true }
                self.stagedConnection = connection
                return false
            }
            if sendNow {
                self.enqueueRemainder(on: connection)
            }
        })
    }

    private func enqueueRemainder(on connection: NWConnection) {
        let remaining = max(0, totalSize - initialChunkSize)
        connection.send(content: Data(count: remaining), contentContext: .finalMessage, isComplete: true,
                        completion: .contentProcessed { _ in
            connection.cancel()
        })
        remainderStream.continuation.yield(())
    }
}
