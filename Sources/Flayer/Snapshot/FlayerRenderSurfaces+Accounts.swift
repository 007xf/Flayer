import AppKit
import SwiftUI

extension FlayerRenderSurfaces {
    private static let accountsSize = CGSize(width: 860, height: 1240)
    private static let loginSize = CGSize(width: 480, height: 680)
    private static let noticeSize = CGSize(width: 520, height: 640)

    /// A fixed moment for the pictures of a finished check.
    private static let accountsCheckedAt = Date(timeIntervalSince1970: 1_790_000_000)

    /// The clock of the pictures: shortly after the fixed read, so the caption reads 今天 and the time.
    private static let accountsNow = accountsCheckedAt.addingTimeInterval(600)

    /// `phase` is evaluated when the picture is drawn, in the picture's language.
    private static func accountsPane(_ name: String, enabled: Bool, phase: @autoclosure @escaping () -> AccountsPaneDisplay.Phase = .neverRead,
                                     states: [String: AccountsPaneDisplay.RowState] = [:], selection: YtDlpBrowser? = nil,
                                     defaultBrowser: DefaultBrowser.Info = .init(appName: "Safari", browser: .safari), note: String) -> FlayerRenderSurface {
        .init(name: name, group: "settings", size: accountsSize) { env in
            var built = titledWindow(env, title: FL("Flayer 设置"), size: accountsSize) {
                let state = FlayerSettingsState(session: env.session)
                let _ = {
                    state.selection = .accounts
                    state.accountsFixture = AccountsPaneFixture(display: AccountsPaneDisplay(
                        isEnabled: enabled, phase: phase(), browserSelection: selection?.rawValue ?? "", defaultInfo: defaultBrowser,
                        installed: [.safari, .chrome, .firefox], effectiveBrowser: selection ?? defaultBrowser.browser,
                        rows: AccountsPaneDisplay.rows(states), now: accountsNow))
                }()
                FlayerSettingsRoot(state: state)
            }
            built.notes.append(note)
            built.notes.append("Fixture states and a fixture browser list; no store, cookie, browser or system registry was read.")
            return built
        }
    }

    private static func notice(_ name: String, defaultInfo: DefaultBrowser.Info) -> FlayerRenderSurface {
        .init(name: name, group: "panel", size: noticeSize) { env in
            let installed: [YtDlpBrowser] = [.chrome, .firefox, .brave]
            // The sheet is as tall as its content; the snapshot window lays its content out under a title bar, so that bar is added.
            let titleBar = NSWindow.frameRect(forContentRect: NSRect(x: 0, y: 0, width: 100, height: 100), styleMask: [.titled]).height - 100
            let size = CGSize(width: noticeSize.width,
                              height: AccountsBrowserNoticeView.preferredHeight(defaultInfo: defaultInfo, installed: installed) + titleBar)
            var built = titledWindow(env, title: BrowserAccountsNoticeText.title, size: size) {
                AccountsBrowserNoticeView(defaultInfo: defaultInfo, installed: installed).flayerTextScaleRoot()
            }
            built.notes.append("The notice as the sheet shows it (the sheet's own window frame is drawn as a titled window).")
            return built
        }
    }

    private static func login(_ name: String, platformID: String, host: String, secure: Bool = true, notice: LoginWindowModel.Notice? = nil,
                              loading: (progress: Double, target: String)? = nil, failure: String? = nil, note: String) -> FlayerRenderSurface {
        .init(name: name, group: "window", size: loginSize) { env in
            let platform = LoginPlatforms.platform(platformID)!
            var built = titledWindow(env, title: FL("登录\(platform.displayName)"), size: loginSize) {
                let model = LoginWindowModel(platform: platform)
                let _ = {
                    model.host = host; model.isSecure = secure; model.notice = notice
                    if let loading { model.beginLoading(host: loading.target); model.updateProgress(loading.progress) }
                    if let failure { model.targetHost = platform.loginURL.host ?? ""; model.failure = failure }
                    if notice == .googleSignIn, host.isEmpty { model.targetHost = platform.loginURL.host ?? "" }
                }()
                LoginWindowView(model: model).flayerTextScaleRoot()
            }
            built.notes.append("The web area is a neutral placeholder (a web view draws nothing offscreen, and no page was loaded).")
            built.notes.append(note)
            return built
        }
    }

