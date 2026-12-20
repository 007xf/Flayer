import Foundation
import Observation
import os
import Testing
@testable import Flayer

/// Handles every URL request in the test session. Unexpected origins fail locally.
private final class SupplyGapProtocol: URLProtocol, @unchecked Sendable {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}
    override func startLoading() {
        guard let url = request.url, let host = url.host, host.hasSuffix(".supply.invalid") else {
            client?.urlProtocol(self, didFailWithError: URLError(.unsupportedURL))
            return
        }
        let fields = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
        let query = fields.first { $0.name == "wd" }?.value
        let page = fields.first { $0.name == "pg" }?.value == "2" ? 2 : 1
        let empty = host.hasPrefix("empty.") || (host.hasPrefix("variant.") && query == "时轨之门")
        let list: [[String: Any]] = empty ? [] : [["vod_id": String(page), "vod_name": "时轨之门", "vod_year": 2026]]
        let data = try! JSONSerialization.data(withJSONObject: [
            "code": 1, "page": page, "pagecount": host.hasPrefix("pages.") ? 2 : 1,
            "list": list, "total": list.count, "limit": 20,
        ])
        let wrongAgent = host.hasPrefix("draft.") && request.value(forHTTPHeaderField: "User-Agent") != "Offline-Draft/1"
        let status = wrongAgent ? 404 : (host.hasPrefix("failed.") ? 503 : 200)
        let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: "HTTP/1.1",
                                       headerFields: ["Content-Type": "application/json"])!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: data)
        client?.urlProtocolDidFinishLoading(self)
    }
}

@MainActor
@Suite("VOD source supply: visible progress, hidden rows and isolated connection tests")
struct VodSupplyGapTests {
    private static func offline() -> VodCMSClient {
        VodCMSClient(configuration: { _ in
            let configuration = URLSessionConfiguration.ephemeral
            configuration.protocolClasses = [SupplyGapProtocol.self]
            return configuration
        })
    }

    @MainActor private struct Fixture {
        let directory: URL
        let preferences: FlayerPreferencesStore
        let library: MediaLibrary
        let store: VodStore

        init(_ sources: [VodSource], catalog: VodCatalog? = nil) throws {
            let folder = try ArtworkTestSupport.scratchFolder("supply-gap")
            let prefs = FlayerPreferencesStore(fileURL: folder.appendingPathComponent("test.json"))
            prefs.value.vodEnabled = true
            prefs.value.vodSources = sources
            directory = folder
            preferences = prefs
            library = MediaLibrary(databaseURL: folder.appendingPathComponent("test.sqlite"))
            store = VodStore(preferences: { prefs }, library: library, client: VodSupplyGapTests.offline(),
                             catalog: catalog, automaticSourceMaintenance: false)
        }

        func close() {
            store.itemStore.close()
            library.close()
            try? FileManager.default.removeItem(at: directory)
        }
    }

    private func source(_ label: String) throws -> VodSource {
        try VodSource(name: label, address: "https://\(label).supply.invalid")
    }

    @Test func skippedSiteUsesOnlyABoundedPlainConfigurationName() throws {
        let labels = [" 时轨之门 2 ", "https://draft.supply.invalid", "a\nb", "Bearer opaque",
                      "a\u{202E}b", "   ", String(repeating: "X", count: 257)]
        var rows: [[String: Any]] = labels.map { ["type": 3, "name": $0, "api": "csp_omit"] }
        rows.append(["api": "https://empty.supply.invalid"])
        rows.append(["name": "星环战记"])
        let data = try JSONSerialization.data(withJSONObject: ["sites": rows])
        let report = try VodTVBoxImport.parse(data)
        #expect(report.accepted.isEmpty)
        #expect(report.skipped.map(\.index) == Array(rows.indices))
        #expect(report.skipped.first?.displayName == "时轨之门 2")
        #expect(report.skipped.first?.reason == .scriptOrPlugin)
        #expect(report.skipped.dropFirst().dropLast().allSatisfy { $0.displayName == nil })
        #expect(report.skipped.last?.displayName == "星环战记")
        #expect(VodSkippedSite(index: 3, reason: .duplicate).displayName == nil)
    }

