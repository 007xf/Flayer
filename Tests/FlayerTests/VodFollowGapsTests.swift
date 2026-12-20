import Foundation
import Testing

@testable import Flayer

/// Model an in-flight provider (or system permission lookup) that ignores task cancellation.
@MainActor private final class FollowGapHold {
    private var waiter: CheckedContinuation<Void, Never>?
    private var opened = false

    var isBlocked: Bool { waiter != nil }
    func block() async {
        if !opened { await withCheckedContinuation { waiter = $0 } }
    }
    func waitUntilBlocked() async throws {
        if await wait(until: { waiter != nil }) { return }
        open()
        try #require(waiter != nil, "The fake was not called")
    }
    func open() {
        opened = true
        waiter?.resume()
        waiter = nil
    }
}

@MainActor private final class FollowGapFixture: VodFollowNotifying {
    var master = true
    var episodes: Set<Int> = [1, 3]
    var issue: Error?
    var calls: [UUID: Int] = [:]
    var holds: [UUID: FollowGapHold] = [:]
    let clock = FakeArtworkClock()
    var permission: VodFollowNotificationAuthorization = .notDetermined
    var settingsHold: FollowGapHold?
    var requestHold: FollowGapHold?
    var postHold: FollowGapHold?
    private(set) var bindings = 0
    var onNotificationOpened: (@MainActor (VodFollowEvent.ID) -> Void)? {
        didSet { bindings += 1 }
    }
    var reads = 0, requests = 0, attempts = 0
    var failDelivery = false
    var posted: [VodFollowEvent] = []
    var titles: [String] = []

    func authorization() async -> VodFollowNotificationAuthorization {
        reads += 1
        await settingsHold?.block()
        return permission
    }
    func requestAuthorization() async throws -> VodFollowNotificationAuthorization {
        requests += 1
        await requestHold?.block()
        permission = .authorized
        return permission
    }
    func post(_ event: VodFollowEvent, title: String) async throws {
        attempts += 1
        await postHold?.block()
        if failDelivery { throw VodFollowError.unavailable }
        posted.append(event)
        titles.append(title)
    }
    func center(_ url: URL? = nil) -> VodDiscoveryCenter {
        let clock = self.clock
        let center = VodDiscoveryCenter(
            file: url, master: { self.master },
            lookup: { row, _, _ in
                self.calls[row.id, default: 0] += 1
                let numbers = self.episodes
                await self.holds[row.id]?.block()
                if let issue = self.issue { throw issue }
                let selection = VodLineSelection(sourceID: row.id, vodID: "a", lineName: "A", lineIndex: 0)
                return .init(lines: [.init(selection: selection, episodes: numbers, aligned: numbers, height: nil)])
            },
            charts: { _, _ in [] }, now: { clock.now() }, scheduling: false)
        center.installFollowNotifier(self)
        return center
    }
}

@MainActor @Suite("Follow notifications, progress, line promotions and chart metadata")
struct VodFollowGapsTests {
    @Test func eitherFallingEdgeRetiresTheOldOpenCallbackEvenForANewPendingEvent() async throws {
        for switchMaster in [false, true] {
            let fake = FollowGapFixture()
            let center = fake.center()
            try center.setEnabled(.subscriptions, true)
            try center.setSystemNotificationsEnabled(true)
            var received: [UUID] = []
            center.onNotificationOpened = { received.append($0) }
            let record = try center.subscribe(title: "Test Series")
            _ = try await center.checkNow(record.id)
            let first = try #require(try center.pendingEvents().first?.id)
            let stale = try #require(fake.onNotificationOpened)
            stale(first)
            #expect(received == [first])
            if switchMaster {
                fake.master = false
                center.configurationChanged()
            } else {
                try center.setEnabled(.subscriptions, false)
            }
            #expect(fake.onNotificationOpened == nil)
            stale(first)
            if switchMaster {
                fake.master = true
                center.configurationChanged()
            } else {
                try center.setEnabled(.subscriptions, true)
            }
            // Do not assign the session's callback again. Only the replacement may open a live event.
            let rebound = try #require(fake.onNotificationOpened)
            fake.episodes.insert(4)
            _ = try await center.checkNow(record.id)
            let next = try #require(try center.pendingEvents().first?.id)
            #expect(next != first)
            stale(next)
            rebound(first)
            #expect(received == [first])
            rebound(next)
            #expect(received == [first, next])
            #expect(try center.pendingEvents().map(\.id) == [next])
            #expect(fake.requests == 0)
        }
    }

