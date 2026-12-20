import Foundation
import Network
import os
import Testing
@testable import Flayer

@Suite("VOD playlist probing and automatic line ranking")
struct VodProbeTests {
    private static func selection(_ source: UUID, _ line: String, index: Int = 0) -> VodLineSelection {
        VodLineSelection(sourceID: source, vodID: "1", lineName: line, lineIndex: index)
    }

    struct RankingCase: Sendable, CustomTestStringConvertible {
        let name: String
        let a: VodLineProbeResult
        let b: VodLineProbeResult
        let manual: VodLineSelection?
        let expectedWinner: String

        var testDescription: String { name }
    }

    private static let rankingCases: [RankingCase] = {
        let s1 = UUID(), s2 = UUID()
        let selA = VodLineSelection(sourceID: s1, vodID: "1", lineName: "A", lineIndex: 0)
        let selB = VodLineSelection(sourceID: s2, vodID: "1", lineName: "B", lineIndex: 0)
        return [
            RankingCase(
                name: "playable beats unplayable",
                a: VodLineProbeResult(selection: selA, playable: false, episodeCount: 24, resolutionHeight: 2160, bandwidthBitsPerSecond: 4_000_000, measuredBytesPerSecond: 4_000_000, failure: .timeout),
                b: VodLineProbeResult(selection: selB, playable: true, episodeCount: 1, resolutionHeight: 480, bandwidthBitsPerSecond: 1_000_000, measuredBytesPerSecond: 500_000),
                manual: nil, expectedWinner: "B"
            ),
            RankingCase(
                name: "manual playable beats higher-res complete",
                a: VodLineProbeResult(selection: selA, playable: true, episodeCount: 12, resolutionHeight: 720, bandwidthBitsPerSecond: 2_000_000, measuredBytesPerSecond: 500_000),
                b: VodLineProbeResult(selection: selB, playable: true, episodeCount: 24, resolutionHeight: 2160, bandwidthBitsPerSecond: 8_000_000, measuredBytesPerSecond: 5_000_000),
                manual: selA, expectedWinner: "A"
            ),
            RankingCase(
                name: "manual unplayable falls back to playable",
                a: VodLineProbeResult(selection: selA, playable: false, episodeCount: 24, failure: .notVideo),
                b: VodLineProbeResult(selection: selB, playable: true, episodeCount: 12, resolutionHeight: 720, measuredBytesPerSecond: 500_000),
                manual: selA, expectedWinner: "B"
            ),
            RankingCase(
                name: "completeness beats resolution",
                a: VodLineProbeResult(selection: selA, playable: true, episodeCount: 24, resolutionHeight: 720, bandwidthBitsPerSecond: 2_000_000, measuredBytesPerSecond: 1_000_000),
                b: VodLineProbeResult(selection: selB, playable: true, episodeCount: 12, resolutionHeight: 2160, bandwidthBitsPerSecond: 8_000_000, measuredBytesPerSecond: 5_000_000),
                manual: nil, expectedWinner: "A"
            ),
            RankingCase(
                name: "resolution tier beats speed",
                a: VodLineProbeResult(selection: selA, playable: true, episodeCount: 24, resolutionHeight: 1080, bandwidthBitsPerSecond: 8_000_000, measuredBytesPerSecond: 500_000),
                b: VodLineProbeResult(selection: selB, playable: true, episodeCount: 24, resolutionHeight: 720, bandwidthBitsPerSecond: 2_000_000, measuredBytesPerSecond: 4_000_000),
                manual: nil, expectedWinner: "A"
            ),
            RankingCase(
                name: "within same 1080p tier smooth 1080p beats stalling 1088p",
                a: VodLineProbeResult(selection: selA, playable: true, episodeCount: 24, resolutionHeight: 1088, bandwidthBitsPerSecond: 8_000_000, measuredBytesPerSecond: 500_000),
                b: VodLineProbeResult(selection: selB, playable: true, episodeCount: 24, resolutionHeight: 1080, bandwidthBitsPerSecond: 4_000_000, measuredBytesPerSecond: 1_500_000),
                manual: nil, expectedWinner: "B"
            ),
            RankingCase(
                name: "smooth beats unknown-bandwidth beats willStall",
                a: VodLineProbeResult(selection: selA, playable: true, episodeCount: 24, resolutionHeight: 1080, bandwidthBitsPerSecond: nil, measuredBytesPerSecond: 2_000_000),
                b: VodLineProbeResult(selection: selB, playable: true, episodeCount: 24, resolutionHeight: 1080, bandwidthBitsPerSecond: 4_000_000, measuredBytesPerSecond: 1_500_000),
                manual: nil, expectedWinner: "B"
            ),
        ]
    }()

