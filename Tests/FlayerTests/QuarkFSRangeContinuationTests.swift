import Foundation
import Testing
@testable import Flayer

@Suite("QuarkFS: validated byte-range continuation", .timeLimit(.minutes(1)))
struct QuarkFSRangeContinuationTests {
    private static let payload = Data((0..<24).map(UInt8.init))
    private static let tag = "\"sample-a\""

    private actor Body {
        var bytes: Data?
        init(_ value: Data) { bytes = value }
        func next() -> Data? { defer { bytes = nil }; return bytes }
    }

    private actor Wire {
        var ranges: [String] = []
        var delays: [Duration] = []
        var errorBodyReads = 0
        let statuses: [Int]
        let firstTag: String?
        let lastTag: String?
        let retryAfter: String?
        let delivered: AsyncStream<Void>
        let base: Int64
        let split: Int
        let prematureEOF: Bool
        init(_ statuses: [Int], firstTag: String?, lastTag: String?, retryAfter: String?,
             delivered: AsyncStream<Void>, base: Int64, split: Int, prematureEOF: Bool) {
            self.statuses = statuses; self.firstTag = firstTag; self.lastTag = lastTag
            self.retryAfter = retryAfter; self.delivered = delivered
            self.base = base; self.split = split; self.prematureEOF = prematureEOF
        }

        func serve(_ request: URLRequest) async throws -> RemoteCacheHTTPExchange {
            let url = try #require(request.url)
            let index = ranges.count
            ranges.append(request.value(forHTTPHeaderField: "Range") ?? "-")
            // A 503 after successful *downstream delivery*, not the separate WebDAV open probe.
            if index == 1 {
                var wait = delivered.makeAsyncIterator()
                _ = await wait.next()
                try Task.checkCancellation()
            }
            let status = index < statuses.count ? statuses[index] : 400
            let part = index == 0 ? 0..<split : split..<24
            var fields: [String: String] = [:]
            if status == 206 {
                let end = index == 0 && prematureEOF ? 24 : part.upperBound
                fields["Content-Range"] = "bytes \(base + Int64(part.lowerBound))-\(base + Int64(end) - 1)/\(base + 24)"
                fields["Content-Length"] = String(end - part.lowerBound)
                fields["ETag"] = index == 0 ? firstTag : lastTag
            } else {
                if status == 302 { fields["Location"] = "/other" }
                fields["Retry-After"] = retryAfter
                fields["Content-Length"] = "3"
            }
            let http = try #require(HTTPURLResponse(url: url, statusCode: status, httpVersion: nil, headerFields: fields))
            let actual = index > 0 && lastTag != firstTag ? Data(repeating: 0xaa, count: part.count) : payload.subdata(in: part)
            let body = Body(status == 206 ? actual : Data("err".utf8))
            return RemoteCacheHTTPExchange(response: http, next: {
                if status != 206 { await self.noteErrorRead() }
                return await body.next()
            }, cancel: {})
        }

        func noteErrorRead() { errorBodyReads += 1 }
        func noteDelay(_ duration: Duration) { delays.append(duration) }
    }

    private struct Outcome {
        var data: Data
        var error: RemoteCacheFetchError?
        var ranges: [String]
        var delays: [Duration]
        var errorBodyReads: Int
        var cached: Data?
    }

