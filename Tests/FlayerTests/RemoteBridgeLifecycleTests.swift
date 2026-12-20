import Foundation
import Network
import Testing
import os
@testable import Flayer

#if DEBUG
@Suite("Bridge lifecycle regressions", .serialized, .timeLimit(.minutes(1)))
struct RemoteBridgeLifecycleTests {
    private let urlA = URL(string: "https://media.invalid/a")!
    private let urlB = URL(string: "https://media.invalid/b")!

    private func makeFetcher(_ wire: @escaping @Sendable (URLRequest) async throws -> RemoteCacheHTTPExchange) -> RemoteRangeFetcher {
        let store = RemoteByteStore(root: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString))
        return RemoteRangeFetcher(identity: .directURL(urlA, totalLength: nil, validator: nil),
                                  store: store, transport: RemoteCacheHTTPTransport(send: wire))
    }

    private static func reply(_ request: URLRequest, _ status: Int) -> RemoteCacheHTTPExchange {
        RemoteCacheHTTPExchange(response: HTTPURLResponse(url: request.url!, statusCode: status,
                                                           httpVersion: "HTTP/1.1", headerFields: [:])!,
                                next: { nil }, cancel: {})
    }

    @Test func completedRenewalIsNotReplayedAfterURLRotatesBack() async throws {
        let counts = OSAllocatedUnfairLock(initialState: (requests: 0, renewals: 0))
        let a = urlA, b = urlB
        let fetcher = makeFetcher { request in
            let n = counts.withLock { $0.requests += 1; return $0.requests }
            return Self.reply(request, n.isMultiple(of: 2) ? 200 : 403)
        }
        for _ in 0..<4 {
            let reader = await fetcher.beginReader(upstream: .init(url: a), refresh: {
                counts.withLock { $0.renewals += 1; return .init(url: $0.renewals.isMultiple(of: 2) ? a : b) }
            }, persistent: false)
            let response = try await fetcher.open(reader, method: "HEAD", rangeHeader: nil, range: nil)
            #expect(response.status == 200)
            await fetcher.endReader(reader)
        }
        #expect(counts.withLock { $0.renewals } == 4)
        #expect(counts.withLock { $0.requests } == 8)
    }

    @Test func cancellingOneAwaiterLeavesTheOtherRenewalIntact() async throws {
        let entered = OSAllocatedUnfairLock(initialState: (requests: 0, refreshes: 0, cancelled: false))
        let signal = AsyncStream<Void>.makeStream()
        let a = urlA, b = urlB
        let fetcher = makeFetcher { request in
            entered.withLock { $0.requests += 1 }
            return Self.reply(request, request.url == a ? 403 : 200)
        }
        let renewal: RemoteRangeFetcher.Refresh = {
            entered.withLock { $0.refreshes += 1 }
            for await _ in signal.stream { break }
            try Task.checkCancellation()
            return .init(url: b)
        }
        defer { signal.continuation.finish() }
        let one = await fetcher.beginReader(upstream: .init(url: a), refresh: renewal, persistent: false)
        let two = await fetcher.beginReader(upstream: .init(url: a), refresh: renewal, persistent: false)
        let first = Task {
            do { _ = try await fetcher.open(one, method: "HEAD", rangeHeader: nil, range: nil) }
            catch is CancellationError { entered.withLock { $0.cancelled = true } }
        }
        let second = Task { try await fetcher.open(two, method: "HEAD", rangeHeader: nil, range: nil) }
        let enterDeadline = ContinuousClock.now + .seconds(2)
        while await fetcher.renewalWaiterCountForTesting != 2 && ContinuousClock.now < enterDeadline {
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(await fetcher.renewalWaiterCountForTesting == 2)
        first.cancel()
        let leaveDeadline = ContinuousClock.now + .seconds(1)
        while !entered.withLock({ $0.cancelled }) && ContinuousClock.now < leaveDeadline { try await Task.sleep(for: .milliseconds(5)) }
        #expect(entered.withLock { $0.cancelled })
        signal.continuation.yield(())
        try await first.value
        #expect(try await second.value.status == 200)
        #expect(entered.withLock { $0.refreshes } == 1)
        await fetcher.endReader(one)
        await fetcher.endReader(two)
    }

    @Test func transientListenerWaitPreservesRoutesAndRegistrationsCanLeave() async throws {
        let server = RemoteCacheHTTPServer(listenPort: SyntheticFixturePorts.nextIndependentProxy(), readinessTimeout: .milliseconds(150))
        let existing = try #require(await server.register(fileExtension: "mp4") { _, _ in })
        server.simulateReadinessForTesting(waiting: true)
        let waiting = Task { await server.register(fileExtension: "mp4") { _, _ in } }
        let limit = ContinuousClock.now + .seconds(1)
        while server.pendingRegistrationCountForTesting == 0 && ContinuousClock.now < limit { try await Task.sleep(for: .milliseconds(2)) }
        waiting.cancel()
        #expect(await waiting.value == nil)
        #expect(await server.register(fileExtension: "mp4") { _, _ in } == nil)
        #expect(server.routeCount == 1 && server.isLocalRoute(existing))
        server.simulateReadinessForTesting(waiting: false)
        let next = try #require(await server.register(fileExtension: "mp4") { _, _ in })
        #expect(next.port == existing.port && server.routeCount == 2)
        await server.unregister(existing)
        await server.unregister(next)
        #expect(server.routeCount == 0)
    }
}
#endif
