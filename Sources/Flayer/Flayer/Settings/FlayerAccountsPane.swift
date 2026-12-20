import AppKit
import SwiftUI

// 设置 › 账号: platform logins kept inside Flayer, and the browser sign-in that signs those platforms in from the user's own browser.

/// What the accounts pane lists and what its buttons do to Flayer's own per-platform stores.
@MainActor
@Observable
final class FlayerAccountsModel {
    struct Row: Identifiable, Equatable {
        let id: String
        let name: String
        let brandHex: UInt32
        var state: AccountSignIn
    }

    private(set) var rows: [Row]
    @ObservationIgnored private let sessions: LiveBrowserSessionStore?

    /// `states` seeds the rows (snapshots and tests); the real pane reads the stores with `refresh()`.
    init(sessions: LiveBrowserSessionStore?, states: [String: AccountSignIn] = [:]) {
        self.sessions = sessions
        rows = LoginPlatforms.all.map { platform in
            Row(id: platform.id, name: platform.displayName, brandHex: LivePlatformMatcher.info(platform.id).brandColorHex,
                state: states[platform.id] ?? .signedOut)
        }
    }

    func refresh() async {
        guard let sessions else { return }
        for platform in LoginPlatforms.all {
            let state = await sessions.signInState(for: platform)
            if let index = rows.firstIndex(where: { $0.id == platform.id }), rows[index].state != state { rows[index].state = state }
        }
    }

    /// Clears that platform's own store and nothing else, then reads the states again.
    func signOut(platformID: String) async {
        await sessions?.signOut(platformID: platformID)
        if sessions == nil, let index = rows.firstIndex(where: { $0.id == platformID }) { rows[index].state = .signedOut }
        await refresh()
    }

    func signOutAll() async {
        await sessions?.signOutAll()
        if sessions == nil { for index in rows.indices { rows[index].state = .signedOut } }
        await refresh()
    }

    var hasAnyLogin: Bool { rows.contains { $0.state != .signedOut } }
}

/// What connects an error card, the sign-in window and the accounts pane: the action that asked for a login.
@MainActor
enum FlayerAccountsFlow {
    static let changed = Notification.Name("app.flayer.accountsChanged")
    /// A pending action older than this is forgotten: a later read must not replay a long-abandoned request.
    static let pendingLifetime: TimeInterval = 30 * 60
    private static var pending: LoginRetryOnce?
    private static var pendingSince = Date.distantPast
    /// The platform whose login the pending action waits for.
    private static var pendingPlatformID: String?

    /// Replaces the pending action (an earlier one is dropped, never run). It waits for the login of `platformID`.
    static func arm(_ retry: LoginRetryOnce?, platformID: String? = nil) {
        if pending !== retry { pending?.cancel() }
        pending = retry
        pendingPlatformID = retry == nil ? nil : platformID
        pendingSince = Date()
    }

    /// Forgets the pending action without running it.
    static func clearPending() { arm(nil) }

    static func currentPending(now: Date = Date()) -> LoginRetryOnce? {
        guard let pending, pending.isPending, now.timeIntervalSince(pendingSince) < pendingLifetime else { return nil }
        return pending
    }

    static var hasPending: Bool { currentPending() != nil }

    /// Runs the pending action once; false when there is none. With a platform, only an action that waits for that
    /// platform's login runs: finishing another platform's login leaves it pending.
    @discardableResult static func runPending(forPlatform platformID: String? = nil) -> Bool {
        guard let pending = currentPending() else { return false }
        if let platformID, let waiting = pendingPlatformID, waiting != platformID { return false }
        return pending.run()
    }

    /// The login platform the Google option belongs to (the YouTube row).
    static let googlePlatformID = "youtube"

    /// After a read that made YouTube usable through the browser: runs the pending retry only when it waits for the YouTube login.
    @discardableResult static func continueAfterGoogleLogin() -> Bool { runPending(forPlatform: googlePlatformID) }

    static func notifyChanged() { NotificationCenter.default.post(name: changed, object: nil) }
}

/// Snapshots only: the pane drawn from a seeded value instead of the stores.
struct AccountsPaneFixture {
    let display: AccountsPaneDisplay
}

/// The capsule an account row offers for a state: exactly one, never a dimmed one. Login information that may have lapsed is
/// signed out of; a later read or 登录 signs the platform in again.
enum AccountRowAction: Hashable {
    case signIn, signOut

    static func actions(for state: AccountSignIn) -> [AccountRowAction] {
        switch state {
        case .signedOut: return [.signIn]
        case .signedIn, .hasLoginInfo: return [.signOut]
        }
    }
}

// MARK: - What the pane draws

/// Everything the accounts pane draws, as one value: computed from the back-end model (`make`) or seeded by a snapshot fixture.
/// Row states come only from the model's combined row state; the view never mixes sources.
struct AccountsPaneDisplay: Equatable {
    enum RowState: Equatable { case signedOut, signedIn, hasLoginInfo, browserSignedIn, needsSignIn }

    struct Row: Identifiable, Equatable {
        let id: String
        let name: String
        let brandHex: UInt32
        var state: RowState
        /// The tooltip of the status text.
        var help: String? = nil
        /// YouTube after 登录 opened the browser: the status says to press 读取, until the next read.
        var awaitsRead = false
    }

    enum Failure: Equatable {
        case safariFullDiskAccess
        case keychainDenied(browser: String)
        case browserMissing(browser: String)
        case noProfile(browser: String)
        case generic(browser: String, reason: String)
    }

    /// A platform the read found but could not sign in (expired, excluded, not written), with its reason.
    struct Problem: Equatable {
        let name: String
        let reason: String
    }

