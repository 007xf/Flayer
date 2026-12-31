import AppKit
import Foundation
import os
import SwiftUI
import Testing
@testable import Flayer

private final class Rules073LineOrderProtocol: URLProtocol {
    private static let handlerLock = OSAllocatedUnfairLock<(@Sendable (URLRequest) -> (Int, [String: String], Data)?)?>(initialState: nil)

    static func install(_ handler: @escaping @Sendable (URLRequest) -> (Int, [String: String], Data)?) {
        handlerLock.withLock { $0 = handler }
    }

    static func clear() {
        handlerLock.withLock { $0 = nil }
    }

    static func configuration(timeout: TimeInterval) -> URLSessionConfiguration {
        let config = BoundedHTTPTransfer.hardenedConfiguration(timeout: timeout)
        config.protocolClasses = [Self.self]
        return config
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let url = request.url,
              let (status, headers, body) = Self.handlerLock.withLock({ $0?(request) }) else {
            client?.urlProtocol(self, didFailWithError: URLError(.cannotConnectToHost))
            return
        }
        let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: "HTTP/1.1", headerFields: headers)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: body)
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}

@MainActor
@Suite("Rules 073 F4: playback failure line ranking and reasons", .serialized)
struct Rules073LineOrderTests {
    private static func makeSelection(_ source: VodSource, line: String = "hd", index: Int = 0) -> VodLineSelection {
        VodLineSelection(sourceID: source.id, vodID: "1", lineName: line, lineIndex: index)
    }

    private static func makeTitle(sources: [VodSource], streamHosts: [UUID: String] = [:], episodeCount: [UUID: Int] = [:]) -> VodTitle {
        let offers = sources.map { source in
            let host = streamHosts[source.id] ?? "media.example.invalid"
            let count = episodeCount[source.id] ?? 12
            let episodes = (1...count).map { n in
                VodEpisode(number: n, label: "第\(n)集", streamURL: URL(string: "https://\(host)/ep\(n)/master.m3u8")!) // l10n-ignore
            }
            return VodOffer(source: source, vodID: "1", title: "时轨之门", year: 2024, // l10n-ignore
                            lines: [VodPlayLine(index: 0, name: "hd", episodes: episodes)], detailLoaded: true)
        }
        return VodTitle(id: "m:时轨之门|2024", titleKey: VodIdentity.titleKey(title: "时轨之门", year: 2024), // l10n-ignore
                        title: "时轨之门", year: 2024, offers: offers) // l10n-ignore
    }

    private static func makeStore(sources: [VodSource], healthEnabled: Bool = true, explanationsEnabled: Bool = true,
                                  probe: VodProbe = VodProbe()) throws
        -> (VodStore, FlayerPreferencesStore, MediaLibrary, URL)
    {
        let dir = try ArtworkTestSupport.scratchFolder("rules073-f4")
        let prefs = FlayerPreferencesStore(fileURL: dir.appendingPathComponent("prefs.json"))
        prefs.value.vodEnabled = true
        prefs.value.vodSources = sources
        prefs.value.vodSupply.options.healthEnabled = healthEnabled
        prefs.value.vodSupply.options.explanationsEnabled = explanationsEnabled
        let library = MediaLibrary(databaseURL: dir.appendingPathComponent("library.sqlite"))
        let store = VodStore(preferences: { prefs }, library: library, probe: probe, automaticSourceMaintenance: false)
        store.playbackHasRoute = { true }
        return (store, prefs, library, dir)
    }

    @Test func rankOrdersPlaybackFailureAfterResolutionTierAndBeforeHealthAndSpeed() {
        let sA = UUID(), sB = UUID()
        let selA = VodLineSelection(sourceID: sA, vodID: "1", lineName: "A", lineIndex: 0)
        let selB = VodLineSelection(sourceID: sB, vodID: "1", lineName: "B", lineIndex: 0)

        // 1. Same resolution tier: faster + healthier source with a playback failure loses to slower source without failure.
        let fastFaulty = VodLineProbeResult(
            selection: selA, playable: true, episodeCount: 12, resolutionHeight: 1080,
            bandwidthBitsPerSecond: 4_000_000, measuredBytesPerSecond: 8_000_000
        )
        let slowClean = VodLineProbeResult(
            selection: selB, playable: true, episodeCount: 12, resolutionHeight: 1080,
            bandwidthBitsPerSecond: 4_000_000, measuredBytesPerSecond: 600_000
        )
        let sameTier = VodProbe.rank([fastFaulty, slowClean], manualChoice: nil,
                                     sourceHealth: [sA: 95, sB: 40], playbackFaults: [sA: 1])
        #expect(sameTier.map(\.selection) == [selB, selA])
        let sameTierReversed = VodProbe.rank([slowClean, fastFaulty], manualChoice: nil,
                                             sourceHealth: [sA: 95, sB: 40], playbackFaults: [sA: 1])
        #expect(sameTierReversed.map(\.selection) == [selB, selA])

        // 2. Different resolution tier: sharper source with a playback failure still wins.
        let sharpFaulty = VodLineProbeResult(
            selection: selA, playable: true, episodeCount: 12, resolutionHeight: 2160,
            bandwidthBitsPerSecond: 8_000_000, measuredBytesPerSecond: 2_000_000
        )
        let lowerClean = VodLineProbeResult(
            selection: selB, playable: true, episodeCount: 12, resolutionHeight: 1080,
            bandwidthBitsPerSecond: 4_000_000, measuredBytesPerSecond: 8_000_000
        )
        let diffTier = VodProbe.rank([sharpFaulty, lowerClean], manualChoice: nil,
                                     sourceHealth: [sA: 50, sB: 90], playbackFaults: [sA: 3])
        #expect(diffTier.map(\.selection) == [selA, selB])

        // 3. More episodes with a playback failure still wins.
        let moreEpsFaulty = VodLineProbeResult(
            selection: selA, playable: true, episodeCount: 24, resolutionHeight: 720,
            bandwidthBitsPerSecond: 2_000_000, measuredBytesPerSecond: 500_000
        )
        let fewerEpsClean = VodLineProbeResult(
            selection: selB, playable: true, episodeCount: 12, resolutionHeight: 2160,
            bandwidthBitsPerSecond: 8_000_000, measuredBytesPerSecond: 8_000_000
        )
        let epRank = VodProbe.rank([moreEpsFaulty, fewerEpsClean], manualChoice: nil,
                                   sourceHealth: [sA: 40, sB: 90], playbackFaults: [sA: 1])
        #expect(epRank.map(\.selection) == [selA, selB])

        // 4. Two failures against one are equal: health/speed/order decides, not fault count.
        let twoFaultsFaster = VodLineProbeResult(
            selection: selA, playable: true, episodeCount: 12, resolutionHeight: 1080,
            bandwidthBitsPerSecond: 4_000_000, measuredBytesPerSecond: 6_000_000
        )
        let oneFaultSlower = VodLineProbeResult(
            selection: selB, playable: true, episodeCount: 12, resolutionHeight: 1080,
            bandwidthBitsPerSecond: 4_000_000, measuredBytesPerSecond: 2_000_000
        )
        let bothFaulty = VodProbe.rank([twoFaultsFaster, oneFaultSlower], manualChoice: nil,
                                       sourceHealth: [sA: 50, sB: 50], playbackFaults: [sA: 2, sB: 1])
        #expect(bothFaulty.map(\.selection) == [selA, selB])
        let equalA = VodLineProbeResult(selection: selA, playable: true, episodeCount: 12, resolutionHeight: 1080,
                                        bandwidthBitsPerSecond: 4_000_000, measuredBytesPerSecond: 2_000_000)
        let equalB = VodLineProbeResult(selection: selB, playable: true, episodeCount: 12, resolutionHeight: 1080,
                                        bandwidthBitsPerSecond: 4_000_000, measuredBytesPerSecond: 2_000_000)
        let countTie = VodProbe.rank([equalA, equalB], manualChoice: nil,
                                     sourceHealth: [sA: 50, sB: 50], playbackFaults: [sA: 2, sB: 1])
        #expect(countTie.map(\.selection) == [selA, selB])

        // 5. Manual choice still wins over a clean source.
        let manualWins = VodProbe.rank([fastFaulty, slowClean], manualChoice: selA,
                                       sourceHealth: [sA: 40, sB: 95], playbackFaults: [sA: 2])
        #expect(manualWins.map(\.selection) == [selA, selB])
    }

