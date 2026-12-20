import AppKit
import Foundation
import Testing
import WebKit
@testable import Flayer

/// Every place where text, an address or a file enters the app or the playlist, walked with each kind of recognised item that can
/// arrive there (a magnet link, a `.torrent` file, a share link with its extraction code on a line of its own or in the same line).
/// For each pair: the player received nothing, the playlist holds nothing recognised, and the hand-off got the item exactly once
/// (with the origin the entry point has). Rows marked `handsOff: false` are last lines of defence: they must keep the playlist clean
/// but cannot hand anything off by themselves.
@Suite("Hand-off entry points", .serialized)
@MainActor
struct HandoffEntryPointTests {
    static let hash = HandoffRoutingTests.hash
    static let link = HandoffRoutingTests.link
    static let share = "https://pan.quark.cn/s/a1b2c3d4e5f6"
    static let code = "ab12"

    enum Kind: String, CaseIterable { case magnet, torrent, share }

    // MARK: Rig

    @MainActor final class Rig {
        let folder: URL
        let coordinator: PlaybackCoordinator
        let session: FlayerSession
        let system = FakeHandoffSystem()
        let handoff: HandoffCoordinator
        let store: FlayerPreferencesStore
        let torrentFile: URL
        let controller = CatalogFixtureController()
        let runtime: CommandCatalogRuntime
        let catalogStore: PlaylistStore
        let catalogLibrary: MediaLibrary

        init(cloud: Bool = true) throws {
            folder = FileManager.default.temporaryDirectory.appendingPathComponent("Flayer-entry-" + UUID().uuidString)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            let c = PlaybackCoordinator(configuration: .init(softwareRendering: true, audioEnabled: false, persistHistory: false),
                                        playlist: PlaylistStore(fileURL: folder.appendingPathComponent("playlist.json")),
                                        library: MediaLibrary(databaseURL: folder.appendingPathComponent("library.sqlite")))
            coordinator = c
            system.handlers["magnet"] = [HandoffCoordinatorTests.qbit]
            system.handlers["torrent"] = [HandoffCoordinatorTests.qbit]
            if cloud { system.installed[HandoffCoordinatorTests.cloud.bundleIdentifier!] = HandoffCoordinatorTests.cloud }
            let targets = HandoffTargets(system: system, cloudHelperInstalled: { cloud }, prefersCloudByLanguage: { false })
            store = FlayerPreferencesStore(fileURL: folder.appendingPathComponent("preferences.json"))
            handoff = HandoffCoordinator(system: system, targets: targets, preferences: store)
            let s = FlayerSession(controller: c)
            s.handoff = handoff
            session = s
            torrentFile = folder.appendingPathComponent("时轨之门.torrent")
            try HandoffRoutingTests.torrentBytes.write(to: torrentFile)
            catalogStore = PlaylistStore(fileURL: folder.appendingPathComponent("catalog-playlist.json"))
            catalogLibrary = MediaLibrary(databaseURL: folder.appendingPathComponent("catalog-library.sqlite"))
            runtime = CommandCatalogRuntime(controller: controller, catalog: try CommandCatalog())
            runtime.playlistServices = .init(playlist: catalogStore, library: catalogLibrary, currentSource: { nil })
            let hand = handoff
            runtime.handoffHandler = { hand.submit($0, origin: .inApp) }
            runtime.handoffCloudAvailable = { HandoffRecogniser.mentionsShareHost($0) && hand.cloudAvailable }
        }

        func finish() async {
            runtime.shutdown()
            catalogLibrary.close()
            await coordinator.shutdown()
            coordinator.library.close()
            try? FileManager.default.removeItem(at: folder)
        }

        // What each kind looks like where text arrives, where addresses or files arrive, and as a command-line argument.
        func text(_ kind: Kind) -> String {
            switch kind {
            case .magnet: return "时轨之门 " + HandoffEntryPointTests.link + " 谢谢"
            case .torrent: return torrentFile.path
            case .share: return HandoffEntryPointTests.share + "\n提取码：" + HandoffEntryPointTests.code
            }
        }
        func urls(_ kind: Kind) -> [URL] {
            switch kind {
            case .magnet: return [URL(string: HandoffEntryPointTests.link)!]
            case .torrent: return [torrentFile]
            case .share: return [URL(string: HandoffEntryPointTests.share)!]
            }
        }
        func argument(_ kind: Kind) -> String {
            switch kind {
            case .magnet: return HandoffEntryPointTests.link
            case .torrent: return torrentFile.path
            case .share: return HandoffEntryPointTests.share + " 提取码：" + HandoffEntryPointTests.code
            }
        }
        func key(_ kind: Kind) -> String {
            switch kind {
            case .magnet: return "btih:" + HandoffEntryPointTests.hash
            case .torrent: return torrentFile.resolvingSymlinksInPath().path
            case .share: return "share:a1b2c3d4e5f6"
            }
        }

