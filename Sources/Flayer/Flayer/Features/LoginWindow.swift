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
    /// The web view of the real window; nil in snapshots (the web area is then a neutral placeholder).
    var webView: WKWebView?
    @ObservationIgnored var onFinish: () -> Void = {}
    @ObservationIgnored var onDismissNotice: () -> Void = {}
    @ObservationIgnored var onOpenAccounts: () -> Void = {}

    init(platform: LoginPlatform) { self.platform = platform }

    /// The rule for a main-frame navigation; records what the user should be told. Returns whether the page may load.
    func allowsMainFrame(_ url: URL) -> Bool {
        switch LoginNavigation.decide(url, platform: platform) {
        case .allow: notice = nil; return true
        case .googleSignIn: notice = .googleSignIn; return false
        case .blocked(let host): notice = .blocked(host: host); return false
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
                webArea
                if model.notice == .googleSignIn { LoginGooglePanel(model: model) }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .background(FlayerPalette.Surface.background)
        .flayerFamilyRoot(.surface)
    }

    /// Host and connection of the current page, read-only (there is no address field).
    private var strip: some View {
        HStack(spacing: FlayerSpace.sm) {
            Image(systemName: model.host.isEmpty ? "globe" : (model.isSecure ? "lock.fill" : "lock.open.fill"))
                .font(.flayerGlyph(FlayerMetrics.fieldSymbolSize, weight: .semibold))
                .foregroundStyle(model.host.isEmpty || model.isSecure ? AnyShapeStyle(FlayerPalette.textSecondary) : AnyShapeStyle(FlayerPalette.warning))
                .accessibilityHidden(true)
            Text(model.host.isEmpty ? FL("尚未打开页面") : model.host)
                .flayerFont(.cardCaption).foregroundStyle(FlayerPalette.textPrimary).lineLimit(1).truncationMode(.middle)
            if !model.host.isEmpty {
                Text(model.isSecure ? FL("https 加密连接") : FL("未加密连接"))
                    .flayerFont(.cardCaption).foregroundStyle(model.isSecure ? AnyShapeStyle(FlayerPalette.textSecondary) : AnyShapeStyle(FlayerPalette.warning))
                    .lineLimit(1)
            }
            Spacer(minLength: FlayerSpace.sm)
            FlayerPillButton(title: FL("完成"), style: .prominent, size: .compact, action: model.onFinish)
        }
        .padding(.horizontal, FlayerSpace.md)
        .frame(height: FlayerMetrics.loginStripHeight)
        .overlay(alignment: .bottom) { Rectangle().fill(FlayerPalette.hairline).frame(height: FlayerMetrics.outlineWidth) }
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
            FlayerPalette.Surface.background
            VStack(spacing: FlayerSpace.md) {
                Image(systemName: "person.crop.circle.badge.exclamationmark")
                    .font(.flayerGlyph(FlayerMetrics.actionIconSymbolSize))
                    .foregroundStyle(FlayerPalette.accent)
                    .frame(width: FlayerMetrics.actionIconTile, height: FlayerMetrics.actionIconTile)
                    .background(RoundedRectangle(cornerRadius: FlayerRadius.iconTile, style: .continuous).fill(FlayerPalette.selectedFill))
                    .accessibilityHidden(true)
                Text(FL("Google 不允许在内嵌窗口中登录")).flayerFont(.sectionTitle).foregroundStyle(FlayerPalette.textPrimary)
                    .accessibilityAddTraits(.isHeader)
                Text(FL("Google 会拒绝应用内嵌网页里的登录，所以 Flayer 不会在这个窗口里打开 Google 的登录页。"))
                    .flayerFont(.surfaceBody).foregroundStyle(FlayerPalette.textSecondary).fixedSize(horizontal: false, vertical: true)
                if isYouTube {
                    Text(FL("你可以改用浏览器里已有的 Google 登录状态：在“设置 › 账号”中开启“使用浏览器中的 Google 登录状态”，并先在浏览器里登录 YouTube。该选项默认关闭，开启前会说明它做什么、有什么风险。"))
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
    private var observation: NSKeyValueObservation?
    private var wasSignedIn = false
    private var finished = false

    /// Opens the window for a platform (an open one is brought forward). `retry` becomes the pending action, which runs once
    /// when the login completes (cookie appeared or 完成), here or from 设置 › 账号 ("我已登录，继续").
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
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 480, height: 680), styleMask: [.titled, .closable, .miniaturizable, .resizable],
                              backing: .buffered, defer: false)
        window.title = FL("登录\(platform.displayName)")
        window.minSize = NSSize(width: 400, height: 520)
        window.isReleasedWhenClosed = false
        window.center()
        super.init(window: window)
        window.delegate = self
        model.onFinish = { [weak self] in self?.finish(completed: true) }
        model.onDismissNotice = { [weak self] in self?.model.notice = nil }
        model.onOpenAccounts = { [weak self] in
            guard let self else { return }
            let session = self.session
            self.finish(completed: false)
            FlayerSettingsWindowController.show(page: .accounts, session: session)
        }
        window.contentView = NSHostingView(rootView: LoginWindowView(model: model).flayerTextScaleRoot().flayerHostedRoot())
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    private func start() {
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = sessions.dataStore(for: platform.id)
        configuration.mediaTypesRequiringUserActionForPlayback = .all
        configuration.preferences.javaScriptCanOpenWindowsAutomatically = false
        configuration.userContentController.addUserScript(WKUserScript(source: Self.permissionStub, injectionTime: .atDocumentStart, forMainFrameOnly: false))
        let view = WKWebView(frame: .zero, configuration: configuration)
        view.navigationDelegate = self
        view.uiDelegate = self
        webView = view
        model.webView = view
        observation = view.observe(\.url, options: [.new]) { [weak self] view, _ in
            Task { @MainActor in self?.model.showAddress(view.url) }
        }
        configuration.websiteDataStore.httpCookieStore.add(self)
        Task { @MainActor in
            wasSignedIn = await sessions.signInState(for: platform) == .signedIn
            // The first page goes through the same rule as every other (a Google address shows the panel instead of loading).
            if model.allowsMainFrame(platform.loginURL) { view.load(URLRequest(url: platform.loginURL)) }
        }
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
        webView?.configuration.websiteDataStore.httpCookieStore.remove(self)
        observation = nil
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
        return model.allowsMainFrame(url) ? .allow : .cancel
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

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) { model.showAddress(webView.url) }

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
