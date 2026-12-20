import Foundation
import Testing
import WebKit
@testable import Flayer

private func cookie(_ name: String, _ value: String = "FIXTURE-VALUE", domain: String, expires: Date? = nil) -> HTTPCookie {
    var properties: [HTTPCookiePropertyKey: Any] = [.domain: domain, .path: "/", .name: name, .value: value, .secure: "TRUE"]
    if let expires { properties[.expires] = expires }
    return HTTPCookie(properties: properties)!
}

private func platform(_ id: String) -> LoginPlatform { LoginPlatforms.platform(id)! }

@Suite("Accounts: platform table and sign-in state")
struct AccountsStateTests {
    @Test func everyRowIsACataloguePlatformWithHttpsAddressesInItsOwnDomains() {
        let ids = LoginPlatforms.all.map(\.id)
        #expect(Set(ids).count == ids.count)
        for platform in LoginPlatforms.all {
            #expect(LivePlatformMatcher.catalog.contains { $0.id == platform.id }, "\(platform.id) has a store")
            #expect(LivePlatformMatcher.cookieDomains[platform.id] != nil, "\(platform.id) has cookie domains")
            #expect(platform.loginURL.scheme == "https")
            if platform.id != "youtube" {
                let host = platform.loginURL.host ?? ""
                #expect(LoginNavigation.decide(platform.loginURL, platform: platform) == .allow, "\(platform.id): \(host)")
            }
            #expect(!platform.displayName.isEmpty)
        }
        #expect(LoginNavigation.decide(platform("youtube").loginURL, platform: platform("youtube")) == .googleSignIn)
    }