        // What the checks look at.
        var playerRequests: Int { (coordinator.lastOpenRequest == nil ? 0 : 1) + controller.requests.count }
        var playlistText: String {
            let items = coordinator.playlist.items + catalogStore.items
            return String(decoding: (try? JSONEncoder().encode(items)) ?? Data(), as: UTF8.self)
        }

        /// Everything the hand-off holds, in order, by answering "cancel" to each; (identity, origin).
        func handedOff() async -> [(key: String, origin: HandoffOrigin)] {
            await handoff.waitUntilIdle()
            var seen: [(String, HandoffOrigin)] = []
            func note(_ item: HandoffItem, _ origin: HandoffOrigin) {
                var key = item.identityKey
                if case .torrentFile(let url) = item { key = url.resolvingSymlinksInPath().path }
                seen.append((key, origin))
            }
            while let pending = handoff.pending { note(pending.item, pending.origin); handoff.cancel() }
            for request in handoff.unhandled { note(request.item, request.origin) }
            return seen
        }

        /// Runs a catalog command that asks for input and waits until it has acted on it.
        func runCatalog(_ id: String, giving value: CommandInputValue) async throws {
            var asked = false
            runtime.inputHandler = { _ in asked = true; return value }
            #expect(runtime.perform(.init(rawValue: "flayer.menu." + id)))
            for _ in 0..<300 where !(asked && (runtime.lastError != nil || handoff.waitingCount > 0 || !controller.requests.isEmpty || !catalogStore.items.isEmpty)) {
                try await Task.sleep(nanoseconds: 10_000_000)
            }
            try await Task.sleep(nanoseconds: 50_000_000)
        }

        func service() -> FlayerExternalOpenService {
            let service = FlayerExternalOpenService(open: { [unowned self] request in try await self.session.openForBatch(request) })
            service.handoff = handoff
            return service
        }
    }

    // MARK: The table

    struct EntryPoint {
        let name: String
        let kinds: [Kind]
        var origin: HandoffOrigin = .inApp
        /// False for a last line of defence: it keeps the playlist clean but cannot hand anything off on its own.
        var handsOff = true
        let run: @MainActor (Rig, Kind) async throws -> Void
    }

    static func flayerLink(_ value: String) -> URL {
        URL(string: "flayer://open?url=" + (value.addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? ""))!
    }

