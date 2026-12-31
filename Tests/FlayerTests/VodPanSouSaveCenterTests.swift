import Foundation
import Testing
@testable import Flayer

private final class PanSaveClock: @unchecked Sendable {
    private let lock = NSLock()
    private var time = Date(timeIntervalSince1970: 1_750_000_000)
    func now() -> Date { lock.withLock { time } }
    func advance(_ seconds: TimeInterval) { lock.withLock { time += seconds } }
}

private final class PanSaveSwitch: @unchecked Sendable {
    private let lock = NSLock()
    private var isOn = true
    var value: Bool { get { lock.withLock { isOn } } set { lock.withLock { isOn = newValue } } }
}

@MainActor @Suite(.timeLimit(.minutes(1))) struct VodPanSouSaveCenterTests {
    /// One session: the centre, its page, its windows, the save entry and the player.
    @MainActor private final class World {
        let service = PanSaveServiceFake(), app = PanPlaybackFake(), clock = PanSaveClock()
        let page = VodPanSouScope(titleKey: "晴空物语", revision: 1)
        let client: VodPanSouClient
        let results: [VodPanSouResult]
        private(set) var center: VodPanSouSaveCenter!

        var remembered: VodPanSouDestination?
        /// What the user does in the windows, in this order. A window without an answer is closed.
        var passcodes: [String] = [], folders: [VodPanSouFolderChoice] = [], decisions: [VodPanSouSaveDecision] = []
        var onConfirm: () async throws -> Void = {}, onFolderWindow: () -> Void = {}, onPasscodeWindow: () -> Void = {}
        /// 网盘资源 is on.
        let isOn = PanSaveSwitch()
        private(set) var reviews: [VodPanSouSaveReview] = [], folderWindows = 0, passcodeWindows: [Bool] = [], notes: [String] = []
        /// Those of the notes that are shown whatever the settings say.
        private(set) var importantNotes: [String] = []
        var hasMediaOpen = false
        /// The player window: whether it is closed, and what its closing calls.
        private(set) var isPlayerClosed = false, onPlayerClose: () -> Void = {}
        var onRemember: () -> Void = {}
        /// The shares the page has rows for.
        var shown = Set<URL>()

        init(state: String = "ok", folder: String? = "/剧集", account: String = "account-1") async throws {
            let clock = clock, isOn = isOn
            client = VodPanSouClient(endpoint: try VodPanSouEndpoint("https://search.invalid"), gate: { .init(masterEnabled: true, featureEnabled: isOn.value) },
                                     vault: PanSaveVault(), transport: PanSaveTransport(state: state), writer: service, now: { clock.now() })
            results = try await client.search(title: "晴空物语").results
            _ = try await client.checkVisible(results)
            remembered = try folder.map { try VodPanSouDestination(accountID: account, folderID: "f1", folderPath: $0) }
            center = VodPanSouSaveCenter(hooks: .init(
                service: { self.service }, client: { self.client }, rememberedFolder: { self.remembered }, rememberFolder: { self.remembered = $0; self.onRemember() },
                askPasscode: { self.passcodeWindows.append($0); self.onPasscodeWindow(); return self.passcodes.isEmpty ? nil : self.passcodes.removeFirst() },
                chooseFolder: { _, _, _ in self.folderWindows += 1; self.onFolderWindow(); return self.folders.isEmpty ? .cancelled : self.folders.removeFirst() },
                confirm: { self.reviews.append($0); try? await self.onConfirm(); return self.decisions.isEmpty ? nil : self.decisions.removeFirst() },
                notify: { self.notes.append($0); if $1 { self.importantNotes.append($0) } }, hasMediaOpen: { self.hasMediaOpen }, size: { "\($0) B" },
                display: { text, secrets, fallback in text.isEmpty || secrets.contains(where: text.contains) ? fallback : text },
                playback: app.hooks, isPlayerClosed: { self.isPlayerClosed }, onPlayerClose: { self.onPlayerClose = $0 }))
            shown = Set(results.map(\.id))
            appear()
        }
        func appear(_ other: VodPanSouScope? = nil) { center.pageAppeared(other ?? page) { self.shown.contains($0) } }
        func closePlayer() { isPlayerClosed = true; onPlayerClose() }
        func reopenPlayer() { isPlayerClosed = false }
        var url: URL { results[0].id }
        var stage: VodPanSouSaveStage? { center.stage(of: url) }
        var notice: VodPanSouSaveNotice? { if case .stopped(let notice)? = stage { notice } else { nil } }
        var card: VodPanSouSavedCard? { if case .saved(let card)? = stage { card } else { nil } }

        func start(_ index: Int = 0, choosingFolder: Bool = false) { center.start(results[index], title: "晴空物语", choosingFolder: choosingFolder) }
        func save(_ index: Int = 0, choosingFolder: Bool = false) async {
            start(index, choosingFolder: choosingFolder)
            await center.work?.value
            await center.opening?.task.value
        }
        func place(_ path: String) throws -> VodPanSouDestination { try .init(accountID: "account-1", folderID: "f2", folderPath: path) }
    }

    // MARK: The way to a save

    @Test func aConfirmedSaveIsSentOnceAsItWasShown() async throws {
        let world = try await World()
        world.decisions = [.save]
        world.app.listings = [[world.app.entry("%E5%89%A7%E9%9B%86/01.mkv")]]
        await world.save()
        #expect(world.service.calls == [.status, .inspect(nil), .save])
        let sent = try #require(world.service.saved.first)
        #expect(sent.share == world.results[0].share && sent.destination == world.remembered && sent.expectedTopLevelItems == 3)
        #expect(world.reviews == [.init(title: "晴空物语", subtitle: "夸克网盘分享", fileCount: "12 个", totalSize: "5000 B", location: "夸克网盘/剧集",
                                        freeSpace: "9000 B", warnings: [], notes: ["会保存整个分享。存好后直接播放；有多个视频时先放第一个。"])])
        #expect(world.card?.message == "已转存到“夸克网盘/剧集”。" && world.app.opened?.index == 0 && world.notes.isEmpty)
        #expect(!world.app.steps.contains(.refresh))
    }

    @Test func closingTheWindowSavesNothing() async throws {
        let world = try await World()
        await world.save()
        #expect(world.reviews.count == 1 && world.service.saves == 0 && world.stage == nil && world.center.busyURL == nil)
    }

    @Test func withoutAFolderItIsAskedForFirst() async throws {
        let world = try await World(folder: nil), chosen = try world.place("/新番")
        world.folders = [.chosen(chosen)]; world.decisions = [.save]
        await world.save()
        #expect(world.folderWindows == 1 && world.reviews.first?.location == "夸克网盘/新番" && world.service.saved.first?.destination == chosen)
        #expect(world.remembered == chosen)
        let other = try await World(folder: "/别人的", account: "account-2")
        await other.save()
        #expect(other.folderWindows == 1 && other.reviews.isEmpty && other.stage == nil)
    }

    @Test func theFolderCanBeChangedInTheConfirmation() async throws {
        let world = try await World(), chosen = try world.place("/新番")
        world.decisions = [.changeFolder, .changeFolder, .save]
        world.folders = [.chosen(chosen), .cancelled]
        await world.save()
        #expect(world.reviews.map(\.location) == ["夸克网盘/剧集", "夸克网盘/新番", "夸克网盘/新番"])
        #expect(world.service.saves == 1 && world.service.saved.first?.destination == chosen)
        #expect(world.service.calls.filter { $0 == .status }.count == 1)
    }

    @Test func theFolderOfTheWindowCountsAndNotALaterOne() async throws {
        let world = try await World(), shown = try #require(world.remembered)
        world.decisions = [.save]
        world.onConfirm = { [world] in world.remembered = try? world.place("/换掉了") }
        await world.save()
        #expect(world.service.saved.first?.destination == shown)
    }

    // MARK: What stops a save before the confirmation

    @Test func withoutASignInTheShareIsNotEvenLookedAt() async throws {
        for (status, words) in [(QuarkFSSaveStatus.panFixture(signedIn: false), "还没有登录"), (.panFixture(unreadable: true), "读不到登录信息"),
                                (.panFixture(account: nil), "读不到登录信息")] {
            let world = try await World()
            world.service.onStatus = { status }
            await world.save()
            #expect(world.service.calls == [.status] && world.reviews.isEmpty && world.notice?.message.contains(words) == true)
        }
        let world = try await World()
        world.service.onStatus = { throw QuarkFSSaveError.unavailable(.disabled) }
        await world.save()
        #expect(world.service.calls == [.status] && world.notice?.remedies == [.handOff])
    }

    @Test func aShareThatCannotBeSavedNeverReachesTheConfirmation() async throws {
        let answers: [(QuarkFSShareInspection?, String)] = [
            (.panFixture(reason: "empty_share"), "这个分享是空的，没有存。"), (.panFixture(reason: "too_many_top_level_items"), "这个分享最外层超过 100 项，这里存不了。请到夸克里处理。"),
            (.panFixture(reason: "own_share"), "这是你自己的分享，不用转存。请到夸克里查看。"), (.panFixture(reason: "later_reason"), "这个分享在这里存不了。请到夸克里处理。"),
            (.panFixture(size: 700, free: 60, enough: false), "网盘空间不够：至少需要 700 B，还剩 60 B。没有存。"), (nil, "这个分享已经失效，没有存。")]
        for (answer, words) in answers {
            let world = try await World()
            world.decisions = [.save]
            world.service.onInspect = { _ in if let answer { return answer }; throw QuarkFSSaveError.refused(.linkInvalid) }
            await world.save()
            #expect(world.notice?.message == words && world.reviews.isEmpty && world.service.saves == 0)
        }
    }

    @Test func whatIsNotCertainIsSaidInTheConfirmation() async throws {
        let world = try await World()
        world.hasMediaOpen = true
        world.service.onStatus = { .panFixture(connected: false) }
        world.service.onInspect = { _ in .panFixture(title: "分享的名字", truncated: true, enough: nil) }
        await world.save()
        let review = try #require(world.reviews.first)
        #expect(review.subtitle == "分享的名字" && review.fileCount == "至少 12 个" && review.totalSize == "至少 5000 B")
        #expect(review.warnings == [VodPanSouSaveText.connectionIsOff, VodPanSouSaveText.spaceIsUnknown])
        // The list of what was saved will not be complete either, and then nothing is played by itself.
        #expect(review.notes == ["会保存整个分享。文件太多，存好后请自己选要播放的视频。"])
        // Without the connection nothing plays, and nothing is closed for it.
        world.service.onInspect = { _ in .panFixture() }
        await world.save()
        #expect(world.reviews.last?.warnings == [VodPanSouSaveText.connectionIsOff] && world.reviews.last?.notes == ["会保存整个分享。"])
        world.service.onStatus = { .panFixture() }
        await world.save()
        #expect(world.reviews.last?.warnings == [] && world.reviews.last?.notes == [VodPanSouSaveText.savesAll, VodPanSouSaveText.closesCurrent])
    }
    /// The user may start the connection meanwhile. The window did not say that anything would be closed.
    @Test func withoutTheConnectionNothingOpenIsClosedUnasked() async throws {
        for hasMediaOpen in [true, false] {
            let world = try await World()
            world.hasMediaOpen = hasMediaOpen
            world.service.onStatus = { .panFixture(connected: false) }
            world.app.listings = [[world.app.entry("%E5%89%A7%E9%9B%86/01.mkv")]]
            world.decisions = [.save]
            await world.save()
            #expect(world.card?.message == "已转存到“夸克网盘/剧集”。" && (world.app.opened != nil) == !hasMediaOpen)
        }
    }

    // MARK: Passcodes

    @Test func aPasscodeIsAskedForAndTheShareLookedAtAgain() async throws {
        let world = try await World()
        world.service.onInspect = { share in
            switch share.extractionCode {
            case nil: throw QuarkFSSaveError.refused(.passcodeRequired)
            case "right": return .panFixture(title: "名字 right")
            default: throw QuarkFSSaveError.refused(.passcodeWrong)
            }
        }
        world.passcodes = ["wrong", "right"]; world.decisions = [.save]
        await world.save()
        #expect(world.passcodeWindows == [false, true])
        #expect(world.service.calls.filter { if case .inspect = $0 { true } else { false } } == [.inspect(nil), .inspect("wrong"), .inspect("right")])
        #expect(world.service.saved.first?.share.extractionCode == "right" && world.service.saved.first?.share.url == world.url)
        // A name that holds the passcode is not shown.
        #expect(world.reviews.first?.subtitle == "夸克网盘分享")
        // The next save of the same share starts with it.
        world.center.dismiss(world.url)
        await world.save()
        #expect(world.passcodeWindows.count == 2)
    }

    @Test func aClosedPasscodeWindowEndsQuietly() async throws {
        let world = try await World()
        world.service.onInspect = { _ in throw QuarkFSSaveError.refused(.passcodeRequired) }
        await world.save()
        #expect(world.passcodeWindows == [false] && world.stage == nil && world.reviews.isEmpty)
    }

    /// The search service calls the link locked for up to a quarter of an hour. QuarkFS has opened it with the passcode since.
    @Test func whatQuarkFSOpenedCountsMoreThanTheSearchService() async throws {
        let world = try await World(state: "locked")
        await #expect(throws: VodPanSouError.linkLocked) { try await world.client.prepareTransfer(world.results[0], to: world.place("/a")) }
        world.decisions = [.save]
        await world.save()
        #expect(world.service.saves == 1 && world.passcodeWindows.isEmpty)
        // For two minutes only, and only this share.
        _ = try await world.client.prepareTransfer(world.results[0], to: world.place("/a"))
        await #expect(throws: VodPanSouError.linkLocked) { try await world.client.prepareTransfer(world.results[1], to: world.place("/a")) }
        world.clock.advance(121)
        await #expect(throws: VodPanSouError.linkLocked) { try await world.client.prepareTransfer(world.results[0], to: world.place("/a")) }
    }

    // MARK: One save, one request

    /// The search service calls the link dead, QuarkFS has just opened it.
    @Test func timeInTheFolderWindowDoesNotEndAGoodShare() async throws {
        let world = try await World(state: "bad", folder: nil)
        world.onFolderWindow = { [world] in world.clock.advance(121) }
        world.folders = [.chosen(try world.place("/剧集"))]
        world.decisions = [.save]
        await world.save()
        #expect(world.service.saves == 1 && world.notice == nil)
        // The same after 换个文件夹… in the window.
        let changing = try await World(state: "bad")
        changing.onFolderWindow = { [changing] in changing.clock.advance(121) }
        changing.folders = [.chosen(try changing.place("/电影"))]
        changing.decisions = [.changeFolder, .save]
        await changing.save()
        #expect(changing.service.saves == 1 && changing.notice == nil && changing.reviews.map(\.location) == ["夸克网盘/剧集", "夸克网盘/电影"])
    }
    @Test func aCheckOfTheSearchServiceThatEndsLaterDoesNotMatterEither() async throws {
        let world = try await World(state: "locked")
        world.decisions = [.save]
        world.onConfirm = { [world] in _ = try await world.client.checkVisible(world.results) }
        await world.save()
        #expect(world.service.saves == 1 && world.passcodeWindows.isEmpty)
    }
    @Test func aLateConfirmationIsAskedForAgainAfterANewLook() async throws {
        let world = try await World()
        world.decisions = [.save, .save]
        world.onConfirm = { [world] in if world.reviews.count == 1 { world.clock.advance(61) } }
        await world.save()
        #expect(world.service.saves == 1 && world.reviews.count == 2)
        #expect(world.reviews.map(\.warnings) == [[], ["刚才停留得有点久，已经重新查过，请再确认一次。"]])
        #expect(world.service.calls == [.status, .inspect(nil), .status, .inspect(nil), .save])
    }

    @Test func manyClicksStartOneSave() async throws {
        let world = try await World(), gate = PanSaveGate<Void>()
        world.decisions = [.save, .save, .save]
        world.service.onStatus = { await gate.wait(); return .panFixture() }
        for _ in 0..<5 { world.start() }
        #expect(world.stage == .checking)
        await gate.reached(); world.start(); gate.open(())
        await world.center.work?.value
        #expect(world.service.saves == 1 && world.reviews.count == 1 && gate.count == 1)
        for _ in 0..<3 { world.start() }
        await world.center.work?.value
        #expect(world.service.saves == 1)
    }

    @Test func whileASaveIsSentNothingElseStarts() async throws {
        let world = try await World(), gate = PanSaveGate<Void>()
        world.decisions = [.save, .save]
        world.service.onSave = { await gate.wait(); return .panFixture(in: $0.destination, ["01.mkv"]) }
        world.start()
        await gate.reached()
        #expect(world.stage == .saving && world.center.busyURL == world.url)
        world.start(1); world.start(); world.center.cancelChecking(); world.center.resultsLeft(); world.center.dismiss(world.url)
        #expect(world.stage == .saving && world.center.stage(of: world.results[1].id) == nil)
        gate.open(())
        await world.center.work?.value
        #expect(world.service.saves == 1 && world.card != nil && world.center.busyURL == nil)
    }

    @Test func anotherShareTakesOverWhileQuarkFSIsStillAsked() async throws {
        let world = try await World(), gate = PanSaveGate<Void>()
        world.service.onStatus = { await gate.wait(); return .panFixture() }
        world.start()
        let first = world.center.work
        await gate.reached()
        world.start(1)
        #expect(world.stage == nil && world.center.stage(of: world.results[1].id) == .checking)
        gate.open(()); await first?.value
        #expect(world.stage == nil && world.reviews.isEmpty)
        await gate.reached(); gate.open(())
        await world.center.work?.value
        #expect(world.reviews.count == 1)
    }

    @Test func aCancelledLookChangesNothingLater() async throws {
        for way in 0..<3 {
            let world = try await World(), gate = PanSaveGate<Void>()
            world.decisions = [.save]
            world.service.onInspect = { _ in await gate.wait(); return .panFixture() }
            world.start()
            await gate.reached()
            switch way {
            case 0: world.center.cancelChecking()
            case 1: world.center.pageLeft(world.page)
            default: world.center.resultsLeft()
            }
            #expect(world.stage == nil)
            gate.open(())
            await world.center.work?.value
            #expect(world.stage == nil && world.reviews.isEmpty && world.service.saves == 0 && world.notes.isEmpty)
        }
    }

    // MARK: No certain answer

    /// Two clicks can be handled before the first of them has begun its work.
    @Test func aSaveThatWasGivenUpBeforeItBeganLeavesNothing() async throws {
        let world = try await World()
        world.start()
        let first = world.center.work
        world.start(1)
        let second = world.center.work
        await first?.value; await second?.value
        #expect(world.stage == nil && world.reviews.count == 1 && world.service.calls.count == 2)
        for giveUp in [world.center.resultsLeft, world.center.cancelChecking, { world.center.pageLeft(world.page) }] {
            world.start()
            let work = world.center.work
            giveUp()
            await work?.value
            #expect(world.stage == nil && world.service.calls.count == 2)
            world.appear()
        }
    }
    /// 转存 in the window counts, whatever happened behind it.
    @Test func anOpenWindowStaysTheUsers() async throws {
        let world = try await World()
        world.decisions = [.save]
        var busy: URL?
        world.onConfirm = { [world] in
            busy = world.center.busyURL
            world.center.resultsLeft(); world.center.cancelChecking(); world.center.pageLeft(world.page)
        }
        await world.save()
        #expect(busy == world.url && world.center.busyURL == nil)
        #expect(world.service.saves == 1 && world.card != nil && world.notes == ["已转存到夸克网盘"])
    }
    /// Without the player window as well. A window that hangs from it closes with it, and that is the user's 取消.
    @Test func theOpenConfirmationOutlivesThePlayerWindow() async throws {
        let world = try await World()
        world.decisions = [.save]
        world.onConfirm = { [world] in world.closePlayer() }
        await world.save()
        #expect(world.reviews.count == 1 && world.service.saves == 1 && world.card != nil && world.center.busyURL == nil)
        #expect(world.center.opening == nil && world.app.steps.isEmpty && world.notes == ["已转存到夸克网盘"])
    }
    /// The answer to one window is there and the next one is not open yet: nothing is on the screen that the user could answer. Not even a
    /// player window that is back at once brings the save back.
    @Test func betweenTwoWindowsTheClosedPlayerWindowEndsTheSave() async throws {
        let world = try await World(folder: nil)
        world.folders = [.chosen(try world.place("/剧集"))]; world.decisions = [.save]
        world.onRemember = { [world] in world.closePlayer(); world.reopenPlayer() }
        await world.save()
        #expect(world.folderWindows == 1 && world.reviews.isEmpty && world.service.saves == 0)
        #expect(world.stage == nil && world.center.busyURL == nil && world.notes.isEmpty)
    }
    /// The answer still counts, but no other window follows it.
    @Test func noWindowFollowsAnotherWithoutThePlayerWindow() async throws {
        let folder = try await World(folder: nil), chosen = try folder.place("/剧集")
        folder.folders = [.chosen(chosen)]; folder.decisions = [.save]
        folder.onFolderWindow = folder.closePlayer
        await folder.save()
        #expect(folder.reviews.isEmpty && folder.remembered == chosen)
        let change = try await World()
        change.decisions = [.changeFolder, .save]
        change.onFolderWindow = change.closePlayer
        await change.save()
        #expect(change.reviews.count == 1 && change.folderWindows == 1)
        let locked = try await World()
        locked.service.onInspect = { share in
            if share.extractionCode == nil { throw QuarkFSSaveError.refused(.passcodeRequired) }
            return .panFixture()
        }
        locked.passcodes = ["ab12"]; locked.decisions = [.save]
        locked.onPasscodeWindow = locked.closePlayer
        await locked.save()
        #expect(locked.passcodeWindows == [false] && locked.reviews.isEmpty)
        for world in [folder, change, locked] {
            #expect(world.service.saves == 0 && world.stage == nil && world.center.busyURL == nil && world.notes.isEmpty)
        }
    }
    enum Closing: CaseIterable { case inALateConfirmation, inTheLookAfterIt, whileItIsSent, inThePasscodeWindow }
    /// The user has confirmed. What needs another answer ends in the row, not in a window without the player, and not in silence.
    @Test(arguments: Closing.allCases) func aConfirmedSaveThatWouldAskAgainEndsInItsRow(closing: Closing) async throws {
        let world = try await World()
        world.decisions = [.save, .save]; world.passcodes = ["ab12"]
        var looks = 0
        world.onConfirm = { [world] in
            guard [.inALateConfirmation, .inTheLookAfterIt].contains(closing) else { return }
            world.clock.advance(120)
            if closing == .inALateConfirmation { world.closePlayer() }
        }
        world.service.onInspect = { [world] _ in
            looks += 1
            if looks == 2, closing == .inTheLookAfterIt { world.closePlayer() }
            return .panFixture()
        }
        world.service.onSave = { [world] _ in
            if closing == .whileItIsSent { world.closePlayer() }
            throw QuarkFSSaveError.refused(.passcodeWrong)
        }
        world.onPasscodeWindow = world.closePlayer
        await world.save()
        let isLate = [.inALateConfirmation, .inTheLookAfterIt].contains(closing)
        #expect(world.reviews.count == 1 && world.service.saves == (isLate ? 0 : 1) && world.card == nil)
        #expect(world.passcodeWindows == (closing == .inThePasscodeWindow ? [true] : []))
        #expect(world.notice == .init(message: "播放器窗口已经关闭，没法再向你确认，没有存。请再点一次“转存…”。") && world.center.busyURL == nil)
        #expect(world.importantNotes == ["没有转存，回到结果页可以看原因"])
        // With the window back the row can be used again.
        world.reopenPlayer()
        world.onConfirm = {}; world.onPasscodeWindow = {}
        world.service.onInspect = { _ in .panFixture() }; world.service.onSave = { .panFixture(in: $0.destination, ["01.mkv"]) }
        world.decisions = [.save]
        await world.save()
        #expect(world.card != nil && world.service.saves == (isLate ? 1 : 2))
    }
    @Test func aSaveThatEndsBadlyWithoutThePlayerWindowKeepsItsReason() async throws {
        let world = try await World()
        world.decisions = [.save]
        world.service.onSave = { [world] _ in world.closePlayer(); throw QuarkFSSaveError.refused(.linkInvalid) }
        await world.save()
        #expect(world.notice?.message == "这个分享已经失效，没有存。" && world.importantNotes == ["没有转存，回到结果页可以看原因"])
    }
    @Test func switchedOffWhileTheWindowIsOpenNothingIsSaved() async throws {
        let world = try await World()
        world.decisions = [.save]
        world.onConfirm = { [world] in world.isOn.value = false }
        await world.save()
        #expect(world.service.saves == 0 && world.notice?.message == "“网盘资源”已经关闭，没有存。")
    }
    @Test func switchedOffDuringTheSaveTheAnswerIsKept() async throws {
        for error in [nil, QuarkFSSaveError.outcomeUnknown] {
            let world = try await World()
            world.decisions = [.save]
            world.service.onSave = { [world] in world.isOn.value = false; if let error { throw error }; return .panFixture(in: $0.destination, ["01.mkv"]) }
            await world.save()
            #expect(error == nil ? world.card != nil : world.notice == VodPanSouSaveText.uncertain)
        }
    }
    /// Only 转存 in the window saves: no other action does, in no state.
    @Test func nothingButTheConfirmationSaves() async throws {
        let ways: [(String, (World) -> Void)] = [
            ("nothing", { _ in }), ("not saved", { $0.service.onSave = { _ in throw QuarkFSSaveError.refused(.linkInvalid) } }),
            ("uncertain", { $0.service.onSave = { _ in throw QuarkFSSaveError.outcomeUnknown } }), ("saved", { _ in })
        ]
        for (name, prepare) in ways {
            let world = try await World()
            prepare(world)
            if name != "nothing" { world.decisions = [.save]; await world.save() }
            let before = world.service.saves
            let actions: [() -> Void] = [{ world.start() }, { world.start(choosingFolder: true) }, { world.center.play(0, of: world.url) }, world.center.cancelChecking,
                                         world.center.resultsLeft, { world.center.pageLeft(world.page) }, { world.appear() }, { world.center.dismiss(world.url) }]
            for action in actions + actions.reversed() {
                action()
                await world.center.work?.value; await world.center.opening?.task.value
            }
            #expect(world.service.saves == before && before == (name == "nothing" ? 0 : 1), "\(name)")
        }
    }
    @Test func aCancelledLookOpensNoWindow() async throws {
        let world = try await World(folder: nil), gate = PanSaveGate<Void>()
        world.service.onInspect = { _ in await gate.wait(); return .panFixture() }
        world.start()
        await gate.reached()
        world.center.cancelChecking()
        gate.open(())
        await world.center.work?.value
        #expect(world.folderWindows == 0 && world.stage == nil && world.remembered == nil)
    }
    @Test func afterACancelQuarkFSIsNotAskedAboutTheShare() async throws {
        let world = try await World(), gate = PanSaveGate<Void>()
        world.service.onStatus = { await gate.wait(); return .panFixture() }
        world.start()
        await gate.reached()
        world.center.cancelChecking()
        gate.open(())
        await world.center.work?.value
        #expect(world.service.calls == [.status] && world.stage == nil)
    }
    @Test func aRefusalWithoutAReasonSpeaksOfTheStepItEnded() async throws {
        let refusal = QuarkFSSaveError.refused(.unknownCause(nil, httpStatus: nil, providerCode: nil)), world = try await World()
        world.decisions = [.save]
        world.service.onSave = { _ in throw refusal }
        await world.save()
        #expect(world.notice?.message == "没有存，原因不明。请到 QuarkFS 里检查登录状态，或过一会儿再试。")
        world.service.onInspect = { _ in throw refusal }
        await world.save()
        #expect(world.notice?.message == "这个分享打不开，没有存。可能已经过期，也可能是网络问题。" && world.service.saves == 1)
    }
    @Test func anUnknownOutcomeIsNeverSentAgain() async throws {
        for error in [QuarkFSSaveError.outcomeUnknown, QuarkFSSaveError.noAnswer, URLError(.networkConnectionLost), CancellationError()] as [any Error] {
            let world = try await World()
            world.decisions = [.save, .save, .save]
            world.service.onSave = { _ in throw error }
            await world.save()
            #expect(world.notice == VodPanSouSaveText.uncertain)
            // Neither time, nor another click, nor a new page or search sends it again.
            world.clock.advance(600)
            await world.save(); await world.save(choosingFolder: true)
            world.center.pageLeft(world.page); world.appear(.init(titleKey: "晴空物语", revision: 2)); world.center.resultsLeft()
            await world.save()
            #expect(world.service.saves == 1 && world.reviews.count == 1 && world.notice == VodPanSouSaveText.uncertain)
        }
    }

    @Test func afterAnUnknownOutcomeTheNextConfirmationSaysSo() async throws {
        let world = try await World()
        world.decisions = [.save]
        world.service.onSave = { _ in throw QuarkFSSaveError.outcomeUnknown }
        await world.save()
        world.center.dismiss(world.url)
        #expect(world.stage == nil)
        for _ in 0..<2 {
            await world.save()
            #expect(world.reviews.last?.warnings == [VodPanSouSaveText.wasUncertain] && world.service.saves == 1)
        }
    }

    @Test func anAnswerForAnotherFolderIsUncertain() async throws {
        let world = try await World()
        world.decisions = [.save]
        world.service.onSave = { [world] _ in .panFixture(in: try world.place("/anderswo"), ["01.mkv"]) }
        await world.save()
        #expect(world.notice == VodPanSouSaveText.uncertain && world.app.opened == nil)
    }

    @Test func aSavedShareIsNamedInTheNextConfirmation() async throws {
        let world = try await World()
        world.decisions = [.save]
        await world.save()
        await world.save()
        #expect(world.reviews.count == 1)
        world.center.dismiss(world.url)
        await world.save()
        #expect(world.reviews.last?.warnings == ["这个分享刚才已经存到“夸克网盘/剧集”了。"] && world.service.saves == 1)
    }

    // MARK: Refusals

    @Test func aRefusedSaveCanBeStartedAgain() async throws {
        let world = try await World()
        world.decisions = [.save, .save]
        world.service.onSave = { _ in throw QuarkFSSaveError.refused(.busy(retryAfterSeconds: 3)) }
        await world.save()
        #expect(world.notice?.message == "QuarkFS 正在忙别的，没有存。过一会儿再试。")
        world.service.onSave = { .panFixture(in: $0.destination, ["01.mkv"]) }
        await world.save()
        #expect(world.card != nil && world.reviews.allSatisfy { $0.warnings.isEmpty })
    }

    @Test func aFolderThatNoLongerFitsIsForgotten() async throws {
        for (refusal, isForgotten) in [(QuarkFSSaveRefusal.accountChanged, true), (.destinationMissing(.notFound), true),
                                       (.shareNotSaveable(.nameConflict), false), (.busy(retryAfterSeconds: nil), false)] {
            let world = try await World()
            world.decisions = [.save]
            world.service.onSave = { _ in throw QuarkFSSaveError.refused(refusal) }
            await world.save()
            #expect((world.remembered == nil) == isForgotten, "\(refusal)")
        }
    }

    @Test func anotherFolderIsChosenAfterANewLook() async throws {
        let world = try await World(), chosen = try world.place("/新番")
        world.decisions = [.save, .save]
        world.service.onSave = { _ in throw QuarkFSSaveError.refused(.shareNotSaveable(.nameConflict)) }
        await world.save()
        let refused = world.notice
        // The user closes the folder window: the reason stays where it was.
        await world.save(choosingFolder: true)
        #expect(world.notice == refused && refused?.remedies == [.changeFolder, .handOff] && world.service.saves == 1)
        world.folders = [.chosen(chosen)]
        world.service.onSave = { .panFixture(in: $0.destination, ["01.mkv"]) }
        await world.save(choosingFolder: true)
        #expect(world.folderWindows == 2 && world.service.saved.last?.destination == chosen && world.card != nil)
    }

    @Test func theFolderWindowCanEndTheSave() async throws {
        let world = try await World(folder: nil)
        world.folders = [.stopped(VodPanSouSaveText.signedOut)]
        await world.save()
        #expect(world.notice == VodPanSouSaveText.signedOut && world.reviews.isEmpty)
    }

    @Test func anOldSearchResultIsNotSaved() async throws {
        let world = try await World()
        world.decisions = [.save]
        await world.client.deactivate()
        await world.save()
        #expect(world.notice?.remedies == [.searchAgain] && world.service.saves == 0 && world.reviews.isEmpty)
    }

    // MARK: Afterwards

    @Test func whatIsSaidAndPlayedFollowsTheListOfFiles() async throws {
        let cases: [([String], VodPanSouSavedShare.Listing, String, Int, Bool)] = [
            (["b/2.mkv", "10.mkv", "9.mkv", "x.srt"], .complete, "已转存到“夸克网盘/剧集”。", 3, true),
            (["1.mkv"], .truncated, "已转存。文件太多，这里只列出一部分。", 1, false),
            (["1.mkv"], .unavailable, "已转存。文件太多，这里只列出一部分。", 1, false),
            (["x.srt"], .complete, "已转存，但里面没有能播放的视频。", 0, false),
            (["x.srt"], .truncated, "已转存。文件太多，没能列全，请到网盘里看。", 0, false),
            ([], .complete, "已转存，但没找到文件，请到网盘里看。", 0, false), ([], .unavailable, "已转存，但没找到文件，请到网盘里看。", 0, false)]
        for (files, listing, words, videos, plays) in cases {
            let world = try await World()
            world.decisions = [.save]
            world.app.listings = [[world.app.entry("%E5%89%A7%E9%9B%86/9.mkv")]]
            world.service.onSave = { .panFixture(in: $0.destination, files, listing: listing) }
            await world.save()
            #expect(world.card?.message == words && world.card?.videos.count == videos, "\(files) \(listing)")
            #expect((world.app.looks > 0) == plays && (world.app.opened != nil) == plays, "\(files) \(listing)")
        }
    }

    @Test func videosHaveNamesPlacesAndSizes() async throws {
        let world = try await World()
        world.service.onInspect = { share in if share.extractionCode == nil { throw QuarkFSSaveError.refused(.passcodeRequired) }; return .panFixture() }
        world.passcodes = ["9k2x"]; world.decisions = [.save]
        world.service.onSave = { .panFixture(in: $0.destination, ["10.mkv", "提取码9k2x.mkv", "2.mkv"], skipped: 4) }
        await world.save()
        #expect(world.card?.videos == [.init(id: 0, name: "2.mkv", detail: "1000 B"), .init(id: 1, name: "10.mkv", detail: "1000 B"),
                                       .init(id: 2, name: "视频 3", detail: "1000 B")])
        #expect(world.card?.notes == ["有 4 个文件的名字无法识别，没有列出来。"])
    }

    /// The answer must not get lost with the page, or the user saves the share again.
    @Test func aSaveOutlivesItsPage() async throws {
        let world = try await World(), gate = PanSaveGate<Void>()
        world.decisions = [.save]
        world.service.onSave = { await gate.wait(); return .panFixture(in: $0.destination, ["01.mkv"]) }
        world.start()
        await gate.reached()
        world.center.pageLeft(world.page)
        world.appear(.init(titleKey: "星环战记", revision: 2))
        gate.open(())
        await world.center.work?.value
        #expect(world.card != nil && world.notes == ["已转存到夸克网盘"] && world.importantNotes.isEmpty)
        #expect(world.center.opening == nil && world.app.steps.isEmpty)
    }
    /// The page can stay while the row goes: another search, or a search service that ended the sign-in.
    @Test func aResultWithoutARowOnThePageIsAnnounced() async throws {
        let ends: [(String, Bool, (VodPanSouSaveRequest) throws -> VodPanSouSavedShare)] = [
            ("无法确认是否已保存，请到网盘查看", true, { _ in throw QuarkFSSaveError.outcomeUnknown }),
            ("没有转存，回到结果页可以看原因", true, { _ in throw QuarkFSSaveError.refused(.linkInvalid) }),
            ("已转存，但没找到文件，请到网盘里看。", true, { .panFixture(in: $0.destination, []) }),
            ("已转存到夸克网盘", false, { .panFixture(in: $0.destination, ["01.mkv"]) })
        ]
        for (words, isImportant, end) in ends {
            let world = try await World(), gate = PanSaveGate<Void>()
            world.decisions = [.save]
            world.service.onSave = { await gate.wait(); return try end($0) }
            world.start()
            await gate.reached()
            world.center.resultsLeft()
            world.shown = []
            gate.open(())
            await world.center.work?.value
            #expect(world.notes == [words] && world.importantNotes == (isImportant ? [words] : []), "\(words)")
            #expect(world.center.opening == nil && world.app.steps.isEmpty)
        }
    }

    @Test func aSaveThatEndsBadlyWithoutItsPageIsAnnounced() async throws {
        for (error, words) in [(QuarkFSSaveError.refused(.linkInvalid), "没有转存，回到结果页可以看原因"), (.outcomeUnknown, "无法确认是否已保存，请到网盘查看")] {
            let world = try await World(), gate = PanSaveGate<Void>()
            world.decisions = [.save]
            world.service.onSave = { _ in await gate.wait(); throw error }
            world.start()
            await gate.reached()
            world.center.pageLeft(world.page)
            gate.open(())
            await world.center.work?.value
            #expect(world.notes == [words] && world.importantNotes == [words] && world.notice != nil)
        }
    }

    @Test func anotherPageThatLeavesChangesNothing() async throws {
        let world = try await World()
        world.decisions = [.save]
        world.center.pageLeft(.init(titleKey: "晴空物语", revision: 0))
        await world.save()
        #expect(world.notes.isEmpty && world.center.opening == nil && world.app.looks > 0)
    }

    @Test func nothingIsPlayedOverWhatTheUserOpenedMeanwhile() async throws {
        let world = try await World()
        world.decisions = [.save]
        world.service.onSave = { [world] in world.app.generation += 1; return .panFixture(in: $0.destination, ["01.mkv"]) }
        await world.save()
        #expect(world.card != nil && world.app.steps.isEmpty)
    }

    @Test func aFailedOpeningNeverTouchesTheSave() async throws {
        let world = try await World()
        world.decisions = [.save]
        world.service.onSave = { .panFixture(in: $0.destination, ["01.mkv"], refreshed: false) }
        await world.save()
        #expect(world.card?.message == VodPanSouSaveText.keptByAnotherReader && world.card?.isOpening == false && world.card?.videos.count == 1)
        #expect(world.app.steps.first == .refresh)
        world.app.isConnected = false
        world.center.play(0, of: world.url)
        #expect(world.card?.isOpening == true && world.card?.message == "已转存，正在打开…")
        await world.center.opening?.task.value
        #expect(world.card?.message == VodPanSouSaveText.connectionNeeded)
        world.app.isConnected = true
        world.app.listings = [[world.app.entry("%E5%89%A7%E9%9B%86/01.mkv")]]
        world.center.play(0, of: world.url)
        await world.center.opening?.task.value
        #expect(world.card?.message == "已转存到“夸克网盘/剧集”。" && world.app.opened != nil && world.service.saves == 1)
    }

    /// The window said that nothing will play and nothing will be closed. The list of saved files can still turn out complete.
    @Test func whatTheWindowCouldNotListIsNotPlayed() async throws {
        let world = try await World()
        world.service.onInspect = { _ in .panFixture(truncated: true) }
        world.app.hasDriveFileOpen = true
        world.app.listings = [[world.app.entry("%E5%89%A7%E9%9B%86/01.mkv")]]
        world.decisions = [.save]
        await world.save()
        #expect(world.reviews.map(\.notes) == [[VodPanSouSaveText.savesAllWithoutPlaying]])
        #expect(world.app.steps.isEmpty && world.card?.videos.count == 1 && world.card?.isOpening == false)
        world.center.play(0, of: world.url)
        await world.center.opening?.task.value
        #expect(world.app.opened?.index == 0)
    }

    @Test func eachEndOfAnOpeningHasItsWords() async throws {
        let failed = Result<QuarkFSDirectoryRefresh, any Error>.failure(QuarkFSSaveError.noAnswer)
        let ends: [(listing: [NetworkShareEntry]?, Result<QuarkFSDirectoryRefresh, any Error>?, String)] = [
            (nil, nil, VodPanSouSaveText.notThereYet), ([], failed, VodPanSouSaveText.notThereYet), ([], nil, VodPanSouSaveText.keptByAnotherReader),
            ([PanPlaybackFake().entry("%E5%89%A7%E9%9B%86/01.mkv", size: 0)], nil, VodPanSouSaveText.notPlayableYet)]
        for (listing, refresh, words) in ends {
            let world = try await World()
            world.app.listings = [listing]
            world.app.refreshes = refresh.map { [$0] } ?? []
            world.decisions = [.save]
            world.service.onSave = { .panFixture(in: $0.destination, ["01.mkv"], refreshed: false) }
            await world.save()
            #expect(world.card?.message == words && world.center.speech.text == words && world.app.opened == nil)
        }
    }

    /// A drive can take a minute to answer. Whoever has gone elsewhere by then must not have a player open over it.
    @Test func leavingThePageEndsTheSearchForTheVideo() async throws {
        let world = try await World(), gate = PanSaveGate<Void>()
        world.decisions = [.save]
        world.app.onPause = { _ in await gate.wait() }
        world.start()
        await gate.reached()
        #expect(world.card?.isOpening == true)
        let task = world.center.opening?.task, said = world.center.speech
        world.center.pageLeft(.init(titleKey: "星环战记", revision: 1))
        #expect(world.card?.isOpening == true, "that page was not here")
        world.center.pageLeft(world.page)
        #expect(world.card?.isOpening == false && world.card?.message == "已转存到“夸克网盘/剧集”。" && world.card?.videos.count == 1)
        world.app.listings = [[world.app.entry("%E5%89%A7%E9%9B%86/01.mkv")]]
        gate.open(())
        await task?.value
        #expect(world.app.opened == nil && world.center.speech == said && world.notes.isEmpty)
        world.appear()
        world.center.play(0, of: world.url)
        await world.center.opening?.task.value
        #expect(world.app.opened != nil)
    }

    @Test func aNewChoiceReplacesTheVideoThatIsStillLookedFor() async throws {
        let world = try await World(), gate = PanSaveGate<Void>()
        world.decisions = [.save]
        world.service.onSave = { .panFixture(in: $0.destination, ["1.mkv", "2.mkv"], listing: .truncated) }
        await world.save()
        world.app.listings = [[], [world.app.entry("%E5%89%A7%E9%9B%86/1.mkv"), world.app.entry("%E5%89%A7%E9%9B%86/2.mkv")]]
        world.app.onPause = { _ in await gate.wait() }
        world.center.play(0, of: world.url)
        let first = world.center.opening?.task
        await gate.reached()
        world.center.play(1, of: world.url)
        await world.center.opening?.task.value
        gate.open(()); await first?.value
        #expect(world.app.steps.filter { if case .open = $0 { true } else { false } }.count == 1 && world.app.opened?.index == 1)
        #expect(world.card?.isOpening == false)
    }

    @Test func theVideoThatWasGivenUpIsNotLookedForAnyMore() async throws {
        let world = try await World(), first = PanSaveGate<Void>(), second = PanSaveGate<Void>()
        world.decisions = [.save]
        world.service.onSave = { .panFixture(in: $0.destination, ["1.mkv", "2.mkv"], listing: .truncated) }
        await world.save()
        world.app.listings = [[]]
        world.app.onPause = { _ in await first.wait() }
        world.center.play(0, of: world.url)
        let given = world.center.opening?.task
        await first.reached()
        world.app.onPause = { _ in await second.wait() }
        world.center.play(1, of: world.url)
        let wanted = world.center.opening?.task
        await second.reached()
        world.app.listings = [[world.app.entry("%E5%89%A7%E9%9B%86/1.mkv"), world.app.entry("%E5%89%A7%E9%9B%86/2.mkv")]]
        let steps = world.app.steps
        first.open(()); await given?.value
        #expect(world.app.steps == steps && world.card?.isOpening == true)
        second.open(()); await wanted?.value
        #expect(world.app.opened?.index == 1 && world.card?.isOpening == false)
    }
    @Test func aVideoOfAnotherShareEndsTheSearchInTheFirstRow() async throws {
        let world = try await World(), gate = PanSaveGate<Void>()
        world.service.onSave = { .panFixture(in: $0.destination, ["1.mkv"], listing: .truncated) }
        for index in 0...1 { world.decisions = [.save]; await world.save(index) }
        world.app.listings = [[]]
        world.app.onPause = { _ in await gate.wait() }
        world.center.play(0, of: world.url)
        let first = world.center.opening?.task
        await gate.reached()
        #expect(world.card?.isOpening == true)
        world.app.listings = [[world.app.entry("%E5%89%A7%E9%9B%86/1.mkv")]]
        world.center.play(0, of: world.results[1].id)
        #expect(world.card?.isOpening == false && world.card?.message == VodPanSouSaveText.savedInPart)
        gate.open(()); await first?.value
        await world.center.opening?.task.value
        #expect(world.app.steps.filter { if case .open = $0 { true } else { false } }.count == 1)
    }
    @Test func aSaveThatEndsDoesNotReplaceTheVideoTheUserAskedFor() async throws {
        let world = try await World(), sent = PanSaveGate<Void>(), looking = PanSaveGate<Void>()
        world.decisions = [.save, .save]
        world.service.onSave = { .panFixture(in: $0.destination, ["1.mkv"], listing: .truncated) }
        await world.save()
        world.service.onSave = { await sent.wait(); return .panFixture(in: $0.destination, ["2.mkv"]) }
        world.start(1)
        await sent.reached()
        world.app.listings = [[]]
        world.app.onPause = { _ in await looking.wait() }
        world.center.play(0, of: world.url)
        await looking.reached()
        sent.open(())
        await world.center.work?.value
        #expect(world.center.opening?.url == world.url && world.card?.isOpening == true)
        world.app.listings = [[world.app.entry("%E5%89%A7%E9%9B%86/1.mkv"), world.app.entry("%E5%89%A7%E9%9B%86/2.mkv")]]
        looking.open(())
        await world.center.opening?.task.value
        #expect(world.app.opened?.urls.first?.hasSuffix("/1.mkv") == true && world.notes.isEmpty)
    }
    @Test func playingAgainLaterReadsTheFoldersOfTheServerAgain() async throws {
        let world = try await World()
        world.decisions = [.save]
        world.app.listings = [[world.app.entry("%E5%89%A7%E9%9B%86/01.mkv")]]
        await world.save()
        #expect(!world.app.steps.contains(.refresh) && world.app.opened != nil)
        world.app.steps = []
        world.center.play(0, of: world.url)
        await world.center.opening?.task.value
        #expect(world.app.steps.first == .refresh && world.app.opened != nil)
    }
    @Test func leavingTheCardStopsTheOpening() async throws {
        let world = try await World(), gate = PanSaveGate<Void>()
        world.decisions = [.save]
        world.app.onPause = { _ in await gate.wait() }
        world.start()
        await world.center.work?.value
        let opening = world.center.opening?.task
        await gate.reached()
        world.center.dismiss(world.url)
        world.app.listings = [[world.app.entry("%E5%89%A7%E9%9B%86/01.mkv")]]
        gate.open(()); await opening?.value
        #expect(world.stage == nil && world.app.opened == nil)
    }

    @Test func eachEndIsSpokenOnce() async throws {
        let world = try await World()
        world.decisions = [.save]
        world.app.listings = [[world.app.entry("%E5%89%A7%E9%9B%86/01.mkv")]]
        await world.save()
        #expect(world.center.speech == .init(number: 2, text: "已转存到“夸克网盘/剧集”。"))
        world.app.isConnected = false
        world.center.play(0, of: world.url)
        await world.center.opening?.task.value
        #expect(world.center.speech == .init(number: 3, text: VodPanSouSaveText.connectionNeeded))
        for (error, words) in [(QuarkFSSaveError.refused(.linkInvalid), "这个分享已经失效，没有存。"), (.outcomeUnknown, "无法确认是否已保存，请到网盘查看")] {
            let world = try await World()
            world.decisions = [.save]
            world.service.onSave = { _ in throw error }
            await world.save()
            #expect(world.center.speech == .init(number: 2, text: words))
        }
    }
    @Test func printingGivesNoLinkAndNoPasscodeAway() async throws {
        let world = try await World()
        world.service.onInspect = { if $0.extractionCode == nil { throw QuarkFSSaveError.refused(.passcodeRequired) }; return .panFixture() }
        world.passcodes = ["k7Qz"]; world.decisions = [.save]
        await world.save()
        #expect(world.service.saved.first?.share.extractionCode == "k7Qz")
        var text = String(describing: world.center!) + String(reflecting: world.center!)
        dump(world.center!, to: &text)
        for secret in ["k7Qz", "pan.quark.cn", "剧集"] { #expect(!text.contains(secret), "\(secret)") }
    }

    /// Fifty shares are kept, but never at the price of one that was saved.
    @Test func whatWasSavedIsNotForgotten() async throws {
        let world = try await World()
        world.decisions = [.save]
        await world.save()
        world.center.dismiss(world.url)
        world.service.onSave = { _ in throw QuarkFSSaveError.outcomeUnknown }
        world.decisions = [.save]
        await world.save(1)
        world.center.dismiss(world.results[1].id)
        // A share nothing became of. Its passcode was typed once.
        let idle = try #require(VodPanSouShare("https://pan.quark.cn/s/idle", extractionCode: nil))
        func lookAtIdle() async {
            world.center.start(.init(share: idle, title: "x", source: nil, sourceDate: nil, sizeBytes: nil, sizeText: nil, session: world.results[0].session), title: "x")
            await world.center.work?.value
        }
        world.service.onInspect = { if $0.extractionCode == nil { throw QuarkFSSaveError.refused(.passcodeRequired) }; return .panFixture() }
        world.passcodes = ["1234", "1234"]
        await lookAtIdle(); await lookAtIdle()
        #expect(world.passcodeWindows == [false])
        world.service.onStatus = { .panFixture(signedIn: false) }
        for number in 0..<VodPanSouSaveCenter.limit + 2 {
            let share = try #require(VodPanSouShare("https://pan.quark.cn/s/n\(number)", extractionCode: nil))
            world.center.start(.init(share: share, title: "x", source: nil, sourceDate: nil, sizeBytes: nil, sizeText: nil, session: world.results[0].session), title: "x")
            await world.center.work?.value
            world.center.dismiss(share.url)
        }
        world.service.onStatus = { .panFixture() }
        await lookAtIdle()
        #expect(world.passcodeWindows == [false, false], "what became of nothing is forgotten")
        world.service.onInspect = { _ in .panFixture() }
        await world.save()
        #expect(world.reviews.last?.warnings == ["这个分享刚才已经存到“夸克网盘/剧集”了。"])
        await world.save(1)
        #expect(world.reviews.last?.warnings == [VodPanSouSaveText.wasUncertain])
    }

    @Test func reviewUsesSingularForOneFileAndPluralForTwo() async throws {
        let cases: [(FlayerL10n.Language, String, String)] = [
            (.en, "1 file", "2 files"),
            (.de, "1 Datei", "2 Dateien"),
            (.es, "1 archivo", "2 archivos"),
            (.fr, "1 fichier", "2 fichiers"),
            (.ptBR, "1 arquivo", "2 arquivos"),
            (.ru, "Файлов: 1", "Файлов: 2"),
            (.zhHans, "1 个", "2 个"),
        ]
        for (language, oneExpected, twoExpected) in cases {
            let world = try await World()
            world.service.onInspect = { _ in .panFixture(fileCount: 1) }
            await FlayerL10n.$override.withValue(language) { await world.save() }
            #expect(world.reviews.last?.fileCount == oneExpected, "\(language) 1 file")
            world.service.onInspect = { _ in .panFixture(fileCount: 2) }
            await FlayerL10n.$override.withValue(language) { await world.save() }
            #expect(world.reviews.last?.fileCount == twoExpected, "\(language) 2 files")
        }
    }
}
