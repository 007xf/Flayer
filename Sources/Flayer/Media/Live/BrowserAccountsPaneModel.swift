import Foundation
import Observation

/// The local history of a completed import. YouTube's cookie-name signal and probe result stay in memory.
struct BrowserAccountsReadRecord: Codable, Equatable, Sendable {
    let browser: YtDlpBrowser
    let readAt: Date
    let platforms: [String: BrowserCookieImportPlatformResult]
}

enum BrowserAccountRowState: Equatable {
    case ownStore(AccountSignIn)
    case verifiedInBrowser
    case browserLoginInfo
    case browserReadFailed

    var statusText: String {
        switch self {
        case .ownStore(.signedIn): FL("已登录")
        case .ownStore(.hasLoginInfo): FL("有登录信息")
        case .ownStore(.signedOut): FL("未登录")
        case .verifiedInBrowser: FL("已通过浏览器登录")
        case .browserLoginInfo: FL("已发现浏览器登录信息")
        case .browserReadFailed: FL("读取失败")
        }
    }

    var actions: [AccountRowAction] {
        switch self {
        case .ownStore(let state): AccountRowAction.actions(for: state)
        case .verifiedInBrowser: AccountRowAction.actions(for: .signedIn)
        case .browserLoginInfo: AccountRowAction.actions(for: .hasLoginInfo)
        case .browserReadFailed: AccountRowAction.actions(for: .signedOut)
        }
    }
}

/// Preference backing seam for `BrowserAccountsPaneModel`, decoupling Media/Live from app-layer preference stores.
@MainActor
protocol BrowserAccountsPreferencesStore: AnyObject {
    var browserAccountsSetting: GoogleBrowserLoginSetting { get }
    var googleBrowserLogin: GoogleBrowserLoginSetting { get }
    var browserAccountLastRead: BrowserAccountsReadRecord? { get }
    var youtubeBrowserReadPaused: Bool { get }

    func disableBrowserAccounts()
    func confirmBrowserAccountsConsent(browserName: String, noticeVersion: Int)
    func setBrowserAccountsBrowserName(_ name: String)
    func setYouTubeBrowserReadPaused(_ paused: Bool)
    func recordBrowserAccountsRead(_ record: BrowserAccountsReadRecord)
}

/// The shared browser controls and the account rows use the same sign-in state for their text and actions.
@MainActor
@Observable
final class BrowserAccountsPaneModel {
    struct Row: Identifiable, Equatable {
        let id: String
        let name: String
        let brandHex: UInt32
        let state: BrowserAccountRowState

        var statusText: String { state.statusText }
        var actions: [AccountRowAction] { state.actions }
    }

    enum SignInTarget: Equatable {
        case flayer(LoginPlatform)
        case browser(browser: YtDlpBrowser, url: URL)
        case chooseBrowser
    }

    enum Failure: Equatable {
        case consentRequired
        case browserUnavailable
        case importFailed(BrowserCookieImportFailure)
        case youtubeCheckFailed(YouTubeBrowserSessionOutcome)

        var recoveryHint: String? {
            switch self {
            case .consentRequired:
                FL("请先开启并确认使用浏览器中的登录状态。")
            case .browserUnavailable:
                FL("系统默认浏览器 Flayer 无法读取，请选择要使用的浏览器。")
            case .importFailed(.cookieStoreUnreadable(let reason)):
                reason.message
            case .importFailed(.resolverUnavailable):
                FL("随 Flayer 附带的解析器不可用。请更新或重新安装 Flayer 后再试。")
            case .importFailed(.timedOut):
                FL("读取浏览器登录状态超时。请回应可能打开的钥匙串提示后再试。")
            case .importFailed(.privateInputUnavailable):
                FL("无法准备浏览器登录读取所需的临时文件。请检查可用磁盘空间后再试。")
            case .importFailed(.unreadableDump):
                FL("无法读取浏览器导出的登录数据。请重新读取或换一个浏览器。")
            case .importFailed(.helperFailed):
                FL("无法读取浏览器登录状态。请重新读取或换一个浏览器。")
            case .youtubeCheckFailed(let outcome):
                outcome.message
            }
        }
    }

    enum SectionState: Equatable {
        case off, consentRequired, browserUnavailable, ready, reading, failed(Failure)
    }

    static var switchTitle: String { BrowserAccountsNoticeText.title }
    static var readTitle: String { BrowserAccountsNoticeText.readTitle }
    static var platformSignOutHint: String { BrowserAccountsNoticeText.platformSignOut }
    static var youtubeSignOutHint: String {
        FL("请在所选浏览器中退出 YouTube。Flayer 已停止为 YouTube 读取浏览器登录状态。")
    }

