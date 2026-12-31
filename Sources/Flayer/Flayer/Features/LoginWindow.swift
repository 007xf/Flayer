import AppKit
import SwiftUI
import WebKit
import Observation

/// Whether the sign-in window closes by itself.
enum LoginCompletion {
    /// Only for a platform whose sign-in has a reliable cookie, and only when that cookie appears while the window is open
    /// (a window opened on an existing sign-in waits for 完成).
    static func shouldClose(platform: LoginPlatform, wasSignedIn: Bool, now: AccountSignIn) -> Bool {
        platform.detectsSignInByCookie && !wasSignedIn && now == .signedIn
    }
}

/// What the sign-in window shows besides the page.
@MainActor
@Observable
final class LoginWindowModel {
    enum Notice: Equatable {
        /// A main-frame address that was not loaded (the host that was refused).
        case blocked(host: String)
        /// accounts.google.com: Google refuses sign-in in embedded windows.
        case googleSignIn
    }

    let platform: LoginPlatform
    /// The page's host and whether its connection is https, for the read-only strip.
    var host = ""
    var isSecure = false
    var notice: Notice?
    /// A page is loading (from the first request until the load ends or fails).
    var isLoading = false
    /// How far the load is, 0...1 (WebKit's estimate).
    var progress = 0.0
    /// Why the page did not open (the system's wording of the error); nil while nothing failed. Only an error sets it: a page that
    /// is merely slow, however long it makes no progress, is not a failure.
    var failure: String?
    /// The host of the address being opened, for the strip until the page has committed and the real host is known.
    var targetHost = ""
    /// Counts the navigations that started: the progress bar is keyed with it, so that a new load starts a fresh bar instead of
    /// the old one running backwards from full to empty.
    private(set) var navigationGeneration = 0
    /// The web view of the real window; nil in snapshots (the web area is then a neutral placeholder) and while the Google panel is
    /// the first content (no page is created then).
    var webView: WKWebView?
    @ObservationIgnored var onFinish: () -> Void = {}
    @ObservationIgnored var onDismissNotice: () -> Void = {}
    @ObservationIgnored var onOpenAccounts: () -> Void = {}
    @ObservationIgnored var onReload: () -> Void = {}

    /// What the address row says.
    enum Address: Equatable {
        /// Nothing has been opened and nothing is loading.
        case none
        /// The first navigation has not committed yet.
        case opening(host: String)
        case page(host: String)
        /// The first page did not open (the host that was tried; empty when unknown).
        case failed(host: String)
        /// Google's address was refused and nothing else is open: the host that was refused.
        case refused(host: String)
    }

    var address: Address {
        if !host.isEmpty { return .page(host: host) }
        if failure != nil { return .failed(host: targetHost) }
        if isLoading { return .opening(host: targetHost) }
        if notice == .googleSignIn, !targetHost.isEmpty { return .refused(host: targetHost) }
        return .none
    }

    /// Whether the bar under the address row is drawn.
    var showsProgress: Bool { isLoading && failure == nil }

    init(platform: LoginPlatform) { self.platform = platform }

    /// The rule for a main-frame navigation; records what the user should be told. Returns whether the page may load.
    func allowsMainFrame(_ url: URL) -> Bool {
        switch LoginNavigation.decide(url, platform: platform) {
        case .allow: notice = nil; targetHost = url.host ?? ""; return true
        case .googleSignIn: notice = .googleSignIn; targetHost = url.host ?? ""; return false
        case .blocked(let host): notice = .blocked(host: host); return false
        }
    }

    /// A main-frame navigation starts (or the first request is made): the bar restarts and an earlier failure is cleared.
    func beginLoading(host: String? = nil) {
        restartBar()
        failure = nil
        if let host, !host.isEmpty { targetHost = host }
    }

    /// A new load: the bar is a new one (no animation from the old value), starting empty.
    private func restartBar() {
        navigationGeneration += 1
        isLoading = true; progress = 0
    }