    @Test func sessionPreferencesUnbindAndRebindWithoutOpeningAColdStoreOnSwitchOff() async throws {
        for switchMaster in [false, true] {
            let folder = try ArtworkTestSupport.scratchFolder("follow-gates")
            defer { try? FileManager.default.removeItem(at: folder) }
            let prefs = FlayerPreferencesStore(fileURL: folder.appendingPathComponent("prefs.json"))
            prefs.value.vodEnabled = true
            try prefs.setVodFeature(.seriesSubscriptions, enabled: true)
            let library = MediaLibrary(databaseURL: folder.appendingPathComponent("library.sqlite"), drives: RemoteDriveRegistry())
            defer { library.close() }
            let controller = PlaybackCoordinator(
                configuration: .init(softwareRendering: true, audioEnabled: false, persistHistory: false),
                playlist: PlaylistStore(fileURL: folder.appendingPathComponent("list.json"), defaults: TemporaryDefaults.make()),
                library: library, commandDefaults: TemporaryDefaults.make(), installsCommandRuntime: false)
            let session = FlayerSession(controller: controller)
            let fake = FollowGapFixture()
            session.followNotifier = fake
            prefs.attach(to: session)
            await prefs.drainDriveFrameCleanupForTesting()
            func setGate(_ enabled: Bool) throws {
                if switchMaster { prefs.value.vodEnabled = enabled }
                else { try prefs.setVodFeature(.seriesSubscriptions, enabled: enabled) }
            }
            // The non-application preferences store leaves launch to this test.
            #expect(!session.hasVodLoaded)
            try setGate(false)
            session.startFollowLaunch()
            await session.followLaunchTask?.value
            #expect(!session.hasVodLoaded && fake.bindings == 0)
            #expect(fake.reads == 0 && fake.requests == 0 && fake.attempts == 0)
            try setGate(true)
            session.startFollowLaunch()
            await session.followLaunchTask?.value
            try #require(session.hasVodLoaded)
            let center = session.vod.discovery
            #expect(fake.onNotificationOpened == nil)
            try center.setSystemNotificationsEnabled(true)
            #expect(fake.onNotificationOpened != nil)
            try setGate(false)
            #expect(fake.onNotificationOpened == nil)
            try setGate(true)
            #expect(fake.onNotificationOpened != nil)
            #expect(session.vod.discovery === center)
            #expect(fake.reads == 0 && fake.requests == 0 && fake.attempts == 0)
            await controller.shutdown()
        }
    }

    @Test func optInSurvivesRestartWithoutPromptingOrReplayingHomeEvents() async throws {
        let folder = try ArtworkTestSupport.scratchFolder("follow-notices")
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appendingPathComponent("follow.sqlite")
        let fake = FollowGapFixture()
        let first = fake.center(file)
        #expect(!first.systemNotificationsEnabled)
        #expect(await first.notificationAuthorization() == .unavailable)
        #expect(throws: VodFollowError.disabled) { try first.setSystemNotificationsEnabled(true) }
        try first.setEnabled(.subscriptions, true)
        try first.setEnabled(.preferences, true)
        await #expect(throws: VodFollowError.disabled) { try await first.requestNotificationAuthorization() }
        let record = try first.subscribe(title: "时轨之门")
        _ = try await first.checkNow(record.id)
        #expect(fake.reads == 0 && fake.requests == 0 && fake.attempts == 0)
        // The nil field is omitted from a v1 snapshot, as it was before this setting existed.
        let legacy = fake.center(file)
        #expect(!legacy.systemNotificationsEnabled)
        #expect(try legacy.list().first?.id == record.id)
        try first.setSystemNotificationsEnabled(true)
        #expect(await first.notificationAuthorization() == .notDetermined)
        #expect(fake.requests == 0)
        #expect(try await first.requestNotificationAuthorization() == .authorized)
        let reopened = fake.center(file)
        #expect(reopened.systemNotificationsEnabled)
        _ = try await reopened.checkNow(record.id)
        #expect(fake.reads == 1 && fake.attempts == 0)
        fake.episodes = [1, 2, 3, 4]
        _ = try await reopened.checkNow(record.id)
        _ = try await reopened.checkNow(record.id)
        let events = try reopened.pendingEvents()
        #expect(events.map(\.kind) == [.firstAvailable, .gapsFilled, .episodesAdded])
        #expect(fake.posted == Array(events.dropFirst()))
        #expect(fake.titles == [record.title, record.title])
        #expect(fake.requests == 1 && fake.reads == 2)
        fake.master = false
        #expect(!reopened.systemNotificationsEnabled)
        #expect(await reopened.notificationAuthorization() == .unavailable)
        try reopened.setSystemNotificationsEnabled(false)
        fake.master = true
        #expect(!fake.center(file).systemNotificationsEnabled)
    }

