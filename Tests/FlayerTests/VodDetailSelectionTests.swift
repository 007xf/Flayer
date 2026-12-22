import Foundation
import Testing
@testable import Flayer

/// Stateless responses for synthetic catalog searches and unsuccessful probes. Intercept every
/// request from both clients: these integration cases need no listener, DNS, or real HTTP server.
private final class VodDetailFixtureProtocol: URLProtocol, @unchecked Sendable {
    static func config(_: TimeInterval) -> URLSessionConfiguration {
        let c = URLSessionConfiguration.ephemeral
        c.protocolClasses = [VodDetailFixtureProtocol.self]
        return c
    }
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}
    override func startLoading() {
        guard let url = request.url else { return }
        let rows: [String]
        switch url.host {
        case "near.example.invalid": rows = ["2024"]
        case "exact.example.invalid", "other.example.invalid": rows = ["2025"]
        case "same.example.invalid": rows = ["2025", "2025"]
        case "ambiguous.example.invalid": rows = ["", "2022"]
        case "undated.example.invalid": rows = [""]
        default: rows = []
        }
        let ac = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.first { $0.name == "ac" }?.value
        let mime: String
        let bytes: Data
        if ac == "videolist" || ac == "detail" {
            let items = rows.enumerated().map { (index, year) in
                ["vod_id": "\(index + 1)", "vod_name": "时轨之门", "vod_year": year, // l10n-ignore
                 "vod_play_from": "fixture", "vod_play_url": "01$https://media.example.invalid/fixture.mp4"]
            }
            let body: [String: Any] = ["code": 1, "page": 1, "pagecount": 1, "limit": 20, "total": items.count, "list": items]
            guard let data = try? JSONSerialization.data(withJSONObject: body) else { return }
            bytes = data; mime = "application/json"
        } else {
            bytes = Data("not media".utf8); mime = "text/html"
        }
        guard let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil,
                                             headerFields: ["Content-Type": mime]) else { return }
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: bytes)
        client?.urlProtocolDidFinishLoading(self)
    }
}

@MainActor @Suite("VOD detail: source identity, cooldown and visibility")
struct VodDetailSelectionTests {
    private func source(_ host: String) throws -> VodSource {
        try VodSource(name: host, address: "https://\(host).example.invalid")
    }
    private func title(_ source: VodSource) -> VodTitle {
        let name = "时轨之门" // l10n-ignore
        let line = VodPlayLine(index: 0, name: "fixture", episodes: [
            VodEpisode(number: 1, label: "01", streamURL: URL(string: "https://media.example.invalid/a.mp4")!),
            VodEpisode(number: 2, label: "02", streamURL: URL(string: "https://media.example.invalid/b.mp4")!)
        ])
        let offer = VodOffer(source: source, vodID: "main", title: name, year: 2025, lines: [line], detailLoaded: true)
        return VodTitle(id: "open-id", titleKey: VodIdentity.titleKey(title: name, year: 2025),
                        title: name, year: 2025, offers: [offer])
    }
    private func withStore(_ sources: [VodSource],
                           _ body: (VodStore, FlayerPreferencesStore) async throws -> Void) async throws {
        let dir = try ArtworkTestSupport.scratchFolder("vod")
        defer { try? FileManager.default.removeItem(at: dir) }
        let prefs = FlayerPreferencesStore(fileURL: dir.appendingPathComponent("prefs.json"))
        prefs.value.vodEnabled = true
        prefs.value.vodSources = sources
        let library = MediaLibrary(databaseURL: dir.appendingPathComponent("lib.sqlite"), drives: RemoteDriveRegistry())
        defer { library.close() }
        let store = VodStore(preferences: { prefs }, library: library,
                             client: VodCMSClient(configuration: VodDetailFixtureProtocol.config),
                             probe: VodProbe(configuration: VodDetailFixtureProtocol.config),
                             automaticSourceMaintenance: false)
        defer { store.itemStore.close() }
        try await body(store, prefs)
    }

    @Test func searchOtherSourcesKeepsOriginalIdentityAndOneUnambiguousOfferPerSource() async throws {
        let base = try source("base")
        let near = try source("near"), exact = try source("exact"), ambiguous = try source("ambiguous")
        let undated = try source("undated"), other = try source("other"), same = try source("same")
        let before = title(base)
        try await withStore([base, near, exact, ambiguous, undated, other, same]) { store, _ in
            await store.openDetail(for: before, autoProbe: false).value
            await store.findMoreSources(for: before).value
            let after = try #require(store.selectedTitle)
            #expect(after.id == before.id && after.titleKey == before.titleKey)
            let ids = after.offers.map(\.source.id)
            #expect(!ids.contains(near.id))
            #expect(!ids.contains(ambiguous.id))
            #expect(ids == [base.id, exact.id, undated.id, other.id, same.id])
        }
    }

    @Test(arguments: [false, true]) func hiddenOrCoolingSourceHasNoFallbackButtonOrHandoff(adult: Bool) async throws {
        var fixture = try source("base")
        fixture.adult = adult
        let s = fixture, item = title(s)
        try await withStore([s]) { store, prefs in
            prefs.value.vodSupply.options.hideAdult = false
            prefs.value.vodSupply.options.healthEnabled = false
            await store.probeLines(for: item, forceRefresh: true).value
            let before = store.detailData(for: item, watch: .empty)
            try #require(VodDetailRules.canFallbackPlay(before))
            prefs.value.vodSupply.options.healthEnabled = true
            if adult {
                prefs.value.vodSupply.options.hideAdult = true
            } else {
                for _ in 0..<3 { store.recordSupplyHealth([(s.id, .timeout)]) }
                try #require(store.sourceHealth[s.id]?.retryAt != nil)
            }
            #expect(store.playbackSourceAllowingUnverified(for: item, episode: 1) == nil)
            #expect(!VodDetailRules.canFallbackPlay(store.detailData(for: item, watch: .empty)))
            if !adult {
                prefs.value.vodSupply.options.healthEnabled = false
                #expect(store.playbackSourceAllowingUnverified(for: item, episode: 1) != nil)
                #expect(VodDetailRules.canFallbackPlay(store.detailData(for: item, watch: .empty)))
            }
        }
    }
}
