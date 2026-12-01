import AppKit
import Foundation
import Testing
@testable import Flayer

/// The interface of the external-link question, the remembered sources in Settings and Flayer's own update check. Everything is
/// injected: the checker's transport and clock, the preferences on a temporary file, the dialog's presenter. No request is made.
@MainActor
@Suite("Link and update interface", .serialized)
struct FlayerLinkUpdateInterfaceTests {
    typealias Decision = FlayerExternalOpenService.Decision
    typealias Request = FlayerExternalOpenService.PendingRequest

    // MARK: Helpers

    private func request(_ address: String) throws -> Request {
        let url = try #require(URL(string: address))
        return try #require(Request(target: url))
    }

    nonisolated private static let page = "https://github.com/007xf/Flayer/releases/tag/v0.3.2"

    nonisolated private static func reply(tag: String = "v0.3.2", body: String? = "First line\n- second line") -> FlayerUpdateChecker.Response {
        struct Payload: Encodable { let tag_name: String; let html_url: String; let published_at: String; let body: String? }
        let data = try! JSONEncoder().encode(Payload(tag_name: tag, html_url: page, published_at: "2026-01-01T00:00:00Z", body: body))
        return .init(statusCode: 200, data: data)
    }

    /// Replies from a list, in order, and counts the requests.
    private actor Script {
        private var replies: [Result<FlayerUpdateChecker.Response, FlayerUpdateChecker.Failure>]
        private(set) var calls = 0
        init(_ replies: [Result<FlayerUpdateChecker.Response, FlayerUpdateChecker.Failure>]) { self.replies = replies }
        func send() throws -> FlayerUpdateChecker.Response {
            calls += 1
            guard !replies.isEmpty else { throw FlayerUpdateChecker.Failure.offline }
            return try replies.removeFirst().get()
        }
    }

    /// Holds a request until the test lets it go.
    private actor Gate {
        private var isOpen = false
        private var waiter: CheckedContinuation<Void, Never>?
        func wait() async {
            if isOpen { return }
            await withCheckedContinuation { waiter = $0 }
        }
        func open() { isOpen = true; waiter?.resume(); waiter = nil }
    }

    private final class Counter: @unchecked Sendable {
        private let lock = NSLock()
        private var stored: [Date] = []
        func add(_ date: Date) { lock.lock(); stored.append(date); lock.unlock() }
        var dates: [Date] { lock.lock(); defer { lock.unlock() }; return stored }
    }

    private func checker(running: String = "0.3.1", snapshot: Bool = false, uiTest: Bool = false,
                         schedule: FlayerUpdateChecker.Schedule = .init(automaticEnabled: true, lastCheck: nil, lastAnnouncedVersion: nil),
                         announcements: Counter = Counter(),
                         transport: @escaping FlayerUpdateChecker.Transport) -> FlayerUpdateChecker {
        FlayerUpdateChecker(runningVersion: running, readSchedule: { schedule }, recordCheck: { _ in }, recordAnnouncement: { _ in announcements.add(Date()) },
                            clock: { Date(timeIntervalSince1970: 1_800_000_000) }, isUITest: { uiTest }, isSnapshot: { snapshot }, transport: transport)
    }

    private func scripted(_ replies: [Result<FlayerUpdateChecker.Response, FlayerUpdateChecker.Failure>]) -> (FlayerUpdateChecker, Script) {
        let script = Script(replies)
        return (checker { _, _ in try await script.send() }, script)
    }

    private func release(notes: String = "") throws -> FlayerUpdateChecker.Release {
        let url = try #require(URL(string: Self.page))
        return try #require(FlayerUpdateChecker.Release(version: "v0.3.2", pageURL: url, publishedAt: Date(timeIntervalSince1970: 1_767_225_600), notes: notes))
    }

    // MARK: The question

