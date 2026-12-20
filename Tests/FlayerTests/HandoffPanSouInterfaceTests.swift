import AppKit
import Foundation
import SwiftUI
import Testing
@testable import Flayer

/// Feed the presenter real queued requests, with an injected system and an in-memory listing only. No window or live client.
@MainActor @Suite("Home cloud share interface", .serialized)
struct HandoffPanSouInterfaceTests {
    private typealias Fixture = HandoffCoordinatorTests.Fixture
    private typealias Cloud = HandoffArrivalWatcherTests

    private func enable(_ store: FlayerPreferencesStore) {
        store.value.vodEnabled = true
        store.value.setVodOptIn(.panSou, to: true)
        store.value.handoffRemindsWhenDownloaded = true
    }

    private func context(_ f: Fixture, applyPreferenceEffects: Bool = true) -> (FlayerSession, HandoffSheetPresenter) {
        enable(f.store)
        let library = MediaLibrary(databaseURL: f.folder.appendingPathComponent("library.sqlite"), drives: RemoteDriveRegistry())
        let owner = PlaybackCoordinator(configuration: .init(softwareRendering: true, audioEnabled: false, persistHistory: false),
                                        playlist: PlaylistStore(fileURL: f.folder.appendingPathComponent("playlist.json")), library: library)
        let session = FlayerSession(controller: owner)
        if applyPreferenceEffects {
            f.store.attach(to: session)
        } else {
            // Read the isolated settings without attaching the app-wide preference-change effects. Turning the
            // VOD master back on through those effects intentionally starts the VOD store, not through this view.
            session.attachedPreferences = f.store
        }
        session.handoff = f.coordinator
        return (session, HandoffSheetPresenter(coordinator: f.coordinator, ui: session.ui, window: { nil },
                                               panSouLog: { session.panSouHandoffs }, watchInfo: { ("Fixture", true) },
                                               allowsPanSou: { f.store.value.allowsVod(.panSou) }))
    }

    private func result(_ id: String = "fixture01") throws -> VodPanSouResult {
        let share = try #require(VodPanSouShare("https://\(HandoffRecogniser.shareHost)/s/\(id)", extractionCode: "ab12"))
        return VodPanSouResult(share: share, title: "星环战记 第一季 4K", source: nil, sourceDate: nil, sizeBytes: nil,  // l10n-ignore
                               sizeText: nil, session: UUID())
    }

    private func noSaveClaim(_ text: String) {
        #expect(!text.contains("转存") && !text.contains("已保存"), "\(text)")  // l10n-ignore
    }

