import Foundation
import Network
import Testing
@testable import Flayer

@Suite("Remote byte cache HTTP path", .serialized)
struct RemoteCacheProxyTests {
    private static let blockSize = 1024
    private static let length = 4 * blockSize + 5
    private static let seed: UInt64 = 0x5a38_aeb4_742d_86fb
    private static let etag = "\"fixture-v1\""
    private static let contentType = "video/x-matroska"

    private enum RangeCase: String, CaseIterable, Sendable {
        case full, first, middle, last, openEnded, suffix, maxSuffix, oversizedEnd, maxEnd, unsatisfiable, head, headRange

        var method: String { self == .head || self == .headRange ? "HEAD" : "GET" }

        var header: String? {
            switch self {
            case .full, .head: nil
            case .first: "bytes=0-0"
            case .middle: "bytes=1020-1041"
            case .last: "bytes=4100-4100"
            case .openEnded: "bytes=4093-"
            case .suffix: "bytes=-13"
            case .maxSuffix: "bytes=-9223372036854775807"
            case .oversizedEnd: "bytes=4097-99999"
            case .maxEnd: "bytes=4097-9223372036854775807"
            case .unsatisfiable: "bytes=4101-"
            case .headRange: "bytes=99-123"
            }
        }

        var range: Range<Int> {
            switch self {
            case .full, .head, .maxSuffix: 0..<RemoteCacheProxyTests.length
            case .first: 0..<1
            case .middle: 1020..<1042
            case .last: 4100..<4101
            case .openEnded: 4093..<4101
            case .suffix: 4088..<4101
            case .oversizedEnd, .maxEnd: 4097..<4101
            case .unsatisfiable: 0..<0
            case .headRange: 99..<124
            }
        }

        var status: Int {
            switch self {
            case .full, .head: 200
            case .unsatisfiable: 416
            default: 206
            }
        }
    }

    /// A single deterministic client follows the advertised framing; use the same test on old/new trees.
    /// Timings include this fixture's source-port allocation. Socket count and all byte comparisons are exact.
    @Test(.timeLimit(.minutes(1)))
    func agyFramedLoopbackRequestsReuseConnections() async throws {
        let f = try Fixture()
        defer { f.close() }
        let cache = f.makeCache()
        let d = f.descriptor(base: try await f.upstream.start())
        let url = try #require(await cache.localURL(for: d))
        let warm = try await request(url)
        try #require(warm.body == f.bytes)
        try #require(await cache.fractionCached(for: d.identity) == 1)
        let before = f.upstream.requests.count
        let port = try loopbackPort(for: url)
        var counts: [Int] = [], times: [Double] = []
        for _ in 0..<5 {
            var socket: NWConnection?
            var count = 0
            let start = ProcessInfo.processInfo.systemUptime
            defer { socket?.cancel() }
            for i in 0..<12 {
                if socket == nil {
                    socket = try await RemoteCacheWiringTests.connectLoopbackClient(port: port, on: Self.clientQueue)
                    count += 1
                }
                let s = try #require(socket)
                let at = (i * 317) % (Self.length - 16), isHead = i % 4 == 0
                let ctl = i == 11 ? "Connection: close\r\n" : ""
                let h = "\(isHead ? "HEAD" : "GET") \(url.path) HTTP/1.1\r\nHost: 127.0.0.1:\(port.rawValue)\r\n\(ctl)Range: bytes=\(at)-\(at+15)\r\n\r\n"
                try await RemoteCacheWiringTests.sendBytes(Data(h.utf8), on: s)
                let (head, body) = try await readFramedResponse(s, bodyLength: isHead ? 0 : 16)
                try #require(head.hasPrefix("HTTP/1.1 206 "))
                try #require(head.contains("\r\ncontent-length: 16\r\n"))
                try #require(body == (isHead ? Data() : f.bytes.subdata(in: at..<(at + 16))))
                if head.contains("\r\nconnection: close\r\n") { s.cancel(); socket = nil }
            }
            times.append((ProcessInfo.processInfo.systemUptime - start) * 1000); counts.append(count)
        }
        await cache.release(url)
        #expect(f.upstream.requests.count == before)
        print("AGY_LOCAL_12_REQ_CONNECTIONS=\(counts) MS=\(times)")
        #expect(counts == Array(repeating: 1, count: 5))
    }

    private func readFramedResponse(_ s: NWConnection, bodyLength: Int) async throws -> (String, Data) {
        let end = Data("\r\n\r\n".utf8)
        var data = Data()
        while data.count <= 16_384 + bodyLength {
            let (more, done) = try await RemoteCacheWiringTests.receiveChunk(on: s)
            if let more { data.append(more) }
            if let marker = data.range(of: end), data.count - marker.upperBound == bodyLength {
                let start = String(decoding: data[..<marker.upperBound], as: UTF8.self)
                guard let split = start.range(of: "\r\n")?.lowerBound else { throw URLError(.badServerResponse) }
                return (String(start[..<split]) + start[split...].lowercased(), Data(data[marker.upperBound...]))
            }
            if done { break }
        }
        throw URLError(.badServerResponse)
    }

    @Test func agyProgressGateCapsHotPathAndStartsFreshAfterAClockReset() {
        var gate = RemoteCacheProxy.DeliveryProgressGate()
        let accepted = (0..<4_096).filter { gate.admit(Double($0) / 1000) }
        #expect(accepted == Array(stride(from: 0, through: 4000, by: 250)))
        let resetAccepted = gate.admit(0)
        #expect(resetAccepted)
    }

    @Test(.timeLimit(.minutes(1)))
    func agyBufferedHeadsAreAnsweredInOrderAndExplicitCloseWins() async throws {
        let f = try Fixture()
        defer { f.close() }
        let cache = f.makeCache()
        let d = f.descriptor(base: try await f.upstream.start())
        let url = try #require(await cache.localURL(for: d))
        let port = try loopbackPort(for: url)
        let s = try await RemoteCacheWiringTests.connectLoopbackClient(port: port, on: Self.clientQueue)
        defer { s.cancel() }
        let one = "HEAD \(url.path) HTTP/1.1\r\nHost: 127.0.0.1:\(port.rawValue)\r\nRange: bytes=10-13\r\n\r\n"
        let two = "GET \(url.path) HTTP/1.1\r\nHost: 127.0.0.1:\(port.rawValue)\r\nRange: bytes=127-133\r\nConnection: keep-alive, CLOSE\r\n\r\n"
        try await RemoteCacheWiringTests.sendBytes(Data((one + two).utf8), on: s)
        var wire = Data()
        while true {
            let (more, done) = try await RemoteCacheWiringTests.receiveChunk(on: s)
            if let more { wire.append(more) }
            if done { break }
        }
        let end = Data("\r\n\r\n".utf8)
        let h1 = try #require(wire.range(of: end)), h2 = try #require(wire[h1.upperBound...].range(of: end))
        #expect(String(decoding: wire[..<h1.upperBound], as: UTF8.self).contains("Content-Range: bytes 10-13/"))
        let second = String(decoding: wire[h1.upperBound..<h2.upperBound], as: UTF8.self).lowercased()
        #expect(second.hasPrefix("http/1.1 206 ") && second.contains("connection: close"))
        #expect(wire[h2.upperBound...] == f.bytes.subdata(in: 127..<134))
        await cache.release(url)
    }

