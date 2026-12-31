import AppKit
import SwiftUI
import WebKit
import Observation

/// State shared between the browser chrome (SwiftUI) and the WKWebView controller.
@MainActor
@Observable
final class LiveBrowserState {
    var address = ""
    var title = ""
    var platformID: String?
    var match: FlayerLivePlatformMatch?
    var canGoBack = false
    var canGoForward = false
    var isLoading = false
    /// The web view's estimated load progress, 0...1.
    var loadProgress = 0.0
    var showsStartPage = true
    var platformFilter = ""
    var explainSiteSearch = false
    /// 常用: ids of the platforms opened lately, most recent first (at most `FlayerMetrics.liveRecentLimit`, only ones the page shows).
    var recentPlatformIDs: [String] = []
    /// Whether 全部平台 is open. nil follows the default (folded while there are recent platforms); a click sets it for this window only.
    var allPlatformsExpanded: Bool?
}

/// Built-in live browser: users browse live sites normally; when a supported live
/// room is detected a banner offers native playback. Logins stay in Flayer's own
/// per-platform website data stores — system browser cookies are never read.
@MainActor
final class LiveBrowserWindowController: NSWindowController, NSWindowDelegate, WKNavigationDelegate, WKUIDelegate {
    static var shared: LiveBrowserWindowController?
    /// Has the web view fetch a page. A test puts its own here, so that no site is asked.
    var loadPage: (WKWebView, URL) -> Void = { $0.load(URLRequest(url: $1)) }

    private let session: FlayerSession
    private let state = LiveBrowserState()
    private let webContainer = NSView()
    private var webView: WKWebView?
    private var observers: [NSKeyValueObservation] = []
    /// Held only while the window is open.
    private var pageAppearance: NSKeyValueObservation?
    /// The toolbar's keyboard-focus tracker, held here so that offscreen snapshots can put a ring on one of its buttons.
    private let chromeFocus = FlayerKeyboardFocus()

    static let homepages: [String: String] = [
        "bilibili": "https://live.bilibili.com", "douyu": "https://www.douyu.com", "huya": "https://www.huya.com",
        "douyin": "https://live.douyin.com", "kuaishou": "https://live.kuaishou.com", "twitch": "https://www.twitch.tv",
        "youtube": "https://www.youtube.com/live", "kick": "https://kick.com", "acfun": "https://live.acfun.cn",
        "yy": "https://www.yy.com", "soop": "https://www.sooplive.co.kr", "chzzk": "https://chzzk.naver.com",
        "twitcasting": "https://twitcasting.tv", "tiktok": "https://www.tiktok.com/live", "huajiao": "https://www.huajiao.com",
        "weibo": "https://weibo.com", "niconico": "https://live.nicovideo.jp", "showroom": "https://www.showroom-live.com",
        "openrec": "https://www.openrec.tv", "bigo": "https://www.bigo.tv", "17live": "https://17.live",
    ]

    static func show(session: FlayerSession, url: URL? = nil) {
        let controller = shared ?? LiveBrowserWindowController(session: session)
        shared = controller
        controller.showWindow(nil)
        controller.window?.makeKeyAndOrderFront(nil)
        if let url { controller.load(url) }
    }

    /// Opens the window at a platform's own page, as a click on the start page does.
    static func show(session: FlayerSession, platformID: String) {
        show(session: session)
        shared?.openPlatform(platformID)
    }

    /// The platforms that can be browsed (those with a home page), in the detector's order: the start page and the 直播 page list the same.
    static func browsable(_ platforms: [FlayerLivePlatformInfo]) -> [FlayerLivePlatformInfo] { platforms.filter { homepages[$0.id] != nil } }

    /// Offscreen snapshots only: a browser window that is neither shown nor remembered as `shared`.
    static func makeForSnapshot(session: FlayerSession) -> LiveBrowserWindowController { LiveBrowserWindowController(session: session) }

    /// Offscreen snapshots only: the toolbar as it looks while a page loads (`loadProgress`) and with the keyboard-focus ring
    /// on the n-th control (`ringedControl`, counted in the order the toolbar's controls appear). An offscreen window has no
    /// real keyboard focus, so the ring is driven through the tracker state the real focus sets.
    func prepareSnapshot(loadProgress: Double?, ringedControl: Int?, address: String = "", loadError: String? = nil,
                         recents: [String] = [], allPlatformsExpanded: Bool? = nil) {
        state.recentPlatformIDs = recents
        state.allPlatformsExpanded = allPlatformsExpanded
        if let loadProgress {
            state.showsStartPage = false
            state.isLoading = true
            state.loadProgress = loadProgress
        }
        state.address = address
        chromeFocus.simulateFocus(rank: ringedControl)
        // The card that covers the page after a failed load, with the address that failed.
        if let loadError { showLoadError(loadError, retry: URL(string: address)) }
    }

