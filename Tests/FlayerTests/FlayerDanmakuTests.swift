import AppKit
import Foundation
import QuartzCore
import Testing
@testable import Flayer

@Suite("Danmaku block list")
struct FlayerDanmakuFilterTests {
    @Test func plainWordsMatchCaseInsensitively() {
        let filter = FlayerDanmakuFilter("剧透\nSPOILER， 前方高能")
        #expect(!filter.allows("别剧透啊"))
        #expect(!filter.allows("big spoiler here"))
        #expect(!filter.allows("前方高能！"))
        #expect(filter.allows("好看"))
    }

    @Test func slashedEntriesAreRegularExpressions() {
        let filter = FlayerDanmakuFilter("/^2{3,}$/\n/(哈){4}/")
        #expect(!filter.allows("2222"))
        #expect(filter.allows("22"), "Below the repetition count")
        #expect(!filter.allows("哈哈哈哈哈"))
        #expect(filter.allows("哈哈"))
    }

    @Test func invalidPatternsAreReportedAndIgnored() {
        let filter = FlayerDanmakuFilter("/(/\n好")
        #expect(filter.invalidPatterns == ["/(/"])
        #expect(!filter.allows("好的"), "The valid entry still applies")
        #expect(filter.allows("(fine)"))
    }

    @Test func emptyListAllowsEverything() {
        let filter = FlayerDanmakuFilter(" \n , ")
        #expect(filter.isEmpty)
        #expect(filter.allows("anything"))
    }
}

