import AppKit
import Testing
@testable import Flayer

@Suite("Real merged local timeline", .serialized)
@MainActor struct PlaybackTimelineTests {
    @Test func escapedLocalClipsBecomeOneSeekableTimelineWithoutPersistentPrivatePaths() async throws {
        _ = NSApplication.shared
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("Flayer-timeline-tests-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let ffmpeg = try #require(BackendToolLocator.executable("ffmpeg"))
        let red = folder.appendingPathComponent("01 红色,甲%.mp4"), blue = folder.appendingPathComponent("02 蓝色;乙.mp4")
        for (file, color) in [(red,"red"),(blue,"blue")] {
            #expect(try await BackendProcess.run(executable: ffmpeg, arguments: ["-v", "error", "-f", "lavfi", "-i", "color=\(color):s=160x120:r=10:d=2", "-c:v", "libx264", file.path]).status == 0)
        }
        let originals = try [Data(contentsOf: red), Data(contentsOf: blue)]
        let library = MediaLibrary(databaseURL: folder.appendingPathComponent("library.sqlite"))
        let playlist = PlaylistStore(fileURL: folder.appendingPathComponent("playlist.json"))
        let c = PlaybackCoordinator(configuration: .init(softwareRendering: true, audioEnabled: false, persistHistory: true,
            playbackRangeStorageURL: folder.appendingPathComponent("ranges.json")), playlist: playlist, library: library)
        do {
            let timeline = try await c.timeline.open([.init(source: red, start: 0.2, duration: 1.2), .init(source: blue, start: 0.4, duration: 1.3)], title: "双色合并", autoplay: false)
            #expect(abs(timeline.duration - 2.5) < 0.001)
            #expect(c.model.media?.title == "双色合并" && c.model.capabilities.canSeek)
            #expect(c.originalSource?.kind == .virtual && playlist.isEmpty)
            let edl = try #require(c.timeline.currentURL)
            #expect(FileManager.default.fileExists(atPath: edl.path))
            #expect((try FileManager.default.attributesOfItem(atPath: edl.path)[.posixPermissions] as? NSNumber)?.intValue == 0o600)
            let virtualSource = try #require(c.originalSource)
            #expect(MediaPersistence.source(virtualSource) == nil)
            let core = try #require(c.mpv)
            #expect(abs((await core.playbackSnapshot()).duration - 2.5) < 0.05)
            // The position updates before the frame at that position is rendered: wait for a new frame.
            func frame(after revision: Int64) async throws -> MPVSoftwareFrame? {
                for _ in 0..<300 {
                    if let frame = try await core.softwareFrame(), frame.revision > revision { return frame }
                    try await Task.sleep(nanoseconds: 10_000_000)
                }
                return nil
            }
            c.seek(.absolute(0.5)); try await wait { abs(c.model.position - 0.5) < 0.11 }
            let first = try #require(try await frame(after: 0))
            c.seek(.absolute(1.7)); try await wait { abs(c.model.position - 1.7) < 0.11 }
            let second = try #require(try await frame(after: first.revision))
            let i = (second.height / 2 * second.width + second.width / 2) * 4
            #expect(first.rgba[i] > 200 && first.rgba[i+2] < 30)
            #expect(second.rgba[i+2] > 200 && second.rgba[i] < 30)
            #expect(timeline.sourcePosition(at: 1.7)?.url == blue)
            #expect(abs((timeline.sourcePosition(at: 1.7)?.seconds ?? 0) - 0.9) < 0.001)
            #expect(!c.model.capabilities.canRecord && !c.model.capabilities.supportsThumbnails)
            await #expect(throws: FlayerError.self) { try await c.switchEngine(.avfoundation) }
            #expect(c.originalSource?.url == edl)
            await #expect(throws: FlayerError.self) { try await c.timeline.open([.init(source: red, start: 4)]) }
            #expect(c.originalSource?.url == edl)
            #expect(try Data(contentsOf: red) == originals[0] && Data(contentsOf: blue) == originals[1])
            try await c.open(.init(source: .files([red]), autoplay: false))
            #expect(c.timeline.current == nil && !FileManager.default.fileExists(atPath: edl.path))
            #expect(playlist.items.allSatisfy { $0.url != edl })
            let runtime = try #require(c.commandRuntime)
            let command = FlayerCommandID(rawValue: "flayer.timeline.open")
            #expect(runtime.state(of: command)?.isEnabled == false)
            runtime.inputHandler = { request in
                #expect(request.purpose == .mergeTimeline)
                return .timeline([.init(source: blue, duration: 1)], title: "菜单合并")
            }
            #expect(runtime.state(of: command)?.isEnabled == true)
            #expect(runtime.perform(command))
            try await wait { c.timeline.current?.title == "菜单合并" }
            let menuEDL = try #require(c.timeline.currentURL)
            #expect(c.model.media?.title == "菜单合并" && runtime.lastError == nil)
            await c.shutdown(); library.close()
            #expect(!FileManager.default.fileExists(atPath: menuEDL.path))
        } catch { await c.shutdown(); library.close(); throw error }
    }
    private func wait(_ predicate: () -> Bool) async throws {
        for _ in 0..<300 { if predicate() { return }; try await Task.sleep(nanoseconds: 10_000_000) }; throw MPVBackendError.timedOut
    }
}
