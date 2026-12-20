import AppKit
import Foundation
import Testing
@testable import Flayer

/// Settings › 账号 (spec 1): what the pane draws for each state of the browser sign-in and of the platform rows.
@MainActor
@Suite("Accounts pane display")
struct AccountsPaneDisplayTests {
    private static let readAt = Date(timeIntervalSince1970: 1_790_000_000)

    private func display(_ phase: AccountsPaneDisplay.Phase, enabled: Bool = true, effective: YtDlpBrowser? = .chrome,
                         states: [String: AccountsPaneDisplay.RowState] = [:]) -> AccountsPaneDisplay {
        AccountsPaneDisplay(isEnabled: enabled, phase: phase, browserSelection: effective?.rawValue ?? "",
                            defaultInfo: .init(appName: "Safari", browser: .safari), installed: [.safari, .chrome, .firefox],
                            effectiveBrowser: effective, rows: AccountsPaneDisplay.rows(states), now: Self.readAt.addingTimeInterval(600))
    }

    private func zh<T>(_ body: () throws -> T) rethrows -> T { try FlayerL10n.$override.withValue(.zhHans) { try body() } }

    @Test func everyRowStateHasExactlyOneActionAndItsText() {
        zh {
            let expected: [(AccountsPaneDisplay.RowState, String, AccountRowAction)] = [
                (.signedOut, "未登录", .signIn), (.signedIn, "已登录", .signOut), (.hasLoginInfo, "有登录信息", .signOut),
                (.browserSignedIn, "已通过浏览器登录", .signOut), (.needsSignIn, "需要重新登录", .signIn),
            ]
            for (state, text, action) in expected {
                let row = AccountsPaneDisplay.Row(id: "bilibili", name: "Example", brandHex: 0, state: state)
                #expect(AccountsSettingsPane.statusText(row) == text)
                #expect(AccountsSettingsPane.action(for: state) == action)
            }
            let waiting = AccountsPaneDisplay.Row(id: "youtube", name: "YouTube", brandHex: 0, state: .signedOut, awaitsRead: true)
            #expect(AccountsSettingsPane.statusText(waiting) == "在浏览器中登录后按“读取”")
            #expect(AccountsSettingsPane.action(for: waiting.state) == .signIn)
        }
    }

    @Test func theBackEndsRowStatesMapToThePanesFive() {
        #expect(AccountsPaneDisplay.rowState(.ownStore(.signedOut)) == .signedOut)
        #expect(AccountsPaneDisplay.rowState(.ownStore(.signedIn)) == .signedIn)
        #expect(AccountsPaneDisplay.rowState(.ownStore(.hasLoginInfo)) == .hasLoginInfo)
        #expect(AccountsPaneDisplay.rowState(.browserLoginInfo) == .hasLoginInfo)
        #expect(AccountsPaneDisplay.rowState(.verifiedInBrowser) == .browserSignedIn)
        #expect(AccountsPaneDisplay.rowState(.browserReadFailed) == .needsSignIn)
    }

    @Test func theReadCaptionFollowsThePhase() {
        zh {
            #expect(display(.neverRead).readCaption == "还没有读取过。读取时 macOS 可能会请求权限。")
            #expect(display(.reading(.chrome)).readCaption == "正在读取 Chrome… 如果出现钥匙串提示，请点“允许”。")
            #expect(display(.reading(.safari)).readCaption == "正在读取 Safari…", "Safari keeps no key in the Keychain")
            let time = AccountsReadTime.text(Self.readAt, now: Self.readAt.addingTimeInterval(600))
            #expect(display(.read(at: Self.readAt, browser: "Chrome", signedIn: [], problems: [])).readCaption == "上次读取：" + time)
            #expect(display(.failed(at: Self.readAt, .safariFullDiskAccess)).readCaption == "上次读取：" + time + " · 未能读取")
        }
    }

    @Test func noResultRowsWhileOffBeforeTheFirstReadOrWhileReading() {
        let read = AccountsPaneDisplay.Phase.read(at: Self.readAt, browser: "Chrome", signedIn: ["A"], problems: [])
        #expect(display(read, enabled: false).resultRows.isEmpty)
        #expect(display(.neverRead).resultRows.isEmpty)
        #expect(display(.reading(.chrome)).resultRows.isEmpty)
        #expect(display(read).resultRows.count == 1)
    }

