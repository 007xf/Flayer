import AppKit
import SwiftUI

// 设置 › 账号: platform logins kept inside Flayer, and the one option that borrows a Google sign-in from the user's own browser.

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
    /// A pending action older than this is forgotten: "我已登录，继续" must not replay a long-abandoned request.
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

    /// 我已登录，继续 in the Google option: runs the pending retry only when it waits for the YouTube login.
    @discardableResult static func continueAfterGoogleLogin() -> Bool { runPending(forPlatform: googlePlatformID) }

    static func notifyChanged() { NotificationCenter.default.post(name: changed, object: nil) }
}

/// Snapshots only.
struct AccountsPaneFixture {
    let model: FlayerAccountsModel
    let defaultBrowser: DefaultBrowser.Info
    let installed: [YtDlpBrowser]
}

/// The capsules an account row offers for a state: one action per state, both only when the stored sign-in may have lapsed
/// (login information is present but no sign-in is recognised). A capsule that cannot act is never in the list.
enum AccountRowAction: Hashable {
    case signIn, signOut

    static func actions(for state: AccountSignIn) -> [AccountRowAction] {
        switch state {
        case .signedOut: return [.signIn]
        case .signedIn: return [.signOut]
        case .hasLoginInfo: return [.signIn, .signOut]
        }
    }
}

// MARK: - The pane

struct AccountsSettingsPane: View {
    let session: FlayerSession
    @Bindable private var store = FlayerPreferencesStore.shared
    @StateObject private var holder: FlayerLocal<FlayerAccountsModel>
    @StateObject private var browsers: FlayerLocal<BrowserFacts>
    private let readsBrowsersOnAppear: Bool

    struct BrowserFacts {
        var defaultInfo: DefaultBrowser.Info
        var installed: [YtDlpBrowser]
        var notice: String?
    }

    /// `model`, `defaultBrowser` and `installed` stand in for the real stores and the system's registry (snapshots).
    init(session: FlayerSession, model: FlayerAccountsModel? = nil, defaultBrowser: DefaultBrowser.Info? = nil, installed: [YtDlpBrowser]? = nil) {
        self.session = session
        _holder = StateObject(wrappedValue: FlayerLocal(model ?? FlayerAccountsModel(sessions: session.controller.liveBrowserSessions)))
        _browsers = StateObject(wrappedValue: FlayerLocal(BrowserFacts(defaultInfo: defaultBrowser ?? .init(appName: nil, browser: nil),
                                                                       installed: installed ?? [], notice: nil)))
        readsBrowsersOnAppear = defaultBrowser == nil && model == nil
    }

    private var model: FlayerAccountsModel { holder.value }
    private var setting: GoogleBrowserLoginSetting { store.value.googleBrowserLogin }
    private var googleOn: Bool { setting.enabled && setting.isConfirmed }

    var body: some View {
        Form {
            Section(FL("平台登录")) {
                SettingsNote(text: FL("登录信息只保存在 Flayer 内。Flayer 不会读取其他浏览器的数据，只有下面由你主动开启的 Google 选项例外。"))
                ForEach(model.rows) { row in
                    accountRow(row)
                    if row.id == "youtube" { googleRows }
                }
            }
            Section {
                LabeledContent {
                    SettingsButton(FL("全部退出…")) { confirmSignOutAll() }.disabled(!model.hasAnyLogin)
                } label: {
                    Text(FL("全部退出"))
                    Text(FL("清除所有平台在 Flayer 中的登录数据。")).settingsCaption()
                }
            }
        }
        .task { await refresh() }
        .onReceive(NotificationCenter.default.publisher(for: FlayerAccountsFlow.changed)) { _ in Task { await refresh() } }
    }

    private func refresh() async {
        if readsBrowsersOnAppear {
            browsers.value.defaultInfo = DefaultBrowser.current()
            browsers.value.installed = DefaultBrowser.installed()
        }
        await model.refresh()
    }