    @Test(arguments: rankingCases)
    func tableDrivenRankingCasesAreOrderIndependent(_ testCase: RankingCase) {
        let forward = VodProbe.rank([testCase.a, testCase.b], manualChoice: testCase.manual)
        let reversed = VodProbe.rank([testCase.b, testCase.a], manualChoice: testCase.manual)
        #expect(forward.first?.selection.lineName == testCase.expectedWinner)
        #expect(reversed.first?.selection.lineName == testCase.expectedWinner)
        #expect(VodProbe.bestLine(from: [testCase.a, testCase.b], manualChoice: testCase.manual)?.selection.lineName == testCase.expectedWinner)
    }

    @Test func rankingSatisfiesStrictWeakOrderingAcrossAllPermutationsIncludingCyclesAndNaN() {
        let s1 = UUID(), s2 = UUID(), s3 = UUID()
        // Historically cyclic triple: willStall(1MB/s), smooth(800KB/s), noBW(900KB/s) — must have one unique total order.
        let willStall = VodLineProbeResult(
            selection: Self.selection(s1, "willStall"),
            playable: true, episodeCount: 10, resolutionHeight: 1080,
            bandwidthBitsPerSecond: 16_000_000, measuredBytesPerSecond: 1_000_000
        )
        let smooth = VodLineProbeResult(
            selection: Self.selection(s2, "smooth"),
            playable: true, episodeCount: 10, resolutionHeight: 1080,
            bandwidthBitsPerSecond: 2_000_000, measuredBytesPerSecond: 800_000
        )
        let noBW = VodLineProbeResult(
            selection: Self.selection(s3, "noBW"),
            playable: true, episodeCount: 10, resolutionHeight: 1080,
            bandwidthBitsPerSecond: nil, measuredBytesPerSecond: 900_000
        )

        let permutations = [
            [willStall, smooth, noBW],
            [willStall, noBW, smooth],
            [smooth, willStall, noBW],
            [smooth, noBW, willStall],
            [noBW, willStall, smooth],
            [noBW, smooth, willStall],
        ]
        for perm in permutations {
            let ranked = VodProbe.rank(perm)
            #expect(ranked.map(\.selection.lineName) == ["smooth", "noBW", "willStall"])
        }

        // NaN and Infinity speeds must never violate ordering or trap.
        let nanLine = VodLineProbeResult(selection: Self.selection(s1, "nan"), playable: true, episodeCount: 10, measuredBytesPerSecond: .nan)
        let infLine = VodLineProbeResult(selection: Self.selection(s2, "inf"), playable: true, episodeCount: 10, measuredBytesPerSecond: .infinity)
        let realLine = VodLineProbeResult(selection: Self.selection(s3, "real"), playable: true, episodeCount: 10, measuredBytesPerSecond: 500_000)
        for perm in [[nanLine, infLine, realLine], [realLine, nanLine, infLine], [infLine, realLine, nanLine]] {
            let ranked = VodProbe.rank(perm)
            #expect(ranked.first?.selection.lineName == "real")
        }
    }

