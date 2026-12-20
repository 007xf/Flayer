import Foundation
import Observation
import Testing
import UserNotifications

@testable import Flayer

private final class PromotionObservation: @unchecked Sendable {
    private let lock = NSLock()
    private var updates = 0
    var count: Int { lock.withLock { updates } }
    func note() { lock.withLock { updates += 1 } }
}

@MainActor private final class RequestFollowSink: VodFollowNotifying {
    var onNotificationOpened: (@MainActor (VodFollowEvent.ID) -> Void)?
    var posted: [VodFollowEvent] = []
    func authorization() async -> VodFollowNotificationAuthorization { .authorized }
    func requestAuthorization() async throws -> VodFollowNotificationAuthorization { .authorized }
    func post(_ event: VodFollowEvent, title: String) async throws { posted.append(event) }
}

@MainActor @Suite("Backend requests: source origin, notification opens, promotion and creator editor")
struct BackendRequestsVodTests {
    @Test func sourceOriginDecodesLegacyRowsWithoutWeakeningPublicOnly() throws {
        let source = try VodSource(name: "A", address: "https://a.fixture.invalid")
        let encoder = JSONEncoder(), decoder = JSONDecoder()
        let encoded = try encoder.encode(source)
        var json = try #require(JSONSerialization.jsonObject(with: encoded) as? [String: Any])
        func read() throws -> VodSource {
            try decoder.decode(VodSource.self, from: JSONSerialization.data(withJSONObject: json))
        }
        json["origin"] = nil
        json["publicNetworkOnly"] = nil
        #expect(try read().origin == .manual)
        json["publicNetworkOnly"] = true
        #expect(try read().origin == .importedConfig)
        json["origin"] = ["unknown": "future"]
        #expect(try read().origin == .importedConfig)
        #expect(try read().publicNetworkOnly)
        for origin in [VodSourceOrigin.manual, .importedConfig, .feed(UUID())] {
            json["origin"] = try JSONSerialization.jsonObject(with: encoder.encode(origin))
            json["publicNetworkOnly"] = origin == .manual
            let row = try read()
            #expect(row.origin == origin)
            #expect(row.publicNetworkOnly)
            #expect(try decoder.decode(VodSource.self, from: encoder.encode(row)) == row)
        }
    }

    @Test func mergePreservesFirstOriginAcrossManualFeedAndPinnedDuplicates() throws {
        var settings = FlayerPreferences()
        let manual = try VodSource(name: "Manual", address: "https://a.fixture.invalid")
        settings.vodSources = [manual]
        let sites = ["a", "b", "c"].map { key in
            ["type": "1", "name": key, "api": "https://\(key).fixture.invalid/api.php/provide/vod/"]
        }
        let input = try VodTVBoxImport.parse(JSONSerialization.data(withJSONObject: ["sites": sites]))
        try #require(input.accepted.count == 3)
        #expect(input.accepted.allSatisfy { $0.origin == .importedConfig && $0.publicNetworkOnly })
        let imported = VodImportReport(accepted: [input.accepted[1]], skipped: [])
        let (once, _) = try VodStore.mergingSourceList(imported, feed: nil, into: settings)
        let address = try #require(URL(string: "https://list.fixture.invalid/feed.json"))
        let feed = VodSourceFeed(id: UUID(), url: address, intervalDays: 1, nextCheck: Date())
        let (merged, result) = try VodStore.mergingSourceList(input, feed: feed, into: once)
        #expect(result.added == 1 && result.accepted.first == manual)
        #expect(result.accepted.map(\.origin) == [.manual, .importedConfig, .feed(feed.id)])
        #expect(result.accepted.map(\.publicNetworkOnly) == [false, true, true])
        #expect(merged.vodSupply.feedOwned == [input.accepted[2].id])
        let second = VodSourceFeed(id: UUID(), url: address.appendingPathComponent("other"), intervalDays: 1, nextCheck: Date())
        let (shared, duplicate) = try VodStore.mergingSourceList(input, feed: second, into: merged)
        #expect(duplicate.added == 0 && shared.vodSources == merged.vodSources)
        let (pinned, _) = try VodStore.mergingSourceList(input, feed: nil, into: shared)
        #expect(pinned.vodSupply.feedOwned.isEmpty)
        #expect(pinned.vodSources == merged.vodSources)
        let roundTrip = try JSONDecoder().decode([VodSource].self, from: JSONEncoder().encode(pinned.vodSources))
        #expect(roundTrip.map(\.origin) == [.manual, .importedConfig, .feed(feed.id)])
        #expect(roundTrip.map(\.publicNetworkOnly) == [false, true, true])
    }

