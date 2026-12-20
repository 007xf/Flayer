import Foundation
import os
import Testing
@testable import Flayer

@MainActor final class FinBNotifier: VodFollowNotifying {
    var posted: [VodFollowEvent] = []
    func authorization() async -> VodFollowNotificationAuthorization { .authorized }
    func requestAuthorization() async throws -> VodFollowNotificationAuthorization {
        Issue.record("A follow check must never prompt for permission.")
        return .denied
    }
    func post(_ event: VodFollowEvent, title: String) async throws { posted.append(event) }
}

/// The serialized suite owns the complete CMS and sample responses. No fallback to a real URL session.
private final class FinBFollowProtocol: URLProtocol, @unchecked Sendable {
    struct State: Sendable {
        var responses: [String: Data] = [:]
        var hits: [String] = []
        var beforeReply: (@MainActor @Sendable (String) -> Void)?
    }
    static let state = OSAllocatedUnfairLock(initialState: State())
    static var hits: [String] { state.withLock { $0.hits } }
    static func configuration() -> URLSessionConfiguration {
        let cfg = URLSessionConfiguration.ephemeral
        cfg.protocolClasses = [FinBFollowProtocol.self]
        cfg.urlCache = nil
        return cfg
    }

    static func page(_ number: Int = 1, of count: Int = 1, rows: [[String: Any]], detail: Bool = false) throws {
        let data = try JSONSerialization.data(withJSONObject: [
            "code": 1, "page": number, "pagecount": count, "limit": 20, "total": count * 20, "list": rows
        ])
        state.withLock { $0.responses[detail ? "detail" : String(number)] = data }
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}
    override func startLoading() {
        guard let url = request.url, url.host == "fixture.invalid" else {
            client?.urlProtocol(self, didFailWithError: URLError(.unsupportedURL))
            return
        }
        let query = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
        let key = query.contains { $0.name == "ids" } ? "detail" :
            query.first(where: { $0.name == "pg" })?.value ?? url.lastPathComponent
        let snapshot = Self.state.withLock { value in
            value.hits.append(key)
            return value
        }
        let type: String, data: Data
        switch key {
        case "low.m3u8":
            type = "application/vnd.apple.mpegurl"
            data = Data("#EXTM3U\n#EXT-X-STREAM-INF:BANDWIDTH=800000,RESOLUTION=1280x720\nmedia.m3u8\n".utf8)
        case "media.m3u8":
            type = "application/vnd.apple.mpegurl"
            data = Data("#EXTM3U\n#EXTINF:5,\nchunk.ts\n#EXT-X-ENDLIST\n".utf8)
        case "chunk.ts", "unknown.mp4":
            type = key == "chunk.ts" ? "video/mp2t" : "video/mp4"
            data = Data(repeating: 0x47, count: 376)
        default:
            guard let bytes = snapshot.responses[key] else {
                client?.urlProtocol(self, didFailWithError: URLError(.cannotConnectToHost))
                return
            }
            type = "application/json"
            data = bytes
        }
        let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1",
                                       headerFields: ["Content-Type": type])!
        Task { @MainActor [self] in
            snapshot.beforeReply?(key)
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: data)
            client?.urlProtocolDidFinishLoading(self)
        }
    }
}

private struct FinBNoDrive: RemoteDriveResolving {
    func owns(_ url: URL) -> Bool { true }
    func driveID(of url: URL) -> String? { VodIdentity.driveID }
    func resolve(_ source: MediaSource) async throws -> MediaSource { throw URLError(.cancelled) }
}

@MainActor @Suite("Final B: Home and subscription checks through the session", .serialized)
struct FinBFollowTests {
    private typealias Wire = FinBFollowProtocol
    private let name = "晴空物语"

    private func row(_ id: String = "1", year: Int? = 2026, episodes: [Int] = [], stream: String = "unknown.mp4") -> [String: Any] {
        var result: [String: Any] = ["vod_id": id, "vod_name": name]
        if let year { result["vod_year"] = year }
        if !episodes.isEmpty {
            result["vod_play_from"] = "main"
            result["vod_play_url"] = episodes.map { "E\($0)$https://fixture.invalid/\(stream)" }.joined(separator: "#")
        }
        return result
    }