    static let table: [EntryPoint] = [
        // The session: typed, pasted and dropped text, requests, files.
        .init(name: "session.openText (dropped text, address prompt, live sheet)", kinds: Kind.allCases) { rig, kind in rig.session.openText(rig.text(kind)) },
        .init(name: "session.open(.text)", kinds: Kind.allCases) { rig, kind in await rig.session.open(.init(source: .text(rig.text(kind)))).value },
        .init(name: "session.open(.url)", kinds: Kind.allCases) { rig, kind in await rig.session.open(.init(source: .url(rig.urls(kind)[0]))).value },
        .init(name: "session.open(.files)", kinds: Kind.allCases) { rig, kind in await rig.session.open(.init(source: .files(rig.urls(kind)))).value },
        .init(name: "session.open(.files, appendToPlaylist)", kinds: Kind.allCases) { rig, kind in
            await rig.session.open(.init(source: .files(rig.urls(kind)), appendToPlaylist: true)).value
        },
        .init(name: "session.openFiles (open panel, file drop)", kinds: Kind.allCases) { rig, kind in rig.session.openFiles(rig.urls(kind)) },
        .init(name: "session.openForBatch (Finder, Dock, a second launch)", kinds: Kind.allCases, origin: .external) { rig, kind in
            try await rig.session.openForBatch(.init(source: .files(rig.urls(kind))))
        },
        .init(name: "session.openForBatch(.url) (flayer:// link target)", kinds: Kind.allCases, origin: .external) { rig, kind in
            try await rig.session.openForBatch(.init(source: .url(rig.urls(kind)[0])))
        },
        // The command line and the launch switches.
        .init(name: "command line argument (first launch)", kinds: Kind.allCases) { rig, kind in
            _ = rig.session.openLaunchFiles(CLIParser.parse(arguments: [rig.argument(kind)]))
        },
        .init(name: "command line argument (forwarded from a second process)", kinds: Kind.allCases, origin: .external) { rig, kind in
            _ = rig.session.openLaunchFiles(CLIParser.parse(arguments: [rig.argument(kind)]), handoffOrigin: .external)
        },
        .init(name: "command line /add argument", kinds: Kind.allCases) { rig, kind in
            _ = rig.session.openLaunchFiles(CLIParser.parse(arguments: ["/add", rig.argument(kind)]))
        },
        .init(name: "/clipboard switch (opening)", kinds: Kind.allCases) { rig, kind in _ = rig.session.openClipboardAtLaunch(append: false, text: rig.text(kind)) },
        .init(name: "/clipboard switch (appending)", kinds: Kind.allCases) { rig, kind in _ = rig.session.openClipboardAtLaunch(append: true, text: rig.text(kind)) },
        .init(name: "/clipboard switch (forwarded from a second process)", kinds: Kind.allCases, origin: .external) { rig, kind in
            _ = rig.session.openClipboardAtLaunch(append: false, text: rig.text(kind), origin: .external)
        },
        // The live-page address fields.
        .init(name: "live sheet and live browser address field", kinds: Kind.allCases) { rig, kind in
            #expect(LiveBrowserAddress.resolve(rig.text(kind), detect: { _ in nil }, cloudAvailable: true) == .handoff)
            #expect(rig.session.takeHandoffText(rig.text(kind)))
        },
        // Links and files from outside.
        .init(name: "flayer://open?url= link", kinds: [.magnet, .share], origin: .external) { rig, kind in
            await rig.service().enqueue([flayerLink(rig.text(kind))]).value
        },
        .init(name: "Services menu text", kinds: [.magnet, .share], origin: .external) { rig, kind in
            let board = NSPasteboard(name: NSPasteboard.Name("org.flayer.tests." + UUID().uuidString))
            defer { board.releaseGlobally() }
            board.clearContents()
            board.setString(rig.text(kind), forType: .string)
            var failure: NSString?
            rig.service().openFlayerLink(board, userData: nil, error: &failure)
            #expect(failure == nil)
        },
        .init(name: "Finder or Dock opening a file or address", kinds: [.torrent, .share], origin: .external) { rig, kind in
            await rig.service().enqueue(rig.urls(kind)).value
        },
        // The command catalog: input prompts and the paste command.
        .init(name: "playlist: add file(s)", kinds: [.torrent]) { rig, kind in try await rig.runCatalog("111_0_6_0", giving: .urls(rig.urls(kind))) },
        .init(name: "playlist: add address", kinds: [.magnet, .share]) { rig, kind in try await rig.runCatalog("111_0_6_2", giving: .text(rig.text(kind))) },
        .init(name: "playlist: add text (paste prompt)", kinds: Kind.allCases) { rig, kind in try await rig.runCatalog("111_0_6_10", giving: .text(rig.text(kind))) },
        .init(name: "playlist: paste from the pasteboard (pasteSources)", kinds: Kind.allCases) { rig, kind in
            let sources = CommandCatalogRuntime.pasteSources(objectURLs: kind == .torrent ? rig.urls(kind) : [], text: kind == .torrent ? "" : rig.text(kind), cloudAvailable: true)
            rig.handoff.submit(sources.handoffItems, origin: .inApp)
            rig.catalogStore.add(contentsOf: sources.urls.map { MediaSource(url: $0, kind: $0.isFileURL ? .file : .url) })
            // The same link as text and as a URL object is one hand-off.
            let both = CommandCatalogRuntime.pasteSources(objectURLs: rig.urls(kind), text: rig.text(kind), cloudAvailable: true)
            #expect(both.handoffItems.count == 1 && both.urls.isEmpty)
        },
        .init(name: "open remote connection (openAfterHandOff)", kinds: [.share]) { rig, kind in
            try await rig.runtime.openAfterHandOff(.init(source: .url(rig.urls(kind)[0])), on: rig.controller)
        },
        // The last line of defence: the playlist itself.
        .init(name: "PlaylistStore.handleDroppedText", kinds: [.magnet, .torrent], handsOff: false) { rig, kind in
            _ = rig.coordinator.playlist.handleDroppedText(rig.text(kind))
            _ = rig.coordinator.playlist.handleDroppedText(rig.text(kind), afterCurrent: false)
        },
        .init(name: "PlaylistStore add / insert / load / drop / open", kinds: [.magnet, .torrent], handsOff: false) { rig, kind in
            let store = rig.coordinator.playlist
            let sources = rig.urls(kind).map { MediaSource(url: $0, kind: $0.isFileURL ? .file : .url) }
            store.add(contentsOf: sources)
            store.insertNext(contentsOf: sources)
            store.add(contentsOf: sources, at: 0)
            store.setCurrent(sources[0])
            _ = store.handleDrop(rig.urls(kind))
            _ = store.openFiles(rig.urls(kind))
            _ = store.openFiles(rig.urls(kind), replace: true)
            store.load(sources: sources)
            store.load(urls: rig.urls(kind))
        },
        .init(name: "playlist files (m3u) read by the codec, the store and the command line", kinds: [.magnet, .torrent], handsOff: false) { rig, kind in
            let playlist = rig.folder.appendingPathComponent("晴空物语.m3u")
            let lines = ["#EXTM3U", "晴空物语.mp4", rig.argument(kind), "提取码：ab12", "#EXTINF:5,x", rig.argument(kind)]
            try Data(lines.joined(separator: "\n").utf8).write(to: playlist)
            let entries = try PlaylistCodec.parse(url: playlist)
            #expect(entries.map(\.source.url.lastPathComponent) == ["晴空物语.mp4"], "only the real entry is a source")
            _ = try rig.coordinator.playlist.importPlaylist(from: playlist)
            _ = rig.coordinator.playlist.handleDrop([playlist])
            let options = CLIParser.parse(arguments: [playlist.path])
            #expect(options.files.map(\.url.lastPathComponent) == ["晴空物语.mp4"])
            #expect(FlayerExternalOpenService.request(forLocal: [playlist, playlist]).source.filesOnly?.map(\.lastPathComponent) == ["晴空物语.mp4", "晴空物语.mp4"])
        },
    ]

