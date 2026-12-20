import Foundation
import Testing
@testable import Flayer

/// Shared share-sentence fixtures with invented ids.
private enum Share {
    static let bilibiliVideo = "【示例视频的标题-哔哩哔哩】 https://www.bilibili.com/video/BV1Ab4y1c7De/?p=2&share_source=copy_web&vd_source=0123456789abcdef"
    static let bilibiliVideoClean = "https://www.bilibili.com/video/BV1Ab4y1c7De/?p=2"
    static let bilibiliLive = "【示例直播间】 https://live.bilibili.com/1234567?broadcast_type=0&share_source=copy_link 快来看"
    static let douyin = "4.64 复制打开抖音，看看【示例用户的作品】示例标题 #话题 https://v.douyin.com/AbCdEfG/ aBc:/ 05/12 g@p.Ee"
    static let douyinClean = "https://v.douyin.com/AbCdEfG/"
}

@Suite("Entry points take their address from the extractor")
struct LinkEntryPointTests {
    private static let sourceRoot = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        .appendingPathComponent("Sources/Flayer")

    // MARK: Open-URL sheet, command palette text and dropped text (all go through FlayerSession.openText)

    @MainActor @Test func typedPastedAndDroppedTextOpensTheAddressInIt() throws {
        for (text, clean) in [(Share.bilibiliVideo, Share.bilibiliVideoClean), (Share.douyin, Share.douyinClean)] {
            guard case .open(let request) = FlayerSession.textOpening(for: text), case .url(let url) = request.source else {
                Issue.record("\(text) should open its address"); continue
            }
            #expect(url.absoluteString == clean)
        }
        // A path or another scheme is opened as before.
        guard case .open(let path) = FlayerSession.textOpening(for: "/fixture/My Movies/a b.mp4"), case .text(let pathText) = path.source else {
            Issue.record("a path opens as text"); return
        }
        #expect(pathText == "/fixture/My Movies/a b.mp4")
        guard case .open(let stream) = FlayerSession.textOpening(for: "rtsp://camera.example.com/stream"), case .text = stream.source else {
            Issue.record("rtsp opens as text"); return
        }
        // Nothing to open: a message, not a missing-file error.
        guard case .refuse(let message) = FlayerSession.textOpening(for: "只是几个字") else { Issue.record("no address"); return }
        #expect(message == LiveResolverError.noAddress.localizedDescription && !message.contains("直播"))
        guard case .refuse = FlayerSession.textOpening(for: "http://192.168.1.2/a") else { Issue.record("private host"); return }
        guard case .ignore = FlayerSession.textOpening(for: "   ") else { Issue.record("blank"); return }
    }

    // MARK: Live sheet, live browser address bar

    @Test func theLiveBrowserAddressBarTakesTheAddressOutOfASharedSentence() throws {
        let registry = LiveSiteRegistry.standard
        let detect: (URL) -> FlayerLivePlatformMatch? = { registry.detect($0) }
        guard case .playNative(let match) = LiveBrowserAddress.resolve(Share.bilibiliLive, detect: detect) else { Issue.record("live room"); return }
        #expect(match.platform.id == "bilibili" && match.roomID == "1234567")
        #expect(LiveBrowserAddress.resolve(Share.bilibiliVideo, detect: detect) == .load(URL(string: Share.bilibiliVideoClean)!))
        #expect(LiveBrowserAddress.resolve(Share.douyin, detect: detect) == .load(URL(string: Share.douyinClean)!))
        #expect(LiveBrowserAddress.resolve("很多字 没有网址", detect: detect) == .platformSearch("很多字 没有网址"))
        #expect(LiveBrowserAddress.resolve("http://127.0.0.1/x", detect: detect) == .invalid)
    }

    @Test func theLiveSheetAndItsBrowserButtonUseTheExtractor() throws {
        let sheet = try String(contentsOf: Self.sourceRoot.appendingPathComponent("Flayer/Overlays/OverlayHostView.swift"), encoding: .utf8)
        let live = String(sheet[sheet.range(of: "struct LiveOpenSheet")!.lowerBound...])
        #expect(live.components(separatedBy: "LinkExtractor").count - 1 >= 3, "match, browse button and submit")
        #expect(!live.contains("URL(string: ui.pendingURLText") && !live.contains("URL(string: text)"))
    }

    // MARK: Clipboard

    @MainActor @Test func clipboardTextGivesItsAddress() {
        #expect(FlayerSession.prefillAddress(from: Share.bilibiliVideo) == Share.bilibiliVideoClean)
        #expect(FlayerSession.prefillAddress(from: Share.douyin) == Share.douyinClean)
        #expect(FlayerSession.prefillAddress(from: "just words") == "")
        #expect(FlayerSession.prefillAddress(from: nil) == "")
        let registry = LiveSiteRegistry.standard
        #expect(FlayerSession.liveAddress(in: Share.bilibiliLive, detect: { registry.detect($0) }) == "https://live.bilibili.com/1234567?broadcast_type=0")
        #expect(FlayerSession.liveAddress(in: Share.bilibiliVideo, detect: { registry.detect($0) }) == nil, "A video page is not a live room")
        // /clipboard at launch: one entry per line, a sentence line gives its address.
        let lines = [Share.bilibiliVideo, "/fixture/a.mp4", "rtsp://camera.example.com/s", "没有地址的一行"].joined(separator: "\n")
        let urls = FlayerSession.clipboardURLs(from: lines)
        #expect(urls.map(\.absoluteString) == [Share.bilibiliVideoClean, "file:///fixture/a.mp4", "rtsp://camera.example.com/s"])
    }

