import Foundation

public enum BrowserCookieReadFailure: Equatable, Sendable {
    case keychainAccess, decryptionFailed, profileMissing, safariFullDiskAccess, safariStoreMissing, browserNotInstalled, unknown

    public var message: String {
        switch self {
        case .keychainAccess:
            FL("解析器无法访问浏览器的钥匙串安全存储。请允许钥匙串提示中的访问，或在“设置 › 账号”中换一个浏览器。")
        case .decryptionFailed:
            FL("解析器无法解密部分浏览器 Cookie。若出现钥匙串提示，请允许访问，或在“设置 › 账号”中换一个浏览器。")
        case .profileMissing:
            FL("解析器找不到浏览器的用户资料或 Cookie 数据库。请先打开该浏览器，或在“设置 › 账号”中换一个浏览器。")
        case .safariFullDiskAccess:
            FL("解析器没有权限读取 Safari 的 Cookie。请在 macOS“隐私与安全性”中给 Flayer 完全磁盘访问权限，或在“设置 › 账号”中换一个浏览器。")
        case .safariStoreMissing:
            FL("没有找到 Safari 的 Cookie 库。请先在 Safari 中登录所需的平台，再试一次。")
        case .browserNotInstalled:
            FL("找不到所选浏览器。请安装它，或在“设置 › 账号”中选择已安装的浏览器。")
        case .unknown:
            FL("解析器无法读取所选浏览器的 Cookie。请检查钥匙串权限或 Flayer 的完全磁盘访问权限，或在“设置 › 账号”中换一个浏览器。")
        }
    }

    static func classify(browser: YtDlpBrowser, stdout: Data, stderr: Data) -> Self? {
        let diagnostic = String(decoding: stderr.prefix(256 * 1024), as: UTF8.self).lowercased()
        if diagnostic.contains("find-generic-password failed")
            || diagnostic.contains("exception running find-generic-password")
            // The keychain wording must sit on one line, not across unrelated lines of a long log.
            || diagnostic.split(whereSeparator: \.isNewline).contains(where: { line in
                line.contains("keychain") && ["denied", "not allowed", "failed", "not found"].contains(where: line.contains)
            })
            || (browser.usesKeychainKey && diagnostic.contains("cannot decrypt") && diagnostic.contains("no key found")) {
            return .keychainAccess
        }
        // Chromium can report the decryption count in stdout when progress output is enabled.
        let progress = String(decoding: stdout.prefix(256 * 1024), as: UTF8.self).lowercased()
        if ["failed to decrypt cookie", "could not decrypt cookie", "unable to decrypt cookie",
            "cannot decrypt", "could not be decrypted"].contains(where: diagnostic.contains)
            || progress.split(whereSeparator: \.isNewline).contains(where: {
                $0.hasPrefix("extracted ") && $0.contains(" cookies ") && $0.contains(" could not be decrypted)")
            }) {
            return .decryptionFailed
        }
        if ["browser is not installed", "browser not installed", "\(browser.rawValue) is not installed"].contains(where: diagnostic.contains) {
            return .browserNotInstalled
        }
        let database = ["cookies database", "cookie database", "binarycookies", "cookies.sqlite"].contains(where: diagnostic.contains)
        let missing = ["not found", "could not find", "no such file"].contains(where: diagnostic.contains)
        let denied = ["operation not permitted", "permission denied", "full disk access"].contains(where: diagnostic.contains)
        if browser == .safari, denied, database || diagnostic.contains("safari") || diagnostic.contains("full disk access") {
            return .safariFullDiskAccess
        }
        if missing, database || diagnostic.contains("profile") {
            return browser == .safari ? .safariStoreMissing : .profileMissing
        }
        if (database && denied) || ["failed to load cookies", "unable to read cookies", "could not load cookies",
                                   "could not copy chrome cookie database"].contains(where: diagnostic.contains)
            || (diagnostic.contains("cookie") && denied) { return .unknown }
        return nil
    }
}

public enum YouTubeBrowserSessionOutcome: Equatable, Sendable {
    case signedIn, signedOut, cookieStoreUnreadable(BrowserCookieReadFailure)
    case resolverUnavailable, networkFailure, timedOut, inconclusive

    public var statusText: String {
        switch self {
        case .signedIn: FL("已通过浏览器登录")
        case .signedOut: FL("未登录")
        case .cookieStoreUnreadable: FL("读取失败")
        case .resolverUnavailable, .networkFailure, .timedOut, .inconclusive: FL("检测失败")
        }
    }

    public var message: String? {
        switch self {
        case .signedIn: nil
        case .signedOut: FL("所选浏览器没有可用的 Google 登录。请在该浏览器中登录 Google 后重新检测。")
        case .cookieStoreUnreadable(let failure): failure.message
        case .resolverUnavailable: FL("随 Flayer 附带的 YouTube 解析器缺失或版本过旧。请更新或重新安装 Flayer 后重新检测。")
        case .networkFailure: FL("解析器无法连接到 YouTube。请检查网络连接后重新检测。")
        case .timedOut: FL("YouTube 登录检测超时。请回应可能打开的钥匙串提示，或检查网络后重新检测。")
        case .inconclusive: FL("解析器未能确认 YouTube 登录状态。请在所选浏览器中打开 YouTube 确认登录后重新检测。")
        }
    }
}

