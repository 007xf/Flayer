import Foundation
import Testing

@testable import Flayer

/// Only for tests: translate the exact anonymous metadata contract onto a synthetic local server.
private struct DiscoveryLocalChartTransport: ArtworkTransport {
    let base: URL
    func send(_ r: ArtworkHTTPRequest) async throws -> ArtworkHTTPResponse {
        guard base.host == "127.0.0.1", r.url.scheme == "https", r.url.host == "api.bgm.tv",
            ["/calendar", "/v0/search/subjects"].contains(r.url.path), !r.followsRedirects
        else { throw VodFollowError.invalidInput }
        var local = URLComponents(url: base, resolvingAgainstBaseURL: false)!
        local.path = r.url.path
        local.query = r.url.query
        var request = URLRequest(url: local.url!)
        request.httpMethod = r.method
        request.httpBody = r.body
        for (k, v) in r.headers { request.setValue(v, forHTTPHeaderField: k) }
        let config = BoundedHTTPTransfer.hardenedConfiguration(timeout: 2)
        let response = try await BoundedHTTPTransfer(configuration: config, maximumBytes: 200_000, redirects: .refuse).run(request)
        return .init(status: response.http.statusCode, body: response.data)
    }
}
@MainActor @Suite("VOD discovery end-to-end loopback only")
struct VodDiscoveryLoopbackTests {
    @Test func subscriptionSendsOnlyOriginalQueryUntilAlternativeScriptsEnabled() async throws {
        let server = try LoopbackHTTPServer { _ in .json(["code": 1, "page": 1, "pagecount": 1, "total": 0, "limit": 10, "list": []]) }
        let base = try await server.start()
        defer { server.stop() }
        let source = VodSource(name: "Test", baseURL: base)
        let r = VodFollowRecord(
            id: UUID(), title: "測試序列", year: 2026, season: nil, subscribedAt: Date(), watchedThrough: 0, preferences: .init(),
            nextCheck: Date())
        let catalog = VodCatalog(client: VodCMSClient(timeout: 2))
        var options = VodSupplyOptions()
        _ = try await VodFollowCatalog.lookup(
            r, sources: [source], catalog: catalog, probe: VodProbe(), quality: false, options: options, allowed: { true })
        #expect(server.requests.compactMap { $0.query["wd"] } == ["測試序列"])
        server.clearRequests()
        options.variantSearch = true
        _ = try await VodFollowCatalog.lookup(
            r, sources: [source], catalog: catalog, probe: VodProbe(), quality: false, options: options, allowed: { true })
        #expect(Set(server.requests.compactMap { $0.query["wd"] }) == Set(["測試序列", "测试序列"]))
    }
    @Test func upcomingUpdateCrossSourceFailoverAndMetadataSearchRequireUserAction() async throws {
        let a = try LoopbackHTTPServer { _ in .init(status: 503) }
        let b = try LoopbackHTTPServer { _ in
            .json(["code": 1, "page": 1, "pagecount": 1, "total": 0, "limit": 10, "list": []])
        }
        let old = try await a.start()
        let new = try await b.start()
        defer {
            a.stop()
            b.stop()
        }
        let t = "Synthetic Overlook"
        let arr = [VodSource(name: "Old", baseURL: old), VodSource(name: "Replacement", baseURL: new)]
        let catalog = VodCatalog(client: VodCMSClient(timeout: 2))
        let c = VodDiscoveryCenter(
            file: nil, master: { true },
            lookup: { r, q, allowed in
                try await VodFollowCatalog.lookup(r, sources: arr, catalog: catalog, probe: VodProbe(), quality: q, allowed: allowed)
            }, charts: { _, _ in [] }, scheduling: false)
        try c.setEnabled(.subscriptions, true)
        try c.setEnabled(.upcoming, true)
        let row = try c.subscribeUpcoming(title: t, year: 2026)
        await #expect(throws: VodFollowError.unavailable) { try await c.checkNow(row.id) }
        #expect(try c.pendingEvents().isEmpty)
        let first: [String: Any] = [
            "vod_name": t, "vod_year": "2026", "vod_id": 77, "vod_play_from": "native",
            "vod_play_url": "E1$\(new.absoluteString)/must-not-fetch.m3u8",
        ]
        let next: [String: Any] = [
            "vod_name": t, "vod_year": "2026", "vod_id": 77, "vod_play_from": "native",
            "vod_play_url": "E1$\(new.absoluteString)/must-not-fetch.m3u8#E2$\(new.absoluteString)/must-not-fetch.m3u8",
        ]
        func fixture(_ item: [String: Any]) -> LoopbackHTTPServer.Response {
            .json(["code": 1, "page": 1, "pagecount": 1, "total": 1, "limit": 10, "list": [item]])
        }
        let one = fixture(first)
        let two = fixture(next)
        b.setRoute { _ in one }
        _ = try await c.checkNow(row.id)
        b.setRoute { _ in two }
        _ = try await c.checkNow(row.id)
        #expect(try c.pendingEvents().map(\.kind) == [.firstAvailable, .episodesAdded])
        #expect(try c.pendingEvents().last?.episodes == [2])
        #expect(b.requests.count == 3 && b.requests.allSatisfy { $0.query["ac"] == "videolist" && $0.query["wd"] == t })
        #expect(a.requests.count == 3)
        let chart = try LoopbackHTTPServer { q in
            if q.path == "/calendar" {
                return .json([["weekday": ["id": 3], "items": [["id": 1, "type": 2, "name": t, "air_date": "2026-11-05"]]]])
            }
            return .json(["data": [["id": 2, "name": t, "type": 2]]])
        }
        let chartBase = try await chart.start()
        defer { chart.stop() }
        let queue = ArtworkRequestQueue(transport: DiscoveryLocalChartTransport(base: chartBase), minimumInterval: 0)
        let cc = VodDiscoveryCenter(
            file: nil, master: { true },
            lookup: { _, _, _ in
                Issue.record("Chart is metadata only")
                return .init()
            },
            charts: { k, allowed in try await VodBangumiCharts.fetch(k, queue: queue, permitted: allowed) }, scheduling: false)
        try cc.setEnabled(.calendar, true)
        try cc.setEnabled(.popular, true)
        let entry = try #require(try await cc.chart(.calendar, weekday: 3).entries.first)
        _ = try await cc.chart(.popular)
        #expect(try cc.searchTitle(for: entry, from: .calendar) == t)
        #expect(b.requests.count == 3 && chart.requests.map(\.method) == ["GET", "POST"])
        #expect(chart.requests.allSatisfy { $0.header("cookie") == nil && $0.header("authorization") == nil })
    }
}
