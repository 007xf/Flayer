import Foundation
import WebKit

public enum DouyinWebDanmakuFailure: String, Error, Sendable {
    case requiresPresentationHost
}

public struct DouyinWebDanmakuDiagnostics: Sendable {
    public var failure:DouyinWebDanmakuFailure?
    public var instrumentationInstalled = false
    public var openedSockets = 0
    public var closedSockets = 0
    public var decodeFailures = 0
    public var droppedFrames = 0
    public var webViewReleased = false
    public var remainingSocketsAtClose: Int?
    public var blockedMediaAttempts = 0
    public var pageReadyState = "unknown"
    public var pageHTTPStatus = 0
    public var createdWebSockets = 0
    public var createdWorkers = 0
    public var createdSharedWorkers = 0
    public var pageScriptErrors = 0
    public var challengeDetected = false
    public var loginPageDetected = false
    public var pageHidden = true
    public var scriptCount = 0
    public var policyErrors = 0
    public var pageErrorType = "none"
    public var bodyCharacterCount = 0
    public var offlinePageDetected = false
    public var regionBlockedPageDetected = false
    public var payloadTypeMask = 0
    public var nonemptyPayloads = 0
    public var webcastEnvelopes = 0
    public var chatEnvelopes = 0
    public var likeEnvelopes = 0
    public var memberEnvelopes = 0
    public var otherEnvelopes = 0
}

/// Optional first-party UI host. Claude can attach this isolated, media-disabled
/// view to Flayer's own browsing surface when a site requires visible layout.
@MainActor public protocol DouyinWebDanmakuPresentationHost: AnyObject {
    func attachDanmakuWebView(_ view:WKWebView)
    func detachDanmakuWebView(_ view:WKWebView)
}

/// Dedicated ephemeral first-party browsing context. No system browser profile,
/// signature URL, raw WebSocket frame or chat text is persisted.
public final class DouyinWebDanmakuConnector: LiveDanmakuConnector, @unchecked Sendable {
    private let lifecycle: DouyinWebDanmakuLifecycle
    public init(room:LiveRoomInfo,session:LiveHTTPSession = .init(),presentationHost:(any DouyinWebDanmakuPresentationHost)? = nil) { lifecycle = .init(room:room,http:session,presentationHost:presentationHost) }
    public func stream() -> AsyncStream<FlayerDanmakuItem> {
        AsyncStream(bufferingPolicy:.bufferingNewest(256)) { continuation in
            let task = Task { await self.lifecycle.run(continuation) }
            continuation.onTermination = { _ in task.cancel(); Task { await self.lifecycle.close() } }
        }
    }
    public func close() async { await lifecycle.close() }
    public func status() async -> LiveDanmakuStatus { await lifecycle.status }
    public func diagnostics() async -> DouyinWebDanmakuDiagnostics { await lifecycle.snapshot() }
}

