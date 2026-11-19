import AppKit
import Foundation
import Testing
@testable import Flayer

/// Fixes from the 2026-11-05 independent review: state that belongs to one file or one
/// open must not leak into the next, whichever path started it.
@Suite("Per-file state does not leak", .serialized)
@MainActor struct FlayerReviewFixTests {
    private func fixture() async throws -> (PlaybackCoordinator, FlayerSession, URL, URL, URL) {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("Flayer-review-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let ffmpeg = try #require(BackendToolLocator.executable("ffmpeg"))
        let first = folder.appendingPathComponent("01 第一集.mp4"), second = folder.appendingPathComponent("02 第二集.mp4")
        for file in [first, second] {
            #expect(try await BackendProcess.run(executable: ffmpeg, arguments: ["-v","error","-f","lavfi","-i","testsrc2=duration=6:size=160x120:rate=10","-c:v","libx264",file.path]).status == 0)
        }
        let c = PlaybackCoordinator(configuration: .init(softwareRendering: true, audioEnabled: false, persistHistory: false),
            playlist: PlaylistStore(fileURL: folder.appendingPathComponent("playlist.json")),
            library: MediaLibrary(databaseURL: folder.appendingPathComponent("library.sqlite")))
        return (c, FlayerSession(controller: c), folder, first, second)
    }

    private func wait(_ predicate: () -> Bool) async throws {
        for _ in 0..<600 { if predicate() { return }; try await Task.sleep(nanoseconds: 10_000_000) }
        throw MPVBackendError.timedOut
    }

    private func danmakuFile(_ folder: URL, _ name: String, count: Int) throws -> URL {
        let url = folder.appendingPathComponent(name)
        let rows = (0..<count).map { #"<d p="\#(Double($0) / 10),1,25,16777215,0,0,x,\#(name)\#($0)">第\#($0)条</d>"# }.joined()
        try Data(("<i>" + rows + "</i>").utf8).write(to: url)
        return url
    }

    @Test func anOpenFailureStopsShowingOnceAnythingElseOpensOrCloses() async throws {
        let (c, session, folder, first, _) = try await fixture()
        defer { try? FileManager.default.removeItem(at: folder) }
        session.open(.init(source: .url(folder.appendingPathComponent("missing.mp4")), autoplay: false))
        try await wait { session.openFailure != nil }
        // Finder, the queue or a command open files without going through session.open.
        try await c.open(.init(source: .url(first), autoplay: false, enginePreference: .mpv))
        #expect(session.currentError == nil, "The old failure does not cover the file now playing")
        c.close()
        #expect(session.openFailure == nil, "…nor come back on the home page")
        session.report(FlayerError(category: .engineUnavailable, message: "切换内核失败"))
        #expect(session.currentError?.message == "切换内核失败", "Errors reported for the current playback still show")
        await c.shutdown(); c.library.close()
    }

    @Test func loadedCommentsStayWithTheirFile() async throws {
        let (c, session, folder, first, second) = try await fixture()
        defer { try? FileManager.default.removeItem(at: folder) }
        try await c.open(.init(source: .files([first, second]), autoplay: false, enginePreference: .mpv))
        #expect(await session.loadDanmakuFile(try danmakuFile(folder, "第一集.xml", count: 5)) == 5)
        #expect(session.ui.vodDanmaku?.belongs(to: first) == true)
        // Reopening the same file (repeat one) keeps them.
        try await c.open(.init(source: .url(first), autoplay: false, enginePreference: .mpv))
        try await Task.sleep(nanoseconds: 100_000_000)
        #expect(session.ui.vodDanmaku != nil)
        // Next in the queue, opened by the coordinator rather than session.open.
        try await c.open(.init(source: .url(second), autoplay: false, enginePreference: .mpv))
        try await wait { session.ui.vodDanmaku == nil }
        await c.shutdown(); c.library.close()
    }

    @Test func seekingClearsTheCommentsOnScreen() async throws {
        let (c, session, folder, first, _) = try await fixture()
        defer { try? FileManager.default.removeItem(at: folder) }
        try await c.open(.init(source: .url(first), autoplay: false, enginePreference: .mpv))
        let before = session.ui.danmakuEpoch
        c.seek(.absolute(3))
        try await wait { session.ui.danmakuEpoch != before }
        let afterSeek = session.ui.danmakuEpoch
        c.stop()   // pause + back to 0: comments from 3 s must not wait frozen over frame 0
        try await wait { session.ui.danmakuEpoch != afterSeek }
        await c.shutdown(); c.library.close()
    }

    @Test func theLaterDanmakuPickWinsEvenIfAnEarlierOneFinishesLast() async throws {
        let (c, session, folder, first, _) = try await fixture()
        defer { try? FileManager.default.removeItem(at: folder) }
        try await c.open(.init(source: .url(first), autoplay: false, enginePreference: .mpv))
        let large = try danmakuFile(folder, "大文件.xml", count: 40_000), small = try danmakuFile(folder, "正确的.xml", count: 3)
        async let slow = session.loadDanmakuFile(large)
        try await Task.sleep(nanoseconds: 1_000_000)
        async let fast = session.loadDanmakuFile(small)
        let (slowCount, fastCount) = await (slow, fast)
        #expect(fastCount == 3)
        #expect(slowCount == nil, "The superseded load reports nothing")
        #expect(session.ui.vodDanmaku?.title == "正确的")
        await c.shutdown(); c.library.close()
    }

    @Test func aFailureSupersededWhileCleaningUpIsACancellation() async throws {
        let (c, session, folder, _, _) = try await fixture()
        defer { try? FileManager.default.removeItem(at: folder) }
        let broken = folder.appendingPathComponent("broken.mkv")
        try Data((0..<65_536).map { UInt8(truncatingIfNeeded: $0 &* 7919) }).write(to: broken)
        // The open really fails (mpv rejects the file); while it stops the engine, ⌘W / the queue moves on.
        c.willCleanUpFailedOpen = { c.close() }
        do {
            try await c.open(.init(source: .url(broken), autoplay: true, enginePreference: .mpv))
            Issue.record("Random bytes must not open")
        } catch is CancellationError {
        } catch {
            Issue.record("A failure superseded during cleanup must surface as a cancellation, got \(error)")
        }
        if case .failed = c.model.phase { Issue.record("The superseded open must not mark the newer state as failed") }
        // Through the session: nothing stale reaches the error card.
        c.willCleanUpFailedOpen = { c.close() }
        await session.open(.init(source: .url(broken), autoplay: true, enginePreference: .mpv)).value
        #expect(session.currentError == nil && session.openFailure == nil)
        // Without supersession the same file still reports its failure.
        await session.open(.init(source: .url(broken), autoplay: true, enginePreference: .mpv)).value
        #expect(session.currentError?.category == .decoderFailure)
        if case .failed(let error) = c.model.phase { #expect(error.category == .decoderFailure) } else { Issue.record("Expected the failure card") }
        await c.shutdown(); c.library.close()
    }

    @Test func launchFilesQueuePlaylistEntriesOnce() async throws {
        let (c, session, folder, first, second) = try await fixture()
        defer { try? FileManager.default.removeItem(at: folder) }
        let playlist = folder.appendingPathComponent("剧集.m3u")
        try "#EXTM3U\n\(first.lastPathComponent)\n\(second.lastPathComponent)\n".write(to: playlist, atomically: true, encoding: .utf8)
        // What CLIParser gives for `Flayer 剧集.m3u`: the entries plus the playlist file itself.
        let options = CLIParser.parse(arguments: [playlist.path])
        #expect(options.playlistFiles.contains(playlist))
        #expect(session.openLaunchFiles(options))
        try await wait { c.model.media != nil }
        #expect(c.playlist.items.map(\.url.lastPathComponent) == [first.lastPathComponent, second.lastPathComponent],
                "The .m3u is not queued again after its own entries")
        await c.shutdown(); c.library.close()
    }

    @Test func aLocalHLSPlaylistGivenAtLaunchPlaysAsTheStream() async throws {
        let (c, session, folder, _, _) = try await fixture()
        defer { try? FileManager.default.removeItem(at: folder) }
        let ffmpeg = try #require(BackendToolLocator.executable("ffmpeg"))
        let stream = folder.appendingPathComponent("out.m3u8")
        #expect(try await BackendProcess.run(executable: ffmpeg, arguments: ["-v","error","-f","lavfi","-i","testsrc2=duration=4:size=160x120:rate=10",
            "-c:v","libx264","-f","hls","-hls_time","1","-hls_playlist_type","vod",stream.path]).status == 0)
        let options = CLIParser.parse(arguments: [stream.path])
        #expect(options.directItems == [stream], "Forwarded and reopened as the playlist itself, not its entries as well")
        #expect(session.openLaunchFiles(options))
        try await wait { c.model.media != nil }
        #expect(c.originalSource?.url == stream, "The stream plays, not out0.ts picked up as a similar file")
        await c.shutdown(); c.library.close()
    }

    @Test func aRemotePlaylistLinkAtLaunchStreamsInsteadOfBeingDownloaded() async throws {
        let (c, session, folder, _, _) = try await fixture()
        defer { try? FileManager.default.removeItem(at: folder) }
        let link = URL(string: "https://example.invalid/live/index.m3u8")!
        #expect(session.openLaunchFiles(CLIParser.parse(arguments: [link.absoluteString])))
        try await wait { c.lastOpenRequest != nil }
        if case .playlist = c.lastOpenRequest?.source { Issue.record("A remote .m3u8 must stream through mpv, not be fetched as a playlist") }
        c.cancelOpen()
        await c.shutdown(); c.library.close()
    }

    @Test func aForwardedCommandLineResolvesInTheSendersDirectory() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("Flayer-review-" + UUID().uuidString)
        let season = folder.appendingPathComponent("Season 1", isDirectory: true)
        try FileManager.default.createDirectory(at: season, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        for name in ["e1.mkv", "e2.mkv"] { try Data().write(to: season.appendingPathComponent(name)) }
        let options = CLIParser.parse(arguments: ["Season 1", "/sub=cc.srt"], currentDirectory: folder.path)
        #expect(options.files.map(\.url.lastPathComponent).sorted() == ["e1.mkv", "e2.mkv"], "The folder expands as in a local launch")
        #expect(options.subtitleURLs.first?.path == folder.appendingPathComponent("cc.srt").path)
        let signed = "https://example.com/live/index.m3u8?token=abc&expires=1"
        let link = CLIParser.parse(arguments: [signed])
        #expect(link.files.first?.url.absoluteString == signed && link.files.first?.kind == .url, "A query string is not a wildcard")
    }

    @Test func launchSwitchesKeepTheirMeaning() async throws {
        let (c, session, folder, first, second) = try await fixture()
        defer { try? FileManager.default.removeItem(at: folder) }
        // /sort on a lone playlist: the sorted entries are queued, not the file re-read in its own order.
        let playlist = folder.appendingPathComponent("list.m3u")
        try "\(second.path)\n\(first.path)\n".write(to: playlist, atomically: true, encoding: .utf8)
        #expect(session.openLaunchFiles(CLIParser.parse(arguments: ["/sort", playlist.path])))
        try await wait { c.model.media != nil && c.playlist.items.count == 2 }
        #expect(c.playlist.items.map(\.url.lastPathComponent) == [first.lastPathComponent, second.lastPathComponent])
        // /add appends without touching what plays: position, loaded comments, no resume jump.
        let playing = try #require(c.model.media?.sourceURL)
        #expect(await session.loadDanmakuFile(try danmakuFile(folder, "当前.xml", count: 3)) == 3)
        c.pause()   // a still position, so "not rewound" is exact
        c.seek(.absolute(3)); try await wait { abs(c.model.position - 3) < 0.3 }
        let extra = folder.appendingPathComponent("03 extra.mp4")
        try FileManager.default.copyItem(at: first, to: extra)
        #expect(session.openLaunchFiles(CLIParser.parse(arguments: ["/add", extra.path])))
        try await wait { c.playlist.items.count == 3 }
        try await Task.sleep(nanoseconds: 300_000_000)
        #expect(c.model.media?.sourceURL == playing && c.playlist.items.last?.url.lastPathComponent == "03 extra.mp4")
        #expect(abs(c.model.position - 3) < 0.3, "The current item is not rewound")
        #expect(session.ui.vodDanmaku != nil, "Its comments stay loaded")
        // /add of a playlist that gives nothing leaves playback alone.
        _ = session.openLaunchFiles(CLIParser.parse(arguments: ["/add", folder.appendingPathComponent("gone.m3u").path]))
        try await Task.sleep(nanoseconds: 300_000_000)
        #expect(c.model.media?.sourceURL == playing && c.playlist.items.count == 3)
        await c.shutdown(); c.library.close()
    }

    @Test func seekVolumeAndSubtitleSwitchesApply() async throws {
        let (c, session, folder, first, _) = try await fixture()
        defer { try? FileManager.default.removeItem(at: folder) }
        let subtitle = folder.appendingPathComponent("cue.srt")
        try "1\n00:00:00,000 --> 00:00:05,000\n字幕\n".write(to: subtitle, atomically: true, encoding: .utf8)
        let options = CLIParser.parse(arguments: ["/seek=2", "/volume=40", "/sub=cue.srt", first.lastPathComponent], currentDirectory: folder.path)
        #expect(session.openLaunchFiles(options))
        try await wait { c.model.media != nil }
        try await wait { abs(c.model.position - 2) < 0.3 }
        try await wait { abs(c.model.volume - 0.4) < 0.01 }
        try await wait { c.model.tracks.contains(where: { (track: FlayerTrack) in track.id.kind == .subtitle }) }
        await c.shutdown(); c.library.close()
    }

    @Test func directItemsListWhatTheCommandLineNamed() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("Flayer-review-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let movie = folder.appendingPathComponent("a.mkv"), list = folder.appendingPathComponent("b.m3u")
        try Data().write(to: movie)
        try "\(movie.path)\n".write(to: list, atomically: true, encoding: .utf8)
        let options = CLIParser.parse(arguments: [movie.path, list.path, "https://example.com/live.m3u8"])
        #expect(options.directItems == [movie, list, URL(string: "https://example.com/live.m3u8")!])
        #expect(options.files.count == 3, "The playlist's entry is still expanded for the classic player")
    }

    @Test func anUnreadablePlaylistSaysSo() async throws {
        let (c, session, folder, _, _) = try await fixture()
        defer { try? FileManager.default.removeItem(at: folder) }
        await session.open(.init(source: .playlist(folder.appendingPathComponent("gone.m3u")), autoplay: false)).value
        #expect(session.openFailure?.category == .fileNotFound)
        #expect(session.openFailure?.message == "无法读取播放列表")
        await c.shutdown(); c.library.close()
    }

    @Test func commentsDownloadedForAnEarlierFileAreDropped() async throws {
        let (c, session, folder, first, second) = try await fixture()
        defer { try? FileManager.default.removeItem(at: folder) }
        try await c.open(.init(source: .url(first), autoplay: false, enginePreference: .mpv))
        let items = [FlayerDanmakuItem(id: "1", text: "第一集的弹幕", time: 1)]
        let slow = session.beginDanmakuLoad()   // 弹弹play download for episode 1 starts…
        try await c.open(.init(source: .url(second), autoplay: false, enginePreference: .mpv))   // …auto-advance moves on
        #expect(!session.applyDanmaku(items, title: "第一集", for: first, load: slow))
        #expect(session.ui.vodDanmaku == nil)
        let older = session.beginDanmakuLoad(), newer = session.beginDanmakuLoad()
        #expect(session.applyDanmaku(items, title: "后选的", for: second, load: newer))
        #expect(!session.applyDanmaku(items, title: "先选的", for: second, load: older), "An older request finishing last does not replace the newer one")
        #expect(session.ui.vodDanmaku?.title == "后选的")
        await c.shutdown(); c.library.close()
    }

    @Test func aReleasedSessionIsFreed() async throws {
        let (c, _, folder, first, _) = try await fixture()
        defer { try? FileManager.default.removeItem(at: folder) }
        weak var released: FlayerSession?
        do {
            let session = FlayerSession(controller: c)
            released = session
            try await c.open(.init(source: .url(first), autoplay: false, enginePreference: .mpv))
        }
        // Nothing else holds it: its media observer and event loop must not keep it alive.
        for _ in 0..<200 where released != nil { try await Task.sleep(nanoseconds: 10_000_000) }
        #expect(released == nil, "A parked observation task still holds the session")
        await c.shutdown(); c.library.close()
    }

    @Test func snapshotsTakenTogetherGetDistinctNames() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("Flayer-review-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let c = PlaybackCoordinator(configuration: .init(softwareRendering: true, audioEnabled: false, persistHistory: false),
            playlist: PlaylistStore(fileURL: folder.appendingPathComponent("playlist.json")),
            library: MediaLibrary(databaseURL: folder.appendingPathComponent("library.sqlite")))
        defer { c.library.close() }
        let system = try #require(c.commandRuntime?.systemService)
        let a = system.reserveCaptureFileName(extension: "png"), b = system.reserveCaptureFileName(extension: "png")
        #expect(a != b, "Same second, same position: the second capture gets ' (2)'")
        system.releaseCaptureFileName(a); system.releaseCaptureFileName(b)
        #expect(system.reserveCaptureFileName(extension: "png") == a, "Released names are free again")
    }

    @Test func launchedCommandErrorsKeepTheirReadableText() {
        let readable = CaptureError.pixelBufferUnavailable
        let shown = CommandCatalogRuntime.commandFailure(readable)
        #expect(shown.message == readable.localizedDescription, "\(shown.message)")
        let technical = CommandCatalogRuntime.commandFailure(POSIXError(.EEXIST))
        #expect(technical.message == "命令执行失败，请重试。" && technical.detail?.isEmpty == false)
    }
}
