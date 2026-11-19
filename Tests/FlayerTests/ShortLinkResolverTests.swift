import Foundation
import os
import Testing
@testable import Flayer

private actor ScriptedTransport: LinkRedirectTransport {
    private var script: [String: (status: Int, location: String?)]
    private(set) var requested: [String] = []
    init(_ script: [String: (status: Int, location: String?)]) { self.script = script }
    func request(_ url: URL) async throws -> (status: Int, location: String?) {
        requested.append(url.absoluteString)
        guard let answer = script[url.absoluteString] else { throw URLError(.cannotConnectToHost) }
        return answer
    }
}

private extension ShortLinkResolver {
    // Use a frozen clock for every scripted redirect test.
    init(transport: ScriptedTransport) {
        self.init(transport: transport, now: { .distantPast }, sleep: sleepUntilCancelled)
    }
}

private let sleepUntilCancelled: @Sendable (TimeInterval) async throws -> Void = { _ in
    await suspendUntilCancelled()
    throw CancellationError()
}

private func suspendUntilCancelled() async {
    let (stream, continuation) = AsyncStream<Void>.makeStream()
    defer { continuation.finish() }
    var iterator = stream.makeAsyncIterator()
    _ = await iterator.next()
}

private struct SuspendingTransport: LinkRedirectTransport {
    func request(_ url: URL) async throws -> (status: Int, location: String?) {
        await suspendUntilCancelled()
        throw CancellationError()
    }
}

@Suite("Short links")
struct ShortLinkResolverTests {
    @Test func aBilibiliShortLinkLeadsToTheCleanedVideoPage() async throws {
        let transport = ScriptedTransport(["https://b23.tv/Ab12CdE": (302, "https://www.bilibili.com/video/BV1Ab4y1c7De/?p=2&share_source=copy_web&vd_source=q&spm_id_from=333")])
        let page = try await ShortLinkResolver(transport: transport).resolve(URL(string: "https://b23.tv/Ab12CdE")!)
        #expect(page.absoluteString == "https://www.bilibili.com/video/BV1Ab4y1c7De/?p=2")
        #expect(LinkClassifier.classify(page) == .videoPage("bilibili"))
        #expect(await transport.requested == ["https://b23.tv/Ab12CdE"], "One request: the redirect target is not fetched")
    }

    @Test func aDouyinShortLinkLeadsToTheSharePage() async throws {
        let transport = ScriptedTransport(["https://v.douyin.com/AbCdEfG/": (302, "https://www.iesdouyin.com/share/video/7300000000000000001/?region=CN&mid=77&u_code=x")])
        let page = try await ShortLinkResolver(transport: transport).resolve(URL(string: "https://v.douyin.com/AbCdEfG/")!)
        #expect(LinkClassifier.classify(page) == .videoPage("douyin"))
        #expect(!page.absoluteString.contains("mid="))
    }

    @Test func aRedirectToAnotherSiteIsRefused() async {
        let transport = ScriptedTransport(["https://b23.tv/Ab12CdE": (302, "https://evil.example.com/video/BV1Ab4y1c7De")])
        await #expect(throws: LiveResolverError.redirectNotAllowed) { try await ShortLinkResolver(transport: transport).resolve(URL(string: "https://b23.tv/Ab12CdE")!) }
        // Another platform's domain is foreign too.
        let other = ScriptedTransport(["https://b23.tv/Ab12CdE": (302, "https://www.youtube.com/watch?v=dQw4w9WgXcQ")])
        await #expect(throws: LiveResolverError.redirectNotAllowed) { try await ShortLinkResolver(transport: other).resolve(URL(string: "https://b23.tv/Ab12CdE")!) }
        // A look-alike host is foreign.
        let lookalike = ScriptedTransport(["https://b23.tv/Ab12CdE": (302, "https://www.bilibili.com.evil.example/video/BV1Ab4y1c7De")])
        await #expect(throws: LiveResolverError.redirectNotAllowed) { try await ShortLinkResolver(transport: lookalike).resolve(URL(string: "https://b23.tv/Ab12CdE")!) }
        // A private address is refused by the URL policy before the platform check.
        let local = ScriptedTransport(["https://b23.tv/Ab12CdE": (302, "http://127.0.0.1/x")])
        await #expect(throws: LiveResolverError.shortLinkFailed) { try await ShortLinkResolver(transport: local).resolve(URL(string: "https://b23.tv/Ab12CdE")!) }
    }

