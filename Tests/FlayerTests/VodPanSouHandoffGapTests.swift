import Foundation
import Testing
@testable import Flayer

private struct PanSouSnapshotVault: VodPanSouTokenStoring {
    var token: VodPanSouToken?
    var denyRead = false

    func read(for endpoint: VodPanSouEndpoint) throws -> VodPanSouToken? {
        if denyRead { throw VodPanSouError.credentialUnavailable }
        return token
    }
    func set(_ token: VodPanSouToken?, for endpoint: VodPanSouEndpoint) throws {
        // A failed logout must still suppress the saved credential locally.
        throw VodPanSouError.credentialUnavailable
    }
    func remove(_ rejected: VodPanSouToken, for endpoint: VodPanSouEndpoint) throws {
        Issue.record("A snapshot must not remove a stored credential")
    }
}

private actor PanSouSnapshotTransport: VodPanSouTransporting {
    private(set) var calls = 0
    func exchange(_ request: URLRequest, limit: Int) async throws -> VodPanSouReply {
        calls += 1
        return .init(status: 200, data: Data(#"{"status":"ok","auth_enabled":false}"#.utf8))
    }
}

@Suite("PanSou snapshots and confirmed share arrivals", .serialized)
struct VodPanSouHandoffGapTests {
    private typealias Cloud = HandoffArrivalWatcherTests
    private typealias Fixture = HandoffCoordinatorTests.Fixture

    @Test func authReadsOnlyLocalStateUntilHealthExplicitlyOptsOut() async throws {
        let endpoint = try VodPanSouEndpoint("https://fixture.invalid")
        let transport = PanSouSnapshotTransport()
        let on = VodPanSouGate(masterEnabled: true, featureEnabled: true)
        func client(_ vault: PanSouSnapshotVault, gate: VodPanSouGate) -> VodPanSouClient {
            VodPanSouClient(endpoint: endpoint, gate: { gate }, vault: vault, transport: transport,
                            now: { Date(timeIntervalSince1970: 100) })
        }
        let denied = PanSouSnapshotVault(denyRead: true)
        for gate in [VodPanSouGate(masterEnabled: false, featureEnabled: true),
                     VodPanSouGate(masterEnabled: true, featureEnabled: false)] {
            let disabled = client(denied, gate: gate)
            await #expect(throws: VodPanSouError.disabled) { try await disabled.authState() }
        }
        let missing = client(.init(), gate: on)
        #expect(try await missing.authState() == .signedOut)
        let expired = client(.init(token: .init(bearer: "fixture", expiresAt: 100)), gate: on)
        #expect(try await expired.authState() == .signedOut)
        let valid = client(.init(token: .init(bearer: "fixture", expiresAt: 101)), gate: on)
        #expect(try await valid.authState() == .signedIn(expiresAt: Date(timeIntervalSince1970: 101)))
        await #expect(throws: VodPanSouError.credentialUnavailable) { try await valid.logout() }
        #expect(try await valid.authState() == .signedOut)
        let unavailable = client(denied, gate: on)
        await #expect(throws: VodPanSouError.credentialUnavailable) { try await unavailable.authState() }
        #expect(await transport.calls == 0)
        _ = try await unavailable.health()
        #expect(try await unavailable.authState() == .notRequired)
        #expect(await transport.calls == 1)
    }

    private func share(_ id: String = "A-B_C") throws -> VodPanSouShare {
        try #require(VodPanSouShare("https://\(HandoffRecogniser.shareHost)/s/\(id)?pwd=ab12&tracking=discard",
                                    extractionCode: nil))
    }

    @MainActor private func enable(_ store: FlayerPreferencesStore) {
        store.value.vodEnabled = true
        store.value.setVodOptIn(.panSou, to: true)
    }

    @Test @MainActor func shareUsesTheExistingSheetAndKeepsTheWholeValidatedID() async throws {
        let f = try Fixture(); defer { f.remove() }
        let item = try share()
        f.store.value.vodEnabled = true
        #expect(throws: VodPanSouError.disabled) { try f.coordinator.submitPanSou(item) }
        f.store.value.vodEnabled = false
        f.store.value.setVodOptIn(.panSou, to: true)
        #expect(throws: VodPanSouError.disabled) { try f.coordinator.submitPanSou(item) }
        #expect(f.coordinator.waitingCount == 0)
        enable(f.store)
        f.store.value.handoffSkipConfirmation = true
        let request = try f.coordinator.submitPanSou(item)
        await f.coordinator.waitUntilIdle()
        #expect(f.coordinator.pending == request)
        #expect(f.system.actions.isEmpty)
        #expect(request.extractionCode == "ab12")
        guard case .shareLink(let link) = request.item else { Issue.record("Not a share link"); return }
        #expect(link.shareID == "A-B_C")
        #expect(link.link == item.url.absoluteString)
        #expect(!link.link.contains("?"))
        let target = try #require(request.preselected)
        var handedOff: [UUID] = []
        f.coordinator.didHandOffPanSou = { handedOff = $0 }
        _ = await f.coordinator.confirm(target: target, rememberChoice: false)
        #expect(handedOff == [request.id])
        #expect(f.system.actions == [.copy(link.link + "\n提取码：ab12"), .openApplication(target.applicationURL)])
    }

    @Test @MainActor func batchOnlyRegistersConfirmedSearchRequestsAndNotExternalPastes() async throws {
        let f = try Fixture(); defer { f.remove() }
        enable(f.store)
        var ids: [UUID] = []
        f.coordinator.didHandOffPanSou = { ids.append(contentsOf: $0) }
        let a = try f.coordinator.submitPanSou(share("A"))
        let b = try f.coordinator.submitPanSou(share("B"))
        f.coordinator.submit([f.share()], origin: .external)
        let shown = f.coordinator.pendingBatch.map(\.id)
        #expect(shown == [a.id, b.id])
        let c = try f.coordinator.submitPanSou(share("C"))
        let target = try #require(a.preselected)
        _ = await f.coordinator.confirmBatch(target: target, rememberChoice: false, shown: [c.id])
        #expect(f.system.actions.isEmpty)
        _ = await f.coordinator.confirmBatch(target: target, rememberChoice: false, shown: shown)
        #expect(ids == shown)
        #expect(f.coordinator.pendingBatch.count == 1)
        _ = await f.coordinator.confirmBatch(target: target, rememberChoice: false)
        #expect(f.coordinator.pending?.id == c.id)
        f.coordinator.cancel()
        #expect(ids == shown)
    }

    @Test @MainActor func disabledWhilePendingOrNoClientOrFailedLaunchCannotRegister() async throws {
        struct Refused: Error {}
        let f = try Fixture(); defer { f.remove() }
        enable(f.store)
        f.coordinator.didHandOffPanSou = { _ in Issue.record("Unsuccessful hand-off registered") }
        let request = try f.coordinator.submitPanSou(share())
        let target = try #require(request.preselected)
        f.store.value.setVodOptIn(.panSou, to: false)
        _ = await f.coordinator.confirm(target: target, rememberChoice: true)
        #expect(f.system.actions.isEmpty)
        #expect(f.coordinator.pending == nil)
        enable(f.store)
        f.switches.helperInstalled = false
        let unavailable = try f.coordinator.submitPanSou(share())
        #expect(unavailable.candidates.isEmpty)
        #expect(f.coordinator.unhandled == [unavailable])
        f.store.value.vodEnabled = false
        #expect(f.coordinator.resolveUnhandled() == nil)
        #expect(f.system.actions.isEmpty)
        enable(f.store)
        f.switches.helperInstalled = true
        f.system.failure = Refused()
        _ = try f.coordinator.submitPanSou(share())
        let result = await f.coordinator.confirm(target: target, rememberChoice: false)
        guard case .failed? = result else { Issue.record("Expected a rejected launch"); return }
    }

    @Test @MainActor func candidatesRequireAChoiceAndOnlyOneRequestCanClaimEachVideo() async throws {
        let f = try Fixture(); defer { f.remove() }
        let s = try Cloud.Setup(history: false); defer { s.remove() }
        enable(f.store)
        enable(s.store)
        let watcher = s.watcher
        watcher.setCloudFolder(Cloud.cloudFolder)
        f.coordinator.didHandOff = { _, _ in _ = watcher.beginCloudWatch() }
        f.coordinator.didHandOffPanSou = { watcher.registerPanSouRequests($0) }
        let a = try f.coordinator.submitPanSou(share("A"))
        let b = try f.coordinator.submitPanSou(share("B"))
        let target = try #require(a.preselected)
        _ = await f.coordinator.confirmBatch(target: target, rememberChoice: false)
        let old = Cloud.entry("时轨之门.mp4")
        s.listing.set(Cloud.cloudFolder, [old])
        _ = await watcher.pollCloud()
        #expect(watcher.cloudCandidates(for: a.id).isEmpty)
        let one = Cloud.entry("星环战记.mkv"), two = Cloud.entry("晴空物语.mp4")
        s.listing.set(Cloud.cloudFolder, [old, one, two, Cloud.entry("晴空物语.srt", kind: .subtitle)])
        _ = await watcher.pollCloud()
        let candidates = watcher.cloudCandidates(for: a.id)
        #expect(candidates.map(\.url) == [two.url, one.url])
        #expect(watcher.cloudCandidates(for: b.id) == candidates)
        #expect(watcher.cloudArrival(for: a.id) == nil)
        let chosen = try #require(candidates.last)
        #expect(!watcher.confirmCloudArrival(chosen.id, for: UUID()))
        #expect(!watcher.confirmCloudArrival(UUID(), for: a.id))
        #expect(watcher.confirmCloudArrival(chosen.id, for: a.id))
        #expect(!watcher.confirmCloudArrival(chosen.id, for: a.id))
        #expect(!watcher.confirmCloudArrival(chosen.id, for: b.id))
        #expect(watcher.cloudCandidates(for: a.id).isEmpty)
        #expect(watcher.cloudCandidates(for: b.id).map(\.url) == [two.url])
        #expect(s.opened.requests.isEmpty)
        #expect(s.library.added.isEmpty)
        #expect(s.listing.plainListCalls == 0)
        watcher.play(try #require(watcher.cloudArrival(for: a.id)))
        guard case .url(let opened)? = s.opened.requests.first?.source else { Issue.record("No video opened"); return }
        #expect(opened == one.url)
        #expect(watcher.cloudArrival(for: a.id) == nil)
        let other = try #require(watcher.cloudCandidates(for: b.id).first)
        watcher.dismiss(other)
        #expect(!watcher.confirmCloudArrival(other.id, for: b.id))
    }

    @Test @MainActor func noRetroactiveClaimAcrossPollOrWatchOrOptOut() async throws {
        let s = try Cloud.Setup(history: false); defer { s.remove() }
        enable(s.store)
        let watcher = s.watcher, id = UUID()
        watcher.setCloudFolder(Cloud.cloudFolder)
        watcher.beginCloudWatch()
        s.listing.set(Cloud.cloudFolder, [])
        _ = await watcher.pollCloud()
        let early = Cloud.entry("时轨之门.mp4"), late = Cloud.entry("雾港的回声.mkv")
        s.listing.set(Cloud.cloudFolder, [early])
        s.listing.duringListing = { watcher.registerPanSouRequests([id]) }
        _ = await watcher.pollCloud()
        s.listing.duringListing = nil
        #expect(watcher.cloudCandidates(for: id).isEmpty)
        s.listing.set(Cloud.cloudFolder, [early, late])
        _ = await watcher.pollCloud()
        #expect(watcher.cloudCandidates(for: id).map(\.url) == [late.url])
        let arrival = try #require(watcher.cloudCandidates(for: id).first)
        s.store.value.setVodOptIn(.panSou, to: false)
        #expect(watcher.cloudCandidates(for: id).isEmpty)
        #expect(!watcher.confirmCloudArrival(arrival.id, for: id))
        _ = await watcher.pollCloud()
        enable(s.store)
        #expect(watcher.cloudCandidates(for: id).isEmpty)
        let newID = UUID()
        watcher.registerPanSouRequests([newID])
        s.listing.set(Cloud.cloudFolder, [early, late, Cloud.entry("晴空物语.mp4")])
        _ = await watcher.pollCloud()
        let current = try #require(watcher.cloudCandidates(for: newID).first)
        #expect(watcher.confirmCloudArrival(current.id, for: newID))
        watcher.setReminds(false)
        #expect(watcher.cloudArrival(for: newID) == nil)
        watcher.setReminds(true)
        watcher.beginCloudWatch()
        #expect(watcher.cloudArrival(for: newID) == nil)
    }

    @Test @MainActor func rejectingCandidatesInPanSouTabPersistsToPanSouHandoffs() throws {
        let log = PanSouHandoffLog()
        let requestID = UUID()
        let arrivalID = UUID()
        log.record(.init(id: requestID, title: "雾港的回声", hasExtractionCode: false, submittedAt: Date(), phase: .handedOff)) // l10n-ignore
        var record: VodPanSouHandoffRecord? = VodPanSouHandoffRecord(requestID: requestID)
        VodPanSouOperations.rejectCandidates([arrivalID], record: &record, in: log)
        #expect(record?.ignored == [arrivalID])
        #expect(log.entry(requestID)?.rejectedArrivals == [arrivalID], "rejecting in PanSou tab must persist to PanSouHandoffLog so Home does not re-prompt")
    }
}