    private init(session: FlayerSession) {
        self.session = session
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1180, height: 780),
                              styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
                              backing: .buffered, defer: false)
        window.title = FL("Flayer 直播浏览器")
        window.titlebarAppearsTransparent = true
        window.titleVisibility = .hidden
        window.minSize = NSSize(width: 720, height: 480)
        RoomToolWindow<EmptyView>.configure(window, stage: session.ui.stage)
        // An empty unified toolbar makes the title bar as tall as the browser's own bar (52), so the window buttons and the bar's
        // controls share one centre line. The bar draws its own hairline.
        window.toolbar = NSToolbar()
        window.toolbarStyle = .unified
        window.titlebarSeparatorStyle = .none
        window.setFrameAutosaveName("FlayerLiveBrowser")
        if window.frame.origin == .zero { window.center() }
        super.init(window: window)
        window.delegate = self
        buildContent()
        reloadRecents()
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    private func buildContent() {
        guard let window else { return }
        let root = NSView()
        window.contentView = root
        // One ground behind the whole window; the bar lies on it, the page covers the rest.
        let stage = session.ui.stage
        let ground = NSHostingView(rootView: RoomToolGround(stage: stage).ignoresSafeArea().flayerTextScaleRoot().flayerHostedRoot())
        ground.sizingOptions = []
        ground.translatesAutoresizingMaskIntoConstraints = false
        root.addSubview(ground)
        pin(ground, to: root)
        let actions = LiveBrowserActions(
            // From the start page these act on the page behind it, so show that page first.
            back: { [weak self] in self?.leaveStartPage(); self?.webView?.goBack() },
            forward: { [weak self] in self?.leaveStartPage(); self?.webView?.goForward() },
            // The button shows ✕ while loading: then it stops instead of reloading.
            reload: { [weak self] in
                guard let self, let web = self.webView else { return }
                self.leaveStartPage()
                if web.isLoading { web.stopLoading() } else { web.reload() }
            },
            submit: { [weak self] text in self?.submit(text) },
            openPlatform: { [weak self] id in self?.openPlatform(id) },
            focusSiteSearch: { [weak self] in self?.focusSiteSearch() },
            playNative: { [weak self] in self?.playNative(self?.state.match) },
            clearLogin: { [weak self] in self?.clearLogin() },
            home: { [weak self] in self?.showStartPage() })
        let chrome = NSHostingView(rootView: RoomToolWindow(stage: stage, drawsGround: false) { [state, session] in
            LiveBrowserChrome(state: state, session: session, actions: actions)
        }.flayerTextScaleRoot().flayerHostedRoot(focus: chromeFocus))
        for view in [chrome, webContainer] as [NSView] {
            view.translatesAutoresizingMaskIntoConstraints = false
            root.addSubview(view)
        }
        NSLayoutConstraint.activate([
            chrome.topAnchor.constraint(equalTo: root.topAnchor),
            chrome.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            chrome.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            chrome.heightAnchor.constraint(equalToConstant: 52),
            webContainer.topAnchor.constraint(equalTo: chrome.bottomAnchor),
            webContainer.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            webContainer.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            webContainer.bottomAnchor.constraint(equalTo: root.bottomAnchor),
        ])
        let start = NSHostingView(rootView: LiveBrowserStartPage(session: session, state: state) { [weak self] id in self?.openPlatform(id) }.flayerTextScaleRoot().flayerHostedRoot())
        start.translatesAutoresizingMaskIntoConstraints = false
        start.identifier = NSUserInterfaceItemIdentifier("start")
        webContainer.addSubview(start)
        pin(start)
    }

    /// Fills `parent`, the page area when none is named.
    private func pin(_ view: NSView, to parent: NSView? = nil) {
        let parent = parent ?? webContainer
        NSLayoutConstraint.activate([
            view.topAnchor.constraint(equalTo: parent.topAnchor),
            view.leadingAnchor.constraint(equalTo: parent.leadingAnchor),
            view.trailingAnchor.constraint(equalTo: parent.trailingAnchor),
            view.bottomAnchor.constraint(equalTo: parent.bottomAnchor),
        ])
    }

    // MARK: - Navigation

    private func openPlatform(_ id: String) {
        guard let home = Self.homepages[id], let url = URL(string: home) else { return }
        recordOpened(id)
        load(url, platformID: id)
    }

    // MARK: - Recent platforms (常用)

    /// The platforms the start page offers (those with a home page), in the detector's order.
    private var offeredPlatformIDs: [String] {
        Self.browsable(session.liveDetector.supportedPlatforms).map(\.id)
    }

    /// The platform a main-frame navigation to `url` counts as opening: the supported platform that owns the host, else nil.
    /// Host mapping only (`LinkPlatforms`); nothing of the address is kept.
    static func openedPlatformID(for url: URL, offered: Set<String>) -> String? {
        guard ["http", "https"].contains(url.scheme?.lowercased() ?? ""), let host = url.host,
              let id = LinkPlatforms.platformID(forHost: host), offered.contains(id) else { return nil }
        return id
    }

    /// Writes `id` into the local store, only while 记录播放历史与媒体库 is on, and refreshes the group.
    func recordOpened(_ id: String) {
        guard session.controller.configuration.persistHistory else { return }
        session.controller.library.liveRecents.note(id: id, allowed: Set(offeredPlatformIDs))
        reloadRecents()
    }

    /// Reads the store again (also after another window cleared the history); nothing is shown while history recording is off.
    func reloadRecents() {
        guard session.controller.configuration.persistHistory else { state.recentPlatformIDs = []; return }
        let offered = Set(offeredPlatformIDs)
        state.recentPlatformIDs = Array(session.controller.library.liveRecents.ids().filter(offered.contains).prefix(FlayerMetrics.liveRecentLimit))
    }

    func windowDidBecomeKey(_ notification: Notification) { reloadRecents() }

    /// The shared window is opened again after it was closed.
    override func showWindow(_ sender: Any?) {
        followPageAppearance()
        super.showWindow(sender)
    }

    func followPageAppearance() {
        if pageAppearance == nil { pageAppearance = webView?.followSystemAppearance() }
    }

    // In full screen a toolbar is a strip of its own that would cover the bar: the empty one is hidden for that time.
    func windowWillEnterFullScreen(_ notification: Notification) { window?.toolbar?.isVisible = false }
    func windowDidExitFullScreen(_ notification: Notification) { window?.toolbar?.isVisible = true }
    func windowDidFailToEnterFullScreen(_ window: NSWindow) { window.toolbar?.isVisible = true }

    /// Return in the address bar: a live-room address starts native playback at once (as the address sheet did),
    /// any other address loads in the browser.
    private func submit(_ text: String) {
        let cloud = session.cloudModeMatters(for: text) && session.handoff.cloudAvailable
        switch LiveBrowserAddress.resolve(text, detect: session.liveDetector.detect, cloudAvailable: cloud) {
        case .ignore:
            if state.showsStartPage && !state.platformFilter.isEmpty { showStartPage() }
        case .platformSearch(let query):
            // No DNS lookup, remote provider, or remembered search for ordinary words.
            showStartPage()
            state.platformFilter = query
            state.address = query
        case .invalid: NSSound.beep()
        case .handoff: _ = session.takeHandoffText(text)
        case .playNative(let match): playNative(match)
        case .load(let url): load(url)
        }
    }

    private func focusSiteSearch() {
        guard let web = webView, !state.showsStartPage else { return }
        let page = web.url
        Task { @MainActor [weak self, weak web] in
            guard let self, let web else { return }
            let found = await LiveBrowserSiteSearch.focus(in: web)
            guard web === self.webView, !self.state.showsStartPage, web.url == page else { return }
            if found { _ = web.window?.makeFirstResponder(web) }
            self.state.explainSiteSearch = !found
        }
    }

    func load(_ url: URL, platformID: String? = nil) {
        state.explainSiteSearch = false
        let platform = platformID ?? session.liveDetector.detect(url)?.platform.id ?? state.platformID ?? "web"
        if webView == nil || platform != state.platformID { makeWebView(platformID: platform) }
        state.showsStartPage = false
        webContainer.subviews.first { $0.identifier?.rawValue == "start" }?.isHidden = true
        webView?.isHidden = false
        if let webView { loadPage(webView, url) }
        updateMatch(url)
    }

    private func makeWebView(platformID: String) {
        observers.removeAll()
        webView?.removeFromSuperview()
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = session.controller.liveBrowserSessions.dataStore(for: platformID)
        configuration.mediaTypesRequiringUserActionForPlayback = .all
        let view = WKWebView(frame: webContainer.bounds, configuration: configuration)
        view.navigationDelegate = self
        view.uiDelegate = self
        view.allowsBackForwardNavigationGestures = true
        view.translatesAutoresizingMaskIntoConstraints = false
        webContainer.addSubview(view)
        pin(view)
        webView = view
        pageAppearance = view.followSystemAppearance()
        state.platformID = platformID
        observers = [
            view.observe(\.url, options: [.new]) { [weak self] view, _ in
                Task { @MainActor in self?.syncState(from: view) }
            },
            view.observe(\.title, options: [.new]) { [weak self] view, _ in
                Task { @MainActor in self?.state.title = view.title ?? "" }
            },
            view.observe(\.isLoading, options: [.new]) { [weak self] view, _ in
                Task { @MainActor in self?.syncState(from: view) }
            },
            view.observe(\.estimatedProgress, options: [.new]) { [weak self] view, _ in
                Task { @MainActor in self?.state.loadProgress = view.estimatedProgress }
            },
        ]
    }

    private func syncState(from view: WKWebView) {
        state.canGoBack = view.canGoBack
        state.canGoForward = view.canGoForward
        state.isLoading = view.isLoading
        // On the start page the hidden web view's state (a stopped or late navigation) is not shown.
        if !state.showsStartPage, let url = view.url {
            state.address = url.absoluteString
            updateMatch(url)
        }
    }

    private func updateMatch(_ url: URL) {
        let match = session.liveDetector.detect(url)
        state.match = match?.roomID == nil ? nil : match
    }

    /// Back to the web page behind the start page (its address and match come back with it).
    private func leaveStartPage() {
        guard state.showsStartPage, let web = webView, web.url != nil else { return }
        state.showsStartPage = false
        webContainer.subviews.first { $0.identifier?.rawValue == "start" }?.isHidden = true
        web.isHidden = false
        syncState(from: web)
    }

    private func showStartPage() {
        state.platformFilter = ""
        state.explainSiteSearch = false
        reloadRecents()
        showLoadError(nil)   // the card sits above the start page too
        webView?.stopLoading()
        webView?.isHidden = true
        webContainer.subviews.first { $0.identifier?.rawValue == "start" }?.isHidden = false
        state.showsStartPage = true
        state.match = nil
        state.address = ""
    }

    // MARK: - Native playback

    private func playNative(_ match: FlayerLivePlatformMatch?) {
        guard let match else { return }
        let url = match.normalizedURL
        let platform = match.platform.id
        // Stop the web player so two players never sound at once.
        webView?.evaluateJavaScript("document.querySelectorAll('video,audio').forEach(function(m){try{m.pause();m.muted=true}catch(e){}})")
        Task { @MainActor in
            await session.controller.liveBrowserSessions.synchronizeCookies(platformID: platform)
            session.open(.init(source: .url(url)))
            session.window?.makeKeyAndOrderFront(nil)
        }
    }

    private func clearLogin() {
        guard let platform = state.platformID else { return }
        let alert = NSAlert()
        alert.messageText = FL("清除此平台在 Flayer 中的登录数据？")
        alert.informativeText = BrowserAccountsNoticeText.platformSignOut
        alert.addButton(withTitle: FL("清除"))
        alert.addButton(withTitle: FL("取消"))
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        Task { @MainActor in
            await session.controller.liveBrowserSessions.clear(platformID: platform)
            webView?.reload()
        }
    }

    // MARK: - WKUIDelegate / WKNavigationDelegate

    /// target=_blank links open in the same view instead of being dropped.
    func webView(_ webView: WKWebView, createWebViewWith configuration: WKWebViewConfiguration,
                 for navigationAction: WKNavigationAction, windowFeatures: WKWindowFeatures) -> WKWebView? {
        guard let url = navigationAction.request.url else { return nil }
        if Self.isMagnetNavigation(url) {
            // Some new-window actions reach this delegate directly. Use the same originating-frame policy.
            _ = policy(for: url, action: navigationAction)
            return nil
        }
        webView.load(URLRequest(url: url))
        return nil
    }

    /// A magnet link the user clicked in the page's main frame goes to the hand-off (WebKit cannot load it), always with a
    /// confirmation: the page is outside the app. A magnet navigation any other way (a script, a redirect, a frame) is cancelled
    /// and hands nothing off. Every other navigation proceeds.
    func webView(_ webView: WKWebView, decidePolicyFor navigationAction: WKNavigationAction,
                 decisionHandler: @escaping @MainActor @Sendable (WKNavigationActionPolicy) -> Void) {
        guard let url = navigationAction.request.url, Self.isMagnetNavigation(url) else { decisionHandler(.allow); return }
        decisionHandler(policy(for: url, action: navigationAction))
    }

    // The source frame only exists on actions constructed by WebKit; fixtures supply its Boolean rather than forging a native frame.
    func policy(for url: URL, action: WKNavigationAction,
                sourceIsMainFrame: (WKNavigationAction) -> Bool = { $0.sourceFrame.isMainFrame }) -> WKNavigationActionPolicy {
        let type = action.navigationType
        return policy(for: url, type: type, sourceIsMainFrame: type == .linkActivated && sourceIsMainFrame(action))
    }

    /// The decision for a navigation to `url`: a magnet link is never loaded; one the user clicked in the main frame is handed off first.
    func policy(for url: URL, type: WKNavigationType, sourceIsMainFrame: Bool) -> WKNavigationActionPolicy {
        guard Self.isMagnetNavigation(url) else { return .allow }
        if Self.isClickedLinkInMainFrame(type: type, sourceIsMainFrame: sourceIsMainFrame) {
            _ = session.takeHandoffText(url.absoluteString, origin: .external)
        }
        return .cancel
    }

    nonisolated static func isMagnetNavigation(_ url: URL) -> Bool { url.scheme?.lowercased() == "magnet" }

    /// Whether a navigation is a link the user activated in the page's main frame.
    nonisolated static func isClickedLinkInMainFrame(type: WKNavigationType, sourceIsMainFrame: Bool) -> Bool {
        type == .linkActivated && sourceIsMainFrame
    }

    /// The main frame committed: a host of a supported platform counts that platform as opened.
    func webView(_ webView: WKWebView, didCommit navigation: WKNavigation!) {
        if let url = webView.url, let id = Self.openedPlatformID(for: url, offered: Set(offeredPlatformIDs)) { recordOpened(id) }
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) { showLoadError(nil); syncState(from: webView) }

    func webView(_ webView: WKWebView, didStartProvisionalNavigation navigation: WKNavigation!) { state.loadProgress = 0; showLoadError(nil) }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        loadFailed(error, in: webView)
    }

    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        loadFailed(error, in: webView)
    }

    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        if !state.showsStartPage { showLoadError(FL("网页进程意外退出")) }
        syncState(from: webView)
    }

    private func loadFailed(_ error: Error, in webView: WKWebView) {
        let nsError = error as NSError
        // A navigation replaced by another one is not a failure.
        if nsError.domain == NSURLErrorDomain && nsError.code == NSURLErrorCancelled { return }
        if nsError.domain == "WebKitErrorDomain" && nsError.code == 102 { return } // frame load interrupted
        if state.showsStartPage { return }   // a hidden page's failure does not cover the start page
        let reason: String
        switch (nsError.domain, nsError.code) {
        case (NSURLErrorDomain, NSURLErrorNotConnectedToInternet): reason = FL("网络未连接")
        case (NSURLErrorDomain, NSURLErrorTimedOut): reason = FL("连接超时")
        case (NSURLErrorDomain, NSURLErrorCannotFindHost), (NSURLErrorDomain, NSURLErrorDNSLookupFailed): reason = FL("找不到这个网站")
        case (NSURLErrorDomain, NSURLErrorSecureConnectionFailed), (NSURLErrorDomain, NSURLErrorServerCertificateUntrusted): reason = FL("安全连接失败")
        default: reason = FL("页面加载失败")
        }
        // 重新加载 retries the address that failed: after a failed navigation away from a
        // loaded page, webView.url still points at the old page.
        let failed = (nsError.userInfo[NSURLErrorFailingURLErrorKey] as? URL)
            ?? (nsError.userInfo[NSURLErrorFailingURLStringErrorKey] as? String).flatMap(URL.init(string:))
        showLoadError(reason, retry: failed)
        syncState(from: webView)
    }

    /// Error card over the web content with a reload action; nil removes it. `retry` is the
    /// address that failed (reloaded instead of the page still committed in the web view).
    private func showLoadError(_ reason: String?, retry: URL? = nil) {
        webContainer.subviews.first { $0.identifier?.rawValue == "loadError" }?.removeFromSuperview()
        guard let reason else { return }
        let error = LiveBrowserLoadErrorView(reason: reason, address: retry?.absoluteString ?? state.address) { [weak self] in
            self?.showLoadError(nil)
            if let retry, ["http", "https"].contains(retry.scheme?.lowercased() ?? "") { self?.load(retry) }
            else if let webView = self?.webView, webView.url != nil { webView.reload() }
            else if let url = URL(string: self?.state.address ?? "") { self?.load(url) }
        }
        let card = NSHostingView(rootView: RoomToolWindow(stage: session.ui.stage, drawsGround: false) { error }
            .flayerTextScaleRoot().flayerHostedRoot())
        card.translatesAutoresizingMaskIntoConstraints = false
        card.identifier = NSUserInterfaceItemIdentifier("loadError")
        webContainer.addSubview(card)
        pin(card)
    }

    func windowWillClose(_ notification: Notification) {
        pageAppearance = nil
        webView?.evaluateJavaScript("document.querySelectorAll('video,audio').forEach(function(m){try{m.pause()}catch(e){}})")
    }
}