    @Test func theSignInStateRuleOfEachPlatformWithSyntheticCookies() {
        // Named rules.
        #expect(LoginState.evaluate([cookie("SESSDATA", domain: ".bilibili.com")], platform: platform("bilibili")) == .signedIn)
        #expect(LoginState.evaluate([cookie("buvid3", domain: ".bilibili.com"), cookie("b_nut", domain: ".bilibili.com")], platform: platform("bilibili")) == .signedOut,
                "visitor cookies are not a login")
        #expect(LoginState.evaluate([cookie("sessionid", domain: ".douyin.com")], platform: platform("douyin")) == .signedIn)
        #expect(LoginState.evaluate([cookie("LOGIN_INFO", domain: ".youtube.com")], platform: platform("youtube")) == .signedIn)
        #expect(LoginState.evaluate([cookie("__Secure-3PSID", domain: ".google.com")], platform: platform("youtube")) == .signedIn)
        #expect(LoginState.evaluate([cookie("NID", domain: ".google.com")], platform: platform("youtube")) == .signedOut)
        #expect(LoginState.evaluate([cookie("auth-token", domain: ".twitch.tv")], platform: platform("twitch")) == .signedIn)
        #expect(LoginState.evaluate([cookie("unique_id", domain: ".twitch.tv")], platform: platform("twitch")) == .signedOut)
        #expect(LoginState.evaluate([cookie("user_session", domain: ".nicovideo.jp")], platform: platform("niconico")) == .signedIn)
        #expect(LoginState.evaluate([cookie("NID_SES", domain: ".naver.com")], platform: platform("chzzk")) == .signedIn)
        #expect(LoginState.evaluate([cookie("sid_tt", domain: ".tiktok.com")], platform: platform("tiktok")) == .signedIn)
        // Platforms without a reliable name: a credential-looking cookie gives "has login information", never "signed in".
        #expect(LoginState.evaluate([cookie("udb_passport", domain: ".huya.com")], platform: platform("huya")) == .hasLoginInfo)
        #expect(LoginState.evaluate([cookie("acf_auth", domain: ".douyu.com")], platform: platform("douyu")) == .hasLoginInfo)
        #expect(LoginState.evaluate([cookie("kick_session", domain: "kick.com"), cookie("guid", domain: "kick.com")], platform: platform("kick")) == .signedOut,
                "session and id cookies exist for anonymous visitors")
        #expect(LoginState.evaluate([], platform: platform("kuaishou")) == .signedOut)
    }

    @Test func cookiesThatDoNotCountAreIgnored() {
        let bilibili = platform("bilibili")
        #expect(LoginState.evaluate([cookie("SESSDATA", domain: ".example.org")], platform: bilibili) == .signedOut, "another domain")
        #expect(LoginState.evaluate([cookie("SESSDATA", domain: ".bilibili.com.example.org")], platform: bilibili) == .signedOut, "look-alike domain")
        #expect(LoginState.evaluate([cookie("SESSDATA", "", domain: ".bilibili.com")], platform: bilibili) == .signedOut, "empty value")
        #expect(LoginState.evaluate([cookie("SESSDATA", domain: ".bilibili.com", expires: Date(timeIntervalSinceNow: -60))], platform: bilibili) == .signedOut, "expired")
        #expect(LoginState.evaluate([cookie("SESSDATA", domain: ".bilibili.com", expires: Date(timeIntervalSinceNow: 3600))], platform: bilibili) == .signedIn)
        // A cookie of one platform does not sign another one in.
        #expect(LoginState.evaluate([cookie("sessionid", domain: ".douyin.com")], platform: platform("tiktok")) == .signedOut)
    }

    @Test func aPlaceholderValueIsNotASignIn() {
        for value in ["", "deleted", "DELETED", "0", "null", "undefined", " deleted "] {
            #expect(LoginState.evaluate([cookie("SESSDATA", value, domain: ".bilibili.com")], platform: platform("bilibili")) == .signedOut, "'\(value)'")
            #expect(LoginState.evaluate([cookie("user_session", value, domain: ".nicovideo.jp")], platform: platform("niconico")) == .signedOut, "'\(value)'")
            #expect(LoginState.evaluate([cookie("auth-token", value, domain: ".twitch.tv")], platform: platform("twitch")) == .signedOut, "'\(value)'")
            #expect(!NativeLiveResolver.hasLogin([cookie("SESSDATA", value, domain: ".bilibili.com")], platformID: "bilibili"), "'\(value)'")
        }
        #expect(LoginState.evaluate([cookie("SESSDATA", "a0", domain: ".bilibili.com")], platform: platform("bilibili")) == .signedIn)
        #expect(NativeLiveResolver.hasLogin([cookie("SESSDATA", domain: ".bilibili.com")], platformID: "bilibili"))
    }

    @Test func aNearBlackBrandColourGetsAVisibleOutline() {
        #expect(FlayerBrandDot.isDarkBrand(0x252525), "Niconico")
        #expect(!FlayerBrandDot.isDarkBrand(0xFB7299) && !FlayerBrandDot.isDarkBrand(0x9146FF))
    }

    @Test func aBrandDotCloseToItsGroundGetsTheRingInThatAppearance() {
        #expect(FlayerBrandDot.needsRing(0x252525, dark: true), "Niconico on a dark ground")
        #expect(!FlayerBrandDot.needsRing(0x252525, dark: false))
        #expect(FlayerBrandDot.needsRing(0xFFFFFF, dark: false) && !FlayerBrandDot.needsRing(0xFFFFFF, dark: true))
        for hex: UInt32 in [0xFB7299, 0x9146FF, 0xD91F43] { #expect(!FlayerBrandDot.needsRing(hex, dark: true) && !FlayerBrandDot.needsRing(hex, dark: false), "\(hex)") }
    }

    @Test func theAutomaticCloseRule() {
        let bilibili = platform("bilibili"), huya = platform("huya")
        #expect(LoginCompletion.shouldClose(platform: bilibili, wasSignedIn: false, now: .signedIn))
        #expect(!LoginCompletion.shouldClose(platform: bilibili, wasSignedIn: true, now: .signedIn), "a window opened on an existing sign-in waits for 完成")
        #expect(!LoginCompletion.shouldClose(platform: bilibili, wasSignedIn: false, now: .signedOut))
        #expect(!LoginCompletion.shouldClose(platform: huya, wasSignedIn: false, now: .hasLoginInfo), "no reliable cookie, no automatic close")
    }

    @Test func thePlatformOfAPage() {
        #expect(LoginPlatforms.platform(forPage: URL(string: "https://www.bilibili.com/video/BV1Ab4y1c7De")!)?.id == "bilibili")
        #expect(LoginPlatforms.platform(forPage: URL(string: "https://youtu.be/abc")!)?.id == "youtube")
        #expect(LoginPlatforms.platform(forPage: URL(string: "https://example.com/video")!) == nil)
        #expect(LoginPlatforms.platform(forPage: URL(string: "https://bilibili.com.example.org/video")!) == nil)
    }
}

