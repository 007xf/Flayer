import Foundation
import Testing
@testable import Flayer

@Suite("Flayer optional libmpv backend", .serialized)
struct MPVBackendTests {
    @Test func missingLibraryReturnsActionableError() throws {
        do {
            _ = try MPVBackend(configuration: .init(libraryPath: "/no/such/flayer/libmpv.dylib"))
            Issue.record("A nonexistent libmpv path must fail")
        } catch { #expect(error.localizedDescription.contains("libmpv")) }
    }

    @Test(.enabled(if: FileManager.default.isExecutableFile(atPath: "/opt/homebrew/bin/ffmpeg") && MPVBackend.defaultLibraryCandidates.contains { FileManager.default.fileExists(atPath: $0) }))
    func realMKVPlaybackAndASSRender() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("flayer-mpv-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let movie = dir.appendingPathComponent("01 sample.mkv")
        try generateMovie(at: movie)
        let subtitle = dir.appendingPathComponent("02 styled.ass")
        try Self.ass.write(to: subtitle, atomically: true, encoding: .utf8)
        let backend = try MPVBackend(configuration: .init(audioEnabled: false, frameWidth: 320, frameHeight: 180))
        do {
            try await backend.load(url: movie, autoplay: false)
            try await backend.waitUntilReady()
            var status = await backend.playbackSnapshot()
            #expect(status.state == .paused)
            #expect(status.duration >= 3.9)
            #expect(status.width == 320)
            #expect(status.tracks.filter { $0.kind == "audio" }.count == 2)
            try await backend.setVolume(38)
            try await backend.setRate(1.25)
            try await backend.setABLoop(start: 0.5, end: 2.5)
            try await backend.setABLoop(start: nil, end: nil)
            try await backend.seek(to: 1)
            try await backend.loadSubtitle(url: subtitle)
            try await backend.play()
            let positionDeadline = Date().addingTimeInterval(3)
            while (await backend.playbackSnapshot()).position <= 1.02 && Date() < positionDeadline {
                try await Task.sleep(nanoseconds: 20_000_000)
            }
            try await backend.pause()
            status = await backend.playbackSnapshot()
            #expect(status.position > 1)
            #expect(abs(status.volume - 38) < 0.1)
            #expect(abs(status.rate - 1.25) < 0.001)
            #expect(status.tracks.contains { $0.kind == "sub" && $0.external && $0.selected })
            let styledDeadline = Date().addingTimeInterval(3)
            var styled = try await waitFrame(backend)
            while redPixels(styled.rgba) <= 100 && Date() < styledDeadline {
                try await Task.sleep(nanoseconds: 20_000_000)
                if let next = try await backend.softwareFrame() { styled = next }
            }
            let redWith = redPixels(styled.rgba)
            #expect(redWith > 100, "Real libass render should contain red ASS text on the black frame")
            let png = dir.appendingPathComponent("03 styled.png")
            try styled.writePNG(to: png)
            #expect((try Data(contentsOf: png)).prefix(8) == Data([137, 80, 78, 71, 13, 10, 26, 10]))
            let nativeScreenshot = dir.appendingPathComponent("04 native.png")
            try await backend.snapshot(to: nativeScreenshot)
            #expect(FileManager.default.fileExists(atPath: nativeScreenshot.path))
            try await backend.selectTrack(kind: "sub", id: nil)
            // A newer revision can still be a queued pre-selection frame. Wait
            // for the observable output to satisfy the requested track change.
            let plainDeadline = Date().addingTimeInterval(3)
            var plain = try await waitFrame(backend, after: styled.revision)
            while redPixels(plain.rgba) >= redWith / 4 && Date() < plainDeadline {
                try await Task.sleep(nanoseconds: 20_000_000)
                if let next = try await backend.softwareFrame() { plain = next }
            }
            #expect(redPixels(plain.rgba) < redWith / 4, "Disabling the ASS track should remove the colored glyphs within 3 seconds")
            if let artifacts = ProcessInfo.processInfo.environment["FLAYER_MPV_ARTIFACT_DIR"] {
                let output = URL(fileURLWithPath: artifacts)
                try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)
                try styled.writePNG(to: output.appendingPathComponent("01 libmpv ASS样式实测.png"))
                try plain.writePNG(to: output.appendingPathComponent("02 libmpv 关闭字幕对照.png"))
            }
            try await backend.stop()
            #expect((await backend.playbackSnapshot()).state == .idle)
            #expect(try await backend.softwareFrame() == nil)
            let loadedGeneration = try await backend.load(url: movie, autoplay: true)
            try await backend.waitUntilReady()
            let cancelledStop = Task { try await backend.stop() }
            cancelledStop.cancel()
            _ = try? await cancelledStop.value
            try await Task.sleep(nanoseconds: 150_000_000)
            #expect((await backend.playbackSnapshot()).nativeIdle, "A cancelled Swift task must still stop native playback")
            #expect(await backend.stopIfGeneration(loadedGeneration) == false, "Stale cleanup cannot affect a newer generation")
            await backend.close()
            #expect((await backend.playbackSnapshot()).state == .closed)
        } catch { await backend.close(); throw error }
    }