/// The page area after a failed load: the composed empty-state layout (glyph square, reason, the address that failed, one capsule).
struct LiveBrowserLoadErrorView: View {
    let reason: String
    let address: String
    let reload: () -> Void
    @Environment(\.roomInk) private var ink

    var body: some View {
        FlayerEmptyState(symbol: "wifi.exclamationmark", title: reason, message: address.isEmpty ? nil : address,
                         actionTitle: FL("重新加载"), action: reload, scale: .adaptive, textMaxWidth: FlayerMetrics.liveErrorTextWidth)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .padding(.horizontal, RoomMetrics.toolInset)
            // Opaque: the page that failed is still behind this.
            .background(Color(nsColor: ink.color))
            .flayerFamilyRoot(.room)
    }
}

/// What Return in the address bar does.
enum LiveBrowserAddress: Equatable {
    case ignore
    case invalid
    /// Only filters the existing on-device platform directory; never a network query.
    case platformSearch(String)
    /// A recognised live room: native playback starts directly.
    case playNative(FlayerLivePlatformMatch)
    case load(URL)
    /// A magnet link (valid or not), or a share link while the cloud mode is available: not an address to load. The tracker
    /// addresses inside a magnet link are not pages, and the text goes to the hand-off.
    case handoff

    static func resolve(_ text: String, detect: (URL) -> FlayerLivePlatformMatch?, cloudAvailable: Bool = false) -> LiveBrowserAddress {
        var trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return .ignore }
        if HandoffRecogniser.split(text: trimmed, cloudAvailable: cloudAvailable).tookSomething { return .handoff }
        // A pasted share sentence gives its address; a typed host such as example.com/news gets https.
        let url: URL
        switch LinkExtractor.target(of: trimmed) {
        case .address(let found): url = found
        case .refused: return .invalid
        case .other:
            // A word is not a host. Only explicit web addresses go to the network.
            if trimmed.rangeOfCharacter(from: CharacterSet(charactersIn: "./\\:@?#~")) == nil {
                guard trimmed.utf8.count <= 512, trimmed.rangeOfCharacter(from: .controlCharacters) == nil else { return .invalid }
                return .platformSearch(trimmed)
            }
            guard !trimmed.contains(where: \.isWhitespace) else { return .invalid }
            if !trimmed.contains("://") { trimmed = "https://" + trimmed }
            guard let typed = URL(string: trimmed), ["http", "https"].contains(typed.scheme?.lowercased() ?? "") else { return .invalid }
            url = typed
        }
        if let match = detect(url), match.roomID != nil { return .playNative(match) }
        return .load(url)
    }
}

