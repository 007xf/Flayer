import Foundation
import Testing
@testable import Flayer

@Suite("Capture cancellation and subsecond navigation regressions", .serialized)
@MainActor
struct PlaybackCaptureRaceTests {
    @Test func cancellingAnExportBySeekAllowsAnotherRecordingWithoutReopening() async throws {
        let fixture = try await context()
        defer { try? FileManager.default.removeItem(at:fixture.folder) }
        let c = fixture.controller
        do {
            try await c.open(.init(source:.url(fixture.movie),autoplay:false))
            let generation = c.generation
            let first = fixture.folder.appendingPathComponent("02 cancelled.mp4")
            try await c.captureService.startRecording(.init(destination:first))
            c.play(); try await wait { c.model.position > 1.1 }; c.pause()
            try await wait { c.model.phase == .paused }
            let stopping = Task { try await c.captureService.stopRecording() }
            try await wait { c.captureService.state == .exporting }
            c.seek(.absolute(0.1))
            do { _ = try await stopping.value; Issue.record("Cancelled export was published") }
            catch { #expect(error is CancellationError || (error as? FlayerError)?.category == .cancelled) }
            try await wait { abs(c.model.position - 0.1) < 0.06 }
            #expect(!FileManager.default.fileExists(atPath:first.path))
            #expect(c.generation == generation)
            let second = fixture.folder.appendingPathComponent("03 saved.mp4")
            try await c.captureService.startRecording(.init(destination:second))
            c.play(); try await wait { c.model.position > 0.75 }; c.pause()
            try await wait { c.model.phase == .paused }
            #expect(try await c.captureService.stopRecording() == second)
            #expect(c.generation == generation)
            let ffmpeg = try #require(BackendToolLocator.executable("ffmpeg"))
            let decoded = try await BackendProcess.run(executable:ffmpeg,arguments:["-v","error","-i",second.path,"-frames:v","1","-f","null","-"])
            #expect(decoded.status == 0)
            #expect(!((try FileManager.default.contentsOfDirectory(atPath:fixture.folder.path)).contains { $0.hasPrefix(".Flayer-") }))
            await c.shutdown(); fixture.library.close()
        } catch { await c.shutdown(); fixture.library.close(); throw error }
    }

    @Test func sameInodeAndSizeSubtitleEditWithinOneSecondInvalidatesNavigationCache() async throws {
        let fixture = try await context()
        defer { try? FileManager.default.removeItem(at:fixture.folder) }
        let c = fixture.controller, file = fixture.folder.appendingPathComponent("02 external.srt")
        let first = "1\n00:00:01,000 --> 00:00:02,000\nFirst\n\n2\n00:00:03,000 --> 00:00:04,000\nLater\n"
        let second = first.replacingOccurrences(of:"00:00:01,000",with:"00:00:02,000").replacingOccurrences(of:"00:00:02,000\nFirst",with:"00:00:03,000\nFirst").replacingOccurrences(of:"00:00:03,000 -->",with:"00:00:04,000 -->").replacingOccurrences(of:"00:00:04,000\nLater",with:"00:00:05,000\nLater")
        #expect(first.utf8.count == second.utf8.count)
        try Data(first.utf8).write(to:file)
        try FileManager.default.setAttributes([.modificationDate:Date(timeIntervalSince1970:1_700_000_000.1)],ofItemAtPath:file.path)
        let before = try FileManager.default.attributesOfItem(atPath:file.path)
        do {
            try await c.open(.init(source:.url(fixture.movie),autoplay:false))
            try await c.addExternalTrack(file,kind:.subtitle)
            try await wait { c.model.selectedTracks[.subtitle] != nil }
            #expect(try await c.navigation.seekSubtitle(.next) == 1)
            try await wait { abs(c.model.position - 1) < 0.06 }
            let handle = try FileHandle(forWritingTo:file)
            try handle.seek(toOffset:0); try handle.write(contentsOf:Data(second.utf8)); try handle.truncate(atOffset:UInt64(second.utf8.count)); try handle.close()
            try FileManager.default.setAttributes([.modificationDate:Date(timeIntervalSince1970:1_700_000_000.2)],ofItemAtPath:file.path)
            let after = try FileManager.default.attributesOfItem(atPath:file.path)
            #expect((before[.size] as? NSNumber) == (after[.size] as? NSNumber))
            #expect((before[.systemFileNumber] as? NSNumber) == (after[.systemFileNumber] as? NSNumber))
            #expect(Int((before[.modificationDate] as! Date).timeIntervalSince1970) == Int((after[.modificationDate] as! Date).timeIntervalSince1970))
            c.seek(.absolute(0)); try await wait { c.model.position < 0.06 }
            #expect(try await c.navigation.seekSubtitle(.next) == 2)
            try await wait { abs(c.model.position - 2) < 0.06 }
            await c.shutdown(); fixture.library.close()
        } catch { await c.shutdown(); fixture.library.close(); throw error }
    }

    @Test func shortVTTClockPromotesToHoursAndInvalidOrCollapsedIntervalsFailClosed() throws {
        let source = "WEBVTT\r\n\r\ncue\r\n59:59.000 --> 59:59.500 align:start\r\nText\r\n"
        let adjusted = try SubtitleTimingEditor.adjust(source,format:.webVTT,using:.init(offset:2))
        #expect(adjusted == source.replacingOccurrences(of:"59:59.000 --> 59:59.500",with:"01:00:01.000 --> 01:00:01.500"))
        for invalid in ["1\n00:00:02,000 --> 00:00:01,000\nText\n", "1\n00:00:01,000 --> 00:00:01,001\nText\n"] {
            #expect(throws:FlayerError.self) { try SubtitleTimingEditor.adjust(invalid,format:.srt,using:.init(scale:0.01)) }
        }
        let ass = "[Events]\nFormat: Layer, Start, End, Style, Name, MarginL, MarginR, MarginV, Effect, Text\nDialogue: 0,0:00:01.00,0:00:01.01,Default,,0,0,0,,{\\pos(40,20)}Text\n"
        #expect(throws:FlayerError.self) { try SubtitleTimingEditor.adjust(ass,format:.ass,using:.init(scale:0.01)) }
    }

    private func context() async throws -> (folder:URL,movie:URL,controller:PlaybackCoordinator,library:MediaLibrary) {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("Flayer-capture-race-"+UUID().uuidString)
        try FileManager.default.createDirectory(at:folder,withIntermediateDirectories:true)
        let movie = folder.appendingPathComponent("01 source.mp4"), ffmpeg = try #require(BackendToolLocator.executable("ffmpeg"))
        let result = try await BackendProcess.run(executable:ffmpeg,arguments:["-v","error","-f","lavfi","-i","testsrc2=duration=4:size=640x360:rate=30","-c:v","libx264","-preset","ultrafast",movie.path])
        #expect(result.status == 0)
        let library = MediaLibrary(databaseURL:folder.appendingPathComponent("library.sqlite"))
        let c = PlaybackCoordinator(configuration:.init(softwareRendering:true,audioEnabled:false,persistHistory:false),playlist:PlaylistStore(fileURL:folder.appendingPathComponent("playlist.json")),library:library)
        return (folder,movie,c,library)
    }
    private func wait(_ condition:()->Bool) async throws {
        for _ in 0..<400 { if condition() { return }; try await Task.sleep(nanoseconds:5_000_000) }
        throw MPVBackendError.timedOut
    }
}
