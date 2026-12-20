import AppKit
import Foundation
import Testing
@testable import Flayer

/// A recognised magnet link, .torrent file or share link is handed off at every entry point and never reaches the player.
@Suite("Hand-off routing", .serialized)
@MainActor
struct HandoffRoutingTests {
    static let hash = "0102030405060708090a0b0c0d0e0f1011121314"
    static let link = "magnet:?xt=urn:btih:\(hash)&dn=%E6%98%9F%E7%8E%AF%E6%88%98%E8%AE%B0&tr=http://tracker.example.invalid/announce"
    static let torrentBytes = Data("d8:announce35:http://tracker.example.invalid/a4:infod4:name4:testee".utf8)

    @MainActor struct Harness {
        let folder: URL
        let coordinator: PlaybackCoordinator
        let session: FlayerSession
        let system: FakeHandoffSystem
        let handoff: HandoffCoordinator

        init(persistHistory: Bool = false) throws {
            folder = FileManager.default.temporaryDirectory.appendingPathComponent("Flayer-routing-" + UUID().uuidString)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            let c = PlaybackCoordinator(configuration: .init(softwareRendering: true, audioEnabled: false, persistHistory: persistHistory),
                                        playlist: PlaylistStore(fileURL: folder.appendingPathComponent("playlist.json")),
                                        library: MediaLibrary(databaseURL: folder.appendingPathComponent("library.sqlite")))
            coordinator = c
            let fake = FakeHandoffSystem()
            fake.handlers["magnet"] = [HandoffCoordinatorTests.qbit]
            fake.handlers["torrent"] = [HandoffCoordinatorTests.qbit]
            system = fake
            let targets = HandoffTargets(system: fake, cloudHelperInstalled: { false }, prefersCloudByLanguage: { false })
            let store = FlayerPreferencesStore(fileURL: folder.appendingPathComponent("preferences.json"))
            handoff = HandoffCoordinator(system: fake, targets: targets, preferences: store)
            let s = FlayerSession(controller: c)
            s.handoff = handoff
            session = s
        }

        func finish() async {
            await coordinator.shutdown()
            coordinator.library.close()
            try? FileManager.default.removeItem(at: folder)
        }

        func write(_ name: String, _ data: Data) throws -> URL {
            let url = folder.appendingPathComponent(name)
            try data.write(to: url)
            return url
        }

        var neverReachedThePlayer: Bool { coordinator.lastOpenRequest == nil }
    }

    // MARK: Text

    @Test func textOpeningReturnsTheHandOffCaseForAMagnetLinkInProse() {
        let prose = "今晚的片子：\(Self.link)，大家快来下载！"
        guard case .handoff(let itemsSplit) = FlayerSession.textOpening(for: prose) else { Issue.record("not a hand-off"); return }
        let items = itemsSplit.items
        #expect(items.count == 1)
        guard case .magnet(let magnet)? = items.first else { Issue.record("not a magnet"); return }
        #expect(magnet.link == Self.link)
        #expect(magnet.displayName == "星环战记")
        // Several lines, two links.
        let lines = "\(Self.link)\nmagnet:?xt=urn:btih:\(String(repeating: "ab", count: 20))"
        guard case .handoff(let bothSplit) = FlayerSession.textOpening(for: lines) else { Issue.record("not a hand-off"); return }
        let both = bothSplit.items
        #expect(both.count == 2)
    }

    @Test func textOpeningKeepsTodaysResultForOrdinaryAddresses() {
        for text in ["https://example.invalid/watch?v=1", "rtsp://camera.example.invalid/stream", "/fixture/My Movies/a b.mp4",
                     "https://example.invalid/go?u=magnet:?xt=urn:btih:\(Self.hash)"] {
            if case .handoff = FlayerSession.textOpening(for: text) { Issue.record("\(text) must not be handed off") }
        }
        guard case .open(let request) = FlayerSession.textOpening(for: "https://example.invalid/watch?v=1"), case .url = request.source else {
            Issue.record("an ordinary address opens as before"); return
        }
        guard case .refuse = FlayerSession.textOpening(for: "只是几个字") else { Issue.record("no address"); return }
        guard case .ignore = FlayerSession.textOpening(for: "   ") else { Issue.record("blank"); return }
        // A share link is a hand-off only when the cloud mode is available.
        let share = "https://pan.quark.cn/s/a1b2c3d4e5f6 提取码：ab12"
        if case .handoff = FlayerSession.textOpening(for: share) { Issue.record("cloud mode off: today's path") }
        guard case .handoff(let itemsSplit) = FlayerSession.textOpening(for: share, cloudAvailable: true) else { Issue.record("cloud mode on"); return }
        let items = itemsSplit.items
        #expect(items.map(\.kind) == [.shareLink])
    }