/// User-initiated focus only. No submitted terms, events, form values, scraped text, site-specific selectors or subframes.
@MainActor
enum LiveBrowserSiteSearch {
    static func focus(in webView: WKWebView) async -> Bool {
        let script = """
            const controls = document.querySelectorAll(
              'input[type=search], input:is(:not([type]),[type=text])[role=searchbox], [role=searchbox][contenteditable=true], ' +
              ':is(search, [role=search]) input:is(:not([type]), [type=text])'
            );
            for (const field of controls) {
              if (field.matches(':disabled, [readonly], [aria-disabled=true], [autocomplete~=username], [autocomplete~=one-time-code]') ||
                  field.closest('[inert], [hidden], [aria-hidden=true]') || !field.getClientRects().length) continue;
              const style = getComputedStyle(field);
              if (style.visibility !== 'visible' || style.opacity === '0') continue;
              field.focus();
              if (document.activeElement === field) return true;
            }
            return false;
            """
        return (try? await webView.callAsyncJavaScript(script, arguments: [:], in: nil, contentWorld: .defaultClient)) as? Bool == true
    }
}

/// 2 pt progress line along the bottom edge of the toolbar, in the mark colour. It sits over the toolbar's own
/// edge, so nothing moves when it appears.
struct LiveBrowserLoadingLine: View {
    let progress: Double
    let isLoading: Bool
    @Environment(\.flayerReduceMotion) private var reduceMotion