    // MARK: Findings of the third review round

    @Test func aForwardedClipboardSwitchAsksWhileTheFirstProcessOwnDoesNot() async throws {
        let rig = try Rig()
        rig.handoff.preferencesForTesting.value.handoffSkipConfirmation = true
        rig.handoff.preferencesForTesting.value.handoffApplicationBundleID = HandoffCoordinatorTests.qbit.bundleIdentifier
        _ = rig.session.openClipboardAtLaunch(append: false, text: Self.link, origin: .external)
        #expect(rig.handoff.pending?.origin == .external)
        #expect(rig.system.actions.isEmpty, "nothing was handed over before the user answered")
        rig.handoff.cancel()
        _ = rig.session.openClipboardAtLaunch(append: false, text: Self.link)
        await rig.handoff.waitUntilIdle()
        #expect(rig.handoff.pending == nil)
        #expect(!rig.system.actions.isEmpty, "the first process's own command line goes straight on")
        await rig.finish()
    }

    @Test func aShareLinkIsNotQueuedByThePasteCommandAndItsCodeLineIsNotAnEntry() throws {
        let text = Self.share + "\n提取码：" + Self.code + "\nhttps://example.invalid/a.mp4"
        let on = CommandCatalogRuntime.pasteSources(objectURLs: [], text: text, cloudAvailable: true)
        #expect(on.handoffItems.map(\.kind) == [.shareLink])
        #expect(on.urls.map(\.absoluteString) == ["https://example.invalid/a.mp4"])
        // Without the cloud mode it is today's path: the address is queued (and the code line is no address).
        let off = CommandCatalogRuntime.pasteSources(objectURLs: [], text: text, cloudAvailable: false)
        #expect(off.handoffItems.isEmpty)
        #expect(off.urls.map(\.absoluteString) == [Self.share, "https://example.invalid/a.mp4"])
    }

    @Test func anExtractionCodeLineIsNeverAPlaylistSource() throws {
        for line in ["提取码：ab12", "提取码 ab12", "密码:Zq81", "  访问码：x7k2  "] {
            #expect(PlaylistCodec.makeSource(line, sourceURL: nil) == nil, "\(line)")
        }
        #expect(PlaylistCodec.makeSource("提取码说明.mp4", sourceURL: nil) != nil, "a file whose name starts with the word stays a file")
        // C6: a name that starts with a label and a code-like word, but goes on, is a file.
        for name in ["密码 1080p.mkv", "密码1234.mp4", "提取码 ab12.mkv", "密码 ab12 第二集.mkv"] {
            #expect(!HandoffRecogniser.isExtractionCodeLine(name), "\(name)")
            #expect(PlaylistCodec.makeSource(name, sourceURL: nil) != nil, "\(name)")
        }
        let store = PlaylistStore(fileURL: FileManager.default.temporaryDirectory.appendingPathComponent("Flayer-code-" + UUID().uuidString + ".json"))
        #expect(!store.handleDroppedText("提取码：ab12"))
        #expect(store.items.isEmpty)
    }