    @Test func hlsParserHandlesBOMBlankLinesAndRejectsUnsafeTargets() {
        let base = URL(string: "https://cdn.example.invalid/hls/master.m3u8")!
        // UTF-8 BOM + whitespace-only lines between STREAM-INF and variant URI must parse cleanly.
        let master = "\u{FEFF}#EXTM3U\r\n#EXT-X-VERSION:3\r\n#EXT-X-STREAM-INF:BANDWIDTH=1800000,RESOLUTION=1280x720,CODECS=\"avc1.4d401f,mp4a.40.2\"\r\n   \r\n720p/index.m3u8\r\n#EXT-X-STREAM-INF:BANDWIDTH=5200000,AVERAGE-BANDWIDTH=4000000,RESOLUTION=1920x1080,CODECS=\"avc1.640028,mp4a.40.2\"\r\n\t\r\n1080p/index.m3u8\r\n"
        guard case .master(let variants) = VodHLSParser.parse(master, baseURL: base) else {
            Issue.record("Expected master playlist with BOM and blank lines to parse")
            return
        }
        #expect(variants.count == 2)
        let best = VodHLSParser.bestVariant(in: variants)
        #expect(best?.resolutionHeight == 1080)
        #expect(best?.bandwidthBitsPerSecond == 4_000_000)
        #expect(best?.url.absoluteString == "https://cdn.example.invalid/hls/1080p/index.m3u8")

        // Remote HTTPS playlist trying to downgrade to HTTP, inject userinfo, or jump to loopback/link-local must be rejected.
        let hostileMaster = """
        #EXTM3U
        #EXT-X-STREAM-INF:BANDWIDTH=4000000,RESOLUTION=1920x1080
        http://cdn.example.invalid/downgrade.m3u8
        #EXT-X-STREAM-INF:BANDWIDTH=4000000,RESOLUTION=1920x1080
        https://user:pass@cdn.example.invalid/auth.m3u8
        #EXT-X-STREAM-INF:BANDWIDTH=4000000,RESOLUTION=1920x1080
        https://127.0.0.1:8686/local.m3u8
        #EXT-X-STREAM-INF:BANDWIDTH=4000000,RESOLUTION=1920x1080
        https://localhost/local.m3u8
        #EXT-X-STREAM-INF:BANDWIDTH=4000000,RESOLUTION=1920x1080
        https://[::1]/local.m3u8
        #EXT-X-STREAM-INF:BANDWIDTH=4000000,RESOLUTION=1920x1080
        https://169.254.169.254/meta.m3u8
        """
        #expect(VodHLSParser.parse(hostileMaster, baseURL: base) == .invalid)

        // Direct checks of VodProbe.isAllowedFetchURL.
        #expect(VodProbe.isAllowedFetchURL(URL(string: "https://cdn2.example.invalid/seg.ts")!, initialURL: base, previousURL: base) == true)
        #expect(VodProbe.isAllowedFetchURL(URL(string: "http://cdn2.example.invalid/seg.ts")!, initialURL: base, previousURL: base) == false)
        #expect(VodProbe.isAllowedFetchURL(URL(string: "https://127.0.0.1:8686/x")!, initialURL: base, previousURL: base) == false)
        #expect(VodProbe.isAllowedFetchURL(URL(string: "https://user:pass@cdn2.example.invalid/x")!, initialURL: base, previousURL: base) == false)
        // Loopback initial URL is still allowed to fetch loopback segments (for local tests/dev).
        let localBase = URL(string: "http://127.0.0.1:9000/master.m3u8")!
        #expect(VodProbe.isAllowedFetchURL(URL(string: "http://127.0.0.1:9000/seg.ts")!, initialURL: localBase, previousURL: localBase) == true)

        let mediaBase = URL(string: "https://cdn.example.invalid/hls/1080p/index.m3u8")!
        let media = "\u{FEFF}#EXTM3U\n#EXT-X-TARGETDURATION:6\n#EXTINF:6.0,\nseg000.ts\n"
        guard case .media(let segURL) = VodHLSParser.parse(media, baseURL: mediaBase) else {
            Issue.record("Expected media playlist")
            return
        }
        #expect(segURL.absoluteString == "https://cdn.example.invalid/hls/1080p/seg000.ts")
        #expect(VodHLSParser.parse("<html><body>not a playlist</body></html>", baseURL: base) == .invalid)
    }