    @Test func notificationPresentationAndOpenActionAreStrictWithoutCallingSystemServices() {
        let delegate = VodSystemFollowNotifier()
        #expect(delegate.foregroundPresentation().isEmpty)
        let id = UUID()
        #expect(VodSystemFollowNotifier.openedEventID(identifier: id.uuidString, action: UNNotificationDefaultActionIdentifier) == id)
        #expect(VodSystemFollowNotifier.openedEventID(identifier: id.uuidString, action: UNNotificationDismissActionIdentifier) == nil)
        #expect(VodSystemFollowNotifier.openedEventID(identifier: "other", action: UNNotificationDefaultActionIdentifier) == nil)
    }

    @Test func notificationCallbackRejectsStaleUnknownDisabledAndAcknowledgedEvents() async throws {
        let center = VodDiscoveryCenter(
            file: nil, master: { true },
            lookup: { row, _, _ in
                let line = VodLineSelection(sourceID: row.id, vodID: "a", lineName: "A", lineIndex: 0)
                return .init(lines: [.init(selection: line, episodes: [1, 2], aligned: [1, 2], height: nil)])
            }, charts: { _, _ in [] }, scheduling: false)
        let first = RequestFollowSink(), second = RequestFollowSink()
        center.installFollowNotifier(first)
        var received: [UUID] = []
        center.onNotificationOpened = { received.append($0) }
        try center.setEnabled(.subscriptions, true)
        try center.setEnabled(.upcoming, true)
        #expect(first.onNotificationOpened == nil)
        try center.setSystemNotificationsEnabled(true)
        let record = try center.subscribe(title: "Fixture Series", year: 2026)
        _ = try await center.checkNow(record.id)
        let id = try #require(first.posted.first?.id)
        let old = try #require(first.onNotificationOpened)
        old(UUID())
        old(id)
        #expect(received == [id])
        #expect(try center.pendingEvents().contains { $0.id == id })
        center.installFollowNotifier(second)
        old(id)
        let current = try #require(second.onNotificationOpened)
        current(id)
        #expect(received == [id, id])
        try center.setSystemNotificationsEnabled(false)
        current(id)
        #expect(second.onNotificationOpened == nil)
        try center.setSystemNotificationsEnabled(true)
        current(id)
        try center.acknowledgeEvents([id])
        second.onNotificationOpened?(id)
        #expect(received == [id, id])
    }

    @Test func creatorEditorReadsOnlyTheRequestedHomepageAndHonorsRevocation() async throws {
        let backing = CreatorTestBacking(), http = CreatorMockHTTP(), gate = CreatorTestGate()
        let store = CreatorSubscriptionStore(backing: backing, http: http, enabled: { gate.epoch })
        let homepage = "https://author.fixture.invalid/page?private=fixture#profile"
        let id = try await store.saveCreator(name: "Author", homepage: homepage)
        let url = try await store.creatorHomepage(for: id)
        #expect(url.absoluteString == homepage)
        let listing = try await store.creators()
        #expect(!String(reflecting: listing).contains("private=fixture"))
        await #expect(throws: CreatorFeedError.notFound) { try await store.creatorHomepage(for: UUID()) }
        let before = backing.io
        gate.epoch = nil
        await #expect(throws: CreatorFeedError.disabled) { try await store.creatorHomepage(for: id) }
        #expect(backing.io == before)
        #expect(await http.requests.isEmpty)
    }

