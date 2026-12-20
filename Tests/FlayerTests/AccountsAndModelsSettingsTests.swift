import Foundation
import Testing
@testable import Flayer

// MARK: - YouTube browser sign-in row

@MainActor
@Suite("Accounts YouTube browser sign-in status")
struct YouTubeSignInStatusTests {
    private let at = Date(timeIntervalSince1970: 1_790_000_000)

    private func make(_ state: YouTubeBrowserAccountModel.State, canCheck: Bool = true, browser: YtDlpBrowser? = .safari) -> YouTubeSignInStatus {
        YouTubeSignInStatus.make(state: state, canCheck: canCheck, browser: browser, timeText: { _ in "TIME" })
    }

    @Test func everyStateHasItsTextSymbolAndButton() {
        let table: [(YouTubeBrowserAccountModel.State, Bool, String, String)] = [
            (.optInRequired, false, "minus.circle", FL("未开启")),
            (.browserUnavailable, false, "exclamationmark.triangle", FL("未选择浏览器")),
            (.notChecked, true, "questionmark.circle", FL("尚未检测")),
            (.checking, false, "arrow.triangle.2.circlepath", FL("正在检测…")),
            (.checked(.init(outcome: .signedIn, checkedAt: at)), true, "checkmark.circle.fill", FL("已通过浏览器登录")),
            (.checked(.init(outcome: .signedOut, checkedAt: at)), true, "person.crop.circle.badge.xmark", FL("未登录")),
            (.checked(.init(outcome: .cookieStoreUnreadable(.keychainAccess), checkedAt: at)), true, "exclamationmark.triangle.fill", FL("读取失败")),
            (.checked(.init(outcome: .resolverUnavailable, checkedAt: at)), true, "wrench.and.screwdriver", FL("解析器不可用")),
            (.checked(.init(outcome: .networkFailure, checkedAt: at)), true, "exclamationmark.circle", FL("检测失败")),
        ]
        for (state, enabled, symbol, text) in table {
            let status = make(state, canCheck: enabled)
            #expect(status.symbol == symbol && status.text == text && status.checkEnabled == enabled, "\(state)")
            #expect(status.showsProgress == (state == .checking), "\(state)")
        }
    }

    @Test func theNoteIsTheBackEndsOwnSentenceTheTimeOrTheBrowser() {
        #expect(make(.checked(.init(outcome: .signedIn, checkedAt: at))).note == FL("检测于 \(verbatim: "TIME")"))
        let unreadable = YouTubeBrowserSessionOutcome.cookieStoreUnreadable(.safariFullDiskAccess)
        #expect(make(.checked(.init(outcome: unreadable, checkedAt: at))).note == BrowserCookieReadFailure.safariFullDiskAccess.message)
        #expect(make(.checked(.init(outcome: .signedOut, checkedAt: at))).note == YouTubeBrowserSessionOutcome.signedOut.message)
        #expect(make(.checked(.init(outcome: .resolverUnavailable, checkedAt: at))).note == YouTubeBrowserSessionOutcome.resolverUnavailable.message)
        #expect(make(.notChecked, browser: .chrome).note == FL("将检测 \(verbatim: "Chrome") 中的 Google 登录。"))
        #expect(make(.optInRequired).note == YouTubeBrowserAccountModel.State.optInRequired.detailText)
        #expect(make(.checking).note == nil)
        #expect(make(.browserUnavailable).note == nil, "the picker's own note already says it")
    }

    @Test func offAndASignedOutBrowserDoNotReadTheSame() {
        let off = make(.optInRequired)
        let signedOut = make(.checked(.init(outcome: .signedOut, checkedAt: at)))
        #expect(off.text != signedOut.text)
    }

    private struct Instant: LiveToolRunning {
        func run(executable: URL, arguments: [String], timeout: TimeInterval, privateDirectory: URL?) async throws -> LiveToolOutput {
            LiveToolOutput(stdout: Data(YouTubeBrowserSessionCheck.successMarker.utf8), exitCode: 0)
        }
    }