    enum Phase: Equatable {
        case neverRead
        case reading(YtDlpBrowser)
        /// A finished read: the platforms it signed in (pane order) and the ones it could not.
        case read(at: Date, browser: String, signedIn: [String], problems: [Problem])
        case failed(at: Date?, Failure)
    }

    /// One line under the read row: a glyph, the main line, an optional detail and an optional button.
    struct ResultRow: Equatable, Identifiable {
        enum Tone: Equatable { case success, warning }
        let tone: Tone
        let main: String
        var detail: String? = nil
        var opensFullDiskAccess = false
        var id: String { main }
    }

    var isEnabled: Bool
    var phase: Phase
    /// The picker's value: a browser's raw name, or "" for the system default.
    var browserSelection: String
    var defaultInfo: DefaultBrowser.Info
    var installed: [YtDlpBrowser]
    var effectiveBrowser: YtDlpBrowser?
    var rows: [Row]
    /// Warnings that go with a finished read (cookies not decrypted, YouTube not confirmed) or with 登录 for YouTube.
    var notices: [ResultRow] = []
    /// The clock the read time is told against (fixed in snapshots).
    var now: Date = Date()

    var isReading: Bool { if case .reading = phase { return true } else { return false } }
    var canRead: Bool { isEnabled && effectiveBrowser != nil && !isReading }
    var hasAnyLogin: Bool { rows.contains { $0.state != .signedOut } }

    var pickerItems: [(String, String)] {
        var list = installed
        if let chosen = YtDlpBrowser(rawValue: browserSelection), !list.contains(chosen) { list.append(chosen) }
        return [("", AccountsSettingsPane.defaultChoiceTitle(defaultInfo))] + list.map { ($0.rawValue, $0.displayName) }
    }

    /// The caption of the read row.
    var readCaption: String {
        switch phase {
        case .neverRead:
            return FL("还没有读取过。读取时 macOS 可能会请求权限。")
        case .reading(let browser):
            // Safari and Firefox keep no cookie key in the Keychain, so no Keychain prompt is announced for them.
            let raw = browser.usesKeychainKey ? FL("正在读取 \(verbatim: browser.displayName)… 如果出现钥匙串提示，请点“允许”。")
                : FL("正在读取 \(verbatim: browser.displayName)…")
            return FlayerAppNameSpacing.format(raw, appName: browser.displayName)
        case .read(let at, _, _, _):
            return FL("上次读取：\(verbatim: AccountsReadTime.text(at, now: now))")
        case .failed(let at, _):
            guard let at else { return FL("还没有读取过。读取时 macOS 可能会请求权限。") }
            return FL("上次读取：\(verbatim: AccountsReadTime.text(at, now: now)) · 未能读取")
        }
    }

    /// The rows under the read row. None while off and while reading (the previous result is hidden then).
    var resultRows: [ResultRow] {
        guard isEnabled else { return [] }
        var result: [ResultRow] = []
        switch phase {
        case .reading:
            return []
        case .neverRead:
            break
        case .read(_, let browser, let names, let problems):
            if names.isEmpty {
                let raw = FL("浏览器里没有找到可用的登录。先在 \(verbatim: browser) 中登录要用的平台，再读取一次。")
                result.append(.init(tone: .warning, main: FlayerAppNameSpacing.format(raw, appName: browser)))
            } else {
                let list = names.joined(separator: FL("、"))
                // One platform has its own sentence: the count forms of many languages are not the plural of the word.
                result.append(.init(tone: .success, main: names.count == 1 ? FL("已登录 1 个平台：\(verbatim: list)")
                                    : FL("已登录 \(names.count) 个平台：\(verbatim: list)")))
            }
            let reasons = problems.map { FL("\(verbatim: $0.name)：\(verbatim: $0.reason)。") }
            if let first = reasons.first {
                let detail = reasons.dropFirst().reduce(first) { LocalToolErrorCopy.sentences($0, $1) }
                result.append(.init(tone: .warning, main: problems.count == 1 ? FL("1 个平台没有登录") : FL("\(problems.count) 个平台没有登录"),
                                    detail: detail))
            }
        case .failed(_, let failure):
            result.append(Self.row(for: failure))
        }
        return result + notices
    }

    /// What VoiceOver announces when a read has finished.
    var announcement: String? {
        if case .read(_, _, let names, _) = phase, !names.isEmpty {
            return names.count == 1 ? FL("已登录 1 个平台") : FL("已登录 \(names.count) 个平台")
        }
        return resultRows.first?.main
    }

    static func row(for failure: Failure) -> ResultRow {
        switch failure {
        case .safariFullDiskAccess:
            return .init(tone: .warning, main: FL("Safari 的登录数据受系统保护"),
                         detail: FL("请在“隐私与安全性 › 完全磁盘访问权限”中打开 Flayer，然后再读取一次。"), opensFullDiskAccess: true)
        case .keychainDenied(let browser):
            let raw = FL("读取 \(verbatim: browser) 的登录需要钥匙串里的“\(verbatim: browser) Safe Storage”。再按一次“读取”，在提示中点“允许”。")
            return .init(tone: .warning, main: FL("没有获得钥匙串访问权限"),
                         detail: FlayerAppNameSpacing.format(raw, appName: browser))
        case .browserMissing(let browser):
            return .init(tone: .warning, main: FlayerAppNameSpacing.format(FL("这台 Mac 上没有找到 \(verbatim: browser)"), appName: browser),
                         detail: FL("请选择其他浏览器。"))
        case .noProfile(let browser):
            return .init(tone: .warning, main: FlayerAppNameSpacing.format(FL("\(verbatim: browser) 里没有可用的个人资料"), appName: browser),
                         detail: FL("打开一次这个浏览器并登录后再读取。"))
        case .generic(let browser, let reason):
            return .init(tone: .warning, main: FlayerAppNameSpacing.format(FL("未能读取 \(verbatim: browser)"), appName: browser),
                         detail: reason.isEmpty ? nil : reason)
        }
    }