    @MainActor private struct Rig {
        let session: FlayerSession
        let preferences: FlayerPreferencesStore
        let source: VodSource
        let notifier: FinBNotifier
        var store: VodStore { session.vod }
        var center: VodDiscoveryCenter { store.discovery }

        func subscribe(_ title: String, minimumHeight: Int = 0, year: Int? = 2026) throws -> VodFollowRecord {
            let record = try center.subscribe(title: title, year: year, preferences: .init(minimumHeight: minimumHeight))
            // Stop only the independent immediate check; the test drives the real checkNow explicitly.
            let timer = try #require(Mirror(reflecting: center).descendant("timer") as? Task<Void, Never>)
            timer.cancel()
            return record
        }
        func open(_ record: VodFollowRecord, episode: Int? = 1) async throws -> VodFollowPlayback.Outcome {
            let ids = Set(try center.pendingEvents().map(\.id))
            let result = await VodFollowPlayback.run(record, episode: episode, acknowledging: ids, steps: .live(session: session))
            session.cancelOpen()
            return result
        }
        func enableHealth() throws {
            var options = store.supplyOptions
            options.healthEnabled = true
            try store.setSupplyOptions(options)
        }
    }

    private func withSession(_ exercise: @MainActor (Rig) async throws -> Void) async throws {
        let f = try HandoffCoordinatorTests.Fixture()
        defer { f.remove(); Wire.state.withLock { $0 = .init() } }
        let source = try VodSource(address: "https://fixture.invalid")
        f.store.value.vodEnabled = true
        f.store.value.vodSources = [source]
        f.store.value.persistHistory = true
        let root = try FlayerUITestEnvironment.prepareRoot(in: f.folder)
        let defaults = FlayerInMemoryDefaults()
        let noTrash = OfflineEpisodeDisk.IO(trash: { _ in
            Issue.record("Unexpected Trash operation.")
            throw URLError(.unsupportedURL)
        })
        try await OfflineEpisodeDisk.$injectedIO.withValue(noTrash) {
            try await FlayerUITestEnvironment.$renderRoot.withValue(root) {
                try await FlayerUITestEnvironment.$renderDefaults.withValue(defaults) {
                    try await FlayerPreferencesStore.$scopedStore.withValue(f.store) {
                        let library = MediaLibrary(databaseURL: f.folder.appendingPathComponent("library.sqlite"), drives: RemoteDriveRegistry())
                        defer { library.close() }
                        let playlist = PlaylistStore(fileURL: f.folder.appendingPathComponent("playlist.json"), preferences: nil, persistHistory: false)
                        let c = PlaybackCoordinator(
                            configuration: .init(softwareRendering: true, audioEnabled: false, persistHistory: false, playbackRangeStorageURL: nil),
                            playlist: playlist, library: library, commandDefaults: defaults, installsCommandRuntime: false)
                        c.drives = FinBNoDrive()
                        c.scriptedEngineOpen = { _, _ in throw URLError(.cancelled) }
                        let session = FlayerSession(controller: c)
                        session.attachedPreferences = f.store
                        session.handoff = f.coordinator
                        session.vodCMSClient = VodCMSClient(configuration: { _ in FinBFollowProtocol.configuration() })
                        session.vodLineProbe = VodProbe(configuration: { _ in FinBFollowProtocol.configuration() })
                        let notifier = FinBNotifier()
                        session.followNotifier = notifier
                        let rig = Rig(session: session, preferences: f.store, source: source, notifier: notifier)
                        rig.store.automaticMaintenance = false
                        rig.center.installFollowNotifier(notifier)
                        defer { rig.store.itemStore.close() }
                        do {
                            try rig.center.setEnabled(.subscriptions, true)
                            defer { try? rig.center.setEnabled(.subscriptions, false) }
                            try await exercise(rig)
                            #expect(f.system.actions.isEmpty)
                        } catch {
                            await c.shutdown()
                            throw error
                        }
                        await c.shutdown()
                    }
                }
            }
        }
    }