    @Test func theFirstSyncOfThePaneKeepsTheLastCheckWhileTheDefaultBrowserIsUnread() async {
        let setting = GoogleBrowserLoginSetting(enabled: true, confirmedNoticeVersion: GoogleBrowserLoginSetting.currentNoticeVersion)
        let model = YouTubeBrowserAccountModel(checker: .init(executable: URL(fileURLWithPath: "/fixture/yt-dlp"), runner: Instant()), now: { at })
        let safari = DefaultBrowser.Info(appName: "Safari", browser: .safari)
        // The pane was shown before: default-browser mode, Safari, a usable check.
        model.update(setting: setting, defaultBrowser: .safari)
        await model.check()
        let usable = YouTubeBrowserAccountModel.State.checked(.init(outcome: .signedIn, checkedAt: at))
        #expect(model.state == usable)
        // Shown again: the first sync happens before the default browser was read, then it is read.
        AccountsSettingsPane.sync(model, setting: setting, defaultInfo: .init(appName: nil, browser: nil), defaultRead: false)
        #expect(model.state == usable)
        AccountsSettingsPane.sync(model, setting: setting, defaultInfo: safari, defaultRead: true)
        #expect(model.state == usable, "the same browser again leaves the result alone")
        // An explicit choice needs no default browser and syncs at once; a changed browser does reset.
        AccountsSettingsPane.sync(model, setting: .init(enabled: true, confirmedNoticeVersion: GoogleBrowserLoginSetting.currentNoticeVersion, chosen: .chrome),
                                  defaultInfo: .init(appName: nil, browser: nil), defaultRead: false)
        #expect(model.state == .notChecked)
    }

    @Test func aFailureIsNeverOnlyColour() {
        // Warning states carry a symbol of their own and text that names them, so the state does not rest on the tint.
        let warnings = [YouTubeBrowserAccountModel.State.browserUnavailable,
                        .checked(.init(outcome: .cookieStoreUnreadable(.unknown), checkedAt: at)),
                        .checked(.init(outcome: .timedOut, checkedAt: at))]
        for state in warnings {
            let status = make(state)
            #expect(status.tone == .warning && !status.symbol.isEmpty && !status.text.isEmpty)
        }
    }

    private actor Gate: LiveToolRunning {
        private(set) var calls = 0
        private var release: CheckedContinuation<Void, Never>?
        private var started: CheckedContinuation<Void, Never>?
        func run(executable: URL, arguments: [String], timeout: TimeInterval, privateDirectory: URL?) async throws -> LiveToolOutput {
            calls += 1
            started?.resume(); started = nil
            await withCheckedContinuation { release = $0 }
            return LiveToolOutput(stdout: Data(YouTubeBrowserSessionCheck.successMarker.utf8), exitCode: 0)
        }
        func waitUntilRunning() async { if calls == 0 { await withCheckedContinuation { started = $0 } } }
        func open() { release?.resume(); release = nil }
    }

    @Test func theCheckButtonRunsTheBackEndOnceShowsCheckingThenTheResult() async {
        let gate = Gate()
        let checker = YouTubeBrowserSessionCheck(executable: URL(fileURLWithPath: "/fixture/yt-dlp"), runner: gate)
        let model = YouTubeBrowserAccountModel(checker: checker, now: { at })
        model.update(setting: .init(enabled: true, confirmedNoticeVersion: GoogleBrowserLoginSetting.currentNoticeVersion, chosen: .chrome), defaultBrowser: nil)
        #expect(make(model.state, canCheck: model.canCheck, browser: .chrome).checkEnabled)
        let run = Task { await model.check() }
        await gate.waitUntilRunning()
        let during = make(model.state, canCheck: model.canCheck, browser: .chrome)
        #expect(during.showsProgress && !during.checkEnabled)
        await model.check()   // a second press while checking does nothing
        #expect(await gate.calls == 1)
        await gate.open()
        await run.value
        #expect(model.state == .checked(.init(outcome: .signedIn, checkedAt: at)))
        let after = make(model.state, canCheck: model.canCheck, browser: .chrome)
        #expect(after.text == FL("已通过浏览器登录") && after.checkEnabled)
        #expect(await gate.calls == 1)
    }