    static let accounts: [FlayerRenderSurface] = {
        let read = accountsCheckedAt
        let signedInRead: [String: AccountsPaneDisplay.RowState] = ["bilibili": .signedIn, "douyin": .signedIn, "twitch": .signedIn,
                                                                    "niconico": .signedIn, "tiktok": .signedIn, "youtube": .browserSignedIn,
                                                                    "huya": .hasLoginInfo, "weibo": .needsSignIn]
        let partialRows: [String: AccountsPaneDisplay.RowState] = ["bilibili": .signedIn, "douyin": .signedIn, "twitch": .signedIn,
                                                                   "youtube": .browserSignedIn]
        func names(_ states: [String: AccountsPaneDisplay.RowState]) -> [String] {
            AccountsPaneDisplay.rows(states).filter { $0.state == .signedIn || $0.state == .browserSignedIn }.map(\.name)
        }
        func name(_ id: String) -> String { LoginPlatforms.platform(id)?.displayName ?? id }
        return [
            accountsPane("settings-accounts", enabled: false, note: "Every platform signed out; the browser sign-in off (only the switch)."),
            accountsPane("settings-accounts-signed-in", enabled: false, states: ["bilibili": .signedIn, "kuaishou": .hasLoginInfo, "twitch": .signedIn],
                         note: "Bilibili and Twitch signed in, Kuaishou with login information only (no reliable cookie name)."),
            accountsPane("settings-accounts-on", enabled: true,
                         note: "The browser sign-in on, never read, system default Safari: the prominent Read button and the first-read caption."),
            accountsPane("settings-accounts-reading", enabled: true, phase: .reading(.chrome), selection: .chrome,
                         note: "A read of Chrome is running: spinner, the Read button dimmed, switch and picker dimmed, the Keychain sentence."),
            accountsPane("settings-accounts-read", enabled: true, phase: .read(at: read, browser: "Chrome", signedIn: names(signedInRead), problems: []),
                         states: signedInRead, selection: .chrome,
                         note: "A read signed in six platforms (YouTube through the browser); Huya with login information, Weibo needs a new sign-in."),
            accountsPane("settings-accounts-read-partial", enabled: true,
                         phase: .read(at: read, browser: "Chrome", signedIn: names(partialRows),
                                      problems: [.init(name: name("weibo"), reason: FL("浏览器里的登录已过期")),
                                                 .init(name: name("chzzk"), reason: FL("登录在 \(verbatim: "naver.com")，Flayer 不导入整个账号"))]),
                         states: partialRows, selection: .chrome,
                         note: "A partial read: four platforms signed in, Weibo expired and CHZZK excluded (fixture problems; the back end reports neither today)."),
            accountsPane("settings-accounts-read-none", enabled: true, phase: .read(at: read, browser: "Chrome", signedIn: [], problems: []),
                         selection: .chrome, note: "A read that found no usable sign-in."),
            accountsPane("settings-accounts-fail-fda", enabled: true, phase: .failed(at: read, .safariFullDiskAccess),
                         note: "Safari's cookies are protected: the reason and the button that opens System Settings."),
            accountsPane("settings-accounts-fail-keychain", enabled: true, phase: .failed(at: read, .keychainDenied(browser: "Chrome")), selection: .chrome,
                         note: "Chrome's Keychain item was refused."),
            accountsPane("settings-accounts-fail-missing", enabled: true, phase: .failed(at: read, .browserMissing(browser: "Firefox")), selection: .firefox,
                         note: "The chosen browser is not installed."),
            accountsPane("settings-accounts-fail-generic", enabled: true, phase: .failed(at: read, .generic(browser: "Chrome", reason: BrowserAccountsPaneModel.Failure.importFailed(.timedOut).recoveryHint ?? "")),
                         selection: .chrome, note: "Any other failure: the back end's one-sentence reason (here the time-out)."),
            accountsPane("settings-accounts-unreadable-default", enabled: true, defaultBrowser: .init(appName: "Example Browser", browser: nil),
                         note: "The system default browser cannot be read and none is chosen: the note under the picker, the Read button dimmed."),
            notice("accounts-browser-notice", defaultInfo: .init(appName: "Safari", browser: .safari)),
            notice("accounts-browser-notice-choose", defaultInfo: .init(appName: "Example Browser", browser: nil)),
        login("login-window", platformID: "bilibili", host: "passport.bilibili.com", note: "Host strip with an https page."),
        login("login-window-insecure", platformID: "bilibili", host: "passport.bilibili.com", secure: false, note: "Host strip with a connection that is not https."),
        login("login-window-blocked", platformID: "bilibili", host: "passport.bilibili.com", notice: .blocked(host: "login.example.org"),
              note: "The line shown when a main-frame address outside the platform's domains was not loaded."),
        login("login-window-loading", platformID: "douyu", host: "", loading: (0.42, "passport.douyu.com"),
              note: "The first page has not committed: the address row says it is opening, with the target host and the bar under it is at 42 %."),
        login("login-window-failed", platformID: "bilibili", host: "", failure: "The Internet connection appears to be offline.",
              note: "The page did not open: the reason and a reload button, centred in the web area."),
        login("login-window-google", platformID: "youtube", host: "", notice: .googleSignIn, note: "Google's address was not loaded; the panel offers the route through the user's own browser."),
        login("login-window-google-other", platformID: "twitch", host: "www.twitch.tv", notice: .googleSignIn,
              note: "The same panel on a platform other than YouTube: it points to another sign-in method."),
        ]
    }()
}