@Suite("Accounts: where the sign-in window may go")
struct LoginNavigationTests {
    private func decide(_ text: String, _ id: String = "bilibili") -> LoginNavigationDecision { LoginNavigation.decide(URL(string: text)!, platform: platform(id)) }

    @Test func ownDomainsAndPartnersAreLoaded() {
        #expect(decide("https://passport.bilibili.com/login") == .allow)
        #expect(decide("https://www.bilibili.com/") == .allow)
        #expect(decide("https://bilibili.com/") == .allow)
        #expect(decide("https://xui.ptlogin2.qq.com/cgi-bin/xlogin") == .allow, "a listed sign-in partner")
        #expect(decide("https://api.weibo.com/oauth2/authorize") == .allow)
        #expect(decide("about:blank") == .allow)
        #expect(decide("https://www.twitch.tv/login", "twitch") == .allow)
    }

    @Test func everythingElseIsNotLoaded() {
        #expect(decide("https://example.org/") == .blocked(host: "example.org"))
        #expect(decide("https://www.twitch.tv/", "bilibili") == .blocked(host: "www.twitch.tv"), "another platform's domain")
        #expect(decide("http://passport.bilibili.com/login") == .blocked(host: "passport.bilibili.com"), "not https")
        #expect(decide("https://passport.bilibili.com:8443/login") == .blocked(host: "passport.bilibili.com"), "another port")
        #expect(decide("https://passport.bilibili.com:443/login") == .allow)
        #expect(decide("https://user:secret@passport.bilibili.com/login") == .blocked(host: "passport.bilibili.com"), "credentials in the address")
        #expect(decide("https://passport.bilibili.com@evil.example.org/login") == .blocked(host: "evil.example.org"))
        #expect(decide("data:text/html,hello") == .blocked(host: "data"))
        #expect(decide("file:///etc/hosts") == .blocked(host: "file"))
        #expect(decide("javascript:alert(1)") == .blocked(host: "javascript"))
    }

    @Test func lookAlikeHostsAreNotThePlatforms() {
        for host in ["bilibili.com.example.org", "notbilibili.com", "bilibili.com.evil.cn", "www.bilibili.com.cn", "xbilibili.com", "bilibili-com.example.org", "qq.com.example.org", "evilqq.com"] {
            #expect(decide("https://\(host)/login") == .blocked(host: host), "\(host)")
        }
        #expect(decide("https://youtube.com.example.org/", "youtube") == .blocked(host: "youtube.com.example.org"))
    }

    @Test func googleSignInIsNeverLoadedAndYouTubeHasNoOtherWayInThroughGoogle() {
        #expect(decide("https://accounts.google.com/ServiceLogin?service=youtube", "youtube") == .googleSignIn)
        #expect(decide("https://accounts.google.com/", "bilibili") == .googleSignIn)
        #expect(decide("https://ACCOUNTS.GOOGLE.COM./o/oauth2", "twitch") == .googleSignIn)
        #expect(decide("https://www.youtube.com/", "youtube") == .allow)
        #expect(decide("https://www.google.com/", "youtube") == .blocked(host: "www.google.com"), "google.com is not YouTube's own domain")
        #expect(decide("https://accounts.google.com.example.org/", "youtube") == .blocked(host: "accounts.google.com.example.org"))
        for platform in LoginPlatforms.all {
            #expect(!platform.partnerDomains.contains { $0.contains("google") }, "\(platform.id): no Google partner")
        }
    }

    @MainActor @Test func theWindowModelKeepsTheNoticeForTheLastRefusal() {
        let model = LoginWindowModel(platform: platform("bilibili"))
        #expect(model.allowsMainFrame(URL(string: "https://passport.bilibili.com/login")!) && model.notice == nil)
        #expect(!model.allowsMainFrame(URL(string: "https://login.example.org/")!))
        #expect(model.notice == .blocked(host: "login.example.org"))
        #expect(model.allowsMainFrame(URL(string: "https://www.bilibili.com/")!) && model.notice == nil, "a later allowed page clears the line")
        #expect(!model.allowsMainFrame(URL(string: "https://accounts.google.com/x")!) && model.notice == .googleSignIn)
        model.showAddress(URL(string: "https://passport.bilibili.com/login"))
        #expect(model.host == "passport.bilibili.com" && model.isSecure)
        model.showAddress(URL(string: "http://example.org/"))
        #expect(model.host == "example.org" && !model.isSecure)
        model.showAddress(nil)
        #expect(model.host.isEmpty)
    }
}

