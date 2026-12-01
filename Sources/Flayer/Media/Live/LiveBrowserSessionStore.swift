import Foundation
import WebKit

/// Cookies for the page helper, from Flayer's own per-platform browser stores only.
public protocol LiveCookieProviding: Sendable {
    /// The platform's cookies in its own store (a login made in Flayer's browser included), after syncing them.
    func storedCookies(platformID: String) async -> [HTTPCookie]
    /// Visitor cookies: the platform's front page loaded without a window in that same store, then its cookies.
    /// Empty when the platform has no front page to visit or the visit failed.
    func anonymousCookies(platformID: String) async -> [HTTPCookie]
}

/// Dedicated, per-platform WebKit stores for Flayer's own live browser.
/// Manual sign-ins and approved browser imports use the same stores.
@MainActor
public final class LiveBrowserSessionStore {
    public let httpSession: LiveHTTPSession
    private let persistent: Bool
    private let preferences: UserDefaults
    private var stores: [String: WKWebsiteDataStore] = [:]
    fileprivate var lastVisit: [String: Date] = [:]
    public init(httpSession: LiveHTTPSession = .init(), persistent: Bool = true, preferences: UserDefaults = .standard) {
        self.httpSession = httpSession; self.persistent = persistent; self.preferences = preferences
    }
    /// Assign this store to WKWebViewConfiguration.websiteDataStore before creating
    /// the platform's browser. Each platform has an independent UUID-backed store.
    public func dataStore(for platformID: String) -> WKWebsiteDataStore {
        guard LivePlatformMatcher.catalog.contains(where: { $0.id == platformID }) else { return .nonPersistent() }
        if let existing = stores[platformID] { return existing }
        let store: WKWebsiteDataStore
        if persistent {
            let key = "app.flayer.liveBrowser.dataStore." + platformID
            let id = preferences.string(forKey: key).flatMap(UUID.init(uuidString:)) ?? UUID()
            preferences.set(id.uuidString, forKey: key)
            store = WKWebsiteDataStore(forIdentifier: id)
        } else { store = .nonPersistent() }
        stores[platformID] = store
        return store
    }
    /// Call after navigation/login changes in Flayer's browser. This copies only
    /// that platform's domain-scoped cookies into its ephemeral native HTTP session.
    public func synchronizeCookies(platformID: String) async {
        let store = dataStore(for: platformID)
        let cookies: [HTTPCookie] = await withCheckedContinuation { continuation in
            store.httpCookieStore.getAllCookies { continuation.resume(returning: $0) }
        }
        let accepted = cookies.filter { cookie in
            let domain = cookie.domain.trimmingCharacters(in: CharacterSet(charactersIn: ".")).lowercased()
            return LivePlatformMatcher.cookieDomains[platformID, default: []].contains { domain == $0 || domain.hasSuffix("." + $0) }
        }
        await httpSession.store.importCookies(accepted, platformID: platformID)
    }
    /// Clears cookies, local storage and caches only in this platform's own store.
    /// A platform whose store was never created has nothing in WebKit to clear and does not get one.
    public func clear(platformID: String) async {
        if hasStore(for: platformID) {
            let store = dataStore(for: platformID)
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                store.removeData(ofTypes: WKWebsiteDataStore.allWebsiteDataTypes(), modifiedSince: .distantPast) { continuation.resume() }
            }
        }
        await httpSession.store.clear(platformID: platformID)
    }
    public func clearAll() async {
        for platform in LivePlatformMatcher.catalog { await clear(platformID: platform.id) }
    }

    /// Whether the platform's own store exists already. Looking at an account never creates one.
    public func hasStore(for platformID: String) -> Bool {
        if stores[platformID] != nil { return true }
        return persistent && preferences.string(forKey: "app.flayer.liveBrowser.dataStore." + platformID) != nil
    }

    /// The platform's sign-in state from the cookies in its own store (`LoginState`). A platform whose store was never
    /// created is signed out without creating it.
    public func signInState(for platform: LoginPlatform) async -> AccountSignIn {
        await signInState(for: platform, now: Date())
    }

    private func signInState(for platform: LoginPlatform, now: Date) async -> AccountSignIn {
        guard hasStore(for: platform.id) else { return .signedOut }
        let store = dataStore(for: platform.id)
        let cookies: [HTTPCookie] = await withCheckedContinuation { continuation in
            store.httpCookieStore.getAllCookies { continuation.resume(returning: $0) }
        }
        return LoginState.evaluate(cookies, platform: platform, now: now)
    }

    /// Signs a platform out: clears its own store and its native session cookies, and nothing of any other platform.
    public func signOut(platformID: String) async { await clear(platformID: platformID) }

    /// Signs every platform that has a login out.
    public func signOutAll() async {
        for platform in LoginPlatforms.all { await clear(platformID: platform.id) }
    }
}