    /// Within one load the bar only moves forward.
    func updateProgress(_ value: Double) {
        guard isLoading else { return }
        progress = max(progress, min(max(value, 0), 1))
    }

    /// WebKit's `isLoading`, mirrored. A load that ended fills the bar so that it leaves full; one that failed keeps its failure.
    func syncLoading(_ loading: Bool) {
        if loading {
            if failure == nil, !isLoading { restartBar() }
        } else if isLoading {
            isLoading = false; progress = 1
        }
    }

    /// An error that is worth telling the user, or nil: a navigation that was cancelled (by the rule here, or replaced by a newer
    /// one) is not a failure.
    static func failureMessage(for error: Error) -> String? {
        let ns = error as NSError
        if ns.domain == NSURLErrorDomain && ns.code == NSURLErrorCancelled { return nil }
        // WebKit's "frame load interrupted": what a navigation cancelled by the policy decision reports.
        if ns.domain == "WebKitErrorDomain" && ns.code == 102 { return nil }
        // 204: a plug-in (or the system) handled the load; it is not an error of the page.
        if ns.domain == "WebKitErrorDomain" && ns.code == 204 { return nil }
        return ns.localizedDescription
    }

    func loadFailed(_ error: Error) {
        guard let message = Self.failureMessage(for: error) else { return }
        failure = message; isLoading = false
    }

    func contentProcessEnded() {
        failure = FL("网页的进程意外结束了。"); isLoading = false
    }

    /// What VoiceOver reads for the address row.
    var addressAccessibilityLabel: String {
        switch address {
        case .page(let host): return isSecure ? host + ", " + FL("https 加密连接") : host + ", " + FL("未加密连接")
        case .opening(let host): return host.isEmpty ? FL("正在打开…") : FL("正在打开…") + " " + host
        case .failed(let host): return host.isEmpty ? FL("未能打开") : FL("未能打开") + " " + host
        case .refused(let host): return host
        case .none: return FL("尚未打开页面")
        }
    }

    func showAddress(_ url: URL?) {
        guard let url, let value = url.host, !value.isEmpty else { host = ""; isSecure = false; return }
        host = value
        isSecure = url.scheme?.lowercased() == "https"
    }
}

// MARK: - Content

struct LoginWindowView: View {
    @Bindable var model: LoginWindowModel

