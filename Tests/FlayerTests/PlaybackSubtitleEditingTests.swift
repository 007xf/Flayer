import AppKit
import Combine
import Foundation
import Testing
@testable import Flayer

@Suite("Selected subtitle timing edits and guarded reload", .serialized)
@MainActor struct PlaybackSubtitleEditingTests {
    @Test func selectedEmbeddedTrackExportsNewTimingAndNativeExternalSelection() async throws {
        let f = try await fixture()
        defer { try? FileManager.default.removeItem(at: f.folder) }
        let c = f.controller
        do {
            let tracks = c.model.tracks.filter { $0.id.kind == .subtitle }
            #expect(tracks.count == 3)
            let selected = try #require(tracks.first { $0.codec == "subrip" })
            try await select(selected.id, in: c)
            let editor = c.subtitleEditing, core = try #require(c.mpv)
            #expect(editor.canExportTiming)
            #expect(try await editor.suggestedFileExtension() == "srt")
            let mediaBefore = try Data(contentsOf: f.movie), originalBefore = try Data(contentsOf: f.ass)
            let destination = f.folder.appendingPathComponent("04 第二轨校时.srt")
            #expect(try await editor.exportTiming(adjustment: .init(offset: 0.5), destination: destination) == destination)
            let document = try SubtitleParser.parse(url: destination)
            #expect(document.cues.count == 1 && abs(document.cues[0].start - 3) < 0.001)
            #expect(document.cues[0].text.contains("Second real stream"))
            let native = try await core.propertySnapshot(["sid", "track-list"])
            let added = try #require(native.values["track-list"]?.items.first { $0["external-filename"].text == destination.path })
            let addedID = try #require(added["id"].double)
            #expect(added["external"].bool == true && native.values["sid"]?.double == addedID)
            #expect(addedID != Double(selected.id.raw))
            try await wait { c.model.selectedTracks[.subtitle]?.raw == String(Int(addedID)) }
            #expect(editor.state == .saved(destination))
            let mode = (try FileManager.default.attributesOfItem(atPath: destination.path)[.posixPermissions] as? NSNumber)?.intValue
            #expect(mode == 0o600)
            #expect(try Data(contentsOf: f.movie) == mediaBefore && Data(contentsOf: f.ass) == originalBefore)
            let saved = try Data(contentsOf: destination)
            await #expect(throws: FlayerError.self) { try await editor.exportTiming(adjustment: .init(offset: 2), destination: destination) }
            #expect(try Data(contentsOf: destination) == saved)
            #expect(try !FileManager.default.contentsOfDirectory(atPath: f.folder.path).contains { $0.hasPrefix(".Flayer-") })
            await c.shutdown(); c.library.close()
        } catch { await c.shutdown(); c.library.close(); throw error }
    }