    @Test func onlyResolvedAndOpenedAutomaticUpgradePublishesWithoutExplanationsOrHistory() async throws {
        let folder = try ArtworkTestSupport.scratchFolder("verified-promotion")
        defer { try? FileManager.default.removeItem(at: folder) }
        let prefs = FlayerPreferencesStore(fileURL: folder.appendingPathComponent("prefs.json"))
        prefs.value.vodEnabled = true
        prefs.value.persistHistory = false
        prefs.value.vodSupply.options.explanationsEnabled = false
        let a = try VodSource(name: "A", address: "https://a.fixture.invalid")
        let b = try VodSource(name: "B", address: "https://b.fixture.invalid")
        prefs.value.vodSources = [a, b]
        let library = MediaLibrary(databaseURL: folder.appendingPathComponent("library.sqlite"))
        defer { library.close() }
        let low = VodLineSelection(sourceID: a.id, vodID: "x", lineName: "A", lineIndex: 0)
        let high = VodLineSelection(sourceID: b.id, vodID: "y", lineName: "B", lineIndex: 0)
        let name = "Fixture Series"
        let url = try #require(URL(string: "https://media.fixture.invalid/stream"))
        let episodes = [1, 2].map { VodEpisode(number: $0, label: "E\($0)", streamURL: url) }
        func title(_ selections: [VodLineSelection]) -> VodTitle {
            let key = VodIdentity.titleKey(title: name, year: 2026)
            return .init(id: key, titleKey: key, title: name, year: 2026, offers: selections.map { line in
                .init(source: line.sourceID == a.id ? a : b, vodID: line.vodID, title: name, year: 2026,
                      lines: [.init(index: line.lineIndex, name: line.lineName, episodes: episodes)], detailLoaded: true)
            })
        }
        let original = title([low, high])
        let seed = VodDiscoveryCenter(
            file: library.databaseURL.appendingPathExtension("vod-follow.sqlite"), master: { true },
            lookup: { _, _, _ in
                .init(lines: [.init(selection: high, episodes: [1, 2], aligned: [1, 2], height: 1080)])
            }, charts: { _, _ in [] }, scheduling: false)
        try seed.setEnabled(.subscriptions, true)
        try seed.setEnabled(.upgrades, true)
        let subscription = try seed.subscribe(title: name, year: 2026, watchedThrough: 1, preferences: .init(allowUpgrade: true))
        seed.playback(title: original, episode: 1, selection: low, height: 720, finished: false)
        _ = try await seed.checkNow(subscription.id)
        try prefs.setVodFeature(.seriesSubscriptions, enabled: true)
        try prefs.setVodFeature(.subscriptionUpgrades, enabled: true)
        let store = VodStore(preferences: { prefs }, library: library, automaticSourceMaintenance: false)
        defer { store.itemStore.close() }
        let player = VodPlaybackBackend(databaseURL: nil)
        player.promotionStore = store
        #expect(throws: VodSupplyError.disabled) { try store.explainLines(for: original, episode: 2) }
        #expect(store.chosenLine(for: original, episode: 2) == high)
        #expect(player.currentLinePromotion == nil)
        let explicit = try #require(store.playbackSource(for: original, episode: 2, line: high))
        #expect(store.beginLinePromotion(for: explicit.url) == nil)
        let best = try #require(store.playbackSource(for: title([high, low]), episode: 2))
        #expect(store.beginLinePromotion(for: best.url) == nil)

        func attempt(line: String = "B", episodeIndex: Int = 1) throws -> VodLinePromotionAttempt {
            let source = try #require(store.playbackSource(for: original, episode: 2))
            let attempt = try #require(store.beginLinePromotion(for: source.url))
            let row = try #require(store.storedItem(for: source.url))
            attempt.verify(record: row, line: .init(index: 0, name: line, episodes: episodes), episode: episodes[episodeIndex])
            return attempt
        }
        player.confirmLinePromotion(try attempt(line: "fallback"), observedHeight: 1080)
        #expect(player.currentLinePromotion == nil)
        player.confirmLinePromotion(try attempt(episodeIndex: 0), observedHeight: 1080)
        #expect(player.currentLinePromotion == nil)
        player.confirmLinePromotion(try attempt(), observedHeight: 720)
        #expect(player.currentLinePromotion == nil)
        let updates = PromotionObservation()
        withObservationTracking { _ = player.currentLinePromotion } onChange: { updates.note() }
        let stale = try attempt()
        let verified = try attempt()
        player.confirmLinePromotion(stale, observedHeight: 1080)
        #expect(player.currentLinePromotion == nil)
        #expect(updates.count == 0)
        player.confirmLinePromotion(verified, observedHeight: 1080)
        #expect(updates.count == 1)
        let signal = try #require(player.currentLinePromotion)
        #expect(signal.titleKey == original.titleKey && signal.sourceID == b.id && signal.episode == 2)
        #expect(signal.lineName == "B" && signal.height == 1080)
        player.confirmLinePromotion(stale, observedHeight: 1080)
        #expect(player.currentLinePromotion == signal)
        withObservationTracking { _ = player.currentLinePromotion } onChange: { updates.note() }
        player.reset()
        #expect(player.currentLinePromotion == nil && updates.count == 2)
        let pending = try attempt()
        // The return value reports an active reopen, not whether the selection was saved.
        let reopened = store.switchLine(low, for: original, reopenIfPlaying: false)
        #expect(!reopened && !store.isAutomaticSelection(forTitleKey: original.titleKey))
        #expect(store.chosenLine(for: original, episode: 2) == low)
        player.confirmLinePromotion(pending, observedHeight: 1080)
        #expect(player.currentLinePromotion == nil)
        let manualSource = try #require(store.playbackSource(for: original, episode: 2))
        let manualRow = try #require(store.storedItem(for: manualSource.url))
        #expect(manualRow.sourceID == low.sourceID && manualRow.line == low.lineName && manualRow.vodID == low.vodID)
        #expect(store.beginLinePromotion(for: manualSource.url) == nil)
        let reopenedAuto = store.switchLine(nil, for: original, reopenIfPlaying: false)
        #expect(!reopenedAuto && store.isAutomaticSelection(forTitleKey: original.titleKey))
        #expect(store.chosenLine(for: original, episode: 2) == high)
        let last = try attempt()
        try prefs.setVodFeature(.subscriptionUpgrades, enabled: false)
        store.syncDiscoveryConfiguration()
        player.confirmLinePromotion(last, observedHeight: 1080)
        #expect(player.currentLinePromotion == nil)
    }
}