private enum DouyinPageEvent: Sendable {
    case installed, opened, socketClosed, frame(Data), failed
}
private actor DouyinWebDanmakuLifecycle {
    let room:LiveRoomInfo, http:LiveHTTPSession
    let presentationHost:(any DouyinWebDanmakuPresentationHost)?
    var status = LiveDanmakuStatus(), diagnostics = DouyinWebDanmakuDiagnostics()
    var closed = false, active = false
    var page:DouyinDanmakuPage?
    var timeout:Task<Void,Never>?
    var seen = Set<String>(), order:[String] = []
    init(room:LiveRoomInfo,http:LiveHTTPSession,presentationHost:(any DouyinWebDanmakuPresentationHost)?) { self.room = room; self.http = http; self.presentationHost = presentationHost }
    func snapshot() async -> DouyinWebDanmakuDiagnostics {
        if let page {
            let next = await page.snapshot(diagnostics)
            // Actor reentrancy must not overwrite packet counters received while
            // WebKit was evaluating the page-only snapshot.
            diagnostics.pageHTTPStatus = next.pageHTTPStatus; diagnostics.droppedFrames = next.droppedFrames
            diagnostics.pageReadyState = next.pageReadyState; diagnostics.createdWebSockets = next.createdWebSockets
            diagnostics.createdWorkers = next.createdWorkers; diagnostics.createdSharedWorkers = next.createdSharedWorkers
            diagnostics.pageScriptErrors = next.pageScriptErrors; diagnostics.challengeDetected = next.challengeDetected
            diagnostics.loginPageDetected = next.loginPageDetected; diagnostics.pageHidden = next.pageHidden
            diagnostics.scriptCount = next.scriptCount; diagnostics.policyErrors = next.policyErrors
            diagnostics.bodyCharacterCount = next.bodyCharacterCount; diagnostics.offlinePageDetected = next.offlinePageDetected
            diagnostics.regionBlockedPageDetected = next.regionBlockedPageDetected; diagnostics.pageErrorType = next.pageErrorType
        }
        return diagnostics
    }
    func close() async {
        guard !closed else { return }
        closed = true; status.state = .closed; timeout?.cancel(); timeout = nil
        if let page {
            _ = await snapshot()
            let result = await page.shutdown()
            diagnostics.remainingSocketsAtClose = result.0
            diagnostics.blockedMediaAttempts = result.1
            diagnostics.webViewReleased = true
        }
        page = nil
    }
    func run(_ continuation:AsyncStream<FlayerDanmakuItem>.Continuation) async {
        guard !closed, !active else { continuation.finish(); return }
        active = true; status.state = .connecting
        defer { active = false; continuation.finish() }
        do {
            guard presentationHost != nil else {
                diagnostics.failure = .requiresPresentationHost
                throw DouyinWebDanmakuFailure.requiresPresentationHost
            }
            let url = try LiveURLPolicy.validatedURL(room.pageURL.absoluteString)
            guard Self.allowedHost(url.host), url.scheme == "https" else { throw NativeLiveError(.livePlatformChanged,FL("抖音弹幕仅接受平台公开 HTTPS 房间")) }
            let cookies = await http.store.cookiesForPlatform("douyin").filter { Self.allowedHost($0.domain.trimmingCharacters(in:CharacterSet(charactersIn:"."))) }
            let page = await DouyinDanmakuPage(presentationHost:presentationHost)
            guard !closed, !Task.isCancelled else { _ = await page.shutdown(); return }
            self.page = page
            let events = try await page.start(url:url,cookies:cookies)
            if closed { _ = await page.shutdown(); return }
            timeout = Task { try? await Task.sleep(nanoseconds:75_000_000_000); if !Task.isCancelled { await self.expire() } }
            for await event in events {
                if closed || Task.isCancelled { break }
                switch event {
                case .installed: diagnostics.instrumentationInstalled = true
                case .opened: diagnostics.openedSockets += 1; status.state = .connected
                case .socketClosed: diagnostics.closedSockets += 1
                case .failed: status.lastErrorCategory = .network; status.state = .failed
                case .frame(let data):
                    status.receivedPackets += 1
                    do {
                        let frame = try DouyinDanmakuProtocol.inspect(data)
                        let summary = frame.summary
                        diagnostics.payloadTypeMask |= summary.payloadTypeMask
                        diagnostics.nonemptyPayloads += summary.nonemptyPayload
                        diagnostics.webcastEnvelopes += summary.envelopes; diagnostics.chatEnvelopes += summary.chats
                        diagnostics.likeEnvelopes += summary.likes; diagnostics.memberEnvelopes += summary.members; diagnostics.otherEnvelopes += summary.other
                        for item in frame.items {
                            guard seen.insert(item.id).inserted else { continue }
                            order.append(item.id); if order.count > 4096 { seen.remove(order.removeFirst()) }
                            status.receivedMessages += 1; continuation.yield(item)
                        }
                    } catch { diagnostics.decodeFailures += 1 }
                }
            }
        } catch { if !closed { status.lastErrorCategory = (error as? DouyinWebDanmakuFailure) == .requiresPresentationHost ? .liveDependencyMissing:((error as? NativeLiveError)?.category ?? .network); status.state = .failed } }
        await close()
    }
    private func expire() async {
        guard !closed, status.receivedPackets == 0 else { return }
        _ = await snapshot()
        status.lastErrorCategory = diagnostics.regionBlockedPageDetected ? .liveRegionBlocked:diagnostics.offlinePageDetected ? .liveOffline:(diagnostics.loginPageDetected || diagnostics.challengeDetected ? .liveLoginRequired:.livePlatformChanged)
        await close()
    }
    nonisolated static func allowedHost(_ host:String?) -> Bool {
        guard let host = host?.lowercased() else { return false }
        return host == "douyin.com" || host.hasSuffix(".douyin.com")
    }
}