    // MARK: flayer:// handler

    @Test func theFlayerLinkHandlerCleansTheAddressItCarries() throws {
        var components = URLComponents(string: "flayer://open")!
        components.queryItems = [URLQueryItem(name: "url", value: Share.bilibiliVideo)]
        let request = try FlayerURLRouter.request(for: components.url!)
        guard case .url(let url) = request.source else { Issue.record("url"); return }
        #expect(url.absoluteString == Share.bilibiliVideoClean)
        components.queryItems = [URLQueryItem(name: "url", value: "rtsp://camera.example.com/stream")]
        guard case .url(let stream) = try FlayerURLRouter.request(for: components.url!).source else { Issue.record("rtsp"); return }
        #expect(stream.absoluteString == "rtsp://camera.example.com/stream")
        components.queryItems = [URLQueryItem(name: "url", value: "http://localhost/a")]
        #expect(throws: FlayerError.self) { try FlayerURLRouter.request(for: components.url!) }
        let service = try String(contentsOf: Self.sourceRoot.appendingPathComponent("Core/FlayerExternalOpenService.swift"), encoding: .utf8)
        #expect(service.contains("FlayerURLRouter.target(of: text)"), "The pasteboard service shares the router's address rule")
    }

    // MARK: Command line and launch path

    @Test func aCommandLineArgumentWithASharedSentenceOpensItsAddress() {
        let options = CLIParser.parse(arguments: [Share.bilibiliVideo])
        #expect(options.directItems.map(\.absoluteString) == [Share.bilibiliVideoClean])
        #expect(CLIParser.parse(arguments: [Share.douyin]).directItems.map(\.absoluteString) == [Share.douyinClean])
        #expect(CLIParser.parse(arguments: ["https://example.invalid/b.m3u8"]).directItems.map(\.absoluteString) == ["https://example.invalid/b.m3u8"])
        #expect(CLIParser.parse(arguments: ["rtsp://camera.example.com/stream"]).directItems.map(\.absoluteString) == ["rtsp://camera.example.com/stream"])
    }

    // MARK: Command catalog (Open URL, Add URL), remote open and playlist paste

    @MainActor @Test func catalogOpenURLTakesTheAddressFromASharedSentence() {
        #expect(CommandCatalogRuntime.addressOrURL(from: Share.bilibiliVideo)?.absoluteString == Share.bilibiliVideoClean)
        #expect(CommandCatalogRuntime.addressOrURL(from: "rtsp://camera.example.com/stream")?.absoluteString == "rtsp://camera.example.com/stream")
        #expect(CommandCatalogRuntime.addressOrURL(from: "http://localhost/a") == nil)
        #expect(CommandCatalogRuntime.addressOrURL(from: "rtsp://camera.example.com/a\u{0}b") == nil)
        #expect(CommandCatalogRuntime.addressOrURL(from: "words only")?.scheme == nil, "No scheme: the caller refuses it")
        #expect(FlayerInputPrompts.hasAddress(Share.douyin) && FlayerInputPrompts.hasAddress("rtsp://camera.example.com/s") && !FlayerInputPrompts.hasAddress("words"))
    }

    // MARK: Entry points that are checked at the source

    /// The coordinator, the classic shell, the backend CLI and the playback session take their addresses through
    /// the extractor; the old parse-the-whole-text patterns must not come back.
    @Test func everyOtherPlaceThatTakesAnAddressFromTextCallsTheExtractor() throws {
        let files = ["Media/PlaybackCoordinator.swift", "App/AppState.swift", "CLI/BackendCLI.swift", "Media/FlayerPlaybackSession.swift",
                     "Core/CommandCatalogRuntime.swift", "Core/CommandCatalogRuntime+System.swift", "Flayer/Model/FlayerSession.swift",
                     "Flayer/Features/LiveBrowserWindow.swift", "CLI/CLIParser.swift", "Media/FlayerURLRouter.swift"]
        for file in files {
            let text = try String(contentsOf: Self.sourceRoot.appendingPathComponent(file), encoding: .utf8)
            #expect(text.contains("LinkExtractor") || text.contains("addressOrURL"), "\(file) must use LinkExtractor")
        }
        let coordinator = try String(contentsOf: Self.sourceRoot.appendingPathComponent("Media/PlaybackCoordinator.swift"), encoding: .utf8)
        #expect(coordinator.contains("case .text(let text): page = LinkExtractor.url(in: text)"), "The login recovery finds the page in text too")
    }

    @Test func theBackendCommandLineResolvesTheAddressInASharedSentence() throws {
        let cli = try String(contentsOf: Self.sourceRoot.appendingPathComponent("CLI/BackendCLI.swift"), encoding: .utf8)
        #expect(cli.contains("switch LinkExtractor.target(of: input)"))
    }
}
