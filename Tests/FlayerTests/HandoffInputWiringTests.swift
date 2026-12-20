import Foundation
import Testing
@testable import Flayer

/// Real session and hand-off queue. Only the installed applications and system actions are fake.
@Suite("Pasted share links and automatic hand-off", .serialized)
@MainActor
struct HandoffInputWiringTests {
    private let first = HandoffCoordinatorTests.shareLink
    private var second: String { first + "z" }

    private func withSession(_ exercise: @MainActor (FlayerSession, HandoffCoordinatorTests.Fixture) async -> Void) async throws {
        let f = try HandoffCoordinatorTests.Fixture()
        defer { f.remove() }
        try Data("d4:infodee".utf8).write(to: f.torrentFile)
        let player = PlaybackCoordinator(configuration: .init(softwareRendering: true, audioEnabled: false, persistHistory: false),
                                         playlist: PlaylistStore(fileURL: f.folder.appendingPathComponent("playlist.json")),
                                         library: MediaLibrary(databaseURL: f.folder.appendingPathComponent("library.sqlite")))
        let session = FlayerSession(controller: player)
        session.attachedPreferences = f.store
        session.handoff = f.coordinator
        await exercise(session, f)
        await f.coordinator.waitUntilIdle()
        #expect(player.lastOpenRequest == nil)
        await player.shutdown()
        player.library.close()
    }

    private func share(_ link: String, _ code: String? = nil) -> HandoffItem {
        .shareLink(HandoffShareLink(link: link, shareID: URL(string: link)!.lastPathComponent, extractionCode: code))
    }

    /// Stop at the production routing boundary: no unrecognised input can be played.
    private func check(_ text: String, _ expected: [HandoffItem], in session: FlayerSession) {
        let rest = session.handingOffRecognisedItems(in: .init(source: .text(text)))
        #expect(rest == nil)
        let received = session.handoff.pendingBatch.map(\.item)
        #expect(received == expected)
        session.handoff.cancelBatch()
    }

    @Test func labelsAndAdjacentLinksDoNotBecomeURLOrCode() async throws {
        try await withSession { session, _ in
            check(first + "提取码：x7k2", [share(first, "x7k2")], in: session)
            for separator in [",", ";"] {
                check(first + separator + second + " 提取码：x7k2", [share(first), share(second, "x7k2")], in: session)
            }
            check(first + " 提取码：" + second + " 提取码：x7k2", [share(first), share(second, "x7k2")], in: session)
            check(first + " 提取码：http://example.invalid/", [share(first)], in: session)
            let query = first + "?list=a,b;c&ref=https://example.invalid/a%2Cb&part=(a,b)"
            check(query, [share(query)], in: session)
            let list = first + "?list=a,b;c&tail=d;"
            check(list, [share(String(list.dropLast()))], in: session)
            check(query + "," + second, [share(query), share(second)], in: session)
        }
    }

    @Test func punctuationAfterQueryOrFragmentDoesNotBecomePartOfTheShare() async throws {
        try await withSession { session, _ in
            let link = first + "?pwd=xY12"
            for suffix in ["", " 时轨之门", "时轨之门"] {
                check("(" + link + ")" + suffix, [share(link, "xY12")], in: session)
                for mark in [",", ".", ";"] {
                    check(link + mark + suffix, [share(link, "xY12")], in: session)
                }
            }
            let nested = first + "?list=a,b;c&tail=d&part=(a,b)&pwd=xY12#part=(a,b)"
            check("(" + nested + ").", [share(nested, "xY12")], in: session)
            check(link + ";" + second, [share(link, "xY12"), share(second)], in: session)
        }
    }