    @Test func deniedOrFailedNotificationsDoNotDiscardOrRetryCommittedEvents() async throws {
        let fake = FollowGapFixture()
        let center = fake.center()
        try center.setEnabled(.subscriptions, true)
        try center.setEnabled(.upcoming, true)
        try center.setSystemNotificationsEnabled(true)
        let record = try center.subscribe(title: "星环战记")
        fake.permission = .denied
        await center.checkDue()
        #expect(fake.requests == 0 && fake.attempts == 0)
        fake.permission = .provisional
        fake.episodes.insert(4)
        fake.failDelivery = true
        _ = try await center.checkNow(record.id)
        fake.failDelivery = false
        let result = try await center.checkNow(record.id)
        #expect(fake.attempts == 1 && fake.posted.isEmpty)
        #expect(result.failures == 0 && center.lastCheckErrors.isEmpty)
        #expect(try center.pendingEvents().map(\.kind) == [.firstAvailable, .episodesAdded])
        fake.episodes.insert(5)
        _ = try await center.checkNow(record.id)
        #expect(fake.posted.map(\.episodes) == [[5]])
    }

    @Test func disablingAndReenablingWhileAuthorizationIsSuspendedBlocksStaleDelivery() async throws {
        let fake = FollowGapFixture(), hold = FollowGapHold()
        fake.settingsHold = hold
        fake.permission = .authorized
        let center = fake.center()
        try center.setEnabled(.subscriptions, true)
        try center.setEnabled(.upcoming, true)
        try center.setSystemNotificationsEnabled(true)
        let record = try center.subscribe(title: "晴空物语")
        let check = Task { try await center.checkNow(record.id) }
        defer { hold.open() }
        try await hold.waitUntilBlocked()
        #expect(try center.pendingEvents().count == 1)
        try center.setSystemNotificationsEnabled(false)
        try center.setSystemNotificationsEnabled(true)
        hold.open()
        _ = try await check.value
        #expect(fake.posted.isEmpty && center.checkingIDs.isEmpty)
    }

    @Test func sourceRefreshPreservesPermissionRequestAndSettingsQuery() async throws {
        let fake = FollowGapFixture(), prompt = FollowGapHold(), settings = FollowGapHold()
        defer { prompt.open(); settings.open() }
        let center = fake.center()
        try center.setEnabled(.subscriptions, true)
        try center.setSystemNotificationsEnabled(true)
        fake.requestHold = prompt
        fake.settingsHold = settings
        let request = Task { try await center.requestNotificationAuthorization() }
        let query = Task { await center.notificationAuthorization() }
        try await prompt.waitUntilBlocked()
        try await settings.waitUntilBlocked()
        center.configurationChanged() // e.g. vodSources refreshed, feature switches unchanged
        prompt.open()
        #expect(try await request.value == .authorized)
        settings.open()
        #expect(await query.value == .authorized)
        #expect(fake.requests == 1 && fake.reads == 1)
    }

    @Test func optInDoesNotInvalidateSettingsButDisablingMasterInvalidatesPrompt() async throws {
        let fake = FollowGapFixture(), settings = FollowGapHold(), prompt = FollowGapHold()
        defer { settings.open(); prompt.open() }
        let center = fake.center()
        try center.setEnabled(.subscriptions, true)
        fake.settingsHold = settings
        let query = Task { await center.notificationAuthorization() }
        try await settings.waitUntilBlocked()
        try center.setSystemNotificationsEnabled(true)
        settings.open()
        #expect(await query.value == .notDetermined)
        fake.requestHold = prompt
        let request = Task { try await center.requestNotificationAuthorization() }
        try await prompt.waitUntilBlocked()
        fake.master = false
        center.configurationChanged()
        fake.master = true
        center.configurationChanged()
        prompt.open()
        await #expect(throws: VodFollowError.stale) { try await request.value }
    }