    @Test(.timeLimit(.minutes(1)))
    func agyUnregisterClosesAnIdleReusableRoute() async throws {
        let f = try Fixture()
        defer { f.close() }
        let cache = f.makeCache(), base = try await f.upstream.start()
        let url = try #require(await cache.localURL(for: f.descriptor(base: base))), port = try loopbackPort(for: url)
        let s = try await RemoteCacheWiringTests.connectLoopbackClient(port: port, on: Self.clientQueue)
        defer { s.cancel() }
        let req = "HEAD \(url.path) HTTP/1.1\r\nHost: 127.0.0.1:\(port.rawValue)\r\nRange: bytes=0-0\r\n\r\n"
        try await RemoteCacheWiringTests.sendBytes(Data(req.utf8), on: s)
        let (header, _) = try await readFramedResponse(s, bodyLength: 0)
        try #require(header.contains("\r\nconnection: keep-alive\r\n"))
        await cache.release(url)
        let (rest, done) = try await RemoteCacheWiringTests.receiveChunk(on: s)
        #expect(done && (rest?.isEmpty ?? true))
    }

    @Test(arguments: RangeCase.allCases)
    private func rangeSemantics(_ example: RangeCase) async throws {
        let fixture = try Fixture()
        defer { fixture.close() }
        let base = try await fixture.upstream.start()
        let cache = fixture.makeCache()
        let descriptor = fixture.descriptor(base: base)
        let url = try #require(await cache.localURL(for: descriptor))
        let response = try await request(url, method: example.method, range: example.header)
        let range = example.range
        #expect(response.status == example.status)
        #expect(response.headers["content-length"] == String(range.count))
        #expect(response.headers["accept-ranges"] == "bytes")
        if example.status != 416 {
            #expect(response.headers["content-type"] == Self.contentType)
        }
        let expectedRange: String?
        switch example.status {
        case 206: expectedRange = "bytes \(range.lowerBound)-\(range.upperBound - 1)/\(Self.length)"
        case 416: expectedRange = "bytes */\(Self.length)"
        default: expectedRange = nil
        }
        #expect(response.headers["content-range"] == expectedRange)
        let expected = example.method == "HEAD" ? Data() : fixture.bytes.subdata(in: range)
        #expect(response.body == expected, "seed: \(Self.seed), range case: \(example)")
        await cache.release(url)
    }

    @Test func repeatedAndOverlappingReadsFetchOnlyMissingBlocks() async throws {
        let fixture = try Fixture()
        defer { fixture.close() }
        let base = try await fixture.upstream.start()
        let cache = fixture.makeCache()
        let descriptor = fixture.descriptor(base: base)
        let url = try #require(await cache.localURL(for: descriptor))
        let first = try await request(url, range: "bytes=17-180")
        #expect(first.status == 206)
        #expect(first.body == fixture.bytes.subdata(in: 17..<181), "seed: \(Self.seed)")
        #expect(fixture.upstream.ranges == ["bytes=0-1023"])

        let again = try await request(url, range: "bytes=17-180")
        #expect(again.status == 206)
        #expect(again.body == fixture.bytes.subdata(in: 17..<181), "seed: \(Self.seed)")
        #expect(fixture.upstream.ranges == ["bytes=0-1023"])

        let overlap = try await request(url, range: "bytes=1000-1400")
        #expect(overlap.status == 206)
        #expect(overlap.body == fixture.bytes.subdata(in: 1000..<1401), "seed: \(Self.seed)")
        #expect(fixture.upstream.ranges == ["bytes=0-1023", "bytes=1024-2047"])
        #expect(await cache.coveredRanges(for: descriptor.identity) == [0..<2048])
        #expect(await cache.fractionCached(for: descriptor.identity) == 2048.0 / Double(Self.length))
        await cache.release(url)
    }