    @Test func aFinishedReadListsItsPlatformsOrSaysNoneWasFound() {
        zh {
            let ok = display(.read(at: Self.readAt, browser: "Chrome", signedIn: ["哔哩哔哩", "YouTube"], problems: [])).resultRows
            #expect(ok == [.init(tone: .success, main: "已登录 2 个平台：哔哩哔哩、YouTube")])
            let none = display(.read(at: Self.readAt, browser: "Chrome", signedIn: [], problems: [])).resultRows
            #expect(none == [.init(tone: .warning, main: "浏览器里没有找到可用的登录。先在 Chrome 中登录要用的平台，再读取一次。")])
            let partial = display(.read(at: Self.readAt, browser: "Chrome", signedIn: ["哔哩哔哩"],
                                        problems: [.init(name: "微博", reason: "浏览器里的登录已过期"), .init(name: "CHZZK", reason: "写入 Flayer 的登录存储失败")]))
            #expect(partial.resultRows.count == 2)
            #expect(partial.resultRows.last == .init(tone: .warning, main: "2 个平台没有登录",
                                                      detail: "微博：浏览器里的登录已过期。CHZZK：写入 Flayer 的登录存储失败。"))
            #expect(partial.announcement == "已登录 1 个平台")
        }
    }

    @Test(arguments: FlayerL10n.Language.allCases)
    func platformReasonsUseTheSpacingOfTheLanguage(_ language: FlayerL10n.Language) {
        FlayerL10n.$override.withValue(language) {
            let problems = ["A", "B", "C"].map { AccountsPaneDisplay.Problem(name: $0, reason: "x") }
            let rows = display(.read(at: Self.readAt, browser: "Chrome", signedIn: [], problems: problems)).resultRows
            let sentences = problems.map { FL("\(verbatim: $0.name)：\(verbatim: $0.reason)。") }
            let separator = [.zhHans, .zhHant, .ja].contains(language) ? "" : " "
            #expect(rows.last?.detail == sentences.joined(separator: separator))
        }
    }

    @Test func oneSignedInPlatformAndOneProblemUseTheSingularSentences() {
        func rows(_ language: FlayerL10n.Language) -> (ok: String, problem: String, announcement: String) {
            FlayerL10n.$override.withValue(language) {
                let read = display(.read(at: Self.readAt, browser: "Chrome", signedIn: ["Bilibili"],
                                         problems: [.init(name: "Weibo", reason: "x")]))
                return (read.resultRows[0].main, read.resultRows[1].main, read.announcement ?? "")
            }
        }
        #expect(rows(.zhHans) == ("已登录 1 个平台：Bilibili", "1 个平台没有登录", "已登录 1 个平台"))
        #expect(rows(.en) == ("Signed in to 1 platform: Bilibili", "1 platform not signed in", "Signed in to 1 platform"))
        #expect(rows(.de) == ("Bei 1 Plattform angemeldet: Bilibili", "1 Plattform nicht angemeldet", "Bei 1 Plattform angemeldet"))
        #expect(rows(.ru) == ("Выполнен вход на 1 платформе: Bilibili", "Не выполнен вход на 1 платформе", "Выполнен вход на 1 платформе"))
        // Two keep the plural sentences.
        FlayerL10n.$override.withValue(.en) {
            let two = display(.read(at: Self.readAt, browser: "Chrome", signedIn: ["A", "B"], problems: [.init(name: "C", reason: "x"), .init(name: "D", reason: "y")]))
            #expect(two.resultRows[0].main == "Signed in to 2 platforms: A, B")
            #expect(two.resultRows[1].main == "2 platforms not signed in")
        }
    }

    @Test func theLapsedStatusIsAStateNotTheWordsOfTheButtonBesideIt() {
        for language in FlayerL10n.Language.allCases where language != .zhHans && language != .zhHant {
            FlayerL10n.$override.withValue(language) {
                let row = AccountsPaneDisplay.Row(id: "weibo", name: "Weibo", brandHex: 0, state: .needsSignIn)
                let status = AccountsSettingsPane.statusText(row).lowercased()
                #expect(status != FL("登录").lowercased() && !status.isEmpty, "\(language)")
                #expect(!status.hasPrefix(FL("登录").lowercased() + " "), "\(language): \(status)")
            }
        }
        FlayerL10n.$override.withValue(.en) {
            let row = AccountsPaneDisplay.Row(id: "weibo", name: "Weibo", brandHex: 0, state: .needsSignIn)
            #expect(AccountsSettingsPane.statusText(row) == "Needs new sign-in")
        }
    }

    @Test func theNoticeSymbolColumnIsWiderThanEverySymbolAndGrowsWithTheTextScale() {
        let font = FlayerFit.nsFont(.surfaceBody, scale: 1, emphasized: false)
        let width = FlayerMetrics.noticeGlyphWidth(textScale: 1)
        for point in BrowserAccountsNoticeText.points {
            let configuration = NSImage.SymbolConfiguration(pointSize: font.pointSize, weight: .regular)
            let image = NSImage(systemSymbolName: point.symbol, accessibilityDescription: nil)?.withSymbolConfiguration(configuration)
            #expect((image?.size.width ?? .infinity) <= width, "\(point.symbol) fits the column")
        }
        #expect(FlayerMetrics.noticeGlyphWidth(textScale: 1.3) > width)
    }

    @Test func eachFailureSaysWhatHappenedAndOnlySafariOffersSystemSettings() {
        zh {
            let fda = AccountsPaneDisplay.row(for: .safariFullDiskAccess)
            #expect(fda.main == "Safari 的登录数据受系统保护" && fda.opensFullDiskAccess)
            let keychain = AccountsPaneDisplay.row(for: .keychainDenied(browser: "Chrome"))
            #expect(keychain.main == "没有获得钥匙串访问权限" && !keychain.opensFullDiskAccess)
            #expect(keychain.detail == "读取 Chrome 的登录需要钥匙串里的“Chrome Safe Storage”。再按一次“读取”，在提示中点“允许”。")
            #expect(AccountsPaneDisplay.row(for: .browserMissing(browser: "Firefox")) == .init(tone: .warning, main: "这台 Mac 上没有找到 Firefox", detail: "请选择其他浏览器。"))
            #expect(AccountsPaneDisplay.row(for: .noProfile(browser: "Chrome")).main == "Chrome 里没有可用的个人资料")
            #expect(AccountsPaneDisplay.row(for: .generic(browser: "Chrome", reason: "Reason.")) == .init(tone: .warning, main: "未能读取 Chrome", detail: "Reason."))
            #expect(AccountsPaneDisplay.failure(.cookieStoreUnreadable(.safariFullDiskAccess), browser: "Safari") == .safariFullDiskAccess)
            #expect(AccountsPaneDisplay.failure(.cookieStoreUnreadable(.keychainAccess), browser: "Chrome") == .keychainDenied(browser: "Chrome"))
            #expect(AccountsPaneDisplay.failure(.cookieStoreUnreadable(.browserNotInstalled), browser: "Firefox") == .browserMissing(browser: "Firefox"))
            #expect(AccountsPaneDisplay.failure(.cookieStoreUnreadable(.safariStoreMissing), browser: "Safari") == .noProfile(browser: "Safari"))
            #expect(AccountsPaneDisplay.failure(.timedOut, browser: "Chrome")
                    == .generic(browser: "Chrome", reason: BrowserAccountsPaneModel.Failure.importFailed(.timedOut).recoveryHint ?? ""))
        }
    }

    @Test func theReadTimeSaysTodayYesterdayOrTheDate() throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = try #require(TimeZone(identifier: "UTC"))
        let now = try #require(calendar.date(from: DateComponents(year: 2026, month: 11, day: 20, hour: 15)))
        zh {
            #expect(AccountsReadTime.text(now.addingTimeInterval(-3600), now: now, calendar: calendar).hasPrefix("今天 "))
            #expect(AccountsReadTime.text(now.addingTimeInterval(-86_400), now: now, calendar: calendar).hasPrefix("昨天 "))
            let older = AccountsReadTime.text(now.addingTimeInterval(-3 * 86_400), now: now, calendar: calendar)
            #expect(!older.hasPrefix("今天") && !older.hasPrefix("昨天"))
        }
    }

    @Test func theRowButtonWidthFitsBothTitlesAndGrowsWithTheTextScale() {
        let font = FlayerFit.nsFont(.cardCaption, scale: 1, emphasized: true)
        let width = FlayerMetrics.accountRowButtonMinWidth(textScale: 1)
        for title in [FL("登录"), FL("退出登录")] {
            #expect(width >= FlayerFit.textWidth(title, font: font) + 2 * FlayerMetrics.chipPadding)
        }
        #expect(FlayerMetrics.accountRowButtonMinWidth(textScale: 1.3) > width)
    }

    // MARK: From the back-end model

    private struct SignedInProbe: LiveToolRunning {
        func run(executable: URL, arguments: [String], timeout: TimeInterval, privateDirectory: URL?) async throws -> LiveToolOutput {
            LiveToolOutput(stdout: Data(YouTubeBrowserSessionCheck.successMarker.utf8), exitCode: 0)
        }
    }

    private struct UnusedCredentials: MediaServerTokenStoring {
        func token(for account: String) throws -> String? { throw CocoaError(.featureUnsupported) }
        func setToken(_ token: String?, for account: String) throws { throw CocoaError(.featureUnsupported) }
    }

    @MainActor private final class Imports {
        var failure: BrowserCookieImportFailure?
        var ownStates: [String: AccountSignIn] = ["huya": .hasLoginInfo]
    }

    @Test func theModelsStateBecomesThePanesValue() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("flayer-accounts-display-" + UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let preferences = FlayerPreferencesStore(fileURL: directory.appendingPathComponent("preferences.json"), mediaServerTokens: UnusedCredentials())
        let imports = Imports()
        let youtube = YouTubeBrowserAccountModel(checker: .init(executable: directory.appendingPathComponent("helper-fixture"), runner: SignedInProbe()),
                                                 now: { Self.readAt })
        let model = BrowserAccountsPaneModel(preferences: preferences, youTube: youtube, defaultBrowser: { .chrome },
                                            importBrowser: { _ in
                                                if let failure = imports.failure { throw failure }
                                                imports.ownStates["bilibili"] = .signedIn
                                                return .init(platforms: ["bilibili": .imported(count: 2, state: .signedIn), "kick": .notSignedIn,
                                                                         "chzzk": .skipped(.sharedAccountDomain), "youtube": .skipped(.youtubeAtPlayback)],
                                                             hasYouTubeCookies: true, readAt: Self.readAt)
                                            },
                                            ownSignIn: { imports.ownStates[$0.id] ?? .signedOut }, clearOwnStore: { imports.ownStates[$0] = .signedOut })
        try await FlayerL10n.$override.withValue(.zhHans) {
            @MainActor func make(failedAt: Date? = nil, awaits: Bool = false, missing: String? = nil) -> AccountsPaneDisplay {
                .make(model: model, defaultInfo: .init(appName: "Chrome", browser: .chrome), installed: [.chrome], failedAt: failedAt,
                      awaitsYouTubeRead: awaits, youTubeBrowserMissing: missing, now: Self.readAt.addingTimeInterval(600))
            }
            await model.refresh()
            var value = make()
            #expect(!value.isEnabled && value.phase == .neverRead && value.resultRows.isEmpty)
            #expect(value.rows.first { $0.id == "huya" }?.state == .hasLoginInfo)
            #expect(value.rows.first { $0.id == "huya" }?.help == "这个平台无法确认登录是否仍然有效")
            #expect(make(awaits: true).rows.first { $0.id == "youtube" }?.awaitsRead == true)
            #expect(make(awaits: true).rows.first { $0.id == "bilibili" }?.awaitsRead == false)

            model.requestEnabled(true)
            #expect(model.confirmConsent(browser: nil))
            value = make()
            #expect(value.isEnabled && value.canRead && value.effectiveBrowser == .chrome && value.browserSelection == "")
            await model.read()
            value = make()
            let bilibili = try #require(LoginPlatforms.platform("bilibili")).displayName
            let youTubeName = try #require(LoginPlatforms.platform("youtube")).displayName
            // CHZZK is skipped on every read (shared Naver account domain) and is not reported as a problem.
            #expect(value.phase == .read(at: Self.readAt, browser: "Chrome", signedIn: [bilibili, youTubeName], problems: []))
            #expect(value.rows.first { $0.id == "bilibili" }?.state == .signedIn)
            #expect(value.rows.first { $0.id == "bilibili" }?.help?.hasPrefix("从 Chrome 读取于 ") == true)
            #expect(value.rows.first { $0.id == "youtube" }?.state == .browserSignedIn)
            #expect(value.rows.first { $0.id == "youtube" }?.help == "播放时读取 Chrome 中的 Google 登录，Flayer 不保存")
            #expect(make(missing: "Chrome").resultRows.last == .init(tone: .warning, main: "这台 Mac 上没有找到 Chrome"))

            imports.failure = .cookieStoreUnreadable(.keychainAccess)
            await model.read()
            value = make(failedAt: Self.readAt)
            #expect(value.phase == .failed(at: Self.readAt, .keychainDenied(browser: "Chrome")))
            #expect(value.resultRows.first?.main == "没有获得钥匙串访问权限")

            model.requestEnabled(false)
            value = make()
            #expect(!value.isEnabled && value.resultRows.isEmpty)
            #expect(value.rows.first { $0.id == "bilibili" }?.state == .signedIn, "switching off keeps imported logins")
        }
    }
}