    @Test func storeDecisionsExplainFaultDemotionConfirmRecoveryAndRespectHealthSwitch() async throws {
        defer { Rules073LineOrderProtocol.clear() }
        let segment = Data(repeating: 0x00, count: 65_536)
        Rules073LineOrderProtocol.install { request in
            guard let url = request.url else { return nil }
            if url.path.hasSuffix("/master.m3u8") {
                // Deterministic fluency tiers at 1080p: A = smooth (3), B = unknown bandwidth (1), C = willStall (0).
                let streamInf: String
                switch url.host {
                case "fast.example.invalid":
                    streamInf = "#EXT-X-STREAM-INF:BANDWIDTH=10000,RESOLUTION=1920x1080"
                case "mid.example.invalid":
                    streamInf = "#EXT-X-STREAM-INF:RESOLUTION=1920x1080"
                default:
                    streamInf = "#EXT-X-STREAM-INF:BANDWIDTH=2000000000,RESOLUTION=1920x1080"
                }
                let body = "#EXTM3U\n\(streamInf)\nmedia.m3u8\n"
                return (200, ["Content-Type": "application/vnd.apple.mpegurl"], Data(body.utf8))
            }
            if url.path.hasSuffix("/media.m3u8") {
                let body = "#EXTM3U\n#EXT-X-TARGETDURATION:4\n#EXTINF:4.0,\nseg0.ts\n"
                return (200, ["Content-Type": "application/vnd.apple.mpegurl"], Data(body.utf8))
            }
            return (200, ["Content-Type": "video/mp2t"], segment)
        }

        let srcA = VodSource(name: "示例源 A", baseURL: URL(string: "https://a.example.invalid")!, enabled: true) // l10n-ignore
        let srcB = VodSource(name: "示例源 B", baseURL: URL(string: "https://b.example.invalid")!, enabled: true) // l10n-ignore
        let srcC = VodSource(name: "示例源 C", baseURL: URL(string: "https://c.example.invalid")!, enabled: true) // l10n-ignore
        let probe = VodProbe(perLineTimeout: 5, maxSampleBytes: 65_536, configuration: Rules073LineOrderProtocol.configuration)
        let (store, prefs, library, dir) = try Self.makeStore(sources: [srcA, srcB, srcC], probe: probe)
        defer { library.close(); store.itemStore.close(); try? FileManager.default.removeItem(at: dir) }

        let title = Self.makeTitle(
            sources: [srcA, srcB, srcC],
            streamHosts: [srcA.id: "fast.example.invalid", srcB.id: "mid.example.invalid", srcC.id: "slow.example.invalid"]
        )
        let selA = Self.makeSelection(srcA), selB = Self.makeSelection(srcB), selC = Self.makeSelection(srcC)

        // Probe through the shipped VodStore pipeline.
        await store.probeLines(for: title, forceRefresh: true).value
        let baseline = try store.explainLines(for: title, episode: 1)
        #expect(baseline.map(\.line) == [selA, selB, selC])
        #expect(baseline.map(\.reason) == [.chosen, .lowerRank, .lowerRank])

        // Record playback failure on A (fastest/smooth) and C (slowest/willStall).
        let ep1A = try #require(store.playbackSource(for: title, episode: 1, line: selA)?.url)
        let ep1C = try #require(store.playbackSource(for: title, episode: 1, line: selC)?.url)
        store.recordPlaybackFault(for: ep1A, sourceID: srcA.id, cause: .openFailure)
        store.recordPlaybackFault(for: ep1C, sourceID: srcC.id, cause: .stall)

        // B wins; A lost ONLY because of its playback fault; C was already slower than B -> .lowerRank!
        let rows = try store.explainLines(for: title, episode: 1)
        #expect(rows.map(\.line) == [selB, selA, selC])
        #expect(rows[0].reason == .chosen)
        #expect(rows[1].reason == .sourcePlaybackFault)
        #expect(rows[2].reason == .lowerRank)

        // Shipped presentation maps .sourcePlaybackFault to "这个源播放时出过故障" with .ranked style.
        var detail = VodDetailData(title: title)
        VodLineReasonRules.fill(&detail, store: store, episode: 1)
        let model = try #require(VodLineReasonRules.model(for: detail, episode: 1))
        #expect(model.ranked.count == 3)
        #expect(model.ranked[1].reason == FL("这个源播放时出过故障"))
        #expect(model.ranked[1].style == .ranked)
        #expect(model.ranked[2].reason == FL("排名靠后"))

        // Manual choice on B: A lost to B because B is manually preferred, so A says .lowerRank (not fault).
        store.switchLine(selB, for: title, reopenIfPlaying: false)
        let manualB = try store.explainLines(for: title, episode: 1)
        #expect(manualB.map(\.line) == [selB, selA, selC])
        #expect(manualB[0].reason == .manuallyPreferred)
        #expect(manualB[1].reason == .lowerRank)

        // Manual choice on faulted A: A wins with .manuallyPreferred.
        store.switchLine(selA, for: title, reopenIfPlaying: false)
        let manualA = try store.explainLines(for: title, episode: 1)
        #expect(manualA.map(\.line) == [selA, selB, selC])
        #expect(manualA[0].reason == .manuallyPreferred)
        #expect(manualA[1].reason == .lowerRank)
        store.switchLine(nil, for: title, reopenIfPlaying: false)

        // Confirmed playback on A clears its failure and returns A to rank 1.
        store.confirmedPlayback(sourceID: srcA.id)
        let recovered = try store.explainLines(for: title, episode: 1)
        #expect(recovered.map(\.line) == [selA, selB, selC])
        #expect(recovered[0].reason == .chosen)
        #expect(recovered[1].reason == .lowerRank)
        #expect(recovered[2].reason == .lowerRank)

        // Re-record fault on A, then turn healthEnabled off: order returns to probe speed order.
        let ep2A = try #require(store.playbackSource(for: title, episode: 2, line: selA)?.url)
        store.recordPlaybackFault(for: ep2A, sourceID: srcA.id, cause: .stall)
        #expect(try store.explainLines(for: title, episode: 1).first?.line == selB)
        var offOptions = prefs.value.vodSupply.options
        offOptions.healthEnabled = false
        try store.setSupplyOptions(offOptions)
        let healthOffRows = try store.explainLines(for: title, episode: 1)
        #expect(healthOffRows.map(\.line) == [selA, selB, selC])
        #expect(healthOffRows[0].reason == .chosen && healthOffRows[1].reason == .lowerRank)
    }

    @Test func unmeasuredLinesRankFailureBeforeHealthAndAlwaysKeepUnprobedReason() async throws {
        defer { Rules073LineOrderProtocol.clear() }
        let segment = Data(repeating: 0x00, count: 8192)
        Rules073LineOrderProtocol.install { request in
            guard let url = request.url else { return nil }
            if url.host == "clean-measured.example.invalid" {
                if url.path.hasSuffix("/master.m3u8") {
                    return (200, ["Content-Type": "application/vnd.apple.mpegurl"],
                            Data("#EXTM3U\n#EXT-X-STREAM-INF:BANDWIDTH=10000,RESOLUTION=1920x1080\nmedia.m3u8\n".utf8))
                }
                if url.path.hasSuffix("/media.m3u8") {
                    return (200, ["Content-Type": "application/vnd.apple.mpegurl"],
                            Data("#EXTM3U\n#EXT-X-TARGETDURATION:4\n#EXTINF:4.0,\nseg0.ts\n".utf8))
                }
                return (200, ["Content-Type": "video/mp2t"], segment)
            }
            return nil
        }

        let srcA = VodSource(name: "示例源 A", baseURL: URL(string: "https://a.example.invalid")!, enabled: true) // l10n-ignore
        let srcB = VodSource(name: "示例源 B", baseURL: URL(string: "https://b.example.invalid")!, enabled: true) // l10n-ignore
        let srcC = VodSource(name: "示例源 C", baseURL: URL(string: "https://c.example.invalid")!, enabled: true) // l10n-ignore
        let probe = VodProbe(perLineTimeout: 5, maxSampleBytes: 8192, configuration: Rules073LineOrderProtocol.configuration)
        let (store, _, library, dir) = try Self.makeStore(sources: [srcA, srcB, srcC], probe: probe)
        defer { library.close(); store.itemStore.close(); try? FileManager.default.removeItem(at: dir) }

        let now = Date(timeIntervalSince1970: 1_797_206_400)
        // A: high health (4 successes) + 2 playback faults.
        // B: lower health (1 failure) + 0 playback faults.
        // C: medium health (1 success) + 1 playback fault.
        store.recordSupplyHealth([(srcA.id, nil), (srcA.id, nil), (srcA.id, nil), (srcA.id, nil),
                                  (srcB.id, .timeout), (srcC.id, nil)], now: now)
        let title = Self.makeTitle(
            sources: [srcA, srcB, srcC],
            streamHosts: [srcA.id: "unprobed-a.example.invalid", srcB.id: "clean-measured.example.invalid", srcC.id: "unprobed-c.example.invalid"]
        )
        let selA = Self.makeSelection(srcA), selB = Self.makeSelection(srcB), selC = Self.makeSelection(srcC)
        let ep1A = try #require(store.playbackSource(for: title, episode: 1, line: selA)?.url)
        let ep2A = try #require(store.playbackSource(for: title, episode: 2, line: selA)?.url)
        let ep1C = try #require(store.playbackSource(for: title, episode: 1, line: selC)?.url)
        store.recordPlaybackFault(for: ep1A, sourceID: srcA.id, cause: .openFailure)
        store.recordPlaybackFault(for: ep2A, sourceID: srcA.id, cause: .stall)
        store.recordPlaybackFault(for: ep1C, sourceID: srcC.id, cause: .openFailure)
        #expect(store.sourceHealth[srcA.id]?.playback?.count == 2)
        #expect(store.sourceHealth[srcC.id]?.playback?.count == 1)

        // All unmeasured: B (no fault) beats A (2 faults, higher health) which beats C (1 fault, lower health).
        let unmeasured = try store.explainLines(for: title, episode: 1)
        #expect(unmeasured.map(\.line) == [selB, selA, selC])
        #expect(unmeasured[0].reason == .chosen)
        #expect(unmeasured[1].reason == .unprobed)
        #expect(unmeasured[2].reason == .unprobed)

        // Probe ONLY B (via single-offer title with same titleKey) so A and C stay unmeasured while B is measured.
        let bOnly = VodTitle(id: title.id, titleKey: title.titleKey, title: title.title, year: title.year, offers: [title.offers[1]])
        await store.probeLines(for: bOnly, forceRefresh: true).value
        let mixed = try store.explainLines(for: title, episode: 1)
        #expect(mixed.map(\.line) == [selB, selA, selC])
        #expect(mixed[0].resolutionHeight == 1080)
        #expect(mixed[0].reason == .chosen)
        #expect(mixed[1].reason == .unprobed)
        #expect(mixed[2].reason == .unprobed)
    }