    @Test func reopeningOverTheSameFolderReadsFromDiskAndKeepsConnectionDetailsPrivate() async throws {
        let fixture = try Fixture()
        defer { fixture.close() }
        let base = try await fixture.upstream.start()
        let locator = "fixture-private-location"
        let headerValue = "fixture-header-marker"
        var components = try #require(URLComponents(url: base.appendingPathComponent("exercise.mkv"), resolvingAgainstBaseURL: false))
        components.queryItems = [URLQueryItem(name: "signature", value: locator)]
        let upstream = RemoteCacheUpstream(url: try #require(components.url), headers: ["X-Fixture": headerValue])
        let descriptor = RemoteCacheDescriptor(identity: fixture.identity, upstream: upstream)

        do {
            let first = fixture.makeCache()
            let local = try #require(await first.localURL(for: descriptor))
            let response = try await request(local)
            #expect(response.status == 200)
            #expect(response.body == fixture.bytes, "seed: \(Self.seed)")
            #expect(await first.usage() == Int64(Self.length))
            await first.release(local)
        }
        #expect(!fixture.upstream.requests.isEmpty)
        #expect(fixture.upstream.requests.allSatisfy { $0.header("x-fixture") == headerValue })
        let requestsBefore = fixture.upstream.requests.count
        let second = fixture.makeCache()
        let local = try #require(await second.localURL(for: descriptor))
        let response = try await request(local, range: "bytes=4093-")
        #expect(response.status == 206)
        #expect(response.headers["content-type"] == Self.contentType)
        #expect(response.body == fixture.bytes.subdata(in: 4093..<Self.length), "seed: \(Self.seed)")
        #expect(fixture.upstream.requests.count == requestsBefore)
        #expect(await second.fractionCached(for: descriptor.identity) == 1)

        let entries = try await fixture.settledCacheFiles()
        let index = try #require(entries.first { $0.pathExtension == "json" })
        #expect(entries.count == 2)
        let metadata = try String(contentsOf: index, encoding: .utf8)
        let names = entries.map(\.path).joined(separator: "\n")
        for sentinel in [locator, headerValue, "127.0.0.1", "exercise.mkv", "X-Fixture"] {
            #expect(!metadata.contains(sentinel))
            #expect(!names.contains(sentinel))
        }
        await second.release(local)
    }

    @Test func cacheOnlyEndsAtTheFirstHoleWithoutContactingUpstream() async throws {
        let fixture = try Fixture()
        defer { fixture.close() }
        let base = try await fixture.upstream.start()
        let cache = fixture.makeCache()
        let descriptor = fixture.descriptor(base: base)
        let filling = try #require(await cache.localURL(for: descriptor))
        let warm = try await request(filling, range: "bytes=0-1023")
        #expect(warm.status == 206)
        #expect(warm.body == fixture.bytes.subdata(in: 0..<1024), "seed: \(Self.seed)")
        #expect(await cache.coveredRanges(for: descriptor.identity) == [0..<1024])
        await cache.release(filling)

        let cachedOnly = fixture.descriptor(base: base, options: .init(cacheOnly: true, priority: .background))
        let local = try #require(await cache.localURL(for: cachedOnly))
        let prefix = try await request(local, range: "bytes=17-1350")
        #expect(prefix.status == 206)
        #expect(prefix.body == fixture.bytes.subdata(in: 17..<1024), "seed: \(Self.seed)")
        let hole = try await request(local, range: "bytes=1024-1100")
        #expect(hole.body.isEmpty)
        #expect(fixture.upstream.ranges == ["bytes=0-1023"])
        await cache.release(local)
    }

    @Test func lowDiskAndNonpersistentRegistrationsStreamWithoutWriting() async throws {
        let fixture = try Fixture()
        defer { fixture.close() }
        let base = try await fixture.upstream.start()
        let lowDisk = fixture.makeCache(freeSpace: 0)
        let nonpersistent = fixture.makeCache()
        let range = "bytes=0-1023"
        for (cache, persistent) in [(lowDisk, true), (nonpersistent, false)] {
            let descriptor = fixture.descriptor(base: base, options: .init(persistent: persistent))
            let local = try #require(await cache.localURL(for: descriptor))
            let response = try await request(local, range: range)
            #expect(response.status == 206)
            #expect(response.body == fixture.bytes.subdata(in: 0..<1024), "seed: \(Self.seed)")
            #expect(await cache.usage() == 0)
            #expect(try fixture.cacheFiles().isEmpty)
            #expect(try FileManager.default.contentsOfDirectory(atPath: fixture.root.path).isEmpty)
            await cache.release(local)
        }
        #expect(fixture.upstream.ranges == [range, range])
    }

    @Test func aFileLargerThanTheCapStillStreamsToTheEnd() async throws {
        let fixture = try Fixture()
        defer { fixture.close() }
        let base = try await fixture.upstream.start()
        let cache = fixture.makeCache(capacity: 1024)
        let local = try #require(await cache.localURL(for: fixture.descriptor(base: base)))
        let response = try await request(local)
        #expect(response.status == 200)
        #expect(response.body == fixture.bytes, "seed: \(Self.seed)")
        #expect(await cache.usage() == 1024)
        #expect(await cache.coveredRanges(for: fixture.identity) == [0..<1024])
        await cache.release(local)
    }

    @Test func missingValidatorOrLengthPassesThroughWithoutPersistence() async throws {
        let fixture = try Fixture()
        defer { fixture.close() }
        let base = try await fixture.upstream.start()
        let upstream = RemoteCacheUpstream(url: base.appendingPathComponent("clip.mkv"))
        let cache = fixture.makeCache()
        let identities: [RemoteCacheIdentity] = [
            .drive(id: "fixture", path: "/unknown-validator", totalLength: Int64(Self.length), validator: nil),
            .drive(id: "fixture", path: "/unknown-length", totalLength: nil, validator: .etag(Self.etag))
        ]
        for identity in identities {
            let descriptor = RemoteCacheDescriptor(identity: identity, upstream: upstream)
            let local = try #require(await cache.localURL(for: descriptor))
            let response = try await request(local, range: "bytes=12-41")
            #expect(response.status == 206)
            #expect(response.headers["content-range"] == "bytes 12-41/\(Self.length)")
            #expect(response.body == fixture.bytes.subdata(in: 12..<42), "seed: \(Self.seed)")
            #expect(await cache.usage() == 0)
            await cache.release(local)
        }
        #expect(fixture.upstream.ranges == ["bytes=12-41", "bytes=12-41"])
    }

    @Test func aConflictingUpstreamValidatorDropsTheOldEntry() async throws {
        let fixture = try Fixture()
        defer { fixture.close() }
        let changed = try Fixture(mode: .changedValidator)
        defer { changed.close() }
        let oldBase = try await fixture.upstream.start()
        let newBase = try await changed.upstream.start()
        let cache = fixture.makeCache()
        let old = try #require(await cache.localURL(for: fixture.descriptor(base: oldBase)))
        let first = try await request(old, range: "bytes=0-1023")
        #expect(first.status == 206)
        #expect(first.body == fixture.bytes.subdata(in: 0..<1024), "seed: \(fixture.payloadSeed)")
        #expect(await cache.coveredRanges(for: fixture.identity) == [0..<1024])
        await cache.release(old)

        let renewed = try #require(await cache.localURL(for: fixture.descriptor(base: newBase)))
        let later = try await request(renewed, range: "bytes=1050-1100")
        #expect(later.status == 206)
        #expect(later.body == changed.bytes.subdata(in: 1050..<1101), "seed: \(changed.payloadSeed)")
        #expect(await cache.coveredRanges(for: fixture.identity).isEmpty)
        #expect(await cache.usage() == 0)
        await cache.release(renewed)
    }

    @Test func aServerIgnoringRangesCachesOnlyACompleteSequentialRead() async throws {
        let fixture = try Fixture(mode: .ignoreRanges)
        defer { fixture.close() }
        let base = try await fixture.upstream.start()
        let cache = fixture.makeCache()
        let descriptor = fixture.descriptor(base: base)
        let url = try #require(await cache.localURL(for: descriptor))

        let sought = try await request(url, range: "bytes=1100-1199")
        #expect(sought.status == 206)
        #expect(sought.headers["content-range"] == "bytes 1100-1199/\(Self.length)")
        #expect(sought.body == fixture.bytes.subdata(in: 1100..<1200), "seed: \(Self.seed)")
        #expect(await cache.usage() == 0)

        let full = try await request(url)
        #expect(full.status == 200)
        #expect(full.body == fixture.bytes, "seed: \(Self.seed)")
        #expect(await cache.usage() == Int64(Self.length))
        let upstreamRequestCount = fixture.upstream.requests.count

        let warm = try await request(url, range: "bytes=1100-1199")
        #expect(warm.status == 206)
        #expect(warm.body == fixture.bytes.subdata(in: 1100..<1200), "seed: \(Self.seed)")
        #expect(fixture.upstream.requests.count == upstreamRequestCount)
        await cache.release(url)
    }

    /// The scripted upstream sends the headers and 1500 of the promised 2048 body bytes in ONE write and then
    /// closes. URLSession (CFNetwork) does not reliably hand such bytes to its delegate when the end of the
    /// stream is already queued behind them: under load it reports the 206 headers and then error -1005 with
    /// no body at all, which is then, correctly, a "no data" answer that is not retried. That is a property of
    /// the platform, not of the cache, and it made this test fail about one run in three when other work
    /// competed for the machine. So the upstream holds the connection open after the write and closes it only
    /// once the player side has received the bytes (`holdResponsesOpen` / `releaseHeldResponses`), which
    /// leaves the cache a genuine mid-body loss after delivered bytes. A bound (not a pause the outcome
    /// depends on) frees the upstream if the bytes never reach the player, and then the assertions fail.
    @Test func aTruncatedUpstreamBodyNeverShiftsOrFillsMissingBytes() async throws {
        let fixture = try Fixture(mode: .truncatePastFirstBlock)
        defer { fixture.close() }
        fixture.upstream.holdResponsesOpen()
        let base = try await fixture.upstream.start()
        let cache = fixture.makeCache()
        let url = try #require(await cache.localURL(for: fixture.descriptor(base: base)))
        let upstream = fixture.upstream
        let deadline = Task {
            try? await Task.sleep(for: .seconds(10))
            upstream.releaseHeldResponses()
        }
        defer { deadline.cancel() }
        let started = ContinuousClock.now
        let response = try await request(url, range: "bytes=0-2047") { received in
            if received >= 1500 { upstream.releaseHeldResponses() }
        }
        let elapsed = ContinuousClock.now - started
        let covered = await cache.coveredRanges(for: fixture.identity)
        let evidence = "body \(response.body.count) bytes, status \(response.status), content-length "
            + "\(response.headers["content-length"] ?? "nil"), elapsed \(elapsed), upstream ranges "
            + "\(fixture.upstream.ranges), covered \(covered), seed \(Self.seed)"
        #expect(response.status == 206, "\(evidence)")
        #expect(response.headers["content-length"] == "2048", "\(evidence)")
        #expect(response.body.count >= 1024 && response.body.count < 2048, "\(evidence)")
        #expect(response.body == fixture.bytes.prefix(response.body.count), "\(evidence)")
        #expect(covered == [0..<1024], "\(evidence)")
        await cache.release(url)
    }

    @Test func aCrossOriginRedirectCarriesRangeButNoCallerHeaders() async throws {
        let fixture = try Fixture()
        defer { fixture.close() }
        let destination = try await fixture.upstream.start().appendingPathComponent("redirected.mkv")
        let redirector = try ScriptedUpstream { _ in
            Data("HTTP/1.1 302 Found\r\nLocation: \(destination.absoluteString)\r\nContent-Length: 0\r\nConnection: close\r\n\r\n".utf8)
        }
        defer { redirector.stop() }
        let origin = try await redirector.start().appendingPathComponent("exercise.mkv")
        let headers = ["Authorization": "Bearer fixture-only", "Cookie": "fixture=only", "X-Fixture": "source-only"]
        let descriptor = RemoteCacheDescriptor(identity: fixture.identity, upstream: .init(url: origin, headers: headers))
        let cache = fixture.makeCache()
        let local = try #require(await cache.localURL(for: descriptor))
        let response = try await request(local, range: "bytes=12-41")
        #expect(response.status == 206)
        #expect(response.body == fixture.bytes.subdata(in: 12..<42), "seed: \(Self.seed)")
        let first = try #require(redirector.requests.first)
        let second = try #require(fixture.upstream.requests.first)
        #expect(redirector.ranges == ["bytes=0-1023"])
        #expect(fixture.upstream.ranges == ["bytes=0-1023"])
        for (field, marker) in headers {
            #expect(first.header(field) == marker)
            #expect(second.header(field) == nil)
        }
        #expect(first.header("accept-encoding") == "identity")
        #expect(second.header("accept-encoding") == "identity")
        await cache.release(local)
    }

    @Test func sameOriginRedirectReauthorizesEveryHopAndRefusesWhenRedirectHopThrows() async throws {
        let startURL = try #require(URL(string: "http://127.0.0.1:19401/Movies/Start.mkv"))
        let targetURL = try #require(URL(string: "http://127.0.0.1:19401/Movies/Target.mkv"))
        let payload = Data("0123456789abcdef".utf8)

        final class Recorder: @unchecked Sendable {
            let lock = NSLock()
            var authorizedURLs: [URL] = []
            var sentRequests: [URLRequest] = []
            var failOnSecondHop = false
        }

        // (a.1) Healthy same-origin 307: authorize runs on hop 0 AND hop 1, and hop 1 carries call 2's fresh header.
        let healthy = Recorder()
        let healthyTransport = RemoteCacheHTTPTransport { request in
            let index = healthy.lock.withLock { () -> Int in
                healthy.sentRequests.append(request)
                return healthy.sentRequests.count
            }
            let reqURL = try #require(request.url)
            if index == 1 {
                let redirect = try #require(HTTPURLResponse(
                    url: reqURL, statusCode: 307, httpVersion: "HTTP/1.1",
                    headerFields: ["Location": "/Movies/Target.mkv"]
                ))
                return RemoteCacheHTTPExchange(response: redirect, next: { nil }, cancel: {})
            }
            let ok = try #require(HTTPURLResponse(
                url: reqURL, statusCode: 206, httpVersion: "HTTP/1.1",
                headerFields: ["Content-Range": "bytes 0-15/16", "Content-Length": "16"]
            ))
            let delivered = LockFlag()
            return RemoteCacheHTTPExchange(
                response: ok,
                next: { delivered.get() ? nil : { delivered.set(true); return payload }() },
                cancel: {}
            )
        }
        let healthyUpstream = RemoteCacheUpstream(
            url: startURL,
            headers: ["Authorization": "Basic stale-initial", "X-Origin-Marker": "kept-same-origin"],
            authorize: { hopURL in
                let call = healthy.lock.withLock { () -> Int in
                    healthy.authorizedURLs.append(hopURL)
                    return healthy.authorizedURLs.count
                }
                return "Basic hop-\(call)"
            }
        )
        let exchange = try await healthyTransport.open(healthyUpstream, method: "GET", range: "bytes=0-15")
        #expect(exchange.response.statusCode == 206)
        #expect(try await exchange.next() == payload)
        let (healthyAuthURLs, healthySent) = healthy.lock.withLock { (healthy.authorizedURLs, healthy.sentRequests) }
        #expect(healthyAuthURLs == [startURL, targetURL], "authorize must run on both hop 0 and hop 1")
        #expect(healthySent.count == 2)
        #expect(healthySent[0].value(forHTTPHeaderField: "Authorization") == "Basic hop-1")
        #expect(healthySent[1].value(forHTTPHeaderField: "Authorization") == "Basic hop-2",
                "same-origin redirect hop 1 must carry call 2's fresh Authorization rather than initial or hop 0's")
        #expect(healthySent[1].value(forHTTPHeaderField: "X-Origin-Marker") == "kept-same-origin")
        #expect(healthySent[1].value(forHTTPHeaderField: "Range") == "bytes=0-15")

        // (a.2) Refused hop 1: when call 2 throws after a same-origin 307, hop 1 is never sent.
        struct TakeoverError: Error {}
        let refused = Recorder()
        refused.failOnSecondHop = true
        let refusedTransport = RemoteCacheHTTPTransport { request in
            refused.lock.withLock { refused.sentRequests.append(request) }
            let reqURL = try #require(request.url)
            let redirect = try #require(HTTPURLResponse(
                url: reqURL, statusCode: 307, httpVersion: "HTTP/1.1",
                headerFields: ["Location": targetURL.absoluteString]
            ))
            return RemoteCacheHTTPExchange(response: redirect, next: { nil }, cancel: {})
        }
        let refusedUpstream = RemoteCacheUpstream(
            url: startURL,
            headers: ["Authorization": "Basic stale-initial"],
            authorize: { hopURL in
                let (call, shouldFail) = refused.lock.withLock { () -> (Int, Bool) in
                    refused.authorizedURLs.append(hopURL)
                    return (refused.authorizedURLs.count, refused.failOnSecondHop)
                }
                if call >= 2 && shouldFail { throw TakeoverError() }
                return "Basic hop-\(call)"
            }
        )
        await #expect(throws: RemoteCacheFetchError.unauthorized) {
            _ = try await refusedTransport.open(refusedUpstream, method: "GET", range: "bytes=0-15")
        }
        let (refusedAuthURLs, refusedSent) = refused.lock.withLock { (refused.authorizedURLs, refused.sentRequests) }
        #expect(refusedAuthURLs == [startURL, targetURL])
        #expect(refusedSent.count == 1, "throwing on hop 1 re-authorisation must send zero requests to the redirect target")
    }

    @Test(arguments: [false, true])
    func anExpiredLinkRefreshesOnce(_ refreshedLinkWorks: Bool) async throws {
        let fixture = try Fixture()
        defer { fixture.close() }
        let base = try await fixture.upstream.start()
        let denied = try ScriptedUpstream { _ in
            Data("HTTP/1.1 403 Forbidden\r\nContent-Length: 0\r\nConnection: close\r\n\r\n".utf8)
        }
        defer { denied.stop() }
        let expired = try await denied.start().appendingPathComponent("expired.mkv")
        let replacement = (refreshedLinkWorks ? base : expired.deletingLastPathComponent())
            .appendingPathComponent("replacement.mkv")
        let calls = RefreshCalls()
        let descriptor = RemoteCacheDescriptor(identity: fixture.identity, upstream: .init(url: expired), refresh: {
            await calls.record()
            return RemoteCacheUpstream(url: replacement)
        })
        let cache = fixture.makeCache()
        let local = try #require(await cache.localURL(for: descriptor))
        let response = try await request(local, range: "bytes=12-41")
        #expect(await calls.count == 1)
        if refreshedLinkWorks {
            #expect(response.status == 206)
            #expect(response.body == fixture.bytes.subdata(in: 12..<42), "seed: \(Self.seed)")
            #expect(denied.ranges == ["bytes=0-1023"])
            #expect(fixture.upstream.ranges == ["bytes=0-1023"])
        } else {
            #expect(response.status == 403)
            #expect(response.body.isEmpty)
            #expect(denied.ranges == ["bytes=0-1023", "bytes=0-1023"])
            #expect(fixture.upstream.requests.isEmpty)
        }
        await cache.release(local)
    }

    @Test func onlyTheRegisteredSecretTokenAndPathWithLoopbackHostAreRouted() async throws {
        let fixture = try Fixture()
        defer { fixture.close() }
        let base = try await fixture.upstream.start()
        let cache = fixture.makeCache()
        let descriptor = fixture.descriptor(base: base)
        let url = try #require(await cache.localURL(for: descriptor))
        #expect(url.host == "127.0.0.1")
        #expect(url.pathExtension == "mkv")
        let parts = url.path.split(separator: "/").map(String.init)
        try #require(parts.count == 3)
        let probes: [(target: String?, host: String?, method: String)] = [
            ("/\(parts[1])/\(parts[2])", nil, "GET"),
            ("/incorrect/\(parts[1])/\(parts[2])", nil, "GET"),
            ("/\(parts[0])/incorrect/\(parts[2])", nil, "GET"),
            ("/\(parts[0])/\(parts[1])/unknown.mkv", nil, "GET"),
            ("/\(parts[0])/\(parts[1])/../\(parts[2])", nil, "GET"),
            (nil, "unregistered.invalid", "GET"),
            (nil, nil, "POST")
        ]
        for probe in probes {
            let response = try await request(url, method: probe.method, target: probe.target, host: probe.host)
            #expect(response.status == 404)
            #expect(response.body.isEmpty)
        }
        await cache.release(url)
        let revoked = try await request(url)
        #expect(revoked.status == 404)
        #expect(revoked.body.isEmpty)
        #expect(fixture.upstream.requests.isEmpty)
    }

    @Test(.timeLimit(.minutes(1)))
    func anIncompleteRequestHeadIsClosedAtItsDeadline() async throws {
        let (server, deadlines) = makeServerWithManualHeadDeadlines()
        let url = try #require(await server.register(fileExtension: "mkv") { _, connection in
            _ = await RemoteCacheHTTPServer.send(RemoteCacheHTTPServer.head(status: 200, length: 0),
                                                 on: connection, final: true)
        })
        let port = try loopbackPort(for: url)
        let queue = DispatchQueue(label: "Flayer.Tests.RemoteCacheIncompleteHead")
        let connection = try await RemoteCacheWiringTests.connectLoopbackClient(port: port, on: queue)
        defer { connection.cancel() }
        var scheduled = deadlines.makeAsyncIterator()
        let deadline = try #require(await scheduled.next())
        #expect(deadline.timeout == .seconds(3))

        // Send part of a head without its terminating blank line.
        let sent = await RemoteCacheHTTPServer.send(Data("GET ".utf8), on: connection)
        try #require(sent)
        deadline.fire()
        let closedWithoutResponse = await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                connection.receive(minimumIncompleteLength: 1, maximumLength: 1024) { bytes, _, complete, error in
                    continuation.resume(returning: (complete || error != nil) && (bytes?.isEmpty ?? true))
                }
            }
        } onCancel: {
            connection.cancel()
        }
        #expect(closedWithoutResponse)
        await server.unregister(url)
    }

    @Test(.timeLimit(.minutes(1)))
    func idleHeadConnectionsDoNotUseThePlaybackClientSlots() async throws {
        let (server, deadlines) = makeServerWithManualHeadDeadlines()
        let url = try #require(await server.register(fileExtension: "mkv") { _, connection in
            _ = await RemoteCacheHTTPServer.send(RemoteCacheHTTPServer.head(status: 200, length: 0),
                                                 on: connection, final: true)
        })
        let port = try loopbackPort(for: url)
        let queue = DispatchQueue(label: "Flayer.Tests.RemoteCacheIdleHeads")
        var idle: [NWConnection] = []
        defer { idle.forEach { $0.cancel() } }
        var scheduled = deadlines.makeAsyncIterator()
        for _ in 0..<64 {
            let connection = try await RemoteCacheWiringTests.connectLoopbackClient(port: port, on: queue)
            idle.append(connection)
            // Each scheduled deadline confirms the server accepted this socket. Keep it pending.
            _ = try #require(await scheduled.next())
        }

        let reconnect = try await request(url)
        #expect(reconnect.status == 200)
        await server.unregister(url)
    }

    @Test(.timeLimit(.minutes(1)))
    func headPhaseLimitClosesTheOldestIdleConnectionBoundsDescriptorsAndServesRequests() async throws {
        let limit = RemoteCacheHTTPServer.headPhaseClientLimit
        #expect(limit == 32)
        let (server, deadlines) = makeServerWithManualHeadDeadlines()
        let activeGate = AsyncStream<Void>.makeStream()
        let activeRelease = AsyncStream<Void>.makeStream()
        let holdPlaybackClients = LockFlag()
        let url = try #require(await server.register(fileExtension: "mkv") { _, connection in
            if holdPlaybackClients.get() {
                activeGate.continuation.yield(())
                var wait = activeRelease.stream.makeAsyncIterator()
                _ = await wait.next()
            }
            _ = await RemoteCacheHTTPServer.send(RemoteCacheHTTPServer.head(status: 200, length: 0),
                                                 on: connection, final: true)
        })
        let port = try loopbackPort(for: url)
        let queue = DispatchQueue(label: "Flayer.Tests.RemoteCacheHeadLimit")
        var scheduled = deadlines.makeAsyncIterator()
        let serverCloses = AsyncStream<Int>.makeStream()
        var closedByServer = serverCloses.stream.makeAsyncIterator()

        func openIdle(_ index: Int) async throws -> (NWConnection, AsyncStream<Void>) {
            let cancelled = AsyncStream<Void>.makeStream()
            let connection = try await RemoteCacheWiringTests.connectLoopbackClient(
                port: port, on: queue,
                onCancelled: {
                    cancelled.continuation.yield(())
                    cancelled.continuation.finish()
                }
            )
            do {
                _ = try #require(await scheduled.next())
            } catch {
                connection.cancel()
                throw error
            }
            connection.receive(minimumIncompleteLength: 1, maximumLength: 1024) { bytes, _, complete, error in
                if (complete || error != nil) && (bytes?.isEmpty ?? true) {
                    serverCloses.continuation.yield(index)
                }
            }
            return (connection, cancelled.stream)
        }

        func awaitServerClose(_ connection: NWConnection) async -> Bool {
            await withTaskCancellationHandler {
                await withCheckedContinuation { continuation in
                    connection.receive(minimumIncompleteLength: 1, maximumLength: 1024) { bytes, _, complete, error in
                        continuation.resume(returning: (complete || error != nil) && (bytes?.isEmpty ?? true))
                    }
                }
            } onCancel: {
                connection.cancel()
            }
        }

        var idle: [(connection: NWConnection, cancelled: AsyncStream<Void>)] = []
        defer {
            serverCloses.continuation.finish()
            idle.forEach { $0.connection.cancel() }
        }

        for index in 0..<limit {
            idle.append(try await openIdle(index))
        }
        #expect(server.headPhaseClientCount == limit)

        // Reaching limit + 1 closes the oldest head-phase socket (index 0), not the newcomer.
        idle.append(try await openIdle(limit))
        try #require(server.headPhaseClientCount == limit)
        try #require(await closedByServer.next() == 0,
                     "The oldest head-phase socket (0) must close rather than the newcomer (\(limit))")
        idle[0].connection.cancel()
        var c0 = idle[0].cancelled.makeAsyncIterator()
        _ = await c0.next()

        // Many more idle sockets never push open descriptors past the head-phase bound.
        let fdBaseline = try FileManager.default.contentsOfDirectory(atPath: "/dev/fd").count
        for index in 1..<(limit * 4) {
            idle.append(try await openIdle(limit + index))
            try #require(server.headPhaseClientCount == limit)
            try #require(await closedByServer.next() == index)
            idle[index].connection.cancel()
            var closed = idle[index].cancelled.makeAsyncIterator()
            _ = await closed.next()
        }
        let fdAfterFlood = try FileManager.default.contentsOfDirectory(atPath: "/dev/fd").count
        #expect(fdAfterFlood <= fdBaseline + limit + 16,
                "Open descriptors grew from \(fdBaseline) to \(fdAfterFlood) across \(idle.count) idle connections")

        // A real request evicts the oldest remaining head-phase socket, leaves the head phase on dispatch, and succeeds.
        let oldestRemaining = limit * 4
        let served = try await request(url)
        _ = try #require(await scheduled.next())
        #expect(served.status == 200)
        #expect(await closedByServer.next() == oldestRemaining)
        #expect(server.headPhaseClientCount == limit - 1)

        // Playback clients still keep their independent 64-slot cap.
        for entry in idle[oldestRemaining...] { entry.connection.cancel() }
        holdPlaybackClients.set(true)
        var playbackTasks: [Task<Response?, Never>] = []
        var activeReady = activeGate.stream.makeAsyncIterator()
        for _ in 0..<RemoteCacheHTTPServer.activeClientLimit {
            playbackTasks.append(Task { try? await request(url) })
            _ = try #require(await scheduled.next())
            _ = await activeReady.next()
        }
        let overCap = try await RemoteCacheWiringTests.connectLoopbackClient(port: port, on: queue)
        defer { overCap.cancel() }
        _ = try #require(await scheduled.next())
        let overCapHead = Data("GET \(url.path) HTTP/1.1\r\nHost: 127.0.0.1:\(port.rawValue)\r\nConnection: close\r\n\r\n".utf8)
        let sentOverCap = await RemoteCacheHTTPServer.send(overCapHead, on: overCap)
        try #require(sentOverCap)
        #expect(await awaitServerClose(overCap), "The 65th concurrent playback client must be closed at the 64 playback cap")
        for _ in 0..<RemoteCacheHTTPServer.activeClientLimit { activeRelease.continuation.yield(()) }
        activeRelease.continuation.finish()
        for task in playbackTasks {
            #expect(await task.value?.status == 200)
        }
        await server.unregister(url)
    }

    private final class LockFlag: @unchecked Sendable {
        private let lock = NSLock()
        private var value = false
        func get() -> Bool { lock.withLock { value } }
        func set(_ newValue: Bool) { lock.withLock { value = newValue } }
    }

    private struct ScheduledHeadDeadline: @unchecked Sendable {
        let queue: DispatchQueue
        let timeout: DispatchTimeInterval
        let work: DispatchWorkItem

        func fire() { queue.async(execute: work) }
    }

    private func makeServerWithManualHeadDeadlines() -> (RemoteCacheHTTPServer, AsyncStream<ScheduledHeadDeadline>) {
        let (deadlines, scheduled) = AsyncStream.makeStream(of: ScheduledHeadDeadline.self)
        let server = RemoteCacheHTTPServer(listenPort: SyntheticFixturePorts.nextIndependentProxy()) { queue, timeout, work in
            scheduled.yield(ScheduledHeadDeadline(queue: queue, timeout: timeout, work: work))
        }
        return (server, deadlines)
    }

    @Test func manifestsBypassByExtensionOrSuppliedType() async throws {
        let fixture = try Fixture()
        defer { fixture.close() }
        let base = try await fixture.upstream.start()
        let cache = fixture.makeCache()
        for path in ["playlist.M3U8", "manifest.mpd"] {
            let descriptor = RemoteCacheDescriptor(
                identity: fixture.identity, upstream: .init(url: base.appendingPathComponent(path)))
            #expect(await cache.localURL(for: descriptor) == nil)
        }
        let typed = RemoteCacheDescriptor(
            identity: fixture.identity, upstream: .init(url: base.appendingPathComponent("opaque")),
            contentType: "application/dash+xml")
        #expect(await cache.localURL(for: typed) == nil)
        let identified = RemoteCacheDescriptor(
            identity: fixture.identity, upstream: .init(url: base.appendingPathComponent("opaque")),
            isManifest: true)
        #expect(await cache.localURL(for: identified) == nil)
        #expect(fixture.upstream.requests.isEmpty)
    }

    @Test func prefetchPublishesCoverageAndClearPublishesItsRemoval() async throws {
        let fixture = try Fixture()
        defer { fixture.close() }
        let base = try await fixture.upstream.start()
        let cache = fixture.makeCache()
        let descriptor = fixture.descriptor(base: base)
        let local = try #require(await cache.localURL(for: descriptor))
        let updates = await cache.progress(for: descriptor.identity)
        var iterator = updates.makeAsyncIterator()
        let initial = try #require(await iterator.next())
        #expect(initial.bytesPresent == 0)
        #expect(initial.totalLength == Int64(Self.length))
        #expect(initial.fractionCached == 0)
        #expect(initial.bytesPerSecond == 0)

        #expect(await cache.prefetch(1030..<1200, for: descriptor.identity))
        let filled = try #require(await iterator.next())
        #expect(filled.bytesPresent == 1024)
        #expect(filled.fractionCached == 1024.0 / Double(Self.length))
        #expect(await cache.coveredRanges(for: descriptor.identity) == [1024..<2048])

        let response = try await request(local, range: "bytes=1030-1199")
        #expect(response.status == 206)
        #expect(response.body == fixture.bytes.subdata(in: 1030..<1200), "seed: \(Self.seed)")
        #expect(fixture.upstream.ranges == ["bytes=1024-2047"])

        await cache.clear()
        let cleared = try #require(await iterator.next())
        #expect(cleared.bytesPresent == 0)
        #expect(cleared.fractionCached == 0)
        #expect(await cache.coveredRanges(for: descriptor.identity).isEmpty)
        await cache.release(local)
    }

    private actor RefreshCalls {
        private(set) var count = 0
        func record() { count += 1 }
    }

    private enum Mode: Sendable, Equatable {
        case normal, ignoreRanges, truncatePastFirstBlock, changedValidator
    }

    private struct Fixture {
        let root: URL
        let payloadSeed: UInt64
        let bytes: Data
        let upstream: ScriptedUpstream

        var identity: RemoteCacheIdentity {
            .drive(id: "fixture", path: "/exercise.mkv", totalLength: Int64(length), validator: .etag(etag))
        }

        init(mode: Mode = .normal) throws {
            root = FileManager.default.temporaryDirectory
                .appendingPathComponent("RemoteCacheTests-\(UUID())", isDirectory: true)
            payloadSeed = mode == .changedValidator ? seed ^ 1 : seed
            var state = payloadSeed
            let bytes = Data((0..<length).map { _ in
                state = state &* 6364136223846793005 &+ 1442695040888963407
                return UInt8(truncatingIfNeeded: state >> 32)
            })
            self.bytes = bytes
            upstream = try ScriptedUpstream { request in
                // Clamp before the shared fixture's end + 1 conversion.
                let range = request.header("range").flatMap {
                    let bounded = $0.replacingOccurrences(of: String(Int.max), with: String(bytes.count))
                    return LoopbackHTTPServer.byteRange(bounded, length: bytes.count)
                }
                let whole = range == nil || mode == .ignoreRanges
                let span = whole ? 0..<bytes.count : (range ?? 0..<0)
                let status = whole ? "200 OK" : span.isEmpty ? "416 Range Not Satisfiable" : "206 Partial Content"
                var head = "HTTP/1.1 \(status)\r\nConnection: close\r\nContent-Type: \(contentType)\r\n"
                let validator = mode == .changedValidator ? "\"fixture-v2\"" : etag
                head += "ETag: \(validator)\r\nContent-Length: \(span.count)\r\n"
                if mode != .ignoreRanges { head += "Accept-Ranges: bytes\r\n" }
                if !whole {
                    let contentRange = span.isEmpty ? "*/\(bytes.count)" : "\(span.lowerBound)-\(span.upperBound - 1)/\(bytes.count)"
                    head += "Content-Range: bytes \(contentRange)\r\n"
                }
                var wire = Data((head + "\r\n").utf8)
                if request.method != "HEAD" {
                    let end = mode == .truncatePastFirstBlock ? min(span.upperBound, max(span.lowerBound, 1500)) : span.upperBound
                    wire.append(bytes.subdata(in: span.lowerBound..<end))
                }
                return wire
            }
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        }

        func makeCache(capacity: Int64 = 16 * 1024, freeSpace: Int64 = 64 * 1024) -> RemoteMediaCache {
            RemoteMediaCache(root: root, capacity: capacity, blockSize: Int64(blockSize), minimumFreeSpace: 1024,
                             now: { Date(timeIntervalSince1970: 100) }, freeSpace: { _ in freeSpace }, clock: { 0 })
        }

        func descriptor(base: URL, options: RemoteCacheOptions = .init()) -> RemoteCacheDescriptor {
            RemoteCacheDescriptor(identity: identity, upstream: .init(url: base.appendingPathComponent("exercise.mkv")),
                                  options: options)
        }

        private static func isMissingFileError(_ error: Error) -> Bool {
            if let cocoa = error as? CocoaError, cocoa.code == .fileReadNoSuchFile { return true }
            if let posix = error as? POSIXError, posix.code == .ENOENT { return true }
            let ns = error as NSError
            if ns.domain == NSCocoaErrorDomain && ns.code == NSFileReadNoSuchFileError { return true }
            if ns.domain == NSPOSIXErrorDomain && ns.code == Int(ENOENT) { return true }
            if let underlying = ns.userInfo[NSUnderlyingErrorKey] as? Error {
                return isMissingFileError(underlying)
            }
            return false
        }

        func cacheFiles() throws -> [URL] {
            let files = try #require(FileManager.default.enumerator(at: root, includingPropertiesForKeys: [.isRegularFileKey]))
            return try files.compactMap { candidate -> URL? in
                guard let url = candidate as? URL else { return nil }
                do {
                    guard try url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true else { return nil }
                    return url
                } catch where Self.isMissingFileError(error) {
                    return nil
                }
            }
        }

        func settledCacheFiles(timeout: Duration = .seconds(30)) async throws -> [URL] {
            let clock = ContinuousClock()
            let deadline = clock.now + timeout
            var entries = try cacheFiles()
            while entries.contains(where: { $0.lastPathComponent.hasPrefix("index.pending") }) {
                let now = clock.now
                if Task.isCancelled || now >= deadline { break }
                try? await clock.sleep(for: min(.milliseconds(10), deadline - now))
                entries = try cacheFiles()
            }
            return entries
        }

        func close() {
            upstream.stop()
            try? FileManager.default.removeItem(at: root)
        }
    }

    private struct Response {
        let status: Int
        let headers: [String: String]
        let body: Data
    }

    private func loopbackPort(for url: URL) throws -> NWEndpoint.Port {
        try #require(url.port.flatMap { UInt16(exactly: $0) }.flatMap { NWEndpoint.Port(rawValue: $0) })
    }

    private static let clientQueue = DispatchQueue(label: "Flayer.Tests.RemoteCacheClient")

    /// A raw client records short bodies and disconnects without URLSession retrying them.
    private func request(_ url: URL, method: String = "GET", range: String? = nil,
                         target: String? = nil, host: String? = nil,
                         onBody: (@Sendable (Int) -> Void)? = nil) async throws -> Response {
        let port = try loopbackPort(for: url)
        let connection = try await RemoteCacheWiringTests.connectLoopbackClient(port: port, on: Self.clientQueue)
        defer { connection.cancel() }

        var head = "\(method) \(target ?? url.path) HTTP/1.1\r\nHost: \(host ?? "127.0.0.1:\(port.rawValue)")\r\nConnection: close\r\n"
        if let range { head += "Range: \(range)\r\n" }
        let requestBytes = Data((head + "\r\n").utf8)
        try await RemoteCacheWiringTests.sendBytes(requestBytes, on: connection)

        var wire = Data()
        while true {
            let (data, finished) = try await RemoteCacheWiringTests.receiveChunk(on: connection)
            if let data { wire.append(data) }
            if let onBody, let head = wire.range(of: Data("\r\n\r\n".utf8)) { onBody(wire.count - head.upperBound) }
            if finished { break }
        }

        let boundary = try #require(wire.range(of: Data("\r\n\r\n".utf8)))
        let lines = String(decoding: wire.prefix(upTo: boundary.lowerBound), as: UTF8.self).components(separatedBy: "\r\n")
        let status = try #require(lines.first?.split(separator: " ").dropFirst().first.flatMap { Int($0) })
        let headers = lines.dropFirst().reduce(into: [String: String]()) { values, line in
            guard let colon = line.firstIndex(of: ":") else { return }
            values[line[..<colon].lowercased()] = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
        }
        return Response(status: status, headers: headers, body: wire.subdata(in: boundary.upperBound..<wire.endIndex))
    }
}