public struct YouTubeBrowserSessionCheck: Sendable {
    public enum Refusal: Error, Equatable, Sendable { case optInRequired, browserUnavailable }

    private let executable: URL?
    private let runner: any LiveToolRunning
    private let isBrowserInstalled: @Sendable (YtDlpBrowser) -> Bool

    public init() {
        self.init(executable: BackendToolLocator.bundledExecutable("yt-dlp"), runner: LiveProcessRunner(),
                  isBrowserInstalled: { DefaultBrowser.applicationURL(for: $0) != nil })
    }

    init(executable: URL?, runner: any LiveToolRunning, isBrowserInstalled: @escaping @Sendable (YtDlpBrowser) -> Bool = { _ in true }) {
        self.executable = executable
        self.runner = runner
        self.isBrowserInstalled = isBrowserInstalled
    }

    public func check(setting: GoogleBrowserLoginSetting, defaultBrowser: YtDlpBrowser?) async throws -> YouTubeBrowserSessionOutcome {
        guard setting.enabled, setting.isConfirmed else { throw Refusal.optInRequired }
        guard let browser = setting.browser(defaultBrowser: defaultBrowser) else { throw Refusal.browserUnavailable }
        try Task.checkCancellation()
        guard let executable else { return .resolverUnavailable }
        do {
            let result = try await runner.run(executable: executable, arguments: Self.arguments(browser: browser), timeout: 25)
            try Task.checkCancellation()
            let outcome = Self.classify(exitCode: result.exitCode, stdout: result.stdout, stderr: result.stderr, browser: browser)
            // A missing profile and an uninstalled browser can yield the same helper error. Ask
            // Launch Services only in this case. This never looks at any browser profile.
            switch outcome {
            case .cookieStoreUnreadable(.profileMissing), .cookieStoreUnreadable(.safariStoreMissing):
                if !isBrowserInstalled(browser) { return .cookieStoreUnreadable(.browserNotInstalled) }
            default: break
            }
            return outcome
        } catch is CancellationError {
            throw CancellationError()
        } catch LiveResolverError.cancelled {
            throw CancellationError()
        } catch LiveResolverError.timedOut {
            return .timedOut
        } catch LiveResolverError.launchFailed {
            return .resolverUnavailable
        } catch {
            return .inconclusive
        }
    }

    static let successMarker = "[Flayer] YouTube session found"

    static func arguments(browser: YtDlpBrowser) -> [String] {
        // :ytsubs requires account cookies before redirecting to youtube.com/feed/subscriptions.
        // An empty item range skips every entry. The playlist-stage print still runs for an empty feed.
        ["--ignore-config", "--no-plugin-dirs", "--no-cache-dir", "--no-colors",
         "--simulate", "--playlist-items", "1:0", "--print", "playlist:\(successMarker)",
         "--use-extractors", "youtube:subscriptions,youtube:tab",
         "--retries", "0", "--extractor-retries", "0", "--socket-timeout", "12"]
        + GoogleBrowserLogin.arguments(browser: browser) + [":ytsubs"]
    }

    static func classify(exitCode: Int32, stdout: Data, stderr: Data, browser: YtDlpBrowser) -> YouTubeBrowserSessionOutcome {
        if let failure = BrowserCookieReadFailure.classify(browser: browser, stdout: stdout, stderr: stderr) {
            return .cookieStoreUnreadable(failure)
        }
        let diagnostic = String(decoding: stderr.prefix(256 * 1024), as: UTF8.self).lowercased()
        if ["no such option", "unrecognized argument", "unknown option", "unsupported url: :ytsubs",
            "invalid extractor", "no suitable extractor found for url :ytsubs"].contains(where: diagnostic.contains) {
            return .resolverUnavailable
        }
        if ["timed out", "read timeout", "connect timeout"].contains(where: diagnostic.contains) { return .timedOut }
        if ["http error ", "urlopen error", "unable to download webpage", "unable to download api page",
            "network is unreachable", "connection reset", "connection refused", "temporary failure in name resolution",
            "certificate verify failed"].contains(where: diagnostic.contains) {
            return .networkFailure
        }
        if ["login details are needed to download this content", "youtube account cookies are no longer valid",
            "please sign in to view your subscriptions"].contains(where: diagnostic.contains) {
            return .signedOut
        }
        let lines = String(decoding: stdout.prefix(256 * 1024), as: UTF8.self).split(whereSeparator: \.isNewline)
        if exitCode == 0, lines.contains(Substring(successMarker)) { return .signedIn }
        // Unknown helper output or a bot challenge cannot establish whether a local session exists.
        return .inconclusive
    }
}
