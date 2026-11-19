import Foundation
import Testing
import AppKit
import WebKit
@testable import Flayer

@Suite("Douyin native Webcast decoding")
struct DouyinDanmakuTests {
    @Test func independentGzipPushFramePreservesTextIDAndTimestamp() throws {
        let fixture = Data(base64Encoded:"EAkqFQoNY29tcHJlc3NfdHlwZRIEZ3ppcDoDbXNnQlEfiwgAAAAAAAL/AToAxf8KOAoSV2ViY2FzdENoYXRNZXNzYWdlEh8KCRDBAiCA4s+qBhoS5oqW6Z+z5aS55YW35by55bmVGMECChwlpjoAAAA=")!
        let items = try DouyinDanmakuProtocol.decode(fixture)
        #expect(items.count == 1)
        let summary = try DouyinDanmakuProtocol.summarize(fixture)
        #expect(summary.chats == 1 && summary.envelopes == 1 && summary.payloadTypeMask == 1 && summary.nonemptyPayload == 1)
        #expect(items.first?.id == "douyin.321")
        #expect(items.first?.text == "抖音夹具弹幕")
        #expect(items.first?.time == 1700000000)
    }
    @Test func plainFrameUnknownMessagesAndBounds() throws {
        let chat = field(3,Data("plain".utf8))
        let message = field(1,Data("WebcastChatMessage".utf8)) + field(2,chat) + Data([24,123])
        let frame = field(7,Data("msg".utf8)) + field(8,field(1,message))
        #expect(try DouyinDanmakuProtocol.decode(frame).first?.text == "plain")
        let other = field(8,field(1,field(1,Data("WebcastGiftMessage".utf8)) + field(2,chat)))
        #expect(try DouyinDanmakuProtocol.decode(other).isEmpty)
        for invalid in [Data([0]),Data([66,255]),Data(repeating:255,count:11),Data(repeating:0,count:4194305)] {
            #expect(throws:NativeLiveError.self) { try DouyinDanmakuProtocol.decode(invalid) }
        }
        let gzipBomb = Data(base64Encoded:"H4sIAAAAAAAC/+3BMQEAAADCoPVPbQwfoAAAAAAAAAAAAAAAAAAAAIC3AYbSVKsAQAAA")!
        let oversized = field(8,Data(repeating:1,count:1200))
        #expect(throws:NativeLiveError.self) { try DouyinDanmakuProtocol.decode(oversized,maximumExpandedBytes:1024) }
        #expect(throws:NativeLiveError.self) { try DouyinDanmakuProtocol.decode(field(8,gzipBomb),maximumExpandedBytes:1024) }
    }
    @Test func closeBeforeStartDoesNotCreateWebView() async {
        let room = LiveRoomInfo(platform:LivePlatformMatcher.info("douyin"),roomID:"208823316033",pageURL:URL(string:"https://live.douyin.com/208823316033")!,title:"")
        let source = DouyinWebDanmakuConnector(room:room)
        await source.close()
        for await _ in source.stream() { Issue.record("Unexpected message after close") }
        #expect((await source.status()).state == .closed)
    }
    @Test func absentPresentationHostReturnsTypedRequirementWithoutWebKit() async {
        let room = LiveRoomInfo(platform:LivePlatformMatcher.info("douyin"),roomID:"fixture",pageURL:URL(string:"https://live.douyin.com/123")!,title:"")
        let source = DouyinWebDanmakuConnector(room:room)
        for await _ in source.stream() { Issue.record("Hostless connector must not produce messages") }
        let diagnostics = await source.diagnostics()
        #expect(diagnostics.failure == .requiresPresentationHost)
        #expect(diagnostics.instrumentationInstalled == false)
        #expect((await source.status()).lastErrorCategory == .liveDependencyMissing)
    }
    private func field(_ id:UInt8,_ data:Data)->Data {
        var size = data.count, encoded = Data([id << 3 | 2])
        repeat { let part = UInt8(size & 127); size >>= 7; encoded.append(part | (size == 0 ? 0:128)) } while size > 0
        return encoded + data
    }
}