    @Test func pastedTextWithAMagnetLinkIsHandedOffAndNotOpened() async throws {
        let h = try Harness()
        h.session.openText("来看看 \(Self.link) 好不好")
        #expect(h.handoff.pending?.item.kind == .magnet)
        #expect(h.handoff.pending?.origin == .inApp)
        #expect(h.neverReachedThePlayer)
        await h.finish()
    }

    @Test func aTextRequestWithRecognisedAndOrdinaryLinesHandsOffTheFormerAndKeepsTheLatter() {
        let mixed = HandoffRecogniser.split(request: .init(source: .text("/Movies/晴空物语.mkv\n\(Self.link)\n/Movies/星环战记.mkv")), cloudAvailable: { false })
        #expect(mixed.items.map(\.kind) == [.magnet])
        guard case .text(let rest)? = mixed.remaining?.source else { Issue.record("the ordinary lines must go on as a text request"); return }
        #expect(rest == "/Movies/晴空物语.mkv\n/Movies/星环战记.mkv")
        let only = HandoffRecogniser.split(request: .init(source: .text(Self.link)), cloudAvailable: { false })
        #expect(only.items.count == 1 && only.remaining == nil, "nothing ordinary is left of a text that is only a link")
        let spaced = HandoffRecogniser.split(request: .init(source: .text("\n\(Self.link)\n  \n")), cloudAvailable: { false })
        #expect(spaced.remaining == nil, "blank lines are not a request")
    }

    @Test func aTextOpenRequestWithAMagnetLinkIsHandedOff() async throws {
        let h = try Harness()
        await h.session.open(.init(source: .text(Self.link))).value
        #expect(h.handoff.pending?.item.kind == .magnet)
        #expect(h.neverReachedThePlayer)
        await h.finish()
    }

    // MARK: Magnet URLs and files

    @Test func aRequestWithAMagnetSchemeURLIsHandedOff() async throws {
        let h = try Harness()
        let url = try #require(URL(string: Self.link))
        await h.session.open(.init(source: .url(url))).value
        guard case .magnet(let magnet)? = h.handoff.pending?.item else { Issue.record("not handed off"); return }
        #expect(magnet.identity == "btih:" + Self.hash)
        #expect(h.neverReachedThePlayer)
        await h.finish()
    }

    @Test func aMagnetSchemeURLThatIsNotAValidLinkIsDroppedWithAMessage() async throws {
        let h = try Harness()
        await h.session.open(.init(source: .url(URL(string: "magnet:?dn=nothing")!))).value
        #expect(h.handoff.pending == nil)
        #expect(h.neverReachedThePlayer)
        #expect(h.session.ui.osd != nil, "the user is told")
        await h.finish()
    }

    @Test func aLoneTorrentFileIsHandedOff() async throws {
        let h = try Harness()
        let torrent = try h.write("时轨之门.torrent", Self.torrentBytes)
        h.session.openFiles([torrent])
        #expect(h.handoff.pending?.item == .torrentFile(torrent))
        #expect(h.neverReachedThePlayer)
        await h.finish()
    }

    @Test func aTorrentFileThatIsReallyAVideoTakesTodaysPath() async throws {
        let h = try Harness()
        let fake = try h.write("雾港的回声.torrent", Data([0, 0, 0, 0x18, 0x66, 0x74, 0x79, 0x70, 0x69, 0x73, 0x6F, 0x6D]))
        await h.session.open(.init(source: .files([fake]))).value
        #expect(h.handoff.pending == nil)
        #expect(!h.neverReachedThePlayer, "it went to the player, as before")
        await h.finish()
    }