    @Test func loopbackProbeParsesMasterCapsRangeIgnoring200AndCachesForThirtyMinutes() async throws {
        // Range-ignoring raw server verifies CappedSpeedSampler's mid-stream `stopAtCap` abort on a 200 OK 1 MiB body.
        let rangeIgnoringServer = try RangeIgnoringLoopbackServer(bodySize: 1_024 * 1024)
        let rawBase = try await rangeIgnoringServer.start()
        defer { rangeIgnoringServer.stop() }

        let server = try LoopbackHTTPServer { request in
            switch request.path {
            case "/master.m3u8":
                let text = """
                #EXTM3U
                #EXT-X-STREAM-INF:BANDWIDTH=4000000,RESOLUTION=1920x1080
                /media/1080p.m3u8
                """
                return .text(text, type: "application/vnd.apple.mpegurl")
            case "/media/1080p.m3u8":
                let text = """
                #EXTM3U
                #EXT-X-TARGETDURATION:4
                #EXTINF:4.0,
                \(rawBase.appendingPathComponent("seg0.ts").absoluteString)
                """
                return .text(text, type: "application/vnd.apple.mpegurl")
            case "/html-error.m3u8":
                return .text("<!DOCTYPE html><html><body>blocked</body></html>", type: "text/html")
            case "/extless-video":
                // >1 MiB direct video served on an `*m3u8`-named line (must succeed in 1 request, not fail >1 MiB).
                return .init(status: 200, headers: ["Content-Type": "video/mp4"], body: Data(repeating: 0x00, count: 1_200_000))
            case "/extless-json-error":
                // 200 OK JSON error served on an `*m3u8`-named line (must fail as `.notVideo` in 1 request).
                return .json(["code": 403, "msg": "expired"])
            default:
                return .notFound
            }
        }
        let base = try await server.start()
        defer { server.stop() }

        let clockState = OSAllocatedUnfairLock(initialState: Date(timeIntervalSince1970: 1_700_000_000))
        let probe = VodProbe(
            perLineTimeout: 5,
            maxSampleBytes: 64 * 1024,
            cacheTTL: 30 * 60,
            now: { clockState.withLock { $0 } }
        )

        let source = VodSource(name: "示例源 A", baseURL: base)
        let goodLine = VodPlayLine(index: 0, name: "hd_m3u8", episodes: [
            VodEpisode(number: 1, label: "第01集", streamURL: base.appendingPathComponent("master.m3u8")),
            VodEpisode(number: 2, label: "第02集", streamURL: base.appendingPathComponent("master.m3u8")),
        ])
        let badLine = VodPlayLine(index: 1, name: "bad_m3u8", episodes: [
            VodEpisode(number: 1, label: "第01集", streamURL: base.appendingPathComponent("html-error.m3u8")),
        ])
        let extlessVideoLine = VodPlayLine(index: 2, name: "direct_m3u8", episodes: [
            VodEpisode(number: 1, label: "第01集", streamURL: base.appendingPathComponent("extless-video")),
        ])
        let extlessJSONLine = VodPlayLine(index: 3, name: "json_m3u8", episodes: [
            VodEpisode(number: 1, label: "第01集", streamURL: base.appendingPathComponent("extless-json-error")),
        ])
        let title = VodTitle(
            id: "m:test|s0|2024",
            titleKey: VodIdentity.titleKey(title: "时轨之门", year: 2024),
            title: "时轨之门",
            year: 2024,
            offers: [VodOffer(source: source, vodID: "1", title: "时轨之门", year: 2024, lines: [goodLine, badLine, extlessVideoLine, extlessJSONLine], detailLoaded: true)]
        )

        let firstRun = await probe.probe(title: title)
        #expect(firstRun.count == 4)
        #expect(firstRun[0].selection.lineName == "hd_m3u8" && firstRun[0].playable == true)
        #expect(firstRun[0].resolutionHeight == 1080 && firstRun[0].bandwidthBitsPerSecond == 4_000_000)
        #expect((firstRun[0].measuredBytesPerSecond ?? 0) > 0)
        #expect(rangeIgnoringServer.requestCount == 1)

        // Extensionless >1 MiB direct video on `*m3u8` line succeeds in ONE request.
        let extlessVideoResult = try #require(firstRun.first { $0.selection.lineName == "direct_m3u8" })
        #expect(extlessVideoResult.playable == true && (extlessVideoResult.measuredBytesPerSecond ?? 0) > 0)
        #expect(server.requests.filter { $0.path == "/extless-video" }.count == 1)

        // Extensionless 200 OK JSON error on `*m3u8` line fails as `.notVideo` in ONE request (never marked playable).
        let extlessJSONResult = try #require(firstRun.first { $0.selection.lineName == "json_m3u8" })
        #expect(extlessJSONResult.playable == false && extlessJSONResult.failure == .notVideo)
        #expect(server.requests.filter { $0.path == "/extless-json-error" }.count == 1)

        let htmlResult = try #require(firstRun.first { $0.selection.lineName == "bad_m3u8" })
        #expect(htmlResult.playable == false && htmlResult.failure == .notVideo)

        // Advance 29m59s -> cache HIT, zero additional network requests!
        let countAfterFirst = server.requests.count
        clockState.withLock { $0 = $0.addingTimeInterval(29 * 60 + 59) }
        let cachedRun = await probe.probe(title: title)
        #expect(cachedRun.map(\.selection) == firstRun.map(\.selection))
        #expect(server.requests.count == countAfterFirst, "29m59s must hit the 30-minute in-memory cache")

        // Advance past 30m00s -> cache MISS, re-probed!
        clockState.withLock { $0 = $0.addingTimeInterval(2) }
        _ = await probe.probe(title: title)
        #expect(server.requests.count > countAfterFirst, "30m01s must expire the cache and re-probe")
    }