    @Test func disablingSubscriptionsInvalidatesInFlightPermissionEvenAfterReenable() async throws {
        let fake = FollowGapFixture(), prompt = FollowGapHold()
        defer { prompt.open() }
        let center = fake.center()
        try center.setEnabled(.subscriptions, true)
        try center.setSystemNotificationsEnabled(true)
        fake.requestHold = prompt
        let request = Task { try await center.requestNotificationAuthorization() }
        try await prompt.waitUntilBlocked()
        try center.setEnabled(.subscriptions, false)
        #expect(!center.systemNotificationsEnabled)
        try center.setEnabled(.subscriptions, true)
        #expect(center.systemNotificationsEnabled)
        prompt.open()
        await #expect(throws: VodFollowError.stale) { try await request.value }
        #expect(fake.requests == 1 && fake.permission == .authorized)
    }

    @Test func disablingSubscriptionsStopsRemainingPostsInCommittedBatch() async throws {
        let fake = FollowGapFixture(), post = FollowGapHold()
        defer { post.open() }
        let center = fake.center()
        try center.setEnabled(.subscriptions, true)
        try center.setEnabled(.preferences, true)
        let id = try center.subscribe(title: "Fixture Series").id
        _ = try await center.checkNow(id)
        try center.setSystemNotificationsEnabled(true)
        fake.permission = .authorized
        fake.episodes = [1, 2, 3, 4]
        fake.postHold = post
        let check = Task { try await center.checkNow(id) }
        try await post.waitUntilBlocked()
        #expect(try center.pendingEvents().map(\.kind) == [.firstAvailable, .gapsFilled, .episodesAdded])
        #expect(fake.attempts == 1 && fake.posted.isEmpty)
        try center.setEnabled(.subscriptions, false)
        #expect(center.checkingIDs.isEmpty)
        try center.setEnabled(.subscriptions, true)
        post.open()
        // The first post was already handed off. The second must never reach the notifier.
        let saved = try await check.value
        #expect(saved.knownEpisodes == fake.episodes && saved.failures == 0)
        #expect(fake.attempts == 1 && fake.posted.map(\.kind) == [.gapsFilled])
        #expect(try center.pendingEvents().isEmpty)
        #expect(center.lastCheckErrors.isEmpty)
    }

    @Test func watchingAnEarlierEpisodeDoesNotSilenceANewlySavedUpdate() async throws {
        @MainActor func reached(_ condition: () -> Bool) async -> Bool {
            let deadline = ContinuousClock.now.advanced(by: .seconds(2))
            while !condition() && ContinuousClock.now < deadline { await Task.yield() }
            return condition()
        }
        let fake = FollowGapFixture(), settings = FollowGapHold()
        defer { settings.open() }
        let center = fake.center()
        try center.setEnabled(.subscriptions, true)
        let id = try center.subscribe(title: "星环战记").id
        fake.episodes = [1]
        _ = try await center.checkNow(id)
        try center.setSystemNotificationsEnabled(true)
        fake.permission = .authorized
        fake.episodes = [1, 2]
        fake.settingsHold = settings
        let check = Task { try await center.checkNow(id) }
        let blocked = await reached({ settings.isBlocked })
        try #require(blocked)
        try center.markWatched(1, for: id)
        settings.open()
        _ = try await check.value
        #expect(try center.list().first?.watchedThrough == 1)
        #expect(fake.posted.map(\.episodes) == [[2]])
        #expect(center.checkingIDs.isEmpty && center.lastCheckErrors.isEmpty)
    }

    @Test func sourceRefreshDoesNotInterruptCommittedNotificationBatch() async throws {
        let fake = FollowGapFixture(), post = FollowGapHold()
        defer { post.open() }
        let center = fake.center()
        try center.setEnabled(.subscriptions, true)
        try center.setEnabled(.preferences, true)
        let id = try center.subscribe(title: "Fixture Series").id
        _ = try await center.checkNow(id)
        try center.setSystemNotificationsEnabled(true)
        fake.permission = .authorized
        fake.episodes = [1, 2, 3, 4]
        fake.postHold = post
        let check = Task { try await center.checkNow(id) }
        try await post.waitUntilBlocked()
        center.configurationChanged()
        post.open()
        _ = try await check.value
        #expect(fake.posted.map(\.kind) == [.gapsFilled, .episodesAdded])
        #expect(fake.posted.map(\.episodes) == [[2], [4]])
        #expect(center.checkingIDs.isEmpty && center.lastCheckErrors.isEmpty)
    }

