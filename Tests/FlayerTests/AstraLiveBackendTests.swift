import Foundation
import Testing
@testable import Flayer

private final class AstraLiveProtocol: URLProtocol, @unchecked Sendable {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        let url = request.url!
        var fields: [String: String] = [:], code = 200
        switch url.path {
        case "/short": code = 302; fields["Location"] = "/small"
        case "/refused": code = 403
        case "/slow-down": code = 429
        case "/large-declared": fields["Content-Length"] = "150000"
        case "/no-finish": break
        case "/external": code = 307; fields["Location"] = "https://other.example.org/not-sent"
        case "/small": break
        default: break
        }
        let response = HTTPURLResponse(url: url, statusCode: code, httpVersion: "HTTP/1.1", headerFields: fields)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        if url.path == "/no-finish" { return }
        switch url.path {
        case "/small":
            client?.urlProtocol(self, didLoad: Data([1, 2])); client?.urlProtocol(self, didLoad: Data([3, 4]))
        case "/bench":
            for i in 0..<8 { client?.urlProtocol(self, didLoad: Data(repeating: UInt8(i), count: 8192)) }
        case "/unknown-size":
            client?.urlProtocol(self, didLoad: Data(repeating: 11, count: 2048)); client?.urlProtocol(self, didLoad: Data(repeating: 12, count: 4096))
        default: break
        }
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
    static func configuration() -> URLSessionConfiguration {
        let c = URLSessionConfiguration.ephemeral; c.protocolClasses = [AstraLiveProtocol.self]; return c
    }
}