    @Test func homeReachesTheThirdPageThatAnnouncedEpisodeTwo() async throws {
        try await withSession { rig in
            try rig.center.setEnabled(.upcoming, true)
            let record = try rig.subscribe(name)
            try Wire.page(1, of: 3, rows: [row("31", year: 2019)])
            try Wire.page(2, of: 3, rows: [row("32", year: 2024)])
            try Wire.page(3, of: 3, rows: [row()])
            try Wire.page(rows: [row(episodes: [2, 1])], detail: true)
            let checked = try await rig.center.checkNow(record.id)
            try #require(checked.knownEpisodes == [1, 2])
            try #require(try rig.center.pendingEvents().count == 1)
            Wire.state.withLock { $0.hits = [] }
            let outcome = try await rig.open(checked, episode: 2)
            #expect(outcome == .playing)
            #expect(rig.store.currentPage == 3)
            #expect(rig.store.selectedTitle?.year == 2026)
            #expect(Wire.hits.prefix(4).elementsEqual(["1", "2", "3", "detail"]))
            #expect(try rig.center.pendingEvents().isEmpty)
        }
    }

    @Test func homeKeepsNoticeWhenPageBudgetRunsOut() async throws {
        try await withSession { rig in
            try rig.center.setEnabled(.upcoming, true)
            let record = try rig.subscribe(name)
            try Wire.page(rows: [row(episodes: [1, 2])])
            let checked = try await rig.center.checkNow(record.id)
            let news = try rig.center.pendingEvents()
            try #require(!news.isEmpty)
            for page in 1...3 { try Wire.page(page, of: 4, rows: [row(String(20 + page), year: 2000 + page)]) }
            try Wire.page(4, of: 4, rows: [row(episodes: [1, 2])])
            Wire.state.withLock { $0.hits = [] }
            let outcome = try await rig.open(checked)
            #expect(outcome == .results)
            #expect(Wire.hits == ["1", "2", "3"])
            #expect(try rig.center.pendingEvents() == news)
            #expect(rig.store.playingTitle == nil)
        }
    }

    @Test func undatedPlaylistNeedsFreshDetailForDiscoveryAndHome() async throws {
        try await withSession { rig in
            try rig.center.setEnabled(.upcoming, true)
            let record = try rig.subscribe(name)
            try Wire.page(rows: [row(year: nil, episodes: [4, 5])])
            try Wire.page(rows: [row(episodes: [1, 2])], detail: true)
            let checked = try await rig.center.checkNow(record.id)
            #expect(checked.knownEpisodes == [1, 2])
            #expect(checked.resolvedYear == 2026)
            #expect(try rig.center.pendingEvents().count == 1)
            let outcome = try await rig.open(checked)
            #expect(outcome == .playing)
            #expect(rig.store.selectedTitle?.year == 2026)
            #expect(Wire.hits.filter { $0 == "detail" }.count == 2)
            #expect(try rig.center.pendingEvents().isEmpty)
        }
    }

    @Test func anotherPossibleCardOrWrongDetailDoesNotConsumeNews() async throws {
        try await withSession { rig in
            try rig.center.setEnabled(.upcoming, true)
            let record = try rig.subscribe(name)
            try Wire.page(rows: [row(episodes: [1, 2])])
            let checked = try await rig.center.checkNow(record.id)
            let news = try rig.center.pendingEvents()
            try #require(!news.isEmpty)
            try Wire.page(rows: [row(), row("42", year: nil)])
            try Wire.page(rows: [row(episodes: [1, 2])], detail: true)
            await #expect(throws: VodFollowError.ambiguous) { try await rig.center.checkNow(record.id) }
            let ambiguous = try await rig.open(checked)
            #expect(ambiguous == .results)
            #expect(!Wire.hits.contains("detail"))
            #expect(try rig.center.pendingEvents() == news)
            try Wire.page(rows: [row(year: nil)])
            try Wire.page(rows: [row(year: 2011, episodes: [1, 2])], detail: true)
            await #expect(throws: VodFollowError.ambiguous) { try await rig.center.checkNow(record.id) }
            let mismatch = try await rig.open(checked)
            #expect(mismatch != .playing)
            #expect(rig.store.selectedTitle == nil)
            #expect(Wire.hits.filter { $0 == "detail" }.count == 2)
            #expect(try rig.center.pendingEvents() == news)
        }
    }

