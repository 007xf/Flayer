import Foundation
import Testing
@testable import Flayer

@MainActor
@Suite("Browser accounts pane")
struct BrowserAccountsPaneModelTests {
    private actor Probe: LiveToolRunning {
        let holdFirstCheck: Bool
        private(set) var browsers: [String] = []
        private var started: CheckedContinuation<Bool, Never>?
        private var finish: CheckedContinuation<Void, Never>?
        private var readReturned = false

        init(holdFirstCheck: Bool) { self.holdFirstCheck = holdFirstCheck }

        func run(executable: URL, arguments: [String], timeout: TimeInterval, privateDirectory: URL?) async throws -> LiveToolOutput {
            let browser = arguments.firstIndex(of: "--cookies-from-browser").flatMap { arguments.dropFirst($0 + 1).first }
            browsers.append(browser ?? "")
            if holdFirstCheck, browsers.count == 1 {
                await withCheckedContinuation { continuation in
                    finish = continuation
                    started?.resume(returning: true)
                    started = nil
                }
            }
            return .init(stdout: Data(YouTubeBrowserSessionCheck.successMarker.utf8), exitCode: 0)
        }

        func waitForFirstCheck() async -> Bool {
            if !browsers.isEmpty { return true }
            if readReturned { return false }
            return await withCheckedContinuation { started = $0 }
        }

        func firstReadReturned() {
            readReturned = true
            started?.resume(returning: false)
            started = nil
        }

        func finishFirstCheck() {
            let continuation = finish
            finish = nil
            continuation?.resume()
        }
    }

    @MainActor private final class Imports {
        var report: BrowserCookieImportReport
        var nextFailure: BrowserCookieImportFailure?
        var ownStates: [String: AccountSignIn] = ["huya": .hasLoginInfo]
        private(set) var browsers: [YtDlpBrowser] = []
        private(set) var cleared: [String] = []

        init(hasYouTubeCookies: Bool) {
            report = .init(platforms: ["bilibili": .imported(count: 1, state: .signedIn), "kick": .notSignedIn,
                                      "youtube": .skipped(.youtubeAtPlayback)],
                           hasYouTubeCookies: hasYouTubeCookies, readAt: Date(timeIntervalSince1970: 42))
        }

        func read(_ browser: YtDlpBrowser) throws -> BrowserCookieImportReport {
            browsers.append(browser)
            if let nextFailure { throw nextFailure }
            ownStates["bilibili"] = .signedIn
            return report
        }

        func clear(_ id: String) {
            cleared.append(id)
            ownStates[id] = .signedOut
        }
    }

    private final class PostCounter: @unchecked Sendable { var count = 0 }

    private struct UnusedCredentials: MediaServerTokenStoring {
        func token(for account: String) throws -> String? { throw CocoaError(.featureUnsupported) }
        func setToken(_ token: String?, for account: String) throws { throw CocoaError(.featureUnsupported) }
    }