@Suite("Douyin isolated WebKit danmaku acceptance", .serialized)
struct DouyinWebDanmakuOnlineTests {
    @Test(.enabled(if:ProcessInfo.processInfo.environment["FLAYER_DOUYIN_WEB_DANMAKU_SMOKE"] == "1"),.timeLimit(.minutes(2)))
    @MainActor func realPageMessagesAndSessionCleanup() async throws {
        let url = try LiveURLPolicy.validatedURL(ProcessInfo.processInfo.environment["FLAYER_DOUYIN_WEB_DANMAKU_ROOM"] ?? "https://live.douyin.com/208823316033")
        let http = LiveHTTPSession(store:LiveSessionStore())
        let adapter = DouyinLiveAdapter()
        let match = try #require(adapter.match(url))
        let room = try await adapter.resolveRoom(match,session:http)
        print("DOUYIN_PUBLIC_ROOM id=\(room.roomID) nativeLive=\(room.isLive.map(String.init) ?? "unknown")")
        let visible = ProcessInfo.processInfo.environment["FLAYER_DOUYIN_WEB_DANMAKU_VISIBLE"] == "1"
        let host:DouyinAcceptanceWindow? = visible ? DouyinAcceptanceWindow():nil
        let source = DouyinWebDanmakuConnector(room:room,session:http,presentationHost:host)
        print("DOUYIN_WEB_PRESENTATION requestedHost=\(visible) userAgent=WebKitDefault")
        let counts = DouyinMessageCounts()
        let consumer = Task { for await item in source.stream() { await counts.add(item.id) } }
        let seconds = min(90,max(10,Int(ProcessInfo.processInfo.environment["FLAYER_DOUYIN_WEB_DANMAKU_SECONDS"] ?? "60") ?? 60))
        for second in 0..<seconds {
            try await Task.sleep(nanoseconds:1_000_000_000)
            if (await source.status()).state == .closed { break }
            if second % 15 == 0 {
                let s = await source.status(), d = await source.diagnostics()
                if let window = host?.window { print("DOUYIN_HOST ordered=\(window.isVisible) active=\(NSApplication.shared.isActive) occlusion=\(window.occlusionState.rawValue)") }
                print("DOUYIN_WEB elapsed=\(second+1) state=\(s.state.rawValue) installed=\(d.instrumentationInstalled) sockets=\(d.openedSockets) packets=\(s.receivedPackets) messages=\(s.receivedMessages) decodeFailures=\(d.decodeFailures) ready=\(d.pageReadyState) http=\(d.pageHTTPStatus) createdWS=\(d.createdWebSockets) workers=\(d.createdWorkers) sharedWorkers=\(d.createdSharedWorkers) scriptErrors=\(d.pageScriptErrors) challenge=\(d.challengeDetected) login=\(d.loginPageDetected) hidden=\(d.pageHidden) scripts=\(d.scriptCount) bodyCharacters=\(d.bodyCharacterCount) csp=\(d.policyErrors) errorType=\(d.pageErrorType) offline=\(d.offlinePageDetected) regionBlocked=\(d.regionBlockedPageDetected) payloadMask=\(d.payloadTypeMask) nonemptyPayloads=\(d.nonemptyPayloads) envelopes=\(d.webcastEnvelopes) chats=\(d.chatEnvelopes) likes=\(d.likeEnvelopes) members=\(d.memberEnvelopes) other=\(d.otherEnvelopes)")
                fflush(stdout)
            }
        }
        await source.close(); await consumer.value
        let before = await source.status(), d = await source.diagnostics(), result = await counts.result()
        try await Task.sleep(nanoseconds:2_000_000_000)
        let after = await source.status()
        print("DOUYIN_WEB_FINAL state=\(after.state.rawValue) packets=\(after.receivedPackets) messages=\(after.receivedMessages) unique=\(result.0) duplicate=\(result.1) released=\(d.webViewReleased) remainingSockets=\(d.remainingSocketsAtClose.map(String.init) ?? "unknown") blockedMedia=\(d.blockedMediaAttempts) error=\(after.lastErrorCategory?.rawValue ?? "none")")
        #expect(after.receivedMessages > 0 && result.0 > 0)
        #expect(result.1 == 0 && d.decodeFailures == 0)
        #expect(d.webViewReleased && d.remainingSocketsAtClose == 0)
        #expect(after.receivedPackets == before.receivedPackets && after.state == .closed)
        #expect(after.lastErrorCategory == nil)
        #expect(host?.window == nil)
        #expect(host?.lastAttachedView == nil)
    }
}
private actor DouyinMessageCounts {
    var ids = Set<String>(), duplicates = 0
    func add(_ id:String) { if !ids.insert(id).inserted { duplicates += 1 } }
    func result()->(Int,Int) { (ids.count,duplicates) }
}