    @Test func theButtonsMapToTheirDecisionsAndTheRememberButtonNeedsAHost() throws {
        let web = FlayerExternalLinkDialog.choices(for: try request("https://media.example.invalid/live"))
        #expect(web.map(\.decision) == [.cancel, .openAndRememberSource, .openOnce])
        #expect(web.map(\.title) == [FlayerExternalOpenService.Labels.cancel, FlayerExternalOpenService.Labels.openAndRemember,
                                     FlayerExternalOpenService.Labels.openOnce])
        #expect(web.filter(\.isDefault).map(\.decision) == [.openOnce], "Return opens once")
        #expect(web.filter(\.isCancel).map(\.decision) == [.cancel], "Escape cancels")
        #expect(web.first { $0.decision == .openOnce }?.style == .prominent)

        for address in ["file:///Volumes/Media/Movies/a.mkv", "rtsp://camera.example.invalid/stream"] {
            let choices = FlayerExternalLinkDialog.choices(for: try request(address))
            #expect(choices.map(\.decision) == [.cancel, .openOnce], "\(address): nothing to remember")
        }
    }

    @Test func theDialogShowsTheSourceTheWholeTargetAndWhatRememberingDoes() throws {
        let web = try request("https://media.example.invalid/live?x=1")
        #expect(web.sourceLabel == "media.example.invalid")
        #expect(FlayerExternalLinkDialog.targetText(for: web) == "https://media.example.invalid/live?x=1")
        #expect(FlayerExternalLinkDialog.rememberNote(host: "media.example.invalid").contains("media.example.invalid"))

        let file = try request("file:///Volumes/Media/Movies/Alpine%20Trail.mkv")
        #expect(file.sourceLabel == FL("本地文件"))
        #expect(FlayerExternalLinkDialog.targetText(for: file) == "/Volumes/Media/Movies/Alpine Trail.mkv")
        #expect(!FlayerExternalLinkDialog.originNote.isEmpty)
    }

    @Test func aVeryLongAddressIsCutInTheMiddleAndKeepsBothEnds() throws {
        let address = "https://cdn.example.invalid/" + String(repeating: "segment/", count: 40) + "master.m3u8?token=abcdef0123456789"
        let font = FlayerFit.nsFont(.surfaceBody, scale: 1)
        let shown = FlayerFit.middleTruncated(address, font: font, width: 300, maxLines: FlayerLinkTargetText.maxLines)
        #expect(shown.count < address.count && shown.contains("\u{2026}"))
        #expect(shown.hasPrefix("https://cdn.example.invalid/") && shown.hasSuffix("token=abcdef0123456789"))
        #expect(FlayerFit.middleTruncated("https://media.example.invalid/a", font: font, width: 300, maxLines: 2) == "https://media.example.invalid/a")
    }

    @Test func aDialogThatEndsWithoutAButtonCountsAsCancel() async throws {
        let confirmer = FlayerLinkConfirmer(presenter: { window, request in
            // The real dialog on a stand-alone panel whose window is closed at once: the way a closed sheet ends.
            await FlayerLinkConfirmer.run(window: nil, request: request, presented: { $0.close() })
        })
        confirmer.attach(window: nil)
        #expect(await confirmer.confirm(try request("https://media.example.invalid/live")) == .cancel)
    }

    @Test(arguments: [Decision.openOnce, .openAndRememberSource, .cancel])
    func theConfirmerReturnsWhatTheDialogAnswersAndHandsItTheWindow(_ answer: Decision) async throws {
        let window = NSWindow()
        var shown: [(NSWindow?, Request)] = []
        let confirmer = FlayerLinkConfirmer(presenter: { window, request in shown.append((window, request)); return answer })
        confirmer.attach(window: window)
        let pending = try request("https://media.example.invalid/live")
        #expect(await confirmer.confirm(pending) == answer)
        #expect(shown.count == 1 && shown[0].0 === window && shown[0].1 == pending)
    }

    @Test func aDismissedDialogWithoutAnAnswerIsCancel() async throws {
        let confirmer = FlayerLinkConfirmer(presenter: { _, _ in nil })
        confirmer.attach(window: nil)
        #expect(await confirmer.confirm(try request("https://media.example.invalid/live")) == .cancel)
    }

    @Test func aLinkThatLaunchedTheAppWaitsForTheWindowInsteadOfBeingDropped() async throws {
        let window = NSWindow()
        var shown: [NSWindow?] = []
        let confirmer = FlayerLinkConfirmer(presenter: { window, _ in shown.append(window); return .openOnce })
        var opened: [FlayerOpenRequest.Source] = []
        let service = FlayerExternalOpenService(open: { opened.append($0.source) })
        service.confirmer = { await confirmer.confirm($0) }

        // The launch drain: the link is handed over before the window exists.
        let task = service.enqueue([try #require(URL(string: "flayer://open?url=https%3A%2F%2Fmedia.example.invalid%2Flive"))])
        while confirmer.waitingCount == 0 { await Task.yield() }
        #expect(shown.isEmpty && opened.isEmpty, "nothing is shown or opened without a window")

        confirmer.attach(window: window)
        await task.value
        #expect(shown.count == 1 && shown[0] === window)
        #expect(opened.count == 1)
        #expect(confirmer.waitingCount == 0)
    }

    @Test func aCancelledQuestionStopsWaitingAndAnswersCancel() async throws {
        var shown = 0
        let confirmer = FlayerLinkConfirmer(presenter: { _, _ in shown += 1; return .openOnce })
        let pending = try request("https://media.example.invalid/live")
        let task = Task { @MainActor in await confirmer.confirm(pending) }
        while confirmer.waitingCount == 0 { await Task.yield() }
        task.cancel()
        #expect(await task.value == .cancel)
        #expect(confirmer.waitingCount == 0 && shown == 0)
    }

    @Test func installingSetsTheAppWideConfirmerOnce() {
        let before = FlayerExternalOpenService.defaultConfirmer
        defer { FlayerExternalOpenService.defaultConfirmer = before }
        FlayerExternalOpenService.defaultConfirmer = nil
        _ = FlayerLinkConfirmer.install()
        #expect(FlayerExternalOpenService.defaultConfirmer != nil)
    }

    @Test func theLaunchSequenceInstallsTheConfirmerBeforeTheDrainAndAttachesTheWindowForIt() async throws {
        let before = FlayerExternalOpenService.defaultConfirmer
        defer { FlayerExternalOpenService.defaultConfirmer = before }
        FlayerExternalOpenService.defaultConfirmer = nil
        let window = NSWindow()
        var shown: [NSWindow?] = []
        let launch = FlayerLinkLaunch.begin(presenter: { window, _ in shown.append(window); return .openOnce })
        #expect(FlayerExternalOpenService.defaultConfirmer != nil, "installed before anything is drained")

        var opened = 0
        let service = FlayerExternalOpenService(open: { _ in opened += 1 })   // no confirmer of its own: the default one asks
        var installedAtDrain = false
        let task = launch.finish(window: window) { () -> Task<Void, Never> in
            installedAtDrain = FlayerExternalOpenService.defaultConfirmer != nil
            return service.enqueue([URL(string: "flayer://open?url=https%3A%2F%2Fmedia.example.invalid%2Flive")!])
        }
        await task.value
        #expect(installedAtDrain)
        #expect(shown.count == 1 && shown[0] === window, "the link reached the presenter with the player window")
        #expect(opened == 1)
    }

    // MARK: Remembered sources

    private func withStore(_ json: String = "{}", _ test: (FlayerPreferencesStore) throws -> Void) throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("Flayer-LinkUpdate-" + UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appendingPathComponent("preferences.json")
        try Data(json.utf8).write(to: file)
        try test(FlayerPreferencesStore(fileURL: file, mediaServerTokens: MemoryMediaServerTokenStore([:]), endMediaServerSession: { _, _, _ in }))
    }

    @Test func theSettingsListFollowsTheStoredHostsAndClearsThem() throws {
        try withStore { store in
            #expect(ExternalLinkSourcesRows.content(for: store.value.rememberedLinkHosts) == .empty(text: ExternalLinkSourcesRows.emptyText))
            #expect(!ExternalLinkSourcesRows.emptyText.isEmpty)
            #expect(!ExternalLinkSourcesRows.content(for: []).canClear, "the clear button is disabled while the list is empty")
            #expect(!ExternalLinkSourcesRows.isClearEnabled(for: store.value.rememberedLinkHosts))

            store.rememberLinkHost("Media.example.invalid")
            store.rememberLinkHost("cdn.example.invalid")
            let content = ExternalLinkSourcesRows.content(for: store.value.rememberedLinkHosts)
            #expect(content == .hosts(["cdn.example.invalid", "media.example.invalid"]))
            #expect(content.canClear && ExternalLinkSourcesRows.isClearEnabled(for: store.value.rememberedLinkHosts))

            store.clearRememberedLinkHosts()
            #expect(ExternalLinkSourcesRows.content(for: store.value.rememberedLinkHosts) == .empty(text: ExternalLinkSourcesRows.emptyText))
        }
    }

    @Test func theSettingsHeadingsAreTheBackEndLabels() {
        #expect(FlayerExternalOpenService.Labels.rememberedSources == FL("已记住的链接来源"))
        #expect(FlayerExternalOpenService.Labels.clearRemembered == FL("清除已记住的来源"))
    }

    // MARK: Update rows

    @Test func eachUpdateResultMapsToItsTextToneAndActions() throws {
        let newer = try release(notes: "## What is new\n- First\n\n* Second\n> Third\nFourth\nFifth")
        let upToDate = try #require(FlayerUpdateLine(phase: .finished(.upToDate), runningVersion: "0.3.1"))
        #expect(upToDate.text == FlayerUpdateChecker.Result.upToDate.message && upToDate.tone == .success)
        #expect(upToDate.caption == FL("当前版本 0.3.1") && upToDate.release == nil)

        let available = try #require(FlayerUpdateLine(phase: .finished(.newerAvailable(newer)), runningVersion: "0.3.1"))
        #expect(available.text == FlayerUpdateChecker.Result.newerAvailable(newer).message && available.text.contains("0.3.2"))
        #expect(available.release == newer && available.tone == .newer)
        #expect(available.caption?.contains(FlayerUpdateLine.date(newer.publishedAt)) == true)
        #expect(available.notes == ["First", "Second", "Third", "Fourth"], "the first four lines, markers removed, the heading skipped")

        for failure in [FlayerUpdateChecker.Failure.offline, .rateLimited, .repositoryUnavailable, .invalidResponse, .responseTooLarge, .invalidRunningVersion, .disabled] {
            let line = try #require(FlayerUpdateLine(phase: .finished(.couldNotCheck(failure)), runningVersion: "0.3.1"))
            #expect(line.text == failure.message && line.tone == .failure && line.release == nil && line.notes.isEmpty, "\(failure)")
        }

        let none = try #require(FlayerUpdateLine(phase: .finished(.couldNotCheck(.noPublicRelease)), runningVersion: "0.3.1"))
        #expect(none.text == FlayerUpdateChecker.Failure.noPublicRelease.message)
        #expect(none.tone == .quiet && none.symbol == "info.circle", "a plain statement, not a warning")

        #expect(FlayerUpdateLine(phase: .idle, runningVersion: "0.3.1") == nil)
        let checking = try #require(FlayerUpdateLine(phase: .checking, runningVersion: "0.3.1"))
        #expect(checking.text == FlayerUpdateChecker.Labels.checking && checking.showsProgress)
    }

    @Test func releaseNotesAreCutToFourShortLines() {
        let long = String(repeating: "x", count: 400)
        let lines = FlayerUpdateLine.noteLines("\n\n# Title\n\(long)\n- a\n- b\n- c")
        #expect(lines.count == FlayerUpdateLine.noteLineLimit)
        #expect(lines[0].count == FlayerUpdateLine.noteCharacterLimit + 1 && lines[0].hasSuffix("…"), "the heading line is skipped")
        #expect(lines.dropFirst() == ["a", "b", "c"])
        #expect(FlayerUpdateLine.noteLines("   \n\n").isEmpty)
    }

    @Test func theLastCheckLineSaysWhenOrThatThereWasNone() {
        #expect(FlayerUpdateLine.lastCheckText(nil) == FL("尚未检查"))
        let date = Date(timeIntervalSince1970: 1_767_139_200)
        #expect(FlayerUpdateLine.lastCheckText(date).contains(FlayerFileFacts.date(date)))
    }

    @Test func aManualCheckShowsProgressThenTheResultAndOpensThePageInTheBrowser() async throws {
        let gate = Gate()
        let calls = Counter()
        let transport: FlayerUpdateChecker.Transport = { _, _ in
            calls.add(Date())
            await gate.wait()
            return Self.reply()
        }
        var opened: [URL] = []
        let model = FlayerUpdateStatusModel(checker: checker(transport: transport), runningVersion: "0.3.1", openPage: { opened.append($0) })
        #expect(model.line == nil && !model.isChecking, "nothing is shown before the first check")

        let first = Task { @MainActor in await model.check() }
        while model.phase != .checking { await Task.yield() }
        #expect(model.isChecking && model.line?.showsProgress == true)
        await model.check()   // a second request while one runs does nothing
        #expect(model.phase == .checking)

        await gate.open()
        await first.value
        #expect(calls.dates.count == 1)
        #expect(!model.isChecking)
        guard case .finished(.newerAvailable(let release)) = model.phase else { Issue.record("expected a newer release, got \(model.phase)"); return }
        #expect(release.version == "0.3.2")
        let line = try #require(model.line)
        #expect(line.release == release && line.notes == ["First line", "second line"])

        model.openReleasePage(release)
        #expect(opened == [release.pageURL])
    }

    @Test func offlineAndMissingReleasesAreStatusLinesNotAlerts() async throws {
        let (offlineChecker, _) = scripted([.failure(.offline)])
        let offline = FlayerUpdateStatusModel(checker: offlineChecker, runningVersion: "0.3.1")
        await offline.check()
        #expect(offline.line?.text == FlayerUpdateChecker.Failure.offline.message)

        let (missingChecker, _) = scripted([.success(.init(statusCode: 404))])
        let missing = FlayerUpdateStatusModel(checker: missingChecker, runningVersion: "0.3.1")
        await missing.check()
        #expect(missing.phase == .finished(.couldNotCheck(.noPublicRelease)))
        #expect(missing.line?.tone == .quiet)

        let (currentChecker, _) = scripted([.success(Self.reply(tag: "v0.3.1"))])
        let current = FlayerUpdateStatusModel(checker: currentChecker, runningVersion: "0.3.1")
        await current.check()
        #expect(current.line?.text == FlayerUpdateChecker.Result.upToDate.message && current.line?.caption == FL("当前版本 0.3.1"))
    }

    @Test func theRowsFollowAnAutomaticCheckThatIsUnderWay() async throws {
        let gate = Gate()
        let automatic = checker { _, _ in await gate.wait(); return Self.reply() }
        let model = FlayerUpdateStatusModel(checker: automatic, runningVersion: "0.3.1", openPage: { _ in })
        #expect(!model.isChecking && model.line == nil)

        let run = Task { @MainActor in await automatic.checkAutomaticallyIfDue() }
        while !automatic.isChecking { await Task.yield() }
        #expect(model.phase == .idle, "no manual check was started")
        #expect(model.isChecking && model.line?.showsProgress == true, "the rows show the automatic check's progress too")

        await gate.open()
        _ = await run.value
        #expect(!model.isChecking && model.line == nil)
    }

    // MARK: Automatic notice

    @Test func theAutomaticNoticeIsTakenOnceAndOffersTheReleasePageOrLater() async throws {
        let (due, _) = scripted([.success(Self.reply())])
        #expect(await due.checkAutomaticallyIfDue() != nil)

        let ui = FlayerUIState()
        #expect(ui.updateNotice == nil)
        #expect(ui.adoptUpdateNotice(from: due))
        let notice = try #require(ui.updateNotice)
        #expect(notice.release.version == "0.3.2")
        #expect(notice.text == FlayerUpdateChecker.Result.newerAvailable(notice.release).message)
        #expect(notice.openTitle == FlayerUpdateChecker.Labels.releasePage && notice.laterTitle == FL("稍后"))

        // Once: the checker has handed it over, and answering the notice does not bring it back.
        ui.updateNotice = nil
        #expect(!ui.adoptUpdateNotice(from: due))
        #expect(ui.updateNotice == nil)
        #expect(due.pendingAutomaticNotice == nil)
    }

    @Test func aNoticeThatIsShowingIsNotTakenAgainAndSnapshotAndUITestModesGetNone() async throws {
        let (due, _) = scripted([.success(Self.reply())])
        _ = await due.checkAutomaticallyIfDue()
        let ui = FlayerUIState()
        ui.updateNotice = FlayerUpdateNotice(release: try release())
        #expect(!ui.adoptUpdateNotice(from: due) && due.pendingAutomaticNotice != nil, "the pending one stays for later")

        for (snapshot, uiTest) in [(true, false), (false, true)] {
            let script = Script([.success(Self.reply())])
            let guarded = checker(snapshot: snapshot, uiTest: uiTest, transport: { _, _ in try await script.send() })
            #expect(await guarded.checkAutomaticallyIfDue() == nil)
            #expect(await script.calls == 0)
            let other = FlayerUIState()
            #expect(!other.adoptUpdateNotice(from: guarded) && other.updateNotice == nil, "snapshot \(snapshot), UI test \(uiTest)")
        }
    }

    @Test func theUpdateMenuItemSitsRightUnderAbout() throws {
        let builder = FlayerMenuBuilder(session: nil)
        let appMenu = try #require(builder.mainMenu(registeringIn: nil).items.first?.submenu)
        #expect(appMenu.items[0].title == FL("关于 Flayer"))
        let update = appMenu.items[1]
        #expect(update.title == FL("检查更新…") && update.target === builder && update.action != nil)
        #expect(appMenu.items[2].isSeparatorItem)
    }

    // MARK: Surfaces and strings

    @Test func everyNewSurfaceIsRegistered() {
        let names = Set(FlayerRenderSurfaces.all.map(\.name))
        let expected = ["dialog-external-link-https", "dialog-external-link-file", "dialog-external-link-long",
                        "settings-update-idle", "settings-update-checking", "settings-update-current", "settings-update-newer",
                        "settings-update-offline", "settings-update-no-release", "settings-external-links-empty",
                        "settings-external-links-hosts", "about-update-newer", "home-update-notice"]
        for name in expected { #expect(names.contains(name), "missing surface \(name)") }
        #expect(names.count == FlayerRenderSurfaces.all.count, "surface names are unique")
    }

    @Test func everyNewStringHasARealTranslationInAllNineTables() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let keys = ["此链接来自 Flayer 之外，macOS 不会告知它来自哪个应用。", "记住后，指向 %@ 的链接不再询问。", "目标", "来源",
                    "还没有记住的来源。选择“打开并记住此来源”后，来源会列在这里。", "这些来源的链接会直接打开，不再询问。", "Flayer 更新", "外部链接",
                    "当前版本 %@", "发布于 %@", "尚未检查", "上次检查：%@", "检查更新…", "稍后"]
            + [FlayerExternalOpenService.Labels.title, FlayerExternalOpenService.Labels.openOnce, FlayerExternalOpenService.Labels.openAndRemember,
               FlayerExternalOpenService.Labels.cancel, FlayerExternalOpenService.Labels.rememberedSources, FlayerExternalOpenService.Labels.clearRemembered,
               FlayerUpdateChecker.Labels.check, FlayerUpdateChecker.Labels.automaticCheck, FlayerUpdateChecker.Labels.checking,
               FlayerUpdateChecker.Labels.releasePage, FlayerUpdateChecker.Labels.releaseNotes]
        let codes = ["de", "en", "es", "fr", "ja", "ko", "pt-BR", "ru", "zh-Hant"]
        for code in codes {
            let url = root.appendingPathComponent("Sources/Flayer/Resources/Localization/\(code).json")
            let file = try #require(try JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
            let table = try #require(file["strings"] as? [String: String])
            for key in keys {
                let value = try #require(table[key], "\(code): no entry for \(key)")
                #expect(!value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, "\(code): empty entry for \(key)")
                #expect(value.components(separatedBy: "%@").count == key.components(separatedBy: "%@").count, "\(code): placeholders of \(key)")
                if !["zh-Hant", "ja"].contains(code), key.hasPrefix("Flayer") == false, key.count > 4 {
                    #expect(value != key, "\(code): \(key) is not translated")
                }
            }
            #expect(table["启动 退出 记忆 位置 上次 恢复 默认播放器 文件关联 历史 隐私 语言 界面语言 中文 英文 english language"] == nil, "\(code): the old search words entry was replaced")
        }
    }

    @Test func theGeneralPaneIsFoundByTheNewWords() {
        #expect(FlayerSettingsPane.matching("检查更新").contains(.general))
        #expect(FlayerSettingsPane.matching("外部链接").contains(.general))
        #expect(FlayerSettingsPane.matching("update").contains(.general))
        #expect(FlayerSettingsPane.matching("flayer://").contains(.general))
    }
}