    @Test func lowLineNeitherAnnouncesNorAutoPlaysButCanBePicked() async throws {
        try await withSession { rig in
            try rig.center.setEnabled(.upcoming, true)
            try rig.center.setEnabled(.preferences, true)
            let record = try rig.subscribe(name, minimumHeight: 1080)
            try Wire.page(rows: [row(episodes: [1, 2], stream: "low.m3u8")])
            let checked = try await rig.center.checkNow(record.id)
            try #require(Wire.hits.contains("chunk.ts"))
            #expect(checked.knownEpisodes.isEmpty)
            #expect(checked.lastAvailableEpisodes.isEmpty)
            #expect(try rig.center.pendingEvents().isEmpty)
            await rig.store.search(name).value
            let card = try #require(rig.store.results.first)
            #expect(rig.store.chosenLine(for: card, episode: 1) == nil)
            await rig.store.openDetail(for: card).value
            let title = try #require(rig.store.selectedTitle)
            let probe = try #require(rig.store.rankedProbeResults(for: title).first)
            try #require(probe.playable && probe.resolutionHeight == 720)
            #expect(rig.store.chosenLine(for: title, episode: 1) == nil)
            #expect(rig.store.followPlaybackSource(for: title, episode: 1) == nil)
            // The return value indicates a reopen, not whether the manual choice was stored.
            rig.store.switchLine(probe.selection, for: title, reopenIfPlaying: false)
            #expect(!rig.store.isAutomaticSelection(forTitleKey: title.titleKey))
            #expect(rig.store.chosenLine(for: title, episode: 1) == probe.selection)
            #expect(rig.store.followPlaybackSource(for: title, episode: 1) != nil)
            #expect(rig.store.chosenLine(for: title, episode: 1, honorManual: false) == nil)
        }
    }

    @Test func unknownHeightRemainsEligibleForTheSeries() async throws {
        try await withSession { rig in
            try rig.center.setEnabled(.preferences, true)
            let record = try rig.subscribe(name, minimumHeight: 1080)
            try Wire.page(rows: [row(episodes: [1, 2])])
            let checked = try await rig.center.checkNow(record.id)
            #expect(checked.knownEpisodes == [1, 2])
            let outcome = try await rig.open(checked)
            #expect(outcome == .playing)
            let title = try #require(rig.store.selectedTitle)
            let probe = try #require(rig.store.rankedProbeResults(for: title).first)
            #expect(probe.playable && probe.resolutionHeight == nil)
        }
    }

    @Test func followSearchRecordsEachCompletedPageAndHonorsTheHealthSwitch() async throws {
        try await withSession { rig in
            try Wire.page(1, of: 2, rows: [row("3", year: 2025)])
            try Wire.page(2, of: 2, rows: [row(episodes: [1, 2])])
            let record = try rig.subscribe(name)
            _ = try await rig.center.checkNow(record.id)
            #expect(rig.preferences.value.vodSupply.health.isEmpty)
            try rig.enableHealth()
            _ = try await rig.center.checkNow(record.id)
            #expect(rig.store.sourceHealth[rig.source.id]?.successes == 2)
            Wire.state.withLock { $0.responses = [:] }
            for _ in 1...3 {
                await #expect(throws: VodFollowError.unavailable) { try await rig.center.checkNow(record.id) }
            }
            #expect(rig.store.sourceHealth[rig.source.id]?.consecutiveFailures == 3)
            #expect(rig.store.sourceCooling(rig.source.id))
        }
    }