/// Comments follow playback: pausing freezes the comment clock (scrolling and fixed
/// comments alike), resuming continues from the same instant, and on-demand comments
/// move at the playback rate.
@Suite("Danmaku follows playback", .serialized)
@MainActor struct FlayerDanmakuPlaybackTests {
    /// Comment layers need a window: outside one, Core Animation completes their animations
    /// (and runs the removal blocks) as soon as they are committed.
    ///
    /// By default the comment clock is frozen at the layer level (root layer speed 0, `paused` untouched so comments
    /// are still shown): Core Animation then never completes the comment animations, so the removal blocks never run
    /// and counts cannot depend on how long the shared main actor takes to get from `feed` to the count.
    /// The two clock tests pass `frozenClock: false` and measure the running clock.
    private func view(frozenClock: Bool = true) -> FlayerDanmakuView {
        let window = NSWindow(contentRect: NSRect(x: -4000, y: -4000, width: 800, height: 450), styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        let view = FlayerDanmakuView(frame: NSRect(x: 0, y: 0, width: 800, height: 450))
        window.contentView = view
        window.orderBack(nil)
        Self.windows.append(window)
        if frozenClock { view.layer?.speed = 0 }
        return view
    }
    /// Keeps the off-screen windows alive for the rest of the test process.
    private static var windows: [NSWindow] = []

    private func feed(_ view: FlayerDanmakuView, _ items: [FlayerDanmakuItem]) async {
        let (stream, continuation) = AsyncStream<FlayerDanmakuItem>.makeStream()
        view.attach(stream)
        for item in items { continuation.yield(item) }
        continuation.finish()
        await view.task?.value
    }

    private func comments(_ view: FlayerDanmakuView) -> Int { view.layer?.sublayers?.count ?? 0 }

    @Test func pausingFreezesTheClockAndResumingContinuesIt() async throws {
        let view = view(frozenClock: false)
        view.paused = true
        let frozen = view.clockTime
        try await Task.sleep(nanoseconds: 120_000_000)
        #expect(abs(view.clockTime - frozen) < 0.001, "Paused clock does not move")
        #expect(view.layer?.speed == 0)
        view.paused = false
        #expect(abs(view.clockTime - frozen) < 0.02, "Resuming continues from where it stopped")
        try await Task.sleep(nanoseconds: 120_000_000)
        #expect(view.clockTime - frozen > 0.08)
    }

    @Test func playbackRateScalesTheClock() async throws {
        let view = view(frozenClock: false)
        view.rate = 2
        let start = view.clockTime, wall = CACurrentMediaTime()
        try await Task.sleep(nanoseconds: 200_000_000)
        let ratio = (view.clockTime - start) / (CACurrentMediaTime() - wall)
        #expect(abs(ratio - 2) < 0.1, "Ratio \(ratio)")
        #expect(view.layer?.speed == 2)
        view.paused = true
        #expect(view.layer?.speed == 0)
        view.paused = false
        #expect(view.layer?.speed == 2, "Resume keeps the playback rate")
    }

    @Test func blockedAndPausedCommentsAreNotShown() async throws {
        let view = view()
        view.filter = FlayerDanmakuFilter("剧透")
        await feed(view, [.init(id: "1", text: "精彩", time: 0), .init(id: "2", text: "剧透预警", time: 0),
                              .init(id: "3", text: "顶部", mode: .top, time: 0)])
        #expect(comments(view) == 2, "The blocked comment is dropped")
        view.paused = true
        await feed(view, [.init(id: "4", text: "暂停时到达", time: 0)])
        #expect(comments(view) == 0, "attach() clears; nothing new appears while paused")
    }

    /// The lane tests run on a fixed lane clock, so counts depend only on area, density, lane height and
    /// the filter rules, never on how quickly the main actor delivers the comments.
    @Test func densityLimitsScrollingLanes() async throws {
        let full = view(), sparse = view()
        full.speed = 0.25; sparse.speed = 0.25
        full.timeSource = { 100 }; sparse.timeSource = { 100 }
        sparse.density = 0.25
        let burst = (0..<40).map { FlayerDanmakuItem(id: "\($0)", text: "第 \($0) 条弹幕", time: 0) }
        await feed(full, burst)
        await feed(sparse, burst)
        #expect(comments(full) == 7, "450 pt × 50% area ÷ 30 pt lanes")
        #expect(comments(sparse) == 1, "A quarter of seven lanes")
    }

    @Test func fontScaleEnlargesLanes() async throws {
        let view = view()
        view.speed = 0.25
        view.timeSource = { 100 }
        view.fontScale = 1.5
        let burst = (0..<40).map { FlayerDanmakuItem(id: "\($0)", text: "第 \($0) 条弹幕", time: 0) }
        await feed(view, burst)
        #expect(comments(view) == 5, "225 pt ÷ 45 pt lanes")
    }

    /// Fills the seven lanes at clock 100, then offers one more comment at `offset` seconds from the moment
    /// the first lane frees (tail clear of the right edge: duration × (width + 24) ÷ (view width + width)).
    private func commentsAfterLaneFreeing(offset: Double) async -> Int {
        let view = view()
        view.speed = 0.25
        var calls = 0
        view.timeSource = { [unowned view] in
            calls += 1
            guard calls > 7 else { return 100 }
            let width = Double(view.layer?.sublayers?.first?.frame.width ?? 0)
            return 100 + 32 * (width + 24) / (800 + width) + offset
        }
        await feed(view, (0..<8).map { FlayerDanmakuItem(id: "\($0)", text: "同样的弹幕", time: 0) })
        return comments(view)
    }

    @Test func aLaneIsReusedOnceItsCommentHasClearedTheEdge() async throws {
        #expect(await commentsAfterLaneFreeing(offset: 0.01) == 8, "Just after the free time the first lane takes the eighth comment")
    }

    @Test func aLaneIsNotReusedJustBeforeItFrees() async throws {
        #expect(await commentsAfterLaneFreeing(offset: -0.01) == 7, "Just before the free time all seven lanes are still taken")
    }
}

@Suite("Local danmaku files", .serialized)
@MainActor struct FlayerDanmakuFileTests {
    @Test func xmlAndASSFilesLoadIntoTheOnDemandTimeline() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("Flayer-danmaku-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let c = PlaybackCoordinator(configuration: .init(softwareRendering: true, audioEnabled: false, persistHistory: false),
            playlist: PlaylistStore(fileURL: folder.appendingPathComponent("playlist.json")),
            library: MediaLibrary(databaseURL: folder.appendingPathComponent("library.sqlite")))
        let session = FlayerSession(controller: c)
        session.ui.danmakuEnabled = false
        let unopened = folder.appendingPathComponent("unopened.xml")
        try Data(#"<i><d p="1,1,25,16777215,0,0,x,a">无主</d></i>"#.utf8).write(to: unopened)
        #expect(await session.loadDanmakuFile(unopened) == nil, "Comments need the video they belong to")
        let ffmpeg = try #require(BackendToolLocator.executable("ffmpeg"))
        let video = folder.appendingPathComponent("第01话.mp4")
        #expect(try await BackendProcess.run(executable: ffmpeg, arguments: ["-v","error","-f","lavfi","-i","testsrc2=duration=3:size=160x120:rate=10","-c:v","libx264",video.path]).status == 0)
        try await c.open(.init(source: .url(video), autoplay: false, enginePreference: .mpv))

        let xml = folder.appendingPathComponent("第01话.xml")
        try Data(#"<i><d p="3,1,25,16777215,0,0,x,a">第三秒</d><d p="1,5,25,16711680,0,0,x,b">第一秒</d></i>"#.utf8).write(to: xml)
        #expect(await session.loadDanmakuFile(xml) == 2)
        let loaded = try #require(session.ui.vodDanmaku)
        #expect(loaded.title == "第01话")
        #expect(loaded.items.map(\.text) == ["第一秒", "第三秒"], "Sorted by media time")
        #expect(session.ui.danmakuEnabled, "Loading a file turns danmaku on")

        let ass = folder.appendingPathComponent("comments.ass")
        try #"Dialogue: 0,0:00:02.00,0:00:06.00,Default,,0,0,0,,{\an8}置顶"#.write(to: ass, atomically: true, encoding: .utf8)
        #expect(await session.loadDanmakuFile(ass) == 1)
        #expect(session.ui.vodDanmaku?.items.first?.mode == .top)

        let broken = folder.appendingPathComponent("broken.xml")
        try Data("<i><d p=".utf8).write(to: broken)
        #expect(await session.loadDanmakuFile(broken) == nil)
        #expect(session.ui.vodDanmaku?.title == "comments", "A failed load keeps the previous comments")
        #expect(session.ui.osd?.text.hasPrefix("无法读取弹幕文件") == true)

        let empty = folder.appendingPathComponent("empty.xml")
        try Data("<i></i>".utf8).write(to: empty)
        #expect(await session.loadDanmakuFile(empty) == 0)
        await c.shutdown(); c.library.close()
    }

    @Test func danmakuPreferencesRoundTripAndDefault() throws {
        var preferences = FlayerPreferences()
        preferences.danmakuBlockList = "剧透\n/^6+$/"
        preferences.danmakuFontScale = 1.2
        let decoded = try JSONDecoder().decode(FlayerPreferences.self, from: JSONEncoder().encode(preferences))
        #expect(decoded.danmakuBlockList == "剧透\n/^6+$/")
        #expect(decoded.danmakuFontScale == 1.2)
        let old = try JSONDecoder().decode(FlayerPreferences.self, from: Data("{}".utf8))
        #expect(old.danmakuDensity == 1 && old.danmakuBlockList == "", "Older settings files get defaults")
    }
}
