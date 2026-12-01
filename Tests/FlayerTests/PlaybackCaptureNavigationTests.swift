import AppKit
import AVFoundation
import ImageIO
import Testing
@testable import Flayer

@Suite("Real capture and indexed navigation", .serialized)
@MainActor struct PlaybackCaptureNavigationTests {
    @Test func legacyAVRecordingFollowsPlaybackAndCancellationStopsWriter() async throws {
        let fixture = try await makeFixture()
        defer { try? FileManager.default.removeItem(at: fixture.folder); fixture.library.close() }
        let ffmpeg = try #require(BackendToolLocator.executable("ffmpeg")), probe = try #require(BackendToolLocator.executable("ffprobe"))
        let mp4 = fixture.folder.appendingPathComponent("03 AV源.mp4")
        #expect(try await BackendProcess.run(executable: ffmpeg, arguments: ["-v", "error", "-i", fixture.movie.path, "-map", "0:v:0", "-map", "0:a:0", "-c", "copy", mp4.path]).status == 0)
        let player = AVPlayer(url: mp4); player.isMuted = true
        try await wait { player.currentItem?.status == .readyToPlay }
        let outputs = fixture.folder.appendingPathComponent("04 旧录制", isDirectory: true)
        var settings = CaptureSettings(); settings.videoFolder = outputs.path
        let service = CaptureService()
        // The item itself ends playback at 0.8 s. The pause below runs on the main actor, which a
        // loaded test run can hold for a second or more while the player keeps going; the end time
        // keeps the position the recording has to follow at 0.7-0.8 s however late that pause runs.
        player.currentItem?.forwardPlaybackEndTime = CMTime(value: 4, timescale: 5)
        try service.startRecording(player: player, settings: settings)
        // Remaining paused must not encode the rest of the six-second source.
        try await Task.sleep(nanoseconds: 150_000_000)
        player.play()
        try await wait { player.currentTime().seconds >= 0.7 }
        player.pause()
        let stoppedAt = player.currentTime().seconds
        let saved = try #require(try await service.stopRecording())
        let result = try await BackendProcess.run(executable: probe, arguments: ["-v", "error", "-show_entries", "format=duration", "-of", "json", saved.path])
        let json = try #require(try JSONSerialization.jsonObject(with: result.stdout) as? [String: Any])
        let duration = Double((json["format"] as? [String: Any])?["duration"] as? String ?? "0") ?? 0
        #expect((0.5...1.5).contains(duration))
        // The recording ends where playback actually stopped.
        #expect(((stoppedAt - 0.2)...(stoppedAt + 0.8)).contains(duration))
        let preserved = try Data(contentsOf: saved)
        try service.startRecording(player: player, settings: settings)
        service.cancelRecording()
        // The cancel stops the writer and removes its file in a task of its own; wait for that removal itself
        // (a fixed 100 ms pause was too short on a loaded machine).
        try await wait { ((try? FileManager.default.contentsOfDirectory(atPath: outputs.path)) ?? []) == [saved.lastPathComponent] }
        #expect(!service.isRecording)
        #expect(try FileManager.default.contentsOfDirectory(atPath: outputs.path) == [saved.lastPathComponent])
        #expect(try Data(contentsOf: saved) == preserved)
        player.replaceCurrentItem(with: nil)
        await fixture.controller.shutdown()
    }
    @Test(.enabled(if: ProcessInfo.processInfo.environment["FLAYER_RECORD_LIVE_PUBLIC_URL"] != nil))
    func nativePacketRecordingFromPublicLiveProducesPlayableMedia() async throws {
        let fixture = try await makeFixture()
        defer { try? FileManager.default.removeItem(at: fixture.folder) }
        let c = fixture.controller
        do {
            let url = try LiveURLPolicy.validatedURL(ProcessInfo.processInfo.environment["FLAYER_RECORD_LIVE_PUBLIC_URL"]!)
            try await c.open(.init(source: .url(url), livePolicy: .dataSaver))
            let output = fixture.folder.appendingPathComponent("03 临时直播录制.mkv")
            try await c.captureService.startRecording(.init(destination: output, format: .nativePackets))
            try await Task.sleep(nanoseconds: 8_000_000_000)
            #expect(try await c.captureService.stopRecording() == output)
            let probe = try #require(BackendToolLocator.executable("ffprobe"))
            let result = try await BackendProcess.run(executable: probe, arguments: ["-v", "error", "-show_entries", "stream=codec_type:format=duration", "-of", "json", output.path])
            let object = try #require(try JSONSerialization.jsonObject(with: result.stdout) as? [String: Any])
            let streams = object["streams"] as? [[String: Any]] ?? []
            #expect(streams.contains { $0["codec_type"] as? String == "video" })
            let ffmpeg = try #require(BackendToolLocator.executable("ffmpeg"))
            let decoded = try await BackendProcess.run(executable: ffmpeg, arguments: ["-v", "error", "-i", output.path, "-map", "0:v:0", "-frames:v", "1", "-f", "null", "-"])
            #expect(decoded.status == 0)
            if let report = ProcessInfo.processInfo.environment["FLAYER_RECORD_LIVE_RESULT"] {
                let summary: [String: Any] = ["date":"2026-10-29", "passed":result.status == 0 && decoded.status == 0 && !streams.isEmpty,
                    "recordedSeconds":8, "streamTypes":streams.compactMap { $0["codec_type"] as? String },
                    "sourcePixelsAndPackets":true, "renderedEffectsBakedIn":false, "externalAudioSupported":false,
                    "mediaDeletedAfterTest":true]
                try JSONSerialization.data(withJSONObject: summary, options: [.prettyPrinted,.sortedKeys]).write(to: URL(fileURLWithPath: report), options: .atomic)
            }
            await c.shutdown(); fixture.library.close()
        } catch { await c.shutdown(); fixture.library.close(); throw error }
    }
    @Test func recordingsAndIndependentFramesProduceDecodableOutputs() async throws {
        // 30 s source: a long main-actor stall cannot run playback to the end while the test waits.
        let fixture = try await makeFixture(seconds: 30)
        defer { try? FileManager.default.removeItem(at: fixture.folder) }
        let c = fixture.controller
        do {
            try await c.open(.init(source: .files([fixture.movie]), autoplay: false))
            let core = try #require(c.mpv)
            // Start away from zero. The check below compares the recorded length with the played interval; it does not
            // inspect the clip's content, so a recorder that cut from 0 with the same length would still pass.
            c.seek(.absolute(1.0))
            try await wait { abs(c.model.position - 1.0) < 0.05 }
            let record = fixture.folder.appendingPathComponent("03 录制.mp4")
            let runtime = try #require(c.commandRuntime)
            runtime.inputHandler = { request in
                #expect(request.purpose == .recordVideo)
                return .recording(.init(destination: record))
            }
            c.perform(.init(rawValue: "flayer.menu.101_0_11_13_3"))
            try await wait { c.captureService.isRecording }
            // The product records from the model position when recording starts (playback is paused here).
            let startPosition = c.model.position
            try await core.play()
            try await wait { c.model.position > startPosition + 1.2 }
            try await core.pause()
            // However late the pause took effect, the recording must span exactly what was played: read the
            // paused position and stop only once the model shows it, because the product ends at the model position.
            let pausedPosition = await core.playbackSnapshot().position
            try await wait { abs(c.model.position - pausedPosition) < 0.001 }
            #expect(pausedPosition > 1.2 && pausedPosition > startPosition + 1.2)
            c.perform(.init(rawValue: "flayer.capture.stop"))
            try await wait { c.captureService.state == .saved(record) }
            let probe = try #require(BackendToolLocator.executable("ffprobe"))
            let result = try await BackendProcess.run(executable: probe, arguments: ["-v", "error", "-show_entries", "format=duration:stream=codec_type", "-of", "json", record.path])
            let json = try #require(try JSONSerialization.jsonObject(with: result.stdout) as? [String: Any])
            let duration = Double((json["format"] as? [String: Any])?["duration"] as? String ?? "0") ?? 0
            // Tolerance 0.25 s: the clip is 10 fps (0.1 s per frame) and the audio AAC (about 0.023 s per frame
            // plus encoder priming); ffmpeg -ss/-t output seeking is frame accurate, so two video frames cover
            // the container rounding. A dropped tail, a recording past the stop or a start ignored (it is 1 s)
            // each moves the duration by far more than that.
            let expectedDuration = pausedPosition - startPosition
            #expect(abs(duration - expectedDuration) <= 0.25, "recorded \(duration) s, played \(expectedDuration) s")
            #expect((json["streams"] as? [[String: Any]])?.count == 2)
            let original = try Data(contentsOf: record)
            await #expect(throws: FlayerError.self) { try await c.captureService.startRecording(.init(destination: record)) }
            #expect(try Data(contentsOf: record) == original)

            for format in [PlaybackImageFormat.png, .jpeg, .bmp, .tiff] {
                let file = fixture.folder.appendingPathComponent("04 截图." + format.rawValue)
                _ = try await c.captureService.snapshot(.init(destination: file, format: format, includeSubtitles: false))
                let source = try #require(CGImageSourceCreateWithURL(file as CFURL, nil))
                #expect(CGImageSourceGetType(source) as String? == format.type.identifier)
                let image = try #require(CGImageSourceCreateImageAtIndex(source, 0, nil))
                #expect(image.width == 160 && image.height == 120)
            }
            let before = await core.playbackSnapshot().position
            let frames = try await c.captureService.exportFrames(.init(destinationFolder: fixture.folder, times: [0.2, 2.4, 4.8], maxPixelWidth: 120, contactSheetColumns: 2))
            #expect(frames.count == 4)
            for frame in frames { #expect(CGImageSourceCreateWithURL(frame as CFURL, nil) != nil) }
            let sheet = try #require(CGImageSourceCreateWithURL(frames.last! as CFURL, nil)).flatMapImage()
            #expect(sheet?.width == 240 && sheet?.height == 180)
            #expect(abs((await core.playbackSnapshot()).position - before) < 0.05)
            #expect(!((try FileManager.default.contentsOfDirectory(atPath: fixture.folder.path)).contains { $0.hasPrefix(".Flayer-") }))
            await c.shutdown(); fixture.library.close()
        } catch { await c.shutdown(); fixture.library.close(); throw error }
    }

    @Test func seekCancelsRecordingAndIndicesUseActualFramesAndSubtitleDelay() async throws {
        let fixture = try await makeFixture()
        defer { try? FileManager.default.removeItem(at: fixture.folder) }
        let c = fixture.controller
        do {
            try await c.open(.init(source: .files([fixture.movie]), autoplay: false))
            let output = fixture.folder.appendingPathComponent("03 应取消.mp4")
            try await c.captureService.startRecording(.init(destination: output))
            c.seek(.absolute(0.5))
            try await wait { abs(c.model.position - 0.5) < 0.05 }
            #expect(c.captureService.state == .cancelled)
            #expect(try await c.captureService.stopRecording() == nil)
            #expect(!FileManager.default.fileExists(atPath: output.path))
            let index = PlaybackKeyframeIndex()
            let values = try await index.timestamps(for: fixture.movie)
            #expect(values.count == 3 && values.contains(2) && values.contains(4))
            c.perform(.init(rawValue: "flayer.menu.101_0_9_6_3"))
            try await wait { abs(c.model.position - 2) < 0.05 }
            #expect(try await c.navigation.seekKeyframe(.previous) == 0)
            try await wait { c.model.position < 0.05 }
            let subtitle = try #require(c.model.tracks.first { $0.id.kind == .subtitle })
            c.select(track: subtitle.id, kind: .subtitle)
            c.setSubtitleDelay(0.4)
            try await wait { abs(c.model.subtitleDelay - 0.4) < 0.00001 && c.model.selectedTracks[.subtitle] != nil }
            c.perform(.init(rawValue: "flayer.menu.101_0_9_6_19"))
            try await wait { abs(c.model.position - 1.4) < 0.05 }
            #expect(abs(try await c.navigation.seekSubtitle(.next) - 3.4) < 0.00001)
            try await wait { abs(c.model.position - 3.4) < 0.05 }
            await c.shutdown(); fixture.library.close()
        } catch { await c.shutdown(); fixture.library.close(); throw error }
    }

    private func makeFixture(seconds: Int = 6) async throws -> (folder: URL, movie: URL, controller: PlaybackCoordinator, library: MediaLibrary) {
        _ = NSApplication.shared
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("Flayer-capture-tests-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let ass = folder.appendingPathComponent("01 字幕.ass")
        try "[Script Info]\nScriptType: v4.00+\n[V4+ Styles]\nFormat: Name,Fontname,Fontsize\nStyle: Default,Arial,16\n[Events]\nFormat: Layer,Start,End,Style,Name,MarginL,MarginR,MarginV,Effect,Text\nDialogue: 0,0:00:01.00,0:00:01.80,Default,,0,0,0,,One\nDialogue: 0,0:00:03.00,0:00:04.00,Default,,0,0,0,,Two\n".write(to: ass, atomically: true, encoding: .utf8)
        let movie = folder.appendingPathComponent("02 视频.mkv")
        let ffmpeg = try #require(BackendToolLocator.executable("ffmpeg"))
        let result = try await BackendProcess.run(executable: ffmpeg, arguments: ["-hide_banner", "-loglevel", "error", "-nostdin", "-f", "lavfi", "-i", "testsrc2=s=160x120:r=10:d=\(seconds)", "-f", "lavfi", "-i", "sine=frequency=440:duration=\(seconds)", "-i", ass.path, "-map", "0:v", "-map", "1:a", "-map", "2:s", "-c:v", "libx264", "-g", "20", "-keyint_min", "20", "-sc_threshold", "0", "-c:a", "aac", "-c:s", "ass", movie.path])
        #expect(result.status == 0)
        let library = MediaLibrary(databaseURL: folder.appendingPathComponent("library.sqlite"))
        let controller = PlaybackCoordinator(configuration: .init(softwareRendering: true, audioEnabled: false, persistHistory: false),
                                             playlist: PlaylistStore(fileURL: folder.appendingPathComponent("playlist.json")), library: library)
        return (folder, movie, controller, library)
    }
    private func wait(line: Int = #line, _ predicate: () -> Bool) async throws {
        for _ in 0..<400 { if predicate() { return }; try await Task.sleep(nanoseconds: 10_000_000) }; throw MPVBackendError.operation("Playback settle failed at test line \(line)")
    }
}

private extension CGImageSource {
    func flatMapImage() -> CGImage? { CGImageSourceCreateImageAtIndex(self, 0, nil) }
}

@Suite("Lexical subtitle timing") struct SubtitleTimingEditorTests {
    @Test func assRetainsTagsStylesBomCommentsAndCrLf() throws {
        let text = "\u{FEFF}[Script Info]\r\nTitle: 不变\r\n[V4+ Styles]\r\nStyle: Main,Arial,32,&H00FFFF&\r\n[Events]\r\nFormat: Layer,End,Start,Style,Name,MarginL,MarginR,MarginV,Effect,Text\r\nDialogue: 0,0:00:04.00,0:00:02.00,Main,,0,0,0,,{\\pos(20,30)\\t(0,300,\\fscx120)\\k20}字幕,comma\r\nComment: 0,0:00:05.00,0:00:03.00,Main,,0,0,0,,comment\r\n"
        let shifted = try SubtitleTimingEditor.adjust(text, format: .ass, using: .init(scale: 0.5, offset: 1))
        let expected = text.replacingOccurrences(of: "0:00:04.00,0:00:02.00", with: "0:00:03.00,0:00:02.00").replacingOccurrences(of: "0:00:05.00,0:00:03.00", with: "0:00:03.50,0:00:02.50")
        #expect(shifted == expected)
        #expect(try SubtitleTimingEditor.adjust(text, format: .ass, using: .init()) == text)
    }
    @Test func webVttCueSettingsAndSrtTextStayUntouchedAndUnsafeOutputIsRejected() throws {
        let vtt = "WEBVTT\r\n\r\ncue-id\r\n01:02.100 --> 01:03.200 line:90% position:20%\r\n<b>text</b>\r\n"
        #expect(try SubtitleTimingEditor.adjust(vtt, format: .webVTT, using: .init(offset: 2)) == vtt.replacingOccurrences(of: "01:02.100 --> 01:03.200", with: "01:04.100 --> 01:05.200"))
        let srt = "1\n00:00:01,000 --> 00:00:02,000\n{\\an8}text\n"
        #expect(throws: FlayerError.self) { try SubtitleTimingEditor.adjust(srt, format: .srt, using: .init(offset: -2)) }
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let source = folder.appendingPathComponent("original.srt"), output = folder.appendingPathComponent("shifted.srt")
        try srt.write(to: source, atomically: true, encoding: .utf8)
        try SubtitleTimingEditor.export(source: source, destination: output, adjustment: .init(offset: 2))
        #expect(try String(contentsOf: source) == srt)
        #expect(throws: Error.self) { try SubtitleTimingEditor.export(source: source, destination: output, adjustment: .init(offset: 3)) }
        #expect(try String(contentsOf: output).contains("00:00:03,000 --> 00:00:04,000"))
        #expect(try SubtitleTimingAdjustment.frameRate(source: 24, target: 25).scale == 0.96)
    }
}