@Suite("Accounts pane strings")
struct AccountsPaneStringsTests {
    static let added: [String] = [
        "%@ 个平台没有登录",
        "1 个平台没有登录",
        "已登录 1 个平台",
        "已登录 1 个平台：%@",
        "登录 退出登录 账号 帐号 哔哩哔哩 抖音 youtube google 谷歌 浏览器 cookie 登录状态 读取 从浏览器登录",
        "%@ 里没有可用的个人资料",
        "%@：%@。",
        "Flayer 没有保存 Google 的登录，无法替你退出 Google 账号。停止后，播放 YouTube 时不再读取浏览器。要退出 Google，请在 %@ 中退出。",
        "Google / YouTube 的登录从不保存；播放 YouTube 地址时，由解析器临时读取浏览器。",
        "Safari 的登录数据受系统保护",
        "Safari 需要“完全磁盘访问权限”；Chrome、Edge、Brave 等会弹出钥匙串提示，由你决定是否允许。",
        "上次读取：%@",
        "上次读取：%@ · 未能读取",
        "不保存什么：",
        "之后再按“读取”，会重新从浏览器登录。",
        "今天 %@",
        "从 %@ 读取于 %@",
        "从浏览器登录",
        "保存什么：",
        "停止为 YouTube 使用浏览器登录？",
        "停止使用",
        "只保留列表中各平台的登录 Cookie，存进 Flayer 自己的登录存储，和在 Flayer 中登录一样。",
        "只在你按“读取”时，读取所选浏览器的 Cookie 一次。",
        "只有在“设置 › 账号”中开启“使用浏览器中的登录状态”并按“读取”时，Flayer 才读取浏览器。不绕过登录、付费或 DRM。",
        "只清除 Flayer 中%@的登录数据，不影响其他平台，也不影响浏览器。",
        "同意并继续",
        "在浏览器中登录后按“读取”",
        "已登录 %@ 个平台",
        "已登录 %@ 个平台：%@",
        "平台",
        "平台可能把这种访问视为异常并限制账号，YouTube 建议用备用 Google 账号。随时可以逐个“退出登录”，或关闭这个开关。",
        "开启后，按一次“读取”就能登录在浏览器里已登录的平台。开启前请看完下面几点。",
        "打开一次这个浏览器并登录后再读取。",
        "打开系统设置…",
        "按一次“读取”，登录下方所有在浏览器里已登录的平台。默认关闭。",
        "播放时读取 %@ 中的 Google 登录，Flayer 不保存",
        "昨天 %@",
        "有些 Cookie 未能读取",
        "未能确认 YouTube 登录",
        "未能读取 %@",
        "正在读取",
        "正在读取 %@…",
        "正在读取 %@… 如果出现钥匙串提示，请点“允许”。",
        "每个平台使用独立的网页数据。在“设置 › 账号”中开启“使用浏览器中的登录状态”并按“读取”，可从浏览器登录这些平台。清除后需要重新登录该平台。",
        "没有获得钥匙串访问权限",
        "浏览器里没有找到可用的登录。先在 %@ 中登录要用的平台，再读取一次。",
        "浏览器里的登录已过期",
        "清除 Flayer 中所有平台的登录数据，并停止为 YouTube 读取浏览器。不影响浏览器本身。",
        "清除所有平台在 Flayer 中的登录数据。不影响浏览器。",
        "登录信息保存在 Flayer 自己的登录存储里；从浏览器读取的登录和在 Flayer 中登录一样。YouTube 例外：Google 的登录不保存，播放时由解析器读取浏览器。",
        "登录在 %@，Flayer 不导入整个账号",
        "直播和网页解析按平台自动设置请求头；只有在“设置 › 账号”中开启“使用浏览器中的登录状态”并按“读取”时，Flayer 才读取浏览器。不绕过登录、付费或 DRM。",
        "系统提示：",
        "系统默认浏览器 Flayer 无法读取，请选择一个浏览器。",
        "请在“设置 › 账号”中开启“使用浏览器中的登录状态”，在浏览器里登录 YouTube 后按“读取”。",
        "请在“隐私与安全性 › 完全磁盘访问权限”中打开 Flayer，然后再读取一次。",
        "请选择其他浏览器。",
        "读取 %@ 中的登录状态",
        "读取 %@ 的登录需要钥匙串里的“%@ Safe Storage”。再按一次“读取”，在提示中点“允许”。",
        "读取什么：",
        "读取登录状态",
        "还没有读取过。读取时 macOS 可能会请求权限。",
        "这个平台无法确认登录是否仍然有效",
        "这台 Mac 上没有找到 %@",
        "退出%@",
        "需要重新登录",
        "风险与撤销：",
    ]
    static let removed: [String] = [
        "登录 退出登录 账号 帐号 哔哩哔哩 抖音 youtube google 谷歌 浏览器 cookie 登录状态",
        "Chrome 系浏览器（Chrome、Edge、Brave、Vivaldi、Opera、Chromium）：钥匙串访问提示，请求读取该浏览器的 Cookie 加密密钥。Safari：可能需要在“隐私与安全性”中给 Flayer 完全磁盘访问权限。这些提示由你自己回答，Flayer 不会绕过它们。",
        "macOS 可能会询问",
        "上次读取",
        "会发生什么",
        "你可在“设置 › 账号”中选择从浏览器读取登录状态。不绕过登录、付费或 DRM。",
        "先在浏览器里登录 Google，再回来继续。",
        "关闭开关可停止读取。要删除已导入的登录，请在对应平台选择“退出登录”。这不会让浏览器退出；下次按“读取”可重新导入。",
        "在浏览器中打开 YouTube 登录",
        "如何关闭",
        "平台可能将从 Flayer 使用浏览器登录状态视为异常访问，并限制或停用账号。",
        "平台登录",
        "开启前需确认风险并选择浏览器。",
        "我了解风险，开启",
        "我已登录，继续",
        "按“读取”时，辅助程序会把所选浏览器的 Cookie 暂存到私人临时文件，读取后删除。Flayer 只将支持导入的平台的登录相关 Cookie 保存在各自的登录存储中，和在 Flayer 中登录一样。",
        "支持导入的平台",
        "每个平台使用独立的网页数据。你可在“设置 › 账号”中选择从浏览器导入支持的平台的登录状态。清除后需要重新登录该平台。",
        "每个平台在 Flayer 中有独立的登录存储。",
        "没有找到这个浏览器。",
        "没有等待重试的操作。",
        "浏览器登录状态",
        "清除 Flayer 中所有平台的登录数据。浏览器中的登录仍然有效。",
        "清除所有平台在 Flayer 中的登录数据。",
        "直播和网页解析按平台自动设置请求头；可在“设置 › 账号”中选择从浏览器读取登录状态。不会绕过登录、付费或 DRM；令牌只保存在钥匙串中。",
        "系统默认浏览器 Flayer 无法读取，请选择一个浏览器。选择之前这个选项不会生效。",
        "请在所选浏览器中登录 YouTube，然后在“设置 › 账号”中读取浏览器登录状态。",
        "读取后会单独检查 YouTube 登录。播放 YouTube 时，解析器会再次读取所选浏览器。Google 和 YouTube 的 Cookie 不会保存在 Flayer 的登录存储中。",
        "风险",
    ]

    @Test(arguments: ["de", "en", "es", "fr", "ja", "ko", "pt-BR", "ru", "zh-Hant"])
    func everyNewStringIsTranslatedAndEveryRemovedOneIsGone(language: String) throws {
        let url = FlayerLocalizationTests.root.appendingPathComponent("Sources/Flayer/Resources/Localization/\(language).json")
        let file = try #require(try JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
        let table = try #require(file["strings"] as? [String: String])
        for key in Self.added {
            let value = try #require(table[key], "\(language) lacks \(key)")
            #expect(!value.trimmingCharacters(in: .whitespaces).isEmpty
                    && value.components(separatedBy: "%@").count == key.components(separatedBy: "%@").count, "\(language): \(key)")
        }
        for key in Self.removed { #expect(table[key] == nil, "\(language) still has \(key)") }
    }
}