    @Test func cancellingDuringNotificationKeepsCommittedResultWithoutDeferral() async throws {
        let fake = FollowGapFixture(), settings = FollowGapHold()
        defer { settings.open() }
        let center = fake.center()
        try center.setEnabled(.subscriptions, true)
        try center.setEnabled(.upcoming, true)
        try center.setCheckInterval(hours: 1)
        try center.setSystemNotificationsEnabled(true)
        let id = try center.subscribe(title: "Fixture Series").id
        fake.permission = .authorized
        fake.settingsHold = settings
        let check = Task { try await center.checkNow(id) }
        try await settings.waitUntilBlocked()
        let saved = try #require(center.list().first)
        #expect(saved.lastSuccess == fake.clock.now() && saved.failures == 0)
        // Move the clock to the next due date while delivery is pending. A mistaken
        // 300-second deferral on cancel would suppress the next check below.
        fake.clock.advance(seconds: 3600)
        center.cancelCheck(id)
        settings.open()
        let result = try await check.value
        #expect(result.id == id && result.lastSuccess == saved.lastSuccess)
        #expect(result.knownEpisodes == fake.episodes && result.nextCheck == fake.clock.now())
        #expect(fake.posted.isEmpty && center.checkingIDs.isEmpty && center.lastCheckErrors.isEmpty)
        #expect(try center.pendingEvents().count == 1)
        await center.checkDue()
        #expect(fake.calls == [id: 2] && fake.attempts == 0)
    }

    @Test func cancelledCheckDeferralSurvivesSourceRefreshUntilExpiryOrOptOut() async throws {
        let fake = FollowGapFixture(), first = FollowGapHold(), second = FollowGapHold()
        defer { first.open(); second.open() }
        let center = fake.center()
        try center.setEnabled(.subscriptions, true)
        let a = try center.subscribe(title: "First Series").id
        let b = try center.subscribe(title: "Second Series").id
        fake.holds = [a: first, b: second]
        let checkA = Task { try await center.checkNow(a) }
        let checkB = Task { try await center.checkNow(b) }
        try await first.waitUntilBlocked()
        try await second.waitUntilBlocked()
        center.cancelCheck(a)
        first.open()
        await #expect(throws: VodFollowError.stale) { try await checkA.value }
        fake.clock.advance(seconds: 100)
        center.cancelCheck(b)
        second.open()
        await #expect(throws: VodFollowError.stale) { try await checkB.value }
        center.configurationChanged()
        try center.setEnabled(.preferences, true)
        fake.clock.advance(seconds: 199)
        await center.checkDue()
        #expect(fake.calls == [a: 1, b: 1])
        fake.clock.advance(seconds: 1)
        await center.checkDue()
        #expect(fake.calls == [a: 2, b: 1])
        try center.setEnabled(.subscriptions, false)
        try center.setEnabled(.subscriptions, true)
        await center.checkDue()
        #expect(fake.calls == [a: 2, b: 2])
    }

    @Test func cancelIsPerRecordCoalescedAndDoesNotCauseImmediateRescheduling() async throws {
        let fake = FollowGapFixture()
        let center = fake.center()
        try center.setEnabled(.subscriptions, true)
        let a = try center.subscribe(title: "雾港的回声").id
        let b = try center.subscribe(title: "晴空物语").id
        let first = FollowGapHold(), second = FollowGapHold()
        defer { first.open(); second.open() }
        fake.holds = [a: first, b: second]
        let check = Task { try await center.checkNow(a) }
        let other = Task { try await center.checkNow(b) }
        try await first.waitUntilBlocked()
        try await second.waitUntilBlocked()
        #expect(center.checkingIDs == [a, b])
        var joined = false
        let shared = Task {
            joined = true
            return try await center.checkNow(a)
        }
        while !joined { await Task.yield() }
        center.cancelCheck(a)
        #expect(center.checkingIDs == [b])
        first.open()
        second.open()
        await #expect(throws: VodFollowError.stale) { try await check.value }
        await #expect(throws: VodFollowError.stale) { try await shared.value }
        _ = try await other.value
        #expect(center.checkingIDs.isEmpty && center.lastCheckErrors.isEmpty)
        #expect(try center.list().allSatisfy { $0.failures == 0 })
        #expect(try center.pendingEvents().map(\.subscriptionID) == [b])
        await center.checkDue()
        #expect(fake.calls == [a: 1, b: 1])
        fake.clock.advance(seconds: 300)
        await center.checkDue()
        #expect(fake.calls == [a: 2, b: 1])
    }