    @Test func filteredLocationsConsumeOnlyTheirOwnPlaylistOptions() async throws {
        try await withSession { session, f in
            let kept = "星环战记.mkv"
            let skipped = f.torrentFile.lastPathComponent
            let options = """
            #EXTINF:60,时轨之门
            #EXTVLCOPT:http-user-agent=sample
            #EXTVLCOPT:http-referrer=sample
            #EXTVLCOPT:http-header=X-Sample: blue
            """
            // Only local fixture rows. Stop at the queue boundary, without opening anything.
            for format in PlaylistFormat.allCases {
                let body: String
                switch format {
                case .m3u, .m3u8:
                    body = "#EXTM3U\n\(options)\n\(skipped)\n\(kept)\n\(options)\n提取码：ab12\n晴空物语.mkv"
                case .pls:
                    body = "[playlist]\nFile1=\(skipped)\nTitle1=时轨之门\nLength1=60\nFile2=\(kept)"
                case .asx:
                    body = "<ASX><ENTRY><REF HREF='\(skipped)'/><TITLE>时轨之门</TITLE><DURATION VALUE='60'/></ENTRY><ENTRY><REF HREF='\(kept)'/></ENTRY></ASX>"
                case .wpl:
                    body = "<wpl><media src='\(skipped)' title='时轨之门'/><media src='\(kept)'/></wpl>"
                case .xspf:
                    body = "<playlist><track><location>\(skipped)</location><title>时轨之门</title><duration>60000</duration></track><track><location>\(kept)</location></track></playlist>"
                }
                let url = f.folder.appendingPathComponent("雾港的回声." + format.fileExtension)
                guard FileManager.default.createFile(atPath: url.path, contents: Data(body.utf8)),
                      let entries = try? PlaylistCodec.parse(url: url) else {
                    Issue.record("Failed to read local playlist")
                    return
                }
                let expected = format == .m3u || format == .m3u8 ? [kept, "晴空物语.mkv"] : [kept]
                #expect(entries.map { $0.source.url.lastPathComponent } == expected)
                #expect(entries.allSatisfy { $0.duration == nil })
                let launch = CLIParser.parse(arguments: ["/add", url.path])
                let files = session.handingOffLaunchItems(in: launch, origin: .external).files
                #expect(files.map { $0.url.lastPathComponent } == expected)
                for source in files {
                    #expect(source.url.isFileURL)
                    #expect(source.title == source.url.deletingPathExtension().lastPathComponent)
                    #expect(source.userAgent == nil)
                    #expect(source.referer == nil)
                    #expect(source.headers.isEmpty)
                }
            }
            #expect(f.system.actions.isEmpty)
        }
    }

    @Test func aLocalListBindsOnlyTheImmediatelyFollowingCodeLikePaste() async throws {
        try await withSession { session, f in
            for ext in ["m3u", "m3u8"] {
                let url = f.folder.appendingPathComponent("时轨之门." + ext)
                let links = first + "\r\n提取码：ab12\r\n" + second + "\r\n\r\n提取码：x7k2"
                let body = "#EXTM3U\r\n" + links + "\r\n晴空物语.mkv"
                guard FileManager.default.createFile(atPath: url.path, contents: Data(body.utf8)) else {
                    Issue.record("Could not create the local list")
                    return
                }
                let launch = CLIParser.parse(arguments: ["/add", url.path])
                let rest = session.handingOffLaunchItems(in: launch, origin: .external)
                let items = f.coordinator.pendingBatch.map(\.item)
                #expect(items == [share(first, "ab12"), share(second)])
                #expect(items == f.coordinator.recognise(in: links))
                #expect(rest.files.map { $0.url.lastPathComponent } == ["晴空物语.mkv"])
                #expect(rest.directItems.isEmpty && rest.playlistFiles.isEmpty)
                #expect(f.system.actions.isEmpty)
                f.coordinator.cancelBatch()
            }
        }
    }