    /// Width as a fraction of the bar: never empty while loading, never beyond full.
    static func fraction(progress: Double) -> Double { min(max(progress, 0.04), 1) }

    var body: some View {
        GeometryReader { proxy in
            Rectangle().fill(FlayerPalette.mark)
                .frame(width: proxy.size.width * Self.fraction(progress: progress), height: FlayerMetrics.loadingLineHeight)
                // Under Reduce Motion the line jumps to its width instead of growing.
                .animation(reduceMotion ? nil : FlayerMotion.adaptive(FlayerMotion.standard, reduceMotion: false), value: progress)
        }
        .frame(height: FlayerMetrics.loadingLineHeight)
        .opacity(isLoading ? 1 : 0)
        .animation(FlayerMotion.adaptive(FlayerMotion.standard, reduceMotion: reduceMotion), value: isLoading)
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
}

struct LiveBrowserActions {
    var back: () -> Void
    var forward: () -> Void
    var reload: () -> Void
    var submit: (String) -> Void
    var openPlatform: (String) -> Void
    var focusSiteSearch: () -> Void
    var playNative: () -> Void
    var clearLogin: () -> Void
    var home: () -> Void
}

private struct LiveBrowserChrome: View {
    @Bindable var state: LiveBrowserState
    let session: FlayerSession
    let actions: LiveBrowserActions