    @Test(arguments: ["1", "detail", "unknown.mp4"])
    func changingTabsDuringHomeOpenDoesNotStartPlayback(during phase: String) async throws {
        try await withSession { rig in
            try rig.center.setEnabled(.upcoming, true)
            let record = try rig.subscribe(name)
            try Wire.page(rows: [row()])
            try Wire.page(rows: [row(episodes: [1, 2])], detail: true)
            let checked = try await rig.center.checkNow(record.id)
            let news = try rig.center.pendingEvents()
            try #require(!news.isEmpty)
            Wire.state.withLock { state in
                state.hits = []
                state.beforeReply = { key in
                    guard key == phase else { return }
                    rig.session.ui.vodPageMode = .follow
                    if phase == "detail" { rig.session.ui.vodPageMode = .search }
                }
            }
            let outcome = try await rig.open(checked)
            try #require(Wire.hits.contains(phase))
            #expect(outcome == .abandoned)
            #expect(rig.store.playingTitle == nil)
            #expect(try rig.center.pendingEvents() == news)
            if phase == "1" { #expect(!Wire.hits.contains("detail")) }
        }
    }

    @Test func notifierSubmitsOnlyEventsVisibleInTheList() async throws {
        try await withSession { rig in
            try rig.center.setSystemNotificationsEnabled(true)
            let record = try rig.subscribe(name)
            try Wire.page(rows: [row(episodes: [1, 3])])
            _ = try await rig.center.checkNow(record.id)
            try Wire.page(rows: [row(episodes: [1, 2, 3, 4])])
            _ = try await rig.center.checkNow(record.id)
            let pending = try rig.center.pendingEvents()
            let visible = VodFollowListRules.visiblePending(pending, allows: { rig.preferences.value.allowsVod($0) })
            try #require(visible.map(\.kind) == [.episodesAdded])
            #expect(rig.notifier.posted == visible)
        }
    }

    @Test func removingManualOrOrphanedFeedSourceDropsOnlyItsPolicy() async throws {
        try await withSession { rig in
            let owned = try VodSource(address: "https://fixture.invalid/owned")
            let feed = VodSourceFeed(id: UUID(), url: URL(string: "https://fixture.invalid/feed")!, intervalDays: 3, nextCheck: Date())
            let manual = rig.source
            let (initial, _) = try VodStore.mergingSourceList(.init(accepted: [owned, manual], skipped: []),
                                                              feed: feed, into: rig.preferences.value)
            try rig.preferences.commitVodSupply(initial)
            try rig.preferences.setVodFeature(.networkPolicy, enabled: true)
            for source in [manual, owned] {
                let policy = try VodSourceNetworkPolicy(userAgent: "Fixture")
                try rig.preferences.setVodNetworkPolicy(sourceID: source.id, policy: policy)
            }
            let current = try #require(rig.preferences.value.vodSupply.feeds.first)
            try #require(rig.preferences.value.vodSourcePolicies.rows.count == 2)
            let (updated, _) = try VodStore.mergingSourceList(.init(accepted: [manual], skipped: []), feed: current,
                                                              into: rig.preferences.value)
            try rig.preferences.commitVodSupply(updated)
            #expect(rig.store.sources.map(\.id) == [manual.id])
            #expect(rig.preferences.value.vodSourcePolicies.rows[owned.id.uuidString] == nil)
            #expect(rig.preferences.value.vodSourcePolicies.rows[manual.id.uuidString] != nil)
            try rig.preferences.setVodFeature(.networkPolicy, enabled: false)
            rig.store.removeSource(id: manual.id)
            #expect(rig.store.sources.isEmpty)
            #expect(rig.preferences.value.vodSourcePolicies.rows.isEmpty)
        }
    }

    @Test func successfulRetestRestoresACoolingSource() async throws {
        try await withSession { rig in
            try rig.enableHealth()
            let id = rig.source.id
            for _ in 1...3 { _ = await rig.store.testSource(id: id).value }
            try #require(rig.store.sourceCooling(id))
            try #require(rig.store.enabledSources.isEmpty)
            _ = await rig.store.testSource(id: id).value
            #expect(rig.store.sourceCooling(id))
            try Wire.page(rows: [row()])
            let result = await rig.store.testSource(id: id).value
            guard case .reachable? = result else { Issue.record("Expected a successful test."); return }
            #expect(!rig.store.sourceCooling(id))
            #expect(rig.store.sourceHealth[id]?.consecutiveFailures == 0)
            #expect(rig.store.enabledSources.map(\.id) == [id])
        }
    }

    @Test func aLateSuccessFromBeforeThePauseIsNotARetest() async throws {
        try await withSession { rig in
            try rig.enableHealth()
            let id = rig.source.id
            try Wire.page(rows: [row()])
            Wire.state.withLock { state in
                state.beforeReply = { key in
                    guard key == "1" else { return }
                    for _ in 1...3 { rig.store.recordSupplyHealth([(id, .unreachable)]) }
                }
            }
            let result = await rig.store.testSource(id: id).value
            guard case .reachable? = result else { Issue.record("Expected a successful test."); return }
            #expect(rig.store.sourceCooling(id))
            #expect(rig.store.enabledSources.isEmpty)
        }
    }

    @Test func homeAcknowledgesAnOpenedDetailEvenWhenTheEpisodeIsGone() async throws {
        try await withSession { rig in
            try rig.center.setEnabled(.upcoming, true)
            let record = try rig.subscribe(name)
            try Wire.page(rows: [row(episodes: [1, 2])])
            let checked = try await rig.center.checkNow(record.id)
            try #require(try rig.center.pendingEvents().count == 1)
            try Wire.page(rows: [row(episodes: [1, 3])])
            let result = try await rig.open(checked, episode: 2)
            #expect(result == .detail)
            #expect(rig.store.selectedTitle != nil)
            #expect(try rig.center.pendingEvents().isEmpty)
        }
    }

    @Test(arguments: [false, true])
    func homeButtonUsesThePendingRowAndDefaultSteps(leave: Bool) async throws {
        try await withSession { rig in
            try rig.center.setEnabled(.upcoming, true)
            let record = try rig.subscribe(name)
            try Wire.page(1, of: 2, rows: [row("3", year: 2025)])
            try Wire.page(2, of: 2, rows: [row(episodes: [1, 2])])
            _ = try await rig.center.checkNow(record.id)
            let news = try rig.center.pendingEvents()
            try #require(news.count == 1)
            Wire.state.withLock { state in
                state.hits = []
                state.beforeReply = { key in
                    if leave && key == "1" { rig.session.ui.vodPageMode = .follow }
                }
            }
            rig.session.playFollowedEpisode(subscriptionID: record.id, episode: 2)
            let task = try #require(rig.session.followPlaybackTaskForTesting)
            await task.value
            rig.session.cancelOpen()
            let after = try rig.center.pendingEvents()
            if leave {
                #expect(Wire.hits == ["1"])
                #expect(after == news)
                #expect(rig.store.playingTitle == nil)
            } else {
                #expect(Wire.hits.prefix(2).elementsEqual(["1", "2"]))
                #expect(rig.store.playingTitle?.year == 2026)
                #expect(after.isEmpty)
            }
        }
    }

    @Test func switchingTabsBeforeTheHomeTaskStartsKeepsTheSelectionAndNews() async throws {
        try await withSession { rig in
            try rig.center.setEnabled(.upcoming, true)
            let record = try rig.subscribe(name)
            try Wire.page(rows: [row(episodes: [1, 2])])
            _ = try await rig.center.checkNow(record.id)
            let news = try rig.center.pendingEvents()
            try #require(news.count == 1)
            Wire.state.withLock { $0.hits = [] }
            rig.session.playFollowedEpisode(subscriptionID: record.id, episode: 2)
            let task = try #require(rig.session.followPlaybackTaskForTesting)
            // Home queued its main-actor work, but the user has already chosen Follow before the first yield.
            rig.session.ui.navigation.select(.vod)
            rig.session.ui.vodPageMode = .follow
            await task.value
            rig.session.cancelOpen()
            #expect(rig.session.ui.vodPageMode == .follow)
            #expect(Wire.hits.isEmpty)
            #expect(rig.store.playingTitle == nil)
            #expect(try rig.center.pendingEvents() == news)
        }
    }

    @Test func moreThanOnePossibleCardAcrossPagesIsAmbiguous() async throws {
        try await withSession { rig in
            let record = try rig.subscribe(name)
            try Wire.page(1, of: 2, rows: [row(year: nil)])
            try Wire.page(2, of: 2, rows: [row("2", episodes: [1, 2])])
            await #expect(throws: VodFollowError.ambiguous) { try await rig.center.checkNow(record.id) }
            let outcome = try await rig.open(record)
            #expect(outcome == .results)
            #expect(Wire.hits == ["1", "2", "1", "2"])
            #expect(rig.store.selectedTitle == nil)
        }
    }
}