    @Test func oldCompletionDoesNotRemoveAnExplicitReplacementCheck() async throws {
        let fake = FollowGapFixture(), old = FollowGapHold(), new = FollowGapHold()
        defer { old.open(); new.open() }
        let center = fake.center()
        try center.setEnabled(.subscriptions, true)
        let id = try center.subscribe(title: "星环战记").id
        fake.holds[id] = old
        let first = Task { try await center.checkNow(id) }
        try await old.waitUntilBlocked()
        center.cancelCheck(id)
        fake.episodes = [2]
        fake.holds[id] = new
        let retry = Task { try await center.checkNow(id) }
        try await new.waitUntilBlocked()
        old.open()
        await #expect(throws: VodFollowError.stale) { try await first.value }
        #expect(center.checkingIDs == [id])
        new.open()
        let row = try await retry.value
        #expect(row.knownEpisodes == [2] && center.checkingIDs.isEmpty)
    }

    @Test func lastErrorIsTypedPerRecordAndClearsOnSuccessOrInvalidation() async throws {
        let fake = FollowGapFixture(), center = fake.center()
        try center.setEnabled(.subscriptions, true)
        let id = try center.subscribe(title: "时轨之门").id
        fake.issue = VodFollowError.ambiguous
        await center.checkDue()
        #expect(center.lastCheckErrors == [id: .ambiguous] && center.checkingIDs.isEmpty)
        fake.issue = URLError(.badServerResponse)
        await #expect(throws: VodFollowError.unavailable) { try await center.checkNow(id) }
        #expect(center.lastCheckErrors[id] == .unavailable)
        fake.issue = nil
        _ = try await center.checkNow(id)
        #expect(center.lastCheckErrors.isEmpty)
        fake.issue = VodFollowError.noSources
        await #expect(throws: VodFollowError.noSources) { try await center.checkNow(id) }
        try center.unsubscribe(id)
        #expect(center.lastCheckErrors.isEmpty)
    }