    var body: some View {
        HStack(spacing: FlayerSpace.xs) {
            Spacer().frame(width: FlayerMetrics.browserTrafficLightClearance)
            FlayerIconButton(symbol: "chevron.left", label: FL("后退"), size: FlayerMetrics.rowButton, isEnabled: state.canGoBack, action: actions.back)
            FlayerIconButton(symbol: "chevron.right", label: FL("前进"), size: FlayerMetrics.rowButton, isEnabled: state.canGoForward, action: actions.forward)
            FlayerIconButton(symbol: state.isLoading ? "xmark" : "arrow.clockwise", label: state.isLoading ? FL("停止") : FL("刷新"),
                             size: FlayerMetrics.rowButton, action: actions.reload)
            FlayerIconButton(symbol: "square.grid.2x2", label: FL("平台列表"), size: FlayerMetrics.rowButton, action: actions.home)
            FlayerField(placeholder: FL("搜索平台或输入直播间网址"), text: $state.address, style: .search, symbol: "globe",
                        minHeight: FlayerMetrics.compactFieldHeight) { actions.submit(state.address) }
                .padding(.horizontal, FlayerSpace.xs)
            if !state.showsStartPage {
                FlayerIconButton(symbol: "magnifyingglass", label: FL("站内搜索"), size: FlayerMetrics.rowButton, action: actions.focusSiteSearch)
                    .help(FL("站内搜索"))
                    .popover(isPresented: $state.explainSiteSearch, arrowEdge: .bottom) {
                        Text(FL("未找到可直接聚焦的搜索框，请点击网页自己的搜索入口。")).padding()
                    }
            }
            if let match = state.match {
                FlayerPillButton(title: FL("在 Flayer 中原生播放 · \(match.platform.displayName)"), symbol: "play.fill", style: .prominent,
                                 action: actions.playNative)
                    .keyboardShortcut(.return, modifiers: .command)
                    .help(FL("用原生播放器打开这个直播间"))
            }
            Menu {
                Button(FL("清除此平台登录数据…"), action: actions.clearLogin).disabled(state.platformID == nil)
            } label: {
                Image(systemName: "ellipsis.circle").font(.flayerGlyph(FlayerMetrics.rowSymbolSize)).foregroundStyle(FlayerPalette.textSecondary)
                    .frame(width: FlayerMetrics.rowButton, height: FlayerMetrics.rowButton)
            }
            .menuStyle(.borderlessButton).menuIndicator(.hidden)
            .fixedSize()
            .accessibilityLabel(FL("更多"))
        }
        .padding(.horizontal, FlayerSpace.md)
        .frame(maxHeight: .infinity)
        .overlay(alignment: .bottom) { Rectangle().fill(FlayerPalette.hairline).frame(height: FlayerMetrics.outlineWidth) }
        .overlay(alignment: .bottom) { LiveBrowserLoadingLine(progress: state.loadProgress, isLoading: state.isLoading && !state.showsStartPage) }
        // The hosting view clips to the toolbar's 52 pt: the rings stay inside their controls.
        .flayerFocusRingInside()
        // The window's content reaches under the title bar: without this the toolbar is laid out below the title bar's
        // safe area, in a band shorter than its controls, and clips the bottom of every ring and of the loading line.
        .ignoresSafeArea(.container, edges: .top)
        .flayerFamilyRoot(.room)
    }
}

struct LiveBrowserStartPage: View {
    let session: FlayerSession
    let state: LiveBrowserState
    /// Stands in for the session's platforms in layout tests: the catalogue's names stay in the language that first read them.
    var listedPlatforms: [FlayerLivePlatformInfo]? = nil
    let open: (String) -> Void
    @Environment(\.flayerTextScale) private var textScale

    private var platforms: [FlayerLivePlatformInfo] {
        LiveBrowserWindowController.browsable(listedPlatforms ?? session.liveDetector.supportedPlatforms)
    }

    static func matches(_ platforms: [FlayerLivePlatformInfo], query: String) -> [FlayerLivePlatformInfo] {
        let terms = query.split(whereSeparator: \.isWhitespace)
        return platforms.filter { item in
            let label = item.id + " " + item.displayName
            return terms.allSatisfy { label.range(of: String($0), options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive]) != nil }
        }
    }