    @Test func splitTakesTheCodeLineOfAShareLinkAndOnlyThatLine() throws {
        let text = "\(Self.share)\n提取码：\(Self.code)\n/fixture/a.mp4"
        let split = HandoffRecogniser.split(text: text, cloudAvailable: true)
        guard case .shareLink(let share)? = split.items.first else { Issue.record("no share link"); return }
        #expect(share.extractionCode == Self.code)
        #expect(split.rest == "/fixture/a.mp4")
        // A blank line ends the search: the code line after it is not the link's.
        let apart = HandoffRecogniser.split(text: "\(Self.share)\n\n提取码：\(Self.code)", cloudAvailable: true)
        #expect(apart.rest.contains("提取码"), "that line is not consumed: it is not this link's code")
        // The code in the same line.
        let same = HandoffRecogniser.split(text: "\(Self.share) 提取码：\(Self.code)\n/fixture/b.mp4", cloudAvailable: true)
        #expect(same.rest == "/fixture/b.mp4")
        // Share links are only links when the cloud mode is on.
        let off = HandoffRecogniser.split(text: text, cloudAvailable: false)
        #expect(off.items.isEmpty && off.rest == text)
        // Magnet lines, valid or not, never stay in the rest.
        let magnets = HandoffRecogniser.split(text: "\(Self.link)\n\(HandoffRecogniserTests.overlongMagnet)\n/fixture/c.mp4", cloudAvailable: false)
        #expect(magnets.items.count == 1 && magnets.invalidMagnetLines == 1 && magnets.rest == "/fixture/c.mp4")
    }

    @Test func splitLeavesEverythingElseAloneWithoutLookingForTheCloudMode() throws {
        var asked = 0
        let plain = FlayerOpenRequest(source: .url(URL(string: "https://example.invalid/watch?v=1")!))
        let kept = HandoffRecogniser.split(request: plain, cloudAvailable: { asked += 1; return true })
        #expect(kept.items.isEmpty && kept.remaining != nil)
        #expect(asked == 0, "ordinary text never makes the system look for the cloud application")
        // With the cloud mode off the share address is an address, as on the baseline.
        let share = FlayerOpenRequest(source: .url(URL(string: Self.share)!))
        let off = HandoffRecogniser.split(request: share, cloudAvailable: { false })
        #expect(off.items.isEmpty && off.remaining != nil)
        let on = HandoffRecogniser.split(request: share, cloudAvailable: { true })
        #expect(on.items.map(\.kind) == [.shareLink] && on.remaining == nil)
    }

    @Test func theLiveBrowserAddressFieldHandsOffInsteadOfLoadingATrackerOrAShareLink() throws {
        func resolve(_ text: String, cloud: Bool = false) -> LiveBrowserAddress { LiveBrowserAddress.resolve(text, detect: { _ in nil }, cloudAvailable: cloud) }
        #expect(resolve(Self.link) == .handoff)
        #expect(resolve(HandoffRecogniserTests.overlongMagnet) == .handoff, "refused with a message, not loaded")
        #expect(resolve("看 \(Self.link)") == .handoff)
        #expect(resolve(Self.share, cloud: true) == .handoff)
        #expect(resolve(Self.share, cloud: false) == .load(URL(string: Self.share)!), "cloud mode off: a web page, as before")
        #expect(resolve("https://example.invalid/a") == .load(URL(string: "https://example.invalid/a")!))
    }

    enum MixedEntry: CaseIterable { case addressPrompt, playerTextDrop, liveSheet, browserAddress }

    @Test(arguments: MixedEntry.allCases)
    func ordinaryLinesSurviveTheActualHandOffEntry(_ entry: MixedEntry) async throws {
        let rig = try Rig()
        let first = rig.folder.appendingPathComponent("时轨之门.mkv")
        let second = rig.folder.appendingPathComponent("晴空物语.mkv")
        let text = [first.path, Self.link, second.path, Self.share, "提取码：" + Self.code].joined(separator: "\n")
        switch entry {
        case .addressPrompt:
            let prefilled = FlayerSession.prefillAddress(from: text)
            #expect(prefilled == text)
            rig.session.openText(prefilled)
        case .playerTextDrop: rig.session.openText(text)
        case .liveSheet: #expect(rig.session.takeHandoffText(text))
        case .browserAddress:
            #expect(LiveBrowserAddress.resolve(text, detect: { _ in nil }, cloudAvailable: true) == .handoff)
            #expect(rig.session.takeHandoffText(text))
        }
        let handed = await rig.handedOff()
        #expect(handed.map(\.key) == ["btih:" + Self.hash, "share:a1b2c3d4e5f6"])
        _ = await wait { rig.coordinator.lastOpenRequest != nil }
        if case .files(let urls)? = rig.coordinator.lastOpenRequest?.source {
            #expect(urls == [first, second])
        } else { Issue.record("both ordinary entries must reach the player in one request, in order") }
        #expect(rig.system.actions.isEmpty)
        await rig.finish()
    }

    @Test func torrentPathsAndLinksShareOneOrderedDeduplicationLimit() async throws {
        let rig = try Rig()
        let links = (1...22).map { "magnet:?xt=urn:btih:" + String(format: "%040x", $0) }
        let lines = [rig.torrentFile.path, links[0], rig.torrentFile.path, links[0]] + Array(links.dropFirst()) + ["/Fixture/晴空物语.mkv"]
        let split = HandoffRecogniser.split(text: lines.joined(separator: "\n"), cloudAvailable: false)
        #expect(split.items.count == HandoffRecogniser.maximumItems)
        #expect(split.items.first?.kind == .torrentFile)
        #expect(split.items.dropFirst().map(\.identityKey) == (1...19).map { "btih:" + String(format: "%040x", $0) })
        #expect(split.rest == "/Fixture/晴空物语.mkv", "capped and duplicate handoffs never leak into the ordinary path")
        await rig.finish()
    }