@MainActor private final class DouyinAcceptanceWindow: DouyinWebDanmakuPresentationHost {
    var window:NSWindow?
    weak var lastAttachedView:WKWebView?
    func attachDanmakuWebView(_ view:WKWebView) {
        _ = NSApplication.shared
        let window = NSWindow(contentRect:NSRect(x:100,y:100,width:1000,height:700),styleMask:[.titled,.closable],backing:.buffered,defer:false)
        window.title = "Flayer 抖音弹幕隔离验收（媒体已禁止）"
        window.contentView = view; lastAttachedView = view
        self.window = window; window.orderFront(nil)
    }
    func detachDanmakuWebView(_ view:WKWebView) {
        window?.orderOut(nil); window?.contentView = nil; window = nil
    }
}

@Suite("Douyin local WebKit isolation acceptance",.serialized)
struct DouyinWebIsolationTests {
    @Test(.enabled(if:ProcessInfo.processInfo.environment["FLAYER_DOUYIN_WEB_ISOLATION_SMOKE"] == "1"),.timeLimit(.minutes(1)))
    @MainActor func actualMediaAndCaptureCallsAreDeniedWithoutNetwork() async throws {
        let messages = DouyinIsolationMessages()
        let content = WKUserContentController(); content.add(messages,name:"flayerDanmaku")
        content.addUserScript(WKUserScript(source:DouyinWebDanmakuScript.source,injectionTime:.atDocumentStart,forMainFrameOnly:false))
        let rules:WKContentRuleList = try await withCheckedThrowingContinuation { continuation in
            WKContentRuleListStore.default().compileContentRuleList(forIdentifier:"FlayerDanmakuIsolationTest1",encodedContentRuleList:DouyinWebDanmakuScript.mediaRules) { rules,error in
                if let rules { continuation.resume(returning:rules) } else { continuation.resume(throwing:error!) }
            }
        }
        content.add(rules)
        let configuration = WKWebViewConfiguration(); configuration.websiteDataStore = .nonPersistent()
        configuration.userContentController = content; configuration.mediaTypesRequiringUserActionForPlayback = .all
        let view = WKWebView(frame:CGRect(x:0,y:0,width:300,height:200),configuration:configuration)
        await view.setAllMediaPlaybackSuspended(true)
        view.loadHTMLString("<html><body>Local isolation fixture</body></html>",baseURL:URL(string:"https://live.douyin.com/"))
        for _ in 0..<100 {
            if messages.installed { break }
            try await Task.sleep(nanoseconds:50_000_000)
        }
        #expect(messages.installed)
        let raw:Any = try await withCheckedThrowingContinuation { continuation in
            view.callAsyncJavaScript(#"""
              const video = document.createElement('video'); document.body.append(video);
              let blocked = false, capture = false;
              try { await video.play(); } catch (_) { blocked = true; }
              try { await navigator.mediaDevices.getUserMedia({audio:true}); } catch (_) { capture = true; }
              const close = await window.__flayerDanmakuClose();
              return {blocked, capture, muted:video.muted, paused:video.paused, remaining:close.remaining};
            """#,arguments:[:],in:nil,in:.page) { result in continuation.resume(with:result) }
        }
        let result = try #require(raw as? [String:Any])
        #expect(result["blocked"] as? Bool == true)
        #expect(result["capture"] as? Bool == true)
        #expect(result["muted"] as? Bool == true)
        #expect(result["paused"] as? Bool == true)
        #expect(result["remaining"] as? Int == 0)
        content.removeScriptMessageHandler(forName:"flayerDanmaku"); content.removeAllUserScripts(); view.stopLoading()
        print("DOUYIN_LOCAL_ISOLATION playDenied=true captureDenied=true muted=true paused=true remainingSockets=0")
    }
}
@MainActor private final class DouyinIsolationMessages:NSObject,WKScriptMessageHandler {
    var installed = false
    func userContentController(_ userContentController:WKUserContentController,didReceive message:WKScriptMessage) {
        if (message.body as? [String:Any])?["kind"] as? String == "installed" { installed = true }
    }
}
