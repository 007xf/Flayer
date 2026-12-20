import Foundation
import SwiftUI
import Testing
@testable import Flayer

/// The rules of the smart-playlist window, and its controller on a library in a scratch folder (no session, no window, no network).
@Suite("Smart playlist window", .serialized)
@MainActor struct SmartPlaylistWindowTests {
    typealias Rules = SmartPlaylistWindowRules

    nonisolated private static let accountKey = String(repeating: "ab", count: 16)

    private func account(_ service: CloudService = .oneDrive, key: String = SmartPlaylistWindowTests.accountKey, name: String = "示例账号",  // l10n-ignore
                         state: CloudAccountState = .connected) -> CloudAccount {
        CloudAccount(id: key, service: service, displayName: name, state: state)
    }

    // MARK: Rules

    @Test func scopesListTheLocalFilesAndOnlyConnectedAccounts() {
        let accounts = [account(), account(.googleDrive, key: String(repeating: "cd", count: 16), name: "备用账号", state: .needsSignIn),  // l10n-ignore
                        account(.googleDrive, key: String(repeating: "ef", count: 16), name: "资料账号")]  // l10n-ignore
        let scopes = Rules.scopes(accounts: accounts, historyOn: true)
        #expect(scopes.map(\.title) == [FL("本机文件"), "OneDrive · 示例账号", "Google Drive · 资料账号"])  // l10n-ignore
        #expect(scopes[0].id == Rules.localScopeID && scopes[0].scope == .local)
        #expect(scopes[1].scope == .cloud(CloudAccountReference(service: .oneDrive, key: Self.accountKey)))
        #expect(Set(scopes.map(\.id)).count == scopes.count)
    }

    @Test func withTheHistoryOffOnlyTheLocalFilesAreListed() {
        #expect(Rules.scopes(accounts: [account()], historyOn: false).map(\.id) == [Rules.localScopeID])
    }

    @Test func theCountSaysWhetherThereIsMore() {
        #expect(Rules.countText(shown: 50, hasMore: false) == FL("已显示 \(50) 项"))
        #expect(Rules.countText(shown: 50, hasMore: true) == FL("已显示 \(50) 项，还有更多"))
        #expect(Rules.countText(shown: 50, hasMore: true) != Rules.countText(shown: 50, hasMore: false))
    }

    @Test func theHeaderHasASecondLineOnlyForLoadingAndActualCounts() {
        typealias Fixture = SmartPlaylistWindowFixture
        for data in [Fixture.noMatches, Fixture.failed, Fixture.historyOff] {
            #expect(data.results.countLine == nil)
        }
        #expect(SmartPlaylistWindowData.ResultsPhase.loading(skeleton: false).countLine == FL("正在载入…"))
        #expect(Fixture.loading.results.countLine == FL("正在载入…"))
        #expect(Fixture.results.results.countLine == Rules.countText(shown: 8, hasMore: true))
        #expect(Fixture.cloud.results.countLine == Rules.countText(shown: 2, hasMore: false))
    }

    @Test func aPaneOmitsTheRepeatedDatabaseMessageButKeepsReasonsAndStatusText() {
        for stage in [Rules.Stage.list, .page] {
            let error = Rules.errorCopy(.databaseUnavailable, stage: stage)
            #expect(error.title == FL("无法读取媒体库") && error.paneMessage == nil)
            #expect(error.actionTitle == FL("重试") && error.action == .retry)
            for cause in [SmartPlaylistError.privacyRestricted, .invalidScope, .corruptDefinition, .invalidPage] {
                let other = Rules.errorCopy(cause, stage: stage)
                #expect(other.paneMessage == other.message && !other.message.isEmpty)
            }
        }
        for stage in [Rules.Stage.more, .play, .remove] {
            let error = Rules.errorCopy(.databaseUnavailable, stage: stage)
            #expect(error.place == .status && error.message == FL("暂时无法读取媒体库。"))
        }
    }

    private static let allErrors: [SmartPlaylistError] = [
        .invalidName, .invalidRule, .invalidScope, .invalidPage, .staleCursor, .scopeChanged, .privacyRestricted,
        .duplicateName, .capacity, .notFound, .revisionConflict, .corruptDefinition, .databaseUnavailable, .cancelled,
    ]
    private static let allStages: [Rules.Stage] = [.list, .page, .more, .play, .remove]