    @Test func externalAssFrameRateEditPreservesBomCrLfStylesTagsAndSource() async throws {
        let f = try await fixture()
        defer { try? FileManager.default.removeItem(at: f.folder) }
        let c = f.controller
        do {
            try await c.addExternalTrack(f.ass, kind: .subtitle)
            try await wait { c.model.tracks.contains { $0.isExternal && c.model.selectedTracks[.subtitle] == $0.id } }
            let core = try #require(c.mpv), beforeSID = try await core.propertySnapshot(["sid"])
            let original = try Data(contentsOf: f.ass)
            #expect(try await c.subtitleEditing.suggestedFileExtension() == "ass")
            let output = f.folder.appendingPathComponent("05 ASS帧率校时.ass")
            let adjustment = try SubtitleTimingAdjustment.frameRate(source: 24, target: 25, offset: 1)
            try await c.subtitleEditing.exportTiming(adjustment: adjustment, destination: output, loadResult: false)
            let expected = String(decoding: original, as: UTF8.self)
                .replacingOccurrences(of: "0:00:01.00,0:00:03.00", with: "0:00:01.96,0:00:03.88")
                .replacingOccurrences(of: "0:00:02.00,0:00:04.00", with: "0:00:02.92,0:00:04.84")
            #expect(try Data(contentsOf: output) == Data(expected.utf8))
            #expect(try Data(contentsOf: f.ass) == original)
            #expect(try await core.propertySnapshot(["sid"]).values == beforeSID.values)
            let runtime = try #require(c.commandRuntime), command = FlayerCommandID(rawValue: "flayer.menu.101_0_10_10_13")
            runtime.inputHandler = nil
            let disabled = try #require(runtime.state(of: command))
            #expect(!disabled.isEnabled)
            let menuOutput = f.folder.appendingPathComponent("05 菜单ASS校时.ass")
            let menuAdjustment = try SubtitleTimingAdjustment.frameRate(source: 24, target: 25, offset: 0.25)
            var requested = 0
            runtime.inputHandler = { request in
                #expect(request.purpose == .subtitleTiming)
                requested += 1
                return .subtitleTiming(menuAdjustment, destination: menuOutput, loadResult: true)
            }
            let enabled = try #require(runtime.state(of: command))
            #expect(enabled.isEnabled)
            c.perform(command)
            try await wait { c.subtitleEditing.state == .saved(menuOutput) }
            #expect(requested == 1)
            let menuNative = try await core.propertySnapshot(["sid", "track-list"])
            let loaded = try #require(menuNative.values["track-list"]?.items.first { $0["external-filename"].text == menuOutput.path })
            #expect(menuNative.values["sid"]?.double == loaded["id"].double)
            let menuExpected = String(decoding: original, as: UTF8.self)
                .replacingOccurrences(of: "0:00:01.00,0:00:03.00", with: "0:00:01.21,0:00:03.13")
                .replacingOccurrences(of: "0:00:02.00,0:00:04.00", with: "0:00:02.17,0:00:04.09")
            #expect(try Data(contentsOf: menuOutput) == Data(menuExpected.utf8))
            #expect(try Data(contentsOf: f.ass) == original)
            await c.shutdown(); c.library.close()
        } catch { await c.shutdown(); c.library.close(); throw error }
    }

    @Test func cancellationTrackChangeAndReopenDuringConversionNeverLoadOldResults() async throws {
        let f = try await fixture()
        defer { try? FileManager.default.removeItem(at: f.folder) }
        let c = f.controller
        do {
            let large = f.folder.appendingPathComponent("06 大字幕.ass")
            let prefix = try String(contentsOf: f.ass).components(separatedBy: "Dialogue:")[0]
            let lines = String(repeating: "Dialogue: 0,0:00:01.00,0:00:03.00,Main,,0,0,0,,{\\pos(20,30)\\k20}Long synthetic cue\r\n", count: 40000)
            try (prefix + lines).write(to: large, atomically: true, encoding: .utf8)
            for action in 0..<4 {
                try await c.open(.init(source: .files([f.movie]), autoplay: false, enginePreference: .mpv))
                try await c.addExternalTrack(large, kind: .subtitle)
                try await wait { c.model.tracks.contains { $0.isExternal && c.model.selectedTracks[.subtitle] == $0.id } }
                let output = f.folder.appendingPathComponent("07 应取消\(action).ass")
                let operation = Task { try await c.subtitleEditing.exportTiming(adjustment: .init(offset: 0.25), destination: output) }
                try await wait { c.subtitleEditing.state == .converting }
                if action == 0 { operation.cancel() }
                else if action == 1 {
                    let other = try #require(c.model.tracks.first { $0.codec == "subrip" })
                    c.select(track: other.id, kind: .subtitle)
                } else if action == 2 { try await c.open(.init(source: .files([f.movie]), autoplay: false, enginePreference: .mpv)) }
                else {
                    // Low-level callers can replace native media without
                    // incrementing the coordinator's generation.
                    let native = try #require(c.mpv)
                    try await native.load(url: f.movie, autoplay: false)
                    try await native.waitUntilReady()
                }
                await #expect(throws: CancellationError.self) { try await operation.value }
                let core = try #require(c.mpv)
                let state = try await core.propertySnapshot(["track-list"])
                #expect(!state.values["track-list"]!.items.contains { $0["external-filename"].text == output.path })
                #expect(!FileManager.default.fileExists(atPath: output.path))
                #expect(!c.subtitleEditing.isExporting)
                #expect(try !FileManager.default.contentsOfDirectory(atPath: f.folder.path).contains { $0.hasPrefix(".Flayer-") })
            }
            await c.shutdown(); c.library.close()
        } catch { await c.shutdown(); c.library.close(); throw error }
    }