    @Test func directAndExpandedLinksUseOneCopyInLaunchOrder() async throws {
        try await withSession { session, f in
            let cloud = HandoffCoordinatorTests.cloud
            f.store.value.handoffSkipConfirmation = true
            f.store.value.handoffApplicationBundleID = cloud.bundleIdentifier
            let list = f.folder.appendingPathComponent("时轨之门.m3u")
            guard FileManager.default.createFile(atPath: list.path, contents: Data("#EXTM3U\n\(second)\n".utf8)) else {
                Issue.record("Could not create the local list")
                return
            }
            let direct = first + " 提取码：x7k2"
            let forward = CLIParser.parse(arguments: ["/add", direct, list.path])
            let reverse = CLIParser.parse(arguments: ["/insert", list.path, direct])
            #expect(forward.files.last?.url.absoluteString == second)
            #expect(reverse.files.first?.url.absoluteString == second)
            session.openLaunchFiles(forward)
            session.openLaunchFiles(reverse)
            await f.coordinator.waitUntilIdle()
            #expect(f.system.actions == [.copy(first + "\n提取码：x7k2\n" + second), .openApplication(cloud.url),
                                         .copy(second + "\n" + first + "\n提取码：x7k2"), .openApplication(cloud.url)])
            f.system.clearCalls()
            session.openLaunchFiles(reverse, handoffOrigin: .external)
            await f.coordinator.waitUntilIdle()
            #expect(f.system.actions.isEmpty)
            #expect(f.coordinator.pendingBatch.map(\.item) == [share(second), share(first, "x7k2")])
            #expect(f.coordinator.pendingBatch.allSatisfy { $0.origin == .external })
            f.coordinator.cancelBatch()