    @Test func reasonsSectionMountsSourcePlaybackFaultRowCleanly() throws {
        let srcA = VodSource(name: "示例源 A", baseURL: URL(string: "https://a.example.invalid")!, enabled: true) // l10n-ignore
        let srcB = VodSource(name: "示例源 B", baseURL: URL(string: "https://b.example.invalid")!, enabled: true) // l10n-ignore
        let title = Self.makeTitle(sources: [srcA, srcB])
        let decisions = [
            VodLineDecision(sourceID: srcB.id, line: Self.makeSelection(srcB), eligible: true, reason: .chosen,
                            rank: 1, rankScorePercent: 100, healthPercent: 50, resolutionHeight: 1080,
                            bitrate: 4_000_000, episodeCount: 12, fluencyBand: VodFluencyRating.mayBuffer.rawValue),
            VodLineDecision(sourceID: srcA.id, line: Self.makeSelection(srcA), eligible: true, reason: .sourcePlaybackFault,
                            rank: 2, rankScorePercent: 50, healthPercent: 95, resolutionHeight: 1080,
                            bitrate: 4_000_000, episodeCount: 12, fluencyBand: VodFluencyRating.smooth.rawValue),
        ]
        let model = VodLineReasonRules.model(decisions, title: title, sourceNames: [:], episode: 1, thresholds: .none, isProbing: false)
        #expect(model.ranked.map(\.reason) == [FL("已选用"), FL("这个源播放时出过故障")])
        #expect(model.ranked.map(\.style) == [.chosen, .ranked])

        let singleModel = VodLineReasonRules.model([decisions[0]], title: title, sourceNames: [:], episode: 1, thresholds: .none, isProbing: false)
        _ = NSApplication.shared
        let singleHost = NSHostingView(rootView: VodLineReasonsSection(model: singleModel, expanded: true, toggle: {})
            .frame(width: 600).flayerHostedRoot())
        singleHost.layoutSubtreeIfNeeded()
        let expandedHost = NSHostingView(rootView: VodLineReasonsSection(model: model, expanded: true, toggle: {})
            .frame(width: 600).flayerHostedRoot())
        expandedHost.layoutSubtreeIfNeeded()
        #expect(expandedHost.fittingSize.height > singleHost.fittingSize.height)
    }

    @Test func r2FollowedPreferredSourceAtRankZeroDoesNotMarkFaultedSourceAsFaultReason() async throws {
        defer { Rules073LineOrderProtocol.clear() }
        let segment = Data(repeating: 0x00, count: 65_536)
        Rules073LineOrderProtocol.install { request in
            guard let url = request.url else { return nil }
            if url.path.hasSuffix("/master.m3u8") {
                let streamInf = url.host == "fast.example.invalid"
                    ? "#EXT-X-STREAM-INF:BANDWIDTH=10000,RESOLUTION=1920x1080"
                    : "#EXT-X-STREAM-INF:RESOLUTION=1920x1080"
                return (200, ["Content-Type": "application/vnd.apple.mpegurl"], Data("#EXTM3U\n\(streamInf)\nmedia.m3u8\n".utf8))
            }
            if url.path.hasSuffix("/media.m3u8") {
                return (200, ["Content-Type": "application/vnd.apple.mpegurl"], Data("#EXTM3U\n#EXT-X-TARGETDURATION:4\n#EXTINF:4.0,\nseg0.ts\n".utf8))
            }
            return (200, ["Content-Type": "video/mp2t"], segment)
        }

        let srcA = VodSource(name: "示例源 A", baseURL: URL(string: "https://a.example.invalid")!, enabled: true) // l10n-ignore
        let srcB = VodSource(name: "示例源 B", baseURL: URL(string: "https://b.example.invalid")!, enabled: true) // l10n-ignore
        let probe = VodProbe(perLineTimeout: 5, maxSampleBytes: 65_536, configuration: Rules073LineOrderProtocol.configuration)
        let (store, prefs, library, dir) = try Self.makeStore(sources: [srcA, srcB], probe: probe)
        defer { library.close(); store.itemStore.close(); try? FileManager.default.removeItem(at: dir) }

        prefs.value.setVodOptIn(.seriesSubscriptions, to: true)
        prefs.value.setVodOptIn(.subscriptionPreferences, to: true)
        store.installDiscoveryPolicy(
            read: { feature in
                switch feature {
                case .subscriptions: return prefs.value.allowsVod(.seriesSubscriptions)
                case .preferences: return prefs.value.allowsVod(.subscriptionPreferences)
                case .upgrades: return prefs.value.allowsVod(.subscriptionUpgrades)
                case .upcoming: return prefs.value.allowsVod(.upcomingSubscriptions)
                case .calendar, .popular: return prefs.value.allowsVod(.homeRankings)
                }
            },
            write: { _, _ in }
        )

        let title = Self.makeTitle(
            sources: [srcA, srcB],
            streamHosts: [srcA.id: "fast.example.invalid", srcB.id: "mid.example.invalid"]
        )
        let selA = Self.makeSelection(srcA), selB = Self.makeSelection(srcB)

        // Follow prefers source B; stop immediate background check timer after subscribing.
        _ = try store.discovery.subscribe(title: "时轨之门", year: 2024, preferences: .init(preferredSourceID: srcB.id)) // l10n-ignore
        if let timer = Mirror(reflecting: store.discovery).descendant("timer") as? Task<Void, Never> { timer.cancel() }

        await store.probeLines(for: title, forceRefresh: true).value
        let ep1A = try #require(store.playbackSource(for: title, episode: 1, line: selA)?.url)
        store.recordPlaybackFault(for: ep1A, sourceID: srcA.id, cause: .openFailure)

        // Order is [B, A] (B is already at index 0 after ranking AND preferred by the follow).
        // Because B would win via the follow preference even without A's failure, A must report .lowerRank.
        let rows = try store.explainLines(for: title, episode: 1)
        #expect(rows.map(\.line) == [selB, selA])
        #expect(rows[0].reason == .chosen)
        #expect(rows[1].reason == .lowerRank)

        // Manual choice on A still overrides follow preference, and clearing it restores [B, A] with .lowerRank.
        store.switchLine(selA, for: title, reopenIfPlaying: false)
        let manualRows = try store.explainLines(for: title, episode: 1)
        #expect(manualRows.map(\.line) == [selA, selB])
        #expect(manualRows[0].reason == .manuallyPreferred && manualRows[1].reason == .lowerRank)
        store.switchLine(nil, for: title, reopenIfPlaying: false)
        let clearedRows = try store.explainLines(for: title, episode: 1)
        #expect(clearedRows.map(\.line) == [selB, selA])
        #expect(clearedRows[0].reason == .chosen && clearedRows[1].reason == .lowerRank)
    }