    @Test func cancellationAfterPublicationRetainsOutputAndBitmapAndVirtualSourcesRejectEditing() async throws {
        let f = try await fixture()
        defer { try? FileManager.default.removeItem(at: f.folder) }
        let c = f.controller
        do {
            let text = try #require(c.model.tracks.first { $0.codec == "ass" })
            try await select(text.id, in: c)
            let output = f.folder.appendingPathComponent("08 已发布保留.ass")
            var operation: Task<URL, Error>?
            let observer = c.subtitleEditing.$state.sink { state in
                // Public progress observation cancels at the publication/load
                // boundary, before any new native sub-add may be enqueued.
                if case .loadingResult = state { operation?.cancel() }
            }
            operation = Task { try await c.subtitleEditing.exportTiming(adjustment: .init(offset: 0.25), destination: output) }
            let running = try #require(operation)
            await #expect(throws: CancellationError.self) { try await running.value }
            observer.cancel()
            #expect(FileManager.default.fileExists(atPath: output.path))
            #expect(c.subtitleEditing.state == .cancelled(output))
            #expect(c.subtitleEditing.lastPublishedURL == output)
            let core = try #require(c.mpv), native = try await core.propertySnapshot(["sid", "track-list"])
            #expect(native.values["sid"]?.double == Double(text.id.raw))
            #expect(!native.values["track-list"]!.items.contains { $0["external-filename"].text == output.path })
            let pgs = try #require(c.model.tracks.first { $0.codec == "hdmv_pgs_subtitle" })
            try await select(pgs.id, in: c)
            #expect(!c.subtitleEditing.canExportTiming)
            await #expect(throws: FlayerError.self) { try await c.subtitleEditing.exportTiming(adjustment: .init(), destination: f.folder.appendingPathComponent("09 位图拒绝.srt")) }
            try await c.timeline.open([.init(source: f.movie, duration: 1)], autoplay: false)
            #expect(!c.subtitleEditing.canExportTiming)
            await #expect(throws: FlayerError.self) { try await c.subtitleEditing.exportTiming(adjustment: .init(), destination: f.folder.appendingPathComponent("10 时间线拒绝.srt")) }
            await c.shutdown(); c.library.close()
        } catch { await c.shutdown(); c.library.close(); throw error }
    }

    @Test func menuInputCannotReviveAfterSwitchingAwayAndBackToSameSubtitle() async throws {
        let f = try await fixture()
        defer { try? FileManager.default.removeItem(at: f.folder) }
        let c = f.controller
        do {
            let first = try #require(c.model.tracks.first { $0.codec == "ass" })
            let other = try #require(c.model.tracks.first { $0.codec == "subrip" })
            try await select(first.id, in: c)
            let runtime = try #require(c.commandRuntime), output = f.folder.appendingPathComponent("11 旧对话框拒绝.ass")
            let gate = AsyncStream<Void>.makeStream()
            var entered = false, returned = false
            runtime.inputHandler = { request in
                #expect(request.purpose == .subtitleTiming)
                entered = true
                for await _ in gate.stream { break }
                returned = true
                return .subtitleTiming(.init(offset: 1), destination: output, loadResult: true)
            }
            c.perform(.init(rawValue: "flayer.menu.101_0_10_10_13"))
            try await wait { entered }
            try await select(other.id, in: c)
            try await select(first.id, in: c)
            gate.continuation.yield(()); gate.continuation.finish()
            try await wait { returned }
            // The handler continuation and the runtime's identity check run
            // consecutively on MainActor; allow its enclosing command to settle.
            try await Task.sleep(nanoseconds: 50_000_000)
            #expect(c.subtitleEditing.state == .idle && !c.subtitleEditing.isExporting)
            #expect(!FileManager.default.fileExists(atPath: output.path))
            let core = try #require(c.mpv), native = try await core.propertySnapshot(["sid", "track-list"])
            #expect(native.values["sid"]?.double == Double(first.id.raw))
            #expect(!native.values["track-list"]!.items.contains { $0["external-filename"].text == output.path })
            await c.shutdown(); c.library.close()
        } catch { await c.shutdown(); c.library.close(); throw error }
    }