    @Test func onlyAnActualUpgradePromotionIsLabelledAndManualSelectionStillWins() async throws {
        let folder = try ArtworkTestSupport.scratchFolder("follow-promotion")
        defer { try? FileManager.default.removeItem(at: folder) }
        let prefs = FlayerPreferencesStore(fileURL: folder.appendingPathComponent("prefs.json"))
        prefs.value.vodEnabled = true
        prefs.value.persistHistory = false
        prefs.value.vodSupply.options.explanationsEnabled = true
        let a = try VodSource(name: "A", address: "https://a.fixture.invalid")
        let b = try VodSource(name: "B", address: "https://b.fixture.invalid")
        prefs.value.vodSources = [a, b]
        let library = MediaLibrary(databaseURL: folder.appendingPathComponent("library.sqlite"))
        defer { library.close() }
        let low = VodLineSelection(sourceID: a.id, vodID: "x", lineName: "A", lineIndex: 0)
        let high = VodLineSelection(sourceID: b.id, vodID: "y", lineName: "B", lineIndex: 0)
        let name = "时轨之门"
        let url = try #require(URL(string: "https://media.fixture.invalid/stream"))
        let episodes = [1, 2].map { VodEpisode(number: $0, label: "E\($0)", streamURL: url) }
        func title(_ lines: [VodLineSelection]) -> VodTitle {
            let key = VodIdentity.titleKey(title: name, year: 2026)
            return .init(
                id: key, titleKey: key, title: name, year: 2026,
                offers: lines.map { line in
                    .init(
                        source: line.sourceID == a.id ? a : b, vodID: line.vodID, title: name, year: 2026,
                        lines: [.init(index: line.lineIndex, name: line.lineName, episodes: episodes)], detailLoaded: true)
                })
        }
        let original = title([low, high])
        let seed = VodDiscoveryCenter(
            file: library.databaseURL.appendingPathExtension("vod-follow.sqlite"), master: { true },
            lookup: { _, _, _ in
                .init(lines: [.init(selection: high, episodes: [1, 2], aligned: [1, 2], height: 1080)])
            }, charts: { _, _ in [] }, scheduling: false)
        let fake = FollowGapFixture()
        fake.permission = .authorized
        seed.installFollowNotifier(fake)
        try seed.setEnabled(.subscriptions, true)
        try seed.setEnabled(.upcoming, true)
        try seed.setEnabled(.preferences, true)
        try seed.setEnabled(.upgrades, true)
        try seed.setSystemNotificationsEnabled(true)
        let record = try seed.subscribe(
            title: name, year: 2026, watchedThrough: 1,
            preferences: .init(preferredSourceID: b.id, allowUpgrade: true))
        seed.playback(title: original, episode: 1, selection: low, height: 720, finished: false)
        _ = try await seed.checkNow(record.id)
        #expect(fake.posted.map(\.kind) == [.firstAvailable, .qualityUpgrade])
        try seed.setSystemNotificationsEnabled(false)
        // The real store installs its own policy on construction. The seed's standalone flags
        // cannot grant app permissions, and a disabled policy correctly discards a saved upgrade.
        try prefs.setVodFeature(.seriesSubscriptions, enabled: true)
        try prefs.setVodFeature(.subscriptionPreferences, enabled: true)
        try prefs.setVodFeature(.subscriptionUpgrades, enabled: true)
        let store = VodStore(preferences: { prefs }, library: library, automaticSourceMaintenance: false)
        defer { store.itemStore.close() }
        let restored = try #require(store.discovery.list().first)
        #expect(restored.id == record.id && restored.lastUpgrade?.episode == 2)
        #expect(store.subscriptionLine(for: original, episode: 2) == high)
        let winner = try #require(store.explainLines(for: original, episode: 2).first)
        #expect(winner.line == high && winner.reason == .followQualityUpgrade)
        #expect(store.chosenLine(for: original, episode: 2) == high)
        #expect(try store.explainLines(for: original, episode: 1).first?.reason == .chosen)
        #expect(try store.explainLines(for: title([high, low]), episode: 2).first?.reason == .chosen)
        // A source preference may promote another route with the same display label; it is not verified.
        let other = VodLineSelection(sourceID: b.id, vodID: "z", lineName: "B", lineIndex: 0)
        let preference = try #require(store.explainLines(for: title([low, other]), episode: 2).first)
        #expect(preference.line == other && preference.reason == .chosen)
        store.switchLine(low, for: original, reopenIfPlaying: false)
        let manual = try store.explainLines(for: original, episode: 2)
        #expect(manual.first?.line == low && manual.first?.reason == .manuallyPreferred)
        #expect(!manual.contains { $0.reason == .followQualityUpgrade })
    }

    @Test func chartReadsBothProviderShapesAndOnlyPermittedArtworkWithoutFetching() throws {
        let host = ArtworkService.bangumi.imageHost
        let row: [String: Any] = [
            "id": 11, "type": 2, "name": "晴空物语", "rank": 23, "rating": ["score": 8.5],
            "images": ["large": "https://other.fixture.invalid/x", "common": "//\(host)/a"],
        ]
        let calendar = try JSONSerialization.data(withJSONObject: [["weekday": ["id": 4], "items": [row]]])
        let first = try #require(VodBangumiCharts.parse(calendar, kind: .calendar).first)
        #expect(first.weekday == 4 && first.score == 8.5 && first.rank == 23)
        #expect(first.posterURL?.absoluteString == "https://\(host)/a")
        let rows: [[String: Any]] = [
            ["id": 1, "type": 2, "name": "星环战记", "rating": ["rank": 7, "score": 9.1],
             "images": ["large": "http://\(host)/b"]],
            ["id": 2, "type": 2, "name": "雾港的回声", "rating": ["rank": true, "score": true],
             "images": ["common": "https://\(host).fixture.invalid/b"]],
            ["id": 3, "type": 2, "name": "晴空物语", "rank": 2.5, "score": 11],
            ["id": 4, "type": 2, "name": "时轨之门", "rank": 0, "score": -0.1],
        ]
        let data = try JSONSerialization.data(withJSONObject: ["data": rows])
        let popular = try VodBangumiCharts.parse(data, kind: .popular)
        try #require(popular.count == 4)
        #expect(popular[0].posterURL?.absoluteString == "https://\(host)/b")
        #expect(popular[0].score == 9.1 && popular[0].rank == 7 && popular[0].weekday == nil)
        #expect(popular.dropFirst().allSatisfy { $0.rank == nil && $0.score == nil && $0.posterURL == nil })
    }
}