private final class ScriptedUpstream: @unchecked Sendable {
    typealias Request = LoopbackHTTPServer.Request

    private var listener: NWListener?
    private var stopped = false
    private let queue = DispatchQueue(label: "Flayer.Tests.RemoteCacheUpstream")
    private let lock = NSLock()
    private let reply: @Sendable (Request) -> Data
    private var recorded: [Request] = []
    private var connections: [ObjectIdentifier: NWConnection] = [:]
    private var holdsResponses = false
    private var heldConnections: [NWConnection] = []

    init(reply: @escaping @Sendable (Request) -> Data) throws {
        self.reply = reply
    }

    /// Answers requests without ending the connection until `releaseHeldResponses()`; later connections close at once.
    func holdResponsesOpen() { lock.withLock { holdsResponses = true } }

    func releaseHeldResponses() {
        let held = lock.withLock { () -> [NWConnection] in
            holdsResponses = false
            defer { heldConnections.removeAll() }
            return heldConnections
        }
        held.forEach(Self.endStream)
    }

    private static func endStream(_ connection: NWConnection) {
        connection.send(content: nil, contentContext: .finalMessage, isComplete: true, completion: .contentProcessed { _ in })
    }

    var requests: [Request] { lock.withLock { recorded } }
    var ranges: [String?] { requests.map { $0.header("range") } }