    /// The back end's combined row state in the pane's five states. A YouTube sign-in found in the browser but not yet confirmed is
    /// login information; a YouTube browser read that fails after it was in use needs a new sign-in.
    static func rowState(_ state: BrowserAccountRowState) -> RowState {
        switch state {
        case .ownStore(.signedOut): return .signedOut
        case .ownStore(.signedIn): return .signedIn
        case .ownStore(.hasLoginInfo), .browserLoginInfo: return .hasLoginInfo
        case .verifiedInBrowser: return .browserSignedIn
        case .browserReadFailed: return .needsSignIn
        }
    }

    static func failure(_ failure: BrowserCookieImportFailure, browser: String) -> Failure {
        switch failure {
        case .cookieStoreUnreadable(.safariFullDiskAccess): return .safariFullDiskAccess
        case .cookieStoreUnreadable(.keychainAccess): return .keychainDenied(browser: browser)
        case .cookieStoreUnreadable(.browserNotInstalled): return .browserMissing(browser: browser)
        case .cookieStoreUnreadable(.profileMissing), .cookieStoreUnreadable(.safariStoreMissing): return .noProfile(browser: browser)
        default: return .generic(browser: browser, reason: BrowserAccountsPaneModel.Failure.importFailed(failure).recoveryHint ?? "")
        }
    }

    /// The pane's value from the back-end model. `failedAt` is when the last read failed (the model keeps no time for a failure).
    @MainActor
    static func make(model: BrowserAccountsPaneModel, defaultInfo: DefaultBrowser.Info, installed: [YtDlpBrowser], failedAt: Date?,
                     awaitsYouTubeRead: Bool, youTubeBrowserMissing: String?, now: Date = Date()) -> AccountsPaneDisplay {
        let effective = model.effectiveBrowser
        let modelRows = model.rows
        let results = model.lastReadResults
        let lastBrowser = model.lastReadBrowser
        let lastReadAt = model.lastReadAt
        let rows = modelRows.map { row -> Row in
            let state = rowState(row.state)
            var help: String?
            switch state {
            case .signedIn:
                if case .some(.imported) = results[row.id], let lastBrowser, let lastReadAt {
                    let raw = FL("从 \(verbatim: lastBrowser.displayName) 读取于 \(verbatim: AccountsReadTime.text(lastReadAt, now: now))")
                    help = FlayerAppNameSpacing.format(raw, appName: lastBrowser.displayName)
                }
            case .hasLoginInfo:
                help = FL("这个平台无法确认登录是否仍然有效")
            case .browserSignedIn:
                help = effective.map {
                    FlayerAppNameSpacing.format(FL("播放时读取 \(verbatim: $0.displayName) 中的 Google 登录，Flayer 不保存"), appName: $0.displayName)
                }
            case .signedOut, .needsSignIn:
                help = nil
            }
            let awaits = awaitsYouTubeRead && row.id == FlayerAccountsFlow.googlePlatformID && (state == .signedOut || state == .needsSignIn)
            return Row(id: row.id, name: row.name, brandHex: row.brandHex, state: state, help: help, awaitsRead: awaits)
        }
        let browserName = (effective ?? lastBrowser)?.displayName ?? FL("浏览器")
        var notices: [ResultRow] = []
        let phase: Phase
        if model.isReading, let effective {
            phase = .reading(effective)
        } else if case .failed(.importFailed(let failure)) = model.sectionState {
            phase = .failed(at: failedAt, Self.failure(failure, browser: browserName))
        } else if let lastReadAt {
            // YouTube counts when the read found its sign-in in the browser (it is never imported, see BrowserCookieImport).
            let names = modelRows.filter { row in
                if row.state == .verifiedInBrowser || row.state == .browserLoginInfo { return true }
                switch results[row.id] {
                case .some(.imported), .some(.skipped(.existingSignIn)): return true
                default: return false
                }
            }.map(\.name)
            phase = .read(at: lastReadAt, browser: lastBrowser?.displayName ?? browserName, signedIn: names, problems: [])
            if let warning = model.readWarning { notices.append(.init(tone: .warning, main: FL("有些 Cookie 未能读取"), detail: warning)) }
            if case .failed(.youtubeCheckFailed(let outcome)) = model.sectionState {
                notices.append(.init(tone: .warning, main: FL("未能确认 YouTube 登录"), detail: outcome.message))
            }
        } else {
            phase = .neverRead
        }
        if let youTubeBrowserMissing {
            let main = FlayerAppNameSpacing.format(FL("这台 Mac 上没有找到 \(verbatim: youTubeBrowserMissing)"), appName: youTubeBrowserMissing)
            notices.append(.init(tone: .warning, main: main))
        }
        return AccountsPaneDisplay(isEnabled: model.isEnabled, phase: phase, browserSelection: model.chosenBrowser?.rawValue ?? "",
                                   defaultInfo: defaultInfo, installed: installed, effectiveBrowser: effective, rows: rows,
                                   notices: notices, now: now)
    }

    /// Rows for snapshots and tests: every platform in pane order, in the given states (signed out otherwise).
    static func rows(_ states: [String: RowState]) -> [Row] {
        LoginPlatforms.all.map { platform in
            Row(id: platform.id, name: platform.displayName, brandHex: LivePlatformMatcher.info(platform.id).brandColorHex,
                state: states[platform.id] ?? .signedOut)
        }
    }