    @Test func subscriptionsRequireBothFlagsWithoutDeletingSavedFeeds() throws {
        let f = try Fixture([]); defer { f.close() }
        let prefs = f.preferences
        #expect(VodFeature.sourceFeeds.parent == .sourceImport)
        #expect(VodFeature.sourceImport.parent == nil)
        #expect(VodFeature.midrollSkips.parent == .skipPoints)
        let feed = VodSourceFeed(id: UUID(), url: URL(string: "https://empty.supply.invalid/test")!,
                                 intervalDays: 3, nextCheck: Date())
        prefs.value.vodSupply.feeds = [feed]
        try prefs.setVodFeature(.sourceFeeds, enabled: true)
        #expect(!prefs.value.allowsVod(.sourceFeeds))
        #expect(f.store.sourceFeeds.isEmpty)
        #expect(throws: VodSupplyError.disabled) { try f.store.setSourceFeedInterval(1, id: feed.id) }
        #expect(throws: VodSupplyError.disabled) { try f.store.unsubscribeSourceList(id: feed.id) }
        try prefs.setVodFeature(.sourceImport, enabled: true)
        #expect(prefs.value.allowsVod(.sourceFeeds))
        #expect(f.store.sourceFeeds == [feed])
        f.store.isEnabled = false
        #expect(f.store.sourceFeeds.isEmpty)
        #expect(prefs.value.vodSupply.feeds == [feed])
    }

    @Test func recommendedPresetIsOneExplicitAdditiveDurableOptIn() throws {
        let f = try Fixture([]); defer { f.close() }
        let prefs = f.preferences
        #expect(VodFeature.allCases.allSatisfy { !prefs.value.allowsVod($0) })
        f.store.isEnabled = false
        #expect(throws: VodSupplyError.disabled) { try prefs.applyVodPreset(.recommended) }
        f.store.isEnabled = true
        try prefs.setVodFeature(.variantSearch, enabled: true)
        try prefs.applyVodPreset(.recommended)
        let expected: Set<VodFeature> = [.streamSearch, .sourceExplanations, .skipPoints, .seriesRate, .variantSearch]
        #expect(Set(VodFeature.allCases.filter { prefs.value.allowsVod($0) }) == expected)
        #expect(f.store.sources.isEmpty && f.store.sourceFeeds.isEmpty && f.store.supplyOptions.hideAdult)
        let first = prefs.value
        try prefs.applyVodPreset(.recommended)
        #expect(first == prefs.value)
        let reopened = FlayerPreferencesStore(fileURL: f.directory.appendingPathComponent("test.json"))
        #expect(Set(VodFeature.allCases.filter { reopened.value.allowsVod($0) }) == expected)
    }

    @Test func searchCountsFailuresAndEmptyPagesAndTracksOnlyRealVariantHits() async throws {
        let rows = try [source("plain"), source("variant"), source("empty"), source("failed")]
        let catalog = VodCatalog(client: Self.offline(), maxConcurrency: 1)
        var options = VodSupplyOptions()
        options.variantSearch = true
        let replies = OSAllocatedUnfairLock(initialState: [Int]())
        let result = await catalog.search(query: "时轨之门", sources: rows, options: options) { partial in
            replies.withLock { $0.append(partial.answeredSourceCount) }
        }
        #expect(replies.withLock { $0 } == [1, 2, 3])
        #expect(result.queriedSourceCount == 4 && result.answeredSourceCount == 4)
        #expect(result.failures.map(\.source.id) == [rows[3].id])
        #expect(result.failures.first?.policyError == nil)
        #expect(result.hasVariantMatches && result.titles.count == 1)
        let title = try #require(result.titles.first)
        #expect(title.hasVariantMatches)
        #expect(title.offers.map(\.isVariantMatch) == [false, true])
        let detail = await catalog.loadDetail(for: title)
        #expect(detail.title.offers.map(\.isVariantMatch) == [false, true])
        let onlyPrimary = await catalog.search(query: "时轨之门", sources: rows)
        #expect(!onlyPrimary.hasVariantMatches && onlyPrimary.titles.first?.offers.count == 1)
        let noMatches = await catalog.search(query: "时轨之门", sources: [rows[2]], options: options)
        #expect(!noMatches.hasVariantMatches && noMatches.answeredSourceCount == 1)
    }

