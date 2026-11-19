import AppKit
import SwiftUI

extension FlayerRenderSurfaces {
    private static let accountsSize = CGSize(width: 860, height: 1240)
    private static let loginSize = CGSize(width: 480, height: 680)
    private static let noticeSize = CGSize(width: 520, height: 640)

    private static func accountsPane(_ name: String, google: Bool, states: [String: AccountSignIn], note: String) -> FlayerRenderSurface {
        .init(name: name, group: "settings", size: accountsSize) { env in
            var built = titledWindow(env, title: FL("Flayer 设置"), size: accountsSize) {
                let state = FlayerSettingsState(session: env.session)
                let _ = {
                    state.selection = .accounts
                    state.accountsFixture = AccountsPaneFixture(model: FlayerAccountsModel(sessions: nil, states: states),
                                                                defaultBrowser: .init(appName: "Safari", browser: .safari),
                                                                installed: [.safari, .chrome, .firefox])
                }()
                FlayerSettingsRoot(state: state)
            }
            // The fixture's own preferences (set after the fixture's reset): the Google option on and confirmed, or off.
            FlayerPreferencesStore.shared.value.googleBrowserLoginEnabled = google
            FlayerPreferencesStore.shared.value.googleBrowserNoticeVersion = google ? GoogleBrowserLoginSetting.currentNoticeVersion : 0
            FlayerPreferencesStore.shared.value.googleBrowserName = ""
            built.notes.append(note)
            built.notes.append("Fixture states and a fixture browser list; no store, cookie or system registry was read.")
            return built
        }
    }

    private static func notice(_ name: String, defaultInfo: DefaultBrowser.Info) -> FlayerRenderSurface {
        .init(name: name, group: "panel", size: noticeSize) { env in
            let installed: [YtDlpBrowser] = [.chrome, .firefox, .brave]
            // The sheet is as tall as its content; the snapshot window lays its content out under a title bar, so that bar is added.
            let titleBar = NSWindow.frameRect(forContentRect: NSRect(x: 0, y: 0, width: 100, height: 100), styleMask: [.titled]).height - 100
            let size = CGSize(width: noticeSize.width,
                              height: AccountsGoogleNoticeView.preferredHeight(defaultInfo: defaultInfo, installed: installed) + titleBar)
            var built = titledWindow(env, title: FL("使用浏览器中的 Google 登录状态"), size: size) {
                AccountsGoogleNoticeView(defaultInfo: defaultInfo, installed: installed).flayerTextScaleRoot()
            }
            built.notes.append("The notice as the sheet shows it (the sheet's own window frame is drawn as a titled window).")
            return built
        }
    }

    private static func login(_ name: String, platformID: String, host: String, secure: Bool = true, notice: LoginWindowModel.Notice? = nil, note: String) -> FlayerRenderSurface {
        .init(name: name, group: "window", size: loginSize) { env in
            let platform = LoginPlatforms.platform(platformID)!
            var built = titledWindow(env, title: FL("登录\(platform.displayName)"), size: loginSize) {
                let model = LoginWindowModel(platform: platform)
                let _ = { model.host = host; model.isSecure = secure; model.notice = notice }()
                LoginWindowView(model: model).flayerTextScaleRoot()
            }
            built.notes.append("The web area is a neutral placeholder (a web view draws nothing offscreen, and no page was loaded).")
            built.notes.append(note)
            return built
        }
    }

    static let accounts: [FlayerRenderSurface] = [
        accountsPane("settings-accounts", google: false, states: [:], note: "Every platform signed out; the Google option off."),
        accountsPane("settings-accounts-signed-in", google: false,
                     states: ["bilibili": .signedIn, "kuaishou": .hasLoginInfo, "twitch": .signedIn],
                     note: "Bilibili and Twitch signed in, Kuaishou with login information only (no reliable cookie name)."),
        accountsPane("settings-accounts-google", google: true, states: ["bilibili": .signedIn],
                     note: "The Google option on and confirmed: browser picker and the two buttons are shown under the YouTube row."),
        notice("accounts-google-notice", defaultInfo: .init(appName: "Safari", browser: .safari)),
        notice("accounts-google-notice-choose", defaultInfo: .init(appName: "Example Browser", browser: nil)),
        login("login-window", platformID: "bilibili", host: "passport.bilibili.com", note: "Host strip with an https page."),
        login("login-window-insecure", platformID: "bilibili", host: "passport.bilibili.com", secure: false, note: "Host strip with a connection that is not https."),
        login("login-window-blocked", platformID: "bilibili", host: "passport.bilibili.com", notice: .blocked(host: "login.example.org"),
              note: "The line shown when a main-frame address outside the platform's domains was not loaded."),
        login("login-window-google", platformID: "youtube", host: "", notice: .googleSignIn, note: "Google's address was not loaded; the panel offers the route through the user's own browser."),
        login("login-window-google-other", platformID: "twitch", host: "www.twitch.tv", notice: .googleSignIn,
              note: "The same panel on a platform other than YouTube: it points to another sign-in method."),
    ]
}