    @Test func everyErrorHasADefinitePresentationInEveryStage() {
        #expect(Self.allErrors.count == 14)
        for error in Self.allErrors {
            for stage in Self.allStages {
                let shown = Rules.errorCopy(error, stage: stage)
                switch shown.place {
                case .silent:
                    #expect(error == .cancelled || error == .staleCursor, "\(error) in \(stage) is silent")
                case .pane:
                    #expect(!shown.message.isEmpty && shown.title?.isEmpty == false, "\(error) in \(stage) has no words")
                case .status:
                    #expect(!shown.message.isEmpty, "\(error) in \(stage) has no words")
                }
            }
        }
    }

    @Test func aReadFailureNeverReadsAsAnEmptyList() {
        // A pane error carries a title and an explanation; the window has no way to draw "nothing matches" from it.
        for stage in [Rules.Stage.list, .page] {
            let privacy = Rules.errorCopy(.privacyRestricted, stage: stage)
            #expect(privacy.place == .pane && privacy.title == FL("播放历史已关闭") && privacy.action == .none)
            let database = Rules.errorCopy(.databaseUnavailable, stage: stage)
            #expect(database.place == .pane && database.title == FL("无法读取媒体库") && database.action == .retry)
        }
        for stage in [Rules.Stage.more, .play, .remove] {
            let database = Rules.errorCopy(.databaseUnavailable, stage: stage)
            #expect(database.place == .status && database.message == FL("暂时无法读取媒体库。"))
        }
    }

    @Test func theTableOfTheWindowsErrorsIsAsSpecified() {
        let scope = Rules.errorCopy(.invalidScope, stage: .list)
        #expect(scope.title == FL("无法使用这个范围") && scope.action == .useLocalFiles && scope.resetsScope)
        let page = Rules.errorCopy(.invalidPage, stage: .page)
        #expect(page.place == .pane && page.message == FL("暂时无法载入结果。") && page.action == .retry)
        let stale = Rules.errorCopy(.staleCursor, stage: .more)
        #expect(stale.place == .silent && stale.refetchesFirstPage)
        let changed = Rules.errorCopy(.scopeChanged, stage: .page)
        #expect(changed.place == .status && changed.message == FL("这个网盘账号已断开，已切换到本机文件。") && changed.resetsScope)
        let gone = Rules.errorCopy(.notFound, stage: .page)
        #expect(gone.place == .status && gone.message == FL("这个智能列表已被删除。") && gone.reloadsLists)
        let item = Rules.errorCopy(.notFound, stage: .play)
        #expect(item.message == FL("这一项已不符合条件，或已从媒体库移除。列表已刷新。") && item.refetchesFirstPage && !item.reloadsLists)
        let conflict = Rules.errorCopy(.revisionConflict, stage: .remove)
        #expect(conflict.message == FL("这个智能列表刚刚被修改过。请重新载入后再改。") && conflict.reloadsLists)
        let corrupt = Rules.errorCopy(.corruptDefinition, stage: .page)
        #expect(corrupt.place == .pane && corrupt.title == FL("无法读取这个列表") && corrupt.action == .delete)
        #expect(Rules.errorCopy(.cancelled, stage: .page).place == .silent)
    }

    @Test func theNeighbourIsTheNextListElseThePreviousOne() {
        let lists = SmartPlaylistWindowFixture.summaries
        #expect(Rules.neighbour(after: lists[1].id, in: lists) == lists[2].id)
        #expect(Rules.neighbour(after: lists[2].id, in: lists) == lists[1].id)
        #expect(Rules.neighbour(after: lists[0].id, in: lists) == lists[1].id)
        #expect(Rules.neighbour(after: lists[0].id, in: [lists[0]]) == nil)
        #expect(Rules.neighbour(after: UUID(), in: lists) == nil)
    }

    @Test func theWindowIsNarrowBelowSixHundredAndFortyPoints() {
        #expect(Rules.isNarrow(width: 639))
        #expect(!Rules.isNarrow(width: 640))
        #expect(Rules.isNarrow(width: FlayerMetrics.utilitySmartPlaylistsMinimum.width))
        #expect(!Rules.isNarrow(width: FlayerMetrics.utilitySmartPlaylistsSize.width))
    }

    @Test func aSpokenDurationNamesTheUnits() {
        let spoken = Rules.spokenDuration(1450)
        #expect(spoken.contains("24") && spoken.contains("10"))
    }