    @Test func streamingPublishesActualRemainingBeforeLastSourceAndClearsOnCancellation() async throws {
        let rows = try [source("plain"), source("empty")]
        let waiting = AsyncStream<Void>.makeStream()
        var client = Self.offline()
        client.sourcePolicy = { row in
            if row.id == rows[1].id { for await _ in waiting.stream { break } }
            return nil
        }
        let f = try Fixture(rows, catalog: VodCatalog(client: client, maxConcurrency: 1))
        defer { f.close() }
        try f.preferences.setVodFeature(.streamSearch, enabled: true)
        let search = f.store.search("时轨之门")
        #expect(f.store.answeredSourceCount == 0 && f.store.searchingSourceCount == 2)
        let deadline = ContinuousClock.now.advanced(by: .seconds(3))
        while f.store.answeredSourceCount == 0 && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(f.store.answeredSourceCount == 1 && f.store.searchingSourceCount == 1)
        #expect(f.store.results.count == 1)
        waiting.continuation.finish()
        await search.value
        #expect(f.store.answeredSourceCount == 2 && f.store.searchingSourceCount == 0)
        let cancelled = f.store.search("星环战记")
        cancelled.cancel()
        await cancelled.value
        #expect(f.store.searchingSourceCount == 0 && f.store.answeredSourceCount == 0)
        #expect(f.store.searchPhase != .searching)
        let old = f.store.search("晴空物语")
        f.store.cancelSearch()
        #expect(f.store.searchingSourceCount == 0)
        let latest = f.store.search("雾港的回声")
        await old.value
        await latest.value
        #expect(f.store.answeredSourceCount == 2 && f.store.searchingSourceCount == 0)
        #expect(f.store.lastSubmittedQuery == "雾港的回声")
    }

    @Test func turningFilteringBackOnInvalidatesChecksUsingThePreviousSourceSet() async throws {
        var row = try source("plain")
        row.adult = true
        let waiting = AsyncStream<Void>.makeStream()
        let entered = OSAllocatedUnfairLock(initialState: false)
        var client = Self.offline()
        client.sourcePolicy = { _ in
            entered.withLock { $0 = true }
            for await _ in waiting.stream { break }
            return nil
        }
        let f = try Fixture([row], catalog: VodCatalog(client: client))
        defer {
            waiting.continuation.finish()
            f.store.isEnabled = false
            f.close()
        }
        try f.preferences.setVodFeature(.includeAdultResults, enabled: true)
        try f.preferences.setVodFeature(.seriesSubscriptions, enabled: true)
        let center = f.store.discovery
        let record = try center.subscribe(title: "时轨之门", year: 2026)
        let check = Task { try await center.checkNow(record.id) }
        let deadline = ContinuousClock.now.advanced(by: .seconds(3))
        while !entered.withLock({ $0 }) && ContinuousClock.now < deadline { await Task.yield() }
        try #require(entered.withLock { $0 })
        #expect(center.checkingIDs == [record.id])

        try f.preferences.setVodFeature(.includeAdultResults, enabled: false)
        f.store.vodPolicyChanged() // Same callback as an attached preferences store.
        #expect(f.store.enabledSources.isEmpty && center.checkingIDs.isEmpty)
        waiting.continuation.finish()
        await #expect(throws: VodFollowError.stale) { try await check.value }
        let saved = try #require(center.list().first)
        #expect(saved.lastSuccess == nil && saved.failures == 0)
        #expect(try center.pendingEvents().isEmpty)
    }

    @Test func pagesAndRetriesTrackOnlyTheirOwnEligibleSources() async throws {
        var onePage = try source("plain")
        onePage.maximumSearchPages = 1
        let f = try Fixture([onePage, source("pages"), source("failed")]); defer { f.close() }
        try f.preferences.setVodFeature(.streamSearch, enabled: true)
        await f.store.search("时轨之门").value
        #expect(f.store.answeredSourceCount == 3 && f.store.hasMoreResults)
        let more = f.store.loadMore()
        #expect(f.store.searchingSourceCount == 2 && f.store.answeredSourceCount == 0)
        await more.value
        #expect(f.store.answeredSourceCount == 2 && f.store.searchingSourceCount == 0)
        #expect(f.store.currentPage == 2 && f.store.searchFailures.count == 1)
        let retry = f.store.retryFailedSources()
        #expect(f.store.searchingSourceCount == 1 && f.store.answeredSourceCount == 0)
        await retry.value
        #expect(f.store.answeredSourceCount == 1 && f.store.searchingSourceCount == 0)
        #expect(f.store.queriedSourceCount == 3)
    }