extension LiveBrowserSessionStore: BrowserCookieImportStore {
    func storeBrowserCookies(_ cookies: [HTTPCookie], for platform: LoginPlatform, now: Date) async -> Int {
        guard !cookies.isEmpty, !platform.usesGoogleSignIn else { return 0 }
        let existing = await signInState(for: platform, now: now)
        // Keep an existing account intact. Overlaying another account's cookies can mix its sessions.
        guard existing == .signedOut else { return 0 }
        let store = dataStore(for: platform.id).httpCookieStore
        for cookie in cookies { await store.setCookie(cookie) }
        return cookies.count
    }
}

extension LiveBrowserSessionStore: LiveCookieProviding {
    /// The pages a visit loads to obtain visitor cookies; platforms not listed have none.
    static let visitorPages: [String: URL] = [
        "bilibili": URL(string: "https://www.bilibili.com/")!,
        "douyin": URL(string: "https://www.douyin.com/")!
    ]

    public func storedCookies(platformID: String) async -> [HTTPCookie] {
        guard hasStore(for: platformID) else { return [] }
        await synchronizeCookies(platformID: platformID)
        return await httpSession.store.cookiesForPlatform(platformID)
    }

    public func anonymousCookies(platformID: String) async -> [HTTPCookie] {
        guard let page = Self.visitorPages[platformID] else { return [] }
        // A visit that just failed to help is not repeated for every open.
        if let last = lastVisit[platformID], Date().timeIntervalSince(last) < 120 { return await storedCookies(platformID: platformID) }
        lastVisit[platformID] = Date()
        await InvisibleVisit.run(page, in: dataStore(for: platformID), timeout: 8, settle: 1.5)
        return await storedCookies(platformID: platformID)
    }
}

/// Loads a page in a web view that has no window (nothing is shown), waits for it to finish and for its
/// scripts to set cookies, then drops it. Bounded by `timeout`.
@MainActor
final class InvisibleVisit: NSObject, WKNavigationDelegate {
    private var continuation: CheckedContinuation<Void, Never>?
    private var webView: WKWebView?

    static func run(_ page: URL, in store: WKWebsiteDataStore, timeout: TimeInterval, settle: TimeInterval) async {
        let visit = InvisibleVisit()
        await visit.load(page, in: store, timeout: timeout, settle: settle)
    }

    private func load(_ page: URL, in store: WKWebsiteDataStore, timeout: TimeInterval, settle: TimeInterval) async {
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = store
        configuration.mediaTypesRequiringUserActionForPlayback = .all
        let view = WKWebView(frame: .zero, configuration: configuration)
        view.navigationDelegate = self
        webView = view
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            self.continuation = continuation
            view.load(URLRequest(url: page))
            Task { @MainActor [weak self] in
                try? await Task.sleep(nanoseconds: UInt64(timeout * 1_000_000_000))
                self?.finish()
            }
        }
        // Scripts on the front page register the visitor after the document has loaded.
        if settle > 0 { try? await Task.sleep(nanoseconds: UInt64(settle * 1_000_000_000)) }
        view.stopLoading(); view.navigationDelegate = nil; webView = nil
    }

    private func finish() { let pending = continuation; continuation = nil; pending?.resume() }
    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) { finish() }
    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) { finish() }
    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) { finish() }
}