    @Test func offAndNoBrowserStatesCannotBeChecked() {
        let model = YouTubeBrowserAccountModel()
        model.update(setting: .off, defaultBrowser: nil)
        #expect(!make(model.state, canCheck: model.canCheck).checkEnabled)
        model.update(setting: .init(enabled: true, confirmedNoticeVersion: GoogleBrowserLoginSetting.currentNoticeVersion), defaultBrowser: nil)
        #expect(model.state == .browserUnavailable && !make(model.state, canCheck: model.canCheck).checkEnabled)
    }
}

// MARK: - Model list of the OpenAI-compatible section

private final class ModelsStore: TranslationCredentialStoring, @unchecked Sendable {
    private let lock = NSLock()
    private var values: [String: String]
    init(_ values: [String: String]) { self.values = values }
    func token(for account: String) throws -> String? { lock.lock(); defer { lock.unlock() }; return values[account] }
    func setToken(_ token: String?, for account: String) throws { lock.lock(); defer { lock.unlock() }; values[account] = token }
}

private final class ModelsStub: URLProtocol, @unchecked Sendable {
    nonisolated(unsafe) static var handler: (URLRequest) throws -> (Int, Data) = { _ in (200, Data()) }
    nonisolated(unsafe) static var paths: [String] = []
    private static let lock = NSLock()
    static func reset(_ handler: @escaping (URLRequest) throws -> (Int, Data)) { lock.lock(); defer { lock.unlock() }; self.handler = handler; paths = [] }
    static var count: Int { lock.lock(); defer { lock.unlock() }; return paths.count }
    static func json(_ text: String) -> Data { Data(text.utf8) }
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        Self.lock.lock(); Self.paths.append(request.url?.path ?? ""); let handler = Self.handler; Self.lock.unlock()
        do {
            let (status, body) = try handler(request)
            let response = HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: "HTTP/1.1", headerFields: ["Content-Type": "application/json"])!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: body)
            client?.urlProtocolDidFinishLoading(self)
        } catch { client?.urlProtocol(self, didFailWithError: error) }
    }
    override func stopLoading() {}
}

@MainActor
@Suite("OpenAI-compatible model list in settings", .serialized)
struct OpenAIModelListSettingsTests {
    private static let base = "https://ai.test/v1"
    private let fakeKey = "fake-key-" + UUID().uuidString.lowercased()

    private struct Rig {
        let model: OpenAICompatibleSettingsModel
        let controller: FlayerTranslationController
        let session: URLSession
        let defaults: UserDefaults
        func tearDown() { session.finishTasksAndInvalidate() }
    }

    private func rig(model: String = "", keyed: Bool = true, preset: String? = nil) throws -> Rig {
        let account = try #require(OpenAICompatiblePreferences.keyAccount(forBaseURL: Self.base))
        let store = ModelsStore(keyed ? [account: fakeKey] : [:])
        let controller = FlayerTranslationController(model: FlayerPlayerModel(), configuration: .init(persistentCacheEnabled: false), credentials: store)
        let session = OpenAICompatibleSubtitleTranslator.makeSession(timeout: 5, protocolClasses: [ModelsStub.self])
        let defaults = TemporaryDefaults.make()
        let settings = OpenAICompatibleSettingsModel(defaults: defaults, keys: controller, session: session, baseURL: Self.base, model: model, preset: preset, keyStored: keyed)
        return Rig(model: settings, controller: controller, session: session, defaults: defaults)
    }