    static func == (lhs: AccountsPaneDisplay, rhs: AccountsPaneDisplay) -> Bool {
        lhs.isEnabled == rhs.isEnabled && lhs.phase == rhs.phase && lhs.browserSelection == rhs.browserSelection
            && lhs.defaultInfo.appName == rhs.defaultInfo.appName && lhs.defaultInfo.browser == rhs.defaultInfo.browser
            && lhs.installed == rhs.installed && lhs.effectiveBrowser == rhs.effectiveBrowser && lhs.rows == rhs.rows
            && lhs.notices == rhs.notices && lhs.now == rhs.now
    }
}

/// The time of the last read: 今天 14:32, 昨天 09:10, or the date with the time.
enum AccountsReadTime {
    static func text(_ date: Date, now: Date, calendar: Calendar = .current) -> String {
        let time = date.formatted(.dateTime.hour().minute())
        if calendar.isDate(date, inSameDayAs: now) { return FL("今天 \(verbatim: time)") }
        if let yesterday = calendar.date(byAdding: .day, value: -1, to: now), calendar.isDate(date, inSameDayAs: yesterday) {
            return FL("昨天 \(verbatim: time)")
        }
        return date.formatted(.dateTime.month().day().hour().minute())
    }
}

// MARK: - The pane

struct AccountsSettingsPane: View {
    let session: FlayerSession
    /// Snapshots: the value drawn instead of the model's.
    private let fixture: AccountsPaneDisplay?
    @StateObject private var holder: FlayerLocal<BrowserAccountsPaneModel?>
    @StateObject private var local = FlayerLocal(LocalState())
    /// A control another window asked to show (the browser sign-in section); handled once, then cleared.
    @Binding private var focus: FlayerSettingsFocus?
    @Environment(\.flayerTextScale) private var textScale
    @Environment(\.flayerSnapshot) private var snapshot
    static let sectionID = "accounts.browserSignIn"
    /// Where YouTube's 登录 leads in the chosen browser: Google's sign-in, back to YouTube afterwards.
    static let youTubeSignInURL = URL(string: "https://accounts.google.com/ServiceLogin?service=youtube&continue=https%3A%2F%2Fwww.youtube.com%2F")!

    /// What only the view keeps: the system's browser facts and the short-lived results of its own actions.
    struct LocalState {
        var defaultInfo = DefaultBrowser.Info(appName: nil, browser: nil)
        var installed: [YtDlpBrowser] = []
        var failedAt: Date?
        var awaitsYouTubeRead = false
        var youTubeBrowserMissing: String?
    }

    init(session: FlayerSession, fixture: AccountsPaneDisplay? = nil, focus: Binding<FlayerSettingsFocus?> = .constant(nil)) {
        self.session = session
        self.fixture = fixture
        _focus = focus
        // The coordinator's own session store: any other instance would sync a different live HTTP session.
        _holder = StateObject(wrappedValue: FlayerLocal(fixture == nil
            ? BrowserAccountsPaneModel(preferences: .shared, sessions: session.controller.liveBrowserSessions) : nil))
    }

    private var model: BrowserAccountsPaneModel? { holder.value }

    private var display: AccountsPaneDisplay {
        if let fixture { return fixture }
        let state = local.value
        guard let model else {
            return AccountsPaneDisplay(isEnabled: false, phase: .neverRead, browserSelection: "", defaultInfo: state.defaultInfo,
                                       installed: state.installed, effectiveBrowser: nil, rows: AccountsPaneDisplay.rows([:]))
        }
        return .make(model: model, defaultInfo: state.defaultInfo, installed: state.installed, failedAt: state.failedAt,
                     awaitsYouTubeRead: state.awaitsYouTubeRead, youTubeBrowserMissing: state.youTubeBrowserMissing)
    }

    var body: some View {
        let display = display
        ScrollViewReader { proxy in
            form(display)
                .onChange(of: focus, initial: true) { _, target in
                    guard target == .browserSignIn else { return }
                    focus = nil
                    // The form has been laid out by the next turn of the run loop when the pane has just appeared.
                    DispatchQueue.main.async { proxy.scrollTo(Self.sectionID, anchor: .top) }
                }
        }
    }

    private func form(_ display: AccountsPaneDisplay) -> some View {
        Form {
            Section(FL("从浏览器登录")) { browserSection(display) }
            Section(FL("平台")) {
                SettingsNote(text: FL("登录信息保存在 Flayer 自己的登录存储里；从浏览器读取的登录和在 Flayer 中登录一样。YouTube 例外：Google 的登录不保存，播放时由解析器读取浏览器。"))
                ForEach(display.rows) { row in accountRow(row, display: display) }
            }
            Section {
                LabeledContent {
                    SettingsButton(FL("全部退出…")) { confirmSignOutAll() }.disabled(!display.hasAnyLogin)
                } label: {
                    Text(FL("全部退出"))
                    Text(FL("清除所有平台在 Flayer 中的登录数据。不影响浏览器。")).settingsCaption()
                }
            }
        }
        .task { await refresh() }
        .onReceive(NotificationCenter.default.publisher(for: FlayerAccountsFlow.changed)) { _ in Task { await refresh() } }
    }

    /// Reads the stores' states and the system's browsers. Never reads a browser: reading happens only on 读取.
    private func refresh() async {
        guard let model else { return }
        local.value.defaultInfo = DefaultBrowser.current()
        local.value.installed = DefaultBrowser.installed()
        await model.refresh()
    }

    // MARK: 从浏览器登录

