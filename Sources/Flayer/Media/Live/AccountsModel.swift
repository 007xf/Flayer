import Foundation
import Observation

// Platform logins kept inside Flayer: which platforms have one, how a sign-in is recognised from the platform's own
// store, where the sign-in window may go, and the YouTube-specific playback path for the browser sign-in option.

/// How a platform's sign-in is recognised from its cookies in Flayer's own store.
public enum LoginCookieRule: Equatable, Sendable {
    /// Signed in when one of these cookies is present (not expired, not empty) on one of the platform's session domains.
    case named(Set<String>)
    /// No reliable cookie name is known: a cookie whose name looks like a credential gives "has login information".
    case heuristic
}

/// The state shown for a platform in 设置 › 账号.
public enum AccountSignIn: String, Codable, Equatable, Sendable {
    case signedIn, hasLoginInfo, signedOut
}

public struct LoginPlatform: Equatable, Sendable {
    public let id: String
    /// The page the sign-in window opens on. `isFrontPage` is true where no dedicated sign-in address is known.
    public let loginURL: URL
    public let isFrontPage: Bool
    public let rule: LoginCookieRule
    /// Sign-in partner domains (single sign-on, third-party sign-in, captcha) the sign-in window may follow.
    public let partnerDomains: [String]

    public var displayName: String { LinkPlatforms.displayName(forID: id) }
    /// This platform signs in in the user's browser because its sign-in page refuses embedded web views.
    public var usesGoogleSignIn: Bool { id == "youtube" }

    /// The platform's own domains: where its pages live (the link table) plus the domains its cookies are scoped to.
    public var ownDomains: [String] {
        var domains = LinkPlatforms.table.first { $0.id == id }?.domains ?? []
        // Google's own domain is never "YouTube's own": signing in there is refused (see `LoginNavigation`).
        let cookieDomains = (LivePlatformMatcher.cookieDomains[id] ?? []).filter { !(usesGoogleSignIn && $0 == "google.com") }
        for domain in cookieDomains where !domains.contains(domain) { domains.append(domain) }
        return domains
    }

    /// The domains whose cookies decide the state.
    public var sessionDomains: [String] { LivePlatformMatcher.cookieDomains[id] ?? [] }

    /// Whether Flayer can close the sign-in window by itself when the sign-in appears (a reliable cookie name is known).
    public var detectsSignInByCookie: Bool { if case .named = rule { return true } else { return false } }
}

public enum LoginPlatforms {
    // Every address, cookie name and partner domain below comes from the author's own knowledge of these sites and was
    // not checked against the live sites (this tree is built without network access); the sign-in window shows
    // only the platform's own domains and these partners, so a wrong entry blocks a step instead of loading a stranger.
    private static func entry(_ id: String, _ login: String, front: Bool = false, _ rule: LoginCookieRule, partners: [String] = []) -> LoginPlatform {
        LoginPlatform(id: id, loginURL: URL(string: login)!, isFrontPage: front, rule: rule, partnerDomains: partners)
    }

    private static let chinesePartners = ["qq.com", "weibo.com", "weibo.cn", "sina.com.cn"]
    private static let socialPartners = ["facebook.com", "apple.com", "twitter.com", "x.com", "line.me"]