    private static let list = ModelsStub.json(#"{"data":[{"id":"alpha-1"},{"id":"beta-2"},{"id":"gamma-3"}]}"#)

    @Test func theListLoadsOnAppearAndIsOfferedInThePopUp() async throws {
        let rig = try rig(); defer { rig.tearDown() }
        ModelsStub.reset { _ in (200, Self.list) }
        #expect(rig.model.modelList == .idle && rig.model.autoLoadsModels)
        rig.model.loadModelsIfNeeded(service: rig.controller)
        #expect(rig.model.modelList == .loading)
        await rig.model.waitForModelList()
        #expect(rig.model.modelList == .loaded(["alpha-1", "beta-2", "gamma-3"]))
        #expect(rig.model.offeredModels == ["alpha-1", "beta-2", "gamma-3"])
        #expect(ModelsStub.paths == ["/v1/models"])
        // Choosing from the pop-up sets the model and the note counts the models.
        rig.model.setModel("beta-2")
        #expect(rig.model.model == "beta-2" && rig.model.modelNote == .count(3))
        // Asking again once a list is there does nothing by itself.
        rig.model.loadModelsIfNeeded(service: rig.controller)
        #expect(ModelsStub.count == 1)
    }

    @Test func aCustomIdStaysAndIsReportedAsNotInTheList() async throws {
        let rig = try rig(model: "my-own-model"); defer { rig.tearDown() }
        ModelsStub.reset { _ in (200, Self.list) }
        rig.model.refreshModels(service: rig.controller)
        await rig.model.waitForModelList()
        #expect(rig.model.model == "my-own-model", "an empty-list lookup never overwrites a typed id")
        #expect(rig.model.modelNote == .notInList)
        rig.model.setModel("")
        #expect(rig.model.modelNote == .count(3), "an empty field is not reported missing")
    }

    @Test func noRequestIsMadePerKeystrokeOnlyAfterTheAddressIsCommitted() async throws {
        let rig = try rig(); defer { rig.tearDown() }
        ModelsStub.reset { _ in (200, Self.list) }
        for end in "https://ai.test/v1".indices { rig.model.setBaseURL(String("https://ai.test/v1"[..<"https://ai.test/v1".index(after: end)])) }
        for end in "alpha".indices { rig.model.setModel(String("alpha"[..<"alpha".index(after: end)])) }
        rig.model.keyText = "typing-a-key"
        #expect(ModelsStub.count == 0)
        #expect(rig.model.modelList == .idle)
        // Return: the key is committed, then one list request is made.
        #expect(rig.model.commitKey(service: rig.controller))
        rig.model.loadModelsIfNeeded(service: rig.controller)
        await rig.model.waitForModelList()
        #expect(ModelsStub.count == 1)
    }

    @Test func aChangedAddressOrKeyDropsTheOlderAnswer() async throws {
        let rig = try rig(); defer { rig.tearDown() }
        ModelsStub.reset { _ in (200, Self.list) }
        rig.model.refreshModels(service: rig.controller)
        rig.model.setBaseURL("https://other.test/v1")
        await rig.model.waitForModelList()
        #expect(rig.model.modelList == .idle, "the answer asked for the old address is not shown for the new one")
        rig.model.setBaseURL(Self.base)
        rig.model.refreshModels(service: rig.controller)
        await rig.model.waitForModelList()
        #expect(rig.model.modelList != .idle)
        rig.model.keyText = "another-key"
        #expect(rig.model.commitKey(service: rig.controller))
        #expect(rig.model.modelList == .idle, "another key asks again")
    }

    @Test func eachFailureOfTheListShowsTheBackEndsSentence() async throws {
        let rig = try rig(); defer { rig.tearDown() }
        let cases: [(() throws -> (Int, Data), OpenAICompatibleSettingsModel.ModelList)] = [
            ({ (401, ModelsStub.json(#"{"error":{"message":"bad key"}}"#)) }, .failed(OpenAICompatibleFailure.authentication.humanMessage)),
            ({ (429, ModelsStub.json("{}")) }, .failed(OpenAICompatibleFailure.rateLimited(retryAfter: nil).humanMessage)),
            ({ throw URLError(.notConnectedToInternet) }, .failed(OpenAICompatibleFailure.unreachable.humanMessage)),
            ({ (404, Data()) }, .unsupported),
            ({ (405, Data()) }, .unsupported),
            ({ (200, ModelsStub.json(#"{"data":[]}"#)) }, .loaded([])),
        ]
        for (reply, expected) in cases {
            ModelsStub.reset { _ in try reply() }
            rig.model.refreshModels(service: rig.controller)
            await rig.model.waitForModelList()
            #expect(rig.model.modelList == expected)
        }
        #expect(rig.model.modelNote == .emptyList)
    }

    @Test func theFailedTestShowsTheModelMessageAndFillsThePopUp() async throws {
        let rig = try rig(model: "deepseek-chta"); defer { rig.tearDown() }
        ModelsStub.reset { request in
            if request.url?.path.hasSuffix("/models") == true { return (200, Self.list) }
            return (400, ModelsStub.json(#"{"error":{"message":"Model Not Exist"}}"#))
        }
        rig.model.runTest(service: rig.controller)
        #expect(rig.model.test == .running)
        await rig.model.waitForTest()
        #expect(rig.model.test == .failed(FL("找不到这个模型，请从可用模型列表中选择。")))
        #expect(rig.model.modelList == .loaded(["alpha-1", "beta-2", "gamma-3"]))
        #expect(ModelsStub.paths == ["/v1/chat/completions", "/v1/models"])
        // And a success.
        ModelsStub.reset { _ in (200, ModelsStub.json(#"{"choices":[{"message":{"role":"assistant","content":"[1] 早上好。"}}]}"#)) }
        rig.model.runTest(service: rig.controller)
        await rig.model.waitForTest()
        #expect(rig.model.test == .succeeded)
    }

    private actor AsyncGate {
        private var opened = false
        private var waiters: [CheckedContinuation<Void, Never>] = []
        func wait() async { if opened { return }; await withCheckedContinuation { waiters.append($0) } }
        func open() { opened = true; waiters.forEach { $0.resume() }; waiters = [] }
    }

    private func gatedModel(_ rig: Rig, gate: AsyncGate, suggested: String? = nil, model: String = "") -> OpenAICompatibleSettingsModel {
        OpenAICompatibleSettingsModel(defaults: rig.defaults, keys: rig.controller, session: rig.session, baseURL: Self.base, model: model, keyStored: true,
                                      listModels: { _ in await gate.wait(); return .available(["alpha-1", "beta-2"]) }, suggestedModel: suggested)
    }

    @Test func aSuccessfulListThatArrivesAfterANewerChangeIsDropped() async throws {
        let rig = try rig(); defer { rig.tearDown() }
        let gate = AsyncGate()
        let model = gatedModel(rig, gate: gate)
        model.refreshModels(service: rig.controller)
        #expect(model.modelList == .loading)
        model.setBaseURL("https://other.test/v1")        // a newer change; the held answer is for the old address
        await gate.open()
        await model.waitForModelList()
        #expect(model.modelList == .idle, "the late answer of the old address is not shown")
        // The same for a list that a newer request replaced.
        let second = gatedModel(rig, gate: AsyncGate())
        second.refreshModels(service: rig.controller)
        second.cancelModelList()
        #expect(second.modelList == .idle)
    }

    @Test func aTestThatRunsWhileTheListIsAskedForKeepsItsAnswer() async throws {
        let rig = try rig(model: "alpha-1"); defer { rig.tearDown() }
        ModelsStub.reset { request in
            if request.url?.path.hasSuffix("/models") == true { return (200, Self.list) }
            return (200, ModelsStub.json(#"{"choices":[{"message":{"role":"assistant","content":"[1] 早上好。"}}]}"#))
        }
        rig.model.runTest(service: rig.controller)
        rig.model.refreshModels(service: rig.controller)
        await rig.model.waitForTest()
        await rig.model.waitForModelList()
        #expect(rig.model.test == .succeeded, "pressing refresh during a test must not leave the test running")
        #expect(rig.model.modelList == .loaded(["alpha-1", "beta-2", "gamma-3"]))
        // Editing the model while a test runs drops that test's answer and leaves no running state.
        rig.model.runTest(service: rig.controller)
        rig.model.setModel("beta-2")
        await rig.model.waitForTest()
        #expect(rig.model.test == .idle)
    }

    @Test func anEmptyFieldTakesTheSuggestionOnlyWhenTheListHasIt() async throws {
        let rig = try rig(); defer { rig.tearDown() }
        let open = AsyncGate(); await open.open()
        let taken = gatedModel(rig, gate: open, suggested: "beta-2")
        taken.refreshModels(service: rig.controller); await taken.waitForModelList()
        #expect(taken.model == "beta-2")
        let typed = gatedModel(rig, gate: open, suggested: "beta-2", model: "my-own")
        typed.refreshModels(service: rig.controller); await typed.waitForModelList()
        #expect(typed.model == "my-own", "a typed id is never replaced")
        let absent = gatedModel(rig, gate: open, suggested: "not-offered")
        absent.refreshModels(service: rig.controller); await absent.waitForModelList()
        #expect(absent.model.isEmpty, "a suggestion the list does not have is not taken")
    }

    @Test func aModelMissingTestFailureIsNotSaidTwice() {
        let message = OpenAICompatibleFailure.modelNotFound.humanMessage
        let model = OpenAICompatibleSettingsModel(persists: false, baseURL: Self.base, model: "x", test: .failed(message), modelList: .loaded(["a"]))
        #expect(model.modelNote == nil)
        let plain = OpenAICompatibleSettingsModel(persists: false, baseURL: Self.base, model: "x", modelList: .loaded(["a"]))
        #expect(plain.modelNote == .notInList)
    }

    @Test func noKeyMeansNoAutomaticRequestButTheButtonStillWorks() async throws {
        let rig = try rig(keyed: false, preset: "openai"); defer { rig.tearDown() }
        ModelsStub.reset { _ in (401, Data()) }
        rig.model.loadModelsIfNeeded(service: rig.controller)
        #expect(!rig.model.autoLoadsModels && ModelsStub.count == 0 && rig.model.modelList == .idle)
        rig.model.refreshModels(service: rig.controller)
        await rig.model.waitForModelList()
        #expect(ModelsStub.count == 1)
    }

    @Test func theKeyIsNeverShownInTheListOrItsNote() async throws {
        let rig = try rig(); defer { rig.tearDown() }
        ModelsStub.reset { _ in (401, ModelsStub.json(#"{"error":{"message":"bad"}}"#)) }
        rig.model.refreshModels(service: rig.controller)
        await rig.model.waitForModelList()
        #expect(!String(describing: rig.model.modelList).contains(fakeKey) && !rig.model.keyText.contains(fakeKey))
    }

    @Test func youtubeSignInTimeTextFollowsAppLanguageLocale() {
        let sample = Date(timeIntervalSince1970: 1_700_000_000)
        for language in [FlayerL10n.Language.zhHans, .en, .de] {
            let formatted = FlayerL10n.$override.withValue(language) { YouTubeSignInStatus.defaultTimeText(sample) }
            let expected = sample.formatted(.dateTime.month().day().hour().minute().locale(FlayerL10n.locale(for: language, system: .current)))
            #expect(formatted == expected, "\(language): expected \(expected), got \(formatted)")
        }
    }
}

// MARK: - Strings

@Suite("Accounts and model list strings")
struct AccountsModelsStringsTests {
    static let keys = ["将检测 %@ 中的 Google 登录。", "检测于 %@", "从列表选择模型", "刷新模型列表", "正在获取模型列表…",
                       "此端点提供 %@ 个模型，可从列表选择，也可以直接输入。", "此端点没有这个模型。", "此端点不提供模型列表，请直接填写模型名。",
                       "此端点返回的模型列表是空的，请直接填写模型名。", "未开启", "未选择浏览器", "解析器不可用"]

    @Test(arguments: ["de", "en", "es", "fr", "ja", "ko", "pt-BR", "ru", "zh-Hant"])
    func everyNewStringIsTranslatedInEveryTable(language: String) throws {
        let url = FlayerLocalizationTests.root.appendingPathComponent("Sources/Flayer/Resources/Localization/\(language).json")
        let file = try #require(try JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
        let table = try #require(file["strings"] as? [String: String])
        for key in Self.keys {
            let value = try #require(table[key], "\(language) lacks \(key)")
            #expect(!value.isEmpty && value.components(separatedBy: "%@").count == key.components(separatedBy: "%@").count, "\(language): \(key)")
            if language != "zh-Hant" { #expect(value != key) }
        }
    }

    @Test @MainActor func theNewSurfacesAreRegistered() {
        let names = Set(FlayerRenderSurfaces.all.map(\.name))
        for name in ["settings-accounts-on", "settings-accounts-reading", "settings-accounts-read", "settings-accounts-read-partial",
                     "settings-accounts-read-none", "settings-accounts-fail-fda", "settings-accounts-fail-keychain", "settings-accounts-fail-missing",
                     "settings-accounts-fail-generic", "settings-accounts-unreadable-default", "accounts-browser-notice", "accounts-browser-notice-choose",
                     "settings-translation-openai-models-loaded", "settings-translation-openai-models-loading",
                     "settings-translation-openai-models-unsupported", "settings-translation-openai-model-not-in-list",
                     "settings-translation-openai-models-failed", "settings-translation-openai-test-model-missing"] {
            #expect(names.contains(name), Comment(rawValue: name))
        }
    }
}