    @ObservationIgnored private let preferences: any BrowserAccountsPreferencesStore
    @ObservationIgnored private let youTube: YouTubeBrowserAccountModel
    @ObservationIgnored private let defaultBrowser: @MainActor () -> YtDlpBrowser?
    @ObservationIgnored private let importBrowser: @MainActor (YtDlpBrowser) async throws -> BrowserCookieImportReport
    @ObservationIgnored private let ownSignIn: @MainActor (LoginPlatform) async -> AccountSignIn
    @ObservationIgnored private let clearOwnStore: @MainActor (String) async -> Void
    @ObservationIgnored private let onAccountsChanged: @MainActor () -> Void
    @ObservationIgnored private var refreshGeneration = 0
    private var ownStates: [String: AccountSignIn] = [:]
    private var readTask: Task<Void, Never>?
    private var readFailure: Failure?
    private var readHadDecryptionWarning = false
    private(set) var isSigningOut = false
    private(set) var needsConsent = false

    init(preferences: any BrowserAccountsPreferencesStore, youTube: YouTubeBrowserAccountModel,
         defaultBrowser: @escaping @MainActor () -> YtDlpBrowser?,
         importBrowser: @escaping @MainActor (YtDlpBrowser) async throws -> BrowserCookieImportReport,
         ownSignIn: @escaping @MainActor (LoginPlatform) async -> AccountSignIn,
         clearOwnStore: @escaping @MainActor (String) async -> Void,
         onAccountsChanged: @escaping @MainActor () -> Void) {
        self.preferences = preferences
        self.youTube = youTube
        self.defaultBrowser = defaultBrowser
        self.importBrowser = importBrowser
        self.ownSignIn = ownSignIn
        self.clearOwnStore = clearOwnStore
        self.onAccountsChanged = onAccountsChanged
    }

    var rows: [Row] {
        LoginPlatforms.all.map { platform in
            let own = ownStates[platform.id] ?? .signedOut
            let browserApplies = platform.usesGoogleSignIn && isEnabled && !youtubeIsPaused
            let state = browserApplies ? youTube.rowSignIn(ownStoreState: own) : .ownStore(own)
            return Row(id: platform.id, name: platform.displayName,
                       brandHex: LivePlatformMatcher.info(platform.id).brandColorHex, state: state)
        }
    }

    var chosenBrowser: YtDlpBrowser? { preferences.browserAccountsSetting.chosen }
    var effectiveBrowser: YtDlpBrowser? { chosenBrowser ?? defaultBrowser() }
    var isEnabled: Bool {
        let setting = preferences.browserAccountsSetting
        return setting.enabled && setting.isConfirmed
    }
    var isReading: Bool { readTask != nil }
    var canRead: Bool { isEnabled && effectiveBrowser != nil && !isReading && !isSigningOut }
    var lastReadAt: Date? { preferences.browserAccountLastRead?.readAt }
    var lastReadBrowser: YtDlpBrowser? { preferences.browserAccountLastRead?.browser }
    var lastReadResults: [String: BrowserCookieImportPlatformResult] { preferences.browserAccountLastRead?.platforms ?? [:] }
    /// Set after a successful read when the browser had cookies Flayer could not decrypt. The read still imported the rest.
    var readWarning: String? { readHadDecryptionWarning ? BrowserCookieReadFailure.decryptionFailed.message : nil }
    var youtubeIsPaused: Bool { preferences.youtubeBrowserReadPaused }

    var sectionState: SectionState {
        if isReading { return .reading }
        if needsConsent || (preferences.browserAccountsSetting.enabled && !isEnabled) { return .consentRequired }
        guard isEnabled else { return .off }
        guard effectiveBrowser != nil else { return .browserUnavailable }
        if let failure = readFailure ?? youtubeCheckFailure { return .failed(failure) }
        return .ready
    }

    var failure: Failure? {
        switch sectionState {
        case .consentRequired: .consentRequired
        case .browserUnavailable: .browserUnavailable
        case .failed(let failure): failure
        default: nil
        }
    }

    private var youtubeCheckFailure: Failure? {
        guard !youtubeIsPaused, case .checked(let result) = youTube.state else { return nil }
        switch result.outcome {
        case .signedIn, .signedOut: return nil
        default: return .youtubeCheckFailed(result.outcome)
        }
    }

