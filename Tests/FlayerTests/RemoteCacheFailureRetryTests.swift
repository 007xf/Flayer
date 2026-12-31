import CoreGraphics
import Foundation
import Network
import os
import Testing
@testable import Flayer

@Suite("Remote cache failure retries, timeouts, and M7 routing", .serialized, .timeLimit(.minutes(2)))
struct RemoteCacheFailureRetryTests {
    private static let kib = 1024
    private static let mib = 1024 * 1024

    // MARK: - Item 6 / M7: Mid-run retry with 0.5 s / 2 s back-off and valid cached blocks

    @Test func midRunNetworkDropAndTimeoutRetryFromExactPositionWithValidCachedBlocks() async throws {
        let blockSize = 64 * Self.kib
        let total = 3 * blockSize
        let payload = RemoteCacheWiringTests.payload(0xF101, count: total)
        let url = try #require(URL(string: "https://media.invalid/retry-mid.mkv"))
        let identity = RemoteCacheIdentity.directURL(url, totalLength: Int64(total), validator: .etag("\"retry-v1\""))

        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("FlayerRetryMid-\(UUID())", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = RemoteByteStore(root: root, capacity: 1 << 20, blockSize: Int64(blockSize),
                                    minimumFreeSpace: 0, now: { Date(timeIntervalSinceReferenceDate: 0) },
                                    freeSpace: { _ in 1 << 30 })

        let log = OSAllocatedUnfairLock(initialState: (ranges: [String](), delays: [Duration]()))
        let attemptCounter = OSAllocatedUnfairLock(initialState: 0)
        let dropPoint = blockSize + 16 * Self.kib // 1 full block + 16 KiB into block 1

        let fetcher = RemoteRangeFetcher(
            identity: identity, store: store, clock: { 10.0 },
            transport: RemoteCacheHTTPTransport { request in
                let rangeHeader = request.value(forHTTPHeaderField: "Range") ?? ""
                let attempt = attemptCounter.withLock { $0 += 1; return $0 }
                log.withLock { $0.ranges.append(rangeHeader) }
                if attempt == 2 {
                    throw RemoteCacheFetchError.timedOut
                }
                let start = attempt == 1 ? 0 : dropPoint
                let target = try #require(request.url)
                let response = try #require(HTTPURLResponse(url: target, statusCode: 206, httpVersion: nil, headerFields: [
                    "Content-Range": "bytes \(start)-\(total - 1)/\(total)",
                    "Content-Length": "\(total - start)",
                    "Accept-Ranges": "bytes",
                    "ETag": "\"retry-v1\"",
                    "Content-Type": "video/x-matroska",
                ]))
                let step = OSAllocatedUnfairLock(initialState: 0)
                return RemoteCacheHTTPExchange(
                    response: response,
                    next: {
                        let call = step.withLock { $0 += 1; return $0 }
                        if attempt == 1 {
                            if call == 1 { return payload.subdata(in: 0..<dropPoint) }
                            throw RemoteCacheFetchError.upstream
                        }
                        return call == 1 ? payload.subdata(in: start..<total) : nil
                    },
                    cancel: {}
                )
            },
            sleep: { delay in log.withLock { $0.delays.append(delay) } }
        )

        let reader = await fetcher.beginReader(upstream: RemoteCacheUpstream(url: url), priority: .player, persistent: true)
        _ = try await fetcher.open(reader, method: "GET", rangeHeader: "bytes=0-", range: 0..<Int64(total))
        var received = Data()
        while let chunk = try await fetcher.read(reader) { received.append(chunk) }
        await fetcher.endReader(reader)

        #expect(received == payload)
        let snapshot = log.withLock { $0 }
        #expect(snapshot.ranges == ["bytes=0-", "bytes=\(dropPoint)-", "bytes=\(dropPoint)-"])
        #expect(snapshot.delays == [.milliseconds(500), .seconds(2)])
        #expect(await store.coveredRanges(for: identity) == [0..<Int64(total)])
        // failures:F5: read the stored blocks back from disk and verify exact bytes match the source pattern.
        let stored = await store.read(0..<Int64(total), for: identity)
        #expect(stored == payload, "Stored blocks on disk after mid-run retries must match source payload byte-for-byte")
        #expect(await fetcher.didFailUpstreamNetwork() == nil)
    }

    // MARK: - M7: Premature EOF after >= 1 byte retries; 0-byte EOF never retries and sets didEndBodyEarly

    @Test func prematureEOFAfterBytesRetriesWhileZeroByteEOFNeverRetries() async throws {
        let blockSize = 32 * Self.kib
        let total = 2 * blockSize
        let payload = RemoteCacheWiringTests.payload(0xF202, count: total)
        let url = try #require(URL(string: "https://media.invalid/eof-retry.mkv"))

        // 1. Premature clean EOF after 4 KiB of body bytes -> retries from 4 KiB and succeeds byte-exact.
        do {
            let root = FileManager.default.temporaryDirectory
                .appendingPathComponent("FlayerEOFRetry-\(UUID())", isDirectory: true)
            defer { try? FileManager.default.removeItem(at: root) }
            let store = RemoteByteStore(root: root, capacity: 1 << 20, blockSize: Int64(blockSize),
                                        minimumFreeSpace: 0, now: { Date(timeIntervalSinceReferenceDate: 0) },
                                        freeSpace: { _ in 1 << 30 })
            let identity = RemoteCacheIdentity.directURL(url, totalLength: Int64(total), validator: .etag("\"eof-1\""))
            let state = OSAllocatedUnfairLock(initialState: (ranges: [String](), delays: [Duration]()))
            let fetcher = RemoteRangeFetcher(
                identity: identity, store: store, clock: { 0 },
                transport: RemoteCacheHTTPTransport { request in
                    let rangeHeader = request.value(forHTTPHeaderField: "Range") ?? ""
                    let attempt = state.withLock { $0.ranges.append(rangeHeader); return $0.ranges.count }
                    let start = attempt == 1 ? 0 : 4096
                    let target = try #require(request.url)
                    let response = try #require(HTTPURLResponse(url: target, statusCode: 206, httpVersion: nil, headerFields: [
                        "Content-Range": "bytes \(start)-\(total - 1)/\(total)",
                        "Content-Length": "\(total - start)",
                        "Accept-Ranges": "bytes",
                        "ETag": "\"eof-1\"",
                    ]))
                    let step = OSAllocatedUnfairLock(initialState: 0)
                    return RemoteCacheHTTPExchange(
                        response: response,
                        next: {
                            let call = step.withLock { $0 += 1; return $0 }
                            if attempt == 1 {
                                return call == 1 ? payload.subdata(in: 0..<4096) : nil // clean premature EOF after 4 KiB
                            }
                            return call == 1 ? payload.subdata(in: 4096..<total) : nil
                        },
                        cancel: {}
                    )
                },
                sleep: { delay in state.withLock { $0.delays.append(delay) } }
            )
            let reader = await fetcher.beginReader(upstream: RemoteCacheUpstream(url: url), priority: .player, persistent: true)
            _ = try await fetcher.open(reader, method: "GET", rangeHeader: "bytes=0-", range: 0..<Int64(total))
            var received = Data()
            while let chunk = try await fetcher.read(reader) { received.append(chunk) }
            await fetcher.endReader(reader)

            #expect(received == payload)
            let snap = state.withLock { $0 }
            #expect(snap.ranges == ["bytes=0-", "bytes=4096-"])
            #expect(snap.delays == [.milliseconds(500)])
            #expect(await store.coveredRanges(for: identity) == [0..<Int64(total)])
        }

        // 2. Early end with ZERO body bytes (no-data case) -> NEVER retried, sets didEndBodyEarly, not upstreamNetworkFailure.
        do {
            let root = FileManager.default.temporaryDirectory
                .appendingPathComponent("FlayerZeroEOF-\(UUID())", isDirectory: true)
            defer { try? FileManager.default.removeItem(at: root) }
            let store = RemoteByteStore(root: root, capacity: 1 << 20, blockSize: Int64(blockSize),
                                        minimumFreeSpace: 0, now: { Date(timeIntervalSinceReferenceDate: 0) },
                                        freeSpace: { _ in 1 << 30 })
            let identity = RemoteCacheIdentity.directURL(url, totalLength: Int64(total), validator: .etag("\"eof-0\""))
            let attempts = OSAllocatedUnfairLock(initialState: 0)
            let sleeps = OSAllocatedUnfairLock(initialState: 0)
            let fetcher = RemoteRangeFetcher(
                identity: identity, store: store, clock: { 0 },
                transport: RemoteCacheHTTPTransport { request in
                    attempts.withLock { $0 += 1 }
                    let target = try #require(request.url)
                    let response = try #require(HTTPURLResponse(url: target, statusCode: 206, httpVersion: nil, headerFields: [
                        "Content-Range": "bytes 0-\(total - 1)/\(total)",
                        "Content-Length": "\(total)",
                        "Accept-Ranges": "bytes",
                        "ETag": "\"eof-0\"",
                    ]))
                    return RemoteCacheHTTPExchange(response: response, next: { nil }, cancel: {})
                },
                sleep: { _ in sleeps.withLock { $0 += 1 } }
            )
            let reader = await fetcher.beginReader(upstream: RemoteCacheUpstream(url: url), priority: .player, persistent: true)
            _ = try await fetcher.open(reader, method: "GET", rangeHeader: "bytes=0-", range: 0..<Int64(total))
            await #expect(throws: RemoteCacheFetchError.endedEarly) {
                _ = try await fetcher.read(reader)
            }
            await fetcher.endReader(reader)

            #expect(attempts.withLock { $0 } == 1, "Zero-byte early end must never be retried")
            #expect(sleeps.withLock { $0 } == 0)
            #expect(await fetcher.didEndBodyEarly() == true)
            #expect(await fetcher.didFailUpstreamNetwork() == nil)
        }
    }

    // MARK: - M7: Non-retryable errors, 50 s pre-header budget, and 200 OK fallback

    @Test func nonRetryableErrorsNeverRetryAndPreHeader50SecondBudgetCapsRetries() async throws {
        let blockSize = 16 * Self.kib
        let total = 2 * blockSize
        let payload = RemoteCacheWiringTests.payload(0xF303, count: total)
        let url = try #require(URL(string: "https://media.invalid/non-retry.mkv"))

        // 1. Pre-header timeout at t=65 s exceeds the 50 s budget -> 1 attempt, 0 retries, records .timedOut.
        do {
            let clock = StepTime([0.0, 65.0])
            let root = FileManager.default.temporaryDirectory
                .appendingPathComponent("FlayerBudget65-\(UUID())", isDirectory: true)
            defer { try? FileManager.default.removeItem(at: root) }
            let store = RemoteByteStore(root: root, capacity: 1 << 20, blockSize: Int64(blockSize),
                                        minimumFreeSpace: 0, now: { Date(timeIntervalSinceReferenceDate: 0) },
                                        freeSpace: { _ in 1 << 30 })
            let identity = RemoteCacheIdentity.directURL(url, totalLength: Int64(total), validator: .etag("\"b65\""))
            let attempts = OSAllocatedUnfairLock(initialState: 0)
            let sleeps = OSAllocatedUnfairLock(initialState: 0)
            let fetcher = RemoteRangeFetcher(
                identity: identity, store: store, clock: { clock.read() },
                transport: RemoteCacheHTTPTransport { _ in
                    attempts.withLock { $0 += 1 }
                    clock.advance(to: 65.0)
                    throw RemoteCacheFetchError.timedOut
                },
                sleep: { _ in sleeps.withLock { $0 += 1 } }
            )
            let reader = await fetcher.beginReader(upstream: RemoteCacheUpstream(url: url), priority: .player, persistent: false)
            await #expect(throws: RemoteCacheFetchError.timedOut) {
                _ = try await fetcher.open(reader, method: "GET", rangeHeader: "bytes=0-", range: 0..<Int64(total))
            }
            await fetcher.endReader(reader)
            #expect(attempts.withLock { $0 } == 1, "65 s pre-header timeout must not retry past the 50 s budget")
            #expect(sleeps.withLock { $0 } == 0)
            #expect(await fetcher.didFailUpstreamNetwork() == .timedOut)
        }

        // 2. Pre-header network error at t=10 s retries once (10 + 0.5 <= 50), then fails at t=49 s (49 + 2 > 50 -> stops).
        do {
            let clock = StepTime([0.0])
            let root = FileManager.default.temporaryDirectory
                .appendingPathComponent("FlayerBudget50-\(UUID())", isDirectory: true)
            defer { try? FileManager.default.removeItem(at: root) }
            let store = RemoteByteStore(root: root, capacity: 1 << 20, blockSize: Int64(blockSize),
                                        minimumFreeSpace: 0, now: { Date(timeIntervalSinceReferenceDate: 0) },
                                        freeSpace: { _ in 1 << 30 })
            let identity = RemoteCacheIdentity.directURL(url, totalLength: Int64(total), validator: .etag("\"b50\""))
            let attempts = OSAllocatedUnfairLock(initialState: 0)
            let delays = OSAllocatedUnfairLock(initialState: [Duration]())
            let fetcher = RemoteRangeFetcher(
                identity: identity, store: store, clock: { clock.read() },
                transport: RemoteCacheHTTPTransport { _ in
                    let n = attempts.withLock { $0 += 1; return $0 }
                    clock.advance(to: n == 1 ? 10.0 : 49.0)
                    throw RemoteCacheFetchError.upstream
                },
                sleep: { d in delays.withLock { $0.append(d) } }
            )
            let reader = await fetcher.beginReader(upstream: RemoteCacheUpstream(url: url), priority: .player, persistent: false)
            await #expect(throws: RemoteCacheFetchError.upstream) {
                _ = try await fetcher.open(reader, method: "GET", rangeHeader: "bytes=0-", range: 0..<Int64(total))
            }
            await fetcher.endReader(reader)
            #expect(attempts.withLock { $0 } == 2, "Attempt 1 retries at 10.5 s; attempt 2 at 49 s stops because 49+2 > 50")
            #expect(delays.withLock { $0 } == [.milliseconds(500)])
            #expect(await fetcher.didFailUpstreamNetwork() == .upstream)
        }

        // 3. Non-retryable errors: changed length, refused redirect, and 403 after refresh make 1 attempt (0 retries).
        for kind in ["changed", "redirectRefused", "403"] {
            let root = FileManager.default.temporaryDirectory
                .appendingPathComponent("FlayerNoRetry-\(kind)-\(UUID())", isDirectory: true)
            defer { try? FileManager.default.removeItem(at: root) }
            let store = RemoteByteStore(root: root, capacity: 1 << 20, blockSize: Int64(blockSize),
                                        minimumFreeSpace: 0, now: { Date(timeIntervalSinceReferenceDate: 0) },
                                        freeSpace: { _ in 1 << 30 })
            let identity = RemoteCacheIdentity.directURL(url, totalLength: Int64(total), validator: .etag("\"nr-\(kind)\""))
            let attempts = OSAllocatedUnfairLock(initialState: 0)
            let sleeps = OSAllocatedUnfairLock(initialState: 0)
            let fetcher = RemoteRangeFetcher(
                identity: identity, store: store, clock: { 0 },
                transport: RemoteCacheHTTPTransport { request in
                    attempts.withLock { $0 += 1 }
                    let target = try #require(request.url)
                    switch kind {
                    case "changed":
                        let response = try #require(HTTPURLResponse(url: target, statusCode: 206, httpVersion: nil, headerFields: [
                            "Content-Range": "bytes 0-\(total)/\(total + 1)",
                            "Content-Length": "\(total + 1)",
                            "ETag": "\"nr-\(kind)\"",
                        ]))
                        return RemoteCacheHTTPExchange(response: response, next: { nil }, cancel: {})
                    case "redirectRefused":
                        throw RemoteCacheFetchError.redirectRefused
                    default:
                        let response = try #require(HTTPURLResponse(url: target, statusCode: 403, httpVersion: nil, headerFields: [
                            "Content-Length": "0"
                        ]))
                        return RemoteCacheHTTPExchange(response: response, next: { nil }, cancel: {})
                    }
                },
                sleep: { _ in sleeps.withLock { $0 += 1 } }
            )
            let reader = await fetcher.beginReader(upstream: RemoteCacheUpstream(url: url), priority: .player, persistent: false)
            if kind == "403" {
                let response = try await fetcher.open(reader, method: "GET", rangeHeader: "bytes=0-", range: 0..<Int64(total))
                #expect(response.status == 403)
            } else {
                let expected: RemoteCacheFetchError = kind == "changed" ? .changed : .redirectRefused
                await #expect(throws: expected) {
                    _ = try await fetcher.open(reader, method: "GET", rangeHeader: "bytes=0-", range: 0..<Int64(total))
                }
            }
            await fetcher.endReader(reader)
            #expect(attempts.withLock { $0 } == 1, "\(kind) must not be retried")
            #expect(sleeps.withLock { $0 } == 0)
            #expect(await fetcher.didFailUpstreamNetwork() == nil)
        }

        // 4. Origin answering 200 OK to a range request still plays byte-exact through the uncached/staging fallback.
        do {
            let root = FileManager.default.temporaryDirectory
                .appendingPathComponent("Flayer200Fallback-\(UUID())", isDirectory: true)
            defer { try? FileManager.default.removeItem(at: root) }
            let store = RemoteByteStore(root: root, capacity: 1 << 20, blockSize: Int64(blockSize),
                                        minimumFreeSpace: 0, now: { Date(timeIntervalSinceReferenceDate: 0) },
                                        freeSpace: { _ in 1 << 30 })
            let identity = RemoteCacheIdentity.directURL(url, totalLength: Int64(total), validator: .etag("\"ok-200\""))
            let fetcher = RemoteRangeFetcher(
                identity: identity, store: store, clock: { 0 },
                transport: RemoteCacheHTTPTransport { request in
                    let target = try #require(request.url)
                    let response = try #require(HTTPURLResponse(url: target, statusCode: 200, httpVersion: nil, headerFields: [
                        "Content-Length": "\(total)",
                        "ETag": "\"ok-200\"",
                    ]))
                    let sent = OSAllocatedUnfairLock(initialState: false)
                    return RemoteCacheHTTPExchange(response: response, next: {
                        sent.withLock { if $0 { return nil }; $0 = true; return payload }
                    }, cancel: {})
                }
            )
            let reader = await fetcher.beginReader(upstream: RemoteCacheUpstream(url: url), priority: .player, persistent: false)
            let head = try await fetcher.open(reader, method: "GET", rangeHeader: "bytes=1024-8191", range: 1024..<8192)
            #expect(head.status == 206)
            var out = Data()
            while let chunk = try await fetcher.read(reader) { out.append(chunk) }
            await fetcher.endReader(reader)
            #expect(out == payload.subdata(in: 1024..<8192))
        }
    }

    // MARK: - M7: Authorizer re-checked at every block boundary

    @Test func authorizerIsRecheckedAtEveryBlockBoundaryAndCancelsImmediatelyWhenThrowing() async throws {
        let blockSize = 32 * Self.kib
        let total = 4 * blockSize
        let payload = RemoteCacheWiringTests.payload(0xF404, count: total)
        let url = try #require(URL(string: "https://media.invalid/auth-boundary.mkv"))
        let identity = RemoteCacheIdentity.directURL(url, totalLength: Int64(total), validator: .etag("\"auth-v1\""))

        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("FlayerAuthBoundary-\(UUID())", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = RemoteByteStore(root: root, capacity: 1 << 20, blockSize: Int64(blockSize),
                                    minimumFreeSpace: 0, now: { Date(timeIntervalSinceReferenceDate: 0) },
                                    freeSpace: { _ in 1 << 30 })

        enum AuthRevoked: Error { case signedOut }
        let authCalls = OSAllocatedUnfairLock(initialState: 0)
        let cancelled = OSAllocatedUnfairLock(initialState: false)
        let requests = OSAllocatedUnfairLock(initialState: 0)
        let chunksDelivered = OSAllocatedUnfairLock(initialState: 0)

        let upstream = RemoteCacheUpstream(url: url, headers: ["Authorization": "Bearer initial"]) { _ in
            let count = authCalls.withLock { $0 += 1; return $0 }
            // Call 1: open (block 0); Call 2: block 1 boundary; Call 3: block 2 boundary -> revoked!
            if count >= 3 { throw AuthRevoked.signedOut }
            return "Bearer valid-\(count)"
        }

        let fetcher = RemoteRangeFetcher(
            identity: identity, store: store, clock: { 0 },
            transport: RemoteCacheHTTPTransport { request in
                requests.withLock { $0 += 1 }
                let target = try #require(request.url)
                let response = try #require(HTTPURLResponse(url: target, statusCode: 206, httpVersion: nil, headerFields: [
                    "Content-Range": "bytes 0-\(total - 1)/\(total)",
                    "Content-Length": "\(total)",
                    "Accept-Ranges": "bytes",
                    "ETag": "\"auth-v1\"",
                ]))
                return RemoteCacheHTTPExchange(
                    response: response,
                    next: {
                        let blockIndex = chunksDelivered.withLock { let idx = $0; $0 += 1; return idx }
                        guard blockIndex < 4 else { return nil }
                        return payload.subdata(in: (blockIndex * blockSize)..<((blockIndex + 1) * blockSize))
                    },
                    cancel: { cancelled.withLock { $0 = true } }
                )
            }
        )

        let reader = await fetcher.beginReader(upstream: upstream, priority: .player, persistent: true)
        _ = try await fetcher.open(reader, method: "GET", rangeHeader: "bytes=0-", range: 0..<Int64(total))
        var delivered = Data()
        do {
            while let chunk = try await fetcher.read(reader) { delivered.append(chunk) }
            Issue.record("Expected unauthorized error when authorizer threw at block 2 boundary")
        } catch RemoteCacheFetchError.unauthorized {
            // Expected: cancelled immediately at block 2 boundary without retrying.
        }
        await fetcher.endReader(reader)

        #expect(authCalls.withLock { $0 } == 3, "Authorizer must be called at open (block 0), block 1, and block 2")
        #expect(requests.withLock { $0 } == 1, "Unauthorized failure must never be retried")
        #expect(cancelled.withLock { $0 } == true, "Upstream exchange must be cancelled at once")
        #expect(delivered == payload.subdata(in: 0..<(2 * blockSize)))
        #expect(chunksDelivered.withLock { $0 } == 2, "Must stop reading upstream before fetching block 2")
        #expect(await fetcher.didFailUpstreamNetwork() == nil)
    }

    // MARK: - M2: 65 s player / 30 s background idle timeout & quiet replacement after origin drop

    @Test func transportIdleTimeoutsAre65sPlayer30sBackgroundAndFireOnStallAndReplaceQuietlyOnDrop() async throws {
        // 1. Verify production timeout configuration values (M2).
        #expect(RemoteCacheHTTPTransport.playerIdleTimeout == 65)
        #expect(RemoteCacheHTTPTransport.backgroundIdleTimeout == 30)
        let sampleURL = try #require(URL(string: "https://media.invalid/sample.mkv"))
        let sampleReq = URLRequest(url: sampleURL)
        let playerConfig = RemoteCacheHTTPTransport.sessionConfiguration(
            for: sampleReq, proxy: nil, timeout: RemoteCacheHTTPTransport.idleTimeout(for: .player)
        )
        let bgConfig = RemoteCacheHTTPTransport.sessionConfiguration(
            for: sampleReq, proxy: nil, timeout: RemoteCacheHTTPTransport.idleTimeout(for: .background)
        )
        #expect(playerConfig.timeoutIntervalForRequest == 65)
        #expect(bgConfig.timeoutIntervalForRequest == 30)

        // 2. tests:S3 (#3): prove a live unsuspended RemoteCacheHTTPTransport.live(playerIdleTimeout: 0.25)
        //    actually throws .timedOut on BOTH a stalling header response AND a stalling body response
        //    with zero manual connection drops.
        do {
            let headerStall = RawStatusLoopbackServer { _ in .silent }
            defer { headerStall.stop() }
            let stallURL = (try await headerStall.start()).appendingPathComponent("stall-head.mkv")
            let live = RemoteCacheHTTPTransport.live(playerIdleTimeout: 0.25, backgroundIdleTimeout: 0.25)
            await #expect(throws: RemoteCacheFetchError.timedOut) {
                _ = try await live.open(RemoteCacheUpstream(url: stallURL), method: "GET", range: "bytes=0-", priority: .player)
            }
        }
        do {
            let prefix = Data(repeating: 0xAB, count: 4096)
            let bodyStall = RawStatusLoopbackServer { _ in
                .headersThenStall(
                    statusLine: "HTTP/1.1 206 Partial Content",
                    headers: [
                        ("Content-Range", "bytes 0-65535/65536"),
                        ("Content-Length", "65536"),
                        ("ETag", "\"stall-body\""),
                    ],
                    prefix: prefix
                )
            }
            defer { bodyStall.stop() }
            let stallURL = (try await bodyStall.start()).appendingPathComponent("stall-body.mkv")
            let live = RemoteCacheHTTPTransport.live(playerIdleTimeout: 0.25, backgroundIdleTimeout: 0.25)
            let exchange = try await live.open(RemoteCacheUpstream(url: stallURL), method: "GET", range: "bytes=0-", priority: .player)
            defer { exchange.cancel() }
            var receivedPrefix = Data()
            while receivedPrefix.count < prefix.count {
                let chunk = try #require(try await exchange.next())
                receivedPrefix.append(chunk)
            }
            #expect(receivedPrefix == prefix)
            await #expect(throws: RemoteCacheFetchError.timedOut) {
                _ = try await exchange.next()
            }
        }

        // 3. M2 quiet replacement when an origin drops an idle TCP connection while the run is
        //    suspended by pacing (e.g., nginx send_timeout / Apache Timeout): resume seamlessly
        //    with byte-exact output and no upstreamNetworkFailure.
        let total = 6 * Self.mib
        let payload = RemoteCacheWiringTests.payload(0xF505, count: total)
        let server = IdleDropLoopbackServer(payload: payload, etag: "\"m2-idle\"")
        defer { server.stop() }
        let base = try await server.start()
        let url = base.appendingPathComponent("suspended.mkv")

        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("FlayerM2OriginDrop-\(UUID())", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = RemoteByteStore(root: root, capacity: 0, blockSize: Int64(Self.mib),
                                    minimumFreeSpace: 0, now: { Date(timeIntervalSinceReferenceDate: 0) },
                                    freeSpace: { _ in 0 })
        let identity = RemoteCacheIdentity.drive(id: "m2-idle", path: "/suspended.mkv",
                                                 totalLength: Int64(total), validator: .etag("\"m2-idle\""))
        let paced = AsyncStream<Void>.makeStream()
        defer { paced.continuation.finish() }
        let fetcher = RemoteRangeFetcher(
            identity: identity, store: store,
            transport: .live(),
            onPacing: { [cont = paced.continuation] _, _ in cont.yield(()) },
            suspensionLimit: .seconds(20),
            pacingHighWater: 2 * Int64(Self.mib),
            pacingLowWater: Int64(Self.mib)
        )

        let reader = await fetcher.beginReader(upstream: RemoteCacheUpstream(url: url), priority: .player,
                                               persistent: false, acknowledgeDelivery: true)
        _ = try await fetcher.open(reader, method: "GET", rangeHeader: "bytes=0-", range: 0..<Int64(total))

        var collected = Data()
        while collected.count < 256 * Self.kib {
            let chunk = try #require(try await fetcher.read(reader))
            collected.append(chunk)
            await fetcher.didHandOff(reader, count: chunk.count)
        }
        var pacedIter = paced.stream.makeAsyncIterator()
        _ = await pacedIter.next()

        // Explicitly drop the suspended connection from the origin side while pacing holds the run paused.
        server.dropConnection(ofIndex: 0)
        _ = await server.waitForClose(ofIndex: 0, maxWait: .seconds(2))

        // Resume reading: the dropped suspended run must be replaced quietly and deliver the rest byte-exact.
        while let chunk = try await fetcher.read(reader) {
            collected.append(chunk)
            await fetcher.didHandOff(reader, count: chunk.count)
        }
        await fetcher.endReader(reader)

        #expect(collected == payload)
        let starts = server.requestStarts()
        #expect(starts.count >= 2, "Quiet replacement after origin drop on suspended run must open a continuation run")
        #expect(starts[0] == 0)
        #expect(starts[1] > 0)
        #expect(await fetcher.didFailUpstreamNetwork() == nil)
    }

    // MARK: - M7: No-data through cache & dead origin through cache (no direct fallback in startEngine)

    @Test func noDataThroughCacheMakesOneCacheRequestAndProducesDriveFileBodyFailureText() async throws {
        let emptyDelivery = RawStatusLoopbackServer { _ in
            .reply(
                statusLine: "HTTP/1.1 206 Partial Content",
                headers: [
                    ("Content-Type", "video/x-matroska"),
                    ("Content-Range", "bytes 0-65535/65536"),
                    ("Content-Length", "65536"),
                    ("ETag", "\"nodata-m7\""),
                    ("Accept-Ranges", "bytes"),
                    ("Connection", "close"),
                ],
                body: Data()
            )
        }
        defer { emptyDelivery.stop() }
        let deliveryURL = (try await emptyDelivery.start()).appendingPathComponent("cdn/NoData.mkv")

        // 1. Direct RemoteMediaCache check: 0-byte 206 makes exactly 1 upstream request and marks bodyEndedEarly.
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("FlayerNoDataM7-\(UUID())", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let cache = RemoteMediaCache(root: root, capacity: 1 << 20, blockSize: 64 * 1024,
                                     minimumFreeSpace: 0, now: { Date(timeIntervalSinceReferenceDate: 0) },
                                     freeSpace: { _ in 1 << 30 })
        let identity = RemoteCacheIdentity.drive(id: "nodata-m7", path: "/NoData.mkv",
                                                 totalLength: 65_536, validator: .etag("\"nodata-m7\""))
        let local = try #require(await cache.localURL(for: RemoteCacheDescriptor(
            identity: identity, upstream: RemoteCacheUpstream(url: deliveryURL), contentType: "video/x-matroska"
        )))
        do {
            _ = try await Self.fetchOnce(local)
            Issue.record("Expected connection loss when proxy closes empty 206 without inventing bytes")
        } catch let error as URLError {
            #expect(error.code == .networkConnectionLost)
        }
        #expect(emptyDelivery.requestCount() == 1, "No-data through cache must issue exactly 1 upstream request (no retries)")
        #expect(await cache.bodyEndedEarly(for: local) == true)
        #expect(await cache.upstreamNetworkFailure(for: local) == nil)
        await cache.release(local)

        // 2. Coordinator check: produces DriveFileBodyFailure's exact localized title and detail with zero direct engine retry.
        emptyDelivery.clearCount()
        let dav = RawStatusLoopbackServer { request in
            if request.method == "PROPFIND" {
                let xml = """
                <?xml version="1.0" encoding="utf-8"?>
                <D:multistatus xmlns:D="DAV:">
                  <D:response>
                    <D:href>\(request.path)</D:href>
                    <D:propstat>
                      <D:prop>
                        <D:getcontentlength>65536</D:getcontentlength>
                        <D:getetag>"nodata-m7"</D:getetag>
                      </D:prop>
                      <D:status>HTTP/1.1 200 OK</D:status>
                    </D:propstat>
                  </D:response>
                </D:multistatus>
                """
                return .reply(statusLine: "HTTP/1.1 207 Multi-Status",
                              headers: [("Content-Type", "application/xml; charset=utf-8")],
                              body: Data(xml.utf8))
            }
            return .reply(statusLine: "HTTP/1.1 302 Found",
                          headers: [("Location", deliveryURL.absoluteString), ("Content-Length", "0")],
                          body: Data())
        }
        defer { dav.stop() }
        let davOrigin = try await dav.start()
        let davURL = davOrigin.appendingPathComponent("Movies/NoData.mkv")
        let registry = RemoteDriveRegistry()
        registry.setProviders([
            WebDAVDriveProvider(id: "webdav:m7-nodata", displayName: "NoDataDrive",
                                baseURL: davOrigin, credentials: { nil })
        ], for: .webDAV)

        let coordCacheDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("FlayerCoordNoData-\(UUID())", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: coordCacheDir) }
        let coordCache = RemoteMediaCache(root: coordCacheDir, enabled: true)

        try await withCoordinator(cache: coordCache) { coordinator in
            coordinator.drives = registry
            var openAttempts = 0
            coordinator.scriptedEngineOpen = { _, media in
                openAttempts += 1
                var req = URLRequest(url: media.url)
                req.setValue("bytes=0-", forHTTPHeaderField: "Range")
                let (data, _) = try await Self.fetchOnce(req)
                if data.count < 4 {
                    throw FlayerError(category: .decoderFailure, message: "empty stream")
                }
            }
            do {
                try await coordinator.open(.init(source: .url(davURL), autoplay: false, enginePreference: .mpv))
                Issue.record("Expected DriveFileBodyFailure error")
            } catch let error as FlayerError {
                #expect(DriveFileBodyFailure.isBodyFailure(error))
                #expect(error.message == DriveFileBodyFailure.title)
                #expect(error.detail == DriveFileBodyFailure.detail(isQuarkFS: false))
            }
            #expect(openAttempts == 1, "No-data through cache must not fall back to the direct engine")
        }
    }

    @Test func deadOriginThroughCacheFailsWithoutDirectFallbackInStartEngine() async throws {
        // 1. Silent (hung) origin: cache transport times out at injected 0.35 s idle timeout (production: 65 s)
        //    with preHeaderRetryWindow 0.2 s (production: 50 s -> no retry after 65 s timeout);
        //    startEngine must NOT fall back to the direct route and must report a timeout error.
        let silentDelivery = RawStatusLoopbackServer { _ in .silent }
        defer { silentDelivery.stop() }
        let silentURL = (try await silentDelivery.start()).appendingPathComponent("cdn/Dead.mkv")

        let dav = RawStatusLoopbackServer { request in
            if request.method == "PROPFIND" {
                let xml = """
                <?xml version="1.0" encoding="utf-8"?>
                <D:multistatus xmlns:D="DAV:">
                  <D:response>
                    <D:href>\(request.path)</D:href>
                    <D:propstat>
                      <D:prop>
                        <D:getcontentlength>1048576</D:getcontentlength>
                        <D:getetag>"dead-v1"</D:getetag>
                      </D:prop>
                      <D:status>HTTP/1.1 200 OK</D:status>
                    </D:propstat>
                  </D:response>
                </D:multistatus>
                """
                return .reply(statusLine: "HTTP/1.1 207 Multi-Status",
                              headers: [("Content-Type", "application/xml; charset=utf-8")],
                              body: Data(xml.utf8))
            }
            return .reply(statusLine: "HTTP/1.1 302 Found",
                          headers: [("Location", silentURL.absoluteString), ("Content-Length", "0")],
                          body: Data())
        }
        defer { dav.stop() }
        let davOrigin = try await dav.start()
        let davURL = davOrigin.appendingPathComponent("Movies/Dead.mkv")
        let registry = RemoteDriveRegistry()
        registry.setProviders([
            WebDAVDriveProvider(id: "webdav:m7-dead", displayName: "DeadDrive",
                                baseURL: davOrigin, credentials: { nil })
        ], for: .webDAV)

        let cacheDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("FlayerCoordDead-\(UUID())", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: cacheDir) }
        let cache = RemoteMediaCache(
            root: cacheDir, enabled: true,
            transport: .live(playerIdleTimeout: 0.35, backgroundIdleTimeout: 0.35),
            preHeaderRetryWindow: 0.2
        )

        try await withCoordinator(cache: cache) { coordinator in
            coordinator.drives = registry
            coordinator.forceAutomaticAVFoundationForTesting = true
            var attempts: [(FlayerEngineKind, URL)] = []
            coordinator.scriptedEngineOpen = { engine, media in
                attempts.append((engine, media.url))
                let (_, response) = try await Self.fetchOnce(media.url)
                if (response as? HTTPURLResponse)?.statusCode != 200 {
                    throw FlayerError(category: .decoderFailure, message: "proxy returned 502")
                }
            }
            do {
                try await coordinator.open(.init(source: .url(davURL), autoplay: false))
                Issue.record("Expected timeout error on dead origin")
            } catch let error as FlayerError {
                #expect(error.category == .timeout, "Expected .timeout category, got \(error.category)")
                #expect(error.message == FL("连接服务器超时"))
            }
            #expect(attempts.count == 1, "Dead origin through cache must not retry mpv or fall back to direct route")
            #expect(RemoteCacheRouting.isCacheAddress(attempts[0].1))
            #expect(silentDelivery.requestCount() == 1, "Pre-header timeout past budget must issue 1 upstream attempt")
            await coordinator.waitForRemoteCacheReleases()
            #expect(await cache.registrationCount() == 0)
        }

        // 2. Immediate TCP connection failure (.upstream) on cache route: also skips direct fallback and reports .network.
        let closedServer = RawStatusLoopbackServer { _ in .silent }
        let closedOrigin = try await closedServer.start()
        closedServer.stop() // Port now refuses TCP connections immediately.
        let refusedURL = closedOrigin.appendingPathComponent("cdn/Refused.mkv")

        let dav2 = RawStatusLoopbackServer { request in
            if request.method == "PROPFIND" {
                let xml = """
                <?xml version="1.0" encoding="utf-8"?>
                <D:multistatus xmlns:D="DAV:">
                  <D:response>
                    <D:href>\(request.path)</D:href>
                    <D:propstat>
                      <D:prop>
                        <D:getcontentlength>1048576</D:getcontentlength>
                        <D:getetag>"refused-v1"</D:getetag>
                      </D:prop>
                      <D:status>HTTP/1.1 200 OK</D:status>
                    </D:propstat>
                  </D:response>
                </D:multistatus>
                """
                return .reply(statusLine: "HTTP/1.1 207 Multi-Status",
                              headers: [("Content-Type", "application/xml; charset=utf-8")],
                              body: Data(xml.utf8))
            }
            return .reply(statusLine: "HTTP/1.1 302 Found",
                          headers: [("Location", refusedURL.absoluteString), ("Content-Length", "0")],
                          body: Data())
        }
        defer { dav2.stop() }
        let dav2Origin = try await dav2.start()
        let dav2URL = dav2Origin.appendingPathComponent("Movies/Refused.mkv")
        let registry2 = RemoteDriveRegistry()
        registry2.setProviders([
            WebDAVDriveProvider(id: "webdav:m7-refused", displayName: "RefusedDrive",
                                baseURL: dav2Origin, credentials: { nil })
        ], for: .webDAV)

        let cacheDir2 = FileManager.default.temporaryDirectory
            .appendingPathComponent("FlayerCoordRefused-\(UUID())", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: cacheDir2) }
        let cache2 = RemoteMediaCache(root: cacheDir2, enabled: true, retryDelays: [])

        try await withCoordinator(cache: cache2) { coordinator in
            coordinator.drives = registry2
            var attempts: [URL] = []
            coordinator.scriptedEngineOpen = { _, media in
                attempts.append(media.url)
                let (_, response) = try await Self.fetchOnce(media.url)
                if (response as? HTTPURLResponse)?.statusCode != 200 {
                    throw FlayerError(category: .decoderFailure, message: "proxy returned 502")
                }
            }
            do {
                try await coordinator.open(.init(source: .url(dav2URL), autoplay: false, enginePreference: .mpv))
                Issue.record("Expected network error on refused origin")
            } catch let error as FlayerError {
                #expect(error.category == .network, "Expected .network category, got \(error.category)")
                #expect(error.message == FL("无法连接到服务器"))
            }
            #expect(attempts.count == 1, "Connection failure on cache route must not fall back to direct route")
            #expect(RemoteCacheRouting.isCacheAddress(attempts[0]))
        }
    }

    // MARK: - Fix Round 1 Items 5, 6, 7, 8, 12

    @Test func refreshFailureAndNonNetworkErrorsAreNotRetriedAndPreserveDirectFallback() async throws {
        // 1. Direct classifier matrix (core:F6 / failures:F3).
        #expect(RemoteCacheHTTPTransport.classifyTransportError(URLError(.timedOut)) == .timedOut)
        #expect(RemoteCacheHTTPTransport.classifyTransportError(URLError(.cannotConnectToHost)) == .upstream)
        #expect(RemoteCacheHTTPTransport.classifyTransportError(URLError(.networkConnectionLost)) == .upstream)
        #expect(RemoteCacheHTTPTransport.classifyTransportError(URLError(.cannotFindHost)) == .upstream)
        #expect(RemoteCacheHTTPTransport.classifyTransportError(URLError(.dnsLookupFailed)) == .upstream)
        #expect(RemoteCacheHTTPTransport.classifyTransportError(URLError(.notConnectedToInternet)) == .upstream)
        #expect(RemoteCacheHTTPTransport.classifyTransportError(URLError(.serverCertificateUntrusted)) == .nonNetwork)
        #expect(RemoteCacheHTTPTransport.classifyTransportError(URLError(.badURL)) == .nonNetwork)
        struct CustomDriveError: Error {}
        #expect(RemoteCacheHTTPTransport.classifyTransportError(CustomDriveError()) == .nonNetwork)

        let blockSize = 32 * Self.kib
        let total = 2 * blockSize
        let url = try #require(URL(string: "https://media.invalid/non-network.mkv"))

        // 2. Refresh throws after 403 -> .refreshFailed, 0 retries, didFailUpstreamNetwork() == nil.
        do {
            let root = FileManager.default.temporaryDirectory.appendingPathComponent("FlayerRefreshThrow-\(UUID())", isDirectory: true)
            defer { try? FileManager.default.removeItem(at: root) }
            let store = RemoteByteStore(root: root, capacity: 1 << 20, blockSize: Int64(blockSize),
                                        minimumFreeSpace: 0, now: { Date(timeIntervalSinceReferenceDate: 0) },
                                        freeSpace: { _ in 1 << 30 })
            let identity = RemoteCacheIdentity.drive(id: "f3-refresh", path: "/r.mkv",
                                                     totalLength: Int64(total), validator: .declared("etag:r1"))
            let getCalls = OSAllocatedUnfairLock(initialState: 0)
            let refreshCalls = OSAllocatedUnfairLock(initialState: 0)
            let sleeps = OSAllocatedUnfairLock(initialState: 0)
            let fetcher = RemoteRangeFetcher(
                identity: identity, store: store, clock: { 0 },
                transport: RemoteCacheHTTPTransport { request in
                    getCalls.withLock { $0 += 1 }
                    let target = try #require(request.url)
                    let resp = try #require(HTTPURLResponse(url: target, statusCode: 403, httpVersion: nil,
                                                            headerFields: ["Content-Length": "0"]))
                    return RemoteCacheHTTPExchange(response: resp, next: { nil }, cancel: {})
                },
                sleep: { _ in sleeps.withLock { $0 += 1 } }
            )
            let reader = await fetcher.beginReader(
                upstream: RemoteCacheUpstream(url: url),
                refresh: {
                    refreshCalls.withLock { $0 += 1 }
                    throw CustomDriveError()
                },
                priority: .player, persistent: false
            )
            await #expect(throws: RemoteCacheFetchError.refreshFailed) {
                _ = try await fetcher.open(reader, method: "GET", rangeHeader: "bytes=0-", range: 0..<Int64(total))
            }
            await fetcher.endReader(reader)
            #expect(getCalls.withLock { $0 } == 1, "Refresh failure must not be retried")
            #expect(refreshCalls.withLock { $0 } == 1)
            #expect(sleeps.withLock { $0 } == 0)
            #expect(await fetcher.didFailUpstreamNetwork() == nil)
        }

        // 3. TLS trust error (serverCertificateUntrusted), bad header, and unknown error -> .nonNetwork, 0 retries, nil network mark.
        for kind in ["tls", "badHeader", "unknown"] {
            let root = FileManager.default.temporaryDirectory.appendingPathComponent("FlayerNonNet-\(kind)-\(UUID())", isDirectory: true)
            defer { try? FileManager.default.removeItem(at: root) }
            let store = RemoteByteStore(root: root, capacity: 1 << 20, blockSize: Int64(blockSize),
                                        minimumFreeSpace: 0, now: { Date(timeIntervalSinceReferenceDate: 0) },
                                        freeSpace: { _ in 1 << 30 })
            let identity = RemoteCacheIdentity.directURL(url, totalLength: Int64(total), validator: .etag("\"nn-\(kind)\""))
            let calls = OSAllocatedUnfairLock(initialState: 0)
            let sleeps = OSAllocatedUnfairLock(initialState: 0)
            let fetcher = RemoteRangeFetcher(
                identity: identity, store: store, clock: { 0 },
                transport: RemoteCacheHTTPTransport { _ in
                    calls.withLock { $0 += 1 }
                    if kind == "tls" { throw URLError(.serverCertificateUntrusted) }
                    throw CustomDriveError()
                },
                sleep: { _ in sleeps.withLock { $0 += 1 } }
            )
            let headers = kind == "badHeader" ? ["X-Bad": "line\r\ninject"] : [:]
            let reader = await fetcher.beginReader(
                upstream: RemoteCacheUpstream(url: url, headers: headers),
                priority: .player, persistent: false
            )
            await #expect(throws: RemoteCacheFetchError.nonNetwork) {
                _ = try await fetcher.open(reader, method: "GET", rangeHeader: "bytes=0-", range: 0..<Int64(total))
            }
            await fetcher.endReader(reader)
            #expect(calls.withLock { $0 } == (kind == "badHeader" ? 0 : 1), "\(kind) must never be retried")
            #expect(sleeps.withLock { $0 } == 0)
            #expect(await fetcher.didFailUpstreamNetwork() == nil)
        }

        // 4. Coordinator end-to-end: when refresh throws (403 -> resolve fails) OR transport gets TLS trust error,
        //    startEngine STILL falls back to the direct route (does NOT suppress direct fallback).
        for scenario in ["refreshThrows", "tlsUntrusted"] {
            let expiredDelivery = RawStatusLoopbackServer { _ in
                .reply(statusLine: "HTTP/1.1 403 Forbidden", headers: [("Content-Length", "0"), ("Connection", "close")], body: Data())
            }
            defer { expiredDelivery.stop() }
            let deliveryURL = (try await expiredDelivery.start()).appendingPathComponent("cdn/Expired.mkv")

            let resolveAttempts = OSAllocatedUnfairLock(initialState: 0)
            let dav = RawStatusLoopbackServer { request in
                if request.method == "PROPFIND" {
                    let xml = """
                    <?xml version="1.0" encoding="utf-8"?>
                    <D:multistatus xmlns:D="DAV:">
                      <D:response>
                        <D:href>\(request.path)</D:href>
                        <D:propstat>
                          <D:prop>
                            <D:getcontentlength>65536</D:getcontentlength>
                            <D:getetag>"f3-\(scenario)"</D:getetag>
                          </D:prop>
                          <D:status>HTTP/1.1 200 OK</D:status>
                        </D:propstat>
                      </D:response>
                    </D:multistatus>
                    """
                    return .reply(statusLine: "HTTP/1.1 207 Multi-Status",
                                  headers: [("Content-Type", "application/xml; charset=utf-8")],
                                  body: Data(xml.utf8))
                }
                let n = resolveAttempts.withLock { $0 += 1; return $0 }
                if scenario == "refreshThrows" && n >= 2 {
                    // Refresh fails with 500 link-API error!
                    return .reply(statusLine: "HTTP/1.1 500 Internal Server Error",
                                  headers: [("Content-Length", "0"), ("Connection", "close")], body: Data())
                }
                return .reply(statusLine: "HTTP/1.1 302 Found",
                              headers: [("Location", deliveryURL.absoluteString), ("Content-Length", "0")],
                              body: Data())
            }
            defer { dav.stop() }
            let davOrigin = try await dav.start()
            let davURL = davOrigin.appendingPathComponent("Movies/Fallback-\(scenario).mkv")
            let registry = RemoteDriveRegistry()
            registry.setProviders([
                WebDAVDriveProvider(id: "webdav:f3-\(scenario)", displayName: "FallbackDrive",
                                    baseURL: davOrigin, credentials: { nil })
            ], for: .webDAV)

            let cacheDir = FileManager.default.temporaryDirectory
                .appendingPathComponent("FlayerCoordF3-\(scenario)-\(UUID())", isDirectory: true)
            defer { try? FileManager.default.removeItem(at: cacheDir) }
            let transport: RemoteCacheHTTPTransport = scenario == "tlsUntrusted"
                ? RemoteCacheHTTPTransport { _ in throw URLError(.serverCertificateUntrusted) }
                : .live()
            let cache = RemoteMediaCache(root: cacheDir, enabled: true, transport: transport, retryDelays: [])

            try await withCoordinator(cache: cache) { coordinator in
                coordinator.drives = registry
                var openedURLs: [URL] = []
                coordinator.scriptedEngineOpen = { _, media in
                    openedURLs.append(media.url)
                    if RemoteCacheRouting.isCacheAddress(media.url) {
                        let (_, response) = try await Self.fetchOnce(media.url)
                        if (response as? HTTPURLResponse)?.statusCode != 200 {
                            throw FlayerError(category: .decoderFailure, message: "cache returned 502")
                        }
                    }
                    // Direct fallback succeeds!
                }
                try await coordinator.open(.init(source: .url(davURL), autoplay: false, enginePreference: .mpv))
                #expect(openedURLs.count == 2,
                        "\(scenario) must fall back to the direct route after cache fails (got \(openedURLs.count))")
                #expect(RemoteCacheRouting.isCacheAddress(openedURLs[0]))
                #expect(!RemoteCacheRouting.isCacheAddress(openedURLs[1]))
            }
        }
    }

    @Test(arguments: ["endedEarlyZeroBytes", "cleanEOFZeroBytes", "endedEarlyTwoBytes"])
    func retryResetBeforeFourBytesAfterPriorProgressRetriesAndCompletesByteExact(mode: String) async throws {
        let blockSize = Self.mib
        let total = 2 * blockSize
        let payload = RemoteCacheWiringTests.payload(0xF606, count: total)
        let url = try #require(URL(string: "https://media.invalid/retry-nodata-\(mode).mkv"))
        let identity = RemoteCacheIdentity.directURL(url, totalLength: Int64(total), validator: .etag("\"f5-\(mode)\""))

        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("FlayerF5-\(mode)-\(UUID())", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = RemoteByteStore(root: root, capacity: 4 * Int64(blockSize), blockSize: Int64(blockSize),
                                    minimumFreeSpace: 0, now: { Date(timeIntervalSinceReferenceDate: 0) },
                                    freeSpace: { _ in 1 << 30 })

        let log = OSAllocatedUnfairLock(initialState: (ranges: [String](), delays: [Duration]()))
        let fetcher = RemoteRangeFetcher(
            identity: identity, store: store, clock: { 0 },
            transport: RemoteCacheHTTPTransport { request in
                let range = request.value(forHTTPHeaderField: "Range") ?? ""
                let attempt = log.withLock { $0.ranges.append(range); return $0.ranges.count }
                let target = try #require(request.url)
                let start: Int = switch attempt {
                case 1: 0
                case 2: blockSize
                default: mode == "endedEarlyTwoBytes" ? blockSize + 2 : blockSize
                }
                let response = try #require(HTTPURLResponse(url: target, statusCode: 206, httpVersion: nil, headerFields: [
                    "Content-Range": "bytes \(start)-\(total - 1)/\(total)",
                    "Content-Length": "\(total - start)",
                    "Accept-Ranges": "bytes",
                    "ETag": "\"f5-\(mode)\"",
                ]))
                let step = OSAllocatedUnfairLock(initialState: 0)
                return RemoteCacheHTTPExchange(response: response, next: {
                    let c = step.withLock { $0 += 1; return $0 }
                    if attempt == 1 {
                        if c == 1 { return payload.subdata(in: 0..<blockSize) }
                        throw RemoteCacheFetchError.upstream
                    }
                    if attempt == 2 {
                        switch mode {
                        case "endedEarlyZeroBytes":
                            throw RemoteCacheFetchError.endedEarly
                        case "cleanEOFZeroBytes":
                            return nil
                        default:
                            if c == 1 { return payload.subdata(in: blockSize..<(blockSize + 2)) }
                            throw RemoteCacheFetchError.endedEarly
                        }
                    }
                    return c == 1 ? payload.subdata(in: start..<total) : nil
                }, cancel: {})
            },
            sleep: { d in log.withLock { $0.delays.append(d) } }
        )

        let reader = await fetcher.beginReader(upstream: RemoteCacheUpstream(url: url), priority: .player, persistent: true)
        _ = try await fetcher.open(reader, method: "GET", rangeHeader: "bytes=0-", range: 0..<Int64(total))
        var out = Data()
        while let chunk = try await fetcher.read(reader) { out.append(chunk) }
        await fetcher.endReader(reader)

        #expect(out == payload)
        let snap = log.withLock { $0 }
        #expect(snap.ranges.count == 3, "Attempt 2 reset before 4 bytes must retry as attempt 3 (mode=\(mode))")
        #expect(snap.delays == [.milliseconds(500), .seconds(2)])
        #expect(await fetcher.didEndBodyEarly() == false)
        #expect(await fetcher.didFailUpstreamNetwork() == nil)
        #expect(await store.coveredRanges(for: identity) == [0..<Int64(total)])
    }

    @Test func retryBudgetRecoversAfter4MiBProgressAndCapsStalledConsecutiveDrops() async throws {
        let blockSize = Self.mib
        let url = try #require(URL(string: "https://media.invalid/retry-budget.mkv"))

        // (a) Drive drops every 2 MiB across a 10 MiB file: 2 MiB + 2 MiB = 4 MiB progress restores the
        //     2-failure budget, so all 10 MiB complete in 5 requests with delays [0.5s, 2s, 0.5s, 2s].
        do {
            let total = 10 * blockSize
            let payload = RemoteCacheWiringTests.payload(0xF701, count: total)
            let root = FileManager.default.temporaryDirectory.appendingPathComponent("FlayerBudget2MiB-\(UUID())", isDirectory: true)
            defer { try? FileManager.default.removeItem(at: root) }
            let store = RemoteByteStore(root: root, capacity: 16 * Int64(blockSize), blockSize: Int64(blockSize),
                                        minimumFreeSpace: 0, now: { Date(timeIntervalSinceReferenceDate: 0) },
                                        freeSpace: { _ in 1 << 30 })
            let identity = RemoteCacheIdentity.directURL(url, totalLength: Int64(total), validator: .etag("\"budget-2m\""))
            let log = OSAllocatedUnfairLock(initialState: (starts: [Int](), delays: [Duration]()))
            let fetcher = RemoteRangeFetcher(
                identity: identity, store: store, clock: { 0 },
                transport: RemoteCacheHTTPTransport { request in
                    let range = request.value(forHTTPHeaderField: "Range") ?? "bytes=0-"
                    let start = Int(range.dropFirst(6).split(separator: "-").first ?? "0") ?? 0
                    log.withLock { $0.starts.append(start) }
                    let target = try #require(request.url)
                    let response = try #require(HTTPURLResponse(url: target, statusCode: 206, httpVersion: nil, headerFields: [
                        "Content-Range": "bytes \(start)-\(total - 1)/\(total)",
                        "Content-Length": "\(total - start)",
                        "ETag": "\"budget-2m\"",
                    ]))
                    let step = OSAllocatedUnfairLock(initialState: 0)
                    return RemoteCacheHTTPExchange(response: response, next: {
                        let c = step.withLock { $0 += 1; return $0 }
                        let end = min(total, start + 2 * blockSize)
                        if c == 1 { return payload.subdata(in: start..<end) }
                        if end < total { throw RemoteCacheFetchError.upstream }
                        return nil
                    }, cancel: {})
                },
                sleep: { d in log.withLock { $0.delays.append(d) } }
            )
            let reader = await fetcher.beginReader(upstream: RemoteCacheUpstream(url: url), priority: .player, persistent: true)
            _ = try await fetcher.open(reader, method: "GET", rangeHeader: "bytes=0-", range: 0..<Int64(total))
            var out = Data()
            while let chunk = try await fetcher.read(reader) { out.append(chunk) }
            await fetcher.endReader(reader)

            #expect(out == payload)
            let snap = log.withLock { $0 }
            #expect(snap.starts == [0, 2 * blockSize, 4 * blockSize, 6 * blockSize, 8 * blockSize])
            #expect(snap.delays == [.milliseconds(500), .seconds(2), .milliseconds(500), .seconds(2)])
            #expect(await store.coveredRanges(for: identity) == [0..<Int64(total)])
        }

        // (b) Pathological drive dropping every 1 MiB over an 8 MiB file: only 2 MiB progress across 2
        //     consecutive retries (< 4 MiB recovery threshold) -> stops cleanly after 3 requests (0, 1M, 2M).
        do {
            let total = 8 * blockSize
            let payload = RemoteCacheWiringTests.payload(0xF702, count: total)
            let root = FileManager.default.temporaryDirectory.appendingPathComponent("FlayerBudget1MiB-\(UUID())", isDirectory: true)
            defer { try? FileManager.default.removeItem(at: root) }
            let store = RemoteByteStore(root: root, capacity: 16 * Int64(blockSize), blockSize: Int64(blockSize),
                                        minimumFreeSpace: 0, now: { Date(timeIntervalSinceReferenceDate: 0) },
                                        freeSpace: { _ in 1 << 30 })
            let identity = RemoteCacheIdentity.directURL(url, totalLength: Int64(total), validator: .etag("\"budget-1m\""))
            let log = OSAllocatedUnfairLock(initialState: (starts: [Int](), delays: [Duration]()))
            let fetcher = RemoteRangeFetcher(
                identity: identity, store: store, clock: { 0 },
                transport: RemoteCacheHTTPTransport { request in
                    let range = request.value(forHTTPHeaderField: "Range") ?? "bytes=0-"
                    let start = Int(range.dropFirst(6).split(separator: "-").first ?? "0") ?? 0
                    log.withLock { $0.starts.append(start) }
                    let target = try #require(request.url)
                    let response = try #require(HTTPURLResponse(url: target, statusCode: 206, httpVersion: nil, headerFields: [
                        "Content-Range": "bytes \(start)-\(total - 1)/\(total)",
                        "Content-Length": "\(total - start)",
                        "ETag": "\"budget-1m\"",
                    ]))
                    let step = OSAllocatedUnfairLock(initialState: 0)
                    return RemoteCacheHTTPExchange(response: response, next: {
                        let c = step.withLock { $0 += 1; return $0 }
                        let end = min(total, start + blockSize)
                        if c == 1 { return payload.subdata(in: start..<end) }
                        throw RemoteCacheFetchError.upstream
                    }, cancel: {})
                },
                sleep: { d in log.withLock { $0.delays.append(d) } }
            )
            let reader = await fetcher.beginReader(upstream: RemoteCacheUpstream(url: url), priority: .player, persistent: true)
            _ = try await fetcher.open(reader, method: "GET", rangeHeader: "bytes=0-", range: 0..<Int64(total))
            await #expect(throws: RemoteCacheFetchError.upstream) {
                while try await fetcher.read(reader) != nil {}
            }
            await fetcher.endReader(reader)

            let snap = log.withLock { $0 }
            #expect(snap.starts == [0, blockSize, 2 * blockSize],
                    "Drops every 1 MiB must fail after 2 retries without 4 MiB progress")
            #expect(snap.delays == [.milliseconds(500), .seconds(2)])
        }

        // (c) failures:F4 — pre-first-byte 50 s retry window applies whenever `position == start` (including
        //     post-header silence with 0 body bytes): at t=10 s (10 + 0.5 <= 50) it retries once and finishes
        //     byte-exact; at t=65 s (65 + 0.5 > 50) it makes 0 retries (1 request) and fails with .timedOut.
        do {
            let total = 2 * blockSize
            let payload = RemoteCacheWiringTests.payload(0xF703, count: total)
            let clock = StepTime([0.0])
            let root = FileManager.default.temporaryDirectory.appendingPathComponent("FlayerPreFirstByte10s-\(UUID())", isDirectory: true)
            defer { try? FileManager.default.removeItem(at: root) }
            let store = RemoteByteStore(root: root, capacity: 0, blockSize: Int64(blockSize),
                                        minimumFreeSpace: 0, now: { Date(timeIntervalSinceReferenceDate: 0) },
                                        freeSpace: { _ in 0 })
            let identity = RemoteCacheIdentity.directURL(url, totalLength: Int64(total), validator: .etag("\"pre-fb-10s\""))
            let attempts = OSAllocatedUnfairLock(initialState: 0)
            let delays = OSAllocatedUnfairLock(initialState: [Duration]())
            let fetcher = RemoteRangeFetcher(
                identity: identity, store: store, clock: { clock.read() },
                transport: RemoteCacheHTTPTransport { request in
                    let n = attempts.withLock { $0 += 1; return $0 }
                    let target = try #require(request.url)
                    let response = try #require(HTTPURLResponse(url: target, statusCode: 206, httpVersion: nil, headerFields: [
                        "Content-Range": "bytes 0-\(total - 1)/\(total)",
                        "Content-Length": "\(total)",
                        "ETag": "\"pre-fb-10s\"",
                    ]))
                    let sent = OSAllocatedUnfairLock(initialState: false)
                    return RemoteCacheHTTPExchange(response: response, next: {
                        if n == 1 {
                            clock.advance(to: 10.0)
                            throw RemoteCacheFetchError.timedOut
                        }
                        return sent.withLock { if $0 { return nil }; $0 = true; return payload }
                    }, cancel: {})
                },
                sleep: { d in delays.withLock { $0.append(d) } }
            )
            let reader = await fetcher.beginReader(upstream: RemoteCacheUpstream(url: url), priority: .player, persistent: false)
            _ = try await fetcher.open(reader, method: "GET", rangeHeader: "bytes=0-", range: 0..<Int64(total))
            var out = Data()
            while let chunk = try await fetcher.read(reader) { out.append(chunk) }
            await fetcher.endReader(reader)
            #expect(out == payload)
            #expect(attempts.withLock { $0 } == 2, "10 s post-header 0-byte timeout within 50 s budget must retry once")
            #expect(delays.withLock { $0 } == [.milliseconds(500)])
        }

        do {
            let total = 2 * blockSize
            let clock = StepTime([0.0])
            let root = FileManager.default.temporaryDirectory.appendingPathComponent("FlayerPreFirstByte65s-\(UUID())", isDirectory: true)
            defer { try? FileManager.default.removeItem(at: root) }
            let store = RemoteByteStore(root: root, capacity: 0, blockSize: Int64(blockSize),
                                        minimumFreeSpace: 0, now: { Date(timeIntervalSinceReferenceDate: 0) },
                                        freeSpace: { _ in 0 })
            let identity = RemoteCacheIdentity.directURL(url, totalLength: Int64(total), validator: .etag("\"pre-fb-65s\""))
            let attempts = OSAllocatedUnfairLock(initialState: 0)
            let fetcher = RemoteRangeFetcher(
                identity: identity, store: store, clock: { clock.read() },
                transport: RemoteCacheHTTPTransport { request in
                    attempts.withLock { $0 += 1 }
                    let target = try #require(request.url)
                    let response = try #require(HTTPURLResponse(url: target, statusCode: 206, httpVersion: nil, headerFields: [
                        "Content-Range": "bytes 0-\(total - 1)/\(total)",
                        "Content-Length": "\(total)",
                        "ETag": "\"pre-fb-65s\"",
                    ]))
                    return RemoteCacheHTTPExchange(response: response, next: {
                        clock.advance(to: 65.0)
                        throw RemoteCacheFetchError.timedOut
                    }, cancel: {})
                },
                sleep: { _ in }
            )
            let reader = await fetcher.beginReader(upstream: RemoteCacheUpstream(url: url), priority: .player, persistent: false)
            _ = try await fetcher.open(reader, method: "GET", rangeHeader: "bytes=0-", range: 0..<Int64(total))
            await #expect(throws: RemoteCacheFetchError.timedOut) {
                _ = try await fetcher.read(reader)
            }
            await fetcher.endReader(reader)
            #expect(attempts.withLock { $0 } == 1, "65 s post-header 0-byte timeout past 50 s budget must not retry")
        }
    }

    @Test func blockingAuthorizerAtBlockBoundaryRunsOffActorWithoutStallingOtherReaders() async throws {
        let blockSize = 64 * Self.kib
        let total = 3 * blockSize
        let payload = RemoteCacheWiringTests.payload(0xF808, count: total)
        let url = try #require(URL(string: "https://media.invalid/off-actor-auth.mkv"))
        let identity = RemoteCacheIdentity.directURL(url, totalLength: Int64(total), validator: .etag("\"off-actor-v1\""))

        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("FlayerOffActorAuth-\(UUID())", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = RemoteByteStore(root: root, capacity: 1 << 20, blockSize: Int64(blockSize),
                                    minimumFreeSpace: 0, now: { Date(timeIntervalSinceReferenceDate: 0) },
                                    freeSpace: { _ in 1 << 30 })
        // Pre-cache block 2 so reader 2 can serve from the SAME fetcher while reader 1's authorizer blocks at block 1.
        #expect(await store.write(payload.subdata(in: (2 * blockSize)..<(3 * blockSize)),
                                  at: Int64(2 * blockSize), for: identity, contentType: "video/x-matroska"))

        let authEnteredBlock1 = AsyncStream<Void>.makeStream()
        defer { authEnteredBlock1.continuation.finish() }
        let releaseBlock1Auth = DispatchSemaphore(value: 0)
        defer { releaseBlock1Auth.signal() }
        let authState = OSAllocatedUnfairLock(initialState: (calls: 0, mainThreadCalls: 0, activeConcurrent: 0, maxConcurrent: 0))

        let upstream = RemoteCacheUpstream(url: url, headers: ["Authorization": "Bearer initial"]) { _ in
            let call = authState.withLock { s -> Int in
                s.calls += 1
                if Thread.isMainThread { s.mainThreadCalls += 1 }
                s.activeConcurrent += 1
                s.maxConcurrent = max(s.maxConcurrent, s.activeConcurrent)
                return s.calls
            }
            defer { authState.withLock { $0.activeConcurrent -= 1 } }
            if call == 2 {
                // Block 1 boundary: block this detached thread until reader 2 has COMPLETED on the actor!
                authEnteredBlock1.continuation.yield(())
                releaseBlock1Auth.wait()
            }
            return "Bearer valid-\(call)"
        }

        let chunksServed = OSAllocatedUnfairLock(initialState: 0)
        let fetcher = RemoteRangeFetcher(
            identity: identity, store: store, clock: { 0 },
            transport: RemoteCacheHTTPTransport { request in
                let target = try #require(request.url)
                let response = try #require(HTTPURLResponse(url: target, statusCode: 206, httpVersion: nil, headerFields: [
                    "Content-Range": "bytes 0-\(2 * blockSize - 1)/\(total)",
                    "Content-Length": "\(2 * blockSize)",
                    "Accept-Ranges": "bytes",
                    "ETag": "\"off-actor-v1\"",
                ]))
                return RemoteCacheHTTPExchange(response: response, next: {
                    let idx = chunksServed.withLock { let i = $0; $0 += 1; return i }
                    guard idx < 2 else { return nil }
                    return payload.subdata(in: (idx * blockSize)..<((idx + 1) * blockSize))
                }, cancel: {})
            }
        )

        let r1 = await fetcher.beginReader(upstream: upstream, priority: .player, persistent: true)
        _ = try await fetcher.open(r1, method: "GET", rangeHeader: "bytes=0-", range: 0..<Int64(total))
        let b0 = try #require(try await fetcher.read(r1))
        #expect(b0 == payload.subdata(in: 0..<blockSize))

        // Wait until run 1 is actively blocked inside the block-1 boundary authorizer check.
        var iter = authEnteredBlock1.stream.makeAsyncIterator()
        _ = await iter.next()

        // failures:F5 / timers:S-1: bound reader 2 by a deadline that does not await the work afterwards, so a
        // regression that blocks the fetcher actor fails by this assertion and not at the suite's time limit.
        // On expiry the held authorizer is released so no thread stays blocked.
        let r2Result: Data? = try await BoundedWait.run(seconds: 5) {
            let r2 = await fetcher.beginReader(upstream: upstream, priority: .player, persistent: true)
            _ = try await fetcher.open(r2, method: "GET", rangeHeader: "bytes=\(2 * blockSize)-\(total - 1)",
                                       range: Int64(2 * blockSize)..<Int64(total))
            var out2 = Data()
            while let chunk = try await fetcher.read(r2) { out2.append(chunk) }
            await fetcher.endReader(r2)
            return out2
        }
        if r2Result == nil { releaseBlock1Auth.signal() }
        let out2 = try #require(r2Result,
                                "Other readers on the same file timed out (> 5 s) while block-boundary authorizer blocked")
        #expect(out2 == payload.subdata(in: (2 * blockSize)..<total),
                "Other readers on the same file must be served while a block-boundary authorizer check blocks")

        // Now release run 1's authorizer and finish reading the rest of the file.
        releaseBlock1Auth.signal()
        var out1 = b0
        while let chunk = try await fetcher.read(r1) { out1.append(chunk) }
        await fetcher.endReader(r1)

        #expect(out1 == payload)
        let stats = authState.withLock { $0 }
        #expect(stats.calls == 2)
        #expect(stats.mainThreadCalls == 0)
        #expect(stats.maxConcurrent == 1, "At most one authorizer check at a time per run")
    }

    // MARK: - Fix Round 2 Items 6 & 7 (failures:F2, core:N2)

    @Test func midRunRefreshThrowingDriveFileBodyFailureReturnsRefreshFailedWithoutRetrying() async throws {
        let blockSize = 64 * Self.kib
        let total = 2 * blockSize
        let payload = RemoteCacheWiringTests.payload(0xFA02, count: total)
        let url = try #require(URL(string: "https://media.invalid/refresh-body-fail.mkv"))
        let identity = RemoteCacheIdentity.drive(id: "failures-f2", path: "/refresh-body-fail.mkv",
                                                 totalLength: Int64(total), validator: .declared("etag:f2"))
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("FlayerFailuresF2-\(UUID())", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = RemoteByteStore(root: root, capacity: 1 << 20, blockSize: Int64(blockSize),
                                    minimumFreeSpace: 0, now: { Date(timeIntervalSinceReferenceDate: 0) },
                                    freeSpace: { _ in 1 << 30 })

        let counts = OSAllocatedUnfairLock(initialState: (gets: 0, refreshes: 0, sleeps: 0))
        let fetcher = RemoteRangeFetcher(
            identity: identity, store: store, clock: { 0 },
            transport: RemoteCacheHTTPTransport { request in
                let n = counts.withLock { $0.gets += 1; return $0.gets }
                let target = try #require(request.url)
                if n == 1 {
                    // Deliver block 0 (>= 4 bytes delivered), then drop with .upstream to trigger a mid-run retry.
                    let resp = try #require(HTTPURLResponse(url: target, statusCode: 206, httpVersion: nil, headerFields: [
                        "Content-Range": "bytes 0-\(total - 1)/\(total)",
                        "Content-Length": "\(total)",
                        "Accept-Ranges": "bytes",
                        "ETag": "\"f2\"",
                    ]))
                    let step = OSAllocatedUnfairLock(initialState: 0)
                    return RemoteCacheHTTPExchange(response: resp, next: {
                        let c = step.withLock { $0 += 1; return $0 }
                        if c == 1 { return payload.subdata(in: 0..<blockSize) }
                        throw RemoteCacheFetchError.upstream
                    }, cancel: {})
                }
                // Mid-run retry receives 403 -> triggers refresh(), which throws DriveFileBodyFailure!
                let resp = try #require(HTTPURLResponse(url: target, statusCode: 403, httpVersion: nil,
                                                        headerFields: ["Content-Length": "0"]))
                return RemoteCacheHTTPExchange(response: resp, next: { nil }, cancel: {})
            },
            sleep: { _ in counts.withLock { $0.sleeps += 1 } }
        )

        let reader = await fetcher.beginReader(
            upstream: RemoteCacheUpstream(url: url),
            refresh: {
                counts.withLock { $0.refreshes += 1 }
                throw DriveFileBodyFailure(isQuarkFS: true)
            },
            priority: .player, persistent: false
        )
        _ = try await fetcher.open(reader, method: "GET", rangeHeader: "bytes=0-", range: 0..<Int64(total))
        var delivered = Data()
        await #expect(throws: RemoteCacheFetchError.refreshFailed) {
            while let chunk = try await fetcher.read(reader) { delivered.append(chunk) }
        }
        await fetcher.endReader(reader)

        #expect(delivered == payload.subdata(in: 0..<blockSize))
        let snap = counts.withLock { $0 }
        #expect(snap.gets == 2, "Must not retry after refresh() throws DriveFileBodyFailure (got \(snap.gets) GETs)")
        #expect(snap.refreshes == 1, "refresh() must be invoked once and never retried as a network failure")
        #expect(snap.sleeps == 1, "Only the single pre-403 upstream drop back-off should run")
        #expect(await fetcher.didEndBodyEarly() == false)
        #expect(await fetcher.didFailUpstreamNetwork() == nil)
    }

    @Test(arguments: [RemoteCacheFetchError.endedEarly, RemoteCacheFetchError.upstream])
    func orphanPumpUnwindingAfterUnregisterDoesNotRecordFailureMarks(unwoundError: RemoteCacheFetchError) async throws {
        let blockSize = 64 * Self.kib
        let total = 2 * blockSize
        let url = try #require(URL(string: "https://media.invalid/orphan-unregister.mkv"))
        let identity = RemoteCacheIdentity.drive(id: "core-n2-\(unwoundError)", path: "/orphan-unregister.mkv",
                                                 totalLength: Int64(total), validator: .etag("\"core-n2\""))
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("FlayerCoreN2-\(UUID())", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = RemoteByteStore(root: root, capacity: 0, blockSize: Int64(blockSize),
                                    minimumFreeSpace: 0, now: { Date(timeIntervalSinceReferenceDate: 0) },
                                    freeSpace: { _ in 0 })

        let enteredNext = AsyncStream<Void>.makeStream()
        defer { enteredNext.continuation.finish() }
        let nextGate = OSAllocatedUnfairLock(initialState: (open: false, waiters: [CheckedContinuation<Void, Never>]()))
        func releaseNext() {
            let waiters = nextGate.withLock { s -> [CheckedContinuation<Void, Never>] in
                s.open = true
                defer { s.waiters.removeAll() }
                return s.waiters
            }
            waiters.forEach { $0.resume() }
        }
        defer { releaseNext() }

        let fetcher = RemoteRangeFetcher(
            identity: identity, store: store, clock: { 0 },
            transport: RemoteCacheHTTPTransport { request in
                let target = try #require(request.url)
                let resp = try #require(HTTPURLResponse(url: target, statusCode: 206, httpVersion: nil, headerFields: [
                    "Content-Range": "bytes 0-\(total - 1)/\(total)",
                    "Content-Length": "\(total)",
                    "Accept-Ranges": "bytes",
                    "ETag": "\"core-n2\"",
                ]))
                return RemoteCacheHTTPExchange(
                    response: resp,
                    next: {
                        enteredNext.continuation.yield(())
                        await withCheckedContinuation { cont in
                            let ready = nextGate.withLock { s -> Bool in
                                if s.open { return true }
                                s.waiters.append(cont)
                                return false
                            }
                            if ready { cont.resume() }
                        }
                        throw unwoundError
                    },
                    cancel: {}
                )
            },
            graceDuration: .seconds(2),
            retryDelays: []
        )

        let regID = UUID()
        let reader = await fetcher.beginReader(upstream: RemoteCacheUpstream(url: url),
                                               priority: .player, persistent: false, registrationID: regID)
        _ = try await fetcher.open(reader, method: "GET", rangeHeader: "bytes=0-", range: 0..<Int64(total))
        var nextIter = enteredNext.stream.makeAsyncIterator()
        _ = await nextIter.next()

        // End reader -> run becomes an orphan grace run; unregister(regID) cancels & removes it.
        await fetcher.endReader(reader)
        await fetcher.unregister(regID)

        // Release exchange.next() so the cancelled orphan pump unwinds with `unwoundError`.
        releaseNext()
        for _ in 0..<20 { await Task.yield() }
        try await Task.sleep(for: .milliseconds(30))

        #expect(await fetcher.didEndBodyEarly(for: regID) == false,
                "Cancelled orphan pump must not pollute earlyBodyEnds for retired registration")
        #expect(await fetcher.didEndBodyEarly(for: nil) == false,
                "Cancelled orphan pump must not pollute fallback didEndBodyEarly(for: nil)")
        #expect(await fetcher.didFailUpstreamNetwork(for: regID) == nil,
                "Cancelled orphan pump must not pollute upstreamNetworkFailures for retired registration")
        #expect(await fetcher.didFailUpstreamNetwork(for: nil) == nil,
                "Cancelled orphan pump must not pollute playerUpstreamNetworkFailure")
    }

    @Test func backgroundReaderNetworkFailureDoesNotSuppressPlayerDirectFallback() async throws {
        let blockSize = 32 * Self.kib
        let total = 2 * blockSize
        let url = try #require(URL(string: "https://media.invalid/bg-isolation.mkv"))
        let identity = RemoteCacheIdentity.drive(id: "f8-bg", path: "/bg.mkv",
                                                 totalLength: Int64(total), validator: .declared("etag:f8"))

        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("FlayerBgIsolation-\(UUID())", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let cache = RemoteMediaCache(
            root: root, capacity: 1 << 20, blockSize: Int64(blockSize),
            minimumFreeSpace: 0, now: { Date(timeIntervalSinceReferenceDate: 0) },
            freeSpace: { _ in 1 << 30 },
            transport: RemoteCacheHTTPTransport { _ in throw URLError(.timedOut) },
            retryDelays: []
        )

        let playerLocal = try #require(await cache.localURL(for: RemoteCacheDescriptor(
            identity: identity, upstream: RemoteCacheUpstream(url: url),
            options: .init(cacheOnly: false, priority: .player, persistent: false)
        )))
        let bgLocal = try #require(await cache.localURL(for: RemoteCacheDescriptor(
            identity: identity, upstream: RemoteCacheUpstream(url: url),
            options: .init(cacheOnly: false, priority: .background, persistent: false)
        )))

        // Background reader hits timeout on the shared fetcher BEFORE any player request runs.
        let (_, bgResp) = try await Self.fetchOnce(bgLocal)
        #expect((bgResp as? HTTPURLResponse)?.statusCode == 502)

        // failures:F8: the player route must NOT see an upstreamNetworkFailure from the background failure.
        #expect(await cache.upstreamNetworkFailure(for: playerLocal) == nil,
                "Background reader failure must not set upstreamNetworkFailure for the player")
        #expect(await cache.upstreamNetworkFailure(for: bgLocal) == nil)
        #expect(await cache.bodyEndedEarly(for: playerLocal) == false)

        await cache.release(bgLocal)
        await cache.release(playerLocal)
    }

    // MARK: - tests:S2 & failures:F9: Run accept rule & cross-origin redirect on mid-run retry

    @Test func midRunRetryAndContinuationRejectInvalidRangeEncodingLengthOr200AndStripAuthAcrossRedirect() async throws {
        let blockSize = 32 * Self.kib
        let total = 3 * blockSize
        let payload = RemoteCacheWiringTests.payload(0xF909, count: total)
        let badBytes = Data(repeating: 0xEE, count: total)
        let url = try #require(URL(string: "https://origin.invalid/accept-rule.mkv"))

        // 1. Mid-run retry / short-206 continuation invalid responses:
        //    wrongStart (shifted by 16 B), gzip Content-Encoding, mismatched Content-Length, mid-run 200 OK.
        for kind in ["wrongStart", "gzip", "badLength", "midRun200"] {
            let root = FileManager.default.temporaryDirectory
                .appendingPathComponent("FlayerAccept-\(kind)-\(UUID())", isDirectory: true)
            defer { try? FileManager.default.removeItem(at: root) }
            let store = RemoteByteStore(root: root, capacity: 2 << 20, blockSize: Int64(blockSize),
                                        minimumFreeSpace: 0, now: { Date(timeIntervalSinceReferenceDate: 0) },
                                        freeSpace: { _ in 1 << 30 })
            let identity = RemoteCacheIdentity.directURL(url, totalLength: Int64(total), validator: .etag("\"acc-\(kind)\""))
            let attempts = OSAllocatedUnfairLock(initialState: 0)
            let fetcher = RemoteRangeFetcher(
                identity: identity, store: store, clock: { 0 },
                transport: RemoteCacheHTTPTransport { request in
                    let n = attempts.withLock { $0 += 1; return $0 }
                    let target = try #require(request.url)
                    if n == 1 {
                        // Deliver block 0, then drop with .upstream so retry starts at blockSize.
                        let resp = try #require(HTTPURLResponse(url: target, statusCode: 206, httpVersion: nil, headerFields: [
                            "Content-Range": "bytes 0-\(total - 1)/\(total)",
                            "Content-Length": "\(total)",
                            "ETag": "\"acc-\(kind)\"",
                        ]))
                        let step = OSAllocatedUnfairLock(initialState: 0)
                        return RemoteCacheHTTPExchange(response: resp, next: {
                            let c = step.withLock { $0 += 1; return $0 }
                            if c == 1 { return payload.subdata(in: 0..<blockSize) }
                            throw RemoteCacheFetchError.upstream
                        }, cancel: {})
                    }
                    let status = kind == "midRun200" ? 200 : 206
                    var headers: [String: String] = ["ETag": "\"acc-\(kind)\""]
                    switch kind {
                    case "wrongStart":
                        headers["Content-Range"] = "bytes \(blockSize + 16)-\(total - 1)/\(total)"
                        headers["Content-Length"] = "\(total - (blockSize + 16))"
                    case "gzip":
                        headers["Content-Range"] = "bytes \(blockSize)-\(total - 1)/\(total)"
                        headers["Content-Length"] = "\(total - blockSize)"
                        headers["Content-Encoding"] = "gzip"
                    case "badLength":
                        headers["Content-Range"] = "bytes \(blockSize)-\(total - 1)/\(total)"
                        headers["Content-Length"] = "\(blockSize / 2)"
                    default: // midRun200
                        headers["Content-Length"] = "\(total)"
                    }
                    let resp = try #require(HTTPURLResponse(url: target, statusCode: status, httpVersion: nil, headerFields: headers))
                    let sent = OSAllocatedUnfairLock(initialState: false)
                    return RemoteCacheHTTPExchange(response: resp, next: {
                        sent.withLock { if $0 { return nil }; $0 = true; return badBytes.subdata(in: 0..<blockSize) }
                    }, cancel: {})
                },
                sleep: { _ in }
            )
            let reader = await fetcher.beginReader(upstream: RemoteCacheUpstream(url: url), priority: .player, persistent: true)
            _ = try await fetcher.open(reader, method: "GET", rangeHeader: "bytes=0-", range: 0..<Int64(total))
            var delivered = Data()
            await #expect(throws: RemoteCacheFetchError.invalidResponse) {
                while let chunk = try await fetcher.read(reader) { delivered.append(chunk) }
            }
            await fetcher.endReader(reader)
            #expect(delivered == payload.subdata(in: 0..<blockSize),
                    "\(kind) must not deliver any shifted/corrupt/gzip/200 bytes past block 0")
            #expect(await store.coveredRanges(for: identity) == [0..<Int64(blockSize)],
                    "\(kind) must never store block 1 from the rejected response")
        }

        // 2. Validator-mismatch fallback branch (RemoteRangeFetcher.swift validatorStatus == false):
        //    must reject wrong start, gzip, and mismatched Content-Length as .changed (never adopt invalid fallback).
        for kind in ["wrongStart", "gzip", "badLength"] {
            let root = FileManager.default.temporaryDirectory
                .appendingPathComponent("FlayerValFallback-\(kind)-\(UUID())", isDirectory: true)
            defer { try? FileManager.default.removeItem(at: root) }
            let store = RemoteByteStore(root: root, capacity: 2 << 20, blockSize: Int64(blockSize),
                                        minimumFreeSpace: 0, now: { Date(timeIntervalSinceReferenceDate: 0) },
                                        freeSpace: { _ in 1 << 30 })
            let identity = RemoteCacheIdentity.directURL(url, totalLength: Int64(total), validator: .etag("\"old-etag\""))
            let fetcher = RemoteRangeFetcher(
                identity: identity, store: store, clock: { 0 },
                transport: RemoteCacheHTTPTransport { request in
                    let target = try #require(request.url)
                    var headers: [String: String] = ["ETag": "\"new-etag\""]
                    switch kind {
                    case "wrongStart":
                        headers["Content-Range"] = "bytes 16-\(total - 1)/\(total)"
                        headers["Content-Length"] = "\(total - 16)"
                    case "gzip":
                        headers["Content-Range"] = "bytes 0-\(total - 1)/\(total)"
                        headers["Content-Length"] = "\(total)"
                        headers["Content-Encoding"] = "gzip"
                    default:
                        headers["Content-Range"] = "bytes 0-\(total - 1)/\(total)"
                        headers["Content-Length"] = "\(blockSize)"
                    }
                    let resp = try #require(HTTPURLResponse(url: target, statusCode: 206, httpVersion: nil, headerFields: headers))
                    return RemoteCacheHTTPExchange(response: resp, next: { badBytes }, cancel: {})
                },
                retryDelays: []
            )
            let reader = await fetcher.beginReader(upstream: RemoteCacheUpstream(url: url), priority: .player, persistent: true)
            await #expect(throws: RemoteCacheFetchError.changed) {
                _ = try await fetcher.open(reader, method: "GET", rangeHeader: "bytes=0-", range: 0..<Int64(total))
            }
            await fetcher.endReader(reader)
            #expect(await store.coveredRanges(for: identity).isEmpty)
        }

        // 3. failures:F9: mid-run retry across a cross-origin redirect strips Authorization on the CDN hop
        //    and re-invokes the origin authorizer on the retry's origin hop.
        do {
            let cdnURL = try #require(URL(string: "https://cdn.other.invalid/blob.mkv"))
            let root = FileManager.default.temporaryDirectory
                .appendingPathComponent("FlayerRetryRedirect-\(UUID())", isDirectory: true)
            defer { try? FileManager.default.removeItem(at: root) }
            let store = RemoteByteStore(root: root, capacity: 2 << 20, blockSize: Int64(blockSize),
                                        minimumFreeSpace: 0, now: { Date(timeIntervalSinceReferenceDate: 0) },
                                        freeSpace: { _ in 1 << 30 })
            let identity = RemoteCacheIdentity.directURL(url, totalLength: Int64(total), validator: .etag("\"redir-v1\""))
            struct RequestSnap: Sendable {
                let host: String
                let auth: String?
                let range: String?
                let acceptEncoding: String?
            }
            let log = OSAllocatedUnfairLock(initialState: (requests: [RequestSnap](), authCalls: 0, originHits: 0))
            let upstream = RemoteCacheUpstream(url: url, headers: ["Authorization": "Bearer secret-0"]) { _ in
                let n = log.withLock { $0.authCalls += 1; return $0.authCalls }
                return "Bearer secret-\(n)"
            }
            let fetcher = RemoteRangeFetcher(
                identity: identity, store: store, clock: { 0 },
                transport: RemoteCacheHTTPTransport { request in
                    let target = try #require(request.url)
                    let host = target.host ?? ""
                    let snap = RequestSnap(
                        host: host,
                        auth: request.value(forHTTPHeaderField: "Authorization"),
                        range: request.value(forHTTPHeaderField: "Range"),
                        acceptEncoding: request.value(forHTTPHeaderField: "Accept-Encoding")
                    )
                    let originHit = log.withLock { state -> Int in
                        state.requests.append(snap)
                        if host == "origin.invalid" { state.originHits += 1 }
                        return state.originHits
                    }
                    if host == "origin.invalid" && originHit == 1 {
                        // Attempt 1 serves block 0 from origin, then drops mid-run.
                        let resp = try #require(HTTPURLResponse(url: target, statusCode: 206, httpVersion: nil, headerFields: [
                            "Content-Range": "bytes 0-\(total - 1)/\(total)",
                            "Content-Length": "\(total)",
                            "ETag": "\"redir-v1\"",
                        ]))
                        let step = OSAllocatedUnfairLock(initialState: 0)
                        return RemoteCacheHTTPExchange(response: resp, next: {
                            let c = step.withLock { $0 += 1; return $0 }
                            if c == 1 { return payload.subdata(in: 0..<blockSize) }
                            throw RemoteCacheFetchError.upstream
                        }, cancel: {})
                    }
                    if host == "origin.invalid" {
                        // Attempt 2 (retry) redirects cross-origin to cdn.other.invalid!
                        let resp = try #require(HTTPURLResponse(url: target, statusCode: 302, httpVersion: nil, headerFields: [
                            "Location": cdnURL.absoluteString,
                            "Content-Length": "0",
                        ]))
                        return RemoteCacheHTTPExchange(response: resp, next: { nil }, cancel: {})
                    }
                    // CDN hop serves remaining bytes [blockSize..<total].
                    let resp = try #require(HTTPURLResponse(url: target, statusCode: 206, httpVersion: nil, headerFields: [
                        "Content-Range": "bytes \(blockSize)-\(total - 1)/\(total)",
                        "Content-Length": "\(total - blockSize)",
                        "ETag": "\"redir-v1\"",
                    ]))
                    let sent = OSAllocatedUnfairLock(initialState: false)
                    return RemoteCacheHTTPExchange(response: resp, next: {
                        sent.withLock { if $0 { return nil }; $0 = true; return payload.subdata(in: blockSize..<total) }
                    }, cancel: {})
                },
                sleep: { _ in }
            )
            let reader = await fetcher.beginReader(upstream: upstream, priority: .player, persistent: true)
            _ = try await fetcher.open(reader, method: "GET", rangeHeader: "bytes=0-", range: 0..<Int64(total))
            var out = Data()
            while let chunk = try await fetcher.read(reader) { out.append(chunk) }
            await fetcher.endReader(reader)

            #expect(out == payload)
            #expect(await store.coveredRanges(for: identity) == [0..<Int64(total)])
            let snap = log.withLock { $0 }
            #expect(snap.requests.count == 3, "Expected origin attempt 1, origin retry 302, and CDN hop")
            #expect(snap.requests[0].host == "origin.invalid" && snap.requests[0].auth == "Bearer secret-1")
            // Call 1 = attempt 1 open, Call 2 = block-1 boundary, Call 3 = retry origin hop, Call 4 = block-2 boundary.
            #expect(snap.requests[1].host == "origin.invalid" && snap.requests[1].auth == "Bearer secret-3")
            #expect(snap.requests[2].host == "cdn.other.invalid")
            #expect(snap.requests[2].auth == nil, "Cross-origin redirect on mid-run retry must strip Authorization")
            #expect(snap.requests[2].range == "bytes=\(blockSize)-")
            #expect(snap.requests[2].acceptEncoding == "identity")
            #expect(snap.authCalls == 4, "Origin authorizer must run at open, block boundaries, and retry origin hop")
        }
    }


    // MARK: - Combined T27: cache route together with the opening package

    private final class EventLog: @unchecked Sendable {
        private let lock = NSLock()
        private var items: [String] = []
        func add(_ item: String) { lock.withLock { items.append(item) } }
        func snapshot() -> [String] { lock.withLock { items } }
    }

    /// WebDAV origin: PROPFIND answers with length and ETag, every GET redirects to `deliveryURL`.
    private static func davServer(length: Int, etag: String, deliveryURL: URL,
                                  onGet: (@Sendable (LoopbackHTTPServer.Request) -> Void)? = nil) -> RawStatusLoopbackServer {
        RawStatusLoopbackServer { request in
            if request.method == "PROPFIND" {
                let xml = """
                <?xml version="1.0" encoding="utf-8"?>
                <D:multistatus xmlns:D="DAV:">
                  <D:response>
                    <D:href>\(request.path)</D:href>
                    <D:propstat>
                      <D:prop>
                        <D:getcontentlength>\(length)</D:getcontentlength>
                        <D:getetag>"\(etag)"</D:getetag>
                      </D:prop>
                      <D:status>HTTP/1.1 200 OK</D:status>
                    </D:propstat>
                  </D:response>
                </D:multistatus>
                """
                return .reply(statusLine: "HTTP/1.1 207 Multi-Status",
                              headers: [("Content-Type", "application/xml; charset=utf-8")],
                              body: Data(xml.utf8))
            }
            onGet?(request)
            return .reply(statusLine: "HTTP/1.1 302 Found",
                          headers: [("Location", deliveryURL.absoluteString), ("Content-Length", "0")],
                          body: Data())
        }
    }

    private static func registry(origin: URL, id: String) -> RemoteDriveRegistry {
        let registry = RemoteDriveRegistry()
        registry.setProviders([
            WebDAVDriveProvider(id: "webdav:\(id)", displayName: id, baseURL: origin, credentials: { nil })
        ], for: .webDAV)
        return registry
    }

    private static func makeCache(_ tag: String, transport: RemoteCacheHTTPTransport = .live(),
                                  preHeaderRetryWindow: TimeInterval = RemoteRangeFetcher.defaultPreHeaderRetryWindow,
                                  playerStallAge: TimeInterval = RemoteRangeFetcher.defaultPlayerStallAge) -> (RemoteMediaCache, URL) {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("FlayerCombine-\(tag)-\(UUID())", isDirectory: true)
        let cache = RemoteMediaCache(root: dir, enabled: true, transport: transport,
                                     preHeaderRetryWindow: preHeaderRetryWindow, playerStallAge: playerStallAge)
        return (cache, dir)
    }

    private static let stalledHead: [(String, String)] = [
        ("Content-Type", "video/x-matroska"), ("Content-Range", "bytes 0-1048575/1048576"),
        ("Content-Length", "1048576"), ("ETag", "\"stall-v1\""), ("Accept-Ranges", "bytes"),
    ]

    /// Item A (scaled 1/50 since fix round 3: mpv's 60 s network-timeout is the engine's 1.2 s fetch timeout, the 30 s
    /// `playerStallAge` is 0.6 s; the cache's 50 s pre-header window is 0.3 s and its 65 s player idle timeout is
    /// stretched to 2.0 s so it stays after the engine's give-up). The listing and probe answer, the body never sends a
    /// byte (silent, or headers without a single body byte): the engine gives up first. The open must end after that ONE
    /// wait with the timeout error, one engine start on the cache address and one upstream body request.
    @Test(.timeLimit(.minutes(1)), arguments: [false, true], [false, true])
    func silentBodyThroughCacheEndsAfterOneWaitWithTimeoutError(headersFirst: Bool, automaticEngine: Bool) async throws {
        let delivery = RawStatusLoopbackServer { _ in
            headersFirst ? .headersThenStall(statusLine: "HTTP/1.1 206 Partial Content", headers: Self.stalledHead, prefix: Data())
                         : .silent
        }
        defer { delivery.stop() }
        let deliveryURL = (try await delivery.start()).appendingPathComponent("cdn/Silent.mkv")
        let dav = Self.davServer(length: 1_048_576, etag: "stall-v1", deliveryURL: deliveryURL)
        defer { dav.stop() }
        let davOrigin = try await dav.start()
        let davURL = davOrigin.appendingPathComponent("Movies/Silent.mkv")
        let (cache, dir) = Self.makeCache("silent", transport: .live(playerIdleTimeout: 2.0, backgroundIdleTimeout: 2.0),
                                          preHeaderRetryWindow: 0.3, playerStallAge: 0.6)
        defer { try? FileManager.default.removeItem(at: dir) }

        try await withCoordinator(cache: cache) { coordinator in
            coordinator.drives = Self.registry(origin: davOrigin, id: "silent")
            if automaticEngine { coordinator.forceAutomaticAVFoundationForTesting = true }
            var attempts: [URL] = []
            coordinator.scriptedEngineOpen = { _, media in
                attempts.append(media.url)
                var request = URLRequest(url: media.url)
                request.timeoutInterval = 1.2
                do { _ = try await Self.fetchOnce(request) }
                catch { throw FlayerError(category: .decoderFailure, message: "player open timed out", detail: "scripted engine reason") }
            }
            let clock = ContinuousClock()
            let started = clock.now
            do {
                try await coordinator.open(automaticEngine
                    ? .init(source: .url(davURL), autoplay: false)
                    : .init(source: .url(davURL), autoplay: false, enginePreference: .mpv))
                Issue.record("Expected the timeout error")
            } catch let error as FlayerError {
                #expect(error.category == .timeout)
                #expect(error.message == FL("连接服务器超时"))
                #expect(!DriveFileBodyFailure.isBodyFailure(error), "Nothing proved the file empty")
                #expect(error.detail == "scripted engine reason", "The engine's own detail survives the rebuilt error")
            }
            #expect(clock.now - started < .seconds(5), "Generous bound only: one wait, not two")
            #expect(attempts.count == 1, "No second wait on the direct route")
            #expect(attempts.first.map(RemoteCacheRouting.isCacheAddress) == true)
            #expect(delivery.requestCount() == 1, "One upstream body request")
            await coordinator.waitForRemoteCacheReleases()
            #expect(await cache.registrationCount() == 0)
        }
    }

    /// openroute:S1 (scaled: 1 s of the real timeline is 0.12 s here, so the AVFoundation open's 20 s give-up is 2.4 s, the
    /// AVFoundation stall age of 15 s is 1.8 s, the fetcher's default 30 s stall age is 3.6 s, the cache's 50 s pre-header
    /// window is 6.0 s and its 65 s idle timeout 7.8 s; the 20 : 15 ratio of engine timeout to asked age is the real one).
    /// With the system engine chosen explicitly and a body that never sends a byte, the engine's timeout is the one wait:
    /// the open ends with the server timeout text, on one engine start and one upstream request, without the direct route.
    @Test(.timeLimit(.minutes(1)), arguments: [false, true])
    func explicitAVFoundationSilentBodyEndsAfterOneWaitWithoutDirectRoute(headersFirst: Bool) async throws {
        let unit = 0.12
        let delivery = RawStatusLoopbackServer { _ in
            headersFirst ? .headersThenStall(statusLine: "HTTP/1.1 206 Partial Content", headers: Self.stalledHead, prefix: Data())
                         : .silent
        }
        defer { delivery.stop() }
        let deliveryURL = (try await delivery.start()).appendingPathComponent("cdn/AVSilent.mkv")
        let dav = Self.davServer(length: 1_048_576, etag: "stall-v1", deliveryURL: deliveryURL)
        defer { dav.stop() }
        let davOrigin = try await dav.start()
        let davURL = davOrigin.appendingPathComponent("Movies/AVSilent.mkv")
        let (cache, dir) = Self.makeCache("avsilent", transport: .live(playerIdleTimeout: 65 * unit, backgroundIdleTimeout: 65 * unit),
                                          preHeaderRetryWindow: 50 * unit, playerStallAge: 30 * unit)
        defer { try? FileManager.default.removeItem(at: dir) }

        try await withCoordinator(cache: cache) { coordinator in
            coordinator.drives = Self.registry(origin: davOrigin, id: "avsilent")
            coordinator.avFoundationStallAgeForOpen = 15 * unit
            var attempts: [URL] = []
            var engines: [FlayerEngineKind] = []
            coordinator.scriptedEngineOpen = { kind, media in
                engines.append(kind)
                attempts.append(media.url)
                var request = URLRequest(url: media.url)
                request.timeoutInterval = 20 * unit
                do { _ = try await Self.fetchOnce(request) }
                catch { throw FlayerError(category: .timeout, message: FL("等待媒体打开超时"), detail: "scripted engine reason", recoveries: [.retry, .switchEngine(.mpv)]) }
            }
            do {
                try await coordinator.open(.init(source: .url(davURL), autoplay: false, enginePreference: .avfoundation))
                Issue.record("Expected the timeout error")
            } catch let error as FlayerError {
                #expect(error.category == .timeout)
                #expect(error.message == FL("连接服务器超时"), "The server timeout, not the engine's own wait text: \(error.message)")
                #expect(error.detail == "scripted engine reason")
            }
            #expect(attempts.count == 1 && engines == [.avfoundation], "One engine start, no direct route: \(attempts.count)")
            #expect(attempts.first.map(RemoteCacheRouting.isCacheAddress) == true)
            #expect(delivery.requestCount() == 1, "One upstream body request")
            await coordinator.waitForRemoteCacheReleases()
            #expect(await cache.registrationCount() == 0)
        }
    }

    /// The shipped figures behind the test above (it injects scaled ones): after an AVFoundation timeout the
    /// coordinator asks with 15 s, which is under that engine's 20 s give-up and under the fetcher's 30 s default,
    /// and a coordinator that nobody configured uses exactly that value.
    @Test(.timeLimit(.minutes(1)))
    func productionAVFoundationStallAgeIsFifteenSecondsUnderTheEngineGiveUp() async throws {
        #expect(PlaybackCoordinator.avFoundationStallAge == 15)
        #expect(PlaybackCoordinator.avFoundationStallAge < 20, "Under the AVFoundation ready loop (1000 x 20 ms)")
        #expect(RemoteRangeFetcher.defaultPlayerStallAge == 30)
        #expect(PlaybackCoordinator.avFoundationStallAge < RemoteRangeFetcher.defaultPlayerStallAge)
        let (cache, dir) = Self.makeCache("avdefault", transport: .live(playerIdleTimeout: 1.5, backgroundIdleTimeout: 1.5))
        defer { try? FileManager.default.removeItem(at: dir) }
        try await withCoordinator(cache: cache) { coordinator in
            #expect(coordinator.avFoundationStallAgeForOpen == PlaybackCoordinator.avFoundationStallAge)
        }
    }

    /// Item A, fast failure: an engine failure long before `playerStallAge` is not a silent-server stall, so the
    /// direct route is still tried (a file that plays directly must not become unplayable because of the cache).
    @Test(.timeLimit(.minutes(1)))
    func fastEngineFailureBeforeStallAgeStillFallsBackToDirectRoute() async throws {
        let delivery = RawStatusLoopbackServer { request in
            if request.header("range") == "bytes=0-3" {
                return .reply(statusLine: "HTTP/1.1 206 Partial Content",
                              headers: [("Content-Type", "video/x-matroska"), ("Content-Range", "bytes 0-3/1048576"),
                                        ("Content-Length", "4"), ("Connection", "close")],
                              body: Data([0x1A, 0x45, 0xDF, 0xA3]))
            }
            return .headersThenStall(statusLine: "HTTP/1.1 206 Partial Content", headers: Self.stalledHead, prefix: Data())
        }
        defer { delivery.stop() }
        let deliveryURL = (try await delivery.start()).appendingPathComponent("cdn/Fast.mkv")
        let dav = Self.davServer(length: 1_048_576, etag: "stall-v1", deliveryURL: deliveryURL)
        defer { dav.stop() }
        let davOrigin = try await dav.start()
        let davURL = davOrigin.appendingPathComponent("Movies/Fast.mkv")
        let (cache, dir) = Self.makeCache("fast", transport: .live(playerIdleTimeout: 1.5, backgroundIdleTimeout: 1.5),
                                          preHeaderRetryWindow: 0.2, playerStallAge: 30)
        defer { try? FileManager.default.removeItem(at: dir) }

        try await withCoordinator(cache: cache) { coordinator in
            coordinator.drives = Self.registry(origin: davOrigin, id: "fast")
            var attempts: [URL] = []
            coordinator.scriptedEngineOpen = { _, media in
                attempts.append(media.url)
                guard attempts.count == 1 else { return }
                var request = URLRequest(url: media.url)
                request.timeoutInterval = 0.15
                _ = try? await Self.fetchOnce(request)
                throw FlayerError(category: .decoderFailure, message: "player could not open the stream")
            }
            try await coordinator.open(.init(source: .url(davURL), autoplay: false, enginePreference: .mpv))
            #expect(attempts.count == 2, "The fast failure must fall back to the direct route")
            #expect(attempts.first.map(RemoteCacheRouting.isCacheAddress) == true)
            #expect(attempts.last.map(RemoteCacheRouting.isCacheAddress) == false)
        }
    }

    /// Item B: a drive whose body ends empty, opened through the cache, costs ONE cache run request, no `bytes=0-3`
    /// body wait, no pre-direct body check, and exactly one post-failure confirmation GET (spec S12). The two body GETs
    /// are told apart by order against the engine's failure.
    @Test(.timeLimit(.minutes(1)))
    func noDataThroughCacheCostsOneCacheRunAndOneConfirmation() async throws {
        let log = EventLog()
        let delivery = RawStatusLoopbackServer { request in
            log.add("delivery GET \(request.header("range") ?? "-")")
            return .reply(statusLine: "HTTP/1.1 206 Partial Content",
                          headers: [("Content-Type", "video/x-matroska"), ("Content-Range", "bytes 0-65535/65536"),
                                    ("Content-Length", "65536"), ("ETag", "\"nodata-b\""), ("Accept-Ranges", "bytes"),
                                    ("Connection", "close")],
                          body: Data())
        }
        defer { delivery.stop() }
        let deliveryURL = (try await delivery.start()).appendingPathComponent("cdn/B.mkv")
        let dav = Self.davServer(length: 65_536, etag: "nodata-b", deliveryURL: deliveryURL) { request in
            log.add("dav GET \(request.header("range") ?? "-")")
        }
        defer { dav.stop() }
        let davOrigin = try await dav.start()
        let davURL = davOrigin.appendingPathComponent("Movies/B.mkv")
        let (cache, dir) = Self.makeCache("nodata")
        defer { try? FileManager.default.removeItem(at: dir) }

        try await withCoordinator(cache: cache) { coordinator in
            coordinator.drives = Self.registry(origin: davOrigin, id: "nodata-b")
            var starts = 0
            coordinator.scriptedEngineOpen = { _, media in
                starts += 1
                var request = URLRequest(url: media.url)
                request.setValue("bytes=0-", forHTTPHeaderField: "Range")
                let data = (try? await Self.fetchOnce(request))?.0
                log.add("engine failed")
                if (data?.count ?? 0) < 4 { throw FlayerError(category: .decoderFailure, message: "empty stream") }
            }
            do {
                try await coordinator.open(.init(source: .url(davURL), autoplay: false, enginePreference: .mpv))
                Issue.record("Expected the no-data failure")
            } catch let error as FlayerError {
                #expect(DriveFileBodyFailure.isBodyFailure(error))
            }
            #expect(starts == 1)
            let events = log.snapshot()
            let deliveryGets = events.filter { $0.hasPrefix("delivery GET") }
            #expect(deliveryGets.count == 2, "One cache run plus one confirmation, nothing else: \(events)")
            // The probe's own header-only request to the drive (it is answered with a redirect and never followed for the body)
            // is the only `bytes=0-3` request; none reaches the delivery host, so no body wait and no pre-direct check ran.
            #expect(!deliveryGets.contains("delivery GET bytes=0-3"), "No probe body wait, no pre-direct body check: \(events)")
            #expect(events.filter { $0.hasPrefix("dav GET") }.count == 1, "Only the probe asks the drive itself: \(events)")
            // Order tells the two body GETs apart: the cache run starts the sequence, the confirmation follows the engine failure.
            let firstGet = events.firstIndex { $0.hasPrefix("delivery GET") }
            let failed = events.firstIndex(of: "engine failed")
            let lastGet = events.lastIndex { $0.hasPrefix("delivery GET") }
            #expect(firstGet != nil && failed != nil && lastGet != nil)
            if let firstGet, let failed, let lastGet {
                #expect(firstGet < failed && failed < lastGet, "cache run, engine failure, then the confirmation: \(events)")
            }
        }
    }

    /// Item C (scaled 1/25 since fix round 3, with the order 25 < 30 < 41 < 50 < 60 < 65 kept: first byte at 25 s and 41 s
    /// become 1.0 s and 1.64 s; the 30 s stall age is 1.2 s; mpv's 60 s network-timeout is the engine's 2.4 s fetch
    /// timeout; the cache's 50 s pre-header window is 2.15 s and its 65 s idle timeout 2.9 s, both stretched a little
    /// so each stays at least 0.5 s clear of the later first byte or of the engine's give-up). A merely slow drive opens through the coordinator with ONE upstream request that stays open,
    /// and the stall signal does not trip.
    @Test(.timeLimit(.minutes(1)), arguments: [1.0, 1.64])
    func slowDriveFirstByteOpensWithOneRequestAndNoStall(firstByteAfter: Double) async throws {
        let payload = RemoteCacheWiringTests.payload(0xC27, count: 64 * Self.kib)
        let log = EventLog()
        let delivery = RawStatusLoopbackServer { request in
            log.add("delivery GET \(request.header("range") ?? "-")")
            return .delayedReply(after: firstByteAfter, statusLine: "HTTP/1.1 206 Partial Content",
                                 headers: [("Content-Type", "video/x-matroska"),
                                           ("Content-Range", "bytes 0-65535/65536"), ("Content-Length", "65536"),
                                           ("ETag", "\"slow-v1\""), ("Accept-Ranges", "bytes")],
                                 body: payload)
        }
        defer { delivery.stop() }
        let deliveryURL = (try await delivery.start()).appendingPathComponent("cdn/Slow.mkv")
        let dav = Self.davServer(length: 65_536, etag: "slow-v1", deliveryURL: deliveryURL)
        defer { dav.stop() }
        let davOrigin = try await dav.start()
        let davURL = davOrigin.appendingPathComponent("Movies/Slow.mkv")
        let (cache, dir) = Self.makeCache("slow", transport: .live(playerIdleTimeout: 2.9, backgroundIdleTimeout: 2.9),
                                          preHeaderRetryWindow: 2.15, playerStallAge: 1.2)
        defer { try? FileManager.default.removeItem(at: dir) }

        try await withCoordinator(cache: cache) { coordinator in
            coordinator.drives = Self.registry(origin: davOrigin, id: "slow")
            var attempts: [URL] = []
            var received = Data()
            var stalledAfterRead = true
            coordinator.scriptedEngineOpen = { _, media in
                attempts.append(media.url)
                var request = URLRequest(url: media.url)
                request.timeoutInterval = 2.4
                request.setValue("bytes=0-", forHTTPHeaderField: "Range")
                received = try await Self.fetchOnce(request).0
                stalledAfterRead = await cache.stalledAwaitingFirstByte(for: media.url)
            }
            try await coordinator.open(.init(source: .url(davURL), autoplay: false, enginePreference: .mpv))
            #expect(attempts.count == 1 && RemoteCacheRouting.isCacheAddress(attempts[0]))
            #expect(received == payload)
            #expect(stalledAfterRead == false, "A slow first byte must not trip the stall signal")
            #expect(delivery.requestCount() == 1, "One upstream request: \(log.snapshot())")
        }
    }

    /// Item D: the seek-bar picture gate reads the store's committed blocks only. A player run streams 1.5 blocks and
    /// then the origin stalls: block 0 is committed, the half block 1 lives only in the run's memory.
    /// (10 blocks of 64 KiB, so one block is 10 % of the duration.)
    @Test(.timeLimit(.minutes(1)))
    func thumbnailGateSeesCommittedBlocksOfAStreamedRunButNotItsPartialBlock() async throws {
        let blockSize = 64 * Self.kib
        let total = 10 * blockSize
        let payload = RemoteCacheWiringTests.payload(0xD27, count: total)
        let delivery = RawStatusLoopbackServer { request in
            let spec = (request.header("range") ?? "bytes=0-").dropFirst("bytes=".count).split(separator: "-", omittingEmptySubsequences: false)
            let start = Int(spec.first ?? "0") ?? 0
            let end = spec.count > 1 ? (Int(spec[1]) ?? total - 1) : total - 1
            let head: [(String, String)] = [("Content-Type", "video/x-matroska"), ("ETag", "\"thumb-v1\""), ("Accept-Ranges", "bytes"),
                                            ("Content-Range", "bytes \(start)-\(end)/\(total)"), ("Content-Length", "\(end - start + 1)")]
            if start == 0 && end == total - 1 {
                return .headersThenStall(statusLine: "HTTP/1.1 206 Partial Content", headers: head,
                                         prefix: payload.prefix(blockSize + blockSize / 2))
            }
            return .reply(statusLine: "HTTP/1.1 206 Partial Content", headers: head + [("Connection", "close")],
                          body: payload.subdata(in: start..<(end + 1)))
        }
        defer { delivery.stop() }
        let deliveryURL = (try await delivery.start()).appendingPathComponent("cdn/Thumb.mkv")
        let dav = Self.davServer(length: total, etag: "thumb-v1", deliveryURL: deliveryURL)
        defer { dav.stop() }
        let davOrigin = try await dav.start()
        let davURL = davOrigin.appendingPathComponent("Movies/Thumb.mkv")
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("FlayerCombine-thumb-\(UUID())", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let cache = RemoteMediaCache(root: dir, enabled: true, capacity: 4 * Int64(Self.mib), blockSize: Int64(blockSize),
                                     minimumFreeSpace: 1024)

        let streamed = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
        let receiver = ThumbnailBodyReceiver(target: blockSize + blockSize / 2, ready: streamed.continuation)
        let session = URLSession(configuration: .ephemeral, delegate: receiver, delegateQueue: nil)
        defer { session.invalidateAndCancel() }

        try await withCoordinator(cache: cache) { coordinator in
            var readerTask: URLSessionDataTask?
            defer { readerTask?.cancel() }
            coordinator.drives = Self.registry(origin: davOrigin, id: "thumb")
            let generatorCalls = OSAllocatedUnfairLock(initialState: 0)
            coordinator.thumbnails = PlaybackThumbnailService(generate: { _, _, _ in
                generatorCalls.withLock { $0 += 1 }
                let ctx = CGContext(data: nil, width: 4, height: 4, bitsPerComponent: 8, bytesPerRow: 16,
                                    space: CGColorSpaceCreateDeviceRGB(),
                                    bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
                return ctx.makeImage()
            })
            coordinator.scriptedEngineOpen = { _, media in
                var request = URLRequest(url: media.url)
                request.setValue("bytes=0-", forHTTPHeaderField: "Range")
                request.timeoutInterval = 30
                readerTask = session.dataTask(with: request)
                readerTask?.resume()
            }
            try await coordinator.open(.init(source: .url(davURL), autoplay: false, enginePreference: .mpv))
            let route = try #require(coordinator.remoteCacheRoute)
            coordinator.model.duration = 100.0
            var iterator = streamed.stream.makeAsyncIterator()
            _ = try #require(await iterator.next(), "Player must receive 1.5 blocks before checking thumbnails")
            #expect(await route.cache.prefetch(Int64(9 * blockSize)..<Int64(total), for: route.identity))
            let covered = await route.cache.coveredRanges(for: route.identity)
            #expect(covered == [0..<Int64(blockSize), Int64(9 * blockSize)..<Int64(total)], "Only whole blocks are committed: \(covered)")

            #expect(await coordinator.thumbnail(at: 5.0, maxPixelWidth: 160) != nil)
            #expect(generatorCalls.withLock { $0 } == 1, "Inside the committed block 0 of the streamed run")
            #expect(await coordinator.thumbnail(at: 12.0, maxPixelWidth: 160) == nil)
            #expect(generatorCalls.withLock { $0 } == 1, "Inside the uncommitted partial block 1 no generator call")
        }
    }

    // MARK: - Helpers

    /// Both callbacks run on URLSession's private serial delegate queue. Only count; do not close at the threshold.
    private final class ThumbnailBodyReceiver: NSObject, URLSessionDataDelegate {
        private let target: Int
        private let ready: AsyncStream<Void>.Continuation
        private let received = OSAllocatedUnfairLock(initialState: 0)

        init(target: Int, ready: AsyncStream<Void>.Continuation) {
            self.target = target
            self.ready = ready
        }

        func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
            let crossed = received.withLock { count in
                guard count < target else { return false }
                count += data.count
                return count >= target
            }
            if crossed { ready.yield(()) }
        }

        func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
            ready.finish()
        }
    }

    private static func fetchOnce(_ url: URL) async throws -> (Data, URLResponse) {
        try await fetchOnce(URLRequest(url: url))
    }

    private static func fetchOnce(_ request: URLRequest) async throws -> (Data, URLResponse) {
        let session = URLSession(configuration: .ephemeral)
        defer { session.invalidateAndCancel() }
        return try await session.data(for: request)
    }

    @MainActor
    private func withCoordinator(cache: RemoteMediaCache, _ body: @MainActor (PlaybackCoordinator) async throws -> Void) async throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("FlayerRetryCoord-\(UUID())", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let defaults = TemporaryDefaults.make()
        let config = PlaybackCoordinatorConfiguration(softwareRendering: true, audioEnabled: false,
                                                      persistHistory: true, playbackRangeStorageURL: nil)
        let library = MediaLibrary(databaseURL: dir.appendingPathComponent("library.sqlite"))
        let coordinator = PlaybackCoordinator(configuration: config,
                                              playlist: PlaylistStore(fileURL: dir.appendingPathComponent("playlist.json"),
                                                                      defaults: defaults),
                                              library: library, commandDefaults: defaults,
                                              installsCommandRuntime: false)
        coordinator.remoteCache = cache
        coordinator.transcriptCache = FlayerTranscriptCache(
            directory: dir.appendingPathComponent("Transcripts", isDirectory: true),
            translationDirectory: dir.appendingPathComponent("Translated", isDirectory: true),
            writesLegacyCache: { false }
        )
        defer { library.close() }
        do { try await body(coordinator) }
        catch {
            await coordinator.waitForRemoteCacheReleases()
            await coordinator.shutdown()
            throw error
        }
        await coordinator.waitForRemoteCacheReleases()
        await coordinator.shutdown()
    }

    private final class StepTime: @unchecked Sendable {
        private let lock = NSLock()
        private var current: TimeInterval
        init(_ initial: [TimeInterval]) { current = initial.first ?? 0 }
        func read() -> TimeInterval { lock.withLock { current } }
        func advance(to next: TimeInterval) { lock.withLock { current = next } }
    }

    /// Loopback server for M2 short idle-timeout test: serves full ranged responses continuously and
    /// notifies when the first request's TCP connection is closed by the client's transport timeout.
    private final class IdleDropLoopbackServer: @unchecked Sendable {
        private let payload: Data
        private let etag: String
        private let queue = DispatchQueue(label: "Flayer.Tests.IdleDropLoopbackServer")
        private let lock = NSLock()
        private var listener: NWListener?
        private var stopped = false
        private var connections: [ObjectIdentifier: NWConnection] = [:]
        private var connectionsByIndex: [Int: NWConnection] = [:]
        private var starts: [Int64] = []
        private var closedIndices: Set<Int> = []
        private var closeWaiters: [Int: [CheckedContinuation<Void, Never>]] = [:]

        init(payload: Data, etag: String) {
            self.payload = payload
            self.etag = etag
        }

        deinit { stop() }

        func requestStarts() -> [Int64] { lock.withLock { starts } }

        func dropConnection(ofIndex index: Int) {
            let conn = lock.withLock { connectionsByIndex.removeValue(forKey: index) }
            if let conn { markClosed(index, connection: conn) }
        }

        func waitForClose(ofIndex index: Int, maxWait: Duration) async -> Bool {
            await withTaskGroup(of: Bool.self) { group in
                group.addTask {
                    await withCheckedContinuation { continuation in
                        let alreadyClosed: Bool = self.lock.withLock {
                            if self.closedIndices.contains(index) || self.stopped { return true }
                            self.closeWaiters[index, default: []].append(continuation)
                            return false
                        }
                        if alreadyClosed { continuation.resume() }
                    }
                    return true
                }
                group.addTask {
                    try? await Task.sleep(for: maxWait)
                    return false
                }
                let result = await group.next() ?? false
                group.cancelAll()
                return result
            }
        }

        func start() async throws -> URL {
            let (created, port) = try await RemoteCacheWiringTests.startNonEphemeralListener(on: queue) { [weak self] connection in
                self?.accept(connection)
            }
            let shouldCancel = lock.withLock { () -> Bool in
                if stopped { return true }
                listener = created
                return false
            }
            if shouldCancel { created.cancel(); throw CancellationError() }
            return URL(string: "http://127.0.0.1:\(port)")!
        }

        func stop() {
            let (active, open, waiters) = lock.withLock { () -> (NWListener?, [NWConnection], [CheckedContinuation<Void, Never>]) in
                stopped = true
                let active = listener; listener = nil
                let open = Array(connections.values)
                connections.removeAll()
                let w = closeWaiters.values.flatMap { $0 }
                closeWaiters.removeAll()
                return (active, open, w)
            }
            active?.cancel()
            open.forEach { $0.cancel() }
            waiters.forEach { $0.resume() }
        }

        private func accept(_ connection: NWConnection) {
            let key = ObjectIdentifier(connection)
            if lock.withLock({ if stopped { return true }; connections[key] = connection; return false }) {
                connection.cancel()
                return
            }
            connection.start(queue: queue)
            receive(connection, pending: Data())
        }

        private func receive(_ connection: NWConnection, pending: Data) {
            connection.receive(minimumIncompleteLength: 1, maximumLength: 16 * 1024) { [weak self] chunk, _, end, error in
                guard let self, error == nil else { connection.cancel(); return }
                let data = pending + (chunk ?? Data())
                if let request = LoopbackHTTPServer.parse(data) {
                    self.handle(request, on: connection)
                } else if !end, data.count < 16 * 1024 {
                    self.receive(connection, pending: data)
                } else {
                    connection.cancel()
                }
            }
        }

        private func handle(_ request: LoopbackHTTPServer.Request, on connection: NWConnection) {
            let range = request.header("range").flatMap { LoopbackHTTPServer.byteRange($0, length: payload.count) }
            let span = range ?? 0..<payload.count
            let index = lock.withLock { () -> Int in
                let idx = starts.count
                starts.append(Int64(span.lowerBound))
                connectionsByIndex[idx] = connection
                return idx
            }
            connection.stateUpdateHandler = { [weak self] state in
                if case .failed = state { self?.markClosed(index, connection: connection) }
                else if case .cancelled = state { self?.markClosed(index, connection: connection) }
            }
            connection.receive(minimumIncompleteLength: 1, maximumLength: 1) { [weak self] _, _, done, err in
                if done || err != nil { self?.markClosed(index, connection: connection) }
            }
            let head = "HTTP/1.1 206 Partial Content\r\nContent-Range: bytes \(span.lowerBound)-\(span.upperBound - 1)/\(payload.count)\r\n" +
                "Content-Length: \(span.count)\r\nAccept-Ranges: bytes\r\nETag: \(etag)\r\n" +
                "Content-Type: video/x-matroska\r\nConnection: close\r\n\r\n"
            connection.send(content: Data(head.utf8), completion: .contentProcessed { [weak self] error in
                guard let self, error == nil else {
                    self?.markClosed(index, connection: connection)
                    return
                }
                self.sendChunk(from: span.lowerBound, end: span.upperBound, index: index, on: connection)
            })
        }

        private func sendChunk(from cursor: Int, end: Int, index: Int, on connection: NWConnection) {
            guard !lock.withLock({ stopped || closedIndices.contains(index) }) else { return }
            guard cursor < end else {
                markClosed(index, connection: connection)
                return
            }
            let next = min(end, cursor + 64 * 1024)
            let isLast = next >= end
            let chunk = payload.subdata(in: cursor..<next)
            let context: NWConnection.ContentContext = isLast ? .finalMessage : .defaultMessage
            connection.send(content: chunk, contentContext: context, isComplete: true,
                            completion: .contentProcessed { [weak self] error in
                guard let self else { return }
                if error != nil || isLast {
                    self.markClosed(index, connection: connection)
                    return
                }
                self.sendChunk(from: next, end: end, index: index, on: connection)
            })
        }

        private func markClosed(_ index: Int, connection: NWConnection) {
            let key = ObjectIdentifier(connection)
            let waiters = lock.withLock { () -> [CheckedContinuation<Void, Never>] in
                connections.removeValue(forKey: key)
                closedIndices.insert(index)
                return closeWaiters.removeValue(forKey: index) ?? []
            }
            connection.cancel()
            waiters.forEach { $0.resume() }
        }
    }

    /// Minimal raw loopback HTTP server supporting either immediate replies or silent (black-hole) stalls.
    private final class RawStatusLoopbackServer: @unchecked Sendable {
        enum Action: Sendable {
            case reply(statusLine: String, headers: [(String, String)], body: Data)
            case headersThenStall(statusLine: String, headers: [(String, String)], prefix: Data)
            case silent
            /// Sends status line, headers and body in one write after `after` seconds and keeps the connection open.
            case delayedReply(after: TimeInterval, statusLine: String, headers: [(String, String)], body: Data)
        }

        private let handler: @Sendable (LoopbackHTTPServer.Request) -> Action
        private let queue = DispatchQueue(label: "Flayer.Tests.RawStatusLoopbackServer")
        private let lock = NSLock()
        private var listener: NWListener?
        private var stopped = false
        private var connections: [ObjectIdentifier: NWConnection] = [:]
        private var count = 0

        init(handler: @escaping @Sendable (LoopbackHTTPServer.Request) -> Action) {
            self.handler = handler
        }

        deinit { stop() }

        func requestCount() -> Int { lock.withLock { count } }
        func clearCount() { lock.withLock { count = 0 } }

        func start() async throws -> URL {
            let (created, port) = try await RemoteCacheWiringTests.startNonEphemeralListener(on: queue) { [weak self] connection in
                self?.accept(connection)
            }
            let shouldCancel = lock.withLock { () -> Bool in
                if stopped { return true }
                listener = created
                return false
            }
            if shouldCancel { created.cancel(); throw CancellationError() }
            return URL(string: "http://127.0.0.1:\(port)")!
        }

        func stop() {
            let (active, open) = lock.withLock { () -> (NWListener?, [NWConnection]) in
                stopped = true
                let active = listener; listener = nil
                let open = Array(connections.values)
                connections.removeAll()
                return (active, open)
            }
            active?.cancel()
            open.forEach { $0.cancel() }
        }

        private func accept(_ connection: NWConnection) {
            let key = ObjectIdentifier(connection)
            if lock.withLock({ if stopped { return true }; connections[key] = connection; return false }) {
                connection.cancel()
                return
            }
            connection.stateUpdateHandler = { [weak self] state in
                if case .cancelled = state { _ = self?.lock.withLock { self?.connections.removeValue(forKey: key) } }
                else if case .failed = state { _ = self?.lock.withLock { self?.connections.removeValue(forKey: key) } }
            }
            connection.start(queue: queue)
            receive(connection, pending: Data())
        }

        private func receive(_ connection: NWConnection, pending: Data) {
            connection.receive(minimumIncompleteLength: 1, maximumLength: 16 * 1024) { [weak self] chunk, _, end, error in
                guard let self, error == nil else { connection.cancel(); return }
                let data = pending + (chunk ?? Data())
                if let request = LoopbackHTTPServer.parse(data) {
                    self.lock.withLock { self.count += 1 }
                    switch self.handler(request) {
                    case .silent:
                        // Hold the TCP connection open with zero response bytes until client times out.
                        break
                    case .headersThenStall(let statusLine, let headers, let prefix):
                        var head = "\(statusLine)\r\n"
                        for (name, value) in headers { head += "\(name): \(value)\r\n" }
                        head += "\r\n"
                        // Send headers first, then prefix, and keep the connection open silently until timeout.
                        connection.send(content: Data(head.utf8), completion: .contentProcessed { error in
                            guard error == nil else { return }
                            connection.send(content: prefix, completion: .contentProcessed { _ in })
                        })
                    case .delayedReply(let after, let statusLine, let headers, let body):
                        var head = "\(statusLine)\r\n"
                        for (name, value) in headers { head += "\(name): \(value)\r\n" }
                        head += "\r\n"
                        var wire = Data(head.utf8)
                        wire.append(body)
                        self.queue.asyncAfter(deadline: .now() + after) {
                            connection.send(content: wire, completion: .contentProcessed { _ in })
                        }
                    case .reply(let statusLine, let headers, let body):
                        var head = "\(statusLine)\r\n"
                        for (name, value) in headers { head += "\(name): \(value)\r\n" }
                        head += "\r\n"
                        var wire = Data(head.utf8)
                        wire.append(body)
                        connection.send(content: wire, contentContext: .finalMessage, isComplete: true,
                                        completion: .contentProcessed { _ in
                            connection.cancel()
                        })
                    }
                } else if !end, data.count < 16 * 1024 {
                    self.receive(connection, pending: data)
                } else {
                    connection.cancel()
                }
            }
        }
    }
}