    func start() async throws -> URL {
        let (created, port) = try await RemoteCacheWiringTests.startNonEphemeralListener(on: queue) { [weak self] connection in
            guard let self else { connection.cancel(); return }
            let key = ObjectIdentifier(connection)
            let isStopped = self.lock.withLock { () -> Bool in
                if self.stopped { return true }
                self.connections[key] = connection
                return false
            }
            if isStopped { connection.cancel(); return }
            connection.stateUpdateHandler = { [weak self] state in
                if case .cancelled = state { _ = self?.lock.withLock { self?.connections.removeValue(forKey: key) } }
                else if case .failed = state { _ = self?.lock.withLock { self?.connections.removeValue(forKey: key) } }
            }
            connection.start(queue: self.queue)
            self.receive(connection, pending: Data())
        }
        let shouldCancel = lock.withLock { () -> Bool in
            if stopped { return true }
            listener = created
            return false
        }
        if shouldCancel {
            created.cancel()
            throw FixtureError.listenerUnavailable
        }
        return try #require(URL(string: "http://127.0.0.1:\(port)"))
    }

    func stop() {
        let (active, open) = lock.withLock { () -> (NWListener?, [NWConnection]) in
            stopped = true
            let active = listener
            listener = nil
            let open = Array(connections.values)
            connections.removeAll()
            return (active, open)
        }
        active?.cancel()
        open.forEach { $0.cancel() }
    }

