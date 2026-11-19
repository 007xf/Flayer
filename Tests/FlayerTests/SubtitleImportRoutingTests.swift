import AppKit
import Foundation
import Testing
@testable import Flayer

/// Subtitle files that arrive with (or instead of) media, the composed sub-ass-override
/// value, and a subtitle style that must survive while no mpv core exists.
@Suite("Subtitle import routing and style state", .serialized)
@MainActor struct SubtitleImportRoutingTests {
    private nonisolated static let nativeEnabled = ProcessInfo.processInfo.environment["FLAYER_NATIVE_COMMAND_ACCEPTANCE"] == "1"

    private func coordinator(_ folder: URL) -> PlaybackCoordinator {
        PlaybackCoordinator(configuration: .init(softwareRendering: true, audioEnabled: false, persistHistory: false),
            playlist: PlaylistStore(fileURL: folder.appendingPathComponent("playlist.json")),
            library: MediaLibrary(databaseURL: folder.appendingPathComponent("library.sqlite")))
    }

    private func temporaryFolder() throws -> URL {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("Flayer-sub-routing-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        return folder
    }

    @Test func subtitlesAreSeparatedFromMediaAndVobSubKeepsOnlyItsIndex() {
        let base = URL(fileURLWithPath: "/tmp/flayer-routing", isDirectory: true)
        let files = ["a.mkv", "a.zh.ass", "a.idx", "a.sub", "cover.jpg", "list.m3u", "b.SRT", "c.sub"].map { base.appendingPathComponent($0) }
        let parts = SubtitleImportRouting.partition(files)
        #expect(parts.media.map(\.lastPathComponent) == ["a.mkv", "cover.jpg", "list.m3u"])
        #expect(parts.subtitles.map(\.lastPathComponent) == ["a.zh.ass", "a.idx", "b.SRT", "c.sub"],
                "A .sub without its .idx is a MicroDVD subtitle and stays")
        #expect(SubtitleImportRouting.isSubtitleOnly([base.appendingPathComponent("Show.S01E03.ass")]))
        #expect(!SubtitleImportRouting.isSubtitleOnly([base.appendingPathComponent("Show.S01E03.ass"), base.appendingPathComponent("Show.S01E03.mkv")]))
        #expect(!SubtitleImportRouting.isSubtitleOnly([]))
        #expect(!SubtitleImportRouting.isSubtitle(URL(string: "https://example.com/a.srt")!), "Only local files attach")
        #expect(!SubtitleImportRouting.isSubtitle(base.appendingPathComponent("Subs", isDirectory: true)))
    }