    @Test func theFixturesAreWhatTheSurfacesNeed() {
        let results = SmartPlaylistWindowFixture.results
        #expect(results.summaries.count == 3 && results.selectedSummary?.name == "没看完的短片")  // l10n-ignore
        if case .rows(let rows, let more, _) = results.results { #expect(rows.count == 8 && more) } else { Issue.record("no rows") }
        #expect(results.forcedHover != nil && results.status != nil)
        #expect(SmartPlaylistWindowFixture.empty.summaries.isEmpty)
        #expect(!SmartPlaylistWindowFixture.historyOff.historyOn)
        if case .failed(let shown) = SmartPlaylistWindowFixture.historyOff.results { #expect(shown.title == FL("播放历史已关闭")) } else { Issue.record("no error") }
        #expect(SmartPlaylistWindowFixture.cloud.scopes.count == 2 && SmartPlaylistWindowFixture.cloud.scope != Rules.localScopeID)
    }

    // MARK: Controller

    /// A controller on a library in a scratch folder, with every seam recorded.
    @MainActor private final class Harness {
        let rig: HomeLibraryRig
        var history = true
        var accounts: [CloudAccount] = []
        var opened: [(url: URL, append: Bool)] = []
        var announced: [String] = []
        var confirmation = true
        var asked: [String] = []
        var onOpen: (() -> Void)?
        var controller: SmartPlaylistController!

        init(files: Int = 3) throws {
            rig = try HomeLibraryRig(label: "smart-window")
            for index in 0..<files { try rig.insert("时轨之门 \(index).mkv", daysAgo: Double(index), duration: 1200 + Double(index)) }  // l10n-ignore
            controller = SmartPlaylistController(
                // The session's factory lowers the privacy to history-off when the history setting is off; this stands in for it.
                makeService: { [unowned self] scope, access in
                    try SmartPlaylistService(library: rig.library, scope: scope, current: {
                        guard let selected = access() else { return nil }
                        return SmartPlaylistAccess(scope: selected.scope, privacy: self.history ? selected.privacy : .historyOff, generation: selected.generation)
                    })
                },
                accounts: { [unowned self] in self.accounts }, historyOn: { [unowned self] in self.history },
                openMedia: { [unowned self] url, append in self.opened.append((url, append)); self.onOpen?() },
                confirmRemoval: { [unowned self] name, done in self.asked.append(name); done(self.confirmation) },
                sleep: { _ in }, announce: { [unowned self] in self.announced.append($0) })
        }

        func finish() { controller.stop(); rig.finish() }

        @discardableResult
        func save(_ name: String, _ rule: SmartPlaylistRule = .durationAtLeast(seconds: 1)) throws -> SmartPlaylistSummary {
            try #require(controller.service).save(name: name, rule: rule)
        }

        /// Saves a list and waits until the controller has handled the change and read the first page.
        @discardableResult
        func saveAndSettle(_ name: String) async throws -> SmartPlaylistSummary {
            var saved: SmartPlaylistSummary?
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                controller.onHandledChange = { [unowned self] in controller.onHandledChange = nil; continuation.resume() }
                saved = try? save(name)
            }
            await controller.waitForPage()
            return try #require(saved)
        }
    }

    private func rows(_ controller: SmartPlaylistController) -> [SmartPlaylistMatch] {
        if case .rows(let rows, _, _) = controller.data.results { return rows }
        return []
    }

    @Test func aListSavedWhileTheWindowIsOpenAppearsAndShowsItsFirstPage() async throws {
        let harness = try Harness()
        defer { harness.finish() }
        harness.controller.start()
        #expect(harness.controller.data.summaries.isEmpty)
        #expect(harness.controller.data.results == .empty)
        let saved = try await harness.saveAndSettle("没看完的短片")  // l10n-ignore
        #expect(harness.controller.data.summaries == [saved])
        #expect(harness.controller.data.selected == saved.id)
        #expect(rows(harness.controller).count == 3)
        #expect(harness.announced.last == Rules.countText(shown: 3, hasMore: false))
    }

    @Test func theGenerationRisesAndTheResultsGoWhenTheScopeOrTheHistoryChange() async throws {
        let harness = try Harness()
        defer { harness.finish() }
        harness.controller.start()
        try await harness.saveAndSettle("没看完的短片")  // l10n-ignore
        let local = harness.controller.generation
        #expect(rows(harness.controller).count == 3)

        harness.accounts = [account()]
        harness.controller.refreshEnvironment()
        let withAccount = harness.controller.generation
        #expect(withAccount > local, "a new account is a new generation")
        await harness.controller.waitForPage()
        #expect(harness.controller.data.scopes.count == 2)

        let cloud = try #require(harness.controller.data.scopes.last)
        harness.controller.selectScope(cloud.id)
        #expect(harness.controller.generation > withAccount)
        #expect(harness.controller.data.scope == cloud.id)
        #expect(harness.controller.data.summaries.isEmpty && rows(harness.controller).isEmpty)
        #expect(harness.controller.access.scope == cloud.scope && harness.controller.access.generation == harness.controller.generation)

        let before = harness.controller.generation
        harness.history = false
        harness.controller.refreshEnvironment()
        #expect(harness.controller.generation > before, "the history setting is a new generation")
        #expect(harness.controller.data.scope == Rules.localScopeID, "with the history off only the local files remain")
        #expect(harness.controller.data.scopes.map(\.id) == [Rules.localScopeID] && !harness.controller.data.historyOn)
        #expect(harness.controller.data.status == nil, "the history is the reason, not a disconnected account")
        await harness.controller.waitForPage()
        // The local list is read again. With the history off the library only shows files under a known folder, and the rig's files
        // have none, so the page settles empty (the point is that it settled and the list stays).
        #expect(harness.controller.data.results == .empty, "\(harness.controller.data.results)")
        #expect(harness.controller.data.summaries.count == 1 && harness.controller.data.selected == harness.controller.data.summaries.first?.id)
    }

    @Test func anAccountThatDisconnectsSendsTheWindowBackToTheLocalFilesWithAWord() async throws {
        let harness = try Harness()
        defer { harness.finish() }
        harness.accounts = [account()]
        harness.controller.start()
        harness.controller.refreshEnvironment()
        let cloud = try #require(harness.controller.data.scopes.last)
        #expect(cloud.id != Rules.localScopeID)
        harness.controller.selectScope(cloud.id)
        harness.accounts = []
        harness.controller.refreshEnvironment()
        #expect(harness.controller.data.scope == Rules.localScopeID)
        #expect(harness.controller.data.status == FL("这个网盘账号已断开，已切换到本机文件。"))
    }

    @Test func aStaleCursorReadsTheFirstPageAgainAndTheSecondTimeSaysSo() async throws {
        let harness = try Harness(files: 51)
        defer { harness.finish() }
        harness.controller.start()
        try await harness.saveAndSettle("全部")  // l10n-ignore
        guard case .rows(let first, let more, _) = harness.controller.data.results else { Issue.record("no rows"); return }
        #expect(first.count == 50 && more)
        harness.controller.loadMore()
        await harness.controller.waitForPage()
        #expect(rows(harness.controller).count == 51)

        harness.controller.apply(SmartPlaylistError.staleCursor, stage: .more)
        await harness.controller.waitForPage()
        #expect(rows(harness.controller).count == 50, "the first page again")
        #expect(harness.controller.data.status == nil)
        harness.controller.apply(SmartPlaylistError.staleCursor, stage: .more)
        #expect(harness.controller.data.status == FL("列表内容刚刚有变化，已重新载入。"))
        await harness.controller.waitForPage()
    }

    @Test func moreRowsAreAppendedWithoutRepeats() async throws {
        let harness = try Harness(files: 60)
        defer { harness.finish() }
        harness.controller.start()
        try await harness.saveAndSettle("全部")  // l10n-ignore
        harness.controller.loadMore()
        if case .rows(_, _, let loading) = harness.controller.data.results { #expect(loading) } else { Issue.record("no rows") }
        await harness.controller.waitForPage()
        let all = rows(harness.controller)
        #expect(all.count == 60 && Set(all.map(\.id)).count == 60)
        if case .rows(_, let more, let loading) = harness.controller.data.results { #expect(!more && !loading) }
    }

    @Test func playingAndQueueingOpenTheSourceOfTheRow() async throws {
        let harness = try Harness()
        defer { harness.finish() }
        harness.controller.start()
        try await harness.saveAndSettle("没看完的短片")  // l10n-ignore
        let match = try #require(rows(harness.controller).first)
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            harness.onOpen = { harness.onOpen = nil; continuation.resume() }
            harness.controller.play(match.id)
        }
        #expect(harness.opened.count == 1 && harness.opened[0].append == false && harness.opened[0].url.isFileURL)
        #expect(harness.controller.data.status == FL("正在打开：\(match.title)"))
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            harness.onOpen = { harness.onOpen = nil; continuation.resume() }
            harness.controller.enqueue(match.id)
        }
        #expect(harness.opened.count == 2 && harness.opened[1].append && harness.opened[1].url == harness.opened[0].url)
        #expect(harness.controller.data.status == FL("已加入播放列表：\(match.title)"))
    }

    @Test func removingAskedFirstAndSelectsTheNeighbour() async throws {
        let harness = try Harness()
        defer { harness.finish() }
        harness.controller.start()
        let first = try await harness.saveAndSettle("甲")  // l10n-ignore
        let second = try await harness.saveAndSettle("乙")  // l10n-ignore
        harness.controller.selectList(first.id)
        await harness.controller.waitForPage()

        harness.confirmation = false
        harness.controller.remove(first.id)
        #expect(harness.asked == ["甲"] && harness.controller.data.summaries.count == 2, "a refusal removes nothing")  // l10n-ignore

        harness.confirmation = true
        harness.controller.remove(first.id)
        #expect(harness.controller.data.summaries == [second])
        #expect(harness.controller.data.selected == second.id)
        await harness.controller.waitForPage()
        harness.controller.remove(second.id)
        #expect(harness.controller.data.summaries.isEmpty && harness.controller.data.selected == nil)
        #expect(harness.controller.data.results == .empty)
    }

    @Test func theConditionFormSavesAndTheNewListIsSelected() async throws {
        let harness = try Harness()
        defer { harness.finish() }
        harness.controller.start()
        harness.controller.newList()
        let form = try #require(harness.controller.editor)
        var draft = form.data.draft
        draft.name = "晚上看的短片"  // l10n-ignore
        form.edit(draft)
        // The service tells the window about the new list once more; wait for that hint so no read is cancelled under the test.
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            harness.controller.onHandledChange = { [unowned harness] in harness.controller.onHandledChange = nil; continuation.resume() }
            form.save()
        }
        #expect(harness.controller.editor == nil)
        let list = try #require(harness.controller.data.summaries.first)
        #expect(list.name == "晚上看的短片" && harness.controller.data.selected == list.id)  // l10n-ignore
        await harness.controller.waitForPage()
        #expect(rows(harness.controller).count == 3)

        harness.controller.edit(list.id)
        #expect(harness.controller.editor?.data.draft.name == "晚上看的短片")  // l10n-ignore
        harness.controller.editor?.cancel()
        #expect(harness.controller.editor == nil)
    }