    // MARK: Rows

    private func stateText(_ state: AccountSignIn) -> String {
        switch state {
        case .signedIn: return FL("已登录")
        case .hasLoginInfo: return FL("有登录信息")
        case .signedOut: return FL("未登录")
        }
    }

    private func accountRow(_ row: FlayerAccountsModel.Row) -> some View {
        let status = stateText(row.state)
        let statusStyle = row.state == .signedIn ? AnyShapeStyle(FlayerPalette.success) : AnyShapeStyle(FlayerPalette.textSecondary)
        // The buttons keep one right edge in every row and never give way. The status text takes what is left of the row: one line
        // when it fits, else two lines (P12) before anything is pushed or cut.
        return LabeledContent {
            HStack(spacing: FlayerSpace.md) {
                Text(status).foregroundStyle(statusStyle).lineLimit(2).multilineTextAlignment(.trailing)
                    .fixedSize(horizontal: false, vertical: true).flayerFullText(status)
                HStack(spacing: FlayerSpace.md) {
                    ForEach(AccountRowAction.actions(for: row.state), id: \.self) { action in
                        switch action {
                        case .signIn: SettingsButton(FL("登录")) { openLogin(row.id) }
                        case .signOut: SettingsButton(FL("退出登录")) { confirmSignOut(row) }
                        }
                    }
                }
                .fixedSize(horizontal: true, vertical: false)
            }
        } label: {
            HStack(spacing: FlayerSpace.sm) {
                FlayerBrandDot(hex: row.brandHex)
                Text(row.name)
            }
        }
    }

    private func openLogin(_ id: String) {
        guard let platform = LoginPlatforms.platform(id) else { return }
        FlayerLoginWindowController.show(platform: platform, session: session)
    }

    private func confirmSignOut(_ row: FlayerAccountsModel.Row) {
        let alert = NSAlert()
        alert.messageText = FL("退出\(row.name)的登录？")
        alert.informativeText = FL("只清除 Flayer 中\(row.name)的登录数据，不影响其他平台，也不影响其他浏览器。")
        alert.addButton(withTitle: FL("退出登录"))
        alert.addButton(withTitle: FL("取消"))
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        Task { await model.signOut(platformID: row.id); FlayerAccountsFlow.notifyChanged() }
    }

    private func confirmSignOutAll() {
        let alert = NSAlert()
        alert.messageText = FL("退出所有平台的登录？")
        alert.informativeText = FL("清除 Flayer 中所有平台的登录数据。不会影响其他浏览器。")
        alert.addButton(withTitle: FL("全部退出"))
        alert.addButton(withTitle: FL("取消"))
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        Task { await model.signOutAll(); FlayerAccountsFlow.notifyChanged() }
    }

    // MARK: The Google option (YouTube row)

    private var effectiveBrowser: YtDlpBrowser? { setting.chosen ?? browsers.value.defaultInfo.browser }

    private var browserChoice: Binding<String> {
        Binding(get: { store.value.googleBrowserName }, set: { store.value.googleBrowserName = $0 })
    }

    @ViewBuilder private var googleRows: some View {
        Toggle(isOn: Binding(get: { googleOn }, set: { turnGoogle($0) })) {
            Text(FL("使用浏览器中的 Google 登录状态"))
            Text(FL("只用于 YouTube 地址，默认关闭。每次解析 YouTube 地址时由解析器读取所选浏览器的 Cookie，Flayer 自己不复制也不保存。")).settingsCaption()
        }
        if googleOn {
            SettingsPickerRow(title: FL("浏览器"), selection: browserChoice,
                              items: [("", Self.defaultChoiceTitle(browsers.value.defaultInfo))] + pickerBrowsers.map { ($0.rawValue, $0.displayName) })
            if effectiveBrowser == nil {
                SettingsNote(text: FL("系统默认浏览器 Flayer 无法读取，请选择一个浏览器。选择之前这个选项不会生效。"))
            }
            LabeledContent {
                HStack(spacing: FlayerSpace.md) {
                    SettingsButton(FL("在浏览器中打开 YouTube 登录")) { openYouTubeInBrowser() }
                    // Only while a request waits for the login: a dimmed capsule is never shown in a row.
                    if FlayerAccountsFlow.hasPending { SettingsButton(FL("我已登录，继续")) { continueAfterBrowserLogin() } }
                }
            } label: {
                Text(FL("先在浏览器里登录 Google，再回来继续。"))
            }
            if let notice = browsers.value.notice { SettingsNote(text: notice) }
        }
    }