    private func select(_ id: FlayerTrackID, in controller: PlaybackCoordinator) async throws {
        controller.select(track: id, kind: .subtitle)
        try await wait { controller.model.selectedTracks[.subtitle] == id }
    }
    private func wait(_ predicate: () -> Bool) async throws {
        for _ in 0..<6000 { if predicate() { return }; try await Task.sleep(nanoseconds: 1_000_000) }
        throw MPVBackendError.operation("Selected subtitle test did not settle")
    }
    private func fixture() async throws -> (folder: URL, movie: URL, ass: URL, controller: PlaybackCoordinator) {
        _ = NSApplication.shared
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("Flayer-subtitle-edit-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let ass = folder.appendingPathComponent("01 外挂原稿.ass"), srt = folder.appendingPathComponent("02 第二字幕.srt")
        let text = "\u{FEFF}[Script Info]\r\nScriptType: v4.00+\r\nTitle: Preserve authored source\r\n[V4+ Styles]\r\nFormat: Name,Fontname,Fontsize,PrimaryColour,SecondaryColour,OutlineColour,BackColour,Bold,Italic,Underline,StrikeOut,ScaleX,ScaleY,Spacing,Angle,BorderStyle,Outline,Shadow,Alignment,MarginL,MarginR,MarginV,Encoding\r\nStyle: Main,Arial,20,&H00FFFFFF,&H000000FF,&H00000000,&H80000000,0,0,0,0,100,100,0,0,1,1,0,2,10,10,10,1\r\n[Events]\r\nFormat: Layer,Start,End,Style,Name,MarginL,MarginR,MarginV,Effect,Text\r\nDialogue: 0,0:00:01.00,0:00:03.00,Main,,0,0,0,,{\\pos(20,30)\\t(0,300,\\fscx120)\\k20}First authored cue,comma\r\nComment: 0,0:00:02.00,0:00:04.00,Main,,0,0,0,,Retain comment\r\n"
        try Data(text.utf8).write(to: ass)
        try Data("1\r\n00:00:02,500 --> 00:00:04,000\r\nSecond real stream\r\n".utf8).write(to: srt)
        // Synthetic 32x16 white PGS fixture generated by make-regression-media.py.
        let hex = "50470000afc80000afc81600130280016810000180000001000000000130012c50470000afc80000afc817000a01000130012c0020001050470000afc80000afc814000c0000001080800001eb8080ff50470000afc80000afc815005b000000c000005400200010" + String(repeating: "00a0010000", count: 16) + "50470000afc80000afc8800000504700036ee800036ee816000b0280016810000200000000504700036ee800036ee8800000"
        var bytes = Data(), offset = hex.startIndex
        while offset < hex.endIndex { let end = hex.index(offset, offsetBy: 2); bytes.append(UInt8(hex[offset..<end], radix: 16)!); offset = end }
        let sup = folder.appendingPathComponent("03 位图.sup"); try bytes.write(to: sup)
        let movie = folder.appendingPathComponent("03 多字幕流.mkv"), ffmpeg = try #require(BackendToolLocator.executable("ffmpeg"))
        let result = try await BackendProcess.run(executable: ffmpeg, arguments: ["-hide_banner", "-loglevel", "error", "-nostdin",
            "-f", "lavfi", "-i", "testsrc2=s=160x120:r=10:d=6", "-i", ass.path, "-i", srt.path, "-i", sup.path,
            "-map", "0:v", "-map", "1:s", "-map", "2:s", "-map", "3:s", "-c:v", "libx264", "-preset", "ultrafast",
            "-c:s:0", "ass", "-c:s:1", "srt", "-c:s:2", "copy", movie.path], timeout: 15)
        #expect(result.status == 0)
        let c = PlaybackCoordinator(configuration: .init(softwareRendering: true, audioEnabled: false, persistHistory: false),
                                    playlist: PlaylistStore(fileURL: folder.appendingPathComponent("playlist.json")),
                                    library: MediaLibrary(databaseURL: folder.appendingPathComponent("library.sqlite")))
        do { try await c.open(.init(source: .files([movie]), autoplay: false, enginePreference: .mpv)) }
        catch { await c.shutdown(); c.library.close(); throw error }
        return (folder, movie, ass, c)
    }
}