    @Test func aMixedDropOpensTheVideoAndHandsOffTheTorrent() async throws {
        let h = try Harness()
        let torrent = try h.write("星环战记.TORRENT", Self.torrentBytes)
        // Bytes that are not a video: the open is requested and then fails, which leaves the request to look at.
        let video = try h.write("晴空物语.mkv", Data((0..<4096).map { UInt8(truncatingIfNeeded: $0 &* 7919) }))
        let task = h.session.open(.init(source: .files([torrent, video])))
        #expect(h.handoff.pending?.item == .torrentFile(torrent), "handed off at once")
        await task.value
        switch h.coordinator.lastOpenRequest?.source {
        case .files(let urls)?: #expect(urls == [video])
        case .url(let url)?: #expect(url == video)
        default: Issue.record("the video was not requested: \(String(describing: h.coordinator.lastOpenRequest?.source))")
        }
        await h.finish()
    }

    @Test func splitHandoffFilesKeepsTheOrderOfTheRest() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("Flayer-split-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let torrent = folder.appendingPathComponent("a.torrent")
        try Self.torrentBytes.write(to: torrent)
        let one = folder.appendingPathComponent("1.mp4"), two = folder.appendingPathComponent("2.mkv")
        let split = FlayerSession.splitHandoffFiles([one, torrent, two, URL(string: Self.link)!])
        #expect(split.rest == [one, two])
        #expect(split.items.map(\.kind) == [.torrentFile, .magnet])
    }

    @Test func aBatchOfOnlyHandOffItemsDoesNotCancelTheBatch() async throws {
        let h = try Harness()
        let torrent = try h.write("a.torrent", Self.torrentBytes)
        try await h.session.openForBatch(.init(source: .files([torrent])))   // must not throw CancellationError
        #expect(h.handoff.pending?.item == .torrentFile(torrent))
        #expect(h.neverReachedThePlayer)
        await h.finish()
    }

    // MARK: Outside requests ignore the stored "without asking"

    private func allowWithoutAsking(_ h: Harness) {
        h.handoff.preferencesForTesting.value.handoffSkipConfirmation = true
        h.handoff.preferencesForTesting.value.handoffApplicationBundleID = HandoffCoordinatorTests.qbit.bundleIdentifier
    }

    @Test func anOutsideBatchOpenAsksEvenWithTheSkipPreferenceWhileAnInAppOpenDoesNot() async throws {
        let h = try Harness()
        allowWithoutAsking(h)
        let torrent = try h.write("a.torrent", Self.torrentBytes)
        try await h.session.openForBatch(.init(source: .files([torrent])))
        #expect(h.handoff.pending?.origin == .external)
        #expect(h.system.actions.isEmpty, "nothing was handed off before the user answered")
        // The same file opened from inside the app runs at once.
        h.handoff.cancel()
        h.session.openFiles([torrent])
        await h.handoff.waitUntilIdle()
        #expect(h.handoff.pending == nil)
        #expect(!h.system.actions.isEmpty)
        await h.finish()
    }

    @Test func aForwardedLaunchAsksButTheFirstLaunchOwnCommandLineDoesNot() async throws {
        let h = try Harness()
        allowWithoutAsking(h)
        let options = CLIParser.parse(arguments: [Self.link])
        _ = h.session.openLaunchFiles(options, handoffOrigin: .external)
        #expect(h.handoff.pending?.origin == .external)
        #expect(h.system.actions.isEmpty)
        h.handoff.cancel()
        _ = h.session.openLaunchFiles(options)
        await h.handoff.waitUntilIdle()
        #expect(h.handoff.pending == nil)
        #expect(!h.system.actions.isEmpty)
        await h.finish()
    }

    @Test func aLaunchWithOnlyAMagnetLinkDoesNotReopenTheLastFile() async throws {
        _ = NSApplication.shared
        let h = try Harness()
        let video = try h.write("晴空物语.mp4", Data(repeating: 0, count: 16))
        h.coordinator.library.noteOpened(source: MediaSource(url: video))
        for argument in [Self.link, HandoffRecogniserTests.overlongMagnet] {
            let options = CLIParser.parse(arguments: [argument])
            #expect(options.requestsOtherSource, "a magnet argument is another source")
            let opened = h.session.openLaunchFiles(options)
            h.session.applyLaunchActions(options, openedMedia: opened, reopeningLast: true)
        }
        #expect(h.neverReachedThePlayer, "the last file must not start behind the hand-off sheet")
        #expect(h.coordinator.generation == 0)
        // A launch with no such argument still reopens it.
        #expect(!CLIParser.parse(arguments: []).requestsOtherSource)
        await h.finish()
    }

    // MARK: Text entry points that use LinkExtractor never take a magnet link for an address