@MainActor
@Suite("Accounts: retry once, sign-out, pane list")
struct AccountsFlowTests {
    @Test func theRetryRunsOnceHoweverOftenItIsAsked() {
        var count = 0
        let retry = LoginRetryOnce { count += 1 }
        #expect(retry.isPending)
        #expect(retry.run() && !retry.run() && !retry.run())
        #expect(count == 1 && !retry.isPending)
        var cancelledCount = 0
        let cancelled = LoginRetryOnce { cancelledCount += 1 }
        cancelled.cancel()
        #expect(!cancelled.run() && cancelledCount == 0)
    }

    @Test func thePendingActionIsSharedExpiresAndIsReplacedWithoutRunning() {
        var first = 0, second = 0
        let a = LoginRetryOnce { first += 1 }, b = LoginRetryOnce { second += 1 }
        FlayerAccountsFlow.arm(a)
        FlayerAccountsFlow.arm(b)
        #expect(first == 0, "a replaced action is dropped, not run")
        #expect(FlayerAccountsFlow.currentPending(now: Date().addingTimeInterval(FlayerAccountsFlow.pendingLifetime + 1)) == nil, "an old request is forgotten")
        #expect(FlayerAccountsFlow.runPending() && !FlayerAccountsFlow.runPending())
        #expect(second == 1 && first == 0)
        FlayerAccountsFlow.arm(nil)
    }

    @Test func aPendingActionWaitsForTheLoginOfThePlatformThatAskedForIt() {
        var count = 0
        FlayerAccountsFlow.arm(LoginRetryOnce { count += 1 }, platformID: "bilibili")
        #expect(!FlayerAccountsFlow.runPending(forPlatform: "twitch") && count == 0, "another platform's login does not run it")
        #expect(FlayerAccountsFlow.hasPending, "and does not drop it")
        #expect(FlayerAccountsFlow.runPending(forPlatform: "bilibili") && count == 1)
        #expect(!FlayerAccountsFlow.runPending(forPlatform: "bilibili"))
        FlayerAccountsFlow.arm(nil)
    }

    @Test func theGoogleRowRunsOnlyARetryThatWaitsForYouTube() {
        var other = 0, youtube = 0
        FlayerAccountsFlow.arm(LoginRetryOnce { other += 1 }, platformID: "bilibili")
        #expect(!FlayerAccountsFlow.continueAfterGoogleLogin() && other == 0, "a retry armed for another platform stays pending")
        #expect(FlayerAccountsFlow.hasPending)
        FlayerAccountsFlow.arm(LoginRetryOnce { youtube += 1 }, platformID: "youtube")
        #expect(FlayerAccountsFlow.continueAfterGoogleLogin() && youtube == 1 && other == 0)
        FlayerAccountsFlow.arm(nil)
    }

    @Test func signingOutOnePlatformLeavesTheOthers() async {
        let sessions = LiveBrowserSessionStore(persistent: false)
        let bilibili = sessions.dataStore(for: "bilibili"), twitch = sessions.dataStore(for: "twitch")
        await bilibili.httpCookieStore.setCookie(cookie("SESSDATA", domain: ".bilibili.com"))
        await twitch.httpCookieStore.setCookie(cookie("auth-token", domain: ".twitch.tv"))
        #expect(await sessions.signInState(for: platform("bilibili")) == .signedIn)
        #expect(await sessions.signInState(for: platform("twitch")) == .signedIn)
        await sessions.signOut(platformID: "bilibili")
        #expect(await sessions.signInState(for: platform("bilibili")) == .signedOut)
        #expect(await sessions.signInState(for: platform("twitch")) == .signedIn, "only that platform was cleared")
        let model = FlayerAccountsModel(sessions: sessions)
        await model.refresh()
        #expect(model.rows.first { $0.id == "twitch" }?.state == .signedIn && model.rows.first { $0.id == "bilibili" }?.state == .signedOut)
        await model.signOutAll()
        #expect(!model.hasAnyLogin)
        #expect(await sessions.signInState(for: platform("twitch")) == .signedOut)
    }