    /// In the order the accounts pane lists them.
    public static let all: [LoginPlatform] = [
        entry("bilibili", "https://passport.bilibili.com/login", .named(NativeLiveResolver.loginCookieNames["bilibili"] ?? ["SESSDATA"]),
              partners: chinesePartners + ["geetest.com"]),
        entry("douyin", "https://www.douyin.com/", front: true, .named(NativeLiveResolver.loginCookieNames["douyin"] ?? ["sessionid"]),
              partners: ["qq.com", "snssdk.com", "toutiao.com", "bytedance.com", "zijieapi.com"]),
        entry("kuaishou", "https://www.kuaishou.com/", front: true, .heuristic, partners: ["qq.com"]),
        entry("huya", "https://www.huya.com/", front: true, .heuristic, partners: chinesePartners),
        entry("douyu", "https://passport.douyu.com/index/login", .heuristic, partners: chinesePartners),
        entry("youtube", "https://accounts.google.com/ServiceLogin?service=youtube",
              .named(["LOGIN_INFO", "SID", "__Secure-1PSID", "__Secure-3PSID", "SAPISID"])),
        entry("twitch", "https://www.twitch.tv/login", .named(["auth-token"]), partners: ["arkoselabs.com"]),
        entry("kick", "https://kick.com/", front: true, .heuristic),
        entry("niconico", "https://account.nicovideo.jp/login", .named(["user_session"])),
        entry("acfun", "https://www.acfun.cn/login", .heuristic, partners: chinesePartners),
        entry("weibo", "https://weibo.com/login.php", .heuristic, partners: ["sina.com.cn", "sina.cn"]),
        entry("tiktok", "https://www.tiktok.com/login", .named(["sessionid", "sessionid_ss", "sid_tt"]), partners: socialPartners),
        entry("chzzk", "https://nid.naver.com/nidlogin.login", .named(["NID_SES", "NID_AUT"])),
        entry("soop", "https://www.sooplive.co.kr/", front: true, .heuristic),
        entry("twitcasting", "https://twitcasting.tv/", front: true, .heuristic, partners: socialPartners),
        entry("yy", "https://www.yy.com/", front: true, .heuristic),
        entry("huajiao", "https://www.huajiao.com/", front: true, .heuristic),
    ]

    public static func platform(_ id: String) -> LoginPlatform? { all.first { $0.id == id } }

    /// The platform whose login applies to a page (a Bilibili video, a youtu.be link); nil for any other site.
    public static func platform(forPage url: URL) -> LoginPlatform? {
        let host = (url.host ?? "").lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "."))
        guard !host.isEmpty else { return nil }
        if let id = LinkPlatforms.platformID(forHost: host), let found = platform(id) { return found }
        return LivePlatformMatcher.cookiePlatformID(for: url).flatMap(platform)
    }
}

// MARK: - Sign-in state

public enum LoginState {
    /// Name fragments that make a cookie look like a credential when no exact name is known. "session" and "uid" are
    /// left out on purpose: sites set them for anonymous visitors.
    static let credentialMarkers = ["token", "auth", "login", "passport"]

    /// The state of one platform from the cookies in its own store. Cookies outside the platform's session domains,
    /// expired cookies and empty values do not count.
    /// Values a site writes into a session cookie when it clears the login; such a cookie is not a sign-in.
    static let placeholderValues: Set<String> = ["deleted", "0", "null", "undefined"]

    /// Whether a cookie value can stand for a signed-in session: not empty and not a placeholder.
    public static func isCredentialValue(_ value: String) -> Bool {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return !trimmed.isEmpty && !placeholderValues.contains(trimmed)
    }

    public static func evaluate(_ cookies: [HTTPCookie], platform: LoginPlatform, now: Date = Date()) -> AccountSignIn {
        let live = cookies.filter { cookie in
            guard isCredentialValue(cookie.value) else { return false }
            if let expires = cookie.expiresDate, expires <= now { return false }
            let domain = cookie.domain.trimmingCharacters(in: CharacterSet(charactersIn: ".")).lowercased()
            return platform.sessionDomains.contains { LiveURLPolicy.matches(host: domain, domain: $0) }
        }
        switch platform.rule {
        case .named(let names):
            return live.contains { names.contains($0.name) } ? .signedIn : .signedOut
        case .heuristic:
            return live.contains { cookie in credentialMarkers.contains { cookie.name.lowercased().contains($0) } } ? .hasLoginInfo : .signedOut
        }
    }
}

// MARK: - Where the sign-in window may go

public enum LoginNavigationDecision: Equatable, Sendable {
    case allow
    /// accounts.google.com: Google refuses sign-in inside embedded web views, so it is never loaded.
    case googleSignIn
    /// Not the platform's own domain nor one of its sign-in partners (host shown to the user), or not an https address.
    case blocked(host: String)
}