    @Test(arguments: [false, true])
    func theIdentificationCardIsNotAnOrdinaryShare(hasCode: Bool) {
        FlayerL10n.$override.withValue(.zhHans) {
            let item = FlayerRenderSurfaces.shellHomeShare(hasCode: hasCode)
            let info = PanSouSheetInfo(title: "星环战记", hasExtractionCode: hasCode, watch: .noFolder)  // l10n-ignore
            let sheet = HandoffConfirmSheet(items: [item], candidates: [], preselected: nil, panSou: info, finish: { _ in })
            let regular = HandoffConfirmSheet(items: [item], candidates: [], preselected: nil, finish: { _ in })
            #expect(HandoffConfirmSheet.title(for: .shareLink, panSou: info) == "交给夸克保存")  // l10n-ignore
            #expect(!sheet.showsRememberToggle && regular.showsRememberToggle)
            let lines = HandoffPanSouRules.cardLines(info)
            #expect(lines == [info.title, hasCode ? "夸克网盘分享 · 有提取码" : "夸克网盘分享 · 没有提取码"])  // l10n-ignore
            guard case .shareLink(let share) = item else { Issue.record("Expected a fixture share"); return }
            let display = (lines + [HandoffPanSouRules.cardLabel(title: info.title), HandoffPanSouRules.cannotSaveNote]).joined()
            #expect(!display.contains(share.link) && !display.contains(share.shareID))
            if let code = share.extractionCode { #expect(!display.contains(code)) }
            noSaveClaim(display)
        }
    }

    @Test func theCopyNoteMentionsACodeOnlyWhenOneWillBeCopied() {
        FlayerL10n.$override.withValue(.zhHans) {
            let target = HandoffTarget(bundleIdentifier: "example.invalid.cloud", displayName: "Fixture",
                                       applicationURL: URL(fileURLWithPath: "/Fixture/Applications/Fixture.app"),
                                       kind: .cloudDrive, method: .copyAndOpen)
            let plain = FlayerRenderSurfaces.shellHomeShare(hasCode: false)
            let coded = FlayerRenderSurfaces.shellHomeShare(hasCode: true)
            let linkOnly = "点下面的按钮后，链接会复制好并打开 Fixture。在 Fixture 里打开链接，点“保存到网盘”。"  // l10n-ignore
            let linkAndCode = "点下面的按钮后，链接和提取码会复制好并打开 Fixture。在 Fixture 里打开链接，点“保存到网盘”。"  // l10n-ignore
            for (items, expected) in [([plain], linkOnly), ([coded], linkAndCode), ([plain, coded], linkAndCode)] {
                let sheet = HandoffConfirmSheet(items: items, candidates: [target], preselected: target, finish: { _ in })
                #expect(sheet.note(for: target) == expected)
                let info = PanSouSheetInfo(title: "星环战记", hasExtractionCode: expected == linkAndCode, watch: .noFolder)  // l10n-ignore
                let panSou = HandoffConfirmSheet(items: items, candidates: [target], preselected: target, panSou: info, finish: { _ in })
                #expect(panSou.note(for: target) == expected)
            }
        }
    }

    @Test(arguments: [true, false])
    func theHostedRememberChoiceUsesTheRequestEvenWithAnAbsentOrMisleadingLog(hasLog: Bool) async throws {
        let f = try Fixture(); defer { f.remove() }
        let (session, presenter) = context(f)
        let result = try result()
        let request = try f.coordinator.submitPanSou(result.share)
        if hasLog {
            session.panSouHandoffs.record(.init(id: request.id, title: result.title, hasExtractionCode: true,
                                                submittedAt: Date(), phase: .awaitingConfirmation))
        }
        #expect(request.isPanSou)
        #expect((session.panSouHandoffs.entry(request.id) != nil) == hasLog)
        let info = try #require(presenter.panSouInfo(for: request))
        #expect(info.title == (hasLog ? result.title : FL("网盘资源")))
        #expect(info.hasExtractionCode && !info.title.contains(result.share.url.absoluteString))
        #expect(f.system.actions.isEmpty)
        let sheet = HandoffConfirmSheet(items: [request.item], candidates: request.candidates, preselected: request.preselected,
                                         origin: request.origin, panSou: info, finish: { _ in })
        let target = try #require(request.preselected)
        await presenter.answer(.confirm(target: target, remember: true), request: request, shown: [request.id], unhandled: false)
        #expect(!f.store.value.handoffSkipConfirmation)
        #expect(f.coordinator.outcome(for: request.id) != nil)

        // An ordinary share from outside Flayer has no PanSou card, and also never offers or saves "without asking".
        f.coordinator.submit([f.share()], origin: .external)
        let ordinary = try #require(f.coordinator.pending)
        #expect(!ordinary.isPanSou && ordinary.item.kind == request.item.kind && ordinary.origin == .external)
        session.panSouHandoffs.record(.init(id: ordinary.id, title: result.title, hasExtractionCode: true,
                                            submittedAt: Date(), phase: .awaitingConfirmation))
        let ordinaryInfo = presenter.panSouInfo(for: ordinary)
        #expect(ordinaryInfo == nil)
        let ordinarySheet = HandoffConfirmSheet(items: [ordinary.item], candidates: ordinary.candidates, preselected: ordinary.preselected,
                                                 origin: ordinary.origin, panSou: ordinaryInfo, finish: { _ in })
        func choiceHeight(_ sheet: HandoffConfirmSheet) -> CGFloat {
            let control = sheet.rememberChoiceControl(isOn: .constant(false)).fixedSize().flayerTextScaleRoot().flayerHostedRoot()
            let hosted = NSHostingView(rootView: control)
            hosted.layoutSubtreeIfNeeded()
            return hosted.fittingSize.height
        }
        #expect(!sheet.showsRememberToggle && !ordinarySheet.showsRememberToggle)
        #expect(choiceHeight(ordinarySheet) == choiceHeight(sheet), "an external request has no remember checkbox and matches the PanSou choice height")
        await presenter.answer(.confirm(target: target, remember: true), request: ordinary, shown: [ordinary.id], unhandled: false)
        #expect(!f.store.value.handoffSkipConfirmation, "an external request must never persist skip confirmation")

        // An in-app ordinary share shows the remember checkbox and is taller, including in HandoffSheetPresenter.openingHeight.
        f.coordinator.submit([f.share()], origin: .inApp)
        let inApp = try #require(f.coordinator.pending)
        #expect(!inApp.isPanSou && inApp.origin == .inApp)
        let inAppSheet = HandoffConfirmSheet(items: [inApp.item], candidates: inApp.candidates, preselected: inApp.preselected,
                                             origin: inApp.origin, panSou: presenter.panSouInfo(for: inApp), finish: { _ in })
        #expect(inAppSheet.showsRememberToggle)
        #expect(choiceHeight(inAppSheet) > choiceHeight(sheet), "the in-app ordinary share shows the remember checkbox and is taller")
        let services = HandoffSheetServices(icon: { _ in .symbol("arrow.up.forward.app") }, fileSize: { _ in nil })
        let externalHeight = HandoffSheetPresenter.openingHeight(items: [ordinary.item], candidates: ordinary.candidates,
                                                                 preselected: ordinary.preselected, services: services,
                                                                 designed: HandoffSheetPresenter.confirmHeight, origin: .external)
        let inAppHeight = HandoffSheetPresenter.openingHeight(items: [inApp.item], candidates: inApp.candidates,
                                                              preselected: inApp.preselected, services: services,
                                                              designed: HandoffSheetPresenter.confirmHeight, origin: .inApp)
        #expect(inAppHeight > externalHeight,
                "HandoffSheetPresenter.openingHeight for in-app (\(inAppHeight)) must exceed external (\(externalHeight))")

        // A batch of external requests also suppresses the remember checkbox and uses the shorter external opening height.
        f.coordinator.cancelBatch()
        f.coordinator.submit([f.share(), f.share()], origin: .external)
        let externalBatch = f.coordinator.pendingBatch
        #expect(externalBatch.count == 2)
        #expect(HandoffSheetPresenter.sheetOrigin(for: externalBatch) == .external)
        let externalBatchSheet = HandoffConfirmSheet(items: externalBatch.map(\.item), candidates: externalBatch[0].candidates,
                                                     preselected: externalBatch[0].preselected, services: services,
                                                     origin: HandoffSheetPresenter.sheetOrigin(for: externalBatch), finish: { _ in })
        #expect(!externalBatchSheet.showsRememberToggle)
        let externalBatchHeight = HandoffSheetPresenter.openingHeight(items: externalBatch.map(\.item), candidates: externalBatch[0].candidates,
                                                                      preselected: externalBatch[0].preselected, services: services,
                                                                      designed: HandoffSheetPresenter.confirmHeight,
                                                                      origin: HandoffSheetPresenter.sheetOrigin(for: externalBatch))
        let inAppBatchHeight = HandoffSheetPresenter.openingHeight(items: externalBatch.map(\.item), candidates: externalBatch[0].candidates,
                                                                   preselected: externalBatch[0].preselected, services: services,
                                                                   designed: HandoffSheetPresenter.confirmHeight, origin: .inApp)
        #expect(inAppBatchHeight > externalBatchHeight,
                "batch openingHeight for in-app (\(inAppBatchHeight)) must exceed external batch (\(externalBatchHeight))")
        #expect(!session.hasVodLoaded && !session.hasCinemaLoaded && session.offlineIfLoaded == nil)
    }

    @Test func allWatchStatesAreDistinctAndOnlyAChosenFolderHasAName() {
        FlayerL10n.$override.withValue(.zhHans) {
            let active = HandoffPanSouRules.watchState(cloudFolderName: "Fixture", reminds: true)
            let off = HandoffPanSouRules.watchState(cloudFolderName: "Fixture", reminds: false)
            let missing = HandoffPanSouRules.watchState(cloudFolderName: nil, reminds: true)
            #expect(active == .willNotice(folderName: "Fixture"))
            #expect(off == .remindersOff(folderName: "Fixture"))
            #expect(missing == .noFolder)
            #expect(HandoffPanSouRules.watchState(cloudFolderName: "", reminds: false) == .noFolder)
            #expect(HandoffPanSouRules.folderValue(active) == "Fixture")
            #expect(HandoffPanSouRules.folderValue(off) == "Fixture")
            #expect(HandoffPanSouRules.folderValue(missing) == "未选择")  // l10n-ignore
            let notes = [active, off, missing].map { HandoffPanSouRules.watchNote($0) }
            #expect(Set(notes).count == 3)
            notes.forEach { noSaveClaim($0) }
        }
    }

    enum Gate: CaseIterable { case master, share, reminders }

    @Test(arguments: Gate.allCases)
    func theEntryIsAbsentWheneverAnyRequiredSwitchIsOff(gate: Gate) throws {
        let f = try Fixture(); defer { f.remove() }
        let (s, _) = context(f, applyPreferenceEffects: false)
        FlayerRenderSurfaces.seedShellHomeCandidates(s, count: 1)
        let live = HandoffCloudCandidateLive(session: s)
        let prompt = try #require(live.partition.prompt)
        #expect(live.partition.candidateIDs == Set(prompt.candidates.map(\.id)))
        switch gate {
        case .master: f.store.value.vodEnabled = false
        case .share: f.store.value.setVodOptIn(.panSou, to: false)
        case .reminders: f.store.value.handoffRemindsWhenDownloaded = false
        }
        #expect(live.partition == HandoffCandidateRules.Partition())
        #expect(!HandoffCandidateRules.enabled(f.store.value))
        #expect(!s.hasVodLoaded && !s.hasCinemaLoaded && s.offlineIfLoaded == nil)
        if gate != .reminders {
            let share = try result()
            #expect(throws: VodPanSouError.disabled) { _ = try s.handOffPanSou(share) }
            #expect(f.coordinator.waitingCount == 0 && s.panSouHandoffs.entries.isEmpty)
        }
        enable(f.store)
        #expect(live.partition.prompt == prompt)
        #expect(!s.hasVodLoaded && !s.hasCinemaLoaded && s.offlineIfLoaded == nil)
        #expect(f.system.actions.isEmpty)
    }

    @Test func rememberedSkipStillAsksAndLateAnswersCannotActOnTheNextRequest() async throws {
        let f = try Fixture(); defer { f.remove() }
        let (s, presenter) = context(f)
        f.store.value.handoffSkipConfirmation = true
        let first = try s.handOffPanSou(try result("fixtureA"))
        let second = try s.handOffPanSou(try result("fixtureB"))
        await f.coordinator.waitUntilIdle()
        let shown = try #require(f.coordinator.pending)
        #expect(shown.id == first && f.system.actions.isEmpty)
        #expect(f.coordinator.outcome(for: first) == nil)
        presenter.notePanSouResult(of: first)
        #expect(s.panSouHandoffs.entry(first)?.phase == .awaitingConfirmation)
        let info = try #require(presenter.panSouInfo(for: shown))
        #expect(info.watch == .willNotice(folderName: "Fixture"))
        #expect(info.hasExtractionCode)
        let target = try #require(shown.preselected)
        await presenter.answer(nil, request: shown, shown: [first], unhandled: false)
        #expect(f.coordinator.outcome(for: first) == nil)
        #expect(s.panSouHandoffs.entry(first)?.phase == .cancelled)
        await presenter.answer(.confirm(target: target, remember: true), request: shown, shown: [first], unhandled: false)
        await presenter.answer(nil, request: shown, shown: [first], unhandled: false)
        #expect(f.system.actions.isEmpty)
        #expect(f.coordinator.pending?.id == second)
        #expect(s.panSouHandoffs.entry(second)?.phase == .awaitingConfirmation)
        #expect(s.panSouHandoffs.entry(first)?.phase == .cancelled)
    }

    @Test func noClientAndAChangedNoClientBatchDoNotClaimSuccess() async throws {
        let f = try Fixture(cloudInstalled: false); defer { f.remove() }
        f.switches.helperInstalled = false
        let (s, presenter) = context(f)
        let id = try s.handOffPanSou(try result("fixtureA"))
        let shown = try #require(f.coordinator.unhandled.first)
        guard case .noApplicationFound? = f.coordinator.outcome(for: id) else { Issue.record("Missing no-client outcome"); return }
        #expect(s.panSouHandoffs.entry(id)?.phase == .noClient)
        let other = try s.handOffPanSou(try result("fixtureB"))
        await presenter.answer(.fallback, request: shown, shown: [id], unhandled: true)
        #expect(f.system.actions.isEmpty)
        #expect(f.coordinator.unhandled.map(\.id) == [id, other])
        await presenter.answer(.fallback, request: shown, shown: [id, other], unhandled: true)
        #expect(f.system.actions.count == 1 && f.coordinator.unhandled.isEmpty)
        #expect(s.panSouHandoffs.entry(id)?.phase == .noClient)
        #expect(s.panSouHandoffs.entry(other)?.phase == .noClient)
    }

    @Test(arguments: [true, false])
    func rejectedLaunchAndOptOutWhilePresentedAreDifferent(disable: Bool) async throws {
        struct Refused: Error {}
        let f = try Fixture(); defer { f.remove() }
        let (s, presenter) = context(f)
        let id = try s.handOffPanSou(try result())
        let request = try #require(f.coordinator.pending)
        let target = try #require(request.preselected)
        if disable { f.store.value.vodEnabled = false } else { f.system.failure = Refused() }
        await presenter.answer(.confirm(target: target, remember: true), request: request, shown: [id], unhandled: false)
        #expect(!f.store.value.handoffSkipConfirmation)
        if disable {
            #expect(f.system.actions.isEmpty && f.coordinator.outcome(for: id) == nil)
            #expect(s.panSouHandoffs.entry(id)?.phase == .cancelled)
        } else {
            guard case .failed(let error)? = f.coordinator.outcome(for: id) else { Issue.record("Expected failure"); return }
            #expect(s.panSouHandoffs.entry(id)?.phase == .failed(error.message))
        }
    }

    @MainActor private final class SnapshotOrder {
        var beforeOpen: Bool?
    }

    @MainActor private final class ListingBarrier {
        private var waiting: CheckedContinuation<Void, Never>?
        private var released = false
        private(set) var entered = false

        func hold() async {
            guard !released else { return }
            entered = true
            await withCheckedContinuation { waiting = $0 }
        }

        func release() {
            released = true
            waiting?.resume()
            waiting = nil
        }
    }

    @Test func aStalledSnapshotCannotDelayTheClientUntilTheDriveResponds() async throws {
        let f = try Fixture(); defer { f.remove() }
        let cloud = try Cloud.Setup(history: false); defer { cloud.remove() }
        let (s, _) = context(f, applyPreferenceEffects: false)
        enable(cloud.store)
        s.handoffArrivals = cloud.watcher
        s.handoff = s.makeHandoffCoordinator(f.coordinator)
        cloud.watcher.setCloudFolder(Cloud.cloudFolder)
        let barrier = ListingBarrier()
        cloud.listing.holdListing = { await barrier.hold() }
        let id = try s.handOffPanSou(try result())
        let target = try #require(s.handoff.pending?.preselected)
        let confirmation = Task { await f.coordinator.confirm(target: target, rememberChoice: false) }
        let deadline = ContinuousClock.now.advanced(by: .seconds(2))
        while f.system.actions.isEmpty && ContinuousClock.now < deadline { await Task.yield() }
        let opened = f.system.actions.count == 2
        barrier.release()
        _ = await confirmation.value
        #expect(barrier.entered && opened)
        #expect(cloud.watcher.isWatchingCloud)
        let saved = Cloud.entry("星环战记.mkv")
        let later = NetworkShareEntry(url: saved.url, name: saved.name, kind: .media, size: saved.size,
                                      modified: cloud.clock.date.addingTimeInterval(1))
        cloud.listing.set(Cloud.cloudFolder, [later, Cloud.entry("雾港的回声.mkv")])
        _ = await cloud.watcher.pollCloud()
        #expect(cloud.watcher.cloudCandidates(for: id).map(\.url) == [saved.url])
        #expect(cloud.listing.plainListCalls == 0 && cloud.opened.requests.isEmpty)
    }

    @Test(arguments: [true, false])
    func aDeclinedOpenOrAnOptOutDuringTheSnapshotCannotArmTheWatch(revoke: Bool) async throws {
        struct Refused: Error {}
        let f = try Fixture(); defer { f.remove() }
        let cloud = try Cloud.Setup(history: false); defer { cloud.remove() }
        let (s, _) = context(f, applyPreferenceEffects: false)
        enable(cloud.store)
        s.handoffArrivals = cloud.watcher
        s.handoff = s.makeHandoffCoordinator(f.coordinator)
        cloud.watcher.setCloudFolder(Cloud.cloudFolder)
        cloud.listing.set(Cloud.cloudFolder, [])
        let id = try s.handOffPanSou(try result())
        let target = try #require(s.handoff.pending?.preselected)
        let settings = f.store
        if revoke { cloud.listing.duringListing = { settings.value.vodEnabled = false } }
        else { f.system.failure = Refused() }
        let outcome = await s.handoff.confirm(target: target, rememberChoice: false)
        if revoke {
            #expect(outcome == nil && f.system.actions.isEmpty)
        } else if case .failed? = outcome {
            #expect(f.coordinator.outcome(for: id) == outcome)
        } else {
            Issue.record("Expected the fake client to refuse the hand-off")
        }
        #expect(!cloud.watcher.isWatchingCloud)
        #expect(cloud.watcher.cloudCandidates(for: id).isEmpty)
        #expect(cloud.listing.plainListCalls == 0 && cloud.opened.requests.isEmpty)
    }

    @Test func theSessionSnapshotsBeforeTheExternalOpenAndFindsAnImmediateSave() async throws {
        let f = try Fixture(); defer { f.remove() }
        let cloud = try Cloud.Setup(history: false); defer { cloud.remove() }
        let (s, _) = context(f, applyPreferenceEffects: false)
        enable(cloud.store)
        s.handoffArrivals = cloud.watcher
        s.handoff = s.makeHandoffCoordinator(f.coordinator)
        cloud.watcher.setCloudFolder(Cloud.cloudFolder)
        let old = Cloud.entry("星环战记.mp4"), saved = Cloud.entry("晴空物语.mkv")
        cloud.listing.set(Cloud.cloudFolder, [old])
        let order = SnapshotOrder(), system = f.system
        cloud.listing.duringListing = {
            if order.beforeOpen == nil { order.beforeOpen = system.actions.isEmpty }
        }
        let id = try s.handOffPanSou(try result())
        let target = try #require(s.handoff.pending?.preselected)
        await s.handoff.confirm(target: target, rememberChoice: false)
        #expect(order.beforeOpen == true)
        #expect(system.actions.count == 2)
        #expect(cloud.watcher.isWatchingCloud)
        cloud.listing.set(Cloud.cloudFolder, [old, saved])
        _ = await cloud.watcher.pollCloud()
        #expect(cloud.watcher.cloudCandidates(for: id).map(\.url) == [saved.url])
        #expect(HandoffCloudCandidateLive(session: s).partition.prompt?.requestID == id)
        #expect(cloud.listing.plainListCalls == 0 && cloud.opened.requests.isEmpty)
    }

    @Test func stoppingOneTabRequestRemovesItsHomePromptButKeepsOtherRequestsAndWatching() async throws {
        let f = try Fixture(); defer { f.remove() }
        let cloud = try Cloud.Setup(history: false); defer { cloud.remove() }
        let (s, _) = context(f, applyPreferenceEffects: false)
        enable(cloud.store)
        let watcher = cloud.watcher
        s.handoffArrivals = watcher
        s.handoff = s.makeHandoffCoordinator(f.coordinator)
        watcher.setCloudFolder(Cloud.cloudFolder)
        cloud.listing.set(Cloud.cloudFolder, [])
        #expect(watcher.beginCloudWatch())
        _ = await watcher.pollCloud()
        let kept = try s.handOffPanSou(try result("fixtureA"))
        let stopped = try s.handOffPanSou(try result("fixtureB"))
        let target = try #require(s.handoff.pending?.preselected)
        await s.handoff.confirmBatch(target: target, rememberChoice: false)
        var record: VodPanSouHandoffRecord? = .init(requestID: stopped)
        let live = HandoffCloudCandidateLive(session: s)
        let saved = Cloud.entry("时轨之门.mp4"), later = Cloud.entry("晴空物语.mkv")
        cloud.listing.set(Cloud.cloudFolder, [saved])
        _ = await watcher.pollCloud()
        let stale = try #require(live.partition.prompt)
        #expect(stale.requestID == stopped)
        VodPanSouOperations.stopWaiting(record: &record, session: s)
        #expect(record == nil)
        cloud.listing.set(Cloud.cloudFolder, [saved, later])
        _ = await watcher.pollCloud()
        #expect(watcher.isWatchingCloud)
        #expect(watcher.cloudCandidates(for: stopped).isEmpty)
        #expect(watcher.cloudCandidates(for: kept).map(\.url) == [later.url, saved.url])
        #expect(live.partition.prompt?.requestID == kept)
        let choice = try #require(stale.candidates.first)
        #expect(!HandoffCandidateRules.play(choice.id, for: stale, log: s.panSouHandoffs, watcher: watcher))
        #expect(cloud.opened.requests.isEmpty && cloud.listing.plainListCalls == 0)
        var remaining: VodPanSouHandoffRecord? = .init(requestID: kept)
        VodPanSouOperations.stopWaiting(record: &remaining, session: s)
        #expect(s.panSouHandoffs.entry(stopped)?.phase == .cancelled)
        #expect(s.panSouHandoffs.entry(kept)?.phase == .cancelled)
        #expect(live.partition.prompt == nil && watcher.isWatchingCloud)
        #expect(watcher.arrivals.map(\.url) == [later.url, saved.url])
    }

    @Test func aConfirmationRegistersWithTheWatcherButPlaysNothingUntilOneExactCandidateIsChosen() async throws {
        let f = try Fixture(); defer { f.remove() }
        let cloud = try Cloud.Setup(history: false); defer { cloud.remove() }
        let (s, presenter) = context(f)
        let watcher = cloud.watcher
        enable(cloud.store)
        s.handoffArrivals = watcher
        watcher.setCloudFolder(Cloud.cloudFolder)
        f.coordinator.didHandOff = { _, _ in _ = watcher.beginCloudWatch() }
        f.coordinator.didHandOffPanSou = { watcher.registerPanSouRequests($0) }
        let id = try s.handOffPanSou(try result())
        let request = try #require(f.coordinator.pending)
        let target = try #require(request.preselected)
        await presenter.answer(.confirm(target: target, remember: true), request: request, shown: [id], unhandled: false)
        guard case .handedOff? = f.coordinator.outcome(for: id) else { Issue.record("No successful local hand-off"); return }
        #expect(s.panSouHandoffs.entry(id)?.phase == .handedOff)
        #expect(!f.store.value.handoffSkipConfirmation)
        #expect(f.system.actions.count == 2)
        #expect(watcher.isWatchingCloud)
        let live = HandoffCloudCandidateLive(session: s)
        let old = Cloud.entry("时轨之门.mp4")  // l10n-ignore
        cloud.listing.set(Cloud.cloudFolder, [old])
        _ = await watcher.pollCloud()
        #expect(live.partition.prompt == nil)
        let first = Cloud.entry("星环战记.mkv"), second = Cloud.entry("晴空物语.mp4")  // l10n-ignore
        cloud.listing.set(Cloud.cloudFolder, [old, first, second])
        _ = await watcher.pollCloud()
        let data = try #require(live.partition.prompt)
        #expect(data.requestID == id)
        #expect(data.candidates.map(\.url) == [second.url, first.url])
        #expect(watcher.cloudArrival(for: id) == nil)
        #expect(cloud.opened.requests.isEmpty && cloud.library.added.isEmpty)
        #expect(cloud.listing.plainListCalls == 0)
        let choice = try #require(data.candidates.last)
        #expect(!HandoffCandidateRules.play(UUID(), for: data, log: s.panSouHandoffs, watcher: watcher))
        #expect(cloud.opened.requests.isEmpty)
        #expect(HandoffCandidateRules.play(choice.id, for: data, log: s.panSouHandoffs, watcher: watcher))
        guard case .url(let url)? = cloud.opened.requests.first?.source else { Issue.record("No video opened"); return }
        #expect(url == first.url)
        #expect(watcher.arrivals.map(\.url) == [second.url])
        #expect(!HandoffCandidateRules.play(choice.id, for: data, log: s.panSouHandoffs, watcher: watcher))
        #expect(cloud.opened.requests.count == 1)
        #expect(live.partition.prompt == nil)
        FlayerL10n.$override.withValue(.zhHans) {
            #expect(HandoffCandidateRules.staleText == "这个视频已不在候选里，请重新选择。")  // l10n-ignore
        }
    }

    @Test func theNewestUnansweredPromptWinsButEveryCandidatesIDIsProtected() throws {
        let list = FlayerRenderSurfaces.shellHomeCloudPrompt(count: 3).candidates
        try #require(list.count == 3)
        let log = PanSouHandoffLog()
        let a = UUID(), b = UUID(), pending = UUID()
        func record(_ id: UUID, phase: PanSouHandoffLog.Phase) {
            log.record(.init(id: id, title: "星环战记", hasExtractionCode: true, submittedAt: Date(), phase: phase))  // l10n-ignore
        }
        record(a, phase: .handedOff)
        record(b, phase: .handedOff)
        record(pending, phase: .awaitingConfirmation)
        func candidates(_ id: UUID) -> [HandoffArrival] { id == a ? [list[0], list[1]] : [list[1], list[2]] }
        func read() -> HandoffCandidateRules.Partition {
            HandoffCandidateRules.partition(entries: log.entries, candidates: candidates)
        }
        #expect(HandoffCandidateRules.prompt(entries: log.entries, candidates: candidates)?.requestID == b)
        #expect(read().candidateIDs == Set(list.map(\.id)))
        #expect(HandoffCandidateRules.plainArrivals(list, excluding: read().candidateIDs).isEmpty)
        log.reject([list[1].id, list[2].id], for: b)
        #expect(read().prompt?.requestID == a)
        #expect(HandoffCandidateRules.plainArrivals(list, excluding: read().candidateIDs) == [list[2]])
        log.reject([list[0].id], for: a)
        #expect(read().prompt?.candidates == [list[1]])
        log.reject([list[1].id], for: a)
        #expect(read().prompt == nil)
        #expect(HandoffCandidateRules.plainArrivals(list, excluding: read().candidateIDs) == list)
        #expect(log.entry(pending)?.phase == .awaitingConfirmation)
    }

    @Test func theOrdinaryPlayAllCannotTakeACandidateOrAStaleArrival() throws {
        let cloud = try Cloud.Setup(history: false); defer { cloud.remove() }
        let items = FlayerRenderSurfaces.shellHomeCloudPrompt(count: 3).candidates
        try #require(items.count == 3)
        cloud.watcher.seedForSnapshot(items)
        let visible = HandoffCandidateRules.plainArrivals(items, excluding: [items[0].id])
        cloud.watcher.playAll(visible)
        #expect(cloud.watcher.arrivals == [items[0]])
        try #require(cloud.opened.requests.count == 1)
        guard case .files(let urls) = cloud.opened.requests[0].source else { Issue.record("Expected local fixture file URLs"); return }
        #expect(urls == [items[2].url, items[1].url])
        cloud.watcher.playAll(visible)
        #expect(cloud.opened.requests.count == 1 && cloud.watcher.arrivals == [items[0]])
    }

    @Test func aCandidateIsAQuestionAndOnlyKnownSizesHaveSeparators() throws {
        let one = FlayerRenderSurfaces.shellHomeCloudPrompt(count: 1)
        let several = FlayerRenderSurfaces.shellHomeCloudPrompt(count: 3)
        let known = try #require(one.candidates.first)
        let unknown = try #require(several.candidates.last)
        #expect(HandoffCandidateDialog.caption(for: known).hasPrefix(known.folderName + " · "))
        #expect(HandoffCandidateDialog.caption(for: unknown) == unknown.folderName)
        #expect(HandoffCandidateDialog.visibleRows == 6)
        FlayerL10n.$override.withValue(.zhHans) {
            let single = HandoffCandidateRules.text(for: one)
            let many = HandoffCandidateRules.text(for: several)
            #expect(single == "网盘里出现了新视频“星环战记 S01E01.mp4”。它是你交给夸克保存的“星环战记 第一季 4K”吗？")  // l10n-ignore
            #expect(many == "网盘里出现了 3 个新视频，其中可能有你交给夸克保存的“星环战记 第一季 4K”。")  // l10n-ignore
            noSaveClaim(single)
            noSaveClaim(many)
            let long = String(repeating: one.resourceTitle, count: 12)
            let sample = HandoffCandidatePrompt(requestID: UUID(), resourceTitle: long, candidates: [known])
            #expect(HandoffCandidateRules.text(for: sample).contains(HandoffDownloadNotice.shortened(long)))
            #expect(!HandoffCandidateRules.text(for: sample).contains(long))
        }
    }

    @Test func everyNamedSurfaceLaysOutUsingOnlySyntheticData() throws {
        let work = try ArtworkTestSupport.scratchFolder("shell-home-fixtures")
        defer { try? FileManager.default.removeItem(at: work) }
        let root = try FlayerUITestEnvironment.prepareRoot(in: work)
        try FlayerUITestEnvironment.$renderRoot.withValue(root) {
            try FlayerUITestEnvironment.$renderDefaults.withValue(FlayerInMemoryDefaults()) {
                let preferences = FlayerPreferencesStore(fileURL: FlayerPreferencesStore.fileURL)
                try FlayerPreferencesStore.$scopedStore.withValue(preferences) {
                    let fixture = try FlayerRenderFixture(work: work)
                    defer { fixture.library.close(); fixture.homeFixtureStorage?.library.close() }
                    let names = FlayerRenderExpected.shellHome
                    #expect(Set(names).count == 12)
                    #expect(Set(names) == Set(FlayerRenderSurfaces.shellHome.map(\.name)))
                    for name in names {
                        let surface = try #require(FlayerRenderSurfaces.all.first { $0.name == name }, "\(name)")
                        let env = FlayerRenderEnv(fixture: fixture, options: FlayerRenderOptions(), appearance: .light, frame: nil, size: surface.size)
                        let built = try surface.build(env)
                        built.view.frame = NSRect(origin: .zero, size: built.size ?? surface.size)
                        built.view.layoutSubtreeIfNeeded()
                        #expect(built.view.bounds.width > 0 && built.view.bounds.height > 0, "\(name)")
                        let home = try fixture.homeFixture().session
                        if name.hasPrefix("shell-follow-") {
                            let data = try #require(home.snapshotFollowUpdates, "\(name)")
                            let count = name.hasSuffix("-first-launch") ? 2 : (name.hasSuffix("-error") ? 0 : 3)
                            #expect(data.rows.count == count, "\(name)")
                            #expect(data.totalRows == (name.hasSuffix("-more") ? 5 : count), "\(name)")
                            #expect((data.notice != nil) == name.hasSuffix("-error"), "\(name)")
                            #expect(home.snapshotCloudCandidate == nil)
                            home.bindFollowNotificationOpened()
                        } else if name.hasPrefix("shell-cloud-") {
                            let data = try #require(home.snapshotCloudCandidate, "\(name)")
                            #expect(data.candidates.count == (name.hasSuffix("-single") ? 1 : 3))
                            #expect(home.snapshotFollowUpdates == nil)
                            let split = HandoffCloudCandidateLive(session: home).partition
                            #expect(split.prompt == data, "\(name)")
                            let plain = HandoffCandidateRules.plainArrivals(home.handoffArrivals.arrivals, excluding: split.candidateIDs)
                            #expect(plain.count == (name.hasSuffix("-single") ? 1 : 0))
                        }
                        for session in [home, fixture.session] {
                            #expect(!session.hasVodLoaded && !session.hasCinemaLoaded && session.offlineIfLoaded == nil, "\(name)")
                            #expect(!session.handoffArrivals.isWatchingCloud, "\(name)")
                        }
                    }
                }
            }
        }
    }
}