@MainActor
private final class DouyinDanmakuPage: NSObject, WKScriptMessageHandler, WKNavigationDelegate, WKUIDelegate {
    private var view:WKWebView?
    private var continuation:AsyncStream<DouyinPageEvent>.Continuation?
    private var stopped = false
    private var httpStatus = 0
    private var droppedFrames = 0
    private weak var presentationHost:(any DouyinWebDanmakuPresentationHost)?
    init(presentationHost:(any DouyinWebDanmakuPresentationHost)?) { self.presentationHost = presentationHost; super.init() }
    func start(url:URL,cookies:[HTTPCookie]) async throws -> AsyncStream<DouyinPageEvent> {
        let stream = AsyncStream<DouyinPageEvent>(bufferingPolicy:.bufferingNewest(8)) { self.continuation = $0 }
        let content = WKUserContentController()
        content.add(self,name:"flayerDanmaku")
        content.addUserScript(WKUserScript(source:DouyinWebDanmakuScript.source,injectionTime:.atDocumentStart,forMainFrameOnly:false))
        let rules:WKContentRuleList = try await withCheckedThrowingContinuation { completion in
            WKContentRuleListStore.default().compileContentRuleList(forIdentifier:"FlayerDanmakuMediaIsolation1",encodedContentRuleList:DouyinWebDanmakuScript.mediaRules) { rules,error in
                if let rules { completion.resume(returning:rules) } else { completion.resume(throwing:error ?? NativeLiveError(.network,FL("无法隔离弹幕网页媒体"))) }
            }
        }
        content.add(rules)
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .nonPersistent()
        configuration.userContentController = content
        configuration.mediaTypesRequiringUserActionForPlayback = .all
        configuration.allowsAirPlayForMediaPlayback = false
        configuration.preferences.javaScriptCanOpenWindowsAutomatically = false
        for cookie in cookies { await configuration.websiteDataStore.httpCookieStore.setCookie(cookie) }
        guard !stopped else { throw CancellationError() }
        let webView = WKWebView(frame:CGRect(x:0,y:0,width:1024,height:768),configuration:configuration)
        webView.navigationDelegate = self; webView.uiDelegate = self
        // Keep the actual WebKit user agent; Chrome-only feature paths can fail.
        webView.customUserAgent = nil
        view = webView
        await webView.setAllMediaPlaybackSuspended(true)
        guard !stopped, !Task.isCancelled, view === webView else { throw CancellationError() }
        guard let presentationHost else { throw DouyinWebDanmakuFailure.requiresPresentationHost }
        presentationHost.attachDanmakuWebView(webView)
        webView.load(URLRequest(url:url))
        return stream
    }
    func snapshot(_ current:DouyinWebDanmakuDiagnostics) async -> DouyinWebDanmakuDiagnostics {
        var result = current; result.pageHTTPStatus = httpStatus; result.droppedFrames = droppedFrames
        guard let view, !stopped else { return result }
        let raw = await evaluate("window.__flayerDanmakuInspect ? window.__flayerDanmakuInspect() : null",asynchronous:false)
        guard let values = raw as? [String:Any] else { return result }
        let ready = values["ready"] as? String ?? "unknown"
        result.pageReadyState = ["loading","interactive","complete"].contains(ready) ? ready:"unknown"
        result.createdWebSockets = values["sockets"] as? Int ?? 0
        result.createdWorkers = values["workers"] as? Int ?? 0
        result.createdSharedWorkers = values["sharedWorkers"] as? Int ?? 0
        result.pageScriptErrors = values["scriptErrors"] as? Int ?? 0
        result.challengeDetected = values["challenge"] as? Bool ?? false
        result.loginPageDetected = values["login"] as? Bool ?? false
        result.pageHidden = values["hidden"] as? Bool ?? true
        result.scriptCount = values["scripts"] as? Int ?? 0
        result.policyErrors = values["policyErrors"] as? Int ?? 0
        result.bodyCharacterCount = values["bodyLength"] as? Int ?? 0
        result.offlinePageDetected = values["offline"] as? Bool ?? false
        result.regionBlockedPageDetected = values["region"] as? Bool ?? false
        let kind = values["lastErrorType"] as? String ?? "none"
        result.pageErrorType = ["none","other","TypeError","ReferenceError","SyntaxError","SecurityError","NotAllowedError","AbortError"].contains(kind) ? kind:"other"
        return result
    }
    func shutdown() async -> (Int?,Int) {
        guard !stopped else { return (nil,0) }
        stopped = true
        var remaining:Int?, blocked = 0
        if let view {
            let result = await evaluate("return window.__flayerDanmakuClose ? await window.__flayerDanmakuClose() : {remaining:0,blockedMedia:0}",asynchronous:true)
            if let result = result as? [String:Any] { remaining = result["remaining"] as? Int; blocked = result["blockedMedia"] as? Int ?? 0 }
            view.stopLoading()
            presentationHost?.detachDanmakuWebView(view)
            view.configuration.userContentController.removeScriptMessageHandler(forName:"flayerDanmaku")
            view.configuration.userContentController.removeAllUserScripts()
            view.navigationDelegate = nil; view.uiDelegate = nil
            view.loadHTMLString("",baseURL:nil)
        }
        view = nil; continuation?.finish(); continuation = nil
        return (remaining,blocked)
    }
    private func evaluate(_ source:String,asynchronous:Bool) async -> Any? {
        guard let view else { return nil }
        let gate = DouyinScriptResult()
        return await withCheckedContinuation { completion in
            gate.continuation = completion
            gate.timeout = Task {
                try? await Task.sleep(nanoseconds:2_000_000_000)
                if !Task.isCancelled { gate.finish(nil) }
            }
            if asynchronous {
                view.callAsyncJavaScript(source,arguments:[:],in:nil,in:.page) { result in gate.finish(try? result.get()) }
            } else {
                view.evaluateJavaScript(source) { value,_ in gate.finish(value) }
            }
        }
    }
    func userContentController(_ userContentController:WKUserContentController,didReceive message:WKScriptMessage) {
        guard !stopped, DouyinWebDanmakuLifecycle.allowedHost(message.frameInfo.request.url?.host),
              let body = message.body as? [String:Any], let kind = body["kind"] as? String else { return }
        switch kind {
        case "installed": continuation?.yield(.installed)
        case "open": continuation?.yield(.opened)
        case "socketClosed": continuation?.yield(.socketClosed)
        case "frame":
            guard let text = body["data"] as? String, text.utf8.count <= 5_592_408,
                  let data = Data(base64Encoded:text), data.count <= 4 * 1024 * 1024 else { return }
            if case .dropped = continuation?.yield(.frame(data)) { droppedFrames += 1 }
        default: break
        }
    }
    func webView(_ webView:WKWebView,decidePolicyFor navigationAction:WKNavigationAction,decisionHandler:@escaping (WKNavigationActionPolicy)->Void) {
        let allowed = !stopped && !navigationAction.shouldPerformDownload && DouyinWebDanmakuLifecycle.allowedHost(navigationAction.request.url?.host) && navigationAction.request.url?.scheme == "https"
        decisionHandler(allowed ? .allow:.cancel)
    }
    func webView(_ webView:WKWebView,decidePolicyFor navigationResponse:WKNavigationResponse,decisionHandler:@escaping (WKNavigationResponsePolicy)->Void) {
        if navigationResponse.isForMainFrame { httpStatus = (navigationResponse.response as? HTTPURLResponse)?.statusCode ?? 0 }
        decisionHandler(navigationResponse.canShowMIMEType && navigationResponse.response.mimeType?.lowercased() == "text/html" ? .allow:.cancel)
    }
    func webView(_ webView:WKWebView,didFail navigation:WKNavigation!,withError error:Error) { if !stopped { continuation?.yield(.failed) } }
    func webView(_ webView:WKWebView,didFailProvisionalNavigation navigation:WKNavigation!,withError error:Error) { if !stopped { continuation?.yield(.failed) } }
    func webViewWebContentProcessDidTerminate(_ webView:WKWebView) { if !stopped { continuation?.yield(.failed); continuation?.finish() } }
    func webView(_ webView:WKWebView,createWebViewWith configuration:WKWebViewConfiguration,for navigationAction:WKNavigationAction,windowFeatures:WKWindowFeatures)->WKWebView? { nil }
    func webView(_ webView:WKWebView,requestMediaCapturePermissionFor origin:WKSecurityOrigin,initiatedByFrame frame:WKFrameInfo,type:WKMediaCaptureType,decisionHandler:@escaping (WKPermissionDecision)->Void) { decisionHandler(.deny) }
    func webView(_ webView:WKWebView,runOpenPanelWith parameters:WKOpenPanelParameters,initiatedByFrame frame:WKFrameInfo,completionHandler:@escaping ([URL]?)->Void) { completionHandler(nil) }
    func webView(_ webView:WKWebView,runJavaScriptAlertPanelWithMessage message:String,initiatedByFrame frame:WKFrameInfo,completionHandler:@escaping ()->Void) { completionHandler() }
    func webView(_ webView:WKWebView,runJavaScriptConfirmPanelWithMessage message:String,initiatedByFrame frame:WKFrameInfo,completionHandler:@escaping (Bool)->Void) { completionHandler(false) }
    func webView(_ webView:WKWebView,runJavaScriptTextInputPanelWithPrompt prompt:String,defaultText:String?,initiatedByFrame frame:WKFrameInfo,completionHandler:@escaping (String?)->Void) { completionHandler(nil) }
}

@MainActor private final class DouyinScriptResult {
    var continuation:CheckedContinuation<Any?,Never>?
    var timeout:Task<Void,Never>?
    func finish(_ value:Any?) {
        guard let continuation else { return }
        self.continuation = nil; timeout?.cancel(); timeout = nil
        continuation.resume(returning:value)
    }
}