public enum LoginNavigation {
    /// The rule for a main-frame navigation. Own domains and the platform's partners over https on the default port
    /// only; no credentials in the address; a look-alike host (`bilibili.com.example.org`) is not the platform's.
    public static func decide(_ url: URL, platform: LoginPlatform) -> LoginNavigationDecision {
        let scheme = url.scheme?.lowercased() ?? ""
        if scheme == "about", url.absoluteString.lowercased() == "about:blank" { return .allow }
        let host = (url.host ?? "").lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "."))
        if host == "accounts.google.com", scheme == "https" || scheme == "http" { return .googleSignIn }
        guard scheme == "https", !host.isEmpty, url.user == nil, url.password == nil, url.port == nil || url.port == 443 else {
            return .blocked(host: host.isEmpty ? scheme : host)
        }
        let allowed = platform.ownDomains + platform.partnerDomains
        return allowed.contains { LiveURLPolicy.matches(host: host, domain: $0) } ? .allow : .blocked(host: host)
    }
}

// MARK: - Retry once

/// The action that asked for a login (an error card's retry), run at most once however many times it is asked.
@MainActor
public final class LoginRetryOnce {
    private var action: (() -> Void)?
    public init(_ action: @escaping () -> Void) { self.action = action }
    public var isPending: Bool { action != nil }
    /// Runs the action the first time; returns whether it ran.
    @discardableResult public func run() -> Bool {
        guard let pending = action else { return false }
        action = nil
        pending()
        return true
    }
    public func cancel() { action = nil }
}

// MARK: - Browser sign-in choice and YouTube playback

/// The browser names the page helper accepts for reading cookies. The option value is always one of these names.
public enum YtDlpBrowser: String, CaseIterable, Sendable, Codable {
    case safari, chrome, firefox, edge, brave, vivaldi, opera, chromium

    public var displayName: String {
        switch self {
        case .safari: return "Safari"
        case .chrome: return "Chrome"
        case .firefox: return "Firefox"
        case .edge: return "Edge"
        case .brave: return "Brave"
        case .vivaldi: return "Vivaldi"
        case .opera: return "Opera"
        case .chromium: return "Chromium"
        }
    }

    /// Chrome-family browsers keep their cookie key in the Keychain; Safari's cookies sit in a protected folder.
    public var usesKeychainKey: Bool { self != .safari && self != .firefox }

    /// Application bundle identifiers of the browser (stable, beta, developer and canary builds).
    public var bundleIdentifiers: [String] {
        switch self {
        case .safari: return ["com.apple.Safari", "com.apple.SafariTechnologyPreview"]
        case .chrome: return ["com.google.Chrome", "com.google.Chrome.beta", "com.google.Chrome.dev", "com.google.Chrome.canary"]
        case .firefox: return ["org.mozilla.firefox", "org.mozilla.firefoxdeveloperedition", "org.mozilla.nightly"]
        case .edge: return ["com.microsoft.edgemac", "com.microsoft.edgemac.Beta", "com.microsoft.edgemac.Dev", "com.microsoft.edgemac.Canary"]
        case .brave: return ["com.brave.Browser", "com.brave.Browser.beta", "com.brave.Browser.nightly"]
        case .vivaldi: return ["com.vivaldi.Vivaldi"]
        case .opera: return ["com.operasoftware.Opera", "com.operasoftware.OperaGX"]
        case .chromium: return ["org.chromium.Chromium"]
        }
    }

    /// The helper's browser name for an application bundle identifier; nil for a browser it cannot read.
    public static func browser(forBundleIdentifier id: String) -> YtDlpBrowser? {
        allCases.first { $0.bundleIdentifiers.contains { $0.caseInsensitiveCompare(id) == .orderedSame } }
    }
}