    @Test func lookingAtAnAccountNeverCreatesAStore() async {
        let sessions = LiveBrowserSessionStore(persistent: false)
        #expect(await sessions.signInState(for: platform("huya")) == .signedOut)
        #expect(!sessions.hasStore(for: "huya"))
        await sessions.signOut(platformID: "huya")
        #expect(!sessions.hasStore(for: "huya"))
    }

    @Test func theAccountsPageSitsAfterLiveAndEveryPaneIsStillThere() {
        let pages = FlayerSettingsPage.all
        #expect(pages.count == FlayerSettingsPane.allCases.count + 2)  // 账号 and 影视 (this branch)
        for pane in FlayerSettingsPane.allCases { #expect(pages.contains(.pane(pane))) }
        let live = pages.firstIndex(of: .pane(.live))!
        #expect(pages[live + 1] == .accounts)
        #expect(pages[live + 2] == .vod)
        #expect(FlayerSettingsPage.matching("登录").contains(.accounts))
        #expect(FlayerSettingsPage.matching("youtube google").contains(.accounts))
        #expect(FlayerSettingsPage.matching("  ") == pages)
        #expect(FlayerSettingsPage.accounts.rawValue == "accounts" && !FlayerSettingsPane.allCases.map(\.rawValue).contains("accounts"))
    }
}

@Suite("Accounts: Google sign-in from the user's own browser")
struct GoogleBrowserLoginTests {
    private actor Helper: LiveToolRunning {
        private(set) var runs: [[String]] = []
        private(set) var cookieFiles: [String?] = []
        func run(executable: URL, arguments: [String], timeout: TimeInterval, privateDirectory: URL?) async throws -> LiveToolOutput {
            runs.append(arguments)
            let jar = arguments.firstIndex(of: "--cookies").map { arguments[$0 + 1] }
            cookieFiles.append(jar.flatMap { try? String(contentsOfFile: $0, encoding: .utf8) })
            let formats: [[String: Any]] = [["format_id": "f", "url": "https://cdn.example.com/v.mp4", "vcodec": "avc1.64001F", "acodec": "mp4a.40.2", "protocol": "https", "height": 720, "width": 1280, "tbr": 900]]
            return LiveToolOutput(stdout: try JSONSerialization.data(withJSONObject: ["id": "x", "title": "Fixture", "is_live": false, "formats": formats]), exitCode: 0)
        }
    }

    private static let tools = LiveToolCapabilities(ytDLP: URL(fileURLWithPath: "/fixture/bin/yt-dlp"))

    private func resolve(_ page: String, browser: YtDlpBrowser?, session: LiveHTTPSession? = nil) async throws -> (runs: [[String]], files: [String?]) {
        let helper = Helper()
        let room = LiveRoomInfo(platform: .init(id: "generic", displayName: "", brandColorHex: 0), roomID: "", pageURL: URL(string: page)!, title: "")
        var options = LiveRankingOptions()
        options.googleCookieBrowser = browser
        _ = try await NativeLiveResolver.helperResolution(room: room, session: session, capabilities: Self.tools, runner: helper, options: options)
        return (await helper.runs, await helper.cookieFiles)
    }

    @Test func theHostRuleIsExactAndLookAlikesAreRejected() {
        for ok in ["https://www.youtube.com/watch?v=abc", "https://youtube.com/watch?v=abc", "https://m.youtube.com/watch?v=abc", "https://music.youtube.com/watch?v=abc",
                   "https://youtu.be/abc", "https://WWW.YOUTUBE.COM./watch?v=abc"] {
            #expect(GoogleBrowserLogin.appliesTo(URL(string: ok)!), "\(ok)")
        }
        for bad in ["https://youtube.com.example.org/watch?v=abc", "https://notyoutube.com/watch", "https://www.notyoutube.com/", "https://youtu.be.example.org/abc",
                    "https://evilyoutu.be/abc", "https://example.com/?u=https://www.youtube.com/", "https://youtube-nocookie.com/embed/abc", "https://www.youtube.com.cn/",
                    "https://google.com/", "https://www.bilibili.com/video/BV1", "ftp://www.youtube.com/x", "https://user@evil.example.org/www.youtube.com"] {
            #expect(!GoogleBrowserLogin.appliesTo(URL(string: bad)!), "\(bad)")
        }
    }