    @Test func withTheHistoryOffNothingCanBeCreatedOrEdited() async throws {
        let harness = try Harness()
        defer { harness.finish() }
        harness.controller.start()
        // A rule on the viewing record (a plain duration rule would still show with the history off).
        let list = try harness.save("没看完的短片", .all([.watch(.unwatched)]))  // l10n-ignore
        harness.controller.reloadLists()
        await harness.controller.waitForPage()
        harness.history = false
        harness.controller.refreshEnvironment()
        harness.controller.newList()
        harness.controller.edit(list.id)
        #expect(harness.controller.editor == nil)
        await harness.controller.waitForPage()
        // The list that needs the viewing record cannot be shown; it is an error, not an empty list.
        if case .failed(let shown) = harness.controller.data.results { #expect(shown.title == FL("播放历史已关闭")) } else { Issue.record("expected the privacy error: \(harness.controller.data.results)") }
    }

    @Test func aRetryStartsFromTheLoadingPhase() async throws {
        let harness = try Harness()
        defer { harness.finish() }
        harness.controller.start()
        try await harness.saveAndSettle("没看完的短片")  // l10n-ignore
        harness.controller.retry()
        // The page has not arrived yet (nothing has run since the call): the window is in its loading phase.
        if case .loading = harness.controller.data.results {} else { Issue.record("expected the loading phase") }
        await harness.controller.waitForPage()
        #expect(rows(harness.controller).count == 3)
    }
    /// Spec 4.5 item 6 / objection 4: the stable address a cloud scope returns reaches the drive registry through the plain URL open.
    @Test func aCloudAddressIsOwnedByItsDriveSoThePlainURLOpenReachesIt() {
        struct Tokens: CloudAccessTokenProviding {
            func accessToken() async throws -> String { "fixture" }
            func accessToken(replacing rejected: String) async throws -> String { "fixture" }
        }
        let address = CloudDriveAddress(service: .oneDrive, accountKey: Self.accountKey)
        let provider = CloudOneDriveProvider(accountKey: Self.accountKey, displayName: "OneDrive",  // l10n-ignore
                                             client: CloudHTTPClient(service: .oneDrive, tokens: Tokens()))
        let registry = RemoteDriveRegistry()
        registry.setProviders([provider], for: RemoteDriveGroup("smart-playlist-window-test"))
        let url = address.url(itemID: "item-1", name: "雾港的回声.mkv")  // l10n-ignore
        #expect(!url.isFileURL)
        #expect(registry.driveID(of: url) == address.driveID, "the player marks the item with its drive from the URL alone")
        #expect(registry.driveID(of: URL(fileURLWithPath: "/tmp/雾港的回声.mkv")) == nil)  // l10n-ignore
    }

    @Test func theFixturesArePlainValues() {
        // Static plain values. That a built surface creates no back-end object is pinned by LocalToolsFixtureTests.
        let data = SmartPlaylistWindowFixture.results
        // The state the render list names (spec 11.1): three lists with the first selected, eight rows with more to load, one hovered.
        #expect(data.summaries.count == 3 && data.selected == data.summaries.first?.id)
        if case .rows(let rows, let hasMore, let loadingMore) = data.results {
            #expect(rows.count == 8 && hasMore && !loadingMore)
            #expect(data.forcedHover.map { id in rows.contains { $0.id == id } } == true)
        } else { Issue.record("expected rows") }
        #expect(data.status != nil)
        #expect(data.scopes.contains { $0.id == Rules.localScopeID })
    }

    @Test func stoppingControllerPreventsPendingRemovalConfirmationAndDoubleRemovalAsk() async throws {
        let rig = try HomeLibraryRig(label: "smart-stop-guard")
        defer { rig.finish() }
        var confirmCallbacks: [(Bool) -> Void] = []
        var opened: [URL] = []
        let controller = SmartPlaylistController(
            makeService: { scope, access in
                try SmartPlaylistService(library: rig.library, scope: scope, current: access)
            },
            accounts: { [] }, historyOn: { true },
            openMedia: { url, _ in opened.append(url) },
            confirmRemoval: { _, done in confirmCallbacks.append(done) },
            sleep: { _ in }, announce: { _ in }
        )
        controller.start()
        let saved = try #require(controller.service).save(name: "晴空物语", rule: .durationAtLeast(seconds: 1)) // l10n-ignore
        controller.reloadLists()
        await controller.waitForPage()
        let beforeGen = controller.generation

        controller.remove(saved.id)
        controller.remove(saved.id)
        #expect(confirmCallbacks.count == 1, "double-clicking Delete must not present a second confirmation sheet")

        controller.stop()
        #expect(controller.generation > beforeGen, "stop() bumps generation to drop in-flight async work")
        confirmCallbacks[0](true)
        #expect(try #require(controller.service).list().contains { $0.id == saved.id }, "confirming after stop() must not delete the list")
        #expect(opened.isEmpty)
    }

    @Test func spokenDurationUsesAppLanguageLocale() {
        let zh = FlayerL10n.$override.withValue(.zhHans) { Rules.spokenDuration(1450) }
        let en = FlayerL10n.$override.withValue(.en) { Rules.spokenDuration(1450) }
        let de = FlayerL10n.$override.withValue(.de) { Rules.spokenDuration(1450) }
        #expect(!zh.isEmpty && !en.isEmpty && !de.isEmpty)
        #expect(Set([zh, en, de]).count == 3, "cached formatter must follow FlayerL10n.locale per language")
    }

    @Test func utilityWindowCloseRemovesObserverAndCallsOnClose() {
        let beforeObservers = FlayerUtilityWindows.activeCloseObserverCount
        let windowID = "test-observer-cleanup-\(UUID().uuidString)"
        var closedCount = 0
        FlayerUtilityWindows.present(id: windowID, title: "Test", size: NSSize(width: 240, height: 180), parent: nil, onClose: {
            closedCount += 1
        }) {
            Text(verbatim: "时轨之门") // l10n-ignore
        }
        #expect(FlayerUtilityWindows.activeCloseObserverCount == beforeObservers + 1)
        FlayerUtilityWindows.close(id: windowID)
        #expect(closedCount == 1)
        #expect(FlayerUtilityWindows.activeCloseObserverCount == beforeObservers, "closing a utility window must remove its willClose observer")
    }
}