            // The local file needs confirmation. Neither copy may jump across it.
            f.store.value.handoffMode = .local
            let gated = CLIParser.parse(arguments: ["/add", first, f.torrentFile.path, list.path])
            session.openLaunchFiles(gated)
            await f.coordinator.waitUntilIdle()
            #expect(f.system.actions == [.copy(first), .openApplication(cloud.url)])
            #expect(f.coordinator.pending?.item == .torrentFile(f.torrentFile))
            #expect(f.coordinator.queuedCount == 1)
            f.coordinator.cancel()
            await f.coordinator.waitUntilIdle()
            #expect(f.system.actions == [.copy(first), .openApplication(cloud.url),
                                         .copy(second), .openApplication(cloud.url)])
        }
    }

    @Test func lengthLimitNeverProducesAPartialShareOrConsumesAMixedCodeLine() async throws {
        try await withSession { session, f in
            func atLimit(_ suffix: String) -> String {
                let head = "🎞\r\n"
                let count = HandoffRecogniser.maximumTextBytes - head.unicodeScalars.count - suffix.unicodeScalars.count
                return head + String(repeating: " ", count: count) + suffix
            }
            @MainActor func received(_ text: String) -> [HandoffItem] {
                _ = session.handingOffRecognisedItems(in: .init(source: .text(text)))
                defer { f.coordinator.cancelBatch() }
                return f.coordinator.pendingBatch.map(\.item)
            }
            let clipped = atLimit("\r\n" + first + "\r\n" + second + "-abc") + "def"
            let fromClipped = received(clipped)
            #expect(fromClipped == [share(first)])
            let singleLine = String(repeating: " ", count: HandoffRecogniser.maximumTextBytes - first.unicodeScalars.count) + first + "z"
            let fromSingleLine = received(singleLine)
            #expect(fromSingleLine.isEmpty)
            let exact = atLimit("\r\n" + first + "\r\n提取码：ab12")
            let atBoundary = received(exact)
            #expect(atBoundary == [share(first, "ab12")])
            let media = "https://example.invalid/movie.mp4"
            let rest = session.handingOffRecognisedItems(in: .init(source: .text(exact + " " + media)))
            #expect(f.coordinator.pendingBatch.map(\.item) == [share(first)])
            guard case .text(let kept)? = rest?.source else {
                Issue.record("The unconsumed line must stay in the request")
                return
            }
            let keptMediaLine = kept.hasSuffix("\n提取码：ab12 " + media)
            #expect(keptMediaLine)
            f.coordinator.cancelBatch()
        }
    }

    @Test func aURLRowHandsOffEveryShareAndLeavesTheMedia() async throws {
        try await withSession { session, f in
            let row = URL(string: first + "," + second + "?pwd=ab12")!
            let media = URL(string: "https://example.invalid/movie.mp4")!
            let rest = session.handingOffRecognisedItems(in: .init(source: .files([row, media])))
            #expect(f.coordinator.pendingBatch.map(\.item) == [share(first), share(second + "?pwd=ab12", "ab12")])
            guard case .files(let files)? = rest?.source else {
                Issue.record("Lost the ordinary media row")
                return
            }
            #expect(files == [media])
            f.coordinator.cancelBatch()
        }
    }

    @Test func duplicateLinksBindTheirOwnCodesBeforeCoalescing() async throws {
        try await withSession { session, _ in
            for separator in [" ", "\n", "\r\n"] {
                check(first + separator + first + "\n提取码：x7k2", [share(first, "x7k2")], in: session)
                check(first + " 提取码：x7k2" + separator + first + " 密码：x7k2", [share(first, "x7k2")], in: session)
                check(first + " 提取码：x7k2" + separator + first + " 密码：Y123",
                      [share(first, "x7k2"), share(first, "Y123")], in: session)
            }
            check(first + " 提取码：x7k2 " + first + "\n提取码：x7k2", [share(first, "x7k2")], in: session)
            check(first + " 提取码：x7k2\n" + second + "\n" + first + "\n提取码：Y123",
                  [share(first, "x7k2"), share(second), share(first, "Y123")], in: session)
            for joiner in ["-", "_"] {
                let a = first + joiner + "1", b = first + joiner + "2"
                check(a + "\n" + b + "\n提取码：x7k2", [share(a), share(b, "x7k2")], in: session)
            }
        }
    }

    @Test func onePasteCombinesCopiesAroundADirectOpen() async throws {
        try await withSession { session, f in
            let cloud = HandoffCoordinatorTests.cloud
            f.store.value.handoffSkipConfirmation = true
            f.store.value.handoffApplicationBundleID = cloud.bundleIdentifier
            let text = first + "\n" + f.torrentFile.path + "\n" + second + " 提取码：x7k2"
            let took = session.openClipboardAtLaunch(append: false, text: text)
            #expect(took)
            await f.coordinator.waitUntilIdle()
            #expect(f.system.actions == [.copy(first + "\n" + second + "\n提取码：x7k2"), .openApplication(cloud.url),
                                         .open([f.torrentFile], applicationURL: cloud.url)])
            #expect(f.coordinator.waitingCount == 0)
            f.system.clearCalls()
            f.system.handlers["torrent"] = []
            session.openClipboardAtLaunch(append: false, text: text)
            await f.coordinator.waitUntilIdle()
            #expect(f.system.actions == [.copy(first + "\n" + second + "\n提取码：x7k2"), .openApplication(cloud.url),
                                         .reveal([f.torrentFile]), .openApplication(cloud.url)])
            #expect(f.coordinator.waitingCount == 0)
        }
    }

    @Test func separateInputsAndConfirmationBoundariesStaySeparate() async throws {
        try await withSession { session, f in
            let cloud = HandoffCoordinatorTests.cloud
            f.store.value.handoffSkipConfirmation = true
            f.store.value.handoffApplicationBundleID = cloud.bundleIdentifier
            session.openClipboardAtLaunch(append: false, text: first)
            session.openClipboardAtLaunch(append: false, text: second)
            session.openClipboardAtLaunch(append: false, text: first, origin: .external)
            session.openClipboardAtLaunch(append: false, text: second)
            await f.coordinator.waitUntilIdle()
            #expect(f.system.actions == [.copy(first), .openApplication(cloud.url), .copy(second), .openApplication(cloud.url)])
            #expect(f.coordinator.pending?.origin == .external)
            #expect(f.coordinator.queuedCount == 1)
            f.coordinator.cancel()
            await f.coordinator.waitUntilIdle()
            f.system.clearCalls()
            // Only the file has a local candidate. The remembered cloud choice must not silently open that client.
            f.store.value.handoffMode = .local
            session.openClipboardAtLaunch(append: false, text: first + "\n" + f.torrentFile.path + "\n" + second)
            await f.coordinator.waitUntilIdle()
            #expect(f.system.actions == [.copy(first), .openApplication(cloud.url)])
            #expect(f.coordinator.pending?.item == .torrentFile(f.torrentFile))
            #expect(f.coordinator.queuedCount == 1)
        }
    }
}