    @Test func partialSegmentBytesOnTimeoutStillSucceedWhileZeroByteTimeoutIsUncached() async throws {
        let server = try LoopbackHTTPServer { request in
            switch request.path {
            case "/partial-slow.mp4":
                // Sends 8 KiB of binary bytes then stalls until client timeout (truncatedAfter: 8192).
                return .init(status: 200, headers: ["Content-Type": "video/mp4"], body: Data(repeating: 0x47, count: 65_536), truncatedAfter: 8_192)
            case "/zero-slow.mp4":
                // Sends headers only (0 body bytes) then stalls until client timeout.
                return .init(status: 200, headers: ["Content-Type": "video/mp4"], body: Data(repeating: 0x47, count: 64), truncatedAfter: 0)
            case "/redirect-loop.mp4":
                return .redirect("/redirect-loop.mp4")
            case "/redirect-userinfo.mp4":
                let host = request.header("host") ?? "127.0.0.1"
                return .redirect("http://user:pass@\(host)/partial-slow.mp4")
            default:
                return .notFound
            }
        }
        let base = try await server.start()
        defer { server.releaseTruncated(); server.stop() }

        let probe = VodProbe(perLineTimeout: 0.4, maxSampleBytes: 64 * 1024, maxCacheEntries: 2)
        let source = VodSource(name: "示例源 A", baseURL: base)
        let partialLine = VodPlayLine(index: 0, name: "partial", episodes: [
            VodEpisode(number: 1, label: "正片", streamURL: base.appendingPathComponent("partial-slow.mp4")),
        ])
        let zeroLine = VodPlayLine(index: 1, name: "zero", episodes: [
            VodEpisode(number: 1, label: "正片", streamURL: base.appendingPathComponent("zero-slow.mp4")),
        ])
        let loopLine = VodPlayLine(index: 2, name: "loop", episodes: [
            VodEpisode(number: 1, label: "正片", streamURL: base.appendingPathComponent("redirect-loop.mp4")),
        ])
        let userinfoLine = VodPlayLine(index: 3, name: "userinfo", episodes: [
            VodEpisode(number: 1, label: "正片", streamURL: base.appendingPathComponent("redirect-userinfo.mp4")),
        ])
        let title = VodTitle(
            id: "m:slow|s0|2024",
            titleKey: "slow00000001",
            title: "雾港的回声",
            year: 2024,
            offers: [VodOffer(source: source, vodID: "1", title: "雾港的回声", year: 2024, lines: [partialLine, zeroLine, loopLine, userinfoLine], detailLoaded: true)]
        )

        let results = await probe.probe(title: title)
        let partial = try #require(results.first { $0.selection.lineName == "partial" })
        #expect(partial.playable == true && (partial.measuredBytesPerSecond ?? 0) > 0, "Partial segment bytes on timeout must produce a playable speed sample")

        let zero = try #require(results.first { $0.selection.lineName == "zero" })
        #expect(zero.playable == false && zero.failure == .timeout)
        // Transient .timeout must NOT be cached for 30 minutes (#12).
        #expect(await probe.cachedResult(titleKey: title.titleKey, selection: zero.selection) == nil)

        let loop = try #require(results.first { $0.selection.lineName == "loop" })
        #expect(loop.playable == false && loop.failure == .unreachable)
        let userinfo = try #require(results.first { $0.selection.lineName == "userinfo" })
        #expect(userinfo.playable == false && userinfo.failure == .unreachable)

        // Non-finite timeout clamps safely without trapping (#33).
        let clampedProbe = VodProbe(perLineTimeout: .nan)
        let clampedTitle = VodTitle(
            id: "m:clamp|s0|2024", titleKey: "clamp0000001", title: "时轨之门", year: 2024,
            offers: [VodOffer(source: source, vodID: "2", title: "时轨之门", year: 2024, lines: [loopLine], detailLoaded: true)]
        )
        let clampedResults = await clampedProbe.probe(title: clampedTitle)
        #expect(clampedResults.count == 1)
    }