    private var recents: [FlayerLivePlatformInfo] {
        let byID = Dictionary(platforms.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        return state.recentPlatformIDs.compactMap { byID[$0] }.prefix(FlayerMetrics.liveRecentLimit).map { $0 }
    }

    /// What the page shows: with no recent platform it is the plain grid (no group, no disclosure row); otherwise the group and the
    /// disclosure row, with the full grid only while 全部平台 is open (folded until a click sets it for this window).
    struct Layout: Equatable {
        var showsRecents: Bool
        var showsDisclosureRow: Bool
        var showsAllPlatforms: Bool
    }

    static func layout(recentCount: Int, expandedOverride: Bool?) -> Layout {
        let hasRecents = recentCount > 0
        return Layout(showsRecents: hasRecents, showsDisclosureRow: hasRecents,
                      showsAllPlatforms: !hasRecents || (expandedOverride ?? false))
    }

    var body: some View {
        let recents = recents
        let layout = Self.layout(recentCount: recents.count, expandedOverride: state.allPlatformsExpanded)
        let filtering = !state.platformFilter.isEmpty
        let listed = filtering ? Self.matches(platforms, query: state.platformFilter) : platforms
        let expanded = filtering || layout.showsAllPlatforms
        let twoLines = LiveBrowserTileText.needsTwoLines(recents, textScale: textScale)
        // With the 常用 group the page is the two groups, from the top; without it the introduction stands centred.
        FlayerCenteredColumn(maxWidth: FlayerMetrics.liveStartColumnWidth, padding: FlayerSpace.xxl,
                             alignment: layout.showsRecents ? .top : .center) {
            VStack(spacing: FlayerSpace.xl) {
                if !layout.showsRecents {
                    VStack(spacing: FlayerSpace.md) {
                        Text(FL("直播浏览器")).flayerFont(.emptyTitle).foregroundStyle(FlayerPalette.textPrimary)
                        Text(FL("像平时一样浏览直播网站。打开直播间后，点击顶部的“在 Flayer 中原生播放”即可用 Flayer 播放，自动选择最佳画质与线路。平台登录请到“设置 › 账号”；在这里登录同样有效，两处使用同一份登录数据。"))
                            .flayerFont(.surfaceBody).foregroundStyle(FlayerPalette.textSecondary)
                            .multilineTextAlignment(.center)
                            .frame(maxWidth: FlayerMetrics.liveStartTextWidth)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    Text(FL("找主播或房间：先选平台，再用站内搜索。"))
                        .flayerFont(.surfaceBody).foregroundStyle(FlayerPalette.textSecondary)
                }
                if filtering {
                    HStack {
                        if listed.isEmpty { Text(FL("没有匹配的平台")).foregroundStyle(FlayerPalette.textSecondary) }
                        Button(FL("清除筛选")) { state.platformFilter = ""; state.address = "" }
                    }
                }
                if !filtering && layout.showsRecents {
                    VStack(alignment: .leading, spacing: FlayerSpace.sm) {
                        Text(FL("常用")).flayerFont(.groupLabel).foregroundStyle(FlayerPalette.textSecondary)
                            .accessibilityAddTraits(.isHeader)
                            .flayerLayoutProbe("live.recents.header")
                        LazyVGrid(columns: [GridItem(.adaptive(minimum: FlayerMetrics.liveRecentTileMinimum), spacing: FlayerMetrics.livePlatformCardGap)],
                                  spacing: FlayerMetrics.livePlatformCardGap) {
                            ForEach(recents, id: \.id) { platform in
                                PlatformTile(platform: platform, large: true, twoLineNames: twoLines) { open(platform.id) }
                                    .flayerLayoutProbe("live.recent.\(platform.id)")
                            }
                        }
                        if layout.showsDisclosureRow {
                            LiveDisclosureRow(title: FL("全部平台"), count: platforms.count, isExpanded: expanded) {
                                state.allPlatformsExpanded = !expanded
                            }
                        }
                    }
                }
                if expanded {
                    LazyVGrid(columns: [GridItem(.adaptive(minimum: FlayerMetrics.livePlatformCardMinimum), spacing: FlayerMetrics.livePlatformCardGap)],
                              spacing: FlayerMetrics.livePlatformCardGap) {
                        ForEach(listed, id: \.id) { platform in
                            PlatformTile(platform: platform) { open(platform.id) }
                                .flayerLayoutProbe("live.platform.\(platform.id)")
                        }
                    }
                }
            }
        }
        .background(FlayerPalette.Surface.background)
        .flayerFamilyRoot(.surface)
    }
}

/// 全部平台: a full-width row (34 high, the 8 % fill) with the platform count and a chevron. A button, so Space and Return toggle it and it
/// takes the focus ring; VoiceOver reads it as a disclosure with its expanded state.
struct LiveDisclosureRow: View {
    let title: String
    let count: Int
    let isExpanded: Bool
    let toggle: () -> Void
    @StateObject private var hovering = FlayerLocal(false)
    @Environment(\.flayerHoverOverride) private var hoverOverride
    @Environment(\.flayerReduceMotion) private var reduceMotion

    private var isHovering: Bool { hoverOverride ?? hovering.value }
    private var shape: RoundedRectangle { RoundedRectangle(cornerRadius: FlayerRadius.control, style: .continuous) }

    var body: some View {
        Button(action: toggle) {
            HStack(spacing: FlayerSpace.sm) {
                Image(systemName: "chevron.right").font(.flayerGlyph(FlayerMetrics.minimumTextSize, weight: .semibold))
                    .foregroundStyle(FlayerPalette.textTertiary)
                    .rotationEffect(.degrees(isExpanded ? 90 : 0))
                Text(title).flayerFont(.cardTitle).foregroundStyle(FlayerPalette.textPrimary)
                Text("\(count)").flayerFont(.cardTitle).foregroundStyle(FlayerPalette.textSecondary)
                Spacer(minLength: 0)
            }
            .padding(.horizontal, FlayerSpace.md)
            .frame(maxWidth: .infinity, minHeight: FlayerMetrics.liveDisclosureRowHeight, maxHeight: FlayerMetrics.liveDisclosureRowHeight, alignment: .leading)
            .background(shape.fill(isHovering ? FlayerPalette.controlHover : FlayerPalette.selectedFill))
            .contentShape(shape)
        }
        .buttonStyle(FlayerPlainButtonStyle(focusShape: .rounded(FlayerRadius.control))).focusEffectDisabled()
        .onHover { hovering.value = $0 }
        .animation(FlayerMotion.adaptive(FlayerMotion.quick, reduceMotion: reduceMotion), value: isHovering)
        .animation(FlayerMotion.adaptive(FlayerMotion.quick, reduceMotion: reduceMotion), value: isExpanded)
        // The system's own disclosure semantics (and its spoken expanded / collapsed state) without new strings.
        .accessibilityRepresentation {
            DisclosureGroup(isExpanded: Binding(get: { isExpanded }, set: { _ in toggle() })) { EmptyView() } label: { Text("\(title) \(count)") }
        }
    }
}

/// A platform as a card: the action card's fill, hover and radius with the platform's brand dot where the icon square sits.
struct PlatformTile: View {
    let platform: FlayerLivePlatformInfo
    var large = false
    /// Some large tile (the 常用 group) needs a second line for its name (`LiveBrowserTileText.needsTwoLines`): every large tile then
    /// reserves two lines under a top-aligned icon, so the icons of a row stand at one height and the tiles share one height.
    var twoLineNames = false
    let action: () -> Void
    @StateObject private var hovering = FlayerLocal(false)
    @Environment(\.flayerHoverOverride) private var hoverOverride
    @Environment(\.flayerReduceMotion) private var reduceMotion

    private var isHovering: Bool { hoverOverride ?? hovering.value }
    private var shape: RoundedRectangle { RoundedRectangle(cornerRadius: FlayerRadius.md, style: .continuous) }

    /// The platform's own brand colour: third-party identity, not interface chrome.
    private func dot(size: CGFloat, glyph: CGFloat) -> some View {
        FlayerBrandDot(hex: platform.brandColorHex, size: size)
            .overlay(Text(LiveBrowserTileText.monogram(of: platform)).font(.flayerGlyph(glyph, weight: .bold))
                .foregroundStyle(FlayerBrandDot.glyphColor(on: platform.brandColorHex)))
            .flayerLayoutProbe("live.dot.\(platform.id)")
            .accessibilityHidden(true)
    }

    /// The platform's name: one line when it fits, a second line when it does not, never cut inside a word and without its
    /// parenthetical qualifier when even two lines are not enough (the full name stays in the tooltip) (D10, P14, G2c).
    private var tileName: some View {
        LiveBrowserTileName(name: platform.displayName, reservesTwoLines: twoLineNames)
    }

    var body: some View {
        Button(action: action) {
            Group {
                if large {
                    VStack(alignment: .leading, spacing: FlayerSpace.sm) {
                        dot(size: FlayerMetrics.liveRecentDot, glyph: 15)
                        tileName
                    }
                    .padding(.vertical, twoLineNames ? FlayerSpace.md : 0)
                    .frame(maxWidth: .infinity, minHeight: FlayerMetrics.liveRecentTileHeight, alignment: twoLineNames ? .topLeading : .leading)
                } else {
                    HStack(spacing: FlayerSpace.md) {
                        dot(size: FlayerMetrics.platformBadge, glyph: 13)
                        tileName
                        Spacer(minLength: 0)
                    }
                    .frame(maxWidth: .infinity, minHeight: FlayerMetrics.livePlatformCardHeight, alignment: .leading)
                }
            }
            .padding(.horizontal, FlayerMetrics.actionCardPaddingHorizontal)
            .background(shape.fill(isHovering ? FlayerPalette.selectedFill : FlayerPalette.quietFill))
            .contentShape(shape)
        }
        .buttonStyle(FlayerPressStyle(focusShape: .rounded(FlayerRadius.md))).focusEffectDisabled()
        .onHover { hovering.value = $0 }
        .animation(FlayerMotion.adaptive(FlayerMotion.quick, reduceMotion: reduceMotion), value: isHovering)
        .help(platform.displayName)
        .accessibilityLabel(platform.displayName)
    }
}

// MARK: - Tile text (D10)

/// What a platform tile says: the monogram of its dot and the text of its name.
enum LiveBrowserTileText {
    /// The platform's own (Latin) brand name where the interface name is a translation of it; the monogram comes from this, so
    /// three platforms called "Прямой эфир …" do not all show "П" (D10).
    static let brandNames: [String: String] = [
        "bilibili": "Bilibili", "douyu": "Douyu", "huya": "Huya", "douyin": "Douyin", "kuaishou": "Kuaishou", "acfun": "AcFun",
        "yy": "YY", "huajiao": "Huajiao", "weibo": "Weibo", "openrec": "OPENREC",
    ]

    /// The letter of the dot: the first character of the name where the name starts with a Chinese character (Chinese keeps 哔, 斗,
    /// 虎, ...), otherwise the first letter of the brand name.
    static func monogram(of platform: FlayerLivePlatformInfo) -> String {
        monogram(id: platform.id, name: platform.displayName)
    }

    static func monogram(id: String, name: String) -> String {
        if let first = name.first, isHan(first) { return String(first) }
        let brand = brandNames[id] ?? name
        return String(brand.first(where: { $0.isLetter || $0.isNumber }) ?? brand.first ?? "?").uppercased()
    }

    private static func isHan(_ character: Character) -> Bool {
        character.unicodeScalars.contains { (0x3400...0x4DBF).contains($0.value) || (0x4E00...0x9FFF).contains($0.value) || (0xF900...0xFAFF).contains($0.value) }
    }

    /// The name without a trailing parenthetical qualifier ("OPENREC / mellow-fan (compatible)" -> "OPENREC / mellow-fan"); the name
    /// itself when it has none.
    static func withoutQualifier(_ name: String) -> String {
        let trimmed = name.trimmingCharacters(in: .whitespaces)
        // The full-width brackets are punctuation of the source text, not strings to translate.
        guard let last = trimmed.last, last == ")" || last == "）",  // l10n-ignore
              let open = trimmed.lastIndex(where: { $0 == "(" || $0 == "（" }), open > trimmed.startIndex else { return name }  // l10n-ignore
        let stem = trimmed[..<open].trimmingCharacters(in: .whitespaces)
        return stem.isEmpty ? name : stem
    }

    /// A hyphen between two letters may not be a line break ("mellow-fan" stays whole).
    static func joiningHyphens(_ text: String) -> String {
        var result = ""
        let characters = Array(text)
        for (index, character) in characters.enumerated() {
            if character == "-", index > 0, index + 1 < characters.count, characters[index - 1].isLetter, characters[index + 1].isLetter {
                result.append("\u{2011}")
            } else {
                result.append(character)
            }
        }
        return result
    }

    private static func fits(_ text: String, font: NSFont, width: CGFloat, lines: Int) -> Bool {
        FlayerFit.widestUnbreakable(in: text, font: font) <= width && FlayerFit.lineCount(text, font: font, width: width) <= lines
    }

    /// The text a tile shows in a column of `width`: the name as it is when it fits on one line; with its hyphens joined when it
    /// fits on two; without the qualifier when it does not (then joined as well). Nothing is cut inside a word.
    static func shown(name: String, width: CGFloat, font: NSFont) -> String {
        guard width > 0 else { return name }
        if FlayerFit.textWidth(name, font: font) <= width { return name }
        let joined = joiningHyphens(name)
        if fits(joined, font: font, width: width, lines: 2) { return joined }
        let short = withoutQualifier(name)
        if short != name { return joiningHyphens(short) }
        return joined
    }

    /// Whether some name of the list needs a second line in the narrowest large tile (the group's minimum column width), after the rule of
    /// `shown`. Chinese names, which are short, never do.
    static func needsTwoLines(_ platforms: [FlayerLivePlatformInfo], textScale: CGFloat = 1) -> Bool {
        let font = FlayerFit.nsFont(.cardTitle, scale: textScale)
        let narrowest = FlayerMetrics.liveRecentTileMinimum - FlayerMetrics.actionCardPaddingHorizontal * 2
        return platforms.contains { FlayerFit.textWidth($0.displayName, font: font) > narrowest }
    }
}

/// The name in a tile: at most two lines, measured at the width the tile gives it (the same idiom as `FlayerPathLabel`).
private struct LiveBrowserTileNameWidthKey: PreferenceKey {
    static let defaultValue: CGFloat = 0
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) { value = max(value, nextValue()) }
}

struct LiveBrowserTileName: View {
    let name: String
    var reservesTwoLines = false
    @Environment(\.flayerTextScale) private var textScale
    @StateObject private var width = FlayerLocal<CGFloat>(0)

    var body: some View {
        let font = FlayerFit.nsFont(.cardTitle, scale: textScale)
        let lineHeight = ceil(font.ascender - font.descender + font.leading)
        Text(LiveBrowserTileText.shown(name: name, width: width.value, font: font))
            .flayerFont(.cardTitle).foregroundStyle(FlayerPalette.textPrimary)
            .lineLimit(2).multilineTextAlignment(.leading)
            .frame(maxWidth: .infinity, minHeight: reservesTwoLines ? lineHeight * 2 : nil, alignment: .topLeading)
            .fixedSize(horizontal: false, vertical: true)
            .background(GeometryReader { proxy in Color.clear.preference(key: LiveBrowserTileNameWidthKey.self, value: proxy.size.width) })
            .onPreferenceChange(LiveBrowserTileNameWidthKey.self) { value in if width.value != value { width.value = value } }
    }
}