    @Test func aChainStaysInsideThePlatformAndIsBounded() async throws {
        let transport = ScriptedTransport(["https://b23.tv/a": (301, "https://b23.tv/b"), "https://b23.tv/b": (302, "//www.bilibili.com/video/BV1Ab4y1c7De")])
        // A protocol-relative Location resolves against the current address; its host is the platform's own.
        let page = try await ShortLinkResolver(transport: transport).resolve(URL(string: "https://b23.tv/a")!)
        #expect(page.absoluteString == "https://www.bilibili.com/video/BV1Ab4y1c7De")
        // An endless loop ends after the hop limit.
        let loop = ScriptedTransport(["https://b23.tv/a": (302, "https://b23.tv/a")])
        await #expect(throws: LiveResolverError.shortLinkFailed) { try await ShortLinkResolver(transport: loop).resolve(URL(string: "https://b23.tv/a")!) }
        #expect(await loop.requested.count <= ShortLinkResolver.maximumHops + 1)
    }

    @Test func deadlineRaceTimesOutASuspendingRequest() async {
        // The injected sleep is what ends the race: it returns at once and records what it was asked to wait for.
        let asked = OSAllocatedUnfairLock(initialState: [TimeInterval]())
        let resolver = ShortLinkResolver(transport: SuspendingTransport(), now: { .distantPast },
                                         sleep: { remaining in asked.withLock { $0.append(remaining) } })
        await #expect(throws: LiveResolverError.timedOut) {
            try await resolver.resolve(URL(string: "https://b23.tv/a")!)
        }
        // With the frozen clock the whole timeout (8 s) is still remaining when the request starts.
        let calls = asked.withLock { $0 }
        #expect(calls.count == 1 && abs((calls.first ?? 0) - resolver.timeout) < 0.001,
                "Expected exactly one injected sleep, for the full timeout (asked: \(calls))")
    }

    @Test func expiredDeadlinePreventsTheFirstRequest() async {
        let transport = ScriptedTransport([:])
        let clock = OSAllocatedUnfairLock(initialState: Date.distantPast)
        let resolver = ShortLinkResolver(transport: transport, now: {
            clock.withLock { time in
                let current = time
                time = .distantFuture
                return current
            }
        }, sleep: sleepUntilCancelled)
        await #expect(throws: LiveResolverError.timedOut) {
            try await resolver.resolve(URL(string: "https://b23.tv/a")!)
        }
        #expect(await transport.requested.isEmpty)
    }

    @Test func aLinkThatDoesNotRedirectOrCannotBeReachedFails() async {
        let transport = ScriptedTransport(["https://b23.tv/a": (200, nil), "https://b23.tv/c": (302, nil)])
        await #expect(throws: LiveResolverError.shortLinkFailed) { try await ShortLinkResolver(transport: transport).resolve(URL(string: "https://b23.tv/a")!) }
        await #expect(throws: LiveResolverError.shortLinkFailed) { try await ShortLinkResolver(transport: transport).resolve(URL(string: "https://b23.tv/c")!) }
        await #expect(throws: LiveResolverError.shortLinkFailed) { try await ShortLinkResolver(transport: transport).resolve(URL(string: "https://b23.tv/unreachable")!) }
    }

    @Test func otherAddressesAreNotRequested() async throws {
        let transport = ScriptedTransport([:])
        let direct = URL(string: "https://www.bilibili.com/video/BV1Ab4y1c7De")!
        #expect(try await ShortLinkResolver(transport: transport).resolve(direct) == direct)
        let outside = URL(string: "https://example.com/a")!
        #expect(try await ShortLinkResolver(transport: transport).resolve(outside) == outside)
        #expect(await transport.requested.isEmpty)
    }

    @Test func theResolverNeverSendsCookies() {
        // The transport protocol carries a URL only: there is no way to hand it cookies or headers, and
        // the real transport builds its own session without cookie storage.
        let source = try? String(contentsOf: URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Sources/Flayer/Media/Live/LinkShortResolver.swift"), encoding: .utf8)
        #expect(source?.contains("httpCookieStorage = nil") == true && source?.contains("httpShouldHandleCookies = false") == true)
    }

    @Test func theShortLinkMessagesReadAsEnglish() {
        FlayerL10n.$override.withValue(.en) {
            #expect(!FlayerLocalizationTests.hasCJK(LiveResolverError.redirectNotAllowed.localizedDescription + LiveResolverError.shortLinkFailed.localizedDescription))
        }
    }
}