@Suite("Astra live backend offline regression") struct AstraLiveBackendTests {
    private let wall = Date(timeIntervalSinceReferenceDate: 5_000)
    private func line(_ path: String = "/small", _ transport: LiveTransport = .hls, expires: TimeInterval = 60) -> LiveStreamCandidate {
        .init(id: path, variantID: "v", label: "fixture", url: URL(string: "https://media.example.org" + path)!,
              transport: transport, lineID: path, expiresAt: wall.addingTimeInterval(expires))
    }
    @Test func aSixtySecondLeaseDoesNotReloadOnStartupOrRepeatOnAnUnchangedAddress() {
        var h = LiveWatchdogState()
        h.opened(line(), position: 0, wall: wall, uptime: 100)
        func tick(_ sec: Double, _ recording: Bool = false) -> LiveWatchdogState.Decision {
            h.decision(position: sec, wantsPlayback: true, loading: false, recording: recording, buffering: false, failed: false, uptime: 100 + sec)
        }
        #expect(tick(1) == .wait); #expect(tick(47) == .wait)
        #expect(tick(48, true) == .wait); #expect(tick(49) == .renew)
        #expect(!h.gainedLease(line())); #expect(h.gainedLease(line(expires: 90)))
        #expect(tick(61) == .wait); #expect(tick(121) == .wait)
    }
    @Test func healthyContinuousFLVDoesNotInterruptRecordingOrStreamForLeaseExpiry() {
        var h = LiveWatchdogState()
        h.opened(line("/media.flv", .flv), position: 0, wall: wall, uptime: 0)
        for i in 1...160 {
            #expect(h.decision(position: Double(i), wantsPlayback: true, loading: false, recording: false,
                               buffering: false, failed: false, uptime: Double(i)) == .wait)
        }
    }
    @Test func backwardPositionAndSuspendedLoadRebaseTheWatchdogButGenuineStallsRecover() {
        var h = LiveWatchdogState()
        h.opened(nil, position: 800, wall: wall, uptime: 0)
        #expect(h.decision(position: 10, wantsPlayback: true, loading: false, recording: false, buffering: false, failed: false, uptime: 11) == .wait)
        #expect(h.decision(position: 11, wantsPlayback: true, loading: false, recording: false, buffering: true, failed: false, uptime: 17) == .wait)
        #expect(h.decision(position: 11, wantsPlayback: true, loading: true, recording: false, buffering: true, failed: true, uptime: 25) == .wait)
        #expect(h.decision(position: 11, wantsPlayback: true, loading: false, recording: false, buffering: true, failed: false, uptime: 32) == .recover)
    }
    @Test func pooledChunksReturnSameBytesAndFailClosedWhenEitherCapIsExceeded() async throws {
        let injected = URLSession(configuration: AstraLiveProtocol.configuration()); defer { injected.invalidateAndCancel() }
        let session = LiveHTTPSession(store: .init(), timeout: 2, session: injected)
        async let a = session.get(line().url, platformID: "fixture", maximumBytes: 4)
        async let b = session.get(line().url, platformID: "fixture", maximumBytes: 8)
        let both = try await (a, b)
        #expect(both.0.data == Data([1,2,3,4])); #expect(both.0.data == both.1.data)
        for path in ["/unknown-size","/large-declared"] {
            do { _ = try await session.get(line(path).url, platformID: "fixture", maximumBytes: 4096); Issue.record("Expected a size error") }
            catch let e as NativeLiveError { #expect(e.category == .livePlatformChanged) }
        }
        do { _ = try await session.get(line("/refused").url, platformID: "fixture"); Issue.record("Expected refusal") }
        catch let e as NativeLiveError { #expect(e.category == .liveRegionBlocked) }
        do { _ = try await session.get(line("/slow-down").url, platformID: "fixture"); Issue.record("Expected back-pressure") }
        catch let e as NativeLiveError { #expect(e.rateLimited); #expect(!PlaybackCoordinator.isTransientLiveFailure(e)) }
    }
    @Test func probePrefixRedirectStatusAndActualCancellationUseAnIsolatedInMemorySession() async throws {
        let pool = LiveHTTPBodyPool(configuration: AstraLiveProtocol.configuration())
        #expect(try await LiveStreamProbe.probe(line("/unknown-size"), timeout: 1, pool: pool) == 4096)
        #expect(try await LiveStreamProbe.probe(line("/short"), timeout: 1, pool: pool) == 4)
        do { _ = try await LiveStreamProbe.probe(line("/external"), timeout: 1, pool: pool); Issue.record("Cross-origin probe should not follow") }
        catch let e as NativeLiveError { #expect(e.category == .network) }
        do { _ = try await LiveStreamProbe.probe(line("/refused"), timeout: 1, pool: pool); Issue.record("Expected refusal") }
        catch let e as NativeLiveError { #expect(e.category == .permissionDenied) }
        let hanging = line("/no-finish")
        let t = Task { try await LiveStreamProbe.probe(hanging, timeout: 4, pool: pool) }
        try await Task.sleep(nanoseconds: 15_000_000); t.cancel()
        do { _ = try await t.value; Issue.record("Expected cancellation") } catch is CancellationError { }
        do { _ = try await LiveStreamProbe.probe(hanging, timeout: 0.1, pool: pool); Issue.record("Expected hard deadline") }
        catch let error as URLError { #expect(error.code == .timedOut) }
    }
    @Test(.enabled(if: ProcessInfo.processInfo.environment["FLAYER_LIVE_BODY_BENCH"] == "1"))
    func offlineBodyReaderDifferentialBenchmark() async throws {
        let old = URLSession(configuration: AstraLiveProtocol.configuration()); defer { old.invalidateAndCancel() }
        let new = LiveHTTPSession(store: .init(), timeout: 5, session: old)
        let url = line("/bench").url, limit = 65_536
        func baseline() async throws -> Data {
            let (bytes, _) = try await old.bytes(for: URLRequest(url: url))
            var data = Data()
            for try await byte in bytes {
                try Task.checkCancellation(); guard data.count < limit else { throw URLError(.dataLengthExceedsMaximum) }
                data.append(byte)
            }
            return data
        }
        func revised() async throws -> Data { try await new.get(url, platformID: "fixture", maximumBytes: limit).data }
        let expected = try await baseline()
        #expect(expected.count == limit); #expect(try await revised() == expected)
        var before = [Double](), after = [Double]()
        for sample in 0..<9 {
            for mode in (sample.isMultiple(of: 2) ? [false, true] : [true, false]) {
                let t = ProcessInfo.processInfo.systemUptime
                let body: Data
                if mode { body = try await revised() } else { body = try await baseline() }
                let ms = (ProcessInfo.processInfo.systemUptime - t) * 1000
                #expect(body == expected)
                if mode { after.append(ms) } else { before.append(ms) }
            }
        }
        print("ASTRA_LIVE_BODY_BENCH bytes=\(limit) schema=8x8192 interleaved_pairs=9 old_median_ms=\(before.sorted()[4]) new_median_ms=\(after.sorted()[4])")
    }
    @Test func onlyAllowedSameOriginRedirectsAndFiniteHops() {
        let a = URL(string: "https://media.example.org:443/from")!
        #expect(LiveStreamProbe.permitsRedirect(from: a, to: line().url, count: 2))
        #expect(!LiveStreamProbe.permitsRedirect(from: a, to: line().url, count: 3))
        #expect(!LiveStreamProbe.permitsRedirect(from: a, to: URL(string: "http://media.example.org/to")!, count: 0))
    }
    @Test func changingPlatformOrOpenGenerationDoesNotReuseTheSameDanmakuSubscription() {
        let old = LiveDanmakuSources.subscriptionKey(platformID: "huya", roomID: "42", generation: 9)
        #expect(old == LiveDanmakuSources.subscriptionKey(platformID: "huya", roomID: "42", generation: 9))
        #expect(old != LiveDanmakuSources.subscriptionKey(platformID: "douyu", roomID: "42", generation: 9))
        #expect(old != LiveDanmakuSources.subscriptionKey(platformID: "huya", roomID: "42", generation: 10))
    }
    @Test func oneRefusedLineInTheHighestTierUsesThePermittedFallbackAndAllRefusedFails() async throws {
        func c(_ id: String, _ tier: String) -> LiveStreamCandidate {
            var item = line("/" + id); item.variantID = tier; return item
        }
        let ranked = [c("a","4k"), c("b","720")]
        let ok = LiveStreamSelector { v, _ in
            if v.variantID == "4k" { throw NativeLiveError(.permissionDenied, "fixture") }; return 4096
        }
        #expect(try await ok.select(ranked, session: .init(), platformID: "fixture").variantID == "720")
        let no = LiveStreamSelector { _, _ in throw NativeLiveError(.permissionDenied, "fixture") }
        do { _ = try await no.select(ranked, session: .init(), platformID: "fixture"); Issue.record("Should not return an explicitly refused candidate") }
        catch let e as NativeLiveError { #expect(e.category == .permissionDenied) }
    }
    @Test func socketCancellationBeforeInstallCannotLeaveAContinuationHanging() async throws {
        let gate = HuyaConnectionGate()
        #expect(gate.finish(CancellationError()))
        do {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                #expect(!gate.install(continuation))
            }
            Issue.record("expected cancelled")
        } catch is CancellationError { }
        #expect(!gate.finish(nil))
    }
    @Test func nativeTransientErrorsDoNotRetryMembershipOrOfflineAndAvailabilityReflectsActualHost() {
        #expect(PlaybackCoordinator.isTransientLiveFailure(NativeLiveError(.network, "fixture")))
        for kind in [FlayerError.Category.liveRegionBlocked, .liveOffline, .drmProtected, .liveLoginRequired] {
            #expect(!PlaybackCoordinator.isTransientLiveFailure(NativeLiveError(kind, "fixture")))
        }
        #expect(LiveDanmakuSources.isAvailable(platformID: "huya", hasDouyinPresentationHost: false))
        #expect(!LiveDanmakuSources.isAvailable(platformID: "douyin", hasDouyinPresentationHost: false))
        #expect(LiveDanmakuSources.isAvailable(platformID: "douyin", hasDouyinPresentationHost: true))
        #expect(!LiveDanmakuSources.isAvailable(platformID: "unimplemented", hasDouyinPresentationHost: true))
    }
}