    private var pickerBrowsers: [YtDlpBrowser] {
        var list = browsers.value.installed
        if let chosen = setting.chosen, !list.contains(chosen) { list.append(chosen) }
        return list
    }

    static func defaultChoiceTitle(_ info: DefaultBrowser.Info) -> String {
        if let browser = info.browser { return FL("系统默认浏览器（\(browser.displayName)）") }
        if let name = info.appName { return FL("系统默认浏览器（\(name)，无法读取）") }
        return FL("系统默认浏览器")
    }

    private func turnGoogle(_ on: Bool) {
        if !on {
            // Off needs no confirmation and takes effect at once; the confirmed notice stays recorded.
            store.value.googleBrowserLoginEnabled = false
            return
        }
        let info = browsers.value.defaultInfo
        AccountsNoticePresenter.present(over: NSApp.keyWindow, defaultInfo: info, installed: pickerBrowsers.isEmpty ? YtDlpBrowser.allCases : pickerBrowsers,
                                        initialChoice: store.value.googleBrowserName) { choice in
            store.value.googleBrowserName = choice
            store.value.googleBrowserNoticeVersion = GoogleBrowserLoginSetting.currentNoticeVersion
            store.value.googleBrowserLoginEnabled = true
        }
    }

    private func openYouTubeInBrowser() {
        guard let address = URL(string: "https://www.youtube.com"), let app = DefaultBrowser.applicationURL(for: setting.chosen) else {
            browsers.value.notice = FL("没有找到这个浏览器。")
            return
        }
        browsers.value.notice = nil
        NSWorkspace.shared.open([address], withApplicationAt: app, configuration: NSWorkspace.OpenConfiguration()) { _, _ in }
    }

    private func continueAfterBrowserLogin() {
        if !FlayerAccountsFlow.continueAfterGoogleLogin() { browsers.value.notice = FL("没有等待重试的操作。") }
    }
}

// MARK: - The notice that must be confirmed