/// What the user chose in 设置 › 账号. It reaches the resolver only through `browser(defaultBrowser:)`.
public struct GoogleBrowserLoginSetting: Equatable, Sendable {
    /// The notice's version that must be confirmed before the option can work (raise it when the notice changes).
    public static let currentNoticeVersion = 2
    public static let off = GoogleBrowserLoginSetting()

    public var enabled: Bool
    /// The version of the notice the user confirmed; 0 = never.
    public var confirmedNoticeVersion: Int
    /// The browser the user picked; nil = the system default browser.
    public var chosen: YtDlpBrowser?

    public init(enabled: Bool = false, confirmedNoticeVersion: Int = 0, chosen: YtDlpBrowser? = nil) {
        self.enabled = enabled; self.confirmedNoticeVersion = confirmedNoticeVersion; self.chosen = chosen
    }

    public var isConfirmed: Bool { confirmedNoticeVersion >= Self.currentNoticeVersion }

    /// The browser whose cookies the helper may read, nil when the option is off, unconfirmed, or no browser can be named.
    public func browser(defaultBrowser: YtDlpBrowser?) -> YtDlpBrowser? {
        guard enabled, isConfirmed else { return nil }
        return chosen ?? defaultBrowser
    }
}

public enum GoogleBrowserLogin {
    /// Exact host rule: youtube.com and its subdomains, and youtu.be. A look-alike (`youtube.com.example.org`,
    /// `notyoutube.com`, `youtu.be.example.org`) and youtube-nocookie.com are not YouTube here.
    public static func appliesTo(_ url: URL) -> Bool {
        guard ["https", "http"].contains(url.scheme?.lowercased() ?? "") else { return false }
        let host = (url.host ?? "").lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "."))
        return host == "youtu.be" || host == "youtube.com" || host.hasSuffix(".youtube.com")
    }

    /// The helper's arguments for reading the browser's cookies: the name only, never a path or a profile.
    public static func arguments(browser: YtDlpBrowser) -> [String] { ["--cookies-from-browser", browser.rawValue] }
}

/// The YouTube probe for the chosen browser, used by the Accounts pane and playback warnings.
/// Its result is confined to memory and describes the current effective browser choice.
@MainActor
@Observable
public final class YouTubeBrowserAccountModel {
    public struct Result: Equatable, Sendable {
        public let outcome: YouTubeBrowserSessionOutcome
        public let checkedAt: Date
    }

    public enum State: Equatable, Sendable {
        case optInRequired
        case browserUnavailable
        case notChecked
        case checking
        case checked(Result)

        public var statusText: String {
            switch self {
            case .optInRequired: FL("未登录")
            case .browserUnavailable: FL("读取失败")
            case .notChecked: FL("尚未检测")
            case .checking: FL("正在检测…")
            case .checked(let result): result.outcome.statusText
            }
        }

        public var detailText: String? {
            switch self {
            case .optInRequired: FL("请先开启并确认使用浏览器中的登录状态。")
            case .browserUnavailable: FL("系统默认浏览器 Flayer 无法读取，请选择要使用的浏览器。")
            case .notChecked, .checking: nil
            case .checked(let result): result.outcome == .signedIn ? nil : result.outcome.message
            }
        }
    }

    public static var checkButtonTitle: String { FL("检测") }
    /// The one instance of the app: the Settings option and the YouTube row read the same result.
    public static let shared = YouTubeBrowserAccountModel()
    public private(set) var state: State = .optInRequired
    private var hasBrowserLoginInfo = false

    private let checker: YouTubeBrowserSessionCheck
    private let now: () -> Date
    @ObservationIgnored private var setting: GoogleBrowserLoginSetting = .off
    @ObservationIgnored private var defaultBrowser: YtDlpBrowser?
    @ObservationIgnored private var generation = 0
    @ObservationIgnored private var checkTask: Task<YouTubeBrowserSessionOutcome, any Error>?

    public convenience init() {
        self.init(checker: .init(), now: Date.init)
    }

    init(checker: YouTubeBrowserSessionCheck, now: @escaping () -> Date) {
        self.checker = checker
        self.now = now
    }