    @Test func healthDatesAreIndependentAndIgnoreLateCooldownReplies() throws {
        let legacy = Data(#"{"successes":3,"failures":1,"lastFailure":"timeout"}"#.utf8)
        var h = try JSONDecoder().decode(VodSourceHealth.self, from: legacy)
        #expect(h.lastSuccessAt == nil && h.lastFailureAt == nil && h.successes == 3)
        let start = Date(timeIntervalSinceReferenceDate: 50_000)
        h.record(nil, at: start)
        for i in 1...3 { h.record(.timeout, at: start.addingTimeInterval(Double(i))) }
        h.record(nil, at: start.addingTimeInterval(10))
        #expect(h.lastSuccessAt == start && h.lastFailureAt == start.addingTimeInterval(3))
        let due = try #require(h.retryAt)
        h.record(nil, at: due)
        #expect(h.lastSuccessAt == due && h.lastFailureAt == start.addingTimeInterval(3))
        #expect(h.retryAt == nil)
        let encoded = try JSONEncoder().encode(h)
        #expect(try JSONDecoder().decode(VodSourceHealth.self, from: encoded) == h)
    }

    @Test func activeProbesAreObservableAndClearedOnCompletionRemovalAndDisable() async throws {
        let row = try source("plain")
        let f = try Fixture([row]); defer { f.close() }
        try f.preferences.setVodFeature(.sourceHealth, enabled: true)
        let now = Date()
        for _ in 0..<3 { f.store.recordSupplyHealth([(row.id, .timeout)], now: now) }
        let changed = OSAllocatedUnfairLock(initialState: false)
        withObservationTracking {
            _ = f.store.probingSourceIDs
        } onChange: {
            changed.withLock { $0 = true }
        }
        let due = try #require(f.store.sourceHealth[row.id]?.retryAt)
        await f.store.runSourceMaintenance(at: due)
        #expect(changed.withLock { $0 })
        #expect(f.store.probingSourceIDs.isEmpty)
        #expect(f.store.sourceHealth[row.id]?.lastSuccessAt == due)
        let manual = f.store.testSource(id: row.id)
        #expect(f.store.probingSourceIDs == [row.id])
        _ = await manual.value
        #expect(f.store.probingSourceIDs.isEmpty)
        let removing = f.store.testSource(id: row.id)
        f.store.removeSource(id: row.id)
        #expect(f.store.probingSourceIDs.isEmpty)
        _ = await removing.value
        f.preferences.value.vodSources = [row]
        let stopping = f.store.testSource(id: row.id)
        f.store.isEnabled = false
        #expect(f.store.probingSourceIDs.isEmpty)
        _ = await stopping.value
    }

    @Test func hiddenSourceInspectionDoesNotUnhideOrEnableAnything() throws {
        var flag = try source("flag"), label = try source("label"), both = try source("both")
        flag.adult = true
        label.name = "NSFW"
        both.name = "adult"
        both.adult = true
        both.enabled = false
        let plain = try source("plain")
        let f = try Fixture([flag, label, both, plain]); defer { f.close() }
        #expect(f.store.hiddenSourceRows == [flag, label, both])
        #expect(f.store.hiddenReason(for: flag.id) == .flag)
        #expect(f.store.hiddenReason(for: label.id) == .nameMatch)
        #expect(f.store.hiddenReason(for: both.id) == .flagAndNameMatch)
        #expect(f.store.hiddenReason(for: plain.id) == nil)
        #expect(f.store.hiddenReason(for: UUID()) == nil)
        #expect(f.store.sourceRowsForDisplay == [plain] && f.store.enabledSources == [plain])
        f.store.renameSource(id: label.id, name: "label")
        try f.store.configureSource(id: flag.id, timeout: nil, maximumPages: nil, adult: false)
        #expect(f.store.hiddenSourceRows == [both])
        try f.preferences.setVodFeature(.includeAdultResults, enabled: true)
        #expect(f.store.hiddenSourceRows.isEmpty && f.store.hiddenReason(for: both.id) == nil)
        #expect(!f.store.enabledSources.contains(both))
        try f.preferences.setVodFeature(.includeAdultResults, enabled: false)
        f.store.isEnabled = false
        #expect(f.store.hiddenSourceRows.isEmpty && f.store.hiddenReason(for: both.id) == nil)
    }

    @Test func policyDiagnosticsSurviveConnectionSearchAndDetailPaths() async throws {
        let row = try source("plain")
        var client = Self.offline()
        client.sourcePolicy = { _ in throw VodNetworkPolicyError.blockedAddress }
        let report = await client.testConnectionReport(source: row)
        #expect(report == .failure(.blockedAddress))
        #expect(await client.testConnection(source: row) == .unreachable)
        let catalog = VodCatalog(client: client)
        let search = await catalog.search(query: "时轨之门", sources: [row])
        #expect(search.failures.first?.policyError == .blockedAddress)
        #expect(search.answeredSourceCount == 1 && search.titles.isEmpty)
        let offer = VodOffer(source: row, vodID: "1", title: "时轨之门")
        let title = try #require(VodCatalog.merge(offers: [offer], sourceOrder: [row.id]).first)
        let detail = await catalog.loadDetail(for: title)
        #expect(detail.failures.first?.policyError == .blockedAddress)
        #expect(detail.title.needsDetailLoad)
    }

    @Test func draftUsesItsOwnAgentWithoutSavingOrChangingSavedResultsAndHonorsGuards() async throws {
        let row = try source("draft")
        var imported = try source("imported")
        imported.publicNetworkOnly = true
        let f = try Fixture([row, imported]); defer { f.close() }
        let prefs = f.preferences
        let draft = try VodSourceNetworkPolicy(userAgent: "Offline-Draft/1")
        #expect(await f.store.testSource(id: row.id, draftPolicy: draft) == .failure(.disabled))
        try prefs.setVodFeature(.networkPolicy, enabled: true)
        try prefs.setVodFeature(.sourceHealth, enabled: true)
        let saved = try VodSourceNetworkPolicy(userAgent: "Offline-Stored/1")
        try prefs.setVodNetworkPolicy(sourceID: row.id, policy: saved)
        #expect(await f.store.testSource(id: row.id).value == .unsupportedEndpoint)
        let before = prefs.value
        let report = await f.store.testSource(id: row.id, draftPolicy: draft)
        guard case .success(.reachable) = report else {
            Issue.record("The unsaved User-Agent did not reach the offline responder"); return
        }
        #expect(f.store.sourceTestStates[row.id] == .finished(.unsupportedEndpoint))
        #expect(f.store.sourceTestPolicyErrors.isEmpty && f.store.probingSourceIDs.isEmpty)
        #expect(prefs.value == before)
        #expect(try prefs.value.networkPolicy(for: row) == saved)
        let proxy = try VodSourceNetworkPolicy(proxy: "http://192.0.2.7:10001")
        let denied = await f.store.testSource(id: imported.id, draftPolicy: proxy)
        #expect(denied == .failure(.importedRouteNotAllowed))
        #expect(await f.store.testSource(id: UUID(), draftPolicy: draft) == .failure(.unknownSource))
        try prefs.setVodFeature(.networkPolicy, enabled: false)
        #expect(await f.store.testSource(id: row.id).value == .unreachable)
        #expect(f.store.sourceTestPolicyErrors[row.id] == .disabled)
        try prefs.setVodFeature(.networkPolicy, enabled: true)
        _ = await f.store.testSource(id: row.id).value
        #expect(f.store.sourceTestPolicyErrors[row.id] == nil)
        prefs.value.vodSourcePolicies = .unreadable
        #expect(await f.store.testSource(id: row.id, draftPolicy: draft) == .failure(.unreadableSettings))
        f.store.isEnabled = false
        #expect(await f.store.testSource(id: row.id, draftPolicy: draft) == .failure(.disabled))
    }
}