    @Test(.enabled(if: MPVBackend.defaultLibraryCandidates.contains { FileManager.default.fileExists(atPath: $0) }))
    func invalidHeadersAndCancellationCannotLeaveLoadingMedia() async throws {
        let backend = try MPVBackend(configuration: .init(audioEnabled: false, frameWidth: 160, frameHeight: 90))
        let url = URL(string: "http://127.0.0.1:9/unavailable.mkv")!
        do {
            for headers in [["Bad Header": "x"], ["X-Test": "x\r\nInjected: yes"], ["User-Agent": "a", "user-agent": "b"]] {
                do { try await backend.load(url: url, headers: headers); Issue.record("Invalid headers accepted") }
                catch is MPVBackendError { }
            }
            let task = Task { try await backend.load(url: url) }
            task.cancel()
            do { try await task.value; Issue.record("Cancelled task completed as a successful load") }
            catch { #expect(error is CancellationError || error is MPVBackendError) }
            try await backend.stop()
            try await Task.sleep(nanoseconds: 150_000_000)
            #expect((await backend.playbackSnapshot()).state == .idle)
            await backend.close()
        } catch { await backend.close(); throw error }
    }

    @Test(.enabled(if: MPVBackend.defaultLibraryCandidates.contains { FileManager.default.fileExists(atPath: $0) }))
    func softwareGeometryIsRejectedBeforeNativeMutation() async throws {
        let backend = try MPVBackend(configuration: .init(audioEnabled: false, renderMode: .software))
        do {
            for (name, value) in [("video-rotate", "90"), ("video-zoom", "0.5"), ("panscan", "1"),
                                  ("video-aspect-override", "1.7"), ("options/video-pan-x", "0.1")] {
                do { try await backend.setProperty(name, string: value); Issue.record("Unsafe SW geometry reached native core") }
                catch MPVBackendError.operation(let message) { #expect(message.contains("OpenGL")) }
            }
            do { try await backend.setProperty("video-zoom", double: 0.5); Issue.record("Unsafe double geometry accepted") }
            catch MPVBackendError.operation { }
            for arguments in [["set", "video-rotate", "90"], ["add", "video-zoom", "0.1"],
                              ["cycle", "video-aspect-override"], ["no-osd", "set", "video-rotate", "180"]] {
                do { try await backend.performCommand(arguments); Issue.record("Unsafe command geometry accepted") }
                catch MPVBackendError.operation { }
            }
            try await backend.setProperty("video-rotate", string: "0")
            try await backend.setProperty("video-zoom", double: 0)
            try await backend.setProperty("panscan", double: 0)
            try await backend.setProperty("video-aspect-override", string: "-1")
            #expect(try await backend.propertyDouble("video-zoom") == 0)
            await backend.close()
        } catch { await backend.close(); throw error }
    }

    @Test(.enabled(if: MPVBackend.defaultLibraryCandidates.contains { FileManager.default.fileExists(atPath: $0) }))
    func successfullyLoadedEOFStillSatisfiesReady() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("FlayerEOF-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let wave = directory.appendingPathComponent("01 short.wav")
        var data = Data()
        func ascii(_ value: String) { data.append(contentsOf: value.utf8) }
        func u16(_ value: UInt16) { var value = value.littleEndian; withUnsafeBytes(of: &value) { data.append(contentsOf: $0) } }
        func u32(_ value: UInt32) { var value = value.littleEndian; withUnsafeBytes(of: &value) { data.append(contentsOf: $0) } }
        ascii("RIFF"); u32(36 + 160); ascii("WAVEfmt "); u32(16); u16(1); u16(1); u32(8000); u32(16000); u16(2); u16(16)
        ascii("data"); u32(160); data.append(Data(count: 160)); try data.write(to: wave)
        let backend = try MPVBackend(configuration: .init(audioEnabled: false))
        do {
            try await backend.setProperty("keep-open", string: "no")
            try await backend.load(url: wave)
            let deadline = Date().addingTimeInterval(3)
            while (await backend.playbackSnapshot()).state != .ended && Date() < deadline {
                try await Task.sleep(nanoseconds: 20_000_000)
            }
            let ended = await backend.playbackSnapshot()
            #expect(ended.state == .ended, "Native short audio must end; observed state=\(ended.state.rawValue), idle=\(ended.nativeIdle)")
            try await backend.waitUntilReady(timeout: 0.2)
            await backend.close()
        } catch { await backend.close(); throw error }
    }

    private func generateMovie(at url: URL) throws {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/opt/homebrew/bin/ffmpeg")
        p.arguments = ["-hide_banner", "-loglevel", "error", "-y", "-f", "lavfi", "-i", "color=black:s=320x180:r=24:d=4",
            "-f", "lavfi", "-i", "sine=frequency=440:duration=4", "-f", "lavfi", "-i", "sine=frequency=880:duration=4",
            "-map", "0:v", "-map", "1:a", "-map", "2:a", "-c:v", "libx264", "-pix_fmt", "yuv420p", "-c:a", "aac", "-shortest", url.path]
        p.standardOutput = FileHandle.nullDevice; p.standardError = FileHandle.nullDevice
        try p.run(); p.waitUntilExit()
        guard p.terminationStatus == 0 else { throw MPVBackendError.operation("FFmpeg test fixture failed") }
    }
    private func waitFrame(_ backend: MPVBackend, after revision: Int64 = 0) async throws -> MPVSoftwareFrame {
        for _ in 0..<150 {
            if let frame = try await backend.softwareFrame(), frame.revision > revision { return frame }
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        throw MPVBackendError.timedOut
    }
    private func redPixels(_ data: Data) -> Int {
        stride(from: 0, to: data.count, by: 4).reduce(0) { count, i in
            count + ((data[i] > 100 && data[i + 1] < 80 && data[i + 2] < 80) ? 1 : 0)
        }
    }
    private static let ass = #"""
    [Script Info]
    ScriptType: v4.00+
    PlayResX: 320
    PlayResY: 180
    [V4+ Styles]
    Format: Name, Fontname, Fontsize, PrimaryColour, SecondaryColour, OutlineColour, BackColour, Bold, Italic, Underline, StrikeOut, ScaleX, ScaleY, Spacing, Angle, BorderStyle, Outline, Shadow, Alignment, MarginL, MarginR, MarginV, Encoding
    Style: Default,Arial,36,&H000000FF,&H000000FF,&H00000000,&H00000000,-1,0,0,0,100,100,0,0,1,0,0,5,10,10,10,1
    [Events]
    Format: Layer, Start, End, Style, Name, MarginL, MarginR, MarginV, Effect, Text
    Dialogue: 0,0:00:00.00,0:00:04.00,Default,,0,0,0,,{\an5\pos(160,90)\bord0\shad0\c&H0000FF&}FLAYER
    """#
}