    deinit { stop() }

    private func receive(_ connection: NWConnection, pending: Data) {
        let limit = 16 * 1024
        connection.receive(minimumIncompleteLength: 1, maximumLength: limit - pending.count) { [weak self] chunk, _, end, error in
            guard let self, error == nil else { connection.cancel(); return }
            let data = pending + (chunk ?? Data())
            if let request = LoopbackHTTPServer.parse(data) {
                let hold = self.lock.withLock { () -> Bool in
                    self.recorded.append(request)
                    return self.holdsResponses
                }
                if hold {
                    connection.send(content: self.reply(request), contentContext: .defaultMessage, isComplete: false,
                                    completion: .contentProcessed { _ in
                        connection.receive(minimumIncompleteLength: 1, maximumLength: 1) { _, _, _, _ in
                            connection.cancel()
                        }
                        let released = self.lock.withLock { () -> Bool in
                            if self.holdsResponses { self.heldConnections.append(connection); return false }
                            return true
                        }
                        if released { Self.endStream(connection) }
                    })
                    return
                }
                connection.send(content: self.reply(request), contentContext: .finalMessage, isComplete: true,
                                completion: .contentProcessed { _ in
                    connection.receive(minimumIncompleteLength: 1, maximumLength: 1) { _, _, _, _ in
                        connection.cancel()
                    }
                })
            } else if !end, data.count < limit {
                self.receive(connection, pending: data)
            } else {
                connection.cancel()
            }
        }
    }

    private enum FixtureError: Error { case listenerUnavailable }
}
