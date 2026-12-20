import Foundation
import Testing
@testable import Flayer

/// The pieces of the foundation task (T0) that stood in for a back-end interface, now on the real one: the player error texts, the
/// PanSou sign-in state, the follow notifier and its click, the recommended set, the line-promotion field, the source health model and
/// the import summary name.

private final class MemoryPanVault: VodPanSouTokenStoring, @unchecked Sendable {
    private let lock = NSLock()
    private var token: VodPanSouToken?
    private var readCount = 0
    init(_ token: VodPanSouToken? = nil) { self.token = token }
    /// How many times the connection asked the vault for the saved login.
    var reads: Int { lock.withLock { readCount } }
    func read(for endpoint: VodPanSouEndpoint) throws -> VodPanSouToken? { lock.withLock { readCount += 1; return token } }
    func set(_ token: VodPanSouToken?, for endpoint: VodPanSouEndpoint) throws { lock.withLock { self.token = token } }
    func remove(_ rejected: VodPanSouToken, for endpoint: VodPanSouEndpoint) throws { lock.withLock { if token == rejected { token = nil } } }
}

/// Answers `health` and the login by path; every other path is a 404.
private final class ScriptedPan: VodPanSouTransporting, @unchecked Sendable {
    let authEnabled: Bool
    let expiry: Int64
    init(authEnabled: Bool, expiry: Int64) { self.authEnabled = authEnabled; self.expiry = expiry }
    func exchange(_ request: URLRequest, limit: Int) async throws -> VodPanSouReply {
        let path = request.url?.path ?? ""
        if path.hasSuffix("/api/health") {
            return .init(status: 200, data: Data(#"{"status":"ok","auth_enabled":\#(authEnabled)}"#.utf8))
        }
        if path.hasSuffix("/api/auth/login") {
            return .init(status: 200, data: Data(#"{"token":"fixture-token","expires_at":\#(expiry)}"#.utf8))
        }
        return .init(status: 404, data: Data())
    }
}

@MainActor private final class FollowFake: VodFollowNotifying {
    var onNotificationOpened: (@MainActor (VodFollowEvent.ID) -> Void)?
    private(set) var authorizationReads = 0
    func authorization() async -> VodFollowNotificationAuthorization { authorizationReads += 1; return .authorized }
    func requestAuthorization() async throws -> VodFollowNotificationAuthorization { .authorized }
    func post(_ event: VodFollowEvent, title: String) async throws {}
}

@MainActor
@Suite("Foundation on the real back-end interfaces")
struct FrontEndBackendSwitchTests {
    private func folder() throws -> URL { try ArtworkTestSupport.scratchFolder("fe-backend-switch") }

    private func store(_ folder: URL, endpoint: String? = "https://pan-a.invalid/") throws -> FlayerPreferencesStore {
        let p = FlayerPreferencesStore(fileURL: folder.appendingPathComponent("prefs.json"))
        p.value.vodEnabled = true
        try p.setVodFeature(.panSou, enabled: true)
        if let endpoint { try p.setVodPanSouEndpoint(endpoint) }
        return p
    }

    private func session(_ folder: URL, preferences: FlayerPreferencesStore) -> FlayerSession {
        let lib = MediaLibrary(databaseURL: folder.appendingPathComponent("library.sqlite"), drives: RemoteDriveRegistry())
        let c = PlaybackCoordinator(configuration: .init(softwareRendering: true, audioEnabled: false, persistHistory: false),
                                    playlist: PlaylistStore(fileURL: folder.appendingPathComponent("list.json")), library: lib)
        let session = FlayerSession(controller: c)
        session.attachedPreferences = preferences
        return session
    }

    // MARK: B6 player error texts

    @Test func theTwoNewPlayerErrorsHaveTheirOwnTexts() {
        let all: [VodPlayerError] = [.disabled, .invalidTitle, .invalidMarkers, .invalidRate, .invalidDocument, .unsupportedVersion,
                                     .limitExceeded, .storageUnavailable, .invalidRule, .notVodPlayback, .effectsUnavailable,
                                     .incompatiblePictureMode]
        let texts = all.map { VodPlayerErrorText.message($0, context: .playback) }
        #expect(Set(texts).count == all.count && texts.allSatisfy { !$0.isEmpty })
        #expect(VodPlayerErrorText.message(.effectsUnavailable, context: .playback) == FL("需要 mpv 内核，且片源已经开始播放。"))
        #expect(VodPlayerErrorText.message(.incompatiblePictureMode, context: .playback)
                == FL("全局画面效果为“关闭”或“自定义”时，不能单独选择。"))
    }

    // MARK: E1 sign-in state of the PanSou connection

    @Test func theConnectionReadsTheSignInStateOfTheClient() async throws {
        let d = try folder()
        defer { try? FileManager.default.removeItem(at: d) }
        let p = try store(d)
        let expiry = Int64(Date().timeIntervalSince1970) + 3600

        let open = VodPanSouConnection(preferences: { p }, vault: MemoryPanVault(), transport: ScriptedPan(authEnabled: false, expiry: expiry))
        #expect(open.authState == nil)
        await open.test()
        #expect(open.authState == .notRequired, "only an explicit health answer of auth=false means no sign-in is needed")

        let vault = MemoryPanVault()
        let connection = VodPanSouConnection(preferences: { p }, vault: vault, transport: ScriptedPan(authEnabled: true, expiry: expiry))
        await connection.test()
        #expect(connection.authState == .signedOut)
        try await connection.signIn(username: "fixture", password: "fixture")  // l10n-ignore
        #expect(connection.authState == .signedIn(expiresAt: Date(timeIntervalSince1970: Double(expiry))))
        try await connection.signOut()
        #expect(connection.authState == .signedOut)
    }

    @Test func aStoredLoginShowsAsSignedInAfterARefreshAndTheStateBelongsToOneAddress() async throws {
        let d = try folder()
        defer { try? FileManager.default.removeItem(at: d) }
        let p = try store(d)
        let expiry = Int64(Date().timeIntervalSince1970) + 3600
        let vault = MemoryPanVault(VodPanSouToken(bearer: "stored-token", expiresAt: expiry))
        let connection = VodPanSouConnection(preferences: { p }, vault: vault, transport: ScriptedPan(authEnabled: true, expiry: expiry))
        await connection.refreshAuthState()
        #expect(connection.authState == .signedIn(expiresAt: Date(timeIntervalSince1970: Double(expiry))))
        try p.setVodPanSouEndpoint("https://pan-b.invalid/")
        #expect(connection.authState == nil, "the answer of the old address is not shown for the new one")
        try p.setVodFeature(.panSou, enabled: false)
        await connection.refreshAuthState()
        #expect(connection.authState == nil, "with the switch off nothing is read")
    }

    @Test func withTheSwitchOrTheMasterOffTheSignInStateIsNeverRead() async throws {
        let d = try folder()
        defer { try? FileManager.default.removeItem(at: d) }
        let p = try store(d)
        let expiry = Int64(Date().timeIntervalSince1970) + 3600
        let vault = MemoryPanVault(VodPanSouToken(bearer: "stored-token", expiresAt: expiry))
        let connection = VodPanSouConnection(preferences: { p }, vault: vault, transport: ScriptedPan(authEnabled: true, expiry: expiry))
        await connection.refreshAuthState()
        #expect(connection.authState == .signedIn(expiresAt: Date(timeIntervalSince1970: Double(expiry))))
        let readWhileOn = vault.reads
        #expect(readWhileOn > 0, "the counter sees a read when the switch is on")
        try p.setVodFeature(.panSou, enabled: false)
        await connection.refreshAuthState()
        #expect(connection.authState == nil && connection.lastError == nil)
        #expect(vault.reads == readWhileOn, "with the switch off the saved login is not read")
        try p.setVodFeature(.panSou, enabled: true)
        p.value.vodEnabled = false
        await connection.refreshAuthState()
        #expect(connection.authState == nil && connection.lastError == nil)
        #expect(vault.reads == readWhileOn, "with the master off the saved login is not read")
    }

    @Test func anExpiredStoredLoginIsSignedOut() async throws {
        let d = try folder()
        defer { try? FileManager.default.removeItem(at: d) }
        let p = try store(d)
        let past = Int64(Date().timeIntervalSince1970) - 60
        let vault = MemoryPanVault(VodPanSouToken(bearer: "stored-token", expiresAt: past))
        let connection = VodPanSouConnection(preferences: { p }, vault: vault, transport: ScriptedPan(authEnabled: true, expiry: past))
        await connection.refreshAuthState()
        #expect(connection.authState == .signedOut)
    }

    @Test func theRevisionStaysBecauseTheBackEndClosesTheClientWithoutTellingTheHolder() throws {
        let d = try folder()
        defer { try? FileManager.default.removeItem(at: d) }
        let p = try store(d)
        let before = p.vodPanSouRevision
        try p.setVodPanSouEndpoint("https://pan-b.invalid/")
        #expect(p.vodPanSouRevision > before, "the owner closes the client; only the revision tells a holder that its client is dead")
    }

    // MARK: C1 and R4 follow notifier and click

    private func followPreferences(_ folder: URL, master: Bool = true, subscriptions: Bool = true) throws -> FlayerPreferencesStore {
        let p = FlayerPreferencesStore(fileURL: folder.appendingPathComponent("prefs.json"))
        p.value.vodEnabled = master
        if subscriptions { try p.setVodFeature(.seriesSubscriptions, enabled: true) }
        return p
    }

    @Test func theFollowLaunchInstallsTheNotifierAndBindsTheClick() async throws {
        let d = try folder()
        defer { try? FileManager.default.removeItem(at: d) }
        let p = try followPreferences(d)
        let s = session(d, preferences: p)
        let fake = FollowFake()
        s.followNotifier = fake
        s.startFollowLaunch()
        await s.followLaunchTask?.value
        #expect(s.hasVodLoaded)
        let center = s.vod.discovery
        #expect(center.onNotificationOpened != nil)
        // The fake is the installed notifier: the centre hands it the click callback once the user has opted in.
        #expect(fake.onNotificationOpened == nil)
        try center.setSystemNotificationsEnabled(true)
        #expect(fake.onNotificationOpened != nil)
        // A click goes to the home page, from the top.
        s.ui.navigation.select(.drives)
        s.ui.homeScrollOffsets[.home] = 480
        center.onNotificationOpened?(UUID())
        #expect(s.ui.navigation.route == HomeRoute.root(of: .home))
        #expect(s.ui.homeScrollOffsets[.home] == nil)
        #expect(s.ui.overlay == .none)
    }

    @Test func withTheFollowSwitchOrTheMasterOffNothingIsBuiltInstalledOrBound() async throws {
        let d = try folder()
        defer { try? FileManager.default.removeItem(at: d) }
        for (master, subscriptions) in [(true, false), (false, true), (false, false)] {
            let p = try followPreferences(d, master: master, subscriptions: subscriptions)
            let s = session(d, preferences: p)
            let fake = FollowFake()
            s.followNotifier = fake
            s.startFollowLaunch()
            await s.followLaunchTask?.value
            #expect(!s.hasVodLoaded, "master \(master), subscriptions \(subscriptions)")
            #expect(fake.onNotificationOpened == nil && fake.authorizationReads == 0)
        }
    }

    // MARK: E2 hand-off of a share

    /// A coordinator on the fake hand-off system of the tests, so that no application of the machine decides anything. The cloud client
    /// is installed, or nothing is.
    private func injectedCoordinator(_ p: FlayerPreferencesStore, cloudInstalled: Bool) -> HandoffCoordinator {
        let fake = FakeHandoffSystem()
        if cloudInstalled { fake.installed[HandoffCoordinatorTests.cloud.bundleIdentifier!] = HandoffCoordinatorTests.cloud }
        let targets = HandoffTargets(system: fake, cloudHelperInstalled: { cloudInstalled }, prefersCloudByLanguage: { false })
        return HandoffCoordinator(system: fake, targets: targets, preferences: p)
    }

    // The fixture address is on the real share host on purpose: `VodPanSouShare` accepts only https://pan.quark.cn/s/<id>.
    private func panSouResult(_ id: String = "fixture01") throws -> VodPanSouResult {
        let share = try #require(VodPanSouShare("https://pan.quark.cn/s/\(id)", extractionCode: "ab12"))
        return VodPanSouResult(share: share, title: "星环战记 第一季", source: nil, sourceDate: nil, sizeBytes: nil, sizeText: nil, // l10n-ignore
                               session: UUID())
    }

    @Test func handingOffAShareQueuesARequestAndNotesItInTheLog() throws {
        let d = try folder()
        defer { try? FileManager.default.removeItem(at: d) }
        let p = try store(d)
        let s = session(d, preferences: p)
        s.handoff = injectedCoordinator(p, cloudInstalled: true)
        let result = try panSouResult()
        let id = try s.handOffPanSou(result)
        let entry = try #require(s.panSouHandoffs.entry(id))
        #expect(entry.title == result.title && entry.hasExtractionCode && s.panSouHandoffs.isPanSou(id))
        #expect(s.handoff.outcome(for: id) == nil, "a request waiting for the user has no outcome yet")
        #expect(entry.phase == .awaitingConfirmation)
        try p.setVodFeature(.panSou, enabled: false)
        #expect(throws: VodPanSouError.disabled) { _ = try s.handOffPanSou(result) }
        #expect(s.panSouHandoffs.entries.count == 1)
    }

    @Test func aShareWithNoCloudClientIsNotedAsNoClient() throws {
        let d = try folder()
        defer { try? FileManager.default.removeItem(at: d) }
        let p = try store(d)
        let s = session(d, preferences: p)
        s.handoff = injectedCoordinator(p, cloudInstalled: false)
        let id = try s.handOffPanSou(try panSouResult())
        guard case .noApplicationFound? = s.handoff.outcome(for: id) else { Issue.record("expected no application found"); return }
        #expect(s.panSouHandoffs.entry(id)?.phase == .noClient)
    }

    @Test func theCallbackStaysChainedBehindTheWatcherRegistration() async throws {
        let d = try folder()
        defer { try? FileManager.default.removeItem(at: d) }
        let p = try store(d)
        let s = session(d, preferences: p)
        let cloud = try HandoffArrivalWatcherTests.Setup(history: false)
        defer { cloud.remove() }
        cloud.store.value.vodEnabled = true
        cloud.store.value.setVodOptIn(.panSou, to: true)
        let watcher = cloud.watcher
        watcher.setCloudFolder(HandoffArrivalWatcherTests.cloudFolder)
        _ = watcher.beginCloudWatch()
        // The session's own coordinator carries the callback that registers with the arrival watcher (its system is the live one, so the
        // phase of the request is not looked at here).
        s.handoffArrivals = watcher
        let id = try s.handOffPanSou(try panSouResult())
        let callback = try #require(s.handoff.didHandOffPanSou)
        callback([id])
        #expect(s.panSouHandoffs.entry(id)?.phase == .handedOff, "the log moves to handed-off")
        let old = HandoffArrivalWatcherTests.entry("时轨之门.mp4")
        cloud.listing.set(HandoffArrivalWatcherTests.cloudFolder, [old])
        _ = await watcher.pollCloud()
        let fresh = HandoffArrivalWatcherTests.entry("星环战记.mkv")
        cloud.listing.set(HandoffArrivalWatcherTests.cloudFolder, [old, fresh])
        _ = await watcher.pollCloud()
        #expect(watcher.cloudCandidates(for: id).map(\.url) == [fresh.url], "the share is registered with the arrival watcher")
    }

    @Test func aRefusedHandOffInstallsNothingOnTheCoordinator() throws {
        let d = try folder()
        defer { try? FileManager.default.removeItem(at: d) }
        let p = try store(d)
        let s = session(d, preferences: p)
        let coordinator = injectedCoordinator(p, cloudInstalled: true)
        s.handoff = coordinator
        let result = try panSouResult()
        try p.setVodFeature(.panSou, enabled: false)
        #expect(throws: VodPanSouError.disabled) { _ = try s.handOffPanSou(result) }
        #expect(coordinator.didHandOffPanSou == nil, "the feature switch is off")
        try p.setVodFeature(.panSou, enabled: true)
        p.value.vodEnabled = false
        #expect(throws: VodPanSouError.disabled) { _ = try s.handOffPanSou(result) }
        #expect(coordinator.didHandOffPanSou == nil, "the master switch is off")
        #expect(s.panSouHandoffs.entries.isEmpty)
    }

    @Test func twoLogsInARowLeaveOneChainedClosureThatServesTheCurrentLog() throws {
        let d = try folder()
        defer { try? FileManager.default.removeItem(at: d) }
        let p = try store(d)
        let s = session(d, preferences: p)
        let coordinator = injectedCoordinator(p, cloudInstalled: true)
        var registered: [[UUID]] = []
        coordinator.didHandOffPanSou = { registered.append($0) }  // stands for the watcher registration of the session
        s.handoff = coordinator
        let first = s.panSouHandoffs
        let firstID = try s.handOffPanSou(try panSouResult("fixture01"))
        s.resetPanSouHandoffsForTesting()
        let second = s.panSouHandoffs
        #expect(second !== first)
        let secondID = try s.handOffPanSou(try panSouResult("fixture02"))
        let callback = try #require(coordinator.didHandOffPanSou)
        callback([firstID, secondID])
        #expect(registered == [[firstID, secondID]], "the earlier registration runs once, not once per log")
        #expect(second.entry(secondID)?.phase == .handedOff)
        #expect(second.entry(firstID) == nil)
        #expect(first.entry(firstID)?.phase == .awaitingConfirmation, "the log that was dropped is not served any more")
    }

    // MARK: D3 recommended set

    @Test func theRecommendedSetUsesTheBackEndPresetAndOnlyAddsTheFourFeatures() throws {
        let d = try folder()
        defer { try? FileManager.default.removeItem(at: d) }
        let p = FlayerPreferencesStore(fileURL: d.appendingPathComponent("prefs.json"))
        #expect(throws: VodSupplyError.disabled) { try VodRecommendedSet.apply(to: p) }
        #expect(VodRecommendedSet.isUntouched(p.value))
        p.value.vodEnabled = true
        try p.setVodFeature(.panSou, enabled: true)
        let others = VodFeature.allCases.filter { !VodRecommendedSet.features.contains($0) }.filter { p.value.featureOptedIn($0) }
        try VodRecommendedSet.apply(to: p)
        #expect(VodRecommendedSet.isFullyOn(p.value))
        #expect(VodFeature.allCases.filter { p.value.featureOptedIn($0) && !VodRecommendedSet.features.contains($0) } == others,
                "the preset touches exactly the four")
        #expect(p.value.vodSources.isEmpty && p.value.vodEnabled)
        let reloaded = FlayerPreferencesStore(fileURL: d.appendingPathComponent("prefs.json"))
        #expect(VodRecommendedSet.isFullyOn(reloaded.value), "the four are durable after the one write")
    }

    @Test func theRecommendedSetFailsAsTheBackEndPresetDoesAndLeavesTheFourOff() throws {
        // Only the back end's preset reports a failed write as `VodSupplyError.storage` (a feature switch reports
        // `VodNetworkPolicyError.storage`) and commits the four together or not at all.
        let d = try folder()
        defer { try? FileManager.default.removeItem(at: d) }
        let blocker = d.appendingPathComponent("blocker")
        try Data().write(to: blocker)
        let p = FlayerPreferencesStore(fileURL: blocker.appendingPathComponent("prefs.json"))
        p.value.vodEnabled = true
        #expect(throws: VodSupplyError.storage) { try VodRecommendedSet.apply(to: p) }
        #expect(VodRecommendedSet.isUntouched(p.value), "none of the four is on after a refused write")
    }

    // MARK: R5 announced promotion

    @Test func theAnnouncedPromotionIsPartOfTheItemFactsAndStartsEmpty() {
        var state = FlayerVodPlaybackUIState()
        #expect(state.announcedPromotion == nil)
        let before = state
        state.announcedPromotion = VodLinePromotion(titleKey: "时轨之门", episode: 2, sourceID: UUID(), lineName: "线路二", height: 1080)
        #expect(state != before)
        #expect(FlayerUIState().vodPlayback.announcedPromotion == nil)
    }

    // MARK: D5 source health model

    @Test func theHealthModelReadsTheDateOfTheLastFailureFromTheRecord() throws {
        let start = Date(timeIntervalSinceReferenceDate: 50_000)
        var once = VodSourceHealth()
        once.record(nil, at: start)
        once.record(.timeout, at: start.addingTimeInterval(1))
        let record = try #require(VodSourceHealthModel.make(once, probing: false))
        guard case .record(let percent, _, _, let failedAt) = record.state else { Issue.record("not a record"); return }
        #expect(percent == 50 && failedAt == start.addingTimeInterval(1))

        var paused = VodSourceHealth()
        for i in 0..<3 { paused.record(.timeout, at: start.addingTimeInterval(Double(i))) }
        let model = try #require(VodSourceHealthModel.make(paused, probing: true))
        guard case .autoPaused(let retryAt, let probing, _, _, let pausedFailedAt) = model.state else { Issue.record("not paused"); return }
        #expect(retryAt == paused.retryAt && probing && pausedFailedAt == start.addingTimeInterval(2))
        #expect(VodSourceHealthModel.make(nil, probing: true) == nil)
    }

    @Test func theHealthModelOfASourceFollowsTheStoresProbes() throws {
        let d = try folder()
        defer { try? FileManager.default.removeItem(at: d) }
        let prefs = FlayerPreferencesStore(fileURL: d.appendingPathComponent("prefs.json"))
        prefs.value.vodEnabled = true
        let row = try VodSource(name: "晴空物语", address: "https://health.invalid") // l10n-ignore
        prefs.value.vodSources = [row]
        try prefs.setVodFeature(.sourceHealth, enabled: true)
        let library = MediaLibrary(databaseURL: d.appendingPathComponent("test.sqlite"))
        let vod = VodStore(preferences: { prefs }, library: library, client: VodCMSClient(), catalog: nil, automaticSourceMaintenance: false)
        defer { vod.itemStore.close(); library.close() }
        #expect(VodSourceHealthModel.make(sourceID: row.id, in: vod) == nil)
        let now = Date()
        for _ in 0..<3 { vod.recordSupplyHealth([(row.id, .timeout)], now: now) }
        vod.testingHealthIDs = [row.id]
        #expect(vod.probingSourceIDs == [row.id])
        let model = try #require(VodSourceHealthModel.make(sourceID: row.id, in: vod))
        guard case .autoPaused(_, let probing, _, _, let failedAt) = model.state else { Issue.record("not paused"); return }
        #expect(probing && failedAt == now)
        vod.testingHealthIDs = []
        guard case .autoPaused(_, let idle, _, _, _) = try #require(VodSourceHealthModel.make(sourceID: row.id, in: vod)).state else {
            Issue.record("the source is no longer auto-paused after its probe ended")
            return
        }
        #expect(!idle)
    }

    // MARK: D1 import summary name

    @Test func theImportSummaryCarriesTheNameOfASkippedSite() throws {
        let data = try JSONSerialization.data(withJSONObject: ["sites": [
            ["type": 3, "name": "星环战记", "api": "csp_Fixture"],       // l10n-ignore
            ["type": 1, "api": "https://not-a-cms.invalid/", "searchable": 0],
        ]])
        let report = try VodTVBoxImport.parse(data)
        let summary = VodImportSummary.make(report, isVisible: { _ in true })
        #expect(summary.skipped.map(\.ordinal) == [1, 2])
        #expect(summary.skipped.first?.name == "星环战记") // l10n-ignore
        #expect(summary.skipped.last?.name == nil)
    }
}