    func requestEnabled(_ enabled: Bool) {
        if enabled {
            needsConsent = !isEnabled
        } else {
            needsConsent = false
            readTask?.cancel()
            readFailure = nil
            readHadDecryptionWarning = false
            preferences.disableBrowserAccounts()
            updateYouTubeChoice()
        }
    }

    /// A nil browser is the explicitly selected system-default option, when that browser is supported.
    @discardableResult
    func confirmConsent(browser: YtDlpBrowser?) -> Bool {
        guard needsConsent, (browser ?? defaultBrowser()) != nil else { return false }
        preferences.confirmBrowserAccountsConsent(
            browserName: browser?.rawValue ?? "",
            noticeVersion: GoogleBrowserLoginSetting.currentNoticeVersion
        )
        needsConsent = false
        readFailure = nil
        updateYouTubeChoice()
        return true
    }

    func cancelConsent() { needsConsent = false }

    func chooseBrowser(_ browser: YtDlpBrowser?) {
        guard browser != chosenBrowser else { return }
        readTask?.cancel()
        readFailure = nil
        readHadDecryptionWarning = false
        preferences.setBrowserAccountsBrowserName(browser?.rawValue ?? "")
        updateYouTubeChoice()
    }

    func refresh() async {
        guard !isReading, !isSigningOut else { return }
        updateYouTubeChoice()
        refreshGeneration &+= 1
        let generation = refreshGeneration
        var states: [String: AccountSignIn] = [:]
        for platform in LoginPlatforms.all { states[platform.id] = await ownSignIn(platform) }
        guard refreshGeneration == generation, !Task.isCancelled else { return }
        ownStates = states
    }

    func signInTarget(for platformID: String) -> SignInTarget? {
        guard let platform = LoginPlatforms.platform(platformID) else { return nil }
        guard platform.usesGoogleSignIn else { return .flayer(platform) }
        guard let browser = effectiveBrowser else { return .chooseBrowser }
        return .browser(browser: browser, url: platform.loginURL)
    }

    /// Clears Flayer's store. For YouTube the returned text tells the user where to finish signing out.
    @discardableResult
    func signOut(platformID: String) async -> String? {
        guard !isReading, !isSigningOut, let platform = LoginPlatforms.platform(platformID) else { return nil }
        isSigningOut = true
        refreshGeneration &+= 1
        defer { isSigningOut = false }
        if platform.usesGoogleSignIn {
            preferences.setYouTubeBrowserReadPaused(true)
            updateYouTubeChoice()
        }
        await clearOwnStore(platformID)
        ownStates[platformID] = await ownSignIn(platform)
        return platform.usesGoogleSignIn ? Self.youtubeSignOutHint : nil
    }

    func read() async {
        guard !Task.isCancelled, canRead, let browser = effectiveBrowser else { return }
        refreshGeneration &+= 1
        readFailure = nil
        readHadDecryptionWarning = false
        let task = Task { await self.read(browser: browser) }
        readTask = task
        await withTaskCancellationHandler(operation: { await task.value }, onCancel: { task.cancel() })
        readTask = nil
        await refresh()
    }

    private func updateYouTubeChoice() {
        let setting = preferences.googleBrowserLogin
        youTube.update(setting: setting, defaultBrowser: setting.enabled && setting.isConfirmed && setting.chosen == nil ? defaultBrowser() : nil)
    }

    private func read(browser: YtDlpBrowser) async {
        do {
            let report = try await importBrowser(browser)
            try Task.checkCancellation()
            guard isEnabled, effectiveBrowser == browser else { return }
            // Pressing Read is an explicit request to resume the YouTube check, regardless of the cookie-name signal.
            preferences.recordBrowserAccountsRead(.init(browser: browser, readAt: report.readAt, platforms: report.platforms))
            readHadDecryptionWarning = report.hasDecryptionWarning
            var importedAny = false
            for (id, result) in report.platforms {
                if case .imported(_, let state) = result { ownStates[id] = state; importedAny = true }
            }
            // The login window posts this after a sign-in; other open Accounts views refresh on it.
            if importedAny { onAccountsChanged() }
            youTube.update(setting: preferences.googleBrowserLogin, defaultBrowser: browser)
            youTube.noteBrowserImport(hasYouTubeCookies: report.hasYouTubeCookies)
            await youTube.check()
        } catch is CancellationError {
            // Changing the switch or browser drops results from the previous request.
        } catch let failure as BrowserCookieImportFailure {
            if !Task.isCancelled { readFailure = .importFailed(failure) }
        } catch {
            if !Task.isCancelled { readFailure = .importFailed(.helperFailed) }
        }
    }
}
