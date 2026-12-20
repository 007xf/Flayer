import Foundation
import Testing

@testable import Flayer

private actor DiscoveryHTTP: ArtworkTransport {
    var requests: [ArtworkHTTPRequest] = []
    func send(_ request: ArtworkHTTPRequest) async throws -> ArtworkHTTPResponse {
        requests.append(request)
        return .init(status: 200, body: request.url.path == "/calendar" ? Self.calendar : Self.popular)
    }
    static let calendar = Data(
        #"[{"weekday":{"id":7},"items":[{"id":11,"name":"Orig","name_cn":"首播","type":2,"air_date":"2026-01-04"},{"id":11,"name":"Duplicate","type":2},{"id":12,"name":"Book","type":1},{"id":13,"name":"Rating restricted","nsfw":true,"type":2}]},{"weekday":{"id":1},"items":[{"id":15,"name":"Monday","type":2}]}]"#
            .utf8)
    static let popular = Data(
        #"{"data":[{"id":22,"name":"Top","name_cn":"","type":2,"date":"2024-03-09"},{"id":23,"name":"Next","type":2}]}"#.utf8)
}
/// Fixed hostname + canned responses; the actual CMS parser, request builder and catalog merge all run.
private final class DiscoveryProtocol: URLProtocol, @unchecked Sendable {
    override class func canInit(with request: URLRequest) -> Bool { request.url?.host?.hasSuffix(".fixture.invalid") == true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        guard let url = request.url, let host = url.host else { return }
        let year = host.hasPrefix("new") ? "2026" : "2019"
        let list: [String: Any] = [
            "vod_id": host.hasPrefix("mirror") ? "77" : "a", "vod_name": "Synthetic", "vod_year": year,
            "vod_play_from": "main",
            "vod_play_url":
                "E01$https://media.fixture.invalid/1.m3u8#E03$https://media.fixture.invalid/3.m3u8#SP$https://media.fixture.invalid/sp.m3u8",
        ]
        let data = try! JSONSerialization.data(withJSONObject: [
            "code": 1, "page": 1, "pagecount": 1, "total": 1, "limit": 20, "list": [list],
        ])
        client?.urlProtocol(
            self,
            didReceive: HTTPURLResponse(
                url: url, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: ["Content-Type": "application/json"])!,
            cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: data)
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
}

@MainActor @Suite("VOD metadata-only charts and discovery adapters")
struct VodDiscoveryAdaptersTests {
    @Test func anonymousBangumiRequestsCorrectRankingAndCalendarContract() async throws {
        let transport = DiscoveryHTTP()
        let queue = ArtworkRequestQueue(transport: transport, clock: FakeArtworkClock(), minimumInterval: 0)
        let calendar = try await VodBangumiCharts.fetch(.calendar, queue: queue, permitted: { true })
        let popular = try await VodBangumiCharts.fetch(.popular, queue: queue, permitted: { true })
        let requests = await transport.requests
        #expect(
            requests.count == 2
                && requests.allSatisfy {
                    $0.url.scheme == "https" && $0.url.host == "api.bgm.tv" && !$0.isImage && !$0.followsRedirects
                })
        #expect(
            requests.allSatisfy {
                $0.headers["Authorization"] == nil && $0.headers["Cookie"] == nil
                    && $0.headers["User-Agent"] == OnlineArtworkService.userAgent
            })
        #expect(requests[0].method == "GET" && requests[0].url.path == "/calendar" && requests[0].body == nil)
        #expect(
            requests[1].method == "POST" && requests[1].url.path == "/v0/search/subjects"
                && requests[1].url.query == "limit=30&offset=0")
        let body = try #require(requests[1].body)
        let post = try #require(JSONSerialization.jsonObject(with: body) as? [String: Any])
        let filter = try #require(post["filter"] as? [String: Any])
        #expect(
            post["sort"] as? String == "heat" && post["keyword"] as? String == "" && filter["type"] as? [Int] == [2]
                && filter["nsfw"] as? Bool == false)
        #expect(calendar.map(\.id) == [11, 15] && calendar.map(\.weekday) == [7, 1] && calendar.first?.title == "首播")
        #expect(popular.map(\.title) == ["Top", "Next"] && popular.first?.year == 2024)
        await #expect(throws: VodFollowError.stale) { try await VodBangumiCharts.fetch(.popular, queue: queue, permitted: { false }) }
        #expect(await transport.requests.count == 2)
        #expect(throws: VodFollowError.unavailable) { try VodBangumiCharts.parse(Data("{}".utf8), kind: .popular) }
        #expect(throws: VodFollowError.limit) { try VodBangumiCharts.parse(Data(count: 2_097_153), kind: .calendar) }
    }
    @Test func calendarClockCacheSearchIsExplicitEntriesExpireOnDisable() async throws {
        let clock = FakeArtworkClock()
        let transport = DiscoveryHTTP()
        let q = ArtworkRequestQueue(transport: transport, clock: clock, minimumInterval: 0)
        let c = VodDiscoveryCenter(
            file: nil, master: { true },
            lookup: { _, _, _ in
                Issue.record("Listing charts must never trigger a source search")
                return .init()
            },
            charts: { kind, allowed in try await VodBangumiCharts.fetch(kind, queue: q, permitted: allowed) }, now: { clock.now() },
            scheduling: false)
        await #expect(throws: VodFollowError.disabled) { try await c.chart(.calendar) }
        try c.setEnabled(.calendar, true)
        try c.setEnabled(.popular, true)
        let row = try #require(try await c.chart(.calendar, weekday: 7).entries.first)
        #expect(try (await c.chart(.calendar, weekday: 1)).entries.map(\.id) == [15])
        #expect(try c.searchTitle(for: row, from: .calendar) == "首播")
        clock.advance(seconds: 21600)
        _ = try await c.chart(.calendar)
        async let a = c.chart(.popular)
        async let b = c.chart(.popular)
        let x = try await (a, b)
        #expect(x.0 == x.1)
        #expect(await transport.requests.count == 3)
        clock.advance(seconds: 3600)
        _ = try await c.chart(.popular)
        #expect(await transport.requests.count == 4)
        let date = try #require(ISO8601DateFormatter().date(from: "2026-01-04T17:00:00Z"))
        #expect(VodDiscoveryCenter.bangumiWeekday(on: date, timeZone: .gmt) == 7)
        #expect(VodDiscoveryCenter.bangumiWeekday(on: date, timeZone: TimeZone(secondsFromGMT: 9 * 3600)!) == 1)
        try c.setEnabled(.calendar, false)
        #expect(throws: VodFollowError.disabled) { try c.searchTitle(for: row, from: .calendar) }
        try c.setEnabled(.calendar, true)
        #expect(throws: VodFollowError.stale) { try c.searchTitle(for: row, from: .calendar) }
    }
    @Test func staleChartResponseDoesNotRepopulateAfterDisablingAndReenabling() async throws {
        actor Pause {
            var ready = false
            var reader: CheckedContinuation<Void, Never>?
            var writer: CheckedContinuation<Void, Never>?
            func block() async {
                ready = true
                reader?.resume()
                reader = nil
                await withCheckedContinuation { writer = $0 }
            }
            func wait() async { if !ready { await withCheckedContinuation { reader = $0 } } }
            func release() {
                writer?.resume()
                writer = nil
            }
        }
        let p = Pause()
        let row = VodChartEntry(id: 1, title: "Future", originalTitle: "Future", year: 2026, weekday: nil)
        let c = VodDiscoveryCenter(
            file: nil, master: { true }, lookup: { _, _, _ in .init() },
            charts: { _, _ in
                await p.block()
                return [row]
            }, scheduling: false)
        try c.setEnabled(.popular, true)
        let running = Task { try await c.chart(.popular) }
        await p.wait()
        try c.setEnabled(.popular, false)
        try c.setEnabled(.popular, true)
        await p.release()
        await #expect(throws: VodFollowError.stale) { try await running.value }
        #expect(throws: VodFollowError.stale) { try c.searchTitle(for: row, from: .popular) }
    }

    @Test func exactYearsAvoidRemakesSurvivesDifferentProviderAndEpisodeLabelsNeverBecomePositions() async throws {
        let catalog = VodCatalog(
            client: VodCMSClient(configuration: { _ in
                let c = URLSessionConfiguration.ephemeral
                c.protocolClasses = [DiscoveryProtocol.self]
                return c
            }))
        let sources = try ["original", "mirror", "new"].map { try VodSource(address: "https://\($0).fixture.invalid") }
        let record = VodFollowRecord(
            id: UUID(), title: "Synthetic", year: 2019, season: nil, subscribedAt: Date(), watchedThrough: 0, preferences: .init(),
            nextCheck: Date())
        func get(_ record: VodFollowRecord, _ source: [VodSource]) async throws -> VodFollowListing {
            try await VodFollowCatalog.lookup(
                record, sources: source, catalog: catalog, probe: VodProbe(), quality: false, allowed: { true })
        }
        let out = try await get(record, [sources[0], sources[2]])
        #expect(out.lines.count == 1 && out.lines[0].episodes == [1, 3] && out.lines[0].aligned == [1])
        let replacement = try await get(record, [sources[1]])
        #expect(
            replacement.year == 2019 && replacement.card == out.card && replacement.lines.first?.selection.sourceID == sources[1].id)
        let none = try await get(record, [sources[2]])
        #expect(none.lines.isEmpty)
        let undated = VodFollowRecord(
            id: UUID(), title: "Synthetic", year: nil, season: nil, subscribedAt: Date(), watchedThrough: 0, preferences: .init(),
            nextCheck: Date())
        await #expect(throws: VodFollowError.ambiguous) { try await get(undated, [sources[0], sources[2]]) }
        await #expect(throws: VodFollowError.noSources) { try await get(record, []) }
        for label in ["SP", "特别篇", "E10-E12", "E0", "S02E03"] { #expect(VodFollowCatalog.logical(label: label, season: 1) == nil) }
        #expect(VodFollowCatalog.logical(label: "第０３話", season: 1) == 3 && VodFollowCatalog.logical(label: "S02E03", season: 2) == 3)
    }

    @Test func nativeFacadeConfirmedPlaybackOnlyAndPrivacySwitch() throws {
        let dir = try ArtworkTestSupport.scratchFolder("follow-store")
        defer { try? FileManager.default.removeItem(at: dir) }
        let prefs = FlayerPreferencesStore(fileURL: dir.appendingPathComponent("prefs.json"))
        prefs.value.vodEnabled = true
        prefs.value.persistHistory = true
        let lib = MediaLibrary(databaseURL: dir.appendingPathComponent("lib.sqlite"))
        defer { lib.close() }
        let store = VodStore(preferences: { prefs }, library: lib)
        try store.discovery.setEnabled(.subscriptions, true)
        let r = try store.discovery.subscribe(title: "Synthetic", year: 2026)
        // Register our synthetic provider: the combined source policy correctly rejects an unregistered offer.
        let provider = try VodSource(address: "https://fixture.invalid")
        prefs.value.vodSources = [provider]
        store.configurationChanged()
        let e = VodEpisode(number: 1, label: "E1", streamURL: URL(string: "https://fixture.invalid/not-read.m3u8")!)
        let sel = VodLineSelection(sourceID: provider.id, vodID: "x", lineName: "main", lineIndex: 0)
        let t = VodTitle(
            id: "synthetic", titleKey: VodIdentity.titleKey(title: "Synthetic", year: 2026), title: "Synthetic", year: 2026,
            offers: [
                .init(
                    source: provider, vodID: "x", title: "Synthetic", year: 2026,
                    lines: [.init(index: 0, name: "main", episodes: [e, .init(number: 2, label: "E3", streamURL: e.streamURL)])],
                    detailLoaded: true)
            ])
        let url = try #require(store.playbackSource(for: t, episode: 1, line: sel)?.url)
        #expect(try store.discovery.list()[0].previousSourceID == nil)
        store.recordSubscriptionPlayback(for: url, finished: false)
        #expect(try store.discovery.list()[0].previousSourceID == provider.id && store.discovery.list()[0].watchedThrough == 0)
        prefs.value.persistHistory = false
        store.recordSubscriptionPlayback(for: url, finished: true)
        #expect(try store.discovery.list()[0].watchedThrough == 0)
        prefs.value.persistHistory = true
        store.recordSubscriptionPlayback(for: url, finished: true)
        #expect(try store.discovery.list()[0].watchedThrough == 1)
        let mismatch = try #require(store.playbackSource(for: t, episode: 2, line: sel)?.url)
        store.recordSubscriptionPlayback(for: mismatch, finished: true)
        #expect(try store.discovery.list()[0].watchedThrough == 1)
        try store.discovery.unsubscribe(r.id)
    }
}