    @Test func invalidationMidProbeDoesNotResurrectCacheAndMaxEntriesIsEnforced() async throws {
        let arrived = AsyncStream<Void>.makeStream()
        let releaseGate = VodTestGate()
        let server = try LoopbackHTTPServer { request in
            if request.path == "/gated.mp4" {
                arrived.continuation.yield()
                releaseGate.wait(timeout: 3)
                return .init(status: 200, headers: ["Content-Type": "video/mp4"], body: Data(repeating: 0x47, count: 4096))
            }
            return .init(status: 200, headers: ["Content-Type": "video/mp4"], body: Data(repeating: 0x47, count: 4096))
        }
        let base = try await server.start()
        defer {
            releaseGate.open()
            server.stop()
        }

        let probe = VodProbe(perLineTimeout: 5, maxSampleBytes: 4096, maxCacheEntries: 2)
        let source = VodSource(name: "示例源 A", baseURL: base)
        let gatedLine = VodPlayLine(index: 0, name: "gated", episodes: [
            VodEpisode(number: 1, label: "正片", streamURL: base.appendingPathComponent("gated.mp4")),
        ])
        let gatedSelection = VodLineSelection(sourceID: source.id, vodID: "1", lineName: "gated", lineIndex: 0)
        let gatedTitle = VodTitle(
            id: "m:gate|s0|2024", titleKey: "gate00000001", title: "时轨之门", year: 2024,
            offers: [VodOffer(source: source, vodID: "1", title: "时轨之门", year: 2024, lines: [gatedLine], detailLoaded: true)]
        )

        let task = Task { await probe.probe(title: gatedTitle) }
        var it = arrived.stream.makeAsyncIterator()
        _ = await it.next()

        // Invalidate source mid-flight, then release server response -> completed probe must NOT resurrect cache entry.
        await probe.invalidate(sourceID: source.id)
        releaseGate.open()
        _ = await task.value
        #expect(await probe.cachedResult(titleKey: gatedTitle.titleKey, selection: gatedSelection) == nil)

        // Probe 4 distinct lines with maxCacheEntries == 2 -> cache stays bounded to 2.
        let lines = (0..<4).map { idx in
            VodPlayLine(index: idx, name: "line\(idx)", episodes: [
                VodEpisode(number: 1, label: "正片", streamURL: base.appendingPathComponent("fast\(idx).mp4")),
            ])
        }
        let boundedTitle = VodTitle(
            id: "m:cap|s0|2024", titleKey: "cap000000001", title: "晴空物语", year: 2024,
            offers: [VodOffer(source: source, vodID: "2", title: "晴空物语", year: 2024, lines: lines, detailLoaded: true)]
        )
        _ = await probe.probe(title: boundedTitle)
        #expect(await probe.cachedEntryCount <= 2)
    }