    private func withModel(holdProbe: Bool = false, hasYouTubeCookies: Bool = true,
                           oldSettings: Data? = nil, defaultBrowser: YtDlpBrowser? = .edge,
                           run: @MainActor (BrowserAccountsPaneModel, FlayerPreferencesStore, URL, Imports, Probe) async throws -> Void) async throws {
        let workspace = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let directory = workspace.appendingPathComponent(".build", isDirectory: true)
            .appendingPathComponent("flayer-account-tests-" + UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = directory.appendingPathComponent("preferences.json")
        if let oldSettings { try oldSettings.write(to: file) }
        let preferences = FlayerPreferencesStore(fileURL: file, mediaServerTokens: UnusedCredentials())
        let imports = Imports(hasYouTubeCookies: hasYouTubeCookies)
        let probe = Probe(holdFirstCheck: holdProbe)
        let checker = YouTubeBrowserSessionCheck(executable: directory.appendingPathComponent("helper-fixture"), runner: probe)
        let youtube = YouTubeBrowserAccountModel(checker: checker, now: { Date(timeIntervalSince1970: 43) })
        let model = BrowserAccountsPaneModel(preferences: preferences, youTube: youtube, defaultBrowser: { defaultBrowser },
                                            importBrowser: { try imports.read($0) }, ownSignIn: { imports.ownStates[$0.id] ?? .signedOut },
                                            clearOwnStore: { imports.clear($0) })
        try await FlayerL10n.$override.withValue(.zhHans) { try await run(model, preferences, file, imports, probe) }
    }

    @Test func oldNoticeKeepsBothPathsOffUntilConsentAndRead() async throws {
        let old = Data(#"{"googleBrowserLoginEnabled":true,"googleBrowserNoticeVersion":1,"googleBrowserName":"chrome"}"#.utf8)
        try await withModel(oldSettings: old) { model, preferences, _, imports, probe in
            #expect(!model.isEnabled)
            #expect(model.sectionState == .consentRequired)
            #expect(preferences.value.googleBrowserLogin.browser(defaultBrowser: .edge) == nil)
            #expect(model.chosenBrowser == .chrome)
            #expect(!model.confirmConsent(browser: .chrome))
            await model.read()
            #expect(imports.browsers.isEmpty)
            #expect(await probe.browsers.isEmpty)

            model.requestEnabled(true)
            #expect(model.needsConsent)
            model.cancelConsent()
            #expect(!model.needsConsent && !model.isEnabled)
            model.requestEnabled(true)
            #expect(model.confirmConsent(browser: .chrome))
            #expect(model.isEnabled && model.canRead)
            #expect(preferences.value.googleBrowserNoticeVersion == 2)
            #expect(preferences.value.googleBrowserLogin.browser(defaultBrowser: .edge) == .chrome)
            #expect(imports.browsers.isEmpty)
            #expect(await probe.browsers.isEmpty)
            await model.read()
            #expect(imports.browsers == [.chrome])
            #expect(await probe.browsers == ["chrome"])
        }
    }

    @Test func unsupportedDefaultRequiresAChosenBrowserBeforeConsent() async throws {
        try await withModel(defaultBrowser: nil) { model, preferences, _, imports, probe in
            #expect(model.sectionState == .off)
            #expect(model.signInTarget(for: "youtube") == .chooseBrowser)
            model.requestEnabled(true)
            #expect(!model.confirmConsent(browser: nil))
            #expect(model.needsConsent && !model.isEnabled)
            #expect(preferences.value.googleBrowserNoticeVersion == 0)
            await model.read()
            #expect(imports.browsers.isEmpty)
            #expect(await probe.browsers.isEmpty)
            #expect(model.confirmConsent(browser: .firefox))
            #expect(model.effectiveBrowser == .firefox && model.canRead)
        }
    }

    @Test func rowTextAndActionsStayCombinedForOwnStoresAndYouTube() async throws {
        try await withModel { model, preferences, _, imports, probe in
            await model.refresh()
            #expect(model.rows.map(\.id) == LoginPlatforms.all.map(\.id))
            let entries: [(String, String, [AccountRowAction])] = [
                ("bilibili", FL("未登录"), [.signIn]), ("huya", FL("有登录信息"), [.signOut]),
                ("youtube", FL("未登录"), [.signIn])
            ]
            for (id, text, actions) in entries {
                let row = try #require(model.rows.first { $0.id == id })
                #expect(row.statusText == text && row.actions == actions)
            }
            let bilibili = try #require(LoginPlatforms.platform("bilibili"))
            let youtube = try #require(LoginPlatforms.platform("youtube"))
            #expect(model.signInTarget(for: "bilibili") == .flayer(bilibili))
            #expect(model.signInTarget(for: "youtube") == .browser(browser: .edge, url: youtube.loginURL))
            model.requestEnabled(true)
            #expect(model.confirmConsent(browser: .firefox))
            #expect(model.signInTarget(for: "youtube") == .browser(browser: .firefox, url: youtube.loginURL))
            await model.read()
            let imported = try #require(model.rows.first { $0.id == "bilibili" })
            let browser = try #require(model.rows.first { $0.id == "youtube" })
            #expect(imported.statusText == FL("已登录") && imported.actions == [.signOut])
            #expect(browser.statusText == FL("已通过浏览器登录") && browser.actions == [.signOut])

            #expect(await model.signOut(platformID: "youtube") == BrowserAccountsPaneModel.youtubeSignOutHint)
            let signedOut = try #require(model.rows.first { $0.id == "youtube" })
            #expect(signedOut.statusText == FL("未登录") && signedOut.actions == [.signIn])
            #expect(model.isEnabled && model.youtubeIsPaused)
            #expect(preferences.value.googleBrowserLogin.browser(defaultBrowser: .edge) == nil)
            #expect(model.rows.first { $0.id == "bilibili" }?.actions == [.signOut])
            #expect(await model.signOut(platformID: "bilibili") == nil)
            #expect(model.rows.first { $0.id == "bilibili" }?.actions == [.signIn])
            #expect(imports.cleared == ["youtube", "bilibili"])

            await model.read()
            #expect(!model.youtubeIsPaused)
            #expect(preferences.value.googleBrowserLogin.browser(defaultBrowser: .edge) == .firefox)
            #expect(await probe.browsers == ["firefox", "firefox"])
        }
    }

    @Test(arguments: [false, true]) func oneReadStaysInFlightThroughTheProbeAndKeepsTheSignalOutOfSettings(hasYouTubeCookies: Bool) async throws {
        try await withModel(holdProbe: true, hasYouTubeCookies: hasYouTubeCookies) { model, preferences, file, imports, probe in
            model.requestEnabled(true)
            #expect(model.confirmConsent(browser: .chrome))
            let resolverSetting = preferences.value.googleBrowserLogin
            let firstRead = Task { await model.read(); await probe.firstReadReturned() }
            try #require(await probe.waitForFirstCheck())
            #expect(model.sectionState == .reading && !model.canRead)
            #expect(model.lastReadAt == imports.report.readAt && model.lastReadBrowser == .chrome)
            #expect(model.lastReadResults == imports.report.platforms)
            let youtube = model.rows.first { $0.id == "youtube" }
            #expect(youtube?.state == (hasYouTubeCookies ? .browserLoginInfo : .ownStore(.signedOut)))
            #expect(youtube?.actions == (hasYouTubeCookies ? [.signOut] : [.signIn]))
            #expect(preferences.value.googleBrowserLogin == resolverSetting)
            let session = LiveHTTPSession(store: .init(), session: URLSession(configuration: .ephemeral))
            let resolver = NativeLiveResolver(session: session, capabilities: .init())
            let browser = preferences.value.googleBrowserLogin.browser(defaultBrowser: .edge)
            let options = LiveRankingOptions(decoders: .init(hardware: []), googleCookieBrowser: browser)
            let youtubePage = URL(string: "https://www.youtube.com/watch?v=fixture")!
            let bilibiliPage = URL(string: "https://www.bilibili.com/video/fixture")!
            #expect(await !resolver.mayReuseWebResolution(for: youtubePage, options: options))
            #expect(await resolver.mayReuseWebResolution(for: bilibiliPage, options: options))
            #expect(await session.store.cookiesForPlatform("youtube").isEmpty)
            await model.read()
            #expect(imports.browsers == [.chrome])
            #expect(await probe.browsers == ["chrome"])
            await probe.finishFirstCheck()
            await firstRead.value

            let data = try Data(contentsOf: file)
            let local = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
            let record = try #require(local["browserAccountLastRead"] as? [String: Any])
            #expect(Set(record.keys) == ["browser", "readAt", "platforms"])
            let decoded = try JSONDecoder().decode(FlayerPreferences.self, from: data)
            #expect(decoded.browserAccountLastRead?.platforms == imports.report.platforms)
            #expect(model.sectionState == .ready && model.failure == nil)
            #expect(preferences.value.googleBrowserLogin == resolverSetting)
        }
    }

    @Test func aReadFailureIsTypedAndDoesNotReplaceTheLastSuccessfulRead() async throws {
        try await withModel { model, _, _, imports, probe in
            model.requestEnabled(true)
            #expect(model.confirmConsent(browser: nil))
            await model.read()
            let history = model.lastReadResults
            imports.nextFailure = .cookieStoreUnreadable(.profileMissing)
            await model.read()
            let failure = BrowserAccountsPaneModel.Failure.importFailed(.cookieStoreUnreadable(.profileMissing))
            #expect(model.failure == failure && model.sectionState == .failed(failure))
            #expect(model.failure?.recoveryHint == BrowserCookieReadFailure.profileMissing.message)
            #expect(model.lastReadResults == history)
            #expect(await probe.browsers == ["edge"])
        }
    }

    @Test func anImportPostsOneAccountsChangeNotificationAndAReadWithoutImportsPostsNone() async throws {
        try await withModel { model, _, _, imports, _ in
            let counter = PostCounter()
            let observer = NotificationCenter.default.addObserver(forName: FlayerAccountsFlow.changed, object: nil, queue: nil) { _ in counter.count += 1 }
            defer { NotificationCenter.default.removeObserver(observer) }
            model.requestEnabled(true)
            #expect(model.confirmConsent(browser: nil))
            await model.read()
            #expect(counter.count == 1)
            imports.report = .init(platforms: ["kick": .notSignedIn, "twitch": .skipped(.existingSignIn)],
                                   hasYouTubeCookies: false, readAt: Date(timeIntervalSince1970: 44))
            await model.read()
            #expect(counter.count == 1)
        }
    }

    @Test func aDecryptionWarningIsExposedUntilTheNextReadAndNeverBecomesAFailure() async throws {
        try await withModel { model, _, _, imports, _ in
            model.requestEnabled(true)
            #expect(model.confirmConsent(browser: nil))
            imports.report = .init(platforms: ["bilibili": .imported(count: 1, state: .signedIn)], hasYouTubeCookies: false,
                                   readAt: Date(timeIntervalSince1970: 44), hasDecryptionWarning: true)
            await model.read()
            #expect(model.readWarning == BrowserCookieReadFailure.decryptionFailed.message)
            #expect(model.failure == nil && model.sectionState == .ready)
            imports.report = .init(platforms: ["bilibili": .imported(count: 1, state: .signedIn)], hasYouTubeCookies: false,
                                   readAt: Date(timeIntervalSince1970: 45))
            await model.read()
            #expect(model.readWarning == nil)
        }
    }

    @Test func turningOffDiscardsAProbeResultThatCompletesAfterCancellation() async throws {
        try await withModel(holdProbe: true) { model, preferences, _, imports, probe in
            model.requestEnabled(true)
            #expect(model.confirmConsent(browser: .firefox))
            let firstRead = Task { await model.read(); await probe.firstReadReturned() }
            try #require(await probe.waitForFirstCheck())
            model.requestEnabled(false)
            #expect(!model.isEnabled && !model.canRead)
            #expect(preferences.value.googleBrowserLogin.browser(defaultBrowser: .edge) == nil)
            await probe.finishFirstCheck()
            await firstRead.value
            #expect(model.sectionState == .off)
            #expect(model.rows.first { $0.id == "youtube" }?.state == .ownStore(.signedOut))
            #expect(model.rows.first { $0.id == "bilibili" }?.state == .ownStore(.signedIn))
            #expect(model.lastReadAt == imports.report.readAt)
        }
    }

    @Test func portablePreferencesExcludeTheBrowserChoiceConsentAndReadHistory() async throws {
        try await withModel { model, preferences, file, _, _ in
            model.requestEnabled(true)
            #expect(model.confirmConsent(browser: .firefox))
            await model.read()
            await model.signOut(platformID: "youtube")
            let local = preferences.value

            var candidate = FlayerPreferences()
            candidate.autoplay = false
            candidate.googleBrowserName = "chrome"
            candidate.googleBrowserNoticeVersion = 1
            candidate.browserAccountLastRead = .init(browser: .chrome, readAt: Date(timeIntervalSince1970: 0),
                                                      platforms: ["bilibili": .notSignedIn])
            let imported = file.deletingLastPathComponent().appendingPathComponent("import.json")
            try JSONEncoder().encode(candidate).write(to: imported)
            try preferences.importFile(imported)
            #expect(preferences.value.autoplay == false)
            #expect(preferences.value.browserAccountsSetting == local.browserAccountsSetting)
            #expect(preferences.value.youtubeBrowserReadPaused)
            #expect(preferences.value.browserAccountLastRead == local.browserAccountLastRead)

            let exported = file.deletingLastPathComponent().appendingPathComponent("export.json")
            try preferences.export(to: exported)
            let portable = try Data(contentsOf: exported)
            let fields = try #require(JSONSerialization.jsonObject(with: portable) as? [String: Any])
            let excluded = ["googleBrowserLoginEnabled", "googleBrowserNoticeVersion", "googleBrowserName",
                            "youtubeBrowserReadPaused", "browserAccountLastRead"]
            #expect(Set(fields.keys).isDisjoint(with: excluded))
            let decoded = try JSONDecoder().decode(FlayerPreferences.self, from: portable)
            #expect(decoded.browserAccountsSetting == .off && decoded.browserAccountLastRead == nil)

            preferences.reset()
            #expect(model.sectionState == .off && model.lastReadAt == nil)
            #expect(!model.youtubeIsPaused)
        }
    }
}