    @Test func r2FollowRecommendationPrefersFailureFreeSourceOnTieWhileHonoringExplicitPreference() async throws {
        defer { Rules073LineOrderProtocol.clear() }
        let segment = Data(repeating: 0x00, count: 65_536)
        Rules073LineOrderProtocol.install { request in
            guard let url = request.url else { return nil }
            if url.path.contains("/api.php/provide/vod") {
                let isA = url.host == "a.example.invalid"
                let lineName = isA ? "专线" : "备用" // l10n-ignore
                let streamHost = isA ? "stream-a.example.invalid" : "stream-b.example.invalid"
                let payload: [String: Any] = [
                    "code": 1, "page": 1, "pagecount": 1, "total": 1, "limit": 20,
                    "list": [[
                        "vod_id": "1",
                        "vod_name": "时轨之门", // l10n-ignore
                        "vod_year": "2024",
                        "vod_play_from": lineName,
                        "vod_play_url": "第1集$https://\(streamHost)/ep1/master.m3u8#第2集$https://\(streamHost)/ep2/master.m3u8", // l10n-ignore
                    ]],
                ]
                let data = try! JSONSerialization.data(withJSONObject: payload)
                return (200, ["Content-Type": "application/json"], data)
            }
            if url.path.hasSuffix("/master.m3u8") {
                // The integration probe must rank A ahead of B, independent of fixture transfer timing.
                let bitrate = url.host == "stream-a.example.invalid" ? 10_000 : 2_000_000_000
                return (200, ["Content-Type": "application/vnd.apple.mpegurl"],
                        Data("#EXTM3U\n#EXT-X-STREAM-INF:BANDWIDTH=\(bitrate),RESOLUTION=1920x1080\nmedia.m3u8\n".utf8))
            }
            if url.path.hasSuffix("/media.m3u8") {
                return (200, ["Content-Type": "application/vnd.apple.mpegurl"],
                        Data("#EXTM3U\n#EXT-X-TARGETDURATION:4\n#EXTINF:4.0,\nseg0.ts\n".utf8))
            }
            return (200, ["Content-Type": "video/mp2t"], segment)
        }

        let srcA = VodSource(name: "示例源 A", baseURL: URL(string: "https://a.example.invalid")!, enabled: true) // l10n-ignore
        let srcB = VodSource(name: "示例源 B", baseURL: URL(string: "https://b.example.invalid")!, enabled: true) // l10n-ignore
        let dir = try ArtworkTestSupport.scratchFolder("rules073-r2-f4-r3")
        defer { try? FileManager.default.removeItem(at: dir) }
        let prefs = FlayerPreferencesStore(fileURL: dir.appendingPathComponent("prefs.json"))
        prefs.value.vodEnabled = true
        prefs.value.vodSources = [srcA, srcB]
        prefs.value.vodSupply.options.healthEnabled = true
        prefs.value.vodSupply.options.explanationsEnabled = true
        prefs.value.setVodOptIn(.seriesSubscriptions, to: true)
        prefs.value.setVodOptIn(.subscriptionPreferences, to: true)

        let library = MediaLibrary(databaseURL: dir.appendingPathComponent("library.sqlite"))
        defer { library.close() }
        let client = VodCMSClient(timeout: 5, configuration: Rules073LineOrderProtocol.configuration)
        let probe = VodProbe(perLineTimeout: 5, maxSampleBytes: 65_536, configuration: Rules073LineOrderProtocol.configuration)
        let store = VodStore(preferences: { prefs }, library: library, client: client, probe: probe, automaticSourceMaintenance: false)
        defer { store.itemStore.close() }
        store.playbackHasRoute = { true }
        store.installDiscoveryPolicy(
            read: { feature in
                switch feature {
                case .subscriptions: return prefs.value.allowsVod(.seriesSubscriptions)
                case .preferences: return prefs.value.allowsVod(.subscriptionPreferences)
                case .upgrades: return prefs.value.allowsVod(.subscriptionUpgrades)
                case .upcoming: return prefs.value.allowsVod(.upcomingSubscriptions)
                case .calendar, .popular: return prefs.value.allowsVod(.homeRankings)
                }
            },
            write: { _, _ in }
        )

        let record = try store.discovery.subscribe(title: "时轨之门", year: 2024, preferences: .init(minimumHeight: 720)) // l10n-ignore
        if let timer = Mirror(reflecting: store.discovery).descendant("timer") as? Task<Void, Never> { timer.cancel() }
        _ = try await store.discovery.checkNow(record.id)

        let epA = [
            VodEpisode(number: 1, label: "第1集", streamURL: URL(string: "https://stream-a.example.invalid/ep1/master.m3u8")!), // l10n-ignore
            VodEpisode(number: 2, label: "第2集", streamURL: URL(string: "https://stream-a.example.invalid/ep2/master.m3u8")!), // l10n-ignore
        ]
        let epB = [
            VodEpisode(number: 1, label: "第1集", streamURL: URL(string: "https://stream-b.example.invalid/ep1/master.m3u8")!), // l10n-ignore
            VodEpisode(number: 2, label: "第2集", streamURL: URL(string: "https://stream-b.example.invalid/ep2/master.m3u8")!), // l10n-ignore
        ]
        let offerA = VodOffer(source: srcA, vodID: "1", title: "时轨之门", year: 2024, lines: [VodPlayLine(index: 0, name: "专线", episodes: epA)], detailLoaded: true) // l10n-ignore
        let offerB = VodOffer(source: srcB, vodID: "1", title: "时轨之门", year: 2024, lines: [VodPlayLine(index: 0, name: "备用", episodes: epB)], detailLoaded: true) // l10n-ignore
        let title = VodTitle(id: "m:时轨之门|2024", titleKey: VodIdentity.titleKey(title: "时轨之门", year: 2024), // l10n-ignore
                             title: "时轨之门", year: 2024, offers: [offerA, offerB]) // l10n-ignore
        let selA = VodLineSelection(sourceID: srcA.id, vodID: "1", lineName: "专线", lineIndex: 0) // l10n-ignore
        let selB = VodLineSelection(sourceID: srcB.id, vodID: "1", lineName: "备用", lineIndex: 0) // l10n-ignore

        await store.probeLines(for: title, forceRefresh: true).value

        // 1. With the same verified height, A's fixed faster sample wins the automatic tie.
        let fixed = [
            VodLineProbeResult(selection: selA, playable: true, episodeCount: 2, resolutionHeight: 1080,
                               bandwidthBitsPerSecond: 4_000_000, measuredBytesPerSecond: 4_000_000),
            VodLineProbeResult(selection: selB, playable: true, episodeCount: 2, resolutionHeight: 1080,
                               bandwidthBitsPerSecond: 4_000_000, measuredBytesPerSecond: 500_000),
        ]
        let fixedOrder = VodProbe.rank(fixed, manualChoice: nil).map(\.selection)
        #expect(fixedOrder == [selA, selB])
        #expect(store.discovery.preferredLine(for: title, episode: 1,
            probes: Dictionary(uniqueKeysWithValues: fixed.map { ($0.selection, $0) }), order: fixedOrder) == selA)
        #expect(store.subscriptionLine(for: title, episode: 1) == selA)

        // 2. Source A has a playback failure -> failure-free source B wins recommendation and decisions().
        let ep1A = try #require(store.playbackSource(for: title, episode: 1, line: selA)?.url)
        store.recordPlaybackFault(for: ep1A, sourceID: srcA.id, cause: .openFailure)
        #expect(store.subscriptionLine(for: title, episode: 1) == selB)
        #expect(store.chosenLine(for: title, episode: 1) == selB)

        // 3. Explicit preferredSourceID = A still wins even with A's playback failure.
        try store.discovery.setPreferences(.init(preferredSourceID: srcA.id, minimumHeight: 720), for: record.id)
        if let timer = Mirror(reflecting: store.discovery).descendant("timer") as? Task<Void, Never> { timer.cancel() }
        _ = try await store.discovery.checkNow(record.id)
        #expect(store.subscriptionLine(for: title, episode: 1) == selA)
        #expect(store.chosenLine(for: title, episode: 1) == selA)

        // 4. Explicit preferredLine = "专线" (only on A) still wins even with A's playback failure.
        try store.discovery.setPreferences(.init(preferredLine: "专线", minimumHeight: 720), for: record.id) // l10n-ignore
        if let timer = Mirror(reflecting: store.discovery).descendant("timer") as? Task<Void, Never> { timer.cancel() }
        _ = try await store.discovery.checkNow(record.id)
        #expect(store.subscriptionLine(for: title, episode: 1) == selA)
        #expect(store.chosenLine(for: title, episode: 1) == selA)
    }

    private static func installDiscoveryPolicy(on store: VodStore, prefs: FlayerPreferencesStore) {
        store.installDiscoveryPolicy(
            read: { feature in
                switch feature {
                case .subscriptions: return prefs.value.allowsVod(.seriesSubscriptions)
                case .preferences: return prefs.value.allowsVod(.subscriptionPreferences)
                case .upgrades: return prefs.value.allowsVod(.subscriptionUpgrades)
                case .upcoming: return prefs.value.allowsVod(.upcomingSubscriptions)
                case .calendar, .popular: return prefs.value.allowsVod(.homeRankings)
                }
            },
            write: { _, _ in }
        )
    }

    @Test func r3TableOfLineOrdersAndReasonsMatchesSpecification() async throws {
        defer { Rules073LineOrderProtocol.clear() }
        let segment = Data(repeating: 0x00, count: 65_536)

        enum PrefCase { case none, sourceB, sourceA, minHeight, sharedLine }
        enum ManualCase { case none, handA, handB }
        struct Row {
            let label: String
            let pref: PrefCase
            let bHeight: Int
            let probeB: Bool
            let runFollowCheck: Bool
            let failA: Bool
            let failB: Bool
            let manual: ManualCase
            let turnHealthOff: Bool
            let expectedOrder: [String] // "A" or "B"
            let expectedSecondReason: VodLineReason
            let expectedSubLine: String? // "A", "B", or nil
        }

        let rows: [Row] = [
            .init(label: "1: none / no fail", pref: .none, bHeight: 1080, probeB: true, runFollowCheck: false, failA: false, failB: false, manual: .none, turnHealthOff: false, expectedOrder: ["A", "B"], expectedSecondReason: .lowerRank, expectedSubLine: nil),
            .init(label: "2: none / fail A", pref: .none, bHeight: 1080, probeB: true, runFollowCheck: false, failA: true, failB: false, manual: .none, turnHealthOff: false, expectedOrder: ["B", "A"], expectedSecondReason: .sourcePlaybackFault, expectedSubLine: nil),
            .init(label: "3: none / fail A+B", pref: .none, bHeight: 1080, probeB: true, runFollowCheck: false, failA: true, failB: true, manual: .none, turnHealthOff: false, expectedOrder: ["A", "B"], expectedSecondReason: .lowerRank, expectedSubLine: nil),
            .init(label: "4: none B=2160p / fail A", pref: .none, bHeight: 2160, probeB: true, runFollowCheck: false, failA: true, failB: false, manual: .none, turnHealthOff: false, expectedOrder: ["B", "A"], expectedSecondReason: .lowerRank, expectedSubLine: nil),
            .init(label: "5: source B / fail A", pref: .sourceB, bHeight: 1080, probeB: true, runFollowCheck: false, failA: true, failB: false, manual: .none, turnHealthOff: false, expectedOrder: ["B", "A"], expectedSecondReason: .lowerRank, expectedSubLine: "B"),
            .init(label: "6: source A / fail A", pref: .sourceA, bHeight: 1080, probeB: true, runFollowCheck: false, failA: true, failB: false, manual: .none, turnHealthOff: false, expectedOrder: ["A", "B"], expectedSecondReason: .lowerRank, expectedSubLine: "A"),
            .init(label: "7: minHeight / fail A", pref: .minHeight, bHeight: 1080, probeB: true, runFollowCheck: true, failA: true, failB: false, manual: .none, turnHealthOff: false, expectedOrder: ["B", "A"], expectedSecondReason: .sourcePlaybackFault, expectedSubLine: "B"),
            .init(label: "8: minHeight / fail B", pref: .minHeight, bHeight: 1080, probeB: true, runFollowCheck: true, failA: false, failB: true, manual: .none, turnHealthOff: false, expectedOrder: ["A", "B"], expectedSecondReason: .lowerRank, expectedSubLine: "A"),
            .init(label: "9: sharedLine / fail A", pref: .sharedLine, bHeight: 1080, probeB: true, runFollowCheck: false, failA: true, failB: false, manual: .none, turnHealthOff: false, expectedOrder: ["B", "A"], expectedSecondReason: .sourcePlaybackFault, expectedSubLine: "B"),
            .init(label: "10: sharedLine B=720p no follow heights / fail A", pref: .sharedLine, bHeight: 720, probeB: true, runFollowCheck: false, failA: true, failB: false, manual: .none, turnHealthOff: false, expectedOrder: ["A", "B"], expectedSecondReason: .lowerRank, expectedSubLine: "A"),
            .init(label: "11: sharedLine B unmeasured / fail A", pref: .sharedLine, bHeight: 1080, probeB: false, runFollowCheck: false, failA: true, failB: false, manual: .none, turnHealthOff: false, expectedOrder: ["A", "B"], expectedSecondReason: .unprobed, expectedSubLine: "A"),
            .init(label: "12: minHeight manual A / fail A", pref: .minHeight, bHeight: 1080, probeB: true, runFollowCheck: true, failA: true, failB: false, manual: .handA, turnHealthOff: false, expectedOrder: ["A", "B"], expectedSecondReason: .lowerRank, expectedSubLine: "B"),
            .init(label: "13: minHeight manual B / fail A", pref: .minHeight, bHeight: 1080, probeB: true, runFollowCheck: true, failA: true, failB: false, manual: .handB, turnHealthOff: false, expectedOrder: ["B", "A"], expectedSecondReason: .lowerRank, expectedSubLine: "B"),
            .init(label: "14: none health off / fail A", pref: .none, bHeight: 1080, probeB: true, runFollowCheck: false, failA: true, failB: false, manual: .none, turnHealthOff: true, expectedOrder: ["A", "B"], expectedSecondReason: .lowerRank, expectedSubLine: nil),
        ]

        for row in rows {
            let bRes = row.bHeight == 2160 ? "3840x2160" : (row.bHeight == 720 ? "1280x720" : "1920x1080")
            Rules073LineOrderProtocol.install { request in
                guard let url = request.url else { return nil }
                if url.path.contains("/api.php/provide/vod") {
                    let isA = url.host == "a.example.invalid"
                    let streamHost = isA ? "fast.example.invalid" : "mid.example.invalid"
                    let payload: [String: Any] = [
                        "code": 1, "page": 1, "pagecount": 1, "total": 1, "limit": 20,
                        "list": [[
                            "vod_id": "1", "vod_name": "时轨之门", "vod_year": "2024", // l10n-ignore
                            "vod_play_from": "hd",
                            "vod_play_url": "第1集$https://\(streamHost)/ep1/master.m3u8#第2集$https://\(streamHost)/ep2/master.m3u8", // l10n-ignore
                        ]],
                    ]
                    let data = try! JSONSerialization.data(withJSONObject: payload)
                    return (200, ["Content-Type": "application/json"], data)
                }
                if url.path.hasSuffix("/master.m3u8") {
                    let streamInf = url.host == "fast.example.invalid"
                        ? "#EXT-X-STREAM-INF:BANDWIDTH=10000,RESOLUTION=1920x1080"
                        : "#EXT-X-STREAM-INF:RESOLUTION=\(bRes)"
                    return (200, ["Content-Type": "application/vnd.apple.mpegurl"], Data("#EXTM3U\n\(streamInf)\nmedia.m3u8\n".utf8))
                }
                if url.path.hasSuffix("/media.m3u8") {
                    return (200, ["Content-Type": "application/vnd.apple.mpegurl"], Data("#EXTM3U\n#EXT-X-TARGETDURATION:4\n#EXTINF:4.0,\nseg0.ts\n".utf8))
                }
                return (200, ["Content-Type": "video/mp2t"], segment)
            }

            let srcA = VodSource(name: "示例源 A", baseURL: URL(string: "https://a.example.invalid")!, enabled: true) // l10n-ignore
            let srcB = VodSource(name: "示例源 B", baseURL: URL(string: "https://b.example.invalid")!, enabled: true) // l10n-ignore
            let dir = try ArtworkTestSupport.scratchFolder("rules073-r3-table")
            defer { try? FileManager.default.removeItem(at: dir) }
            let prefs = FlayerPreferencesStore(fileURL: dir.appendingPathComponent("prefs.json"))
            prefs.value.vodEnabled = true
            prefs.value.vodSources = [srcA, srcB]
            prefs.value.vodSupply.options.healthEnabled = true
            prefs.value.vodSupply.options.explanationsEnabled = true
            if row.pref != .none {
                prefs.value.setVodOptIn(.seriesSubscriptions, to: true)
                prefs.value.setVodOptIn(.subscriptionPreferences, to: true)
            }

            let library = MediaLibrary(databaseURL: dir.appendingPathComponent("library.sqlite"))
            defer { library.close() }
            let client = VodCMSClient(timeout: 5, configuration: Rules073LineOrderProtocol.configuration)
            let probe = VodProbe(perLineTimeout: 5, maxSampleBytes: 65_536, configuration: Rules073LineOrderProtocol.configuration)
            let store = VodStore(preferences: { prefs }, library: library, client: client, probe: probe, automaticSourceMaintenance: false)
            defer { store.itemStore.close() }
            store.playbackHasRoute = { true }
            Self.installDiscoveryPolicy(on: store, prefs: prefs)

            if row.pref != .none {
                let followPrefs: VodFollowPreferences = switch row.pref {
                case .none: .init()
                case .sourceB: .init(preferredSourceID: srcB.id)
                case .sourceA: .init(preferredSourceID: srcA.id)
                case .minHeight: .init(minimumHeight: 720)
                case .sharedLine: .init(preferredLine: "hd")
                }
                let rec = try store.discovery.subscribe(title: "时轨之门", year: 2024, preferences: followPrefs) // l10n-ignore
                if let timer = Mirror(reflecting: store.discovery).descendant("timer") as? Task<Void, Never> { timer.cancel() }
                if row.runFollowCheck {
                    _ = try await store.discovery.checkNow(rec.id)
                }
            }

            let title = Self.makeTitle(
                sources: [srcA, srcB],
                streamHosts: [srcA.id: "fast.example.invalid", srcB.id: "mid.example.invalid"],
                episodeCount: [srcA.id: 2, srcB.id: 2]
            )
            let selA = Self.makeSelection(srcA), selB = Self.makeSelection(srcB)
            let byName = ["A": selA, "B": selB]

            if row.probeB {
                await store.probeLines(for: title, forceRefresh: true).value
            } else {
                let aOnly = VodTitle(id: title.id, titleKey: title.titleKey, title: title.title, year: title.year, offers: [title.offers[0]])
                await store.probeLines(for: aOnly, forceRefresh: true).value
            }

            if row.failA {
                let ep1A = try #require(store.playbackSource(for: title, episode: 1, line: selA)?.url)
                store.recordPlaybackFault(for: ep1A, sourceID: srcA.id, cause: .openFailure)
            }
            if row.failB {
                let ep1B = try #require(store.playbackSource(for: title, episode: 1, line: selB)?.url)
                store.recordPlaybackFault(for: ep1B, sourceID: srcB.id, cause: .openFailure)
            }
            switch row.manual {
            case .none: break
            case .handA: store.switchLine(selA, for: title, reopenIfPlaying: false)
            case .handB: store.switchLine(selB, for: title, reopenIfPlaying: false)
            }
            if row.turnHealthOff {
                var off = prefs.value.vodSupply.options
                off.healthEnabled = false
                try store.setSupplyOptions(off)
            }

            let expectedSelections = row.expectedOrder.compactMap { byName[$0] }
            let decisions = store.decisions(for: title, episode: 1, honorManual: true)
            let explained = try store.explainLines(for: title, episode: 1)
            let subLine = store.subscriptionLine(for: title, episode: 1)

            #expect(decisions.map(\.line) == expectedSelections, "\(row.label): decisions order")
            #expect(explained.map(\.line) == expectedSelections, "\(row.label): explainLines order")
            #expect(decisions[1].reason == row.expectedSecondReason, "\(row.label): decisions 2nd reason")
            #expect(explained[1].reason == row.expectedSecondReason, "\(row.label): explainLines 2nd reason")
            #expect(subLine == row.expectedSubLine.flatMap { byName[$0] }, "\(row.label): subscriptionLine")
        }
    }

    @Test func r3ExcludedLineNeverStealsPreferenceAndReplacementUpgradeKeepsNoticeAndNextRoute() async throws {
        defer { Rules073LineOrderProtocol.clear() }
        let segment = Data(repeating: 0x00, count: 65_536)

        // Part 1: A and B share preferred line "hd", B is below global minimum bitrate, C has "other" at 2160p, A failed -> A stays first.
        Rules073LineOrderProtocol.install { request in
            guard let url = request.url else { return nil }
            if url.path.hasSuffix("/master.m3u8") {
                let streamInf: String
                switch url.host {
                case "a-stream.example.invalid": streamInf = "#EXT-X-STREAM-INF:BANDWIDTH=4000000,RESOLUTION=1920x1080"
                case "b-stream.example.invalid": streamInf = "#EXT-X-STREAM-INF:BANDWIDTH=500000,RESOLUTION=1920x1080"
                default: streamInf = "#EXT-X-STREAM-INF:BANDWIDTH=8000000,RESOLUTION=3840x2160"
                }
                return (200, ["Content-Type": "application/vnd.apple.mpegurl"], Data("#EXTM3U\n\(streamInf)\nmedia.m3u8\n".utf8))
            }
            if url.path.hasSuffix("/media.m3u8") {
                return (200, ["Content-Type": "application/vnd.apple.mpegurl"], Data("#EXTM3U\n#EXT-X-TARGETDURATION:4\n#EXTINF:4.0,\nseg0.ts\n".utf8))
            }
            return (200, ["Content-Type": "video/mp2t"], segment)
        }
        do {
            let srcA = VodSource(name: "示例源 A", baseURL: URL(string: "https://a.example.invalid")!, enabled: true) // l10n-ignore
            let srcB = VodSource(name: "示例源 B", baseURL: URL(string: "https://b.example.invalid")!, enabled: true) // l10n-ignore
            let srcC = VodSource(name: "示例源 C", baseURL: URL(string: "https://c.example.invalid")!, enabled: true) // l10n-ignore
            let dir = try ArtworkTestSupport.scratchFolder("rules073-r3-t2-excl")
            defer { try? FileManager.default.removeItem(at: dir) }
            let prefs = FlayerPreferencesStore(fileURL: dir.appendingPathComponent("prefs.json"))
            prefs.value.vodEnabled = true
            prefs.value.vodSources = [srcA, srcB, srcC]
            prefs.value.vodSupply.options.healthEnabled = true
            prefs.value.vodSupply.options.explanationsEnabled = true
            prefs.value.vodSupply.options.minimumBitrate = 2_000_000
            prefs.value.setVodOptIn(.seriesSubscriptions, to: true)
            prefs.value.setVodOptIn(.subscriptionPreferences, to: true)

            let library = MediaLibrary(databaseURL: dir.appendingPathComponent("library.sqlite"))
            defer { library.close() }
            let probe = VodProbe(perLineTimeout: 5, maxSampleBytes: 65_536, configuration: Rules073LineOrderProtocol.configuration)
            let store = VodStore(preferences: { prefs }, library: library, probe: probe, automaticSourceMaintenance: false)
            defer { store.itemStore.close() }
            store.playbackHasRoute = { true }
            Self.installDiscoveryPolicy(on: store, prefs: prefs)

            _ = try store.discovery.subscribe(title: "时轨之门", year: 2024, preferences: .init(preferredLine: "hd")) // l10n-ignore
            if let timer = Mirror(reflecting: store.discovery).descendant("timer") as? Task<Void, Never> { timer.cancel() }

            let epA = [VodEpisode(number: 1, label: "第1集", streamURL: URL(string: "https://a-stream.example.invalid/ep1/master.m3u8")!)] // l10n-ignore
            let epB = [VodEpisode(number: 1, label: "第1集", streamURL: URL(string: "https://b-stream.example.invalid/ep1/master.m3u8")!)] // l10n-ignore
            let epC = [VodEpisode(number: 1, label: "第1集", streamURL: URL(string: "https://c-stream.example.invalid/ep1/master.m3u8")!)] // l10n-ignore
            let title = VodTitle(
                id: "m:时轨之门|2024", titleKey: VodIdentity.titleKey(title: "时轨之门", year: 2024), // l10n-ignore
                title: "时轨之门", year: 2024, // l10n-ignore
                offers: [
                    VodOffer(source: srcA, vodID: "1", title: "时轨之门", year: 2024, lines: [VodPlayLine(index: 0, name: "hd", episodes: epA)], detailLoaded: true), // l10n-ignore
                    VodOffer(source: srcB, vodID: "1", title: "时轨之门", year: 2024, lines: [VodPlayLine(index: 0, name: "hd", episodes: epB)], detailLoaded: true), // l10n-ignore
                    VodOffer(source: srcC, vodID: "1", title: "时轨之门", year: 2024, lines: [VodPlayLine(index: 0, name: "other", episodes: epC)], detailLoaded: true), // l10n-ignore
                ]
            )
            let selA = VodLineSelection(sourceID: srcA.id, vodID: "1", lineName: "hd", lineIndex: 0)
            let selB = VodLineSelection(sourceID: srcB.id, vodID: "1", lineName: "hd", lineIndex: 0)
            let selC = VodLineSelection(sourceID: srcC.id, vodID: "1", lineName: "other", lineIndex: 0)

            await store.probeLines(for: title, forceRefresh: true).value
            let ep1A = try #require(store.playbackSource(for: title, episode: 1, line: selA)?.url)
            store.recordPlaybackFault(for: ep1A, sourceID: srcA.id, cause: .openFailure)

            let decs = store.decisions(for: title, episode: 1, honorManual: true)
            let eligible = decs.filter(\.eligible)
            #expect(eligible.map(\.line) == [selA, selC], "excluded B must not steal preference from A")
            #expect(decs.first { $0.line == selB }?.reason == .lowBitrate)
            #expect(store.subscriptionLine(for: title, episode: 1) == selA)
        }

        // Part 2: Recorded upgrade to A (1080p) over Low (720p), A fails, equal-height B (1080p) replaces A:
        //         decisions marks B as .followQualityUpgrade, nextEpisode advances to B, notice names B (never A), and playback stores B.
        Rules073LineOrderProtocol.install { request in
            guard let url = request.url else { return nil }
            if url.path.contains("/api.php/provide/vod") {
                let (lineName, streamHost): (String, String) = switch url.host {
                case "low.example.invalid": ("低清线", "low-stream.example.invalid") // l10n-ignore
                case "a.example.invalid": ("专线A", "a-stream.example.invalid") // l10n-ignore
                default: ("专线B", "b-stream.example.invalid") // l10n-ignore
                }
                let payload: [String: Any] = [
                    "code": 1, "page": 1, "pagecount": 1, "total": 1, "limit": 20,
                    "list": [[
                        "vod_id": "1", "vod_name": "晴空物语", "vod_year": "2024", // l10n-ignore
                        "vod_play_from": lineName,
                        "vod_play_url": "第1集$https://\(streamHost)/ep1/master.m3u8#第2集$https://\(streamHost)/ep2/master.m3u8", // l10n-ignore
                    ]],
                ]
                let data = try! JSONSerialization.data(withJSONObject: payload)
                return (200, ["Content-Type": "application/json"], data)
            }
            if url.path.hasSuffix("/master.m3u8") {
                let res = url.host == "low-stream.example.invalid" ? "1280x720" : "1920x1080"
                return (200, ["Content-Type": "application/vnd.apple.mpegurl"],
                        Data("#EXTM3U\n#EXT-X-STREAM-INF:BANDWIDTH=2000000,RESOLUTION=\(res)\nmedia.m3u8\n".utf8))
            }
            if url.path.hasSuffix("/media.m3u8") {
                return (200, ["Content-Type": "application/vnd.apple.mpegurl"],
                        Data("#EXTM3U\n#EXT-X-TARGETDURATION:4\n#EXTINF:4.0,\nseg0.ts\n".utf8))
            }
            return (200, ["Content-Type": "video/mp2t"], segment)
        }
        do {
            let srcLow = VodSource(name: "示例源 Low", baseURL: URL(string: "https://low.example.invalid")!, enabled: true) // l10n-ignore
            let srcA = VodSource(name: "示例源 A", baseURL: URL(string: "https://a.example.invalid")!, enabled: true) // l10n-ignore
            let srcB = VodSource(name: "示例源 B", baseURL: URL(string: "https://b.example.invalid")!, enabled: true) // l10n-ignore
            let dir = try ArtworkTestSupport.scratchFolder("rules073-r3-t2-up")
            defer { try? FileManager.default.removeItem(at: dir) }
            let prefs = FlayerPreferencesStore(fileURL: dir.appendingPathComponent("prefs.json"))
            prefs.value.vodEnabled = true
            prefs.value.persistHistory = true
            prefs.value.vodSources = [srcLow, srcA, srcB]
            prefs.value.vodSupply.options.healthEnabled = true
            prefs.value.vodSupply.options.explanationsEnabled = true
            prefs.value.setVodOptIn(.seriesSubscriptions, to: true)
            prefs.value.setVodOptIn(.subscriptionPreferences, to: true)
            prefs.value.setVodOptIn(.subscriptionUpgrades, to: true)

            let library = MediaLibrary(databaseURL: dir.appendingPathComponent("library.sqlite"))
            defer { library.close() }
            let client = VodCMSClient(timeout: 5, configuration: Rules073LineOrderProtocol.configuration)
            let probe = VodProbe(perLineTimeout: 5, maxSampleBytes: 65_536, configuration: Rules073LineOrderProtocol.configuration)
            let store = VodStore(preferences: { prefs }, library: library, client: client, probe: probe, automaticSourceMaintenance: false)
            defer { store.itemStore.close() }
            store.playbackHasRoute = { true }
            Self.installDiscoveryPolicy(on: store, prefs: prefs)

            let eps: (String) -> [VodEpisode] = { host in
                [
                    VodEpisode(number: 1, label: "第1集", streamURL: URL(string: "https://\(host)/ep1/master.m3u8")!), // l10n-ignore
                    VodEpisode(number: 2, label: "第2集", streamURL: URL(string: "https://\(host)/ep2/master.m3u8")!), // l10n-ignore
                ]
            }
            let title = VodTitle(
                id: "m:晴空物语|2024", titleKey: VodIdentity.titleKey(title: "晴空物语", year: 2024), // l10n-ignore
                title: "晴空物语", year: 2024, // l10n-ignore
                offers: [
                    VodOffer(source: srcLow, vodID: "1", title: "晴空物语", year: 2024, lines: [VodPlayLine(index: 0, name: "低清线", episodes: eps("low-stream.example.invalid"))], detailLoaded: true), // l10n-ignore
                    VodOffer(source: srcA, vodID: "1", title: "晴空物语", year: 2024, lines: [VodPlayLine(index: 0, name: "专线A", episodes: eps("a-stream.example.invalid"))], detailLoaded: true), // l10n-ignore
                    VodOffer(source: srcB, vodID: "1", title: "晴空物语", year: 2024, lines: [VodPlayLine(index: 0, name: "专线B", episodes: eps("b-stream.example.invalid"))], detailLoaded: true), // l10n-ignore
                ]
            )
            let selLow = VodLineSelection(sourceID: srcLow.id, vodID: "1", lineName: "低清线", lineIndex: 0) // l10n-ignore
            let selA = VodLineSelection(sourceID: srcA.id, vodID: "1", lineName: "专线A", lineIndex: 0) // l10n-ignore
            let selB = VodLineSelection(sourceID: srcB.id, vodID: "1", lineName: "专线B", lineIndex: 0) // l10n-ignore

            let rec = try store.discovery.subscribe(title: "晴空物语", year: 2024, preferences: .init(minimumHeight: 720, allowUpgrade: true)) // l10n-ignore
            if let timer = Mirror(reflecting: store.discovery).descendant("timer") as? Task<Void, Never> { timer.cancel() }
            store.discovery.playback(title: title, episode: 1, selection: selLow, height: 720, finished: true)
            let checked = try await store.discovery.checkNow(rec.id)
            #expect(checked.lastUpgrade?.sourceID == srcA.id && checked.lastUpgrade?.height == 1080)

            // Play episode 1 on srcLow so nextEpisode has the active row, and record a playback failure on srcA.
            let ep1A = try #require(store.playbackSource(for: title, episode: 1, line: selA)?.url)
            store.recordPlaybackFault(for: ep1A, sourceID: srcA.id, cause: .openFailure)
            let ep1Low = try #require(store.playbackSource(for: title, episode: 1, line: selLow)?.url)
            let ep1ID = try #require(VodURLCodec.decode(ep1Low))

            // Decisions & subscriptionLine pick B and preserve .followQualityUpgrade!
            let decs = store.decisions(for: title, episode: 2, honorManual: true)
            #expect(decs.first?.line == selB && decs.first?.reason == .followQualityUpgrade)
            #expect(store.subscriptionLine(for: title, episode: 2) == selB)

            // nextEpisode (via nextRoute) advances to episode 2 on B and arms pendingPromotion for B.
            let next = try #require(await store.nextEpisode(after: ep1ID, currentURL: ep1Low, allowed: { true }))
            #expect(next.number == 2)
            let ep2Source = try #require(next.source())
            let storedRow = try #require(store.storedItem(for: ep2Source.url))
            #expect(storedRow.sourceID == srcB.id && storedRow.line == "专线B") // l10n-ignore

            let attempt = try #require(store.beginLinePromotion(for: ep2Source.url))
            #expect(attempt.selection == selB)
            let provider = store.makeProvider()
            _ = try await VodDriveProvider.$promotionAttempt.withValue(attempt) {
                try await provider.resolve(ep2Source)
            }
            let promotion = try #require(store.confirmedLinePromotion(attempt, observedHeight: 1080))
            #expect(promotion.sourceID == srcB.id && promotion.lineName == "专线B" && promotion.height == 1080) // l10n-ignore

            // Notice text names B and never names replaced A.
            let notice = VodUpgradeNoticeRules.text(for: promotion, sourceName: srcB.name)
            #expect(notice.contains(srcB.name) && notice.contains("专线B")) // l10n-ignore
            #expect(!notice.contains(srcA.name) && !notice.contains("专线A")) // l10n-ignore

            // Recording playback stores B (never replaced A).
            store.recordSubscriptionPlayback(for: ep2Source.url, finished: false, observedHeight: 1080)
            let afterPlay = try #require(store.discovery.list().first)
            #expect(afterPlay.previousSourceID == srcB.id && afterPlay.previousLine == "专线B") // l10n-ignore
        }
    }

    private static func comparisonSource(_ label: String) -> VodSource {
        VodSource(name: label, baseURL: URL(string: "https://\(label).example.invalid")!, enabled: true)
    }

    @Test func f2UnmeasuredEpisodeOneUsesTwelveEpisodeLineBeforeSingleEpisodeLine() throws {
        let a = Self.comparisonSource("a"), b = Self.comparisonSource("b")
        let (store, _, library, dir) = try Self.makeStore(sources: [a, b])
        defer { store.itemStore.close(); library.close(); try? FileManager.default.removeItem(at: dir) }
        let title = Self.makeTitle(sources: [a, b], episodeCount: [a.id: 1, b.id: 12])
        let bLine = Self.makeSelection(b)
        let bURL = try #require(store.playbackSource(for: title, episode: 1, line: bLine)?.url)
        store.recordPlaybackFault(for: bURL, sourceID: b.id, cause: .openFailure)

        #expect(store.probeResultsByTitleKey[title.titleKey] == nil)
        #expect(store.chosenLine(for: title, episode: 1) == bLine)
        let rows = try store.explainLines(for: title, episode: 1)
        #expect(rows.map(\.episodeCount) == [12, 1])
        #expect(rows.map(\.reason) == [.chosen, .unprobed])
    }

    @Test func f2EqualUnmeasuredEpisodeCountsUseFaultBeforeHigherHealth() throws {
        let a = Self.comparisonSource("a"), b = Self.comparisonSource("b")
        let (store, _, library, dir) = try Self.makeStore(sources: [a, b])
        defer { store.itemStore.close(); library.close(); try? FileManager.default.removeItem(at: dir) }
        let title = Self.makeTitle(sources: [a, b], episodeCount: [a.id: 2, b.id: 2])
        let aLine = Self.makeSelection(a), bLine = Self.makeSelection(b)
        store.recordSupplyHealth([(a.id, nil), (a.id, nil)])
        #expect(store.chosenLine(for: title, episode: 1) == aLine)
        let aURL = try #require(store.playbackSource(for: title, episode: 1, line: aLine)?.url)
        store.recordPlaybackFault(for: aURL, sourceID: a.id, cause: .openFailure)

        let rows = try store.explainLines(for: title, episode: 1)
        #expect(rows.map(\.line) == [bLine, aLine])
        #expect(rows.map(\.reason) == [.chosen, .unprobed])
        #expect(rows.first?.healthPercent == 50)
        #expect((rows.last?.healthPercent ?? 0) > 50)
    }

    // An offline catalogue and transport. A/B have the same line name and height; C has another name.
    private static func withFollowComparison(
        counts: [Int], upgrades: Bool = false,
        body: @MainActor (VodStore, VodTitle, [VodLineSelection]) async throws -> Void
    ) async throws {
        let sources = ["a", "b", "c"].prefix(counts.count).map { Self.comparisonSource($0) }
        let byID = Dictionary(uniqueKeysWithValues: zip(sources.map(\.id), counts))
        let hosts = Dictionary(uniqueKeysWithValues: sources.map { ($0.id, $0.baseURL.host!) })
        var title = Self.makeTitle(sources: sources, streamHosts: hosts, episodeCount: byID)
        if sources.count == 3 { title.offers[2].lines[0].name = "other" }
        let selections = title.offers.map { Self.makeSelection($0.source, line: $0.lines[0].name) }
        let lines = Dictionary(uniqueKeysWithValues: title.offers.map { ($0.source.baseURL.host!, $0.lines[0]) })
        let segment = Data(repeating: 0, count: 65_536)
        Rules073LineOrderProtocol.install { request in
            guard let url = request.url, let host = url.host, let line = lines[host] else { return nil }
            if url.path.contains("/api.php/provide/vod") {
                let playlist = line.episodes.map { $0.label + "$" + $0.streamURL.absoluteString }.joined(separator: "#")
                let item = ["vod_id": "1", "vod_name": "时轨之门", "vod_year": "2024", // l10n-ignore
                            "vod_play_from": line.name, "vod_play_url": playlist]
                let payload: [String: Any] = ["code": 1, "page": 1, "pagecount": 1, "total": 1, "limit": 20, "list": [item]]
                return (200, ["Content-Type": "application/json"], try! JSONSerialization.data(withJSONObject: payload))
            }
            if url.path.hasSuffix("/master.m3u8") {
                let bitrate = host == "b.example.invalid" ? 2_000_000_000 : 10_000
                return (200, ["Content-Type": "application/vnd.apple.mpegurl"],
                        Data("#EXTM3U\n#EXT-X-STREAM-INF:BANDWIDTH=\(bitrate),RESOLUTION=1920x1080\nmedia.m3u8\n".utf8))
            }
            if url.path.hasSuffix("/media.m3u8") {
                return (200, ["Content-Type": "application/vnd.apple.mpegurl"],
                        Data("#EXTM3U\n#EXT-X-TARGETDURATION:4\n#EXTINF:4.0,\nseg0.ts\n".utf8))
            }
            if url.path.hasSuffix("/seg0.ts") { return (200, ["Content-Type": "video/mp2t"], segment) }
            return nil
        }
        defer { Rules073LineOrderProtocol.clear() }
        let dir = try ArtworkTestSupport.scratchFolder("rules073-follow-ranking")
        defer { try? FileManager.default.removeItem(at: dir) }
        let prefs = FlayerPreferencesStore(fileURL: dir.appendingPathComponent("prefs.json"))
        prefs.value.vodEnabled = true
        prefs.value.vodSources = sources
        prefs.value.vodSupply.options.healthEnabled = true
        prefs.value.vodSupply.options.explanationsEnabled = true
        prefs.value.setVodOptIn(.seriesSubscriptions, to: true)
        prefs.value.setVodOptIn(.subscriptionPreferences, to: true)
        prefs.value.setVodOptIn(.subscriptionUpgrades, to: upgrades)
        let library = MediaLibrary(databaseURL: dir.appendingPathComponent("library.sqlite"))
        defer { library.close() }
        let client = VodCMSClient(timeout: 5, configuration: Rules073LineOrderProtocol.configuration)
        let probe = VodProbe(perLineTimeout: 5, maxSampleBytes: 65_536, configuration: Rules073LineOrderProtocol.configuration)
        let store = VodStore(preferences: { prefs }, library: library, client: client, probe: probe, automaticSourceMaintenance: false)
        defer { store.itemStore.close() }
        store.playbackHasRoute = { true }
        Self.installDiscoveryPolicy(on: store, prefs: prefs)
        try await body(store, title, selections)
    }

    private static func stopFollowTimer(_ store: VodStore) {
        (Mirror(reflecting: store.discovery).descendant("timer") as? Task<Void, Never>)?.cancel()
    }

    @Test func f2MinimumHeightOnlyFollowsTwelveEpisodesOverTwoAtSameVerifiedHeight() async throws {
        try await Self.withFollowComparison(counts: [2, 12]) { store, title, lines in
            let r = try store.discovery.subscribe(title: title.title, year: title.year, preferences: .init(minimumHeight: 720))
            Self.stopFollowTimer(store)
            _ = try await store.discovery.checkNow(r.id)
            await store.probeLines(for: title, forceRefresh: true).value
            #expect(store.discovery.heightFloor(for: title, episode: 1)?.known == [lines[0]: 1080, lines[1]: 1080])
            #expect(store.rankedProbeResults(for: title).map(\.episodeCount) == [12, 2])
            #expect(store.subscriptionLine(for: title, episode: 1) == lines[1])
            #expect(store.chosenLine(for: title, episode: 1) == lines[1])
        }
    }

    @Test func f2EqualPreferenceKeepsAnnouncedUpgradeEvenAfterOfferOrderChanges() async throws {
        try await Self.withFollowComparison(counts: [2, 12], upgrades: true) { store, title, lines in
            let r = try store.discovery.subscribe(title: title.title, year: title.year,
                                                  preferences: .init(minimumHeight: 720, allowUpgrade: true))
            store.discovery.playback(title: title, episode: 1, selection: lines[0], height: 720, finished: true)
            Self.stopFollowTimer(store)
            let checked = try await store.discovery.checkNow(r.id)
            #expect(checked.lastUpgrade?.sourceID == lines[0].sourceID)
            #expect(checked.lastUpgrade?.episode == 2 && checked.lastUpgrade?.height == 1080)
            var reordered = title
            reordered.offers.reverse()
            await store.probeLines(for: reordered, forceRefresh: true).value
            #expect(store.discovery.heightFloor(for: reordered, episode: 2)?.known == [lines[0]: 1080, lines[1]: 1080])
            #expect(store.rankedProbeResults(for: reordered).first?.selection == lines[1])
            #expect(store.subscriptionLine(for: reordered, episode: 2) == lines[0])
            let rows = try store.explainLines(for: reordered, episode: 2)
            #expect(rows.first?.line == lines[0] && rows.first?.reason == .followQualityUpgrade)
        }
    }

    @Test func b1FaultedAnnouncedUpgradeTransfersToEquallyPreferredCleanLine() async throws {
        try await Self.withFollowComparison(counts: [2, 2], upgrades: true) { store, title, lines in
            // Background checks announce B (the first configured source). Playback offers A first.
            let (b, a) = (lines[0], lines[1])
            let r = try store.discovery.subscribe(title: title.title, year: title.year,
                                                  preferences: .init(minimumHeight: 720, allowUpgrade: true))
            store.discovery.playback(title: title, episode: 1, selection: b, height: 720, finished: true)
            Self.stopFollowTimer(store)
            let checked = try await store.discovery.checkNow(r.id)
            #expect(checked.lastUpgrade?.sourceID == b.sourceID)
            #expect(checked.lastUpgrade?.episode == 2 && checked.lastUpgrade?.height == 1080)
            var reordered = title
            reordered.offers.reverse()
            await store.probeLines(for: reordered, forceRefresh: true).value
            #expect(store.discovery.heightFloor(for: reordered, episode: 2)?.known == [a: 1080, b: 1080])
            let before = try #require(store.subscriptionRecommendation(for: reordered, episode: 2))
            #expect(before.line == b && before.isUpgrade)

            let url = try #require(store.playbackSource(for: reordered, episode: 2, line: b)?.url)
            store.recordPlaybackFault(for: url, sourceID: b.sourceID, cause: .openFailure)
            let samples = store.rankedProbeResults(for: reordered)
            let order = VodProbe.rank(samples, manualChoice: nil, sourceHealth: [:], playbackFaults: [b.sourceID: 1]).map(\.selection)
            #expect(order == [a, b])
            let actual = try #require(store.subscriptionRecommendation(for: reordered, episode: 2, order: order))
            #expect(actual.line == a && actual.isUpgrade)
            #expect(store.chosenLine(for: reordered, episode: 2) == a)
            let probes = Dictionary(uniqueKeysWithValues: samples.map { ($0.selection, $0) })
            let promotion = try #require(store.discovery.confirmedPromotion(for: reordered, episode: 2, line: a, probes: probes,
                observedHeight: 1080, order: order, playbackFaultSourceIDs: [b.sourceID]))
            #expect(promotion.sourceID == a.sourceID && promotion.lineName == a.lineName && promotion.height == 1080)
        }
    }

    @Test func f3OnlyOwnSourceFaultCanExplainLosingToFollowedLine() async throws {
        try await Self.withFollowComparison(counts: [2, 2, 12]) { store, title, lines in
            let (a, b, c) = (lines[0], lines[1], lines[2])
            let r = try store.discovery.subscribe(title: title.title, year: title.year,
                                                  preferences: .init(preferredLine: "hd", minimumHeight: 720))
            Self.stopFollowTimer(store)
            _ = try await store.discovery.checkNow(r.id)
            await store.probeLines(for: title, forceRefresh: true).value
            #expect(store.discovery.heightFloor(for: title, episode: 1)?.known == [a: 1080, b: 1080, c: 1080])
            #expect(store.rankedProbeResults(for: title).map(\.selection) == [c, a, b])
            #expect(store.subscriptionLine(for: title, episode: 1) == a)
            for line in [a, c] {
                let url = try #require(store.playbackSource(for: title, episode: 1, line: line)?.url)
                store.recordPlaybackFault(for: url, sourceID: line.sourceID, cause: .openFailure)
            }
            let rows = try store.explainLines(for: title, episode: 1)
            #expect(rows.map(\.line) == [b, c, a])
            #expect(rows.map(\.reason) == [.chosen, .lowerRank, .sourcePlaybackFault])
            store.confirmedPlayback(sourceID: c.sourceID)
            #expect(store.subscriptionLine(for: title, episode: 1) == b)
            store.confirmedPlayback(sourceID: a.sourceID)
            #expect(store.subscriptionLine(for: title, episode: 1) == a)
        }
    }
}