    var body: some View {
        VStack(spacing: 0) {
            strip
            if case .blocked(let host) = model.notice { blockedLine(host) }
            ZStack {
                // Under Google's panel the page is not part of the view at all: a web view is a native view that would be drawn
                // over the panel. It keeps its page and comes back when the notice is closed.
                if model.notice != .googleSignIn { webArea }
                if model.notice == .googleSignIn {
                    LoginGooglePanel(model: model)
                } else if let reason = model.failure {
                    LoginFailurePanel(reason: reason, action: model.onReload)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .flayerFamilyRoot(.room)
    }

    /// Host and connection of the current page, read-only (there is no address field).
    private var strip: some View {
        HStack(spacing: FlayerSpace.sm) {
            HStack(spacing: FlayerSpace.sm) {
                Image(systemName: model.host.isEmpty ? "globe" : (model.isSecure ? "lock.fill" : "lock.open.fill"))
                    .font(.flayerGlyph(FlayerMetrics.fieldSymbolSize, weight: .semibold))
                    .foregroundStyle(model.host.isEmpty || model.isSecure ? AnyShapeStyle(FlayerPalette.textSecondary) : AnyShapeStyle(FlayerPalette.warning))
                    .accessibilityHidden(true)
                addressText
                if !model.host.isEmpty {
                    Text(model.isSecure ? FL("https 加密连接") : FL("未加密连接"))
                        .flayerFont(.cardCaption).foregroundStyle(model.isSecure ? AnyShapeStyle(FlayerPalette.textSecondary) : AnyShapeStyle(FlayerPalette.warningText))
                        .lineLimit(1)
                }
            }
            // One element for VoiceOver whose value carries the load state (the bar itself stays hidden from it).
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(model.addressAccessibilityLabel)
            .accessibilityValue(model.showsProgress ? model.progress.formatted(.percent.precision(.fractionLength(0))) : "")
            Spacer(minLength: FlayerSpace.sm)
            FlayerPillButton(title: FL("完成"), style: .prominent, size: .compact, action: model.onFinish)
        }
        .padding(.horizontal, FlayerSpace.md)
        .frame(height: FlayerMetrics.loginStripHeight)
        .overlay(alignment: .bottom) { Rectangle().fill(FlayerPalette.hairline).frame(height: FlayerMetrics.outlineWidth) }
        .overlay(alignment: .bottom) { LoginProgressBar(progress: model.progress, isVisible: model.showsProgress).id(model.navigationGeneration) }
    }

    /// The host of the page; while the first page has not committed, 正在打开… and the host being opened.
    @ViewBuilder private var addressText: some View {
        switch model.address {
        case .page(let host):
            Text(host).flayerFont(.cardCaption).foregroundStyle(FlayerPalette.textPrimary).lineLimit(1).truncationMode(.middle)
        case .opening(let host):
            Text(FL("正在打开…")).flayerFont(.cardCaption).foregroundStyle(FlayerPalette.textSecondary).lineLimit(1)
            if !host.isEmpty {
                Text(host).flayerFont(.cardCaption).foregroundStyle(FlayerPalette.textPrimary).lineLimit(1).truncationMode(.middle)
            }
        case .failed(let host):
            Text(FL("未能打开")).flayerFont(.cardCaption).foregroundStyle(FlayerPalette.warningText).lineLimit(1)
            if !host.isEmpty {
                Text(host).flayerFont(.cardCaption).foregroundStyle(FlayerPalette.textPrimary).lineLimit(1).truncationMode(.middle)
            }
        case .refused(let host):
            Text(host).flayerFont(.cardCaption).foregroundStyle(FlayerPalette.textSecondary).lineLimit(1).truncationMode(.middle)
        case .none:
            Text(FL("尚未打开页面")).flayerFont(.cardCaption).foregroundStyle(FlayerPalette.textPrimary).lineLimit(1)
        }
    }

    /// The address that was refused, as a notice plate under the strip.
    private func blockedLine(_ host: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: FlayerSpace.sm) {
            Image(systemName: "exclamationmark.triangle.fill").font(.flayerGlyph(FlayerMetrics.fieldSymbolSize, weight: .semibold))
                .foregroundStyle(FlayerPalette.warning).accessibilityHidden(true)
            Text(FL("没有加载 \(host)：这个窗口只打开\(model.platform.displayName)自己的网站和它的登录合作方，并且必须使用 https。"))
                .flayerFont(.surfaceBody).foregroundStyle(FlayerPalette.textSecondary).fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
        }
        .padding(.vertical, FlayerMetrics.noticePaddingVertical).padding(.horizontal, FlayerMetrics.noticePaddingHorizontal)
        .background(RoundedRectangle(cornerRadius: FlayerRadius.notice, style: .continuous).fill(FlayerPalette.quietFill))
        .padding(.horizontal, FlayerSpace.md).padding(.top, FlayerSpace.md)
        .accessibilityElement(children: .combine)
    }

    @ViewBuilder private var webArea: some View {
        if let web = model.webView {
            LoginWebHost(view: web)
        } else {
            Rectangle().fill(FlayerPalette.quietFill)
                .overlay(Text(FL("网页区域")).flayerFont(.cardCaption).foregroundStyle(FlayerPalette.textTertiary))
        }
    }
}

/// The determinate bar on the bottom edge of the address strip: the accent colour, as wide as the load is far; it leaves when the
/// load ends. Under Reduce Motion it jumps instead of animating.
struct LoginProgressBar: View {
    let progress: Double
    let isVisible: Bool
    @Environment(\.flayerReduceMotion) private var reduceMotion

    var body: some View {
        GeometryReader { proxy in
            Rectangle().fill(FlayerPalette.mark)
                .frame(width: proxy.size.width * min(max(progress, 0), 1), height: FlayerMetrics.loginProgressHeight)
                .frame(maxHeight: .infinity, alignment: .bottom)
        }
        .frame(height: FlayerMetrics.loginProgressHeight)
        .opacity(isVisible ? 1 : 0)
        .animation(FlayerMotion.optional(FlayerMotion.standard, reduceMotion: reduceMotion), value: progress)
        .animation(FlayerMotion.optional(FlayerMotion.quick, reduceMotion: reduceMotion), value: isVisible)
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
}

/// A page that did not open: the reason and a way to try again, centred like the other empty states.
struct LoginFailurePanel: View {
    let reason: String
    let action: () -> Void
    @Environment(\.roomInk) private var ink

    var body: some View {
        ZStack {
            // Opaque: the page that did not open is still behind this.
            Color(nsColor: ink.color)
            VStack(spacing: FlayerSpace.md) {
                Image(systemName: "exclamationmark.triangle")
                    .font(.flayerGlyph(FlayerMetrics.actionIconSymbolSize))
                    .foregroundStyle(FlayerPalette.warning)
                    .accessibilityHidden(true)
                Text(FL("页面没有打开")).flayerFont(.roomWord).foregroundStyle(FlayerPalette.textPrimary)
                    .accessibilityAddTraits(.isHeader)
                Text(reason).flayerFont(.surfaceBody).foregroundStyle(FlayerPalette.textSecondary).fixedSize(horizontal: false, vertical: true)
                FlayerPillButton(title: FL("重新载入"), symbol: "arrow.clockwise", style: .prominent, action: action)
                    .padding(.top, FlayerSpace.xs)
            }
            .multilineTextAlignment(.center)
            .frame(maxWidth: FlayerMetrics.loginPanelMaxWidth)
            .padding(FlayerSpace.xl)
        }
    }
}

/// Google's refusal and the way around it, laid out like a composed empty state: the icon square, the title, the text and the
/// capsules, centred in the web area.
struct LoginGooglePanel: View {
    let model: LoginWindowModel

    private var isYouTube: Bool { model.platform.id == "youtube" }

    /// The two buttons of the stacked form: wrapping capsules that take the column's width, so both are as wide as the primary.
    @ViewBuilder private var stackedButtons: some View {
        FlayerWrappingPillButton(title: FL("打开设置 › 账号"), symbol: "gearshape", style: .prominent, fillsWidth: true, action: model.onOpenAccounts)
        FlayerWrappingPillButton(title: FL("关闭", context: "close"), style: .secondary, fillsWidth: true, action: model.onDismissNotice)
    }

    var body: some View {
        ZStack {
            VStack(spacing: FlayerSpace.md) {
                Image(systemName: "person.crop.circle.badge.exclamationmark")
                    .font(.flayerGlyph(FlayerMetrics.actionIconSymbolSize))
                    .foregroundStyle(FlayerPalette.mark)
                    .accessibilityHidden(true)
                Text(FL("Google 不允许在内嵌窗口中登录")).flayerFont(.roomWord).foregroundStyle(FlayerPalette.textPrimary)
                    .accessibilityAddTraits(.isHeader)
                Text(FL("Google 会拒绝应用内嵌网页里的登录，所以 Flayer 不会在这个窗口里打开 Google 的登录页。"))
                    .flayerFont(.surfaceBody).foregroundStyle(FlayerPalette.textSecondary).fixedSize(horizontal: false, vertical: true)
                if isYouTube {
                    Text(FL("请在“设置 › 账号”中开启“使用浏览器中的登录状态”，在浏览器里登录 YouTube 后按“读取”。"))
                        .flayerFont(.surfaceBody).foregroundStyle(FlayerPalette.textSecondary).fixedSize(horizontal: false, vertical: true)
                    // Side by side when both fit; otherwise one under the other at the wider one's width; a title longer than the panel
                    // takes a second line on its button instead of being cut (P14, G2c).
                    ViewThatFits(in: .horizontal) {
                        HStack(spacing: FlayerSpace.sm) {
                            FlayerPillButton(title: FL("打开设置 › 账号"), symbol: "gearshape", style: .prominent, action: model.onOpenAccounts)
                            FlayerPillButton(title: FL("关闭", context: "close"), style: .secondary, action: model.onDismissNotice)
                        }
                        .fixedSize(horizontal: true, vertical: false)
                        // Stacked: both capsules have the primary's width, the primary first (D7); the wider the primary's title, the wider both.
                        VStack(spacing: FlayerSpace.sm) { stackedButtons }
                            .fixedSize(horizontal: true, vertical: false)
                        VStack(spacing: FlayerSpace.sm) { stackedButtons }
                    }
                    .padding(.top, FlayerSpace.xs)
                } else {
                    Text(FL("请在\(model.platform.displayName)的登录页选择其他登录方式，例如手机号或验证码。"))
                        .flayerFont(.surfaceBody).foregroundStyle(FlayerPalette.textSecondary).fixedSize(horizontal: false, vertical: true)
                    FlayerPillButton(title: FL("好"), style: .prominent, action: model.onDismissNotice)
                        .padding(.top, FlayerSpace.xs)
                }
            }
            .multilineTextAlignment(.center)
            .frame(maxWidth: FlayerMetrics.loginPanelMaxWidth)
            .padding(FlayerSpace.xl)
        }
        // The web view is not in the tree here: the whole area is the panel's.
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

private struct LoginWebHost: NSViewRepresentable {
    let view: WKWebView
    func makeNSView(context: Context) -> WKWebView { view }
    func updateNSView(_ nsView: WKWebView, context: Context) {}
}

// MARK: - Window

/// A small window with a web view on one platform's own data store, for logging in. It follows only the platform's own
/// domains and its sign-in partners, refuses downloads, file pickers and camera, microphone and location requests, and never
/// asks for or handles credentials: the user types them into the platform's page.
@MainActor
final class FlayerLoginWindowController: NSWindowController, NSWindowDelegate, WKNavigationDelegate, WKUIDelegate, WKHTTPCookieStoreObserver {
    private static var open: [String: FlayerLoginWindowController] = [:]

    private let platform: LoginPlatform
    private let session: FlayerSession
    private let sessions: LiveBrowserSessionStore
    private let model: LoginWindowModel
    private var webView: WKWebView?
    private var observations: [NSKeyValueObservation] = []
    /// The last main-frame address that passed the rule: what 重新载入 opens when the page never committed.
    private var lastRequestedURL: URL?
    /// The last failure came from a navigation that never committed (a link clicked on an open page, then the network dropped): the
    /// page on screen is then not the one that failed, so 重新载入 retries `lastRequestedURL`.
    private var lastFailureWasProvisional = false
    private var wasSignedIn = false
    private var finished = false

    /// Opens the window for a platform (an open one is brought forward). `retry` becomes the pending action, which runs once
    /// when the login completes (cookie appeared or 完成), here or after the next 读取 in 设置 › 账号 that signs YouTube in.
    static func show(platform: LoginPlatform, session: FlayerSession, retry: LoginRetryOnce? = nil) {
        if let retry { FlayerAccountsFlow.arm(retry, platformID: platform.id) }
        if let existing = open[platform.id] {
            existing.window?.makeKeyAndOrderFront(nil)
            return
        }
        let controller = FlayerLoginWindowController(platform: platform, session: session)
        open[platform.id] = controller
        controller.showWindow(nil)
        controller.window?.makeKeyAndOrderFront(nil)
        controller.start()
    }

    private init(platform: LoginPlatform, session: FlayerSession) {
        self.platform = platform; self.session = session
        sessions = session.controller.liveBrowserSessions
        model = LoginWindowModel(platform: platform)
        // The ground runs under the title bar, so the content rect takes the bar's height on top of the page's.
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 480, height: 680 + FlayerUtilityWindows.titleBarHeight),
                              styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView], backing: .buffered, defer: false)
        window.title = FL("登录\(platform.displayName)")
        window.minSize = NSSize(width: 400, height: 520)
        window.isReleasedWhenClosed = false
        window.center()
        super.init(window: window)
        window.delegate = self
        model.onFinish = { [weak self] in self?.finish(completed: true) }
        // With no page behind the panel (Google's address was the first one) there is nothing to go back to: closing it closes the window.
        model.onDismissNotice = { [weak self] in
            guard let self else { return }
            if self.webView == nil { self.finish(completed: false) } else { self.model.notice = nil }
        }
        model.onReload = { [weak self] in self?.reload() }
        model.onOpenAccounts = { [weak self] in
            guard let self else { return }
            let session = self.session
            self.finish(completed: false)
            Self.requestAccountsSettings(session: session)
        }
        let stage = session.ui.stage
        RoomToolWindow<LoginWindowView>.configure(window, stage: stage)
        window.contentView = NSHostingView(rootView: RoomToolWindow(stage: stage) { [model] in LoginWindowView(model: model) }
            .flayerTextScaleRoot().flayerHostedRoot())
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    /// Where the Google panel's primary button leads: 设置 › 账号, scrolled to its 从浏览器登录 section.
    /// `settingsOpener` is the seam tests replace.
    static var settingsOpener: @MainActor (FlayerSettingsPage, FlayerSettingsFocus?, FlayerSession) -> Void = { page, focus, session in
        FlayerSettingsWindowController.show(page: page, focus: focus, session: session)
    }

    static func requestAccountsSettings(session: FlayerSession) {
        settingsOpener(.accounts, .browserSignIn, session)
    }

    /// Tests only: a sign-in window that is not shown and loads nothing, with its page view.
    static func makeUnstarted(platform: LoginPlatform, session: FlayerSession) -> (FlayerLoginWindowController, WKWebView) {
        let controller = FlayerLoginWindowController(platform: platform, session: session)
        return (controller, controller.makeWebView(dataStore: .nonPersistent()))
    }

    private func start() {
        let dataStore = sessions.dataStore(for: platform.id)
        dataStore.httpCookieStore.add(self)
        // A Google address is never loaded here: no web view is created then, so that the panel is what the window shows.
        let firstAllowed = LoginNavigation.decide(platform.loginURL, platform: platform) == .allow
        if firstAllowed {
            _ = makeWebView(dataStore: dataStore)
            model.beginLoading(host: platform.loginURL.host)
        } else {
            // The panel is there on the first frame, not after the sign-in state has been read.
            _ = model.allowsMainFrame(platform.loginURL)
        }
        Task { @MainActor in
            wasSignedIn = await sessions.signInState(for: platform) == .signedIn
            // The first page goes through the same rule as every other (a Google address shows the panel instead of loading).
            guard model.allowsMainFrame(platform.loginURL), let view = webView else { model.isLoading = false; return }
            lastRequestedURL = platform.loginURL
            view.load(URLRequest(url: platform.loginURL))
        }
    }

    private func makeWebView(dataStore: WKWebsiteDataStore) -> WKWebView {
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = dataStore
        configuration.mediaTypesRequiringUserActionForPlayback = .all
        configuration.preferences.javaScriptCanOpenWindowsAutomatically = false
        configuration.userContentController.addUserScript(WKUserScript(source: Self.permissionStub, injectionTime: .atDocumentStart, forMainFrameOnly: false))
        let view = WKWebView(frame: .zero, configuration: configuration)
        view.navigationDelegate = self
        view.uiDelegate = self
        webView = view
        model.webView = view
        observations = [
            view.followSystemAppearance(),
            view.observe(\.url, options: [.new]) { [weak self] view, _ in
                // WebKit reports on the main thread: updating here (not in a later task) keeps the events in step with the delegate calls.
                MainActor.assumeIsolated { self?.model.showAddress(view.url) }
            },
            view.observe(\.estimatedProgress, options: [.new]) { [weak self] view, _ in
                MainActor.assumeIsolated { self?.model.updateProgress(view.estimatedProgress) }
            },
            view.observe(\.isLoading, options: [.new]) { [weak self] view, _ in
                MainActor.assumeIsolated { self?.model.syncLoading(view.isLoading) }
            },
        ]
        return view
    }

    /// What 重新载入 does. A navigation that failed before it committed (a link clicked on an open page, then the network dropped)
    /// leaves the old page on screen: the address that failed is loaded again, not that page. Otherwise the page on screen is reloaded.
    static func reloadPlan(failedBeforeCommit: Bool, currentURL: URL?, lastRequested: URL?, fallback: URL) -> (url: URL, loadsAddress: Bool) {
        if failedBeforeCommit || currentURL == nil { return (lastRequested ?? currentURL ?? fallback, true) }
        return (currentURL ?? lastRequested ?? fallback, false)
    }

    /// 重新载入: the page that was open, or the one that failed, under the same rule as any other.
    private func reload() {
        guard let view = webView else { return }
        let plan = Self.reloadPlan(failedBeforeCommit: lastFailureWasProvisional, currentURL: view.url,
                                   lastRequested: lastRequestedURL, fallback: platform.loginURL)
        guard model.allowsMainFrame(plan.url) else { return }
        model.beginLoading(host: plan.url.host)
        lastRequestedURL = plan.url
        lastFailureWasProvisional = false
        if plan.loadsAddress { view.load(URLRequest(url: plan.url)) } else { view.reload() }
    }

    /// Location, camera, microphone and screen requests from a page are answered "denied" before any prompt can exist.
    static let permissionStub = """
    (function () {
      function denied() { return { code: 1, message: 'denied' }; }
      try {
        if (navigator.geolocation) {
          navigator.geolocation.getCurrentPosition = function (ok, fail) { if (fail) setTimeout(function () { fail(denied()); }, 0); };
          navigator.geolocation.watchPosition = function (ok, fail) { if (fail) setTimeout(function () { fail(denied()); }, 0); return 0; };
        }
      } catch (e) {}
      try {
        if (navigator.mediaDevices) {
          var refuse = function () { return Promise.reject(new DOMException('denied', 'NotAllowedError')); };
          navigator.mediaDevices.getUserMedia = refuse;
          navigator.mediaDevices.getDisplayMedia = refuse;
        }
      } catch (e) {}
    })();
    """

    // MARK: Finishing

    /// `completed` is true for the session cookie appearing and for 完成; closing the window any other way does not retry.
    private func finish(completed: Bool) {
        guard !finished else { return }
        finished = true
        sessions.dataStore(for: platform.id).httpCookieStore.remove(self)
        observations = []
        webView?.navigationDelegate = nil
        webView?.uiDelegate = nil
        webView?.stopLoading()
        let sessions = sessions, platformID = platform.id
        Self.open[platformID] = nil
        window?.delegate = nil
        window?.close()
        Task { @MainActor in
            await sessions.synchronizeCookies(platformID: platformID)
            FlayerAccountsFlow.notifyChanged()
            if completed { FlayerAccountsFlow.runPending(forPlatform: platformID) }
        }
    }

    func windowWillClose(_ notification: Notification) { finish(completed: false) }

    nonisolated func cookiesDidChange(in cookieStore: WKHTTPCookieStore) {
        Task { @MainActor [weak self] in
            guard let self, !self.finished else { return }
            let now = await self.sessions.signInState(for: self.platform)
            if LoginCompletion.shouldClose(platform: self.platform, wasSignedIn: self.wasSignedIn, now: now) { self.finish(completed: true) }
        }
    }

    // MARK: Navigation

    func webView(_ webView: WKWebView, decidePolicyFor navigationAction: WKNavigationAction) async -> WKNavigationActionPolicy {
        // Downloads are refused, and so is anything outside the platform's domains in the main frame. Frames inside
        // a page (captcha, widgets) are not limited.
        if navigationAction.shouldPerformDownload { return .cancel }
        guard let url = navigationAction.request.url else { return .cancel }
        let isMain = navigationAction.targetFrame?.isMainFrame ?? true
        guard isMain else { return .allow }
        guard model.allowsMainFrame(url) else { return .cancel }
        lastRequestedURL = url
        return .allow
    }

    func webView(_ webView: WKWebView, decidePolicyFor navigationResponse: WKNavigationResponse) async -> WKNavigationResponsePolicy {
        guard navigationResponse.canShowMIMEType else { return .cancel }
        if let http = navigationResponse.response as? HTTPURLResponse,
           http.value(forHTTPHeaderField: "Content-Disposition")?.lowercased().hasPrefix("attachment") == true { return .cancel }
        return .allow
    }

    /// Credentials are typed into the page, never asked for here: an HTTP authentication request is cancelled.
    func webView(_ webView: WKWebView, didReceive challenge: URLAuthenticationChallenge) async -> (URLSession.AuthChallengeDisposition, URLCredential?) {
        challenge.protectionSpace.authenticationMethod == NSURLAuthenticationMethodServerTrust ? (.performDefaultHandling, nil) : (.cancelAuthenticationChallenge, nil)
    }

    func webView(_ webView: WKWebView, didStartProvisionalNavigation navigation: WKNavigation!) { model.beginLoading() }

    func webView(_ webView: WKWebView, didCommit navigation: WKNavigation!) {
        lastFailureWasProvisional = false
        model.showAddress(webView.url)
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        model.showAddress(webView.url)
        model.syncLoading(webView.isLoading)
    }

    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        model.loadFailed(error)
        lastFailureWasProvisional = model.failure != nil
    }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        model.loadFailed(error)
        lastFailureWasProvisional = false
    }

    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) { model.contentProcessEnded() }