    @Test func severalEpisodesTakeOnlyTheFirstEpisodesSubtitles() {
        let base = URL(fileURLWithPath: "/tmp/flayer-episodes", isDirectory: true)
        func file(_ name: String) -> URL { base.appendingPathComponent(name) }
        let batch = ["Show 01.mkv", "Show 01.chs.ass", "Show 02.mkv", "Show 02.ass", "Show 010.ass", "SHOW 01 extra.srt"].map(file)
        let routing = FlayerSession.routeFiles(batch)
        guard case .files(let media) = routing.media else { Issue.record("Expected a file batch"); return }
        #expect(media.map(\.lastPathComponent) == ["Show 01.mkv", "Show 02.mkv"])
        #expect(routing.subtitles.map(\.lastPathComponent) == ["Show 01.chs.ass", "SHOW 01 extra.srt"],
                "ep02 and ep010 subtitles are left to their own episodes")
        #expect(routing.byItem[file("Show 02.mkv")] == [file("Show 02.ass")], "ep02's subtitle waits for ep02")
        #expect(routing.skipped == [file("Show 010.ass")], "ep010 is not in the batch")
        // One media item takes every subtitle; subtitles alone attach to what plays.
        #expect(FlayerSession.routeFiles([file("a.mkv"), file("b.ass")]).subtitles.map(\.lastPathComponent) == ["b.ass"])
        let alone = FlayerSession.routeFiles([file("Show 02.ass")])
        #expect(alone.media == nil && alone.subtitles.count == 1)
        #expect(SubtitleImportRouting.belongs(file("[Group] Show - 01.ass"), to: file("[Group] Show - 01 [1080p].mkv")))
        #expect(!SubtitleImportRouting.belongs(file("ep10.ass"), to: file("ep1.mkv")))
        #expect(SubtitleImportRouting.belongs(file("EP01.ASS"), to: file("ep01.mkv")))
    }

    @Test func subtitlesNamedAfterNoItemGoWithTheFirstOne() {
        let base = URL(fileURLWithPath: "/tmp/flayer-batch", isDirectory: true)
        func file(_ name: String) -> URL { base.appendingPathComponent(name) }
        func assign(_ subtitles: [String], _ media: [String]) -> SubtitleImportRouting.Assignment {
            SubtitleImportRouting.assign(subtitles.map(file), to: media.map(file))
        }
        // A generic name matches no part: it goes with the first one instead of disappearing.
        let parts = assign(["chs.srt", "movie-CD3.srt"], ["movie-CD1.avi", "movie-CD2.avi"])
        #expect(parts.first == [file("chs.srt")] && parts.byItem[file("movie-CD1.avi")] == [file("chs.srt")])
        #expect(parts.skipped == [file("movie-CD3.srt")], "A third part is not the first one's")

        // Names that share only the episode word with the media still find their episode.
        let web = ["Show.S01E01.1080p.WEB.mkv", "Show.S01E02.1080p.WEB.mkv"]
        let episodes = assign(["Show.S01E01.zh.ass", "Show.S01E02.zh.ass", "Show.S01E05.zh.ass", "Show.zh.ass"], web)
        #expect(episodes.first == [file("Show.S01E01.zh.ass"), file("Show.zh.ass")])
        #expect(episodes.byItem[file(web[1])] == [file("Show.S01E02.zh.ass")])
        #expect(episodes.skipped == [file("Show.S01E05.zh.ass")])
        let group = assign(["[Group] Show - 02 [CHS].ass", "Show 01-02.ass"], ["[Group] Show - 01 [1080p].mkv", "[Group] Show - 02 [1080p].mkv"])
        #expect(group.byItem[file("[Group] Show - 02 [1080p].mkv")] == [file("[Group] Show - 02 [CHS].ass")])
        #expect(group.first == [file("Show 01-02.ass")], "A name carrying two episodes is not either one's")
        // Unrelated films: a subtitle with a number of its own is not taken for another episode.
        #expect(assign(["chs1.srt"], ["Inception.mkv", "Interstellar.mkv"]).first == [file("chs1.srt")])
        #expect(assign(["03.srt"], ["01.mkv", "02.mkv"]).skipped == [file("03.srt")])
        #expect(assign(["a.srt"], ["only.mkv"]).first == [file("a.srt")], "One media item takes every subtitle")

        // What is not attached now is named on screen.
        #expect(FlayerSession.unattachedSubtitlesNotice(byItem: parts.byItem, first: parts.first, skipped: parts.skipped)
                == "未加载与所开视频都不对应的字幕：movie-CD3.srt")
        let waiting = assign(["Show.S01E01.zh.ass", "Show.S01E02.zh.ass"], web)
        #expect(FlayerSession.unattachedSubtitlesNotice(byItem: waiting.byItem, first: waiting.first, skipped: waiting.skipped)
                == "其余字幕将在对应的视频播放时加载：Show.S01E02.zh.ass")
        let none = assign(["Show.S01E01.zh.ass"], web)
        #expect(FlayerSession.unattachedSubtitlesNotice(byItem: none.byItem, first: none.first, skipped: none.skipped) == nil)
    }

    /// The episode number is found by its shape wherever it sits in the name and compared by value.
    @Test func episodeNumbersAreFoundAnywhereAndComparedByValue() {
        let base = URL(fileURLWithPath: "/tmp/flayer-batch", isDirectory: true)
        func file(_ name: String) -> URL { base.appendingPathComponent(name) }
        func assign(_ subtitles: [String], _ media: [String]) -> SubtitleImportRouting.Assignment {
            SubtitleImportRouting.assign(subtitles.map(file), to: media.map(file))
        }
        // A fansub pack named after another group: episodes outside the batch go nowhere instead of
        // piling onto the first item (where the last one loaded would stay selected).
        let video = ["[VCB-Studio] Frieren [01][Ma10p_1080p].mkv", "[VCB-Studio] Frieren [02][Ma10p_1080p].mkv"]
        let pack = assign(["[SweetSub] Frieren [01][CHS].ass", "[SweetSub] Frieren [02][CHS].ass",
                           "[SweetSub] Frieren [03][CHS].ass", "[SweetSub] Frieren [28][CHS].ass"], video)
        #expect(pack.first == [file("[SweetSub] Frieren [01][CHS].ass")])
        #expect(pack.byItem[file(video[1])] == [file("[SweetSub] Frieren [02][CHS].ass")])
        #expect(pack.skipped == [file("[SweetSub] Frieren [03][CHS].ass"), file("[SweetSub] Frieren [28][CHS].ass")])
        #expect(FlayerSession.unattachedSubtitlesNotice(byItem: pack.byItem, first: pack.first, skipped: pack.skipped)
                == "未加载与所开视频都不对应的字幕：[SweetSub] Frieren [03][CHS].ass、[SweetSub] Frieren [28][CHS].ass")

        // Zero padding does not make an item's own subtitle another episode.
        let unpadded = assign(["Show - 1.ass", "Show - 2.ass", "Show - 3.ass"], ["Show - 01.mkv", "Show - 02.mkv"])
        #expect(unpadded.first == [file("Show - 1.ass")] && unpadded.byItem[file("Show - 02.mkv")] == [file("Show - 2.ass")])
        #expect(unpadded.skipped == [file("Show - 3.ass")])
        let padded = assign(["Show - 001.ass", "Show - 2.ass"], ["Show - 1.mkv", "Show - 02.mkv"])
        #expect(padded.first == [file("Show - 001.ass")] && padded.byItem[file("Show - 02.mkv")] == [file("Show - 2.ass")])
        let seasons = assign(["Show.S1E1.zh.ass", "Show.S1E2.zh.ass", "Show.S1E5.zh.ass"], ["Show.S01E01.WEB.mkv", "Show.S01E02.WEB.mkv"])
        #expect(seasons.first == [file("Show.S1E1.zh.ass")] && seasons.byItem[file("Show.S01E02.WEB.mkv")] == [file("Show.S1E2.zh.ass")])
        #expect(seasons.skipped == [file("Show.S1E5.zh.ass")])

        // Another number in the name is not the episode: the one after the series words is.
        let season2 = ["[Group] Show Season 2 - 01 [1080p].mkv", "[Group] Show Season 2 - 02 [1080p].mkv"]
        #expect(assign(["[Other] Show Season 2 - 03.ass"], season2).skipped == [file("[Other] Show Season 2 - 03.ass")],
                "Season 2 is not episode 02")
        #expect(assign(["[Other] Show Season 2 - 1.ass"], season2).first == [file("[Other] Show Season 2 - 1.ass")])
        // Audio channels are a decimal number, never episode 1.
        #expect(assign(["[Sub] Show - 03 [DDP5.1].ass"], ["Show - 01.mkv", "Show - 02.mkv"]).skipped == [file("[Sub] Show - 03 [DDP5.1].ass")])
        #expect(assign(["03 [5.1].srt"], ["01.mkv", "02.mkv"]).skipped == [file("03 [5.1].srt")])

        #expect(SubtitleImportRouting.words(file("Show DDP5.1 - 12.5 [AAC2.0].mkv")) == ["show", "ddp5.1", "12.5", "aac2.0"])
        #expect(SubtitleImportRouting.words(file("Show.S01E01.1080p.WEB.mkv")) == ["show", "s01e01", "1080p", "web"])
        #expect(SubtitleImportRouting.NumberedWord("1") == SubtitleImportRouting.NumberedWord("01"))
        #expect(SubtitleImportRouting.NumberedWord("s1e1") == SubtitleImportRouting.NumberedWord("s01e01"))
        #expect(SubtitleImportRouting.NumberedWord("010") != SubtitleImportRouting.NumberedWord("01"))
        #expect(SubtitleImportRouting.NumberedWord("e1x") != SubtitleImportRouting.NumberedWord("ex1"))
        #expect(SubtitleImportRouting.NumberedWord("00")?.values == ["0"])
        #expect(SubtitleImportRouting.NumberedWord("chs") == nil)
    }

    /// A lone folder dropped with subtitles plays its first file (in the folder open's order) with
    /// that file's subtitles only; the others wait for their own files.
    @Test func aFolderDroppedWithSubtitlesRoutesThemToItsFiles() throws {
        let folder = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let season = folder.appendingPathComponent("Season", isDirectory: true)
        try FileManager.default.createDirectory(at: season, withIntermediateDirectories: true)
        for name in ["E2.mkv", "E10.mkv"] { try Data().write(to: season.appendingPathComponent(name)) }
        let subtitles = ["E2.ass", "E10.ass", "chs.srt"].map { folder.appendingPathComponent($0) }
        let played = PlaybackCoordinator.folderMediaFiles(in: season)
        #expect(played.map(\.lastPathComponent) == ["E10.mkv", "E2.mkv"], "The folder open sorts by path")
        let routing = FlayerSession.routeFiles([season] + subtitles)
        guard case .folder(let opened) = routing.media else { Issue.record("Expected a folder open"); return }
        #expect(opened == season)
        #expect(routing.subtitles.map(\.lastPathComponent) == ["E10.ass", "chs.srt"], "Only what goes with the file that plays first")
        #expect(routing.byItem[played[1]]?.map(\.lastPathComponent) == ["E2.ass"])
    }

    @Test func foldersAmongOpenedItemsContributeTheirMedia() throws {
        let folder = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let first = folder.appendingPathComponent("Season 1", isDirectory: true), second = folder.appendingPathComponent("Season 2", isDirectory: true)
        let empty = folder.appendingPathComponent("Empty", isDirectory: true)
        for directory in [first, second, empty] { try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true) }
        for path in ["Season 1/E02.mkv", "Season 1/E01.mkv", "Season 1/notes.txt", "Season 2/E01.mkv"] {
            try Data().write(to: folder.appendingPathComponent(path))
        }
        let subtitle = folder.appendingPathComponent("E01.ass")
        try "[Script Info]\n".write(to: subtitle, atomically: true, encoding: .utf8)

        guard case .files(let media) = FlayerSession.routeFiles([first, second]).media else { Issue.record("Two folders open as their files"); return }
        #expect(media.map { $0.pathComponents.suffix(2).joined(separator: "/") } == ["Season 1/E01.mkv", "Season 1/E02.mkv", "Season 2/E01.mkv"])
        // A folder dropped with a subtitle opens as a folder, also when its URL has no trailing slash.
        let plain = URL(fileURLWithPath: first.path, isDirectory: false)
        #expect(!plain.hasDirectoryPath)
        let withSubtitle = FlayerSession.routeFiles([plain, subtitle])
        guard case .folder(let opened) = withSubtitle.media else { Issue.record("Expected a folder open"); return }
        #expect(opened.standardizedFileURL.path == first.standardizedFileURL.path && withSubtitle.subtitles == [subtitle])
        // Folders without media still open as a folder, which reports that nothing is playable.
        guard case .folder(let nothing) = FlayerSession.routeFiles([empty, empty.appendingPathComponent("../Empty", isDirectory: true)]).media else {
            Issue.record("Expected a folder open"); return
        }
        #expect(nothing == empty)
    }

    /// Gated: real mpv. Two episodes opened with their subtitles play the first with its own subtitle
    /// only; the automatic advance to the second attaches the second one's.
    @Test(.enabled(if: nativeEnabled))
    func twoEpisodesWithTheirSubtitlesPlayTheFirstWithItsOwn() async throws {
        let folder = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let ffmpeg = try #require(BackendToolLocator.executable("ffmpeg"))
        var batch: [URL] = []
        for episode in ["01", "02"] {
            let movie = folder.appendingPathComponent("Show \(episode).mp4")
            let made = try await BackendProcess.run(executable: ffmpeg, arguments: ["-v", "error", "-f", "lavfi", "-i", "testsrc2=duration=2:size=160x120:rate=15",
                                                                                     "-c:v", "libx264", "-pix_fmt", "yuv420p", movie.path])
            try #require(made.status == 0)
            let subtitle = folder.appendingPathComponent("Show \(episode).srt")
            try "1\n00:00:00,000 --> 00:00:02,000\nEpisode \(episode)\n".write(to: subtitle, atomically: true, encoding: .utf8)
            batch += [movie, subtitle]
        }
        let c = coordinator(folder)
        c.configuration.similarFiles = .selected
        let session = FlayerSession(controller: c)
        await session.open(.init(source: .files(batch), autoplay: false)).value
        #expect(c.model.media?.sourceURL?.lastPathComponent == "Show 01.mp4")
        for _ in 0..<200 where !c.model.tracks.contains(where: { $0.id.kind == .subtitle }) { try await Task.sleep(nanoseconds: 20_000_000) }
        let external = await c.mpv?.playbackSnapshot().tracks.filter { $0.kind == "sub" && $0.external } ?? []
        #expect(external.count == 1, "ep02's subtitle is not attached to ep01")
        #expect(external.first?.selected == true && external.first?.externalFilename?.hasSuffix("Show 01.srt") == true,
                "\(external.map { $0.externalFilename ?? "-" })")

        c.play()
        for _ in 0..<500 where c.model.media?.sourceURL?.lastPathComponent != "Show 02.mp4" { try await Task.sleep(nanoseconds: 20_000_000) }
        #expect(c.model.media?.sourceURL?.lastPathComponent == "Show 02.mp4", "The queue advanced")
        var next: [MPVTrack] = []
        for _ in 0..<200 {
            next = await c.mpv?.playbackSnapshot().tracks.filter { $0.kind == "sub" && $0.external } ?? []
            if !next.isEmpty { break }
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        #expect(next.count == 1 && next.first?.externalFilename?.hasSuffix("Show 02.srt") == true,
                "ep02 attaches its own subtitle: \(next.map { $0.externalFilename ?? "-" })")
        await c.shutdown(); c.library.close()
    }

    /// 重试 replays the routed request, which holds no subtitles: the batch's stay for every item.
    /// A batch with subtitles replaces them, and closing forgets them.
    @Test func aRetryKeepsTheBatchSubtitlesAndCloseForgetsThem() async throws {
        let folder = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let c = coordinator(folder)
        let session = FlayerSession(controller: c)
        // Missing files: each open fails before an engine starts.
        func file(_ name: String) -> URL { folder.appendingPathComponent(name) }
        let first = file("Show 01.mkv"), second = file("Show 02.mkv")
        await session.open(.init(source: .files([first, file("Show 01.ass"), second, file("Show 02.ass")]), autoplay: false)).value
        #expect(c.batchSubtitles(for: first) == [file("Show 01.ass")] && c.batchSubtitles(for: second) == [file("Show 02.ass")])
        guard case .files(let replayed) = c.lastOpenRequest?.source else { Issue.record("Expected the routed file batch"); return }
        #expect(replayed == [first, second])

        session.retryLastOpen()
        #expect(c.batchSubtitles(for: first) == [file("Show 01.ass")] && c.batchSubtitles(for: second) == [file("Show 02.ass")])
        await session.open(.init(source: .files([second]), autoplay: false)).value
        #expect(c.batchSubtitles(for: second) == [file("Show 02.ass")], "Reopening an item of the batch without subtitles keeps them")

        await session.open(.init(source: .files([file("Other.mkv"), file("Other.srt")]), autoplay: false)).value
        #expect(c.batchSubtitles(for: second).isEmpty && c.batchSubtitles(for: file("Other.mkv")) == [file("Other.srt")],
                "A batch with subtitles replaces the previous one")
        c.close()
        #expect(c.batchSubtitles(for: file("Other.mkv")).isEmpty)
        await c.shutdown(); c.library.close()
    }

    @Test func oneDropIsDeliveredOnceInDropOrder() async throws {
        let batch = DroppedFileBatch()
        let video = URL(fileURLWithPath: "/tmp/flayer-drop/a.mkv"), subtitle = URL(fileURLWithPath: "/tmp/flayer-drop/a.ass")
        batch.expect(); batch.expect(); batch.expect()
        let delivered: [URL] = await withCheckedContinuation { continuation in
            batch.whenComplete { continuation.resume(returning: $0) }
            DispatchQueue.global().async {
                batch.add(subtitle, at: 1)
                batch.add(nil, at: 2)       // a provider that failed to load
                batch.add(video, at: 0)
            }
        }
        #expect(delivered == [video, subtitle])
    }

    @Test func aSubtitleOnItsOwnWithNothingOpenOpensNothing() async throws {
        let folder = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let c = coordinator(folder)
        let session = FlayerSession(controller: c)
        // The episode name matches its siblings: opened as media it would play episode 1.
        for name in ["Show.S01E01.mkv", "Show.S01E02.mkv"] { try Data().write(to: folder.appendingPathComponent(name)) }
        let subtitle = folder.appendingPathComponent("Show.S01E03.ass")
        try "[Script Info]\n".write(to: subtitle, atomically: true, encoding: .utf8)
        await session.open(.init(source: .files([subtitle]))).value
        #expect(c.generation == 0 && c.lastOpenRequest == nil, "No open was started")
        #expect(c.playlist.items.isEmpty)
        #expect(session.ui.osd?.text == "请先打开视频，再加载字幕")
        // A Finder batch of subtitles alone is not reported as cancelled.
        try await session.openForBatch(.init(source: .files([subtitle])))
        #expect(c.generation == 0)
        await c.shutdown(); c.library.close()
    }

    @Test func theOverrideValueComposesTheAnimationSwitchAndTheStyleOverride() {
        #expect(PlaybackCoordinator.assOverrideMode(animations: false, overrideASS: false) == "strip")
        #expect(PlaybackCoordinator.assOverrideMode(animations: false, overrideASS: true) == "strip")
        #expect(PlaybackCoordinator.assOverrideMode(animations: true, overrideASS: true) == "force")
        #expect(PlaybackCoordinator.assOverrideMode(animations: true, overrideASS: false) == "scale")
    }

    @Test func secondarySubtitlesStayPlainUnlessAsked() throws {
        let folder = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let suite = "flayer.sub.routing." + UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let c = coordinator(folder)
        let media = FlayerMediaCommandService(coordinator: c, defaults: defaults)
        c.commandRuntime?.mediaService = media
        var modes = c.assOverrideModes(overrideASS: false)
        #expect(modes.primary == "scale" && modes.secondary == "strip")
        media.update { $0.secondaryASSStyles = true }
        modes = c.assOverrideModes(overrideASS: true)
        #expect(modes.primary == "force" && modes.secondary == "force")
        media.update { $0.assAnimations = false }
        modes = c.assOverrideModes(overrideASS: true)
        #expect(modes.primary == "strip" && modes.secondary == "strip")
    }

    @Test func storedMediaPreferencesWithoutTheNewKeysStillDecode() throws {
        var stored = FlayerMediaCommandService.Preferences()
        stored.keepSubtitleSync = true; stored.subtitleOffsetX = 30
        var object = try #require(try JSONSerialization.jsonObject(with: JSONEncoder().encode(stored)) as? [String: Any])
        object.removeValue(forKey: "assAnimations"); object.removeValue(forKey: "secondaryASSStyles")
        let data = try JSONSerialization.data(withJSONObject: object)
        let decoded = try JSONDecoder().decode(FlayerMediaCommandService.Preferences.self, from: data)
        #expect(decoded.keepSubtitleSync && decoded.subtitleOffsetX == 30)
        #expect(decoded.assAnimations == nil && decoded.secondaryASSStyles == nil)

        let folder = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let suite = "flayer.sub.routing." + UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(data, forKey: FlayerMediaCommandService.defaultsKey)
        let service = FlayerMediaCommandService(coordinator: coordinator(folder), defaults: defaults)
        #expect(service.preferences.keepSubtitleSync, "Older stored preferences are not reset")
    }

    @Test func aStyleSetBeforeAnyMPVCoreIsKeptWithoutAnError() async throws {
        let folder = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let c = coordinator(folder)
        var errors: [FlayerError] = []
        let listener = Task { for await event in c.events { if case .error(let error) = event { errors.append(error) } } }
        defer { listener.cancel() }
        var style = FlayerSubtitleStyle()
        style.fontSize = 60; style.overrideASS = true; style.textColorRGBA = 0x00FF00FF
        c.setSubtitleStyle(style)
        #expect(c.mpv == nil)
        #expect(c.model.subtitleStyle == style, "What captureRuntimeState saves on quit is the style that was set")
        try await Task.sleep(nanoseconds: 300_000_000)
        #expect(errors.isEmpty, "Applying a saved style at launch is not a failure: \(errors.map(\.message))")
        var invalid = style; invalid.fontSize = .nan
        c.setSubtitleStyle(invalid)
        #expect(c.model.subtitleStyle == style, "An invalid style is ignored")
        await c.shutdown(); c.library.close()
    }

    @Test func systemFontFoldersAndOversizedFoldersAreNotUsed() throws {
        let root = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: root) }
        let show = root.appendingPathComponent("Show", isDirectory: true)
        try FileManager.default.createDirectory(at: show, withIntermediateDirectories: true)
        let video = show.appendingPathComponent("01.mkv")
        // A "Fonts" entry that leads into the system font folder is not a release's fonts folder.
        try FileManager.default.createSymbolicLink(at: show.appendingPathComponent("Fonts"), withDestinationURL: URL(fileURLWithPath: "/System/Library/Fonts"))
        #expect(MPVBackend.subtitleFontsDirectory(near: [video]) == nil)
        try FileManager.default.removeItem(at: show.appendingPathComponent("Fonts"))

        let fonts = show.appendingPathComponent("字体", isDirectory: true)
        try FileManager.default.createDirectory(at: fonts, withIntermediateDirectories: true)
        try SubtitleFontTests.fixtureFont.write(to: fonts.appendingPathComponent("block.ttf"))
        #expect(MPVBackend.subtitleFontsLookup(near: [video]).directory?.lastPathComponent == "字体")
        let capped = MPVBackend.subtitleFontsLookup(near: [video], byteLimit: Int64(SubtitleFontTests.fixtureFont.count - 1))
        #expect(capped.directory == nil)
        #expect(capped.skipped?.lastPathComponent == "字体", "The skipped folder is reported")
        #expect(MPVBackend.subtitleFontsByteLimit == 512 * 1024 * 1024)
    }

    @Test func stereoBurnInPassesTheFontsFolder() throws {
        let fragment = try #require(FlayerVideoCommandService.subtitleStereoFragment(mode: .sbs, path: "/v/a.ass", streamIndex: nil, width: 1920, height: 1080,
            scaleAfter: false, depth: 0, lift: 0, fontsDirectory: "/v/Fonts: 1"))
        #expect(fragment.contains(":fontsdir=/v/Fonts\\\\: 1:force_style="), "\(fragment)")
        let plain = try #require(FlayerVideoCommandService.subtitleStereoFragment(mode: .sbs, path: "/v/a.ass", streamIndex: nil, width: 1920, height: 1080,
            scaleAfter: false, depth: 0, lift: 0))
        #expect(!plain.contains("fontsdir"))
    }
}