    private func play(_ codes: [Int], trusted: Bool = true, firstTag: String? = tag, lastTag: String? = tag,
                      retryAfter: String? = nil, priority: RemoteCachePriority = .player,
                      retryDelays: [Duration] = RemoteRangeFetcher.defaultRetryDelays,
                      cancelOnBackoff: Bool = false, separateRuns: Bool = false,
                      base: Int64 = 0, split: Int = 8, prematureEOF: Bool = false, persistent: Bool = false) async throws -> Outcome {
        // Injected transport only. Never creates a listener, resolves a host or opens a socket.
        let url = try #require(URL(string: "http://127.0.0.1:18020/fixture.mkv"))
        let gate = AsyncStream.makeStream(of: Void.self)
        let backoff = AsyncStream.makeStream(of: Void.self)
        let release = AsyncStream.makeStream(of: Void.self)
        defer { gate.continuation.finish(); backoff.continuation.finish(); release.continuation.finish() }
        let wire = Wire(codes, firstTag: firstTag, lastTag: lastTag, retryAfter: retryAfter,
                        delivered: gate.stream, base: base, split: split, prematureEOF: prematureEOF)
        let identity = RemoteCacheIdentity.drive(id: "quarkfs", path: url.absoluteString, totalLength: base + 24,
                                                  validator: .declared("etag:listing"))
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("flayer-continuity-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let store = RemoteByteStore(root: root, blockSize: 8, minimumFreeSpace: 0)
        let transport = RemoteCacheHTTPTransport { try await wire.serve($0) }
        let authorizer = RemoteCacheUpstream.Authorizer(quarkFSReadScope: { trusted && $0 == url }) { _ in "Basic Zml4dHVyZQ==" }
        let source = RemoteCacheUpstream(url: url, authorize: authorizer)
        let fetcher = RemoteRangeFetcher(identity: identity, store: store, transport: transport, graceDuration: .zero,
                                         retryDelays: retryDelays, sleep: { delay in
            await wire.noteDelay(delay)
            if cancelOnBackoff {
                backoff.continuation.yield(())
                var wait = release.stream.makeAsyncIterator()
                _ = await wait.next()
                try Task.checkCancellation()
            }
        })
        var bytes = Data()
        var failure: RemoteCacheFetchError?
        let registration = UUID()
        let spans: [Range<Int64>] = separateRuns ? [0..<8, 8..<24] : [base..<(base + 24)]
        for span in spans {
            let reader = await fetcher.beginReader(upstream: source, priority: priority, persistent: persistent,
                                                    acknowledgeDelivery: true, registrationID: registration)
            let stop = Task {
                guard cancelOnBackoff else { return }
                var entered = backoff.stream.makeAsyncIterator()
                if await entered.next() != nil {
                    // End the real reader while its pump is parked in backoff.
                    await fetcher.endReader(reader)
                    await fetcher.unregister(registration)
                }
                release.continuation.finish()
            }
            do {
                _ = try await fetcher.open(reader, method: "GET", rangeHeader: "bytes=\(span.lowerBound)-\(span.upperBound - 1)", range: span)
                while let part = try await fetcher.read(reader) {
                    bytes.append(part)
                    await fetcher.didHandOff(reader, count: part.count)
                    if bytes.count == split { gate.continuation.yield(()) }
                }
            } catch let error as RemoteCacheFetchError {
                failure = error
            } catch is CancellationError {
                if !cancelOnBackoff { Issue.record("Unexpected cancellation") }
            }
            backoff.continuation.finish()
            await stop.value
            await fetcher.endReader(reader)
        }
        await fetcher.unregister(registration)
        let cached = persistent ? await store.read(0..<24, for: identity) : nil
        return await Outcome(data: bytes, error: failure, ranges: wire.ranges, delays: wire.delays,
                             errorBodyReads: wire.errorBodyReads, cached: cached)
    }

    @Test func temporaryFailureAfterDeliveryUsesTheExactMissingOffset() async throws {
        let result = try await play([206, 503, 206])
        #expect(result.data == Self.payload)
        #expect(result.error == nil)
        #expect(result.ranges == ["bytes=0-", "bytes=8-", "bytes=8-"])
        #expect(result.delays == [.milliseconds(500)])
        #expect(result.errorBodyReads == 0)
    }

    @Test func resumedTransferSharesItsFailureBudgetEvenAboveFourGiB() async throws {
        // Synthetic offsets only: 11 bytes delivered, early EOF, then one 503, then 13 bytes.
        let result = try await play([206, 503, 206], base: 1 << 32, split: 11, prematureEOF: true)
        #expect(result.ranges == ["bytes=4294967296-", "bytes=4294967307-", "bytes=4294967307-"])
        #expect(result.error == nil)
        #expect(result.data == Self.payload)
        #expect(result.delays == [.milliseconds(500), .seconds(2)])
        #expect(result.errorBodyReads == 0)
    }

    @Test func committedCacheContainsOnlyVerifiedBytes() async throws {
        let good = try await play([206, 503, 206], split: 11, persistent: true)
        #expect(good.data == Self.payload && good.cached == Self.payload)
        let changed = try await play([206, 503, 206], lastTag: "\"changed\"", persistent: true)
        #expect(changed.error == .changed && changed.data == Self.payload.prefix(8))
        #expect(changed.cached?.isEmpty == true)
    }

    @Test func resumesOnlyTheSameVerifiedRepresentation() async throws {
        for tag in ["\"sample-b\"", "W/\"sample-a\"", nil] {
            let result = try await play([206, 503, 206], lastTag: tag)
            #expect(result.data == Self.payload.prefix(8))
            #expect(result.error == .changed)
            #expect(result.ranges.count == 3 && result.errorBodyReads == 0)
        }
        let wrongStatus = try await play([206, 503, 200])
        #expect(wrongStatus.error == .changed && wrongStatus.data == Self.payload.prefix(8))
        let seek = try await play([206, 206], lastTag: "\"sample-b\"", separateRuns: true)
        #expect(seek.data == Self.payload.prefix(8))
        #expect(seek.error == .changed)
        let normal = try await play([206, 206], separateRuns: true)
        #expect(normal.data == Self.payload)
    }

    @Test func noRetriesForRefusalUnverifiedScopeMissingTagBackgroundOrServerDelay() async throws {
        for result in [
            try await play([206, 403, 206]), try await play([206, 429, 206]),
            try await play([206, 503, 206], trusted: false), try await play([206, 503, 206], firstTag: nil),
            try await play([206, 503, 206], firstTag: "W/\"weak\""), try await play([206, 503, 206], retryAfter: "60"),
            try await play([206, 503, 206], firstTag: "unquoted"), try await play([206, 503, 206], firstTag: "*"),
            try await play([206, 503, 206], priority: .background), try await play([206, 503, 206], retryDelays: [])
        ] {
            #expect(result.ranges.count == 2 && result.delays.isEmpty)
            #expect(result.data == Self.payload.prefix(8))
            #expect(result.errorBodyReads == 0)
        }
        let redirected = try await play([206, 302, 503, 206])
        #expect(redirected.ranges.count == 3 && redirected.delays.isEmpty)
        #expect(redirected.data == Self.payload.prefix(8))
        let refused = try await play([206, 503, 403, 206])
        #expect(refused.error == .quarkFSReadRefused && refused.ranges.count == 3)
        #expect(refused.data == Self.payload.prefix(8))
    }

    @Test func retryLimitAndCancellationDoNotRestartTheStream() async throws {
        let exhausted = try await play([206, 503, 503, 503, 206])
        #expect(exhausted.ranges == ["bytes=0-", "bytes=8-", "bytes=8-", "bytes=8-"])
        #expect(exhausted.delays == [.milliseconds(500), .seconds(2)])
        #expect(exhausted.data == Self.payload.prefix(8))
        let stopped = try await play([206, 503, 206], cancelOnBackoff: true)
        #expect(stopped.ranges.count == 2 && stopped.delays == [.milliseconds(500)])
        #expect(stopped.data == Self.payload.prefix(8))
    }
}