    /// A model standing in one fixed state, for pictures of the settings pane. Its checker has no helper and no runner of a process,
    /// so a stray `check()` ends at once with "解析器不可用" and starts nothing.
    convenience init(seededState state: State) {
        self.init(checker: .init(executable: nil, runner: LiveProcessRunner()), now: Date.init)
        self.state = state
    }

    public var canCheck: Bool {
        switch state {
        case .notChecked, .checked: true
        case .optInRequired, .browserUnavailable, .checking: false
        }
    }

    /// Call on first display and whenever the user's choice, confirmation or default browser changes.
    /// A previous result can still be used when an explicit choice makes a default-browser change irrelevant.
    public func update(setting: GoogleBrowserLoginSetting, defaultBrowser: YtDlpBrowser?) {
        let previousBrowser = self.setting.browser(defaultBrowser: self.defaultBrowser)
        self.setting = setting
        self.defaultBrowser = defaultBrowser
        let browser = setting.browser(defaultBrowser: defaultBrowser)
        if let browser, browser == previousBrowser { return }

        resetCheck()
        hasBrowserLoginInfo = false
        if !setting.enabled || !setting.isConfirmed {
            state = .optInRequired
        } else {
            state = browser == nil ? .browserUnavailable : .notChecked
        }
    }

    /// Records the import's name/domain observation for display while the separate YouTube probe is pending.
    func noteBrowserImport(hasYouTubeCookies: Bool) {
        guard setting.browser(defaultBrowser: defaultBrowser) != nil else { return }
        resetCheck()
        hasBrowserLoginInfo = hasYouTubeCookies
        state = .notChecked
    }

    func rowSignIn(ownStoreState: AccountSignIn) -> BrowserAccountRowState {
        if case .checked(let result) = state, result.outcome == .signedIn { return .verifiedInBrowser }
        if ownStoreState != .signedOut { return .ownStore(ownStoreState) }
        if hasBrowserLoginInfo { return .browserLoginInfo }
        if case .checked(let result) = state, case .cookieStoreUnreadable = result.outcome { return .browserReadFailed }
        return .ownStore(.signedOut)
    }

    /// Compatibility for the current pane while it moves to the combined row model.
    public func youTubeRowStatus(ownStoreSignedIn: Bool) -> (text: String, detail: String?) {
        let row = rowSignIn(ownStoreState: ownStoreSignedIn ? .signedIn : .signedOut)
        if case .checked(let result) = state, case .cookieStoreUnreadable = result.outcome {
            return (row.statusText, result.outcome.message)
        }
        return (row.statusText, nil)
    }

    private func resetCheck() {
        generation &+= 1
        checkTask?.cancel()
        checkTask = nil
    }

    /// Playback of a YouTube address reported that the browser's cookies could not be read: the row shows it too.
    /// Ignored while the option is off or a check is running (that check's own result wins).
    func notePlaybackFailure(_ failure: BrowserCookieReadFailure) {
        switch state {
        case .optInRequired, .browserUnavailable, .checking: return
        case .notChecked, .checked: state = .checked(.init(outcome: .cookieStoreUnreadable(failure), checkedAt: now()))
        }
    }

    /// Runs one user-requested check. Changing the effective route cancels it and discards late results.
    public func check() async {
        guard canCheck, !Task.isCancelled else { return }
        let currentGeneration = generation
        let task = Task { [checker, setting, defaultBrowser] in
            try await checker.check(setting: setting, defaultBrowser: defaultBrowser)
        }
        checkTask = task
        state = .checking
        defer {
            if generation == currentGeneration {
                checkTask = nil
                if state == .checking { state = .notChecked }
            }
        }

        let outcome = try? await withTaskCancellationHandler(operation: { try await task.value }, onCancel: { task.cancel() })
        guard let outcome, generation == currentGeneration, !Task.isCancelled else { return }
        if outcome == .signedIn || outcome == .signedOut { hasBrowserLoginInfo = false }
        state = .checked(.init(outcome: outcome, checkedAt: now()))
    }
}
