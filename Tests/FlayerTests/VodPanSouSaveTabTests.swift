import AppKit
import os
import SwiftUI
import Testing
@testable import Flayer

/// How a save shows in the 网盘资源 tab, and that the tab passes what the user does to the saves of the session.
@MainActor @Suite struct VodPanSouSaveTabTests {
    private func row(_ save: VodPanSouSaveStage?, validity: VodPanSouValidity? = .ok, phase: VodPanSouHandoffPhase = .idle, another: Bool = false) -> VodPanSouRowModel {
        var row = VodPanSouRowModel(id: URL(string: "https://pan.quark.cn/s/one")!, title: "晴空物语", detail: "", validity: validity, isChecking: false, phase: phase)
        row.offersSave = true
        row.save = save
        row.isSavingAnother = another
        return row
    }
    private let refused = VodPanSouSaveStage.stopped(.init(message: "没有存", remedies: [.changeFolder, .handOff]))
    private let uncertain = VodPanSouSaveStage.stopped(.init(message: "无法确认", remedies: [], isUncertain: true))
    private let saved = VodPanSouSaveStage.saved(.init(message: "已转存"))

    @Test func aRowOffersOnlyWhatCanBeDoneNow() {
        FlayerL10n.$override.withValue(.zhHans) {
            for (stage, title) in [(nil, "转存…"), (.checking, "正在查看…"), (.asking, VodPanSouRules.waitingTitle), (.saving, "正在转存…"), (refused, "转存…"),
                                   (uncertain, "转存…"), (saved, "转存…")] as [(VodPanSouSaveStage?, String)] {
                #expect(row(stage).saveTitle == title)
            }
            for free in [nil, refused] { #expect(row(free).canSave && row(free).canHandOff && row(free).saveObstacle == nil) }
            for busy in [.checking, .asking, .saving, uncertain, saved] as [VodPanSouSaveStage] { #expect(!row(busy).canSave && !row(busy).canHandOff) }
            for ended in [uncertain, saved] { #expect(row(ended).saveObstacle == "先点“知道了”") }
            // Buttons that would do nothing are not there.
            #expect(row(refused, another: true).remedies == [.handOff] && row(refused, phase: .confirming).remedies.isEmpty)
            #expect(!row(nil, another: true).canSave && row(nil, another: true).canHandOff && row(nil, another: true).saveObstacle == "正在转存另一个分享")
            #expect(!row(nil, phase: .confirming).canSave)
        }
    }

    @Test func theSearchServiceDoesNotDecideWhetherAShareCanBeSaved() {
        let dead = row(refused, validity: .bad)
        #expect(dead.canSave && !dead.canHandOff && dead.remedies == [.changeFolder])
        #expect(row(refused).remedies == [.changeFolder, .handOff] && row(uncertain).remedies.isEmpty && row(nil).remedies.isEmpty)
    }

    /// Without QuarkFS the row is the one it was.
    @Test func aRowStartsWithoutTheSave() {
        let plain = VodPanSouRowModel(id: URL(string: "https://pan.quark.cn/s/one")!, title: "晴空物语", detail: "", validity: .ok, isChecking: false, phase: .idle)
        #expect(!plain.offersSave && !plain.canSave && plain.canHandOff && !VodPanSouTabData(query: "").offersSave)
    }

    // MARK: The tab of a session

    /// A window that can be put away without the user's Dock and applications taking part.
    @MainActor final class PlayerWindow: NSWindow {
        var isPutAway = false
        override var isVisible: Bool { !isPutAway && super.isVisible }
        override var isMiniaturized: Bool { isPutAway }
    }

    @MainActor private final class World {
        let session: FlayerSession, service: PanSaveServiceFake, app = PanPlaybackFake(), operations = VodPanSouOperations()
        let key: VodPanSouScope
        /// The hand-over in here opens no application.
        let handoff: HandoffCoordinatorTests.Fixture
        private(set) var reviews: [VodPanSouSaveReview] = [], otherWindows = 0
        var passcodes: [String] = []
        var decisions: [VodPanSouSaveDecision] = [], onConfirm: () async -> Void = {}
        /// The player window, once a test shows it. The session does not keep it.
        private(set) var player: PlayerWindow?

        init(isInstalled: Bool = true, shareCode: String? = nil) throws {
            handoff = try HandoffCoordinatorTests.Fixture()
            let prefs = handoff.store, folder = handoff.folder
            prefs.value.vodEnabled = true
            try prefs.setVodFeature(.panSou, enabled: true)
            try prefs.setVodPanSouEndpoint("https://search.invalid")
            prefs.value.vodPanSouSaveFolder = .init(try .init(accountID: "account-1", folderID: "f1", folderPath: "/剧集"))
            let library = MediaLibrary(databaseURL: folder.appendingPathComponent("library.sqlite"), drives: RemoteDriveRegistry())
            session = FlayerSession(controller: PlaybackCoordinator(configuration: .init(softwareRendering: true, audioEnabled: false, persistHistory: false),
                                                                    playlist: PlaylistStore(fileURL: folder.appendingPathComponent("list.json")), library: library))
            session.attachedPreferences = prefs
            session.handoff = handoff.coordinator
            service = PanSaveServiceFake(isInstalled: isInstalled)
            session.vodPanSou = VodPanSouConnection(preferences: { prefs }, vault: PanSaveVault(), transport: PanSaveTransport(extractionCode: shareCode), writer: service)
            key = .init(titleKey: "k-sky", revision: prefs.vodPanSouRevision)
            var hooks = VodPanSouSaveHooks.live(session)
            hooks.confirm = { [weak self] in
                guard let self else { return nil }
                reviews.append($0); await onConfirm()
                return decisions.isEmpty ? nil : decisions.removeFirst()
            }
            hooks.askPasscode = { [weak self] _ in
                guard let self else { return nil }
                otherWindows += 1
                return passcodes.isEmpty ? nil : passcodes.removeFirst()
            }
            hooks.chooseFolder = { [weak self] _, _, _ in self?.otherWindows += 1; return .cancelled }
            hooks.playback = app.hooks
            session.slots.set(VodPanSouSaveCenter(hooks: hooks), for: VodPanSouSaveCenter.slot)
            session.vod.openDetail(for: VodTitle(id: "m:sky", titleKey: "k-sky", title: "晴空物语", year: 2024, offers: []), autoProbe: false)
        }
        deinit { try? FileManager.default.removeItem(at: handoff.folder) }

        /// Shows the player window far outside every screen.
        @discardableResult func showPlayer() -> PlayerWindow {
            let window = player ?? PlayerWindow(contentRect: NSRect(x: -20_000, y: -20_000, width: 200, height: 100), styleMask: [.titled, .closable],
                                                backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.orderBack(nil)
            player = window
            session.window = window
            return window
        }
        /// What stands over the player for a moment.
        var osd: String? { session.ui.osd?.text }
        func signOut() { operations.authenticationChanged(.signedOut, session: session, key: key) }
        var data: VodPanSouTabData { operations.model(session: session, key: key, query: "晴空物语") }
        var actions: VodPanSouActions { operations.actions(session: session, key: key, query: "晴空物语") }
        var saves: VodPanSouSaveCenter { session.panSouSaves }
        let first = URL(string: "https://pan.quark.cn/s/one")!, second = URL(string: "https://pan.quark.cn/s/two")!
        func row(_ url: URL) -> VodPanSouRowModel? { data.rows.first { $0.id == url } }

        /// Returns once the page shows what is asked for.
        func until(_ holds: @escaping () -> Bool) async {
            while !holds() {
                await withCheckedContinuation { next in withObservationTracking { _ = holds() } onChange: { next.resume() } }
            }
        }
        func opened() async -> Self {
            actions.open()
            await until { self.data.phase == .results }
            return self
        }
    }

    @Test(.timeLimit(.minutes(1))) func theTabOffersTheSaveWhenQuarkFSIsInstalled() async throws {
        let world = try await World().opened()
        #expect(world.data.offersSave && world.data.rows.count == 2 && world.data.rows.allSatisfy { $0.offersSave && $0.save == nil && $0.canSave })
        #expect(world.service.calls.isEmpty, "looking whether it is there asks QuarkFS nothing")
        let without = try await World(isInstalled: false).opened()
        #expect(!without.data.offersSave && without.data.rows.count == 2 && without.data.rows.allSatisfy { !$0.offersSave && !$0.canSave && $0.canHandOff })
        without.actions.save(without.first)
        #expect(without.saves.work == nil && without.service.calls.isEmpty)
    }

    @Test(.timeLimit(.minutes(1))) func theRowFollowsItsSave() async throws {
        let world = try await World().opened(), sent = PanSaveGate<Bool>()
        world.decisions = [.save]
        world.service.onSave = { request in _ = await sent.wait(); return .panFixture(in: request.destination, []) }
        world.actions.save(world.first)
        #expect(world.row(world.first)?.save == .checking)
        await sent.reached()
        await world.until { world.row(world.first)?.save == .saving }
        #expect(world.reviews.map(\.title) == ["晴空物语 one"])
        #expect(world.row(world.second)?.isSavingAnother == true && world.row(world.first)?.isSavingAnother == false)
        // Neither the other share nor the manual way starts anything now.
        world.actions.save(world.second); world.actions.handOff(world.first)
        #expect(world.saves.stage(of: world.second) == nil && world.session.panSouHandoffs.entries.isEmpty)
        sent.open(true)
        await world.until { world.row(world.first)?.save == .saved(.init(message: VodPanSouSaveText.savedWithoutFiles)) }
        #expect(world.row(world.second)?.canSave == true && world.osd == nil && world.data.saveSpeech.number == 2)
        world.actions.dismissSave(world.first)
        #expect(world.row(world.first)?.save == nil && world.service.saves == 1)
    }

    /// The window opens: nothing but the state of the share changes, and the row must follow.
    @Test(.timeLimit(.minutes(1))) func theRowFollowsTheStateAlone() async throws {
        let world = try await World().opened(), window = PanSaveGate<Bool>()
        world.onConfirm = { _ = await window.wait() }
        world.actions.save(world.first)
        #expect(world.row(world.first)?.save == .checking)
        await world.until { world.row(world.first)?.save == .asking }
        await window.reached()
        window.open(true)
        await world.saves.work?.value
        #expect(world.row(world.first)?.save == nil && world.service.saves == 0)
    }

    /// VoiceOver speaks when the number changes, so it must not change with the page.
    @Test(.timeLimit(.minutes(1))) func whatWasSaidOnceIsNotSaidAgain() async throws {
        let world = try await World().opened()
        world.service.onStatus = { throw QuarkFSSaveError.unavailable(.disabled) }
        world.actions.save(world.first)
        await world.saves.work?.value
        #expect(world.data.saveSpeech.number == 1)
        world.actions.search()
        #expect(world.data.phase != .results && world.data.saveSpeech.number == 1)
        await world.until { world.data.phase == .results }
        world.signOut()
        #expect(world.data.phase == .signedOut && world.data.saveSpeech.number == 1)
        #expect(world.data.offersSave, "QuarkFS is still there")
        let other = VodPanSouScope(titleKey: "k-stars", revision: world.key.revision)
        #expect(world.operations.model(session: world.session, key: other, query: "星环战记").saveSpeech.number == 1)
    }

    @Test(.timeLimit(.minutes(1))) func aSaveWhoseRowIsGoneIsAnnounced() async throws {
        let ends: [(QuarkFSSaveError?, String)] = [(nil, VodPanSouSaveText.savedElsewhere), (.outcomeUnknown, VodPanSouSaveText.uncertain.message),
                                                   (.refused(.linkInvalid), VodPanSouSaveText.stoppedElsewhere)]
        for showsMessages in [true, false] {
            for (error, words) in ends {
                let world = try await World().opened(), sent = PanSaveGate<Bool>()
                // The options are saved on change; put the switch back so no later test in the run starts with the messages off.
                defer { world.session.ui.options.osdMessages = true }
                world.session.ui.options.osdMessages = showsMessages
                world.decisions = [.save]
                world.service.onSave = { _ = await sent.wait(); if let error { throw error }; return .panFixture(in: $0.destination, ["1.mkv"]) }
                world.actions.save(world.first)
                await sent.reached()
                world.signOut()
                #expect(world.data.phase == .signedOut && world.data.rows.isEmpty)
                sent.open(true)
                await world.saves.work?.value
                // What went as it should follows the setting. Anything else must be seen.
                #expect(world.osd == (showsMessages || error != nil ? words : nil), "\(words)")
                #expect(world.app.steps.isEmpty)
            }
        }
    }
    /// The same share in the new results: its row says it.
    @Test(.timeLimit(.minutes(1))) func aSaveWhoseRowIsBackSpeaksThere() async throws {
        let world = try await World().opened(), sent = PanSaveGate<Bool>()
        world.decisions = [.save]
        world.service.onSave = { _ = await sent.wait(); return .panFixture(in: $0.destination, []) }
        world.actions.save(world.first)
        await sent.reached()
        world.actions.search()
        await world.until { world.data.phase == .results }
        #expect(world.row(world.first)?.save == .saving)
        sent.open(true)
        await world.saves.work?.value
        #expect(world.osd == nil && world.row(world.first)?.save == .saved(.init(message: VodPanSouSaveText.savedWithoutFiles)))
    }
    @Test(.timeLimit(.minutes(1))) func aCheckEndsWithTheResults() async throws {
        let world = try await World().opened(), answer = PanSaveGate<Bool>()
        world.service.onStatus = { _ = await answer.wait(); return .panFixture() }
        world.decisions = [.save]
        world.actions.save(world.first)
        await answer.reached()
        world.signOut()
        #expect(world.saves.stage(of: world.first) == nil)
        answer.open(true)
        await world.saves.work?.value
        #expect(world.reviews.isEmpty && world.service.saves == 0 && world.osd == nil)
    }

    // MARK: The player window

    /// Closing the window only hides it: the page stays in it and is told nothing.
    @Test(.timeLimit(.minutes(1))) func aSaveThatEndsWithoutThePlayerWindowPlaysNothing() async throws {
        let world = try await World().opened(), sent = PanSaveGate<Bool>(), player = world.showPlayer()
        defer { player.close() }
        world.decisions = [.save, .save]
        world.app.listings = [[world.app.entry("%E5%89%A7%E9%9B%86/01.mkv")]]
        world.service.onSave = { _ = await sent.wait(); return .panFixture(in: $0.destination, ["01.mkv"]) }
        world.actions.save(world.first)
        await sent.reached()
        // A sheet that ends with its window can make it the key window once more on its way out.
        let last = NotificationCenter.default.addObserver(forName: NSWindow.willCloseNotification, object: player, queue: .main) { note in
            NotificationCenter.default.post(name: NSWindow.didBecomeKeyNotification, object: note.object)
        }
        player.close()
        NotificationCenter.default.removeObserver(last)
        #expect(!player.isVisible && world.row(world.first)?.save == .saving, "what was sent goes on")
        sent.open(true)
        await world.saves.work?.value
        #expect(world.saves.opening == nil && world.app.steps.isEmpty && world.osd == VodPanSouSaveText.savedElsewhere)
        // The window comes back with the same page, which may not hear of it. Its row tells what became of the save, and everything works.
        world.showPlayer()
        guard case .saved(let card)? = world.row(world.first)?.save else { Issue.record("the row lost its save"); return }
        #expect(card.message == "已转存到“夸克网盘/剧集”。" && card.videos.count == 1 && !card.isOpening)
        world.actions.save(world.second)
        await sent.reached(); sent.open(true)
        await world.saves.work?.value
        await world.saves.opening?.task.value
        #expect(world.app.opened != nil, "with the window there a saved video plays as before")
        world.app.steps = []
        world.actions.playSaved(world.first, 0)
        await world.saves.opening?.task.value
        #expect(world.app.opened != nil)
    }

    @Test(.timeLimit(.minutes(1)), arguments: [true, false]) func closingThePlayerWindowEndsTheCheck(hasFolder: Bool) async throws {
        let world = try await World().opened(), answer = PanSaveGate<Bool>(), player = world.showPlayer()
        defer { player.close() }
        if !hasFolder { (world.session.attachedPreferences ?? .shared).value.vodPanSouSaveFolder = nil }
        world.service.onInspect = { _ in _ = await answer.wait(); return .panFixture() }
        world.decisions = [.save]
        world.actions.save(world.first)
        await answer.reached()
        player.close()
        let shown = world.row(world.first)?.save
        answer.open(true)
        await world.saves.work?.value
        // Required: the next save would never begin, and the test would wait for it.
        try #require(shown == nil && world.reviews.isEmpty && world.otherWindows == 0 && world.service.saves == 0 && world.osd == nil)
        world.showPlayer()
        world.actions.save(world.first)
        await answer.reached(); answer.open(true)
        await world.saves.work?.value
        #expect(world.reviews.count + world.otherWindows == 1 && world.service.saves == (hasFolder ? 1 : 0))
    }

    @Test(.timeLimit(.minutes(1))) func closingThePlayerWindowEndsTheSearchForTheVideo() async throws {
        let world = try await World().opened(), pause = PanSaveGate<Bool>(), player = world.showPlayer()
        defer { player.close() }
        world.app.onPause = { _ in _ = await pause.wait() }
        world.decisions = [.save]
        world.actions.save(world.first)
        await pause.reached()
        let task = try #require(world.saves.opening?.task)
        player.close()
        let isOver = world.saves.opening == nil
        world.app.listings = [[world.app.entry("%E5%89%A7%E9%9B%86/01.mkv")]]
        pause.open(true)
        await task.value
        #expect(isOver && world.app.opened == nil)
    }

    /// The user comes back to a window in the Dock and to a hidden Flayer. Nor does it matter what other windows do.
    @Test(.timeLimit(.minutes(1)), arguments: [false, true]) func aWindowThatIsOnlyPutAwayIsNotClosed(wasClosedBefore: Bool) async throws {
        let world = try await World().opened(), sent = PanSaveGate<Bool>(), player = world.showPlayer()
        defer { player.close() }
        world.decisions = [.save]
        world.app.listings = [[world.app.entry("%E5%89%A7%E9%9B%86/01.mkv")]]
        world.service.onSave = { _ = await sent.wait(); return .panFixture(in: $0.destination, ["01.mkv"]) }
        world.actions.save(world.first)
        await sent.reached()
        if wasClosedBefore {
            player.close()
            world.showPlayer()
            NotificationCenter.default.post(name: NSWindow.didBecomeKeyNotification, object: player)
            await withCheckedContinuation { next in DispatchQueue.main.async { next.resume() } }
        }
        player.isPutAway = true
        let other = NSWindow(contentRect: .zero, styleMask: [.titled], backing: .buffered, defer: true)
        other.isReleasedWhenClosed = false
        other.close()
        sent.open(true)
        await world.saves.work?.value
        await world.saves.opening?.task.value
        #expect(world.app.opened != nil && world.osd == nil)
    }

    // MARK: Beside the manual way

    @Test(.timeLimit(.minutes(1))) func onlyASaveThatStartsEndsTheManualWay() async throws {
        let world = try await World().opened(), sent = PanSaveGate<Bool>()
        world.actions.handOff(world.second)
        #expect(world.row(world.second)?.phase == .confirming)
        world.actions.save(world.second)
        #expect(world.saves.work == nil, "its window is still open")
        let request = try #require(world.handoff.coordinator.pending), target = try #require(request.candidates.first)
        _ = await world.handoff.coordinator.confirm(target: target, rememberChoice: false)
        let handedOver = try #require(world.row(world.second)?.phase)
        #expect(handedOver != .idle && handedOver != .confirming)
        world.decisions = [.save]
        var isOther: Bool?
        world.onConfirm = { [weak world] in isOther = world.flatMap { $0.row($0.second)?.isSavingAnother } }
        world.service.onSave = { _ = await sent.wait(); return .panFixture(in: $0.destination, []) }
        world.actions.save(world.first)
        await sent.reached()
        #expect(isOther == true, "the window of the first is open")
        world.actions.save(world.second)
        #expect(world.row(world.second)?.phase == handedOver && world.session.panSouHandoffs.entry(request.id)?.phase == .handedOff)
        sent.open(true)
        await world.saves.work?.value
        world.actions.save(world.second)
        #expect(world.row(world.second)?.phase == .idle && world.session.panSouHandoffs.entry(request.id)?.phase == .cancelled)
        await world.saves.work?.value
    }
    @Test(.timeLimit(.minutes(1))) func theManualWayTakesThePlaceOfARefusal() async throws {
        let world = try await World().opened()
        world.service.onStatus = { throw QuarkFSSaveError.unavailable(.disabled) }
        world.actions.save(world.first)
        await world.saves.work?.value
        world.actions.handOff(world.first)
        #expect(world.saves.stage(of: world.first) == nil && world.row(world.first)?.phase == .confirming)
        world.service.onStatus = { .panFixture() }
        world.service.onSave = { _ in throw QuarkFSSaveError.outcomeUnknown }
        world.decisions = [.save]
        world.actions.save(world.second)
        await world.saves.work?.value
        world.actions.handOff(world.second)
        #expect(world.saves.stage(of: world.second) == .stopped(VodPanSouSaveText.uncertain) && world.row(world.second)?.phase == .idle)
    }

    @Test(.timeLimit(.minutes(1))) func anotherTitleOrTabEndsTheCheckOnly() async throws {
        let world = try await World().opened(), answer = PanSaveGate<Bool>()
        world.service.onStatus = { _ = await answer.wait(); return .panFixture() }
        world.actions.save(world.first)
        await answer.reached()
        world.actions.left()
        #expect(world.row(world.first)?.save == nil)
        answer.open(true)
        await world.saves.work?.value
        #expect(world.reviews.isEmpty && world.service.saves == 0)
        world.actions.appeared()
        world.actions.save(world.first)
        await answer.reached()
        world.actions.cancelSave()
        #expect(world.row(world.first)?.save == nil)
        answer.open(true)
    }

    /// The page of the other title can be there before the old one says that it left.
    @Test(.timeLimit(.minutes(1))) func anotherTitleEndsTheSearchForTheVideo() async throws {
        let world = try await World().opened(), pause = PanSaveGate<Bool>()
        world.app.onPause = { _ in _ = await pause.wait() }
        world.decisions = [.save]
        world.actions.save(world.first)
        await pause.reached()
        let task = world.saves.opening?.task
        #expect(task != nil)
        world.session.vod.openDetail(for: VodTitle(id: "m:stars", titleKey: "k-stars", title: "星环战记", year: 2024, offers: []), autoProbe: false)
        let other = VodPanSouScope(titleKey: "k-stars", revision: world.key.revision)
        world.operations.actions(session: world.session, key: other, query: "星环战记").open()
        #expect(world.saves.opening == nil)
        world.app.listings = [[world.app.entry("%E5%89%A7%E9%9B%86/01.mkv")]]
        pause.open(true)
        await task?.value
        #expect(world.app.opened == nil)
    }

    @Test(.timeLimit(.minutes(1))) func searchingAgainClearsTheNoticeAndEndsACheck() async throws {
        let world = try await World().opened()
        world.service.onStatus = { throw QuarkFSSaveError.unavailable(.disabled) }
        world.actions.save(world.first)
        await world.saves.work?.value
        #expect(world.row(world.first)?.remedies == [.handOff])
        world.actions.searchAgain(world.first)
        #expect(world.saves.stage(of: world.first) == nil && world.data.phase != .results)
        await world.until { world.data.phase == .results }
        let answer = PanSaveGate<Bool>()
        world.service.onStatus = { _ = await answer.wait(); return .panFixture() }
        world.actions.save(world.first)
        await answer.reached()
        world.actions.search()
        #expect(world.saves.stage(of: world.first) == nil)
        answer.open(true)
    }

    // MARK: The player and the drive

    /// The page waits for these answers, so they get the time of a folder the user opens. The look in passing gives up after two seconds.
    @Test(.timeLimit(.minutes(1))) func aSavedVideoComesFromTheDriveOfQuarkFS() async throws {
        let held = DispatchSemaphore(value: 0)
        defer { held.signal() }
        func row(_ path: String, _ size: Int?) -> String {
            let kind = size.map { "<D:resourcetype/><D:getcontentlength>\($0)</D:getcontentlength>" } ?? "<D:resourcetype><D:collection/></D:resourcetype>"
            return "<D:response><D:href>\(path)</D:href><D:propstat><D:prop>\(kind)</D:prop><D:status>HTTP/1.1 200 OK</D:status></D:propstat></D:response>"
        }
        let rows = row("/quark/new/", nil) + row("/quark/new/1.mkv", 1_000) + row("/quark/new/2.mkv", 2_000)
        let server = try LoopbackHTTPServer { request in
            if request.method != "PROPFIND" { _ = held.wait(timeout: .now() + 20); return .notFound }
            return request.path == "/quark/new/" ? .init(status: 207, body: Data(#"<?xml version="1.0"?><D:multistatus xmlns:D="DAV:">\#(rows)</D:multistatus>"#.utf8)) : .notFound
        }
        defer { server.stop() }
        let base = try await server.start().appendingPathComponent("quark", isDirectory: true), folder = base.appendingPathComponent("new", isDirectory: true)
        let world = try World(), drives = RemoteDriveRegistry()
        var isConnected = true
        let hooks = VodPanSouPlaybackHooks.live(world.session, drives: drives, isConnected: { isConnected })
        world.session.controller.drives = drives
        #expect(hooks.base() == nil)
        #expect(await hooks.list(folder) == nil)
        let asked = OSAllocatedUnfairLock(initialState: 0)
        drives.setProviders([WebDAVDriveProvider(id: "quarkfs", displayName: "QuarkFS", baseURL: { base }, prepare: { _ in asked.withLock { $0 += 1 } }, isQuarkFS: true)],
                            for: .quarkFS)
        #expect(hooks.base() == base && !hooks.hasDriveFileOpen())
        let entries = try #require(await hooks.list(folder))
        #expect(entries.map(\.name) == ["1.mkv", "2.mkv"] && entries.map(\.size) == [1_000, 2_000] && asked.withLock { $0 } == 1)
        #expect(await hooks.list(base.appendingPathComponent("gone", isDirectory: true)) == nil)
        // A listing prepares the drive, and that would start QuarkFS.
        isConnected = false
        #expect(await hooks.list(folder) == nil && asked.withLock { $0 } == 2)

        hooks.open(entries, 1)
        let queue = world.session.controller.playlist
        #expect(queue.items.map(\.url) == entries.map(\.url) && queue.currentIndex == 1 && queue.items.allSatisfy { $0.driveID == "quarkfs" })
        while !hooks.hasDriveFileOpen() { await Task.yield() }
        let isStill = hooks.openingMark()
        #expect(isStill())
        hooks.close()
        #expect(!hooks.hasDriveFileOpen() && !isStill())
    }
    /// The hooks belong to the session, so they must not keep it.
    @Test func theHooksKeepNoSession() throws {
        var world: World? = try World()
        weak var session = world?.session
        let hooks = VodPanSouSaveHooks.live(try #require(world).session)
        world = nil
        #expect(session == nil && hooks.service() == nil && !hooks.hasMediaOpen() && !hooks.playback.openingMark()())
        #expect(throws: VodPanSouError.disabled) { try hooks.client() }
    }

    // MARK: The session

    /// Building the saves looks for no QuarkFS and opens nothing.
    @Test func aSessionHasOneSetOfSavesWithTheRealService() throws {
        let world = try World()
        world.session.slots.set(nil as VodPanSouSaveCenter?, for: VodPanSouSaveCenter.slot)
        #expect(world.session.panSouSaves === world.session.panSouSaves && world.saves.busyURL == nil)
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("flayer-pan-session-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let plain = FlayerSession(controller: PlaybackCoordinator(configuration: .init(softwareRendering: true, audioEnabled: false, persistHistory: false),
                                                                  playlist: PlaylistStore(fileURL: folder.appendingPathComponent("list.json")),
                                                                  library: MediaLibrary(databaseURL: folder.appendingPathComponent("library.sqlite"), drives: RemoteDriveRegistry())))
        #expect(plain.vodPanSou.saveService is QuarkFSSaveChannel)
    }

    // MARK: The remembered folder

    @Test func theFolderIsKeptOnThisMac() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("flayer-pan-folder-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appendingPathComponent("preferences.json"), store = FlayerPreferencesStore(fileURL: file)
        #expect(store.value.vodPanSouSaveFolder == nil)
        store.value.vodEnabled = true
        try store.setVodFeature(.panSou, enabled: true)
        let chosen = try VodPanSouDestination(accountID: "account-1", folderID: "f1", folderPath: "/剧集/晴空物语"), revision = store.vodPanSouRevision
        store.value.vodPanSouSaveFolder = .init(chosen)
        #expect(FlayerPreferencesStore(fileURL: file).value.vodPanSouSaveFolder?.destination == chosen)
        #expect(store.vodPanSouRevision == revision, "the connection to the search service stays")
        #expect(FlayerPreferences.nonportableKeys.contains("vodPanSouSaveFolder"))
    }

    @Test(arguments: [#"{"persistHistory":false}"#, #"{"persistHistory":false,"vodPanSouSaveFolder":5}"#, #"{"persistHistory":false,"vodPanSouSaveFolder":{"accountID":"a"}}"#,
                      #"{"persistHistory":false,"vodPanSouSaveFolder":{"accountID":"a","folderID":"f","folderPath":"no/slash"}}"#])
    func aFolderThatCannotBeReadIsNone(_ stored: String) throws {
        let value = try JSONDecoder().decode(FlayerPreferences.self, from: Data(stored.utf8))
        #expect(value.vodPanSouSaveFolder?.destination == nil && !value.persistHistory)
    }

    // MARK: Hand-over after a refused save (P1)

    private struct LiveTab: View {
        let world: World
        var body: some View {
            VodPanSouTab(data: world.data, actions: world.actions, compact: false, revision: 1, focusTabs: {})
        }
    }

    private final class ProbeTitles {
        private var drawn: [String: [CGRect]] = [:]
        func note(_ id: String, _ place: CGRect) { drawn[id, default: []].append(place) }
        func clear() { drawn = [:] }
        func places(of title: String) -> [CGRect] {
            var places: [CGRect] = []
            for place in drawn["flayer.pill.label.\(title)"] ?? [] where !place.isEmpty && !places.contains(place) { places.append(place) }
            return places.sorted { $0.midY < $1.midY }
        }
    }

    private final class TestKeyWindow: NSWindow {
        override var isKeyWindow: Bool { true }
    }

    private func mountTab(_ world: World) async -> (NSWindow, NSView, ProbeTitles) {
        let titles = ProbeTitles()
        let bounds = NSRect(x: 0, y: 0, width: 900, height: 600)
        let window = TestKeyWindow(contentRect: bounds, styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        let root = VStack(alignment: .leading, spacing: FlayerSpace.sm) { LiveTab(world: world) }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            .coordinateSpace(name: "flayerLayoutProbe")
            .environment(\.flayerLayoutProbe) { titles.note($0, $1) }
            .flayerTextScaleRoot()
            .flayerHostedRoot()
        let host = NSHostingView(rootView: root)
        host.sizingOptions = []
        host.frame = bounds
        window.contentView = host
        window.setFrameOrigin(NSPoint(x: -20_000, y: -20_000))
        window.orderBack(nil)
        await settle(host)
        await world.until { world.data.phase == .results }
        await settle(host)
        return (window, host, titles)
    }

    private func click(_ place: CGRect, in window: NSWindow, _ host: NSView) async throws {
        let point = NSPoint(x: place.midX, y: host.bounds.height - place.midY)
        for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
            window.sendEvent(try #require(NSEvent.mouseEvent(with: type, location: point, modifierFlags: [], timestamp: 0,
                                                             windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1,
                                                             pressure: type == .leftMouseDown ? 1 : 0)))
        }
        await settle(host)
    }

    private func settle(_ host: NSView) async {
        for _ in 0..<2 {
            await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
                DispatchQueue.main.async {
                    host.layoutSubtreeIfNeeded()
                    done.resume()
                }
            }
        }
    }

    private func pendingShareLink(in world: World) throws -> HandoffShareLink {
        let pending = try #require(world.handoff.coordinator.pending)
        guard case .shareLink(let link) = pending.item else {
            Issue.record("expected a share link hand-off, got \(pending.item)")
            throw CancellationError()
        }
        return link
    }

    @Test(.timeLimit(.minutes(1))) func handOverAfterNameConflictCarriesAcceptedTypedCode() async throws {
        let world = try World()
        world.service.onInspect = { share in
            if share.extractionCode == nil { throw QuarkFSSaveError.refused(.passcodeRequired) }
            if share.extractionCode == "k7Qz" { return .panFixture() }
            throw QuarkFSSaveError.refused(.passcodeWrong)
        }
        world.service.onSave = { _ in throw QuarkFSSaveError.refused(.shareNotSaveable(.nameConflict)) }
        world.passcodes = ["k7Qz"]
        world.decisions = [.save]
        let (window, host, titles) = await mountTab(world)
        defer { window.close() }
        // Click 转存… on the first mounted row.
        let saveButtons = Dictionary(grouping: titles.places(of: VodPanSouRules.saveTitle), by: \.midY).values.compactMap(\.first)
            .sorted { $0.midY < $1.midY }
        try #require(saveButtons.count == 2)
        try await click(try #require(saveButtons.first), in: window, host)
        await world.saves.work?.value
        await settle(host)
        guard case .stopped(let notice)? = world.row(world.first)?.save else {
            Issue.record("expected stopped save notice on row")
            return
        }
        #expect(notice.remedies == [.changeFolder, .handOff])
        // Click 交给夸克保存… in the row's notice.
        let handoffButton = try #require(titles.places(of: VodPanSouRules.handoffTitle).first)
        try await click(handoffButton, in: window, host)
        let link = try pendingShareLink(in: world)
        #expect(link.link == world.first.absoluteString && link.extractionCode == "k7Qz")
        // The code stays out of PanSouHandoffLog and preferences.
        var logDump = ""
        dump(world.session.panSouHandoffs.entries, to: &logDump)
        #expect(!logDump.contains("k7Qz"))
        #expect(world.session.panSouHandoffs.entries.first?.hasExtractionCode == true)
        if let prefsData = try? Data(contentsOf: world.handoff.folder.appendingPathComponent("preferences.json")),
           let prefsText = String(data: prefsData, encoding: .utf8) {
            #expect(!prefsText.contains("k7Qz"))
        }
    }

    @Test(.timeLimit(.minutes(1))) func handOverDropsCodeRefusedAsWrong() async throws {
        // Case 1: typed code refused as wrong, passcode window closed, then context menu hand-over.
        let world = try World()
        world.service.onInspect = { share in
            if share.extractionCode == nil { throw QuarkFSSaveError.refused(.passcodeRequired) }
            throw QuarkFSSaveError.refused(.passcodeWrong)
        }
        world.passcodes = ["bad1"]
        let (window, host, titles) = await mountTab(world)
        defer { window.close() }
        let saveButtons = Dictionary(grouping: titles.places(of: VodPanSouRules.saveTitle), by: \.midY).values.compactMap(\.first)
            .sorted { $0.midY < $1.midY }
        try await click(try #require(saveButtons.first), in: window, host)
        await world.saves.work?.value
        await settle(host)
        #expect(world.row(world.first)?.save == nil)
        #expect(VodPanSouRowParts.menu(of: try #require(world.row(world.first)), canCheck: true).contains(.handOff(isEnabled: true)))
        world.actions.handOff(world.first)
        let link = try pendingShareLink(in: world)
        #expect(link.link == world.first.absoluteString && link.extractionCode == nil)

        // Case 2: typed code refused as wrong, second attempt hits a notice with 交给夸克保存… in the row.
        let world2 = try World()
        world2.service.onInspect = { share in
            switch share.extractionCode {
            case nil: throw QuarkFSSaveError.refused(.passcodeRequired)
            case "bad1": throw QuarkFSSaveError.refused(.passcodeWrong)
            default: throw QuarkFSSaveError.unavailable(.disabled)
            }
        }
        world2.passcodes = ["bad1", "bad2"]
        let (window2, host2, titles2) = await mountTab(world2)
        defer { window2.close() }
        let saveButtons2 = Dictionary(grouping: titles2.places(of: VodPanSouRules.saveTitle), by: \.midY).values.compactMap(\.first)
            .sorted { $0.midY < $1.midY }
        try await click(try #require(saveButtons2.first), in: window2, host2)
        await world2.saves.work?.value
        await settle(host2)
        try await click(try #require(titles2.places(of: VodPanSouRules.handoffTitle).first), in: window2, host2)
        let link2 = try pendingShareLink(in: world2)
        #expect(link2.link == world2.first.absoluteString && link2.extractionCode == nil)
    }

    @Test(.timeLimit(.minutes(1)), arguments: [nil, "s123"]) func handOverWithoutTypedCodeKeepsSearchShare(searchCode: String?) async throws {
        let world = try World(shareCode: searchCode)
        world.service.onSave = { _ in throw QuarkFSSaveError.refused(.shareNotSaveable(.nameConflict)) }
        world.decisions = [.save]
        let (window, host, titles) = await mountTab(world)
        defer { window.close() }
        let saveButtons = Dictionary(grouping: titles.places(of: VodPanSouRules.saveTitle), by: \.midY).values.compactMap(\.first)
            .sorted { $0.midY < $1.midY }
        try await click(try #require(saveButtons.first), in: window, host)
        await world.saves.work?.value
        await settle(host)
        try await click(try #require(titles.places(of: VodPanSouRules.handoffTitle).first), in: window, host)
        let link = try pendingShareLink(in: world)
        #expect(link.link == world.first.absoluteString && link.extractionCode == searchCode)
    }
}