    // MARK: Windows opened by the page, file pickers, permissions

    /// A new window requested by the page loads in the same view, under the same rule.
    func webView(_ webView: WKWebView, createWebViewWith configuration: WKWebViewConfiguration,
                 for navigationAction: WKNavigationAction, windowFeatures: WKWindowFeatures) -> WKWebView? {
        if let url = navigationAction.request.url, model.allowsMainFrame(url) { webView.load(URLRequest(url: url)) }
        return nil
    }

    func webView(_ webView: WKWebView, runOpenPanelWith parameters: WKOpenPanelParameters, initiatedByFrame frame: WKFrameInfo,
                 completionHandler: @escaping @MainActor @Sendable ([URL]?) -> Void) { completionHandler(nil) }

    func webView(_ webView: WKWebView, requestMediaCapturePermissionFor origin: WKSecurityOrigin, initiatedByFrame frame: WKFrameInfo,
                 type: WKMediaCaptureType, decisionHandler: @escaping @MainActor @Sendable (WKPermissionDecision) -> Void) { decisionHandler(.deny) }

    func webView(_ webView: WKWebView, runJavaScriptAlertPanelWithMessage message: String, initiatedByFrame frame: WKFrameInfo,
                 completionHandler: @escaping @MainActor @Sendable () -> Void) { completionHandler() }

    func webView(_ webView: WKWebView, runJavaScriptConfirmPanelWithMessage message: String, initiatedByFrame frame: WKFrameInfo,
                 completionHandler: @escaping @MainActor @Sendable (Bool) -> Void) { completionHandler(false) }

    func webView(_ webView: WKWebView, runJavaScriptTextInputPanelWithPrompt prompt: String, defaultText: String?, initiatedByFrame frame: WKFrameInfo,
                 completionHandler: @escaping @MainActor @Sendable (String?) -> Void) { completionHandler(nil) }
}