/// What turning the option on does, what macOS may ask, the risks, how to turn it off. Confirming is the only way to enable it.
struct AccountsGoogleNoticeView: View {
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
            Text(FL("使用浏览器中的 Google 登录状态")).flayerFont(.sectionTitle).foregroundStyle(FlayerPalette.textPrimary)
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
                if scrolls { Rectangle().fill(FlayerPalette.hairline).frame(height: FlayerMetrics.outlineWidth).padding(.bottom, FlayerSpace.md) }
                browserPicker
                    .padding(.horizontal, FlayerSpace.xl).padding(.bottom, FlayerSpace.md)
            }
            Rectangle().fill(FlayerPalette.hairline).frame(height: FlayerMetrics.outlineWidth)
            HStack(spacing: FlayerSpace.sm) {
                Spacer()
                FlayerPillButton(title: FL("取消"), style: .secondary, isCancel: true, action: cancel)
                FlayerPillButton(title: FL("我了解风险，开启"), style: .prominent, isEnabled: !needsChoice) { confirm(choice.value) }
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
            plate(FL("会发生什么"), FL("每次解析 YouTube 地址（youtube.com、youtu.be）时，解析器会读取你所选浏览器的 Cookie 库，并在这一次请求里使用其中的 YouTube 和 Google Cookie。Flayer 自己不会复制或保存这些 Cookie。这个选项只用于 YouTube 地址，其他网站不受影响。"))
            plate(FL("macOS 可能会询问"), FL("Chrome 系浏览器（Chrome、Edge、Brave、Vivaldi、Opera、Chromium）：钥匙串访问提示，请求读取该浏览器的 Cookie 加密密钥。Safari：可能需要在“隐私与安全性”中给 Flayer 完全磁盘访问权限。这些提示由你自己回答，Flayer 不会绕过它们。"))
            plate(FL("风险"), FL("解析器是一个会读取账号 Cookie 的辅助程序；服务方可能把这种访问视为异常访问，并限制或停用账号。建议使用一个备用 Google 账号，而不是主账号。"))
            plate(FL("如何关闭"), FL("回到“设置 › 账号”，关闭同一个开关即可。关闭后 Flayer 不再读取任何浏览器的数据。"))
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
        let probe = NSHostingController(rootView: AccountsGoogleNoticeView(defaultInfo: defaultInfo, installed: installed, scrolls: false)
            .flayerTextScaleRoot().flayerHostedRoot())
        let fitted = probe.sizeThatFits(in: CGSize(width: FlayerMetrics.accountsNoticeWidth, height: .greatestFiniteMagnitude)).height
        return clampedHeight(fitted, screenHeight: NSScreen.main?.visibleFrame.height)
    }

    /// The sheet grows with its content (P13): longer languages need more room for the four blocks and the browser choice, so the
    /// cap is the largest the screen allows (never above `accountsNoticeMaxHeight`, with a margin for the title bar and the dock).
    static func clampedHeight(_ fitted: CGFloat, screenHeight: CGFloat?) -> CGFloat {
        let screenLimit = screenHeight.map { $0 - FlayerMetrics.accountsNoticeScreenMargin } ?? FlayerMetrics.accountsNoticeMaxHeight
        let maximum = max(FlayerMetrics.accountsNoticeMinHeight, min(FlayerMetrics.accountsNoticeMaxHeight, screenLimit))
        return min(max(fitted.rounded(.up), FlayerMetrics.accountsNoticeMinHeight), maximum)
    }

    /// One block of the notice: a group label over the text, on a notice plate.
    private func plate(_ title: String, _ text: String) -> some View {
        VStack(alignment: .leading, spacing: FlayerSpace.xs) {
            Text(title).flayerFont(.groupLabel).foregroundStyle(FlayerPalette.textSecondary).accessibilityAddTraits(.isHeader)
            Text(text).flayerFont(.surfaceBody).foregroundStyle(FlayerPalette.textPrimary).fixedSize(horizontal: false, vertical: true)
        }
        .modifier(AccountsNoticePlate())
    }
}

/// The plate of a notice block: the primary label colour at 5 %, radius 12, the notice's padding.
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
                        onConfirm: @escaping (String) -> Void) {
        let sheet = NSWindow(contentRect: NSRect(x: 0, y: 0, width: FlayerMetrics.accountsNoticeWidth, height: AccountsGoogleNoticeView.preferredHeight(defaultInfo: defaultInfo, installed: installed)), styleMask: [.titled], backing: .buffered, defer: false)
        sheet.isReleasedWhenClosed = false
        sheet.title = FL("使用浏览器中的 Google 登录状态")
        func close() { if let parent, parent.sheets.contains(sheet) { parent.endSheet(sheet) } else { sheet.close() } }
        sheet.contentView = NSHostingView(rootView: AccountsGoogleNoticeView(defaultInfo: defaultInfo, installed: installed, initialChoice: initialChoice,
                                                                              cancel: { close() }, confirm: { choice in close(); onConfirm(choice) })
            .flayerTextScaleRoot().flayerHostedRoot())
        if let parent { parent.beginSheet(sheet) } else { sheet.center(); sheet.makeKeyAndOrderFront(nil) }
    }
}