    @Test func anInvalidMagnetNeverContributesATrackerOrBlocksTheOrdinaryRemainder() throws {
        let text = "magnet:?dn=bad&tr=https://tracker.example.invalid/a\nhttps://example.invalid/first\n/Fixture/晴空物语.mkv"
        guard case .handoff(let split) = FlayerSession.textOpening(for: text) else { Issue.record("not split"); return }
        #expect(split.items.isEmpty && split.invalidMagnetLines == 1)
        guard case .open(let open) = FlayerSession.openingForRemainingLines(split.rest), case .files(let urls) = open.source else {
            Issue.record("missing ordinary entries"); return
        }
        #expect(urls.map(\.lastPathComponent) == ["first", "晴空物语.mkv"])
        #expect(urls.allSatisfy { $0.host != "tracker.example.invalid" })
    }

    private final class FakeNavigationAction: WKNavigationAction {
        let fakeRequest: URLRequest
        let type: WKNavigationType
        let sourceMain: Bool
        let namesDestinationMain: Bool?
        var destinationWasRead = false
        init(_ url: String, type: WKNavigationType = .other, sourceMain: Bool = false, targetMain: Bool? = nil) {
            fakeRequest = URLRequest(url: URL(string: url)!)
            self.type = type
            self.sourceMain = sourceMain
            self.namesDestinationMain = targetMain
            super.init()
        }
        override var request: URLRequest { fakeRequest }
        override var navigationType: WKNavigationType { type }
        override var targetFrame: WKFrameInfo? { destinationWasRead = true; return nil }
    }