    @Test func cancelledProbeDoesNotPoisonCache() async throws {
        let requestArrived = AsyncStream<Void>.makeStream()
        let server = try LoopbackHTTPServer { _ in
            requestArrived.continuation.yield()
            return .init(status: 200, headers: ["Content-Type": "application/vnd.apple.mpegurl"], body: Data(repeating: 0x20, count: 64), truncatedAfter: 4)
        }
        let base = try await server.start()
        defer { server.releaseTruncated(); server.stop() }

        let probe = VodProbe(perLineTimeout: 5)
        let source = VodSource(name: "示例源 A", baseURL: base)
        let line = VodPlayLine(index: 0, name: "m3u8", episodes: [
            VodEpisode(number: 1, label: "第01集", streamURL: base.appendingPathComponent("slow.m3u8")),
        ])
        let selection = VodLineSelection(sourceID: source.id, vodID: "1", lineName: "m3u8", lineIndex: 0)
        let title = VodTitle(
            id: "m:cancel|s0|2024",
            titleKey: "cancel000001",
            title: "晴空物语",
            year: 2024,
            offers: [VodOffer(source: source, vodID: "1", title: "晴空物语", year: 2024, lines: [line], detailLoaded: true)]
        )

        let task = Task { await probe.probe(title: title) }
        var iterator = requestArrived.stream.makeAsyncIterator()
        _ = await iterator.next()
        task.cancel()
        _ = await task.value

        let cached = await probe.cachedResult(titleKey: title.titleKey, selection: selection)
        #expect(cached == nil, "Cancelled probe must not cache a failure entry")
    }
}

/// Synchronous condition gate safe to open/close from async Swift 6 test functions without warnings.
final class VodTestGate: @unchecked Sendable {
    private let condition = NSCondition()
    private var isOpen = false

    func open() {
        condition.lock()
        isOpen = true
        condition.broadcast()
        condition.unlock()
    }

    func close() {
        condition.lock()
        isOpen = false
        condition.unlock()
    }

    func wait(timeout: TimeInterval) {
        condition.lock()
        let limit = Date().addingTimeInterval(timeout)
        while !isOpen && Date() < limit {
            condition.wait(until: limit)
        }
        condition.unlock()
    }
}

/// Minimal loopback server that intentionally ignores `Range` headers and replies `HTTP/1.1 200 OK`
/// with a full `Content-Length` body, verifying `CappedSpeedSampler`'s mid-stream byte-cap abort.
private final class RangeIgnoringLoopbackServer: @unchecked Sendable {
    private let body: Data
    private let queue = DispatchQueue(label: "flayer.tests.vod.range-ignoring")
    private var listener: NWListener?
    private let countLock = OSAllocatedUnfairLock(initialState: 0)

    var requestCount: Int { countLock.withLock { $0 } }

    init(bodySize: Int) throws {
        self.body = Data(repeating: 0x47, count: bodySize)
    }

    func start() async throws -> URL {
        let (created, port) = try await RemoteCacheWiringTests.startNonEphemeralListener(on: queue) { [weak self] conn in
            self?.handle(conn)
        }
        listener = created
        return URL(string: "http://127.0.0.1:\(port)")!
    }

    func stop() {
        listener?.cancel()
        listener = nil
    }

    private func handle(_ conn: NWConnection) {
        conn.start(queue: queue)
        conn.receive(minimumIncompleteLength: 1, maximumLength: 16_384) { [weak self] _, _, _, _ in
            guard let self else { conn.cancel(); return }
            self.countLock.withLock { $0 += 1 }
            let header = "HTTP/1.1 200 OK\r\nContent-Type: video/mp2t\r\nContent-Length: \(self.body.count)\r\nConnection: close\r\n\r\n"
            var payload = Data(header.utf8)
            payload.append(self.body)
            conn.send(content: payload, completion: .contentProcessed { _ in
                conn.cancel()
            })
        }
    }
}