    @Test func theOptionWordsTheBrowserByNameOnly() throws {
        let run = try #require(try? LivePrivateToolInput(provider: .ytDLP, url: URL(string: "https://www.youtube.com/watch?v=abc")!, browserCookies: .chrome))
        defer { run.cleanup() }
        let index = try #require(run.arguments.firstIndex(of: "--cookies-from-browser"))
        #expect(run.arguments[index + 1] == "chrome")
        #expect(run.arguments.filter { $0 == "--cookies-from-browser" }.count == 1)
        for browser in YtDlpBrowser.allCases {
            #expect(GoogleBrowserLogin.arguments(browser: browser) == ["--cookies-from-browser", browser.rawValue])
            #expect(!browser.rawValue.contains("/") && !browser.rawValue.contains(":"))
        }
        #expect(Set(YtDlpBrowser.allCases.map(\.rawValue)) == ["safari", "chrome", "firefox", "edge", "brave", "vivaldi", "opera", "chromium"])
    }

    @Test func switchedOnAYouTubeAddressGetsTheBrowserOptionAndNoFlayerCookies() async throws {
        let session = LiveHTTPSession()
        await session.store.importCookies([cookie("LOGIN_INFO", "FIXTURE-OWN-YT", domain: ".youtube.com")], platformID: "youtube")
        let result = try await resolve("https://www.youtube.com/watch?v=abc", browser: .firefox, session: session)
        #expect(result.runs.count == 1)
        let arguments = result.runs[0]
        let index = try #require(arguments.firstIndex(of: "--cookies-from-browser"))
        #expect(arguments[index + 1] == "firefox")
        #expect(!arguments.contains("--cookies") && result.files[0] == nil, "Flayer's own YouTube cookies are not also passed")
        #expect(!arguments.joined(separator: " ").contains("FIXTURE-OWN-YT"))
        let short = try await resolve("https://youtu.be/abc", browser: .safari)
        #expect(short.runs[0].contains("--cookies-from-browser") && short.runs[0].contains("safari"))
    }

    @Test func switchedOffTheOptionIsNeverPresentAndOwnCookiesStillApply() async throws {
        let session = LiveHTTPSession()
        await session.store.importCookies([cookie("LOGIN_INFO", "FIXTURE-OWN-YT", domain: ".youtube.com")], platformID: "youtube")
        let off = try await resolve("https://www.youtube.com/watch?v=abc", browser: nil, session: session)
        #expect(!off.runs[0].contains("--cookies-from-browser"))
        #expect(off.files[0]?.contains("FIXTURE-OWN-YT") == true, "nothing changes when the option is off")
    }

    @Test func otherAddressesNeverGetTheOption() async throws {
        for page in ["https://www.bilibili.com/video/BV1Ab4y1c7De", "https://example.com/watch?v=abc", "https://youtube.com.example.org/watch?v=abc", "https://www.twitch.tv/fixturechannel"] {
            let result = try await resolve(page, browser: .chrome)
            #expect(!result.runs[0].contains("--cookies-from-browser"), "\(page)")
        }
    }

    @Test func theSettingNeedsTheSwitchAndTheConfirmation() {
        let notice = GoogleBrowserLoginSetting.currentNoticeVersion
        #expect(notice == 2)
        #expect(GoogleBrowserLoginSetting.off.browser(defaultBrowser: .chrome) == nil)
        #expect(GoogleBrowserLoginSetting(enabled: true, confirmedNoticeVersion: 0, chosen: .chrome).browser(defaultBrowser: .safari) == nil, "unconfirmed: never present")
        #expect(GoogleBrowserLoginSetting(enabled: true, confirmedNoticeVersion: 1, chosen: .chrome).browser(defaultBrowser: .safari) == nil, "the prior YouTube-only notice")
        #expect(GoogleBrowserLoginSetting(enabled: false, confirmedNoticeVersion: notice, chosen: .chrome).browser(defaultBrowser: .safari) == nil, "switched off")
        #expect(GoogleBrowserLoginSetting(enabled: true, confirmedNoticeVersion: notice, chosen: .chrome).browser(defaultBrowser: .safari) == .chrome, "the chosen browser wins")
        #expect(GoogleBrowserLoginSetting(enabled: true, confirmedNoticeVersion: notice, chosen: nil).browser(defaultBrowser: .safari) == .safari, "the system default")
        #expect(GoogleBrowserLoginSetting(enabled: true, confirmedNoticeVersion: notice, chosen: nil).browser(defaultBrowser: nil) == nil, "an unmapped default asks for a choice")
    }