    @Test func aMagnetLinkIsNotAnAddressForTheAddPromptsOrThePlaylistPasteOrTheClipboard() throws {
        #expect(CommandCatalogRuntime.addressOrURL(from: Self.link) == nil)
        #expect(!FlayerInputPrompts.hasAddress(Self.link))
        #expect(CommandCatalogRuntime.addressOrURL(from: "https://example.invalid/a.mp4")?.absoluteString == "https://example.invalid/a.mp4")
        #expect(FlayerInputPrompts.hasAddress("https://example.invalid/a.mp4"))
        let urls = FlayerSession.clipboardURLs(from: "\(Self.link)\nhttps://example.invalid/a.mp4")
        #expect(urls.count == 2)
        #expect(urls.first?.scheme == "magnet", "the open path hands it off; the tracker address is not played")
        #expect(urls.first?.absoluteString == Self.link)
        #expect(urls.last?.absoluteString == "https://example.invalid/a.mp4")
    }

    // MARK: Entry points found in review

    @Test func aMagnetLinkOnTheClipboardIsHandedOffWhenTheLaunchAppends() async throws {
        let h = try Harness()
        // /add /clipboard, or /clipboard next to a file argument: the append path.
        #expect(h.session.openClipboardAtLaunch(append: true, text: Self.link))
        #expect(h.handoff.pending?.item.kind == .magnet)
        #expect(h.neverReachedThePlayer, "the append path must not offer the magnet URL to the coordinator")
        await h.finish()
    }

    @Test func aClipboardMagnetThatIsNotValidIsNeitherHandedOffNorOpened() async throws {
        let h = try Harness()
        let bad = HandoffRecogniserTests.overlongMagnet
        #expect(FlayerSession.clipboardURLs(from: bad).isEmpty, "its tracker addresses are not links to play")
        #expect(!h.session.openClipboardAtLaunch(append: true, text: bad))
        #expect(!h.session.openClipboardAtLaunch(append: false, text: bad))
        #expect(h.handoff.pending == nil)
        #expect(h.neverReachedThePlayer)
        await h.finish()
    }

    @Test func theOpenAddressFieldIsPrefilledWithTheMagnetLinkNotItsTracker() throws {
        let prefilled = FlayerSession.prefillAddress(from: "看看 \(Self.link) 好不好")
        #expect(prefilled == Self.link)
        #expect(!prefilled.hasPrefix("http"), "pressing Return must not contact the tracker")
        #expect(FlayerSession.prefillAddress(from: HandoffRecogniserTests.overlongMagnet) == "", "an unusable magnet link leaves the field empty")
        #expect(FlayerSession.prefillAddress(from: "magnet:?dn=x&tr=http://tracker.example.invalid/announce") == "", "no info-hash: not the tracker either")
        #expect(FlayerSession.prefillAddress(from: "https://example.invalid/a.mp4") == "https://example.invalid/a.mp4")
        // What the field holds is what Return submits: it is handed off.
        guard case .handoff(let itemsSplit) = FlayerSession.textOpening(for: prefilled) else { Issue.record("not a hand-off"); return }
        let items = itemsSplit.items
        #expect(items.count == 1)
    }

    @Test func aMagnetLinkOverTheLengthCapIsRefusedEverywhereInsteadOfOpeningItsTracker() async throws {
        let bad = HandoffRecogniserTests.overlongMagnet
        guard case .refuse = FlayerSession.textOpening(for: bad) else { Issue.record("must be refused"); return }
        guard case .refuse = FlayerSession.textOpening(for: "来看看 \(bad) 好不好") else { Issue.record("prose must be refused"); return }
        #expect(!FlayerInputPrompts.hasAddress(bad))
        #expect(CommandCatalogRuntime.addressOrURL(from: bad) == nil)
        #expect(FlayerInputPrompts.addressProblem(bad, remote: false) != nil)
        #expect(FlayerInputPrompts.addressProblem(Self.link, remote: false) == nil, "a valid magnet link can be submitted: it is handed off")
        #expect(FlayerInputPrompts.addressProblem(Self.link, remote: true) != nil, "a remote connection is not a place for one")
        let options = CLIParser.parse(arguments: [bad])
        #expect(options.files.isEmpty && options.directItems.isEmpty && options.handoffItems.isEmpty)
        #expect(options.invalidMagnetCount == 1)
        #expect(options.hasLaunchActions)
        let h = try Harness()
        await h.session.open(.init(source: .text(bad))).value
        #expect(h.handoff.pending == nil)
        #expect(h.neverReachedThePlayer)
        #expect(h.session.ui.osd != nil, "the user is told")
        await h.finish()
    }