    @ViewBuilder private func browserSection(_ display: AccountsPaneDisplay) -> some View {
        Toggle(isOn: Binding(get: { display.isEnabled }, set: { turnBrowserSignIn($0) })) {
            Text(BrowserAccountsNoticeText.title)
            Text(BrowserAccountsNoticeText.caption).settingsCaption()
        }
        .disabled(display.isReading)
        .id(Self.sectionID)
        if display.isEnabled {
            SettingsPickerRow(title: FL("浏览器"), selection: Binding(get: { display.browserSelection }, set: { chooseBrowser($0) }),
                              items: display.pickerItems)
                .disabled(display.isReading)
            if display.effectiveBrowser == nil {
                SettingsNote(text: FL("系统默认浏览器 Flayer 无法读取，请选择一个浏览器。"))
            }
            LabeledContent {
                HStack(spacing: FlayerSpace.md) {
                    if display.isReading { AccountsReadSpinner(isStatic: snapshot != nil) }
                    // Prominent only before the first read; never the default button, so Return does not start a read.
                    SettingsButton(BrowserAccountsNoticeText.readTitle, prominent: display.phase == .neverRead) { read() }
                        .disabled(!display.canRead)
                        .fixedSize()
                        .accessibilityHint(display.effectiveBrowser.map {
                            FlayerAppNameSpacing.format(FL("读取 \(verbatim: $0.displayName) 中的登录状态"), appName: $0.displayName)
                        } ?? "")
                        .accessibilityValue(display.isReading ? FL("正在读取") : "")
                }
            } label: {
                Text(FL("读取登录状态"))
                Text(display.readCaption).settingsCaption().fixedSize(horizontal: false, vertical: true)
            }
            ForEach(display.resultRows) { resultRow($0) }
        }
    }