    @MainActor @Test func theCoordinatorHandsTheResolverOnlyAConfirmedChoice() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("Flayer-account-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let coordinator = PlaybackCoordinator(configuration: .init(audioEnabled: false, persistHistory: false),
            playlist: PlaylistStore(fileURL: folder.appendingPathComponent("playlist.json")),
            library: MediaLibrary(databaseURL: folder.appendingPathComponent("library.sqlite")))
        defer { coordinator.library.close() }
        #expect(coordinator.liveRankingOptions.googleCookieBrowser == nil)
        coordinator.configuration.googleBrowserLogin = .init(enabled: true, confirmedNoticeVersion: 0, chosen: .chrome)
        #expect(coordinator.liveRankingOptions.googleCookieBrowser == nil)
        coordinator.configuration.googleBrowserLogin = .init(enabled: true, confirmedNoticeVersion: GoogleBrowserLoginSetting.currentNoticeVersion, chosen: .chrome)
        #expect(coordinator.liveRankingOptions.googleCookieBrowser == .chrome)
    }

    @Test func defaultBrowsersMapByBundleIdentifier() {
        #expect(YtDlpBrowser.browser(forBundleIdentifier: "com.apple.Safari") == .safari)
        #expect(YtDlpBrowser.browser(forBundleIdentifier: "com.google.Chrome") == .chrome)
        #expect(YtDlpBrowser.browser(forBundleIdentifier: "com.google.Chrome.canary") == .chrome)
        #expect(YtDlpBrowser.browser(forBundleIdentifier: "org.mozilla.firefox") == .firefox)
        #expect(YtDlpBrowser.browser(forBundleIdentifier: "com.microsoft.edgemac") == .edge)
        #expect(YtDlpBrowser.browser(forBundleIdentifier: "com.brave.Browser") == .brave)
        #expect(YtDlpBrowser.browser(forBundleIdentifier: "com.vivaldi.Vivaldi") == .vivaldi)
        #expect(YtDlpBrowser.browser(forBundleIdentifier: "com.operasoftware.Opera") == .opera)
        #expect(YtDlpBrowser.browser(forBundleIdentifier: "org.chromium.Chromium") == .chromium)
        #expect(YtDlpBrowser.browser(forBundleIdentifier: "com.example.OtherBrowser") == nil)
        #expect(YtDlpBrowser.browser(forBundleIdentifier: "") == nil)
    }

    @MainActor @Test func aSettingsFileCannotConfirmTheOption() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("flayer-prefs-" + UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = FlayerPreferencesStore(fileURL: directory.appendingPathComponent("p.json"))
        var hostile = FlayerPreferences()
        hostile.googleBrowserLoginEnabled = true
        hostile.googleBrowserNoticeVersion = GoogleBrowserLoginSetting.currentNoticeVersion
        hostile.googleBrowserName = "chrome"
        let file = directory.appendingPathComponent("import.json")
        try JSONEncoder().encode(hostile).write(to: file)
        try store.importFile(file)
        #expect(!store.value.googleBrowserLoginEnabled && store.value.googleBrowserNoticeVersion == 0 && store.value.googleBrowserLogin.browser(defaultBrowser: .safari) == nil)
        // A confirmed choice survives an import of an ordinary file and is dropped by a reset.
        store.value.googleBrowserLoginEnabled = true
        store.value.googleBrowserNoticeVersion = GoogleBrowserLoginSetting.currentNoticeVersion
        try store.importFile(file)
        #expect(store.value.googleBrowserLoginEnabled && store.value.googleBrowserName == "")
        store.reset()
        #expect(!store.value.googleBrowserLoginEnabled && store.value.googleBrowserNoticeVersion == 0)
        // Missing keys decode as off.
        let old = try JSONDecoder().decode(FlayerPreferences.self, from: Data("{}".utf8))
        #expect(!old.googleBrowserLoginEnabled && old.googleBrowserNoticeVersion == 0)
    }
}