    @Test func aSessionOpenOfAMagnetLinkWritesNothingToTheLibraryOrThePreferences() async throws {
        let h = try Harness(persistHistory: true)
        h.session.openText("时轨之门 \(Self.link) 提取码：Zq81")
        let pending = try #require(h.handoff.pending)
        _ = await h.handoff.confirm(target: try #require(pending.preselected), rememberChoice: true)
        await h.handoff.waitUntilIdle()
        #expect(!h.system.actions.isEmpty, "it was really handed over")
        h.coordinator.library.close()
        var blobs: [(String, Data)] = []
        let walker = try #require(FileManager.default.enumerator(at: h.folder, includingPropertiesForKeys: [.isRegularFileKey]))
        for case let url as URL in walker where (try? url.resourceValues(forKeys: [.isRegularFileKey]))?.isRegularFile == true {
            blobs.append((url.lastPathComponent, try Data(contentsOf: url)))
        }
        #expect(blobs.contains { $0.0 == "library.sqlite" }, "the database exists and was searched")
        #expect(blobs.contains { $0.0 == "preferences.json" })
        for (name, data) in blobs {
            for secret in [Self.hash, "tracker.example.invalid", "%E6%98%9F%E7%8E%AF", "星环战记", "magnet:?"] {
                #expect(data.range(of: Data(secret.utf8)) == nil, "\(secret) was found in \(name)")
            }
        }
        try? FileManager.default.removeItem(at: h.folder)
    }

    // MARK: The catalog's add and open commands

    /// A catalog runtime with a real playlist store, a recording controller and a hand-off hook that records what it is given.
    @MainActor final class CatalogHarness {
        let folder: URL
        let controller = CatalogFixtureController()
        let runtime: CommandCatalogRuntime
        let store: PlaylistStore
        let library: MediaLibrary
        var handedOff: [HandoffItem] = []

        init(withHook: Bool = true) throws {
            folder = FileManager.default.temporaryDirectory.appendingPathComponent("Flayer-catalog-handoff-" + UUID().uuidString)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            store = PlaylistStore(fileURL: folder.appendingPathComponent("playlist.json"))
            library = MediaLibrary(databaseURL: folder.appendingPathComponent("library.sqlite"))
            runtime = CommandCatalogRuntime(controller: controller, catalog: try CommandCatalog())
            runtime.playlistServices = .init(playlist: store, library: library, currentSource: { nil })
            if withHook {
                runtime.handoffHandler = { [unowned self] in handedOff.append(contentsOf: $0) }
                runtime.handoffCloudAvailable = { _ in false }
            }
        }

        func finish() { runtime.shutdown(); library.close(); try? FileManager.default.removeItem(at: folder) }

        /// Runs the command and waits until its input has been taken and acted on.
        func run(_ id: String, giving value: CommandInputValue) async throws {
            var asked = false
            runtime.inputHandler = { _ in asked = true; return value }
            #expect(runtime.perform(.init(rawValue: "flayer.menu." + id)))
            for _ in 0..<200 where !(asked && (runtime.lastError != nil || !handedOff.isEmpty || !controller.requests.isEmpty || !store.items.isEmpty)) {
                try await Task.sleep(nanoseconds: 10_000_000)
            }
            try await Task.sleep(nanoseconds: 50_000_000)
        }
    }

    @Test func addTextHandsOffMagnetLinesAndQueuesTheOtherLines() async throws {
        let c = try CatalogHarness(); defer { c.finish() }
        let video = c.folder.appendingPathComponent("a.mp4")
        try Data([1]).write(to: video)
        try await c.run("111_0_6_10", giving: .text("\(Self.link)\n\(video.path)"))
        #expect(c.handedOff.map(\.kind) == [.magnet])
        #expect(c.store.items.map(\.url.lastPathComponent) == ["a.mp4"], "the magnet line is not queued")
        #expect(c.runtime.lastError == nil)
        // Only a magnet link: nothing is queued and it is not an error.
        c.handedOff = []
        try await c.run("111_0_6_10", giving: .text(Self.link))
        #expect(c.handedOff.count == 1 && c.store.items.count == 1 && c.runtime.lastError == nil)
    }

    @Test func addTextHandsOffATorrentFilePathLineInsteadOfQueuingIt() async throws {
        let c = try CatalogHarness(); defer { c.finish() }
        let torrent = c.folder.appendingPathComponent("时轨之门.torrent")
        try Self.torrentBytes.write(to: torrent)
        let video = c.folder.appendingPathComponent("a.mp4")
        try Data([1]).write(to: video)
        try await c.run("111_0_6_10", giving: .text("\(torrent.path)\n\(video.path)"))
        #expect(c.handedOff == [.torrentFile(torrent)])
        #expect(c.store.items.map(\.url.lastPathComponent) == ["a.mp4"], "the .torrent path is not a playlist entry")
        #expect(c.runtime.lastError == nil)
    }

    @Test func addTextRefusesAMagnetLineThatIsNotValid() async throws {
        let c = try CatalogHarness(); defer { c.finish() }
        try await c.run("111_0_6_10", giving: .text(HandoffRecogniserTests.overlongMagnet))
        #expect(c.handedOff.isEmpty && c.store.items.isEmpty)
        #expect(c.runtime.lastError != nil)
    }

    @Test func addFilesHandsOffTorrentFilesAndAppendsTheRest() async throws {
        let c = try CatalogHarness(); defer { c.finish() }
        let torrent = c.folder.appendingPathComponent("时轨之门.torrent")
        try Self.torrentBytes.write(to: torrent)
        let video = c.folder.appendingPathComponent("b.mp4")
        try Data([1]).write(to: video)
        try await c.run("111_0_6_0", giving: .urls([torrent, video]))
        #expect(c.handedOff == [.torrentFile(torrent)])
        guard case .files(let files)? = c.controller.requests.first?.source else { Issue.record("nothing appended"); return }
        #expect(files == [video])
        // A torrent alone never reaches the coordinator.
        c.controller.requests = []; c.handedOff = []
        try await c.run("111_0_6_0", giving: .urls([torrent]))
        #expect(c.handedOff.count == 1 && c.controller.requests.isEmpty)
    }

    @Test func addAddressHandsOffAMagnetLinkAndRefusesOneThatIsNotValid() async throws {
        let c = try CatalogHarness(); defer { c.finish() }
        try await c.run("111_0_6_2", giving: .text(Self.link))
        #expect(c.handedOff.map(\.kind) == [.magnet])
        #expect(c.controller.requests.isEmpty && c.runtime.lastError == nil)
        c.handedOff = []
        try await c.run("111_0_6_2", giving: .text(HandoffRecogniserTests.overlongMagnet))
        #expect(c.handedOff.isEmpty && c.controller.requests.isEmpty)
        #expect(c.runtime.lastError != nil)
    }

    @Test func withoutAHandOffHookTheAddCommandsNeverQueueAMagnetLink() async throws {
        let c = try CatalogHarness(withHook: false); defer { c.finish() }
        try await c.run("111_0_6_2", giving: .text(Self.link))
        #expect(c.controller.requests.isEmpty, "addressOrURL still refuses it")
        #expect(c.runtime.lastError != nil)
    }

    // MARK: Command line

    @Test func theCommandLineMagnetArgumentIsHandedOffAndDoesNotReachThePlayer() async throws {
        let h = try Harness()
        let options = CLIParser.parse(arguments: [Self.link])
        #expect(options.files.isEmpty && options.directItems.isEmpty && options.playlistFiles.isEmpty, "the parser keeps it out of the play list")
        #expect(options.handoffItems.map(\.kind) == [.magnet])
        #expect(options.hasLaunchActions, "a launch of only a magnet link still counts as a launch with something to do")
        #expect(FlayerLaunchMoment.launchCarriesItems(options: options, pendingURLs: [], reopensLastFile: false))
        let opened = h.session.openLaunchFiles(options)
        #expect(!opened)
        #expect(h.handoff.pending?.item.kind == .magnet)
        #expect(h.handoff.pending?.origin == .inApp)
        #expect(h.neverReachedThePlayer)
        await h.finish()
    }

    @Test func theCommandLineSplitsMagnetLinksAndTorrentFilesFromMedia() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("Flayer-cli-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let torrent = folder.appendingPathComponent("时轨之门.torrent")
        try Self.torrentBytes.write(to: torrent)
        let notATorrent = folder.appendingPathComponent("晴空物语.torrent")
        try Data([0, 0, 0, 0x18, 0x66, 0x74, 0x79, 0x70]).write(to: notATorrent)
        let options = CLIParser.parse(arguments: ["https://example.invalid/a.m3u8", Self.link, torrent.path, notATorrent.path, "/fixture/b.mp4"])
        #expect(options.handoffItems.count == 2)
        #expect(options.handoffItems.first?.kind == .magnet)
        #expect(options.handoffItems.last == .torrentFile(torrent))
        let played = options.files.map { $0.url.lastPathComponent }
        #expect(played == ["a.m3u8", "晴空物语.torrent", "b.mp4"], "everything else is played as before")
        #expect(options.directItems.count == 3)
    }

    // MARK: Outside entry points

    private func makeService(for h: Harness) -> (FlayerExternalOpenService, Recorder) {
        let recorder = Recorder()
        let service = FlayerExternalOpenService(open: { request in recorder.requests.append(request) })
        service.handoff = h.handoff
        service.onError = { recorder.errors.append($0) }
        return (service, recorder)
    }

    @MainActor final class Recorder {
        var requests: [FlayerOpenRequest] = []
        var errors: [FlayerError] = []
    }

    @Test func aFlayerLinkWhoseTargetIsAMagnetLinkAsksFirstEvenWithTheSkipPreference() async throws {
        let h = try Harness()
        h.handoff.preferencesForTesting.value.handoffSkipConfirmation = true
        h.handoff.preferencesForTesting.value.handoffApplicationBundleID = HandoffCoordinatorTests.qbit.bundleIdentifier
        let (service, recorder) = makeService(for: h)
        let encoded = try #require(Self.link.addingPercentEncoding(withAllowedCharacters: .alphanumerics))
        await service.enqueue([try #require(URL(string: "flayer://open?url=" + encoded))]).value
        await h.handoff.waitUntilIdle()
        #expect(recorder.requests.isEmpty, "never opened as media")
        #expect(recorder.errors.isEmpty)
        #expect(h.handoff.pending?.origin == .external)
        #expect(h.handoff.pending?.item.kind == .magnet)
        #expect(h.system.actions.isEmpty, "nothing was handed off without the user's answer")
        await h.finish()
    }

    @Test func flayerLinksWithMagnetTargetsStopAtTheSameLimitAsOtherOutsideLinks() async throws {
        let h = try Harness()
        let (service, recorder) = makeService(for: h)
        let limit = FlayerExternalOpenService.maximumPendingLinks
        var links: [URL] = []
        for index in 0..<(limit + 5) {
            let hex = String(format: "%040x", index + 1)
            links.append(try #require(URL(string: "flayer://open?url=" + "magnet:?xt=urn:btih:" + hex)))
        }
        await service.enqueue(links).value
        #expect(h.handoff.waitingCount == limit)
        #expect(recorder.errors.count == 1, "the overflow is reported once")
        // Later calls find the queue full too.
        await service.enqueue([try #require(URL(string: "flayer://open?url=magnet:?xt=urn:btih:" + String(repeating: "f", count: 40)))]).value
        #expect(h.handoff.waitingCount == limit)
        #expect(recorder.errors.count == 2)
        await h.finish()
    }

    @Test func textFromTheServicesMenuWithAMagnetLinkAsksFirst() async throws {
        let h = try Harness()
        let (service, recorder) = makeService(for: h)
        let board = NSPasteboard(name: NSPasteboard.Name("org.flayer.tests." + UUID().uuidString))
        defer { board.releaseGlobally() }
        board.clearContents()
        board.setString("请下载 \(Self.link) 谢谢", forType: .string)
        var failure: NSString?
        service.openFlayerLink(board, userData: nil, error: &failure)
        #expect(failure == nil)
        #expect(h.handoff.pending?.origin == .external)
        #expect(recorder.requests.isEmpty)
        #expect(h.system.actions.isEmpty)
        await h.finish()
    }

    @Test func aFlayerLinkWithProseAroundAMagnetLinkIsHandedOffAndNeverOpensItsTracker() async throws {
        let h = try Harness()
        let (service, recorder) = makeService(for: h)
        let encoded = try #require("雾港 \(Self.link)".addingPercentEncoding(withAllowedCharacters: .alphanumerics))
        await service.enqueue([try #require(URL(string: "flayer://open?url=" + encoded))]).value
        #expect(recorder.requests.isEmpty, "the tracker's address is not a link to open")
        #expect(h.handoff.pending?.item.kind == .magnet)
        #expect(h.handoff.pending?.origin == .external)
        await h.finish()
    }

    @Test func aFlayerLinkWithAnInvalidMagnetLinkIsRefusedInsteadOfOpeningItsTracker() async throws {
        let h = try Harness()
        let (service, recorder) = makeService(for: h)
        let bad = "雾港 magnet:?xt=urn:btih:" + String(repeating: "a", count: 39) + "&tr=http://t.example.invalid/announce"
        let encoded = try #require(bad.addingPercentEncoding(withAllowedCharacters: .alphanumerics))
        service.confirmer = { _ in Issue.record("no confirmation for an address that must not exist"); return .openOnce }
        await service.enqueue([try #require(URL(string: "flayer://open?url=" + encoded))]).value
        #expect(recorder.requests.isEmpty)
        #expect(recorder.errors.count == 1)
        #expect(recorder.errors.first?.message == FL("这不是有效的磁力链接"))
        #expect(h.handoff.pending == nil)
        // Without a coordinator the same link is refused too.
        let plain = FlayerExternalOpenService(open: { recorder.requests.append($0) })
        plain.onError = { recorder.errors.append($0) }
        await plain.enqueue([try #require(URL(string: "flayer://open?url=" + encoded))]).value
        #expect(recorder.requests.isEmpty)
        #expect(recorder.errors.count == 2)
        await h.finish()
    }

    @Test func servicesTextWithAnInvalidMagnetLinkIsRefusedInsteadOfOpeningItsTracker() async throws {
        let h = try Harness()
        let (service, recorder) = makeService(for: h)
        service.confirmer = { _ in Issue.record("must not ask"); return .openOnce }
        let board = NSPasteboard(name: NSPasteboard.Name("org.flayer.tests." + UUID().uuidString))
        defer { board.releaseGlobally() }
        board.clearContents()
        board.setString("magnet:?xt=urn:btih:" + String(repeating: "b", count: 39) + "&tr=http://t.example.invalid/announce", forType: .string)
        var failure: NSString?
        service.openFlayerLink(board, userData: nil, error: &failure)
        #expect(failure as String? == FL("这不是有效的磁力链接"))
        #expect(recorder.requests.isEmpty)
        #expect(h.handoff.pending == nil)
        await h.finish()
    }

    @Test func everythingElseTheServiceHandlesStaysAsItWas() async throws {
        let h = try Harness()
        let (service, recorder) = makeService(for: h)
        service.confirmer = { _ in .openOnce }
        // An ordinary flayer:// link still opens (after the confirmer says yes).
        let target = try #require("https://example.invalid/a.mp4".addingPercentEncoding(withAllowedCharacters: .alphanumerics))
        await service.enqueue([try #require(URL(string: "flayer://open?url=" + target))]).value
        #expect(recorder.requests.count == 1)
        #expect(h.handoff.pending == nil)
        // A plain magnet URL is still refused by the allow-list: Flayer does not register the scheme.
        await service.enqueue([try #require(URL(string: Self.link))]).value
        #expect(recorder.requests.count == 1)
        #expect(recorder.errors.count == 1)
        #expect(h.handoff.pending == nil)
        // Services text without a magnet link is not a hand-off.
        let board = NSPasteboard(name: NSPasteboard.Name("org.flayer.tests." + UUID().uuidString))
        defer { board.releaseGlobally() }
        board.clearContents()
        board.setString("https://example.invalid/watch?v=1", forType: .string)
        var failure: NSString?
        service.openFlayerLink(board, userData: nil, error: &failure)
        #expect(h.handoff.pending == nil)
        #expect(h.neverReachedThePlayer)
        await h.finish()
    }

    @Test func withoutACoordinatorTheServiceBehavesAsBefore() async throws {
        let recorder = Recorder()
        let service = FlayerExternalOpenService(open: { recorder.requests.append($0) })
        service.onError = { recorder.errors.append($0) }
        let encoded = try #require(Self.link.addingPercentEncoding(withAllowedCharacters: .alphanumerics))
        await service.enqueue([try #require(URL(string: "flayer://open?url=" + encoded))]).value
        #expect(recorder.requests.isEmpty)
        #expect(recorder.errors.count == 1, "the router refuses the scheme, as before")
    }
}