    @Test func aMagnetLinkTheUserClickedInThePageIsHandedOffWithAConfirmationAndEveryOtherMagnetNavigationIsDropped() async throws {
        let rig = try Rig(); defer { try? FileManager.default.removeItem(at: rig.folder) }
        let controller = LiveBrowserWindowController.makeForSnapshot(session: rig.session)
        let web = WKWebView(frame: .zero)
        func decide(_ url: String, type: WKNavigationType = .other, mainFrame: Bool = true) -> WKNavigationActionPolicy {
            controller.policy(for: URL(string: url)!, type: type, sourceIsMainFrame: mainFrame)
        }
        // Through the delegate method itself: a navigation whose frame is unknown is not a click in the main frame.
        var viaDelegate: WKNavigationActionPolicy?
        controller.webView(web, decidePolicyFor: FakeNavigationAction(Self.link)) { viaDelegate = $0 }
        #expect(viaDelegate == .cancel)
        #expect(rig.handoff.pending == nil)
        controller.webView(web, decidePolicyFor: FakeNavigationAction("https://example.invalid/page")) { viaDelegate = $0 }
        #expect(viaDelegate == .allow)
        #expect(decide("https://example.invalid/page", type: .linkActivated) == .allow)
        #expect(decide("flayer://open?url=x") == .allow)
        #expect(rig.handoff.pending == nil)
        // These are the two ways WebKit reports a new-window or targeted-frame click to the common policy.
        // Real WKFrameInfo objects can only be created by WebKit; inject exactly the originating-frame Boolean.
        for (sourceMain, targetMain): (Bool, Bool?) in [(true, nil), (false, true)] {
            let action = FakeNavigationAction(Self.link, type: .linkActivated, sourceMain: sourceMain, targetMain: targetMain)
            #expect(controller.policy(for: action.request.url!, action: action, sourceIsMainFrame: { incoming in
                (incoming as? FakeNavigationAction)?.sourceMain == true
            }) == .cancel)
            #expect(action.namesDestinationMain == targetMain && !action.destinationWasRead)
            #expect((rig.handoff.pending?.origin == .external) == sourceMain)
            if sourceMain { rig.handoff.cancel() }
        }
        // The stored "without asking" choice must not apply to anything a page does.
        rig.store.value.handoffSkipConfirmation = true
        #expect(decide(Self.link, type: .linkActivated) == .cancel, "WebKit must not try to load it")
        #expect(try #require(rig.handoff.pending).item.identityKey == "btih:" + Self.hash)
        #expect(rig.handoff.pending?.origin == .external, "the confirmation always appears")
        rig.handoff.cancel()
        #expect(decide(Self.link.replacingOccurrences(of: "magnet:", with: "MAGNET:"), type: .linkActivated) == .cancel)
        #expect(rig.handoff.pending != nil)
        rig.handoff.cancel()
        // A script, a redirect, a form, a reload, or a click inside an iframe: cancelled, nothing handed off.
        for type: WKNavigationType in [.other, .formSubmitted, .reload, .backForward, .formResubmitted] {
            #expect(decide(Self.link, type: type) == .cancel)
        }
        #expect(decide(Self.link, type: .linkActivated, mainFrame: false) == .cancel)
        #expect(rig.handoff.pending == nil, "nothing was handed off")
        #expect(rig.system.actions.isEmpty)
        await rig.coordinator.shutdown()
        rig.coordinator.library.close()
    }

    @Test func aPlaylistFileNeverGivesAMagnetLineOrATorrentPathAsASource() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("Flayer-codec-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let torrent = folder.appendingPathComponent("a.torrent")
        try HandoffRoutingTests.torrentBytes.write(to: torrent)
        // A relative entry that names the torrent file, an absolute one, a file: URL, and magnet lines in the other formats.
        let m3u = "#EXTM3U\nvideo.mp4\na.torrent\n\(torrent.path)\n\(torrent.absoluteString)\n\(Self.link)\n"
        let entries = try PlaylistCodec.parse(text: m3u, sourceURL: folder.appendingPathComponent("list.m3u"), format: .m3u)
        #expect(entries.map(\.source.url.lastPathComponent) == ["video.mp4"])
        let pls = "[playlist]\nFile1=\(Self.link)\nFile2=video.mp4\nNumberOfEntries=2\n"
        #expect(try PlaylistCodec.parse(text: pls, sourceURL: nil, format: .pls).map(\.source.url.lastPathComponent) == ["video.mp4"])
        let xspf = "<?xml version=\"1.0\"?><playlist version=\"1\" xmlns=\"http://xspf.org/ns/0/\"><trackList><track><location>\(Self.link.replacingOccurrences(of: "&", with: "&amp;"))</location></track><track><location>video.mp4</location></track></trackList></playlist>"
        #expect(try PlaylistCodec.parse(text: xspf, sourceURL: nil, format: .xspf).map(\.source.url.lastPathComponent) == ["video.mp4"])
        // A file that only carries the extension is not a torrent file: it stays an entry.
        let video = folder.appendingPathComponent("b.torrent")
        try Data([0, 0, 0, 0x18, 0x66, 0x74, 0x79, 0x70]).write(to: video)
        #expect(try PlaylistCodec.parse(text: "b.torrent\n", sourceURL: folder.appendingPathComponent("l.m3u"), format: .m3u).count == 1)
    }

    @Test func aRestoredPlaylistKeepsPointingAtTheSameItemWhenAMagnetEntryBeforeItIsDropped() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("Flayer-restore-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let magnet = MediaSource(url: URL(string: Self.link)!, kind: .url)
        let first = MediaSource(url: URL(string: "https://example.invalid/a.mkv")!, kind: .url)
        let second = MediaSource(url: URL(string: "https://example.invalid/b.mkv")!, kind: .url)
        func restored(_ items: [MediaSource], current: Int) throws -> PlaylistStore {
            let file = folder.appendingPathComponent(UUID().uuidString + ".json")
            let json: [String: Any] = ["version": 1, "items": try JSONSerialization.jsonObject(with: JSONEncoder().encode(items)),
                                       "currentIndex": current, "shuffleEnabled": false, "repeatMode": "none", "isPlaylistMode": false]
            try JSONSerialization.data(withJSONObject: json).write(to: file)
            return PlaylistStore(fileURL: file, defaults: TemporaryDefaults.make())
        }
        let a = try restored([magnet, first, second], current: 1)
        #expect(a.items.map(\.url) == [first.url, second.url])
        #expect(a.currentIndex == 0, "still the first item, not the second")
        let b = try restored([magnet, first, second], current: 2)
        #expect(b.currentIndex == 1)
        let c = try restored([first, magnet, second], current: 1)
        #expect(c.items.map(\.url) == [first.url, second.url])
        #expect(c.currentIndex == 1, "the current item itself was dropped: the next one kept")
        let d = try restored([magnet], current: 0)
        #expect(d.items.isEmpty && d.currentIndex == -1)
    }

    @Test func theGuardRecognisesWhatTheHandOffTakesAndNothingElse() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("Flayer-guard-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let torrent = folder.appendingPathComponent("a.torrent"), notTorrent = folder.appendingPathComponent("b.torrent")
        try HandoffRoutingTests.torrentBytes.write(to: torrent)
        try Data([1, 2, 3]).write(to: notTorrent)
        #expect(PlaylistHandoffGuard.isRecognised(URL(string: Self.link)!))
        #expect(PlaylistHandoffGuard.isRecognised(torrent))
        #expect(!PlaylistHandoffGuard.isRecognised(notTorrent))
        #expect(!PlaylistHandoffGuard.isRecognised(URL(string: "https://example.invalid/a.torrent")!), "a remote address is not a local file")
        #expect(!PlaylistHandoffGuard.isRecognised(URL(string: "https://example.invalid/go?u=magnet:?xt=urn:btih:\(Self.hash)")!))
        #expect(PlaylistHandoffGuard.allowed([torrent, notTorrent]) == [notTorrent])
    }

    @Test func noApplicationRequestsCountAsWaitingForTheOutsideLinkLimit() async throws {
        let rig = try Rig(cloud: false)
        rig.system.handlers = [:]
        let limit = FlayerExternalOpenService.maximumPendingLinks
        let service = rig.service()
        var links: [URL] = []
        for index in 0..<(limit + 5) { links.append(try #require(URL(string: "flayer://open?url=magnet:?xt=urn:btih:" + String(format: "%040x", index + 1)))) }
        await service.enqueue(links).value
        #expect(rig.handoff.unhandled.count == limit, "no application was found for any of them")
        #expect(rig.handoff.waitingCount == limit)
        await service.enqueue([try #require(URL(string: "flayer://open?url=magnet:?xt=urn:btih:" + String(repeating: "f", count: 40)))]).value
        #expect(rig.handoff.unhandled.count == limit, "later links find the list full")
        await rig.finish()
    }

    @Test func theRemoteConnectionPromptDoesNotCallAValidMagnetLinkInvalid() throws {
        let enterAddress = FL("请输入完整的网址（包含 https://）")
        #expect(FlayerInputPrompts.addressProblem(Self.link, remote: true) == enterAddress)
        #expect(FlayerInputPrompts.addressProblem(HandoffRecogniserTests.overlongMagnet, remote: true) == enterAddress)
        #expect(FlayerInputPrompts.addressProblem(HandoffRecogniserTests.overlongMagnet, remote: false) == FL("这不是有效的磁力链接"))
    }

    @Test func theLocalFallbackLoopEndsWhenTheWatcherIsDroppedWithoutStop() async throws {
        let saved = HandoffArrivalWatcher.localFallbackInterval
        HandoffArrivalWatcher.localFallbackInterval = 0.05
        defer { HandoffArrivalWatcher.localFallbackInterval = saved }
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("Flayer-loop-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        func startAndDrop() throws -> Task<Void, Never> {
            let watcher = HandoffArrivalWatcher(preferences: FlayerPreferencesStore(fileURL: folder.appendingPathComponent("preferences.json")),
                                                listing: HandoffArrivalWatcherTests.FakeListing(), monitoring: HandoffArrivalWatcherTests.FakeMonitoring(),
                                                opener: { _ in })
            watcher.setLocalFolder(folder.appendingPathComponent("watched", isDirectory: true))
            return try #require(watcher.localTaskForTesting)
        }
        let task = try startAndDrop()
        let ended = await withTaskGroup(of: Bool.self) { group in
            group.addTask { await task.value; return true }
            group.addTask { try? await Task.sleep(nanoseconds: 4_000_000_000); return false }
            let first = await group.next() ?? false
            group.cancelAll()
            return first
        }
        #expect(ended, "the loop of a dropped watcher must end by itself")
        task.cancel()
    }

    @Test func everyEntryPointKeepsRecognisedItemsOutOfThePlayerAndThePlaylistAndHandsThemOffOnce() async throws {
        var checked = 0
        for point in Self.table {
            let rig = try Rig()
            for kind in point.kinds {
                let label = "\(point.name) / \(kind.rawValue)"
                try await point.run(rig, kind)
                let seen = await rig.handedOff()
                #expect(rig.playerRequests == 0, "\(label): the player received a request")
                let playlist = rig.playlistText
                for secret in ["magnet:", Self.hash, "tracker.example.invalid", ".torrent", Self.code, "pan.quark.cn", "提取码"] {
                    #expect(!playlist.contains(secret), "\(label): the playlist holds \(secret)")
                }
                if point.handsOff {
                    #expect(seen.map(\.key) == [rig.key(kind)], "\(label): hand-off got \(seen.map(\.key)) instead of once")
                    #expect(seen.allSatisfy { $0.origin == point.origin }, "\(label): origin \(seen.map(\.origin)) instead of \(point.origin)")
                } else {
                    #expect(seen.isEmpty, "\(label): a last line of defence handed something off")
                }
                checked += 1
            }
            await rig.finish()
        }
        #expect(checked >= 60, "the table walked \(checked) pairs")
    }
}

private extension FlayerOpenRequest.Source {
    var filesOnly: [URL]? { if case .files(let urls) = self { return urls }; return nil }
}