    private func resultRow(_ row: AccountsPaneDisplay.ResultRow) -> some View {
        let glyph = Image(systemName: row.tone == .success ? "checkmark.circle.fill" : "exclamationmark.circle.fill")
            .foregroundStyle(row.tone == .success ? FlayerPalette.success : FlayerPalette.warning)
            .accessibilityHidden(true)
        let texts = VStack(alignment: .leading, spacing: FlayerSpace.xxs) {
            Text(row.main).flayerFont(.callout).foregroundStyle(FlayerPalette.textPrimary)
                .fixedSize(horizontal: false, vertical: true)
            if let detail = row.detail {
                Text(detail).settingsCaption().fixedSize(horizontal: false, vertical: true)
            }
        }
        return Group {
            if row.opensFullDiskAccess {
                // The button trails the text while the main line and the button fit on one line; otherwise it sits under the detail.
                ViewThatFits(in: .horizontal) {
                    HStack(alignment: .firstTextBaseline, spacing: FlayerSpace.sm) {
                        HStack(alignment: .firstTextBaseline, spacing: FlayerSpace.sm) {
                            glyph
                            VStack(alignment: .leading, spacing: FlayerSpace.xxs) {
                                Text(row.main).flayerFont(.callout).foregroundStyle(FlayerPalette.textPrimary)
                                    .lineLimit(1).fixedSize(horizontal: true, vertical: false)
                                if let detail = row.detail {
                                    // No ideal width of its own: only the main line and the button decide whether this variant fits.
                                    Text(detail).settingsCaption().fixedSize(horizontal: false, vertical: true)
                                        .frame(minWidth: 0, idealWidth: 0, maxWidth: .infinity, alignment: .leading)
                                }
                            }
                        }
                        .accessibilityElement(children: .combine)
                        Spacer(minLength: 0)
                        fullDiskAccessButton
                    }
                    HStack(alignment: .firstTextBaseline, spacing: FlayerSpace.sm) {
                        glyph
                        VStack(alignment: .leading, spacing: FlayerSpace.sm) {
                            texts.accessibilityElement(children: .combine)
                            fullDiskAccessButton
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
            } else {
                HStack(alignment: .firstTextBaseline, spacing: FlayerSpace.sm) {
                    HStack(alignment: .firstTextBaseline, spacing: FlayerSpace.sm) { glyph; texts }
                        .accessibilityElement(children: .combine)
                    Spacer(minLength: 0)
                }
            }
        }
    }

    private var fullDiskAccessButton: some View {
        SettingsButton(FL("打开系统设置…")) { openFullDiskAccessSettings() }.fixedSize()
    }

    /// The former pane-side sync of the YouTube check. The pane no longer calls it (`BrowserAccountsPaneModel` syncs the check itself);
    /// it stays only because a test pins its rule, and its removal together with that test is left to the owner (CLAUDE.md 3.5).
    static func sync(_ youTube: YouTubeBrowserAccountModel, setting: GoogleBrowserLoginSetting, defaultInfo: DefaultBrowser.Info, defaultRead: Bool) {
        let usesDefault = setting.enabled && setting.isConfirmed && setting.chosen == nil
        if usesDefault && !defaultRead { return }
        youTube.update(setting: setting, defaultBrowser: usesDefault ? defaultInfo.browser : nil)
    }

    static func defaultChoiceTitle(_ info: DefaultBrowser.Info) -> String {
        if let browser = info.browser { return FL("系统默认浏览器（\(browser.displayName)）") }
        if let name = info.appName { return FL("系统默认浏览器（\(name)，无法读取）") }
        return FL("系统默认浏览器")
    }

    // MARK: Platform rows

    static func statusText(_ row: AccountsPaneDisplay.Row) -> String {
        if row.awaitsRead { return FL("在浏览器中登录后按“读取”") }
        switch row.state {
        case .signedOut: return FL("未登录")
        case .signedIn: return FL("已登录")
        case .hasLoginInfo: return FL("有登录信息")
        case .browserSignedIn: return FL("已通过浏览器登录")
        case .needsSignIn: return FL("需要重新登录")
        }
    }

    static func statusStyle(_ row: AccountsPaneDisplay.Row) -> AnyShapeStyle {
        if row.awaitsRead { return AnyShapeStyle(FlayerPalette.textSecondary) }
        switch row.state {
        case .signedIn, .browserSignedIn: return AnyShapeStyle(FlayerPalette.success)
        case .needsSignIn: return AnyShapeStyle(FlayerPalette.warning)
        case .signedOut, .hasLoginInfo: return AnyShapeStyle(FlayerPalette.textSecondary)
        }
    }

    /// The one action of a row: 登录 while signed out or lapsed, otherwise 退出登录.
    static func action(for state: AccountsPaneDisplay.RowState) -> AccountRowAction {
        state == .signedOut || state == .needsSignIn ? .signIn : .signOut
    }

    private func accountRow(_ row: AccountsPaneDisplay.Row, display: AccountsPaneDisplay) -> some View {
        let status = Self.statusText(row)
        let signsIn = Self.action(for: row.state) == .signIn
        // The same anatomy for every platform, YouTube included: status text, then exactly one capsule. The capsules share one
        // minimum width, so both their edges line up from row to row; the status text takes what is left (two lines at most).
        return LabeledContent {
            HStack(spacing: FlayerSpace.md) {
                Text(status).foregroundStyle(Self.statusStyle(row)).lineLimit(2).multilineTextAlignment(.trailing)
                    .fixedSize(horizontal: false, vertical: true).flayerFullText(status)
                    .modifier(AccountsStatusHelp(text: row.help))
                SettingsButton(signsIn ? FL("登录") : FL("退出登录"), minWidth: FlayerMetrics.accountRowButtonMinWidth(textScale: textScale)) {
                    if signsIn { openLogin(row.id) } else { confirmSignOut(row, display: display) }
                }
                .fixedSize()
                .accessibilityHint(signsIn ? FL("登录\(row.name)") : FL("退出\(row.name)"))
            }
        } label: {
            HStack(spacing: FlayerSpace.sm) {
                FlayerBrandDot(hex: row.brandHex)
                Text(row.name)
            }
        }
    }

    private func openLogin(_ id: String) {
        guard fixture == nil, let platform = LoginPlatforms.platform(id) else { return }
        guard platform.usesGoogleSignIn else {
            FlayerLoginWindowController.show(platform: platform, session: session)
            return
        }
        // YouTube signs in in the browser: the browser sign-in has to be on (consent first), then the browser opens Google's page.
        turnBrowserSignIn(true) { openYouTubeSignIn() }
    }

    private func openYouTubeSignIn() {
        guard let model else { return }
        switch model.signInTarget(for: FlayerAccountsFlow.googlePlatformID) {
        case .browser(let browser, _):
            guard let app = DefaultBrowser.applicationURL(for: browser) else {
                local.value.youTubeBrowserMissing = browser.displayName
                return
            }
            local.value.youTubeBrowserMissing = nil
            local.value.awaitsYouTubeRead = true
            NSWorkspace.shared.open([Self.youTubeSignInURL], withApplicationAt: app, configuration: NSWorkspace.OpenConfiguration()) { _, _ in }
        case .chooseBrowser:
            focus = .browserSignIn
        case .flayer, nil:
            break
        }
    }

    private func confirmSignOut(_ row: AccountsPaneDisplay.Row, display: AccountsPaneDisplay) {
        guard let model else { return }
        let alert = NSAlert()
        if row.id == FlayerAccountsFlow.googlePlatformID {
            // Flayer holds no Google sign-in: "signing out" of YouTube stops the per-resolve browser read.
            let browser = display.effectiveBrowser?.displayName ?? FL("浏览器")
            alert.messageText = FL("停止为 YouTube 使用浏览器登录？")
            let raw = FL("Flayer 没有保存 Google 的登录，无法替你退出 Google 账号。停止后，播放 YouTube 时不再读取浏览器。要退出 Google，请在 \(verbatim: browser) 中退出。")
            alert.informativeText = FlayerAppNameSpacing.format(raw, appName: browser)
            alert.addButton(withTitle: FL("停止使用"))
        } else {
            let reimports = display.isEnabled && BrowserCookieImport.supportedPlatforms.contains { $0.id == row.id }
            alert.messageText = FL("退出\(row.name)的登录？")
            alert.informativeText = FL("只清除 Flayer 中\(row.name)的登录数据，不影响其他平台，也不影响浏览器。")
                + (reimports ? FL("之后再按“读取”，会重新从浏览器登录。") : "")
            alert.addButton(withTitle: FL("退出登录"))
            alert.buttons.first?.hasDestructiveAction = true
        }
        alert.addButton(withTitle: FL("取消"))
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        Task { await model.signOut(platformID: row.id); FlayerAccountsFlow.notifyChanged() }
    }

    private func confirmSignOutAll() {
        guard let model else { return }
        let alert = NSAlert()
        alert.messageText = FL("退出所有平台的登录？")
        alert.informativeText = FL("清除 Flayer 中所有平台的登录数据，并停止为 YouTube 读取浏览器。不影响浏览器本身。")
        alert.addButton(withTitle: FL("全部退出"))
        alert.addButton(withTitle: FL("取消"))
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        Task {
            // Each platform through the model, YouTube included (that stops its browser read).
            for platform in LoginPlatforms.all { await model.signOut(platformID: platform.id) }
            FlayerAccountsFlow.notifyChanged()
        }
    }

    // MARK: Actions of the browser sign-in

    /// On asks for consent unless the current notice was already confirmed; off takes effect at once and keeps imported logins.
    /// `then` runs once the switch is on.
    private func turnBrowserSignIn(_ on: Bool, then next: (() -> Void)? = nil) {
        guard let model else { return }
        guard on else { model.requestEnabled(false); return }
        if model.isEnabled { next?(); return }
        model.requestEnabled(true)
        let consented = FlayerPreferencesStore.shared.value.googleBrowserNoticeVersion >= GoogleBrowserLoginSetting.currentNoticeVersion
        if consented, model.confirmConsent(browser: model.chosenBrowser) { next?(); return }
        let state = local.value
        AccountsNoticePresenter.present(over: NSApp.keyWindow, defaultInfo: state.defaultInfo,
                                        installed: state.installed.isEmpty ? YtDlpBrowser.allCases : state.installed,
                                        initialChoice: model.chosenBrowser?.rawValue ?? "",
                                        onCancel: { model.cancelConsent() }) { choice in
            if model.confirmConsent(browser: YtDlpBrowser(rawValue: choice)) { next?() }
        }
    }

    private func chooseBrowser(_ raw: String) {
        local.value.failedAt = nil
        model?.chooseBrowser(YtDlpBrowser(rawValue: raw))
    }

    /// The one read: only on 读取, never on enabling, launch or appearance.
    private func read() {
        guard let model else { return }
        local.value.failedAt = nil
        Task {
            await model.read()
            if case .failed(.importFailed) = model.sectionState { local.value.failedAt = Date() }
            local.value.awaitsYouTubeRead = false
            local.value.youTubeBrowserMissing = nil
            if model.rows.contains(where: { $0.id == FlayerAccountsFlow.googlePlatformID && $0.state == .verifiedInBrowser }) {
                FlayerAccountsFlow.continueAfterGoogleLogin()
            }
            if let text = display.announcement { AccessibilityNotification.Announcement(text).post() }
        }
    }

    private func openFullDiskAccessSettings() {
        guard let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_AllFiles") else { return }
        NSWorkspace.shared.open(url)
    }
}

/// The tooltip of a status text, when it has one.
private struct AccountsStatusHelp: ViewModifier {
    let text: String?

    @ViewBuilder func body(content: Content) -> some View {
        if let text { content.help(text) } else { content }
    }
}

// MARK: - The consent sheet

/// What turning the browser sign-in on does: what is read, what is kept, what is never kept, what macOS asks, the risks and how
/// to undo it. Confirming is the only way to turn it on.
struct AccountsBrowserNoticeView: View {
    @Environment(\.flayerTextScale) private var textScale
    let defaultInfo: DefaultBrowser.Info
    let installed: [YtDlpBrowser]
    @StateObject private var choice: FlayerLocal<String>
    let cancel: () -> Void
    let confirm: (String) -> Void
    /// False only when the sheet's height is measured: the text is then laid out in full instead of inside the scroll view.
    private let scrolls: Bool

    init(defaultInfo: DefaultBrowser.Info, installed: [YtDlpBrowser], initialChoice: String = "", scrolls: Bool = true,
         cancel: @escaping () -> Void = {}, confirm: @escaping (String) -> Void = { _ in }) {
        self.scrolls = scrolls
        self.defaultInfo = defaultInfo; self.installed = installed
        _choice = StateObject(wrappedValue: FlayerLocal(initialChoice))
        self.cancel = cancel; self.confirm = confirm
    }

    /// A default browser the helper cannot read needs a choice before the option can be confirmed.
    private var needsChoice: Bool { defaultInfo.browser == nil && YtDlpBrowser(rawValue: choice.value) == nil }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text(BrowserAccountsNoticeText.title).flayerFont(.sectionTitle).foregroundStyle(FlayerPalette.textPrimary)
                .accessibilityAddTraits(.isHeader)
                .padding(.horizontal, FlayerSpace.xl).padding(.top, FlayerSpace.xl).padding(.bottom, FlayerSpace.md)
            if scrolls {
                FlayerScrollView { blocks }
            } else {
                blocks
            }
            if defaultInfo.browser == nil {
                // The one block the user has to act on stays outside the scrolling part, right above the buttons. A hairline and a
                // gap mark where the scrolling part ends, so that a block it cuts off never reads as lying under the picker (P13).
                Rectangle().fill(FlayerPalette.hairline).frame(height: FlayerMetrics.outlineWidth).padding(.bottom, FlayerSpace.md)
                browserPicker
                    .padding(.horizontal, FlayerSpace.xl).padding(.bottom, FlayerSpace.md)
            }
            Rectangle().fill(FlayerPalette.hairline).frame(height: FlayerMetrics.outlineWidth)
            HStack(spacing: FlayerSpace.sm) {
                Spacer()
                FlayerPillButton(title: BrowserAccountsNoticeText.cancelTitle, style: .secondary, isCancel: true, action: cancel)
                FlayerPillButton(title: BrowserAccountsNoticeText.confirmTitle, style: .prominent, isEnabled: !needsChoice, isDefault: true) {
                    confirm(choice.value)
                }
            }
            .padding(FlayerSpace.lg)
        }
        // Measuring (`scrolls` false) must not offer the view unlimited height to fill: it would report the largest sheet.
        .frame(maxWidth: .infinity, maxHeight: scrolls ? .infinity : nil, alignment: .topLeading)
        .background(FlayerPalette.Surface.background)
        .flayerFamilyRoot(.surface)
    }

    private var blocks: some View {
        VStack(alignment: .leading, spacing: FlayerSpace.md) {
            Text(BrowserAccountsNoticeText.intro).flayerFont(.surfaceBody).foregroundStyle(FlayerPalette.textSecondary)
                .fixedSize(horizontal: false, vertical: true)
            VStack(alignment: .leading, spacing: FlayerSpace.sm) {
                ForEach(Array(BrowserAccountsNoticeText.points.enumerated()), id: \.offset) { index, point in
                    if index > 0 { Rectangle().fill(FlayerPalette.hairline).frame(height: FlayerMetrics.outlineWidth) }
                    HStack(alignment: .firstTextBaseline, spacing: FlayerSpace.sm) {
                        // One width for every symbol, so the five texts share a left edge (the symbols differ in intrinsic width).
                        Image(systemName: point.symbol).foregroundStyle(FlayerPalette.accent).accessibilityHidden(true)
                            .frame(width: FlayerMetrics.noticeGlyphWidth(textScale: textScale), alignment: .center)
                        (Text(point.lead).bold() + Text(point.text))
                            .foregroundStyle(FlayerPalette.textPrimary).fixedSize(horizontal: false, vertical: true)
                    }
                    .flayerFont(.surfaceBody)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .accessibilityElement(children: .combine)
                }
            }
            .modifier(AccountsNoticePlate())
        }
        .padding(.horizontal, FlayerSpace.xl).padding(.top, FlayerSpace.xs).padding(.bottom, FlayerSpace.md)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var browserPicker: some View {
        VStack(alignment: .leading, spacing: FlayerSpace.sm) {
            Text(FL("选择浏览器")).flayerFont(.groupLabel).foregroundStyle(FlayerPalette.textSecondary)
                .accessibilityAddTraits(.isHeader)
            Text(FL("系统默认浏览器 Flayer 无法读取，请选择要使用的浏览器。")).flayerFont(.surfaceBody).foregroundStyle(FlayerPalette.textPrimary)
                .fixedSize(horizontal: false, vertical: true)
            Picker(FL("浏览器"), selection: $choice.value) {
                Text(FL("请选择")).tag("")
                ForEach(installed, id: \.self) { browser in Text(browser.displayName).tag(browser.rawValue) }
            }
            .labelsHidden().pickerStyle(.menu).fixedSize()
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .modifier(AccountsNoticePlate())
    }

    /// The height the sheet takes: its content in full, never above the largest the sheet may be.
    static func preferredHeight(defaultInfo: DefaultBrowser.Info, installed: [YtDlpBrowser]) -> CGFloat {
        let probe = NSHostingController(rootView: AccountsBrowserNoticeView(defaultInfo: defaultInfo, installed: installed, scrolls: false)
            .flayerTextScaleRoot().flayerHostedRoot())
        let fitted = probe.sizeThatFits(in: CGSize(width: FlayerMetrics.accountsNoticeWidth, height: .greatestFiniteMagnitude)).height
        return clampedHeight(fitted, screenHeight: NSScreen.main?.visibleFrame.height)
    }

    /// The sheet grows with its content (P13): longer languages need more room for the points and the browser choice, so the
    /// cap is the largest the screen allows (never above `accountsNoticeMaxHeight`, with a margin for the title bar and the dock).
    static func clampedHeight(_ fitted: CGFloat, screenHeight: CGFloat?) -> CGFloat {
        let screenLimit = screenHeight.map { $0 - FlayerMetrics.accountsNoticeScreenMargin } ?? FlayerMetrics.accountsNoticeMaxHeight
        let maximum = max(FlayerMetrics.accountsNoticeMinHeight, min(FlayerMetrics.accountsNoticeMaxHeight, screenLimit))
        return min(max(fitted.rounded(.up), FlayerMetrics.accountsNoticeMinHeight), maximum)
    }
}

/// The plate of a notice block: the primary label colour at 5 %, radius 12, the notice's padding.
/// The activity indicator of a running read. Snapshots draw a fixed arc instead of the animated ring, so two renders of one build
/// are byte-identical.
private struct AccountsReadSpinner: View {
    let isStatic: Bool

    var body: some View {
        if isStatic {
            Circle().trim(from: 0, to: 0.75)
                .stroke(FlayerPalette.textSecondary, style: StrokeStyle(lineWidth: 1.5, lineCap: .round))
                .rotationEffect(.degrees(-90))
                .frame(width: 12, height: 12).padding(2)
                .accessibilityHidden(true)
        } else {
            ProgressView().controlSize(.small).accessibilityHidden(true)
        }
    }
}

private struct AccountsNoticePlate: ViewModifier {
    func body(content: Content) -> some View {
        content
            .padding(.vertical, FlayerSpace.md)
            .padding(.horizontal, FlayerSpace.lg)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(RoundedRectangle(cornerRadius: FlayerRadius.notice, style: .continuous).fill(FlayerPalette.quietFill))
    }
}

/// Shows the notice as a sheet on the settings window (or a window of its own when there is none).
@MainActor
enum AccountsNoticePresenter {
    static func present(over parent: NSWindow?, defaultInfo: DefaultBrowser.Info, installed: [YtDlpBrowser], initialChoice: String,
                        onCancel: @escaping () -> Void = {}, onConfirm: @escaping (String) -> Void) {
        let height = AccountsBrowserNoticeView.preferredHeight(defaultInfo: defaultInfo, installed: installed)
        let sheet = NSWindow(contentRect: NSRect(x: 0, y: 0, width: FlayerMetrics.accountsNoticeWidth, height: height),
                             styleMask: [.titled], backing: .buffered, defer: false)
        sheet.isReleasedWhenClosed = false
        sheet.title = BrowserAccountsNoticeText.title
        func close() { if let parent, parent.sheets.contains(sheet) { parent.endSheet(sheet) } else { sheet.close() } }
        sheet.contentView = NSHostingView(rootView: AccountsBrowserNoticeView(defaultInfo: defaultInfo, installed: installed, initialChoice: initialChoice,
                                                                               cancel: { close(); onCancel() },
                                                                               confirm: { choice in close(); onConfirm(choice) })
            .flayerTextScaleRoot().flayerHostedRoot())
        if let parent { parent.beginSheet(sheet) } else { sheet.center(); sheet.makeKeyAndOrderFront(nil) }
    }
}
